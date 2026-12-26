extends RefCounted
## Outcome of an SDK call: a value or a typed error.
##
## GDScript has no exceptions, so every call that can fail returns one of
## these. Check `ok` first.
##
## [codeblock]
## var result = await OpenPlay.session.sign_in_guest()
## if not result.ok:
##     push_warning(result.error.describe())
##     return
## print(result.value["player_id"])
## [/codeblock]

## True when the call succeeded.
var ok := false
## The result value when `ok` is true; `null` otherwise.
var value: Variant = null
## The typed error (see `op_error.gd`) when `ok` is false; `null` otherwise.
var error: RefCounted = null


## Builds a successful result.
static func success(result_value: Variant = null) -> RefCounted:
	var result := new()
	result.ok = true
	result.value = result_value
	return result


## Builds a failed result from a typed error.
static func failure(result_error: RefCounted) -> RefCounted:
	var result := new()
	result.ok = false
	result.error = result_error
	return result


## Returns the value, or [param fallback] when the call failed.
func value_or(fallback: Variant) -> Variant:
	return value if ok else fallback


func _to_string() -> String:
	if ok:
		return "OpResult(ok)"
	return "OpResult(" + (str(error) if error != null else "failed") + ")"
