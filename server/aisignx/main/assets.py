"""Versioned links to the admin's static files (CSS, JavaScript, images).

Every url_for('static', ...) on an admin page gets ?v=<file time>, and such a request is cached for a year.
A browser then never reuses an old or broken copy: a changed file has a new address. Without it, a browser
that once kept a bad copy of app.css (for example while the server was down) revalidated it on every page,
got "not modified" and showed the admin without its layout until a hard refresh. Player pages are left as
they are: the apps cache those by address.
"""
import os

from flask import current_app, request
from flask_login import current_user

from . import bp

_YEAR = 365 * 24 * 3600
_mtimes: dict[str, int] = {}


def _version(filename: str) -> int | None:
    path = os.path.join(current_app.static_folder, filename)
    try:
        mtime = int(os.path.getmtime(path))
    except OSError:
        return None
    _mtimes[filename] = mtime
    return mtime


@bp.app_url_defaults
def static_version(endpoint, values):
    if endpoint != "static" or "v" in values or "filename" not in values:
        return
    # Admin pages only (a signed-in user, or the sign-in and setup pages). Screens never sign in.
    if not request or not (current_user.is_authenticated or request.blueprint in ("auth", "setup")):
        return
    version = _version(values["filename"])
    if version is not None:
        values["v"] = version


@bp.after_app_request
def cache_versioned_static(response):
    if request.endpoint == "static" and request.args.get("v") and response.status_code in (200, 304):
        response.headers["Cache-Control"] = f"public, max-age={_YEAR}, immutable"
    return response
