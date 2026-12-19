-- Each account's arrangement of its libraries: named groups, and one order
-- for the groups and the libraries in no group
-- (docs/superpowers/specs/2026-12-18-library-groups-design.md). Nothing here
-- is shared between accounts.

-- The revision a save names as its base, and the highest group id the
-- account has given out, which the next new group's id is taken above. No row
-- reads as revision 0 with no id given out, so an account that has never
-- saved needs none.
CREATE TABLE library_arrangement (
  user_id       INTEGER PRIMARY KEY REFERENCES user(id) ON DELETE CASCADE,
  revision      INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0),
  last_group_id INTEGER NOT NULL CHECK (typeof(last_group_id) = 'integer' AND last_group_id >= 0)
) WITHOUT ROWID;

-- A group's id names it within its account alone, so no account can learn
-- from its own ids how many groups another has made. Within the account an id
-- is never given to a second group, not after the first is deleted either:
-- clients key a group's collapse and its page's address by id. position is
-- its place in the account's top level, a sequence it shares with the
-- libraries in no group. Names fold in ASCII case, as library names do (016).
CREATE TABLE library_group (
  user_id  INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  id       INTEGER NOT NULL CHECK (typeof(id) = 'integer' AND id > 0),
  name     TEXT NOT NULL CHECK (name <> ''),
  position INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0),
  PRIMARY KEY (user_id, id)
) WITHOUT ROWID;
CREATE UNIQUE INDEX library_group_name_folded ON library_group (user_id, name COLLATE NOCASE);

-- Where one account placed one library: in a group, at position among the
-- group's libraries, or in none (group_id NULL), at position in the top level.
-- A group is keyed by its account and its id, so a place names a group of its
-- own account and no other's.
CREATE TABLE library_place (
  user_id    INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  library_id INTEGER NOT NULL REFERENCES library(id) ON DELETE CASCADE,
  group_id   INTEGER,
  position   INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0),
  PRIMARY KEY (user_id, library_id),
  FOREIGN KEY (user_id, group_id) REFERENCES library_group (user_id, id) ON DELETE CASCADE
) WITHOUT ROWID;
CREATE INDEX library_place_by_library ON library_place (library_id);
CREATE INDEX library_place_by_group ON library_place (user_id, group_id);
