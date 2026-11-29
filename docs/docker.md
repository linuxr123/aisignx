# Docker

The repository root has a `Dockerfile` and a `docker-compose.yml`. The image contains the server,
ffmpeg (video length and thumbnails) and Chromium (web page previews). Everything AiSignX writes
goes to one volume mounted at `/data`.

There are no default credentials. The setup wizard creates the admin account. Until an admin
exists, the wizard only answers to a one-time setup link, so nobody else on the network can take
over a new server. See [First start](#first-start).

## Build and run

With Docker Compose, from the repository root:

```bash
docker compose up -d --build
docker compose ps          # STATUS shows "healthy" after a few seconds
docker compose logs -f aisignx
```

Then open the setup link from the log ([First start](#first-start)). Later the admin is at
`https://<host>:8443/`. Screens use `https://<host>:8443/player/`.

Before the first start, put the address screens use to reach the Docker host in a `.env` file next to
`docker-compose.yml` (see [HTTPS](#https-by-default)):

```
AISIGNX_TLS_NAMES=192.168.1.20
```

Without Compose:

```bash
docker build -t aisignx .
docker run -d --name aisignx --restart unless-stopped -p 8443:8443 -p 5000:5000 \
  -e AISIGNX_TLS_NAMES=192.168.1.20 -v aisignx-data:/data aisignx
```

Publish each port on the **same number** on the host (`8443:8443`, `5000:5000`). The QR codes and set-up
scripts give devices the container's port numbers.

The build installs the Python libraries from the hashed lock `server/requirements.txt` with
`pip install --require-hashes`: pip refuses any file whose hash does not match the lock
([deployment.md](deployment.md#python-libraries)). The image's own pip is used as it is (it is not upgraded).

At every start the container creates its folders and runs the same start as the Windows and Linux
service (`python -m aisignx.service_entry`): it applies database migrations, makes this install's
certificate authority and HTTPS certificate when they are missing, prints the setup link while no admin
exists, and serves HTTPS on port 8443 and restricted plain HTTP on port 5000 (cheroot, one process). The
health check calls `http://127.0.0.1:5000/healthz` every 30 seconds.

## First start

Until an admin account exists, every start prints a setup link in the container log:

```bash
docker compose logs aisignx | grep 'setup/?token='
```

The link looks like `https://192.168.1.20:8443/setup/?token=...` (one line for each name in
`AISIGNX_TLS_NAMES`, and one for `localhost`). Open it in a browser. The browser warns once that it does
not know the certificate: compare the CA fingerprint the log printed with the one on **System > HTTPS**
later, or install the CA first ([HTTPS](#https-by-default)). Anyone else who opens the server gets "Page
not found" until setup is done.

- The link is valid for 24 hours and stops working once the admin account exists.
- Each start of the container makes a new link; the old one stops working. To make a new one
  without a restart: `docker compose exec aisignx flask --app wsgi setup url --host 192.168.1.20`.
- A browser on the Docker host needs the link too: its requests reach the container through
  Docker's network, so the server does not see them as coming from this computer.
- Only the link's SHA-256 is stored, in `/data/instance/setup-token.sha256`. Making the link and
  finishing setup are both in the **Audit log**.

**One container only.** Do not scale the service to more than one replica, and do not run two
containers on the same volume. Live updates to screens, the background jobs (alerts, scheduled
backups, retention), the login limit and maintenance mode all live inside one process.

## Settings

Set environment variables in `docker-compose.yml`, or in a `.env` file next to it (Compose
reads it for the `${...}` values). Never commit that file.

| Variable | In the image | Notes |
|---|---|---|
| `AISIGNX_SECRET_KEY` | empty | Empty: a key is generated once and kept in `/data/instance/secret_key`. |
| `AISIGNX_TLS_NAMES` | empty | The Docker host's LAN address or DNS name (several: separated by spaces). The HTTPS certificate always names them; the container only knows its own address. The setup link uses them too. |
| `AISIGNX_HTTPS_PORT`, `AISIGNX_HTTP_PORT` | `8443`, `5000` | The ports inside the container. Publish them on the same numbers. `AISIGNX_HTTPS_PORT=0` turns the built-in HTTPS off. |
| `AISIGNX_LAN_HTTP` | empty (`restricted`) | `restricted`: port 5000 gives other devices only install links, checked downloads, `/ca.crt` and `/healthz`, and redirects the rest to HTTPS. `full`: everything, as before. An upgraded install keeps `full` by itself ([Upgrade](#upgrade)). |
| `AISIGNX_TLS_DIR` | `/data/tls` | The CA and the certificate. Leave it in `/data`. |
| `AISIGNX_PROXY_HOPS` | `0` | `1` behind the Caddy profile or another proxy. |
| `AISIGNX_TRUSTED_PROXIES` | `172.31.250.10` (Caddy) | The only address whose proxy headers count. The compose file gives Caddy this fixed address on its own network; change both together, or list your own proxy. |
| `AISIGNX_SECURE_COOKIES` | `0` | Cookies are Secure anyway while plain HTTP is restricted. `1` if you use `AISIGNX_LAN_HTTP=full` and reach the admin over `https://` only. |
| `AISIGNX_MAX_UPLOAD_MB` | `2048` | Largest upload. |
| `AISIGNX_SMTP_PASSWORD` | empty | Password for alert e-mail; the other SMTP settings are in the admin. |
| `AISIGNX_INSTANCE_DIR`, `AISIGNX_UPLOAD_DIR`, `AISIGNX_BACKUP_DIR`, `AISIGNX_LOG_DIR` | under `/data` | Leave as they are. `downloads` and `plugin-cache` follow from them and also land in `/data`. |
| `AISIGNX_BROWSER`, `AISIGNX_BROWSER_NO_SANDBOX` | `/usr/bin/chromium`, `1` | See [Web page previews](#web-page-previews). |

The other variables work too, for example `AISIGNX_MAX_STREAMS` for more than 50 screens,
`AISIGNX_LOG_LEVEL`, `AISIGNX_UPDATE_CHECK=0` to switch off the daily release check, or
`AISIGNX_UPDATE_REPO`; the full list is in [deployment.md](deployment.md#settings-and-data-folders).
Add the ones the compose file does not pass through under `environment:`. The container cannot update
itself: upgrading is `git pull` and `docker compose up -d --build`.

## Data and volumes

The `/data` volume holds:

| Folder | Contents |
|---|---|
| `/data/instance` | SQLite database `aisignx.db`, `secret_key` and `command_key` (the key that signs reboot, startup and update commands to screens; screens pin it, so it must survive a rebuild) |
| `/data/uploads` | media files, thumbnails, screen screenshots, logs collected from screens |
| `/data/downloads` | the installers on the **Downloads** page (made on first use; pushed to screens from here) |
| `/data/backups` | backup archives |
| `/data/logs` | `aisignx.log`, rotated at 5 MB x 5 files |
| `/data/plugin-cache` | fetched plugin data (can be lost; fetched again) |
| `/data/tls` | this install's CA (`ca.crt`, `ca.key`) and the HTTPS certificate (`server.crt`, `server.key`). Keep it: screens trust this CA. Not in backup archives. |

All of it must persist, so keep the whole `/data` volume. `command_key` is inside backup archives, but the `downloads`
folder is **not** ([backup.md](backup.md)): deleting the volume loses the installers even if you restore an archive.

Keep the volume on a local disk. SQLite does not work reliably on a network share (NFS, SMB).

**Bind mounts.** The server runs as user `aisignx` with uid 1000, not as root. To use a host
folder instead of a named volume, make it writable for uid 1000 first:

```bash
sudo mkdir -p /srv/aisignx
sudo chown -R 1000:1000 /srv/aisignx
```

and mount it with `- /srv/aisignx:/data`. If the folder is not writable, the container stops at
once with a message naming the folder. On Docker Desktop, a named volume is faster than a bind mount.

## Upgrade

```bash
git pull
docker compose up -d --build
```

The new container applies database migrations at start. Make a backup first (below). Going back
to an older version after a migration is not supported; restore the backup instead.

**Upgrading from a version without built-in HTTPS.** The first start finds a database but no `/data/tls`
folder. It then writes the marker `/data/instance/lan-http-full`, and port 5000 keeps serving everything
(`AISIGNX_LAN_HTTP=full`), so screens paired over `http://<host>:5000` keep working. HTTPS on 8443 runs
beside it. Once the screens use `https://` (or have learned the CA from the server), set
`AISIGNX_LAN_HTTP=restricted` or delete the marker and restart. With a database URL other than SQLite
the check cannot see the database itself. It then counts the install as existing when there is a secret
key file, an uploaded file, or any file in `/data/backups` or `/data/logs`. When none of those is in the
volume, set `AISIGNX_LAN_HTTP=full` yourself. This check is unit-tested only (a stand-in for Python, run
with Git Bash); no real upgrade has been run.

## Backups

Scheduled daily backups run inside the container, as configured in **Admin > Backups**, and are
written to `/data/backups`. That folder is on the same volume as the data, so copy archives
somewhere else as well. See [backup.md](backup.md) for what an archive contains and what it leaves out
(the `downloads` folder). To copy the key out as well: `docker compose cp aisignx:/data/instance/command_key ./`.

Run the backup commands inside the running container:

```bash
docker compose exec aisignx flask --app wsgi backup create
docker compose exec aisignx flask --app wsgi backup list
```

Copy an archive out of, or into, the container:

```bash
docker compose cp aisignx:/data/backups/<name>.zip ./
docker compose cp ./<name>.zip aisignx:/data/backups/
```

**Restore** from **Admin > Backups** in the web admin, then restart the container
(`docker compose restart aisignx`). For a command-line restore, stop the server first and run the
restore in a one-off container on the same volume:

```bash
docker compose stop aisignx
docker compose run --rm --no-deps --entrypoint "" aisignx flask --app wsgi backup restore <name>.zip
docker compose start aisignx
```

A plain copy of the volume while the server runs is not a safe backup: SQLite runs in WAL mode.
Stop the container first, or use the backup commands.

## HTTPS by default

The container serves HTTPS on port 8443 with a certificate from its **own certificate authority** (CA),
made on the first start in `/data/tls` and kept across upgrades. Nothing is shared with other installs.
The start log prints the CA's SHA-256 fingerprint. [https.md](https.md) explains the CA.

- **Screens and PCs trust the CA, not one certificate.** The Android QR code, the install link and the
  Windows and TV set-up scripts carry the CA fingerprint. The device downloads `/ca.crt` over plain HTTP
  on port 5000 and trusts it only when the fingerprint matches.
- **The certificate must name the address devices use.** Set `AISIGNX_TLS_NAMES` to the Docker host's
  LAN IP or DNS name. If you change it later, restart the container: the certificate is issued again
  with the new names (the CA stays the same, so screens keep working).
- **Admin PCs:** open **System > HTTPS** for the one-line command that installs the CA on Windows or
  Linux, or download it from `http://<host>:5000/ca.crt`.
- **Port 5000** is restricted for other devices: install links, checksum-checked downloads, `/ca.crt`
  and `/healthz`. Everything else is redirected to `https://<host>:8443/`.

Only unit tests and a shell test of the start script cover this. It has not been run in a real Docker
container or with real screens yet.

## HTTPS with Caddy (a real domain)

The compose file has an optional Caddy service in the `https` profile. It uses
`docker/Caddyfile.example` and gets a Let's Encrypt certificate by itself.

1. Point a DNS name at the host and open ports 80 and 443 from the internet.
2. In the `.env` file next to `docker-compose.yml`, set:

   ```
   AISIGNX_DOMAIN=signage.example.com
   AISIGNX_PROXY_HOPS=1
   AISIGNX_SECURE_COOKIES=1
   ```

3. Optional: remove the `5000:5000` and `8443:8443` port mappings from the `aisignx` service, so the
   app is only reachable through Caddy. (Only Caddy's address may set a visitor's IP and `https`, so a
   direct client cannot fake its IP either way.)
4. Run `docker compose --profile https up -d`.

Caddy talks plain HTTP to port 5000 inside the Docker network. Port 5000 is restricted for everyone
else, but a request from Caddy's address (`AISIGNX_TRUSTED_PROXIES`, with `AISIGNX_PROXY_HOPS=1`) that
says it came in over HTTPS (`X-Forwarded-Proto: https`, which Caddy sends) reaches the whole app and
is not redirected. Its cookies stay Secure. Devices set up through the domain get no CA fingerprint:
the domain's certificate is one they already trust.

For a LAN without public DNS, edit the Caddyfile to use the `tls internal` block it contains,
and install Caddy's root certificate on the screens. After the first start it is in the
`caddy-data` volume:

```bash
docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt ./aisignx-root.crt
```

[https.md](https.md) explains the proxy settings and how screens, browsers and the PowerPoint
add-in trust a private certificate.

## Web page previews

The image runs Chromium for web page thumbnails. Chromium's own sandbox cannot start in a
container without extra privileges, so the image sets `AISIGNX_BROWSER_NO_SANDBOX=1` and Chromium
runs with `--no-sandbox`. This means a web page being previewed is less isolated than on a
desktop: only add web pages from sites you trust. Without Chromium, AiSignX shows a title card
instead of a preview.

## Troubleshooting

- `docker compose logs aisignx` shows the start-up and request log; `/data/logs/aisignx.log`
  keeps the application log across restarts.
- **unhealthy:** the server did not answer `/healthz`. Check the log for a migration error or a
  permission problem on `/data`.
- **Screens show the wrong IP or the login limit blocks everyone:** behind a proxy, set
  `AISIGNX_PROXY_HOPS` to the number of proxies. Without a proxy, keep it at `0`.
- **A device says the certificate is for another name:** `AISIGNX_TLS_NAMES` does not hold the address it
  uses. Add it and restart the container.
- **Every page on port 5000 redirects to 8443:** that is restricted plain HTTP. Use `https://<host>:8443/`.
  For screens paired over plain HTTP, see [Upgrade](#upgrade).
