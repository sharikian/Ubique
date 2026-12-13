CREATE TABLE IF NOT EXISTS vpn_sessions (
  session_id TEXT PRIMARY KEY,
  install_id TEXT NOT NULL REFERENCES installations(install_id) ON DELETE CASCADE,
  local_day TEXT NOT NULL,
  duration_seconds INTEGER NOT NULL,
  upload_bytes INTEGER NOT NULL,
  download_bytes INTEGER NOT NULL,
  delay_ms INTEGER
);

CREATE INDEX IF NOT EXISTS vpn_sessions_day_install_idx ON vpn_sessions(local_day, install_id);
CREATE INDEX IF NOT EXISTS installations_last_seen_idx ON installations(last_seen);
