"""The one-time setup link: `flask setup url` makes a token, the wizard accepts it.

Only the token's SHA-256 is stored, in instance/setup-token.sha256, with its creation time.
The token is valid for 24 hours and the file is deleted once the admin account exists.
"""
import hashlib
import hmac
import ipaddress
import json
import os
import secrets
import socket
import time
from pathlib import Path

from flask import current_app

FILE_NAME = "setup-token.sha256"
MAX_AGE_S = 24 * 3600
_MAX_TOKEN_LEN = 200  # a real token is 43 characters


def token_file() -> Path:
    return Path(current_app.instance_path) / FILE_NAME


def digest(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def create() -> str:
    """Make a new token, replacing any older one. Returns the token itself (never stored)."""
    token = secrets.token_urlsafe(32)
    path = token_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps({"sha256": digest(token), "created": int(time.time())}), encoding="utf-8")
    os.replace(tmp, path)
    return token


def delete() -> None:
    try:
        token_file().unlink(missing_ok=True)
    except OSError:
        current_app.logger.warning("Could not delete %s", token_file())


def current_digest() -> str | None:
    """The stored hash while it is still valid, else None."""
    try:
        data = json.loads(token_file().read_text(encoding="utf-8"))
        stored, created = str(data["sha256"]), int(data["created"])
    except (OSError, ValueError, KeyError, TypeError):
        return None
    age = time.time() - created
    if len(stored) != 64 or age < -300 or age > MAX_AGE_S:  # 5 minutes of clock skew allowed
        return None
    return stored


def matches(stored: str | None, candidate_digest: str | None) -> bool:
    if not stored or not candidate_digest:
        return False
    return hmac.compare_digest(stored.encode("ascii", "replace"), candidate_digest.encode("ascii", "replace"))


def check(token: str | None) -> str | None:
    """The token's hash when it is the current, unexpired token, else None."""
    if not token or len(token) > _MAX_TOKEN_LEN:
        return None
    candidate = digest(token)
    return candidate if matches(current_digest(), candidate) else None


def lan_ipv4() -> list[str]:
    """This computer's IPv4 addresses, without loopback and link-local (169.254.x.x) ones."""
    found = []
    try:
        found += [info[4][0] for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)]
    except OSError:
        pass
    first = outgoing_ipv4()
    if first:
        found.insert(0, first)
    out = []
    for addr in found:
        try:
            ip = ipaddress.IPv4Address(addr)
        except ValueError:
            continue
        if not (ip.is_loopback or ip.is_link_local or ip.is_unspecified) and addr not in out:
            out.append(addr)
    return out


def outgoing_ipv4() -> str | None:
    """The IPv4 address of the interface that leads to the network (the default route), or None. Virtual adapters
    (Hyper-V, WSL, Docker, a phone hotspot) are normally not that interface."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("10.255.255.255", 1))  # no packet is sent; it only picks the outgoing interface
            addr = s.getsockname()[0]
        ip = ipaddress.IPv4Address(addr)
    except (OSError, ValueError):
        return None
    return None if ip.is_loopback or ip.is_link_local or ip.is_unspecified else addr


def links(token: str, hosts: list[str], port: int, https: bool) -> list[str]:
    scheme = "https" if https else "http"
    default = 443 if https else 80
    suffix = "" if port == default else f":{port}"
    return [f"{scheme}://{host}{suffix}/setup/?token={token}" for host in hosts]
