//! A comic's issues in a derive: the titles they show, and the works a file can
//! have left as it starts or stops being one
//! (`docs/superpowers/specs/2026-12-25-comics-issues-design.md`).
//!
//! An issue is a book with no volume, keyed by its own path, so no other hides
//! it. The volume its file had until then can still have its reader, or a copy
//! that did, and so can the work it had as an issue once it is none.
//!
//! Its number orders it in its series and labels it, and is no part of what it is found
//! by. [`settle`] stores that order, which the pages and Continue both read.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension, params};
use taiyaku_read::{IssueNumber, natural_cmp};

use super::{
    Candidate, DeriveReport, Documents, Group, GroupKey, HAND_ON_EDITION, Input, Root, Scanned,
    Seen, Wrote, document, held_hub, holds_hand_work, holds_no_pages, stored_editions,
    tied_to_its_key,
};
use crate::fold::HandValues;

/// The title of each issue among `kept`, every root's entries, by its root's id
/// and `rel_path`: its series and number. None for two books of one series that
/// would have the same, as two covers of an issue would: nothing but their file
/// names tells them apart. Nor for one a rule or its own file titles.
///
/// By names alone, so an early pass that has read one file of two titles it as
/// the full derive does. One path under two roots is one book.
pub(super) fn shown_titles<'s>(
    kept: impl Iterator<Item = (&'s Root, &'s Seen)>,
) -> HashMap<(i64, String), String> {
    type Books<'s> = Vec<(&'s Root, &'s str)>;
    let mut titled: HashMap<(Option<&str>, String), Books> = HashMap::new();
    for (root, seen) in kept {
        if let Some(issue) = seen.resolved.issue()
            && seen.resolved.title.is_none()
            && seen.entry.title.is_none()
            && !holds_no_pages(&seen.entry)
        {
            titled
                .entry((seen.series.as_deref(), issue.to_string()))
                .or_default()
                .push((root, &seen.entry.rel_path));
        }
    }
    let mut shown = HashMap::new();
    for ((_, title), books) in titled {
        let (_, first_path) = books[0];
        let alike = books.iter().all(|(_, rel_path)| *rel_path == first_path);
        if alike {
            shown.extend(
                (books.into_iter())
                    .map(|(root, rel_path)| ((root.id, rel_path.to_owned()), title.clone())),
            );
        }
    }
    shown
}

/// Every file in a group with no volume by the rule for issues.
#[derive(Default)]
pub(super) struct NoVolume<'g> {
    paths: BTreeSet<&'g str>,
    digests: BTreeSet<&'g str>,
}

impl<'g> NoVolume<'g> {
    pub(super) fn of(groups: &'g BTreeMap<GroupKey, Group>) -> Self {
        let mut files = Self::default();
        for group in groups.values().filter(|group| group.no_volume) {
            files.paths.extend(group.paths().map(String::as_str));
            let shown = group.editions.values().flatten();
            files.digests.extend(shown.map(|file| file.sha256.as_str()));
        }
        files
    }
}

/// The path of each file that is no issue, or no other book of a run, only
/// because the rule for issues is off or an admin's rule numbers it: it can have
/// been one until this derive, and be again.
pub(super) fn numbered(input: &Input) -> BTreeSet<String> {
    (input.iter())
        .flat_map(|(root, kept)| kept.iter().map(move |(seen, _)| (root, seen)))
        .filter(|(_, seen)| seen.could_be_an_issue)
        .map(|(root, seen)| root.path.join(&seen.entry.rel_path))
        .map(|path| path.to_string_lossy().into_owned())
        .collect()
}

/// The works a file can have left as it starts or stops being an issue, by each
/// path one shows, with whether its hub does: whichever for a file that has no
/// volume now, and for any other those that were an issue. Its bytes find its
/// work, but for a file rewritten since: its series and volume are others, so
/// only its path does then. Not a work an admin filed or numbered, which says
/// where it belongs, nor a copy's own edition, whose work is another file's. One put
/// away ([`put_away`]) comes first, by the file it had: any other showing it now is
/// the volume the file went to.
#[derive(Default)]
pub(super) struct Left {
    works: HashMap<String, Vec<(i64, bool)>>,
    put_away: HashMap<String, i64>,
}

impl Left {
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn read(
        conn: &Connection,
        groups: &BTreeMap<GroupKey, Group>,
    ) -> Result<Self, String> {
        let no_volume = NoVolume::of(groups);
        if no_volume.paths.is_empty() && !any_was_one(conn)? {
            return Ok(Self::default());
        }
        let failed = |e| format!("reading the works issues can have left: {e}");
        let mut left = Self::default();
        let mut files = conn
            .prepare(
                "SELECT m.value ->> 'path', w.id, e.value ->> 'key' = w.hub, 1, 1
                   FROM work w, json_each(w.issue_put_away) e, json_each(e.value, '$.members') m
                  WHERE w.issue_put_away IS NOT NULL
                 UNION ALL
                 SELECT * FROM (
                 SELECT m.path, w.id, e.key = w.hub, w.issue_label IS NOT NULL, 0
                   FROM work w JOIN edition e ON e.work_id = w.id
                   JOIN member m ON m.edition_id = e.id
                  WHERE w.series_id_hand IS NULL AND w.volume_hand IS NULL
                    AND w.chapter_entry = 0 AND w.between_volume IS NULL
                    AND e.copy_of IS NULL
                  ORDER BY w.id, e.key)",
            )
            .map_err(failed)?;
        let mut rows = files.query([]).map_err(failed)?;
        while let Some(row) = rows.next().map_err(failed)? {
            let path: String = row.get(0).map_err(failed)?;
            let was_one: bool = row.get(3).map_err(failed)?;
            if was_one || no_volume.paths.contains(path.as_str()) {
                let work = (row.get(1).map_err(failed)?, row.get(2).map_err(failed)?);
                if row.get(4).map_err(failed)? {
                    left.put_away.insert(path.clone(), work.0);
                }
                left.works.entry(path).or_default().push(work);
            }
        }
        Ok(left)
    }

    /// The rows still holding `path`, a file `group` shows: in their hub's
    /// edition where `in_hub`, else in any. None for one it has aside, whose
    /// reader never opened what the group shows.
    ///
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn holding(
        &self,
        conn: &Connection,
        group: &Group,
        path: &String,
        in_hub: bool,
    ) -> Result<Vec<(i64, String, String)>, String> {
        let Some(works) = self.works.get(path) else {
            return Ok(Vec::new());
        };
        let mut shown = group.editions.values().flatten().flat_map(Candidate::paths);
        if group.entry || group.between.is_some() || !shown.any(|shown| shown == path) {
            return Ok(Vec::new());
        }
        let mut rows = Vec::new();
        for (work, _) in works.iter().filter(|(_, is_hub)| *is_hub || !in_hub) {
            // A group written before this one can have taken the row.
            let row = conn
                .prepare_cached(
                    "SELECT id, hub, content_key FROM work
                      WHERE id = ?1
                        AND (EXISTS (SELECT 1 FROM edition e
                                       JOIN member m ON m.edition_id = e.id
                                      WHERE e.work_id = work.id AND m.path = ?2)
                             OR EXISTS (SELECT 1 FROM json_each(work.issue_put_away) e,
                                               json_each(e.value, '$.members') m
                                         WHERE m.value ->> 'path' = ?2))",
                )
                .and_then(|mut statement| {
                    statement
                        .query_row(params![work, path], |r| {
                            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
                        })
                        .optional()
                })
                .map_err(|e| format!("looking up the work `{path}` left: {e}"))?;
            rows.extend(row);
        }
        Ok(rows)
    }

    /// The work put away that a file of `group` is of again as it shows with no
    /// volume, and the other its bytes name: the volume or the entry that showed the
    /// file rewritten meanwhile, with what was put on that. Written onto the first,
    /// the group leaves the second to be emptied. None where the bytes name
    /// an issue, which has moved to this path.
    ///
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn taking_back(
        &self,
        conn: &Connection,
        group: &Group,
    ) -> Result<Option<(Named, Option<i64>)>, String> {
        if !group.no_volume || self.put_away.is_empty() {
            return Ok(None);
        }
        let Some(work) = group.paths().find_map(|path| self.put_away.get(path)) else {
            return Ok(None);
        };
        let failed = |e| format!("looking up work {work}, put away: {e}");
        let row = conn
            .query_row(
                "SELECT id, hub, content_key FROM work
                  WHERE id = ?1 AND issue_put_away IS NOT NULL",
                [work],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(failed)?;
        let Some(row) = row else {
            return Ok(None);
        };
        let doc = document(group, held_hub(conn, group, Some(&row))?.as_deref());
        let named = crate::import::find_by_key(conn, &crate::identity::content_key(&doc)?)?;
        let Some(other) = named.filter(|named| *named != row.0) else {
            return Ok(Some((row, None)));
        };
        Ok((!was_one(conn, other)?).then_some((row, Some(other))))
    }
}

/// Whether `work` is an issue as the store has it, or was one and is put away.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn was_one(conn: &Connection, work: i64) -> Result<bool, String> {
    conn.query_row(
        "SELECT issue_label IS NOT NULL OR issue_put_away IS NOT NULL FROM work WHERE id = ?1",
        [work],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading whether work {work} is an issue: {e}"))
}

/// Whether any work is an issue as the store has it, or was one and is put away.
fn any_was_one(conn: &Connection) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM work
                         WHERE issue_label IS NOT NULL OR issue_put_away IS NOT NULL)",
        [],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading whether any work is an issue: {e}"))
}

/// The works with a reader's row whose file this derive can put on another work: one
/// that was an issue or has a file of `no_volume`, one with no volume where the row's
/// file is of `numbered` ([`numbered`]) or its series holds an issue, and a chapter
/// entry, or a work left with no edition ([`stops_being_one`]), where it is of
/// `no_volume`. Not one whose every such row is on the file its work alone is of,
/// as an issue's is on any later derive: the `AND NOT` that says so only saves
/// reads, as those rows would be followed onto the file they are on.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn read_by_someone(
    conn: &Connection,
    (no_volume, numbered): (&NoVolume, &BTreeSet<String>),
) -> Result<BTreeSet<i64>, String> {
    if no_volume.paths.is_empty() && numbered.is_empty() && !any_was_one(conn)? {
        return Ok(BTreeSet::new());
    }
    let failed = |e: String| format!("reading the issues readers are in: {e}");
    let paths = serde_json::to_string(&no_volume.paths).map_err(|e| failed(e.to_string()))?;
    let digests = serde_json::to_string(&no_volume.digests).map_err(|e| failed(e.to_string()))?;
    let numbered = serde_json::to_string(numbered).map_err(|e| failed(e.to_string()))?;
    conn.prepare(
        "WITH issue_path AS MATERIALIZED (SELECT value AS path FROM json_each(?1)),
              numbered_path AS MATERIALIZED (SELECT value AS path FROM json_each(?2)),
              issue_file AS MATERIALIZED (SELECT value AS sha256 FROM json_each(?3)),
              of_issues AS MATERIALIZED (SELECT DISTINCT series_id FROM work
                                          WHERE issue_label IS NOT NULL AND series_id IS NOT NULL),
              held AS (SELECT work_id, edition, at_sha256 FROM progress
                       UNION SELECT work_id, edition, at_sha256 FROM note)
         SELECT DISTINCT w.id FROM held r JOIN work w ON w.id = r.work_id
          WHERE (w.chapter_entry = 1
                 AND EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                              WHERE e.work_id = w.id AND e.key = r.edition
                                AND m.path IN (SELECT path FROM issue_path)
                                AND (m.sha256 = r.at_sha256
                                     OR NOT EXISTS (SELECT 1 FROM member own
                                                     WHERE own.edition_id = e.id
                                                       AND own.sha256 = r.at_sha256))))
             OR (w.chapter_entry = 0 AND w.between_volume IS NULL
            AND (w.issue_label IS NOT NULL OR w.issue_put_away IS NOT NULL
                 OR EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                             WHERE e.work_id = w.id
                               AND (m.path IN (SELECT path FROM issue_path)
                                    OR m.sha256 IN (SELECT sha256 FROM issue_file)))
                 OR EXISTS (SELECT 1 FROM edition e JOIN spare s ON s.edition_id = e.id
                             WHERE e.work_id = w.id AND s.path IN (SELECT path FROM issue_path))
                 OR (w.volume IS NULL
                     AND EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                                  WHERE e.work_id = w.id AND e.key = r.edition
                                    AND (m.path IN (SELECT path FROM numbered_path)
                                         OR w.series_id IN (SELECT series_id FROM of_issues))))
                 OR (NOT EXISTS (SELECT 1 FROM edition WHERE work_id = w.id)
                     AND r.at_sha256 IN (SELECT sha256 FROM member
                                          WHERE path IN (SELECT path FROM issue_path)
                                         UNION ALL
                                         SELECT sha256 FROM spare
                                          WHERE path IN (SELECT path FROM issue_path))))
            AND NOT (w.volume IS NULL
                     AND EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                                  WHERE e.work_id = w.id AND e.key = r.edition
                                    AND e.copy_of IS NULL
                                    AND m.path IN (SELECT path FROM issue_path)
                                    AND (r.at_sha256 IS NULL OR r.at_sha256 = m.sha256))))",
    )
    .and_then(|mut statement| {
        statement
            .query_map([paths, numbered, digests], |row| row.get(0))?
            .collect()
    })
    .map_err(|e| failed(e.to_string()))
}

/// A work as [`super::held_work`] answers it: its id, hub and content key.
type Named = (i64, String, String);

/// What of the works no group wrote must not stand, for [`super::retire`].
#[derive(Default)]
pub(super) struct Emptied {
    /// Each work the folds left that must stand with no edition, for what it holds, with
    /// whether it was an issue, or another book of a run, whose edition [`put_away`]
    /// keeps.
    pub(super) works: BTreeMap<i64, bool>,
    /// Each other edition that must not, by its id, with its work and whether
    /// [`put_away`] keeps it.
    pub(super) editions: BTreeMap<i64, (i64, bool)>,
    /// Each edition whose file is an issue, and whose values [`carry_by_hand`] took as
    /// far as it could.
    carried: BTreeSet<i64>,
    /// Each it could take nothing of, which stands beside the issue its file is, with why.
    pub(super) standing: BTreeMap<i64, String>,
    /// The works whose documents say less or more than before the carry.
    pub(super) owe_documents: BTreeSet<i64>,
}

/// The files that stopped being issues, or other books of a run, on a derive.
pub(super) struct Stopped<'a> {
    /// [`numbered`]'s answer.
    pub(super) numbered: &'a BTreeSet<String>,
    /// [`series_of_issues`]'s answer.
    pub(super) series: &'a BTreeSet<i64>,
}

/// The series holding an issue as the store has them. Read before the writes: with
/// its last numbered issue gone or numbered no more, a run has none, and only this
/// says that its other books were of one.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn series_of_issues(conn: &Connection) -> Result<BTreeSet<i64>, String> {
    conn.prepare(
        "SELECT DISTINCT series_id FROM work
          WHERE issue_label IS NOT NULL AND series_id IS NOT NULL",
    )
    .and_then(|mut statement| statement.query_map([], |row| row.get(0))?.collect())
    .map_err(|e| format!("reading the series that hold issues: {e}"))
}

/// Whether `from_work` was an issue, or another book of a run, and `into_work`,
/// which this derive wrote its file on, is none: a volume with that file as a copy,
/// or a chapter entry. The book it opens can be another, so what a person put on
/// the issue is not that book's. Only an issue's row says that it was one; any
/// other book had no volume, and its file is of [`Stopped::numbered`], or its series
/// of [`Stopped::series`] and the volume shows another file.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn stops_being_one(
    conn: &Connection,
    from_work: i64,
    into_work: i64,
    stopped: &Stopped,
) -> Result<bool, String> {
    let failed = |e| format!("reading whether work {from_work} was an issue: {e}");
    let (was_one, had_no_volume, is_numbered, only_aside, series): (
        bool,
        bool,
        bool,
        bool,
        Option<i64>,
    ) = conn
        .query_row(
            "WITH file AS (SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                            WHERE e.work_id = ?1)
             SELECT f.issue_label IS NOT NULL AND i.issue_label IS NULL,
                    f.volume IS NULL AND f.chapter_entry = 0 AND f.between_volume IS NULL,
                    i.volume IS NOT NULL OR i.chapter_entry = 1,
                    NOT EXISTS (SELECT 1 FROM member m JOIN edition e ON e.id = m.edition_id
                                 WHERE e.work_id = ?2 AND e.copy_of IS NULL
                                   AND m.path IN file),
                    f.series_id
               FROM work f, work i WHERE f.id = ?1 AND i.id = ?2",
            [from_work, into_work],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            },
        )
        .map_err(failed)?;
    if was_one || !(had_no_volume && is_numbered) {
        return Ok(was_one);
    }
    if only_aside && series.is_some_and(|series| stopped.series.contains(&series)) {
        return Ok(true);
    }
    let files: Vec<String> = conn
        .prepare_cached(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1",
        )
        .and_then(|mut statement| {
            statement
                .query_map([from_work], |row| row.get(0))?
                .collect()
        })
        .map_err(failed)?;
    Ok(files.iter().any(|path| stopped.numbered.contains(path)))
}

/// Add to `emptied` what this derive did not write and must not leave: each file is on
/// another work now, at its path or, where that is gone, by its bytes, so it would list
/// a book beside the one its file is in. That is an edition of a work that was an issue
/// or another book of a run, which [`put_away`] keeps; one of a volume or an entry whose
/// last files are issues now, any others gone; and one beside an issue whose files are
/// on any other work.
///
/// Nothing where neither the store nor this derive reads an issue.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn filed_elsewhere(
    conn: &Connection,
    (written, written_editions): (&BTreeSet<i64>, &BTreeSet<(i64, String)>),
    wrote: &Wrote,
    stopped: &Stopped,
    emptied: &mut Emptied,
    report: &mut DeriveReport,
) -> Result<(), String> {
    if wrote.issue_paths.is_empty() && stopped.series.is_empty() && !any_was_one(conn)? {
        return Ok(());
    }
    let failed = |e| format!("reading the issues whose files are on other works: {e}");
    let mut files = conn
        .prepare(
            "SELECT w.id, e.key, e.id, m.path, m.sha256, m.root_id,
                    w.volume IS NULL AND w.chapter_entry = 0, w.issue_label IS NOT NULL,
                    w.series_id
               FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE w.between_volume IS NULL",
        )
        .map_err(failed)?;
    let mut rows = files.query([]).map_err(failed)?;
    let mut scanned = Scanned::new(conn)?;
    let mut elsewhere: BTreeMap<i64, Elsewhere> = BTreeMap::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let on = (row.get(0).map_err(failed)?, row.get(1).map_err(failed)?);
        if written_editions.contains(&on) {
            continue;
        }
        let (work, key) = on;
        let edition: i64 = row.get(2).map_err(failed)?;
        let path: String = row.get(3).map_err(failed)?;
        let sha256: String = row.get(4).map_err(failed)?;
        let root: Option<i64> = row.get(5).map_err(failed)?;
        let has_no_volume: bool = row.get(6).map_err(failed)?;
        let was_one: bool = row.get(7).map_err(failed)?;
        let series: Option<i64> = row.get(8).map_err(failed)?;
        let left_whole = has_no_volume && !written.contains(&work);
        let is_one = wrote.issues.contains(&work);
        let another = |at: Option<&i64>| at.is_some_and(|at| *at != work);
        let of_a_run = was_one
            || stopped.numbered.contains(&path)
            || series.is_some_and(|series| stopped.series.contains(&series));
        let (accounted, on_another) = match root {
            None => (false, false),
            Some(root) if !left_whole => {
                let at_its_path = another(wrote.issue_paths.get(&path));
                let gone = !at_its_path && scanned.gone(root, &path)?;
                let moved = gone
                    && (another(wrote.issue_files.get(&sha256))
                        || (is_one && another(wrote.no_issues.get(&sha256))));
                (at_its_path || gone, at_its_path || moved)
            }
            Some(_) if !of_a_run => (false, false),
            Some(_) if wrote.filed(&path).is_some() => (true, true),
            Some(root) => {
                let moved = wrote.no_issues.contains_key(&sha256) && scanned.gone(root, &path)?;
                (moved, moved)
            }
        };
        let so_far = elsewhere.entry(edition).or_insert(Elsewhere {
            work,
            key,
            left_whole,
            every: true,
            any: false,
        });
        so_far.every &= accounted;
        so_far.any |= on_another;
    }
    for (edition, on) in (elsewhere.into_iter()).filter(|(_, on)| on.every && on.any) {
        if on.left_whole
            && (holds_hand_work(conn, on.work, Some((edition, &on.key)), false)?
                || !set_on_the_work(conn, on.work)?.is_empty())
        {
            report.unfolded_works += 1;
            report.unfoldable.push(format!(
                "work {} is no book any more, as its file is on another work; what a person set \
                 on it waits there until its file is an issue again",
                on.work
            ));
        }
        // A volume's stands for what a person set on it, as when a rule parts it, but for
        // what is on its issue now.
        if on.left_whole
            || emptied.carried.contains(&edition)
            || !holds_hand_work(conn, on.work, Some((edition, &on.key)), false)?
        {
            emptied.editions.insert(edition, (on.work, on.left_whole));
        }
    }
    Ok(())
}

/// Where [`filed_elsewhere`] finds the files of an edition no group wrote.
struct Elsewhere {
    work: i64,
    key: String,
    /// Whether its work had no volume and this derive wrote nothing on it.
    left_whole: bool,
    /// Whether each is on another work or, of any other edition, gone.
    every: bool,
    /// Whether one is on another work.
    any: bool,
}

/// Whether work `work_id` holds a reader's place, note or direction, or anything else a
/// person set on it, on its edition or on one put away ([`put_away`]).
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn holds_a_persons(conn: &Connection, work_id: i64) -> Result<bool, String> {
    let set = conn
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM progress WHERE work_id = ?1)
             OR EXISTS (SELECT 1 FROM note WHERE work_id = ?1)
             OR EXISTS (SELECT 1 FROM reading_direction_work WHERE target_id = ?1)
             OR EXISTS (SELECT 1 FROM work_tag WHERE work_id = ?1)
             OR EXISTS (SELECT 1 FROM collection_item WHERE work_id = ?1)
             OR EXISTS (SELECT 1 FROM work WHERE id = ?1
                         AND (title_hand IS NOT NULL OR volume_hand IS NOT NULL
                              OR series_id_hand IS NOT NULL OR custom_cover_sha256 IS NOT NULL))
             OR EXISTS (SELECT 1 FROM work, json_each(work.issue_put_away) e
                         WHERE work.id = ?1 AND e.value ->> 'by_hand')",
            [work_id],
            |row| row.get(0),
        )
        .map_err(|e| format!("reading what a person set on work {work_id}: {e}"))?;
    Ok(set || holds_hand_work(conn, work_id, None, false)?)
}

/// Keep edition `edition` of `work` in the work's own row, with its files and what a
/// person set on it, for [`put_back`]. Before [`super::retire`] deletes it: the work
/// then has no edition, so nothing lists it, and its file is on another.
///
/// # Errors
///
/// If the store refuses the write.
pub(super) fn put_away(conn: &Connection, work: i64, edition: i64) -> Result<(), String> {
    conn.execute(
        &format!(
            "UPDATE work SET issue_put_away = json_insert(
                    coalesce(issue_put_away, '[]'), '$[#]',
                    json((SELECT json_object(
                        'key', e.key, 'label', e.label, 'label_hand', e.label_hand,
                        'label_derived', e.label_derived, 'language', e.language,
                        'language_hand', e.language_hand, 'kind', e.kind, 'kind_hand', e.kind_hand,
                        'cover', e.custom_cover_sha256,
                        'by_hand', json(iif({HAND_ON_EDITION}, 'true', 'false')),
                        'credits', json((SELECT json_group_array(json_array(person_id, role)
                                                                 ORDER BY id)
                                           FROM credit WHERE edition_id = e.id)),
                        'credit_pages', json((SELECT json_group_array(page) FROM page_flag
                                               WHERE edition_id = e.id AND kind = 'credit')),
                        'members', json((SELECT json_group_array(json_object(
                                                'ordinal', ordinal, 'path', path,
                                                'sha256', sha256, 'pages', pages,
                                                'chapter', chapter_declared,
                                                'chapter_source', chapter_source,
                                                'root', root_id))
                                           FROM member WHERE edition_id = e.id)))
                       FROM edition e WHERE e.id = ?2)))
              WHERE id = ?1"
        ),
        [work, edition],
    )
    .map(|_| ())
    .map_err(|e| format!("putting away edition {edition} of work {work}: {e}"))
}

/// Leave `work`'s content key to `to`, which has its file from here on: an issue that was
/// put away ([`Left::taking_back`]), or a volume an issue waits behind
/// ([`waits_behind`]). A volume holds the file until [`left_its_key`] says to empty it,
/// and what a person set on it until [`carry_by_hand`]. Its document goes, as `to` is to
/// have its address: read there, it would number an issue as the volume, or name a volume
/// as the issue.
///
/// # Errors
///
/// If the store refuses the write.
pub(super) fn leave_its_key(
    conn: &Connection,
    work: i64,
    to: i64,
    documents: Documents,
) -> Result<(), String> {
    if crate::migrate::absorbed(conn, work, crate::migrate::LIBRARY)? {
        crate::migrate::record_absorbed(conn, to, crate::migrate::LIBRARY, true)?;
        if documents == Documents::Reconcile {
            crate::hand::withdraw(conn, work, to)?;
        }
    }
    conn.execute(
        "UPDATE work SET content_key = 'left:' || id WHERE id = ?1",
        [work],
    )
    .map(|_| ())
    .map_err(|e| format!("leaving the key of work {work} to work {to}: {e}"))
}

/// An edition no group wrote, as [`carry_by_hand`] weighs it.
struct Behind {
    id: i64,
    key: String,
    /// The digest of each file it showed, in order.
    files: Vec<String>,
    /// The edition of each issue one of its files is now, and of each other book once
    /// [`Behind::beside_an_issue`] counts those.
    on: BTreeSet<(i64, String)>,
    /// Whether each of its files is on an edition of `on` or gone.
    every: bool,
    /// The same with the editions of books that are no issue, for a copy shown apart, which
    /// [`super::retire`] deletes once its file is written elsewhere. A volume's own stands
    /// with what is set on it.
    books: Option<(BTreeSet<(i64, String)>, bool)>,
}

impl Behind {
    /// Count the books that are no issue, as an issue left this edition's work: that is
    /// what moved a copy that stayed a volume, or an annual alone in its directory.
    fn beside_an_issue(&mut self) {
        if let Some((on, every)) = self.books.take() {
            (self.on, self.every) = (on, every);
        }
    }
}

/// Move what a person set on each edition this derive did not write, whose files are one
/// issue now, or one other book beside a work an issue left, onto the edition they are in
/// where that has none, and what they set on a work left with no edition onto the one work
/// they are in: the edition is to go. Not a volume's number or the series an admin filed
/// it in, which say nothing of an issue. What does not go is named in the report.
///
/// One stands with it whose files are of several books, that something names by its key
/// ([`tied_to_its_key`]), or whose issue has a document that did not read. So does all of
/// a work no group wrote, whose hub would go else.
///
/// # Errors
///
/// If the store refuses a read or a write.
pub(super) fn carry_by_hand(
    conn: &Connection,
    (written, written_editions): (&BTreeSet<i64>, &BTreeSet<(i64, String)>),
    wrote: &Wrote,
    unread: &BTreeMap<i64, String>,
    documents: Documents,
    report: &mut DeriveReport,
) -> Result<Emptied, String> {
    let mut emptied = Emptied::default();
    if wrote.issue_paths.is_empty() {
        return Ok(emptied);
    }
    let mut scanned = Scanned::new(conn)?;
    let mut works: BTreeMap<i64, Vec<Behind>> = BTreeMap::new();
    for (work, key) in stored_editions(conn)? {
        if !written_editions.contains(&(work, key.clone())) {
            let behind = behind(conn, wrote, &mut scanned, work, key)?;
            works.entry(work).or_default().push(behind);
        }
    }
    for (work, mut editions) in works {
        let whole = !written.contains(&work);
        let an_issue_left =
            wrote.issues.contains(&work) || editions.iter().any(|edition| !edition.on.is_empty());
        if !an_issue_left || (whole && !of_a_volume_or_entry(conn, work)?) {
            continue;
        }
        editions.iter_mut().for_each(Behind::beside_an_issue);
        let mut stands = BTreeMap::new();
        for edition in &editions {
            if let Some(why) = why_it_stands(conn, work, edition, unread)? {
                stands.insert(edition.id, why);
            }
        }
        if let (true, Some(why)) = (whole, stands.values().next().cloned()) {
            for edition in &editions {
                stands.entry(edition.id).or_insert_with(|| why.clone());
            }
        }
        // Each of its files is an issue or gone, so nothing lists the work after this.
        let emptied_whole =
            whole && stands.is_empty() && editions.iter().all(|edition| edition.every);
        let moves: Vec<(&Behind, &(i64, String))> = (editions.iter())
            .filter(|edition| edition.every && !stands.contains_key(&edition.id))
            .filter_map(|edition| Some((edition, edition.on.first()?)))
            .collect();
        emptied.standing.extend(stands);
        if moves.is_empty() {
            continue;
        }
        let tx = crate::Nested::open(conn, "carry_by_hand")
            .map_err(|e| format!("starting to carry what is set on work {work}: {e}"))?;
        let mut left = Vec::new();
        let mut onto = BTreeSet::new();
        for (edition, target) in moves {
            onto.extend(edition.on.iter().map(|(issue, _)| *issue));
            if holds_hand_work(&tx, work, Some((edition.id, &edition.key)), false)? {
                let stays = carry_edition(&tx, edition, target)?;
                emptied.owe_documents.insert(target.0);
                emptied.carried.insert(edition.id);
                if !stays.is_empty() {
                    report.unmoved_editions += 1;
                    report.unfoldable.push(format!(
                        "edition `{}` of work {work} went, as its file is work {} now, and \
                         what a person set on it did not all go there: {}",
                        edition.key,
                        target.0,
                        stays.join(", ")
                    ));
                }
            }
        }
        if emptied_whole {
            let one = onto.first().copied().filter(|_| onto.len() == 1);
            if let Some(into) = one
                && carry_work(&tx, work, into)?
            {
                emptied.owe_documents.insert(into);
            }
            left = set_on_the_work(&tx, work)?;
        }
        if !left.is_empty() {
            let onto: Vec<String> = onto.iter().map(ToString::to_string).collect();
            report.unfolded_works += 1;
            report.unfoldable.push(format!(
                "work {work} is no book any more, as its file is work {} now, and what a \
                 person set on it did not all go there: {}",
                onto.join(", "),
                left.join(", ")
            ));
        }
        let had_a_document = crate::migrate::absorbed(&tx, work, crate::migrate::LIBRARY)?;
        if had_a_document {
            for into in onto
                .iter()
                .filter(|into| emptied.owe_documents.contains(into))
            {
                crate::migrate::record_absorbed(&tx, *into, crate::migrate::LIBRARY, true)?;
            }
        }
        tx.commit()
            .map_err(|e| format!("committing what is carried off work {work}: {e}"))?;
        if had_a_document && !whole && !unread.contains_key(&work) {
            emptied.owe_documents.insert(work);
        } else if had_a_document && emptied_whole && documents == Documents::Reconcile {
            crate::hand::withdraw(conn, work, work)?;
        }
    }
    Ok(emptied)
}

/// Whether `work` is a volume or a chapter entry. Any other book no group wrote is kept by
/// [`put_away`], with what is set on it.
fn of_a_volume_or_entry(conn: &Connection, work: i64) -> Result<bool, String> {
    conn.query_row(
        "SELECT between_volume IS NULL AND (volume IS NOT NULL OR chapter_entry = 1)
           FROM work WHERE id = ?1",
        [work],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading what kind of book work {work} is: {e}"))
}

/// Edition `key` of `work` and where its files are. A file's issue is the one of its path,
/// or of its bytes where the path has other bytes now or is gone. Another book is the one
/// of its path, or of its bytes where that is gone.
fn behind(
    conn: &Connection,
    wrote: &Wrote,
    scanned: &mut Scanned,
    work: i64,
    key: String,
) -> Result<Behind, String> {
    let failed = |e| format!("reading the files of edition `{key}` of work {work}: {e}");
    let (id, a_copy): (i64, bool) = conn
        .query_row(
            "SELECT id, copy_of IS NOT NULL FROM edition WHERE work_id = ?1 AND key = ?2",
            params![work, key],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(failed)?;
    let members: Vec<(String, String, Option<i64>)> = conn
        .prepare_cached(
            "SELECT path, sha256, root_id FROM member WHERE edition_id = ?1 ORDER BY ordinal",
        )
        .and_then(|mut statement| {
            statement
                .query_map([id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
                .collect()
        })
        .map_err(failed)?;
    let (mut on, mut beside) = (BTreeSet::new(), BTreeSet::new());
    let (mut every, mut every_with_books) = (!members.is_empty(), !members.is_empty());
    for (path, sha256, root) in &members {
        let at_its_path = wrote.issue_paths.get(path).and_then(|_| wrote.filed(path));
        let by_its_bytes = match (at_its_path, wrote.issue_files.get(sha256)) {
            (Some((issue, _)), Some(other)) if issue == other => None,
            (_, Some(issue)) => shown_on(conn, wrote, *issue, sha256)?,
            _ => None,
        };
        let same_bytes = match (at_its_path, &by_its_bytes) {
            (Some((issue, _)), Some(_)) => shown_at(conn, *issue, path, sha256)?,
            _ => false,
        };
        let issue = by_its_bytes
            .filter(|_| !same_bytes)
            .or_else(|| at_its_path.cloned())
            .filter(|(issue, _)| *issue != work && root.is_some());
        let gone = match root {
            Some(root) if issue.is_none() => scanned.gone(*root, path)?,
            _ => false,
        };
        let book = match (wrote.filed(path), wrote.no_issues.get(sha256)) {
            _ if issue.is_some() || root.is_none() || wrote.issue_paths.contains_key(path) => None,
            (Some(at), _) => Some(at.clone()),
            (None, Some(book)) if gone => shown_on(conn, wrote, *book, sha256)?,
            _ => None,
        };
        every &= issue.is_some() || gone;
        every_with_books &= issue.is_some() || book.is_some() || gone;
        beside.extend(book);
        on.extend(issue);
    }
    beside.extend(on.iter().cloned());
    Ok(Behind {
        id,
        files: members.into_iter().map(|(_, sha256, _)| sha256).collect(),
        key,
        on,
        every,
        books: a_copy.then_some((beside, every_with_books)),
    })
}

/// The edition of `issue` this derive wrote `sha256` in.
fn shown_on(
    conn: &Connection,
    wrote: &Wrote,
    issue: i64,
    sha256: &str,
) -> Result<Option<(i64, String)>, String> {
    let paths: Vec<String> = conn
        .prepare_cached(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND m.sha256 = ?2 ORDER BY m.path",
        )
        .and_then(|mut statement| {
            statement
                .query_map(params![issue, sha256], |row| row.get(0))?
                .collect()
        })
        .map_err(|e| format!("reading where work {issue} shows a file: {e}"))?;
    Ok(paths.iter().find_map(|path| wrote.filed(path)).cloned())
}

/// Whether `issue` has `sha256` at `path`, shown or aside.
fn shown_at(conn: &Connection, issue: i64, path: &str, sha256: &str) -> Result<bool, String> {
    conn.prepare_cached(
        "SELECT EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                         WHERE e.work_id = ?1 AND m.path = ?2 AND m.sha256 = ?3)
             OR EXISTS (SELECT 1 FROM edition e JOIN spare s ON s.edition_id = e.id
                         WHERE e.work_id = ?1 AND s.path = ?2 AND s.sha256 = ?3)",
    )
    .and_then(|mut statement| statement.query_row(params![issue, path, sha256], |row| row.get(0)))
    .map_err(|e| format!("reading what work {issue} has at `{path}`: {e}"))
}

/// Why `edition`, a file of which is an issue now, stands with what is set on it, or
/// `None` where it can go ([`carry_by_hand`]).
fn why_it_stands(
    conn: &Connection,
    work: i64,
    edition: &Behind,
    unread: &BTreeMap<i64, String>,
) -> Result<Option<String>, String> {
    let Some((issue, _)) = edition.on.first() else {
        return Ok(None);
    };
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [work], |row| {
            row.get(0)
        })
        .map_err(|e| format!("reading the hub of work {work}: {e}"))?;
    let is_hub = hub == edition.key;
    let why = if tied_to_its_key(conn, work, Some(&edition.key), is_hub)? {
        "pages labelled, blocks pinned, an alignment made by hand or a `taiyaku.json` name it"
            .to_owned()
    } else if !holds_hand_work(conn, work, Some((edition.id, &edition.key)), false)? {
        return Ok(None);
    } else if edition.on.len() > 1 || !edition.every {
        "a person set something on it, and its files are of several books".to_owned()
    } else if let Some(why) = unread.get(issue) {
        format!(
            "the hand document of work {issue} did not read on this pass ({why}); fix the \
             file and scan again"
        )
    } else {
        return Ok(None);
    };
    Ok(Some(format!(
        "edition `{}` of work {work} was left as it is though its file is work {issue} now, \
         as {why}; nothing was moved and nothing was deleted",
        edition.key
    )))
}

/// Move what a person set on `from` onto edition `into` where that has none, and answer
/// what stays: a value `into` has another of, and a mark on a page of other bytes.
fn carry_edition(
    conn: &Connection,
    from: &Behind,
    (work, key): &(i64, String),
) -> Result<Vec<String>, String> {
    let failed = |e| format!("carrying what is set on edition {} to {work}: {e}", from.id);
    let into: i64 = conn
        .query_row(
            "SELECT id FROM edition WHERE work_id = ?1 AND key = ?2",
            params![work, key],
            |row| row.get(0),
        )
        .map_err(failed)?;
    let mut stays = Vec::new();
    for (name, column, shown) in [
        ("label", "label_hand", Some("label")),
        ("language", "language_hand", Some("language")),
        ("kind", "kind_hand", Some("kind")),
        ("cover", "custom_cover_sha256", None),
    ] {
        let read = |edition: i64| -> Result<Option<String>, String> {
            let sql = format!("SELECT {column} FROM edition WHERE id = ?1");
            conn.query_row(&sql, [edition], |row| row.get(0))
                .map_err(failed)
        };
        let Some(value) = read(from.id)? else {
            continue;
        };
        match read(into)? {
            Some(own) if own != value => {
                stays.push(format!("{name} `{value}` against its own `{own}`"));
                continue;
            }
            Some(_) => {}
            None => {
                let shown = shown.map_or_else(String::new, |shown| format!(", {shown} = ?1"));
                let sql = format!("UPDATE edition SET {column} = ?1{shown} WHERE id = ?2");
                conn.execute(&sql, params![value, into]).map_err(failed)?;
            }
        }
        let restored = shown.map_or("", |shown| match shown {
            "label" => ", label = coalesce(label_derived, label)",
            "language" => ", language = NULL",
            _ => ", kind = NULL",
        });
        let sql = format!("UPDATE edition SET {column} = NULL{restored} WHERE id = ?1");
        conn.execute(&sql, [from.id]).map_err(failed)?;
    }
    for statement in [
        "UPDATE credit SET edition_id = ?2
          WHERE edition_id = ?1
            AND NOT EXISTS (SELECT 1 FROM credit own
                             WHERE own.edition_id = ?2 AND own.person_id = credit.person_id
                               AND own.role = credit.role)",
        "DELETE FROM credit WHERE edition_id = ?1 AND ?2 = ?2",
        "UPDATE member SET chapter_declared = theirs.chapter_declared,
                chapter_source = theirs.chapter_source
           FROM member theirs
          WHERE theirs.edition_id = ?1 AND member.edition_id = ?2
            AND theirs.sha256 = member.sha256
            AND theirs.chapter_declared IS NOT NULL AND theirs.chapter_source IS NOT 'filename'
            AND (member.chapter_declared IS NULL OR member.chapter_source IS 'filename')",
        "UPDATE member SET chapter_declared = NULL, chapter_source = NULL
          WHERE edition_id = ?1
            AND EXISTS (SELECT 1 FROM member own
                         WHERE own.edition_id = ?2 AND own.sha256 = member.sha256
                           AND own.chapter_declared = member.chapter_declared)",
    ] {
        conn.execute(statement, [from.id, into]).map_err(failed)?;
    }
    let files: Vec<String> = conn
        .prepare("SELECT sha256 FROM member WHERE edition_id = ?1 ORDER BY ordinal")
        .and_then(|mut statement| statement.query_map([into], |row| row.get(0))?.collect())
        .map_err(failed)?;
    if files == from.files {
        for statement in [
            "INSERT OR IGNORE INTO page_flag (edition_id, kind, page)
             SELECT ?2, kind, page FROM page_flag WHERE edition_id = ?1 AND kind = 'credit'",
            "DELETE FROM page_flag WHERE edition_id = ?1 AND kind = 'credit' AND ?2 = ?2",
        ] {
            conn.execute(statement, [from.id, into]).map_err(failed)?;
        }
    }
    let (pages, chapters): (i64, i64) = conn
        .query_row(
            "SELECT (SELECT count(*) FROM page_flag WHERE edition_id = ?1 AND kind = 'credit'),
                    (SELECT count(*) FROM member WHERE edition_id = ?1
                        AND chapter_declared IS NOT NULL AND chapter_source IS NOT 'filename')",
            [from.id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(failed)?;
    if pages > 0 {
        stays.push(format!("{pages} credit page(s), marked on another file"));
    }
    if chapters > 0 {
        stays.push(format!("{chapters} chapter number(s), set on another file"));
    }
    Ok(stays)
}

/// Move the title, the tags, the cover and each reader's direction set on `from` onto
/// `into` where it has none, and answer whether the title or a tag went, which
/// `into`'s document says.
fn carry_work(conn: &Connection, from: i64, into: i64) -> Result<bool, String> {
    let failed = |e| format!("carrying what is set on work {from} to {into}: {e}");
    let mut set = crate::fold::hand_values(conn, from)?;
    let own = crate::fold::hand_values(conn, into)?;
    (set.volume, set.series) = (None, None);
    let titled = crate::fold::carry_hand_values(conn, into, &set, &own)?;
    if set.title.is_some() && (titled > 0 || set.title == own.title) {
        conn.execute(
            "UPDATE work SET title_hand = NULL, title = coalesce(title_derived, title)
              WHERE id = ?1",
            [from],
        )
        .map_err(failed)?;
    }
    for statement in [
        "UPDATE work SET custom_cover_sha256 = theirs.custom_cover_sha256 FROM work theirs
          WHERE theirs.id = ?1 AND work.id = ?2 AND work.custom_cover_sha256 IS NULL",
        "UPDATE work SET custom_cover_sha256 = NULL FROM work own
          WHERE work.id = ?1 AND own.id = ?2
            AND own.custom_cover_sha256 IS work.custom_cover_sha256",
        "UPDATE OR IGNORE reading_direction_work SET target_id = ?2 WHERE target_id = ?1",
        "DELETE FROM reading_direction_work WHERE target_id = ?1 AND ?2 = ?2",
    ] {
        conn.execute(statement, [from, into]).map_err(failed)?;
    }
    let tagged = conn
        .execute(
            "UPDATE OR IGNORE work_tag SET work_id = ?2 WHERE work_id = ?1",
            [from, into],
        )
        .map_err(failed)?;
    conn.execute("DELETE FROM work_tag WHERE work_id = ?1", [from])
        .map_err(failed)?;
    Ok(titled + tagged > 0)
}

/// Each value a person set on `work` itself, as the report names it.
fn set_on_the_work(conn: &Connection, work: i64) -> Result<Vec<String>, String> {
    let HandValues {
        title,
        volume,
        series,
    } = crate::fold::hand_values(conn, work)?;
    let (tags, cover, directions): (Option<String>, Option<String>, i64) = conn
        .query_row(
            "SELECT (SELECT group_concat('`' || tag.name || '`', ' ') FROM work_tag
                       JOIN tag ON tag.id = work_tag.tag_id WHERE work_tag.work_id = ?1),
                    custom_cover_sha256,
                    (SELECT count(*) FROM reading_direction_work WHERE target_id = ?1)
               FROM work WHERE id = ?1",
            [work],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .map_err(|e| format!("reading what a person set on work {work}: {e}"))?;
    Ok([
        title.map(|title| format!("title `{title}`")),
        volume.map(|volume| format!("volume {volume}")),
        series.map(|series| format!("series {series}")),
        tags.map(|tags| format!("tags {tags}")),
        cover.map(|cover| format!("cover `{cover}`")),
        (directions > 0).then(|| format!("reading direction of {directions} reader(s)")),
    ]
    .into_iter()
    .flatten()
    .collect())
}

/// Whether `issue`, whose bytes `group` shows, is put away and stays so: `group` is no
/// issue, and `held`, its own work, has the file as a copy already, with its readers.
///
/// # Errors
///
/// If the store refuses the read.
pub(super) fn waits_behind(
    conn: &Connection,
    issue: i64,
    held: i64,
    group: &Group,
) -> Result<bool, String> {
    if group.no_volume || issue == held {
        return Ok(false);
    }
    let failed = |e| format!("reading whether work {issue} waits behind work {held}: {e}");
    let hidden: bool = conn
        .prepare_cached(
            "SELECT issue_put_away IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM edition WHERE work_id = work.id)
               FROM work WHERE id = ?1",
        )
        .and_then(|mut statement| statement.query_row([issue], |row| row.get(0)))
        .map_err(failed)?;
    if !hidden {
        return Ok(false);
    }
    let files: BTreeSet<String> = conn
        .prepare_cached(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1",
        )
        .and_then(|mut statement| statement.query_map([held], |row| row.get(0))?.collect())
        .map_err(failed)?;
    let mut shows = group.editions.values().flatten().flat_map(Candidate::paths);
    Ok(shows.any(|path| files.contains(path)))
}

/// Whether [`leave_its_key`] left `work`'s key to an issue on this derive, or no group
/// has been written on it since.
///
/// # Errors
///
/// If the store refuses the read.
pub(super) fn left_its_key(conn: &Connection, work: i64) -> Result<bool, String> {
    conn.query_row(
        "SELECT content_key = 'left:' || id FROM work WHERE id = ?1",
        [work],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading the key of work {work}: {e}"))
}

/// Give `work` back each edition [`put_away`] kept, as a group is written onto it:
/// that write then finds what it would have, had the edition stood.
///
/// # Errors
///
/// If the store refuses a write.
pub(super) fn put_back(conn: &Connection, work: i64) -> Result<(), String> {
    let failed = |e| format!("giving work {work} back the edition it had as an issue: {e}");
    let kept: bool = conn
        .prepare_cached("SELECT issue_put_away IS NOT NULL FROM work WHERE id = ?1")
        .and_then(|mut statement| statement.query_row([work], |row| row.get(0)))
        .map_err(failed)?;
    if !kept {
        return Ok(());
    }
    for statement in [
        "INSERT INTO edition (work_id, key, label, label_hand, label_derived, language,
                              language_hand, kind, kind_hand, custom_cover_sha256)
         SELECT work.id, e.value ->> 'key', e.value ->> 'label', e.value ->> 'label_hand',
                e.value ->> 'label_derived', e.value ->> 'language', e.value ->> 'language_hand',
                e.value ->> 'kind', e.value ->> 'kind_hand', e.value ->> 'cover'
           FROM work, json_each(work.issue_put_away) e WHERE work.id = ?1",
        "INSERT INTO credit (person_id, role, edition_id)
         SELECT person.id, c.value ->> 1, edition.id
           FROM work, json_each(work.issue_put_away) e, json_each(e.value, '$.credits') c
           JOIN edition ON edition.work_id = work.id AND edition.key = e.value ->> 'key'
           JOIN person ON person.id = c.value ->> 0
          WHERE work.id = ?1 ORDER BY c.key",
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT edition.id, 'credit', p.value
           FROM work, json_each(work.issue_put_away) e, json_each(e.value, '$.credit_pages') p
           JOIN edition ON edition.work_id = work.id AND edition.key = e.value ->> 'key'
          WHERE work.id = ?1",
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, chapter_declared,
                             chapter_source, root_id)
         SELECT edition.id, m.value ->> 'ordinal', m.value ->> 'path', m.value ->> 'sha256',
                m.value ->> 'pages', m.value ->> 'chapter', m.value ->> 'chapter_source', root.id
           FROM work, json_each(work.issue_put_away) e, json_each(e.value, '$.members') m
           JOIN edition ON edition.work_id = work.id AND edition.key = e.value ->> 'key'
           LEFT JOIN root ON root.id = m.value ->> 'root'
          WHERE work.id = ?1",
        "UPDATE work SET issue_put_away = NULL WHERE id = ?1",
    ] {
        conn.execute(statement, [work]).map_err(failed)?;
    }
    Ok(())
}

/// Delete each work that was an issue, or is of `emptied`, and has no edition once
/// nothing of a person's is on it, and answer how many: with none, no book needs it
/// again.
///
/// # Errors
///
/// If the store refuses a read or the delete.
pub(super) fn forget_unheld(conn: &Connection, emptied: &Emptied) -> Result<usize, String> {
    let failed = |e| format!("deleting the issues no book needs again: {e}");
    let works: BTreeSet<i64> = (emptied.works.keys())
        .chain(emptied.editions.values().map(|(work, _)| work))
        .copied()
        .collect();
    let works = serde_json::to_string(&works)
        .map_err(|e| format!("listing the works this derive emptied: {e}"))?;
    let empty: Vec<i64> = conn
        .prepare(
            "SELECT id FROM work
              WHERE (issue_label IS NOT NULL OR issue_put_away IS NOT NULL
                     OR id IN (SELECT value FROM json_each(?1)))
                AND NOT EXISTS (SELECT 1 FROM edition WHERE work_id = work.id)",
        )
        .and_then(|mut statement| statement.query_map([works], |row| row.get(0))?.collect())
        .map_err(failed)?;
    let mut deleted = 0;
    for work in empty {
        if !holds_a_persons(conn, work)? {
            deleted += conn
                .execute("DELETE FROM work WHERE id = ?1", [work])
                .map_err(failed)?;
        }
    }
    Ok(deleted)
}

/// A work's place among its series' issues, as [`settle`] stores it.
#[derive(Debug, Default, PartialEq)]
struct Place {
    track: Option<i64>,
    order: Option<i64>,
    tag: Option<String>,
}

/// A book with no volume in a series with an issue, as [`settle`] orders it.
struct Unplaced {
    id: i64,
    number: Option<IssueNumber>,
    /// Without case, as titles that differ only in it are one.
    title: String,
    /// Where its directory's reading order has it.
    reading: Option<f64>,
    path: String,
}

impl Unplaced {
    fn directory(&self) -> Option<&Path> {
        Path::new(&self.path).parent()
    }

    fn file_name(&self) -> &str {
        let name = Path::new(&self.path).file_name();
        name.and_then(OsStr::to_str).unwrap_or(&self.path)
    }
}

/// Store the order of each of `series`, or of every series, that shows an issue: over
/// its books with no volume, by the series they stand in now, whoever put them there. No
/// other work has an order, nor one that is missing or has no edition, as nothing lists it.
///
/// Every reader of a series' order reads this one, so whatever moves a book between
/// series or gives it a volume outside a derive runs it: see [`settling`]. It writes
/// only the rows that differ, and opens no transaction where none does.
///
/// # Errors
///
/// If the store refuses a read or a write.
pub fn settle(conn: &Connection, series: Option<&BTreeSet<i64>>) -> Result<(), String> {
    // First without the write lock, which would hold up every other writer for this read
    // at the end of each derive with nothing to write.
    if out_of_place(conn, series)?.is_empty() {
        return Ok(());
    }
    let failed = |e| format!("writing the order of the issues: {e}");
    let tx = crate::Nested::open(conn, "settle_issues").map_err(failed)?;
    // Again under the lock: another connection's edit can have landed since, and its book
    // would get the place it had before.
    for (work, place) in out_of_place(&tx, series)? {
        tx.prepare_cached(
            "UPDATE work SET issue_track = ?2, issue_order = ?3, issue_tag = ?4 WHERE id = ?1",
        )
        .and_then(|mut statement| {
            statement.execute(params![work, place.track, place.order, place.tag])
        })
        .map_err(failed)?;
    }
    tx.commit().map_err(failed)
}

/// Each work whose stored place is not the one [`settle`] is to store, with that one.
///
/// # Errors
///
/// If the store refuses the read.
fn out_of_place(
    conn: &Connection,
    series: Option<&BTreeSet<i64>>,
) -> Result<Vec<(i64, Place)>, String> {
    let failed = |e| format!("reading the issues to order: {e}");
    let asked = (series.map(serde_json::to_string).transpose())
        .map_err(|e| format!("listing the series to order: {e}"))?;
    let mut stored: Vec<(i64, Place)> = Vec::new();
    let mut shown: BTreeMap<i64, Vec<Unplaced>> = BTreeMap::new();
    {
        // A work in no series is always asked for: it can have just left one.
        let mut books = conn
            .prepare(
                "SELECT w.id, w.issue_track, w.issue_order, w.issue_tag, w.series_id,
                        w.issue_label, coalesce(w.issue_title, ''), w.issue_reading,
                        CASE WHEN w.volume IS NULL AND w.between_volume IS NULL
                                  AND w.chapter_entry = 0 AND w.missing_since IS NULL
                             THEN (SELECT m.path FROM edition e
                                     JOIN member m ON m.edition_id = e.id
                                    WHERE e.work_id = w.id
                                    ORDER BY e.key = w.hub DESC, e.key, m.ordinal LIMIT 1) END
                   FROM work w
                  WHERE (w.issue_order IS NOT NULL
                         OR w.series_id IN (SELECT series_id FROM work
                                             WHERE issue_label IS NOT NULL))
                    AND (?1 IS NULL OR w.series_id IS NULL
                         OR w.series_id IN (SELECT value FROM json_each(?1)))",
            )
            .map_err(failed)?;
        let mut rows = books.query([asked]).map_err(failed)?;
        while let Some(row) = rows.next().map_err(failed)? {
            let id = row.get(0).map_err(failed)?;
            let had = Place {
                track: row.get(1).map_err(failed)?,
                order: row.get(2).map_err(failed)?,
                tag: row.get(3).map_err(failed)?,
            };
            stored.push((id, had));
            let series: Option<i64> = row.get(4).map_err(failed)?;
            let label: Option<String> = row.get(5).map_err(failed)?;
            let title: String = row.get(6).map_err(failed)?;
            let path: Option<String> = row.get(8).map_err(failed)?;
            if let (Some(series), Some(path)) = (series, path) {
                shown.entry(series).or_default().push(Unplaced {
                    id,
                    number: label.as_deref().and_then(IssueNumber::parse),
                    title: title.to_lowercase(),
                    reading: row.get(7).map_err(failed)?,
                    path,
                });
            }
        }
    }
    let mut places: HashMap<i64, Place> = shown.into_values().flat_map(places).collect();
    Ok((stored.into_iter())
        .filter_map(|(work, had)| {
            let place = places.remove(&work).unwrap_or_default();
            (place != had).then_some((work, place))
        })
        .collect())
}

/// The place of each of `books`, the books of one series with no volume: none where no
/// issue is among them.
///
/// In the reading order of the one directory all the issues are in, where it has one, and
/// the rest after. Otherwise by title, the one of most issues first and the others by
/// name, as annuals follow a run, then by number. A book with neither a place nor a
/// number comes last.
fn places(mut books: Vec<Unplaced>) -> Vec<(i64, Place)> {
    let mut titles: HashMap<String, usize> = HashMap::new();
    let mut directories: BTreeSet<Option<PathBuf>> = BTreeSet::new();
    for issue in books.iter().filter(|book| book.number.is_some()) {
        *titles.entry(issue.title.clone()).or_default() += 1;
        directories.insert(issue.directory().map(Path::to_owned));
    }
    if titles.is_empty() {
        return Vec::new();
    }
    // A place counts within its own directory only.
    let one = directories.pop_first().filter(|_| directories.is_empty());
    for book in &mut books {
        if one.as_ref().map(Option::as_deref) != Some(book.directory()) {
            book.reading = None;
        }
    }
    let in_reading_order = books.iter().any(|book| book.reading.is_some());
    let one_title = titles.len() == 1;
    let mut titles: Vec<(String, usize)> = titles.into_iter().collect();
    titles.sort_by(|(a, _), (b, _)| natural_cmp(a, b).then_with(|| a.cmp(b)));
    // Of two with as many issues, the first by name.
    let main = (0..titles.len()).rev().max_by_key(|&at| titles[at].1);
    titles[..=main.unwrap_or_default()].rotate_right(1);
    let titles: HashMap<String, i64> = titles
        .into_iter()
        .map(|(title, _)| title)
        .zip(0..)
        .collect();
    let mut books: Vec<(Option<i64>, Unplaced)> = (books.into_iter())
        .map(|book| {
            let track = match (book.reading, &book.number) {
                (Some(_), _) => Some(0),
                (None, Some(_)) if in_reading_order => Some(1),
                (None, Some(_)) => titles.get(&book.title).copied(),
                (None, None) => None,
            };
            (track, book)
        })
        .collect();
    books.sort_by(|(a_track, a), (b_track, b)| {
        (a_track.is_none().cmp(&b_track.is_none()))
            .then_with(|| a_track.cmp(b_track))
            .then_with(|| match (a.reading, b.reading) {
                (Some(a), Some(b)) => a.total_cmp(&b),
                _ => Ordering::Equal,
            })
            .then_with(|| natural_cmp(&a.title, &b.title))
            .then_with(|| a.title.cmp(&b.title))
            .then_with(|| a.number.cmp(&b.number))
            .then_with(|| natural_cmp(a.file_name(), b.file_name()))
            // So that the order is the same however the store came by the books.
            .then_with(|| a.path.cmp(&b.path))
            .then_with(|| a.id.cmp(&b.id))
    });
    (1..)
        .zip(books)
        .map(|(order, (track, book))| {
            let number = book.number.filter(|_| one_title);
            let place = Place {
                track,
                order: Some(order),
                tag: number.map(|number| format!("#{}", number.as_str())),
            };
            (book.id, place)
        })
        .collect()
}

/// Make `edit`, which can move `work` to another series or give it a volume, and
/// [`settle`] the series it left and the one it is in, so that both are in order without
/// a scan. All of it lands, or none.
///
/// # Errors
///
/// If `edit` fails, or the store refuses a read or a write.
pub fn settling(
    conn: &Connection,
    work: i64,
    edit: impl FnOnce(&Connection) -> Result<(), String>,
) -> Result<(), String> {
    let stands = |conn: &Connection| -> Result<(Option<i64>, Option<f64>), String> {
        conn.query_row(
            "SELECT series_id, volume FROM work WHERE id = ?1",
            [work],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map(Option::unwrap_or_default)
        .map_err(|e| format!("reading the series of work {work}: {e}"))
    };
    let failed = |e| format!("ordering the series of work {work}: {e}");
    let tx = crate::Nested::open(conn, "settling_an_edit").map_err(failed)?;
    // Under the write lock, which the transaction takes as it opens: another edit could
    // move the work after a read before it, and the series it moved it to would keep its
    // place.
    let stood = stands(&tx)?;
    edit(&tx)?;
    let now = stands(&tx)?;
    // Most edits move nothing, and one of a whole series edits each of its books.
    if now != stood {
        settle(&tx, Some(&(stood.0.into_iter().chain(now.0)).collect()))?;
    }
    tx.commit().map_err(failed)
}

#[cfg(test)]
mod tests;
