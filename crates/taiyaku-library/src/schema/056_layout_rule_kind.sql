-- A store may hold the layout rule (044) under a kind that is none of these
-- six, which rules::read would refuse, and the library would then be read
-- without it. Its id, place, switch and root stay as they are.
UPDATE rule SET kind = 'builtin-titletree'
 WHERE kind NOT IN ('prefix', 'regex', 'builtin-volume', 'builtin-chapter',
                    'builtin-series', 'builtin-titletree');

-- The note becomes 044's only where all of it after the layout's name, which
-- is nine characters long, is 044's text. Any other is someone's own, and
-- stays.
UPDATE rule SET note = seeded.note
  FROM (SELECT 'Titletree''s layout: each file under mangas/<source (LANG)>/<title>/ is a chapter of <title>, in LANG where no other rule sets a language; thumbnails/ beside mangas/ is not read' AS note) AS seeded
 WHERE rule.kind = 'builtin-titletree'
   AND substr(rule.note, 10) = substr(seeded.note, 10);
