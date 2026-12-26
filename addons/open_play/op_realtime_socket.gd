extends RefCounted
## The WebSocket seam of the realtime client.
##
## Everything above this class (`op_realtime.gd` and the relay helpers built on it) talks to the network
## only through these eight methods. The default implementation is `op_ws_socket.gd`, which wraps Godot's
## `WebSocketPeer`. Tests use a scripted socket (`tests/support/fake_socket.gd`); a game with its own
## networking stack provides a subclass.
##
## The seam is polled, not evented: `WebSocketPeer` does nothing until `poll()` is called, so the owner
## calls [method poll] every frame and then drains [method receive]. A subclass overrides every method.
##
## [codeblock]
## var socket := OpWsSocket.new()
## socket.connect_to("wss://studio.example.com/api/studio/v1/realtime/ws", "https://studio.example.com", "openplay.realtime.v1")
## while socket.ready_state() != OpRealtimeSocket.State.CLOSED:
##     socket.poll()
##     var text: Variant = socket.receive()
##     if text != null:
##         print(text)
## [/codeblock]

## Where a socket stands. The values are the ones of `WebSocketPeer.State`.
enum State {
	## The connection or the WebSocket handshake is still running.
	CONNECTING = 0,
	## The handshake finished; messages can be sent and received.
	OPEN = 1,
	## A close handshake is running.
	CLOSING = 2,
	## The socket is closed, or never opened. A new [method connect_to] starts again.
	CLOSED = 3,
}


## Starts connecting to [param url] (`ws://` or `wss://`, no query string).
##
## [param origin] is sent as the `Origin` header of the handshake on desktop and ignored on the web, where
## the browser sets it. [param protocol] is the one WebSocket sub-protocol asked for in
## `Sec-WebSocket-Protocol`; the server must select it, or the socket closes by itself.
## Returns `OK` when the connection attempt started, or an `Error` code (nothing was started).
func connect_to(_url: String, _origin: String, _protocol: String) -> int:
	push_error("OpRealtimeSocket.connect_to() must be overridden.")
	return ERR_UNCONFIGURED


## Moves the connection forward: handshake, incoming messages, answers to protocol pings, closing.
## Call it every frame. It does nothing once the socket is closed.
func poll() -> void:
	pass


## The state of the socket, one of [enum State].
func ready_state() -> int:
	return State.CLOSED


## Sends one text message. Returns `OK`, or an `Error` code when the socket is not open.
func send_text(_text: String) -> int:
	return ERR_UNCONFIGURED


## Takes the next received text message, or `null` when there is none. Binary messages are never
## returned: they are a protocol violation (see [method failure]).
func receive() -> Variant:
	return null


## Starts closing the socket with a WebSocket [param code] (1000, or 3000 to 4999) and a short
## [param reason]. Other codes are sent as 1000.
func close(_code: int, _reason: String) -> void:
	pass


## The close code the server sent, or -1 while the socket is not closed or closed without a close frame.
func close_code() -> int:
	return -1


## The close reason the server sent, or an empty string.
func close_reason() -> String:
	return ""


## The sub-protocol the server selected, or an empty string.
func selected_protocol() -> String:
	return ""


## Why the socket ended without the server closing it properly, or an empty string: `connect_failed` (the
## connection or the handshake never completed, for example a refused upgrade or a missing sub-protocol),
## `subprotocol_mismatch` (the server selected another sub-protocol than the requested one), `binary_message`
## or `invalid_utf8` (a message that breaks the protocol).
func failure() -> String:
	return ""
