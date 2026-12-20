param(
    [string]$Root = "$env:USERPROFILE\Apps\searxng-windows",
    [string]$ProxyUrl = "",
    [string]$EnvFile = ""
)

$ErrorActionPreference = "Stop"
try {
    $Root = [IO.Path]::GetFullPath($Root)
    if ($Root -ine [IO.Path]::GetPathRoot($Root)) { $Root = $Root.TrimEnd('\','/') }
} catch {
    Write-Host "Invalid installation directory."
    exit 1
}

function Quote-NativeArgument {
    param([AllowEmptyString()][string]$Value)

    $Quoted = New-Object System.Text.StringBuilder
    [void]$Quoted.Append('"')
    $Backslashes = 0
    foreach ($Character in $Value.ToCharArray()) {
        if ($Character -eq [char]92) {
            $Backslashes++
            continue
        }
        if ($Character -eq [char]34) {
            [void]$Quoted.Append(('\' * ($Backslashes * 2 + 1)))
            [void]$Quoted.Append('"')
            $Backslashes = 0
            continue
        }
        if ($Backslashes -gt 0) {
            [void]$Quoted.Append(('\' * $Backslashes))
            $Backslashes = 0
        }
        [void]$Quoted.Append($Character)
    }
    if ($Backslashes -gt 0) {
        [void]$Quoted.Append(('\' * ($Backslashes * 2)))
    }
    [void]$Quoted.Append('"')
    return $Quoted.ToString()
}

function Join-NativeArguments {
    param([string[]]$Values)
    return (($Values | ForEach-Object { Quote-NativeArgument $_ }) -join ' ')
}

# Windows PowerShell 5.1 cannot reliably redirect Start-Process logs when
# the installation path includes wildcard brackets. Fail clearly before launch.
if ($Root.Contains('[') -or $Root.Contains(']')) {
    Write-Host "Unsupported installation directory: square brackets [ ] are not supported by the Windows PowerShell 5.1 launcher. Please choose a folder without brackets."
    exit 1
}

$RunScript = Join-Path $Root "scripts\run.ps1"
$BrokerRunScript = Join-Path $Root "scripts\run_broker.ps1"
$ApiPoolHelper = Join-Path $Root "scripts\api-pool.ps1"
$PidFile = Join-Path $Root "searxng.pid"
$BrokerPidFile = Join-Path $Root "broker.pid"
$Log = Join-Path $Root "searxng-run.log"
$ErrLog = Join-Path $Root "searxng-run.err.log"
$BrokerLog = Join-Path $Root "broker-run.log"
$BrokerErrLog = Join-Path $Root "broker-run.err.log"
$BrokerConsoleErrLog = Join-Path $Root "broker-console.err.log"
$Url = "http://127.0.0.1:8888/"
$BrokerUrl = "http://127.0.0.1:8890/health"

function Protect-LogFile {
    param([string]$Path)
    if (![System.IO.File]::Exists($Path)) { return }
    try {
        $Content = [System.IO.File]::ReadAllText($Path)
        $Redacted = [System.Text.RegularExpressions.Regex]::Replace(
            $Content,
            '(?i)(?<path>(?:https?://|/)[^\s?"]+)\?[^\s"]*',
            '$1?[REDACTED]'
        )
        if ($Redacted -ne $Content) {
            [System.IO.File]::WriteAllText(
                $Path,
                $Redacted,
                [System.Text.UTF8Encoding]::new($false)
            )
        }
    } catch {
        Write-Warning "Could not redact an existing log file: $Path"
        throw
    }
}

function Rotate-LogFile {
    param(
        [string]$Path,
        [int]$BackupCount = 3
    )
    for ($Index = $BackupCount; $Index -ge 1; $Index--) {
        $Source = if ($Index -eq 1) { $Path } else { "$Path.$($Index - 1)" }
        $Destination = "$Path.$Index"
        if ([System.IO.File]::Exists($Destination)) {
            Remove-Item -LiteralPath $Destination -Force
        }
        if ([System.IO.File]::Exists($Source)) {
            Move-Item -LiteralPath $Source -Destination $Destination -Force
        }
    }
}

$IdentityHelper = Join-Path $Root "scripts\process-identity.ps1"
foreach ($Helper in @($ApiPoolHelper, $IdentityHelper)) {
    if (![IO.File]::Exists($Helper)) {
        $Label = if ($Helper -eq $ApiPoolHelper) { "API Pool" } else { "Process identity" }
        Write-Host "$Label helper not found: $Helper"
        exit 1
    }
    . $Helper
}

function Test-ManagedResponse {
    param([string]$Address, [switch]$Broker)
    try {
        $Request = [Net.HttpWebRequest]::Create($Address)
        $Request.Proxy = $null
        $Request.AllowAutoRedirect = $false
        $Request.Timeout = 1200
        $Request.ReadWriteTimeout = 1200
        $Reply = $Request.GetResponse()
        try {
            if ([int]$Reply.StatusCode -ne 200) { return $false }
            if (!$Broker) { return $true }
            $Reader = [IO.StreamReader]::new($Reply.GetResponseStream())
            try {
                if ($Reply.ContentLength -gt 4096) { return $false }
                $Buffer = New-Object char[] 4096
                $Count = $Reader.ReadBlock($Buffer, 0, $Buffer.Length)
                if ($Count -le 0 -or $Count -ge $Buffer.Length) { return $false }
                $Health = (-join $Buffer[0..($Count - 1)]) | ConvertFrom-Json
                return ($Health.status -eq "ok" -and $Health.search_auth -eq "bearer")
            } finally { $Reader.Dispose() }
        } finally { $Reply.Dispose() }
    } catch { return $false }
}

function Wait-ManagedReady {
    param([string]$Role, [int]$Port, [string]$Address, [int]$Seconds, $Launcher)
    $Watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($Launcher -and $Launcher.HasExited) { return $false }
        $Inventory = @(Get-SearxngProcessInventory -Root $Root)
        $State = Get-SearxngPortState -Root $Root -Role $Role -Port $Port -Inventory $Inventory
        if ($State.State -eq "Foreign") { return $false }
        if ($State.State -eq "Owned" -and (Test-ManagedResponse $Address -Broker:($Role -eq "Broker"))) { return $true }
        if (!$Launcher -and !($Inventory | Where-Object Role -eq $Role)) { return $false }
        Start-Sleep -Milliseconds 400
    } while ($Watch.Elapsed.TotalSeconds -lt $Seconds)
    return $false
}

function Start-ManagedWorker {
    param([string]$Script, [string[]]$Options, [string]$OutLog, [string]$ErrorLog, [string]$Marker)
    $Native = @("-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", $Script, "-Root", $Root)
    if ($Options) { $Native += $Options }
    if ($ProxyUrl) { $Native += @("-ProxyUrl", $ProxyUrl) }
    $Worker = Start-Process -FilePath "powershell.exe" -ArgumentList (Join-NativeArguments $Native) `
        -WorkingDirectory $Root -WindowStyle Hidden -RedirectStandardOutput $OutLog -RedirectStandardError $ErrorLog -PassThru
    try {
        if ([IO.File]::Exists($Marker) -and ([IO.File]::GetAttributes($Marker) -band [IO.FileAttributes]::ReparsePoint)) {
            throw "The runtime marker is a reparse point."
        }
        Set-Content -LiteralPath $Marker -Value $Worker.Id -Encoding ASCII
    } catch {
        # Identity checks use real processes. A marker cannot authorize a stop.
        Write-Warning "Could not write the runtime PID marker."
    }
    return $Worker
}

function Start-OptionalBroker {
    try {
        if (!(Test-ApiPoolEnabled -Root $Root)) { return $false }
        $BrokerEnvFile = Resolve-ApiPoolEnvFile -Root $Root -EnvFile $EnvFile
        $ProbeStatus = Get-ApiPoolProviderState -Root $Root -EnvFile $BrokerEnvFile
        if ($ProbeStatus -eq "Unconfigured") { return $false }
        if ($ProbeStatus -ne "Configured") { throw "API Pool configuration could not be read." }

        $Inventory = @(Get-SearxngProcessInventory -Root $Root)
        $State = Get-SearxngPortState -Root $Root -Role Broker -Port 8890 -Inventory $Inventory
        if ($State.State -eq "Foreign") {
            Write-Warning "Port 8890 belongs to another process. SearXNG will use free search."
            return $false
        }
        if ($State.State -eq "Owned" -and (Test-ManagedResponse $BrokerUrl -Broker)) {
            Write-Host "API Pool Broker is already running: $BrokerUrl"
            return $true
        }

        $Worker = $null
        if (!($Inventory | Where-Object Role -eq "Broker")) {
            if (![IO.File]::Exists($BrokerRunScript)) { throw "API Pool launcher not found." }
            foreach ($Path in @($BrokerErrLog, "$BrokerErrLog.1", "$BrokerErrLog.2", "$BrokerErrLog.3")) {
                Protect-LogFile -Path $Path
            }
            foreach ($Path in @($BrokerLog, $BrokerConsoleErrLog)) {
                Protect-LogFile -Path $Path
                Rotate-LogFile -Path $Path
            }

            $Worker = Start-ManagedWorker -Script $BrokerRunScript -Options @("-EnvFile", $BrokerEnvFile) -OutLog $BrokerLog `
                -ErrorLog $BrokerConsoleErrLog -Marker $BrokerPidFile
        }
        if (Wait-ManagedReady -Role Broker -Port 8890 -Address $BrokerUrl -Seconds 12 -Launcher $Worker) {
            Write-Host "API Pool Broker started: $BrokerUrl"
            return $true
        }
        throw "API Pool Broker did not become ready."
    } catch {
        Write-Warning "API Pool Broker is unavailable. SearXNG will use free search. See broker-run.log if needed."
        return $false
    }
}

function Start-SearxngServices {
    if (![IO.File]::Exists($RunScript)) { throw "SearXNG launcher not found: $RunScript" }

    # Check the Web port first so a foreign owner never starts the optional service.
    $Inventory = @(Get-SearxngProcessInventory -Root $Root)
    $Web = Get-SearxngPortState -Root $Root -Role Web -Port 8888 -Inventory $Inventory
    if ($Web.State -eq "Foreign") { throw "Port 8888 belongs to another process; it was left untouched." }

    $BrokerReady = Start-OptionalBroker
    $Inventory = @(Get-SearxngProcessInventory -Root $Root)
    $Web = Get-SearxngPortState -Root $Root -Role Web -Port 8888 -Inventory $Inventory
    if ($Web.State -eq "Foreign") { throw "Port 8888 belongs to another process; it was left untouched." }
    if ($Web.State -eq "Owned" -and (Test-ManagedResponse $Url)) {
        Write-Host "SearXNG is already running: $Url"
        return
    }

    $Worker = $null
    if (!($Inventory | Where-Object Role -eq "Web")) {
        foreach ($Path in @($Log, $ErrLog)) {
            Protect-LogFile -Path $Path
            foreach ($Index in @(1, 2, 3)) { Protect-LogFile -Path "$Path.$Index" }
            Rotate-LogFile -Path $Path
        }
        $Options = if ($BrokerReady) { @() } else { @("-BrokerMode", "Disabled") }
        $Worker = Start-ManagedWorker -Script $RunScript -Options $Options -OutLog $Log -ErrorLog $ErrLog -Marker $PidFile
    }
    if (!(Wait-ManagedReady -Role Web -Port 8888 -Address $Url -Seconds 35 -Launcher $Worker)) {
        throw "SearXNG did not respond. Check logs: $Log and $ErrLog"
    }
    Write-Host "SearXNG started: $Url"
}

try {
    Invoke-SearxngLifecycle -Root $Root -Action { Start-SearxngServices }
    exit 0
} catch {
    Write-Host $_.Exception.Message
    exit 1
}
