-- An account the server made for a visitor to a demo and deletes once it is
-- idle. A mark and not a third `role`: a visitor reads as any `user` does, so
-- every test of the role stays right for one, and the only things that ask
-- about the mark are the limits on a visitor and the sweep. The sweep deletes
-- by it, so no account has it unless it was made with it.
ALTER TABLE user ADD COLUMN visitor INTEGER NOT NULL DEFAULT 0
    CHECK (visitor IN (0, 1));

-- The highest id a visitor has had, in one row that is there once there has
-- been a visitor. SQLite gives the highest id to the next account once its row
-- is deleted, and a request let in as a visitor may still write by that id
-- after the visitor is gone, so every account made later takes one above this.
CREATE TABLE visitor_mark (
  id      INTEGER PRIMARY KEY CHECK (id = 1),
  highest INTEGER NOT NULL
);
