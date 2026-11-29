"""What a new or paired device needs to trust this server (docs/server-installer-design.md, step 8b).

Contract with the apps:
  * the server address is https://... (the built-in HTTPS port, or the address the admin uses when that is HTTPS);
  * the CA fingerprint is the SHA-256 of the CA certificate's DER bytes, 64 lower-case hex characters, "ca_sha256";
  * the CA itself is at <server>/ca.crt, also on plain HTTP on the same host ("ca_url"), so a device that does not
    trust the CA yet can fetch it and accept it only when its fingerprint matches;
  * paired apps get "ca_pem" and "ca_sha256" in the manifest and the heartbeat answer, over the connection they
    already trust (a pinned certificate), so they can move to the CA (step 8c).
"""
from __future__ import annotations

import hashlib
import threading
from pathlib import Path
from urllib.parse import urlsplit

from flask import current_app, has_request_context, request

_LOOPBACK = ("localhost", "127.0.0.1", "::1")
_lock = threading.Lock()
_cache: dict = {}


def ca_material() -> dict | None:
    """{"pem", "sha256"} of this server's CA certificate (TLS_DIR/ca.crt), or None when there is none. Read again
    only when the file changes: the manifest asks for it on every build."""
    from cryptography import x509
    from cryptography.hazmat.primitives import serialization

    from ..https import ca

    path = Path(current_app.config["TLS_DIR"]) / ca.CA_CERT_FILE
    try:
        st = path.stat()
    except OSError:
        return None
    key = (str(path), st.st_mtime_ns, st.st_size)
    with _lock:
        hit = _cache.get("ca")
        if hit and hit[0] == key:
            return hit[1]
    try:
        cert = x509.load_pem_x509_certificate(path.read_bytes())
    except (OSError, ValueError):
        return None
    value = {"pem": cert.public_bytes(serialization.Encoding.PEM).decode("ascii"),
             "sha256": hashlib.sha256(cert.public_bytes(serialization.Encoding.DER)).hexdigest(),
             "limited": ca.is_limited(cert)}
    with _lock:
        _cache["ca"] = (key, value)
    return value


def ca_sha256() -> str | None:
    found = ca_material()
    return found["sha256"] if found else None


def ca_limited() -> bool:
    """Does the CA carry name constraints (only local names and private addresses)? True when there is no CA."""
    found = ca_material()
    return found["limited"] if found else True


def _listeners() -> dict | None:
    return current_app.config.get("LISTENERS")


def _split_host(full: str) -> tuple[str, int | None]:
    """("name" or "[v6]", port or None) of a Host header."""
    if full.startswith("[") and "]" in full:
        end = full.index("]") + 1
        name, rest = full[:end], full[end:]
        port = rest[1:] if rest.startswith(":") else ""
    else:
        name, _, port = full.partition(":")
    return name, int(port) if port.isdigit() else None


def _host_for_devices() -> str:
    """The host name in the address bar, or this computer's LAN address when the admin is on localhost."""
    from ..setup.link import outgoing_ipv4

    name = _split_host(request.host)[0]
    if name.strip("[]").lower() in _LOOPBACK:
        name = outgoing_ipv4() or "localhost"
    return name


def _origin(scheme: str, host: str, port: int | None) -> str:
    default = 443 if scheme == "https" else 80
    return f"{scheme}://{host}" + ("" if not port or port == default else f":{port}")


def https_base() -> str | None:
    """The HTTPS address another device should use, or None when this server has none: the address bar when the
    admin already uses HTTPS (built-in, or a proxy such as Caddy with a real certificate), else the built-in HTTPS
    port on the same host."""
    if not has_request_context():
        return None
    host = _host_for_devices()
    if request.is_secure:
        return _origin("https", host, _split_host(request.host)[1])
    port = (_listeners() or {}).get("https_port")
    return _origin("https", host, int(port)) if port else None


def plain_base(base: str) -> str | None:
    """The plain-HTTP address on the same host as `base` (for /ca.crt and, on a site without internet, the app),
    or None when the server has no plain HTTP port. Without listener information (the development server) a
    plain http:// `base` is its own answer."""
    try:
        parts = urlsplit(base or "")
        host = parts.hostname
    except ValueError:
        return None
    if not host:
        return None
    host = f"[{host}]" if ":" in host else host
    listeners = _listeners()
    if listeners is not None:
        port = listeners.get("http_port")
        return _origin("http", host, int(port)) if port else None
    return base.rstrip("/") if parts.scheme == "http" else None


def ca_url(base: str) -> str | None:
    """Where a device downloads the CA before it trusts it: /ca.crt on plain HTTP, same host as `base`."""
    if ca_material() is None:
        return None
    plain = plain_base(base)
    return f"{plain}/ca.crt" if plain else None


def for_base(base: str) -> tuple[str | None, str | None]:
    """(ca_sha256, ca_url) to hand a device that will use `base`, or (None, None). Only for an https:// address that
    the built-in HTTPS listener serves (its certificate comes from the CA). An address on another port is a proxy
    with its own certificate (Caddy, nginx with a bought one): a device must not be told to trust only our CA there."""
    sha = ca_sha256()
    if not sha or not _built_in_https(base):
        return None, None
    return sha, ca_url(base)


def _built_in_https(base: str) -> bool:
    """Is `base` an https:// address on the built-in HTTPS port (or any https:// one without listener information)?"""
    if not (base or "").startswith("https://"):
        return False
    listeners = _listeners()
    if listeners is not None:
        try:
            port = urlsplit(base).port or 443
        except ValueError:
            return False
        if port != listeners.get("https_port"):
            return False
    return True


def uncovered(base: str | None) -> dict | None:
    """{"host", "fixable"} when `base` is an address of the built-in HTTPS listener that its certificate does not
    name: a device given it with the CA fingerprint could never connect. "fixable": the CA may vouch for that host,
    so "Issue again with these addresses" helps. None when the address is fine (or not ours to check)."""
    from ..https import ca, certs

    if not base or ca_sha256() is None or not _built_in_https(base):
        return None
    try:
        host = urlsplit(base).hostname
    except ValueError:
        return None
    folder = Path(current_app.config["TLS_DIR"])
    info = certs.current(folder)
    if not host or info is None or certs.covers(info["names"], host):
        return None
    try:
        host = certs.clean_names([host])[0]
    except certs.CertError:
        return {"host": host, "fixable": False}
    return {"host": host, "fixable": not ca.outside_for_folder(folder, [host])}


def notice(base: str | None) -> str | None:
    """A line for the provisioning pages when new devices cannot use HTTPS with the CA yet, else None."""
    from ..https.service import issued_by_ca

    if not base or not base.startswith("https://"):
        return ("This server has no HTTPS address (AISIGNX_HTTPS_PORT is not set), so devices use plain http. "
                "See System > HTTPS.")
    if ca_material() is None:
        return None
    from ..listeners import current

    proxied = request.is_secure and current() != "https"   # Caddy or nginx with its own certificate in front
    if issued_by_ca() is False and not proxied:
        return ("The server still uses a certificate that its own CA did not issue. New devices trust the CA, so they "
                "cannot connect until you press \"Use this server's CA\" on System > HTTPS.")
    return None
