import hashlib
import json
import re
from pathlib import Path

import pytest

from aisignx.extensions import db
from aisignx.models import AuditLog, Setting, User
from aisignx.setup import link

from .conftest import PASSWORD, make_csrf_app, make_user


def _setup_data(**overrides):
    data = {
        "org_name": "Acme Signs",
        "timezone": "Europe/Brussels",
        "username": "boss",
        "email": "",
        "password": PASSWORD,
        "confirm": PASSWORD,
    }
    data.update(overrides)
    return data


def test_fresh_install_redirects_everything_to_setup(client):
    for path in ("/", "/login", "/dashboard", "/users/"):
        resp = client.get(path)
        assert resp.status_code == 302
        assert resp.headers["Location"].endswith("/setup/")


def test_healthz_available_during_setup(client):
    assert client.get("/healthz").json == {"status": "ok", "app": "aisignx", "api": 1}


def test_wizard_creates_admin_and_settings(app, client):
    assert client.get("/setup/").status_code == 200
    resp = client.post("/setup/", data=_setup_data())
    assert resp.status_code == 302
    assert resp.headers["Location"].endswith("/dashboard")

    with app.app_context():
        admin = User.query.filter_by(username="boss").one()
        assert admin.role == "admin"
        assert admin.check_password(PASSWORD)
        assert Setting.get("org_name") == "Acme Signs"
        assert Setting.get("timezone") == "Europe/Brussels"

    # Logged in straight away.
    assert client.get("/dashboard").status_code == 200


def test_wizard_rejects_short_password_and_mismatch(app, client):
    client.post("/setup/", data=_setup_data(password="short", confirm="short"))
    client.post("/setup/", data=_setup_data(confirm="something-else-entirely"))
    with app.app_context():
        assert db.session.query(User).count() == 0


def test_wizard_gone_after_setup(app, client):
    make_user(app, "admin", "admin")
    assert client.get("/setup/").status_code == 404
    assert client.post("/setup/", data=_setup_data(username="intruder")).status_code == 404
    with app.app_context():
        assert User.query.filter_by(username="intruder").first() is None


# --- Only this computer or the one-time link may run the wizard --------------------------

REMOTE = "192.168.1.50"
ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def instance(app, tmp_path):
    """Keep the token file out of the real instance folder."""
    folder = tmp_path / "instance"
    folder.mkdir()
    app.instance_path = str(folder)
    return folder


@pytest.fixture
def remote(app, instance):
    return _client_from(app, REMOTE)


def _client_from(app, addr):
    client = app.test_client()
    client.environ_base["REMOTE_ADDR"] = addr
    return client


def _new_link(app) -> str:
    with app.app_context():
        return link.create()


def test_remote_without_token_gets_404_everywhere(remote):
    for path in ("/setup/", "/", "/login", "/dashboard", "/no-such-page"):
        resp = remote.get(path)
        assert resp.status_code == 404, path  # no redirect to /setup/, no hint
    assert remote.post("/setup/", data=_setup_data()).status_code == 404
    assert remote.get("/healthz").status_code == 200


def test_remote_with_wrong_token_gets_404(app, remote):
    _new_link(app)
    assert remote.get("/setup/?token=not-the-token").status_code == 404
    assert remote.get("/setup/?token=" + "x" * 5000).status_code == 404


def test_remote_with_expired_token_gets_404(app, remote, instance):
    token = _new_link(app)
    path = instance / link.FILE_NAME
    data = json.loads(path.read_text())
    data["created"] -= link.MAX_AGE_S + 1
    path.write_text(json.dumps(data))
    assert remote.get(f"/setup/?token={token}").status_code == 404


def test_session_forgets_a_replaced_link(app, remote):
    token = _new_link(app)
    assert remote.get(f"/setup/?token={token}").status_code == 200
    _new_link(app)  # `flask setup url` again: the old link stops working, also in the session
    assert remote.get("/setup/").status_code == 404


def test_loopback_needs_no_token(client, instance):
    assert client.get("/setup/").status_code == 200
    v6 = client.get("/setup/", environ_base={"REMOTE_ADDR": "::1"})
    assert v6.status_code == 200


def test_proxied_remote_client_is_not_loopback(tmp_path, monkeypatch):
    app = make_csrf_app(tmp_path, monkeypatch, PROXY_HOPS=1, WTF_CSRF_ENABLED=False)
    app.instance_path = str(tmp_path)
    resp = app.test_client().get("/setup/", headers={"X-Forwarded-For": REMOTE})
    assert resp.status_code == 404
    # A LAN client that skips the proxy and fakes a loopback X-Forwarded-For: its TCP peer is not loopback.
    faker = _client_from(app, REMOTE)
    assert faker.get("/setup/", headers={"X-Forwarded-For": "127.0.0.1"}).status_code == 404
    with app.app_context():
        db.engine.dispose()


def test_same_host_proxy_unknown_to_proxy_hops_is_not_loopback(client, instance):
    for header in ({"X-Forwarded-For": "127.0.0.1"}, {"X-Real-IP": "127.0.0.1"},
                   {"Forwarded": "for=127.0.0.1"}):
        assert client.get("/setup/", headers=header).status_code == 404, header


def test_remote_with_token_finishes_setup_through_the_session(app, remote, instance):
    token = _new_link(app)
    assert remote.get(f"/setup/?token={token}").status_code == 200
    assert remote.get("/").headers["Location"].endswith("/setup/")  # the session remembers the link
    resp = remote.post("/setup/", data=_setup_data())  # no ?token= on the POST
    assert resp.status_code == 302 and resp.headers["Location"].endswith("/dashboard")
    with app.app_context():
        assert User.query.filter_by(username="boss").one().role == "admin"
        row = AuditLog.query.filter_by(action="setup.admin_created").one()
        assert json.loads(row.detail)["access"] == "link" and row.ip == REMOTE
    assert not (instance / link.FILE_NAME).exists()  # used up
    assert remote.get("/dashboard").status_code == 200

    # The used link no longer opens anything: the wizard is gone as before.
    other = _client_from(app, "192.168.1.77")
    assert other.get(f"/setup/?token={token}").status_code == 404
    assert other.get("/login").status_code == 200


# --- flask setup url ----------------------------------------------------------------------

def test_setup_url_prints_links_and_stores_only_a_hash(app, instance, monkeypatch):
    monkeypatch.setattr(link, "lan_ipv4", lambda: ["192.168.1.20", "10.0.0.5"])
    result = app.test_cli_runner().invoke(args=["setup", "url", "--port", "8080"])
    assert result.exit_code == 0, result.output
    links = re.findall(r"http://(\S+?):8080/setup/\?token=(\S+)", result.output)
    assert [host for host, _ in links] == ["192.168.1.20", "10.0.0.5", "localhost"]
    token = links[0][1]
    assert len({t for _, t in links}) == 1 and len(token) >= 43

    stored = (instance / link.FILE_NAME).read_text()
    assert token not in stored
    assert json.loads(stored)["sha256"] == hashlib.sha256(token.encode()).hexdigest()
    with app.app_context():
        row = AuditLog.query.filter_by(action="setup.link_created").one()
        assert row.via == "cli" and token not in (row.detail or "")

    remote = _client_from(app, REMOTE)
    assert remote.get(f"/setup/?token={token}").status_code == 200


def test_setup_url_https_and_host(app, instance):
    result = app.test_cli_runner().invoke(args=["setup", "url", "--https", "--port", "443", "--host", "localhost"])
    assert result.exit_code == 0, result.output
    assert re.search(r"^  https://localhost/setup/\?token=\S+$", result.output, re.M)
    assert "in place of localhost" in result.output
    assert result.output.count("/setup/?token=") == 1


@pytest.mark.parametrize("cfg, args, expected", [
    ({}, [], r"http://192\.168\.1\.20:5000/"),                                           # no HTTPS port
    ({"HTTPS_PORT": 8443}, [], r"https://192\.168\.1\.20:8443/"),                        # built-in HTTPS, restricted
    ({"HTTPS_PORT": 8443, "LAN_HTTP": "full"}, [], r"http://192\.168\.1\.20:5000/"),     # screens may use plain HTTP
    ({"HTTPS_PORT": 8443}, ["--port", "5000"], r"http://192\.168\.1\.20:5000/"),         # --port wins
    ({"HTTPS_PORT": 8443}, ["--https", "--port", "443"], r"https://192\.168\.1\.20/"),   # nginx in front
    ({"HTTP_PORT": 8080}, [], r"http://192\.168\.1\.20:8080/"),
])
def test_setup_url_follows_built_in_https(app, instance, monkeypatch, cfg, args, expected):
    monkeypatch.setattr(link, "lan_ipv4", lambda: ["192.168.1.20"])
    app.config.update(cfg)
    result = app.test_cli_runner().invoke(args=["setup", "url", *args])
    assert result.exit_code == 0, result.output
    assert re.search(r"^  " + expected + r"setup/\?token=\S+$", result.output, re.M), result.output


def test_setup_url_refuses_after_setup(app, instance):
    (instance / link.FILE_NAME).write_text("{}")
    make_user(app, "admin", "admin")
    result = app.test_cli_runner().invoke(args=["setup", "url"])
    assert result.exit_code != 0
    assert "already done" in result.output and "token=" not in result.output
    assert not (instance / link.FILE_NAME).exists()
    quiet = app.test_cli_runner().invoke(args=["setup", "url", "--if-needed"])
    assert quiet.exit_code == 0 and "already done" in quiet.output


def test_docker_entrypoint_prints_the_setup_link():
    # The container runs the service start (migrations, certificate, setup link while needed, then serve):
    # test_docker.test_service_entry_prints_setup_links_for_the_tls_names checks the link step.
    text = (ROOT / "docker" / "entrypoint.sh").read_text(encoding="utf-8")
    assert "exec python -m aisignx.service_entry" in text
    import inspect

    from aisignx import service_entry
    src = inspect.getsource(service_entry.prepare)
    assert src.index("upgrade()") < src.index("ca.prepare(") < src.index("make_and_print_link(port")
