extends RefCounted
## Time source of the SDK.
##
## The SDK never reads the system clock directly: ticket expiry, polling and
## retry delays all go through an instance of this class so tests (and games
## that need a server-synchronized clock) can replace it.


## Current Unix time in milliseconds (wall clock).
func now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


## Monotonic milliseconds since the engine started; used for timers.
func ticks_ms() -> int:
	return Time.get_ticks_msec()


## Waits for [param milliseconds]. This is a coroutine: use `await`.
func sleep_ms(milliseconds: int) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or milliseconds <= 0:
		return
	await tree.create_timer(milliseconds / 1000.0).timeout
