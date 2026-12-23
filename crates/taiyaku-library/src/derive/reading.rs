//! A reader's rows on a chapter edition follow its pages to the work a derive
//! files them on (chapters design §7): [`before`] finds the rows and what they
//! stood on as the derive begins, [`follow_chapters`] carries each to the
//! edition the derive wrote that holds its page, or leaves it waiting where it
//! stands, and [`read_through_volumes`] marks read each volume a position lay
//! past.
//!
//! Chapter material only (O801): a volume whose file joins another work keeps
//! its readers' rows, as the copies design keeps a mover's.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::{Connection, params};
use taiyaku_core::{Edition, Member, MemberPage};

use super::{DeriveReport, Wrote};
use crate::follow::{
    How, Marked, Onto, PageOrder, follow, follow_naming, mark_read, read_through, rows_weighed,
};
use crate::state::{AtColumns, at_from_columns};

/// Every (work id, key) whose readers' rows may follow a chapter this derive
/// files elsewhere, as it stood before the derive wrote: each edition with a
/// chapter member (`copy_chapter = 1`) a position or note stands on; each
/// holding a chapter's file only as a copy aside, as a volume holds a chapter
/// filed by name beside it ([`Stood::chapters_aside`]); and each key a work
/// holds no edition under where a row's anchor names a digest a chapter's
/// file holds, as a member or a copy aside: an emptied entry's key, or a
/// volume's key whose chapter edition went while a row waited on it.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Before {
    pub keys: BTreeMap<(i64, String), Stood>,
}

impl Before {
    /// How many of the rows now on work `from.0`'s key `from.1`
    /// [`follow_chapters`] weighs, and so counts as moved or waiting.
    ///
    /// # Errors
    ///
    /// As [`rows_weighed`].
    pub(super) fn weighs(&self, conn: &Connection, from: (i64, &str)) -> Result<usize, String> {
        match self.keys.get(&(from.0, from.1.to_owned())) {
            Some(stood) => rows_weighed(conn, from, stood.chapters_aside.then_some(&stood.named)),
            None => Ok(0),
        }
    }
}

/// What one (work, key) of [`Before`] held.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Stood {
    /// Its edition's files in member order; none where the work held no
    /// edition under the key, or held its chapters only aside.
    pub members: Vec<File>,
    /// Whether its work was a chapter entry, read with the members, so false
    /// where there are none and nothing to read through. Only an entry's
    /// positions read a volume through (chapters design §7): a volume whose
    /// chapter edition lost a file to another volume does not make its
    /// readers finish that one.
    pub entry: bool,
    /// Each reader's position on it, by reader.
    pub positions: Vec<Position>,
    /// Every digest a position or a note on it names.
    pub named: BTreeSet<String>,
    /// Whether its edition held chapters only as copies aside, so it is a
    /// volume's: only the rows naming a chapter copy's file are held, and
    /// only they may follow, the volume's own staying with it.
    pub chapters_aside: bool,
}

/// One member's file.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct File {
    pub sha256: String,
    pub pages: u32,
    pub path: String,
}

/// One reader's position, with the page it names.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Position {
    pub user_id: i64,
    pub at: Option<MemberPage>,
    pub updated: String,
}

/// Read [`Before`] from the store, in two statements however many works hold
/// rows (O85).
///
/// # Errors
///
/// Returns an error if SQLite fails, or if a row's anchor has some but not all
/// of `at_sha256`, `at_nth` and `at_page` set, or a half with none of them.
pub(super) fn before(conn: &Connection) -> Result<Before, String> {
    let failed = |e| format!("reading the chapter editions readers' rows stand on: {e}");
    let mut before = Before::default();
    let members = conn
        .prepare(MEMBERS)
        .and_then(|mut statement| {
            statement
                .query_map([], |row| {
                    Ok((
                        (row.get(0)?, row.get(1)?),
                        File {
                            sha256: row.get(2)?,
                            pages: row.get(3)?,
                            path: row.get(4)?,
                        },
                        row.get(5)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .map_err(failed)?;
    for (key, file, entry) in members {
        let stood = before.keys.entry(key).or_default();
        stood.members.push(file);
        stood.entry = entry;
    }
    let rows = conn
        .prepare(ROWS)
        .and_then(|mut statement| {
            statement
                .query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        (row.get::<_, i64>(1)?, row.get::<_, String>(2)?),
                        row.get::<_, i64>(3)?,
                        AtColumns {
                            sha256: row.get(4)?,
                            nth: row.get(5)?,
                            page: row.get(6)?,
                            half: row.get(7)?,
                        },
                        row.get::<_, String>(8)?,
                        row.get::<_, bool>(9)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .map_err(failed)?;
    for (kind, key, user_id, columns, updated, chapters_aside) in rows {
        let at = at_from_columns(columns).map_err(|e| {
            format!(
                "a {kind} of reader {user_id} on `{}` of work {} has {e}",
                key.1, key.0
            )
        })?;
        let stood = before.keys.entry(key).or_default();
        stood.chapters_aside = chapters_aside;
        if let Some(at) = &at {
            stood.named.insert(at.sha256.clone());
        }
        if kind == "position" {
            stood.positions.push(Position {
                user_id,
                at,
                updated,
            });
        }
    }
    Ok(before)
}

/// Each member, in member order, of every edition with a chapter member that a
/// position or note stands on, with whether its work is a chapter entry.
const MEMBERS: &str = "
    WITH rowed (work_id, key) AS (
        SELECT work_id, edition FROM progress UNION SELECT work_id, edition FROM note
    )
    SELECT e.work_id, e.key, m.sha256, m.pages, m.path, w.chapter_entry
      FROM rowed r
      JOIN edition e ON e.work_id = r.work_id AND e.key = r.key
      JOIN work w ON w.id = e.work_id
      JOIN member m ON m.edition_id = e.id
     WHERE EXISTS (SELECT 1 FROM member c WHERE c.edition_id = e.id AND c.copy_chapter = 1)
     ORDER BY e.work_id, e.key, m.ordinal";

/// Every position, then every note, on each (work, key) [`Before`] holds, by
/// reader, with whether its edition held chapters only aside, where only the
/// rows naming such a copy's file are read. A row left waiting is found again
/// on every later derive but for three, which this stops finding once they
/// stand so: one with no anchor, alone on a key its work holds no edition
/// under; one on such a key whose anchor's chapter file has left the store;
/// and one on a volume's edition that the chapter copy aside it names has left.
const ROWS: &str = "
    WITH row_on (kind, work_id, key, user_id, at_sha256, at_nth, at_page, at_half, updated) AS (
        SELECT 'position', work_id, edition, user_id, at_sha256, at_nth, at_page, at_half, updated
          FROM progress
        UNION ALL
        SELECT 'note', work_id, edition, user_id, at_sha256, at_nth, at_page, at_half, updated
          FROM note
    ),
    held (work_id, key, chapters_aside) AS (
        SELECT r.work_id, r.key,
               NOT EXISTS (SELECT 1 FROM member c WHERE c.edition_id = e.id AND c.copy_chapter = 1)
          FROM row_on r
          JOIN edition e ON e.work_id = r.work_id AND e.key = r.key
         WHERE EXISTS (SELECT 1 FROM member c WHERE c.edition_id = e.id AND c.copy_chapter = 1)
            OR EXISTS (SELECT 1 FROM spare c WHERE c.edition_id = e.id AND c.copy_chapter = 1)
        UNION
        SELECT r.work_id, r.key, 0 FROM row_on r
         WHERE NOT EXISTS (SELECT 1 FROM edition e WHERE e.work_id = r.work_id AND e.key = r.key)
           AND (EXISTS (SELECT 1 FROM member c WHERE c.sha256 = r.at_sha256 AND c.copy_chapter = 1)
                OR EXISTS (SELECT 1 FROM spare c WHERE c.sha256 = r.at_sha256 AND c.copy_chapter = 1))
    )
    SELECT r.kind, r.work_id, r.key, r.user_id, r.at_sha256, r.at_nth, r.at_page, r.at_half,
           r.updated, h.chapters_aside
      FROM row_on r JOIN held h ON h.work_id = r.work_id AND h.key = r.key
     WHERE NOT h.chapters_aside
        OR EXISTS (SELECT 1 FROM spare c JOIN edition e ON e.id = c.edition_id
                    WHERE e.work_id = r.work_id AND e.key = r.key
                      AND c.copy_chapter = 1 AND c.sha256 = r.at_sha256)
     ORDER BY r.work_id, r.key, r.kind = 'note', r.user_id";

/// Carry the rows on each (work, key) of `before` whose page left it to the
/// one edition under the same key on another work that this derive wrote and
/// that holds the page, as [`follow`] decides, and count in `report` what
/// moved and what waits. From an edition that held chapters only aside, only
/// the rows naming such a copy's file are carried ([`follow_naming`]).
///
/// An edition this derive did not write holds what it already held, so a page
/// there was not filed there by this derive: it is no holder, and a chapter
/// whose bytes another series also holds stays with the series it was read in.
///
/// # Errors
///
/// As [`follow`], and if SQLite fails reading which editions hold a page.
pub(super) fn follow_chapters(
    conn: &Connection,
    before: &Before,
    written_editions: &BTreeSet<(i64, String)>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    for ((work_id, key), stood) in &before.keys {
        let onto: Vec<Onto> = holders(conn, *work_id, key, &stood.named)?
            .into_iter()
            .filter(|edition| written_editions.contains(edition))
            .map(|(work_id, key)| Onto { work_id, key })
            .collect();
        let from = (*work_id, key.as_str());
        let followed = if stood.chapters_aside {
            follow_naming(conn, from, &onto, &stood.named)?
        } else {
            let how = if stood.members.is_empty() {
                How::Move
            } else {
                How::MoveChapter
            };
            follow(conn, from, &onto, how)?
        };
        report.moved_positions += followed.positions;
        report.moved_notes += followed.notes;
        report.waiting_rows += followed.waiting.len();
    }
    Ok(())
}

/// Mark read each volume a reader read through (chapters design §7): for each
/// position on a chapter entry's (work, key) of `before` ([`Stood::entry`]),
/// each volume this derive filed some of that edition's files on under the
/// same key, every page of them before the position's, by [`mark_read`] dated
/// with its `updated`. A reader already holding a position there keeps it.
///
/// Pages compare in the edition's order as `before` holds it, since the derive
/// has taken the collected chapters out of it. After [`follow_chapters`], so a
/// place that follows its page onto a volume lands before a mark makes it wait.
///
/// # Errors
///
/// As [`mark_read`], and if SQLite fails reading which works are volumes.
pub(super) fn read_through_volumes(
    conn: &Connection,
    before: &Before,
    wrote: &Wrote,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let filed: Vec<_> = before
        .keys
        .iter()
        .filter(|(_, stood)| stood.entry && !stood.positions.is_empty())
        .map(|((_, key), stood)| (key, stood, filed_under(stood, key, wrote)))
        .collect();
    let volumes = volumes(
        conn,
        &filed
            .iter()
            .flat_map(|(_, _, filed)| filed.keys().copied())
            .collect(),
    )?;
    for (key, stood, filed) in &filed {
        let order = PageOrder::of(&as_it_stood(key, stood));
        for position in &stood.positions {
            let Some(at) = &position.at else {
                continue;
            };
            for (volume, pages) in filed.iter().filter(|(work, _)| volumes.contains(work)) {
                let past = read_through(&order, at, |page| {
                    pages.contains(&(page.sha256.as_str(), page.nth))
                });
                if past
                    && mark_read(conn, position.user_id, *volume, key, &position.updated)?
                        == Marked::Marked
                {
                    report.read_through += 1;
                }
            }
        }
    }
    Ok(())
}

/// The files of `stood`'s edition this derive filed on each work under
/// `key`, as a member or a copy aside, each as (digest, occurrence among the
/// edition's files of that digest), the way an anchor names its file. A file
/// is found by its path, which a refiled file keeps.
fn filed_under<'a>(
    stood: &'a Stood,
    key: &str,
    wrote: &Wrote,
) -> BTreeMap<i64, BTreeSet<(&'a str, u32)>> {
    let mut seen: BTreeMap<&str, u32> = BTreeMap::new();
    let mut filed: BTreeMap<i64, BTreeSet<(&str, u32)>> = BTreeMap::new();
    for file in &stood.members {
        let nth = seen.entry(&file.sha256).or_default();
        let on = wrote
            .member_paths
            .get(&file.path)
            .or_else(|| wrote.spare_paths.get(&file.path));
        if let Some((work, filed_key)) = on
            && filed_key == key
        {
            filed
                .entry(*work)
                .or_default()
                .insert((file.sha256.as_str(), *nth));
        }
        *nth += 1;
    }
    filed
}

/// Which of `works` are volumes rather than chapter entries: a chapter entry
/// that takes a chapter holds it as a chapter still, not read as a book.
fn volumes(conn: &Connection, works: &BTreeSet<i64>) -> Result<BTreeSet<i64>, String> {
    let failed = |e: String| format!("reading which works a chapter went to are volumes: {e}");
    let works = serde_json::to_string(works).map_err(|e| failed(e.to_string()))?;
    conn.prepare_cached(
        "SELECT id FROM work
          WHERE chapter_entry = 0 AND id IN (SELECT value FROM json_each(?1))",
    )
    .and_then(|mut statement| statement.query_map([works], |row| row.get(0))?.collect())
    .map_err(|e| failed(e.to_string()))
}

/// `stood`'s edition as it stood before the derive wrote, for
/// [`PageOrder::of`] to put in page order. No spread flags: [`read_through`]
/// compares pages, which a spread does not reorder.
fn as_it_stood(key: &str, stood: &Stood) -> Edition {
    Edition {
        label: key.to_owned(),
        members: stood
            .members
            .iter()
            .map(|file| Member {
                path: file.path.clone(),
                sha256: file.sha256.clone(),
                pages: file.pages,
            })
            .collect(),
        spreads: Vec::new(),
        credits: Vec::new(),
    }
}

/// The editions `key` of works other than `work_id` that hold one of
/// `named`, as a member or among their copies aside (`state::copies_aside`):
/// a copy edition's files stand for the edition its set keeps.
fn holders(
    conn: &Connection,
    work_id: i64,
    key: &str,
    named: &BTreeSet<String>,
) -> Result<BTreeSet<(i64, String)>, String> {
    let failed = |e| {
        format!("reading which works' editions `{key}` hold the pages named on work {work_id}: {e}")
    };
    let named = serde_json::to_string(named).map_err(|e| failed(e.to_string()))?;
    conn.prepare_cached(
        "SELECT e.work_id, COALESCE(e.copy_of, e.key) AS kept FROM edition e
          WHERE e.work_id <> ?1 AND kept = ?2
            AND (EXISTS (SELECT 1 FROM member m
                          WHERE m.edition_id = e.id
                            AND m.sha256 IN (SELECT value FROM json_each(?3)))
                 OR EXISTS (SELECT 1 FROM spare s
                             WHERE s.edition_id = e.id
                               AND s.sha256 IN (SELECT value FROM json_each(?3))))",
    )
    .and_then(|mut statement| {
        statement
            .query_map(params![work_id, key, named], |row| {
                Ok((row.get(0)?, row.get(1)?))
            })?
            .collect()
    })
    .map_err(|e| failed(e.to_string()))
}

#[cfg(test)]
mod tests;
