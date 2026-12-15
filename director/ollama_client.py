"""Async Ollama client that turns a player interaction into a validated NPC turn."""

from __future__ import annotations

import asyncio
import json
import logging
import random
from typing import Any

import httpx
from pydantic import ValidationError

from director.personas import Persona
from director.prompt_builder import build_correction_message, build_messages
from director.schemas import InteractRequest, InteractResponse, NPCAction, llm_output_schema

logger = logging.getLogger(__name__)

_LLM_ERRORS: tuple[type[BaseException], ...] = (
    asyncio.TimeoutError,
    httpx.HTTPError,
    json.JSONDecodeError,
    KeyError,
    TypeError,
    ValidationError,
)


def make_fallback(persona: Persona) -> InteractResponse:
    """Return a safe, in-character canned response used when the LLM fails."""
    return InteractResponse(
        dialogue=random.choice(persona.fallback_lines),
        emotion="neutral",
        action=NPCAction(type="none", params={}),
        memory_summary=f"{persona.name} gave a brief, distracted reply.",
        fallback_used=True,
    )


def _force_none(response: InteractResponse) -> InteractResponse:
    """Return a copy of ``response`` with its action replaced by ``none``."""
    return response.model_copy(update={"action": NPCAction(type="none", params={})})


class OllamaClient:
    """Thin wrapper over Ollama's HTTP API using a caller-owned ``httpx.AsyncClient``."""

    def __init__(self, http: httpx.AsyncClient, base_url: str, timeout_seconds: float) -> None:
        """Store the shared HTTP client, Ollama base URL and per-turn time budget."""
        self._http = http
        self._base_url = base_url.rstrip("/")
        self.timeout_seconds = timeout_seconds

    def _url(self, path: str) -> str:
        """Build an absolute Ollama URL for ``path``."""
        return f"{self._base_url}{path}"

    async def list_models(self) -> list[str]:
        """Return the names of locally available models. httpx errors propagate."""
        resp = await self._http.get(self._url("/api/tags"))
        resp.raise_for_status()
        return [m["name"] for m in resp.json().get("models", []) if "name" in m]

    async def _chat(self, model: str, messages: list[dict[str, str]]) -> tuple[str, InteractResponse]:
        """POST one non-streaming chat call; return raw content and the validated response."""
        payload: dict[str, Any] = {
            "model": model,
            "messages": messages,
            "stream": False,
            "format": llm_output_schema(),
            # num_predict caps runaway generations; keep_alive keeps the model
            # resident between turns so players never pay a cold-load penalty.
            "options": {"temperature": 0.7, "num_predict": 160},
            "keep_alive": "30m",
        }
        resp = await self._http.post(self._url("/api/chat"), json=payload)
        resp.raise_for_status()
        content: str = resp.json()["message"]["content"]
        data = json.loads(content)
        if not isinstance(data, dict):
            raise TypeError("LLM output is not a JSON object")
        data["fallback_used"] = False
        return content, InteractResponse.model_validate(data)

    async def _run(
        self, persona: Persona, request: InteractRequest, memories: list[str], model: str
    ) -> InteractResponse:
        """First call plus at most one corrective retry for a disallowed action."""
        messages = build_messages(persona, request, memories)
        raw, first = await self._chat(model, messages)
        allowed = request.allowed_actions
        if first.action.type in allowed:
            return first

        logger.info("NPC %s chose disallowed action %r; retrying once", persona.id, first.action.type)
        retry_messages = [
            *messages,
            {"role": "assistant", "content": raw},
            build_correction_message(first.action.type, allowed),
        ]
        try:
            _, second = await self._chat(model, retry_messages)
        except (httpx.HTTPError, json.JSONDecodeError, KeyError, TypeError, ValidationError) as exc:
            logger.warning("Retry for NPC %s failed (%s); forcing action to none", persona.id, exc)
            return _force_none(first)
        if second.action.type in allowed:
            return second
        logger.warning("NPC %s chose disallowed action %r again; forcing none", persona.id, second.action.type)
        return _force_none(second)

    async def generate(
        self, persona: Persona, request: InteractRequest, memories: list[str], model: str
    ) -> InteractResponse:
        """Produce a validated NPC turn. Never raises for LLM/network problems.

        The whole flow (first call and optional retry) shares one timeout budget;
        any failure yields :func:`make_fallback`.
        """
        try:
            result = await asyncio.wait_for(
                self._run(persona, request, memories, model), timeout=self.timeout_seconds
            )
        except _LLM_ERRORS as exc:
            logger.warning(
                "LLM failure for NPC %s (model %s): %s: %s; using fallback",
                persona.id, model, type(exc).__name__, exc,
            )
            return make_fallback(persona)
        return _ensure_summary(result, persona, request)


def _clip(text: str, limit: int = 100) -> str:
    """Collapse whitespace and truncate ``text`` to ``limit`` characters."""
    text = " ".join(text.split())
    return text if len(text) <= limit else text[: limit - 1].rstrip() + "…"


def _ensure_summary(response: InteractResponse, persona: Persona, request: InteractRequest) -> InteractResponse:
    """Backfill a blank ``memory_summary`` so rolling memory never stores an empty row.

    Small models sometimes return ``""`` for this field; a verbatim recap of the
    exchange still lets the NPC recall names and deals on later turns.
    """
    if response.memory_summary.strip():
        return response
    summary = f'Player said: "{_clip(request.player_input)}" {persona.name} replied: "{_clip(response.dialogue)}"'
    return response.model_copy(update={"memory_summary": summary})
