"""`flask --app wsgi setup url`: make the one-time link that opens the setup wizard from another PC."""
import click
from flask import Flask
from flask.cli import with_appcontext

from ..audit import service as audit
from ..extensions import db
from . import link
from .service import setup_required


@click.group("setup")
def setup_cli():
    """First-run setup."""


@setup_cli.command("url")
@click.option("--port", type=click.IntRange(1, 65535), default=5000, show_default=True,
              help="The port the server listens on.")
@click.option("--https", "use_https", is_flag=True, help="Print https:// links.")
@click.option("--host", "hosts", multiple=True,
              help="Print the link for this name or address instead of this computer's IPv4 addresses (repeatable).")
@click.option("--if-needed", is_flag=True, help="When setup is already done, say so and exit 0.")
@with_appcontext
def url(port: int, use_https: bool, hosts: tuple[str, ...], if_needed: bool):
    """Make a new setup link (valid 24 hours, works until the admin account exists) and print it."""
    if not setup_required():
        link.delete()
        if if_needed:
            click.echo("Setup is already done. Sign in with the admin account.")
            return
        raise click.ClickException("Setup is already done: an admin account exists. Sign in with it instead.")
    token = link.create()
    audit.record("setup.link_created", detail={"port": port, "https": use_https})
    db.session.commit()
    names = [h.strip() for h in hosts if h.strip()] or link.lan_ipv4()
    names = [n for n in names if n.lower() != "localhost"]
    click.echo("Finish setup in a browser with this link (valid for 24 hours, until setup is done):")
    for line in link.links(token, names + ["localhost"], port, use_https):
        click.echo(f"  {line}")
    if not names:
        click.echo("From another PC, put this server's name or IP address in place of localhost.")
    click.echo("Making a new link cancels this one.")


def register(app: Flask) -> None:
    app.cli.add_command(setup_cli)
