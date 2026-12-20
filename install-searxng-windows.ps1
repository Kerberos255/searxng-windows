param(
    [string]$Root = "$env:USERPROFILE\Apps\searxng-windows",
    [string]$RuntimePython = "python",
    [string]$Repo = "Kerberos255/searxng-windows",
    [string]$Ref = "",
    [string]$PackagePath = "",
    [string]$PackageSha256 = ""
)
$ErrorActionPreference = "Stop"
function Install-FromPackage([string]$Directory) {
    $Script = Join-Path $Directory "scripts\install.ps1"
    if (![IO.File]::Exists($Script)) { throw "Missing scripts\install.ps1 in the release package." }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script -Root $Root -RuntimePython $RuntimePython
    if ($LASTEXITCODE -ne 0) { throw "SearXNG installation failed (exit $LASTEXITCODE)." }
}

# The multi-file release package includes its own reviewed installer and locks.
if (!$Ref -and !$PackagePath -and !$PackageSha256 -and [IO.File]::Exists((Join-Path $PSScriptRoot "config\upstream.lock.json"))) {
    Install-FromPackage $PSScriptRoot
    exit 0
}
if ($Repo -cne "Kerberos255/searxng-windows") { throw "Use the official release repository." }
if ($PackageSha256 -and $PackageSha256 -notmatch '^[0-9a-fA-F]{64}$') {
    throw "Expected a full package SHA256."
}
$TempRoot = Join-Path ([IO.Path]::GetTempPath()) ("searxng-windows-install-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $TempRoot | Out-Null
try {
    $Zip = Join-Path $TempRoot "wrapper.zip"
    if ($PackagePath) {
        if (!$PackageSha256) { throw "A local or CI archive needs its independently obtained SHA256." }
        Copy-Item -LiteralPath $PackagePath -Destination $Zip
    } elseif ($Ref -match '^[0-9a-fA-F]{40}$') {
        if (!$PackageSha256) { throw "A commit archive needs its independently obtained SHA256." }
        Invoke-WebRequest -Uri "https://codeload.github.com/$Repo/zip/$Ref" -OutFile $Zip -UseBasicParsing
    } else {
        $Url = "https://api.github.com/repos/$Repo/releases/latest"
        if ($Ref) {
            if ($Ref -notmatch '^v\d+\.\d+\.\d+(?:-[0-9a-zA-Z.-]+)?$') { throw "Invalid release tag." }
            $Url = "https://api.github.com/repos/$Repo/releases/tags/$Ref"
        }
        $Release = Invoke-RestMethod -Uri $Url -Headers @{Accept="application/vnd.github+json"; "User-Agent"="searxng-windows-installer"}
        $Tag = [string]$Release.tag_name
        if ($Tag -notmatch '^v\d+\.\d+\.\d+(?:-[0-9a-zA-Z.-]+)?$' -or ($Ref -and $Ref -cne $Tag)) { throw "Unexpected release tag." }
        $Name = "searxng-windows-$Tag.zip"
        $Assets = @($Release.assets | Where-Object { $_.name -ceq $Name })
        if ($Assets.Count -ne 1 -or ([string]$Assets[0].digest) -notmatch '^sha256:([0-9a-fA-F]{64})$') {
            throw "Release $Tag does not provide a verifiable package digest. Use the original ZIP and an independently verified SHA256."
        }
        $Published = ([string]$Assets[0].digest).Substring(7)
        if ($PackageSha256 -and $PackageSha256 -ine $Published) { throw "Package and release digests do not match." }
        $PackageSha256 = $Published
        Invoke-WebRequest -Uri "https://github.com/$Repo/releases/download/$Tag/$Name" -OutFile $Zip -UseBasicParsing
    }
    $File = [IO.File]::OpenRead($Zip)
    $Hasher = [Security.Cryptography.SHA256]::Create()
    try {
        $ActualDigest = [BitConverter]::ToString($Hasher.ComputeHash($File)).Replace("-", "")
    } finally {
        $File.Dispose()
        $Hasher.Dispose()
    }
    if ($ActualDigest -ine $PackageSha256) {
        throw "Installer package SHA256 mismatch; nothing was extracted."
    }
    $Extract = Join-Path $TempRoot "extract"
    New-Item -ItemType Directory -Path $Extract | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Extract)
    $Directories = @(Get-ChildItem -LiteralPath $Extract -Directory)
    if ($Directories.Count -ne 1) { throw "Invalid release package layout." }
    Install-FromPackage $Directories[0].FullName
} finally {
    Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
