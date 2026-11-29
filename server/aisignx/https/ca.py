"""This server's own certificate authority (CA), and the HTTPS certificate it issues.

Every install makes its own CA on first start; nothing is shared between installs. Files in TLS_DIR:

    ca.crt       the CA certificate (public: GET /ca.crt). ECDSA P-256, 10 years, "AiSignX <hostname> CA".
    ca.key       its private key. No passphrase (the server must start by itself); owner-only (certs.restrict_to_owner).
    server.crt   the HTTPS certificate, then ca.crt (the whole chain). ECDSA P-256, 397 days.
    server.key   its private key, owner-only.

The server certificate names this computer: its host name, host name.local, its non-loopback IPv4 addresses,
localhost and 127.0.0.1. The jobs loop (renew_job) issues a new one when fewer than RENEW_DAYS are left or when
one of those names is not in it yet (a new IP address, a new host name); the names already in it are kept, up to
MAX_NAMES, so an adapter that comes and goes does not make a new certificate each time. The built-in listener
loads the new files without a restart (webserver.reload_all).

A server.crt that this CA did not issue (a bought or company certificate, or the self-signed one an older
version made) is never replaced: it wins. Screens that pinned it keep working until they have learned the CA;
then an admin switches with "Use this server's CA" on System > HTTPS or `flask https use-ca`.
"""
from __future__ import annotations

import datetime as dt
import socket
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from . import certs

CA_CERT_FILE = "ca.crt"
CA_KEY_FILE = "ca.key"
CA_DAYS = 3650
SERVER_DAYS = 397
RENEW_DAYS = 30
MAX_NAMES = 20


def server_names() -> list[str]:
    """This computer's names and addresses, for its certificate (invalid host names left out)."""
    from ..setup.link import lan_ipv4

    host = socket.gethostname().strip().lower()
    raw = ([host, f"{host}.local"] if host and host != "localhost" else []) + lan_ipv4() + ["localhost", "127.0.0.1"]
    out: list[str] = []
    for name in raw:
        try:
            out += [n for n in certs.clean_names([name]) if n not in out]
        except certs.CertError:
            continue
    return out


def _now(now):
    return now or dt.datetime.now(dt.timezone.utc)


def _key_usage(**on) -> x509.KeyUsage:
    flags = dict(digital_signature=False, content_commitment=False, key_encipherment=False, data_encipherment=False,
                 key_agreement=False, key_cert_sign=False, crl_sign=False, encipher_only=False, decipher_only=False)
    flags.update(on)
    return x509.KeyUsage(**flags)


def make_ca(hostname: str | None = None, now: dt.datetime | None = None):
    """(certificate, private key) of a new CA."""
    now = _now(now)
    host = (hostname or socket.gethostname() or "server").strip()[:40] or "server"
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, f"AiSignX {host} CA"),
                      x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AiSignX")])
    ski = x509.SubjectKeyIdentifier.from_public_key(key.public_key())
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - dt.timedelta(minutes=5)).not_valid_after(now + dt.timedelta(days=CA_DAYS))
            .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
            .add_extension(_key_usage(digital_signature=True, key_cert_sign=True, crl_sign=True), critical=True)
            .add_extension(ski, critical=False)
            .sign(key, hashes.SHA256()))
    return cert, key


def load_ca(folder: Path):
    """(certificate, key) from the folder, or None when there is no CA (or it does not load)."""
    try:
        cert = x509.load_pem_x509_certificate((folder / CA_CERT_FILE).read_bytes())
        key = serialization.load_pem_private_key((folder / CA_KEY_FILE).read_bytes(), password=None)
    except (OSError, ValueError, TypeError):
        return None
    pub = lambda k: k.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)  # noqa: E731
    return (cert, key) if pub(cert.public_key()) == pub(key.public_key()) else None


def ensure_ca(folder: Path, now: dt.datetime | None = None):
    """(certificate, key, made): the folder's CA, made first when there is none. A ca.crt without its key is
    never overwritten silently: that raises, since clients may already trust it."""
    found = load_ca(folder)
    if found:
        return found[0], found[1], False
    if (folder / CA_CERT_FILE).exists() or (folder / CA_KEY_FILE).exists():
        raise certs.CertError(f"{folder / CA_CERT_FILE} or {CA_KEY_FILE} is there but does not load. Restore both "
                              "from a copy, or delete both to make a new CA (every device must then trust the new one).")
    cert, key = make_ca(now=now)
    folder.mkdir(parents=True, exist_ok=True)
    keypem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
    certs._write_atomic(folder / CA_KEY_FILE, keypem, 0o600)        # the key first
    certs._write_atomic(folder / CA_CERT_FILE, cert.public_bytes(serialization.Encoding.PEM), 0o644)
    return cert, key, True


def issue(ca_cert, ca_key, names: list[str], now: dt.datetime | None = None, days: int = SERVER_DAYS):
    """(chain [leaf, CA], leaf key): a server certificate for `names`, signed by the CA."""
    names = certs.clean_names(names)
    now = _now(now)
    key = ec.generate_private_key(ec.SECP256R1())
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, names[0][:64]),
                         x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AiSignX")])
    leaf = (x509.CertificateBuilder().subject_name(subject).issuer_name(ca_cert.subject).public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - dt.timedelta(minutes=5))
            .not_valid_after(min(now + dt.timedelta(days=days), ca_cert.not_valid_after_utc))
            .add_extension(certs._san(names), critical=False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(_key_usage(digital_signature=True), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_cert.public_key()), critical=False)
            .sign(ca_key, hashes.SHA256()))
    return [leaf, ca_cert], key


def is_ours(leaf: x509.Certificate, ca_cert: x509.Certificate) -> bool:
    """Did this CA sign this certificate?"""
    try:
        leaf.verify_directly_issued_by(ca_cert)
        return True
    except Exception:  # ValueError, TypeError, or cryptography's InvalidSignature
        return False


def _stored_leaf(folder: Path):
    try:
        if not (folder / certs.KEY_FILE).is_file():
            return None
        return certs.load_chain((folder / certs.CERT_FILE).read_bytes())[0]
    except (OSError, certs.CertError):
        return None


def renewal_reason(leaf: x509.Certificate, names: list[str], now: dt.datetime | None = None) -> str | None:
    """"expires" or "names" when a certificate of ours should be issued again, else None."""
    info = certs.describe(leaf, _now(now))
    if info["days_left"] < RENEW_DAYS:
        return "expires"
    if any(not certs.covers(info["names"], n) for n in names):
        return "names"
    return None


def ensure_server_certificate(folder: Path, names: list[str] | None = None, now: dt.datetime | None = None,
                              replace: bool = False) -> str:
    """Make the CA if needed, then issue, renew or keep server.crt. Returns what happened:

    "issued" (there was none), "renewed" (ours, about to expire or missing a name), "kept" (ours, fine),
    "other" (a certificate this CA did not issue: kept, it wins). `replace` issues a new one from the CA even over
    another certificate (the admin's switch to the CA)."""
    now = _now(now)
    ca_cert, ca_key, _ = ensure_ca(folder, now)
    names = names if names is not None else server_names()
    leaf = _stored_leaf(folder)
    if leaf is not None and not replace:
        if not is_ours(leaf, ca_cert):
            return "other"
        reason = renewal_reason(leaf, names, now)
        if reason is None:
            return "kept"
        if reason == "names":   # keep the names it had (an admin's extra name, an adapter that is away)
            names = names + [n for n in certs.describe(leaf, now)["names"] if n not in names]
        action = "renewed"
    else:
        action = "issued"
    chain, key = issue(ca_cert, ca_key, names[:MAX_NAMES], now)
    certs.store(folder, chain, key)
    return action


def ca_info(folder: Path) -> dict | None:
    """The CA for the admin page, or None when there is none."""
    found = load_ca(folder)
    if not found:
        return None
    cert = found[0]
    hex_fp = cert.fingerprint(hashes.SHA256()).hex().upper()
    return {"subject": cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)[0].value,
            "not_after": cert.not_valid_after_utc, "fingerprint": hex_fp,
            "fingerprint_text": certs.fingerprint_text(hex_fp), "short": short_fingerprint(hex_fp)}


def short_fingerprint(hex_fp: str) -> str:
    """The first 16 hex digits in groups of four: enough to compare by eye ("AB12 CD34 EF56 7890")."""
    return " ".join(hex_fp[i:i + 4] for i in range(0, 16, 4))


def prepare(folder: Path, names: list[str] | None = None, echo=None) -> str:
    """At start with HTTPS on: make the CA and the server certificate as needed, and say what was made."""
    made_ca = load_ca(folder) is None
    action = ensure_server_certificate(folder, names)
    if echo:
        if made_ca:
            info = ca_info(folder)
            echo(f"Made this server's certificate authority in {folder}: {info['subject']}")
            echo(f"  CA SHA-256 fingerprint: {info['fingerprint_text']}")
        if action in ("issued", "renewed"):
            echo(f"{action.capitalize()} the HTTPS certificate for {', '.join(certs.current(folder)['names'])}")
        elif action == "other" and made_ca:
            echo("  The certificate already in that folder was not made by this CA, so it stays in use.")
    return action


def renew_job():
    """Jobs loop: renew the server certificate when it is ours and due. Does nothing on an install without a CA
    (HTTPS through nginx, or no HTTPS)."""
    from flask import current_app

    folder = Path(current_app.config["TLS_DIR"])
    if load_ca(folder) is None:
        return "no CA"
    action = ensure_server_certificate(folder)
    if action in ("issued", "renewed"):
        from ..webserver import reload_all
        reload_all()
        current_app.logger.info("HTTPS certificate %s: %s", action, ", ".join(certs.current(folder)["names"]))
    return action
