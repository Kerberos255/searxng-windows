param(
    [string]$Root = "$env:USERPROFILE\Apps\searxng-windows",
    [string]$RuntimePython = "python",
    [switch]$Update
)
$ErrorActionPreference = "Stop"
$Base = Get-Command $RuntimePython -CommandType Application -ErrorAction Stop | Select-Object -First 1
$ArgsForInstall = @("-I", (Join-Path $PSScriptRoot "install_locked.py"), "--root", $Root)
if ($Update) { $ArgsForInstall += "--update" }
& $Base.Source @ArgsForInstall
exit $LASTEXITCODE
