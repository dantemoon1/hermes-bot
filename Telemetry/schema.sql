-- Hermie anonymous telemetry table (90-day retention pruned daily by Worker cron).
-- Contains only strict enum values, coarse version/hour buckets, and an unlinked random client_id.
CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  received_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:00:00Z', 'now')),
  hour_utc TEXT NOT NULL,
  client_id TEXT NOT NULL,
  platform TEXT NOT NULL,
  app_version TEXT NOT NULL,
  os_major INTEGER NOT NULL,
  event TEXT NOT NULL,
  prop_a TEXT,
  prop_b TEXT,
  prop_c TEXT
);

CREATE INDEX IF NOT EXISTS idx_events_event_hour ON events (event, hour_utc);
CREATE INDEX IF NOT EXISTS idx_events_hour ON events (hour_utc);
CREATE INDEX IF NOT EXISTS idx_events_client_hour ON events (client_id, hour_utc);
CREATE INDEX IF NOT EXISTS idx_events_received_at ON events (received_at);
