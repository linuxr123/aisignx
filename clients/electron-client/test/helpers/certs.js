'use strict';
// Test certificates: a CA and leaves it issues (node-forge, which comes with the selfsigned dev dependency).
const forge = require('node-forge');
const crypto = require('crypto');

const pki = forge.pki;
let serial = 1;

// NameConstraints (RFC 5280 4.2.1.10), permitted subtrees only: {ips: ['192.168.0.0/16'], dns: ['.local']}.
function nameConstraints(nc) {
  const asn1 = forge.asn1;
  const subtree = (gn) => asn1.create(asn1.Class.UNIVERSAL, asn1.Type.SEQUENCE, true, [gn]);
  const items = [];
  for (const cidr of nc.ips || []) {
    const [ip, bits] = cidr.split('/');
    const mask = [0, 1, 2, 3].map((i) => (0xff << (8 - Math.max(0, Math.min(8, Number(bits) - 8 * i)))) & 0xff);
    const bytes = String.fromCharCode(...ip.split('.').map(Number), ...mask);
    items.push(subtree(asn1.create(asn1.Class.CONTEXT_SPECIFIC, 7, false, bytes)));
  }
  for (const d of nc.dns || []) items.push(subtree(asn1.create(asn1.Class.CONTEXT_SPECIFIC, 2, false, d)));
  return { id: '2.5.29.30', critical: true,
    value: asn1.create(asn1.Class.UNIVERSAL, asn1.Type.SEQUENCE, true, [asn1.create(asn1.Class.CONTEXT_SPECIFIC, 0, true, items)]) };
}

function build({ subjectCn, issuer, keys, isCa, names, days, nc }) {
  const cert = pki.createCertificate();
  cert.publicKey = keys.publicKey;
  cert.serialNumber = String(1000 + serial++);
  const now = Date.now();
  cert.validity.notBefore = new Date(now - 60000);
  cert.validity.notAfter = new Date(now + (days || 30) * 86400000);
  cert.setSubject([{ name: 'commonName', value: subjectCn }]);
  cert.setIssuer(issuer ? issuer.cert.subject.attributes : [{ name: 'commonName', value: subjectCn }]);
  const ext = [{ name: 'basicConstraints', cA: !!isCa, critical: true }];
  if (isCa) {
    ext.push({ name: 'keyUsage', keyCertSign: true, cRLSign: true, digitalSignature: true, critical: true });
    if (nc) ext.push(nameConstraints(nc));
  }
  else {
    ext.push({ name: 'keyUsage', digitalSignature: true, keyEncipherment: true, critical: true });
    ext.push({ name: 'extKeyUsage', serverAuth: true });
    ext.push({ name: 'subjectAltName', altNames: (names || []).map((n) => (/^[\d.]+$/.test(n) ? { type: 7, ip: n } : { type: 2, value: n })) });
  }
  cert.setExtensions(ext);
  cert.sign(issuer ? issuer.keys.privateKey : keys.privateKey, forge.md.sha256.create());
  return cert;
}

// nc (optional): permitted name constraints, see nameConstraints().
function makeCa(cn, nc) {
  const keys = pki.rsa.generateKeyPair(2048);
  const cert = build({ subjectCn: cn, keys, isCa: true, days: 3650, nc });
  const pem = pki.certificateToPem(cert);
  const sha = new crypto.X509Certificate(pem).fingerprint256.replace(/:/g, '').toLowerCase();
  return { keys, cert, pem, sha };
}

// opts.cn: the subject common name (default: the first name).
function makeLeaf(ca, names, opts) {
  const keys = pki.rsa.generateKeyPair(2048);
  const cert = build({ subjectCn: (opts && opts.cn) || names[0], issuer: ca, keys, names });
  const pem = pki.certificateToPem(cert);
  return { key: pki.privateKeyToPem(keys.privateKey), cert: pem, chain: pem + ca.pem,
    fp: new crypto.X509Certificate(pem).fingerprint256 };
}

module.exports = { makeCa, makeLeaf, nameConstraints };
