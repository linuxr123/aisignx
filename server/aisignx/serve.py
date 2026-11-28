"""`flask --app wsgi serve`: run AiSignX under waitress with enough threads for screens.

Each screen keeps one live-update stream open, and each open stream holds one server
thread, so the pool is sized from PLAYER_MAX_STREAMS plus headroom for the admin and
API requests. Run one process: live push only reaches streams in the same process.

Reverse proxies: exactly one layer applies PROXY_HOPS, and it is `trust_proxies` (werkzeug's
ProxyFix behind a check of the TCP peer), installed by create_app. waitress is told to pass
the X-Forwarded-* and Forwarded headers through and never to apply them itself.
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


@click.command("serve")
@click.option("--host", default="0.0.0.0", show_default=True,
              help="Interface to listen on (0.0.0.0 = all, so screens on the LAN can connect).")
@click.option("--port", default=5000, show_default=True, type=int, help="Port to listen on.")
@click.option("--threads", default=None, type=click.IntRange(min=4),
              help="Worker threads (default: PLAYER_MAX_STREAMS + 16).")
@with_appcontext
def serve_command(host: str, port: int, threads: int | None):
    """Serve AiSignX with waitress (production server)."""
    try:
        from waitress import serve
    except ImportError as exc:  # pragma: no cover - depends on the install
        raise click.ClickException(
            "waitress is not installed. Run: pip install -r requirements.txt") from exc

    app = current_app._get_current_object()
    # Background work starts here (and lazily on the first request), never in create_app.
    from .jobs import ensure_started as start_jobs
    from .player.ticker import ensure_started as start_ticker
    start_ticker(app)
    start_jobs(app)
    if threads is None:
        threads = int(app.config["PLAYER_MAX_STREAMS"]) + THREAD_HEADROOM
    click.echo(f"AiSignX listening on http://{host}:{port} with {threads} threads")
    serve(app, host=host, port=port, **waitress_options(threads))


def register(app: Flask) -> None:
    app.cli.add_command(serve_command)
