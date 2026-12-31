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
/// never copies by C; only a volume holding both on the same pages makes them
/// so ([`same_pages`]).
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

/// C: how much of A long runs cover, times how tightly they sit in B. A
/// chapter scattered across a whole volume covers itself but not tightly.
#[must_use]
pub fn containment_score(long_paired: u32, a: u32, span_b: u32) -> f64 {
    if a == 0 || span_b == 0 {
        return 0.0;
    }
    let lp = f64::from(long_paired);
    (lp / f64::from(a)) * (lp / f64::from(span_b))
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
    /// C over all of the shorter side's slots. [`Self::c`] leaves out a few a
    /// chapter's volume may not print, which says whether the pair is a match
    /// but not which of two volumes holds more of the chapter: one with 16 of
    /// its 20 slots can reach 1.0 where the one with all 20 does not. So pairs
    /// are held to the bars by [`Self::c`] and ranked by this.
    #[must_use]
    pub fn whole_c(&self) -> f64 {
        let shorter = self.chapter_slots.min(self.other_slots);
        containment_score(self.long_paired, shorter, self.span)
    }

    /// The same pair named `other` first. C, the long paired slots and the
    /// span belong to neither side, so they stay.
    pub(crate) fn turned(&self) -> Self {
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

/// Store chapter `looked_up`'s lookup, which scored it against `volumes`, in one
/// transaction: delete stale unsplit rows naming it (except un-rescored volume
/// rows held by a volume's own member), upsert `pairs` while preserving split
/// state and provenance, and record `mark`.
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
            AND state <> 'split'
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
    // Keep unsplit rows for un-rescored volumes only while a non-chapter
    // volume member still holds `other` (placed chapters do not qualify).
    conn.execute(
        "DELETE FROM chapter_match
          WHERE (chapter = ?1 OR other = ?1)
            AND state <> 'split'
            AND (fingerprint_version <> ?2 OR scorer_version <> ?3)
            AND NOT (kind = ?4
                     AND EXISTS (SELECT 1 FROM member m
                                   JOIN edition e ON e.id = m.edition_id
                                   JOIN work w ON w.id = e.work_id
                                  WHERE m.sha256 = chapter_match.other
                                    AND w.volume IS NOT NULL AND w.chapter_entry = 0
                                    AND m.copy_chapter IS NOT 1))",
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

/// The volume files each chapter, by digest, anchors in ([`anchors`]) at the bar
/// over all its slots too ([`NewChapterPair::whole_c`]), by its pairs under these
/// versions. A chapter at the bar only without its end pages has none here: a
/// volume to come may hold more of it.
///
/// # Errors
///
/// As [`pairs`].
pub fn whole_in(
    conn: &Connection,
    fingerprint_version: u32,
    scorer_version: u32,
) -> Result<HashMap<String, Vec<String>>, String> {
    let scored = read_pairs(
        conn,
        &format!(
            "SELECT {PAIR_COLUMNS} FROM chapter_match p
              WHERE p.kind = ?1 AND p.fingerprint_version = ?2 AND p.scorer_version = ?3
              ORDER BY p.id"
        ),
        rusqlite::params![Kind::Volume.as_str(), fingerprint_version, scorer_version],
    )?;
    let mut volumes: HashMap<String, Vec<String>> = HashMap::new();
    for pair in scored.into_iter().map(|pair| pair.new) {
        if anchors(&pair) && pair.whole_c() >= IN_VOLUME_BAR {
            volumes.entry(pair.chapter).or_default().push(pair.other);
        }
    }
    Ok(volumes)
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
    read_pairs(conn, &readable_sql(""), [Kind::Volume.as_str()])
}

/// The pairs [`readable`] gives between two of `digests`, by id, read by the
/// index on `chapter`: a work's panel asks only of the files the work holds,
/// and reading every pair in the store for it grows with the library.
///
/// # Errors
///
/// As [`pairs`].
pub fn readable_among(conn: &Connection, digests: &[&str]) -> Result<Vec<ChapterPair>, String> {
    let among = serde_json::to_string(digests).map_err(|e| format!("writing digests: {e}"))?;
    read_pairs(
        conn,
        &readable_sql(READABLE_AMONG),
        rusqlite::params![Kind::Volume.as_str(), among],
    )
}

/// [`readable_among`]'s narrowing of [`readable_sql`], its digests bound as
/// one JSON array at `?2`. The `+` keeps `other` out of the index's key: with
/// both columns in it SQLite seeks once for each two of the digests, the
/// square of a work's files, where the chapters alone are one seek each.
const READABLE_AMONG: &str = "AND p.chapter IN (SELECT value FROM json_each(?2))
                AND +p.other IN (SELECT value FROM json_each(?2))";

/// [`readable`]'s statement, further narrowed by `among`, a condition on `p`
/// opening with `AND`, or empty. [`Kind::Volume`]'s value binds at `?1`.
fn readable_sql(among: &str) -> String {
    // One statement, so one snapshot: `store` does not hold the job lock and
    // can commit beside a derive, and two reads could pair one lookup's marks
    // with another's pairs.
    format!(
        "SELECT {PAIR_COLUMNS} FROM chapter_match p
           JOIN chapter_lookup a
             ON a.sha256 = p.chapter
            AND a.fingerprint_version = p.fingerprint_version
            AND a.scorer_version = p.scorer_version
          WHERE p.state <> 'split'
            {among}
            AND (p.kind = ?1
                 OR EXISTS (SELECT 1 FROM chapter_lookup b
                             WHERE b.sha256 = p.other
                               AND b.fingerprint_version = p.fingerprint_version
                               AND b.scorer_version = p.scorer_version))
          ORDER BY p.id"
    )
}

/// Every stored [`Kind::SameNumber`] pair marked split, by id, of any versions.
///
/// # Errors
///
/// As [`pairs`].
pub(crate) fn split_copies(conn: &Connection) -> Result<Vec<ChapterPair>, String> {
    read_pairs(
        conn,
        &format!(
            "SELECT {PAIR_COLUMNS} FROM chapter_match p
              WHERE p.state = 'split' AND p.kind = ?1
              ORDER BY p.id"
        ),
        [Kind::SameNumber.as_str()],
    )
}

/// Set each chapter pair of `ids` not already in `state` to it, answering how
/// many changed. A Split records `by`, the timestamp, and `split_group` (the
/// first of `ids`, which [`splits_for`] sets to the pair named); Undo clears
/// all three.
///
/// # Errors
///
/// If the store refuses a write; then none is kept.
pub fn set_state(
    conn: &Connection,
    ids: &[i64],
    state: crate::matches::State,
    by: Option<i64>,
) -> Result<usize, String> {
    let failed = |e: rusqlite::Error| format!("marking chapter pairs {state:?}: {e}");
    let split = state == crate::matches::State::Split;
    let tx = Nested::open(conn, "chapter_matches_set_state").map_err(failed)?;
    let mut changed = 0;
    for id in ids {
        changed += tx
            .execute(
                "UPDATE chapter_match
                    SET state = ?2, split_by = ?3,
                        split_at = CASE WHEN ?4 THEN datetime('now') END, split_group = ?5
                  WHERE id = ?1 AND state <> ?2",
                rusqlite::params![
                    id,
                    state.as_str(),
                    by.filter(|_| split),
                    split,
                    ids.first().filter(|_| split)
                ],
            )
            .map_err(failed)?;
    }
    tx.commit().map_err(failed)?;
    Ok(changed)
}

/// What a Split of chapter pair `id` sets apart: `id` first, then by id every
/// unsplit readable anchoring [`Kind::Volume`] pair at `id`'s versions
/// connecting any chapter in `id`'s copy set, by number or by pages
/// ([`same_pages`]), to any non-chapter member or
/// spare of the volume work holding `other`. Returns `None` if `id` is absent
/// or not [`Kind::Volume`].
///
/// # Errors
///
/// If the store refuses a read.
pub fn splits_for(conn: &Connection, id: i64) -> Result<Option<Vec<i64>>, String> {
    let failed =
        |e: rusqlite::Error| format!("reading what a split of chapter pair {id} splits: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let Some((kind, chapter, other, target_fp, target_sc)) = conn
        .query_row(
            "SELECT kind, chapter, other, fingerprint_version, scorer_version
               FROM chapter_match WHERE id = ?1",
            [id],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, u32>(3)?,
                    r.get::<_, u32>(4)?,
                ))
            },
        )
        .optional()
        .map_err(failed)?
    else {
        return Ok(None);
    };
    if Kind::parse(&kind) != Some(Kind::Volume) {
        return Ok(None);
    }
    let works = volume_works_holding(conn, &other).map_err(failed)?;
    let volume_files = volume_work_files(conn, &works).map_err(failed)?;
    if volume_files.is_empty() {
        return Ok(Some(vec![id]));
    }
    let pairs = readable(conn)?;
    let versions = (target_fp, target_sc);
    let of_versions: Vec<&ChapterPair> = pairs
        .iter()
        .filter(|pair| (pair.fingerprint_version, pair.scorer_version) == versions)
        .collect();
    let sets = copy_sets(conn, &[&chapter], &of_versions, &works)?;
    let set = sets.get(&chapter);
    let in_set = |other: &String| *other == chapter || set.is_some() && sets.get(other) == set;
    let others = pairs
        .iter()
        .filter(|pair| {
            pair.id != id
                && pair.new.kind == Kind::Volume
                && (pair.fingerprint_version, pair.scorer_version) == versions
                && anchors(&pair.new)
                && in_set(&pair.new.chapter)
                && volume_files.contains(&pair.new.other)
        })
        .map(|pair| pair.id);
    Ok(Some(std::iter::once(id).chain(others).collect()))
}

/// The volume works holding the file `other`, as a member or a spare, that is
/// no chapter there.
fn volume_works_holding(conn: &Connection, other: &str) -> rusqlite::Result<Vec<i64>> {
    conn.prepare(
        "SELECT DISTINCT e.work_id
           FROM edition e
           JOIN work w ON w.id = e.work_id
          WHERE w.volume IS NOT NULL AND w.chapter_entry = 0
            AND (EXISTS (SELECT 1 FROM member m
                          WHERE m.edition_id = e.id AND m.sha256 = ?1
                            AND m.copy_chapter IS NOT 1)
                 OR EXISTS (SELECT 1 FROM spare s
                             WHERE s.edition_id = e.id AND s.sha256 = ?1
                               AND s.copy_chapter IS NOT 1))
          ORDER BY e.work_id",
    )?
    .query_map([other], |r| r.get(0))?
    .collect()
}

/// Every file of the volume works `works` that is no chapter.
fn volume_work_files(conn: &Connection, works: &[i64]) -> rusqlite::Result<HashSet<String>> {
    let mut files = conn.prepare(
        "SELECT m.sha256 FROM member m
           JOIN edition e ON e.id = m.edition_id
          WHERE e.work_id = ?1 AND m.copy_chapter IS NOT 1 AND m.sha256 IS NOT NULL
         UNION
         SELECT s.sha256 FROM spare s
           JOIN edition e ON e.id = s.edition_id
          WHERE e.work_id = ?1 AND s.copy_chapter IS NOT 1",
    )?;
    let mut held = HashSet::new();
    for work in works {
        for digest in files.query_map([work], |r| r.get(0))? {
            held.insert(digest?);
        }
    }
    Ok(held)
}

/// The set of copies each chapter work `work_id` holds stands in ([`copy_sets`]), by
/// the readable pairs between two files of that work: a copy linked only through
/// a file of another work is in no set with the one it is linked to here.
///
/// # Errors
///
/// As [`pairs`].
pub(crate) fn copy_sets_in(
    conn: &Connection,
    work_id: i64,
) -> Result<HashMap<String, String>, String> {
    let held: Vec<String> = conn
        .prepare_cached(
            "SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND m.sha256 IS NOT NULL
             UNION
             SELECT s.sha256 FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE e.work_id = ?1",
        )
        .and_then(|mut stmt| stmt.query_map([work_id], |r| r.get(0))?.collect())
        .map_err(|e| format!("reading the files of work {work_id}: {e}"))?;
    let held: Vec<&str> = held.iter().map(String::as_str).collect();
    let pairs = readable_among(conn, &held)?;
    copy_sets(conn, &held, &pairs.iter().collect::<Vec<_>>(), &[work_id])
}

/// Each of `chapters` that `pairs` link to another as a copy, each chapter the volume
/// works `works` place that is so linked, and each chapter of their sets, with a name
/// for the set, equal for two chapters linked directly or through
/// others, as derive's copy sets link them: a `same_number` link between two chapters
/// whose places are equal, or a link by pages ([`page_links`]) between those of `pairs`
/// that place two chapters in one of the volume works `works`
/// ([`crate::copies::placing_pairs`]), either only between chapters one library with
/// matching on reaches.
fn copy_sets(
    conn: &Connection,
    chapters: &[&str],
    pairs: &[&ChapterPair],
    works: &[i64],
) -> Result<HashMap<String, String>, String> {
    let same_links: Vec<&NewChapterPair> = pairs
        .iter()
        .map(|pair| &pair.new)
        .filter(|pair| links_copies(pair))
        .collect();
    let mut placing = Vec::new();
    for &work in works {
        placing.extend(crate::copies::placing_pairs(conn, work)?);
    }
    let given: HashSet<i64> = pairs.iter().map(|pair| pair.id).collect();
    let chosen: Vec<&NewChapterPair> = placing
        .iter()
        .filter(|pair| given.contains(&pair.id))
        .map(|pair| &pair.new)
        .collect();
    if same_links.is_empty() && chosen.len() < 2 {
        return Ok(HashMap::new());
    }
    let reach = matches::reach(conn)?;
    let mut linked_to: HashMap<&str, Vec<&str>> = HashMap::new();
    for pair in &same_links {
        let (a, b) = (pair.chapter.as_str(), pair.other.as_str());
        linked_to.entry(a).or_default().push(b);
        linked_to.entry(b).or_default().push(a);
    }
    let asked: Vec<&str> = chosen
        .iter()
        .map(|pair| pair.chapter.as_str())
        .chain(chapters.iter().copied())
        .collect();
    // Every chapter a link of any weight leads to, so each one weighed below has its
    // number here, and no other series' chapter is asked for.
    let mut near: BTreeSet<&str> = BTreeSet::new();
    let mut pending = asked.clone();
    while let Some(digest) = pending.pop() {
        if near.insert(digest) {
            pending.extend(linked_to.get(digest).into_iter().flatten());
        }
    }
    let near = serde_json::to_string(&near).map_err(|e| format!("naming chapters: {e}"))?;
    let declared = crate::chapter_entry::declared_chapters_among(conn, &near)?;
    let by_hand = crate::chapter_entry::numbered_by_hand_among(conn, &near)?;
    let mut places: HashMap<&str, Vec<crate::chapter_entry::Place>> = HashMap::new();
    let mut libraries: HashMap<&str, BTreeSet<i64>> = HashMap::new();
    for pair in &chosen {
        let digest = pair.chapter.as_str();
        if !libraries.contains_key(digest) {
            libraries.insert(digest, chapter_libraries(conn, digest, &reach)?);
        }
    }
    // The links by number of the sets of `chapters` and of each placed chapter, as
    // `page_links` weighs whole sets. A link that touches none of these sets is
    // not weighed: weighing takes two reads a chapter, and the store holds links
    // of every series.
    let mut by_number: Vec<(&str, &str)> = Vec::new();
    let mut walked: HashSet<&str> = HashSet::new();
    let mut pending = asked;
    while let Some(digest) = pending.pop() {
        if !walked.insert(digest) {
            continue;
        }
        for &other in linked_to.get(digest).into_iter().flatten() {
            // A chapter walked before this one weighed the link from its side.
            if walked.contains(other) {
                continue;
            }
            for end in [digest, other] {
                if !places.contains_key(end) {
                    places.insert(end, chapter_places(conn, end, &declared)?);
                }
                if !libraries.contains_key(end) {
                    libraries.insert(end, chapter_libraries(conn, end, &reach)?);
                }
            }
            let same_place = places[digest].iter().any(|place| {
                *place != crate::chapter_entry::Place::Numberless && places[other].contains(place)
            });
            if same_place && !libraries[digest].is_disjoint(&libraries[other]) {
                by_number.push((digest, other));
                pending.push(other);
            }
        }
    }
    let refuting: Vec<(&str, &str)> = pairs
        .iter()
        .map(|pair| &pair.new)
        .filter(|pair| refutes_copies(pair))
        .map(|pair| (pair.chapter.as_str(), pair.other.as_str()))
        .collect();
    let by_pages = page_links(&chosen, &by_number, &refuting, &by_hand, |a, b| {
        !libraries[a].is_disjoint(&libraries[b])
    });
    let links: Vec<(&str, &str)> = by_number.into_iter().chain(by_pages).collect();
    let mut parent: HashMap<&str, &str> = HashMap::new();
    for &(a, b) in &links {
        let (ra, rb) = (root_of(&mut parent, a), root_of(&mut parent, b));
        parent.insert(ra, rb);
    }
    Ok(links
        .iter()
        .flat_map(|&(a, b)| [a, b])
        .map(|digest| (digest.to_owned(), root_of(&mut parent, digest).to_owned()))
        .collect())
}

fn chapter_libraries(
    conn: &Connection,
    sha256: &str,
    reach: &HashMap<i64, BTreeSet<i64>>,
) -> Result<BTreeSet<i64>, String> {
    let failed = |e: rusqlite::Error| format!("reading directories for chapter {sha256}: {e}");
    let roots: Vec<i64> = conn
        .prepare_cached(
            "SELECT mr.root_id
               FROM member m
               JOIN member_root mr ON mr.member_id = m.id
              WHERE m.sha256 = ?1
             UNION ALL
             SELECT m.root_id
               FROM member m
              WHERE m.sha256 = ?1 AND m.root_id IS NOT NULL
             UNION ALL
             SELECT sp.root_id
               FROM spare sp
              WHERE sp.sha256 = ?1 AND sp.root_id IS NOT NULL",
        )
        .and_then(|mut stmt| stmt.query_map([sha256], |r| r.get(0))?.collect())
        .map_err(failed)?;
    Ok(roots
        .into_iter()
        .filter_map(|root| reach.get(&root))
        .flatten()
        .copied()
        .collect())
}

fn chapter_places(
    conn: &Connection,
    sha256: &str,
    declared: &HashMap<String, f64>,
) -> Result<Vec<crate::chapter_entry::Place>, String> {
    if let Some(&number) = declared.get(sha256) {
        return Ok(vec![crate::chapter_entry::Place::Numbered {
            number,
            extra: number.fract() != 0.0,
        }]);
    }
    let failed = |e: rusqlite::Error| format!("reading paths for chapter {sha256}: {e}");
    let rows: Vec<(String, Option<String>)> = conn
        .prepare_cached(
            "SELECT m.path, s.sort_title
               FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
               LEFT JOIN series s ON s.id = w.series_id
              WHERE m.sha256 = ?1
             UNION ALL
             SELECT sp.path, s.sort_title
               FROM spare sp
               JOIN edition e ON e.id = sp.edition_id
               JOIN work w ON w.id = e.work_id
               LEFT JOIN series s ON s.id = w.series_id
              WHERE sp.sha256 = ?1",
        )
        .and_then(|mut stmt| {
            stmt.query_map([sha256], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(failed)?;
    Ok(rows
        .into_iter()
        .map(|(path, series)| {
            let file_name = path.rsplit('/').next().unwrap_or(&path);
            let after_title = series.as_deref().filter(|series| {
                taiyaku_read::chapter_number(series).is_some()
                    && taiyaku_read::title_end(file_name, series).is_some_and(|from| {
                        let read = taiyaku_read::read_chapter_name_from(file_name, from);
                        read.number.is_some() || read.range.is_some()
                    })
            });
            crate::chapter_entry::place_in(file_name, after_title, None)
        })
        .collect())
}

/// Every pair the Split that set chapter pair `id` apart set apart, `id` among
/// them, by id, so Undo restores the whole Split at once; only `id` where it
/// is not split or ungrouped.
///
/// # Errors
///
/// If the store refuses a read.
pub fn split_together(conn: &Connection, id: i64) -> Result<Vec<i64>, String> {
    let failed = |e: rusqlite::Error| format!("reading what split chapter pair {id} with it: {e}");
    let together: Vec<i64> = conn
        .prepare(
            "SELECT id FROM chapter_match
              WHERE state = ?2
                AND split_group = (SELECT split_group FROM chapter_match
                                    WHERE id = ?1 AND state = ?2)
              ORDER BY id",
        )
        .and_then(|mut stmt| {
            stmt.query_map(
                rusqlite::params![id, crate::matches::State::Split.as_str()],
                |r| r.get(0),
            )?
            .collect()
        })
        .map_err(failed)?;
    Ok(if together.contains(&id) {
        together
    } else {
        vec![id]
    })
}

/// A split [`Kind::Volume`] chapter pair as one of its works shows it,
/// collapsed per `split_group`, with the counterpart work's display details.
#[derive(Debug, Clone, PartialEq)]
pub struct KeptChapterApart {
    pub id: i64,
    /// The Split that set this row apart (`coalesce(split_group, id)`).
    pub split: i64,
    pub chapter_sha256: String,
    pub chapter_path: Option<String>,
    pub series: String,
    pub volume: Option<f64>,
    pub volume_end: Option<f64>,
    pub slug: String,
    /// `true` when `work_id` is the volume side (counterpart is the chapter);
    /// `false` when `work_id` holds the chapter (counterpart is the volume).
    pub is_volume_side: bool,
}

/// Split [`Kind::Volume`] rows for `work_id`, collapsed per `split_group`, where
/// either `other` is a non-chapter member/spare of `work_id` or `chapter` is a
/// member/spare of `work_id`. Rows whose counterpart is no longer held by any
/// work are omitted.
///
/// # Errors
///
/// If the store refuses a read.
pub fn kept_apart_for_work(
    conn: &Connection,
    work_id: i64,
) -> Result<Vec<KeptChapterApart>, String> {
    let failed =
        |e: rusqlite::Error| format!("reading work {work_id}'s split chapter matches: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let mut stmt = conn
        .prepare(
            "WITH here_volume AS (
               SELECT m.sha256 FROM member m
                 JOIN edition e ON e.id = m.edition_id
                 JOIN work w ON w.id = e.work_id
                WHERE e.work_id = ?1 AND w.chapter_entry = 0
                  AND m.copy_chapter IS NOT 1 AND m.sha256 IS NOT NULL
               UNION
               SELECT s.sha256 FROM spare s
                 JOIN edition e ON e.id = s.edition_id
                 JOIN work w ON w.id = e.work_id
                WHERE e.work_id = ?1 AND w.chapter_entry = 0
                  AND s.copy_chapter IS NOT 1
             ),
             here_chapter AS (
               SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
                WHERE e.work_id = ?1 AND m.sha256 IS NOT NULL
               UNION
               SELECT s.sha256 FROM spare s JOIN edition e ON e.id = s.edition_id
                WHERE e.work_id = ?1
             ),
             kept AS (
               SELECT p.id,
                      coalesce(p.split_group, p.id) AS split,
                      p.chapter AS chapter_sha256,
                      p.other AS volume_sha256,
                      CASE WHEN p.other IN (SELECT sha256 FROM here_volume) THEN 1 ELSE 0 END
                        AS is_volume_side
                 FROM chapter_match p
                WHERE p.kind = ?2
                  AND p.state = ?3
                  AND (p.other IN (SELECT sha256 FROM here_volume)
                       OR p.chapter IN (SELECT sha256 FROM here_chapter))
             )
             SELECT k.id,
                    k.split,
                    k.chapter_sha256,
                    coalesce(
                      (SELECT m.path FROM member m
                        WHERE m.sha256 = k.chapter_sha256 ORDER BY m.id LIMIT 1),
                      (SELECT s.path FROM spare s
                        WHERE s.sha256 = k.chapter_sha256 ORDER BY s.id LIMIT 1)
                    ),
                    COALESCE(
                      (SELECT MAX(title) FROM series_title
                        WHERE series_id = w.series_id AND is_primary = 1),
                      (SELECT title FROM series_title
                        WHERE series_id = w.series_id ORDER BY rowid LIMIT 1),
                      (SELECT sort_title FROM series WHERE id = w.series_id),
                      w.title
                    ),
                    w.volume,
                    w.volume_end,
                    w.slug,
                    k.is_volume_side
               FROM kept k
               JOIN work w ON w.id = CASE
                 WHEN k.is_volume_side = 1 THEN coalesce(
                   (SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
                     WHERE m.sha256 = k.chapter_sha256 ORDER BY m.id LIMIT 1),
                   (SELECT e.work_id FROM spare s JOIN edition e ON e.id = s.edition_id
                     WHERE s.sha256 = k.chapter_sha256 ORDER BY s.id LIMIT 1)
                 )
                 ELSE coalesce(
                   (SELECT e.work_id FROM member m
                      JOIN edition e ON e.id = m.edition_id
                      JOIN work vw ON vw.id = e.work_id
                     WHERE m.sha256 = k.volume_sha256 AND m.copy_chapter IS NOT 1
                     ORDER BY (vw.volume IS NOT NULL AND vw.chapter_entry = 0) DESC, m.id LIMIT 1),
                   (SELECT e.work_id FROM spare s
                      JOIN edition e ON e.id = s.edition_id
                      JOIN work vw ON vw.id = e.work_id
                     WHERE s.sha256 = k.volume_sha256 AND s.copy_chapter IS NOT 1
                     ORDER BY (vw.volume IS NOT NULL AND vw.chapter_entry = 0) DESC, s.id LIMIT 1)
                 )
               END
              ORDER BY (k.id = k.split) DESC, k.id",
        )
        .map_err(failed)?;
    let rows = stmt
        .query_map(
            rusqlite::params![
                work_id,
                Kind::Volume.as_str(),
                crate::matches::State::Split.as_str(),
            ],
            |r| {
                Ok(KeptChapterApart {
                    id: r.get(0)?,
                    split: r.get(1)?,
                    chapter_sha256: r.get(2)?,
                    chapter_path: r.get(3)?,
                    series: r.get(4)?,
                    volume: r.get(5)?,
                    volume_end: r.get(6)?,
                    slug: r.get(7)?,
                    is_volume_side: r.get(8)?,
                })
            },
        )
        .map_err(failed)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(failed)?;
    let mut seen_splits = HashSet::new();
    let mut kept: Vec<KeptChapterApart> = rows
        .into_iter()
        .filter(|row| seen_splits.insert(row.split))
        .collect();
    kept.sort_by_key(|row| row.id);
    Ok(kept)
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
    sits_in(pair) && pair.c >= IN_VOLUME_BAR
}

/// Whether `pair` is of a chapter long enough to match and a volume no shorter
/// than it, whatever it scores: [`anchors`] without the bar.
pub(crate) fn sits_in(pair: &NewChapterPair) -> bool {
    pair.kind == Kind::Volume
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

/// Whether `a` and `b` make their chapters copies whatever their numbers:
/// both anchor ([`anchors`]) in one volume file and their runs cover exactly
/// the same set of its pages, one or more. A volume prints each page once, so
/// two chapters on its identical stretch are one chapter twice (O768); pages
/// that only overlap, or the same pages of two files, prove nothing. The one
/// definition of a link by pages; which pair anchors a chapter, and which
/// libraries reach the two, are the caller's to check.
#[must_use]
pub fn same_pages(a: &NewChapterPair, b: &NewChapterPair) -> bool {
    a.chapter != b.chapter && a.other == b.other && anchors(a) && anchors(b) && {
        let pages = covered(a);
        !pages.is_empty() && pages == covered(b)
    }
}

/// The pages of `pair`'s other file that its runs cover.
fn covered(pair: &NewChapterPair) -> BTreeSet<u32> {
    pair.runs
        .iter()
        .flat_map(|(_, other)| other.start..=other.end)
        .collect()
}

/// Whether `pair` says its two chapters are not copies: a [`Kind::SameNumber`]
/// pair scored under [`COPY_BAR`], which no rule by pages overrides
/// (controller's call 3).
#[must_use]
pub fn refutes_copies(pair: &NewChapterPair) -> bool {
    pair.kind == Kind::SameNumber && pair.c < COPY_BAR
}

/// The links by pages among `chosen`, the pair that places each chapter, that
/// fold nothing a measurement or a person gainsays (§5): [`same_pages`], the
/// caller's `may_link`, and between the two sets a link would join no
/// `refuting` pair ([`refutes_copies`]), no two stretches of one volume file,
/// and in neither a chapter numbered by hand (`by_hand`), sets taken as
/// `linked` and the links before it make them, in digest order. Derive's copy
/// sets and a Split both read it.
pub(crate) fn page_links<'p>(
    chosen: &[&'p NewChapterPair],
    linked: &[(&'p str, &'p str)],
    refuting: &[(&'p str, &'p str)],
    by_hand: &'p HashSet<String>,
    may_link: impl Fn(&str, &str) -> bool,
) -> Vec<(&'p str, &'p str)> {
    // By the pages covered too, which `same_pages` asks of every two: a volume of
    // many chapters is compared by stretch, not each chapter with every other.
    let mut on_file: BTreeMap<(&str, BTreeSet<u32>), Vec<&'p NewChapterPair>> = BTreeMap::new();
    for &pair in chosen {
        on_file
            .entry((pair.other.as_str(), covered(pair)))
            .or_default()
            .push(pair);
    }
    let mut candidates: Vec<(&'p str, &'p str)> = Vec::new();
    for anchored in on_file.values() {
        for (at, a) in anchored.iter().enumerate() {
            for b in &anchored[at + 1..] {
                let (x, y) = (a.chapter.as_str(), b.chapter.as_str());
                if same_pages(a, b) && may_link(x, y) {
                    candidates.push(if x < y { (x, y) } else { (y, x) });
                }
            }
        }
    }
    candidates.sort_unstable();
    candidates.dedup();
    let mut parent: HashMap<&'p str, &'p str> = HashMap::new();
    for &(a, b) in linked {
        let (ra, rb) = (root_of(&mut parent, a), root_of(&mut parent, b));
        parent.insert(ra, rb);
    }
    // No link by pages joins such a set, so its root stands throughout.
    let numbered: HashSet<&str> = by_hand
        .iter()
        .map(|chapter| root_of(&mut parent, chapter))
        .collect();
    // The pages each set's chapters cover of their volume files, by its root.
    // Two copies `linked` by number can cover different ones, so a link at each
    // would put two stretches in one set, which shows the pages of one alone.
    let mut stretches: HashMap<&str, HashSet<(&str, BTreeSet<u32>)>> = HashMap::new();
    for &pair in chosen {
        let pages = covered(pair);
        if !pages.is_empty() {
            stretches
                .entry(root_of(&mut parent, &pair.chapter))
                .or_default()
                .insert((pair.other.as_str(), pages));
        }
    }
    let on_two = |one: Option<&HashSet<(&str, BTreeSet<u32>)>>,
                  two: Option<&HashSet<(&str, BTreeSet<u32>)>>| {
        one.into_iter().flatten().any(|(file, pages)| {
            two.into_iter()
                .flatten()
                .any(|(other, on)| other == file && on != pages)
        })
    };
    let mut links = Vec::new();
    for (a, b) in candidates {
        let (ra, rb) = (root_of(&mut parent, a), root_of(&mut parent, b));
        if ra != rb {
            let gainsaid = numbered.contains(ra)
                || numbered.contains(rb)
                || on_two(stretches.get(ra), stretches.get(rb))
                || refuting.iter().any(|&(u, v)| {
                    let (ru, rv) = (root_of(&mut parent, u), root_of(&mut parent, v));
                    (ru == ra && rv == rb) || (ru == rb && rv == ra)
                });
            if gainsaid {
                continue;
            }
            parent.insert(ra, rb);
            let joined = stretches.remove(ra).unwrap_or_default();
            stretches.entry(rb).or_default().extend(joined);
        }
        links.push((a, b));
    }
    links
}

/// The set `at` stands in, as a union of links names it: the digest its
/// parents end at.
fn root_of<'p>(parent: &mut HashMap<&'p str, &'p str>, at: &'p str) -> &'p str {
    let mut top = at;
    while let Some(&up) = parent.get(top)
        && up != top
    {
        top = up;
    }
    let mut step = at;
    while step != top {
        let up = parent.insert(step, top).unwrap_or(top);
        step = up;
    }
    top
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
