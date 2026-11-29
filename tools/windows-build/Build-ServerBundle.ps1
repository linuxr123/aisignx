<#
.SYNOPSIS
    Build the self-contained Windows server bundle: Python 3.14 (embeddable), the AiSignX server, its libraries,
    ffmpeg/ffprobe and WinSW. Output: dist-server\AiSignX-Server-<version>\ and
    dist-server\AiSignX-Server-<version>-portable.zip (both ignored by git).

.DESCRIPTION
    Steps, all in a new folder under %TEMP% (moved to dist-server only when every step worked):
      1. Get-Sources.ps1: download and check the pinned third-party files (packaging\windows\sources.json).
      2. Unpack the Python embeddable zip into python\ and write python314._pth (see below).
      3. pip install --target python\site-packages -r server\requirements.txt with --require-hashes,
         --only-binary :all: and --no-deps, for CPython 3.14 win_amd64. The pip is the one in server\.venv
         (installed from the hashed lock; -PipPython picks another). It runs isolated (-I, --isolated: no pip.ini,
         no PIP_* variables), so nothing unhashed is installed. Console-script folders (bin\, share\) are removed:
         their .exe launchers point at the build machine's Python.
      4. Copy server\ to app\ with the excludes of scripts\install-server.ps1 (no tests, .venv, instance, uploads,
         backups, downloads, logs, plugin-cache, __pycache__, .pytest_cache, *.pyc, *.db, .env), plus .venv* so a
         spare venv such as .venv314 is never copied.
      5. compileall app\ and site-packages\ with the bundled Python and --invalidation-mode unchecked-hash: the
         .pyc files are used as they are, never re-checked or rewritten, so the program folder can be read-only.
      6. ffmpeg\ffmpeg.exe, ffmpeg\ffprobe.exe (with the build's LICENSE and README.txt), winsw\WinSW-x64.exe.
      7. AiSignX-Server.cmd and AiSignX-Flask.cmd, which run the bundle as a portable server.
      8. bundle_meta.py: components.json (versions and hashes), THIRD-PARTY-NOTICES.txt, SHA256SUMS (last).

    python314._pth (the embeddable package's fixed search path; it replaces PYTHONPATH and the registry):
        python314.zip   the standard library
        .               python\ itself (the .pyd extension modules)
        ..\app          the AiSignX server (aisignx, wsgi.py, migrations)
        site-packages   the libraries
    There is no "import site": with the libraries listed directly, site.py is not needed. Without it there is no
    user site-packages, no sitecustomize and no .pth processing, so nothing outside the bundle can add to the path.
    The build stops if any installed package ships a .pth file (it would be ignored). If a later library needs one,
    add "import site" to the ._pth and document why.

.PARAMETER Version
    Bundle version; default: __version__ in server\aisignx\__init__.py.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Build-ServerBundle.ps1
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$OutDir = '',       # default: <repo>\dist-server
    [string]$CacheDir = '',     # default: tools\windows-build\cache
    [string]$PipPython = '',    # default: server\.venv\Scripts\python.exe
    [switch]$KeepTemp
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = (Resolve-Path (Join-Path $here '..\..')).Path
$server = Join-Path $repo 'server'
if (-not $OutDir) { $OutDir = Join-Path $repo 'dist-server' }
if (-not $CacheDir) { $CacheDir = Join-Path $here 'cache' }
if (-not $PipPython) { $PipPython = Join-Path $server '.venv\Scripts\python.exe' }
if (-not (Test-Path -LiteralPath $PipPython)) { throw "No Python with pip at $PipPython (use -PipPython)." }

function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$What) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)." }
}

if (-not $Version) {
    $m = Select-String -LiteralPath (Join-Path $server 'aisignx\__init__.py') -Pattern '^__version__\s*=\s*"([^"]+)"'
    if (-not $m) { throw 'No __version__ in server\aisignx\__init__.py' }
    $Version = $m.Matches[0].Groups[1].Value
}
if ($Version -notmatch '^[0-9A-Za-z.+-]+$') { throw "Bad version: $Version" }
$name = "AiSignX-Server-$Version"

# 1. Sources.
$src = & (Join-Path $here 'Get-Sources.ps1') -CacheDir $CacheDir
$pyVer = [version]$src.Sources.python.version
$pyTag = "$($pyVer.Major)$($pyVer.Minor)"

$work = Join-Path ([IO.Path]::GetTempPath()) ("aisignx-bundle-" + [guid]::NewGuid().ToString('N'))
$root = Join-Path $work $name
New-Item -ItemType Directory -Path $root | Out-Null
Write-Host "Building $name in $work"
try {
    # 2. Python.
    $py = Join-Path $root 'python'
    [IO.Compression.ZipFile]::ExtractToDirectory($src.PythonZip, $py)
    $pth = @(
        "python$pyTag.zip", '.', '..\app', 'site-packages',
        '# AiSignX: no "import site". The libraries are listed above, so site.py is not needed, and without it',
        '# no user site-packages, sitecustomize or .pth file can add to the path (tools\windows-build\Build-ServerBundle.ps1).'
    )
    [IO.File]::WriteAllText((Join-Path $py "python$pyTag._pth"), (($pth -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))
    $pyExe = Join-Path $py 'python.exe'

    # 3. Libraries.
    $site = Join-Path $py 'site-packages'
    $report = Join-Path $work 'pip-report.json'
    Invoke-Native $PipPython @('-I', '-m', 'pip', 'install', '--isolated', '--disable-pip-version-check', '--no-input',
        '--target', $site, '--python-version', "$($pyVer.Major).$($pyVer.Minor)", '--implementation', 'cp',
        '--platform', 'win_amd64', '--only-binary', ':all:', '--no-deps', '--require-hashes', '--no-compile',
        '--report', $report, '-r', (Join-Path $server 'requirements.txt')) 'pip install'
    foreach ($d in 'bin', 'share') { $p = Join-Path $site $d; if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force } }
    $pthFiles = @(Get-ChildItem -LiteralPath $site -Filter *.pth -File)
    if ($pthFiles.Count) { throw "Packages ship .pth files, which this bundle ignores: $($pthFiles.Name -join ', ')" }
    $pipVersion = (@(& $PipPython -I -m pip --version)[0]) -replace ' from .*\(', ' ('

    # 4. The server.
    $app = Join-Path $root 'app'
    $xd = @('.venv', 'instance', 'uploads', 'backups', 'downloads', 'logs', 'plugin-cache', 'tests') | ForEach-Object { Join-Path $server $_ }
    & robocopy.exe $server $app /E /NFL /NDL /NJH /NJS /NP /XD @($xd + @('__pycache__', '.pytest_cache', '.venv*')) /XF *.pyc *.db *.db-* .env | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying the server failed (robocopy exit code $LASTEXITCODE)." }
    foreach ($must in 'aisignx\__init__.py', 'wsgi.py', 'migrations\env.py') {
        if (-not (Test-Path -LiteralPath (Join-Path $app $must))) { throw "app\$must is missing after the copy." }
    }
    foreach ($never in 'tests', '.venv', 'instance', 'uploads', '.env') {
        if (Test-Path -LiteralPath (Join-Path $app $never)) { throw "app\$never must not be in the bundle." }
    }

    # 5. Bytecode, made by the bundled Python itself (the .pyc format is per Python version).
    foreach ($pair in @(@($app, 'app'), @($site, 'python\site-packages'))) {
        Invoke-Native $pyExe @('-I', '-m', 'compileall', '-q', '-j', '0', '--invalidation-mode', 'unchecked-hash',
            '-s', $pair[0], '-p', $pair[1], $pair[0]) "compileall $($pair[1])"
    }

    # 6. ffmpeg and WinSW.
    $ffDir = Join-Path $root 'ffmpeg'
    New-Item -ItemType Directory -Path $ffDir | Out-Null
    $zip = [IO.Compression.ZipFile]::OpenRead($src.FfmpegZip)
    try {
        foreach ($want in 'bin/ffmpeg.exe', 'bin/ffprobe.exe', 'LICENSE', 'README.txt') {
            $entry = @($zip.Entries | Where-Object { $_.FullName -match ('^[^/]+/' + [regex]::Escape($want) + '$') })
            if ($entry.Count -ne 1) { throw "$want not found in $(Split-Path $src.FfmpegZip -Leaf)" }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry[0], (Join-Path $ffDir (Split-Path $want -Leaf)))
        }
    } finally { $zip.Dispose() }
    $wsDir = Join-Path $root 'winsw'
    New-Item -ItemType Directory -Path $wsDir | Out-Null
    Copy-Item -LiteralPath $src.WinSW -Destination (Join-Path $wsDir 'WinSW-x64.exe')
    Copy-Item -LiteralPath $src.WinSWLicense -Destination (Join-Path $wsDir 'LICENSE.txt')

    # 7. Portable launchers. Data goes to data\ beside them unless AISIGNX_INSTANCE_DIR is set; settings come from
    #    data\aisignx.env when that file exists (else app\.env, as on any install).
    $cmdHead = @(
        '@echo off', 'setlocal',
        'if not defined AISIGNX_INSTANCE_DIR set "AISIGNX_INSTANCE_DIR=%~dp0data\instance"',
        'if not defined AISIGNX_ENV_FILE if exist "%~dp0data\aisignx.env" set "AISIGNX_ENV_FILE=%~dp0data\aisignx.env"',
        'if not defined AISIGNX_FFMPEG set "AISIGNX_FFMPEG=%~dp0ffmpeg\ffmpeg.exe"',
        'if not defined AISIGNX_FFPROBE set "AISIGNX_FFPROBE=%~dp0ffmpeg\ffprobe.exe"'
    )
    $ascii = New-Object Text.ASCIIEncoding
    [IO.File]::WriteAllText((Join-Path $root 'AiSignX-Server.cmd'), (($cmdHead + @(
        'rem Run the server: AiSignX-Server.cmd [--http-port N] [--https-port N] (see python -m aisignx.service_entry --help)',
        '"%~dp0python\python.exe" -I -m aisignx.service_entry %*', 'exit /b %ERRORLEVEL%')) -join "`r`n") + "`r`n", $ascii)
    [IO.File]::WriteAllText((Join-Path $root 'AiSignX-Flask.cmd'), (($cmdHead + @(
        'rem Admin commands: AiSignX-Flask.cmd check, AiSignX-Flask.cmd db upgrade, ...',
        '"%~dp0python\python.exe" -I -m flask --app wsgi %*', 'exit /b %ERRORLEVEL%')) -join "`r`n") + "`r`n", $ascii)

    # 8. components.json, THIRD-PARTY-NOTICES.txt, SHA256SUMS.
    $info = Join-Path $work 'info.json'
    $sourcesFile = (Resolve-Path (Join-Path $here '..\..\packaging\windows\sources.json')).Path
    [IO.File]::WriteAllText($info, (@{ version = $Version; pip = $pipVersion; sources_file = $sourcesFile; pip_report_file = $report } | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
    Invoke-Native $pyExe @('-I', (Join-Path $here 'bundle_meta.py'), '--root', $root, '--info', $info) 'bundle_meta.py'
    Invoke-Native $pyExe @('-I', (Join-Path $here 'bundle_meta.py'), '--verify', $root) 'SHA256SUMS check'

    # Output.
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $OutDir = (Resolve-Path -LiteralPath $OutDir).Path
    $dest = Join-Path $OutDir $name
    $zipOut = Join-Path $OutDir "$name-portable.zip"
    foreach ($old in $dest, $zipOut, "$zipOut.sha256") { if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Recurse -Force } }
    [IO.Compression.ZipFile]::CreateFromDirectory($root, $zipOut, [IO.Compression.CompressionLevel]::Optimal, $true)
    $zipHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipOut).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText("$zipOut.sha256", "$zipHash  $name-portable.zip`n", $ascii)
    Move-Item -LiteralPath $root -Destination $dest
    Write-Host "Bundle:   $dest"
    Write-Host "Portable: $zipOut ($([math]::Round((Get-Item -LiteralPath $zipOut).Length / 1MB)) MB, SHA-256 $zipHash)"
} finally {
    if (-not $KeepTemp -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse -Force }
}
