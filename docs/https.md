# HTTPS and reverse proxies

Use HTTPS when the network is not fully trusted: guest Wi-Fi, shared offices, or anything
reachable from the internet. AiSignX can serve HTTPS itself ([built-in HTTPS](#built-in-https)), with
a certificate from its own certificate authority: that is the default for new installs once they set
an HTTPS port. Or you put a reverse proxy such as nginx in front of it.

## Built-in HTTPS

`flask --app wsgi serve --https-port 8443` (or `AISIGNX_HTTPS_PORT=8443` in the settings file) serves
HTTPS from the AiSignX process itself, with Python's own TLS, next to plain HTTP on `--http-port`
(default 5000; `--http-port 0` turns plain HTTP off). No nginx needed.

- **Certificate:** the server makes **its own certificate authority** (CA) on the first start with an
  HTTPS port, and its HTTPS certificate from that CA ([below](#the-servers-own-certificate-authority)).
  Both `serve` and `python -m aisignx.service_entry` do this. The files are in the TLS folder
  (`AISIGNX_TLS_DIR`, default `tls` beside `instance`).
- **Changing the certificate** on System > HTTPS needs no restart: the new pair is used for new
  connections at once (and the server checks the files every 30 seconds in any case). A pair that
  does not load is ignored and the old certificate stays in use.
- TLS 1.2 and newer only. HTTP/1.1 only (no HTTP/2).
- Do **not** set `AISIGNX_PROXY_HOPS` for built-in HTTPS: there is no proxy. Cookies are Secure by
  themselves while plain HTTP is restricted ([below](#what-plain-http-still-serves)).
- Screens: give them the `https://` address and port. Until the apps learn the CA (a later version),
  they pin the certificate, or the device trusts the CA ([below](#players-the-add-in-and-a-private-ca)).

### What plain HTTP still serves

With an HTTPS port, the plain HTTP port is **restricted** for other devices. It serves only what a
device needs before it trusts the server:

| Path | Why |
|---|---|
| `/get/<code>` | the install link page for phones and TV boxes |
| `/provision/apk/<token>` | the app for Android QR provisioning (Android checks it against the checksum in the QR code) |
| `/provision/file/<token>` | the files for the set-up scripts (checked against the checksum in the script) |
| `/ca.crt` | this server's public CA certificate |
| `/healthz` | the health check |
| `/static/...` | the stylesheet the install page uses (public files) |

Only GET and HEAD are served. Everything else answers **307** to the same path on the HTTPS port of
the same host name (`http://192.168.1.19:5000/login` goes to `https://192.168.1.19:8443/login`).
Everything still works for **the server PC itself** (127.0.0.1, ::1), so the setup wizard at
`http://localhost:5000/setup` keeps working. The check uses the real TCP address, never an
`X-Forwarded-For` header.

- `AISIGNX_LAN_HTTP=full` keeps plain HTTP open for everything, as before. Use it while screens
  that were paired over `http://` move to HTTPS. Upgraded installs keep it (the installer design).
- Without an HTTPS port (plain HTTP only, or HTTPS through nginx), nothing changes.
- A screen paired over `http://` stops working once you add an HTTPS port, unless you also set
  `AISIGNX_LAN_HTTP=full`: the player API is redirected, and a player app does not follow a
  redirect to a certificate it does not trust.
- **Cookies:** while plain HTTP is restricted, the sign-in, "Keep me signed in" and screen cookies
  are marked Secure. Answers from the plain HTTP port (in practice only the server PC itself) do not
  mark the sign-in and screen cookies Secure, because a browser might not keep them over `http://`.
  With `AISIGNX_LAN_HTTP=full`, `AISIGNX_SECURE_COOKIES` decides, as before.

This is unit tested only (`server/tests/test_listeners.py`); no real screen has used it yet.

### The server's own certificate authority

Every install makes its **own** CA; nothing is shared between installs or comes from the publisher.

| File in the TLS folder | What it is |
|---|---|
| `ca.crt` | the CA certificate, "AiSignX <host name> CA", ECDSA P-256, valid for 10 years. Public: `/ca.crt` |
| `ca.key` | the CA's private key. No passphrase (the server starts by itself). Never leaves the server |
| `server.crt` | the HTTPS certificate, then `ca.crt` (the whole chain). ECDSA P-256, about a year (397 days) |
| `server.key` | its private key |

- **Names:** the computer's host name, host name`.local`, every non-loopback IPv4 address, `localhost`
  and `127.0.0.1`. Extra names (a DNS name) can be added with **Use this server's CA** on System >
  HTTPS or `flask --app wsgi https use-ca --name signs.example.lan`; renewals keep them.
- **Renewal:** the background jobs check once an hour. The certificate is issued again when fewer
  than 30 days are left, or when the computer has a name or address that is not in it yet (a new IP
  address, a new host name). The names it already had are kept (up to 20), so a network adapter that
  comes and goes does not cause a new certificate every time. The new certificate is used at once,
  with no restart.
- **Private keys:** `ca.key` and `server.key` are readable by their owner only: mode 0600 on Linux; on
  Windows an access list with only the server's account, SYSTEM and Administrators (inheritance off).
- **Not in backups.** Keep a copy of the TLS folder: a new CA means every device must trust the new
  one. When `ca.crt` or `ca.key` is there but does not load, the server stops with a message instead
  of making a new CA.
- **System > HTTPS** shows the CA's name, its SHA-256 fingerprint (in full, with colons, and a short
  form of the first 16 hex digits), a **Download certificate** button, and one-line commands that
  download `/ca.crt`, check the fingerprint and only then trust it:
  - Windows, PowerShell as administrator: imports it into `Cert:\LocalMachine\Root` with
    `Import-Certificate`.
  - Linux (Debian, Ubuntu, Raspberry Pi OS): `/usr/local/share/ca-certificates/` and
    `update-ca-certificates`. Fedora and similar use `/etc/pki/ca-trust/source/anchors/` and
    `update-ca-trust`.
  The commands use the plain HTTP address, because a PC that does not trust the CA yet cannot open
  the HTTPS one; the fingerprint check is what makes that safe.
- `flask --app wsgi https status` prints the CA and its fingerprint too.
- The CA publishes no revocation list. Browsers and the apps do not mind, but Windows' own `curl.exe`
  refuses the certificate unless you add `--ssl-no-revoke` (Git Bash's curl too: it uses Windows TLS).

**A certificate you already have wins.** When `server.crt` was not issued by this CA (one you bought,
one from a company CA, or the self-signed one that earlier builds and `https self-signed` make), the
CA is still made, but that certificate stays in use and is never renewed or replaced by the server.
System > HTTPS then says "No" under **In use**.

**Screens that pinned a certificate.** Today the Android and Windows apps pin the server's
certificate itself (its SHA-256), not the CA. So:

- On an install that already had a certificate, nothing changes: it stays in use, and pinned
  screens keep working.
- The switch to the CA comes in two steps. First the apps learn the CA (planned: Android 3.0.13 and
  the Windows app; the server offers the CA over the connection the app already trusts). Then the
  admin presses **Use this server's CA** (or runs `flask --app wsgi https use-ca`). Do not press it
  before every screen trusts the CA: a screen that only pinned the old certificate stops connecting
  until it is paired again or trusts the CA.
- On a new install, the apps pin the CA-issued certificate. Until the apps learn the CA, that pin
  breaks when the certificate is renewed (in about 11 months, or when the server gets a new address
  or name); the screen then asks to accept the new certificate. A fixed IP address or a DHCP
  reservation avoids the address case.

All of this is unit tested (`server/tests/test_ca.py`, including a live HTTPS listener that picks up a
renewed certificate), on the development PC only. No real screen or other PC has trusted the CA yet.

How it holds up: a soak test (`server/tests/test_tls_soak.py`, run with `AISIGNX_SOAK=1`) keeps 60
live-update streams, stalled and half-finished TLS handshakes, slow readers, repeated 200 MB downloads
with Range requests and a certificate change every minute going against one server for 20 minutes or
more, and checks that new connections are never held up and no threads leak. That was run on the
development PC (Windows 11, loopback) only, **not yet with real screens or on other hardware**. A client
that starts a TLS handshake and then goes quiet holds one worker thread for up to 10 seconds; a client
that connects and sends nothing holds none. If built-in HTTPS gives trouble, go back to plain HTTP with
`--server waitress` (exactly the old server) and use nginx below.

## Quick set-up with nginx (recommended)

The server comes with everything to put **nginx** in front of it with HTTPS. nginx is free and runs on Windows and Linux.

1. Install the AiSignX server first (`scripts\install-server.ps1`, `scripts/install-server.sh`).
2. Run the nginx script. It needs administrator rights (Windows asks; on Linux use `sudo`):

   | You have | Windows (PowerShell) | Linux |
   |---|---|---|
   | Nothing yet (a home or office LAN) | `scripts\setup-nginx.ps1 -Hostname signs.lan,192.168.1.19` | `sudo scripts/setup-nginx.sh --host signs.lan --host 192.168.1.19` |
   | A certificate you bought | `scripts\setup-nginx.ps1 -Cert C:\certs\fullchain.pem -Key C:\certs\key.pem` | `sudo scripts/setup-nginx.sh --cert fullchain.pem --key key.pem` |
   | A public name, for a free Let's Encrypt certificate | (use the Linux box, or a certificate client of your choice and `-Cert`/`-Key`) | `sudo scripts/setup-nginx.sh --letsencrypt signs.example.com --email you@example.com` |

   Without a certificate it makes a **self-signed** one for the names you give (3 years, ECDSA P-256).
3. Open `https://<name>/`. Done: the script turned on `AISIGNX_PROXY_HOPS=1` and `AISIGNX_SECURE_COOKIES=1`, restarted AiSignX, started nginx with the
   machine, opened ports 80 and 443 and closed the plain AiSignX port to other computers.

**Admin > System > HTTPS** shows the certificate (names, expiry, SHA-256), makes a new self-signed one, checks and stores
one you bought (PEM certificate chain and key; a key with a passphrase is accepted and stored without it for nginx), and
downloads the `nginx.conf` if you run nginx your own way. When the certificate changes there, **nginx reloads it by itself**
(Windows: within 5 minutes, a scheduled task; Linux: a systemd path unit).
The files are in `ProgramData\AiSignX\tls` (Windows) or `/var/lib/aisignx/tls`: `server.crt` (certificate and chain) and
`server.key`. **They are not part of backups**: keep your own copy of a certificate you bought. A `.pfx` file must be converted
once: `openssl pkcs12 -in my.pfx -out all.pem -nodes`, then split the certificate(s) and the key into two files.

**Updating nginx**

- Windows: update **by hand** now and then. `scripts\setup-nginx.ps1 -Update` looks at nginx.org, and when the **stable**
  version is newer it installs it, keeps your certificate and settings, checks the configuration with the new nginx, and
  **goes back to the old nginx by itself** if the new one does not start (the old one stays in
  `ProgramData\AiSignX\nginx\app.old`). The download is protected by HTTPS to nginx.org only: nginx.org publishes PGP
  signatures but no checksums, and Windows cannot check PGP by itself. The SHA-256 of what was installed is kept in
  `nginx\installed.json`. Watch [nginx.org](https://nginx.org/) for security news, or run `-Update` once a month.
- **`-AutoUpdate` is gone.** It registered a weekly task that ran a copy of the script as SYSTEM from a folder the server's
  account could change, so a bug in the server could have led to full control of the PC. The switch is still accepted
  but only prints a note. **If you used it, run `scripts\setup-nginx.ps1` again** (no options, or `-Update`): it removes
  the weekly task "AiSignX nginx update", fixes the folder permissions, and, because the old nginx files may have been
  changed, deletes `ProgramData\AiSignX\nginx` and downloads nginx again. The certificate and your settings stay. HTTPS is
  down for the minute this takes.

**Permissions (Windows).** nginx and its reload task run as `LOCAL SERVICE`, the same account as the server. That account may
read and run `ProgramData\AiSignX\nginx` but change nothing in it except nginx's `logs` and `temp` folders and `state` (the
reload marker). It may change the files in `tls` (the HTTPS page writes them) but not the folder itself, and it may only read
`aisignx.env`. Nothing runs as SYSTEM. Each run of `setup-nginx.ps1` checks this again before it runs anything from the nginx
folder as administrator. These checks are tested on scratch folders only, not yet on a real install.
- Linux: nginx comes from your distribution, so security updates arrive with the system's own updates;
  `sudo scripts/setup-nginx.sh --update` upgrades the package now and checks the configuration.

**Self-signed certificates.** Browsers warn until the certificate is trusted: install `server.crt` (download it on the HTTPS page) as a
trusted certificate on your PCs and phones. The Android and Windows player apps can **pin** a self-signed certificate instead
(see [clients.md](clients.md#https-and-certificate-pinning)); compare the SHA-256 shown on the page with what the app shows. Do
not turn on HSTS with a self-signed certificate (AiSignX refuses to write it): browsers would no longer let you click through.
The one-script Windows set-up (**Downloads > Set up a Windows PC**) downloads over the address you give it: with a self-signed
certificate that PC must trust it first, or use the plain `http://` address on a trusted LAN for that one step.

**What has and has not been tested.** The certificate code, the configuration text, the checks and the admin page are unit tested.
The two scripts are tested for syntax and their dry-run output, and the nginx.org download page parsing was checked against the live page.
The generated configuration was run with the real **nginx 1.30.7 for Windows**: `nginx -t` accepts it, and with a self-signed certificate nginx
answered `https://` pages from a running AiSignX, redirected port 80 to https, and passed the live-update path through (401 without a login, as it should).
The scripts themselves have **not** been run on a real PC or server (`docs/testing-checklist.md`, section N). Linux is best effort.

## Why HTTPS matters

On plain HTTP anyone on the network path can read what is sent. With the device features that
now exist, that is more than a sign-in:

- **Tokens and sign-ins.** Admin sessions, API tokens (`Authorization: Bearer`) and each screen's
  display token cross the network in the clear. A display token can fetch that screen's content and
  pending commands; an API token can upload media or raise emergencies.
- **Signed commands.** Reboot, startup changes and app updates are signed by the server's command
  key ([signed-commands.md](signed-commands.md)). A screen pins that key the first time it sees it
  (trust on first use). Over plain HTTP, someone who sits between the screen and the server at that
  moment can hand it their own key and later send it commands it will obey. Over HTTPS with a
  certificate the screen trusts, that window is closed. Screens set up with the Android QR code get
  the key inside the code, and the privileged Windows agent compares the key's fingerprint with the
  one the admin typed, so those two paths do not depend on the first contact. Compare the
  fingerprint on **Admin > System** with the one a screen shows if you want to check by hand.
- **Automatic Windows sign-in.** The form on the display page sends a Windows password to the server
  once, encrypted for the screen's agent. The server refuses it over plain `http://`, except when you
  browse from the server machine itself.
- **Installers.** An app update pushed to a screen is checked against the size and SHA-256 inside the
  signed command (and, by the privileged Windows agent, against the installer's Authenticode signature),
  but the download itself should not travel in the clear either.

For a small network you fully control, HTTP is workable. Anything shared, wireless for guests, or reachable from the internet
should use HTTPS. None of this has been tested on a hostile network.

This page covers the quick nginx set-up above, and by hand: Caddy, nginx, IIS and Cloudflare. For Docker, the compose file has a ready-made
Caddy profile (see [docker.md](docker.md#https-with-caddy)).

## The three steps for every proxy

1. Make AiSignX listen on the local machine only, so nobody can bypass the proxy:
   `flask --app wsgi serve --host 127.0.0.1`. In Docker, remove the `5000:5000` port mapping.
   The Linux installer takes `--host 127.0.0.1`. The Windows installer always starts the server on all
   interfaces (`run-server.ps1` in its program folder, rewritten on every upgrade), so there, remove or
   narrow the Windows Firewall rule **AiSignX server** instead, so only the proxy can reach port 5000 (run upgrades with `-NoFirewall`, or the rule comes back).
2. Point the proxy at `http://127.0.0.1:5000` (in Docker Compose: `http://aisignx:5000`).
3. In `server/.env` (or the compose environment), set:
   - `AISIGNX_PROXY_HOPS=1`. AiSignX then reads the real client IP and `https` from the
     proxy's `X-Forwarded-For`, `X-Forwarded-Proto` and `X-Forwarded-Host` headers. Use `2`
     with two proxies in a row (for example Cloudflare in front of nginx). Leave it at `0`
     without a proxy: otherwise anyone could fake those headers, and with them the IP address
     that the login limit and the audit log record.
     AiSignX reads these headers only when the proxy connects from this computer (nginx or IIS on
     the server). A proxy on another machine must be listed in `AISIGNX_TRUSTED_PROXIES` (for
     example `10.0.0.5`, or `10.0.0.5, 172.18.0.0/16`; `*` trusts every address). Do not list the
     whole LAN: a screen or PC that reaches port 5000 directly could then fake its address. The
     Docker Compose file already lists Caddy's fixed address.
     Earlier builds of `flask --app wsgi serve` (waitress) dropped these headers, so
     `AISIGNX_PROXY_HOPS` had no effect and every visitor showed up as `127.0.0.1`. Now the headers
     reach AiSignX, which decides what to trust.
     First-run setup: through the proxy, the wizard opens without the setup link only for a browser
     on the server itself, and only with `AISIGNX_PROXY_HOPS` set. With `0`, any request that a proxy
     passed on (any `X-Forwarded-*`, `Forwarded`, `X-Real-IP` or `Via` header) needs the link. Make
     a new link with `setup-link.ps1` in the program folder (Windows, as administrator),
     `sudo /opt/aisignx/setup-link.sh` (Linux) or
     `docker compose exec aisignx flask --app wsgi setup url --host localhost` (Docker); see
     [installing-the-server.md](installing-the-server.md). A plain TCP forwarder on the server
     (`netsh interface portproxy`, stunnel, an SSH tunnel) adds no headers, so every visitor through
     it counts as the server itself: finish setup before you add one.
     This is tested against waitress in the test suite only; it has not been checked behind a real
     nginx, Caddy or IIS yet.
   - `AISIGNX_SECURE_COOKIES=1`, so login and screen cookies are only sent over HTTPS. With this
     on, signing in over plain `http://` no longer works.

Restart AiSignX and open the screens at `https://<your-host>/player/`.

**One process only.** Whatever the proxy, run a single AiSignX process behind it, with many
threads (`flask --app wsgi serve` does this). Do not load-balance several AiSignX processes or
containers: live updates, the background jobs, the login limit and maintenance mode during a
restore all live inside one process.

## What every proxy must allow

- **Live updates.** Screens keep `/api/player/v1/events` open (Server-Sent Events). The proxy
  must not buffer or compress it, and must allow at least 75 seconds without data. The server
  sends a keep-alive every 20 seconds and closes each stream after 30 minutes; the screen then
  reconnects by itself. AiSignX sends `X-Accel-Buffering: no` on this stream.
- **Large uploads.** Videos can be big. The proxy's upload limit should match
  `AISIGNX_MAX_UPLOAD_MB` (default 2048 MB), and its request time-out should allow a slow upload.
- **Uploads go through AiSignX.** Never serve the `uploads` folder directly from the proxy (an
  nginx `alias` or an IIS virtual directory, for example). Media files are only handed out
  after AiSignX checks the user or the screen's token.

## Caddy

Caddy is the simplest choice. It gets and renews certificates by itself, sends the
`X-Forwarded-*` headers, and streams live updates without buffering. It has no upload limit
unless you set one.

**Public host name (Let's Encrypt).** The DNS name must point at the machine, and ports 80
and 443 must be reachable from the internet:

```
signage.example.com {
    reverse_proxy 127.0.0.1:5000
}
```

**LAN only, no public DNS (`tls internal`).** Caddy uses its own local certificate authority:

```
signage.lan, 192.168.1.10 {
    tls internal
    reverse_proxy 127.0.0.1:5000
}
```

Caddy renews these internal certificates every few hours, so pinning the server certificate in
the player apps does not work here: the pin breaks at the first renewal. Install Caddy's root
certificate on the screens and admin PCs instead (see
[Players, the add-in and a private CA](#players-the-add-in-and-a-private-ca)). The root is in
Caddy's data folder at `pki/authorities/local/root.crt`, and it is valid for about ten years.
Run `caddy trust` to add it to the machine Caddy runs on.

Do not add `encode gzip` in front of AiSignX: it can hold back the live-update stream.

## nginx

```nginx
server {
    listen 443 ssl;
    server_name signage.example.com;
    # ssl_certificate ... ; ssl_certificate_key ... ;

    client_max_body_size 2048m;      # match AISIGNX_MAX_UPLOAD_MB
    client_body_timeout 300s;        # slow uploads
    proxy_request_buffering off;     # pass uploads through instead of spooling them to disk

    location / {
        proxy_pass http://127.0.0.1:5000;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_read_timeout 300s;
    }

    location /api/player/v1/events {
        proxy_pass http://127.0.0.1:5000;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 3600s;
        gzip off;
    }
}
```

- `proxy_buffering off` and the `X-Accel-Buffering: no` header that AiSignX sends both keep
  nginx from holding back live updates. Keep both: some setups strip one of them.
- Do not add a `location /uploads` with `alias` or `root`. Every request must reach AiSignX.
- Redirect port 80 to 443 in a second `server` block if you like (`return 301 https://$host$request_uri;`).

## IIS with Application Request Routing (ARR)

1. Install the **URL Rewrite** and **Application Request Routing** modules.
2. In **Application Request Routing Cache > Server Proxy Settings**, tick **Enable proxy**, set
   **Response buffer threshold** to `0`, and the **Time-out** to at least 75 seconds (300 is
   better for slow uploads).
3. Add a reverse-proxy rule for the site to `http://127.0.0.1:5000`.
4. Turn off dynamic compression for the site, or at least for `text/event-stream`.
5. ARR sends `X-Forwarded-For` by default. Untick **Include TCP port from client IP** in the
   Server Proxy Settings (AiSignX also strips a port if one comes through). Add a URL Rewrite server variable
   `HTTP_X_FORWARDED_PROTO` with the value `https`, and allow it under **View Server
   Variables**, so AiSignX knows the request came over HTTPS.
6. Raise the upload limit to match `AISIGNX_MAX_UPLOAD_MB`: **Request Filtering > Edit Feature
   Settings > Maximum allowed content length**, in bytes (2048 MB is `2147483648`; the IIS
   default is only about 28 MB).

## Cloudflare and Cloudflare Tunnel

Cloudflare (proxied DNS or a Tunnel) works, with these limits:

- **Uploads are capped at 100 MB** on the Free and Pro plans (more on higher plans). Larger
  videos fail with HTTP 413 from Cloudflare, not from AiSignX. Upload big files over the LAN
  address, or use a DNS-only (grey cloud) name for the admin.
- **Idle connections close after 100 seconds** (error 524). The 20-second keep-alive keeps the
  live-update stream open, so this only matters if a proxy between Cloudflare and AiSignX
  buffers it.
- **Do not cache** AiSignX pages. The default Cloudflare rules do not cache HTML or API
  responses, and AiSignX sends `Cache-Control: no-store` on player API answers; leave it that
  way and add no "cache everything" rule.
- Count the hops: a Tunnel (`cloudflared`) straight to AiSignX is `AISIGNX_PROXY_HOPS=1`;
  Cloudflare in front of nginx or Caddy is `2`.
- Proxied DNS straight to AiSignX (no Tunnel, no nginx): Cloudflare connects from public
  addresses, so also set `AISIGNX_TRUSTED_PROXIES` to Cloudflare's published IP ranges.
- Turn off **Rocket Loader** and other features that rewrite pages for the AiSignX host name.

## Players, the add-in and a private CA

A certificate from a public CA (Let's Encrypt, through Caddy or certbot) needs nothing on the
devices. With a private CA (the server's own, Caddy's `tls internal`, an office CA), every device that
talks to AiSignX must trust it. For the server's own CA, System > HTTPS has the file and the commands:

- **Kiosk browsers and admin PCs:** import the CA's root certificate. On Windows, into
  **Trusted Root Certification Authorities** of the local computer (`certlm.msc`), so every
  user and service on the PC trusts it. On Linux, `/usr/local/share/ca-certificates/` then
  `update-ca-certificates`; Chromium on Linux uses its own store under **Settings > Privacy and
  security > Manage certificates**.
- **Windows player app (Electron):** uses the Windows certificate store, so import the root
  as above. Pinning a single certificate in setup also works, but only until that certificate
  changes (see [clients.md](clients.md#https-and-certificate-pinning)).
- **Android player app:** install the root under **Settings > Security > Encryption and
  credentials > Install a certificate > CA certificate**. The app trusts user CAs. Pinning works
  as for Electron.
- **PowerPoint add-in:** it uses the Windows certificate store and cannot pin. Import the root
  into **Trusted Root Certification Authorities** on every PC that publishes slides.

With a self-signed certificate and no CA, pin it in the player apps and compare the
fingerprint the app shows with the one on the server:

```bash
openssl x509 -noout -fingerprint -sha256 -in cert.pem
```

The player apps never skip certificate checks.

## Checking the setup

- Open `https://<your-host>/healthz`. It should return `{"status":"ok", ...}`.
- Sign in, then check **Admin > Audit log**: the IP address on your sign-in should be your PC's
  address, not the proxy's. If it shows the proxy's address, `AISIGNX_PROXY_HOPS` is too low.
- Open a screen with `/player/?debug=1`. Live updates should show as connected, and a change in
  the admin should reach the screen within a second or two.
