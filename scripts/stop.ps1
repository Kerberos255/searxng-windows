param(
    [string]$Root = "$env:USERPROFILE\Apps\searxng-windows",
    [switch]$ProbeOnly
)
$ErrorActionPreference = "Stop"

try {
    . (Join-Path $PSScriptRoot 'process-identity.ps1')
    $RootFull = Resolve-SearxngRoot $Root
    if ($ProbeOnly) {
        $Present = @(Get-SearxngProcessInventory -Root $RootFull)
        if ($Present.Count) { exit 10 }
        exit 0
    }

    $Result = Invoke-SearxngLifecycle -Root $RootFull -Action {
        $Owned = @(Get-SearxngProcessInventory -Root $RootFull)
        $Failed = $false
        $Targets = @($Owned | Sort-Object -Property CreationDate -Descending)
        foreach ($Process in $Targets) {
            try {
                if (!(Stop-SearxngOwnedProcess -Target $Process)) {
                    Write-Warning "Process $($Process.ProcessId) changed identity or owner and was not stopped."
                    $Failed = $true
                }
            } catch {
                Write-Warning "Could not stop verified process $($Process.ProcessId)."
                $Failed = $true
            }
        }

        foreach ($Role in @('Web','Broker')) {
            $Port = if ($Role -eq 'Web') { 8888 } else { 8890 }
            $Wait = [Diagnostics.Stopwatch]::StartNew()
            do {
                $Now = @(Get-SearxngProcessInventory -Root $RootFull)
                $PortState = Get-SearxngPortState -Root $RootFull -Role $Role -Port $Port -Inventory $Now
                if ($PortState.State -eq 'Foreign') {
                    Write-Warning "Port $Port has an unrelated or unverified listener; it was not stopped."
                }
                $Remaining = @($Now | Where-Object { $_.Role -eq $Role })
                if (!$Remaining.Count) { break }
                if ($Wait.ElapsedMilliseconds -ge 2000) {
                    Write-Warning "A matching $Role process still exists; retry stop after inspection."
                    $Failed = $true
                    break
                }
                Start-Sleep -Milliseconds 100
            } while ($true)
        }

        foreach ($Name in @('searxng.pid','broker.pid')) {
            $Path = Join-Path $RootFull $Name
            if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { continue }
            $Recorded = 0
            if (![int]::TryParse([string](Get-Content -LiteralPath $Path -TotalCount 1), [ref]$Recorded) -or $Recorded -lt 1) {
                Write-Warning "Invalid $Name; kept for inspection."
            } elseif (!(Get-Process -Id $Recorded -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $Path -Force
            } else {
                Write-Warning "$Name refers to a live or unverified PID; kept for inspection."
            }
        }
        if ($Failed) { return 1 }
        if ($Owned.Count) { Write-Host 'Verified local SearXNG and API Pool processes are stopped.' }
        else { Write-Host 'No verified local SearXNG or API Pool processes found.' }
        return 0
    }
    exit $Result
} catch {
    Write-Error "Unable to securely stop SearXNG: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}
