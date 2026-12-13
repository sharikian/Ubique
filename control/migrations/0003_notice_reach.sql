CREATE TABLE IF NOT EXISTS notice_views (
  notice_id TEXT NOT NULL,
  install_id TEXT NOT NULL,
  channel TEXT NOT NULL CHECK (channel IN ('popup','notification','opened')),
  seen_at TEXT NOT NULL,
  PRIMARY KEY (notice_id, install_id, channel)
);

CREATE TABLE IF NOT EXISTS telegram_panels (
  admin_id TEXT PRIMARY KEY,
  message_id INTEGER NOT NULL
);
