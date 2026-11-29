"""Recreate a disposable Compose API container and check its mounted database.

Run from server/ with --project and YOURA_TEST_BASE_URL set explicitly. This
preserves its volume and adds only a synthetic profile; never use production.
"""

import argparse
import os
from pathlib import Path
import subprocess
from uuid import uuid4

import httpx


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", required=True)
    args = parser.parse_args()
    base_url = os.environ["YOURA_TEST_BASE_URL"].rstrip("/")
    compose = ["docker", "compose", "-p", args.project]
    server = Path(__file__).resolve().parents[1]

    def container_id():
        return subprocess.check_output(compose + ["ps", "-q", "api"], cwd=server, text=True).strip()

    old_container = container_id()
    assert old_container, "Start the disposable Compose instance first"
    user_id = str(uuid4())
    day = "2026-11-29"
    query = {"from": day, "to": day}
    with httpx.Client(base_url=base_url, timeout=30) as client:
        profile = client.put(f"/v1/users/{user_id}", json={"name": "Persistence test", "time_zone": "UTC"})
        profile.raise_for_status()
        upload = client.post(f"/v1/users/{user_id}/days", json={"days": [{
            "date": day, "sleep_goal_hours": 8, "sleep_score": 87,
            "score_version": "youra-goals-v1", "payload": {"synthetic": True, "night": [1, 2, 3]},
        }]})
        upload.raise_for_status()
        before = client.get(f"/v1/users/{user_id}/days", params=query)
        before.raise_for_status()
        users = client.get("/v1/users")
        users.raise_for_status()
        before_profile = next(p for p in users.json()["users"] if p["id"] == user_id)

    subprocess.run(compose + ["up", "-d", "--no-build", "--force-recreate", "--wait", "api"],
                   cwd=server, check=True)
    assert container_id() != old_container, "The test must replace the container"

    with httpx.Client(base_url=base_url, timeout=30) as client:
        after = client.get(f"/v1/users/{user_id}/days", params=query)
        after.raise_for_status()
        assert after.json() == before.json(), "Daily history changed after container replacement"
        users = client.get("/v1/users")
        users.raise_for_status()
        assert next(p for p in users.json()["users"] if p["id"] == user_id) == before_profile
    print("Mounted SQLite database preserved profile and full history after container replacement.")


if __name__ == "__main__":
    main()
