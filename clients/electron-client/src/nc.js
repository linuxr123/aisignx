'use strict';
// NameConstraints of the server's own CA (RFC 5280 4.2.1.10), checked by the app itself.
//
// Why: Electron's Node uses BoringSSL, which rejects every certificate with an IP address under a CA that has an
// iPAddress name constraint ("unsupported name constraint type"). The server's current CA limits DNS names only,
// which BoringSSL enforces itself. For a CA with iPAddress constraints (an older or third-party CA in the store, or
// cfg.caPem) the proxy gives TLS a copy without that one extension (anchor()) and checks the constraints here
// instead (check()), for DNS names and IP addresses. A constraint of any other type is refused.
// The anchor's own signature is not checked by OpenSSL or BoringSSL (a trust anchor is trusted as configured),
// so the copy keeps the original signature bytes. Plain Node, no Electron.
// The same goes for any CA in the Windows store (forStore()): one with an iPAddress constraint would make every
// certificate it issued fail in Electron. The privileged agent uses this file too (scripts/Build-Agent.ps1 bundles it).
const { X509Certificate } = require('crypto');

// GeneralName tags of the constraint types BoringSSL enforces itself: rfc822Name, dNSName, URI, directoryName.
// Measured with Electron 44: iPAddress (0x87) fails with "unsupported name constraint type"; the rest are refused
// by OpenSSL and BoringSSL alike, and by check() below.
const BORING_TYPES = new Set([0x81, 0x82, 0x86, 0xa4]);

const OID_NC = Buffer.from([0x55, 0x1d, 0x1e]); // 2.5.29.30
const OID_SAN = Buffer.from([0x55, 0x1d, 0x11]); // 2.5.29.17

// ---- minimal DER (single-byte tags, definite lengths: what X.509 uses)

function tlv(buf, off) {
  if (off + 2 > buf.length) throw new Error('DER: truncated');
  const tag = buf[off];
  let len = buf[off + 1];
  let hdr = 2;
  if (len & 0x80) {
    const n = len & 0x7f;
    if (n < 1 || n > 4 || off + 2 + n > buf.length) throw new Error('DER: bad length');
    len = 0;
    for (let i = 0; i < n; i++) len = len * 256 + buf[off + 2 + i];
    hdr += n;
  }
  const end = off + hdr + len;
  if (end > buf.length) throw new Error('DER: truncated');
  return { tag, start: off, valStart: off + hdr, end, buf };
}

function value(node) { return node.buf.subarray(node.valStart, node.end); }
function raw(node) { return node.buf.subarray(node.start, node.end); }

function children(node) {
  const out = [];
  for (let off = node.valStart; off < node.end;) {
    const c = tlv(node.buf, off);
    out.push(c);
    off = c.end;
  }
  return out;
}

function encode(tag, content) {
  const n = content.length;
  let len;
  if (n < 0x80) len = Buffer.from([n]);
  else {
    const bytes = [];
    for (let v = n; v > 0; v = Math.floor(v / 256)) bytes.unshift(v & 0xff);
    len = Buffer.from([0x80 | bytes.length, ...bytes]);
  }
  return Buffer.concat([Buffer.from([tag]), len, content]);
}

// The extensions of a certificate: {tbs kids, exts: [{oid, critical, value(Buffer), node}], wrapperIndex}
function extensionsOf(der) {
  const cert = tlv(der, 0);
  const [tbs] = children(cert);
  const kids = children(tbs);
  const wrapperIndex = kids.findIndex((k) => k.tag === 0xa3);
  if (wrapperIndex < 0) return { cert, tbs, kids, exts: [], wrapperIndex };
  const [seq] = children(kids[wrapperIndex]);
  const exts = children(seq).map((e) => {
    const parts = children(e);
    const oid = value(parts[0]);
    const critical = parts.length === 3 && parts[1].tag === 0x01 && value(parts[1])[0] !== 0;
    return { oid, critical, value: value(parts[parts.length - 1]), node: e };
  });
  return { cert, tbs, kids, exts, wrapperIndex };
}

function derOf(cert) {
  if (cert instanceof X509Certificate) return cert.raw;
  if (Buffer.isBuffer(cert)) return cert;
  return new X509Certificate(cert).raw;
}

// ---- NameConstraints

// GeneralSubtrees -> {dns: [], ip: [{base, mask}], other: n, tags: [GeneralName tag of each subtree]}
function subtrees(node) {
  const out = { dns: [], ip: [], other: 0, tags: [] };
  for (const st of children(node)) {
    const [name] = children(st);
    out.tags.push(name.tag);
    if (name.tag === 0x82) out.dns.push(value(name).toString('latin1').toLowerCase());
    else if (name.tag === 0x87 && (value(name).length === 8 || value(name).length === 32)) {
      const v = value(name);
      out.ip.push({ base: v.subarray(0, v.length / 2), mask: v.subarray(v.length / 2) });
    } else out.other += 1;
  }
  return out;
}

// The CA's NameConstraints -> {permitted, excluded} | null (none). Throws on a malformed extension.
function parse(cert) {
  const { exts } = extensionsOf(derOf(cert));
  const ext = exts.find((e) => e.oid.equals(OID_NC));
  if (!ext) return null;
  const seq = tlv(ext.value, 0);
  const none = { dns: [], ip: [], other: 0, tags: [] };
  const out = { permitted: none, excluded: none };
  for (const k of children(seq)) {
    if (k.tag === 0xa0) out.permitted = subtrees(k);
    else if (k.tag === 0xa1) out.excluded = subtrees(k);
  }
  return out;
}

// The leaf's subjectAltName -> {dns: [], ip: [Buffer]}
function altNames(cert) {
  const { exts } = extensionsOf(derOf(cert));
  const ext = exts.find((e) => e.oid.equals(OID_SAN));
  const out = { dns: [], ip: [] };
  if (!ext) return out;
  for (const n of children(tlv(ext.value, 0))) {
    if (n.tag === 0x82) out.dns.push(value(n).toString('latin1').toLowerCase().replace(/\.$/, ''));
    else if (n.tag === 0x87) out.ip.push(Buffer.from(value(n)));
  }
  return out;
}

// "local" matches local and *.local; ".local" matches only names under local; "" matches all.
function dnsMatch(name, c) {
  if (c === '') return true;
  if (c.startsWith('.')) return name.length > c.length && name.endsWith(c);
  return name === c || name.endsWith('.' + c);
}

function ipMatch(ip, c) {
  if (ip.length !== c.base.length) return false;
  for (let i = 0; i < ip.length; i++) if ((ip[i] & c.mask[i]) !== (c.base[i] & c.mask[i])) return false;
  return true;
}

function ipText(ip) {
  return ip.length === 4 ? [...ip].join('.') : ip.toString('hex').match(/..../g).join(':');
}

// leaf (PEM, DER or X509Certificate) against parsed constraints -> null when allowed, else the reason.
function check(leaf, nc) {
  if (!nc) return null;
  if (nc.permitted.other || nc.excluded.other) return 'the CA has a name constraint type the app does not check';
  const names = altNames(leaf);
  if (!names.dns.length && !names.ip.length) return 'the certificate has no subject alternative names';
  for (const d of names.dns) {
    if (nc.permitted.dns.length && !nc.permitted.dns.some((c) => dnsMatch(d, c))) return d + ' is outside the names the CA may issue';
    if (nc.excluded.dns.some((c) => dnsMatch(d, c))) return d + ' is excluded by the CA';
  }
  for (const ip of names.ip) {
    if (nc.permitted.ip.length && !nc.permitted.ip.some((c) => ipMatch(ip, c))) return ipText(ip) + ' is outside the addresses the CA may issue';
    if (nc.excluded.ip.some((c) => ipMatch(ip, c))) return ipText(ip) + ' is excluded by the CA';
  }
  return null;
}

// The CA as TLS should get it: {pem, nc, x509}. With NameConstraints, pem is a copy without them (see top).
function anchor(caPem) {
  const x509 = new X509Certificate(caPem);
  const nc = parse(x509);
  if (!nc) return { pem: x509.toString(), nc: null, x509 };
  const { cert, tbs, kids, exts, wrapperIndex } = extensionsOf(x509.raw);
  const kept = exts.filter((e) => !e.oid.equals(OID_NC)).map((e) => raw(e.node));
  const tbsKids = kids.map((k, i) => (i === wrapperIndex ? (kept.length ? encode(0xa3, encode(0x30, Buffer.concat(kept))) : null) : raw(k)))
    .filter(Boolean);
  const [, alg, sig] = children(cert);
  const der = encode(0x30, Buffer.concat([encode(tbs.tag, Buffer.concat(tbsKids)), raw(alg), raw(sig)]));
  const b64 = der.toString('base64').match(/.{1,64}/g).join('\n');
  return { pem: '-----BEGIN CERTIFICATE-----\n' + b64 + '\n-----END CERTIFICATE-----\n', nc, x509 };
}

// True when the CA has NameConstraints that BoringSSL cannot enforce (see BORING_TYPES). Throws when malformed.
function boringRefuses(caPem) {
  const c = parse(caPem);
  return !!c && [...c.permitted.tags, ...c.excluded.tags].some((t) => !BORING_TYPES.has(t));
}

// A list of trusted CAs (PEM) as TLS should get it: each CA whose constraints BoringSSL refuses is replaced by its
// anchor() copy, which goes into anchors so constraintError() applies its constraints. A certificate that cannot be
// read, or has a malformed NameConstraints extension, stays as it is (TLS then decides).
function forStore(pems) {
  const out = [];
  const anchors = [];
  for (const pem of pems || []) {
    let a = null;
    try { if (boringRefuses(pem)) a = anchor(pem); } catch (e) { a = null; }
    if (a) { out.push(a.pem); anchors.push(a); } else out.push(pem);
  }
  return { pems: out, anchors };
}

// True when the presented chain (getPeerCertificate(true)) was issued by ca (an X509Certificate).
function issuedUnder(peer, ca) {
  const seen = new Set();
  for (let cur = peer; cur && cur.raw && !seen.has(cur.fingerprint256); cur = cur.issuerCertificate) {
    seen.add(cur.fingerprint256);
    try {
      const x = new X509Certificate(cur.raw);
      if (x.fingerprint256 === ca.fingerprint256 || (x.checkIssued(ca) && x.verify(ca.publicKey))) return true;
    } catch (e) { /* not this one */ }
  }
  return false;
}

// The NameConstraints of each anchor that issued the presented leaf -> an Error, or undefined.
// For checkServerIdentity, which TLS calls with the peer certificate and its chain.
function constraintError(anchors, peer) {
  for (const a of anchors) {
    if (!a.nc || !peer || !peer.raw || !issuedUnder(peer, a.x509)) continue;
    const reason = check(peer.raw, a.nc);
    if (reason) return Object.assign(new Error('Certificate outside the CA name constraints: ' + reason), { code: 'ERR_TLS_CERT_NAME_CONSTRAINTS' });
  }
  return undefined;
}

module.exports = { parse, check, anchor, altNames, dnsMatch, boringRefuses, forStore, issuedUnder, constraintError };
