-- A series' chapter entry (PR 5 design §6): the one work per series holding
-- the loose chapters no volume holds. Found again by its series alone, as a
-- volume is by its number, so it keeps its row, and the positions and notes on
-- it, however its chapters change.
ALTER TABLE work ADD COLUMN chapter_entry INTEGER NOT NULL DEFAULT 0
  CHECK (chapter_entry IN (0, 1));
CREATE INDEX work_chapter_entry ON work (series_id) WHERE chapter_entry = 1;

-- Every file of a derived copy carries the copy's chapter reading. A rule
-- edit or a deleted sibling must not change what the held copy can do.
-- Old rows are NULL until a derive writes them; they never recorded this fact.
ALTER TABLE member ADD COLUMN copy_chapter INTEGER CHECK (copy_chapter IN (0, 1));
ALTER TABLE spare ADD COLUMN copy_chapter INTEGER CHECK (copy_chapter IN (0, 1));

-- Loose chapters can be read in their entry, so there is no decision to keep.
DELETE FROM proposal WHERE kind = 'attach-chapters';
