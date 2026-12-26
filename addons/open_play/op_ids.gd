extends RefCounted
## Identifier helpers: random UUIDs, UUID validation and random hex.

static var _uuid_pattern: RegEx = null


## Returns a random version 4 UUID in lowercase hyphenated form.
##
## The bytes come from the engine's cryptographically secure generator.
static func uuid4() -> String:
	var bytes := Crypto.new().generate_random_bytes(16)
	bytes[6] = (bytes[6] & 0x0F) | 0x40
	bytes[8] = (bytes[8] & 0x3F) | 0x80
	var hex := bytes.hex_encode()
	return "%s-%s-%s-%s-%s" % [hex.substr(0, 8), hex.substr(8, 4), hex.substr(12, 4), hex.substr(16, 4), hex.substr(20, 12)]


## Returns [param byte_count] random bytes as lowercase hex (2 characters per byte).
static func random_hex(byte_count: int) -> String:
	return Crypto.new().generate_random_bytes(byte_count).hex_encode()


## True when [param text] is a UUID in the 8-4-4-4-12 hexadecimal form.
static func is_uuid(text: String) -> bool:
	if _uuid_pattern == null:
		_uuid_pattern = RegEx.create_from_string("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
	return _uuid_pattern.search(text) != null


## True when [param text] is a key of the match plugin (mode, region, map): `^[a-z][a-z0-9_]{0,31}$`.
static func is_wire_key(text: String) -> bool:
	if text.is_empty() or text.length() > 32:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		var letter := c >= 0x61 and c <= 0x7A
		var other := (c >= 0x30 and c <= 0x39) or c == 0x5F
		if i == 0 and not letter:
			return false
		if not letter and not other:
			return false
	return true


## True when [param text] is a build label of the match plugin: `^[0-9A-Za-z._-]{1,40}$`.
static func is_build_label(text: String) -> bool:
	if text.is_empty() or text.length() > 40:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		var ok := (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x2E or c == 0x5F or c == 0x2D
		if not ok:
			return false
	return true


## True when [param text] is exactly 64 lowercase hexadecimal characters.
static func is_hex64(text: String) -> bool:
	if text.length() != 64:
		return false
	for i in 64:
		var c := text.unicode_at(i)
		if not ((c >= 0x30 and c <= 0x39) or (c >= 0x61 and c <= 0x66)):
			return false
	return true


## True when every character of [param text] is printable ASCII (0x21 to 0x7E)
## and the length is between 1 and [param max_length].
static func is_token_text(text: String, max_length: int = 4096) -> bool:
	if text.is_empty() or text.length() > max_length:
		return false
	for i in text.length():
		var c := text.unicode_at(i)
		if c < 0x21 or c > 0x7E:
			return false
	return true
