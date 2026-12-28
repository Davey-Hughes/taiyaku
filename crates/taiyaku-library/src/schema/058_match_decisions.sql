-- An admin's decision on a stored pair below the bar (the 2026-12-20 align
-- suggestions design, §13): 'accepted' counts a pair that is not split as one
-- at the bar wherever derive, a Split or the panel reads the bar; 'dismissed'
-- takes it off the open list, and derive never reads it. NULL is an open pair,
-- so every pair already stored starts open and no row is rewritten.
-- `decided_by` outlives its account as NULL, as `split_by` does, so a
-- decision stands when the admin who made it is deleted.
ALTER TABLE content_match
  ADD COLUMN decision TEXT CHECK (decision IN ('accepted', 'dismissed'));
ALTER TABLE content_match
  ADD COLUMN decided_by INTEGER REFERENCES user(id) ON DELETE SET NULL;
ALTER TABLE content_match
  ADD COLUMN decided_at TEXT;
ALTER TABLE chapter_match
  ADD COLUMN decision TEXT CHECK (decision IN ('accepted', 'dismissed'));
ALTER TABLE chapter_match
  ADD COLUMN decided_by INTEGER REFERENCES user(id) ON DELETE SET NULL;
ALTER TABLE chapter_match
  ADD COLUMN decided_at TEXT;
