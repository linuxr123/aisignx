"""Check which NameConstraints forms of this server's CA each TLS client accepts.

Run from the repository root with the server's Python (Windows, PowerShell):

    server\\.venv\\Scripts\\python tools\\check-ca-compat.py [--electron PATH]

For every variant it makes a CA and two leaf certificates (one with local names, one with a public name that a
constrained CA must not vouch for), serves each leaf on 127.0.0.1 with Python's ssl, and checks the chain with:

    openssl   Python's ssl (OpenSSL) as a client
    electron  Electron's Node (BoringSSL): ELECTRON_RUN_AS_NODE=1 electron.exe, tls.connect({ca})
    windows   .NET X509Chain (Windows CryptoAPI) with the CA as an extra store (Windows only)

"ok" means the local leaf is accepted; "blocks" means the public leaf is refused (the limit is enforced).
The "aisignx" row is the form ca.local_constraints() makes today. Nothing is installed anywhere.
"""
from __future__ import annotations

import argparse
import datetime as dt
import ipaddress
import json
import os
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "server"))

from cryptography import x509  # noqa: E402
from cryptography.hazmat.primitives import hashes, serialization  # noqa: E402
from cryptography.hazmat.primitives.asymmetric import ec  # noqa: E402
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID  # noqa: E402

from aisignx.https import ca as aca  # noqa: E402

LOCAL = ["localhost", "127.0.0.1", "myhost.local"]
PUBLIC = ["localhost", "127.0.0.1", "example.com"]           # a public DNS name: must be refused
PUBLIC_IP = ["localhost", "127.0.0.1", "8.8.8.8"]            # a public address: must be refused
LOCAL_DNS = ["localhost", "myhost.local"]                    # no IP address in the leaf
DOMAINS = ["localhost", "local", "lan"]
NETS = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8"]
V6 = ["fc00::/7", "fe80::/10", "::1/128"]


def _nc(permitted, excluded=None):
    return x509.NameConstraints(permitted_subtrees=permitted or None, excluded_subtrees=excluded or None)


def _ips(nets):
    return [x509.IPAddress(ipaddress.ip_network(n)) for n in nets]


def _dns(names):
    return [x509.DNSName(d) for d in names]


VARIANTS = {
    "aisignx": lambda: aca.local_constraints(DOMAINS),
    "dns+ipv4+ipv6": lambda: _nc(_ips(NETS + V6) + _dns(DOMAINS)),
    "dns+ipv4": lambda: _nc(_ips(NETS) + _dns(DOMAINS)),
    "ipv4 only": lambda: _nc(_ips(NETS)),
    "dns only": lambda: _nc(_dns(DOMAINS)),
    "dns, excluded 0/0": lambda: _nc(_dns(DOMAINS), _ips(["0.0.0.0/0", "::/0"])),
    "dns, excluded 8.8/16": lambda: _nc(_dns(DOMAINS), _ips(["8.8.0.0/16"])),
    "dns, excluded dns": lambda: _nc(_dns(DOMAINS), _dns(["example.com"])),
    "none": lambda: None,
}


def make_ca(nc):
    now = dt.datetime.now(dt.timezone.utc)
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "AiSignX check CA")])
    b = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
         .serial_number(x509.random_serial_number()).not_valid_before(now - dt.timedelta(minutes=5))
         .not_valid_after(now + dt.timedelta(days=30))
         .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
         .add_extension(aca._key_usage(digital_signature=True, key_cert_sign=True, crl_sign=True), critical=True)
         .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False))
    if nc is not None:
        b = b.add_extension(nc, critical=True)
    return b.sign(key, hashes.SHA256()), key


def make_leaf(ca_cert, ca_key, names):
    """Like ca.issue(), without its own name check (so a public name can be tried)."""
    now = dt.datetime.now(dt.timezone.utc)
    key = ec.generate_private_key(ec.SECP256R1())
    san = []
    for n in names:
        try:
            san.append(x509.IPAddress(ipaddress.ip_address(n)))
        except ValueError:
            san.append(x509.DNSName(n))
    leaf = (x509.CertificateBuilder()
            .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, names[0])]))
            .issuer_name(ca_cert.subject).public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - dt.timedelta(minutes=5)).not_valid_after(now + dt.timedelta(days=10))
            .add_extension(x509.SubjectAlternativeName(san), critical=False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(aca._key_usage(digital_signature=True), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_cert.public_key()), critical=False)
            .sign(ca_key, hashes.SHA256()))
    return leaf, key


def pem(cert):
    return cert.public_bytes(serialization.Encoding.PEM)


class TLSServer:
    """Accepts handshakes on 127.0.0.1 (an ephemeral port) until stopped."""

    def __init__(self, chain_file: Path, key_file: Path):
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.load_cert_chain(str(chain_file), str(key_file))
        self.sock = socket.create_server(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.settimeout(0.5)
        self.stop = threading.Event()
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        while not self.stop.is_set():
            try:
                conn, _ = self.sock.accept()
            except OSError:
                continue
            try:
                conn.settimeout(5)
                with self.ctx.wrap_socket(conn, server_side=True) as s:
                    s.recv(1)
            except (OSError, ssl.SSLError):
                pass

    def close(self):
        self.stop.set()
        self.sock.close()


def check_openssl(port, ca_file, host):
    ctx = ssl.create_default_context(cafile=str(ca_file))
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=5) as raw, \
                ctx.wrap_socket(raw, server_hostname=host):
            return "ok", ""
    except ssl.SSLCertVerificationError as e:
        return "fail", e.verify_message
    except (OSError, ssl.SSLError) as e:
        return "fail", str(e)


ELECTRON_JS = r"""
const tls = require('tls'); const fs = require('fs');
const [port, caFile, host] = process.argv.slice(-3);
const s = tls.connect({host: '127.0.0.1', port: +port, ca: [fs.readFileSync(caFile)], servername: host,
  checkServerIdentity: () => undefined}, () => { console.log('ok'); s.destroy(); });
s.on('error', e => { console.log('fail ' + (e.code || '') + ' ' + e.message); });
"""


def check_electron(exe, port, ca_file, host, js_file):
    if not exe:
        return "skip", "no electron.exe"
    env = dict(os.environ, ELECTRON_RUN_AS_NODE="1")
    out = subprocess.run([exe, str(js_file), str(port), str(ca_file), host], env=env, capture_output=True,
                         text=True, timeout=60).stdout.strip()
    return ("ok", "") if out == "ok" else ("fail", out.removeprefix("fail ").strip())


# CryptoAPI checks name constraints only up to a trusted root, and X509Chain with an extra store leaves the root
# untrusted (so it never reports them). Instead: a chain engine whose exclusive root store holds just this CA.
# Nothing is installed. The result is the chain's dwErrorStatus (0x4000 = name not permitted, 0x1000 = constraint
# type not supported, 0x800 = invalid constraints).
WINDOWS_PS = r"""
param($ca, $leaf)
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class CaCompat {
  [StructLayout(LayoutKind.Sequential)] public struct ENG { public uint cbSize; public IntPtr hRestrictedRoot, hRestrictedTrust, hRestrictedOther; public uint cAdditionalStore; public IntPtr rghAdditionalStore; public uint dwFlags, dwUrlRetrievalTimeout, MaximumCachedCertificates, CycleDetectionModulus; public IntPtr hExclusiveRoot, hExclusiveTrustedPeople; public uint dwExclusiveFlags; }
  [StructLayout(LayoutKind.Sequential)] public struct PARA { public uint cbSize, dwType, c; public IntPtr rg; }
  [DllImport("crypt32.dll", SetLastError=true)] static extern IntPtr CertOpenStore(IntPtr prov, uint enc, IntPtr h, uint flags, IntPtr para);
  [DllImport("crypt32.dll", SetLastError=true)] static extern bool CertAddEncodedCertificateToStore(IntPtr s, uint enc, byte[] b, uint n, uint disp, IntPtr ctx);
  [DllImport("crypt32.dll", SetLastError=true)] static extern IntPtr CertCreateCertificateContext(uint enc, byte[] b, uint n);
  [DllImport("crypt32.dll", SetLastError=true)] static extern bool CertCreateCertificateChainEngine(ref ENG c, out IntPtr e);
  [DllImport("crypt32.dll", SetLastError=true)] static extern bool CertGetCertificateChain(IntPtr e, IntPtr ctx, IntPtr t, IntPtr extra, ref PARA p, uint f, IntPtr r, out IntPtr chain);
  public static int Check(byte[] ca, byte[] leaf) {
    IntPtr root = CertOpenStore((IntPtr)2, 0, IntPtr.Zero, 0, IntPtr.Zero);
    if (!CertAddEncodedCertificateToStore(root, 0x10001, ca, (uint)ca.Length, 4, IntPtr.Zero)) return -1;
    ENG c = new ENG(); c.cbSize = (uint)Marshal.SizeOf(typeof(ENG)); c.hExclusiveRoot = root;
    IntPtr e; if (!CertCreateCertificateChainEngine(ref c, out e)) return -2;
    IntPtr lc = CertCreateCertificateContext(0x10001, leaf, (uint)leaf.Length);
    PARA p = new PARA(); p.cbSize = (uint)Marshal.SizeOf(typeof(PARA));
    IntPtr ch; if (!CertGetCertificateChain(e, lc, IntPtr.Zero, IntPtr.Zero, ref p, 0, IntPtr.Zero, out ch)) return -3;
    return Marshal.ReadInt32(ch, 4);
  }
}
"@
$st = [CaCompat]::Check([IO.File]::ReadAllBytes($ca), [IO.File]::ReadAllBytes($leaf))
if ($st -eq 0) { 'ok' } else { 'fail 0x{0:X}' -f $st }
"""


def check_windows(ca_file, leaf_file, ps_file):
    if os.name != "nt":
        return "skip", "not Windows"
    out = subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ps_file),
                          str(ca_file), str(leaf_file)], capture_output=True, text=True, timeout=60).stdout.strip()
    return ("ok", "") if out == "ok" else ("fail", out.removeprefix("fail ").strip())


def run(electron: str | None) -> list[dict]:
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        js, ps = tmp / "check.js", tmp / "check.ps1"
        js.write_text(ELECTRON_JS)
        ps.write_text(WINDOWS_PS)
        for vname, build in VARIANTS.items():
            ca_cert, ca_key = make_ca(build())
            ca_file, ca_der = tmp / "ca.pem", tmp / "ca.cer"
            ca_file.write_bytes(pem(ca_cert))
            ca_der.write_bytes(ca_cert.public_bytes(serialization.Encoding.DER))
            row = {"variant": vname}
            for lname, names, host in (("local", LOCAL, "myhost.local"), ("public dns", PUBLIC, "example.com"),
                                       ("public ip", PUBLIC_IP, "8.8.8.8"),
                                       ("local, no ip", LOCAL_DNS, "myhost.local")):
                leaf, key = make_leaf(ca_cert, ca_key, names)
                chain, keyf, leaff = tmp / "chain.pem", tmp / "key.pem", tmp / "leaf.cer"
                chain.write_bytes(pem(leaf) + pem(ca_cert))
                keyf.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                                   serialization.NoEncryption()))
                leaff.write_bytes(leaf.public_bytes(serialization.Encoding.DER))
                srv = TLSServer(chain, keyf)
                try:
                    row[lname] = {
                        "openssl": check_openssl(srv.port, ca_file, host),
                        "electron": check_electron(electron, srv.port, ca_file, host, js),
                        "windows": check_windows(ca_der, leaff, ps),
                    }
                finally:
                    srv.close()
            rows.append(row)
    return rows


def main() -> int:
    default = ROOT / "clients" / "electron-client" / "node_modules" / "electron" / "dist" / "electron.exe"
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--electron", default=str(default) if default.exists() else None)
    p.add_argument("--json", action="store_true")
    a = p.parse_args()
    rows = run(a.electron)
    if a.json:
        print(json.dumps(rows, indent=1))
        return 0
    clients = ("openssl", "electron", "windows")
    print("Per client: local leaf with an IP / local leaf without an IP / public names refused (dns, ip)")
    print(f"{'variant':20} " + " ".join(f"{c:>22}" for c in clients))
    for r in rows:
        cells = []
        for c in clients:
            if r["local"][c][0] == "skip":
                cells.append("skip")
                continue
            blocks = [k for k, leaf in (("dns", "public dns"), ("ip", "public ip")) if r[leaf][c][0] == "fail"]
            cells.append(f"{r['local'][c][0]}/{r['local, no ip'][c][0]}/{'+'.join(blocks) or '-'}")
        print(f"{r['variant']:20} " + " ".join(f"{c:>22}" for c in cells))
    print("\nErrors on the local leaves:")
    for r in rows:
        for leaf in ("local", "local, no ip"):
            for c in clients:
                st, msg = r[leaf][c]
                if st == "fail":
                    print(f"  {r['variant']} / {leaf} / {c}: {msg}")
    ours = rows[0]
    bad = [c for c in clients if ours["local"][c][0] == "fail"]
    print(f"\nThis server's form (aisignx): {'FAILS on ' + ', '.join(bad) if bad else 'accepted by every client checked'}.")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
