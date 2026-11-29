"""Listener roles: what the plain HTTP port serves once the server also serves HTTPS itself.

`serve` (and the service) wrap the app once per listener. Each request gets
environ["aisignx.listener"] = "https" or "http" (the port it came in on).

With an HTTPS port and AISIGNX_LAN_HTTP not "full", the plain HTTP listener is *restricted*: a
client that is not this computer (loopback) only reaches what must work before a device trusts
the server's certificate authority:

* /get/<code>            the install link page
* /provision/apk/<t>     the app for Android QR provisioning (checked against the checksum in the QR)
* /provision/file/<t>    files for the set-up scripts (checked against the checksum in the script)
* /ca.crt                this server's public CA certificate
* /healthz               the health check
* /static/...            the stylesheet the install page uses (public files, the same on HTTPS)

Only GET and HEAD. Everything else is redirected (307) to the same path on the HTTPS port of the
same host. Loopback gets everything: the setup wizard on the server PC opens http://localhost:5000.
So does HTTPS that a trusted proxy passes on (PROXY_HOPS > 0, the peer in TRUSTED_PROXIES and
X-Forwarded-Proto https): Caddy in docker-compose talks plain HTTP to port 5000 (_proxy_check).
The check uses the TCP peer, before trust_proxies reads any X-Forwarded-For header.

Without an HTTPS port, or with AISIGNX_LAN_HTTP=full, plain HTTP serves everything, as before.

Cookies: with restricted HTTP the session, remember-me and screen cookies are Secure. A response
from the restricted plain listener to a plain http:// request (only the server PC itself gets app
pages there) does not mark its session or screen cookie Secure, since a browser would not keep it.
Everywhere else AISIGNX_SECURE_COOKIES decides, also behind a proxy on the plain port (cookie_secure).
"""
from __future__ import annotations

import ipaddress
import re
from urllib.parse import quote

from flask import current_app, has_request_context, request
from flask.sessions import SecureCookieSessionInterface

ENV_KEY = "aisignx.listener"
LAN_HTTP_CHOICES = ("restricted", "full")
_OPEN_PATHS = re.compile(r"^/(?:healthz|ca\.crt|get/[^/]+|provision/(?:apk|file)/[^/]+|static/.+)$")
_HOST = re.compile(r"^(?:\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]{1,253})$")


def is_loopback(addr: str | None) -> bool:
    try:
        ip = ipaddress.ip_address((addr or "").split("%", 1)[0])
    except ValueError:
        return False
    return bool((getattr(ip, "ipv4_mapped", None) or ip).is_loopback)


def open_on_plain_http(method: str, path: str) -> bool:
    """May a LAN client reach this over restricted plain HTTP?"""
    return method in ("GET", "HEAD") and bool(_OPEN_PATHS.match(path or ""))


def https_url(environ, https_port: int) -> str:
    """The same request on the HTTPS port of the same host."""
    host = environ.get("HTTP_HOST") or environ.get("SERVER_NAME") or "localhost"
    if host.startswith("["):
        host = host.split("]", 1)[0] + "]"
    elif host.count(":") == 1:
        host = host.split(":", 1)[0]
    if not _HOST.match(host):
        host = "localhost"
    port = "" if https_port == 443 else f":{https_port}"
    path = (environ.get("SCRIPT_NAME", "") + environ.get("PATH_INFO", "")).encode("latin-1", "replace")
    url = f"https://{host}{port}{quote(path, safe='/:@!$&()*+,;=-._~')}"
    qs = environ.get("QUERY_STRING")
    return url + ("?" + qs if qs else "")


def tag(wsgi_app, role: str, https_port: int | None = None, restricted: bool = False):
    """Wrap `wsgi_app` for one listener. `restricted` only applies to the "http" role."""
    if role not in ("http", "https"):
        raise ValueError(role)
    limit = restricted and role == "http" and bool(https_port)
    proxied_https = _proxy_check(wsgi_app) if limit else None

    def app(environ, start_response):
        environ[ENV_KEY] = role
        if limit and not is_loopback(environ.get("REMOTE_ADDR")) \
                and not (proxied_https and proxied_https(environ)) \
                and not open_on_plain_http(environ.get("REQUEST_METHOD", "GET"), environ.get("PATH_INFO", "")):
            location = https_url(environ, https_port)
            body = f"This page is served over HTTPS: {location}\n".encode("utf-8", "replace")
            start_response("307 Temporary Redirect", [
                ("Location", location), ("Content-Type", "text/plain; charset=utf-8"),
                ("Content-Length", str(len(body))), ("Cache-Control", "no-store")])
            return [body]
        return wsgi_app(environ, start_response)

    return app


def _proxy_check(wsgi_app):
    """A test for "this request is HTTPS that a trusted proxy (Caddy, nginx) passed on to the plain port", or None
    when the app trusts no proxy (PROXY_HOPS 0). Such a request was already encrypted up to the proxy, so restricted
    HTTP lets it through instead of redirecting it to the built-in HTTPS port. The same rule as serve.trust_proxies:
    the TCP peer must be one of TRUSTED_PROXIES, and X-Forwarded-Proto (the value ProxyFix uses) must say https."""
    config = getattr(wsgi_app, "config", None) or {}
    hops = int(config.get("PROXY_HOPS") or 0)
    if hops <= 0:
        return None
    from .serve import _peer_ip, parse_trusted

    networks = parse_trusted(config.get("TRUSTED_PROXIES"))

    def check(environ) -> bool:
        ip = _peer_ip(environ.get("REMOTE_ADDR"))
        if networks is not None and (ip is None or not any(ip in net for net in networks)):
            return False
        protos = [p.strip().lower() for p in (environ.get("HTTP_X_FORWARDED_PROTO") or "").split(",") if p.strip()]
        return len(protos) >= hops and protos[-hops] == "https"   # the value ProxyFix will use (x_proto=hops)

    return check


def configure(app, http_port: int | None, https_port: int | None) -> bool:
    """Record the listeners in app.config["LISTENERS"] and set the cookie policy. True when plain
    HTTP is restricted (an HTTPS port and AISIGNX_LAN_HTTP is not "full")."""
    restricted = bool(https_port) and app.config.get("LAN_HTTP", "restricted") != "full"
    if restricted:
        app.config["SESSION_COOKIE_SECURE"] = True
        app.config["REMEMBER_COOKIE_SECURE"] = True
    app.config["LISTENERS"] = {"http_port": http_port or None, "https_port": https_port or None,
                               "restricted_http": restricted}
    return restricted


def current() -> str | None:
    """"http" or "https" for this request, or None (the development server, tests, a proxy setup)."""
    return request.environ.get(ENV_KEY) if has_request_context() else None


def cookie_secure(app=None) -> bool:
    """Should this response mark the session and screen cookies Secure?

    SESSION_COOKIE_SECURE decides, with one exception: while plain HTTP is restricted (configure() then
    turned Secure on by itself), an answer on the plain listener to a request that is not HTTPS (in
    practice the server PC itself, at http://localhost) drops Secure, or the browser would not keep the
    cookie. A proxy in front of the plain listener (nginx, IIS, Caddy with PROXY_HOPS) makes the
    request HTTPS (request.is_secure), so its cookies stay Secure. Without restricted HTTP, the
    setting decides on every listener (AISIGNX_SECURE_COOKIES behind a proxy)."""
    app = app or current_app
    if current() == "http" and (app.config.get("LISTENERS") or {}).get("restricted_http") \
            and not (has_request_context() and request.is_secure):
        return False
    return bool(app.config.get("SESSION_COOKIE_SECURE"))


class SessionInterface(SecureCookieSessionInterface):
    """Flask's signed-cookie session, with Secure decided per listener (cookie_secure)."""

    def get_cookie_secure(self, app) -> bool:
        return cookie_secure(app)
