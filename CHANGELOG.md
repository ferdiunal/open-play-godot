# Changelog

## [0.2.0]

First version in this repository.

- Player sign-in as a guest, with email and password, or with a Google identity token; plugin commands and queries.
- Matchmaking, rooms with filters and quick join, the relay for matches without a game server, and headless game servers with ticket checks.
- Realtime client that notices a dead line by itself and reconnects.
- Up to 32 inputs may wait for an answer (`max_pending_inputs`, 4 by default), so a game can keep sending through a short network break.
- Render clock, smoothing, connection quality, a simulated bad line for tests, and diagnostics events.
- Example scenes for a client, a game server, a room host and a room guest.

Room labels and quick join need the `match` plugin 1.2.0 on the server.
