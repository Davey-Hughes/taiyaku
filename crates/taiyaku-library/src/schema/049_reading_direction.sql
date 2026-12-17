CREATE TABLE reading_direction_global (
  user_id   INTEGER PRIMARY KEY REFERENCES user(id) ON DELETE CASCADE,
  direction TEXT NOT NULL CHECK (direction IN ('rtl', 'ltr')),
  revision  INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0)
) WITHOUT ROWID;

CREATE TABLE reading_direction_library (
  user_id   INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  target_id INTEGER NOT NULL REFERENCES library(id) ON DELETE CASCADE,
  direction TEXT CHECK (direction IN ('rtl', 'ltr')),
  revision  INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0),
  PRIMARY KEY (user_id, target_id)
) WITHOUT ROWID;
CREATE INDEX reading_direction_library_by_target ON reading_direction_library (target_id);

CREATE TABLE reading_direction_series (
  user_id   INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  target_id INTEGER NOT NULL REFERENCES series(id) ON DELETE CASCADE,
  direction TEXT CHECK (direction IN ('rtl', 'ltr')),
  revision  INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0),
  PRIMARY KEY (user_id, target_id)
) WITHOUT ROWID;
CREATE INDEX reading_direction_series_by_target ON reading_direction_series (target_id);

CREATE TABLE reading_direction_work (
  user_id   INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  target_id INTEGER NOT NULL REFERENCES work(id) ON DELETE CASCADE,
  direction TEXT CHECK (direction IN ('rtl', 'ltr')),
  revision  INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0),
  PRIMARY KEY (user_id, target_id)
) WITHOUT ROWID;
CREATE INDEX reading_direction_work_by_target ON reading_direction_work (target_id);

CREATE TABLE reading_direction_writer (
  user_id  INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  writer   TEXT NOT NULL,
  sequence INTEGER NOT NULL CHECK (typeof(sequence) = 'integer' AND sequence > 0),
  PRIMARY KEY (user_id, writer)
) WITHOUT ROWID;
