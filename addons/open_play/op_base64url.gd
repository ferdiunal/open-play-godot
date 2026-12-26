extends RefCounted
## Strict base64url (RFC 4648, section 5) without padding.
##
## Match tickets use this encoding. The decoder is strict on purpose: it rejects
## the standard alphabet (`+` and `/`), padding (`=`), whitespace, and trailing
## bits that are not zero, so one byte string has exactly one text form.

const _ALPHABET := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


## Encodes bytes as base64url text without padding.
static func encode(data: PackedByteArray) -> String:
	var out := PackedByteArray()
	var n := data.size()
	var i := 0
	while i + 2 < n:
		var v := (data[i] << 16) | (data[i + 1] << 8) | data[i + 2]
		out.append(_ALPHABET.unicode_at((v >> 18) & 63))
		out.append(_ALPHABET.unicode_at((v >> 12) & 63))
		out.append(_ALPHABET.unicode_at((v >> 6) & 63))
		out.append(_ALPHABET.unicode_at(v & 63))
		i += 3
	var rest := n - i
	if rest == 1:
		var v1 := data[i] << 16
		out.append(_ALPHABET.unicode_at((v1 >> 18) & 63))
		out.append(_ALPHABET.unicode_at((v1 >> 12) & 63))
	elif rest == 2:
		var v2 := (data[i] << 16) | (data[i + 1] << 8)
		out.append(_ALPHABET.unicode_at((v2 >> 18) & 63))
		out.append(_ALPHABET.unicode_at((v2 >> 12) & 63))
		out.append(_ALPHABET.unicode_at((v2 >> 6) & 63))
	return out.get_string_from_ascii()


## Decodes strict base64url text.
##
## Returns `{ok, value (PackedByteArray), error}`.
static func decode(text: String) -> Dictionary:
	var n := text.length()
	if n % 4 == 1:
		return _failure("invalid length")
	var sextets := PackedInt32Array()
	sextets.resize(n)
	for i in n:
		var v := _sextet(text.unicode_at(i))
		if v < 0:
			return _failure("invalid character")
		sextets[i] = v
	var out := PackedByteArray()
	var i2 := 0
	while i2 + 3 < n:
		var v4 := (sextets[i2] << 18) | (sextets[i2 + 1] << 12) | (sextets[i2 + 2] << 6) | sextets[i2 + 3]
		out.append((v4 >> 16) & 0xFF)
		out.append((v4 >> 8) & 0xFF)
		out.append(v4 & 0xFF)
		i2 += 4
	var rest := n - i2
	if rest == 2:
		if (sextets[i2 + 1] & 0x0F) != 0:
			return _failure("non-canonical trailing bits")
		out.append(((sextets[i2] << 2) | (sextets[i2 + 1] >> 4)) & 0xFF)
	elif rest == 3:
		if (sextets[i2 + 2] & 0x03) != 0:
			return _failure("non-canonical trailing bits")
		var v3 := (sextets[i2] << 10) | (sextets[i2 + 1] << 4) | (sextets[i2 + 2] >> 2)
		out.append((v3 >> 8) & 0xFF)
		out.append(v3 & 0xFF)
	return {"ok": true, "value": out, "error": ""}


static func _sextet(code: int) -> int:
	if code >= 0x41 and code <= 0x5A:
		return code - 0x41
	if code >= 0x61 and code <= 0x7A:
		return code - 0x61 + 26
	if code >= 0x30 and code <= 0x39:
		return code - 0x30 + 52
	if code == 0x2D:
		return 62
	if code == 0x5F:
		return 63
	return -1


static func _failure(message: String) -> Dictionary:
	return {"ok": false, "value": PackedByteArray(), "error": message}
