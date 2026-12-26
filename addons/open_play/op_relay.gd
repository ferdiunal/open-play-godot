extends RefCounted
## A relay room: the two scenes of a host-led match and the rules for talking over them.
##
## The `relay` plugin moves text between the players of a scene and nothing else. A match without a game
## server uses two scenes per room (create them with `OpRooms`, see `match.room.create`):
##
## - the **host scene**: only the host publishes (the state of the match); everybody listens;
## - the **guest scene**: the guests publish (their inputs); the host listens.
##
## This helper joins both scenes together, publishes bodies into them and hands the game what it should
## hear. It does the filtering a relay room needs, because the relay itself neither checks who may send nor
## says when somebody leaves:
##
## - the player's **own echo** is dropped (a published body comes back to its sender);
## - on the host scene only what the **host** published is heard (`host_state`);
## - on the guest scene only what a **seated** player published is heard (`guest_input`); a sender nobody
##   seated is reported through `unseated_input` instead (the host may not know a new guest yet);
## - a peer that published **nothing for 6 seconds** is reported once through `peer_silent`: the relay has
##   no leave event, silence is the only sign. So everybody must publish at least once a second, even when
##   there is nothing new (a one-line keep-alive is enough).
##
## [codeblock]
## var room := OpenPlay.relay_room()
## room.host_state.connect(func(body): apply_state(body))
## room.guest_input.connect(func(player_id, body): apply_input(player_id, body))
## var joined = await room.join_room(host_scene_id, guest_scene_id, host_player_id, seated_ids)
## if joined.ok:
##     room.publish_input("{\"move\":[1,0]}")        # a guest; the host calls publish_state(...) instead
## [/codeblock]
##
## **Bodies.** A body is text of 1 to 3072 bytes of UTF-8 (the server counts bytes, not characters). It
## travels inside a JSON payload, so quotation marks and backslashes grow on the wire (the frame limit is
## 4 KiB): measure the escaped text if the body is JSON full of quotes. A body that does not fit, a body
## sent while the link is down and a body that does not fit into the send window are **dropped**:
## `publish_state` and `publish_input` return `false`, never throw, and the connection is untouched. That is
## right for state sent 30 times a second: the next one is newer anyway. [member last_error] says why.
##
## **Reconnecting.** The realtime client rejoins both scenes by itself after a lost link and this helper
## keeps listening; the silence timers stand still while the player's own link is down and start again
## after it is back.
##
## **Driving.** [method tick] runs the silence timers; the `OpenPlay` autoload calls it every frame for
## the helpers it created with `OpenPlay.relay_room()`.

const _Realtime = preload("op_realtime.gd")
const _Result = preload("op_result.gd")
const _Error = preload("op_error.gd")
const _Ids = preload("op_ids.gd")
const _Clock = preload("op_clock.gd")

## The plugin that carries the room.
const PLUGIN_ID := "relay"
## The realtime module of the plugin.
const MODULE_ID := "relay.channel"
## The message every body is published as.
const INPUT_MESSAGE := "relay.channel.publish"
## The message the server delivers a body as.
const STATE_MESSAGE := "relay.channel.state"
## The schema version of both messages.
const SCHEMA_VERSION := 1
## Longest body, in bytes of UTF-8.
const MAX_BODY_BYTES := 3072
## How long a peer may say nothing before it counts as gone, in milliseconds.
const SILENCE_MS := 6000
## Shortest time between two `unseated_input` reports about the same sender, in milliseconds.
const UNSEATED_REPORT_INTERVAL_MS := 1000
## Most senders remembered for `unseated_input` throttling.
const MAX_UNSEATED_SENDERS := 64

## Emitted for each body the host published (only the host is heard on the host scene).
signal host_state(body: String)
## Emitted for each body a seated player published on the guest scene.
signal guest_input(player_id: String, body: String)
## Emitted once when a peer has been silent for 6 seconds, and again each time it spoke and went silent
## again. The host drops such a guest from the seats it reports with its heartbeat; a guest takes it as
## "the host is gone".
signal peer_silent(player_id: String)
## Emitted when somebody who holds no seat (as far as this helper knows) published on the guest scene, at
## most once a second per sender. The host may call `OpenPlay.rooms.heartbeat_now()` to learn about a
## guest that has just joined: that call is coalesced (at most one extra beat every 3 seconds), so it is
## safe to call for every report. The regular beat tells the host about the guest within 5 seconds anyway.
signal unseated_input(player_id: String)
## Emitted when one of the two scenes was lost for good (the realtime client gave up on it). The other
## scene has been left; join the room again if it should go on. [param reason] is the error reason.
signal room_lost(reason: String)

## Id of the host of the room, or empty before [method join_room].
var host_player_id := ""
## How many bodies were refused by `publish_state` and `publish_input` so far.
var dropped_bodies := 0
## Why the latest body was refused (an `OpError`), or `null`. Reasons: `not_joined`, `not_host`, `empty_body`,
## `body_too_large`, and what the realtime client says (`input_window_full` (a `BACKPRESSURE` error),
## `connection_not_ready`, `subscription_recovering`, `input_too_large`).
var last_error: RefCounted = null

var _realtime: _Realtime = null
var _clock: _Clock = null
var _host_handle := ""
var _guest_handle := ""
var _joining := false
var _epoch := 0
var _seats := {}
var _heard := {}
var _silent := {}
var _unseated_at := {}


## Waits for the two joins of [method join_room].
class _JoinCall:
	signal finished
	var done := false
	var result: RefCounted = null

	func complete(value: RefCounted) -> void:
		done = true
		result = value
		finished.emit()


## [param realtime] is the realtime client (`OpenPlay.realtime`), [param clock] provides the time.
## Games get a helper from `OpenPlay.relay_room()`.
func _init(realtime: _Realtime, clock: _Clock = null) -> void:
	_realtime = realtime
	_clock = clock if clock != null else _Clock.new()


func _notification(what: int) -> void:
	# A helper the game dropped without `leave()` gives its scenes back. Only members are touched here: the
	# engine does not let a method of the dying object be called from its own deletion.
	if what == NOTIFICATION_PREDELETE and _realtime != null:
		for handle in [_host_handle, _guest_handle]:
			if not handle.is_empty():
				_realtime.leave(handle)


# --- Joining and leaving ----------------------------------------------------------------


## Joins both scenes of a room. Coroutine.
##
## [param host_scene_id] and [param guest_scene_id] are the scene ids the room gave out,
## [param host_id] is the player id of the host, [param seated_ids] the players that hold a seat now (the
## host included). Everything is a UUID; anything else is `invalid_argument`. The realtime client is
## connected first when it is not ready. Both joins are sent together; if one fails, the other is given
## back and the call fails: nothing stays half-joined.
##
## Returns an `OpResult` (value `null`). A node that cannot hold another scene (the server answers
## `CapacityExceeded`) is a `REALTIME` error with the reason `room_unavailable` (retryable). A scene that is
## closed or unknown is `permission_denied`. `already_joined` when this helper is in a room already.
func join_room(host_scene_id: String, guest_scene_id: String, host_id: String, seated_ids: PackedStringArray) -> RefCounted:
	var host_scene := host_scene_id.to_lower()
	var guest_scene := guest_scene_id.to_lower()
	var host := host_id.to_lower()
	if not _Ids.is_uuid(host_scene) or not _Ids.is_uuid(guest_scene) or host_scene == guest_scene or not _Ids.is_uuid(host):
		return _fail(_Error.Kind.CONTRACT, "relay_join", "invalid_argument")
	var seats := {}
	for raw in seated_ids:
		var id := raw.to_lower()
		if not _Ids.is_uuid(id):
			return _fail(_Error.Kind.CONTRACT, "relay_join", "invalid_argument")
		seats[id] = true
	if _joining or not _host_handle.is_empty() or not _guest_handle.is_empty():
		return _fail(_Error.Kind.STATE, "relay_join", "already_joined")
	_joining = true
	var epoch := _epoch
	if _realtime.state != _Realtime.State.READY:
		var connected: RefCounted = await _realtime.connect_realtime()
		if not connected.ok:
			_joining = false
			return connected
	host_player_id = host
	seats[host] = true
	_seats = seats
	var now := _clock.ticks_ms()
	_heard = {}
	for id in seats:
		_heard[id] = now
	_silent = {}
	_listen()
	var host_call := _JoinCall.new()
	var guest_call := _JoinCall.new()
	_join_one(host_call, host_scene, true)
	_join_one(guest_call, guest_scene, false)
	if not host_call.done:
		await host_call.finished
	if not guest_call.done:
		await guest_call.finished
	_joining = false
	if epoch != _epoch:
		# `leave()` was called while the joins were running: give back whatever arrived after it.
		_release_handles()
		return _fail(_Error.Kind.CANCELLED, "relay_join", "left")
	var failure: RefCounted = null
	if not host_call.result.ok:
		failure = host_call.result
	elif not guest_call.result.ok:
		failure = guest_call.result
	if failure != null:
		_epoch += 1
		_release_handles()
		_reset()
		return _room_error(failure)
	return _Result.success(null)


## Leaves both scenes and forgets the room. The helper can join another room afterwards.
##
## It does not wait for the server: the subscriptions are given back in the background.
func leave() -> void:
	_epoch += 1
	_release_handles()
	_reset()


## True while both scenes are joined on the current link and writable.
func is_joined() -> bool:
	return not _host_handle.is_empty() and not _guest_handle.is_empty() and _realtime.is_joined(_host_handle) and _realtime.is_joined(_guest_handle)


## True while the helper holds a room: both scenes were joined and the room was neither left nor lost.
##
## Unlike [method is_joined] it stays true while the player's own link is down and the realtime client is
## joining the scenes again, because the seats the helper knows are still right then. It is false after
## [method leave] and after a scene was lost for good (`room_lost`): such a helper knows no seats, and
## [method active_seats] answers an empty list.
func has_room() -> bool:
	return not _host_handle.is_empty() and not _guest_handle.is_empty()


## True when the player is the host of the room it joined.
func is_host() -> bool:
	return not host_player_id.is_empty() and _self_id() == host_player_id


# --- Seats and silence -------------------------------------------------------------------


## Replaces the list of players that hold a seat.
##
## The host passes what a heartbeat answer says (`OpRooms` does it for a running heartbeat). The host of
## the room always keeps a seat; an id that is not a UUID is skipped. A player that appears for the first
## time starts with a fresh silence timer, a player that disappears is forgotten.
func set_seats(ids: PackedStringArray) -> void:
	var next := {}
	for raw in ids:
		var id := raw.to_lower()
		if _Ids.is_uuid(id):
			next[id] = true
	if not host_player_id.is_empty():
		next[host_player_id] = true
	var now := _clock.ticks_ms()
	for id in next:
		if not _seats.has(id):
			_heard[id] = now
	for id in _heard.keys():
		if not next.has(id):
			_heard.erase(id)
			_silent.erase(id)
	_seats = next


## The players that hold a seat, as this helper knows them.
func seats() -> PackedStringArray:
	return PackedStringArray(_seats.keys())


## The seats minus the peers reported silent: what the host sends with its heartbeat.
func active_seats() -> PackedStringArray:
	var active := PackedStringArray()
	for id in _seats:
		if not _silent.has(id):
			active.append(id)
	return active


## The peers that are silent right now.
func silent_peers() -> PackedStringArray:
	var silent := PackedStringArray()
	for id in _silent:
		if _seats.has(id):
			silent.append(id)
	return silent


## Runs the silence timers. Call it every frame (the `OpenPlay` autoload does it for helpers it created).
func tick() -> void:
	if _host_handle.is_empty() or _guest_handle.is_empty():
		return
	var now := _clock.ticks_ms()
	var watched := _watched_peers()
	if not is_joined():
		# The player's own link is down: nobody can be blamed for the silence. The timers start over once it is back.
		for id in watched:
			if not _silent.has(id):
				_heard[id] = now
		return
	for id in watched:
		if _host_handle.is_empty():
			return
		if _silent.has(id):
			continue
		if now - int(_heard.get(id, now)) >= SILENCE_MS:
			_silent[id] = true
			peer_silent.emit(id)


# --- Publishing -------------------------------------------------------------------------


## Publishes the state of the match on the host scene (host only). Returns `true` when the body was sent.
##
## `false` means the body was dropped (see the class description and [member last_error]); it also is `false`
## for a player who is not the host (`not_host`), because everybody else ignores a state that is not the host's.
func publish_state(body: String) -> bool:
	if _host_handle.is_empty():
		return _drop(_Error.Kind.STATE, "not_joined")
	if not is_host():
		return _drop(_Error.Kind.STATE, "not_host")
	return _publish(_host_handle, body)


## Publishes an input on the guest scene (a guest; the host hears it). Returns `true` when the body was sent.
##
## `false` means the body was dropped (see the class description and [member last_error]).
func publish_input(body: String) -> bool:
	if _guest_handle.is_empty():
		return _drop(_Error.Kind.STATE, "not_joined")
	return _publish(_guest_handle, body)


func _publish(handle: String, body: String) -> bool:
	if body.is_empty():
		return _drop(_Error.Kind.CONTRACT, "empty_body")
	if body.to_utf8_buffer().size() > MAX_BODY_BYTES:
		return _drop(_Error.Kind.CONTRACT, "body_too_large")
	var submitted: RefCounted = _realtime.submit_input(handle, INPUT_MESSAGE, SCHEMA_VERSION, {"body": body})
	if not submitted.ok:
		dropped_bodies += 1
		last_error = submitted.error
		return false
	return true


func _drop(kind: int, reason: String) -> bool:
	dropped_bodies += 1
	last_error = _Error.local(kind, "relay_publish", reason)
	return false


# --- Receiving --------------------------------------------------------------------------


func _on_snapshot(handle: String, resource_id: String, message_type: String, payload: Dictionary) -> void:
	if handle.is_empty() or (handle != _host_handle and handle != _guest_handle):
		return
	if message_type != STATE_MESSAGE:
		return
	var body: Variant = payload.get("body")
	if typeof(body) != TYPE_STRING or String(body).is_empty():
		return
	var sender := resource_id.to_lower()
	if sender == _self_id():
		return
	if handle == _host_handle:
		if sender != host_player_id:
			return
		_hear(sender)
		host_state.emit(String(body))
		return
	if not _seats.has(sender):
		_report_unseated(sender)
		return
	_hear(sender)
	guest_input.emit(sender, String(body))


func _on_lost(handle: String, reason: String) -> void:
	if handle.is_empty() or (handle != _host_handle and handle != _guest_handle):
		return
	var other := _guest_handle if handle == _host_handle else _host_handle
	_epoch += 1
	_reset()
	if not other.is_empty():
		_realtime.leave(other)
	room_lost.emit(reason)


func _hear(sender: String) -> void:
	_heard[sender] = _clock.ticks_ms()
	_silent.erase(sender)


func _report_unseated(sender: String) -> void:
	var now := _clock.ticks_ms()
	if _unseated_at.has(sender) and now - int(_unseated_at[sender]) < UNSEATED_REPORT_INTERVAL_MS:
		return
	if _unseated_at.size() >= MAX_UNSEATED_SENDERS:
		_unseated_at.clear()
	_unseated_at[sender] = now
	unseated_input.emit(sender)


## The peers whose silence matters: the host watches every seated guest, a guest only the host.
func _watched_peers() -> Array:
	var me := _self_id()
	if me == host_player_id:
		return _seats.keys().filter(func(id: String) -> bool: return id != me)
	return [host_player_id]


# --- Helpers ----------------------------------------------------------------------------


func _join_one(call: _JoinCall, scene_id: String, is_host_scene: bool) -> void:
	var result: RefCounted = await _realtime.join_scene(PLUGIN_ID, MODULE_ID, scene_id)
	if result.ok:
		if is_host_scene:
			_host_handle = result.value
		else:
			_guest_handle = result.value
	call.complete(result)


func _listen() -> void:
	if not _realtime.snapshot.is_connected(_on_snapshot):
		_realtime.snapshot.connect(_on_snapshot)
	if not _realtime.subscription_lost.is_connected(_on_lost):
		_realtime.subscription_lost.connect(_on_lost)


func _release_handles() -> void:
	for handle in [_host_handle, _guest_handle]:
		if not handle.is_empty():
			_realtime.leave(handle)
	_host_handle = ""
	_guest_handle = ""


func _reset() -> void:
	_host_handle = ""
	_guest_handle = ""
	host_player_id = ""
	_seats = {}
	_heard = {}
	_silent = {}
	_unseated_at = {}
	if _realtime != null:
		if _realtime.snapshot.is_connected(_on_snapshot):
			_realtime.snapshot.disconnect(_on_snapshot)
		if _realtime.subscription_lost.is_connected(_on_lost):
			_realtime.subscription_lost.disconnect(_on_lost)


func _self_id() -> String:
	return _realtime.player_id.to_lower()


## The server's `CapacityExceeded` on a join means the node cannot hold another scene: for the game the room is unavailable.
static func _room_error(result: RefCounted) -> RefCounted:
	var error: RefCounted = result.error
	if error.kind == _Error.Kind.BACKPRESSURE and error.reason == "capacity_exceeded":
		var mapped := _Error.local(_Error.Kind.REALTIME, "relay_join", "room_unavailable")
		mapped.retryable = error.retryable
		return _Result.failure(mapped)
	return result


static func _fail(kind: int, operation: String, reason: String) -> RefCounted:
	return _Result.failure(_Error.local(kind, operation, reason))
