'use strict';
// Setup's trust card: a CA pin is saved only after a test showed that it works at this address. A CA pin checks
// the host name (a leaf pin did not), so a certificate that does not name the address keeps the leaf pin only
// when the person chooses it.
const test = require('node:test');
const assert = require('node:assert/strict');
const https = require('https');
const { makeCa, makeLeaf } = require('./helpers/certs');
const { checkServer } = require('../src/health');
const { caCheck, trustFor, HOST_MSG } = require('../src/setup');

const CA = makeCa('AiSignX setup CA');
const NAMED = makeLeaf(CA, ['127.0.0.1']);
const UNNAMED = makeLeaf(CA, ['signage.invalid', '192.168.1.19']);

async function serve(t, leaf) {
  const s = https.createServer({ key: leaf.key, cert: leaf.chain }, (req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ status: 'ok', app: 'aisignx', api: 1 }));
  });
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  t.after(() => { s.closeAllConnections(); s.close(); });
  return 'https://127.0.0.1:' + s.address().port;
}

async function cardFor(url) {
  const r = await checkServer({ serverUrl: url, certPin: null });
  assert.equal(r.result, 'untrusted');
  assert.equal(r.card.caSha256, CA.sha, 'the chain carried the server CA');
  return r.card;
}

test('a certificate that names the address: the CA is saved, no leaf pin', async (t) => {
  const url = await serve(t, NAMED);
  const card = await cardFor(url);
  card.caCheck = await caCheck(url, card);
  assert.equal(card.caCheck, 'ok');
  const saved = trustFor(card, 'ca');
  assert.equal(saved.certPin, null);
  assert.equal(saved.ca.caSha256, CA.sha);
  assert.equal((await checkServer({ serverUrl: url, certPin: null, caPem: saved.ca.caPem })).result, 'ok');
});

test('a certificate that does not name the address: no CA pin, the host message, leaf pin only when chosen', async (t) => {
  const url = await serve(t, UNNAMED);
  const card = await cardFor(url);
  card.caCheck = await caCheck(url, card);
  assert.equal(card.caCheck, 'host');
  // Saving the CA as before would leave a blank screen: the proxy checks the host name with a CA pin.
  assert.equal((await checkServer({ serverUrl: url, certPin: null, caPem: card.caPem })).result, 'untrusted');
  assert.deepEqual(trustFor(card, 'ca'), { error: HOST_MSG });
  assert.deepEqual(trustFor(card, undefined), { error: HOST_MSG });
  assert.match(HOST_MSG, /does not name this address.*System > HTTPS/);
  const leaf = trustFor(card, 'leaf');
  assert.equal(leaf.ca, null);
  assert.equal(leaf.certPin.sha256, UNNAMED.fp);
  assert.equal((await checkServer({ serverUrl: url, certPin: leaf.certPin })).result, 'ok', 'the chosen fallback connects');
});

test('caCheck: another failure is "failed", not the host message', async () => {
  const card = { caSha256: CA.sha, caPem: CA.pem };
  assert.equal(await caCheck('https://x.invalid', card, async () => ({ result: 'unreachable' })), 'failed');
  assert.equal(await caCheck('https://x.invalid', card, async () => ({ result: 'untrusted', code: 'CERT_HAS_EXPIRED' })), 'failed');
  assert.equal(await caCheck('https://x.invalid', card, async () => ({ result: 'untrusted', code: 'ERR_TLS_CERT_ALTNAME_INVALID' })), 'host');
  assert.equal(await caCheck('https://x.invalid', card, async () => ({ result: 'not-aisignx' })), 'ok');
  const t = trustFor(Object.assign({ fingerprint: 'AA', caCheck: 'failed' }, card), 'ca');
  assert.match(t.error, /CA does not accept/);
});

test('a self-signed certificate (no CA in the chain) keeps the leaf pin as before', () => {
  const t = trustFor({ fingerprint: 'AB:CD', caPem: 'pem', caSha256: null }, undefined);
  assert.deepEqual(t, { certPin: { sha256: 'AB:CD', caPem: 'pem' }, ca: null });
});
