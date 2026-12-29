CREATE TABLE IF NOT EXISTS route_reports (
  local_day TEXT NOT NULL,
  report_key TEXT NOT NULL,
  platform TEXT NOT NULL,
  version TEXT NOT NULL,
  totals TEXT NOT NULL,
  slots TEXT NOT NULL,
  PRIMARY KEY (local_day, report_key)
);
