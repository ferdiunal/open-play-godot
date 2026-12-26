extends RefCounted
## How good a line is: the round trip, how much it varies, and the traffic.
##
## Feed it with [method sample] (a measured round trip) and, for the traffic, [method count_sent] and
## [method count_received]; read it whenever you draw. `OpenPlay.realtime.link_meter` is one for the line between the
## game and Open Play and is fed by the realtime client. A game that knows how long another player's answer
## takes keeps one of its own:
##
## [codeblock]
## var ping := OpLinkMeter.new()
## ping.sample(now_ms - sent_at_ms)
## label.text = "%d ms" % roundi(ping.rtt_ms())
## label.modulate = Color.RED if ping.quality() == OpLinkMeter.Quality.POOR else Color.WHITE
## [/codeblock]
##
## The quality steps come from Mirror's `ConnectionQuality` (MIT, see `THIRD-PARTY-NOTICES.md` in this folder), with
## tighter limits for the variation. Pure: no engine, no wall clock. All times are milliseconds.

const _Smoothing = preload("op_smoothing.gd")

## How a line feels in a fast game.
enum Quality {
	## Too few measurements yet.
	ESTIMATING,
	## Hard to play: over 400 ms, or a very uneven line.
	POOR,
	## The delay is felt: up to 400 ms.
	FAIR,
	## Good for everybody but the most competitive: up to 200 ms.
	GOOD,
	## Up to 100 ms and even.
	EXCELLENT,
}

## How many round trips the average covers.
const RTT_SAMPLES := 20
## Fewer measurements than this say nothing about the quality.
const MIN_SAMPLES := 5
## The longest round trip and the largest variation of each quality.
const EXCELLENT_RTT_MS := 100.0
const EXCELLENT_JITTER_MS := 30.0
const GOOD_RTT_MS := 200.0
const GOOD_JITTER_MS := 60.0
const FAIR_RTT_MS := 400.0
const FAIR_JITTER_MS := 120.0
## The traffic of a second is counted over a window of this length.
const TRAFFIC_WINDOW_MS := 1000

## The traffic so far.
var sent_messages := 0
var sent_bytes := 0
var received_messages := 0
var received_bytes := 0

var _rtt := _Smoothing.new(RTT_SAMPLES)
var _window_at := -1
var _window_start: Array = [0, 0, 0, 0]
var _per_second: Array = [0, 0, 0, 0]


## Notes one measured round trip. A negative one is ignored.
func sample(rtt: float) -> void:
	if rtt >= 0.0:
		_rtt.add(rtt)


## The averaged round trip (0 before the first measurement).
func rtt_ms() -> float:
	return _rtt.value


## How much the round trip varies (its standard deviation).
func jitter_ms() -> float:
	return _rtt.deviation()


## How many round trips were measured since the last [method reset].
func samples() -> int:
	return _rtt.count


## The quality of the line, one of [enum Quality].
func quality() -> int:
	if _rtt.count < MIN_SAMPLES:
		return Quality.ESTIMATING
	return quality_of(rtt_ms(), jitter_ms())


## The quality of a line with this round trip and this variation.
static func quality_of(rtt: float, jitter: float) -> int:
	if rtt <= EXCELLENT_RTT_MS and jitter <= EXCELLENT_JITTER_MS:
		return Quality.EXCELLENT
	if rtt <= GOOD_RTT_MS and jitter <= GOOD_JITTER_MS:
		return Quality.GOOD
	if rtt <= FAIR_RTT_MS and jitter <= FAIR_JITTER_MS:
		return Quality.FAIR
	return Quality.POOR


## Counts one message of [param bytes] that was sent.
func count_sent(bytes: int) -> void:
	sent_messages += 1
	sent_bytes += bytes


## Counts one message of [param bytes] that was received.
func count_received(bytes: int) -> void:
	received_messages += 1
	received_bytes += bytes


## Moves the traffic window. Whoever owns the meter calls it every frame with a clock in milliseconds.
func tick(now_ms: int) -> void:
	var totals := [sent_messages, sent_bytes, received_messages, received_bytes]
	if _window_at < 0:
		_window_at = now_ms
		_window_start = totals
		return
	var passed := now_ms - _window_at
	if passed < TRAFFIC_WINDOW_MS:
		return
	for i in 4:
		_per_second[i] = roundi((totals[i] - _window_start[i]) * 1000.0 / passed)
	_window_at = now_ms
	_window_start = totals


## The traffic of the last whole second: `{sent_messages, sent_bytes, received_messages, received_bytes}`.
func per_second() -> Dictionary:
	return {"sent_messages": _per_second[0], "sent_bytes": _per_second[1], "received_messages": _per_second[2], "received_bytes": _per_second[3]}


## Forgets the round trips (the line is a new one). The traffic counters stay.
func reset() -> void:
	_rtt.reset()
