//! The filling derive and its early pass (O314): a scan job hashes its files
//! series by series, and while files are still being hashed the derive in
//! [`Mode::Early`] writes new volumes whose files are all hashed, so a reader
//! sees them before the job ends; [`early_writes`] holds some back for the
//! full derive (design §7's three rules). Design
//! `docs/superpowers/specs/2026-11-22-first-scan-series-as-they-finish-design.md`,
//! §7, "The hashing queue" to "Cancel".

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::time::{Duration, Instant};

use rusqlite::Connection;

use super::{
    Candidate, DeriveReport, Documents, Entry, Group, GroupKey, Mode, Placed, Setup, derive_in,
    digest, held_work, own_key_of, parent_of, read_input, series_id_of, setup,
};
use crate::progress::{Outcome, Step, Watch};
use crate::scan::Root;

/// When the filling derive runs an early pass: once a group completes and
/// enough time has passed, the longer of `floor` and `factor` times the
/// last pass.
pub struct Cadence<'a> {
    /// The least time between passes, so a small store does not pass after
    /// every volume.
    pub floor: Duration,
    /// The hashing that must follow a pass, as a multiple of the pass's own
    /// time, so passes take a bounded share of the job however their cost
    /// grows with the store.
    pub factor: u32,
    /// The clock both are read on.
    pub now: &'a dyn Fn() -> Instant,
}

impl std::fmt::Debug for Cadence<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Cadence")
            .field("floor", &self.floor)
            .field("factor", &self.factor)
            .finish_non_exhaustive()
    }
}

impl<'a> Cadence<'a> {
    /// A scan job's cadence, [`FLOOR`] and [`FACTOR`], read on `now`.
    fn scan_job(now: &'a dyn Fn() -> Instant) -> Self {
        Self {
            floor: FLOOR,
            factor: FACTOR,
            now,
        }
    }
}

/// A scan job's floor (design call 5): ten seconds keeps a small store from
/// passing after every volume.
const FLOOR: Duration = Duration::from_secs(10);

/// A scan job's factor (design call 5): a pass of `p` is followed by at
/// least `4p` of hashing, so passes take at most a fifth of the job.
const FACTOR: u32 = 4;

/// [`derive_filling_at`] at a scan job's cadence, on the system clock.
///
/// # Errors
///
/// As [`super::derive_with`].
pub fn derive_filling(
    conn: &Connection,
    documents: Documents,
    fresh: &[i64],
    watch: &dyn Watch,
) -> Result<Outcome<DeriveReport>, String> {
    derive_filling_at(
        conn,
        documents,
        fresh,
        watch,
        &Cadence::scan_job(&Instant::now),
    )
}

/// A scan job's derive (O314, design §7): what [`super::derive_watched`]
/// would hash, hashed in series order across every directory, with an early
/// pass at `cadence` once a group completes and [`Watch::written`] after each
/// that wrote a volume; then the full derive, whose outcome this answers and
/// whose Hashing reports it drops. Each reads the input as it was at the start.
///
/// A cancel leaves what a stop at that point would. Before the full derive it
/// answers [`Step::Hashing`], the step the job shows.
///
/// # Errors
///
/// As [`super::derive_with`].
pub fn derive_filling_at(
    conn: &Connection,
    documents: Documents,
    fresh: &[i64],
    watch: &dyn Watch,
    cadence: &Cadence<'_>,
) -> Result<Outcome<DeriveReport>, String> {
    let setup = setup(conn, fresh)?;
    // As `grouped` shows it: sizing the folders can take a while on a share.
    watch.at(Step::Hashing, 0, None);
    // What it counts is the full derive's to report, over the same input.
    let mut scratch = DeriveReport::default();
    let Setup {
        engine,
        roots,
        frozen,
        matched,
        reaching,
        held: _,
    } = &setup;
    let input = match read_input(conn, engine, roots, frozen, watch, &mut scratch, true)? {
        Outcome::Done((input, _)) => input,
        Outcome::Cancelled(_) => return Ok(Outcome::Cancelled(Step::Hashing)),
    };
    // Only what `read_input` sized: an entry `hashes` passes over holds its
    // digest already.
    let mut queue: Vec<Queued<'_>> = input
        .into_iter()
        .flat_map(|(root, kept)| {
            kept.into_iter().filter_map(move |(seen, bytes)| {
                let bytes = bytes?;
                Some(Queued {
                    key: own_key_of(&seen, root, matched, reaching),
                    root,
                    entry: seen.entry,
                    bytes,
                })
            })
        })
        .collect();
    queue.sort_by(|a, b| {
        (&a.key, a.root.id, &a.entry.rel_path).cmp(&(&b.key, b.root.id, &b.entry.rel_path))
    });
    let total: u64 = queue.iter().map(|queued| queued.bytes).sum();
    let mut hashed: u64 = 0;
    let mut written: u64 = 0;
    let mut vanished = Vec::new();
    // Once sizing is done, so the first pass waits from when hashing began,
    // not from a walk of the folders.
    let mut last_end = (cadence.now)();
    let mut last_pass = Duration::ZERO;
    for (at, queued) in queue.iter().enumerate() {
        watch.at(Step::Hashing, hashed, Some(total));
        if watch.cancelled() {
            return Ok(Outcome::Cancelled(Step::Hashing));
        }
        watch.reading(conn, Some(queued.root.id));
        // A file gone answers no digest and is left unhashed; the full derive
        // counts it without opening it again.
        if digest(conn, queued.root, &queued.entry)?.is_none() {
            vanished.push(super::vanished_name(queued.root, &queued.entry.rel_path));
        }
        hashed += queued.bytes;
        let completes = queue.get(at + 1).is_some_and(|next| next.key != queued.key);
        if !completes
            || !pass_due(
                (cadence.now)().saturating_duration_since(last_end),
                last_pass,
                cadence,
            )
        {
            continue;
        }
        // A pass hashes no file: a death in it is not the last file's.
        watch.reading(conn, None);
        // A cancel asked during the digest stops the job before a pass reads
        // the store (design call 7).
        if watch.cancelled() {
            return Ok(Outcome::Cancelled(Step::Hashing));
        }
        let started = (cadence.now)();
        let works = match early_pass(conn, documents, &setup, watch)? {
            Outcome::Done(works) => works,
            // The step the job shows: a pass runs inside Hashing.
            Outcome::Cancelled(_) => return Ok(Outcome::Cancelled(Step::Hashing)),
        };
        last_end = (cadence.now)();
        last_pass = last_end.saturating_duration_since(started);
        if works > 0 {
            written += works;
            watch.written(written);
        }
    }
    watch.reading(conn, None);
    watch.at(Step::Hashing, hashed, Some(total));
    if watch.cancelled() {
        return Ok(Outcome::Cancelled(Step::Hashing));
    }
    derive_in(
        conn,
        documents,
        &setup,
        &NoHashing(watch),
        Mode::Full,
        vanished,
    )
}

/// One entry the filling derive hashes: its own key, which orders the queue
/// and says when its group completes, where it is, and the bytes it reads.
struct Queued<'r> {
    key: GroupKey,
    root: &'r Root,
    entry: Entry,
    bytes: u64,
}

/// Whether a pass is due, `since_last_end` after the last pass ended (or
/// hashing began) and the last pass having taken `last_pass`: once the
/// longer of the floor and `factor` times the last pass has gone by.
fn pass_due(since_last_end: Duration, last_pass: Duration, cadence: &Cadence<'_>) -> bool {
    since_last_end >= cadence.floor.max(last_pass.saturating_mul(cadence.factor))
}

/// A [`Watch`] that drops every Hashing report and forwards the rest, the
/// cancel flag and each directory read, for the full derive the filling
/// derive ends with: its files are hashed by then, so its Hashing step would
/// take the job's line back to sizing and a zero total on its way to Writing.
struct NoHashing<'a>(&'a dyn Watch);

impl Watch for NoHashing<'_> {
    fn at(&self, step: Step, done: u64, of: Option<u64>) {
        if step != Step::Hashing {
            self.0.at(step, done, of);
        }
    }

    fn cancelled(&self) -> bool {
        self.0.cancelled()
    }

    fn reading(&self, conn: &Connection, root: Option<i64>) {
        self.0.reading(conn, root);
    }
}

/// One early pass over the [`Setup`] the job's full derive reads, under
/// the job's `documents`, so a hand document at a new work's
/// address applies as it would at the end. Answers its report's
/// [`works`](super::DeriveReport::works), which counts only the volumes it
/// inserted, since [`early_writes`] keeps no group a work holds, and drops the
/// rest: the job's full derive reports every volume, these among them.
///
/// It reports no step through `watch`, whose Hashing count the job is
/// showing; a cancel still reaches it before each work.
///
/// # Errors
///
/// As [`super::derive_with`].
pub(super) fn early_pass(
    conn: &Connection,
    documents: Documents,
    setup: &Setup,
    watch: &dyn Watch,
) -> Result<Outcome<u64>, String> {
    Ok(
        match derive_in(
            conn,
            documents,
            setup,
            &Quiet(watch),
            Mode::Early,
            Vec::new(),
        )? {
            Outcome::Done(report) => Outcome::Done(u64::try_from(report.works).unwrap_or(u64::MAX)),
            Outcome::Cancelled(step) => Outcome::Cancelled(step),
        },
    )
}

/// A [`Watch`] that drops every report and forwards the cancel flag and each
/// directory read. The early pass makes the reports the full derive makes,
/// and they are the only thing this silences.
struct Quiet<'a>(&'a dyn Watch);

impl Watch for Quiet<'_> {
    fn at(&self, _step: Step, _done: u64, _of: Option<u64>) {}

    fn cancelled(&self) -> bool {
        self.0.cancelled()
    }

    fn reading(&self, conn: &Connection, root: Option<i64>) {
        self.0.reading(conn, root);
    }
}

/// The groups an early pass writes, of every group it placed: those keeping
/// design §7's three rules and the copies' fourth, so a volume a reader sees
/// early is written once, whole, where the full derive leaves it. 1: no entry
/// still to hash names it by its own key, so it holds every member and the hub
/// one derive gives it, a copy aside ([`super::own_key_of`]). 2: no work holds
/// it ([`address_held`], [`bytes_held`]), so its write is an insert and the
/// pass counts new volumes alone. 3: none of its files sits in a directory a
/// stored match names ([`named_directories`]), so no join or follow moves it.
pub(super) fn early_writes(
    conn: &Connection,
    groups: &BTreeMap<GroupKey, Group>,
    waiting: &super::Waiting,
    named_before: &BTreeSet<GroupKey>,
    unmeasured: &HashSet<String>,
    placed: &Placed,
) -> Result<BTreeSet<GroupKey>, String> {
    let named = named_directories(conn, &waiting.entries, &waiting.frozen)?;
    let mut series: HashMap<&str, Option<i64>> = HashMap::new();
    let mut writes = BTreeSet::new();
    for (key, group) in groups {
        // Rule 3 over the groups as placed too ([`named_groups`]), as the pick
        // reads heights a pass has not measured.
        if waiting.keys.contains(key)
            || named_before.contains(key)
            || in_a_named_directory(group, &named)
        {
            continue;
        }
        // Unhashed sibling chapters can change whether or where an extra or
        // range anchors, so wait until the series' chapter entry is hashed.
        if group.between.is_some()
            && waiting
                .keys
                .iter()
                .any(|waiting_key| super::is_entry(waiting_key) && waiting_key.0 == group.series)
        {
            continue;
        }
        // The copies' fourth rule: a pass measures nothing, so a set whose
        // order waits on a height the store lacks waits for the full derive,
        // whose height step could show another copy of it. A waiting chapter
        // set can be filed entirely as spares under the volume's file.
        if held_files(group).any(|candidate| unmeasured.contains(&candidate.path)) {
            continue;
        }
        let at_address = match group.series.as_deref() {
            Some(title) => {
                let id = if let Some(id) = series.get(title) {
                    *id
                } else {
                    let id = series_id_of(conn, title)?;
                    series.insert(title, id);
                    id
                };
                // No series row, no work at its address. A row in no series
                // holding its files, a book joining the series, is the one the
                // write takes.
                match id {
                    Some(id) => address_held(conn, Some(id), group, placed)?,
                    None => false,
                }
            }
            None => address_held(conn, None, group, placed)?,
        };
        // Rule 2 for a work left under another name of the title. A file still to
        // hash is in no group, so a work two runs' files are on reads as this
        // group's alone where the other's wait: the full derive says whose it is.
        if at_address || super::left_under_its_title(conn, group, placed)?.is_some() {
            continue;
        }
        if bytes_held(conn, group)? {
            continue;
        }
        writes.insert(key.clone());
    }
    Ok(writes)
}

/// Whether a work stands at `group`'s address in series `series_id`, `None`
/// for a group in no series. With a series and a volume, any work at it: a
/// row whose content another group claims, which [`held_work`] passes over
/// and the full derive moves away, would else stand beside the group written
/// early. A row in no series, which [`held_work`] finds for a book joining
/// the series, is not read here: a pass writes that book onto it and counts
/// it. Else [`held_work`]'s own answer: a volume numbers a book only within its
/// series, so in none it is no address.
fn address_held(
    conn: &Connection,
    series_id: Option<i64>,
    group: &Group,
    placed: &Placed,
) -> Result<bool, String> {
    let (Some(series_id), Some(volume)) = (series_id, group.volume) else {
        return Ok(held_work(conn, series_id, group, placed)?.is_some());
    };
    conn.prepare_cached("SELECT EXISTS (SELECT 1 FROM work WHERE series_id IS ?1 AND volume IS ?2)")
        .and_then(|mut stmt| stmt.query_row(rusqlite::params![series_id, volume], |r| r.get(0)))
        .map_err(|e| {
            format!(
                "looking for a work at volume {volume} of `{}`: {e}",
                group.named()
            )
        })
}

/// Whether any member holds the bytes of one of `group`'s files
/// ([`held_files`]), a copy's being its primary's. Such bytes wait for the
/// full derive to say where they go: its import finds a work by content before
/// its address, so a pass writing them could take a work from under its own
/// address.
fn bytes_held(conn: &Connection, group: &Group) -> Result<bool, String> {
    let mut held = conn
        .prepare_cached("SELECT EXISTS (SELECT 1 FROM member WHERE sha256 = ?1)")
        .map_err(|e| {
            format!(
                "looking for a member holding a file of `{}`: {e}",
                group.named()
            )
        })?;
    for candidate in held_files(group) {
        if held
            .query_row([&candidate.sha256], |r| r.get(0))
            .map_err(|e| format!("looking for a member holding `{}`: {e}", candidate.path))?
        {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The key of every group, as `place` filed them, holding a file in a
/// directory [`named_directories`] answers. The content step can move such a
/// group's edition out, seated by heights an early pass has not measured, and
/// leave the group in no named directory, where the full derive moves nothing.
pub(super) fn named_groups(
    conn: &Connection,
    groups: &BTreeMap<GroupKey, Group>,
    waiting: &super::Waiting,
) -> Result<BTreeSet<GroupKey>, String> {
    let named = named_directories(conn, &waiting.entries, &waiting.frozen)?;
    Ok(groups
        .iter()
        .filter(|(_, group)| in_a_named_directory(group, &named))
        .map(|(key, _)| key.clone())
        .collect())
}

/// Every directory (root, then parent path) holding a file a stored match
/// names, in any state and at any score: wider than the pairs a join applies
/// (design call 4), as which apply is the joins' own reading and an Undo can
/// restore a split one. A file is named by its digest, or by the reading it
/// holds while it waits to be hashed again, which a pair still names when
/// only the file's time changed: hashed at the full derive, it joins, and its
/// directory follows. Also the directory of each entry of `waiting`, those
/// still to hash, that may be a matched file moved from its member's path.
fn named_directories(
    conn: &Connection,
    waiting: &HashSet<(i64, String)>,
    frozen: &HashSet<i64>,
) -> Result<HashMap<i64, HashSet<String>>, String> {
    let failed = |e: rusqlite::Error| format!("reading the directories a stored match names: {e}");
    let mut named: HashMap<i64, HashSet<String>> = HashMap::new();
    // Bound to the stray statement as a JSON array. The job's own set, not `root.paused_at`: a
    // directory paused while the job hashes it is read as walked, and its files can move in it.
    let ids: Vec<String> = frozen.iter().map(i64::to_string).collect();
    let frozen = format!("[{}]", ids.join(","));
    for (only_waiting, sql) in [
        (
            false,
            "WITH named (sha256) AS (SELECT sha_a FROM content_match
                                 UNION SELECT sha_b FROM content_match)
         SELECT root_id, rel_path FROM scan_entry
          WHERE sha256 IN (SELECT sha256 FROM named)
             OR held_sha256 IN (SELECT sha256 FROM named)",
        ),
        // A stray is a matched file that may have moved: a member's digest a match names that no
        // entry holds, or (O551) that no member of its bytes in its directory has as the digest of
        // the entry at its path, as a copy or the old path's row keeps a moved file's digest, and
        // one at home elsewhere may become its copy at the full derive. A frozen directory's held
        // reading will do: its files do not move. Moved, a stray waits with no digest at its page
        // count, so such a row the pass waits on names its directory (O450, O550); any other moves
        // nothing written early, as no derive of the job stages it or rule 2 holds its frozen
        // directory's groups. No match rows, no stray. `+` keeps the lookup on the digest's index.
        (
            true,
            "WITH named (sha256) AS (SELECT sha_a FROM content_match
                                 UNION SELECT sha_b FROM content_match),
              present (sha256) AS (SELECT sha256 FROM scan_entry
                                    WHERE sha256 IN (SELECT sha256 FROM named)
                                   UNION SELECT held_sha256 FROM scan_entry
                                    WHERE held_sha256 IN (SELECT sha256 FROM named))
         SELECT root_id, rel_path FROM scan_entry
          WHERE sha256 IS NULL
            AND pages IN (SELECT m.pages FROM member m
                           WHERE m.sha256 IN (SELECT sha256 FROM named)
                             AND (m.sha256 NOT IN (SELECT sha256 FROM present)
                                  OR (m.root_id IS NOT NULL AND NOT EXISTS (
                                        SELECT 1 FROM member m2
                                          JOIN root r ON r.id = m2.root_id
                                          JOIN scan_entry e ON e.root_id = r.id
                                           AND e.rel_path
                                               = substr(m2.path, length(rtrim(r.path, '/')) + 2)
                                           AND (e.sha256 = m2.sha256
                                                OR (e.held_sha256 = m2.sha256
                                                    AND r.id IN (SELECT value FROM json_each(?1))))
                                         WHERE m2.sha256 = m.sha256
                                           AND +m2.root_id = m.root_id))))",
        ),
    ] {
        let mut stmt = conn.prepare(sql).map_err(failed)?;
        let rows = stmt
            .query_map(
                rusqlite::params_from_iter(only_waiting.then_some(&frozen)),
                |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)),
            )
            .map_err(failed)?;
        for row in rows {
            let entry = row.map_err(failed)?;
            if only_waiting && !waiting.contains(&entry) {
                continue;
            }
            let (root_id, rel_path) = entry;
            named
                .entry(root_id)
                .or_default()
                .insert(parent_of(&rel_path).to_owned());
        }
    }
    Ok(named)
}

/// Whether one of `group`'s files ([`held_files`]), or a copy of one, sits in
/// a directory [`named_directories`] answered.
fn in_a_named_directory(group: &Group, named: &HashMap<i64, HashSet<String>>) -> bool {
    held_files(group).any(|candidate| {
        std::iter::once((candidate.root_id, &candidate.rel_path))
            .chain(
                candidate
                    .copies
                    .iter()
                    .map(|copy| (copy.root_id, &copy.rel_path)),
            )
            .any(|(root_id, rel_path)| {
                named
                    .get(&root_id)
                    .is_some_and(|directories| directories.contains(parent_of(rel_path)))
            })
    })
}

/// Every file `group` holds: each one its editions show, and each spare they
/// keep, which a reader never sees but the full derive places with the rest.
pub(super) fn held_files(group: &Group) -> impl Iterator<Item = &Candidate> {
    group.editions.values().flatten().flat_map(|candidate| {
        std::iter::once(candidate).chain(candidate.spares.iter().map(|spare| &spare.candidate))
    })
}

#[cfg(test)]
mod tests;
