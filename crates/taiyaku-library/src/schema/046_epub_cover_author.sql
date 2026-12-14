-- The resolved archive entry name of a reflowable EPUB's raster cover image,
-- and the primary author it declares (`dc:creator`), read with its count at
-- scan so `browse.rs` needs no disk I/O (O292). Held alongside `held_title`
-- while a directory is paused (O320). `mtime` stays intact: `epub-reflow`'s
-- `reader_signature` triggers `Due::Recount` without clearing `sha256`.
ALTER TABLE scan_entry ADD COLUMN cover_entry TEXT;
ALTER TABLE scan_entry ADD COLUMN held_cover_entry TEXT;
ALTER TABLE scan_entry ADD COLUMN author TEXT;
ALTER TABLE scan_entry ADD COLUMN held_author TEXT;
