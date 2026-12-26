extends RefCounted
## One authenticated JSON call against the Open Play HTTP API.
##
## This class builds the request (URL, headers, JSON body), hands it to the
## transport, and turns the answer into an `OpResult`: a parsed JSON value or a
## typed `OpError`. It makes exactly one HTTP attempt per call. Retries,
## token refresh and idempotency live in the classes built on top of it
## (`op_session.gd`, `op_plugins.gd`).
##
## The same class serves both halves of the SDK: the game client authenticates
## with the player's session token, a game server with its server key. Which one
## is decided by the bearer provider.

const _Json = preload("op_json.gd")
const _Error = preload("op_error.gd")
const _Result = preload("op_result.gd")
const _Transport = preload("op_transport.gd")
const _Config = preload("op_config.gd")
const _Ids = preload("op_ids.gd")
const _Diagnostics = preload("op_diagnostics.gd")

## Largest request body, in bytes.
const MAX_REQUEST_BYTES := 2097152

## API root without a trailing slash, for example `https://studio.open-play.tech/api`.
var base_url := ""
## Environment id sent as `x-crx-env`; empty to omit the header.
var environment_id := ""
## Total time allowed per HTTP attempt, in milliseconds.
var timeout_ms := 15000
## Largest answer body accepted, in bytes.
var max_response_bytes := 2097152
## Where calls are reported (see `op_diagnostics.gd`); `null` reports nothing.
var diagnostics: _Diagnostics = null
## True in a Web export, where the browser sets `User-Agent` and the client must not.
var is_web := OS.has_feature("web")

var _transport: _Transport = null
var _bearer: Callable = Callable()


## Creates a client. [param root_url] must pass `OpConfig.normalize_base_url`.
func _init(root_url: String, environment: String, transport: _Transport) -> void:
	base_url = _Config.normalize_base_url(root_url)
	environment_id = environment.to_lower()
	_transport = transport


## True when the root URL and the environment id are usable.
func is_configured() -> bool:
	return base_url != "" and _transport != null and (environment_id == "" or _Ids.is_uuid(environment_id))


## Sets the callable that returns the Bearer token to send (an empty string sends none).
func set_bearer_provider(provider: Callable) -> void:
	_bearer = provider


## Makes one authenticated call. This is a coroutine: use `await`.
##
## [param method] is the HTTP method. [param path] starts with `/` and is
## appended to the API root. [param body] is encoded as JSON when not `null`.
## [param headers] are extra request headers (names and values must be plain
## printable ASCII). [param operation] labels errors.
##
## Returns an `OpResult`; on success its value is
## `{status (int), headers (Dictionary, lower-cased names), json (Variant)}`.
func api(method: String, path: String, body: Variant = null, headers: Dictionary = {}, operation: String = "") -> RefCounted:
	return await _send_once(method, path, body, headers, operation, true)


func _send_once(method: String, path: String, body: Variant, headers: Dictionary, operation: String, use_bearer: bool) -> RefCounted:
	if not is_configured():
		return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, operation, "not_configured"))
	if not _valid_path(path):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, operation, "invalid_path"))
	var request := _Transport.Request.new()
	request.method = method
	request.url = base_url + path
	request.timeout_ms = timeout_ms
	request.max_response_bytes = max_response_bytes
	request.headers["Accept"] = "application/json"
	if environment_id != "":
		request.headers["x-crx-env"] = environment_id
	if not is_web:
		request.headers["User-Agent"] = "OpenPlay-Godot/" + _Config.VERSION
	if use_bearer and _bearer.is_valid():
		var token: String = _bearer.call()
		if token != "":
			request.headers["Authorization"] = "Bearer " + token
	for header_name in headers:
		var header_value: Variant = headers[header_name]
		if typeof(header_name) != TYPE_STRING or typeof(header_value) != TYPE_STRING or not _Ids.is_token_text(header_name, 128) or not _Ids.is_token_text(header_value, 256):
			return _Result.failure(_Error.local(_Error.Kind.CONTRACT, operation, "invalid_header"))
		request.headers[header_name] = header_value
	if body != null:
		var encoded := _Json.encode(body)
		if not encoded["ok"]:
			return _Result.failure(_Error.local(_Error.Kind.CONTRACT, operation, "unsendable_body"))
		var text: String = encoded["value"]
		if text.to_utf8_buffer().size() > MAX_REQUEST_BYTES:
			return _Result.failure(_Error.local(_Error.Kind.CONTRACT, operation, "body_too_large"))
		request.body = text
		request.headers["Content-Type"] = "application/json"
	var started := Time.get_ticks_msec()
	var response: _Transport.Response = await _transport.send(request)
	var result := _interpret(response, operation)
	_report(method, path, response, result, Time.get_ticks_msec() - started)
	return result


func _report(method: String, path: String, response: _Transport.Response, result: RefCounted, duration_ms: int) -> void:
	if diagnostics == null or not diagnostics.active():
		return
	var label := _Diagnostics.operation(method, path)
	var status := response.status if response != null else 0
	diagnostics.report({"kind": "request", "operation": label, "status": status, "duration_ms": duration_ms, "code": "" if result.ok else _Diagnostics.code_of(result.error)})
	if response != null and response.headers.has("deprecation"):
		diagnostics.report_deprecated(label)


func _interpret(response: _Transport.Response, operation: String) -> RefCounted:
	if response == null:
		return _Result.failure(_failure_error(_Error.Kind.NETWORK, operation, ""))
	if response.failure != _Transport.Failure.NONE:
		match response.failure:
			_Transport.Failure.TIMEOUT:
				return _Result.failure(_failure_error(_Error.Kind.TIMEOUT, operation, ""))
			_Transport.Failure.CANCELLED:
				return _Result.failure(_failure_error(_Error.Kind.CANCELLED, operation, ""))
			_Transport.Failure.TOO_LARGE:
				return _Result.failure(_failure_error(_Error.Kind.CONTRACT, operation, "response_too_large"))
		return _Result.failure(_failure_error(_Error.Kind.NETWORK, operation, ""))
	var status := response.status
	if status < 200 or status > 299:
		if status >= 300 and status < 400:
			var redirect := _failure_error(_Error.Kind.CONTRACT, operation, "redirect")
			redirect.status = status
			return _Result.failure(redirect)
		return _Result.failure(_Error.from_response(status, response.body, response.headers, operation))
	var parsed: Variant = null
	if response.body.size() == 0 and (status == 204 or status == 202):
		parsed = null
	else:
		var content_type := String(response.headers.get("content-type", "")).split(";")[0].strip_edges().to_lower()
		if content_type != "application/json":
			return _Result.failure(_contract_error(operation, status, "not_json"))
		var document := _Json.parse_bytes(response.body, max_response_bytes)
		if not document["ok"]:
			return _Result.failure(_contract_error(operation, status, "invalid_json"))
		parsed = document["value"]
	return _Result.success({"status": status, "headers": response.headers, "json": parsed})


func _failure_error(kind: int, operation: String, reason: String) -> RefCounted:
	var error := _Error.local(kind, operation, reason)
	error.attempts = 1
	return error


func _contract_error(operation: String, status: int, reason: String) -> RefCounted:
	var error := _failure_error(_Error.Kind.CONTRACT, operation, reason)
	error.status = status
	return error


static func _valid_path(path: String) -> bool:
	if not path.begins_with("/") or path.begins_with("//") or path.contains("\\") or path.contains("#"):
		return false
	for i in path.length():
		var c := path.unicode_at(i)
		if c < 0x21 or c == 0x7F:
			return false
	for segment in path.split("?")[0].split("/"):
		if segment == "." or segment == "..":
			return false
	return true
