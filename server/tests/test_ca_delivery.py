"""Step 8b: the server's HTTPS address and CA fingerprint reach new devices (QR, install link, set-up scripts), the app
download uses a checked public HTTPS copy, paired apps get the CA in the manifest, and restricted HTTP lets a trusted
proxy's HTTPS through (Docker with Caddy)."""
import hashlib
import io
import json
import re
import shutil
import subprocess
import urllib.error
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import serialization

from aisignx.downloads import mirror
from aisignx.extensions import db
from aisignx.models import Display, Download, Setting
from aisignx.provision import service, trust, tvscript, winscript

from .conftest import bearer, login, make_user
from .test_provision import _download
from .test_provision_windows import _form as _win_form
from .test_provision_windows import _upload_all

HTTPS = "https://localhost:8443"
LAN = "192.168.1.50"
PUBLIC = "https://github.com/linuxr123/aisignx/releases/download/v3.0.13/AiSignX-Player.apk"
K = "android.app.extra.PROVISIONING_"


@pytest.fixture
def admin(app, configured):
    make_user(app, "boss", "admin")
    c = app.test_client()
    login(c, "boss")
    return c


@pytest.fixture(autouse=True)
def _own_tls_dir(app, tmp_path):
    """Never the real server/tls folder (the default TLS_DIR is next to the instance folder)."""
    app.config["TLS_DIR"] = str(tmp_path / "tls")


@pytest.fixture
def ca_sha(app, monkeypatch):
    """This server's CA and certificate, the built-in listeners (8443 and restricted 5000) and a fixed LAN address."""
    from aisignx.https import ca
    from aisignx.setup import link

    monkeypatch.setattr(link, "outgoing_ipv4", lambda: LAN)
    app.config["LISTENERS"] = {"http_port": 5000, "https_port": 8443, "restricted_http": True}
    folder = Path(app.config["TLS_DIR"])
    with app.app_context():
        ca.ensure_server_certificate(folder)
    cert = x509.load_pem_x509_certificate((folder / ca.CA_CERT_FILE).read_bytes())
    return hashlib.sha256(cert.public_bytes(serialization.Encoding.DER)).hexdigest()


def _public(app, did, url=PUBLIC):
    with app.app_context():
        row = db.session.get(Download, did)
        row.public_url = url
        db.session.commit()


def _csrf(client, path):
    return re.search(r'name="csrf_token"[^>]*value="([^"]+)"', client.get(path, base_url=HTTPS).get_data(as_text=True)).group(1)


def _post_qr(admin, **extra):
    data = {"csrf_token": _csrf(admin, "/provision/android"), "name": "Lobby tablet", "playlist": "0",
            "server_url": f"https://{LAN}:8443", "lock": "y", "manage": "y", "wifi_security": "WPA", **extra}
    return admin.post("/provision/android", data=data, base_url=HTTPS)


def _payload(monkeypatch):
    seen = {}
    real = service.qr_svg
    monkeypatch.setattr(service, "qr_svg", lambda p: seen.setdefault("p", p) and real(p))
    return seen


# --- the Android QR code ------------------------------------------------------------------------

def test_qr_carries_https_address_ca_fingerprint_and_the_public_download(app, admin, ca_sha, monkeypatch):
    did, _ = _download(app)
    _public(app, did)
    seen = _payload(monkeypatch)
    page = admin.get("/provision/android", base_url=HTTPS).get_data(as_text=True)
    assert f'value="https://{LAN}:8443"' in page                       # the form starts with the HTTPS address
    r = _post_qr(admin)
    assert r.status_code == 200 and b"<svg" in r.data
    p = seen["p"]
    assert p[K + "DEVICE_ADMIN_PACKAGE_DOWNLOAD_LOCATION"] == PUBLIC          # public HTTPS, never this server's http
    extras = p[K + "ADMIN_EXTRAS_BUNDLE"]
    assert extras["server_url"] == f"https://{LAN}:8443"
    assert extras["ca_sha256"] == ca_sha and re.fullmatch(r"[0-9a-f]{64}", ca_sha)
    assert extras["ca_url"] == f"http://{LAN}:5000/ca.crt" and extras["pairing_secret"]
    assert "http://" not in json.dumps({k: v for k, v in p.items() if k != K + "ADMIN_EXTRAS_BUNDLE"})
    assert "ca_device_wide" not in extras                                   # device-wide trust is opt-in


def test_device_wide_ca_is_opt_in(app, admin, ca_sha, monkeypatch):
    """Android's verifier ignores the CA's name constraints, so the whole tablet trusts it only when ticked."""
    did, _ = _download(app)
    _public(app, did)
    page = admin.get("/provision/android", base_url=HTTPS).get_data(as_text=True)
    assert "Also trust this server in Chrome and other apps on the tablet" in page
    assert 'id="ca_device_wide" name="ca_device_wide" type="checkbox" value="y">' in page     # off by default
    seen = _payload(monkeypatch)
    assert _post_qr(admin, ca_device_wide="y").status_code == 200
    assert seen["p"][K + "ADMIN_EXTRAS_BUNDLE"]["ca_device_wide"] is True
    from aisignx.models import AuditLog
    with app.app_context():
        row = AuditLog.query.filter_by(action="display.provision").order_by(AuditLog.id.desc()).first()
        detail = json.loads(row.detail) if isinstance(row.detail, str) else row.detail
        assert detail["ca_device_wide"] is True


def test_device_wide_ca_needs_a_ca_fingerprint(app, admin, monkeypatch):
    """No CA for that address (plain http here): nothing to install, so no flag either."""
    did, _ = _download(app)
    _public(app, did)
    seen = _payload(monkeypatch)
    data = {"csrf_token": _csrf(admin, "/provision/android"), "name": "T", "playlist": "0",
            "server_url": f"http://{LAN}:5000", "lock": "y", "wifi_security": "WPA", "ca_device_wide": "y"}
    assert admin.post("/provision/android", data=data, base_url=HTTPS).status_code == 200
    extras = seen["p"][K + "ADMIN_EXTRAS_BUNDLE"]
    assert "ca_sha256" not in extras and "ca_device_wide" not in extras


def test_without_a_public_copy_the_qr_needs_the_explicit_plain_http_choice(app, admin, ca_sha, monkeypatch):
    _download(app)
    page = admin.get("/provision/android", base_url=HTTPS).get_data(as_text=True)
    assert "need a public HTTPS copy of the app" in page and "This site has no internet" in page
    assert 'id="plain_http" name="plain_http" type="checkbox" value="y">' in page      # off by default
    r = _post_qr(admin)
    assert r.status_code == 400 and b"needs a public HTTPS copy" in r.data
    with app.app_context():
        assert Display.query.count() == 0                                # nothing made
    seen = _payload(monkeypatch)
    assert _post_qr(admin, plain_http="y").status_code == 200
    loc = seen["p"][K + "DEVICE_ADMIN_PACKAGE_DOWNLOAD_LOCATION"]
    assert loc.startswith(f"http://{LAN}:5000/provision/apk/")             # the LAN copy, on the plain port
    assert seen["p"][K + "ADMIN_EXTRAS_BUNDLE"]["server_url"].startswith("https://")


def test_no_ca_fingerprint_for_an_address_the_built_in_https_does_not_serve(app, ca_sha):
    with app.test_request_context(base_url=HTTPS):
        assert trust.for_base(f"https://{LAN}:8443") == (ca_sha, f"http://{LAN}:5000/ca.crt")
        assert trust.for_base("https://signs.example.com") == (None, None)      # Caddy or nginx with its own certificate
        assert trust.for_base(f"http://{LAN}:5000") == (None, None)
    app.config["LISTENERS"] = {"http_port": None, "https_port": 8443, "restricted_http": True}
    with app.test_request_context(base_url=HTTPS):
        assert trust.for_base(f"https://{LAN}:8443") == (ca_sha, None)          # no plain port to fetch it from


def test_payload_refuses_a_bad_download_address(app):
    did, _ = _download(app)
    with app.test_request_context():
        row = db.session.get(Download, did)
        for bad in ("", "javascript:alert(1)", "ftp://x/a.apk", "https://x/a b.apk"):
            with pytest.raises(ValueError):
                service.build_payload(base_url="https://x:8443", download=row, package="com.aisignx.player",
                                      pairing_secret="s", wifi=None, timezone=None, download_url=bad)


# --- the public HTTPS copy (Downloads page) ------------------------------------------------------

class _Resp(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *a):
        self.close()


def test_public_copy_is_kept_only_when_size_and_checksum_match(app, admin, monkeypatch):
    did, data = _download(app)
    served = {"body": data}
    calls = []

    def fake_open(url, hosts):
        calls.append(url)
        return _Resp(served["body"])

    monkeypatch.setattr(mirror, "_open", fake_open)
    token = _csrf(admin, "/downloads/")

    r = admin.post(f"/downloads/{did}/public-url", data={"csrf_token": token, "public_url": PUBLIC}, follow_redirects=True)
    assert b"same size and SHA-256" in r.data and calls == [PUBLIC]
    with app.app_context():
        row = db.session.get(Download, did)
        assert row.public_url == PUBLIC and row.public_url_checked_at is not None

    for body, says in ((data[:-1] + b"X", b"different SHA-256"), (data + b"X", b"larger than this one"),
                       (data[:10], b"different file")):
        served["body"] = body
        r = admin.post(f"/downloads/{did}/public-url", data={"csrf_token": token, "public_url": PUBLIC + "?x=1"},
                       follow_redirects=True)
        assert b"Not saved" in r.data and says in r.data
    with app.app_context():
        assert db.session.get(Download, did).public_url == PUBLIC         # a refused one never replaces it

    r = admin.post(f"/downloads/{did}/public-url", data={"csrf_token": token, "public_url": ""}, follow_redirects=True)
    with app.app_context():
        assert db.session.get(Download, did).public_url is None           # empty removes it


def test_allow_list_https_only_and_redirects_checked(app, admin, monkeypatch):
    did, _ = _download(app)
    monkeypatch.setattr(mirror, "_open", lambda url, hosts: pytest.fail("must not download"))
    token = _csrf(admin, "/downloads/")
    for bad, says in (("http://github.com/o/r/releases/download/v1/a.apk", b"Only https://"),
                      ("https://evil.example.com/a.apk", b"not on the list"),
                      ("https://github.com:8443/a.apk", b"port"),
                      ("https://user@github.com/a.apk", b"user name"),
                      ("https://github.com.evil.example/a.apk", b"not on the list")):
        r = admin.post(f"/downloads/{did}/public-url", data={"csrf_token": token, "public_url": bad}, follow_redirects=True)
        assert says in r.data, bad
    with app.app_context():
        assert db.session.get(Download, did).public_url is None
        assert mirror.allowed_hosts() == list(mirror.DEFAULT_HOSTS)
        handler = mirror._Redirects(mirror.allowed_hosts())
        with pytest.raises(mirror.MirrorError):                           # a redirect off the list is refused
            handler.redirect_request(None, None, 302, "Found", {}, "https://evil.example.com/a.apk")
        with pytest.raises(mirror.MirrorError):
            handler.redirect_request(None, None, 302, "Found", {}, "http://objects.githubusercontent.com/a")

    # the list is a setting on the Downloads page
    page = admin.get("/downloads/").get_data(as_text=True)
    assert "release-assets.githubusercontent.com" in page and "Public HTTPS copies" in page
    r = admin.post("/downloads/public-url-hosts", data={"csrf_token": token, "hosts": "downloads.example.org, github.com"},
                   follow_redirects=True)
    with app.app_context():
        assert Setting.get(mirror.SETTING) == "downloads.example.org github.com"
        assert mirror.check_url("https://downloads.example.org/a.apk") == "https://downloads.example.org/a.apk"
        with pytest.raises(mirror.MirrorError):
            mirror.check_url("https://objects.githubusercontent.com/a")
    r = admin.post("/downloads/public-url-hosts", data={"csrf_token": token, "hosts": "not a/host"}, follow_redirects=True)
    assert b"Not saved" in r.data


def test_a_download_error_is_reported(app, admin, monkeypatch):
    did, _ = _download(app)

    def broken(url, hosts):
        raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)

    monkeypatch.setattr(mirror, "_open", broken)
    r = admin.post(f"/downloads/{did}/public-url", data={"csrf_token": _csrf(admin, "/downloads/"), "public_url": PUBLIC},
                   follow_redirects=True)
    assert b"answered 404" in r.data


# --- install link, phone landing page and TV script ------------------------------------------------

def test_install_link_is_https_and_offers_only_the_public_copy_by_default(app, admin, client, ca_sha):
    did, _ = _download(app)
    assert admin.post("/provision/install-link", data={"csrf_token": _csrf(admin, "/provision/android")},
                      base_url=HTTPS).status_code == 302
    page = admin.get("/provision/android", base_url=HTTPS).get_data(as_text=True)
    with app.app_context():
        code = Setting.get("install_link.code")
    assert f"https://{LAN}:8443/get/{code}" in page                       # the link is https
    assert f"{LAN}:5000/get/{code}" in page                               # and the short plain form to type
    assert "offers no download" in page
    got = client.get(f"/get/{code}", base_url=f"http://{LAN}:5000").get_data(as_text=True)
    assert "/provision/apk/" not in got and "public HTTPS copy" in got
    _public(app, did)
    got = client.get(f"/get/{code}", base_url=f"http://{LAN}:5000").get_data(as_text=True)
    assert f'href="{PUBLIC}"' in got and "/provision/apk/" not in got
    assert f"https://{LAN}:8443" in got                                   # the address to enter is https
    fp = ":".join(ca_sha.upper()[i:i + 2] for i in range(0, 64, 2))
    assert fp in got and " ".join(ca_sha.upper()[i:i + 4] for i in range(0, 16, 4)) in got


def test_phone_page_passes_the_ca_to_the_app(app, configured, client, ca_sha):
    did, _ = _download(app)
    _public(app, did)
    from aisignx.displays import pairing
    with app.app_context():
        _, secret = pairing.preapprove("Phone", None, 3600)
        db.session.commit()
        token = service.pair_token(secret, did)
    page = client.get(f"/get/p/{token}", base_url=f"https://{LAN}:8443").get_data(as_text=True)
    assert f'href="{PUBLIC}"' in page and "/provision/apk/" not in page
    href = re.search(r'href="(aisignx://pair\?[^"]+)"', page).group(1).replace("&amp;", "&")
    q = parse_qs(urlsplit(href).query)
    assert q["server"] == [f"https://{LAN}:8443"] and q["ca"] == [ca_sha] and q["secret"] == [secret]
    assert q["ca_url"] == [f"http://{LAN}:5000/ca.crt"]


def test_tv_script_passes_server_and_fingerprint_to_the_app(app, admin, client, ca_sha):
    did, data = _download(app)
    _public(app, did)
    admin.post("/provision/install-link", data={"csrf_token": _csrf(admin, "/provision/android")}, base_url=HTTPS)
    with app.app_context():
        code = Setting.get("install_link.code")
    text = client.get(f"/get/{code}/tv.ps1", base_url=HTTPS).get_data(as_text=True)
    assert f"$Server   = 'https://{LAN}:8443'" in text and f"$CaSha    = '{ca_sha}'" in text
    assert f"$ApkUrl   = '{PUBLIC}'" in text and hashlib.sha256(data).hexdigest() in text
    assert tvscript.EXTRA_CA_SHA256 in text and "@extras" in text and "@@" not in text
    with pytest.raises(ValueError):
        tvscript.build(server="https://x:8443", apk_url=PUBLIC, apk_sha256="a" * 64, package="com.aisignx.player",
                       version="1", ca_sha256="ABC")


# --- the Windows set-up script --------------------------------------------------------------------

def test_windows_script_checks_the_ca_fingerprint_before_it_imports_it(app, admin, ca_sha):
    _upload_all(app)
    token = _csrf(admin, "/provision/windows")
    r = admin.post("/provision/windows", data=_win_form(token, server_url=f"https://{LAN}:8443"), base_url=HTTPS)
    assert r.status_code == 200 and "attachment" in r.headers["Content-Disposition"]
    text = r.get_data(as_text=True)
    assert f"$CaUrl        = 'http://{LAN}:5000/ca.crt'" in text and f"$CaSha        = '{ca_sha}'" in text
    assert f"$PlayerUrl    = 'https://{LAN}:8443/provision/file/" in text   # everything else is https
    check = text.index("if ($got -ne $CaSha) { Fail")
    add = text.index("$store.Add($ca)")
    assert text.index("$got = Get-Sha256Hex $ca.RawData") < check < add       # checked, then the same object is added
    assert "'Root', 'LocalMachine'" in text
    assert text.index("Install-ServerCa)") < text.index("Get-Verified $PlayerUrl")   # the CA comes first
    assert "$setup['caSha256'] = $CaSha" in text
    ps = shutil.which("powershell")
    if ps:
        path = Path(app.instance_path) / "win.ps1"
        path.write_text(text, encoding="utf-8")
        out = subprocess.run([ps, "-NoProfile", "-Command",
                              f"$e=$null;[void][System.Management.Automation.Language.Parser]::ParseFile('{path}',[ref]$null,[ref]$e);$e.Count"],
                             capture_output=True, text=True, timeout=60)
        assert out.stdout.strip() == "0", out.stdout + out.stderr


def test_windows_script_builder_refuses_a_bad_ca():
    ok = dict(server="https://192.168.1.19:8443", name="PC", run_text="Application", kiosk_user="kiosk",
              player={"url": "https://192.168.1.19:8443/provision/file/a", "sha256": "a" * 64},
              cert={"url": "https://192.168.1.19:8443/provision/file/b", "sha256": "b" * 64},
              thumbprint="A" * 40, pair_secret="s" * 30, allow_reboot=True, allow_startup=True, allow_update=True,
              allow_autologin=False)
    assert "$CaSha        = ''" in winscript.build(**ok)                    # no CA: the step is skipped
    good = {"ca_sha256": "c" * 64, "ca_url": "http://192.168.1.19:5000/ca.crt"}
    assert "c" * 64 in winscript.build(**ok, **good)
    for bad in ({"ca_sha256": "C" * 64, "ca_url": good["ca_url"]}, {"ca_sha256": "c" * 64},
                {"ca_sha256": "c" * 64, "ca_url": "https://192.168.1.19:8443/ca.crt"},
                {"ca_sha256": "c" * 64, "ca_url": "http://x/ca.crt'; calc"}):
        with pytest.raises(ValueError):
            winscript.build(**ok, **bad)


# --- paired apps learn the CA ---------------------------------------------------------------------

def test_manifest_and_heartbeat_carry_the_ca(app, configured, client, paired_display, ca_sha):
    _, token = paired_display
    body = client.get("/api/player/v1/manifest", headers=bearer(token)).get_json()
    assert body["ca_sha256"] == ca_sha and body["ca_pem"].startswith("-----BEGIN CERTIFICATE-----")
    der = x509.load_pem_x509_certificate(body["ca_pem"].encode()).public_bytes(serialization.Encoding.DER)
    assert hashlib.sha256(der).hexdigest() == ca_sha
    beat = client.post("/api/player/v1/heartbeat", headers=bearer(token), json={}).get_json()
    assert beat["ca_sha256"] == ca_sha and beat["ca_pem"] == body["ca_pem"]


def test_no_ca_no_fields(app, configured, client, paired_display):
    _, token = paired_display
    assert "ca_pem" not in client.get("/api/player/v1/manifest", headers=bearer(token)).get_json()


# --- restricted HTTP behind a trusted proxy (Docker with Caddy) ------------------------------------

def _listener(app, hops, trusted="172.31.250.10"):
    from aisignx import listeners

    app.config["PROXY_HOPS"], app.config["TRUSTED_PROXIES"] = hops, trusted
    seen = []

    def inner(environ, start_response):
        seen.append(environ["PATH_INFO"])
        start_response("200 OK", [])
        return [b"app"]

    class App:
        config = app.config

        def __call__(self, environ, start_response):
            return inner(environ, start_response)

    return listeners.tag(App(), "http", 8443, restricted=True), seen


def _call(wsgi, addr, proto=None):
    status = []
    env = {"REQUEST_METHOD": "GET", "PATH_INFO": "/admin/", "REMOTE_ADDR": addr, "HTTP_HOST": "signs.example.com",
           "wsgi.url_scheme": "http"}
    if proto:
        env["HTTP_X_FORWARDED_PROTO"] = proto
    wsgi(env, lambda s, h: status.append(s))
    return status[0]


def test_https_from_the_trusted_proxy_is_not_redirected(app):
    wsgi, seen = _listener(app, hops=1)
    assert _call(wsgi, "172.31.250.10", "https").startswith("200")       # Caddy, HTTPS for the visitor
    assert _call(wsgi, "172.31.250.10", "http").startswith("307")        # Caddy's plain HTTP: still restricted
    assert _call(wsgi, "192.168.1.77", "https").startswith("307")        # anyone else cannot claim it
    wsgi, _ = _listener(app, hops=0)
    assert _call(wsgi, "172.31.250.10", "https").startswith("307")       # no proxy configured: no exception


def test_tls_names_are_required_in_the_certificate(app, monkeypatch):
    from aisignx.https import ca
    from aisignx.setup import link

    monkeypatch.setattr(link, "outgoing_ipv4", lambda: "172.17.0.2")
    app.config["TLS_NAMES"] = ["192.168.1.60", "signs.lan"]
    with app.app_context():
        names = ca.required_names()
        assert "192.168.1.60" in names and "signs.lan" in names
        folder = Path(app.config["TLS_DIR"])
        assert ca.ensure_server_certificate(folder) == "issued"
        from aisignx.https import certs
        have = certs.current(folder)["names"]
        assert "192.168.1.60" in have and "signs.lan" in have


# --- an address the HTTPS certificate does not name ---------------------------------------------------

OTHER = "192.168.1.77"     # a LAN address that is not in the certificate


def test_qr_is_refused_for_an_address_the_certificate_does_not_name(app, admin, ca_sha):
    did, _ = _download(app)
    _public(app, did)
    with app.test_request_context(base_url=HTTPS):
        assert trust.uncovered(f"https://{LAN}:8443") is None
        assert trust.uncovered(f"https://{OTHER}:8443") == {"host": OTHER, "fixable": True}
        assert trust.uncovered("https://signs.example.com") is None            # a proxy's own certificate
    r = _post_qr(admin, server_url=f"https://{OTHER}:8443")
    page = r.get_data(as_text=True)
    assert r.status_code == 409 and 'id="cert-uncovered"' in page and 'class="qr' not in page
    assert "Issue again with these addresses" in page and f'name="names" value="{OTHER}"' in page
    with app.app_context():
        assert Display.query.count() == 0                                    # nothing made
    # The button: issue again with that address, back to the same page, then the QR code is made.
    fix = admin.post("/admin/https/use-ca", base_url=HTTPS, data={
        "csrf_token": _csrf(admin, "/provision/android"), "names": OTHER, "next": "/provision/android"})
    assert fix.status_code == 302 and fix.headers["Location"].endswith("/provision/android")
    with app.test_request_context(base_url=HTTPS):
        assert trust.uncovered(f"https://{OTHER}:8443") is None
    assert _post_qr(admin, server_url=f"https://{OTHER}:8443").status_code == 200


def test_use_ca_never_redirects_elsewhere(app, admin, ca_sha):
    fix = admin.post("/admin/https/use-ca", base_url=HTTPS, data={
        "csrf_token": _csrf(admin, "/provision/android"), "next": "https://evil.example/"})
    assert fix.status_code == 302 and fix.headers["Location"].endswith("/admin/https/")


def test_a_public_address_cannot_be_fixed_by_issuing_again(app, admin, ca_sha):
    _download(app)
    r = _post_qr(admin, server_url="https://203.0.113.5:8443")
    page = r.get_data(as_text=True)
    assert r.status_code == 409 and 'id="cert-uncovered"' in page
    assert "Issue again with these addresses" not in page and "AISIGNX_CA_DOMAINS" in page


def test_windows_script_is_refused_for_an_address_the_certificate_does_not_name(app, admin, ca_sha):
    _upload_all(app)
    token = _csrf(admin, "/provision/windows")
    r = admin.post("/provision/windows", data=_win_form(token, server_url=f"https://{OTHER}:8443"), base_url=HTTPS)
    assert r.status_code == 409 and "attachment" not in r.headers.get("Content-Disposition", "")
    assert 'id="cert-uncovered"' in r.get_data(as_text=True)


def test_tv_script_and_admin_page_for_an_address_the_certificate_does_not_name(app, admin, client, ca_sha,
                                                                              monkeypatch):
    from aisignx.setup import link

    did, _ = _download(app)
    _public(app, did)
    admin.post("/provision/install-link", data={"csrf_token": _csrf(admin, "/provision/android")}, base_url=HTTPS)
    with app.app_context():
        code = Setting.get("install_link.code")
    monkeypatch.setattr(link, "outgoing_ipv4", lambda: OTHER)     # this computer's address changed since
    assert 'id="cert-uncovered"' in admin.get("/provision/android", base_url=HTTPS).get_data(as_text=True)
    r = client.get(f"/get/{code}/tv.ps1", base_url=HTTPS)
    assert r.status_code == 409 and b"$Server" not in r.data
    monkeypatch.setattr(link, "outgoing_ipv4", lambda: LAN)
    assert client.get(f"/get/{code}/tv.ps1", base_url=HTTPS).status_code == 200    # the address it names


def test_the_windows_script_says_what_the_ca_may_vouch_for(app, admin, ca_sha):
    _upload_all(app)
    token = _csrf(admin, "/provision/windows")
    text = admin.post("/provision/windows", data=_win_form(token, server_url=f"https://{LAN}:8443"),
                      base_url=HTTPS).get_data(as_text=True)
    assert winscript.CA_LIMITED_TEXT in text and "@@" not in text
