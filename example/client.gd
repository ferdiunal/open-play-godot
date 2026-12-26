extends Control
## Minimal game client: sign in as a guest, join the queue, accept the match,
## ask for a ticket and print the server endpoint to connect to.
##
## Run it against your own Open Play studio:
##
##   godot --path . example/client.tscn -- \
##       --url=https://my-studio.open-play.tech/api \
##       --env=0192a3b4-0000-7000-8000-000000000001 \
##       --mode=ranked_5v5 [--region=eu] [--op-profile=player2] [--quit-after-ticket]
##
## `--op-profile` keeps the stored sign-in of a second client instance apart from the first one.
## Everything after the `--` is read by this script, not by the engine.

var _log: RichTextLabel
var _args: Dictionary = {}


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
	var client = OpenPlay.match_client
	client.match_found.connect(_on_match_found)
	client.match_ready.connect(_on_match_ready)
	client.queue_stopped.connect(func(_snapshot: Variant) -> void: _say("Left the queue without a match."))
	client.poll_failed.connect(func(error: Variant) -> void: _say("Poll failed: " + error.describe()))
	await _run()


func _run() -> void:
	var restored = await OpenPlay.session.restore()
	if not restored.ok or restored.value == null:
		var signed_in = await OpenPlay.session.sign_in_guest()
		if not signed_in.ok:
			_say("Sign-in failed: " + signed_in.error.describe())
			return
		_say("Signed in as a new or returning guest: " + signed_in.value["player_id"])
	else:
		_say("Welcome back: " + restored.value["player_id"])
	var mode: String = _args.get("mode", "ranked_5v5")
	var regions: Array = [_args["region"]] if _args.has("region") else []
	var joined = await OpenPlay.match_client.queue_join(mode, regions)
	if not joined.ok:
		_say("Could not join the queue: " + joined.error.describe())
		return
	_say("In the queue for %s. Waiting for a match (polling every 2 s)..." % mode)


func _on_match_found(snapshot: Variant) -> void:
	_say("Match found (map %s). Accepting..." % snapshot.map)
	var accepted = await OpenPlay.match_client.accept(snapshot.session_id)
	if not accepted.ok:
		_say("Accept failed: " + accepted.error.describe())


func _on_match_ready(snapshot: Variant) -> void:
	_say("The game server is ready.")
	var grant = await OpenPlay.match_client.ticket_get(snapshot.session_id)
	if not grant.ok:
		_say("No ticket: " + grant.error.describe())
		return
	# A real game connects over ENet to this address and sends the ticket as its first packet.
	_say("Connect to %s and present the ticket within a minute (it is single use)." % grant.value["enet_endpoint"])
	if _args.has("quit-after-ticket"):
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
	leave.text = "Leave the queue"
	leave.pressed.connect(func() -> void:
		var result = await OpenPlay.match_client.queue_leave()
		_say("Left the queue." if result.ok else "Could not leave: " + result.error.describe()))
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
