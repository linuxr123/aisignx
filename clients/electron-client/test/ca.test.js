'use strict';
// The server's own CA (step 8c): fingerprint check, CA pinning, the move from a leaf pin, and the sync loop.
const test = require('node:test');
const assert = require('node:assert/strict');
const https = require('https');
const http = require('http');
const { Readable } = require('stream');
const { makeCa, makeLeaf } = require('./helpers/certs');
const ca = require('../src/ca');
const trust = require('../src/trust');
const config = require('../src/config');
const { createCaSync } = require('../src/ca-sync');
const { createUpstream } = require('../src/proxy/upstream');
const { nextConfig } = require('../src/setup');
const selfsigned = require('selfsigned');
const crypto = require('crypto');

const CA = makeCa('AiSignX test CA');
const OTHER = makeCa('Other CA');
const LEAF = makeLeaf(CA, ['127.0.0.1', 'localhost']);
const WRONG_HOST = makeLeaf(CA, ['signage.invalid']);
const FOREIGN = makeLeaf(OTHER, ['127.0.0.1']);
const OLD = (() => {
  const p = selfsigned.generate([{ name: 'commonName', value: 'old' }], { days: 30, keySize: 2048, algorithm: 'sha256' });
  return { key: p.private, cert: p.cert, fp: new crypto.X509Certificate(p.cert).fingerprint256 };
})();

async function serve(t, leaf, handler) {
  const s = https.createServer({ key: leaf.key, cert: leaf.chain || leaf.cert }, handler || ((req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ status: 'ok', app: 'aisignx', api: 1 }));
  }));
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  t.after(() => { s.closeAllConnections(); s.close(); });
  return 'https://127.0.0.1:' + s.address().port;
}

function get(url, agent) {
  return new Promise((resolve, reject) => {
    https.get(url + '/healthz', { agent }, (res) => { res.resume(); res.on('end', () => resolve(res.statusCode)); }).on('error', reject);
  });
}

const NO_ROOTS = { ca: [] }; // only what the config adds

// ---- fingerprint and parsing

test('fingerprints are normalized to 64 lowercase hex', () => {
  assert.equal(ca.normalizeSha(CA.sha.toUpperCase()), CA.sha);
  assert.equal(ca.normalizeSha(CA.sha.toUpperCase().match(/../g).join(':')), CA.sha);
  for (const bad of [CA.sha.slice(2), 'z'.repeat(64), '', null, 5]) assert.equal(ca.normalizeSha(bad), null);
});

test('a CA is kept only when it is a CA and its fingerprint matches', () => {
  assert.equal(ca.parseCa(CA.pem, CA.sha).sha256, CA.sha);
  assert.equal(ca.parseCa(OTHER.pem, CA.sha), null);
  const leafSha = new crypto.X509Certificate(LEAF.cert).fingerprint256.replace(/:/g, '').toLowerCase();
  assert.equal(ca.parseCa(LEAF.cert, leafSha), null, 'a leaf is not a CA');
  assert.equal(ca.parseCa('junk', CA.sha), null);
  assert.equal(ca.parseCa(CA.pem, 'bad'), null);
});

test('config.json keeps the CA only with a matching fingerprint and only for https', () => {
  const fs = require('fs'); const os = require('os'); const path = require('path');
  const clean = (raw) => {
    const d = fs.mkdtempSync(path.join(os.tmpdir(), 'aisignx-ca-'));
    try { return config.saveConfig(d, raw); } finally { fs.rmSync(d, { recursive: true, force: true }); }
  };
  const base = { serverUrl: 'https://s.lan:8443' };
  const kept = clean(Object.assign({}, base, { caSha256: CA.sha.toUpperCase(), caPem: CA.pem }));
  assert.equal(kept.caSha256, CA.sha);
  assert.equal(ca.parseCa(kept.caPem, CA.sha).sha256, CA.sha);
  assert.equal(clean(Object.assign({}, base, { caSha256: CA.sha, caPem: OTHER.pem })).caPem, null);
  assert.equal(clean(Object.assign({}, base, { caSha256: CA.sha })).caSha256, CA.sha);
  assert.equal(clean(Object.assign({}, base, { caSha256: 'nope', caPem: CA.pem })).caSha256, null);
  const plain = clean({ serverUrl: 'http://s.lan:5000', caSha256: CA.sha, caPem: CA.pem });
  assert.equal(plain.caSha256, null);
  assert.equal(plain.caPem, null);
});

test('another server never keeps the old CA', () => {
  const prev = { serverUrl: 'https://a.lan', caSha256: CA.sha, caPem: CA.pem, certPin: null };
  const moved = nextConfig(prev, { serverUrl: 'https://b.lan' }, true);
  assert.equal(moved.caPem, null);
  assert.equal(moved.caSha256, null);
  const same = nextConfig(prev, { serverUrl: 'https://a.lan' }, false);
  assert.equal(same.caPem, CA.pem);
  const trusted = nextConfig(prev, { serverUrl: 'https://b.lan', caSha256: OTHER.sha, caPem: OTHER.pem }, true);
  assert.equal(trusted.caSha256, OTHER.sha);
});

// ---- CA pinning on the proxy's connection

test('a certificate issued by the CA connects (the hostname is checked and matches)', async (t) => {
  const url = await serve(t, LEAF);
  const agent = trust.agentFor({ serverUrl: url, caSha256: CA.sha, caPem: CA.pem }, NO_ROOTS);
  assert.equal(await get(url, agent), 200);
  agent.destroy();
});

test('a CA-issued certificate for another name is refused: CA pinning keeps the hostname check', async (t) => {
  const url = await serve(t, WRONG_HOST);
  const cfg = { serverUrl: url, caSha256: CA.sha, caPem: CA.pem };
  const agent = trust.agentFor(cfg, NO_ROOTS);
  const err = await get(url, agent).then(() => null, (e) => e);
  assert.ok(err);
  assert.equal(trust.classify(err, cfg), 'tls-pin-mismatch');
  agent.destroy();
});

test('a certificate from any other CA is refused', async (t) => {
  const url = await serve(t, FOREIGN);
  const agent = trust.agentFor({ serverUrl: url, caSha256: CA.sha, caPem: CA.pem }, NO_ROOTS);
  assert.ok(await get(url, agent).then(() => null, (e) => e));
  agent.destroy();
});

test('during the move both work: the old pinned leaf now, the CA after the server switches', async (t) => {
  const cfg = { certPin: { sha256: OLD.fp, caPem: OLD.cert }, caSha256: CA.sha, caPem: CA.pem };
  const before = await serve(t, OLD);
  const a1 = trust.agentFor(Object.assign({ serverUrl: before }, cfg), NO_ROOTS);
  assert.equal(await get(before, a1), 200);
  const after = await serve(t, LEAF);
  const a2 = trust.agentFor(Object.assign({ serverUrl: after }, cfg), NO_ROOTS);
  assert.equal(await get(after, a2), 200);
  // The CA alone does not accept the old certificate: that is why the pin stays until the probe succeeds.
  const a3 = trust.agentFor({ serverUrl: before, caSha256: CA.sha, caPem: CA.pem }, NO_ROOTS);
  assert.ok(await get(before, a3).then(() => null, (e) => e));
  for (const a of [a1, a2, a3]) a.destroy();
});

test('the setup capture names the CA the server sent with its certificate', async (t) => {
  const url = await serve(t, LEAF);
  const card = await trust.capture(url, NO_ROOTS);
  assert.equal(card.caSha256, CA.sha);
  assert.equal(card.pinnable, true);
  const self = await serve(t, OLD);
  assert.equal((await trust.capture(self, NO_ROOTS)).caSha256, null);
});

// ---- downloading /ca.crt

test('/ca.crt is taken from an untrusted server when the fingerprint matches, refused otherwise', async (t) => {
  const pemOf = { '/good/ca.crt': CA.pem, '/bad/ca.crt': OTHER.pem };
  const url = await serve(t, WRONG_HOST, (req, res) => {
    if (!pemOf[req.url]) { res.writeHead(404); res.end(); return; }
    res.writeHead(200, { 'Content-Type': 'application/x-x509-ca-cert' });
    res.end(pemOf[req.url]);
  });
  const ok = await ca.fetchCa(url, CA.sha, { urls: [url + '/missing/ca.crt', url + '/good/ca.crt'] });
  assert.equal(ok.result, 'ok');
  assert.equal(ok.sha256, CA.sha);
  assert.equal((await ca.fetchCa(url, CA.sha, { urls: [url + '/bad/ca.crt'] })).result, 'mismatch');
  assert.equal((await ca.fetchCa(url, CA.sha, { urls: [url + '/missing/ca.crt'] })).result, 'failed');
  assert.equal((await ca.fetchCa(url, 'bad')).result, 'failed');
});

test('/ca.crt over plain http works too (the fingerprint decides)', async (t) => {
  const s = http.createServer((req, res) => { res.writeHead(200); res.end(CA.pem); });
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  t.after(() => s.close());
  const r = await ca.fetchCa('https://127.0.0.1:1', CA.sha, { urls: ['http://127.0.0.1:' + s.address().port + '/ca.crt'] });
  assert.equal(r.result, 'ok');
});

test('the addresses tried: the server itself, then plain http on port 5000', () => {
  assert.deepEqual(ca.candidates('https://10.0.0.5:8443'), ['https://10.0.0.5:8443/ca.crt', 'http://10.0.0.5:5000/ca.crt']);
  assert.deepEqual(ca.candidates('https://signs.lan'), ['https://signs.lan/ca.crt', 'http://signs.lan:5000/ca.crt']);
  assert.deepEqual(ca.candidates('https://[fd00::5]:8443'), ['https://[fd00::5]:8443/ca.crt', 'http://[fd00::5]:5000/ca.crt']);
});

// ---- learning the CA from the server

test('decide: adopt a matching CA over https only, never replace a learned one', () => {
  const pinned = { serverUrl: 'https://s.lan', certPin: { sha256: OLD.fp, caPem: OLD.cert }, caSha256: null, caPem: null };
  const d = ca.decide(pinned, ca.offered({ ca_sha256: CA.sha, ca_pem: CA.pem }));
  assert.equal(d.action, 'adopt');
  assert.equal(d.caSha256, CA.sha);
  assert.equal(ca.decide(Object.assign({}, pinned, { serverUrl: 'http://s.lan:5000' }), { sha: CA.sha, pem: CA.pem }).action, 'keep');
  assert.equal(ca.decide(pinned, { sha: CA.sha, pem: OTHER.pem }).action, 'refuse');
  assert.equal(ca.decide(pinned, { sha: 'x', pem: CA.pem }).action, 'refuse');
  assert.equal(ca.decide(pinned, ca.offered({ version: '1' })).action, 'keep');
  const learned = Object.assign({}, pinned, { caSha256: CA.sha, caPem: CA.pem });
  assert.equal(ca.decide(learned, { sha: CA.sha, pem: CA.pem }).action, 'keep');
  assert.equal(ca.decide(learned, { sha: OTHER.sha, pem: OTHER.pem }).action, 'refuse');
  // A fingerprint from the set-up script decides which CA may come from the server.
  const fromScript = Object.assign({}, pinned, { caSha256: CA.sha });
  assert.equal(ca.decide(fromScript, { sha: CA.sha, pem: CA.pem }).action, 'adopt');
  assert.equal(ca.decide(fromScript, { sha: OTHER.sha, pem: OTHER.pem }).action, 'refuse');
});

function harness(cfg, extra) {
  const state = { cfg: Object.assign(config.defaults(), cfg), saves: 0, trusts: [] };
  const log = { info() {}, warn() {} };
  let t = 1000;
  const sync = createCaSync(Object.assign({
    log, now: () => t,
    getConfig: () => state.cfg,
    save: (next) => { state.saves++; state.cfg = next; return next; },
    onTrust: (c) => state.trusts.push(c),
    getUpstream: () => null, getToken: () => '',
    check: async () => ({ result: 'unreachable' }),
    fetchCa: async () => ({ result: 'failed', reason: 'x' }),
  }, extra));
  return { state, sync, advance: (ms) => { t += ms; } };
}

function fakeUpstream(body, seen) {
  return { request: async (o) => {
    seen.push(o);
    const r = Readable.from([Buffer.from(JSON.stringify(body))]);
    r.statusCode = 200;
    return r;
  } };
}

test('sync: a fingerprint from the set-up script downloads the CA, then re-arms the connection', async () => {
  const h = harness({ serverUrl: 'https://s.lan:8443', caSha256: CA.sha },
    { fetchCa: async (url, sha) => (sha === CA.sha ? { result: 'ok', pem: CA.pem, sha256: CA.sha } : { result: 'mismatch' }) });
  await h.sync.tick();
  assert.equal(h.state.cfg.caPem, CA.pem);
  assert.equal(h.state.trusts.length, 1);
});

test('sync: a paired, leaf-pinned PC learns the CA from the manifest over its own connection, then drops the pin', async () => {
  const seen = [];
  let checks = 0;
  const h = harness({ serverUrl: 'https://s.lan:8443', certPin: { sha256: OLD.fp, caPem: OLD.cert } }, {
    getUpstream: () => fakeUpstream({ version: 'v1', ca_sha256: CA.sha, ca_pem: CA.pem }, seen),
    getToken: () => 'tok',
    check: async (c) => { checks++; assert.equal(c.certPin, null); return { result: checks > 1 ? 'ok' : 'untrusted' }; },
  });
  await h.sync.tick();
  assert.equal(seen[0].path, '/api/player/v1/manifest');
  assert.equal(seen[0].headers.authorization, 'Bearer tok');
  assert.equal(h.state.cfg.caSha256, CA.sha);
  assert.ok(h.state.cfg.certPin, 'the pin stays while the server still uses the old certificate');
  await h.sync.tick(); // too soon for another probe
  assert.equal(checks, 1);
  h.advance(3600 * 1000);
  await h.sync.tick();
  assert.equal(h.state.cfg.certPin, null);
  assert.equal(h.state.trusts.length, 2);
});

test('sync: nothing happens over plain http, before pairing, or for a different CA', async () => {
  const seen = [];
  const up = fakeUpstream({ ca_sha256: OTHER.sha, ca_pem: OTHER.pem }, seen);
  const plain = harness({ serverUrl: 'http://s.lan:5000' }, { getUpstream: () => up, getToken: () => 'tok' });
  await plain.sync.tick();
  assert.equal(seen.length, 0);
  const unpaired = harness({ serverUrl: 'https://s.lan' }, { getUpstream: () => up, getToken: () => '' });
  await unpaired.sync.tick();
  assert.equal(seen.length, 0);
  const other = harness({ serverUrl: 'https://s.lan', caSha256: CA.sha }, { getUpstream: () => up, getToken: () => 'tok' });
  await other.sync.tick();
  assert.equal(other.state.cfg.caPem, null);
  assert.equal(other.state.saves, 0);
});

test('sync: the page only hints; a hint makes the next tick ask the server', async () => {
  const seen = [];
  const h = harness({ serverUrl: 'https://s.lan' }, { getUpstream: () => fakeUpstream({}, seen), getToken: () => 'tok' });
  await h.sync.tick();
  assert.equal(seen.length, 1);
  await h.sync.tick();
  assert.equal(seen.length, 1, 'not asked again within hours');
  assert.equal(h.sync.hint(JSON.stringify({ ca_sha256: 'nothex' })), false);
  assert.equal(h.sync.hint(JSON.stringify({ ca_sha256: CA.sha, ca_pem: 'whatever the page says' })), true);
  await h.sync.tick();
  assert.equal(seen.length, 2);
  assert.equal(h.state.cfg.caPem, null, 'the page copy itself is never trusted');
});

test('the proxy upstream switches to the new trust without closing what runs', async (t) => {
  const url = await serve(t, LEAF);
  const up = createUpstream({ serverUrl: url, config: { serverUrl: url, certPin: { sha256: OLD.fp, caPem: OLD.cert } } });
  const first = up.agent;
  assert.equal(up.retrust({ serverUrl: url, caSha256: CA.sha, caPem: CA.pem }), true);
  assert.notEqual(up.agent, first);
  const res = await up.request({ path: '/healthz' });
  res.resume();
  assert.equal(res.statusCode, 200);
  up.close();
});

test('the privileged agent checks certificates fully: a CA it trusts passes, an unknown one does not', async (t) => {
  const { makeRequester } = require('../src/agent-svc/http');
  const url = await serve(t, LEAF);
  const ok = await makeRequester(url, { ca: [CA.pem] })({ method: 'GET', path: '/healthz' });
  ok.resume();
  assert.equal(ok.statusCode, 200);
  await assert.rejects(makeRequester(url)({ method: 'GET', path: '/healthz' }));
});
