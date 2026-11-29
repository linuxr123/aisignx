# Player apps (Electron and Android)

AiSignX has two player apps for screens that should run unattended:

- **AiSignX Player for Windows** (Electron, `clients/electron-client`, version 3.1.0). Windows
  10 and 11 are the supported platform. A Linux build target exists (AppImage and deb) but has
  never been run; Linux is best effort. macOS is not supported and has no build.
- **AiSignX Player for Android** (`clients/android-client`, version 3.0.4): phones, tablets and
  Android TV boxes, Android 8.0 or newer.

A third kind of screen needs no app: any browser on `/player/` (see
[deployment.md](deployment.md#kiosk-browser-on-the-screen)). It cannot be locked, restarted or
updated from the admin.

Nothing in the apps has been run on more hardware than the owner's Samsung Galaxy tablet
(Android) and an NVIDIA Shield (Android TV). The Windows app, the Windows agent and the Linux
build have not been tested on other machines. Where this page says what an app does, that is
what the code does; it is not a promise that a device accepts it.

Both apps are kiosk shells around the same browser player that runs at `/player/`. Pairing,
playback, schedules, emergency messages and live updates all happen in that page, so a screen
behaves the same in a browser and in an app. The apps add what a browser can't do well:

| | Electron | Android |
|---|---|---|
| Setup screen with a connection test | yes | yes |
| HTTPS with a self-signed certificate (pinning) | yes | yes |
| Plays after a restart while the server is down | yes (page snapshot and media cache) | yes (page snapshot and media cache) |
| Full screen, blocked keys, keep-awake | yes | yes (immersive mode, remote keys blocked) |
| Starts by itself | Windows login item, XDG autostart for the Linux AppImage | Home-app mode, or a boot receiver |
| Restarts after a crash | renderer crash and hang watchdogs | WebView renderer crash handler |
| Reported to the admin as | `electron-3.1.0` and the PC name | `android-3.0.4` and the device model |
| Unlock PIN to leave the player | all Ctrl+Alt shortcuts | the hidden exit gesture |
| Screen rotation | page (CSS) | the device itself; page (CSS) on TV boxes |
| Screenshot of the real screen | yes | yes |

You can still use a plain browser in kiosk mode (see [deployment.md](deployment.md#kiosk-browser-on-the-screen)).
The apps are better when screens restart while the network is down, or when the server uses a
self-signed certificate.

## Install

**Where the installers come from.** Build them (see [Build](#build)) and upload them on the
**Downloads** page (kinds **Windows player app** and **Android player app (APK)**; the page detects the kind and
version of a file). The page then lists them for download and shows **Update available** on
displays that run an older version. See [downloads.md](downloads.md).

**Windows:** run `AiSignX Player Setup 3.1.0.exe`. It is an assisted installer (not one-click)
and installs for the current user by default; it starts the app at the end. The installer is
code-signed only when you build it with your own certificate (`AISIGNX_SIGN_THUMBPRINT`, see
[windows-agent.md](windows-agent.md#build-on-the-build-pc)). An unsigned or self-signed installer
makes Windows SmartScreen ask for confirmation (**More info > Run anyway**).

**Android phone or TV box that is already set up:** on **Downloads**, press **Set up an Android
tablet as a kiosk (QR code)**. The bottom card, **Phones that are already set up, and Android TV
boxes**, makes an install link. Press **Make an install link**. You get an address such as
`https://192.168.1.19:8443/get/K7M2Q9XD` (and a short plain-HTTP form, `192.168.1.19:5000/get/K7M2Q9XD`, to
type with a remote) and a QR code. The code is 8 characters, not case sensitive, and
the link works for 7 days; making a new link replaces the old one. The page at `/get/<code>`
needs no login. It offers the newest Android app from its public HTTPS copy (see
[downloads.md](downloads.md#public-https-copy-of-the-android-app)), shows the server's HTTPS
address and the CA fingerprint, and tells the person to pair the screen in the admin. It cannot pair
anything itself.
A phone scans the code with the camera; on a TV box type the address, see
[android-tv.md](android-tv.md).

**Android tablet you can wipe:** the factory-reset QR route installs the app, makes it Device
Owner and pairs it without typing anything: [android-kiosk.md](android-kiosk.md). The QR code
carries the pairing secret, the app checksum, the server's command key, its HTTPS address and the
fingerprint of its certificate authority (`ca_sha256`).

**How the apps learn the server's CA** (server side, Android app 3.0.13 and Windows app 3.7.0):

- Every place that hands a device the server address also hands it `ca_sha256`: the SHA-256 of the CA
  certificate's DER bytes, 64 lower-case hex characters. The app downloads `/ca.crt` and keeps it only
  when the fingerprint matches. It tries `<server address>/ca.crt` first, then
  `http://<same host>:5000/ca.crt`.
- The server also sends `ca_url` (Android QR extras, `ca_url` in the `aisignx://pair` link, the TV
  script's `com.aisignx.player.CA_URL`). The apps do not use it; they try the two addresses above.
- Windows set-up script: it downloads `/ca.crt`, checks the fingerprint, adds it to
  `Cert:\LocalMachine\Root`, then uses `https://` for everything else. It writes `caSha256` next to
  `server` in `C:\ProgramData\AiSignX\setup.json`, which the player reads on its first start.
- Paired apps: the server puts `ca_pem` and `ca_sha256` in the manifest and in the heartbeat answer. The
  apps read them from their own manifest request only (not from the heartbeat), over the connection they
  already trust, so a screen that pinned a certificate can move to the CA.
- An address that the built-in HTTPS does not serve (Caddy or nginx with its own certificate) gets no
  fingerprint. An address that the HTTPS certificate does not name gets no code or script at all: the
  set-up page shows **Issue again with these addresses** first.
- **Windows: device-wide, limited to local DNS names.** The Windows script installs the CA for the whole PC
  (every program and every site). A CA made by this version may only vouch for local DNS names (name
  constraints, see [https.md](https.md#what-the-ca-may-vouch-for)); Windows, OpenSSL and Electron enforce
  that. IP addresses are not limited by TLS clients (Electron refuses such a limit); the server issues only
  for private ones. A CA made by an older version has no limit at all.
- **Android: the app only, unless the admin opts in.** Android's own certificate check ignores a CA's
  limits, so by default only the AiSignX app trusts the CA (and checks the limits itself). On the Android
  QR page, **Also trust this server in Chrome and other apps on the tablet** adds `"ca_device_wide": true`
  to the QR extras, and the Device Owner app installs the CA for the whole tablet. Off by default.

This is unit-tested only (server, and the apps' own unit tests). No device has used it yet.

**Android by hand:** install the APK, for example with `adb install -r app-release.apk`, or copy
it to the device and allow installs from that source. A signed release build is needed for
normal use; debug builds install next to it as `com.aisignx.player.debug`.

Both apps use the application ID `com.aisignx.player`, the same as v2. Installing v3 replaces
the v2 app. v3 does not reuse v2's settings, so each screen is set up and paired again.

## Set up a screen

1. Start the app. The first start opens setup.
2. Enter the server address, for example `192.168.1.20:5000` or `https://signage.example.lan`.
   `http://` is added when you leave out the scheme. Paths, query strings and user names are
   rejected.
3. Press **Test**. The app calls `/healthz` on the server and shows one of:
   - **Connected to an AiSignX server**
   - **This address is not an AiSignX server**
   - **Can't reach the server**, with the reason
   - a certificate card, when the server uses HTTPS with a certificate the device doesn't
     trust (see [HTTPS](#https-and-certificate-pinning))
4. Plain `http://` to a public (non-private) address shows a warning but is allowed. On a LAN
   address there is no warning.
5. Press **Save and start**. The player opens full screen and shows a pairing code.

No password, token or code is ever typed on the device.

### Back to setup

- **Electron:** press **Ctrl+Alt+S**.
- **Android:** hold OK (D-pad center) or Menu on the remote for 1.5 seconds, or tap the top-left
  corner of a touch screen 7 times within 3 seconds, then confirm.

When an admin set an unlock PIN for the display, these ask for it first (see
[Display options](#display-options)).

Changing the server, or **Forget server**, clears the pairing cookie, the player's local
storage, both caches, the certificate pin and the unlock PIN. The client ID stays, so the screen keeps its
identity on the device.

## Pairing

Pairing is the same as in a browser:

1. The screen shows a six-character code and the address to open, for example
   `http://192.168.1.20:5000/displays/pair`.
2. In the admin, go to **Displays > Pair a display**, enter the code, name the screen and choose
   a default playlist.

The screen starts playing within a few seconds. The admin shows the player version
(`electron-3.1.0` or `android-3.0.4`) and the device name. The credential is an HttpOnly cookie;
the apps write it to disk right after pairing, so a power cut does not lose it.

A screen asks for a new code only when the server rejects its credential (the display was
unpaired or deleted). App-side errors such as a lost network or a changed certificate never
cause a new pairing.

**Server address changes:** on both apps, saving a different server address in setup counts
as changing the server (see **Back to setup**): the pairing cookie, local storage, both caches
and the certificate pin are cleared, and the screen shows a new pairing code. Pair it again in
the admin; the old display entry can then be deleted. To avoid this, give the server a DHCP
reservation or a DNS name, so its address never changes.

## HTTPS and certificate pinning

The apps trust a server certificate in this order:

1. A certificate from a public CA, or from a CA installed on the device. Electron uses its
   built-in CA list plus the Windows certificate store. Android uses the system and user
   certificate stores.
2. Otherwise, a certificate you pinned in setup.

With a self-signed certificate, **Test** shows a card with the certificate's SHA-256
fingerprint, its name and its expiry date. Print the fingerprint on the server and compare:

```bash
openssl x509 -noout -fingerprint -sha256 -in cert.pem
```

Tick **Trust this certificate** only if both match, then save. From then on the app accepts
exactly that certificate, and only for this server. Web pages in playlists always use normal
certificate checks.

If the server's certificate changes (renewed or replaced), the app refuses it and shows
**Server certificate changed. Re-run setup.** A screen that was online before keeps playing its
cached content. Run setup again and compare the new fingerprint. A changed certificate is never
accepted automatically.

Recommendations:

- Use a certificate with a long lifetime, or better, your own CA installed on all screens.
  Then certificates can be renewed without visiting each screen.
- A certificate issued by a private CA cannot be pinned on Electron when the server doesn't
  send the whole chain. Install the CA in the Windows certificate store instead.
- The apps never turn certificate checks off.

## Offline behaviour

| Situation | What happens |
|---|---|
| The server stops while playing | Playback continues from the last playlist. Media comes from the app's cache. Live updates reconnect by themselves. |
| The app starts while the server is down, after it was online before | The saved copy of the player page loads and plays cached media. |
| The app starts and has never reached the server | An offline screen retries every 10 seconds. |
| Media not cached yet, server online | Streamed from the server and downloaded in the background (2 at a time, videos first). |
| Media not cached yet, server offline | Skipped after 2 seconds. |
| Web pages in a playlist | Need the network. |
| Plugins (clock, weather, RSS, …) | The plugin's files are kept with the player page, and each plugin item's last data is kept by the player, so they keep showing with an "Updated" time. The clock and image library work fully offline; YouTube needs the network and shows "Video unavailable". See [plugins.md](plugins.md#how-plugins-work). |
| Emergency messages | Follow the player's normal rules; an emergency stays on screen while offline. |

The media cache keeps each file after a checksum and size check. It uses at most 10 GB on
Electron and 4 GB on Android, and never more than about half the free disk space. Files in the
current playlist are never removed; others are removed least recently used first. The
images of an image library plugin item (`plugin.media` in the manifest) are cached and kept
like image items. Media of a
schedule that hasn't played since the screen went offline is not cached.

## Plugins in the apps

Both apps run plugin items through the same player page as a browser, with no app-specific
code apart from the media cache.

- **Sound.** Both apps allow videos to start with sound, so YouTube items with **Mute** off
  play with sound. A plain browser plays them muted.
- **YouTube** loads from `youtube-nocookie.com` on the screen itself and needs the network.
  In the Windows app the page is served from `http://127.0.0.1:<port>`, which YouTube sees as
  the referring site.
- **Shell info on Android.** The Android app gives the page a read-only `AiSignXShellInfo`
  object (app version, device name, client ID, admin URL, capabilities, uptime and cache
  statistics) for diagnostics. Android makes it visible in every frame, including plugin
  frames and web page items. It holds no token or secret. The Windows app gives frames
  nothing.

## Kiosk mode and autostart

### Electron (Windows)

- The player window is full screen, frameless and always in kiosk mode.
- Reload, DevTools, close, zoom and back-navigation keys are blocked. Admin keys (each asks for
  the unlock PIN first when one is set):

  | Keys | Action |
  |---|---|
  | Ctrl+Alt+S | Open setup |
  | Ctrl+Alt+L | Open the log file |
  | Ctrl+Alt+D | Open DevTools (detached) |
  | Ctrl+Alt+Q | Quit |

- Only one copy runs; a second start focuses the first. The display is kept awake.
- A crashed page reloads after 2 seconds (more than 5 crashes in 10 minutes restarts the app);
  a hung page is reloaded.
- The installed app starts at Windows logon (a checkbox in setup).
- With **Lock player** on, Alt+F4, closing and minimizing the window are blocked, and the
  window stays on top and takes the focus back. Electron cannot block Alt+Tab, the Windows key
  or Ctrl+Alt+Del; the app only brings itself back to the front. For a real lockdown, see
  [kiosk-lockdown.md](kiosk-lockdown.md).
- With **Player controls** on, the arrow, Page, Space, Enter and media keys control playback.
  Otherwise they stay blocked.

Set up the PC for unattended use:

- A dedicated Windows user with automatic logon.
- Power plan: turn off display sleep and computer sleep.
- Turn off notifications, and Windows Update restart prompts (active hours or managed updates).

Data lives in `%APPDATA%\AiSignX Player\v3`: `config.json`, `client_id.txt`, the log
`aisignx-player.log` (at most 2 MB, never contains cookies), `page-cache\` and `media\`.

### Android

- Immersive full screen, the screen stays on, and the back key is ignored. With **Player
  controls** off, remote keys are consumed so videos cannot be skipped or seeked. With it on,
  the D-pad, OK and media keys control playback (see `docs/player-api.md`, Player controls).
- With **Lock player** on, the app runs in lock task mode. Without Device Owner this is plain
  screen pinning (App pinning must be on, and a person can unpin with Back + Overview); as
  Device Owner it is a full lockdown with no Home, Recents or status bar. See
  [kiosk-lockdown.md](kiosk-lockdown.md).
- **Home-app mode (recommended for signage boxes):** tick **Use as Home app** in setup, press
  Home once and choose AiSignX Player as the default ("Always"). The player then starts after
  every boot and whenever Home is pressed.
- Without Home mode the app tries to start at boot. Android 10 and newer block app starts from
  the background, so this often does not work; use Home mode.
- The log is in `Android/data/com.aisignx.player/files/logs/` (1 MB, one rotation, never contains
  cookies).

Device Owner lock task mode is described in [kiosk-lockdown.md](kiosk-lockdown.md). On the
Samsung Galaxy tablet the owner tested, Power + Volume Down opens the power menu even in the
lockdown, and shutting the tablet down from there works. There is no remote shutdown: the
admin can reboot a Device Owner tablet but cannot power it off.

## Managing a screen from the admin

On the display page the **Device agent** card and the display's **Edit** form (**Device agent**
section) control what an app may do. Every switch is off by default, an admin sets them, and
every command is audited. The app reports what it can do; the page disables the rest.

**Each screen sees only its own options.** After its first report the server knows what a
screen runs (Windows app, Android app, Linux app, or a plain browser). The Edit form and the
display page then show only what that client can use:

- **Browser:** no Lock player, unlock PIN, watchdog or Device agent. Install the Windows or
  Android app to get them.
- **Linux app** (best effort): Lock player, PIN, Restart the player and Collect logs. No
  watchdog, reboot, startup or update.
- **Android app:** everything except the privileged agent and automatic sign-in.
- **Windows app:** everything, including the privileged agent and automatic sign-in.
- A screen that has not reported yet shows every option.

A hidden switch keeps its value when the form is saved. If one is still on, the Edit form and
the display page say so, and the Edit form offers **Turn these off**. Bulk edit leaves out a
switch that none of the selected screens can use. On Android, **How the player runs** warns when
auto-start is on but Android would block the start after a reboot (the app needs **Display over
other apps**, or use Home app mode); see [android-kiosk.md](android-kiosk.md). This is
unit-tested only.

| Command | Windows app | Android app |
|---|---|---|
| Restart the player, Collect logs | yes | yes |
| Watchdog (restart a crashed or hung player) | scheduled task, about a minute | escalation inside the app |
| Reboot the device | yes (`shutdown /r /t 30`) | Device Owner only |
| Startup (autostart, run as the shell) | yes; shell mode Windows only | autostart on or off; shell means the app becomes the Home app (switching back to app is refused while Lock player holds Home as Device Owner) |
| Update the app | silent installer | silent as Device Owner, otherwise Android asks a person |

Reboot, startup and update are signed commands that the app checks against the server's
command key (pinned the first time the app sees it): [signed-commands.md](signed-commands.md).
Restart and logs are not signed. The design and its limits:
[device-agent-design.md](device-agent-design.md).

**Windows privileged agent.** For a PC that must reboot, change startup, update the player and
sign in automatically without anyone logged in as administrator, install the optional SYSTEM
agent. It is separate from the player, installed with an elevated script, and once enrolled it
takes over reboot, startup, update and automatic sign-in: the player's own handling stands
down. It needs a code-signing certificate you make or buy. See
[windows-agent.md](windows-agent.md). Not verified on real hardware yet.

**Android Device Owner.** A tablet set up by QR code, or a device where you ran
`dpm set-device-owner`, can be locked down and wiped from the app: [android-kiosk.md](android-kiosk.md),
[kiosk-lockdown.md](kiosk-lockdown.md).

## Display options

An admin or editor sets these per display under **Displays > Edit**. They reach the screen with
the next manifest, within about a second.

- **Orientation** (0, 90, 180 or 270 degrees) is for screens mounted on their side or upside
  down whose device cannot rotate its own output. Android phones and tablets rotate natively;
  Android TV boxes and Electron rotate the page with CSS.
- **Volume** (0-100) applies to the player's own videos. It does not change the OS volume.
- **Player controls** (admins only) are off by default: touches, clicks, keys and the mouse
  wheel are ignored. Android still counts the 7 corner taps for the hidden exit. When on, tap,
  Space or OK pauses and resumes; the arrows seek 10 s in a video or change item; a swipe,
  PageUp/PageDown or the remote's up/down change item. A transparent layer covers the content,
  so a web page in a playlist cannot be clicked or scrolled from the screen either way.
  Paused time does not count in proof of play.
- **Resume after a pause** (admins only, 1-60 minutes, default 5): a paused screen always
  resumes after this time. An emergency message also resumes it.
- **Lock player** (admins only, Windows and Android apps): the app cannot be left without the
  unlock PIN, so the PIN must be set first, and it cannot be removed while the lock is on. A
  plain browser cannot be locked. See [kiosk-lockdown.md](kiosk-lockdown.md).
- **Remote unlock** (admins only): on the display page of a locked display, **Unlock remotely**
  lifts the lock for 5 minutes to 1 hour, so someone at the screen can close the app or use the
  admin shortcuts without the PIN. **Lock again** ends it early. It is sent live only: a screen
  that is not connected at that moment does not get it, and restarting the app locks it again.
- **Unlock PIN** (admins only, 4-8 digits) guards leaving the app:
  - **Electron:** every Ctrl+Alt shortcut (setup, log, DevTools, quit) asks for it.
  - **Android:** the hidden exit (long press or 7 taps) asks for it instead of yes/no.

  After 5 wrong PINs the prompt locks for 60 seconds, then twice as long after each further
  wrong PIN, up to 15 minutes. The lock survives a restart of the app. The app keeps only a
  salted PBKDF2 hash of the PIN, saved so an offline start still asks for it. A 4-8 digit PIN can
  be guessed offline by someone who copies that hash from the device or the manifest, so treat it
  as a lock against passers-by, not as a password.
- **Screenshot:** on the display page, **Screenshot** asks the screen for a picture. The apps
  capture the real screen (Electron `capturePage`, Android `PixelCopy`); a video on a hardware
  overlay may still come out black. A plain browser draws only its own media (no web page
  content). The picture appears on the display page within a few seconds.
- **Identify** shows the display name on the screen for 15 seconds. **Diagnostics** on the
  display page shows the screen size, the app version and capabilities, cache size, free
  storage and the last player errors.

Known limit on Android: the setup screen is the app's launcher activity, so anyone who can send
intents to the device (adb, or another installed app) can open it without the PIN. Someone
standing at the screen cannot.

## Build

### Electron

Needs Node.js 22.15 or newer (24 recommended).

```powershell
cd clients\electron-client
npm ci                 # exact versions from package-lock.json
npm test               # unit tests, plain Node
npm start              # run the app (opens setup on first run)
npm run smoke          # with a server on http://127.0.0.1:5000: checks the player reaches pairing
npm run dist:win       # dist-build\AiSignX Player Setup 3.1.0.exe (signed when AISIGNX_SIGN_THUMBPRINT is set)
npm run agent:win      # optional: dist-build\agent\ install kit for the Windows privileged agent
npm run dist:linux     # AppImage and deb (run on Linux; not tested yet)
```

If Electron did not download during `npm ci`, run `node node_modules\electron\install.js` once.
If electron-builder fails to extract `winCodeSign` with a symlink error, turn on Windows
Developer Mode.

### Android

Needs JDK 17 and the Android SDK (platform 34, build-tools 34). Set `ANDROID_HOME`, or create
`local.properties` with `sdk.dir=...` (it is ignored by git).

```powershell
cd clients\android-client
.\gradlew.bat testDebugUnitTest assembleDebug lintDebug
# app\build\outputs\apk\debug\app-debug.apk
.\gradlew.bat assembleRelease
# app\build\outputs\apk\release\app-release-unsigned.apk, or a signed APK with keystore.properties
```

To sign releases, copy `keystore.properties.example` to `keystore.properties` and fill it in.
**Use the same signing key forever:** Android only installs updates signed with the key of the
installed app. Never commit the keystore or `keystore.properties`.

## For developers

The apps talk to the page through a small hook, described in
[player-api.md](player-api.md#shell-hook). It passes device information, capabilities, stats and
screenshots in, and state and manifest notices out. No token or cookie ever passes through it. Each client folder has a
README with its internal layout and security notes.

## PowerPoint add-in

AiSignX also has a PowerPoint add-in (Windows, desktop PowerPoint 2016 or newer). It exports the
open presentation as an MP4 and uploads it to the server, as a new media item or as a
replacement of an existing item, so screens update within seconds. It uses a personal API token
with the `media:write` scope (see [api.md](api.md)); the token is stored encrypted for the
Windows user. The user guide (install, token, sharing a presentation on a
network drive, troubleshooting) is [powerpoint-addin.md](powerpoint-addin.md); building the installer is in
[clients/powerpoint-addin/README.md](../clients/powerpoint-addin/README.md).
