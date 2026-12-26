extends RefCounted
## The player's side of competitive matches: party, queue, accept, ticket, history, rating and reports.
##
## Every network method is a coroutine (use `await`) and returns an `OpResult`.
##
## Finding a match works by polling: once the player is in a party or the queue,
## the client asks `match.player.state.get` every [member poll_interval_ms]
## (2 seconds) and emits signals when the answer changes. Call [method tick]
## every frame (the `OpenPlay` autoload does it for you).
##
## [codeblock]
## var client := OpenPlay.match_client
## client.match_found.connect(func(snapshot): client.accept(snapshot.session_id))
## client.match_ready.connect(_on_match_ready)
## await client.queue_join("ranked_5v5", ["eu"])
## [/codeblock]

const _Plugins = preload("op_plugins.gd")
const _Messages = preload("op_match_messages.gd")
const _Enums = preload("op_match_enums.gd")
const _Result = preload("op_result.gd")
const _Error = preload("op_error.gd")
const _Json = preload("op_json.gd")
const _Ids = preload("op_ids.gd")
const _Clock = preload("op_clock.gd")

## The longest mode key Open Play accepts (`^[a-z][a-z0-9_]{0,31}$`); a longer one is refused before the network.
const MODE_KEY_MAX := 32

## Emitted when the player's state or session changed since the last answer.
## [param previous] is the earlier snapshot (`null` on the first answer).
signal state_changed(previous: RefCounted, current: RefCounted)
## Emitted when a match was found and waits for the player to accept.
signal match_found(snapshot: RefCounted)
## Emitted when the game server of the match is ready: ask for a ticket and connect.
signal match_ready(snapshot: RefCounted)
## Emitted when the player left the queue without a match (for example after declining or a timeout).
signal queue_stopped(snapshot: RefCounted)
## Emitted when a poll failed (the polling continues).
signal poll_failed(error: RefCounted)

## Time between two polls, in milliseconds.
var poll_interval_ms := 2000
## True while the client polls.
var polling := false
## The latest snapshot, or `null` before the first answer.
var last_snapshot: Snapshot = null

var _plugins: _Plugins = null
var _clock: _Clock = null
var _in_flight := false
var _next_poll_ms := 0


## What `match.player.state.get` says about the player.
class Snapshot:
	## The player's state (`OpMatchEnums.PlayerState`).
	var state := 0
	## Id of the current match session, or empty.
	var session_id := ""
	## State of that session (`OpMatchEnums.SessionState`).
	var session_state := 0
	## Mode of the queue entry or the session, or empty.
	var mode := ""
	## Map of the session, or empty.
	var map := ""
	## Unix milliseconds by which the match must be accepted, or 0.
	var accept_deadline_ms := 0
	## Unix milliseconds until which the player is barred from the queue, or 0.
	var penalty_until_ms := 0
	## Unix milliseconds until which the player is banned from competitive play, or 0.
	var ban_until_ms := 0
	## Id of the room the player holds a seat in (lower-case UUID text), or empty. Only set while `state` is
	## `OpMatchEnums.PlayerState.IN_ROOM`: a game that was restarted while the player sat in a room reads the
	## id here and calls `OpenPlay.rooms.leave(room_id)` (or joins the room again).
	var room_id := ""
	## Join code of the player's party, or empty.
	var party_code := ""
	## How long the player has waited in the queue, in milliseconds.
	var queue_wait_ms := 0
	## The whole answer, with 64-bit integers converted to `int`.
	var raw := {}


## [param plugins] is the plugin client of a signed-in player. [param clock] provides the time.
func _init(plugins: _Plugins, clock: _Clock = null) -> void:
	_plugins = plugins
	_clock = clock if clock != null else _Clock.new()


# --- Party ------------------------------------------------------------------


## Creates a party with the player as leader and starts polling. Coroutine.
##
## [param mode] optionally fixes the mode the party will queue for. Returns the
## server's answer (the party, including its join code).
func party_create(mode: String = "") -> RefCounted:
	if mode.length() > MODE_KEY_MAX:
		return _local_error("party_create", "invalid_mode")
	var result: RefCounted = await _call(_Messages.Msg.PARTY_CREATE, _Messages.party_create(mode))
	if result.ok:
		start_polling()
	return result


## Joins a party by its 6-character code and starts polling. Coroutine.
func party_join(code: String) -> RefCounted:
	if not _Ids.is_token_text(code, 16):
		return _local_error("party_join", "invalid_code")
	var result: RefCounted = await _call(_Messages.Msg.PARTY_JOIN, _Messages.party_join(code))
	if result.ok:
		start_polling()
	return result


## Leaves the party. Leaving while queued also leaves the queue. Coroutine.
func party_leave() -> RefCounted:
	return await _call(_Messages.Msg.PARTY_LEAVE, _Messages.party_leave())


## Removes a player from the party (leader only). Coroutine.
func party_kick(player_id: String) -> RefCounted:
	if not _Ids.is_uuid(player_id):
		return _local_error("party_kick", "invalid_player_id")
	return await _call(_Messages.Msg.PARTY_KICK, _Messages.party_kick(player_id))


# --- Queue ------------------------------------------------------------------


## Joins the matchmaking queue (alone, or as party leader with the whole party) and starts polling. Coroutine.
##
## [param mode] is a mode key from the plugin's configuration (for example
## `ranked_5v5`); [param regions] optionally lists the regions to search.
func queue_join(mode: String, regions: Array = []) -> RefCounted:
	if mode.is_empty() or mode.length() > MODE_KEY_MAX:
		return _local_error("queue_join", "invalid_mode")
	var result: RefCounted = await _call(_Messages.Msg.QUEUE_JOIN, _Messages.queue_join(mode, regions))
	if result.ok:
		start_polling(true)
	return result


## Leaves the matchmaking queue. Coroutine.
func queue_leave() -> RefCounted:
	return await _call(_Messages.Msg.QUEUE_LEAVE, _Messages.queue_leave())


# --- Match ------------------------------------------------------------------


## Accepts the found match. Coroutine.
func accept(session_id: String) -> RefCounted:
	if not _Ids.is_uuid(session_id):
		return _local_error("accept", "invalid_session_id")
	return await _call(_Messages.Msg.SESSION_ACCEPT, _Messages.session_accept(session_id))


## Declines the found match (this carries a short queue penalty). Coroutine.
func decline(session_id: String) -> RefCounted:
	if not _Ids.is_uuid(session_id):
		return _local_error("decline", "invalid_session_id")
	return await _call(_Messages.Msg.SESSION_DECLINE, _Messages.session_decline(session_id))


## Reads the player's current match session (state, mode, map, team, roster, and
## the server endpoint once the match is ready). Coroutine.
func session_current() -> RefCounted:
	return await _call(_Messages.Msg.SESSION_CURRENT_GET, _Messages.session_current_get())


## Asks for an entry ticket for a ready match. Coroutine.
##
## Every call returns a fresh single-use ticket that is valid for about a
## minute. Returns an `OpResult` whose value is
## `{ticket, endpoint, enet_endpoint, expires_at_ms}`; `enet_endpoint` is the
## `host:port` text to connect to over ENet. Show the ticket to the game server
## as the first thing after connecting.
func ticket_get(session_id: String) -> RefCounted:
	if not _Ids.is_uuid(session_id):
		return _local_error("ticket_get", "invalid_session_id")
	var result: RefCounted = await _call(_Messages.Msg.SESSION_TICKET_GET, _Messages.session_ticket_get(session_id))
	if not result.ok:
		return result
	var answer: Dictionary = result.value
	if typeof(answer.get("ticket")) != TYPE_STRING or String(answer["ticket"]).is_empty():
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "ticket_get", "no_ticket"))
	var endpoint: Variant = answer.get("endpoint")
	var enet := ""
	if typeof(endpoint) == TYPE_STRING:
		enet = endpoint
	elif endpoint is Dictionary and typeof(endpoint.get("enet")) == TYPE_STRING:
		enet = endpoint["enet"]
	return _Result.success({
		"ticket": answer["ticket"],
		"endpoint": endpoint,
		"enet_endpoint": enet,
		"expires_at_ms": answer.get("expiresAtMs", 0),
	})


# --- History, rating, reports ------------------------------------------------


## Lists the player's recent matches (newest first, at most 20 per page). Coroutine.
##
## [param before] is the paging cursor of the previous page (its `nextBefore`);
## leave it negative for the first page. The answer is
## `{items, nextBefore?, serverNowMs}`. Each item is one match:
## `{sessionId, mode, map, season, endedAtMs, durationMs, team, outcome, result,
## stats {kills, deaths, assists, score}, teams [{team, score}], rated,
## ratingBefore, ratingDelta, ratingAfter, reward {currency, amountMinor, xp,
## wallet, xpStatus}}`. `outcome` is an `OpMatchEnums.MatchOutcome`, `result` an
## `OpMatchEnums.PlayerResult` and `wallet`/`xpStatus` an `OpMatchEnums.RewardStatus`
## (read them with `OpMatchEnums.from_wire()`). `nextBefore` is missing on the last page.
func history_list(before: int = -1) -> RefCounted:
	return await _call(_Messages.Msg.HISTORY_LIST, _Messages.history_list(before))


## Reads the player's rating in a mode. Coroutine.
##
## The answer is `{mode, season, rated, rating, matches, wins, draws, losses}`
## for the current season. A mode that is not ranked answers `rated: false` with
## the starting rating (1000); a player without a ranked match starts at 1000 too.
func rating_get(mode: String) -> RefCounted:
	if mode.is_empty() or mode.length() > MODE_KEY_MAX:
		return _local_error("rating_get", "invalid_mode")
	return await _call(_Messages.Msg.RATING_GET, _Messages.rating_get(mode))


## Reads the top of the ladder of a mode (up to 100 entries). Coroutine.
##
## The answer is `{mode, season, rated, entries [{rank, playerId, displayName,
## rating, matches, wins}], serverNowMs}`, best rating first. A mode that is not
## ranked has no entries; players under a competitive ban are not listed.
func ladder_list(mode: String) -> RefCounted:
	if mode.is_empty() or mode.length() > MODE_KEY_MAX:
		return _local_error("ladder_list", "invalid_mode")
	return await _call(_Messages.Msg.LADDER_LIST, _Messages.ladder_list(mode))


## Reports a player of a match the reporter played in. Coroutine.
##
## [param session_id] is the match, [param target_player_id] another player of the same match,
## [param category] an `OpMatchEnums.ReportCategory` and [param note] optional free text
## of at most 280 characters (no control characters; it is trimmed). The report is
## kept for the game's operators; the note is deleted with the reporter's account.
##
## The match must be finished (or have started and then been cancelled) and
## ended at most 24 hours ago. The answer is `{version, reportId}`. Open Play
## refuses with the reason `report_window_closed` (too early or too late),
## `report_duplicate` (the same player was already reported for this match),
## `report_limit_reached` (the daily limit of reports is used up),
## `invalid_target` (the target is not a player of the match or is the reporter)
## or `session_not_found` (the reporter did not play in the match).
func report_player(session_id: String, target_player_id: String, category: int, note: String = "") -> RefCounted:
	if not _Ids.is_uuid(session_id) or not _Ids.is_uuid(target_player_id):
		return _local_error("report_player", "invalid_id")
	if note.length() > _Messages.MAX_NOTE_CHARACTERS or not _Enums.ReportCategory.values().has(category):
		return _local_error("report_player", "invalid_report")
	return await _call(_Messages.Msg.REPORT_CREATE, _Messages.report_create(session_id, target_player_id, category, note))


# --- Polling ------------------------------------------------------------------


## Reads the player's state now and emits the change signals. Coroutine.
##
## Returns an `OpResult` whose value is a `Snapshot`.
func poll_once() -> RefCounted:
	var result: RefCounted = await _call(_Messages.Msg.PLAYER_STATE_GET, _Messages.player_state_get())
	if not result.ok:
		poll_failed.emit(result.error)
		if result.error.kind == _Error.Kind.AUTH:
			polling = false
		return result
	var current := _decode_snapshot(result.value)
	var previous := last_snapshot
	last_snapshot = current
	_announce(previous, current)
	if _is_resting(current):
		polling = false
	return _Result.success(current)


## Starts polling. With [param after_interval] the first poll waits one interval.
func start_polling(after_interval: bool = false) -> void:
	polling = true
	_next_poll_ms = _clock.ticks_ms() + (poll_interval_ms if after_interval else 0)


## Stops polling.
func stop_polling() -> void:
	polling = false


## Drives the poll loop. Call it every frame.
##
## [param now_ms] is the monotonic time in milliseconds from the same clock the
## client was created with (`Time.get_ticks_msec()` by default; the `OpenPlay`
## autoload passes it).
func tick(now_ms: int) -> void:
	if polling and not _in_flight and now_ms >= _next_poll_ms:
		_next_poll_ms = now_ms + poll_interval_ms
		_poll_in_background()


func _poll_in_background() -> void:
	_in_flight = true
	await poll_once()
	_in_flight = false


func _announce(previous: Snapshot, current: Snapshot) -> void:
	var changed := previous == null or _state_key(previous) != _state_key(current)
	if changed:
		state_changed.emit(previous, current)
	var was_accepting := previous != null and previous.state == _Enums.PlayerState.ACCEPTING and previous.session_id == current.session_id
	if current.state == _Enums.PlayerState.ACCEPTING and not was_accepting:
		match_found.emit(current)
	var was_ready := previous != null and previous.session_id == current.session_id and _session_is_ready(previous)
	if _session_is_ready(current) and not was_ready:
		match_ready.emit(current)
	if previous != null and (previous.state == _Enums.PlayerState.QUEUED or previous.state == _Enums.PlayerState.ACCEPTING) and current.state == _Enums.PlayerState.IDLE:
		queue_stopped.emit(current)


func _state_key(snapshot: Snapshot) -> String:
	return "%d|%s|%d|%s" % [snapshot.state, snapshot.session_id, snapshot.session_state, snapshot.room_id]


func _session_is_ready(snapshot: Snapshot) -> bool:
	return snapshot.session_state == _Enums.SessionState.READY or snapshot.session_state == _Enums.SessionState.LIVE


## Polling has nothing more to wait for: the player is idle, or the match is ready, over or cancelled.
func _is_resting(snapshot: Snapshot) -> bool:
	if snapshot.state == _Enums.PlayerState.IDLE:
		return true
	return snapshot.session_state in [_Enums.SessionState.READY, _Enums.SessionState.LIVE, _Enums.SessionState.FINISHED, _Enums.SessionState.CANCELLED]


static func _decode_snapshot(raw: Dictionary) -> Snapshot:
	var snapshot := Snapshot.new()
	snapshot.raw = raw
	snapshot.state = _Enums.from_wire(_Enums.PlayerState, raw.get("state"), _Enums.PlayerState.UNKNOWN)
	snapshot.penalty_until_ms = _int_of(raw.get("penaltyUntilMs"))
	snapshot.ban_until_ms = _int_of(raw.get("banUntilMs"))
	var room: Variant = raw.get("roomId")
	if snapshot.state == _Enums.PlayerState.IN_ROOM and typeof(room) == TYPE_STRING and _Ids.is_uuid(room):
		snapshot.room_id = String(room).to_lower()
	var session: Variant = raw.get("session")
	if session is Dictionary:
		snapshot.session_id = String(session.get("sessionId", ""))
		snapshot.session_state = _Enums.from_wire(_Enums.SessionState, session.get("state"), _Enums.SessionState.UNKNOWN)
		snapshot.mode = String(session.get("mode", ""))
		snapshot.map = String(session.get("map", ""))
		snapshot.accept_deadline_ms = _int_of(session.get("acceptDeadlineMs"))
	var party: Variant = raw.get("party")
	if party is Dictionary:
		snapshot.party_code = String(party.get("code", ""))
	var queue: Variant = raw.get("queue")
	if queue is Dictionary:
		snapshot.queue_wait_ms = _int_of(queue.get("waitMs"))
		if snapshot.mode.is_empty():
			snapshot.mode = String(queue.get("mode", ""))
	return snapshot


static func _int_of(value: Variant) -> int:
	return value if typeof(value) == TYPE_INT else 0


func _call(message: int, payload: Dictionary) -> RefCounted:
	var options := {"i64_keys": _Messages.I64_KEYS}
	var id := _Messages.id_of(message)
	if _Messages.is_query(message):
		return await _plugins.query(_Messages.PLUGIN_ID, id, payload, options)
	return await _plugins.command(_Messages.PLUGIN_ID, id, payload, options)


static func _local_error(operation: String, reason: String) -> RefCounted:
	return _Result.failure(_Error.local(_Error.Kind.CONTRACT, operation, reason))
