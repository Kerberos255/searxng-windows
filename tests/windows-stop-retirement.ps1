# Negatively exercise retirement without real CIM, handles, ports or child processes.
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/process-identity.ps1')

$Created = [datetime]'2026-01-01'
$Target = [pscustomobject]@{
    ProcessId = 44321; CreationDate = $Created; ExecutablePath = 'fixture-python.exe'
    CommandLine = 'fixture-python.exe test-fixture.py'; ParentProcessId = 33
}
function New-FixtureRow($Date,$Command) {
    [pscustomobject]@{
        CreationDate = $Date; ExecutablePath = $Target.ExecutablePath
        CommandLine = $Command; ParentProcessId = $Target.ParentProcessId; ProcessId = $Target.ProcessId
    }
}
function Get-CimInstance {
    [CmdletBinding()] param($ClassName,$Filter)
    if ($Filter -ne 'ProcessId = 44321' -or $ClassName -ne 'Win32_Process') { throw 'Unexpected query' }
    $script:Reads++
    switch ($script:Mode) {
        'gone-tuple' { if ($script:Reads -le 3) { New-FixtureRow $Created '' } }
        'reused' { New-FixtureRow $Created.AddSeconds(1) 'unrelated' }
        'live-tuple' { New-FixtureRow $Created '' }
        'partial' { New-FixtureRow $null '' }
        { $_ -in @('gone-pin','gone-error') } { if ($script:Reads -le 2) { $Target } }
        { $_ -in @('live-pin','live-error','alive-ok') } { $Target }
        'inspect' { if ($script:Reads -eq 1) { $Target } else { throw 'Synthetic CIM unavailable' } }
        default { throw 'Unexpected fixture case' }
    }
}
function Stop-SearxngPinnedProcess {
    param($Current)
    $script:PinCalls++
    if ($Current.CommandLine -cne $Target.CommandLine -or $Current.CreationDate -ne $Target.CreationDate) {
        $script:UnexpectedTermination = $true
        throw 'Unsafe native call attempted'
    }
    if ($script:Mode -in @('gone-error','live-error')) { throw 'Synthetic native failure' }
    return ($script:Mode -eq 'alive-ok')
}

$Cases = @(
    @('gone-tuple',$true,0), @('reused',$true,0), @('live-tuple',$false,0), @('partial',$false,0),
    @('gone-pin',$true,1), @('gone-error',$true,1), @('live-pin',$false,1), @('live-error','throw',1),
    @('inspect','throw',1), @('alive-ok',$true,1)
)
foreach ($Case in $Cases) {
    $script:Mode = $Case[0]
    $script:Reads = $script:PinCalls = 0
    $script:UnexpectedTermination = $false
    $Clock = [Diagnostics.Stopwatch]::StartNew()
    try { $Actual = Stop-SearxngOwnedProcess $Target } catch { $Actual = 'throw' }
    if ($Case[1] -is [bool]) {
        if ($Actual -isnot [bool] -or $Actual -ne $Case[1]) { throw "$($Case[0]) returned $Actual" }
    } elseif ($Actual -cne 'throw') { throw "$($Case[0]) did not throw" }
    if ($script:UnexpectedTermination -or $script:PinCalls -ne $Case[2] -or $Clock.ElapsedMilliseconds -gt 5000) {
        throw "$($Case[0]) made an unsafe stop call or exceeded the retirement test budget"
    }
    Write-Host "PASS $($Case[0])"
}
