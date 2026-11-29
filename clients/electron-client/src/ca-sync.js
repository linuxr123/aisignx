'use strict';
// Keeps the server's CA in config.json (step 8c). Plain Node; main.js wires it, test/ca-sync.test.js tests it.
//  1. caSha256 known (set-up script) but no CA yet: download /ca.crt and keep it if the fingerprint matches.
//  2. No CA yet and the PC is paired over https: GET /api/player/v1/manifest through the proxy's own
//     upstream (the connection it already trusts: platform roots or the old leaf pin) and adopt a
//     ca_pem whose SHA-256 is ca_sha256 (ca.decide). The page's copy of the manifest is only a hint.
//  3. The CA is known and an old leaf pin is still kept: test the server with the CA alone now and then;
//     once that works, drop the leaf pin, so a later certificate renewal does not cut the screen off.
// Every change calls onTrust(cfg), which re-arms the upstream agent (upstream.retrust).
const ca = require('./ca');

const ASK_EVERY_MS = 6 * 3600 * 1000;
const FETCH_EVERY_MS = 10 * 60 * 1000;
const PROBE_EVERY_MS = 3600 * 1000;
const MAX_MANIFEST = 4 * 1024 * 1024;

function createCaSync(o) {
  const now = o.now || Date.now;
  const fetchCa = o.fetchCa || ca.fetchCa;
  let hinted = false;
  let lastAsk = 0, lastFetch = 0, lastProbe = 0;
  let running = null;

  const due = (last, every) => last === 0 || now() - last >= every || now() < last;
  const https = (cfg) => !!cfg && typeof cfg.serverUrl === 'string' && cfg.serverUrl.startsWith('https:');

  function apply(patch, why) {
    const next = o.save(Object.assign({}, o.getConfig(), patch));
    o.log.info('server CA:', why);
    if (o.onTrust) o.onTrust(next);
    return next;
  }

  async function readManifest() {
    const up = o.getUpstream();
    const token = o.getToken();
    if (!up || !token) return null;
    const res = await up.request({ method: 'GET', path: '/api/player/v1/manifest', timeoutMs: 20000,
      headers: { authorization: 'Bearer ' + token, accept: 'application/json' } });
    return new Promise((resolve) => {
      if (res.statusCode !== 200) { res.resume(); resolve(null); return; }
      const chunks = [];
      let size = 0;
      res.on('data', (c) => { size += c.length; if (size > MAX_MANIFEST) { res.destroy(); resolve(null); } else chunks.push(c); });
      res.on('end', () => { try { resolve(JSON.parse(Buffer.concat(chunks).toString('utf8'))); } catch (e) { resolve(null); } });
      res.on('error', () => resolve(null));
    });
  }

  async function step() {
    let cfg = o.getConfig();
    if (!https(cfg)) return;
    if (cfg.caSha256 && !cfg.caPem && due(lastFetch, FETCH_EVERY_MS)) {
      lastFetch = now();
      const r = await fetchCa(cfg.serverUrl, cfg.caSha256);
      if (r.result === 'ok') cfg = apply({ caSha256: r.sha256, caPem: r.pem }, 'downloaded /ca.crt and it matches ' + r.sha256.slice(0, 16));
      else if (r.result === 'mismatch') o.log.warn('server CA: /ca.crt does not match the fingerprint from the set-up');
      else o.log.info('server CA: /ca.crt not downloaded yet (' + r.reason + ')');
    }
    if (!cfg.caPem && o.getUpstream() && o.getToken() && (hinted || due(lastAsk, ASK_EVERY_MS))) {
      hinted = false;
      lastAsk = now();
      const m = await readManifest();
      const d = ca.decide(cfg, ca.offered(m));
      if (d.action === 'adopt') cfg = apply({ caSha256: d.caSha256, caPem: d.caPem }, 'learned ' + d.caSha256.slice(0, 16) + ' over the trusted connection');
      else if (d.action === 'refuse') o.log.warn('server CA not taken:', d.reason);
    }
    if (cfg.caPem && cfg.certPin && due(lastProbe, PROBE_EVERY_MS)) {
      lastProbe = now();
      const r = await o.check({ serverUrl: cfg.serverUrl, certPin: null, caSha256: cfg.caSha256, caPem: cfg.caPem });
      if (r && r.result === 'ok') apply({ certPin: null }, 'the certificate is issued by the CA; the old leaf pin is no longer used');
    }
  }

  // Never rejects; one run at a time.
  function tick() {
    if (!running) {
      running = step().catch((e) => o.log.warn('server CA sync', e.code || e.message)).finally(() => { running = null; });
    }
    return running;
  }

  // The page's copy of the manifest names a CA this app does not have: ask the server natively soon.
  function hint(json) {
    const cfg = o.getConfig();
    if (!https(cfg) || cfg.caPem) return false;
    let m;
    try { m = typeof json === 'string' ? JSON.parse(json) : json; } catch (e) { return false; }
    if (!m || !ca.normalizeSha(m.ca_sha256)) return false;
    hinted = true;
    return true;
  }

  return { tick, hint };
}

module.exports = { createCaSync, ASK_EVERY_MS, FETCH_EVERY_MS, PROBE_EVERY_MS };
