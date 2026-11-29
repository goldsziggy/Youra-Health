CREATE TABLE IF NOT EXISTS users (
    id text PRIMARY KEY NOT NULL,
    name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 80),
    time_zone text NOT NULL,
    updated_at text NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE IF NOT EXISTS days (
    user_id text NOT NULL REFERENCES users(id),
    wake_date text NOT NULL,
    record text NOT NULL CHECK (json_valid(record) AND json_type(record) = 'object'),
    updated_at text NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    PRIMARY KEY (user_id, wake_date)
);

CREATE INDEX IF NOT EXISTS days_wake_date ON days (wake_date);
