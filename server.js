/**
 * Marketing Mayhem × Jammie.AI — Backend Server
 * ----------------------------------------------
 * 1. Serves the static game frontend (index.html + assets)
 * 2. REST API:
 *    - GET  /api/health
 *    - POST /api/waitlist       (verified referral attribution + deduplication)
 *    - GET  /api/waitlist/stats (total waitlist count & referral lookup)
 * 3. Socket.io Real-Time Multiplayer Backend:
 *    - Room creation, joining, host reassignment, and 60Hz relay of pos/claims/snapshots
 */

import http from 'node:http';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Server } from 'socket.io';
import { WaitlistStore } from './backend/waitlistStore.js';
import { SupabaseWaitlistStore } from './backend/supabaseStore.js';
import { MultiplayerRoomManager } from './backend/mpRooms.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PORT = Number(process.env.PORT || 3000);

const MIME_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.svg': 'image/svg+xml',
  '.json': 'application/json; charset=utf-8'
};

export function createAppServer({ waitlistPath } = {}) {
  const defaultLocalPath = path.join(__dirname, 'data', 'waitlist.json');
  const localStore = new WaitlistStore(waitlistPath || defaultLocalPath);
  const useLocalOnly = Boolean(waitlistPath) || process.env.USE_LOCAL_WAITLIST === '1';
  const waitlistStore = useLocalOnly
    ? localStore
    : new SupabaseWaitlistStore({ fallbackStore: localStore });
  const roomManager = new MultiplayerRoomManager();

  function sendJson(res, status, body) {
    res.writeHead(status, {
      'Content-Type': 'application/json; charset=utf-8',
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
      'Access-Control-Allow-Headers': 'Content-Type'
    });
    res.end(JSON.stringify(body));
  }

  async function readJsonBody(req) {
    const chunks = [];
    let total = 0;
    for await (const chunk of req) {
      total += chunk.length;
      if (total > 64 * 1024) throw new Error('Payload too large');
      chunks.push(chunk);
    }
    const raw = Buffer.concat(chunks).toString('utf8');
    return raw ? JSON.parse(raw) : {};
  }

  const httpServer = http.createServer(async (req, res) => {
    try {
      const reqUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);

      if (req.method === 'OPTIONS') {
        sendJson(res, 204, {});
        return;
      }

      if (reqUrl.pathname === '/api/health' && req.method === 'GET') {
        const stats = await waitlistStore.getStats();
        sendJson(res, 200, {
          ok: true,
          activeRooms: roomManager.rooms.size,
          waitlistCount: stats.totalSignups
        });
        return;
      }

      if (reqUrl.pathname === '/api/waitlist' && req.method === 'POST') {
        const body = await readJsonBody(req).catch(() => null);
        if (!body) {
          sendJson(res, 400, { error: 'Invalid JSON body' });
          return;
        }
        const result = await waitlistStore.register(body);
        if (!result.ok) {
          sendJson(res, result.status, { error: result.error });
          return;
        }
        sendJson(res, result.status, result.record);
        return;
      }

      if (reqUrl.pathname === '/api/waitlist/stats' && req.method === 'GET') {
        const code = reqUrl.searchParams.get('code');
        const stats = await waitlistStore.getStats(code);
        sendJson(res, 200, stats);
        return;
      }

      if (reqUrl.pathname === '/api/runs' && req.method === 'POST') {
        const body = await readJsonBody(req).catch(() => null);
        if (!body) {
          sendJson(res, 400, { error: 'Invalid JSON body' });
          return;
        }
        if (typeof waitlistStore.logGameRun === 'function') {
          const result = await waitlistStore.logGameRun(body);
          sendJson(res, 201, result);
        } else {
          sendJson(res, 200, { ok: true, localOnly: true });
        }
        return;
      }

      // Static file handler
      let relPath = decodeURIComponent(reqUrl.pathname);
      if (relPath === '/') relPath = '/index.html';
      if (relPath === '/owner' || relPath === '/owner/') relPath = '/owner.html';

      const safePath = path.normalize(relPath).replace(/^(\.\.[/\\])+/, '');
      const fullPath = path.join(__dirname, safePath);
      if (!fullPath.startsWith(__dirname)) {
        res.writeHead(403);
        res.end('Forbidden');
        return;
      }

      const stat = await fs.stat(fullPath).catch(() => null);
      if (!stat || !stat.isFile()) {
        res.writeHead(404);
        res.end('Not found');
        return;
      }

      const ext = path.extname(fullPath).toLowerCase();
      const content = await fs.readFile(fullPath);
      const headers = { 'Content-Type': MIME_TYPES[ext] || 'application/octet-stream' };
      if (ext === '.html') {
        headers['Cache-Control'] = 'no-store';
      }
      res.writeHead(200, headers);
      res.end(content);
    } catch {
      res.writeHead(500);
      res.end('Internal server error');
    }
  });

  const io = new Server(httpServer, {
    cors: { origin: '*' }
  });

  function leaveCurrentRoom(socket) {
    const code = socket.data.roomCode;
    const playerId = socket.data.playerId;
    if (!code || !playerId) return;

    socket.leave(code);
    socket.data.roomCode = null;
    socket.data.playerId = null;

    const res = roomManager.leaveRoom(code, playerId);
    if (res.room) {
      io.to(code).emit('mp:roster', {
        code: res.room.code,
        hostId: res.room.hostId,
        players: res.room.players,
        hostChanged: res.hostChanged
      });
    }
  }

  io.on('connection', (socket) => {
    socket.on('mp:create', ({ code, player }) => {
      if (!player?.id) return;
      leaveCurrentRoom(socket);
      const room = roomManager.createRoom(player, code);
      socket.data.roomCode = room.code;
      socket.data.playerId = player.id;
      socket.join(room.code);
      socket.emit('mp:created', { code: room.code, hostId: room.hostId });
      io.to(room.code).emit('mp:roster', {
        code: room.code,
        hostId: room.hostId,
        players: room.players
      });
    });

    socket.on('mp:join', ({ code, player }) => {
      if (!player?.id) return;
      const res = roomManager.joinRoom(code, player);
      if (!res.ok) {
        socket.emit('mp:error', { message: res.error });
        return;
      }
      leaveCurrentRoom(socket);
      socket.data.roomCode = res.room.code;
      socket.data.playerId = player.id;
      socket.join(res.room.code);
      socket.emit('mp:joined', { code: res.room.code, hostId: res.room.hostId });
      io.to(res.room.code).emit('mp:roster', {
        code: res.room.code,
        hostId: res.room.hostId,
        players: res.room.players
      });
    });

    socket.on('mp:rename', ({ code, name }) => {
      const room = roomManager.renamePlayer(code || socket.data.roomCode, socket.data.playerId, name);
      if (room) {
        io.to(room.code).emit('mp:roster', {
          code: room.code,
          hostId: room.hostId,
          players: room.players
        });
      }
    });

    socket.on('mp:start', ({ code }) => {
      const targetCode = code || socket.data.roomCode;
      const res = roomManager.startRoom(targetCode, socket.data.playerId);
      if (!res.ok) return;
      io.to(res.room.code).emit('mp:msg', {
        sender: socket.data.playerId,
        type: 'start'
      });
    });

    socket.on('mp:finish', ({ code }) => {
      const targetCode = code || socket.data.roomCode;
      roomManager.resetRoomToLobby(targetCode, socket.data.playerId);
    });

    socket.on('mp:msg', (payload) => {
      const targetCode = socket.data.roomCode;
      if (!targetCode || !payload) return;
      if (payload.type === 'start') {
        roomManager.startRoom(targetCode, socket.data.playerId);
      }
      socket.to(targetCode).emit('mp:msg', {
        ...payload,
        sender: socket.data.playerId
      });
    });

    socket.on('mp:leave', () => leaveCurrentRoom(socket));
    socket.on('disconnect', () => leaveCurrentRoom(socket));
  });

  return { httpServer, io, waitlistStore, roomManager };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const { httpServer } = createAppServer();
  httpServer.listen(PORT, () => {
    console.log(`Marketing Mayhem × Jammie.AI Server running at http://localhost:${PORT}`);
  });
}
