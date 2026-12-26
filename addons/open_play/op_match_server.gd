extends RefCounted
## The game server's side of competitive matches.
##
## A headless Godot game server registers itself with Open Play, sends a
## heartbeat every 5 seconds, receives its match assignment in the heartbeat
## answer, verifies the entry tickets of the players that connect, and reports
## the start, the end and the result of the match.
##
## The heartbeat carries the id of the match the server holds. When Open Play
## no longer has that match assigned to this server (an operator cancelled it,
## the players did not show up, the server was too slow), the answer says so and
## the server emits [signal assignment_revoked]: stop the match and go back to idle.
##
## The server authenticates with a scoped server key that is allowed to call
## only the `match` plugin. The key is read from the environment (see
## [method config_from_environment]) and is never logged or put in an error.
##
## Typical flow:
## [codeblock]
## server.assignment_received.connect(_on_assignment)   # load the map, then:
## await server.ready()
## # for each connecting player, with the ticket from its first packet:
## var player = await server.consume_ticket(ticket)
## # when everybody is in:
## await server.start_match()
## # when the match is over:
## await server.submit_results(OpMatchEnums.MatchOutcome.TEAM0_WIN, duration_ms, teams, players)
## [/codeblock]
##
## Call [method tick] every frame (the `OpenPlay` autoload does it for you).

const _Plugins = preload("op_plugins.gd")
const _Messages = preload("op_match_messages.gd")
const _Enums = preload("op_match_enums.gd")
const _Result = preload("op_result.gd")
const _Error = preload("op_error.gd")
const _Ids = preload("op_ids.gd")
const _Config = preload("op_config.gd")
const _Clock = preload("op_clock.gd")
const _Ticket = preload("op_ticket.gd")
const _Verifier = preload("op_ticket_verifier.gd")

## Time between two heartbeats, in milliseconds.
const HEARTBEAT_INTERVAL_MS := 5000

## Emitted once for every new match assignment received in a heartbeat answer.
##
## The dictionary has `session_id`, `mode`, `map`, `roster` (the players
## expected: `playerId`, `team`, `slot`), `deadlines` (`ready_deadline_ms`, the
## Unix time by which [method ready] must be called; `connect_window_ms`, how long
## players have to connect after that; `max_duration_ms`, the longest match),
## `match_secret` (32 bytes; keep it private) and `raw` (the answer without the
## secret).
signal assignment_received(assignment: Dictionary)
## Emitted when Open Play took the match back (see the class description). The
## assignment is already cleared when this fires; [param session_id] is the match
## that was taken back.
signal assignment_revoked(session_id: String)
## Emitted when an operator banned players of the match this server is running
## and Open Play took them out of it (the match itself goes on). [param player_ids]
## are the players to disconnect now; they cannot get a new ticket while the ban lasts.
## A heartbeat that lists the same players again emits the signal again, so
## disconnecting a player who is already gone must be harmless.
signal players_removed(player_ids: Array)
## Emitted when a heartbeat failed (heartbeats continue).
signal heartbeat_failed(error: RefCounted)

## Static settings of this game server.
class Config:
	## API root, for example `https://studio.open-play.tech/api`.
	var base_url := ""
	## Environment id.
	var environment_id := ""
	## The scoped server key; never printed.
	var server_key := ""
	## This server's id (a UUID).
	var server_id := ""
	## Region key this server belongs to.
	var region := ""
	## Build identifier of the game server binary; players are only matched to a compatible build.
	var build := ""
	## How many players the server holds at once.
	var capacity := 10
	## `host:port` players connect to over ENet.
	var enet_endpoint := ""
	## Optional secure WebSocket endpoint, or empty.
	var wss_endpoint := ""

	func _to_string() -> String:
		return "OpMatchServer.Config(server_id=%s, region=%s, build=%s)" % [server_id, region, build]

## State this server reports in its heartbeat (`OpMatchEnums.ServerState`).
var server_state: int = _Enums.ServerState.IDLE
## Number of players currently connected; reported in the heartbeat.
var players := 0
## Simulation steps that missed their time budget since the server started; reported in the heartbeat.
var tick_overruns := 0
## True after a successful [method register] and before [method deregister].
var registered := false
## The current assignment (see [signal assignment_received]), or an empty dictionary.
var assignment := {}
## The settings of this server.
var config: Config = null

var _plugins: _Plugins = null
var _clock: _Clock = null
var _verifier: _Verifier = null
var _heartbeat_in_flight := false
## Heartbeats on their way, also those the game sent itself.
var _heartbeats_out := 0
## The matches that ended while a heartbeat was on its way: its answer may still name them.
var _ended_meanwhile: Array = []
var _next_heartbeat_ms := 0


## [param plugins] is the plugin client that carries the server key, [param server_config]
## the settings and [param clock] the time source.
func _init(plugins: _Plugins, server_config: Config, clock: _Clock = null) -> void:
	_plugins = plugins
	config = server_config
	_clock = clock if clock != null else _Clock.new()
	_verifier = _Verifier.new(config.server_id, config.environment_id, _clock)


## Reads the server settings from environment variables.
##
## | Variable | Meaning |
## |---|---|
## | `CRX_API_URL` | API root (required) |
## | `CRX_ENVIRONMENT_ID` | environment id (required) |
## | `CRX_SERVER_KEY` | the scoped server key (required) |
## | `CRX_REGION` | region key (required; lower case letters, digits and `_`, starting with a letter, at most 32 characters) |
## | `CRX_BUILD` | build identifier (required; letters, digits, `.`, `_` and `-`, at most 40 characters) |
## | `CRX_ENDPOINT_ENET` | `host:port` for ENet (required) |
## | `CRX_ENDPOINT_WSS` | secure WebSocket endpoint (optional; at most 200 characters) |
## | `CRX_CAPACITY` | players per match (optional, 1 to 128, default 10) |
## | `CRX_SERVER_ID` | server id (optional; otherwise a UUID is generated once and kept under `user://open_play/server_id`) |
##
## [param getter] returns the value of a variable by name (default
## `OS.get_environment`); pass your own to read the settings from elsewhere.
## Returns an `OpResult` whose value is a `Config`, or a `CONFIGURATION` error
## whose `reason` lists the names of the missing or invalid variables (never their values).
static func config_from_environment(getter: Callable = Callable(), server_id_path: String = "user://open_play/server_id") -> RefCounted:
	var read := getter
	if not read.is_valid():
		read = func(name: String) -> String: return OS.get_environment(name)
	var settings := Config.new()
	var problems := PackedStringArray()
	settings.base_url = _Config.normalize_base_url(String(read.call("CRX_API_URL")))
	if settings.base_url.is_empty():
		problems.append("CRX_API_URL")
	settings.environment_id = String(read.call("CRX_ENVIRONMENT_ID")).to_lower()
	if not _Ids.is_uuid(settings.environment_id):
		problems.append("CRX_ENVIRONMENT_ID")
	settings.server_key = String(read.call("CRX_SERVER_KEY"))
	if not _Ids.is_token_text(settings.server_key, 4096):
		problems.append("CRX_SERVER_KEY")
	# The wire limits of `match.server.register` (artifact `MatchServerRegisterInput`): a value Open Play would refuse is refused here, by name.
	settings.region = String(read.call("CRX_REGION"))
	if not _Ids.is_wire_key(settings.region):
		problems.append("CRX_REGION")
	settings.build = String(read.call("CRX_BUILD"))
	if not _Ids.is_build_label(settings.build):
		problems.append("CRX_BUILD")
	settings.enet_endpoint = String(read.call("CRX_ENDPOINT_ENET"))
	if not _Ids.is_token_text(settings.enet_endpoint, 256):
		problems.append("CRX_ENDPOINT_ENET")
	settings.wss_endpoint = String(read.call("CRX_ENDPOINT_WSS"))
	if settings.wss_endpoint != "" and not _Ids.is_token_text(settings.wss_endpoint, 200):
		problems.append("CRX_ENDPOINT_WSS")
	var capacity_text := String(read.call("CRX_CAPACITY"))
	if capacity_text != "":
		if not capacity_text.is_valid_int() or capacity_text.to_int() < 1 or capacity_text.to_int() > 128:
			problems.append("CRX_CAPACITY")
		else:
			settings.capacity = capacity_text.to_int()
	var id_text := String(read.call("CRX_SERVER_ID")).to_lower()
	if id_text != "":
		if _Ids.is_uuid(id_text):
			settings.server_id = id_text
		else:
			problems.append("CRX_SERVER_ID")
	else:
		settings.server_id = load_or_create_server_id(server_id_path)
	if not problems.is_empty():
		return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, "server_config", ",".join(problems)))
	return _Result.success(settings)


## Returns the server id kept at [param path], creating and saving a new UUID when there is none.
##
## If the file cannot be written the new id is still returned (it then lives only for this process).
static func load_or_create_server_id(path: String = "user://open_play/server_id") -> String:
	if FileAccess.file_exists(path):
		var existing := FileAccess.open(path, FileAccess.READ)
		if existing != null:
			var stored := existing.get_as_text().strip_edges().to_lower()
			existing = null
			if _Ids.is_uuid(stored):
				return stored
	var created := _Ids.uuid4()
	if DirAccess.make_dir_recursive_absolute(path.get_base_dir()) == OK:
		var file := FileAccess.open(path, FileAccess.WRITE)
		if file != null:
			file.store_string(created)
			file = null
	return created


# --- Registration and heartbeat ---------------------------------------------


## Registers this server and starts the heartbeat. Coroutine.
func register() -> RefCounted:
	var payload := _Messages.server_register(config.server_id, config.region, config.build, config.capacity, config.enet_endpoint, config.wss_endpoint)
	var result: RefCounted = await _command(_Messages.Msg.SERVER_REGISTER, payload)
	if result.ok:
		registered = true
		_next_heartbeat_ms = _clock.ticks_ms() + HEARTBEAT_INTERVAL_MS
	return result


## Deregisters this server and stops the heartbeat. Coroutine.
##
## Call it when the process shuts down so no match is assigned to it afterwards.
func deregister() -> RefCounted:
	var result: RefCounted = await _command(_Messages.Msg.SERVER_DEREGISTER, _Messages.server_deregister(config.server_id))
	if result.ok:
		registered = false
		server_state = _Enums.ServerState.IDLE
	return result


## Sends a heartbeat now. Coroutine.
##
## Returns an `OpResult` whose value is the answer. A new assignment in the
## answer is announced with [signal assignment_received].
func heartbeat_now() -> RefCounted:
	var held := String(assignment.get("session_id", ""))
	var payload := _Messages.server_heartbeat(config.server_id, server_state, players, tick_overruns, held)
	_heartbeats_out += 1
	var result: RefCounted = await _command(_Messages.Msg.SERVER_HEARTBEAT, payload, {"max_retries": 0})
	var over := _ended_meanwhile.duplicate()
	_heartbeats_out -= 1
	if _heartbeats_out == 0:
		_ended_meanwhile.clear()
	if not result.ok:
		heartbeat_failed.emit(result.error)
		return result
	var revoked := String(result.value.get("revokedSessionId", "")).to_lower()
	if revoked != "" and revoked == held:
		_end_assignment()
		assignment_revoked.emit(revoked)
	var decoded := _read_assignment(result.value.get("assignment"))
	if decoded["error"] != null:
		heartbeat_failed.emit(decoded["error"])
		return _Result.failure(decoded["error"])
	var fresh: Dictionary = decoded["value"]
	if not fresh.is_empty() and fresh["session_id"] != assignment.get("session_id", "") and not over.has(fresh["session_id"]):
		_begin_assignment(fresh)
	var removed := _read_removed_players(result.value.get("removedPlayerIds"))
	if not removed.is_empty() and not assignment.is_empty():
		players_removed.emit(removed)
	return result


## Drives the heartbeat timer. Call it every frame.
##
## [param now_ms] is the monotonic time in milliseconds from the same clock the
## server was created with (`Time.get_ticks_msec()` by default; the `OpenPlay`
## autoload passes it).
func tick(now_ms: int) -> void:
	if registered and not _heartbeat_in_flight and now_ms >= _next_heartbeat_ms:
		_next_heartbeat_ms = now_ms + HEARTBEAT_INTERVAL_MS
		_heartbeat_in_background()


## Counts [param count] simulation steps that missed their time budget (reported in the heartbeat).
func note_tick_overrun(count: int = 1) -> void:
	tick_overruns += maxi(count, 0)


## Marks the server as shutting down: it reports `DRAINING` and gets no new match.
func set_draining() -> void:
	server_state = _Enums.ServerState.DRAINING


# --- The match ---------------------------------------------------------------


## Tells Open Play that the map is loaded and the server accepts players. Coroutine.
func ready() -> RefCounted:
	var session_id := _require_session("ready")
	if session_id == "":
		return _no_assignment("ready")
	return await _command(_Messages.Msg.SERVER_READY, _Messages.server_ready(config.server_id, session_id))


## Verifies the ticket of a connecting player and redeems it at Open Play. Coroutine.
##
## The ticket is first checked locally (signature, match, server, expiry, and
## whether this server has seen it before); nothing is sent when that fails.
## Then `match.session.consume` redeems it once. Returns an `OpResult` whose value is
## `{player_id, team, slot, display_name}`. A local refusal has kind `TICKET` and the
## failure name (for example `bad_mac`, `expired`, `replayed`) as its `reason`.
func consume_ticket(ticket: String) -> RefCounted:
	var session_id := _require_session("consume_ticket")
	if session_id == "":
		return _no_assignment("consume_ticket")
	var verdict := _verifier.verify(ticket, session_id)
	if not verdict.ok:
		return _Result.failure(_Error.local(_Error.Kind.TICKET, "consume_ticket", _Ticket.failure_name(verdict.failure)))
	var result: RefCounted = await _command(_Messages.Msg.SESSION_CONSUME, _Messages.session_consume(config.server_id, session_id, ticket))
	if not result.ok:
		return result
	var answer: Dictionary = result.value
	var player_id := String(answer.get("playerId", "")).to_lower()
	if player_id != verdict.claims.player_id.to_lower():
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "consume_ticket", "player_mismatch"))
	return _Result.success({
		"player_id": player_id,
		"team": answer.get("team"),
		"slot": answer.get("slot"),
		"display_name": String(answer.get("displayName", "")),
	})


## Tells Open Play that the match started. The server then reports `BUSY`. Coroutine.
func start_match() -> RefCounted:
	var session_id := _require_session("start_match")
	if session_id == "":
		return _no_assignment("start_match")
	var result: RefCounted = await _command(_Messages.Msg.SESSION_START, _Messages.session_start(config.server_id, session_id))
	if result.ok and server_state != _Enums.ServerState.DRAINING:
		server_state = _Enums.ServerState.BUSY
	return result


## Cancels the assigned match (for example when too few players showed up). Coroutine.
##
## [param reason] is an `OpMatchEnums.CancelReason` a server may report
## (`OpMatchEnums.SERVER_CANCEL_REASONS`: `SERVER_NOT_READY`, `NO_SHOW`,
## `SERVER_CANCELLED`, `MAX_DURATION`); any other reason is refused locally with
## `invalid_cancel_reason`. The server becomes idle again. Open Play sends the
## players back to idle or to the queue and changes nobody's rating.
func cancel_match(reason: int = _Enums.CancelReason.SERVER_CANCELLED) -> RefCounted:
	var session_id := _require_session("cancel_match")
	if session_id == "":
		return _no_assignment("cancel_match")
	if not _Enums.SERVER_CANCEL_REASONS.has(reason):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "cancel_match", "invalid_cancel_reason"))
	var result: RefCounted = await _command(_Messages.Msg.SESSION_CANCEL, _Messages.session_cancel(config.server_id, session_id, reason))
	if result.ok:
		_end_assignment()
	return result


## Reports that a player left the match for good. Coroutine.
##
## [param reason] is an `OpMatchEnums.LeaveReason`. The first report per player
## counts; a player who comes back with a new ticket clears it.
func player_left(player_id: String, reason: int = _Enums.LeaveReason.DISCONNECTED) -> RefCounted:
	var session_id := _require_session("player_left")
	if session_id == "":
		return _no_assignment("player_left")
	if not _Ids.is_uuid(player_id):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "player_left", "invalid_player_id"))
	if not _Enums.LeaveReason.values().has(reason):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "player_left", "invalid_leave_reason"))
	return await _command(_Messages.Msg.SESSION_PLAYER_LEFT, _Messages.session_player_left(config.server_id, session_id, player_id, reason))


## Submits the result of the finished match. Coroutine.
##
## [param outcome] is an `OpMatchEnums.MatchOutcome`. [param teams] holds one
## `OpMatchMessages.team_score()` per team and [param players] one
## `OpMatchMessages.player_report()` for every player of the match. [param duration_ms]
## is the match length in milliseconds (0 to 24 hours). A result that cannot be
## right (unknown outcome, duration out of range, not two team scores, no player
## line) is refused locally with `invalid_result`; Open Play checks the lines
## against the match roster.
##
## Open Play accepts one result per match. The call is safe to repeat with the
## same result (the answer is the same); a different result for the same match is
## refused with `result_mismatch`. The match must have been started with
## [method start_match]. On success the server is idle again and Open Play
## settles every player (rating, history, rewards) on its own.
func submit_results(outcome: int, duration_ms: int, teams: Array, players: Array) -> RefCounted:
	var session_id := _require_session("submit_results")
	if session_id == "":
		return _no_assignment("submit_results")
	if not _Messages.result_is_plausible(outcome, duration_ms, teams, players):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "submit_results", "invalid_result"))
	var payload := _Messages.results_submit(config.server_id, session_id, outcome, duration_ms, teams, players)
	var result: RefCounted = await _command(_Messages.Msg.RESULTS_SUBMIT, payload)
	if result.ok:
		_end_assignment()
	return result


## Sends a cheat signal about a player of the current match. Coroutine.
##
## [param signal_kind] is an `OpMatchEnums.CheatSignal`, [param score_bp] is how
## sure the server is, in basis points (0 to 10000; 10000 is certain) and
## [param evidence] a dictionary of at most 2048 bytes of JSON (a number that is
## not a whole number cannot be encoded: send it as text).
##
## Open Play keeps one report per match, player and kind and merges a repeated
## signal into it: the answer says `created`, `merged` (the report got stronger,
## or ten seconds passed since it was last written) or `deduplicated` (nothing was
## written; keep sending, it is cheap) and counts the signals written so far
## (`{version, reportId, outcome, count}`). Operators see the strongest evidence.
##
## [param session_id] names the match explicitly. Leave it empty to use the current
## assignment. [method submit_results] ends the assignment, but Open Play keeps
## accepting signals about a match for 24 hours after it ended: pass the id of the
## finished match (remember it before submitting) to report a player afterwards.
## Without an assignment and without an id the call fails with `no_assignment`.
func report_signal(player_id: String, signal_kind: int, score_bp: int, evidence: Dictionary = {}, session_id: String = "") -> RefCounted:
	var target := session_id.to_lower()
	if target == "":
		target = _require_session("report_signal")
		if target == "":
			return _no_assignment("report_signal")
	elif not _Ids.is_uuid(target):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "report_signal", "invalid_session_id"))
	if not _Ids.is_uuid(player_id) or not _Enums.CheatSignal.values().has(signal_kind) or score_bp < 0 or score_bp > 10000:
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "report_signal", "invalid_signal"))
	if not _Messages.evidence_fits(evidence):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "report_signal", "evidence_too_large"))
	return await _command(_Messages.Msg.REPORT_SIGNAL, _Messages.report_signal(config.server_id, target, player_id, signal_kind, score_bp, evidence))


## Forgets the current assignment without telling Open Play; the server reports `IDLE` again.
func clear_assignment() -> void:
	_end_assignment()


# --- Internals ---------------------------------------------------------------


func _heartbeat_in_background() -> void:
	_heartbeat_in_flight = true
	await heartbeat_now()
	_heartbeat_in_flight = false


func _command(message: int, payload: Dictionary, extra_options: Dictionary = {}) -> RefCounted:
	var options := {"i64_keys": _Messages.I64_KEYS}
	options.merge(extra_options)
	return await _plugins.command(_Messages.PLUGIN_ID, _Messages.id_of(message), payload, options)


## Normalizes the `assignment` of a heartbeat answer.
##
## Returns `{error, value}`: `value` is the assignment dictionary (empty when
## there is none) and `error` an `OpError` when the assignment is malformed.
func _read_assignment(raw: Variant) -> Dictionary:
	if raw == null:
		return {"error": null, "value": {}}
	var bad := {"error": _Error.local(_Error.Kind.CONTRACT, "heartbeat", "bad_assignment"), "value": {}}
	if not (raw is Dictionary):
		return bad
	var session_id := String(raw.get("sessionId", "")).to_lower()
	var secret := _Ticket.secret_from_wire(String(raw.get("matchSecret", "")))
	if not _Ids.is_uuid(session_id) or not secret["ok"]:
		return bad
	var public: Dictionary = raw.duplicate(true)
	public.erase("matchSecret")
	var roster: Variant = raw.get("roster", [])
	var limits: Variant = raw.get("deadlines", {})
	if not (limits is Dictionary):
		limits = {}
	return {"error": null, "value": {
		"session_id": session_id,
		"mode": String(raw.get("mode", "")),
		"map": String(raw.get("map", "")),
		"roster": roster if roster is Array else [],
		"deadlines": {
			"ready_deadline_ms": _int_of(limits.get("readyDeadlineMs")),
			"connect_window_ms": _int_of(limits.get("connectWindowMs")),
			"max_duration_ms": _int_of(limits.get("maxDurationMs")),
		},
		"match_secret": secret["value"],
		"raw": public,
	}}


## Normalizes the `removedPlayerIds` of a heartbeat answer: the valid player ids, lower case, without repeats.
static func _read_removed_players(raw: Variant) -> Array:
	var ids: Array = []
	if not (raw is Array):
		return ids
	for entry in raw:
		var id := String(entry).to_lower() if typeof(entry) == TYPE_STRING else ""
		if _Ids.is_uuid(id) and not ids.has(id):
			ids.append(id)
	return ids


func _begin_assignment(decoded: Dictionary) -> void:
	if not assignment.is_empty():
		_verifier.end_session(assignment["session_id"])
	assignment = decoded
	_verifier.begin_session(decoded["session_id"], decoded["match_secret"])
	# The server keeps reporting `IDLE` until the match starts: Open Play reserved it already, and a
	# server cannot report `RESERVED` itself (the heartbeat would be refused).
	assignment_received.emit(decoded)


func _end_assignment() -> void:
	if not assignment.is_empty():
		_verifier.end_session(assignment["session_id"])
		if _heartbeats_out > 0:
			_ended_meanwhile.append(assignment["session_id"])
	assignment = {}
	if server_state != _Enums.ServerState.DRAINING:
		server_state = _Enums.ServerState.IDLE


static func _int_of(value: Variant) -> int:
	return value if typeof(value) == TYPE_INT else 0


func _require_session(_operation: String) -> String:
	return String(assignment.get("session_id", ""))


static func _no_assignment(operation: String) -> RefCounted:
	return _Result.failure(_Error.local(_Error.Kind.STATE, operation, "no_assignment"))
