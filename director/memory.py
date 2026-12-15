"""Async SQLite-backed rolling NPC memory store for Showrunner."""

from __future__ import annotations

from datetime import datetime, timezone
from pathlib import Path

import aiosqlite

from director.schemas import MemoryRow

_SCHEMA = """
CREATE TABLE IF NOT EXISTS interactions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    npc_id TEXT NOT NULL,
    player_input TEXT NOT NULL,
    npc_dialogue TEXT NOT NULL,
    memory_summary TEXT NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_interactions_npc_id ON interactions (npc_id, id);
"""


class MemoryStore:
    """Persistent per-NPC interaction memory.

    A fresh ``aiosqlite`` connection is opened per operation, so the store is
    safe to use across event loops.
    """

    def __init__(self, db_path: str | Path) -> None:
        """Remember the database location (parent directory is created lazily)."""
        self.db_path: str | Path = db_path

    def _ensure_parent(self) -> None:
        if str(self.db_path) != ":memory:":
            Path(self.db_path).parent.mkdir(parents=True, exist_ok=True)

    async def init_db(self) -> None:
        """Create the schema (idempotent) and enable WAL journaling."""
        self._ensure_parent()
        async with aiosqlite.connect(self.db_path) as db:
            await db.execute("PRAGMA journal_mode=WAL")
            await db.executescript(_SCHEMA)
            await db.commit()

    async def add_interaction(
        self, npc_id: str, player_input: str, npc_dialogue: str, memory_summary: str
    ) -> int:
        """Insert an interaction and return its new row id."""
        created_at = datetime.now(timezone.utc).isoformat()
        async with aiosqlite.connect(self.db_path) as db:
            cur = await db.execute(
                "INSERT INTO interactions (npc_id, player_input, npc_dialogue, memory_summary, created_at) "
                "VALUES (?, ?, ?, ?, ?)",
                (npc_id, player_input, npc_dialogue, memory_summary, created_at),
            )
            await db.commit()
            return int(cur.lastrowid)

    async def get_recent_memories(self, npc_id: str, limit: int) -> list[str]:
        """Return the last ``limit`` memory summaries for an NPC, oldest to newest."""
        if limit <= 0:
            return []
        async with aiosqlite.connect(self.db_path) as db:
            async with db.execute(
                "SELECT memory_summary FROM interactions WHERE npc_id = ? ORDER BY id DESC LIMIT ?",
                (npc_id, limit),
            ) as cur:
                rows = await cur.fetchall()
        return [r[0] for r in reversed(rows)]

    async def get_all(self, npc_id: str) -> list[MemoryRow]:
        """Return all stored rows for an NPC, oldest first."""
        async with aiosqlite.connect(self.db_path) as db:
            async with db.execute(
                "SELECT id, npc_id, player_input, npc_dialogue, memory_summary, created_at "
                "FROM interactions WHERE npc_id = ? ORDER BY id ASC",
                (npc_id,),
            ) as cur:
                rows = await cur.fetchall()
        return [
            MemoryRow(
                id=r[0], npc_id=r[1], player_input=r[2],
                npc_dialogue=r[3], memory_summary=r[4], created_at=r[5],
            )
            for r in rows
        ]

    async def clear_memory(self, npc_id: str) -> int:
        """Delete all rows for an NPC and return how many were removed."""
        async with aiosqlite.connect(self.db_path) as db:
            cur = await db.execute("DELETE FROM interactions WHERE npc_id = ?", (npc_id,))
            await db.commit()
            return cur.rowcount
