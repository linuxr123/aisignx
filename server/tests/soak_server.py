"""The server half of tests/test_tls_soak.py, run in its own process so the load does not share its GIL.

python soak_server.py <cert> <key> <big file> <threads> <port file> [stock]

Serves a small Flask app with aisignx.webserver over HTTPS on 127.0.0.1 (a free port, written to the
port file): /ping, /sse (one event a second, like a screen's live-update stream), /big (send_file, with
Range) and /stats (threads, idle workers, waiting connections). "stock" serves with cheroot's own
server and SSL adapter instead, to show the accept stall that aisignx.webserver avoids.
"""
import json
import sys
import threading
import time
from pathlib import Path

from flask import Flask, Response, jsonify, send_file


def main(argv):
    cert, key, big, threads, port_file = argv[:5]
    stock = len(argv) > 5 and argv[5] == "stock"
    threads = int(threads)
    app = Flask(__name__)
    holder = {}

    @app.get("/ping")
    def ping():
        return "ok"

    @app.get("/sse")
    def sse():
        def events():
            n = 0
            while True:
                n += 1
                yield f"data: {n}\n\n"
                time.sleep(1)
        return Response(events(), mimetype="text/event-stream", headers={"Cache-Control": "no-store"})

    @app.get("/big")
    def big_file():
        return send_file(big, mimetype="application/octet-stream", conditional=True)

    @app.get("/stats")
    def stats():
        srv = holder["srv"]
        return jsonify(threads=threading.active_count(), idle=srv.requests.idle,
                       waiting=len(srv._connections._selector) - 1)

    if stock:
        from cheroot import wsgi
        from cheroot.ssl.builtin import BuiltinSSLAdapter
        srv = wsgi.Server(("127.0.0.1", 0), app, numthreads=threads, max=threads, timeout=5)
        srv.ssl_adapter = BuiltinSSLAdapter(cert, key)
        holder["srv"] = srv
        srv.prepare()
        Path(port_file).write_text(json.dumps({"port": srv.bind_addr[1]}))
        srv.serve()
        return

    from aisignx import webserver
    webserver.RELOAD_CHECK_SECONDS = 2
    tls = webserver.TLSAdapter(cert, key)
    srv = webserver.Server(app, "127.0.0.1", 0, threads, tls)
    holder["srv"] = srv
    orig_prepare = srv.prepare

    def prepare():
        orig_prepare()
        Path(port_file).write_text(json.dumps({"port": srv.bind_addr[1]}))
    srv.prepare = prepare
    webserver.serve([srv], tls)


if __name__ == "__main__":
    main(sys.argv[1:])
