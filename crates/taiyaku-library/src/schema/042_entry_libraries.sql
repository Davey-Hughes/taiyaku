-- One chapter entry per series per set of libraries reaching its directories
-- (O837's rulings, the set by the owner's ruling of 2026-12-10): an entry is
-- addressed by its series and `entry_libraries`, the ids of the libraries it
-- is keyed by, ascending, joined by `,` (`chapter_entry::address`), so each
-- set reaching a series' loose chapters has a row of its own, and each row
-- keeps its readers however its chapters change. NULL off an entry.
--
-- **The backfill is a Rust pass** (`schema/entry_libraries.rs`), run after this
-- file: each entry takes the set reaching most of its members' directories,
-- and reach (nesting, the outer directory's excludes) is Rust that SQL cannot
-- call. A chapter derive keys by another set moves to that set's entry on the
-- next derive, and a row no group stands at is found by its files.
--
-- **No foreign key**: the address names a set of libraries, which no one
-- reference can hold. A deleted library's id stays in the text, and as an id
-- is never reused (015) no group stands at that address again, so derive finds
-- the row only by its files, as after any change to the set.
ALTER TABLE work ADD COLUMN entry_libraries TEXT;

-- Not UNIQUE: two rows can stand at one address, and `derive::held_work`,
-- whose doc says how, takes the first.
DROP INDEX work_chapter_entry;
CREATE INDEX work_entry_address ON work (series_id, entry_libraries) WHERE chapter_entry = 1;
