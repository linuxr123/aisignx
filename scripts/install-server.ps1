<#
.SYNOPSIS
  DEPRECATED: installs the AiSignX server on Windows so that it starts with the computer.

.DESCRIPTION
  DEPRECATED. Use the setup program, AiSignX-Server-Setup-<version>.exe (docs\server-setup.md). It finds an install
  made by this script and converts it to a Windows service, keeping the data folder and the ports. This script still
  works for one more release and is then kept for development only. It refuses to run on a PC where the setup
  program's AiSignX service exists.


  Copies the server to Program Files, makes a Python environment, keeps your data separate in
  ProgramData, and registers a Scheduled Task that runs the server at start-up as the low-privilege
  "LOCAL SERVICE" account and restarts it if it stops. It also opens the port in the Windows Firewall
  for private and domain networks. Run it again to upgrade (the database is backed up first; if that
  backup fails, the upgrade stops). Your data is never touched by an upgrade.

  LOCAL SERVICE may read the program and the settings file (aisignx.env) but change neither; it may
  change the rest of the data. Steps that run as administrator take only AISIGNX_* settings from aisignx.env.

  Run it from the AiSignX folder (the one that contains server\), from an elevated PowerShell, or just
  run it: it asks for administrator permission.

    powershell -ExecutionPolicy Bypass -File scripts\install-server.ps1
    powershell -ExecutionPolicy Bypass -File scripts\install-server.ps1 -Port 8080
    powershell -ExecutionPolicy Bypass -File scripts\install-server.ps1 -HttpsPort 0          # no built-in HTTPS
    powershell -ExecutionPolicy Bypass -File scripts\install-server.ps1 -Uninstall            # keeps your data
    powershell -ExecutionPolicy Bypass -File scripts\install-server.ps1 -Uninstall -Purge     # deletes it too

  -Uninstall removes only what this script put in Program Files\AiSignX; the Windows agent
  (Program Files\AiSignX\Agent) stays.

  HTTPS: a new install serves HTTPS itself on port 8443 (-HttpsPort), with a certificate from the server's own
  certificate authority, and plain HTTP on -Port gives other devices only the install link, checksum-checked
  downloads, /ca.crt and /healthz (docs\https.md). This is AISIGNX_HTTPS_PORT=8443 in aisignx.env, written for new
  installs only: an upgrade keeps the settings it has, so screens paired over http:// keep working. With -Https,
  nginx serves HTTPS instead and the built-in HTTPS port is not set.

  At the end it prints a one-time link to the setup wizard (valid for 24 hours). For a new link later, run
  setup-link.ps1 in the install folder as administrator:

    powershell -ExecutionPolicy Bypass -File "C:\Program Files\AiSignX\setup-link.ps1"

  Docker users do not need this: see docs\docker.md.
#>
[CmdletBinding()]
param(
    [int]$Port = 5000,
    # Built-in HTTPS port for a new install (0 = none). An existing install keeps its own setting.
    [int]$HttpsPort = 8443,
    [string]$Source = '',
    [string]$InstallDir = (Join-Path $env:ProgramFiles 'AiSignX'),
    [string]$DataDir = (Join-Path $env:ProgramData 'AiSignX'),
    [switch]$Uninstall,
    [switch]$Purge,
    [switch]$NoStart,
    [switch]$NoFirewall,
    # Copy, build the environment and migrate the database, but register nothing (no task, no firewall,
    # no permission changes). Used to test the installer; also handy to prepare a machine.
    [switch]$NoService,
    # Also put nginx in front with HTTPS (runs setup-nginx.ps1 at the end: docs\https.md).
    [switch]$Https,
    # Upgrade even when the database backup before it fails (copy the data folder's instance\ by hand first).
    [switch]$SkipBackup,
    # Show what would be done and change nothing.
    [switch]$DryRun,
    [switch]$Yes
)
$ErrorActionPreference = 'Stop'
$InstallDir = [IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
$DataDir = [IO.Path]::GetFullPath($DataDir).TrimEnd('\')
$TaskName = 'AiSignX Server'
$RuleName = 'AiSignX server'
# Made by setup-nginx.ps1. The update task (older -AutoUpdate) ran a file from the data folder as SYSTEM: always removed.
$NginxTasks = @('AiSignX nginx', 'AiSignX nginx reload')
$NginxUpdateTask = 'AiSignX nginx update'
$App = Join-Path $InstallDir 'app'
$Venv = Join-Path $InstallDir 'venv'
$Runner = Join-Path $InstallDir 'run-server.ps1'
$SetupLink = Join-Path $InstallDir 'setup-link.ps1'
# ffmpeg and ffprobe copies: in the program folder, which LOCAL SERVICE can read but not change. Older versions of this
# script put them in the data folder (OldToolsDir), where that account could swap them or the folder for a link.
$ToolsDir = Join-Path $InstallDir 'tools'
$OldToolsDir = Join-Path $DataDir 'tools'
$EnvFile = Join-Path $DataDir 'aisignx.env'
$TlsDir = Join-Path $DataDir 'tls'
$newEnvFile = -not (Test-Path -LiteralPath $EnvFile)
$LogDir = Join-Path $DataDir 'logs'
# Written by setup-nginx.ps1; its "listen <port> ssl" line gives the HTTPS port for the setup links.
$NginxConf = Join-Path $DataDir 'nginx\app\conf\nginx.conf'
$ListenSsl = '^\s*listen\s+(?:\[::\]:)?(\d{1,5})\s+ssl\b'
$TrustedSids = @('S-1-5-18', 'S-1-5-32-544', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)

function Step($t) { Write-Host "`n==> $t" -ForegroundColor Cyan }
function Ok($t) { Write-Host "    $t" -ForegroundColor Green }
function Warn($t) { Write-Host "    $t" -ForegroundColor Yellow }
function Do-It([string]$what, [scriptblock]$action) {
    if ($DryRun) { Write-Host "    [dry run] $what" -ForegroundColor DarkGray } else { & $action }
}
function Set-Permissions {
    # icacls, checked. Never with /T on the data folder: icacls /T follows junctions, so a link planted there by the
    # server's account would carry the change to any folder on the disk. Inheritance reaches the files instead.
    & icacls.exe @args /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls $($args -join ' ') failed (exit code $LASTEXITCODE)." }
}
function Remove-Tree([string]$path) {
    # Deletes a file or a whole folder. cmd's rmdir removes a junction or link it meets, never what it points to;
    # Remove-Item -Recurse in Windows PowerShell 5.1 can follow them.
    if (-not (Test-Path -LiteralPath $path)) { return }
    if ($path -match '["%&|<>^]') { throw "Refusing to delete '$path': unexpected characters in the path." }
    if ((Get-Item -LiteralPath $path -Force).PSIsContainer) { & cmd.exe /d /c rmdir /s /q $path } else { Remove-Item -LiteralPath $path -Force }
    if (Test-Path -LiteralPath $path) { throw "Could not delete $path (is a program still using it?)." }
}
function Test-Link([string]$path) {
    (Test-Path -LiteralPath $path) -and [bool]((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
}
function Test-TrustedOwner([string]$path) {
    $TrustedSids -contains (Get-Acl -LiteralPath $path).GetOwner([Security.Principal.SecurityIdentifier]).Value
}
function Protect-DataDir {
    # LOCAL SERVICE may create and change what is inside the data folder, but not rename or delete the folder itself
    # (so it cannot swap it for another one). The settings file is read-only to it: steps that run as administrator read it.
    Set-Permissions $DataDir /setowner '*S-1-5-32-544'
    Set-Permissions $DataDir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-19:(OI)(CI)(IO)M'
    Set-Permissions $DataDir /grant '*S-1-5-19:(RX,W)'
    if (Test-Path -LiteralPath $EnvFile) {
        Set-Permissions $EnvFile /setowner '*S-1-5-32-544'
        Set-Permissions $EnvFile /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' '*S-1-5-19:R'
    }
}
function Remove-NginxUpdateTask {
    if (Get-ScheduledTask -TaskName $NginxUpdateTask -ErrorAction SilentlyContinue) {
        Do-It "remove the old weekly task '$NginxUpdateTask' (it ran as SYSTEM)" { Unregister-ScheduledTask -TaskName $NginxUpdateTask -Confirm:$false }
        Warn 'Run scripts\setup-nginx.ps1 again (no options) to repair the nginx folder permissions as well.'
    }
}

Write-Host 'install-server.ps1 is deprecated: use the setup program AiSignX-Server-Setup-<version>.exe, which converts this install (docs\server-setup.md).' -ForegroundColor Yellow
# After the setup program installed (or converted) the server, this script must not touch it: its -Uninstall -Purge
# would delete the data folder the AiSignX service now uses.
if (Get-Service -Name 'AiSignX' -ErrorAction SilentlyContinue) {
    throw 'This PC has the AiSignX service of the setup program. Use the setup program (or Settings > Apps > AiSignX Server) instead of install-server.ps1.'
}
if ($Port -lt 1 -or $Port -gt 65535) { throw '-Port must be a number from 1 to 65535.' }
if ($HttpsPort -lt 0 -or $HttpsPort -gt 65535 -or ($HttpsPort -and $HttpsPort -eq $Port)) { throw '-HttpsPort must be 0 (none) or a port from 1 to 65535 other than -Port.' }
if ($Https) { $HttpsPort = 0 }   # nginx serves HTTPS (setup-nginx.ps1); no second HTTPS listener in the server
# The folders end up inside '...' strings in the generated run-server.ps1 and setup-link.ps1.
foreach ($p in @($InstallDir, $DataDir)) { if ($p.Contains("'")) { throw "The folder '$p' contains a ' character; choose another folder." } }

# --- Administrator permission (only when we change the system) ----------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $DryRun -and -not $NoService) {
    Write-Host 'This needs administrator permission; asking Windows for it...' -ForegroundColor Yellow
    # -NoExit: the elevated window stays open, so the one-time setup link printed at the end can be read.
    $argList = @('-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") + $MyInvocation.UnboundArguments
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [switch]) { if ($v.IsPresent) { $argList += "-$k" } } else { $argList += "-$k"; $argList += "`"$v`"" }
    }
    $child = Start-Process -FilePath powershell.exe -ArgumentList $argList -Verb RunAs -Wait -PassThru
    exit $child.ExitCode
}

# --- Uninstall -----------------------------------------------------------------------------------
if ($Uninstall) {
    Step 'Removing the AiSignX service'
    Do-It 'stop and remove the scheduled task' {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        }
        Get-CimInstance Win32_Process -Filter "Name='flask.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ExecutablePath -like "$Venv*" } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    }
    # nginx (setup-nginx.ps1) only fronts this server: stop it and remove its tasks, so nothing keeps running a file
    # from the data folder. Its files stay with the data (setup-nginx.ps1 -Uninstall, or -Purge, deletes them).
    $nginxFound = @($NginxTasks + $NginxUpdateTask | Where-Object { Get-ScheduledTask -TaskName $_ -ErrorAction SilentlyContinue })
    if ($nginxFound) {
        Do-It "stop nginx and remove its tasks ($($nginxFound -join ', '))" {
            foreach ($t in $nginxFound) { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName $t -Confirm:$false }
            Get-CimInstance Win32_Process -Filter "Name='nginx.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ExecutablePath -like "$DataDir\nginx\*" } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            Get-NetFirewallRule -DisplayName 'AiSignX nginx*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        }
    }
    # Only what this script put there: $InstallDir also holds the Windows agent (Agent), which has its own uninstaller.
    $ours = @($App, "$App.prev", "$App.new", $Venv, $Runner, $SetupLink, $ToolsDir)
    Do-It "remove the program from $InstallDir (app, venv, tools, run-server.ps1, setup-link.ps1; an Agent folder stays)" {
        foreach ($p in $ours) { Remove-Tree $p }
        if ((Test-Path -LiteralPath $InstallDir) -and -not (Get-ChildItem -LiteralPath $InstallDir -Force)) { Remove-Item -LiteralPath $InstallDir -Force }
        elseif (Test-Path -LiteralPath $InstallDir) { Ok "Kept $InstallDir for what else is in it: $((Get-ChildItem -LiteralPath $InstallDir -Force | Select-Object -ExpandProperty Name) -join ', ')" }
    }
    if ($Purge) {
        Do-It "delete the data in $DataDir" { Remove-Tree $DataDir }
        Ok 'Removed the program, the service and all data.'
    } else {
        Ok "Removed the program and the service. Your data is still in $DataDir (use -Purge to delete it)."
    }
    return
}

# --- Source ----------------------------------------------------------------------------------------
if (-not $Source) { $Source = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
$serverSrc = Join-Path $Source 'server'
if (-not (Test-Path (Join-Path $serverSrc 'wsgi.py')) -or -not (Test-Path (Join-Path $serverSrc 'requirements.txt'))) {
    throw "$Source does not look like an AiSignX folder (no server\wsgi.py)."
}
$version = ''
$m = Select-String -Path (Join-Path $serverSrc 'aisignx\__init__.py') -Pattern '^__version__\s*=\s*"(.*)"' | Select-Object -First 1
if ($m) { $version = $m.Matches[0].Groups[1].Value }
$upgrade = Test-Path $App
Step ("AiSignX ${version}: " + $(if ($upgrade) { 'upgrading' } else { 'installing' }) + " into $InstallDir (data in $DataDir)")

# --- Safety checks on an existing data folder ------------------------------------------------------------------------
# Anyone can make a folder in ProgramData, and older versions of this script let LOCAL SERVICE change the whole data
# folder. Refuse a data folder or settings file that is a link or that an administrator does not own.
if ($isAdmin) {
    foreach ($p in @($DataDir, $EnvFile)) {
        if (Test-Link $p) { throw "$p is a link (a junction or symbolic link), not a real folder or file. Remove the link and run this again." }
        if ((Test-Path -LiteralPath $p) -and -not (Test-TrustedOwner $p)) {
            throw "$p is not owned by Administrators or SYSTEM, so it may not be what this installer made. Check it, then take it over (icacls `"$p`" /setowner *S-1-5-32-544) and run this again."
        }
    }
}
if (-not $NoService) { Remove-NginxUpdateTask }

# --- Python 3.10 or newer ----------------------------------------------------------------------------
function Find-Python {
    # Native commands that print to stderr (py.exe: "No suitable Python runtime found") must not abort us.
    $oldPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { return Find-PythonInner } finally { $ErrorActionPreference = $oldPref }
}
function Find-PythonInner {
    $candidates = @()
    if (Get-Command py.exe -ErrorAction SilentlyContinue) {
        foreach ($v in '3.14', '3.13', '3.12', '3.11', '3.10') {
            $p = & py.exe "-$v" -c 'import sys; print(sys.executable)' 2>$null
            if ($LASTEXITCODE -eq 0 -and $p) { $candidates += $p.Trim() }
        }
    }
    foreach ($n in 'python.exe', 'python3.exe') {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { $candidates += $c.Source }
    }
    foreach ($p in $candidates | Select-Object -Unique) {
        if ($p -like '*\WindowsApps\*') { continue }   # the Microsoft Store stub is not a real Python
        $ok = & $p -c 'import sys; print(1 if sys.version_info >= (3,10) else 0)' 2>$null
        if ($ok -eq '1') { return $p }
    }
    return $null
}
function Test-Machine-Python([string]$py) {
    $oldPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { return Test-Machine-PythonInner $py } finally { $ErrorActionPreference = $oldPref }
}
function Test-Machine-PythonInner([string]$py) {
    # The service runs as LOCAL SERVICE, which cannot read another user's profile folder, so the base
    # Python must live outside C:\Users (Program Files, C:\Python312, ...).
    $base = & $py -c 'import sys; print(sys.base_prefix)'
    return -not ($base -like "$env:SystemDrive\Users\*")
}
Step 'Python 3.10 or newer'
$py = Find-Python
if ($py -and -not $NoService -and -not (Test-Machine-Python $py)) {
    Warn "Found $py, but it is installed for one user only. The service cannot use it."
    $py = $null
}
if (-not $py) {
    if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
        $go = $Yes -or $DryRun -or ((Read-Host '    Install Python 3.12 for all users with winget? [Y/n]') -match '^(|y|yes)$')
        if ($go) {
            Do-It 'winget install Python.Python.3.12 --scope machine' {
                & winget.exe install -e --id Python.Python.3.12 --scope machine --accept-package-agreements --accept-source-agreements
                $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
            }
            $py = Find-Python
        }
    }
    if (-not $py -and -not (Get-Command winget.exe -ErrorAction SilentlyContinue) -and ($Yes -or $DryRun -or ((Read-Host '    winget is not available. Download the official Python 3.12 installer from python.org? [Y/n]') -match '^(|y|yes)$'))) {
        # No winget (Windows Server, older Windows 10): the official installer, checked for the Python Software Foundation signature.
        Do-It 'download Python 3.12.10 from python.org, check its signature and install it for all users' {
            $pyInstaller = Join-Path ([IO.Path]::GetTempPath()) 'python-3.12.10-amd64.exe'
            Invoke-WebRequest -Uri 'https://www.python.org/ftp/python/3.12.10/python-3.12.10-amd64.exe' -OutFile $pyInstaller -UseBasicParsing
            $sig = Get-AuthenticodeSignature -FilePath $pyInstaller
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Python Software Foundation') {
                Remove-Item $pyInstaller -Force; throw 'The downloaded Python installer is not signed by the Python Software Foundation. Nothing was installed.'
            }
            $p = Start-Process -FilePath $pyInstaller -ArgumentList '/quiet', 'InstallAllUsers=1', 'PrependPath=1', 'Include_test=0' -Wait -PassThru
            Remove-Item $pyInstaller -Force -ErrorAction SilentlyContinue
            if ($p.ExitCode -ne 0) { throw "The Python installer failed (exit code $($p.ExitCode))." }
            $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
        }
        $py = Find-Python
    }
    if (-not $py -and -not $DryRun) { throw 'Python 3.10 or newer (installed for all users) was not found. Install it from https://www.python.org/downloads/ (tick "Install for all users" and "Add to PATH") and run this again.' }
}
if ($py) { Ok "Using $py" }

# --- ffmpeg and a browser (optional) --------------------------------------------------------------------
Step 'ffmpeg (video length and thumbnails) and a browser (web page previews)'
if (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue) { Ok 'ffmpeg found' } else {
    Warn 'ffmpeg is missing: videos upload without a length or thumbnail.'
    if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
        if ($Yes -or ((Read-Host '    Install ffmpeg with winget? [Y/n]') -match '^(|y|yes)$')) {
            Do-It 'winget install Gyan.FFmpeg' { & winget.exe install -e --id Gyan.FFmpeg --accept-package-agreements --accept-source-agreements }
        }
    }
}
$haveBrowser = (Test-Path "$env:ProgramFiles (x86)\Microsoft\Edge\Application\msedge.exe") -or (Test-Path "$env:ProgramFiles\Google\Chrome\Application\chrome.exe")
if ($haveBrowser) { Ok 'Edge or Chrome found (web page previews work)' } else { Warn 'No Edge or Chrome found: web pages get a title card instead of a screenshot.' }

# --- Stop the old service, back up, copy ---------------------------------------------------------------------
Step 'Program files'
if (-not $NoService) {
    Do-It 'stop the running server' {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
        Get-CimInstance Win32_Process -Filter "Name='flask.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ExecutablePath -like "$Venv*" } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Seconds 2
    }
}
Do-It "create $InstallDir and $DataDir" {
    New-Item -ItemType Directory -Force -Path $InstallDir, (Join-Path $DataDir 'instance'), (Join-Path $DataDir 'uploads'), (Join-Path $DataDir 'backups'), $LogDir, $TlsDir | Out-Null
    # Before anything below reads the settings file as administrator.
    if (-not $NoService) { Protect-DataDir }
}
function Invoke-Flask([string[]]$flaskArgs) {
    # Run flask with the server's settings from the env file. This runs as administrator, so only AiSignX settings are
    # taken: nothing in the file may change how Python starts (PYTHONPATH, PYTHONSTARTUP, ...).
    $saved = @{}
    foreach ($line in Get-Content $EnvFile -ErrorAction SilentlyContinue) {
        if ($line -cmatch '^\s*(AISIGNX_[A-Z0-9_]+)\s*=\s*(.*?)\s*$') {
            $saved[$Matches[1]] = [Environment]::GetEnvironmentVariable($Matches[1], 'Process')
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2].Trim('"'), 'Process')
        }
    }
    # flask/alembic write progress to stderr; that is not an error. Judge by the exit code.
    $oldPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        Push-Location $App
        $out = & (Join-Path $Venv 'Scripts\flask.exe') --app wsgi @flaskArgs 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
        if ($code -ne 0) { $out | ForEach-Object { Write-Host "    $_" -ForegroundColor Red } } else { $out }
        if ($code -ne 0) { throw "flask $($flaskArgs -join ' ') failed (exit code $code)." }
    } finally {
        $ErrorActionPreference = $oldPref
        Pop-Location
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
    }
}
if ($upgrade -and (Test-Path (Join-Path $DataDir 'instance\aisignx.db'))) {
    Step 'Backing up the database before upgrading'
    if ($SkipBackup) { Warn 'Skipped, as asked (-SkipBackup).' }
    elseif ($DryRun) { Write-Host '    [dry run] flask backup create (a failure stops the upgrade)' -ForegroundColor DarkGray }
    else {
        $why = ''
        if (-not (Test-Path (Join-Path $Venv 'Scripts\flask.exe'))) { $why = "the installed Python environment $Venv is missing" }
        else { try { Invoke-Flask @('backup', 'create') | ForEach-Object { Write-Host "    $_" } } catch { $why = $_.Exception.Message } }
        if ($why) {
            # Nothing has been changed yet: start the old version again and stop.
            if (-not $NoService -and (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) { Start-ScheduledTask -TaskName $TaskName }
            throw "The backup before the upgrade failed ($why). Nothing was upgraded. Copy $DataDir\instance somewhere safe by hand, then run this again with -SkipBackup."
        }
    }
}
Do-It "copy the server to $App" {
    $new = "$App.new"
    if (Test-Path $new) { Remove-Item $new -Recurse -Force }
    # robocopy exit codes below 8 are success.
    & robocopy.exe $serverSrc $new /E /NFL /NDL /NJH /NJS /NP /XD @((@('.venv', 'instance', 'uploads', 'backups', 'downloads', 'logs', 'plugin-cache', 'tests') | ForEach-Object { Join-Path $serverSrc $_ }) + @('__pycache__', '.pytest_cache')) /XF *.pyc *.db *.db-* .env | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying the program failed (robocopy exit code $LASTEXITCODE)." }
    if (Test-Path "$App.prev") { Remove-Item "$App.prev" -Recurse -Force }
    if (Test-Path $App) { Rename-Item $App "$App.prev" }
    Rename-Item $new $App
    $global:LASTEXITCODE = 0
}
Ok "Copied the server to $App"

Step 'Python environment'
Do-It "create $Venv and install the packages" {
    if (-not (Test-Path (Join-Path $Venv 'Scripts\python.exe'))) { & $py -m venv $Venv; if ($LASTEXITCODE) { throw 'Could not create the Python environment.' } }
    # requirements.txt is a hashed lock (tools\lock-deps.ps1): every file pip downloads must match a pinned hash.
    # pip itself is not upgraded, so nothing unhashed comes from PyPI; the pip that ships with Python 3.10+ works.
    & (Join-Path $Venv 'Scripts\python.exe') -m pip install --quiet --require-hashes -r (Join-Path $App 'requirements.txt')
    if ($LASTEXITCODE) { throw 'Installing the Python packages failed (is the internet reachable?).' }
}
Ok 'Packages installed'

# --- Settings and data permissions ------------------------------------------------------------------------------
Step "Settings file $EnvFile"
Do-It 'write the settings file if it does not exist' {
    if (-not (Test-Path $EnvFile)) {
        # New installs serve HTTPS themselves (owner's decision); an existing settings file is never changed here.
        $httpsLines = if ($HttpsPort) {
            "# Built-in HTTPS with the server's own certificate authority (docs\https.md). Plain HTTP on port $Port then gives`r`n" +
            "# other devices only the install link, checksum-checked downloads, /ca.crt and /healthz.`r`n" +
            "# AISIGNX_LAN_HTTP=full lets screens use plain HTTP for everything.`r`n" +
            "AISIGNX_HTTPS_PORT=$HttpsPort"
        } else { '# AISIGNX_SECURE_COOKIES=1        # turn on when you serve over HTTPS (docs\https.md)' }
        @"
# AiSignX server settings (see docs\deployment.md for every option). Restart the service after editing:
#   Restart-ScheduledTask 'AiSignX Server'   (or stop and start it in Task Scheduler)
AISIGNX_INSTANCE_DIR=$DataDir\instance
AISIGNX_UPLOAD_DIR=$DataDir\uploads
AISIGNX_BACKUP_DIR=$DataDir\backups
AISIGNX_LOG_DIR=$LogDir
$httpsLines
# AISIGNX_MAX_UPLOAD_MB=2048
"@ | Set-Content -Path $EnvFile -Encoding ASCII
        Write-Host '    Created' -ForegroundColor Green
    } else { Write-Host '    Kept your existing settings' -ForegroundColor Green }
}
function Get-EnvValue([string]$name) {
    foreach ($l in @(Get-Content -LiteralPath $EnvFile -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ($l -cmatch "^\s*$name\s*=\s*(.*?)\s*$") { return $Matches[1].Trim('"') }
    }
    return ''
}
function Get-BuiltinHttpsPort {
    # The HTTPS port the server itself serves (AISIGNX_HTTPS_PORT), or 0. A dry run of a new install has no file yet.
    $v = if (Test-Path -LiteralPath $EnvFile) { Get-EnvValue 'AISIGNX_HTTPS_PORT' } elseif ($newEnvFile) { "$HttpsPort" } else { '' }
    if ($v -match '^\d{1,5}$' -and [int]$v -ge 1 -and [int]$v -le 65535) { return [int]$v }
    return 0
}
function Set-EnvLine([string]$name, [string]$value) {
    # Replace the line NAME=... (or add it). The file is rewritten in place, so it keeps its permissions.
    $done = $false
    $new = foreach ($l in @(Get-Content -LiteralPath $EnvFile -Encoding UTF8)) {
        if ($l -cmatch "^\s*$name\s*=") { if (-not $done) { "$name=$value"; $done = $true } } else { $l }
    }
    if (-not $done) { $new = @($new) + "$name=$value" }
    [IO.File]::WriteAllLines($EnvFile, [string[]]@($new), (New-Object Text.UTF8Encoding $false))
}
# The service runs as LOCAL SERVICE: it has neither this session's PATH nor access to a user profile, where winget puts
# ffmpeg. So copy ffmpeg and ffprobe into the program folder (read-only to LOCAL SERVICE) and point the settings at them.
# A path you set yourself in AISIGNX_FFMPEG / AISIGNX_FFPROBE is left alone.
Do-It "point the server at ffmpeg and ffprobe (copies in $ToolsDir)" {
    $plan = @()
    foreach ($n in 'ffmpeg', 'ffprobe') {
        $key = "AISIGNX_$($n.ToUpper())"
        $cur = Get-EnvValue $key
        if (-not $cur -or $cur -ieq (Join-Path $OldToolsDir "$n.exe") -or $cur -ieq (Join-Path $ToolsDir "$n.exe")) { $plan += $n }
        else { Ok "Kept your own $key=$cur" }
    }
    if (-not $plan) { return }
    $found = @{}
    foreach ($n in 'ffmpeg', 'ffprobe') {
        $c = Get-Command "$n.exe" -ErrorAction SilentlyContinue
        # Only this administrator's own winget folder: a copy from another user's profile would run as LOCAL SERVICE.
        $p = if ($c) { $c.Source } else {
            Get-ChildItem -Path "$env:LOCALAPPDATA\Microsoft\WinGet\Packages\Gyan.FFmpeg*" -Recurse -Filter "$n.exe" -ErrorAction SilentlyContinue |
                Select-Object -First 1 -ExpandProperty FullName
        }
        if ($p) { $found[$n] = $p }
    }
    if ($found.Count -lt 2) {
        Warn 'ffmpeg and ffprobe were not found; videos will upload without a length or thumbnail. Install ffmpeg, then run this installer again.'
        if ((Get-EnvValue 'AISIGNX_FFMPEG') -ieq (Join-Path $OldToolsDir 'ffmpeg.exe')) { Warn "The settings still point at the old copy in $OldToolsDir." }
        return
    }
    # Never write through a link: the copy runs as administrator.
    foreach ($p in @($InstallDir, $ToolsDir)) { if (Test-Link $p) { throw "$p is a link (a junction or symbolic link), not a real folder. Remove the link and run this again." } }
    New-Item -ItemType Directory -Force -Path $ToolsDir | Out-Null
    foreach ($n in $plan) {
        $dest = Join-Path $ToolsDir "$n.exe"
        if (Test-Link $dest) { throw "$dest is a link, not a real file. Remove it and run this again." }
        if ($found[$n] -ine $dest) { Copy-Item -LiteralPath $found[$n] -Destination $dest -Force }
        Set-EnvLine "AISIGNX_$($n.ToUpper())" $dest
    }
    Ok "ffmpeg copied to $ToolsDir and set in the settings file"
    # The copies older versions made in the data folder: nothing points at them any more. Remove-Tree never follows a link.
    if ((Test-Path -LiteralPath $OldToolsDir) -and -not (Test-Link $OldToolsDir) -and -not (Get-ChildItem -LiteralPath $OldToolsDir -Force | Where-Object { $_.Name -notin 'ffmpeg.exe', 'ffprobe.exe' }) -and
        -not ((Get-EnvValue 'AISIGNX_FFMPEG') -ilike "$OldToolsDir\*") -and -not ((Get-EnvValue 'AISIGNX_FFPROBE') -ilike "$OldToolsDir\*")) {
        Remove-Tree $OldToolsDir
        Ok "Removed the old copies in $OldToolsDir"
    }
}
if (-not $NoService) {
    Do-It 'let LOCAL SERVICE read the program and the settings, and write the rest of the data' {
        # No /T: inheritance reaches the files, and a folder with its own permissions (the agent's) keeps them.
        Set-Permissions $InstallDir /grant '*S-1-5-19:(OI)(CI)RX'
        Protect-DataDir
    }
}

Step 'Database'
Do-It 'apply database migrations' { Invoke-Flask @('db', 'upgrade') 2>&1 | Select-Object -Last 3 | ForEach-Object { Write-Host "    $_" } }
Ok 'Database is up to date'

# --- The setup link -----------------------------------------------------------------------------------------------------
# Until an admin exists the wizard answers only on this PC (http://localhost:<port>/setup/) or to a one-time link.
function Get-SetupLinkArgs {
    # With nginx in front (setup-nginx.ps1), https on nginx's port; with built-in HTTPS and restricted plain HTTP,
    # https on that port (other PCs reach the wizard only there); else plain http on the server's port.
    if (Test-Path -LiteralPath $NginxConf) {
        $m = Select-String -LiteralPath $NginxConf -Pattern $ListenSsl | Select-Object -First 1
        if ($m) { return @('--https', '--port', $m.Matches[0].Groups[1].Value) }
    }
    if ($Https -and $DryRun) { return @('--https', '--port', '443') }   # nginx is not set up in a dry run
    $hp = Get-BuiltinHttpsPort
    if ($hp -and (Get-EnvValue 'AISIGNX_LAN_HTTP') -ne 'full') { return @('--https', '--port', "$hp") }
    return @('--port', "$Port")
}
function Get-MainIPv4 {
    # The address of the interface with the default route (not a Hyper-V, WSL or Docker adapter).
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
        $ip = Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex -ErrorAction Stop | Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
        if ($ip) { return $ip.IPAddress }
    } catch { }
    return $env:COMPUTERNAME
}
function Show-HttpsAddress([int]$hp) {
    $suffix = if ($hp -eq 443) { '' } else { ":$hp" }
    Ok "Open https://$(Get-MainIPv4)$suffix/ (HTTPS, certificate from this server's own certificate authority)."
    $caFile = Join-Path $TlsDir 'ca.crt'
    if (-not $DryRun -and (Test-Path -LiteralPath $caFile)) {
        try {
            $hex = (New-Object Security.Cryptography.X509Certificates.X509Certificate2 $caFile).GetCertHashString('SHA256')
            Write-Host "    CA SHA-256 fingerprint: $((($hex -split '(..)') | Where-Object { $_ }) -join ':')"
        } catch { Warn "Could not read $caFile ($($_.Exception.Message))." }
    } else { Write-Host '    The CA fingerprint is on Admin > System > HTTPS once the server has started.' }
    Write-Host '    Browsers warn until this PC or phone trusts the CA: System > HTTPS has the file and one-line commands.'
    Write-Host "    Other devices get only the install link, downloads, /ca.crt and /healthz over http://<this PC>:$Port."
}
function Show-SetupLink {
    Step 'Finish setup'
    $linkArgs = @('setup', 'url', '--if-needed') + @(Get-SetupLinkArgs)
    if ($DryRun) { Write-Host "    [dry run] flask $($linkArgs -join ' ')" -ForegroundColor DarkGray; return }
    $again = if ($NoService) { 'run this installer again with -NoService' } else { "run as administrator: powershell -ExecutionPolicy Bypass -File `"$SetupLink`"" }
    $out = @()
    try { $out = @(Invoke-Flask $linkArgs) } catch { Warn "Could not make the setup link ($($_.Exception.Message))." }
    if ($out -match '^Setup is already done') { Ok 'Setup is already done: sign in with the admin account.'; return }
    if (-not $out) {
        Ok "Finish setup in a browser on this PC at http://localhost:$Port/setup/. For a link that works from another PC, $again"
        return
    }
    # The CLI's own hint names bare `flask setup url`; on an installed server the right command is the one below.
    foreach ($line in $out) { Write-Host "    $line" }
    Ok "Finish setup in a browser on this PC at http://localhost:$Port/setup/, or from another PC with one of the setup links above (valid for 24 hours)."
    Write-Host "    For a new link (the old one then stops working), $again"
}

if ($NoService) {
    Step 'Done (no service registered, as asked)'
    Ok "Start it by hand: cd `"$App`"; & `"$Venv\Scripts\flask.exe`" --app wsgi serve --port $Port"
    Show-SetupLink
    return
}

# --- The service: a Scheduled Task at start-up ----------------------------------------------------------------------------
Step 'Starting with the system'
$runner = $Runner
Do-It "write $runner" {
    @"
# Started by the Scheduled Task '$TaskName' at boot. Loads the settings, migrates the database, runs the server.
`$ErrorActionPreference = 'Stop'
# Only AiSignX settings (AISIGNX_*): nothing in the settings file may change how Python starts.
Get-Content '$EnvFile' | ForEach-Object {
    if (`$_ -cmatch '^\s*(AISIGNX_[A-Z0-9_]+)\s*=\s*(.*?)\s*$') {
        [Environment]::SetEnvironmentVariable(`$Matches[1], `$Matches[2].Trim('"'), 'Process')
    }
}
`$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
Set-Location '$App'
& '$Venv\Scripts\flask.exe' --app wsgi db upgrade *>> '$LogDir\service.log'
& '$Venv\Scripts\flask.exe' --app wsgi serve --host 0.0.0.0 --port $Port *>> '$LogDir\service.log'
exit `$LASTEXITCODE
"@ | Set-Content -Path $runner -Encoding UTF8
}
# Read-only to LOCAL SERVICE like the rest of the program folder (inherited), so only an administrator can change it.
Do-It "write $SetupLink (makes a new setup link)" {
    @"
# Makes a new one-time link to the AiSignX setup wizard (valid 24 hours, until the admin account exists).
# The previous link stops working. Written by install-server.ps1; an upgrade rewrites it. Run it as administrator:
#   powershell -ExecutionPolicy Bypass -File "$SetupLink"
# Options are passed on to flask setup url, for example: --host signs.example.lan
#Requires -RunAsAdministrator
`$ErrorActionPreference = 'Stop'
# Only AiSignX settings (AISIGNX_*): nothing in the settings file may change how Python starts.
Get-Content -LiteralPath '$EnvFile' | ForEach-Object {
    if (`$_ -cmatch '^\s*(AISIGNX_[A-Z0-9_]+)\s*=\s*(.*?)\s*$') {
        [Environment]::SetEnvironmentVariable(`$Matches[1], `$Matches[2].Trim('"'), 'Process')
    }
}
# With nginx in front (setup-nginx.ps1) the links use HTTPS on nginx's port; with built-in HTTPS
# (AISIGNX_HTTPS_PORT) and restricted plain HTTP, HTTPS on that port.
`$linkArgs = @('--port', '$Port')
if (`$env:AISIGNX_HTTPS_PORT -match '^\d{1,5}$' -and [int]`$env:AISIGNX_HTTPS_PORT -gt 0 -and `$env:AISIGNX_LAN_HTTP -ne 'full') {
    `$linkArgs = @('--https', '--port', `$env:AISIGNX_HTTPS_PORT)
}
if (Test-Path -LiteralPath '$NginxConf') {
    `$m = Select-String -LiteralPath '$NginxConf' -Pattern '$ListenSsl' | Select-Object -First 1
    if (`$m) { `$linkArgs = @('--https', '--port', `$m.Matches[0].Groups[1].Value) }
}
Set-Location -LiteralPath '$App'
& '$Venv\Scripts\flask.exe' --app wsgi setup url @linkArgs @args
exit `$LASTEXITCODE
"@ | Set-Content -Path $SetupLink -Encoding UTF8
}
Do-It "register the scheduled task '$TaskName' (runs at start-up as LOCAL SERVICE, restarts on failure)" {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$runner`""
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\LOCAL SERVICE' -LogonType ServiceAccount -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $taskPrincipal `
        -Description 'AiSignX digital signage server' -Force | Out-Null
}
$builtinHttps = Get-BuiltinHttpsPort
$fwPorts = @($Port) + @($builtinHttps | Where-Object { $_ })
if (-not $NoFirewall) {
    Do-It "allow inbound TCP $($fwPorts -join ', ') on private and domain networks" {
        Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        New-NetFirewallRule -DisplayName $RuleName -Direction Inbound -Protocol TCP -LocalPort ($fwPorts | ForEach-Object { "$_" }) -Action Allow -Profile Private, Domain | Out-Null
    }
}
if (-not $NoStart) {
    Do-It 'start the server' { Start-ScheduledTask -TaskName $TaskName }
    if (-not $DryRun) {
        Write-Host -NoNewline '    waiting for the server'
        $up = $false
        for ($i = 0; $i -lt 90 -and -not $up; $i++) {
            try { $r = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/login" -UseBasicParsing -TimeoutSec 3; $up = ($r.StatusCode -eq 200) } catch { Start-Sleep -Seconds 1; Write-Host -NoNewline '.' }
        }
        Write-Host
        if (-not $up) { Warn "The server did not answer within 90 seconds. Look at: $LogDir\service.log"; exit 1 }
    }
}

Step 'Done'
Ok 'AiSignX is installed and will start with this computer.'
Write-Host "    Settings: $EnvFile    Data: $DataDir    Log: $LogDir\service.log"
if ($builtinHttps -and -not $Https) { Show-HttpsAddress $builtinHttps }
if ($Https) {
    Step 'HTTPS with nginx'
    & (Join-Path $PSScriptRoot 'setup-nginx.ps1') -InstallDir $InstallDir -DataDir $DataDir -Port $Port $(if ($DryRun) { '-DryRun' })
} else {
    Write-Host '    For HTTPS (recommended on shared networks) run scripts\setup-nginx.ps1 afterwards, or install again with -Https.'
}
# After nginx, so the links use HTTPS when nginx is in front.
Show-SetupLink
if ($upgrade) { Write-Host "    The previous version is kept in $App.prev (delete it when you are happy)." }
