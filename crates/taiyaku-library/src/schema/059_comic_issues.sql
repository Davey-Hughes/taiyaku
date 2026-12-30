-- Comic issues (the comic issues design): the rule that reads them, and what
-- the derive writes of each. The rule is seeded, so an admin can move it or
-- turn it off. It applies wherever it stands, and is last, where 044 says why
-- a rule at the largest ordinal is tied.
INSERT INTO rule (ordinal, kind, pattern, match_on, note)
SELECT CASE WHEN max(ordinal) = 9223372036854775807 THEN max(ordinal)
            ELSE coalesce(max(ordinal), 0) + 1 END,
       'builtin-issue', '', 'name',
       'Comic issues: a file such as Batman 236 is a book of its own, in its directory''s series, and the v1 of a run is no volume'
  FROM rule;

-- NULL on every work that is no issue, and on every work until a scan or a
-- rule edit derives it again. issue_label is the number as shown (24A), and
-- issue_title the title in the file's name. issue_reading is the number the
-- name opens with, where its directory is in reading order.
ALTER TABLE work ADD COLUMN issue_label TEXT;
ALTER TABLE work ADD COLUMN issue_title TEXT;
ALTER TABLE work ADD COLUMN issue_reading REAL;
-- Its place in its series' order: the title it follows on from, its place
-- among all of the series' issues, and the text under its cover.
ALTER TABLE work ADD COLUMN issue_track INTEGER;
ALTER TABLE work ADD COLUMN issue_order INTEGER;
ALTER TABLE work ADD COLUMN issue_tag TEXT;
-- What a work had as an issue, while its file is in another book: its editions as
-- JSON, with their files and what a person set on them. It has no edition then,
-- so nothing lists it, and gets them back once its file is an issue again.
ALTER TABLE work ADD COLUMN issue_put_away TEXT;
-- The name a series had while issues were read, so that what a person set on it goes
-- back to the same issues. Every series gets one in the first derive that finds no
-- issue where the last found some: the rule was turned off, or the last issue's file
-- is gone. The next full derive that finds an issue clears them all. NULL otherwise.
ALTER TABLE series ADD COLUMN issue_name TEXT;
