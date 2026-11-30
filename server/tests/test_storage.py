"""SQLite storage checks using a separate temporary database for every test."""

from concurrent.futures import ThreadPoolExecutor
from datetime import date
from pathlib import Path
import sqlite3
import sys
from threading import Barrier
from uuid import uuid4

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app as api


@pytest.fixture
def database(tmp_path, monkeypatch):
    path = tmp_path / "mounted-data" / "youra.sqlite3"
    monkeypatch.setenv("SQLITE_PATH", str(path))
    api.initialize_database()
    return path


def profile(user_id, name="Test sleeper"):
    return api.save_profile(user_id, api.ProfileInput(name=name, time_zone="UTC"))


def batch(score=85):
    return api.DayBatch.model_validate({"days": [{
        "date": "2026-11-29", "sleep_score": score, "sleep_goal_hours": 8,
        "score_version": "youra-goals-v1", "payload": {"synthetic": True},
    }]})


def test_saved_history_survives_reopening_and_schema_initialization(database):
    user_id = uuid4()
    profile(user_id)
    api.save_days(user_id, batch())

    # The same file is reused when the API/container starts again.
    api.initialize_database()
    result = api.read_days(user_id, date(2026, 11, 29), date(2026, 11, 29))
    assert result["days"][0]["sleep_score"] == 85
    assert result["days"][0]["payload"] == {"synthetic": True}
    with api.connect() as connection:
        assert connection.execute("PRAGMA journal_mode").fetchone()[0] == "wal"
        assert connection.execute("SELECT count(*) FROM users").fetchone()[0] == 1
    with pytest.raises(sqlite3.ProgrammingError):
        connection.execute("SELECT 1")
    assert database.is_file()


def test_failed_transaction_rolls_back_all_writes_and_closes_connection(database):
    user_id = uuid4()
    profile(user_id)
    with pytest.raises(RuntimeError, match="interrupted upload"):
        with api.connect() as connection:
            connection.execute("UPDATE users SET name = ? WHERE id = ?", ("Partial rename", str(user_id)))
            connection.execute(
                "INSERT INTO days (user_id, wake_date, record) VALUES (?, ?, ?)",
                (str(user_id), "2026-11-29", "{}"),
            )
            raise RuntimeError("interrupted upload")
    with pytest.raises(sqlite3.ProgrammingError):
        connection.execute("SELECT 1")
    assert api.list_users()["users"][0]["name"] == "Test sleeper"
    assert api.read_days(user_id, date(2026, 11, 29), date(2026, 11, 29)) == {"days": []}


def test_database_rejects_records_without_a_profile(database):
    with pytest.raises(sqlite3.IntegrityError):
        with api.connect() as connection:
            connection.execute(
                "INSERT INTO days (user_id, wake_date, record) VALUES (?, ?, ?)",
                (str(uuid4()), "2026-11-29", "{}"),
            )
    with api.connect() as connection:
        assert connection.execute("SELECT count(*) FROM days").fetchone()[0] == 0


def test_simultaneous_phones_keep_separate_complete_histories(database):
    people = [(uuid4(), 70 + index * 5) for index in range(4)]
    ready = Barrier(len(people))

    def sync_person(person):
        user_id, score = person
        ready.wait(timeout=10)
        profile(user_id, f"Test sleeper {score}")
        for revision in range(4):
            assert api.save_days(user_id, batch(score + revision)) == {"accepted": 1}

    with ThreadPoolExecutor(max_workers=len(people)) as pool:
        list(pool.map(sync_person, people))
    comparison = api.comparison(date(2026, 11, 29))
    saved = {str(row["user"]["id"]): row["day"] for row in comparison["users"]}
    assert len(saved) == len(people)
    for user_id, score in people:
        assert saved[str(user_id)]["sleep_score"] == score + 3
        assert "payload" not in saved[str(user_id)]
        assert len(api.read_days(user_id, date(2026, 11, 29), date(2026, 11, 29))["days"]) == 1


@pytest.mark.parametrize("configured", ["", "relative.sqlite3"])
def test_invalid_database_path_explains_required_file_path(monkeypatch, configured):
    monkeypatch.setenv("SQLITE_PATH", configured)
    with pytest.raises(RuntimeError, match="SQLITE_PATH must be an absolute file path"):
        api.initialize_database()


def test_directory_path_is_rejected_without_changing_existing_files(tmp_path, monkeypatch):
    sentinel = tmp_path / "existing.txt"
    sentinel.write_text("keep this")
    monkeypatch.setenv("SQLITE_PATH", str(tmp_path))
    with pytest.raises(RuntimeError, match="file path"):
        api.initialize_database()
    assert sentinel.read_text() == "keep this"


def test_invalid_existing_database_is_preserved_with_actionable_error(tmp_path, monkeypatch):
    database = tmp_path / "existing.sqlite3"
    original = b"This is not a SQLite database; do not overwrite it."
    database.write_bytes(original)
    monkeypatch.setenv("SQLITE_PATH", str(database))
    with pytest.raises(RuntimeError, match="SQLITE_PATH=.*existing.sqlite3.*writable directory"):
        api.initialize_database()
    assert database.read_bytes() == original
