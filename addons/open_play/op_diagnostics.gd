extends RefCounted
## Reports what the SDK does to one listener of the game: for a log file, a support screen or a debug overlay.
##
## Set the listener with `OpenPlay.set_diagnostics(callable)`. It is called with one `Dictionary` per event:
##
## - `{kind: "request", operation, status, duration_ms, code}`: one HTTP attempt ended. `status` is 0 when no answer
##   came, `code` is the code of the server's answer (`RATE_LIMITED`) or the kind of the failure (`NETWORK`),
##   empty when the call worked.
## - `{kind: "retry", operation, attempt, code, delay_ms}`: the call is made again after `delay_ms`; `attempt` is the
##   number of the attempt that comes next.
## - `{kind: "deprecated", operation}`: the server marks this call as deprecated (reported once per operation).
## - `{kind: "realtime_state", from, to}`: the realtime client changed its state.
## - `{kind: "frame_sent" | "frame_received", frame, bytes}`: one realtime frame, by its type and size.
## - `{kind: "realtime_closed", reason, close_code}`: a realtime connection ended.
##
## An event never holds a token, a body, a password or the id of a player, a room or a scene: `operation` is the
## method and the path with every id replaced by `{id}` and without the query. An error inside the listener does not
## disturb the SDK. Do not call the SDK from inside the listener.

const _Ids = preload("op_ids.gd")

## The longest word of a path that is taken for a name; anything longer could be a secret.
const _MAX_WORD := 24

var _listener: Callable = Callable()
var _deprecated := {}


## Sets the listener; an invalid (empty) callable removes it.
func listen(listener: Callable) -> void:
	_listener = listener


## True while somebody listens.
func active() -> bool:
	return _listener.is_valid()


## Calls the listener with one event.
func report(event: Dictionary) -> void:
	if _listener.is_valid():
		_listener.call(event)


## Reports a deprecated operation, the first time it is seen.
func report_deprecated(operation: String) -> void:
	if active() and not _deprecated.has(operation):
		_deprecated[operation] = true
		report({"kind": "deprecated", "operation": operation})


## The method and the path without ids, secrets and query: `GET /v1/plugins/{id}/x`.
static func operation(method: String, path: String) -> String:
	var parts := PackedStringArray()
	for segment in path.split("?")[0].split("/"):
		parts.append(segment if segment.is_empty() or _is_name(segment) else "{id}")
	return "%s %s" % [method, "/".join(parts)]


## The code of an `OpError`: what the server answered, or the kind of the failure when it answered nothing.
static func code_of(error: RefCounted) -> String:
	return error.code_name() if error.code != 0 else error.kind_name()


## True for a word of a route or a message id. Ids, codes and tokens hold digits first, capitals or long runs.
static func _is_name(segment: String) -> bool:
	if _Ids.is_uuid(segment):
		return false
	for word in segment.replace(".", "-").replace("_", "-").split("-"):
		if word.is_empty() or word.length() > _MAX_WORD:
			return false
		for i in word.length():
			var c := word.unicode_at(i)
			var letter := c >= 0x61 and c <= 0x7A
			if not letter and not (i > 0 and c >= 0x30 and c <= 0x39):
				return false
	return true
