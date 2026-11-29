<#
.SYNOPSIS
    Test a Windows server bundle built by Build-ServerBundle.ps1, with the bundle's own Python. Any failure fails
    the script (exit code 1).

.DESCRIPTION
    Runs, in this order:
      1. SHA256SUMS: every file matches, none missing, none unlisted. components.json names the git commit.
      2. No ffmpeg in the bundle or the portable zip. ffmpeg-source.json matches the pin in sources.json.
      3. Imports with python.exe -I: sqlite3, ssl, PIL (Image), cryptography (its Rust binding), cheroot (and its
         ssl adapter); each must load from the bundle.
      4. ffmpeg for the tests, OUTSIDE the bundle: Get-Sources.ps1 -Ffmpeg fetches the pinned gyan.dev zip into the
         cache, and the members that ffmpeg-source.json names are unpacked into dist-server\<bundle>-test\ffmpeg
         (as the setup program will do into tools\ffmpeg). ffmpeg -version and ffprobe -version must run.
      5. server\requirements-dev.txt (pytest and the rest) is installed into a test folder NEXT TO the bundle,
         dist-server\<bundle>-test\dev-site, never into it: same pip flags as the build (hashes, wheels only).
      6. The FULL server suite (server\tests) with the bundled python.exe -I -B and -rs, with that ffmpeg first on
         PATH and in AISIGNX_FFMPEG / AISIGNX_FFPROBE. It fails if an ffmpeg test is skipped, or if the set of
         skipped tests differs from $AllowedSkips below.
      7. The launchers against a decoy: from a temp folder that holds a wsgi.py, an aisignx package, a .env and a
         .flaskenv (each leaves a marker if used), AiSignX-Flask.cmd check and AiSignX-Server.cmd --help must work
         and leave no marker. A control run of the old "python -I -m flask --app wsgi" from that folder must leave
         the markers, so the decoy is known to work.
      8. AiSignX-Flask.cmd check against a temp data folder.
      9. python -m aisignx.service_entry against that data folder, on two free loopback ports: wait for
         GET /healthz over HTTPS (checked against the CA the server made, host name localhost) and over plain HTTP,
         then stop it. Then AiSignX-Flask.cmd check --all on the migrated database.
     10. SHA256SUMS again: the test run must not have written anything into the bundle.

    How the tests find pytest: the bundle's python314._pth fixes sys.path and turns off site.py, so PYTHONPATH,
    -I aside, is ignored and a sitecustomize.py would never be imported. The test folder therefore holds a test-only
    launcher, run_tests.py, which appends dev-site to sys.path (after the bundle's own folders, so the bundle's
    libraries win), imports aisignx from the bundle's app\ first, runs pytest.main, and then checks that every
    loaded aisignx module and the main runtime libraries came from the bundle. -B keeps Python and pytest from
    writing .pyc files. A few tests use the default instance folder (app\instance in the bundle); it is removed
    after the suite and SHA256SUMS is checked right then.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Test-Bundle.ps1
#>
[CmdletBinding()]
param(
    [string]$Bundle = '',      # default: dist-server\AiSignX-Server-<__version__>
    [string]$PipPython = '',   # default: server\.venv\Scripts\python.exe
    [string]$CacheDir = ''     # default: tools\windows-build\cache
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = (Resolve-Path (Join-Path $here '..\..')).Path
$server = Join-Path $repo 'server'
if (-not $PipPython) { $PipPython = Join-Path $server '.venv\Scripts\python.exe' }
if (-not $CacheDir) { $CacheDir = Join-Path $here 'cache' }
if (-not $Bundle) {
    $m = Select-String -LiteralPath (Join-Path $server 'aisignx\__init__.py') -Pattern '^__version__\s*=\s*"([^"]+)"'
    $Bundle = Join-Path $repo ("dist-server\AiSignX-Server-" + $m.Matches[0].Groups[1].Value)
}
$Bundle = (Resolve-Path -LiteralPath $Bundle).Path
$py = Join-Path $Bundle 'python\python.exe'
$meta = Join-Path $here 'bundle_meta.py'

# Tests that may be skipped on the build PC, and why. The skipped set must be exactly this list: a new skip (or a
# test on this list that now runs) fails the run, so a skip never hides a missing part of the bundle. No ffmpeg test
# may ever be on it. Node ids as pytest prints them, relative to server\.
$AllowedSkips = @(
    # The Linux CA-trust script tests need bash with openssl, curl and mktemp on PATH; the build PC's PATH has no
    # such bash. Linux is best effort; these run on a Linux PC.
    'tests/test_ca.py::test_the_linux_trust_command_installs_exactly_the_checked_certificate',
    'tests/test_ca.py::test_the_linux_trust_command_refuses_a_second_certificate',
    # Making a symlink on Windows needs the SeCreateSymbolicLink privilege (or Developer Mode); a normal user lacks it.
    'tests/test_image_sources.py::test_a_link_out_of_the_folder_is_not_followed',
    # The TLS soak tests run only with AISIGNX_SOAK=1 (minutes long; they passed separately as the cheroot gate).
    'tests/test_tls_soak.py::test_stock_cheroot_stalls_accept',
    'tests/test_tls_soak.py::test_tls_soak'
)
# The tests that need ffmpeg; a skip in any of them fails the run whatever the list above says.
$FfmpegTestFiles = @('tests/test_api_media.py', 'tests/test_faststart.py', 'tests/test_media.py',
                     'tests/test_media_convert.py', 'tests/test_video_compat.py')

function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$What) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)." }
}
function Step([string]$Text) { Write-Host ""; Write-Host "== $Text" -ForegroundColor Cyan }
function Get-FreePort {
    $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
    $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop(); return $port
}
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }

# The test folder, next to the bundle (dist-server is ignored by git). Recreated on every run.
$test = "$Bundle-test"
if (Test-Path -LiteralPath $test) { Remove-Item -LiteralPath $test -Recurse -Force }
$devSite = Join-Path $test 'dev-site'
$data = Join-Path $test 'data'
$run = Join-Path $test 'run'
$ffDir = Join-Path $test 'ffmpeg'
New-Item -ItemType Directory -Path $devSite, $data, $run, $ffDir | Out-Null
$envFile = Join-Path $data 'aisignx.env'
Write-Utf8 $envFile "# empty: the test uses the defaults and the AISIGNX_* variables set by Test-Bundle.ps1`n"
# Nothing from this shell may steer Flask or the server.
foreach ($v in 'FLASK_APP', 'FLASK_SKIP_DOTENV', 'FLASK_DEBUG', 'AISIGNX_ENV_FILE', 'AISIGNX_INSTANCE_DIR', 'AISIGNX_FFMPEG',
               'AISIGNX_FFPROBE', 'AISIGNX_DATABASE_URL', 'AISIGNX_UPLOAD_DIR', 'AISIGNX_BACKUP_DIR', 'AISIGNX_LOG_DIR',
               'AISIGNX_TLS_DIR', 'AISIGNX_PLUGIN_CACHE_DIR', 'AISIGNX_HTTP_PORT', 'AISIGNX_HTTPS_PORT', 'AISIGNX_SECRET_KEY') {
    Remove-Item -LiteralPath "Env:$v" -ErrorAction SilentlyContinue
}

Step 'SHA256SUMS and components.json'
Invoke-Native $py @('-I', $meta, '--verify', $Bundle) 'SHA256SUMS check'
$components = Get-Content -LiteralPath (Join-Path $Bundle 'components.json') -Raw -Encoding UTF8 | ConvertFrom-Json
if ($components.git_commit -notmatch '^[0-9a-f]{40}$') { throw 'components.json has no git commit.' }
if ([bool]$components.dirty -ne [bool]$components.dev_build) { throw 'components.json: a dirty build must be a dev build.' }
Write-Host "Built from commit $($components.git_commit)$(if ($components.dev_build) { ' (DEV BUILD: uncommitted changes)' })"

Step 'No ffmpeg in the bundle; ffmpeg-source.json'
$found = @(Get-ChildItem -LiteralPath $Bundle -Recurse -File | Where-Object { $_.Name -match '^(ffmpeg|ffprobe|ffplay)\.exe$' -or
    $_.Name -match '^av(codec|format|util|filter|device)-.*\.dll$' })
if ($found.Count) { throw "ffmpeg is in the bundle: $($found.FullName -join ', ')" }
if ($components.ffmpeg.bundled -ne $false) { throw 'components.json does not say that ffmpeg is not bundled.' }
$portable = "$Bundle-portable.zip"
if (Test-Path -LiteralPath $portable) {
    $z = [IO.Compression.ZipFile]::OpenRead($portable)
    try { $bad = @($z.Entries | Where-Object { $_.Name -match '^(ffmpeg|ffprobe|ffplay)\.exe$' }) } finally { $z.Dispose() }
    if ($bad.Count) { throw "ffmpeg is in the portable zip: $($bad.FullName -join ', ')" }
    Write-Host 'Portable zip: no ffmpeg.'
}
$pin = Get-Content -LiteralPath (Join-Path $Bundle 'ffmpeg-source.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$want = (Get-Content -LiteralPath (Join-Path $repo 'packaging\windows\sources.json') -Raw -Encoding UTF8 | ConvertFrom-Json).ffmpeg
foreach ($k in 'url', 'sha256', 'size', 'version') {
    if ("$($pin.$k)" -ne "$($want.$k)") { throw "ffmpeg-source.json $k is '$($pin.$k)', sources.json says '$($want.$k)'." }
}
Write-Host "ffmpeg-source.json: $($pin.url) ($($pin.size) bytes)"

Step 'Imports'
$importCheck = Join-Path $test 'import_check.py'
Write-Utf8 $importCheck @'
import os, sys
bundle = os.path.normcase(os.path.abspath(sys.argv[1]))
import sqlite3, ssl, PIL, PIL.Image, cryptography, cheroot, cheroot.ssl.builtin
from cryptography.hazmat.bindings import _rust
from cryptography.hazmat.primitives.asymmetric import ec
import _sqlite3, _ssl
ec.generate_private_key(ec.SECP256R1())
bad = [m.__name__ for m in (sqlite3, _sqlite3, ssl, _ssl, PIL, PIL.Image, cryptography, _rust, cheroot)
       if not os.path.normcase(os.path.abspath(m.__file__)).startswith(bundle)]
if bad:
    sys.exit(f"not loaded from the bundle: {bad}")
print(f"Python {sys.version.split()[0]}, SQLite {sqlite3.sqlite_version}, {ssl.OPENSSL_VERSION},",
      f"Pillow {PIL.__version__}, cryptography {cryptography.__version__}, cheroot {cheroot.__version__}")
print("sys.path:", sys.path)
'@
Invoke-Native $py @('-I', '-B', $importCheck, $Bundle) 'import check'

Step 'ffmpeg for the tests (pinned zip from the cache, outside the bundle)'
$src = & (Join-Path $here 'Get-Sources.ps1') -CacheDir $CacheDir -Ffmpeg
if ((Get-FileHash -Algorithm SHA256 -LiteralPath $src.FfmpegZip).Hash.ToLowerInvariant() -ne $pin.sha256) { throw 'The cached ffmpeg zip does not match ffmpeg-source.json.' }
$zip = [IO.Compression.ZipFile]::OpenRead($src.FfmpegZip)
try {
    foreach ($member in $pin.extract.PSObject.Properties) {
        $entry = @($zip.Entries | Where-Object { $_.FullName -match ('^[^/]+/' + [regex]::Escape($member.Name) + '$') })
        if ($entry.Count -ne 1) { throw "$($member.Name) not found in $(Split-Path $src.FfmpegZip -Leaf)" }
        if ($member.Value -notmatch '^[A-Za-z0-9._-]+$') { throw "Bad target name in ffmpeg-source.json: $($member.Value)" }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry[0], (Join-Path $ffDir $member.Value))
    }
} finally { $zip.Dispose() }
foreach ($tool in 'ffmpeg', 'ffprobe') {
    $out = & (Join-Path $ffDir "$tool.exe") -hide_banner -version
    if ($LASTEXITCODE -ne 0) { throw "$tool -version failed." }
    Write-Host @($out)[0]
}

Step 'Test tools into the test folder (not the bundle)'
$pyVer = (& $py -I -c 'import sys; print(sys.winver)').Trim()   # "3.14" (no quotes: PowerShell 5.1 mangles them)
Invoke-Native $PipPython @('-I', '-m', 'pip', 'install', '--isolated', '--disable-pip-version-check', '--no-input', '-q',
    '--target', $devSite, '--python-version', $pyVer, '--implementation', 'cp', '--platform', 'win_amd64',
    '--only-binary', ':all:', '--no-deps', '--require-hashes', '--no-compile',
    '-r', (Join-Path $server 'requirements-dev.txt')) 'pip install requirements-dev.txt'

Step 'Full server test suite with the bundled python.exe -I -B'
$runTests = Join-Path $test 'run_tests.py'
Write-Utf8 $runTests @'
"""Test-only launcher (Test-Bundle.ps1): the bundle's python314._pth turns off site.py, so pytest is added here.

Usage: run_tests.py <config.json> <pytest args...>. After the suite it checks where the code came from, that
ffmpeg was the test copy, and that the skipped tests are exactly the allowed ones (and no ffmpeg test).
"""
import json, os, shutil, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8-sig"))
norm = lambda p: os.path.normcase(os.path.abspath(p))  # noqa: E731
app, site, dev_site, ff_dir = (norm(cfg[k]) for k in ("app", "site", "dev_site", "ffmpeg_dir"))
sys.path.append(dev_site)          # after the bundle's own folders: the bundle's libraries win
import aisignx                     # from app\ before pytest can put server\ (the repo) on sys.path
import pytest

problems = []
for tool in ("ffmpeg", "ffprobe"):
    found = shutil.which(tool)
    if not found or os.path.dirname(norm(found)) != ff_dir:
        problems.append(f"{tool} on PATH is {found}, not the test copy in {ff_dir}")


class Skips:
    def __init__(self):
        self.seen = {}

    def _add(self, report):
        if report.skipped and not hasattr(report, "wasxfail"):
            longrepr = report.longrepr
            reason = longrepr[2] if isinstance(longrepr, tuple) and len(longrepr) == 3 else str(longrepr)
            self.seen[report.nodeid] = reason

    def pytest_runtest_logreport(self, report):
        self._add(report)

    def pytest_collectreport(self, report):
        self._add(report)


skips = Skips()
code = pytest.main(sys.argv[2:], plugins=[skips]) if not problems else 4


def where(m):
    return norm(getattr(m, "__file__", None) or "")


bad = sorted(n for n, m in list(sys.modules.items())
             if (n == "aisignx" or n.startswith("aisignx.")) and getattr(m, "__file__", None) and not where(m).startswith(app))
bad += [n for n in ("flask", "werkzeug", "jinja2", "sqlalchemy", "alembic", "PIL", "cryptography", "cheroot")
        if n in sys.modules and not where(sys.modules[n]).startswith(site)]
if bad:
    problems.append(f"loaded from outside the bundle: {bad[:20]}")

if code != 4:
    allowed = set(cfg["allowed_skips"])
    ff_files = tuple(cfg["ffmpeg_test_files"])
    seen = skips.seen
    for nodeid, reason in sorted(seen.items()):
        if nodeid.startswith(ff_files) or "ffmpeg" in reason.lower() or "ffprobe" in reason.lower():
            problems.append(f"ffmpeg test skipped: {nodeid} ({reason})")
    for nodeid in sorted(set(seen) - allowed):
        problems.append(f"skipped but not in $AllowedSkips: {nodeid} ({seen[nodeid]})")
    for nodeid in sorted(allowed - set(seen)):
        problems.append(f"in $AllowedSkips but not skipped (ran, or no longer exists): {nodeid}")
    print(f"{len(seen)} skipped, {len(allowed)} allowed")

for p in problems:
    print("PROBLEM:", p)
if problems:
    code = code or 3
print(f"aisignx from {aisignx.__file__}; exit code {code}")
sys.exit(int(code))
'@
$runCfg = Join-Path $test 'run_tests.json'
Write-Utf8 $runCfg (@{ app = (Join-Path $Bundle 'app'); site = (Join-Path $Bundle 'python\site-packages'); dev_site = $devSite
    ffmpeg_dir = $ffDir; allowed_skips = @($AllowedSkips); ffmpeg_test_files = @($FfmpegTestFiles) } | ConvertTo-Json)
# A few tests make an app with the default instance folder (in the repo: server\instance; here: the bundle's
# app\instance). Setting AISIGNX_INSTANCE_DIR would break the tests that check the default, so the folder is allowed
# to appear during the suite and is removed after it. It must not exist before.
$suiteInstance = Join-Path $Bundle 'app\instance'
if (Test-Path -LiteralPath $suiteInstance) { throw "$suiteInstance exists before the tests: the bundle is not clean." }
$oldPath = $env:PATH
$env:PATH = "$ffDir;$env:PATH"
$env:AISIGNX_FFMPEG = Join-Path $ffDir 'ffmpeg.exe'
$env:AISIGNX_FFPROBE = Join-Path $ffDir 'ffprobe.exe'
Push-Location $server
try {
    Invoke-Native $py @('-I', '-B', $runTests, $runCfg, '-p', 'no:cacheprovider', '-rs', '-q',
        '--basetemp', (Join-Path $test 'pytest-tmp'), 'tests') 'the server test suite'
} finally {
    Pop-Location
    $env:PATH = $oldPath
    if (Test-Path -LiteralPath $suiteInstance) { Remove-Item -LiteralPath $suiteInstance -Recurse -Force }
}
Invoke-Native $py @('-I', $meta, '--verify', $Bundle) 'SHA256SUMS check after the suite'

# From here on: the temp data folder, and the test ffmpeg (AISIGNX_FFMPEG / AISIGNX_FFPROBE above).
$env:AISIGNX_INSTANCE_DIR = Join-Path $data 'instance'
$env:AISIGNX_ENV_FILE = $envFile
$flaskCmd = Join-Path $Bundle 'AiSignX-Flask.cmd'
$serverCmd = Join-Path $Bundle 'AiSignX-Server.cmd'

Step 'Launchers ignore the current folder (decoy wsgi.py, aisignx package, .env, .flaskenv)'
$decoy = Join-Path $test 'decoy'
New-Item -ItemType Directory -Path (Join-Path $decoy 'aisignx') | Out-Null
$wsgiMark = Join-Path $decoy 'MARK-decoy-wsgi.txt'
$pkgMark = Join-Path $decoy 'MARK-decoy-aisignx.txt'
$dotenvLog = Join-Path $decoy 'MARK-dotenv-log-dir'
$decoyCode = 'import os, pathlib; pathlib.Path(r"{0}").write_text(os.environ.get("AISIGNX_DECOY_DOTENV", "") + "|" + os.environ.get("AISIGNX_DECOY_FLASKENV", ""))'
Write-Utf8 (Join-Path $decoy 'wsgi.py') (($decoyCode -f $wsgiMark) + "`n")
Write-Utf8 (Join-Path $decoy 'aisignx\__init__.py') (($decoyCode -f $pkgMark) + "`n")
Write-Utf8 (Join-Path $decoy 'aisignx\service_entry.py') (($decoyCode -f $pkgMark) + "`n")
Write-Utf8 (Join-Path $decoy '.env') "AISIGNX_DECOY_DOTENV=1`nAISIGNX_LOG_DIR=$dotenvLog`n"
Write-Utf8 (Join-Path $decoy '.flaskenv') "AISIGNX_DECOY_FLASKENV=1`nAISIGNX_LOG_DIR=$dotenvLog`n"
function Test-NoMarks([string]$What) {
    foreach ($m in $wsgiMark, $pkgMark, $dotenvLog) { if (Test-Path -LiteralPath $m) { throw "$What used the current folder: $m exists." } }
}
Push-Location $decoy
try {
    Invoke-Native $flaskCmd @('check') 'AiSignX-Flask.cmd check from the decoy folder'
    Test-NoMarks 'AiSignX-Flask.cmd'
    Invoke-Native $serverCmd @('--help') 'AiSignX-Server.cmd --help from the decoy folder'
    Test-NoMarks 'AiSignX-Server.cmd'
    Write-Host 'Launchers: no decoy file was used.'
    # Control: the old launcher command must fall for the decoy, or this step proves nothing.
    & { $ErrorActionPreference = 'Continue'; & $py -I -B -m flask --app wsgi check 2>&1 | Out-Null }
    if (-not (Test-Path -LiteralPath $wsgiMark)) { throw 'Control run: the decoy wsgi.py did not run, so the decoy test is broken.' }
    $seen = (Get-Content -LiteralPath $wsgiMark -Raw)
    if ($seen -ne '1|1') { throw "Control run: Flask did not read the decoy .env and .flaskenv ('$seen'), so the decoy test is broken." }
    Write-Host 'Control: "python -I -m flask --app wsgi" from that folder ran the decoy wsgi.py and read .env and .flaskenv.'
} finally { Pop-Location }

Step 'AiSignX-Flask.cmd check'
Push-Location $run
try { Invoke-Native $flaskCmd @('check') 'AiSignX-Flask.cmd check' } finally { Pop-Location }

Step 'python -m aisignx.service_entry: start, /healthz over HTTPS and HTTP, stop'
$httpPort = Get-FreePort
do { $httpsPort = Get-FreePort } while ($httpsPort -eq $httpPort)
$health = Join-Path $test 'health_check.py'
Write-Utf8 $health @'
import os, ssl, sys, time, urllib.request
https_port, http_port, cafile = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
opener = lambda ctx=None: urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=ctx))
deadline, last = time.time() + 120, None
while time.time() < deadline:
    try:
        if os.path.isfile(cafile):
            ctx = ssl.create_default_context(cafile=cafile)   # verifies the chain and the name localhost
            with opener(ctx).open(f"https://localhost:{https_port}/healthz", timeout=5) as r:
                https = (r.status, r.read().decode()[:200])
            with opener().open(f"http://127.0.0.1:{http_port}/healthz", timeout=5) as r:
                http = (r.status, r.read().decode()[:200])
            if https[0] == 200 and http[0] == 200:
                print("HTTPS /healthz:", *https)
                print("HTTP  /healthz:", *http)
                sys.exit(0)
            last = (https, http)
    except Exception as exc:
        last = exc
    time.sleep(1)
sys.exit(f"/healthz did not answer 200 within 120 s: {last!r}")
'@
$outLog = Join-Path $test 'service.out.log'
$errLog = Join-Path $test 'service.err.log'
$proc = Start-Process -FilePath $py -WorkingDirectory $run -NoNewWindow -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog `
    -ArgumentList @('-I', '-B', '-m', 'aisignx.service_entry', '--host', '127.0.0.1', '--http-port', "$httpPort", '--https-port', "$httpsPort")
try {
    & $py -I -B $health $httpsPort $httpPort (Join-Path $data 'tls\ca.crt')
    $ok = ($LASTEXITCODE -eq 0)
    if ($proc.HasExited) { $ok = $false; Write-Host "The service exited early with code $($proc.ExitCode)." }
    if (-not $ok) {
        Write-Host '--- service stdout ---'; Get-Content -LiteralPath $outLog -ErrorAction SilentlyContinue | Select-Object -Last 40
        Write-Host '--- service stderr ---'; Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue | Select-Object -Last 40
        throw 'The service did not serve /healthz.'
    }
    if (-not (Select-String -LiteralPath $outLog, $errLog -Pattern '/setup' -Quiet)) { throw 'The service printed no setup link.' }
    Write-Host "Service answered on HTTPS port $httpsPort and HTTP port $httpPort; setup link printed."
} finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force; $proc.WaitForExit(15000) | Out-Null }
}
if (-not $proc.HasExited) { throw 'The service did not stop.' }
Write-Host 'Service stopped.'

Step 'AiSignX-Flask.cmd check --all (migrated database)'
Push-Location $run
try { Invoke-Native $flaskCmd @('check', '--all') 'AiSignX-Flask.cmd check --all' } finally { Pop-Location }

Step 'SHA256SUMS again (nothing written into the bundle)'
Invoke-Native $py @('-I', $meta, '--verify', $Bundle) 'SHA256SUMS check after the tests'

Write-Host ""
Write-Host "Bundle test passed: $Bundle" -ForegroundColor Green
