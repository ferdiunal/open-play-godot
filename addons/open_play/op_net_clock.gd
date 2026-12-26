extends RefCounted
## The time to draw a remote player at.
##
## A sender (the host of a room) publishes its state at a steady rate and stamps every state with its own
## clock. Drawing the newest state as it arrives stutters, because the line delivers unevenly. This clock says
## which moment of the sender's time to draw instead: a little behind the newest state, so that there are
## states on both sides of it to blend, and moving on evenly.
##
## [codeblock]
## var clock := OpNetClock.new(1000.0 / 30.0)          # the sender publishes 30 times a second
## clock.observe(state["ms"], local_ms)                # for every state that arrives
## clock.advance(delta * 1000.0)                       # once a frame, after the frame's observe() calls
## draw_at(clock.render_ms())                          # blend the two states around this time
## [/codeblock]
##
## **How far behind** ([method buffer_ms]) follows the line: two send intervals when states arrive evenly, more
## when their arrival varies. **How it gets there:** the clock is never set to its target. It runs up to 2 %
## faster or 4 % slower until it is there, which nobody sees. So a line that gets slower or faster in the
## middle of a match does not make the players jump.
##
## **It never goes back.** When it has run past the newest state (the line stalled and came back slower) it waits
## until half of the buffer is there again. It skips forward only when it fell more than two buffers behind (the
## window was in the background). A difference over [constant RESTART_MS] means that the sender started its clock
## again: the clock then starts over too.
##
## **A burst counts once.** The connection is a TCP stream: after a stall several states arrive together. Only
## the newest of the states that arrive at the same local time moves the clock.
##
## The method is Mirror's snapshot interpolation (MIT, see `THIRD-PARTY-NOTICES.md` in this folder); the two rules
## above are different from it on purpose. Pure: no engine, no SDK, no wall clock. All times are milliseconds.

const _Smoothing = preload("op_smoothing.gd")

## The clock runs this much faster while it is too far behind (a share of the normal speed).
const CATCHUP_SPEED := 0.02
## And this much slower while it is too close to the newest state.
const SLOWDOWN_SPEED := 0.04
## It changes its speed when it is off by more than this many send intervals.
const DRIFT_INTERVALS := 1.0
## The difference is averaged over this long, in seconds.
const DRIFT_SECONDS := 1.0
## The unevenness of the arrivals is measured over this long, in seconds.
const DELIVERY_SECONDS := 2.0
## A newest state farther than this from where the clock stands is another clock: start over.
const RESTART_MS := 1000.0

## The send interval of the sender.
var interval_ms := 0.0
## How many send intervals the buffer holds on top of the one that is being drawn. 1 is enough for an even line.
var tolerance := 1.0
## The buffer is held between these two.
var min_buffer_ms := 0.0
var max_buffer_ms := 0.0
## How often the clock had to wait, to skip forward and to start over so far.
var waits := 0
var skips := 0
var restarts := 0

var _render := 0.0
var _speed := 1.0
var _started := false
var _just_started := false
var _waiting := false
var _newest := 0.0
var _fresh := false
var _arrived_at := 0.0
var _drift: _Smoothing = null
var _delivery: _Smoothing = null


## [param send_interval_ms] is how often the sender publishes. The buffer stays between [param min_ms] and
## [param max_ms]; 0 leaves the limit at two and at fifteen send intervals.
func _init(send_interval_ms: float, min_ms: float = 0.0, max_ms: float = 0.0) -> void:
	interval_ms = maxf(1.0, send_interval_ms)
	min_buffer_ms = min_ms if min_ms > 0.0 else 2.0 * interval_ms
	max_buffer_ms = maxf(min_buffer_ms, max_ms if max_ms > 0.0 else 15.0 * interval_ms)
	_drift = _Smoothing.new(roundi(DRIFT_SECONDS * 1000.0 / interval_ms))
	_delivery = _Smoothing.new(roundi(DELIVERY_SECONDS * 1000.0 / interval_ms))


## Notes that a state stamped [param remote_ms] (the sender's clock) arrived at [param local_ms] (the caller's
## clock, the one [method advance] moves). Returns `false` for a state that is not newer than the newest one:
## it came late or twice and says nothing.
func observe(remote_ms: float, local_ms: float) -> bool:
	if _started and remote_ms <= _newest and _newest - remote_ms <= RESTART_MS:
		return false
	if not _started or absf(remote_ms - _render) > RESTART_MS + buffer_ms():
		_restart(remote_ms, local_ms)
		return true
	if local_ms > _arrived_at:
		_delivery.add(local_ms - _arrived_at)
		_arrived_at = local_ms
	_newest = remote_ms
	_fresh = true
	return true


## Moves the clock by [param dt_ms] of the caller's time. Call it once a frame, also when nothing arrived.
## Returns [method render_ms].
func advance(dt_ms: float) -> float:
	if not _started:
		return 0.0
	if _just_started: # this frame's time passed before the first state came
		_just_started = false
		return _render
	var step := maxf(0.0, dt_ms)
	if _waiting and _newest - _render >= buffer_ms() * 0.5:
		_waiting = false
		_drift.reset()
	if not _waiting:
		_render += step * _speed
	if _fresh:
		_fresh = false
		_adjust()
	return _render


## The sender's time to draw at (0 before the first state).
func render_ms() -> float:
	return _render


## How far behind the newest state the clock wants to be.
func buffer_ms() -> float:
	return clampf(interval_ms * (1.0 + tolerance) + jitter_ms(), min_buffer_ms, max_buffer_ms)


## How uneven the arrivals are: the standard deviation of the time between two of them.
func jitter_ms() -> float:
	return _delivery.deviation()


## How far the clock is from where it wants to be, averaged: positive when it is too far behind.
func drift_ms() -> float:
	return 0.0 if _drift.count == 0 else _drift.value - buffer_ms()


## The speed the clock runs at: 1 is normal, 0 while it waits.
func speed() -> float:
	return 0.0 if _waiting else _speed


## The time stamp of the newest state (0 before the first one).
func newest_ms() -> float:
	return _newest


## True once a state has arrived.
func is_started() -> bool:
	return _started


## Forgets everything, the measured line too.
func reset() -> void:
	_started = false
	_just_started = false
	_render = 0.0
	_newest = 0.0
	_speed = 1.0
	_fresh = false
	_waiting = false
	_drift.reset()
	_delivery.reset()


## Starts at the state [param remote_ms]. What is known about the line stays: it is still the same line.
func _restart(remote_ms: float, local_ms: float) -> void:
	if _started:
		restarts += 1
	_started = true
	_just_started = true
	_newest = remote_ms
	_arrived_at = local_ms
	_render = remote_ms - buffer_ms()
	_speed = 1.0
	_fresh = false
	_waiting = false
	_drift.reset()


## Works out the speed after a frame that brought a state.
func _adjust() -> void:
	var buffer := buffer_ms()
	var behind := _newest - _render
	if behind < 0.0:
		if not _waiting:
			_waiting = true
			waits += 1
		return
	if _waiting:
		return
	if behind > 2.0 * buffer:
		_render = _newest - 2.0 * buffer
		behind = 2.0 * buffer
		skips += 1
		_drift.reset()
	_drift.add(behind)
	var off := _drift.value - buffer
	var threshold := DRIFT_INTERVALS * interval_ms
	if off > threshold:
		_speed = 1.0 + CATCHUP_SPEED
	elif off < -threshold:
		_speed = 1.0 - SLOWDOWN_SPEED
	else:
		_speed = 1.0
