-- Titletree's directory layout, mangas/<source (LANG)>/<title>/<file>, read
-- wherever it sits under a root (the chapters design, §2): the title names
-- the series, every file is a chapter, LANG gives the language where no
-- other rule sets one, and thumbnails/ beside mangas/ is not read. Seeded,
-- so an admin can edit, move or turn it off. Last, so no seeded rule before
-- it, rule 4's series from a file name among them, decides a series this
-- layout names. Beside a rule at the largest ordinal it ties that rule, as
-- rules::create does: one past it would overflow into a REAL, which
-- rules::read refuses, and a tie sorts by id, so it is still last.
INSERT INTO rule (ordinal, kind, pattern, match_on, note)
SELECT CASE WHEN max(ordinal) = 9223372036854775807 THEN max(ordinal)
            ELSE coalesce(max(ordinal), 0) + 1 END,
       'builtin-titletree', '', 'path',
       'Titletree''s layout: each file under mangas/<source (LANG)>/<title>/ is a chapter of <title>, in LANG where no other rule sets a language; thumbnails/ beside mangas/ is not read'
  FROM rule;
