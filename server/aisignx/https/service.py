"""Where the TLS files live and what the web page needs to say about them."""
from __future__ import annotations

import ipaddress
from pathlib import Path

from flask import current_app, request

from . import certs


def tls_dir() -> Path:
    return Path(current_app.config["TLS_DIR"])


def suggested_names(info: dict | None) -> str:
    """Names for the form: the ones in the stored certificate, else the address the admin is using now."""
    if info and info["names"]:
        return ", ".join(info["names"])
    host = request.host.rsplit(":", 1)[0].strip("[]") if request else ""
    return "" if host in ("localhost", "127.0.0.1", "::1") else host


def connection_state() -> dict:
    """How this very request reached the server: the three settings that must agree for HTTPS to work."""
    from ..listeners import current

    hops = int(current_app.config.get("PROXY_HOPS") or 0)
    listeners = current_app.config.get("LISTENERS") or {}
    return {"https": request.is_secure, "proxy_hops": hops, "built_in": current() == "https",
            "secure_cookies": bool(current_app.config.get("SESSION_COOKIE_SECURE")),
            "restricted_http": bool(listeners.get("restricted_http")),
            "http_port": listeners.get("http_port"), "https_port": listeners.get("https_port")}


def issued_by_ca() -> bool | None:
    """Is server.crt issued by this server's own CA? None when there is no CA or no certificate."""
    from cryptography import x509

    from . import ca

    found = ca.load_ca(tls_dir())
    try:
        leaf = x509.load_pem_x509_certificate((tls_dir() / certs.CERT_FILE).read_bytes())
    except (OSError, ValueError):
        return None
    return ca.is_ours(leaf, found[0]) if found else None


def ca_url() -> str:
    """Where another PC downloads /ca.crt: plain HTTP when the server serves it (a PC that does not trust the CA
    yet cannot open the HTTPS address), with this computer's LAN address when the admin is on localhost."""
    from ..setup.link import lan_ipv4

    listeners = current_app.config.get("LISTENERS") or {}
    full = request.host
    name = full[:full.index("]") + 1] if full.startswith("[") and "]" in full else full.split(":", 1)[0]
    port_part = full[len(name):]
    if name.strip("[]") in ("localhost", "127.0.0.1", "::1"):
        name = (lan_ipv4() or ["localhost"])[0]
    if listeners.get("http_port"):
        port = listeners["http_port"]
        return f"http://{name}{'' if port == 80 else f':{port}'}/ca.crt"
    return f"{request.scheme}://{name}{port_part}/ca.crt"


def trust_commands(ca_info: dict) -> dict:
    """One-line commands that download the CA, check its fingerprint and trust it (Windows: admin PowerShell)."""
    url, fp = ca_url(), ca_info["fingerprint"]
    # The very certificate object whose fingerprint was checked goes into the store (never the file again: a file
    # can hold more than one certificate).
    windows = (f"$f=\"$env:TEMP\\aisignx-ca.crt\"; Invoke-WebRequest {url} -UseBasicParsing -OutFile $f; "
               "$c=New-Object Security.Cryptography.X509Certificates.X509Certificate2 $f; "
               f"if ($c.GetCertHashString('SHA256') -eq '{fp}') "
               "{ $s=New-Object Security.Cryptography.X509Certificates.X509Store 'Root','LocalMachine'; "
               "$s.Open('ReadWrite'); try { $s.Add($c); 'Installed in Cert:\\LocalMachine\\Root' } finally { $s.Close() } } "
               "else { 'Wrong fingerprint: not installed' }")
    # A private folder from mktemp -d (no fixed /tmp name another user could swap). A file with more than one
    # certificate is refused; openssl writes the one certificate again ($d/one.crt), and that exact file is checked
    # and installed, so nothing unchecked can ride along.
    linux = (f"d=$(mktemp -d) && curl -fsS {url} -o \"$d/ca.crt\" && "
             "[ \"$(grep -c 'BEGIN CERTIFICATE' \"$d/ca.crt\")\" = 1 ] && "
             "openssl x509 -in \"$d/ca.crt\" -out \"$d/one.crt\" && "
             f"[ \"$(openssl x509 -in \"$d/one.crt\" -noout -fingerprint -sha256 | cut -d= -f2)\" = \"{ca_info['fingerprint_text']}\" ] && "
             "sudo install -m 644 \"$d/one.crt\" /usr/local/share/ca-certificates/aisignx-ca.crt && sudo update-ca-certificates "
             "|| echo 'Not installed: the download failed, or it is not exactly one certificate with that fingerprint.'; "
             "rm -rf \"$d\"")
    return {"url": url, "windows": windows, "linux": linux}


def notices(info: dict | None, state: dict) -> list[tuple[str, str]]:
    """(level, text) lines for the page."""
    out: list[tuple[str, str]] = []
    if info is None:
        out.append(("secondary", "No certificate yet. Make a self-signed one below, or add one you bought."))
    else:
        if info["days_left"] < 0:
            out.append(("danger", f"The certificate expired on {info['not_after']:%Y-%m-%d}. Screens and browsers will refuse it."))
        elif info["days_left"] <= certs.WARN_DAYS:
            out.append(("warning", f"The certificate expires in {info['days_left']} days ({info['not_after']:%Y-%m-%d}). Replace it before then."))
        if not info["has_key"]:
            out.append(("danger", "The private key file is missing next to the certificate."))
    if state["https"] and state["proxy_hops"] < 1 and not state["built_in"]:
        out.append(("warning", "You are connected over HTTPS but AISIGNX_PROXY_HOPS is 0: the server sees the proxy's address instead of the visitor's, and sign-in limits and the audit log record the wrong address."))
    if state["https"] and not state["secure_cookies"]:
        out.append(("warning", "Set AISIGNX_SECURE_COOKIES=1 so sign-in and screen cookies are only sent over HTTPS."))
    return out


def is_ip(name: str) -> bool:
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return False
