"""PROXY_HOPS and the setup wizard through waitress's real request handling.

Each test starts waitress on 127.0.0.1 with an ephemeral port, configured exactly as
`flask --app wsgi serve` configures it (serve.waitress_options), and talks to it with
http.client. Every request therefore comes from the TCP peer 127.0.0.1, like a request from
nginx on the same computer.
"""
import http.client
import json
import threading
from contextlib import contextmanager
from urllib.parse import urlencode

import pytest
from flask import jsonify, request
from waitress.server import create_server

from aisignx import serve
from aisignx.extensions import db
from aisignx.models import AuditLog, User
from aisignx.setup import link

from .conftest import PASSWORD, make_csrf_app, make_user

LAN = "192.168.1.66"


def _app(tmp_path, monkeypatch, **config):
    app = make_csrf_app(tmp_path, monkeypatch, WTF_CSRF_ENABLED=False, **config)
    folder = tmp_path / "instance"
    folder.mkdir(exist_ok=True)
    app.instance_path = str(folder)  # keep the setup token file out of the real instance folder

    @app.route("/_probe")
    def _probe():
        return jsonify(ip=request.remote_addr, scheme=request.scheme, host=request.host)

    return app


@contextmanager
def _waitress(app):
    server = create_server(app, host="127.0.0.1", port=0, asyncore_loop_timeout=0.2,
                           **serve.waitress_options(threads=4))
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()

    def call(path, headers=None, method="GET", body=None):
        conn = http.client.HTTPConnection("127.0.0.1", server.effective_port, timeout=10)
        try:
            conn.request(method, path, body=body, headers=headers or {})
            resp = conn.getresponse()
            return resp.status, resp.read()
        finally:
            conn.close()

    try:
        yield call
    finally:
        server.task_dispatcher.shutdown(timeout=5)
        server.close()
        thread.join(5)
        with app.app_context():
            db.engine.dispose()


def _token(app) -> str:
    with app.app_context():
        return link.create()


def test_waitress_passes_proxy_headers_and_never_applies_hops():
    opts = serve.waitress_options(threads=8)
    assert opts["clear_untrusted_proxy_headers"] is False
    assert not any(key.startswith("trusted_proxy") for key in opts)


# --- PROXY_HOPS = 0 ----------------------------------------------------------------------

def test_hops0_plain_loopback_gets_the_wizard(tmp_path, monkeypatch):
    with _waitress(_app(tmp_path, monkeypatch)) as call:
        assert call("/setup/")[0] == 200


@pytest.mark.parametrize("header", [
    {"X-Forwarded-For": "127.0.0.1"},
    {"X-Forwarded-For": LAN},
    {"X-Real-IP": "127.0.0.1"},
    {"Forwarded": "for=127.0.0.1;proto=https"},
    {"X-Forwarded-Proto": "https"},   # a proxy that sends no client address at all
    {"X-Forwarded-Host": "signs.lan"},
    {"Via": "1.1 proxy"},
    {"X-ARR-LOG-ID": "abc"},
])
def test_hops0_unknown_proxy_on_this_computer_is_not_local(tmp_path, monkeypatch, header):
    app = _app(tmp_path, monkeypatch)
    with _waitress(app) as call:
        assert call("/setup/", header)[0] == 404
        assert call("/", header)[0] == 404  # no redirect to the wizard either
        token = _token(app)
        assert call(f"/setup/?token={token}", header)[0] == 200  # the link still works


def test_hops0_forwarded_headers_do_not_change_the_address(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch)
    make_user(app, "admin", "admin")
    with _waitress(app) as call:
        status, body = call("/_probe", {"X-Forwarded-For": LAN, "X-Forwarded-Proto": "https"})
    assert status == 200
    assert json.loads(body)["ip"] == "127.0.0.1" and json.loads(body)["scheme"] == "http"


# --- PROXY_HOPS = 1 ----------------------------------------------------------------------

def test_hops1_visitor_from_the_lan_is_not_local(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch, PROXY_HOPS=1)
    with _waitress(app) as call:
        assert call("/setup/", {"X-Forwarded-For": LAN})[0] == 404
        # A faked loopback entry in front of the address nginx adds does not help.
        assert call("/setup/", {"X-Forwarded-For": f"127.0.0.1, {LAN}"})[0] == 404
        assert call("/setup/", {"X-Forwarded-For": "127.0.0.1", "X-Real-IP": LAN})[0] == 404
        assert call("/setup/", {"X-Forwarded-For": "127.0.0.1", "Forwarded": f"for={LAN}"})[0] == 404


def test_hops1_proxy_without_a_client_address_is_not_local(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch, PROXY_HOPS=1)
    with _waitress(app) as call:
        assert call("/setup/", {"X-Forwarded-Proto": "https"})[0] == 404
        assert call("/setup/", {"Via": "1.1 proxy"})[0] == 404


def test_hops1_client_port_from_iis_is_dropped(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch, PROXY_HOPS=1)
    make_user(app, "admin", "admin")
    with _waitress(app) as call:
        status, body = call("/_probe", {"X-Forwarded-For": f"{LAN}:54321"})
        assert status == 200 and json.loads(body)["ip"] == LAN
        status, body = call("/_probe", {"X-Forwarded-For": "[::1]:54321"})
        assert status == 200 and json.loads(body)["ip"] == "::1"


def test_hops1_browser_on_this_computer_through_the_proxy_is_local(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch, PROXY_HOPS=1)
    with _waitress(app) as call:
        assert call("/setup/", {"X-Forwarded-For": "127.0.0.1", "X-Forwarded-Proto": "https"})[0] == 200
        assert call("/setup/", {"X-Forwarded-For": "::1"})[0] == 200
        assert call("/setup/")[0] == 200  # straight to port 5000 on this computer


def test_hops1_link_through_the_proxy_records_the_real_client(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch, PROXY_HOPS=1)
    proxy = {"X-Forwarded-For": LAN, "X-Forwarded-Proto": "https", "X-Forwarded-Host": "signs.lan",
             "Content-Type": "application/x-www-form-urlencoded"}
    token = _token(app)
    form = urlencode({"org_name": "Acme", "timezone": "Europe/Brussels", "username": "boss",
                      "email": "", "password": PASSWORD, "confirm": PASSWORD})
    with _waitress(app) as call:
        assert call(f"/setup/?token={token}", proxy)[0] == 200
        assert call(f"/setup/?token={token}", proxy, "POST", form)[0] == 302
    with app.app_context():
        assert User.query.filter_by(username="boss").one().role == "admin"
        row = AuditLog.query.filter_by(action="setup.admin_created").one()
        assert row.ip == LAN and json.loads(row.detail)["access"] == "link"


def test_hops1_app_sees_forwarded_client_scheme_and_host(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch, PROXY_HOPS=1)
    make_user(app, "admin", "admin")
    with _waitress(app) as call:
        status, body = call("/_probe", {"X-Forwarded-For": f"203.0.113.9, {LAN}",
                                        "X-Forwarded-Proto": "https", "X-Forwarded-Host": "signs.lan"})
    assert status == 200
    assert json.loads(body) == {"ip": LAN, "scheme": "https", "host": "signs.lan"}  # one hop, applied once


def test_hops1_headers_from_an_untrusted_peer_are_ignored(tmp_path, monkeypatch):
    app = _app(tmp_path, monkeypatch, PROXY_HOPS=1, TRUSTED_PROXIES="10.9.9.9")
    make_user(app, "admin", "admin")
    with _waitress(app) as call:
        status, body = call("/_probe", {"X-Forwarded-For": LAN, "X-Forwarded-Proto": "https"})
    data = json.loads(body)
    assert status == 200 and data["ip"] == "127.0.0.1" and data["scheme"] == "http"


# --- trusted proxy list -------------------------------------------------------------------

def test_parse_trusted():
    assert serve.parse_trusted("*") is None
    default = serve.parse_trusted("")
    assert [str(n) for n in default] == ["127.0.0.0/8", "::1/128"]  # this computer only, not the LAN
    assert [str(n) for n in serve.parse_trusted("10.0.0.5, 172.18.0.0/16")] == ["10.0.0.5/32", "172.18.0.0/16"]
    with pytest.raises(ValueError):
        serve.parse_trusted("10.0.0.300")


def test_trusted_proxies_from_environment(tmp_path, monkeypatch):
    monkeypatch.setenv("AISIGNX_TRUSTED_PROXIES", " 10.0.0.5 ")
    app = make_csrf_app(tmp_path, monkeypatch)
    assert app.config["TRUSTED_PROXIES"] == "10.0.0.5"
    with app.app_context():
        db.engine.dispose()
