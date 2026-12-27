-- An index for each of four lookups by a column no other index leads with.
-- Without its index, each reads its whole table every time it is asked.

-- One work's alignments: the document projection, the import's replace, the
-- joins, the cascade from a deleted work, and "does this work hold one", asked
-- once per work a grid or list shows.
CREATE INDEX alignment_by_work ON alignment (work_id);

-- The work a document was imported from, looked up by its path once or twice
-- per document, and the path cleared from any other row that still claims it
-- (`import::find_by_path`, `import::clear_stale_path_claim`). Partial, so a
-- store whose works were all scanned, with no document, keeps an empty index.
CREATE INDEX work_by_sidecar_path ON work (sidecar_path)
    WHERE sidecar_path IS NOT NULL;

-- The series holding a title, asked with the title alone: once per series each
-- time proposals are raised (`proposals::raise_same_series`), and by the
-- library document's writes (`librarydoc.rs`). Ending in `series_id`, it gives
-- the lowest id first, the row those lookups keep.
CREATE INDEX series_title_by_title ON series_title (title, series_id);

-- The members at a path: where a derive looks for the row a group already sits
-- on, if its series and volume find none (`derive::held_by_path_statements`), and
-- half of what a copy set asks for the works holding its files
-- (`derive/copy_sets.rs`), which reads by digest or by path.
CREATE INDEX member_by_path ON member (path);
