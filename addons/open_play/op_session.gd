extends "op_api.gd"
## The signed-in player: sign-in flows, token refresh and sign-out.
##
## The session is carried as a Bearer token (Godot's `HTTPRequest` keeps no
## cookies, so there is no cookie session and no CSRF token to manage). Every
## sign-in answer carries a session token and a refresh token; both go to the
## store. The short-lived access JWT in the same answer is meant for a game's
## own backend and is deliberately never read, stored or exposed here.
##
## Refresh is single-flight. When the server answers a call with `401`, the
## session refreshes the token pair once, then resends the call once with the
## same body and headers (so an `Idempotency-Key` is preserved). Any number of
## calls that fail at the same time share that one refresh, because a refresh
## token can be used only once: presenting a used refresh token makes the server
## revoke the whole session family. The new pair is stored before anything is
## resent, and a refresh that fails (the server refused it, or the answer was
## lost) clears the stored pair so the spent token is never sent again.
##
## Every network method is a coroutine; call it with `await`.

const _Store = preload("op_store.gd")

## Where the player stands.
enum Status {
	## No session.
	SIGNED_OUT,
	## A sign-in or restore is running.
	AUTHENTICATING,
	## Signed in.
	AUTHENTICATED,
	## The session ended (a refresh failed); sign in again.
	REAUTH_REQUIRED,
	## The account is banned.
	BANNED,
}

## Emitted whenever [member status] changes.
signal state_changed(status: int)
## Emitted after a successful sign-in or restore, with the player dictionary
## (`player_id`, `display_name`, `is_guest`, `is_new_player`, `email`).
signal signed_in(player: Dictionary)

## Current status.
var status: int = Status.SIGNED_OUT
## Id of the signed-in player, or empty.
var player_id := ""
## Display name of the signed-in player, or empty.
var display_name := ""
## True while the signed-in player is a guest.
var is_guest := true

## The shortest and the longest display name the server takes, in characters, once it has trimmed the
## name and made every run of spaces one space (see [method rename_self]).
const MIN_DISPLAY_NAME_CHARACTERS := 2
const MAX_DISPLAY_NAME_CHARACTERS := 24

signal _rotation_finished(result: RefCounted)

var _store: _Store = null
var _rotating := false

const _REFRESH_PATH := "/v1/auth/refresh"
const _RENAME_PATH := "/v1/auth/session/display-name"
const _NO_REFRESH_PREFIXES := [
	"/v1/auth/refresh",
	"/v1/auth/logout",
	"/v1/auth/sign-in/",
	"/v1/auth/sign-up/",
	"/v1/auth/native/",
	"/v1/auth/forgot-password",
	"/v1/auth/reset-password",
	"/v1/auth/oauth/claim/",
]


## Creates a session client.
##
## [param root_url] is the API root, [param environment] the environment id,
## [param transport] the HTTP transport and [param store] the token store.
func _init(root_url: String, environment: String, transport: _Transport, store: _Store) -> void:
	super._init(root_url, environment, transport)
	_store = store
	set_bearer_provider(_session_token)


## True while a session token pair is stored.
func has_session() -> bool:
	return not _store.read().is_empty()


## Signs in as a guest. Coroutine.
##
## The first call creates a 32-byte random secret (shown as 64 hex characters),
## stores it, and sends it; the server creates a guest player. Later calls send
## the same secret and return to the same player. The secret is stored before
## the request, so a lost answer is recovered by calling this again. If the
## server rejects a stored secret (expired or retired) a fresh one is tried once.
## A banned guest gets a `BANNED` status and the secret is kept.
##
## Returns an `OpResult` whose value is the player dictionary.
func sign_in_guest() -> RefCounted:
	var previous := status
	_set_status(Status.AUTHENTICATING)
	var secret := _store.guest_secret()
	var from_store := _Ids.is_hex64(secret)
	if not from_store:
		secret = _Ids.random_hex(32)
	_store.set_guest_secret(secret)
	var result: RefCounted = await _authed_send("POST", "/v1/auth/sign-in/guest", {"bootstrap_token": secret}, {}, "sign_in_guest", true)
	if not result.ok and from_store and result.error.status == 403 and not result.error.is_banned():
		secret = _Ids.random_hex(32)
		_store.set_guest_secret(secret)
		result = await _authed_send("POST", "/v1/auth/sign-in/guest", {"bootstrap_token": secret}, {}, "sign_in_guest", true)
	return _finish_sign_in(result, previous)


## Creates an email account and signs in. Coroutine.
##
## [param email] is 3 to 320 characters, [param password] 1 to 1024 (the server
## applies the real password policy), [param display_name_text] 1 to 256.
## On success the stored guest secret is dropped. Returns an `OpResult` whose
## value is the player dictionary.
func sign_up_email(email: String, password: String, display_name_text: String) -> RefCounted:
	if not _valid_text(email, 3, 320) or not _valid_text(password, 1, 1024) or not _valid_text(display_name_text, 1, 256):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "sign_up_email", "invalid_input"))
	var previous := status
	_set_status(Status.AUTHENTICATING)
	var result: RefCounted = await _authed_send("POST", "/v1/auth/sign-up/email", {"email": email, "password": password, "display_name": display_name_text}, {}, "sign_up_email", true)
	return _finish_sign_in(result, previous)


## Signs in with an email address and password. Coroutine.
##
## A wrong password and an unknown address look the same (HTTP 403). The
## password is only written to the request body. Returns an `OpResult` whose
## value is the player dictionary.
func sign_in_email(email: String, password: String) -> RefCounted:
	if not _valid_text(email, 3, 320) or not _valid_text(password, 1, 1024):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "sign_in_email", "invalid_input"))
	var previous := status
	_set_status(Status.AUTHENTICATING)
	var result: RefCounted = await _authed_send("POST", "/v1/auth/sign-in/email", {"email": email, "password": password}, {}, "sign_in_email", true)
	return _finish_sign_in(result, previous)


## Signs in with a Google identity token the game already obtained. Coroutine.
##
## The SDK does not run Google sign-in itself. The game gets an OIDC ID token
## from the platform's Google sign-in and passes it here together with the raw
## nonce it used to request the token. Returns an `OpResult` whose value is the
## player dictionary.
func sign_in_google_native(id_token: String, nonce: String) -> RefCounted:
	if not _Ids.is_token_text(id_token, 8192) or not _Ids.is_token_text(nonce, 512):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "sign_in_google", "invalid_input"))
	var previous := status
	_set_status(Status.AUTHENTICATING)
	var result: RefCounted = await _authed_send("POST", "/v1/auth/native/google", {"id_token": id_token, "nonce": nonce}, {}, "sign_in_google", true)
	return _finish_sign_in(result, previous)


## Restores the session from the stored tokens (for example at game start). Coroutine.
##
## Asks the server who the token belongs to; an expired session token is
## refreshed once. Returns an `OpResult`: its value is the player dictionary,
## or `null` when there is no valid session (the status is then `SIGNED_OUT`).
func restore() -> RefCounted:
	if _store.read().is_empty():
		_set_status(Status.SIGNED_OUT)
		return _Result.success(null)
	var previous := status
	_set_status(Status.AUTHENTICATING)
	var result: RefCounted = await api("GET", "/v1/auth/session", null, {}, "restore")
	if not result.ok:
		if result.error.kind == _Error.Kind.AUTH or result.error.status == 403:
			_set_status(Status.SIGNED_OUT)
			return _Result.success(null)
		_set_status(previous if previous != Status.AUTHENTICATING else Status.REAUTH_REQUIRED)
		return result
	var record: Variant = result.value["json"]
	if not (record is Dictionary) or String(record.get("environment_id", "")).to_lower() != environment_id or not _Ids.is_uuid(String(record.get("player_id", ""))):
		_set_status(Status.SIGNED_OUT)
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "restore", "bad_session"))
	var player := {
		"player_id": String(record["player_id"]).to_lower(),
		"display_name": String(record.get("displayName", "")),
		"is_guest": record.get("is_guest", true) == true,
		"is_new_player": false,
		"email": record.get("email"),
	}
	_adopt_player(player)
	return _Result.success(player)


## Changes the signed-in player's own display name. Coroutine.
##
## It is the name other players see (a room's seats, the ladder, the chat). Guests can change theirs too. The
## server trims [param display_name_text], makes every run of spaces one space and takes
## [constant MIN_DISPLAY_NAME_CHARACTERS] to [constant MAX_DISPLAY_NAME_CHARACTERS] characters without control or
## invisible ones; any other name is refused with HTTP 400. A name shorter than the minimum or with a control
## character is refused here, before anything is sent (`CONTRACT`, reason `invalid_input`). A player can change
## the name 10 times an hour; more is refused with HTTP 429 (`OpError.is_rate_limited()`). Asking for the name the
## player already has succeeds and does not count.
##
## Names are not unique: tell players apart by their player id.
##
## Returns an `OpResult` whose value is the name as the server stored it; [member display_name] is that name
## from then on. A name that was refused changes nothing. If the answer is lost, calling this again with the
## same name is safe.
func rename_self(display_name_text: String) -> RefCounted:
	if not _valid_text(display_name_text.strip_edges(), MIN_DISPLAY_NAME_CHARACTERS, 256):
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "rename_self", "invalid_input"))
	var renamed_id := player_id
	var result: RefCounted = await api("POST", _RENAME_PATH, {"displayName": display_name_text}, {}, "rename_self")
	if not result.ok:
		return result
	var answer: Variant = result.value["json"]
	var stored: Variant = answer.get("displayName") if answer is Dictionary else null
	if typeof(stored) != TYPE_STRING or String(stored).is_empty():
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "rename_self", "bad_answer"))
	if player_id == renamed_id:
		display_name = stored
	return _Result.success(String(stored))


## Rotates the token pair now. Coroutine.
##
## Concurrent calls share one refresh. Returns an `OpResult`; on failure the
## stored pair is cleared and the status becomes `REAUTH_REQUIRED`.
func refresh() -> RefCounted:
	return await _rotate("")


## Signs out. Coroutine.
##
## Sends the refresh token to the server and forgets the stored pair. If the
## answer is lost the tokens stay and the error kind is `UNKNOWN_OUTCOME`, so the
## call can simply be repeated. The stored guest secret is dropped, so the next
## guest sign-in starts a new guest (except for a banned player).
func logout() -> RefCounted:
	var held := _store.read()
	if held.is_empty():
		_finish_sign_out()
		return _Result.success(null)
	var result: RefCounted = await _authed_send("POST", "/v1/auth/logout", {"refresh_token": held["refresh_token"]}, {}, "logout", true)
	if not result.ok and (result.error.kind == _Error.Kind.NETWORK or result.error.kind == _Error.Kind.TIMEOUT):
		var uncertain := _Error.local(_Error.Kind.UNKNOWN_OUTCOME, "logout")
		uncertain.attempts = result.error.attempts
		return _Result.failure(uncertain)
	_finish_sign_out()
	return _Result.success(null)


## Makes one authenticated call, refreshing the session once on a `401`. Coroutine.
##
## Same contract as the base class. When the answer is `401` and a session was
## held, the token pair is refreshed (shared with every concurrent caller) and
## the call is resent once with the same body and headers.
func api(method: String, path: String, body: Variant = null, headers: Dictionary = {}, operation: String = "") -> RefCounted:
	var held := _store.read()
	var result: RefCounted = await _authed_send(method, path, body, headers, operation, true)
	if result.ok or held.is_empty() or result.error.status != 401 or not _refreshable(path):
		return result
	var rotated: RefCounted = await _rotate(held["session_token"])
	if not rotated.ok:
		return result
	return await _authed_send(method, path, body, headers, operation, true)


func _authed_send(method: String, path: String, body: Variant, headers: Dictionary, operation: String, use_bearer: bool) -> RefCounted:
	var result: RefCounted = await _send_once(method, path, body, headers, operation, use_bearer)
	if result.ok and path.begins_with("/v1/auth/") and path != _REFRESH_PATH:
		_capture_tokens(result.value["json"])
	return result


func _rotate(stale_session: String) -> RefCounted:
	var current := _store.read()
	if current.is_empty():
		return _Result.failure(_Error.local(_Error.Kind.AUTH, "refresh", "no_session"))
	if stale_session != "" and current["session_token"] != stale_session:
		# Another call already refreshed since this one was sent; use its tokens.
		return _Result.success(true)
	if _rotating:
		var joined: RefCounted = await _rotation_finished
		return joined
	_rotating = true
	var outcome: RefCounted = await _refresh_once(current["refresh_token"])
	_rotating = false
	_rotation_finished.emit(outcome)
	return outcome


func _refresh_once(refresh_token: String) -> RefCounted:
	var result: RefCounted = await _authed_send("POST", _REFRESH_PATH, {"refresh_token": refresh_token}, {}, "refresh", false)
	if not result.ok:
		if result.error.kind != _Error.Kind.CANCELLED:
			# The server may already have spent this refresh token: never send it again.
			_store.clear()
			_set_status(Status.BANNED if result.error.is_banned() else Status.REAUTH_REQUIRED)
		return result
	var pair := _read_tokens(result.value["json"])
	if pair.is_empty():
		_store.clear()
		_set_status(Status.REAUTH_REQUIRED)
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "refresh", "no_tokens"))
	# Persist the new pair before anything is resent with it.
	_store.write(pair["session_token"], pair["refresh_token"])
	return _Result.success(true)


func _finish_sign_in(result: RefCounted, previous: int) -> RefCounted:
	if not result.ok:
		if result.error.is_banned():
			_set_status(Status.BANNED)
		elif previous == Status.AUTHENTICATED:
			_set_status(Status.AUTHENTICATED)
		else:
			_set_status(Status.SIGNED_OUT)
		return result
	var envelope: Variant = result.value["json"]
	var player := _read_player(envelope)
	if player.is_empty() or _read_tokens(envelope).is_empty():
		_store.clear()
		_set_status(Status.SIGNED_OUT)
		return _Result.failure(_Error.local(_Error.Kind.CONTRACT, "sign_in", "bad_envelope"))
	_adopt_player(player)
	if not player["is_guest"]:
		_store.clear_guest_secret()
	return _Result.success(player)


func _finish_sign_out() -> void:
	_store.clear()
	if status != Status.BANNED:
		_store.clear_guest_secret()
	player_id = ""
	display_name = ""
	is_guest = true
	_set_status(Status.BANNED if status == Status.BANNED else Status.SIGNED_OUT)


func _adopt_player(player: Dictionary) -> void:
	player_id = player["player_id"]
	display_name = player["display_name"]
	is_guest = player["is_guest"]
	_set_status(Status.AUTHENTICATED)
	signed_in.emit(player)


func _capture_tokens(envelope: Variant) -> void:
	var pair := _read_tokens(envelope)
	if not pair.is_empty():
		_store.write(pair["session_token"], pair["refresh_token"])


## Reads `tokens.session_token` and `tokens.refresh_token` from a sign-in
## envelope. The access token in the same object is never read.
static func _read_tokens(envelope: Variant) -> Dictionary:
	if not (envelope is Dictionary) or not (envelope.get("tokens") is Dictionary):
		return {}
	var tokens: Dictionary = envelope["tokens"]
	var session: Variant = tokens.get("session_token")
	var refresh: Variant = tokens.get("refresh_token")
	if typeof(session) != TYPE_STRING or typeof(refresh) != TYPE_STRING:
		return {}
	if not _Ids.is_token_text(session) or not _Ids.is_token_text(refresh):
		return {}
	return {"session_token": session, "refresh_token": refresh}


static func _read_player(envelope: Variant) -> Dictionary:
	if not (envelope is Dictionary) or not (envelope.get("player") is Dictionary):
		return {}
	var record: Dictionary = envelope["player"]
	var id: Variant = record.get("id")
	if typeof(id) != TYPE_STRING or not _Ids.is_uuid(id):
		return {}
	var name: Variant = record.get("display_name", "")
	return {
		"player_id": String(id).to_lower(),
		"display_name": String(name) if typeof(name) == TYPE_STRING else "",
		"is_guest": record.get("is_guest", true) == true,
		"is_new_player": envelope.get("is_new_player", false) == true,
		"email": record.get("email"),
	}


func _session_token() -> String:
	return String(_store.read().get("session_token", ""))


func _set_status(next: int) -> void:
	if status != next:
		status = next
		state_changed.emit(next)


static func _refreshable(path: String) -> bool:
	for prefix in _NO_REFRESH_PREFIXES:
		if path.begins_with(prefix):
			return false
	return true


static func _valid_text(text: String, min_length: int, max_length: int) -> bool:
	if text.length() < min_length or text.length() > max_length:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		if c < 0x20 or c == 0x7F:
			return false
	return true


func _to_string() -> String:
	return "OpSession(status=%s)" % Status.find_key(status)
