'use strict';
// A server CA with NameConstraints (private IP ranges, local DNS names): the CA pin must accept what the CA
// may issue and reject a leaf outside its names. The proxy's Node TLS does the check (OpenSSL in node,
// BoringSSL in Electron); run this file under both: `npm test` and
// `set ELECTRON_RUN_AS_NODE=1 && node_modules\electron\dist\electron.exe --test test\nameconstraints.test.js`.
const test = require('node:test');
const assert = require('node:assert/strict');
const https = require('https');
const net = require('net');
const { makeCa, makeLeaf } = require('./helpers/certs');
const trust = require('../src/trust');
const nc = require('../src/nc');
const { X509Certificate } = require('crypto');

const NC_CA = makeCa('AiSignX NC CA', { ips: ['192.168.0.0/16'], dns: ['.local'] });
// The CN is not a host name: OpenSSL checks a host-like CN (with a dot) against the DNS constraints.
const LAN = makeLeaf(NC_CA, ['192.168.1.19', 'aisignx.local'], { cn: 'AiSignX server' });
const PUBLIC = makeLeaf(NC_CA, ['8.8.8.8'], { cn: 'AiSignX server' });
const BARE = makeLeaf(NC_CA, ['192.168.1.19', 'signserver'], { cn: 'AiSignX server' });

async function serve(t, leaf, leafOnly) {
  const s = https.createServer({ key: leaf.key, cert: leafOnly ? leaf.cert : leaf.chain }, (req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ status: 'ok', app: 'aisignx', api: 1 }));
  });
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  t.after(() => { s.closeAllConnections(); s.close(); });
  return s.address().port;
}

// GET https://<host>:<port>/healthz through the agent, with the TCP connection going to 127.0.0.1, so the
// hostname check sees <host> (an IP the test machine does not have).
function getAs(host, port, agent) {
  const orig = agent.createConnection.bind(agent);
  agent.createConnection = (opts, cb) => orig(Object.assign({}, opts, { socket: net.connect(port, '127.0.0.1') }), cb);
  return new Promise((resolve, reject) => {
    https.get('https://' + host + ':' + port + '/healthz', { agent }, (res) => {
      res.resume();
      res.on('end', () => resolve(res.statusCode));
    }).on('error', reject);
  });
}

const cfgFor = (host, port) => ({ serverUrl: 'https://' + host + ':' + port, caSha256: NC_CA.sha, caPem: NC_CA.pem });

test('a CA with critical NameConstraints is accepted as the pinned CA for a LAN address it permits', async (t) => {
  const port = await serve(t, LAN);
  const agent = trust.agentFor(cfgFor('192.168.1.19', port), { ca: [] });
  try {
    assert.equal(await getAs('192.168.1.19', port, agent), 200);
  } finally { agent.destroy(); }
});

test('a leaf for 8.8.8.8 from that CA is rejected (outside the permitted names)', async (t) => {
  const port = await serve(t, PUBLIC);
  const cfg = cfgFor('8.8.8.8', port);
  const agent = trust.agentFor(cfg, { ca: [] });
  try {
    const err = await getAs('8.8.8.8', port, agent).then(() => null, (e) => e);
    assert.ok(err, 'expected a name constraints error');
    assert.equal(err.code, 'ERR_TLS_CERT_NAME_CONSTRAINTS', 'checked by nc.js: ' + err.code + ' ' + err.message);
    assert.equal(trust.isCertError(err), true);
    assert.equal(trust.classify(err, cfg), 'tls-pin-mismatch');
  } finally { agent.destroy(); }
});

test('a bare host name that the constraints do not list is rejected too (the server must list it)', async (t) => {
  const port = await serve(t, BARE);
  const agent = trust.agentFor(cfgFor('192.168.1.19', port), { ca: [] });
  try {
    const err = await getAs('192.168.1.19', port, agent).then(() => null, (e) => e);
    assert.ok(err, 'a DNS name outside the permitted subtrees fails the whole chain');
    assert.equal(trust.isCertError(err), true);
  } finally { agent.destroy(); }
});

test('the same works when the server sends only its leaf', async (t) => {
  const port = await serve(t, LAN, true);
  const agent = trust.agentFor(cfgFor('192.168.1.19', port), { ca: [] });
  try {
    assert.equal(await getAs('192.168.1.19', port, agent), 200);
  } finally { agent.destroy(); }
});

test('a leaf pin whose chain top has NameConstraints still connects at an address the leaf does not name', async (t) => {
  const port = await serve(t, LAN);
  const cfg = { serverUrl: 'https://192.168.1.50:' + port, certPin: { sha256: LAN.fp, caPem: NC_CA.pem } };
  const agent = trust.agentFor(cfg, { ca: [] });
  try {
    assert.equal(await getAs('192.168.1.50', port, agent), 200);
  } finally { agent.destroy(); }
});

test('the CA name constraints are only applied to certificates that CA issued', async (t) => {
  const OTHER = makeCa('Plain CA');
  const leaf = makeLeaf(OTHER, ['8.8.8.8']);
  const port = await serve(t, leaf);
  const agent = trust.agentFor(cfgFor('8.8.8.8', port), { ca: [OTHER.pem] });
  try {
    assert.equal(await getAs('8.8.8.8', port, agent), 200);
  } finally { agent.destroy(); }
});

// ---- nc.js on its own

test('nc.parse reads permitted IP ranges and DNS names; nc.anchor drops only that extension', () => {
  const c = nc.parse(NC_CA.pem);
  assert.deepEqual(c.permitted.dns, ['.local']);
  assert.equal(c.permitted.ip.length, 1);
  assert.deepEqual([...c.permitted.ip[0].base], [192, 168, 0, 0]);
  assert.deepEqual([...c.permitted.ip[0].mask], [255, 255, 0, 0]);
  const a = nc.anchor(NC_CA.pem);
  const copy = new X509Certificate(a.pem);
  assert.equal(nc.parse(copy), null);
  assert.equal(copy.subject, a.x509.subject);
  assert.equal(copy.ca, true, 'basic constraints are kept');
  assert.ok(copy.publicKey.equals(a.x509.publicKey));
  assert.equal(nc.parse(makeCa('No NC').pem), null);
  assert.equal(nc.anchor(LAN.cert).nc, null, 'a certificate without the extension is given as it is');
});

test('nc.check: permitted and excluded names, DNS forms, and unknown types', () => {
  const c = nc.parse(NC_CA.pem);
  assert.equal(nc.check(LAN.cert, c), null);
  assert.match(nc.check(PUBLIC.cert, c), /8\.8\.8\.8 is outside/);
  assert.match(nc.check(BARE.cert, c), /signserver is outside/);
  assert.equal(nc.check(PUBLIC.cert, null), null);
  const excl = { permitted: { dns: [], ip: [], other: 0 }, excluded: { dns: ['bad.local'], ip: [], other: 0 } };
  assert.match(nc.check(makeLeaf(NC_CA, ['x.bad.local'], { cn: 'x' }).cert, excl), /excluded/);
  assert.match(nc.check(LAN.cert, Object.assign({}, c, { excluded: { dns: [], ip: [], other: 1 } })), /does not check/);
  assert.equal(nc.dnsMatch('a.local', '.local'), true);
  assert.equal(nc.dnsMatch('local', '.local'), false);
  assert.equal(nc.dnsMatch('local', 'local'), true);
  assert.equal(nc.dnsMatch('a.b.local', 'local'), true);
  assert.equal(nc.dnsMatch('evillocal', 'local'), false);
});
