-- Where each text block of a reflowable EPUB starts in the book's text, as
-- little-endian u32 UTF-16 offsets (n + 1 of them for n blocks), read with the
-- count at scan so a stored place can be turned into a share of the book
-- without opening it (O132). NULL for every other format. A member's copy is
-- filled from the newest entry of the same digest at the end of a derive.
ALTER TABLE scan_entry ADD COLUMN block_starts BLOB;
ALTER TABLE member ADD COLUMN block_starts BLOB;

-- Partial, so only books are indexed. Its order is the one the derive picks a
-- digest's row by, which makes each member's lookup one seek.
CREATE INDEX scan_entry_by_block_starts
    ON scan_entry (sha256, last_seen DESC, root_id, rel_path)
    WHERE block_starts IS NOT NULL;
