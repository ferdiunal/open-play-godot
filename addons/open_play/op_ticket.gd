extends RefCounted
## Verification of match entry tickets (the game server side).
##
## A player gets a ticket from Open Play and shows it to the game server when
## connecting. The server checks it locally, without a network call, and then
## redeems it once at Open Play (`match.session.consume`).
##
## Ticket format:
## [codeblock]
## opmt1.<payload>.<mac>
## [/codeblock]
## `payload` is the base64url (no padding) of a canonical JSON object whose
## values are all strings. `mac` is the base64url of
## `HMAC-SHA256(match_secret, "opmt1." + payload)`, where `payload` is the
## base64url text exactly as it appears in the ticket.
##
## Canonical JSON of the payload: UTF-8, no spaces, the keys in the fixed order
## `v`, `e`, `m`, `p`, `s`, `t`, `n`, `x`, every value a string:
## - `v` version, `"1"`
## - `e` environment id (UUID)
## - `m` match session id (UUID)
## - `p` player id (UUID)
## - `s` game server id (UUID)
## - `t` team
## - `n` single-use nonce, 16 random bytes as base64url
## - `x` expiry as Unix milliseconds in canonical decimal text
##
## The match secret is per match and handed to the server in its assignment.
## It is a 32-byte key, delivered either as 64 hex characters or as 43
## base64url characters ([method secret_from_wire] accepts both).
##
## The checks run in this order and the first failure wins: shape, MAC,
## payload form, version, environment, server, session, expiry, and finally
## (in [class Verifier] only) replay.

const _B64 = preload("op_base64url.gd")
const _Json = preload("op_json.gd")
const _Ids = preload("op_ids.gd")
const _Clock = preload("op_clock.gd")

## Prefix and version marker of the ticket format.
const PREFIX := "opmt1"
## The only payload version this SDK accepts.
const VERSION := "1"
## Length of the MAC and of the match secret, in bytes.
const MAC_BYTES := 32
## Length of the nonce, in bytes.
const NONCE_BYTES := 16

const _KEYS := ["v", "e", "m", "p", "s", "t", "n", "x"]

## Why a ticket was refused.
enum Failure {
	NONE,
	## Not three parts, wrong prefix, bad base64url, not the expected JSON shape, or a bad field.
	MALFORMED,
	## The signature does not match: forged, altered, or signed with another secret.
	BAD_MAC,
	## The payload version is not supported.
	BAD_VERSION,
	## The ticket was issued for another environment.
	WRONG_ENVIRONMENT,
	## The ticket names another game server.
	WRONG_SERVER,
	## The ticket belongs to another match.
	WRONG_SESSION,
	## The ticket has expired.
	EXPIRED,
	## The same ticket was already shown to this server for this match.
	REPLAYED,
}


## What a valid ticket says.
class Claims:
	var environment_id := ""
	var session_id := ""
	var player_id := ""
	var server_id := ""
	var team := ""
	## The single-use nonce as base64url text.
	var nonce := ""
	var expires_at_ms := 0


## Outcome of a verification.
class Verdict:
	var ok := false
	## `Failure.NONE` when `ok`.
	var failure := 0
	## The ticket's claims when `ok`, otherwise `null`.
	var claims: Claims = null


## Verifies a ticket without any state (no replay check).
##
## [param ticket] is the ticket text. [param match_secret] is the 32-byte match
## secret. [param expected] holds `server_id` and `session_id` (and optionally
## `environment_id`) the ticket must name. [param now_ms] is the current Unix
## time in milliseconds; a ticket is valid while `now_ms < expires_at_ms`.
static func verify(ticket: String, match_secret: PackedByteArray, expected: Dictionary, now_ms: int) -> Verdict:
	var parts := ticket.split(".")
	if parts.size() != 3 or parts[0] != PREFIX or parts[1].is_empty() or parts[2].is_empty():
		return refusal(Failure.MALFORMED)
	var payload_text := parts[1]
	var payload := _B64.decode(payload_text)
	var mac := _B64.decode(parts[2])
	if not payload["ok"] or not mac["ok"] or mac["value"].size() != MAC_BYTES or match_secret.size() == 0:
		return refusal(Failure.MALFORMED)
	var message := (PREFIX + "." + payload_text).to_utf8_buffer()
	var crypto := Crypto.new()
	var expected_mac := crypto.hmac_digest(HashingContext.HASH_SHA256, match_secret, message)
	if not crypto.constant_time_compare(expected_mac, mac["value"]):
		return refusal(Failure.BAD_MAC)
	var document := _Json.parse_bytes(payload["value"], 1024)
	if not document["ok"] or not (document["value"] is Dictionary):
		return refusal(Failure.MALFORMED)
	var fields: Dictionary = document["value"]
	if typeof(fields.get("v")) != TYPE_STRING:
		return refusal(Failure.MALFORMED)
	if fields["v"] != VERSION:
		return refusal(Failure.BAD_VERSION)
	if fields.size() != _KEYS.size():
		return refusal(Failure.MALFORMED)
	for key in _KEYS:
		if typeof(fields.get(key)) != TYPE_STRING:
			return refusal(Failure.MALFORMED)
	var expiry := _Json.parse_i64_text(fields["x"])
	var nonce := _B64.decode(fields["n"])
	if not expiry["ok"] or not nonce["ok"] or nonce["value"].size() != NONCE_BYTES:
		return refusal(Failure.MALFORMED)
	if not _Ids.is_uuid(fields["p"]) or not _Ids.is_uuid(fields["e"]) or not _Ids.is_uuid(fields["m"]) or not _Ids.is_uuid(fields["s"]) or fields["t"].is_empty():
		return refusal(Failure.MALFORMED)
	var expected_environment := String(expected.get("environment_id", ""))
	if expected_environment != "" and String(fields["e"]).to_lower() != expected_environment.to_lower():
		return refusal(Failure.WRONG_ENVIRONMENT)
	if String(fields["s"]).to_lower() != String(expected.get("server_id", "")).to_lower():
		return refusal(Failure.WRONG_SERVER)
	if String(fields["m"]).to_lower() != String(expected.get("session_id", "")).to_lower():
		return refusal(Failure.WRONG_SESSION)
	if now_ms >= expiry["value"]:
		return refusal(Failure.EXPIRED)
	var claims := Claims.new()
	claims.environment_id = fields["e"]
	claims.session_id = fields["m"]
	claims.player_id = fields["p"]
	claims.server_id = fields["s"]
	claims.team = fields["t"]
	claims.nonce = fields["n"]
	claims.expires_at_ms = expiry["value"]
	var verdict := Verdict.new()
	verdict.ok = true
	verdict.failure = Failure.NONE
	verdict.claims = claims
	return verdict


## Decodes a match secret as delivered in an assignment: 64 hex characters or
## 43 base64url characters, both meaning exactly 32 bytes.
##
## Returns `{ok, value (PackedByteArray), error}`.
static func secret_from_wire(text: String) -> Dictionary:
	if _Ids.is_hex64(text):
		return {"ok": true, "value": text.hex_decode(), "error": ""}
	var decoded := _B64.decode(text)
	if decoded["ok"] and decoded["value"].size() == MAC_BYTES:
		return {"ok": true, "value": decoded["value"], "error": ""}
	return {"ok": false, "value": PackedByteArray(), "error": "the match secret must be 32 bytes as hex or base64url"}


## Name of a failure, for example `"bad_mac"`; safe to log and send as a reason.
static func failure_name(failure: int) -> String:
	var key: Variant = Failure.find_key(failure)
	return "" if key == null else String(key).to_lower()


## Builds a verdict that refuses a ticket for [param failure].
static func refusal(failure: int) -> Verdict:
	var verdict := Verdict.new()
	verdict.ok = false
	verdict.failure = failure
	return verdict
