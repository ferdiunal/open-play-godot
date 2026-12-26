extends "op_transport.gd"
## The default transport: Godot's `HTTPRequest` behind the `op_transport.gd` seam.
##
## One short-lived `HTTPRequest` node is added to [member host] per request and
## freed when the answer arrives. Redirects are never followed (a redirected
## answer is a contract error upstream), the answer size is capped, and cookies
## are not kept: Godot's `HTTPRequest` has no cookie jar, which is why the SDK
## authenticates with a Bearer token and needs no CSRF token.

## The node the request nodes are added to. It must be inside the scene tree.
var host: Node = null


func _init(host_node: Node = null) -> void:
	host = host_node


func send(request: Request) -> Response:
	var response := Response.new()
	if host == null or not is_instance_valid(host) or not host.is_inside_tree():
		response.failure = Failure.NETWORK
		return response
	var node := HTTPRequest.new()
	node.timeout = maxf(0.05, request.timeout_ms / 1000.0)
	node.max_redirects = 0
	node.body_size_limit = request.max_response_bytes
	node.use_threads = false
	host.add_child(node)
	var headers := PackedStringArray()
	for header_name in request.headers:
		headers.append("%s: %s" % [header_name, request.headers[header_name]])
	var started := node.request(request.url, headers, _method(request.method), request.body)
	if started != OK:
		node.queue_free()
		response.failure = Failure.NETWORK
		return response
	var arguments: Array = await node.request_completed
	node.queue_free()
	var result_code: int = arguments[0]
	# With redirects disabled the engine reports the redirect itself as a "limit reached" result;
	# surface it as the 3xx answer it is, so the caller can refuse it as a contract error.
	if result_code == HTTPRequest.RESULT_REDIRECT_LIMIT_REACHED:
		response.status = arguments[1] if arguments[1] >= 300 and arguments[1] < 400 else 302
		response.headers = _read_headers(arguments[2])
		return response
	if result_code != HTTPRequest.RESULT_SUCCESS:
		response.failure = _failure_for(result_code)
		return response
	response.status = arguments[1]
	response.headers = _read_headers(arguments[2])
	response.body = arguments[3]
	return response


static func _method(name: String) -> int:
	match name:
		"GET":
			return HTTPClient.METHOD_GET
		"POST":
			return HTTPClient.METHOD_POST
		"PUT":
			return HTTPClient.METHOD_PUT
		"PATCH":
			return HTTPClient.METHOD_PATCH
		"DELETE":
			return HTTPClient.METHOD_DELETE
		"HEAD":
			return HTTPClient.METHOD_HEAD
	return HTTPClient.METHOD_GET


static func _failure_for(result_code: int) -> int:
	match result_code:
		HTTPRequest.RESULT_TIMEOUT:
			return Failure.TIMEOUT
		HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED:
			return Failure.TOO_LARGE
	return Failure.NETWORK


static func _read_headers(lines: PackedStringArray) -> Dictionary:
	var headers := {}
	for line in lines:
		var colon := line.find(":")
		if colon > 0:
			headers[line.substr(0, colon).strip_edges().to_lower()] = line.substr(colon + 1).strip_edges()
	return headers
