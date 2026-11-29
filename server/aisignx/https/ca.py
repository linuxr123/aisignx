"""This server's own certificate authority (CA), and the HTTPS certificate it issues.

Every install makes its own CA on first start; nothing is shared between installs. Files in TLS_DIR:

    ca.crt       the CA certificate (public: GET /ca.crt). ECDSA P-256, 10 years, "AiSignX <hostname> CA".
    ca.key       its private key. No passphrase (the server must start by itself); owner-only (certs.restrict_to_owner).
    server.crt   the HTTPS certificate, then ca.crt (the whole chain). ECDSA P-256, 397 days.
    server.key   its private key, owner-only.

The server certificate names this computer: its host name, host name.local, its non-loopback IPv4 addresses,
localhost and 127.0.0.1 (server_names). The jobs loop (renew_job) issues a new one when fewer than RENEW_DAYS
are left, or when one of the *required* names is not in it (required_names: the host name, host name.local,
the address of the interface that leads to the network, localhost, 127.0.0.1). Other addresses (Hyper-V, WSL,
Docker, a phone hotspot: they often change at every boot) never cause a renewal; System > HTTPS lists them
(missing_names) and the admin can issue again with them. A renewal keeps the names already in the
certificate, up to MAX_NAMES. The built-in listener loads the new files without a restart (webserver.reload_all).

A server.crt that this CA did not issue (a bought or company certificate, or the self-signed one an older
version made) is never replaced: it wins. Screens that pinned it keep working until they have learned the CA;
then an admin switches with "Use this server's CA" on System > HTTPS or `flask https use-ca`. Neither is a
server.crt or server.key that is there but cannot be read: the server says so and leaves both alone.

The CA is trusted device-wide (Windows LocalMachine\\Root; on Android only when the admin opts in), so a new CA is
limited to local names: a critical NameConstraints extension (local_constraints) permits only DNS names: localhost,
the host name, local suffixes such as .local and .lan, the DNS names in AISIGNX_TLS_NAMES and the domains in
AISIGNX_CA_DOMAINS, as they are when the CA is made. It has no iPAddress subtrees: BoringSSL (Electron's Node, so
the Windows app and its privileged agent) refuses every certificate with an IP address under a CA that has one
("unsupported name constraint type"). So TLS clients do not limit the addresses; this server still issues only for
private ones (LOCAL_NETWORKS). tools/check-ca-compat.py measures what each TLS client accepts.

Every certificate it issues stays inside (outside_names); a name outside is left out of an automatic renewal and
refused when an admin asks for it. A CA made by an older version has no such extension and keeps working as it is.
"""
from __future__ import annotations

import datetime as dt
import ipaddress
import logging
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

# What a new CA may vouch for. LOCAL_DOMAINS go into its name constraints (a DNS entry also covers every name under
# it). LOCAL_NETWORKS do not (BoringSSL refuses iPAddress constraints): issue() enforces them itself.
LOCAL_NETWORKS = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "169.254.0.0/16",
                  "100.64.0.0/10", "fc00::/7", "fe80::/10", "::1/128")
LOCAL_DOMAINS = ("localhost", "local", "lan", "home", "home.arpa", "internal", "intranet", "corp")
LOCAL_NET_OBJECTS = [ipaddress.ip_network(n) for n in LOCAL_NETWORKS]
OUTSIDE_HELP = ("This server's CA may only vouch for local names and private addresses. For another name, set "
                "AISIGNX_CA_DOMAINS (or AISIGNX_TLS_NAMES) before the CA is first made, or use a bought certificate.")

log = logging.getLogger("aisignx.https")


def server_names() -> list[str]:
    """This computer's names and every LAN IPv4 address, for a new certificate (invalid host names left out)."""
    from ..setup.link import lan_ipv4

    return _valid(_host_names() + lan_ipv4() + _configured_names() + ["localhost", "127.0.0.1"])


def required_names() -> list[str]:
    """The names a certificate of ours must have, or it is renewed: the host name, host name.local, the address of
    the interface that leads to the network (not every virtual adapter's), AISIGNX_TLS_NAMES, localhost and
    127.0.0.1."""
    from ..setup.link import outgoing_ipv4

    ip = outgoing_ipv4()
    return _valid(_host_names() + ([ip] if ip else []) + _configured_names() + ["localhost", "127.0.0.1"])


def _configured_names() -> list[str]:
    """AISIGNX_TLS_NAMES (TLS_NAMES): names the admin wants in every certificate, such as the Docker host's address."""
    from flask import current_app, has_app_context

    return list(current_app.config.get("TLS_NAMES") or []) if has_app_context() else []


def _host_names() -> list[str]:
    host = socket.gethostname().strip().lower()
    return [host, f"{host}.local"] if host and host != "localhost" else []


def _valid(raw: list[str]) -> list[str]:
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


def _configured_domains() -> list[str]:
    """AISIGNX_CA_DOMAINS (CA_DOMAINS): DNS domains the admin lets a new CA vouch for, besides local names."""
    from flask import current_app, has_app_context

    return list(current_app.config.get("CA_DOMAINS") or []) if has_app_context() else []


def permitted_domains(extra: list[str] | None = None) -> list[str]:
    """DNS subtrees for a new CA: the local suffixes, this computer's host name, the DNS names in AISIGNX_TLS_NAMES
    and AISIGNX_CA_DOMAINS (a wildcard counts as its domain), then `extra`."""
    out: list[str] = []
    for name in list(LOCAL_DOMAINS) + _host_names() + _configured_names() + _configured_domains() + list(extra or []):
        name = str(name).strip().lower().lstrip(".")
        name = name[2:] if name.startswith("*.") else name
        try:
            clean = certs.clean_names([name])[0]
        except certs.CertError:
            continue
        if not _is_ip(clean) and clean not in out:
            out.append(clean)
    return out


def local_constraints(domains: list[str] | None = None) -> x509.NameConstraints:
    """`domains` (default: permitted_domains()) as the only DNS names a CA may vouch for. DNS subtrees only: an
    iPAddress subtree (permitted or excluded) makes BoringSSL refuse every leaf with an IP address, while DNS
    subtrees work in OpenSSL, BoringSSL and Windows CryptoAPI alike (tools/check-ca-compat.py)."""
    dns = [x509.DNSName(d) for d in (domains if domains is not None else permitted_domains())]
    return x509.NameConstraints(permitted_subtrees=dns, excluded_subtrees=None)


def _constraints(ca_cert):
    try:
        return ca_cert.extensions.get_extension_for_class(x509.NameConstraints).value
    except x509.ExtensionNotFound:
        return None


def is_limited(ca_cert) -> bool:
    """Does this CA carry name constraints (made by this version), or may it vouch for any name (an older CA)?"""
    return _constraints(ca_cert) is not None


def _allowed(nc, name: str) -> bool:
    permitted = list(nc.permitted_subtrees or [])
    try:
        ip = ipaddress.ip_address(name)
    except ValueError:
        ip = None
    if ip is not None:
        # A CA of ours carries no IP subtrees (see local_constraints): its addresses are the private ranges.
        nets = [g.value for g in permitted if isinstance(g, x509.IPAddress)] or LOCAL_NET_OBJECTS
        return any(ip.version == n.version and ip in n for n in nets)
    host = name.lower()
    host = host[2:] if host.startswith("*.") else host
    domains = [g.value.lower().lstrip(".") for g in permitted if isinstance(g, x509.DNSName)]
    return any(host == d or host.endswith("." + d) for d in domains) if domains else True


def outside_names(ca_cert, names: list[str]) -> list[str]:
    """The names in `names` this CA may not vouch for (none for a CA without name constraints)."""
    nc = _constraints(ca_cert)
    return [] if nc is None else [n for n in names if not _allowed(nc, n)]


def outside_for_folder(folder: Path, names: list[str]) -> list[str]:
    found = load_ca(folder)
    return outside_names(found[0], names) if found else []


def check_names(folder: Path, names: list[str]) -> None:
    """Raise CertError when the folder's CA may not vouch for one of `names` (the admin asked for them). A folder
    without a CA yet gets one first, which may then also vouch for those DNS names."""
    ensure_ca(folder, extra_domains=[n for n in names if not _is_ip(n)])
    bad = outside_for_folder(folder, names)
    if bad:
        raise certs.CertError(f"{', '.join(bad[:5])}: not a local name or private address. {OUTSIDE_HELP}")


def make_ca(hostname: str | None = None, now: dt.datetime | None = None, domains: list[str] | None = None):
    """(certificate, private key) of a new CA, limited to the DNS names `domains` (issue() keeps addresses private) (default:
    permitted_domains())."""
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
            .add_extension(local_constraints(domains), critical=True)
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


def ensure_ca(folder: Path, now: dt.datetime | None = None, extra_domains: list[str] | None = None):
    """(certificate, key, made): the folder's CA, made first when there is none (it may then also vouch for the DNS
    names in `extra_domains`). A ca.crt without its key is never overwritten silently: that raises, since clients
    may already trust it."""
    found = load_ca(folder)
    if found:
        return found[0], found[1], False
    if (folder / CA_CERT_FILE).exists() or (folder / CA_KEY_FILE).exists():
        raise certs.CertError(f"{folder / CA_CERT_FILE} or {CA_KEY_FILE} is there but does not load. Restore both "
                              "from a copy, or delete both to make a new CA (every device must then trust the new one).")
    cert, key = make_ca(now=now, domains=permitted_domains(extra_domains))
    folder.mkdir(parents=True, exist_ok=True)
    keypem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
    certs._write_atomic(folder / CA_KEY_FILE, keypem, 0o600)        # the key first
    certs._write_atomic(folder / CA_CERT_FILE, cert.public_bytes(serialization.Encoding.PEM), 0o644)
    return cert, key, True


def issue(ca_cert, ca_key, names: list[str], now: dt.datetime | None = None, days: int = SERVER_DAYS):
    """(chain [leaf, CA], leaf key): a server certificate for `names`, signed by the CA. Raises CertError for a
    name the CA may not vouch for."""
    names = certs.clean_names(names)
    bad = outside_names(ca_cert, names)
    if bad:
        raise certs.CertError(f"{', '.join(bad[:5])}: not a local name or private address. {OUTSIDE_HELP}")
    now = _now(now)
    key = ec.generate_private_key(ec.SECP256R1())
    # The common name is a DNS name, never an IP address: with name constraints, OpenSSL checks a common name
    # that looks like a host name against the DNS subtrees when the certificate has no DNS name.
    dns = [n for n in names if not _is_ip(n)]
    subject = x509.Name(([x509.NameAttribute(NameOID.COMMON_NAME, dns[0][:64])] if dns else [])
                        + [x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AiSignX")])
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
        return certs.load_chain((folder / certs.CERT_FILE).read_bytes())[0]
    except (OSError, certs.CertError):
        return None


def _is_ip(name: str) -> bool:
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return False


def _merge(*lists: list[str]) -> list[str]:
    out: list[str] = []
    for names in lists:
        out += [n for n in names if n not in out]
    return out


def renewal_reason(leaf: x509.Certificate, names: list[str], now: dt.datetime | None = None) -> str | None:
    """"expires" or "names" when a certificate of ours should be issued again, else None."""
    info = certs.describe(leaf, _now(now))
    if info["days_left"] < RENEW_DAYS:
        return "expires"
    if any(not certs.covers(info["names"], n) for n in names):
        return "names"
    return None


def ensure_server_certificate(folder: Path, names: list[str] | None = None, now: dt.datetime | None = None,
                              replace: bool = False, required: list[str] | None = None) -> str:
    """Make the CA if needed, then issue, renew or keep server.crt. Returns what happened:

    "issued" (there was neither server.crt nor server.key), "renewed" (ours, about to expire, missing a required
    name, or its key is gone), "kept" (ours, fine), "other" (a certificate this CA did not issue: kept, it wins),
    "unreadable" (server.crt or server.key is there but server.crt cannot be read: both left alone, a warning
    logged). `replace` issues a new one from the CA over anything (the admin's switch to the CA).

    `names` go into a new certificate (default: server_names()). A renewal is due when one of `required` is
    missing (default: `names` when they are given, else required_names())."""
    now = _now(now)
    ca_cert, ca_key, _ = ensure_ca(folder, now)
    if required is None:
        required = names if names is not None else required_names()
    names = _merge(required, names if names is not None else server_names())
    # Names the CA may not vouch for (a public address, a DNS name added after the CA was made) are left out, so
    # they never cause a renewal either. An admin who asks for one gets an error first (check_names).
    dropped = outside_names(ca_cert, names)
    required = [n for n in required if n not in dropped]
    names = [n for n in names if n not in dropped]
    cert_there, key_there = (folder / certs.CERT_FILE).exists(), (folder / certs.KEY_FILE).exists()
    if replace or not (cert_there or key_there):
        action = "issued"
    else:
        leaf = _stored_leaf(folder)
        if leaf is None:
            log.warning("%s or %s is there but the certificate cannot be read; it is left alone. Fix or delete both, "
                        "or press \"Use this server's CA\" on System > HTTPS.", folder / certs.CERT_FILE, certs.KEY_FILE)
            return "unreadable"
        if not is_ours(leaf, ca_cert):
            return "other"
        reason = renewal_reason(leaf, required, now) if key_there else "key"
        if reason is None:
            return "kept"
        old = certs.describe(leaf, now)["names"]
        old = [n for n in old if n not in outside_names(ca_cert, old)]
        # Keep the names it had (an admin's extra name or address, an adapter that is away). For an expiry the
        # names of today come first, so when there are too many the old addresses are the ones left out.
        names = _merge(required, old, names) if reason in ("names", "key") else _merge(required, names, old)
        action = "renewed"
    if dropped:
        log.warning("Left out of the HTTPS certificate: %s. %s", ", ".join(dropped), OUTSIDE_HELP)
    chain, key = issue(ca_cert, ca_key, names[:MAX_NAMES], now)
    certs.store(folder, chain, key)
    return action


def missing_names(folder: Path, now: dt.datetime | None = None) -> list[str]:
    """This computer's names and addresses (server_names) that our stored certificate does not cover. The server
    does not renew for them by itself (they are often virtual adapters); System > HTTPS lists them."""
    found, leaf = load_ca(folder), _stored_leaf(folder)
    if not found or leaf is None or not is_ours(leaf, found[0]):
        return []
    have = certs.describe(leaf, _now(now))["names"]
    wanted = [n for n in server_names() if not certs.covers(have, n)]
    outside = outside_names(found[0], wanted)
    return [n for n in wanted if n not in outside]


def names_for_reissue(folder: Path, extra: list[str]) -> list[str]:
    """Names for "Use this server's CA" / `https use-ca`, in the order they are kept when there are more than
    MAX_NAMES: the required ones (required_names), the admin's `extra`, this computer's other addresses, then the
    ones a certificate of ours already has. Raises CertError when the required names and `extra` alone do not fit."""
    found, leaf = load_ca(folder), _stored_leaf(folder)
    old = certs.describe(leaf)["names"] if found and leaf is not None and is_ours(leaf, found[0]) else []
    first = _merge(required_names(), extra)
    if found:
        first = [n for n in first if n not in outside_names(found[0], first)]
    if len(first) > MAX_NAMES:
        raise certs.CertError(f"Too many names: this computer needs {len(required_names())} and {len(extra)} more "
                              f"were asked for, but a certificate holds at most {MAX_NAMES}.")
    return _merge(first, server_names(), old)


def ca_info(folder: Path) -> dict | None:
    """The CA for the admin page, or None when there is none."""
    found = load_ca(folder)
    if not found:
        return None
    cert = found[0]
    hex_fp = cert.fingerprint(hashes.SHA256()).hex().upper()
    nc = _constraints(cert)
    domains = [g.value for g in (nc.permitted_subtrees or []) if isinstance(g, x509.DNSName)] if nc else []
    return {"limited": nc is not None, "domains": domains,
            "subject": cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)[0].value,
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
            echo("  It can only vouch for local DNS names; this server issues only for private addresses (docs/https.md).")
        outside = outside_for_folder(folder, _valid(_configured_names()))
        if outside:
            echo(f"  Not in the HTTPS certificate (this CA may not vouch for them): {', '.join(outside)}. {OUTSIDE_HELP}")
        if action in ("issued", "renewed"):
            echo(f"{action.capitalize()} the HTTPS certificate for {', '.join(certs.current(folder)['names'])}")
        elif action == "other" and made_ca:
            echo("  The certificate already in that folder was not made by this CA, so it stays in use.")
        elif action == "unreadable":
            echo(f"  {folder / certs.CERT_FILE} or {certs.KEY_FILE} is there but cannot be read; it was left alone.")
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
