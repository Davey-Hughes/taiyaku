//! Absorbing a superseded work into the work its material moved to, and
//! moving one edition's reader state onto another work ([`move_edition`]).
//!
//! **It deletes a `work` row**, which is why it is a module rather than a
//! function inside `derive`. The safety argument is an ordering argument and it
//! should be readable in one place: the reader rows move first, in one
//! transaction, and the delete is the last statement. Reversed, `work`'s
//! `ON DELETE CASCADE` takes a reader's position, their notes and the library's
//! ground truth with it.
//!
//! **Eleven foreign keys name `work(id)` and every one of them cascades** —
//! `alignment`, `collection_item`, `credit`, `edition`, `migrated_document`,
//! `note`, `progress`, `truth_box`, `truth_member`, `truth_page` and
//! `work_tag`. Four more follow transitively: `member` and `page_flag` through
//! `edition`, `run` through `alignment`, and `work_fts` via the `work_ad AFTER
//! DELETE` trigger in `001_initial.sql`. Three of those tables hold a reader's
//! own state and are moved by [`absorb`], and so is `alignment` (O76), with
//! `run` beneath it, wherever it can be placed exactly — [`plan_alignments`]
//! says which it leaves, and which of those it counts as
//! [`Moved::uncarried_alignments`]; the rest are counted as
//! [`Moved::discarded`], because a delete this wide must not be able to happen
//! quietly.
//!
//! **A slot moves as the page and half it names, never as its number** — O121.
//! A slot is an index into the slots an edition's spread flags and its work's
//! reading direction build, and a twin a scan has just built may hold other
//! flags, so past a spread the same number names a different page there.
//! [`plan_slots`] decides where every slot-addressed row stands before
//! anything is written.
//!
//! **The guarantee is per row, not per table.** Moving `progress`, `note`,
//! `truth_page` and `truth_member` is not the same as moving *every* row in
//! them: all four `edition` columns are plain `TEXT` with no foreign key to
//! `edition(key)`. A row on a key the superseded work has no edition for is on
//! no edition the mapping names, and the delete would take it — which is why
//! [`absorb`] looks for exactly that shape: the row goes where the file it
//! names goes, or it is carried over under its own key, or the fold is refused
//! where the target has an edition of that key. See [`stranded`].
//!
//! **What this module is *not* asked to decide.** Which work is superseded
//! and which absorbed it is `derive::superseded`'s answer, reached from
//! member digests, paths and roots. [`absorb`] is handed that pair and asks
//! six questions of its own — which edition of the target holds each edition
//! of the superseded work's archives; whether anything the reader owns is on
//! a key only the target has an edition of; whether every row addressed by
//! slot — the folded work's and the surviving work's own alike — can name the
//! same page and half afterwards, and whether the flags it would write would
//! change the pages an alignment the surviving work holds pairs; whether one
//! reader holds one note id on both works with two copies that differ; whether the ground truth meeting on a
//! mapped edition was drawn against the same archives on the two sides; and
//! whether the two works hold different hand-set titles, volumes or series —
//! and refuses the whole fold when the answer to any of them is wrong. Two
//! copies of one note id that agree in every column a reader can see are not
//! a wrong answer: they are one note, and the superseded work's copy is
//! dropped (O78).
//!
//! **A refusal is recoverable, a delete is not, and an `Err` is neither.** A
//! refused fold leaves a volume visibly duplicated, which an operator can see
//! and act on. A destroyed note has no file on disk behind it. And an `Err`
//! travels through `derive`'s `?` and kills the whole derive — every later
//! pair unfolded, `series_holding_no_work` and `proposals::raise` never reached —
//! which is the "worse than folding nothing" this module's [`Outcome`] exists
//! to avoid. Every state named above is therefore read for and refused rather
//! than met as a constraint failure mid-write.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::Connection;
use taiyaku_core::{
    Alignment, Direction, Edition, Half, MemberPage, Sidecar, Slot, SlotOf, Source,
};

use crate::EndObservation;
use crate::derive::spreads::{page_pairs, slot_pairs};
use crate::follow::{Carried, How, Onto, Row, Waiting, Why, follow, follow_rekeyed};
use crate::state::{AtColumns, at_from_columns, resolve_note, resolve_position};

/// What one absorption moved.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Moved {
    /// Rows this fold wrote onto `into_work`'s `progress`.
    ///
    /// **Writes, not survivors, and the difference is reachable.**
    /// [`edition_map`] is non-injective, so two editions of `from_work` can
    /// upsert the same `(user_id, into_key)` row inside one fold: the first
    /// `execute` inserts, the second updates, and both are counted here while
    /// one row exists at the end. The number that is exact about what the
    /// reader is left holding is [`Self::lost_positions`], which is taken
    /// over the whole fold for precisely that reason. This one says how many
    /// times the fold wrote.
    pub positions: usize,
    /// Rows this fold moved off `from_work` onto `into_work`'s `note`.
    ///
    /// **Rows moved, and nothing else.** A source copy [`absorb`] dropped
    /// because the target already held the identical note is not in here;
    /// it is [`Self::dropped_notes`].
    pub notes: usize,
    /// Source notes this fold deleted because the target already held the
    /// same note under the same id, for the same reader.
    ///
    /// **"The same" is every column** but the two a fold rewrites: `body`,
    /// `slot`, the four region columns, `color`, `created` and `updated` equal,
    /// and the target's `edition` exactly the key the source's edition maps
    /// to. See [`shared_note_ids`], which is the only thing that decides it.
    /// Two rows that agree on all of that are one fact written twice, and the
    /// target's row is what the reader keeps. Counted apart from
    /// [`Self::notes`] because a reader who counts their notes after the
    /// fold finds these copies gone, not moved.
    pub dropped_notes: usize,
    pub truth_pages: usize,
    /// Truth pages the target already held, kept as the target's.
    ///
    /// **The unit is a page, not a box, and the difference can be large.** A
    /// target page carrying one box against a source page carrying forty
    /// reads `1` here: this counts labellings declined, not regions lost. A
    /// per-box number would be the size of the loss, and is not what this is
    /// — a box count would need its own query per page and would say nothing
    /// about how many pages a person has to go and look at, which is the
    /// question the count is for. `truth_pages` above is the same unit, so
    /// the two are comparable.
    pub collisions: usize,
    /// Stamp aliases written onto `into_work`. A source row for an old digest
    /// and occurrence the target already forwards is dropped, the target's kept.
    pub aliases: usize,
    /// Reading positions that existed before this fold and do not exist
    /// after it — the source's, the target's, or both.
    ///
    /// **A whole-fold identity, not a per-edition subtraction.** `offered -
    /// landed` per edition, taken off SQLite's `changes`, could only see a
    /// losing row that was *skipped*. [`edition_map`] is explicitly
    /// non-injective, so two editions of `from_work` can upsert the same
    /// `(user_id, into_key)` row: in `BTreeMap` key order, when the
    /// later-sorting key carries the newer reading the first `execute` inserts
    /// and the second *updates*, both report `changes = 1`, both count as
    /// landed, one row survives and one reading position is destroyed and
    /// reported as moved.
    ///
    /// The number is taken over the fold as a whole: `offered + held - after`,
    /// where `offered` is the `progress` rows on `from_work` read before the
    /// move loop, `held` the rows on `into_work` read before it, and `after`
    /// the rows on `into_work` read when the loop is done. Every remaining
    /// source row is destroyed by the final `DELETE`, so what exists after the
    /// fold is exactly `after`, and the difference is every position that
    /// stopped existing. It cannot miss a case, and it does not depend on which
    /// edition key sorts first or on which side won.
    ///
    /// **It covers a pre-existing target row overwritten by an incoming one.**
    /// Where the source's row is the newer, the `DO UPDATE` replaces the
    /// target's slot, `completed_at` and `read_count` entire; that reading is
    /// as gone as a declined one, and counting the write in [`Self::positions`]
    /// says nothing about it.
    ///
    /// **Rows on unmapped keys cancel rather than distort.** [`absorb`]
    /// carries or refuses any `from_work` reader row on a key the map does not
    /// hold, so `offered` is exactly what the loop is about to carry; and a
    /// grandfathered `into_work` row on a key no `into_key` names is untouched
    /// by every statement below, so it is in `held` and in `after` both.
    ///
    /// "The newer position wins": a slot number is not mergeable and the later
    /// reading is the one somebody is in the middle of. What this number exists
    /// for is that the loss is never silent.
    pub lost_positions: usize,
    /// Rows the final `DELETE` took that this fold did not move — see
    /// [`DISCARDED`], which enumerates them.
    pub discarded: usize,
    /// Alignments of `from_work` this fold did not carry onto `into_work`
    /// and that nothing on `into_work` stands in for — see
    /// [`plan_alignments`] for the five ways that happens.
    ///
    /// **Not every alignment left behind.** One whose pair the target already
    /// aligns, and which holds no hand-corrected run, is not counted: the
    /// target's own edge answers the same question. Nor is a solver's edge
    /// between two editions the fold makes one. What is counted is an edge
    /// the surviving work no longer has an answer for, or a person's
    /// correction it did not keep.
    pub uncarried_alignments: usize,
    /// Work-level hand values — a title, a volume, a series — that only
    /// `from_work` held and this fold wrote onto `into_work`, between zero
    /// and three; zero where a chapter entry folds into a volume's work, as
    /// the entry's values name the entry, not the volume.
    ///
    /// **Carried, not counted in [`Self::discarded`].** These are a person's
    /// answer about the work itself, and the target is that work, so a value
    /// the target lacks has one place to go. Where both hold one and they
    /// differ, [`absorb`] refuses: choosing one person's answer is not its to do.
    pub hand_carried: usize,
    /// Custom cover digests superseded because the surviving target kept its own cover.
    pub superseded_custom_covers: Vec<String>,
}

/// What [`absorb`] did.
///
/// **A refusal is an outcome, not an error**, and the distinction is the
/// whole reason this type exists rather than a bare `Result<Moved, String>`.
/// A fold that cannot be mapped must leave the work standing and let the scan
/// carry on — a scan that died because one work of thousands could not be
/// folded is worse than a scan that folds nothing — while a SQLite failure
/// really is an error and travels as one. Collapsing the two would make
/// `derive` choose between aborting on the harmless case and swallowing the
/// harmful one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// The reader's rows moved and the superseded work is gone.
    Folded(Moved),
    /// Nothing moved, nothing was deleted, and this is why.
    Refused(String),
    /// The entry's editions can retire, but the work must keep its positions:
    /// an entry emptying into a volume refuses this way where mapped positions
    /// would collide, keeping its progress after its editions retire.
    EntryProgressConflict(String),
}

/// Every class of row that hangs off a superseded work, that [`absorb`] does
/// not move, and that the final `DELETE` takes — as the table and a predicate,
/// `?1` the work and `?2` NULL, or the edition key [`move_edition`] deletes.
///
/// **`alignment`, `run` and a `spread` page flag are not in it (O76).** They
/// are carried — see [`plan_slots`] — because the fold is between editions
/// holding the same archives, which is the one case where their meaning can be
/// kept exactly. What cannot be kept exactly is refused or counted there, never
/// here: an alignment left behind is [`Moved::uncarried_alignments`], and a
/// spread flag is either written onto the twin that held none, identical to the
/// twin's own, or a different measurement of the same bytes, where the twin's
/// own stands and every row that depended on the source's has already been
/// placed exactly, refused over or counted.
///
/// **Counted rather than moved, and that is a decision.** Each of these is the
/// library's *description* of the material rather than a reader's state, and
/// each would need its own merge rule against what the target already holds:
/// `credit` has no unique constraint, so a move duplicates a credit rather than
/// reconciling it; `collection_item`'s `(collection_id, ordinal)`
/// key collides whenever the target sits in the same reading list;
/// `edition.label`, `language` and `kind` would overwrite what this very derive
/// just wrote onto the target's edition, and the next derive would write it
/// back — a flip-flop, not a migration. Choosing merge rules with no evidence,
/// inside a function that deletes a work, is more risk than the loss it
/// avoids, and every one of these is visible on screen and re-doable by hand
/// where a reading position is not.
///
/// So they get a number instead, for [`crate::derive::DeriveReport`]'s own
/// reason: a silent loss is indistinguishable from no loss at all. Moving any
/// of them is a later item with a real fold in front of it, not a guess made
/// here.
///
/// **`edition` and `member` rows are absent deliberately.** Those are the
/// duplication O73 is about — the same archives classified twice — so
/// removing them is the fold succeeding, not a cost of it. What is counted
/// from them is only what a person put there by hand: a label that is no
/// longer the key, a language or kind, a chapter number no scan wrote.
const DISCARDED: [(&str, &str); 6] = [
    // **One entry, not one per column**, because `credit`'s `work_id` and
    // `edition_id` are separately nullable and a row setting both would be
    // counted twice by two entries. Nothing writes `work_id` today —
    // `import::replace_editions` and `librarydoc::apply` are the only two
    // writers and both name `edition_id` alone — but the schema permits it,
    // and a count that over-reports is as untrustworthy as one that
    // under-reports.
    (
        "credit",
        "(?2 IS NULL AND work_id = ?1)
           OR edition_id IN (SELECT id FROM edition
                              WHERE work_id = ?1 AND (?2 IS NULL OR key = ?2))",
    ),
    ("work_tag", "?2 IS NULL AND work_id = ?1"),
    ("collection_item", "?2 IS NULL AND work_id = ?1"),
    // A credit flag only: a spread flag is a measurement of the bytes, and
    // [`plan_slots`] carries it — see this list's own doc.
    (
        "page_flag",
        "kind = 'credit' AND edition_id IN (SELECT id FROM edition
                                              WHERE work_id = ?1 AND (?2 IS NULL OR key = ?2))",
    ),
    // A chapter number the scanner derived is re-derived onto the target by
    // `derive::write_chapters` from the same filename; one a person entered is
    // one no re-derive could recover. Only the second is a loss, so only the
    // second is counted — matched by `chapter_source` rather than by the number
    // being present, which is the same test `write_chapters` clears by.
    (
        "member",
        "chapter_declared IS NOT NULL AND chapter_source IS NOT 'filename'
           AND edition_id IN (SELECT id FROM edition
                               WHERE work_id = ?1 AND (?2 IS NULL OR key = ?2))",
    ),
    // `derive::write_work` puts `key.clone()` in the label of every edition a
    // scan builds and `import::replace_editions` restores whatever was there
    // over it, so a label differing from the key is a person's — the
    // `Japanese edition` that comment is about. `language` and `kind` are NULL
    // unless a rule or a `<stem>.library.json` set them.
    (
        "edition",
        "work_id = ?1 AND (?2 IS NULL OR key = ?2)
           AND (label IS NOT key OR language IS NOT NULL OR kind IS NOT NULL)",
    ),
];

/// Which edition of `into_work` holds the same archives as each edition of
/// `from_work`.
///
/// **By member digest, not by the rule that caused the fold.** A twin is the
/// same bytes, so page indices and box coordinates transfer one for one; an
/// edition holding them as spares shows another copy on those pages. *Slots
/// do not: a slot indexes the slots an edition's spread flags and reading
/// direction build, so a slot past a spread names another page on a twin
/// holding other flags, as one a scan has just built may; [`plan_slots`]
/// places each.* Reading `set_edition_key` off the rule instead would tie
/// this to *why* the material moved and would guess where no rule exists;
/// digests hold for any later feature that moves material between works.
///
/// **The list, in `ordinal` order, not the set.** Member order is page order,
/// so two editions holding the same archives in a different order are two
/// different renditions and every slot would land on the wrong page.
///
/// An edition with no counterpart is absent from the map, and [`absorb`]
/// refuses the whole fold rather than move half of it. An edition with no
/// members at all is absent too — the read below is a join — which is the
/// same refusal reached from the other side, and the safe one: nothing hangs
/// off such an edition but the metadata [`DISCARDED`] counts.
///
/// **The map is not required to be injective**, and does not try to be: two
/// editions of `from_work` holding identical archives both map onto the one
/// edition of `into_work` that holds them. Two renditions of the same bytes
/// are the same pages, so both sets of rows land where they mean the same
/// thing, and the ordinary rules then apply — the newer position wins, the
/// notes all move, the first labelling of a page keeps it and the second is
/// counted as a collision.
///
/// A `BTreeMap` rather than a `HashMap` so [`absorb`]'s loop runs the same
/// statements in the same order on every run, for `derive::superseded`'s own
/// stated reason.
#[expect(
    clippy::similar_names,
    reason = "spares and spared are the domain's word for spare copies, in two forms"
)]
fn edition_map(conn: &Connection, from_work: i64, into_work: i64) -> Result<Mapped, String> {
    let source = digests_by_edition(conn, from_work)?;
    let target = digests_by_edition(conn, into_work)?;
    let spared = spares_by_edition(conn, into_work)?;
    let entries = is_entry(conn, from_work)? && is_entry(conn, into_work)?;
    let (from_members, into_members) = if entries {
        (
            members_by_edition(conn, from_work)?,
            members_by_edition(conn, into_work)?,
        )
    } else {
        (BTreeMap::new(), BTreeMap::new())
    };
    let mut map = BTreeMap::new();
    let mut onto_spares = BTreeSet::new();
    let mut renumbered = BTreeSet::new();
    for (key, digests) in source {
        if let Some((their_key, _)) = target.iter().find(|(_, theirs)| *theirs == digests) {
            map.insert(key, their_key.clone());
        } else if let Some(their_key) = target.iter().find_map(|(their_key, members)| {
            let spares = spared.get(their_key)?;
            let held = |digest: &String| members.contains(digest) || spares.contains(digest);
            let spared = |digest: &String| spares.contains(digest) && !members.contains(digest);
            (digests.iter().all(held) && digests.iter().any(spared)).then_some(their_key)
        }) {
            // Its spread flags measured pages the twin does not show as it
            // did, so [`plan_slots`] carries none of them onto the twin's.
            map.insert(key.clone(), their_key.clone());
            onto_spares.insert(key);
        } else if let Some(members) = from_members.get(&key) {
            let superset = into_members
                .get_key_value(&key)
                .into_iter()
                .chain(&into_members)
                .find(|(_, theirs)| holds_every(theirs, members));
            if let Some((their_key, _)) = superset {
                map.insert(key.clone(), their_key.clone());
                renumbered.insert(key);
            }
        }
    }
    Ok(Mapped {
        map,
        onto_spares,
        renumbered,
    })
}

/// What [`edition_map`] answers: each edition of `from_work` mapped onto one
/// of `into_work`, with the keys mapped onto an edition holding its files as
/// spares, and those mapped onto an entry's superset. Only a chapter entry
/// maps onto a superset, where no twin stands: a rule giving every chapter of
/// one series to another puts them beside that series' own chapters, and the
/// entry keeps its readers however its chapters change, so its rows are placed
/// member by member ([`renumbered`]). A volume's fold keeps to twins: a volume
/// that gained a file is another rendition, not the same one.
struct Mapped {
    map: BTreeMap<String, String>,
    onto_spares: BTreeSet<String>,
    renumbered: BTreeSet<String>,
}

/// Whether `work_id` is a series' chapter entry.
fn is_entry(conn: &Connection, work_id: i64) -> Result<bool, String> {
    conn.query_row(
        "SELECT chapter_entry FROM work WHERE id = ?1",
        [work_id],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading whether work {work_id} is a chapter entry: {e}"))
}

/// One work's editions as `(digest, pages)` per member in `ordinal` order,
/// by key.
fn members_by_edition(
    conn: &Connection,
    work_id: i64,
) -> Result<BTreeMap<String, Vec<(String, u32)>>, String> {
    let rows: Vec<(String, String, u32)> = conn
        .prepare(
            "SELECT edition.key, member.sha256, member.pages
               FROM edition JOIN member ON member.edition_id = edition.id
              WHERE edition.work_id = ?1
              ORDER BY edition.key, member.ordinal",
        )
        .and_then(|mut statement| {
            statement
                .query_map([work_id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the members of work {work_id}: {e}"))?;
    let mut by_key: BTreeMap<String, Vec<(String, u32)>> = BTreeMap::new();
    for (key, sha256, pages) in rows {
        by_key.entry(key).or_default().push((sha256, pages));
    }
    Ok(by_key)
}

/// Whether `theirs` holds each of `ours`: the nth copy of a digest in
/// `ours` as the nth in `theirs`, at the same page count, so every page of
/// it has one page to stand on there ([`renumbered`]).
fn holds_every(theirs: &[(String, u32)], ours: &[(String, u32)]) -> bool {
    ours.iter().enumerate().all(|(at, (sha256, pages))| {
        let nth = ours[..at]
            .iter()
            .filter(|(other, _)| other == sha256)
            .count();
        theirs
            .iter()
            .filter(|(other, _)| other == sha256)
            .nth(nth)
            .is_some_and(|(_, theirs)| theirs == pages)
    })
}

/// `edition`'s slots numbered in `twin`'s pages, member by member: each
/// names the page of the member it shows, by the member's digest, its copy
/// and the page within it, as a reader's row does (`state`'s O244), so the
/// slot finds that page in `twin` whatever stands around it there. `None`
/// for a page `twin` does not hold, which [`edition_map`] maps nothing
/// onto.
fn renumbered(edition: &Edition, twin: &Edition, reading: Direction) -> Vec<Option<Slot>> {
    edition
        .slots(reading)
        .into_iter()
        .map(|slot| {
            let (position, page) = edition.locate(slot.page)?;
            let member = &edition.members[position];
            let nth = edition.members[..position]
                .iter()
                .filter(|other| other.sha256 == member.sha256)
                .count();
            let mut first = 0u32;
            let mut seen = 0usize;
            for theirs in &twin.members {
                if theirs.sha256 == member.sha256 {
                    if seen == nth {
                        return (page < theirs.pages).then_some(Slot {
                            page: first + page,
                            half: slot.half,
                        });
                    }
                    seen += 1;
                }
                first += theirs.pages;
            }
            None
        })
        .collect()
}

/// One work's editions with the digests each holds as spares found by name or
/// by bytes, in key order. [`edition_map`] maps an edition with no twin onto
/// one holding each of its files as a member or so, one at least a spare: the
/// edition showing that volume now is where its readers' rows mean it (copies
/// spec §1), as `derive::superseded` counts such a spare as a member. Never
/// one holding none as a spare, which O243 leaves standing, nor one found by
/// content, whose readers' rows stay on the old work (§4).
fn spares_by_edition(
    conn: &Connection,
    work_id: i64,
) -> Result<BTreeMap<String, BTreeSet<String>>, String> {
    let rows: Vec<(String, String)> = conn
        .prepare(
            "SELECT edition.key, spare.sha256
               FROM edition JOIN spare ON spare.edition_id = edition.id
              WHERE edition.work_id = ?1 AND spare.how IN ('name', 'bytes')",
        )
        .and_then(|mut statement| {
            statement
                .query_map([work_id], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the spares of work {work_id}: {e}"))?;
    let mut by_key: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for (key, sha256) in rows {
        by_key.entry(key).or_default().insert(sha256);
    }
    Ok(by_key)
}

/// One work's editions as `(key, digests in ordinal order)`, in key order.
///
/// Grouped by consecutive key, which the `ORDER BY` is what makes correct:
/// `edition` is `UNIQUE (work_id, key)`, so one work's rows for a key are one
/// contiguous run.
fn digests_by_edition(
    conn: &Connection,
    work_id: i64,
) -> Result<Vec<(String, Vec<String>)>, String> {
    let mut statement = conn
        .prepare(
            "SELECT edition.key, member.sha256
               FROM edition JOIN member ON member.edition_id = edition.id
              WHERE edition.work_id = ?1
              ORDER BY edition.key, member.ordinal",
        )
        .map_err(|e| format!("preparing the edition read: {e}"))?;
    let rows = statement
        .query_map([work_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(|e| format!("reading editions of work {work_id}: {e}"))?;
    let mut grouped: Vec<(String, Vec<String>)> = Vec::new();
    for row in rows {
        let (key, sha256) = row.map_err(|e| format!("reading an edition row: {e}"))?;
        match grouped.last_mut() {
            Some((held, digests)) if *held == key => digests.push(sha256),
            _ => grouped.push((key, vec![sha256])),
        }
    }
    Ok(grouped)
}

/// Every edition key on a work, mapped or not.
///
/// Read separately from [`digests_by_edition`], which joins `member` and so
/// cannot see an edition holding none — the one shape whose absence from the
/// map would otherwise read as "mapped".
fn edition_keys(conn: &Connection, work_id: i64) -> Result<Vec<String>, String> {
    conn.prepare("SELECT key FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut statement| {
            statement
                .query_map([work_id], |row| row.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<String>>>()
        })
        .map_err(|e| format!("reading the edition keys of work {work_id}: {e}"))
}

/// Every table holding a reader's own state keyed by `(work_id, edition)`,
/// where `edition` is the plain `TEXT` this module has to check by hand.
///
/// **None of these four columns has a foreign key to `edition(key)`**, so
/// SQLite will not stop a row naming a key its work does not hold, and nothing
/// else does either.
///
/// `truth_box` is absent because it cannot be stranded on its own:
/// `truth_box`'s composite foreign key names
/// `truth_page (work_id, edition, page)`, so a box exists only under a page
/// row on the same key, and checking the page finds it. Counting both would
/// report one stranded labelling twice.
const READER_TABLES: [&str; 4] = ["progress", "note", "truth_page", "truth_member"];

/// Stranded reader rows as `edition key -> [(table, rows)]`, in
/// [`READER_TABLES`] order inside each key. See [`stranded`], which is the
/// only thing that builds one.
type Stranded = BTreeMap<String, Vec<(&'static str, usize)>>;

/// Reader rows on `from_work` naming an edition key that `mapped` has no
/// entry for, as `key -> [(table, rows)]`.
///
/// **The guarantee this module makes is per row, and this is what makes it
/// so.** [`edition_map`] is built from the `edition` *table*, so a row on a key
/// that table does not hold would be taken by [`absorb`]'s final `DELETE`.
///
/// **[`absorb`] takes such a row where the page it names goes**
/// ([`settle_waiting`]), and else carries it over under its own key, to wait
/// there as it did (O709): refused, the volume would stand on two works for as
/// long as the row waits. Where the target has an edition of that key, the row
/// would name a page of files it was never on, and the fold is refused.
///
/// **The state is reachable, and four places in this repository produce it.**
/// `derive::retire` leaves a row that cannot follow its files to another key;
/// `taiyaku-serve`'s `notes` keeps a note whose key a re-solve took;
/// `routes::put_truth` validates no edition key at all; and
/// `import::replace_editions` under `Scope::Document` deletes a work's
/// editions wholesale, stranding whatever named a key the incoming document
/// dropped or renamed.
///
/// **Why it refuses rather than counting these as [`DISCARDED`].**
/// That list is the library's own description of the material — derived,
/// visible on screen and re-doable by hand. This is the reader's own state,
/// with no file on disk behind it. Leaving a volume visibly duplicated is the
/// defect this fold exists to fix, and it is recoverable: an operator sees
/// the refusal and can act on it. A destroyed note is not.
///
/// **Per table, not just per key.** The count alone is ambiguous by
/// construction: four rows spread one per table reads `4`, and so does any
/// other four. Naming the table beside the number costs one `Vec` and is what
/// an operator needs anyway, the four tables being four different things to go
/// and look at.
///
/// A `BTreeMap` for [`edition_map`]'s reason: the message names its keys in
/// the same order on every run. The `Vec` inside it is in [`READER_TABLES`]
/// order, that being the order the loop below fills it in.
fn stranded(
    conn: &Connection,
    from_work: i64,
    mapped: &BTreeMap<String, String>,
) -> Result<Stranded, String> {
    let mut found = Stranded::new();
    for table in READER_TABLES {
        // The table names are compile-time constants from `READER_TABLES`,
        // not anything a caller supplies — `discarded` says the same of its
        // own predicates.
        let mut statement = conn
            .prepare(&format!(
                "SELECT edition, count(*) FROM {table} WHERE work_id = ?1 GROUP BY edition"
            ))
            .map_err(|e| format!("preparing the stranded-row read of `{table}`: {e}"))?;
        let rows = statement
            .query_map([from_work], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
            })
            .map_err(|e| format!("reading `{table}` rows of work {from_work}: {e}"))?;
        for row in rows {
            let (edition, count) =
                row.map_err(|e| format!("reading a `{table}` row of work {from_work}: {e}"))?;
            if !mapped.contains_key(&edition) {
                let count =
                    usize::try_from(count).map_err(|e| format!("counting `{table}` rows: {e}"))?;
                found.entry(edition).or_default().push((table, count));
            }
        }
    }
    Ok(found)
}

/// Put each reader's row on one of `from_work`'s `keys`, which it has no
/// edition of, on the edition that shows the page the row names, so the fold
/// takes it where that file goes; a row no one edition shows stays. Answers
/// whether a place was given up: where the reader has one there too, the older
/// is deleted and counted in [`Moved::lost_positions`], as [`move_positions`]
/// does where two meet.
///
/// **What [`absorb`] writes before its last refusal**, which rolls it back:
/// every check after it reads a row where the fold would take it from.
fn settle_waiting(conn: &Connection, from_work: i64, keys: &Stranded) -> Result<bool, String> {
    let editions: Vec<Onto> = edition_keys(conn, from_work)?
        .into_iter()
        .map(|key| Onto {
            work_id: from_work,
            key,
        })
        .collect();
    let mut given_up = false;
    for key in keys.keys() {
        let from = (from_work, key.as_str());
        let followed = follow_rekeyed(conn, from, &[], &editions, &mut Carried::default())?;
        for Waiting { row, why } in followed.waiting {
            if let (Row::Position { user_id }, Why::PositionHeld) = (row, why) {
                conn.execute(
                    "DELETE FROM progress WHERE user_id = ?1 AND work_id = ?2 AND edition = ?3",
                    rusqlite::params![user_id, from_work, key],
                )
                .map_err(|e| {
                    format!(
                        "giving up reader {user_id}'s older place on `{key}` of work \
                         {from_work}: {e}"
                    )
                })?;
                given_up = true;
            }
        }
    }
    Ok(given_up)
}

/// Everything one `note` row says apart from whose it is and where it is kept
/// — the columns two copies under one id must agree on to be one note.
///
/// **Every column of `note` but eight.** `user_id` and `id` are what
/// [`shared_note_ids`] joins on; `work_id` and `edition` are the two
/// [`move_notes`] rewrites, `edition` compared through the map instead; and
/// the four `at_` columns are what the compared slot is resolved from (O244),
/// so a copy with none and one naming the same page are one note. Nothing
/// else is left out: `color` is a reader's choice, and `created` and `updated`
/// are the timestamps `state::merge_notes` decides between two copies by.
///
/// **Compared here, in Rust, and not in SQL, for NULL's sake.** Five of these
/// columns are nullable, and all five are NULL on the ordinary note — the
/// whole slot, the default colour. Rust's `Option` equality answers
/// `None == None` as true, which is what two whole-slot notes are. SQL's `=`
/// answers `NULL = NULL` as NULL, which is not true: a comparison written that
/// way calls every whole-slot pair different and refuses exactly the fold this
/// type exists to allow. `IS` would be right in SQL; this avoids needing it.
///
/// A new column on `note` is not covered until it is added here.
#[derive(Debug, PartialEq)]
struct NoteContent {
    slot: i64,
    rx: Option<f64>,
    ry: Option<f64>,
    rw: Option<f64>,
    rh: Option<f64>,
    color: Option<String>,
    body: String,
    created: String,
    updated: String,
    ts: Option<i64>,
    te: Option<i64>,
}

/// [`NoteContent`] out of eleven consecutive columns of `row`, starting at `at`,
/// in the order the struct declares them.
fn note_content(row: &rusqlite::Row<'_>, at: usize) -> rusqlite::Result<NoteContent> {
    Ok(NoteContent {
        slot: row.get(at)?,
        rx: row.get(at + 1)?,
        ry: row.get(at + 2)?,
        rw: row.get(at + 3)?,
        rh: row.get(at + 4)?,
        color: row.get(at + 5)?,
        body: row.get(at + 6)?,
        created: row.get(at + 7)?,
        updated: row.get(at + 8)?,
        ts: row.get(at + 9)?,
        te: row.get(at + 10)?,
    })
}

/// One reader's two copies of one note id, as [`shared_note_ids`] reads them:
/// each copy's content and its `at_` columns.
struct Copies {
    user_id: i64,
    id: String,
    from_key: String,
    into_key: String,
    source: (NoteContent, AtColumns),
    target: (NoteContent, AtColumns),
}

/// Note ids one reader holds on both works, split by whether the two copies
/// are one note. See [`shared_note_ids`].
#[derive(Debug, Default)]
struct SharedNotes {
    /// `(user_id, id)` of each copy on `from_work` that the target already
    /// holds identically, in id order: the rows [`drop_identical_notes`]
    /// deletes once every refusal has been passed.
    identical: Vec<(i64, String)>,
    /// Ids whose two copies differ for at least one reader, in id order and
    /// each once — the ids [`absorb`] refuses the whole fold over.
    conflicting: BTreeSet<String>,
}

/// Note ids one reader holds on **both** works, in id order, each marked as
/// identical on the two works or not.
///
/// **The state is one migration 5 widened `note`'s key to permit**, and its
/// own rationale names the routes: "copying a `taiyaku.notes.json` between
/// volumes, or importing one sidecar against two works". It also records why
/// nothing upstream catches it — `notes::validate`'s duplicate check is a
/// `HashSet` over the submitted document and "cannot see another work's rows".
/// A fold pair is by construction two works over the same volume, which is
/// exactly when a reader would have copied notes between them.
///
/// **Read rather than caught.** [`move_notes`] is a bare `UPDATE` and the
/// collision comes back as `UNIQUE constraint failed: note.user_id,
/// note.work_id, note.id`, which travels out of [`absorb`] as an `Err`, through
/// `derive`'s `?`, and kills the whole derive: every later pair goes unfolded
/// and `series_holding_no_work` and `proposals::raise` never run. Nothing is
/// destroyed, the transaction rolling back, so this is fold-defeating rather
/// than data-losing — but [`Outcome::Refused`] exists for precisely this and
/// catching the error after the write has begun would give up the "a refusal
/// costs the database nothing" property as well.
///
/// **Identical is every column a reader can see: O78.** The rows the route
/// above writes, one sidecar imported against both works, agree in all of
/// them. Two copies are one note when their [`NoteContent`] is equal and the
/// target's `edition` is the key `map` sends the source's edition to.
/// [`edition_map`] pairs editions holding the same digests in the same order,
/// so a region carries across unchanged, and the edition key and the slot are
/// the parts of the anchor that move — the slot by the page and half it names,
/// below. The raw keys are the wrong thing to compare — the source's `raw` and
/// the target's `raw` can be two different books, and the source's `raw` and
/// the target's `full-color` the same one. Anything short of that — a body, a
/// colour, a timestamp, a coordinate, a key — is two notes, and choosing
/// between them is not this fold's to do.
///
/// **The slot is compared where each copy will stand, not as stored**: the
/// slot it answers (O244), rewritten by [`plan_slots`] where the fold changes
/// its edition's slot sequence on either work. Two copies stored under
/// different numbers can name one page, and two stored under one number can
/// name two pages; [`SlotPlan::placed`] answers both. A slot it cannot place
/// has already refused the fold, so the `None` arm here is not identical.
///
/// **Per reader, and `user_id` is in both the join and the result.** Two
/// readers holding one id is migration 5's first case and is not a collision
/// at all, so a copy is only ever compared with the same reader's copy, and
/// the drop names the reader whose copy it is.
///
/// Only notes on a mapped key, the ones [`move_notes`] carries: [`absorb`]
/// has refused any other ([`stranded`]), and [`move_edition`] leaves the
/// rest of `from_work` standing, where a shared id collides with nothing.
fn shared_note_ids(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    map: &BTreeMap<String, String>,
    plan: &SlotPlan,
) -> Result<SharedNotes, String> {
    let reading = || format!("reading the note ids work {from_work} and work {into_work} share");
    let mut statement = conn
        .prepare(
            "SELECT s.user_id, s.id, s.edition, t.edition,
                    s.slot, s.rx, s.ry, s.rw, s.rh, s.color, s.body, s.created, s.updated,
                    s.ts, s.te, s.at_sha256, s.at_nth, s.at_page, s.at_half,
                    t.slot, t.rx, t.ry, t.rw, t.rh, t.color, t.body, t.created, t.updated,
                    t.ts, t.te, t.at_sha256, t.at_nth, t.at_page, t.at_half
               FROM note s
               JOIN note t ON t.user_id = s.user_id AND t.id = s.id AND t.work_id = ?2
              WHERE s.work_id = ?1
              ORDER BY s.id, s.user_id",
        )
        .map_err(|e| format!("{}: {e}", reading()))?;
    let rows = statement
        .query_map(rusqlite::params![from_work, into_work], |row| {
            Ok(Copies {
                user_id: row.get(0)?,
                id: row.get(1)?,
                from_key: row.get(2)?,
                into_key: row.get(3)?,
                source: (note_content(row, 4)?, at_columns(row, 15)?),
                target: (note_content(row, 19)?, at_columns(row, 30)?),
            })
        })
        .and_then(|rows| rows.collect::<rusqlite::Result<Vec<_>>>())
        .map_err(|e| format!("{}: {e}", reading()))?;
    let mut shared = SharedNotes::default();
    for copies in rows {
        let Copies {
            user_id,
            id,
            from_key,
            into_key,
            source: (mut source, source_at),
            target: (mut target, target_at),
        } = copies;
        if !map.contains_key(&from_key) {
            continue;
        }
        let source_at = anchor(source_at, Table::Note, from_work, &from_key)?;
        let target_at = anchor(target_at, Table::Note, into_work, &into_key)?;
        let placed = plan
            .placed(
                Table::Note,
                Side::Source,
                &from_key,
                source.slot,
                source_at.as_ref(),
            )
            .zip(plan.placed(
                Table::Note,
                Side::Target,
                &into_key,
                target.slot,
                target_at.as_ref(),
            ));
        let identical = map.get(&from_key) == Some(&into_key)
            && placed.is_some_and(|(from_slot, into_slot)| {
                source.slot = from_slot;
                target.slot = into_slot;
                source == target
            });
        if identical {
            shared.identical.push((user_id, id));
        } else {
            shared.conflicting.insert(id);
        }
    }
    Ok(shared)
}

/// Delete each source copy [`shared_note_ids`] found identical to the
/// target's, returning how many rows went.
///
/// **The source's copy, never the target's.** The two agree in every column
/// a reader can see, so the table after either delete reads the same — but
/// the target's row is the one this reader's notes on the surviving work
/// already are, and the source's is about to be moved onto it or deleted with
/// its work. Keyed by `user_id` as well as `id`, so another reader's note
/// under the same id is never reached.
///
/// **Called only after every refusal in [`absorb`]**, which is what keeps
/// every refusal a `SELECT`: a fold that dropped the identical copies and then
/// refused over a conflicting one would depend on the rollback to undo it.
fn drop_identical_notes(
    conn: &Connection,
    from_work: i64,
    identical: &[(i64, String)],
) -> Result<usize, String> {
    let mut statement = conn
        .prepare("DELETE FROM note WHERE user_id = ?1 AND work_id = ?2 AND id = ?3")
        .map_err(|e| format!("preparing the identical-note drop: {e}"))?;
    let mut dropped = 0;
    for (user_id, id) in identical {
        dropped += statement
            .execute(rusqlite::params![user_id, from_work, id])
            .map_err(|e| {
                format!("dropping the identical copy of note `{id}` off work {from_work}: {e}")
            })?;
    }
    Ok(dropped)
}

/// The digests one work's ground truth on one edition was drawn against, in
/// `ordinal` order, empty when nothing was ever recorded.
fn truth_provenance(conn: &Connection, work_id: i64, edition: &str) -> Result<Vec<String>, String> {
    conn.prepare(
        "SELECT sha256 FROM truth_member
          WHERE work_id = ?1 AND edition = ?2 ORDER BY ordinal",
    )
    .and_then(|mut statement| {
        statement
            .query_map(rusqlite::params![work_id, edition], |row| {
                row.get::<_, String>(0)
            })?
            .collect::<rusqlite::Result<Vec<String>>>()
    })
    .map_err(|e| {
        format!("reading the truth provenance of work {work_id}, edition `{edition}`: {e}")
    })
}

/// Whether one work's edition carries any labelled page at all.
///
/// **Read beside [`truth_provenance`] rather than inferred from it.** The two
/// are separate rows written by one `state::put_truth` call, and a document
/// with `"members": []` and populated `pages` writes the second and not the
/// first — which is the whole state [`truth_provenance_clashes`]'s second arm
/// is for. "No provenance" and "no boxes" are different facts and only this
/// tells them apart.
fn has_truth_pages(conn: &Connection, work_id: i64, edition: &str) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM truth_page WHERE work_id = ?1 AND edition = ?2)",
        rusqlite::params![work_id, edition],
        |row| row.get::<_, bool>(0),
    )
    .map_err(|e| format!("reading whether work {work_id}, edition `{edition}` is labelled: {e}"))
}

/// Mapped editions where the ground truth arriving on one target key cannot be
/// given one honest provenance, in target-key order, each with its reason.
///
/// **`truth_member` is not derivable from the mapping.** [`edition_map`]
/// compares `member.sha256` — the archives as they are *now*. `truth_member` is
/// a client-supplied snapshot of what the boxes were *drawn against*, written
/// verbatim by `state::put_truth` with no validation of any kind. The two
/// diverging is not an edge case; it is the entire reason
/// `TruthEdition::is_stale_for` exists. So "the mapping is by identical digest
/// list, therefore a target that holds a `truth_member` row already holds the
/// same digests in the same order" is invalid: relying on it, the `INSERT OR
/// IGNORE` would put the source's pages under the target's digests — boxes
/// drawn on superseded art recorded as fresh, which `score` would then accept.
/// `truth_member`'s own schema comment calls that "the sharpest form of this
/// problem in the project".
///
/// **Refused rather than merged or preferred.** Two provenance lists are two
/// different claims about which archives a labeller was looking at, and there
/// is no rule that reconciles them: keeping the target's records the source's
/// boxes against art they never saw, keeping the source's does the same to the
/// target's, and merging produces a list neither labeller ever had. Every one
/// of those is a silent falsehood in the one table `score` trusts, and a
/// standing duplicate work is recoverable where a mis-attributed box is not.
///
/// **Source against source as well as source against target**, because
/// [`edition_map`] is non-injective: two editions of `from_work` over
/// identical digests both map onto one edition of `into_work`, and their
/// `truth_member` snapshots can still differ. The `INSERT OR IGNORE` would
/// then silently keep whichever ran first. So the comparison is over every
/// list that lands on a given target key, not over one pair.
///
/// **An empty list is not a claim, and that is not the same as being
/// harmless.** A side that recorded nothing takes whichever provenance is
/// actually present — the ordinary O73 fold, where the target edition this
/// derive has just created holds no truth at all and the source's boxes
/// arrive with their own digests, pinned by
/// `truth_provenance_on_one_side_only_is_not_a_clash`. Refusing there would
/// defeat the fold this module exists to deliver.
///
/// **But a side holding boxes and no provenance is a claim being *acquired*,
/// and it is refused.** A source carrying `truth_page`/`truth_box` rows and no
/// `truth_member` row would otherwise pass, its boxes copied onto the target
/// key, with the target's own non-empty list standing over them through
/// [`move_truth`]'s `INSERT OR IGNORE`. `TruthEdition::is_stale_for` returns
/// `true` when `members` is empty and `digests` is not — so `score` correctly
/// refuses those boxes as stale *before* the fold and would read the very same
/// boxes as fresh *after* it, which is "boxes drawn on superseded art recorded
/// as fresh" reached from the other direction. The state is reachable:
/// `state::put_truth` writes the document's `members` as given and
/// `routes::put_truth` validates neither the edition key nor the member list,
/// so any `TruthDoc` with `"members": []` and populated `pages` produces it.
///
/// The test is therefore over the boxes rather than over the lists: what
/// lands on a target key must not be *one* claim over boxes that had none.
/// Zero claims is fine — nothing is asserted about anything — and two claims
/// is the clash above.
///
/// **Both sides, and every source at once.** The unclaimed boxes can be the
/// target's as easily as a source's, and [`edition_map`] is non-injective, so
/// the question is asked of the whole set of editions meeting on one target key
/// rather than of one pair at a time. Written that way, the answer does not
/// depend on which key the loop reaches first.
fn truth_provenance_clashes(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    map: &BTreeMap<String, String>,
) -> Result<Vec<(String, &'static str)>, String> {
    let mut sources: BTreeMap<&String, Vec<&String>> = BTreeMap::new();
    for (from_key, into_key) in map {
        sources.entry(into_key).or_default().push(from_key);
    }
    let mut clashing = Vec::new();
    for (into_key, from_keys) in sources {
        let mut claims: BTreeSet<Vec<String>> = BTreeSet::new();
        let mut unclaimed = false;
        let meeting = std::iter::once((into_work, into_key))
            .chain(from_keys.into_iter().map(|from_key| (from_work, from_key)));
        for (work_id, key) in meeting {
            let provenance = truth_provenance(conn, work_id, key)?;
            if provenance.is_empty() {
                unclaimed |= has_truth_pages(conn, work_id, key)?;
            } else {
                claims.insert(provenance);
            }
        }
        if claims.len() > 1 {
            clashing.push((into_key.clone(), "drawn against different archives"));
        } else if claims.len() == 1 && unclaimed {
            clashing.push((
                into_key.clone(),
                "boxes on one side record no archives at all",
            ));
        }
    }
    Ok(clashing)
}

/// One edition whose slot sequence a fold changes: its slots as they stood,
/// and as they will stand on the surviving work.
///
/// **A slot is an index, and only means a page inside one sequence.**
/// `Edition::slots` builds the sequence from the edition's page count, its
/// spread flags and its work's reading direction, so the same number names a
/// different page wherever any of the three differs. That is O121, and this
/// type is the whole of its fix: a slot is carried as the page and half it
/// named, never as the number.
#[derive(Debug)]
struct Resequenced {
    /// Numbered in the surviving edition's pages: an entry's superset holds
    /// other members around the source's ([`renumbered`]). `None` names a
    /// page with nowhere to stand.
    before: Vec<Option<Slot>>,
    after: Vec<Slot>,
    /// Whether `before` is renumbered onto a superset: past its end the
    /// surviving edition still holds pages.
    renumbered: bool,
}

impl Resequenced {
    /// Where the page and half that `slot` named stands afterwards. A whole
    /// page that is a spread there is its first slot, as the two halves are
    /// all it named; a half of a page that is no spread there is `None`.
    ///
    /// **A slot past its edition's end is carried as it is onto a twin**: it
    /// names no page on either work, so carrying it gets no page wrong, and
    /// `taiyaku-serve`'s `notes::validate` keeps such a note on purpose, so a
    /// re-solve that shortened an edition leaves it readable and deletable.
    /// **Onto a superset it is `None`**: the same number names one of the
    /// superset's own pages there, and no page it named before can say which.
    ///
    /// **By the page and the half, not by the position in reading order**: a
    /// half is a physical side of the scan, so a note's region — fractions of
    /// its page — lies on the same artwork whichever way either work reads.
    fn place(&self, slot: i64) -> Option<i64> {
        let Some(named) = usize::try_from(slot)
            .ok()
            .and_then(|at| self.before.get(at))
        else {
            return (!self.renumbered).then_some(slot);
        };
        let named = named.as_ref()?;
        let at = self.after.iter().position(|standing| {
            standing == named || (named.half.is_none() && standing.page == named.page)
        })?;
        i64::try_from(at).ok()
    }
}

/// Everything one fold does to what is addressed by slot, decided before any
/// write so that every refusal it leads to is still a `SELECT`. See
/// [`plan_slots`].
#[derive(Debug, Default)]
struct SlotPlan {
    /// Spread pages to write onto each edition of `into_work` that holds none,
    /// by key.
    spreads: BTreeMap<String, Vec<u32>>,
    /// Editions of `from_work`, by key, whose slots stand differently on their
    /// twin — every reader row on one of them is rewritten before it moves.
    source: BTreeMap<String, Resequenced>,
    /// Editions of `into_work`, by key, whose own slots [`Self::spreads`]
    /// changes — the rows already there were written under the old sequence.
    target: BTreeMap<String, Resequenced>,
    /// Alignments of `from_work` to carry, with the keys each will name.
    carried: Vec<(i64, String, String)>,
    /// Alignments of `into_work` an incoming one replaces.
    replaced: Vec<i64>,
    /// [`Moved::uncarried_alignments`].
    uncarried: usize,
    /// Editions of `from_work`, by key, mapped onto an entry's superset
    /// ([`edition_map`]), whose slots are placed member by member.
    renumbered: BTreeSet<String>,
    /// Alignments of `into_work`, counted under a key [`Self::target`]
    /// resequences, that would pair other pages once it has, or not read.
    broken: BTreeMap<String, usize>,
    /// Each edition of `from_work`, by key, with its work's reading
    /// direction, as [`plan_slots`] read it: what a row there is resolved
    /// against (O244).
    from_layouts: BTreeMap<String, (Edition, Direction)>,
    /// The same for `into_work`, before [`write_spreads`]: its rows were
    /// written under these flags, and one resolved against the flags just
    /// written would be placed from a slot already in the new sequence.
    into_layouts: BTreeMap<String, (Edition, Direction)>,
    /// The digests of the copies each edition of `from_work` does not show,
    /// each with the pages of its copy before it (`state::copies_aside`), by
    /// key, read with [`Self::from_layouts`]: a position anchored on one is
    /// resolved on the page it opens on the shown copy, as `state::` reads it.
    from_spares: BTreeMap<String, crate::state::Aside>,
    /// The same for `into_work`.
    into_spares: BTreeMap<String, crate::state::Aside>,
}

/// The table a slot-addressed row is in, which decides how its anchor
/// resolves: a position whose half is gone goes to its page, and a note stays
/// where it was (O244).
#[derive(Debug, Clone, Copy)]
enum Table {
    Progress,
    Note,
}

impl Table {
    const fn name(self) -> &'static str {
        match self {
            Self::Progress => "progress",
            Self::Note => "note",
        }
    }
}

/// Which of the two works a row is on.
#[derive(Debug, Clone, Copy)]
enum Side {
    /// `from_work`, which the fold takes away.
    Source,
    /// `into_work`, which stands.
    Target,
}

impl SlotPlan {
    /// The slot a `table` row on `side`'s edition `key` answers before the
    /// fold (O244): its anchor resolved against the layouts this plan read, as
    /// `state::` resolves it, a position on a copy its edition does not show
    /// on the page it opens on the shown copy (copies spec §6), else its
    /// stored slot. A position whose page is gone is planned from its stored
    /// slot as a note is, so its clamp neither refuses a fold nor is written
    /// into the row. Placing the stored number of a row whose page is there
    /// would carry a slot gone stale onto another page, or refuse over it.
    fn resolved(
        &self,
        table: Table,
        side: Side,
        key: &str,
        stored: i64,
        at: Option<&MemberPage>,
    ) -> i64 {
        let (layouts, spares) = match side {
            Side::Source => (&self.from_layouts, &self.from_spares),
            Side::Target => (&self.into_layouts, &self.into_spares),
        };
        let layout = layouts
            .get(key)
            .map(|(edition, reading)| (edition, *reading));
        u32::try_from(stored).map_or(stored, |stored| {
            i64::from(match (table, layout, at) {
                (Table::Progress, Some((edition, reading)), Some(at))
                    if edition.slot_of(at, reading).is_none() =>
                {
                    spares
                        .get(key)
                        .and_then(|spares| crate::state::onto_the_shown_copy(edition, at, spares))
                        .map_or(stored, |shown| {
                            resolve_position(layout, stored, Some(&shown))
                        })
                }
                (Table::Progress, ..) => resolve_position(layout, stored, at),
                (Table::Note, ..) => resolve_note(layout, stored, at).0,
            })
        })
    }

    /// Where a `table` row on `side`'s edition `key` will stand: the slot it
    /// answers ([`Self::resolved`]), placed where its page and half stands
    /// afterwards. `None` where that page and half has no slot there; see
    /// [`Resequenced::place`].
    fn placed(
        &self,
        table: Table,
        side: Side,
        key: &str,
        stored: i64,
        at: Option<&MemberPage>,
    ) -> Option<i64> {
        let resequenced = match side {
            Side::Source => &self.source,
            Side::Target => &self.target,
        };
        let slot = self.resolved(table, side, key, stored, at);
        resequenced
            .get(key)
            .map_or(Some(slot), |moved| moved.place(slot))
    }
}

/// `sidecar`'s editions by key, each with the work's reading direction.
fn layouts(sidecar: Sidecar) -> BTreeMap<String, (Edition, Direction)> {
    let reading = sidecar.work.reading;
    sidecar
        .editions
        .into_iter()
        .map(|(key, edition)| (key, (edition, reading)))
        .collect()
}

/// A row's four `at_` columns, from four consecutive columns of `row`
/// starting at `at`.
fn at_columns(row: &rusqlite::Row<'_>, at: usize) -> rusqlite::Result<AtColumns> {
    Ok(AtColumns {
        sha256: row.get(at)?,
        nth: row.get(at + 1)?,
        page: row.get(at + 2)?,
        half: row.get(at + 3)?,
    })
}

/// The page a `table` row on `work_id`'s edition `key` names, refused as
/// `state::` refuses it where some but not all of `at_sha256`, `at_nth` and
/// `at_page` are set, or a half with none of them.
fn anchor(
    columns: AtColumns,
    table: Table,
    work_id: i64,
    key: &str,
) -> Result<Option<MemberPage>, String> {
    at_from_columns(columns).map_err(|e| {
        format!(
            "a `{}` row of work {work_id} on `{key}` has {e}",
            table.name()
        )
    })
}

/// Decide what a fold does to spread flags, to every reader row addressed by
/// slot, and to alignments — O76 and O121, one mechanism.
///
/// **The claim is that every slot-addressed row the fold carries names the
/// same page and half afterwards that it named on the folded work**, a whole
/// page as the spread it may be there, and each alignment pairs the same pages.
///
/// **Spread flags first, because every slot is built from them.** A scan
/// writes an archive's or a PDF's, from its page sizes (spec §8), and none for
/// a directory of images, while `taiyaku align` measures them from the images,
/// so a work imported with its flags can fold onto a twin a scan has just built
/// without any. The two hold the same files in the same order, and
/// a flag measures the bytes, so where the twin holds none it takes the
/// folded edition's. Where it already holds a set it keeps it — a different
/// set is a different measurement of the same pages, and choosing between two
/// is not this fold's. Where two folded editions meeting on one twin both hold
/// flags and the sets differ, it takes neither. **A folded edition holding no
/// flags does not disagree**: none may be what a scan read from its page
/// sizes, yet it makes no claim, so it does not stop the twin taking a set
/// `taiyaku align` or a `taiyaku.json` gave the same bytes, as a scan's import
/// writes one over none and a correction carries the measured edition's. A
/// flagless one's reader row on a page the set joins stands on its first slot.
///
/// **Then every sequence is compared, before and after.** A folded edition
/// whose slots stand differently on its twin, and a twin whose own slots the
/// new flags change, each get a [`Resequenced`], and [`absorb`] refuses the
/// whole fold over any `progress` or `note` row one of them cannot place —
/// reader state, for the reason [`stranded`] gives. A row whose slot named no
/// page before the fold is carried as it is; see [`Resequenced::place`].
/// **Refused rather than counted**, because the alternative is a place or a note on another page
/// with a number saying so, and a standing duplicate is recoverable where that
/// is not.
///
/// **Alignments are carried where they still pair the same pages**, and
/// counted where they do not — see [`plan_alignments`].
fn plan_slots(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    map: &BTreeMap<String, String>,
    onto_spares: &BTreeSet<String>,
    renumbered_keys: &BTreeSet<String>,
) -> Result<SlotPlan, String> {
    // Through the projection, so the sequences compared here are the ones the
    // reader draws: `Edition::slots` over the same rows, not a second
    // reconstruction of spreads and halves that could drift from it.
    let source = crate::project::sidecar(conn, from_work)?;
    let target = crate::project::sidecar(conn, into_work)?;
    let mut plan = SlotPlan {
        renumbered: renumbered_keys.clone(),
        ..SlotPlan::default()
    };

    let mut meeting: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
    for (from_key, into_key) in map {
        meeting.entry(into_key).or_default().push(from_key);
    }
    let mut standing: BTreeMap<String, Vec<Slot>> = BTreeMap::new();
    for (into_key, from_keys) in meeting {
        let Some(twin) = target.editions.get(into_key) else {
            continue;
        };
        let mut twin_after = twin.clone();
        if twin.spreads.is_empty() {
            let offered: Vec<&Vec<u32>> = from_keys
                .iter()
                // One mapped onto a twin holding its file as a spare offers
                // none: its flags measured the spare's pages, not the twin's.
                // Nor one mapped onto a superset: its flags number its own
                // pages, which stand at other indices there.
                .filter(|key| !onto_spares.contains(**key) && !renumbered_keys.contains(**key))
                .filter_map(|key| source.editions.get(*key))
                .map(|edition| &edition.spreads)
                .filter(|spreads| !spreads.is_empty())
                .collect::<BTreeSet<_>>()
                .into_iter()
                .collect();
            if let [only] = offered.as_slice() {
                twin_after.spreads.clone_from(only);
                plan.spreads.insert(into_key.to_string(), (*only).clone());
            }
        }
        let before = twin.slots(target.work.reading);
        let after = twin_after.slots(target.work.reading);
        if after != before {
            plan.target.insert(
                into_key.to_string(),
                Resequenced {
                    before: before.into_iter().map(Some).collect(),
                    after: after.clone(),
                    renumbered: false,
                },
            );
        }
        standing.insert(into_key.to_string(), after);
    }
    for (from_key, into_key) in map {
        let (Some(edition), Some(after)) = (source.editions.get(from_key), standing.get(into_key))
        else {
            continue;
        };
        let before: Vec<Option<Slot>> = match target.editions.get(into_key) {
            Some(twin) if renumbered_keys.contains(from_key) => {
                renumbered(edition, twin, source.work.reading)
            }
            _ => edition
                .slots(source.work.reading)
                .into_iter()
                .map(Some)
                .collect(),
        };
        if !before.iter().copied().eq(after.iter().copied().map(Some)) {
            plan.source.insert(
                from_key.clone(),
                Resequenced {
                    before,
                    after: after.clone(),
                    renumbered: renumbered_keys.contains(from_key),
                },
            );
        }
    }

    plan_alignments(
        conn,
        (from_work, into_work),
        map,
        (&source, &target),
        &mut plan,
    )?;
    plan.from_spares = spares_by_key(conn, from_work, source.editions.keys())?;
    plan.into_spares = spares_by_key(conn, into_work, target.editions.keys())?;
    plan.from_layouts = layouts(source);
    plan.into_layouts = layouts(target);
    Ok(plan)
}

/// The digests of the copies each edition `keys` names of work `work_id`
/// does not show, each with the pages of its copy before it, by key.
fn spares_by_key<'a>(
    conn: &Connection,
    work_id: i64,
    keys: impl Iterator<Item = &'a String>,
) -> Result<BTreeMap<String, crate::state::Aside>, String> {
    keys.map(|key| Ok((key.clone(), crate::state::copies_aside(conn, work_id, key)?)))
        .collect()
}

/// Who answers for one pair of `into_work`'s editions once the fold is done.
#[derive(Debug, Clone, Copy)]
enum Answer {
    /// An alignment `into_work` already holds, by id.
    Held(i64),
    /// The incoming alignment at this index of the carried list.
    Carried(usize),
}

/// Which of `from_work`'s alignments move, which of `into_work`'s they
/// replace, how many are left behind, and which of `into_work`'s own the new
/// spread flags would break.
///
/// **An alignment is carried when it reads on the twins and pairs the same
/// pages there as on the folded work** ([`keeps_pairs`], keeping each half
/// pair across opposite directions). Runs store a page and half per end, so
/// carrying one rewrites only its work and keys; the sequence each span is
/// read against is what can change. Reading proves too little: spreads at
/// other pages on each side even a run's lengths out and pair the pages
/// between with their neighbours. One of `into_work`'s own that did not
/// read before the new flags paired nothing for them to break.
///
/// **Left behind, and counted in [`Moved::uncarried_alignments`]:**
///
/// 1. an alignment naming an edition key `from_work` does not hold — it was
///    unreadable there, and nothing names it here;
/// 2. one that would pair other pages on the twins, or does not read there;
/// 3. one holding a hand-corrected run whose pair `into_work` already answers
///    with an alignment that also holds one — the target keeps its own;
/// 4. one holding a hand-corrected run between two editions the fold makes
///    one, which would be an edge from an edition to itself;
/// 5. one naming an edition mapped onto an entry's superset, whose runs number
///    pages that stand at other indices there.
///
/// **Left behind and not counted:** a solver's alignment whose pair the target
/// already answers, and one between two editions the fold makes one (the map
/// is non-injective) that holds no hand-corrected run.
///
/// **"Holds a hand-corrected run" is `merge_spoke`'s own test** — any run with
/// `by: "hand"`. `alignment.by` is not it: that reads `hand` only on an edge
/// `Sidecar::correct` created, and a correction on a solver's edge leaves it
/// `solver`. A hand-holding alignment replaces a pair's answer that holds none,
/// in either direction, which is the one case a correction is not lost.
fn plan_alignments(
    conn: &Connection,
    (from_work, into_work): (i64, i64),
    map: &BTreeMap<String, String>,
    (source, target): (&Sidecar, &Sidecar),
    plan: &mut SlotPlan,
) -> Result<(), String> {
    let mut after = target.clone();
    for (key, spreads) in &plan.spreads {
        if let Some(twin) = after.editions.get_mut(key) {
            twin.spreads.clone_from(spreads);
        }
    }
    // `project::sidecar` reads alignments `ORDER BY id`, and so does this, in
    // the same transaction, so the two zip one to one.
    let source_ids = alignment_ids(conn, from_work)?;
    let target_ids = alignment_ids(conn, into_work)?;

    let mut answers: BTreeMap<(String, String), (Answer, bool)> = BTreeMap::new();
    for (id, alignment) in target_ids.iter().zip(&target.alignments) {
        answers.insert(
            pair(&alignment.from, &alignment.to),
            (Answer::Held(*id), holds_hand(alignment)),
        );
    }
    let mut carried: Vec<Option<(i64, String, String)>> = Vec::new();
    for (id, alignment) in source_ids.iter().zip(&source.alignments) {
        let hand = holds_hand(alignment);
        let (Some(from), Some(to)) = (map.get(&alignment.from), map.get(&alignment.to)) else {
            plan.uncarried += 1;
            continue;
        };
        // Its runs number the source's pages, which stand at other indices
        // on a superset, so its spans cannot be read there as they are.
        if plan.renumbered.contains(&alignment.from) || plan.renumbered.contains(&alignment.to) {
            plan.uncarried += 1;
            continue;
        }
        if from == to {
            plan.uncarried += usize::from(hand);
            continue;
        }
        let carrying = Alignment {
            from: from.clone(),
            to: to.clone(),
            ..alignment.clone()
        };
        if !keeps_pairs(source, alignment, &after, &carrying) {
            plan.uncarried += 1;
            continue;
        }
        let key = pair(from, to);
        match answers.get(&key).copied() {
            Some((_, held_hand)) if held_hand || !hand => {
                plan.uncarried += usize::from(hand);
            }
            answer => {
                match answer.map(|(answer, _)| answer) {
                    Some(Answer::Held(held)) => plan.replaced.push(held),
                    Some(Answer::Carried(at)) => carried[at] = None,
                    None => {}
                }
                answers.insert(key, (Answer::Carried(carried.len()), hand));
                carried.push(Some((*id, from.clone(), to.clone())));
            }
        }
    }
    plan.carried = carried.into_iter().flatten().collect();

    for (id, alignment) in target_ids.iter().zip(&target.alignments) {
        if plan.replaced.contains(id) {
            continue;
        }
        let Some(touched) = [&alignment.from, &alignment.to]
            .into_iter()
            .find(|key| plan.target.contains_key(key.as_str()))
        else {
            continue;
        };
        let pairs = page_pairs(target, alignment);
        if pairs.is_some() && pairs != page_pairs(&after, alignment) {
            *plan.broken.entry(touched.clone()).or_default() += 1;
        }
    }
    Ok(())
}

/// Whether `alignment` on `source` reads as `carrying` on `after` and pairs
/// the same pages there — and, across opposite reading directions, keeps every
/// half pair and introduces no half pair except from a whole-page pair (O76).
fn keeps_pairs(
    source: &Sidecar,
    alignment: &Alignment,
    after: &Sidecar,
    carrying: &Alignment,
) -> bool {
    let (Some(before), Some(now)) = (slot_pairs(source, alignment), slot_pairs(after, carrying))
    else {
        return false;
    };
    let pages = |pairs: &[(Slot, Slot)]| -> BTreeSet<(u32, u32)> {
        pairs.iter().map(|(a, b)| (a.page, b.page)).collect()
    };
    if pages(&before) != pages(&now) {
        return false;
    }
    if source.work.reading == after.work.reading {
        return true;
    }
    let exact = |slot: Slot| {
        (
            slot.page,
            match slot.half {
                None => 0_u8,
                Some(Half::Left) => 1,
                Some(Half::Right) => 2,
            },
        )
    };
    let before_set: BTreeSet<_> = before.iter().map(|&(a, b)| (exact(a), exact(b))).collect();
    let now_set: BTreeSet<_> = now.iter().map(|&(a, b)| (exact(a), exact(b))).collect();
    let kept = before
        .iter()
        .filter(|(a, b)| a.half.is_some() || b.half.is_some())
        .all(|&(a, b)| now_set.contains(&(exact(a), exact(b))));
    let added_only_from_whole = now
        .iter()
        .filter(|(a, b)| a.half.is_some() || b.half.is_some())
        .all(|&(a, b)| {
            before_set.contains(&(exact(a), exact(b)))
                || before_set.contains(&((a.page, 0), (b.page, 0)))
        });
    kept && added_only_from_whole
}

/// One work's alignment ids, in the order `project::sidecar` reads them.
fn alignment_ids(conn: &Connection, work_id: i64) -> Result<Vec<i64>, String> {
    conn.prepare("SELECT id FROM alignment WHERE work_id = ?1 ORDER BY id")
        .and_then(|mut statement| {
            statement
                .query_map([work_id], |row| row.get::<_, i64>(0))?
                .collect::<rusqlite::Result<Vec<i64>>>()
        })
        .map_err(|e| format!("reading the alignment ids of work {work_id}: {e}"))
}

/// Two edition keys as an unordered pair: an alignment and its reverse answer
/// the same question, which is `route`'s own rule.
fn pair(a: &str, b: &str) -> (String, String) {
    if a <= b {
        (a.to_string(), b.to_string())
    } else {
        (b.to_string(), a.to_string())
    }
}

/// `Sidecar::merge_spoke`'s test for a person's correction: any run marked
/// `by: "hand"`.
pub(crate) fn holds_hand(alignment: &Alignment) -> bool {
    alignment
        .runs
        .iter()
        .any(|run| run.by == Some(Source::Hand))
}

/// Rows the fold would leave naming another page, as `(work, edition key) ->
/// [(what, rows)]`: `progress` and `note` rows that [`SlotPlan`] cannot place
/// from the slot each answers, on either work, and `into_work` alignments its
/// new spread flags would break. A row that named no page is one of them only
/// past the end of an edition mapped onto an entry's superset, where its number
/// would name one of the superset's own pages ([`Resequenced::place`]).
type Unplaceable = BTreeMap<(i64, String), BTreeMap<&'static str, usize>>;

fn unplaceable(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    plan: &SlotPlan,
) -> Result<Unplaceable, String> {
    let mut found = Unplaceable::new();
    for table in [Table::Progress, Table::Note] {
        for (work_id, side, resequenced) in [
            (from_work, Side::Source, &plan.source),
            (into_work, Side::Target, &plan.target),
        ] {
            if resequenced.is_empty() {
                continue;
            }
            let name = table.name();
            // `name` is one of `Table`'s two constants, not anything a caller
            // supplies — `stranded` says the same of its own.
            let rows: Vec<(String, i64, AtColumns)> = conn
                .prepare(&format!(
                    "SELECT edition, slot, at_sha256, at_nth, at_page, at_half
                       FROM {name} WHERE work_id = ?1"
                ))
                .and_then(|mut statement| {
                    statement
                        .query_map([work_id], |row| {
                            Ok((row.get(0)?, row.get(1)?, at_columns(row, 2)?))
                        })?
                        .collect::<rusqlite::Result<Vec<_>>>()
                })
                .map_err(|e| format!("reading the `{name}` slots of work {work_id}: {e}"))?;
            for (edition, stored, columns) in rows {
                if !resequenced.contains_key(&edition) {
                    continue;
                }
                let at = anchor(columns, table, work_id, &edition)?;
                if plan
                    .placed(table, side, &edition, stored, at.as_ref())
                    .is_none()
                {
                    *found
                        .entry((work_id, edition))
                        .or_default()
                        .entry(name)
                        .or_default() += 1;
                }
            }
        }
    }
    for (key, count) in &plan.broken {
        found
            .entry((into_work, key.clone()))
            .or_default()
            .insert("alignment", *count);
    }
    Ok(found)
}

fn unplaceable_summary(unplaced: &Unplaceable) -> (usize, String) {
    let rows: usize = unplaced.values().flat_map(BTreeMap::values).sum();
    let named: Vec<String> = unplaced
        .iter()
        .map(|((work_id, key), kinds)| {
            let kinds: Vec<String> = kinds
                .iter()
                .map(|(kind, count)| format!("{count} {kind}"))
                .collect();
            format!("work {work_id}'s `{key}` ({})", kinds.join(", "))
        })
        .collect();
    (rows, named.join(", "))
}

/// Write [`SlotPlan::spreads`] onto `into_work`'s editions.
fn write_spreads(conn: &Connection, into_work: i64, plan: &SlotPlan) -> Result<(), String> {
    for (key, pages) in &plan.spreads {
        for page in pages {
            conn.execute(
                "INSERT OR IGNORE INTO page_flag (edition_id, kind, page)
                 SELECT id, 'spread', ?3 FROM edition WHERE work_id = ?1 AND key = ?2",
                rusqlite::params![into_work, key, page],
            )
            .map_err(|e| format!("writing spread flag {page} onto `{key}`: {e}"))?;
        }
    }
    Ok(())
}

/// Rewrite every `progress` and `note` slot on `side`'s resequenced editions
/// to where the page and half it answers stands ([`SlotPlan::placed`]).
///
/// **Read whole before the first write, and keyed by each row's own key**,
/// so a rewritten slot is never read back and rewritten again. Called for
/// `into_work` before a single row moves onto it, which is what keeps a
/// carried row — already placed — from being placed a second time.
///
/// **The slot only, never the `at_` columns** (O244): the slot is the row's
/// fallback, and an anchor rewritten from it would lose a lost file's page.
fn resequence_rows(
    conn: &Connection,
    work_id: i64,
    side: Side,
    plan: &SlotPlan,
) -> Result<(), String> {
    let resequenced = match side {
        Side::Source => &plan.source,
        Side::Target => &plan.target,
    };
    for key in resequenced.keys() {
        let positions: Vec<(i64, i64, AtColumns)> = conn
            .prepare(
                "SELECT user_id, slot, at_sha256, at_nth, at_page, at_half
                   FROM progress WHERE work_id = ?1 AND edition = ?2",
            )
            .and_then(|mut statement| {
                statement
                    .query_map(rusqlite::params![work_id, key], |row| {
                        Ok((row.get(0)?, row.get(1)?, at_columns(row, 2)?))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()
            })
            .map_err(|e| format!("reading the positions on `{key}` of work {work_id}: {e}"))?;
        for (user_id, slot, columns) in positions {
            let at = anchor(columns, Table::Progress, work_id, key)?;
            if let Some(placed) = plan
                .placed(Table::Progress, side, key, slot, at.as_ref())
                .filter(|placed| *placed != slot)
            {
                conn.execute(
                    "UPDATE progress SET slot = ?1 WHERE user_id = ?2 AND work_id = ?3 AND edition = ?4",
                    rusqlite::params![placed, user_id, work_id, key],
                )
                .map_err(|e| format!("placing a position on `{key}` of work {work_id}: {e}"))?;
            }
        }
        let notes: Vec<(i64, String, i64, AtColumns)> = conn
            .prepare(
                "SELECT user_id, id, slot, at_sha256, at_nth, at_page, at_half
                   FROM note WHERE work_id = ?1 AND edition = ?2",
            )
            .and_then(|mut statement| {
                statement
                    .query_map(rusqlite::params![work_id, key], |row| {
                        Ok((row.get(0)?, row.get(1)?, row.get(2)?, at_columns(row, 3)?))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()
            })
            .map_err(|e| format!("reading the notes on `{key}` of work {work_id}: {e}"))?;
        for (user_id, id, slot, columns) in notes {
            let at = anchor(columns, Table::Note, work_id, key)?;
            if let Some(placed) = plan
                .placed(Table::Note, side, key, slot, at.as_ref())
                .filter(|placed| *placed != slot)
            {
                conn.execute(
                    "UPDATE note SET slot = ?1 WHERE user_id = ?2 AND work_id = ?3 AND id = ?4",
                    rusqlite::params![placed, user_id, work_id, id],
                )
                .map_err(|e| format!("placing note `{id}` on `{key}` of work {work_id}: {e}"))?;
            }
        }
    }
    Ok(())
}

/// Carry [`SlotPlan::carried`] onto `into_work`, after deleting what they
/// replace.
///
/// **An `UPDATE`, so the runs follow by `alignment_id`** and a run is never
/// copied — its spans already read on the twins and pair the pages they did,
/// which is what [`plan_alignments`] checked. The replaced alignments' runs
/// are deleted by name rather than left to `ON DELETE CASCADE`, so a
/// connection with foreign keys off cannot leave them orphaned.
fn carry_alignments(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    plan: &SlotPlan,
) -> Result<(), String> {
    for id in &plan.replaced {
        conn.execute("DELETE FROM run WHERE alignment_id = ?1", [id])
            .and_then(|_| conn.execute("DELETE FROM alignment WHERE id = ?1", [id]))
            .map_err(|e| format!("removing alignment {id}, which a carried one replaces: {e}"))?;
    }
    for (id, from_key, to_key) in &plan.carried {
        conn.execute(
            "UPDATE alignment SET work_id = ?1, from_key = ?2, to_key = ?3
              WHERE id = ?4 AND work_id = ?5",
            rusqlite::params![into_work, from_key, to_key, id, from_work],
        )
        .map_err(|e| format!("carrying alignment {id} onto work {into_work}: {e}"))?;
    }
    Ok(())
}

/// One work's work-level hand values: `title_hand`, `volume_hand` and
/// `series_id_hand`, the three `librarydoc::apply` writes for the work itself
/// rather than for one of its editions.
pub(crate) struct HandValues {
    pub(crate) title: Option<String>,
    pub(crate) volume: Option<f64>,
    pub(crate) series: Option<i64>,
}

pub(crate) fn hand_values(conn: &Connection, work_id: i64) -> Result<HandValues, String> {
    conn.query_row(
        "SELECT title_hand, volume_hand, series_id_hand FROM work WHERE id = ?1",
        [work_id],
        |row| {
            Ok(HandValues {
                title: row.get(0)?,
                volume: row.get(1)?,
                series: row.get(2)?,
            })
        },
    )
    .map_err(|e| format!("reading work {work_id}'s hand-set values: {e}"))
}

/// Each value `from_work` and `into_work` both hold and hold differently, as
/// `<field> <from's value> on work <from> against <into's value> on work
/// <into>` — [`absorb`]'s seventh refusal.
///
/// **Refused, because each is a person's answer about the work itself** and
/// the fold makes the two works one. The same value on both is one answer.
/// A series is named by its title as well as its id, for the reader.
fn hand_clashes(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    from: &HandValues,
    into: &HandValues,
) -> Result<Vec<String>, String> {
    let against = |field: &str, ours: String, theirs: String| {
        format!("{field} {ours} on work {from_work} against {theirs} on work {into_work}")
    };
    let mut clashes = Vec::new();
    if let (Some(ours), Some(theirs)) = (&from.title, &into.title)
        && ours != theirs
    {
        clashes.push(against("title", format!("`{ours}`"), format!("`{theirs}`")));
    }
    #[expect(
        clippy::float_cmp,
        reason = "two hand-set volumes clash unless they are the same stored value"
    )]
    if let (Some(ours), Some(theirs)) = (from.volume, into.volume)
        && ours != theirs
    {
        clashes.push(against("volume", ours.to_string(), theirs.to_string()));
    }
    if let (Some(ours), Some(theirs)) = (from.series, into.series)
        && ours != theirs
    {
        clashes.push(against(
            "series",
            series_named(conn, ours)?,
            series_named(conn, theirs)?,
        ));
    }
    Ok(clashes)
}

fn series_named(conn: &Connection, series_id: i64) -> Result<String, String> {
    use rusqlite::OptionalExtension as _;

    let title: Option<String> = conn
        .query_row(
            "SELECT sort_title FROM series WHERE id = ?1",
            [series_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| format!("reading series {series_id}'s title: {e}"))?;
    Ok(match title {
        Some(title) => format!("{series_id} `{title}`"),
        None => series_id.to_string(),
    })
}

/// Write onto `into_work` each hand value only `from_work` holds, with the
/// effective column beside it, and return how many were written.
///
/// **The effective column as `librarydoc::apply` writes it**: `title`,
/// `volume` and `series_id` take the hand value. Every reader displays the
/// effective column, and the target must read right from the moment the fold
/// commits, not from its next derive.
pub(crate) fn carry_hand_values(
    conn: &Connection,
    into_work: i64,
    from: &HandValues,
    into: &HandValues,
) -> Result<usize, String> {
    let mut carried = 0;
    if let (Some(title), None) = (&from.title, &into.title) {
        conn.execute(
            "UPDATE work SET title_hand = ?1, title = ?1 WHERE id = ?2",
            rusqlite::params![title, into_work],
        )
        .map_err(|e| format!("carrying a hand title onto work {into_work}: {e}"))?;
        carried += 1;
    }
    if let (Some(volume), None) = (from.volume, into.volume) {
        conn.execute(
            "UPDATE work SET volume_hand = ?1, volume = ?1 WHERE id = ?2",
            rusqlite::params![volume, into_work],
        )
        .map_err(|e| format!("carrying a hand volume onto work {into_work}: {e}"))?;
        carried += 1;
    }
    if let (Some(series), None) = (from.series, into.series) {
        conn.execute(
            "UPDATE work SET series_id_hand = ?1, series_id = ?1 WHERE id = ?2",
            rusqlite::params![series, into_work],
        )
        .map_err(|e| format!("carrying a hand series onto work {into_work}: {e}"))?;
        carried += 1;
    }
    Ok(carried)
}

/// Move every reader row off `from_work` onto `into_work` and delete
/// `from_work`.
///
/// Returns [`Outcome::Refused`] — nothing moved, nothing deleted — on seven
/// counts, each read before the first move into `into_work`, so that a refusal
/// costs the database nothing however long the list grows:
///
/// 1. **`from_work == into_work`.** Every edition would map to itself, every
///    move would be a no-op, and the `DELETE` would take the work whole; the
///    body's first statement says why the guard is here, not only in `derive`.
/// 2. **An edition of `from_work` with no digest-identical counterpart on
///    `into_work`.** `derive::superseded` guarantees that the *set* of digests
///    is covered, not that the editions line up: a work holding `[X, Y]` as
///    one edition, against a target holding `[X]` and `[Y]` as two, satisfies
///    that rule and is mappable by nothing. Half a fold would be worse than
///    none, and a scan that died of one unfoldable work would be worse than
///    both. A chapter entry maps onto a superset too, unless it holds truth.
/// 3. **A reader row on an edition key `from_work` does not hold and
///    `into_work` does, its page shown by no one edition of `from_work`** — see
///    [`stranded`], also for why others are carried. This is the one arm about
///    a *row* rather than an edition: the module's guarantee is per row.
/// 4. **A row the fold would leave naming another page** — see [`plan_slots`].
///    A `progress` or `note` slot, on either work, whose page or half has no
///    slot on the surviving edition, and an alignment `into_work` already holds
///    that the spread flags this fold writes would have pair other pages. O121.
/// 5. **One note id held by one reader on both works, with two copies that
///    differ** — see [`shared_note_ids`]. `note`'s key is
///    `(user_id, work_id, id)` and migration 5 widened it to that
///    *specifically to permit* this state, so [`move_notes`]' bare `UPDATE`
///    collides on a shape the schema calls supported. Refused rather than
///    re-keyed: the id is one the reader's own sidecar names, and rewriting it
///    silently is worse than declining. **Copies that agree in every column
///    a reader can see are not refused (O78)**: they are one note, and the
///    superseded work's copy is dropped — after the last check below, so that
///    a fold refused over anything has written nothing — and counted in
///    [`Moved::dropped_notes`].
/// 6. **Ground truth meeting on one target edition that cannot be given one
///    provenance** — see [`truth_provenance_clashes`]. Identical `member`
///    digests do not imply identical `truth_member` digests, and moving boxes
///    under the wrong provenance records them as fresh when they are stale. Two
///    *different* lists meeting is one half of it. The other is a side holding
///    boxes and **no** list, which the fold would otherwise hand the other
///    side's — a claim those boxes never had.
/// 7. **A hand-set title, volume or series both works hold, with two values**
///    — see [`hand_clashes`]; one only `from_work` holds is carried. Neither
///    applies from a chapter entry to a volume's work: its values name the entry.
///
/// **Arms 4 to 7 refuse over a state neither side can be told to fix from
/// here, which is the point.** Each leaves the duplicate work visibly
/// standing, which an operator can act on, where a note on the wrong page, a
/// re-keyed note, a mis-attributed box or an overwritten title is not.
///
/// # Errors
///
/// Returns an error if SQLite fails, if `project::sidecar` refuses either work
/// (both are read whole through it), or if a `progress` or `note` row it reads
/// has an anchor with some but not all of `at_sha256`, `at_nth` and `at_page`
/// set, or a half with none of them. A fold it declines to make is not one of
/// those; see [`Outcome`].
pub fn absorb(conn: &Connection, from_work: i64, into_work: i64) -> Result<Outcome, String> {
    // **The invariant lives where the delete is.** Handed one id twice, every
    // edition maps to itself, every move below is a no-op, and the `DELETE`
    // then takes that work with everything on it. `derive` never asks for it
    // — `superseded` skips a candidate its own `written` set holds — but that
    // is a guard in another module, in a function this one never calls, and
    // this module is `pub`. For code that deletes a `work` row, "no caller
    // does that" is not the same as "this cannot happen".
    if from_work == into_work {
        return Ok(Outcome::Refused(format!(
            "work {from_work} cannot be folded into itself; nothing was moved and nothing \
             was deleted",
        )));
    }

    // **Opened before the mapping is read, not after it.** Every decision
    // below is taken from rows, and the delete at the end acts on them; a map
    // computed outside the transaction would be a decision about a state the
    // transaction never saw. Rolled back by `Transaction`'s own `Drop` on
    // every early return, which is what makes the refusal arm cost nothing.
    //
    // `crate::Nested`, not `unchecked_transaction` directly, for
    // `preview::preview`'s sake — see that type's own doc. `derive` calls
    // this once per fold `superseded` finds, and a preview wraps a whole
    // `derive_with` pass in a transaction of its own so the whole thing
    // rolls back together; a plain `BEGIN` here would refuse the moment that
    // outer transaction is already open.
    let tx = crate::Nested::open(conn, "fold_absorb")
        .map_err(|e| format!("starting the fold transaction for work {from_work}: {e}"))?;

    let Mapped {
        map,
        onto_spares,
        renumbered,
    } = edition_map(&tx, from_work, into_work)?;
    let unmapped: Vec<String> = edition_keys(&tx, from_work)?
        .into_iter()
        .filter(|key| !map.contains_key(key))
        .collect();
    if !unmapped.is_empty() {
        // `edition(s)` rather than a singular/plural switch: the switch would
        // be a branch no assertion could reach without a fixture built to
        // reach it, which is a test written for a comma.
        return Ok(Outcome::Refused(format!(
            "work {from_work} holds edition(s) `{}` with no digest-identical edition on \
             work {into_work}; nothing was moved and nothing was deleted",
            unmapped.join("`, `"),
        )));
    }

    // **Per row, not per table** — see `stranded`. Every mover below is
    // keyed on a `from_key` out of `carried`, so a reader row naming a key
    // that is not in it is moved by nothing, counted by nothing and taken by
    // the `DELETE`. Checked after the unmapped-editions arm above so that a
    // key the work *does* hold is reported as the mapping failure it is,
    // rather than as a stranded row. Those that name a page an edition shows
    // are on that edition first; counted before, as that can give a place up.
    let offered = positions_on(&tx, from_work)?;
    let given_up = settle_waiting(&tx, from_work, &stranded(&tx, from_work, &map)?)?;
    let theirs = edition_keys(&tx, into_work)?;
    let (stranded, waiting): (Stranded, Stranded) = stranded(&tx, from_work, &map)?
        .into_iter()
        .partition(|(key, _)| theirs.contains(key));
    // Each key a reader row may stand on, with the key it goes to: `map`'s,
    // and those of the rows that wait. What reads or writes an edition keeps
    // to `map`, as neither work has one of a waiting row's key.
    let mut carried = map.clone();
    carried.extend(waiting.into_keys().map(|key| (key.clone(), key)));
    if !stranded.is_empty() {
        let rows: usize = stranded.values().flatten().map(|(_, count)| count).sum();
        let named: Vec<String> = stranded
            .iter()
            .map(|(key, tables)| {
                let tables: Vec<String> = tables
                    .iter()
                    .map(|(table, count)| format!("{count} {table}"))
                    .collect();
                format!("`{key}` ({})", tables.join(", "))
            })
            .collect();
        return Ok(Outcome::Refused(format!(
            "work {from_work} carries {rows} reader row(s) on edition key(s) it does not \
             hold — {}; nothing was moved and nothing was deleted",
            named.join(", "),
        )));
    }

    let from_is_entry = is_entry(&tx, from_work)?;
    let entry_into_volume = from_is_entry
        && tx
            .query_row(
                "SELECT volume IS NOT NULL AND chapter_entry = 0 FROM work WHERE id = ?1",
                [into_work],
                |row| row.get::<_, bool>(0),
            )
            .map_err(|e| format!("reading whether work {into_work} is a volume: {e}"))?;
    if entry_into_volume && (given_up || competing_positions(&tx, from_work, into_work, &carried)?)
    {
        return Ok(Outcome::EntryProgressConflict(format!(
            "folding chapter entry {from_work} into volume work {into_work} would leave two \
             reading positions on one reader's edition; nothing was moved and nothing was deleted",
        )));
    }

    // **Every slot placed before anything is compared or written.** After
    // `stranded`, so every reader row still on `from_work` is on a key the map
    // holds, or waits and keeps its slot; before the shared-note read, which
    // compares two copies where each will stand rather than as stored. See
    // `plan_slots`.
    let plan = plan_slots(&tx, from_work, into_work, &map, &onto_spares, &renumbered)?;
    let unplaced = unplaceable(&tx, from_work, into_work, &plan)?;
    if !unplaced.is_empty() {
        let (rows, named) = unplaceable_summary(&unplaced);
        // Only an entry's edition renumbered onto a superset has a slot past
        // its end that names another page.
        let past_end = if plan.renumbered.is_empty() {
            ""
        } else {
            ", or a row past the end of an entry's edition would name a page of the \
             superset it maps onto"
        };
        return Ok(Outcome::Refused(format!(
            "folding work {from_work} into work {into_work} would leave {rows} row(s) naming \
             another page — {named}; the two works' editions do not present those pages as the same \
             slots, and no slot on the surviving edition names the same page and \
             half{past_end}; nothing was moved and nothing was deleted",
        )));
    }

    // **After `stranded`, and that ordering is what makes the read exact.**
    // Every note still on `from_work` here is on a key `carried` holds, so the
    // whole-work read below is asking about exactly the rows `move_notes` is
    // about to carry across — no per-edition loop, and nothing missed.
    //
    // **Only the ids whose copies differ refuse.** Copies identical in every
    // column a reader can see are one note and are dropped from the source
    // further down — after the last refusal, not here, so that a fold refused
    // over one conflicting id has written nothing, identical copies included.
    let shared = shared_note_ids(&tx, from_work, into_work, &carried, &plan)?;
    let conflicting = &shared.conflicting;
    if !conflicting.is_empty() {
        // **A count and the first few, not the whole list.** The realistic
        // instance is a reader who imported one `taiyaku.notes.json` against
        // both works — `shared_note_ids`' own rationale names that route —
        // and that shares *every* id in the document: hundreds of ULIDs on
        // one line, which `DeriveReport::unfoldable` then carries into
        // `derive_summary`'s single line of output. A few are enough to go
        // and grep for; the count is what says how large the overlap is.
        const SHOWN: usize = 3;
        let listed: Vec<&str> = conflicting.iter().take(SHOWN).map(String::as_str).collect();
        let rest = conflicting.len() - listed.len();
        let and_more = if rest > 0 {
            format!(" and {rest} more")
        } else {
            String::new()
        };
        return Ok(Outcome::Refused(format!(
            "one reader holds {} note id(s) on both work {from_work} and work \
             {into_work} whose two copies differ — `{}`{and_more}; moving them would \
             collide on `note`'s (user_id, work_id, id) key, and choosing one copy over \
             the other, or re-keying an id the reader's own sidecar names, is not this \
             fold's to do; nothing was moved and nothing was deleted",
            conflicting.len(),
            listed.join("`, `"),
        )));
    }

    let clashing = truth_provenance_clashes(&tx, from_work, into_work, &carried)?;
    if !clashing.is_empty() {
        // The reason travels with the key because the two arms are two
        // different things to go and look at: one is two labellers
        // disagreeing about the art, the other is boxes with no record of
        // what they were drawn against at all.
        let named: Vec<String> = clashing
            .iter()
            .map(|(key, why)| format!("`{key}` ({why})"))
            .collect();
        return Ok(Outcome::Refused(format!(
            "the ground truth meeting on edition(s) {} of work {into_work} cannot be \
             given one provenance; moving the boxes would record them as drawn against \
             archives they never saw; nothing was moved and nothing was deleted",
            named.join(", "),
        )));
    }
    // Truth names its pages by index and its archives by list, and a superset
    // holds other members around the source's: neither stands as it is there.
    for key in &renumbered {
        if has_truth_pages(&tx, from_work, key)?
            || !truth_provenance(&tx, from_work, key)?.is_empty()
        {
            return Ok(Outcome::Refused(format!(
                "work {from_work}'s edition `{key}` holds ground truth numbered by its own \
                 pages, which stand at other pages of work {into_work}'s; nothing was moved \
                 and nothing was deleted",
            )));
        }
    }

    // **Read with the other refusals, written just before the delete.** Both
    // works' values are read here, while the read can still refuse at the
    // cost of nothing; the carry below acts on these same values, and nothing
    // between here and there writes `work`.
    let from_hand = hand_values(&tx, from_work)?;
    let into_hand = hand_values(&tx, into_work)?;
    // An entry's hand title, number and series name the entry, not the volume
    // its chapters went into: carried, they would retitle, renumber or move
    // the volume, and any of them would hold its files against content joins
    // (`derive::joins::held`) on a value no admin set for it. So none carries
    // into a volume's work (the carry below), and none can clash with its own.
    let clashes = if entry_into_volume {
        Vec::new()
    } else {
        hand_clashes(&tx, from_work, into_work, &from_hand, &into_hand)?
    };
    if !clashes.is_empty() {
        return Ok(Outcome::Refused(format!(
            "work {from_work} and work {into_work} hold different hand-set values — {}; \
             keeping either would discard a person's answer about the other, which is not \
             this fold's to choose; nothing was moved and nothing was deleted",
            clashes.join(", "),
        )));
    }

    // **The identical note copies go first, and only now.** After the last
    // refusal above, so every refusal is still a `SELECT` and a fold refused
    // over one conflicting id has not touched the identical ones beside it;
    // before `move_notes`, whose `UPDATE` would otherwise collide on exactly
    // these ids. See `shared_note_ids` for what "identical" is.
    let mut moved = Moved {
        dropped_notes: drop_identical_notes(&tx, from_work, &shared.identical)?,
        uncarried_alignments: plan.uncarried,
        ..Moved::default()
    };

    // **The flags, then `into_work`'s own rows, then `from_work`'s, then the
    // alignments — and every one of them before the move loop.** The flags
    // are what the new sequences were built from. The target's own rows are
    // placed while they are still the only rows on those editions: once a
    // carried row has moved onto one, a rewrite keyed on the edition would
    // place it a second time. See `plan_slots`.
    write_spreads(&tx, into_work, &plan)?;
    resequence_rows(&tx, into_work, Side::Target, &plan)?;
    resequence_rows(&tx, from_work, Side::Source, &plan)?;
    carry_alignments(&tx, from_work, into_work, &plan)?;

    // **The two halves of the position identity, each read before the first
    // write to its work.** Other works hold positions too, but this fold writes
    // none of theirs; so `offered + held` is what it is about, and the same read
    // of `into_work` afterwards is what exists then. The difference is every
    // position the fold destroyed on either side, whichever side lost it and
    // whichever edition key sorted first — see `Moved::lost_positions` for why a
    // per-edition `offered - landed` could not say that.
    let held = positions_on(&tx, into_work)?;

    for (from_key, into_key) in &carried {
        moved.positions += move_positions(&tx, from_work, into_work, from_key, into_key)?;
        moved.notes += move_notes(&tx, from_work, into_work, from_key, into_key)?;
        let (pages, collisions) = move_truth(&tx, from_work, into_work, from_key, into_key)?;
        moved.truth_pages += pages;
        moved.collisions += collisions;
        moved.aliases += move_aliases(&tx, from_work, into_work, from_key, into_key)?;
    }
    // An entry's chapter that is a spare there opens the shown copy's pages,
    // wherever the chapters before it now end.
    if from_is_entry {
        for key in onto_spares.iter().filter_map(|key| map.get(key)) {
            follow(&tx, (into_work, key), &[], How::MoveChapter)?;
        }
    }
    // Equal slot sequences can still divide their pages among members differently.
    // A waiting row keeps its evidence, as no edition is there to judge it by.
    for key in map.values().collect::<BTreeSet<_>>() {
        keep_position_end_identity(&tx, into_work, key, None)?;
    }

    // `saturating_sub` rather than a bare `-`, and it can only ever be a
    // no-op: nothing in the loop above inserts a row that neither side
    // offered, so `after <= offered + held` holds. It is here so that a later
    // statement breaking that invariant reports `0` rather than panicking
    // inside a function that deletes a work.
    let after = positions_on(&tx, into_work)?;
    moved.lost_positions = (offered + held).saturating_sub(after);

    // Counted while the rows are still there, which is the only moment they
    // can be counted at all. A spread flag of an edition mapped onto a spare
    // is one too: [`plan_slots`] does not carry it.
    moved.discarded = discarded(&tx, from_work, None)?;
    for key in onto_spares.iter().chain(&renumbered) {
        let spreads: i64 = tx
            .query_row(
                "SELECT count(*) FROM page_flag JOIN edition ON edition.id = page_flag.edition_id
                  WHERE edition.work_id = ?1 AND edition.key = ?2 AND page_flag.kind = 'spread'",
                rusqlite::params![from_work, key],
                |row| row.get(0),
            )
            .map_err(|e| format!("counting the spread flags of `{key}`: {e}"))?;
        moved.discarded += usize::try_from(spreads).unwrap_or(usize::MAX);
    }

    // **Before the delete, which cascades to `from_work`'s marker.** A value
    // carried out of a work whose document held it must reach the target's
    // document, or a rebuild from the files loses it. `derive` saves that
    // document after a carry where it may write files. Where it may not, the
    // armed marker makes the target owe one: `hand::reconcile` writes it if
    // missing, and reports it stale if present. A target that took nothing
    // owes no new document.
    //
    // An entry's values never carry into a volume's work: see the clash check.
    if !entry_into_volume {
        moved.hand_carried = carry_hand_values(&tx, into_work, &from_hand, &into_hand)?;
    }
    if moved.hand_carried > 0 && crate::migrate::absorbed(&tx, from_work, crate::migrate::LIBRARY)?
    {
        crate::migrate::record_absorbed(&tx, into_work, crate::migrate::LIBRARY, true)?;
    }

    // Artwork at either scope describes the entry, not the volume it joins.
    if !entry_into_volume {
        carry_work_custom_cover(
            &tx,
            from_work,
            into_work,
            &mut moved.superseded_custom_covers,
        )?;
        for (from_key, into_key) in &map {
            carry_edition_custom_cover(
                &tx,
                from_work,
                into_work,
                from_key,
                into_key,
                &mut moved.superseded_custom_covers,
            )?;
        }
    }

    // **Last, and only after every move above.** `progress`, `note`,
    // `truth_page`, `truth_box` and `truth_member` all reference `work(id)
    // ON DELETE CASCADE`; a delete before the moves takes every one of them,
    // and the moves are not recoverable from anything else — a reading
    // position and a note have no file on disk behind them for a scanned
    // work. This statement being the last one in the transaction is the whole
    // of the safety argument.
    tx.execute("DELETE FROM work WHERE id = ?1", [from_work])
        .map_err(|e| format!("deleting the superseded work {from_work}: {e}"))?;
    tx.commit()
        .map_err(|e| format!("committing the fold of work {from_work}: {e}"))?;
    Ok(Outcome::Folded(moved))
}

/// Move edition `key`'s reader state off `from_work` onto the edition under
/// the same key on `into_work`, then delete it from `from_work`: a join or a
/// Split whose old work keeps other editions, which [`absorb`] cannot take.
/// Refused, nothing written, when the works are one, when `key` holds a
/// `book_pin` (it names blocks of the old hub), and as [`absorb`] refuses
/// unplaceable slots, broken target alignments, differing note copies, and
/// clashing truth. Spreads carry and rows resequence through [`plan_slots`];
/// solver alignments naming `key` go, and hand ones stay, counted.
///
/// # Errors
///
/// As [`absorb`].
pub(crate) fn move_edition(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    key: &str,
) -> Result<Outcome, String> {
    // Handed one work twice, every row would be copied onto itself, then deleted.
    if from_work == into_work {
        return Ok(Outcome::Refused(format!(
            "edition `{key}` of work {from_work} cannot be moved onto its own work; nothing \
             was moved and nothing was deleted",
        )));
    }
    let tx = crate::Nested::open(conn, "fold_move_edition")
        .map_err(|e| format!("starting the move of edition `{key}` off work {from_work}: {e}"))?;

    let pinned: bool = tx
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM book_pin WHERE work_id = ?1 AND edition = ?2)",
            rusqlite::params![from_work, key],
            |row| row.get(0),
        )
        .map_err(|e| {
            format!("reading whether edition `{key}` of work {from_work} is pinned: {e}")
        })?;
    if pinned {
        return Ok(Outcome::Refused(format!(
            "edition `{key}` of work {from_work} holds a book pin naming blocks of its own \
             work's hub, which cannot follow it to work {into_work}; nothing was moved and \
             nothing was deleted",
        )));
    }

    let map = BTreeMap::from([(key.to_string(), key.to_string())]);
    let plan = plan_slots(
        &tx,
        from_work,
        into_work,
        &map,
        &BTreeSet::new(),
        &BTreeSet::new(),
    )?;
    let unplaced = unplaceable(&tx, from_work, into_work, &plan)?;
    if !unplaced.is_empty() {
        let (rows, named) = unplaceable_summary(&unplaced);
        return Ok(Outcome::Refused(format!(
            "moving edition `{key}` of work {from_work} onto work {into_work} would leave \
             {rows} row(s) naming another page — {named}; the two works' editions do not \
             present those pages as the same slots, and no slot on the surviving edition \
             names the same page and half; nothing was moved and nothing was deleted",
        )));
    }
    let shared = shared_note_ids(&tx, from_work, into_work, &map, &plan)?;
    if let Some(id) = shared.conflicting.first() {
        return Ok(Outcome::Refused(format!(
            "one reader holds {} note id(s) on both work {from_work} and work {into_work} \
             whose two copies differ, `{id}` first; nothing was moved and nothing was deleted",
            shared.conflicting.len(),
        )));
    }
    if let Some((_, why)) = truth_provenance_clashes(&tx, from_work, into_work, &map)?.first() {
        return Ok(Outcome::Refused(format!(
            "the ground truth meeting on edition `{key}` ({why}) of work {into_work} cannot \
             be given one provenance; nothing was moved and nothing was deleted",
        )));
    }

    let mut moved = Moved {
        dropped_notes: drop_identical_notes(&tx, from_work, &shared.identical)?,
        ..Moved::default()
    };
    write_spreads(&tx, into_work, &plan)?;
    resequence_rows(&tx, into_work, Side::Target, &plan)?;
    resequence_rows(&tx, from_work, Side::Source, &plan)?;
    let offered: usize = tx
        .query_row(
            "SELECT count(*) FROM progress WHERE work_id = ?1 AND edition = ?2",
            rusqlite::params![from_work, key],
            |row| row.get::<_, i64>(0),
        )
        .map_err(|e| format!("counting the positions on edition `{key}`: {e}"))
        .and_then(|count| usize::try_from(count).map_err(|e| format!("counting: {e}")))?;
    let held = positions_on(&tx, into_work)?;
    moved.positions = move_positions(&tx, from_work, into_work, key, key)?;
    keep_position_end_identity(&tx, into_work, key, None)?;
    moved.notes = move_notes(&tx, from_work, into_work, key, key)?;
    (moved.truth_pages, moved.collisions) = move_truth(&tx, from_work, into_work, key, key)?;
    moved.aliases = move_aliases(&tx, from_work, into_work, key, key)?;
    moved.lost_positions = (offered + held).saturating_sub(positions_on(&tx, into_work)?);

    // These name the work and the key, not the edition, so the edition's delete
    // below takes none of them.
    for table in [
        "progress",
        "truth_box",
        "truth_page",
        "truth_member",
        "stamp_alias",
    ] {
        tx.execute(
            &format!("DELETE FROM {table} WHERE work_id = ?1 AND edition = ?2"),
            rusqlite::params![from_work, key],
        )
        .map_err(|e| format!("deleting the moved `{table}` rows off work {from_work}: {e}"))?;
    }
    let naming: usize = tx
        .query_row(
            "SELECT count(*) FROM alignment WHERE work_id = ?1 AND ?2 IN (from_key, to_key)",
            rusqlite::params![from_work, key],
            |row| row.get::<_, i64>(0),
        )
        .map_err(|e| format!("counting the alignments naming `{key}`: {e}"))
        .and_then(|count| usize::try_from(count).map_err(|e| format!("counting: {e}")))?;
    let deleted = tx
        .execute(
            "DELETE FROM alignment
              WHERE work_id = ?1 AND ?2 IN (from_key, to_key) AND by = 'solver'
                AND NOT EXISTS (SELECT 1 FROM run
                                 WHERE run.alignment_id = alignment.id AND run.by = 'hand')",
            rusqlite::params![from_work, key],
        )
        .map_err(|e| format!("deleting the solver's alignments naming `{key}`: {e}"))?;
    moved.uncarried_alignments = naming.saturating_sub(deleted);
    // What the edition's delete takes that nothing moved, counted while it stands.
    moved.discarded = discarded(&tx, from_work, Some(key))?;
    carry_edition_custom_cover(
        &tx,
        from_work,
        into_work,
        key,
        key,
        &mut moved.superseded_custom_covers,
    )?;

    tx.execute(
        "DELETE FROM edition WHERE work_id = ?1 AND key = ?2",
        rusqlite::params![from_work, key],
    )
    .map_err(|e| format!("deleting edition `{key}` off work {from_work}: {e}"))?;
    tx.commit()
        .map_err(|e| format!("committing the move of edition `{key}` off work {from_work}: {e}"))?;
    Ok(Outcome::Folded(moved))
}

/// A reader's place, carried across with its history.
///
/// `completed_at` and `read_count` come too: they are facts about reading
/// this rendition, and the rendition is what moved. 001's own comment calls
/// them "behavioural data with NOTHING to backfill", so leaving them behind
/// would be the fold quietly resetting a finished re-read.
///
/// **The conflict is reachable, by two routes this module documents itself.**
/// [`edition_map`] is explicitly non-injective, so two editions of `from_work`
/// over identical digests both land on the one edition of `into_work` inside a
/// single fold and the second `INSERT` meets the first; and `progress.edition`
/// has no foreign key to `edition(key)` — the fact [`stranded`] rests on — so
/// `into_work` can already carry a grandfathered row under the mapped key.
///
/// **Counted rather than refused, and the grandfathered row is why that is not
/// a choice.** A refusal would need to tell the two apart: a target row that is
/// a genuine reading of the mapped edition, where "newer wins" is the right
/// answer, and one grandfathered under a key whose edition this derive has only
/// just created, where the surviving slot means nothing. Nothing in the schema
/// separates them. [`stranded`]'s test cannot be turned on the target either:
/// `into_key` is drawn from `into_work`'s own `edition` table by
/// [`edition_map`], so a target row under the mapped key is never a row on a
/// key the work does not hold, and the blanket version of it would refuse every
/// fold into a target carrying any grandfathered row, a state `taiyaku-serve`'s
/// `notes` module *deliberately supports*. That would be a narrowing that
/// defeats the fold while looking like safety. So the loss is made visible
/// instead, which is what the module asks of every derived thing it declines
/// to move.
///
/// **So the loss is counted, and not here.** `execute` returns rows actually
/// written, so this function can report how many times it wrote and nothing
/// more: the `WHERE excluded.updated > progress.updated` makes the source's row
/// a silent no-op when the target's is newer, and the `DO UPDATE` makes the
/// target's row a silent casualty when the source's is. Neither is visible in a
/// per-edition subtraction — two source editions landing on one target row
/// report `changes = 1` each, `offered - landed = 0` each, with a position
/// gone. [`absorb`] therefore counts positions as a whole-fold identity across
/// every call to this function; see [`Moved::lost_positions`] for the
/// arithmetic. "Newer wins" itself stays: a slot number is not mergeable, and
/// the later reading is the one somebody is in the middle of.
///
/// **On a conflict the newer row wins entire, history and page included**, so
/// the `DO UPDATE` sets every column the insert names past the key. `slot` and
/// `updated` alone would make a row belonging to neither reading: the source's
/// place under the target's re-read count or `at_` columns (O244).
fn move_positions(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    from_key: &str,
    into_key: &str,
) -> Result<usize, String> {
    // The `at_` columns are named in both lists: one the insert leaves out is
    // NULL on the row it writes, and the moved place loses its page (O244).
    // They are copied as they stand, since `edition_map` pairs editions of
    // the same digests in the same order, or an entry's onto one holding each
    // copy of its digests as the same copy.
    conn.execute(
        "INSERT INTO progress
           (user_id, work_id, edition, slot, updated, completed_at, read_count,
            at_sha256, at_nth, at_page, at_half, end_observation, save_id)
         SELECT user_id, ?2, ?4, slot, updated, completed_at, read_count,
                at_sha256, at_nth, at_page, at_half, end_observation, save_id
           FROM progress WHERE work_id = ?1 AND edition = ?3
         ON CONFLICT(user_id, work_id, edition) DO UPDATE SET
           slot = excluded.slot,
           updated = excluded.updated,
           completed_at = excluded.completed_at,
           read_count = excluded.read_count,
           at_sha256 = excluded.at_sha256,
           at_nth = excluded.at_nth,
           at_page = excluded.at_page,
           at_half = excluded.at_half,
           end_observation = excluded.end_observation,
           save_id = excluded.save_id
         WHERE excluded.updated > progress.updated",
        rusqlite::params![from_work, into_work, from_key, into_key],
    )
    .map_err(|e| format!("moving positions off work {from_work}: {e}"))
}

// A fold can keep a resume position using a whole-page or spare-copy fallback.
// The original observation can only be kept on the content it actually named.
// `readers`, where given, are the only readers whose rows are checked: a
// per-row move writes no row it did not carry, and a row already on the
// edition keeps evidence that would name its page again if the layout returns.
pub(crate) fn keep_position_end_identity(
    conn: &Connection,
    work: i64,
    key: &str,
    readers: Option<&BTreeSet<i64>>,
) -> Result<(), String> {
    let failed = |e| format!("keeping observed ends on `{key}` of work {work}: {e}");
    let marked = conn
        .prepare(
            "SELECT user_id, at_sha256, at_nth, at_page, at_half, end_observation
               FROM progress WHERE work_id = ?1 AND edition = ?2 AND end_observation IS NOT NULL",
        )
        .and_then(|mut statement| {
            statement
                .query_map(rusqlite::params![work, key], |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        at_columns(row, 1)?,
                        EndObservation::from_column(row, 5)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .map_err(failed)?;
    let marked: Vec<_> = marked
        .into_iter()
        .filter(|(user, ..)| readers.is_none_or(|readers| readers.contains(user)))
        .collect();
    if marked.is_empty() {
        return Ok(());
    }
    let layout = crate::project::layout(conn, work, key)?;
    for (user, columns, end) in marked {
        let at = anchor(columns, Table::Progress, work, key)?;
        let unchanged =
            layout
                .as_ref()
                .zip(end.as_ref())
                .is_some_and(|((edition, reading), end)| match end {
                    EndObservation::Comic { at: seen } => {
                        at.as_ref() == Some(seen)
                            && match edition.slot_of(seen, *reading) {
                                // A whole page now a spread is still all it named.
                                Some(SlotOf::Exact(_) | SlotOf::Widened(_)) => true,
                                Some(SlotOf::PageOnly(_)) | None => false,
                            }
                    }
                    EndObservation::Epub { revision } => edition.members.iter().any(|member| {
                        EndObservation::epub_revision(&member.sha256, member.pages) == *revision
                    }),
                });
        if !unchanged {
            conn.execute(
                "UPDATE progress SET end_observation = NULL
                  WHERE work_id = ?1 AND edition = ?2 AND user_id = ?3",
                rusqlite::params![work, key, user],
            )
            .map_err(failed)?;
        }
    }
    Ok(())
}

/// Compare the keys the positions would have after the fold, including two
/// source editions that both map onto the same target edition.
fn competing_positions(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    map: &BTreeMap<String, String>,
) -> Result<bool, String> {
    let failed =
        |e| format!("reading competing positions on works {from_work} and {into_work}: {e}");
    let mut stmt = conn
        .prepare("SELECT work_id, user_id, edition FROM progress WHERE work_id IN (?1, ?2)")
        .map_err(failed)?;
    let mut rows = stmt.query([from_work, into_work]).map_err(failed)?;
    let mut landed = BTreeSet::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let work: i64 = row.get(0).map_err(failed)?;
        let user: i64 = row.get(1).map_err(failed)?;
        let edition: String = row.get(2).map_err(failed)?;
        if work == from_work {
            // [`absorb`] already refused a source position on any other key.
            if let Some(key) = map.get(&edition)
                && !landed.insert((user, key.clone()))
            {
                return Ok(true);
            }
        } else if !landed.insert((user, edition)) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// How many reading positions one work carries, over every edition key.
///
/// **Over the whole work rather than one edition**, which is what makes
/// [`Moved::lost_positions`] an identity rather than a sum of per-edition
/// guesses: a row on a key no `into_key` names is untouched by every
/// statement in the move loop, so it appears in the before and after readings
/// both and cancels itself out.
fn positions_on(conn: &Connection, work_id: i64) -> Result<usize, String> {
    let count: i64 = conn
        .query_row(
            "SELECT count(*) FROM progress WHERE work_id = ?1",
            [work_id],
            |row| row.get(0),
        )
        .map_err(|e| format!("counting the reading positions on work {work_id}: {e}"))?;
    usize::try_from(count).map_err(|e| format!("counting the reading positions: {e}"))
}

/// Notes, with the edition string rewritten.
///
/// **The rewrite is the whole of this function's risk.** An `UPDATE` that moved
/// `work_id` alone would be accepted by every constraint in the schema —
/// landing a note about a colour page on the monochrome archive at the same
/// slot number, with nothing saying so. `truth_member`'s own schema comment
/// calls this the sharpest form of the problem in the project. `fold::tests`'s
/// `a_moved_note_names_the_edition_that_holds_its_archive` is the only thing
/// that catches it.
///
/// **The id being a ULID does not mean nothing collides.** `note`'s key is
/// `(user_id, work_id, id)` and migration 5 widened it to that *deliberately to
/// permit* one reader holding one id on two works — its rationale names the
/// routes, "copying a `taiyaku.notes.json` between volumes, or importing one
/// sidecar against two works", and a fold pair is by construction two works
/// over the same volume. The `UPDATE` below then fails outright, so [`absorb`]
/// reads for that state first: it refuses where the two copies differ, and
/// where they agree in every column a reader can see it has already dropped
/// the source's copy by the time this runs, so nothing here collides; see
/// [`shared_note_ids`] and [`drop_identical_notes`].
fn move_notes(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    from_key: &str,
    into_key: &str,
) -> Result<usize, String> {
    conn.execute(
        "UPDATE note SET work_id = ?2, edition = ?4
          WHERE work_id = ?1 AND edition = ?3",
        rusqlite::params![from_work, into_work, from_key, into_key],
    )
    .map_err(|e| format!("moving notes off work {from_work}: {e}"))
}

/// Ground truth: pages, then boxes, then the digests they were drawn against.
///
/// **Delete-and-reinsert, not `UPDATE`, and page rows first.** `truth_box`'s
/// foreign key names `(work_id, edition, page)` with no `ON UPDATE`, so `UPDATE
/// truth_page SET work_id = …` is refused outright, pinned by
/// `truth_page_refuses_to_be_moved_by_update`. The insertion order is
/// `state::put_truth`'s own, which that composite key exists to enforce. The
/// "delete" half is [`absorb`]'s final `DELETE FROM work`: nothing is removed
/// here, so a failure below leaves both copies rather than neither.
///
/// **A page the target already holds stays the target's, and the source's
/// boxes are not added underneath it.** Truth is library-wide with no
/// `user_id`, so "the target already holds this page" means somebody has
/// labelled it, and merging two labellers' boxes onto one page is a different
/// decision from "the target's labelling wins" — not one this fold gets to
/// make. Which pages those are is settled *before* the first insert and kept
/// in hand: a `NOT EXISTS` against `truth_page` would be re-evaluated after
/// the page rows had been written and would then exclude nothing at all.
///
/// `truth_member` is `INSERT OR IGNORE` for the same reason: the target's
/// record of which archives its boxes were drawn against is not overwritten.
///
/// **That `OR IGNORE` is safe only because [`absorb`] has already refused the
/// case where it would matter.** The mapping is by identical digest list, which
/// does not mean that a target holding a `truth_member` row holds the same
/// digests in the same order: [`edition_map`] compares `member.sha256`, the
/// archives as they are now, while `truth_member` is a client-supplied snapshot
/// of what the boxes were *drawn against*, which `state::put_truth` writes
/// verbatim. The two diverging is the whole reason `TruthEdition::is_stale_for`
/// exists. So the divergence is checked for by name and refused before any
/// write; see [`truth_provenance_clashes`]. What reaches this statement is a
/// target that holds the same list or none at all — and, by that guard's second
/// arm, never boxes on either side carrying no list of their own while one is
/// about to come to stand over them. `OR IGNORE` is then exactly right.
///
/// Returns the pages moved and the pages the target already held.
fn move_truth(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    from_key: &str,
    into_key: &str,
) -> Result<(usize, usize), String> {
    let offered = pages_of(conn, from_work, from_key)?;
    let already = pages_of(conn, into_work, into_key)?;

    let mut page_stmt = conn
        .prepare("INSERT INTO truth_page (work_id, edition, page) VALUES (?1, ?2, ?3)")
        .map_err(|e| format!("preparing the truth-page move: {e}"))?;
    // `ORDER BY id`, because rowid order is document order for a page's boxes
    // — `state::truth` reads them back the same way, and its own doc comment
    // is why that is stated rather than inherited.
    let mut box_stmt = conn
        .prepare(
            "INSERT INTO truth_box (work_id, edition, page, x, y, w, h, axis, kind, ignore, text)
             SELECT ?1, ?2, ?3, x, y, w, h, axis, kind, ignore, text
               FROM truth_box WHERE work_id = ?4 AND edition = ?5 AND page = ?3
              ORDER BY id",
        )
        .map_err(|e| format!("preparing the truth-box move: {e}"))?;

    let mut moved = 0;
    let mut collisions = 0;
    for page in offered {
        if already.contains(&page) {
            collisions += 1;
            continue;
        }
        page_stmt
            .execute(rusqlite::params![into_work, into_key, page])
            .map_err(|e| format!("moving truth page {page} off work {from_work}: {e}"))?;
        box_stmt
            .execute(rusqlite::params![
                into_work, into_key, page, from_work, from_key
            ])
            .map_err(|e| format!("moving the boxes on truth page {page}: {e}"))?;
        moved += 1;
    }
    conn.execute(
        "INSERT OR IGNORE INTO truth_member (work_id, edition, ordinal, sha256)
         SELECT ?2, ?4, ordinal, sha256
           FROM truth_member WHERE work_id = ?1 AND edition = ?3",
        rusqlite::params![from_work, into_work, from_key, into_key],
    )
    .map_err(|e| format!("moving truth digests off work {from_work}: {e}"))?;

    Ok((moved, collisions))
}

/// Stamp aliases (O240): a save from a tab opened before a stamp names a digest
/// no member holds any more, and the alias forwards it. The member moves with
/// its edition, so its aliases do; `OR IGNORE` keeps a row the target holds.
fn move_aliases(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    from_key: &str,
    into_key: &str,
) -> Result<usize, String> {
    conn.execute(
        "INSERT OR IGNORE INTO stamp_alias
           (work_id, edition, was_sha256, was_nth, now_sha256, now_nth)
         SELECT ?2, ?4, was_sha256, was_nth, now_sha256, now_nth
           FROM stamp_alias WHERE work_id = ?1 AND edition = ?3",
        rusqlite::params![from_work, into_work, from_key, into_key],
    )
    .map_err(|e| format!("moving stamp aliases off work {from_work}: {e}"))
}

/// Every page somebody has looked at on one work's edition, in page order.
fn pages_of(conn: &Connection, work_id: i64, edition: &str) -> Result<BTreeSet<i64>, String> {
    conn.prepare("SELECT page FROM truth_page WHERE work_id = ?1 AND edition = ?2")
        .and_then(|mut statement| {
            statement
                .query_map(rusqlite::params![work_id, edition], |row| {
                    row.get::<_, i64>(0)
                })?
                .collect::<rusqlite::Result<BTreeSet<i64>>>()
        })
        .map_err(|e| format!("reading truth pages of work {work_id}, edition `{edition}`: {e}"))
}

/// How many rows the final `DELETE` will take that this fold has not moved:
/// all of `from_work`'s, or only edition `key`'s.
///
/// See [`DISCARDED`] for what is in that list and why each entry is counted
/// rather than migrated. The predicates are compile-time constants from that
/// table, not anything a caller supplies.
pub(crate) fn discarded(
    conn: &Connection,
    from_work: i64,
    key: Option<&str>,
) -> Result<usize, String> {
    let mut total: i64 = 0;
    for (table, predicate) in DISCARDED {
        total += conn
            .query_row(
                &format!("SELECT count(*) FROM {table} WHERE {predicate}"),
                rusqlite::params![from_work, key],
                |row| row.get::<_, i64>(0),
            )
            .map_err(|e| format!("counting what the fold discards from `{table}`: {e}"))?;
    }
    usize::try_from(total).map_err(|e| format!("counting what the fold discards: {e}"))
}

fn push_superseded(superseded: &mut Vec<String>, digest: String) {
    if !superseded.contains(&digest) {
        superseded.push(digest);
    }
}

fn carry_work_custom_cover(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    superseded: &mut Vec<String>,
) -> Result<(), String> {
    let from_cover: Option<String> = conn
        .query_row(
            "SELECT custom_cover_sha256 FROM work WHERE id = ?1",
            [from_work],
            |row| row.get(0),
        )
        .map_err(|e| format!("reading work {from_work}'s custom cover: {e}"))?;
    let Some(from_sha) = from_cover else {
        return Ok(());
    };
    let into_cover: Option<String> = conn
        .query_row(
            "SELECT custom_cover_sha256 FROM work WHERE id = ?1",
            [into_work],
            |row| row.get(0),
        )
        .map_err(|e| format!("reading work {into_work}'s custom cover: {e}"))?;
    match into_cover {
        None => {
            conn.execute(
                "UPDATE work SET custom_cover_sha256 = ?1 WHERE id = ?2",
                rusqlite::params![from_sha, into_work],
            )
            .map_err(|e| format!("carrying custom cover onto work {into_work}: {e}"))?;
        }
        Some(into_sha) if into_sha != from_sha => push_superseded(superseded, from_sha),
        Some(_) => {}
    }
    Ok(())
}

fn carry_edition_custom_cover(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    from_key: &str,
    into_key: &str,
    superseded: &mut Vec<String>,
) -> Result<(), String> {
    use rusqlite::OptionalExtension as _;

    let from_cover: Option<String> = conn
        .query_row(
            "SELECT custom_cover_sha256 FROM edition WHERE work_id = ?1 AND key = ?2",
            rusqlite::params![from_work, from_key],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| format!("reading edition `{from_key}` custom cover on work {from_work}: {e}"))?
        .flatten();
    let Some(from_sha) = from_cover else {
        return Ok(());
    };
    let into_cover: Option<Option<String>> = conn
        .query_row(
            "SELECT custom_cover_sha256 FROM edition WHERE work_id = ?1 AND key = ?2",
            rusqlite::params![into_work, into_key],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| {
            format!("reading edition `{into_key}` custom cover on work {into_work}: {e}")
        })?;
    match into_cover {
        Some(None) => {
            conn.execute(
                "UPDATE edition SET custom_cover_sha256 = ?1 WHERE work_id = ?2 AND key = ?3",
                rusqlite::params![from_sha, into_work, into_key],
            )
            .map_err(|e| {
                format!("carrying custom cover onto edition `{into_key}` of work {into_work}: {e}")
            })?;
        }
        Some(Some(into_sha)) if into_sha != from_sha => push_superseded(superseded, from_sha),
        Some(Some(_)) => {}
        None => push_superseded(superseded, from_sha),
    }
    Ok(())
}

#[cfg(test)]
mod tests;
