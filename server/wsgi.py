"""WSGI entry point.

Production:  flask --app wsgi serve [--host 0.0.0.0] [--port 5000] [--https-port 8443] [--threads N]
             (cheroot, with threads sized for the screens' live-update streams)
Service:     python -m aisignx.service_entry (migrate, certificate, setup link, serve)
Home/dev:    flask --app wsgi run
Run a single process: live push to screens only reaches streams in the same process.
"""
from aisignx import create_app

app = create_app()
