# Library groups PR 1 (server and contract) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Store each account's arrangement of its libraries (named groups and one order), serve it, list the library status in that order, and narrow every browse list by `?group=`, with nothing changed for an account that has saved nothing.

**Architecture:** A new `taiyaku-library` module, `arrangement`, owns three tables (migration 053) and reads an account's arrangement against the libraries `browse::status` lists, which stays in name order for OPDS. `taiyaku-serve` gains `/api/me/library-arrangement` (GET, and PUT with a revision check), puts the account's order and `arrangement` into the status body, and turns `?group=` into a `browse::Scope` that `browse`'s `narrowed` resolves as the union of `library_scope` over the group's libraries. A shared contract, `docs/contracts/library-arrangement.json`, drives the store and API tests now and the web and TaiyakuKit tests in PRs 2 and 3.

**Tech Stack:** Rust (rusqlite over bundled SQLite 3.54.1, axum, serde), JSON contract.

**Spec:** `docs/superpowers/specs/2026-12-18-library-groups-design.md` (this plan is its PR 1 only: no web, no iOS).

## Global Constraints

- Worktree `/home/davey/projects/taiyaku/.claude/worktrees/library-groups`, branch `library-groups`. Keep it current with `git rebase origin/main`, never a merge.
- **Migration number 053** (`053_library_arrangement.sql`), the next free number on main; it is renumbered at the last rebase if another migration lands first. A migration's version is its position in `MIGRATIONS`, so 053 is the 53rd entry, after main's 052. Task 1 Step 0 below, which expected 051 and 052 on main, is answered by this. On any rebase that moves main's last migration, renumber the file, its `MIGRATIONS` entry, `migrate_to_before_library_arrangement`'s slice and the O932 row together.
- **Group ids are per account** (the owner's ruling of 2026-12-19, superseding the `AUTOINCREMENT` in Task 1's migration): `library_group` is keyed by `(user_id, id)`, and a new group takes the next id above the account's `library_arrangement.last_group_id`, from 1, never reused within the account.
- Store connections come only from `Library` (`read()`, `saving()`, `conn()`), which run `Library::configure` (foreign keys on, the grant's SQL function, busy timeout). A bare `Connection::open` is for a test's pre-upgrade setup only. Test builds run SQLite at -O0: keep fixtures to a handful of rows.
- Lints: `cargo clippy --workspace --lib --bins --all-features -- -W clippy::pedantic -A clippy::too_many_lines -D warnings` and the same without `--all-features`; `cargo fmt --all --check`.
- Tests: `cargo test -p <crate> --lib <filter> -- --test-threads=8` (other sessions run heavy jobs on this machine).
- Comments say why; no dates, PR or commit numbers, or history (`scripts/check-comments.mjs`: a new comment block holds at most 8 lines of text, and each crate's comment share must stay within `scripts/comment-budget.json`). A comment may point at an O-number, a `docs/notes.md` section or the spec. Say "directory", never "folder".
- **Hand-mutation for every new test** (`docs/ci.md`, "Hand-mutation, and the two ways it lies"): back the file up with `cp`, apply the named defect with the edit tool, `grep` that it landed, watch the run rebuild and the test fail, restore from the backup, check `git status`. Each task names its mutations.
- Commit messages are plain sentences, no prefixes, no AI credit lines.
- Wire shape (the contract holds every case): an item is `{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}` or `{"kind":"library","id":15}`; GET and an accepted PUT answer `{"revision":N,"items":[…]}`; PUT takes `{"base":N,"items":[…]}`, a new group without `id`.
- Exact copy of the `text/plain` 400 bodies, one per line, with `{id}` and `{name}` filled in:

  ```text
  invalid library arrangement
  library {id} is placed more than once
  group {id} is listed more than once
  no group {id}
  a group needs a name
  a group name is at most 100 characters
  a group is already called `{name}`
  a list is narrowed by `library` or by `group`, not both
  ```

  The first answers any body serde refuses, a missing content type, a `base` below 0 and an id below 1. `no group` answers a group that is another account's or no one's. `{name}` is the earlier group's name, trimmed. The last is the browse routes'.
- A 409 answers the current arrangement, the GET body. Check order: shape (400), then the save's own rules (400), then `base` against the stored revision (409), then group ownership (400), then every placed library visible (409).
- **Visible** means listed by `browse::status(conn, access)`: granted and holding a directory. `GROUP_NAME_LIMIT` is 100 `char`s after `libraries::trim_name`; names clash under ASCII case folding only, as library names do (`016_library_names.sql`). `crate::has_no_address` does not apply: a group's address is its id.
- An account that has saved nothing sees today's status: `libraries` in `browse::status`'s order, `arrangement` every library at the top level in that order, revision 0.

## Review Focus

1. **A library with no directory** (the store deletes a library with its last directory link, migration 019's `library_emptied_by_unlink`, so the test writes that state by hand and the check is defensive): left out of the arrangement like a hidden one, and a save naming it answers 409. Test: Task 2, `a_library_with_no_directory_is_left_out_and_refused`.
2. **A library added after an account saved**: it comes last in the status, after every placed item, and the revision does not move. Test: Task 5, `a_library_added_after_a_save_comes_last`.
3. **Non-ASCII case**: `Äpfel` and `äpfel` are two names, as two library names would be; a client that pre-checks clashes with a Unicode fold would refuse what the server takes. Test: the contract's save case "names that differ only outside ASCII", Tasks 2 and 4.
4. **A group naming a library the account was never granted but reaches** (Manga's directory holds Kids'): the group narrows only to its granted libraries (overlapping-libraries ruling: grants decide what an account opens, reach decides which books). Test: Task 3, `a_group_narrows_only_to_its_granted_libraries`.
5. **An account deleted and its id reused**: the new account starts at revision 0 with no groups. Test: Task 1, `deletion_is_scoped`.

## Pre-flight: closed decisions this plan meets

- Libraries design §10, "No library ordering or icons. Libraries list by name": replaced on purpose; Task 8 adds the italic line.
- Overlapping-libraries design, PR 2 rulings: grants decide which libraries an account lists and opens, reach decides which books it sees. A group's scope is built from `library_scope` per library (grant-checked), never from reach over the group's ids (Review Focus 4).
- Loading-library design, ruling 1: a grid narrowed by `?library=` chooses its covers through the narrowed access. `series_cards` already chooses through `listed`, so a group's grid does too, with no new code.
- iOS sidebar plan (2026-12-14): `sortOrder` follows the position in the status's `libraries`, so installed iOS builds follow an arrangement without an update, as the design intends.
- Production first-paint design: the first routes are `/` and `/?library=`. The web's seed is keyed by `libraryReads(start.library)` (`web/src/documentStart.ts`) and learns `group` only in PR 2, so the group's own first page moves to PR 2 with it; until then `/?group=G` keeps today's every-library first page (Task 7 pins that).
- OPDS's libraries feed (`opds.rs`, `libraries_in`) and Configuration → Libraries (`libraries::list`) keep name order (design call 1): `browse::status` stays name-ordered and the account order is applied in `status_body` alone.
- Closed rows: none decides library order. O221 and O322 read the status's contents, not its order. The mark-read design narrows marks "under grant and `?library=` narrowing", so `?group=` reaches marks too (Task 6).

## Files

| File | Responsibility |
| --- | --- |
| `crates/taiyaku-library/src/schema/053_library_arrangement.sql` (new) | the three tables |
| `crates/taiyaku-library/src/arrangement.rs`, `arrangement/tests.rs` (new) | read and save an account's arrangement |
| `crates/taiyaku-library/src/test_support.rs` | plant the contract's fixture and a stored arrangement |
| `crates/taiyaku-library/src/browse.rs`, `browse/search.rs`, `marks.rs` | `Scope`, `GroupScope`, `group_scope` |
| `crates/taiyaku-serve/src/library_arrangement.rs`, `library_arrangement/tests.rs` (new) | the two routes and their wire types |
| `crates/taiyaku-serve/src/library_api.rs`, `library_api/marks.rs`, `routes.rs` | status order, `?group=`, route table and postures |
| `crates/taiyaku-serve/src/document/tests.rs` | pins `/?group=` to the every-library first page until PR 2 |
| `docs/contracts/library-arrangement.json` (new) | cases all three platforms load |

---
### Task 1: Migration 053, the arrangement's read side, and the contract

**Files:**
- Create: `crates/taiyaku-library/src/schema/053_library_arrangement.sql`, `crates/taiyaku-library/src/arrangement.rs`, `crates/taiyaku-library/src/arrangement/tests.rs`, `docs/contracts/library-arrangement.json`
- Modify: `crates/taiyaku-library/src/schema.rs:31` (`SCHEMA_VERSION`), `:55-106` (`MIGRATIONS`), after `:140`; `crates/taiyaku-library/src/lib.rs:11-66` (`pub mod arrangement;`); `crates/taiyaku-library/src/test_support.rs`

**Interfaces:**
- Produces (`taiyaku_library::arrangement`):
  - `pub const GROUP_NAME_LIMIT: usize = 100;`
  - `#[derive(Debug, Clone, PartialEq, Eq)] pub enum Item { Group(Group), Library(i64) }`
  - `#[derive(Debug, Clone, PartialEq, Eq)] pub struct Group { pub id: i64, pub name: String, pub libraries: Vec<i64> }`
  - `#[derive(Debug, Clone, PartialEq, Eq)] pub struct Arrangement { pub revision: i64, pub items: Vec<Item> }`
  - `#[derive(Debug, Clone, PartialEq)] pub struct ArrangedStatus { pub libraries: Vec<browse::LibraryEntry>, pub arrangement: Arrangement, pub restricted: bool }`
  - `pub fn current(conn: &Connection, access: &Access, user_id: i64) -> Result<Arrangement, String>`
  - `pub fn arranged_status(conn: &Connection, access: &Access, user_id: i64) -> Result<ArrangedStatus, String>` (takes `crate::one_snapshot` itself)
  - `pub(crate) fn group_libraries(conn: &Connection, owner: i64, group: i64) -> Result<Option<Vec<i64>>, String>`: the group's stored libraries in order, `None` unless `owner` has group `group`
- Produces (`schema`): `#[cfg(test)] pub(crate) fn migrate_to_before_library_arrangement(conn: &Connection) -> Result<(), String>`, which is `migrate_with(conn, &MIGRATIONS[..52])`
- Produces (`taiyaku_library::test_support`):
  - `pub fn plant_arrangement_contract(conn: &Connection, contract: &serde_json::Value, visible: &[i64])`: accounts 7 (`reader`) and 8 inserted with `every_library = 0`; the contract's six libraries with their ids and names, each holding one directory (root id = library id + 100, path `/lib/<id>`, linked by `test_support::link`); account 7 granted exactly `visible`; account 8's group 6 `Theirs` at position 0
  - `pub fn plant_arrangement(conn: &Connection, user_id: i64, stored: &serde_json::Value)`: a `{revision, items}` as rows, each position its index

- [ ] **Step 0: Check the migration number.** `git fetch origin && git ls-tree --name-only origin/main crates/taiyaku-library/src/schema/ | grep '\.sql$' | tail -2`. Expected: `051_…` and `052_…` listed; rebase onto origin/main. If not, stop and ask the coordinator (Global Constraints).

- [ ] **Step 1: Write the migration** at `crates/taiyaku-library/src/schema/053_library_arrangement.sql`:

```sql
-- Each account's arrangement of its libraries: named groups, and one order
-- for the groups and the libraries in no group
-- (docs/superpowers/specs/2026-12-18-library-groups-design.md). Nothing here
-- is shared between accounts.

-- The revision a save names as its base. No row reads as revision 0, so an
-- account that has never saved needs none.
CREATE TABLE library_arrangement (
  user_id  INTEGER PRIMARY KEY REFERENCES user(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL CHECK (typeof(revision) = 'integer' AND revision > 0)
) WITHOUT ROWID;

-- A group's id is never given to another group (AUTOINCREMENT): clients key a
-- group's collapse and its page's address by id. position is its place in the
-- account's top level, a sequence it shares with the libraries in no group.
-- Names fold in ASCII case, as library names do (016).
CREATE TABLE library_group (
  id       INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id  INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  name     TEXT NOT NULL CHECK (name <> ''),
  position INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0),
  UNIQUE (id, user_id)
);
CREATE UNIQUE INDEX library_group_name_folded ON library_group (user_id, name COLLATE NOCASE);

-- Where one account placed one library: in a group, at position among the
-- group's libraries, or in none (group_id NULL), at position in the top level.
-- The group's key carries the account, so a place cannot name another
-- account's group.
CREATE TABLE library_place (
  user_id    INTEGER NOT NULL REFERENCES user(id) ON DELETE CASCADE,
  library_id INTEGER NOT NULL REFERENCES library(id) ON DELETE CASCADE,
  group_id   INTEGER,
  position   INTEGER NOT NULL CHECK (typeof(position) = 'integer' AND position >= 0),
  PRIMARY KEY (user_id, library_id),
  FOREIGN KEY (group_id, user_id) REFERENCES library_group (id, user_id) ON DELETE CASCADE
) WITHOUT ROWID;
CREATE INDEX library_place_by_library ON library_place (library_id);
CREATE INDEX library_place_by_group ON library_place (group_id, user_id);
```

- [ ] **Step 2: Wire it.** Append `Migration::Sql(include_str!("schema/053_library_arrangement.sql"))` to `MIGRATIONS`, set `SCHEMA_VERSION` and the array length to 53, and add `migrate_to_before_library_arrangement` beside `migrate_to_before_reading_direction` (`schema.rs:138`).

- [ ] **Step 3: Write the contract** at `docs/contracts/library-arrangement.json`, exactly:

```json
{
  "libraries": [
    {"id": 11, "name": "Volumes"},
    {"id": 12, "name": "Raw"},
    {"id": 13, "name": "Literature"},
    {"id": 14, "name": "Light Novels"},
    {"id": 15, "name": "comics"},
    {"id": 16, "name": "Poetry"}
  ],
  "reader": 7,
  "other": {"account": 8, "group": {"id": 6, "name": "Theirs"}},
  "arrangements": [
    {
      "case": "nothing stored: every library at the top level, by name with case folded",
      "visible": [11, 12, 13, 14, 15, 16],
      "stored": null,
      "expect": {
        "revision": 0,
        "items": [{"kind":"library","id":15}, {"kind":"library","id":14}, {"kind":"library","id":13}, {"kind":"library","id":16}, {"kind":"library","id":12}, {"kind":"library","id":11}],
        "libraries": [15, 14, 13, 16, 12, 11]
      }
    },
    {
      "case": "groups kept in place, unplaced libraries at the end by name",
      "visible": [11, 12, 13, 14, 15, 16],
      "stored": {"revision": 4, "items": [{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}, {"kind":"library","id":15}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13]}]},
      "expect": {
        "revision": 4,
        "items": [{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}, {"kind":"library","id":15}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13]}, {"kind":"library","id":14}, {"kind":"library","id":16}],
        "libraries": [11, 12, 15, 13, 14, 16]
      }
    },
    {
      "case": "a hidden library is left out, wherever it was placed",
      "visible": [11, 13, 14, 15],
      "stored": {"revision": 4, "items": [{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}, {"kind":"library","id":16}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13]}]},
      "expect": {
        "revision": 4,
        "items": [{"kind":"group","id":7,"name":"Manga","libraries":[11]}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13]}, {"kind":"library","id":15}, {"kind":"library","id":14}],
        "libraries": [11, 13, 15, 14]
      }
    },
    {
      "case": "an empty group, and a group whose libraries are all hidden, are kept (the sidebars leave both out)",
      "visible": [11, 12, 13, 14, 15],
      "stored": {"revision": 2, "items": [{"kind":"group","id":9,"name":"Later","libraries":[]}, {"kind":"library","id":11}, {"kind":"group","id":10,"name":"Poems","libraries":[16]}]},
      "expect": {
        "revision": 2,
        "items": [{"kind":"group","id":9,"name":"Later","libraries":[]}, {"kind":"library","id":11}, {"kind":"group","id":10,"name":"Poems","libraries":[]}, {"kind":"library","id":15}, {"kind":"library","id":14}, {"kind":"library","id":13}, {"kind":"library","id":12}],
        "libraries": [11, 15, 14, 13, 12]
      }
    }
  ],
  "saves": {
    "visible": [11, 12, 13, 14, 15],
    "stored": {"revision": 4, "items": [{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}, {"kind":"library","id":15}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13,16]}]},
    "current": {"revision": 4, "items": [{"kind":"group","id":7,"name":"Manga","libraries":[11,12]}, {"kind":"library","id":15}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13]}, {"kind":"library","id":14}]},
    "cases": [
      {"case": "a rename with white space trimmed, a new empty group, a reorder and a move", "code": 200,
       "save": {"base": 4, "items": [{"kind":"group","id":8,"name":"\u3000Books ","libraries":[13,14]}, {"kind":"group","name":"Later","libraries":[]}, {"kind":"library","id":15}, {"kind":"group","id":7,"name":"Manga","libraries":[12,11]}]},
       "answer": {"revision": 5, "items": [{"kind":"group","id":8,"name":"Books","libraries":[13,14]}, {"kind":"group","id":9,"name":"Later","libraries":[]}, {"kind":"library","id":15}, {"kind":"group","id":7,"name":"Manga","libraries":[12,11]}]}},
      {"case": "a group left out is deleted and its libraries go to the end", "code": 200,
       "save": {"base": 4, "items": [{"kind":"library","id":12}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13]}]},
       "answer": {"revision": 5, "items": [{"kind":"library","id":12}, {"kind":"group","id":8,"name":"Ebooks","libraries":[13]}, {"kind":"library","id":15}, {"kind":"library","id":14}, {"kind":"library","id":11}]}},
      {"case": "two groups swap names", "code": 200,
       "save": {"base": 4, "items": [{"kind":"group","id":7,"name":"Ebooks","libraries":[11,12]}, {"kind":"library","id":15}, {"kind":"group","id":8,"name":"Manga","libraries":[13]}]},
       "answer": {"revision": 5, "items": [{"kind":"group","id":7,"name":"Ebooks","libraries":[11,12]}, {"kind":"library","id":15}, {"kind":"group","id":8,"name":"Manga","libraries":[13]}, {"kind":"library","id":14}]}},
      {"case": "a name of a hundred characters, and names that differ only outside ASCII", "code": 200,
       "save": {"base": 4, "items": [{"kind":"group","name":"ああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああ","libraries":[]}, {"kind":"group","name":"Äpfel","libraries":[]}, {"kind":"group","name":"äpfel","libraries":[11]}]},
       "answer": {"revision": 5, "items": [{"kind":"group","id":9,"name":"ああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああああ","libraries":[]}, {"kind":"group","id":10,"name":"Äpfel","libraries":[]}, {"kind":"group","id":11,"name":"äpfel","libraries":[11]}, {"kind":"library","id":15}, {"kind":"library","id":14}, {"kind":"library","id":13}, {"kind":"library","id":12}]}},
      {"case": "a stale base", "code": 409, "save": {"base": 3, "items": [{"kind":"library","id":11}]}, "answer": "current"},
      {"case": "a library that no longer exists", "code": 409, "save": {"base": 4, "items": [{"kind":"library","id":99}]}, "answer": "current"},
      {"case": "a library the account cannot see", "code": 409, "save": {"base": 4, "items": [{"kind":"library","id":16}]}, "answer": "current"},
      {"case": "a library placed twice", "code": 400, "save": {"base": 4, "items": [{"kind":"library","id":11}, {"kind":"group","name":"More","libraries":[11]}]}, "answer": "library 11 is placed more than once"},
      {"case": "a group listed twice", "code": 400, "save": {"base": 4, "items": [{"kind":"group","id":7,"name":"Manga","libraries":[]}, {"kind":"group","id":7,"name":"Again","libraries":[]}]}, "answer": "group 7 is listed more than once"},
      {"case": "another account's group", "code": 400, "save": {"base": 4, "items": [{"kind":"group","id":6,"name":"Theirs","libraries":[]}]}, "answer": "no group 6"},
      {"case": "a group that does not exist", "code": 400, "save": {"base": 4, "items": [{"kind":"group","id":99,"name":"Gone","libraries":[]}]}, "answer": "no group 99"},
      {"case": "a name of white space alone", "code": 400, "save": {"base": 4, "items": [{"kind":"group","name":" \t\n","libraries":[]}]}, "answer": "a group needs a name"},
      {"case": "a name over a hundred characters", "code": 400, "save": {"base": 4, "items": [{"kind":"group","name":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx","libraries":[]}]}, "answer": "a group name is at most 100 characters"},
      {"case": "names that differ only in ASCII case", "code": 400, "save": {"base": 4, "items": [{"kind":"group","name":"Manga","libraries":[]}, {"kind":"group","id":7,"name":" MANGA","libraries":[11]}]}, "answer": "a group is already called `Manga`"}
    ],
    "invalid": [
      {"base": "4", "items": []},
      {"base": 4},
      {"base": -1, "items": []},
      {"base": 4, "items": [{"kind":"shelf","id":11}]},
      {"base": 4, "items": [{"kind":"library","id":0}]},
      {"base": 4, "items": [{"kind":"group","name":"A","libraries":[-2]}]},
      {"base": 4, "items": [{"kind":"group","id":7,"libraries":[]}]},
      {"base": 4, "items": [{"kind":"library","id":11,"name":"Volumes"}]},
      {"base": 4, "items": [], "user_id": 8}
    ]
  }
}
```

(The two long names are `あ` 100 times and `x` 101 times. `"answer": "current"` means the answer is `saves.current`. Every fixture plants account 8's group 6 before account 7's groups, so a new group is numbered 9.)

- [ ] **Step 4: Add the two `test_support` helpers** (Interfaces). `plant_arrangement_contract` asserts `account::access_for(conn, 7)` is `Access::Only`, so a default of every library cannot widen the fixture.

- [ ] **Step 5: Write the failing tests** in `arrangement/tests.rs` (precedent: `reading_direction/tests.rs`):
  - `upgrade_52_and_reopen`: a file store at `migrate_to_before_library_arrangement` with accounts 7 and 8 and two libraries; `Library::open` reaches `SCHEMA_VERSION`; `current(&db.read(), &access, 7)` is revision 0 with both libraries as top-level items in name order; after `plant_arrangement` and a reopen, `current` answers what was planted.
  - `arrangements_follow_the_contract`: for each `arrangements` case, on a fresh `Library::open_in_memory()`, `plant_arrangement_contract(&conn, &contract, case.visible)` and `plant_arrangement(&conn, 7, &case.stored)` unless it is null, then:

    ```rust
    let got = arranged_status(&conn, &account::access_for(&conn, 7)?, 7)?;
    assert_eq!(got.arrangement, arrangement_of(&case["expect"]), "{}", case["case"]);
    assert_eq!(got.libraries.iter().map(|l| l.id).collect::<Vec<_>>(), ids(&case["expect"]["libraries"]), "{}", case["case"]);
    assert!(got.restricted);
    ```

    (`arrangement_of` and `ids` are test helpers reading the contract's shapes.)
  - `deletion_is_scoped`: over the second case's fixture, `DELETE FROM library WHERE id = 12` leaves group 7 holding `[11]` at revision 4; `DELETE FROM user WHERE id = 7` leaves no `library_arrangement`, `library_group` or `library_place` row of account 7 and account 8's group 6 standing; re-inserting account 7 gives `current` revision 0 and no group.
  - `a_place_cannot_name_another_accounts_group`: `INSERT INTO library_place (user_id, library_id, group_id, position) VALUES (7, 11, 6, 0)` fails with `SQLITE_CONSTRAINT_FOREIGNKEY`.

- [ ] **Step 6: Run and watch them fail.** `cargo test -p taiyaku-library --lib arrangement -- --test-threads=8`. Expected: compile errors naming `arrangement::current` and `arranged_status`.

- [ ] **Step 7: Implement the read side** in `arrangement.rs` (Interfaces). The visible libraries are `browse::status(conn, access)?.libraries`, in its order. Read the groups and the top-level places by position, merge them by position, drop every library not visible, then append each visible library no place names, in the status's order. `arranged_status`'s `libraries` are the status's entries reordered by flattening the items, a group's libraries in its place.

- [ ] **Step 8: Run and watch them pass** (Step 6's command).

- [ ] **Step 9: Hand-mutate.** Each must turn the named test red: (a) append unplaced libraries in id order → `arrangements_follow_the_contract`, case 1; (b) keep stored places of libraries not visible → case 3; (c) drop groups left empty → case 4; (d) remove `ON DELETE CASCADE` from `library_place.library_id` → `deletion_is_scoped`; (e) replace the composite foreign key with `REFERENCES library_group(id)` on `group_id` → `a_place_cannot_name_another_accounts_group`.

- [ ] **Step 10: Lint and commit.** Clippy (both commands) and fmt; `git add` the new files, `schema.rs`, `lib.rs` and `test_support.rs`; `git commit -m "Store each account's library arrangement and read it against the visible libraries"`.

### Task 2: Saving an arrangement

**Files:**
- Modify: `crates/taiyaku-library/src/arrangement.rs`, `crates/taiyaku-library/src/arrangement/tests.rs`

**Interfaces:**
- Consumes: Task 1's types, `current`, the two `test_support` helpers.
- Produces:
  - `#[derive(Debug, Clone, PartialEq, Eq)] pub enum Placed { Group { id: Option<i64>, name: String, libraries: Vec<i64> }, Library(i64) }`
  - `#[derive(Debug, Clone, PartialEq, Eq)] pub struct Save { pub base: i64, pub items: Vec<Placed> }`
  - `#[derive(Debug, Clone, PartialEq, Eq)] pub enum SaveError { Stale(Arrangement), Malformed(String), Store(String) }`
  - `pub fn save(tx: &Transaction<'_>, access: &Access, user_id: i64, save: &Save) -> Result<Arrangement, SaveError>`: answers the stored arrangement, `current` read inside `tx`; the caller commits

- [ ] **Step 1: Write the failing tests:**
  - `saves_follow_the_contract`: for each `saves.cases` entry, on a fresh store planted with `saves.visible` and `saves.stored`, build a `Save` from `case.save` (test helper `save_of`), run `save` in an IMMEDIATE transaction and commit only on `Ok`. Code 200: `Ok(arrangement_of(answer))`. Code 409: `Err(SaveError::Stale(arrangement_of(saves.current)))`. Code 400: `Err(SaveError::Malformed(answer))`. After every refusal `current(…)` equals `saves.current`. After the first accepted case no `library_place` row names library 16: a hidden library's place goes at the next save.
  - `a_library_with_no_directory_is_left_out_and_refused`: over the saves fixture, `DELETE FROM library_root WHERE library_id = 14`; `current` names no 14, and a save placing 14 answers `Stale`.

- [ ] **Step 2: Run and watch them fail** (`cargo test -p taiyaku-library --lib arrangement -- --test-threads=8`: `save` is not defined).

- [ ] **Step 3: Implement `save`.** The checks in the Global Constraints' order: the save's own rules (a library twice, a group id twice, a name empty or over the limit after `libraries::trim_name`, a name equal to an earlier one under `eq_ignore_ascii_case`); then `base` against the stored revision (0 with no row); then every named group id among `user_id`'s; then every placed library listed by `browse::status(tx, access)`. Write by deleting the account's places and groups and inserting the save's, kept groups under their own ids, so a swap of two names never meets `library_group_name_folded` half done; then upsert the revision as `base + 1`.

- [ ] **Step 4: Run and watch them pass.**

- [ ] **Step 5: Hand-mutate:** (a) skip the base check → "a stale base"; (b) skip the visibility check → "a library that no longer exists" and "a library the account cannot see"; (c) skip the duplicate-library check → "a library placed twice"; (d) skip the duplicate-group check → "a group listed twice"; (e) skip the ownership check → "another account's group" (it comes back `Store`, not `Malformed`); (f) drop the trim → the rename case; (g) count bytes in place of `char`s → the hundred-character case; (h) fold with `to_lowercase` → "names that differ only outside ASCII"; (i) update kept groups in place → "two groups swap names"; (j) take visibility from `access.grants(id)` and the library existing (reading direction's rule) → `a_library_with_no_directory_is_left_out_and_refused`.

- [ ] **Step 6: Lint and commit** (`git commit -m "Save an account's library arrangement whole, against its revision"`).

### Task 3: A group's scope in browse and marks

**Files:**
- Modify: `crates/taiyaku-library/src/browse.rs:568-640` (beside `LibraryScope` and `narrowed`), `:829-840` (`series`), `:1566-1580` (`one_series`), `:1607-1617` (`marked_works`), `:1822-1830` (`unfiled`), `:1895-1906` (`home`); `crates/taiyaku-library/src/browse/search.rs:23-40`; `crates/taiyaku-library/src/marks.rs:31-40` (`Prepared`), `:83-90` (`prepare`), `:194-230` (`resolve`); `crates/taiyaku-library/src/browse/tests.rs`

**Interfaces:**
- Consumes: `arrangement::group_libraries`.
- Produces (`taiyaku_library::browse`):
  - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum Scope { All, Library(i64), Group { owner: i64, id: i64 } }`, with `impl From<Option<i64>> for Scope` (`None` → `All`, `Some(id)` → `Library(id)`)
  - `#[derive(Debug, Clone, PartialEq)] pub struct GroupScope { pub id: i64, pub libraries: Vec<i64>, pub dirs: Vec<i64> }`, both lists ascending without repeats, with `pub fn access(&self) -> Access` (`Access::Only { roots: dirs, libraries }`)
  - `pub fn group_scope(conn: &Connection, access: &Access, owner: i64, group: i64) -> Result<Option<GroupScope>, String>`: the union of `library_scope` over the group's libraries; `None` for a group `owner` does not have, and for one where no library has a scope
  - `series`, `one_series`, `unfiled`, `home`, `search` and `marks::prepare` take `scope: impl Into<Scope>` where they took `library: Option<i64>`, so the existing callers passing `None` or `Some(id)` stay as they are; `marked_works`, `marks::resolve` and `Prepared`'s field take `Scope`
  - `narrowed(conn, access, scope: Scope)` answers `group_scope(…)?.map(|g| g.access())` for `Group`

- [ ] **Step 1: Write the failing tests** in `browse/tests.rs`:
  - `a_group_narrows_to_the_union_of_its_libraries`: from `two_root_library()`, move the raw directory to a library of its own (id 80, `Raw`) without deriving again, and give account 1 a group `[70, 80]` with `test_support::plant_arrangement`. Assert `group_scope(…)` has `libraries == [70, 80]` and both directories, and that `series(&conn, &Access::Every, 1, Scope::Group { owner: 1, id })` lists the one series once with `editions` equal to the unnarrowed card's, where `Some(70)` lists it with fewer.
  - `a_group_narrows_only_to_its_granted_libraries`: the same group through an `Access::Only` granting 70 alone: `libraries == [70]`, and the card has `Some(70)`'s editions.
  - `another_accounts_group_narrows_to_nothing`: the group belongs to account 8; with `owner: 1`, `group_scope` is `None`, `series`, `unfiled` and `search` are empty, and `one_series` is `None`.
  - `a_group_with_no_visible_library_narrows_to_nothing`: an empty group, and a group `[80]` read through a grant of 70 alone, both answer `Ok(None)`.

- [ ] **Step 2: Run and watch them fail** (`cargo test -p taiyaku-library --lib browse::tests -- --test-threads=8`).

- [ ] **Step 3: Implement** the Interfaces. Then `cargo test -p taiyaku-library --lib -- --test-threads=8` and `cargo check -p taiyaku-serve --all-targets`: every existing caller still compiles through `From<Option<i64>>`.

- [ ] **Step 4: Run and watch them pass.**

- [ ] **Step 5: Hand-mutate:** (a) build `GroupScope` from the group's first library only → `a_group_narrows_to_the_union_of_its_libraries`; (b) take the directories from `reach::of_libraries` over every library in the group, skipping `library_scope`'s grant check → `a_group_narrows_only_to_its_granted_libraries`; (c) drop the `user_id` condition in `group_libraries` → `another_accounts_group_narrows_to_nothing`; (d) answer `Some` with no directories → `a_group_with_no_visible_library_narrows_to_nothing`.

- [ ] **Step 6: Lint and commit** (`git commit -m "Narrow browse lists and marks to an account's group"`).

### Task 4: GET and PUT /api/me/library-arrangement

**Files:**
- Create: `crates/taiyaku-serve/src/library_arrangement.rs`, `crates/taiyaku-serve/src/library_arrangement/tests.rs`
- Modify: `crates/taiyaku-serve/src/lib.rs:52` (`mod library_arrangement;`); `crates/taiyaku-serve/src/routes.rs:2748-2752` (the route, after reading direction's), `:3178` (`("/api/me/library-arrangement", Filters)` after reading direction's), `:3747` (`("/api/me/library-arrangement", OWN)`); `crates/taiyaku-serve/src/auth/tests.rs:78`, `:205-225`, `:1709-1712`, after `:2072`, `:3250-3256`

**Interfaces:**
- Consumes: `arrangement::{current, save, Save, Placed, SaveError, Item}`, `test_support::{plant_arrangement_contract, plant_arrangement}`.
- Produces: `pub(crate) async fn get(State(state): State<Arc<ServeState>>, request: Request) -> Response`, `pub(crate) async fn put(State(state): State<Arc<ServeState>>, request: Request) -> Response`, and `pub(crate) fn items_json(items: &[arrangement::Item]) -> serde_json::Value` (for Task 5)

- [ ] **Step 1: Write the failing tests** in `library_arrangement/tests.rs` (precedent: `reading_direction/tests.rs`'s `send` and `contract_router`; a reader's router is `test_support::authenticating_as(build_router(state.clone()), &state.library, 7)`):
  - `arrangement_reads_follow_the_contract`: each `arrangements` case planted fresh; `GET` answers 200 with `Cache-Control: private, no-store` and the body `{"revision": expect.revision, "items": expect.items}`.
  - `arrangement_saves_follow_the_contract`: each `saves.cases` entry planted fresh; `PUT` answers `case.code`; a 200's and a 409's body equal the answer as JSON (a 409's is `saves.current`), a 400's body is the answer's text exactly; after each refusal `GET` equals `saves.current`.
  - `arrangement_shape_failures_answer_400`: each `saves.invalid` body, and a valid save sent with no content type, answers 400 `invalid library arrangement`, and `GET` is unchanged.
  - `arrangement_is_each_accounts_own`: account 7 saves a group; account 8's `GET` names none of 7's groups; 8's save naming 7's group id answers 400 `no group <id>`.
  - `a_save_from_another_device_is_not_undone`: two routers for account 7; the first saves from base 0 (200, revision 1); the second's save from base 0 answers 409 with the first's arrangement, and `GET` still answers it.
  - In `auth/tests.rs`: the path joins `every_route_refuses_an_anonymous_request`'s list; an anonymous `PUT` answers 401, beside reading direction's; a Filters proof after the status's: plant a top-level place for `two_works_one_withheld`'s withheld library (ids from `test_support::library_of_root`), then the credential's `GET` names the granted library's id and not the withheld one's, and `proven_filters.insert("/api/me/library-arrangement")`. The driven count goes from 33 to 34 and the `NoPages` count from 59 to 60.

- [ ] **Step 2: Run and watch them fail** (`cargo test -p taiyaku-serve --lib library_arrangement -- --test-threads=8`, then `auth::tests`).

- [ ] **Step 3: Implement.** The wire types mirror `reading_direction.rs`'s: an answer item enum and a save item enum, each `#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]`, the save's group `id: Option<i64>` under `#[serde(default)]`, and `#[serde(deny_unknown_fields)]` on the save. GET reads through `library_api::on_the_library`. PUT maps every `Json` rejection and a failed range check (`base >= 0`, ids `>= 1`) to the 400 copy, then on the blocking pool takes `state.library.saving()?` in `Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)`, so a second device's save waits for the first and reads its revision. `Ok`: commit, 200 JSON. `Stale`: 409 JSON. `Malformed`: 400 text. `Store`: `routes::answered_and_logged(StatusCode::INTERNAL_SERVER_ERROR, "saving the library arrangement failed", &why)`.

- [ ] **Step 4: Run and watch them pass.**

- [ ] **Step 5: Hand-mutate:** (a) answer `Stale` with 200 → `arrangement_saves_follow_the_contract`; (b) pass axum's `Json` rejection through as it is → `arrangement_shape_failures_answer_400` (422 for `"base": "4"`); (c) save under user 1 in place of `principal.user_id` → `arrangement_is_each_accounts_own`; (d) keep stored places of libraries not visible (Task 1's (b)) → the auth Filters proof.

- [ ] **Step 6: Lint and commit** (`git commit -m "Serve each account's library arrangement at /api/me/library-arrangement"`).

### Task 5: The library status in the account's order

**Files:**
- Modify: `crates/taiyaku-serve/src/library_api.rs:662-695` (`status`'s doc, `status_body`); `crates/taiyaku-library/src/browse.rs:2486-2500` (`status`'s doc comment); `crates/taiyaku-serve/src/library_api/tests.rs:2203-2252`; `crates/taiyaku-serve/src/library_arrangement/tests.rs`

**Interfaces:**
- Consumes: `arrangement::arranged_status`, `library_arrangement::items_json`.
- Produces: `status_body` answers `{"libraries": [in the account's order], "arrangement": items_json(…), "restricted": …}`; the first page's `status` (`document.rs`) follows with no change there.

- [ ] **Step 1: Write and update the tests:**
  - `the_status_lists_libraries_and_nothing_else`: the keys become `["arrangement", "libraries", "restricted"]`, and `body["arrangement"]` is `[{"kind":"library","id":shelf}, {"kind":"library","id":walked}]`.
  - `the_status_follows_the_contract` (in `library_arrangement/tests.rs`): for each `arrangements` case, `/api/library/status`'s `libraries` ids equal `expect.libraries` and its `arrangement` equals `expect.items`.
  - `a_library_added_after_a_save_comes_last`: account 7 set to every library (`account::set_every_library`) saves a group; a library added afterwards (`test_support::plant_root`) is the last entry of `libraries` and the last top-level item, and `GET`'s revision has not moved.
  - `opds_keeps_listing_libraries_by_name`: after a save that reverses the libraries, `/opds/v1.2/libraries` names them in `browse::status`'s order.

- [ ] **Step 2: Run and watch the new ones fail** (`cargo test -p taiyaku-serve --lib library_arrangement -- --test-threads=8`, then `library_api::tests`).

- [ ] **Step 3: Implement** `status_body` over `arrangement::arranged_status(conn, &principal.access, principal.user_id)`. Rewrite `browse::status`'s doc: still by name, then id; the order OPDS lists and the order the arrangement appends unplaced libraries in; the sidebar's order is `arrangement::arranged_status`'s.

- [ ] **Step 4: Run and watch them pass.**

- [ ] **Step 5: Read the status's other readers** for order: `web/src/Library.tsx:170-230` and `:335-380` (empty states, scan lines, title) and `web/src/Sidebar.tsx`. Write one line per reader for the PR body, saying what it does with the order. No web change in this PR.

- [ ] **Step 6: Hand-mutate:** (a) take `libraries` from `browse::status` in `status_body` → `the_status_follows_the_contract`; (b) make `opds.rs`'s `libraries_in` read `arranged_status` → `opds_keeps_listing_libraries_by_name`; (c) put unplaced libraries before the placed ones → `a_library_added_after_a_save_comes_last`.

- [ ] **Step 7: Lint and commit** (`git commit -m "List the library status in each account's order, with its arrangement"`).

### Task 6: ?group= on the browse routes

**Files:**
- Modify: `crates/taiyaku-serve/src/library_api.rs:263-305` (`HomeQuery`, `home`, `home_body`), `:307-352` (`GridQuery`, `series`, `grid_body`), `:366-432` (`SeriesQuery`, `one_series`), `:622-660` (`SearchQuery`, `search`); `crates/taiyaku-serve/src/library_api/marks.rs:34-56`; `crates/taiyaku-serve/src/library_api/tests.rs`

**Interfaces:**
- Consumes: `browse::Scope`.
- Produces: each of the four query structs gains `group: Option<i64>` (`HomeQuery` also serves marks); `pub(crate) fn scope_of(principal: &Principal, library: Option<i64>, group: Option<i64>) -> Result<browse::Scope, Response>`, which answers the 400 copy when both are set and `Scope::Group { owner: principal.user_id, id }` for a group; `home_body(conn, principal, scope: browse::Scope)` and `grid_body(conn, principal, scope: browse::Scope)`.

- [ ] **Step 1: Write the failing tests** over `router_over_a_library_nested_in_another()`, where the administrator first saves two groups through the PUT route, `Kids only` holding `[kids]` and `Both` holding `[kids, manga]`, and reads their ids from the answer. The two are saved one after the other (`Kids only` at base 0, then `Both` at base 1), since one account places a library only once:
  - `the_grid_narrows_to_the_group_the_query_names`: `?group=<kids only>` lists `["Kids Book"]`; `?group=<both>` lists `["Kids Book", "Manga Book"]`, Kids Book once.
  - `home_search_and_a_series_page_narrow_to_the_group`: after `put_position` on Manga Book, `/api/library/home?group=<kids only>` continues nothing and `?group=<both>` continues Manga Book; `/api/library/search?q=Book&group=<kids only>` finds Kids Book alone; Manga Book's series page with `?group=<kids only>` answers 404.
  - `marks_narrow_to_the_group`: `POST /api/library/marks?group=<kids only>` marking Manga Book's work answers 409; marking Kids Book's answers 204.
  - `a_group_and_a_library_together_are_refused`: each of the five routes with `?library=<manga>&group=<both>` answers 400 with the exact copy.
  - `another_accounts_group_narrows_to_nothing`: `manga_reader` asking for the administrator's `Both` gets an empty grid and a 404 series page.

- [ ] **Step 2: Run and watch them fail** (`cargo test -p taiyaku-serve --lib library_api::tests -- --test-threads=8`).

- [ ] **Step 3: Implement** the Interfaces. Each handler calls `scope_of` before `on_the_library`; the grid's `?root=` refusal stays first. The administrator's scan routes (`config_api.rs`, `scan_jobs.rs`) keep `?library=` alone: there it chooses what to scan, not a list.

- [ ] **Step 4: Run and watch them pass.**

- [ ] **Step 5: Hand-mutate:** (a) `series` passes `Scope::All` when a group is set → `the_grid_narrows_to_the_group_the_query_names`; (b) `home` ignores the group → `home_search_and_a_series_page_narrow_to_the_group`; (c) the marks handler drops the group → `marks_narrow_to_the_group`; (d) delete the both-set check → `a_group_and_a_library_together_are_refused`; (e) `scope_of` takes the owner from the group's row in place of the principal → `another_accounts_group_narrows_to_nothing`.

- [ ] **Step 6: Lint and commit** (`git commit -m "Narrow the browse routes and marks by ?group="`).

### Task 7: The first page keeps `/?group=` as `/` until the web reads groups

The web's first-page seed is keyed by `libraryReads(start.library)` (`web/src/documentStart.ts`) and learns `group` only in PR 2. Seeding a group's grid now would put it under the every-library addresses, where the web would keep showing it. Today `from_uri` ignores a `group` parameter, so `/?group=G` gets the every-library first page, which is what today's web draws for it. This task pins that; PR 2 replaces it with the group's own first page alongside the web that reads it.

**Files:**
- Modify: `crates/taiyaku-serve/src/document/tests.rs`

- [ ] **Step 1: Write the test** `a_group_address_gets_the_every_library_first_page`: `from_uri` of `/?group=5` is `Library { library: None, chip: LibraryChip::All }`, and the rendered seed for the nested fixture's `manga` account, with a saved group, carries `library == null` and the every-library grid.
- [ ] **Step 2: Run it** (`cargo test -p taiyaku-serve --lib document::tests -- --test-threads=8`): it passes on arrival, since it pins today's behaviour.
- [ ] **Step 3: Hand-mutate:** make `from_uri` return `None` for any query holding `group`; the test fails. Restore.
- [ ] **Step 4: Lint and commit** (`git commit -m "Keep the first page of a group's address as every library's until the web reads groups"`).

### Task 8: Docs and status

**Files:**
- Modify: `docs/guide/server.md:211-244` (a section after "Account reading direction"), `docs/contracts/README.md` (table row), `docs/superpowers/specs/2026-10-05-libraries-design.md:656`, `docs/status.md` (the O932 row after O927's, the open-items counts, and the Rust test count at `:205` and its repeat)
- Add: `docs/superpowers/specs/2026-12-18-library-groups-design.md` (untracked until now) and this plan
- Not here: `docs/guide/reading.md`'s how-to for arranging libraries comes with PR 2's editor.

- [ ] **Step 1: `docs/guide/server.md`, a section "Account library arrangement"**, stating: the GET answer and the PUT body (the Global Constraints' shapes); one place per library; unplaced libraries at the end in name order; hidden ones left out; revision 0 until the first save; the 200, 409 and 400 answers and their check order; the status's `libraries` order and its `arrangement`; and `?group=` on `/api/library/home`, `/series`, `/series/{id}`, `/search` and `/marks` (with `?library=`: 400; another account's group or an unknown one: empty lists and a 404 series page).

- [ ] **Step 2: `docs/contracts/README.md`:** a row for `library-arrangement.json`: it governs the arrangement's reads, saves and refusals, verified by Rust `crates/taiyaku-library` (`arrangement::tests`) and `crates/taiyaku-serve` (`library_arrangement::tests`).

- [ ] **Step 3: The libraries design §10:** under "No library ordering or icons", add

  `*The library groups design of 2026-12-18 has since replaced the ordering half: each account orders its libraries and puts them in groups of its own, and an account that has arranged nothing still sees them by name. Icons are still not built. See ``2026-12-18-library-groups-design.md``.*`

- [ ] **Step 4: `docs/status.md`.** O932 is this lane's claim (handoff); if O929 or another row has merged meanwhile, count from the table as it then stands. Add the row (six pipes):

  ```markdown
  | O932 | [ ] | **Each account's libraries list by name, with no groups.** The sidebar draws every library an account can see as one flat list in name order, so manga and ebook libraries mix. *PR 1 (server and contract) stores each account's arrangement (migration 053: `library_arrangement`, `library_group`, `library_place`), serves `GET` and `PUT /api/me/library-arrangement` with a revision check (409 with the current arrangement for a stale base or a library gone or hidden), lists the library status's `libraries` in the account's order beside `arrangement`, and narrows the browse routes by `?group=` (the first page reads it from PR 2). An account that has saved nothing sees what it saw before (`notes.md`, "<Task 10's section title>").* **What remains:** the web sidebar, group page and editor (PR 2), and the iOS cache, sidebar, group view and editor (PR 3). | `taiyaku-library/src/arrangement.rs`, `browse.rs` (`Scope`, `group_scope`); `taiyaku-serve/src/library_arrangement.rs`, `library_api.rs`; `docs/contracts/library-arrangement.json` | library groups design (`2026-12-18-library-groups-design.md`); opened 2026-12-18 |
  ```

  Then move the counts by one open item: the section's opening total ("Seven hundred and thirteen" today), the "— leaving …" figure after the closed list, and "What remains: the … open items" under "What comes next". Grep the bare `O932` afterwards: the row, and nothing stale.

- [ ] **Step 5: The Rust test count.** Set "Six crates, N tests" and its repeat to the total of Task 9's gate run (or `cargo nextest run --workspace --all-features --test-threads=8`), and `node scripts/status-test-count.mjs target/nextest/default/junit.xml` passes. The web figures stay: this PR adds no web test.

- [ ] **Step 6: Commit** (`git add` the four docs, the design doc and this plan; `git commit -m "Document the library arrangement and open O932"`).

### Task 9: The full gate

- [ ] **Step 1: Wait for room:** no other taiyaku gate, mutation sweep or release build running (`pgrep -a cargo`, `pgrep -x cargo-mutants`), and `/proc/loadavg`'s first figure under 32.
- [ ] **Step 2: Run it.** `mkdir -p ~/.local/state/agents/taiyaku/library-groups/scratch && NEXTEST_TEST_THREADS=8 RUST_TEST_THREADS=8 scripts/check-all.sh >| ~/.local/state/agents/taiyaku/library-groups/scratch/gate-1.log 2>&1; echo "exit $?"`, with `TAIYAKU_CORPUS` set if the lane has a corpus. Never pipe the gate itself.
- [ ] **Step 3: Read it.** The log's last line is `all green` or `all green, except NOT MEASURED: …`; quote it verbatim in the report. On a red, read the failing section; for the flaky browser classes in memory's "Browser gate: Chromium crash", rerun the whole `browser` project before suspecting the branch. Fix, commit, and rerun into `gate-2.log`.

### Task 10: A copy of a real library, main against the branch

A merge to main deploys to the live server, so this runs before the PR opens. Scratch: `~/.local/state/agents/taiyaku/library-groups/scratch/real-run/`. Source store: a fresh `taiyaku library backup` of the live server's database (the owner approved this on 2026-12-18), made inside the NAS container and copied here as `~/.local/state/agents/taiyaku/ebook-library/nas-literature-import.md`'s "Verified backup" section records (an integrity check, `0600` files in a `0700` directory, the NAS staging copy removed). Never write to the live store or its container's state. Its archive paths are the container's (`/media/...`) and do not exist here, so the comparison is of API bodies, not of pages or covers. The copies hold the owner's library: they stay in scratch, nothing from them is committed beyond the counts and differences the notes section records, and they are deleted when the PR merges, after asking.

- [ ] **Step 1: Prepare.** `sha256sum` and `stat` the source and `touch marker`; copy it to `main.db` and `branch.db`; in both, `UPDATE root SET paused_at = datetime('now')` so neither server scans at start. Build `taiyaku-cli` in release from a detached worktree of `origin/main` (its own `CARGO_TARGET_DIR`) and from the branch, and copy both binaries into scratch. Build the web once from the branch (`pnpm -C web exec vite build --outDir <scratch>/dist --emptyOutDir`). Set `local`'s password in both copies (`printf 'pw\npw\n' | <bin> library user password local --db <copy>`).
- [ ] **Step 2: Serve.** Check both ports are free (`ss -lptn 'sport = :4398'` and `:4399`). Main's binary on 127.0.0.1:4398 over `main.db`, the branch's on :4399 over `branch.db`, each with `--cache <scratch>/cache-<side> --web <scratch>/dist --insecure-cookies`, awaited with a short timeout so each moves to the background. Sign in to each with `POST /api/session` and an `origin` header.
- [ ] **Step 3: Compare an account with no arrangement.** Fetch from both and diff: `/api/library/status` (the branch's without `arrangement`, which must hold every library at the top level in `libraries`' order), `/api/library/series`, `/api/library/series?library=N` for every library, `/api/library/home`, `/api/library/search?q=<a title in the copy>`, `/opds/v1.2/libraries`, and the seed of the `/` document. Expected: identical bodies apart from `arrangement`.
- [ ] **Step 4: Arrange on the branch.** PUT two groups splitting the copy's libraries; check that the status follows, that `?group=`'s grid is the union of its libraries' grids (a series in two of them listed once), that OPDS keeps name order, and that `/?group=<id>` still seeds the every-library grid (Task 7).
- [ ] **Step 5: Clean up.** Stop both servers by PID (from `ss -lptn`, checking `/proc/<pid>/exe`) and check the ports again; the backup's digest is unchanged from Step 1.
- [ ] **Step 6: Record** a `docs/notes.md` section, "Library groups PR 1: an account with no arrangement against a copy of a real library (<date>)": the source, what was compared, what differed, and what Step 4 showed. Put its title into the O932 row and commit (`git commit -m "Record the library arrangement against a copy of a real library"`).

### Task 11: Whole-branch review

- [ ] **Step 1:** Dispatch a fresh review subagent with the whole of `git diff origin/main...HEAD`, the spec, this plan and AGENTS.md: correctness, the design's anti-goals (another account's groups, a save undoing another device's edit, a visible library missing or shown twice, editing kept to administrators), the Review Focus lines, and the comment rules. Not the `code-review` skill with no arguments: that reviews main's last commit.
- [ ] **Step 2:** Fix each finding with a test watched failing first; review the fixes too, and grep each fixed finding's shape across the branch. Rerun the gate if code changed. Report what the review found to the coordinator before any PR opens.

### Task 12: Claim check and PR body

- [ ] **Step 1: Claim check.** Every figure and name the branch adds to `docs/status.md`, `docs/notes.md`, the guide and the PR body, checked against the code or the measurement: the migration number and table names, the route paths, status codes and copy, the test names, the counts sentence and the Rust test count, and the notes section's title. Repeat after every correction, scoped to it.
- [ ] **Step 2: Draft the PR** for the coordinator, which opens it only when the coordinator says so. Title: `Store each account's library groups and order on the server`. Body, one line per paragraph: opens O932; migration 053; the two routes and the revision check; the status's order and `arrangement`; `?group=` on the browse routes and marks; the contract; Task 5's status-reader lines; the first page's `?group=` waiting for PR 2; the gate's last line; the review's findings; the notes section.
