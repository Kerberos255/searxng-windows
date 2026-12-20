function Test-ApiPoolEnabled {
    param(
        [string]$Root = "$env:USERPROFILE\Apps\searxng-windows"
    )

    $SettingsPath = Join-Path $Root "config\settings.yml"
    if (![System.IO.File]::Exists($SettingsPath)) {
        return $false
    }

    $InsideApiPool = $false
    foreach ($RawLine in Get-Content -LiteralPath $SettingsPath) {
        $Line = $RawLine.Trim()
        $NormalizedLine = $Line.Replace('"', '').Replace("'", '')

        if ($NormalizedLine -eq "- name: api pool") {
            $InsideApiPool = $true
            continue
        }

        if ($InsideApiPool -and $NormalizedLine.StartsWith("- name:")) {
            break
        }

        if ($InsideApiPool -and $Line -match '^disabled:\s*(true|false)\s*$') {
            return $Matches[1].ToLowerInvariant() -eq "false"
        }
    }

    return $false
}

function Resolve-ApiPoolEnvFile {
    param([string]$Root, [string]$EnvFile)
    if (!$EnvFile) { return (Join-Path $Root "config\api-pool.env") }
    if (![IO.Path]::IsPathRooted($EnvFile)) { $EnvFile = Join-Path $Root $EnvFile }
    return [IO.Path]::GetFullPath($EnvFile)
}

function Get-ApiPoolProviderState {
    param([string]$Root, [string]$EnvFile)
    $Python = Join-Path $Root ".venv\Scripts\python.exe"
    $Probe = Join-Path $Root "scripts\probe-api-pool.py"
    if (![IO.File]::Exists($Python) -or ![IO.File]::Exists($Probe)) { return "Unavailable" }

    $PreviousEnvFile = [Environment]::GetEnvironmentVariable("API_POOL_ENV_FILE")
    try {
        $env:API_POOL_ENV_FILE = Resolve-ApiPoolEnvFile -Root $Root -EnvFile $EnvFile
        & $Python -I $Probe *> $null
        switch ($LASTEXITCODE) {
            0 { return "Configured" }
            10 { return "Unconfigured" }
            default { return "Unavailable" }
        }
    } catch { return "Unavailable" }
    finally { [Environment]::SetEnvironmentVariable("API_POOL_ENV_FILE", $PreviousEnvFile) }
}
