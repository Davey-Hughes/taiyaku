//! Loose chapters matched by content. Design:
//! `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`,
//! §3 to §5.
//!
//! A chapter pair is judged on C, the containment score the match pass's
//! scorer gives beside V: a chapter's pages sit inside a volume's, so V, which
//! divides by the longer side, would score a chapter inside its volume low.
//!
//! Chapter pairs are stored apart from `content_match`, whose pairs derive
//! joins by V, so a chapter pair joins nothing that derive reads.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension};
use taiyaku_core::PageRange;
use taiyaku_read::{ChapterName, read_chapter_name};

use crate::{Nested, derive, matches};

/// The C from which a chapter of [`MIN_SLOTS`] or more is inside a volume, a
/// pair exactly at it included: the chapters test's frozen `chapter_in_volume`,
/// which `taiyaku-cli`'s `the_server_chapter_bars_are_the_frozen_ones` holds
/// this equal to.
pub const IN_VOLUME_BAR: f64 = 0.9;

/// The C from which two chapters of one number, each of [`MIN_SLOTS`] or more,
/// are copies of each other, a pair exactly at it included: the chapters test's
/// frozen `copy`, held equal by the same test. Chapters of two numbers are
/// never copies, whatever C.
pub const COPY_BAR: f64 = 0.566_666_666_666_666_7;

/// The C from which a chapter pair is stored; under it only the chapter's
/// lookup is. Pairs between this and the bars are kept for suggestions, as
/// `matches::FLOOR` keeps volume pairs under `matches::BAR`.
pub const FLOOR: f64 = 0.3;

/// The fewest slots a chapter needs before it can match without a person: a
/// short side always finds somewhere to align. The chapters test's
/// `MIN_CHAPTER_SLOTS`, held equal by the same test.
pub const MIN_SLOTS: u32 = 8;

/// A loose chapter that takes part in matching (design §3).
#[derive(Debug, Clone, PartialEq)]
pub struct Chapter {
    pub sha256: String,
    /// Its `fingerprint.prints`.
    pub prints: Vec<u8>,
    /// The path it takes part from: the first of its digest's loose paths, by
    /// directory id and then path, that a library with matching on reaches.
    pub root_id: i64,
    pub rel_path: String,
    /// Each library with matching on that reaches the directory of any loose
    /// path of its digest, as a volume's are those of every directory a copy
    /// of it sits in: the chapter shares each with the volumes its lookup asks.
    pub libraries: BTreeSet<i64>,
    /// What that path's last part reads as a chapter.
    pub name: ChapterName,
}

/// Every loose chapter that takes part, by digest: an entry derive leaves loose
/// (`derive::loose_chapters`) with a digest, a `whole` fingerprint of
/// `fingerprint_version`, and a library with matching on reaching its directory
/// ([`matches::reach`]), where a name's volume number is only a hint. One per
/// digest, from the first such entry by directory id and then path, in every
/// library reaching a loose path of it: the lookup and the store know a chapter
/// by its digest. Bytes a volume's own member holds take no part as a chapter:
/// they are that volume, and would find themselves among the volumes they ask.
///
/// # Errors
///
/// If the store refuses a read, or the rules or directories cannot be read.
pub fn chapters(conn: &Connection, fingerprint_version: u32) -> Result<Vec<Chapter>, String> {
    let failed = |e: rusqlite::Error| format!("listing the chapters matched by content: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let reach = matches::reach(conn)?;
    // An entry's hand number only places it in its series: its chapters are
    // no volume's bytes. A member that is a chapter by its own reading is none
    // either, whatever work it sits in: `matches::participants` reads a
    // chapter the same way, so no digest is listed as both. A placed chapter
    // still takes part: its placement rests on its own lookup's pairs, and
    // one this listing lacked would have its mark forgotten, and with it every
    // pair `readable` returns.
    let volumes: HashSet<String> = conn
        .prepare(
            "SELECT m.sha256 FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
              WHERE w.volume IS NOT NULL AND w.chapter_entry = 0
                AND m.copy_chapter IS NOT 1 AND m.sha256 IS NOT NULL",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .map_err(failed)?;
    let mut prints_of = conn
        .prepare(
            "SELECT prints FROM fingerprint
              WHERE sha256 = ?1 AND outcome = 'whole' AND version = ?2",
        )
        .map_err(failed)?;
    let mut taking_part: BTreeMap<String, Chapter> = BTreeMap::new();
    for loose in derive::loose_chapters(conn)? {
        let Some(sha256) = loose.sha256 else {
            continue;
        };
        let Some(libraries) = reach.get(&loose.root_id) else {
            continue;
        };
        if volumes.contains(&sha256) {
            continue;
        }
        if let Some(first) = taking_part.get_mut(&sha256) {
            first.libraries.extend(libraries.iter().copied());
            continue;
        }
        let Some(prints) = prints_of
            .query_row(rusqlite::params![sha256, fingerprint_version], |r| r.get(0))
            .optional()
            .map_err(failed)?
        else {
            continue;
        };
        let name = read_chapter_name(
            loose
                .rel_path
                .rsplit_once('/')
                .map_or(loose.rel_path.as_str(), |(_, last)| last),
        );
        taking_part.insert(
            sha256.clone(),
            Chapter {
                sha256,
                prints,
                root_id: loose.root_id,
                rel_path: loose.rel_path,
                libraries: libraries.clone(),
                name,
            },
        );
    }
    Ok(taking_part.into_values().collect())
}

/// What a chapter pair pairs a chapter with: `chapter_match.kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    /// A volume file, which may hold the chapter's pages.
    Volume,
    /// Another chapter reading the same number, which may be a copy of it.
    SameNumber,
}

impl Kind {
    /// The `chapter_match.kind` value.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Volume => "volume",
            Self::SameNumber => "same_number",
        }
    }

    fn parse(value: &str) -> Option<Self> {
        [Self::Volume, Self::SameNumber]
            .into_iter()
            .find(|kind| kind.as_str() == value)
    }
}

/// A chapter pair as the match pass hands it to [`store`]: `chapter` names
/// the chapter, or either of two chapters of one number, and every figure
/// named for a side is that side's.
#[derive(Debug, Clone, PartialEq)]
pub struct NewChapterPair {
    pub kind: Kind,
    pub chapter: String,
    pub other: String,
    pub c: f64,
    /// Slots in paired runs long enough to count: C's numerator.
    pub long_paired: u32,
    /// The slots of C's longer side the long runs span, first to last.
    pub span: u32,
    pub chapter_slots: u32,
    pub other_slots: u32,
    pub chapter_pages: u32,
    pub other_pages: u32,
    /// The solver's calibration floor, where it accepted one.
    pub floor: Option<f32>,
    /// Paired runs of whole pages, each from the chapter's pages to the
    /// other's.
    pub runs: Vec<(PageRange, PageRange)>,
    /// The first and last of the volume's pages the long runs span; `None`
    /// for two chapters.
    pub volume_pages: Option<(u32, u32)>,
}

impl NewChapterPair {
    /// The same pair named `other` first. C, the long paired slots and the
    /// span belong to neither side, so they stay.
    fn turned(&self) -> Self {
        Self {
            kind: self.kind,
            chapter: self.other.clone(),
            other: self.chapter.clone(),
            c: self.c,
            long_paired: self.long_paired,
            span: self.span,
            chapter_slots: self.other_slots,
            other_slots: self.chapter_slots,
            chapter_pages: self.other_pages,
            other_pages: self.chapter_pages,
            floor: self.floor,
            runs: self.runs.iter().map(|&(a, b)| (b, a)).collect(),
            volume_pages: self.volume_pages,
        }
    }
}

/// A stored chapter pair: a [`Kind::SameNumber`] pair's `new.chapter` is the
/// smaller digest.
#[derive(Debug, Clone, PartialEq)]
pub struct ChapterPair {
    pub id: i64,
    pub new: NewChapterPair,
    /// The versions it was scored under; under any others it counts as not
    /// scored.
    pub fingerprint_version: u32,
    pub scorer_version: u32,
}

/// That a chapter was looked up, with what its lookup read, so a pass can
/// tell when what it would read now differs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChapterMark {
    /// Its name's reading, which its candidates of one number came from;
    /// `None` where the name read no number.
    pub reading: Option<String>,
    /// A digest of the volume files sharing a library with it.
    pub volumes: String,
    /// The libraries with matching on that reach its loose paths, as
    /// [`libraries_mark`] writes them: its candidates of one number are the
    /// chapters sharing one, so a change in them can bring a chapter it was
    /// never scored against while the volume files it shares a library with
    /// stay the same (O778). `None` where the mark was stored before the
    /// store kept them, which says nothing of them: such a chapter is due.
    pub libraries: Option<String>,
    pub fingerprint_version: u32,
    pub scorer_version: u32,
}

/// The text a chapter's mark keeps of its libraries with matching on: their
/// ids ascending, joined by `,` (`{2, 10}` is `"2,10"`), so equal text is an
/// equal set. `chapter_entry::address`, the encoder of a chapter entry's
/// libraries, writes it, so one set has one text in both places.
#[must_use]
pub fn libraries_mark(libraries: &BTreeSet<i64>) -> String {
    let ascending: Vec<i64> = libraries.iter().copied().collect();
    crate::chapter_entry::address(&ascending)
}

/// Store chapter `looked_up`'s lookup, which scored it against the volume
/// files `volumes`, in one transaction: delete every row naming it, on
/// either side, scored under versions other than `mark`'s, since those were
/// read from prints or by a scorer this lookup replaces, except a
/// [`Kind::Volume`] row whose volume is none of `volumes` and a volume's
/// member holds; store `pairs` under `mark`'s versions, a
/// [`Kind::SameNumber`] pair turned to put its smaller digest first, a pair
/// already stored updated in place; and mark `looked_up` with `mark`.
///
/// # Errors
///
/// If a pair is under [`FLOOR`], when nothing is written, or the store
/// refuses a write.
pub fn store(
    conn: &Connection,
    looked_up: &str,
    pairs: &[NewChapterPair],
    volumes: &[&str],
    mark: &ChapterMark,
) -> Result<(), String> {
    debug_assert!(
        (pairs.iter()).all(|pair| pair.chapter == looked_up
            || (pair.kind == Kind::SameNumber && pair.other == looked_up)),
        "each pair stored with a chapter's lookup names that chapter as a chapter"
    );
    debug_assert!(
        (pairs.iter())
            .filter(|pair| pair.kind == Kind::Volume)
            .all(|pair| volumes.contains(&pair.other.as_str())),
        "each volume pair stored with a chapter's lookup is of a volume it scored"
    );
    let kept = |pair: &NewChapterPair| pair.c >= FLOOR;
    if let Some(under) = pairs.iter().find(|&pair| !kept(pair)) {
        return Err(format!(
            "{} and {} are under the floor at C {}, so they are not stored",
            under.chapter, under.other, under.c
        ));
    }
    let failed = |e: rusqlite::Error| format!("storing chapter {looked_up}'s lookup: {e}");
    let tx = Nested::open(conn, "chapter_matches_store").map_err(failed)?;
    replaced(
        &tx,
        looked_up,
        volumes,
        (mark.fingerprint_version, mark.scorer_version),
    )
    .map_err(failed)?;
    for pair in pairs {
        let pair = if pair.kind == Kind::SameNumber && pair.chapter > pair.other {
            pair.turned()
        } else {
            pair.clone()
        };
        let runs: Vec<[u32; 4]> = pair
            .runs
            .iter()
            .map(|(a, b)| [a.start, a.end, b.start, b.end])
            .collect();
        let runs = serde_json::to_string(&runs).map_err(|e| format!("writing runs: {e}"))?;
        tx.execute(
            "INSERT INTO chapter_match
               (kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
                chapter_pages, other_pages, floor, runs, volume_first, volume_last,
                fingerprint_version, scorer_version)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)
             ON CONFLICT (chapter, other) DO UPDATE SET
               kind = excluded.kind, c = excluded.c, long_paired = excluded.long_paired,
               span = excluded.span, chapter_slots = excluded.chapter_slots,
               other_slots = excluded.other_slots, chapter_pages = excluded.chapter_pages,
               other_pages = excluded.other_pages, floor = excluded.floor,
               runs = excluded.runs, volume_first = excluded.volume_first,
               volume_last = excluded.volume_last,
               fingerprint_version = excluded.fingerprint_version,
               scorer_version = excluded.scorer_version, scored_at = datetime('now')",
            rusqlite::params![
                pair.kind.as_str(),
                pair.chapter,
                pair.other,
                pair.c,
                pair.long_paired,
                pair.span,
                pair.chapter_slots,
                pair.other_slots,
                pair.chapter_pages,
                pair.other_pages,
                pair.floor,
                runs,
                pair.volume_pages.map(|(first, _)| first),
                pair.volume_pages.map(|(_, last)| last),
                mark.fingerprint_version,
                mark.scorer_version,
            ],
        )
        .map_err(failed)?;
    }
    tx.execute(
        "INSERT INTO chapter_lookup
           (sha256, reading, volumes, libraries, fingerprint_version, scorer_version)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT (sha256) DO UPDATE SET
           reading = excluded.reading, volumes = excluded.volumes,
           libraries = excluded.libraries,
           fingerprint_version = excluded.fingerprint_version,
           scorer_version = excluded.scorer_version, looked_at = datetime('now')",
        rusqlite::params![
            looked_up,
            mark.reading,
            mark.volumes,
            mark.libraries,
            mark.fingerprint_version,
            mark.scorer_version,
        ],
    )
    .map_err(failed)?;
    tx.commit().map_err(failed)
}

/// Delete the rows naming chapter `looked_up`, on either side, scored under
/// other versions than `fingerprint_version` and `scorer_version`, as
/// [`store`] does for a lookup that scored it against the volume files
/// `volumes`.
fn replaced(
    conn: &Connection,
    looked_up: &str,
    volumes: &[&str],
    (fingerprint_version, scorer_version): (u32, u32),
) -> rusqlite::Result<()> {
    let mut scored_again = conn.prepare(
        "DELETE FROM chapter_match
          WHERE chapter = ?1 AND other = ?2
            AND (fingerprint_version <> ?3 OR scorer_version <> ?4)",
    )?;
    for volume in volumes {
        scored_again.execute(rusqlite::params![
            looked_up,
            volume,
            fingerprint_version,
            scorer_version
        ])?;
    }
    // A volume this lookup did not score, as one not printed again yet, keeps
    // its row of other versions while a volume's member holds it: no volume's
    // lookup scores a chapter, so the row is how the chapter's next lookup
    // knows to score the pair once the volume takes part beside it, anchored
    // or not. A row whose volume is no volume's any more goes, as one no
    // lookup can score while no volume holds it.
    conn.execute(
        "DELETE FROM chapter_match
          WHERE (chapter = ?1 OR other = ?1)
            AND (fingerprint_version <> ?2 OR scorer_version <> ?3)
            AND NOT (kind = ?4
                     AND EXISTS (SELECT 1 FROM member m
                                   JOIN edition e ON e.id = m.edition_id
                                   JOIN work w ON w.id = e.work_id
                                  WHERE m.sha256 = chapter_match.other
                                    AND w.volume IS NOT NULL AND w.chapter_entry = 0))",
        rusqlite::params![
            looked_up,
            fingerprint_version,
            scorer_version,
            Kind::Volume.as_str()
        ],
    )?;
    Ok(())
}

/// Each chapter pair stored under these versions, as its kind, its two
/// digests and its C, by id: the pairs a lookup under them need not score
/// again.
///
/// # Errors
///
/// If the store refuses the read, or a row holds a kind this build does not
/// read.
pub fn current(
    conn: &Connection,
    fingerprint_version: u32,
    scorer_version: u32,
) -> Result<Vec<(Kind, String, String, f64)>, String> {
    under_versions(conn, (fingerprint_version, scorer_version), true)
}

/// Each chapter pair stored under versions other than these, as its kind,
/// its two digests and its C, by id: the pairs a lookup under them scores
/// again where it can.
///
/// # Errors
///
/// If the store refuses the read, or a row holds a kind this build does not
/// read.
pub fn stale(
    conn: &Connection,
    fingerprint_version: u32,
    scorer_version: u32,
) -> Result<Vec<(Kind, String, String, f64)>, String> {
    under_versions(conn, (fingerprint_version, scorer_version), false)
}

/// The chapter pairs stored under `versions` where `under` holds, or under
/// any others where it does not, as [`current`] lists them.
fn under_versions(
    conn: &Connection,
    (fingerprint_version, scorer_version): (u32, u32),
    under: bool,
) -> Result<Vec<(Kind, String, String, f64)>, String> {
    let failed = |e: rusqlite::Error| format!("listing the chapter pairs scored: {e}");
    let rows: Vec<(i64, String, String, String, f64)> = conn
        .prepare(
            "SELECT id, kind, chapter, other, c FROM chapter_match
              WHERE (fingerprint_version = ?1 AND scorer_version = ?2) = ?3
              ORDER BY id",
        )
        .and_then(|mut stmt| {
            stmt.query_map(
                rusqlite::params![fingerprint_version, scorer_version, under],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )?
            .collect()
        })
        .map_err(failed)?;
    rows.into_iter()
        .map(|(id, kind, chapter, other, c)| {
            Ok((
                Kind::parse(&kind)
                    .ok_or_else(|| format!("chapter pair {id} has an unknown kind {kind}"))?,
                chapter,
                other,
                c,
            ))
        })
        .collect()
}

/// The columns [`read_pairs`] reads a pair from, in its order, of
/// `chapter_match` named `p`.
const PAIR_COLUMNS: &str = "p.id, p.kind, p.chapter, p.other, p.c, p.long_paired, p.span,
    p.chapter_slots, p.other_slots, p.chapter_pages, p.other_pages, p.floor, p.runs,
    p.volume_first, p.volume_last, p.fingerprint_version, p.scorer_version";

/// Every stored chapter pair, by id.
///
/// # Errors
///
/// If the store refuses the read, or a row holds a kind or runs this build
/// does not read.
pub fn pairs(conn: &Connection) -> Result<Vec<ChapterPair>, String> {
    read_pairs(
        conn,
        &format!("SELECT {PAIR_COLUMNS} FROM chapter_match p ORDER BY p.id"),
        [],
    )
}

/// Every stored chapter pair derive may read, by id: each scored under the
/// versions of its chapter's own mark, as a lookup writes its pairs and mark
/// under one set of versions in one transaction ([`store`]), so a pair of
/// other versions waits on a lookup still to come; a [`Kind::SameNumber`] pair
/// under both its chapters' marks', as either one's lookup writes it while the
/// other's mark may be older. Never the newest versions in the store: a chapter
/// no lookup has reached since a new print keeps its pairs, and one with no
/// mark, forgotten, has none. The caller checks bars, slots, readings and libraries.
///
/// # Errors
///
/// As [`pairs`].
pub fn readable(conn: &Connection) -> Result<Vec<ChapterPair>, String> {
    // One statement, so one snapshot: `store` does not hold the job lock and
    // can commit beside a derive, and two reads could pair one lookup's marks
    // with another's pairs.
    read_pairs(
        conn,
        &format!(
            "SELECT {PAIR_COLUMNS} FROM chapter_match p
               JOIN chapter_lookup a
                 ON a.sha256 = p.chapter
                AND a.fingerprint_version = p.fingerprint_version
                AND a.scorer_version = p.scorer_version
              WHERE p.kind = ?1
                 OR EXISTS (SELECT 1 FROM chapter_lookup b
                             WHERE b.sha256 = p.other
                               AND b.fingerprint_version = p.fingerprint_version
                               AND b.scorer_version = p.scorer_version)
              ORDER BY p.id"
        ),
        [Kind::Volume.as_str()],
    )
}

/// Whether `pair` places its chapter in its volume: a [`Kind::Volume`] pair at
/// or above [`IN_VOLUME_BAR`] whose chapter has [`MIN_SLOTS`] or more and is
/// no longer than the volume, as the match pass's own anchor reads it. A
/// shorter chapter always finds somewhere to align, and one longer than its
/// volume holds the volume rather than sitting in it, so placed there it would
/// be due again at every change of its volumes. The one definition of the
/// pair's half of an anchor, which derive's placement reads; where the
/// volume's file sits is derive's to check.
#[must_use]
pub fn anchors(pair: &NewChapterPair) -> bool {
    pair.kind == Kind::Volume
        && pair.c >= IN_VOLUME_BAR
        && pair.chapter_slots >= MIN_SLOTS
        && pair.chapter_slots <= pair.other_slots
}

/// Whether `pair` links its two chapters as copies of each other: a
/// [`Kind::SameNumber`] pair at or above [`COPY_BAR`] both of whose chapters
/// have [`MIN_SLOTS`] or more. Both, as a short side always finds somewhere to
/// align, and either may be the short one: the pair names the smaller digest
/// first, whatever its length. The one definition of the pair's half of a
/// link; what the two chapters read as now, where they stand and which
/// libraries reach them are the caller's to check.
#[must_use]
pub fn links_copies(pair: &NewChapterPair) -> bool {
    pair.kind == Kind::SameNumber
        && pair.c >= COPY_BAR
        && pair.chapter_slots >= MIN_SLOTS
        && pair.other_slots >= MIN_SLOTS
}

/// The pairs `sql`, a statement selecting [`PAIR_COLUMNS`], reads under
/// `params`, in its order.
fn read_pairs(
    conn: &Connection,
    sql: &str,
    params: impl rusqlite::Params,
) -> Result<Vec<ChapterPair>, String> {
    let failed = |e: rusqlite::Error| format!("reading the chapter pairs scored: {e}");
    let mut stmt = conn.prepare(sql).map_err(failed)?;
    let mut rows = stmt.query(params).map_err(failed)?;
    let mut pairs = Vec::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let id: i64 = row.get(0).map_err(failed)?;
        let kind: String = row.get(1).map_err(failed)?;
        let runs: String = row.get(12).map_err(failed)?;
        let first: Option<u32> = row.get(13).map_err(failed)?;
        let last: Option<u32> = row.get(14).map_err(failed)?;
        pairs.push(ChapterPair {
            id,
            new: NewChapterPair {
                kind: Kind::parse(&kind)
                    .ok_or_else(|| format!("chapter pair {id} has an unknown kind {kind}"))?,
                chapter: row.get(2).map_err(failed)?,
                other: row.get(3).map_err(failed)?,
                c: row.get(4).map_err(failed)?,
                long_paired: row.get(5).map_err(failed)?,
                span: row.get(6).map_err(failed)?,
                chapter_slots: row.get(7).map_err(failed)?,
                other_slots: row.get(8).map_err(failed)?,
                chapter_pages: row.get(9).map_err(failed)?,
                other_pages: row.get(10).map_err(failed)?,
                floor: row.get(11).map_err(failed)?,
                runs: matches::parse_runs(&runs)
                    .map_err(|why| format!("chapter pair {id}'s runs: {why}"))?,
                volume_pages: first.zip(last),
            },
            fingerprint_version: row.get(15).map_err(failed)?,
            scorer_version: row.get(16).map_err(failed)?,
        });
    }
    Ok(pairs)
}

/// Each chapter looked up, by digest, with its mark.
///
/// # Errors
///
/// If the store refuses the read.
pub fn marks(conn: &Connection) -> Result<HashMap<String, ChapterMark>, String> {
    conn.prepare(
        "SELECT sha256, reading, volumes, libraries, fingerprint_version, scorer_version
           FROM chapter_lookup",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| {
            Ok((
                r.get(0)?,
                ChapterMark {
                    reading: r.get(1)?,
                    volumes: r.get(2)?,
                    libraries: r.get(3)?,
                    fingerprint_version: r.get(4)?,
                    scorer_version: r.get(5)?,
                },
            ))
        })?
        .collect()
    })
    .map_err(|e| format!("reading the chapters looked up: {e}"))
}

/// Forget that each chapter of `digests` was looked up, keeping its pairs:
/// a chapter that comes back is looked up again, and its pairs, known by
/// digest, are not scored again under the same versions.
///
/// # Errors
///
/// If the store refuses a write; then no mark is forgotten.
pub fn forget(conn: &Connection, digests: &[String]) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("forgetting chapter lookups: {e}");
    let tx = Nested::open(conn, "chapter_matches_forget").map_err(failed)?;
    {
        let mut stmt = tx
            .prepare("DELETE FROM chapter_lookup WHERE sha256 = ?1")
            .map_err(failed)?;
        for digest in digests {
            stmt.execute([digest]).map_err(failed)?;
        }
    }
    tx.commit().map_err(failed)
}

#[cfg(test)]
mod tests;
