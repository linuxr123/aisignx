"""aisignx.webserver (cheroot): HTTPS, proxy headers, streaming, Range, stalled clients, certificate reload,
and the `serve` command. The long version of the load checks is tests/test_tls_soak.py."""
import hashlib
import http.client
import socket
import ssl
import threading
import time
from contextlib import contextmanager

import pytest
from flask import Flask, Response, jsonify, request, send_file

from aisignx import serve as serve_mod
from aisignx import webserver
from aisignx.https import certs


@pytest.fixture
def tls_dir(tmp_path):
    folder = tmp_path / "tls"
    certs.ensure_self_signed(folder, ["localhost", "127.0.0.1"])
    return folder


def _adapter(folder):
    return webserver.TLSAdapter(folder / certs.CERT_FILE, folder / certs.KEY_FILE)


@contextmanager
def running(app, tls=None, threads=8):
    srv = webserver.Server(app, "127.0.0.1", 0, threads, tls)
    stop = threading.Event()
    t = threading.Thread(target=webserver.serve, args=([srv], tls, stop), daemon=True)
    t.start()
    deadline = time.monotonic() + 10
    while not srv.ready and time.monotonic() < deadline:
        time.sleep(0.02)
    assert srv.ready
    try:
        yield srv.bind_addr[1]
    finally:
        stop.set()
        t.join(timeout=15)


def _verified(folder):
    ctx = ssl.create_default_context(cafile=str(folder / certs.CERT_FILE))
    return ctx


def _get(port, path, tls_dir=None, headers=None, timeout=10):
    if tls_dir is None:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    else:
        conn = http.client.HTTPSConnection("localhost", port, context=_verified(tls_dir), timeout=timeout)
    try:
        conn.request("GET", path, headers=headers or {})
        resp = conn.getresponse()
        fp = (hashlib.sha256(conn.sock.getpeercert(binary_form=True)).hexdigest() if tls_dir else None)
        return resp.status, dict(resp.getheaders()), resp.read(), fp
    finally:
        conn.close()


@pytest.fixture
def echo_app(tmp_path):
    app = Flask(__name__)
    big = tmp_path / "file.bin"
    big.write_bytes(bytes(range(256)) * 4096)  # 1 MB

    @app.get("/echo")
    def echo():
        return jsonify(addr=request.remote_addr, scheme=request.scheme,
                       xff=request.headers.get("X-Forwarded-For"), fwd=request.headers.get("Forwarded"))

    @app.get("/stream")
    def stream():
        def gen():
            for n in range(3):
                yield f"data: {n}\n\n"
                time.sleep(0.4)
        return Response(gen(), mimetype="text/event-stream")

    @app.get("/file")
    def file():
        return send_file(big, conditional=True)

    app.big = big
    return app


def test_https_serves_the_real_app_with_a_verified_certificate(configured, tls_dir):
    with running(configured, _adapter(tls_dir)) as port:
        status, _, body, _ = _get(port, "/healthz", tls_dir)
    assert status == 200


def test_http_and_https_listen_side_by_side(echo_app, tls_dir):
    tls = _adapter(tls_dir)
    with running(echo_app) as http_port, running(echo_app, tls) as https_port:
        assert _get(http_port, "/echo")[2].count(b'"scheme":"http"') == 1
        assert _get(https_port, "/echo", tls_dir)[2].count(b'"scheme":"https"') == 1


def test_proxy_headers_pass_through_and_trust_proxies_applies_them(echo_app, tls_dir):
    headers = {"X-Forwarded-For": "192.168.1.50", "X-Forwarded-Proto": "http", "Forwarded": "for=192.168.1.50"}
    with running(echo_app, _adapter(tls_dir)) as port:
        raw = _get(port, "/echo", tls_dir, headers)[2]
    assert b'"addr":"127.0.0.1"' in raw and b'"xff":"192.168.1.50"' in raw and b'"fwd":"for=192.168.1.50"' in raw

    echo_app.wsgi_app = serve_mod.trust_proxies(echo_app.wsgi_app, 1)  # what create_app does for PROXY_HOPS=1
    with running(echo_app, _adapter(tls_dir)) as port:
        raw = _get(port, "/echo", tls_dir, headers)[2]
    assert b'"addr":"192.168.1.50"' in raw and b'"scheme":"http"' in raw


def test_range_requests_and_whole_downloads(echo_app, tls_dir):
    data = echo_app.big.read_bytes()
    with running(echo_app, _adapter(tls_dir)) as port:
        status, headers, body, _ = _get(port, "/file", tls_dir, {"Range": "bytes=1000-299999"})
        assert status == 206 and body == data[1000:300000]
        assert headers["Content-Range"] == f"bytes 1000-299999/{len(data)}"
        status, headers, body, _ = _get(port, "/file", tls_dir)
        assert status == 200 and body == data and headers.get("Accept-Ranges") == "bytes"


def test_streams_are_not_buffered(echo_app, tls_dir):
    with running(echo_app, _adapter(tls_dir)) as port:
        conn = http.client.HTTPSConnection("localhost", port, context=_verified(tls_dir), timeout=10)
        t0 = time.monotonic()
        conn.request("GET", "/stream")
        resp = conn.getresponse()
        assert resp.readline() == b"data: 0\n"
        first = time.monotonic() - t0
        rest = resp.read()
        conn.close()
    assert first < 0.3                       # the first event arrives before the generator finishes
    assert b"data: 2" in rest


def test_stalled_clients_do_not_block_others(echo_app, tls_dir):
    with running(echo_app, _adapter(tls_dir)) as port:
        silent = [socket.create_connection(("127.0.0.1", port)) for _ in range(5)]
        half = [socket.create_connection(("127.0.0.1", port)) for _ in range(2)]
        for s in half:
            s.sendall(b"\x16\x03\x01\x02\x00")  # the start of a ClientHello, then nothing
        time.sleep(0.3)
        t0 = time.monotonic()
        assert _get(port, "/echo", tls_dir)[0] == 200
        assert time.monotonic() - t0 < 1.5
        for s in silent + half:
            s.close()


def test_stalled_handshakes_per_address_are_capped(echo_app, tls_dir, monkeypatch):
    """Stalled handshakes hold at most MAX_HANDSHAKES_PER_IP slots; MAX_WAITING_PER_IP more wait, extra ones are
    closed at once, and every stalled one is closed after HANDSHAKE_TIMEOUT."""
    monkeypatch.setattr(webserver, "is_exempt", lambda addr: False)   # treat 127.0.0.1 as a LAN client
    monkeypatch.setattr(webserver, "MAX_HANDSHAKES_PER_IP", 4)
    monkeypatch.setattr(webserver, "HANDSHAKE_TIMEOUT", 1)
    assert webserver.MAX_WAITING_PER_IP == 4
    with running(echo_app, _adapter(tls_dir), threads=16) as port:     # 16 threads: 4 may wait in all
        def half_hello():
            s = socket.create_connection(("127.0.0.1", port), timeout=5)
            s.sendall(b"\x16\x03\x01\x02\x00")  # the start of a ClientHello, then nothing
            return s
        first = [half_hello() for _ in range(4)]
        deadline = time.monotonic() + 3
        while webserver.HANDSHAKES.busy("127.0.0.1") < 4 and time.monotonic() < deadline:
            time.sleep(0.02)
        waiting = [half_hello() for _ in range(4)]
        while webserver.HANDSHAKES.waiting("127.0.0.1") < 4 and time.monotonic() < deadline:
            time.sleep(0.02)
        assert webserver.HANDSHAKES.busy("127.0.0.1") == 4 and webserver.HANDSHAKES.waiting("127.0.0.1") == 4
        extra = half_hello()
        extra.settimeout(0.5)
        try:
            assert extra.recv(1) == b""          # no room to wait: closed at once
        except ConnectionResetError:
            pass
        t0 = time.monotonic()
        for s in first + waiting:                # every stalled one is closed after its timeout
            s.settimeout(5)
            try:
                assert s.recv(1) == b""
            except ConnectionResetError:
                pass
        assert time.monotonic() - t0 < 4
        for s in first + waiting + [extra]:
            s.close()
        deadline = time.monotonic() + 3
        while webserver.HANDSHAKES.busy("127.0.0.1") and time.monotonic() < deadline:
            time.sleep(0.05)
        assert _get(port, "/echo", tls_dir)[0] == 200     # slots are given back
        assert webserver.HANDSHAKES.busy("127.0.0.1") == 0 and webserver.HANDSHAKES.waiting("127.0.0.1") == 0


@pytest.mark.parametrize("clients", [8, 20])
def test_bursts_from_one_address_all_succeed(echo_app, tls_dir, monkeypatch, clients):
    """A WebView or Electron opens many connections at once (and screens behind NAT share an address): extra
    handshakes wait for a slot instead of being reset."""
    monkeypatch.setattr(webserver, "is_exempt", lambda addr: False)
    assert webserver.MAX_HANDSHAKES_PER_IP == 16 and webserver.HANDSHAKE_TIMEOUT == 5
    results: list = []
    with running(echo_app, _adapter(tls_dir), threads=clients + 4) as port:
        start = threading.Barrier(clients)

        def one():
            start.wait()
            try:
                results.append(_get(port, "/echo", tls_dir)[0])
            except Exception as exc:          # a reset shows up here
                results.append(repr(exc))

        workers = [threading.Thread(target=one) for _ in range(clients)]
        for t in workers:
            t.start()
        for t in workers:
            t.join(timeout=30)
    assert results == [200] * clients


def test_loopback_is_not_capped():
    slots = webserver._HandshakeSlots()
    cap = webserver.MAX_HANDSHAKES_PER_IP
    assert all(slots.acquire("127.0.0.1") for _ in range(cap + 10)) and slots.busy("127.0.0.1") == 0
    assert all(slots.acquire("192.168.1.30") for _ in range(cap)) and not slots.acquire("192.168.1.30")
    t0 = time.monotonic()
    assert not slots.acquire("192.168.1.30", timeout=0.2) and time.monotonic() - t0 >= 0.19   # waited, none came free
    threading.Timer(0.1, slots.release, args=("192.168.1.30",)).start()
    assert slots.acquire("192.168.1.30", timeout=2)                                          # one came free
    assert slots.acquire("192.168.1.31") and slots.waiting("192.168.1.30") == 0


def test_waiting_per_address_is_capped_at_four():
    slots = webserver._HandshakeSlots(threads=400)
    cap = webserver.MAX_HANDSHAKES_PER_IP
    assert all(slots.acquire("192.168.1.30") for _ in range(cap))
    waiters = [threading.Thread(target=slots.acquire, args=("192.168.1.30", 1.0)) for _ in range(4)]
    for t in waiters:
        t.start()
    deadline = time.monotonic() + 2
    while slots.waiting("192.168.1.30") < 4 and time.monotonic() < deadline:
        time.sleep(0.01)
    assert slots.waiting("192.168.1.30") == 4
    t0 = time.monotonic()
    assert not slots.acquire("192.168.1.30", timeout=1.0) and time.monotonic() - t0 < 0.5    # a fifth: closed at once
    for t in waiters:
        t.join(timeout=3)
    assert slots.waiting("192.168.1.30") == 0 and slots.waiting_total() == 0


def test_waiting_in_all_is_capped_at_a_quarter_of_the_threads():
    slots = webserver._HandshakeSlots(threads=8)          # 2 may wait in all
    assert slots.max_waiting == 2
    cap = webserver.MAX_HANDSHAKES_PER_IP
    addrs = [f"10.0.0.{i}" for i in range(1, 4)]
    for a in addrs:
        assert all(slots.acquire(a) for _ in range(cap))
    waiters = [threading.Thread(target=slots.acquire, args=(a, 1.0)) for a in addrs[:2]]
    for t in waiters:
        t.start()
    deadline = time.monotonic() + 2
    while slots.waiting_total() < 2 and time.monotonic() < deadline:
        time.sleep(0.01)
    assert slots.waiting_total() == 2
    t0 = time.monotonic()
    assert not slots.acquire(addrs[2], timeout=1.0) and time.monotonic() - t0 < 0.5   # another address: no room
    for t in waiters:
        t.join(timeout=3)
    assert slots.waiting_total() == 0
    assert webserver._HandshakeSlots(threads=3).max_waiting == 0                     # never more than a quarter


def test_the_https_listener_sets_the_waiting_cap(echo_app, tls_dir):
    webserver.Server(echo_app, "127.0.0.1", 0, 20, _adapter(tls_dir))
    assert webserver.HANDSHAKES.max_waiting == 5


def test_plain_http_on_the_https_port_is_closed(echo_app, tls_dir):
    with running(echo_app, _adapter(tls_dir)) as port:
        with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
            s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
            try:
                assert s.recv(100) == b""
            except ConnectionResetError:  # Windows resets a socket closed with unread data
                pass
        assert _get(port, "/echo", tls_dir)[0] == 200


def test_waiting_connections_are_capped(echo_app, monkeypatch):
    monkeypatch.setattr(webserver, "MAX_IDLE_CONNECTIONS", 3)
    with running(echo_app) as port:
        socks = [socket.create_connection(("127.0.0.1", port), timeout=5) for _ in range(6)]
        time.sleep(0.5)
        assert _get(port, "/echo")[0] == 200
        closed = 0
        for s in socks:
            s.settimeout(0.5)
            try:
                closed += s.recv(1) == b""
            except (socket.timeout, OSError):
                pass
            s.close()
    assert closed >= 3                        # the oldest waiting connections made room


def test_certificate_reload_without_restart(echo_app, tls_dir):
    tls = _adapter(tls_dir)
    with running(echo_app, tls) as port:
        old_fp = _get(port, "/echo", tls_dir)[3]
        assert tls.reload_if_changed() is False                  # nothing changed

        (tls_dir / certs.CERT_FILE).unlink()
        (tls_dir / certs.KEY_FILE).unlink()
        certs.ensure_self_signed(tls_dir, ["localhost", "127.0.0.1"])
        assert tls.reload_if_changed() is True
        new_fp = _get(port, "/echo", tls_dir)[3]
        assert new_fp != old_fp

        (tls_dir / certs.CERT_FILE).write_text("not a certificate")
        assert tls.reload_if_changed() is False                  # a broken file keeps the old context
        ctx = ssl.create_default_context()
        ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE
        conn = http.client.HTTPSConnection("127.0.0.1", port, context=ctx, timeout=10)
        conn.request("GET", "/echo")
        assert conn.getresponse().status == 200
        assert hashlib.sha256(conn.sock.getpeercert(binary_form=True)).hexdigest() == new_fp
        conn.close()


# --- the serve command ---------------------------------------------------------------

@pytest.fixture
def captured(monkeypatch):
    calls = []
    monkeypatch.setattr(serve_mod, "run_server", lambda app, *args: calls.append(args))
    return calls


@pytest.mark.parametrize("args, https_setting, expected", [
    ([], None, ("0.0.0.0", 5000, None, None, "cheroot")),
    (["--port", "6000"], None, ("0.0.0.0", 6000, None, None, "cheroot")),
    (["--http-port", "0", "--https-port", "9443"], None, ("0.0.0.0", None, 9443, None, "cheroot")),
    ([], 8443, ("0.0.0.0", 5000, 8443, None, "cheroot")),
    (["--https-port", "0"], 8443, ("0.0.0.0", 5000, None, None, "cheroot")),
    (["--server", "waitress", "--threads", "20"], None, ("0.0.0.0", 5000, None, 20, "waitress")),
])
def test_serve_options(app, captured, args, https_setting, expected):
    app.config["HTTPS_PORT"] = https_setting
    result = app.test_cli_runner().invoke(args=["serve", *args])
    assert result.exit_code == 0, result.output
    assert captured == [expected]


def test_https_without_a_certificate_makes_the_ca_and_one(app, tmp_path, monkeypatch):
    from aisignx import jobs
    from aisignx.player import ticker
    from aisignx.https import ca

    monkeypatch.setattr(jobs, "ensure_started", lambda app: None)
    monkeypatch.setattr(ticker, "ensure_started", lambda app: None)
    served = []
    monkeypatch.setattr(webserver, "serve", lambda servers, tls=None: served.append((servers, tls)))
    app.config["TLS_DIR"] = str(tmp_path / "empty")
    result = app.test_cli_runner().invoke(args=["serve", "--https-port", "9443"])
    assert result.exit_code == 0, result.output
    assert "Made this server's certificate authority" in result.output and "CA SHA-256 fingerprint" in result.output
    servers, tls = served[0]
    assert [s.label for s in servers] == ["http://0.0.0.0:5000", "https://0.0.0.0:9443"] and tls is not None
    folder = tmp_path / "empty"
    assert ca.is_ours(certs.load_chain((folder / certs.CERT_FILE).read_bytes())[0], ca.load_ca(folder)[0])
    assert app.config["LISTENERS"] == {"http_port": 5000, "https_port": 9443, "restricted_http": True}
    assert app.config["SESSION_COOKIE_SECURE"] and app.config["REMEMBER_COOKIE_SECURE"]


def test_a_ca_that_does_not_load_stops_https(app, tmp_path):
    folder = tmp_path / "broken"
    folder.mkdir()
    (folder / "ca.crt").write_text("not a certificate")
    app.config["TLS_DIR"] = str(folder)
    result = app.test_cli_runner().invoke(args=["serve", "--https-port", "9443"])
    assert result.exit_code != 0 and "does not load" in result.output


def test_waitress_refuses_https(app, tls_dir):
    app.config["TLS_DIR"] = str(tls_dir)
    result = app.test_cli_runner().invoke(args=["serve", "--server", "waitress", "--https-port", "9443"])
    assert result.exit_code != 0 and "plain HTTP only" in result.output


def test_nothing_to_serve(app):
    result = app.test_cli_runner().invoke(args=["serve", "--port", "0"])
    assert result.exit_code != 0 and "Nothing to serve" in result.output
