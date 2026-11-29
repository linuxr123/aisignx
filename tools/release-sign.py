#!/usr/bin/env python3
r"""Sign AiSignX releases so servers can verify them. Run this on YOUR machine only.

  server\.venv\Scripts\python.exe tools/release-sign.py keygen --out E:\aisignx-release.key [--no-add]
      Make an Ed25519 key pair. The private key is written encrypted with a passphrase
      (asked twice, never shown, never taken from the command line). The command refuses to
      overwrite an existing file. The public key is written next to it (.pub), printed, and
      added to server/aisignx/updates/update_key.pub, which holds at most two keys: the
      current one and the next one (skip that with --no-add). Commit update_key.pub.

  server\.venv\Scripts\python.exe tools/release-sign.py manifest AiSignX-Server-Setup-3.1.0.exe --min-from 3.0.0 --key E:\aisignx-release.key
      Writes release.json {version, file, sha256, size, min_from} next to the setup program
      and signs it (release.json.sig). The version comes from the file name unless --version
      is given. Upload the exe, release.json and release.json.sig to the GitHub release.

  server\.venv\Scripts\python.exe tools/release-sign.py sign FILE --key E:\aisignx-release.key
      Writes FILE.sig (base64 Ed25519 signature of the exact bytes of FILE).

  server\.venv\Scripts\python.exe tools/release-sign.py verify FILE
      Checks FILE against FILE.sig and the keys in update_key.pub (either key is accepted).
      For a release.json it also checks the setup program's size and SHA-256 when it is beside it.
"""
import argparse
import base64
import getpass
import hashlib
import json
import os
import re
import sys
from pathlib import Path

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey

PUB = Path(__file__).resolve().parents[1] / "server" / "aisignx" / "updates" / "update_key.pub"
MAX_KEYS = 2
MIN_PASSPHRASE = 12
_VERSION = re.compile(r"[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}")  # used with fullmatch
_SETUP_NAME = re.compile(r"AiSignX-Server-Setup-([0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6})\.exe", re.IGNORECASE)


class Fail(Exception):
    pass


# --- Passphrase (tests replace ask_passphrase; there is no environment variable or flag) ------

def ask_passphrase(confirm: bool) -> bytes:
    first = getpass.getpass("Passphrase for the release key: ")
    if confirm:
        if len(first) < MIN_PASSPHRASE:
            raise Fail(f"Use a passphrase of at least {MIN_PASSPHRASE} characters.")
        if getpass.getpass("Same passphrase again: ") != first:
            raise Fail("The two passphrases differ; nothing was written.")
    if not first:
        raise Fail("No passphrase given.")
    return first.encode("utf-8")


# --- Keys ------------------------------------------------------------------------------------

def read_public_keys(path: Path = PUB) -> list[str]:
    """The base64 key lines of update_key.pub: one key per line, '#' starts a comment line."""
    try:
        lines = path.read_text(encoding="ascii").splitlines()
    except FileNotFoundError:
        return []
    keys = [ln.strip() for ln in lines if ln.strip() and not ln.strip().startswith("#")]
    if len(keys) > MAX_KEYS:
        raise Fail(f"{path} holds {len(keys)} keys; at most {MAX_KEYS} (current and next) are allowed.")
    for k in keys:
        if len(base64.b64decode(k, validate=True)) != 32:
            raise Fail(f"{path} has a line that is not an Ed25519 public key.")
    return keys


def public_b64(key: Ed25519PrivateKey) -> str:
    raw = key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    return base64.b64encode(raw).decode()


def load_private(path: str) -> Ed25519PrivateKey:
    data = Path(path).read_bytes()
    try:
        key = serialization.load_pem_private_key(data, password=ask_passphrase(confirm=False))
    except (ValueError, TypeError) as exc:
        raise Fail("Could not open the key: wrong passphrase or not a release key file.") from exc
    if not isinstance(key, Ed25519PrivateKey):
        raise Fail("That file is not an Ed25519 key.")
    return key


def write_new(path: Path, data: bytes, mode: int = 0o600) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0), mode)
    with os.fdopen(fd, "wb") as f:
        f.write(data)


def keygen(out: Path, add: bool, pub_file: Path = PUB) -> None:
    pub_out = out.with_name(out.name + ".pub")
    for p in (out, pub_out):
        if p.exists():
            raise Fail(f"{p} already exists; refusing to overwrite it.")
    keys = read_public_keys(pub_file) if add else []
    if add and len(keys) >= MAX_KEYS:
        raise Fail(f"{pub_file} already holds {MAX_KEYS} keys. Remove the retired one first.")
    passphrase = ask_passphrase(confirm=True)
    key = Ed25519PrivateKey.generate()
    pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                            serialization.BestAvailableEncryption(passphrase))
    pub = public_b64(key)
    write_new(out, pem)
    write_new(pub_out, (pub + "\n").encode("ascii"), 0o644)
    print(f"Private key (encrypted): {out}  keep it offline with a second copy; never commit it")
    print(f"Public key: {pub}")
    if add:
        text = pub_file.read_text(encoding="ascii") if pub_file.exists() else ""
        if text and not text.endswith("\n"):
            text += "\n"
        pub_file.write_text(text + pub + "\n", encoding="ascii")
        print(f"Added to {pub_file} ({'next' if keys else 'current'} key). Commit that file.")


# --- Signing ---------------------------------------------------------------------------------

def sign_file(path: Path, key: Ed25519PrivateKey) -> Path:
    sig = path.with_name(path.name + ".sig")
    sig.write_text(base64.b64encode(key.sign(path.read_bytes())).decode() + "\n", encoding="ascii")
    return sig


def file_digest(path: Path) -> tuple[str, int]:
    h, size = hashlib.sha256(), 0
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
            size += len(chunk)
    return h.hexdigest(), size


def version_tuple(v: str) -> tuple[int, ...]:
    if not _VERSION.fullmatch(v):
        raise Fail(f"{v!r} is not a version like 3.1.0.")
    return tuple(int(p) for p in v.split("."))


def build_manifest(exe: Path, version: str | None, min_from: str) -> dict:
    if not exe.is_file():
        raise Fail(f"{exe} is not a file.")
    if version is None:
        m = _SETUP_NAME.fullmatch(exe.name)
        if not m:
            raise Fail("Could not read the version from the file name; pass --version.")
        version = m.group(1)
    if version_tuple(min_from) > version_tuple(version):
        raise Fail("--min-from must not be newer than the release itself.")
    sha, size = file_digest(exe)
    return {"version": version, "file": exe.name, "sha256": sha, "size": size, "min_from": min_from}


def manifest(exe: Path, version: str | None, min_from: str, key_path: str, out: Path | None) -> Path:
    data = build_manifest(exe, version, min_from)
    key = load_private(key_path)
    out = out or exe.with_name("release.json")
    out.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="ascii")
    sign_file(out, key)
    print(f"Wrote {out} and {out.name}.sig for {data['file']} {data['version']} (min_from {min_from})")
    return out


def verify(path: Path, pub_file: Path = PUB) -> None:
    keys = read_public_keys(pub_file)
    if not keys:
        raise Fail(f"No public key in {pub_file}.")
    data = path.read_bytes()
    sig = base64.b64decode(path.with_name(path.name + ".sig").read_text(encoding="ascii").strip(), validate=True)
    for k in keys:
        try:
            Ed25519PublicKey.from_public_bytes(base64.b64decode(k)).verify(sig, data)
            break
        except InvalidSignature:
            continue
    else:
        raise Fail("BAD signature")
    if path.suffix.lower() == ".json":
        info = json.loads(data)
        exe = path.with_name(Path(str(info.get("file", ""))).name)
        if exe.is_file():
            if file_digest(exe) != (info.get("sha256"), info.get("size")):
                raise Fail(f"Signature OK, but {exe.name} does not match the manifest.")
            print(f"{exe.name} matches the manifest")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    k = sub.add_parser("keygen")
    k.add_argument("--out", required=True, help="where to write the encrypted private key (e.g. a USB stick)")
    k.add_argument("--no-add", action="store_true", help="do not add the public key to update_key.pub")
    m = sub.add_parser("manifest")
    m.add_argument("exe")
    m.add_argument("--min-from", required=True, help="oldest installed version that may update to this one")
    m.add_argument("--version")
    m.add_argument("--key", required=True)
    m.add_argument("--out")
    s = sub.add_parser("sign"); s.add_argument("file"); s.add_argument("--key", required=True)
    v = sub.add_parser("verify"); v.add_argument("file")
    a = ap.parse_args(argv)
    try:
        if a.cmd == "keygen":
            keygen(Path(a.out), add=not a.no_add)
        elif a.cmd == "manifest":
            manifest(Path(a.exe), a.version, a.min_from, a.key, Path(a.out) if a.out else None)
        elif a.cmd == "sign":
            print(f"Wrote {sign_file(Path(a.file), load_private(a.key))}")
        else:
            verify(Path(a.file))
            print("Signature OK")
    except (Fail, OSError, ValueError) as exc:
        print(exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
