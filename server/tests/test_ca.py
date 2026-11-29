"""This server's own CA (aisignx/https/ca.py): creation, issuing, renewal, live reload, /ca.crt and System > HTTPS."""
import datetime as dt
import http.client
import ipaddress
import os
import ssl
import subprocess

import pytest
from cryptography import x509
from cryptography.hazmat.primitives.asymmetric import ec

from aisignx import webserver
from aisignx.https import ca, certs
from aisignx.setup import link

NAMES = ["signs-pc", "signs-pc.local", "192.168.1.19", "localhost", "127.0.0.1"]
NOW = dt.datetime(2026, 11, 28, tzinfo=dt.timezone.utc)


def _leaf(folder):
    return certs.load_chain((folder / certs.CERT_FILE).read_bytes())[0]


def _sans(cert):
    san = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
    return set(san.get_values_for_type(x509.DNSName)) | {str(i) for i in san.get_values_for_type(x509.IPAddress)}


def test_the_ca_is_p256_for_ten_years_named_after_the_host(tmp_path):
    cert, key, made = ca.ensure_ca(tmp_path, NOW)
    assert made and isinstance(key, ec.EllipticCurvePrivateKey) and key.curve.name == "secp256r1"
    assert cert.not_valid_after_utc - cert.not_valid_before_utc >= dt.timedelta(days=3650)
    cn = cert.subject.get_attributes_for_oid(x509.NameOID.COMMON_NAME)[0].value
    assert cn.startswith("AiSignX ") and cn.endswith(" CA")
    bc = cert.extensions.get_extension_for_class(x509.BasicConstraints)
    assert bc.critical and bc.value.ca
    assert cert.extensions.get_extension_for_class(x509.KeyUsage).value.key_cert_sign
    # The second call loads the same CA.
    again, _, made_again = ca.ensure_ca(tmp_path, NOW)
    assert not made_again and again == cert


def test_the_ca_key_is_private(tmp_path):
    ca.ensure_ca(tmp_path)
    key = tmp_path / ca.CA_KEY_FILE
    if os.name == "nt":
        acl = subprocess.run(["icacls", str(key)], capture_output=True, text=True).stdout
        assert "Everyone" not in acl and "BUILTIN\\Users" not in acl and "Authenticated Users" not in acl
        assert "(I)" not in acl.split(str(key), 1)[1]       # no inherited entries
    else:
        assert (key.stat().st_mode & 0o777) == 0o600


def test_a_broken_ca_is_never_replaced_silently(tmp_path):
    (tmp_path / ca.CA_CERT_FILE).write_text("junk")
    with pytest.raises(certs.CertError, match="does not load"):
        ca.ensure_ca(tmp_path)
    assert (tmp_path / ca.CA_CERT_FILE).read_text() == "junk"


def test_the_server_certificate_is_issued_by_the_ca_with_every_name(tmp_path):
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW) == "issued"
    leaf = _leaf(tmp_path)
    ca_cert = ca.load_ca(tmp_path)[0]
    assert ca.is_ours(leaf, ca_cert)
    assert _sans(leaf) == set(NAMES)
    assert ipaddress.ip_address("192.168.1.19") in leaf.extensions.get_extension_for_class(
        x509.SubjectAlternativeName).value.get_values_for_type(x509.IPAddress)
    life = leaf.not_valid_after_utc - leaf.not_valid_before_utc
    assert dt.timedelta(days=360) <= life <= dt.timedelta(days=398)
    assert not leaf.extensions.get_extension_for_class(x509.BasicConstraints).value.ca
    chain = certs.load_chain((tmp_path / certs.CERT_FILE).read_bytes())
    assert len(chain) == 2 and chain[1] == ca_cert                 # the whole chain is sent
    certs.check_pair((tmp_path / certs.CERT_FILE).read_bytes(), (tmp_path / certs.KEY_FILE).read_bytes(), now=NOW)


def test_server_names_cover_this_computer(monkeypatch):
    monkeypatch.setattr(link, "lan_ipv4", lambda: ["192.168.1.19", "10.0.0.5"])
    monkeypatch.setattr(ca.socket, "gethostname", lambda: "Signs-PC")
    assert ca.server_names() == ["signs-pc", "signs-pc.local", "192.168.1.19", "10.0.0.5", "localhost", "127.0.0.1"]
    monkeypatch.setattr(ca.socket, "gethostname", lambda: "BAD_NAME")
    assert ca.server_names()[0] == "192.168.1.19"                   # an invalid host name is left out


def test_renewal_only_when_due_or_a_name_is_missing(tmp_path):
    ca.ensure_server_certificate(tmp_path, NAMES, NOW)
    first = (tmp_path / certs.CERT_FILE).read_bytes()
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW + dt.timedelta(days=300)) == "kept"
    assert ca.ensure_server_certificate(tmp_path, NAMES[:3], NOW) == "kept"      # a name that went away: kept
    assert (tmp_path / certs.CERT_FILE).read_bytes() == first

    # A new IP address: renewed, and the old names stay (an adapter that is away comes back without a renewal).
    assert ca.ensure_server_certificate(tmp_path, NAMES[:2] + ["192.168.1.77", "localhost"], NOW) == "renewed"
    assert _sans(_leaf(tmp_path)) == set(NAMES) | {"192.168.1.77"}
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW) == "kept"

    # Fewer than 30 days left: renewed with the current names only.
    later = _leaf(tmp_path).not_valid_after_utc - dt.timedelta(days=29)
    assert ca.renewal_reason(_leaf(tmp_path), NAMES, later) == "expires"
    assert ca.ensure_server_certificate(tmp_path, NAMES, later) == "renewed"
    assert _sans(_leaf(tmp_path)) == set(NAMES)
    assert _leaf(tmp_path).not_valid_after_utc > later + dt.timedelta(days=300)


def test_an_imported_certificate_wins(tmp_path):
    from tests.test_https import _issued

    leaf, key, chain_ca = _issued(cn="signs.example.com")
    chain, k, _ = certs.check_pair(leaf + chain_ca, key)
    certs.store(tmp_path, chain, k)
    before = (tmp_path / certs.CERT_FILE).read_bytes()
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW) == "other"
    assert (tmp_path / ca.CA_CERT_FILE).is_file()                  # the CA is made anyway
    assert (tmp_path / certs.CERT_FILE).read_bytes() == before
    # An older self-signed leaf (screens pinned it) also wins, even when it is about to expire.
    certs.store(tmp_path, *certs.check_pair(*certs.make_self_signed(["signs-pc"], days=10))[:2])
    pinned = (tmp_path / certs.CERT_FILE).read_bytes()
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW) == "other"
    assert (tmp_path / certs.CERT_FILE).read_bytes() == pinned
    # The admin's switch replaces it.
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW, replace=True) == "issued"
    assert ca.is_ours(_leaf(tmp_path), ca.load_ca(tmp_path)[0])


def test_the_fingerprint_forms():
    info_hex = "AB12CD34EF567890" + "0" * 48
    assert ca.short_fingerprint(info_hex) == "AB12 CD34 EF56 7890"


def test_the_renewed_certificate_is_served_without_a_restart(tmp_path):
    from flask import Flask
    from tests.test_webserver import running

    app = Flask(__name__)
    app.get("/ping")(lambda: "pong")
    ca.ensure_server_certificate(tmp_path, ["localhost", "127.0.0.1"])
    tls = webserver.TLSAdapter(tmp_path / certs.CERT_FILE, tmp_path / certs.KEY_FILE)
    trusted = ssl.create_default_context(cafile=str(tmp_path / ca.CA_CERT_FILE))   # trusts the CA, not one certificate

    def fetch(port):
        conn = http.client.HTTPSConnection("localhost", port, context=trusted, timeout=10)
        conn.request("GET", "/ping")
        assert conn.getresponse().read() == b"pong"
        der = conn.sock.getpeercert(binary_form=True)
        conn.close()
        return der

    with running(app, tls) as port:
        old = fetch(port)
        assert ca.ensure_server_certificate(tmp_path, ["localhost", "127.0.0.1", "signs.lan"]) == "renewed"
        assert webserver.reload_all() >= 1
        new = fetch(port)                   # still trusted through the CA
        assert new != old and x509.load_der_x509_certificate(new) == _leaf(tmp_path)


def test_renew_job_renews_and_skips_installs_without_a_ca(configured, tmp_path, monkeypatch):
    folder = tmp_path / "tls"
    configured.config["TLS_DIR"] = str(folder)
    monkeypatch.setattr(ca, "server_names", lambda: NAMES)
    with configured.app_context():
        assert ca.renew_job() == "no CA" and not folder.exists()
        ca.ensure_server_certificate(folder, NAMES[:2])
        assert ca.renew_job() == "renewed"            # a new address showed up
        assert ca.renew_job() == "kept"


# --- /ca.crt and System > HTTPS --------------------------------------------------------

@pytest.fixture
def with_ca(configured, tmp_path):
    folder = tmp_path / "tls"
    configured.config["TLS_DIR"] = str(folder)
    ca.ensure_server_certificate(folder, NAMES)
    return folder


def test_ca_crt_is_public_pem_and_never_the_key(with_ca, client):
    resp = client.get("/ca.crt")
    assert resp.status_code == 200 and resp.data == (with_ca / ca.CA_CERT_FILE).read_bytes()
    assert resp.data.startswith(b"-----BEGIN CERTIFICATE-----") and b"PRIVATE" not in resp.data
    assert resp.mimetype == "application/x-x509-ca-cert"


def test_ca_crt_before_setup_and_on_both_listeners(app, tmp_path):
    from aisignx import listeners

    folder = tmp_path / "tls"
    app.config["TLS_DIR"] = str(folder)
    ca.ensure_ca(folder)
    assert app.test_client().get("/ca.crt").status_code == 200   # no admin yet: not sent to the wizard
    listeners.configure(app, 5000, 8443)
    inner = app.wsgi_app
    for role in ("http", "https"):
        app.wsgi_app = listeners.tag(inner, role, 8443, True)
        assert app.test_client().get("/ca.crt", environ_base={"REMOTE_ADDR": "192.168.1.30"}).status_code == 200


def test_ca_crt_404_without_a_ca(configured, client, tmp_path):
    configured.config["TLS_DIR"] = str(tmp_path / "none")
    assert client.get("/ca.crt").status_code == 404


def test_the_page_shows_the_fingerprint_the_button_and_the_commands(with_ca, admin_client, configured, monkeypatch):
    configured.config["LISTENERS"] = {"http_port": 5000, "https_port": 8443, "restricted_http": True}
    monkeypatch.setattr(link, "lan_ipv4", lambda: ["192.168.1.19"])   # the admin is on localhost: the LAN address
    info = ca.ca_info(with_ca)
    html = admin_client.get("/admin/https/").get_data(as_text=True)
    assert info["fingerprint_text"] in html and info["short"] in html
    assert 'href="/ca.crt"' in html and "Download certificate" in html
    assert "Cert:\\LocalMachine\\Root" in html and "Import-Certificate" in html
    assert "http://192.168.1.19:5000/ca.crt" in html and info["fingerprint"] in html
    assert "update-ca-certificates" in html
    assert "renewed by itself" in html and "Use this server's CA" not in html


def test_use_ca_switches_from_an_imported_certificate(with_ca, admin_client):
    certs.store(with_ca, *certs.check_pair(*certs.make_self_signed(["old-pin"]))[:2])
    html = admin_client.get("/admin/https/").get_data(as_text=True)
    assert "stays in use" in html and "Use this server's CA" in html
    resp = admin_client.post("/admin/https/use-ca", data={"names": "signs.example.lan"})
    assert resp.status_code == 302
    leaf = _leaf(with_ca)
    assert ca.is_ours(leaf, ca.load_ca(with_ca)[0]) and "signs.example.lan" in _sans(leaf)
    assert admin_client.post("/admin/https/use-ca", data={"names": "bad name!"}).status_code == 400


def test_use_ca_is_admin_only(with_ca, configured, client):
    from tests.conftest import login, make_user

    make_user(configured, "ed", "editor")
    login(client, "ed")
    assert client.post("/admin/https/use-ca").status_code in (302, 403)
    assert ca.is_ours(_leaf(with_ca), ca.load_ca(with_ca)[0])


def test_cli_use_ca_and_status(configured, tmp_path, monkeypatch):
    folder = tmp_path / "tls"
    configured.config["TLS_DIR"] = str(folder)
    monkeypatch.setattr(ca, "server_names", lambda: NAMES)
    runner = configured.test_cli_runner()
    result = runner.invoke(args=["https", "use-ca", "--name", "signs.example.lan"])
    assert result.exit_code == 0, result.output
    assert "CA SHA-256 fingerprint" in result.output and "signs.example.lan" in _sans(_leaf(folder))
    status = runner.invoke(args=["https", "status"]).output
    assert ca.ca_info(folder)["short"] in status


def test_the_windows_trust_command_checks_the_fingerprint(with_ca, configured):
    """The PowerShell one-liner's fingerprint check (GetCertHashString) agrees with ours. Windows only."""
    if os.name != "nt":
        pytest.skip("Windows PowerShell")
    fp = ca.ca_info(with_ca)["fingerprint"]
    script = (f"(New-Object Security.Cryptography.X509Certificates.X509Certificate2 '{with_ca / ca.CA_CERT_FILE}')"
              ".GetCertHashString('SHA256')")
    out = subprocess.run(["powershell", "-NoProfile", "-NonInteractive", "-Command", script],
                         capture_output=True, text=True, timeout=60).stdout.strip()
    assert out == fp
