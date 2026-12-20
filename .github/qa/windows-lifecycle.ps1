param([Parameter(Mandatory=$true)][string]$RuntimePython)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -ne 'Kerberos255/searxng-windows' -or
    $env:GITHUB_REF -ne 'refs/heads/qa/issue-14-windows') {
    throw 'Only the dedicated GitHub-hosted QA branch can run this fixture.'
}
$ExpectedSource = 'e7abacf87f7e4c2f4db40e586d2445e86811273b'
$ExpectedTree = 'f717160227a542b74f2ef55f6d67b79091c4fb73'
$Repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$Stage = Join-Path $env:RUNNER_TEMP ('searxng QA ' + [Guid]::NewGuid().ToString('N'))
$Source = Join-Path $Stage 'candidate'
$Assets = Join-Path $Stage 'release package'
$Install = Join-Path $Stage 'installed package'
$Scratch = Join-Path $Stage 'private temp'
$Profile = Join-Path $Stage 'private home'
$TokenPath = Join-Path $Profile 'broker.token'
$Helper = $PSScriptRoot
$Ports = @(8888, 8890)
$Utf8 = New-Object Text.UTF8Encoding($false)
$OldPath = $env:Path

function Native([string]$File, [string[]]$Arguments=@()) {
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw ('Command failed: ' + [IO.Path]::GetFileName($File) + ' (exit ' + $LASTEXITCODE + ')') }
}
function Launcher([string]$Name) {
    Native (Join-Path $Install ($Name+'-searxng.cmd'))
}
function Wait-Closed {
    for($i=0;$i -lt 30;$i++) {
        if (!@(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object {$_.LocalPort -in $Ports}).Count) { return }
        Start-Sleep -Milliseconds 250
    }
    throw 'At least one default QA listener is still open.'
}
function Assert-PythonSelection {
    $A=Join-Path $Stage 'runtime choice A'
    $B=Join-Path $Stage 'runtime choice B'
    New-Item -ItemType Directory -Path $A,$B | Out-Null
    $name='qa-python-fixture.cmd'
    $ending=[Environment]::NewLine
    [IO.File]::WriteAllText((Join-Path $A $name),('@echo qa-first'+$ending+'@exit /b 0'+$ending))
    [IO.File]::WriteAllText((Join-Path $B $name),('@echo qa-second'+$ending+'@exit /b 0'+$ending))
    $prev=$env:Path
    try {
        $env:Path="$A;$B;$prev"
        if(@(Get-Command $name -All -CommandType Application).Count -ne 2){throw 'Expected conflicting Python fixture choices'}
        $entry=Join-Path $Source 'scripts\install.ps1'
        $NoInstall=Join-Path $Stage 'resolver must not install'
        $result=& $entry -Root $NoInstall -RuntimePython $name
        if($LASTEXITCODE -ne 0 -or ($result -join ' ').Trim() -cne 'qa-first'){throw 'First PATH application not selected'}
        $result=& $entry -Root $NoInstall -RuntimePython (Join-Path $B $name)
        if($LASTEXITCODE -ne 0 -or ($result -join ' ').Trim() -cne 'qa-second'){throw 'Explicit Python application not preserved'}
        $Missing=$false
        try { & $entry -Root $NoInstall -RuntimePython 'qa-python-fixture-missing.cmd' | Out-Null }
        catch [Management.Automation.CommandNotFoundException] { $Missing=$true }
        if(!$Missing -or (Test-Path -LiteralPath $NoInstall)){throw 'Missing runtime did not fail before installation'}
        Write-Host 'PASS Python precedence with two applications, explicit absolute path, and missing runtime.'
    } finally { $env:Path=$prev }
}
function Read-Local([int]$Port,[string]$Path,[bool]$Authorize=$false,[int]$Expected=200) {
    if($Port -notin $Ports -or !$Path.StartsWith('/') -or $Path.StartsWith('//')) { throw 'Non-fixture request denied' }
    $Request = [Net.HttpWebRequest]::Create("http://127.0.0.1:$Port$Path")
    $Request.Proxy = $null
    $Request.AllowAutoRedirect = $false
    $Request.Timeout = 25000
    $Request.ReadWriteTimeout = 25000
    if($Authorize) {
        $Credential=[IO.File]::ReadAllText($TokenPath).Trim()
        if($Credential -cnotmatch '^[A-Za-z0-9_-]{43}$') { throw 'Invalid generated fixture credential' }
        $Request.Headers['Authorization'] = 'Bearer '+$Credential
    }
    try { $Reply = $Request.GetResponse() } catch [Net.WebException] {
        $Reply = $_.Exception.Response
        if($null -eq $Reply) { throw 'Test endpoint did not respond' }
    }
    try {
        if([int]$Reply.StatusCode -ne $Expected) { throw "Unexpected HTTP status $([int]$Reply.StatusCode) for local port $Port" }
        $Reader=[IO.StreamReader]::new($Reply.GetResponseStream())
        try { $Reader.ReadToEnd() } finally { $Reader.Dispose() }
    } finally { $Reply.Dispose() }
}
function Set-FixtureEngine {
    Copy-Item -LiteralPath (Join-Path $Helper 'fixture_free.py') -Destination (Join-Path $Install 'searxng\searx\engines\qa_fixture_free.py')
}
function Assert-Live {
    foreach($port in $Ports) {
        $listen=@(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop)
        if($listen.Count -ne 1 -or $listen[0].LocalAddress -cne '127.0.0.1') { throw "Unexpected listener at QA port $port" }
        $Role=if($port -eq 8888){'web'}else{'broker'}
        if(!(Test-Path -LiteralPath (Join-Path $Install ('qa-guard-'+$Role+'-'+$listen[0].OwningProcess)))) { throw "Isolated guard marker missing for $Role" }
    }
    Launcher 'check'
    if((Read-Local 8888 '/') -notmatch 'Frozen QA instance'){throw 'Wrong QA home'}
    if((Read-Local 8888 '/search?q=qa-fixture&format=html') -notmatch 'QA offline free result'){throw 'Real HTML did not render synthetic result'}
    $health=Read-Local 8890 '/health' | ConvertFrom-Json
    if($health.search_auth -ne 'bearer'){throw 'Broker auth missing'}
    $status=Read-Local 8890 '/status' | ConvertFrom-Json
    if(@($status.providers | Where-Object {$_.configured}).Count){throw 'No upstream provider may be configured'}
    Read-Local 8890 '/search?q=qa-fixture&format=json' $false 401 | Out-Null
    $fallback=Read-Local 8890 '/search?q=qa-fixture&format=json' $true | ConvertFrom-Json
    if($fallback.provider -cne 'searxng_free' -or @($fallback.results).Count -ne 1 -or
       $fallback.results[0].title -cne 'QA offline free result') { throw 'Authorized Broker did not use isolated free engine' }
}
function Exact-Configs {
    if((Get-FileHash -LiteralPath $Settings).Hash -cne $SettingsHash -or (Get-FileHash -LiteralPath $ProviderFile).Hash -cne $ProviderHash) {
        throw 'Install or rollback changed the synthetic settings'
    }
}
function Update-Process([string]$Name) {
    $Entry = Join-Path $Install 'scripts\update.ps1'
    $WorkDir = $Install
    $OutFile = Join-Path $Stage ($Name+'.out')
    $ErrFile = Join-Path $Stage ($Name+'.err')
    $PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    foreach($Path in $PowerShell,$Entry,$WorkDir,$RuntimePython,$OutFile,$ErrFile) {
        if (![IO.Path]::IsPathRooted($Path) -or $Path -match '[%&|^<>!"\r\n]') { throw 'Unsafe fixture command path' }
    }
    # Redirect via disk files, not pipes that restarted server descendants can keep open.
    $Command = '"' + $PowerShell + '" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Entry +
        '" -Root "' + $WorkDir + '" -RuntimePython "' + $RuntimePython + '" 1>"' + $OutFile + '" 2>"' + $ErrFile + '"'
    $Info = [Diagnostics.ProcessStartInfo]::new()
    $Info.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $Info.Arguments = '/d /s /c "' + $Command + '"'
    $Info.WorkingDirectory = $WorkDir
    $Info.UseShellExecute = $false
    $Info.CreateNoWindow = $true
    $Process = [Diagnostics.Process]::Start($Info)
    try {
        if (!$Process.WaitForExit(240000)) {
            $Process.Kill()
            throw 'Updater timed out.'
        }
        # The cmd bridge returns the updater's numeric exit code as its last command.
        $ExitCode = $Process.ExitCode
        if ($null -eq $ExitCode) { throw 'Updater did not return a numeric exit code.' }
        return [int]$ExitCode
    } finally {
        $Process.Dispose()
    }
}

& git -C $Repo merge-base --is-ancestor $ExpectedSource HEAD
if ($LASTEXITCODE -ne 0 -or (& git -C $Repo rev-parse "$ExpectedSource^{tree}") -cne $ExpectedTree) {
    throw 'Unexpected QA branch ancestry or frozen tree.'
}
$qaFiles=@('.github/qa/fixture_free.py','.github/qa/fixture_guard.py','.github/qa/units.py',
           '.github/qa/windows-lifecycle.ps1','.github/workflows/qa-issue14.yml')
if(Compare-Object $qaFiles @(& git -C $Repo diff --name-only $ExpectedSource HEAD)){
    throw 'The tested source and workflow checkout must differ only by QA files.'
}
Wait-Closed
New-Item -ItemType Directory -Path $Stage,$Scratch,$Profile | Out-Null
$WillOwn = $false
try {
    Native 'git' @('-C',$Repo,'worktree','add','--detach',$Source,$ExpectedSource)
    if ((& git -C $Source rev-parse HEAD) -cne $ExpectedSource -or (& git -C $Source status --porcelain)) {
        throw 'Payload worktree does not match the clean candidate.'
    }
    $env:CI = 'true'
    $env:TEMP = $Scratch; $env:TMP = $Scratch; $env:TMPDIR = $Scratch
    $env:APPDATA = $Profile; $env:LOCALAPPDATA = $Profile; $env:USERPROFILE = $Profile; $env:HOME = $Profile
    foreach($var in 'SEARXNG_SETTINGS_PATH','SEARXNG_PORT','SEARXNG_BIND_ADDRESS','SEARXNG_URL','PYTHONPATH',
            'BRAVE_API_KEY','TAVILY_API_KEY','FIRECRAWL_API_KEY','PARALLEL_API_KEY','HTTP_PROXY','HTTPS_PROXY','ALL_PROXY') {
        Remove-Item -LiteralPath ("Env:" + $var) -ErrorAction SilentlyContinue
    }
    $env:NO_PROXY = '127.0.0.1,localhost'
    $env:SEARXNG_BROKER_TOKEN_FILE = $TokenPath
    $env:API_POOL_HOST = '127.0.0.1'
    $env:API_POOL_PORT = '8890'
    $env:SEARXNG_BACKEND_URL = 'http://127.0.0.1:8888'
    $env:SEARXNG_FREE_ENGINES = 'qa free'
    $env:SEARXNG_FREE_FALLBACK = 'true'
    $env:FLASK_SKIP_DOTENV = '1'

    $psFiles = @(
        Get-Item -LiteralPath (Join-Path $Source 'install-searxng-windows.ps1')
        Get-ChildItem -LiteralPath (Join-Path $Source 'scripts') -Filter '*.ps1'
        Get-ChildItem -LiteralPath (Join-Path $Source 'tests') -Filter '*.ps1'
    )
    foreach($item in $psFiles) {
        $tokens=$null;$errors=$null
        [Management.Automation.Language.Parser]::ParseFile($item.FullName,[ref]$tokens,[ref]$errors) | Out-Null
        if($errors.Count){throw ('Invalid PS 5.1 syntax: '+$item.Name)}
    }
    Assert-PythonSelection
    & (Join-Path $Source 'scripts\build-release.ps1') -Tag 'v0.0.0-qa' -OutputDir $Assets
    if(@(Get-ChildItem -LiteralPath $Assets -File).Count -ne 4){throw 'Unexpected package assets'}
    $manifest=@(Get-Content -LiteralPath (Join-Path $Assets 'SHA256SUMS.txt'))
    if($manifest.Count -ne 3){throw 'Incomplete release manifest'}
    foreach($line in $manifest) {
        if($line -notmatch '^([a-f0-9]{64})  (install-searxng-windows\.(cmd|ps1)|searxng-windows-v0\.0\.0-qa\.zip)$'){throw 'Bad release manifest'}
        if((Get-FileHash -LiteralPath (Join-Path $Assets $Matches[2])).Hash -ine $Matches[1]){throw 'Asset SHA mismatch'}
    }
    $Zip = Join-Path $Assets 'searxng-windows-v0.0.0-qa.zip'
    $Hash = (Get-FileHash -LiteralPath $Zip).Hash
    . (Join-Path $Source 'tests\use-gitless-path.ps1') -RuntimePython $RuntimePython
    if(Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue){throw 'Not a Git-less test'}
    $Cmd = Join-Path $Assets 'install-searxng-windows.cmd'
    & $Cmd -Root $Install -RuntimePython $RuntimePython -Ref $ExpectedSource -PackagePath $Zip -PackageSha256 ('0'*64)
    if($LASTEXITCODE -eq 0 -or (Test-Path -LiteralPath $Install)){throw 'Mismatched archive was not rejected first'}
    Native $Cmd @('-Root',$Install,'-RuntimePython',$RuntimePython,'-Ref',$ExpectedSource,'-PackagePath',$Zip,'-PackageSha256',$Hash)
    $WillOwn=$true
    $Python = Join-Path $Install '.venv\Scripts\python.exe'
    Native $Python @('-I','-B',(Join-Path $Helper 'units.py'),$Source)
    $Settings=Join-Path $Install 'config\settings.yml'
    $ProviderFile=Join-Path $Install 'config\api-pool.env'
    $env:API_POOL_ENV_FILE = $ProviderFile
    [IO.File]::WriteAllText($ProviderFile,"# Synthetic runner - no provider credentials.")
    $SettingsText=@'
use_default_settings:
  engines:
    keep_only: [api pool, qa free]
plugins: {}
general:
  enable_metrics: false
  instance_name: "Frozen QA instance"
server:
  bind_address: "127.0.0.1"
  port: 8888
  public_instance: false
  limiter: false
  secret_key: "independent-synthetic-cookie-name-only"
valkey:
  url: false
search:
  formats: [html, json]
  autocomplete: ""
engines:
  - name: api pool
    engine: api_pool
    shortcut: qaapi
    disabled: false
    categories: [general, web]
  - name: qa free
    engine: qa_fixture_free
    shortcut: qafree
    disabled: false
    categories: [general]
'@
    [IO.File]::WriteAllText($Settings,$SettingsText,$Utf8)
    $SettingsHash=(Get-FileHash -LiteralPath $Settings).Hash
    $ProviderHash=(Get-FileHash -LiteralPath $ProviderFile).Hash
    Set-FixtureEngine
    Copy-Item -LiteralPath (Join-Path $Helper 'fixture_guard.py') -Destination (Join-Path $Install 'sitecustomize.py')
    $env:SEARXNG_QA_ROOT=$Install
    $env:PYTHONPATH=$Install
    Launcher 'start'
    Assert-Live
    $env:SEARXNG_URL='http://127.0.0.1:8890'
    $client=& $Python (Join-Path $Source 'skill\scripts\search.py') search 'qa fixture' --format json
    if($LASTEXITCODE -ne 0 -or ($client -join [Environment]::NewLine) -notmatch 'QA offline free result'){throw 'Shipped credential-file client failed on default Broker port'}
    Launcher 'stop'
    Wait-Closed
    Launcher 'start'
    Assert-Live
    Write-Host 'PASS default start/check/stop/restart, real HTML and no-key Broker auth/client.'

    $markerSource=Join-Path $Install 'searxng\previous-qa-source'
    $markerVenv=Join-Path $Install '.venv\previous-qa-venv'
    Set-Content -LiteralPath $markerSource -Value 'previous source'
    Set-Content -LiteralPath $markerVenv -Value 'previous venv'
    $patch=Join-Path $Install 'scripts\apply-windows-patch.ps1'
    $patchBytes=[IO.File]::ReadAllBytes($patch)
    $Fault=@'
param([string]$Root)
if (!(Test-Path -LiteralPath (Join-Path $Root '.searxng-transaction\previous\searxng\previous-qa-source')) -or
    !(Test-Path -LiteralPath (Join-Path $Root '.searxng-transaction\previous\.venv\previous-qa-venv'))) { exit 35 }
Set-Content -LiteralPath (Join-Path $Root 'qa-failure-injected') -Value 'after actual file swap'
exit 29
'@
    try {
        [IO.File]::WriteAllText($patch,$Fault,$Utf8)
        $failed=Update-Process 'rollback'
    } finally {
        [IO.File]::WriteAllBytes($patch,$patchBytes)
    }
    if($failed -eq 0 -or !(Test-Path -LiteralPath (Join-Path $Install 'qa-failure-injected')) -or
       !(Test-Path -LiteralPath $markerSource) -or !(Test-Path -LiteralPath $markerVenv)) { throw 'Failed update did not restore both prior trees' }
    Exact-Configs
    Assert-Live
    Write-Host 'PASS failure after managed-service stop and real file swap; both services restored with configs preserved.'
    Launcher 'stop'
    Wait-Closed
    $updated=Update-Process 'update'
    $SourceMarkerRemains=Test-Path -LiteralPath $markerSource
    $VenvMarkerRemains=Test-Path -LiteralPath $markerVenv
    $JournalRemains=Test-Path -LiteralPath (Join-Path $Install '.searxng-transaction')
    Write-Host "QA update exit=$updated sourceMarker=$SourceMarkerRemains venvMarker=$VenvMarkerRemains transaction=$JournalRemains"
    if($updated -ne 0 -or $SourceMarkerRemains -or $VenvMarkerRemains -or $JournalRemains) {
        # Extract only error diagnostics from the clean hosted fixture, not raw logs.
        $lines=@(Get-Content -LiteralPath (Join-Path $Stage 'update.err') -Tail 32)
        $lines+=@(Get-Content -LiteralPath (Join-Path $Stage 'update.out') -Tail 6)
        foreach($line in $lines) {
            if($line -match '(?i)install(ation)? failed|[a-z]+Error:|access is denied|winerror|cannot (create|find)|returned non-zero|previous source' -and
               $line -notmatch '(?i)authorization|bearer|api[_-]?key|secret|token') {
                $redacted=$line.Replace($Stage,'<qa>').Replace($RuntimePython,'<python>')
                $redacted=$redacted -replace '(?i)[A-Z]:[\\/][^\s''"]+','<runner-path>'
                Write-Host ('QA diagnostic: '+$redacted.Substring(0,[Math]::Min($redacted.Length,240)))
            }
        }
        throw 'Normal update did not install fresh source and venv.'
    }
    Exact-Configs
    Set-FixtureEngine
    Launcher 'start'
    Assert-Live
    Launcher 'stop'
    Wait-Closed
    Write-Host 'PASS verified Windows package, normal locked update, restart and clean stop.'
} finally {
    if($WillOwn -and [IO.File]::Exists((Join-Path $Install 'scripts\stop.ps1'))) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Install 'scripts\stop.ps1') -Root $Install | Out-Null
    }
    $env:Path=$OldPath
}
