extends RefCounted
## The HTTP seam of the SDK.
##
## Everything above this class (sign-in, sessions, plugin calls, the match
## client and server) talks to the network only through `send()`. The default
## implementation is `op_http_transport.gd`, which wraps Godot's `HTTPRequest`.
## Tests, and games with their own networking stack, provide a subclass.
##
## A subclass overrides [method send]. It may be a coroutine.

## Why no answer arrived.
enum Failure {
	## An answer arrived (see `status`).
	NONE,
	## The connection could not be made or broke.
	NETWORK,
	## The call ran out of time.
	TIMEOUT,
	## The call was cancelled.
	CANCELLED,
	## The answer was larger than `max_response_bytes`.
	TOO_LARGE,
}


## One HTTP request.
class Request:
	## HTTP method: `GET`, `POST`, ...
	var method := "GET"
	## Absolute URL.
	var url := ""
	## Header names and values (`String` to `String`).
	var headers := {}
	## Request body text (UTF-8), empty for none.
	var body := ""
	## Total time allowed, in milliseconds.
	var timeout_ms := 15000
	## Largest answer body accepted, in bytes.
	var max_response_bytes := 2097152


## One HTTP answer, or the reason there is none.
class Response:
	## HTTP status code, 0 when `failure` is not `NONE`.
	var status := 0
	## Response headers with lower-cased names (`String` to `String`).
	var headers := {}
	## Raw response body.
	var body := PackedByteArray()
	## Why no answer arrived, `NONE` when one did.
	var failure := 0


## Sends [param request] and returns the answer.
##
## Subclasses must override this. It is awaited by the SDK, so it may take
## several frames. It must not throw and must return a `Response` even on
## failure (set `failure`).
func send(_request: Request) -> Response:
	push_error("OpTransport.send() must be overridden.")
	var response := Response.new()
	response.failure = Failure.NETWORK
	return response
