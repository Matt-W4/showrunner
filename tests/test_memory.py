"""Rolling memory: persistence across turns, windowing, and DELETE."""

from __future__ import annotations

from pathlib import Path

from fastapi.testclient import TestClient

from director.memory import MemoryStore
from tests.conftest import FakeOllama, interact, llm_reply


def test_memory_persists_and_is_injected_next_turn(client: TestClient, ollama: FakeOllama) -> None:
    ollama.queue(
        llm_reply("Welcome, stranger.", summary="Player introduced themselves as Kael."),
        llm_reply("Back again, Kael?", summary="Kael returned to the forge."),
    )

    interact(client, "I'm Kael.")
    interact(client, "Remember me?")

    rows = client.get("/v1/npc/smith/memory").json()
    assert [r["memory_summary"] for r in rows] == [
        "Player introduced themselves as Kael.",
        "Kael returned to the forge.",
    ]
    assert rows[0]["player_input"] == "I'm Kael."
    assert rows[0]["npc_dialogue"] == "Welcome, stranger."
    assert rows[0]["created_at"]

    second_system_prompt = ollama.chat_requests[1]["messages"][0]["content"]
    assert "Player introduced themselves as Kael." in second_system_prompt


def test_blank_summary_is_backfilled(client: TestClient, ollama: FakeOllama) -> None:
    """Regression: llama3.1:8b sometimes returns memory_summary == "" in live runs."""
    ollama.queue(llm_reply("Hundred gold? Done.", summary=""), llm_reply(summary="   "))

    first = interact(client, "I'm Matthew, 100 gold for a sword.").json()
    interact(client, "Again")

    assert "Matthew" in first["memory_summary"] and "Hundred gold" in first["memory_summary"]
    summaries = [r["memory_summary"] for r in client.get("/v1/npc/smith/memory").json()]
    assert all(s.strip() for s in summaries)
    assert "Matthew" in ollama.chat_requests[1]["messages"][0]["content"]


def test_delete_clears_memory(client: TestClient, ollama: FakeOllama) -> None:
    interact(client, "one")
    interact(client, "two")
    assert len(client.get("/v1/npc/smith/memory").json()) == 2

    r = client.delete("/v1/npc/smith/memory")
    assert r.status_code == 200
    assert r.json() == {"npc_id": "smith", "deleted": 2}
    assert client.get("/v1/npc/smith/memory").json() == []

    interact(client, "three")
    third_prompt = ollama.chat_requests[-1]["messages"][0]["content"]
    assert "The player greeted the smith." not in third_prompt


def test_memory_survives_app_restart(settings, ollama: FakeOllama) -> None:  # type: ignore[no-untyped-def]
    from director.main import create_app

    ollama.queue(llm_reply(summary="Player bought a dagger."))
    with TestClient(create_app(settings, transport=ollama.transport)) as c:
        interact(c, "Buy dagger")
    with TestClient(create_app(settings, transport=ollama.transport)) as c:
        assert c.get("/v1/npc/smith/memory").json()[0]["memory_summary"] == "Player bought a dagger."


async def test_store_window_is_chronological_and_scoped(tmp_path: Path) -> None:
    store = MemoryStore(tmp_path / "m.db")
    await store.init_db()
    for i in range(8):
        await store.add_interaction("a", f"in{i}", f"out{i}", f"sum{i}")
    await store.add_interaction("b", "x", "y", "other-npc")

    assert await store.get_recent_memories("a", 5) == ["sum3", "sum4", "sum5", "sum6", "sum7"]
    assert await store.get_recent_memories("a", 0) == []
    assert await store.get_recent_memories("b", 5) == ["other-npc"]

    assert await store.clear_memory("a") == 8
    assert await store.get_recent_memories("a", 5) == []
    assert await store.get_recent_memories("b", 5) == ["other-npc"]
