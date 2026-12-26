# Open Play for Godot

A pure-GDScript addon (no GDExtension, no native code) that lets a Godot 4 game talk to an Open Play
studio:

- **Player sign-in** as a guest, with email and password, or with a Google identity token the game
  already has. The session is refreshed for you.
- **Plugin calls**: typed commands and queries with idempotency, 64-bit integers that survive the trip,
  and errors you can switch on.
- **Competitive matches**: the player side (party, queue, accept, entry ticket, history, rating,
  reports) and the headless game-server side (register, heartbeat, assignment, ticket check, result).
- **Realtime**: a WebSocket client for the scenes of the `relay` plugin: join a scene, send inputs, receive
  the state other players publish, and reconnect by itself.
- **Serverless room matches**: no game server. A player creates a room and becomes its host; the others find
  it in a list and join. The match travels over a relay room (`OpenPlay.relay_room()`), the room's life cycle
  is `OpenPlay.rooms`, and the host reports the result.
- **Network tools** for those matches: a render clock that keeps the other players smooth on an uneven line, a
  ping and connection quality meter, and a simulated bad line to test with.

Tested with Godot 4.7.2. The matches of a dedicated game server are played over ENet (UDP); a Godot web
export cannot use ENet, so those competitive matches are for desktop builds. Sign-in and plugin calls use
Godot's `HTTPRequest` and work wherever that does; the realtime client (and with it room matches) uses
`WebSocketPeer`, which a web export has too.

## Install

1. Copy this folder to `res://addons/open_play` in your project.
2. Enable **Project > Project Settings > Plugins > Open Play**. This adds the `OpenPlay` autoload.
   (Without the editor plugin, add `res://addons/open_play/open_play.gd` as an autoload named `OpenPlay`
   yourself.)

The scripts reference each other by path and declare no global class names, so the addon works in a
project whose class cache is empty (for example a first headless export).

## Conventions

- **Every network method is a coroutine.** Call it with `await`.
- **Nothing throws.** A call returns an `OpResult`: check `ok`, then read `value` or `error`.
- **An `OpError` is safe to log.** It carries a kind, an HTTP status, a machine code, a reason and a
  request id. It never carries a token, a key, a password or the server's free-text message.

```gdscript
var result = await OpenPlay.session.sign_in_guest()
if not result.ok:
    push_warning(result.error.describe())   # kind=HTTP status=403 code=FORBIDDEN operation=sign_in_guest
    return
print(result.value["player_id"])
```

| `OpError.kind` | Meaning |
|---|---|
| `NETWORK`, `TIMEOUT`, `CANCELLED` | No answer arrived. |
| `HTTP` | The server answered with an error status. Read `status`, `code`, `reason`. |
| `AUTH` | The session is missing or expired (HTTP 401), or the account is banned. |
| `CONTRACT` | The answer did not have the expected shape, or the input could not be sent (nothing was sent). |
| `CONFIGURATION` | The SDK was set up wrongly (nothing was sent). |
| `UNKNOWN_OUTCOME` | A command may or may not have been applied. See "Idempotency" below. |
| `TICKET` | A match ticket failed local verification. `reason` says why. |
| `STATE` | The call is not allowed in the current local state (for example no match assigned yet). |
| `BACKPRESSURE` | The realtime client refused or lost a message to stay inside a send budget (the input window is full, or the server said `PayloadTooLarge` / `CapacityExceeded`). The connection is fine; send less. |
| `REALTIME` | The realtime connection or protocol failed (the socket closed, a join was refused). Read `reason`. |

`error.code` is an `OpError.Code` (`UNPROCESSABLE`, `RATE_LIMITED`, `CONFLICT`, `ACCOUNT_BANNED`, ...).
For a rejected command, `error.reason` is a plugin-specific machine code; `error.is_rejection("name")`
checks both at once.

## Player: sign in

```gdscript
func _ready() -> void:
    var configured = OpenPlay.configure({
        "base_url": "https://my-studio.open-play.tech/api",
        "environment_id": "0192a3b4-0000-7000-8000-000000000001",
    })
    assert(configured.ok)

    var restored = await OpenPlay.session.restore()          # uses the stored session, if any
    if restored.ok and restored.value != null:
        return
    var guest = await OpenPlay.session.sign_in_guest()       # same guest on every launch
```

- `base_url` must be `https`. Plain `http` is accepted only for `127.0.0.1`, `localhost` and `[::1]`, so
  a token never crosses a network in clear text.
- `sign_in_guest()` creates a random 32-byte secret on the first launch, stores it, and sends it. Later
  launches send the same secret and return to the same player. The secret is written to disk **before**
  the request, so a lost answer is recovered by calling it again. A banned guest gets status `BANNED`
  and the secret is kept.
- `rename_self(name)` changes the player's own display name, a guest's too (every guest starts as
  "Guest"). The server trims it and takes 2 to 24 characters; `session.display_name` is then the name
  as the server stored it. At most 10 changes an hour (`error.is_rate_limited()`).
- `sign_up_email(email, password, display_name)` and `sign_in_email(email, password)`. The password is
  only ever written to the request body.
- `sign_in_google_native(id_token, nonce)`. The SDK does not run Google sign-in. Your game gets an
  OpenID Connect ID token from the platform's Google sign-in and passes it with the raw nonce it used.
- `logout()` revokes the session on the server and forgets it locally. If the answer is lost the tokens
  stay and the error kind is `UNKNOWN_OUTCOME`; repeat the call.
- `OpenPlay.session.status` is one of `SIGNED_OUT`, `AUTHENTICATING`, `AUTHENTICATED`,
  `REAUTH_REQUIRED`, `BANNED`; listen to `state_changed(status)`.

### Sessions and refresh

Calls carry the session token as `Authorization: Bearer`. Godot's `HTTPRequest` keeps no cookies, so
there is no cookie session and no CSRF token to manage.

When the server answers a call with `401`, the SDK refreshes the token pair **once** and resends the
call once, with the same body and the same `Idempotency-Key`. Any number of calls that fail at the same
moment share that one refresh. This matters because a refresh token works only once: presenting a used
one makes the server revoke the whole session. For the same reason:

- the new pair is stored before anything is resent;
- a refresh that fails (the server refused it, or its answer was lost) clears the stored pair, so the
  possibly spent token is never sent again. The status becomes `REAUTH_REQUIRED`; sign in again (a guest
  silently returns to the same account).

The short-lived access JWT in sign-in answers is for a game's own backend. The SDK never reads, stores
or exposes it.

### Where the session is stored

By default under `user://open_play/` in a file named after the API root, the environment and a
*profile*. Two game instances on one machine would share (and fight over) one session; give each its
own profile, either in code (`"profile": "player2"`) or on the command line
(`godot ... -- --op-profile=player2`).

The file holds the tokens and the guest secret as plain text, protected only by your user's file
permissions. For stronger protection subclass `op_store.gd` (override `_load()` and `_persist()`) and
pass your store as `"store"` to `configure()`. For a throwaway session use `"persist_session": false`.

## Calling plugins

```gdscript
# A query: reads state, safe to repeat.
var state = await OpenPlay.plugins.query("match", "match.player.state.get")

# A command: changes state, carries an Idempotency-Key.
var joined = await OpenPlay.plugins.command("match", "match.queue.join", {"mode": "ranked_5v5"})
```

A message id such as `match.queue.join` is sent to
`/v1/plugins/match/commands/match.queue.join.input`; the answer message is `match.queue.join.output`.
Options: `schema_version`, `expected_version` (sent as `If-Match`; a mismatch is `CONFLICT`),
`idempotency_key`, `i64_keys`, `max_retries`.

### Idempotency

A command carries an `Idempotency-Key`. Repeating a command with the same key never applies it twice, so
the SDK retries network failures, timeouts, 5xx answers and "still in flight" answers with the **same
key and body**. If the outcome is still unknown after the retries, the error kind is `UNKNOWN_OUTCOME`
and `error.idempotency_key` holds the key. Do not send the command again with a new key. Use a prepared
command instead:

```gdscript
const OpError = preload("res://addons/open_play/op_error.gd")
const OpPlugins = preload("res://addons/open_play/op_plugins.gd")

var command = OpenPlay.plugins.prepare_command("match", "match.queue.join", {"mode": "ranked_5v5"})
var result = await command.send()
if not result.ok and result.error.kind == OpError.Kind.UNKNOWN_OUTCOME:
    var found = await command.lookup()    # asks the server what happened, without resending
    if found.ok and found.value["outcome"] == OpPlugins.Lookup.NOT_FOUND:
        result = await command.send()     # never applied: same key, same body
    elif found.ok and found.value["outcome"] == OpPlugins.Lookup.COMMITTED:
        print("it had gone through: ", found.value["value"])
```

### Numbers

Godot's `JSON` turns every number into a float, which silently corrupts 64-bit integers above 2^53. The
SDK reads JSON with its own parser (`op_json.gd`): integer literals stay `int`, and an integer outside
the signed 64-bit range is an error.

Plugin messages carry 64-bit integers as **decimal text** (`"1793700930000"`, never
`1793700930000`) and 32-bit integers as plain numbers. So:

- write a 64-bit field with `OpJson.i64_text(value)`;
- list the 64-bit keys of an answer in the `i64_keys` option, and they arrive as `int`;
- floating point numbers are never sent (the writer refuses them).

## Matches: the player side

The studio must have bound the `match` plugin to your game. Then:

```gdscript
var client = OpenPlay.match_client

client.match_found.connect(func(snapshot): client.accept(snapshot.session_id))
client.match_ready.connect(_on_match_ready)

await client.queue_join("ranked_5v5", ["eu"])    # starts polling

func _on_match_ready(snapshot) -> void:
    var grant = await client.ticket_get(snapshot.session_id)
    if grant.ok:
        connect_over_enet(grant.value["enet_endpoint"], grant.value["ticket"])
```

- Parties: `party_create(mode)`, `party_join(code)`, `party_leave()`, `party_kick(player_id)`. A friend
  joins with the 6-character code; the leader queues the whole party.
- `queue_join(mode, regions)` / `queue_leave()`.
- **Finding a match works by polling.** From the moment the player is in a party or the queue, the client
  asks `match.player.state.get` every 2 seconds (`poll_interval_ms`) and emits signals when the answer
  changes: `state_changed(previous, current)`, `match_found(snapshot)` (accept within the deadline),
  `match_ready(snapshot)` (the game server is ready), `queue_stopped(snapshot)`, `poll_failed(error)`.
  Polling stops by itself when the player is idle or the match is ready. The `OpenPlay` autoload drives
  the loop from `_process`; if you build the client yourself, call `tick(Time.get_ticks_msec())` every
  frame.
- `accept(session_id)` / `decline(session_id)`; `session_current()`.
- `ticket_get(session_id)` returns `{ticket, endpoint, enet_endpoint, expires_at_ms}`. Every call yields
  a fresh single-use ticket that is valid for about a minute. Connect to `enet_endpoint` and send the
  ticket as the **first thing**.
- `history_list(before)`, `rating_get(mode)`, `ladder_list(mode)`.
- `report_player(session_id, target_player_id, category, note)` reports a player of a match the player
  took part in (`category` is an `OpMatchEnums.ReportCategory`: `CHEATING`, `GRIEFING`, `ABUSIVE_CHAT`,
  `AFK`, `OTHER`; `note` is optional free text of at most 280 characters, trimmed, no control characters).
  The match must be finished (or started and then cancelled) and ended at most 24 hours ago. The answer
  is `{version, reportId}`. A report that cannot be taken is refused with the reason
  `report_window_closed`, `report_duplicate` (one report per reporter, player and match),
  `report_limit_reached` (a daily limit per player; the game's operators set it), `invalid_target` or
  `session_not_found`. The note is stored apart from the report and is deleted when the reporter's account
  is deleted; the report itself stays. A player under a competitive ban is refused with
  `competitive_banned` when joining the queue or asking for a ticket (the snapshot's `ban_until_ms`
  says until when).

The `snapshot` has `state`, `session_id`, `session_state`, `mode`, `map`, `accept_deadline_ms`,
`penalty_until_ms`, `ban_until_ms`, `party_code`, `queue_wait_ms` and the whole answer in `raw`.
Enumerations (`OpMatchEnums.PlayerState`, `SessionState`, ...) travel as lower-case snake_case text;
`op_match_enums.gd` converts both ways.

## Matches: the game server

A headless Godot game server authenticates with a **scoped server key**: a key that may call only the
`match` plugin and nothing else (no wallets, no items, no bans). Create it in the studio panel as a key
limited to the `match` plugin and give it to the server process through its environment. Never put an
unscoped server key in an internet-facing process.

| Environment variable | Meaning |
|---|---|
| `CRX_API_URL` | API root (required) |
| `CRX_ENVIRONMENT_ID` | environment id (required) |
| `CRX_SERVER_KEY` | the scoped server key (required; never logged) |
| `CRX_REGION` | region key: lower-case letters, digits and `_`, starting with a letter, at most 32 characters (required) |
| `CRX_BUILD` | build identifier of 1 to 40 characters from `0-9 A-Z a-z . _ -`; players are matched to a compatible build (required) |
| `CRX_ENDPOINT_ENET` | `host:port` players connect to over ENet (required) |
| `CRX_ENDPOINT_WSS` | secure WebSocket endpoint, `wss://` and at most 200 characters (optional) |
| `CRX_CAPACITY` | players per match, 1 to 128 (optional, default 10) |
| `CRX_SERVER_ID` | server id (optional; otherwise a UUID is generated once and kept in `user://open_play/server_id`) |

```gdscript
var configured = OpenPlay.configure_server_from_environment()
if not configured.ok:
    push_error(configured.error.reason)        # names the missing variables, never their values
    get_tree().quit(1)
var server = OpenPlay.server
server.assignment_received.connect(_on_assignment)

await server.register()                        # then a heartbeat every 5 seconds

func _on_assignment(assignment: Dictionary) -> void:
    # assignment: session_id, mode, map, roster, deadlines, match_secret (32 bytes; keep it private), raw
    # deadlines.ready_deadline_ms: call ready() before this Unix time or the match is cancelled
    load_map(assignment["map"])
    await server.ready()

# The game's networking calls this with the ticket from a new connection's first packet.
func on_client_ticket(ticket: String) -> bool:
    var player = await server.consume_ticket(ticket)   # checks locally, then redeems at Open Play
    return player.ok                                   # player.value: player_id, team, slot, display_name

# When everybody is in:        await server.start_match()
# When the match is over:      await server.submit_results(OpMatchEnums.MatchOutcome.TEAM0_WIN, duration_ms, teams, players)
```

- **Heartbeat.** Every 5 seconds the server sends its `state` (`idle`, `busy` or `draining`; `reserved`
  is Open Play's own state and a server never reports it), the number of connected `players`,
  `tick_overruns` (simulation steps that missed their budget; call `server.note_tick_overrun()`) and the
  id of the match it holds. The answer carries the match assignment while the match has not started
  (`assignment_received` fires once per match; the match secret is sent only then, never again once the
  match is live). If Open Play no longer has the held match assigned to this server (an operator cancelled
  it, a deadline passed, the server went silent), the answer carries `revokedSessionId` and
  `assignment_revoked` fires: stop the match and go back to idle. A server that is shutting down calls
  `set_draining()` and `deregister()`.
- **Deadlines.** After the assignment, `ready()` must be called by `deadlines.ready_deadline_ms`
  (otherwise `server_not_ready`). After `ready()`, players have `deadlines.connect_window_ms` to connect
  and the match to start (otherwise `no_show`). A live match must keep sending heartbeats (a silent
  server loses the match after `max(30 seconds, stale_after_ms)`, the studio's configured
  freshness window) and may last at most `deadlines.max_duration_ms`. Keep the studio's
  `stale_after_ms` at 15 seconds or more: this SDK heartbeats every 5 seconds and the players' clients
  poll every 2 seconds, so a shorter window would make a healthy server look silent.
- **Tickets are checked locally first** (no network), then redeemed once at Open Play. A refused ticket
  returns an error of kind `TICKET` whose `reason` is one of `malformed`, `bad_mac`, `bad_version`,
  `wrong_environment`, `wrong_server`, `wrong_session`, `expired`, `replayed`. Drop the connection.
- `cancel_match(reason)` (`OpMatchEnums.SERVER_CANCEL_REASONS`: `SERVER_NOT_READY`, `NO_SHOW`,
  `SERVER_CANCELLED`, `MAX_DURATION`), `player_left(player_id, reason)` (an `OpMatchEnums.LeaveReason`),
  `submit_results(outcome, duration_ms, teams, players)` (`outcome` is an `OpMatchEnums.MatchOutcome`;
  `teams` has one `OpMatchMessages.team_score(team, score)` per team and `players` one
  `OpMatchMessages.player_report(player_id, team, kills, deaths, assists, score)` for every player of
  the match; a result is accepted once per match, repeating the same result is safe and a different one
  is refused with `result_mismatch`; the match must have been started; Open Play then frees the server
  and settles every player: rating, history, rewards).
- `report_signal(player_id, signal_kind, score_bp, evidence, session_id = "")` tells Open Play what the
  server saw about a player of a match: `signal_kind` is an `OpMatchEnums.CheatSignal` (`SPEED`, `TELEPORT`,
  `FIRE_RATE`, `IMPOSSIBLE_HIT`, `AIM_SNAP`, `INPUT_TAMPER`, `OTHER`), `score_bp` how sure the server is in
  basis points (0 to 10000) and `evidence` a dictionary of at most 2048 bytes of JSON (it is sent as JSON
  text). Open Play keeps one report per match, player and kind: a repeated signal is merged into it only
  when it is stronger or ten seconds passed since the last write, otherwise nothing is written
  (`outcome` is `created`, `merged` or `deduplicated`, with the `count` written so far). It may be called
  while the match runs and for 24 hours after it ended. Without `session_id` it names the match the
  server currently holds; `submit_results` ends that assignment, so for a signal found after the result
  was sent pass the finished match's id as `session_id` explicitly (keep it from the assignment).
  The operators decide; the signal never bans anyone.
- **Banned players.** When an operator bans a player of a match that is running, Open Play takes only
  that player out of it (the match goes on, nobody else is penalized) and lists the player in the next
  heartbeat answer as `removedPlayerIds`: `players_removed(player_ids)` fires, disconnect those players.
  They get no new ticket while the ban lasts. A ban on a player of a match that has not started yet
  cancels that match (`OpMatchEnums.CancelReason.PLAYER_BANNED`; the others go back to the queue).
- The result is trusted as given: Open Play never sees the match itself. Keep the server key and the
  server process safe.

## Realtime

`OpenPlay.realtime` talks to the scenes of the `relay` plugin over one WebSocket: rooms where players
publish state and inputs and receive what the others publish. The player must be signed in first.

```gdscript
func _ready() -> void:
    OpenPlay.realtime.state_changed.connect(_on_realtime_state)
    OpenPlay.realtime.snapshot.connect(_on_snapshot)
    OpenPlay.realtime.subscription_lost.connect(func(handle, reason): push_warning("scene lost: " + reason))

func enter_room(scene_id: String) -> void:
    var connected = await OpenPlay.realtime.connect_realtime()
    if not connected.ok:
        push_warning(connected.error.describe())
        return
    var joined = await OpenPlay.realtime.join_scene("relay", "relay.channel", scene_id)
    if not joined.ok:
        push_warning(joined.error.describe())
        return
    _scene = joined.value          # a handle: it stays valid across reconnects
    await OpenPlay.realtime.send_input(_scene, "relay.channel.publish", 1, {"body": "hello"})

func _on_snapshot(handle: String, resource_id: String, message_type: String, payload: Dictionary) -> void:
    print(resource_id, " published ", payload)    # resource_id identifies the sender

func _on_realtime_state(state: int) -> void:
    if state == OpenPlay.realtime.State.READY:
        print("connected")
```

- **Connect.** `connect_realtime()` asks for a one-use ticket (`POST /v1/realtime/tickets`; an expired
  session is refreshed once), opens `wss://<api root>/v1/realtime/ws` and sends the ticket as the first
  frame. It succeeds when the server's `Ready` names the signed-in player. A ticket belongs to an `Origin`
  and the studio must list that origin among the allowed origins of the environment. The SDK sends
  `scheme://host` of the API root by default; set `"origin"` in `configure()` to send another one. A web
  export sends none of its own: the browser sets it, so add the game's web address to the allowed origins.
- **Join.** `join_scene(plugin_id, module_id, scene_id)` returns a handle. The scene is writable as soon as
  the join is answered: the relay sends no state into an empty scene, so there is nothing to wait for.
  While the connection is not ready a join fails with `connection_not_ready` (`error.retryable` is true):
  try again when `state_changed` reports `READY`.
- **Send.** `send_input(handle, message_type, schema_version, payload)` is a coroutine that returns the
  server's answer. For traffic that must not wait (state at 30 times a second), `submit_input(...)` sends at
  once and returns a `Pending` whose `completed` signal reports the answer. Each handle may have
  `realtime.max_pending_inputs` (default 8) inputs waiting for an answer; one more is refused with a
  `BACKPRESSURE` error and uses no sequence number. The payload is a dictionary of at most 4 KiB; it can
  hold no floats.
- **Receive.** The `snapshot(handle, resource_id, message_type, payload)` signal delivers the newest state
  of each sender. Older or repeated revisions are dropped for you.
- **Reconnecting.** When the link breaks the state becomes `RECONNECTING`; the client asks for a new ticket
  after 1 s, 2 s, 4 s, ... up to 30 s (plus random jitter) and gives up after 8 attempts (`CLOSED`,
  `close_reason` `RECONNECT_EXHAUSTED`). Every scene is joined again on the new socket and the handle still
  works; the input sequence starts again at 1. An input that was in flight when the link broke is
  `UNKNOWN_OUTCOME` and is not sent again: carry on from the latest `snapshot`.
- **When it does not reconnect.** The state is `CLOSED` and `close_reason` tells why: `REAUTH_REQUIRED`
  (the server refused the session; sign in again, then call `connect_realtime()`), `IDLE_TIMEOUT` (the
  server closed an idle link; your scenes are kept, call `connect_realtime()` when the player is back),
  `PROTOCOL`, `LOCAL` (you called `disconnect_realtime()`, or the player signed out) and
  `RECONNECT_EXHAUSTED`.
- **Settings.** `configure()` takes `"origin"`, and `"realtime": {"max_pending_inputs": 1..32,
  "reconnect_base_ms": 100..10000}`. Values outside the range are refused, not clamped.

## Relay rooms

`OpenPlay.relay_room()` returns an `OpRelay` helper for the two scenes of a serverless match: the **host
scene** (only the host publishes state) and the **guest scene** (the guests publish inputs). It joins both
scenes together (and gives one back if the other fails) and does what the relay itself does not: it drops the
player's own echo, accepts state only from the host and input only from seated players, reports a peer that
published nothing for 6 seconds, and measures bodies against the 1 to 3072 byte limit.

```gdscript
var room = OpenPlay.relay_room()
room.host_state.connect(func(body): apply_state(body))
room.guest_input.connect(func(player_id, body): apply_input(player_id, body))
room.peer_silent.connect(func(player_id): print("went silent: ", player_id))
var joined = await room.join_room(host_scene_id, guest_scene_id, host_player_id, seated_ids)
if joined.ok:
    room.publish_input("{\"mx\":1}")      # a guest; the host calls publish_state(...) instead
```

- `publish_state(body)` (host) and `publish_input(body)` (guest) return `true` when the body was sent and
  `false` when it was **dropped** (empty, over 3072 bytes, over the wire limit once escaped, the send window
  full, the link down). Nothing throws; `last_error` says why. Dropping is right for state sent 30 times a
  second: the next one is newer.
- The relay has no leave event, so **everybody must publish at least once a second**, even when idle; a peer
  that does not is reported through `peer_silent`.
- `join_room` answers a node that cannot hold another scene with the reason `room_unavailable`.
- `leave()` gives both scenes back (a helper that is dropped without it does so too).

## Room matches

`OpenPlay.rooms` (`OpRooms`) is the life cycle of a room, on the `match` plugin: `list(before, filters)`,
`create(options)`, `quick_join(options)`, `quick_join_or_create(options)`, `join(room_id, password, options)`,
`leave(room_id)`, `get_room(room_id)`, `kick(room_id, player_id)`, `finish(room_id, result)` and `close(room_id)`.
The host also runs a heartbeat:

```gdscript
var created = await OpenPlay.rooms.create({"name": "Friends", "map": "dust", "mode": "five_v_five", "bots": 2})
var me: String = OpenPlay.session.player_id
var room = OpenPlay.relay_room()
await room.join_room(created.value["hostSceneId"], created.value["guestSceneId"], me, PackedStringArray([me]))
OpenPlay.rooms.start_heartbeat(created.value["roomId"], func(): return OpMatchEnums.RoomPhase.LIVE, room.active_seats, room)
# ... play, then:
await OpenPlay.rooms.finish(created.value["roomId"], {"outcome": OpMatchEnums.MatchOutcome.TEAM0_WIN,
        "duration_ms": 612000, "teams": teams, "players": players})
```

- **Versions and parties.** Give your game's version label as `build` to `list`, `create`, `join` and `quick_join`
  and players of two versions never meet. The party leader passes `withParty: true` and the whole party gets seats
  in one step, or nobody does; the members see the room as `snapshot.room_id` in the player state.
- **Heartbeat.** `start_heartbeat(room_id, phase_provider, seats_provider, relay)` calls
  `match.room.heartbeat` right away and then every 5 seconds; a host silent for 30 seconds loses the room.
  The answer lists who holds a seat: it goes to `relay.set_seats()` and `seats_changed` fires. A beat can only
  drop seats, never add one, and it reports the seat revision the host has seen (`seenSeatRev`, kept by the SDK)
  so a guest who joined after the host's last answer is never dropped. With a relay room, `seats_provider` may
  be left empty (the beat sends `relay.active_seats()`; when the relay room was lost it sends the seats of the
  last answer instead, and the host should `close` the room on the relay's `room_lost`). `heartbeat_now()` sends
  an extra beat, coalesced to stay inside Open Play's 30 beats a minute (at most one every 3 seconds, none while
  a beat is on its way, none after a 429 until the next regular beat); the heartbeat stops when `finish`,
  `close` or the host's `leave` succeeds.
- **Seat watch (guest).** `start_seat_watch(room_id)` looks at the room every 10 seconds and emits `seat_lost`
  when the host dropped the player from the seats (join again, `rooms.join` is safe for a seat that is still
  held) and `room_lost` when the room is gone; `stop_seat_watch()` stops it.
- **After a restart.** While the player holds a seat `match_client.poll_once()` reports
  `OpMatchEnums.PlayerState.IN_ROOM` with `snapshot.room_id`: leave that room with `OpenPlay.rooms.leave(room_id)`
  or join it again.
- **Result.** `result` holds `outcome` (`OpMatchEnums.MatchOutcome`), `duration_ms`, `teams` (exactly two
  `OpMatchMessages.team_score()`) and `players` (one `OpMatchMessages.player_report()` for each player holding a
  seat now). A result that cannot be right is refused locally (`invalid_result`); the host's result is trusted as
  given. Players who left or were kicked are not in it.
- `create(options)` takes `name` (1 to 32 characters), `map`, `mode` (keys of the studio's room settings),
  `bots` (0 to 9), `botDifficulty` (`OpMatchEnums.BotDifficulty`) and `password` (4 to 32 characters). It fails
  with the reason `relay_unavailable` when the `relay` plugin is off in the environment.
- Open Play's refusals are read from `error.reason` (`room_full`, `wrong_password`, `in_room`, `not_host`,
  `result_roster_mismatch`, `competitive_banned`, ...). Room commands carry idempotency keys like every plugin command.

The developer guide has the recommended state and input format for a host-led action game (state with
sequence-numbered one-shot events, the last three inputs repeated, about 30 messages a second).

## Entry tickets

A ticket is `opmt1.<payload>.<mac>`:

- `payload` is the base64url (RFC 4648 section 5, **no padding**) of a canonical JSON object.
- `mac` is the base64url of `HMAC-SHA256(match_secret, "opmt1." + payload)`, where `payload` is the
  base64url text exactly as it appears in the ticket.
- `match_secret` is a 32-byte key for one match. Open Play sends it in the assignment as 64 lower-case hex
  characters (the SDK also accepts 43 base64url characters). It is derived as
  `HMAC-SHA256(master_key, "match-secret/v1/" + environment_id + "/" + session_id)`, never stored, and
  never sent to players.

**Canonical JSON of the payload:** UTF-8, no spaces, the keys in exactly this order, every value a
string:

| Key | Value |
|---|---|
| `v` | version, `"1"` |
| `e` | environment id (UUID) |
| `m` | match session id (UUID) |
| `p` | player id (UUID) |
| `s` | game server id (UUID) |
| `t` | team |
| `n` | nonce: 16 random bytes as base64url |
| `x` | expiry as Unix milliseconds, canonical decimal text |

For example `{"v":"1","e":"...","m":"...","p":"...","s":"...","t":"0","n":"...","x":"1793700990000"}`.
Strings hold only UUID, base64url and digit characters, so no JSON escaping is needed; a writer that
did need it must use the minimal escapes (`\"`, `\\`, `\uXXXX` for control characters) and never escape
non-ASCII.

The server verifies with `Crypto.hmac_digest(HashingContext.HASH_SHA256, ...)` and
`Crypto.constant_time_compare(...)`. The checks run in this order and the first failure wins:

1. shape: three parts, prefix `opmt1`, strict base64url (no padding, no `+` or `/`), a 32-byte mac;
2. the mac;
3. the payload form: a JSON object with exactly the eight keys, all strings; `x` canonical decimal,
   `n` 16 bytes, ids UUIDs;
4. version (`v` is `"1"`; checked as soon as the payload parses, before the rest of its shape);
5. environment (`e`), server (`s`) and match (`m`) are the expected ones;
6. expiry: a ticket is valid while `now < x` (at `x` it has expired);
7. replay (the stateful `OpTicketVerifier` only): a nonce already accepted for the match is refused.

A nonce is remembered as soon as its ticket verifies, even if the redemption at Open Play fails. A player
whose redemption failed asks for a new ticket.

`tests/data/ticket_vectors.json` in the source repository pins the format with valid and invalid tickets (bad mac at the first,
middle and last byte, wrong server, wrong match, wrong environment, expired, bad version and many
malformed shapes). It is produced by `tests/tools/gen_ticket_vectors.py` (standard library only, no
randomness) and verified by the Godot tests; an issuer implementation must reproduce the same bytes.

## Network tools

Three small tools for a match that looks right on every line. The methods come from the Mirror networking library
(MIT, see `THIRD-PARTY-NOTICES.md`).

**`op_net_clock.gd`** tells which moment of the sender's time to draw a remote player at: a little behind the
newest state (two send intervals on an even line, more on an uneven one), moving on evenly. When the delay changes
it slides to its new place, 2 % faster or 4 % slower; it never goes back.

```gdscript
const OpNetClock := preload("res://addons/open_play/op_net_clock.gd")
var clock := OpNetClock.new(1000.0 / 30.0)   # the host publishes 30 states a second

clock.observe(state["ms"], local_ms)         # for every state that arrives
clock.advance(delta * 1000.0)                # once a frame, after the frame's observe() calls
draw_players_at(clock.render_ms())           # blend the states on both sides of this moment
```

**`realtime.link_meter`** (`op_link_meter.gd`) measures the line to Open Play: `rtt_ms()`, `jitter_ms()`,
`quality()` (`EXCELLENT` to `POOR`) and `per_second()` for the traffic. It sends nothing of its own. Make another
one for the time between two players and feed it with `sample()`.

**`simulate_link`** puts the realtime connection on a bad line, to find network bugs on one machine:
`configure({..., "simulate_link": {"latency_ms": 60, "jitter_ms": 20, "loss_percent": 1}})`. Nothing gets out of
order or disappears (the connection is TCP); a lost message and those behind it come late. An exported release
build refuses it.

## Diagnostics

`OpenPlay.set_diagnostics(callable)` reports what the SDK does, one `Dictionary` per event: finished calls
(`request`), retries (`retry`), calls the server is about to remove (`deprecated`), realtime states, frames and
closes. An event holds no token, body, password or id, so it can go into a log or a bug report. The fields are
listed at the top of `op_diagnostics.gd`. Outside a browser every call names the SDK in `User-Agent`
(`OpenPlay-Godot/<version>`).

## Customizing

- **Transport.** All HTTP goes through `op_transport.gd`. The default (`op_http_transport.gd`) wraps
  `HTTPRequest`: no redirects, a response size cap, no cookies. Subclass `op_transport.gd` and override
  `send(request)` to use your own stack, and pass it as `"transport"` to `configure()`.
- **Socket.** All realtime traffic goes through `op_realtime_socket.gd`. The default (`op_ws_socket.gd`)
  wraps `WebSocketPeer`; pass a callable that returns your own subclass as `"socket_factory"`.
- **Clock.** `op_clock.gd` is the only source of time (ticket expiry, polling, retry delays, realtime timers).
- **Token store.** See "Where the session is stored".

## Example project

`example/client.tscn` signs in as a guest, queues, accepts the match, asks for a ticket and prints the
server address; `example/server.tscn` is the matching headless server. `example/room_host.tscn` creates a room,
publishes state over the relay and finishes the match; `example/room_guest.tscn` picks a room from the list,
joins it and sends input (run it with `--op-profile=guest`). The repository this
addon comes from is a Godot project; open it in the editor or run the scenes from the command line, with
the settings described in the comments at the top of the scripts.

## Tests

The tests are in the source repository of Open Play (`sdks/godot/tests`). They are plain GDScript and run headless,
with no test framework:

```sh
godot --headless --path sdks/godot --script res://tests/run_all.gd
godot --headless --path sdks/godot --script res://tests/run_all.gd -- --filter=ticket --verbose
```

They cover the JSON reader, base64url, the sign-in flows, single-flight refresh, the plugin call
headers and retries, the poll loop, both match halves, every ticket vector, the realtime client, the relay
room, the room calls and the network tools (with a fake socket and a manual clock), and the real `HTTPRequest` transport and
`WebSocketPeer` socket against small servers on the loopback interface. The exit code is 1 when a test fails.
They also read the vectors every Open Play SDK shares (`sdks/contract/*.json`). A script error that ends a test
early fails it; the runner needs Godot 4.5 or newer for that. No test talks to a live or shared server.
