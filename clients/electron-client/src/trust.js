'use strict';
// TLS trust for the hop from the loopback proxy to the AiSignX server.
// Order: public CAs and CAs in the OS store first; then the server's own CA (cfg.caPem, CA pinning:
// any certificate it issued, with the normal hostname check); then, only on older installs, the leaf
// certificate the user trusted in setup (cfg.certPin, hostname check skipped for that leaf only).
// rejectUnauthorized stays true on every agent. Chromium never talks to the server (it loads the
// loopback proxy), so there is no certificate-error override or setCertificateVerifyProc.
// A CA with NameConstraints is given to TLS without them and checked by nc.js (BoringSSL in Electron rejects
// IP address constraints outright); a certificate it issued outside its names is refused. The same applies to
// a CA in the OS store whose constraints BoringSSL refuses (nc.forStore).
const tls = require('tls');
const net = require('net');
const http = require('http');
const https = require('https');
const { X509Certificate } = require('crypto');
const caMod = require('./ca');
const nc = require('./nc');

let baseCaCache = null;

// Bundled Mozilla roots plus the OS store, so internal CAs installed in Windows work: {pems, anchors}.
// A store CA whose NameConstraints BoringSSL refuses is given to TLS as its nc.anchor() copy (nc.forStore);
// without that, every certificate it issued fails in Electron ("unsupported name constraint type").
function baseTrust() {
  if (baseCaCache) return baseCaCache;
  const set = new Set();
  for (const kind of ['default', 'system']) {
    try {
      for (const pem of tls.getCACertificates(kind)) set.add(pem);
    } catch (e) {
      if (kind === 'default') for (const pem of tls.rootCertificates) set.add(pem);
    }
  }
  baseCaCache = nc.forStore([...set]);
  return baseCaCache;
}

function baseCa() {
  return baseTrust().pems;
}

// opts.ca (tests) in place of the base list, prepared the same way.
function trustFor(opts) {
  return opts && opts.ca ? nc.forStore(opts.ca) : baseTrust();
}

function pinnedIdentity(pin) {
  return (host, cert) => (cert && cert.fingerprint256 === pin ? undefined : tls.checkServerIdentity(host, cert));
}

// The CA as TLS gets it (nc.anchor); a malformed NameConstraints extension stays as it is, so TLS refuses it.
function anchorOf(pem) {
  try { return nc.anchor(pem); } catch (e) { return { pem, nc: null, x509: null }; }
}

// One keep-alive agent per configuration. opts.ca overrides the base CA list (tests).
function agentFor(cfg, opts) {
  const isHttps = typeof cfg.serverUrl === 'string' && cfg.serverUrl.startsWith('https:');
  if (!isHttps) return new http.Agent({ keepAlive: true, maxSockets: 64 });
  const base = trustFor(opts);
  const options = { keepAlive: true, maxSockets: 64, rejectUnauthorized: true };
  const own = [];
  if (cfg.caPem) own.push(anchorOf(cfg.caPem));
  const pin = cfg.certPin && cfg.certPin.sha256 ? cfg.certPin : null;
  if (pin && pin.caPem) own.push(anchorOf(pin.caPem));
  options.ca = [...base.pems, ...own.map((a) => a.pem)];
  const anchors = [...base.anchors, ...own];
  // The hostname check is skipped only when the pin matches: LAN IPs are often
  // missing from a self-signed certificate's SAN.
  const identity = pin ? pinnedIdentity(pin.sha256) : tls.checkServerIdentity;
  options.checkServerIdentity = (host, cert) => nc.constraintError(anchors, cert) || identity(host, cert);
  return new https.Agent(options);
}

const CERT_CODES = new Set([
  'DEPTH_ZERO_SELF_SIGNED_CERT', 'SELF_SIGNED_CERT_IN_CHAIN', 'UNABLE_TO_VERIFY_LEAF_SIGNATURE',
  'UNABLE_TO_GET_ISSUER_CERT', 'UNABLE_TO_GET_ISSUER_CERT_LOCALLY', 'CERT_HAS_EXPIRED',
  'CERT_NOT_YET_VALID', 'CERT_UNTRUSTED', 'CERT_SIGNATURE_FAILURE', 'CERT_REVOKED',
  'ERR_TLS_CERT_ALTNAME_INVALID', 'HOSTNAME_MISMATCH', 'INVALID_CA', 'CERT_REJECTED',
  'ERR_TLS_CERT_NAME_CONSTRAINTS',
]);

function isCertError(err) {
  // OpenSSL reports a name constraints failure as code UNSPECIFIED ("permitted subtree violation").
  return !!err && (CERT_CODES.has(err.code) || /certificate|subtree violation|name constraint/i.test(err.message || ''));
}

// The certificate is trusted but does not name the address that was used.
function isHostnameError(err) {
  return !!err && (err.code === 'ERR_TLS_CERT_ALTNAME_INVALID' || err.code === 'HOSTNAME_MISMATCH');
}

// Error classes shared by the proxy and setup: network | tls-pin-mismatch | tls-untrusted.
function classify(err, cfg) {
  if (isCertError(err)) return cfg && (cfg.certPin || cfg.caPem) ? 'tls-pin-mismatch' : 'tls-untrusted';
  return 'network';
}

function topOfChain(peer) {
  let cur = peer;
  const seen = new Set();
  while (cur && cur.issuerCertificate && cur.issuerCertificate !== cur && !seen.has(cur.fingerprint256)) {
    seen.add(cur.fingerprint256);
    cur = cur.issuerCertificate;
  }
  return cur;
}

function selfSigned(x509) {
  try {
    return x509.subject === x509.issuer && x509.verify(x509.publicKey);
  } catch (e) {
    return false;
  }
}

// TLS handshake that only reads the presented certificate for the setup trust card, then
// destroys the socket. No HTTP bytes are sent. Verification is reported, not enforced,
// because this exists to show the user a certificate that the system does not trust yet.
function capture(url, opts) {
  const u = new URL(url);
  const timeoutMs = (opts && opts.timeoutMs) || 8000;
  const host = u.hostname.replace(/^\[|\]$/g, '');
  const base = trustFor(opts);
  return new Promise((resolve, reject) => {
    const socket = tls.connect({
      host,
      port: Number(u.port) || 443,
      servername: net.isIP(host) ? undefined : host,
      ca: base.pems,
      rejectUnauthorized: false, // read-only probe: the socket is destroyed before any data
      ALPNProtocols: ['http/1.1'],
    });
    const timer = setTimeout(() => { socket.destroy(); reject(Object.assign(new Error('timeout'), { code: 'ETIMEDOUT' })); }, timeoutMs);
    socket.once('error', (err) => { clearTimeout(timer); reject(err); });
    socket.once('secureConnect', () => {
      clearTimeout(timer);
      try {
        // getPeerCertificate(true) first: calling getPeerX509Certificate() before it
        // empties the detailed chain in Node 24.
        const peer = socket.getPeerCertificate(true);
        const leaf = new X509Certificate(peer.raw);
        const top = topOfChain(peer);
        let caPem = null;
        if (top && top.raw) {
          const topX = new X509Certificate(top.raw);
          if (selfSigned(topX)) caPem = topX.toString();
        }
        const ncErr = socket.authorized ? nc.constraintError(base.anchors, peer) : undefined;
        const hostOk = !ncErr && !tls.checkServerIdentity(host, peer);
        const issuer = caPem ? caMod.issuingCa(leaf.toString(), caPem) : null; // the server's own CA, sent with the leaf
        resolve({
          fingerprint: leaf.fingerprint256,
          subject: leaf.subject.replace(/\n/g, ', '),
          issuer: leaf.issuer.replace(/\n/g, ', '),
          validTo: leaf.validTo,
          trusted: socket.authorized && hostOk,
          reason: socket.authorized ? (ncErr ? ncErr.message : hostOk ? '' : 'hostname') : String(socket.authorizationError || ''),
          caPem,
          pinnable: !!caPem,
          caSha256: issuer ? issuer.sha256 : null,
        });
      } catch (e) {
        reject(e);
      } finally {
        socket.destroy();
      }
    });
  });
}

module.exports = { baseCa, agentFor, capture, classify, isCertError, isHostnameError };
