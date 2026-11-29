# Windows server bundle

A self-contained build of the AiSignX server for Windows: its own Python 3.14, the libraries and WinSW. It needs
no Python on the target PC. It is the base for the Windows server installer, and it also runs as a portable zip.
**ffmpeg is not in the bundle**: the setup program downloads it at install time (see below). Only built and tested
on the build PC so far: no other Windows PC has run it yet. The setup program that installs it is described in
[server-setup.md](server-setup.md) (built and signed, never installed yet).

## Build it

```powershell
powershell -ExecutionPolicy Bypass -File tools\windows-build\Get-Sources.ps1        # optional: Build runs it too
powershell -ExecutionPolicy Bypass -File tools\windows-build\Build-ServerBundle.ps1
powershell -ExecutionPolicy Bypass -File tools\windows-build\Test-Bundle.ps1
```

Output (ignored by git): `dist-server\AiSignX-Server-<version>\` and
`dist-server\AiSignX-Server-<version>-portable.zip` (with a `.sha256` beside it). The downloads are cached in
`tools\windows-build\cache\` (also ignored).

The build needs `server\.venv` (its pip installs the libraries), git, and internet access for the first download.

**Built from git.** `app\` is `git archive HEAD server`: only committed files go in, never a stray file from the
working tree. The build stops when `git status --porcelain -- server packaging tools/windows-build` is not empty.
`-AllowDirty` builds anyway (still from HEAD, but with the working copies of the build scripts and pins);
`components.json` then says `"dirty": true` and `"dev_build": true`. Never ship a dev build. `components.json`
always records `git_commit`, and THIRD-PARTY-NOTICES.txt names it too.

## Where the parts come from

`packaging\windows\sources.json` pins every third-party file by URL, size and SHA-256, and says how each hash was
cross-checked. `Get-Sources.ps1` refuses any mismatch and checks the Python Software Foundation's Authenticode
signature on `python.exe`, `pythonw.exe`, `python3.dll` and `python314.dll`.

| Part | Source | Licence | In the bundle |
|---|---|---|---|
| Python 3.14.10 embeddable (amd64) | python.org | PSF-2.0 (with the others in its LICENSE.txt) | yes |
| WinSW 2.12.0 x64 | github.com/winsw/winsw | MIT | yes |
| Python libraries | PyPI wheels, `server\requirements.txt` (hashed) | see THIRD-PARTY-NOTICES.txt | yes |
| ffmpeg 9.1, gyan.dev "release essentials" | gyan.dev (github.com/GyanD/codexffmpeg) | GPL-3.0-or-later | **no**: fetched at install time |

### ffmpeg: fetched at install time, not bundled

AiSignX does not redistribute the GPL ffmpeg binaries. The setup program ([server-setup.md](server-setup.md)) downloads the pinned gyan.dev zip from
its official URL at install time, refuses it unless the size and SHA-256 match, and unpacks `ffmpeg.exe`, `ffprobe.exe`, the build's `LICENSE` and `README.txt` into `<bundle>\tools\ffmpeg`.
The user so gets ffmpeg from its publisher, under its own licence. The pin lives in `sources.json`
(`"distribution": "fetched at install time, not bundled"`), and the build copies it into **`ffmpeg-source.json`**
at the top of the bundle for the setup program to read: `url`, `file`, `size`, `sha256`, `extract` (zip members
below the zip's single top folder, and the name each gets) and `install_dir`.

The launchers point `AISIGNX_FFMPEG` / `AISIGNX_FFPROBE` at `tools\ffmpeg\` when it exists. Without it (the
portable zip) the server looks for ffmpeg on PATH, as any install does; without ffmpeg, videos get no duration,
thumbnail or TV-friendly copy, and System shows a warning.

To move to a new version, change `url` and `version` in sources.json, download once, compare the hash with the
publisher's (python.org release page, gyan.dev `.sha256` file, winget manifest for WinSW), then set `sha256` and
`size`.

## Layout

```
AiSignX-Server-<version>\
  python\                 embeddable Python; python314._pth; site-packages\ (the libraries)
  app\                    the server (aisignx, wsgi.py, migrations), from git, with .pyc files
  winsw\                  WinSW-x64.exe, LICENSE.txt
  AiSignX-Server.cmd      run the server (portable use)
  AiSignX-Flask.cmd       admin commands (flask --app <bundle>\app\wsgi.py ...)
  components.json         git commit, dev-build flag, versions and SHA-256 of every part and library wheel
  ffmpeg-source.json      the ffmpeg pin, for the setup program
  THIRD-PARTY-NOTICES.txt the licences
  SHA256SUMS              SHA-256 of every other file
added by the setup program (not in SHA256SUMS; the build refuses to run if they exist):
  tools\ffmpeg\           ffmpeg.exe, ffprobe.exe, LICENSE, README.txt, downloaded from gyan.dev
  aisignx-env-file.txt    one line: the full path of the installed settings file
```

**python314._pth** fixes the search path: `python314.zip`, `.`, `..\app`, `site-packages`. There is no
`import site`: the libraries are listed directly, so `site.py` is not needed, and without it no user
site-packages, `sitecustomize` or `.pth` file can add to the path. PYTHONPATH and the registry are ignored too.
The build stops if a library ships a `.pth` file. The launchers also pass `-I` (isolated mode).

**Bytecode** is compiled by the bundled Python with `--invalidation-mode unchecked-hash`: Python uses the `.pyc`
files as they are and never rewrites them, so the program folder can be read-only. A changed `.py` file in the
bundle is therefore **not** picked up; rebuild instead.

## Launchers

Nothing in `AiSignX-Server.cmd` and `AiSignX-Flask.cmd` depends on the folder they are started from:

- `python.exe -I`: the current folder is never on `sys.path`, so an `aisignx` folder or `wsgi.py` there is ignored.
- `AiSignX-Flask.cmd` passes the absolute `--app "%~dp0app\wsgi.py"`. A bare `--app wsgi` would make Flask put
  the **current** folder first on `sys.path` and import a `wsgi.py` planted there.
- `FLASK_SKIP_DOTENV=1`: Flask's CLI would otherwise read `.env` and `.flaskenv` from the current folder and its
  parents. The server itself reads only `AISIGNX_ENV_FILE` (or `app\.env`).
- Settings: `AISIGNX_ENV_FILE` when it is set; else the path in `aisignx-env-file.txt` beside the launchers (the
  setup program writes it; that settings file names the data folders such as `AISIGNX_INSTANCE_DIR`); else
  portable mode: `AISIGNX_INSTANCE_DIR` defaults to `data\instance` beside the launchers and `data\aisignx.env`
  is read when it exists. The launchers never put data in `app\`.

Without `AISIGNX_INSTANCE_DIR` the server would keep its data in `app\instance` (and uploads, logs and backups in
`app\`), inside the program folder. The setup program's settings file must always set it.

## Test it

`Test-Bundle.ps1` fails (exit code 1) on the first problem. It checks SHA256SUMS and that `components.json` names
a commit; checks that neither the bundle nor the portable zip holds ffmpeg and that `ffmpeg-source.json` matches
sources.json; imports sqlite3, ssl, PIL, cryptography and cheroot with `python.exe -I` (each must load from the
bundle); runs the **full** server test suite with the bundled `python.exe -I -B`; tests the launchers against a
decoy folder; runs `AiSignX-Flask.cmd check`; starts `python -m aisignx.service_entry` on two free loopback ports
against a temp data folder, waits for `/healthz` over HTTPS (verified against the CA the server made) and plain
HTTP, stops it, and runs `check --all` on the migrated database; and checks SHA256SUMS again, so the run cannot
have written into the bundle.

**ffmpeg for the tests** comes from outside the bundle: `Get-Sources.ps1 -Ffmpeg` fetches the pinned zip into the
cache, and the members `ffmpeg-source.json` names are unpacked into `dist-server\<bundle>-test\ffmpeg`, the way
the setup program will do it. That folder goes first on PATH and into `AISIGNX_FFMPEG` / `AISIGNX_FFPROBE` for
the suite and the service; the test runner checks that `ffmpeg` on PATH really is that copy.

**Skips:** the suite runs with `-rs`. The run fails if any ffmpeg test is skipped (the five media test files, or a
skip reason that names ffmpeg), and if the set of skipped tests differs from `$AllowedSkips` in `Test-Bundle.ps1`,
which explains each allowed skip. The list fits the build PC: a PC with another set of tools (bash, Node.js, a
browser) skips other tests, and the list must be reviewed there.

**Launcher decoy:** a temp folder holds a `wsgi.py`, an `aisignx` package (`__init__.py`, `service_entry.py`), a
`.env` and a `.flaskenv`, each of which leaves a marker when used. From that folder, `AiSignX-Flask.cmd check`
and `AiSignX-Server.cmd --help` must succeed and leave no marker. A control run of the old command
(`python -I -m flask --app wsgi check`) from the same folder must leave the markers, which proves the decoy works.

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

## Portable use

Unzip the portable zip anywhere and run, for example:

```
AiSignX-Server.cmd --https-port 8443
```

The data (database, uploads, certificates, logs) goes to `data\` beside the launchers unless `AISIGNX_ENV_FILE` or
`AISIGNX_INSTANCE_DIR` is set. Settings come from `data\aisignx.env` when it exists. The portable zip has no
ffmpeg: install it yourself (for example the gyan.dev build named in `ffmpeg-source.json`) and put it on PATH,
or set `AISIGNX_FFMPEG` / `AISIGNX_FFPROBE`. The first start prints the one-time setup link.
