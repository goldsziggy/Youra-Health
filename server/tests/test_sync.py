"""Integration checks against a running API backed by a persistent SQLite file.

Run only against a disposable instance: these tests deliberately add synthetic users.
"""

from datetime import date, timedelta
import json
import os
from uuid import uuid4

import httpx
import pytest


@pytest.fixture(scope="session")
def client():
    base_url = os.environ.get("YOURA_TEST_BASE_URL")
    if not base_url:
        pytest.fail("Set YOURA_TEST_BASE_URL to a disposable SQLite-backed test instance")
    with httpx.Client(base_url=base_url.rstrip("/"), timeout=30) as value:
        value.get("/healthz").raise_for_status()
        yield value


@pytest.fixture
def user(client):
    user_id = str(uuid4())
    response = client.put(f"/v1/users/{user_id}", json={"name": "Test sleeper", "time_zone": "America/Chicago"})
    assert response.status_code == 200, response.text
    return user_id


def record(day="2026-11-29", **overrides):
    value = {
        "date": day, "sleep_score": 86, "activity_score": 72, "recovery_score": None,
        "sleep_hours": 7.7, "sleep_goal_hours": 8, "efficiency": 94,
        "resting_hr": 52, "hrv": 61, "hrv_method": "RMSSD", "steps": 6400,
        "active_energy": 420, "sleep_source": "Oura Ring", "score_version": "youra-goals-v1",
        "steps_goal": None, "active_energy_goal": None,
        "payload": {
            "day": {"date": "2026-11-29T06:00:00Z", "night": {
                "start": "2026-11-29T04:00:00Z", "end": "2026-11-29T12:00:00Z",
                "stages": [{"start": "2026-11-29T04:00:00Z", "end": "2026-11-29T04:00:30Z", "label": "Deep"}],
                "heartRate": [{"time": "2026-11-29T05:00:00Z", "value": 52}],
            }},
            "goals": {"sleepHours": 8}, "preferences": {"sleepInput": "directRing"},
        },
    }
    value.update(overrides)
    return value


def history(client, user_id, start="2026-11-01", end="2026-12-31"):
    response = client.get(f"/v1/users/{user_id}/days", params={"from": start, "to": end})
    assert response.status_code == 200, response.text
    return response.json()["days"]


def test_profiles_rename_without_losing_data_and_duplicate_names_are_distinct(client, user):
    original = record()
    client.post(f"/v1/users/{user}/days", json={"days": [original]}).raise_for_status()
    renamed = client.put(f"/v1/users/{user}", json={"name": "  Alice  ", "time_zone": "Pacific/Auckland"})
    assert renamed.json()["name"] == "Alice"
    assert renamed.json()["id"] == user
    assert renamed.json()["time_zone"] == "Pacific/Auckland"
    assert "updated_at" in renamed.json()
    second = str(uuid4())
    client.put(f"/v1/users/{second}", json={"name": "Alice", "time_zone": "UTC"}).raise_for_status()
    assert history(client, user) == [original]
    assert history(client, second) == []


def test_idempotent_upsert_preserves_payload_and_other_users(client, user):
    other = str(uuid4())
    client.put(f"/v1/users/{other}", json={"name": "Bob", "time_zone": "UTC"}).raise_for_status()
    rows = [record("2026-11-28"), record("2026-11-29")]
    for _ in range(2):
        response = client.post(f"/v1/users/{user}/days", json={"days": rows})
        assert response.json() == {"accepted": 2}
    client.post(f"/v1/users/{other}/days", json={"days": [record(sleep_score=91)]}).raise_for_status()
    revised = record("2026-11-29", sleep_score=88, recovery_score=None)
    client.post(f"/v1/users/{user}/days", json={"days": [revised]}).raise_for_status()
    assert history(client, user) == [rows[0], revised]
    assert history(client, other)[0]["sleep_score"] == 91
    assert history(client, user, "2026-11-29", "2026-11-29") == [revised]


def test_comparison_keeps_wake_date_users_without_data_and_missing_metrics(client, user):
    empty = str(uuid4())
    client.put(f"/v1/users/{empty}", json={"name": "No night yet", "time_zone": "Pacific/Kiritimati"}).raise_for_status()
    value = record(sleep_score=None, sleep_hours=None, efficiency=None, hrv=None)
    client.post(f"/v1/users/{user}/days", json={"days": [value]}).raise_for_status()
    response = client.get("/v1/comparison", params={"date": "2026-11-29"})
    assert response.status_code == 200, response.text
    result = response.json()
    assert result["date"] == "2026-11-29"
    people = {entry["user"]["id"]: entry for entry in result["users"]}
    assert people[user]["day"] == {key: item for key, item in value.items() if key != "payload"}
    assert "payload" not in people[user]["day"]
    assert people[empty]["day"] is None
    names = [entry["user"]["name"].lower() for entry in result["users"]]
    assert names == sorted(names)
    assert {p["id"] for p in client.get("/v1/users").json()["users"]} >= {user, empty}


def test_swift_omitted_optionals_are_saved_as_unknown(client, user):
    # Swift's synthesized Codable omits nil fields instead of emitting null.
    minimal = {"date": "2026-11-29", "sleep_goal_hours": 8,
               "score_version": "youra-goals-v1", "payload": {"day": {}, "goals": {}, "preferences": {}}}
    response = client.post(f"/v1/users/{user}/days", json={"days": [minimal]})
    assert response.status_code == 200, response.text
    saved = history(client, user)[0]
    assert saved["sleep_score"] is None
    assert saved["sleep_hours"] is None
    assert saved["hrv_method"] is None
    assert saved["steps_goal"] is None
    assert saved["active_energy_goal"] is None
    assert saved["payload"] == minimal["payload"]


@pytest.mark.parametrize("changes", [
    {"sleep_score": 101}, {"activity_score": -1}, {"recovery_score": 2.5},
    {"sleep_goal_hours": 0}, {"sleep_hours": 25}, {"efficiency": 101},
    {"steps": -1}, {"hrv": float("nan")}, {"resting_hr": float("inf")},
    {"date": "2026-02-30"}, {"date": "2026-11-29T00:00:00Z"}, {"date": 1795903200},
    {"payload": {"bad": float("nan")}},
])
def test_invalid_batch_is_atomic(client, user, changes):
    body = {"days": [record("2026-11-28"), record(**changes)]}
    response = client.post(f"/v1/users/{user}/days", content=json.dumps(body), headers={"Content-Type": "application/json"})
    assert response.status_code == 422, response.text
    assert history(client, user) == []


@pytest.mark.parametrize("profile", [
    {"name": "  ", "time_zone": "UTC"},
    {"name": "x" * 81, "time_zone": "UTC"},
    {"name": "Name", "time_zone": "Not/AZone"},
    {"name": "Name", "time_zone": "GMT+2500"},
])
def test_invalid_profile(client, profile):
    response = client.put(f"/v1/users/{uuid4()}", json=profile)
    assert response.status_code == 422, response.text


@pytest.mark.parametrize("tz", ["GMT-0600", "GMT+05:30"])
def test_fixed_offset_time_zones_are_accepted(client, tz):
    response = client.put(f"/v1/users/{uuid4()}", json={"name": "Traveler", "time_zone": tz})
    assert response.status_code == 200, response.text
    assert response.json()["time_zone"] == tz
    assert response.headers.get("cache-control") == "no-store"


def test_batch_bounds_unknown_user_and_invalid_ranges(client, user):
    for rows in ([], [record(), record()], [record((date(2026, 10, 1) + timedelta(days=n)).isoformat()) for n in range(32)]):
        assert client.post(f"/v1/users/{user}/days", json={"days": rows}).status_code == 422
    assert client.post(f"/v1/users/{uuid4()}/days", json={"days": [record()]}).status_code == 404
    assert client.get(f"/v1/users/{uuid4()}/days", params={"from": "2026-11-01", "to": "2026-11-30"}).status_code == 404
    assert client.get(f"/v1/users/{user}/days", params={"from": "2026-12-01", "to": "2026-11-01"}).status_code == 422
    assert client.get("/v1/comparison", params={"date": "2026-02-30"}).status_code == 422
    assert client.get("/v1/comparison", params={"date": "1000000000"}).status_code == 422


def test_oversize_chunked_body_is_rejected(client, user):
    def chunks():
        for _ in range(21):
            yield b" " * (1024 * 1024)
    response = client.post(f"/v1/users/{user}/days", content=chunks(), headers={"Content-Type": "application/json"})
    assert response.status_code == 413


def test_health(client):
    response = client.get("/healthz")
    assert response.json() == {"status": "ok"}
    assert response.headers.get("cache-control") == "no-store"
