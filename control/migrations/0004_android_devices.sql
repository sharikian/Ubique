CREATE TABLE IF NOT EXISTS android_devices (
  install_id TEXT PRIMARY KEY REFERENCES installations(install_id) ON DELETE CASCADE,
  manufacturer TEXT NOT NULL,
  model TEXT NOT NULL,
  android_release TEXT NOT NULL,
  sdk INTEGER NOT NULL
);
