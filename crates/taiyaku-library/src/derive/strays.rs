//! A reader's row whose file left its edition goes to the edition of its work
//! that shows the file, at the end of every full derive. Where none does, it goes to
//! the one of another work of its series, for a chapter, or for a row on the series'
//! chapter entry, whose file can be a volume's or a book's by now.
//!
//! The steps before this one place rows by what became of their edition: one
//! folded, retired, or lost a chapter. This one asks only where each row's file
//! is, so it keeps no memory: a row it has to leave is asked again by the next
//! derive, and one already home is not touched.
//!
//! A row stays while its own edition has its file, shown or behind another copy,
//! but for a place that makes way for a newer one of the same reader ([`going`]).
//! None is deleted, merged or overwritten: a move writes the work, the edition and
//! the slot, so a place keeps its date and never passes one read since.

use std::cmp::Ordering;
use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet};

use rusqlite::{Connection, OptionalExtension, params};
use taiyaku_core::MemberPage;

use super::{DeriveReport, reading};
use crate::account::{Access, reader_access};
use crate::follow::{Holder, Onto, Row, Trip, make_trips};
use crate::state::{AtColumns, at_from_columns};

/// A work and the key of an edition there, whether or not the edition stands.
type At = (i64, String);

/// What a row takes up: one place an edition, one note an id, for each reader.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
enum Seat {
    Place { user: i64, work: i64, key: String },
    Note { user: i64, work: i64, id: String },
}

impl Seat {
    const fn work(&self) -> i64 {
        match self {
            Self::Place { work, .. } | Self::Note { work, .. } => *work,
        }
    }
}

/// The seat `row` takes up on `at`.
fn seat_on(row: &Row, (work, key): &At) -> Seat {
    match row {
        Row::Position { user_id } => Seat::Place {
            user: *user_id,
            work: *work,
            key: key.clone(),
        },
        Row::Note { user_id, id } => Seat::Note {
            user: *user_id,
            work: *work,
            id: id.clone(),
        },
    }
}

/// A row off its file's edition, and the one edition to send it to.
#[derive(Debug, Clone, PartialEq)]
struct Stray {
    row: Row,
    from: At,
    onto: At,
    slot: u32,
    updated: String,
    /// The page the row names.
    at: MemberPage,
}

/// A place that makes way for a newer one: it keeps its slot.
#[derive(Debug, Clone, PartialEq)]
struct Aside {
    user: i64,
    from: At,
    onto: At,
}

#[derive(Debug, Default, PartialEq)]
struct Plan {
    home: Vec<Stray>,
    aside: Vec<Aside>,
}

/// What the step made of one row, over every look it took: the report counts a row
/// once, by where it was when the step began.
struct Journey {
    row: Row,
    began: At,
    ended: At,
    /// The page the row names, if any.
    at: Option<MemberPage>,
    /// Whether it ends where its file is shown, not on a key it was pushed to.
    is_home: bool,
}

/// Which rows an earlier step of this derive already counted waiting.
pub(super) struct Counted<'a> {
    pub followed_off: &'a [At],
    pub before: &'a reading::Before,
}

impl Counted<'_> {
    /// Whether a row that names `at`, still on `from`, was counted waiting there.
    /// `holders` keeps each edition it reads, as many rows can leave one.
    fn knows(
        &self,
        conn: &Connection,
        holders: &mut BTreeMap<At, Option<Holder>>,
        from: &At,
        at: Option<&MemberPage>,
    ) -> Result<bool, String> {
        if self.followed_off.contains(from) {
            return Ok(true);
        }
        let on = (from.0, from.1.as_str());
        let Some(at) = at.filter(|at| self.before.counts(on, &at.sha256)) else {
            return Ok(false);
        };
        // An edition kept once its files left disk still holds the page, and
        // [`reading::follow_chapters`] passes over a row that reads there.
        let holder = match holders.entry(from.clone()) {
            Entry::Occupied(held) => held.into_mut(),
            Entry::Vacant(free) => free.insert(Holder::read(conn, on.0, on.1)?),
        };
        Ok((holder.as_ref()).is_none_or(|holder| holder.holds(at).is_none()))
    }
}

/// Send each row that names a page its own edition no longer has to the one
/// edition of its work, of those this derive wrote, that shows the page to the
/// row's reader, and count in `report` what moved and what made way. Where no
/// edition of its work shows the file, those that show it as a chapter on the other
/// works of its series are asked instead, and for a row on the series' chapter entry
/// those that show it at all.
///
/// So no row goes to a work this derive empties: an edition it wrote has a file.
///
/// # Errors
///
/// Returns an error if SQLite fails, or if a row's anchor has some but not all
/// of `at_sha256`, `at_nth` and `at_page` set, or a half with none of them.
pub(super) fn send_home(
    conn: &Connection,
    written_editions: &BTreeSet<At>,
    counted: &Counted<'_>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    // Worked out before a write transaction is opened, since a row can be blocked
    // for good and must not cost each derive one; and again inside it, since a
    // reader can save while a scan derives.
    if plan(conn, written_editions)?.home.is_empty() {
        return Ok(());
    }
    let tx = crate::Nested::open(conn, "derive_send_home")
        .map_err(|e| format!("starting to send readers' rows to their files: {e}"))?;
    // A place pushed off a key that had its file can be a stray where it now is,
    // and a note can go where another's id has left, so what moved is looked at
    // again here rather than by the next derive. It ends: a row that goes home is a
    // stray no more, and leaves only as a newer one of its reader pushes it. So the
    // newest goes once, and each older one once and once more for each such push.
    let mut journeys: BTreeMap<Seat, Journey> = BTreeMap::new();
    loop {
        let plan = plan(&tx, written_editions)?;
        if plan.home.is_empty() {
            break;
        }
        make_moves(&tx, plan, &mut journeys)?;
    }

    let mut holders = BTreeMap::new();
    let mut landed: BTreeMap<&At, BTreeSet<i64>> = BTreeMap::new();
    let (mut places, mut notes) = (0, 0);
    let (mut no_longer_waiting, mut now_waiting) = (0, 0);
    for journey in journeys.values().filter(|made| made.began != made.ended) {
        let was_waiting = counted.knows(&tx, &mut holders, &journey.began, journey.at.as_ref())?;
        if !journey.is_home {
            now_waiting += usize::from(!was_waiting);
            continue;
        }
        no_longer_waiting += usize::from(was_waiting);
        match journey.row {
            Row::Position { user_id } => {
                landed.entry(&journey.ended).or_default().insert(user_id);
                places += 1;
            }
            Row::Note { .. } => notes += 1,
        }
    }
    for ((work, key), readers) in landed {
        crate::fold::keep_position_end_identity(&tx, *work, key, Some(&readers))?;
    }
    tx.commit()
        .map_err(|e| format!("committing the rows sent to their files: {e}"))?;
    report.moved_positions += places;
    report.moved_notes += notes;
    // A reader can save on a key between its count and this step, and that row was
    // never counted, so the count can fall short of what is taken off.
    report.waiting_rows = (report.waiting_rows + now_waiting).saturating_sub(no_longer_waiting);
    Ok(())
}

/// Make the moves of `plan`, and bring `journeys`, each under the seat its row now
/// has, up to date with them.
fn make_moves(
    conn: &Connection,
    plan: Plan,
    journeys: &mut BTreeMap<Seat, Journey>,
) -> Result<(), String> {
    let as_onto = |(work_id, key): &At| Onto {
        work_id: *work_id,
        key: key.clone(),
    };
    let mut trips = Vec::new();
    let mut made = Vec::new();
    for stray in plan.home {
        trips.push(Trip {
            row: stray.row.clone(),
            from: as_onto(&stray.from),
            onto: as_onto(&stray.onto),
            slot: Some(stray.slot),
        });
        made.push(Journey {
            row: stray.row,
            began: stray.from,
            ended: stray.onto,
            at: Some(stray.at),
            is_home: true,
        });
    }
    for older in plan.aside {
        let row = Row::Position {
            user_id: older.user,
        };
        trips.push(Trip {
            row: row.clone(),
            from: as_onto(&older.from),
            onto: as_onto(&older.onto),
            slot: None,
        });
        made.push(Journey {
            row,
            at: page_named(conn, &older)?,
            began: older.from,
            ended: older.onto,
            is_home: false,
        });
    }
    make_trips(conn, &trips)?;
    // Each is taken from its seat before any is put on one, as rows change seats
    // with each other.
    for journey in &mut made {
        if let Some(earlier) = journeys.remove(&seat_on(&journey.row, &journey.began)) {
            journey.began = earlier.began;
        }
    }
    journeys.extend((made.into_iter()).map(|made| (seat_on(&made.row, &made.ended), made)));
    Ok(())
}

/// The page the place that steps aside names, if any.
fn page_named(conn: &Connection, older: &Aside) -> Result<Option<MemberPage>, String> {
    let (work, key) = &older.from;
    let columns = conn
        .prepare_cached(
            "SELECT at_sha256, at_nth, at_page, at_half FROM progress
              WHERE user_id = ?1 AND work_id = ?2 AND edition = ?3",
        )
        .and_then(|mut stmt| {
            stmt.query_row(params![older.user, work, key], |r| {
                Ok(AtColumns {
                    sha256: r.get(0)?,
                    nth: r.get(1)?,
                    page: r.get(2)?,
                    half: r.get(3)?,
                })
            })
        })
        .map_err(|e| format!("reading the page of the place on `{key}` of work {work}: {e}"))?;
    at_from_columns(columns).map_err(|e| {
        let user = older.user;
        format!("reader {user}'s place on `{key}` of work {work} has {e}")
    })
}

/// The strays the store holds and which of them can go.
fn plan(conn: &Connection, written_editions: &BTreeSet<At>) -> Result<Plan, String> {
    // A stray that its reader deletes between the two reads would have no seat in
    // the second.
    let _snapshot = crate::one_snapshot(conn)
        .map_err(|e| format!("starting a read of the rows off their file's edition: {e}"))?;
    let strays = strays(conn, written_editions)?;
    if strays.is_empty() {
        return Ok(Plan::default());
    }
    let taken = taken(conn, &strays)?;
    Ok(going(strays, &taken))
}

/// A row that names a page its own edition does not have.
struct Astray {
    row: Row,
    from: At,
    at: MemberPage,
    updated: String,
    /// What its own edition, where that stands, is a copy of.
    copy_of: Option<String>,
    /// The other editions that show the page's file: of its work, and of its series'
    /// other works those that [`rows_where`] reads.
    shown_by: BTreeSet<At>,
}

/// Each row off its file's edition with one edition to go to.
fn strays(conn: &Connection, written_editions: &BTreeSet<At>) -> Result<Vec<Stray>, String> {
    let mut holders: BTreeMap<At, Option<Holder>> = BTreeMap::new();
    let mut readers: BTreeMap<i64, Access> = BTreeMap::new();
    let mut sent: BTreeMap<(i64, At, String), bool> = BTreeMap::new();
    let mut strays = Vec::new();
    for astray in astray(conn, written_editions)? {
        let Astray {
            row,
            from,
            at,
            updated,
            copy_of,
            shown_by,
        } = astray;
        let (Row::Position { user_id } | Row::Note { user_id, .. }) = row;
        // Its own work's editions alone where one shows the file, even if the row can
        // go to none of them: it was read there, and waits there. An edition this
        // derive did not write still counts as showing a file gone from disk, so the
        // row waits then too (O1080).
        let on_its_work = shown_by.iter().any(|(work, _)| *work == from.0);
        let mut targets = Vec::new();
        for onto in shown_by {
            if on_its_work && onto.0 != from.0 {
                continue;
            }
            // A pick can swap the files of a copy apart and the copy it is set
            // apart from. A row sent after its file would not come back as the
            // pick is undone, since the file is then behind the copy shown.
            if on_its_work && copy_of.as_ref() == Some(&onto.1) {
                continue;
            }
            if !written_editions.contains(&onto) {
                continue;
            }
            if !holders.contains_key(&onto) {
                holders.insert(onto.clone(), Holder::read(conn, onto.0, &onto.1)?);
            }
            let Some(slot) = holders[&onto].as_ref().and_then(|holder| holder.shows(&at)) else {
                continue;
            };
            let access = match readers.entry(user_id) {
                Entry::Occupied(held) => held.into_mut(),
                Entry::Vacant(free) => free.insert(reader_access(conn, user_id)?),
            };
            let asked = (user_id, onto, at.sha256.clone());
            if !sent.contains_key(&asked) {
                let (_, onto, sha256) = &asked;
                let on = (onto.0, onto.1.as_str());
                let is_sent = crate::browse::sends_file(conn, access, on, sha256)?;
                sent.insert(asked.clone(), is_sent);
            }
            if sent[&asked] {
                targets.push((asked.1, slot));
            }
        }
        // Of two that show the page, nothing says which it was read in.
        if let Ok([(onto, slot)]) = <[_; 1]>::try_from(targets) {
            strays.push(Stray {
                row,
                from,
                onto,
                slot,
                updated,
                at,
            });
        }
    }
    Ok(strays)
}

/// Every row that names a page of a file its own edition does not have, and that
/// another edition of its work shows, or one of its series ([`rows_where`]).
fn astray(conn: &Connection, written_editions: &BTreeSet<At>) -> Result<Vec<Astray>, String> {
    let failed =
        |e: rusqlite::Error| format!("reading which rows are off their file's edition: {e}");
    let unwritten: Vec<i64> = conn
        .prepare("SELECT id, work_id, key FROM edition")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, (r.get(1)?, r.get(2)?))))?
                .collect::<rusqlite::Result<Vec<(i64, At)>>>()
        })
        .map_err(failed)?
        .into_iter()
        .filter(|(_, edition)| !written_editions.contains(edition))
        .map(|(id, _)| id)
        .collect();
    let mut found: BTreeMap<Seat, Astray> = BTreeMap::new();
    read_astray(conn, &off_every_edition(), None, &mut found)?;
    if !unwritten.is_empty() {
        let unwritten =
            serde_json::to_string(&unwritten).map_err(|e| format!("naming editions: {e}"))?;
        read_astray(conn, &on_a_kept_edition(), Some(&unwritten), &mut found)?;
    }
    Ok(found.into_values().collect())
}

/// Add to `found` what `sql` reads, a row of it for each edition that shows the
/// file.
fn read_astray(
    conn: &Connection,
    sql: &str,
    unwritten: Option<&str>,
    found: &mut BTreeMap<Seat, Astray>,
) -> Result<(), String> {
    let failed =
        |e: rusqlite::Error| format!("reading which rows are off their file's edition: {e}");
    let mut stmt = conn.prepare(sql).map_err(failed)?;
    let mut rows = stmt
        .query(rusqlite::params_from_iter(unwritten))
        .map_err(failed)?;
    while let Some(r) = rows.next().map_err(failed)? {
        let read = || -> rusqlite::Result<(Row, At, String, AtColumns, Option<String>, At)> {
            let user_id = r.get(0)?;
            let row = match r.get(1)? {
                Some(id) => Row::Note { user_id, id },
                None => Row::Position { user_id },
            };
            let columns = AtColumns {
                sha256: r.get(5)?,
                nth: r.get(6)?,
                page: r.get(7)?,
                half: r.get(8)?,
            };
            let from = (r.get(2)?, r.get(3)?);
            let shown_by = (r.get(10)?, r.get(11)?);
            Ok((row, from, r.get(4)?, columns, r.get(9)?, shown_by))
        };
        let (row, from, updated, columns, copy_of, onto) = read().map_err(failed)?;
        let at = at_from_columns(columns)
            .map_err(|e| format!("{row:?} on `{}` of work {} has {e}", from.1, from.0))?;
        let Some(at) = at else { continue };
        found
            .entry(seat_on(&row, &from))
            .or_insert_with(|| Astray {
                row,
                from,
                at,
                updated,
                copy_of,
                shown_by: BTreeSet::new(),
            })
            .shown_by
            .insert(onto);
    }
    Ok(())
}

/// Each place and note `r` that `astray` answers for, once for each other edition
/// of its work showing its file, and each of its series' other works showing it as a
/// chapter: a volume's own file on another work is a join's to follow
/// ([`super::joins::follow_files`]). A row on the series' chapter entry goes to one
/// showing it as anything: a volume renamed to a chapter brings its readers there, and
/// they must leave as it is renamed back.
/// The rows are read first and the rest from their digests, since a store holds far
/// fewer of them than files.
fn rows_where(astray: &str) -> String {
    format!(
        "WITH row_on AS (
             SELECT user_id, NULL AS note, work_id, edition, updated,
                    at_sha256, at_nth, at_page, at_half FROM progress
             UNION ALL
             SELECT user_id, id, work_id, edition, updated,
                    at_sha256, at_nth, at_page, at_half FROM note
         )
         SELECT r.user_id, r.note, r.work_id, r.edition, r.updated,
                r.at_sha256, r.at_nth, r.at_page, r.at_half, own.copy_of, t.work_id, t.key
           FROM row_on r
          CROSS JOIN member shown ON shown.sha256 = r.at_sha256
          CROSS JOIN edition t ON t.id = shown.edition_id
          CROSS JOIN work own_work ON own_work.id = r.work_id
          CROSS JOIN work their_work ON their_work.id = t.work_id
           LEFT JOIN edition own ON own.work_id = r.work_id AND own.key = r.edition
          WHERE CASE WHEN t.work_id = r.work_id THEN t.key <> r.edition
                     ELSE (shown.copy_chapter = 1 OR own_work.chapter_entry = 1)
                          AND their_work.series_id = own_work.series_id END
            AND {astray}"
    )
}

/// Whether an edition `e` that `which` answers for has the file of row `r` for the
/// row's key, shown or behind another copy, as `state::copies_aside` reads the
/// copies of a key. `which` can ask of the file, as `h`.
fn held_where(which: &str) -> String {
    let in_table = |table: &str| {
        format!(
            "EXISTS (SELECT 1 FROM edition e JOIN {table} h ON h.edition_id = e.id
                      WHERE e.work_id = r.work_id AND (e.key = r.edition OR e.copy_of = r.edition)
                        AND h.sha256 = r.at_sha256 AND {which})"
        )
    };
    format!("({} OR {})", in_table("member"), in_table("spare"))
}

/// The rows whose key has their file in no edition.
fn off_every_edition() -> String {
    rows_where(&format!("NOT {}", held_where("1")))
}

/// The rows whose key has their file only in an edition of `?1`, those this derive
/// did not write, and only once the last scan no longer found it where that edition
/// has it. The same bytes in another directory do not count, as one path is all an
/// edition can serve a file from; nor does the path with other bytes or none.
/// `browse::held_by` answers yes to both.
fn on_a_kept_edition() -> String {
    const UNWRITTEN: &str = "e.id IN (SELECT value FROM json_each(?1))";
    const STILL_THERE: &str = "EXISTS (
        SELECT 1 FROM root hr JOIN scan_entry he ON he.root_id = hr.id
         WHERE hr.id = h.root_id
           AND substr(h.path, 1, length(hr.path) + 1) = hr.path || '/'
           AND he.rel_path = substr(h.path, length(hr.path) + 2)
           AND coalesce(he.pages, 1) > 0
           AND coalesce(he.sha256, he.held_sha256, h.sha256) = h.sha256)";
    rows_where(&format!(
        "{} AND NOT {}",
        held_where(UNWRITTEN),
        held_where(&format!("(NOT {UNWRITTEN} OR {STILL_THERE})"))
    ))
}

/// Every seat of the readers of `strays` that one of them leaves or could land
/// on, with when the row there was saved.
fn taken(conn: &Connection, strays: &[Stray]) -> Result<BTreeMap<Seat, String>, String> {
    let failed = |e: rusqlite::Error| format!("reading what the readers of stray rows hold: {e}");
    let mut taken = BTreeMap::new();
    let mut read: BTreeSet<(i64, i64)> = BTreeSet::new();
    let mut places = conn
        .prepare("SELECT edition, updated FROM progress WHERE user_id = ?1 AND work_id = ?2")
        .map_err(failed)?;
    let mut note = conn
        .prepare("SELECT updated FROM note WHERE user_id = ?1 AND work_id = ?2 AND id = ?3")
        .map_err(failed)?;
    for stray in strays {
        for at in [&stray.from, &stray.onto] {
            match &stray.row {
                Row::Position { user_id } => {
                    if !read.insert((*user_id, at.0)) {
                        continue;
                    }
                    let held = places
                        .query_map(params![user_id, at.0], |r| Ok((r.get(0)?, r.get(1)?)))
                        .and_then(Iterator::collect::<rusqlite::Result<Vec<(String, String)>>>)
                        .map_err(failed)?;
                    taken.extend(held.into_iter().map(|(key, updated)| {
                        let place = seat_on(&stray.row, &(at.0, key));
                        (place, updated)
                    }));
                }
                Row::Note { user_id, id } => {
                    let held: Option<String> = note
                        .query_row(params![user_id, at.0, id], |r| r.get(0))
                        .optional()
                        .map_err(failed)?;
                    taken.extend(held.map(|updated| (seat_on(&stray.row, at), updated)));
                }
            }
        }
    }
    Ok(taken)
}

/// Where a row stands while [`going`] arranges them.
struct Standing<'a> {
    began: &'a Seat,
    now: Seat,
    updated: &'a str,
    /// Where its file is, for a stray whose key that changes.
    bound: Option<Seat>,
}

impl Standing<'_> {
    fn is_home(&self) -> bool {
        self.bound.as_ref() == Some(&self.now)
    }
}

/// Which strays can go, and which places make way. `taken` is every seat
/// filled as the step begins, the strays' own too, with its row's `updated`.
///
/// Of a reader's places bound for one key the newest goes, and none of two as new.
/// Within a work it pushes an older place there aside, to a key the ones that went
/// left; off another work it takes only a key that is free or left. A note goes to
/// another work only where nothing had its id.
fn going(strays: Vec<Stray>, taken: &BTreeMap<Seat, String>) -> Plan {
    let mut rows: Vec<Standing<'_>> = Vec::new();
    let mut seats: BTreeMap<Seat, usize> = BTreeMap::new();
    for (seat, updated) in taken {
        seats.insert(seat.clone(), rows.len());
        rows.push(Standing {
            began: seat,
            now: seat.clone(),
            updated,
            bound: None,
        });
    }
    // The strays whose key changes, in the sets whose rows can meet: those that
    // leave or are bound for one seat, directly or by way of others. Each set is
    // arranged alone, as a row blocked for good costs every row arranged with it
    // another look. A note on its own work keeps its key, so nothing is in its way.
    let trips: Vec<(Seat, Seat)> = strays
        .iter()
        .map(|stray| {
            (
                seat_on(&stray.row, &stray.from),
                seat_on(&stray.row, &stray.onto),
            )
        })
        .collect();
    let mut joined: BTreeMap<&Seat, &Seat> = BTreeMap::new();
    let mut row_of: Vec<Option<usize>> = Vec::new();
    for (from, onto) in &trips {
        let at = (from != onto).then(|| seats[from]);
        if let Some(at) = at {
            rows[at].bound = Some(onto.clone());
            let (one, other) = (set_of(&joined, from), set_of(&joined, onto));
            if one != other {
                joined.insert(one, other);
            }
        }
        row_of.push(at);
    }
    let mut bound_by_set: BTreeMap<&Seat, Vec<usize>> = BTreeMap::new();
    for ((from, _), at) in trips.iter().zip(&row_of) {
        if let Some(at) = at {
            bound_by_set
                .entry(set_of(&joined, from))
                .or_default()
                .push(*at);
        }
    }
    for bound in bound_by_set.values() {
        // A row held back while another was in its way can go once that has
        // moved, and must not wait for the next derive to. It ends: each landing
        // puts a newer row on a seat than one bound there before it.
        loop {
            let moves = one_round(&rows, &seats, taken, bound);
            if moves.is_empty() {
                break;
            }
            for (at, _) in &moves {
                seats.remove(&rows[*at].now);
            }
            for (at, seat) in moves {
                seats.insert(seat.clone(), at);
                rows[at].now = seat;
            }
        }
    }
    let home = strays
        .into_iter()
        .zip(row_of)
        .filter(|(_, at)| at.is_none_or(|at| rows[at].is_home()))
        .map(|(stray, _)| stray)
        .collect();
    let aside = rows
        .iter()
        .filter(|row| !row.is_home())
        .filter_map(|row| match (row.began, &row.now) {
            (Seat::Place { user, work, key }, Seat::Place { key: now, .. }) if key != now => {
                Some(Aside {
                    user: *user,
                    from: (*work, key.clone()),
                    onto: (*work, now.clone()),
                })
            }
            _ => None,
        })
        .collect();
    Plan { home, aside }
}

/// The seat that names the set `seat` is in: the end of the links of `joined` from it.
fn set_of<'s>(joined: &BTreeMap<&'s Seat, &'s Seat>, mut seat: &'s Seat) -> &'s Seat {
    while let Some(&next) = joined.get(seat) {
        seat = next;
    }
    seat
}

// Thread-local for the reason `derive::REL_PATHS_BY_SERIES_CALLS` gives.
#[cfg(test)]
thread_local! {
    /// How many rows [`one_round`] looked at on the calling thread, a row again
    /// for each look.
    static LOOKED_AT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// The rows of one set that change seats at once, each with the seat it takes:
/// of `bound`, the rows with somewhere to go, and those they push aside.
fn one_round(
    rows: &[Standing<'_>],
    seats: &BTreeMap<Seat, usize>,
    taken: &BTreeMap<Seat, String>,
    bound: &[usize],
) -> Vec<(usize, Seat)> {
    let mut waiting: Vec<(usize, &Seat)> = bound
        .iter()
        .filter(|&&at| !rows[at].is_home())
        .filter_map(|&at| Some((at, rows[at].bound.as_ref()?)))
        .collect();
    'choose: loop {
        #[cfg(test)]
        LOOKED_AT.with(|looked| looked.set(looked.get() + waiting.len()));
        // The newest row bound for each seat, and whether another is as new.
        let mut newest: BTreeMap<&Seat, (usize, bool)> = BTreeMap::new();
        for &(at, seat) in &waiting {
            newest
                .entry(seat)
                .and_modify(
                    |(held, tied)| match rows[at].updated.cmp(rows[*held].updated) {
                        Ordering::Greater => (*held, *tied) = (at, false),
                        Ordering::Equal => *tied = true,
                        Ordering::Less => {}
                    },
                )
                .or_insert((at, false));
        }
        let goers: BTreeMap<&Seat, usize> = newest
            .into_iter()
            .filter(|(_, (_, tied))| !tied)
            .map(|(seat, (at, _))| (seat, at))
            .collect();
        let leaving: BTreeSet<usize> = goers.values().copied().collect();
        // The row on `seat` that is not leaving it.
        let stays_on = |seat: &Seat| seats.get(seat).copied().filter(|at| !leaving.contains(at));

        let barred = waiting.iter().position(|&(at, seat)| match seat {
            // A note's stand-in would change its edition and not its key, so a
            // seat one leaves is no freer than one it stays on.
            Seat::Note { .. } => taken.contains_key(seat) || seats.contains_key(seat),
            Seat::Place { work, .. } => stays_on(seat).is_some_and(|stood| {
                rows[at].now.work() != *work || rows[at].updated <= rows[stood].updated
            }),
        });
        if let Some(barred) = barred {
            waiting.remove(barred);
            continue;
        }

        let mut moves = Vec::new();
        for (&seat, &goer) in &goers {
            moves.push((goer, seat.clone()));
            let Some(stood) = stays_on(seat) else {
                continue;
            };
            // The key the goer leaves can be one another lands on, so the row
            // pushed aside takes the first left with nobody landing on it.
            let mut left = &rows[goer].now;
            while let Some(&next) = goers.get(left) {
                if rows[next].now.work() != seat.work() {
                    waiting.retain(|(at, _)| *at != next);
                    continue 'choose;
                }
                left = &rows[next].now;
            }
            moves.push((stood, left.clone()));
        }
        return moves;
    }
}

#[cfg(test)]
mod tests;
