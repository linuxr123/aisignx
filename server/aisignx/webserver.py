"""The production web server: cheroot, with HTTPS from Python's own ssl module.

`flask --app wsgi serve` and `python -m aisignx.service_entry` both use it. One process, one or
two listeners (plain HTTP and HTTPS), each with its own pool of worker threads.

Three changes to cheroot's defaults, each covered by tests/test_webserver.py and the soak test
(tests/test_tls_soak.py):

* The TLS handshake runs in a worker thread, not in the thread that accepts connections. Stock
  cheroot shakes hands while accepting, so one client that connects and stays silent stops every
  other client from connecting for the whole socket timeout.
* A new connection waits in the selector until the client sends something, so a silent client
  costs a socket, not a worker thread. At most MAX_IDLE_CONNECTIONS wait at once (Windows select()
  handles 512 sockets); past that the longest idle one is closed.
* The certificate can be replaced while serving: reload_if_changed() swaps in a new SSLContext when
  server.crt or server.key changes. Open connections keep the old one; new ones get the new one.

Proxy headers: cheroot passes X-Forwarded-* and Forwarded through untouched and sets REMOTE_ADDR
to the TCP peer. trust_proxies (installed by create_app) stays the only layer that applies them.
"""
from __future__ import annotations

import logging
import socket
import ssl
import threading
import time
import weakref
from pathlib import Path

from cheroot import errors
from cheroot import wsgi as cheroot_wsgi
from cheroot.connections import ConnectionManager
from cheroot.server import HTTPConnection
from cheroot.ssl.builtin import BuiltinSSLAdapter
from werkzeug.wsgi import FileWrapper

log = logging.getLogger("aisignx.webserver")

IDLE_TIMEOUT = 120          # seconds: an idle keep-alive connection, or a read or write that stalls (waitress used 120)
HANDSHAKE_TIMEOUT = 10      # seconds a client gets to finish the TLS handshake once it has started it
MAX_IDLE_CONNECTIONS = 400  # connections waiting for a request; Windows select() handles at most 512 sockets
RELOAD_CHECK_SECONDS = 30   # how often serve() looks for a new certificate
FILE_BLOCK = 256 * 1024     # bytes per write for downloads (werkzeug's default of 8 KB is slow through TLS)


def make_context(cert_file: str | Path, key_file: str | Path) -> ssl.SSLContext:
    """A server SSLContext: TLS 1.2 or newer, Python's default ciphers, HTTP/1.1 only."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(str(cert_file), str(key_file))
    ctx.set_alpn_protocols(["http/1.1"])
    return ctx


class TLSAdapter(BuiltinSSLAdapter):
    """cheroot's adapter, with the handshake left to the worker thread and a replaceable context."""

    def __init__(self, cert_file: str | Path, key_file: str | Path):
        super().__init__(str(cert_file), str(key_file))
        self.cert_file, self.key_file = Path(cert_file), Path(key_file)
        self.context = make_context(self.cert_file, self.key_file)
        self._stamp = self._file_stamp()
        self._lock = threading.Lock()
        _ADAPTERS.add(self)

    def _file_stamp(self):
        try:
            return tuple((p.stat().st_mtime_ns, p.stat().st_size) for p in (self.cert_file, self.key_file))
        except OSError:
            return None

    def wrap(self, sock):
        """Wrap without a handshake: _Connection.communicate() does it in a worker thread."""
        try:
            tls = self.context.wrap_socket(sock, server_side=True, do_handshake_on_connect=False)
        except OSError as exc:  # the client went away already
            raise errors.FatalSSLAlert(*exc.args) from exc
        return tls, {"wsgi.url_scheme": "https", "HTTPS": "on"}

    def reload(self) -> None:
        """Load the certificate and key again now. Raises (and keeps the old context) when they do not load."""
        with self._lock:
            stamp = self._file_stamp()
            self.context = make_context(self.cert_file, self.key_file)
            self._stamp = stamp
        log.info("Loaded the HTTPS certificate again from %s", self.cert_file)

    def reload_if_changed(self) -> bool:
        """Reload when server.crt or server.key changed since the last load. True when a new one is in use.
        A pair that does not load (say the key is written and the certificate not yet) keeps the old context
        and is tried again on the next call."""
        stamp = self._file_stamp()
        if stamp is None or stamp == self._stamp:
            return False
        try:
            self.reload()
        except (OSError, ssl.SSLError, ValueError) as exc:
            log.warning("The new HTTPS certificate in %s does not load yet (%s); still using the old one.",
                        self.cert_file.parent, exc)
            return False
        return True


_ADAPTERS: "weakref.WeakSet[TLSAdapter]" = weakref.WeakSet()


def reload_all() -> int:
    """Load a new certificate now in every HTTPS listener of this process whose files changed (the jobs loop calls
    this after renewing, instead of waiting for the next RELOAD_CHECK_SECONDS check). Returns how many reloaded."""
    return sum(1 for tls in list(_ADAPTERS) if tls.reload_if_changed())


class _Connection(HTTPConnection):
    """Does the TLS handshake, with its own timeout, before reading the first request."""

    _tls_ready = False

    def communicate(self):
        if not self._tls_ready and isinstance(self.socket, ssl.SSLSocket):
            try:
                self.socket.settimeout(HANDSHAKE_TIMEOUT)
                self.socket.do_handshake()
                self.socket.settimeout(self.server.timeout)
            except (OSError, ValueError) as exc:  # ssl.SSLError and timeouts are OSErrors
                log.debug("TLS handshake with %s failed: %s", getattr(self, "remote_addr", "?"), exc)
                return False  # the worker closes the connection
            self._tls_ready = True
        return super().communicate()

    def close(self):
        # A write that failed (the client went away) leaves bytes in the writer; cheroot never closes it,
        # so the garbage collector would try to flush them into the closed socket and print a traceback.
        try:
            del self.wfile._write_buf[:]
        except AttributeError:
            pass
        super().close()


class _Connections(ConnectionManager):
    """New connections wait in the selector, like idle keep-alive ones, until the client sends something."""

    def _from_server_socket(self, server_socket):
        conn = super()._from_server_socket(server_socket)
        if conn is not None:
            self._make_room()
            self.put(conn)
        return None  # nothing for the caller to hand to a worker now

    def _make_room(self) -> None:
        idle = [(c.last_used or 0.0, fd, c) for fd, c in self._selector.connections if c is not self.server]
        for _, fd, conn in sorted(idle, key=lambda item: item[0])[:max(0, len(idle) - MAX_IDLE_CONNECTIONS + 1)]:
            self._selector.unregister(fd)
            conn.close()


def _with_big_file_blocks(app):
    """Downloads go out in FILE_BLOCK pieces instead of werkzeug's 8 KB (cheroot has no wsgi.file_wrapper)."""
    def wrapped(environ, start_response):
        environ.setdefault("wsgi.file_wrapper", lambda f, size=FILE_BLOCK: FileWrapper(f, max(size, FILE_BLOCK)))
        return app(environ, start_response)
    return wrapped


class Server(cheroot_wsgi.Server):
    ConnectionClass = _Connection
    keep_alive_conn_limit = MAX_IDLE_CONNECTIONS

    def __init__(self, app, host: str, port: int, threads: int, tls: TLSAdapter | None = None):
        super().__init__((host, port), _with_big_file_blocks(app), numthreads=threads, max=threads,
                         request_queue_size=socket.SOMAXCONN, timeout=IDLE_TIMEOUT, shutdown_timeout=5)
        self.ssl_adapter = tls
        self.label = f"{'https' if tls else 'http'}://{host}:{port}"

    def prepare(self):
        super().prepare()
        stock, self._connections = self._connections, _Connections(self)
        stock.close()  # closes only stock cheroot's selector, not the listening socket

    def error_log(self, msg="", level=logging.INFO, traceback=False):
        log.log(level if level > logging.INFO else logging.DEBUG, "%s: %s", self.label, msg, exc_info=traceback)


def serve(servers: list[Server], tls: TLSAdapter | None = None, stop: threading.Event | None = None) -> None:
    """Bind every listener (a port in use fails here, before any serves), then serve until Ctrl+C or `stop`."""
    stop = stop or threading.Event()
    prepared: list[Server] = []
    try:
        for srv in servers:
            srv.prepare()
            prepared.append(srv)
        workers = [threading.Thread(target=srv.serve, name=f"aisignx-{srv.label}", daemon=True) for srv in prepared]
        for t in workers:
            t.start()
        next_check = time.monotonic() + RELOAD_CHECK_SECONDS
        while not stop.wait(1.0):  # short waits: Ctrl+C is only seen between them on Windows
            if not all(t.is_alive() for t in workers):
                log.error("A listener stopped; shutting down.")
                break
            if tls and time.monotonic() >= next_check:
                next_check = time.monotonic() + RELOAD_CHECK_SECONDS
                tls.reload_if_changed()
    except KeyboardInterrupt:
        pass
    finally:
        for srv in prepared:
            srv.stop()
