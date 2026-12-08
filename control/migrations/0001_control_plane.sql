CREATE TABLE IF NOT EXISTS settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  revision INTEGER NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS config_revisions (
  revision INTEGER PRIMARY KEY,
  manifest TEXT NOT NULL,
  envelope TEXT NOT NULL,
  changed_by TEXT NOT NULL,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS admin_states (
  admin_id TEXT PRIMARY KEY,
  chat_id TEXT NOT NULL,
  menu_message_id INTEGER NOT NULL,
  action TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  expected_input TEXT NOT NULL,
  temporary_data TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS telegram_updates (
  update_id INTEGER PRIMARY KEY,
  admin_id TEXT NOT NULL,
  processed_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS installations (
  install_id TEXT PRIMARY KEY,
  first_seen TEXT NOT NULL,
  last_seen TEXT NOT NULL,
  registered_day TEXT NOT NULL,
  platform TEXT NOT NULL,
  version TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS daily_activity (
  install_id TEXT NOT NULL REFERENCES installations(install_id) ON DELETE CASCADE,
  local_day TEXT NOT NULL,
  platform TEXT NOT NULL,
  version TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (install_id, local_day)
);

CREATE TABLE IF NOT EXISTS analytics_counters (
  name TEXT PRIMARY KEY,
  value INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS installation_distribution (
  dimension TEXT NOT NULL,
  value TEXT NOT NULL,
  count INTEGER NOT NULL,
  PRIMARY KEY (dimension, value)
);

CREATE TABLE IF NOT EXISTS installation_activity (
  install_id TEXT PRIMARY KEY REFERENCES installations(install_id) ON DELETE CASCADE,
  last_active_day TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS daily_activity_counts (
  local_day TEXT PRIMARY KEY,
  count INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS event_batches (
  batch_id TEXT PRIMARY KEY,
  claim_token TEXT NOT NULL,
  install_id TEXT NOT NULL,
  received_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS ad_metrics (
  local_day TEXT NOT NULL,
  placement TEXT NOT NULL,
  provider TEXT NOT NULL,
  event_name TEXT NOT NULL,
  count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (local_day, placement, provider, event_name)
);

CREATE TABLE IF NOT EXISTS provider_revenue (
  local_day TEXT NOT NULL,
  provider TEXT NOT NULL,
  ad_unit TEXT NOT NULL,
  currency TEXT NOT NULL,
  amount_minor INTEGER NOT NULL,
  source TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (local_day, provider, ad_unit, currency, source)
);

CREATE TABLE IF NOT EXISTS announcements (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  enabled INTEGER NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS subscriptions (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  url TEXT NOT NULL,
  enabled INTEGER NOT NULL,
  mode TEXT NOT NULL,
  audience_platform TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS feedback (
  id TEXT PRIMARY KEY,
  message TEXT NOT NULL,
  platform TEXT NOT NULL,
  version TEXT NOT NULL,
  created_at TEXT NOT NULL,
  read_at TEXT
);

CREATE TABLE IF NOT EXISTS crashes (
  id TEXT PRIMARY KEY,
  error_type TEXT NOT NULL,
  stack TEXT NOT NULL,
  platform TEXT NOT NULL,
  version TEXT NOT NULL,
  first_seen TEXT NOT NULL,
  last_seen TEXT NOT NULL,
  occurrences INTEGER NOT NULL DEFAULT 1,
  read_at TEXT
);

CREATE TABLE IF NOT EXISTS crash_alerts (
  crash_id TEXT PRIMARY KEY REFERENCES crashes(id) ON DELETE CASCADE,
  sent_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS inline_actions (
  token TEXT PRIMARY KEY,
  admin_id TEXT NOT NULL,
  item_type TEXT NOT NULL,
  item_id TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS daily_activity_day_idx ON daily_activity(local_day);
CREATE INDEX IF NOT EXISTS installation_activity_day_idx ON installation_activity(last_active_day);
CREATE INDEX IF NOT EXISTS installations_platform_version_idx ON installations(platform, version);
CREATE INDEX IF NOT EXISTS installations_registered_day_idx ON installations(registered_day);
CREATE INDEX IF NOT EXISTS ad_metrics_day_provider_idx ON ad_metrics(local_day, provider);
CREATE INDEX IF NOT EXISTS feedback_created_idx ON feedback(created_at, read_at);
CREATE INDEX IF NOT EXISTS crashes_last_seen_idx ON crashes(last_seen);

INSERT OR IGNORE INTO analytics_counters (name, value)
SELECT 'registered', COUNT(*) FROM installations;
INSERT OR IGNORE INTO installation_distribution (dimension, value, count)
SELECT 'platform', platform, COUNT(*) FROM installations GROUP BY platform;
INSERT OR IGNORE INTO installation_distribution (dimension, value, count)
SELECT 'version', version, COUNT(*) FROM installations GROUP BY version;
INSERT OR IGNORE INTO installation_activity (install_id, last_active_day)
SELECT install_id, date(last_seen, '+3 hours', '+30 minutes') FROM installations;
INSERT OR IGNORE INTO installation_activity (install_id, last_active_day)
SELECT install_id, MAX(local_day) FROM daily_activity GROUP BY install_id;
INSERT OR IGNORE INTO daily_activity_counts (local_day, count)
SELECT local_day, COUNT(DISTINCT install_id) FROM daily_activity GROUP BY local_day;
