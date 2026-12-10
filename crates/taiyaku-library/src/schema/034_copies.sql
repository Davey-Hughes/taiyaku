-- A copy of an edition's volume that derive did not show (spec §1): found by
-- its name, by the shown copy's bytes, or by a stored pair (`how`). A spare
-- has no member row, so nothing that reads members can serve its pages; it
-- reaches an admin's list of copies and no reader. Derive rewrites an
-- edition's spares as it rewrites its members, and a spare goes with its
-- edition. One row per path, so identical bytes under two directories are two
-- spares. Its directory and its pair may go before the next derive rewrites
-- it, so each leaves NULL behind, as `member.root_id` and `edition.joined_by`
-- do. A copy of several files, chapters or parts, is a row per file, each
-- with the pages of the copy's files before it, so a place on a later file
-- opens its page in the whole copy (§6); a copy of one file has none.
CREATE TABLE spare (
  id          INTEGER PRIMARY KEY,
  edition_id  INTEGER NOT NULL REFERENCES edition(id) ON DELETE CASCADE,
  sha256      TEXT NOT NULL,
  root_id     INTEGER REFERENCES root(id) ON DELETE SET NULL,
  path        TEXT NOT NULL,                 -- absolute, as member.path
  pages       INTEGER NOT NULL,
  how         TEXT NOT NULL CHECK (how IN ('name', 'bytes', 'content')),
  pair_id     INTEGER REFERENCES content_match(id) ON DELETE SET NULL,
  ordinal     INTEGER NOT NULL,              -- pick order among the edition's spares
  pages_before INTEGER NOT NULL DEFAULT 0 CHECK (pages_before >= 0),
  UNIQUE (edition_id, path)
);
-- A pick names a digest, so spares are found by digest as well as by edition.
CREATE INDEX spare_by_sha ON spare (sha256);
-- The admin's pick of the copy an edition shows (spec §7), by digest, so it
-- holds wherever the bytes are filed and stops applying when they change. Of
-- two picks in one set the higher id wins, so picking a digest again replaces
-- its row rather than updating it. `picked_by` outlives its account as NULL,
-- so a pick stands when the admin who made it is deleted. Derive reads these
-- and never deletes one.
CREATE TABLE copy_pick (
  id         INTEGER PRIMARY KEY,
  sha256     TEXT NOT NULL UNIQUE,
  picked_by  INTEGER REFERENCES user(id) ON DELETE SET NULL,
  picked_at  TEXT NOT NULL DEFAULT (datetime('now'))
);
-- Each file's page height, by digest, for the best copy's height step (spec
-- §3): measured once, so a rename or a second copy of the bytes costs
-- nothing. A NULL height is a file measured whose page headers read nothing,
-- which is not a file never measured: that one has no row. `sha256` says NOT
-- NULL because SQLite lets a primary key that is not an INTEGER hold NULL.
CREATE TABLE page_height (
  sha256      TEXT PRIMARY KEY NOT NULL,
  height      INTEGER,                       -- NULL: measured, and no header read
  measured_at TEXT NOT NULL DEFAULT (datetime('now'))
);
-- Which step of the best-copy order (spec §3) put an edition's shown copy
-- ahead of the next, for the admin's list of copies. Every edition already
-- stored starts NULL until a derive writes it.
ALTER TABLE edition ADD COLUMN shown_by TEXT CHECK (shown_by IN ('pick', 'height', 'pages', 'name'));
-- The last volume of a ranged book (`v01-03` ends at 3, spec §2), so a range
-- is a book of its own and never takes its first volume's work. REAL, as
-- `work.volume` is. NULL for a book of one volume, which every work already
-- stored starts as.
ALTER TABLE work ADD COLUMN volume_end REAL;
-- A lookup offers a file only files of its own shape, a single volume only
-- single volumes and a range book only the copies of its range, and a file
-- marked looked up is never looked up again. Every mark already stored is
-- from a lookup that offered a range book as its first volume, where a volume
-- could lose its votes to one and never be offered its partner. With the
-- marks forgotten the first pass looks each file up again by shape, so a
-- store from before ranges reaches the pairs a new store holds. The pairs
-- stored stay as they are, and a stored pair is never scored again.
DELETE FROM match_lookup;
-- What each lookup read beside the file's prints, which a mark alone does not
-- say: the other copies of its set taking part (`copies`, their digests in
-- order, a space between, '' for none) and a range book's first and last
-- volume (NULL for a single volume). A rule, a hand value or a rename can
-- change either, and a lookup offers a file its copies' partners and only
-- files of its shape, so the pass looks a file up again where either differs.
-- NULL `copies` says nothing, which no listing takes as standing.
ALTER TABLE match_lookup ADD COLUMN copies TEXT;
ALTER TABLE match_lookup ADD COLUMN range_start REAL;
ALTER TABLE match_lookup ADD COLUMN range_end REAL;
-- Every work already stored reads a NULL end until a derive writes it, so a
-- listing before then offers each range book as its first volume and marks
-- every file from that listing, never to look it up again by shape. The row
-- says no derive has run since this upgrade: while it stands the match pass
-- lists nothing, and the first derive to reach its end deletes it. A store
-- holding no work, as every store made new does, has no end to wait for.
CREATE TABLE derive_owed (id INTEGER PRIMARY KEY CHECK (id = 1));
INSERT INTO derive_owed (id) SELECT 1 WHERE EXISTS (SELECT 1 FROM work);
-- The per-library copies switch (spec §5): a column on `library` as
-- `match_by_content` is (028), so it reaches each library already stored and
-- each made later, but off by default where that one is on by default, so a
-- copy is a spare unless an admin makes each copy an edition of its own. The
-- CHECK keeps it 0 or 1, so SQL testing `= 1` and Rust reading any non-zero as
-- on cannot disagree about a library.
ALTER TABLE library ADD COLUMN each_copy_an_edition INTEGER NOT NULL DEFAULT 0
  CHECK (each_copy_an_edition IN (0, 1));
