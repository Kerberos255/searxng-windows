param(
    [string]$Root = "$env:USERPROFILE\Apps\searxng-windows",
    [string]$ProxyUrl = "",
    [ValidateSet("", "Disabled")][string]$BrokerMode = ""
)

$ErrorActionPreference = "Stop"

$Searxng = Join-Path $Root "searxng"
$VenvPython = Join-Path $Root ".venv\Scripts\python.exe"
$Settings = Join-Path $Root "config\settings.yml"

if (![System.IO.File]::Exists($VenvPython)) {
    Write-Host "Python venv not found: $VenvPython"
    exit 1
}

if (![System.IO.File]::Exists($Settings)) {
    Write-Host "settings.yml not found: $Settings"
    exit 1
}

$env:SEARXNG_SETTINGS_PATH = $Settings
# The patched local engine imports the same auth helper as the Broker.
$env:PYTHONPATH = $Root
$env:PYTHONUTF8 = "1"
if ($BrokerMode -eq "Disabled") { $env:SEARXNG_WINDOWS_BROKER_DISABLED = "1" }

if ($ProxyUrl) {
    $env:HTTP_PROXY = $ProxyUrl
    $env:HTTPS_PROXY = $ProxyUrl
    $env:ALL_PROXY = $ProxyUrl
    $env:http_proxy = $ProxyUrl
    $env:https_proxy = $ProxyUrl
    $env:all_proxy = $ProxyUrl
    $env:NO_PROXY = "127.0.0.1,localhost"
    $env:no_proxy = "127.0.0.1,localhost"
    Write-Host "Using configured outbound proxy."
}

Set-Location -LiteralPath $Searxng

Write-Host "Starting SearXNG on http://127.0.0.1:8888 ..."
& $VenvPython "searx\webapp.py"
