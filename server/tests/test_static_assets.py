"""Admin pages link versioned static files, cached for a year; player pages keep plain links."""
import re

from .conftest import make_csrf_app, make_user, login


def test_admin_pages_link_versioned_static_files(tmp_path, monkeypatch):
    app = make_csrf_app(tmp_path, monkeypatch, WTF_CSRF_ENABLED=False)
    make_user(app, "boss", "admin")
    client = app.test_client()
    login(client, "boss")
    page = client.get("/dashboard").get_data(as_text=True)
    css = re.search(r'href="(/static/css/app\.css\?v=\d+)"', page)
    assert css, "app.css should carry ?v="
    r = client.get(css.group(1))
    assert r.status_code == 200
    assert "immutable" in r.headers["Cache-Control"] and "max-age=31536000" in r.headers["Cache-Control"]


def test_login_page_is_versioned_and_plain_static_is_not_cached_long(tmp_path, monkeypatch):
    app = make_csrf_app(tmp_path, monkeypatch, WTF_CSRF_ENABLED=False)
    make_user(app, "boss", "admin")
    client = app.test_client()
    assert re.search(r'/static/css/app\.css\?v=\d+', client.get("/login").get_data(as_text=True))
    r = client.get("/static/css/app.css")
    assert "immutable" not in (r.headers.get("Cache-Control") or "")
