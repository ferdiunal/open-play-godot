extends Control
## Example guest of a serverless room match: find a room in the list, join it, play over the relay.
##
## Start `example/room_host.tscn` first, then run this scene with another profile, so it signs in as a second
## player:
##
##   godot --path . example/room_guest.tscn -- \
##       --url=https://my-studio.open-play.tech/api \
##       --env=0192a3b4-0000-7000-8000-000000000001 \
##       [--room=<room id>] [--password=secret] [--seconds=15] [--op-profile=guest] [--quit-after-leave]
##
## Without `--room` the first open room of the list is taken. The guest sends a counter once a tenth of a second
## and prints what the host publishes; after `--seconds` it gives its seat up (`rooms.leave`), and when the host
## reports that the match is over it just leaves the relay scenes (the result already released every seat).
##
## The guest also watches its seat (`rooms.start_seat_watch`): the host drops a guest that went silent from the
## seats and nothing else tells the guest. When the seat is lost the guest takes it again once (`rooms.join` is
## safe for a seat it still holds); when the room is gone, or the seat is lost a second time, it leaves.
## Everything after the `--` is read by this script, not by the engine.

const OpJson := preload("res://addons/open_play/op_json.gd")
const OpRooms := preload("res://addons/open_play/op_rooms.gd")

## Time between two input messages, in milliseconds.
const INPUT_INTERVAL_MS := 100

var _log: RichTextLabel
var _args: Dictionary = {}
var _room_id := ""
var _relay: Variant = null
var _count := 0
var _running := false
var _rejoined := false
var _started_ms := 0
var _next_input_ms := 0
var _last_tick := -1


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
	_say("Signed in as " + OpenPlay.session.player_id)
	OpenPlay.rooms.seat_lost.connect(_on_seat_lost)
	OpenPlay.rooms.room_lost.connect(_on_room_lost)
	_room_id = String(_args.get("room", ""))
	if _room_id.is_empty():
		var page = await OpenPlay.rooms.list()
		if not page.ok:
			_say("Could not list the rooms: " + page.error.describe())
			return
		var open_rooms: Array = page.value.get("rooms", [])
		if open_rooms.is_empty():
			_say("There is no open room. Start example/room_host.tscn first.")
			return
		_room_id = String(open_rooms[0].get("roomId", ""))
		_say("%d open room(s); taking the first: %s" % [open_rooms.size(), _room_id])
	var joined = await OpenPlay.rooms.join(_room_id, String(_args.get("password", "")))
	if not joined.ok:
		_say("Could not join the room: " + joined.error.describe())
		return
	_relay = OpenPlay.relay_room()
	_relay.host_state.connect(_on_host_state)
	_relay.peer_silent.connect(func(player_id: String) -> void: _say("The host (%s) went silent." % player_id))
	_relay.room_lost.connect(func(reason: String) -> void: _say("The room was lost: " + reason))
	var answer: Dictionary = joined.value
	var entered = await _relay.join_room(answer["hostSceneId"], answer["guestSceneId"], answer["hostPlayerId"], OpRooms.seat_ids(answer.get("seats")))
	if not entered.ok:
		_say("Could not join the room's scenes: " + entered.error.describe())
		await OpenPlay.rooms.leave(_room_id)
		return
	_say("In the room. Sending input.")
	_started_ms = Time.get_ticks_msec()
	_running = true
	# Nothing tells a guest that the host dropped its seat: look at the room every 10 seconds.
	OpenPlay.rooms.start_seat_watch(_room_id)


func _process(_delta: float) -> void:
	if not _running:
		return
	var now := Time.get_ticks_msec()
	if now - _started_ms >= int(float(_args.get("seconds", "15")) * 1000.0):
		_running = false
		_leave()
		return
	if now >= _next_input_ms:
		_next_input_ms = now + INPUT_INTERVAL_MS
		_count += 1
		# An input that does not fit the send window is dropped: the next one is newer anyway.
		_relay.publish_input(OpJson.encode({"count": _count})["value"])


func _on_host_state(body: String) -> void:
	var parsed := OpJson.parse(body)
	if not parsed["ok"] or not (parsed["value"] is Dictionary):
		return
	var state: Dictionary = parsed["value"]
	var tick: int = int(state.get("tick", -1))
	if tick % 10 == 0 and tick != _last_tick:
		_say("Host state: tick %d" % tick)
	_last_tick = tick
	if state.get("finished", false) and _running:
		_say("The host reported that the match is over.")
		_running = false
		_end_session()


## The host dropped this guest from the seats (it saw no message for 6 seconds). Take the seat again once and carry on;
## a second loss, or a room that no longer takes the guest, ends the session.
func _on_seat_lost(room_id: String) -> void:
	if not _running or room_id != _room_id:
		return
	if _rejoined:
		_say("The host dropped this seat again; giving up.")
		_running = false
		_end_session()
		return
	_rejoined = true
	_say("The host dropped this seat; taking it again.")
	var joined = await OpenPlay.rooms.join(_room_id, String(_args.get("password", "")))
	if not _running:
		return
	if not joined.ok:
		_say("Could not take the seat again: " + joined.error.describe())
		_running = false
		_end_session()
		return
	OpenPlay.rooms.start_seat_watch(_room_id)


## The room is closed or gone (the host left, the match ended, or the host stopped beating).
func _on_room_lost(room_id: String, reason: String) -> void:
	if not _running or room_id != _room_id:
		return
	_say("The room is gone (%s)." % reason)
	_running = false
	_end_session()


## The guest gives its seat up (time is up or the button was pressed) while the match still runs.
func _leave() -> void:
	var result = await OpenPlay.rooms.leave(_room_id)
	_say("Left the room." if result.ok else "Could not leave: " + result.error.describe())
	_end_session()


## Leaves the relay scenes. After the host's result there is no seat left to give up (the result released every
## seat, so `rooms.leave` would answer `not_seated`): only the relay room is left.
func _end_session() -> void:
	OpenPlay.rooms.stop_seat_watch()
	_relay.leave()
	if _args.has("quit-after-leave"):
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
	var leave := Button.new()
	leave.text = "Leave the room"
	leave.pressed.connect(func() -> void:
		if _running:
			_running = false
			_leave())
	column.add_child(leave)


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
