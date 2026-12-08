# Double Agents lobby setup

The waiting room uses Supabase for shared lobby state and live player updates. Lobby creation, joining, player limits, leader transfer, and starting rules are checked by database functions; do not replace these with browser-only checks.

## One-time setup

1. Create a Supabase project.
2. In **Authentication → Providers**, enable **Anonymous Sign-Ins**.
3. Open the SQL Editor and run [`supabase-setup.sql`](./supabase-setup.sql).
4. Copy the project URL and the public anon/publishable key into [`supabase-config.js`](./supabase-config.js). Never put a `service_role` key in browser code.
5. Serve this folder over HTTP (for example, `python -m http.server 8000`) and open `http://localhost:8000/`. ES modules and Supabase auth do not work reliably from a `file://` URL.

## Lobby behavior

- Codes are six digits. Code lookups are limited to 10 attempts per anonymous account per minute.
- A lobby holds at most 15 players and needs at least 7 online players to start.
- A player's anonymous session lets them reclaim their seat while the lobby is waiting. Inactive non-leaders are removed after two minutes.
- If the leader is offline for 60 seconds, leadership moves to the earliest active player; if nobody is active and the leader stays offline for two minutes, the lobby closes. When the leader explicitly leaves, leadership transfers to an active player first, then the earliest remaining player.
- Starting is an irreversible server-side state change. New joins are rejected; the destination is currently a placeholder, and game reconnection is not implemented.
- Abandoned waiting lobbies (no player heartbeat for two minutes) are cleaned up when a new lobby is created; started/closed lobbies older than one day are also cleaned up at that time.

Anonymous identities are browser-specific, shared between tabs in the same browser, and are not recoverable after browser storage is cleared. For production, configure Supabase Auth rate limits and add trusted server/Edge Function rate limits for lobby creation and code lookups; per-account limits alone cannot prevent abuse from many anonymous accounts.
