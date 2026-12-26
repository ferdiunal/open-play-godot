extends RefCounted
## A ticket verifier bound to one game server.
##
## It knows the server id, the environment, the clock and the match secrets of
## the matches the server was assigned, and it remembers which nonces it has
## already accepted, so one ticket is accepted at most once per match.
##
## A nonce is remembered as soon as its ticket verifies, whether or not the
## redemption at Open Play that follows succeeds. A player whose redemption
## failed asks for a new ticket (every request yields a fresh nonce), so the
## same ticket is never accepted twice by one server.

const _Ticket = preload("op_ticket.gd")
const _Clock = preload("op_clock.gd")

var _server_id := ""
var _environment_id := ""
var _clock: _Clock = null
var _secrets := {}
var _seen := {}


## [param server_id] is this server's id, [param environment_id] the environment
## (empty to skip that check), [param clock] the time source.
func _init(server_id: String, environment_id: String = "", clock: _Clock = null) -> void:
	_server_id = server_id
	_environment_id = environment_id
	_clock = clock if clock != null else _Clock.new()


## Starts accepting tickets for [param session_id] signed with [param match_secret].
##
## Any earlier record of that session's nonces is dropped.
func begin_session(session_id: String, match_secret: PackedByteArray) -> void:
	var key := session_id.to_lower()
	_secrets[key] = match_secret
	_seen[key] = {}


## Stops accepting tickets for [param session_id] and forgets its nonces and secret.
func end_session(session_id: String) -> void:
	var key := session_id.to_lower()
	_secrets.erase(key)
	_seen.erase(key)


## True while tickets for [param session_id] are accepted.
func has_session(session_id: String) -> bool:
	return _secrets.has(session_id.to_lower())


## Verifies [param ticket] for [param session_id].
##
## Returns a `Verdict` (see `op_ticket.gd`). A ticket whose nonce was already
## accepted for the session is `REPLAYED`; a session that was never begun is
## `WRONG_SESSION`.
func verify(ticket: String, session_id: String) -> _Ticket.Verdict:
	var key := session_id.to_lower()
	if not _secrets.has(key):
		return _Ticket.refusal(_Ticket.Failure.WRONG_SESSION)
	var expected := {"server_id": _server_id, "session_id": session_id, "environment_id": _environment_id}
	var verdict := _Ticket.verify(ticket, _secrets[key], expected, _clock.now_ms())
	if not verdict.ok:
		return verdict
	var nonce: String = verdict.claims.nonce
	if _seen[key].has(nonce):
		return _Ticket.refusal(_Ticket.Failure.REPLAYED)
	_seen[key][nonce] = true
	return verdict
