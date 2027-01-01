//! Reading progress, notes, the labelling truth document and a work's
//! alignments, as rows.
//!
//! `Progress`, `Notes` and `Note` (with notes' own `Region`) live at this
//! crate's root rather than in `taiyaku-serve`, which cannot be the thing this
//! store depends on. `TruthDoc` is in `taiyaku-core`, which this crate
//! depends on.
//!
//! Three merge rules, deliberately different (design §4.3):
//!
//! | Document | Rule |
//! | --- | --- |
//! | progress | later `updated` wins |
//! | notes | union by ULID; per note, later `updated` wins |
//! | truth | whole document, later wins |
//!
//! Only notes' rule has structure worth a pure function to test —
//! [`merge_notes`]. Progress is one row per edition and truth's rule is
//! whole-document last-write-wins because `TruthRegion` has no identity to
//! merge on; both are simple enough to apply inline wherever a caller compares
//! two `updated` timestamps, which is not this module's job.
//!
//! `fold::move_positions` is a conflict resolution over this very table,
//! applying the newer-wins rule tabled above when two works' positions meet on
//! one edition key, and `fold::Moved::lost_positions` counts the reading the
//! loser gives up. The rule is not applied *here*, but it is applied, and
//! by name.
//!
//! [`put_alignments`] is the fourth writer here and belongs to none of those
//! three rules — see its own doc comment for why the document it writes is a
//! different kind of thing, and where its merge rule actually lives.
//!
//! **A position or a note names the page it was written on, beside its
//! slot** (O244): the member's digest, which copy, the page and the half.
//! [`put_progress_at`] and [`put_notes_in`] write them from the layout the
//! slot is numbered in, and [`progress_in`] and [`notes_in`] resolve them
//! against the layout the slot is read in, so a change to the members or
//! spread flags around the page leaves the row on it, unless an earlier copy
//! of its archive goes and the copies renumber (`Edition::slot_of`). The
//! stored slot is the fallback, for a row whose page is gone or unnamed
//! (`resolve_position`, `resolve_note`). A position anchored on a copy its
//! edition does not show, a spare or a copy shown as an edition of its own,
//! opens its page of the copy shown, numbered in the whole copy it names
//! (`past_spares`); a note there is
//! stale at its slot. Only [`progress_anchored_in`] and
//! [`notes_anchored_in`] answer the stored page too, as `at`, for serve (O240).
//!
//! **One layout per request** ([`Numbering`]). A server numbers its reader's
//! slots in its own copy of the work, which trails the store's for a moment
//! after a scan or a removal, so it hands that copy in and a slot is read and
//! anchored in the whole document its reader's view is built from. A caller
//! with no document of its own (import, export) uses the store's.
//!
//! **File I/O, the `ETag` helper, the `Invalid` enum and route-facing
//! validation all stay in `taiyaku-serve`.** This module is rows in, rows out.

use std::borrow::Cow;
use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError};

use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use taiyaku_core::{
    Axis, Direction, Edition, Kind, MemberPage, RegionMember, Sidecar, SlotOf, TruthDoc,
    TruthEdition, TruthRegion,
};

use crate::saves::{self, Knew, KnewClear, SaveId, Verdict};
use crate::{EndObservation, Note, Notes, Position, Progress, Region, TextRange};

// --- progress ----------------------------------------------------------

/// The `ORDER BY` of a reader's positions, `p` the `progress` row: by work,
/// newest first among the editions the work still has, then any on a key a
/// derive retired (`derive::retire`). Such a position shows in no edition, so
/// first it would open the work at its hub's start, and hide the finished mark
/// and the place the reader has under the new key. A work holding only such
/// positions answers the newest of them, so it still counts as begun.
pub(crate) const NEWEST_FIRST: &str = "p.work_id,
                NOT EXISTS (SELECT 1 FROM edition e
                             WHERE e.work_id = p.work_id AND e.key = p.edition),
                p.updated DESC, p.edition";

/// Whether work `work_id` has an edition `key`, as [`NEWEST_FIRST`] asks it.
pub(crate) fn has_edition(conn: &Connection, work_id: i64, key: &str) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM edition WHERE work_id = ?1 AND key = ?2)",
        params![work_id, key],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading whether work {work_id} has an edition `{key}`: {e}"))
}

/// Every position one reader holds on one work, newest first, those on an
/// edition the work no longer has after the rest ([`NEWEST_FIRST`]).
///
/// **A vector rather than an `Option`**: a reader holds a place in each
/// edition of a volume. The head is what a caller wanting "where was I" should
/// take — see `serve`'s `get_progress` and `web/src/api.ts`'s `getProgress`.
///
/// Each slot is the one the position's page shows in the store's layout now,
/// as the module doc says, not necessarily the number stored.
///
/// # Errors
///
/// Returns an error if SQLite fails, if the work's stored reading direction
/// is not one this crate writes, or if a row's anchor has some but not all
/// of `at_sha256`, `at_nth` and `at_page` set, or a half with none of them,
/// a state [`put_progress_at`] cannot write.
pub fn progress(conn: &Connection, work_id: i64, user_id: i64) -> Result<Vec<Position>, String> {
    progress_in(conn, work_id, user_id, Numbering::Store)
}

/// [`progress`], each slot the one the position's page shows in `numbering`.
///
/// # Errors
///
/// As [`progress`].
pub fn progress_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    numbering: Numbering<'_>,
) -> Result<Vec<Position>, String> {
    read_progress(conn, work_id, user_id, numbering, None).map(|mut positions| {
        for position in &mut positions {
            position.at = None;
            position.save = None;
        }
        positions
    })
}

/// [`progress_in`], with each position's `save`, and its `at` the page its row
/// names, as stored, whether or not `numbering` holds it: what serve sends a
/// reader to echo (O240). The unanchored export read carries neither.
///
/// # Errors
///
/// As [`progress`].
pub fn progress_anchored_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    numbering: Numbering<'_>,
) -> Result<Vec<Position>, String> {
    read_progress(conn, work_id, user_id, numbering, None)
}

/// [`progress_anchored_in`] with only evidence that still matches the account's
/// visible content. Restore fallbacks never participate in that decision.
///
/// # Errors
///
/// As [`progress_anchored_in`], or if the current layout cannot be read.
pub fn progress_anchored_for_reader(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    numbering: Numbering<'_>,
    account: &crate::account::Access,
) -> Result<Vec<Position>, String> {
    let _snapshot = crate::one_snapshot(conn)
        .map_err(|e| format!("starting a progress snapshot for work {work_id}: {e}"))?;
    read_progress(conn, work_id, user_id, numbering, Some(account))
}

/// Each position resolved in `numbering`, with the page its row names.
fn read_progress(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    numbering: Numbering<'_>,
    account: Option<&crate::account::Access>,
) -> Result<Vec<Position>, String> {
    let mut statement = conn
        .prepare(&format!(
            "SELECT p.edition, p.slot, p.updated, p.at_sha256, p.at_nth, p.at_page, p.at_half,
                    p.end_observation, p.save_id
               FROM progress p
              WHERE p.work_id = ?1 AND p.user_id = ?2
              ORDER BY {NEWEST_FIRST}"
        ))
        .map_err(|e| format!("preparing the progress read: {e}"))?;
    let rows = statement
        .query_map(params![work_id, user_id], |row| {
            Ok((
                Position {
                    edition: row.get(0)?,
                    slot: row.get(1)?,
                    updated: row.get(2)?,
                    at: None,
                    save: row.get(8)?,
                    end: EndObservation::from_column(row, 7)?,
                },
                AtColumns {
                    sha256: row.get(3)?,
                    nth: row.get(4)?,
                    page: row.get(5)?,
                    half: row.get(6)?,
                },
            ))
        })
        .map_err(|e| format!("reading progress for work {work_id}, user {user_id}: {e}"))?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(|e| format!("reading progress for work {work_id}, user {user_id}: {e}"))?;

    let mut positions = rows
        .into_iter()
        .map(|(mut position, columns)| {
            position.at = at_from_columns(columns).map_err(|e| {
                format!(
                    "the position of user {user_id} on work {work_id}, edition `{}`, has {e}",
                    position.edition
                )
            })?;
            Ok(position)
        })
        .collect::<Result<Vec<_>, String>>()?;
    if let Some(account) = account {
        crate::finished::retain_current_observations(conn, account, work_id, &mut positions)?;
    }

    // The primary key holds one row per edition key, so each layout is read
    // once.
    for position in &mut positions {
        let layout = layout_in(conn, work_id, &position.edition, numbering)?;
        let layout = layout
            .as_ref()
            .map(|(edition, reading)| (edition.as_ref(), *reading));
        let shown = match (layout, position.at.as_ref()) {
            (Some((edition, _)), Some(at)) => {
                past_spares(conn, work_id, &position.edition, edition, at)?
            }
            _ => None,
        };
        position.slot = resolve_position(
            layout,
            position.slot,
            shown.as_ref().or(position.at.as_ref()),
        );
    }
    Ok(positions)
}

/// Record where a reader got to, now.
///
/// The ordinary page turn, and [`put_progress_at`] with no recorded time —
/// see that function for the statement and for everything it promises.
///
/// # Errors
///
/// As [`put_progress_at`].
pub fn put_progress(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
) -> Result<(), String> {
    put_progress_at(conn, work_id, user_id, progress, None, Numbering::Store)
}

/// [`put_progress`], its page found in `numbering`: a server passes the
/// document its reader's slot is numbered in.
///
/// # Errors
///
/// As [`put_progress_at`].
pub fn put_progress_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
    numbering: Numbering<'_>,
) -> Result<(), String> {
    put_progress_at(conn, work_id, user_id, progress, None, numbering)
}

/// The latest mark-as-unread clear id recorded for `(user_id, work_id)`, if any.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn progress_clear_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
) -> Result<Option<String>, String> {
    conn.query_row(
        "SELECT clear_id FROM progress_clear WHERE user_id = ?1 AND work_id = ?2",
        params![user_id, work_id],
        |row| row.get(0),
    )
    .optional()
    .map_err(|e| format!("reading progress clear for work {work_id}, user {user_id}: {e}"))
}

/// Record where a reader got to, at the time the caller names.
///
/// An upsert on `(user_id, work_id, edition)`: it does not touch
/// `completed_at` or `read_count`, which nothing in this module's interface
/// manages. A save without an observation clears any earlier proof.
///
/// **`ON CONFLICT … DO UPDATE` naming the columns a position is made of
/// rather than `INSERT OR REPLACE`, and that is the whole of the promise
/// above.** A REPLACE would clear both columns on every page turn — reading
/// history the schema calls "behavioural data with NOTHING to backfill" — and
/// the two statements are otherwise interchangeable here, `progress` being
/// `WITHOUT ROWID` on `(user_id, work_id, edition)`. `edition` itself is not
/// named in the `DO UPDATE` list: it is part of the conflict target, so
/// assigning it would be assigning a column to itself. Pinned by
/// `put_progress_leaves_completed_at_and_read_count_alone` in
/// this module's `tests.rs`.
///
/// **`updated: None` stamps `datetime('now')`.** `Some` is used by
/// `migrate::apply_progress`,
/// reinstating positions out of a `taiyaku.progress.json` this project
/// exported from this very column. Stamping *those* now lands every position
/// a reader holds in the same second, which collapses [`progress`]'s order to
/// alphabetical — and that head is what `web/src/api.ts`'s `getProgress`
/// resumes into, so a reader 190 slots into `raw-mono` and 2 into `en-alt`
/// reopens in `en-alt`. The document records when each position was reached;
/// honouring it is the difference between restoring a reading and restoring a
/// set of slots.
///
/// **The string is written as given, and it is compared lexically
/// everywhere.** This table's own `ORDER BY`, and
/// `fold::move_positions`' `excluded.updated > progress.updated`, are both
/// string comparisons, so a time in any format but SQLite's own
/// `YYYY-MM-DD HH:MM:SS` sorts against the rest of the column rather than
/// beside it. Nothing here validates that; the one caller passing `Some`
/// reads its value back out of a document written from these rows.
///
/// # Errors
///
/// Returns an error if SQLite fails, or if the work's stored reading
/// direction is not one this crate writes.
pub fn put_progress_at(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
    updated: Option<&str>,
    numbering: Numbering<'_>,
) -> Result<(), String> {
    put_progress_at_with_end(conn, work_id, user_id, progress, updated, numbering, None)
}

/// Save a recorded position with its original evidence, without reinterpreting it.
pub(crate) fn put_progress_at_with_end(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
    updated: Option<&str>,
    numbering: Numbering<'_>,
    end: Option<&EndObservation>,
) -> Result<(), String> {
    let at = progress_anchor(conn, work_id, progress, numbering)?;
    upsert_progress(
        conn,
        work_id,
        user_id,
        progress,
        None,
        updated,
        at.as_ref(),
        end,
    )
}

pub(crate) fn progress_anchor(
    conn: &Connection,
    work_id: i64,
    progress: &Progress,
    numbering: Numbering<'_>,
) -> Result<Option<MemberPage>, String> {
    // The page the slot shows in `numbering` is written beside it on insert
    // and on a page turn alike (O244), all NULL past the end or on an edition
    // the layout does not hold. A `DO UPDATE` without the four would keep the
    // first page a reader stood on, and `progress` would answer it.
    Ok(layout_in(conn, work_id, &progress.edition, numbering)?
        .and_then(|(edition, reading)| edition.member_page(progress.slot, reading)))
}

/// SQL for the id of a save that sent none. Never NULL: a position without an
/// id counts as known ([`saves::judge`]), so any save could replace it.
pub(crate) const RANDOM_SAVE_ID: &str = "lower(hex(randomblob(16)))";

/// The row takes the id `save`, or a random one for a save that sent none.
#[expect(clippy::too_many_arguments)]
fn upsert_progress(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
    save: Option<&SaveId>,
    updated: Option<&str>,
    at: Option<&MemberPage>,
    end: Option<&EndObservation>,
) -> Result<(), String> {
    let (sha256, nth, page, half) = at_columns(at);
    let end = end
        .map(serde_json::to_string)
        .transpose()
        .map_err(|e| format!("serialising end evidence for work {work_id}, user {user_id}: {e}"))?;
    conn.execute(
        &format!(
            "INSERT INTO progress
           (user_id, work_id, edition, slot, updated, at_sha256, at_nth, at_page, at_half,
            end_observation, save_id)
         VALUES (?1, ?2, ?3, ?4, coalesce(?5, datetime('now')), ?6, ?7, ?8, ?9, ?10,
                 coalesce(?11, {RANDOM_SAVE_ID}))
         ON CONFLICT(user_id, work_id, edition) DO UPDATE SET
           slot = excluded.slot,
           updated = excluded.updated,
           at_sha256 = excluded.at_sha256,
           at_nth = excluded.at_nth,
           at_page = excluded.at_page,
           at_half = excluded.at_half,
           end_observation = excluded.end_observation,
           save_id = excluded.save_id"
        ),
        params![
            user_id,
            work_id,
            progress.edition,
            progress.slot,
            updated,
            sha256,
            nth,
            page,
            half,
            end,
            save.map(SaveId::as_str)
        ],
    )
    .map_err(|e| format!("writing progress for work {work_id}, user {user_id}: {e}"))?;
    Ok(())
}

/// Write in the caller's write transaction, keeping the row first in the
/// ordering used by the reader ([`NEWEST_FIRST`]). Other editions may already
/// have a timestamp from this second or from a clock ahead of ours. A row on
/// an edition the work no longer has, as a tab left open there saves, is
/// written behind those on the editions it has.
pub(crate) fn upsert_live_progress(
    tx: &Transaction<'_>,
    work: i64,
    user: i64,
    progress: &Progress,
    save: Option<&SaveId>,
    at: Option<&MemberPage>,
    end: Option<&EndObservation>,
) -> Result<(), String> {
    let updated: Option<String> = tx
        .query_row(
            &format!(
                "SELECT datetime(p.updated, '+1 second')
                   FROM progress p
                  WHERE p.user_id = ?1 AND p.work_id = ?2 AND p.edition <> ?3
                    AND p.updated >= datetime('now')
                  ORDER BY {NEWEST_FIRST}
                  LIMIT 1"
            ),
            params![user, work, progress.edition],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| format!("reading the latest progress time for work {work}, user {user}: {e}"))?
        .flatten();
    upsert_progress(tx, work, user, progress, save, updated.as_deref(), at, end)?;

    // Explicitly imported times can be outside SQLite's date format or
    // range. Check the actual stored head before committing a live save.
    let first: String = tx
        .query_row(
            &format!(
                "SELECT p.edition FROM progress p WHERE p.user_id = ?1 AND p.work_id = ?2
                  ORDER BY {NEWEST_FIRST} LIMIT 1"
            ),
            params![user, work],
            |row| row.get(0),
        )
        .map_err(|e| format!("checking the newest progress for work {work}, user {user}: {e}"))?;
    // Only a row on an edition the work no longer has can be behind one on an
    // edition it has whatever their times.
    if first != progress.edition
        && has_edition(tx, work, &first)? == has_edition(tx, work, &progress.edition)?
    {
        return Err(format!(
            "cannot put edition `{}` ahead of `{first}` for work {work}, user {user}",
            progress.edition
        ));
    }
    Ok(())
}

/// When a reader's progress save reached its handler, after authentication
/// and the body's read: later than every arrival taken before it in this
/// process.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Arrival(u64);

impl Arrival {
    /// The next arrival, taken as the save reaches its handler and before the
    /// handler waits for anything, so that saves are ordered as they arrived
    /// there.
    #[must_use]
    pub fn next() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        Self(NEXT.fetch_add(1, Ordering::Relaxed))
    }
}

/// The latest [`Arrival`] written for each `(user_id, work_id)`, which
/// [`put_progress_in_order`] and [`put_checked_progress`] check each save
/// against.
#[derive(Debug, Default)]
pub struct ProgressOrder(Mutex<HashMap<(i64, i64), Arrival>>);

pub(crate) struct ProgressWrite<'a> {
    pub(crate) tx: Transaction<'a>,
    written: MutexGuard<'a, HashMap<(i64, i64), Arrival>>,
}

impl ProgressOrder {
    pub(crate) fn begin<'a>(&'a self, conn: &'a Connection) -> rusqlite::Result<ProgressWrite<'a>> {
        // Take SQLite's write lock first, so no writer can change the store
        // between the order check and this transaction's writes.
        let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
        let written = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        Ok(ProgressWrite { tx, written })
    }

    /// Forget the saves of the accounts `gone`, whose ids no account has again.
    /// Without it, a demo's visitors would each leave their entries here for the
    /// life of the process.
    ///
    /// **Only once their deletion is committed.** A save holds this lock from
    /// before its commit until its arrival is recorded, so one committed before
    /// the deletion is recorded before this runs. One that comes after it is
    /// refused by the store's foreign keys, and records nothing.
    pub(crate) fn forget(&self, gone: &[i64]) {
        if gone.is_empty() {
            return;
        }
        let gone: HashSet<i64> = gone.iter().copied().collect();
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .retain(|(user, _), _| !gone.contains(user));
    }

    /// Whether a save of account `user` is remembered.
    #[cfg(any(test, feature = "test-support"))]
    pub fn remembers(&self, user: i64) -> bool {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .keys()
            .any(|(saved_by, _)| *saved_by == user)
    }
}

impl ProgressWrite<'_> {
    pub(crate) fn superseded(&self, user: i64, work: i64, arrival: Arrival) -> bool {
        self.written
            .get(&(user, work))
            .is_some_and(|latest| *latest > arrival)
    }

    pub(crate) fn commit(
        mut self,
        user: i64,
        arrival: Arrival,
        works: impl IntoIterator<Item = i64>,
    ) -> rusqlite::Result<()> {
        // Keep the order lock until the committed arrivals are recorded, so
        // the next writer sees both. A failed commit records nothing.
        self.tx.commit()?;
        for work in works {
            // A checked save may replace one that arrived after it. Its own
            // arrival would let an unchecked save from between the two land.
            self.written
                .entry((user, work))
                .and_modify(|latest| *latest = arrival.max(*latest))
                .or_insert(arrival);
        }
        Ok(())
    }
}

/// What [`put_progress_in_order`] did with a position.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Landed {
    Written,
    /// A save of the same reader on the same work that arrived later was
    /// written first, so the stored position is already newer than this one.
    Superseded,
}

/// Record where a reader got to, unless a save of theirs on this work that
/// arrived later is already written.
///
/// Each save waits for the write lock on a connection of its own (O272), and
/// SQLite hands a freed lock to whichever waiter polls first, often the one
/// that has waited least, so one reader's saves can land newest first. A lock
/// around the save would not keep their order: `std::sync::Mutex` wakes its
/// waiters in no set order. Keyed by work, not edition, since the edition
/// updated last is the one a reader resumes in.
///
/// # Errors
///
/// As [`put_progress_at`]; the arrival is then not recorded.
pub fn put_progress_in_order(
    conn: &Connection,
    order: &ProgressOrder,
    arrival: Arrival,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
    numbering: Numbering<'_>,
) -> Result<Landed, String> {
    put_progress_in_order_with_end(
        conn,
        order,
        arrival,
        work_id,
        user_id,
        progress,
        numbering,
        |_, _| Ok(None),
    )
}

/// Like [`put_progress_in_order`], with evidence chosen while the write lock
/// is held. `observe` sees the same transaction and anchor used for the upsert
/// and is skipped entirely for a superseded save. `None` clears prior evidence.
///
/// # Errors
///
/// As [`put_progress_in_order`], or if `observe` fails.
#[expect(clippy::too_many_arguments)]
pub fn put_progress_in_order_with_end(
    conn: &Connection,
    order: &ProgressOrder,
    arrival: Arrival,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
    numbering: Numbering<'_>,
    observe: impl FnOnce(
        &Transaction<'_>,
        Option<&MemberPage>,
    ) -> Result<Option<EndObservation>, String>,
) -> Result<Landed, String> {
    let held = order
        .begin(conn)
        .map_err(|e| format!("starting a progress write for work {work_id}: {e}"))?;
    if held.superseded(user_id, work_id, arrival) {
        return Ok(Landed::Superseded);
    }
    put_place(
        &held.tx, work_id, user_id, progress, None, numbering, observe,
    )?;
    held.commit(user_id, arrival, [work_id])
        .map_err(|e| format!("committing progress for work {work_id}: {e}"))?;
    Ok(Landed::Written)
}

/// Write `progress` in the caller's write transaction, with the page its slot
/// shows and the evidence `observe` gives for that page.
fn put_place(
    tx: &Transaction<'_>,
    work_id: i64,
    user_id: i64,
    progress: &Progress,
    save: Option<&SaveId>,
    numbering: Numbering<'_>,
    observe: impl FnOnce(
        &Transaction<'_>,
        Option<&MemberPage>,
    ) -> Result<Option<EndObservation>, String>,
) -> Result<(), String> {
    let at = progress_anchor(tx, work_id, progress, numbering)?;
    let end = observe(tx, at.as_ref())?;
    upsert_live_progress(
        tx,
        work_id,
        user_id,
        progress,
        save,
        at.as_ref(),
        end.as_ref(),
    )
}

/// What a save asks [`put_checked_progress`] to store.
#[derive(Clone, Copy, Debug)]
pub enum Put<'a> {
    Place(&'a Progress),
    /// The page is on no slot now and the row already names it: store the id
    /// alone.
    SamePage {
        edition: &'a str,
        at: &'a MemberPage,
    },
}

/// What [`put_checked_progress`] did with a save.
#[must_use = "a refusal has to be answered with the positions it holds"]
#[derive(Clone, Debug, PartialEq)]
pub enum Checked {
    /// The stored position is this save's, under its id if it sent one.
    Stored,
    /// Nothing was written. The client did not know what is stored or the
    /// active mark-as-unread clear, or a save that sent no list was overtaken,
    /// or the row of a [`Put::SamePage`] names another page by now or is gone,
    /// whatever the client knew. These are the positions the account is shown,
    /// in [`progress`]'s order, and the active clear id when one exists.
    Refused {
        positions: Vec<Position>,
        cleared: Option<String>,
    },
}

/// Record where a reader got to for a save with an id, `knew`, or `knew_clear`,
/// unless [`saves::judge`]/[`saves::judge_unlisted`] refuses it or a
/// [`Put::SamePage`] row moved or disappeared. Where the work has only one of
/// the save's edition and the first position's, [`saves::judge_across`] judges.
///
/// `shown` and `cleared` are read inside the write transaction so refusal
/// matches `GET` for that snapshot and hidden rows never trap a client. A
/// refused or landed save records no arrival, so an older one still lands.
///
/// # Errors
///
/// As [`put_progress_at`], or if `shown` or `observe` fails; the arrival is
/// then not recorded.
#[expect(clippy::too_many_arguments)]
pub fn put_checked_progress(
    conn: &Connection,
    order: &ProgressOrder,
    arrival: Arrival,
    work_id: i64,
    user_id: i64,
    put: Put<'_>,
    save: Option<&SaveId>,
    knew: Option<&Knew>,
    knew_clear: Option<&KnewClear>,
    numbering: Numbering<'_>,
    shown: impl FnOnce(&Transaction<'_>) -> Result<Vec<Position>, String>,
    observe: impl FnOnce(
        &Transaction<'_>,
        Option<&MemberPage>,
    ) -> Result<Option<EndObservation>, String>,
) -> Result<Checked, String> {
    let held = order
        .begin(conn)
        .map_err(|e| format!("starting a progress write for work {work_id}: {e}"))?;
    let positions = shown(&held.tx)?;
    let cleared = progress_clear_in(&held.tx, work_id, user_id)?;
    let edition = match put {
        Put::Place(progress) => &progress.edition,
        Put::SamePage { edition, .. } => edition,
    };
    let overtaken = held.superseded(user_id, work_id, arrival);
    let retired = !has_edition(&held.tx, work_id, edition)?;
    let across = match positions.first() {
        Some(first) => has_edition(&held.tx, work_id, &first.edition)? == retired,
        None => false,
    };
    let verdict = match knew {
        Some(knew) if across => saves::judge_across(
            &positions,
            cleared.as_deref(),
            edition,
            retired,
            save,
            knew,
            knew_clear,
        ),
        Some(knew) => saves::judge(
            &positions,
            cleared.as_deref(),
            edition,
            save,
            knew,
            knew_clear,
            overtaken,
        ),
        None => saves::judge_unlisted(
            &positions,
            cleared.as_deref(),
            edition,
            save,
            knew_clear,
            overtaken,
        ),
    };
    match verdict {
        Verdict::Landed => return Ok(Checked::Stored),
        Verdict::Refuse => return Ok(Checked::Refused { positions, cleared }),
        Verdict::Write => {}
    }
    match put {
        Put::Place(progress) => put_place(
            &held.tx, work_id, user_id, progress, save, numbering, observe,
        )?,
        Put::SamePage { edition, at } => {
            if !put_save_id(&held.tx, work_id, user_id, edition, at, save)? {
                return Ok(Checked::Refused { positions, cleared });
            }
        }
    }
    held.commit(user_id, arrival, [work_id])
        .map_err(|e| format!("committing progress for work {work_id}: {e}"))?;
    Ok(Checked::Stored)
}

/// Give the position on `edition` the id `save`, or a random one, where its
/// row still names the page `at`. `false` if it names another page or is gone.
fn put_save_id(
    tx: &Transaction<'_>,
    work_id: i64,
    user_id: i64,
    edition: &str,
    at: &MemberPage,
    save: Option<&SaveId>,
) -> Result<bool, String> {
    let (sha256, nth, page, half) = at_columns(Some(at));
    let written = tx
        .execute(
            &format!(
                "UPDATE progress SET save_id = coalesce(?1, {RANDOM_SAVE_ID})
              WHERE user_id = ?2 AND work_id = ?3 AND edition = ?4
                AND at_sha256 = ?5 AND at_nth = ?6 AND at_page = ?7 AND at_half IS ?8"
            ),
            params![
                save.map(SaveId::as_str),
                user_id,
                work_id,
                edition,
                sha256,
                nth,
                page,
                half
            ],
        )
        .map_err(|e| {
            format!("writing the save id of work {work_id}, user {user_id}, `{edition}`: {e}")
        })?;
    Ok(written == 1)
}

// --- anchors (O244) --------------------------------------------------------

/// The layout a position's slot is numbered in, which its page is found and
/// resolved in (O244).
#[derive(Debug, Clone, Copy)]
pub enum Numbering<'a> {
    /// The store's rows as they stand: for a caller with no document of its
    /// own, as import and export are.
    Store,
    /// The document a server numbered its reader's view with. It trails the
    /// store's for a moment after a scan or a removal. Slots are read and
    /// written in its numbering; a narrowed reader's are translated at serve.
    Document(&'a Sidecar),
}

/// Edition `key`'s layout in `numbering`, and the reading direction its slots
/// run in. `None` where that layout holds no edition `key`.
fn layout_in<'a>(
    conn: &Connection,
    work_id: i64,
    key: &str,
    numbering: Numbering<'a>,
) -> Result<Option<(Cow<'a, Edition>, Direction)>, String> {
    Ok(match numbering {
        Numbering::Store => crate::project::layout(conn, work_id, key)?
            .map(|(edition, reading)| (Cow::Owned(edition), reading)),
        Numbering::Document(doc) => doc
            .editions
            .get(key)
            .map(|edition| (Cow::Borrowed(edition), doc.work.reading)),
    })
}

/// A row's four `at_` columns as read, before [`at_from_columns`] checks them.
pub(crate) struct AtColumns {
    pub(crate) sha256: Option<String>,
    pub(crate) nth: Option<u32>,
    pub(crate) page: Option<u32>,
    pub(crate) half: Option<String>,
}

/// The four `at_` column values for `at`, all NULL for no page.
///
/// The one place a row's anchor columns are made, so the first three are all
/// set or all NULL: [`at_from_columns`] refuses anything else, and the
/// migration has no CHECK across the columns to keep it.
pub(crate) fn at_columns(
    at: Option<&MemberPage>,
) -> (Option<&str>, Option<u32>, Option<u32>, Option<&str>) {
    match at {
        Some(at) => (
            Some(at.sha256.as_str()),
            Some(at.nth),
            Some(at.page),
            crate::import::half_text(at.half),
        ),
        None => (None, None, None, None),
    }
}

/// A row's four `at_` columns back into the page it names, refusing what
/// [`at_columns`] never writes: some but not all of the first three set, or a
/// half with no page. The error completes a sentence naming the row.
pub(crate) fn at_from_columns(columns: AtColumns) -> Result<Option<MemberPage>, String> {
    match columns {
        AtColumns {
            sha256: None,
            nth: None,
            page: None,
            half: None,
        } => Ok(None),
        AtColumns {
            sha256: Some(sha256),
            nth: Some(nth),
            page: Some(page),
            half,
        } => Ok(Some(MemberPage {
            sha256,
            nth,
            page,
            half: crate::project::parse_half(half.as_deref())?,
        })),
        AtColumns {
            sha256: None,
            nth: None,
            page: None,
            half: Some(half),
        } => Err(format!(
            "a half with no page (at_half={half:?}); at_half is set only beside \
             at_sha256, at_nth and at_page"
        )),
        AtColumns {
            sha256,
            nth,
            page,
            half,
        } => Err(format!(
            "an anchor with only some of at_sha256, at_nth and at_page set \
             (at_sha256={sha256:?}, at_nth={nth:?}, at_page={page:?}, at_half={half:?}); \
             an anchor is all three or none"
        )),
    }
}

/// Where a position stands in its edition's layout now (O244): the slot its
/// page shows; the page's first slot where its half is no longer held (a half
/// of a page no longer a spread, or a whole page now one); and otherwise its
/// stored slot, clamped to the last slot where the page is gone, so it still
/// opens a page the edition has.
///
/// A row with no anchor, or on an edition key the layout does not hold,
/// answers its stored slot as it stands: there is nothing to find or clamp to.
pub(crate) fn resolve_position(
    layout: Option<(&Edition, Direction)>,
    stored: u32,
    at: Option<&MemberPage>,
) -> u32 {
    let (Some((edition, reading)), Some(at)) = (layout, at) else {
        return stored;
    };
    match edition.slot_of(at, reading) {
        Some(SlotOf::Exact(slot) | SlotOf::Widened(slot) | SlotOf::PageOnly(slot)) => slot,
        None => match edition.slots(reading).len().checked_sub(1) {
            Some(last) => stored.min(u32::try_from(last).unwrap_or(u32::MAX)),
            None => stored,
        },
    }
}

/// Where a note stands in its edition's layout now, and whether it is
/// `stale` (O244): the first slot of the page or half it was written on, and
/// otherwise its stored slot, unclamped and `stale`. A note is never moved to
/// a page it was not written on, so a half the layout no longer holds leaves
/// it where it was, `stale`.
///
/// On an edition key the layout does not hold it is `stale` whatever its
/// anchor; with no anchor otherwise, it answers its stored slot and is not.
pub(crate) fn resolve_note(
    layout: Option<(&Edition, Direction)>,
    stored: u32,
    at: Option<&MemberPage>,
) -> (u32, bool) {
    let Some((edition, reading)) = layout else {
        return (stored, true);
    };
    let Some(at) = at else {
        return (stored, false);
    };
    match edition.slot_of(at, reading) {
        // A region is a fraction of the page's whole image, and a spread is
        // one image, so a widened note's region needs no conversion.
        Some(SlotOf::Exact(slot) | SlotOf::Widened(slot)) => (slot, false),
        Some(SlotOf::PageOnly(_)) | None => (stored, true),
    }
}

/// The page a position anchored on a copy edition `key` does not show opens
/// on the shown copy (copies spec §6): where `at` names no page of a member of
/// `edition` and its digest is one of [`copies_aside`], the edition's page of
/// `at`'s number in the shown copy, clamped to the shown chapter or whole
/// volume, on `at`'s half; `None` otherwise.
/// The anchor is never rewritten, so a place goes back to its file once
/// it shows. A note never reads through here, as `resolve_note` keeps it on
/// its page: one `follow::follow` carried here is stale until its file shows.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub(crate) fn past_spares(
    conn: &Connection,
    work_id: i64,
    key: &str,
    edition: &Edition,
    at: &MemberPage,
) -> Result<Option<MemberPage>, String> {
    // Asked first so that the spares are read only for a place no member holds.
    // The reading direction orders the slots and never decides whether the
    // page has one, so any direction answers this.
    if edition.slot_of(at, Direction::RightToLeft).is_some() {
        return Ok(None);
    }
    Ok(onto_the_shown_copy(
        edition,
        at,
        &copies_aside(conn, work_id, key)?,
    ))
}

/// The digests work `work_id` holds as spares, in any of its editions: the
/// copies derive keeps out of every edition, whose digests only an
/// administrator is sent (copies spec §1).
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn spare_digests_of(conn: &Connection, work_id: i64) -> Result<BTreeSet<String>, String> {
    conn.prepare_cached(
        "SELECT s.sha256 FROM spare s JOIN edition e ON e.id = s.edition_id
          WHERE e.work_id = ?1",
    )
    .and_then(|mut statement| statement.query_map([work_id], |row| row.get(0))?.collect())
    .map_err(|e| format!("reading the spares of work {work_id}: {e}"))
}

/// The copies of an edition that it does not show, by digest, each with the
/// pages of its copy before its own first ([`copies_aside`]).
pub(crate) type Aside = BTreeMap<String, CopyStart>;

#[derive(Debug)]
pub(crate) struct CopyStart {
    before: u32,
    /// The shown chapter's digest and occurrence, so a reader's document can
    /// find it even if the chapters before it differ from the store's.
    chapter: Option<(String, u32)>,
}

/// The digests of the copies of edition `key` of work `work_id` that it does
/// not show, each with the pages of its copy before it: its spares, and the
/// members and spares of each edition that is a copy of it (`copy_of`, copies
/// spec §5), a member's counted over its edition's members before it. The
/// switch decides only which of the two a copy is, so a place on one opens the
/// same page of `key` whichever way it stands; read by the spares alone, a
/// place would fall to the last slot once its file is another edition's member.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub(crate) fn copies_aside(conn: &Connection, work_id: i64, key: &str) -> Result<Aside, String> {
    type Row = (String, i64, bool, Option<String>, Option<u32>);
    let failed = |e: rusqlite::Error| {
        format!("reading the copies of edition `{key}` of work {work_id}: {e}")
    };
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let rows: Vec<Row> = conn
        .prepare_cached(
            "WITH aside (sha256, before, chapter, apart) AS (
                SELECT s.sha256, s.pages_before, s.copy_chapter, e.key <> ?2
                  FROM spare s JOIN edition e ON e.id = s.edition_id
                 WHERE e.work_id = ?1 AND (e.key = ?2 OR e.copy_of = ?2)
                UNION
                SELECT m.sha256,
                       COALESCE(SUM(m.pages) OVER (PARTITION BY m.edition_id ORDER BY m.ordinal
                                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0),
                       m.copy_chapter, 1
                  FROM member m JOIN edition e ON e.id = m.edition_id
                 WHERE e.work_id = ?1 AND e.copy_of = ?2
             ), shown AS (
                SELECT m.sha256, m.copy_chapter, m.pages,
                       COALESCE(SUM(m.pages) OVER (ORDER BY m.ordinal
                                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS before,
                       ROW_NUMBER() OVER (PARTITION BY m.sha256 ORDER BY m.ordinal) - 1 AS nth
                  FROM member m JOIN edition e ON e.id = m.edition_id
                 WHERE e.work_id = ?1 AND e.key = ?2
                   AND EXISTS (SELECT 1 FROM aside WHERE chapter = 1)
             )
             SELECT aside.sha256, aside.before, aside.chapter IS 1 AND aside.apart,
                    shown.sha256, shown.nth
               FROM aside LEFT JOIN shown ON aside.chapter = 1 AND shown.copy_chapter = 1
                   AND shown.pages > 0 AND shown.before = aside.before",
        )
        .and_then(|mut statement| {
            statement
                .query_map(params![work_id, key], |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                    ))
                })?
                .collect()
        })
        .map_err(failed)?;
    let mut aside = Aside::new();
    let mut apart = BTreeSet::new();
    // The same bytes at two places open at the first, so the answer does not
    // hang on the order the rows come in.
    for (digest, before, set_apart, chapter, nth) in rows {
        let start = CopyStart {
            before: u32::try_from(before).unwrap_or(u32::MAX),
            chapter: chapter.zip(nth),
        };
        if aside.get(&digest).is_none_or(|held| {
            (start.before, start.chapter.is_none()) < (held.before, held.chapter.is_none())
        }) {
            if set_apart {
                apart.insert(digest.clone());
            } else {
                apart.remove(&digest);
            }
            aside.insert(digest, start);
        }
    }
    if !apart.is_empty() {
        pair_by_links(conn, (work_id, key), &apart, &mut aside)?;
    }
    Ok(aside)
}

/// Pair each chapter of `apart`, held by an edition other than `key` that is a copy
/// of it, as a member or a spare, with the chapter `key` shows that it is a copy of.
/// A spare of `key` itself is none of them: its `pages_before` names the
/// shown chapter it stands behind, which need not be the first of its set (O912).
///
/// # Errors
///
/// Returns an error if SQLite fails.
fn pair_by_links(
    conn: &Connection,
    (work_id, key): (i64, &str),
    apart: &BTreeSet<String>,
    aside: &mut Aside,
) -> Result<(), String> {
    // Such an edition holds the one chapter, so the pages before it there do not
    // say which shown chapter it is a copy of. Nor does its number: a volume can
    // print one chapter under two (O768). The links that set it apart do. Where none
    // is stored any longer, the pages before it stand, which are right only for a
    // copy of the first shown chapter (O946).
    let shown: Vec<(String, u32)> = conn
        .prepare_cached(
            "SELECT sha256, nth FROM (
                SELECT m.sha256, m.ordinal, m.copy_chapter = 1 AND m.pages > 0 AS opens,
                       ROW_NUMBER() OVER (PARTITION BY m.sha256 ORDER BY m.ordinal) - 1 AS nth
                  FROM member m JOIN edition e ON e.id = m.edition_id
                 WHERE e.work_id = ?1 AND e.key = ?2)
              WHERE opens ORDER BY ordinal",
        )
        .and_then(|mut statement| {
            statement
                .query_map(params![work_id, key], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the chapters of edition `{key}` of work {work_id}: {e}"))?;
    if shown.is_empty() {
        return Ok(());
    }
    let sets = crate::chapter_matches::copy_sets_in(conn, work_id)?;
    let mut first_of: HashMap<&String, (String, u32)> = HashMap::new();
    for chapter in shown {
        if let Some(set) = sets.get(&chapter.0) {
            first_of.entry(set).or_insert(chapter);
        }
    }
    for digest in apart {
        if let Some(chapter) = sets.get(digest).and_then(|set| first_of.get(set))
            && let Some(start) = aside.get_mut(digest)
        {
            start.chapter = Some(chapter.clone());
        }
    }
    Ok(())
}

/// [`past_spares`]' page for an anchor that names no page of a member of
/// `edition`, `spares` the edition's [`copies_aside`].
pub(crate) fn onto_the_shown_copy(
    edition: &Edition,
    at: &MemberPage,
    spares: &Aside,
) -> Option<MemberPage> {
    let start = spares.get(&at.sha256)?;
    if let Some((sha256, nth)) = &start.chapter {
        let member = edition
            .members
            .iter()
            .filter(|m| &m.sha256 == sha256)
            .nth(*nth as usize)?;
        return Some(MemberPage {
            sha256: sha256.clone(),
            nth: *nth,
            page: at.page.min(member.pages.checked_sub(1)?),
            half: at.half,
        });
    }
    let last = edition.total_pages().checked_sub(1)?;
    let (position, page) = edition.locate(start.before.saturating_add(at.page).min(last))?;
    let member = &edition.members[position];
    let nth = edition.members[..position]
        .iter()
        .filter(|other| other.sha256 == member.sha256)
        .count();
    Some(MemberPage {
        sha256: member.sha256.clone(),
        nth: u32::try_from(nth).ok()?,
        page,
        half: at.half,
    })
}

/// A row by its primary key: `(user_id, work_id, edition)` for a position,
/// `(user_id, work_id, id)` for a note.
type RowKey = (i64, i64, String);

/// Whether each anchored position and note resolves in the store's layout:
/// what a removal reads before its deletes and after its derive, to count the
/// rows on works it keeps whose page it takes (O244).
pub(crate) struct Resolving {
    positions: HashMap<RowKey, bool>,
    notes: HashMap<RowKey, bool>,
}

impl Resolving {
    /// The positions and notes that resolved in `before` and stand here
    /// unresolved, by key. A row `before` holds and this does not is not
    /// counted: its work went, and the removal counts it with that work, or a
    /// fold carried it to another work. A carried note takes a new key, which
    /// nothing counts; a carried position takes that work's key for its
    /// edition, so where that work already held a position there, the newer of
    /// the two stands under a key `before` holds and is counted where the row
    /// `before` held there resolved and it does not. Both are rare (O244).
    pub(crate) fn lost_since(&self, before: &Resolving) -> (usize, usize) {
        (
            lost(&self.positions, &before.positions),
            lost(&self.notes, &before.notes),
        )
    }
}

fn lost(after: &HashMap<RowKey, bool>, before: &HashMap<RowKey, bool>) -> usize {
    after
        .iter()
        .filter(|&(key, &resolves)| !resolves && before.get(key) == Some(&true))
        .count()
}

/// Every anchored position and note in the store, and whether its page is in
/// its edition's layout by the rule its read follows: a position's on any
/// slot of the page ([`resolve_position`]), a note's only where all it was
/// written on is there ([`resolve_note`]). Each edition's layout is read once.
///
/// # Errors
///
/// Returns an error if SQLite fails, if a work's stored reading direction is
/// not one this crate writes, or if a row's anchor is one [`at_from_columns`]
/// refuses.
pub(crate) fn resolving(conn: &Connection) -> Result<Resolving, String> {
    let positions = anchored(
        conn,
        "SELECT user_id, work_id, edition, edition, at_sha256, at_nth, at_page, at_half
           FROM progress",
        "position",
    )?;
    let notes = anchored(
        conn,
        "SELECT user_id, work_id, id, edition, at_sha256, at_nth, at_page, at_half FROM note",
        "note",
    )?;
    let mut layouts = StoreLayouts::new();
    Ok(Resolving {
        positions: resolved(conn, positions, &mut layouts, position_resolves)?,
        notes: resolved(conn, notes, &mut layouts, note_resolves)?,
    })
}

/// One row whose anchor is set: its key, its edition and the page it names.
struct Anchored {
    key: RowKey,
    edition: String,
    at: MemberPage,
}

/// The rows `sql` reads that name a page. `sql` selects the key's three
/// columns, the edition, then the four `at_` columns.
fn anchored(conn: &Connection, sql: &str, what: &str) -> Result<Vec<Anchored>, String> {
    let failed = |e: rusqlite::Error| format!("reading every {what}'s anchor: {e}");
    let rows = conn
        .prepare(sql)
        .map_err(failed)?
        .query_map([], |row| {
            Ok((
                (row.get(0)?, row.get(1)?, row.get(2)?),
                row.get(3)?,
                AtColumns {
                    sha256: row.get(4)?,
                    nth: row.get(5)?,
                    page: row.get(6)?,
                    half: row.get(7)?,
                },
            ))
        })
        .and_then(Iterator::collect::<rusqlite::Result<Vec<(RowKey, String, AtColumns)>>>)
        .map_err(failed)?;
    let mut answer = Vec::new();
    for (key, edition, columns) in rows {
        let at = at_from_columns(columns).map_err(|e| {
            let (user_id, work_id, name) = &key;
            format!("the {what} `{name}` of user {user_id} on work {work_id} has {e}")
        })?;
        if let Some(at) = at {
            answer.push(Anchored { key, edition, at });
        }
    }
    Ok(answer)
}

/// Each `(work_id, edition key)`'s layout in the store.
type StoreLayouts = HashMap<(i64, String), Option<(Cow<'static, Edition>, Direction)>>;

/// Whether a row's anchor finds its page in the layout of its work's edition,
/// the work and the edition key given beside it.
type Resolves = fn(
    &Connection,
    (i64, &str),
    Option<(&Edition, Direction)>,
    &MemberPage,
) -> Result<bool, String>;

/// Each row's key, and whether `resolves` finds its page in its edition's
/// layout, read into `layouts` where it is not there yet.
fn resolved(
    conn: &Connection,
    rows: Vec<Anchored>,
    layouts: &mut StoreLayouts,
    resolves: Resolves,
) -> Result<HashMap<RowKey, bool>, String> {
    let mut answer = HashMap::with_capacity(rows.len());
    for Anchored { key, edition, at } in rows {
        let layout = match layouts.entry((key.1, edition.clone())) {
            Entry::Occupied(held) => held.into_mut(),
            Entry::Vacant(unread) => {
                let read = layout_in(conn, key.1, &unread.key().1, Numbering::Store)?;
                unread.insert(read)
            }
        };
        let layout = layout
            .as_ref()
            .map(|(edition, reading)| (edition.as_ref(), *reading));
        let found = resolves(conn, (key.1, &edition), layout, &at)?;
        answer.insert(key, found);
    }
    Ok(answer)
}

/// [`resolve_position`]'s rule, as [`read_progress`] applies it: any slot of
/// the page, a half the layout no longer holds included, or of the page a
/// place on a copy the edition does not show opens on the shown copy
/// ([`past_spares`]).
fn position_resolves(
    conn: &Connection,
    (work_id, key): (i64, &str),
    layout: Option<(&Edition, Direction)>,
    at: &MemberPage,
) -> Result<bool, String> {
    let Some((edition, reading)) = layout else {
        return Ok(false);
    };
    Ok(edition.slot_of(at, reading).is_some()
        || past_spares(conn, work_id, key, edition, at)?.is_some())
}

/// [`resolve_note`]'s rule: the page and half the note was written on, or the
/// spread its whole page now is.
#[expect(
    clippy::unnecessary_wraps,
    reason = "resolved takes it as a Resolves, whose position rule can fail"
)]
fn note_resolves(
    _: &Connection,
    _: (i64, &str),
    layout: Option<(&Edition, Direction)>,
    at: &MemberPage,
) -> Result<bool, String> {
    Ok(
        layout.is_some_and(|(edition, reading)| match edition.slot_of(at, reading) {
            Some(SlotOf::Exact(_) | SlotOf::Widened(_)) => true,
            Some(SlotOf::PageOnly(_)) | None => false,
        }),
    )
}

// --- notes ---------------------------------------------------------------

/// One `note` row before its four region columns have been reassembled into
/// an `Option<Region>` — named to keep `query_map`'s closure under
/// `clippy::type_complexity`, the way `project.rs`'s `RunColumns` does.
struct NoteRow {
    id: String,
    edition: String,
    slot: u32,
    rx: Option<f64>,
    ry: Option<f64>,
    rw: Option<f64>,
    rh: Option<f64>,
    color: Option<String>,
    body: String,
    created: String,
    updated: String,
    at: AtColumns,
    ts: Option<u32>,
    te: Option<u32>,
}

/// Each edition key's layout in one [`Numbering`], read once however many
/// notes stand on it. `None` where that layout holds no such edition.
type Layouts<'a> = BTreeMap<String, Option<(Cow<'a, Edition>, Direction)>>;

fn layouts_in<'a, 'k>(
    conn: &Connection,
    work_id: i64,
    keys: impl IntoIterator<Item = &'k str>,
    numbering: Numbering<'a>,
) -> Result<Layouts<'a>, String> {
    let mut layouts = Layouts::new();
    for key in keys {
        if !layouts.contains_key(key) {
            let layout = layout_in(conn, work_id, key, numbering)?;
            layouts.insert(key.to_string(), layout);
        }
    }
    Ok(layouts)
}

fn layout_of<'l>(layouts: &'l Layouts<'_>, key: &str) -> Option<(&'l Edition, Direction)> {
    layouts
        .get(key)
        .and_then(Option::as_ref)
        .map(|(edition, reading)| (edition.as_ref(), *reading))
}

/// Every note a reader holds on a work.
///
/// `work` is filled from `work.slug`, which is `taiyaku-serve`'s work id for
/// a work with a store row, since nothing in the `note` table carries a work
/// label of its own.
///
/// Each slot is the one the note's page shows in the store's layout now, or
/// its stored slot marked `stale` where that page is not there, as the module
/// doc says.
///
/// # Errors
///
/// Returns an error if `work_id` names no work, if SQLite fails, if the
/// work's stored reading direction is not one this crate writes, or if a
/// stored note has a region with some but not all of its four columns set —
/// a state `put_notes` cannot write and that must not be read back as either
/// "no region" or a silently-guessed one. The same for an anchor with some
/// but not all of `at_sha256`, `at_nth` and `at_page` set, or a half with
/// none of them.
pub fn notes(conn: &Connection, work_id: i64, user_id: i64) -> Result<Notes, String> {
    notes_in(conn, work_id, user_id, Numbering::Store)
}

/// [`notes`], each slot the one the note's page shows in `numbering`.
///
/// # Errors
///
/// As [`notes`].
pub fn notes_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    numbering: Numbering<'_>,
) -> Result<Notes, String> {
    read_notes(conn, work_id, user_id, numbering, |note, _| note)
}

/// [`notes_in`], each note's `at` the page its row names, as stored, whether
/// or not `numbering` holds it, so a `stale` note keeps naming its own page:
/// what serve sends a reader to echo (O240). No other read fills `at`, so an
/// export carries none.
///
/// # Errors
///
/// As [`notes`].
pub fn notes_anchored_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    numbering: Numbering<'_>,
) -> Result<Notes, String> {
    read_notes(conn, work_id, user_id, numbering, |note, at| Note {
        at,
        ..note
    })
}

/// Each note resolved in `numbering`, handed to `answer` with the page its
/// row names.
fn read_notes(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    numbering: Numbering<'_>,
    answer: fn(Note, Option<MemberPage>) -> Note,
) -> Result<Notes, String> {
    let work = work_slug(conn, work_id)?;
    let held = held_notes(conn, work_id, user_id)?;
    let layouts = layouts_in(
        conn,
        work_id,
        held.iter().map(|(note, _)| note.edition.as_str()),
        numbering,
    )?;
    let notes = held
        .into_iter()
        .map(|(mut note, at)| {
            resolve(&mut note, at.as_ref(), &layouts);
            answer(note, at)
        })
        .collect();
    Ok(Notes {
        taiyaku_notes: crate::NOTES_VERSION,
        work,
        notes,
    })
}

/// Every note row as stored, in id order, beside the page its row names.
fn held_notes(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
) -> Result<Vec<(Note, Option<MemberPage>)>, String> {
    let mut stmt = conn
        .prepare(
            "SELECT id, edition, slot, rx, ry, rw, rh, color, body, created, updated,
                    at_sha256, at_nth, at_page, at_half, ts, te
             FROM note WHERE work_id = ?1 AND user_id = ?2 ORDER BY id",
        )
        .map_err(|e| format!("preparing notes: {e}"))?;
    let rows = stmt
        .query_map(params![work_id, user_id], |row| {
            Ok(NoteRow {
                id: row.get(0)?,
                edition: row.get(1)?,
                slot: row.get(2)?,
                rx: row.get(3)?,
                ry: row.get(4)?,
                rw: row.get(5)?,
                rh: row.get(6)?,
                color: row.get(7)?,
                body: row.get(8)?,
                created: row.get(9)?,
                updated: row.get(10)?,
                at: AtColumns {
                    sha256: row.get(11)?,
                    nth: row.get(12)?,
                    page: row.get(13)?,
                    half: row.get(14)?,
                },
                ts: row.get(15)?,
                te: row.get(16)?,
            })
        })
        .map_err(|e| format!("querying notes: {e}"))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("reading notes: {e}"))?;

    rows.into_iter().map(note_from_row).collect()
}

/// `note`'s slot and `stale` as its own edition's layout answers them.
fn resolve(note: &mut Note, at: Option<&MemberPage>, layouts: &Layouts<'_>) {
    (note.slot, note.stale) = resolve_note(layout_of(layouts, &note.edition), note.slot, at);
}

fn note_from_row(row: NoteRow) -> Result<(Note, Option<MemberPage>), String> {
    let region = region_from_columns(&row.id, row.rx, row.ry, row.rw, row.rh)?;
    let text = match (row.ts, row.te) {
        (None, None) => None,
        (Some(start), Some(end)) => Some(TextRange { start, end }),
        (ts, te) => {
            return Err(format!(
                "note `{}` has a run of text with only one of ts, te set (ts={ts:?}, te={te:?}); \
                 a run is both or neither",
                row.id
            ));
        }
    };
    let at = at_from_columns(row.at).map_err(|e| format!("note `{}` has {e}", row.id))?;
    let note = Note {
        id: row.id,
        edition: row.edition,
        slot: row.slot,
        region,
        text,
        color: row.color,
        body: row.body,
        created: row.created,
        updated: row.updated,
        stale: false,
        at: None,
    };
    Ok((note, at))
}

/// Four nullable columns back into `Option<Region>`, refusing the shape
/// `put_notes` never writes: some but not all four set. All four NULL is no
/// region; all four set is a region. Nothing else is representable.
fn region_from_columns(
    note_id: &str,
    rx: Option<f64>,
    ry: Option<f64>,
    rw: Option<f64>,
    rh: Option<f64>,
) -> Result<Option<Region>, String> {
    match (rx, ry, rw, rh) {
        (None, None, None, None) => Ok(None),
        (Some(x), Some(y), Some(w), Some(h)) => Ok(Some(Region { x, y, w, h })),
        _ => Err(format!(
            "note `{note_id}` has a region with only some of rx, ry, rw, rh set \
             (rx={rx:?}, ry={ry:?}, rw={rw:?}, rh={rh:?}); a region is all four or none"
        )),
    }
}

fn work_slug(conn: &Connection, work_id: i64) -> Result<String, String> {
    conn.query_row("SELECT slug FROM work WHERE id = ?1", [work_id], |row| {
        row.get(0)
    })
    .map_err(|e| format!("reading work {work_id}: {e}"))
}

/// Replace every note a reader holds on a work with `doc.notes`.
///
/// A client sends the whole document back on every write (`notes.rs`'s
/// `validate` doc comment), so a write is delete-then-reinsert, inside one
/// transaction so a failure partway through leaves the prior set intact rather
/// than half-replaced. `doc.work` is not written anywhere: nothing in the
/// `note` table carries a work label, and `work_id` already says which work
/// this is. A note nobody moved keeps the page its row names
/// ([`put_notes_in`]).
///
/// # Errors
///
/// Returns an error if SQLite fails — including a `UNIQUE` violation on
/// `note.id` if `doc.notes` repeats an id, since this module does not
/// duplicate `notes.rs`'s own check for that — or if a held note cannot be
/// read, as [`notes`] says.
pub fn put_notes(conn: &Connection, work_id: i64, user_id: i64, doc: &Notes) -> Result<(), String> {
    put_notes_in(conn, work_id, user_id, doc, Numbering::Store)
}

/// [`put_notes`], each slot read in `numbering` (O244). A note whose edition,
/// slot and region equal its held note's ([`Note::same_anchor`]) keeps the
/// held `at_` columns; any other is given the page its slot shows. Giving every
/// note that page would tie a lost file's note to the page its stored slot
/// shows now, so it could never find its own page again. The held notes are
/// read in `numbering` too: `same_anchor` compares slots, so one read in
/// another numbering would look moved.
///
/// # Errors
///
/// As [`put_notes`].
pub fn put_notes_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    doc: &Notes,
    numbering: Numbering<'_>,
) -> Result<(), String> {
    let tx = conn
        .unchecked_transaction()
        .map_err(|e| format!("starting notes transaction: {e}"))?;
    let held = held_notes(&tx, work_id, user_id)?;
    let layouts = layouts_in(
        &tx,
        work_id,
        held.iter()
            .map(|(note, _)| note.edition.as_str())
            .chain(doc.notes.iter().map(|note| note.edition.as_str())),
        numbering,
    )?;
    let held: BTreeMap<String, (Note, Option<MemberPage>)> = held
        .into_iter()
        .map(|(mut note, at)| {
            resolve(&mut note, at.as_ref(), &layouts);
            (note.id.clone(), (note, at))
        })
        .collect();
    tx.execute(
        "DELETE FROM note WHERE work_id = ?1 AND user_id = ?2",
        params![work_id, user_id],
    )
    .map_err(|e| format!("clearing notes for work {work_id}, user {user_id}: {e}"))?;

    {
        let mut stmt = tx
            .prepare(
                "INSERT INTO note
                   (id, user_id, work_id, edition, slot, rx, ry, rw, rh, color, body, created,
                    updated, at_sha256, at_nth, at_page, at_half, ts, te)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13,
                         ?14, ?15, ?16, ?17, ?18, ?19)",
            )
            .map_err(|e| format!("preparing note insert: {e}"))?;
        for note in &doc.notes {
            let (rx, ry, rw, rh) = match note.region {
                Some(r) => (Some(r.x), Some(r.y), Some(r.w), Some(r.h)),
                None => (None, None, None, None),
            };
            let at = match held.get(&note.id) {
                Some((stored, at)) if stored.same_anchor(note) => at.clone(),
                _ => layout_of(&layouts, &note.edition)
                    .and_then(|(edition, reading)| edition.member_page(note.slot, reading)),
            };
            let (sha256, nth, page, half) = at_columns(at.as_ref());
            stmt.execute(params![
                note.id,
                user_id,
                work_id,
                note.edition,
                note.slot,
                rx,
                ry,
                rw,
                rh,
                note.color,
                note.body,
                note.created,
                note.updated,
                sha256,
                nth,
                page,
                half,
                note.text.map(|t| t.start),
                note.text.map(|t| t.end),
            ])
            .map_err(|e| format!("writing note `{}`: {e}", note.id))?;
        }
    }

    tx.commit().map_err(|e| format!("committing notes: {e}"))
}

/// The rule from §4.3: union by ULID, and per note the later `updated` wins.
///
/// A pure function over two documents, deliberately: the rule is the part
/// worth testing, and this way it is testable with no connection at all. Ties
/// (`held.updated == incoming.updated`) keep `held`, arbitrarily but
/// deterministically. `merged.work` is `held.work`.
#[must_use]
pub fn merge_notes(held: &Notes, incoming: &Notes) -> Notes {
    let mut by_id: BTreeMap<String, Note> = BTreeMap::new();
    for note in &held.notes {
        by_id.insert(note.id.clone(), note.clone());
    }
    for note in &incoming.notes {
        let held_is_newer = by_id
            .get(note.id.as_str())
            .is_some_and(|existing| existing.updated >= note.updated);
        if !held_is_newer {
            by_id.insert(note.id.clone(), note.clone());
        }
    }
    Notes {
        taiyaku_notes: crate::NOTES_VERSION,
        work: held.work.clone(),
        notes: by_id.into_values().collect(),
    }
}

// --- truth -----------------------------------------------------------------

/// One `truth_box` row before its typed columns (`axis`, `kind`) have been
/// parsed back — the same reason `NoteRow` exists.
struct TruthBoxRow {
    edition: String,
    page: u32,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    axis: Option<String>,
    kind: String,
    ignore: bool,
    text: Option<String>,
}

/// The labelling truth document for a work, across every edition anything has
/// been labelled on, or `None` if nothing has.
///
/// **`TruthEdition::members` is stored, and comes back exactly as it was
/// written.** It is the record of which archives the boxes were drawn
/// against, and `TruthEdition::is_stale_for` compares it against the digests
/// of the archives in hand now — so it is the one field here that must *not*
/// be a projection of the present: that would make the comparison compare a
/// list against itself. `truth_member` holds it. `taiyaku_truth` is the
/// current [`taiyaku_core::TRUTH_VERSION`], never a stored value: that one
/// really is a property of this build.
///
/// **An edition key survives with no pages at all**, if that is what was
/// written — `pages` is seeded from `truth_page` *and* `truth_member`, so an
/// edition whose provenance was recorded before any page was opened comes
/// back with its members and an empty `pages`, rather than vanishing. `None`
/// is reserved for a work with no truth rows of either kind.
///
/// **A page with zero boxes still comes back as a present, empty key.**
/// `pages` is seeded from `truth_page` — one row per page anyone has looked
/// at, written whether or not it held a box — and boxes are then attached
/// from `truth_box`. `TruthEdition::pages`'s own doc comment calls the
/// absent-vs-empty distinction the labelling progress tracker; seeding from
/// `truth_page` rather than from `truth_box` alone is what lets a page
/// examined and found empty round-trip as exactly that, not as "never opened".
///
/// **Box order within a page is `truth_box.id`, stated rather than inherited.**
/// `put_truth` inserts a page's boxes in document order, so rowid order *is*
/// that order — but a query with no `ORDER BY` returns whatever plan SQLite
/// picks, and today it picks a table scan only because nothing indexes
/// `truth_box.work_id`. Add such an index — for a `work_id` lookup on a large
/// library, the obvious optimisation — and the same query starts returning
/// index order instead, silently reordering every box a person drew, on a
/// commit whose subject line is about speed. `ORDER BY id` costs nothing on the
/// plan that exists (it is already the scan order) and is what makes the
/// property survive the plan changing.
///
/// # Errors
///
/// Returns an error if SQLite fails, or if a stored row's `axis` or `kind`
/// is not one of the values `put_truth` ever writes.
pub fn truth(conn: &Connection, work_id: i64) -> Result<Option<TruthDoc>, String> {
    let mut page_stmt = conn
        .prepare("SELECT edition, page FROM truth_page WHERE work_id = ?1")
        .map_err(|e| format!("preparing truth pages: {e}"))?;
    let page_rows = page_stmt
        .query_map([work_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, u32>(1)?))
        })
        .map_err(|e| format!("querying truth pages: {e}"))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("reading truth pages: {e}"))?;

    let members_by_edition = truth_members(conn, work_id)?;

    if page_rows.is_empty() && members_by_edition.is_empty() {
        return Ok(None);
    }

    let mut pages_by_edition: BTreeMap<String, BTreeMap<u32, Vec<TruthRegion>>> = BTreeMap::new();
    for edition in members_by_edition.keys() {
        pages_by_edition.entry(edition.clone()).or_default();
    }
    for (edition, page) in page_rows {
        pages_by_edition
            .entry(edition)
            .or_default()
            .entry(page)
            .or_default();
    }

    let mut box_stmt = conn
        .prepare(
            "SELECT edition, page, x, y, w, h, axis, kind, ignore, text
             FROM truth_box WHERE work_id = ?1 ORDER BY id",
        )
        .map_err(|e| format!("preparing truth boxes: {e}"))?;
    let box_rows = box_stmt
        .query_map([work_id], |row| {
            Ok(TruthBoxRow {
                edition: row.get(0)?,
                page: row.get(1)?,
                x: row.get(2)?,
                y: row.get(3)?,
                w: row.get(4)?,
                h: row.get(5)?,
                axis: row.get(6)?,
                kind: row.get(7)?,
                ignore: row.get(8)?,
                text: row.get(9)?,
            })
        })
        .map_err(|e| format!("querying truth boxes: {e}"))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("reading truth boxes: {e}"))?;

    for row in box_rows {
        let region = truth_region_from_row(&row)?;
        pages_by_edition
            .entry(row.edition)
            .or_default()
            .entry(row.page)
            .or_default()
            .push(region);
    }

    let mut editions = BTreeMap::new();
    let mut members_by_edition = members_by_edition;
    for (edition, pages) in pages_by_edition {
        let members = members_by_edition.remove(&edition).unwrap_or_default();
        editions.insert(edition, TruthEdition { members, pages });
    }

    Ok(Some(TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions,
    }))
}

fn truth_region_from_row(row: &TruthBoxRow) -> Result<TruthRegion, String> {
    let axis = row.axis.as_deref().map(parse_axis).transpose()?;
    let kind = parse_kind(&row.kind)?;
    Ok(TruthRegion {
        x: row.x,
        y: row.y,
        w: row.w,
        h: row.h,
        axis,
        kind,
        ignore: row.ignore,
        text: row.text.clone(),
    })
}

/// The provenance recorded with the document, per edition, in the order it
/// was written — `ORDER BY ordinal` because member order *is* page order, and
/// `is_stale_for` compares position by position.
///
/// Deliberately not a lookup against `edition`/`member`: these digests exist
/// precisely so they can outlive the rows they were copied from. An edition
/// the sidecar no longer holds keeps the provenance its labels were drawn
/// against, which is what lets `is_stale_for` say so.
fn truth_members(
    conn: &Connection,
    work_id: i64,
) -> Result<BTreeMap<String, Vec<RegionMember>>, String> {
    let mut stmt = conn
        .prepare(
            "SELECT edition, sha256 FROM truth_member WHERE work_id = ?1 ORDER BY edition, ordinal",
        )
        .map_err(|e| format!("preparing truth members: {e}"))?;
    let rows = stmt
        .query_map([work_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(|e| format!("querying truth members: {e}"))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("reading truth members: {e}"))?;

    let mut by_edition: BTreeMap<String, Vec<RegionMember>> = BTreeMap::new();
    for (edition, sha256) in rows {
        by_edition
            .entry(edition)
            .or_default()
            .push(RegionMember { sha256 });
    }
    Ok(by_edition)
}

/// Replace the whole truth document for a work: every page anyone has looked
/// at, and every box on it, on every edition.
///
/// Delete-then-reinsert inside one transaction, for `put_notes`'s reason.
/// `doc.taiyaku_truth` is not written anywhere — see `truth`'s doc comment.
/// A `truth_page` row is written for **every** key in `labelled.pages`,
/// including one whose box list is empty — that row is the only record that
/// the page was examined at all, and skipping it here would reintroduce the
/// gap `truth_page` exists to close.
///
/// `labelled.members` is written to `truth_member` **as given**, for every
/// edition in the document, including one with no pages: it is the record of
/// which archives these boxes were drawn against, and the only copy of it.
/// The labelling client stamps it fresh from the sidecar it is reading on
/// every write (`web/src/truthWrite.ts`'s `withPage`), so what arrives here is
/// what the labeller had in front of them.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn put_truth(conn: &Connection, work_id: i64, doc: &TruthDoc) -> Result<(), String> {
    let tx = conn
        .unchecked_transaction()
        .map_err(|e| format!("starting truth transaction: {e}"))?;
    tx.execute("DELETE FROM truth_box WHERE work_id = ?1", [work_id])
        .map_err(|e| format!("clearing truth boxes for work {work_id}: {e}"))?;
    tx.execute("DELETE FROM truth_page WHERE work_id = ?1", [work_id])
        .map_err(|e| format!("clearing truth pages for work {work_id}: {e}"))?;
    tx.execute("DELETE FROM truth_member WHERE work_id = ?1", [work_id])
        .map_err(|e| format!("clearing truth members for work {work_id}: {e}"))?;

    {
        let mut member_stmt = tx
            .prepare(
                "INSERT INTO truth_member (work_id, edition, ordinal, sha256)
                 VALUES (?1, ?2, ?3, ?4)",
            )
            .map_err(|e| format!("preparing truth-member insert: {e}"))?;
        let mut page_stmt = tx
            .prepare("INSERT INTO truth_page (work_id, edition, page) VALUES (?1, ?2, ?3)")
            .map_err(|e| format!("preparing truth-page insert: {e}"))?;
        let mut box_stmt = tx
            .prepare(
                "INSERT INTO truth_box (work_id, edition, page, x, y, w, h, axis, kind, ignore, text)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            )
            .map_err(|e| format!("preparing truth-box insert: {e}"))?;
        for (edition, labelled) in &doc.editions {
            // `(0i64..)` rather than `enumerate`: the column is an INTEGER
            // and rusqlite binds no `usize`, so this is the counter's type
            // rather than a conversion with an unreachable failure arm.
            for (ordinal, member) in (0i64..).zip(&labelled.members) {
                member_stmt
                    .execute(params![work_id, edition, ordinal, member.sha256])
                    .map_err(|e| {
                        format!("writing member {ordinal} of `{edition}`'s provenance: {e}")
                    })?;
            }
            for (page, regions) in &labelled.pages {
                page_stmt
                    .execute(params![work_id, edition, page])
                    .map_err(|e| format!("writing truth page `{edition}` page {page}: {e}"))?;
                for region in regions {
                    box_stmt
                        .execute(params![
                            work_id,
                            edition,
                            page,
                            region.x,
                            region.y,
                            region.w,
                            region.h,
                            region.axis.map(axis_text),
                            kind_text(region.kind),
                            region.ignore,
                            region.text,
                        ])
                        .map_err(|e| {
                            format!("writing a truth box on `{edition}` page {page}: {e}")
                        })?;
                }
            }
        }
    }

    tx.commit().map_err(|e| format!("committing truth: {e}"))
}

// --- alignments ------------------------------------------------------------

/// Replace every alignment and run a work holds with what `doc` carries.
///
/// **The fourth per-work document, and the odd one out.** Progress, notes and
/// truth are state a reader accumulates and the rows are their only home;
/// alignments are part of `taiyaku.json` itself, so they have a file *and*
/// rows, written by [`crate::import::sidecar`] on the way in and read back by
/// [`crate::project::sidecar`] on the way out. This function exists because
/// one route writes them outside an import: `taiyaku-serve`'s
/// `patch_alignments`, a reader dragging a filmstrip tile to say two pages
/// belong together (O43).
///
/// **A whole-document replace, `put_truth`'s rule** — later wins, with no
/// merge. That is right *here* and only here: the caller is the process that
/// holds the document, applying one correction to the copy it just validated
/// an `If-Match` against, so there is no second writer for a merge rule to
/// arbitrate between. The rule that decides what a *re-solve* does to a hand
/// correction is `Sidecar::merge_spoke`, applied by [`crate::import::reimport`]
/// before it ever reaches these rows; nothing here second-guesses it.
///
/// Only `alignment` and `run` are touched. A correction cannot add, remove or
/// rename an edition (`Sidecar::correct` writes `self.alignments` and nothing
/// else), so replacing the edition rows as well would be rewriting what was
/// not asked about.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn put_alignments(conn: &Connection, work_id: i64, doc: &Sidecar) -> Result<(), String> {
    let tx = crate::Nested::open(conn, "alignments")
        .map_err(|e| format!("starting alignments transaction: {e}"))?;
    crate::import::replace_alignments(&tx, work_id, doc)?;
    tx.commit()
        .map_err(|e| format!("committing alignments of work {work_id}: {e}"))
}

fn axis_text(axis: Axis) -> &'static str {
    match axis {
        Axis::Vertical => "v",
        Axis::Horizontal => "h",
    }
}

fn parse_axis(text: &str) -> Result<Axis, String> {
    match text {
        "v" => Ok(Axis::Vertical),
        "h" => Ok(Axis::Horizontal),
        other => Err(format!("`{other}` is not an axis")),
    }
}

fn kind_text(kind: Kind) -> &'static str {
    match kind {
        Kind::Dialogue => "dialogue",
        Kind::Narration => "narration",
        Kind::Sfx => "sfx",
        Kind::Logo => "logo",
        Kind::Credits => "credits",
        Kind::Other => "other",
    }
}

fn parse_kind(text: &str) -> Result<Kind, String> {
    match text {
        "dialogue" => Ok(Kind::Dialogue),
        "narration" => Ok(Kind::Narration),
        "sfx" => Ok(Kind::Sfx),
        "logo" => Ok(Kind::Logo),
        "credits" => Ok(Kind::Credits),
        "other" => Ok(Kind::Other),
        other => Err(format!("`{other}` is not a truth-box kind")),
    }
}

#[cfg(test)]
mod tests;
