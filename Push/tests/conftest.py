import sqlite3
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
sys.dont_write_bytecode = True

SCHEMA = """CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, source TEXT, created_source TEXT,
    session_key TEXT, parent_session_id TEXT, end_reason TEXT, model_config TEXT, hidden INTEGER DEFAULT 0,
    started_at REAL, last_activity_at REAL, last_read_at REAL)"""
MESSAGES = "CREATE TABLE IF NOT EXISTS messages (session_id TEXT, timestamp REAL)"


class Host:
    """A pretend Hermes folder."""

    def __init__(self, root: Path) -> None:
        self.root = root

    def home(self, profile: str = "default") -> Path:
        home = self.root if profile == "default" else self.root / "profiles" / profile
        home.mkdir(parents=True, exist_ok=True)
        return home

    def session(self, id: str, profile: str = "default", **columns) -> None:
        row = {"id": id, "started_at": 100.0, "last_activity_at": 200.0, **columns}
        with sqlite3.connect(self.home(profile) / "state.db") as db:
            db.execute(SCHEMA.replace("CREATE TABLE", "CREATE TABLE IF NOT EXISTS"))
            db.execute(MESSAGES)
            db.execute(f"INSERT INTO sessions ({','.join(row)}) VALUES ({','.join('?' * len(row))})", tuple(row.values()))
        db.close()

    def message(self, session: str, at: float, profile: str = "default") -> None:
        with sqlite3.connect(self.home(profile) / "state.db") as db:
            db.execute("INSERT INTO messages VALUES (?, ?)", (session, at))
        db.close()

    def profile(self, profile: str, text: str) -> None:
        (self.home(profile) / "profile.yaml").write_text(text, encoding="utf-8")

    def group(self, room: str, name: str) -> None:
        with sqlite3.connect(self.home() / "shared-state.db") as db:
            db.execute("CREATE TABLE IF NOT EXISTS hosted_rooms (room_id TEXT, name TEXT, disbanded_at REAL)")
            db.execute("INSERT INTO hosted_rooms VALUES (?, ?, NULL)", (room, name))
        db.close()


@pytest.fixture
def host(tmp_path, monkeypatch):
    monkeypatch.setenv("HERMES_HOME", str(tmp_path / "hermes"))
    monkeypatch.delenv("HERMES_BOT_PUSH_RELAY_URL", raising=False)
    host = Host(tmp_path / "hermes")
    host.home()
    return host
