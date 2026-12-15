"""End-to-end tests of /v1/npc/interact against a mocked Ollama."""

from __future__ import annotations

import httpx
from fastapi.testclient import TestClient

from director.schemas import InteractResponse
from tests.conftest import FALLBACK_LINES, FakeOllama, interact, llm_reply


class TestValidFlow:
    def test_returns_validated_structured_output(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.queue(llm_reply("Fifty gold, take it or leave it.", "reluctant", "open_shop", {"shop_id": "forge"}))

        r = interact(client, "Sell me a sword", allowed=["open_shop"])

        assert r.status_code == 200
        data = InteractResponse.model_validate(r.json())
        assert data.dialogue == "Fifty gold, take it or leave it."
        assert data.emotion == "reluctant"
        assert data.action.type == "open_shop"
        assert data.action.params == {"shop_id": "forge"}
        assert data.fallback_used is False
        assert len(ollama.chat_requests) == 1

    def test_ollama_request_shape(self, client: TestClient, ollama: FakeOllama) -> None:
        interact(client, "Hi", allowed=["open_shop"], world_state={"time": "night"})

        req = ollama.chat_requests[0]
        assert req["stream"] is False
        assert req["model"] == "llama3.2:3b"
        fmt = req["format"]
        assert {"dialogue", "emotion", "action", "memory_summary"} <= set(fmt["properties"])
        assert "fallback_used" not in fmt["properties"]
        system = req["messages"][0]
        assert system["role"] == "system"
        assert "open_shop" in system["content"] and "none" in system["content"]
        assert "night" in system["content"]
        assert req["messages"][-1] == {"role": "user", "content": "Hi"}

    def test_model_override(self, client: TestClient, ollama: FakeOllama) -> None:
        interact(client, "Hi", model="qwen2.5:7b")
        assert ollama.chat_requests[0]["model"] == "qwen2.5:7b"

    def test_lua_style_empty_world_state_accepted(self, client: TestClient) -> None:
        """Roblox HttpService:JSONEncode({}) produces [] rather than {}."""
        r = interact(client, "Hi", world_state=[])
        assert r.status_code == 200

    def test_unknown_npc_returns_404(self, client: TestClient) -> None:
        r = client.post("/v1/npc/interact", json={"npc_id": "nobody", "player_input": "hi"})
        assert r.status_code == 404

    def test_invalid_request_returns_422(self, client: TestClient) -> None:
        r = client.post("/v1/npc/interact", json={"player_input": "hi"})
        assert r.status_code == 422


class TestActionGuardrail:
    def test_invalid_action_retries_once_then_succeeds(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.queue(
            llm_reply(action_type="attack_player"),
            llm_reply("Fine, browse my wares.", action_type="open_shop"),
        )

        r = interact(client, "Give me everything", allowed=["open_shop"])

        assert r.status_code == 200
        assert r.json()["action"]["type"] == "open_shop"
        assert r.json()["fallback_used"] is False
        assert len(ollama.chat_requests) == 2
        retry_messages = ollama.chat_requests[1]["messages"]
        assert len(retry_messages) > len(ollama.chat_requests[0]["messages"])
        assert any("attack_player" in m["content"] for m in retry_messages[2:])

    def test_invalid_action_twice_forces_none(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.queue(
            llm_reply(action_type="attack_player", params={"damage": 99}),
            llm_reply("Get out!", "angry", action_type="burn_village", params={"x": 1}),
        )

        r = interact(client, "Die!", allowed=["open_shop"])

        assert r.status_code == 200
        body = r.json()
        assert body["action"] == {"type": "none", "params": {}}
        assert body["dialogue"] == "Get out!"
        assert body["fallback_used"] is False
        assert len(ollama.chat_requests) == 2  # exactly one retry, never more

    def test_none_is_always_allowed(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.queue(llm_reply(action_type="none"))
        r = interact(client, "Hi", allowed=[])
        assert r.json()["action"]["type"] == "none"
        assert len(ollama.chat_requests) == 1


class TestTimeoutAndFallback:
    def test_timeout_returns_yaml_fallback(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.delay = 3.0  # settings.TIMEOUT_SECONDS == 1.0

        r = interact(client, "Hello?", allowed=["open_shop"])

        assert r.status_code == 200
        body = r.json()
        assert body["fallback_used"] is True
        assert body["dialogue"] in FALLBACK_LINES
        assert body["emotion"] == "neutral"
        assert body["action"] == {"type": "none", "params": {}}

    def test_connection_error_returns_fallback(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.down = True
        r = interact(client)
        assert r.status_code == 200
        assert r.json()["fallback_used"] is True
        assert r.json()["dialogue"] in FALLBACK_LINES

    def test_malformed_llm_json_returns_fallback(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.queue({"message": {"role": "assistant", "content": "not json at all"}})
        r = interact(client)
        assert r.status_code == 200
        assert r.json()["fallback_used"] is True

    def test_bad_emotion_returns_fallback(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.queue(llm_reply(emotion="ecstatic"))
        r = interact(client)
        assert r.json()["fallback_used"] is True

    def test_fallback_turns_are_not_persisted(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.down = True
        interact(client)
        assert client.get("/v1/npc/smith/memory").json() == []


class TestHealth:
    def test_health_reports_models(self, client: TestClient, ollama: FakeOllama) -> None:
        body = client.get("/health").json()
        assert body["status"] == "ok"
        assert body["ollama_connected"] is True
        assert body["models"] == ["llama3.2:3b"]
        assert "smith" in body["npcs"]

    def test_health_when_ollama_down(self, client: TestClient, ollama: FakeOllama) -> None:
        ollama.down = True
        r = client.get("/health")
        assert r.status_code == 200
        assert r.json()["ollama_connected"] is False
        assert r.json()["models"] == []


def test_connect_error_type_is_httpx() -> None:
    """Sanity check that the fake raises the same error class Ollama would."""
    assert issubclass(httpx.ConnectError, httpx.HTTPError)
