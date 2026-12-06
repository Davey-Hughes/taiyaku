-- The digest of the first file of the copy Automatic would show, on an
-- edition whose set an admin's pick orders (copies spec §3 and §7): the
-- steps' first, or the copy the work shows while a paused copy waits on its
-- height (O320). The admin's panel names it before Automatic is chosen.
-- NULL on every other edition, where the copy shown is that one, which each
-- edition already stored starts as until a derive writes it.
ALTER TABLE edition ADD COLUMN automatic TEXT;
