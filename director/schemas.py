"""Shared, locked API contracts for Showrunner.

These models are the single source of truth for the HTTP API, the Ollama
``format`` JSON schema, and the engine clients. Do not change field names
without updating every client in ``clients/``.
"""

from __future__ import annotations

from typing import Any, Literal

from pydantic import BaseModel, Field, field_validator

Emotion = Literal["neutral", "happy", "angry", "reluctant", "suspicious"]
EMOTIONS: tuple[str, ...] = ("neutral", "happy", "angry", "reluctant", "suspicious")


class InteractRequest(BaseModel):
    """A single player -> NPC interaction sent by a game engine."""

    npc_id: str = Field(..., min_length=1, description="Persona id; matches `npcs/<npc_id>.yaml`.")
    player_input: str = Field(..., description="What the player said or did.")
    world_state: dict[str, Any] = Field(default_factory=dict, description="Arbitrary game context.")
    allowed_actions: list[str] = Field(default_factory=lambda: ["none"], description="Whitelist of action types.")
    model: str | None = Field(default=None, description="Ollama model override.")

    @field_validator("world_state", mode="before")
    @classmethod
    def _empty_list_is_empty_dict(cls, v: Any) -> Any:
        """Accept ``[]`` as ``{}``: Roblox/Lua JSON encoders emit empty tables as arrays."""
        return {} if v == [] or v is None else v

    @field_validator("allowed_actions")
    @classmethod
    def _always_allow_none(cls, v: list[str]) -> list[str]:
        """Guarantee `"none"` is always a legal action, de-duplicated, order preserved."""
        seen: dict[str, None] = dict.fromkeys(a.strip() for a in v if a and a.strip())
        seen.setdefault("none", None)
        return list(seen)


class NPCAction(BaseModel):
    """A typed gameplay action the engine should execute."""

    type: str = Field(..., description="Action type; must be one of the request's allowed_actions.")
    params: dict[str, Any] = Field(default_factory=dict, description="Action-specific parameters.")


class InteractResponse(BaseModel):
    """Validated NPC turn returned to the game engine."""

    dialogue: str = Field(..., description="Line the NPC speaks.")
    emotion: Emotion = Field(..., description="NPC emotional state for animation/VO selection.")
    action: NPCAction
    memory_summary: str = Field(..., description="One-sentence summary of this exchange for rolling memory.")
    fallback_used: bool = Field(default=False, description="True if the LLM failed and a YAML fallback line was used.")


class MemoryRow(BaseModel):
    """A stored interaction row (debug endpoint)."""

    id: int
    npc_id: str
    player_input: str
    npc_dialogue: str
    memory_summary: str
    created_at: str


def llm_output_schema() -> dict[str, Any]:
    """JSON schema passed to Ollama's ``format`` field.

    Excludes ``fallback_used`` since that is set by the server, never the model.
    """
    schema = InteractResponse.model_json_schema()
    schema.get("properties", {}).pop("fallback_used", None)
    if "required" in schema:
        schema["required"] = [r for r in schema["required"] if r != "fallback_used"]
    return schema
