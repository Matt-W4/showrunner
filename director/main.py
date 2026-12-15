"""FastAPI entrypoint for Showrunner.

Run with ``uvicorn director.main:app`` or the ``showrunner`` console script.
"""

from __future__ import annotations

import asyncio
import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from typing import Any

import httpx
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse

from director import __version__
from director.config import Settings, get_settings
from director.memory import MemoryStore
from director.ollama_client import OllamaClient
from director.personas import PersonaNotFoundError, PersonaRegistry
from director.schemas import InteractRequest, InteractResponse, MemoryRow

logger = logging.getLogger("showrunner")

HEALTH_PING_TIMEOUT = 2.0


def create_app(
    settings: Settings | None = None,
    transport: httpx.AsyncBaseTransport | None = None,
) -> FastAPI:
    """Build the Showrunner app.

    Args:
        settings: Override settings (defaults to environment-driven settings).
        transport: Optional httpx transport for the Ollama client (used by tests
            to inject ``httpx.MockTransport``).
    """
    cfg = settings or get_settings()

    @asynccontextmanager
    async def lifespan(app: FastAPI) -> AsyncIterator[None]:
        memory = MemoryStore(cfg.DB_PATH)
        await memory.init_db()

        personas = PersonaRegistry(cfg.NPCS_DIR)
        personas.load_all()
        logger.info("Loaded %d persona(s): %s", len(personas.ids()), ", ".join(personas.ids()))

        # Generous transport timeout; the real per-request budget is enforced by
        # asyncio.wait_for inside OllamaClient.generate.
        async with httpx.AsyncClient(transport=transport, timeout=httpx.Timeout(60.0)) as http:
            app.state.settings = cfg
            app.state.memory = memory
            app.state.personas = personas
            app.state.ollama = OllamaClient(http, cfg.OLLAMA_URL, cfg.TIMEOUT_SECONDS)
            yield

    app = FastAPI(
        title="Showrunner",
        version=__version__,
        description="Local-first LLM Game Director: Ollama in, validated JSON game events out.",
        lifespan=lifespan,
    )

    @app.exception_handler(Exception)
    async def _unhandled(_: Request, exc: Exception) -> JSONResponse:
        logger.exception("Unhandled error: %s", exc)
        return JSONResponse(status_code=500, content={"detail": "Internal server error"})

    @app.get("/health")
    async def health(request: Request) -> dict[str, Any]:
        """Report server status and Ollama connectivity."""
        state = request.app.state
        try:
            models = await _with_timeout(state.ollama.list_models(), HEALTH_PING_TIMEOUT)
            connected, error = True, None
        except Exception as exc:  # noqa: BLE001 - health must never fail
            detail = str(exc) or "no response within %.1fs" % HEALTH_PING_TIMEOUT
            models, connected, error = [], False, f"{type(exc).__name__}: {detail}"
        return {
            "status": "ok",
            "version": __version__,
            "ollama_url": state.settings.OLLAMA_URL,
            "ollama_connected": connected,
            "ollama_error": error,
            "default_model": state.settings.DEFAULT_MODEL,
            "models": models,
            "npcs": state.personas.ids(),
        }

    @app.post("/v1/npc/interact", response_model=InteractResponse)
    async def interact(body: InteractRequest, request: Request) -> InteractResponse:
        """Main gameplay loop: one player line in, one validated NPC event out."""
        state = request.app.state
        try:
            persona = state.personas.get(body.npc_id)
        except PersonaNotFoundError:
            raise HTTPException(status_code=404, detail=f"Unknown npc_id '{body.npc_id}'") from None

        try:
            memories = await state.memory.get_recent_memories(body.npc_id, state.settings.MEMORY_WINDOW)
        except Exception:  # noqa: BLE001 - memory is best-effort; never block gameplay
            logger.exception("Failed to read memory for %s", body.npc_id)
            memories = []

        model = body.model or state.settings.DEFAULT_MODEL
        result: InteractResponse = await state.ollama.generate(persona, body, memories, model)

        # Fallback turns are not persisted: their canned summary would pollute memory.
        if not result.fallback_used:
            try:
                await state.memory.add_interaction(
                    body.npc_id, body.player_input, result.dialogue, result.memory_summary
                )
            except Exception:  # noqa: BLE001
                logger.exception("Failed to persist memory for %s", body.npc_id)
        return result

    @app.get("/v1/npc/{npc_id}/memory", response_model=list[MemoryRow])
    async def get_memory(npc_id: str, request: Request) -> list[MemoryRow]:
        """Return every stored interaction for an NPC, oldest first."""
        return await request.app.state.memory.get_all(npc_id)

    @app.delete("/v1/npc/{npc_id}/memory")
    async def delete_memory(npc_id: str, request: Request) -> dict[str, Any]:
        """Erase an NPC's memory."""
        deleted = await request.app.state.memory.clear_memory(npc_id)
        return {"npc_id": npc_id, "deleted": deleted}

    return app


async def _with_timeout(coro: Any, seconds: float) -> Any:
    """Await ``coro`` with a hard timeout."""
    return await asyncio.wait_for(coro, timeout=seconds)


app = create_app()


def run() -> None:
    """Console-script entrypoint: ``showrunner``."""
    import uvicorn

    logging.basicConfig(level=logging.INFO)
    uvicorn.run("director.main:app", host="0.0.0.0", port=8000)
