"""Comparison history HTTP contract against a fresh, persistent SQLite file."""

from pathlib import Path
import sys

from fastapi.testclient import TestClient
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app as api


@pytest.fixture
def database(tmp_path, monkeypatch):
    path = tmp_path / "history-data" / "youra.sqlite3"
    monkeypatch.setenv("SQLITE_PATH", str(path))
    return path


@pytest.fixture
def client(database):
    with TestClient(api.app) as value:
        yield value


def save_user(client, number, name, time_zone="UTC"):
    user_id = f"00000000-0000-0000-0000-{number:012d}"
    response = client.put(f"/v1/users/{user_id}", json={"name": name, "time_zone": time_zone})
    assert response.status_code == 200, response.text
    return user_id


def day(date, **overrides):
    return {
        "date": date, "sleep_goal_hours": 8, "score_version": "youra-goals-v1",
        "payload": {"day": {"synthetic_private_timeline": [1, 2, 3]}, "goals": {"sleepHours": 8}},
        **overrides,
    }


def save_days(client, user_id, days):
    response = client.post(f"/v1/users/{user_id}/days", json={"days": days})
    assert response.status_code == 200, response.text


def read_history(client, start="2026-11-28", end="2026-11-30"):
    response = client.get("/v1/comparison/history", params={"from": start, "to": end})
    assert response.status_code == 200, response.text
    assert response.headers["cache-control"] == "no-store"
    return response.json()


def test_empty_instance_returns_explicit_range(client):
    assert read_history(client) == {"from": "2026-11-28", "to": "2026-11-30", "users": []}


def test_history_includes_all_profiles_and_only_actual_days_in_sorted_order(client):
    # Reverse insertion order and duplicate names exercise stable identity ordering.
    second = save_user(client, 2, "Alex", "Pacific/Kiritimati")
    first = save_user(client, 1, "alex", "America/Chicago")
    before = save_user(client, 3, "Before only")
    empty = save_user(client, 4, "Zed")
    save_days(client, first, [
        day("2026-12-01", sleep_score=99), day("2026-11-30", sleep_score=85),
        day("2026-11-27", sleep_score=98), day("2026-11-28", sleep_score=None, sleep_hours=None),
    ])
    save_days(client, second, [day("2026-11-29", sleep_hours=7.5, sleep_score=80)])
    save_days(client, before, [day("2026-11-27", sleep_score=77)])

    result = read_history(client)
    assert result["from"] == "2026-11-28"
    assert result["to"] == "2026-11-30"
    people = result["users"]
    assert [entry["user"]["id"] for entry in people] == [first, second, before, empty]
    assert all(set(entry["user"]) == {"id", "name", "time_zone", "updated_at"} for entry in people)
    assert [record["date"] for record in people[0]["days"]] == ["2026-11-28", "2026-11-30"]
    assert people[0]["days"][0]["sleep_score"] is None
    assert people[0]["days"][0]["sleep_hours"] is None
    assert people[0]["days"][1]["sleep_score"] == 85
    assert people[1]["days"][0]["date"] == "2026-11-29"
    assert people[1]["user"]["time_zone"] == "Pacific/Kiritimati"
    assert people[2]["days"] == people[3]["days"] == []
    assert all("payload" not in record for entry in people for record in entry["days"])

    # The range summaries agree with the existing daily endpoint. The export
    # continues to retain the archival payload, which never enters Compare.
    daily = client.get("/v1/comparison", params={"date": "2026-11-30"}).json()
    assert daily["users"][0]["day"] == people[0]["days"][1]
    exported = client.get(f"/v1/users/{first}/days", params={"from": "2026-11-28", "to": "2026-11-30"}).json()
    assert exported["days"][0]["payload"]["day"]["synthetic_private_timeline"] == [1, 2, 3]


def test_upsert_and_rename_survive_restart_without_duplicate_history(database):
    with TestClient(api.app) as client:
        user_id = save_user(client, 1, "Before")
        save_days(client, user_id, [day("2026-11-29", sleep_score=60)])
        save_days(client, user_id, [day("2026-11-29", sleep_score=91, sleep_goal_hours=7.5)])
        save_user(client, 1, "After", "America/Chicago")

    with TestClient(api.app) as restarted:
        result = read_history(restarted, "2026-11-29", "2026-11-29")
        assert len(result["users"]) == 1
        assert result["users"][0]["user"]["name"] == "After"
        assert len(result["users"][0]["days"]) == 1
        assert result["users"][0]["days"][0]["sleep_score"] == 91
        assert result["users"][0]["days"][0]["sleep_goal_hours"] == 7.5
        assert "payload" not in result["users"][0]["days"][0]
    assert database.is_file()


@pytest.mark.parametrize("steps_goal,energy_goal", [(1_000, 100), (9_500, 450), (30_000, 1_500)])
def test_movement_goals_survive_upload_and_all_read_endpoints(client, steps_goal, energy_goal):
    user_id = save_user(client, 1, "Goal keeper")
    save_days(client, user_id, [day("2026-11-29", steps=10_000, active_energy=460,
                                    steps_goal=steps_goal, active_energy_goal=energy_goal)])
    shared = read_history(client)["users"][0]["days"][0]
    daily = client.get("/v1/comparison", params={"date": "2026-11-29"}).json()["users"][0]["day"]
    exported = client.get(f"/v1/users/{user_id}/days", params={"from": "2026-11-29", "to": "2026-11-29"}).json()["days"][0]
    for record in (shared, daily, exported):
        assert record["steps_goal"] == steps_goal
        assert record["active_energy_goal"] == energy_goal
    assert "payload" not in shared
    assert "payload" in exported


def test_missing_and_preexisting_movement_goals_stay_unknown(client):
    user_id = save_user(client, 1, "Older app")
    save_days(client, user_id, [day("2026-11-28", steps=9_000, active_energy=500),
                              day("2026-11-29", steps=9_000, active_energy=500,
                                  steps_goal=None, active_energy_goal=None)])
    assert read_history(client)["users"][0]["days"][0]["steps_goal"] is None
    # Simulate a record persisted before these optional fields existed. Reading
    # it must not invent targets or require rewriting the user's SQLite data.
    with api.connect() as connection:
        connection.execute(
            "UPDATE days SET record = json_remove(record, '$.steps_goal', '$.active_energy_goal') WHERE wake_date = ?",
            ("2026-11-28",),
        )
    older, explicit_null = read_history(client)["users"][0]["days"]
    assert "steps_goal" not in older and "active_energy_goal" not in older
    assert explicit_null["steps_goal"] is None and explicit_null["active_energy_goal"] is None


@pytest.mark.parametrize("changes", [
    {"steps_goal": 999}, {"steps_goal": 30_001},
    {"active_energy_goal": 99}, {"active_energy_goal": 1_501},
    {"steps_goal": "NaN"}, {"active_energy_goal": "Infinity"},
])
def test_invalid_movement_goals_reject_the_whole_batch(client, changes):
    user_id = save_user(client, 1, "Goal validation")
    response = client.post(f"/v1/users/{user_id}/days", json={"days": [
        day("2026-11-28", steps_goal=8_000, active_energy_goal=400),
        day("2026-11-29", **changes),
    ]})
    assert response.status_code == 422, response.text
    assert read_history(client)["users"][0]["days"] == []


@pytest.mark.parametrize("start,end", [
    ("2026-01-01", "2026-03-31"),  # Exactly 90 inclusive days.
    ("2028-02-28", "2028-03-01"),  # Includes leap day.
    ("2026-12-31", "2027-01-01"),
    ("2026-11-29", "2026-11-29"),
])
def test_valid_date_boundaries_are_inclusive(client, start, end):
    user_id = save_user(client, 1, "Boundary sleeper")
    dates = sorted({start, end})
    save_days(client, user_id, [day(value) for value in dates])
    result = read_history(client, start, end)
    assert [record["date"] for record in result["users"][0]["days"]] == dates


@pytest.mark.parametrize("params", [
    {"from": "2026-11-30", "to": "2026-11-29"},
    {"from": "2026-01-01", "to": "2026-04-01"},  # 91 inclusive days.
    {"from": "2026-02-30", "to": "2026-03-01"},
    {"from": "2026-11-28", "to": "2026-11-31"},
    {"from": "2026-W01-1", "to": "2026-01-02"},
    {"from": "2026-11-28", "to": "2026-W49-1"},
    {"from": "1795903200", "to": "2026-11-29"},
    {"from": "2026-11-29T00:00:00Z", "to": "2026-11-29"},
    {"from": "2026-11-29"},
    {"to": "2026-11-29"},
])
def test_invalid_or_unbounded_ranges_return_422(client, params):
    response = client.get("/v1/comparison/history", params=params)
    assert response.status_code == 422, response.text

