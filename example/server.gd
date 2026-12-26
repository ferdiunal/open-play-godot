extends Node
## Minimal headless game server: register, heartbeat, receive a match, verify the
## tickets of the connecting players, run the match and submit the result.
##
## Settings come from environment variables (see the addon README):
##
##   CRX_API_URL=https://my-studio.open-play.tech/api \
##   CRX_ENVIRONMENT_ID=0192a3b4-0000-7000-8000-000000000001 \
##   CRX_SERVER_KEY=<the scoped server key> \
##   CRX_REGION=eu CRX_BUILD=1.0.0 CRX_ENDPOINT_ENET=203.0.113.10:27015 \
##   godot --headless --path . example/server.tscn
##
## The match itself (64 Hz simulation over ENet) is the game's business. This
## example only shows where the Open Play calls go; `on_client_ticket()` is the
## function a real game calls when the first packet of a new connection arrives.
##
## Smoke tests: the example has no ENet, so nobody can show it a ticket. When
## `CRX_EXAMPLE_TICKET_PORT` is set, the example listens on that loopback UDP
## port instead; each datagram is the ticket a player presents (the "first
## packet"), and the answer datagram is `ok` or `refused`. A real game does
## not need this: it calls `on_client_ticket()` from its own network code.

const OpMatchEnums := preload("res://addons/open_play/op_match_enums.gd")
const OpMatchMessages := preload("res://addons/open_play/op_match_messages.gd")

const MATCH_SECONDS := 5.0

var _server: Variant = null
var _roster: Dictionary = {}
var _connected: Dictionary = {}
var _started_at_ms := 0
var _intake: PacketPeerUDP = null


func _ready() -> void:
	var configured = OpenPlay.configure_server_from_environment()
	if not configured.ok:
		push_error("Server settings are missing or invalid: " + configured.error.reason)
		get_tree().quit(1)
		return
	if not _start_ticket_intake():
		get_tree().quit(1)
		return
	_server = OpenPlay.server
	_server.assignment_received.connect(_on_assignment)
	_server.assignment_revoked.connect(_on_revoked)
	_server.heartbeat_failed.connect(func(error: Variant) -> void: push_warning("Heartbeat failed: " + error.describe()))
	var registered = await _server.register()
	if not registered.ok:
		push_error("Could not register: " + registered.error.describe())
		get_tree().quit(1)
		return
	print("Registered as ", _server.config.server_id, "; waiting for a match.")


## Opens the smoke-test ticket intake when `CRX_EXAMPLE_TICKET_PORT` is set. Returns false when it was asked for and could not start.
func _start_ticket_intake() -> bool:
	var port_text := OS.get_environment("CRX_EXAMPLE_TICKET_PORT")
	if port_text == "":
		return true
	_intake = PacketPeerUDP.new()
	var bound := _intake.bind(int(port_text), "127.0.0.1")
	if bound != OK:
		push_error("Could not listen for tickets on UDP port " + port_text)
		return false
	print("Listening for tickets on 127.0.0.1:", port_text)
	return true


func _process(_delta: float) -> void:
	if _intake == null:
		return
	while _intake.get_available_packet_count() > 0:
		var ticket := _intake.get_packet().get_string_from_utf8()
		_serve_ticket(ticket, _intake.get_packet_ip(), _intake.get_packet_port())


func _serve_ticket(ticket: String, address: String, port: int) -> void:
	var admitted: bool = await on_client_ticket(ticket)
	_intake.set_dest_address(address, port)
	_intake.put_packet(("ok" if admitted else "refused").to_utf8_buffer())


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST and _server != null and _server.registered:
		# Tell Open Play first, so no match is assigned to a server that is going away.
		_server.set_draining()
		await _server.deregister()
		get_tree().quit()


func _on_assignment(assignment: Dictionary) -> void:
	print("Assigned match ", assignment["session_id"], " on map ", assignment["map"])
	_roster.clear()
	_connected.clear()
	for entry in assignment["roster"]:
		_roster[String(entry.get("playerId", ""))] = true
	# Load the map here, then tell Open Play the server accepts players.
	var ready_result = await _server.ready()
	if not ready_result.ok:
		push_error("ready failed: " + ready_result.error.describe())


## Open Play took the match back (an operator cancelled it, a deadline passed, ...): stop it and wait for the next one.
func _on_revoked(session_id: String) -> void:
	push_warning("Match %s was taken back; going idle." % session_id)
	_roster.clear()
	_connected.clear()
	_server.players = 0


## Call this when the first packet of a new connection arrives, with the ticket it carries.
## Returns true when the player may join.
func on_client_ticket(ticket: String) -> bool:
	var player = await _server.consume_ticket(ticket)
	if not player.ok:
		# A forged, expired, replayed or foreign ticket: drop the connection.
		push_warning("Ticket refused: " + player.error.describe())
		return false
	_connected[player.value["player_id"]] = int(player.value["team"])
	_server.players = _connected.size()
	print("Player %s (%s) joined team %s" % [player.value["display_name"], player.value["player_id"], player.value["team"]])
	if _connected.size() == _roster.size():
		_run_match()
	return true


func _run_match() -> void:
	var started = await _server.start_match()
	if not started.ok:
		push_error("start failed: " + started.error.describe())
		return
	_started_at_ms = Time.get_ticks_msec()
	await get_tree().create_timer(MATCH_SECONDS).timeout
	if _server.assignment.is_empty():
		return   # the match was taken back while it ran
	# In a real game the numbers come from the simulation. A result has one score
	# per team and one line for every player of the match (the team the player
	# played for and the statistics).
	var teams := [OpMatchMessages.team_score(0, 13), OpMatchMessages.team_score(1, 9)]
	var stats: Array = []
	for player_id in _connected:
		stats.append(OpMatchMessages.player_report(player_id, _connected[player_id], 10, 5, 2, 800))
	var submitted = await _server.submit_results(OpMatchEnums.MatchOutcome.TEAM0_WIN, Time.get_ticks_msec() - _started_at_ms, teams, stats)
	if submitted.ok:
		print("Result submitted; the server is idle again.")
	else:
		# The outcome may be unknown; submitting again is safe (the result is accepted once per match).
		push_warning("Result not confirmed: " + submitted.error.describe())
