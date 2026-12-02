# Private instance sync

Connect each person's Youra installation to one SQLite-backed server to keep
daily history and compare nights. Each phone has a stable, generated user ID and
an editable display name. Names need not be unique; they are not account keys.

## Server

Use the [Docker deployment guide](../../server/README.md). A single
Docker container runs the HTTP API and keeps SQLite at `/data/youra.sqlite3`.
The `youra_sqlite_data` named volume mounts at `/data` and survives container
recreation. The app communicates with the API, not the database file.

The API image is `ghcr.io/goldsziggy/youra-health-server:latest`. The repository's
Private sync server workflow tests against SQLite before publishing amd64
and arm64 images. You can also build it locally with Docker Compose.

This is a deliberately trusted instance: no login, password reset, invitations,
or per-user access controls. Anyone who can reach it can read and change shared
data. Keep access within your LAN/VPN, or put your own access control in front of
it. Only the API has a network port. Use HTTPS for a remote host; HTTP is
supported for private installations. There is no built-in certificate bypass.

For an upgrade from the earlier PostgreSQL version, see the deployment guide’s
[migration notes](../../server/README.md#switching-from-the-postgresql-version).

## Each iPhone

1. Open **Settings → Instance sync**.
2. Enter your name and the API's **host URL**, for example
   `http://192.168.1.50:8080` or `https://youra.example.com`. Use the API base URL,
   not a database file path or a `/v1/comparison` endpoint.
3. Enable **Sync to my server** and choose **Save & sync now**.
4. Repeat on the other phones with their own names and the same host.
5. Open **Compare** and select a wake-up date. Pull to refresh after another
   person syncs. People with no records for that date remain visible.
6. Tap **Sync now** in Compare to upload your saved phone data and refresh the
   shared results. It uses your saved server settings; save any edits in Settings
   first. Ring downloads remain available through **Ring → Sync ring**.

The same phone keeps its ID when renamed. Changing host uploads its saved history
to the new instance. Disabling sync stops future uploads; it does not erase the
server's existing history. Reinstalling the app creates a new identity unless
the installation's preferences are restored from a device backup.

## Data and timing

Sync runs whenever the app opens or returns to the foreground, then every five
minutes while active. It also runs after data refresh and score-goal changes.
The foreground pipeline first downloads new Bluetooth records when eligible, then
rebuilds daily history and uploads it. Leaving the app stops the periodic timer;
an upload already in progress may finish. Optional background ring refresh is
best-effort and scheduled by iOS; downloaded records are rebuilt and uploaded when
the app is active again. Failed uploads remain eligible
for retry; unchanged acknowledged days are skipped and changed days replace the
same person's existing record for that date. The first sync includes saved history.

The server stores daily measurements, workouts, sleep records/stages and overnight
heart-rate/HRV samples when present, together with the day's original JSON and
score settings. Imported history retains its source. The comparison summaries use
Youra's live scores, never imported official Oura scores. Pairing keys, microphone
audio, Hermes messages, the separate check-in journal and the raw ring SQLite
database are not uploaded. This is a daily-history archive, not a full phone backup
or two-way app restore. See the API's date-range read endpoint for JSON export.

The date is the person's local **wake-up date**, preserved as Gregorian `YYYY-MM-DD`; it is
not recomputed from UTC on the server. Missing scores or measurements stay null,
not zero. The comparison shows each person's goal and source: different goals,
devices or HRV methods can produce different numbers. Recovery uses personal
baselines, and Youra scores are independent formulas rather than Oura's scores.

Previously recorded direct-ring nights keep their saved date when the phone changes
time zones, matched by ring identity and wake timestamp. Fresh Apple Health
aggregation and daily activity totals use the phone's current time zone.

## Building your app

Follow [BUILD.md](BUILD.md) with your Apple development team and a unique bundle
ID. Keep the same team and bundle ID for subsequent updates to preserve local data
and pairing. The Debug `--demo-dashboard` mode never syncs synthetic records or
reads the configured server; test server integration with a separate installation
and explicitly seeded test data.
