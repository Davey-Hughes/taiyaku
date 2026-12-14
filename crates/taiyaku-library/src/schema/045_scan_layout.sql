-- A PDF's layout, read with its count at the scan so no derive opens a PDF
-- to learn it (spec §8): JSON, as `layout::Layout::to_column` writes it.
-- NULL for any entry but a counted PDF.
ALTER TABLE scan_entry ADD COLUMN layout TEXT;
-- The layout read with the held reading, held, moved and cleared where
-- held_title is, so a paused directory's derive reads the layout its works
-- were written from (O320).
ALTER TABLE scan_entry ADD COLUMN held_layout TEXT;
-- A build that read PDFs before it admitted them stored each under the PDF
-- signature with no count, which a scan reads as counted and never counts
-- again while the file stands. Freed, the first scan counts each and reads
-- its layout. A counted PDF keeps its signature: it has a count to keep.
UPDATE scan_entry SET counted_by = NULL WHERE format = 'pdf' AND pages IS NULL;
