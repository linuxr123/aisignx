# Server installer for Windows: design

Status: **partly built.** This is the plan for a signed one-click setup program for the AiSignX server on Windows and for
the one-click server update. Steps 1 to 16 are built (the setup program compiles and is signed, and upgrades with
rollback and converts an `install-server.ps1` install; see [server-setup.md](server-setup.md)), but nothing here has
been installed on a real PC yet. Docker stays the route for Linux.

## Decided by the owner (2026-11-28)

- **HTTPS by default** for new installs, on port 8443. Plain HTTP on port 5000 serves only what must stay plain: the Android
  QR provisioning, checksum-checked downloads, the health check, and everything to the server PC itself. "Screens may use plain
  HTTP" is an Advanced option. An install made with the old scripts keeps full HTTP on its old port, so paired screens keep
  working.
- **Code signing:** the owner's own (self-signed) certificate, the same one the Windows player and agent use. Applying to the
  SignPath Foundation (free, publicly trusted) is a separate project for later; it would change the pinned thumbprint.
- **Release key:** an Ed25519 key, generated now, encrypted with a passphrase and kept offline (a USB stick plus one more copy),
  with a slot for a second "next" key. Only versions that contain `update_key.pub` can take one-click updates.
- **Old install scripts** (`install-server.ps1`, `get-aisignx.ps1`): marked as deprecated for one release after the setup
  program ships, then kept for development only.

## What it is

`AiSignX-Server-Setup-x.y.z.exe`, built and signed on the owner's PC:

- **Python:** the python.org embeddable zip (CPython 3.14, signed by the PSF), private to AiSignX. A `._pth` file makes it
  ignore `PYTHONPATH`, `PYTHONHOME` and the registry. The service starts `python.exe -I -m aisignx.service_entry`.
- **Libraries:** installed at build time from a hashed lock (`requirements.txt`, compiled from `requirements.in`), wheels only,
  `--require-hashes`. Nothing is downloaded from PyPI during install. Test tools live in `requirements-dev.txt`. A pip-audit
  finding stops the build unless it is listed in an ignore file with a reason.
- **Other parts:** pinned by URL and SHA-256 in `packaging/windows/sources.json`: the embeddable zip, WinSW 2.12 (the service
  wrapper) and the gyan.dev ffmpeg "essentials" GPL build (libx264 is needed for TV-friendly copies). WinSW is re-signed. No
  browser is bundled: web page screenshots use the system Edge.
- **ffmpeg is fetched at install time, not bundled (decided 2026-11-29).** AiSignX does not redistribute the GPL binaries. The
  setup program reads `ffmpeg-source.json` from the bundle (URL, size, SHA-256, the members to unpack), downloads the gyan.dev
  zip from its official URL, refuses it on any mismatch, and unpacks `ffmpeg.exe`, `ffprobe.exe`, `LICENSE` and `README.txt` to
  `<install>\tools\ffmpeg`. The user gets ffmpeg from its publisher under its own licence; THIRD-PARTY-NOTICES.txt says so. A
  failed download must not fail the install: the server runs without ffmpeg (no video durations, thumbnails or TV-friendly
  copies) and System shows it; the finish page should offer a retry. ffmpeg and ffprobe are not re-signed (they are not ours).
- **Built from git:** the bundle's `app\` is `git archive HEAD server`; a build with uncommitted changes is refused, or with
  `-AllowDirty` marked as a dev build in `components.json` (which records the commit). See `docs/windows-bundle.md`.
- **Installer:** Inno Setup 6, fixed AppId, signed installer and uninstaller. Files go to
  `C:\Program Files\AiSignX\Server\versions\<version>` behind a `current` junction (never into the parent `AiSignX` folder,
  which also holds the Windows agent). Silent switches: `/VERYSILENT /HTTPSPORT= /HTTPPORT= /LANHTTP= /PURGE`.
  *Built (steps 12 to 14): `packaging/windows/aisignx-server.iss`, the scripts in `packaging/windows/server-setup`,
  `tools/windows-build/Build-ServerSetup.ps1`; also `/DATADIR=`, `/NOFFMPEG`, `/NOFIREWALL`. `/PURGE` is an
  uninstaller switch. Compiled and signed on the build PC; never installed. See [server-setup.md](server-setup.md).*

## How it runs

- **One Windows service, `AiSignX`**, under its own virtual account `NT SERVICE\AiSignX` (its own SID, no password), delayed
  automatic start, restart on failure, privileges stripped to the minimum.
- **Folders:** the program folder is read-only to the service. In `C:\ProgramData\AiSignX`, `config\aisignx.env` is read-only to
  it; `instance`, `uploads`, `backups`, `logs`, `plugin-cache` and `tls` are writable. Nothing an admin or SYSTEM ever runs lives
  where the service can write.
  *Changed after review (2026-11-29): the default data folder is `C:\ProgramData\AiSignXServer`, because the Windows player's
  set-up script uses `ProgramData\AiSignX` and lets Users change it. A data folder must be new, empty, or carry setup's
  marker (`config\.aisignx-data`, a GUID that is also `DataId` in `HKLM\SOFTWARE\AiSignX\Server`); a conversion uses the old
  folder in place. Setup refuses well-known folders, a data folder with the player's `setup.json` or with any right for
  Users, Everyone and the like, an install folder that is not new, empty or the installed one, and folders above the install
  folder that others may write to. It locks a new data folder before making anything in it, refuses items owned by other
  accounts, and runs its scripts from `{tmp}`, not from the install folder. Everything in `instance\`, `tls\` and `config\`
  is owned by Administrators, and an `OWNER RIGHTS` rule in the writable folders removes the owner's implicit WRITE_DAC
  (`server-setup\ServerSetup.Folders.ps1`). Unit-tested against temp folders only.*
- **TLS in the one Python process:** cheroot replaces waitress and serves HTTPS with Python's own `ssl`. On first start the
  service makes its long-lived certificate with `https/certs.py` (computer name, `.local`, its IP addresses, localhost).
  **Gate:** a soak test (60 SSE streams, stalled TLS clients, large downloads, certificate reload) must pass first;
  if it fails, the fallback is the bundled nginx with the existing config generator. *Passed on the development PC
  (`server/tests/test_tls_soak.py`), after two changes to cheroot's defaults: the TLS handshake runs in a worker
  thread, not while accepting (stock cheroot stalls every new connection behind one silent client), and new
  connections wait in the selector until they send something (`aisignx/webserver.py`).*
- **Firewall:** one rule bound to the service: Private networks from the local subnet, Domain networks from anywhere, Public
  never. On a Public network the finish page offers to make it Private.
  *Built differently (simpler, 2026-11-29): two rules (Private from the local subnet, Domain) bound to the two ports, not
  to the service, because a service-bound rule for `python.exe` started by WinSW through a junction is untested. On a
  Public network the finish page only says how to make it Private; it does not change it.*
- **First run:** until an admin exists, the setup wizard answers only on the server PC itself (loopback) or with a one-time
  link (`flask setup url`). The finish page opens `http://localhost:5000/setup`. The wizard's last step shows the addresses for
  screens, a QR code and the certificate fingerprint. No default passwords.
  *Built: setup does not run `flask setup url` (that would run Python as admin). `service_entry` makes the link with the same
  code on every start while setup is not done and prints it into the service log; setup reads it from
  `<data>\logs\service\AiSignX.out.log` and shows it on the finish page. Migrations and the CA are also left to
  `service_entry` under the service account, as planned above.*
- **Hardening:** the app reads only `AISIGNX_ENV_FILE` (or `server\.env`), with no search up the folder tree. Any script that
  runs as admin reads only `AISIGNX_*` keys. Cookies are Secure unless LAN HTTP is "full". New System checks: the program folder
  is not writable by the running account, the service account, the ffmpeg version, certificate days left.

## The server's own certificate authority (decided 2026-11-28)

Every install makes its **own** private certificate authority (CA) on first start, and its HTTPS certificate is issued from
that CA. Nothing is shared between installs, and nothing comes from the publisher: the owner's code-signing certificate is a
different thing and is not used for HTTPS.

- **Where:** the CA key and the server key live in the data folder (`tls\`), readable only by the server and administrators.
  No passphrase, so the server starts by itself after a reboot. Only the public CA certificate ever leaves the server.
- **Clients trust the CA, not one certificate.** The server can then renew or replace its certificate (new name, new IP,
  expiry) without disconnecting screens. The CA lives for 10 years; the server certificate for about a year and is renewed
  automatically.
- **How each client gets it:** the QR code, the install link and the generated Windows and Linux set-up scripts carry the
  CA's SHA-256 fingerprint. The client downloads `/ca.crt` from the server and installs it only if the fingerprint matches.
  - Windows (set-up script): imported into the PC's trusted roots, so the player, the agent and Edge or Chrome on that PC
    trust the server.
  - Android as Device Owner: installed silently (DevicePolicyManager.installCaCert), so the app and Chrome trust it.
  - Android without Device Owner (phones, TV boxes): the app trusts it itself (Android does not let an app install a CA for
    the whole device).
  - Linux (set-up script): added to the system's trusted certificates.
  - Admin PCs: an optional **Download certificate** button (System > HTTPS) and a one-line command.
- **What stays plain HTTP:** the APK download in the tablet's factory-reset QR (Android's own setup fetches it before any of
  our code is on the device; it is checked against the checksum in the QR), and the health check.
- **Existing screens** that pinned a certificate keep working: the old certificate stays in use until they have learned the
  CA (the server offers the CA to paired apps over the existing pinned connection).
- **A company CA or a bought certificate** can still be imported on System > HTTPS; then the server does not use its own.
- *Built (step 8a, `server/aisignx/https/ca.py`): the CA, issuing and hourly renewal check, `/ca.crt`, the fingerprint and
  trust commands on System > HTTPS, and **Use this server's CA** for the switch. A certificate that is there and was not
  issued by the CA wins, so pinned screens keep working; step 8c teaches the apps the CA before anyone switches.
  Unit-tested only (docs/https.md).*

## Docker

The image gets the same HTTPS by default: on first start the container makes its CA and certificate in the `/data` volume
(kept across upgrades) and serves HTTPS on port 8443, with the restricted plain HTTP on 5000. The setup link in the log is an
https:// link. The Caddy profile stays for a real domain with a Let's Encrypt certificate.

## Upgrades and rollback

Setup installs the new version beside the running one, stops the service, checks free space, and refuses a non-SQLite database
unless `/DBBACKUPDONE` is given. It copies `instance\` into `backups\pre-upgrade-<from>-<to>-<time>` (a failed copy stops the
upgrade), switches the junction and starts the service, which migrates the database itself under its own account (no Python
ever runs as admin). If the health check does not answer within 90 seconds, setup stops the service, puts the copy back,
switches the junction back and starts the old version. Two older versions are kept.

An install made with `install-server.ps1` is converted: its port is kept in full HTTP mode, an existing nginx certificate
and port are adopted for HTTPS (so pinned screens keep working), the old tasks and firewall rules are removed, and the old
files stay in `Server\legacy` for one release.

*Built (steps 15 and 16, 2026-11-29; never run as administrator):*
- *`server-setup\ServerSetup.Upgrade.ps1` (helpers), `Install-Server.ps1` (modes fresh, upgrade, repair, convert),
  `Get-InstallState.ps1` (read when setup starts) and `Preflight.ps1`.*
- *The data copy is a file copy of `instance\` and `config\aisignx.env` (conversion: `instance\`, `tls\` and the old
  `aisignx.env`). It is not the server's own `flask backup create`, because that would run Python as admin. It goes to
  `<data>\setup-backups` (Administrators and SYSTEM only, not `backups\`, which the service may change), with the SHA-256
  of each file recorded at copy time and checked before a rollback puts it back.*
- *An upgrade cannot change the install folder: the folder page is skipped, another `/DIR=` is refused, and
  `Install-Server.ps1` refuses an `AiSignX` service that runs from another folder. The one-time setup link is not written
  to the setup log.*
- *Health is checked on both ports, HTTPS included. A failed check rolls back, as above.*
- *"Two older versions are kept" became the last two versions (the new one and the one it replaced). Three data
  copies are kept.*
- *Downgrades are refused when setup starts. A conversion needs the user's yes (silent: `/CONVERT`). It keeps the
  data folder in place and only stops and disables the old tasks until the new service answers, so a rollback can
  enable them again. Setup converts only an old install an administrator made: an admin-owned `run-server.ps1` in a
  safe folder, a scheduled task that runs as `LOCAL SERVICE`, and a data folder with `install-server.ps1`'s rules
  (`Get-LegacyProblem`).*
- *A non-SQLite database needs `/DBBACKUPDONE` for a conversion too. The free-space check covers the data copy only;
  Inno Setup checks the program disk itself.*
- *`install-server.ps1` is marked deprecated and refuses to run once the `AiSignX` service exists.*

## One-click update

A demand-start service `AiSignX Updater` (LocalSystem) that only the `AiSignX` account may start, with no arguments and no
port. The unprivileged server downloads `release.json`, its signature and the setup exe into a staging folder. The helper
copies them into a SYSTEM-only folder (refusing links and oversized files), then checks the Ed25519 signature (current or next
key), the SHA-256 and size, that the version is newer and at least `min_from`, and that the Authenticode signer matches the
pinned thumbprint, and only then runs setup silently. The Updates page gets an admin-only Install button (CSRF, audit log),
shown only when a release key is built in and the helper exists.

## Steps

| # | Step | Days |
|---|------|------|
| 1 | Close the holes in today's scripts: no SYSTEM task running files the service can write (`setup-nginx.ps1 -AutoUpdate`); admin-run steps read only `AISIGNX_*` keys from `aisignx.env`, which the service may only read; a failed pre-upgrade backup stops the upgrade; uninstall never deletes `Program Files\AiSignX\Agent` | 1 |
| 2 | Hashed lock, `packaging` listed, test tools split out; Dockerfile and `install-server.sh` use `--require-hashes` | 0.5 |
| 3 | Guard the first-run wizard: loopback or a one-time link | 0.75 |
| 4 | Release key with passphrase, `release.json` manifest, current and next key | 0.5 |
| 5 | Move to Python 3.14 (suite, wheels) | 0.5 |
| 6 | Explicit env file; `service_entry` (migrate, certificate, setup link, serve) | 0.75 |
| 7 | Spike, then cheroot with TLS (gate) | 1 |
| 8 | Listener roles (restricted HTTP) and cookie policy | 0.75 |
| 8a | The server's own CA: create it, issue and renew the server certificate, `/ca.crt`, fingerprint on System > HTTPS | 1 |
| 8b | CA fingerprint in the QR code, install link and set-up scripts; Windows and Linux scripts install the CA | 1 |
| 8c | Android 3.0.13: fetch and trust the CA (silent install as Device Owner); Windows app trusts the CA | 1.5 |
| 8d | Docker: HTTPS by default on 8443, certificate in `/data`, compose and docs | 0.5 |
| 9 | Pinned sources and a verified download cache | 0.5 |
| 10 | Build the runtime bundle | 1 |
| 11 | Run the whole test suite on the bundled runtime | 0.5 |
| 12 | Service definition and access script (account, ACLs, firewall) | 1 |
| 13 | Inno script: install, uninstall, signing | 1 |
| 14 | Installer pages and finish page | 0.75 |
| 15 | Upgrade with automatic rollback | 1 |
| 16 | Convert an `install-server.ps1` install | 0.75 |
| 17 | Update helper: verification (with tests for every refusal) | 1 |
| 18 | Update helper service and the Install button | 1 |
| 19 | Release script | 0.5 |
| 20 | Windows Sandbox smoke test | 1 |
| 21 | Docs and testing checklist | 0.75 |
| 22 | Owner trials on clean PCs (Windows 10 and 11, Server 2022, the Galaxy Tab and the Shield) | 1.5 |

About 22 working days in all. Steps 1 to 16 are built (see CHANGELOG); 8b to 8d and 12 to 16 are unit-tested or
build-tested only, and steps 12 to 16 have never run as administrator. The step 7 soak test passed, so
cheroot replaced waitress (waitress stays one release as `serve --server waitress`). Steps 6 to 8d give HTTPS out of the box on any
install, before the setup program exists.

## Risks

- cheroot is new on the path every screen uses; the soak test is a hard gate, with nginx as the fallback.
- A self-signed signature means SmartScreen shows "Unknown publisher", and Smart App Control on a clean Windows 11 may block the
  setup program. The signature mainly protects the update pin.
- The update helper runs as SYSTEM: it must stay one small, fully tested file.
- Screens pin the server certificate; a reinstall or conversion that makes a new one disconnects every screen. Reuse `tls\`,
  and recommend a fixed IP or a DHCP reservation.
- Headless Edge under the virtual account, the service-bound firewall rule and Secure cookies on `http://localhost` are untested.
- Antivirus may flag WinSW or ffmpeg. The installer itself carries no ffmpeg, but installing needs internet access for the
  ffmpeg download (about 120 MB); an offline PC gets a server without ffmpeg until it is added by hand.
- Postgres installs cannot be rolled back automatically (the copy covers SQLite only).
- Losing the release private key strands one-click updates until a manual reinstall; keep the offline copies.
