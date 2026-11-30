# AiSignX v3: manual test checklist

Everything here needs a human, a real screen, or real hardware. Automated tests (about 1,300 on the server, plus the Windows and Android app suites) already
pass; this list covers what they cannot. None of the device sections have been run on more than the owner's Galaxy Tab and a Shield. Tick as you go; write what you saw next to anything that fails.

**Before you start:** restart the server (`flask --app wsgi serve`), open the admin in a browser, sign in as admin.
Restart the server after any server code change before testing it. Have ready: one Windows PC with the player app, the Android phone, tablet and/or Shield, a PowerPoint PC, and 2+
screens (or browser tabs at `/player`) for sync tests.

---

## A. Server installers (use a spare machine or VM, not your main server; Windows is the main target)

| # | Step | Expect | Result |
|---|---|---|---|
| A1 | Windows: `powershell -ExecutionPolicy Bypass -File scripts\install-server.ps1 -DryRun -Yes` | Lists every step, changes nothing | |
| A2 | Windows: run it for real (accept the admin prompt) | Ends with "AiSignX is installed" and a "Finish setup" step with setup links (`/setup/?token=...`) | |
| A3 | From another PC on the LAN, open `http://<server>:5000/setup/` without the token; then open a printed setup link | First "Page not found" (404); with the link, the setup wizard (create admin) | |
| A3a | On the server PC, open `http://localhost:5000/setup/` (before creating the admin) | Wizard opens without a link | |
| A3b | As administrator: `powershell -ExecutionPolicy Bypass -File "C:\Program Files\AiSignX\setup-link.ps1"`; try the old link, then the new one | New link printed; the old one gives 404, the new one opens the wizard; Audit log shows "Setup link made" | |
| A3c | Run `setup-link.ps1` from a PowerShell that is not elevated | Refused ("running as Administrator") | |
| A4 | Reboot the PC, do not log in, wait 2 min, open the address | Server is up (starts with the computer) | |
| A5 | Task Scheduler: end the "AiSignX Server" task's process | It comes back within ~1 min | |
| A6 | Run the installer again (upgrade) | "Backing up the database", server back up, data still there, `app.prev` exists; "Setup is already done" once the admin exists | |
| A6a | Upgrade with a failing backup (for example rename `C:\Program Files\AiSignX\venv` first, or lock `instance\aisignx.db`) | "The backup before the upgrade failed", nothing upgraded, old server started again | |
| A6b | Same, with `-SkipBackup` | Warns "Skipped, as asked", upgrades | |
| A6c | ffmpeg: on an old install whose `aisignx.env` has `AISIGNX_FFMPEG=C:\ProgramData\AiSignX\tools\ffmpeg.exe`, upgrade | The line now points at `C:\Program Files\AiSignX\tools`, `C:\ProgramData\AiSignX\tools` is gone, a video upload gets a length and thumbnail | |
| A6d | Put your own path in `AISIGNX_FFMPEG`, upgrade | "Kept your own AISIGNX_FFMPEG", the line is unchanged | |
| A6e | `icacls "C:\Program Files\AiSignX\tools"`, `icacls "C:\Program Files\AiSignX\setup-link.ps1"` | LOCAL SERVICE has read and execute (RX) only | |
| A7 | `-Uninstall`, then check `C:\ProgramData\AiSignX` | Service gone, data kept | |
| A7a | Install the Windows agent, then `-Uninstall` the server | `app`, `venv`, `tools`, `run-server.ps1`, `setup-link.ps1` gone; `C:\Program Files\AiSignX\Agent` and the agent still work | |
| A8 | Linux (best effort, never run): `sudo ./scripts/install-server.sh`, then `systemctl status aisignx`, reboot | Running, survives reboot; the end prints setup links | |
| A8a | Linux: `sudo /opt/aisignx/setup-link.sh`; then `ls -l /var/lib/aisignx/instance/setup-token.sha256` | New link; the file is owned by `aisignx` | |
| A9 | Linux: `sudo ./scripts/install-server.sh --uninstall` | Service removed, data kept, `/opt/aisignx/setup-link.sh` gone | |
| A10 | nginx (Windows): on an install made with the old `setup-nginx.ps1 -AutoUpdate`, run `scripts\setup-nginx.ps1` again (no options) | The SYSTEM task "AiSignX nginx update" is gone; nginx is downloaded again into an admin-only folder | |
| A11 | `icacls C:\ProgramData\AiSignX\nginx`, `icacls C:\ProgramData\AiSignX\tls`, `icacls C:\ProgramData\AiSignX\aisignx.env` | LOCAL SERVICE: read only on nginx (except its logs, temp and state folders), tls and aisignx.env | |
| A12 | With nginx running as LOCAL SERVICE: browse a few pages, then replace the certificate on System > HTTPS | `nginx\app\logs\access.log` grows, uploads work (temp), the reload task picks up the new certificate | |
| A13 | `install-server.ps1 -Https` on a fresh machine | The setup links at the end are `https://...` (nginx's port), and open the wizard | |
| A14 | Docker: `docker compose up -d`, then `docker compose logs aisignx` | The log shows a setup link (`/setup/?token=...`); it opens the wizard | |

macOS is dropped: the install script still has a launchd branch, but it is not supported and not tested.

## B. Downloads and updates

| # | Step | Expect | Result |
|---|---|---|---|
| B1 | Sidebar > Downloads (also in the user menu), as admin | Page opens with an "Add a file" form | |
| B2 | Upload the Android APK, kind "Android player app" | Listed with size and SHA-256 | |
| B3 | On the phone's browser: sign in, open `http://<server>:5000/downloads/`, tap the APK | Downloads; Android asks to allow installs from the browser, then installs | |
| B4 | Compare the shown SHA-256 with `certutil -hashfile <file> SHA256` on the PC | Same | |
| B5 | Sign in as a viewer: Downloads page | Can download, no upload/remove buttons | |
| B6 | Signed out: open a download link | Redirected to sign in | |
| B7 | Admin > Updates: "Check now" | Shows "Up to date" or "no releases published yet" (no error page) | |
| B8 | Turn the check off, then on | Button label changes, setting sticks | |

## C. Device agent (real devices)

For each: Displays > the display > Edit > "Device agent": tick **Restart watchdog**, **Allow restart**, **Allow
log collection**, save. (Install the newest app build first.)

**Windows app**

| # | Step | Expect | Result |
|---|---|---|---|
| C1 | Display page shows the agent card with the app version | Card present, capabilities listed | |
| C2 | Click **Restart player** | Player closes and reopens within ~1 min; command shows "done" | |
| C3 | Kill the player in Task Manager | It is started again within ~1-2 min | |
| C4 | Click **Collect logs**, wait, then Download | A .gz file downloads; open it: no PIN, tokens or cookies in it | |
| C5 | Untick "Allow restart", click Restart | Refused with a clear message | |

**Android (phone and Shield)**

| # | Step | Expect | Result |
|---|---|---|---|
| C6 | Restart player | App restarts and shows the player again | |
| C7 | Collect logs and download | File arrives, no secrets in it | |
| C8 | Freeze the page if you can (airplane mode is not a freeze; skip if you cannot) | n/a, note if the app ever stays stuck | |
| C9 | Shield only: leave playing 1 hour | Still playing; Displays > diagnostics shows no "gave up" | |

## D. Synchronized playback

Make a group with 2+ displays, tick **Synchronized playback**. Put 3 slides in its playlist: an image, a
video, a YouTube clip.

| # | Step | Expect | Result |
|---|---|---|---|
| D1 | Start all screens | Same slide at the same moment (within a fraction of a second) | |
| D2 | **YouTube clip** with start and end set (for example `VIDEOID 0:10 0:40`) | Plays once from the start time to the end time, then the slide ends and the next one shows. It must NOT loop over and over. | |
| D3 | YouTube with only a start time | Plays from the start; the slide lasts the item's duration (set it to the length you want) | |
| D4 | RSS news slide, list mode, on screens with **different sizes or orientations** (landscape and portrait) | Pages change at the same moment; landscape screens all show the same 3 headlines, portrait screens the same 4 | |
| D5 | RSS: wait until the feed refreshes (or change it) | New headlines appear on all screens at the next page change, not at random moments | |
| D6 | Pull the network cable from one screen for 1 minute, put it back | It rejoins in sync | |
| D7 | Web player, Windows app and Android in the same group | All three show the same slide | |

## E. Plugins and playback

| # | Step | Expect | Result |
|---|---|---|---|
| E1 | Stock ticker: enter the Finnhub key on the plugin's page | Saved; quotes show | |
| E2 | YouTube: captions off | No captions visible. Captions on: captions visible | |
| E3 | YouTube: mute and volume from the playlist | Applied on the screen | |
| E4 | Go offline (unplug) with news, stocks and YouTube slides | Screen shows the offline notice or the last data, then moves on; it does not freeze | |
| E5 | Android Shield: the big MP4 with fast-forward and rewind | Smooth, no freezes | |
| E6 | A web page item | Shows the page (or a screenshot), no error | |
| E7 | Restart the app on the Galaxy and the Shield (so nothing is cached), then play the biggest MP4 in a synced playlist. Watch the FIRST showing, and note how it looks | Plays without freezing and without a green block. If it still freezes, it should recover within a few seconds (look in the display's diagnostics/errors for "video not advancing, nudging play()" or "sync seek waits for the video to load"). Tell me what you saw | |

## F. Content and server basics

| # | Step | Expect | Result |
|---|---|---|---|
| F1 | Upload an image, a video, add a web URL | Thumbnails and durations appear | |
| F2 | Media > "Fix this file" on a video flagged as hard to play | Converted copy plays on the weak device | |
| F3 | Pair a new display with the short code | Appears online in the list | |
| F4 | Unplug a display | Goes offline in ~minutes and an alert is raised | |
| F5 | Emergency message | Shows on all screens at once and clears when ended | |
| F6 | Backups > create, then restore on a spare instance | Data comes back | |

## G. PowerPoint add-in (from the installer zip)

| # | Step | Expect | Result |
|---|---|---|---|
| G1 | On another PC, unzip and run the launcher; trust the certificate | Installs, ribbon button appears in PowerPoint | |
| G2 | Plugins window: enter server and token, **Test** | Clear success or failure message | |
| G3 | Upload a slide deck as images | Appears under Media | |
| G4 | Open the deck from a network drive as another user | Works without changes (their own token) | |

## H. Emergency: saved messages, schedule and API

| # | Step | Expect | Result |
|---|---|---|---|
| H1 | Emergency > fill the form, name it, **Save as template** | Saved; nothing is sent; no "send now?" prompt | |
| H2 | **Send now** on the saved message | Asks to confirm, then every chosen screen shows it within seconds | |
| H3 | Clear it | Screens return to normal content | |
| H4 | Scheduled: pick the saved message, start 2 minutes from now, stays up 3 minutes | Appears on screens at the start time (within ~30 s), disappears 3 minutes later; history shows "expired" | |
| H5 | Schedule one, then Cancel it before it starts | Nothing is sent | |
| H6 | Stop the server for 15 min across a scheduled start, then start it | Plan shows **missed**, nothing is sent late | |
| H7 | Delete the group a saved message targets, then Send now | Refused with a message; it does NOT go to all screens | |
| H8 | API: make a token with **emergency:send** (user menu > My API tokens); `curl -X POST -H "Authorization: Bearer TOKEN" http://SERVER:5000/api/v1/emergency/templates/ID/send` (ID is shown on the Emergency page) | 201; screens show it. Run it twice: second answer says already live, no duplicate | |
| H9 | `curl -X POST -H "Authorization: Bearer TOKEN" http://SERVER:5000/api/v1/emergency/clear` | Screens clear | |
| H10 | A viewer-role user: try to create a token with emergency:send | Not offered | |

## I. Update notice

| # | Step | Expect | Result |
|---|---|---|---|
| I1 | Upload an APK (or Windows installer) to Downloads with a version newer than the one on a device | That display's page shows "Update available: <version>" next to its app | |
| I2 | Same version as the device | No notice | |

## J. Galaxy tablet as a locked kiosk (QR provisioning) - see docs/android-kiosk.md

Use a tablet that holds nothing you need. First upload the newest Android APK on Downloads.

| # | Step | Expect | Result |
|---|---|---|---|
| J1 | Downloads > **Set up an Android tablet as a kiosk**; name it, tick lock and manage, add your Wi-Fi, **Make the QR code** | A QR code appears; the page names the app and version it will install | |
| J2 | Factory reset the tablet. On the Welcome screen tap the same spot 6 times, scan the code | The tablet downloads the app from your server (no Google account needed), installs it, and shows "Setting up this screen" | |
| J3 | Wait | The tablet appears in Displays already paired, and plays its playlist with no one touching it | |
| J4 | With Lock player on: try Home, Back, Recents, pulling down the status bar, power menu | None leave the app; the screen stays on while charging | |
| J5 | On the display page, press **Reboot the device** | It reboots, comes back, and goes straight back to the player | |
| J6 | Upload a newer APK (higher version) to Downloads, open the display page, press **Push the update** | The tablet installs it silently and returns to the player | |
| J7 | Lock the tablet, do the 7-tap exit and enter the PIN | Setup opens and shows "Unlocked for N more minutes"; the lockdown does NOT come back (no "lockdown engage" in the log) for 10 minutes, also not after Home or after opening Wi-Fi/Display/Date/Sound/Apps/About pages; the log has a `user_setup_complete=... device_provisioned=...` line. Press "End the unlock now": the player returns and locks. After 10 minutes the lockdown comes back by itself. Also check which settings pages open (the main page may still close by itself) | |
| J8 | Setup > **Factory reset this device** (Device Owner only): Cancel, wrong word, then RESET; or alternatively Lock player off and Settings > Factory data reset | Cancel and a wrong word erase nothing; RESET erases the tablet, which then shows the Welcome screen and can be provisioned again from J2 | |
| J9 | Try Reboot / Push the update with those switches off (Edit > Device agent) | Refused with a message | |
| J10 | With the lockdown on, hold Power + Volume Down and choose Power off | The power menu opens even in the lockdown and the tablet shuts down. There is no remote shutdown; the admin can only reboot (J5). Write down if your model behaves differently | |
| J11 | Displays > Edit > Screen: set Brightness to 50 %, then a night window a few minutes from now | The picture darkens at once (and again at the window start, back at its end); an emergency message shows at full brightness; the device's own backlight does not change | |

## K. Windows: reboot, startup and updates (signed commands)

Use a spare Windows PC with the installed app (not `npm start`). Edit the display > Device agent: switch on reboot, startup and update.

| # | Step | Expect | Result |
|---|---|---|---|
| K1 | Display page > Device agent | Shows the agent version and the new abilities; the buttons are enabled | |
| K2 | **Reboot the device** | The PC restarts about 30 seconds later; the display page shows the command done | |
| K3 | Startup form: Start the player at sign-in = On | After the next sign-in the player starts by itself | |
| K4 | Startup form: Run as = the Windows shell, then sign out and in | The player replaces the desktop; there is no taskbar. If the player is closed, the desktop appears again (fallback) | |
| K5 | Startup form: Run as = An app | The normal desktop returns after the next sign-in | |
| K6 | Upload a newer installer, **Push the update** | The app installs it and comes back; in shell mode the Explorer desktop does not appear | |
| K7 | Press Reboot twice within 10 minutes | The second is refused | |
| K8 | Windows app 3.6.0, external monitor with DDC/CI on: Displays > Edit > Screen, Brightness 40 %, then a night window a few minutes from now | The monitor's own brightness changes (its on-screen menu shows the new value), no darkening layer; an emergency shows at full brightness; 100 % sets it back. A monitor without DDC/CI: the picture is darkened instead | |

## L. Windows: privileged agent (docs/windows-agent.md)

A spare Windows PC with the installed player, a standard (non-admin) Windows account for the screen, and the signing certificate of the build PC. Build the kit on the build PC first (`npm run dist:win`, then `scripts\Build-Agent.ps1`).

| # | Step | Expect | Result |
|---|---|---|---|
| L1 | Display page > Privileged agent > **Enroll the privileged agent** (as an admin) | A one-time code and a ready command line, shown once | |
| L2 | On the PC, PowerShell **as administrator**: run the command line from the page with `-KioskUser <the screen account> -AllowReboot -AllowStartup -AllowUpdate` | The script prints the plan and finishes with "The agent is running" | |
| L3 | Run the same script in a normal (not elevated) PowerShell | It refuses: "Run this script elevated" | |
| L4 | Run it with a wrong `-KeyFingerprint` | Enrollment stops with "does not match the fingerprint"; no task is created | |
| L5 | Display page | "Privileged agent" card shows enrolled, last seen under a minute, the abilities, and the player's own Tier B buttons now talk to the agent | |
| L6 | Task Scheduler (or `Get-ScheduledTask 'AiSignX Agent'`) | Runs as SYSTEM, starts at boot, restarts after `taskkill /F /IM aisignx-agent.exe` within a minute | |
| L7 | As the standard user: try to change, rename or delete anything in `C:\ProgramData\AiSignXAgent` and `C:\Program Files\AiSignX\Agent`; try to plant a junction there | Access denied everywhere except reading `public\status.json`; the agent keeps working | |
| L8 | Press **Reboot the device** | The PC restarts about 30 seconds later; the command shows done | |
| L9 | Startup form: shell mode, then back to app mode | Works with nobody logged in (the agent edits the kiosk user's profile) and is undone cleanly | |
| L10 | Sign the installer with the pinned certificate (`scripts\Sign-Installer.ps1`), upload it, **Push the update** | The agent installs it silently, the player comes back on the new version, the command shows done, the card shows last update "ok" | |
| L11 | Upload the same installer **unsigned** and push the update | Refused: command failed with "bad_signature"; the running player is untouched; nothing left in `ProgramData\AiSignXAgent\staging` | |
| L12 | Sign with a **different** self-signed certificate and push | Refused with "wrong_signer" | |
| L13 | Change one byte of a signed installer, upload, push | The server's hash is of the changed file, so Windows reports a broken signature: refused ("bad_signature") | |
| L14 | Push an update that does not start (a deliberately broken build signed with the right key) | After 10 minutes the agent reinstalls the previous version once; the card shows "rolled back" | |
| L15 | With the agent running, try the in-app path: stop the agent task and restart the player | Within 15 minutes of the agent stopping, the player's own reboot/update/startup handling is live again (until the agent returns) | |
| L16 | Display page > Privileged agent > **Turn on automatic sign-in** (over https): kiosk account name and password, then your own AiSignX password | Accepted; the command history shows no password; after delivery the database row has no ciphertext | |
| L17 | Reboot the PC | Windows signs the kiosk account in by itself | |
| L18 | `reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultPassword` | Not found (the password is an LSA secret, not a registry value) | |
| L19 | Try the form over plain http from another PC; try as an editor; try another account name | Refused each time | |
| L20 | **Turn it off** | Windows asks for the password at the next boot; the LSA secret is gone | |
| L21 | `Install-Agent.ps1 -Uninstall -Yes`, then press **Remove agent** on the display page | Task, folders, certificate trust and the auto-login/startup settings are gone; the player works as before | |
| L22 | Run the script against `http://` and again against `https://` | A warning for http; the auto-login form is refused over http | |
| L23 | Run the script with `-DryRun` first | Checks every parameter and prints the plan; changes nothing | |

## M. Android TV box or phone: install link (docs/android-tv.md)

Only the NVIDIA Shield has been tried. Upload the newest Android APK on Downloads first.

| # | Step | Expect | Result |
|---|---|---|---|
| M1 | Downloads > **Set up an Android tablet as a kiosk**, scroll to **Phones that are already set up, and Android TV boxes**, press **Make an install link** | A short address such as `192.168.1.19:5000/get/K7M2Q9XD` and a QR code; a new link replaces the old one; valid 7 days | |
| M2 | Phone: scan the QR code, **Download the app**, allow installs from the browser, install | The app installs and opens its setup screen | |
| M3 | TV box: install Downloader (AFTVnews) from the box's store, type the full address with `http://`, open the page, **Download the app**, Install | The app installs after you allow Downloader to install apps | |
| M4 | In the app: server address, **Test**, **Save and start**, then pair the code under Displays > Pair a display | The screen plays its playlist | |
| M5 | Open the install link with a wrong or expired code, or while signed out | A 404 page for a wrong or expired code; no login needed for a valid one | |
| M6 | Chromecast with Google TV, Fire TV (if you have one) | Same route as M3; note what differs | |
| M7 | Downloads > Set up an Android tablet: fill in a name, press **Make a QR code to install as an app (no reset)**; scan it with a phone, install, press **Open AiSignX and pair**, confirm | The screen appears under Displays already paired and plays; a second scan of the same code fails after pairing | |
| M8 | NVIDIA Shield (not Device Owner): turn **Lock player** on, then press the mouse's Home button and the remote's Home | The player stays or comes straight back; the hidden exit with the PIN is the only way out | |
| M9 | Tablet (Device Owner): Setup > **Factory reset this device**, type RESET, Erase | The tablet erases and restarts. If not: a message box says why, and Collect logs shows the `factory reset` lines | |
| M10 | A video playing: press fast forward repeatedly, also past the end | It never jumps to the next item (stops 2 s before the end); Next/Previous still skip | |
| M11 | Two screens in synchronized playback with player controls on: press Next on one | Only that screen moves; after the display's *Resume after* time it rejoins the group on the shared slide | |

## N. HTTPS with nginx (docs/https.md)

| # | Do this | Expected | Result |
|---|---|---|---|
| N1 | Admin > System > **HTTPS**: enter the server's name and IP, **Make a self-signed certificate** | Names, expiry in about 3 years and a SHA-256 appear; no private key is shown anywhere | |
| N2 | Windows: `scripts\setup-nginx.ps1 -Hostname <name>,<ip>` from an elevated PowerShell | It downloads nginx, writes the configuration, `nginx -t` says valid, and `https://<name>/` opens (with a browser warning for a self-signed certificate) | |
| N3 | After N2: sign in, open a screen's player page over https, watch a live change (SSE) and upload a video above 100 MB | Sign-in works (secure cookie), the screen updates within a second or two, the upload finishes | |
| N4 | After N2: from another PC open `http://<ip>:5000/` and `http://<ip>/` | Port 5000 does not answer; port 80 redirects to https | |
| N5 | On the HTTPS page, make a new self-signed certificate (or import a bought one) and wait 5 minutes | The browser shows the new certificate's fingerprint without restarting anything | |
| N6 | Import a certificate with the wrong key, an expired one, and a certificate without its intermediates | The first two are refused with a clear message; the third is accepted with a warning | |
| N7 | `scripts\setup-nginx.ps1 -Update` (when a newer stable exists) and then with a deliberately broken `nginx\app\conf\mime.types` | The update installs and nginx answers; the broken one goes back to the old nginx by itself | |
| N8 | A screen (Android and Windows) paired over `https://`, with a bought certificate and then with the self-signed one | The bought certificate just works; the self-signed one asks to pin (compare the SHA-256) or must be installed as trusted first | |
| N9 | Linux (if you use it): `sudo scripts/setup-nginx.sh --host <name>`, then `--letsencrypt` on a public name | The same as N2/N5; the certificate renews itself | |
| N10 | Built-in HTTPS, no nginx: `flask --app wsgi serve --https-port 8443` with a certificate from N1 | `https://<ip>:8443/` opens (browser warning until the CA is trusted); from another PC `http://<ip>:5000/login` goes to `https://<ip>:8443/login`; on the server PC `http://localhost:5000/` still works | |
| N11 | After N10: the Galaxy Tab and the Shield paired over `https://<ip>:8443`, pinned; play a playlist with a large video for an hour, push live changes | Playback and live changes work; the video seeks (Range); nothing in Admin > Logs about TLS errors | |
| N12 | After N10: make a new self-signed certificate on System > HTTPS and wait one minute | A browser on a new connection shows the new fingerprint without a restart (pinned screens will refuse it: test on a spare screen) | |
| N13 | `python -m aisignx.service_entry` with `AISIGNX_HTTPS_PORT=8443` on an empty data folder | The database is made, a certificate appears in `tls\`, the setup link is printed and opens the wizard over https | |
| N14 | After N13: on a second Windows PC, run the Windows command from System > HTTPS in PowerShell as administrator | It downloads `/ca.crt` over http, the fingerprint matches, the CA is in `certlm.msc` > Trusted Root; Edge opens `https://<ip>:8443/` with no warning | |
| N15 | After N14: the Linux command on a Debian or Ubuntu PC; then `curl https://<ip>:8443/healthz` | No certificate error | |
| N16 | After N14: change the server PC's IP address (or add a second adapter), wait up to an hour (or restart) | A new certificate with the new address is used without a restart; the PC from N14 still trusts it | |
| N17 | Over plain http from a tablet: the install link `/get/<code>` and its app download; the Android QR provisioning on a factory-reset tablet | Both work over http; any other page of the admin goes to https | |
| N18 | On the server PC, the setup wizard at `http://localhost:5000/setup` in Edge and in Firefox with an HTTPS port set | The wizard finishes and the sign-in holds (cookies over http on localhost) | |

## O. One Windows setup .exe and agent approval (docs/windows-agent.md)

| # | Do this | Expected | Result |
|---|---|---|---|
| O1 | Run `AiSignX Player Setup 3.4.0.exe` on a PC | Windows asks for administrator permission; a page asks for the server address, a **drop-down of the PC's accounts** (first entry "none") and three permission boxes | |
| O2 | Finish with a server address; the player starts | The player shows a pairing code. Task Scheduler has **AiSignX Agent** (SYSTEM). The Start menu has **Connect AiSignX agent** | |
| O3 | Displays > Pair a display: type the code and tick **Also approve the privileged agent** | Within about a minute the display page shows the agent **running**; the agent log says approved | |
| O4 | Repeat on another PC but do NOT tick the box | The display page shows "The agent on <PC> is waiting for approval" with **Approve** / **Reject**; Approve connects it; Reject leaves it unconnected | |
| O5 | Reboot, update and "How the player runs" on the display page | They work through the agent (signed commands), as in section L | |
| O6 | Uninstall the player from Windows | The agent task and `Program Files\AiSignX\Agent` are gone | |
| O7 | Downloads > Set up a Windows PC, leave the account empty, run the script on a PC | The script lists the PC's accounts, pairs, installs the .exe and the agent connects without any code | |
| O8 | Over plain http and then over https (nginx) | Both work; over http the page and docs warn that the agent trusts the server's key on first contact | |

## P. Image sources (docs/image-sources.md)

| # | Do this | Expected | Result |
|---|---|---|---|
| P1 | Plugins > Image sources: add a **folder** with a few pictures, wait a minute | The page shows "N images, N new"; the pictures appear under Media > Image sources, not in the main list | |
| P2 | Add a picture to the folder, change one, delete one | Within the check interval (or **Sync now**) they are copied, replaced and removed | |
| P3 | Add a playlist item: Plugins > Image library > *A connected source* | The screen shows the pictures; a new picture shows up without editing the item | |
| P4 | A network share (`\nas\photos`) as a folder source, with the service running as LOCAL SERVICE | It either works or says the folder cannot be read (give the service account access) | |
| P5 | A WebDAV address (Nextcloud) and a Nextcloud share link | Test lists the pictures; sync copies them | |
| P6 | A shared Google Drive folder with an API key | Works; a wrong key or a private folder gives a clear message | |
| P7 | OneDrive share link, Dropbox folder link, Flickr user id | Each lists and copies pictures (note anything that differs) | |
| P8 | Remove a source | Its copied pictures are removed from the library and from playlists | |

## Q. Fleet pages

| # | Do this | Expected | Result |
|---|---|---|---|
| Q1 | Open a display page and change its state from another place (stop its player, push a command) | Status, commands and the agent card change within about 6 seconds without reloading; typing in a form is never interrupted | |
| Q2 | Displays > **App updates** with two screens behind (one Windows, one Android) | Both listed with their versions; tick one, **Update selected** | Only that one gets the command; its status goes waiting > installing > installed; the other stays untouched | |
| Q3 | A screen whose update switch is off, or an app that cannot update itself | It is refused with the reason, the others still update | |
| Q4 | An update that fails (for example an installer signed by another certificate) | Status shows **Failed** with the reason and a way to try again | |
| Q5 | Tick three screens on the Displays list, **Edit selected together**, change only the volume | Only the volume changes on all three; everything else is untouched | |
| Q6 | Edit page of a Windows PC, an Android tablet and a browser screen | *Windows settings*, *Android settings* and *Browser settings* with wording for that system | |

## R. Windows server setup program (docs/server-setup.md; a spare PC or VM, never your main server)

Build it first: `tools\windows-build\Build-ServerSetup.ps1 -SignThumbprint <your player certificate>`. Nothing in
this section has been run yet.

| # | Do this | Expected | Result |
|---|---|---|---|
| R1 | Run `AiSignX-Server-Setup-<version>.exe` on a clean Windows 11 PC, accept the defaults | Pages: install folder, data folder, ports, options; ffmpeg downloads; finish page shows a setup link and opens `http://localhost:5000/setup/` | |
| R2 | `sc.exe qc AiSignX`, `sc.exe qprivs AiSignX`, `Get-Service AiSignX` | Runs as `NT SERVICE\AiSignX`, delayed auto start, only the two privileges, Running | |
| R3 | Create the admin in the wizard, then sign in from another PC at `https://<server>:8443/` | Works (certificate warning until the CA is trusted) | |
| R4 | `icacls "C:\Program Files\AiSignX\Server"`, `icacls C:\ProgramData\AiSignXServer`, `icacls C:\ProgramData\AiSignXServer\tls\ca.key`, `icacls C:\ProgramData\AiSignXServer\uploads` | As in "Permissions": no Users entry on the data folder; the key only for the service, Administrators, SYSTEM, owned by Administrators; `OWNER RIGHTS` (RX, inherit only) on uploads | |
| R5 | As a normal (non-admin) user, try to open `C:\ProgramData\AiSignXServer` | Access denied | |
| R6 | Upload a video, add a web page | Video gets a duration and thumbnail (ffmpeg); web page gets a screenshot (Edge under the virtual account) | |
| R7 | Reboot, do not sign in, wait 2 minutes | Server answers | |
| R8 | End the `python.exe` of the service in Task Manager | The service starts it again within about 10 seconds | |
| R9 | Pull the network cable, run setup again | ffmpeg download fails with a warning; setup finishes; the server runs | |
| R10 | Setup with a port in use (start something on 8443 first) | The Ports page says which program uses it | |
| R11 | Silent: `setup.exe /VERYSILENT /SUPPRESSMSGBOXES /HTTPSPORT=9443 /HTTPPORT=5080 /NOFFMPEG /LOG=C:\Windows\Temp\s.log`; `echo $LASTEXITCODE` | Exit 0, server on 9443/5080, firewall rules for both ports | |
| R12 | On a Public network, with the firewall option | Finish page notes that the network is Public | |
| R13 | Uninstall, answer **Yes** (keep) | Service, firewall rules and program folder gone; `C:\ProgramData\AiSignXServer` still there; `C:\Program Files\AiSignX\Agent` untouched | |
| R14 | Install again | Uses the kept data folder (its marker is accepted, `DataId` written again); no new setup link (admin exists); paired screens reconnect | |
| R15 | `unins000.exe /VERYSILENT /PURGE` | The data folder is deleted too | |
| R15a | Change `config\.aisignx-data` to another GUID, then `unins000.exe /VERYSILENT /PURGE` | The data folder is kept; the uninstaller says the marker does not match | |
| R16 | Windows 10 1809 and Server 2022 | Same as R1 to R3 | |
| R17 | Upgrade: build a setup with a higher `__version__`, run it over R1's install with a paired screen | Install and data folder pages skipped; `setup-backups\pre-upgrade-<old>-<new>-...` appears with `hashes.txt`, and `icacls` on `setup-backups` shows only Administrators and SYSTEM; finish page says "upgraded"; `current` points at the new version; the screen reconnects; Apps list shows the new version | |
| R18 | Upgrade again to a third version | Only the last two `versions\` folders remain; ffmpeg was not downloaded again (same pin) | |
| R19 | Rollback: in a test build, make `service_entry` exit at once (or block the HTTPS port with another program after Preflight), then upgrade | Exit code 12; the old version runs and answers; `current` points back; the database is the pre-upgrade one; Apps list shows the old version | |
| R20 | Run R1's setup (older version) over the newer install | Refused at the start, nothing changes | |
| R21 | Convert: on a spare PC, install with `scripts\install-server.ps1` (plain HTTP, port 5000), pair a screen, then run the setup program | Asked to convert; data page skipped; ports 8443/5000 offered; finish page says converted; the screen keeps playing over http://...:5000; `AiSignX Server` task gone; old files in `Server\legacy`; `aisignx.env.converted-<date>` beside `config\` | |
| R22 | Convert an install that has nginx (`setup-nginx.ps1`) | HTTPS port = nginx's port; the same certificate is served (fingerprint unchanged); no `AISIGNX_PROXY_HOPS` in `config\aisignx.env` | |
| R23 | Conversion rollback: block the new HTTPS port with another program after the Ports page, then convert | Exit code 12; the `AiSignX` service is gone; the old task is enabled and the old server answers on its port | |
| R24 | After a conversion, run `scripts\install-server.ps1` | It refuses (the `AiSignX` service exists) | |
| R25 | Silent setup on a PC with an `install-server.ps1` install, without and with `/CONVERT` | Without: refused, nothing changes; with: converted | |
| R26 | After R21: `icacls` and the owners (`Get-Acl`) of `C:\ProgramData\AiSignX`, its `instance\aisignx.db`, `instance\secret_key`, `tls\ca.key`, `tls\server.key` | Owner Administrators everywhere (not LOCAL SERVICE); no LOCAL SERVICE rule; `config\.aisignx-data` exists and its GUID is `DataId` in `HKLM\SOFTWARE\AiSignX\Server` | |
| R27 | Upgrade silently with `/DIR="C:\AiSignX2"` | Refused before anything is copied (the server is installed elsewhere); the old server runs | |
| R28 | New install with `/DATADIR=C:\ProgramData\AiSignX` on a PC where the Windows player's set-up script ran (it has `setup.json` or a Users rule) | Refused before anything is copied | |
| R29 | New install with `/DATADIR=` a folder with some files in it, and with `/DIR=` a non-empty folder or `C:\AiSignX\Server` | Each refused (not empty; Authenticated Users may change new folders in `C:\`) | |
| R30 | Fresh install with `/LOG`: read the log | It shows `link=<hidden>`, never `token=` | |
| R31 | Upgrade a 3.0.0b1 install (data in `C:\ProgramData\AiSignX`) | Accepted; the marker and `DataId` appear; old copies in `backups\pre-upgrade-...` are left alone | |
| R32 | Upgrade, but make step 0 refuse (for example a file owned by a standard user in `<install>\versions`, copied in after the Ports page) | Exit code with "error"; the `AiSignX` service runs again with the old version | |
| R33 | As a standard user, register a task named `AiSignX Server` that points at a copy of `run-server.ps1` in your profile, then run setup as admin | No convert prompt for it (the task does not run as LOCAL SERVICE); with `/CONVERT`: refused, nothing changes | |
| R34 | Before R21's conversion, as LOCAL SERVICE (`psexec -u "NT AUTHORITY\LocalService"`, or a task), make `setup-backups` in the old data folder with a rule for LOCAL SERVICE, and add `LOCAL SERVICE:F` on `instance\secret_key` | The rule on `setup-backups` is gone (only Administrators and SYSTEM); after the conversion `icacls instance\secret_key` shows only inherited rules | |

---

**Report back with:** the row numbers that failed and what you saw (a screenshot helps). Logs: Admin > Logs, and
for apps use Device agent > Collect logs.
