//! The copies store: the spares derive writes beside an edition's member, the
//! admin's picks, and each file's page height. Design:
//! `docs/superpowers/specs/2026-11-22-content-matching-copies-design.md`, §1,
//! §3 and §7.
//!
//! A pick and a height are known by digest, so each holds wherever derive
//! files the bytes. A spare is known by its edition and path, as a member is.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;

use rusqlite::Connection;

use crate::Nested;

/// How derive found a spare to be a copy of its edition's shown copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum How {
    /// Its name gives the same series, volume and key.
    Name,
    /// It holds the shown copy's bytes.
    Bytes,
    /// A stored pair scored it as the same pages.
    Content,
}

impl How {
    /// The `spare.how` value.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Name => "name",
            Self::Bytes => "bytes",
            Self::Content => "content",
        }
    }

    fn parse(value: &str) -> Option<Self> {
        [Self::Name, Self::Bytes, Self::Content]
            .into_iter()
            .find(|how| how.as_str() == value)
    }
}

/// The step of §3's order that put an edition's shown copy ahead of the next.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShownBy {
    Pick,
    Height,
    Pages,
    Name,
}

impl ShownBy {
    /// The `edition.shown_by` value.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Pick => "pick",
            Self::Height => "height",
            Self::Pages => "pages",
            Self::Name => "name",
        }
    }

    pub(crate) fn parse(value: &str) -> Option<Self> {
        [Self::Pick, Self::Height, Self::Pages, Self::Name]
            .into_iter()
            .find(|by| by.as_str() == value)
    }
}

/// One spare of an edition, as `spare` holds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpareRow {
    pub sha256: String,
    pub path: String,
    pub pages: u32,
    pub how: How,
    /// The pair that found it, where `how` is [`How::Content`].
    pub pair: Option<i64>,
    /// Its place in pick order among the edition's spares.
    pub ordinal: u32,
}

/// Pick the copy holding `sha256`, by account `by`, and drop the picks on
/// `others`, the other copies of its set, so the set holds one pick. The row
/// for `sha256` is written anew rather than updated, so its id is the
/// highest and it wins over any pick left in its set.
///
/// # Errors
///
/// If the store refuses a write; then none is kept.
pub fn put_pick(
    conn: &Connection,
    sha256: &str,
    by: Option<i64>,
    others: &[String],
) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("picking the copy {sha256}: {e}");
    let tx = Nested::open(conn, "copies_put_pick").map_err(failed)?;
    {
        let mut unpick = tx
            .prepare("DELETE FROM copy_pick WHERE sha256 = ?1")
            .map_err(failed)?;
        for other in others.iter().map(String::as_str).chain([sha256]) {
            unpick.execute([other]).map_err(failed)?;
        }
    }
    tx.execute(
        "INSERT INTO copy_pick (sha256, picked_by) VALUES (?1, ?2)",
        rusqlite::params![sha256, by],
    )
    .map_err(failed)?;
    tx.commit().map_err(failed)
}

/// Drop the pick of `sha256`, so derive picks its set's copy again by the
/// rest of the order. Whether there was one.
///
/// # Errors
///
/// If the store refuses the write.
pub fn drop_pick(conn: &Connection, sha256: &str) -> Result<bool, String> {
    conn.execute("DELETE FROM copy_pick WHERE sha256 = ?1", [sha256])
        .map(|dropped| dropped > 0)
        .map_err(|e| format!("dropping the pick of {sha256}: {e}"))
}

/// Every pick's id, by digest. Of two picks in one set the higher id is the
/// later and wins.
///
/// # Errors
///
/// If the store refuses the read.
pub fn picks(conn: &Connection) -> Result<BTreeMap<String, i64>, String> {
    conn.prepare("SELECT sha256, id FROM copy_pick")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the picks: {e}"))
}

/// Every measured file's page height, by digest: `None` for a file whose
/// page headers read nothing. A digest never measured has no entry.
///
/// # Errors
///
/// If the store refuses the read.
pub fn heights(conn: &Connection) -> Result<HashMap<String, Option<u32>>, String> {
    conn.prepare("SELECT sha256, height FROM page_height")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the page heights: {e}"))
}

/// Store `sha256`'s page height, `None` where no page header read. A digest
/// measured again holds the later height.
///
/// # Errors
///
/// If the store refuses the write.
pub(crate) fn put_height(
    conn: &Connection,
    sha256: &str,
    height: Option<u32>,
) -> Result<(), String> {
    conn.execute(
        "INSERT INTO page_height (sha256, height) VALUES (?1, ?2)
         ON CONFLICT (sha256) DO UPDATE SET height = excluded.height, measured_at = datetime('now')",
        rusqlite::params![sha256, height],
    )
    .map(drop)
    .map_err(|e| format!("storing the page height of {sha256}: {e}"))
}

/// Work `work_id`'s spares, by edition key, each edition's in pick order. An
/// edition with no spare has no entry.
///
/// # Errors
///
/// If the store refuses the read, or a row holds a `how` this build does not
/// know.
pub fn spares_of(
    conn: &Connection,
    work_id: i64,
) -> Result<BTreeMap<String, Vec<SpareRow>>, String> {
    let failed = |e: rusqlite::Error| format!("reading the spares of work {work_id}: {e}");
    let mut stmt = conn
        .prepare(
            "SELECT e.key, s.sha256, s.path, s.pages, s.how, s.pair_id, s.ordinal
               FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE e.work_id = ?1
              ORDER BY s.ordinal, s.path",
        )
        .map_err(failed)?;
    let mut rows = stmt.query([work_id]).map_err(failed)?;
    let mut spares: BTreeMap<String, Vec<SpareRow>> = BTreeMap::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let path: String = row.get(2).map_err(failed)?;
        let how: String = row.get(4).map_err(failed)?;
        let spare = SpareRow {
            sha256: row.get(1).map_err(failed)?,
            pages: row.get(3).map_err(failed)?,
            how: How::parse(&how)
                .ok_or_else(|| format!("the spare {path} has an unknown how {how}"))?,
            pair: row.get(5).map_err(failed)?,
            ordinal: row.get(6).map_err(failed)?,
            path,
        };
        spares
            .entry(row.get(0).map_err(failed)?)
            .or_default()
            .push(spare);
    }
    Ok(spares)
}

/// One file of an edition's copies, as an admin's list of them shows it
/// (spec §8): a file of the copy the edition shows, or a spare.
#[derive(Debug, Clone, PartialEq)]
pub struct CopyCard {
    pub sha256: String,
    pub path: String,
    pub pages: u32,
    /// Its page height, `None` where no derive has measured it or none of
    /// its page headers read.
    pub height: Option<u32>,
    /// A file of the shown copy rather than a spare.
    pub shown: bool,
    /// Whether any file of this copy reads a chapter.
    pub chapter: bool,
    /// On a shown file, the step that showed it; `None` on a spare, and on
    /// an edition no derive has written one for.
    pub shown_by: Option<ShownBy>,
    /// A spare's `spare.how`. A shown file is [`How::Content`] where a
    /// stored pair joined its edition to the work, and [`How::Name`] where
    /// its name filed it there.
    pub how: How,
    /// The stored pair that scored this file, and its score: only a pair
    /// naming the file's digest. Every file a moving edition brings, and the
    /// edition showing one of them, carry the pair that linked the set, which
    /// may name another file; shown on this one, it would read as the score
    /// of pages it never compared, and a Split from its row would split a
    /// pair that never scored it.
    pub pair: Option<(i64, f64)>,
    /// The readable pair placing a chapter by its pages, and its C: a volume
    /// pair on a chapter found by name, or a copy pair when the chapter is
    /// not a shown member of a chapter entry ([`placed_by_pages`]).
    pub placed: Option<(i64, f64)>,
    /// Whether an admin's pick names its digest.
    pub picked: bool,
}

/// Work `work_id`'s copies, by edition key, for each edition holding a
/// spare: the shown copy's files in member order, then the spares in pick
/// order; and, in a work that is no chapter entry, for each edition of no set
/// holding a chapter and no spare, its members in member order, so a chapter
/// its pages placed there carries the pair that did ([`placed_by_pages`]).
/// Any other edition has no entry: it has no copy to choose and no chapter to
/// account for, a set's row ([`sets_of`]) draws each of its copies, or a
/// chapter entry only holds shown chapters.
///
/// # Errors
///
/// If the store refuses the read, or a row holds a `how` or `shown_by` this
/// build does not know.
pub fn copies_of(
    conn: &Connection,
    work_id: i64,
) -> Result<BTreeMap<String, Vec<CopyCard>>, String> {
    let failed = |e: rusqlite::Error| format!("reading the copies of work {work_id}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    // A pair is joined only where it names the file's digest.
    let mut stmt = conn
        .prepare(
            "SELECT e.key, 0 AS spare, m.ordinal, m.path, m.sha256, m.pages,
                    CASE WHEN e.joined_by IS NULL THEN 'name' ELSE 'content' END,
                    e.shown_by, cm.id, cm.v, ph.height,
                    EXISTS (SELECT 1 FROM copy_pick p WHERE p.sha256 = m.sha256)
               FROM edition e
               JOIN member m ON m.edition_id = e.id
               LEFT JOIN content_match cm
                      ON cm.id = e.joined_by AND m.sha256 IN (cm.sha_a, cm.sha_b)
               LEFT JOIN page_height ph ON ph.sha256 = m.sha256
               JOIN work w ON w.id = e.work_id
              WHERE e.work_id = ?1
                AND ((w.chapter_entry = 0
                      AND e.copy_of IS NULL
                      AND NOT EXISTS (SELECT 1 FROM edition c
                                       WHERE c.work_id = e.work_id AND c.copy_of = e.key))
                     OR EXISTS (SELECT 1 FROM spare s WHERE s.edition_id = e.id))
             UNION ALL
             SELECT e.key, 1, s.ordinal, s.path, s.sha256, s.pages, s.how,
                    NULL, cm.id, cm.v, ph.height,
                    EXISTS (SELECT 1 FROM copy_pick p WHERE p.sha256 = s.sha256)
               FROM spare s
               JOIN edition e ON e.id = s.edition_id
               LEFT JOIN content_match cm
                      ON cm.id = s.pair_id AND s.sha256 IN (cm.sha_a, cm.sha_b)
               LEFT JOIN page_height ph ON ph.sha256 = s.sha256
              WHERE e.work_id = ?1
              ORDER BY 1, 2, 3, 4",
        )
        .map_err(failed)?;
    let mut rows = stmt.query([work_id]).map_err(failed)?;
    let mut copies: BTreeMap<String, Vec<CopyCard>> = BTreeMap::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let path: String = row.get(3).map_err(failed)?;
        let how: String = row.get(6).map_err(failed)?;
        let shown_by: Option<String> = row.get(7).map_err(failed)?;
        let pair: Option<i64> = row.get(8).map_err(failed)?;
        let card = CopyCard {
            sha256: row.get(4).map_err(failed)?,
            pages: row.get(5).map_err(failed)?,
            height: row.get(10).map_err(failed)?,
            shown: !row.get::<_, bool>(1).map_err(failed)?,
            chapter: false,
            shown_by: shown_by
                .map(|by| {
                    ShownBy::parse(&by)
                        .ok_or_else(|| format!("the copy {path} is shown by an unknown {by}"))
                })
                .transpose()?,
            how: How::parse(&how)
                .ok_or_else(|| format!("the copy {path} has an unknown how {how}"))?,
            pair: match pair {
                Some(id) => Some((id, row.get(9).map_err(failed)?)),
                None => None,
            },
            placed: None,
            picked: row.get(11).map_err(failed)?,
            path,
        };
        copies
            .entry(row.get(0).map_err(failed)?)
            .or_default()
            .push(card);
    }
    if !copies.is_empty() {
        let chapters = chapters_of(conn, work_id, None)?;
        for (key, listed) in &mut copies {
            if let Some(chapters) = chapters.get(key) {
                for card in listed {
                    card.chapter = chapters.contains(&card.sha256);
                }
            }
        }
        // The read took every edition of no set in a work that is no chapter
        // entry, holding a chapter or not: only `chapters_of` can tell which
        // holds one.
        copies.retain(|_, listed| listed.iter().any(|card| !card.shown || card.chapter));
        placed_by_pages(conn, work_id, &mut copies)?;
    }
    Ok(copies)
}

/// Each chapter card gets the best readable volume pair from a chapter
/// found by name or, failing that, the best readable copy pair from either
/// side. Both require the other file to be a member or spare of this work
/// and a library with matching on to reach both files. A shown chapter in
/// an entry is there by its name even when its pages link it to another copy.
/// Read the current pairs and library settings because a pair can stop
/// qualifying before derive changes which files the work holds.
///
/// # Errors
///
/// If the store refuses a read.
fn placed_by_pages(
    conn: &Connection,
    work_id: i64,
    copies: &mut BTreeMap<String, Vec<CopyCard>>,
) -> Result<(), String> {
    if !copies.values().flatten().any(|card| card.chapter) {
        return Ok(());
    }
    let failed = |e: rusqlite::Error| format!("reading the directories of work {work_id}: {e}");
    let chapter_entry: bool = conn
        .query_row(
            "SELECT chapter_entry FROM work WHERE id = ?1",
            [work_id],
            |row| row.get(0),
        )
        .map_err(failed)?;
    let reach = crate::matches::reach(conn)?;
    // Every file the work holds, by digest, with each library with matching
    // on that reaches one of its directories, and whether any edition shows it
    // as a member.
    let mut libraries: HashMap<String, (BTreeSet<i64>, bool)> = HashMap::new();
    let mut stmt = conn
        .prepare(
            "SELECT m.sha256, mr.root_id, 1 FROM member m
               JOIN edition e ON e.id = m.edition_id
               LEFT JOIN member_root mr ON mr.member_id = m.id
              WHERE e.work_id = ?1
             UNION ALL
             SELECT s.sha256, s.root_id, 0 FROM spare s
               JOIN edition e ON e.id = s.edition_id
              WHERE e.work_id = ?1",
        )
        .map_err(failed)?;
    let mut rows = stmt.query([work_id]).map_err(failed)?;
    while let Some(row) = rows.next().map_err(failed)? {
        let root: Option<i64> = row.get(1).map_err(failed)?;
        let shown: bool = row.get(2).map_err(failed)?;
        let entry = libraries.entry(row.get(0).map_err(failed)?).or_default();
        entry
            .0
            .extend(root.and_then(|root| reach.get(&root)).into_iter().flatten());
        entry.1 |= shown;
    }
    let pairs = crate::chapter_matches::readable(conn)?;
    for card in copies.values_mut().flatten().filter(|card| card.chapter) {
        let Some((own, _)) = libraries.get(&card.sha256) else {
            continue;
        };
        let by_name = card.how == How::Name;
        let by_copy = !chapter_entry || !card.shown;
        card.placed = pairs
            .iter()
            .filter_map(|pair| {
                let is_volume = by_name
                    && pair.new.chapter == card.sha256
                    && crate::chapter_matches::anchors(&pair.new);
                let other = if is_volume {
                    &pair.new.other
                } else if by_copy && crate::chapter_matches::links_copies(&pair.new) {
                    if pair.new.chapter == card.sha256 {
                        &pair.new.other
                    } else if pair.new.other == card.sha256 {
                        &pair.new.chapter
                    } else {
                        return None;
                    }
                } else {
                    return None;
                };
                Some((is_volume, pair, other))
            })
            .filter_map(|(is_volume, pair, other)| {
                let (other_libs, other_shown) = libraries.get(other)?;
                (!own.is_disjoint(other_libs)).then_some((is_volume, pair, other, *other_shown))
            })
            // An anchor explains the placement even if a copy scores higher.
            // Within each kind, an equal C prefers a copy its edition shows,
            // then the smallest other digest, matching placement.
            .max_by(
                |(a_volume, a, a_other, a_shown), (b_volume, b, b_other, b_shown)| {
                    a_volume
                        .cmp(b_volume)
                        .then_with(|| a.new.c.total_cmp(&b.new.c))
                        .then_with(|| a_shown.cmp(b_shown))
                        .then_with(|| b_other.cmp(a_other))
                },
            )
            .map(|(_, pair, _, _)| (pair.id, pair.new.c));
    }
    Ok(())
}

/// Whether a digest held by this edition belongs to a copy holding a chapter.
///
/// # Errors
///
/// If the store refuses the read.
pub fn holds_chapter(
    conn: &Connection,
    work_id: i64,
    key: &str,
    sha256: &str,
) -> Result<bool, String> {
    Ok(chapters_of(conn, work_id, Some(key))?
        .get(key)
        .is_some_and(|digests| digests.contains(sha256)))
}

/// Chapter-copy digests, by edition. The derive's recorded answer outlives
/// both its rules and individual paths. An older row has only the held
/// declaration (for a member) and what the current rules read from its path;
/// a deleted rule without either evidence cannot be recovered.
fn chapters_of(
    conn: &Connection,
    work_id: i64,
    key: Option<&str>,
) -> Result<BTreeMap<String, HashSet<String>>, String> {
    let failed = |e: rusqlite::Error| format!("reading the chapter copies of work {work_id}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let mut stmt = conn
        .prepare(
            "WITH editions AS (
                SELECT e.id, e.key, w.chapter_entry FROM edition e JOIN work w ON w.id = e.work_id
                 WHERE e.work_id = ?1 AND (?2 IS NULL OR e.key = ?2)
             )
             SELECT e.key, m.sha256, m.path, m.root_id, r.path,
                    e.chapter_entry OR m.chapter_declared IS NOT NULL,
                    m.copy_chapter, NULL, 0, m.ordinal, m.id
               FROM editions e JOIN member m ON m.edition_id = e.id
               LEFT JOIN root r ON r.id = m.root_id
             UNION ALL
             SELECT e.key, s.sha256, s.path, s.root_id, r.path, 0,
                    s.copy_chapter, s.pages_before, 1, s.ordinal, s.id
               FROM editions e JOIN spare s ON s.edition_id = e.id
               LEFT JOIN root r ON r.id = s.root_id
              ORDER BY 1, 9, 10, 11",
        )
        .map_err(failed)?;
    let mut rows = stmt
        .query(rusqlite::params![work_id, key])
        .map_err(failed)?;
    let mut rules = None;
    let mut files: BTreeMap<String, Vec<CopyFile>> = BTreeMap::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let recorded: Option<bool> = row.get(6).map_err(failed)?;
        let declared: bool = row.get(5).map_err(failed)?;
        let chapter = match recorded {
            Some(chapter) => chapter,
            None if declared => true,
            None => {
                let rules = match rules {
                    Some(ref engine) => engine,
                    None => rules.insert(crate::rules::Engine::load(conn)?.0),
                };
                let path: String = row.get(2).map_err(failed)?;
                let root_id = row.get(3).map_err(failed)?;
                let directory: Option<String> = row.get(4).map_err(failed)?;
                let rel = directory
                    .as_ref()
                    .and_then(|directory| Path::new(&path).strip_prefix(directory).ok())
                    .and_then(Path::to_str)
                    .unwrap_or(&path);
                rules.reads_chapter(root_id, rel)
            }
        };
        files
            .entry(row.get(0).map_err(failed)?)
            .or_default()
            .push(CopyFile {
                sha256: row.get(1).map_err(failed)?,
                chapter,
                recorded: recorded.is_some(),
                before: row.get(7).map_err(failed)?,
            });
    }
    Ok(files
        .into_iter()
        .map(|(key, files)| (key, chapter_digests(files)))
        .collect())
}

struct CopyFile {
    sha256: String,
    chapter: bool,
    recorded: bool,
    before: Option<u32>,
}

fn chapter_digests(mut files: Vec<CopyFile>) -> HashSet<String> {
    let mut seen = HashSet::new();
    // Members come first, and a spare's primary path comes before its aliases.
    files.retain(|file| seen.insert(file.sha256.clone()));
    files
        .chunk_by(|previous, file| {
            // Only legacy rows need grouping. Members are one shown copy.
            // A surviving spare can skip pages after cleanup; a reset still
            // marks another copy. If a copy's first row is gone too and the
            // surviving offsets increase, an old store cannot tell them apart.
            !previous.recorded
                && !file.recorded
                && match (previous.before, file.before) {
                    (None, None) => true,
                    (Some(previous), Some(next)) => previous < next,
                    _ => false,
                }
        })
        .filter(|copy| copy.iter().any(|file| file.chapter))
        .flatten()
        .map(|file| file.sha256.clone())
        .collect()
}

/// An edition of a set whose copies are each an edition of their own
/// (copies spec §5), as an admin's panel shows it, so the panel can name
/// every edition of the set a Split takes, and offer the plain key from each
/// with what a copy's row tells of it.
#[derive(Debug, Clone, PartialEq)]
pub struct SetCard {
    /// The key the set's best copy keeps: the edition's own on that copy.
    pub key: String,
    /// The digest of the edition's first member, which a pick of its copy
    /// names.
    pub sha256: String,
    /// Whether an admin's pick names one of its members.
    pub picked: bool,
    /// Whether any member of the edition's shown copy reads a chapter.
    pub chapter: bool,
    /// The first member's path.
    pub path: String,
    /// The page height §3 reads for the copy: its largest member's, `None`
    /// where none is measured or no page header read.
    pub height: Option<u32>,
    /// [`How::Content`] where a stored pair joined the edition to the work,
    /// and [`How::Name`] where its name filed it there, as a shown file's.
    pub how: How,
    /// The pair that joined it, and its score, where that pair names one of
    /// its members, as on a copy's row.
    pub pair: Option<(i64, f64)>,
}

/// Work `work_id`'s editions that are a set's copies each shown apart, and
/// the edition keeping that set's key, by key. An edition of no such set has
/// no entry.
///
/// # Errors
///
/// If the store refuses the read, or a row holds a `how` this build does not
/// know.
pub fn sets_of(conn: &Connection, work_id: i64) -> Result<BTreeMap<String, SetCard>, String> {
    let failed = |e: rusqlite::Error| format!("reading the copy editions of work {work_id}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    // An edition with no member shows no copy to pick, so the join to its
    // first member leaves it out.
    let mut stmt = conn
        .prepare(
            "SELECT e.key, COALESCE(e.copy_of, e.key), m.sha256, m.path,
                    (SELECT ph.height FROM member l
                       LEFT JOIN page_height ph ON ph.sha256 = l.sha256
                      WHERE l.edition_id = e.id
                      ORDER BY l.pages DESC, l.ordinal LIMIT 1),
                    CASE WHEN e.joined_by IS NULL THEN 'name' ELSE 'content' END,
                    cm.id, cm.v,
                    EXISTS (SELECT 1 FROM member p JOIN copy_pick c ON c.sha256 = p.sha256
                             WHERE p.edition_id = e.id)
               FROM edition e
               JOIN member m
                 ON m.id = (SELECT f.id FROM member f WHERE f.edition_id = e.id
                             ORDER BY f.ordinal LIMIT 1)
               LEFT JOIN content_match cm
                      ON cm.id = e.joined_by
                     AND EXISTS (SELECT 1 FROM member n WHERE n.edition_id = e.id
                                    AND n.sha256 IN (cm.sha_a, cm.sha_b))
              WHERE e.work_id = ?1
                AND (e.copy_of IS NOT NULL
                     OR EXISTS (SELECT 1 FROM edition c
                                 WHERE c.work_id = e.work_id AND c.copy_of = e.key))",
        )
        .map_err(failed)?;
    let mut rows = stmt.query([work_id]).map_err(failed)?;
    let mut sets = BTreeMap::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let key: String = row.get(0).map_err(failed)?;
        let path: String = row.get(3).map_err(failed)?;
        let how: String = row.get(5).map_err(failed)?;
        let pair: Option<i64> = row.get(6).map_err(failed)?;
        let card = SetCard {
            key: row.get(1).map_err(failed)?,
            sha256: row.get(2).map_err(failed)?,
            picked: row.get(8).map_err(failed)?,
            chapter: false,
            height: row.get(4).map_err(failed)?,
            how: How::parse(&how)
                .ok_or_else(|| format!("the copy edition {path} has an unknown how {how}"))?,
            pair: match pair {
                Some(id) => Some((id, row.get(7).map_err(failed)?)),
                None => None,
            },
            path,
        };
        sets.insert(key, card);
    }
    if !sets.is_empty() {
        let chapters = chapters_of(conn, work_id, None)?;
        for (key, card) in &mut sets {
            card.chapter = chapters
                .get(key)
                .is_some_and(|chapters| chapters.contains(&card.sha256));
        }
    }
    Ok(sets)
}

/// Work `work_id`'s editions whose set a pick orders, each with the digest
/// of the first file of the copy Automatic would show, by key
/// (`edition.automatic`). Every other edition shows that copy already, and
/// has no entry.
///
/// # Errors
///
/// If the store refuses the read.
pub fn automatic_of(conn: &Connection, work_id: i64) -> Result<BTreeMap<String, String>, String> {
    let failed =
        |e: rusqlite::Error| format!("reading the automatic copies of work {work_id}: {e}");
    conn.prepare("SELECT key, automatic FROM edition WHERE work_id = ?1 AND automatic IS NOT NULL")
        .map_err(failed)?
        .query_map([work_id], |r| Ok((r.get(0)?, r.get(1)?)))
        .map_err(failed)?
        .collect::<Result<_, _>>()
        .map_err(failed)
}

#[cfg(test)]
mod tests;
