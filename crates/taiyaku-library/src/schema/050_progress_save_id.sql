-- The id of the save that wrote each position, which a later save names to
-- show it knew of it.
ALTER TABLE progress ADD COLUMN save_id TEXT;
UPDATE progress SET save_id = lower(hex(randomblob(16)));
