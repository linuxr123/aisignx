# Updates

There are two different things here: updating the **server** and updating the **apps on the screens**.

## Server: what exists now

- **Update check** (Admin > Updates): once a day the server asks the public GitHub releases page for the latest
  release of `linuxr123/aisignx` (override with `AISIGNX_UPDATE_REPO=owner/name`). If a newer version exists,
  admins see the version, the release notes and a link to the release on that page. **Check now** asks straight
  away. It is one anonymous request; nothing about your installation is sent. Turn it off on the Updates page
  (**Turn the check off**) or with `AISIGNX_UPDATE_CHECK=0`; the variable wins over the page. Only the version,
  the notes and links that point at that repository's releases are kept. The check needs the background jobs
  (`AISIGNX_JOBS` not `0`) for the daily run.
- **How to upgrade today:** get the new version and run the server installer again
  ([installing-the-server.md](installing-the-server.md)), or for Docker `git pull` and
  `docker compose up -d --build` ([docker.md](docker.md)). Both back up the database and keep your data.

## Server: not built yet, one-click install

The **signed one-click server update is not built.** The Updates page has no install button. The planned
button downloads the release, verifies the signature, backs up the database and upgrades. It needs a small
privileged helper (the service account intentionally cannot write to the program folder), so it is being
designed separately and will only work for servers set up with the installer scripts. The program has the code
that verifies a release signature, but nothing calls it to install anything, and no signing key has been
generated yet (`update_key.pub` holds only comments), so the server cannot install anything by itself, by design.

## Screens: pushing an app update (built)

Updating the Windows or Android **app** on a screen from the admin is built:

1. Upload the new installer on **Downloads** ([downloads.md](downloads.md)): the APK for Android or the Windows
   installer. The page reads the version from the file (exactly for an APK, from the file name for the
   Windows installer); type one if it could not.
2. The **Displays** list shows a note when screens run an app older than the newest installer of their kind,
   and a screen's page shows **Update available** with the version it runs. An Android app that reported its
   signing key is compared with the newest installer signed with that key, so a debug and a release build can
   both be listed (see [downloads.md](downloads.md)).
3. An admin opens the screen and presses **Push the update**. This needs the **Update** switch on the screen's
   edit page (Edit > Device agent) and an app that reports it can update itself. On Windows only the
   **privileged agent** ([windows-agent.md](windows-agent.md)) can update the player; the player alone reports that
   it cannot, and the button stays off. On Android the app reports it (see [android-kiosk.md](android-kiosk.md)).
4. The server sends a signed command that names the version, size and SHA-256 of the installer
   ([signed-commands.md](signed-commands.md)). The screen downloads that file from the server only while the
   command is open (15 minutes), checks size and SHA-256, installs it and restarts. On Windows the agent installs
   silently and also requires a valid signature from the pinned code-signing certificate; Android installs silently
   on a Device Owner device and otherwise asks the person at the screen.

Limits:

- Android only accepts an update signed with the same key as the installed app, so keep to one build type per
  device.
- A screen that is switched off or offline picks the command up when it checks in, but the command expires
  after 15 minutes.
- The server upgrade does not change the apps; they are updated only by this push (or by hand).
- This path has been tried only on the owner's own test devices (a Galaxy Tab and a Shield). It has not been
  run on a real Windows screen or on a fleet. Push to one screen first.

## Signed releases (for the publisher)

A server never trusts a file just because it came from GitHub. Releases are signed with an Ed25519 key that only
the publisher holds, encrypted with a passphrase and kept offline. The matching public keys are built into the
server in `server/aisignx/updates/update_key.pub`. This is preparation for the one-click update above.

**`update_key.pub`** holds at most **two** public keys, one base64 line each: the **current** key and, while a key
change is under way, the **next** one. Lines starting with `#` are comments. A signature by either key is
accepted. A file with more than two keys, or with a line that is not a key, is treated as having no key at all,
so nothing is trusted.

### Once: make the key (on your own PC)

Plug in the USB stick that will hold the key (here `E:`), open PowerShell in the repository folder and run:

```
server\.venv\Scripts\python.exe tools\release-sign.py keygen --out E:\aisignx-release.key
```

- It asks for a passphrase twice (at least 12 characters; nothing is shown while you type, and the passphrase is
  never taken from the command line or the environment). The private key is written encrypted with it.
- It never overwrites a file: if `E:\aisignx-release.key` already exists it stops.
- It writes the public key next to it (`E:\aisignx-release.key.pub`), prints it, and adds it as a new line to
  `server/aisignx/updates/update_key.pub` (it stops if that file already holds two keys). Commit that file:
  `git add server/aisignx/updates/update_key.pub` and commit. Only server versions that contain the key can verify
  releases signed with it.
- Copy `E:\aisignx-release.key` to a second place you keep offline (another stick). Without the key **and** the
  passphrase you cannot sign releases any more. Never commit the key or put it on the server.

To add a public key by hand instead (for example `--no-add`, or a key made on another PC): open
`update_key.pub`, add the base64 line from the `.pub` file on a line of its own, and commit.

### For each release

1. Build and sign the setup program, for example `AiSignX-Server-Setup-3.1.0.exe`.
2. Write and sign the manifest:

   ```
   server\.venv\Scripts\python.exe tools\release-sign.py manifest AiSignX-Server-Setup-3.1.0.exe --min-from 3.0.0 --key E:\aisignx-release.key
   ```

   This writes `release.json` with `version`, `file`, `sha256`, `size` and `min_from` (the oldest installed
   version that may update straight to this one), and `release.json.sig`. The version is read from the file name
   unless you pass `--version`.
3. Upload the setup program, `release.json` and `release.json.sig` to the GitHub release.
4. Anyone can check: `server\.venv\Scripts\python.exe tools\release-sign.py verify release.json` (it also checks the setup program's size
   and SHA-256 when the file is in the same folder). `sign FILE --key ...` signs any other file (`FILE.sig`).

### Changing the key

1. Make the next key with `keygen` on a new stick; it becomes the second line of `update_key.pub`.
2. Publish a release, still signed with the current key, that contains both keys. Servers that install it trust both.
3. Later releases are signed with the next key. Once you no longer need servers older than step 2 to update,
   remove the old line from `update_key.pub` in a release.

If the private key is lost or leaked, a server cannot trust an automatic key change: publish a new server version
with a new public key, tell people to install it by hand, and remove the old key from `update_key.pub`.

This has been unit-tested with throwaway keys only; no real release has been signed yet.
