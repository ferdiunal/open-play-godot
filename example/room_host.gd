extends Control
## Example host of a serverless room match: create a room, play over the relay, finish the match.
##
## No game server is involved. This player's game is the referee: it creates the room, publishes the state of
## the match, hears the inputs of the guests and finally reports the result. Run it against your own studio
## (the `match` and `relay` plugins must be on in the environment, and `match` needs a `rooms` mode and map):
##
##   godot --path . example/room_host.tscn -- \
##       --url=https://my-studio.open-play.tech/api \
##       --env=0192a3b4-0000-7000-8000-000000000001 \
##       [--name="Example room"] [--map=dust] [--mode=duel] [--bots=0] [--password=secret] \
##       [--seconds=20] [--op-profile=host] [--quit-after-finish]
##
## then start `example/room_guest.tscn` (with `--op-profile=guest`, so it signs in as another player). Both
## sides send a counter once a tenth of a second; the host adds up what it hears and, after `--seconds`, reports
## the result: the host's team wins when its counter is the larger one. A real game sends state about 30 times a
## second (see the Godot SDK guide for the recommended message format); the example sends 10 to stay readable.
##
## The heartbeat keeps the room alive (the SDK sends it every 5 seconds). A guest who publishes before the host
## knows its seat is reported by the relay room; the example asks for an extra beat then, which is safe because
## `heartbeat_now()` is coalesced (at most one extra beat every 3 seconds, none after a 429). When the relay
## scenes are lost for good the host can no longer run the match: it closes the room.
##
## Everything after the `--` is read by this script, not by the engine.

const OpJson := preload("res://addons/open_play/op_json.gd")
const OpMatchEnums := preload("res://addons/open_play/op_match_enums.gd")
const OpMatchMessages := preload("res://addons/open_play/op_match_messages.gd")

## Time between two state messages, in milliseconds.
const STATE_INTERVAL_MS := 100

var _log: RichTextLabel
var _args: Dictionary = {}
var _room_id := ""
var _relay: Variant = null
var _tick := 0
var _counters: Dictionary = {}
var _running := false
var _closing := false
var _finished := false
var _started_ms := 0
var _next_state_ms := 0


func _ready() -> void:
	_build_ui()
	_args = _read_arguments()
	var configured = OpenPlay.configure({
		"base_url": _args.get("url", ""),
		"environment_id": _args.get("env", ""),
	})
	if not configured.ok:
		_say("The SDK is not configured: " + configured.error.describe())
		_say("Pass --url=<API root> and --env=<environment id>.")
		return
	await _run()


func _run() -> void:
	var restored = await OpenPlay.session.restore()
	if not restored.ok or restored.value == null:
		var signed_in = await OpenPlay.session.sign_in_guest()
		if not signed_in.ok:
			_say("Sign-in failed: " + signed_in.error.describe())
			return
	var me: String = OpenPlay.session.player_id
	_say("Signed in as " + me)
	var options := {
		"name": _args.get("name", "Example room"),
		"map": _args.get("map", "dust"),
		"mode": _args.get("mode", "duel"),
		"bots": int(_args.get("bots", "0")),
	}
	if _args.has("password"):
		options["password"] = _args["password"]
	var created = await OpenPlay.rooms.create(options)
	if not created.ok:
		_say("Could not create the room: " + created.error.describe())
		if created.error.reason == "relay_unavailable":
			_say("The relay plugin is not enabled in this environment.")
		return
	_room_id = created.value["roomId"]
	_say("Room %s created. Waiting for guests." % _room_id)

	_relay = OpenPlay.relay_room()
	_relay.guest_input.connect(_on_guest_input)
	_relay.peer_silent.connect(_on_peer_silent)
	# A guest published before this host knew its seat: ask for an extra beat. The SDK coalesces these calls.
	_relay.unseated_input.connect(func(_player_id: String) -> void: OpenPlay.rooms.heartbeat_now())
	_relay.room_lost.connect(_on_relay_lost)
	var joined = await _relay.join_room(created.value["hostSceneId"], created.value["guestSceneId"], me, PackedStringArray([me]))
	if not joined.ok:
		_say("Could not join the room's scenes: " + joined.error.describe())
		await OpenPlay.rooms.close(_room_id)
		return
	OpenPlay.rooms.seats_changed.connect(func(seats: Array) -> void: _say("Seats now: %d" % seats.size()))
	OpenPlay.rooms.heartbeat_failed.connect(func(error: Variant) -> void: _say("Heartbeat failed: " + error.describe()))
	# The heartbeat keeps the room alive and tells us who holds a seat; the relay room gets the answer.
	OpenPlay.rooms.start_heartbeat(_room_id, _phase, _relay.active_seats, _relay)
	_started_ms = Time.get_ticks_msec()
	_running = true


## `LOBBY` until a guest has sent something, then `LIVE`.
func _phase() -> int:
	return OpMatchEnums.RoomPhase.LIVE if not _counters.is_empty() else OpMatchEnums.RoomPhase.LOBBY


func _process(_delta: float) -> void:
	if not _running:
		return
	var now := Time.get_ticks_msec()
	if now - _started_ms >= int(float(_args.get("seconds", "20")) * 1000.0):
		_running = false
		_finish()
		return
	if now >= _next_state_ms:
		_next_state_ms = now + STATE_INTERVAL_MS
		_publish_state(false)


## Publishes the state of the match: the tick and the counter of every guest. Even when nothing changed the host
## must publish at least once a second: silence is how the relay tells that somebody is gone.
func _publish_state(finished: bool) -> void:
	_tick += 1
	var body: String = OpJson.encode({"tick": _tick, "players": _counters, "finished": finished})["value"]
	if not _relay.publish_state(body):
		push_warning("A state was dropped: " + _relay.last_error.describe())


func _on_guest_input(player_id: String, body: String) -> void:
	var parsed := OpJson.parse(body)
	if not parsed["ok"] or not (parsed["value"] is Dictionary) or typeof(parsed["value"].get("count")) != TYPE_INT:
		return
	if not _counters.has(player_id):
		_say("Guest %s joined the match." % player_id)
	_counters[player_id] = parsed["value"]["count"]


## The relay scenes are gone for good: this host cannot publish state or hear inputs any more. Keeping the room
## alive with a seat list it can no longer know would only keep the guests waiting for a match nobody plays, so
## the room is closed (the heartbeat stops with it).
func _on_relay_lost(reason: String) -> void:
	_say("The relay scenes were lost: " + reason)
	if _closing or _finished or _room_id.is_empty():
		return
	_closing = true
	_running = false
	var closed = await OpenPlay.rooms.close(_room_id)
	OpenPlay.rooms.stop_heartbeat()
	if closed.ok:
		_say("Room closed.")
	else:
		_say("Could not close the room: %s (it closes by itself after 30 seconds without a heartbeat)." % closed.error.describe())


func _on_peer_silent(player_id: String) -> void:
	# The relay has no leave event: a guest that said nothing for 6 seconds is gone. The next heartbeat leaves it out of the seats.
	_say("Guest %s went silent." % player_id)
	_counters.erase(player_id)


func _finish() -> void:
	var me: String = OpenPlay.session.player_id
	# Refresh the seats once more (an extra beat can be refused as too soon: the seats of the last answer are used then).
	await OpenPlay.rooms.heartbeat_now()
	if _closing:
		return
	var host_score := _tick
	var guest_score := 0
	var players := [OpMatchMessages.player_report(me, 0, host_score, 0, 0, host_score)]
	# The result names exactly the players in the room now: the host and every guest it still hears.
	for id in _relay.active_seats():
		if id == me:
			continue
		var count: int = int(_counters.get(id, 0))
		guest_score += count
		players.append(OpMatchMessages.player_report(id, 1, count, 0, 0, count))
	var outcome := OpMatchEnums.MatchOutcome.TEAM0_WIN if host_score >= guest_score else OpMatchEnums.MatchOutcome.TEAM1_WIN
	var finished = await OpenPlay.rooms.finish(_room_id, {
		"outcome": outcome,
		"duration_ms": Time.get_ticks_msec() - _started_ms,
		"teams": [OpMatchMessages.team_score(0, host_score), OpMatchMessages.team_score(1, guest_score)],
		"players": players,
	})
	if not finished.ok:
		_say("Could not report the result: " + finished.error.describe())
		return
	_finished = true
	_say("The match is over (%d : %d). Rating, history and rewards are written by Open Play." % [host_score, guest_score])
	# The scenes stay open for a few seconds after the result: let the guests see that it is over.
	_publish_state(true)
	await get_tree().create_timer(1.0).timeout
	_relay.leave()
	if _args.has("quit-after-finish"):
		get_tree().quit()


func _build_ui() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	var column := VBoxContainer.new()
	column.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(column)
	_log = RichTextLabel.new()
	_log.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_log.scroll_following = true
	column.add_child(_log)
	var close := Button.new()
	close.text = "Close the room"
	close.pressed.connect(func() -> void:
		_running = false
		var result = await OpenPlay.rooms.close(_room_id)
		_say("Room closed." if result.ok else "Could not close: " + result.error.describe())
		if _relay != null:
			_relay.leave())
	column.add_child(close)


func _say(message: String) -> void:
	print(message)
	if _log != null:
		_log.append_text(message + "\n")


func _read_arguments() -> Dictionary:
	var result := {}
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--"):
			var parts := argument.substr(2).split("=", true, 1)
			result[parts[0]] = parts[1] if parts.size() > 1 else true
	return result
