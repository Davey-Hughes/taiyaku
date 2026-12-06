-- The key the best copy of an edition's set keeps, on a copy shown as an
-- edition of its own (`raw-2` names `raw`, copies spec §5), so an admin's
-- panel can name every edition a Split of one takes, and offer a pick of the
-- plain key from each. NULL on every other edition, which each edition
-- already stored starts as until a derive writes it.
ALTER TABLE edition ADD COLUMN copy_of TEXT;
