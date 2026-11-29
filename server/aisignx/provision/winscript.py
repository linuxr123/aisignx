"""The one-step setup script for a Windows PC ("Set up a Windows PC" in the admin).

One script per PC, made by the admin and run once on that PC as administrator. It does what used to be several manual
steps: download and verify the signed player installer and the privileged-agent files from this server, install the
player for all users, pair it (the pairing is claimed by the script, so nobody types a code), enroll the privileged agent
(the elevated Install-Agent.ps1 that is shipped with the agent), and leave the chosen run mode to the agent.

What is inside the script, and why it is safe to hand to the admin only:
  - the server address, a one-time pairing secret and a one-time agent enrollment code: it is a secret, like the Android
    QR code. Both codes burn on first use and expire after a couple of hours;
  - the download links (signed, time-limited) and the SHA-256 of every file: the script checks each file against its hash
    before it uses it. The script is the trust anchor (it came out of the admin's signed-in session); the hashes bind it to
    exactly the files the admin uploaded;
  - the public code-signing certificate's thumbprint (and the certificate itself is one of the downloads): the agent pins it
    and later accepts only updates signed by it;
  - the SHA-256 fingerprint of the server's own CA (provision/trust.py): the script fetches /ca.crt over plain HTTP, adds
    it to Cert:\\LocalMachine\\Root only when the fingerprint matches, and then uses https:// for everything else. It also
    writes the fingerprint as caSha256 next to the server address in setup.json, for the player.
"""
import re

SCRIPT_NAME = "Setup-AiSignX-Windows-PC.ps1"
_URL = re.compile(r"^https?://[A-Za-z0-9.\-\[\]:]+(/[A-Za-z0-9._~/%+=?&-]*)?$")
_HEX64 = re.compile(r"^[0-9a-f]{64}$")
_CA_URL = re.compile(r"^http://[A-Za-z0-9.\-\[\]:]+/ca\.crt$")   # plain HTTP: the PC does not trust the CA yet
_THUMB = re.compile(r"^[0-9A-F]{40}$")
_SECRET = re.compile(r"^[A-Za-z0-9_-]{20,128}$")
_ACCOUNT = re.compile(r"^[A-Za-z0-9._ -]{0,64}$")      # empty: the person at the PC picks from a list


CA_LIMITED_TEXT = ("It can only vouch for local DNS names, not for internet sites by name (the server issues only for "
                   "private addresses).")
CA_OPEN_TEXT = "This CA was made by an older AiSignX and may vouch for any name: use it only on PCs you manage."


def _q(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def _b(value: bool) -> str:
    return "$true" if value else "$false"


_TEMPLATE = r"""<#
.SYNOPSIS
  Sets up this Windows PC as an AiSignX screen: the player, the privileged agent, pairing and the run mode, in one step.

.DESCRIPTION
  Made by your AiSignX server (@@SERVER_TEXT@@) for the screen "@@NAME_TEXT@@". Run it ONCE, on the PC that is to
  become that screen, as an administrator (it asks Windows for permission). It
    0. trusts your server's own certificate authority, after checking its SHA-256 fingerprint (when the server has one).
       It is added for the whole PC. @@CA_SCOPE_TEXT@@
    1. downloads the player installer and the agent files from your server and checks every file's SHA-256,
    2. installs the player for all users,
    3. pairs this PC with the screen "@@NAME_TEXT@@" (no code to type),
    4. installs and enrolls the privileged agent (it runs as SYSTEM and can then restart the player, reboot the PC,
       change how the player runs and install signed updates, from the web page),
    5. sends the run mode you chose ("@@RUN_TEXT@@") to the PC as soon as the agent is online.
  The player runs as the Windows account "@@KIOSK_TEXT@@" (it must already exist here; a standard account is best).

  This file holds one-time secrets (a pairing secret and an enrollment code that expire). Do not share it or post a
  picture of it. It deletes itself after a successful run.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\Setup-AiSignX-Windows-PC.ps1
  powershell -ExecutionPolicy Bypass -File .\Setup-AiSignX-Windows-PC.ps1 -DryRun          # show the plan, change nothing
  powershell -ExecutionPolicy Bypass -File .\Setup-AiSignX-Windows-PC.ps1 -DownloadOnly    # download and verify, change nothing
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$DownloadOnly,
    [switch]$KeepScript
)
$ErrorActionPreference = 'Stop'

$Server       = @@SERVER@@
$PlayerUrl    = @@PLAYER_URL@@
$PlayerSha    = @@PLAYER_SHA@@
$CertUrl      = @@CERT_URL@@
$CertSha      = @@CERT_SHA@@
$Thumbprint   = @@THUMBPRINT@@
$PairSecret   = @@PAIR_SECRET@@
$KioskUser    = @@KIOSK_USER@@
$AllowReboot  = @@ALLOW_REBOOT@@
$AllowStartup = @@ALLOW_STARTUP@@
$AllowUpdate  = @@ALLOW_UPDATE@@
$AllowAutologin = @@ALLOW_AUTOLOGIN@@
$InsecureHttp = @@INSECURE_HTTP@@
# Your server's own certificate authority (CA): downloaded over plain HTTP, trusted only when the SHA-256 of the
# certificate is exactly this value, then added to this PC's trusted roots. Everything else then uses https.
$CaUrl        = @@CA_URL@@
$CaSha        = @@CA_SHA@@

function Step($t) { Write-Host ''; Write-Host "==> $t" -ForegroundColor Cyan }
function Ok($t)   { Write-Host "    $t" -ForegroundColor Green }
function Warn($t) { Write-Host "    $t" -ForegroundColor Yellow }
function Fail($t) { Write-Host ''; Write-Host "Problem: $t" -ForegroundColor Red; exit 1 }
function Quote([string]$s) { return '"' + $s + '"' }
function Test-Elevated {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# --- ask for administrator permission (not needed to look or to download-and-check) ------------------------------
if (-not $DryRun -and -not $DownloadOnly -and -not (Test-Elevated)) {
    Write-Host 'This needs administrator permission; asking Windows for it...' -ForegroundColor Yellow
    $again = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Quote $PSCommandPath))
    if ($KeepScript) { $again += '-KeepScript' }
    $p = Start-Process -FilePath powershell.exe -ArgumentList $again -Verb RunAs -Wait -PassThru
    exit $p.ExitCode
}

# --- what will happen --------------------------------------------------------------------------------------------
Step 'Set-up of this PC as the AiSignX screen @@NAME_TEXT@@'
Write-Host "    Server        : $Server"
Write-Host "    Run as        : @@RUN_TEXT@@ (applied once the agent is online)"
Write-Host "    Player account: $KioskUser"
Write-Host "    The agent may : reboot=$AllowReboot startup=$AllowStartup update=$AllowUpdate auto-login=$AllowAutologin"
if ($CaSha) { Write-Host "    Server CA     : SHA-256 $CaSha (from $CaUrl)" }
if ($Server -like 'http://*') { Warn 'The server address is plain http: the downloads are protected by their checksums, but the pairing secret travels unencrypted on your network. Use https if the network is not yours.' }
if ($DryRun) { Ok 'Dry run: nothing was downloaded or changed.'; exit 0 }

# --- the player's account: asked from a list of this PC's accounts when the admin did not name one -------------------------
if (-not $KioskUser) {
    $admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | ForEach-Object { $_.SID.Value })
    $accounts = @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -and $admins -notcontains $_.SID.Value } | ForEach-Object { $_.Name })
    Write-Host ''
    Write-Host 'Which Windows account runs the screen? (needed for "shell" and automatic sign-in)'
    Write-Host '  0) none: whoever signs in'
    for ($i = 0; $i -lt $accounts.Count; $i++) { Write-Host ('  {0}) {1}' -f ($i + 1), $accounts[$i]) }
    $pick = Read-Host 'Number'
    if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $accounts.Count) { $KioskUser = $accounts[[int]$pick - 1] }
}
$kioskSid = $null
if ($KioskUser) {
    try { $kioskSid = (New-Object System.Security.Principal.NTAccount($KioskUser)).Translate([System.Security.Principal.SecurityIdentifier]).Value }
    catch { Fail "The Windows account '$KioskUser' does not exist on this PC. Pick one from the list, or make the script again." }
}

# --- a protected work folder -------------------------------------------------------------------------------------
# Elevated: a folder only SYSTEM and administrators can use (what is downloaded here is run as administrator).
# Not elevated (only -DownloadOnly gets this far): the user's own temp folder, nothing is installed from it.
$elevated = Test-Elevated
$workRoot = if ($elevated) { $env:ProgramData } else { [IO.Path]::GetTempPath() }
$work = Join-Path $workRoot ('AiSignXSetup-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
if ($elevated) { & icacls.exe $work /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /Q 2>&1 | Out-Null }

# Windows PowerShell 5.1 may still offer only TLS 1.0 by default; the server speaks TLS 1.2 or newer.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

function Get-Sha256Hex([byte[]]$bytes) {
    $h = [Security.Cryptography.SHA256]::Create()
    try { return (($h.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $h.Dispose() }
}

function Test-CaTrusted([string]$sha) {
    foreach ($c in @(Get-ChildItem -Path Cert:\LocalMachine\Root -ErrorAction SilentlyContinue)) {
        if ((Get-Sha256Hex $c.RawData) -eq $sha) { return $true }
    }
    return $false
}

function Install-ServerCa {
    # Returns $true when the CA is (now) trusted by this PC, $false when it was only checked (-DownloadOnly).
    if (Test-CaTrusted $CaSha) { Ok 'your server''s CA is already trusted on this PC'; return $true }
    $dest = Join-Path $work 'aisignx-ca.crt'
    Write-Host "    downloading $CaUrl"
    try { Invoke-WebRequest -Uri $CaUrl -OutFile $dest -UseBasicParsing } catch { Fail "could not download your server's CA from $CaUrl ($($_.Exception.Message))." }
    try { $ca = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $dest }
    catch { Fail 'The file from your server is not a certificate. Nothing was installed.' }
    $got = Get-Sha256Hex $ca.RawData
    if ($got -ne $CaSha) { Fail "The CA from your server does not have the fingerprint this script expects (got $got). Nothing was installed. Someone may be in between: make the script again from the admin over https." }
    Ok 'the CA matches the fingerprint in this script'
    if ($DownloadOnly) { return $false }
    # The very certificate object that was checked is added (no second read of the file).
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store -ArgumentList 'Root', 'LocalMachine'
    $store.Open('ReadWrite')
    try { $store.Add($ca) } finally { $store.Close() }
    Ok 'added to this PC''s trusted root certificates (Cert:\LocalMachine\Root)'
    return $true
}

function Get-Verified([string]$url, [string]$name, [string]$sha) {
    $dest = Join-Path $work $name
    Write-Host "    downloading $name"
    try { Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing } catch { Fail "could not download $name from your server ($($_.Exception.Message)). The link may have expired: make the setup script again." }
    $got = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($got -ne $sha.ToLowerInvariant()) { Fail "$name does not match its checksum (got $got). Nothing was installed." }
    return $dest
}

try {
    if ($CaSha) {
        Step 'Trusting your server''s certificate authority'
        Write-Host '    It is trusted for the whole PC. @@CA_SCOPE_TEXT@@'
        if (-not (Install-ServerCa)) {
            Ok 'Download only: the CA was checked but not installed, so the https downloads are skipped.'
            exit 0
        }
    }
    Step 'Downloading and checking the files'
    $installer = Get-Verified $PlayerUrl 'AiSignX-Player-Setup.exe' $PlayerSha
    $cer       = Get-Verified $CertUrl 'signing.cer' $CertSha
    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $cer
    if ($cert.Thumbprint -ne $Thumbprint) { Fail 'The signing certificate does not have the thumbprint this script expects.' }
    $sig = Get-AuthenticodeSignature -LiteralPath $installer
    if ($sig.Status -in 'HashMismatch', 'NotSigned', 'NotSupportedFileFormat') { Fail "The player installer is not signed properly (status $($sig.Status))." }
    if (-not $sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $Thumbprint) { Fail 'The player installer was not signed by your code-signing certificate.' }
    Ok 'all files match their checksums; the installer is signed by your certificate'
    if ($DownloadOnly) { Ok 'Download only: nothing was installed.'; exit 0 }

    # --- pairing ---------------------------------------------------------------------------------------------------
    Step 'Pairing this PC with the screen'
    $body = @{ pairing_secret = $PairSecret; credential = 'bearer' } | ConvertTo-Json
    try { $r = Invoke-RestMethod -Method Post -Uri ($Server.TrimEnd('/') + '/api/player/v1/pair/status') -ContentType 'application/json' -Body $body }
    catch { Fail "Pairing failed ($($_.Exception.Message)). This script was already used or has expired: make a new one in the admin." }
    if ($r.status -ne 'paired' -or -not $r.token) { Fail 'The server did not complete the pairing. Make a new setup script in the admin.' }
    # The player (running as the player account) takes this once, on its first start, and deletes the file.
    $dataDir = Join-Path $env:ProgramData 'AiSignX'
    New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    $grants = @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
    if ($kioskSid) { $grants += ('*' + $kioskSid + ':(OI)(CI)M') } else { $grants += '*S-1-5-32-545:(OI)(CI)M' }   # no account named: whoever runs the player first takes the file
    & icacls.exe $dataDir /inheritance:r /grant:r $grants /Q 2>&1 | Out-Null
    $setup = [ordered]@{ server = $Server.TrimEnd('/'); token = [string]$r.token; created = (Get-Date).ToUniversalTime().ToString('o') }
    if ($CaSha) { $setup['caSha256'] = $CaSha }   # next to the server address: the player trusts this CA only
    [IO.File]::WriteAllText((Join-Path $dataDir 'setup.json'), ($setup | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
    Ok "paired as $($r.display.name)"

    # --- the player and the privileged agent: ONE setup .exe -----------------------------------------------------------
    Step 'Installing the player and the privileged agent (one installer)'
    # The values reach the installer through this process's environment, never through its command line.
    $env:AISIGNX_SETUP_SERVER = $Server.TrimEnd('/')
    $env:AISIGNX_SETUP_KIOSKUSER = $KioskUser
    $env:AISIGNX_SETUP_CA_SHA256 = $CaSha
    $allow = @(); if ($AllowReboot) { $allow += 'reboot' }; if ($AllowStartup) { $allow += 'startup' }; if ($AllowUpdate) { $allow += 'update' }
    $env:AISIGNX_SETUP_ALLOW = ($allow -join ',')
    $proc = Start-Process -FilePath $installer -ArgumentList '/S', '/allusers' -Wait -PassThru
    if ($proc.ExitCode -ne 0) { Fail "The setup program did not finish (exit code $($proc.ExitCode)). If the player is installed but not the agent, use Start menu > Connect AiSignX agent." }
    $player = Join-Path $env:ProgramFiles 'AiSignX Player\AiSignX Player.exe'
    if (-not (Test-Path -LiteralPath $player)) { Fail 'The player was installed but its program file was not found under Program Files.' }
    Ok "installed: $player; the agent is installed and connected"

    # --- start the player now (if the player account is signed in; otherwise it starts at its next sign-in) --------
    Start-ScheduledTask -TaskName 'AiSignX Player Launch' -ErrorAction SilentlyContinue

    Write-Host ''
    Write-Host 'Done.' -ForegroundColor Green
    Write-Host '  - In the admin, open the screen: it shows the agent as running, and "How the player runs" will be set to'
    Write-Host '    @@RUN_TEXT@@ within a minute.'
    Write-Host "  - The player starts when '$KioskUser' signs in (or now, if that account is signed in)."
    if (-not $KeepScript) { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
"""


def build(*, server: str, name: str, run_text: str, kiosk_user: str, player: dict,
          cert: dict, thumbprint: str, pair_secret: str, allow_reboot: bool,
          allow_startup: bool, allow_update: bool, allow_autologin: bool,
          ca_sha256: str | None = None, ca_url: str | None = None, ca_limited: bool = True) -> str:
    """The script text. player/cert are {"url", "sha256"}. Raises ValueError for anything unsafe.
    ca_sha256 (64 lower-case hex, the SHA-256 of the CA certificate's DER) and ca_url (plain-HTTP /ca.crt): the script
    then installs the CA before anything else, and only when the fingerprint matches. Both or neither. ca_limited:
    the CA has name constraints (ca.is_limited), so the script can say it vouches only for local names."""
    if not _URL.match(server or ""):
        raise ValueError("bad server")
    if bool(ca_sha256) != bool(ca_url) or (ca_sha256 and not _HEX64.match(ca_sha256)) \
            or (ca_url and not _CA_URL.match(ca_url)):
        raise ValueError("bad CA")
    for label, d in (("player", player), ("certificate", cert)):
        if not _URL.match(d.get("url", "")) or not _HEX64.match(d.get("sha256", "")):
            raise ValueError(f"bad {label}")
    if not _THUMB.match(thumbprint or ""):
        raise ValueError("bad thumbprint")
    if not _SECRET.match(pair_secret or ""):
        raise ValueError("bad secret")
    if not _ACCOUNT.match(kiosk_user or ""):
        raise ValueError("bad account name")
    text = (_TEMPLATE
            .replace("@@SERVER_TEXT@@", re.sub(r"[^A-Za-z0-9:/._-]", "", server))
            .replace("@@NAME_TEXT@@", re.sub(r"[^A-Za-z0-9 ._-]", "", name or "this screen") or "this screen")
            .replace("@@RUN_TEXT@@", re.sub(r"[^A-Za-z0-9 :,()-]", "", run_text))
            .replace("@@KIOSK_TEXT@@", re.sub(r"[^A-Za-z0-9._ -]", "", kiosk_user))
            .replace("@@SERVER@@", _q(server))
            .replace("@@PLAYER_URL@@", _q(player["url"])).replace("@@PLAYER_SHA@@", _q(player["sha256"]))
            .replace("@@CERT_URL@@", _q(cert["url"])).replace("@@CERT_SHA@@", _q(cert["sha256"]))
            .replace("@@THUMBPRINT@@", _q(thumbprint)).replace("@@PAIR_SECRET@@", _q(pair_secret))
            .replace("@@KIOSK_USER@@", _q(kiosk_user))
            .replace("@@ALLOW_REBOOT@@", _b(allow_reboot)).replace("@@ALLOW_STARTUP@@", _b(allow_startup))
            .replace("@@ALLOW_UPDATE@@", _b(allow_update)).replace("@@ALLOW_AUTOLOGIN@@", _b(allow_autologin))
            .replace("@@INSECURE_HTTP@@", _b(server.startswith("http://")))
            .replace("@@CA_URL@@", _q(ca_url or "")).replace("@@CA_SHA@@", _q(ca_sha256 or ""))
            .replace("@@CA_SCOPE_TEXT@@", CA_LIMITED_TEXT if ca_limited else CA_OPEN_TEXT))
    return text.replace("\r\n", "\n").replace("\n", "\r\n")


def certificate_thumbprint(data: bytes) -> str | None:
    """SHA-1 thumbprint (40 upper-case hex) of a DER or PEM X.509 certificate, or None when it is not one."""
    import hashlib

    from cryptography import x509
    from cryptography.hazmat.primitives import serialization

    for loader in (x509.load_der_x509_certificate, x509.load_pem_x509_certificate):
        try:
            cert = loader(data)
            return hashlib.sha1(cert.public_bytes(serialization.Encoding.DER)).hexdigest().upper()  # noqa: S324 (a Windows thumbprint, not security)
        except ValueError:
            continue
    return None
