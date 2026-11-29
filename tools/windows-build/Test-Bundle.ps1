<#
.SYNOPSIS
    Test a Windows server bundle built by Build-ServerBundle.ps1, with the bundle's own Python. Any failure fails
    the script (exit code 1).

.DESCRIPTION
    Runs, in this order:
      1. SHA256SUMS: every file matches, none missing, none unlisted.
      2. Imports with python.exe -I: sqlite3, ssl, PIL (Image), cryptography (its Rust binding), cheroot (and its
         ssl adapter); each must load from the bundle. ffmpeg -version and ffprobe -version must run.
      3. server\requirements-dev.txt (pytest and the rest) is installed into a test folder NEXT TO the bundle,
         dist-server\<bundle>-test\dev-site, never into it: same pip flags as the build (hashes, wheels only).
      4. The FULL server suite (server\tests) with the bundled python.exe -I -B.
      5. flask --app wsgi check against a temp data folder.
      6. python -m aisignx.service_entry against that data folder, on two free loopback ports: wait for
         GET /healthz over HTTPS (checked against the CA the server made, host name localhost) and over plain HTTP,
         then stop it. Then flask --app wsgi check --all on the migrated database.
      7. SHA256SUMS again: the test run must not have written anything into the bundle.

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
    [string]$PipPython = ''    # default: server\.venv\Scripts\python.exe
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = (Resolve-Path (Join-Path $here '..\..')).Path
$server = Join-Path $repo 'server'
if (-not $PipPython) { $PipPython = Join-Path $server '.venv\Scripts\python.exe' }
if (-not $Bundle) {
    $m = Select-String -LiteralPath (Join-Path $server 'aisignx\__init__.py') -Pattern '^__version__\s*=\s*"([^"]+)"'
    $Bundle = Join-Path $repo ("dist-server\AiSignX-Server-" + $m.Matches[0].Groups[1].Value)
}
$Bundle = (Resolve-Path -LiteralPath $Bundle).Path
$py = Join-Path $Bundle 'python\python.exe'
$meta = Join-Path $here 'bundle_meta.py'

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
New-Item -ItemType Directory -Path $devSite, $data, $run | Out-Null
$envFile = Join-Path $data 'aisignx.env'
Write-Utf8 $envFile "# empty: the test uses the defaults and the AISIGNX_* variables set by Test-Bundle.ps1`n"

Step 'SHA256SUMS'
Invoke-Native $py @('-I', $meta, '--verify', $Bundle) 'SHA256SUMS check'

Step 'Imports and ffmpeg'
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
foreach ($tool in 'ffmpeg', 'ffprobe') {
    $out = & (Join-Path $Bundle "ffmpeg\$tool.exe") -hide_banner -version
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
"""Test-only launcher (Test-Bundle.ps1): the bundle's python314._pth turns off site.py, so pytest is added here."""
import os, sys
app, site, dev_site = (os.path.normcase(os.path.abspath(p)) for p in sys.argv[1:4])
sys.path.append(dev_site)          # after the bundle's own folders: the bundle's libraries win
import aisignx                     # from app\ before pytest can put server\ (the repo) on sys.path
import pytest
code = pytest.main(sys.argv[4:])
def where(m):
    return os.path.normcase(os.path.abspath(getattr(m, "__file__", None) or ""))
bad = sorted(n for n, m in list(sys.modules.items())
             if (n == "aisignx" or n.startswith("aisignx.")) and getattr(m, "__file__", None) and not where(m).startswith(app))
bad += [n for n in ("flask", "werkzeug", "jinja2", "sqlalchemy", "alembic", "PIL", "cryptography", "cheroot")
        if n in sys.modules and not where(sys.modules[n]).startswith(site)]
if bad:
    print("Loaded from outside the bundle:", bad[:20])
    code = code or 3
print(f"aisignx from {aisignx.__file__}; pytest exit code {code}")
sys.exit(int(code))
'@
# A few tests make an app with the default instance folder (in the repo: server\instance; here: the bundle's
# app\instance). Setting AISIGNX_INSTANCE_DIR would break the tests that check the default, so the folder is allowed
# to appear during the suite and is removed after it. It must not exist before.
$suiteInstance = Join-Path $Bundle 'app\instance'
if (Test-Path -LiteralPath $suiteInstance) { throw "$suiteInstance exists before the tests: the bundle is not clean." }
Push-Location $server
try {
    Invoke-Native $py @('-I', '-B', $runTests, (Join-Path $Bundle 'app'), (Join-Path $Bundle 'python\site-packages'), $devSite,
        '-p', 'no:cacheprovider', '--basetemp', (Join-Path $test 'pytest-tmp'), 'tests') 'the server test suite'
} finally {
    Pop-Location
    if (Test-Path -LiteralPath $suiteInstance) { Remove-Item -LiteralPath $suiteInstance -Recurse -Force }
}
Invoke-Native $py @('-I', $meta, '--verify', $Bundle) 'SHA256SUMS check after the suite'

# The service and the check run against the temp data folder, with the bundled ffmpeg.
$env:AISIGNX_INSTANCE_DIR = Join-Path $data 'instance'
$env:AISIGNX_ENV_FILE = $envFile
$env:AISIGNX_FFMPEG = Join-Path $Bundle 'ffmpeg\ffmpeg.exe'
$env:AISIGNX_FFPROBE = Join-Path $Bundle 'ffmpeg\ffprobe.exe'
foreach ($v in 'AISIGNX_DATABASE_URL', 'AISIGNX_UPLOAD_DIR', 'AISIGNX_BACKUP_DIR', 'AISIGNX_LOG_DIR', 'AISIGNX_TLS_DIR',
               'AISIGNX_PLUGIN_CACHE_DIR', 'AISIGNX_HTTP_PORT', 'AISIGNX_HTTPS_PORT', 'AISIGNX_SECRET_KEY') {
    Remove-Item -LiteralPath "Env:$v" -ErrorAction SilentlyContinue
}

Step 'flask --app wsgi check'
Push-Location $run
try { Invoke-Native $py @('-I', '-B', '-m', 'flask', '--app', 'wsgi', 'check') 'flask check' } finally { Pop-Location }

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

Step 'flask --app wsgi check --all (migrated database)'
Push-Location $run
try { Invoke-Native $py @('-I', '-B', '-m', 'flask', '--app', 'wsgi', 'check', '--all') 'flask check --all' } finally { Pop-Location }

Step 'SHA256SUMS again (nothing written into the bundle)'
Invoke-Native $py @('-I', $meta, '--verify', $Bundle) 'SHA256SUMS check after the tests'

Write-Host ""
Write-Host "Bundle test passed: $Bundle" -ForegroundColor Green
