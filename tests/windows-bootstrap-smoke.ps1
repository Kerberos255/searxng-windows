param(
    [Parameter(Mandatory=$true)][string]$Ref,
    [Parameter(Mandatory=$true)][string]$RuntimePython,
    [switch]$Extended
)
$ErrorActionPreference = "Stop"
if ($env:GITHUB_ACTIONS -ne "true") { throw "Dedicated hosted runner required." }
$InstallRoot = Join-Path $env:RUNNER_TEMP ("searxng smoke with spaces " + [guid]::NewGuid().ToString("N"))
$InstallerFolder = Join-Path $env:RUNNER_TEMP ("downloaded installer " + [guid]::NewGuid().ToString("N"))
$PreviousCI = $env:CI
$PreviousPath = $env:Path
$PreviousBrokerTokenFile = $env:SEARXNG_BROKER_TOKEN_FILE
$env:SEARXNG_BROKER_TOKEN_FILE = Join-Path $InstallerFolder "broker.token"
$Archive = Join-Path $InstallerFolder "candidate.zip"
$env:CI = "true"

function Invoke-Launcher {
    param([string]$File, [string[]]$Arguments = @())
    & (Join-Path $InstallRoot $File) @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$File failed (exit $LASTEXITCODE)." }
}

function Assert-Http {
    param([string]$Uri)
    $Response = Invoke-WebRequest -Uri $Uri -UseBasicParsing -TimeoutSec 25
    if ($Response.StatusCode -ne 200) { throw "$Uri returned HTTP $($Response.StatusCode)." }
}

function Assert-SearchRendering {
    $Python = Join-Path $InstallRoot ".venv\Scripts\python.exe"
    $Verifier = Join-Path $PSScriptRoot "assert-installed-search.py"
    & $Python $Verifier $InstallRoot
    if ($LASTEXITCODE -ne 0) { throw "Installed HTML result-template verification failed." }
    # Search HTML directly; checking only / or the JSON API missed issue #6.
    $Response = Invoke-WebRequest -Uri "http://127.0.0.1:8888/search?q=searxng+windows&categories=general&format=html" -UseBasicParsing -TimeoutSec 50
    if ($Response.StatusCode -ne 200 -or $Response.Content -notmatch '<html') {
        throw "SearXNG HTML search failed."
    }
    # Verify browser asset paths: homepage 200 is not enough if CSS/JS are 404.
    $HomepageResponse = Invoke-WebRequest -Uri "http://127.0.0.1:8888/" -UseBasicParsing -TimeoutSec 15
    foreach ($Asset in @(
        "/static/themes/simple/sxng-ltr.min.css",
        "/static/themes/simple/sxng-core.min.js",
        "/static/themes/simple/img/favicon.svg"
    )) {
        if (!$HomepageResponse.Content.Contains($Asset)) {
            throw "Homepage references the wrong Windows static asset path: $Asset"
        }
        $File = Invoke-WebRequest -Uri ("http://127.0.0.1:8888" + $Asset) -UseBasicParsing -TimeoutSec 15
        if ($File.StatusCode -ne 200) { throw "Static asset $Asset returned HTTP $($File.StatusCode)." }
    }
    Write-Host "PASS installed HTML templates and /search"
}

function Assert-PortsClosed {
    param([int[]]$Ports)
    foreach ($Port in $Ports) {
        $Listener = $null
        for ($Attempt = 0; $Attempt -lt 20; $Attempt++) {
            $Listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
            if (!$Listener) { break }
            Start-Sleep -Milliseconds 250
        }
        if ($Listener) { throw "Service port $Port remains listening after stop." }
    }
}

function Initialize-SearchFixtures {
    & (Join-Path $InstallRoot ".venv\Scripts\python.exe") (Join-Path $PSScriptRoot "configure-lifecycle-fixture.py") $InstallRoot
    if ($LASTEXITCODE -ne 0) { throw "Failed to configure offline fixture." }
}

function Assert-FreeSearch {
    $Free = Invoke-RestMethod -Uri "http://127.0.0.1:8888/search?q=lifecycle-test&format=json" -TimeoutSec 15
    if (@($Free.results | Where-Object { $_.title -eq "Fixture Offline Bing" }).Count -ne 1) {
        throw "Missing offline free-search result."
    }
}

function Get-ListenerId {
    param([int]$Port)
    $Found = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
    if ($Found.Count -ne 1 -or $Found[0].LocalAddress -ne "127.0.0.1") { throw "Expected one loopback listener on $Port." }
    return $Found[0].OwningProcess
}

function Assert-Settings {
    param([string]$Expected)
    $Actual = [IO.File]::ReadAllText((Join-Path $InstallRoot "config\settings.yml"))
    if ($Actual -cne $Expected) { throw "Installer or updater unexpectedly changed settings.yml." }
}

function Invoke-InjectedUpdate {
    param([string]$UpdatePath)
    $Entry = $UpdatePath
    $WorkDir = $InstallRoot
    $OutFile = Join-Path $InstallerFolder 'rollback-update.out'
    $ErrFile = Join-Path $InstallerFolder 'rollback-update.err'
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
        if (!$Process.WaitForExit(180000)) {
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

function Invoke-Bootstrap {
    $Launcher = Join-Path $InstallerFolder "install-searxng-windows.cmd"
    & $Launcher -Root $InstallRoot -RuntimePython $RuntimePython -Ref $Ref -PackagePath $Archive -PackageSha256 $PackageHash
    if ($LASTEXITCODE -ne 0) { throw "Downloaded CMD bootstrap failed ($LASTEXITCODE)." }
}

try {
    if ($Ref -notmatch '^[0-9a-fA-F]{40}$') { throw "Smoke tests require an immutable Git SHA." }
    New-Item -ItemType Directory -Force -Path $InstallerFolder | Out-Null

    # Build the exact candidate archive before removing Git from PATH. The tested
    # launcher must check its digest before extraction or running package code.
    git archive --format=zip --prefix=searxng-windows/ "--output=$Archive" $Ref
    if ($LASTEXITCODE -ne 0) { throw "Could not build the exact candidate archive ($Ref)." }
    $PackageHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $Archive).Hash
    if ($Extended) { & (Join-Path $PSScriptRoot "use-gitless-path.ps1") -RuntimePython $RuntimePython }

    # Both installer entry points are fetched from GitHub, not taken from the checkout.
    $BaseUrl = "https://raw.githubusercontent.com/Kerberos255/searxng-windows/$Ref"
    foreach ($Name in @("install-searxng-windows.cmd", "install-searxng-windows.ps1")) {
        Invoke-WebRequest -Uri "$BaseUrl/$Name" -OutFile (Join-Path $InstallerFolder $Name) -UseBasicParsing
    }
    Write-Host "GitHub bootstrap downloaded from commit $Ref"
    $Launcher = Join-Path $InstallerFolder "install-searxng-windows.cmd"
    $IncorrectHash = ("0" * 64)
    if ($IncorrectHash -eq $PackageHash) { $IncorrectHash = ("1" * 64) }
    & $Launcher -Root $InstallRoot -RuntimePython $RuntimePython -Ref $Ref -PackagePath $Archive -PackageSha256 $IncorrectHash
    if ($LASTEXITCODE -eq 0 -or (Test-Path -LiteralPath $InstallRoot)) {
        throw "Incorrect candidate ZIP digest was not rejected before installer execution."
    }
    Write-Host "PASS bootstrap rejects mismatched package digest before installation"
    Invoke-Bootstrap

    $InstalledLauncher = Join-Path $InstallRoot "scripts\start.ps1"
    if (![IO.File]::Exists($InstalledLauncher)) { throw "Bootstrap did not install start.ps1." }
    $Expected = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) "scripts\start.ps1")).Replace(([string][char]13+[char]10),[string][char]10)
    $Installed = [IO.File]::ReadAllText($InstalledLauncher).Replace(([string][char]13+[char]10),[string][char]10)
    if ($Installed -cne $Expected) { throw "Bootstrap installed a different commit than the PR." }

    Initialize-SearchFixtures
    $Settings = [IO.File]::ReadAllText((Join-Path $InstallRoot "config\settings.yml"))
    Invoke-Launcher "start-searxng.cmd"
    Invoke-Launcher "check-searxng.cmd"
    Assert-Http "http://127.0.0.1:8888/"
    Assert-SearchRendering
    Assert-FreeSearch
    Assert-PortsClosed @(8890)
    Invoke-Launcher "stop-searxng.cmd"
    Assert-PortsClosed @(8888)
    Write-Host "PASS downloaded CMD bootstrap -> installation -> 8888 HTTP 200 -> check -> stop"

    if ($Extended) {
        Invoke-Bootstrap
        Assert-Settings $Settings
        Initialize-SearchFixtures
        Write-Host "PASS bootstrap reinstall preserves config"

        # An enabled engine without keys must not start the Broker.
        $SettingsPath = Join-Path $InstallRoot "config\settings.yml"
        $Pattern = '(?m)(- name: api pool\s*\r?\n\s*engine: api_pool\s*\r?\n\s*disabled:\s*)true'
        if ([regex]::Matches($Settings, $Pattern).Count -ne 1) { throw "Expected exactly one disabled API Pool engine." }
        $EnabledSettings = [regex]::Replace($Settings, $Pattern, '$' + '{1}false')
        [IO.File]::WriteAllText($SettingsPath, $EnabledSettings, (New-Object Text.UTF8Encoding($false)))
        Invoke-Launcher "start-searxng.cmd"
        Invoke-Launcher "check-searxng.cmd"
        Assert-Http "http://127.0.0.1:8888/"
        Assert-SearchRendering
        Assert-FreeSearch
        Assert-PortsClosed @(8890)
        Invoke-Launcher "stop-searxng.cmd"
        Assert-PortsClosed @(8888, 8890)
        $TestEnv = Join-Path $InstallRoot "config\api-pool.env"
        $KeyName = "BRAVE_" + "API_KEY"
        [IO.File]::WriteAllText($TestEnv, $KeyName + "=synthetic-ci-only" + [Environment]::NewLine)
        $BrokerRunner = Join-Path $InstallRoot "scripts\run_broker.ps1"
        $SavedRunner = [IO.File]::ReadAllBytes($BrokerRunner)
        try {
            [IO.File]::WriteAllText($BrokerRunner, "exit 23")
            Invoke-Launcher "start-searxng.cmd"
            Invoke-Launcher "check-searxng.cmd"
            Assert-FreeSearch
            Assert-PortsClosed @(8890)
            Invoke-Launcher "stop-searxng.cmd"
            Assert-PortsClosed @(8888, 8890)
        } finally {
            [IO.File]::WriteAllBytes($BrokerRunner, $SavedRunner)
        }

        $ForeignWeb = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 8888)
        try {
            $ForeignWeb.Start()
            & (Join-Path $InstallRoot "start-searxng.cmd")
            if ($LASTEXITCODE -eq 0 -or $ForeignWeb.Pending() -or (Get-ListenerId 8888) -ne $PID) {
                throw "Foreign Web port must remain untouched and block startup."
            }
            Assert-PortsClosed @(8890)
        } finally {
            $ForeignWeb.Stop()
        }

        $Foreign = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 8890)
        try {
            $Foreign.Start()
            Invoke-Launcher "start-searxng.cmd"
            Assert-FreeSearch
            Invoke-Launcher "stop-searxng.cmd"
            if ($Foreign.Pending() -or (Get-ListenerId 8890) -ne $PID) {
                throw "Startup, search or stop accessed or displaced the foreign Broker listener."
            }
            Assert-PortsClosed @(8888)
        } finally {
            $Foreign.Stop()
        }

        Invoke-Launcher "start-searxng.cmd"
        Invoke-Launcher "check-searxng.cmd"
        $WebId = Get-ListenerId 8888
        $BrokerId = Get-ListenerId 8890
        Invoke-Launcher "start-searxng.cmd"
        if ((Get-ListenerId 8888) -ne $WebId -or (Get-ListenerId 8890) -ne $BrokerId) {
            throw "Repeat start replaced a healthy process."
        }
        $Health = Invoke-RestMethod -Uri "http://127.0.0.1:8890/health" -TimeoutSec 12
        if ($Health.status -ne "ok") { throw "API Pool broker did not become healthy." }
        # Verify configured/no-key routing with mocked searches (never spends API credits).
        & (Join-Path $InstallRoot ".venv\Scripts\python.exe") (Join-Path $PSScriptRoot "assert-api-priority.py") $InstallRoot
        if ($LASTEXITCODE -ne 0) { throw "Web API-first routing verification failed." }

        # Health stays open; paid-capable broker search requires the local credential.
        if ($Health.search_auth -ne "bearer") { throw "Broker did not advertise bearer-authenticated search." }
        $SearchUri = "http://127.0.0.1:8890/search?q=windows-smoke&format=json&count=1"
        $Rejection = 0
        try {
            Invoke-RestMethod -Uri $SearchUri -TimeoutSec 12 | Out-Null
        } catch {
            if ($_.Exception.Response) { $Rejection = [int]$_.Exception.Response.StatusCode }
        }
        if ($Rejection -ne 401) { throw "Unauthenticated broker search was not rejected with HTTP 401." }
        $Headers = @{ Authorization = "Bearer " + [IO.File]::ReadAllText($env:SEARXNG_BROKER_TOKEN_FILE).Trim() }
        $Paid = Invoke-RestMethod -Uri $SearchUri -Headers $Headers -TimeoutSec 20
        if (@($Paid.results | Where-Object { $_.title -eq "Fixture Local Provider" }).Count -ne 1) {
            throw "Missing synthetic provider result."
        }
        $Fallback = Invoke-RestMethod -Uri ($SearchUri.Replace("windows-smoke", "fixture-empty")) -Headers $Headers -TimeoutSec 20
        if ($Fallback.fallback_used -ne $true) { throw "API Pool did not activate free search fallback." }
        if ($null -eq $Fallback.results) { throw "API Pool fallback returned no results array." }
        Write-Host "PASS same healthy listeners, synthetic provider and offline free fallback"

        # Fail at the patch step and require both the old source and old venv to survive.
        # Mark both with unique files that cannot be supplied by a fresh staged install.
        $OldSourceMarker = Join-Path $InstallRoot "searxng\ci-restore-marker"
        $OldVenvMarker = Join-Path $InstallRoot ".venv\ci-restore-marker"
        $InjectedMarker = Join-Path $InstallRoot "ci-injected-failure"
        $Marker = [guid]::NewGuid().ToString("N")
        [IO.File]::WriteAllText($OldSourceMarker, $Marker)
        [IO.File]::WriteAllText($OldVenvMarker, $Marker)
        $OriginalWebapp = Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $InstallRoot "searxng\searx\webapp.py")
        $PatchPath = Join-Path $InstallRoot "scripts\apply-windows-patch.ps1"
        $PatchContent = [IO.File]::ReadAllText($PatchPath)
        $UpdatePath = Join-Path $InstallRoot "scripts\update.ps1"
        try {
            $Fault = @'
param([string]$Root)
[IO.File]::WriteAllText((Join-Path $Root "ci-injected-failure"), "reached")
exit 29
'@
            [IO.File]::WriteAllText($PatchPath, $Fault, (New-Object Text.UTF8Encoding($false)))
            $FailureExit = Invoke-InjectedUpdate -UpdatePath $UpdatePath
        } finally {
            [IO.File]::WriteAllText($PatchPath, $PatchContent, (New-Object Text.UTF8Encoding($false)))
        }
        if ($FailureExit -eq 0) { throw "Injected update failure unexpectedly succeeded." }
        if (!(Test-Path -LiteralPath $InjectedMarker)) { throw "Updater did not reach the injected patch failure." }
        foreach ($Path in @($OldSourceMarker, $OldVenvMarker)) {
            if ([IO.File]::ReadAllText($Path) -cne $Marker) { throw "Rollback did not restore the prior source and venv." }
        }
        $AfterWebapp = Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $InstallRoot "searxng\searx\webapp.py")
        if ($AfterWebapp.Hash -ne $OriginalWebapp.Hash) { throw "Failed update did not restore original webapp.py." }
        Assert-Settings $EnabledSettings
        Invoke-Launcher "start-searxng.cmd"
        Invoke-Launcher "check-searxng.cmd"
        Assert-SearchRendering
        Write-Host "PASS failure-injected update restores source, settings and services"
        $Terminal = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 60"' -PassThru
        try {
            Invoke-Launcher "stop-searxng.cmd"
            Assert-PortsClosed @(8888, 8890)
            if ($Terminal.HasExited) { throw "Stop touched unrelated PowerShell." }
        } finally {
            if (!$Terminal.HasExited) { $Terminal.Kill() }
            $Terminal.Dispose()
        }
    }
    Write-Host "PASS GitHub bootstrap smoke: $Ref"
} finally {
    $env:CI = $PreviousCI
    $env:Path = $PreviousPath
    $env:SEARXNG_BROKER_TOKEN_FILE = $PreviousBrokerTokenFile
    if ([IO.File]::Exists((Join-Path $InstallRoot "scripts\stop.ps1"))) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallRoot "scripts\stop.ps1") -Root $InstallRoot
    }
}
