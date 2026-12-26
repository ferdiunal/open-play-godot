extends "op_realtime_socket.gd"
## The default realtime socket: Godot's `WebSocketPeer` behind the `op_realtime_socket.gd` seam.
##
## - **Origin.** The server ties a realtime ticket to the `Origin` it was issued for and wants the same
##   `Origin` on the WebSocket upgrade. On desktop the socket writes it as a handshake header. On the
##   web the browser sets `Origin` itself and `WebSocketPeer` cannot add headers, so [member web] makes
##   the socket leave it out.
## - **Sub-protocol.** Only the sub-protocol the caller asked for is offered. The engine's own client already
##   refuses a handshake whose answer lacks it or names another one (the socket then ends closed, [method failure]
##   is `connect_failed`); the socket checks the selected sub-protocol once more after the handshake, as a
##   second line of defence, and closes at once with `subprotocol_mismatch` should the engine ever let one through.
## - **Text only.** A binary message, or text that is not valid UTF-8, ends the socket ([method failure]
##   is `binary_message` or `invalid_utf8`).
## - **Pings.** The server sends a protocol-level WebSocket `Ping` about every 5 seconds. `WebSocketPeer`
##   answers it with a `Pong` inside `poll()` by itself (verified in `tests/test_ws_socket.gd`); the game
##   and this class do nothing.
## - **No compression.** `WebSocketPeer` does not offer permessage-deflate, so the traffic is not compressed.
## - **Last words can be lost.** Observed with Godot 4.7.2: a text message that reaches the peer in the same
##   `poll()` as the server's close frame is dropped by the engine when it finishes closing, so a frame the
##   server sends right before it closes (for example an `Error`) may never be readable. The close code and
##   reason are always kept. The realtime client therefore never depends on a frame that precedes a close: a
##   plain close is a reconnect, and the reconnect's ticket request reports a refused session.

const _Ids = preload("op_ids.gd")
const _Json = preload("op_json.gd")

## Largest server message the socket accepts, in bytes (the protocol allows frames up to 256 KiB).
const MAX_MESSAGE_BYTES := 262144

## True in a Web export, where the browser sets `Origin` and the SDK must not.
var web := OS.has_feature("web")

var _peer := WebSocketPeer.new()
var _protocol := ""
var _started := false
var _verified := false
var _failure := ""


func connect_to(url: String, origin: String, protocol: String) -> int:
	_reset()
	if not _is_websocket_url(url) or not _Ids.is_token_text(protocol, 128):
		return ERR_INVALID_PARAMETER
	var headers := PackedStringArray()
	if not web and origin != "":
		if not _Ids.is_token_text(origin, 256):
			return ERR_INVALID_PARAMETER
		headers.append("Origin: " + origin)
	_peer = WebSocketPeer.new()
	_peer.supported_protocols = PackedStringArray([protocol])
	_peer.handshake_headers = headers
	_peer.inbound_buffer_size = MAX_MESSAGE_BYTES * 2
	var started := _peer.connect_to_url(url)
	if started != OK:
		_peer = WebSocketPeer.new()
		return started
	_protocol = protocol
	_started = true
	return OK


func poll() -> void:
	_peer.poll()
	var state := _peer.get_ready_state()
	if not _verified and state == WebSocketPeer.STATE_OPEN:
		if _peer.get_selected_protocol() != _protocol:
			_end("subprotocol_mismatch")
		else:
			_verified = true
	elif _started and not _verified and _failure == "" and state == WebSocketPeer.STATE_CLOSED:
		_failure = "connect_failed"


func ready_state() -> int:
	return _peer.get_ready_state()


func send_text(text: String) -> int:
	if _peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return ERR_UNCONFIGURED
	return _peer.send_text(text)


func receive() -> Variant:
	if _peer.get_available_packet_count() == 0:
		return null
	var packet := _peer.get_packet()
	if not _peer.was_string_packet():
		_end("binary_message")
		return null
	if packet.size() > MAX_MESSAGE_BYTES or not _Json.is_valid_utf8(packet):
		_end("invalid_utf8")
		return null
	return packet.get_string_from_utf8()


func close(code: int, reason: String) -> void:
	var state := _peer.get_ready_state()
	if state == WebSocketPeer.STATE_CONNECTING or state == WebSocketPeer.STATE_OPEN:
		_peer.close(_wire_close_code(code), reason.left(100))


func close_code() -> int:
	return _peer.get_close_code()


func close_reason() -> String:
	return _peer.get_close_reason()


func selected_protocol() -> String:
	return _peer.get_selected_protocol()


func failure() -> String:
	return _failure


func _reset() -> void:
	var state := _peer.get_ready_state()
	if state == WebSocketPeer.STATE_CONNECTING or state == WebSocketPeer.STATE_OPEN:
		_peer.close(1000, "")
	_protocol = ""
	_started = false
	_verified = false
	_failure = ""


## Ends the socket because the server broke the protocol; [param why] is kept for [method failure].
func _end(why: String) -> void:
	_failure = why
	_peer.close(4002, "protocol")


static func _is_websocket_url(url: String) -> bool:
	if not (url.begins_with("ws://") or url.begins_with("wss://")):
		return false
	if url.contains("?") or url.contains("#"):
		return false
	return _Ids.is_token_text(url, 2048)


## WebSocket close codes the engine accepts: 1000, or the application range 3000 to 4999.
static func _wire_close_code(code: int) -> int:
	if code == 1000 or (code >= 3000 and code <= 4999):
		return code
	return 1000
