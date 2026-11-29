"""tools/release-sign.py and the server's check of release.json, with throwaway keys only.

The passphrase comes from the tool's ask_passphrase hook, replaced here; the tool has no
environment variable or flag for it.
"""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from aisignx.updates import service

TOOL = Path(__file__).resolve().parents[2] / "tools" / "release-sign.py"
PASS = b"correct horse battery staple"


@pytest.fixture
def tool(monkeypatch):
    spec = importlib.util.spec_from_file_location("release_sign", TOOL)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    monkeypatch.setattr(mod, "ask_passphrase", lambda confirm: PASS)
    return mod


def _keygen(tool, tmp_path, name, pub_file):
    out = tmp_path / name
    tool.keygen(out, add=True, pub_file=pub_file)
    return out


def test_keygen_writes_an_encrypted_key_and_refuses_to_overwrite(tool, tmp_path):
    pub_file = tmp_path / "update_key.pub"
    out = _keygen(tool, tmp_path, "a.key", pub_file)
    pem = out.read_bytes()
    assert b"ENCRYPTED PRIVATE KEY" in pem and PASS not in pem
    assert tool.read_public_keys(pub_file) == [(tmp_path / "a.key.pub").read_text().strip()]
    with pytest.raises(tool.Fail, match="refusing to overwrite"):
        tool.keygen(out, add=True, pub_file=pub_file)
    assert out.read_bytes() == pem


def test_wrong_passphrase_cannot_open_the_key(tool, tmp_path, monkeypatch):
    out = _keygen(tool, tmp_path, "a.key", tmp_path / "k.pub")
    monkeypatch.setattr(tool, "ask_passphrase", lambda confirm: b"wrong passphrase!!")
    with pytest.raises(tool.Fail, match="wrong passphrase"):
        tool.load_private(str(out))


def test_passphrase_prompt_needs_two_matching_long_entries(tool, monkeypatch):
    spec = importlib.util.spec_from_file_location("release_sign_raw", TOOL)
    raw = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(raw)
    answers = iter(["short"])
    monkeypatch.setattr(raw.getpass, "getpass", lambda prompt: next(answers))
    with pytest.raises(raw.Fail, match="at least"):
        raw.ask_passphrase(confirm=True)
    answers = iter(["a long passphrase 1", "a long passphrase 2"])
    with pytest.raises(raw.Fail, match="differ"):
        raw.ask_passphrase(confirm=True)
    answers = iter(["a long passphrase 1", "a long passphrase 1"])
    assert raw.ask_passphrase(confirm=True) == b"a long passphrase 1"


def test_at_most_two_keys(tool, tmp_path):
    pub_file = tmp_path / "update_key.pub"
    pub_file.write_text("# comment\n")
    _keygen(tool, tmp_path, "current.key", pub_file)
    _keygen(tool, tmp_path, "next.key", pub_file)
    assert len(tool.read_public_keys(pub_file)) == 2 and len(service.public_keys(pub_file)) == 2
    with pytest.raises(tool.Fail, match="already holds 2"):
        _keygen(tool, tmp_path, "third.key", pub_file)
    assert not (tmp_path / "third.key").exists()
    # A hand-edited file with three keys is not trusted at all.
    pub_file.write_text(pub_file.read_text() + (tmp_path / "current.key.pub").read_text())
    assert service.public_keys(pub_file) == []


def _setup_exe(tmp_path, version="3.1.0"):
    exe = tmp_path / f"AiSignX-Server-Setup-{version}.exe"
    exe.write_bytes(b"MZ fake setup program" * 100)
    return exe


def test_manifest_is_signed_and_either_key_verifies(tool, tmp_path, monkeypatch):
    pub_file = tmp_path / "update_key.pub"
    current = _keygen(tool, tmp_path, "current.key", pub_file)
    nxt = _keygen(tool, tmp_path, "next.key", pub_file)
    monkeypatch.setattr(tool, "PUB", pub_file)
    monkeypatch.setattr(service, "KEY_FILE", pub_file)
    exe = _setup_exe(tmp_path)
    for key in (current, nxt):
        out = tool.manifest(exe, None, "3.0.0", str(key), None)
        data, sig = out.read_bytes(), out.with_name("release.json.sig").read_text()
        info = json.loads(data)
        assert info == {"version": "3.1.0", "file": exe.name, "sha256": hashlib.sha256(exe.read_bytes()).hexdigest(),
                        "size": exe.stat().st_size, "min_from": "3.0.0"}
        assert service.verify_manifest(data, sig) == info
        tool.verify(out, pub_file)
    assert service.verify_manifest(data.replace(b"3.0.0", b"2.0.0"), sig) is None
    exe.write_bytes(b"changed")
    with pytest.raises(tool.Fail, match="does not match"):
        tool.verify(out, pub_file)


def test_a_retired_or_foreign_key_is_refused(tool, tmp_path, monkeypatch):
    pub_file = tmp_path / "update_key.pub"
    mine = _keygen(tool, tmp_path, "mine.key", pub_file)
    foreign = _keygen(tool, tmp_path, "foreign.key", tmp_path / "other.pub")
    monkeypatch.setattr(service, "KEY_FILE", pub_file)
    out = tool.manifest(_setup_exe(tmp_path), None, "3.0.0", str(foreign), None)
    assert service.verify_manifest(out.read_bytes(), out.with_name("release.json.sig").read_text()) is None
    with pytest.raises(tool.Fail, match="BAD"):
        tool.verify(out, pub_file)
    assert service.verify(b"x", base64.b64encode(tool.load_private(str(mine)).sign(b"x")).decode())


def test_manifest_rejects_bad_versions(tool, tmp_path):
    exe = _setup_exe(tmp_path)
    with pytest.raises(tool.Fail, match="must not be newer"):
        tool.build_manifest(exe, None, "3.2.0")
    with pytest.raises(tool.Fail, match="not a version"):
        tool.build_manifest(exe, "3.1", "3.0.0")
    odd = tmp_path / "setup.exe"
    odd.write_bytes(b"x")
    with pytest.raises(tool.Fail, match="pass --version"):
        tool.build_manifest(odd, None, "3.0.0")
    assert tool.build_manifest(odd, "3.1.0", "3.1.0")["version"] == "3.1.0"


def test_server_manifest_check_rejects_malformed_fields():
    key = Ed25519PrivateKey.generate()
    good = {"version": "3.1.0", "file": "AiSignX-Server-Setup-3.1.0.exe", "sha256": "a" * 64, "size": 10, "min_from": "3.0.0"}

    def signed(d):
        data = json.dumps(d).encode()
        return data, base64.b64encode(key.sign(data)).decode()

    assert service.verify_manifest(*signed(good), key=key.public_key()) == good
    for bad in ({"file": "..\\evil.exe"}, {"sha256": "xyz"}, {"size": "10"}, {"size": True}, {"min_from": "3.2.0"},
                {"version": "3.1.0rc1"}, {"version": "3.1.0\n"}, {"file": "AiSignX-Server-Setup-3.1.0.exe\n"},
                {"version": "١.2.3"}, {"min_from": "٣.0.0"}):
        assert service.verify_manifest(*signed(dict(good, **bad)), key=key.public_key()) is None
    assert service.verify_manifest(b"[1]", base64.b64encode(key.sign(b"[1]")).decode(), key=key.public_key()) is None


def test_key_file_with_a_bom_still_works_and_non_ascii_is_refused(tmp_path):
    pub = Ed25519PrivateKey.generate().public_key().public_bytes_raw()
    line = base64.b64encode(pub)
    f = tmp_path / "update_key.pub"
    f.write_bytes(b"\xef\xbb\xbf# current key\r\n" + line + b"\r\n")
    assert len(service.public_keys(f)) == 1
    f.write_bytes("# clé\n".encode() + line + b"\n")
    assert service.public_keys(f) == []
    assert service.public_keys(tmp_path / "missing.pub") == []


def test_shipped_key_file_parses():
    keys = service.public_keys()
    assert len(keys) <= 2
    assert (service.public_key() is None) == (not keys)
