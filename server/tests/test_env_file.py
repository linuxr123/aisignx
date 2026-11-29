"""Settings come from exactly one file: AISIGNX_ENV_FILE when set, else server/.env. No search up the tree."""
import os

import pytest

import aisignx
from aisignx import create_app, load_env_file


@pytest.fixture(autouse=True)
def clean_environ(monkeypatch):
    """load_dotenv writes os.environ directly; put it back as it was after each test."""
    before = dict(os.environ)
    monkeypatch.delenv("AISIGNX_ENV_FILE", raising=False)
    yield
    for key in set(os.environ) - set(before):
        del os.environ[key]
    os.environ.update(before)


@pytest.fixture
def default_file(tmp_path, monkeypatch):
    path = tmp_path / "server" / ".env"
    path.parent.mkdir()
    monkeypatch.setattr(aisignx, "DEFAULT_ENV_FILE", path)
    return path


def test_named_file_is_read_and_server_env_is_not(tmp_path, default_file, monkeypatch):
    default_file.write_text("AISIGNX_T_A=default\nAISIGNX_T_B=default\n", encoding="utf-8")
    named = tmp_path / "aisignx.env"
    named.write_text("AISIGNX_T_A=named\n", encoding="utf-8")
    monkeypatch.setenv("AISIGNX_ENV_FILE", str(named))
    assert load_env_file() == named
    assert os.environ["AISIGNX_T_A"] == "named"
    assert "AISIGNX_T_B" not in os.environ


def test_server_env_is_read_when_no_file_is_named(default_file):
    default_file.write_text("AISIGNX_T_A=default\n", encoding="utf-8")
    assert load_env_file() == default_file
    assert os.environ["AISIGNX_T_A"] == "default"


def test_no_search_up_the_folder_tree(tmp_path, default_file, monkeypatch):
    (tmp_path / ".env").write_text("AISIGNX_T_A=parent\n", encoding="utf-8")
    (default_file.parent / "sub").mkdir()
    monkeypatch.chdir(default_file.parent / "sub")
    assert load_env_file() is None              # server/.env does not exist here
    assert "AISIGNX_T_A" not in os.environ


def test_environment_wins_over_the_file(default_file, monkeypatch):
    default_file.write_text("AISIGNX_T_A=file\n", encoding="utf-8")
    monkeypatch.setenv("AISIGNX_T_A", "environment")
    load_env_file()
    assert os.environ["AISIGNX_T_A"] == "environment"


def test_a_named_file_that_is_missing_stops_start_up(tmp_path, default_file, monkeypatch):
    default_file.write_text("AISIGNX_T_A=default\n", encoding="utf-8")
    monkeypatch.setenv("AISIGNX_ENV_FILE", str(tmp_path / "typo.env"))
    with pytest.raises(RuntimeError, match="typo.env"):
        create_app()
    assert "AISIGNX_T_A" not in os.environ


def test_create_app_takes_its_settings_from_the_named_file(tmp_path, default_file, monkeypatch):
    instance = tmp_path / "data" / "instance"
    named = tmp_path / "aisignx.env"
    named.write_text(f"AISIGNX_INSTANCE_DIR={instance}\nAISIGNX_MAX_STREAMS=7\nAISIGNX_HTTPS_PORT=8443\n"
                     "AISIGNX_SECRET_KEY=from-file\n", encoding="utf-8")
    monkeypatch.setenv("AISIGNX_ENV_FILE", str(named))
    app = create_app({"TESTING": True})
    assert os.path.samefile(app.instance_path, instance)
    assert app.config["PLAYER_MAX_STREAMS"] == 7
    assert app.config["HTTPS_PORT"] == 8443 and app.config["HTTP_PORT"] == 5000
    assert app.config["TLS_DIR"] == str(instance.parent / "tls")


@pytest.mark.parametrize("value, port", [("", None), ("0", None), ("8443", 8443)])
def test_https_port_setting(monkeypatch, tmp_path, value, port):
    monkeypatch.setenv("AISIGNX_INSTANCE_DIR", str(tmp_path / "instance"))
    monkeypatch.setenv("AISIGNX_HTTPS_PORT", value)
    assert create_app({"TESTING": True}).config["HTTPS_PORT"] == port


@pytest.mark.parametrize("value", ["abc", "70000", "-1"])
def test_a_bad_port_stops_start_up(monkeypatch, tmp_path, value):
    monkeypatch.setenv("AISIGNX_INSTANCE_DIR", str(tmp_path / "instance"))
    monkeypatch.setenv("AISIGNX_HTTPS_PORT", value)
    with pytest.raises(ValueError, match="AISIGNX_HTTPS_PORT"):
        create_app({"TESTING": True})
