# Showrunner

**A local-first LLM Game Director.** Showrunner sits between [Ollama](https://ollama.com) and your game engine and turns free-form local-model output into **strict, validated JSON game events**: dialogue, emotion, a typed gameplay action, and rolling NPC memory.

```
Unity / Godot / Roblox  ──HTTP──▶  Showrunner (FastAPI)  ──/api/chat──▶  Ollama (3B–8B model)
                         ◀─JSON──  schema + guardrails + memory  ◀─────
```

- **Schema-enforced output.** Every Ollama call sends the `InteractResponse` JSON schema as `format`, and every reply is re-validated with Pydantic.
- **Action guardrails.** The model may only pick actions you whitelist. An illegal action gets one corrective retry, then is forced to `"none"`.
- **Never hangs your game.** Inference has a hard time budget (default 3.5 s). On a timeout or a dead Ollama, the NPC speaks a canned line from its YAML instead.
- **Rolling memory.** Short one-line summaries go into SQLite, and the last N are injected into the prompt. Token counts stay small enough for 3B–8B models.
- **Zero cloud.** No API keys and no telemetry. Everything runs on your machine.

---

## Quickstart

**1. Pull a model and start Ollama**

```powershell
ollama pull llama3.2:3b
```

**2. Install and run Showrunner**

```powershell
pip install -e ".[dev]"
```

```powershell
uvicorn director.main:app --port 8000
```

Or use Docker. It reaches the host's Ollama through `host.docker.internal`:

```powershell
docker compose up --build
```

**3. Talk to an NPC**

```powershell
curl -X POST http://localhost:8000/v1/npc/interact -H "Content-Type: application/json" -d '{"npc_id":"blacksmith","player_input":"Got any swords?","allowed_actions":["open_shop","give_item"]}'
```

---

## Configuration

Set these as environment variables or in a `.env` file.

| Variable | Default | Purpose |
|---|---|---|
| `OLLAMA_URL` | `http://localhost:11434` | Ollama base URL |
| `DEFAULT_MODEL` | `llama3.2:3b` | Model used when a request omits `model` |
| `TIMEOUT_SECONDS` | `3.5` | Hard budget for one interact call, including the retry |
| `MEMORY_WINDOW` | `5` | Number of recent memory summaries injected per turn |
| `DB_PATH` | `showrunner_memory.db` | SQLite memory file |
| `NPCS_DIR` | `npcs` | Folder of persona YAML files |

---

## API contract

### `POST /v1/npc/interact`

Request:

```json
{
  "npc_id": "guard",
  "player_input": "Let me through, here's 20 gold.",
  "world_state": { "time": "night", "player_reputation": -10, "gate": "north" },
  "allowed_actions": ["open_gate", "call_reinforcements", "accept_bribe"],
  "model": null
}
```

Response (always this shape, even on failure):

```json
{
  "dialogue": "Twenty? At this hour, with your reputation? Make it fifty.",
  "emotion": "suspicious",
  "action": { "type": "none", "params": {} },
  "memory_summary": "The player tried to bribe the guard with 20 gold at night; the guard demanded 50.",
  "fallback_used": false
}
```

| Field | Notes |
|---|---|
| `emotion` | One of `neutral`, `happy`, `angry`, `reluctant`, `suspicious` |
| `action.type` | Always in your `allowed_actions`. `"none"` is always allowed and is added automatically |
| `action.params` | A free-form object, for example `{"item": "iron_sword", "price": 50}` |
| `fallback_used` | `true` means the LLM timed out or failed and the line came from the NPC's YAML `fallback_lines` |

Errors: an unknown `npc_id` returns `404`, and a malformed body returns `422`. LLM failures **never** produce an error status. They produce a fallback response.

### Other endpoints

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/health` | Server status, Ollama connectivity, available models, loaded NPCs |
| `GET` | `/v1/npc/{npc_id}/memory` | Stored memory rows, oldest first (for debugging) |
| `DELETE` | `/v1/npc/{npc_id}/memory` | Wipe an NPC's memory. Returns `{"npc_id": ..., "deleted": n}` |

Interactive docs are served at `http://localhost:8000/docs`.

### How a turn works

1. Load the persona from `npcs/<npc_id>.yaml`. Personas are cached at startup.
2. Fetch the last `MEMORY_WINDOW` memory summaries for that NPC.
3. Build a compact system prompt from the persona, `world_state`, memories, allowed actions and emotions.
4. Call Ollama `/api/chat` with `stream: false` and `format: <InteractResponse schema>`.
5. If `action.type` isn't allowed, send one corrective retry. If it's still illegal, force `{"type": "none", "params": {}}`.
6. Steps 4 and 5 share one `asyncio.wait_for` budget. A timeout, connection error, or unparseable output returns a YAML fallback line.
7. Persist the turn to SQLite. Fallback turns are not persisted, so canned lines don't pollute memory.

---

## Writing NPCs

Drop a YAML file into `npcs/` and restart. The file stem is the `npc_id` unless the file sets `id`.

```yaml
id: blacksmith
name: Brenna Ironhand
role: Village blacksmith
personality: Gruff but fair. Respects hard work, despises haggling.
speaking_style: Short, blunt sentences. Forge metaphors.
knowledge:
  - Iron swords cost 50 gold; steel costs 120.
  - The mine to the north has been quiet for a week.
fallback_lines:
  - "Hmph. Busy. Come back when the forge cools."
  - "Not now. Iron waits for no one."
```

---

## Engine clients

Each client is a single drop-in file with no dependencies, in `clients/`.

| Engine | File | Usage |
|---|---|---|
| **Unity** | `clients/unity/ShowrunnerClient.cs` | Add the component to a GameObject, set `baseUrl`, then call `StartCoroutine(client.Interact(...))`. Ships a built-in mini JSON parser, so no Newtonsoft is needed |
| **Godot 4** | `clients/godot/ShowrunnerClient.gd` | Add it as a Node, then `var r := await $ShowrunnerClient.interact(...)` or connect to `response_received` |
| **Roblox** | `clients/roblox/ShowrunnerClient.luau` | Use it as a ModuleScript in ServerScriptService and call it **from a server Script only** |

> **Roblox needs a tunnel.** Roblox blocks requests to `localhost`, so expose Showrunner publicly:
>
> ```powershell
> cloudflared tunnel --url http://localhost:8000
> ```
>
> Paste the printed `https://*.trycloudflare.com` URL as the client's `baseUrl`, then turn on **Game Settings → Security → Allow HTTP Requests**.

**Live demo scene:** `demo/godot/` is a Godot 4.5+ project built on the Godot client. It has an animated blacksmith whose face follows `emotion`, action banners, the raw JSON event and the rolling memory. Launch it with `.\demo\run_demo.ps1`, then press Space. The script starts the server, warms the model and opens the window.

All clients fall back to a safe `"..."` / `neutral` / `none` response on network failure. Always re-check `action.type` against your own whitelist before executing it in-game.

---

## Benchmarks

The benchmark sends 15 standardized prompts (greetings, trade, hostility, bribery, quest hooks, off-topic, and some that tempt disallowed actions) through a running Showrunner:

```powershell
python scripts/benchmark.py --model llama3.1:8b --clear-memory
```

Benchmarked on: Windows 11, AMD Ryzen 9 8945HS, NVIDIA RTX 4060 Laptop GPU (8 GB VRAM), 16 GB RAM

| Model | Requests | Avg Latency (ms) | P95 Latency (ms) | Schema Pass Rate (%) | Fallback Rate (%) |
|---|---|---|---|---|---|
| llama3.1:8b | 15 | 1727 | 2040 | 100.0 | 0.0 |
| qwen2.5-coder:7b | 15 | 1664 | 2170 | 100.0 | 0.0 |
| deepseek-r1:7b | 15 | 3524 | 3535 | 100.0 | 100.0 |

_Default `TIMEOUT_SECONDS=3.5`, models pre-warmed, Ollama 30-minute `keep_alive`. **Schema pass rate stays at 100% even when the model fails**, because every timeout degrades to a valid fallback response. `deepseek-r1:7b` is a reasoning model: its hidden chain-of-thought blows the real-time budget on every turn. Use non-reasoning instruct models for NPCs, or raise `TIMEOUT_SECONDS` if you can tolerate the latency._

Raise `TIMEOUT_SECONDS` on slower hardware, because a cold model load alone can take tens of seconds.

---

## Development

```powershell
pip install -e ".[dev]"
```

```powershell
pytest -q
```

The tests mock Ollama with `httpx.MockTransport`, so no model is needed. They cover the valid flow, the retry-then-force-`none` guardrail, timeout and connection fallbacks, and memory persistence and deletion.

```
director/    config, schemas, personas, prompt builder, Ollama client, memory, FastAPI app
npcs/        persona YAML files
clients/     Unity / Godot / Roblox drop-in clients
scripts/     benchmark.py
tests/       pytest suite
```

## License

MIT
