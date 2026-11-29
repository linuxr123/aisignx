<#
.SYNOPSIS
    Build the self-contained Windows server bundle: Python 3.14 (embeddable), the AiSignX server, its libraries
    and WinSW. Output: dist-server\AiSignX-Server-<version>\ and dist-server\AiSignX-Server-<version>-portable.zip
    (both ignored by git). ffmpeg is not in the bundle: the setup program downloads it at install time from its
    publisher, using the pin in ffmpeg-source.json.

.DESCRIPTION
    The server comes from git, not the working tree: app\ is "git archive <HEAD> server". The build refuses to run
    when "git status --porcelain -- server packaging tools/windows-build" is not empty, unless -AllowDirty is given.
    components.json records the commit and whether the tree was dirty; a dirty build is marked as a dev build.

    Steps, all in a new folder under %TEMP% (moved to dist-server only when every step worked):
      1. Get-Sources.ps1: download and check the pinned third-party files (packaging\windows\sources.json).
      2. Unpack the Python embeddable zip into python\ and write python314._pth (see below).
      3. app\ = "git archive <HEAD> server" (committed files only), without tests\ and whatever the excludes of
         scripts\install-server.ps1 name (instance, uploads, backups, downloads, logs, plugin-cache, *.pyc, *.db,
         .env), should any of it ever be committed.
      4. pip install --target python\site-packages -r app\requirements.txt (the committed lock) with
         --require-hashes, --only-binary :all: and --no-deps, for CPython 3.14 win_amd64. The pip is the one in
         server\.venv (installed from the hashed lock; -PipPython picks another). It runs isolated (-I, --isolated:
         no pip.ini, no PIP_* variables), so nothing unhashed is installed. Console-script folders (bin\, share\)
         are removed: their .exe launchers point at the build machine's Python.
      5. compileall app\ and site-packages\ with the bundled Python and --invalidation-mode unchecked-hash: the
         .pyc files are used as they are, never re-checked or rewritten, so the program folder can be read-only.
      6. winsw\WinSW-x64.exe and its licence. No ffmpeg (see above).
      7. AiSignX-Server.cmd and AiSignX-Flask.cmd (see "Launchers" below).
      8. bundle_meta.py: components.json (versions, hashes, commit), ffmpeg-source.json (the ffmpeg pin, for the
         setup program), THIRD-PARTY-NOTICES.txt, SHA256SUMS (last).

    Launchers: both set FLASK_SKIP_DOTENV=1 (Flask's CLI would otherwise read .env and .flaskenv from the current
    folder and its parents) and run python.exe -I, so the current folder is never on sys.path. AiSignX-Flask.cmd
    passes the absolute --app "%~dp0app\wsgi.py": with a bare "--app wsgi" Flask puts the CURRENT folder first on
    sys.path, so a wsgi.py planted there would run. Settings: AISIGNX_ENV_FILE when it is set; else the path in
    aisignx-env-file.txt beside the launchers (written by the setup program; that settings file names the data
    folders); else portable mode: AISIGNX_INSTANCE_DIR defaults to data\instance beside the launchers, and
    data\aisignx.env is read when it exists. AISIGNX_FFMPEG / AISIGNX_FFPROBE point at tools\ffmpeg\ when the setup
    program put ffmpeg there; otherwise the server looks on PATH.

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
    Bundle version; default: __version__ in server\aisignx\__init__.py at HEAD.

.PARAMETER AllowDirty
    Build although server\, packaging\ or tools\windows-build\ has uncommitted or untracked changes. app\ still
    comes from HEAD; components.json then says "dirty": true and "dev_build": true. Never ship such a build.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Build-ServerBundle.ps1
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$OutDir = '',       # default: <repo>\dist-server
    [string]$CacheDir = '',     # default: tools\windows-build\cache
    [string]$PipPython = '',    # default: server\.venv\Scripts\python.exe
    [switch]$AllowDirty,        # build despite uncommitted changes (marked as a dev build)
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

# The commit the bundle is built from, and whether the files that make the bundle have uncommitted changes.
$commit = [string](@(& git.exe -C $repo rev-parse --verify HEAD)[0])
if ($LASTEXITCODE -ne 0 -or $commit -notmatch '^[0-9a-f]{40}$') { throw 'Not a git checkout (git rev-parse HEAD failed).' }
$status = @(& git.exe -C $repo status --porcelain -- server packaging tools/windows-build)
if ($LASTEXITCODE -ne 0) { throw 'git status failed.' }
$dirty = $status.Count -gt 0
if ($dirty) {
    $status | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }
    if (-not $AllowDirty) {
        throw 'Uncommitted changes in server, packaging or tools\windows-build (listed above). Commit them, or pass -AllowDirty for a dev build.'
    }
    Write-Warning "DEV BUILD: uncommitted changes. app\ still comes from commit $commit; the build scripts and pins are the working copies."
}

if (-not $Version) {
    $m = @(& git.exe -C $repo show "${commit}:server/aisignx/__init__.py") | Select-String -Pattern '^__version__\s*=\s*"([^"]+)"'
    if (-not $m) { throw 'No __version__ in server\aisignx\__init__.py at that commit.' }
    $Version = @($m)[0].Matches[0].Groups[1].Value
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

    # 3. The server, from git: only what is committed at $commit (requirements.txt too).
    $app = Join-Path $root 'app'
    $archive = Join-Path $work 'server.zip'
    $export = Join-Path $work 'export'
    Invoke-Native 'git.exe' @('-C', $repo, 'archive', '--format=zip', '-o', $archive, $commit, 'server') 'git archive'
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $export)
    Move-Item -LiteralPath (Join-Path $export 'server') -Destination $app
    foreach ($d in 'tests', '.venv', 'instance', 'uploads', 'backups', 'downloads', 'logs', 'plugin-cache', '.pytest_cache') {
        $p = Join-Path $app $d
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
    }
    Get-ChildItem -LiteralPath $app -Recurse -Force -Directory -Filter '__pycache__' | Remove-Item -Recurse -Force
    Get-ChildItem -LiteralPath $app -Recurse -Force -File | Where-Object { $_.Name -like '*.pyc' -or $_.Name -like '*.db' -or
        $_.Name -like '*.db-*' -or $_.Name -eq '.env' } | Remove-Item -Force

    # 4. Libraries, from the committed lock.
    $site = Join-Path $py 'site-packages'
    $report = Join-Path $work 'pip-report.json'
    Invoke-Native $PipPython @('-I', '-m', 'pip', 'install', '--isolated', '--disable-pip-version-check', '--no-input',
        '--target', $site, '--python-version', "$($pyVer.Major).$($pyVer.Minor)", '--implementation', 'cp',
        '--platform', 'win_amd64', '--only-binary', ':all:', '--no-deps', '--require-hashes', '--no-compile',
        '--report', $report, '-r', (Join-Path $app 'requirements.txt')) 'pip install'
    foreach ($d in 'bin', 'share') { $p = Join-Path $site $d; if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force } }
    $pthFiles = @(Get-ChildItem -LiteralPath $site -Filter *.pth -File)
    if ($pthFiles.Count) { throw "Packages ship .pth files, which this bundle ignores: $($pthFiles.Name -join ', ')" }
    $pipVersion = (@(& $PipPython -I -m pip --version)[0]) -replace ' from .*\(', ' ('

    foreach ($must in 'aisignx\__init__.py', 'wsgi.py', 'migrations\env.py') {
        if (-not (Test-Path -LiteralPath (Join-Path $app $must))) { throw "app\$must is missing after the export." }
    }
    foreach ($never in 'tests', '.venv', 'instance', 'uploads', '.env') {
        if (Test-Path -LiteralPath (Join-Path $app $never)) { throw "app\$never must not be in the bundle." }
    }

    # 5. Bytecode, made by the bundled Python itself (the .pyc format is per Python version).
    foreach ($pair in @(@($app, 'app'), @($site, 'python\site-packages'))) {
        Invoke-Native $pyExe @('-I', '-m', 'compileall', '-q', '-j', '0', '--invalidation-mode', 'unchecked-hash',
            '-s', $pair[0], '-p', $pair[1], $pair[0]) "compileall $($pair[1])"
    }

    # 6. WinSW. (No ffmpeg: the setup program downloads it at install time; see ffmpeg-source.json.)
    $wsDir = Join-Path $root 'winsw'
    New-Item -ItemType Directory -Path $wsDir | Out-Null
    Copy-Item -LiteralPath $src.WinSW -Destination (Join-Path $wsDir 'WinSW-x64.exe')
    Copy-Item -LiteralPath $src.WinSWLicense -Destination (Join-Path $wsDir 'LICENSE.txt')

    # 7. Launchers (see "Launchers" above). Nothing in them depends on the current folder.
    $cmdHead = @(
        '@echo off', 'setlocal',
        'rem Never read .env or .flaskenv from the current folder or its parents (Flask''s CLI would).',
        'set "FLASK_SKIP_DOTENV=1"',
        'rem Settings: AISIGNX_ENV_FILE; else the file named in aisignx-env-file.txt (written by the setup program,',
        'rem its settings name the data folders); else portable mode, with the data in data\ beside this file.',
        'if defined AISIGNX_ENV_FILE goto settings_done',
        'if exist "%~dp0aisignx-env-file.txt" set /p AISIGNX_ENV_FILE=<"%~dp0aisignx-env-file.txt"',
        'if defined AISIGNX_ENV_FILE goto settings_done',
        'if not defined AISIGNX_INSTANCE_DIR set "AISIGNX_INSTANCE_DIR=%~dp0data\instance"',
        'if exist "%~dp0data\aisignx.env" set "AISIGNX_ENV_FILE=%~dp0data\aisignx.env"',
        ':settings_done',
        'rem ffmpeg: tools\ffmpeg\ when the setup program put it there; else the server looks on PATH.',
        'if not defined AISIGNX_FFMPEG if exist "%~dp0tools\ffmpeg\ffmpeg.exe" set "AISIGNX_FFMPEG=%~dp0tools\ffmpeg\ffmpeg.exe"',
        'if not defined AISIGNX_FFPROBE if exist "%~dp0tools\ffmpeg\ffprobe.exe" set "AISIGNX_FFPROBE=%~dp0tools\ffmpeg\ffprobe.exe"'
    )
    $ascii = New-Object Text.ASCIIEncoding
    [IO.File]::WriteAllText((Join-Path $root 'AiSignX-Server.cmd'), (($cmdHead + @(
        'rem Run the server: AiSignX-Server.cmd [--http-port N] [--https-port N] (see python -m aisignx.service_entry --help)',
        '"%~dp0python\python.exe" -I -m aisignx.service_entry %*', 'exit /b %ERRORLEVEL%')) -join "`r`n") + "`r`n", $ascii)
    [IO.File]::WriteAllText((Join-Path $root 'AiSignX-Flask.cmd'), (($cmdHead + @(
        'rem Admin commands: AiSignX-Flask.cmd check, AiSignX-Flask.cmd db upgrade, ...',
        '"%~dp0python\python.exe" -I -m flask --app "%~dp0app\wsgi.py" %*', 'exit /b %ERRORLEVEL%')) -join "`r`n") + "`r`n", $ascii)

    # 8. components.json, ffmpeg-source.json, THIRD-PARTY-NOTICES.txt, SHA256SUMS.
    $info = Join-Path $work 'info.json'
    $sourcesFile = (Resolve-Path (Join-Path $here '..\..\packaging\windows\sources.json')).Path
    [IO.File]::WriteAllText($info, (@{ version = $Version; pip = $pipVersion; sources_file = $sourcesFile; pip_report_file = $report
        commit = $commit; dirty = [bool]$dirty } | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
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
    $mark = if ($dirty) { ', DEV BUILD (uncommitted changes)' } else { '' }
    Write-Host "Bundle:   $dest (commit $commit$mark)"
    Write-Host "Portable: $zipOut ($([math]::Round((Get-Item -LiteralPath $zipOut).Length / 1MB)) MB, SHA-256 $zipHash)"
} finally {
    if (-not $KeepTemp -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse -Force }
}
