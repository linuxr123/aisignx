"""`flask --app wsgi serve`: run AiSignX (cheroot, see webserver.py) with enough threads for screens.

Each screen keeps one live-update stream open, and each open stream holds one server
thread, so the pool is sized from PLAYER_MAX_STREAMS plus headroom for the admin and
API requests. Run one process: live push only reaches streams in the same process.

Reverse proxies: exactly one layer applies PROXY_HOPS, and it is `trust_proxies` (werkzeug's
ProxyFix behind a check of the TCP peer), installed by create_app. cheroot passes the
X-Forwarded-* and Forwarded headers through untouched; waitress (`--server waitress`) is told
to do the same and never to apply them itself.
"""
import ipaddress

import click
from flask import Flask, current_app
from flask.cli import with_appcontext
from werkzeug.middleware.proxy_fix import ProxyFix

THREAD_HEADROOM = 16

# Proxies whose X-Forwarded-* headers count when PROXY_HOPS > 0 and AISIGNX_TRUSTED_PROXIES is
# unset: this computer only (nginx or IIS on the server). Not the LAN: a screen or PC that reaches
# the app port directly could then fake its address and dodge the sign-in limits. A proxy on
# another machine or a Docker network is listed in AISIGNX_TRUSTED_PROXIES (docker-compose.yml does).
DEFAULT_TRUSTED_PROXIES = "127.0.0.0/8 ::1"


def parse_trusted(spec: str | None):
    """The trusted proxy networks, or None for "*" (any peer). Addresses or networks,
    separated by commas or spaces; empty means DEFAULT_TRUSTED_PROXIES. A bad entry
    raises ValueError, so a typo stops start-up instead of trusting nobody silently."""
    items = (spec or "").replace(",", " ").split() or DEFAULT_TRUSTED_PROXIES.split()
    if items == ["*"]:
        return None
    return tuple(ipaddress.ip_network(item, strict=False) for item in items)


def _peer_ip(addr: str | None):
    try:
        ip = ipaddress.ip_address((addr or "").split("%", 1)[0])
    except ValueError:
        return None
    return getattr(ip, "ipv4_mapped", None) or ip


def trust_proxies(wsgi_app, hops: int, trusted: str | None = None):
    """Apply PROXY_HOPS with ProxyFix, but only for a request whose TCP peer is a trusted
    proxy. Any other request reaches the app untouched: its forwarded headers stay visible
    (the setup wizard looks at them) but never set the address, scheme or host.
    ProxyFix keeps the TCP peer in environ["werkzeug.proxy_fix.orig"]."""
    networks = parse_trusted(trusted)

    def strip_port(environ, start_response):
        # IIS ARR can send "client:port" in X-Forwarded-For; keep the address only, or every
        # connection would get its own sign-in limit bucket and the audit log would show ports.
        addr = environ.get("REMOTE_ADDR") or ""
        if addr.startswith("["):
            environ["REMOTE_ADDR"] = addr[1:].split("]", 1)[0]
        elif addr.count(":") == 1:
            environ["REMOTE_ADDR"] = addr.rsplit(":", 1)[0]
        return wsgi_app(environ, start_response)

    fixed = ProxyFix(strip_port, x_for=hops, x_proto=hops, x_host=hops)

    def app(environ, start_response):
        ip = _peer_ip(environ.get("REMOTE_ADDR"))
        ok = networks is None or (ip is not None and any(ip in net for net in networks))
        return (fixed if ok else wsgi_app)(environ, start_response)

    return app


def waitress_options(threads: int) -> dict:
    """waitress settings for `serve`. By default waitress deletes X-Forwarded-* and Forwarded
    before the app sees them (clear_untrusted_proxy_headers), so PROXY_HOPS never worked and
    the setup wizard could not see a proxy on this computer. Keep them: AiSignX decides who to
    trust (trust_proxies). No trusted_proxy: waitress must never apply the hops a second time."""
    return {"threads": threads, "channel_timeout": 120,
            "connection_limit": max(100, threads + 50),
            "clear_untrusted_proxy_headers": False}


def run_server(app: Flask, host: str, http_port: int | None, https_port: int | None,
               threads: int | None = None, engine: str = "cheroot", echo=click.echo) -> None:
    """Start the background threads and serve until stopped. Each listener gets `threads` workers.

    engine "cheroot" (the default) serves plain HTTP and/or HTTPS (server.crt and server.key in
    TLS_DIR). "waitress" serves plain HTTP only, exactly as AiSignX did before cheroot: kept as a
    way back for one release, while cheroot has not yet run on real screens."""
    if not http_port and not https_port:
        raise click.ClickException("Nothing to serve: give an HTTP port, an HTTPS port, or both.")
    if threads is None:
        threads = int(app.config["PLAYER_MAX_STREAMS"]) + THREAD_HEADROOM
    tls = None
    if engine == "waitress":
        if https_port:
            raise click.ClickException("waitress serves plain HTTP only. Leave out the HTTPS port, or use cheroot.")
        try:
            from waitress import serve
        except ImportError as exc:  # pragma: no cover - depends on the install
            raise click.ClickException("waitress is not installed. Run: pip install -r requirements.txt") from exc
    elif https_port:
        tls = _tls_adapter(app, echo)

    # Background work starts here (and lazily on the first request), never in create_app.
    from .jobs import ensure_started as start_jobs
    from .player.ticker import ensure_started as start_ticker
    start_ticker(app)
    start_jobs(app)
    if engine == "waitress":
        echo(f"AiSignX listening on http://{host}:{http_port} with {threads} threads (waitress)")
        serve(app, host=host, port=http_port, **waitress_options(threads))
        return

    from . import listeners, webserver
    restricted = listeners.configure(app, http_port, https_port)
    servers = []
    if http_port:
        servers.append(webserver.Server(listeners.tag(app, "http", https_port, restricted), host, http_port, threads))
    if https_port:
        servers.append(webserver.Server(listeners.tag(app, "https"), host, https_port, threads, tls))
    for srv in servers:
        echo(f"AiSignX listening on {srv.label} with {threads} threads")
    if restricted and http_port:
        echo("  Plain HTTP gives other devices only the install link, checksum-checked downloads, /ca.crt and "
             "/healthz (AISIGNX_LAN_HTTP=full serves everything).")
    webserver.serve(servers, tls)


def _tls_adapter(app: Flask, echo=click.echo):
    from pathlib import Path

    from . import webserver
    from .https import ca, certs
    folder = Path(app.config["TLS_DIR"])
    cert, key = folder / certs.CERT_FILE, folder / certs.KEY_FILE
    try:
        ca.prepare(folder, echo=echo)   # this server's CA and its certificate, unless one is there (it wins)
    except (OSError, certs.CertError) as exc:
        raise click.ClickException(f"No certificate for HTTPS in {folder}: {exc}") from exc
    if not (cert.is_file() and key.is_file()):
        raise click.ClickException(
            f"No certificate for HTTPS: {cert} and {key} are needed. Make one on System > HTTPS or with "
            "`flask --app wsgi https use-ca`.")
    try:
        return webserver.TLSAdapter(cert, key)
    except (OSError, ValueError) as exc:  # ssl.SSLError is an OSError
        raise click.ClickException(f"The certificate in {folder} does not load: {exc}") from exc


@click.command("serve")
@click.option("--host", default="0.0.0.0", show_default=True,
              help="Interface to listen on (0.0.0.0 = all, so screens on the LAN can connect).")
@click.option("--http-port", "--port", "http_port", default=None, type=click.IntRange(0, 65535),
              help="Plain HTTP port; 0 = none (default: AISIGNX_HTTP_PORT, else 5000).")
@click.option("--https-port", default=None, type=click.IntRange(0, 65535),
              help="HTTPS port, with server.crt and server.key from TLS_DIR; 0 = none (default: AISIGNX_HTTPS_PORT, else none).")
@click.option("--threads", default=None, type=click.IntRange(min=4),
              help="Worker threads per port (default: PLAYER_MAX_STREAMS + 16).")
@click.option("--server", "engine", type=click.Choice(["cheroot", "waitress"]), default="cheroot", show_default=True,
              help="waitress = plain HTTP exactly as before cheroot (no HTTPS).")
@with_appcontext
def serve_command(host: str, http_port: int | None, https_port: int | None, threads: int | None, engine: str):
    """Serve AiSignX (production server)."""
    app = current_app._get_current_object()
    if http_port is None:
        http_port = app.config.get("HTTP_PORT")
    if https_port is None:
        https_port = app.config.get("HTTPS_PORT")
    run_server(app, host, http_port or None, https_port or None, threads, engine)


def register(app: Flask) -> None:
    app.cli.add_command(serve_command)
