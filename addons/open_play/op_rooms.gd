extends RefCounted
## Rooms of serverless room matches: list, create, join, leave, kick, finish, close, and the host's heartbeat.
##
## A room match runs without a game server. One player creates a room and becomes its **host**: the host's
## game runs the match. The others find the room in a list and join. The match itself travels over the two
## relay scenes of the room (see `OpRelay`); these calls are the room's life cycle around it, made with the
## player's session on the `match` plugin (`match.room.*`).
##
## [codeblock]
## var rooms := OpenPlay.rooms
## var page = await rooms.list()                       # a guest looks for a room
## var joined = await rooms.join(page.value["rooms"][0]["roomId"])
##
## var created = await rooms.create({"name": "Friends", "map": "dust", "mode": "five_v_five", "bots": 2})   # the host
## var room = OpenPlay.relay_room()
## await room.join_room(created.value["hostSceneId"], created.value["guestSceneId"], OpenPlay.session.player_id, PackedStringArray([OpenPlay.session.player_id]))
## rooms.start_heartbeat(created.value["roomId"], func(): return OpMatchEnums.RoomPhase.LIVE, room.active_seats, room)
## # ... play ..., then:
## await rooms.finish(created.value["roomId"], {"outcome": OpMatchEnums.MatchOutcome.TEAM0_WIN, "duration_ms": 612000, "teams": teams, "players": players})
## [/codeblock]
##
## Every network method is a coroutine (use `await`) and returns an `OpResult` whose value is the answer
## dictionary; 64-bit integers in answers are `int`. A command that loses its answer has the error kind
## `UNKNOWN_OUTCOME` and is safe to repeat (it carries an idempotency key), like every plugin command.
##
## **The heartbeat.** The host must call `match.room.heartbeat` every 5 seconds: a room whose host is silent
## for 30 seconds is closed and everybody leaves it (the match ends without a result). [method start_heartbeat]
## does it; the answer lists who holds a seat and is handed to the relay room. [method tick] runs the timer
## (the `OpenPlay` autoload calls it every frame). Open Play allows 30 beats a minute: the regular beat is 12,
## and [method heartbeat_now] adds at most one extra beat every 3 seconds, so it can be called as often as the
## game likes. The beat also tells Open Play which seat revision (`seenSeatRev`) the host has seen, so a guest
## who joined after the host's last answer is never dropped by a seat list that could not know it yet.
##
## **The guest's seat watch.** The host drops a guest from the seats when the relay says it went silent, and
## nothing tells the guest. [method start_seat_watch] looks at the room every 10 seconds (a cheap query) and
## emits [signal seat_lost] when the player no longer holds a seat and [signal room_lost] when the room is
## gone; the game then joins again (calling [method join] for a seat the player still holds is safe) or
## leaves.
##
## **Local checks.** Arguments that can never be right (a name over 32 characters, ten bots, a result with
## three teams) are refused before the network with an error of kind `CONTRACT`; Open Play checks the rest.
##
## **Versions and parties.** Give the version label of your game as `build` to [method list], [method create],
## [method join] and [method quick_join], and players of two versions never meet. A party enters a room together
## when its leader passes `withParty`; the members see the room in the player state (`roomId`), read it with
## [method get_room] and join its scenes. The party stays together when the room is over.
##
## The reasons Open Play refuses a room call with (`error.reason`, `error.is_rejection("...")`) include
## `room_not_found`, `room_full`, `rooms_full`, `room_closed`, `wrong_password`, `password_rate_limited`,
## `room_create_rate_limited`, `in_room`, `in_party`, `in_queue`, `not_host`, `not_seated`,
## `result_roster_mismatch`, `duration_too_long`, `room_mode_unknown`, `room_map_unknown`,
## `competitive_banned` (a player under a competitive ban can neither create nor join a room),
## `room_build_mismatch`, `no_open_room`, `not_party_leader` and `party_member_ineligible`. Creating a room
## in an environment where the `relay` plugin is off fails with the reason `relay_unavailable`.

const _Plugins = preload("op_plugins.gd")
const _Messages = preload("op_match_messages.gd")
const _Enums = preload("op_match_enums.gd")
const _Result = preload("op_result.gd")
const _Error = preload("op_error.gd")
const _Json = preload("op_json.gd")
const _Ids = preload("op_ids.gd")
const _Clock = preload("op_clock.gd")

## Time between two heartbeats of the host, in milliseconds.
const HEARTBEAT_INTERVAL_MS := 5000
## Shortest time between two extra beats (`heartbeat_now`), in milliseconds. With the regular beat every 5 seconds
## (and every extra beat moving it to 5 seconds after itself) this keeps the host far inside the 30 beats a
## minute Open Play allows.
const HEARTBEAT_NOW_MIN_INTERVAL_MS := 3000
## Time between two looks of the seat watch, in milliseconds.
const SEAT_WATCH_INTERVAL_MS := 10000

## Refusals after which a heartbeat can never succeed again: the heartbeat stops by itself.
const _GONE_REASONS := ["room_closed", "room_not_found", "not_host"]
## Refusals of a seat look that say the room itself is gone.
const _ROOM_GONE_REASONS := ["room_closed", "room_not_found"]
## The options `create` knows.
const _CREATE_OPTIONS := ["name", "map", "mode", "bots", "botDifficulty", "password", "build", "withParty"]
const _LIST_FILTERS := ["build", "mode", "map", "freeSeats", "withoutPassword"]
const _JOIN_OPTIONS := ["build", "withParty"]
const _QUICK_JOIN_OPTIONS := ["mode", "map", "build", "withParty"]
## The highest `freeSeats` filter (the largest room has this many seats).
const _MAX_FREE_SEATS := 10
## Rooms whose seat revision is remembered (the room of the running heartbeat is never forgotten).
const _MAX_REMEMBERED_ROOMS := 8

## Emitted when the list of seats in a heartbeat answer differs from the previous one (and for the first
## answer). The `join` and `get_room` answers about the room the heartbeat runs for count as well (see
## [method get_room]). [param seats] holds the entries of the answer (`{playerId, displayName, ...}`).
signal seats_changed(seats: Array)
## Emitted when a heartbeat could not be sent or was refused. A heartbeat that fails for a reason that
## cannot go away (`room_closed`, `room_not_found`, `not_host`) also stops. [param error] is an `OpError`.
signal heartbeat_failed(error: RefCounted)
## Emitted once when the seat watch found that the player no longer holds a seat in the room (the host dropped
## it, or the server said `not_seated`). The watch has stopped: join again with [method join] (safe for a seat
## the player still holds) and call [method start_seat_watch] again, or leave.
signal seat_lost(room_id: String)
## Emitted once when the seat watch found that the room is gone (`room_closed`, `room_not_found`, or an answer
## that says the room is closed). [param reason] is that reason. The watch has stopped.
signal room_lost(room_id: String, reason: String)

## True while the heartbeat runs.
var heartbeating := false
## The id of the room the heartbeat is for, or empty.
var heartbeat_room_id := ""
## The seats of the latest heartbeat answer (the entries as the server sent them).
var seats: Array = []
## True while the guest's seat watch runs.
var watching_seat := false
## The id of the room the seat watch is for, or empty.
var seat_watch_room_id := ""
## The seat revision (`seatRev`) of the latest seat-bearing answer about the room of the running heartbeat
## (heartbeat, `join` or `get_room`), or -1 when there is none yet. The next beat reports it as `seenSeatRev`.
var seat_rev: int:
	get:
		return int(_seat_revs.get(heartbeat_room_id, -1))

var _plugins: _Plugins = null
var _clock: _Clock = null
var _phase_provider: Callable = Callable()
var _seats_provider: Callable = Callable()
var _relay: RefCounted = null
var _next_beat_ms := 0
var _beat_in_flight := false
var _beat_epoch := 0
var _hold := 0
var _seen_ids: Variant = null
var _last_forced_ms := -1
var _rate_limited := false
var _seat_revs := {}
var _player_id_source: Callable = Callable()
var _watch_player_id := ""
var _next_watch_ms := 0
var _watch_in_flight := false
var _watch_epoch := 0


## [param plugins] is the plugin client of the signed-in player, [param clock] provides the time.
## [param player_id_source] optionally returns the id of the signed-in player (the `OpenPlay` autoload passes
## one): the seat watch needs it to tell that the player's seat is missing from an answer.
func _init(plugins: _Plugins, clock: _Clock = null, player_id_source: Callable = Callable()) -> void:
	_plugins = plugins
	_clock = clock if clock != null else _Clock.new()
	_player_id_source = player_id_source


# --- The room calls ----------------------------------------------------------------------


## Lists the open rooms, newest first, at most 20 per page. Coroutine.
##
## [param before] is the cursor of the previous page: the `nextBefore` of its answer (an `int`, or its decimal
## text). Leave it empty for the first page. The answer is `{rooms, nextBefore?}`; `nextBefore` is missing on the
## last page. A room entry names the room (`roomId`), its `name`, `map`, `mode`, the seats taken and the
## capacity, the bots, whether a password is needed and the host. Rooms whose host has been quiet for 15
## seconds are not listed.
##
## [param filters] narrows the list; every key is optional: `build` (the version label of the game), `mode` and
## `map` (keys), `freeSeats` (1 to 10: at least this many free seats) and `withoutPassword` (`true`: open rooms
## only). A room that was created with a build label is only listed when the same label is given here, and without
## `build` only rooms without a label are listed. Any other key is refused (`unknown_option`).
func list(before: Variant = "", filters: Dictionary = {}) -> RefCounted:
	if typeof(before) == TYPE_STRING and not String(before).is_empty() and not _Json.parse_i64_text(before)["ok"]:
		return _local("room_list", "invalid_cursor")
	if before != null and typeof(before) != TYPE_STRING and typeof(before) != TYPE_INT:
		return _local("room_list", "invalid_cursor")
	var problem := _choice_problem(filters, _LIST_FILTERS)
	if not problem.is_empty():
		return _local("room_list", problem)
	return await _call(_Messages.Msg.ROOM_LIST, _Messages.room_list(before, filters))


## Creates a room; the player becomes its host. Coroutine.
##
## [param options]: `name` (1 to 32 characters, required), `map` and `mode` (keys from the plugin's `rooms`
## settings: a lower-case letter, then letters, digits or `_`, at most 32 characters; required), `bots` (0 to 9,
## default 0), `botDifficulty` (an `OpMatchEnums.BotDifficulty`, or its wire text; default `MEDIUM`) and
## `password` (4 to 32 characters; leave it out for an open room), `build` (the version label of the game, at most
## 40 letters, digits, `.`, `_` or `-`: only players who send the same label see and enter the room) and `withParty`
## (`true`: the leader's whole party is seated with them, or nobody is). Any other key is refused (`unknown_option`).
##
## The answer is `{roomId, hostSceneId, guestSceneId}`: join both scenes with `OpRelay.join_room()` and start
## [method start_heartbeat] right away, or the room is closed after 30 seconds. A player can be in one room at a
## time; a room needs the `relay` plugin to be on in the environment (`relay_unavailable` otherwise).
func create(options: Dictionary) -> RefCounted:
	for key in options:
		if not _CREATE_OPTIONS.has(key):
			return _local("room_create", "unknown_option")
	var room_name: Variant = options.get("name")
	if typeof(room_name) != TYPE_STRING or not _is_room_name(room_name):
		return _local("room_create", "invalid_room_name")
	var map: Variant = options.get("map")
	if typeof(map) != TYPE_STRING or not _Ids.is_wire_key(map):
		return _local("room_create", "invalid_map")
	var mode: Variant = options.get("mode")
	if typeof(mode) != TYPE_STRING or not _Ids.is_wire_key(mode):
		return _local("room_create", "invalid_mode")
	var bots: Variant = options.get("bots", 0)
	if typeof(bots) != TYPE_INT or bots < 0 or bots > _Messages.MAX_ROOM_BOTS:
		return _local("room_create", "invalid_bots")
	var difficulty := _difficulty_of(options.get("botDifficulty", _Enums.BotDifficulty.MEDIUM))
	if difficulty < 0:
		return _local("room_create", "invalid_bot_difficulty")
	var password: Variant = options.get("password", "")
	if not _is_password(password):
		return _local("room_create", "invalid_password")
	var problem := _choice_problem(options, _CREATE_OPTIONS)
	if not problem.is_empty():
		return _local("room_create", problem)
	var result: RefCounted = await _call(_Messages.Msg.ROOM_CREATE, _Messages.room_create(room_name, map, mode, bots, difficulty, password, options.get("build", ""), options.get("withParty", false)))
	if not result.ok and result.error.code == _Error.Code.SCENE_TARGET_UNAVAILABLE:
		result.error.reason = "relay_unavailable"
	return result


## Takes a seat in a room. Coroutine.
##
## [param password] is needed for a room that has one. The answer is `{hostSceneId, guestSceneId, hostPlayerId,
## seats, seatRev}`: pass them to `OpRelay.join_room()`. Joining a room the player already holds a seat in succeeds
## again with the same answer (a player that dropped out and came back, or one the host dropped: see
## [signal seat_lost]).
##
## [param options] may hold `build` (the version label of the game; `room_build_mismatch` when the room has another
## one) and `withParty` (`true`: the leader's whole party is seated, or nobody is; call it again with the same room
## to seat a member who came later). Any other key is refused (`unknown_option`).
func join(room_id: String, password: String = "", options: Dictionary = {}) -> RefCounted:
	if not _Ids.is_uuid(room_id):
		return _local("room_join", "invalid_room_id")
	if not _is_password(password):
		return _local("room_join", "invalid_password")
	var problem := _choice_problem(options, _JOIN_OPTIONS)
	if not problem.is_empty():
		return _local("room_join", problem)
	var result: RefCounted = await _call(_Messages.Msg.ROOM_JOIN, _Messages.room_join(room_id, password, options.get("build", ""), options.get("withParty", false)))
	if result.ok:
		_note_answer(room_id, result.value)
	return result


## Takes a seat in a room Open Play picks: the fullest one that fits. Coroutine.
##
## [param options]: `mode` and `map` (keys), `build` and `withParty` as in [method join]; all optional. Rooms with a
## password are never picked. The answer is the answer of [method join] plus `roomId`. When no room fits it fails
## with the reason `no_open_room`: create one, or use [method quick_join_or_create].
func quick_join(options: Dictionary = {}) -> RefCounted:
	var problem := _choice_problem(options, _QUICK_JOIN_OPTIONS)
	if not problem.is_empty():
		return _local("room_quick_join", problem)
	var result: RefCounted = await _call(_Messages.Msg.ROOM_QUICK_JOIN, _Messages.room_quick_join(options))
	if result.ok:
		_note_answer(String(result.value.get("roomId", "")), result.value)
	return result


## Quick play in one call: [method quick_join], and [method create] when no room fits. Coroutine.
##
## [param options] are the options of [method create]; its `mode`, `map`, `build` and `withParty` also pick the room
## to join. An answer without `hostPlayerId` means the player created the room and is its host: start the heartbeat.
func quick_join_or_create(options: Dictionary) -> RefCounted:
	var choice := {}
	for key in _QUICK_JOIN_OPTIONS:
		if options.has(key):
			choice[key] = options[key]
	var joined: RefCounted = await quick_join(choice)
	if joined.ok or joined.error.reason != "no_open_room":
		return joined
	return await create(options)


## Gives up the player's seat. The host leaving closes the room, like [method close]. Coroutine.
func leave(room_id: String) -> RefCounted:
	if not _Ids.is_uuid(room_id):
		return _local("room_leave", "invalid_room_id")
	if watching_seat and seat_watch_room_id == room_id.to_lower():
		stop_seat_watch()
	return await _call_for_room(room_id, _Messages.Msg.ROOM_LEAVE, _Messages.room_leave(room_id))


## Reads one room (for a player who holds a seat in it). Coroutine.
##
## The answer is `{room, hostSceneId, guestSceneId, seats, seatRev}`. When the host reads the room its heartbeat
## runs for, the seats of the answer are handed to the relay room like those of a beat answer (the next beat
## reports the revision it saw).
func get_room(room_id: String) -> RefCounted:
	if not _Ids.is_uuid(room_id):
		return _local("room_get", "invalid_room_id")
	var result: RefCounted = await _call(_Messages.Msg.ROOM_GET, _Messages.room_get(room_id))
	if result.ok:
		_note_answer(room_id, result.value)
	return result


## Removes a player from the room (host only). Coroutine.
func kick(room_id: String, player_id: String) -> RefCounted:
	if not _Ids.is_uuid(room_id):
		return _local("room_kick", "invalid_room_id")
	if not _Ids.is_uuid(player_id):
		return _local("room_kick", "invalid_player_id")
	return await _call(_Messages.Msg.ROOM_KICK, _Messages.room_kick(room_id, player_id))


## Reports the result of the match (host only) and ends the room. Coroutine.
##
## [param result] is a dictionary: `outcome` (an `OpMatchEnums.MatchOutcome`), `duration_ms` (an `int`, 0 to 24
## hours), `teams` (exactly two `OpMatchMessages.team_score()` entries) and `players` (one
## `OpMatchMessages.player_report()` per player in the room at this moment; at least one). A result that cannot be
## right is refused locally with `invalid_result`; Open Play checks the players against the seats of the room (a
## player who left or was kicked does not belong in it) and the duration against the longest match of the mode.
##
## The result is trusted as the host gives it: rating, history and rewards are written from it. It is accepted
## once per room; sending the same result again is safe. On success the heartbeat stops (the room is over); the
## relay scenes stay open for another 30 seconds so everybody can see the final score. A result that did not get
## through leaves the room alive: send it again.
func finish(room_id: String, result: Dictionary) -> RefCounted:
	if not _Ids.is_uuid(room_id):
		return _local("room_finish", "invalid_room_id")
	var outcome: Variant = result.get("outcome")
	var duration_ms: Variant = result.get("duration_ms")
	var teams: Variant = result.get("teams")
	var players: Variant = result.get("players")
	if typeof(outcome) != TYPE_INT or typeof(duration_ms) != TYPE_INT or not (teams is Array) or not (players is Array):
		return _local("room_finish", "invalid_result")
	if not _Messages.room_result_is_plausible(outcome, duration_ms, teams, players):
		return _local("room_finish", "invalid_result")
	return await _call_for_room(room_id, _Messages.Msg.ROOM_FINISH, _Messages.room_finish(room_id, outcome, duration_ms, teams, players))


## Closes the room without a result (host only). Coroutine.
##
## The heartbeat stops on success. The relay scenes close after 30 seconds.
func close(room_id: String) -> RefCounted:
	if not _Ids.is_uuid(room_id):
		return _local("room_close", "invalid_room_id")
	return await _call_for_room(room_id, _Messages.Msg.ROOM_CLOSE, _Messages.room_close(room_id))


# --- The heartbeat -----------------------------------------------------------------------


## Starts the host's heartbeat: one `match.room.heartbeat` right away, then every 5 seconds.
##
## [param phase_provider] is called at each beat and returns the phase of the match: `OpMatchEnums.RoomPhase.LOBBY`
## or `LIVE` (anything else is not sent and reported through `heartbeat_failed`). [param seats_provider] returns the
## player ids the host still sees in the room (an array of UUID text): the heartbeat can only remove seats,
## never add one, so list every guest you want to keep. Leave it empty when [param relay] is given: the beat then
## sends `relay.active_seats()`, the seats minus the peers that went silent. The beat's answer lists who
## holds a seat now: it is handed to `relay.set_seats()` and reported through [signal seats_changed].
##
## When the relay room was lost (`OpRelay.has_room()` is false) the beat sends the seats of the last answer
## instead of the empty list the relay room would give, so a host whose relay scenes are gone does not drop
## every guest while it closes the room (call [method close], or [method stop_heartbeat]).
##
## Starting again replaces a running heartbeat. A call that cannot work (a room id that is not a UUID, no phase
## provider, no source of seats) starts nothing and is reported through `heartbeat_failed`.
func start_heartbeat(room_id: String, phase_provider: Callable, seats_provider: Callable = Callable(), relay: RefCounted = null) -> void:
	stop_heartbeat()
	var problem := ""
	if not _Ids.is_uuid(room_id):
		problem = "invalid_room_id"
	elif not phase_provider.is_valid():
		problem = "invalid_argument"
	elif not seats_provider.is_valid() and (relay == null or not relay.has_method("active_seats")):
		problem = "invalid_argument"
	if not problem.is_empty():
		heartbeat_failed.emit(_Error.local(_Error.Kind.CONTRACT, "room_heartbeat", problem))
		return
	heartbeat_room_id = room_id.to_lower()
	_phase_provider = phase_provider
	_seats_provider = seats_provider
	_relay = relay
	heartbeating = true
	_next_beat_ms = _clock.ticks_ms()


## Stops the heartbeat (the room closes by itself when the host stays quiet for 30 seconds).
func stop_heartbeat() -> void:
	heartbeating = false
	heartbeat_room_id = ""
	_phase_provider = Callable()
	_seats_provider = Callable()
	_relay = null
	_beat_epoch += 1
	_beat_in_flight = false
	_seen_ids = null
	_last_forced_ms = -1
	_rate_limited = false
	seats = []


## Sends an extra heartbeat now instead of waiting for the next one. Coroutine.
##
## Use it when something changed that the room should know at once: the match went live, or a guest that has
## just joined published before the host knew its seat (`OpRelay.unseated_input`). The call is **coalesced**
## to protect the 30 beats a minute Open Play allows: at most one extra beat goes out every 3 seconds, none
## while a beat is on its way, and none after the server answered 429 until the next regular beat was sent.
## Calling it for every `unseated_input` is therefore safe; a call that is not sent returns a local `STATE`
## error and the regular beat (every 5 seconds, counted from an extra beat) carries the news a moment later.
##
## Returns the answer; fails with `not_heartbeating`, `heartbeat_in_flight` (one is on its way), `room_busy`
## (the room is being closed), `heartbeat_throttled` (an extra beat went out less than 3 seconds ago) or
## `heartbeat_backing_off` (the latest beat was answered with 429).
func heartbeat_now() -> RefCounted:
	if not heartbeating:
		return _local("room_heartbeat", "not_heartbeating", _Error.Kind.STATE)
	if _beat_in_flight:
		return _local("room_heartbeat", "heartbeat_in_flight", _Error.Kind.STATE)
	if _hold > 0:
		return _local("room_heartbeat", "room_busy", _Error.Kind.STATE)
	if _rate_limited:
		return _local("room_heartbeat", "heartbeat_backing_off", _Error.Kind.STATE)
	var now := _clock.ticks_ms()
	if _last_forced_ms >= 0 and now - _last_forced_ms < HEARTBEAT_NOW_MIN_INTERVAL_MS:
		return _local("room_heartbeat", "heartbeat_throttled", _Error.Kind.STATE)
	var epoch := _beat_epoch
	_beat_in_flight = true
	_last_forced_ms = now
	_next_beat_ms = now + HEARTBEAT_INTERVAL_MS
	var result: RefCounted = await _beat()
	if epoch == _beat_epoch:
		_beat_in_flight = false
	return result


## Drives the heartbeat timer. Call it every frame.
##
## [param now_ms] is the monotonic time in milliseconds from the same clock the helper was created with
## (`Time.get_ticks_msec()` by default; the `OpenPlay` autoload passes it).
func tick(now_ms: int) -> void:
	if heartbeating and _hold == 0 and not _beat_in_flight and now_ms >= _next_beat_ms:
		_next_beat_ms = now_ms + HEARTBEAT_INTERVAL_MS
		_beat_in_background()
	if watching_seat and not _watch_in_flight and now_ms >= _next_watch_ms:
		_next_watch_ms = now_ms + SEAT_WATCH_INTERVAL_MS
		_look_at_seat()


func _beat_in_background() -> void:
	var epoch := _beat_epoch
	_beat_in_flight = true
	# A regular beat is the retry of a beat the server pushed back on: extra beats are allowed again once it is sent.
	_rate_limited = false
	await _beat()
	if epoch == _beat_epoch:
		_beat_in_flight = false


func _beat() -> RefCounted:
	var epoch := _beat_epoch
	var room := heartbeat_room_id
	var phase: Variant = _phase_provider.call() if _phase_provider.is_valid() else null
	if typeof(phase) != TYPE_INT or (phase != _Enums.RoomPhase.LOBBY and phase != _Enums.RoomPhase.LIVE):
		var invalid := _Error.local(_Error.Kind.CONTRACT, "room_heartbeat", "invalid_phase")
		heartbeat_failed.emit(invalid)
		return _Result.failure(invalid)
	var payload := _Messages.room_heartbeat(room, phase, _seat_ids(), _seat_revs.get(room))
	var result: RefCounted = await _call(_Messages.Msg.ROOM_HEARTBEAT, payload, {"max_retries": 0})
	if epoch != _beat_epoch:
		return result
	if not result.ok:
		if result.error.is_rate_limited():
			# The server pushed back: no extra beat until the next regular one, which is already scheduled.
			_rate_limited = true
		heartbeat_failed.emit(result.error)
		if _is_gone(result.error):
			stop_heartbeat()
		return result
	if _accept_answer(room, result.value):
		_apply_seats(result.value)
	return result


## The ids the host reports: from the seat provider, from the relay room, or (when the relay room was lost) from
## the latest answer of Open Play.
func _seat_ids() -> Array:
	var raw: Variant = null
	if _seats_provider.is_valid():
		raw = _seats_provider.call()
	elif _relay != null and _relay.has_method("active_seats"):
		if _relay.has_method("has_room") and not _relay.has_room():
			raw = seat_ids(seats)
		else:
			raw = _relay.active_seats()
	var ids := []
	if raw is Array or raw is PackedStringArray:
		for item in raw:
			if typeof(item) == TYPE_STRING and _Ids.is_uuid(item):
				var id := String(item).to_lower()
				if not ids.has(id):
					ids.append(id)
	return ids


## Remembers the seat revision (`seatRev`) of an answer about [param room_id] and says whether the answer is
## current. An answer whose revision is lower than one already seen for the room is stale (answers can overtake
## each other) and must neither lower the revision nor replace the seats. An answer without a revision (an older
## Open Play) is accepted and changes nothing.
func _accept_answer(room_id: String, answer: Dictionary) -> bool:
	var rev: Variant = answer.get("seatRev")
	if typeof(rev) != TYPE_INT or rev < 0:
		return true
	var key := room_id.to_lower()
	var known: Variant = _seat_revs.get(key)
	if known != null and rev < known:
		return false
	if known == null and _seat_revs.size() >= _MAX_REMEMBERED_ROOMS:
		for old_key in _seat_revs.keys():
			if old_key != heartbeat_room_id:
				_seat_revs.erase(old_key)
				break
	_seat_revs[key] = rev
	return true


## An answer of `join` or `get_room`: its revision counts, and for the room of the running heartbeat its seats
## are what the relay room is told (the next beat reports the revision as seen, so it must also know the seats).
func _note_answer(room_id: String, answer: Dictionary) -> void:
	if _accept_answer(room_id, answer) and heartbeating and heartbeat_room_id == room_id.to_lower():
		_apply_seats(answer)


## Hands the seats of an answer to the relay room and announces a change.
func _apply_seats(answer: Dictionary) -> void:
	var raw: Variant = answer.get("seats")
	if not (raw is Array):
		return
	var entries := []
	for item in raw:
		if not _seat_id_of(item).is_empty():
			entries.append(item)
	var ids := seat_ids(entries)
	if _relay != null and _relay.has_method("set_seats"):
		_relay.set_seats(ids)
	var sorted_ids := Array(ids)
	sorted_ids.sort()
	var changed: bool = _seen_ids == null or sorted_ids != _seen_ids
	_seen_ids = sorted_ids
	seats = entries
	if changed:
		seats_changed.emit(entries)


## The player ids in the `seats` of an answer (`join`, `get_room`, a heartbeat), lower case.
##
## [param entries] is the `seats` array: each entry is a dictionary with a `playerId` (or the id as plain text).
## Entries without a valid id are skipped. Use it to tell `OpRelay.join_room()` who holds a seat.
static func seat_ids(entries: Variant) -> PackedStringArray:
	var ids := PackedStringArray()
	if entries is Array:
		for item in entries:
			var id := _seat_id_of(item)
			if not id.is_empty() and not ids.has(id):
				ids.append(id)
	return ids


static func _seat_id_of(item: Variant) -> String:
	var candidate: Variant = item
	if item is Dictionary:
		candidate = item.get("playerId")
	if typeof(candidate) == TYPE_STRING and _Ids.is_uuid(candidate):
		return String(candidate).to_lower()
	return ""


# --- The guest's seat watch ---------------------------------------------------------------


## Starts watching the player's seat in a room: every 10 seconds one `match.room.get` query (cheap, no
## idempotency key). Returns `true` when the watch started, `false` for an id that is not a UUID.
##
## It emits [signal seat_lost] when the answer says the player no longer holds a seat (a `not_seated` refusal, or
## the player is missing from `seats`) and [signal room_lost] when the room is gone (`room_closed`,
## `room_not_found`, or a room that is closed). Either one stops the watch (one report per watch); a look that
## fails for any other reason (the network, a 5xx, a 429) is simply made again 10 seconds later.
##
## [param player_id] is the player whose seat to look for; leave it empty to use the signed-in player (the
## `OpenPlay` autoload knows it). Without a known player only the server's own `not_seated` counts.
##
## Starting again replaces a running watch. [method leave] of the watched room stops it. The first look is one
## interval after the start, so call it right after [method join] succeeded.
func start_seat_watch(room_id: String, player_id: String = "") -> bool:
	stop_seat_watch()
	var me := player_id.to_lower()
	if not _Ids.is_uuid(room_id) or (not me.is_empty() and not _Ids.is_uuid(me)):
		return false
	seat_watch_room_id = room_id.to_lower()
	_watch_player_id = me
	watching_seat = true
	_next_watch_ms = _clock.ticks_ms() + SEAT_WATCH_INTERVAL_MS
	return true


## Stops the seat watch. An answer that is on its way is ignored.
func stop_seat_watch() -> void:
	watching_seat = false
	seat_watch_room_id = ""
	_watch_player_id = ""
	_watch_epoch += 1
	_watch_in_flight = false


func _look_at_seat() -> void:
	var epoch := _watch_epoch
	var room := seat_watch_room_id
	_watch_in_flight = true
	var result: RefCounted = await _call(_Messages.Msg.ROOM_GET, _Messages.room_get(room), {"max_retries": 0})
	if epoch != _watch_epoch:
		return
	_watch_in_flight = false
	_judge_seat(room, result)


## Decides what an answer of the seat watch means for the player.
func _judge_seat(room_id: String, result: RefCounted) -> void:
	if not result.ok:
		var error: RefCounted = result.error
		if error.is_rejection("not_seated"):
			_report_seat_lost(room_id)
		elif error.code == _Error.Code.UNPROCESSABLE and _ROOM_GONE_REASONS.has(error.reason):
			_report_room_lost(room_id, error.reason)
		return
	var answer: Dictionary = result.value
	var summary: Variant = answer.get("room")
	if summary is Dictionary:
		var phase := _Enums.from_wire(_Enums.RoomPhase, summary.get("phase"), -1)
		if phase == _Enums.RoomPhase.CLOSED or phase == _Enums.RoomPhase.FINISHED:
			_report_room_lost(room_id, "room_closed")
			return
	var entries: Variant = answer.get("seats")
	var me := _watched_player()
	if entries is Array and not me.is_empty() and not seat_ids(entries).has(me):
		_report_seat_lost(room_id)


## The player whose seat is watched: the one given to [method start_seat_watch] or the signed-in player.
func _watched_player() -> String:
	if not _watch_player_id.is_empty():
		return _watch_player_id
	if _player_id_source.is_valid():
		var source: Variant = _player_id_source.call()
		if typeof(source) == TYPE_STRING and _Ids.is_uuid(source):
			return String(source).to_lower()
	return ""


func _report_seat_lost(room_id: String) -> void:
	stop_seat_watch()
	seat_lost.emit(room_id)


func _report_room_lost(room_id: String, reason: String) -> void:
	stop_seat_watch()
	room_lost.emit(room_id, reason)


# --- Helpers ----------------------------------------------------------------------------


## A call about the room the heartbeat keeps alive: no beat is started while it is on its way, and the
## heartbeat ends when it worked (or when the room turned out to be gone).
func _call_for_room(room_id: String, message: int, payload: Dictionary) -> RefCounted:
	var holding := heartbeating and heartbeat_room_id == room_id.to_lower()
	var epoch := _beat_epoch
	if holding:
		_hold += 1
	var result: RefCounted = await _call(message, payload)
	if holding:
		_hold -= 1
		if epoch == _beat_epoch and (result.ok or _is_gone(result.error)):
			stop_heartbeat()
	return result


func _call(message: int, payload: Dictionary, extra: Dictionary = {}) -> RefCounted:
	var options := {"i64_keys": _Messages.I64_KEYS}
	options.merge(extra)
	var id := _Messages.id_of(message)
	if _Messages.is_query(message):
		return await _plugins.query(_Messages.PLUGIN_ID, id, payload, options)
	return await _plugins.command(_Messages.PLUGIN_ID, id, payload, options)


static func _is_gone(error: RefCounted) -> bool:
	return error.code == _Error.Code.UNPROCESSABLE and _GONE_REASONS.has(error.reason)


static func _is_room_name(text: String) -> bool:
	if text.is_empty() or text.length() > _Messages.MAX_ROOM_NAME_CHARACTERS:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		if c < 0x20 or c == 0x7F:
			return false
	return true


## Why the shared room options are refused, or an empty text: an unknown key, a bad label, key, number or flag.
static func _choice_problem(options: Dictionary, known: Array) -> String:
	for key in options:
		if not known.has(key):
			return "unknown_option"
	if options.has("build") and (typeof(options["build"]) != TYPE_STRING or not _Ids.is_build_label(options["build"])):
		return "invalid_build"
	for key in ["mode", "map"]:
		if options.has(key) and (typeof(options[key]) != TYPE_STRING or not _Ids.is_wire_key(options[key])):
			return "invalid_" + key
	var seats: Variant = options.get("freeSeats", 1)
	if typeof(seats) != TYPE_INT or seats < 1 or seats > _MAX_FREE_SEATS:
		return "invalid_free_seats"
	for key in ["withoutPassword", "withParty"]:
		if typeof(options.get(key, false)) != TYPE_BOOL:
			return "invalid_option"
	return ""


static func _is_password(value: Variant) -> bool:
	if typeof(value) != TYPE_STRING:
		return false
	var text := String(value)
	return text.is_empty() or (text.length() >= _Messages.MIN_ROOM_PASSWORD_CHARACTERS and text.length() <= _Messages.MAX_ROOM_PASSWORD_CHARACTERS)


static func _difficulty_of(value: Variant) -> int:
	if typeof(value) == TYPE_INT and _Enums.BotDifficulty.values().has(value):
		return value
	if typeof(value) == TYPE_STRING:
		return _Enums.from_wire(_Enums.BotDifficulty, value, -1)
	return -1


static func _local(operation: String, reason: String, kind: int = _Error.Kind.CONTRACT) -> RefCounted:
	return _Result.failure(_Error.local(kind, operation, reason))
