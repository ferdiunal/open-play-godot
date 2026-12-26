extends RefCounted
## Typed SDK error.
##
## Every SDK call that can fail returns an `OpResult` whose `error` is one of
## these. An error never carries a token, a key, a password or a raw response
## body: only the safe fields below.
##
## Plugin endpoints answer with a JSON envelope
## `{"code": ..., "message": ..., "retryable": ..., "requestId": ..., "reason": ...}`.
## The SDK reads `code`, `reason`, `retryable` and `requestId` and drops
## `message` (it is for humans and may change between releases).

## Broad category of a failure.
enum Kind {
	## The connection failed before an answer arrived. A command may have been applied.
	NETWORK,
	## The call ran out of time.
	TIMEOUT,
	## The call was cancelled before it finished.
	CANCELLED,
	## The server answered with an error status.
	HTTP,
	## The session is missing, expired, or banned (HTTP 401, or a banned account).
	AUTH,
	## The answer did not match the expected contract, or the input was not sendable.
	CONTRACT,
	## The SDK was configured wrongly; nothing was sent.
	CONFIGURATION,
	## A command may or may not have been applied. Look it up or resend with the same key.
	UNKNOWN_OUTCOME,
	## A match ticket failed local verification; nothing was sent. See `reason`.
	TICKET,
	## The call is not allowed in the current local state (for example no assignment yet).
	STATE,
	## The realtime client had to refuse or drop a message to stay inside a send budget (the input
	## window is full, or the server answered `PayloadTooLarge` / `CapacityExceeded`). Nothing is
	## wrong with the connection; send less, or later.
	BACKPRESSURE,
	## The realtime connection or protocol failed: the socket closed, a frame broke the protocol, or
	## the server refused a join or an input. Read `reason`.
	REALTIME,
}

## Machine code of the server error envelope.
enum Code {
	## No envelope was present (for example a plain-text error).
	NONE,
	UNAUTHORIZED,
	FORBIDDEN,
	MODULE_DISABLED,
	NOT_FOUND,
	INVALID_ARGUMENT,
	## The `If-Match` version did not match the stored version.
	CONFLICT,
	IDEMPOTENCY_IN_FLIGHT,
	IDEMPOTENCY_MISMATCH,
	## A business rule rejected the command; read `reason`.
	UNPROCESSABLE,
	IDEMPOTENCY_EXPIRED,
	RATE_LIMITED,
	TENANT_UNAVAILABLE,
	INTERNAL,
	## The player account is banned (sign-in endpoints).
	ACCOUNT_BANNED,
	## A plugin command that opens a realtime scene named a plugin or module it may not use, or a plugin that is
	## not enabled in this environment (for example `relay` is off). The studio enables the target plugin.
	SCENE_TARGET_UNAVAILABLE,
	## An envelope was present but its code is not known to this SDK version.
	UNKNOWN,
}

## Largest error body the SDK reads, in bytes.
const MAX_ERROR_BODY_BYTES := 4096

const _WIRE_CODES := {
	"unauthorized": Code.UNAUTHORIZED,
	"forbidden": Code.FORBIDDEN,
	"module_disabled": Code.MODULE_DISABLED,
	"not_found": Code.NOT_FOUND,
	"invalid_argument": Code.INVALID_ARGUMENT,
	"conflict": Code.CONFLICT,
	"idempotency_in_flight": Code.IDEMPOTENCY_IN_FLIGHT,
	"idempotency_mismatch": Code.IDEMPOTENCY_MISMATCH,
	"unprocessable": Code.UNPROCESSABLE,
	"idempotency_expired": Code.IDEMPOTENCY_EXPIRED,
	"rate_limited": Code.RATE_LIMITED,
	"tenant_unavailable": Code.TENANT_UNAVAILABLE,
	"internal": Code.INTERNAL,
	"account_banned": Code.ACCOUNT_BANNED,
	"scene_target_unavailable": Code.SCENE_TARGET_UNAVAILABLE,
}

const _Json = preload("op_json.gd")

## Broad category.
var kind: Kind = Kind.CONTRACT
## HTTP status, or 0 when no answer arrived.
var status := 0
## Machine code of the server envelope.
var code: Code = Code.NONE
## Plugin-specific rejection reason (a short machine code such as `ticket_replayed`), or empty.
var reason := ""
## Whether the server marked the failure as retryable.
var retryable := false
## Request id for support requests, or empty.
var request_id := ""
## Short label of the SDK operation that failed.
var operation := ""
## Number of HTTP attempts made.
var attempts := 0
## For `UNKNOWN_OUTCOME`: the idempotency key to look up or resend with.
var idempotency_key := ""


## Builds a local error (nothing came back from the server).
static func local(kind_value: Kind, operation_label: String = "", reason_text: String = "") -> RefCounted:
	var error := new()
	error.kind = kind_value
	error.operation = operation_label
	error.reason = reason_text
	return error


## Builds an error from an HTTP error answer.
##
## [param http_status] is the status code. [param body] is the raw answer body
## and [param headers] the lower-cased response headers; both are only read for
## the safe envelope fields. [param operation_label] names the SDK operation.
static func from_response(http_status: int, body: PackedByteArray, headers: Dictionary, operation_label: String = "") -> RefCounted:
	var error := new()
	error.status = http_status
	error.operation = operation_label
	error.attempts = 1
	var envelope_code := ""
	var envelope_has_retryable := false
	var content_type: String = String(headers.get("content-type", "")).split(";")[0].strip_edges().to_lower()
	if content_type == "application/json" and body.size() > 0 and body.size() <= MAX_ERROR_BODY_BYTES:
		var parsed := _Json.parse_bytes(body, MAX_ERROR_BODY_BYTES)
		if parsed["ok"] and parsed["value"] is Dictionary:
			var envelope: Dictionary = parsed["value"]
			if typeof(envelope.get("code")) == TYPE_STRING:
				envelope_code = envelope["code"]
			error.reason = _safe_token(envelope.get("reason"))
			error.request_id = _safe_token(envelope.get("requestId"))
			if typeof(envelope.get("retryable")) == TYPE_BOOL:
				error.retryable = envelope["retryable"]
				envelope_has_retryable = true
	if envelope_code != "":
		error.code = _WIRE_CODES.get(envelope_code, Code.UNKNOWN)
	else:
		error.code = _code_for_status(http_status)
	if not envelope_has_retryable:
		error.retryable = http_status in [408, 429, 500, 502, 503, 504]
	if http_status == 401 or error.code == Code.ACCOUNT_BANNED:
		error.kind = Kind.AUTH
	else:
		error.kind = Kind.HTTP
	return error


## Maps a wire code string to a [enum Code]; unknown text gives `UNKNOWN`.
static func code_from_wire(text: String) -> Code:
	return _WIRE_CODES.get(text, Code.UNKNOWN)


## True when the account is banned.
func is_banned() -> bool:
	return code == Code.ACCOUNT_BANNED


## True when the server rate limited the call.
func is_rate_limited() -> bool:
	return code == Code.RATE_LIMITED or status == 429


## True when the stored version did not match (`If-Match` failed).
func is_conflict() -> bool:
	return code == Code.CONFLICT


## True when a business rule rejected the command with exactly this reason.
func is_rejection(reason_text: String) -> bool:
	return code == Code.UNPROCESSABLE and reason == reason_text


## Name of the kind, for example `"HTTP"`.
func kind_name() -> String:
	return Kind.find_key(kind)


## Name of the code, for example `"UNPROCESSABLE"`.
func code_name() -> String:
	return Code.find_key(code)


## A one-line description that is safe to log.
func describe() -> String:
	var parts := PackedStringArray(["kind=" + kind_name()])
	if status != 0:
		parts.append("status=%d" % status)
	if code != Code.NONE:
		parts.append("code=" + code_name())
	if reason != "":
		parts.append("reason=" + reason)
	if operation != "":
		parts.append("operation=" + operation)
	if request_id != "":
		parts.append("request_id=" + request_id)
	return " ".join(parts)


func _to_string() -> String:
	return "OpError(" + describe() + ")"


static func _code_for_status(http_status: int) -> Code:
	match http_status:
		400:
			return Code.INVALID_ARGUMENT
		401:
			return Code.UNAUTHORIZED
		403:
			return Code.FORBIDDEN
		404:
			return Code.NOT_FOUND
		409:
			return Code.CONFLICT
		410:
			return Code.IDEMPOTENCY_EXPIRED
		422:
			return Code.UNPROCESSABLE
		429:
			return Code.RATE_LIMITED
	if http_status >= 500:
		return Code.INTERNAL
	return Code.UNKNOWN


static func _safe_token(value: Variant) -> String:
	if typeof(value) != TYPE_STRING:
		return ""
	var text: String = value
	if text.is_empty() or text.length() > 128:
		return ""
	for i in text.length():
		var c := text.unicode_at(i)
		var ok := (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x5F or c == 0x2D or c == 0x2E
		if not ok:
			return ""
	return text
