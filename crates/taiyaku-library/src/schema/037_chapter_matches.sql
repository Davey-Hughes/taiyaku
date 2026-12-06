-- One row per chapter pair the match pass scored with C from
-- chapter_matches::FLOOR up (PR 5 design §3), apart from content_match, whose
-- pairs derive joins by V. A 'volume' row names a chapter and a volume file; a
-- 'same_number' row two chapters reading one number, the smaller digest
-- first. runs go from the chapter's pages to the other's (whole pages);
-- volume_first and volume_last are the volume's pages its long runs span.
-- A row counts as scored only under the versions it was scored with.
CREATE TABLE chapter_match (
  id                  INTEGER PRIMARY KEY,
  kind                TEXT NOT NULL CHECK (kind IN ('volume', 'same_number')),
  chapter             TEXT NOT NULL,
  other               TEXT NOT NULL,
  c                   REAL NOT NULL,
  long_paired         INTEGER NOT NULL,
  span                INTEGER NOT NULL,   -- slots of C's longer side the long runs span
  chapter_slots       INTEGER NOT NULL,
  other_slots         INTEGER NOT NULL,
  chapter_pages       INTEGER NOT NULL,
  other_pages         INTEGER NOT NULL,
  floor               REAL,               -- the calibration floor, where accepted
  runs                TEXT NOT NULL,      -- JSON [[chapter_start, chapter_end, other_start, other_end], ...]
  volume_first        INTEGER,
  volume_last         INTEGER,
  fingerprint_version INTEGER NOT NULL,
  scorer_version      INTEGER NOT NULL,
  scored_at           TEXT NOT NULL DEFAULT (datetime('now')),
  CHECK (kind = 'volume' OR (chapter < other AND volume_first IS NULL)),
  CHECK ((volume_first IS NULL) = (volume_last IS NULL)),
  UNIQUE (chapter, other)
);
CREATE INDEX chapter_match_by_other ON chapter_match (other);
-- Each chapter the match pass has looked up, with what the lookup read: the
-- name's reading its candidates of one number came from, a digest of the
-- volume files sharing a library with it, and the versions. sha256 says NOT
-- NULL because SQLite lets a primary key that is not an INTEGER hold NULL.
CREATE TABLE chapter_lookup (
  sha256              TEXT PRIMARY KEY NOT NULL,
  reading             TEXT,
  volumes             TEXT NOT NULL,
  fingerprint_version INTEGER NOT NULL,
  scorer_version      INTEGER NOT NULL,
  looked_at           TEXT NOT NULL DEFAULT (datetime('now'))
);
