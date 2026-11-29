"""Soak test for HTTPS served by cheroot (aisignx.webserver): the gate before cheroot replaced waitress.

Skipped by default. Run it with:

    $env:AISIGNX_SOAK = "1"; $env:AISIGNX_SOAK_SECONDS = "1200"; python -m pytest tests/test_tls_soak.py -s

AISIGNX_SOAK_SECONDS sets how long the load runs (default 300); AISIGNX_SOAK_REPORT names a JSON file
for the numbers. The server runs in its own process (tests/soak_server.py) with the thread count
`serve` uses for 60 screens (60 + 16), while this process holds at the same time:

* 60 live-update streams (one event a second), each checked for gaps;
* 30 clients that connect and never send anything, and 8 that send the first bytes of a TLS
  handshake and stop (each holds a worker until HANDSHAKE_TIMEOUT), reopened as the server drops them;
* 3 slow readers of a 200 MB file (64 KB/s);
* a 200 MB download every 30 seconds (checked with SHA-256) and Range requests;
* a new connection with GET /ping every half second (accept must never stall);
* a new certificate every 60 seconds, which the server must pick up without a restart.

At the end the server's thread count must be what it was and every worker idle again.
"""
import hashlib
import http.client
import json
import os
import random
import socket
import ssl
import statistics
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import serialization

from aisignx import webserver
from aisignx.https import certs

pytestmark = [pytest.mark.soak,
              pytest.mark.skipif(not os.environ.get("AISIGNX_SOAK"), reason="soak test: set AISIGNX_SOAK=1 to run")]

SERVER_DIR = Path(__file__).resolve().parents[1]
STREAMS = 60
THREADS = STREAMS + 16          # what `flask --app wsgi serve` uses for AISIGNX_MAX_STREAMS=60
SILENT = 30
HALF_HANDSHAKE = 8
SLOW_READERS = 3
BIG_MB = 200
TLS_HELLO_START = b"\x16\x03\x01\x02\x00"   # a TLS record header announcing a ClientHello that never comes


def _ctx():
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def _fingerprint(conn):
    return hashlib.sha256(conn.sock.getpeercert(binary_form=True)).hexdigest()


def _get(port, path, headers=None, timeout=15):
    conn = http.client.HTTPSConnection("127.0.0.1", port, context=_ctx(), timeout=timeout)
    try:
        conn.request("GET", path, headers=headers or {})
        resp = conn.getresponse()
        body = resp.read()
        return resp.status, dict(resp.getheaders()), body, _fingerprint(conn)
    finally:
        conn.close()


def _write_cert(folder: Path):
    cert_pem, key_pem = certs.make_self_signed(["localhost", "127.0.0.1"])
    chain, key, _ = certs.check_pair(cert_pem, key_pem)
    certs.store(folder, chain, key)
    return hashlib.sha256(chain[0].public_bytes(serialization.Encoding.DER)).hexdigest()


def _big_file(path: Path):
    digest = hashlib.sha256()
    rnd = random.Random(7)
    with path.open("wb") as f:
        for _ in range(BIG_MB):
            block = rnd.randbytes(1024 * 1024)
            digest.update(block)
            f.write(block)
    return digest.hexdigest()


def _start_server(tmp_path, cert_dir, big, stock=False):
    port_file = tmp_path / ("port-stock.json" if stock else "port.json")
    env = dict(os.environ, PYTHONPATH=str(SERVER_DIR))
    args = [sys.executable, str(SERVER_DIR / "tests" / "soak_server.py"), str(cert_dir / certs.CERT_FILE),
            str(cert_dir / certs.KEY_FILE), str(big), str(THREADS), str(port_file)] + (["stock"] if stock else [])
    proc = subprocess.Popen(args, env=env, cwd=str(tmp_path))
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if port_file.exists() and port_file.read_text():
            return proc, json.loads(port_file.read_text())["port"]
        if proc.poll() is not None:
            raise RuntimeError("soak server exited")
        time.sleep(0.1)
    proc.kill()
    raise RuntimeError("soak server did not start")


class _Load:
    def __init__(self, port, stop):
        self.port, self.stop = port, stop
        self.threads: list[threading.Thread] = []
        self.lock = threading.Lock()
        self.sse = []            # [events, max_gap, error]
        self.probes = []         # (latency, fingerprint) or (None, error)
        self.silent_reopened = 0
        self.half_reopened = 0
        self.slow_bytes = 0
        self.errors = []

    def spawn(self, fn, *args):
        t = threading.Thread(target=fn, args=args, daemon=True)
        t.start()
        self.threads.append(t)

    def sse_client(self, slot):
        state = self.sse[slot]
        try:
            conn = http.client.HTTPSConnection("127.0.0.1", self.port, context=_ctx(), timeout=30)
            conn.request("GET", "/sse")
            resp = conn.getresponse()
            last = time.monotonic()
            while not self.stop.is_set():
                line = resp.readline()
                if not line:
                    state[2] = "stream closed by the server"
                    return
                if line.startswith(b"data:"):
                    now = time.monotonic()
                    state[0] += 1
                    if state[0] > 1:
                        state[1] = max(state[1], now - last)
                    last = now
            conn.close()
        except Exception as exc:  # noqa: BLE001 - reported in the result
            state[2] = repr(exc)

    def silent_clients(self):
        socks = []
        while not self.stop.is_set():
            alive = []
            for s in socks:
                try:
                    s.setblocking(False)
                    data = s.recv(1)
                    if data == b"":
                        s.close()
                        with self.lock:
                            self.silent_reopened += 1
                        continue
                except BlockingIOError:
                    pass
                except OSError:
                    s.close()
                    with self.lock:
                        self.silent_reopened += 1
                    continue
                alive.append(s)
            socks = alive
            while len(socks) < SILENT:
                socks.append(socket.create_connection(("127.0.0.1", self.port), timeout=5))
            self.stop.wait(1)
        for s in socks:
            s.close()

    def half_handshake(self):
        while not self.stop.is_set():
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=30) as s:
                    s.sendall(TLS_HELLO_START)
                    while not self.stop.is_set():
                        s.settimeout(1)
                        try:
                            if s.recv(1024) == b"":
                                break
                        except socket.timeout:
                            continue
                with self.lock:
                    self.half_reopened += 1
            except OSError:
                with self.lock:
                    self.half_reopened += 1

    def slow_reader(self):
        while not self.stop.is_set():
            try:
                conn = http.client.HTTPSConnection("127.0.0.1", self.port, context=_ctx(), timeout=60)
                conn.request("GET", "/big")
                resp = conn.getresponse()
                started = time.monotonic()
                while not self.stop.is_set() and time.monotonic() - started < 120:
                    chunk = resp.read(16 * 1024)
                    if not chunk:
                        break
                    with self.lock:
                        self.slow_bytes += len(chunk)
                    self.stop.wait(0.25)
                conn.close()
            except Exception as exc:  # noqa: BLE001
                self.errors.append(f"slow reader: {exc!r}")
                self.stop.wait(1)

    def prober(self):
        while not self.stop.is_set():
            t0 = time.monotonic()
            try:
                status, _, body, fp = _get(self.port, "/ping", timeout=20)
                ok = status == 200 and body == b"ok"
                self.probes.append((time.monotonic() - t0, fp) if ok else (None, f"status {status}"))
            except Exception as exc:  # noqa: BLE001
                self.probes.append((None, repr(exc)))
            self.stop.wait(0.5)


def _download(port, expected_sha):
    conn = http.client.HTTPSConnection("127.0.0.1", port, context=_ctx(), timeout=60)
    t0 = time.monotonic()
    conn.request("GET", "/big")
    resp = conn.getresponse()
    digest, size = hashlib.sha256(), 0
    while True:
        chunk = resp.read(1024 * 1024)
        if not chunk:
            break
        digest.update(chunk)
        size += len(chunk)
    conn.close()
    seconds = time.monotonic() - t0
    return {"ok": digest.hexdigest() == expected_sha and size == BIG_MB * 1024 * 1024,
            "mb_per_s": round(size / 1024 / 1024 / seconds, 1)}


def _range_ok(port, big: Path):
    size = big.stat().st_size
    start = random.randrange(0, size - 70000)
    end = start + random.randrange(1, 65536)
    status, headers, body, _ = _get(port, "/big", {"Range": f"bytes={start}-{end}"})
    with big.open("rb") as f:
        f.seek(start)
        want = f.read(end - start + 1)
    return status == 206 and body == want and headers.get("Content-Range") == f"bytes {start}-{end}/{size}"


def test_tls_soak(tmp_path):
    seconds = int(os.environ.get("AISIGNX_SOAK_SECONDS") or 300)
    cert_dir = tmp_path / "tls"
    fp = _write_cert(cert_dir)
    big = tmp_path / "big.bin"
    big_sha = _big_file(big)
    proc, port = _start_server(tmp_path, cert_dir, big)
    stop = threading.Event()
    load = _Load(port, stop)
    report = {"seconds": seconds, "threads": THREADS, "downloads": [], "ranges_ok": 0, "ranges_bad": 0,
              "reloads": [], "stats": []}
    try:
        for i in range(STREAMS):
            load.sse.append([0, 0.0, None])
            load.spawn(load.sse_client, i)
        load.spawn(load.silent_clients)
        for _ in range(HALF_HANDSHAKE):
            load.spawn(load.half_handshake)
        for _ in range(SLOW_READERS):
            load.spawn(load.slow_reader)
        load.spawn(load.prober)

        started = time.monotonic()
        next_dl = started + 10
        next_reload = started + 60
        next_stats = started + 5
        while time.monotonic() - started < seconds:
            now = time.monotonic()
            if now >= next_stats:
                next_stats = now + 30
                report["stats"].append(json.loads(_get(port, "/stats")[2]))
            if now >= next_dl:
                next_dl = now + 30
                report["downloads"].append(_download(port, big_sha))
                for _ in range(5):
                    report["ranges_ok" if _range_ok(port, big) else "ranges_bad"] += 1
            if now >= next_reload:
                next_reload = now + 60
                fp = _write_cert(cert_dir)
                t0 = time.monotonic()
                seen = None
                while time.monotonic() - t0 < 15:
                    if _get(port, "/ping")[3] == fp:
                        seen = round(time.monotonic() - t0, 1)
                        break
                    time.sleep(0.5)
                report["reloads"].append(seen)
            time.sleep(0.5)

        stop.set()
        for t in load.threads:
            t.join(timeout=40)
        deadline = time.monotonic() + 30
        final = json.loads(_get(port, "/stats")[2])
        while final["idle"] < THREADS - 1 and time.monotonic() < deadline:  # the /stats request itself uses one
            time.sleep(1)
            final = json.loads(_get(port, "/stats")[2])
        report["final"] = final
    finally:
        stop.set()
        proc.kill()
        proc.wait(timeout=10)

    latencies = [p[0] for p in load.probes if p[0] is not None]
    report.update({
        "sse_events_min": min(s[0] for s in load.sse),
        "sse_max_gap": round(max(s[1] for s in load.sse), 2),
        "sse_errors": [s[2] for s in load.sse if s[2]],
        "probes": len(load.probes),
        "probe_failures": [p[1] for p in load.probes if p[0] is None][:10],
        "probe_p50": round(statistics.median(latencies), 3),
        "probe_p99": round(sorted(latencies)[int(len(latencies) * 0.99) - 1], 3),
        "probe_max": round(max(latencies), 3),
        "silent_reopened": load.silent_reopened,
        "half_handshake_reopened": load.half_reopened,
        "slow_reader_mb": round(load.slow_bytes / 1024 / 1024, 1),
        "errors": load.errors[:10],
    })
    text = json.dumps(report, indent=2)
    print(text)
    if os.environ.get("AISIGNX_SOAK_REPORT"):
        Path(os.environ["AISIGNX_SOAK_REPORT"]).write_text(text, encoding="utf-8")

    assert not report["sse_errors"]
    assert report["sse_events_min"] >= seconds * 0.9
    assert report["sse_max_gap"] < 5
    assert not report["probe_failures"]
    assert report["probe_p99"] < 1.0 and report["probe_max"] < 3.0
    assert report["downloads"] and all(d["ok"] for d in report["downloads"])
    assert min(d["mb_per_s"] for d in report["downloads"]) > 20
    assert report["ranges_ok"] and not report["ranges_bad"]
    assert all(r is not None and r < 10 for r in report["reloads"])
    assert report["half_handshake_reopened"] > 0 and report["slow_reader_mb"] > 0
    assert not report["errors"]
    first = report["stats"][0]
    assert report["final"]["threads"] <= first["threads"]           # no thread leak
    assert report["final"]["idle"] >= THREADS - 1                    # every worker free again
    assert max(s["waiting"] for s in report["stats"]) <= webserver.MAX_IDLE_CONNECTIONS


def test_stock_cheroot_stalls_accept(tmp_path):
    """Why aisignx.webserver exists: with cheroot's own adapter one silent client blocks every new
    connection for the socket timeout (5 seconds here), because the handshake runs while accepting."""
    cert_dir = tmp_path / "tls"
    _write_cert(cert_dir)
    big = tmp_path / "small.bin"
    big.write_bytes(b"x")
    proc, port = _start_server(tmp_path, cert_dir, big, stock=True)
    try:
        assert _get(port, "/ping")[0] == 200
        with socket.create_connection(("127.0.0.1", port)):
            time.sleep(0.3)
            t0 = time.monotonic()
            assert _get(port, "/ping", timeout=30)[0] == 200
            stalled = time.monotonic() - t0
    finally:
        proc.kill()
        proc.wait(timeout=10)
    print(f"stock cheroot: /ping took {stalled:.1f} s behind one silent client")
    assert stalled > 3
