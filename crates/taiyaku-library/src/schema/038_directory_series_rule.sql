-- The directory rule takes seeded rule 1's place (books with no series,
-- `docs/superpowers/specs/2026-12-02-books-with-no-series-design.md`, "The
-- rule"): a book is in the series its directory names only where that
-- directory holds several books or numbered ones, so a one-shot in a
-- directory of its own stands alone instead of being a series of one.

-- Marks the rule 1 a person edited or turned off, which stays as their own
-- rule, so the scan report and the rule list name it. Where both it and the
-- directory rule give a book a series, the later of the two decides, and a
-- drag can change which that is. A book only one of them gives a series to
-- keeps that series in either order, and the directory rule gives none to a
-- book alone in its own directory. Only this migration sets it; an editor
-- save writes a rule back by id and never touches it, and an export does not
-- carry it, since an imported rule is the importer's own.
ALTER TABLE rule ADD COLUMN kept_seed INTEGER NOT NULL DEFAULT 0 CHECK (kept_seed IN (0, 1));

-- Rule 1 as seeded is its row with every column that changes what it
-- decides as migration 3 wrote them. Its note decides nothing, and the
-- directory rule takes its place in the order below, so a rule 1 only
-- renamed or moved is still the seed.
UPDATE rule SET kept_seed = 1
 WHERE id = 1
   AND NOT (kind = 'regex' AND pattern = '^(?<series>[^/]+)/' AND match_on = 'path'
            AND enabled = 1 AND root_id IS NULL AND set_edition_key IS NULL
            AND set_kind IS NULL AND set_language IS NULL AND set_series IS NULL);

-- Where rule 1 is the seed, a drag decided which rules come before it and
-- which after, and so which of them has the last word on a series; the
-- directory rule takes its ordinal to keep that. Read before the row goes.
CREATE TEMP TABLE seed_place AS SELECT ordinal FROM rule WHERE id = 1 AND kept_seed = 0;

-- One condition, read once above: the row it leaves unmarked is the seed.
DELETE FROM rule WHERE id = 1 AND kept_seed = 0;

-- In the seed's place where it was the seed. Otherwise first, below every
-- rule left, so every later rule that gives a series wins over it, a kept
-- rule 1 included, but for O89's restored qualifier; where no rule is left,
-- where rule 1 was.
INSERT INTO rule (ordinal, kind, pattern, match_on, note)
SELECT coalesce((SELECT ordinal FROM seed_place), coalesce(min(ordinal), 2) - 1),
       'builtin-series', '', 'parent',
       'series from the directory holding the book, where it holds several books or numbered ones'
  FROM rule;

DROP TABLE seed_place;
