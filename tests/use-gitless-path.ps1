# Limit only this test process and its children, never the machine/user PATH.
param([Parameter(Mandatory=$true)][string]$RuntimePython)
$PythonDir = Split-Path -Parent $RuntimePython
$env:Path = "$PythonDir;$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\Wbem;$env:SystemRoot\System32\WindowsPowerShell\v1.0"
& $RuntimePython -c "import shutil, sys; sys.exit(shutil.which('git') is not None)"
if ($LASTEXITCODE -ne 0) { throw "Git-free test precondition failed." }
