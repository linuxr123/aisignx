'use strict';
// The setup window: a normal (not kiosk) window where the server address is entered and
// tested, and an untrusted certificate can be pinned (trust on first use).
const path = require('path');
const { BrowserWindow, ipcMain } = require('electron');
const config = require('./config');
const { checkServer } = require('./health');
const trust = require('./trust');
const { portFree } = require('./proxy/server');
const log = require('./log');

async function firstFreePort() {
  for (let p = config.PORT_MIN; p <= config.PORT_MAX; p++) {
    if (await portFree(p)) return p;
  }
  throw new Error('No free local port in ' + config.PORT_MIN + '-' + config.PORT_MAX);
}

// The saved config keeps every other field (the unlock PIN hash); a new server drops the PIN
// and the display options, which belong to a display on the old server.
function nextConfig(prev, fields, serverChanged) {
  const next = Object.assign({}, prev, fields);
  if (serverChanged) Object.assign(next, { unlock: null, allowInput: true, kioskLock: false });
  // Another server's CA never carries over; neither does a CA on plain http.
  const dropCa = (serverChanged && !('caPem' in fields)) || !String(next.serverUrl).startsWith('https:');
  if (dropCa && (next.caSha256 || next.caPem)) Object.assign(next, { caSha256: null, caPem: null });
  return next;
}

const HOST_MSG = "The server's certificate does not name this address. Issue it again on System > HTTPS " +
  '(Issue again with these addresses), or use an address it names.';
const CA_FAILED_MSG = "The server's CA does not accept its certificate here";

// The chain carried the server's CA: would a CA pin work at this address? A CA pin checks the host name (a leaf
// pin did not). -> 'ok' | 'host' (the certificate does not name the address) | 'failed'
async function caCheck(serverUrl, card, check) {
  const r = await (check || checkServer)({ serverUrl, certPin: null, caSha256: card.caSha256, caPem: card.caPem }, { capture: false });
  if (r.result === 'ok' || r.result === 'not-aisignx') return 'ok';
  if (r.result === 'untrusted' && trust.isHostnameError({ code: r.code })) return 'host';
  return 'failed';
}

// What Save keeps for a trusted card: the CA when it works here; else only with mode 'leaf' (the person chose
// "Trust only this certificate") the old leaf pin. -> {certPin, ca: {caSha256, caPem} | null} | {error}
function trustFor(card, mode) {
  if (card.caSha256 && card.caCheck === 'ok') return { certPin: null, ca: { caSha256: card.caSha256, caPem: card.caPem } };
  if (card.caSha256 && mode !== 'leaf') return { error: card.caCheck === 'host' ? HOST_MSG : CA_FAILED_MSG + '.' };
  return { certPin: { sha256: card.fingerprint, caPem: card.caPem }, ca: null };
}

// opts: {dataDir, getConfig(), clientId, version, onSaved(cfg, {serverChanged}), onForget(),
//   onOpen() (optional: a new setup window appeared), onClosed(), quit()}
function createSetup(opts) {
  let win = null;
  let lastCapture = null; // {serverUrl, card} from the last untrusted test; the PEM stays in main

  function fromSetup(event) {
    return !!win && !win.isDestroyed() && event.sender === win.webContents;
  }
  function handle(channel, fn) {
    ipcMain.handle(channel, async (event, arg) => {
      if (!fromSetup(event)) throw new Error('not allowed');
      return fn(arg);
    });
  }

  handle('setup:get-config', () => {
    const c = opts.getConfig();
    return { serverUrl: c.serverUrl, trusted: !!(c.certPin || c.caPem), autostart: c.autostart !== false,
      port: c.port, clientId: opts.clientId, version: opts.version };
  });

  handle('setup:test', async (input) => {
    let serverUrl;
    try { serverUrl = config.normalizeServerUrl(input); } catch (e) { return { result: 'invalid', message: e.message }; }
    const saved = opts.getConfig();
    const same = saved.serverUrl === serverUrl;
    const r = await checkServer({ serverUrl, certPin: same ? saved.certPin : null,
      caSha256: same ? saved.caSha256 : null, caPem: same ? saved.caPem : null });
    const u = new URL(serverUrl);
    const out = { result: r.result, message: r.message, serverUrl,
      httpWarning: u.protocol === 'http:' && !config.isPrivateHost(u.hostname) };
    if (r.card) {
      const card = Object.assign({}, r.card);
      if (card.pinnable && card.caSha256) {
        card.caCheck = await caCheck(serverUrl, card);
        if (card.caCheck === 'host') out.message = HOST_MSG;
        else if (card.caCheck === 'failed') out.message = CA_FAILED_MSG + '. Issue it again on System > HTTPS.';
      }
      lastCapture = { serverUrl, card };
      out.card = { fingerprint: card.fingerprint, subject: card.subject, issuer: card.issuer,
        validTo: card.validTo, pinnable: card.pinnable, pinMismatch: !!r.pinMismatch, caCheck: card.caCheck || '',
        caFingerprint: card.caSha256 ? card.caSha256.toUpperCase().match(/../g).join(':') : '' };
    }
    log.info('setup test', serverUrl, r.result, lastCapture && lastCapture.card.caCheck ? 'CA check: ' + lastCapture.card.caCheck : '');
    return out;
  });

  handle('setup:save', async (input) => {
    let serverUrl;
    try { serverUrl = config.normalizeServerUrl(input.serverUrl); } catch (e) { return { ok: false, message: e.message }; }
    const prev = opts.getConfig();
    const serverChanged = !!prev.serverUrl && prev.serverUrl !== serverUrl;
    let certPin = serverChanged ? null : prev.certPin;
    const trustFields = {};
    if (input.trust && lastCapture && lastCapture.serverUrl === serverUrl && lastCapture.card.pinnable) {
      // The server sent its own CA with the certificate: trust the CA (renewals keep working), not this one leaf,
      // unless the CA cannot work at this address and the person chose to trust only this certificate.
      const t = trustFor(lastCapture.card, input.trustMode);
      if (t.error) return { ok: false, message: t.error };
      certPin = t.certPin;
      if (t.ca) Object.assign(trustFields, t.ca);
    }
    if (!serverUrl.startsWith('https:')) certPin = null;
    let port = prev.port;
    try {
      // Chosen once: the display cookie and localStorage belong to this loopback origin.
      if (!port) port = await firstFreePort();
    } catch (e) {
      return { ok: false, message: e.message };
    }
    const next = nextConfig(prev, Object.assign({ serverUrl, port, certPin, autostart: !!input.autostart }, trustFields), serverChanged);
    try {
      const saved = config.saveConfig(opts.dataDir, next);
      log.info('setup saved', serverUrl, 'leaf pin:', !!saved.certPin, 'CA:', saved.caSha256 ? saved.caSha256.slice(0, 16) : 'none',
        'server changed:', serverChanged);
      await opts.onSaved(saved, { serverChanged });
      return { ok: true };
    } catch (e) {
      log.error('setup save failed', e.message);
      return { ok: false, message: 'Could not save the settings: ' + e.message };
    }
  });

  handle('setup:forget', async () => {
    lastCapture = null;
    await opts.onForget();
    return { ok: true };
  });
  handle('setup:close', () => { if (win) win.close(); return true; });
  handle('setup:quit', () => { opts.quit(); return true; });

  function open(aboveKiosk) {
    if (win && !win.isDestroyed()) {
      win.show();
      win.focus();
      return win;
    }
    win = new BrowserWindow({
      width: 720,
      height: 800,
      show: false,
      title: 'AiSignX Player setup',
      autoHideMenuBar: true,
      alwaysOnTop: !!aboveKiosk,
      backgroundColor: '#f4f5f7',
      webPreferences: {
        contextIsolation: true,
        sandbox: true,
        nodeIntegration: false,
        spellcheck: false,
        preload: path.join(__dirname, 'preload-setup.js'),
      },
    });
    win.setMenuBarVisibility(false);
    win.webContents.on('will-navigate', (event) => event.preventDefault());
    win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
    win.once('ready-to-show', () => { win.show(); win.focus(); });
    win.on('closed', () => { win = null; lastCapture = null; opts.onClosed(); });
    if (typeof opts.onOpen === 'function') opts.onOpen();
    win.loadFile(path.join(__dirname, 'ui', 'setup.html')).catch((e) => log.error('setup load', e.message));
    return win;
  }

  function close() {
    if (win && !win.isDestroyed()) win.close();
  }

  return { open, close, get window() { return win; } };
}

module.exports = { createSetup, firstFreePort, nextConfig, caCheck, trustFor, HOST_MSG };
