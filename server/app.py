"""Youra's small, trusted-instance SQLite sync API."""

from contextlib import asynccontextmanager, contextmanager
from datetime import date, datetime
import json
import os
import re
import sqlite3
from pathlib import Path
from typing import Annotated, Any
from uuid import UUID
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from pydantic import BaseModel, BeforeValidator, ConfigDict, Field, field_validator, model_validator


MAX_BODY_BYTES = 20 * 1024 * 1024
MAX_COMPARISON_DAYS = 90
FIXED_OFFSET_TZ = re.compile(r"^GMT[+-](?:[01]\d|2[0-3]):?[0-5]\d$")
Score = Annotated[int, Field(strict=True, ge=0, le=100)]
Nonnegative = Annotated[float, Field(ge=0, allow_inf_nan=False)]


def parse_wake_date(value: Any) -> date:
    # Never accept a Unix timestamp or shift a local wake date through UTC.
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", value):
        raise ValueError("Use a local wake date in YYYY-MM-DD format")
    return date.fromisoformat(value)


WakeDate = Annotated[date, BeforeValidator(parse_wake_date)]


class ProfileInput(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    name: str = Field(min_length=1, max_length=80)
    time_zone: str = Field(min_length=1, max_length=100)

    @field_validator("time_zone")
    @classmethod
    def valid_time_zone(cls, value: str) -> str:
        if FIXED_OFFSET_TZ.match(value):
            return value
        try:
            ZoneInfo(value)
        except (ZoneInfoNotFoundError, ValueError) as error:
            raise ValueError("Use an IANA time zone such as America/Chicago") from error
        return value


class User(ProfileInput):
    id: UUID
    updated_at: datetime


class DayRecord(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False)
    date: WakeDate
    sleep_score: Score | None = None
    activity_score: Score | None = None
    recovery_score: Score | None = None
    sleep_hours: Annotated[float, Field(ge=0, le=24)] | None = None
    sleep_goal_hours: Annotated[float, Field(ge=4, le=12)]
    efficiency: Annotated[float, Field(ge=0, le=100)] | None = None
    resting_hr: Nonnegative | None = None
    hrv: Nonnegative | None = None
    hrv_method: str | None = Field(default=None, max_length=120)
    steps: Nonnegative | None = None
    active_energy: Nonnegative | None = None
    steps_goal: Annotated[float, Field(ge=1_000, le=30_000)] | None = None
    active_energy_goal: Annotated[float, Field(ge=100, le=1_500)] | None = None
    sleep_source: str | None = Field(default=None, max_length=300)
    score_version: str = Field(min_length=1, max_length=80)
    payload: dict[str, Any]

    @field_validator("payload")
    @classmethod
    def finite_json(cls, value: dict[str, Any]) -> dict[str, Any]:
        try:
            json.dumps(value, allow_nan=False)
        except (ValueError, TypeError) as error:
            raise ValueError("Payload must contain finite JSON values") from error
        return value


class DayBatch(BaseModel):
    model_config = ConfigDict(extra="forbid")
    days: list[DayRecord] = Field(min_length=1, max_length=31)

    @model_validator(mode="after")
    def unique_dates(self) -> "DayBatch":
        if len({day.date for day in self.days}) != len(self.days):
            raise ValueError("Each wake date may appear only once in a batch")
        return self


class BodyLimit:
    """Bound both Content-Length and chunked uploads before JSON parsing."""

    def __init__(self, app, max_bytes: int = MAX_BODY_BYTES):
        self.app = app
        self.max_bytes = max_bytes

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)

        async def send_no_store(message):
            if message["type"] == "http.response.start":
                response_headers = list(message.get("headers", []))
                if not any(name.lower() == b"cache-control" for name, _ in response_headers):
                    response_headers.append((b"cache-control", b"no-store"))
                message = {**message, "headers": response_headers}
            await send(message)

        headers = dict(scope.get("headers", []))
        try:
            declared = int(headers.get(b"content-length", b"0"))
        except ValueError:
            return await JSONResponse({"detail": "Invalid Content-Length"}, 400)(scope, receive, send_no_store)
        if declared < 0:
            return await JSONResponse({"detail": "Invalid Content-Length"}, 400)(scope, receive, send_no_store)
        if declared > self.max_bytes:
            return await JSONResponse({"detail": "Request body exceeds 20 MiB"}, 413)(scope, receive, send_no_store)
        body = bytearray()
        while True:
            message = await receive()
            if message["type"] == "http.disconnect":
                return
            body.extend(message.get("body", b""))
            if len(body) > self.max_bytes:
                return await JSONResponse({"detail": "Request body exceeds 20 MiB"}, 413)(scope, receive, send_no_store)
            if not message.get("more_body", False):
                break
        delivered = False

        async def replay():
            nonlocal delivered
            if not delivered:
                delivered = True
                return {"type": "http.request", "body": bytes(body), "more_body": False}
            return await receive()

        await self.app(scope, replay, send_no_store)


def database_path() -> Path:
    configured = os.environ.get("SQLITE_PATH", "/data/youra.sqlite3")
    path = Path(configured)
    if not configured.strip() or not path.is_absolute() or path.is_dir():
        raise RuntimeError(
            "SQLITE_PATH must be an absolute file path, for example /data/youra.sqlite3. "
            "Mount the containing directory at /data; do not set SQLITE_PATH to the directory itself."
        )
    return path


def storage_setup_error(path: Path, error: Exception) -> RuntimeError:
    return RuntimeError(
        f"Cannot initialize SQLITE_PATH={path} as UID {os.geteuid()} GID {os.getegid()}: {error}. "
        "SQLite needs a writable directory and, if present, a writable database file and WAL/SHM files. "
        "Mount the whole data directory read-write. For a bind mount, set PUID/PGID to its owner "
        "or grant the configured Docker user access. Existing database files have not been removed."
    )


@contextmanager
def connect():
    # One connection per request: concurrent phones wait briefly for the writer.
    # sqlite3's own context manager commits/rolls back but does not close the file.
    conn = sqlite3.connect(database_path(), timeout=10)
    try:
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA foreign_keys = ON")
        with conn:
            yield conn
    finally:
        conn.close()


def initialize_database():
    path = database_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with connect() as conn:
            conn.execute("PRAGMA journal_mode = WAL")
            conn.executescript(Path(__file__).with_name("schema.sql").read_text(encoding="utf-8"))
    except (OSError, sqlite3.Error) as error:
        raise storage_setup_error(path, error) from error


@asynccontextmanager
async def lifespan(app: FastAPI):
    initialize_database()
    yield


app = FastAPI(title="Youra private sync", version="1.0.0", lifespan=lifespan)
app.add_middleware(BodyLimit)


@app.exception_handler(RequestValidationError)
def invalid_request(request: Request, error: RequestValidationError):
    # Do not echo health records (or invalid NaN/Infinity) into error responses.
    return JSONResponse(status_code=422, content={"detail": [
        {key: item[key] for key in ("loc", "msg", "type")} for item in error.errors()
    ]})


@app.exception_handler(sqlite3.OperationalError)
def unavailable_database(request: Request, error: sqlite3.OperationalError):
    return JSONResponse(status_code=503, content={"detail": "Database unavailable; retry sync later"})


@app.get("/healthz")
def health():
    with connect() as conn:
        conn.execute("SELECT 1 FROM users LIMIT 1")
    return {"status": "ok"}


@app.put("/v1/users/{user_id}", response_model=User)
def save_profile(user_id: UUID, profile: ProfileInput):
    with connect() as conn:
        return dict(conn.execute(
            """INSERT INTO users (id, name, time_zone) VALUES (?, ?, ?)
               ON CONFLICT (id) DO UPDATE SET
                   name = excluded.name, time_zone = excluded.time_zone,
                   updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
               RETURNING id, name, time_zone, updated_at""",
            (str(user_id), profile.name, profile.time_zone),
        ).fetchone())


@app.get("/v1/users")
def list_users():
    with connect() as conn:
        return {"users": [dict(row) for row in conn.execute(
            "SELECT id, name, time_zone, updated_at FROM users ORDER BY lower(name), id"
        ).fetchall()]}


def require_user(conn, user_id: UUID):
    if not conn.execute("SELECT 1 FROM users WHERE id = ?", (str(user_id),)).fetchone():
        raise HTTPException(404, "User not found; save the profile before syncing")


@app.post("/v1/users/{user_id}/days")
def save_days(user_id: UUID, batch: DayBatch):
    with connect() as conn:
        require_user(conn, user_id)
        conn.executemany(
            """INSERT INTO days (user_id, wake_date, record) VALUES (?, ?, ?)
               ON CONFLICT (user_id, wake_date) DO UPDATE SET
                   record = excluded.record,
                   updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')""",
            [(str(user_id), day.date.isoformat(), json.dumps(day.model_dump(mode="json"), allow_nan=False))
             for day in batch.days],
        )
    return {"accepted": len(batch.days)}


@app.get("/v1/comparison")
def comparison(date: Annotated[WakeDate, Query()]):
    with connect() as conn:
        rows = conn.execute(
            """SELECT u.id, u.name, u.time_zone, u.updated_at,
                      json_remove(d.record, '$.payload') AS record
               FROM users u LEFT JOIN days d ON d.user_id = u.id AND d.wake_date = ?
               ORDER BY lower(u.name), u.id""",
            (date.isoformat(),),
        ).fetchall()
    return {"date": date.isoformat(), "users": [
        {"user": {key: row[key] for key in ("id", "name", "time_zone", "updated_at")},
         "day": json.loads(row["record"]) if row["record"] is not None else None} for row in rows
    ]}


@app.get("/v1/comparison/history")
def comparison_history(
    from_date: Annotated[WakeDate, Query(alias="from")],
    to_date: Annotated[WakeDate, Query(alias="to")],
):
    if to_date < from_date:
        raise HTTPException(422, "The end date must not precede the start date")
    if (to_date - from_date).days >= MAX_COMPARISON_DAYS:
        raise HTTPException(422, f"Comparison history is limited to {MAX_COMPARISON_DAYS} inclusive wake dates")
    with connect() as conn:
        rows = conn.execute(
            """SELECT u.id, u.name, u.time_zone, u.updated_at,
                      json_remove(d.record, '$.payload') AS record
               FROM users u LEFT JOIN days d
                   ON d.user_id = u.id AND d.wake_date BETWEEN ? AND ?
               ORDER BY lower(u.name), u.id, d.wake_date""",
            (from_date.isoformat(), to_date.isoformat()),
        ).fetchall()
    # The left join retains people who have not shared any dates in this window.
    # Missing dates remain absent rather than becoming synthetic zero scores.
    people = {}
    for row in rows:
        if row["id"] not in people:
            people[row["id"]] = {
                "user": {key: row[key] for key in ("id", "name", "time_zone", "updated_at")},
                "days": [],
            }
        if row["record"] is not None:
            people[row["id"]]["days"].append(json.loads(row["record"]))
    return {"from": from_date.isoformat(), "to": to_date.isoformat(), "users": list(people.values())}


@app.get("/v1/users/{user_id}/days")
def read_days(
    user_id: UUID,
    from_date: Annotated[WakeDate, Query(alias="from")],
    to_date: Annotated[WakeDate, Query(alias="to")],
):
    if to_date < from_date:
        raise HTTPException(422, "The end date must not precede the start date")
    with connect() as conn:
        require_user(conn, user_id)
        rows = conn.execute(
            """SELECT record FROM days
               WHERE user_id = ? AND wake_date BETWEEN ? AND ? ORDER BY wake_date""",
            (str(user_id), from_date.isoformat(), to_date.isoformat()),
        ).fetchall()
    return {"days": [json.loads(row["record"]) for row in rows]}
