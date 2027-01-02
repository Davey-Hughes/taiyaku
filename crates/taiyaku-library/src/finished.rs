//! Where an edition ends for a reader, and which observations still prove it (O809).
//!
//! The end comes from `taiyaku_core`'s [`Edition::slots`] and [`Narrowed`],
//! built from the store's `member` and `page_flag` rows. No SQL counts
//! spreads into slots, so the reader's numbering and this end have one
//! derivation and cannot disagree.

// Imported rather than written inline, so that a `cargo-mutants` body
// replacement naming `HashMap::new()` compiles (see `browse`'s imports).
use std::collections::{HashMap, HashSet};

use rusqlite::{Connection, ToSql};
use taiyaku_core::{Direction, Edition, FromFull, Member, MemberPage, Narrowed, SlotOf};
use taiyaku_read::Format;

use crate::account::Access;
use crate::browse::{MEMBER_SCAN, Place, holes, member_under, prepare};
use crate::state::{AtColumns, NEWEST_FIRST, at_from_columns};
use crate::{EndObservation, Position};

/// An edition as `last_slots` is asked for it: (work id, edition key).
type Asked = (i64, String);

#[derive(Default)]
#[expect(
    clippy::struct_field_names,
    reason = "named for the Edition::members field it fills"
)]
struct Members {
    members: Vec<Member>,
    visible: Vec<bool>,
    formats: Vec<Option<Format>>,
    block_starts: Vec<Option<Vec<u8>>>,
}

struct Layout {
    edition: Edition,
    visible: Vec<bool>,
    formats: Vec<Option<Format>>,
    /// Each member's stored block offsets, as a scan encodes them; all `None`
    /// unless [`layouts_of`] was asked for them.
    block_starts: Vec<Option<Vec<u8>>>,
    reading: Direction,
}

/// The last slot `account` can see in each (work id, edition key), in the whole
/// edition's numbering; absent where it sees no member with a page, or the
/// edition is gone. The slot locates the end; finishing also requires a
/// current observation of it.
///
/// **The account's grant, never a listing's `library`:** the reader is sent
/// the edition as the account sees it, so that is where its last page is.
/// At most three statements, however many editions it is asked for (O85).
///
/// # Errors
///
/// Returns an error if a stored reading direction is not one this crate
/// writes, or if a query fails.
pub fn last_slots(
    conn: &Connection,
    account: &Access,
    editions: &[Asked],
) -> Result<HashMap<Asked, u32>, String> {
    Ok(layouts_of(conn, account, editions, false)?
        .into_iter()
        .filter_map(|(asked, layout)| {
            end_of(&layout.edition, &layout.visible, layout.reading).map(|end| (asked, end))
        })
        .collect())
}

/// Each asked edition's layout as `account` sees it; its members' block
/// offsets are read only `with_offsets`, since only a place needs them and
/// a book's run to four bytes a block.
fn layouts_of(
    conn: &Connection,
    account: &Access,
    editions: &[Asked],
    with_offsets: bool,
) -> Result<HashMap<Asked, Layout>, String> {
    if editions.is_empty() {
        return Ok(HashMap::new());
    }
    let members = members_of(conn, account, editions, with_offsets)?;
    let mut spreads = spreads_of(conn, editions)?;
    let readings = readings_of(conn, editions)?;

    let mut out = HashMap::new();
    for (asked, members) in members {
        let Some(&reading) = readings.get(&asked.0) else {
            continue;
        };
        // A label or a credit flag moves no slot, so neither is read.
        let edition = Edition {
            label: String::new(),
            members: members.members,
            spreads: spreads.remove(&asked).unwrap_or_default(),
            credits: Vec::new(),
        };
        out.insert(
            asked,
            Layout {
                edition,
                visible: members.visible,
                formats: members.formats,
                block_starts: members.block_starts,
                reading,
            },
        );
    }
    Ok(out)
}

/// The last slot of `edition` a reader who sees `visible` of its members can
/// stand on, in the whole edition's numbering; `None` where they see no page.
fn end_of(edition: &Edition, visible: &[bool], reading: Direction) -> Option<u32> {
    if visible.iter().all(|&seen| seen) {
        let last = edition.slots(reading).len().checked_sub(1)?;
        return u32::try_from(last).ok();
    }
    let narrowed = Narrowed::new(edition, visible)?;
    let last = narrowed.edition().slots(reading).len().checked_sub(1)?;
    narrowed.slot_to_full(u32::try_from(last).ok()?, reading)
}

/// `(?, ?)` once per asked edition, for `(e.work_id, e.key) IN (VALUES …)`.
fn pair_holes(n: usize) -> String {
    std::iter::repeat_n("(?, ?)", n)
        .collect::<Vec<_>>()
        .join(", ")
}

/// The values [`pair_holes`] binds, in hole order.
fn pair_values(editions: &[Asked]) -> impl Iterator<Item = &dyn ToSql> {
    editions
        .iter()
        .flat_map(|(work_id, key)| [work_id as &dyn ToSql, key as &dyn ToSql])
}

/// Each asked edition's members in ordinal order, each with whether `account`
/// sees it, flagged by the clause `browse::visible_members` reads, so a member
/// counts here exactly when the reader is sent it.
fn members_of(
    conn: &Connection,
    account: &Access,
    editions: &[Asked],
    with_offsets: bool,
) -> Result<HashMap<Asked, Members>, String> {
    // `1` and the clause's leading ` AND …` make the flag; the clause's holes
    // come first in the text, so the grant's directories are bound first.
    let seen = account.grant_clause(|holes| member_under("m", holes));
    let offsets = if with_offsets {
        "m.block_starts"
    } else {
        "NULL"
    };
    let sql = format!(
        "SELECT e.work_id, e.key, m.path, m.sha256, m.pages, 1{seen},
                se.format, se.pages, se.sha256, se.held_sha256, {offsets}
           FROM edition e
           JOIN member m ON m.edition_id = e.id
           {MEMBER_SCAN}
          WHERE (e.work_id, e.key) IN (VALUES {})
          ORDER BY e.work_id, e.key, m.ordinal",
        pair_holes(editions.len())
    );
    let mut params: Vec<&dyn ToSql> = account.bound().iter().map(|r| r as &dyn ToSql).collect();
    params.extend(pair_values(editions));

    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the edition ends' members: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            let member = Member {
                path: row.get(2)?,
                sha256: row.get(3)?,
                pages: row.get(4)?,
            };
            let format = row
                .get::<_, Option<String>>(6)?
                .as_deref()
                .and_then(Format::from_token);
            let measured = row.get::<_, Option<u32>>(7)?;
            let digest = row.get::<_, Option<String>>(8)?;
            let held = row.get::<_, Option<String>>(9)?;
            let format = format.filter(|format| match format {
                // A scan counts the replacement before derive confirms its
                // digest. The count alone cannot distinguish the revisions.
                Format::EpubReflow => {
                    digest.as_ref() == Some(&member.sha256) && measured == Some(member.pages)
                }
                _ => digest
                    .as_ref()
                    .map_or(held.is_none(), |sha| sha == &member.sha256),
            });
            Ok((
                (row.get::<_, i64>(0)?, row.get::<_, String>(1)?),
                member,
                row.get::<_, bool>(5)?,
                format,
                row.get::<_, Option<Vec<u8>>>(10)?,
            ))
        })
        .map_err(|e| format!("listing the edition ends' members: {e}"))?;
    let mut out: HashMap<Asked, Members> = HashMap::new();
    for row in rows {
        let (asked, member, seen, format, block_starts) =
            row.map_err(|e| format!("reading the edition ends' members: {e}"))?;
        let members = out.entry(asked).or_default();
        members.members.push(member);
        members.visible.push(seen);
        members.formats.push(format);
        members.block_starts.push(block_starts);
    }
    Ok(out)
}

/// Each asked edition's spread pages, ascending, in the whole edition's
/// numbering; an edition with none has no entry.
fn spreads_of(conn: &Connection, editions: &[Asked]) -> Result<HashMap<Asked, Vec<u32>>, String> {
    let sql = format!(
        "SELECT e.work_id, e.key, f.page
           FROM edition e
           JOIN page_flag f ON f.edition_id = e.id
          WHERE f.kind = 'spread' AND (e.work_id, e.key) IN (VALUES {})
          ORDER BY e.work_id, e.key, f.page",
        pair_holes(editions.len())
    );
    let params: Vec<&dyn ToSql> = pair_values(editions).collect();
    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the edition ends' spreads: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((
                (row.get::<_, i64>(0)?, row.get::<_, String>(1)?),
                row.get::<_, u32>(2)?,
            ))
        })
        .map_err(|e| format!("listing the edition ends' spreads: {e}"))?;
    let mut out: HashMap<Asked, Vec<u32>> = HashMap::new();
    for row in rows {
        let (asked, page) = row.map_err(|e| format!("reading the edition ends' spreads: {e}"))?;
        out.entry(asked).or_default().push(page);
    }
    Ok(out)
}

/// The reading direction of each asked edition's work, which orders a spread's
/// halves.
fn readings_of(conn: &Connection, editions: &[Asked]) -> Result<HashMap<i64, Direction>, String> {
    let works: Vec<i64> = editions
        .iter()
        .map(|(work_id, _)| *work_id)
        .collect::<HashSet<_>>()
        .into_iter()
        .collect();
    let sql = format!(
        "SELECT id, reading FROM work WHERE id IN ({})",
        holes(works.len())
    );
    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the edition ends' readings: {e}"))?;
    let rows = stmt
        .query_map(rusqlite::params_from_iter(&works), |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(|e| format!("listing the edition ends' readings: {e}"))?;
    let mut out = HashMap::new();
    for row in rows {
        let (work_id, reading) =
            row.map_err(|e| format!("reading the edition ends' readings: {e}"))?;
        out.insert(work_id, crate::project::parse_direction(&reading)?);
    }
    Ok(out)
}

/// One reader's newest position on a work: the row `browse::opens_by_work`
/// names, so the edition a card opens and whether its work is finished are
/// read off one position.
pub(crate) struct Newest {
    pub edition: String,
    at: Option<MemberPage>,
    end: Option<EndObservation>,
    /// The slot the position was saved on, in the whole edition's numbering:
    /// where it stands when its anchor finds no page (`state::resolve_position`).
    slot: i64,
    /// Time for shelf order: the greatest `datetime(updated)` over the
    /// reader's positions in any edition.
    pub read_at: String,
    /// Latest saved date and time across the reader's editions, as UTC seconds
    /// in SQLite format. Used for display rather than shelf order.
    pub saved_at: Option<String>,
}

impl Newest {
    /// The end the newest position was saved with, whether or not it still
    /// proves one: [`finished`] reads that against the edition as it is now.
    pub(crate) fn end(&self) -> Option<&EndObservation> {
        self.end.as_ref()
    }
}

fn newest_from_row(
    row: &rusqlite::Row<'_>,
    read_at: String,
    saved_at: Option<String>,
    at_start: usize,
) -> rusqlite::Result<Newest> {
    Ok(Newest {
        edition: row.get(1)?,
        read_at,
        saved_at,
        // An incomplete legacy anchor cannot prove an end.
        at: at_from_columns(AtColumns {
            sha256: row.get(at_start)?,
            nth: row.get(at_start + 1)?,
            page: row.get(at_start + 2)?,
            half: row.get(at_start + 3)?,
        })
        .ok()
        .flatten(),
        end: EndObservation::from_column(row, at_start + 4)?,
        slot: row.get(at_start + 5)?,
    })
}

/// Each work `user_id` holds a position on, with its newest position.
///
/// **`opens_by_work`'s `ORDER BY`** ([`NEWEST_FIRST`]): the card's edition
/// and its finished state must name one row, in a tie and across mixed time
/// formats alike. One statement, however many positions the reader holds (O85).
///
/// # Errors
///
/// Returns an error if the query fails.
pub(crate) fn newest_positions(
    conn: &Connection,
    user_id: i64,
) -> Result<HashMap<i64, Newest>, String> {
    query_newest_positions(conn, user_id, "NULL")
}

/// The same positions and ranking, also reading valid saved times for Home.
///
/// # Errors
///
/// Returns an error if the query fails.
pub(crate) fn newest_positions_for_home(
    conn: &Connection,
    user_id: i64,
) -> Result<HashMap<i64, Newest>, String> {
    // A saved time needs both a date and a clock time. SQLite also accepts
    // relative values, rolls invalid dates forward and ignores bytes after NUL.
    let clock = "CASE WHEN substr(p.updated, 11, 1) IN ('T', 't')
                      THEN substr(p.updated, 12)
                      ELSE ltrim(substr(p.updated, 11), ' ' || char(9, 10, 11, 12, 13))
                 END";
    let saved_at = format!(
        "MAX(CASE
            WHEN instr(p.updated, char(0)) = 0
             AND p.updated GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*'
             AND substr(p.updated, 11) <> {clock}
             AND {clock} GLOB '[0-2][0-9]:[0-5][0-9]*'
             AND substr({clock}, 1, 2) < '24'
             AND date(substr(p.updated, 1, 10), '+0 days') = substr(p.updated, 1, 10)
            THEN datetime(substr(p.updated, 1, 10) || ' ' || {clock})
        END) OVER (PARTITION BY p.work_id)"
    );
    query_newest_positions(conn, user_id, &saved_at)
}

fn query_newest_positions(
    conn: &Connection,
    user_id: i64,
    saved_at: &str,
) -> Result<HashMap<i64, Newest>, String> {
    let mut stmt = prepare(
        conn,
        &format!(
            "SELECT p.work_id, p.edition,
                MAX(datetime(p.updated)) OVER (PARTITION BY p.work_id),
                {saved_at},
                p.at_sha256, p.at_nth, p.at_page, p.at_half, p.end_observation, p.slot
           FROM progress p
          WHERE p.user_id = ?
          ORDER BY {NEWEST_FIRST}"
        ),
    )
    .map_err(|e| format!("preparing the newest positions: {e}"))?;
    let mut read = || -> rusqlite::Result<_> {
        let mut rows = stmt.query([user_id])?;
        let mut out = HashMap::new();
        while let Some(row) = rows.next()? {
            // The first row per work is its newest, as ordered above.
            let std::collections::hash_map::Entry::Vacant(entry) = out.entry(row.get(0)?) else {
                continue;
            };
            // If datetime cannot read any time, use the earliest of times.
            let read_at = row.get::<_, Option<String>>(2)?.unwrap_or_default();
            entry.insert(newest_from_row(row, read_at, row.get(3)?, 4)?);
        }
        Ok(out)
    };
    read().map_err(|e| format!("reading the newest positions: {e}"))
}

/// Each work in `work_ids` that `user_id` holds a position on, with its newest
/// position ([`NEWEST_FIRST`], matching [`newest_positions`]).
///
/// Never filters `end_observation IS NOT NULL` in SQL: an older finished
/// edition superseded by a newer mid-read edition must resolve to the newer
/// row so [`finished`] reports it unfinished. One statement for any number of
/// works (O85).
///
/// # Errors
///
/// Returns an error if the query fails.
pub(crate) fn newest_positions_for(
    conn: &Connection,
    user_id: i64,
    work_ids: &[i64],
) -> Result<HashMap<i64, Newest>, String> {
    if work_ids.is_empty() {
        return Ok(HashMap::new());
    }
    let wanted = serde_json::to_string(work_ids).map_err(|e| format!("encoding work ids: {e}"))?;
    let mut stmt = prepare(
        conn,
        &format!(
            "SELECT p.work_id, p.edition,
                p.at_sha256, p.at_nth, p.at_page, p.at_half, p.end_observation, p.slot
           FROM progress p
          WHERE p.user_id = ? AND p.work_id IN (SELECT value FROM json_each(?))
          ORDER BY {NEWEST_FIRST}"
        ),
    )
    .map_err(|e| format!("preparing the position listing: {e}"))?;
    let mut read = || -> rusqlite::Result<_> {
        let mut rows = stmt.query(rusqlite::params![user_id, wanted])?;
        let mut out = HashMap::new();
        while let Some(row) = rows.next()? {
            // The first row per work is its newest, as ordered above.
            let std::collections::hash_map::Entry::Vacant(entry) = out.entry(row.get(0)?) else {
                continue;
            };
            entry.insert(newest_from_row(row, String::new(), None, 2)?);
        }
        Ok(out)
    };
    read().map_err(|e| format!("reading positions: {e}"))
}

/// The works whose newest position proves an end under the current grant.
///
/// Batches `layouts_of` by [`crate::browse::MARK_BATCH`] so large libraries
/// stay under SQLite's parameter ceiling (two parameters per edition plus
/// grant roots).
///
/// # Errors
///
/// Returns an error if [`last_slots`] does.
pub(crate) fn finished(
    conn: &Connection,
    account: &Access,
    newest: &HashMap<i64, Newest>,
) -> Result<HashSet<i64>, String> {
    let asked: Vec<Asked> = newest
        .iter()
        .filter(|(_, at)| at.end.is_some())
        .map(|(work_id, at)| (*work_id, at.edition.clone()))
        .collect();
    let mut done = HashSet::new();
    for batch in asked.chunks(crate::browse::MARK_BATCH) {
        for ((work, _), layout) in layouts_of(conn, account, batch, false)? {
            let position = &newest[&work];
            if position
                .end
                .as_ref()
                .is_some_and(|end| approves(&layout, position.at.as_ref(), end))
            {
                done.insert(work);
            }
        }
    }
    Ok(done)
}

/// Where the reader's newest position on each of `works` stands, as the
/// reader shows it in that position's edition (O132); a work with no position,
/// or whose place [`place_in`] cannot give, has no entry. The caller passes
/// only works it has not found finished, as [`part_read`] picks them.
///
/// **The account's grant, never a listing's `library`,** as [`last_slots`]:
/// the reader counts its pages in the edition as the account sees it. Batched
/// by [`crate::browse::MARK_BATCH`] as [`finished`] is, so a listing's cost
/// does not grow with its works (O85).
///
/// # Errors
///
/// Returns an error if a layout cannot be read.
pub(crate) fn places(
    conn: &Connection,
    account: &Access,
    newest: &HashMap<i64, Newest>,
    works: &[i64],
) -> Result<HashMap<i64, Place>, String> {
    let asked: Vec<Asked> = works
        .iter()
        .filter_map(|work| Some((*work, newest.get(work)?.edition.clone())))
        .collect();
    let mut out = HashMap::new();
    for batch in asked.chunks(crate::browse::MARK_BATCH) {
        for ((work, _), layout) in layouts_of(conn, account, batch, true)? {
            if let Some(place) = place_in(&layout, &newest[&work]) {
                out.insert(work, place);
            }
        }
    }
    Ok(out)
}

/// The works among `works` not in `done`: those [`places`] is asked about.
pub(crate) fn part_read<'a>(
    works: impl IntoIterator<Item = &'a i64>,
    done: &HashSet<i64>,
) -> Vec<i64> {
    works
        .into_iter()
        .copied()
        .filter(|work| !done.contains(work))
        .collect()
}

/// `position`'s place in `layout` as the account sees it: `None` where its
/// slot is in a member the account does not see or past the edition, and
/// where the account's edition is neither all paged members nor the one book
/// the reader opens as text, so a book is never measured as pages.
fn place_in(layout: &Layout, position: &Newest) -> Option<Place> {
    let reading = layout.reading;
    let full = crate::state::resolve_position(
        Some((&layout.edition, reading)),
        u32::try_from(position.slot).ok()?,
        position.at.as_ref(),
    );
    let narrowed;
    let (edition, slot) = if layout.visible.iter().all(|&seen| seen) {
        (&layout.edition, full)
    } else {
        narrowed = Narrowed::new(&layout.edition, &layout.visible)?;
        let FromFull::Visible(slot) = narrowed.slot_from_full(full, reading) else {
            return None;
        };
        (narrowed.edition(), slot)
    };
    if visible_formats(layout)
        .all(|format| format.is_some_and(|format| Format::PAGED.contains(&format)))
    {
        comic_place(edition, slot, reading)
    } else if visible_formats(layout).eq([Some(Format::EpubReflow)]) && edition.spreads.is_empty() {
        // The reader opens an edition as a book only when it is one member,
        // as `epub_revision` asks of a book's end.
        book_place(layout, slot)
    } else {
        None
    }
}

/// The page `slot` shows and how far through it is, as `readouts.ts` reads
/// them: `slotAt(slot).page + 1`, and `slot + 1` over the slot count, so a
/// spread's halves show one page and count as two slots.
fn comic_place(edition: &Edition, slot: u32, reading: Direction) -> Option<Place> {
    let slots = edition.slots(reading);
    let page = slots.get(slot as usize)?.page;
    let total = u32::try_from(slots.len()).ok()?;
    Some(Place {
        page: page + 1,
        percent: whole_percent(f64::from(slot + 1), f64::from(total)),
    })
}

/// Block `block`'s place in the one visible member's book, as `book.ts`'s
/// `through` measures it: the text before the block over the whole text, in
/// UTF-16 units. A member with no stored offsets, or offsets that do not run
/// up from 0, gives no place, so the share is never past 100 %. The block
/// count is the offsets' own, never the member's: the two disagree while a
/// directory waits for its recount, and a block at or past the offsets' end
/// has no place rather than one clamped to the end.
fn book_place(layout: &Layout, block: u32) -> Option<Place> {
    let stored = layout
        .block_starts
        .iter()
        .zip(&layout.visible)
        .find_map(|(stored, &seen)| seen.then_some(stored))?;
    let starts = crate::scan::decode_block_starts(stored.as_deref()?)?;
    if starts[0] != 0 || !starts.windows(2).all(|pair| pair[0] <= pair[1]) {
        return None;
    }
    let blocks = starts.len() - 1;
    let index = block as usize;
    if index >= blocks {
        return None;
    }
    let length = starts[blocks];
    Some(Place {
        page: block + 1,
        // `through` answers 0 for a book with no text.
        percent: if length == 0 {
            0
        } else {
            whole_percent(f64::from(starts[index]), f64::from(length))
        },
    })
}

/// `part` over `whole` as a whole percent, in the order and with the
/// rounding the web's `Math.round((part / whole) * 100)` uses, which agree
/// with Rust's for a share that is never negative.
#[expect(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "part is at most whole, so the figure is 0 to 100"
)]
fn whole_percent(part: f64, whole: f64) -> u8 {
    ((part / whole) * 100.0).round() as u8
}

/// Whether a live observation matches the current end and the anchor this
/// write will store. Called inside the progress write transaction.
///
/// # Errors
///
/// Returns an error if the current layout cannot be queried.
pub fn accepts_observation(
    conn: &Connection,
    account: &Access,
    work: i64,
    key: &str,
    saved: Option<&MemberPage>,
    end: &EndObservation,
) -> Result<bool, String> {
    let asked = (work, key.to_owned());
    let layouts = layouts_of(conn, account, std::slice::from_ref(&asked), false)?;
    Ok(layouts.get(&asked).is_some_and(|layout| {
        approves(layout, saved, end)
            && match end {
                EndObservation::Comic { .. } => true,
                // A settled EPUB view may resume in an earlier block. Its
                // anchor must still belong to the visible, revision-bound member.
                EndObservation::Epub { .. } => {
                    let slot = match saved.and_then(|at| layout.edition.slot_of(at, layout.reading))
                    {
                        Some(SlotOf::Exact(slot) | SlotOf::Widened(slot)) => slot,
                        Some(SlotOf::PageOnly(_)) | None => return false,
                    };
                    Narrowed::new(&layout.edition, &layout.visible).is_some_and(|narrowed| {
                        matches!(
                            narrowed.slot_from_full(slot, layout.reading),
                            taiyaku_core::FromFull::Visible(_)
                        )
                    })
                }
            }
    }))
}

/// Current EPUB revisions under the reader's grant, for the requested edition
/// keys. The caller must still verify the bytes and numbering it serves.
///
/// # Errors
///
/// Returns an error if the current layouts cannot be queried.
pub fn epub_revisions<S: std::hash::BuildHasher>(
    conn: &Connection,
    account: &Access,
    work: i64,
    keys: &HashSet<String, S>,
) -> Result<HashMap<String, String>, String> {
    let asked: Vec<_> = keys.iter().map(|key| (work, key.clone())).collect();
    Ok(layouts_of(conn, account, &asked, false)?
        .into_iter()
        .filter_map(|((_, key), layout)| Some((key, epub_revision(&layout)?)))
        .collect())
}

/// Strip stored evidence before any anchor normalization or restore fallback.
pub(crate) fn retain_current_observations(
    conn: &Connection,
    account: &Access,
    work: i64,
    positions: &mut [Position],
) -> Result<(), String> {
    let asked = positions
        .iter()
        .filter(|position| position.end.is_some())
        .map(|position| (work, position.edition.clone()))
        .collect::<Vec<_>>();
    let layouts = layouts_of(conn, account, &asked, false)?;
    for position in positions {
        if position.end.as_ref().is_some_and(|end| {
            !layouts
                .get(&(work, position.edition.clone()))
                .is_some_and(|layout| approves(layout, position.at.as_ref(), end))
        }) {
            position.end = None;
        }
    }
    Ok(())
}

fn approves(layout: &Layout, saved: Option<&MemberPage>, end: &EndObservation) -> bool {
    match end {
        EndObservation::Comic { at } => {
            saved == Some(at)
                && visible_formats(layout)
                    .all(|format| format.is_some_and(|format| Format::PAGED.contains(&format)))
                && layout
                    .edition
                    .slot_of(at, layout.reading)
                    .zip(end_of(&layout.edition, &layout.visible, layout.reading))
                    .is_some_and(|(found, end)| found.reaches(end))
        }
        EndObservation::Epub { revision } => epub_revision(layout).as_ref() == Some(revision),
    }
}

fn visible_formats(layout: &Layout) -> impl Iterator<Item = Option<Format>> {
    layout
        .formats
        .iter()
        .copied()
        .zip(&layout.visible)
        .filter_map(|(format, seen)| seen.then_some(format))
}

fn epub_revision(layout: &Layout) -> Option<String> {
    if !visible_formats(layout).eq([Some(Format::EpubReflow)]) {
        return None;
    }
    let narrowed = Narrowed::new(&layout.edition, &layout.visible)?;
    let visible = narrowed.edition();
    let [member] = visible.members.as_slice() else {
        return None;
    };
    (member.pages > 0 && visible.spreads.is_empty())
        .then(|| EndObservation::epub_revision(&member.sha256, member.pages))
}

pub(crate) struct MarkResumes {
    pub(crate) editions: HashSet<Asked>,
    pub(crate) positions: HashMap<i64, String>,
}

/// The editions a restricted reader is sent, and each work's first position
/// that would survive progress reads under the same grant.
pub(crate) fn mark_resumes(
    conn: &Connection,
    account: &Access,
    user: i64,
    works: &[i64],
    editions: &[Asked],
) -> Result<MarkResumes, String> {
    let mut layouts = HashMap::new();
    // The work batch can hold more than one edition per work.
    for batch in editions.chunks(crate::browse::MARK_BATCH) {
        layouts.extend(layouts_of(conn, account, batch, false)?.into_iter().filter(
            |(_, layout)| {
                layout.visible.iter().all(|&seen| seen)
                    || layout
                        .edition
                        .members
                        .iter()
                        .zip(&layout.visible)
                        .any(|(member, &seen)| seen && member.pages > 0)
            },
        ));
    }
    let wanted = holes(works.len());
    let sql = format!(
        "SELECT p.work_id, p.edition, p.slot, p.at_sha256, p.at_nth, p.at_page, p.at_half
           FROM progress p
          WHERE p.user_id = ? AND p.work_id IN ({wanted})
          ORDER BY p.work_id, p.updated DESC, p.edition"
    );
    let mut stmt = prepare(conn, &sql).map_err(|e| format!("preparing mark positions: {e}"))?;
    let failed = |e| format!("reading mark positions: {e}");
    let params = std::iter::once(&user).chain(works);
    let mut rows = stmt
        .query(rusqlite::params_from_iter(params))
        .map_err(failed)?;
    let mut positions = HashMap::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let asked: Asked = (row.get(0).map_err(failed)?, row.get(1).map_err(failed)?);
        let std::collections::hash_map::Entry::Vacant(entry) = positions.entry(asked.0) else {
            continue;
        };
        let Some(layout) = layouts.get(&asked) else {
            continue;
        };
        let (work, edition) = asked;
        let at = at_from_columns(AtColumns {
            sha256: row.get(3).map_err(failed)?,
            nth: row.get(4).map_err(failed)?,
            page: row.get(5).map_err(failed)?,
            half: row.get(6).map_err(failed)?,
        })
        .map_err(|e| {
            format!("the mark position of user {user} on work {work}, edition `{edition}` has {e}")
        })?;
        if keeps_mark_position(layout, row.get(2).map_err(failed)?, at.as_ref()) {
            entry.insert(edition);
        }
    }
    Ok(MarkResumes {
        editions: layouts.into_keys().collect(),
        positions,
    })
}

fn keeps_mark_position(layout: &Layout, stored: u32, at: Option<&MemberPage>) -> bool {
    if layout.visible.iter().all(|&seen| seen) {
        return true;
    }
    let edition = &layout.edition;
    let reading = layout.reading;
    let slot = crate::state::resolve_position(Some((edition, reading)), stored, at);
    // Both Visible and Hidden survive narrowing. A moved copy anchor and the
    // stale-anchor clamp both land in the full edition, so looking up spares
    // could change the surviving slot but not whether it survives.
    (slot as usize) < edition.slots(reading).len()
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ManualEnd {
    pub(crate) slot: u32,
    pub(crate) at: MemberPage,
    pub(crate) proof: ManualProof,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum ManualProof {
    Paged(EndObservation),
    Book {
        path: String,
        block_count: u32,
        revision: String,
    },
}

/// Derive deliberate end candidates in the full edition's numbering. A book
/// candidate names the scan revision; it does not establish file proof.
pub(crate) fn manual_ends(
    conn: &Connection,
    account: &Access,
    editions: &[Asked],
) -> Result<HashMap<Asked, ManualEnd>, String> {
    Ok(layouts_of(conn, account, editions, false)?
        .into_iter()
        .filter_map(|(asked, layout)| {
            let slot = end_of(&layout.edition, &layout.visible, layout.reading)?;
            let at = layout.edition.member_page(slot, layout.reading)?;
            let proof = if let Some(revision) = epub_revision(&layout) {
                let member = layout
                    .edition
                    .members
                    .iter()
                    .zip(&layout.visible)
                    .find_map(|(member, visible)| visible.then_some(member))?;
                ManualProof::Book {
                    path: member.path.clone(),
                    block_count: member.pages,
                    revision,
                }
            } else {
                let end = EndObservation::Comic { at: at.clone() };
                if !approves(&layout, Some(&at), &end) {
                    return None;
                }
                ManualProof::Paged(end)
            };
            Some((asked, ManualEnd { slot, at, proof }))
        })
        .collect())
}

#[cfg(test)]
pub(crate) mod tests;
