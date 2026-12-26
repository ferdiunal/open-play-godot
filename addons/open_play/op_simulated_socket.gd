extends "op_realtime_socket.gd"
## A realtime socket on a bad line: delay, variation and loss on top of a real socket, for tests.
##
## Two games on one desk talk without any delay, so a match that only works there looks fine. Switch the bad line
## on when you configure the SDK, in a debug build:
##
## [codeblock]
## OpenPlay.configure({
##     "base_url": ..., "environment_id": ...,
##     "simulate_link": {"latency_ms": 60, "jitter_ms": 20, "loss_percent": 1},
## })
## [/codeblock]
##
## - `latency_ms` (0 to 2000): added to every message, in **each** direction. 60 adds 120 to the round trip.
## - `jitter_ms` (0 to 1000): up to this much more, at random.
## - `loss_percent` (0 to 50): the share of the messages that get lost on the way. The connection is a TCP stream:
##   nothing disappears and the order stays. A lost message is sent again, so it comes `retransmit_ms` later and
##   **everything behind it waits**.
## - `retransmit_ms` (0 to 5000, default 200): how long that takes.
## - `seed` (optional): the same number gives the same line again.
##
## Connecting and closing are not delayed. A message that is still on its way when the socket closes is lost.
## The idea is Mirror's `LatencySimulation` (MIT, see `THIRD-PARTY-NOTICES.md` in this folder), rewritten for a stream.

const _Clock = preload("op_clock.gd")

## The options and the range of each.
const LIMITS := {
	"latency_ms": [0, 2000],
	"jitter_ms": [0, 1000],
	"loss_percent": [0, 50],
	"retransmit_ms": [0, 5000],
	"seed": [0, 9007199254740991],
}
const DEFAULTS := {"latency_ms": 0, "jitter_ms": 0, "loss_percent": 0, "retransmit_ms": 200}

var _inner: RefCounted = null
var _clock: _Clock = null
var _settings := {}
var _rng := RandomNumberGenerator.new()
## The messages on their way: `[due_ms, text]`, in order.
var _outbound: Array = []
var _inbound: Array = []


## [param inner] is the socket that really talks. [param settings] is what [method parse_options] returned.
func _init(inner: RefCounted, settings: Dictionary, clock: _Clock) -> void:
	_inner = inner
	_settings = settings
	_clock = clock
	if settings.has("seed"):
		_rng.seed = settings["seed"]
	else:
		_rng.randomize()


## Checks the `simulate_link` option. Returns `{ok, value, reason}`; an unknown name or a value out of range is
## an error, nothing is clipped.
static func parse_options(raw: Variant) -> Dictionary:
	var settings := DEFAULTS.duplicate()
	if not (raw is Dictionary):
		return {"ok": false, "value": {}, "reason": "simulate_link_invalid"}
	for key: Variant in raw:
		if not LIMITS.has(key):
			return {"ok": false, "value": {}, "reason": "simulate_link_option_unknown"}
		var value: Variant = raw[key]
		if typeof(value) != TYPE_INT or value < LIMITS[key][0] or value > LIMITS[key][1]:
			return {"ok": false, "value": {}, "reason": "simulate_link_%s_out_of_range" % key}
		settings[key] = value
	return {"ok": true, "value": settings, "reason": ""}


func connect_to(url: String, origin: String, protocol: String) -> int:
	_outbound.clear()
	_inbound.clear()
	return _inner.connect_to(url, origin, protocol)


func poll() -> void:
	var now := _clock.ticks_ms()
	_flush(now)
	_inner.poll()
	while true:
		var text: Variant = _inner.receive()
		if text == null:
			break
		_put(_inbound, now, text)


func ready_state() -> int:
	return _inner.ready_state()


func send_text(text: String) -> int:
	if _inner.ready_state() != State.OPEN:
		return ERR_UNCONFIGURED
	var now := _clock.ticks_ms()
	_put(_outbound, now, text)
	_flush(now)
	return OK


func receive() -> Variant:
	if _inbound.is_empty() or _inbound[0][0] > _clock.ticks_ms():
		return null
	return _inbound.pop_front()[1]


func close(code: int, reason: String) -> void:
	_outbound.clear()
	_inbound.clear()
	_inner.close(code, reason)


func close_code() -> int:
	return _inner.close_code()


func close_reason() -> String:
	return _inner.close_reason()


func selected_protocol() -> String:
	return _inner.selected_protocol()


func failure() -> String:
	return _inner.failure()


## Sends the messages whose time has come.
func _flush(now: int) -> void:
	while not _outbound.is_empty() and _outbound[0][0] <= now:
		_inner.send_text(_outbound.pop_front()[1])


## Puts a message on its way. It never overtakes the one before it.
func _put(queue: Array, now: int, text: String) -> void:
	var due: int = now + _settings["latency_ms"]
	if _settings["jitter_ms"] > 0:
		due += _rng.randi_range(0, _settings["jitter_ms"])
	if _settings["loss_percent"] > 0 and _rng.randi_range(1, 100) <= _settings["loss_percent"]:
		due += _settings["retransmit_ms"]
	if not queue.is_empty():
		due = maxi(due, queue.back()[0])
	queue.append([due, text])
