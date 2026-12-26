extends RefCounted
## Storage of the player's session tokens and guest secret.
##
## This base class keeps everything in memory (the default for a headless game
## server and for tests). `op_file_store.gd` persists the same data under
## `user://`. A game with its own secure storage (a platform keychain) can
## subclass and override [method _load] and [method _persist].
##
## The data held here is sensitive: a session token and a refresh token are
## credentials, and the guest secret is the key to a guest account. None of it
## is ever logged, put in an error, or returned by a public SDK call.

## True when the last attempt to persist failed. The in-memory copy is still correct.
var persistence_failed := false

var _session_token := ""
var _refresh_token := ""
var _guest_secret := ""
var _loaded := false


## Returns the token pair as `{session_token, refresh_token}`, or an empty
## dictionary when there is no session.
func read() -> Dictionary:
	_ensure_loaded()
	if _session_token.is_empty() or _refresh_token.is_empty():
		return {}
	return {"session_token": _session_token, "refresh_token": _refresh_token}


## Stores a new token pair.
##
## The in-memory copy is replaced first (the previous refresh token is already
## spent on the server and must never be used again) and the new pair is then
## persisted. Returns true when it was persisted.
func write(session_token: String, refresh_token: String) -> bool:
	_ensure_loaded()
	_session_token = session_token
	_refresh_token = refresh_token
	return _persist()


## Forgets the token pair (the guest secret is kept).
func clear() -> void:
	_ensure_loaded()
	_session_token = ""
	_refresh_token = ""
	_persist()


## Returns the stored guest secret (64 lowercase hex characters), or an empty string.
func guest_secret() -> String:
	_ensure_loaded()
	return _guest_secret


## Stores the guest secret. It is persisted before the sign-in request is
## sent, so a lost answer still returns to the same guest on the next try.
func set_guest_secret(secret: String) -> bool:
	_ensure_loaded()
	_guest_secret = secret
	return _persist()


## Forgets the guest secret.
func clear_guest_secret() -> void:
	_ensure_loaded()
	_guest_secret = ""
	_persist()


## Called once before the first access; override to load persisted data into the three fields.
func _load() -> void:
	pass


## Called after every change; override to persist the three fields. Returns true on success.
func _persist() -> bool:
	return true


func _ensure_loaded() -> void:
	if not _loaded:
		_loaded = true
		_load()


func _to_string() -> String:
	return "OpStore([redacted])"
