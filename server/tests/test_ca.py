"""This server's own CA (aisignx/https/ca.py): creation, issuing, renewal, live reload, /ca.crt and System > HTTPS."""
import datetime as dt
import http.client
import ipaddress
import os
import ssl
import subprocess
from pathlib import Path

import pytest
from cryptography import x509
from cryptography.hazmat.primitives.asymmetric import ec

from aisignx import webserver
from aisignx.https import ca, certs
from aisignx.setup import link

NAMES = ["signs-pc", "signs-pc.local", "192.168.1.19", "localhost", "127.0.0.1"]
NOW = dt.datetime(2026, 11, 28, tzinfo=dt.timezone.utc)


@pytest.fixture(autouse=True)
def _host_is_signs_pc(monkeypatch):
    """The CA may vouch for this computer's host name: make that the name in NAMES."""
    monkeypatch.setattr(ca.socket, "gethostname", lambda: "Signs-PC")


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


@pytest.mark.parametrize("open_to_users", [False, True])
def test_the_ca_key_is_private(tmp_path, open_to_users):
    if os.name == "nt" and open_to_users:   # a folder every user may read: the key gets its own list
        subprocess.run(["icacls", str(tmp_path), "/grant", "*S-1-5-32-545:(OI)(CI)R"], capture_output=True, check=True)
    ca.ensure_ca(tmp_path)
    key = tmp_path / ca.CA_KEY_FILE
    if os.name == "nt":
        acl = subprocess.run(["icacls", str(key)], capture_output=True, text=True).stdout
        assert "Everyone" not in acl and "BUILTIN\\Users" not in acl and "Authenticated Users" not in acl
        if open_to_users:
            assert "(I)" not in acl.split(str(key), 1)[1]   # no inherited entries
            assert "LOCAL SERVICE" in acl or "S-1-5-19" in acl   # the installed server's account still reads it
        assert key.read_bytes().startswith(b"-----BEGIN")
    elif open_to_users:
        pytest.skip("Windows access lists")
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

    # Fewer than 30 days left: renewed, and the extra address it had stays (an admin issued it on purpose).
    later = _leaf(tmp_path).not_valid_after_utc - dt.timedelta(days=29)
    assert ca.renewal_reason(_leaf(tmp_path), NAMES, later) == "expires"
    assert ca.ensure_server_certificate(tmp_path, NAMES, later) == "renewed"
    assert _sans(_leaf(tmp_path)) == set(NAMES) | {"192.168.1.77"}
    assert _leaf(tmp_path).not_valid_after_utc > later + dt.timedelta(days=300)


@pytest.mark.parametrize("files", [{"server.crt": b"junk", "server.key": b"key"}, {"server.crt": b"junk"},
                                   {"server.key": b"a new key, its certificate not written yet"}])
def test_an_unreadable_certificate_is_left_alone(tmp_path, files, caplog):
    """A bought certificate the server cannot read right now (permissions, half written) is never overwritten."""
    for name, data in files.items():
        (tmp_path / name).write_bytes(data)
    with caplog.at_level("WARNING", logger="aisignx.https"):
        assert ca.ensure_server_certificate(tmp_path, NAMES, NOW) == "unreadable"
    assert "cannot be read" in caplog.text
    for name, data in files.items():
        assert (tmp_path / name).read_bytes() == data
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW, replace=True) == "issued"   # the admin's switch


def test_ours_without_its_key_is_issued_again(tmp_path):
    ca.ensure_server_certificate(tmp_path, NAMES + ["signs.example.lan"], NOW)
    (tmp_path / certs.KEY_FILE).unlink()
    assert ca.ensure_server_certificate(tmp_path, NAMES, NOW) == "renewed"
    assert "signs.example.lan" in _sans(_leaf(tmp_path)) and (tmp_path / certs.KEY_FILE).is_file()


def test_required_names_use_the_outgoing_interface_only(monkeypatch):
    monkeypatch.setattr(ca.socket, "gethostname", lambda: "Signs-PC")
    monkeypatch.setattr(link, "outgoing_ipv4", lambda: "192.168.1.19")
    monkeypatch.setattr(link, "lan_ipv4", lambda: ["192.168.1.19", "172.20.16.1", "192.168.137.1"])
    assert ca.required_names() == ["signs-pc", "signs-pc.local", "192.168.1.19", "localhost", "127.0.0.1"]
    assert "172.20.16.1" in ca.server_names()
    monkeypatch.setattr(link, "outgoing_ipv4", lambda: None)          # no network at all
    assert ca.required_names() == ["signs-pc", "signs-pc.local", "localhost", "127.0.0.1"]


def test_a_virtual_adapter_address_never_renews(tmp_path, monkeypatch):
    """Hyper-V, WSL or a hotspot gets a new address at every boot: no new certificate for that."""
    required = ["signs-pc", "signs-pc.local", "192.168.1.19", "localhost", "127.0.0.1"]
    monkeypatch.setattr(ca, "required_names", lambda: required)
    monkeypatch.setattr(ca, "server_names", lambda: required[:3] + ["172.20.16.1"] + required[3:])
    assert ca.ensure_server_certificate(tmp_path, now=NOW) == "issued"
    first = (tmp_path / certs.CERT_FILE).read_bytes()
    assert "172.20.16.1" in _sans(_leaf(tmp_path))
    assert ca.missing_names(tmp_path, NOW) == []
    # Next boot: the virtual adapter has another address. Kept, and listed for System > HTTPS.
    monkeypatch.setattr(ca, "server_names", lambda: required[:3] + ["172.25.48.1"] + required[3:])
    assert ca.ensure_server_certificate(tmp_path, now=NOW) == "kept"
    assert (tmp_path / certs.CERT_FILE).read_bytes() == first
    assert ca.missing_names(tmp_path, NOW) == ["172.25.48.1"]
    # The main address changes (a new DHCP lease): renewed, and the names it had stay.
    required[2] = "192.168.1.50"
    assert ca.ensure_server_certificate(tmp_path, now=NOW) == "renewed"
    assert {"192.168.1.50", "192.168.1.19", "172.20.16.1", "172.25.48.1"} <= _sans(_leaf(tmp_path))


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
    monkeypatch.setattr(ca, "required_names", lambda: NAMES)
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
    assert "Cert:\\LocalMachine\\Root" in html and "X509Store" in html and "Import-Certificate" not in html
    assert "http://192.168.1.19:5000/ca.crt" in html and info["fingerprint"] in html
    assert "update-ca-certificates" in html
    assert "renewed by itself" in html and "Use this server's CA" not in html


def test_the_page_lists_addresses_the_certificate_lacks(with_ca, admin_client, monkeypatch):
    monkeypatch.setattr(ca, "server_names", lambda: NAMES + ["172.20.16.1"])
    html = admin_client.get("/admin/https/").get_data(as_text=True)
    assert 'id="ca-missing"' in html and "172.20.16.1" in html and "Issue again with these addresses" in html
    assert admin_client.post("/admin/https/use-ca", data={}).status_code == 302
    assert "172.20.16.1" in _sans(_leaf(with_ca))
    assert 'id="ca-missing"' not in admin_client.get("/admin/https/").get_data(as_text=True)


def test_use_ca_keeps_an_extra_name_of_our_own_certificate(with_ca, configured, monkeypatch):
    monkeypatch.setattr(ca, "server_names", lambda: NAMES)
    ca.ensure_server_certificate(with_ca, NAMES + ["signs.example.lan"], replace=True)
    assert "signs.example.lan" in ca.names_for_reissue(with_ca, [])


OLD20 = NAMES + [f"192.168.5.{i}" for i in range(1, 16)]          # a certificate of ours that is full


def test_reissue_puts_the_asked_names_before_old_ones(with_ca, configured, monkeypatch):
    """20 names already in the certificate: the admin's extra names come right after the required ones, and the
    old names are the ones cut at MAX_NAMES."""
    assert len(OLD20) == ca.MAX_NAMES
    monkeypatch.setattr(ca, "server_names", lambda: NAMES)
    monkeypatch.setattr(ca, "required_names", lambda: NAMES)
    ca.ensure_server_certificate(with_ca, OLD20, replace=True)
    assert _sans(_leaf(with_ca)) == set(OLD20)
    extra = ["screens.lan", "10.0.0.7"]
    names = ca.names_for_reissue(with_ca, extra)
    assert names[:len(NAMES) + 2] == NAMES + extra
    ca.ensure_server_certificate(with_ca, names, replace=True)
    got = _sans(_leaf(with_ca))
    assert len(got) == ca.MAX_NAMES and set(NAMES + extra) <= got
    assert {"192.168.5.14", "192.168.5.15"}.isdisjoint(got)        # the last old names gave way


def test_reissue_refuses_extra_names_that_do_not_fit(with_ca, configured, monkeypatch):
    monkeypatch.setattr(ca, "server_names", lambda: NAMES)
    monkeypatch.setattr(ca, "required_names", lambda: NAMES)
    ca.ensure_server_certificate(with_ca, OLD20, replace=True)
    extra = [f"10.0.1.{i}" for i in range(1, ca.MAX_NAMES - len(NAMES) + 2)]     # one too many
    with pytest.raises(certs.CertError, match="Too many names"):
        ca.names_for_reissue(with_ca, extra)
    assert ca.names_for_reissue(with_ca, extra[:-1])[:ca.MAX_NAMES] == NAMES + extra[:-1]


def test_use_ca_route_keeps_the_asked_name_in_a_full_certificate(with_ca, admin_client, monkeypatch):
    monkeypatch.setattr(ca, "server_names", lambda: NAMES)
    monkeypatch.setattr(ca, "required_names", lambda: NAMES)
    ca.ensure_server_certificate(with_ca, OLD20, replace=True)
    assert admin_client.post("/admin/https/use-ca", data={"names": "screens.lan"}).status_code == 302
    assert "screens.lan" in _sans(_leaf(with_ca)) and len(_sans(_leaf(with_ca))) == ca.MAX_NAMES
    many = ",".join(f"10.0.1.{i}" for i in range(1, 20))
    resp = admin_client.post("/admin/https/use-ca", data={"names": many})
    assert resp.status_code == 400 and "Too many names" in resp.get_data(as_text=True)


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


def test_the_linux_trust_command_uses_a_private_temp_file(with_ca, configured):
    import shutil

    from aisignx.https import service
    with configured.test_request_context("/", base_url="http://192.168.1.19:5000"):
        configured.config["LISTENERS"] = {"http_port": 5000, "https_port": 8443, "restricted_http": True}
        cmd = service.trust_commands(ca.ca_info(with_ca))["linux"]
    assert cmd.startswith("d=$(mktemp -d) && ") and "/tmp/" not in cmd
    assert 'sudo install -m 644 "$d/one.crt" /usr/local/share/ca-certificates/aisignx-ca.crt' in cmd
    assert 'install -m 644 "$d/ca.crt"' not in cmd                # never the downloaded file itself
    assert cmd.index('openssl x509 -in "$d/one.crt" -noout') < cmd.index('sudo install') and cmd.endswith('rm -rf "$d"')
    bash = _bash()
    if bash:
        assert subprocess.run([bash, "-n", "-c", cmd], capture_output=True, timeout=30).returncode == 0


def _bash():
    import shutil

    bash = shutil.which("bash")
    return bash if bash and "system32" not in bash.lower() else None     # not the WSL launcher


def _run_linux_trust(with_ca, configured, tmp_path, served: bytes):
    """Run the Linux one-liner with curl reading a local file and a fake sudo that records what it installs."""
    bash = _bash()
    if not bash or subprocess.run([bash, "-c", "command -v openssl && command -v curl && command -v mktemp"],
                                  capture_output=True, timeout=30).returncode:
        pytest.skip("bash, openssl, curl and mktemp")
    from aisignx.https import service
    src = tmp_path / "served.crt"
    src.write_bytes(served)
    fake = tmp_path / "bin"
    fake.mkdir()
    (fake / "sudo").write_bytes(b'#!/bin/sh\nif [ "$1" = install ]; then cat "$4" > "$SUDO_LOG"; fi\nexit 0\n')
    log = tmp_path / "installed.crt"
    with configured.test_request_context("/"):
        cmd = service.trust_commands(ca.ca_info(with_ca))["linux"]
    url = cmd.split("curl -fsS ", 1)[1].split(" ", 1)[0]
    cmd = cmd.replace(url, "file:///" + src.as_posix().lstrip("/"))
    fake_dir = fake.as_posix()
    script = (f'P="$(cygpath -u "{fake_dir}" 2>/dev/null || echo "{fake_dir}")"; chmod +x "$P/sudo"; '
              f'export PATH="$P:$PATH"; {cmd}')
    out = subprocess.run([bash, "-c", script], capture_output=True, text=True, timeout=60,
                         env=dict(os.environ, SUDO_LOG=log.as_posix()))
    return out, (log.read_bytes() if log.exists() else None)


def test_the_linux_trust_command_installs_exactly_the_checked_certificate(with_ca, configured, tmp_path):
    good = (with_ca / ca.CA_CERT_FILE).read_bytes()
    out, installed = _run_linux_trust(with_ca, configured, tmp_path, good)
    assert installed is not None, out.stdout + out.stderr
    assert x509.load_pem_x509_certificates(installed) == [ca.load_ca(with_ca)[0]]


def test_the_linux_trust_command_refuses_a_second_certificate(with_ca, configured, tmp_path):
    """The first certificate has the right fingerprint; a second CA rides along in the same file: refused."""
    other, _ = ca.make_ca("intruder")
    from cryptography.hazmat.primitives import serialization
    two = (with_ca / ca.CA_CERT_FILE).read_bytes() + other.public_bytes(serialization.Encoding.PEM)
    out, installed = _run_linux_trust(with_ca, configured, tmp_path, two)
    assert installed is None and "Not installed" in out.stdout


def test_the_windows_trust_command_adds_the_checked_object(with_ca, configured):
    from aisignx.https import service
    with configured.test_request_context("/"):
        cmd = service.trust_commands(ca.ca_info(with_ca))["windows"]
    assert "Import-Certificate" not in cmd and "$s.Add($c)" in cmd
    assert cmd.index("GetCertHashString('SHA256')") < cmd.index("$s.Add($c)")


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


# --- name constraints: the CA may vouch only for local names and private addresses ---------------

def _forged_leaf(ca_cert, ca_key, name):
    """A leaf signed by the CA key without going through ca.issue() (what a stolen key could make)."""
    from cryptography.hazmat.primitives import hashes
    from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

    key = ec.generate_private_key(ec.SECP256R1())
    return (x509.CertificateBuilder()
            .subject_name(x509.Name([x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AiSignX")]))
            .issuer_name(ca_cert.subject).public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(NOW - dt.timedelta(days=1)).not_valid_after(NOW + dt.timedelta(days=30))
            .add_extension(certs._san([name]), critical=False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_cert.public_key()), critical=False)
            .sign(ca_key, hashes.SHA256()))


def test_a_new_ca_is_limited_to_local_names(configured, tmp_path):
    configured.config["TLS_NAMES"] = ["signs.example.com", "203.0.113.9"]
    configured.config["CA_DOMAINS"] = ["corp.example.net"]
    with configured.app_context():
        cert, _, _ = ca.ensure_ca(tmp_path, NOW)
    ext = cert.extensions.get_extension_for_class(x509.NameConstraints)
    assert ext.critical and ext.value.excluded_subtrees is None
    permitted = ext.value.permitted_subtrees
    # DNS subtrees only: BoringSSL (Electron) refuses any iPAddress subtree (tools/check-ca-compat.py).
    assert all(isinstance(g, x509.DNSName) for g in permitted)
    dns = {g.value for g in permitted if isinstance(g, x509.DNSName)}
    assert set(ca.LOCAL_DOMAINS) <= dns and {"signs-pc", "signs.example.com", "corp.example.net"} <= dns
    assert "203.0.113.9" not in dns and ca.ca_info(tmp_path)["limited"]


@pytest.mark.parametrize("name", ["www.example.com", "8.8.8.8", "203.0.113.9", "2001:db8::1", "localhost.example.com"])
def test_the_ca_refuses_a_name_outside(tmp_path, name):
    ca_cert, ca_key, _ = ca.ensure_ca(tmp_path, NOW)
    with pytest.raises(certs.CertError, match="AISIGNX_CA_DOMAINS"):
        ca.issue(ca_cert, ca_key, ["signs-pc.local", name], NOW)


@pytest.mark.parametrize("name", ["signs-pc", "signs-pc.local", "screens.lan", "box.home.arpa", "localhost",
                                  "10.1.2.3", "172.31.0.1", "192.168.1.19", "127.0.0.1", "169.254.3.4",
                                  "100.64.0.9", "fd12::1", "fe80::1", "::1", "*.signs.lan"])
def test_the_ca_issues_local_names(tmp_path, name):
    ca_cert, ca_key, _ = ca.ensure_ca(tmp_path, NOW)
    ca.issue(ca_cert, ca_key, [name], NOW)


def test_path_validation_rejects_a_forged_public_name(tmp_path):
    """Even a leaf signed with the CA key (made outside ca.issue) is not valid for a public name or address."""
    verification = pytest.importorskip("cryptography.x509.verification")
    ca_cert, ca_key, _ = ca.ensure_ca(tmp_path, NOW)
    store = verification.Store([ca_cert])

    def check(name):
        try:
            subject = x509.IPAddress(ipaddress.ip_address(name))
        except ValueError:
            subject = x509.DNSName(name)
        verifier = verification.PolicyBuilder().store(store).time(NOW).build_server_verifier(subject)
        verifier.verify(_forged_leaf(ca_cert, ca_key, name), [])

    check("signs-pc.local")
    check("192.168.1.19")
    with pytest.raises(verification.VerificationError):
        check("www.example.com")
    check("8.8.8.8")        # no iPAddress subtrees (BoringSSL refuses them): only issue() limits addresses


def _forged_leaf_with_key(ca_cert, ca_key, name):
    from cryptography.hazmat.primitives import hashes
    from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

    key = ec.generate_private_key(ec.SECP256R1())
    now = dt.datetime.now(dt.timezone.utc)
    leaf = (x509.CertificateBuilder()
            .subject_name(x509.Name([x509.NameAttribute(NameOID.ORGANIZATION_NAME, "AiSignX")]))
            .issuer_name(ca_cert.subject).public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - dt.timedelta(days=1)).not_valid_after(now + dt.timedelta(days=30))
            .add_extension(certs._san([name]), critical=False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_cert.public_key()), critical=False)
            .sign(ca_key, hashes.SHA256()))
    return leaf, key


def _openssl_accepts(tmp_path, ca_cert, ca_key, name) -> bool:
    """A real TLS handshake through Python's ssl module (OpenSSL) against a leaf signed with the CA key."""
    import socket
    import threading

    from cryptography.hazmat.primitives import serialization

    leaf, key = _forged_leaf_with_key(ca_cert, ca_key, name)
    pem = tmp_path / f"leaf-{abs(hash(name))}.pem"
    pem.write_bytes(leaf.public_bytes(serialization.Encoding.PEM) + key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    server_ctx.load_cert_chain(str(pem))
    listener = socket.create_server(("127.0.0.1", 0))
    port = listener.getsockname()[1]

    def serve():
        conn, _ = listener.accept()
        try:
            server_ctx.wrap_socket(conn, server_side=True).close()
        except (OSError, ssl.SSLError):
            conn.close()

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    client = ssl.create_default_context(cadata=ca_cert.public_bytes(serialization.Encoding.PEM).decode())
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=10) as raw:
            with client.wrap_socket(raw, server_hostname=name):    # an IP address is checked as one
                return True
    except ssl.SSLCertVerificationError:
        return False
    finally:
        t.join(timeout=10)
        listener.close()


def test_openssl_rejects_a_forged_public_name(tmp_path):
    """OpenSSL refuses a leaf for a public DNS name even when it is signed with the CA key. Addresses are not
    limited by the CA (DNS subtrees only, so BoringSSL accepts it): a forged public address passes."""
    ca_cert, ca_key, _ = ca.ensure_ca(tmp_path)
    assert _openssl_accepts(tmp_path, ca_cert, ca_key, "signs-pc.local")
    assert not _openssl_accepts(tmp_path, ca_cert, ca_key, "www.example.com")
    assert _openssl_accepts(tmp_path, ca_cert, ca_key, "192.168.1.19")
    assert _openssl_accepts(tmp_path, ca_cert, ca_key, "8.8.8.8")


def test_the_ca_form_passes_electron(tmp_path):
    """The real Electron runtime (BoringSSL) accepts a leaf with an IP address under a new CA. Skipped without
    clients/electron-client/node_modules (tools/check-ca-compat.py runs the full matrix)."""
    import importlib.util

    root = Path(__file__).resolve().parents[2]
    exe = root / "clients" / "electron-client" / "node_modules" / "electron" / "dist" / "electron.exe"
    if not exe.exists():
        pytest.skip("no Electron runtime")
    spec = importlib.util.spec_from_file_location("check_ca_compat", root / "tools" / "check-ca-compat.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    from cryptography.hazmat.primitives import serialization
    ca_cert, ca_key, _ = ca.ensure_ca(tmp_path)
    leaf, key = mod.make_leaf(ca_cert, ca_key, ["signs-pc.local", "192.168.1.19", "localhost"])
    chain, keyf, caf, js = tmp_path / "c.pem", tmp_path / "k.pem", tmp_path / "ca.pem", tmp_path / "c.js"
    chain.write_bytes(mod.pem(leaf) + mod.pem(ca_cert))
    keyf.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                       serialization.NoEncryption()))
    caf.write_bytes(mod.pem(ca_cert))
    js.write_text(mod.ELECTRON_JS)
    srv = mod.TLSServer(chain, keyf)
    try:
        assert mod.check_electron(str(exe), srv.port, caf, "192.168.1.19", js) == ("ok", "")
    finally:
        srv.close()


def test_automatic_names_outside_the_ca_are_left_out(tmp_path, monkeypatch, caplog):
    """A public address on this computer, or a DNS name set after the CA was made, never stops a renewal."""
    names = NAMES + ["203.0.113.9", "signs.example.com"]
    monkeypatch.setattr(ca, "server_names", lambda: names)
    monkeypatch.setattr(ca, "required_names", lambda: names)
    with caplog.at_level("WARNING", logger="aisignx.https"):
        assert ca.ensure_server_certificate(tmp_path, now=NOW) == "issued"
    assert "203.0.113.9" in caplog.text and "AISIGNX_CA_DOMAINS" in caplog.text
    assert _sans(_leaf(tmp_path)) == set(NAMES)
    assert ca.ensure_server_certificate(tmp_path, now=NOW) == "kept"          # no renewal loop
    assert ca.missing_names(tmp_path, NOW) == []


def test_use_ca_refuses_a_public_name(with_ca, admin_client):
    resp = admin_client.post("/admin/https/use-ca", data={"names": "www.example.com"})
    assert resp.status_code == 400 and "AISIGNX_CA_DOMAINS" in resp.get_data(as_text=True)
    assert "www.example.com" not in _sans(_leaf(with_ca))


def test_use_ca_on_a_new_install_may_name_a_domain(configured, tmp_path, monkeypatch):
    """`https use-ca --name` before there is a CA: the new CA may vouch for that name."""
    folder = tmp_path / "tls"
    configured.config["TLS_DIR"] = str(folder)
    monkeypatch.setattr(ca, "server_names", lambda: NAMES)
    result = configured.test_cli_runner().invoke(args=["https", "use-ca", "--name", "signs.example.com"])
    assert result.exit_code == 0, result.output
    assert "signs.example.com" in _sans(_leaf(folder))
    again = configured.test_cli_runner().invoke(args=["https", "use-ca", "--name", "other.example.org"])
    assert again.exit_code != 0 and "AISIGNX_CA_DOMAINS" in again.output


def test_an_older_ca_without_constraints_keeps_working(tmp_path):
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.x509.oid import NameOID

    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "AiSignX old CA")])
    old = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
           .serial_number(x509.random_serial_number()).not_valid_before(NOW - dt.timedelta(days=1))
           .not_valid_after(NOW + dt.timedelta(days=3650))
           .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
           .sign(key, hashes.SHA256()))
    (tmp_path / ca.CA_KEY_FILE).write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                                              serialization.NoEncryption()))
    (tmp_path / ca.CA_CERT_FILE).write_bytes(old.public_bytes(serialization.Encoding.PEM))
    assert ca.ensure_server_certificate(tmp_path, NAMES + ["signs.example.com"], NOW) == "issued"
    assert "signs.example.com" in _sans(_leaf(tmp_path)) and not ca.ca_info(tmp_path)["limited"]
