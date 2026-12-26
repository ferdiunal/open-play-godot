extends RefCounted
## An exponential moving average with its standard deviation.
##
## Averages about the last `n` observations without keeping them: one addition per value. Adapted from Mirror's
## `ExponentialMovingAverage` (MIT, see `THIRD-PARTY-NOTICES.md` in this folder).
##
## Pure: no engine, no clock.

## The average so far (0 before the first value).
var value := 0.0
## The variance of the values around the average.
var variance := 0.0
## How many values were added since the last [method reset].
var count := 0

var _alpha := 1.0


## [param n] is how many observations the average covers, at least 1.
func _init(n: int) -> void:
	_alpha = 2.0 / (maxi(1, n) + 1.0)


## Adds one observation. The first one is the average.
func add(observation: float) -> void:
	count += 1
	if count == 1:
		value = observation
		variance = 0.0
		return
	var delta := observation - value
	value += _alpha * delta
	variance = (1.0 - _alpha) * (variance + _alpha * delta * delta)


## The standard deviation: how far the values usually are from the average, in their own unit.
func deviation() -> float:
	return sqrt(variance)


## Forgets everything.
func reset() -> void:
	value = 0.0
	variance = 0.0
	count = 0
