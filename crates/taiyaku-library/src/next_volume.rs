//! The volume Continue offers once a series' furthest-read volume is finished
//! (O809).
//!
//! A series' **furthest read** is its positioned work with the greatest last
//! volume (`volume_end`, else `volume`), a tie going to the later in series
//! order. Only when that work is finished does the series have a next: the
//! first work in series order whose `volume` is above that last volume. So a
//! skipped volume stays skipped, and a range counts as every volume it holds.
//! The next holds no position, since its volume is above every positioned
//! work's last.
//!
//! **Only works that exist for the account count**, as furthest, as next and
//! as a series' newest read: present, and holding an edition its grant shows.
//! The grant is the account's, never a listing's library: what the reader has
//! read is about the reader, and the page decides only whether the card shows.
//! A chapter entry or a work with no volume dates its series without being
//! eligible as its furthest read or next volume.
//!
//! Both statements return works in [`SERIES_ORDER`], so a tie and "the first
//! above" are read off the order the series page lists, never off a second
//! spelling of it.

// Imported rather than written inline, so that a `cargo-mutants` body
// replacement naming `BTreeMap::new()` compiles (see `browse`'s imports).
use std::collections::{BTreeMap, HashMap, HashSet};

use rusqlite::{Connection, ToSql};

use crate::account::Access;
use crate::browse::{SERIES_ORDER, holes, prepare, root_clause};
use crate::finished::Newest;

/// A series' next volume, as Continue lists it.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Next {
    pub work_id: i64,
    /// The later of the next's `datetime(imported)` and the series' newest
    /// `read_at`: a series comes back when a volume arrives, and otherwise
    /// sorts by when it was last read.
    pub since: String,
}

/// Per series: the next work after its furthest-read one, where that one is
/// in `finished` (the module's rule), one answer per series by series id.
///
/// `since` takes the series' newest read from every positioned work that
/// exists for the account, as the reader's last read in that series. At most
/// two statements, however many works or series it is given (O85).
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

/// A series whose furthest read is finished: that work's last volume, and the
/// series' newest read.
struct Waiting {
    last: f64,
    read_at: String,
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

    // Per series: its newest read, and the furthest read so far as (work id,
    // last volume).
    let mut series: BTreeMap<i64, (String, Option<(i64, f64)>)> = BTreeMap::new();
    for row in rows {
        let (work_id, series_id, volume, volume_end, chapter_entry) =
            row.map_err(|e| format!("reading the positioned works: {e}"))?;
        let (read_at, furthest) = series.entry(series_id).or_default();
        if let Some(at) = newest.get(&work_id)
            && at.read_at > *read_at
        {
            read_at.clone_from(&at.read_at);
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
        .filter_map(|(series_id, (read_at, furthest))| {
            let (work_id, last) = furthest?;
            finished
                .contains(&work_id)
                .then_some((series_id, Waiting { last, read_at }))
        })
        .collect())
}

/// Each waiting series' first work in series order whose volume is above its
/// furthest read's last.
fn first_above(
    conn: &Connection,
    account: &Access,
    mut waiting: BTreeMap<i64, Waiting>,
) -> Result<Vec<Next>, String> {
    let series: Vec<i64> = waiting.keys().copied().collect();
    let sql = format!(
        "SELECT w.id, w.series_id, w.volume, datetime(w.imported)
           FROM work w
          WHERE w.series_id IN ({}) AND w.volume IS NOT NULL AND w.chapter_entry = 0 AND {}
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
                row.get::<_, f64>(2)?,
                // NULL when `datetime` cannot read the time: the earliest.
                row.get::<_, Option<String>>(3)?.unwrap_or_default(),
            ))
        })
        .map_err(|e| format!("listing the next volumes: {e}"))?;

    let mut out = Vec::new();
    for row in rows {
        let (work_id, series_id, volume, imported) =
            row.map_err(|e| format!("reading the next volumes: {e}"))?;
        // A series leaves `waiting` once named, so only its first row above
        // the last is taken.
        if waiting.get(&series_id).is_some_and(|at| volume > at.last)
            && let Some(at) = waiting.remove(&series_id)
        {
            out.push(Next {
                work_id,
                since: imported.max(at.read_at),
            });
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests;
