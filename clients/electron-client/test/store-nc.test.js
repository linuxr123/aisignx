'use strict';
// A CA in the OS store with an iPAddress name constraint (opts.ca stands in for the store). BoringSSL in Electron
// refuses such a CA ("unsupported name constraint type") for every certificate with an IP address that it issued,
// so the player (src/trust.js) and the privileged agent (src/agent-svc/http.js) give TLS its nc.anchor() copy and
// check the constraints in nc.js. `npm test` runs this file under Node and again under the real Electron runtime
// (node_modules/electron/dist/electron.exe with ELECTRON_RUN_AS_NODE=1), the last test below.
const test = require('node:test');
const assert = require('node:assert/strict');
const https = require('https');
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { makeCa, makeLeaf } = require('./helpers/certs');
const trust = require('../src/trust');
const nc = require('../src/nc');
const { makeRequester } = require('../src/agent-svc/http');

const LOOP_CA = makeCa('Store NC CA', { ips: ['127.0.0.0/8'], dns: ['.local'] });
const LOOP = makeLeaf(LOOP_CA, ['127.0.0.1', 'aisignx.local'], { cn: 'AiSignX server' });
const LAN_CA = makeCa('Store LAN CA', { ips: ['192.168.0.0/16'] });
const OUTSIDE = makeLeaf(LAN_CA, ['127.0.0.1'], { cn: 'AiSignX server' });
const DNS_CA = makeCa('Store DNS CA', { dns: ['.local'] });
const PLAIN_CA = makeCa('Store plain CA');
const PLAIN = makeLeaf(PLAIN_CA, ['127.0.0.1'], { cn: 'AiSignX server' });

async function serve(t, leaf) {
  const s = https.createServer({ key: leaf.key, cert: leaf.chain }, (req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end('{"status":"ok"}');
  });
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  t.after(() => { s.closeAllConnections(); s.close(); });
  return 'https://127.0.0.1:' + s.address().port;
}

function viaPlayer(url, ca) {
  const agent = trust.agentFor({ serverUrl: url }, { ca });
  return new Promise((resolve, reject) => {
    https.get(url + '/healthz', { agent }, (res) => { res.resume(); res.on('end', () => resolve(res.statusCode)); })
      .on('error', reject);
  }).finally(() => agent.destroy());
}

async function viaAgent(url, ca) {
  const res = await makeRequester(url, { ca })({ method: 'GET', path: '/healthz' });
  res.resume();
  return res.statusCode;
}

test('nc.forStore replaces only a CA whose constraints BoringSSL refuses', () => {
  assert.equal(nc.boringRefuses(LOOP_CA.pem), true);
  assert.equal(nc.boringRefuses(DNS_CA.pem), false);
  assert.equal(nc.boringRefuses(PLAIN_CA.pem), false);
  const r = nc.forStore([PLAIN_CA.pem, DNS_CA.pem, LOOP_CA.pem, 'not a certificate']);
  assert.equal(r.pems[0], PLAIN_CA.pem);
  assert.equal(r.pems[1], DNS_CA.pem, 'DNS constraints stay for TLS to enforce');
  assert.equal(nc.parse(r.pems[2]), null, 'the IP-constrained CA goes to TLS without the extension');
  assert.equal(r.pems[3], 'not a certificate', 'an unreadable entry stays as it is');
  assert.equal(r.anchors.length, 1);
  assert.equal(r.anchors[0].x509.fingerprint256, new (require('crypto').X509Certificate)(LOOP_CA.pem).fingerprint256);
});

for (const [who, get] of [['player', viaPlayer], ['agent', viaAgent]]) {
  test(who + ': a store CA with an IP name constraint connects to a certificate it may issue', async (t) => {
    const url = await serve(t, LOOP);
    assert.equal(await get(url, [LOOP_CA.pem]), 200);
  });

  test(who + ': that CA\'s constraints are still applied (a certificate outside them is refused)', async (t) => {
    const url = await serve(t, OUTSIDE);
    const err = await get(url, [LAN_CA.pem]).then(() => null, (e) => e);
    assert.ok(err, 'expected a name constraints error');
    assert.equal(err.code, 'ERR_TLS_CERT_NAME_CONSTRAINTS', err.code + ' ' + err.message);
  });

  test(who + ': a constrained CA in the store does not affect a server from another CA', async (t) => {
    const url = await serve(t, PLAIN);
    assert.equal(await get(url, [LOOP_CA.pem, LAN_CA.pem, PLAIN_CA.pem]), 200);
  });
}

test('the player: the same CA both in the store and as cfg.caPem connects', async (t) => {
  const url = await serve(t, LOOP);
  const agent = trust.agentFor({ serverUrl: url, caPem: LOOP_CA.pem, caSha256: LOOP_CA.sha }, { ca: [LOOP_CA.pem] });
  const code = await new Promise((resolve, reject) => {
    https.get(url + '/healthz', { agent }, (res) => { res.resume(); res.on('end', () => resolve(res.statusCode)); }).on('error', reject);
  }).finally(() => agent.destroy());
  assert.equal(code, 200);
});

test('the setup probe reports such a store CA as trusted, and one outside its names as not', async (t) => {
  const ok = await trust.capture(await serve(t, LOOP), { ca: [LOOP_CA.pem] });
  assert.equal(ok.trusted, true, ok.reason);
  const bad = await trust.capture(await serve(t, OUTSIDE), { ca: [LAN_CA.pem] });
  assert.equal(bad.trusted, false);
  assert.match(bad.reason, /name constraints/);
});

test('the agent bundle has nc.js, which http.js requires', () => {
  const build = fs.readFileSync(path.join(__dirname, '..', 'scripts', 'Build-Agent.ps1'), 'utf8');
  assert.match(build, /src\\nc\.js/);
  assert.deepEqual(fs.readFileSync(path.join(__dirname, '..', 'src', 'nc.js'), 'utf8').match(/require\('[^']+'\)/g), ["require('crypto')"]);
});

const electron = path.join(__dirname, '..', 'node_modules', 'electron', 'dist', process.platform === 'win32' ? 'electron.exe' : 'electron');
test('the tests above pass under the real Electron runtime (BoringSSL)', { skip: !!process.versions.electron || !fs.existsSync(electron) }, () => {
  const env = Object.assign({}, process.env, { ELECTRON_RUN_AS_NODE: '1', NODE_OPTIONS: '' });
  delete env.NODE_TEST_CONTEXT; // set by the outer runner: the child would report to it instead of stdout
  const r = spawnSync(electron, ['--test', '--test-reporter=tap', __filename], {
    env,
    cwd: path.join(__dirname, '..'), encoding: 'utf8', timeout: 180000,
  });
  assert.equal(r.status, 0, (r.stdout || '') + (r.stderr || '') + (r.error ? String(r.error) : ''));
  assert.match(r.stdout, /# fail 0/);
  assert.doesNotMatch(r.stdout, /# pass 0\b/);
});
