//! A reader's rows on a chapter edition follow its pages to the work a derive
//! files them on (chapters design §7): [`before`] finds the rows and what they
//! stood on as the derive begins, [`follow_chapters`] carries each to the
//! edition the derive wrote that holds its page, or leaves it waiting where it
//! stands, for [`super::strays`] to send on if an edition shows its file, and
//! [`read_through_volumes`] marks read each volume a position lay past. Of a
//! title that splits or stops splitting, or whose reading-order number is read
//! the other way, [`follow_runs`] carries a row whose file has changed too, by
//! where that file is now, and to the key it is under now.
//!
//! Chapter material only (O801): a volume whose file joins another work keeps
//! its readers' rows, as the copies design keeps a mover's, unless its key there
//! has another file now ([`super::joins::follow_files`]). But for a split or a
//! number, which can part a book from its work with no file moved: in such a title
//! [`follow_runs`] keeps a volume's reader on the book that shows their file.

use std::collections::{BTreeMap, BTreeSet, HashSet};

use rusqlite::{Connection, OptionalExtension, params};
use taiyaku_core::{Edition, Member, MemberPage};

use super::{DeriveReport, Wrote, runs};
use crate::follow::{
    Anchor, How, Marked, Onto, PageOrder, Row, Went, follow, follow_naming, follow_row, mark_read,
    read_through, rows_on, rows_weighed,
};
use crate::rules::Engine;
use crate::state::{AtColumns, at_columns, at_from_columns, has_edition, resolve_position};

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

    /// Whether [`follow_chapters`] reports a row on work `from.0`'s key `from.1`
    /// that names a page of `sha256`, where that key holds no such page and the
    /// row cannot land.
    pub(super) fn counts(&self, from: (i64, &str), sha256: &str) -> bool {
        self.keys
            .get(&(from.0, from.1.to_owned()))
            .is_some_and(|stood| !stood.chapters_aside || stood.named.contains(sha256))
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

/// A reader's row on a work of a title that stands under two names, and the page
/// it read before the derive wrote.
pub(super) struct InARun {
    from: (i64, String),
    /// What its edition was.
    kind: Kind,
    /// Whether its title split as the derive began, or a split put the work in its
    /// series.
    parted: bool,
    /// Whether an admin filed the work and its title does not split. It is in its
    /// series by hand then, not by a split, for as long as it has a file.
    filed: bool,
    /// Whether its file can start or stop being an issue
    /// ([`super::issues::read_by_someone`]), and so have a work of its own, of any
    /// series, or be behind another issue.
    issue: bool,
    row: Row,
    /// The page its own anchor names.
    at: Option<MemberPage>,
    /// The slot it is stored at.
    stored: u32,
    /// The slot it read at, where its anchor found it.
    slot: u32,
    /// What says which file it reads, the first before the other: the page its own
    /// anchor names, and the one its work showed it at that slot, where that is
    /// another.
    reads: Vec<Read>,
}

#[derive(Clone, Copy)]
struct Kind {
    /// Whether it held a chapter.
    chapter: bool,
    /// Whether it was a copy's own (`<key>-N`), or is one no longer there, as it is
    /// while the library shows no copy apart.
    apart: bool,
}

/// A page a row reads, in a file that need not be there now.
struct Read {
    page: MemberPage,
    /// Whether the row's own anchor names it.
    named: bool,
    /// Where the row's work had that file, shown or aside for another copy.
    path: Option<String>,
    /// What it was rewritten as, by digest and pages ([`rewritten`]).
    rewritten: Option<(String, u32)>,
}

/// Each row of a title of [`runs::Families::of_two_names`], one left on a work that
/// holds no edition for it now among them. One is parted where its title splits
/// ([`runs::Lost::parts`]), or did as the last derive ended
/// ([`runs::Readings::did_split`]), or where a split put its work in its series
/// ([`runs::Readings::split_into`]).
///
/// Read as the derive begins, since a row whose file has changed names a page no
/// edition holds, and what it reads is known by its slot alone. Nothing is read
/// further where no title stands under two names and no issue is read.
///
/// # Errors
///
/// As [`before`].
pub(super) fn in_runs(
    conn: &Connection,
    engine: &Engine,
    runs: runs::Lost,
    held: &HashSet<String>,
    issues: (&super::issues::NoVolume, &BTreeSet<String>),
) -> Result<Vec<InARun>, String> {
    type OnEdition = (i64, String, Option<String>, bool, bool, Option<String>);

    let mut rows = Vec::new();
    let of_two_names = runs::Families::read(conn, Some(runs.runs))?.of_two_names();
    let of_issues = super::issues::read_by_someone(conn, issues)?;
    if of_two_names.is_empty() && of_issues.is_empty() {
        return Ok(rows);
    }
    let failed = |e: String| format!("reading the editions of titles in runs readers are in: {e}");
    let series = serde_json::to_string(&of_two_names).map_err(|e| failed(e.to_string()))?;
    let works = serde_json::to_string(&of_issues).map_err(|e| failed(e.to_string()))?;
    let editions: Vec<OnEdition> = conn
        .prepare(
            "SELECT w.id, r.edition, s.sort_title, w.series_id_hand IS NOT NULL,
                    EXISTS (SELECT 1 FROM member c JOIN edition e ON e.id = c.edition_id
                             WHERE e.work_id = w.id AND e.key = r.edition AND c.copy_chapter = 1),
                    (SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                      WHERE e.work_id = w.id AND e.key = w.hub AND e.key <> r.edition
                      ORDER BY m.ordinal LIMIT 1)
               FROM (SELECT work_id, edition FROM progress
                     UNION SELECT work_id, edition FROM note) r
               JOIN work w ON w.id = r.work_id
               LEFT JOIN series s ON s.id = w.series_id
              WHERE s.id IN (SELECT value FROM json_each(?1))
                 OR w.id IN (SELECT value FROM json_each(?2))
              ORDER BY w.id, r.edition",
        )
        .and_then(|mut statement| {
            statement
                .query_map([series, works], |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                    ))
                })?
                .collect()
        })
        .map_err(|e| failed(e.to_string()))?;
    let mut readings = runs::Readings::new(conn, engine, runs.roots);
    for (work_id, key, series, by_hand, chapter, hub) in editions {
        let issue = of_issues.contains(&work_id);
        let splits = series.as_deref().is_some_and(|series| runs.parts(series));
        let is_apart = is_copys_own(conn, work_id, &key)?;
        let kind = Kind {
            chapter,
            apart: is_apart.unwrap_or_else(|| super::copy_set_of(&key).is_some()),
        };
        let layout = crate::project::layout(conn, work_id, &key)?;
        for (row, stored, at) in rows_on(conn, work_id, &key)? {
            let named = at.clone();
            let stored = u32::try_from(stored).unwrap_or(u32::MAX);
            let mut slot = stored;
            let mut reads = Vec::new();
            if let Some((edition, reading)) = &layout {
                slot = resolve_position(Some((edition, *reading)), slot, at.as_ref());
                let Some(page) = edition.member_page(slot, *reading) else {
                    continue;
                };
                let mut of_digest = (edition.members.iter()).filter(|m| m.sha256 == page.sha256);
                let Some(member) = of_digest.nth(page.nth as usize) else {
                    continue;
                };
                reads.push(Read {
                    named: at.as_ref().is_some_and(|at| at.sha256 == page.sha256),
                    page,
                    path: Some(member.path.clone()),
                    rewritten: None,
                });
            }
            if let Some(page) = at.filter(|_| !reads.iter().any(|shown| shown.named)) {
                let path = if chapter {
                    None
                } else {
                    aside_at(conn, (work_id, &key), &page.sha256)?
                };
                reads.insert(
                    0,
                    Read {
                        page,
                        named: true,
                        path,
                        rewritten: None,
                    },
                );
            }
            for read in &mut reads {
                read.rewritten = rewritten(conn, read, chapter, held)?;
            }
            // A work is in the series its hub's file reads. Where this row's edition is
            // the hub, a split can have put there the row's own file or the copy that
            // hides it, the other standing in a directory named as the run.
            let paths: Vec<&str> = match hub.as_deref() {
                Some(path) => vec![path],
                None => (reads.iter().filter_map(|read| read.path.as_deref())).collect(),
            };
            let mut parted = splits || issue;
            if let Some(series) = &series {
                for path in paths {
                    parted = parted || readings.split_into(path, series)?;
                }
                parted = parted || readings.did_split(series)?;
            }
            rows.push(InARun {
                from: (work_id, key.clone()),
                kind,
                parted,
                filed: by_hand && !splits && !issue,
                issue,
                row,
                at: named,
                stored,
                slot,
                reads,
            });
        }
    }
    Ok(rows)
}

/// Where edition `key` of work `work_id` has the file `digest` aside for another copy.
fn aside_at(
    conn: &Connection,
    (work_id, key): (i64, &str),
    digest: &str,
) -> Result<Option<String>, String> {
    conn.prepare_cached(
        "SELECT s.path FROM spare s JOIN edition e ON e.id = s.edition_id
          WHERE e.work_id = ?1 AND e.key = ?2 AND s.sha256 = ?3 ORDER BY s.path LIMIT 1",
    )
    .and_then(|mut statement| {
        statement
            .query_row(params![work_id, key, digest], |row| row.get(0))
            .optional()
    })
    .map_err(|e| format!("reading what edition `{key}` of work {work_id} has aside: {e}"))
}

/// The digest and pages of `read`'s file, which a scan rewrote at the path its row's work
/// had it or at the one another work did, as one does once it is moved behind that
/// work's copy. `None` where it stands as it was, or no path has a rewrite of it.
///
/// A volume's path can have a book some edition had already (`held`), moved there or come
/// while the volume was elsewhere: that is no rewrite, and their own file can be back. A
/// chapter's entry holds what is at the path, whichever file it was.
fn rewritten(
    conn: &Connection,
    read: &Read,
    chapter: bool,
    held: &HashSet<String>,
) -> Result<Option<(String, u32)>, String> {
    let digest = read.page.sha256.as_str();
    if let Some(path) = &read.path
        && let Some(now) = file_at(conn, path)?
        && (chapter || now.0 == digest || !held.contains(&now.0))
    {
        return Ok(Some(now).filter(|(now, _)| now != digest));
    }
    if chapter {
        return Ok(None);
    }
    let Some(moved_to) = held_at(conn, digest, read.path.as_deref())? else {
        return Ok(None);
    };
    Ok(file_at(conn, &moved_to)?.filter(|(now, _)| !held.contains(now)))
}

/// Where any edition has the file `digest`, shown or aside, at a path other than
/// `but`.
fn held_at(conn: &Connection, digest: &str, but: Option<&str>) -> Result<Option<String>, String> {
    conn.prepare_cached(
        "SELECT path FROM (SELECT path, sha256 FROM member
                           UNION ALL SELECT path, sha256 FROM spare)
          WHERE sha256 = ?1 AND path IS NOT ?2 ORDER BY path LIMIT 1",
    )
    .and_then(|mut statement| {
        statement
            .query_row(params![digest, but], |row| row.get(0))
            .optional()
    })
    .map_err(|e| format!("reading where the library has {digest}: {e}"))
}

/// Carry each of `rows` to the edition holding the file it reads, on another work
/// of its title or under another key of its own, where its own no longer does
/// ([`carry`]). A reader has one place on an edition, so one can wait for their
/// place there to be carried off: those are asked again for as long as any goes.
///
/// A work an admin filed keeps its readers while this derive wrote it an edition,
/// but for a chapter's, whose entry is read as any other's.
///
/// Before [`follow_chapters`], which counts the rows left waiting and leaves one
/// on an emptied entry, whose edition still holds its page.
///
/// # Errors
///
/// As [`carry`].
pub(super) fn follow_runs(
    conn: &Connection,
    rows: &[InARun],
    (runs, folded): (&runs::Lost, &BTreeMap<i64, i64>),
    written_editions: &BTreeSet<(i64, String)>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let has_an_edition = |work_id: i64| {
        let mut from = written_editions.range((work_id, String::new())..);
        from.next().is_some_and(|(work, _)| *work == work_id)
    };
    let mut asked = Vec::new();
    for row in rows {
        // The work a volume's row is on now, where a fold took its own.
        let mut on = row.from.0;
        while !row.kind.chapter
            && let Some(&into) = folded.get(&on)
        {
            on = into;
        }
        // Its work can be in another name of its title now, and that name's own runs.
        let splits = series_of(conn, on)?.is_some_and(|(name, _)| runs.parts(&name));
        let parted = (row.parted || splits) && !(row.filed && has_an_edition(row.from.0));
        if (row.kind.chapter || parted)
            && let Some(key) = key_now(conn, row, on)?
        {
            asked.push((row, (on, key), parted));
        }
    }
    loop {
        let mut waiting = Vec::new();
        for (row, on, parted) in &asked {
            match carry(conn, runs, (row, (on.0, &on.1)), *parted, written_editions)? {
                Went::Moved => match row.row {
                    Row::Position { .. } => report.moved_positions += 1,
                    Row::Note { .. } => report.moved_notes += 1,
                },
                Went::Waits => waiting.push((*row, on.clone(), *parted)),
                Went::Stays => {}
            }
        }
        if waiting.is_empty() || waiting.len() == asked.len() {
            return Ok(());
        }
        asked = waiting;
    }
}

/// The key `in_a_run` stands under on work `on` now, its own or the one a retired
/// edition or a fold took it to: its reader's row there whose anchor is still the one it
/// had. `None` where the work has no such row. A reader had one place on a work a fold
/// took it to already, or none, and a fold keeps the later of two; and where two keys
/// became one, their newer place can have put another under this key.
fn key_now(conn: &Connection, in_a_run: &InARun, on: i64) -> Result<Option<String>, String> {
    let (from, key) = &in_a_run.from;
    let (sha256, nth, page, half) = at_columns(in_a_run.at.as_ref());
    if sha256.is_none() && on != *from {
        return Ok(None);
    }
    let (table, user_id, id) = match &in_a_run.row {
        Row::Position { user_id } => ("progress", user_id, None),
        Row::Note { user_id, id } => ("note", user_id, Some(id)),
    };
    let and_id = if id.is_some() {
        "id = ?7"
    } else {
        "?7 IS NULL"
    };
    conn.prepare_cached(&format!(
        "SELECT edition FROM {table}
          WHERE user_id = ?1 AND work_id = ?2 AND {and_id} AND at_sha256 IS ?3 AND at_nth IS ?4
            AND at_page IS ?5 AND at_half IS ?6 AND (?3 IS NOT NULL OR edition = ?8)
          ORDER BY edition = ?8 DESC, edition LIMIT 1"
    ))
    .and_then(|mut statement| {
        statement
            .query_row(
                params![user_id, on, sha256, nth, page, half, id, key],
                |row| row.get(0),
            )
            .optional()
    })
    .map_err(|e| format!("reading the key of {:?} on work {on}: {e}", in_a_run.row))
}

/// Carry `in_a_run`, on work `work_id` now, to the work that takes it ([`taking`])
/// for the file it reads: the one its own anchor names, else the one its work showed
/// it, else the one now at that one's path, at the same page or its last. An entry
/// goes to one run as its title splits, so a row left there would open that run's
/// chapter. One whose file is still in its edition stays, an entry's at its slot now.
///
/// A volume's row whose anchor names no file any more takes that of the file it
/// reads, where a scan rewrote that at its path or hides it now ([`Anchor`]). A
/// chapter's keeps the one it has.
///
/// # Errors
///
/// As [`follow_row`], and if SQLite fails reading which editions hold a page.
fn carry(
    conn: &Connection,
    runs: &runs::Lost,
    (in_a_run, (work_id, key)): (&InARun, (i64, &str)),
    parted: bool,
    written_editions: &BTreeSet<(i64, String)>,
) -> Result<Went, String> {
    // Whether the row is on a copy's own edition, there or not ([`Kind::apart`]).
    let apart = is_copys_own(conn, work_id, key)?.unwrap_or(in_a_run.kind.apart);
    let holding = |digest: &str, path: Option<&str>| -> Result<Vec<Holding>, String> {
        // A copy's own edition shows its file, and the one it is set apart from shows
        // another. So where the title parted a reader is asked for by the first, also if
        // their file was no such copy before: it can become one in the scan that parts
        // the title, or as it joins a run. With no split a chapter's copies are found as
        // [`follow_chapters`] finds them.
        let mut held = holding_editions(conn, digest, path, parted)?;
        held.retain(|held| {
            let Onto { work_id, key } = held.on.clone();
            written_editions.contains(&(work_id, key))
        });
        // The scan that parts a title can give its files another key too.
        // [`super::retire`] took a volume's rows along on its own work alone,
        // and only where the file still has the page a row names.
        let is_under_its_key = |held: &Holding| held.on.key == key;
        if !parted || held.iter().any(is_under_its_key) {
            held.retain(is_under_its_key);
        }
        Ok(held)
    };
    let mut names_a_file = in_a_run.kind.chapter;
    let mut stood = in_a_run.slot;
    let mut found = None;
    for read in &in_a_run.reads {
        let (mut page, mut is_named) = (read.page.clone(), read.named);
        let mut held = holding(&page.sha256, read.path.as_deref())?;
        names_a_file |= is_named && !held.is_empty();
        if held.is_empty()
            && let Some((sha256, pages)) = &read.rewritten
        {
            held = holding(sha256, read.path.as_deref())?;
            page = MemberPage {
                sha256: sha256.clone(),
                nth: 0,
                page: page.page.min(pages.saturating_sub(1)),
                half: page.half,
            };
            is_named = false;
        }
        if held.is_empty() {
            continue;
        }
        let anchor = if names_a_file {
            Anchor::Kept
        } else if read.named {
            Anchor::Taken
        } else {
            Anchor::TakenWhereHidden
        };
        // With no split a chapter another work has is [`follow_chapters`]'s to
        // follow, and what the entry shows at the row's slot is another one.
        let is_anothers = in_a_run.kind.chapter && is_named && in_a_run.reads.len() > 1;
        let on_its_work = || held.iter().filter(|held| held.on.work_id == work_id);
        // The library shows no copy apart now, and the key is back once it does
        // (copies spec §5).
        if apart && on_its_work().next().is_some() && !on_its_work().any(|held| held.shown) {
            return Ok(Went::Stays);
        }
        let here: Vec<Onto> = on_its_work().map(|held| held.on.clone()).collect();
        let takers = if here.iter().any(|on| on.key != key) {
            // An edition this derive did not write stands with the files it had
            // ([`super::retire`]). One it wrote shows others now.
            let stands = has_edition(conn, work_id, key)?;
            if stands && !written_editions.contains(&(work_id, key.to_owned())) {
                return Ok(Went::Stays);
            }
            here
        } else if !here.is_empty() {
            if is_named && in_a_run.kind.chapter && parted {
                // A split or its end can sort other chapters before it, and its slot is
                // all there is to read it by once its file changes.
                stood = in_a_run.stored;
            } else if is_named || (anchor == Anchor::Kept && !in_a_run.kind.chapter) {
                return Ok(Went::Stays);
            }
            here
        } else if is_anothers && !parted {
            return Ok(Went::Stays);
        } else {
            taking(conn, runs, (in_a_run, work_id), parted, held)?
        };
        let is_taken = !takers.is_empty();
        if is_taken || (found.is_none() && anchor != Anchor::Kept) {
            found = Some((page, takers, anchor));
        }
        if is_taken || in_a_run.kind.chapter {
            break;
        }
    }
    let Some((page, onto, anchor)) = found else {
        return Ok(Went::Stays);
    };
    let row = (&in_a_run.row, stood);
    follow_row(conn, (work_id, key), row, &onto, (&page, anchor))
}

/// An edition holding a file a row reads.
struct Holding {
    on: Onto,
    /// Whether the edition shows it, or has it aside for another copy.
    shown: bool,
    /// Whether the file is at the path the row read it at.
    in_place: bool,
}

/// The editions holding `digest`, as [`holders`] reads one, asked from the digest,
/// as a title in runs is asked for each row on it. `path` is where the row read the
/// file. A copy's own edition is one that shows it where `apart`, and otherwise the
/// one it is set apart from, which has it aside.
fn holding_editions(
    conn: &Connection,
    digest: &str,
    path: Option<&str>,
    apart: bool,
) -> Result<Vec<Holding>, String> {
    conn.prepare_cached(
        "SELECT work_id, kept, max(shown), max(path IS ?2) FROM (
             SELECT e.work_id, iif(?3, e.key, COALESCE(e.copy_of, e.key)) AS kept,
                    ?3 OR e.copy_of IS NULL AS shown, m.path
               FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.sha256 = ?1
             UNION ALL
             SELECT e.work_id, iif(?3, e.key, COALESCE(e.copy_of, e.key)), 0, s.path
               FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE s.sha256 = ?1)
          GROUP BY work_id, kept",
    )
    .and_then(|mut statement| {
        statement
            .query_map(params![digest, path, apart], |row| {
                Ok(Holding {
                    on: Onto {
                        work_id: row.get(0)?,
                        key: row.get(1)?,
                    },
                    shown: row.get(2)?,
                    in_place: row.get(3)?,
                })
            })?
            .collect()
    })
    .map_err(|e| format!("reading which editions hold a reader's page: {e}"))
}

/// Whether edition `key` of work `work_id` is a copy's own. `None` where the work has
/// no such edition.
fn is_copys_own(conn: &Connection, work_id: i64, key: &str) -> Result<Option<bool>, String> {
    conn.prepare_cached("SELECT copy_of IS NOT NULL FROM edition WHERE work_id = ?1 AND key = ?2")
        .and_then(|mut statement| {
            statement
                .query_row(params![work_id, key], |row| row.get(0))
                .optional()
        })
        .map_err(|e| format!("reading whether `{key}` of work {work_id} is a copy's own: {e}"))
}

/// The digest and pages of the file at `path` now, as the scan read it, in
/// whichever directory holds it. `None` where it is gone or not hashed.
fn file_at(conn: &Connection, path: &str) -> Result<Option<(String, u32)>, String> {
    conn.prepare_cached(
        "SELECT e.sha256, e.pages FROM root r
           JOIN scan_entry e ON e.root_id = r.id
            AND e.rel_path = substr(?1, length(rtrim(r.path, '/')) + 2)
          WHERE substr(?1, 1, length(rtrim(r.path, '/')) + 1) = rtrim(r.path, '/') || '/'
            AND e.sha256 IS NOT NULL AND e.pages IS NOT NULL
          ORDER BY r.id LIMIT 1",
    )
    .and_then(|mut statement| {
        statement
            .query_row([path], |row| Ok((row.get(0)?, row.get(1)?)))
            .optional()
    })
    .map_err(|e| format!("reading the file now at {path}: {e}"))
}

/// The series work `work_id` is in, and whether it is a chapter entry.
fn series_of(conn: &Connection, work_id: i64) -> Result<Option<(String, bool)>, String> {
    conn.prepare_cached(
        "SELECT s.sort_title, w.chapter_entry
           FROM work w JOIN series s ON s.id = w.series_id WHERE w.id = ?1",
    )
    .and_then(|mut statement| {
        statement
            .query_row([work_id], |row| Ok((row.get(0)?, row.get(1)?)))
            .optional()
    })
    .map_err(|e| format!("reading the series of work {work_id}: {e}"))
}

/// Those of `held` that take `in_a_run` off its work: one in a series under
/// another name of the title that work's has ([`runs::Lost::of_one_title`]), and
/// one of the same series where the title parted, or where it is an entry, which a series
/// has two of where its title stopped splitting while the files of one were gone.
///
/// Each shows the row's file, or both are entries, or it has a volume's aside where
/// the row read it: a longer copy came to that, as it can with no split. A book
/// the file was moved behind is one its reader never opened, and would keep them
/// once their file has a work again.
fn taking(
    conn: &Connection,
    runs: &runs::Lost,
    (in_a_run, work_id): (&InARun, i64),
    parted: bool,
    held: Vec<Holding>,
) -> Result<Vec<Onto>, String> {
    // Of whichever series, and none that has it behind another, as an issue is no
    // copy of another.
    if in_a_run.issue {
        let shown = held.into_iter().filter(|held| held.shown);
        return Ok(shown.map(|held| held.on).collect());
    }
    let Some((of, from_entry)) = series_of(conn, work_id)? else {
        return Ok(Vec::new());
    };
    let mut others = Vec::new();
    for Holding {
        on,
        shown,
        in_place,
    } in held
    {
        if let Some((name, entry)) = series_of(conn, on.work_id)?
            && (shown || (entry && from_entry) || (in_place && !in_a_run.kind.chapter))
            && (runs.of_one_title(&name, &of) || (name == of && (entry || parted)))
        {
            others.push(on);
        }
    }
    Ok(others)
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
