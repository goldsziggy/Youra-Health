# Youra private sync server

Store Youra's daily history in SQLite and compare people using the same instance.
Each iPhone has a stable user ID and an editable name. Renaming a person does not
create another history; two people may share a name without overwriting each other.
The iPhone chooses the server URL in Youra's sync settings.

This is a trusted private instance: **anyone who can reach the API can read and write
all shared profiles and records**. There are no accounts, passwords or invitations.
Use a private LAN/VPN or an access-controlled HTTPS gateway for a cloud deployment.

## Run with Docker

From this directory:

```sh
cp .env.example .env
docker compose pull api
docker compose up -d --no-build
curl http://127.0.0.1:8080/healthz
```

This runs one container using `ghcr.io/goldsziggy/youra-health-server:latest`.
To build from this checkout instead, use `docker compose up --build -d`.
Set `YOURA_IMAGE` to a specific published tag to pin a deployment.

SQLite is stored at `/data/youra.sqlite3`. Compose mounts the named volume
`youra_sqlite_data` at `/data`; Docker prefixes the volume name with the Compose
project name, normally `youra_youra_sqlite_data`. Container updates, restarts and
ordinary `docker compose down` preserve this volume. `down -v` deletes it.
Schema creation runs automatically when the API starts. No separate database
container or database password is needed.

For a new standalone installation, mount a named volume at the same data path:

```sh
docker run -d --name youra-sync --restart unless-stopped \
  -p 127.0.0.1:8080:8080 \
  -v youra_sqlite_data:/data \
  ghcr.io/goldsziggy/youra-health-server:latest
```

The default API binding is `127.0.0.1:8080` for use behind a reverse proxy. To
connect directly from phones on your private LAN, set `YOURA_BIND` to your server's
private IP (or `0.0.0.0`) in `.env`, then run `docker compose up -d` again.
On each phone, enter the reachable host URL, such as `http://192.168.1.20:8080`
or `https://youra.example.com`, choose a name, and enable sync. Do not use
`localhost` on a physical iPhone; that points at the phone itself.

Both phones must use the same server instance to appear in Compare. Empty days
stay empty rather than becoming a score of zero. Names and sleep goals are shown
with the scores so differing personal goals remain visible.

## Bind mount a host directory

To keep the SQLite files in a chosen host directory, replace the named-volume
mount with `-v /absolute/path/youra-data:/data` when running the container. Startup
prepares the selected directory and existing SQLite files under `/data`, then
runs the API as UID/GID `10001:10001`. It does not recursively change other files
in that directory. Set `PUID` and `PGID` to select a different owner, for example
Unraid's usual `99:100`:

```sh
docker run -d --name youra-sync --restart unless-stopped \
  -p 127.0.0.1:8080:8080 \
  -e PUID=99 -e PGID=100 \
  -v /mnt/user/appdata/youra:/data \
  ghcr.io/goldsziggy/youra-health-server:latest
```

With Compose, change the API volume line to your chosen host directory, for
example `/srv/youra-data:/data`, and set `PUID`/`PGID` in `.env` if needed.
Mount the whole directory, not only the database file: SQLite may also create
`youra.sqlite3-wal` and `youra.sqlite3-shm` files. Use local disk storage with normal
file-locking support. Run one API container per database file.

An explicit Docker `--user` or Compose `user:` setting is respected. In that case
the entrypoint cannot fix ownership: make the directory and any existing database
files writable by that user yourself. This also supports rootless installations
whose mount already belongs to the selected user. Automatic ownership preparation
is limited to paths inside `/data`; custom mounts elsewhere must be writable.

The API does not log request bodies. Its database path is configured with
`SQLITE_PATH` (default `/data/youra.sqlite3`); a custom path must stay inside a
persistent writable mount. Compose also supports `YOURA_BIND`, `YOURA_PORT` and
`YOURA_IMAGE`, `PUID` and `PGID`. `DATABASE_URL` and `POSTGRES_PASSWORD` are no longer used.

### Startup says “unable to open database file”

The server creates the SQLite file and tables on first start. It does not need a
pre-created database. Check these settings:

- The host directory is mounted **read-write** at `/data`.
- `SQLITE_PATH` is `/data/youra.sqlite3`, a file path, not `/data` or a host path.
- For Unraid, use the host path `/mnt/user/appdata/youra`, container path `/data`,
  and variables `PUID=99`, `PGID=100`. Privileged mode is unnecessary.
- If an explicit `user:` override or filesystem permissions prevent ownership
  changes, that user needs write access to the directory and existing database,
  `-wal` and `-shm` files. Read-only mounts cannot host a writable SQLite database.

Pull the updated image and recreate the container with the same data mount. Do
not delete the database or volume. Startup failures now report the configured
file path and the access needed; existing database files are preserved.

## Switching from the PostgreSQL version

The SQLite server creates a new database; it does not convert PostgreSQL data.
The new `youra_sqlite_data` volume is separate from the former `youra_data` volume.
Keep the old PostgreSQL volume and any backups until you have verified the new
instance. Do not mount a PostgreSQL data directory at `/data`.

Each phone can upload its saved daily history into the new instance. If you keep
the same host URL, the existing app remembers previously acknowledged uploads,
so **Save & sync now** alone will skip unchanged history. To replay it:

1. Turn off **Sync to my server** in the app.
2. Temporarily enter `http://127.0.0.1:1` as the host and tap **Save settings**
   while sync remains off. No data is sent to that temporary address.
3. Restore your real server URL, enable sync, and choose **Save & sync now**.
4. Repeat on each phone and verify its historical dates in **Compare**.

Changing the saved host clears its upload receipts without changing the phone's
user ID. Only history still saved on the phone can be uploaded this way; retain
PostgreSQL for any records that exist only in the old server archive. The
[previous PostgreSQL deployment](https://github.com/goldsziggy/Youra-Health/tree/148946995e65ab2c6c717cfa399ca2fe936e2527/server)
uses image `ghcr.io/goldsziggy/youra-health-server:148946995e65ab2c6c717cfa399ca2fe936e2527`.

## What is synchronized

The phone uploads daily measurements, sleep records (including available stage,
heart-rate and HRV samples), workouts and calculated Youra score summaries. The
`payload` retains the supplied full daily record plus its goals and source
preferences. Records are stored as JSON text in SQLite; summary fields can be
queried with functions such as `json_extract(record, '$.sleep_score')`.

This archives the app's daily data, not a complete iPhone backup. Bluetooth pairing
keys, raw ring transport/database files, microphone recordings and Hermes secrets
are not uploaded. Youra's independent scores remain separate from any official
Oura scores present in imported history. There is no automatic deletion or
two-way phone restore: deleting local history does not erase the server archive.

Dates are **local wake dates** supplied as `YYYY-MM-DD`. A night spanning midnight
stays with its wake date even if two people have different time zones. No server UTC
conversion moves a night onto another date. Null measurements remain unknown.

Uploads are transactional upserts keyed by `(user_id, wake_date)`. Retrying the same
batch is safe, and later edits replace the saved record for that person and date.
A batch contains 1–31 distinct dates and at most 20 MiB. A rejected batch writes
nothing; successful responses report the number accepted.

## API

Interactive API documentation is available at `/docs`.

| Method | Path | Result |
| --- | --- | --- |
| GET | `/healthz` | Checks API and SQLite availability |
| PUT | `/v1/users/{uuid}` | Create/rename a profile with `{ "name": "Alex", "time_zone": "America/Chicago" }` |
| GET | `/v1/users` | `{ "users": [...] }`, ordered by name |
| POST | `/v1/users/{uuid}/days` | Upload `{ "days": [...] }`; returns `{ "accepted": 2 }` |
| GET | `/v1/comparison?date=2026-11-29` | `{ "date": "2026-11-29", "users": [{ "user": {...}, "day": {...} }] }`; `day` is null when absent |
| GET | `/v1/comparison/history?from=2026-11-01&to=2026-11-30` | `{ "from": "2026-11-01", "to": "2026-11-30", "users": [{ "user": {...}, "days": [...] }] }`; inclusive summary history, maximum 90 dates |
| GET | `/v1/users/{uuid}/days?from=2026-11-01&to=2026-11-30` | Inclusive history/export with full payloads |

Profile responses include `id`, `name`, `time_zone`, and `updated_at` (ISO 8601).
Comparison responses omit the archival `payload` so loading the shared view does
not download everyone's full sleep timeline; the per-user history/export endpoint
retains it. Comparison history includes all profiles, with an empty `days` array
for anyone without records in the requested window. People are ordered by name
then ID, and actual recorded wake dates are ordered oldest first. Missing dates
are not filled with zero scores. Both range endpoints require `YYYY-MM-DD` wake
dates; reversed ranges are rejected. Comparison history also rejects windows
longer than 90 inclusive dates with HTTP 422.
Daily records have a required `date`, `sleep_goal_hours` (4–12), `score_version`,
and `payload` object. Optional fields are `sleep_score`, `activity_score`,
`recovery_score`, `sleep_hours`, `efficiency`, `resting_hr`, `hrv`, `hrv_method`,
`steps`, `active_energy`, `steps_goal` (1,000–30,000), `active_energy_goal`
(100–1,500 kcal) and `sleep_source`. Missing optional fields become null.
Scores are integers from 0 to 100. Use `youra-goals-v1` for the current app formula.

Movement goals describe the person's saved goals when the app uploads the day.
They are optional for compatibility with older clients and stored records. An
absent goal is unknown, so comparison rewards must not substitute a default.
Existing SQLite JSON records need no migration. Update the server image before
installing the app release that uploads movement goals: older servers reject
these new fields because the upload contract forbids unrecognized fields.

## Back up SQLite

Use SQLite's online backup API to create a consistent snapshot while the server
is running, then copy that snapshot out of the container:

```sh
docker compose exec -T api python /app/entrypoint.py python -c "import os, sqlite3; source = sqlite3.connect(os.environ.get('SQLITE_PATH', '/data/youra.sqlite3'), timeout=10); target = sqlite3.connect('/tmp/youra-backup.sqlite3'); source.backup(target); target.close(); source.close()"
docker compose cp api:/tmp/youra-backup.sqlite3 ./youra-backup.sqlite3
docker compose exec -T api rm -f /tmp/youra-backup.sqlite3
```

Do not copy only the live database file while the API is running: committed data
may still be in its WAL file. To restore, stop the API, place the snapshot as
`youra.sqlite3` in a fresh data directory or volume, ensure UID `10001` can write
the directory and file (or your chosen `PUID`), and start the API with that mount. Keep the former data
volume until the restore is verified. The backup includes names and health
records, so store it with your private backups.

## Integration tests

Tests add synthetic users to a disposable instance backed by a real SQLite file.
They cover two-user isolation, profile renaming, identical-date updates, retry
idempotency, full payload preservation, missing data, date boundaries, invalid
batch atomicity and request limits. Storage tests also exercise rollback and
simultaneous phone uploads. The separate persistence check recreates the API
container and verifies that the mounted database retains its profile and history.

```sh
YOURA_PORT=18080 docker compose -p youra-sqlite-test up --build -d --wait
python3 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
YOURA_TEST_BASE_URL=http://127.0.0.1:18080 .venv/bin/pytest -q
YOURA_TEST_BASE_URL=http://127.0.0.1:18080 YOURA_PORT=18080 \
  .venv/bin/python tests/check_persistence.py --project youra-sqlite-test
# Remove only this disposable test instance and its synthetic records:
YOURA_PORT=18080 docker compose -p youra-sqlite-test down -v
```
