//! The match store: pairs of files scored by content, the files the match
//! pass has looked up, and which files take part. Design:
//! `docs/superpowers/specs/2026-11-19-content-matching-volume-joins-design.md`,
//! §1 and §3.
//!
//! A pair is known by its two digests, the smaller first. Whether it joins is
//! not stored: derive decides that from V, the state and the rules each time.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension};
use taiyaku_core::{Direction, PageRange};

use crate::{Nested, scan};

/// The V from which a pair joins, a pair exactly at it included: the bar the
/// volume test froze, which `taiyaku-cli`'s `the_server_bar_is_the_frozen_bar`
/// holds this equal to.
pub const BAR: f64 = 0.87;

/// The C from which a candidate's stretch of a pack counts, a stretch exactly
/// at it included: the bar the print test froze for its `pack` line
/// (`print_test/bars.json`), which `taiyaku-cli`'s
/// `the_server_pack_bar_is_the_frozen_bar` holds this equal to.
pub const PACK_BAR: f64 = 0.495_655_848_546_315_06;

/// The V from which a pair is stored; under it only the file's lookup is.
/// Pairs between this and [`BAR`] are kept for the align suggestions of spec
/// §7, which score nothing of their own.
pub const FLOOR: f64 = 0.6;

/// A pair's `content_match.state`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    /// As the match pass stored it.
    Scored,
    /// Kept apart by an admin, so no derive joins it.
    Split,
}

impl State {
    /// The `content_match.state` value.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Scored => "scored",
            Self::Split => "split",
        }
    }

    fn parse(value: &str) -> Option<Self> {
        [Self::Scored, Self::Split]
            .into_iter()
            .find(|state| state.as_str() == value)
    }
}

/// An admin's `content_match.decision` on a pair (align suggestions spec §2
/// and §5); a pair with none is open.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    /// Counts a pair that is not split as one at the bar.
    Accepted,
    /// Off the open list; derive never reads it, so it keeps nothing apart.
    Dismissed,
}

impl Decision {
    /// The `content_match.decision` value.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Accepted => "accepted",
            Self::Dismissed => "dismissed",
        }
    }

    pub(crate) fn parse(value: &str) -> Option<Self> {
        [Self::Accepted, Self::Dismissed]
            .into_iter()
            .find(|decision| decision.as_str() == value)
    }
}

/// A scored pair as the match pass hands it to [`store`]: either digest may
/// come first, and every figure named for a side is that side's.
#[derive(Debug, Clone, PartialEq)]
pub struct NewPair {
    pub sha_a: String,
    pub sha_b: String,
    pub v: f64,
    /// Slots in paired runs long enough to count: V's numerator.
    pub long_paired: u32,
    pub a_slots: u32,
    pub b_slots: u32,
    pub a_pages: u32,
    pub b_pages: u32,
    /// The solver's calibration floor, where it accepted one.
    pub floor: Option<f32>,
    /// Paired runs of whole pages, each from a's pages to b's.
    pub runs: Vec<(PageRange, PageRange)>,
}

impl NewPair {
    /// The same pair named b first.
    fn turned(&self) -> Self {
        Self {
            sha_a: self.sha_b.clone(),
            sha_b: self.sha_a.clone(),
            v: self.v,
            long_paired: self.long_paired,
            a_slots: self.b_slots,
            b_slots: self.a_slots,
            a_pages: self.b_pages,
            b_pages: self.a_pages,
            floor: self.floor,
            runs: self.runs.iter().map(|&(a, b)| (b, a)).collect(),
        }
    }
}

/// A stored pair: `new.sha_a` is the smaller digest.
#[derive(Debug, Clone, PartialEq)]
pub struct Pair {
    pub id: i64,
    pub new: NewPair,
    pub state: State,
    pub decision: Option<Decision>,
}

impl Pair {
    /// V at or above BAR, or accepted by an admin: the pairs derive applies
    /// when they are not split (spec §2).
    #[must_use]
    pub fn at_bar(&self) -> bool {
        self.new.v >= BAR || self.decision == Some(Decision::Accepted)
    }
}

/// A file that takes part in matching (spec §1).
#[derive(Debug, Clone, PartialEq)]
pub struct Participant {
    pub sha256: String,
    /// Its `fingerprint.prints`.
    pub prints: Vec<u8>,
    pub work_id: i64,
    /// The key its edition's set of copies goes by, the edition's own or the
    /// one it is a copy of (`edition.copy_of`): with `work_id`, which files
    /// are copies of one another.
    pub set_key: String,
    pub series_id: Option<i64>,
    pub volume: f64,
    /// Its work's range end, `None` for a single volume: the lookup offers a
    /// file only files of its shape (copies spec §2).
    pub volume_end: Option<f64>,
    /// Its work's, which orders a spread's halves.
    pub reading: Direction,
    /// Each library with matching on that reaches one of its directories.
    pub libraries: BTreeSet<i64>,
}

/// Each directory a library with matching on reaches
/// ([`crate::reach::of_libraries`]), with every such library. Pauses are not
/// asked, so a pause never undoes a join: it holds a directory's scans back,
/// not the files it already holds.
///
/// # Errors
///
/// If the store refuses a read.
pub fn reach(conn: &Connection) -> Result<HashMap<i64, BTreeSet<i64>>, String> {
    let failed = |e: rusqlite::Error| format!("reading which libraries match by content: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let on: Vec<i64> = conn
        .prepare("SELECT id FROM library WHERE match_by_content ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .map_err(failed)?;
    let roots = scan::roots(conn)?;
    let mut reached: HashMap<i64, BTreeSet<i64>> = HashMap::new();
    for library in on {
        for root in crate::reach::of_libraries(&roots, &[library]) {
            reached.entry(root).or_default().insert(library);
        }
    }
    Ok(reached)
}

/// Every file that takes part, by digest: the only member of its edition, in a
/// work with a volume, never a chapter entry, whose hand number only places it
/// in its series, with a `whole` fingerprint of `fingerprint_version`,
/// under a directory (its own or a copy's) a library with matching on
/// reaches ([`reach`]), and no chapter by its own reading. One per digest, the
/// first such member's: the lookup and the pair store know a file by its
/// digest, and a digest paired with itself is no pair.
///
/// # Errors
///
/// If the store refuses a read, or a work's reading direction is neither
/// `rtl` nor `ltr`.
pub fn participants(
    conn: &Connection,
    fingerprint_version: u32,
) -> Result<Vec<Participant>, String> {
    let failed = |e: rusqlite::Error| format!("listing the files matched by content: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let reach = reach(conn)?;
    let mut libraries_of: HashMap<i64, BTreeSet<i64>> = HashMap::new();
    {
        let mut stmt = conn
            .prepare("SELECT member_id, root_id FROM member_root")
            .map_err(failed)?;
        let mut rows = stmt.query([]).map_err(failed)?;
        while let Some(row) = rows.next().map_err(failed)? {
            let (member, root): (i64, i64) =
                (row.get(0).map_err(failed)?, row.get(1).map_err(failed)?);
            if let Some(libraries) = reach.get(&root) {
                libraries_of
                    .entry(member)
                    .or_default()
                    .extend(libraries.iter().copied());
            }
        }
    }
    // A member that is a chapter by its own reading (`member.copy_chapter`),
    // as one placed in a volume's work is, takes no part, alone in its edition
    // or not: a chapter's lookup asks these files as volumes, and would find a
    // placed copy of itself among them. Loose, it takes part as a chapter in
    // `chapter_matches::chapters`, which reads a chapter the same way, so no
    // digest is listed as both.
    let mut stmt = conn
        .prepare(
            "SELECT m.id, m.sha256, f.prints, w.id, w.series_id, w.volume, w.reading,
                    w.volume_end, COALESCE(e.copy_of, e.key)
               FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
               JOIN fingerprint f ON f.sha256 = m.sha256
              WHERE f.outcome = 'whole' AND f.version = ?1 AND w.volume IS NOT NULL
                AND w.chapter_entry = 0 AND m.copy_chapter IS NOT 1
                AND (SELECT count(*) FROM member o WHERE o.edition_id = m.edition_id) = 1
              ORDER BY m.sha256, m.id",
        )
        .map_err(failed)?;
    let mut rows = stmt.query([fingerprint_version]).map_err(failed)?;
    let mut taking_part: Vec<Participant> = Vec::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let member: i64 = row.get(0).map_err(failed)?;
        let sha256: String = row.get(1).map_err(failed)?;
        let Some(libraries) = libraries_of.remove(&member) else {
            continue;
        };
        if taking_part.last().is_some_and(|last| last.sha256 == sha256) {
            continue;
        }
        let reading: String = row.get(6).map_err(failed)?;
        taking_part.push(Participant {
            prints: row.get(2).map_err(failed)?,
            work_id: row.get(3).map_err(failed)?,
            set_key: row.get(8).map_err(failed)?,
            series_id: row.get(4).map_err(failed)?,
            volume: row.get(5).map_err(failed)?,
            volume_end: row.get(7).map_err(failed)?,
            reading: match reading.as_str() {
                "rtl" => Direction::RightToLeft,
                "ltr" => Direction::LeftToRight,
                other => {
                    return Err(format!("{sha256}'s work reads `{other}`, not rtl or ltr"));
                }
            },
            sha256,
            libraries,
        });
    }
    Ok(taking_part)
}

/// What a lookup read of its file beside its prints, kept with the file's
/// mark: a lookup offers a file its copies' partners and only files of its
/// shape, so a mark holds only while both stand.
#[derive(Debug, Clone, PartialEq)]
pub struct Under {
    /// The other copies of its set taking part, by digest, in order.
    pub copies: Vec<String>,
    /// A range book's first and last volume; `None` for a single volume, as
    /// every single volume is of one shape.
    pub range: Option<(f64, f64)>,
}

/// A file to mark looked up, by digest, with what its lookup read; `None`
/// says nothing of it, so the match pass looks the file up once more.
pub type Mark<'a> = (&'a str, Option<&'a Under>);

/// Every digest the match pass has looked up, with what its lookup read, or
/// `None` where its mark does not say ([`store`]) or was made under other
/// versions than these: a file looked up under another print or scorer is
/// due again. Such a mark is still listed, so the mark of a file that takes
/// no part is still found and forgotten.
///
/// # Errors
///
/// If the store refuses the read.
pub fn looked_up(
    conn: &Connection,
    fingerprint_version: u32,
    scorer_version: u32,
) -> Result<HashMap<String, Option<Under>>, String> {
    conn.prepare(
        "SELECT sha256, copies, range_start, range_end,
                fingerprint_version = ?1 AND scorer_version = ?2
           FROM match_lookup",
    )
    .and_then(|mut stmt| {
        stmt.query_map(
            rusqlite::params![fingerprint_version, scorer_version],
            |r| {
                let copies: Option<String> = r.get(1)?;
                let range = (r.get::<_, Option<f64>>(2)?).zip(r.get::<_, Option<f64>>(3)?);
                let these_versions: bool = r.get(4)?;
                let under = copies.filter(|_| these_versions).map(|copies| Under {
                    copies: copies.split_whitespace().map(str::to_owned).collect(),
                    range,
                });
                Ok((r.get(0)?, under))
            },
        )?
        .collect()
    })
    .map_err(|e| format!("listing the files looked up: {e}"))
}

/// Whether no derive has run since the upgrade to copies (`034_copies.sql`),
/// so every work's range end may still read NULL and a listing would offer a
/// range book as its first volume: the match pass lists nothing until then.
///
/// # Errors
///
/// If the store refuses the read.
pub fn awaiting_a_derive(conn: &Connection) -> Result<bool, String> {
    conn.query_row("SELECT EXISTS (SELECT 1 FROM derive_owed)", [], |r| {
        r.get(0)
    })
    .map_err(|e| format!("reading whether a derive is owed: {e}"))
}

/// Forget that each of `digests` was looked up, all in one transaction: for
/// the marks of files that take no part now. A lookup offers a file only the
/// files taking part beside it, so a file whose mark outlived its absence
/// would come back never due, and never offered to a file looked up while it
/// was away.
///
/// # Errors
///
/// If the store refuses a write; then no mark is forgotten.
pub fn forget(conn: &Connection, digests: &[String]) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("forgetting lookups: {e}");
    let tx = Nested::open(conn, "matches_forget").map_err(failed)?;
    {
        let mut stmt = tx
            .prepare("DELETE FROM match_lookup WHERE sha256 = ?1")
            .map_err(failed)?;
        for digest in digests {
            stmt.execute([digest]).map_err(failed)?;
        }
    }
    tx.commit().map_err(failed)
}

/// Every stored pair's `(sha_a, sha_b)`, the smaller digest first, split or
/// not and of any versions: the pairs a lookup follows to the files its file
/// and its copy set are paired with, which a pair of another print still
/// links until it is scored again. [`current`] names those a lookup need not
/// score.
///
/// # Errors
///
/// If the store refuses the read.
pub fn scored(conn: &Connection) -> Result<HashSet<(String, String)>, String> {
    conn.prepare("SELECT sha_a, sha_b FROM content_match")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("listing the pairs scored: {e}"))
}

/// Each pair stored under these versions, split or not, as `(sha_a, sha_b)`
/// with the smaller digest first: the pairs a lookup under them need not
/// score again. A pair of other versions is scored again on its next lookup.
///
/// # Errors
///
/// If the store refuses the read.
pub fn current(
    conn: &Connection,
    fingerprint_version: u32,
    scorer_version: u32,
) -> Result<HashSet<(String, String)>, String> {
    conn.prepare(
        "SELECT sha_a, sha_b FROM content_match
          WHERE fingerprint_version = ?1 AND scorer_version = ?2",
    )
    .and_then(|mut stmt| {
        stmt.query_map(
            rusqlite::params![fingerprint_version, scorer_version],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?
        .collect()
    })
    .map_err(|e| format!("listing the pairs scored under these versions: {e}"))
}

/// Store one file's lookup: `pairs`, each turned to put its smaller digest
/// first, and the mark that `looked_up` was looked up under these versions,
/// saying nothing of what the lookup read ([`Mark`]), all in one
/// transaction. A pair already stored under these versions keeps its row; a
/// row stored under others takes the new score in place, or is kept or
/// deleted, as [`store_marking`] says.
///
/// # Errors
///
/// If a pair is under [`FLOOR`], when nothing is written, or the store
/// refuses a write.
pub fn store(
    conn: &Connection,
    pairs: &[NewPair],
    looked_up: &str,
    fingerprint_version: u32,
    scorer_version: u32,
) -> Result<(), String> {
    store_marking(
        conn,
        pairs,
        &[(looked_up, None)],
        fingerprint_version,
        scorer_version,
    )
}

/// [`store`] with a mark for each of `looked_up`, none included, with what
/// its lookup read, all in one transaction: a copy's lookup stores its pairs with no mark, and its set's
/// closing stores its own pairs with the marks the set's lookups left, so a
/// pass stopped between the two leaves the copies due.
///
/// A row stored under other versions takes the new score in place, keeping
/// its Split, unless it is joined and the new V is under [`BAR`]. A row of
/// other versions no lookup stored again goes once both its files are marked
/// under these versions, unless it is split, decided or joined.
///
/// # Errors
///
/// As [`store`]'s; a refusal writes no pair and no mark.
pub fn store_marking(
    conn: &Connection,
    pairs: &[NewPair],
    looked_up: &[Mark<'_>],
    fingerprint_version: u32,
    scorer_version: u32,
) -> Result<(), String> {
    let kept = |pair: &NewPair| pair.v >= FLOOR;
    if let Some(under) = pairs.iter().find(|&pair| !kept(pair)) {
        return Err(format!(
            "{} and {} are under the floor at V {}, so they are not stored",
            under.sha_a, under.sha_b, under.v
        ));
    }
    let failed = |e: rusqlite::Error| format!("storing pairs and marking {looked_up:?}: {e}");
    let tx = Nested::open(conn, "matches_store").map_err(failed)?;
    for pair in pairs {
        let pair = if pair.sha_a > pair.sha_b {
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
        // In place, so the row's id still joins the editions it joined, and
        // its Split stands until an admin's Undo. A join holds through a new
        // print, and only a Split takes a joined pair apart (the owner's
        // ruling), so a joined row keeps its old figures under the bar.
        tx.execute(
            "INSERT INTO content_match
               (sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor, runs,
                fingerprint_version, scorer_version)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
             ON CONFLICT (sha_a, sha_b) DO UPDATE SET
               v = excluded.v, long_paired = excluded.long_paired,
               a_slots = excluded.a_slots, b_slots = excluded.b_slots,
               a_pages = excluded.a_pages, b_pages = excluded.b_pages,
               floor = excluded.floor, runs = excluded.runs,
               fingerprint_version = excluded.fingerprint_version,
               scorer_version = excluded.scorer_version, scored_at = datetime('now')
             WHERE NOT (content_match.fingerprint_version = excluded.fingerprint_version
                        AND content_match.scorer_version = excluded.scorer_version)
               AND (excluded.v >= ?13
                    OR NOT EXISTS (SELECT 1 FROM edition WHERE joined_by = content_match.id))",
            rusqlite::params![
                pair.sha_a,
                pair.sha_b,
                pair.v,
                pair.long_paired,
                pair.a_slots,
                pair.b_slots,
                pair.a_pages,
                pair.b_pages,
                pair.floor,
                runs,
                fingerprint_version,
                scorer_version,
                BAR,
            ],
        )
        .map_err(failed)?;
    }
    for &(digest, under) in looked_up {
        let range = under.and_then(|under| under.range);
        tx.execute(
            "INSERT INTO match_lookup
               (sha256, fingerprint_version, scorer_version, copies, range_start, range_end)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT (sha256) DO UPDATE SET
               fingerprint_version = excluded.fingerprint_version,
               scorer_version = excluded.scorer_version, copies = excluded.copies,
               range_start = excluded.range_start, range_end = excluded.range_end,
               looked_at = datetime('now')",
            rusqlite::params![
                digest,
                fingerprint_version,
                scorer_version,
                under.map(|under| under.copies.join(" ")),
                range.map(|(start, _)| start),
                range.map(|(_, end)| end),
            ],
        )
        .map_err(failed)?;
    }
    // A row of other versions goes when its second file is marked, not its
    // first: the second may not be printed again yet, so the first file's
    // lookup cannot score their pair, and the alignment derive writes from the
    // row would go until the second file's lookup. A split or decided row
    // stays, since a Split or a decision is an admin's and outlives a print,
    // and a joined row by the ruling above. The other side's mark is read
    // first, by its key, so only a row that would go pays for the edition
    // scan, which no index serves.
    for &(digest, _) in looked_up {
        tx.execute(
            "DELETE FROM content_match
              WHERE (sha_a = ?1 OR sha_b = ?1)
                AND NOT (fingerprint_version = ?2 AND scorer_version = ?3)
                AND state = ?4
                AND decision IS NULL
                AND EXISTS (SELECT 1 FROM match_lookup
                             WHERE sha256 = CASE WHEN content_match.sha_a = ?1
                                                 THEN content_match.sha_b
                                                 ELSE content_match.sha_a END
                               AND fingerprint_version = ?2 AND scorer_version = ?3)
                AND NOT EXISTS (SELECT 1 FROM edition WHERE joined_by = content_match.id)",
            rusqlite::params![
                digest,
                fingerprint_version,
                scorer_version,
                State::Scored.as_str()
            ],
        )
        .map_err(failed)?;
    }
    tx.commit().map_err(failed)
}

/// Every stored pair, by id.
///
/// # Errors
///
/// If the store refuses the read, or a row holds a state, a decision or runs
/// this build does not read.
pub fn pairs(conn: &Connection) -> Result<Vec<Pair>, String> {
    let failed = |e: rusqlite::Error| format!("reading the pairs scored: {e}");
    let mut stmt = conn
        .prepare(
            "SELECT id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor,
                    runs, state, decision
               FROM content_match ORDER BY id",
        )
        .map_err(failed)?;
    let mut rows = stmt.query([]).map_err(failed)?;
    let mut pairs = Vec::new();
    while let Some(row) = rows.next().map_err(failed)? {
        let id: i64 = row.get(0).map_err(failed)?;
        let runs: String = row.get(10).map_err(failed)?;
        let state: String = row.get(11).map_err(failed)?;
        let decision: Option<String> = row.get(12).map_err(failed)?;
        pairs.push(Pair {
            id,
            new: NewPair {
                sha_a: row.get(1).map_err(failed)?,
                sha_b: row.get(2).map_err(failed)?,
                v: row.get(3).map_err(failed)?,
                long_paired: row.get(4).map_err(failed)?,
                a_slots: row.get(5).map_err(failed)?,
                b_slots: row.get(6).map_err(failed)?,
                a_pages: row.get(7).map_err(failed)?,
                b_pages: row.get(8).map_err(failed)?,
                floor: row.get(9).map_err(failed)?,
                runs: parse_runs(&runs).map_err(|why| format!("pair {id}'s runs: {why}"))?,
            },
            state: State::parse(&state)
                .ok_or_else(|| format!("pair {id} has an unknown state {state}"))?,
            decision: decision
                .map(|decision| {
                    Decision::parse(&decision)
                        .ok_or_else(|| format!("pair {id} has an unknown decision {decision}"))
                })
                .transpose()?,
        });
    }
    Ok(pairs)
}

/// [`pairs`], with pair `accepting` read as accepted: what a derive would
/// read once an admin accepted it, for a listing that asks without writing the
/// decision ([`crate::derive::refused_if_accepted`]).
///
/// # Errors
///
/// As [`pairs`]'s.
pub(crate) fn pairs_accepting(
    conn: &Connection,
    accepting: Option<i64>,
) -> Result<Vec<Pair>, String> {
    let mut read = pairs(conn)?;
    for pair in &mut read {
        if Some(pair.id) == accepting {
            pair.decision = Some(Decision::Accepted);
        }
    }
    Ok(read)
}

/// A stored pair's runs, `content_match.runs` or `chapter_match.runs`,
/// refusing a range that ends before it starts, which [`PageRange::new`]
/// would only catch in a debug build.
pub(crate) fn parse_runs(text: &str) -> Result<Vec<(PageRange, PageRange)>, String> {
    let runs: Vec<[u32; 4]> = serde_json::from_str(text).map_err(|e| e.to_string())?;
    runs.into_iter()
        .map(|[a_start, a_end, b_start, b_end]| {
            if a_start <= a_end && b_start <= b_end {
                Ok((
                    PageRange::new(a_start, a_end),
                    PageRange::new(b_start, b_end),
                ))
            } else {
                Err(format!(
                    "[{a_start}, {a_end}, {b_start}, {b_end}] runs backwards"
                ))
            }
        })
        .collect()
}

/// Set each pair of `ids` not already in `state` to it, and say how many
/// changed. A Split records `by`, the time and its group, the first of
/// `ids` ([`splits_for`] puts the pair it names first); Undo clears all
/// three, so a pair split twice keeps the first Split's. An id no pair holds
/// changes nothing.
///
/// # Errors
///
/// If the store refuses a write; then none is kept.
pub fn set_state(
    conn: &Connection,
    ids: &[i64],
    state: State,
    by: Option<i64>,
) -> Result<usize, String> {
    let failed = |e: rusqlite::Error| format!("marking pairs {state:?}: {e}");
    let split = state == State::Split;
    let tx = Nested::open(conn, "matches_set_state").map_err(failed)?;
    let mut changed = 0;
    for id in ids {
        changed += tx
            .execute(
                "UPDATE content_match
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

/// What a Split of file `sha256` on pair `id` sets apart: `id`, then by id
/// every other pair from [`BAR`] up or accepted, not split, between `sha256`
/// and a file of a work holding it, any of which would join it to that work
/// again at the next derive (spec §5's triangle). A spare is one of its work's
/// files, as a copy a pair found is its set's spare and a pair to it joins
/// that set. `None` where no pair is `id` or `sha256` is neither of its files.
/// The file is named because the pair cannot say which leaves: two files of
/// one work can both carry `id` as `joined_by`.
///
/// # Errors
///
/// If the store refuses a read.
pub fn splits_for(conn: &Connection, id: i64, sha256: &str) -> Result<Option<Vec<i64>>, String> {
    let failed = |e: rusqlite::Error| format!("reading what a split of pair {id} splits: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let named = conn
        .query_row(
            "SELECT 1 FROM content_match WHERE id = ?1 AND ?2 IN (sha_a, sha_b)",
            rusqlite::params![id, sha256],
            |_| Ok(()),
        )
        .optional()
        .map_err(failed)?;
    if named.is_none() {
        return Ok(None);
    }
    let others: Vec<i64> = conn
        .prepare(
            "WITH files AS (SELECT e.work_id, m.sha256 FROM member m
                              JOIN edition e ON e.id = m.edition_id
                            UNION
                            SELECT e.work_id, s.sha256 FROM spare s
                              JOIN edition e ON e.id = s.edition_id),
                  mates AS (SELECT sha256 FROM files
                             WHERE sha256 <> ?2
                               AND work_id IN (SELECT work_id FROM files WHERE sha256 = ?2))
             SELECT id FROM content_match
              WHERE id <> ?1 AND state <> ?3 AND (v >= ?4 OR decision = ?5)
                AND ((sha_a = ?2 AND sha_b IN mates) OR (sha_b = ?2 AND sha_a IN mates))
              ORDER BY id",
        )
        .and_then(|mut stmt| {
            stmt.query_map(
                rusqlite::params![
                    id,
                    sha256,
                    State::Split.as_str(),
                    BAR,
                    Decision::Accepted.as_str()
                ],
                |r| r.get(0),
            )?
            .collect()
        })
        .map_err(failed)?;
    Ok(Some(std::iter::once(id).chain(others).collect()))
}

/// Every pair the Split that set pair `id` apart set apart, `id` among them,
/// by id, so Undo restores the whole Split at once; only `id` where it is not
/// split.
///
/// # Errors
///
/// If the store refuses a read.
pub fn split_together(conn: &Connection, id: i64) -> Result<Vec<i64>, String> {
    let failed = |e: rusqlite::Error| format!("reading what split pair {id} with it: {e}");
    let together: Vec<i64> = conn
        .prepare(
            "SELECT id FROM content_match
              WHERE state = ?2
                AND split_group = (SELECT split_group FROM content_match
                                    WHERE id = ?1 AND state = ?2)
              ORDER BY id",
        )
        .and_then(|mut stmt| {
            stmt.query_map(rusqlite::params![id, State::Split.as_str()], |r| r.get(0))?
                .collect()
        })
        .map_err(failed)?;
    Ok(if together.contains(&id) {
        together
    } else {
        vec![id]
    })
}

/// A stored pair as a row of the panel shows it: the pair, which Split
/// names, its V, and whether an admin accepted it, so a person's yes reads
/// apart from the scorer's (align suggestions spec §3, call 9).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Matched {
    pub id: i64,
    pub v: f64,
    pub accepted: bool,
}

/// What an admin is shown of one work's content matches (spec §6).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Marks {
    /// Each edition a join brought in by its own file, shown or spare, by
    /// key, with the pair that brought it. An edition that moved only
    /// because its group did carries a pair naming another file: Split on it
    /// would split a pair it is not in, so it has no mark. A split pair has
    /// nothing left to split, so it is never here.
    pub matched: BTreeMap<String, Matched>,
    /// Each split pair one of the work's files is in, by pair id.
    pub kept_apart: Vec<KeptApart>,
}

/// A split pair as one of its files' works shows it: the pair, which Undo
/// names, and the work the other file is in now.
#[derive(Debug, Clone, PartialEq)]
pub struct KeptApart {
    pub id: i64,
    /// The Split that set it apart, as the pair that Split named: the panel
    /// draws one line and one Undo for each.
    pub split: i64,
    /// That work's series as the browse screens title it, or the work's own
    /// title where it is in no series.
    pub series: String,
    pub volume: Option<f64>,
    /// That work's range end, so the panel names a range by both its ends.
    pub volume_end: Option<f64>,
    pub slug: String,
}

/// Work `work_id`'s [`Marks`]. A split pair is the work's where one of its
/// members or spares is in it, as a file a Split sent back may be its own
/// set's spare; one whose other file no work holds any more names nothing,
/// so it is left out.
///
/// # Errors
///
/// If the store refuses a read.
pub fn marks(conn: &Connection, work_id: i64) -> Result<Marks, String> {
    let failed = |e: rusqlite::Error| format!("reading work {work_id}'s content matches: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let matched = conn
        .prepare(
            "SELECT e.key, cm.id, cm.v, cm.decision IS 'accepted'
               FROM edition e
               JOIN content_match cm ON cm.id = e.joined_by AND cm.state <> 'split'
              WHERE e.work_id = ?1
                AND (EXISTS (SELECT 1 FROM member m
                              WHERE m.edition_id = e.id AND m.sha256 IN (cm.sha_a, cm.sha_b))
                     OR EXISTS (SELECT 1 FROM spare s
                                 WHERE s.edition_id = e.id AND s.sha256 IN (cm.sha_a, cm.sha_b)))",
        )
        .and_then(|mut stmt| {
            stmt.query_map([work_id], |r| {
                Ok((
                    r.get(0)?,
                    Matched {
                        id: r.get(1)?,
                        v: r.get(2)?,
                        accepted: r.get(3)?,
                    },
                ))
            })?
            .collect()
        })
        .map_err(failed)?;
    // The other file's work is its first member's, as [`participants`] picks
    // one per digest, else its first spare's, and its series is titled as
    // `browse::series` titles it, so the panel names the series the grid shows.
    let kept_apart = conn
        .prepare(
            "WITH here AS (SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
                            WHERE e.work_id = ?1
                           UNION
                           SELECT s.sha256 FROM spare s JOIN edition e ON e.id = s.edition_id
                            WHERE e.work_id = ?1),
                  kept AS (SELECT cm.id, coalesce(cm.split_group, cm.id) AS split,
                                  CASE WHEN cm.sha_a IN (SELECT sha256 FROM here)
                                       THEN cm.sha_b ELSE cm.sha_a END AS other
                             FROM content_match cm
                            WHERE cm.state = 'split'
                              AND (cm.sha_a IN (SELECT sha256 FROM here)
                                   OR cm.sha_b IN (SELECT sha256 FROM here)))
             SELECT k.id, k.split, w.volume, w.volume_end, w.slug,
                    COALESCE((SELECT MAX(title) FROM series_title
                               WHERE series_id = w.series_id AND is_primary = 1),
                             (SELECT title FROM series_title WHERE series_id = w.series_id
                               ORDER BY rowid LIMIT 1),
                             (SELECT sort_title FROM series WHERE id = w.series_id),
                             w.title)
               FROM kept k
               JOIN work w ON w.id = coalesce(
                                 (SELECT e.work_id FROM member m
                                    JOIN edition e ON e.id = m.edition_id
                                   WHERE m.sha256 = k.other ORDER BY m.id LIMIT 1),
                                 (SELECT e.work_id FROM spare s
                                    JOIN edition e ON e.id = s.edition_id
                                   WHERE s.sha256 = k.other ORDER BY s.id LIMIT 1))
              ORDER BY k.id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([work_id], |r| {
                Ok(KeptApart {
                    id: r.get(0)?,
                    split: r.get(1)?,
                    volume: r.get(2)?,
                    volume_end: r.get(3)?,
                    slug: r.get(4)?,
                    series: r.get(5)?,
                })
            })?
            .collect()
        })
        .map_err(failed)?;
    Ok(Marks {
        matched,
        kept_apart,
    })
}

#[cfg(test)]
mod tests;
