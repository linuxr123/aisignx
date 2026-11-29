"""A public HTTPS copy of a Downloads file (a GitHub release asset): checked once, then used by the Android QR code.

A factory-reset tablet downloads the app before any AiSignX code runs on it, so it cannot trust this server's own
certificate authority yet. Rather than plain HTTP on the LAN, the QR code and the install link point at a public HTTPS
address every device trusts. The admin enters that address on the Downloads page; the server downloads it once and
keeps it only when the file has exactly the size and SHA-256 of the uploaded one. Android checks the checksum in the
QR code again on the device.

Only https:// addresses on the allowed hosts are accepted (Setting "downloads.mirror_hosts", default GitHub's release
hosts), and every redirect must stay on them.
"""
from __future__ import annotations

import hashlib
import urllib.error
import urllib.request
from urllib.parse import urlsplit

from ..models import Setting

SETTING = "downloads.mirror_hosts"
# github.com/<owner>/<repo>/releases/download/<tag>/<file> redirects to one of the asset hosts.
DEFAULT_HOSTS = ("github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com")
TIMEOUT_S = 30
MAX_REDIRECTS = 5
MAX_URL = 500
CHUNK = 1 << 20


class MirrorError(ValueError):
    """The address was refused or the file did not match. The message is shown to the admin."""


def allowed_hosts() -> list[str]:
    raw = Setting.get(SETTING)
    if raw is None:
        return list(DEFAULT_HOSTS)
    try:
        return clean_hosts(raw)
    except MirrorError:   # only set through the Downloads page, which checks it; never trust a broken value
        return []


def clean_hosts(text: str) -> list[str]:
    """Host names from a list separated by spaces, commas or new lines. Raises MirrorError for anything else."""
    out: list[str] = []
    for item in (text or "").replace(",", " ").split():
        host = item.strip().lower().rstrip(".")
        labels = host.split(".")
        if len(host) > 253 or len(labels) < 2 or not all(
                lab and len(lab) <= 63 and lab.replace("-", "").isalnum() and lab.isascii()
                and not lab.startswith("-") and not lab.endswith("-") for lab in labels):
            raise MirrorError(f"{item!r} is not a host name (like github.com).")
        if host not in out:
            out.append(host)
    return out


def check_url(url: str, hosts: list[str] | None = None) -> str:
    """The address, cleaned, when it is https:// on an allowed host. Raises MirrorError otherwise."""
    url = (url or "").strip()
    if len(url) > MAX_URL:
        raise MirrorError("The address is too long.")
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError as exc:
        raise MirrorError("This is not a valid address.") from exc
    if parts.scheme != "https":
        raise MirrorError("Only https:// addresses are accepted.")
    if parts.username or parts.password or port not in (None, 443):
        raise MirrorError("The address must not hold a user name, a password or a port.")
    if any(c.isspace() or ord(c) < 32 for c in url):
        raise MirrorError("The address must not contain spaces.")
    host = (parts.hostname or "").lower()
    allowed = allowed_hosts() if hosts is None else hosts
    if host not in allowed:
        raise MirrorError(f"{host or 'That host'} is not on the list of allowed hosts ({', '.join(allowed) or 'none'}).")
    return url


class _Redirects(urllib.request.HTTPRedirectHandler):
    """Follow a redirect only to another https:// address on an allowed host."""

    def __init__(self, hosts: list[str]):
        self.hosts = hosts

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        check_url(newurl, self.hosts)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _open(url: str, hosts: list[str]):
    handler = _Redirects(hosts)
    handler.max_redirections = MAX_REDIRECTS
    # No environment proxies (the same rule as the plugins' HTTP client): the request goes out directly.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), handler)
    req = urllib.request.Request(url, headers={"User-Agent": "AiSignX-mirror-check", "Accept": "*/*"})
    return opener.open(req, timeout=TIMEOUT_S)


def verify(url: str, size: int, sha256: str, opener=None) -> str:
    """Download `url` once and check it against the stored file. Returns the cleaned address; raises MirrorError
    with a short reason when the address is refused, cannot be read, or holds a different file."""
    hosts = allowed_hosts()
    url = check_url(url, hosts)
    digest, got = hashlib.sha256(), 0
    try:
        with (opener or _open)(url, hosts) as resp:
            for chunk in iter(lambda: resp.read(CHUNK), b""):
                got += len(chunk)
                if got > size:
                    raise MirrorError(f"The file there is larger than this one ({size} bytes): it is a different file.")
                digest.update(chunk)
    except MirrorError:
        raise
    except urllib.error.HTTPError as exc:
        raise MirrorError(f"The address answered {exc.code}. Check that the release is published (not a draft).") from exc
    except (urllib.error.URLError, OSError, ValueError) as exc:
        reason = getattr(exc, "reason", None) or exc
        raise MirrorError(f"Could not download it ({reason}).") from exc
    if got != size:
        raise MirrorError(f"The file there has {got} bytes, this one {size}: it is a different file.")
    if digest.hexdigest() != sha256:
        raise MirrorError("The file there has the same size but a different SHA-256: it is a different file.")
    return url
