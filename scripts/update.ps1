param(
    [string]$Root = "$env:USERPROFILE\Apps\searxng-windows",
    [string]$RuntimePython = "python"
)
$ErrorActionPreference = "Stop"
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "install.ps1") -Root $Root -RuntimePython $RuntimePython -Update
exit $LASTEXITCODE
