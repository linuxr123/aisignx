# Installing the AiSignX server

Three ways, from easiest to most manual:

| You have | Use | Starts with the computer |
|---|---|---|
| Docker (any system) | [docs/docker.md](docker.md) | Yes (`--restart unless-stopped`) |
| Windows 10/11 or Windows Server | `scripts\install-server.ps1` (**deprecated**) | Yes (Scheduled Task) |
| Linux with systemd (Debian, Ubuntu, Fedora, ...) | `scripts/install-server.sh` | Yes (systemd service) |

On Windows, `scripts\install-server.ps1` is **deprecated**. It is replaced by the signed setup program
`AiSignX-Server-Setup-<version>.exe`, which brings its own Python, runs the server as a Windows service under its own
account, upgrades with automatic rollback, and converts an install made by `install-server.ps1` (same data folder and
ports). The script keeps working for one more release and is then kept for development only. The setup program is
built but has not been tried on a real install yet; see [server-setup.md](server-setup.md).

macOS is not supported. `install-server.sh` still contains a launchd branch from earlier work; it is not
maintained or tested, and these docs do not cover it.

The installers need nothing but the AiSignX folder and an internet connection (for Python packages).
There are **no default passwords**: the setup wizard asks you to create the administrator account. See
[Finish setup](#finish-setup) for how to open it.

> The scripts named `install.sh` and `install.ps1` set up a **development** copy inside the repository
> folder (Python environment, database, ffmpeg and a browser). The `install-server` scripts install the real
> thing as a service. Add `-Yes` (Windows) or `-y` (Linux) to skip the questions.

## One command (downloads it for you)

Windows, from an **administrator** PowerShell:

```powershell
irm https://raw.githubusercontent.com/linuxr123/aisignx/v3/scripts/get-aisignx.ps1 | iex
```

Linux:

```bash
curl -fsSL https://raw.githubusercontent.com/linuxr123/aisignx/v3/scripts/get-aisignx.sh | sudo bash
```

It downloads AiSignX from GitHub over HTTPS (checking the checksum when the release publishes one), runs the
installer below, and deletes the download. To pass options, save the script and run it with `-Https`, `-Port`,
`-Ref v3.0.0` (Windows) or `bash -s -- --https --port 8080` and `AISIGNX_REF=v3.0.0` (Linux).
Only run a command like this if you trust the source: read the script first (it is short).
These scripts have only been syntax-checked; a clean-machine run is still to do.

## Windows

> **Deprecated.** Prefer the setup program ([server-setup.md](server-setup.md)); running it later converts an install
> made here. `install-server.ps1` refuses to run once the setup program's `AiSignX` service exists.

1. Get the AiSignX folder (download and unzip it, or clone the repository).
2. Open **PowerShell** in that folder and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\install-server.ps1
   ```

   Windows asks for administrator permission. The script then:
   - finds Python 3.10 or newer (and offers to install it for all users with winget; a Python installed
     for one user only cannot be used by the service),
   - offers ffmpeg (video length and thumbnails) and checks for Edge or Chrome (web page previews),
   - copies the server to `C:\Program Files\AiSignX\app` and builds its Python environment,
   - keeps your data apart in `C:\ProgramData\AiSignX` (database, uploads, backups, logs, settings),
   - registers the Scheduled Task **AiSignX Server**: it starts at boot as the low-privilege `LOCAL SERVICE`
     account and restarts after a failure,
   - opens the port (5000) in Windows Firewall for private and domain networks,
   - starts it and prints the setup links.
3. Open one of the links in a browser and create the administrator account ([Finish setup](#finish-setup)).

Options: `-Port 8080`, `-NoFirewall`, `-NoStart`, `-Yes` (no questions), `-DryRun` (show what would happen),
`-InstallDir`, `-DataDir`, `-Source <folder>`, `-SkipBackup` (see Upgrade).

**Upgrade:** get the newer AiSignX folder and run the same command. The database is backed up first (a normal
AiSignX backup, see [backup.md](backup.md); it contains `command_key` but not the downloads folder, which the
upgrade does not touch), your data is never touched, database migrations are applied, and the previous
version stays in `C:\Program Files\AiSignX\app.prev` until you delete it. Your `aisignx.env` is kept. If you
changed the firewall rule by hand, add `-NoFirewall`, or the script puts it back. Upgrading the server does
not update the apps on the screens; push those from the display page ([updates.md](updates.md)).

**If the backup fails, the upgrade stops** before anything is changed, and the old version is started again. Fix
the cause (the message says what failed), or copy `C:\ProgramData\AiSignX\instance` somewhere safe by hand and
run the command again with `-SkipBackup`.

**Uninstall:** `... install-server.ps1 -Uninstall` removes the service and the program and keeps your data;
add `-Purge` to delete the data as well (database, uploads, backups, downloads and the instance keys,
including `command_key`; a reinstall then makes a new key that paired screens will not trust).
It removes only what the installer put in `C:\Program Files\AiSignX` (`app`, `app.prev`, `venv`, `tools`,
`run-server.ps1`, `setup-link.ps1`). The **Windows agent** in `C:\Program Files\AiSignX\Agent` stays (it has its own
uninstaller); the `AiSignX` folder goes only when nothing is left in it. If nginx was set up for HTTPS, its tasks
and firewall rules are removed too; its files stay with your data unless you add `-Purge`.

**Permissions.** The service account (`LOCAL SERVICE`) may read the program and `aisignx.env` but change neither;
it may change the rest of `C:\ProgramData\AiSignX`, but not rename or delete that folder itself. Only settings
named `AISIGNX_...` are taken from `aisignx.env`; other lines (for example `PYTHONPATH=`) are ignored, both by the
installer and by the service. To change a setting, edit the file as an administrator. Installs made before this
change get the new permissions when you run the installer again. The installer refuses a data folder or
`aisignx.env` that is a link, or that is not owned by Administrators or SYSTEM. These permission steps have been
reviewed and checked on scratch folders, but **not yet run on a real install**.

**ffmpeg.** The service cannot use a copy in your user profile (where winget puts it), so the installer copies
`ffmpeg.exe` and `ffprobe.exe` to `C:\Program Files\AiSignX\tools` (read-only to the service) and sets
`AISIGNX_FFMPEG` and `AISIGNX_FFPROBE` in `aisignx.env`. Older versions put the copies in
`C:\ProgramData\AiSignX\tools`; an upgrade moves the setting to the new folder and deletes the old copies. A path
you set yourself is left alone. The installer refuses to copy into a folder or file that is a link.

Useful: *Task Scheduler* shows **AiSignX Server** (right-click > Run, End). The task runs `run-server.ps1` in
the program folder. The start-up script's output goes to `C:\ProgramData\AiSignX\logs\service.log`; the
application log is `aisignx.log` in the same folder. Settings are in `C:\ProgramData\AiSignX\aisignx.env`
(every variable is listed in [deployment.md](deployment.md#settings-and-data-folders)); after editing, restart
the task. Under `C:\ProgramData\AiSignX` you find `instance` (database, `secret_key`, `command_key`),
`uploads`, `downloads`, `backups` and `logs`.

## Linux

```bash
sudo ./scripts/install-server.sh
```

It finds or installs Python 3.10+ (apt, dnf, pacman or zypper), offers ffmpeg and Chromium, creates the system
user `aisignx`, installs the program in `/opt/aisignx` and your data in `/var/lib/aisignx`, writes
`/etc/aisignx/aisignx.env`, and enables the systemd service **aisignx** (hardened: it can only write to its own
data folder). Options: `--port 8080`, `--host 127.0.0.1` (listen on this machine only, for a reverse proxy),
`--open-firewall` (ufw or firewalld), `--no-start`, `-y`, `--source DIR`, `--prefix`, `--data-dir`, `--user`.

- Status and logs: `systemctl status aisignx`, `journalctl -u aisignx -f`.
- Settings: edit `/etc/aisignx/aisignx.env`, then `sudo systemctl restart aisignx`.
- **Upgrade:** run the same command from the newer AiSignX folder (database backed up first; the old program
  stays in `/opt/aisignx/app.prev`; data and `aisignx.env` are kept). The data folder holds `instance`
  (database, `secret_key`, `command_key`), `uploads`, `downloads`, `backups` and `logs`.
- **Uninstall:** `sudo ./scripts/install-server.sh --uninstall` (keeps data; `--purge` deletes it too, including
  `command_key`).

## Finish setup

Until the administrator account exists, the setup wizard answers in two cases only:

- in a browser **on the server PC itself**, at `http://localhost:5000/setup/` (use your port), or
- from another PC, with a **one-time setup link**. The installer prints one at the end, for example
  `http://192.168.1.50:5000/setup/?token=...` (with HTTPS through nginx: `https://192.168.1.50/setup/?token=...`).

A link is valid for 24 hours. Making a new link cancels the old one. Everyone else gets **Page not found** until
setup is done. Once the admin account exists, the link stops working and the wizard is gone.

To make a new link on an installed server:

- **Windows**, from an administrator PowerShell:
  `powershell -ExecutionPolicy Bypass -File "C:\Program Files\AiSignX\setup-link.ps1"`
- **Linux:** `sudo /opt/aisignx/setup-link.sh`

Both use the installed server's settings (only the `AISIGNX_...` lines of `aisignx.env`). The Linux one runs as
the service user. Add `--host signs.example.lan` to print the link for a name instead of the IP addresses. With
Docker, the container prints a link at every start (see [docker.md](docker.md)). Do not run a bare
`flask setup url` in the app folder of an installed server: it would not use the installed settings and data.
The link scripts have been run on scratch folders only, **not yet on a real install**.

## After installing

- **Screens and apps** connect to `http://<this computer's address>:5000` (see the player and app guides in
  [docs/clients.md](clients.md)).
- **HTTPS:** put a reverse proxy in front (see [docs/https.md](https.md)); then set `AISIGNX_SECURE_COOKIES=1`.
- **Backups:** the server makes them itself (Admin > Backups); the installer also makes one before every upgrade.
- **Firewall:** the Windows installer opens the port for private and domain networks only. On Linux use
  `--open-firewall` or open the port yourself.
- **Android and Windows apps:** upload the installers on the **Downloads** page ([downloads.md](downloads.md)).
- **All settings:** [docs/deployment.md](deployment.md).

## Troubleshooting

| Problem | What to do |
|---|---|
| "Python 3.10 or newer was not found" | Install it for all users (Windows: python.org, tick *Install for all users*) and run again. |
| The server does not answer after install | Look at the log (see above). A port already in use? Run again with `--port` / `-Port`. |
| Can open it on the server but not from a screen | The firewall: open the port (`--open-firewall`, or the Windows rule *AiSignX server*; it only covers private and domain networks, so set the network profile to *Private*). |
| "No Edge/Chrome" or "ffmpeg is missing" notes | Optional. Install them later and restart the service. |
| An upgrade went wrong | The old program is in `app.prev` and the database backup is in the data folder's `backups`. Swap the folders back and restore (docs/backup.md). |

## What has been tested

The Windows script was run on Windows 11 for everything that does not need administrator rights (copy, Python
environment, database migrations, backup before upgrade, starting the installed server). Registering the
Scheduled Task, the firewall rule and the folder permissions need elevation and were reviewed but **not yet run**.
The Linux script was syntax-checked and its file copy tested, but has **not been run on a real Linux machine**.
Please try it on a spare machine first and report what you see.

## HTTPS in the same run

Add `-Https` (Windows) or `--https` (Linux) to the install command and the installer finishes by running the nginx script
(`setup-nginx`): certificate, nginx, firewall and the secure settings. Without winget, the Windows installer downloads the
official Python 3.12 installer from python.org and checks that it is signed by the Python Software Foundation before running it.
Details: [https.md](https.md).
