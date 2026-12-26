extends RefCounted
## Lossless JSON reader and writer for the Open Play wire.
##
## Godot's built-in `JSON` turns every number into a float, which silently
## corrupts 64-bit integers above 2^53. This reader keeps integer literals as
## `int` and rejects integers outside the signed 64-bit range. Float literals
## are returned as `float`; the wire itself never carries floats.
##
## The writer refuses floats on purpose: every numeric value on the Open Play
## wire is an integer.
##
## Plugin messages carry 64-bit integers as canonical decimal strings
## (`"42"`, never `42`). Use [method i64_text] to write one and
## [method parse_i64_text] or [method normalize_i64_keys] to read one back.
##
## Every parse/encode function returns a `Dictionary` with the keys `ok`
## (bool), `value` (the result) and `error` (a short message, empty when ok).

## Default size limit of a parsed document, in bytes.
const DEFAULT_MAX_BYTES := 2097152
## Deepest nesting a document may have.
const MAX_DEPTH := 96
## Most values a document may contain.
const MAX_NODES := 200000

const _INT64_MAX_DIGITS := "9223372036854775807"
const _INT64_MIN_DIGITS := "9223372036854775808"


## Parses a JSON document from text.
##
## Integers stay `int` (an integer literal outside the 64-bit range is an
## error), objects become `Dictionary` (duplicate keys are an error), arrays
## become `Array`.
## [param text] is the document. [param max_bytes] bounds its UTF-8 size.
## Returns `{ok, value, error}`.
static func parse(text: String, max_bytes: int = DEFAULT_MAX_BYTES) -> Dictionary:
	return parse_bytes(text.to_utf8_buffer(), max_bytes)


## Parses a JSON document from UTF-8 bytes; see [method parse].
static func parse_bytes(bytes: PackedByteArray, max_bytes: int = DEFAULT_MAX_BYTES) -> Dictionary:
	if bytes.size() > max_bytes:
		return _failure("document is larger than the size limit")
	if not is_valid_utf8(bytes):
		return _failure("document is not valid UTF-8")
	var parser := _Parser.new(bytes)
	var value: Variant = parser.parse_document()
	if parser.error != "":
		return _failure(parser.error)
	return {"ok": true, "value": value, "error": ""}


## Writes a value as JSON text.
##
## Supports `null`, `bool`, `int`, `String`, `StringName`, `Array`,
## `PackedStringArray` and `Dictionary` with string keys. A `float` is an
## error. With [param sorted] the object keys are written in sorted order.
## Returns `{ok, value (String), error}`.
static func encode(value: Variant, sorted: bool = false) -> Dictionary:
	var out := PackedStringArray()
	var counter := [0]
	var problem := _emit(value, out, 0, sorted, counter)
	if problem != "":
		return {"ok": false, "value": "", "error": problem}
	return {"ok": true, "value": "".join(out), "error": ""}


## Returns true when [param bytes] hold well-formed UTF-8 (no overlong forms,
## no surrogates, nothing above U+10FFFF).
static func is_valid_utf8(bytes: PackedByteArray) -> bool:
	var n := bytes.size()
	var i := 0
	while i < n:
		var c := bytes[i]
		if c < 0x80:
			i += 1
			continue
		var extra := 0
		var code_point := 0
		var minimum := 0
		if c >= 0xC2 and c <= 0xDF:
			extra = 1
			code_point = c & 0x1F
			minimum = 0x80
		elif c >= 0xE0 and c <= 0xEF:
			extra = 2
			code_point = c & 0x0F
			minimum = 0x800
		elif c >= 0xF0 and c <= 0xF4:
			extra = 3
			code_point = c & 0x07
			minimum = 0x10000
		else:
			return false
		if i + extra >= n:
			return false
		for k in range(1, extra + 1):
			var next := bytes[i + k]
			if (next & 0xC0) != 0x80:
				return false
			code_point = (code_point << 6) | (next & 0x3F)
		if code_point < minimum or code_point > 0x10FFFF:
			return false
		if code_point >= 0xD800 and code_point <= 0xDFFF:
			return false
		i += extra + 1
	return true


## Formats a 64-bit integer as the canonical decimal text used by plugin messages.
static func i64_text(value: int) -> String:
	return str(value)


## Parses canonical decimal text into a signed 64-bit integer.
##
## Accepts only the canonical form: an optional leading minus, no plus sign, no
## leading zeros, no `-0`, no spaces, and a value inside the 64-bit range.
## Returns `{ok, value (int), error}`.
static func parse_i64_text(text: String) -> Dictionary:
	if text.is_empty() or text.length() > 20:
		return {"ok": false, "value": 0, "error": "not canonical decimal text"}
	var negative := text.begins_with("-")
	var digits := text.substr(1) if negative else text
	if digits.is_empty():
		return {"ok": false, "value": 0, "error": "not canonical decimal text"}
	for i in digits.length():
		var c := digits.unicode_at(i)
		if c < 0x30 or c > 0x39:
			return {"ok": false, "value": 0, "error": "not canonical decimal text"}
	if digits.length() > 1 and digits.unicode_at(0) == 0x30:
		return {"ok": false, "value": 0, "error": "leading zero"}
	if negative and digits == "0":
		return {"ok": false, "value": 0, "error": "negative zero"}
	if not _digits_fit_int64(digits, negative):
		return {"ok": false, "value": 0, "error": "outside the 64-bit range"}
	return {"ok": true, "value": text.to_int(), "error": ""}


## Converts the int64 fields of a decoded message into `int`.
##
## [param keys] is a `Dictionary` used as a set: every key of an object that is
## listed there must hold canonical decimal text, an `int`, `null`, or an array
## of those; text becomes `int`. Other values are copied unchanged and nested
## objects and arrays are searched. The input is not modified.
## Returns `{ok, value, error}`.
static func normalize_i64_keys(value: Variant, keys: Dictionary) -> Dictionary:
	return _normalize(value, keys, 0)


static func _normalize(value: Variant, keys: Dictionary, depth: int) -> Dictionary:
	if depth > MAX_DEPTH:
		return _failure("value is nested too deeply")
	if value is Dictionary:
		var copy := {}
		for key in value:
			var item: Variant = value[key]
			if keys.has(key):
				var converted := _to_i64(item)
				if not converted["ok"]:
					return _failure("field '%s' is not an int64" % key)
				copy[key] = converted["value"]
			else:
				var inner := _normalize(item, keys, depth + 1)
				if not inner["ok"]:
					return inner
				copy[key] = inner["value"]
		return {"ok": true, "value": copy, "error": ""}
	if value is Array:
		var items := []
		for item in value:
			var inner := _normalize(item, keys, depth + 1)
			if not inner["ok"]:
				return inner
			items.append(inner["value"])
		return {"ok": true, "value": items, "error": ""}
	return {"ok": true, "value": value, "error": ""}


static func _to_i64(item: Variant) -> Dictionary:
	if item == null or typeof(item) == TYPE_INT:
		return {"ok": true, "value": item, "error": ""}
	if typeof(item) == TYPE_STRING:
		var parsed := parse_i64_text(item)
		return {"ok": parsed["ok"], "value": parsed["value"], "error": parsed["error"]}
	if item is Array:
		var items := []
		for element in item:
			var converted := _to_i64(element)
			if not converted["ok"]:
				return converted
			items.append(converted["value"])
		return {"ok": true, "value": items, "error": ""}
	return {"ok": false, "value": 0, "error": "not an int64"}


static func _digits_fit_int64(digits: String, negative: bool) -> bool:
	if digits.length() < 19:
		return true
	if digits.length() > 19:
		return false
	var limit := _INT64_MIN_DIGITS if negative else _INT64_MAX_DIGITS
	return digits <= limit


static func _failure(message: String) -> Dictionary:
	return {"ok": false, "value": null, "error": message}


static func _emit(value: Variant, out: PackedStringArray, depth: int, sorted: bool, counter: Array) -> String:
	counter[0] += 1
	if depth > MAX_DEPTH:
		return "value is nested too deeply"
	if counter[0] > MAX_NODES:
		return "value has too many nodes"
	match typeof(value):
		TYPE_NIL:
			out.append("null")
		TYPE_BOOL:
			out.append("true" if value else "false")
		TYPE_INT:
			out.append(str(value))
		TYPE_FLOAT:
			return "floating point numbers are not allowed on the wire"
		TYPE_STRING, TYPE_STRING_NAME:
			out.append(_quote(String(value)))
		TYPE_ARRAY, TYPE_PACKED_STRING_ARRAY:
			out.append("[")
			var first := true
			for item in value:
				if not first:
					out.append(",")
				first = false
				var problem := _emit(item, out, depth + 1, sorted, counter)
				if problem != "":
					return problem
			out.append("]")
		TYPE_DICTIONARY:
			var keys: Array = value.keys()
			for key in keys:
				if typeof(key) != TYPE_STRING and typeof(key) != TYPE_STRING_NAME:
					return "object keys must be strings"
			if sorted:
				keys.sort_custom(func(a: Variant, b: Variant) -> bool: return String(a) < String(b))
			out.append("{")
			var first_key := true
			for key in keys:
				if not first_key:
					out.append(",")
				first_key = false
				out.append(_quote(String(key)))
				out.append(":")
				var problem := _emit(value[key], out, depth + 1, sorted, counter)
				if problem != "":
					return problem
			out.append("}")
		_:
			return "unsupported value type"
	return ""


static func _quote(text: String) -> String:
	var out := PackedStringArray()
	out.append("\"")
	for i in text.length():
		var c := text.unicode_at(i)
		match c:
			0x22:
				out.append("\\\"")
			0x5C:
				out.append("\\\\")
			0x08:
				out.append("\\b")
			0x0C:
				out.append("\\f")
			0x0A:
				out.append("\\n")
			0x0D:
				out.append("\\r")
			0x09:
				out.append("\\t")
			_:
				if c < 0x20 or c == 0x7F:
					out.append("\\u%04x" % c)
				else:
					out.append(char(c))
	out.append("\"")
	return "".join(out)


## Recursive-descent parser over UTF-8 bytes. One instance parses one document.
class _Parser:
	var error := ""
	var _b: PackedByteArray
	var _n := 0
	var _i := 0
	var _nodes := 0

	func _init(bytes: PackedByteArray) -> void:
		_b = bytes
		_n = bytes.size()

	func parse_document() -> Variant:
		_skip_ws()
		var value: Variant = _value(0)
		if error != "":
			return null
		_skip_ws()
		if _i != _n:
			_fail("unexpected data after the document")
			return null
		return value

	func _fail(message: String) -> void:
		if error == "":
			error = "%s (byte %d)" % [message, _i]

	func _skip_ws() -> void:
		while _i < _n:
			var c := _b[_i]
			if c == 0x20 or c == 0x0A or c == 0x0D or c == 0x09:
				_i += 1
			else:
				break

	func _value(depth: int) -> Variant:
		_nodes += 1
		if _nodes > MAX_NODES:
			_fail("too many values")
			return null
		if depth > MAX_DEPTH:
			_fail("nested too deeply")
			return null
		if _i >= _n:
			_fail("unexpected end of document")
			return null
		var c := _b[_i]
		if c == 0x7B:
			return _object(depth)
		if c == 0x5B:
			return _array(depth)
		if c == 0x22:
			return _string()
		if c == 0x74:
			return _literal("true", true)
		if c == 0x66:
			return _literal("false", false)
		if c == 0x6E:
			return _literal("null", null)
		if c == 0x2D or (c >= 0x30 and c <= 0x39):
			return _number()
		_fail("unexpected character")
		return null

	func _literal(word: String, result: Variant) -> Variant:
		var length := word.length()
		if _i + length > _n:
			_fail("invalid literal")
			return null
		for k in length:
			if _b[_i + k] != word.unicode_at(k):
				_fail("invalid literal")
				return null
		_i += length
		return result

	func _object(depth: int) -> Variant:
		_i += 1
		var result := {}
		_skip_ws()
		if _i < _n and _b[_i] == 0x7D:
			_i += 1
			return result
		while true:
			_skip_ws()
			if _i >= _n or _b[_i] != 0x22:
				_fail("object key must be a string")
				return null
			var key := _string()
			if error != "":
				return null
			if result.has(key):
				_fail("duplicate object key")
				return null
			_skip_ws()
			if _i >= _n or _b[_i] != 0x3A:
				_fail("expected ':' after object key")
				return null
			_i += 1
			_skip_ws()
			var item: Variant = _value(depth + 1)
			if error != "":
				return null
			result[key] = item
			_skip_ws()
			if _i >= _n:
				_fail("unterminated object")
				return null
			var c := _b[_i]
			if c == 0x7D:
				_i += 1
				return result
			if c != 0x2C:
				_fail("expected ',' or '}'")
				return null
			_i += 1
		return null

	func _array(depth: int) -> Variant:
		_i += 1
		var result := []
		_skip_ws()
		if _i < _n and _b[_i] == 0x5D:
			_i += 1
			return result
		while true:
			var item: Variant = _value(depth + 1)
			if error != "":
				return null
			result.append(item)
			_skip_ws()
			if _i >= _n:
				_fail("unterminated array")
				return null
			var c := _b[_i]
			if c == 0x5D:
				_i += 1
				return result
			if c != 0x2C:
				_fail("expected ',' or ']'")
				return null
			_i += 1
			_skip_ws()
		return null

	func _is_digit(c: int) -> bool:
		return c >= 0x30 and c <= 0x39

	func _number() -> Variant:
		var start := _i
		if _b[_i] == 0x2D:
			_i += 1
		if _i >= _n:
			_fail("invalid number")
			return null
		if _b[_i] == 0x30:
			_i += 1
		elif _b[_i] >= 0x31 and _b[_i] <= 0x39:
			while _i < _n and _is_digit(_b[_i]):
				_i += 1
		else:
			_fail("invalid number")
			return null
		var is_float := false
		if _i < _n and _b[_i] == 0x2E:
			is_float = true
			_i += 1
			var fraction_start := _i
			while _i < _n and _is_digit(_b[_i]):
				_i += 1
			if _i == fraction_start:
				_fail("digits expected after the decimal point")
				return null
		if _i < _n and (_b[_i] == 0x65 or _b[_i] == 0x45):
			is_float = true
			_i += 1
			if _i < _n and (_b[_i] == 0x2B or _b[_i] == 0x2D):
				_i += 1
			var exponent_start := _i
			while _i < _n and _is_digit(_b[_i]):
				_i += 1
			if _i == exponent_start:
				_fail("digits expected in the exponent")
				return null
			# Reject absurd exponents here: the engine converter would only warn and return infinity.
			if _i - exponent_start > 6 or _b.slice(exponent_start, _i).get_string_from_ascii().to_int() > 308:
				_fail("number is out of range")
				return null
		if _i - start > 1024:
			_fail("number is too long")
			return null
		var token := _b.slice(start, _i).get_string_from_ascii()
		if is_float:
			var as_float := token.to_float()
			if is_inf(as_float) or is_nan(as_float):
				_fail("number is out of range")
				return null
			return as_float
		var negative := token.begins_with("-")
		var digits := token.substr(1) if negative else token
		if not _fits_int64(digits, negative):
			_fail("integer is outside the 64-bit range")
			return null
		if negative and digits == "0":
			return 0
		return token.to_int()

	func _fits_int64(digits: String, negative: bool) -> bool:
		if digits.length() < 19:
			return true
		if digits.length() > 19:
			return false
		return digits <= (_INT64_MIN_DIGITS if negative else _INT64_MAX_DIGITS)

	func _hex4() -> int:
		if _i + 4 > _n:
			_fail("invalid unicode escape")
			return -1
		var result := 0
		for k in 4:
			var c := _b[_i + k]
			var digit := -1
			if c >= 0x30 and c <= 0x39:
				digit = c - 0x30
			elif c >= 0x41 and c <= 0x46:
				digit = c - 0x41 + 10
			elif c >= 0x61 and c <= 0x66:
				digit = c - 0x61 + 10
			if digit < 0:
				_fail("invalid unicode escape")
				return -1
			result = (result << 4) | digit
		_i += 4
		return result

	func _append_utf8(out: PackedByteArray, code_point: int) -> void:
		if code_point < 0x80:
			out.append(code_point)
		elif code_point < 0x800:
			out.append(0xC0 | (code_point >> 6))
			out.append(0x80 | (code_point & 0x3F))
		elif code_point < 0x10000:
			out.append(0xE0 | (code_point >> 12))
			out.append(0x80 | ((code_point >> 6) & 0x3F))
			out.append(0x80 | (code_point & 0x3F))
		else:
			out.append(0xF0 | (code_point >> 18))
			out.append(0x80 | ((code_point >> 12) & 0x3F))
			out.append(0x80 | ((code_point >> 6) & 0x3F))
			out.append(0x80 | (code_point & 0x3F))

	func _string() -> String:
		_i += 1
		var out := PackedByteArray()
		var run_start := _i
		while _i < _n:
			var c := _b[_i]
			if c == 0x22:
				out.append_array(_b.slice(run_start, _i))
				_i += 1
				return out.get_string_from_utf8()
			if c < 0x20:
				_fail("control character in string")
				return ""
			if c != 0x5C:
				_i += 1
				continue
			out.append_array(_b.slice(run_start, _i))
			_i += 1
			if _i >= _n:
				_fail("unterminated string")
				return ""
			var escape := _b[_i]
			_i += 1
			if escape == 0x22 or escape == 0x5C or escape == 0x2F:
				out.append(escape)
			elif escape == 0x62:
				out.append(0x08)
			elif escape == 0x66:
				out.append(0x0C)
			elif escape == 0x6E:
				out.append(0x0A)
			elif escape == 0x72:
				out.append(0x0D)
			elif escape == 0x74:
				out.append(0x09)
			elif escape == 0x75:
				var code_point := _hex4()
				if error != "":
					return ""
				if code_point >= 0xD800 and code_point <= 0xDBFF:
					if _i + 6 > _n or _b[_i] != 0x5C or _b[_i + 1] != 0x75:
						_fail("unpaired surrogate in string")
						return ""
					_i += 2
					var low := _hex4()
					if error != "":
						return ""
					if low < 0xDC00 or low > 0xDFFF:
						_fail("unpaired surrogate in string")
						return ""
					code_point = 0x10000 + ((code_point - 0xD800) << 10) + (low - 0xDC00)
				elif code_point >= 0xDC00 and code_point <= 0xDFFF:
					_fail("unpaired surrogate in string")
					return ""
				if code_point == 0:
					_fail("NUL character in string is not supported")
					return ""
				_append_utf8(out, code_point)
			else:
				_fail("invalid escape in string")
				return ""
			run_start = _i
		_fail("unterminated string")
		return ""
