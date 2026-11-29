'use strict';
// HTTP(S) to the one configured server. No redirects are followed and the host is never taken from a response.
// request({method, path, headers, body, timeoutMs}) -> Promise<IncomingMessage> (the caller reads or discards it).
//
// TLS: Node's bundled roots plus the Windows certificate store (as src/trust.js baseCa), with full checks
// (rejectUnauthorized, hostname). The admin's set-up script imports the server's own CA into the PC's trusted roots
// (only administrators can), so the agent trusts that server the same way Windows does. There is no leaf pin and
// no "accept anything" here. opts.ca adds certificates (tests). The agent bundle has src/agent, src/agent-svc and
// src/nc.js (scripts/Build-Agent.ps1), so this does not require ../trust.
// A CA whose NameConstraints BoringSSL refuses (any CA with iPAddress constraints) is given to TLS as its nc.anchor()
// copy and its constraints are checked by nc.js; without that every connection to that server fails in Electron.
const tls = require('tls');
const http = require('http');
const https = require('https');
const nc = require('../nc');

let baseCache = null;
// {pems, anchors}: Node's roots plus the Windows store, prepared by nc.forStore.
function baseTrust() {
  if (baseCache) return baseCache;
  const set = new Set();
  for (const kind of ['default', 'system']) {
    try { for (const pem of tls.getCACertificates(kind)) set.add(pem); } catch (e) { if (kind === 'default') for (const pem of tls.rootCertificates) set.add(pem); }
  }
  baseCache = nc.forStore([...set]);
  return baseCache;
}

function baseCa() {
  return baseTrust().pems;
}

function httpsAgent(opts) {
  const base = baseTrust();
  const extra = nc.forStore((opts && opts.ca) || []);
  const anchors = [...base.anchors, ...extra.anchors];
  return new https.Agent({ keepAlive: false, rejectUnauthorized: true, ca: [...base.pems, ...extra.pems],
    checkServerIdentity: (host, cert) => nc.constraintError(anchors, cert) || tls.checkServerIdentity(host, cert) });
}

function makeRequester(server, opts) {
  const u = new URL(server);
  const isHttps = u.protocol === 'https:';
  const lib = isHttps ? https : http;
  const agent = isHttps ? httpsAgent(opts) : undefined;
  return function request(o) {
    return new Promise((resolve, reject) => {
      const headers = Object.assign({ 'user-agent': 'AiSignX-Agent' }, o.headers || {});
      const req = lib.request({ protocol: u.protocol, hostname: u.hostname.replace(/^\[|\]$/g, ''), port: u.port || undefined,
        method: o.method, path: o.path, headers, agent, timeout: o.timeoutMs || 20000 }, (res) => resolve(res));
      req.on('timeout', () => req.destroy(new Error('timeout')));
      req.on('error', reject);
      if (o.body) o.body.pipe(req); else req.end();
    });
  };
}

module.exports = { makeRequester, baseCa };
