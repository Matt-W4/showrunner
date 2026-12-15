"""Builds compact chat prompts for small (3B-8B) local models."""

from __future__ import annotations

import json

from director.personas import Persona
from director.schemas import EMOTIONS, InteractRequest


def _bullets(items: list[str]) -> str:
    """Render items as a compact dash list."""
    return "\n".join(f"- {item}" for item in items)


def build_messages(persona: Persona, request: InteractRequest, memories: list[str]) -> list[dict[str, str]]:
    """Return ``[system, user]`` chat messages for one NPC turn.

    ``memories`` must be ordered oldest -> newest.
    """
    world = json.dumps(request.world_state, separators=(",", ":"), ensure_ascii=False, default=str)
    memory_block = _bullets(memories) if memories else "None yet."
    knowledge_block = _bullets(persona.knowledge) if persona.knowledge else "- (nothing special)"
    actions = ", ".join(request.allowed_actions)
    emotions = ", ".join(EMOTIONS)

    parts = [
        f"You are {persona.name}, {persona.role}. Stay in character; never mention being an AI.",
        f"Personality: {persona.personality}",
    ]
    if persona.speaking_style:
        parts.append(f"Speaking style: {persona.speaking_style}")
    parts += [
        f"You know:\n{knowledge_block}",
        f"World state: {world}",
        f"Memories of this player (oldest first):\n{memory_block}",
        f"Allowed actions: {actions}\n"
        'action.type MUST be exactly one of the allowed actions. If none fit, use "none".',
        f"Allowed emotions: {emotions}",
        "Reply ONLY with a JSON object, no other text:\n"
        '{"dialogue": "<your spoken line, 1-2 short sentences>", '
        '"emotion": "<one allowed emotion>", '
        '"action": {"type": "<one allowed action>", "params": {}}, '
        '"memory_summary": "<one third-person sentence recording names, prices and promises from this exchange>"}',
    ]
    return [
        {"role": "system", "content": "\n\n".join(parts)},
        {"role": "user", "content": request.player_input},
    ]


def build_correction_message(invalid_action: str, allowed_actions: list[str]) -> dict[str, str]:
    """Return a system message asking the model to retry with a legal action type."""
    allowed = ", ".join(allowed_actions)
    return {
        "role": "system",
        "content": (
            f'Invalid action.type "{invalid_action}". It is not allowed. '
            f"Answer again with the same JSON format, using action.type from ONLY this list: {allowed}. "
            'If none fit, use "none".'
        ),
    }
