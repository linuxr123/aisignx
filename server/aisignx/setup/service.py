"""First-run detection: setup is required until at least one admin exists.

Until then the wizard answers only to this computer (loopback) or to a browser that opened
the one-time setup link (`flask setup url`). Everyone else gets 404. "This computer" is
checked on the TCP peer and on the proxy headers, so a reverse proxy on the same machine
does not make every visitor local (see is_local_request).
"""
import ipaddress

from flask import current_app, request, session

from ..extensions import db
from ..models import User
from ..models.user import ROLE_ADMIN
from . import link

_DONE_KEY = "aisignx_setup_done"
SESSION_KEY = "setup_link"  # the token's hash, so the POST works without ?token=


def setup_required() -> bool:
    # Once setup completes it never reverts, so cache the result per app.
    if current_app.extensions.get(_DONE_KEY):
        return False
    has_admin = db.session.query(User.id).filter_by(role=ROLE_ADMIN).first() is not None
    if has_admin:
        current_app.extensions[_DONE_KEY] = True
    return not has_admin


def is_loopback(addr: str | None) -> bool:
    """127.0.0.1 or ::1 (also ::ffff:127.0.0.1 and a scoped ::1%1)."""
    try:
        ip = ipaddress.ip_address((addr or "").split("%", 1)[0])
    except ValueError:
        return False
    mapped = getattr(ip, "ipv4_mapped", None)
    return (mapped or ip).is_loopback


# Any of these means a proxy passed the request on. Not only the client-address headers: a proxy
# that sends just X-Forwarded-Proto or Via would otherwise make every visitor look local.
_PROXY_HEADERS = ("forwarded", "x-real-ip", "via", "x-original-url", "x-original-host")
_PROXY_PREFIXES = ("x-forwarded-", "x-arr-")


def _proxy_marked() -> bool:
    for name in request.headers.keys():
        low = name.lower()
        if low in _PROXY_HEADERS or low.startswith(_PROXY_PREFIXES):
            return True
    return False


def _strip_port(value: str) -> str:
    value = value.strip().strip('"')
    if value.startswith("["):  # [::1]:4711
        return value[1:].split("]", 1)[0]
    return value.rsplit(":", 1)[0] if value.count(":") == 1 else value


def _forwarded_clients() -> list[str]:
    """Every client address that X-Forwarded-For, X-Real-IP and Forwarded (for=) name."""
    out = []
    for value in request.headers.getlist("X-Forwarded-For"):
        out += [_strip_port(part) for part in value.split(",")]
    out += [_strip_port(value) for value in request.headers.getlist("X-Real-IP")]
    for value in request.headers.getlist("Forwarded"):
        for element in value.split(","):
            for pair in element.split(";"):
                key, _, val = pair.strip().partition("=")
                if key.strip().lower() == "for":
                    out.append(_strip_port(val))
    return out


def socket_peer() -> str | None:
    """The TCP peer, before any proxy rewriting. ProxyFix (serve.trust_proxies) keeps it in
    werkzeug.proxy_fix.orig. waitress's own trusted_proxy option would overwrite REMOTE_ADDR
    and keep no copy; `serve` never turns it on (serve.waitress_options)."""
    orig = request.environ.get("werkzeug.proxy_fix.orig") or {}
    return orig.get("REMOTE_ADDR") or request.environ.get("REMOTE_ADDR")


def is_local_request() -> bool:
    """True only for a browser on this computer. The TCP peer must be loopback. Behind a
    proxy (PROXY_HOPS > 0), every client the proxy headers name must be loopback too. With
    PROXY_HOPS = 0, any proxy header means a proxy on this computer that the settings do not
    know about, so the request is not treated as local: nginx would make everyone 127.0.0.1."""
    if not is_loopback(socket_peer()) or not is_loopback(request.remote_addr):
        return False
    if not _proxy_marked():
        return True
    if int(current_app.config.get("PROXY_HOPS") or 0) <= 0:
        return False
    clients = _forwarded_clients()
    return bool(clients) and all(is_loopback(addr) for addr in clients)


def wizard_access() -> str | None:
    """How this request may use the wizard: "loopback", "link", or None (refuse with 404).
    A valid ?token= is remembered in the session for the following requests."""
    if is_local_request():
        return "loopback"
    from_query = link.check(request.args.get("token"))
    if from_query:
        session[SESSION_KEY] = from_query
        return "link"
    if link.matches(link.current_digest(), session.get(SESSION_KEY)):
        return "link"
    session.pop(SESSION_KEY, None)
    return None


def finish() -> None:
    """After the admin account is committed: the link is used up."""
    session.pop(SESSION_KEY, None)
    link.delete()
