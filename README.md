# Marketing Mayhem × Jammie.AI — Backend & Multiplayer Edition

Built around [Radha-1024/Axiom](https://github.com/Radha-1024/Axiom.git) with a persistent Node.js backend, Socket.io real-time multiplayer sync, and an initial-stage **PLAY MULTIPLAYER** entry button.

## What's Included

1. **Initial-Stage Multiplayer Entry** ([index.html](index.html))
   - `#screen-intro` features both **`PLAY NOW`** (Solo 15s Sprint + Jammie Lifeline) and **`PLAY MULTIPLAYER`** (`#btn-intro-multiplayer`) right on the opening screen.
   - `?room=CODE` invite links jump directly into the Multiplayer Lobby (`#screen-mp-lobby`) with inline nickname setup.
2. **Waitlist & Referral Integrity Backend** ([backend/waitlistStore.js](backend/waitlistStore.js), [server.js](server.js))
   - `POST /api/waitlist`: Email deduplication, deterministic referral codes, self-referral & same-device anti-cheat guards, and atomic JSON persistence (`data/waitlist.json`).
   - `GET /api/waitlist/stats` & `GET /api/health`.
3. **Socket.io Real-Time Multiplayer Backend** ([backend/mpRooms.js](backend/mpRooms.js), [server.js](server.js))
   - Handles room creation (`mp:create`), joining (`mp:join`), nickname updates (`mp:rename`), match start (`mp:start`), low-latency position/jam/Jammie state relay (`mp:msg`), host reassignment on disconnect, and empty room cleanup.

## Run & Test

```bash
npm install
npm test
npm start
```
# making_backend
# making_backend
# wholebackend_jammie
# jammie_ba
