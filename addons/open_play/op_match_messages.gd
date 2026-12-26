extends RefCounted
## Message ids and payload builders of the `match` plugin.
##
## This is the single place where the SDK knows the wire shape of the match
## plugin: which message ids exist, which payload fields each one takes and
## which fields of an answer are 64-bit integers. Everything else in the SDK
## (`op_match_client.gd`, `op_match_server.gd`) goes through the builders here.
##
## Wire rules: field names are camelCase; 64-bit integers are decimal text on
## the wire; 32-bit integers (counts, capacities, basis points) are JSON
## numbers; ids are UUID text; enum values are lower-case snake_case text
## (see `op_match_enums.gd`).

const _Enums = preload("op_match_enums.gd")
const _Json = preload("op_json.gd")

## The plugin id on the wire.
const PLUGIN_ID := "match"

## Largest evidence object a server may attach to a cheat signal, in bytes of JSON.
const MAX_EVIDENCE_BYTES := 2048
## Longest report note, in characters.
const MAX_NOTE_CHARACTERS := 280
## Longest match a result may report, in milliseconds (24 hours).
const MAX_RESULT_DURATION_MS := 86400000
## Most players in one match (two teams of five).
const MAX_MATCH_PLAYERS := 10
## Teams in a match.
const TEAMS_PER_MATCH := 2
## Longest room name, in characters.
const MAX_ROOM_NAME_CHARACTERS := 32
## Shortest room password, in characters (a room without a password sends none).
const MIN_ROOM_PASSWORD_CHARACTERS := 4
## Longest room password, in characters.
const MAX_ROOM_PASSWORD_CHARACTERS := 32
## Most bots in a room.
const MAX_ROOM_BOTS := 9

## Every message of the plugin.
enum Msg {
	# Player messages (called with the player's session).
	PLAYER_STATE_GET,
	PARTY_CREATE,
	PARTY_JOIN,
	PARTY_LEAVE,
	PARTY_KICK,
	QUEUE_JOIN,
	QUEUE_LEAVE,
	SESSION_ACCEPT,
	SESSION_DECLINE,
	SESSION_CURRENT_GET,
	SESSION_TICKET_GET,
	HISTORY_LIST,
	RATING_GET,
	LADDER_LIST,
	REPORT_CREATE,
	# Room messages of serverless room matches (called with the player's session; the host's ones only by the host).
	ROOM_LIST,
	ROOM_CREATE,
	ROOM_JOIN,
	ROOM_QUICK_JOIN,
	ROOM_LEAVE,
	ROOM_GET,
	ROOM_HEARTBEAT,
	ROOM_KICK,
	ROOM_FINISH,
	ROOM_CLOSE,
	# Game server messages (called with the scoped server key).
	SERVER_REGISTER,
	SERVER_DEREGISTER,
	SERVER_HEARTBEAT,
	SERVER_READY,
	SESSION_CONSUME,
	SESSION_START,
	SESSION_CANCEL,
	SESSION_PLAYER_LEFT,
	RESULTS_SUBMIT,
	REPORT_SIGNAL,
}

## Message ids on the wire, by message.
const IDS := {
	Msg.PLAYER_STATE_GET: "match.player.state.get",
	Msg.PARTY_CREATE: "match.party.create",
	Msg.PARTY_JOIN: "match.party.join",
	Msg.PARTY_LEAVE: "match.party.leave",
	Msg.PARTY_KICK: "match.party.kick",
	Msg.QUEUE_JOIN: "match.queue.join",
	Msg.QUEUE_LEAVE: "match.queue.leave",
	Msg.SESSION_ACCEPT: "match.session.accept",
	Msg.SESSION_DECLINE: "match.session.decline",
	Msg.SESSION_CURRENT_GET: "match.session.current.get",
	Msg.SESSION_TICKET_GET: "match.session.ticket.get",
	Msg.HISTORY_LIST: "match.history.list",
	Msg.RATING_GET: "match.rating.get",
	Msg.LADDER_LIST: "match.ladder.list",
	Msg.REPORT_CREATE: "match.report.create",
	Msg.ROOM_LIST: "match.room.list",
	Msg.ROOM_CREATE: "match.room.create",
	Msg.ROOM_JOIN: "match.room.join",
	Msg.ROOM_QUICK_JOIN: "match.room.quick_join",
	Msg.ROOM_LEAVE: "match.room.leave",
	Msg.ROOM_GET: "match.room.get",
	Msg.ROOM_HEARTBEAT: "match.room.heartbeat",
	Msg.ROOM_KICK: "match.room.kick",
	Msg.ROOM_FINISH: "match.room.finish",
	Msg.ROOM_CLOSE: "match.room.close",
	Msg.SERVER_REGISTER: "match.server.register",
	Msg.SERVER_DEREGISTER: "match.server.deregister",
	Msg.SERVER_HEARTBEAT: "match.server.heartbeat",
	Msg.SERVER_READY: "match.server.ready",
	Msg.SESSION_CONSUME: "match.session.consume",
	Msg.SESSION_START: "match.session.start",
	Msg.SESSION_CANCEL: "match.session.cancel",
	Msg.SESSION_PLAYER_LEFT: "match.session.player_left",
	Msg.RESULTS_SUBMIT: "match.results.submit",
	Msg.REPORT_SIGNAL: "match.report.signal",
}

## Messages that only read state. Every other message is a command and carries an `Idempotency-Key`.
const QUERIES := [
	Msg.PLAYER_STATE_GET,
	Msg.SESSION_CURRENT_GET,
	Msg.SESSION_TICKET_GET,
	Msg.HISTORY_LIST,
	Msg.RATING_GET,
	Msg.LADDER_LIST,
	Msg.ROOM_LIST,
	Msg.ROOM_GET,
]

## Answer keys that are 64-bit integers (decimal text on the wire, `int` for the game).
## Any object key listed here is converted wherever it appears in an answer.
const I64_KEYS := {
	"expiresAtMs": true,
	"acceptDeadlineMs": true,
	"connectDeadlineMs": true,
	"readyDeadlineMs": true,
	"connectWindowMs": true,
	"maxDurationMs": true,
	"deadlineMs": true,
	"penaltyUntilMs": true,
	"banUntilMs": true,
	"waitMs": true,
	"enqueuedAtMs": true,
	"startedAtMs": true,
	"finishedAtMs": true,
	"endedAtMs": true,
	"durationMs": true,
	"lastHeartbeatMs": true,
	"serverNowMs": true,
	"receivedAtMs": true,
	"rating": true,
	"ratingBefore": true,
	"ratingAfter": true,
	"ratingDelta": true,
	"matches": true,
	"wins": true,
	"draws": true,
	"losses": true,
	"version": true,
	"amountMinor": true,
	"xp": true,
	"nextBefore": true,
	"createdAtMs": true,
	"joinedAtMs": true,
	"seatRev": true,
}


## The wire id of [param message], for example `"match.queue.join"`.
static func id_of(message: int) -> String:
	return IDS[message]


## True when [param message] only reads state.
static func is_query(message: int) -> bool:
	return QUERIES.has(message)


# --- Player payloads ------------------------------------------------------


static func player_state_get() -> Dictionary:
	return {}


static func party_create(mode: String = "") -> Dictionary:
	return {} if mode.is_empty() else {"mode": mode}


static func party_join(code: String) -> Dictionary:
	return {"code": code}


static func party_leave() -> Dictionary:
	return {}


static func party_kick(player_id: String) -> Dictionary:
	return {"playerId": player_id}


static func queue_join(mode: String, regions: Array = []) -> Dictionary:
	var payload := {"mode": mode}
	if not regions.is_empty():
		payload["regions"] = regions.duplicate()
	return payload


static func queue_leave() -> Dictionary:
	return {}


static func session_accept(session_id: String) -> Dictionary:
	return {"sessionId": session_id}


static func session_decline(session_id: String) -> Dictionary:
	return {"sessionId": session_id}


static func session_current_get() -> Dictionary:
	return {}


static func session_ticket_get(session_id: String) -> Dictionary:
	return {"sessionId": session_id}


## Payload of the match history query. [param before] is the paging cursor
## from the previous page (a 64-bit integer); a negative value means the first page.
static func history_list(before: int = -1) -> Dictionary:
	return {} if before < 0 else {"before": _Json.i64_text(before)}


static func rating_get(mode: String) -> Dictionary:
	return {"mode": mode}


static func ladder_list(mode: String) -> Dictionary:
	return {"mode": mode}


static func report_create(session_id: String, target_player_id: String, category: int, note: String = "") -> Dictionary:
	var payload := {
		"sessionId": session_id,
		"targetPlayerId": target_player_id,
		"category": _Enums.to_wire(_Enums.ReportCategory, category),
	}
	if not note.is_empty():
		payload["note"] = note
	return payload


# --- Room payloads -------------------------------------------------------


## Payload of the room list query. [param before] is the paging cursor of the previous page (its
## `nextBefore`): an `int` or its canonical decimal text; `null` or empty text means the first page. Unlike
## the history cursor a room cursor can be negative (the list is ordered by creation time, newest first).
##
## [param filters] may hold `build`, `mode` and `map` (text), `freeSeats` (an `int`) and `withoutPassword`; what is
## missing or empty is not sent.
static func room_list(before: Variant = null, filters: Dictionary = {}) -> Dictionary:
	var payload := {}
	if typeof(before) == TYPE_INT:
		payload["before"] = _Json.i64_text(before)
	elif typeof(before) == TYPE_STRING and not String(before).is_empty():
		payload["before"] = before
	_add_room_choice(payload, filters)
	if filters.has("freeSeats"):
		payload["freeSeats"] = filters["freeSeats"]
	if filters.get("withoutPassword", false):
		payload["withoutPassword"] = true
	return payload


## Payload of `match.room.create`. [param bot_difficulty] is an `OpMatchEnums.BotDifficulty`;
## [param password] and [param build] are optional (empty sends none); [param with_party] seats the player's party.
static func room_create(room_name: String, map: String, mode: String, bots: int, bot_difficulty: int, password: String = "", build: String = "", with_party: bool = false) -> Dictionary:
	var payload := {
		"name": room_name,
		"map": map,
		"mode": mode,
		"bots": bots,
		"botDifficulty": _Enums.to_wire(_Enums.BotDifficulty, bot_difficulty),
	}
	if not password.is_empty():
		payload["password"] = password
	_add_room_choice(payload, {"build": build, "withParty": with_party})
	return payload


static func room_join(room_id: String, password: String = "", build: String = "", with_party: bool = false) -> Dictionary:
	var payload := {"roomId": room_id}
	if not password.is_empty():
		payload["password"] = password
	_add_room_choice(payload, {"build": build, "withParty": with_party})
	return payload


## Payload of `match.room.quick_join`. [param options] may hold `mode`, `map`, `build` and `withParty`.
static func room_quick_join(options: Dictionary = {}) -> Dictionary:
	var payload := {}
	_add_room_choice(payload, options)
	return payload


## Copies the choices that are set: an empty text and a `false` are "not given".
static func _add_room_choice(payload: Dictionary, options: Dictionary) -> void:
	for field in ["build", "mode", "map"]:
		if not String(options.get(field, "")).is_empty():
			payload[field] = options[field]
	if options.get("withParty", false):
		payload["withParty"] = true


static func room_leave(room_id: String) -> Dictionary:
	return {"roomId": room_id}


static func room_get(room_id: String) -> Dictionary:
	return {"roomId": room_id}


## Payload of the host's heartbeat. [param phase] is an `OpMatchEnums.RoomPhase` (`LOBBY` or `LIVE`),
## [param seats] the player ids the host still sees in the room (it can only remove seats, never add one).
##
## [param seen_seat_rev] is the `seatRev` (seat revision) of the latest seat-bearing answer the host received
## (`join`, `get` or heartbeat): an `int` from 0 up, sent as decimal text. Open Play drops a seat that is missing
## from [param seats] only when it was taken at or before that revision, so a guest who joined after the host's
## last answer is never dropped by a list that could not know it yet. Anything else (the default `null`, a
## negative number, text) leaves the field out: the host has not seen an answer yet.
static func room_heartbeat(room_id: String, phase: int, seats: Array, seen_seat_rev: Variant = null) -> Dictionary:
	var payload := {"roomId": room_id, "phase": _Enums.to_wire(_Enums.RoomPhase, phase), "seats": seats.duplicate()}
	if typeof(seen_seat_rev) == TYPE_INT and seen_seat_rev >= 0:
		payload["seenSeatRev"] = _Json.i64_text(seen_seat_rev)
	return payload


static func room_kick(room_id: String, player_id: String) -> Dictionary:
	return {"roomId": room_id, "playerId": player_id}


## Payload of the host's result: the body of `results_submit` without the server fields. [param duration_ms]
## is the only 64-bit integer here and goes out as decimal text.
static func room_finish(room_id: String, outcome: int, duration_ms: int, teams: Array, players: Array) -> Dictionary:
	return {
		"roomId": room_id,
		"outcome": _Enums.to_wire(_Enums.MatchOutcome, outcome),
		"durationMs": _Json.i64_text(duration_ms),
		"teams": teams.duplicate(true),
		"players": players.duplicate(true),
	}


static func room_close(room_id: String) -> Dictionary:
	return {"roomId": room_id}


## True when a room result of this shape can be accepted by Open Play: a known outcome, a duration of 0 to
## 24 hours, exactly one score per team (two teams) and at least one player line. Open Play checks the
## players against the seats of the room and the duration against the longest match of the mode; this only
## catches mistakes that cannot be right.
static func room_result_is_plausible(outcome: int, duration_ms: int, teams: Array, players: Array) -> bool:
	if not is_outcome(outcome) or duration_ms < 0 or duration_ms > MAX_RESULT_DURATION_MS:
		return false
	return teams.size() == TEAMS_PER_MATCH and not players.is_empty()


# --- Game server payloads --------------------------------------------------


static func server_register(server_id: String, region: String, build: String, capacity: int, enet_endpoint: String, wss_endpoint: String = "") -> Dictionary:
	var endpoints := {"enet": enet_endpoint}
	if not wss_endpoint.is_empty():
		endpoints["wss"] = wss_endpoint
	return {
		"serverId": server_id,
		"region": region,
		"build": build,
		"capacity": capacity,
		"endpoints": endpoints,
	}


static func server_deregister(server_id: String) -> Dictionary:
	return {"serverId": server_id}


## Payload of the heartbeat. [param tick_overruns] counts the simulation steps
## that missed their time budget since the server started (a 64-bit integer:
## decimal text on the wire, Open Play refuses a JSON number). [param session_id] is
## the match the server holds (empty when it holds none): Open Play answers with
## `revokedSessionId` when that match is no longer assigned to this server.
static func server_heartbeat(server_id: String, state: int, players: int, tick_overruns: int, session_id: String = "") -> Dictionary:
	var payload := {
		"serverId": server_id,
		"state": _Enums.to_wire(_Enums.ServerState, state),
		"players": players,
		"tickOverruns": _Json.i64_text(tick_overruns),
	}
	if not session_id.is_empty():
		payload["sessionId"] = session_id
	return payload


static func server_ready(server_id: String, session_id: String) -> Dictionary:
	return {"serverId": server_id, "sessionId": session_id}


static func session_consume(server_id: String, session_id: String, ticket: String) -> Dictionary:
	return {"serverId": server_id, "sessionId": session_id, "ticket": ticket}


static func session_start(server_id: String, session_id: String) -> Dictionary:
	return {"serverId": server_id, "sessionId": session_id}


static func session_cancel(server_id: String, session_id: String, reason: int) -> Dictionary:
	return {"serverId": server_id, "sessionId": session_id, "reason": _Enums.to_wire(_Enums.CancelReason, reason)}


static func session_player_left(server_id: String, session_id: String, player_id: String, reason: int = _Enums.LeaveReason.DISCONNECTED) -> Dictionary:
	return {"serverId": server_id, "sessionId": session_id, "playerId": player_id, "reason": _Enums.to_wire(_Enums.LeaveReason, reason)}


## Score of one team in a result. [param team] is 0 or 1.
static func team_score(team: int, score: int) -> Dictionary:
	return {"team": team, "score": score}


## One player's line in a result: the team the player played for and the
## statistics of the match. Every player of the match needs exactly one line.
static func player_report(player_id: String, team: int, kills: int, deaths: int, assists: int, score: int) -> Dictionary:
	return {
		"playerId": player_id,
		"team": team,
		"stats": {"kills": kills, "deaths": deaths, "assists": assists, "score": score},
	}


## True when [param outcome] is an `OpMatchEnums.MatchOutcome`.
static func is_outcome(outcome: int) -> bool:
	return _Enums.MatchOutcome.values().has(outcome)


## True when a result of this shape can be accepted by Open Play: a known
## outcome, a duration of 0 to 24 hours, one score per team and one line for
## each of 1 to 10 players. Open Play checks the lines against the match
## roster; this only catches mistakes that cannot be right.
static func result_is_plausible(outcome: int, duration_ms: int, teams: Array, players: Array) -> bool:
	if not is_outcome(outcome) or duration_ms < 0 or duration_ms > MAX_RESULT_DURATION_MS:
		return false
	return teams.size() == TEAMS_PER_MATCH and not players.is_empty() and players.size() <= MAX_MATCH_PLAYERS


## Payload of the match result. [param outcome] is an `OpMatchEnums.MatchOutcome`;
## [param teams] holds one `team_score()` per team and [param players] one
## `player_report()` per player of the match. [param duration_ms] is the only
## 64-bit integer here and is converted to decimal text.
static func results_submit(server_id: String, session_id: String, outcome: int, duration_ms: int, teams: Array, players: Array) -> Dictionary:
	return {
		"serverId": server_id,
		"sessionId": session_id,
		"outcome": _Enums.to_wire(_Enums.MatchOutcome, outcome),
		"durationMs": _Json.i64_text(duration_ms),
		"teams": teams.duplicate(true),
		"players": players.duplicate(true),
	}


## Payload of a cheat signal. [param signal_kind] is an `OpMatchEnums.CheatSignal`,
## [param score_bp] is in basis points (0 to 10000) and [param evidence] a
## dictionary that goes on the wire as JSON text (the answer to "what did the server see").
static func report_signal(server_id: String, session_id: String, player_id: String, signal_kind: int, score_bp: int, evidence: Dictionary) -> Dictionary:
	var encoded := _Json.encode(evidence)
	return {
		"serverId": server_id,
		"sessionId": session_id,
		"playerId": player_id,
		"signal": _Enums.to_wire(_Enums.CheatSignal, signal_kind),
		"scoreBp": score_bp,
		"evidence": String(encoded["value"]) if encoded["ok"] else "{}",
	}


## True when [param evidence] is a dictionary that encodes to at most [constant MAX_EVIDENCE_BYTES] bytes of JSON.
static func evidence_fits(evidence: Variant) -> bool:
	if typeof(evidence) != TYPE_DICTIONARY:
		return false
	var encoded := _Json.encode(evidence)
	return encoded["ok"] and String(encoded["value"]).to_utf8_buffer().size() <= MAX_EVIDENCE_BYTES
