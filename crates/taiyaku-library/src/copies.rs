//! The copies store: the spares derive writes beside an edition's member, the
//! admin's picks, and each file's page height. Design:
//! `docs/superpowers/specs/2026-11-22-content-matching-copies-design.md`, §1,
//! §3 and §7.
//!
//! A pick and a height are known by digest, so each holds wherever derive
//! files the bytes. A spare is known by its edition and path, as a member is.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;

use rusqlite::{Connection, OptionalExtension};

use crate::Nested;
use crate::chapter_entry::{self, Place};
use crate::chapter_matches::{self, ChapterPair};
use crate::chapter_placements::{self, HandPlacement};
use crate::matches::Matched;

/// How far below the tallest copy's page height, as a fraction of it, a copy
/// still ties on height: two scans of one source differ by a few pixels, and
/// that must not outrank a copy holding more of the pages.
pub(crate) const HEIGHT_MARGIN: f64 = 0.03;

pub(crate) fn tall_enough(height: Option<u32>, tallest: Option<u32>) -> bool {
    match (height, tallest) {
        (Some(height), Some(tallest)) => {
            f64::from(tallest.saturating_sub(height)) <= f64::from(tallest) * HEIGHT_MARGIN
        }
        _ => true,
    }
}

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
    /// The stored pair that scored this file, with its score and whether an
    /// admin accepted it: only a pair naming the file's digest. Every file a
    /// moving edition brings, and the edition showing one of them, carry the
    /// pair that linked the set, which may name another file; shown on this
    /// one, it would read as the score of pages it never compared, and a
    /// Split from its row would split a pair that never scored it.
    pub pair: Option<Matched>,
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
    copies_of_with(conn, work_id, None, None)
}

fn copies_of_with(
    conn: &Connection,
    work_id: i64,
    chapters: Option<&BTreeMap<String, HashSet<String>>>,
    work_reach: Option<&WorkReach>,
) -> Result<BTreeMap<String, Vec<CopyCard>>, String> {
    let failed = |e: rusqlite::Error| format!("reading the copies of work {work_id}: {e}");
    // A pair is joined only where it names the file's digest.
    let mut stmt = conn
        .prepare(
            "SELECT e.key, 0 AS spare, m.ordinal, m.path, m.sha256, m.pages,
                    CASE WHEN e.joined_by IS NULL THEN 'name' ELSE 'content' END,
                    e.shown_by, cm.id, cm.v, ph.height,
                    EXISTS (SELECT 1 FROM copy_pick p WHERE p.sha256 = m.sha256),
                    cm.decision IS 'accepted'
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
                    EXISTS (SELECT 1 FROM copy_pick p WHERE p.sha256 = s.sha256),
                    cm.decision IS 'accepted'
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
                Some(id) => Some(Matched {
                    id,
                    v: row.get(9).map_err(failed)?,
                    accepted: row.get(12).map_err(failed)?,
                }),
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
        let owned_chapters;
        let chapters = if let Some(chapters) = chapters {
            chapters
        } else {
            owned_chapters = chapters_of(conn, work_id, None)?;
            &owned_chapters
        };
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
        placed_by_pages(conn, work_id, chapters, work_reach, &mut copies)?;
    }
    Ok(copies)
}

struct WorkReach {
    chapter_entry: bool,
    libraries: HashMap<String, (BTreeSet<i64>, bool)>,
    non_chapter_files: HashSet<String>,
    /// Each readable chapter pair between two files the work holds, by id
    /// ([`chapter_matches::readable_among`]). No card reads another: a pair
    /// labels a file only where `libraries` holds both of its digests.
    pairs: Vec<ChapterPair>,
    /// Where in `pairs` each digest's pairs sit, on either side, ascending,
    /// so a card reads its own file's pairs and not every pair of the work.
    pairs_of: HashMap<String, Vec<usize>>,
}

impl WorkReach {
    fn load(
        conn: &Connection,
        work_id: i64,
        chapters_by_edition: &BTreeMap<String, HashSet<String>>,
    ) -> Result<Self, String> {
        let failed = |e: rusqlite::Error| format!("reading the directories of work {work_id}: {e}");
        let (chapter_entry, single_volume) = conn
            .query_row(
                "SELECT w.chapter_entry,
                        w.chapter_entry = 0
                          AND COALESCE(w.volume_hand, w.volume) IS NOT NULL
                          AND w.volume_end IS NULL
                   FROM work w
                  WHERE w.id = ?1",
                [work_id],
                |row| Ok((row.get::<_, bool>(0)?, row.get::<_, bool>(1)?)),
            )
            .map_err(failed)?;
        let reach = crate::matches::reach(conn)?;
        // Every file the work holds, by digest, with each library with matching
        // on that reaches one of its directories, and whether any edition shows
        // it as a member.
        let mut libraries: HashMap<String, (BTreeSet<i64>, bool)> = HashMap::new();
        let mut non_chapter_files: HashSet<String> = HashSet::new();
        let mut stmt = conn
            .prepare(
                "SELECT e.key, m.sha256, mr.root_id, 1, m.copy_chapter FROM member m
                   JOIN edition e ON e.id = m.edition_id
                   LEFT JOIN member_root mr ON mr.member_id = m.id
                  WHERE e.work_id = ?1
                 UNION ALL
                 SELECT e.key, m.sha256, m.root_id, 1, m.copy_chapter FROM member m
                   JOIN edition e ON e.id = m.edition_id
                  WHERE e.work_id = ?1 AND m.root_id IS NOT NULL
                 UNION ALL
                 SELECT e.key, s.sha256, s.root_id, 0, s.copy_chapter FROM spare s
                   JOIN edition e ON e.id = s.edition_id
                  WHERE e.work_id = ?1",
            )
            .map_err(failed)?;
        let mut rows = stmt.query([work_id]).map_err(failed)?;
        while let Some(row) = rows.next().map_err(failed)? {
            let key: String = row.get(0).map_err(failed)?;
            let sha256: String = row.get(1).map_err(failed)?;
            let root: Option<i64> = row.get(2).map_err(failed)?;
            let shown: bool = row.get(3).map_err(failed)?;
            let copy_chapter: Option<bool> = row.get(4).map_err(failed)?;
            let entry = libraries.entry(sha256.clone()).or_default();
            entry
                .0
                .extend(root.and_then(|root| reach.get(&root)).into_iter().flatten());
            entry.1 |= shown;
            let is_chapter = copy_chapter == Some(true)
                || chapters_by_edition
                    .get(&key)
                    .is_some_and(|set| set.contains(&sha256));
            if single_volume && !is_chapter {
                non_chapter_files.insert(sha256);
            }
        }
        let held: Vec<&str> = libraries.keys().map(String::as_str).collect();
        let pairs = chapter_matches::readable_among(conn, &held)?;
        let mut pairs_of: HashMap<String, Vec<usize>> = HashMap::new();
        for (at, pair) in pairs.iter().enumerate() {
            pairs_of
                .entry(pair.new.chapter.clone())
                .or_default()
                .push(at);
            if pair.new.other != pair.new.chapter {
                pairs_of.entry(pair.new.other.clone()).or_default().push(at);
            }
        }
        Ok(Self {
            chapter_entry,
            libraries,
            non_chapter_files,
            pairs,
            pairs_of,
        })
    }

    /// The pairs naming `sha256` on either side, by id.
    fn pairs_naming(&self, sha256: &str) -> impl Iterator<Item = &ChapterPair> {
        self.pairs_of
            .get(sha256)
            .into_iter()
            .flatten()
            .map(|&at| &self.pairs[at])
    }

    fn shares_matching(&self, a: &str, b: &str) -> bool {
        let Some((a_libs, _)) = self.libraries.get(a) else {
            return false;
        };
        let Some((b_libs, _)) = self.libraries.get(b) else {
            return false;
        };
        !a_libs.is_disjoint(b_libs)
    }

    fn cmp_anchor_pairs(a: &(&ChapterPair, bool), b: &(&ChapterPair, bool)) -> Ordering {
        (a.0.new.whole_c().total_cmp(&b.0.new.whole_c()))
            .then_with(|| a.1.cmp(&b.1))
            .then_with(|| b.0.new.other.cmp(&a.0.new.other))
            .then_with(|| b.0.id.cmp(&a.0.id))
    }

    fn best_volume_anchor_pair(&self, sha256: &str) -> Option<(&ChapterPair, bool)> {
        let (own, _) = self.libraries.get(sha256)?;
        self.pairs_naming(sha256)
            .filter(|pair| {
                pair.new.chapter == sha256
                    && chapter_matches::anchors(&pair.new)
                    && self.non_chapter_files.contains(&pair.new.other)
            })
            .filter_map(|pair| {
                let (other_libs, other_shown) = self.libraries.get(&pair.new.other)?;
                (!own.is_disjoint(other_libs)).then_some((pair, *other_shown))
            })
            .max_by(Self::cmp_anchor_pairs)
    }

    fn placed_for(&self, sha256: &str, how: How, shown: bool) -> Option<(i64, f64)> {
        let (own, _) = self.libraries.get(sha256)?;
        let by_name = how == How::Name;
        let by_copy = !self.chapter_entry || !shown;
        self.pairs_naming(sha256)
            .filter_map(|pair| {
                let is_volume = by_name
                    && pair.new.chapter == sha256
                    && chapter_matches::anchors(&pair.new)
                    && self.non_chapter_files.contains(&pair.new.other);
                let other = if is_volume {
                    &pair.new.other
                } else if by_copy && chapter_matches::links_copies(&pair.new) {
                    if pair.new.chapter == sha256 {
                        &pair.new.other
                    } else if pair.new.other == sha256 {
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
                let (other_libs, other_shown) = self.libraries.get(other)?;
                (!own.is_disjoint(other_libs)).then_some((is_volume, pair, other, *other_shown))
            })
            // An anchor explains the placement even if a copy scores higher.
            // Within each kind, an equal rank prefers a copy its edition shows,
            // then the smallest other digest, matching placement.
            .max_by(
                |(a_volume, a, a_other, a_shown), (b_volume, b, b_other, b_shown)| {
                    a_volume
                        .cmp(b_volume)
                        .then_with(|| a.new.whole_c().total_cmp(&b.new.whole_c()))
                        .then_with(|| a_shown.cmp(b_shown))
                        .then_with(|| b_other.cmp(a_other))
                },
            )
            .map(|(_, pair, _, _)| (pair.id, pair.new.c))
    }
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
    chapters_by_edition: &BTreeMap<String, HashSet<String>>,
    work_reach: Option<&WorkReach>,
    copies: &mut BTreeMap<String, Vec<CopyCard>>,
) -> Result<(), String> {
    if !copies.values().flatten().any(|card| card.chapter) {
        return Ok(());
    }
    let owned_reach;
    let work_reach = if let Some(work_reach) = work_reach {
        work_reach
    } else {
        owned_reach = WorkReach::load(conn, work_id, chapters_by_edition)?;
        &owned_reach
    };
    for card in copies.values_mut().flatten().filter(|card| card.chapter) {
        card.placed = work_reach.placed_for(&card.sha256, card.how, card.shown);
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
    /// The first member's page count.
    pub pages: u32,
    /// The page height §3 reads for the copy: its largest member's, `None`
    /// where none is measured or no page header read.
    pub height: Option<u32>,
    /// [`How::Content`] where a stored pair joined the edition to the work,
    /// and [`How::Name`] where its name filed it there, as a shown file's.
    pub how: How,
    /// The pair that joined it, with its score and whether an admin accepted
    /// it, where that pair names one of its members, as on a copy's row.
    pub pair: Option<Matched>,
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
    sets_of_with(conn, work_id, None)
}

fn sets_of_with(
    conn: &Connection,
    work_id: i64,
    chapters: Option<&BTreeMap<String, HashSet<String>>>,
) -> Result<BTreeMap<String, SetCard>, String> {
    let failed = |e: rusqlite::Error| format!("reading the copy editions of work {work_id}: {e}");
    // An edition with no member shows no copy to pick, so the join to its
    // first member leaves it out.
    let mut stmt = conn
        .prepare(
            "SELECT e.key, COALESCE(e.copy_of, e.key), m.sha256, m.path, m.pages,
                    (SELECT ph.height FROM member l
                       LEFT JOIN page_height ph ON ph.sha256 = l.sha256
                      WHERE l.edition_id = e.id
                      ORDER BY l.pages DESC, l.ordinal LIMIT 1),
                    CASE WHEN e.joined_by IS NULL THEN 'name' ELSE 'content' END,
                    cm.id, cm.v,
                    EXISTS (SELECT 1 FROM member p JOIN copy_pick c ON c.sha256 = p.sha256
                             WHERE p.edition_id = e.id),
                    cm.decision IS 'accepted'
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
        let how: String = row.get(6).map_err(failed)?;
        let pair: Option<i64> = row.get(7).map_err(failed)?;
        let card = SetCard {
            key: row.get(1).map_err(failed)?,
            sha256: row.get(2).map_err(failed)?,
            picked: row.get(9).map_err(failed)?,
            chapter: false,
            pages: row.get(4).map_err(failed)?,
            height: row.get(5).map_err(failed)?,
            how: How::parse(&how)
                .ok_or_else(|| format!("the copy edition {path} has an unknown how {how}"))?,
            pair: match pair {
                Some(id) => Some(Matched {
                    id,
                    v: row.get(8).map_err(failed)?,
                    accepted: row.get(10).map_err(failed)?,
                }),
                None => None,
            },
            path,
        };
        sets.insert(key, card);
    }
    if !sets.is_empty() {
        let owned_chapters;
        let chapters = if let Some(chapters) = chapters {
            chapters
        } else {
            owned_chapters = chapters_of(conn, work_id, None)?;
            &owned_chapters
        };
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

/// How a chapter came to the volume work holding it (`None` in a chapter entry).
#[derive(Debug, Clone, PartialEq)]
pub enum ChapterPlacement {
    /// Placed by a readable `Kind::Volume` anchor pair on this file.
    Pages { pair_id: i64, c: f64 },
    /// Placed because another copy in this chapter's copy set has a readable
    /// `Kind::Volume` anchor pair into this volume.
    CopyAnchor { pair_id: i64, c: f64 },
    /// Placed by an admin's `chapter_placement` row (`Put in a volume`).
    Hand {
        series: String,
        volume: f64,
        sha256: String,
    },
    /// Placed in this volume by filename.
    Name,
}

impl ChapterPlacement {
    fn split_pair_id(&self) -> Option<i64> {
        match *self {
            Self::Pages { pair_id, .. } | Self::CopyAnchor { pair_id, .. } => Some(pair_id),
            Self::Hand { .. } | Self::Name => None,
        }
    }

    fn hand_sha256(&self) -> Option<&str> {
        match self {
            Self::Hand { sha256, .. } => Some(sha256.as_str()),
            Self::Pages { .. } | Self::CopyAnchor { .. } | Self::Name => None,
        }
    }
}

/// One spare of a chapter in a chapter edition, as the curation view shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct ChapterSpareCard {
    pub sha256: String,
    pub path: String,
    pub pages: u32,
    pub height: Option<u32>,
    pub how: How,
    pub pair: Option<Matched>,
    pub placed: Option<(i64, f64)>,
    pub picked: bool,
    pub can_pick: bool,
}

/// One logical shown chapter of a chapter edition, in reading order, with
/// its placement provenance and grouped copy-set spares.
#[derive(Debug, Clone, PartialEq)]
pub struct ChapterLine {
    pub sha256: String,
    pub path: String,
    pub chapter_label: String,
    pub pages: u32,
    /// 0-based page offset of this chapter member within its edition.
    pub start_page: u32,
    pub height: Option<u32>,
    pub picked: bool,
    pub shown_by: Option<ShownBy>,
    pub placement: Option<ChapterPlacement>,
    pub can_split: bool,
    pub split_pair_id: Option<i64>,
    pub can_undo_hand: bool,
    pub hand_sha256: Option<String>,
    pub spares: Vec<ChapterSpareCard>,
}

/// One copy (or read-only volume-spare chapter) of a volume edition.
#[derive(Debug, Clone, PartialEq)]
pub struct VolumeCopyCard {
    pub card: CopyCard,
    pub can_pick: bool,
    pub chapter_label: Option<String>,
    pub placement: Option<ChapterPlacement>,
    pub can_split: bool,
    pub split_pair_id: Option<i64>,
    pub can_undo_hand: bool,
    pub hand_sha256: Option<String>,
}

/// An edition's curation view: either a chapter edition (`chapters`) or a
/// volume edition (`copies` when it holds a spare).
#[derive(Debug, Clone, PartialEq)]
pub struct EditionCuration {
    pub is_chapter_edition: bool,
    pub copies: Option<Vec<VolumeCopyCard>>,
    pub chapters: Option<Vec<ChapterLine>>,
}

/// Work `work_id`'s curation view across its editions.
#[derive(Debug, Clone, PartialEq)]
pub struct WorkCuration {
    pub chapter_entry: bool,
    pub between_volume: Option<f64>,
    pub between_side: Option<i8>,
    pub between_order: Option<f64>,
    pub between_extra: bool,
    pub between_end: Option<f64>,
    pub editions: BTreeMap<String, EditionCuration>,
    pub sets: BTreeMap<String, SetCard>,
}

/// A single-volume work that a chapter can be placed into by hand.
#[derive(Debug, Clone, PartialEq)]
pub struct TargetVolume {
    /// Canonical series key (`series.sort_title`), matching `chapter_placement.series_title`.
    pub series: String,
    /// Display series title (`series_title` primary/first, falling back to `sort_title`).
    pub series_label: String,
    pub volume: f64,
    pub title: String,
    pub slug: String,
    pub same_series: bool,
}

struct EditionMeta {
    key: String,
    copy_of: Option<String>,
}

struct ChapterMemberRow {
    sha256: String,
    path: String,
    pages: u32,
    height: Option<u32>,
    chapter_declared: Option<f64>,
    chapter_source: Option<String>,
    copy_chapter: Option<bool>,
    picked: bool,
}

struct EditionSpareRow {
    sha256: String,
    path: String,
    pages: u32,
    height: Option<u32>,
    how: How,
    pair: Option<Matched>,
    pages_before: u32,
    copy_chapter: Option<bool>,
    picked: bool,
}

/// The hand placements that put a chapter in volume work `work_id`, of series
/// `series` and volume `volume`, by chapter: those naming any other volume
/// place nothing here, whatever work holds their chapter.
fn hands_into(
    conn: &Connection,
    work_id: i64,
    series: Option<&str>,
    volume: Option<f64>,
) -> Result<HashMap<String, HandPlacement>, String> {
    Ok(chapter_placements::for_work(conn, work_id)?
        .into_iter()
        .filter(|(_, hand)| {
            series == Some(hand.series_title.as_str())
                && volume.is_some_and(|volume| same_volume(volume, hand.volume))
        })
        .collect())
}

/// The pair that places each chapter volume work `work_id` holds by its pages,
/// as the panel names it ([`WorkReach::best_volume_anchor_pair`]). Derive put
/// the chapter in this work, so every pair it passed over for another volume
/// is out already. A chapter placed here by hand has none.
///
/// # Errors
///
/// If the store refuses a read.
pub(crate) fn placing_pairs(conn: &Connection, work_id: i64) -> Result<Vec<ChapterPair>, String> {
    let (series, volume): (Option<String>, Option<f64>) = conn
        .query_row(
            "SELECT s.sort_title, COALESCE(w.volume_hand, w.volume)
               FROM work w LEFT JOIN series s ON s.id = w.series_id
              WHERE w.id = ?1",
            [work_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(|e| format!("reading the volume of work {work_id}: {e}"))?;
    let by_hand = hands_into(conn, work_id, series.as_deref(), volume)?;
    let chapters = chapters_of(conn, work_id, None)?;
    let reach = WorkReach::load(conn, work_id, &chapters)?;
    let digests: BTreeSet<&String> = chapters.values().flatten().collect();
    Ok(digests
        .into_iter()
        .filter(|digest| !by_hand.contains_key(*digest))
        .filter_map(|digest| reach.best_volume_anchor_pair(digest))
        .map(|(pair, _)| pair.clone())
        .collect())
}

fn same_volume(a: f64, b: f64) -> bool {
    let norm = |v: f64| if v == 0.0 { 0.0 } else { v }.to_bits();
    norm(a) == norm(b)
}

fn strip_archive_ext(name: &str) -> &str {
    const EXTS: [&str; 8] = ["cbz", "cbr", "cb7", "zip", "rar", "7z", "epub", "pdf"];
    match name.rsplit_once('.') {
        Some((stem, ext)) if EXTS.contains(&ext.to_ascii_lowercase().as_str()) => stem,
        _ => name,
    }
}

fn file_place(path: &str, series_sort_title: Option<&str>, declared: Option<f64>) -> Place {
    let file_name = path.rsplit('/').next().unwrap_or(path);
    let after_title = series_sort_title.filter(|series| {
        taiyaku_read::chapter_number(series).is_some()
            && taiyaku_read::title_end(file_name, series).is_some_and(|from| {
                let read = taiyaku_read::read_chapter_name_from(file_name, from);
                read.number.is_some() || read.range.is_some()
            })
    });
    chapter_entry::place_in(file_name, after_title, declared)
}

fn format_chapter_label(
    path: &str,
    series_sort_title: Option<&str>,
    chapter_declared: Option<f64>,
    chapter_source: Option<&str>,
) -> String {
    let declared = chapter_declared.filter(|_| chapter_source != Some("filename"));
    match file_place(path, series_sort_title, declared) {
        Place::Numbered { number, extra } => {
            if extra && number.fract() == 0.0 {
                format!("Ch. {number} extra")
            } else {
                format!("Ch. {number}")
            }
        }
        Place::Range { first, last } => format!("Ch. {first}–{last}"),
        Place::Numberless => {
            let file_name = path.rsplit('/').next().unwrap_or(path);
            strip_archive_ext(file_name).to_owned()
        }
    }
}

fn chapter_copy_components(
    conn: &Connection,
    series_sort_title: Option<&str>,
    members: &BTreeMap<String, Vec<ChapterMemberRow>>,
    spares: &BTreeMap<String, Vec<EditionSpareRow>>,
    chapters_by_edition: &BTreeMap<String, HashSet<String>>,
    work_reach: &WorkReach,
) -> Result<HashMap<String, Vec<String>>, String> {
    let declared = chapter_entry::declared_chapters(conn)?;
    let mut places: HashMap<&str, Vec<Place>> = HashMap::new();
    for (key, rows) in members {
        let ch_set = chapters_by_edition.get(key);
        for row in rows {
            let is_ch = row.copy_chapter == Some(true)
                || ch_set.is_some_and(|set| set.contains(&row.sha256));
            if is_ch {
                let decl = declared.get(&row.sha256).copied();
                places
                    .entry(row.sha256.as_str())
                    .or_default()
                    .push(file_place(&row.path, series_sort_title, decl));
            }
        }
    }
    for (key, rows) in spares {
        let ch_set = chapters_by_edition.get(key);
        for row in rows {
            let is_ch = row.copy_chapter == Some(true)
                || ch_set.is_some_and(|set| set.contains(&row.sha256));
            if is_ch {
                let decl = declared.get(&row.sha256).copied();
                places
                    .entry(row.sha256.as_str())
                    .or_default()
                    .push(file_place(&row.path, series_sort_title, decl));
            }
        }
    }
    let mut links: HashMap<&str, Vec<&str>> = HashMap::new();
    for stored in &work_reach.pairs {
        let pair = &stored.new;
        if !chapter_matches::links_copies(pair) {
            continue;
        }
        let (a, b) = (pair.chapter.as_str(), pair.other.as_str());
        let (Some(a_places), Some(b_places)) = (places.get(a), places.get(b)) else {
            continue;
        };
        let same_place = a_places
            .iter()
            .any(|pa| *pa != Place::Numberless && b_places.contains(pa));
        if same_place && work_reach.shares_matching(a, b) {
            links.entry(a).or_default().push(b);
            links.entry(b).or_default().push(a);
        }
    }
    let mut components = HashMap::new();
    for &start in links.keys() {
        if components.contains_key(start) {
            continue;
        }
        let mut group = Vec::new();
        let mut seen = HashSet::new();
        let mut pending = vec![start];
        while let Some(digest) = pending.pop() {
            if seen.insert(digest) {
                group.push(digest.to_owned());
                if let Some(neighbors) = links.get(digest) {
                    pending.extend(neighbors.iter().copied());
                }
            }
        }
        group.sort();
        for digest in &group {
            components.insert(digest.clone(), group.clone());
        }
    }
    Ok(components)
}

fn copy_mates<'a>(
    sha256: &str,
    direct_spares: &[&'a str],
    copy_components: &'a HashMap<String, Vec<String>>,
) -> Vec<&'a str> {
    let mut mates = Vec::new();
    let mut seen = HashSet::new();
    seen.insert(sha256);
    for &mate in direct_spares {
        if seen.insert(mate) {
            mates.push(mate);
        }
    }
    if let Some(component) = copy_components.get(sha256) {
        for mate in component {
            if seen.insert(mate.as_str()) {
                mates.push(mate.as_str());
            }
        }
    }
    mates
}

fn resolve_chapter_placement(
    sha256: &str,
    direct_spares: &[&str],
    chapter_entry: bool,
    between_volume: Option<f64>,
    active_hands: &HashMap<String, HandPlacement>,
    work_reach: &WorkReach,
    copy_components: &HashMap<String, Vec<String>>,
) -> Option<ChapterPlacement> {
    if chapter_entry || between_volume.is_some() {
        return None;
    }
    if let Some(hp) = active_hands.get(sha256) {
        return Some(ChapterPlacement::Hand {
            series: hp.series_title.clone(),
            volume: hp.volume,
            sha256: hp.chapter_sha256.clone(),
        });
    }
    if let Some((pair, _)) = work_reach.best_volume_anchor_pair(sha256) {
        return Some(ChapterPlacement::Pages {
            pair_id: pair.id,
            c: pair.new.c,
        });
    }
    let mates = copy_mates(sha256, direct_spares, copy_components);
    for mate in &mates {
        if let Some(hp) = active_hands.get(*mate) {
            return Some(ChapterPlacement::Hand {
                series: hp.series_title.clone(),
                volume: hp.volume,
                sha256: hp.chapter_sha256.clone(),
            });
        }
    }
    let copy_anchor = mates
        .iter()
        .filter_map(|mate| work_reach.best_volume_anchor_pair(mate))
        .max_by(WorkReach::cmp_anchor_pairs);
    if let Some((pair, _)) = copy_anchor {
        return Some(ChapterPlacement::CopyAnchor {
            pair_id: pair.id,
            c: pair.new.c,
        });
    }
    Some(ChapterPlacement::Name)
}

fn chapter_shown_by(
    member: &ChapterMemberRow,
    assigned_spares: &[&EditionSpareRow],
    picks: &BTreeMap<String, i64>,
) -> Option<ShownBy> {
    let distinct: Vec<&EditionSpareRow> = assigned_spares
        .iter()
        .copied()
        .filter(|s| s.sha256 != member.sha256)
        .collect();
    if distinct.is_empty() {
        return None;
    }
    let member_pick = picks.get(&member.sha256).copied();
    let max_spare_pick = distinct
        .iter()
        .filter_map(|s| picks.get(&s.sha256).copied())
        .max();
    if let Some(m_id) = member_pick
        && max_spare_pick.is_none_or(|s_id| m_id >= s_id)
    {
        return Some(ShownBy::Pick);
    }
    let first = distinct[0];
    let tallest = std::iter::once(member.height)
        .chain(distinct.iter().map(|s| s.height))
        .flatten()
        .max();
    Some(if !tall_enough(first.height, tallest) {
        ShownBy::Height
    } else if member.pages != first.pages {
        ShownBy::Pages
    } else {
        ShownBy::Name
    })
}

fn assign_spares_to_members<'a>(
    members: &[ChapterMemberRow],
    spares: &'a [EditionSpareRow],
    copy_components: &HashMap<String, Vec<String>>,
) -> Vec<Vec<&'a EditionSpareRow>> {
    let mut grouped = vec![Vec::new(); members.len()];
    if members.is_empty() {
        return grouped;
    }
    let mut starts = Vec::with_capacity(members.len());
    let mut offset = 0_u32;
    for member in members {
        starts.push(offset);
        offset = offset.saturating_add(member.pages);
    }
    for spare in spares {
        let by_offset = |idx: usize| {
            let start = starts[idx];
            let pages = members[idx].pages;
            if pages == 0 {
                spare.pages_before == start
            } else {
                spare.pages_before >= start && spare.pages_before < start.saturating_add(pages)
            }
        };
        let by_set = |idx: usize| {
            let m_sha = members[idx].sha256.as_str();
            m_sha == spare.sha256
                || copy_components
                    .get(m_sha)
                    .is_some_and(|comp| comp.contains(&spare.sha256))
        };
        let target = (0..members.len())
            .find(|&idx| by_offset(idx) && by_set(idx))
            .or_else(|| (0..members.len()).find(|&idx| by_set(idx)))
            .or_else(|| (0..members.len()).find(|&idx| by_offset(idx)))
            .unwrap_or(0);
        grouped[target].push(spare);
    }
    grouped
}

struct WorkSnapshot {
    chapter_entry: bool,
    between_volume: Option<f64>,
    between_side: Option<i8>,
    between_order: Option<f64>,
    between_extra: bool,
    between_end: Option<f64>,
    effective_volume: Option<f64>,
    volume_end: Option<f64>,
    series_sort_title: Option<String>,
    editions_meta: Vec<EditionMeta>,
    members_by_edition: BTreeMap<String, Vec<ChapterMemberRow>>,
    spares_by_edition: BTreeMap<String, Vec<EditionSpareRow>>,
    chapters_by_edition: BTreeMap<String, HashSet<String>>,
    is_chapter_edition: HashMap<String, bool>,
    set_has_volume: HashSet<String>,
}

impl WorkSnapshot {
    fn load(conn: &Connection, work_id: i64) -> Result<Option<Self>, String> {
        let failed =
            |e: rusqlite::Error| format!("reading the curation view of work {work_id}: {e}");
        let Some((
            chapter_entry,
            between_volume,
            between_side,
            between_order,
            between_extra,
            between_end,
            effective_volume,
            volume_end,
            series_sort_title,
        )) = conn
            .query_row(
                "SELECT w.chapter_entry,
                        w.between_volume, w.between_side, w.between_order,
                        w.between_extra, w.between_end,
                        COALESCE(w.volume_hand, w.volume), w.volume_end, s.sort_title
                   FROM work w
                   LEFT JOIN series s ON s.id = w.series_id
                  WHERE w.id = ?1",
                [work_id],
                |r| {
                    Ok((
                        r.get::<_, bool>(0)?,
                        r.get::<_, Option<f64>>(1)?,
                        r.get::<_, Option<i8>>(2)?,
                        r.get::<_, Option<f64>>(3)?,
                        r.get::<_, bool>(4)?,
                        r.get::<_, Option<f64>>(5)?,
                        r.get::<_, Option<f64>>(6)?,
                        r.get::<_, Option<f64>>(7)?,
                        r.get::<_, Option<String>>(8)?,
                    ))
                },
            )
            .optional()
            .map_err(failed)?
        else {
            return Ok(None);
        };

        let editions_meta: Vec<EditionMeta> = conn
            .prepare("SELECT key, copy_of FROM edition WHERE work_id = ?1 ORDER BY key")
            .map_err(failed)?
            .query_map([work_id], |r| {
                Ok(EditionMeta {
                    key: r.get(0)?,
                    copy_of: r.get(1)?,
                })
            })
            .map_err(failed)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(failed)?;

        let mut members_by_edition: BTreeMap<String, Vec<ChapterMemberRow>> = BTreeMap::new();
        {
            let mut stmt = conn
                .prepare(
                    "SELECT e.key, m.sha256, m.path, m.pages, ph.height,
                            m.chapter_declared, m.chapter_source, m.copy_chapter,
                            EXISTS (SELECT 1 FROM copy_pick p WHERE p.sha256 = m.sha256)
                       FROM edition e
                       JOIN member m ON m.edition_id = e.id
                       LEFT JOIN page_height ph ON ph.sha256 = m.sha256
                      WHERE e.work_id = ?1
                      ORDER BY e.key, m.ordinal, m.id",
                )
                .map_err(failed)?;
            let mut rows = stmt.query([work_id]).map_err(failed)?;
            while let Some(row) = rows.next().map_err(failed)? {
                members_by_edition
                    .entry(row.get(0).map_err(failed)?)
                    .or_default()
                    .push(ChapterMemberRow {
                        sha256: row.get(1).map_err(failed)?,
                        path: row.get(2).map_err(failed)?,
                        pages: row.get(3).map_err(failed)?,
                        height: row.get(4).map_err(failed)?,
                        chapter_declared: row.get(5).map_err(failed)?,
                        chapter_source: row.get(6).map_err(failed)?,
                        copy_chapter: row.get(7).map_err(failed)?,
                        picked: row.get(8).map_err(failed)?,
                    });
            }
        }

        let mut spares_by_edition: BTreeMap<String, Vec<EditionSpareRow>> = BTreeMap::new();
        {
            let mut stmt = conn
                .prepare(
                    "SELECT e.key, s.sha256, s.path, s.pages, ph.height, s.how,
                            cm.id, cm.v, s.pages_before, s.copy_chapter,
                            EXISTS (SELECT 1 FROM copy_pick p WHERE p.sha256 = s.sha256),
                            cm.decision IS 'accepted'
                       FROM edition e
                       JOIN spare s ON s.edition_id = e.id
                       LEFT JOIN content_match cm
                              ON cm.id = s.pair_id AND s.sha256 IN (cm.sha_a, cm.sha_b)
                       LEFT JOIN page_height ph ON ph.sha256 = s.sha256
                      WHERE e.work_id = ?1
                      ORDER BY e.key, s.ordinal, s.path, s.id",
                )
                .map_err(failed)?;
            let mut rows = stmt.query([work_id]).map_err(failed)?;
            while let Some(row) = rows.next().map_err(failed)? {
                let path: String = row.get(2).map_err(failed)?;
                let how: String = row.get(5).map_err(failed)?;
                let pair_id: Option<i64> = row.get(6).map_err(failed)?;
                let pair = match pair_id {
                    Some(id) => Some(Matched {
                        id,
                        v: row.get(7).map_err(failed)?,
                        accepted: row.get(11).map_err(failed)?,
                    }),
                    None => None,
                };
                spares_by_edition
                    .entry(row.get(0).map_err(failed)?)
                    .or_default()
                    .push(EditionSpareRow {
                        sha256: row.get(1).map_err(failed)?,
                        path: path.clone(),
                        pages: row.get(3).map_err(failed)?,
                        height: row.get(4).map_err(failed)?,
                        how: How::parse(&how)
                            .ok_or_else(|| format!("the spare {path} has an unknown how {how}"))?,
                        pair,
                        pages_before: row.get(8).map_err(failed)?,
                        copy_chapter: row.get(9).map_err(failed)?,
                        picked: row.get(10).map_err(failed)?,
                    });
            }
        }

        let chapters_by_edition = chapters_of(conn, work_id, None)?;
        let is_chapter_edition: HashMap<String, bool> = editions_meta
            .iter()
            .map(|meta| {
                let key = meta.key.as_str();
                let members = members_by_edition.get(key);
                let ch_set = chapters_by_edition.get(key);
                let is_ch = chapter_entry
                    || members.is_some_and(|rows| {
                        !rows.is_empty()
                            && rows.iter().all(|row| {
                                row.copy_chapter == Some(true)
                                    || ch_set.is_some_and(|set| set.contains(&row.sha256))
                            })
                    });
                (meta.key.clone(), is_ch)
            })
            .collect();

        let mut set_has_volume: HashSet<String> = HashSet::new();
        for meta in &editions_meta {
            let key = meta.key.as_str();
            let set_key = meta.copy_of.as_deref().unwrap_or(key);
            if !is_chapter_edition[key] {
                set_has_volume.insert(set_key.to_owned());
                continue;
            }
            if let Some(spares) = spares_by_edition.get(key) {
                let ch_set = chapters_by_edition.get(key);
                let has_non_chapter_spare = spares.iter().any(|spare| {
                    spare.copy_chapter != Some(true)
                        && !ch_set.is_some_and(|set| set.contains(&spare.sha256))
                });
                if has_non_chapter_spare {
                    set_has_volume.insert(set_key.to_owned());
                }
            }
        }

        Ok(Some(Self {
            chapter_entry,
            between_volume,
            between_side,
            between_order,
            between_extra,
            between_end,
            effective_volume,
            volume_end,
            series_sort_title,
            editions_meta,
            members_by_edition,
            spares_by_edition,
            chapters_by_edition,
            is_chapter_edition,
            set_has_volume,
        }))
    }
}

/// Whether `sha256` in edition `key` of `work_id` is a chapter filed behind a
/// whole-volume file (either as a spare of a volume edition or in a `copy_of`
/// edition of a volume set). Such chapters cannot be picked over the volume.
///
/// # Errors
///
/// If the store refuses a read.
pub fn is_chapter_behind_volume(
    conn: &Connection,
    work_id: i64,
    key: &str,
    sha256: &str,
) -> Result<bool, String> {
    let failed = |e: rusqlite::Error| format!("reading the copies of work {work_id}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let Some(snapshot) = WorkSnapshot::load(conn, work_id)? else {
        return Ok(false);
    };
    if snapshot.chapter_entry || snapshot.between_volume.is_some() {
        return Ok(false);
    }
    let Some(meta) = snapshot.editions_meta.iter().find(|meta| meta.key == key) else {
        return Ok(false);
    };
    let is_chapter = snapshot
        .chapters_by_edition
        .get(key)
        .is_some_and(|digests| digests.contains(sha256));
    let set_key = meta.copy_of.as_deref().unwrap_or(key);
    Ok(is_chapter && snapshot.set_has_volume.contains(set_key))
}

/// The other digests in the chapter copy set of `sha256` within edition `key`
/// of `work_id` (excluding other unrelated chapters in the same edition).
///
/// # Errors
///
/// If the store refuses a read.
pub fn chapter_copy_set_others(
    conn: &Connection,
    work_id: i64,
    key: &str,
    sha256: &str,
) -> Result<Vec<String>, String> {
    let failed = |e: rusqlite::Error| format!("reading chapter copy set for {sha256}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let Some(snapshot) = WorkSnapshot::load(conn, work_id)? else {
        return Ok(Vec::new());
    };
    let members = snapshot
        .members_by_edition
        .get(key)
        .map_or(&[][..], Vec::as_slice);
    let spares = snapshot
        .spares_by_edition
        .get(key)
        .map_or(&[][..], Vec::as_slice);
    if !members.iter().any(|m| m.sha256 == sha256) && !spares.iter().any(|s| s.sha256 == sha256) {
        return Ok(Vec::new());
    }
    let work_reach = WorkReach::load(conn, work_id, &snapshot.chapters_by_edition)?;
    let copy_components = chapter_copy_components(
        conn,
        snapshot.series_sort_title.as_deref(),
        &snapshot.members_by_edition,
        &snapshot.spares_by_edition,
        &snapshot.chapters_by_edition,
        &work_reach,
    )?;
    let grouped = assign_spares_to_members(members, spares, &copy_components);
    let edition_digests: HashSet<&str> = members
        .iter()
        .map(|m| m.sha256.as_str())
        .chain(spares.iter().map(|s| s.sha256.as_str()))
        .collect();
    let mut others = BTreeSet::new();
    for (member, assigned) in members.iter().zip(&grouped) {
        let in_bucket =
            member.sha256 == sha256 || assigned.iter().any(|spare| spare.sha256 == sha256);
        let linked_member = copy_components
            .get(sha256)
            .is_some_and(|comp| comp.contains(&member.sha256));
        if in_bucket || linked_member {
            others.insert(member.sha256.clone());
            for spare in assigned {
                others.insert(spare.sha256.clone());
            }
        }
    }
    if let Some(component) = copy_components.get(sha256) {
        for digest in component {
            if edition_digests.contains(digest.as_str()) {
                others.insert(digest.clone());
            }
        }
    }
    others.remove(sha256);
    Ok(others.into_iter().collect())
}

/// Work `work_id`'s editions in curation view: chapter editions list their
/// shown chapters in reading order with placement provenance and grouped spares;
/// volume editions holding spares list their volume copies and read-only
/// chapter spares.
///
/// # Errors
///
/// If the store refuses a read, or a row holds an unknown `how` or `shown_by`.
pub fn curation_of(conn: &Connection, work_id: i64) -> Result<WorkCuration, String> {
    let failed = |e: rusqlite::Error| format!("reading the curation view of work {work_id}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let Some(snapshot) = WorkSnapshot::load(conn, work_id)? else {
        return Ok(WorkCuration {
            chapter_entry: false,
            between_volume: None,
            between_side: None,
            between_order: None,
            between_extra: false,
            between_end: None,
            editions: BTreeMap::new(),
            sets: BTreeMap::new(),
        });
    };

    let work_reach = WorkReach::load(conn, work_id, &snapshot.chapters_by_edition)?;
    let copy_components = chapter_copy_components(
        conn,
        snapshot.series_sort_title.as_deref(),
        &snapshot.members_by_edition,
        &snapshot.spares_by_edition,
        &snapshot.chapters_by_edition,
        &work_reach,
    )?;
    // Match `derive::placement`: only single-volume works can hold volume anchors
    // or hand chapter placements.
    let single_volume = !snapshot.chapter_entry
        && snapshot.between_volume.is_none()
        && snapshot.effective_volume.is_some()
        && snapshot.volume_end.is_none();
    let active_hands: HashMap<String, HandPlacement> = if single_volume {
        hands_into(
            conn,
            work_id,
            snapshot.series_sort_title.as_deref(),
            snapshot.effective_volume,
        )?
    } else {
        HashMap::new()
    };
    let all_picks = picks(conn)?;
    let mut volume_copies = if snapshot.is_chapter_edition.values().any(|&is_ch| !is_ch) {
        copies_of_with(
            conn,
            work_id,
            Some(&snapshot.chapters_by_edition),
            Some(&work_reach),
        )?
    } else {
        BTreeMap::new()
    };
    let sets = sets_of_with(conn, work_id, Some(&snapshot.chapters_by_edition))?;

    let mut editions = BTreeMap::new();
    for meta in &snapshot.editions_meta {
        let key = meta.key.as_str();
        let is_chapter_edition = snapshot.is_chapter_edition[key];
        if is_chapter_edition {
            let set_key = meta.copy_of.as_deref().unwrap_or(key);
            let can_pick = !snapshot.set_has_volume.contains(set_key);
            let members = snapshot
                .members_by_edition
                .get(key)
                .map_or(&[][..], Vec::as_slice);
            let spares = snapshot
                .spares_by_edition
                .get(key)
                .map_or(&[][..], Vec::as_slice);
            let grouped = assign_spares_to_members(members, spares, &copy_components);
            let mut chapters = Vec::with_capacity(members.len());
            let mut start_page = 0_u32;
            for (member, assigned) in members.iter().zip(grouped) {
                let direct_spares: Vec<&str> =
                    assigned.iter().map(|spare| spare.sha256.as_str()).collect();
                let placement = resolve_chapter_placement(
                    &member.sha256,
                    &direct_spares,
                    snapshot.chapter_entry,
                    snapshot.between_volume,
                    &active_hands,
                    &work_reach,
                    &copy_components,
                );
                let split_pair_id = placement.as_ref().and_then(ChapterPlacement::split_pair_id);
                let hand_sha256 = placement
                    .as_ref()
                    .and_then(ChapterPlacement::hand_sha256)
                    .map(str::to_owned);
                let shown_by = chapter_shown_by(member, &assigned, &all_picks);
                let spare_cards = assigned
                    .into_iter()
                    .map(|spare| ChapterSpareCard {
                        sha256: spare.sha256.clone(),
                        path: spare.path.clone(),
                        pages: spare.pages,
                        height: spare.height,
                        how: spare.how,
                        pair: spare.pair,
                        placed: work_reach.placed_for(&spare.sha256, spare.how, false),
                        picked: spare.picked,
                        can_pick,
                    })
                    .collect();
                chapters.push(ChapterLine {
                    sha256: member.sha256.clone(),
                    path: member.path.clone(),
                    chapter_label: format_chapter_label(
                        &member.path,
                        snapshot.series_sort_title.as_deref(),
                        member.chapter_declared,
                        member.chapter_source.as_deref(),
                    ),
                    pages: member.pages,
                    start_page,
                    height: member.height,
                    picked: member.picked,
                    shown_by,
                    can_split: split_pair_id.is_some(),
                    split_pair_id,
                    can_undo_hand: hand_sha256.is_some(),
                    hand_sha256,
                    placement,
                    spares: spare_cards,
                });
                start_page = start_page.saturating_add(member.pages);
            }
            editions.insert(
                meta.key.clone(),
                EditionCuration {
                    is_chapter_edition: true,
                    copies: None,
                    chapters: Some(chapters),
                },
            );
        } else {
            let cards = volume_copies.remove(key).map(|cards| {
                cards
                    .into_iter()
                    .map(|card| {
                        let can_pick = !card.chapter;
                        let (chapter_label, placement) = if card.chapter {
                            let label = format_chapter_label(
                                &card.path,
                                snapshot.series_sort_title.as_deref(),
                                None,
                                None,
                            );
                            let placement = resolve_chapter_placement(
                                &card.sha256,
                                &[],
                                snapshot.chapter_entry,
                                snapshot.between_volume,
                                &active_hands,
                                &work_reach,
                                &copy_components,
                            );
                            (Some(label), placement)
                        } else {
                            (None, None)
                        };
                        let split_pair_id =
                            placement.as_ref().and_then(ChapterPlacement::split_pair_id);
                        let hand_sha256 = placement
                            .as_ref()
                            .and_then(ChapterPlacement::hand_sha256)
                            .map(str::to_owned);
                        VolumeCopyCard {
                            card,
                            can_pick,
                            chapter_label,
                            can_split: split_pair_id.is_some(),
                            split_pair_id,
                            can_undo_hand: hand_sha256.is_some(),
                            hand_sha256,
                            placement,
                        }
                    })
                    .collect()
            });
            editions.insert(
                meta.key.clone(),
                EditionCuration {
                    is_chapter_edition: false,
                    copies: cards,
                    chapters: None,
                },
            );
        }
    }

    Ok(WorkCuration {
        chapter_entry: snapshot.chapter_entry,
        between_volume: snapshot.between_volume,
        between_side: snapshot.between_side,
        between_order: snapshot.between_order,
        between_extra: snapshot.between_extra,
        between_end: snapshot.between_end,
        editions,
        sets,
    })
}

/// Every single-volume work across the library that a chapter can be placed
/// into by hand, with same-series targets listed first.
///
/// # Errors
///
/// If the store refuses a read.
pub fn target_volumes(conn: &Connection, work_id: i64) -> Result<Vec<TargetVolume>, String> {
    let failed = |e: rusqlite::Error| format!("reading target volumes for work {work_id}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let current_series: Option<i64> = conn
        .query_row("SELECT series_id FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .optional()
        .map_err(failed)?
        .flatten();
    let mut stmt = conn
        .prepare(
            "SELECT s.id,
                    s.sort_title,
                    COALESCE(
                      MAX(CASE WHEN st.is_primary = 1 THEN st.title END),
                      (SELECT title FROM series_title WHERE series_id = s.id ORDER BY rowid LIMIT 1),
                      s.sort_title
                    ) AS series_label,
                    COALESCE(w.volume_hand, w.volume) AS eff_volume,
                    w.title,
                    w.slug
               FROM work w
               JOIN series s ON s.id = w.series_id
               LEFT JOIN series_title st ON st.series_id = s.id
              WHERE w.chapter_entry = 0
                AND w.between_volume IS NULL
                AND w.missing_since IS NULL
                AND COALESCE(w.volume_hand, w.volume) IS NOT NULL
                AND w.volume_end IS NULL
                AND EXISTS (SELECT 1 FROM edition e WHERE e.work_id = w.id)
              GROUP BY w.id",
        )
        .map_err(failed)?;
    let mut rows: Vec<TargetVolume> = stmt
        .query_map([], |r| {
            let series_id: i64 = r.get(0)?;
            Ok(TargetVolume {
                series: r.get(1)?,
                series_label: r.get(2)?,
                volume: r.get(3)?,
                title: r.get(4)?,
                slug: r.get(5)?,
                same_series: current_series.is_some_and(|sid| sid == series_id),
            })
        })
        .map_err(failed)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(failed)?;
    rows.sort_by(|a, b| {
        b.same_series
            .cmp(&a.same_series)
            .then_with(|| taiyaku_read::digit_run_cmp(&a.series_label, &b.series_label))
            .then_with(|| a.series.cmp(&b.series))
            .then_with(|| a.volume.total_cmp(&b.volume))
            .then_with(|| a.slug.cmp(&b.slug))
    });
    Ok(rows)
}

#[cfg(test)]
mod tests;
