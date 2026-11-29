"""python -m aisignx.service_entry: a first start on an empty data folder, and the starts after it."""
import logging
import os
import re
import sqlite3

import pytest

from aisignx import service_entry
from aisignx.https import certs
from aisignx.setup import link


@pytest.fixture
def data(tmp_path, monkeypatch):
    """An empty data folder and a settings file naming it, as the installer writes them."""
    before = dict(os.environ)
    folder = tmp_path / "ProgramData" / "AiSignX"
    env_file = tmp_path / "config" / "aisignx.env"
    env_file.parent.mkdir(parents=True)
    env_file.write_text(f"AISIGNX_INSTANCE_DIR={folder / 'instance'}\nAISIGNX_HTTPS_PORT=8443\n"
                        "AISIGNX_JOBS=0\nAISIGNX_SCHEDULE_TICKER=0\n", encoding="utf-8")
    monkeypatch.setenv("AISIGNX_ENV_FILE", str(env_file))
    monkeypatch.setattr(link, "lan_ipv4", lambda: ["192.168.1.20"])
    apps = []
    yield folder, apps
    for app in apps:
        with app.app_context():
            from aisignx.extensions import db
            db.engine.dispose()
    for name in ("aisignx", "waitress"):  # the service's log file handler, so the folder can be deleted
        logger = logging.getLogger(name)
        for handler in [h for h in logger.handlers if getattr(h, "_aisignx", False)]:
            logger.removeHandler(handler)
            handler.close()
    for key in set(os.environ) - set(before):
        del os.environ[key]
    os.environ.update(before)


def _start(apps, argv=()):
    calls = []

    def fake_serve(app, *args):
        apps.append(app)
        calls.append(args)
    return service_entry.main(list(argv), serve=fake_serve), calls


def test_first_start_migrates_makes_a_certificate_and_prints_the_setup_link(data, capsys):
    folder, apps = data
    code, calls = _start(apps)
    assert code == 0
    assert calls == [("0.0.0.0", 5000, 8443, None)]
    out = capsys.readouterr().out
    tokens = re.findall(r"https://192\.168\.1\.20:8443/setup/\?token=(\S+)", out)
    assert len(tokens) == 1
    assert re.search(r"https://localhost:8443/setup/\?token=", out)
    assert "SHA-256 fingerprint" in out

    with sqlite3.connect(folder / "instance" / "aisignx.db") as conn:
        assert conn.execute("select version_num from alembic_version").fetchone()
        assert conn.execute("select count(*) from users").fetchone() == (0,)
    info = certs.current(folder / "tls")
    assert info and info["has_key"]
    assert {"localhost", "127.0.0.1", "192.168.1.20"} <= set(info["names"])
    assert (folder / "instance" / link.FILE_NAME).is_file()

    # The next start keeps the certificate (screens pin it) and replaces the link.
    cert = (folder / "tls" / certs.CERT_FILE).read_bytes()
    code, _ = _start(apps)
    out = capsys.readouterr().out
    assert code == 0 and "SHA-256 fingerprint" not in out
    assert (folder / "tls" / certs.CERT_FILE).read_bytes() == cert
    assert re.findall(r"https://192\.168\.1\.20:8443/setup/\?token=(\S+)", out) != tokens


def test_no_setup_link_once_an_admin_exists(data, capsys):
    folder, apps = data
    _start(apps)
    capsys.readouterr()
    from aisignx.extensions import db
    from aisignx.models import User
    with apps[0].app_context():
        user = User(username="admin", role="admin", is_active_flag=True)
        user.set_password("correct-horse-battery")
        db.session.add(user)
        db.session.commit()
    code, _ = _start(apps)
    assert code == 0
    assert "Finish setup" not in capsys.readouterr().out


def test_http_only_makes_no_certificate(data, capsys):
    folder, apps = data
    code, calls = _start(apps, ["--https-port", "0", "--http-port", "5080"])
    assert code == 0 and calls == [("0.0.0.0", 5080, None, None)]
    assert re.search(r"^  http://192\.168\.1\.20:5080/setup/\?token=", capsys.readouterr().out, re.M)
    assert not (folder / "tls").exists()


def test_nothing_to_serve(data, capsys):
    _, apps = data
    code, calls = _start(apps, ["--https-port", "0", "--http-port", "0"])
    assert code == 2 and not calls
    assert "Nothing to serve" in capsys.readouterr().err
