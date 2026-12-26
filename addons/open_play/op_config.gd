extends RefCounted
## Validation of the connection settings.

## The version of this SDK.
const VERSION := "0.2.0"

const _LOOPBACK_HOSTS := ["127.0.0.1", "localhost", "[::1]"]


## Normalizes an API root URL; returns an empty string when it is not acceptable.
##
## The root must use `https`. Plain `http` is accepted only for a loopback
## host (`127.0.0.1`, `localhost`, `[::1]`) so local development works and no
## token ever travels in clear text over a network. User info, a query string
## and a fragment are rejected. Trailing slashes are removed; a path prefix
## such as `/api` is kept.
static func normalize_base_url(raw: String) -> String:
	if raw.is_empty() or raw != raw.strip_edges():
		return ""
	for i in raw.length():
		var c := raw.unicode_at(i)
		if c < 0x21 or c == 0x7F or c == 0x5C:
			return ""
	if raw.contains("?") or raw.contains("#") or raw.contains("@"):
		return ""
	var scheme := ""
	var rest := ""
	if raw.begins_with("https://"):
		scheme = "https"
		rest = raw.substr(8)
	elif raw.begins_with("http://"):
		scheme = "http"
		rest = raw.substr(7)
	else:
		return ""
	var slash := rest.find("/")
	var authority := rest if slash < 0 else rest.substr(0, slash)
	var path := "" if slash < 0 else rest.substr(slash)
	var host := authority
	if authority.begins_with("["):
		var close := authority.find("]")
		if close < 0:
			return ""
		host = authority.substr(0, close + 1)
		var after := authority.substr(close + 1)
		if after != "" and not _valid_port(after):
			return ""
	else:
		var colon := authority.rfind(":")
		if colon >= 0:
			if not _valid_port(authority.substr(colon)):
				return ""
			host = authority.substr(0, colon)
	if host.is_empty():
		return ""
	if scheme == "http" and not _LOOPBACK_HOSTS.has(host.to_lower()):
		return ""
	while path.ends_with("/"):
		path = path.left(path.length() - 1)
	return "%s://%s%s" % [scheme, authority, path]


static func _valid_port(text: String) -> bool:
	if not text.begins_with(":") or text.length() < 2 or text.length() > 6:
		return false
	for i in range(1, text.length()):
		var c := text.unicode_at(i)
		if c < 0x30 or c > 0x39:
			return false
	return true


## Default for `realtime.max_pending_inputs`: inputs one subscription may have in flight.
const DEFAULT_MAX_PENDING_INPUTS := 8
## Default for `realtime.reconnect_base_ms`: the first reconnect delay.
const DEFAULT_RECONNECT_BASE_MS := 1000


## Derives the `Origin` the realtime client sends from an API root URL.
##
## The server ties a realtime ticket to the `Origin` it was issued for and wants the same one on the
## WebSocket upgrade, so the value is computed once from the configuration: `scheme://host` with the host
## lower-cased, the path dropped and the port kept only when it is not the default of the scheme
## (`https://studio.open-play.tech` for `https://Studio.open-play.tech:443/api`). The studio must list this
## value among the allowed origins of the environment. Returns an empty string when [param base_url] is not
## acceptable (see [method normalize_base_url]).
static func derive_origin(base_url: String) -> String:
	var normalized := normalize_base_url(base_url)
	if normalized.is_empty():
		return ""
	var scheme_end := normalized.find("://")
	var scheme := normalized.substr(0, scheme_end)
	var rest := normalized.substr(scheme_end + 3)
	var slash := rest.find("/")
	var authority := rest if slash < 0 else rest.substr(0, slash)
	var host := authority
	var port_text := ""
	if authority.begins_with("["):
		var close := authority.find("]")
		host = authority.substr(0, close + 1)
		var after := authority.substr(close + 1)
		if after.begins_with(":"):
			port_text = after.substr(1)
	else:
		var colon := authority.rfind(":")
		if colon >= 0:
			host = authority.substr(0, colon)
			port_text = authority.substr(colon + 1)
	var origin := "%s://%s" % [scheme, host.to_lower()]
	if port_text != "":
		var port := port_text.to_int()
		var default_port := 443 if scheme == "https" else 80
		if port != default_port:
			origin += ":%d" % port
	return origin


## Checks an `origin` the game configured itself and returns its normal form, or an empty string.
##
## It must be `http(s)://host[:port]`: no path (one trailing slash is tolerated), no query, no fragment, no
## user info, and plain `http` only for a loopback host. Case and default ports are normalized like
## [method derive_origin].
static func normalize_origin(raw: String) -> String:
	var text := raw
	if text.ends_with("/"):
		text = text.left(text.length() - 1)
	var normalized := normalize_base_url(text)
	if normalized.is_empty() or normalized.substr(normalized.find("://") + 3).contains("/"):
		return ""
	return derive_origin(normalized)


## The realtime WebSocket URL of an API root: `wss://` (or `ws://` for loopback `http`) plus the root,
## including a path prefix such as `/api/<name>`, plus `/v1/realtime/ws`. No query string is ever added: the
## server refuses a ticket in the URL. Returns an empty string when [param base_url] is not acceptable.
static func realtime_url(base_url: String) -> String:
	var normalized := normalize_base_url(base_url)
	if normalized.is_empty():
		return ""
	var socket_root := ("wss://" + normalized.substr(8)) if normalized.begins_with("https://") else ("ws://" + normalized.substr(7))
	return socket_root + "/v1/realtime/ws"


## Reads the `realtime` options of `configure()`.
##
## [param raw] is `null` (all defaults) or a dictionary with the optional integer keys
## `max_pending_inputs` (1 to 32, default 8: inputs one subscription may have in flight) and
## `reconnect_base_ms` (100 to 10000, default 1000: the first reconnect delay). A value outside its range,
## of another type, or an unknown key is refused instead of being clamped silently.
## Returns `{ok, value ({max_pending_inputs, reconnect_base_ms}), reason}`.
static func parse_realtime_options(raw: Variant) -> Dictionary:
	var settings := {"max_pending_inputs": DEFAULT_MAX_PENDING_INPUTS, "reconnect_base_ms": DEFAULT_RECONNECT_BASE_MS}
	if raw == null:
		return {"ok": true, "value": settings, "reason": ""}
	if not (raw is Dictionary):
		return {"ok": false, "value": settings, "reason": "realtime_options_invalid"}
	for key in raw:
		if not settings.has(key):
			return {"ok": false, "value": settings, "reason": "realtime_option_unknown"}
	var limits := {"max_pending_inputs": [1, 32], "reconnect_base_ms": [100, 10000]}
	for key in limits:
		if not raw.has(key):
			continue
		var value: Variant = raw[key]
		if typeof(value) != TYPE_INT or value < limits[key][0] or value > limits[key][1]:
			return {"ok": false, "value": settings, "reason": "realtime_%s_out_of_range" % key}
		settings[key] = value
	return {"ok": true, "value": settings, "reason": ""}
