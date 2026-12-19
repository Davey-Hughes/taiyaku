-- Split state on chapter_match, mirroring content_match (030_content_matches.sql).
ALTER TABLE chapter_match
  ADD COLUMN state TEXT NOT NULL DEFAULT 'scored' CHECK (state IN ('scored', 'split'));
ALTER TABLE chapter_match
  ADD COLUMN split_by INTEGER REFERENCES user(id) ON DELETE SET NULL;
ALTER TABLE chapter_match
  ADD COLUMN split_at TEXT;
ALTER TABLE chapter_match
  ADD COLUMN split_group INTEGER;

-- Hand placements ("Put in a volume"), keyed by chapter digest so renames and
-- moves keep the placement and dormant rows survive temporary volume absence.
-- `series_title` holds `series.sort_title` (the key `derive::reconcile_series`
-- and `GroupKey` match on).
CREATE TABLE chapter_placement (
  chapter_sha256 TEXT PRIMARY KEY NOT NULL,
  series_title   TEXT NOT NULL,
  volume         REAL NOT NULL,
  placed_by      INTEGER REFERENCES user(id) ON DELETE SET NULL,
  placed_at      TEXT NOT NULL DEFAULT (datetime('now'))
);
