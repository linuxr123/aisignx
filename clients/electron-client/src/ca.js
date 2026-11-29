'use strict';
// The server's own certificate authority (CA pinning, step 8c). Plain Node, no Electron.
//
// The app is given the CA's SHA-256 fingerprint (64 lowercase hex, "caSha256" in config.json or setup.json,
// written by the admin's set-up script). It downloads /ca.crt from the server and keeps it ONLY when the
// fingerprint matches; from then on certificates that CA issued are trusted for that server (with the normal
// hostname check). An app that already pins a leaf certificate learns the CA from the server's manifest
// ("ca_sha256", "ca_pem"), fetched by the main process over that pinned connection, never from the page.
const http = require('http');
const https = require('https');
const { X509Certificate } = require('crypto');

const SHA_RE = /^[0-9a-f]{64}$/;
const MAX_PEM = 16 * 1024;
const DEFAULT_HTTP_PORT = 5000;

// '64 hex', upper case or with colons tolerated -> 64 lowercase hex, or null.
function normalizeSha(text) {
  if (typeof text !== 'string') return null;
  const s = text.trim().replace(/:/g, '').toLowerCase();
  return SHA_RE.test(s) ? s : null;
}

// SHA-256 of the DER as 64 lowercase hex.
function shaOf(x509) {
  return x509.fingerprint256.replace(/:/g, '').toLowerCase();
}

// pem (or DER Buffer) -> {pem, sha256, x509} when it is a CA whose fingerprint is `expected`; else null.
function parseCa(data, expected) {
  const want = normalizeSha(expected);
  if (!want || data == null) return null;
  if ((typeof data === 'string' ? data.length : data.byteLength) > MAX_PEM) return null;
  let x509;
  try { x509 = new X509Certificate(data); } catch (e) { return null; }
  if (!x509.ca || shaOf(x509) !== want) return null;
  return { pem: x509.toString(), sha256: want, x509 };
}

// The addresses tried for /ca.crt, in order: the server's own address, then plain http on its http port.
function candidates(serverUrl, httpPort) {
  const u = new URL(serverUrl);
  const out = [u.origin + '/ca.crt', 'http://' + u.host.replace(/:\d+$/, '') + ':' + (httpPort || DEFAULT_HTTP_PORT) + '/ca.crt'];
  return [...new Set(out)];
}

function getBody(url, timeoutMs) {
  const mod = url.startsWith('https:') ? https : http;
  return new Promise((resolve, reject) => {
    // Certificate checks off for this one download only: the fingerprint check decides. No cookie or token is sent.
    const req = mod.get(url, { rejectUnauthorized: false, agent: false, headers: { accept: 'application/x-x509-ca-cert' } }, (res) => {
      const chunks = [];
      let size = 0;
      res.on('data', (c) => { size += c.length; if (size > MAX_PEM) req.destroy(new Error('response too large')); else chunks.push(c); });
      res.on('end', () => resolve({ status: res.statusCode, body: Buffer.concat(chunks) }));
      res.on('error', reject);
    });
    req.setTimeout(timeoutMs || 8000, () => req.destroy(Object.assign(new Error('timed out'), { code: 'ETIMEDOUT' })));
    req.on('error', reject);
  });
}

// -> {result: 'ok', pem, sha256} | {result: 'mismatch'} | {result: 'failed', reason}
async function fetchCa(serverUrl, expected, opts) {
  const want = normalizeSha(expected);
  if (!want) return { result: 'failed', reason: 'bad fingerprint' };
  const urls = (opts && opts.urls) || candidates(serverUrl, opts && opts.httpPort);
  let mismatch = false;
  let reason = 'no address to try';
  for (const url of urls) {
    try {
      const r = await getBody(url, opts && opts.timeoutMs);
      if (r.status !== 200) { reason = 'HTTP ' + r.status; continue; }
      const text = r.body.toString('latin1');
      const ca = parseCa(text.includes('-----BEGIN CERTIFICATE-----') ? text : r.body, want);
      if (ca) return { result: 'ok', pem: ca.pem, sha256: ca.sha256 };
      mismatch = true;
    } catch (e) {
      reason = e.code || e.message;
    }
  }
  return mismatch ? { result: 'mismatch' } : { result: 'failed', reason };
}

// What a server answer offers: {sha, pem} or null.
function offered(obj) {
  if (!obj || typeof obj !== 'object') return null;
  if (typeof obj.ca_sha256 !== 'string' || typeof obj.ca_pem !== 'string') return null;
  return { sha: obj.ca_sha256, pem: obj.ca_pem };
}

// cfg: the app config. offer: {sha, pem} from the server over the trusted connection.
// -> {action: 'adopt', caSha256, caPem} | {action: 'keep'} | {action: 'refuse', reason}
// Only over https. A learned CA is never replaced (a server with a new CA needs a new set-up). A caSha256
// given by the set-up script decides which CA may be adopted.
function decide(cfg, offer) {
  if (!cfg || typeof cfg.serverUrl !== 'string' || !cfg.serverUrl.startsWith('https:')) return { action: 'keep' };
  if (!offer) return { action: 'keep' };
  const sha = normalizeSha(offer.sha);
  if (!sha) return { action: 'refuse', reason: 'bad fingerprint' };
  const ca = parseCa(offer.pem, sha);
  if (!ca) return { action: 'refuse', reason: 'ca_pem is not the CA named by ca_sha256' };
  if (cfg.caSha256 && cfg.caSha256 !== sha) return { action: 'refuse', reason: 'the server offers a different CA' };
  if (cfg.caPem && cfg.caSha256 === sha) return { action: 'keep' };
  return { action: 'adopt', caSha256: sha, caPem: ca.pem };
}

// The CA top of a presented chain that issued the leaf (setup's trust card), or null for a self-signed leaf.
function issuingCa(leafPem, topPem) {
  try {
    const leaf = new X509Certificate(leafPem);
    const top = new X509Certificate(topPem);
    if (!top.ca || shaOf(top) === shaOf(leaf) || !leaf.checkIssued(top) || !leaf.verify(top.publicKey)) return null;
    return { pem: top.toString(), sha256: shaOf(top) };
  } catch (e) {
    return null;
  }
}

module.exports = { normalizeSha, parseCa, candidates, fetchCa, offered, decide, issuingCa, shaOf, DEFAULT_HTTP_PORT };
