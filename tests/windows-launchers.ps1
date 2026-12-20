# Regression tests for Windows PowerShell 5.1 and CMD launchers.
$ErrorActionPreference = "Stop"
$SourceRoot = Split-Path -Parent $PSScriptRoot
$Fixture = Join-Path ([IO.Path]::GetTempPath()) ("searxng spaces 中文 " + [guid]::NewGuid().ToString("N"))
$PreviousCI = $env:CI
$env:CI = "true"

function Assert-Launch {
    param([string]$Name, [int]$Code, [string]$Message)
    $SavedPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $Output = (& (Join-Path $Fixture $Name) 2>&1 | Out-String)
        $ExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $SavedPreference
    }
    if ($ExitCode -ne $Code -or !$Output.Contains($Message)) {
        throw "$Name returned $ExitCode (expected $Code): $Output"
    }
    if ($Output -match "Illegales Zeichen|Illegal characters") {
        throw "$Name still raises an invalid-path error: $Output"
    }
    Write-Host "PASS $Name [$Message]"
}

function Copy-IsolatedScript {
    param([string]$Name)
    $Text = [IO.File]::ReadAllText((Join-Path $SourceRoot "scripts\$Name"))
    $Text = $Text.Replace("8888", [string]$WebPort).Replace("8890", [string]$BrokerPort)
    if ($Text -match '8888|8890') { throw "Default service port escaped fixture remapping." }
    [IO.File]::WriteAllText((Join-Path $Fixture "scripts\$Name"), $Text)
}

# Reserve two different ephemeral ports while selecting them. No application
# ever binds these test ports; the fake foreground child only writes a marker.
$PortA = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$PortB = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
try {
    $PortA.Start(); $PortB.Start()
    $WebPort = $PortA.LocalEndpoint.Port
    $BrokerPort = $PortB.LocalEndpoint.Port
} finally {
    $PortA.Stop(); $PortB.Stop()
}
if ($WebPort -in @(8888, 8890) -or $BrokerPort -in @(8888, 8890)) {
    throw "Refusing to use default ports in quote fixture."
}

try {
    New-Item -ItemType Directory -Force -Path (Join-Path $Fixture "scripts"), (Join-Path $Fixture "config") | Out-Null
    foreach ($Name in @("start-searxng.cmd", "check-searxng.cmd", "stop-searxng.cmd")) {
        Copy-Item -LiteralPath (Join-Path $SourceRoot $Name) -Destination (Join-Path $Fixture $Name)
    }
    foreach ($Name in @("start.ps1", "check.ps1", "stop.ps1")) {
        Copy-IsolatedScript $Name
    }
    Assert-Launch "start-searxng.cmd" 1 "API Pool helper not found:"
    Assert-Launch "check-searxng.cmd" 1 "API Pool helper not found:"
    Copy-IsolatedScript "process-identity.ps1"
    Assert-Launch "stop-searxng.cmd" 0 "No verified local SearXNG or API Pool processes found."

    Copy-IsolatedScript "api-pool.ps1"
    [IO.File]::WriteAllText((Join-Path $Fixture "config\settings.yml"), "engines:`r`n  - name: api pool`r`n    disabled: true`r`n")
    $FakeRun = @'
param([string]$Root)
[IO.File]::WriteAllText((Join-Path $Root "child-root.txt"), $Root)
'@
    [IO.File]::WriteAllText((Join-Path $Fixture "scripts\run.ps1"), $FakeRun)

    # The fake child exits without listening: startup should fail after writing the captured argument.
    Assert-Launch "start-searxng.cmd" 1 "SearXNG did not respond"
    $Captured = Join-Path $Fixture "child-root.txt"
    if (![IO.File]::Exists($Captured)) {
        $Err = Join-Path $Fixture "searxng-run.err.log"
        $Details = if ([IO.File]::Exists($Err)) { [IO.File]::ReadAllText($Err) } else { "No stderr log" }
        throw "Child process did not receive Root: $Details"
    }
    $Actual = [IO.Path]::GetFullPath([IO.File]::ReadAllText($Captured)).TrimEnd('\')
    $Expected = [IO.Path]::GetFullPath($Fixture).TrimEnd('\')
    if (![string]::Equals($Actual, $Expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Corrupt argument in child: expected '$Expected', got '$Actual'"
    }
    Write-Host "PASS native child argument quoting with spaces and Unicode."

    # Bracket paths are legal on Windows but unsupported by PS 5.1 Start-Process
    # log redirection. The launcher must give a readable error, not a stack trace.
    $OriginalFixture = $Fixture
    $BracketFixture = Join-Path ([IO.Path]::GetTempPath()) ("searxng [brackets] " + [guid]::NewGuid().ToString("N"))
    try {
        $Fixture = $BracketFixture
        New-Item -ItemType Directory -Force -Path (Join-Path $Fixture "scripts") | Out-Null
        Copy-Item -LiteralPath (Join-Path $SourceRoot "start-searxng.cmd") -Destination (Join-Path $Fixture "start-searxng.cmd")
        Copy-IsolatedScript "start.ps1"
        Assert-Launch "start-searxng.cmd" 1 "Unsupported installation directory: square brackets"
        Write-Host "PASS unsupported bracket path reports actionable error."
    } finally {
        $Fixture = $OriginalFixture
        if ([IO.Directory]::Exists($BracketFixture)) {
            Remove-Item -LiteralPath $BracketFixture -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
} finally {
    $env:CI = $PreviousCI
    if ([IO.Directory]::Exists($Fixture)) {
        Remove-Item -LiteralPath $Fixture -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Expected negative-case launcher exits must not fail the enclosing CI step.
$global:LASTEXITCODE = 0
