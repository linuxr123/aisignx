<#
.SYNOPSIS
    Download the third-party files for the Windows server bundle into a cache folder, and check them.

.DESCRIPTION
    Reads packaging\windows\sources.json: the Python embeddable zip, WinSW and its licence, and with -Ffmpeg also the
    gyan.dev ffmpeg build. ffmpeg is not part of the bundle (the setup program downloads it from its publisher at
    install time); Test-Bundle.ps1 uses -Ffmpeg to test media handling with the pinned build, outside the bundle.
    Every file is checked against its size and SHA-256; a mismatch stops the script and the file is deleted.
    A file already in the cache with the right hash is not downloaded again.

    It also checks the Authenticode signature of python.exe, pythonw.exe, python3.dll and python314.dll inside the
    Python zip: each must be Valid and signed by the Python Software Foundation (the subject in sources.json).

    The cache (default tools\windows-build\cache) is in .gitignore. Nothing here runs a downloaded file.

    Returns an object with the full path of each checked file (used by Build-ServerBundle.ps1).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Get-Sources.ps1 [-Ffmpeg]
#>
[CmdletBinding()]
param(
    [string]$CacheDir = '',      # default: tools\windows-build\cache
    [string]$SourcesFile = '',   # default: packaging\windows\sources.json
    [switch]$Ffmpeg              # also fetch the pinned ffmpeg zip (for Test-Bundle.ps1; never bundled)
)
# ($PSScriptRoot is empty in parameter defaults on Windows PowerShell 5.1, so the defaults are set here.)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $CacheDir) { $CacheDir = Join-Path $here 'cache' }
if (-not $SourcesFile) { $SourcesFile = Join-Path $here '..\..\packaging\windows\sources.json' }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # the progress bar makes Invoke-WebRequest very slow on PowerShell 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Get-Sha256([string]$Path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() }

function Get-CheckedFile([string]$Url, [string]$Name, [string]$Sha256, [long]$Size = -1) {
    if ($Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Bad file name in sources.json: $Name" }
    if ($Sha256 -notmatch '^[0-9a-f]{64}$') { throw "Bad sha256 for $Name in sources.json" }
    if (-not $Url.StartsWith('https://')) { throw "Only https:// downloads are allowed: $Url" }
    $path = Join-Path $CacheDir $Name
    if (Test-Path -LiteralPath $path) {
        if ((Get-Sha256 $path) -eq $Sha256) { Write-Host "cached   $Name"; return $path }
        Write-Warning "$Name in the cache has the wrong hash; downloading it again."
        Remove-Item -LiteralPath $path -Force
    }
    $part = "$path.part"
    if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
    Write-Host "download $Url"
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $part
    $got = Get-Sha256 $part
    $len = (Get-Item -LiteralPath $part).Length
    if ($got -ne $Sha256 -or ($Size -ge 0 -and $len -ne $Size)) {
        Remove-Item -LiteralPath $part -Force
        throw "Hash mismatch for ${Name}: expected $Sha256 ($Size bytes), got $got ($len bytes). Refusing it."
    }
    Move-Item -LiteralPath $part -Destination $path
    return $path
}

function Test-PythonSignatures($Zip, $Spec) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("aisignx-sig-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
        try {
            foreach ($name in $Spec.signed_files) {
                $entry = $archive.Entries | Where-Object { $_.FullName -eq $name }
                if (-not $entry) { throw "$name is missing from $(Split-Path $Zip -Leaf)" }
                $out = Join-Path $tmp $name
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $out)
                $sig = Get-AuthenticodeSignature -LiteralPath $out
                if ($sig.Status -ne 'Valid') { throw "Authenticode signature of $name is $($sig.Status), not Valid." }
                if ($sig.SignerCertificate.Subject -ne $Spec.authenticode_subject) {
                    throw "$name is signed by '$($sig.SignerCertificate.Subject)', not the Python Software Foundation."
                }
                Write-Host "signed   $name ($($sig.SignerCertificate.Subject.Split(',')[0]))"
            }
        } finally { $archive.Dispose() }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
}

$sources = Get-Content -LiteralPath $SourcesFile -Raw -Encoding UTF8 | ConvertFrom-Json
New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null
$CacheDir = (Resolve-Path -LiteralPath $CacheDir).Path

$py = $sources.python; $ws = $sources.winsw; $ff = $sources.ffmpeg
$result = [ordered]@{
    PythonZip     = Get-CheckedFile $py.url $py.file $py.sha256 $py.size
    WinSW         = Get-CheckedFile $ws.url $ws.file $ws.sha256 $ws.size
    WinSWLicense  = Get-CheckedFile $ws.license_url $ws.license_file $ws.license_sha256
    FfmpegZip     = $null
    Sources       = $sources
}
if ($Ffmpeg) { $result.FfmpegZip = Get-CheckedFile $ff.url $ff.file $ff.sha256 $ff.size }
Test-PythonSignatures $result.PythonZip $py
Write-Host "All sources match sources.json."
[pscustomobject]$result
