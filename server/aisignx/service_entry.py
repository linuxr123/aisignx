"""What the AiSignX service runs: python -m aisignx.service_entry [--host H] [--http-port N] [--https-port N]

One start, in this order:

1. Read the settings (AISIGNX_ENV_FILE, else server/.env; see create_app).
2. Bring the database up to date (Alembic), as the service's own account: setup never runs Python as admin.
3. With HTTPS on, make the certificate in TLS_DIR when there is none (self-signed, for this computer's
   name, name.local, its IPv4 addresses and localhost). A certificate that is there is kept: screens pin it.
4. Until an admin account exists, make a new one-time setup link and print it (the service log keeps it).
5. Serve (aisignx.webserver), with the ports from the command line or AISIGNX_HTTP_PORT / AISIGNX_HTTPS_PORT.

The service wrapper restarts the process when it exits with an error.
"""
from __future__ import annotations

import argparse
import socket
import sys
from pathlib import Path

import click


def _port(value: str) -> int:
    port = int(value)
    if not 0 <= port <= 65535:
        raise argparse.ArgumentTypeError("a port is 0 to 65535 (0 = off)")
    return port


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    p = argparse.ArgumentParser(prog="python -m aisignx.service_entry", description="Run the AiSignX server as a service.")
    p.add_argument("--host", default="0.0.0.0", help="interface to listen on (default: all)")
    p.add_argument("--http-port", type=_port, default=None, help="plain HTTP port, 0 = none (default: AISIGNX_HTTP_PORT, else 5000)")
    p.add_argument("--https-port", type=_port, default=None, help="HTTPS port, 0 = none (default: AISIGNX_HTTPS_PORT, else none)")
    p.add_argument("--threads", type=int, default=None, help="worker threads per port (default: AISIGNX_MAX_STREAMS + 16)")
    return p.parse_args(argv)


def certificate_names() -> list[str]:
    """This computer's names and addresses for its own certificate."""
    from .setup.link import lan_ipv4
    host = socket.gethostname().strip().lower()
    names = [host, f"{host}.local"] if host and host != "localhost" else []
    return names + lan_ipv4() + ["localhost", "127.0.0.1", "::1"]


def prepare(app, http_port: int | None, https_port: int | None, echo=click.echo) -> None:
    """Steps 2 to 4: database, certificate, setup link."""
    from flask_migrate import upgrade

    from .https import certs
    from .setup.cli import make_and_print_link
    from .setup.service import setup_required

    with app.app_context():
        upgrade()
        if https_port:
            folder = Path(app.config["TLS_DIR"])
            if certs.ensure_self_signed(folder, certificate_names()):
                info = certs.current(folder)
                echo(f"Made a self-signed certificate in {folder} for {', '.join(info['names'])}")
                echo(f"  SHA-256 fingerprint: {certs.fingerprint_text(info['fingerprint'])}")
        if setup_required():
            port = https_port or http_port
            make_and_print_link(port, bool(https_port), [], "service start", echo=echo)


def main(argv: list[str] | None = None, serve=None) -> int:
    args = parse_args(argv)
    for stream in (sys.stdout, sys.stderr):  # the service log must get each line now, not when a buffer fills
        try:
            stream.reconfigure(line_buffering=True)
        except (AttributeError, ValueError):
            pass
    from . import create_app
    from .serve import run_server

    app = create_app()
    http_port = app.config.get("HTTP_PORT") if args.http_port is None else args.http_port
    https_port = app.config.get("HTTPS_PORT") if args.https_port is None else args.https_port
    http_port, https_port = http_port or None, https_port or None
    if not http_port and not https_port:
        print("Nothing to serve: AISIGNX_HTTP_PORT and AISIGNX_HTTPS_PORT are both off.", file=sys.stderr)
        return 2
    prepare(app, http_port, https_port)
    try:
        with app.app_context():
            (serve or run_server)(app, args.host, http_port, https_port, args.threads)
    except click.ClickException as exc:
        print(exc.format_message(), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
