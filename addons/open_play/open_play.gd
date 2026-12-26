extends Node
## Entry point of the Open Play SDK: add this script as an autoload named `OpenPlay`.
##
## It wires the SDK together and drives its timers (the match poll loop of the
## client, the heartbeat of a game server, the realtime socket, the heartbeat of a
## room host, the seat watch of a room guest and the silence timers of relay rooms)
## from `_process`.
##
## Game client:
## [codeblock]
## func _ready() -> void:
##     var configured = OpenPlay.configure({
##         "base_url": "https://my-studio.open-play.tech/api",
##         "environment_id": "0192a3b4-0000-7000-8000-000000000001",
##     })
##     assert(configured.ok)
##     var signed_in = await OpenPlay.session.sign_in_guest()
##     if signed_in.ok:
##         print("Hello, ", signed_in.value["display_name"])
## [/codeblock]
##
## Headless game server (settings come from `CRX_*` environment variables):
## [codeblock]
## var configured = OpenPlay.configure_server_from_environment()
## assert(configured.ok)
## await OpenPlay.server.register()
## [/codeblock]
##
## All network calls are coroutines: call them with `await`. They return an
## `OpResult` (`ok`, `value`, `error`); nothing throws.

const _Config = preload("op_config.gd")
const _Ids = preload("op_ids.gd")
const _Result = preload("op_result.gd")
const _Error = preload("op_error.gd")
const _Transport = preload("op_transport.gd")
const _HttpTransport = preload("op_http_transport.gd")
const _Store = preload("op_store.gd")
const _FileStore = preload("op_file_store.gd")
const _Api = preload("op_api.gd")
const _Diagnostics = preload("op_diagnostics.gd")
const _Session = preload("op_session.gd")
const _Plugins = preload("op_plugins.gd")
const _MatchClient = preload("op_match_client.gd")
const _MatchServer = preload("op_match_server.gd")
const _Realtime = preload("op_realtime.gd")
const _Relay = preload("op_relay.gd")
const _Rooms = preload("op_rooms.gd")
const _Clock = preload("op_clock.gd")
const _WsSocket = preload("op_ws_socket.gd")
const _SimulatedSocket = preload("op_simulated_socket.gd")

## The SDK version.
const VERSION := _Config.VERSION

## The player's session (sign-in, refresh, sign-out). `null` until [method configure].
var session: _Session = null
## Plugin calls made as the signed-in player. `null` until [method configure].
var plugins: _Plugins = null
## The player's side of competitive matches. `null` until [method configure].
var match_client: _MatchClient = null
## The realtime client: scenes, inputs and state over one WebSocket. `null` until [method configure].
var realtime: _Realtime = null
## The room calls of the `match` plugin: list, create, join and finish serverless room matches, the host's heartbeat
## and the guest's seat watch. `null` until [method configure].
var rooms: _Rooms = null
## The game server's side of competitive matches. `null` until [method configure_server].
var server: _MatchServer = null

var _clock: _Clock = null
var _relay_rooms: Array = []
var _diagnostics: _Diagnostics = _Diagnostics.new()


## Sets up the player half of the SDK.
##
## [param options]:
## - `base_url` (required): the API root, `https` (plain `http` only for `127.0.0.1`, `localhost` or `[::1]`)
## - `environment_id` (required): the environment UUID
## - `profile` (optional): a name that separates the stored session of two game
##   instances that share one user folder (default: the value of the command line
##   argument `--op-profile=<name>` after `--`, or empty)
## - `persist_session` (optional, default `true`): keep the session under `user://`
## - `origin` (optional): the `Origin` the realtime client sends, `https://host[:port]` without a path
##   (default: derived from `base_url`). The environment of the studio must list it among its allowed
##   origins. A Web export ignores it: the browser sets `Origin`.
## - `realtime` (optional): a dictionary with `max_pending_inputs` (1 to 32, default 8) and
##   `reconnect_base_ms` (100 to 10000, default 1000)
## - `transport`, `store`, `clock` (optional): replacements for the defaults
## - `socket_factory` (optional): a callable returning a new `OpRealtimeSocket`; `random` (optional): a
##   callable returning a number in [0, 1) for the reconnect jitter
## - `simulate_link` (optional, debug builds only): a dictionary that puts the realtime connection on a bad line, to
##   try a match with delay and loss: `latency_ms`, `jitter_ms`, `loss_percent`, `retransmit_ms`, `seed`
##   (see `op_simulated_socket.gd`). An exported release build refuses it (`simulate_link_in_release`).
##
## Returns an `OpResult`; a `CONFIGURATION` error means nothing was set up. Calling it again replaces the
## session, closes the realtime connection of the earlier one and releases its relay rooms.
func configure(options: Dictionary) -> RefCounted:
	var base_url := _Config.normalize_base_url(String(options.get("base_url", "")))
	var environment_id := String(options.get("environment_id", "")).to_lower()
	if base_url.is_empty() or not _Ids.is_uuid(environment_id):
		return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, "configure", "invalid_base_url_or_environment"))
	var realtime_settings := _Config.parse_realtime_options(options.get("realtime", null))
	if not realtime_settings["ok"]:
		return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, "configure", realtime_settings["reason"]))
	var origin := _Config.derive_origin(base_url)
	if options.has("origin"):
		origin = _Config.normalize_origin(String(options["origin"]))
		if origin.is_empty():
			return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, "configure", "invalid_origin"))
	var bad_line := {}
	if options.has("simulate_link"):
		if not _is_debug_build():
			return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, "configure", "simulate_link_in_release"))
		var parsed := _SimulatedSocket.parse_options(options["simulate_link"])
		if not parsed["ok"]:
			return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, "configure", parsed["reason"]))
		bad_line = parsed["value"]
	var clock: _Clock = options.get("clock", _Clock.new())
	var transport: _Transport = options.get("transport", _HttpTransport.new(self))
	var store: _Store = options.get("store", null)
	if store == null:
		if options.get("persist_session", true):
			var profile := String(options.get("profile", _profile_from_command_line()))
			store = _FileStore.new(_FileStore.storage_key(base_url, environment_id, profile))
		else:
			store = _Store.new()
	_leave_relay_rooms()
	if rooms != null:
		rooms.stop_heartbeat()
		rooms.stop_seat_watch()
	if realtime != null:
		realtime.disconnect_realtime()
	_clock = clock
	session = _Session.new(base_url, environment_id, transport, store)
	session.diagnostics = _diagnostics
	plugins = _Plugins.new(session, clock)
	match_client = _MatchClient.new(plugins, clock)
	rooms = _Rooms.new(plugins, clock, func() -> String: return session.player_id)
	var socket_factory: Variant = options.get("socket_factory", Callable())
	var random: Variant = options.get("random", Callable())
	var settings: Dictionary = realtime_settings["value"]
	settings["origin"] = origin
	var make_socket: Callable = socket_factory if typeof(socket_factory) == TYPE_CALLABLE else Callable()
	if not bad_line.is_empty():
		make_socket = _simulated_factory(make_socket, bad_line, clock)
	realtime = _Realtime.new(session, settings, clock, make_socket, random if typeof(random) == TYPE_CALLABLE else Callable())
	realtime.diagnostics = _diagnostics
	return _Result.success(null)


## Reports what the SDK does (calls, retries, deprecated calls, realtime states and frames) to [param listener], a
## callable with one `Dictionary` argument; an empty `Callable()` stops it. It works before and after
## [method configure] and covers the game-server half too. An event never holds a token, a body or an id: see
## `op_diagnostics.gd` for the fields.
func set_diagnostics(listener: Callable) -> void:
	_diagnostics.listen(listener)


## Creates a relay room helper (`OpRelay`) on the realtime client: the two scenes of a serverless room
## match, with the filtering and the silent-peer detection they need. Returns `null` before [method configure].
##
## The autoload drives its timers from `_process` for as long as the helper lives. Call `leave()` on it when the
## match is over.
func relay_room() -> _Relay:
	if realtime == null:
		return null
	var room := _Relay.new(realtime, _clock)
	_relay_rooms.append(weakref(room))
	return room


## Sets up the game-server half of the SDK from the `CRX_*` environment variables.
##
## See `OpMatchServer.config_from_environment()` for the variables. [param transport]
## and [param clock] optionally replace the defaults. Returns an `OpResult`; the
## error `reason` of a `CONFIGURATION` failure names the missing variables.
func configure_server_from_environment(transport: _Transport = null, clock: _Clock = null) -> RefCounted:
	var loaded: RefCounted = _MatchServer.config_from_environment()
	if not loaded.ok:
		return loaded
	return configure_server(loaded.value, transport, clock)


## Sets up the game-server half of the SDK from a settings object.
##
## [param server_config] is an `OpMatchServer.Config`.
func configure_server(server_config: _MatchServer.Config, transport: _Transport = null, clock: _Clock = null) -> RefCounted:
	var normalized := _Config.normalize_base_url(server_config.base_url)
	if normalized.is_empty() or not _Ids.is_uuid(server_config.environment_id) or not _Ids.is_uuid(server_config.server_id) or not _Ids.is_token_text(server_config.server_key, 4096):
		return _Result.failure(_Error.local(_Error.Kind.CONFIGURATION, "configure_server", "invalid_server_config"))
	var chosen_clock: _Clock = clock if clock != null else _Clock.new()
	var chosen_transport: _Transport = transport if transport != null else _HttpTransport.new(self)
	var api := _Api.new(normalized, server_config.environment_id, chosen_transport)
	api.diagnostics = _diagnostics
	var key := server_config.server_key
	api.set_bearer_provider(func() -> String: return key)
	server = _MatchServer.new(_Plugins.new(api, chosen_clock), server_config, chosen_clock)
	return _Result.success(null)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_leave_relay_rooms()
		if realtime != null:
			realtime.disconnect_realtime()


func _process(_delta: float) -> void:
	var now := Time.get_ticks_msec()
	if match_client != null:
		match_client.tick(now)
	if realtime != null:
		realtime.tick()
	_tick_relay_rooms()
	if rooms != null:
		rooms.tick(now)
	if server != null:
		server.tick(now)


func _tick_relay_rooms() -> void:
	var alive: Array = []
	for reference: WeakRef in _relay_rooms:
		var room: Variant = reference.get_ref()
		if room != null:
			room.tick()
			alive.append(reference)
	_relay_rooms = alive


func _leave_relay_rooms() -> void:
	for reference: WeakRef in _relay_rooms:
		var room: Variant = reference.get_ref()
		if room != null:
			room.leave()
	_relay_rooms = []


## True in the editor's binary and in a debug export. A test overrides it.
func _is_debug_build() -> bool:
	return OS.is_debug_build()


## A socket factory whose sockets run over the simulated line [param settings].
static func _simulated_factory(inner: Callable, settings: Dictionary, clock: _Clock) -> Callable:
	return func() -> RefCounted:
		return _SimulatedSocket.new(inner.call() if inner.is_valid() else _WsSocket.new(), settings, clock)


static func _profile_from_command_line() -> String:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--op-profile="):
			return argument.substr("--op-profile=".length())
	return ""
