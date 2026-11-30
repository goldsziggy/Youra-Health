"""Check Docker first-run permissions using isolated synthetic mounts only."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import time
from uuid import uuid4

import httpx


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", required=True)
    args = parser.parse_args()
    prefix = "youra-startup-test-" + uuid4().hex[:10]
    containers = []
    volume = prefix + "-data"
    restricted_volume = prefix + "-root-data"

    def docker(*command):
        result = subprocess.run(["docker", *command], capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError(result.stderr.strip() or result.stdout.strip())
        return (result.stdout + (result.stderr if command[0] == "logs" else "")).strip()

    def launch(mount, *options):
        name = prefix + "-" + str(len(containers))
        containers.append(name)
        docker("run", "-d", "--name", name, "--mount", mount,
               "-p", "127.0.0.1::8080", *options, args.image)
        return name

    def healthy(name, expected_uid=10001, expected_gid=None):
        url = "http://" + docker("port", name, "8080/tcp")
        for _ in range(100):
            if docker("inspect", "-f", "{{.State.Running}}", name) != "true":
                raise AssertionError("Container exited during startup:\n" + docker("logs", name))
            try:
                response = httpx.get(url + "/healthz", timeout=1)
                if response.status_code == 200:
                    assert response.json() == {"status": "ok"}
                    identity = docker("exec", name, "python", "-c",
                                      "from pathlib import Path; lines=Path('/proc/1/status').read_text().splitlines(); "
                                      "print(*(next(line for line in lines if line.startswith(key)).split()[2] "
                                      "for key in ('Uid:','Gid:')))")
                    gid = expected_uid if expected_gid is None else expected_gid
                    assert identity == f"{expected_uid} {gid}", "The API must run as the selected non-root user/group"
                    return url
            except httpx.RequestError:
                pass
            time.sleep(0.2)
        raise AssertionError("Container never became healthy:\n" + docker("logs", name))

    def failed(name, expected):
        for _ in range(100):
            if docker("inspect", "-f", "{{.State.Running}}", name) == "false":
                assert docker("inspect", "-f", "{{.State.ExitCode}}", name) != "0"
                logs = docker("logs", name).lower()
                assert "sqlite_path" in logs, logs
                assert expected in logs, logs
                return
            time.sleep(0.2)
        raise AssertionError("Invalid storage configuration unexpectedly kept running")

    docker("volume", "create", volume)
    docker("volume", "create", restricted_volume)
    with tempfile.TemporaryDirectory(prefix=prefix) as temporary:
        directory = Path(temporary) / "data"
        directory.mkdir()
        bind = f"type=bind,source={directory},target=/data"

        def helper(code):
            return docker("run", "--rm", "--user", "0:0", "--entrypoint", "python",
                          "--mount", f"type=bind,source={directory},target=/check",
                          args.image, "-c", code)

        try:
            named = launch(f"type=volume,source={volume},target=/data")
            healthy(named)
            docker("rm", "-f", named)

            # Docker Desktop host sharing may relax Unix permissions; this volume
            # exercises the same root-owned directory on Docker's Linux filesystem.
            docker("run", "--rm", "--user", "0:0", "--entrypoint", "python",
                   "--mount", f"type=volume,source={restricted_volume},target=/check",
                   args.image, "-c", "import os; from pathlib import Path; "
                   "Path('/check/sentinel').write_text('synthetic'); "
                   "os.chown('/check',0,0); os.chmod('/check',0o755)")
            restricted = launch(f"type=volume,source={restricted_volume},target=/data")
            healthy(restricted)
            docker("rm", "-f", restricted)

            helper("import os; from pathlib import Path; "
                   "os.chown('/check',0,0); os.chmod('/check',0o755); "
                   "Path('/check/unrelated.txt').write_text('synthetic sentinel'); "
                   "os.chown('/check/unrelated.txt',0,0)")
            unraid = ("-e", "PUID=99", "-e", "PGID=100")
            first = launch(bind, *unraid)
            url = healthy(first, expected_uid=99, expected_gid=100)
            user = str(uuid4())
            path = f"/v1/users/{user}/days"
            query = {"from": "2026-11-29", "to": "2026-11-29"}
            with httpx.Client(base_url=url, timeout=10) as client:
                client.put(f"/v1/users/{user}", json={"name": "Startup test", "time_zone": "UTC"}).raise_for_status()
                client.post(path, json={"days": [{
                    "date": "2026-11-29", "sleep_goal_hours": 8, "sleep_score": 88,
                    "score_version": "youra-goals-v1", "payload": {"synthetic": True},
                }]}).raise_for_status()
                before = client.get(path, params=query)
                before.raise_for_status()
            assert helper("import os; print(os.stat('/check/unrelated.txt').st_uid)") == "0", "Unrelated file ownership changed"
            docker("rm", "-f", first)

            # Existing root-owned database files must be repaired without losing data.
            helper("import os; from pathlib import Path; os.chown('/check',0,0); "
                   "[os.chown(p,0,0) for p in Path('/check').glob('youra.sqlite3*')]")
            second = launch(bind, *unraid)
            url = healthy(second, expected_uid=99, expected_gid=100)
            after = httpx.get(url + path, params=query, timeout=10)
            after.raise_for_status()
            assert after.json() == before.json(), "History changed after ownership repair/replacement"
            docker("rm", "-f", second)

            # An explicit Docker user remains in effect when its mount is writable.
            helper("import os; from pathlib import Path; os.chown('/check',12345,12345); "
                   "[os.chown(p,12345,12345) for p in Path('/check').glob('youra.sqlite3*')]")
            custom = launch(bind, "--user", "12345:12345", *unraid)
            healthy(custom, expected_uid=12345)
            docker("rm", "-f", custom)

            failed(launch(bind + ",readonly"), "writ")
            failed(launch(bind, "-e", "SQLITE_PATH=/data"), "file")
            print("Docker startup passed: named/bind mounts, non-root API, existing data, user override, and actionable invalid/read-only paths.")
        finally:
            for name in containers:
                subprocess.run(["docker", "rm", "-f", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run(["docker", "volume", "rm", volume, restricted_volume], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            # Restore only this test directory/files so the host can remove its tempdir.
            helper(f"import os; from pathlib import Path; os.chown('/check',{os.getuid()},{os.getgid()}); "
                   f"[os.chown(p,{os.getuid()},{os.getgid()}) for p in Path('/check').iterdir()]")


if __name__ == "__main__":
    main()
