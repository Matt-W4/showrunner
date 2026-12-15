--!strict
--[[
	ShowrunnerClient - single-file Roblox (Luau) client for the Showrunner NPC server.
	Zero dependencies (HttpService only).

	SETUP - READ THIS FIRST
	  1. Roblox Studio and Roblox servers CANNOT reach localhost. Expose your local
	     Showrunner server through a tunnel, for example:
	         cloudflared tunnel --url http://localhost:8000
	     Copy the https://....trycloudflare.com URL it prints and use it as baseUrl.
	  2. Enable HttpService: Game Settings > Security > "Allow HTTP Requests".
	  3. Server only: require and call this from a Script (ServerScriptService),
	     never a LocalScript. HttpService:RequestAsync does not work on the client.
	  4. The tunnel URL is public: anyone with it can call your server. Do not leak it
	     in client-visible code, and tear the tunnel down when done.

	SAFETY
	  Always validate response.action.type against YOUR allowed list game-side before
	  executing it (the LLM is not trusted), and sanity check action.params values.

	USAGE (ServerScriptService/Example.server.lua)
	  local ShowrunnerClient = require(game.ServerScriptService.ShowrunnerClient)
	  local client = ShowrunnerClient.new("https://example.trycloudflare.com")

	  local allowed = { "none", "give_item", "attack" }
	  local resp = client:Interact("blacksmith", "Got any swords?", { time = "night", gold = 12 }, allowed)
	  print(resp.emotion, resp.dialogue, resp.action.type, resp.fallback_used)

	  -- game-side validation:
	  if table.find(allowed, resp.action.type) and resp.action.type == "give_item" then
	      -- use resp.action.params.item ...
	  end

	  client:ClearMemory("blacksmith")
	  print(client:Health())

	On any failure Interact returns a safe fallback Response (dialogue "...", emotion
	"neutral", action.type "none", fallback_used true) so your game never breaks;
	the reason is logged via warn(). Calls yield (they are HTTP requests): use task.spawn
	if you must not block.
]]

local HttpService = game:GetService("HttpService")

export type Emotion = "neutral" | "happy" | "angry" | "reluctant" | "suspicious"

export type Action = {
	type: string,
	params: { [string]: any },
}

export type Request = {
	npc_id: string,
	player_input: string,
	world_state: { [string]: any }?,
	allowed_actions: { string },
	model: string?,
}

export type Response = {
	dialogue: string,
	emotion: Emotion,
	action: Action,
	memory_summary: string,
	fallback_used: boolean,
}

local VALID_EMOTIONS: { [string]: boolean } = {
	neutral = true,
	happy = true,
	angry = true,
	reluctant = true,
	suspicious = true,
}

local ShowrunnerClient = {}
ShowrunnerClient.__index = ShowrunnerClient

export type Client = typeof(setmetatable(
	{} :: { baseUrl: string, timeout: number, model: string? },
	ShowrunnerClient
))

local function fallbackResponse(): Response
	return {
		dialogue = "...",
		emotion = "neutral",
		action = { type = "none", params = {} },
		memory_summary = "",
		fallback_used = true,
	}
end

-- Coerce decoded JSON into a well-formed Response; unknown emotion -> "neutral".
local function normalize(data: any): Response
	local resp = fallbackResponse()
	resp.fallback_used = false
	if type(data) ~= "table" then
		resp.fallback_used = true
		return resp
	end
	if type(data.dialogue) == "string" then
		resp.dialogue = data.dialogue
	end
	if type(data.emotion) == "string" and VALID_EMOTIONS[data.emotion] then
		resp.emotion = data.emotion :: Emotion
	end
	if type(data.action) == "table" then
		if type(data.action.type) == "string" and data.action.type ~= "" then
			resp.action.type = data.action.type
		end
		if type(data.action.params) == "table" then
			resp.action.params = data.action.params
		end
	end
	if type(data.memory_summary) == "string" then
		resp.memory_summary = data.memory_summary
	end
	if type(data.fallback_used) == "boolean" then
		resp.fallback_used = data.fallback_used
	end
	return resp
end

--- Create a client. baseUrl is your tunnel URL, e.g. "https://xyz.trycloudflare.com".
function ShowrunnerClient.new(baseUrl: string?, model: string?): Client
	local url = (baseUrl or "http://localhost:8000"):gsub("/+$", "")
	return setmetatable({ baseUrl = url, timeout = 60, model = model }, ShowrunnerClient)
end

-- Returns ok, decodedBodyOrError.
function ShowrunnerClient._request(self: Client, method: string, path: string, body: any?): (boolean, any)
	local ok, result = pcall(function()
		return HttpService:RequestAsync({
			Url = self.baseUrl .. path,
			Method = method,
			Headers = { ["Content-Type"] = "application/json", ["Accept"] = "application/json" },
			Body = body ~= nil and HttpService:JSONEncode(body) or nil,
		})
	end)
	if not ok then
		return false, "HTTP request failed: " .. tostring(result)
	end
	if not result.Success then
		return false, string.format("HTTP %d %s: %s", result.StatusCode, tostring(result.StatusMessage), tostring(result.Body))
	end
	if result.Body == nil or result.Body == "" then
		return true, {}
	end
	local decodedOk, decoded = pcall(HttpService.JSONDecode, HttpService, result.Body)
	if not decodedOk then
		return false, "Invalid JSON in response: " .. tostring(decoded)
	end
	return true, decoded
end

--- POST /v1/npc/interact. Always returns a Response (fallback on failure). Yields.
function ShowrunnerClient.Interact(
	self: Client,
	npcId: string,
	playerInput: string,
	worldState: { [string]: any }?,
	allowedActions: { string }?,
	model: string?
): Response
	local req: Request = {
		npc_id = npcId,
		player_input = playerInput,
		-- JSONEncode turns an empty table into "[]" (not "{}"), so omit an empty
		-- world_state and let the server default it to {}.
		world_state = if worldState and next(worldState) ~= nil then worldState else nil,
		allowed_actions = allowedActions or { "none" },
		model = model or self.model,
	}
	local ok, data = self:_request("POST", "/v1/npc/interact", req)
	if not ok then
		warn("[Showrunner] " .. tostring(data))
		return fallbackResponse()
	end
	return normalize(data)
end

--- DELETE /v1/npc/{npcId}/memory. Returns true on success. Yields.
function ShowrunnerClient.ClearMemory(self: Client, npcId: string): boolean
	local ok, data = self:_request("DELETE", "/v1/npc/" .. HttpService:UrlEncode(npcId) .. "/memory")
	if not ok then
		warn("[Showrunner] " .. tostring(data))
	end
	return ok
end

--- GET /health. Returns the decoded status table, or nil plus an error string. Yields.
function ShowrunnerClient.Health(self: Client): ({ [string]: any }?, string?)
	local ok, data = self:_request("GET", "/health")
	if not ok then
		return nil, tostring(data)
	end
	return data, nil
end

return ShowrunnerClient
