# Windows server setup program

`AiSignX-Server-Setup-<version>.exe` installs the AiSignX server on a Windows PC as a Windows service. It brings
its own Python (the [server bundle](windows-bundle.md)), so nothing else has to be installed first.

> **Status: built and signed, never installed.** The setup program compiles and is signed on the build PC, and the
> scripts it runs pass the checks that need no administrator rights (`tools\windows-build\Test-SetupScripts.ps1`
> and `Test-UpgradeHelpers.ps1`). An actual install, upgrade, rollback, conversion or uninstall has **not** been run
> on any PC: that needs administrator rights and a spare PC or VM. Treat everything below as the intended
> behaviour until it is ticked off in [testing-checklist.md](testing-checklist.md) (section R). The one-click
> update is a later step (see [server-installer-design.md](server-installer-design.md)).

## Needs

- 64-bit Windows 10 1809 or later, Windows 11, or Windows Server 2019 or later.
- Administrator rights (setup asks for them).
- Internet access during setup if you want ffmpeg (about 115 MB from gyan.dev). Without it the server still runs.
- Two free TCP ports: 8443 (HTTPS) and 5000 (plain HTTP) by default.

## Install

Run the setup program and follow the pages:

1. **Install folder:** default `C:\Program Files\AiSignX\Server`. Never the parent `AiSignX` folder, which also
   holds the Windows agent. An existing install keeps its folder; the page is skipped.
2. **Data folder:** default `C:\ProgramData\AiSignXServer`. The database, uploaded media, certificates, backups and
   logs. An existing install keeps its data folder; the page is skipped. (Not `C:\ProgramData\AiSignX`: the
   Windows player's set-up script uses that folder and lets Users change it.)
3. **Ports:** HTTPS (default 8443) and the restricted plain HTTP port (default 5000). Setup checks that no other
   program listens on them.
4. **Options:** open the ports in Windows Firewall (on by default), and download ffmpeg (on by default).
5. **Finish:** the result, the one-time setup link for other PCs, and **Open the AiSignX setup page in the
   browser**, which opens `http://localhost:<HTTP port>/setup/` on this PC. Create the admin account there.
   There is no default password.

Windows shows "Unknown publisher" or SmartScreen's "Windows protected your PC": the program is signed with the
owner's own (self-signed) certificate. Choose **More info**, **Run anyway**. Smart App Control on a fresh
Windows 11 may block it outright.

### The setup link

Until an admin account exists, the setup wizard answers only to a browser on the server PC itself (loopback) or
to a one-time link (`https://<server>:8443/setup/?token=...`, valid 24 hours, until setup is done). The service
makes a new link each time it starts while setup is not done, and prints it into its log. The finish page shows
the links from that log; setup's own log (`/LOG`) writes `link=<hidden>` instead. To get a new one later, restart
the service and look in the log:

```powershell
Restart-Service AiSignX
Get-Content C:\ProgramData\AiSignXServer\logs\service\AiSignX.out.log -Tail 20
```

(`"C:\Program Files\AiSignX\Server\current\AiSignX-Flask.cmd" setup url` also works, as administrator, but it
runs Python as administrator; restarting the service does not.)

## Silent install

```
AiSignX-Server-Setup-<version>.exe /VERYSILENT /SUPPRESSMSGBOXES /LOG="C:\Windows\Temp\aisignx-setup.log"
```

| Option | Meaning |
|---|---|
| `/DIR="C:\Program Files\AiSignX\Server"` | Install folder (Inno Setup's own option; new installs only) |
| `/DATADIR="D:\AiSignX"` | Data folder (default `C:\ProgramData\AiSignXServer`, or the existing one; new installs only) |
| `/HTTPSPORT=8443` | HTTPS port |
| `/HTTPPORT=5000` | Restricted plain HTTP port |
| `/LANHTTP=restricted` or `full` | `full` lets screens use plain HTTP (Advanced; Secure cookies are then off) |
| `/NOFFMPEG` | Do not download ffmpeg |
| `/NOFIREWALL` | Add no firewall rules |
| `/CONVERT` | Convert an install made by `install-server.ps1` (silent setup refuses to touch one without it) |
| `/DBBACKUPDONE` | Upgrade or convert a server that uses a database server (`AISIGNX_DATABASE_URL`), which you backed up yourself |

Exit codes: 0 done; Inno Setup's own non-zero codes 1 to 8 when setup stops before installing (a refused folder or
port, a port in use, a service that would not stop, a downgrade, an old install without `/CONVERT`); **10** the
files are installed but setting up the service failed; **11** a new install's service did not answer its health
check within 120 seconds; **12** an upgrade or conversion failed and was rolled back (the previous server runs
again); **13** it failed and rolling back did not fully work either. The details are in the `/LOG` file and in
`<data>\logs\setup\`.

`setup.exe /HELP` should show Inno Setup's options followed by the AiSignX ones above (not tried: it may ask for
administrator rights first).

Folder names may not contain any of `" % & | < > ^ ' # ! ; = `` ` `` $ * ?` or `..`, and must be full local paths.

### Which folders setup accepts

Setup changes the permissions of both folders and the uninstaller may delete the data folder, so it is picky
(`ServerSetup.Folders.ps1`, run before anything is copied and again before anything runs):

- **Never** a folder Windows or other programs use: ProgramData, Program Files (both), Windows or anything in it,
  the Users folder, Public, or a user profile.
- **Install folder:** new, empty, or the folder this server is installed in (an upgrade cannot move it; `/DIR=`
  is for new installs). Every folder above it must be owned by Administrators, SYSTEM or TrustedInstaller and
  give nobody else the right to add, delete or rename anything in it (the drive root may let users add folders),
  and what setup puts in it must not inherit such a right. So `C:\Program Files\AiSignX\Server` passes and a new
  `C:\AiSignX\Server` does not (`C:\` lets Authenticated Users change new folders). Everything already in it must
  be owned by Administrators, SYSTEM or TrustedInstaller.
- **Data folder:** new, empty, or one setup made: setup writes `config\.aisignx-data` with a GUID and keeps the
  same GUID as `DataId` in `HKLM\SOFTWARE\AiSignX\Server`. A data folder with another install's GUID is refused.
  A kept data folder (after an uninstall that kept it) is used again. A conversion uses the old install's folder.
  Refused: a link, a folder not owned by Administrators or SYSTEM, a folder holding the Windows player's
  `setup.json`, and a folder that gives Users, Authenticated Users, Everyone, CREATOR OWNER (or a similar group)
  any right. No folder above it may let anyone else delete or rename what is in it.
- An existing AiSignX service must run from the install folder.
- **Converting** (an install made by `install-server.ps1`): its `run-server.ps1` must be a plain file owned by
  Administrators or SYSTEM that nobody else may change, in a folder that passes the install folder checks above,
  with `app\` and `venv\` inside it. The **AiSignX Server** scheduled task counts only when it runs as
  `LOCAL SERVICE` (only an administrator can register that). The data folder must have the `LOCAL SERVICE` rules
  `install-server.ps1` set, an `aisignx.env` owned by Administrators or SYSTEM, and an `instance\` folder. Every
  item in it must be owned by Administrators, SYSTEM, the service or `LOCAL SERVICE` before setup changes anything.

A 3.0.0b1 install has no marker yet: setup accepts its data folder because the registry names it and it has
`config\aisignx.env`, and writes the marker then.

## What setup does

1. Checks both folders (above), then the ports (a running AiSignX of this install counts as free), and stops the
   AiSignX service if it runs.
2. Downloads ffmpeg, if chosen, from the URL pinned in the bundle's `ffmpeg-source.json`, and refuses it unless
   the SHA-256 matches. A failed or cancelled download only warns: setup goes on without ffmpeg.
3. Copies the bundle to `<install>\versions\<version>`, the setup scripts to `<install>\scripts` (for the
   uninstaller) and the signed WinSW service wrapper to `<install>\service\AiSignX.exe`.
4. Runs `Install-Server.ps1` as administrator **from setup's own temp folder**, not from `<install>\scripts`:
   - checks the install folder again, now with the files in it, before it runs the wrapper;
   - checks the data folder again; makes it if needed and **locks it first** (owner Administrators, no inherited
     rules, Administrators and SYSTEM full control, the service read only), then refuses any item in it owned by
     another account (Administrators, SYSTEM and the service are fine), then makes the folders inside it and
     writes the marker;
   - writes `<data>\config\aisignx.env` (instance folder, ports, other lines kept);
     `versions\<version>\aisignx-env-file.txt` names that file for the launchers;
   - checks ffmpeg's size and SHA-256 again and unpacks `ffmpeg.exe`, `ffprobe.exe`, `LICENSE` and `README.txt`
     to `versions\<version>\tools\ffmpeg`;
   - points the junction `<install>\current` at `versions\<version>`;
   - writes `service\AiSignX.xml` and installs the service (below);
   - sets the folder permissions and the firewall rules;
   - starts the service and waits up to 120 seconds for `http://127.0.0.1:<HTTP port>/healthz`.
5. **No Python runs as administrator.** The service itself, under its own account, brings the database up to
   date (Alembic), makes this server's own certificate authority and HTTPS certificate on first start, makes the
   setup link and serves (`python.exe -I -m aisignx.service_entry`).

## Upgrade

Run the setup program of the newer version on the server PC (silent works too). It keeps the install folder, the
data folder, the ports and the options (the folder pages are skipped; `/DIR=` or `/DATADIR=` with another folder is
refused). Then:

1. **A downgrade is refused** when setup starts: an older setup over a newer install changes nothing.
2. A server that uses a database server (`AISIGNX_DATABASE_URL` other than SQLite) is refused unless you back it up
   yourself and pass `/DBBACKUPDONE`: setup can copy and roll back only the built-in SQLite database.
3. Setup stops the service and **copies** `<data>\instance` (the database, the secret key, `command_key`) and
   `config\aisignx.env` into `<data>\setup-backups\pre-upgrade-<from>-<to>-<time>\`, after checking there is room
   for it. `setup-backups` is for Administrators and SYSTEM only (the service cannot read or change it), and each
   copy has `hashes.txt` with the SHA-256 of every file. If the copy fails, nothing is changed and the old version
   starts again.
4. The new version goes to `versions\<new>`. ffmpeg is kept from the old version when it is the same pinned build
   (no download); otherwise it is downloaded as on a new install.
5. The `current` junction is switched to the new version and the service is started. The service migrates the
   database itself, under its own account. Setup waits up to 180 seconds for `/healthz` on **both** ports: plain
   HTTP and HTTPS (`https://127.0.0.1:<HTTPS port>/healthz`; the server's own certificate is not checked for this
   loopback test).
6. **If anything fails** after the copy (the files, the service, the health check), setup rolls back: it stops the
   service, checks the copy against `hashes.txt` (a changed, added or missing file stops it: nothing is put back),
   puts the copy of `instance\` and `aisignx.env` back (the new version may already have migrated the database),
   switches `current` back to the old version and starts it, and waits for it to answer. The finish page (and exit
   code 12) says what failed; the Apps list and `HKLM\SOFTWARE\AiSignX\Server` show the old version again. If
   rolling back fails too (exit code 13), the message says which step; the copy is still in `<data>\setup-backups`.
7. After a good start, setup keeps **the last two versions** (the new one and the one it replaced) and deletes older
   `versions\` folders, and keeps the newest three `pre-upgrade-...` / `pre-convert-...` copies.

The `pre-upgrade-...` copy is a plain file copy, not an AiSignX backup archive: making an archive needs Python, and
setup never runs Python as administrator. The server's own daily backups (**Backups**) are unaffected. To put a copy
back by hand: stop the service, replace the contents of `<data>\instance` with the copy's `instance`, and start it.
Copies made by 3.0.0b1 are in `<data>\backups\pre-upgrade-...`; setup no longer prunes them there, so delete them
by hand when you no longer need them.

Running the same version's setup again is a **repair**: the same copy and rollback, without a version change.

Changing the data folder during an upgrade or conversion is refused (`/DATADIR=` is for new installs).

## Converting an install-server.ps1 install

`scripts\install-server.ps1` is **deprecated**. When setup starts on a PC with an install made by that script
(`C:\Program Files\AiSignX\run-server.ps1`, or wherever the **AiSignX Server** scheduled task points) and no
`AiSignX` service, it asks whether to convert it (silent: `/CONVERT` is required). **No** stops setup with nothing
changed. A conversion:

1. reads the old install from its `run-server.ps1`: the program folder, the data folder (`aisignx.env`'s folder,
   usually `C:\ProgramData\AiSignX`, the old script's default), the HTTP port, and nginx's HTTPS port if
   `setup-nginx.ps1` put nginx in front;
2. keeps **the same data folder**, converted in place (the data folder page is skipped; the new default
   `AiSignXServer` is only for new installs), and suggests **the same ports**: the old HTTP port, and for HTTPS
   the old built-in HTTPS port, else nginx's port, else 8443. It refuses the old folder if it holds the Windows
   player's `setup.json` or gives Users or Everyone any right (the player's set-up script does that when it ran
   on the same PC);
3. disables and stops the old scheduled tasks (**AiSignX Server** and nginx's), ends the old Python and nginx,
   locks the data folder, gives Administrators the ownership of every item in it that `LOCAL SERVICE` (the old
   server's account) owned (items owned by any other account stop the conversion), writes the marker, and
   **copies** `instance\`, `tls\` and the old `aisignx.env` into `<data>\setup-backups\pre-convert-<version>-<time>\`;
4. writes `<data>\config\aisignx.env` from the old `aisignx.env`: every `AISIGNX_*` setting is kept (the secret
   key, mail, limits...), except:
   - the folder settings, which must point at the usual folders in the data folder (setup refuses a conversion
     when, for example, `AISIGNX_UPLOAD_DIR` points elsewhere: move that data first);
   - `AISIGNX_FFMPEG` / `AISIGNX_FFPROBE`: setup brings its own ffmpeg;
   - with nginx: `AISIGNX_PROXY_HOPS` / `AISIGNX_TRUSTED_PROXIES` (nginx is no longer in front);
   - `AISIGNX_LAN_HTTP`: kept if the old file had it; else `full` when the old server had no HTTPS at all (screens
     were paired over plain HTTP, so it stays fully open), `restricted` when it had built-in HTTPS or nginx;
5. installs the service as on a new install (the database, uploads, `tls\` and everything else stay where they
   are; the service migrates the database), sets the permissions (the old `LOCAL SERVICE` rights on the data folder
   go), and waits for `/healthz` on both ports;
6. **only after the new service answers:** removes the old scheduled tasks and the old firewall rules ("AiSignX
   server", "AiSignX nginx HTTPS", "AiSignX nginx HTTP"), moves the old program files (`app`, `app.prev`, `venv`,
   `tools`, `run-server.ps1`, `setup-link.ps1`) to `<install>\legacy` (kept for one release; delete it when you are
   happy; the uninstaller removes it), and renames the old `aisignx.env` to `aisignx.env.converted-<date>`. The
   `Agent` folder beside them is never touched.

**If the new service does not answer**, setup removes the new service and its firewall rules, puts the copy of
`instance\` and `tls\` back, gives `LOCAL SERVICE` its old rights on the data folder (only if the folder had them),
enables and starts the old
scheduled tasks again, and waits for the old server on its port (exit code 12). If setup is cancelled or fails after
it stopped the old server but before this step, it starts the old server again when it exits (and gives
`LOCAL SERVICE` its rights back if it had locked the data folder already). The items Administrators took over stay
theirs; the old server reaches them through its `LOCAL SERVICE` rule.

The old data is never deleted by a conversion. With nginx, the server serves HTTPS itself with the certificate nginx
used (`tls\server.crt`, which it keeps because its CA did not issue it), so pinned screens keep working; nginx's
files stay in `<data>\nginx` and its plain-HTTP redirect (port 80) is gone.

After a conversion, `install-server.ps1` refuses to run on that PC (its `-Uninstall -Purge` would delete the data
the service now uses).

## The service

| | |
|---|---|
| Name | `AiSignX` (WinSW 2.12 wrapper `<install>\service\AiSignX.exe`, definition `AiSignX.xml` beside it) |
| Account | `NT SERVICE\AiSignX`, a virtual account: its own SID, no password |
| Runs | `<install>\current\python\python.exe -I -m aisignx.service_entry`, working folder the data folder |
| Settings | `AISIGNX_ENV_FILE=<data>\config\aisignx.env`, `AISIGNX_INSTANCE_DIR=<data>\instance` |
| Start | Automatic (delayed) |
| On failure | Restart after 10 s, 30 s, 60 s (count reset after an hour), also when Python exits with an error |
| Privileges | Only `SeChangeNotifyPrivilege` and `SeCreateGlobalPrivilege` (`sc.exe privs`) |

Change settings in `<data>\config\aisignx.env` (as administrator; all keys are listed in
`server\aisignx\config.py`), then `Restart-Service AiSignX`. To change the ports, run setup again with the new
ports: it also updates the firewall rules.

If the service does not start because of the reduced privileges (not tried yet), give back the defaults with
`sc.exe privs AiSignX ""` as administrator and report it.

## Where things are

| What | Where |
|---|---|
| Program | `<install>\versions\<version>\` (read-only to the service), `<install>\current` junction |
| Settings | `<data>\config\aisignx.env` (read-only to the service) |
| Database, secret key | `<data>\instance\` |
| Media | `<data>\uploads\` |
| Installers on the Downloads page | `<data>\downloads\` |
| Certificates (CA and server key) | `<data>\tls\` |
| Backups | `<data>\backups\` |
| Setup's data copies (upgrade, conversion) | `<data>\setup-backups\` (Administrators and SYSTEM only) |
| Data folder marker | `<data>\config\.aisignx-data` (GUID; also `DataId` in `HKLM\SOFTWARE\AiSignX\Server`) |
| Server log | `<data>\logs\aisignx.log` (also on **Logs** in the admin) |
| Service log (setup link, start-up errors) | `<data>\logs\service\AiSignX.out.log`, `AiSignX.err.log`, `AiSignX.wrapper.log` |
| Setup transcripts | `<data>\logs\setup\` |
| ffmpeg | `<install>\versions\<version>\tools\ffmpeg\` |

`<data>` is `C:\ProgramData\AiSignXServer` unless you chose another folder (a 3.0.0b1 install or a converted
install-server.ps1 install keeps `C:\ProgramData\AiSignX`); setup remembers it in `HKLM\SOFTWARE\AiSignX\Server`.
If the data folder is `C:\ProgramData\AiSignX`, do not run the Windows player's set-up script on the server PC: it
rewrites that folder's permissions.

## Permissions

Set by `<install>\scripts\Set-ServerAccess.ps1` (run it again as administrator to repair them;
`-DryRun` prints the `icacls` commands without changing anything):

- **Program folder:** Administrators and SYSTEM full control; the service and Users read and execute. The service
  cannot change any file it runs.
- **Data folder and `config\`:** Administrators and SYSTEM full control, the service read only, **no access for
  Users**. The data folder itself is never reset (that would let it inherit ProgramData's rules for a moment);
  other rules on it are removed.
- **`instance`, `uploads`, `downloads`, `backups`, `logs`, `plugin-cache`, `tls`:** the service may create,
  change and delete what is inside, but not delete or rename the folders themselves. An `OWNER RIGHTS` rule
  takes away the owner's implicit right to change permissions, so files the service makes stay under these rules.
- **Owners and rules:** everything in `instance\`, `tls\` and `config\` is owned by Administrators and has only
  the rules its folder hands down (set per folder with `icacls <folder>\* /setowner /L` and
  `icacls <folder>\* /reset /L`, never through a link). So rules `LOCAL SERVICE` added on a converted install go.
  In the other folders a conversion changes only the owner.
- **Key files** (`tls\ca.key`, `tls\server.key`): readable only by the service, Administrators and SYSTEM.
- **`setup-backups\`:** Administrators and SYSTEM only, no inherited rules; any other rule on it is removed.
  Setup refuses to copy into it when an item in it is owned by another account or has a rule for one.

The script refuses folders that are links (junctions, symbolic links) and a data folder not owned by
Administrators or SYSTEM, and never uses `icacls /T` (which follows junctions).

## Firewall

With the firewall option, setup adds two inbound TCP rules for both ports, in the group "AiSignX Server":

- **AiSignX Server (Private):** Private networks, from the local subnet only.
- **AiSignX Server (Domain):** Domain networks.

There is never a rule for Public networks. If the PC's network is Public, the finish page says so: make it
Private in **Settings > Network & internet > (your network) > Network profile type**.

To open the ports by hand later (as administrator):

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Program Files\AiSignX\Server\scripts\Set-ServerFirewall.ps1" -HttpsPort 8443 -HttpPort 5000
```

`-Remove` deletes the rules again. The rules are bound to the ports, not to the program: a rule bound to the
service or to `python.exe` behind the WinSW wrapper and the junction has not been tried.

## Uninstall

**Settings > Apps > AiSignX Server > Uninstall** (or `<install>\uninstall\unins000.exe`). It stops and removes the
service, removes the firewall rules and deletes the program folder (with `legacy\`, the old program files a
conversion kept). It then asks **Keep the AiSignX data
folder?**: **Yes** (the default) keeps the database, media, certificates, backups and logs, so a later install
uses them again and paired screens keep trusting the server; **No** deletes the folder for good. The parent
`C:\Program Files\AiSignX` folder and the Windows agent in it are never touched.

Silent: `unins000.exe /VERYSILENT` keeps the data folder; add `/PURGE` to delete it. The data folder is deleted
only when its `config\.aisignx-data` holds the `DataId` from the registry; otherwise it is kept and the
uninstaller says so.

## Building the setup program

On the build PC (no administrator rights needed):

```powershell
powershell -ExecutionPolicy Bypass -File tools\windows-build\Build-ServerSetup.ps1 -SignThumbprint <40 hex>
```

- Builds the bundle first unless `-BundleDir dist-server\AiSignX-Server-<version>` names a built one. A dev
  build, a bundle that fails its SHA256SUMS check, or uncommitted changes in `packaging\windows` or
  `tools\windows-build` stop the build (`-AllowDirty` for a test build; never ship it).
- Needs **Inno Setup 6** (6.3 or later). It installs for the current user without administrator rights:
  `winget install --id JRSoftware.InnoSetup --scope user --silent --accept-package-agreements --accept-source-agreements`.
  The build checks ISCC.exe's Authenticode signature.
- Needs **signtool.exe** from the Windows SDK ("Windows SDK Signing Tools for Desktop Apps"); the build finds the
  newest one, or set `AISIGNX_SIGNTOOL`.
- **Signing:** the setup exe, its uninstaller and the WinSW wrapper are signed with SHA-256 and timestamped by
  `http://timestamp.digicert.com` (Inno retries three times). A failed timestamp fails the build; `-NoTimestamp`
  skips it (the signature then expires with the certificate: do not ship that). The build checks the signer and
  the timestamp of all three files.
- **The certificate:** `-SignThumbprint`, else `AISIGNX_SIGN_THUMBPRINT`, the same variable the Windows player
  build uses; the owner decided both are signed with the same certificate. Without either, the build uses (or
  makes once) a self-signed `CN=AiSignX` code-signing certificate in `Cert:\CurrentUser\My` (5 years, private key
  not exportable) and stores its thumbprint in the user variable `AISIGNX_SIGN_THUMBPRINT`. If another code-signing
  certificate whose name starts with `CN=AiSignX` is already there (the player's), it stops instead, so the
  server and the player are not signed with two different certificates by accident.
- Any Inno Setup compiler warning fails the build. `-CompileCheck` only compiles (no output, no signing).
- Output: `dist-server\AiSignX-Server-Setup-<version>.exe` and its `.sha256`.

`tools\windows-build\Test-SetupScripts.ps1` checks the setup scripts without administrator rights: they parse,
the service SID matches `sc showsid AiSignX`, the service XML fills in, unsafe paths are refused, the settings
file keeps other lines, the setup links are read from a service log, ffmpeg unpacks from the cached zip,
`Set-ServerAccess.ps1 -DryRun` gives the expected `icacls` commands (with `/reset` in `instance\`, `tls\` and
`config\`), the port check runs, `Preflight.ps1` refuses a non-empty install folder (`Common Files`, so the
not-empty check is the one that refuses) and a conversion with no old install, `Install-Server.ps1` starts the
old server again after a refusal at its first check, and `aisignx-server.iss` runs `Install-Server.ps1` from `{tmp}` with every script it
loads, defaults to `AiSignXServer` and logs `link=<hidden>`. It then runs `Test-UpgradeHelpers.ps1`: version
order and the downgrade check, which version folders are deleted, reading an old install's `run-server.ps1` (and
a check that `install-server.ps1` still writes the lines it reads), turning the old `aisignx.env` into the new
settings, which old installs may be converted (`Get-LegacyProblem`, the task account), the data copy in
`setup-backups` (its rules, other rules removed, an item with a `LOCAL SERVICE` rule refused, its SHA-256 list,
a changed or added file refused) and
putting it back (never through a junction), the folder checks against temp folders (well-known folders, the
marker, new / empty / marked / 3.0.0b1 / legacy data folders, `setup.json`, rights for Users and the like,
writable or linked folders above the install folder, the owner walk that skips links, the service path), the
`Set-TreeOwner` (with and without `-Reset`) and `Lock-DataRoot` commands as a dry run, the loopback health probe, and `Get-InstallState.ps1`
against a fake old install and a fake installed version (in a temporary `HKCU` key).

## Not tested yet

Everything that needs administrator rights: the install itself, the virtual account and its reduced
privileges, the permissions, the firewall rules, the service start, the finish page and its link, a silent
install, the uninstall (including `/PURGE`, which depends on Inno passing it to the uninstaller's second
phase), reinstalling over a running server, headless Edge for web page screenshots under the virtual account,
and Secure cookies on `http://localhost`. Also every part of an upgrade, a rollback and a conversion that changes
the system: stopping and starting the service and the old scheduled tasks, the junction switch, the HTTPS health
check against the real server, putting the data copy back, the old `LOCAL SERVICE` rights after a failed
conversion, and moving the old program files. Also the real effect of the folder rules: locking the data folder,
taking over `LOCAL SERVICE`'s files and resetting their rules, the conversion checks on a real old install, the
restart after a refusal, the `OWNER RIGHTS` rule, the `DataId` registry value, the `/PURGE` marker
check, the skipped folder page on an upgrade, and running the scripts from `{tmp}`. Only the helper logic is
unit-tested (against temp folders owned by the test user). See section R of
[testing-checklist.md](testing-checklist.md).
