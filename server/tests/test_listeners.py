"""Listener roles (aisignx/listeners.py): what plain HTTP serves once the server serves HTTPS, and the cookie policy."""
import pytest

from aisignx import listeners
from aisignx.https import ca

LAN = {"REMOTE_ADDR": "192.168.1.30"}


def _as_listener(app, role, https_port=8443, restricted=True):
    """The app behind one listener, as run_server wires it."""
    listeners.configure(app, 5000, https_port)
    app.wsgi_app = listeners.tag(app.wsgi_app, role, https_port, restricted)
    return app.test_client()


@pytest.fixture
def plain(configured, tmp_path):
    configured.config["TLS_DIR"] = str(tmp_path / "tls")
    ca.ensure_server_certificate(tmp_path / "tls", ["localhost", "127.0.0.1"])
    return _as_listener(configured, "http")


@pytest.mark.parametrize("path", ["/healthz", "/ca.crt", "/get/abc123", "/provision/apk/tok", "/provision/file/tok",
                                  "/static/vendor/bootstrap/bootstrap.min.css"])
def test_restricted_http_serves_the_open_paths_to_the_lan(plain, path):
    resp = plain.get(path, environ_base=LAN)
    assert resp.status_code != 307, path          # reached the app (it may answer 404 for a made-up token)


@pytest.mark.parametrize("method, path", [("GET", "/login"), ("GET", "/admin/https/"), ("GET", "/api/player/v1/config"),
                                          ("POST", "/api/player/v1/pair/request"), ("GET", "/get/p/secret-token"),
                                          ("GET", "/get/abc/tv.ps1"), ("GET", "/setup/?token=x"), ("POST", "/healthz"),
                                          ("GET", "/"), ("GET", "/provision/android")])
def test_restricted_http_redirects_everything_else_to_https(plain, method, path):
    resp = plain.open(path, method=method, environ_base=LAN, headers={"Host": "192.168.1.19:5000"})
    assert resp.status_code == 307
    assert resp.headers["Location"] == "https://192.168.1.19:8443" + path
    assert resp.headers["Cache-Control"] == "no-store"


def test_the_redirect_keeps_the_host_and_quotes_the_path(plain):
    resp = plain.get("/media/a b", environ_base=LAN, headers={"Host": "[fe80::1]:5000"})
    assert resp.headers["Location"] == "https://[fe80::1]:8443/media/a%20b"
    resp = plain.get("/x", environ_base=LAN, headers={"Host": "evil.example/x?"})
    assert resp.headers["Location"].startswith("https://localhost:8443/")
    assert listeners.https_url({"HTTP_HOST": "signs.lan", "PATH_INFO": "/a", "QUERY_STRING": "b=1"}, 443) == "https://signs.lan/a?b=1"


@pytest.mark.parametrize("addr", ["127.0.0.1", "127.5.5.5", "::1", "::ffff:127.0.0.1"])
def test_loopback_gets_everything_over_plain_http(plain, addr):
    resp = plain.get("/login", environ_base={"REMOTE_ADDR": addr})
    assert resp.status_code == 200


def test_a_forwarded_header_does_not_make_a_lan_client_loopback(configured, tmp_path):
    configured.config["PROXY_HOPS"] = 1
    from aisignx.serve import trust_proxies
    configured.wsgi_app = trust_proxies(configured.wsgi_app, 1, "*")
    client = _as_listener(configured, "http")
    resp = client.get("/login", environ_base=LAN, headers={"X-Forwarded-For": "127.0.0.1"})
    assert resp.status_code == 307


def test_https_listener_serves_everything_and_tags_the_role(configured):
    client = _as_listener(configured, "https")
    seen = {}

    @configured.before_request
    def spy():
        from flask import request
        seen["role"] = request.environ.get(listeners.ENV_KEY)

    assert client.get("/login", environ_base=LAN, base_url="https://localhost").status_code == 200
    assert seen["role"] == "https"


def test_lan_http_full_keeps_plain_http_open(configured):
    configured.config["LAN_HTTP"] = "full"
    restricted = listeners.configure(configured, 5000, 8443)
    assert restricted is False
    configured.wsgi_app = listeners.tag(configured.wsgi_app, "http", 8443, restricted)
    assert configured.test_client().get("/login", environ_base=LAN).status_code == 200
    assert not configured.config["SESSION_COOKIE_SECURE"]


def test_without_https_nothing_changes(configured):
    assert listeners.configure(configured, 5000, None) is False
    configured.wsgi_app = listeners.tag(configured.wsgi_app, "http", None, True)
    assert configured.test_client().get("/login", environ_base=LAN).status_code == 200
    assert not configured.config["SESSION_COOKIE_SECURE"]


def test_bad_lan_http_value_stops_start_up(monkeypatch, tmp_path):
    from aisignx.config import build_config
    monkeypatch.setenv("AISIGNX_LAN_HTTP", "open")
    with pytest.raises(ValueError, match="AISIGNX_LAN_HTTP"):
        build_config(str(tmp_path))
    monkeypatch.setenv("AISIGNX_LAN_HTTP", "Full")
    assert build_config(str(tmp_path))["LAN_HTTP"] == "full"


# --- cookies ---------------------------------------------------------------------------

def _cookie_flags(resp, name):
    for header in resp.headers.getlist("Set-Cookie"):
        if header.startswith(name + "="):
            return header.lower()
    return None


def test_secure_cookies_over_https_when_plain_http_is_restricted(configured):
    client = _as_listener(configured, "https")
    resp = client.post("/login", data={"username": "admin", "password": "correct-horse-battery", "remember": "y"},
                       base_url="https://localhost")
    session = _cookie_flags(resp, "session")
    assert session and "secure" in session
    remember = _cookie_flags(resp, "remember_token")
    assert remember and "secure" in remember


def test_the_server_pc_on_plain_http_gets_a_cookie_it_can_keep(configured):
    client = _as_listener(configured, "http")
    resp = client.post("/login", data={"username": "admin", "password": "correct-horse-battery"})
    session = _cookie_flags(resp, "session")
    assert session and "secure" not in session          # http://localhost: a Secure cookie might not be kept
    assert client.get("/dashboard").status_code == 200  # and the sign-in holds


def test_cookie_secure_helper(configured):
    configured.config["SESSION_COOKIE_SECURE"] = True
    listeners.configure(configured, 5000, 8443)        # restricted plain HTTP
    with configured.test_request_context("/", environ_base={listeners.ENV_KEY: "https"}):
        assert listeners.cookie_secure() is True
    with configured.test_request_context("/", environ_base={listeners.ENV_KEY: "http"}):
        assert listeners.cookie_secure() is False       # http://localhost on the restricted plain port
    with configured.test_request_context("/", base_url="https://localhost", environ_base={listeners.ENV_KEY: "http"}):
        assert listeners.cookie_secure() is True        # a proxy on the plain port made the request HTTPS
    with configured.test_request_context("/"):
        assert listeners.cookie_secure() is True        # no listener (dev server, tests): the setting decides


def test_cookie_secure_on_the_plain_listener_without_restricted_http(configured):
    """nginx, IIS or Caddy in front of cheroot's plain port, no built-in HTTPS: the setting decides."""
    configured.config["SESSION_COOKIE_SECURE"] = True
    listeners.configure(configured, 5000, None)
    with configured.test_request_context("/", environ_base={listeners.ENV_KEY: "http"}):
        assert listeners.cookie_secure() is True
    configured.config["SESSION_COOKIE_SECURE"] = False
    with configured.test_request_context("/", environ_base={listeners.ENV_KEY: "http"}):
        assert listeners.cookie_secure() is False


@pytest.mark.parametrize("https_port", [None, 8443])
def test_cookies_stay_secure_behind_a_proxy_on_the_plain_port(configured, https_port):
    """PROXY_HOPS=1 and SECURE_COOKIES=1, nginx on this PC talking plain HTTP to cheroot: Secure session and
    screen cookies, whether or not the built-in HTTPS port is also on."""
    from aisignx.player.auth import COOKIE_NAME, set_display_cookie
    from aisignx.serve import trust_proxies

    @configured.route("/_t/display-cookie")
    def _display_cookie():
        from flask import make_response
        r = make_response("ok")
        set_display_cookie(r, "x" * 43)
        return r

    configured.config.update(PROXY_HOPS=1, SESSION_COOKIE_SECURE=True, REMEMBER_COOKIE_SECURE=True)
    configured.wsgi_app = trust_proxies(configured.wsgi_app, 1)
    client = _as_listener(configured, "http", https_port=https_port, restricted=bool(https_port))
    proxied = {"X-Forwarded-For": "192.168.1.30", "X-Forwarded-Proto": "https", "X-Forwarded-Host": "signs.lan"}
    resp = client.post("/login", data={"username": "admin", "password": "correct-horse-battery"},
                       headers=proxied, environ_base={"REMOTE_ADDR": "127.0.0.1"})
    session = _cookie_flags(resp, "session")
    assert session and "secure" in session

    resp = client.get("/_t/display-cookie", headers=proxied, environ_base={"REMOTE_ADDR": "127.0.0.1"})
    screen = _cookie_flags(resp, COOKIE_NAME)
    assert screen and "secure" in screen
