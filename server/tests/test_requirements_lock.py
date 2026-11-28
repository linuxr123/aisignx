"""The dependency locks are exact and hashed, and test tools stay out of the server install.

requirements.txt and requirements-dev.txt are compiled from the .in files by tools/lock-deps.ps1.
"""
import re
from pathlib import Path

import pytest

SERVER = Path(__file__).resolve().parents[1]
ROOT = SERVER.parent
NAME = re.compile(r"^([A-Za-z0-9][A-Za-z0-9._-]*)")


def _entries(filename):
    """Each requirement in a pip-compile style lock: (name, full logical line with continuations)."""
    lines = (SERVER / filename).read_text(encoding="utf-8").splitlines()
    entries, current = [], None
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if current is not None and raw[:1].isspace():
            current += " " + line.rstrip("\\").strip()
            continue
        if current is not None:
            entries.append(current)
        current = line.rstrip("\\").strip()
    if current is not None:
        entries.append(current)
    out = []
    for entry in entries:
        assert not entry.startswith("-"), f"unexpected option in {filename}: {entry}"
        match = NAME.match(entry)
        assert match, f"cannot read {entry!r} in {filename}"
        out.append((match.group(1).lower().replace("_", "-"), entry))
    return out


def _names(filename):
    return {name for name, _ in _entries(filename)}


@pytest.mark.parametrize("filename", ["requirements.txt", "requirements-dev.txt"])
def test_every_requirement_is_pinned_and_hashed(filename):
    entries = _entries(filename)
    assert entries
    for name, entry in entries:
        spec = entry.split("--hash")[0].split(";")[0].strip()
        assert re.fullmatch(r"[A-Za-z0-9._-]+==[A-Za-z0-9.+!-]+", spec), f"{name} is not pinned with ==: {spec}"
        assert re.search(r"--hash=sha256:[0-9a-f]{64}", entry), f"{name} has no --hash in {filename}"


def test_runtime_lock_lists_packaging_and_no_test_tools():
    names = _names("requirements.txt")
    assert "packaging" in names          # imported by updates/, downloads/ and provision/
    assert "pytest" not in names
    assert "pip-audit" not in names


def test_dev_lock_has_the_test_tools_and_every_runtime_package():
    runtime, dev = _names("requirements.txt"), _names("requirements-dev.txt")
    assert {"pytest", "pip-audit"} <= dev
    assert runtime <= dev


def _pin(entry):
    return entry.split("--hash")[0].split(";")[0].strip().lower()


def test_dev_lock_uses_the_same_versions_as_the_runtime_lock():
    dev = {}
    for name, entry in _entries("requirements-dev.txt"):
        dev.setdefault(name, set()).add(_pin(entry))
    for name, entry in _entries("requirements.txt"):
        assert _pin(entry) in dev[name], name


def test_sources_and_lock_script_exist():
    runtime_in = (SERVER / "requirements.in").read_text(encoding="utf-8")
    dev_in = (SERVER / "requirements-dev.in").read_text(encoding="utf-8")
    assert re.search(r"^packaging\b", runtime_in, re.M)
    assert not re.search(r"^pytest\b", runtime_in, re.M)
    assert re.search(r"^-r requirements\.in$", dev_in, re.M)
    assert re.search(r"^pytest\b", dev_in, re.M)
    script = (ROOT / "tools" / "lock-deps.ps1").read_text(encoding="utf-8")
    for flag in ("--universal", "--generate-hashes", "--python-version"):
        assert flag in script


def test_installers_require_hashes():
    assert "--require-hashes" in (ROOT / "Dockerfile").read_text(encoding="utf-8")
    sh = (ROOT / "scripts" / "install-server.sh").read_text(encoding="utf-8")
    assert re.search(r"pip install .*--require-hashes -r \"\$APP/requirements\.txt\"", sh)
    ps = (ROOT / "scripts" / "install-server.ps1").read_text(encoding="utf-8")
    assert re.search(r"pip install .*--require-hashes -r \(Join-Path \$App 'requirements\.txt'\)", ps)


def test_development_installers_use_the_dev_lock():
    # The dev lock has the runtime pins plus pytest, so the tests run in a fresh development environment.
    ps = (ROOT / "scripts" / "install.ps1").read_text(encoding="utf-8")
    sh = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
    assert re.search(r"pip install .*--require-hashes -r \(Join-Path \$Server 'requirements-dev\.txt'\)", ps)
    assert re.search(r"pip install .*--require-hashes -r \"\$SERVER/requirements-dev\.txt\"", sh)
    for text in (ps, sh):
        assert "--upgrade pip" not in text
        assert not re.search(r"-r [^\n]*requirements\.txt", text)


def test_lock_script_splits_comma_separated_upgrades():
    # powershell -File passes "-Upgrade pillow,waitress" as one string.
    script = (ROOT / "tools" / "lock-deps.ps1").read_text(encoding="utf-8")
    assert "-split '[,\\s]+'" in script
    assert "ValueFromRemainingArguments" in script                    # -Upgrade pillow waitress
    assert "-Upgrade pillow,waitress" in script
    assert "--upgrade-package" in script
