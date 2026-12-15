"""Environment-driven configuration for Showrunner.

Every value can be overridden via an environment variable of the same name
(e.g. ``OLLAMA_URL=http://host.docker.internal:11434``) or a local ``.env`` file.
"""

from __future__ import annotations

from functools import lru_cache
from pathlib import Path

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """Runtime settings. No cloud endpoints or API keys: everything is local."""

    model_config = SettingsConfigDict(env_file=".env", env_file_encoding="utf-8", extra="ignore")

    OLLAMA_URL: str = Field(default="http://localhost:11434", description="Base URL of the Ollama server.")
    DEFAULT_MODEL: str = Field(default="llama3.2:3b", description="Model used when a request omits `model`.")
    TIMEOUT_SECONDS: float = Field(default=3.5, gt=0, description="Hard cap on a single interact call's LLM time.")
    MEMORY_WINDOW: int = Field(default=5, ge=0, description="How many recent memory summaries to inject.")
    DB_PATH: Path = Field(default=Path("showrunner_memory.db"), description="SQLite memory database path.")
    NPCS_DIR: Path = Field(default=Path("npcs"), description="Directory of NPC persona YAML files.")


@lru_cache
def get_settings() -> Settings:
    """Return the process-wide cached settings instance."""
    return Settings()
