-- What a server's start counts so it stops reading a file whose read ends the
-- process (O638), as `root.scan_cut_reads` (migration 033) counts a scan's.
-- The fingerprint pass decodes each file's pages, and a native crash or a kill
-- for memory there ends the process before any row is stored, so without a
-- count every start reads the file again, and a server under a restart policy
-- keeps restarting.
--
-- One row per digest the pass is reading, or whose read a death has ended:
-- `fingerprints::mark_reading` writes it before the pages are read, keeping
-- `deaths`, and `fingerprints::unmark_reading` deletes it once the read ends,
-- however it ends. `path` is the file read, for the start's stderr line.
-- `reading_at` is when the read began, NULL once a start has counted it.
--
-- `deaths`: how many starts have found the row reading after an end that was
-- not a recorded clean stop (`fingerprints::count_last_end`). At
-- `schedule::CUT_READS` the start stores the digest unreadable for its build
-- and deletes the row; after a clean stop it deletes every row. A pass reads
-- a listing holding a digest with a death counted on one worker.
--
-- No row to start with: nothing has been counted. `sha256` says NOT NULL
-- because SQLite lets a primary key that is not an INTEGER hold NULL.
CREATE TABLE fingerprint_reading (
  sha256     TEXT PRIMARY KEY NOT NULL,
  path       TEXT NOT NULL,
  deaths     INTEGER NOT NULL DEFAULT 0,
  reading_at TEXT
);
