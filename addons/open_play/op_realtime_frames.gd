extends RefCounted
## The realtime wire format: five client frames are written, the server frames the SDK acts on are read.
##
## Every frame is one JSON object sent as one WebSocket text message. The `type` field is PascalCase,
## every other field is camelCase, and every frame of the client carries `protocolVersion: 1`.
## Counters (`sessionEpoch`, `inputSeq`, `revision`, `streamEpoch`, `authorityGeneration`) travel as
## canonical decimal text, never as JSON numbers: a number above 2^53 would lose digits.
##
## Writing returns the frame text, or an empty string when an argument is something the server would
## refuse (a malformed id, a negative or non-canonical counter, a float in the payload, a frame over
## the size limit). Nothing is sent in that case, so a bad call can never cost a sequence number.
##
## Reading returns an `OpResult`. A frame that breaks the contract (bad JSON, an unknown `type`, an
## unknown or missing field, a wrong type, a counter that is negative or not canonical) is a
## `CONTRACT` error whose `reason` names the problem; the client treats it as a protocol failure.
## The server frames `CommandResult`, `DurableRecovery` and `DurableEvent` are read but carry no data
## for this client (it never sends commands and never joins a durable stream): they decode to
## `FrameType.IGNORED`.
##
## The field names and limits follow `crates/crx-application/src/realtime_protocol.rs`.

const _Json = preload("op_json.gd")
const _Ids = preload("op_ids.gd")
const _Result = preload("op_result.gd")
const _Error = preload("op_error.gd")

## The protocol major the SDK speaks (`protocolVersion` of every client frame).
const PROTOCOL_VERSION := 1
## The WebSocket sub-protocol the SDK asks for and the server selects.
const SUBPROTOCOL := "openplay.realtime.v1"
## Largest first frame (`Authenticate`), in bytes.
const MAX_AUTH_FRAME_BYTES := 4096
## Largest client frame after authentication, in bytes.
const MAX_CLIENT_FRAME_BYTES := 16384
## Largest server frame the SDK reads, in bytes.
const MAX_SERVER_FRAME_BYTES := 262144

const _MAX_TICKET_LENGTH := 4096
const _MAX_IDENTIFIER_LENGTH := 96
const _MAX_NONCE_LENGTH := 128
const _MAX_MESSAGE_TYPE_LENGTH := 256
const _MAX_SCHEMA_VERSION := 4294967295

## What a decoded server frame is.
enum FrameType {
	## Authentication finished: `Ready`.
	READY,
	## A join was authorized: `Joined`.
	JOINED,
	## A subscription was released: `Left`.
	LEFT,
	## An input was answered: `Ack`.
	ACK,
	## Recipient-safe state of a scene: `Snapshot`.
	SNAPSHOT,
	## Answer to a `Ping`: `Pong`.
	PONG,
	## A typed failure: `Error`.
	ERROR,
	## A valid frame this client has no use for (`CommandResult`, `DurableRecovery`, `DurableEvent`).
	IGNORED,
}

## Outcome of one input (`Ack.status`).
enum AckStatus {
	## The input advanced the state.
	APPLIED,
	## The same input had already been applied.
	REPLAYED,
	## The sequence is older than the writer's current one.
	STALE,
	## The same sequence arrived with different content.
	MISMATCH,
	## The sequence has a gap: join again for a fresh state.
	RESYNC_REQUIRED,
}

## Machine code of an `Error` frame.
enum ErrorCode {
	## The frame was not legal in this phase of the connection.
	UNEXPECTED_FRAME,
	## The protocol major is not supported.
	UNSUPPORTED_PROTOCOL,
	## The frame or its payload was invalid.
	INVALID_PAYLOAD,
	## The ticket or the session behind it was refused, expired or revoked.
	AUTHENTICATION_FAILED,
	## The target, module or action is not allowed.
	PERMISSION_DENIED,
	## A frame or body size budget was exceeded.
	PAYLOAD_TOO_LARGE,
	## A rate or capacity budget was exhausted.
	CAPACITY_EXCEEDED,
	## A dependency of the server was unavailable.
	UNAVAILABLE,
	## The sequence or cursor is lost: join again for a fresh state.
	RESYNC_REQUIRED,
}

## What a join target is (`Joined.target.kind`).
enum TargetKind {
	## The player's private channel.
	PLAYER_SELF,
	## A server-authorized room.
	ROOM,
	## A server-authorized scene.
	SCENE,
	## A host-issued interest set.
	INTEREST_SET,
}

const _FRAME_TYPES := {
	"Ready": FrameType.READY,
	"Joined": FrameType.JOINED,
	"Left": FrameType.LEFT,
	"Ack": FrameType.ACK,
	"Snapshot": FrameType.SNAPSHOT,
	"Pong": FrameType.PONG,
	"Error": FrameType.ERROR,
	"CommandResult": FrameType.IGNORED,
	"DurableRecovery": FrameType.IGNORED,
	"DurableEvent": FrameType.IGNORED,
}

const _ACK_STATUSES := {
	"Applied": AckStatus.APPLIED,
	"Replayed": AckStatus.REPLAYED,
	"Stale": AckStatus.STALE,
	"Mismatch": AckStatus.MISMATCH,
	"ResyncRequired": AckStatus.RESYNC_REQUIRED,
}

const _ERROR_CODES := {
	"UnexpectedFrame": ErrorCode.UNEXPECTED_FRAME,
	"UnsupportedProtocol": ErrorCode.UNSUPPORTED_PROTOCOL,
	"InvalidPayload": ErrorCode.INVALID_PAYLOAD,
	"AuthenticationFailed": ErrorCode.AUTHENTICATION_FAILED,
	"PermissionDenied": ErrorCode.PERMISSION_DENIED,
	"PayloadTooLarge": ErrorCode.PAYLOAD_TOO_LARGE,
	"CapacityExceeded": ErrorCode.CAPACITY_EXCEEDED,
	"Unavailable": ErrorCode.UNAVAILABLE,
	"ResyncRequired": ErrorCode.RESYNC_REQUIRED,
}

const _TARGET_KINDS := {
	"PlayerSelf": TargetKind.PLAYER_SELF,
	"Room": TargetKind.ROOM,
	"Scene": TargetKind.SCENE,
	"InterestSet": TargetKind.INTEREST_SET,
}


# --- Counters ---------------------------------------------------------------


## True when [param text] is a canonical counter: decimal digits only, no leading zero (except `"0"`),
## no sign, no space, and not above the largest signed 64-bit integer.
static func is_counter(text: String) -> bool:
	return _Reader.is_counter(text)


## Reads a canonical counter as an `int`. Only call it on text that passed [method is_counter].
static func counter_value(text: String) -> int:
	return text.to_int()


# --- Writing the client frames ------------------------------------------------


## The first frame of a connection: `Authenticate` with the one-use ticket.
##
## [param ticket] is 1 to 4096 printable ASCII characters. Returns the frame text, at most 4 KiB, or an
## empty string for an unusable ticket.
static func encode_authenticate(ticket: String) -> String:
	if not _Ids.is_token_text(ticket, _MAX_TICKET_LENGTH):
		return ""
	return _finish({"type": "Authenticate", "protocolVersion": PROTOCOL_VERSION, "ticket": ticket}, MAX_AUTH_FRAME_BYTES)


## A `Join` of one scene.
##
## [param request_id] is a fresh UUID the server echoes in `Joined` or `Error`. [param plugin_id] and
## [param module_id] name the realtime module (`relay` and `relay.channel` for a relay room).
## [param scene_id] is the UUID of the scene. Returns the frame text, or an empty string for a bad argument.
static func encode_join(request_id: String, plugin_id: String, module_id: String, scene_id: String) -> String:
	if not _Ids.is_uuid(request_id) or not _is_identifier(plugin_id) or not _is_identifier(module_id) or not _Ids.is_uuid(scene_id):
		return ""
	return _finish({
		"type": "Join",
		"protocolVersion": PROTOCOL_VERSION,
		"requestId": request_id.to_lower(),
		"pluginId": plugin_id,
		"moduleId": module_id,
		"target": {"kind": "Scene", "sceneId": scene_id.to_lower()},
	}, MAX_CLIENT_FRAME_BYTES)


## A `Leave` of one subscription. [param subscription_id] is the UUID the server gave in `Joined`.
## Returns the frame text, or an empty string for a bad argument.
static func encode_leave(request_id: String, subscription_id: String) -> String:
	if not _Ids.is_uuid(request_id) or not _Ids.is_uuid(subscription_id):
		return ""
	return _finish({
		"type": "Leave",
		"protocolVersion": PROTOCOL_VERSION,
		"requestId": request_id.to_lower(),
		"subscriptionId": subscription_id.to_lower(),
	}, MAX_CLIENT_FRAME_BYTES)


## An `Input` for a joined module.
##
## [param session_epoch] is the epoch of the socket (`Ready.sessionEpoch`), given back unchanged.
## [param input_seq] is the sequence of this input within its subscription. [param payload] is the
## module's input object; it goes through `OpJson`, which refuses floats. Returns the frame text (at most
## 16 KiB), or an empty string for a bad argument, a negative or non-canonical counter, a float in the
## payload or an oversized frame.
static func encode_input(request_id: String, plugin_id: String, module_id: String, message_type: String, schema_version: int, subscription_id: String, session_epoch: String, input_seq: int, payload: Dictionary) -> String:
	if not _Ids.is_uuid(request_id) or not _Ids.is_uuid(subscription_id):
		return ""
	if not _is_identifier(plugin_id) or not _is_identifier(module_id) or not _is_identifier(message_type):
		return ""
	if schema_version < 1 or schema_version > _MAX_SCHEMA_VERSION:
		return ""
	if not is_counter(session_epoch) or input_seq < 0:
		return ""
	return _finish({
		"type": "Input",
		"protocolVersion": PROTOCOL_VERSION,
		"requestId": request_id.to_lower(),
		"pluginId": plugin_id,
		"moduleId": module_id,
		"messageType": message_type,
		"schemaVersion": schema_version,
		"subscriptionId": subscription_id.to_lower(),
		"sessionEpoch": session_epoch,
		"inputSeq": str(input_seq),
		"payload": payload,
	}, MAX_CLIENT_FRAME_BYTES)


## A `Ping`. [param nonce] is 1 to 128 printable ASCII characters the server echoes in `Pong`; an empty
## string leaves the field out. Returns the frame text, or an empty string for a bad nonce.
static func encode_ping(nonce: String = "") -> String:
	var frame := {"type": "Ping", "protocolVersion": PROTOCOL_VERSION}
	if nonce != "":
		if not _Ids.is_token_text(nonce, _MAX_NONCE_LENGTH):
			return ""
		frame["nonce"] = nonce
	return _finish(frame, MAX_CLIENT_FRAME_BYTES)


# --- Reading the server frames -------------------------------------------------


## Reads one server frame from its text.
##
## Returns an `OpResult`. On success the value is a `Dictionary` with a `type` (a [enum FrameType]) and
## the fields of that frame, with the wire names in snake_case:
## - `READY`: `protocol_version` (int), `connection_id`, `player_id`, `session_epoch`, `authority_generation`
## - `JOINED`: `request_id`, `subscription_id`, `target_kind` ([enum TargetKind]), `target_id` (empty for `PLAYER_SELF`)
## - `LEFT`: `request_id`, `subscription_id`
## - `ACK`: `request_id`, `input_seq`, `status` ([enum AckStatus]), `revision` (empty when the frame has none)
## - `SNAPSHOT`: `subscription_id`, `resource_id`, `message_type`, `schema_version` (int), `stream_epoch`,
##   `revision`, `payload` (any JSON value)
## - `PONG`: `nonce` (empty when the frame has none)
## - `ERROR`: `request_id` (empty when the frame has none), `code` ([enum ErrorCode]), `retryable` (bool)
## - `IGNORED`: `name`, the wire `type` of the frame
##
## Ids are lower-cased UUID text and every counter is canonical, non-negative decimal text (see
## [method is_counter]). On failure the error is `CONTRACT` and its `reason` names the problem.
static func decode(text: String) -> RefCounted:
	if text.to_utf8_buffer().size() > MAX_SERVER_FRAME_BYTES:
		return _refuse("frame_too_large")
	var parsed := _Json.parse(text, MAX_SERVER_FRAME_BYTES)
	if not parsed["ok"]:
		return _refuse("frame_invalid")
	var root: Variant = parsed["value"]
	if not (root is Dictionary):
		return _refuse("frame_not_object")
	var type_name: Variant = root.get("type")
	if typeof(type_name) != TYPE_STRING:
		return _refuse("frame_type_missing")
	if not _FRAME_TYPES.has(type_name):
		return _refuse("frame_type_unknown")
	var kind: int = _FRAME_TYPES[type_name]
	var reader := _Reader.new(root)
	var frame := {"type": kind}
	match kind:
		FrameType.READY:
			reader.exact(["type", "protocolVersion", "connectionId", "playerId", "sessionEpoch", "authorityGeneration"])
			frame["protocol_version"] = reader.integer("protocolVersion", 0, 65535)
			frame["connection_id"] = reader.uuid("connectionId")
			frame["player_id"] = reader.uuid("playerId")
			frame["session_epoch"] = reader.counter("sessionEpoch", false)
			frame["authority_generation"] = reader.counter("authorityGeneration", false)
		FrameType.JOINED:
			reader.exact(["type", "requestId", "subscriptionId", "target"])
			frame["request_id"] = reader.uuid("requestId")
			frame["subscription_id"] = reader.uuid("subscriptionId")
			var target := reader.target("target")
			frame["target_kind"] = target.get("kind", TargetKind.PLAYER_SELF)
			frame["target_id"] = target.get("id", "")
		FrameType.LEFT:
			reader.exact(["type", "requestId", "subscriptionId"])
			frame["request_id"] = reader.uuid("requestId")
			frame["subscription_id"] = reader.uuid("subscriptionId")
		FrameType.ACK:
			reader.exact(["type", "requestId", "inputSeq", "status"], ["revision"])
			frame["request_id"] = reader.uuid("requestId")
			frame["input_seq"] = reader.counter("inputSeq", false, 1)
			frame["status"] = reader.enum_value("status", _ACK_STATUSES, "ack_status_unknown")
			frame["revision"] = reader.counter("revision", true)
		FrameType.SNAPSHOT:
			reader.exact(["type", "subscriptionId", "resourceId", "messageType", "schemaVersion", "streamEpoch", "revision", "payload"])
			frame["subscription_id"] = reader.uuid("subscriptionId")
			frame["resource_id"] = reader.uuid("resourceId")
			frame["message_type"] = reader.text("messageType", _MAX_MESSAGE_TYPE_LENGTH)
			frame["schema_version"] = reader.integer("schemaVersion", 1, _MAX_SCHEMA_VERSION)
			frame["stream_epoch"] = reader.counter("streamEpoch", false)
			frame["revision"] = reader.counter("revision", false)
			frame["payload"] = root.get("payload")
		FrameType.PONG:
			reader.exact(["type"], ["nonce"])
			frame["nonce"] = reader.nonce("nonce")
		FrameType.ERROR:
			reader.exact(["type", "code", "retryable"], ["requestId"])
			frame["request_id"] = reader.optional_uuid("requestId")
			frame["code"] = reader.enum_value("code", _ERROR_CODES, "error_code_unknown")
			frame["retryable"] = reader.boolean("retryable")
		FrameType.IGNORED:
			frame["name"] = String(type_name)
	if reader.reason != "":
		return _refuse(reader.reason)
	return _Result.success(frame)


# --- Internals -----------------------------------------------------------------


## Reads the fields of one JSON object and remembers the first problem. A failed read returns an empty
## value; the caller checks [member reason] once, after reading every field.
class _Reader:
	var root: Dictionary = {}
	var reason := ""

	func _init(source: Dictionary) -> void:
		root = source

	static func is_counter(text: String) -> bool:
		var parsed := _Json.parse_i64_text(text)
		return parsed["ok"] and parsed["value"] >= 0

	func fail(why: String) -> void:
		if reason == "":
			reason = why

	## The object has every key of [param required] and no key outside [param required] and [param optional].
	func exact(required: Array, optional: Array = []) -> void:
		for key in root:
			if not required.has(key) and not optional.has(key):
				fail("field_unknown")
				return
		for key in required:
			if not root.has(key):
				fail("field_missing")
				return

	func uuid(key: String) -> String:
		var value: Variant = root.get(key)
		if typeof(value) != TYPE_STRING or not _Ids.is_uuid(value):
			fail("uuid_invalid")
			return ""
		return String(value).to_lower()

	func optional_uuid(key: String) -> String:
		if not root.has(key) or root[key] == null:
			return ""
		return uuid(key)

	## A canonical counter as text. With [param optional] a missing or `null` field is "none" (an empty string).
	func counter(key: String, optional: bool, minimum: int = 0) -> String:
		if optional and (not root.has(key) or root[key] == null):
			return ""
		var value: Variant = root.get(key)
		if typeof(value) != TYPE_STRING or not _Reader.is_counter(value) or value.to_int() < minimum:
			fail("counter_invalid")
			return ""
		return value

	func integer(key: String, minimum: int, maximum: int) -> int:
		var value: Variant = root.get(key)
		if typeof(value) != TYPE_INT or value < minimum or value > maximum:
			fail("field_invalid")
			return 0
		return value

	func text(key: String, maximum: int) -> String:
		var value: Variant = root.get(key)
		if typeof(value) != TYPE_STRING or value.is_empty() or value.length() > maximum:
			fail("field_invalid")
			return ""
		for i in value.length():
			var c: int = value.unicode_at(i)
			if c < 0x20 or c == 0x7F:
				fail("field_invalid")
				return ""
		return value

	func boolean(key: String) -> bool:
		var value: Variant = root.get(key)
		if typeof(value) != TYPE_BOOL:
			fail("field_invalid")
			return false
		return value

	func nonce(key: String) -> String:
		if not root.has(key) or root[key] == null:
			return ""
		var value: Variant = root[key]
		if typeof(value) != TYPE_STRING or not _Ids.is_token_text(value, _MAX_NONCE_LENGTH):
			fail("nonce_invalid")
			return ""
		return value

	func enum_value(key: String, table: Dictionary, why: String) -> int:
		var value: Variant = root.get(key)
		if typeof(value) != TYPE_STRING or not table.has(value):
			fail(why)
			return 0
		return table[value]

	## A join target: `{kind, id}` ([enum TargetKind] and the UUID, empty for `PLAYER_SELF`).
	func target(key: String) -> Dictionary:
		var value: Variant = root.get(key)
		if not (value is Dictionary):
			fail("target_invalid")
			return {}
		var kind_name: Variant = value.get("kind")
		if typeof(kind_name) != TYPE_STRING or not _TARGET_KINDS.has(kind_name):
			fail("target_kind_unknown")
			return {}
		var kind: int = _TARGET_KINDS[kind_name]
		var inner := _Reader.new(value)
		var id := ""
		match kind:
			TargetKind.PLAYER_SELF:
				inner.exact(["kind"])
			TargetKind.ROOM:
				inner.exact(["kind", "roomId"])
				id = inner.uuid("roomId")
			TargetKind.SCENE:
				inner.exact(["kind", "sceneId"])
				id = inner.uuid("sceneId")
			TargetKind.INTEREST_SET:
				inner.exact(["kind", "interestSetId"])
				id = inner.uuid("interestSetId")
		if inner.reason != "":
			fail(inner.reason)
			return {}
		return {"kind": kind, "id": id}


## `[A-Za-z0-9._:-]{1,96}`: what a plugin id, module id or message type may be.
static func _is_identifier(text: String) -> bool:
	if text.is_empty() or text.length() > _MAX_IDENTIFIER_LENGTH:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		var ok := (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x2E or c == 0x5F or c == 0x3A or c == 0x2D
		if not ok:
			return false
	return true


static func _finish(frame: Dictionary, limit: int) -> String:
	var encoded := _Json.encode(frame)
	if not encoded["ok"]:
		return ""
	var text: String = encoded["value"]
	if text.to_utf8_buffer().size() > limit:
		return ""
	return text


static func _refuse(reason: String) -> RefCounted:
	return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "realtime_frame", reason))
