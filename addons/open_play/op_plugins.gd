extends RefCounted
## Calls plugin commands and queries over HTTP.
##
## A plugin message is addressed by its message id (for example
## `match.queue.join`). The request message type on the wire is the id plus
## `.input` and the answer is the id plus `.output`.
##
## Commands change state and carry an `Idempotency-Key` header: repeating a
## command with the same key never applies it twice, so network failures are
## retried with the same key. If the outcome stays unknown after the retries
## the error has kind `UNKNOWN_OUTCOME` and carries the key, so the command
## can be looked up ([method PreparedCommand.lookup]) or resent
## ([method PreparedCommand.send]) without risk.
##
## 64-bit integers travel as decimal text. Write them with
## `OpJson.i64_text()`; list the integer keys of an answer in the
## `i64_keys` option to get them back as `int`.
##
## Every call is a coroutine; use `await`.

const _Json = preload("op_json.gd")
const _Error = preload("op_error.gd")
const _Result = preload("op_result.gd")
const _Ids = preload("op_ids.gd")
const _Api = preload("op_api.gd")
const _Diagnostics = preload("op_diagnostics.gd")
const _Clock = preload("op_clock.gd")

## How a command lookup ended.
enum Lookup {
	## The command was applied; `value` holds the answer.
	COMMITTED,
	## The command is still being processed; ask again shortly.
	PENDING,
	## The server has no record of the key: the command was never applied and may be sent again with the same key.
	NOT_FOUND,
	## The record expired; the result is unknown, re-read the state with a query.
	EXPIRED,
	## A business rule rejected the command; `reason` holds the machine code.
	REJECTED,
}

## Highest number of retries per call.
const MAX_RETRIES_LIMIT := 5

## Retries after a network failure, a timeout, a busy duplicate or a 5xx answer.
var max_retries := 2

var _api: _Api = null
var _clock: _Clock = null


## [param api] is an `OpApi` (or `OpSession`) that carries the credentials.
## [param clock] provides the retry delays.
func _init(api: _Api, clock: _Clock = null) -> void:
	_api = api
	_clock = clock if clock != null else _Clock.new()


## Runs a query and returns the decoded answer object. Coroutine.
##
## [param plugin_id] is the plugin (for example `match`), [param message_id]
## the message id (for example `match.player.state.get`) and [param payload] the
## request body. [param options]:
## - `schema_version` (int, default 1)
## - `i64_keys` (Dictionary used as a set of answer keys to turn into `int`)
## - `method` (`"POST"` by default; a query without a body may use `"GET"`)
## - `max_retries` (int)
##
## Returns an `OpResult` whose value is the answer `Dictionary`.
func query(plugin_id: String, message_id: String, payload: Dictionary = {}, options: Dictionary = {}) -> RefCounted:
	var method: String = options.get("method", "POST")
	var path := _path("queries", plugin_id, message_id)
	if path == "":
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, message_id, "invalid_message"))
	var operation := message_id
	var headers := _base_headers(message_id, options)
	var body: Variant = payload
	if method == "GET":
		path += _query_string(payload)
		body = null
	var retries := _retry_budget(options)
	var attempts := 0
	var result: RefCounted = null
	while true:
		attempts += 1
		result = await _api.api(method, path, body, headers, operation)
		if result.ok or attempts > retries or not _retryable(result.error):
			break
		await _wait_before_retry(method, path, attempts, result.error)
	if not result.ok:
		result.error.attempts = attempts
		return result
	return _decode(result, options, operation)


## Prepares a command without sending it.
##
## The returned `PreparedCommand` holds the `Idempotency-Key`. [param options]:
## - `schema_version` (int, default 1)
## - `idempotency_key` (String; a random UUID when omitted)
## - `expected_version` (int >= 0; sent as `If-Match`, a mismatch is a `CONFLICT` error)
## - `i64_keys` (Dictionary used as a set of answer keys to turn into `int`)
## - `max_retries` (int)
func prepare_command(plugin_id: String, message_id: String, payload: Dictionary = {}, options: Dictionary = {}) -> PreparedCommand:
	var prepared := PreparedCommand.new()
	prepared.plugins = self
	prepared.plugin_id = plugin_id
	prepared.message_id = message_id
	prepared.payload = payload
	prepared.options = options.duplicate()
	prepared.idempotency_key = String(options.get("idempotency_key", ""))
	if prepared.idempotency_key == "":
		prepared.idempotency_key = _Ids.uuid4()
	return prepared


## Runs a command: prepares it, sends it and retries safely. Coroutine.
##
## Same options as [method prepare_command]. Returns an `OpResult` whose value
## is the answer `Dictionary`.
func command(plugin_id: String, message_id: String, payload: Dictionary = {}, options: Dictionary = {}) -> RefCounted:
	return await prepare_command(plugin_id, message_id, payload, options).send()


## A command with its idempotency key, ready to send, look up or resend.
class PreparedCommand:
	extends RefCounted
	var plugins: RefCounted = null
	var plugin_id := ""
	var message_id := ""
	var payload := {}
	var options := {}
	## The idempotency key; the same key is used for every resend.
	var idempotency_key := ""

	## Sends the command (and retries it with the same key after a transient failure). Coroutine.
	##
	## Returns an `OpResult` whose value is the answer `Dictionary`. When the
	## outcome stays unknown the error kind is `UNKNOWN_OUTCOME`.
	func send() -> RefCounted:
		return await plugins._send_command(self)

	## Asks the server what happened to this command, without resending it. Coroutine.
	##
	## Returns an `OpResult` whose value is `{outcome, value, reason}`:
	## `outcome` is a `Lookup` value, `value` the answer `Dictionary` when committed,
	## `reason` the rejection machine code when rejected.
	func lookup() -> RefCounted:
		return await plugins._lookup_command(self)


func _wait_before_retry(method: String, path: String, attempts: int, error: RefCounted) -> void:
	var delay_ms := _backoff(attempts)
	if _api.diagnostics != null and _api.diagnostics.active():
		_api.diagnostics.report({"kind": "retry", "operation": _Diagnostics.operation(method, path), "attempt": attempts + 1, "code": _Diagnostics.code_of(error), "delay_ms": delay_ms})
	await _clock.sleep_ms(delay_ms)


func _send_command(prepared: PreparedCommand) -> RefCounted:
	var path := _path("commands", prepared.plugin_id, prepared.message_id)
	if path == "":
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, prepared.message_id, "invalid_message"))
	var headers := _base_headers(prepared.message_id, prepared.options)
	headers["Idempotency-Key"] = prepared.idempotency_key
	if prepared.options.has("expected_version"):
		var expected: Variant = prepared.options["expected_version"]
		if typeof(expected) != TYPE_INT or expected < 0:
			return _Result.failure(_Error.local(_Error.Kind.CONTRACT, prepared.message_id, "invalid_expected_version"))
		headers["If-Match"] = "\"%d\"" % expected
	if not _Ids.is_token_text(prepared.idempotency_key, 200):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, prepared.message_id, "invalid_idempotency_key"))
	var retries := _retry_budget(prepared.options)
	var attempts := 0
	var result: RefCounted = null
	while true:
		attempts += 1
		result = await _api.api("POST", path, prepared.payload, headers, prepared.message_id)
		if result.ok or attempts > retries or not _retryable(result.error):
			break
		await _wait_before_retry("POST", path, attempts, result.error)
	if not result.ok:
		var error: RefCounted = result.error
		error.attempts = attempts
		if error.kind == _Error.Kind.NETWORK or error.kind == _Error.Kind.TIMEOUT:
			error.kind = _Error.Kind.UNKNOWN_OUTCOME
			error.idempotency_key = prepared.idempotency_key
		return result
	return _decode(result, prepared.options, prepared.message_id)


func _lookup_command(prepared: PreparedCommand) -> RefCounted:
	var path := _path("commands", prepared.plugin_id, prepared.message_id)
	if path == "":
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, prepared.message_id, "invalid_message"))
	var schema_version := int(prepared.options.get("schema_version", 1))
	path += "/result?idempotency_key=%s&output_message_type=%s&output_schema_version=%d" % [
		prepared.idempotency_key.uri_encode(),
		(prepared.message_id + ".output").uri_encode(),
		schema_version,
	]
	var result: RefCounted = await _api.api("GET", path, null, {"x-crx-schema-version": str(schema_version)}, prepared.message_id)
	if result.ok:
		if result.value["status"] == 202:
			return _Result.success({"outcome": Lookup.PENDING, "value": null, "reason": ""})
		var decoded := _decode(result, prepared.options, prepared.message_id)
		if not decoded.ok:
			return decoded
		return _Result.success({"outcome": Lookup.COMMITTED, "value": decoded.value, "reason": ""})
	var error: RefCounted = result.error
	if error.status == 404:
		return _Result.success({"outcome": Lookup.NOT_FOUND, "value": null, "reason": ""})
	if error.status == 410:
		return _Result.success({"outcome": Lookup.EXPIRED, "value": null, "reason": ""})
	if error.status == 422:
		return _Result.success({"outcome": Lookup.REJECTED, "value": null, "reason": error.reason})
	return result


func _decode(result: RefCounted, options: Dictionary, operation: String) -> RefCounted:
	if result.value["status"] != 200 or not (result.value["json"] is Dictionary):
		var error := _Error.local(_Error.Kind.CONTRACT, operation, "unexpected_answer")
		error.status = result.value["status"]
		return _Result.failure(error)
	var keys: Dictionary = options.get("i64_keys", {})
	if keys.is_empty():
		return _Result.success(result.value["json"])
	var normalized := _Json.normalize_i64_keys(result.value["json"], keys)
	if not normalized["ok"]:
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, operation, "bad_int64"))
	return _Result.success(normalized["value"])


func _base_headers(message_id: String, options: Dictionary) -> Dictionary:
	var headers := {
		"x-crx-schema-version": str(int(options.get("schema_version", 1))),
		"x-crx-message-type": message_id + ".input",
	}
	var request_id := String(options.get("request_id", ""))
	if request_id != "":
		headers["x-request-id"] = request_id
	return headers


func _path(kind: String, plugin_id: String, message_id: String) -> String:
	if not _valid_name(plugin_id) or not _valid_name(message_id):
		return ""
	return "/v1/plugins/%s/%s/%s.input" % [plugin_id, kind, message_id]


## Query-string form of a flat payload (used for `GET` queries only).
func _query_string(payload: Dictionary) -> String:
	var parts := PackedStringArray()
	for key in payload:
		var value: Variant = payload[key]
		if value == null:
			parts.append("%s=null" % String(key).uri_encode())
		elif typeof(value) == TYPE_STRING or typeof(value) == TYPE_INT or typeof(value) == TYPE_BOOL:
			parts.append("%s=%s" % [String(key).uri_encode(), str(value).uri_encode()])
		else:
			var encoded := _Json.encode(value, true)
			if encoded["ok"]:
				parts.append("%s=%s" % [String(key).uri_encode(), String(encoded["value"]).uri_encode()])
	return "" if parts.is_empty() else "?" + "&".join(parts)


func _retry_budget(options: Dictionary) -> int:
	return clampi(int(options.get("max_retries", max_retries)), 0, MAX_RETRIES_LIMIT)


func _retryable(error: RefCounted) -> bool:
	if error.kind == _Error.Kind.NETWORK or error.kind == _Error.Kind.TIMEOUT:
		return true
	return error.status in [408, 500, 502, 503, 504] or error.code == _Error.Code.IDEMPOTENCY_IN_FLIGHT


func _backoff(attempt: int) -> int:
	return mini(200 * (1 << (attempt - 1)), 2000)


static func _valid_name(text: String) -> bool:
	if text.is_empty() or text.length() > 128:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		var ok := (c >= 0x61 and c <= 0x7A) or (c >= 0x30 and c <= 0x39) or c == 0x2E or c == 0x5F or c == 0x2D
		if not ok:
			return false
	return true
