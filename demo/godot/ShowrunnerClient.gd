## ShowrunnerClient.gd - single-file Godot 4 client for the Showrunner NPC server.
## Zero dependencies (HTTPRequest + JSON).
##
## USAGE
##   1. Save as res://ShowrunnerClient.gd and add a Node with this script to your scene
##      (or: var client := ShowrunnerClient.new(); add_child(client)).
##   2. Set base_url / timeout_seconds in the inspector or in code.
##   3. Either await the call:
##
##      var resp: Dictionary = await $ShowrunnerClient.interact(
##          "blacksmith", "Got any swords?",
##          {"time": "night", "player_gold": 12},
##          ["none", "give_item", "attack"])
##      print(resp.emotion, ": ", resp.dialogue)
##      # Validate resp.action.type against YOUR allowed list before acting on it.
##
##   or use signals:
##
##      $ShowrunnerClient.response_received.connect(func(r): print(r.dialogue))
##      $ShowrunnerClient.request_failed.connect(func(e): push_warning(e))
##      $ShowrunnerClient.interact("blacksmith", "Hello")
##
##   Also: await clear_memory(npc_id) -> bool, await health() -> Dictionary.
##   On failure a safe fallback response is returned (dialogue "...", emotion "neutral",
##   action "none", fallback_used true) and request_failed is emitted. Never crashes.
class_name ShowrunnerClient
extends Node

## Emitted with a validated response Dictionary:
## {dialogue, emotion, action: {type, params}, memory_summary, fallback_used}
signal response_received(response: Dictionary)
## Emitted with a human-readable error on network/HTTP/parse failure.
signal request_failed(error: String)

const VALID_EMOTIONS: Array[String] = ["neutral", "happy", "angry", "reluctant", "suspicious"]

@export var base_url: String = "http://localhost:8000"
@export var timeout_seconds: float = 60.0
## Optional Ollama model override sent with each interact call.
@export var model: String = ""


## POST /v1/npc/interact. Awaitable; always returns a response Dictionary.
func interact(npc_id: String, player_input: String, world_state: Dictionary = {},
		allowed_actions: Array = ["none"]) -> Dictionary:
	var body: Dictionary = {
		"npc_id": npc_id,
		"player_input": player_input,
		"world_state": world_state,
		"allowed_actions": allowed_actions,
	}
	if model != "":
		body["model"] = model
	var result: Dictionary = await _request("/v1/npc/interact", HTTPClient.METHOD_POST, body)
	if not result.ok:
		request_failed.emit(result.error)
		return _fallback()
	var resp: Dictionary = _normalize(result.data)
	response_received.emit(resp)
	return resp


## DELETE /v1/npc/{npc_id}/memory. Returns true on success.
func clear_memory(npc_id: String) -> bool:
	var result: Dictionary = await _request("/v1/npc/%s/memory" % npc_id.uri_encode(), HTTPClient.METHOD_DELETE)
	if not result.ok:
		request_failed.emit(result.error)
	return result.ok


## GET /health. Returns the parsed status Dictionary, or {} on failure.
func health() -> Dictionary:
	var result: Dictionary = await _request("/health", HTTPClient.METHOD_GET)
	if not result.ok:
		request_failed.emit(result.error)
		return {}
	return result.data if result.data is Dictionary else {}


## Returns {ok: bool, data: Variant, error: String}.
func _request(path: String, method: HTTPClient.Method, body: Variant = null) -> Dictionary:
	var http := HTTPRequest.new()
	http.timeout = timeout_seconds
	add_child(http)
	var headers := PackedStringArray(["Content-Type: application/json", "Accept: application/json"])
	var payload: String = JSON.stringify(body) if body != null else ""
	var err: int = http.request(base_url.rstrip("/") + path, headers, method, payload)
	if err != OK:
		http.queue_free()
		return {"ok": false, "data": null, "error": "HTTPRequest failed to start (error %d)" % err}
	var out: Array = await http.request_completed  # [result, code, headers, body]
	http.queue_free()
	var net_result: int = out[0]
	var code: int = out[1]
	var text: String = (out[3] as PackedByteArray).get_string_from_utf8()
	if net_result != HTTPRequest.RESULT_SUCCESS:
		return {"ok": false, "data": null, "error": "Network error (result %d)" % net_result}
	if code < 200 or code >= 300:
		return {"ok": false, "data": null, "error": "HTTP %d: %s" % [code, text]}
	if text.strip_edges() == "":
		return {"ok": true, "data": {}, "error": ""}
	var parsed: Variant = JSON.parse_string(text)
	if parsed == null:
		return {"ok": false, "data": null, "error": "Invalid JSON in response"}
	return {"ok": true, "data": parsed, "error": ""}


## Coerce server data into a well-formed response; unknown emotion -> "neutral".
func _normalize(data: Variant) -> Dictionary:
	var resp: Dictionary = _fallback()
	resp["fallback_used"] = false
	if not (data is Dictionary):
		resp["fallback_used"] = true
		return resp
	var d: Dictionary = data
	if d.get("dialogue") is String:
		resp["dialogue"] = d["dialogue"]
	var emo: Variant = d.get("emotion")
	resp["emotion"] = emo if (emo is String and VALID_EMOTIONS.has(emo)) else "neutral"
	var act: Variant = d.get("action")
	if act is Dictionary:
		var a: Dictionary = act
		var t: Variant = a.get("type")
		var p: Variant = a.get("params")
		resp["action"] = {
			"type": t if (t is String and t != "") else "none",
			"params": p if p is Dictionary else {},
		}
	if d.get("memory_summary") is String:
		resp["memory_summary"] = d["memory_summary"]
	if d.get("fallback_used") is bool:
		resp["fallback_used"] = d["fallback_used"]
	return resp


func _fallback() -> Dictionary:
	return {
		"dialogue": "...",
		"emotion": "neutral",
		"action": {"type": "none", "params": {}},
		"memory_summary": "",
		"fallback_used": true,
	}
