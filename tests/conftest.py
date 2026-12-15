"""Shared fixtures: a fake Ollama server and a fully wired Showrunner app."""

from __future__ import annotations

import asyncio
import json
from collections.abc import Callable, Iterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient

from director.config import Settings
from director.main import create_app

FALLBACK_LINES = ["Hmph. Not now.", "Come back later.", "I'm busy."]

PERSONA_YAML = """\
id: smith
name: Test Smith
role: Village blacksmith
personality: Gruff but fair.
speaking_style: Short sentences.
knowledge:
  - Sells swords for 50 gold.
fallback_lines:
""" + "".join(f'  - "{line}"\n' for line in FALLBACK_LINES)


def llm_reply(
    dialogue: str = "Aye, what do you need?",
    emotion: str = "neutral",
    action_type: str = "none",
    params: dict[str, Any] | None = None,
    summary: str = "The player greeted the smith.",
) -> dict[str, Any]:
    """Build an Ollama /api/chat response body whose content is an InteractResponse."""
    content = {
        "dialogue": dialogue,
        "emotion": emotion,
        "action": {"type": action_type, "params": params or {}},
        "memory_summary": summary,
    }
    return {"model": "test", "message": {"role": "assistant", "content": json.dumps(content)}, "done": True}


Responder = Callable[[httpx.Request], Any]


@dataclass
class FakeOllama:
    """Scriptable stand-in for Ollama. Queue chat replies; inspect captured requests."""

    chat_replies: list[Any] = field(default_factory=list)
    chat_requests: list[dict[str, Any]] = field(default_factory=list)
    delay: float = 0.0
    down: bool = False
    models: list[str] = field(default_factory=lambda: ["llama3.2:3b"])

    def queue(self, *replies: Any) -> None:
        """Queue chat replies (dicts become JSON bodies; exceptions are raised)."""
        self.chat_replies.extend(replies)

    async def handler(self, request: httpx.Request) -> httpx.Response:
        if self.down:
            raise httpx.ConnectError("connection refused", request=request)
        if request.url.path == "/api/tags":
            return httpx.Response(200, json={"models": [{"name": m} for m in self.models]})
        if request.url.path == "/api/chat":
            self.chat_requests.append(json.loads(request.content))
            if self.delay:
                await asyncio.sleep(self.delay)
            reply = self.chat_replies.pop(0) if self.chat_replies else llm_reply()
            if isinstance(reply, Exception):
                raise reply
            return httpx.Response(200, json=reply)
        return httpx.Response(404)

    @property
    def transport(self) -> httpx.MockTransport:
        return httpx.MockTransport(self.handler)


@pytest.fixture
def npcs_dir(tmp_path: Path) -> Path:
    d = tmp_path / "npcs"
    d.mkdir()
    (d / "smith.yaml").write_text(PERSONA_YAML, encoding="utf-8")
    return d


@pytest.fixture
def settings(tmp_path: Path, npcs_dir: Path) -> Settings:
    return Settings(
        OLLAMA_URL="http://ollama.test:11434",
        DEFAULT_MODEL="llama3.2:3b",
        TIMEOUT_SECONDS=1.0,
        MEMORY_WINDOW=5,
        DB_PATH=tmp_path / "mem.db",
        NPCS_DIR=npcs_dir,
    )


@pytest.fixture
def ollama() -> FakeOllama:
    return FakeOllama()


@pytest.fixture
def client(settings: Settings, ollama: FakeOllama) -> Iterator[TestClient]:
    app = create_app(settings, transport=ollama.transport)
    with TestClient(app) as c:
        yield c


def interact(client: TestClient, text: str = "Hello", allowed: list[str] | None = None, **extra: Any) -> httpx.Response:
    """POST /v1/npc/interact for the test smith."""
    body: dict[str, Any] = {"npc_id": "smith", "player_input": text, **extra}
    if allowed is not None:
        body["allowed_actions"] = allowed
    return client.post("/v1/npc/interact", json=body)
