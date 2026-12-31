//! A reader's rows follow the page they name from one work's edition to
//! another's, or to another key of the same work (chapters design §7): a
//! derive that files a chapter on another work takes its places and notes with
//! it, and `How::Copy` is there for a pack cut to copy them onto the piece
//! holding their page.
//!
//! A row lands with its anchor untouched, at the slot `state::` reads it at
//! there (O121, O240, O244), but for one whose anchor names no file any more,
//! which can take the page it is carried to ([`Anchor`]). One that cannot land
//! waits where it is, and none is overwritten, merged or deleted: a slot the
//! reader is in the middle of, or a note they wrote, has no file on disk to come
//! back from. Only [`follow_rekeyed`], and `derive::strays` by [`make_trips`],
//! move a row already on the target, a place older than the one that lands there.
//!
//! A position past every page of a volume its edition held reads that volume
//! through, and the volume is marked read at the end the reader sees, as if
//! they had turned to it (O801).

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use rusqlite::{Connection, params};
use taiyaku_core::{Direction, Edition, MemberPage, SlotOf};

use crate::state::{
    Aside, AtColumns, Numbering, at_columns, at_from_columns, copies_aside, onto_the_shown_copy,
    put_progress_at_with_end,
};
use crate::{EndObservation, Progress};

/// An edition a row may land on: work `work_id`'s edition `key`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Onto {
    pub work_id: i64,
    pub key: String,
}

/// Whether the source keeps a row that lands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum How {
    /// For a page that left `from`: a row lands and leaves it. A row whose
    /// page `from` still holds, as a member or a copy aside, reads there, so
    /// it stays and is not reported.
    Move,
    /// Like [`Self::Move`], but refresh the slot where the chapter edition
    /// still holds a row's page as a copy aside. A note still names its own
    /// page, so it uses the stored slot while its copy is set aside.
    MoveChapter,
    /// For a page `from` keeps while another work shows it too: every row
    /// whose page an `Onto` holds is copied there, the source untouched. Onto
    /// another work only: a note's key is (reader, work, id), so a copy of one
    /// to another key of its own work fails on the row it copies.
    #[cfg_attr(
        not(test),
        expect(
            dead_code,
            reason = "pack cuts' copy onto a cut's pieces asks for it; until \
                      then only follow::tests does"
        )
    )]
    Copy,
}

/// A row by its key on `from`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Row {
    Position { user_id: i64 },
    Note { user_id: i64, id: String },
}

/// Why a row stays where it is (O801).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Why {
    /// It has no anchor, so nothing says which work its page went to.
    NamesNoPage,
    /// No `Onto` holds its page.
    NoHolder,
    /// Two `Onto` of the kind that would take it hold its page, so nothing
    /// says which series it was read in.
    SeveralHolders,
    /// The reader already holds a position on the target edition. Off another
    /// work, neither reading is known to be the one they are in the middle of;
    /// off another key of the same work, the one there is as new or newer
    /// ([`follow_rekeyed`]).
    PositionHeld,
    /// The reader already holds a note of its id on the target work (O78).
    NoteIdHeld,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Waiting {
    pub row: Row,
    pub why: Why,
}

/// What one [`follow`] carried, and what it left waiting.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct Followed {
    pub positions: usize,
    pub notes: usize,
    pub waiting: Vec<Waiting>,
}

/// What the calls of [`follow_rekeyed`] in one derive have carried.
#[derive(Debug, Default)]
pub(crate) struct Carried {
    /// Where each place stood, by its reader and the (work, key) it is on now.
    stood: BTreeMap<(i64, i64, String), Stood>,
    /// How many places a newer one then sent back where they stood, each
    /// counted in the [`Followed::positions`] of the call that carried it.
    pub returned: usize,
}

/// The work, key and slot a place stood at.
#[derive(Debug)]
struct Stood {
    work_id: i64,
    key: String,
    slot: i64,
}

/// Carry each position and note on work `from.0`'s edition `from.1` to the
/// one `onto` edition that holds the page it names, at the slot that page
/// shows there (`Holder::holds`), in one transaction.
///
/// An edition holding the page as a member wins over one holding it as a copy
/// aside (`state::copies_aside`), as it shows the page itself. A row that
/// cannot land waits (`Why`); one naming no page is reported only where
/// `from` holds no edition: elsewhere it still reads at its stored slot.
///
/// # Errors
///
/// Returns an error if SQLite fails, if a work's stored reading direction is
/// not one this crate writes, or if a row's anchor has some but not all of
/// `at_sha256`, `at_nth` and `at_page` set, or a half with none of them.
pub(crate) fn follow(
    conn: &Connection,
    from: (i64, &str),
    onto: &[Onto],
    how: How,
) -> Result<Followed, String> {
    carry(conn, from, onto, how, None, None)
}

/// [`follow`] with [`How::Move`] off an edition that goes as its files took
/// another key or one is now a spare. Where the reader has a place on the one
/// of the same work it goes to, the later saved ends there, as
/// `state::NEWEST_FIRST` opens it, and the other is offered every edition in
/// its turn, to wait on `from`'s key if none takes it. Of one time, both stay.
///
/// Two places that met on one key each go to their own again once that key
/// goes, whichever edition is followed first; while another file keeps it, that
/// is left to `derive::strays::send_home` (O968).
///
/// # Errors
///
/// As [`follow`].
pub(crate) fn follow_rekeyed(
    conn: &Connection,
    from: (i64, &str),
    onto: &[Onto],
    beside: &[Onto],
    carried: &mut Carried,
) -> Result<Followed, String> {
    let rekeyed = Rekeyed { beside, carried };
    carry(conn, from, onto, How::Move, None, Some(rekeyed))
}

/// What [`follow_rekeyed`] asks of [`carry`] past a [`follow`].
struct Rekeyed<'a> {
    /// The work's other editions. A row whose page none of `onto` holds goes to
    /// the one that shows it: a place that made way for a newer one can stand on
    /// a key whose files it never named. A copy held aside takes none here;
    /// `derive::strays::send_home` takes such a row to a copy that is shown.
    beside: &'a [Onto],
    /// Where the places it moved before stood, for one that makes way to go back.
    carried: &'a mut Carried,
}

/// [`follow`] with [`How::Move`] for only the rows on `from` whose anchor
/// names one of `named`; every other row stays as it is, unreported. For a
/// volume's edition that held a chapter as a copy aside: a row naming the
/// volume's own file stays with it, as the copies design keeps a mover's.
///
/// # Errors
///
/// As [`follow`].
pub(crate) fn follow_naming(
    conn: &Connection,
    from: (i64, &str),
    onto: &[Onto],
    named: &BTreeSet<String>,
) -> Result<Followed, String> {
    carry(conn, from, onto, How::Move, Some(named), None)
}

/// [`follow`], for only the rows naming one of `named` where it is given, and
/// as [`follow_rekeyed`] where `rekeyed` is.
fn carry(
    conn: &Connection,
    from: (i64, &str),
    onto: &[Onto],
    how: How,
    named: Option<&BTreeSet<String>>,
    rekeyed: Option<Rekeyed<'_>>,
) -> Result<Followed, String> {
    let (from_work, from_key) = from;
    let tx = crate::Nested::open(conn, "follow").map_err(|e| {
        format!("starting to follow the rows of `{from_key}` on work {from_work}: {e}")
    })?;
    let source = Holder::read(&tx, from_work, from_key)?;
    let takers = onto.len();
    let (beside, mut carried) = match rekeyed {
        Some(Rekeyed { beside, carried }) => (beside, Some(carried)),
        None => (&[][..], None),
    };
    let onto: Vec<&Onto> = onto.iter().chain(beside).collect();
    let targets = onto
        .iter()
        .map(|onto| Holder::read(&tx, onto.work_id, &onto.key))
        .collect::<Result<Vec<_>, _>>()?;

    let mut followed = Followed::default();
    let mut landed_positions: BTreeMap<usize, BTreeSet<i64>> = BTreeMap::new();
    let mut refreshed = false;
    // With each row, why it waits if nothing takes it, where that is settled:
    // a place that made way for a newer one, whatever page it names.
    let mut offered: VecDeque<(AnchoredRow, Option<Why>)> = rows_on(&tx, from_work, from_key)?
        .into_iter()
        .map(|row| (row, None))
        .collect();
    while let Some(((row, stored, at), made_way)) = offered.pop_front() {
        if !names_one_of(at.as_ref(), named) {
            continue;
        }
        let Some(at) = at else {
            if source.is_none() {
                followed.waiting.push(Waiting {
                    row,
                    why: made_way.unwrap_or(Why::NamesNoPage),
                });
            }
            continue;
        };
        if matches!(how, How::Move | How::MoveChapter)
            && let Some(held) = source.as_ref().and_then(|source| source.holds(&at))
        {
            if how == How::MoveChapter
                && let Holds::Aside(slot) = held
                && i64::from(slot) != stored
            {
                let here = Onto {
                    work_id: from_work,
                    key: from_key.to_owned(),
                };
                land(&tx, &row, from, &here, Some(slot), how)?;
                refreshed = true;
            }
            continue;
        }
        let (target, slot) = match landing(&targets, takers, &at) {
            Ok(found) => found,
            Err(why) => {
                let why = made_way.unwrap_or(why);
                followed.waiting.push(Waiting { row, why });
                continue;
            }
        };
        let onto = onto[target];
        if let Some(why) = already_held(&tx, &row, from_work, onto)? {
            if let (Row::Position { user_id }, Some(carried)) = (&row, carried.as_deref_mut())
                && onto.work_id == from_work
                && newer(&tx, *user_id, from, &onto.key)?
            {
                let home = carried
                    .stood
                    .remove(&(*user_id, onto.work_id, onto.key.clone()));
                carried.returned += usize::from(home.is_some());
                if take_over(&tx, *user_id, from, &onto.key, slot, home.as_ref())? {
                    // `onto` now holds a later saved place, so this ends.
                    let left = rows_on(&tx, from_work, from_key)?
                        .into_iter()
                        .filter(|(left, ..)| *left == row)
                        .map(|left| (left, Some(why)));
                    offered.extend(left);
                }
            } else {
                followed.waiting.push(Waiting { row, why });
                continue;
            }
        } else {
            land(&tx, &row, from, onto, Some(slot), how)?;
        }
        match row {
            Row::Position { user_id } => {
                followed.positions += 1;
                landed_positions.entry(target).or_default().insert(user_id);
                if let Some(carried) = carried.as_deref_mut() {
                    carried.stood.insert(
                        (user_id, onto.work_id, onto.key.clone()),
                        Stood {
                            work_id: from_work,
                            key: from_key.to_owned(),
                            slot: stored,
                        },
                    );
                }
            }
            Row::Note { .. } => followed.notes += 1,
        }
    }
    for (target, readers) in landed_positions {
        crate::fold::keep_position_end_identity(
            &tx,
            onto[target].work_id,
            &onto[target].key,
            Some(&readers),
        )?;
    }
    // A derive finding every row already at its slot commits no transaction
    // for them.
    if !refreshed && followed.positions == 0 && followed.notes == 0 {
        return Ok(followed);
    }
    tx.commit().map_err(|e| {
        format!("committing the rows followed off `{from_key}` of work {from_work}: {e}")
    })?;
    Ok(followed)
}

/// Whether a row naming the page `at` is one [`follow_naming`] weighs for
/// `named`; every row is one without a `named`.
fn names_one_of(at: Option<&MemberPage>, named: Option<&BTreeSet<String>>) -> bool {
    named.is_none_or(|named| at.is_some_and(|at| named.contains(&at.sha256)))
}

/// How many rows stand on `from`, or with `named` how many of them
/// [`follow_naming`] weighs.
///
/// # Errors
///
/// As [`follow`], reading the rows.
pub(crate) fn rows_weighed(
    conn: &Connection,
    from: (i64, &str),
    named: Option<&BTreeSet<String>>,
) -> Result<usize, String> {
    let rows = rows_on(conn, from.0, from.1)?;
    Ok(rows
        .iter()
        .filter(|(_, _, at)| names_one_of(at.as_ref(), named))
        .count())
}

/// What [`follow_row`] does with the anchor of the row it carries. A row whose
/// anchor names bytes no file has is read by its slot, as the file its edition
/// shows there: another book, where one hides the row's own.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Anchor {
    /// It stays as it is.
    Kept,
    /// It becomes the page the row is carried to, on whichever work the row ends.
    Taken,
    /// The same, but only where the row ends on an edition that does not show it.
    TakenWhereHidden,
}

/// What [`follow_row`] did with a row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Went {
    /// It is on another work now, or under another key of its own.
    Moved,
    /// Its reader holds a row of its key on the work that would take it, which
    /// can be carried off that itself.
    Waits,
    /// It is where it was.
    Stays,
}

/// Carry one row of work `from.0`'s edition `from.1`, which read there at slot
/// `stood`, in one transaction to the one `onto` edition holding `at`: a page
/// the caller read for it, where the row's own anchor names none any edition
/// holds or one `from` keeps after its files left. `onto` can name `from`, where
/// a row whose page still shows at `stood` keeps its slot.
///
/// The row's anchor becomes `at` as `anchor` says, where it is if it waits or no
/// `onto` takes it.
///
/// # Errors
///
/// As [`follow`].
pub(crate) fn follow_row(
    conn: &Connection,
    from: (i64, &str),
    (row, stood): (&Row, u32),
    onto: &[Onto],
    (at, anchor): (&MemberPage, Anchor),
) -> Result<Went, String> {
    let (from_work, from_key) = from;
    let tx = crate::Nested::open(conn, "follow_row")
        .map_err(|e| format!("starting to follow {row:?} off work {from_work}: {e}"))?;
    // A fold can have taken the row with its work since the caller read it.
    let Some((.., named)) =
        (rows_on(&tx, from_work, from_key)?.into_iter()).find(|(held, ..)| held == row)
    else {
        return Ok(Went::Stays);
    };
    let targets = onto
        .iter()
        .map(|onto| Holder::read(&tx, onto.work_id, &onto.key))
        .collect::<Result<Vec<_>, _>>()?;
    let mut went = Went::Stays;
    let mut on = Onto {
        work_id: from_work,
        key: from_key.to_owned(),
    };
    let mut is_shown = false;
    let mut is_written = false;
    if let Ok((target, slot)) = landing(&targets, targets.len(), at) {
        let onto = &onto[target];
        if *onto != on && already_held(&tx, row, from_work, onto)?.is_some() {
            went = Went::Waits;
        } else {
            if *onto != on {
                went = Went::Moved;
            }
            if *onto != on || slot != stood {
                land(&tx, row, from, onto, Some(slot), How::Move)?;
                is_written = true;
            }
            is_shown = (targets[target].as_ref())
                .is_some_and(|holder| holder.edition.slot_of(at, holder.reading).is_some());
            on = onto.clone();
        }
    }
    let is_taken = match anchor {
        Anchor::Kept => false,
        Anchor::Taken => true,
        Anchor::TakenWhereHidden => !is_shown,
    };
    if is_taken && named.as_ref() != Some(at) {
        anchor_row(&tx, row, &on, at)?;
        is_written = true;
    }
    if !is_written {
        return Ok(went);
    }
    if let Row::Position { user_id } = row {
        let reader = BTreeSet::from([*user_id]);
        crate::fold::keep_position_end_identity(&tx, on.work_id, &on.key, Some(&reader))?;
    }
    tx.commit()
        .map_err(|e| format!("committing {row:?} followed off work {from_work}: {e}"))?;
    Ok(went)
}

/// Write `at` as the page `row` names, on `on`.
fn anchor_row(conn: &Connection, row: &Row, on: &Onto, at: &MemberPage) -> Result<(), String> {
    let (sha256, nth, page, half) = at_columns(Some(at));
    let written = match row {
        Row::Position { user_id } => conn.execute(
            "UPDATE progress SET at_sha256 = ?1, at_nth = ?2, at_page = ?3, at_half = ?4
              WHERE user_id = ?5 AND work_id = ?6 AND edition = ?7",
            params![sha256, nth, page, half, user_id, on.work_id, on.key],
        ),
        Row::Note { user_id, id } => conn.execute(
            "UPDATE note SET at_sha256 = ?1, at_nth = ?2, at_page = ?3, at_half = ?4
              WHERE user_id = ?5 AND work_id = ?6 AND id = ?7",
            params![sha256, nth, page, half, user_id, on.work_id, id],
        ),
    };
    written.map(drop).map_err(|e| {
        format!(
            "anchoring {row:?} on `{}` of work {} to the file it reads: {e}",
            on.key, on.work_id
        )
    })
}

/// One edition's layout, with the copies it does not show.
pub(crate) struct Holder {
    edition: Edition,
    reading: Direction,
    aside: Aside,
}

/// Where an edition holds a page, with the slot a row on it lands at.
pub(crate) enum Holds {
    Member(u32),
    Aside(u32),
}

impl Holder {
    /// `None` where work `work_id` holds no edition `key`.
    pub(crate) fn read(conn: &Connection, work_id: i64, key: &str) -> Result<Option<Self>, String> {
        let Some((edition, reading)) = crate::project::layout(conn, work_id, key)? else {
            return Ok(None);
        };
        Ok(Some(Self {
            edition,
            reading,
            aside: copies_aside(conn, work_id, key)?,
        }))
    }

    /// The slot `at`'s page shows here, its page's first where its half is
    /// not held: as a member's page, else as the shown copy's page a copy
    /// aside opens on. A position resolves to the same slot on read
    /// (`state::resolve_position`); a note on a half or a copy reads stale.
    pub(crate) fn holds(&self, at: &MemberPage) -> Option<Holds> {
        if let Some(found) = self.edition.slot_of(at, self.reading) {
            return Some(Holds::Member(slot_shown(found)));
        }
        let shown = onto_the_shown_copy(&self.edition, at, &self.aside)?;
        self.edition
            .slot_of(&shown, self.reading)
            .map(|found| Holds::Aside(slot_shown(found)))
    }

    /// The slot `at`'s page shows here, where it is a page of a file this
    /// edition shows, and not of a copy aside.
    pub(crate) fn shows(&self, at: &MemberPage) -> Option<u32> {
        match self.holds(at)? {
            Holds::Member(slot) => Some(slot),
            Holds::Aside(_) => None,
        }
    }
}

const fn slot_shown(found: SlotOf) -> u32 {
    match found {
        SlotOf::Exact(slot) | SlotOf::Widened(slot) | SlotOf::PageOnly(slot) => slot,
    }
}

/// Which of `targets` takes `at`, by index, and the slot it lands at. Those
/// past the first `takers` are [`follow_rekeyed`]'s `beside`.
fn landing(
    targets: &[Option<Holder>],
    takers: usize,
    at: &MemberPage,
) -> Result<(usize, u32), Why> {
    let mut members = Vec::new();
    let mut aside = Vec::new();
    let mut beside = Vec::new();
    for (index, target) in targets.iter().enumerate() {
        match target.as_ref().and_then(|target| target.holds(at)) {
            Some(Holds::Member(slot)) if index < takers => members.push((index, slot)),
            Some(Holds::Aside(slot)) if index < takers => aside.push((index, slot)),
            Some(Holds::Member(slot)) => beside.push((index, slot)),
            Some(Holds::Aside(_)) | None => {}
        }
    }
    let holders = [members, aside, beside]
        .into_iter()
        .find(|holders| !holders.is_empty())
        .unwrap_or_default();
    match holders.as_slice() {
        [] => Err(Why::NoHolder),
        [one] => Ok(*one),
        _ => Err(Why::SeveralHolders),
    }
}

/// A reader's row, its stored slot and the page it names.
pub(crate) type AnchoredRow = (Row, i64, Option<MemberPage>);

/// Every position, then every note, on work `work_id`'s edition `key`, by reader.
pub(crate) fn rows_on(
    conn: &Connection,
    work_id: i64,
    key: &str,
) -> Result<Vec<AnchoredRow>, String> {
    let failed = |e| format!("reading the rows on `{key}` of work {work_id}: {e}");
    let at = |row: &rusqlite::Row<'_>, first: usize| -> rusqlite::Result<AtColumns> {
        Ok(AtColumns {
            sha256: row.get(first)?,
            nth: row.get(first + 1)?,
            page: row.get(first + 2)?,
            half: row.get(first + 3)?,
        })
    };
    let positions = conn
        .prepare(
            "SELECT user_id, slot, at_sha256, at_nth, at_page, at_half FROM progress
              WHERE work_id = ?1 AND edition = ?2 ORDER BY user_id",
        )
        .and_then(|mut statement| {
            statement
                .query_map(params![work_id, key], |row| {
                    Ok((
                        Row::Position {
                            user_id: row.get(0)?,
                        },
                        row.get(1)?,
                        at(row, 2)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .map_err(failed)?;
    let notes = conn
        .prepare(
            "SELECT user_id, id, slot, at_sha256, at_nth, at_page, at_half FROM note
              WHERE work_id = ?1 AND edition = ?2 ORDER BY user_id, id",
        )
        .and_then(|mut statement| {
            statement
                .query_map(params![work_id, key], |row| {
                    Ok((
                        Row::Note {
                            user_id: row.get(0)?,
                            id: row.get(1)?,
                        },
                        row.get(2)?,
                        at(row, 3)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .map_err(failed)?;
    positions
        .into_iter()
        .chain(notes)
        .map(|(row, slot, columns)| {
            let at = at_from_columns(columns)
                .map_err(|e| format!("{row:?} on `{key}` of work {work_id} has {e}"))?;
            Ok((row, slot, at))
        })
        .collect()
}

/// Why `row` of work `from_work` cannot land on `onto`, if its reader already
/// holds its key there. A note's key is (reader, work, id), so on its own work
/// the row this would find is the note itself.
fn already_held(
    conn: &Connection,
    row: &Row,
    from_work: i64,
    onto: &Onto,
) -> Result<Option<Why>, String> {
    let (held, why) = match row {
        Row::Position { user_id } => (
            conn.query_row(
                "SELECT EXISTS (SELECT 1 FROM progress
                                 WHERE user_id = ?1 AND work_id = ?2 AND edition = ?3)",
                params![user_id, onto.work_id, onto.key],
                |row| row.get::<_, bool>(0),
            ),
            Why::PositionHeld,
        ),
        Row::Note { .. } if onto.work_id == from_work => return Ok(None),
        Row::Note { user_id, id } => (
            conn.query_row(
                "SELECT EXISTS (SELECT 1 FROM note WHERE user_id = ?1 AND work_id = ?2 AND id = ?3)",
                params![user_id, onto.work_id, id],
                |row| row.get::<_, bool>(0),
            ),
            Why::NoteIdHeld,
        ),
    };
    let held =
        held.map_err(|e| format!("reading what work {} holds of {row:?}: {e}", onto.work_id))?;
    Ok(held.then_some(why))
}

/// Whether reader `user_id`'s place on work `work_id`'s `from_key` is newer
/// than theirs on its `to_key`, times compared as `state::NEWEST_FIRST` does.
fn newer(
    conn: &Connection,
    user_id: i64,
    (work_id, from_key): (i64, &str),
    to_key: &str,
) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM progress moving
                          JOIN progress held ON held.user_id = moving.user_id
                                            AND held.work_id = moving.work_id
                         WHERE moving.user_id = ?1 AND moving.work_id = ?2
                           AND moving.edition = ?3 AND held.edition = ?4
                           AND moving.updated > held.updated)",
        params![user_id, work_id, from_key, to_key],
        |row| row.get(0),
    )
    .map_err(|e| {
        format!(
            "comparing reader {user_id}'s places on `{from_key}` and `{to_key}` of work \
             {work_id}: {e}"
        )
    })
}

/// The key a place stands under while [`take_over`] moves the one whose key it
/// takes, as `progress` holds one per key: no edition's, since no path and no
/// key a person types holds a NUL.
const BETWEEN_KEYS: &str = "\0";

/// Put reader `user_id`'s place on work `work_id`'s `from_key` on its `to_key`
/// at `slot`, and the one there back at `home`, or on `from_key` with none. A
/// place already on `home`'s key takes `from_key`: one an earlier call put
/// there, off `to_key` or another key, since two places can have one home.
/// Answers whether one is left on `from_key`.
fn take_over(
    conn: &Connection,
    user_id: i64,
    (work_id, from_key): (i64, &str),
    to_key: &str,
    slot: u32,
    home: Option<&Stood>,
) -> Result<bool, String> {
    let put = |from: (i64, &str), onto: (i64, &str), slot: Option<i64>| {
        conn.execute(
            "UPDATE progress SET work_id = ?1, edition = ?2, slot = coalesce(?3, slot)
              WHERE user_id = ?4 AND work_id = ?5 AND edition = ?6",
            params![onto.0, onto.1, slot, user_id, from.0, from.1],
        )
        .map_err(|e| {
            format!("putting reader {user_id}'s newer place on `{to_key}` of work {work_id}: {e}")
        })
    };
    put(
        (work_id, from_key),
        (work_id, BETWEEN_KEYS),
        Some(i64::from(slot)),
    )?;
    let left = if let Some(Stood {
        work_id: at,
        key,
        slot,
    }) = home
    {
        let left = put((*at, key), (work_id, from_key), None)?;
        put((work_id, to_key), (*at, key), Some(*slot))?;
        left
    } else {
        put((work_id, to_key), (work_id, from_key), None)?
    };
    put((work_id, BETWEEN_KEYS), (work_id, to_key), None)?;
    Ok(left > 0)
}

/// One row's move, worked out by the caller. `None` keeps the row's slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Trip {
    pub row: Row,
    pub from: Onto,
    pub onto: Onto,
    pub slot: Option<u32>,
}

/// Make each of `trips`, every other column of its row as it stands. Every
/// place leaves its key before any lands, so places can change keys with each
/// other. A note needs no key to stand under meanwhile, as its edition is no
/// part of its own.
///
/// The caller holds the transaction and answers for each landing key being free
/// by then.
///
/// # Errors
///
/// Returns an error if SQLite fails, as it does where a landing key is held.
pub(crate) fn make_trips(conn: &Connection, trips: &[Trip]) -> Result<(), String> {
    let between = |from: &Onto| Onto {
        work_id: from.work_id,
        key: format!("{BETWEEN_KEYS}{}", from.key),
    };
    let is_place = |row: &Row| matches!(row, Row::Position { .. });
    for Trip { row, from, .. } in trips.iter().filter(|trip| is_place(&trip.row)) {
        let left = (from.work_id, from.key.as_str());
        land(conn, row, left, &between(from), None, How::Move)?;
    }
    for Trip {
        row,
        from,
        onto,
        slot,
    } in trips
    {
        let from = if is_place(row) {
            between(from)
        } else {
            from.clone()
        };
        land(conn, row, (from.work_id, &from.key), onto, *slot, How::Move)?;
    }
    Ok(())
}

/// Whether a position at `at` on the edition `order` holds in page order has
/// read a piece through: the edition holds `at`'s page and at least one page
/// `in_piece` names, and every such page comes before `at`'s. In page order,
/// not slot order, since a spread's halves are one page; by page, not file,
/// since a pack cut's pieces are parts of one file.
pub(crate) fn read_through(
    order: &PageOrder,
    at: &MemberPage,
    in_piece: impl Fn(&MemberPage) -> bool,
) -> bool {
    let Some(reached) = order.position(at) else {
        return false;
    };
    let mut collected = order
        .pages
        .iter()
        .enumerate()
        .filter(|(_, page)| in_piece(page))
        .peekable();
    // Strictly before: a piece holding the page the reader stands on is one
    // they are still in, whether that page is its first or its last.
    collected.peek().is_some() && collected.all(|(index, _)| index < reached)
}

// Thread-local for the reason `derive::REL_PATHS_BY_SERIES_CALLS` gives.
#[cfg(test)]
thread_local! {
    /// How many times [`PageOrder::of`] ran on the calling thread.
    pub(crate) static PAGE_ORDERS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// An edition's pages in page order, each as an anchor names it and found by
/// that name without a walk of the list. A derive builds one per source
/// edition and asks [`read_through`] of it for every position and volume, so
/// a large entry with many readers and volumes is put in order once.
pub(crate) struct PageOrder {
    /// Each page, in page order.
    pages: Vec<MemberPage>,
    /// Each page's index in `pages`, by digest, then by occurrence and page.
    index: BTreeMap<String, BTreeMap<(u32, u32), usize>>,
}

impl PageOrder {
    /// `edition`'s pages in page order. A file's occurrence counts every
    /// earlier member of its digest, paged or not, as an anchor counts it; a
    /// member of no pages holds no page.
    pub(crate) fn of(edition: &Edition) -> Self {
        #[cfg(test)]
        PAGE_ORDERS.with(|built| built.set(built.get() + 1));
        let mut seen: BTreeMap<&str, u32> = BTreeMap::new();
        let mut pages = Vec::new();
        let mut index: BTreeMap<String, BTreeMap<(u32, u32), usize>> = BTreeMap::new();
        for member in &edition.members {
            let nth = seen.entry(&member.sha256).or_default();
            let of_digest = index.entry(member.sha256.clone()).or_default();
            for page in 0..member.pages {
                of_digest.insert((*nth, page), pages.len());
                pages.push(MemberPage {
                    sha256: member.sha256.clone(),
                    nth: *nth,
                    page,
                    half: None,
                });
            }
            *nth += 1;
        }
        Self { pages, index }
    }

    /// Where `at`'s page stands in page order, if the edition holds it; not
    /// its half, since a spread's halves are one page.
    fn position(&self, at: &MemberPage) -> Option<usize> {
        self.index
            .get(at.sha256.as_str())?
            .get(&(at.nth, at.page))
            .copied()
    }
}

/// What [`mark_read`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[expect(
    clippy::enum_variant_names,
    reason = "the variants name what the call did, of which a mark is one"
)]
pub(crate) enum Marked {
    /// A position stands at the end the reader sees, with its evidence.
    Marked,
    /// The reader already holds a position there, which may be the reading
    /// they are in the middle of, so it stays as it is.
    Held,
    /// No end the reader could turn to: their grant shows no page of the
    /// edition, or a member it shows is not paged, so no comic observation
    /// names its end.
    NoEnd,
}

/// Mark work `work_id`'s edition `key` read for reader `user_id` as their own
/// turn to its last page would: a position at the last slot their grant shows,
/// anchored on its page, with the comic end evidence finished is read off
/// (O809). Dated `updated`, the time of the reading that went past it, so a
/// volume read long ago does not come to the top of Continue.
///
/// Nothing is written unless `finished::accepts_observation` takes the
/// evidence as it would a live turn's, so a mark is finished exactly where
/// that turn would be.
///
/// # Errors
///
/// Returns an error if SQLite fails or a work's stored reading direction is
/// not one this crate writes.
pub(crate) fn mark_read(
    conn: &Connection,
    user_id: i64,
    work_id: i64,
    key: &str,
    updated: &str,
) -> Result<Marked, String> {
    let failed = |e| format!("marking `{key}` of work {work_id} read for reader {user_id}: {e}");
    let tx = crate::Nested::open(conn, "mark_read").map_err(failed)?;
    let onto = Onto {
        work_id,
        key: key.to_owned(),
    };
    if already_held(&tx, &Row::Position { user_id }, onto.work_id, &onto)?.is_some() {
        return Ok(Marked::Held);
    }
    let access = crate::account::access_for(&tx, user_id)?;
    let asked = (work_id, onto.key);
    let Some(&slot) =
        crate::finished::last_slots(&tx, &access, std::slice::from_ref(&asked))?.get(&asked)
    else {
        return Ok(Marked::NoEnd);
    };
    let Some(at) = crate::project::layout(&tx, work_id, key)?
        .and_then(|(edition, reading)| edition.member_page(slot, reading))
    else {
        return Ok(Marked::NoEnd);
    };
    let end = EndObservation::Comic { at: at.clone() };
    if !crate::finished::accepts_observation(&tx, &access, work_id, key, Some(&at), &end)? {
        return Ok(Marked::NoEnd);
    }
    put_progress_at_with_end(
        &tx,
        work_id,
        user_id,
        &Progress {
            edition: asked.1,
            slot,
        },
        Some(updated),
        Numbering::Store,
        Some(&end),
    )?;
    tx.commit().map_err(failed)?;
    Ok(Marked::Marked)
}

/// Write `row` of `from` onto `onto` at `slot`, or at its own with none, every
/// other column as it stands. A move is an `UPDATE` of the row itself, so none
/// is ever deleted.
fn land(
    conn: &Connection,
    row: &Row,
    (from_work, from_key): (i64, &str),
    onto: &Onto,
    slot: Option<u32>,
    how: How,
) -> Result<(), String> {
    let written = match (row, how) {
        (Row::Position { user_id }, How::Move | How::MoveChapter) => conn.execute(
            "UPDATE progress SET work_id = ?1, edition = ?2, slot = coalesce(?3, slot)
              WHERE user_id = ?4 AND work_id = ?5 AND edition = ?6",
            params![onto.work_id, onto.key, slot, user_id, from_work, from_key],
        ),
        (Row::Position { user_id }, How::Copy) => conn.execute(
            "INSERT INTO progress
               (user_id, work_id, edition, slot, updated, completed_at, read_count,
                at_sha256, at_nth, at_page, at_half, end_observation, save_id)
             SELECT user_id, ?1, ?2, coalesce(?3, slot), updated, completed_at, read_count,
                    at_sha256, at_nth, at_page, at_half, end_observation, save_id
               FROM progress WHERE user_id = ?4 AND work_id = ?5 AND edition = ?6",
            params![onto.work_id, onto.key, slot, user_id, from_work, from_key],
        ),
        (Row::Note { user_id, id }, How::Move | How::MoveChapter) => conn.execute(
            "UPDATE note SET work_id = ?1, edition = ?2, slot = coalesce(?3, slot)
              WHERE user_id = ?4 AND work_id = ?5 AND id = ?6",
            params![onto.work_id, onto.key, slot, user_id, from_work, id],
        ),
        (Row::Note { user_id, id }, How::Copy) => conn.execute(
            "INSERT INTO note
               (user_id, id, work_id, edition, slot, rx, ry, rw, rh, color, body, created,
                updated, at_sha256, at_nth, at_page, at_half, ts, te)
             SELECT user_id, id, ?1, ?2, coalesce(?3, slot), rx, ry, rw, rh, color, body, created,
                    updated, at_sha256, at_nth, at_page, at_half, ts, te
               FROM note WHERE user_id = ?4 AND work_id = ?5 AND id = ?6",
            params![onto.work_id, onto.key, slot, user_id, from_work, id],
        ),
    };
    written.map(drop).map_err(|e| {
        format!(
            "following {row:?} off work {from_work} onto work {}: {e}",
            onto.work_id
        )
    })
}

#[cfg(test)]
pub(crate) mod tests;
