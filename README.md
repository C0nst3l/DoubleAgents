# Double Agents lobby setup

The waiting room uses Supabase for shared lobby state and live player updates. Lobby creation, joining, player limits, leader transfer, and starting rules are checked by database functions; do not replace these with browser-only checks.

## One-time setup

1. Create a Supabase project.
2. In **Authentication → Providers**, enable **Anonymous Sign-Ins**.
3. Open the SQL Editor and run [`supabase-setup.sql`](./supabase-setup.sql).
4. Run [`supabase-game-setup.sql`](./supabase-game-setup.sql) to add the game tables, protected RPCs, and Realtime refresh broadcasts. It is safe to re-run.
5. Copy the project URL and the public anon/publishable key into [`supabase-config.js`](./supabase-config.js). Never put a `service_role` key in browser code.
6. Serve this folder over HTTP (for example, `python -m http.server 8000`) and open `http://localhost:8000/`. ES modules and Supabase auth do not work reliably from a `file://` URL.

If the lobby setup has already been run, run only `supabase-game-setup.sql` to install the game.

## Lobby behavior

- Codes are six digits. Code lookups are limited to 10 attempts per anonymous account per minute.
- A lobby holds at most 15 players and needs at least 7 online players to start.
- Creating a lobby with the exact display name `ADMINBUGTEST2608` starts a solo demo immediately: the owner is the only human player and is always a Double Agent, with seven Civilian demo soldiers.
- A player's anonymous session lets them reclaim their seat while the lobby is waiting. Inactive non-leaders are removed after two minutes.
- If the leader is offline for 60 seconds, leadership moves to the earliest active player; if nobody is active and the leader stays offline for two minutes, the lobby closes. When the leader explicitly leaves, leadership transfers to an active player first, then the earliest remaining player.
- Starting is an irreversible server-side state change. New joins are rejected; everyone in the lobby at the start is added to the game.
- Abandoned waiting lobbies (no player heartbeat for two minutes) are cleaned up when a new lobby is created; started/closed lobbies older than one day are also cleaned up at that time.

## Game rules

- Roles are assigned randomly when the Party Leader starts the game: 1 Double Agent for 7–8 players, 2 for 9–10, 3 for 11–14, and 4 for 15. Everyone else is a Civilian.
- Players privately acknowledge their role, then see the shared mission briefing and advance story. Each round has a 45-second night (minimum 15 seconds), a 60-second discussion, and a 45-second vote. All living players can end discussion early; night votes and day votes can be changed until their phase ends.
- Double Agents choose a living Civilian at night. If no agent votes, the server selects a random living Civilian. Vote ties are resolved by a server-selected random target at night; a day-vote tie gets a runoff restricted to the tied players, and a second tie is resolved randomly.
- Civilian victory: all Double Agents are eliminated. Double Agent victory: exactly one Civilian and at least one Double Agent remain. Victory is checked after each night kill and vote-out.
- Day ballots are hidden until the phase ends, then the full tally is shown. Day vote-outs reveal the eliminated player's role; a night victim can see all roles while spectating.
- In the solo demo, the seven demo soldiers cast server-generated votes during day ballots and never vote for the owner. The human owner is the only night voter; if they do not choose a target, the normal random-victim fallback applies.
- Server functions own phase deadlines, role assignment, vote counts, tie-breaks, and win checks. Game tables have no direct client access; each player's state is filtered by their role and alive status.
- Story passages live in `story.js`; if you change a passage's length, update its `character_count` in `game_story_timing` in `supabase-game-setup.sql` and re-run that setup script so the shared deadline still matches the typewriter.

## Rejoining a game

The game URL includes its six-digit lobby code. Refreshing or reopening that URL with the same browser session restores the player's current role-appropriate view and server-based countdown. Living disconnected players remain in the game and abstain if they miss a deadline; they are not removed. The page advances expired phases when a player loads or returns, and connected clients keep the server state moving without a cron job. Clearing browser storage loses the anonymous identity and cannot restore that player's seat.

Anonymous identities are browser-specific, shared between tabs in the same browser, and are not recoverable after browser storage is cleared. For production, configure Supabase Auth rate limits and add trusted server/Edge Function rate limits for lobby creation and code lookups; per-account limits alone cannot prevent abuse from many anonymous accounts.
