# Windows server bundle

A self-contained build of the AiSignX server for Windows: its own Python 3.14, the libraries, ffmpeg and WinSW.
It needs no Python on the target PC. It is the base for the Windows server installer, and it also runs as a
portable zip. Only built and tested on the build PC so far: no other Windows PC has run it yet.

## Build it

```powershell
powershell -ExecutionPolicy Bypass -File tools\windows-build\Get-Sources.ps1        # optional: Build runs it too
powershell -ExecutionPolicy Bypass -File tools\windows-build\Build-ServerBundle.ps1
powershell -ExecutionPolicy Bypass -File tools\windows-build\Test-Bundle.ps1
```

Output (ignored by git): `dist-server\AiSignX-Server-<version>\` and
`dist-server\AiSignX-Server-<version>-portable.zip` (with a `.sha256` beside it). The downloads are cached in
`tools\windows-build\cache\` (also ignored).

The build needs `server\.venv` (its pip installs the libraries) and internet access for the first download.

## Where the parts come from

`packaging\windows\sources.json` pins every third-party file by URL, size and SHA-256, and says how each hash was
cross-checked. `Get-Sources.ps1` refuses any mismatch and checks the Python Software Foundation's Authenticode
signature on `python.exe`, `pythonw.exe`, `python3.dll` and `python314.dll`.

| Part | Source | Licence |
|---|---|---|
| Python 3.14.10 embeddable (amd64) | python.org | PSF-2.0 (with the others in its LICENSE.txt) |
| WinSW 2.12.0 x64 | github.com/winsw/winsw | MIT |
| ffmpeg 9.1, gyan.dev "release essentials" | github.com/GyanD/codexffmpeg | GPL-3.0-or-later |
| Python libraries | PyPI wheels, `server\requirements.txt` (hashed) | see THIRD-PARTY-NOTICES.txt |

The ffmpeg source tarball (`ffmpeg-9.1.tar.xz`) is downloaded into the cache too. Whoever gives the bundle to
others must be able to hand out that source (GPL); THIRD-PARTY-NOTICES.txt names its URL and hash.

To move to a new version, change `url` and `version` in sources.json, download once, compare the hash with the
publisher's (python.org release page, gyan.dev `.sha256` file, winget manifest for WinSW), then set `sha256` and
`size`.

## Layout

```
AiSignX-Server-<version>\
  python\                 embeddable Python; python314._pth; site-packages\ (the libraries)
  app\                    the server (aisignx, wsgi.py, migrations), with .pyc files
  ffmpeg\                 ffmpeg.exe, ffprobe.exe, LICENSE, README.txt (the build's library list)
  winsw\                  WinSW-x64.exe, LICENSE.txt
  AiSignX-Server.cmd      run the server (portable use)
  AiSignX-Flask.cmd       admin commands (flask --app wsgi ...)
  components.json         versions and SHA-256 of every part and every library wheel
  THIRD-PARTY-NOTICES.txt the licences
  SHA256SUMS              SHA-256 of every other file
```

**python314._pth** fixes the search path: `python314.zip`, `.`, `..\app`, `site-packages`. There is no
`import site`: the libraries are listed directly, so `site.py` is not needed, and without it no user
site-packages, `sitecustomize` or `.pth` file can add to the path. PYTHONPATH and the registry are ignored too.
The build stops if a library ships a `.pth` file. The launchers also pass `-I` (isolated mode).

**Bytecode** is compiled by the bundled Python with `--invalidation-mode unchecked-hash`: Python uses the `.pyc`
files as they are and never rewrites them, so the program folder can be read-only. A changed `.py` file in the
bundle is therefore **not** picked up; rebuild instead.

`app\` is copied with the same excludes as `scripts\install-server.ps1` (no tests, venvs, instance, uploads,
backups, downloads, logs, plugin cache, `.env`, databases).

## Test it

`Test-Bundle.ps1` fails (exit code 1) on the first problem. It checks SHA256SUMS; imports sqlite3, ssl, PIL,
cryptography and cheroot with `python.exe -I` (each must load from the bundle); runs ffmpeg and ffprobe; runs the
**full** server test suite with the bundled `python.exe -I -B`; runs `flask --app wsgi check`; starts
`python -m aisignx.service_entry` on two free loopback ports against a temp data folder, waits for `/healthz` over
HTTPS (verified against the CA the server made) and plain HTTP, stops it, and runs `check --all` on the migrated
database; and checks SHA256SUMS again, so the run cannot have written into the bundle.

The test tools (`server\requirements-dev.txt`) are installed into `dist-server\<bundle>-test\dev-site`, next to
the bundle, never into it. Because `python314._pth` turns off `site.py`, neither PYTHONPATH nor a
`sitecustomize.py` would reach the bundled Python. The test folder therefore has a test-only launcher,
`run_tests.py`, that appends `dev-site` to `sys.path` (after the bundle's folders, so the bundle's libraries win),
imports `aisignx` from the bundle's `app\` before pytest starts, runs the suite from `server\tests` in the repo,
and afterwards fails if any `aisignx` module or main library was loaded from outside the bundle. A few tests
make an app with the default instance folder, which here is the bundle's `app\instance` (in the repo it is
`server\instance`). Setting `AISIGNX_INSTANCE_DIR` would break the tests of that default, so the script lets that
folder appear during the suite, removes it afterwards, and then checks SHA256SUMS (the folder must not exist
before the suite).

Without `AISIGNX_INSTANCE_DIR` the server keeps its data in `app\instance` (and uploads, logs and backups in
`app\`), inside the program folder. The launchers and the installer must always set it.

## Portable use

Unzip the portable zip anywhere and run, for example:

```
AiSignX-Server.cmd --https-port 8443
```

The data (database, uploads, certificates, logs) goes to `data\` beside the launchers unless
`AISIGNX_INSTANCE_DIR` is set. Settings come from `data\aisignx.env` when it exists. ffmpeg and ffprobe are the
bundled ones unless `AISIGNX_FFMPEG` / `AISIGNX_FFPROBE` are set. The first start prints the one-time setup link.
