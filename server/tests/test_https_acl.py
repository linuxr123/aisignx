"""Who may read the private key files (aisignx/https/acl.py). The Windows cases mock the access lists."""
import logging
import os
import subprocess
from pathlib import Path

import pytest

from aisignx.https import acl, certs

ADMIN_USER = "S-1-5-21-1-2-3-1001"          # an administrator running `flask https ...` or setup-nginx.ps1
INSTALL_TLS = (acl.ADMINS, [acl.SYSTEM, acl.ADMINS, acl.LOCAL_SERVICE])   # tls\ as install-server.ps1 leaves it


def test_a_private_folder_keeps_its_inherited_access_list():
    """An admin writes the key into the install's tls folder: LOCAL SERVICE (server and nginx) keeps read."""
    assert acl.plan(ADMIN_USER, INSTALL_TLS) is None


def test_a_folder_open_to_users_gets_an_explicit_list_with_the_server_account():
    access = ("S-1-5-21-9-9-9-500", [acl.SYSTEM, acl.ADMINS, "S-1-5-32-545", acl.CREATOR_OWNER, "S-1-5-80-77"])
    grants = acl.plan(ADMIN_USER, access)
    assert grants[:5] == [ADMIN_USER, acl.SYSTEM, acl.ADMINS, "S-1-5-21-9-9-9-500", acl.LOCAL_SERVICE]
    assert "S-1-5-80-77" in grants                      # a service account the folder hands its files keeps them
    assert not set(grants) & acl.BROAD_SIDS and acl.CREATOR_OWNER not in grants


def test_an_unreadable_folder_access_list_still_keeps_the_server_account():
    assert acl.plan(ADMIN_USER, None) == [ADMIN_USER, acl.SYSTEM, acl.ADMINS, acl.LOCAL_SERVICE]


@pytest.mark.parametrize("access, expect_icacls", [(INSTALL_TLS, False),
                                                  (("S-1-5-18", [acl.SYSTEM, "S-1-5-11"]), True)])
def test_store_as_another_account_keeps_local_service_able_to_read(monkeypatch, tmp_path, access, expect_icacls):
    """certs.store() run by an admin (not the server's account): the key never loses LOCAL SERVICE."""
    calls = []
    monkeypatch.setattr(acl.os, "name", "nt")
    monkeypatch.setattr(acl, "own_sid", lambda: ADMIN_USER)
    monkeypatch.setattr(acl, "folder_access", lambda folder: access)
    monkeypatch.setattr(subprocess, "run", lambda args, **kw: calls.append(args) or subprocess.CompletedProcess(args, 0))
    monkeypatch.setattr(Path, "is_file", lambda self: True if self.name == "icacls.exe" else os.path.isfile(self))
    cert_pem, key_pem = certs.make_self_signed(["localhost"])
    chain, key, _ = certs.check_pair(cert_pem, key_pem)
    certs.store(tmp_path, chain, key)
    assert (tmp_path / certs.KEY_FILE).is_file()
    if expect_icacls:
        assert len(calls) == 1 and "/inheritance:r" in calls[0]
        assert f"*{acl.LOCAL_SERVICE}:F" in calls[0] and f"*{ADMIN_USER}:F" in calls[0]
    else:
        assert calls == []                                # inherited from the private folder: LOCAL SERVICE has M


def test_a_failed_restriction_is_logged(monkeypatch, tmp_path, caplog):
    monkeypatch.setattr(certs.acl, "restrict", lambda path: False)
    with caplog.at_level(logging.WARNING, logger="aisignx.https"):
        certs._write_atomic(tmp_path / "server.key", b"key", 0o600)
    assert "Could not limit who may read" in caplog.text
    assert (tmp_path / "server.key").read_bytes() == b"key"


def test_root_on_linux_gives_the_key_to_the_folder_owner(monkeypatch, tmp_path):
    chowned = []
    monkeypatch.setattr(acl.os, "name", "posix")
    monkeypatch.setattr(acl.os, "geteuid", lambda: 0, raising=False)
    monkeypatch.setattr(acl.os, "chmod", lambda p, m: None)
    monkeypatch.setattr(acl.os, "stat", lambda p: os.stat_result((0o40700, 0, 0, 1, 998, 997, 0, 0, 0, 0)))
    monkeypatch.setattr(acl.os, "chown", lambda p, u, g: chowned.append((u, g)), raising=False)
    assert acl.restrict(tmp_path / "server.key") is True
    assert chowned == [(998, 997)]


@pytest.mark.skipif(os.name != "nt", reason="Windows access lists")
def test_folder_access_reads_a_real_folder(tmp_path):
    owner, sids = acl.folder_access(tmp_path)
    assert owner and owner.startswith("S-1-")
    assert acl.SYSTEM in sids or acl.ADMINS in sids or sids
    key = tmp_path / "k.key"
    key.write_bytes(b"x")
    assert acl.restrict(key) is True and key.read_bytes() == b"x"   # this account can still read it
