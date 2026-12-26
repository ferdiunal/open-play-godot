extends RefCounted
## The realtime client: one WebSocket to Open Play, scenes joined on it, inputs sent and state received.
##
## It is built for what the `relay` plugin needs. A game joins one or more scenes, sends inputs into
## them and receives the `Snapshot` state other players publish. Server-side commands, durable streams and
## cursors are not part of this client.
##
## [codeblock]
## var realtime := OpenPlay.realtime
## realtime.snapshot.connect(func(subscription_id, resource_id, message_type, payload): print(payload))
## var connected = await realtime.connect_realtime()
## if connected.ok:
##     var joined = await realtime.join_scene("relay", "relay.channel", scene_id)
##     if joined.ok:
##         var sent = await realtime.send_input(joined.value, "relay.channel.publish", 1, {"body": "hello"})
## [/codeblock]
##
## **Driving.** Call [method tick] every frame (the `OpenPlay` autoload does it from `_process`).
## `WebSocketPeer` only moves when it is polled, and the timers of the client (authentication deadline,
## ping, reconnect back-off, request timeouts) run on the same clock reading.
##
## **Connecting.** [method connect_realtime] asks `POST /v1/realtime/tickets` for a one-use ticket through
## the player session (which refreshes an expired session once), opens the WebSocket with the same
## `Origin` and the sub-protocol `openplay.realtime.v1`, and sends the ticket as the first frame within
## 5 seconds. The connection is ready when `Ready` arrives for the player of the session. On the web the
## browser sets `Origin` and the client sends none ([member is_web]).
##
## **Scenes.** [method join_scene] returns a *handle*. The handle stays valid across reconnects while the
## server hands out new subscription ids behind it. A join is writable as soon as `Joined` arrives: the
## relay sends no `Snapshot` into an empty scene, so waiting for one would wait forever. Joins and leaves
## are refused with `connection_not_ready` (retryable) unless the connection is ready.
##
## **Inputs.** Each subscription numbers its inputs from 1 after every join. At most
## `realtime.max_pending_inputs` (default 8) may wait for their `Ack`; an input that does not fit is
## refused locally with a `BACKPRESSURE` error and uses no sequence number, so the server sees no gap. An
## input in flight when the link breaks is `UNKNOWN_OUTCOME` and is never sent again.
##
## **State.** `Snapshot`s are fenced per sender (`resourceId`): inside one `streamEpoch` a revision that is
## not newer than the last one is dropped; a higher `streamEpoch` starts a new stream, and a snapshot of a
## lower (older) `streamEpoch` than the one already seen is dropped whatever its revision.
##
## **Reconnecting.** A lost link is retried with a new ticket after `min(30 s, b + floor(b * r))`, where
## `b = min(reconnect_base_ms * 2^min(n - 1, 5), 30 s)`, `n` is the attempt (at most 8) and `r` a random
## number in [0, 1). A successful `Ready` resets `n`. Every scene is joined again on the new socket.
## A server that closes with code 4100 (`idle_timeout`) is not reconnected to: the game decides.
## A session the server refuses (`AuthenticationFailed`, a ticket that gets 401, a `Ready` for another
## player) ends the client with [member reauth_required] set.
##
## **Nothing throws.** Calls return an `OpResult`; failures are `OpError`s of kind `REALTIME`,
## `BACKPRESSURE`, `AUTH`, `NETWORK`, `TIMEOUT`, `CONTRACT`, `STATE`, `UNKNOWN_OUTCOME` or `CANCELLED` whose
## `reason` is one of: `not_signed_in`, `ticket_invalid`, `connect_failed`, `connect_timeout`,
## `authenticate_timeout`, `socket_closed`, `protocol_version`, `player_mismatch`, `authentication_failed`,
## `unsupported_protocol`, `connection_not_ready`, `subscription_recovering`, `subscription_lost`,
## `unknown_subscription`, `already_joined`, `invalid_argument`, `unsendable_payload`, `input_too_large`,
## `input_window_full`, `send_failed`, `request_timeout`, `disconnected`, or the lower-case name of a server
## error code (`permission_denied`, `invalid_payload`, `capacity_exceeded`, `payload_too_large`, ...).

const _Config = preload("op_config.gd")
const _Frames = preload("op_realtime_frames.gd")
const _Socket = preload("op_realtime_socket.gd")
const _WsSocket = preload("op_ws_socket.gd")
const _Session = preload("op_session.gd")
const _Result = preload("op_result.gd")
const _Error = preload("op_error.gd")
const _Json = preload("op_json.gd")
const _Ids = preload("op_ids.gd")
const _Clock = preload("op_clock.gd")
const _LinkMeter = preload("op_link_meter.gd")
const _Diagnostics = preload("op_diagnostics.gd")

## Time between two application-level `Ping` frames, in milliseconds.
const PING_INTERVAL_MS := 15000
## How long the server may stay silent after a `Ping`, in milliseconds. Any frame counts as an answer; when none comes
## the line is dead even if the socket does not know it yet, and the client reconnects (`heartbeat_timeout`).
const PONG_TIMEOUT_MS := 10000
## How long the server may take to answer `Authenticate` with `Ready`, in milliseconds.
const AUTH_TIMEOUT_MS := 5000
## How long the socket may take to open, in milliseconds.
const CONNECT_TIMEOUT_MS := 10000
## How long a join or a leave waits for its answer, in milliseconds.
const REQUEST_TIMEOUT_MS := 10000
## Most reconnect attempts after a lost link.
const MAX_RECONNECT_ATTEMPTS := 8
## Longest reconnect delay, in milliseconds.
const MAX_RECONNECT_DELAY_MS := 30000
## Largest input payload, in bytes of JSON (the server refuses more than 4 KiB).
const MAX_PAYLOAD_BYTES := 4096

## Where the client stands.
enum State {
	## Never connected, or the first connect failed.
	IDLE,
	## The first connection is being made: ticket, socket, authentication.
	CONNECTING,
	## Authenticated: scenes can be joined and inputs sent.
	READY,
	## The link was lost; the client waits to retry or is retrying.
	RECONNECTING,
	## Not connected and not trying: see [member close_reason].
	CLOSED,
}

## Why the client is [constant State.CLOSED].
enum CloseReason {
	## It is not closed.
	NONE,
	## The game called [method disconnect_realtime], or the player signed out or changed.
	LOCAL,
	## The server refused the session: sign in again, then connect.
	REAUTH_REQUIRED,
	## The server or the socket broke the protocol; talking on would be unsafe.
	PROTOCOL,
	## The server closed an idle link (code 4100). Connect again when the player is back.
	IDLE_TIMEOUT,
	## All reconnect attempts failed.
	RECONNECT_EXHAUSTED,
	## A deliberate connect failed after the client had been connected before.
	CONNECT_FAILED,
}

## Emitted whenever [member state] changes.
signal state_changed(state: int)
## Emitted for each accepted `Snapshot`. [param subscription_id] is the handle of [method join_scene].
signal snapshot(subscription_id: String, resource_id: String, message_type: String, payload: Dictionary)
## Emitted when a scene cannot be kept: the server refused to join it again, or a second resync was needed
## right after the first. [param reason] is an error reason such as `resync_exhausted`.
signal subscription_lost(subscription_id: String, reason: String)

## Current state.
var state: int = State.IDLE
## Why the client is closed; `NONE` otherwise.
var close_reason: int = CloseReason.NONE
## True when the server refused the session: sign in again before the next [method connect_realtime].
var reauth_required := false
## The latest error the client met (an `OpError`), or `null`.
var last_error: RefCounted = null
## Id of the player of the current connection, or empty.
var player_id := ""
## The socket epoch of the current connection (`Ready.sessionEpoch`), or empty.
var session_epoch := ""
## The number of the reconnect attempt that is scheduled or running (0 when connected).
var reconnect_attempt := 0
## The delay chosen for the scheduled reconnect attempt, in milliseconds.
var reconnect_delay_ms := 0
## Valid frames the client had no use for (late answers, unknown subscriptions, commands).
var ignored_frames := 0
## How good the line to Open Play is: round trip, variation, quality and traffic (`OpLinkMeter`). The round trip is
## measured on the answers to inputs and pings, so nothing extra is sent; it starts over with every connection.
## It is the way to Open Play and back, not the way to another player.
var link_meter: _LinkMeter = _LinkMeter.new()
## True in a Web export, where the browser sets `Origin` and the client must not.
var is_web := OS.has_feature("web")
## Where states, frames and closes are reported (see `op_diagnostics.gd`); `null` reports nothing.
var diagnostics: _Diagnostics = null

var _session: _Session = null
var _clock: _Clock = null
var _origin := ""
var _url := ""
var _max_pending := _Config.DEFAULT_MAX_PENDING_INPUTS
var _reconnect_base := _Config.DEFAULT_RECONNECT_BASE_MS
var _socket_factory: Callable = Callable()
var _random: Callable = Callable()
var _rng := RandomNumberGenerator.new()
var _link: _Link = null
var _subs: Dictionary = {}
var _by_server_id: Dictionary = {}
var _lost_handles: Dictionary = {}
var _pending: Dictionary = {}
var _scope_player := ""
var _attempting := false
var _attempt_serial := 0
var _attempt_waiter: _Waiter = null
var _reconnecting := false
var _connected_once := false
var _reconnect_at_ms := -1
var _next_ping_ms := 0
var _ping_nonce := ""
var _ping_sent_ms := 0
var _pong_deadline_ms := -1


## One input that was sent and waits for its answer.
class Pending:
	## Emitted once, with the `OpResult` (see [member result]).
	signal completed(result: RefCounted)
	## The request id of the `Input` frame.
	var request_id := ""
	## The sequence number the input was sent with.
	var input_seq := 0
	## True once an answer, or a failure, arrived.
	var done := false
	## The answer: on success a `{status (OpRealtimeFrames.AckStatus), input_seq (int), revision (String)}`
	## dictionary (the server answered; `status` tells what it did), on failure an `OpError`.
	var result: RefCounted = null

	func complete(value: RefCounted) -> void:
		if done:
			return
		done = true
		result = value
		completed.emit(value)


## Resolves one waiting coroutine, even when the answer was ready before it started to wait.
class _Waiter:
	signal done(result: RefCounted)
	var finished := false
	var result: RefCounted = null

	func complete(value: RefCounted) -> void:
		if finished:
			return
		finished = true
		result = value
		done.emit(value)


## One WebSocket and what is known about it.
class _Link:
	enum Phase { CONNECTING, AUTHENTICATING, READY }
	var socket: RefCounted = null
	var ticket := ""
	var phase: int = Phase.CONNECTING
	var started_ms := 0
	var auth_deadline_ms := 0


## One joined scene. `handle` never changes; `server_id` changes with every join of the same scene.
class _Sub:
	var handle := ""
	var plugin_id := ""
	var module_id := ""
	var scene_id := ""
	var server_id := ""
	var last_seq := 0
	var in_flight := 0
	var resync_used := false
	var fences := {}


class _Request:
	enum Kind { JOIN, LEAVE, INPUT }
	var kind: int = Kind.JOIN
	var request_id := ""
	var handle := ""
	var rejoin := false
	var plugin_id := ""
	var module_id := ""
	var scene_id := ""
	var seq := 0
	var sent_ms := 0
	var deadline_ms := -1
	var waiter: _Waiter = null
	var pending: Pending = null


const _REASONS := {
	_Frames.ErrorCode.UNEXPECTED_FRAME: "unexpected_frame",
	_Frames.ErrorCode.UNSUPPORTED_PROTOCOL: "unsupported_protocol",
	_Frames.ErrorCode.INVALID_PAYLOAD: "invalid_payload",
	_Frames.ErrorCode.AUTHENTICATION_FAILED: "authentication_failed",
	_Frames.ErrorCode.PERMISSION_DENIED: "permission_denied",
	_Frames.ErrorCode.PAYLOAD_TOO_LARGE: "payload_too_large",
	_Frames.ErrorCode.CAPACITY_EXCEEDED: "capacity_exceeded",
	_Frames.ErrorCode.UNAVAILABLE: "unavailable",
	_Frames.ErrorCode.RESYNC_REQUIRED: "resync_required",
}

## What a socket reports through `failure()` when the server broke the protocol (not a plain loss).
const _PROTOCOL_FAILURES := ["binary_message", "invalid_utf8", "subprotocol_mismatch"]


## Creates the client.
##
## [param session] is the player session; its base URL gives the WebSocket URL. [param settings] holds
## `origin` (the `Origin` header, see `OpConfig.derive_origin`), `max_pending_inputs` (1 to 32) and
## `reconnect_base_ms` (100 to 10000). [param clock] provides the time. [param socket_factory] is a
## callable returning a new `OpRealtimeSocket` (default: a `WebSocketPeer` socket). [param random] is a
## callable returning a number in [0, 1) for the reconnect jitter (default: the engine's generator).
func _init(session: _Session, settings: Dictionary = {}, clock: _Clock = null, socket_factory: Callable = Callable(), random: Callable = Callable()) -> void:
	_session = session
	_clock = clock if clock != null else _Clock.new()
	_origin = String(settings.get("origin", ""))
	_url = _Config.realtime_url(session.base_url)
	_max_pending = int(settings.get("max_pending_inputs", _max_pending))
	_reconnect_base = int(settings.get("reconnect_base_ms", _reconnect_base))
	_socket_factory = socket_factory
	_random = random
	_rng.randomize()


# --- Connecting -------------------------------------------------------------------


## Connects, authenticates and waits for `Ready`. Coroutine.
##
## Returns an `OpResult` whose value is `{player_id, session_epoch}`. A call while a connection attempt
## is running shares that attempt; a call while ready succeeds at once. A deliberate call during a
## reconnect back-off does not wait for the timer. After a failure the client does not retry by itself
## unless it had been connected before and lost the link.
func connect_realtime() -> RefCounted:
	if state == State.READY and _link != null and _link.phase == _Link.Phase.READY:
		return _Result.success(_ready_info())
	if _attempting:
		return await _wait(_attempt_waiter)
	if _session.player_id.is_empty():
		return _fail(_Error.Kind.AUTH, "realtime_connect", "not_signed_in")
	_scope_player = _session.player_id
	_watch_session()
	reauth_required = false
	close_reason = CloseReason.NONE
	last_error = null
	reconnect_attempt = 0
	_reconnect_at_ms = -1
	if not _reconnecting:
		_set_state(State.CONNECTING)
	return await _wait(_start_attempt())


## Closes the connection and forgets every scene. Pending calls fail with `CANCELLED`.
##
## The client ends `CLOSED` with [constant CloseReason.LOCAL] and does not reconnect. It can be connected
## again with [method connect_realtime].
func disconnect_realtime() -> void:
	_attempt_serial += 1
	_subs.clear()
	_by_server_id.clear()
	_lost_handles.clear()
	_scope_player = ""
	_unwatch_session()
	_close_terminal(CloseReason.LOCAL, _Error.local(_Error.Kind.CANCELLED, "realtime", "disconnected"), 1000, "disconnected")


## Moves the client forward. Call it every frame.
##
## Polls the socket, handles the frames that arrived, and runs the timers: authentication deadline, ping,
## request timeouts and the reconnect back-off.
func tick() -> void:
	var now := _clock.ticks_ms()
	if _link != null:
		_service_link(_link, now)
	if _is_ready() and _pong_deadline_ms >= 0 and now >= _pong_deadline_ms:
		_link.socket.close(4000, "heartbeat timeout")
		_lose_link("heartbeat_timeout", 4000)
	_expire_requests(now)
	if state == State.RECONNECTING and not _attempting and _reconnect_at_ms >= 0 and now >= _reconnect_at_ms:
		_reconnect_at_ms = -1
		_start_attempt()
	if state == State.READY and now >= _next_ping_ms:
		_next_ping_ms = now + PING_INTERVAL_MS
		_ping_nonce = _Ids.random_hex(8)
		_ping_sent_ms = now
		_pong_deadline_ms = now + PONG_TIMEOUT_MS
		_send("Ping", _Frames.encode_ping(_ping_nonce))
	link_meter.tick(now)


# --- Scenes -----------------------------------------------------------------------


## Joins a scene. Coroutine.
##
## [param plugin_id] and [param module_id] name the realtime module (`relay` and `relay.channel` for a relay
## room); [param scene_id] is the UUID of the scene. Returns an `OpResult` whose value is the handle of the
## subscription: the id every later call and every `snapshot` signal uses. The scene is writable at once.
## A failure is `connection_not_ready` (retryable) while the link is not ready, `already_joined`, or the
## error the server answered (`CapacityExceeded` is a `BACKPRESSURE` error).
func join_scene(plugin_id: String, module_id: String, scene_id: String) -> RefCounted:
	var request_id := _Ids.uuid4()
	var frame := _Frames.encode_join(request_id, plugin_id, module_id, scene_id)
	if frame.is_empty():
		return _fail(_Error.Kind.CONTRACT, "realtime_join", "invalid_argument")
	if not _is_ready():
		return _not_ready("realtime_join")
	var scene := scene_id.to_lower()
	for sub: _Sub in _subs.values():
		if sub.plugin_id == plugin_id and sub.module_id == module_id and sub.scene_id == scene:
			return _fail(_Error.Kind.STATE, "realtime_join", "already_joined")
	for other: _Request in _pending.values():
		if other.kind == _Request.Kind.JOIN and not other.rejoin and other.plugin_id == plugin_id and other.module_id == module_id and other.scene_id == scene:
			return _fail(_Error.Kind.STATE, "realtime_join", "already_joined")
	var request := _Request.new()
	request.kind = _Request.Kind.JOIN
	request.request_id = request_id
	request.plugin_id = plugin_id
	request.module_id = module_id
	request.scene_id = scene
	request.waiter = _Waiter.new()
	request.deadline_ms = _clock.ticks_ms() + REQUEST_TIMEOUT_MS
	_pending[request_id] = request
	if not _send("Join", frame):
		_pending.erase(request_id)
		return _fail(_Error.Kind.NETWORK, "realtime_join", "send_failed")
	return await _wait(request.waiter)


## Leaves a scene. Coroutine.
##
## The handle is forgotten at once. While the link is down nothing is sent and the call succeeds: the
## server drops the subscription with the socket. Leaving a scene that is not joined succeeds.
func leave(handle: String) -> RefCounted:
	var sub: _Sub = _subs.get(handle)
	_lost_handles.erase(handle)
	if sub == null:
		return _Result.success(null)
	var server_id := sub.server_id
	_forget(sub)
	if server_id.is_empty() or not _is_ready():
		return _Result.success(null)
	var request_id := _Ids.uuid4()
	var frame := _Frames.encode_leave(request_id, server_id)
	var request := _Request.new()
	request.kind = _Request.Kind.LEAVE
	request.request_id = request_id
	request.waiter = _Waiter.new()
	request.deadline_ms = _clock.ticks_ms() + REQUEST_TIMEOUT_MS
	_pending[request_id] = request
	if not _send("Leave", frame):
		_pending.erase(request_id)
		return _fail(_Error.Kind.NETWORK, "realtime_leave", "send_failed")
	return await _wait(request.waiter)


## True while [param handle] is a scene that is joined on the current link and writable.
func is_joined(handle: String) -> bool:
	var sub: _Sub = _subs.get(handle)
	return sub != null and not sub.server_id.is_empty() and _is_ready()


# --- Inputs -----------------------------------------------------------------------


## Sends an input and waits for its answer. Coroutine.
##
## Same checks and the same sending as [method submit_input]; the result is the answer. On success the
## value is `{status, input_seq, revision}` (see [member Pending.result]); `status` is an
## `OpRealtimeFrames.AckStatus`. When the server could not apply the input the result is an error; an input
## in flight when the link breaks is `UNKNOWN_OUTCOME` and is not sent again.
func send_input(handle: String, message_type: String, schema_version: int, payload: Dictionary) -> RefCounted:
	var submitted := submit_input(handle, message_type, schema_version, payload)
	if not submitted.ok:
		return submitted
	var pending: Pending = submitted.value
	if pending.done:
		return pending.result
	return await pending.completed


## Sends an input at once and returns without waiting for the answer.
##
## Use it for traffic that must not wait, such as state at 30 Hz. Returns an `OpResult`: on success the
## value is a [Pending] that emits `completed` when the answer (or a failure) arrives; on failure nothing
## was sent and no sequence number was used. Failures: `unknown_subscription`, `subscription_lost`,
## `connection_not_ready` and `subscription_recovering` (both retryable), `invalid_argument`,
## `unsendable_payload` (the payload holds a float or an unsupported value), `input_too_large` (over 4 KiB)
## and `input_window_full` (a `BACKPRESSURE` error: the inputs in flight already fill the window).
func submit_input(handle: String, message_type: String, schema_version: int, payload: Dictionary) -> RefCounted:
	var sub: _Sub = _subs.get(handle)
	if sub == null:
		if _lost_handles.has(handle):
			return _fail(_Error.Kind.STATE, "realtime_input", "subscription_lost")
		return _fail(_Error.Kind.STATE, "realtime_input", "unknown_subscription")
	if not _is_ready():
		return _not_ready("realtime_input")
	if sub.server_id.is_empty():
		var recovering := _fail(_Error.Kind.REALTIME, "realtime_input", "subscription_recovering")
		recovering.error.retryable = true
		return recovering
	var encoded := _Json.encode(payload)
	if not encoded["ok"]:
		return _fail(_Error.Kind.CONTRACT, "realtime_input", "unsendable_payload")
	if String(encoded["value"]).to_utf8_buffer().size() > MAX_PAYLOAD_BYTES:
		return _fail(_Error.Kind.CONTRACT, "realtime_input", "input_too_large")
	var request_id := _Ids.uuid4()
	var seq := sub.last_seq + 1
	var frame := _Frames.encode_input(request_id, sub.plugin_id, sub.module_id, message_type, schema_version, sub.server_id, session_epoch, seq, payload)
	if frame.is_empty():
		return _fail(_Error.Kind.CONTRACT, "realtime_input", "invalid_argument")
	if sub.in_flight >= _max_pending:
		return _fail(_Error.Kind.BACKPRESSURE, "realtime_input", "input_window_full")
	if not _send("Input", frame):
		return _fail(_Error.Kind.NETWORK, "realtime_input", "send_failed")
	sub.last_seq = seq
	sub.in_flight += 1
	var request := _Request.new()
	request.kind = _Request.Kind.INPUT
	request.request_id = request_id
	request.handle = handle
	request.seq = seq
	request.sent_ms = _clock.ticks_ms()
	request.pending = Pending.new()
	request.pending.request_id = request_id
	request.pending.input_seq = seq
	_pending[request_id] = request
	return _Result.success(request.pending)


# --- The link ---------------------------------------------------------------------


func _start_attempt() -> _Waiter:
	_attempt_serial += 1
	var waiter := _Waiter.new()
	_attempt_waiter = waiter
	_attempting = true
	_run_attempt(_attempt_serial)
	return waiter


func _run_attempt(serial: int) -> void:
	var ticket: RefCounted = await _request_ticket()
	if serial != _attempt_serial or not _attempting:
		return
	if not ticket.ok:
		_fail_attempt(ticket.error)
		return
	var link := _Link.new()
	link.socket = _socket_factory.call() if _socket_factory.is_valid() else _WsSocket.new()
	link.ticket = ticket.value
	link.started_ms = _clock.ticks_ms()
	_link = link
	if link.socket.connect_to(_url, _origin, _Frames.SUBPROTOCOL) != OK:
		_fail_attempt(_Error.local(_Error.Kind.NETWORK, "realtime_connect", "connect_failed"))


func _request_ticket() -> RefCounted:
	var headers := {}
	if not is_web and not _origin.is_empty():
		headers["Origin"] = _origin
	var result: RefCounted = await _session.api("POST", "/v1/realtime/tickets", {}, headers, "realtime_ticket")
	if not result.ok:
		return result
	var json: Variant = result.value["json"]
	var ticket: Variant = json.get("ticket") if json is Dictionary else null
	if typeof(ticket) != TYPE_STRING or not _Ids.is_token_text(ticket, 4096):
		return _fail(_Error.Kind.CONTRACT, "realtime_ticket", "ticket_invalid")
	return _Result.success(ticket)


func _service_link(link: _Link, now: int) -> void:
	link.socket.poll()
	if link.phase == _Link.Phase.CONNECTING:
		var socket_state: int = link.socket.ready_state()
		if socket_state == _Socket.State.OPEN:
			_authenticate(link, now)
			if _link != link:
				return
		elif socket_state == _Socket.State.CLOSED:
			_on_closed(link)
			return
		else:
			if now - link.started_ms >= CONNECT_TIMEOUT_MS:
				_fail_attempt(_Error.local(_Error.Kind.TIMEOUT, "realtime_connect", "connect_timeout"))
			return
	while _link == link:
		var text: Variant = link.socket.receive()
		if text == null:
			break
		_on_text(link, String(text))
	if _link != link:
		return
	if link.socket.ready_state() == _Socket.State.CLOSED:
		_on_closed(link)
	elif link.phase == _Link.Phase.AUTHENTICATING and now >= link.auth_deadline_ms:
		_fail_attempt(_Error.local(_Error.Kind.TIMEOUT, "realtime_connect", "authenticate_timeout"))


func _authenticate(link: _Link, now: int) -> void:
	var text := _Frames.encode_authenticate(link.ticket)
	link.ticket = ""
	if text.is_empty():
		_fail_attempt(_Error.local(_Error.Kind.CONTRACT, "realtime_connect", "ticket_invalid"))
		return
	if not _send("Authenticate", text):
		_fail_attempt(_Error.local(_Error.Kind.NETWORK, "realtime_connect", "send_failed"))
		return
	link.phase = _Link.Phase.AUTHENTICATING
	link.auth_deadline_ms = now + AUTH_TIMEOUT_MS


func _on_text(link: _Link, text: String) -> void:
	var bytes := text.to_utf8_buffer().size()
	link_meter.count_received(bytes)
	_pong_deadline_ms = -1
	var decoded := _Frames.decode(text)
	if _reporting():
		diagnostics.report({"kind": "frame_received", "frame": _frame_name(decoded.value["type"]) if decoded.ok else "invalid", "bytes": bytes})
	if _link != link:
		return
	if not decoded.ok:
		_protocol_failure(decoded.error)
		return
	var frame: Dictionary = decoded.value
	var frame_type: int = frame["type"]
	if link.phase == _Link.Phase.AUTHENTICATING and frame_type != _Frames.FrameType.READY and frame_type != _Frames.FrameType.ERROR:
		_protocol_failure(_Error.local(_Error.Kind.REALTIME, "realtime", "unexpected_frame"))
		return
	match frame_type:
		_Frames.FrameType.READY:
			_on_ready(link, frame)
		_Frames.FrameType.JOINED:
			_on_joined(frame)
		_Frames.FrameType.LEFT:
			_on_left(frame)
		_Frames.FrameType.ACK:
			_on_ack(frame)
		_Frames.FrameType.SNAPSHOT:
			_on_snapshot(frame)
		_Frames.FrameType.PONG:
			_on_pong(frame)
		_Frames.FrameType.ERROR:
			_on_error(frame)
		_Frames.FrameType.IGNORED:
			ignored_frames += 1


func _on_ready(link: _Link, frame: Dictionary) -> void:
	if link.phase != _Link.Phase.AUTHENTICATING:
		_protocol_failure(_Error.local(_Error.Kind.REALTIME, "realtime", "unexpected_frame"))
		return
	if frame["protocol_version"] != _Frames.PROTOCOL_VERSION:
		_protocol_failure(_Error.local(_Error.Kind.REALTIME, "realtime_connect", "protocol_version"))
		return
	if frame["player_id"] != _scope_player:
		_auth_failure(_Error.local(_Error.Kind.AUTH, "realtime_connect", "player_mismatch"))
		return
	player_id = frame["player_id"]
	session_epoch = frame["session_epoch"]
	link.phase = _Link.Phase.READY
	_connected_once = true
	_reconnecting = false
	reconnect_attempt = 0
	reconnect_delay_ms = 0
	last_error = null
	_next_ping_ms = _clock.ticks_ms() + PING_INTERVAL_MS
	_ping_nonce = ""
	_pong_deadline_ms = -1
	link_meter.reset()
	_set_state(State.READY)
	for sub: _Sub in _subs.values().duplicate():
		sub.resync_used = false
		_begin_rejoin(sub)
	_finish_attempt(_Result.success(_ready_info()))


func _on_joined(frame: Dictionary) -> void:
	var request: _Request = _pending.get(frame["request_id"])
	if request == null or request.kind != _Request.Kind.JOIN:
		# A join that was given up on (timed out) was answered after all: release what it created.
		ignored_frames += 1
		_send("Leave", _Frames.encode_leave(_Ids.uuid4(), frame["subscription_id"]))
		return
	if frame["target_kind"] != _Frames.TargetKind.SCENE or frame["target_id"] != request.scene_id:
		# Every pending call, this join included, is settled with the error.
		_protocol_failure(_Error.local(_Error.Kind.REALTIME, "realtime_join", "join_target_mismatch"))
		return
	_pending.erase(request.request_id)
	if request.rejoin:
		var known: _Sub = _subs.get(request.handle)
		if known == null:
			_send("Leave", _Frames.encode_leave(_Ids.uuid4(), frame["subscription_id"]))
			return
		known.server_id = frame["subscription_id"]
		_by_server_id[known.server_id] = known.handle
		return
	var sub := _Sub.new()
	sub.handle = frame["subscription_id"]
	sub.server_id = frame["subscription_id"]
	sub.plugin_id = request.plugin_id
	sub.module_id = request.module_id
	sub.scene_id = request.scene_id
	_subs[sub.handle] = sub
	_by_server_id[sub.server_id] = sub.handle
	request.waiter.complete(_Result.success(sub.handle))


func _on_left(frame: Dictionary) -> void:
	var request: _Request = _pending.get(frame["request_id"])
	if request == null or request.kind != _Request.Kind.LEAVE:
		ignored_frames += 1
		return
	_pending.erase(request.request_id)
	request.waiter.complete(_Result.success(null))


func _on_ack(frame: Dictionary) -> void:
	var request: _Request = _pending.get(frame["request_id"])
	if request == null or request.kind != _Request.Kind.INPUT:
		ignored_frames += 1
		return
	if frame["input_seq"] != str(request.seq):
		_protocol_failure(_Error.local(_Error.Kind.REALTIME, "realtime", "ack_sequence_mismatch"))
		return
	_pending.erase(request.request_id)
	link_meter.sample(_clock.ticks_ms() - request.sent_ms)
	var sub: _Sub = _subs.get(request.handle)
	if sub != null:
		sub.in_flight = maxi(0, sub.in_flight - 1)
	var status: int = frame["status"]
	request.pending.complete(_Result.success({"status": status, "input_seq": request.seq, "revision": frame["revision"]}))
	if sub == null:
		return
	if status == _Frames.AckStatus.APPLIED or status == _Frames.AckStatus.REPLAYED:
		sub.resync_used = false
	elif status == _Frames.AckStatus.RESYNC_REQUIRED:
		_resync(sub)


func _on_pong(frame: Dictionary) -> void:
	if _ping_nonce.is_empty() or frame["nonce"] != _ping_nonce:
		return
	_ping_nonce = ""
	link_meter.sample(_clock.ticks_ms() - _ping_sent_ms)


func _on_snapshot(frame: Dictionary) -> void:
	var handle: Variant = _by_server_id.get(frame["subscription_id"])
	if handle == null or not (frame["payload"] is Dictionary):
		ignored_frames += 1
		return
	var sub: _Sub = _subs[handle]
	var epoch := _Frames.counter_value(frame["stream_epoch"])
	var revision := _Frames.counter_value(frame["revision"])
	var known: Variant = sub.fences.get(frame["resource_id"])
	if known != null and (epoch < known[0] or (epoch == known[0] and revision <= known[1])):
		return
	sub.fences[frame["resource_id"]] = [epoch, revision]
	sub.resync_used = false
	snapshot.emit(sub.handle, frame["resource_id"], frame["message_type"], frame["payload"])


func _on_error(frame: Dictionary) -> void:
	var code: int = frame["code"]
	if code == _Frames.ErrorCode.AUTHENTICATION_FAILED:
		_auth_failure(_Error.local(_Error.Kind.AUTH, "realtime", "authentication_failed"))
		return
	if code == _Frames.ErrorCode.UNSUPPORTED_PROTOCOL:
		_protocol_failure(_Error.local(_Error.Kind.REALTIME, "realtime", "unsupported_protocol"))
		return
	var kind: int = _Error.Kind.BACKPRESSURE if (code == _Frames.ErrorCode.PAYLOAD_TOO_LARGE or code == _Frames.ErrorCode.CAPACITY_EXCEEDED) else _Error.Kind.REALTIME
	var error := _Error.local(kind, "realtime", _REASONS[code])
	error.retryable = frame["retryable"]
	var request: _Request = _pending.get(frame["request_id"]) if frame["request_id"] != "" else null
	if request == null:
		last_error = error
		return
	_pending.erase(request.request_id)
	match request.kind:
		_Request.Kind.JOIN:
			if request.rejoin:
				_lose(_subs.get(request.handle), _REASONS[code])
			else:
				request.waiter.complete(_Result.failure(error))
		_Request.Kind.LEAVE:
			request.waiter.complete(_Result.failure(error))
		_Request.Kind.INPUT:
			var sub: _Sub = _subs.get(request.handle)
			if sub != null:
				sub.in_flight = maxi(0, sub.in_flight - 1)
			request.pending.complete(_Result.failure(error))
			if code == _Frames.ErrorCode.RESYNC_REQUIRED and sub != null:
				_resync(sub)


# --- Losing the link --------------------------------------------------------------


func _on_closed(link: _Link) -> void:
	var failure_text: String = link.socket.failure()
	if _PROTOCOL_FAILURES.has(failure_text):
		_protocol_failure(_Error.local(_Error.Kind.REALTIME, "realtime", failure_text))
		return
	if link.phase != _Link.Phase.READY:
		var reason := "socket_closed" if failure_text.is_empty() else failure_text
		_fail_attempt(_Error.local(_Error.Kind.NETWORK if reason == "connect_failed" else _Error.Kind.REALTIME, "realtime_connect", reason))
		return
	if link.socket.close_code() == 4100 and link.socket.close_reason() == "idle_timeout":
		_report_closed("idle_timeout", 4100)
		_link = null
		_settle_lost_link("socket_closed")
		_close_terminal(CloseReason.IDLE_TIMEOUT, last_error, 1000, "idle")
	else:
		_lose_link("socket_closed", link.socket.close_code())


## A ready link is gone but the client is still wanted: settle what was in flight and reconnect.
func _lose_link(reason: String, close_code: int) -> void:
	_report_closed(reason, close_code)
	_link = null
	_settle_lost_link(reason)
	_reconnecting = true
	_schedule_reconnect()


func _settle_lost_link(reason: String) -> void:
	var lost := _Error.local(_Error.Kind.REALTIME, "realtime", reason)
	_clear_requests(lost, _Error.local(_Error.Kind.UNKNOWN_OUTCOME, "realtime_input", reason))
	_mark_subs_recovering()
	last_error = lost


func _fail_attempt(error: RefCounted) -> void:
	var link := _link
	_link = null
	if link != null:
		link.socket.close(1000, "connect failed")
		_report_closed(error.reason, 1000)
	last_error = error
	if error.kind == _Error.Kind.AUTH:
		_auth_failure(error)
		return
	if _reconnecting and error.kind != _Error.Kind.CANCELLED:
		_schedule_reconnect()
	else:
		close_reason = CloseReason.CONNECT_FAILED if _connected_once else CloseReason.NONE
		_set_state(State.CLOSED if _connected_once else State.IDLE)
	_finish_attempt(_Result.failure(error))


func _schedule_reconnect() -> void:
	if reconnect_attempt >= MAX_RECONNECT_ATTEMPTS:
		_close_terminal(CloseReason.RECONNECT_EXHAUSTED, last_error, 1000, "gave up")
		return
	reconnect_attempt += 1
	var doubled := mini(_reconnect_base * (1 << mini(reconnect_attempt - 1, 5)), MAX_RECONNECT_DELAY_MS)
	var unit: float = float(_random.call()) if _random.is_valid() else _rng.randf()
	var jitter := int(floor(doubled * clampf(unit, 0.0, 0.999999)))
	reconnect_delay_ms = mini(MAX_RECONNECT_DELAY_MS, doubled + jitter)
	_reconnect_at_ms = _clock.ticks_ms() + reconnect_delay_ms
	_set_state(State.RECONNECTING)


## The server refused the session: end for good and ask the game to sign in again.
func _auth_failure(error: RefCounted) -> void:
	reauth_required = true
	_close_terminal(CloseReason.REAUTH_REQUIRED, error, 4001, "authentication failed")


## The protocol was broken: end for good.
func _protocol_failure(error: RefCounted) -> void:
	_close_terminal(CloseReason.PROTOCOL, error, 4002, "protocol")


## Ends the client in `CLOSED`: closes the socket, settles every pending call with [param error], and
## keeps the scenes (except after a local disconnect) so a later connect joins them again.
func _close_terminal(reason: int, error: RefCounted, close_code: int, close_text: String) -> void:
	var link := _link
	_link = null
	if link != null:
		link.socket.close(close_code, close_text)
		_report_closed(error.reason, close_code)
	_clear_requests(error, error)
	_mark_subs_recovering()
	_reconnecting = false
	_reconnect_at_ms = -1
	close_reason = reason
	if reason != CloseReason.LOCAL:
		last_error = error
	_set_state(State.CLOSED)
	_finish_attempt(_Result.failure(error))


func _finish_attempt(result: RefCounted) -> void:
	if not _attempting:
		return
	var waiter := _attempt_waiter
	_attempting = false
	_attempt_waiter = null
	if waiter != null:
		waiter.complete(result)


## Settles every pending call. Joins and leaves get [param wait_error], inputs [param input_error]; a
## join that only re-establishes a known scene has nobody waiting.
func _clear_requests(wait_error: RefCounted, input_error: RefCounted) -> void:
	var requests: Array = _pending.values()
	_pending.clear()
	for request: _Request in requests:
		match request.kind:
			_Request.Kind.JOIN:
				if not request.rejoin:
					request.waiter.complete(_Result.failure(wait_error))
			_Request.Kind.LEAVE:
				request.waiter.complete(_Result.failure(wait_error))
			_Request.Kind.INPUT:
				request.pending.complete(_Result.failure(input_error))
	for sub: _Sub in _subs.values():
		sub.in_flight = 0


func _expire_requests(now: int) -> void:
	for request: _Request in _pending.values():
		if request.deadline_ms < 0 or now < request.deadline_ms:
			continue
		_pending.erase(request.request_id)
		var error := _Error.local(_Error.Kind.TIMEOUT, "realtime", "request_timeout")
		if request.kind == _Request.Kind.JOIN and request.rejoin:
			_lose(_subs.get(request.handle), "request_timeout")
		else:
			request.waiter.complete(_Result.failure(error))


# --- Subscriptions that must be joined again ----------------------------------------


## After a lost link no subscription is valid any more: every scene waits for the next `Ready`.
func _mark_subs_recovering() -> void:
	_by_server_id.clear()
	for sub: _Sub in _subs.values():
		_reset_sub(sub)


func _reset_sub(sub: _Sub) -> void:
	sub.server_id = ""
	sub.last_seq = 0
	sub.in_flight = 0
	sub.fences.clear()


## The server needs this scene joined again from scratch (`ResyncRequired`). Only once per stretch of
## trouble: a second one before any input or state got through ends the subscription.
func _resync(sub: _Sub) -> void:
	if not _is_ready() or sub.server_id.is_empty():
		return
	if sub.resync_used:
		_lose(sub, "resync_exhausted")
		return
	sub.resync_used = true
	_begin_rejoin(sub)


func _begin_rejoin(sub: _Sub) -> void:
	_settle_inputs_of(sub, _Error.local(_Error.Kind.UNKNOWN_OUTCOME, "realtime_input", "resync"))
	_by_server_id.erase(sub.server_id)
	_reset_sub(sub)
	var request_id := _Ids.uuid4()
	var request := _Request.new()
	request.kind = _Request.Kind.JOIN
	request.request_id = request_id
	request.handle = sub.handle
	request.rejoin = true
	request.plugin_id = sub.plugin_id
	request.module_id = sub.module_id
	request.scene_id = sub.scene_id
	request.deadline_ms = _clock.ticks_ms() + REQUEST_TIMEOUT_MS
	_pending[request_id] = request
	if not _send("Join", _Frames.encode_join(request_id, sub.plugin_id, sub.module_id, sub.scene_id)):
		_pending.erase(request_id)
		_lose(sub, "send_failed")


func _settle_inputs_of(sub: _Sub, error: RefCounted) -> void:
	for request: _Request in _pending.values():
		if request.kind == _Request.Kind.INPUT and request.handle == sub.handle:
			_pending.erase(request.request_id)
			request.pending.complete(_Result.failure(error))
	sub.in_flight = 0


## Gives up a scene the server will not take back: it is reported through `subscription_lost`.
func _lose(sub: _Sub, reason: String) -> void:
	if sub == null:
		return
	_settle_inputs_of(sub, _Error.local(_Error.Kind.UNKNOWN_OUTCOME, "realtime_input", reason))
	_forget(sub)
	_lost_handles[sub.handle] = true
	subscription_lost.emit(sub.handle, reason)


func _forget(sub: _Sub) -> void:
	_settle_inputs_of(sub, _Error.local(_Error.Kind.UNKNOWN_OUTCOME, "realtime_input", "left"))
	_by_server_id.erase(sub.server_id)
	_subs.erase(sub.handle)


# --- Helpers ----------------------------------------------------------------------


## Listens to the session from the first connect until a deliberate disconnect: a link must never outlive
## the player it was opened for. (Listening only while needed also keeps client and session from holding
## each other alive after a reconfigure.)
func _watch_session() -> void:
	if not _session.state_changed.is_connected(_on_session_state):
		_session.state_changed.connect(_on_session_state)


func _unwatch_session() -> void:
	if _session.state_changed.is_connected(_on_session_state):
		_session.state_changed.disconnect(_on_session_state)


func _on_session_state(_status: int) -> void:
	if _scope_player.is_empty():
		return
	if _session.player_id != _scope_player or _session.status == _Session.Status.SIGNED_OUT or _session.status == _Session.Status.BANNED:
		disconnect_realtime()


func _is_ready() -> bool:
	return state == State.READY and _link != null and _link.phase == _Link.Phase.READY


func _send(frame: String, text: String) -> bool:
	if text.is_empty() or _link == null or _link.socket.send_text(text) != OK:
		return false
	var bytes := text.to_utf8_buffer().size()
	link_meter.count_sent(bytes)
	if _reporting():
		diagnostics.report({"kind": "frame_sent", "frame": frame, "bytes": bytes})
	return true


func _reporting() -> bool:
	return diagnostics != null and diagnostics.active()


func _report_closed(reason: String, close_code: int) -> void:
	if _reporting():
		diagnostics.report({"kind": "realtime_closed", "reason": reason, "close_code": close_code})


static func _frame_name(frame_type: int) -> String:
	return String(_Frames.FrameType.find_key(frame_type)).to_pascal_case()


func _set_state(next: int) -> void:
	if state != next:
		var before := state
		state = next
		if _reporting():
			diagnostics.report({"kind": "realtime_state", "from": _state_name(before), "to": _state_name(next)})
		state_changed.emit(next)


static func _state_name(value: int) -> String:
	return String(State.find_key(value)).to_lower()


func _ready_info() -> Dictionary:
	return {"player_id": player_id, "session_epoch": session_epoch}


func _wait(waiter: _Waiter) -> RefCounted:
	if waiter.finished:
		return waiter.result
	return await waiter.done


func _fail(kind: int, operation: String, reason: String) -> RefCounted:
	return _Result.failure(_Error.local(kind, operation, reason))


func _not_ready(operation: String) -> RefCounted:
	var result := _fail(_Error.Kind.REALTIME, operation, "connection_not_ready")
	result.error.retryable = true
	return result
