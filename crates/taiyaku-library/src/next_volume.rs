//! The item Continue offers once a series' furthest-read volume is finished
//! (O809): the next volume, or after the last one the chapter entry.
//!
//! A series' **furthest read** is its positioned work with the greatest last
//! volume (`volume_end`, else `volume`), a tie going to the later in series
//! order. Only when that work is finished does the series have a next: the
//! first work in series order whose `volume` is above that last volume. So a
//! skipped volume stays skipped, and a range counts as every volume it holds.
//! A next volume holds no position, since its volume is above every
//! positioned work's last.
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
//! A work with no volume dates its series without being eligible as its
//! furthest read or next.
//!
//! The two statements that list works return them in [`SERIES_ORDER`], so a
//! tie, "the first above" and the entry's place after every volume are read
//! off the order the series page lists, never off a second spelling of it.

// Imported rather than written inline, so that a `cargo-mutants` body
// replacement naming `BTreeMap::new()` compiles (see `browse`'s imports).
use std::collections::{BTreeMap, HashMap, HashSet};

use rusqlite::{Connection, ToSql};

use crate::account::Access;
use crate::browse::{MEMBER_SCAN, SERIES_ORDER, holes, member_under, prepare, root_clause};
use crate::finished::Newest;

/// A series' next volume or chapter entry, as Continue lists it.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Next {
    pub work_id: i64,
    /// The later of the next's arrival and the series' newest `read_at`: a
    /// series comes back when a volume or a chapter arrives, and otherwise
    /// sorts by when it was last read. A volume arrives at its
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

/// A series whose furthest read is finished: that work's last volume, the
/// series' newest read, and whether the reader holds a position on any of its
/// chapter entries.
struct Waiting {
    last: f64,
    read_at: String,
    in_an_entry: bool,
}

/// One series' positioned works, as [`waiting_series`] reads them in series
/// order.
#[derive(Default)]
struct SeriesRead {
    /// The series' newest read.
    read_at: String,
    /// The furthest read so far, as (work id, last volume).
    furthest: Option<(i64, f64)>,
    /// Whether one of the series' chapter entries is positioned.
    in_an_entry: bool,
}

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
        "SELECT w.id, w.series_id, w.volume, w.volume_end, w.chapter_entry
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
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, Option<f64>>(2)?,
                row.get::<_, Option<f64>>(3)?,
                row.get::<_, bool>(4)?,
            ))
        })
        .map_err(|e| format!("listing the positioned works: {e}"))?;

    let mut series: BTreeMap<i64, SeriesRead> = BTreeMap::new();
    for row in rows {
        let (work_id, series_id, volume, volume_end, chapter_entry) =
            row.map_err(|e| format!("reading the positioned works: {e}"))?;
        let SeriesRead {
            read_at,
            furthest,
            in_an_entry,
        } = series.entry(series_id).or_default();
        if let Some(at) = newest.get(&work_id)
            && at.read_at > *read_at
        {
            read_at.clone_from(&at.read_at);
        }
        if chapter_entry {
            *in_an_entry = true;
        }
        // A hand-numbered entry still contributes only its reading time.
        let Some(volume) = volume.filter(|_| !chapter_entry) else {
            continue;
        };
        let last = volume_end.unwrap_or(volume);
        // `>=` over rows in series order, so a tie goes to the later work.
        if furthest.is_none_or(|(_, best)| last >= best) {
            *furthest = Some((work_id, last));
        }
    }
    Ok(series
        .into_iter()
        .filter_map(|(series_id, read)| {
            let SeriesRead {
                read_at,
                furthest,
                in_an_entry,
            } = read;
            let (work_id, last) = furthest?;
            finished.contains(&work_id).then_some((
                series_id,
                Waiting {
                    last,
                    read_at,
                    in_an_entry,
                },
            ))
        })
        .collect())
}

/// Each waiting series' next, by series id: its first work in series order
/// whose volume is above its furthest read's last, else its first chapter
/// entry, where the reader holds a position on none of its entries.
///
/// The entry is read off the same order: [`SERIES_ORDER`] lists it after
/// every volume, so a series still waiting at its entry's row has no volume
/// above its last.
fn first_above(
    conn: &Connection,
    account: &Access,
    mut waiting: BTreeMap<i64, Waiting>,
) -> Result<Vec<Next>, String> {
    let series: Vec<i64> = waiting.keys().copied().collect();
    let sql = format!(
        "SELECT w.id, w.series_id, w.volume, w.chapter_entry, datetime(w.imported)
           FROM work w
          WHERE w.series_id IN ({})
            AND (w.chapter_entry = 1 OR w.volume IS NOT NULL) AND {}
          ORDER BY w.series_id, {SERIES_ORDER}",
        holes(series.len()),
        exists_for(account)
    );
    let mut params: Vec<&dyn ToSql> = series.iter().map(|s| s as &dyn ToSql).collect();
    params.extend(account.bound().iter().map(|r| r as &dyn ToSql));

    let mut stmt = prepare(conn, &sql).map_err(|e| format!("preparing the next volumes: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, Option<f64>>(2)?,
                row.get::<_, bool>(3)?,
                // NULL when `datetime` cannot read the time: the earliest.
                row.get::<_, Option<String>>(4)?.unwrap_or_default(),
            ))
        })
        .map_err(|e| format!("listing the next volumes: {e}"))?;

    let mut out = BTreeMap::new();
    // The series whose entry is next, with that entry and the series' newest
    // read, dated once all are known so one statement reads every arrival.
    let mut entries = Vec::new();
    for row in rows {
        let (work_id, series_id, volume, chapter_entry, imported) =
            row.map_err(|e| format!("reading the next volumes: {e}"))?;
        let Some(at) = waiting.get(&series_id) else {
            continue;
        };
        // An entry's hand number is no volume: it qualifies by its place.
        let qualifies = if chapter_entry {
            !at.in_an_entry
        } else {
            volume.is_some_and(|volume| volume > at.last)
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
