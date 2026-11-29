"""`flask --app wsgi setup url`: make the one-time link that opens the setup wizard from another PC."""
import click
from flask import Flask, current_app
from flask.cli import with_appcontext

from ..audit import service as audit
from ..extensions import db
from . import link
from .service import setup_required


@click.group("setup")
def setup_cli():
    """First-run setup."""


@setup_cli.command("url")
@click.option("--port", type=click.IntRange(1, 65535), default=None,
              help="The port in the links (default: the HTTPS port when built-in HTTPS is on and plain HTTP is "
                   "restricted, else AISIGNX_HTTP_PORT or 5000).")
@click.option("--https", "use_https", is_flag=True, help="Print https:// links.")
@click.option("--host", "hosts", multiple=True,
              help="Print the link for this name or address instead of this computer's IPv4 addresses (repeatable).")
@click.option("--if-needed", is_flag=True, help="When setup is already done, say so and exit 0.")
@with_appcontext
def url(port: int | None, use_https: bool, hosts: tuple[str, ...], if_needed: bool):
    """Make a new setup link (valid 24 hours, works until the admin account exists) and print it."""
    if not setup_required():
        link.delete()
        if if_needed:
            click.echo("Setup is already done. Sign in with the admin account.")
            return
        raise click.ClickException("Setup is already done: an admin account exists. Sign in with it instead.")
    port, use_https = link_target(port, use_https)
    make_and_print_link(port, use_https, list(hosts), "flask setup url")


def link_target(port: int | None, use_https: bool) -> tuple[int, bool]:
    """(port, https) for the links. With built-in HTTPS on (AISIGNX_HTTPS_PORT) and plain HTTP restricted, another
    PC only reaches the wizard over HTTPS, so the links use the HTTPS port unless --port or --https says otherwise."""
    cfg = current_app.config
    https_port = cfg.get("HTTPS_PORT")
    if port is None and not use_https and https_port and cfg.get("LAN_HTTP", "restricted") != "full":
        return int(https_port), True
    if port is None:
        port = (https_port or 443) if use_https else (cfg.get("HTTP_PORT") or 5000)
    return int(port), use_https


def make_and_print_link(port: int, use_https: bool, hosts: list[str], made_by: str, echo=click.echo) -> None:
    """Make a new setup link (cancelling any older one), record it in the audit log and print it."""
    token = link.create()
    audit.record("setup.link_created", detail={"port": port, "https": use_https, "by": made_by})
    db.session.commit()
    names = [h.strip() for h in hosts if h.strip()] or link.lan_ipv4()
    names = [n for n in names if n.lower() != "localhost"]
    echo("Finish setup in a browser with this link (valid for 24 hours, until setup is done):")
    for line in link.links(token, names + ["localhost"], port, use_https):
        echo(f"  {line}")
    if not names:
        echo("From another PC, put this server's name or IP address in place of localhost.")
    echo("Making a new link cancels this one.")


def register(app: Flask) -> None:
    app.cli.add_command(setup_cli)
