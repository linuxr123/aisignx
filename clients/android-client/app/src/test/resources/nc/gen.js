'use strict';
// Test certificates for NameConstraintsTest (JVM): a CA that permits 192.168.0.0/16 and .local, and leaves.
// Regenerate (100 years valid): node gen.js <path to clients/electron-client> (uses its node-forge dev dependency).
const path = require('path');
const fs = require('fs');
const forge = require(path.join(process.argv[2], 'node_modules', 'node-forge'));
const { nameConstraints } = require(path.join(process.argv[2], 'test', 'helpers', 'certs'));
const pki = forge.pki;
const out = __dirname;
let serial = 1;

function build(cn, keys, issuer, ext) {
  const c = pki.createCertificate();
  c.publicKey = keys.publicKey;
  c.serialNumber = '0' + (5000 + serial++);
  c.validity.notBefore = new Date(Date.now() - 86400000);
  c.validity.notAfter = new Date(Date.now() + 100 * 365 * 86400000);
  c.setSubject([{ name: 'commonName', value: cn }]);
  c.setIssuer(issuer ? issuer.cert.subject.attributes : [{ name: 'commonName', value: cn }]);
  c.setExtensions(ext);
  c.sign(issuer ? issuer.keys.privateKey : keys.privateKey, forge.md.sha256.create());
  return c;
}
const caKeys = pki.rsa.generateKeyPair(2048);
const ca = { keys: caKeys, cert: build('AiSignX NC test CA', caKeys, null, [
  { name: 'basicConstraints', cA: true, critical: true },
  { name: 'keyUsage', keyCertSign: true, cRLSign: true, critical: true },
  nameConstraints({ ips: ['192.168.0.0/16'], dns: ['.local'] }),
]) };
fs.writeFileSync(path.join(out, 'ca.pem'), pki.certificateToPem(ca.cert));
for (const [name, alt] of [['lan', ['192.168.1.19', 'aisignx.local']], ['public', ['8.8.8.8']], ['bare', ['192.168.1.19', 'signserver']]]) {
  const keys = pki.rsa.generateKeyPair(2048);
  const cert = build('AiSignX server', keys, ca, [
    { name: 'basicConstraints', cA: false, critical: true },
    { name: 'keyUsage', digitalSignature: true, keyEncipherment: true, critical: true },
    { name: 'extKeyUsage', serverAuth: true },
    { name: 'subjectAltName', altNames: alt.map((n) => (/^[\d.]+$/.test(n) ? { type: 7, ip: n } : { type: 2, value: n })) },
  ]);
  fs.writeFileSync(path.join(out, name + '.pem'), pki.certificateToPem(cert)); // no private keys: the tests need none
}
