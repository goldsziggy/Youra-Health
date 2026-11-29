CREATE TABLE IF NOT EXISTS users (
    id uuid PRIMARY KEY,
    name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 80),
    time_zone text NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS days (
    user_id uuid NOT NULL REFERENCES users(id),
    wake_date date NOT NULL,
    record jsonb NOT NULL CHECK (jsonb_typeof(record) = 'object'),
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, wake_date)
);

CREATE INDEX IF NOT EXISTS days_wake_date ON days (wake_date);
