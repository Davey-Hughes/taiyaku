//! The item Continue offers once a series' furthest-read volume is finished
//! (O809): the next volume, or after the last one the chapter entry. For a comic
//! issue, the next issue (O961).
//!
//! A series' **furthest read** is its positioned work with the greatest
//! [`SERIES_ORDER`] position (a regular volume using `volume_end`, else
//! `volume`, at `side = 0`; a between-volume work using its `between_*`
//! columns), a tie going to the later in series order. Only when that work is
//! finished does the series have a next: the first work in series order whose
//! starting position is strictly above that furthest position. So a skipped
//! volume stays skipped, and a range counts as every volume it holds. A next
//! work holds no position, since its start is above every positioned work's
//! furthest.
//!
//! **A chapter entry is next where no volume lies above**, and only while
//! the reader holds no position on any of the series' entries: one they hold
//! is theirs to continue, not an item to offer, and another entry's chapters
//! are the same series' chapters. A series holds one entry per set of
//! libraries reaching its loose chapters (O837); with none of them read, the
//! first the account sees in series order is the one next. An entry lists
//! last in series order whatever its hand number, so the number places it
//! nowhere. It dates its series without ever being its furthest read, so a
//! reader who finished volume 1 and reads an entry is still offered volume 2.
//! It arrives with its newest file the account sees ([`arrived`]), since new
//! chapters join an entry that already stands.
//!
//! **Only works that exist for the account count**, as furthest, as next and
//! as a series' newest read: present, and holding an edition its grant shows.
//! The grant is the account's, never a listing's library: what the reader has
//! read is about the reader, and the page decides only whether the card shows.
//! Between-volume works participate in series order alongside numbered
//! volumes; a work with neither dates its series without being eligible as
//! its furthest read or next.
//!
//! **A series with comic issues goes on with what was read last,** volumes or
//! issues, and neither offers the other. Of issues its furthest read is of one
//! track (`work.issue_track`): the main one if the reader holds a position on it,
//! so an annual never moves them past the run, else the one they read last. The
//! next is the first later issue of that track, passing over another cover of the
//! one just read. After a track's last there is none. A book with neither a
//! volume nor a track is neither, and dates its series alone.
//!
//! The two statements that list works return them in [`SERIES_ORDER`], so a
//! tie, "the first above" and the entry's place after every volume are read
//! off the order the series page lists, never off a second spelling of it.

// Imported rather than written inline, so that a `cargo-mutants` body
// replacement naming `BTreeMap::new()` compiles (see `browse`'s imports).
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap, HashSet};

use rusqlite::{Connection, ToSql};

use crate::account::Access;
use crate::browse::{MEMBER_SCAN, SERIES_ORDER, holes, member_under, prepare, root_clause};
use crate::finished::Newest;

/// A series' next volume, chapter entry or issue, as Continue lists it.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Next {
    pub work_id: i64,
    /// The later of the next's arrival and the series' newest `read_at`: a
    /// series comes back when a volume or a chapter arrives, and otherwise
    /// sorts by when it was last read. A volume or an issue arrives at its
    /// `datetime(imported)`, the entry at its [`arrived`].
    pub since: String,
}

/// Per series: the next work after its furthest-read one, where that one is
/// in `finished` (the module's rule), one answer per series by series id.
///
/// `since` takes the series' newest read from every positioned work that
/// exists for the account, as the reader's last read in that series. At most
/// three statements, however many works or series it is given (O85).
///
/// # Errors
///
/// Returns an error if a query fails.
pub(crate) fn next_volumes(
    conn: &Connection,
    account: &Access,
    newest: &HashMap<i64, Newest>,
    finished: &HashSet<i64>,
) -> Result<Vec<Next>, String> {
    if newest.is_empty() {
        return Ok(Vec::new());
    }
    let waiting = waiting_series(conn, account, newest, finished)?;
    if waiting.is_empty() {
        return Ok(Vec::new());
    }
    first_above(conn, account, waiting)
}

/// A work's position in [`SERIES_ORDER`], without `volume_end` or `id`.
///
/// Regular volumes sit at `side = 0` with empty between-volume fields;
/// between-volume works sit at `side = -1` (before) or `+1` (after) their
/// anchor volume. `None < Some` matches SQLite's NULL-first ordering.
#[derive(Clone, Copy, Debug)]
struct SeriesPos {
    volume: f64,
    side: i8,
    order: Option<f64>,
    extra: bool,
    end: Option<f64>,
}

impl SeriesPos {
    fn volume(volume: f64) -> Self {
        Self {
            volume,
            side: 0,
            order: None,
            extra: false,
            end: None,
        }
    }
}

fn cmp_opt_f64(a: Option<f64>, b: Option<f64>) -> Ordering {
    match (a, b) {
        (None, None) => Ordering::Equal,
        (None, Some(_)) => Ordering::Less,
        (Some(_), None) => Ordering::Greater,
        (Some(x), Some(y)) => x.total_cmp(&y),
    }
}

impl PartialEq for SeriesPos {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for SeriesPos {}

impl PartialOrd for SeriesPos {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for SeriesPos {
    fn cmp(&self, other: &Self) -> Ordering {
        self.volume
            .total_cmp(&other.volume)
            .then_with(|| self.side.cmp(&other.side))
            .then_with(|| cmp_opt_f64(self.order, other.order))
            .then_with(|| self.extra.cmp(&other.extra))
            .then_with(|| cmp_opt_f64(self.end, other.end))
    }
}

/// Reads the five `between_*` columns starting at `start` into a [`SeriesPos`].
fn between_pos(row: &rusqlite::Row<'_>, start: usize) -> rusqlite::Result<Option<SeriesPos>> {
    let Some(volume) = row.get::<_, Option<f64>>(start)? else {
        return Ok(None);
    };
    Ok(Some(SeriesPos {
        volume,
        side: row.get::<_, Option<i8>>(start + 1)?.unwrap_or(0),
        order: row.get(start + 2)?,
        extra: row.get(start + 3)?,
        end: row.get(start + 4)?,
    }))
}

/// Where an issue comes among its series' issues, and which issue it is.
struct IssuePos {
    /// The issues it runs on with, `work.issue_track`.
    track: i64,
    order: i64,
    /// Without case, as titles that differ only in it are one.
    title: Option<String>,
    number: Option<String>,
}

impl IssuePos {
    /// Reads `issue_track`, `issue_order`, `issue_title` and `issue_label` from
    /// the column `start` on. `None` for a work in no track.
    fn read(row: &rusqlite::Row<'_>, start: usize) -> rusqlite::Result<Option<Self>> {
        let Some(track) = row.get(start)? else {
            return Ok(None);
        };
        let title: Option<String> = row.get(start + 2)?;
        Ok(Some(Self {
            track,
            order: row.get(start + 1)?,
            title: title.map(|title| title.to_lowercase()),
            number: row.get(start + 3)?,
        }))
    }

    /// Whether it is next once `read` is finished, if none before it is: later
    /// among the same issues, and no other cover of `read` itself.
    fn follows(&self, read: &Self) -> bool {
        let is_a_cover =
            self.number.is_some() && self.number == read.number && self.title == read.title;
        self.track == read.track && self.order > read.order && !is_a_cover
    }
}

/// The work a series goes on from.
enum Furthest {
    Volume(SeriesPos),
    Issue(IssuePos),
}

/// A series whose furthest read is finished: that work's furthest position,
/// the series' newest read, and whether the reader holds a position on any of
/// its chapter entries.
struct Waiting {
    furthest: Furthest,
    read_at: String,
    in_an_entry: bool,
}

/// One series' positioned works, as [`waiting_series`] reads them in series
/// order.
#[derive(Default)]
struct SeriesRead {
    /// The series' newest read.
    read_at: String,
    /// The furthest volume read so far, as (work id, position).
    furthest: Option<(i64, SeriesPos)>,
    /// Whether one of the series' chapter entries is positioned.
    in_an_entry: bool,
    /// The furthest issue read of each track, as (work id, position).
    issues: BTreeMap<i64, (i64, IssuePos)>,
    /// When a volume, an entry or an issue was last read, and the issue's track.
    newest: Option<(String, Option<i64>)>,
}

impl SeriesRead {
    /// The work the series goes on from: the furthest issue read where an issue
    /// was read last, of the main ones if any of those was read, else of those
    /// read last, and the furthest volume otherwise.
    fn goes_on_from(&mut self) -> Option<(i64, Furthest)> {
        let last_issue = self.newest.as_ref().and_then(|(_, track)| *track);
        if let Some(track) = last_issue {
            let (work, pos) =
                (self.issues.remove(&MAIN_TRACK)).or_else(|| self.issues.remove(&track))?;
            return Some((work, Furthest::Issue(pos)));
        }
        let (work, pos) = self.furthest.take()?;
        Some((work, Furthest::Volume(pos)))
    }
}

/// The issues a run is read by: the title with most of them, or a directory's
/// reading order ([`crate::derive::issues::settle`]).
const MAIN_TRACK: i64 = 0;

/// Whether work `w` exists for this rule: present, and holding an edition
/// `account` shows, as Continue's own listing joins it. Contributes one
/// [`Access::bound`] group.
fn exists_for(account: &Access) -> String {
    format!(
        "w.missing_since IS NULL
         AND EXISTS (SELECT 1 FROM edition e WHERE e.work_id = w.id{})",
        root_clause(account)
    )
}

/// The series of `newest`'s works whose furthest read is in `finished`, by
/// series id.
fn waiting_series(
    conn: &Connection,
    account: &Access,
    newest: &HashMap<i64, Newest>,
    finished: &HashSet<i64>,
) -> Result<BTreeMap<i64, Waiting>, String> {
    let works: Vec<i64> = newest.keys().copied().collect();
    let sql = format!(
        "SELECT w.id, w.series_id, w.volume, w.volume_end, w.chapter_entry,
                w.between_volume, w.between_side, w.between_order, w.between_extra, w.between_end,
                w.issue_track, w.issue_order, w.issue_title, w.issue_label
           FROM work w
          WHERE w.series_id IS NOT NULL AND w.id IN ({}) AND {}
          ORDER BY w.series_id, {SERIES_ORDER}",
        holes(works.len()),
        exists_for(account)
    );
    let mut params: Vec<&dyn ToSql> = works.iter().map(|w| w as &dyn ToSql).collect();
    params.extend(account.bound().iter().map(|r| r as &dyn ToSql));

    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the positioned works: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            let volume = row.get::<_, Option<f64>>(2)?;
            let volume_end = row.get::<_, Option<f64>>(3)?;
            let chapter_entry = row.get::<_, bool>(4)?;
            // A hand-numbered entry still contributes only its reading time.
            let pos = if chapter_entry {
                None
            } else if let Some(mut pos) = between_pos(row, 5)? {
                pos.volume = volume_end.or(volume).unwrap_or(pos.volume);
                Some(pos)
            } else {
                volume.map(|volume| SeriesPos::volume(volume_end.unwrap_or(volume)))
            };
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, i64>(1)?,
                chapter_entry,
                pos,
                IssuePos::read(row, 10)?,
            ))
        })
        .map_err(|e| format!("listing the positioned works: {e}"))?;

    let mut series: BTreeMap<i64, SeriesRead> = BTreeMap::new();
    for row in rows {
        let (work_id, series_id, chapter_entry, pos, issue) =
            row.map_err(|e| format!("reading the positioned works: {e}"))?;
        let SeriesRead {
            read_at,
            furthest,
            in_an_entry,
            issues,
            newest: newest_of_a_kind,
        } = series.entry(series_id).or_default();
        if let Some(at) = newest.get(&work_id) {
            if at.read_at > *read_at {
                read_at.clone_from(&at.read_at);
            }
            // A book with neither a volume nor a track is of neither kind.
            if (chapter_entry || pos.is_some() || issue.is_some())
                && (newest_of_a_kind.as_ref()).is_none_or(|(last, _)| at.read_at > *last)
            {
                let track = issue.as_ref().map(|issue| issue.track);
                *newest_of_a_kind = Some((at.read_at.clone(), track));
            }
        }
        if let Some(issue) = issue {
            // Rows are in series order, so the last of a track is its furthest.
            issues.insert(issue.track, (work_id, issue));
            continue;
        }
        if chapter_entry {
            *in_an_entry = true;
            continue;
        }
        let Some(pos) = pos else {
            continue;
        };
        // `>=` over rows in series order, so a tie goes to the later work.
        if furthest.is_none_or(|(_, best)| pos >= best) {
            *furthest = Some((work_id, pos));
        }
    }
    Ok(series
        .into_iter()
        .filter_map(|(series_id, mut read)| {
            let (work_id, furthest) = read.goes_on_from()?;
            finished.contains(&work_id).then_some((
                series_id,
                Waiting {
                    furthest,
                    read_at: read.read_at,
                    in_an_entry: read.in_an_entry,
                },
            ))
        })
        .collect())
}

/// Each waiting series' next, by series id: its first work in series order
/// whose starting position is above its furthest read, else its first chapter
/// entry, where the reader holds a position on none of its entries. After an
/// issue, the first issue that [follows](IssuePos::follows) it, and nothing else.
///
/// The entry is read off the same order: [`SERIES_ORDER`] lists it after
/// every volume and between-volume work, so a series still waiting at its
/// entry's row has none above its furthest read.
fn first_above(
    conn: &Connection,
    account: &Access,
    mut waiting: BTreeMap<i64, Waiting>,
) -> Result<Vec<Next>, String> {
    let series: Vec<i64> = waiting.keys().copied().collect();
    let sql = format!(
        "SELECT w.id, w.series_id, w.volume, w.chapter_entry, datetime(w.imported),
                w.between_volume, w.between_side, w.between_order, w.between_extra, w.between_end,
                w.issue_track, w.issue_order, w.issue_title, w.issue_label
           FROM work w
          WHERE w.series_id IN ({})
            AND (w.chapter_entry = 1 OR w.volume IS NOT NULL OR w.between_volume IS NOT NULL
                 OR w.issue_track IS NOT NULL)
            AND {}
          ORDER BY w.series_id, {SERIES_ORDER}",
        holes(series.len()),
        exists_for(account)
    );
    let mut params: Vec<&dyn ToSql> = series.iter().map(|s| s as &dyn ToSql).collect();
    params.extend(account.bound().iter().map(|r| r as &dyn ToSql));

    let mut stmt = prepare(conn, &sql).map_err(|e| format!("preparing the next volumes: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            let volume = row.get::<_, Option<f64>>(2)?;
            let chapter_entry = row.get::<_, bool>(3)?;
            let start = if chapter_entry {
                None
            } else if let Some(mut pos) = between_pos(row, 5)? {
                pos.volume = volume.unwrap_or(pos.volume);
                Some(pos)
            } else {
                volume.map(SeriesPos::volume)
            };
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, i64>(1)?,
                chapter_entry,
                // NULL when `datetime` cannot read the time: the earliest.
                row.get::<_, Option<String>>(4)?.unwrap_or_default(),
                start,
                IssuePos::read(row, 10)?,
            ))
        })
        .map_err(|e| format!("listing the next volumes: {e}"))?;

    let mut out = BTreeMap::new();
    // The series whose entry is next, with that entry and the series' newest
    // read, dated once all are known so one statement reads every arrival.
    let mut entries = Vec::new();
    for row in rows {
        let (work_id, series_id, chapter_entry, imported, start, issue) =
            row.map_err(|e| format!("reading the next volumes: {e}"))?;
        let Some(at) = waiting.get(&series_id) else {
            continue;
        };
        let qualifies = match &at.furthest {
            Furthest::Issue(read) => issue.is_some_and(|issue| issue.follows(read)),
            // An entry's hand number is no volume: it qualifies by its place.
            Furthest::Volume(_) if chapter_entry => !at.in_an_entry,
            Furthest::Volume(read) => start.is_some_and(|pos| pos > *read),
        };
        // A series leaves `waiting` once named, so only its first row that
        // qualifies is taken.
        if qualifies && let Some(at) = waiting.remove(&series_id) {
            if chapter_entry {
                entries.push((series_id, work_id, at.read_at));
            } else {
                out.insert(
                    series_id,
                    Next {
                        work_id,
                        since: imported.max(at.read_at),
                    },
                );
            }
        }
    }

    let asked: Vec<(i64, Option<String>)> = entries
        .iter()
        .map(|&(_, work_id, _)| (work_id, None))
        .collect();
    let mut arrivals = arrived(conn, account, &asked)?;
    for (series_id, work_id, read_at) in entries {
        let arrival = arrivals.remove(&work_id).unwrap_or_default();
        out.insert(
            series_id,
            Next {
                work_id,
                since: arrival.max(read_at),
            },
        );
    }
    Ok(out.into_values().collect())
}

/// Per asked work, when the newest of its files `account` sees arrived: the
/// greatest `datetime(first_seen)` over its seen members' scan rows, in the
/// named edition where one is named, else in any of its editions. A work with
/// no such time is left out. One statement however many works (O85).
///
/// A file's own arrival rather than its work's `imported`, since a chapter
/// or a revision lands on a work that already stands; and only a file the
/// grant shows, so a hidden file neither dates the work nor tells the reader
/// it exists.
///
/// # Errors
///
/// Returns an error if the query fails.
pub(crate) fn arrived(
    conn: &Connection,
    account: &Access,
    asked: &[(i64, Option<String>)],
) -> Result<HashMap<i64, String>, String> {
    if asked.is_empty() {
        return Ok(HashMap::new());
    }
    // The asked pairs come first in the text, so they are bound before the
    // grant's directories.
    let seen = account.grant_clause(|holes| member_under("m", holes));
    let sql = format!(
        "WITH asked(work_id, key) AS (VALUES {})
         SELECT e.work_id, MAX(datetime(se.first_seen))
           FROM asked a
           JOIN edition e ON e.work_id = a.work_id AND (a.key IS NULL OR e.key = a.key)
           JOIN member m ON m.edition_id = e.id{seen}
           {MEMBER_SCAN}
          GROUP BY e.work_id",
        std::iter::repeat_n("(?, ?)", asked.len())
            .collect::<Vec<_>>()
            .join(", ")
    );
    let mut params: Vec<&dyn ToSql> = asked
        .iter()
        .flat_map(|(work_id, key)| [work_id as &dyn ToSql, key as &dyn ToSql])
        .collect();
    params.extend(account.bound().iter().map(|r| r as &dyn ToSql));

    let mut stmt = prepare(conn, &sql).map_err(|e| format!("preparing the arrivals: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, Option<String>>(1)?))
        })
        .map_err(|e| format!("listing the arrivals: {e}"))?;
    let mut out = HashMap::new();
    for row in rows {
        let (work_id, at) = row.map_err(|e| format!("reading the arrivals: {e}"))?;
        if let Some(at) = at {
            out.insert(work_id, at);
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests;
