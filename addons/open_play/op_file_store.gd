extends "op_store.gd"
## File-backed store: keeps the tokens and the guest secret under `user://`.
##
## The file name is derived from a storage key (API root, environment id and an
## optional profile name), so two environments or two profiles never share a
## file. Writes go to a temporary file that is then renamed over the old one, so
## a crash never leaves a half-written file and the old token pair stays intact
## until the new one is fully on disk.
##
## One process per file: two game instances that share one `user://` folder
## and one profile would rotate the same refresh token and lose the session.
## Give each its own profile name.

const _Json = preload("op_json.gd")
const _Ids = preload("op_ids.gd")

const _FORMAT_VERSION := 1

var _directory := ""
var _path := ""


## Builds the storage key from the connection settings.
static func storage_key(base_url: String, environment_id: String, profile: String = "") -> String:
	return "%s|%s|%s" % [base_url, environment_id.to_lower(), profile]


## [param key] comes from [method storage_key]. [param directory] is the folder
## the file lives in (default `user://open_play`).
func _init(key: String, directory: String = "user://open_play") -> void:
	_directory = directory
	_path = directory.path_join("session-%s.json" % key.sha256_text().substr(0, 24))


## Path of the file this store reads and writes.
func file_path() -> String:
	return _path


func _load() -> void:
	if not FileAccess.file_exists(_path):
		return
	var file := FileAccess.open(_path, FileAccess.READ)
	if file == null:
		return
	var text := file.get_as_text()
	file = null
	var parsed := _Json.parse(text, 65536)
	if not parsed["ok"] or not (parsed["value"] is Dictionary):
		return
	var data: Dictionary = parsed["value"]
	var session: Variant = data.get("session_token", "")
	var refresh: Variant = data.get("refresh_token", "")
	var guest: Variant = data.get("guest_secret", "")
	if typeof(session) == TYPE_STRING and typeof(refresh) == TYPE_STRING and _Ids.is_token_text(session) and _Ids.is_token_text(refresh):
		_session_token = session
		_refresh_token = refresh
	if typeof(guest) == TYPE_STRING and _Ids.is_hex64(guest):
		_guest_secret = guest


func _persist() -> bool:
	if _session_token.is_empty() and _refresh_token.is_empty() and _guest_secret.is_empty():
		if FileAccess.file_exists(_path):
			DirAccess.remove_absolute(_path)
		persistence_failed = false
		return true
	var data := {"version": _FORMAT_VERSION, "session_token": _session_token, "refresh_token": _refresh_token, "guest_secret": _guest_secret}
	var encoded := _Json.encode(data)
	if not encoded["ok"]:
		persistence_failed = true
		return false
	if DirAccess.make_dir_recursive_absolute(_directory) != OK:
		persistence_failed = true
		return false
	var temporary := _path + ".tmp"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		persistence_failed = true
		return false
	file.store_string(encoded["value"])
	file.flush()
	file = null
	if DirAccess.rename_absolute(temporary, _path) != OK:
		DirAccess.remove_absolute(temporary)
		persistence_failed = true
		return false
	persistence_failed = false
	return true
