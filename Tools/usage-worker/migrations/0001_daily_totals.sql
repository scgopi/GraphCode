-- Totals only. A report is added to its day's rows and then gone: no row stands for one
-- install, and there is no time finer than a UTC day.

CREATE TABLE daily_installs (
  day TEXT NOT NULL,
  version TEXT NOT NULL,
  os TEXT NOT NULL,
  channel TEXT NOT NULL,
  active INTEGER NOT NULL,
  first_this_week INTEGER NOT NULL,
  first_this_month INTEGER NOT NULL,
  creating INTEGER NOT NULL,
  PRIMARY KEY (day, version, os, channel)
) WITHOUT ROWID;

CREATE TABLE daily_loops (
  day TEXT NOT NULL,
  backend TEXT NOT NULL,
  loops INTEGER NOT NULL,
  installs INTEGER NOT NULL,
  PRIMARY KEY (day, backend)
) WITHOUT ROWID;
