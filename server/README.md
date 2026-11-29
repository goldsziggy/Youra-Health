# Youra private sync server

Store Youra's daily history in PostgreSQL and compare people using the same instance.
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
openssl rand -hex 24
# Put that value in POSTGRES_PASSWORD in .env.
docker compose up --build -d
curl http://127.0.0.1:8080/healthz
```

Compose builds `ghcr.io/goldsziggy/youra-health-server:latest` locally and runs it
alongside `postgres:17-alpine`. After an image has been published by this fork's
workflow, deployment can instead use `docker compose pull api` followed by
`docker compose up -d --no-build`. Set `YOURA_IMAGE` to a specific published tag
to pin a deployment.

PostgreSQL persists in the `youra_data` Docker volume. It has no published port.
Ordinary `docker compose down` preserves this volume; `down -v` deletes it.
Schema creation runs automatically when the API starts.

The default API binding is `127.0.0.1:8080` for use behind a reverse proxy. To
connect directly from phones on your private LAN, set `YOURA_BIND` to your server's
private IP (or `0.0.0.0`) in `.env`, then run `docker compose up -d` again.
On each phone, enter the reachable host URL, such as `http://192.168.1.20:8080`
or `https://youra.example.com`, choose a name, and enable sync. Do not use
`localhost` on a physical iPhone; that points at the phone itself.

Both phones must use the same server instance to appear in Compare. Empty days
stay empty rather than becoming a score of zero. Names and sleep goals are shown
with the scores so differing personal goals remain visible.

## Use an existing PostgreSQL database

The API only needs `DATABASE_URL`; no TimescaleDB extension is required. Create an
empty database, give its connection role permission to create tables, and run:

```sh
docker build -t youra-sync:local .
docker run -d --name youra-sync --restart unless-stopped \
  -p 127.0.0.1:8080:8080 \
  -e DATABASE_URL='postgresql://USER:PASSWORD@HOST:5432/youra?sslmode=require' \
  youra-sync:local
```

The API does not log request bodies. Its only runtime configuration is the database
URL; Compose additionally supports `POSTGRES_PASSWORD`, `YOURA_BIND`, `YOURA_PORT`
and `YOURA_IMAGE`.

## What is synchronized

The phone uploads daily measurements, sleep records (including available stage,
heart-rate and HRV samples), workouts and calculated Youra score summaries. The
`payload` JSONB retains the supplied full daily record plus its goals and source
preferences. Summary fields are also stored in the same JSONB record and can be
queried directly, for example `record->>'sleep_score'`.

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
| GET | `/healthz` | Checks API and PostgreSQL availability |
| PUT | `/v1/users/{uuid}` | Create/rename a profile with `{ "name": "Alex", "time_zone": "America/Chicago" }` |
| GET | `/v1/users` | `{ "users": [...] }`, ordered by name |
| POST | `/v1/users/{uuid}/days` | Upload `{ "days": [...] }`; returns `{ "accepted": 2 }` |
| GET | `/v1/comparison?date=2026-11-29` | `{ "date": "2026-11-29", "users": [{ "user": {...}, "day": {...} }] }`; `day` is null when absent |
| GET | `/v1/users/{uuid}/days?from=2026-11-01&to=2026-11-30` | Inclusive history/export with full payloads |

Profile responses include `id`, `name`, `time_zone`, and `updated_at` (ISO 8601).
Comparison responses omit the archival `payload` so loading the shared view does
not download everyone's full sleep timeline; the history/export endpoint retains it.
Daily records have a required `date`, `sleep_goal_hours` (4–12), `score_version`,
and `payload` object. Optional fields are `sleep_score`, `activity_score`,
`recovery_score`, `sleep_hours`, `efficiency`, `resting_hr`, `hrv`, `hrv_method`,
`steps`, `active_energy` and `sleep_source`. Missing optional fields become null.
Scores are integers from 0 to 100. Use `youra-goals-v1` for the current app formula.

## Back up PostgreSQL

```sh
docker compose exec -T db pg_dump -U youra -d youra -Fc > youra.dump
```

Restore into an empty database after stopping the API:

```sh
docker compose stop api
docker compose exec -T db pg_restore -U youra -d youra < youra.dump
docker compose start api
```

The dump includes names and health records. Store it with your private backups.

## Integration tests

Tests add synthetic users to a disposable instance backed by real PostgreSQL.
They cover two-user isolation, profile renaming, identical-date updates, retry
idempotency, full payload preservation, missing data, date boundaries, invalid
batch atomicity and request limits.

```sh
POSTGRES_PASSWORD=youra-local-test-db-password YOURA_PORT=18080 \
  docker compose -p youra-test up --build -d --wait
python3 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
YOURA_TEST_BASE_URL=http://127.0.0.1:18080 .venv/bin/pytest -q
# Remove only this disposable test instance and its synthetic records:
POSTGRES_PASSWORD=youra-local-test-db-password YOURA_PORT=18080 \
  docker compose -p youra-test down -v
```
