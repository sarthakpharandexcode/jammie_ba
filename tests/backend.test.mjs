import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { EventEmitter } from 'node:events';
import { Readable } from 'node:stream';
import { WaitlistStore } from '../backend/waitlistStore.js';
import { SupabaseWaitlistStore } from '../backend/supabaseStore.js';
import { MultiplayerRoomManager } from '../backend/mpRooms.js';
import { createAppServer } from '../server.js';

function invokeHttp(httpServer, method, url, jsonBody = null) {
  return new Promise((resolve, reject) => {
    const raw = jsonBody ? JSON.stringify(jsonBody) : '';
    const req = Readable.from(raw ? [Buffer.from(raw)] : []);
    req.method = method;
    req.url = url;
    req.headers = { host: 'localhost:3000', 'content-type': 'application/json' };

    const chunks = [];
    const res = new EventEmitter();
    res.statusCode = 200;
    res.headers = {};
    res.writeHead = (status, headers = {}) => {
      res.statusCode = status;
      Object.assign(res.headers, headers);
    };
    res.end = (chunk) => {
      if (chunk) chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk)));
      resolve({
        status: res.statusCode,
        text: Buffer.concat(chunks).toString('utf8')
      });
    };
    httpServer.emit('request', req, res);
    setTimeout(() => reject(new Error('HTTP timeout')), 2000);
  });
}

test('WaitlistStore enforces deduplication, anti-cheat referral guards, and persistence', async () => {
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'jammie-wl-'));
  const dbPath = path.join(tmpDir, 'waitlist.json');

  const store = new WaitlistStore(dbPath);
  const first = await store.register({
    name: 'Dhruv',
    email: 'dhruv@brand.com',
    deviceId: 'AXM-1111',
    completedChallenge: true,
    soloScore: 4
  });
  assert.equal(first.ok, true);
  assert.equal(first.record.duplicateEmail, false);
  const dhruvCode = first.record.referralCode;
  assert.ok(dhruvCode.startsWith('DHRUV'));

  // Duplicate email returns existing record
  const dup = await store.register({
    name: 'Dhruv',
    email: 'DHRUV@brand.com',
    deviceId: 'AXM-9999',
    completedChallenge: true
  });
  assert.equal(dup.record.duplicateEmail, true);
  assert.equal(dup.record.referralCode, dhruvCode);

  // Same device referral must NOT be attributed
  const sameDevice = await store.register({
    name: 'Alt',
    email: 'alt@brand.com',
    referredBy: dhruvCode,
    deviceId: 'AXM-1111',
    completedChallenge: true
  });
  assert.equal(sameDevice.record.referredBy, null);

  // Legitimate friend from different device + completed challenge increments verifiedCount
  const friend = await store.register({
    name: 'Aarav',
    email: 'aarav@glowlab.co',
    referredBy: dhruvCode,
    deviceId: 'AXM-2222',
    completedChallenge: true
  });
  assert.equal(friend.record.referredBy, dhruvCode);

  // Reload from disk to verify persistence
  const store2 = new WaitlistStore(dbPath);
  const stats = await store2.getStats(dhruvCode);
  assert.equal(stats.totalSignups, 3);
  assert.equal(stats.verifiedCount, 1);

  await fs.rm(tmpDir, { recursive: true, force: true });
});

test('MultiplayerRoomManager handles create, join, host migration, and empty cleanup', () => {
  const mgr = new MultiplayerRoomManager();
  const created = mgr.createRoom({ id: 'P-1', name: 'Dhruv' }, 'AXM1');
  assert.equal(created.code, 'AXM1');
  assert.equal(created.players.length, 1);
  assert.equal(created.players[0].isHost, true);

  const joined = mgr.joinRoom('AXM1', { id: 'P-2', name: 'Aarav' });
  assert.equal(joined.ok, true);
  assert.equal(joined.room.players.length, 2);

  // Host leaves -> Aarav becomes new Host
  const afterLeave = mgr.leaveRoom('AXM1', 'P-1');
  assert.equal(afterLeave.hostChanged, true);
  assert.equal(afterLeave.newHostId, 'P-2');
  assert.equal(afterLeave.room.players[0].isHost, true);

  // Last player leaves -> room deleted
  const afterEmpty = mgr.leaveRoom('AXM1', 'P-2');
  assert.equal(afterEmpty.room, null);
  assert.equal(mgr.rooms.size, 0);

  // Joining unknown room fails cleanly
  assert.equal(mgr.joinRoom('NONE', { id: 'P-3', name: 'Sam' }).ok, false);
});

test('HTTP server serves index.html with initial PLAY MULTIPLAYER button and live /api/waitlist', async () => {
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'jammie-srv-'));
  const { httpServer } = createAppServer({ waitlistPath: path.join(tmpDir, 'waitlist.json') });

  try {
    const htmlRes = await invokeHttp(httpServer, 'GET', '/');
    assert.equal(htmlRes.status, 200);
    assert.ok(htmlRes.text.includes('id="btn-intro-multiplayer"'));
    assert.ok(htmlRes.text.includes('PLAY MULTIPLAYER'));
    assert.ok(htmlRes.text.includes('content="/api/waitlist"'));

    const postRes = await invokeHttp(httpServer, 'POST', '/api/waitlist', {
      name: 'Kshitij',
      email: 'kshitij@chaicraft.com',
      deviceId: 'AXM-4242',
      completedChallenge: true,
      soloScore: 3
    });
    assert.equal(postRes.status, 201);
    const body = JSON.parse(postRes.text);
    assert.ok(body.referralCode.startsWith('KSHIT'));

    const healthRes = await invokeHttp(httpServer, 'GET', '/api/health');
    const health = JSON.parse(healthRes.text);
    assert.equal(health.ok, true);
    assert.equal(health.waitlistCount, 1);

    const ownerRes = await invokeHttp(httpServer, 'GET', '/owner');
    assert.equal(ownerRes.status, 200);
    assert.ok(ownerRes.text.includes('Owner Email Sign-In'));
    assert.ok(ownerRes.text.includes('claim_owner_access'));
  } finally {
    await fs.rm(tmpDir, { recursive: true, force: true });
  }
});

test('SupabaseWaitlistStore falls back cleanly to local WaitlistStore when Supabase is unreachable', async () => {
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'jammie-sb-'));
  const dbPath = path.join(tmpDir, 'waitlist.json');
  const fallbackStore = new WaitlistStore(dbPath);
  const sbStore = new SupabaseWaitlistStore({
    supabaseUrl: 'http://127.0.0.1:9',
    supabaseKey: 'test-key',
    fallbackStore
  });

  try {
    const res = await sbStore.register({
      name: 'Maya',
      email: 'maya@example.com',
      deviceId: 'AXM-8888',
      completedChallenge: true,
      soloScore: 5
    });
    assert.equal(res.ok, true);
    assert.equal(res.status, 201);
    assert.ok(res.record.referralCode.startsWith('MAYA'));

    const stats = await sbStore.getStats(res.record.referralCode);
    assert.equal(stats.totalSignups, 1);
  } finally {
    await fs.rm(tmpDir, { recursive: true, force: true });
  }
});
