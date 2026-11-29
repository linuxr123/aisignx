'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const config = require('../src/config');

function tmp() {
  return fs.mkdtempSync(path.join(os.tmpdir(), 'aisignx-cfg-'));
}

test('normalizeServerUrl accepts and normalizes addresses', () => {
  const n = config.normalizeServerUrl;
  assert.equal(n('192.168.1.20:5000'), 'http://192.168.1.20:5000');
  assert.equal(n('  https://Signage.Example.LAN/  '), 'https://signage.example.lan');
  assert.equal(n('http://host:80'), 'http://host');
  assert.equal(n('localhost:5000'), 'http://localhost:5000');
  assert.equal(n('http://[::1]:5000'), 'http://[::1]:5000');
  assert.equal(n('https://host:8443//'), 'https://host:8443');
});

test('normalizeServerUrl rejects bad addresses', () => {
  const n = config.normalizeServerUrl;
  for (const bad of ['', '   ', 'ftp://host', 'http://user:pw@host', 'http://user@host', 'http://host/path',
    'http://host/?a=1', 'http://host/#x', 'http://host?x', 'javascript:alert(1)', 'http://']) {
    assert.throws(() => n(bad), Error, bad);
  }
});

test('saveConfig writes atomically and loadConfig reads it back', () => {
  const dir = tmp();
  const pin = { sha256: Array(32).fill('AB').join(':'), caPem: '-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n' };
  const saved = config.saveConfig(dir, { serverUrl: '10.0.0.5:5000', port: 47800, certPin: pin, autostart: false });
  assert.equal(saved.serverUrl, 'http://10.0.0.5:5000');
  assert.ok(!fs.existsSync(path.join(dir, 'config.json.tmp')));
  const { config: cfg, status } = config.loadConfig(dir);
  assert.equal(status, 'ok');
  assert.deepEqual(cfg, { serverUrl: 'http://10.0.0.5:5000', port: 47800, certPin: pin, caSha256: null, caPem: null,
    autostart: false, unlock: null, allowInput: true, kioskLock: false });
  assert.ok(!JSON.stringify(cfg).toLowerCase().includes('token'));
});

test('loadConfig reports a missing file', () => {
  const r = config.loadConfig(tmp());
  assert.equal(r.status, 'missing');
  assert.equal(r.config.serverUrl, '');
});

test('a corrupt config is renamed to .bad and defaults are returned', () => {
  const dir = tmp();
  fs.writeFileSync(path.join(dir, 'config.json'), '{not json');
  const r = config.loadConfig(dir);
  assert.equal(r.status, 'corrupt');
  assert.equal(r.config.serverUrl, '');
  assert.ok(fs.existsSync(path.join(dir, 'config.json.bad')));
  assert.ok(!fs.existsSync(path.join(dir, 'config.json')));

  fs.writeFileSync(path.join(dir, 'config.json'), JSON.stringify({ serverUrl: 'http://h', port: 'x' }));
  assert.equal(config.loadConfig(dir).status, 'corrupt');
});

test('client_id is 32 hex characters and stable', () => {
  const dir = tmp();
  const a = config.clientId(dir);
  assert.match(a, /^[0-9a-f]{32}$/);
  assert.equal(config.clientId(dir), a);
  fs.writeFileSync(path.join(dir, 'client_id.txt'), 'garbage');
  const b = config.clientId(dir);
  assert.match(b, /^[0-9a-f]{32}$/);
  assert.notEqual(b, 'garbage');
});

const UNLOCK = { alg: 'pbkdf2-sha256', iter: 200000, salt: '000102030405060708090a0b0c0d0e0f',
  hash: '37cff31b6ad22b037e276408739e6702ab1a83eca9924fef485e1089b3c3ce2d' };

test('the unlock PIN hash is saved and read back', () => {
  const dir = tmp();
  config.saveConfig(dir, { serverUrl: 'http://h:5000', port: 47801, unlock: UNLOCK });
  assert.deepEqual(config.loadConfig(dir).config.unlock, UNLOCK);
  assert.equal(config.defaults().unlock, null);
});

test('a bad unlock value is dropped without renaming the config', () => {
  const dir = tmp();
  for (const bad of [{ alg: 'md5' }, 'x', Object.assign({}, UNLOCK, { iter: 5 }), [UNLOCK]]) {
    fs.writeFileSync(path.join(dir, 'config.json'), JSON.stringify({ serverUrl: 'http://h:5000', port: 47801, unlock: bad }));
    const r = config.loadConfig(dir);
    assert.equal(r.status, 'ok');
    assert.equal(r.config.unlock, null);
    assert.equal(r.config.serverUrl, 'http://h:5000');
    assert.ok(!fs.existsSync(path.join(dir, 'config.json.bad')));
  }
});

test('allowInput and kioskLock are saved; non-boolean values fall back to the defaults', () => {
  const dir = tmp();
  config.saveConfig(dir, { serverUrl: 'http://h:5000', port: 47801, allowInput: false, kioskLock: true });
  const c = config.loadConfig(dir).config;
  assert.equal(c.allowInput, false);
  assert.equal(c.kioskLock, true);
  fs.writeFileSync(path.join(dir, 'config.json'), JSON.stringify({ serverUrl: 'http://h:5000', port: 47801, allowInput: 'no', kioskLock: 1 }));
  const r = config.loadConfig(dir);
  assert.equal(r.status, 'ok');
  assert.equal(r.config.allowInput, true);
  assert.equal(r.config.kioskLock, false);
});

test('settingsPatch follows the manifest settings', () => {
  const cfg = Object.assign(config.defaults(), { serverUrl: 'http://h:5000', port: 47801 });
  const p = config.settingsPatch;
  assert.deepEqual(p(cfg, undefined), {});                 // old server: no settings
  assert.deepEqual(p(cfg, null), {});
  assert.deepEqual(p(cfg, { orientation: 0 }), {});       // nothing that differs
  assert.deepEqual(p(cfg, { allow_input: false, kiosk_lock: true, unlock: UNLOCK }),
    { allowInput: false, kioskLock: true, unlock: UNLOCK });
  const locked = Object.assign({}, cfg, { kioskLock: true, unlock: UNLOCK, allowInput: false });
  assert.deepEqual(p(locked, { allow_input: false, unlock: UNLOCK }), { kioskLock: false }); // no kiosk_lock: off
  assert.deepEqual(p(locked, { kiosk_lock: 'yes', unlock: UNLOCK, allow_input: false }), { kioskLock: false });
  assert.deepEqual(p(locked, { kiosk_lock: true, allow_input: 'x' }), {});  // bad allow_input, no unlock: kept
  assert.deepEqual(p(locked, { kiosk_lock: true, unlock: null }), { unlock: null });
});
