-- What a server's start counts so it stops taking up a scan that kills the
-- process (O456). Such a scan clears nothing, so without a count every start
-- takes it up again, and a server under a restart policy keeps restarting.
--
-- `scan_reading_at`: when the server's scan job began to read this
-- directory's files, in a walk or in the derive; NULL while it reads none. One
-- directory at most holds it (`scan::mark_reading`), so a mark a start finds
-- names the directory whose files the last process was reading as it ended.
--
-- `scan_cut_reads`: how many starts have found it marked so, after an end
-- that was not a recorded clean stop (`scan::count_last_end`,
-- `scan::count_cut_reads`), since a scan job that read it ended
-- (`scan::end_reads`), its own scan ended (`scan::unmark_held`), Scan was
-- pressed for it (`scan::unpause`) or the server last stopped cleanly. At
-- `schedule::CUT_READS` the start pauses it, and it alone.
--
-- `scan_take_ups`: how many times the startup tick has taken up its held scan
-- (`scan_held_at`, migration 032) after an end that was not a recorded clean
-- stop, since the scan was marked or the server last stopped cleanly, none of
-- them to its end (`scan::count_take_ups`); cleared with the mark. The
-- backstop for an end no mark names, such as one in the derive's writes: at
-- `schedule::TAKE_UPS` the start pauses every directory the job held.
--
-- Both pauses are `scan::pause_taken_up`'s, a writer of `paused_at`
-- (migration 026) beside the `scan::pause` and `scan::unpause` it names.
--
-- `server_run`: one row while the server whose startup tick wrote it
-- (`scan::mark_started`) has counted the take-ups the last end left;
-- `stopped_at` is when that server stopped cleanly (`scan::record_stop`),
-- NULL until then. The next start reads it and deletes it
-- (`scan::count_last_end`): after a clean stop it counts no cut read and no
-- take-up, since a stop kills no scan, and clears both counts of every
-- directory, though no pause; with no row or no `stopped_at` it counts both,
-- as after a death. So a stop refused its write counts as a death would.
--
-- Every directory starts unmarked and at 0, a held one included: no start has
-- counted anything of it yet. No row either, so the first start counts as
-- after a death.
ALTER TABLE root ADD COLUMN scan_reading_at TEXT;
ALTER TABLE root ADD COLUMN scan_cut_reads INTEGER NOT NULL DEFAULT 0;
ALTER TABLE root ADD COLUMN scan_take_ups INTEGER NOT NULL DEFAULT 0;
CREATE TABLE server_run (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  stopped_at TEXT
);
