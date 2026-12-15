"""NPC persona models and a YAML-backed registry.

Each ``npcs/*.yaml`` file describes one NPC. The registry loads them once at
startup and serves them by id.
"""

from __future__ import annotations

import logging
from pathlib import Path

import yaml
from pydantic import BaseModel, Field, ValidationError, field_validator

logger = logging.getLogger(__name__)


class Persona(BaseModel):
    """A single NPC's identity, voice and fallback lines."""

    id: str
    name: str
    role: str
    personality: str
    speaking_style: str = ""
    knowledge: list[str] = Field(default_factory=list)
    fallback_lines: list[str]

    @field_validator("fallback_lines")
    @classmethod
    def _require_fallback(cls, v: list[str]) -> list[str]:
        """Strip blanks and require at least one non-empty fallback line."""
        lines = [line.strip() for line in v if isinstance(line, str) and line.strip()]
        if not lines:
            raise ValueError("fallback_lines must contain at least one non-empty line")
        return lines


class PersonaNotFoundError(KeyError):
    """Raised when a persona id is not present in the registry."""


class PersonaRegistry:
    """Loads and caches personas from a directory of YAML files."""

    def __init__(self, npcs_dir: Path) -> None:
        """Create a registry for ``npcs_dir``; call :meth:`load_all` to populate it."""
        self._dir = Path(npcs_dir)
        self._personas: dict[str, Persona] = {}

    def load_all(self) -> None:
        """Read every ``*.yaml`` / ``*.yml`` file in the directory into the cache.

        The persona id is the YAML ``id`` field, or the file stem if absent.
        Invalid or unreadable files are logged and skipped.
        """
        personas: dict[str, Persona] = {}
        if not self._dir.is_dir():
            logger.warning("NPC directory %s does not exist; no personas loaded", self._dir)
            self._personas = personas
            return
        files = sorted([*self._dir.glob("*.yaml"), *self._dir.glob("*.yml")])
        for path in files:
            try:
                raw = yaml.safe_load(path.read_text(encoding="utf-8"))
                if not isinstance(raw, dict):
                    raise ValueError("top-level YAML must be a mapping")
                raw.setdefault("id", path.stem)
                raw["id"] = str(raw["id"]) or path.stem
                persona = Persona.model_validate(raw)
            except (OSError, yaml.YAMLError, ValueError, ValidationError) as exc:
                logger.warning("Skipping invalid persona file %s: %s", path, exc)
                continue
            if persona.id in personas:
                logger.warning("Duplicate persona id %r in %s; overriding earlier file", persona.id, path)
            personas[persona.id] = persona
        self._personas = personas
        logger.info("Loaded %d persona(s): %s", len(personas), ", ".join(personas) or "-")

    def get(self, npc_id: str) -> Persona:
        """Return the persona for ``npc_id`` or raise :class:`PersonaNotFoundError`."""
        try:
            return self._personas[npc_id]
        except KeyError:
            raise PersonaNotFoundError(npc_id) from None

    def ids(self) -> list[str]:
        """Return all loaded persona ids, sorted."""
        return sorted(self._personas)

    def __contains__(self, npc_id: object) -> bool:
        """Return True if ``npc_id`` is a loaded persona id."""
        return npc_id in self._personas
