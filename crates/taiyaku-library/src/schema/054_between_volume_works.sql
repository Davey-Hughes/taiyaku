-- Between-volume works (extras and chapter ranges that fall before or after a
-- series volume): the five ordering and address columns and the partial index
-- used to find a work again across derives without scanning ordinary volumes.
ALTER TABLE work ADD COLUMN between_volume REAL;
ALTER TABLE work ADD COLUMN between_side INTEGER CHECK (between_side IN (-1, 1));
ALTER TABLE work ADD COLUMN between_order REAL;
ALTER TABLE work ADD COLUMN between_extra INTEGER NOT NULL DEFAULT 0;
ALTER TABLE work ADD COLUMN between_end REAL;

CREATE INDEX work_between_address
  ON work (series_id, between_order, between_extra, between_end, entry_libraries)
  WHERE between_volume IS NOT NULL;
