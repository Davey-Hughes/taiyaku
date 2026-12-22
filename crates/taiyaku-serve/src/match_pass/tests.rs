//! Synthetic prints over pools of hashes: a hash a pool gives two files is
//! the same page in both, and a hash drawn afresh is like no other, so which
//! pairs reach the floor, and with which runs, is known by construction.

use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak, mpsc};
use std::time::Duration;

use rusqlite::Connection;
use taiyaku_core::{Direction, PageHash, PageRange};
use taiyaku_library::matches::{self, BAR, FLOOR, NewPair};
use taiyaku_library::progress::Step;
use taiyaku_library::test_support::plant_root;
use taiyaku_library::{Library, derive, fingerprints, hand, librarydoc, scan};
use taiyaku_read::test_support::cbz_pages;

use super::*;
use crate::fingerprint::{self, PagePrint};
use crate::fingerprint_pass::priority;
use crate::scan_jobs::{JobEnded, JobKind};
use crate::test_support::{self, Fixture, POLL, SETTLE};
use crate::volume_match::{self, SCORER_VERSION, Scored, Slots};

/// A hash about half of whose 256 bits are set and unlike any other seed's:
/// every slot is informative, and two unrelated slots differ in about half
/// their bits, far under the solver's floor.
pub(super) fn hash(seed: u64) -> PageHash {
    let mut state = seed;
    PageHash(std::array::from_fn(|_| {
        // splitmix64's step.
        state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }))
}

/// Forty pages' hashes in reading order, drawn from seed `from` on.
pub(super) fn pool(from: u64) -> Vec<PageHash> {
    (from..from + 40).map(hash).collect()
}

/// An ordinary page.
pub(super) fn page(hash: PageHash) -> PagePrint {
    PagePrint {
        width: 1000,
        height: 1500,
        hash,
        halves: None,
        entries: 1,
    }
}

/// A joined spread, twice an ordinary page's width, its whole hash drawn from
/// `seed` and its halves' hashes `left` and `right` as the image holds them.
pub(super) fn spread(seed: u64, left: PageHash, right: PageHash) -> PagePrint {
    PagePrint {
        width: 2000,
        height: 1500,
        hash: hash(seed),
        halves: Some((left, right)),
        entries: 1,
    }
}

/// A file as the pass reads it: its digest, its work's reading direction and
/// its pages.
struct File {
    digest: &'static str,
    reading: Direction,
    pages: Vec<PagePrint>,
}

impl File {
    fn slots(&self) -> Slots {
        volume_match::slots(&self.pages, self.reading)
    }
}

/// What the pass's scorer gives `x` and `y`.
fn scored(x: &File, y: &File) -> Scored {
    volume_match::score((x.digest, &x.slots()), (y.digest, &y.slots()))
}

/// The pair `x` and `y` as a row names it, the smaller digest first.
fn key(x: &File, y: &File) -> (String, String) {
    let (x, y) = (x.digest.to_owned(), y.digest.to_owned());
    if x < y { (x, y) } else { (y, x) }
}

fn range(start: u32, end: u32) -> PageRange {
    PageRange::new(start, end)
}

/// A, B, C and D, ordinary pages throughout. B is A without its page 20 and
/// with its page 30 drawn afresh: 38 of A's 40 pages pair in order (V 0.95),
/// and B, the shorter, goes first when A scores it, so a figure named by the
/// wrong side shows. C is A with its last twelve pages drawn afresh, 28
/// of 40 (V 0.7). D shares no page with any.
fn four() -> [File; 4] {
    let a = pool(1_000);
    let mut b = a.clone();
    b[30] = hash(2_000);
    b.remove(20);
    let mut c = a.clone();
    for (seed, page) in (3_000..).zip(c.iter_mut().skip(28)) {
        *page = hash(seed);
    }
    let d = pool(4_000);
    [
        ordinary("d-a", a),
        ordinary("d-b", b),
        ordinary("d-c", c),
        ordinary("d-d", d),
    ]
}

/// A right-to-left file of an ordinary page for each of `hashes`.
fn ordinary(digest: &'static str, hashes: Vec<PageHash>) -> File {
    File {
        digest,
        reading: Direction::RightToLeft,
        pages: hashes.into_iter().map(page).collect(),
    }
}

/// A store holding each of `files` as the only member of a volume of its own,
/// read whole under the layout the pass asks for, in a directory a library
/// with matching on reaches: every file takes part.
fn planted(files: &[File]) -> Arc<Library> {
    let library = test_support::library();
    {
        let conn = library.conn();
        plant_root(&conn, 1, "/srv/volumes");
        for (volume, file) in (1_u32..).zip(files) {
            plant(&conn, file, f64::from(volume));
        }
    }
    library
}

/// `file` as a work at `volume` with one edition of one member, and its
/// prints.
fn plant(conn: &Connection, file: &File, volume: f64) {
    let reading = match file.reading {
        Direction::RightToLeft => "rtl",
        Direction::LeftToRight => "ltr",
    };
    conn.execute(
        "INSERT INTO work (content_key, slug, title, reading, hub, volume)
         VALUES (?1, ?1, ?1, ?2, 'en', ?3)",
        rusqlite::params![file.digest, reading, volume],
    )
    .unwrap_or_else(|e| panic!("plants {}'s work: {e}", file.digest));
    let work = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO edition (work_id, key, label) VALUES (?1, 'en', 'en')",
        [work],
    )
    .unwrap_or_else(|e| panic!("plants {}'s edition: {e}", file.digest));
    let edition = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (?1, 0, ?2, ?2, ?3, 1)",
        rusqlite::params![edition, file.digest, entries(&file.pages)],
    )
    .unwrap_or_else(|e| panic!("plants {}'s member: {e}", file.digest));
    plant_prints(conn, file.digest, &file.pages);
}

fn count(pages: &[PagePrint]) -> u32 {
    u32::try_from(pages.len()).expect("a file's page count fits u32")
}

/// The archive entries `pages` span, as a file of them holds.
fn entries(pages: &[PagePrint]) -> u32 {
    pages.iter().map(|page| page.entries).sum()
}

/// A whole read of `pages` stored under `digest`.
pub(super) fn plant_prints(conn: &Connection, digest: &str, pages: &[PagePrint]) {
    let prints: Vec<Option<PagePrint>> = pages.iter().copied().map(Some).collect();
    conn.execute(
        "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
         VALUES (?1, ?2, 'whole', ?3, ?4)",
        rusqlite::params![
            digest,
            fingerprint::VERSION,
            entries(pages),
            fingerprint::encode(&prints)
        ],
    )
    .unwrap_or_else(|e| panic!("plants {digest}'s prints: {e}"));
}

/// The default settings, polling every [`POLL`].
pub(super) fn polling() -> PassSettings {
    PassSettings {
        poll: POLL,
        ..PassSettings::default()
    }
}

/// A hook that records each digest it is asked with.
pub(super) fn noting_digests(into: &Arc<Mutex<Vec<String>>>) -> DigestHook {
    let into = Arc::clone(into);
    Arc::new(move |digest: &str| {
        into.lock()
            .expect("the digests looked up")
            .push(digest.to_owned());
    })
}

/// A hook that records each pair it is asked with.
pub(super) fn noting_pairs(into: &Arc<Mutex<Vec<(String, String)>>>) -> PairHook {
    let into = Arc::clone(into);
    Arc::new(move |a: &str, b: &str| {
        into.lock()
            .expect("the pairs scored")
            .push((a.to_owned(), b.to_owned()));
    })
}

/// Kick the pass and wait for it to end.
pub(super) fn kicked(state: &Arc<ServeState>) {
    kick(state);
    assert!(state.matches.settle(SETTLE), "the pass ends");
}

/// Every stored pair by its two digests, the smaller first.
pub(super) fn stored(library: &Library) -> BTreeMap<(String, String), NewPair> {
    matches::pairs(&library.conn())
        .expect("reads the pairs")
        .into_iter()
        .map(|pair| ((pair.new.sha_a.clone(), pair.new.sha_b.clone()), pair.new))
        .collect()
}

/// Each digest looked up, with the fingerprint and scorer versions it was
/// looked up under.
fn lookups(library: &Library) -> Vec<(String, u32, u32)> {
    library
        .conn()
        .prepare(
            "SELECT sha256, fingerprint_version, scorer_version FROM match_lookup
              ORDER BY sha256",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the lookups")
}

/// Each of `files` marked looked up under the pass's versions.
fn every_lookup(files: &[File]) -> Vec<(String, u32, u32)> {
    files
        .iter()
        .map(|file| (file.digest.to_owned(), fingerprint::VERSION, SCORER_VERSION))
        .collect()
}

/// A and B pair at 0.95 and A and C at 0.7, both from the floor up; D's pairs
/// are scored and fall under it, so the mark is all its lookup stores. On one
/// worker A, the first due, scores B, and B, the shorter, goes first: the pair
/// is stored with each figure on its own side.
#[test]
fn a_pass_stores_pairs_from_the_floor_and_marks_every_file() {
    let fixture = Fixture::new("match-pass-floor");
    let files = four();
    let library = planted(&files);
    let scored_pairs = Arc::default();
    let settings = PassSettings {
        workers: 1,
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let [a, b, c, d] = &files;
    let (ab, ac) = (scored(a, b), scored(a, c));
    assert_eq!((ab.v, ac.v), (0.95, 0.7), "the fixture's V");
    let pairs = stored(&library);
    assert_eq!(
        pairs.get(&key(a, b)),
        Some(&NewPair {
            sha_a: "d-a".to_owned(),
            sha_b: "d-b".to_owned(),
            v: ab.v,
            long_paired: 38,
            a_slots: 40,
            b_slots: 39,
            a_pages: 40,
            b_pages: 39,
            floor: ab.floor,
            runs: vec![
                (range(0, 19), range(0, 19)),
                (range(21, 29), range(20, 28)),
                (range(31, 39), range(30, 38)),
            ],
        }),
        "A and B, each figure on its own side"
    );
    assert_eq!(
        pairs.get(&key(a, c)),
        Some(&NewPair {
            sha_a: "d-a".to_owned(),
            sha_b: "d-c".to_owned(),
            v: ac.v,
            long_paired: 28,
            a_slots: 40,
            b_slots: 40,
            a_pages: 40,
            b_pages: 40,
            floor: ac.floor,
            runs: vec![(range(0, 27), range(0, 27))],
        }),
        "A and C"
    );
    let file = |digest: &str| {
        files
            .iter()
            .find(|file| file.digest == digest)
            .unwrap_or_else(|| panic!("{digest} is planted"))
    };
    for ((x, y), pair) in &pairs {
        assert!(
            x != d.digest && y != d.digest,
            "no pair names D: {x} and {y}"
        );
        assert_eq!(pair.v, scored(file(x), file(y)).v, "{x} and {y} at their V");
    }
    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert_eq!(
        scored_pairs.first(),
        Some(&key(a, b)),
        "the fixture: A's lookup scores B first"
    );
    assert!(
        (scored_pairs.iter()).any(|(x, y)| x == d.digest || y == d.digest),
        "the fixture: a pair of D's is scored: {scored_pairs:?}"
    );
    assert_eq!(
        lookups(&library),
        every_lookup(&files),
        "every file is marked looked up, D with no pair"
    );

    let job = state.matches.job().expect("the pass showed a job");
    assert_eq!(job.ended(), Some(JobEnded::Finished), "how the job ended");
    assert_eq!(
        (job.kind, job.kind.as_str()),
        (JobKind::Match, "match"),
        "the job's kind"
    );
    let snapshot = job.snapshot();
    assert_eq!(
        (snapshot.step, snapshot.done, snapshot.of),
        (Step::Matching, Some(4), Some(4)),
        "(step, done, of)"
    );
    assert!(job.dirs.is_empty(), "the pass holds no directory");
    let coverage = fingerprints::coverage(&library.conn()).expect("reads the coverage");
    assert_eq!(
        *job.libraries.lock().expect("the job's libraries"),
        coverage.libraries,
        "the libraries with matching on"
    );
}

/// A pair exactly at the floor is stored: E is A with its last sixteen pages
/// drawn afresh, so 24 of their 40 pages pair and V is 24 / 40, which is the
/// f64 0.6 itself.
#[test]
fn a_pair_at_exactly_the_floor_is_stored() {
    let fixture = Fixture::new("match-pass-at-the-floor");
    let a = pool(1_000);
    let mut e = a.clone();
    for (seed, page) in (5_000..).zip(e.iter_mut().skip(24)) {
        *page = hash(seed);
    }
    let files = [ordinary("d-a", a), ordinary("d-e", e)];
    let library = planted(&files);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let ae = scored(&files[0], &files[1]);
    assert_eq!(
        (ae.long_paired, ae.v),
        (24, FLOOR),
        "the fixture: 24 of 40 pages pair, V exactly the floor"
    );
    assert_eq!(
        stored(&library)
            .get(&key(&files[0], &files[1]))
            .map(|pair| pair.v),
        Some(FLOOR),
        "A and E, at the floor, are stored"
    );
    assert_eq!(lookups(&library), every_lookup(&files), "each marked");
}

/// A cancel lands as the first file's lookup is stored, on one worker; the
/// next kick looks up the other three and not that one again, and a kick with
/// nothing due shows no job.
#[test]
fn a_cancelled_pass_resumes_without_looking_up_a_file_twice() {
    let fixture = Fixture::new("match-pass-resume");
    let files = four();
    let library = planted(&files);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let served: Arc<OnceLock<Weak<ServeState>>> = Arc::default();
    let cancelling = {
        let (seen, served) = (Arc::clone(&seen), Arc::clone(&served));
        move |digest: &str| {
            let mut seen = seen.lock().expect("the digests looked up");
            seen.push(digest.to_owned());
            if seen.len() == 1
                && let Some(state) = served.get().and_then(Weak::upgrade)
                && let Some(job) = state.matches.job()
            {
                state.matches.cancel(&job);
            }
        }
    };
    let settings = PassSettings {
        workers: 1,
        after_lookup: Some(Arc::new(cancelling)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    assert!(served.set(Arc::downgrade(&state)).is_ok(), "set once");

    kicked(&state);

    let first = state.matches.job().expect("the first pass showed a job");
    assert_eq!(
        first.ended(),
        Some(JobEnded::Cancelled(Step::Matching)),
        "the cancel stopped the first pass"
    );
    let looked = seen.lock().expect("the digests looked up").clone();
    assert_eq!(looked.len(), 1, "one file looked up: {looked:?}");
    let marked: Vec<String> = (lookups(&library).into_iter())
        .map(|(digest, _, _)| digest)
        .collect();
    assert_eq!(marked, looked, "only its lookup is stored");

    kicked(&state);

    let second = state.matches.job().expect("the second pass showed a job");
    assert_ne!(second.id, first.id, "the second pass has a job of its own");
    assert_eq!(
        second.ended(),
        Some(JobEnded::Finished),
        "and ran to its end"
    );
    let looked = seen.lock().expect("the digests looked up").clone();
    let distinct: HashSet<&str> = looked.iter().map(String::as_str).collect();
    assert_eq!(
        distinct.len(),
        looked.len(),
        "no file looked up twice: {looked:?}"
    );
    assert_eq!(
        distinct,
        files.iter().map(|file| file.digest).collect(),
        "every file looked up"
    );
    assert_eq!(lookups(&library), every_lookup(&files), "each marked");

    kicked(&state);

    assert_eq!(
        state.matches.job().map(|job| job.id),
        Some(second.id),
        "with nothing due, a kick shows no job"
    );
}

/// A kick lands as the first file's lookup is stored, on one worker, with no
/// cancel: the pass lists again for the job it runs, which ends finished, and
/// no file is looked up twice.
#[test]
fn a_kick_during_a_pass_lists_again_for_its_own_job() {
    let fixture = Fixture::new("match-pass-kick-during");
    let files = four();
    let library = planted(&files);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let served: Arc<OnceLock<Weak<ServeState>>> = Arc::default();
    let kicking = {
        let (seen, served) = (Arc::clone(&seen), Arc::clone(&served));
        move |digest: &str| {
            let mut seen = seen.lock().expect("the digests looked up");
            seen.push(digest.to_owned());
            if seen.len() == 1
                && let Some(state) = served.get().and_then(Weak::upgrade)
            {
                kick(&state);
            }
        }
    };
    let settings = PassSettings {
        workers: 1,
        after_lookup: Some(Arc::new(kicking)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    assert!(served.set(Arc::downgrade(&state)).is_ok(), "set once");

    kicked(&state);

    let job = state.matches.job().expect("the pass showed a job");
    assert_eq!(
        job.ended(),
        Some(JobEnded::Finished),
        "the kick ended nothing"
    );
    let looked = seen.lock().expect("the digests looked up").clone();
    let distinct: HashSet<&str> = looked.iter().map(String::as_str).collect();
    assert_eq!(
        distinct.len(),
        looked.len(),
        "no file looked up twice: {looked:?}"
    );
    assert_eq!(lookups(&library), every_lookup(&files), "each marked");
}

/// A lookup panics after the first file is marked, on one worker, which takes
/// the coordinator down with it: its job ends, and a later kick starts a pass
/// that looks up what is still due.
#[test]
fn a_panic_in_a_lookup_leaves_a_later_kick_to_start_a_pass() {
    let fixture = Fixture::new("match-pass-panics");
    let files = four();
    let library = planted(&files);
    let armed = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let panicking = {
        let armed = Arc::clone(&armed);
        move |_: &str| {
            if armed.swap(false, std::sync::atomic::Ordering::SeqCst) {
                panic!("a lookup bug");
            }
        }
    };
    let settings = PassSettings {
        workers: 1,
        after_lookup: Some(Arc::new(panicking)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let first = state.matches.job().expect("the first pass showed a job");
    assert_eq!(first.ended(), Some(JobEnded::Finished), "its job is ended");

    kicked(&state);

    let second = state.matches.job().expect("a later kick showed a job");
    assert_ne!(second.id, first.id, "a later kick starts a pass");
    assert_eq!(lookups(&library), every_lookup(&files), "every file marked");
}

/// A row of the current versions stays as stored, so a pair already stored
/// under them is not scored again: one planted at 0.99 where A and B score
/// 0.95.
#[test]
fn a_pair_already_stored_is_not_scored_again() {
    let fixture = Fixture::new("match-pass-stored");
    let files = four();
    let library = planted(&files);
    library
        .conn()
        .execute(
            "INSERT INTO content_match
               (sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor, runs,
                fingerprint_version, scorer_version)
             VALUES ('d-a', 'd-b', 0.99, 39, 40, 39, 40, 39, NULL, '[]', ?1, ?2)",
            rusqlite::params![fingerprint::VERSION, SCORER_VERSION],
        )
        .expect("plants A and B at 0.99 under the current versions");
    let scored_pairs = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let pairs = stored(&library);
    let ab = (pairs.get(&key(&files[0], &files[1]))).expect("A and B are still stored");
    assert_eq!(
        (ab.v, ab.long_paired, ab.floor, ab.runs.len()),
        (0.99, 39, None, 0),
        "A and B as planted"
    );
    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert!(
        !scored_pairs.contains(&key(&files[0], &files[1])),
        "A and B are not scored: {scored_pairs:?}"
    );
    assert!(
        scored_pairs.contains(&key(&files[0], &files[2])),
        "the fixture: A's other leader is scored: {scored_pairs:?}"
    );
    assert_eq!(lookups(&library), every_lookup(&files), "each marked");
}

/// The fingerprint version before the strip join: a row or mark under it is
/// of another print than the pass's.
const FIRST_PRINT: u32 = 1;

/// A stored pair as the version rule touches it: its id, its figures, its
/// versions, and its Split as `(state, split_by, split_at, split_group)`.
type Row = (
    i64,
    NewPair,
    (u32, u32),
    (String, Option<i64>, Option<String>, Option<i64>),
);

/// The row between the two digests of `pair`, the smaller first, or `None`
/// where none is.
fn the_row(conn: &Connection, pair: &(String, String)) -> Option<Row> {
    let found = (matches::pairs(conn).expect("reads the pairs").into_iter())
        .find(|found| (&found.new.sha_a, &found.new.sha_b) == (&pair.0, &pair.1))?;
    let (versions, split) = conn
        .query_row(
            "SELECT fingerprint_version, scorer_version, state, split_by, split_at, split_group
               FROM content_match WHERE id = ?1",
            [found.id],
            |r| {
                Ok((
                    (r.get(0)?, r.get(1)?),
                    (r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?),
                ))
            },
        )
        .expect("reads the row");
    Some((found.id, found.new, versions, split))
}

/// A row of another print is scored again in place: A and B planted at 0.99
/// under the first print, where this print scores them 0.95, read 0.95 under
/// the current versions in the same row, so an edition it joins stays joined
/// by it.
#[test]
fn a_pair_stored_under_another_print_is_scored_again() {
    let fixture = Fixture::new("match-pass-stored-earlier");
    let files = four();
    let library = planted(&files);
    let id = {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO content_match
               (sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor, runs,
                fingerprint_version, scorer_version)
             VALUES ('d-a', 'd-b', 0.99, 39, 40, 39, 40, 39, NULL, '[]', ?1, ?2)",
            rusqlite::params![FIRST_PRINT, SCORER_VERSION],
        )
        .expect("plants A and B at 0.99 under the first print");
        conn.last_insert_rowid()
    };
    let scored_pairs = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let ab = key(&files[0], &files[1]);
    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert!(
        scored_pairs.contains(&ab),
        "A and B are scored again: {scored_pairs:?}"
    );
    assert_eq!(
        the_row(&library.conn(), &ab).map(|(id, pair, versions, _)| (id, pair.v, versions)),
        Some((
            id,
            scored(&files[0], &files[1]).v,
            (fingerprint::VERSION, SCORER_VERSION)
        )),
        "A and B's row, its id kept, reads the new score under the current versions"
    );
}

/// A mark's digest with the set and shape it records: its copies and its
/// range's two ends, as stored.
type MarkStored = (String, Option<String>, Option<f64>, Option<f64>);

/// Each mark as stored, by digest.
fn marks_read(library: &Library) -> Vec<MarkStored> {
    library
        .conn()
        .prepare("SELECT sha256, copies, range_start, range_end FROM match_lookup ORDER BY sha256")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .expect("reads the marks")
}

/// A mark of the first print says nothing to a pass of this one, though it
/// records the set and shape a lookup reads now: each file is looked up
/// again, once, and marked under the current versions with the same set and
/// shape, and a second kick looks nothing up.
#[test]
fn a_file_marked_under_another_print_is_looked_up_again_once() {
    let fixture = Fixture::new("match-pass-marked-earlier");
    let files = four();
    let library = planted(&files);
    let alone = matches::Under {
        copies: Vec::new(),
        range: None,
    };
    let marks: Vec<matches::Mark<'_>> = (files.iter())
        .map(|file| (file.digest, Some(&alone)))
        .collect();
    matches::store_marking(&library.conn(), &[], &marks, FIRST_PRINT, SCORER_VERSION)
        .expect("marks each file under the first print");
    let read = marks_read(&library);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let mut looked = seen.lock().expect("the digests looked up").clone();
    looked.sort();
    assert_eq!(
        looked,
        ["d-a", "d-b", "d-c", "d-d"],
        "each file looked up again, once"
    );
    assert_eq!(
        (lookups(&library), marks_read(&library)),
        (every_lookup(&files), read),
        "each marked under the current versions, with the set and shape it held"
    );

    kicked(&state);

    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        4,
        "a second kick looks nothing up"
    );
}

/// A mark of the scorer before this one says nothing to a pass of this one, as
/// a mark of another print says nothing: each file is looked up again, once,
/// and marked under the current versions, and a second kick looks nothing up.
#[test]
fn a_file_marked_under_the_scorer_before_this_one_is_looked_up_again_once() {
    let fixture = Fixture::new("match-pass-marked-by-the-scorer-before");
    let files = four();
    let library = planted(&files);
    let alone = matches::Under {
        copies: Vec::new(),
        range: None,
    };
    let marks: Vec<matches::Mark<'_>> = (files.iter())
        .map(|file| (file.digest, Some(&alone)))
        .collect();
    matches::store_marking(
        &library.conn(),
        &[],
        &marks,
        fingerprint::VERSION,
        SCORER_VERSION - 1,
    )
    .expect("marks each file under the scorer before this one");
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let mut looked = seen.lock().expect("the digests looked up").clone();
    looked.sort();
    assert_eq!(
        looked,
        ["d-a", "d-b", "d-c", "d-d"],
        "each file looked up again, once"
    );
    assert_eq!(
        lookups(&library),
        every_lookup(&files),
        "each marked under the current versions"
    );

    kicked(&state);

    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        4,
        "a second kick looks nothing up"
    );
}

/// A file whose bytes change, as on a re-download, is known by its new digest,
/// which no lookup has marked: the next pass looks it up, and it alone.
#[test]
fn a_file_with_new_bytes_is_looked_up_afresh() {
    let fixture = Fixture::new("match-pass-new-bytes");
    let files = four();
    let library = planted(&files);
    let seen = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    kicked(&state);
    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        4,
        "the fixture: the first pass looks up all four"
    );
    let renewed = File {
        digest: "d-a2",
        reading: Direction::RightToLeft,
        pages: files[0].pages.clone(),
    };
    {
        let conn = library.conn();
        conn.execute("UPDATE member SET sha256 = 'd-a2' WHERE sha256 = 'd-a'", [])
            .expect("A's bytes change");
        plant_prints(&conn, renewed.digest, &renewed.pages);
    }

    kicked(&state);

    assert_eq!(
        seen.lock().expect("the digests looked up")[4..],
        ["d-a2"],
        "the second pass looks up the new digest alone"
    );
    assert_eq!(
        stored(&library)
            .get(&key(&renewed, &files[1]))
            .map(|pair| pair.v),
        Some(scored(&renewed, &files[1]).v),
        "the new digest pairs with B"
    );
    assert!(
        lookups(&library).contains(&("d-a2".to_owned(), fingerprint::VERSION, SCORER_VERSION)),
        "the new digest is marked"
    );
}

/// `pages` as ten runs of two ordinary pages and a spread, its whole hashes
/// drawn from `seed` on: each spread's halves are the next two pages, the
/// earlier on the side a work reading `reading` reads first.
fn as_spreads(pages: &[PageHash], seed: u64, reading: Direction) -> Vec<PagePrint> {
    (seed..)
        .zip(pages.chunks(4))
        .flat_map(|(seed, four)| {
            let (earlier, later) = (four[2], four[3]);
            let (left, right) = match reading {
                Direction::LeftToRight => (earlier, later),
                Direction::RightToLeft => (later, earlier),
            };
            [page(four[0]), page(four[1]), spread(seed, left, right)]
        })
        .collect()
}

/// Forty pages, each its own page in one file and in the other ten runs of
/// two pages and a spread: the spreads' halves line up with the pages only in
/// the order their work reads them, and read the other way no run is four
/// slots long. One pair reads left to right and one right to left, so a pass
/// that read every work one way stores neither of the other way's.
#[test]
fn a_left_to_right_work_is_scored_in_its_own_direction() {
    let fixture = Fixture::new("match-pass-direction");
    let (ltr, rtl) = (pool(6_000), pool(7_000));
    let files = [
        File {
            digest: "d-ltr-pages",
            reading: Direction::LeftToRight,
            pages: ltr.iter().copied().map(page).collect(),
        },
        File {
            digest: "d-ltr-spreads",
            reading: Direction::LeftToRight,
            pages: as_spreads(&ltr, 6_100, Direction::LeftToRight),
        },
        File {
            digest: "d-rtl-pages",
            reading: Direction::RightToLeft,
            pages: rtl.iter().copied().map(page).collect(),
        },
        File {
            digest: "d-rtl-spreads",
            reading: Direction::RightToLeft,
            pages: as_spreads(&rtl, 7_100, Direction::RightToLeft),
        },
    ];
    let library = planted(&files);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let pairs = stored(&library);
    for (pages, spreads) in [(&files[0], &files[1]), (&files[2], &files[3])] {
        let named = format!("{} and {}", pages.digest, spreads.digest);
        let pair =
            (pairs.get(&key(pages, spreads))).unwrap_or_else(|| panic!("{named} are stored"));
        assert!(pair.v >= BAR, "{named} join: {}", pair.v);
        assert_eq!(pair.v, scored(pages, spreads).v, "{named} at their V");
        assert_eq!(
            (pair.a_slots, pair.b_slots, pair.a_pages, pair.b_pages),
            (40, 40, 40, 30),
            "{named}: each spread gives two slots"
        );
    }
}

/// The joined file is the whole one with its pages 10 to 13 drawn as one
/// strip run read as one page: 37 pages over the same 40 entries. The joined
/// page hashes as page 10, so it pairs and only the pass leaves it out of the
/// runs. The pair stores each side's entries, 40, and its runs in entries.
#[test]
fn a_volume_pair_holding_a_joined_page_stores_its_entry_counts() {
    let fixture = Fixture::new("match-pass-joined-page");
    let art = pool(8_000);
    let joined = PagePrint {
        height: 6_000,
        entries: 4,
        ..page(art[10])
    };
    let strip: Vec<PagePrint> = (art[..10].iter().copied().map(page))
        .chain([joined])
        .chain(art[14..].iter().copied().map(page))
        .collect();
    let files = [
        File {
            digest: "d-joined",
            reading: Direction::RightToLeft,
            pages: strip,
        },
        ordinary("d-whole", art),
    ];
    let library = planted(&files);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let pair = (stored(&library).remove(&key(&files[0], &files[1])))
        .expect("the joined file pairs with the whole one");
    assert_eq!(
        (pair.sha_a.as_str(), pair.a_slots, pair.b_slots),
        ("d-joined", 37, 40),
        "the fixture: the joined file, the shorter, goes first"
    );
    assert_eq!(
        (pair.a_pages, pair.b_pages),
        (40, 40),
        "each side's entries, not its pages"
    );
    assert_eq!(
        pair.runs,
        [(range(0, 9), range(0, 9)), (range(14, 39), range(14, 39))],
        "the runs in entries, round the joined page's 10 to 13"
    );
}

/// A lookup is stored only once the job lock is free, since a rule save's
/// derive writes the whole store under it.
#[test]
fn a_lookup_is_stored_once_the_job_lock_is_free() {
    let fixture = Fixture::new("match-pass-job-lock");
    let files = four();
    let library = planted(&files);
    let (scoring, scored_one) = mpsc::channel();
    let settings = PassSettings {
        after_scoring: Some(Arc::new(move |_: &str, _: &str| {
            let _ = scoring.send(());
        })),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let held = test_support::holding_the_job(&state);

    kick(&state);
    scored_one
        .recv_timeout(SETTLE)
        .expect("a worker scores a pair");
    std::thread::sleep(POLL * 4);

    assert_eq!(
        lookups(&library),
        Vec::new(),
        "no lookup stored while the lock is held"
    );
    assert_eq!(stored(&library), BTreeMap::new(), "nor any pair");
    drop(held);
    assert!(state.matches.settle(SETTLE), "the pass ends");
    assert_eq!(
        lookups(&library),
        every_lookup(&files),
        "each stored once it is free"
    );
}

/// A hook that counts each call.
pub(super) fn counting(into: &Arc<AtomicUsize>) -> Hook {
    let into = Arc::clone(into);
    Arc::new(move || {
        into.fetch_add(1, Ordering::SeqCst);
    })
}

/// The feed's `ended` marker of `state`.
fn ended(state: &ServeState) -> u64 {
    state.jobs_ended.ended.load(Ordering::SeqCst)
}

/// The title set by hand on [`planted_beside_a_document_gap`]'s volume.
const HAND_TITLE: &str = "Hand-Set Title";

/// A store holding each of `files` as [`planted`] does, beside a directory
/// that keeps hand documents, holding one scanned volume whose title was set
/// by hand and whose document has since gone: what a derive that reconciles
/// documents writes again, and nothing else does. Answers the store and the
/// document's path.
fn planted_beside_a_document_gap(fixture: &Fixture, files: &[File]) -> (Arc<Library>, PathBuf) {
    let library = test_support::library();
    let address = {
        let conn = library.conn();
        plant_root(&conn, 1, "/srv/volumes");
        let top = fixture.join("documented");
        let series = top.join("Documented");
        std::fs::create_dir_all(&series).expect("makes the series directory");
        let _ = cbz_pages(&series, "Documented v01.cbz", 3, 0);
        let root = scan::add_root(&conn, &top).expect("adds the directory");
        scan::scan_root(&conn, &root).expect("walks it");
        conn.execute(
            "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
            [root.id],
        )
        .expect("the directory keeps hand documents");
        derive::derive(&conn).expect("derives the volume");
        let work: i64 = conn
            .query_row(
                "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.root_id = ?1",
                [root.id],
                |r| r.get(0),
            )
            .expect("the volume's work");
        let mut doc = librarydoc::of(&conn, work).expect("projects the work");
        doc.title = Some(HAND_TITLE.to_owned());
        librarydoc::apply(&conn, work, &doc).expect("sets the title by hand");
        hand::save(&conn, work).expect("saves the document");
        derive::derive(&conn).expect("settles the document");
        let address = hand::path_for(&conn, work)
            .expect("addresses the document")
            .expect("a work in a directory has an address");
        std::fs::remove_file(&address).expect("the document goes");
        for (volume, file) in (1_u32..).zip(files) {
            plant(&conn, file, f64::from(volume));
        }
        address
    };
    (library, address)
}

/// The title the document at `address` holds, or `None` where there is none.
fn documented_title(address: &Path) -> Option<String> {
    let text = std::fs::read_to_string(address).ok()?;
    let doc: serde_json::Value = serde_json::from_str(&text).expect("a JSON document");
    doc["title"].as_str().map(str::to_owned)
}

/// A and B pair at 0.95, from the bar up, so the pass derives once its
/// lookups are stored, and the derive writes the missing document again. The
/// pass's own job is not counted in `ended`, so the one move is the derive's.
#[test]
fn a_pass_that_stored_a_pair_at_the_bar_derives_once_and_moves_ended() {
    let fixture = Fixture::new("match-pass-derives");
    let files = four();
    let (library, address) = planted_beside_a_document_gap(&fixture, &files);
    let derives = Arc::default();
    let settings = PassSettings {
        after_derive: Some(counting(&derives)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let before = (ended(&state), documented_title(&address));

    kicked(&state);

    let ab = stored(&library)
        .get(&key(&files[0], &files[1]))
        .map(|pair| pair.v);
    assert!(
        ab.is_some_and(|v| v >= BAR),
        "the fixture: A and B are stored at the bar: {ab:?}"
    );
    assert_eq!(before.1, None, "the fixture: the document has gone");
    assert_eq!(derives.load(Ordering::SeqCst), 1, "one derive");
    assert_eq!(
        documented_title(&address).as_deref(),
        Some(HAND_TITLE),
        "the derive wrote the document again"
    );
    assert_eq!(ended(&state), before.0 + 1, "`ended` moves once");
    assert_eq!(
        state.matches.job().and_then(|job| job.ended()),
        Some(JobEnded::Finished),
        "the job ran to its end"
    );
}

/// Each work holding `digest`, by id.
fn holders(conn: &Connection, digest: &str) -> Vec<i64> {
    conn.prepare(
        "SELECT DISTINCT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE m.sha256 = ?1 ORDER BY e.work_id",
    )
    .and_then(|mut stmt| stmt.query_map([digest], |r| r.get(0))?.collect())
    .unwrap_or_else(|e| panic!("the works holding {digest}: {e}"))
}

/// [`a_pair_the_pass_stores_at_the_bar_joins_at_its_derive`]'s store: an
/// English volume and its raw, each a work of its own, carrying A's and B's
/// prints. Answers the store and the two files' digests, English first.
fn an_english_volume_and_its_raw(fixture: &Fixture) -> (Arc<Library>, String, String) {
    let [a, b, ..] = four();
    let library = test_support::library();
    let (en, ja) = {
        let conn = library.conn();
        let mut scanned = Vec::new();
        for (seed, name, key, kind, file) in [
            (10, "Volumes", "en", "official", "Oshi/v01/Oshi v01.cbz"),
            (20, "Raw", "ja", "raw", "Oshinoko/v01/Oshinoko v01.cbz"),
        ] {
            let at = fixture.join(name);
            let (dir, archive) = file.rsplit_once('/').expect("a file in a directory");
            std::fs::create_dir_all(at.join(dir)).expect("makes the volume's directory");
            let _ = cbz_pages(&at.join(dir), archive, 3, seed);
            let root = scan::add_root_in(&conn, &at, scan::InLibrary::Named("Manga"))
                .expect("adds the directory");
            conn.execute(
                "UPDATE root SET edition_key = ?2, default_kind = ?3, default_language = ?2
                  WHERE id = ?1",
                rusqlite::params![root.id, key, kind],
            )
            .expect("labels it");
            scan::scan_root(&conn, &root).expect("scans it");
            scanned.push((root.id, file));
        }
        derive::derive(&conn).expect("derives each volume a work of its own");
        let digests: Vec<String> = scanned
            .iter()
            .map(|(root, file)| {
                conn.query_row(
                    "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
                    rusqlite::params![root, file],
                    |r| r.get(0),
                )
                .expect("the file's digest")
            })
            .collect();
        plant_prints(&conn, &digests[0], &a.pages);
        plant_prints(&conn, &digests[1], &b.pages);
        (digests[0].clone(), digests[1].clone())
    };
    (library, en, ja)
}

/// An English volume and its raw, scanned from directories of library
/// `Manga`, which matches by content, each in a series of its own, carry A's
/// and B's prints (V 0.95): the pass stores their pair at the bar, and its own
/// derive puts the raw on the English volume's work, joined by that pair.
#[test]
fn a_pair_the_pass_stores_at_the_bar_joins_at_its_derive() {
    let fixture = Fixture::new("match-pass-joins");
    let (library, en, ja) = an_english_volume_and_its_raw(&fixture);
    let apart = {
        let conn = library.conn();
        (holders(&conn, &en), holders(&conn, &ja))
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let conn = library.conn();
    let (id, v): (i64, f64) = conn
        .query_row(
            "SELECT id, v FROM content_match WHERE ?1 IN (sha_a, sha_b) AND ?2 IN (sha_a, sha_b)",
            [&en, &ja],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the pass stored the pair");
    assert!(v >= BAR, "the fixture: the pair is at the bar: {v}");
    assert_ne!(apart.0, apart.1, "the fixture: two works before the pass");
    let host = holders(&conn, &en);
    assert_eq!(
        holders(&conn, &ja),
        host,
        "the raw joined the English volume's work"
    );
    let editions: Vec<(String, Option<i64>)> = conn
        .prepare("SELECT key, joined_by FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([host[0]], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("the host's editions");
    assert_eq!(
        editions,
        [("en".to_owned(), None), ("ja".to_owned(), Some(id))],
        "the raw is an edition of it, joined by the pair"
    );
}

/// Each edition holding one of `digests`, by id, with its work and the pair
/// that joins it.
fn editions_of(conn: &Connection, digests: [&str; 2]) -> Vec<(i64, i64, Option<i64>)> {
    conn.prepare(
        "SELECT DISTINCT e.id, e.work_id, e.joined_by
           FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE m.sha256 IN (?1, ?2) ORDER BY e.id",
    )
    .and_then(|mut stmt| {
        stmt.query_map(digests, |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect()
    })
    .expect("reads the editions")
}

/// `pair` at `v` with no figure the pass would write, stored under the
/// first print with no mark.
fn stored_under_the_first_print(conn: &Connection, pair: &(String, String), v: f64) {
    let planted = NewPair {
        sha_a: pair.0.clone(),
        sha_b: pair.1.clone(),
        v,
        long_paired: 38,
        a_slots: 40,
        b_slots: 40,
        a_pages: 40,
        b_pages: 40,
        floor: None,
        runs: Vec::new(),
    };
    matches::store_marking(conn, &[planted], &[], FIRST_PRINT, SCORER_VERSION)
        .expect("stores the pair under the first print");
}

/// A join holds through a new print (the owner's ruling): two English volumes
/// and two originals of library `Manga`, each in a series of its own. The
/// second raw, a pool of its own, was joined to the second English volume (D's
/// prints) by a pair of the first print at 0.95; this print scores the two
/// under the floor. The first raw carries B's prints and the first English
/// volume A's, so the pass stores their pair at the bar and derives. The joined
/// pair's row, its edition's join and that edition's work all stand.
#[test]
fn a_joined_pair_that_scores_under_the_floor_again_stays_joined() {
    let fixture = Fixture::new("match-pass-joined-under-floor");
    let [a, b, _, d] = four();
    let e = ordinary("d-e", pool(5_000));
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), "Oshi/Oshi v01.cbz", a.pages),
            ("Raw", ("ja", "raw"), "Oshinoko/Oshinoko v01.cbz", b.pages),
            (
                "Volumes",
                ("en", "official"),
                "Frieren/Frieren v01.cbz",
                d.pages.clone(),
            ),
            (
                "Raw",
                ("ja", "raw"),
                "Sousou/Sousou v01.cbz",
                e.pages.clone(),
            ),
        ],
    );
    let (en, ja) = (
        &paths["Frieren/Frieren v01.cbz"],
        &paths["Sousou/Sousou v01.cbz"],
    );
    let joined = pair_of(en, ja);
    let before = {
        let conn = library.conn();
        stored_under_the_first_print(&conn, &joined, 0.95);
        derive::derive(&conn).expect("joins the raw by the pair");
        (
            the_row(&conn, &joined),
            editions_of(&conn, [en.as_str(), ja.as_str()]),
        )
    };
    let id = before.0.as_ref().map(|row| row.0);
    assert!(
        id.is_some() && before.1.iter().any(|&(_, _, by)| by == id),
        "the fixture: an edition joined by the pair: {before:?}"
    );
    assert!(
        scored(&d, &e).v < FLOOR,
        "the fixture: this print scores them under the floor"
    );
    let scored_pairs = Arc::default();
    let derives = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scored_pairs)),
        after_derive: Some(counting(&derives)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert!(
        scored_pairs.contains(&joined),
        "the fixture: the joined pair is scored again: {scored_pairs:?}"
    );
    assert_eq!(
        derives.load(Ordering::SeqCst),
        1,
        "the fixture: the pass derives"
    );
    let conn = library.conn();
    assert_eq!(
        (
            the_row(&conn, &joined),
            editions_of(&conn, [en.as_str(), ja.as_str()])
        ),
        before,
        "the pair's row as stored, and its edition joined by it on the same work"
    );
}

/// A Split holds through a new print: an English volume and its raw, A's and
/// B's prints, which this print scores 0.95, their pair stored under the
/// first print and split, are scored again. The row takes the new score in
/// place, still split by whom and when it was, and the pass's derive keeps
/// the two apart.
#[test]
fn a_split_pair_stays_split_through_a_new_print() {
    let fixture = Fixture::new("match-pass-split-reprinted");
    let (library, en, ja) = an_english_volume_and_its_raw(&fixture);
    let [a, b, ..] = four();
    let split = pair_of(&en, &ja);
    let (before, apart) = {
        let conn = library.conn();
        stored_under_the_first_print(&conn, &split, 0.99);
        conn.execute(
            "INSERT INTO user (id, name, password_hash) VALUES (4, 'admin', 'x')",
            [],
        )
        .expect("an admin");
        let id = the_row(&conn, &split).expect("the fixture: the pair").0;
        assert_eq!(
            matches::set_state(&conn, &[id], matches::State::Split, Some(4)),
            Ok(1),
            "the fixture: splits the pair"
        );
        derive::derive(&conn).expect("derives with the pair split");
        (
            the_row(&conn, &split).expect("the split row"),
            (holders(&conn, &en), holders(&conn, &ja)),
        )
    };
    assert!(
        before.3.0 == "split" && apart.0 != apart.1,
        "the fixture: split, and two works: {before:?} {apart:?}"
    );
    let derives = Arc::default();
    let settings = PassSettings {
        after_derive: Some(counting(&derives)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    assert_eq!(
        derives.load(Ordering::SeqCst),
        1,
        "the fixture: the pass derives"
    );
    let conn = library.conn();
    assert_eq!(
        the_row(&conn, &split).map(|(id, pair, versions, split)| (id, pair.v, versions, split)),
        Some((
            before.0,
            scored(&a, &b).v,
            (fingerprint::VERSION, SCORER_VERSION),
            before.3
        )),
        "the new score in the same row, under the current versions, split as it was"
    );
    assert_eq!(
        (holders(&conn, &en), holders(&conn, &ja)),
        apart,
        "each still on its own work"
    );
}

/// A and C of [`four`], which this print scores 0.7, and X, C's pages in
/// reverse under a digest sorted before A's, in digest order. X holds every
/// page C holds and is walked first, so it takes the tie on each page of A's
/// or C's nearest one of C's: every vote A or C casts is X's, and neither is
/// the other's leader. In reverse, X's pages pair with neither in order.
fn a_and_c_beside_c_reversed() -> [File; 3] {
    let [a, _, c, _] = four();
    let mut reversed = c.pages.clone();
    reversed.reverse();
    let x = File {
        digest: "d-0",
        reading: Direction::RightToLeft,
        pages: reversed,
    };
    [x, a, c]
}

/// Each of `files`' leaders by digest, as a listing of them all gives them:
/// each a single volume, all of one library.
fn leaders_of(files: &[File]) -> BTreeMap<&'static str, Vec<&'static str>> {
    let mut sorted: Vec<&File> = files.iter().collect();
    sorted.sort_by_key(|file| file.digest);
    let entries: Vec<volume_match::Entry> = ((1_u32..).zip(&sorted))
        .map(|(volume, file)| volume_match::Entry {
            key: file.digest.to_owned(),
            slots: file.slots().hashes,
            libraries: BTreeSet::from([1]),
            series: None,
            volume: Some(f64::from(volume)),
            volume_end: None,
        })
        .collect();
    (0..entries.len())
        .map(|at| {
            let leaders = volume_match::leaders(&entries, at);
            (
                sorted[at].digest,
                leaders.into_iter().map(|l| sorted[l].digest).collect(),
            )
        })
        .collect()
}

/// The fixture of [`a_and_c_beside_c_reversed`] as the tests below need it:
/// X's leaders are A and C, A's and C's are X alone, and X pairs with
/// neither.
fn the_fixture_leaves_a_and_c_out_of_each_others_leaders(files: &[File; 3]) {
    let [x, a, c] = files;
    assert_eq!(
        leaders_of(files),
        BTreeMap::from([
            (x.digest, vec![a.digest, c.digest]),
            (a.digest, vec![x.digest]),
            (c.digest, vec![x.digest]),
        ]),
        "the fixture: each file's leaders"
    );
    assert!(
        scored(x, a).v < FLOOR && scored(x, c).v < FLOOR,
        "the fixture: X pairs with neither"
    );
}

/// A pair of another print is scored again when its second file is looked
/// up, whatever that file's votes: A and C stored under the first print at
/// 0.99 beside X, which takes every vote either casts. C is printed only
/// after A's lookup, so A's could not score their pair, and C's leaders leave
/// A out. The row takes this print's score in place, under the current
/// versions, unsplit and joining nothing.
#[test]
fn a_stale_pair_is_scored_again_when_its_second_file_is_looked_up_whatever_its_votes() {
    let fixture = Fixture::new("match-pass-stale-outside-the-leaders");
    let files = a_and_c_beside_c_reversed();
    the_fixture_leaves_a_and_c_out_of_each_others_leaders(&files);
    let [_, a, c] = &files;
    let library = planted(&files);
    let printed = |version: u32| {
        library
            .conn()
            .execute(
                "UPDATE fingerprint SET version = ?2 WHERE sha256 = ?1",
                rusqlite::params![c.digest, version],
            )
            .expect("sets C's print version");
    };
    let ac = key(a, c);
    let (id, editions) = {
        let conn = library.conn();
        stored_under_the_first_print(&conn, &ac, 0.99);
        (
            the_row(&conn, &ac).expect("the fixture: the stale row").0,
            editions_of(&conn, [a.digest, c.digest]),
        )
    };
    printed(FIRST_PRINT);
    let scored_pairs = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);
    assert_eq!(
        (
            marked(&library),
            the_row(&library.conn(), &ac).map(|(id, pair, versions, _)| (id, pair.v, versions))
        ),
        (
            in_order([files[0].digest, a.digest]),
            Some((id, 0.99, (FIRST_PRINT, SCORER_VERSION)))
        ),
        "the fixture: A looked up while C took no part, and the stale row stands"
    );

    printed(fingerprint::VERSION);
    kicked(&state);

    let ac_scored = scored(a, c);
    let conn = library.conn();
    assert_eq!(
        the_row(&conn, &ac),
        Some((
            id,
            NewPair {
                sha_a: "d-a".to_owned(),
                sha_b: "d-c".to_owned(),
                v: ac_scored.v,
                long_paired: 28,
                a_slots: 40,
                b_slots: 40,
                a_pages: 40,
                b_pages: 40,
                floor: ac_scored.floor,
                runs: vec![(range(0, 27), range(0, 27))],
            },
            (fingerprint::VERSION, SCORER_VERSION),
            ("scored".to_owned(), None, None, None)
        )),
        "A and C's row, its id kept, reads this print's score under the current versions, \
         unsplit"
    );
    assert_eq!(
        editions_of(&conn, [a.digest, c.digest]),
        editions,
        "no edition joined by the row"
    );
    drop(conn);
    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert_eq!(
        scored_pairs.iter().filter(|&pair| *pair == ac).count(),
        1,
        "A and C are scored once, at C's lookup: {scored_pairs:?}"
    );
    assert_eq!(lookups(&library), every_lookup(&files), "each marked");
}

/// A pair stored under the current versions is not scored again where a
/// lookup is offered it as a pair's file rather than a leader: A and C
/// stored at 0.99 under the current versions beside X, which takes every vote
/// either casts, all three due. The row stands as planted.
#[test]
fn a_current_pair_outside_the_leaders_is_not_scored_again() {
    let fixture = Fixture::new("match-pass-current-outside-the-leaders");
    let files = a_and_c_beside_c_reversed();
    the_fixture_leaves_a_and_c_out_of_each_others_leaders(&files);
    let [x, a, c] = &files;
    let library = planted(&files);
    library
        .conn()
        .execute(
            "INSERT INTO content_match
               (sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor, runs,
                fingerprint_version, scorer_version)
             VALUES ('d-a', 'd-c', 0.99, 39, 40, 39, 40, 39, NULL, '[]', ?1, ?2)",
            rusqlite::params![fingerprint::VERSION, SCORER_VERSION],
        )
        .expect("plants A and C at 0.99 under the current versions");
    let ac = key(a, c);
    let before = the_row(&library.conn(), &ac);
    let scored_pairs = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert!(
        !scored_pairs.contains(&ac),
        "A and C are not scored: {scored_pairs:?}"
    );
    assert!(
        scored_pairs.contains(&key(x, a)) && scored_pairs.contains(&key(x, c)),
        "the fixture: X's lookup scores its leaders: {scored_pairs:?}"
    );
    assert_eq!(
        the_row(&library.conn(), &ac),
        before,
        "A and C's row as planted"
    );
    assert_eq!(lookups(&library), every_lookup(&files), "each marked");
}

/// A file [`scanned_with_prints`] shelves: its directory's name and its
/// edition key and kind, its path there, and the prints planted for it.
pub(super) type Shelved<'a> = (&'a str, (&'a str, &'a str), &'a str, Vec<PagePrint>);

/// `files`, each an archive of as many pages as its prints and of bytes its
/// own, in its directory under `fixture`, each directory of library `Manga`,
/// which matches by content, scanned and derived, and each file's prints
/// planted under its digest. Answers the store and each file's digest by its
/// path.
pub(super) fn scanned_with_prints(
    fixture: &Fixture,
    files: &[Shelved<'_>],
) -> (Arc<Library>, BTreeMap<String, String>) {
    scanned_with_prints_in(fixture, files, &[])
}

/// [`scanned_with_prints`], each directory `libraries` names filed under the
/// library it gives, created with matching on, rather than under `Manga`.
/// Each file's digest is the one the derive took; a file it left without one
/// is given the one the fingerprint pass would record.
pub(super) fn scanned_with_prints_in(
    fixture: &Fixture,
    files: &[Shelved<'_>],
    libraries: &[(&str, &str)],
) -> (Arc<Library>, BTreeMap<String, String>) {
    let library = test_support::library();
    let mut digests = BTreeMap::new();
    {
        let conn = library.conn();
        let mut roots: BTreeMap<&str, i64> = BTreeMap::new();
        for (seed, (name, (key, kind), file, prints)) in (10..).step_by(10).zip(files) {
            let at = fixture.join(name);
            let (dir, archive) = file.rsplit_once('/').expect("a file in a directory");
            std::fs::create_dir_all(at.join(dir)).expect("makes the series' directory");
            let _ = cbz_pages(&at.join(dir), archive, entries(prints), seed);
            if roots.contains_key(name) {
                continue;
            }
            let filed = (libraries.iter())
                .find(|(dir, _)| dir == name)
                .map_or("Manga", |(_, library)| *library);
            let root = scan::add_root_in(&conn, &at, scan::InLibrary::Named(filed))
                .expect("adds the directory");
            conn.execute(
                "UPDATE root SET edition_key = ?2, default_kind = ?3, default_language = ?2
                  WHERE id = ?1",
                rusqlite::params![root.id, key, kind],
            )
            .expect("labels it");
            roots.insert(name, root.id);
        }
        for root in roots.values() {
            let root = scan::roots(&conn)
                .expect("lists the directories")
                .into_iter()
                .find(|r| r.id == *root)
                .expect("the directory added");
            scan::scan_root(&conn, &root).expect("scans it");
        }
        derive::derive(&conn).expect("derives each file a work of its own");
        for (name, _, file, prints) in files {
            let recorded: Option<String> = conn
                .query_row(
                    "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
                    rusqlite::params![roots[name], file],
                    |r| r.get(0),
                )
                .unwrap_or_else(|e| panic!("{file}'s digest: {e}"));
            let digest = recorded.unwrap_or_else(|| digest_recorded(&conn, roots[name], file));
            plant_prints(&conn, &digest, prints);
            digests.insert((*file).to_owned(), digest);
        }
    }
    (library, digests)
}

/// The digest of the file at `rel_path` under directory `root`, taken and
/// recorded on its entry as the fingerprint pass takes and records one.
pub(super) fn digest_recorded(conn: &Connection, root: i64, rel_path: &str) -> String {
    let unit = fingerprints::due(conn, fingerprint::VERSION, None)
        .expect("lists the files due a read")
        .into_iter()
        .find(|unit| unit.root_id == root && unit.rel_path == rel_path)
        .unwrap_or_else(|| panic!("{rel_path} is due a read"));
    let digest = taiyaku_read::member_digest(&unit.path)
        .unwrap_or_else(|why| panic!("hashes {rel_path}: {why}"));
    assert!(
        fingerprints::record_digest(conn, &unit, &digest).expect("records the digest"),
        "{rel_path}'s digest is recorded"
    );
    digest
}

/// `pages` with the bits of `mask` flipped in each, as another scan of the
/// same art differs: as many bits from them as `mask` sets.
pub(super) fn nudged(pages: &[PageHash], mask: u64) -> Vec<PageHash> {
    let flip = |PageHash(mut words): PageHash| {
        words[0] ^= mask;
        PageHash(words)
    };
    pages.iter().copied().map(flip).collect()
}

const RAW_V01: &str = "Oshinoko/Oshinoko v01.cbz";
const RAW_V01_02: &str = "Oshinoko/Oshinoko v01-02.cbz";
const RAW_V01_03: &str = "Oshinoko/Oshinoko v01-03.cbz";
const EN_V01: &str = "Oshi/Oshi v01.cbz";
const EN_V01_03: &str = "Oshi/Oshi v01-03.cbz";

/// A raw volume 1 beside two raw range books holding its pages, volumes 1 to
/// 2 and 1 to 3, and its English translation and the English copy of the
/// range of three. The raw holds volume 1's art 1 bit from the range books'
/// and the English 4 bits from them, so each raw page is nearest a range
/// book's and each English page is nearer a range book's than the raw's: a
/// range book would take every vote either volume casts for the other. The
/// English range book holds the raw one's pages 4 bits off.
fn a_raw_volume_beside_range_books(fixture: &Fixture) -> (Arc<Library>, BTreeMap<String, String>) {
    a_raw_volume_beside_range_books_as(fixture, RAW_V01, RAW_V01_03)
}

/// [`a_raw_volume_beside_range_books`] with the raw volume shelved at
/// `raw_v01` and the raw range book of three at `raw_v01_03`.
fn a_raw_volume_beside_range_books_as(
    fixture: &Fixture,
    raw_v01: &str,
    raw_v01_03: &str,
) -> (Arc<Library>, BTreeMap<String, String>) {
    let volume = pool(10_000);
    let (second, third) = (pool(11_000), pool(12_000));
    let ordinary = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    let joined = |parts: &[&[PageHash]]| parts.concat();
    let raw_range = joined(&[&volume, &second, &third]);
    scanned_with_prints(
        fixture,
        &[
            (
                "Raw",
                ("ja", "raw"),
                raw_v01,
                ordinary(nudged(&volume, 1 << 63)),
            ),
            (
                "Raw",
                ("ja", "raw"),
                RAW_V01_02,
                ordinary(joined(&[&volume, &second[..20]])),
            ),
            (
                "Raw",
                ("ja", "raw"),
                raw_v01_03,
                ordinary(raw_range.clone()),
            ),
            (
                "Volumes",
                ("en", "official"),
                EN_V01,
                ordinary(nudged(&volume, 0b1111)),
            ),
            (
                "Volumes",
                ("en", "official"),
                EN_V01_03,
                ordinary(nudged(&raw_range, 0b1111)),
            ),
        ],
    )
}

/// Each work by slug, with its volume and range end, and each of its editions
/// by key with the two files of the pair that joined it, in order, its members
/// and its spares, every file named by its path in
/// [`a_raw_volume_beside_range_books`].
fn the_library(conn: &Connection, paths: &BTreeMap<String, String>) -> Vec<String> {
    let mut stmt = conn
        .prepare(
            "SELECT w.slug, w.volume, w.volume_end, e.key,
                    (SELECT cm.sha_a || ' ' || cm.sha_b FROM content_match cm
                      WHERE cm.id = e.joined_by),
                    (SELECT group_concat(m.sha256, ' ') FROM
                       (SELECT sha256 FROM member WHERE edition_id = e.id ORDER BY ordinal) m),
                    (SELECT group_concat(s.sha256, ' ') FROM
                       (SELECT sha256 FROM spare WHERE edition_id = e.id ORDER BY ordinal) s)
               FROM work w LEFT JOIN edition e ON e.work_id = w.id
              ORDER BY w.slug, e.key",
        )
        .expect("prepares the library's read");
    stmt.query_map([], |r| {
        let listed = |at: usize| -> rusqlite::Result<Vec<String>> {
            let digests: Option<String> = r.get(at)?;
            Ok(digests.map_or(Vec::new(), |all| {
                all.split(' ').map(|d| path_of(paths, d)).collect()
            }))
        };
        let named = |at: usize| listed(at).map(|files| files.join(" + "));
        // A pair's two files go by digest, which says nothing of the files.
        let pair = listed(4).map(|mut files| {
            files.sort();
            files.join(" + ")
        })?;
        Ok(format!(
            "{} {:?}-{:?} {:?}: joined by [{}], members [{}], spares [{}]",
            r.get::<_, String>(0)?,
            r.get::<_, Option<f64>>(1)?,
            r.get::<_, Option<f64>>(2)?,
            r.get::<_, Option<String>>(3)?,
            pair,
            named(5)?,
            named(6)?,
        ))
    })
    .and_then(Iterator::collect)
    .expect("reads the library")
}

/// The path [`scanned_with_prints`] shelved `digest` at.
fn path_of(paths: &BTreeMap<String, String>, digest: &str) -> String {
    (paths.iter())
        .find(|(_, d)| *d == digest)
        .map_or_else(|| digest.to_owned(), |(path, _)| path.clone())
}

/// Each pair of paths in `pairs`, the two in order, the pairs in order.
fn by_path<'a>(
    paths: &BTreeMap<String, String>,
    pairs: impl IntoIterator<Item = &'a (String, String)>,
) -> Vec<[String; 2]> {
    let mut named: Vec<[String; 2]> = (pairs.into_iter())
        .map(|(a, b)| {
            let mut both = [path_of(paths, a), path_of(paths, b)];
            both.sort();
            both
        })
        .collect();
    named.sort();
    named
}

/// The two pairs the pass finds in [`a_raw_volume_beside_range_books`], each
/// a file and its translation, in [`by_path`]'s order.
fn the_two_partners() -> Vec<[String; 2]> {
    [[EN_V01_03, RAW_V01_03], [EN_V01, RAW_V01]]
        .map(|pair| pair.map(str::to_owned))
        .to_vec()
}

/// What [`the_library`] reads once the pass's derive has joined each raw to
/// its English work: the raw range of two stands alone, and the raw volume's
/// and the raw range of three's own works, which held no rows, are gone.
fn each_raw_joined_to_its_english_work() -> Vec<String> {
    [
        r#"oshi-v01 Some(1.0)-None Some("en"): joined by [], members [Oshi/Oshi v01.cbz], spares []"#,
        r#"oshi-v01 Some(1.0)-None Some("ja"): joined by [Oshi/Oshi v01.cbz + Oshinoko/Oshinoko v01.cbz], members [Oshinoko/Oshinoko v01.cbz], spares []"#,
        r#"oshi-v01-03 Some(1.0)-Some(3.0) Some("en"): joined by [], members [Oshi/Oshi v01-03.cbz], spares []"#,
        r#"oshi-v01-03 Some(1.0)-Some(3.0) Some("ja"): joined by [Oshi/Oshi v01-03.cbz + Oshinoko/Oshinoko v01-03.cbz], members [Oshinoko/Oshinoko v01-03.cbz], spares []"#,
        r#"oshinoko-v01-02 Some(1.0)-Some(2.0) Some("ja"): joined by [], members [Oshinoko/Oshinoko v01-02.cbz], spares []"#,
    ]
    .map(str::to_owned)
    .to_vec()
}

/// [`a_raw_volume_beside_range_books`]: the pass scores the raw against its
/// translation and the raw range book against its English copy, and nothing
/// else, since a file is offered only files of its own shape: no range book
/// is scored against a single volume, nor against the other range. Both pairs
/// reach the bar, and the pass's derive joins each raw to its English work; a
/// second derive writes nothing.
#[test]
fn a_raw_volume_beside_range_books_of_its_pages_pairs_with_its_partner() {
    let fixture = Fixture::new("match-pass-range-books");
    let (library, paths) = a_raw_volume_beside_range_books(&fixture);
    let scored_pairs = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert_eq!(
        by_path(&paths, &scored_pairs),
        the_two_partners(),
        "the pairs scored: each file and its translation alone"
    );
    let pairs = stored(&library);
    assert_eq!(
        by_path(&paths, pairs.keys()),
        the_two_partners(),
        "the pairs stored"
    );
    for (key, pair) in &pairs {
        assert_eq!(pair.v, 1.0, "{:?} pairs every page", by_path(&paths, [key]));
    }
    let mut every: Vec<String> = paths.values().cloned().collect();
    every.sort();
    let marked: Vec<String> = lookups(&library).into_iter().map(|(d, ..)| d).collect();
    assert_eq!(marked, every, "every file is looked up");
    let conn = library.conn();
    assert_eq!(
        the_library(&conn, &paths),
        each_raw_joined_to_its_english_work(),
        "each work, edition, member and spare"
    );
    let before = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        conn.total_changes(),
        before,
        "a second derive writes nothing"
    );
}

/// A store from before copies may hold a pair between a range book and a
/// single volume, scored when the range book was read as its first volume:
/// here the raw range of two against the English volume, 40 of 60 pages
/// (V 0.67), with the range book marked looked up. A pair stored under the
/// current versions is not scored again, so the pass keeps it as it was,
/// stores beside it the two pairs a new store's pass stores, and its derive,
/// which joins nothing under the bar, leaves the library a new store derives.
#[test]
fn a_range_book_and_volume_pair_from_before_copies_is_kept_and_joins_nothing() {
    let new = Fixture::new("match-pass-range-books-new");
    let (new_library, new_paths) = a_raw_volume_beside_range_books(&new);
    let new_state = test_support::with_a_match_pass(Arc::clone(&new_library), &new, polling());
    kicked(&new_state);

    let fixture = Fixture::new("match-pass-range-books-old");
    let (library, paths) = a_raw_volume_beside_range_books(&fixture);
    {
        let conn = library.conn();
        let prints = |path: &str| -> (String, Vec<PagePrint>) {
            let digest = paths[path].clone();
            let blob: Vec<u8> = conn
                .query_row(
                    "SELECT prints FROM fingerprint WHERE sha256 = ?1",
                    [&digest],
                    |r| r.get(0),
                )
                .expect("the file's prints");
            let pages = fingerprint::decode(&blob).expect("decodes");
            (
                digest,
                pages.into_iter().map(|p| p.expect("a print")).collect(),
            )
        };
        let (range, range_pages) = prints(RAW_V01_02);
        let (english, english_pages) = prints(EN_V01);
        let slots = |pages: &[PagePrint]| volume_match::slots(pages, Direction::RightToLeft);
        let (x, y) = (slots(&range_pages), slots(&english_pages));
        let s = volume_match::score((&range, &x), (&english, &y));
        let ((a, a_at, a_pages), (b, b_at, b_pages)) = if s.swapped {
            ((&english, &y, &english_pages), (&range, &x, &range_pages))
        } else {
            ((&range, &x, &range_pages), (&english, &y, &english_pages))
        };
        let pair = NewPair {
            sha_a: a.clone(),
            sha_b: b.clone(),
            v: s.v,
            long_paired: s.long_paired,
            a_slots: s.a_slots,
            b_slots: s.b_slots,
            a_pages: count(a_pages),
            b_pages: count(b_pages),
            floor: s.floor,
            runs: volume_match::page_runs(
                &s.runs,
                (&a_at.table, count(a_pages)),
                (&b_at.table, count(b_pages)),
            ),
        };
        assert!(
            (FLOOR..BAR).contains(&pair.v),
            "the fixture: the old pair is stored and under the bar: {}",
            pair.v
        );
        matches::store(&conn, &[pair], &range, fingerprint::VERSION, SCORER_VERSION)
            .expect("stores the old pair");
    };
    let (old_key, old) = (stored(&library).into_iter().next()).expect("the old pair");
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let pairs = stored(&library);
    assert_eq!(
        pairs.get(&old_key),
        Some(&old),
        "the old pair is kept as it was"
    );
    let mut expected = the_two_partners();
    expected.extend(by_path(&paths, [&old_key]));
    expected.sort();
    assert_eq!(
        by_path(&paths, pairs.keys()),
        expected,
        "the pairs stored: the old one and a new store's two"
    );
    assert_eq!(
        by_path(&new_paths, stored(&new_library).keys()),
        the_two_partners(),
        "the new store's pairs"
    );
    let conn = library.conn();
    let library_rows = the_library(&conn, &paths);
    assert_eq!(
        library_rows,
        the_library(&new_library.conn(), &new_paths),
        "the library a new store derives"
    );
    assert_eq!(
        library_rows,
        each_raw_joined_to_its_english_work(),
        "each work, edition, member and spare"
    );
    let before = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        conn.total_changes(),
        before,
        "a second derive writes nothing"
    );
}

/// O587: the pass's derive moves `ended` only once the registry holds what it
/// wrote, so a page that reads again then is served the English volume's work
/// with the raw joined to it. No refresher runs here, so the derive's own
/// refresh is the only one that can serve the join; the watcher reads the
/// registry as soon as `ended` moves, so a refresh that comes before it is
/// always in what the watcher reads.
#[test]
fn the_pass_derive_moves_ended_once_the_registry_holds_the_join() {
    let fixture = Fixture::new("match-pass-refreshes");
    let (library, en, _) = an_english_volume_and_its_raw(&fixture);
    let host: String = {
        let conn = library.conn();
        let id = holders(&conn, &en)[0];
        conn.query_row("SELECT slug FROM work WHERE id = ?1", [id], |r| r.get(0))
            .expect("the English volume's slug")
    };
    let state = Arc::new(ServeState {
        library: Arc::clone(&library),
        works: crate::Works::library(&library).expect("projects the works"),
        matches: Arc::new(Pass::with(polling())),
        ..test_support::state(&fixture)
    });
    assert_eq!(
        served_editions(&state, &host),
        ["en"],
        "the fixture: the registry holds the English volume alone"
    );
    let before = ended(&state);
    let (watching, watched) = (Arc::clone(&state), host.clone());
    let served = std::thread::spawn(move || {
        let deadline = std::time::Instant::now() + SETTLE;
        loop {
            if ended(&watching) != before {
                return served_editions(&watching, &watched);
            }
            assert!(
                std::time::Instant::now() < deadline,
                "the pass's derive never moved `ended`"
            );
            std::hint::spin_loop();
        }
    });

    kicked(&state);

    assert_eq!(
        served.join().expect("the watcher ends"),
        ["en", "ja"],
        "a page that read again as the derive moved `ended` was served the work without the raw"
    );
}

/// O631: a derive that panics once its works are written still has the
/// registry read them before it moves `ended`, once, as a derive that returns
/// does, so a page that reads again then is served the join. The hook panics
/// with the job lock and the lease held, as a panic inside the library's
/// derive would, and counts its call only while the lease reads held. No
/// refresher runs here, so the derive's own refresh alone can serve the join;
/// the watcher stops once the pass has ended, so a pass that never moves
/// `ended` fails at once.
#[test]
fn a_pass_derive_that_panics_moves_ended_once_the_registry_holds_its_writes() {
    let panics = Arc::new(AtomicUsize::new(0));
    let fixture = Fixture::new("match-pass-derive-panics");
    let (library, en, ja) = an_english_volume_and_its_raw(&fixture);
    let host: String = {
        let conn = library.conn();
        let id = holders(&conn, &en)[0];
        conn.query_row("SELECT slug FROM work WHERE id = ?1", [id], |r| r.get(0))
            .expect("the English volume's slug")
    };
    let settings = PassSettings {
        while_deriving: Some(Arc::new({
            let (panics, library) = (Arc::clone(&panics), Arc::clone(&library));
            move || {
                if library.derive_running() {
                    panics.fetch_add(1, Ordering::SeqCst);
                }
                panic!("a derive bug");
            }
        })),
        ..polling()
    };
    let state = Arc::new(ServeState {
        library: Arc::clone(&library),
        works: crate::Works::library(&library).expect("projects the works"),
        matches: Arc::new(Pass::with(settings)),
        ..test_support::state(&fixture)
    });
    assert_eq!(
        served_editions(&state, &host),
        ["en"],
        "the fixture: the registry holds the English volume alone"
    );
    let before = ended(&state);

    kick(&state);
    let (watching, watched) = (Arc::clone(&state), host.clone());
    let served = std::thread::spawn(move || {
        loop {
            // Read before `ended`: a pass seen ended has moved it by then, if
            // it ever does.
            let settled = watching.matches.settle(Duration::ZERO);
            if ended(&watching) != before {
                return Some(served_editions(&watching, &watched));
            }
            if settled {
                return None;
            }
            std::thread::yield_now();
        }
    });
    assert!(state.matches.settle(SETTLE), "the pass ends");

    assert_eq!(
        panics.load(Ordering::SeqCst),
        1,
        "the derive panicked, once, with the lease held"
    );
    assert_eq!(
        ended(&state),
        before + 1,
        "the derive that panicked moved `ended` once"
    );
    {
        let conn = library.conn();
        assert_eq!(
            holders(&conn, &ja),
            holders(&conn, &en),
            "the fixture: the derive joined the raw before it panicked"
        );
    }
    assert_eq!(
        served.join().expect("the watcher ends"),
        Some(vec!["en".to_owned(), "ja".to_owned()]),
        "a page that read again as the derive that panicked moved `ended` is served the work \
         with the raw joined to it"
    );
}

/// O631: a pass whose derive panics says its line once, naming the panic, as
/// a pass whose derive returns says what it derived.
#[test]
fn a_pass_derive_that_panics_says_so_in_the_pass_line() {
    let lines = Arc::new(Mutex::new(Vec::new()));
    let fixture = Fixture::new("match-pass-derive-panics-said");
    let (library, _, _) = an_english_volume_and_its_raw(&fixture);
    let settings = PassSettings {
        while_deriving: Some(Arc::new(|| panic!("a derive bug"))),
        after_line: Some(Arc::new({
            let lines = Arc::clone(&lines);
            move |line: &str| locked(&lines).push(line.to_owned())
        })),
        ..polling()
    };
    let state = test_support::with_a_match_pass(library, &fixture, settings);

    kicked(&state);

    assert_eq!(
        *locked(&lines),
        ["stored 1 pair at the bar, then the derive panicked: a derive bug"],
        "the pass said its line once, naming the panic"
    );
}

/// The keys of the editions `state`'s registry serves for `slug`, none where
/// it holds no such work.
fn served_editions(state: &ServeState, slug: &str) -> Vec<String> {
    state
        .works
        .get(slug)
        .map(|work| work.sidecar().editions.keys().cloned().collect())
        .unwrap_or_default()
}

/// The line the pass says after its derive names each count of the report
/// it reads, the files joined by content among them, each distinct so one
/// read in another's place shows; and, where the derive panicked, that it
/// did and what it said, or that it said nothing readable (O630, O631).
#[test]
fn the_derive_line_counts_the_files_joined_by_content() {
    let report = derive::DeriveReport {
        series: 2,
        works: 3,
        editions: 4,
        members: 5,
        joined: 1,
        ..derive::DeriveReport::default()
    };
    let more = derive::DeriveReport {
        joined: 6,
        ..report.clone()
    };

    assert_eq!(
        [
            derived_line(Stored::AtTheBar(1), &Ok(Ok(report))),
            derived_line(Stored::AtTheBar(7), &Ok(Ok(more))),
            derived_line(
                Stored::AtTheBar(1),
                &Ok(Err("the store refused".to_owned()))
            ),
            derived_line(Stored::AtTheBar(1), &Err(Box::new("a derive bug"))),
            derived_line(Stored::AtTheBar(2), &Err(Box::new(7_u8))),
        ],
        [
            "stored 1 pair at the bar, then derived 2 series, 3 works, 4 editions and 5 members; \
             1 file joined by content",
            "stored 7 pairs at the bar, then derived 2 series, 3 works, 4 editions and 5 members; \
             6 files joined by content",
            "stored 1 pair at the bar, then the derive failed: the store refused",
            "stored 1 pair at the bar, then the derive panicked: a derive bug",
            "stored 2 pairs at the bar, then the derive panicked: its payload names no message",
        ]
    );
}

/// [`Stored::Placing`] with `anchoring` pairs that place a chapter and
/// `linking` that link copies of one.
fn placing(anchoring: usize, linking: usize) -> Stored {
    Stored::Placing { anchoring, linking }
}

/// The line after a chapter derive names the chapter pairs that started it
/// and the chapters standing placed by their pages, the report's own count,
/// each count distinct so one read in another's place shows; a derive that
/// failed or panicked names the same pairs.
#[test]
fn the_chapter_derive_line_counts_the_chapters_placed_by_their_pages() {
    let report = derive::DeriveReport {
        series: 2,
        works: 3,
        editions: 4,
        members: 5,
        joined: 6,
        chapters_by_pages: 1,
        ..derive::DeriveReport::default()
    };
    let more = derive::DeriveReport {
        chapters_by_pages: 8,
        ..report.clone()
    };

    assert_eq!(
        [
            derived_line(placing(1, 0), &Ok(Ok(report))),
            derived_line(placing(7, 0), &Ok(Ok(more))),
            derived_line(placing(1, 0), &Ok(Err("the store refused".to_owned()))),
            derived_line(placing(2, 0), &Err(Box::new("a derive bug"))),
        ],
        [
            "stored 1 chapter pair that places a chapter in a volume, then derived 2 series, 3 \
             works, 4 editions and 5 members; 1 chapter placed by its pages",
            "stored 7 chapter pairs that place a chapter in a volume, then derived 2 series, 3 \
             works, 4 editions and 5 members; 8 chapters placed by their pages",
            "stored 1 chapter pair that places a chapter in a volume, then the derive failed: the \
             store refused",
            "stored 2 chapter pairs that place a chapter in a volume, then the derive panicked: a \
             derive bug",
        ]
    );
}

/// What a chapter derive's line begins with names the pairs that place a
/// chapter and the pairs that link copies of one apart, and a kind the listing
/// stored none of not at all; each count agrees with its own verb.
#[test]
fn the_chapter_derive_line_names_the_copy_pairs_apart() {
    assert_eq!(
        [
            placing(0, 1),
            placing(0, 5),
            placing(1, 1),
            placing(1, 4),
            placing(3, 1),
            placing(3, 2),
        ]
        .map(Stored::said),
        [
            "stored 1 chapter pair that links copies of a chapter",
            "stored 5 chapter pairs that link copies of a chapter",
            "stored 1 chapter pair that places a chapter in a volume and 1 that links copies of a \
             chapter",
            "stored 1 chapter pair that places a chapter in a volume and 4 that link copies of a \
             chapter",
            "stored 3 chapter pairs that place a chapter in a volume and 1 that links copies of a \
             chapter",
            "stored 3 chapter pairs that place a chapter in a volume and 2 that link copies of a \
             chapter",
        ]
    );
}

/// Where no thread runs the pass's derive, the line it says ends with when
/// its pairs take, each kind its own words: [`derive_aside`] writes it to
/// stderr, which no test reads.
#[test]
fn the_no_deriver_line_ends_with_when_each_kind_of_pair_takes() {
    assert_eq!(
        [Stored::AtTheBar(1).waiting(), placing(1, 0).waiting()],
        [
            "they join at the next derive",
            "the placement waits for the next derive",
        ]
    );
}

/// A and C pair at 0.7, which is stored and under the bar, and D pairs with
/// neither: a pair stored is not enough for a derive, so the missing document
/// stays missing.
#[test]
fn a_pass_that_stored_only_pairs_under_the_bar_derives_nothing() {
    let fixture = Fixture::new("match-pass-under-the-bar");
    let [a, _, c, d] = four();
    let files = [a, c, d];
    let (library, address) = planted_beside_a_document_gap(&fixture, &files);
    let derives = Arc::default();
    let settings = PassSettings {
        after_derive: Some(counting(&derives)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let before = ended(&state);

    kicked(&state);

    let stored_v: Vec<f64> = stored(&library).values().map(|pair| pair.v).collect();
    assert_eq!(
        stored_v,
        [0.7],
        "the fixture: A and C alone are stored, under the bar"
    );
    assert_eq!(derives.load(Ordering::SeqCst), 0, "no derive");
    assert_eq!(documented_title(&address), None, "the document stays gone");
    assert_eq!(ended(&state), before, "`ended` stays put");
    assert_eq!(lookups(&library), every_lookup(&files), "each marked");
}

/// The derive holds the job lock and the lease that a pressed scan, a save and
/// a CLI derive wait for, so it runs at the server's own priority while the
/// pass's lookups run lowered.
#[test]
fn the_pass_derive_runs_at_the_servers_priority() {
    // `thread_is_lowered` reads a thread against the main thread, and nothing
    // goes below niceness 19, so a process started there (`scripts/mutants.sh`
    // starts one) has no lowered thread to find.
    let main = std::fs::read_to_string("/proc/self/stat").expect("the process's stat");
    let niceness = (main.rsplit_once(')')).and_then(|(_, rest)| rest.split_whitespace().nth(16));
    if niceness == Some("19") {
        eprintln!(
            "NOT MEASURED: the_pass_derive_runs_at_the_servers_priority (already at niceness 19)"
        );
        return;
    }
    let fixture = Fixture::new("match-pass-derive-priority");
    let files = four();
    let library = planted(&files);
    let lowered: Arc<Mutex<Vec<(&'static str, bool)>>> = Arc::default();
    let noting = |at: &'static str| {
        let lowered = Arc::clone(&lowered);
        move || {
            lowered
                .lock()
                .expect("the readings")
                .push((at, priority::thread_is_lowered()));
        }
    };
    let (looking, deriving) = (noting("lookup"), noting("derive"));
    let settings = PassSettings {
        workers: 1,
        after_lookup: Some(Arc::new(move |_: &str| looking())),
        after_derive: Some(Arc::new(deriving)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let readings = lowered.lock().expect("the readings").clone();
    let lookups: Vec<bool> = (readings.iter())
        .filter(|(at, _)| *at == "lookup")
        .map(|(_, lowered)| *lowered)
        .collect();
    assert_eq!(
        lookups, [true; 4],
        "the fixture: each lookup runs lowered: {readings:?}"
    );
    let derives: Vec<bool> = (readings.iter())
        .filter(|(at, _)| *at == "derive")
        .map(|(_, lowered)| *lowered)
        .collect();
    assert_eq!(derives, [false], "one derive, not lowered: {readings:?}");
}

/// A pass over `four`, on one worker, whose last lookup takes the job lock as
/// it is stored, so the derive A and B call for finds it held.
struct HeldAtTheDerive {
    _fixture: Fixture,
    state: Arc<ServeState>,
    derives: Arc<AtomicUsize>,
    held: Arc<Mutex<Option<test_support::HeldJob>>>,
}

impl HeldAtTheDerive {
    /// Kicked, and returned once the lock is taken.
    fn kicked(tag: &str) -> Self {
        let fixture = Fixture::new(tag);
        let files = four();
        let library = planted(&files);
        let derives = Arc::default();
        let held: Arc<Mutex<Option<test_support::HeldJob>>> = Arc::default();
        let served: Arc<OnceLock<Weak<ServeState>>> = Arc::default();
        let (took, taken) = mpsc::channel::<()>();
        let taking = {
            let (held, served) = (Arc::clone(&held), Arc::clone(&served));
            let looked = AtomicUsize::new(0);
            let last = files.len();
            move |_: &str| {
                if looked.fetch_add(1, Ordering::SeqCst) + 1 == last
                    && let Some(state) = served.get().and_then(Weak::upgrade)
                {
                    *held.lock().expect("the held lock") =
                        Some(test_support::holding_the_job(&state));
                    let _ = took.send(());
                }
            }
        };
        let settings = PassSettings {
            workers: 1,
            after_lookup: Some(Arc::new(taking)),
            after_derive: Some(counting(&derives)),
            ..polling()
        };
        let state = test_support::with_a_match_pass(library, &fixture, settings);
        assert!(served.set(Arc::downgrade(&state)).is_ok(), "set once");
        kick(&state);
        taken
            .recv_timeout(SETTLE)
            .expect("the last lookup takes the lock");
        Self {
            _fixture: fixture,
            state,
            derives,
            held,
        }
    }

    fn derives(&self) -> usize {
        self.derives.load(Ordering::SeqCst)
    }

    fn let_go(&self) {
        drop(self.held.lock().expect("the held lock").take());
    }
}

/// The pass's derive writes the whole store, as a scan's does, so it waits
/// for the job lock as a scan does: none while the lock is held, one once it
/// is let go.
#[test]
fn the_pass_derive_waits_for_the_job_lock() {
    let pass = HeldAtTheDerive::kicked("match-pass-derive-waits");
    std::thread::sleep(POLL * 4);

    let waiting = (pass.derives(), pass.state.matches.settle(Duration::ZERO));
    pass.let_go();
    assert!(pass.state.matches.settle(SETTLE), "the pass ends");

    assert_eq!(
        waiting,
        (0, false),
        "(derives, ended) while the lock is held"
    );
    assert_eq!(pass.derives(), 1, "one derive once it is let go");
}

/// A cancel while the derive waits for the job lock ends the job there, with
/// no derive: the pairs stay stored for the next derive to read.
#[test]
fn a_cancel_while_the_pass_derive_waits_ends_the_job_with_no_derive() {
    let pass = HeldAtTheDerive::kicked("match-pass-derive-cancelled");
    let job = pass.state.matches.job().expect("the pass shows a job");
    let before = ended(&pass.state);

    pass.state.matches.cancel(&job);
    let settled = pass.state.matches.settle(SETTLE);
    pass.let_go();

    assert!(settled, "the pass ends with the lock still held");
    assert_eq!(
        job.ended(),
        Some(JobEnded::Cancelled(Step::Matching)),
        "how the job ended"
    );
    assert_eq!(pass.derives(), 0, "no derive");
    assert_eq!(ended(&pass.state), before, "`ended` stays put");
}

/// A pass's debug line says whether it is live: an inert one starts nothing.
#[test]
fn a_pass_says_in_its_debug_line_whether_it_is_live() {
    assert_eq!(format!("{:?}", Pass::default()), "Pass { live: false, .. }");
    assert_eq!(format!("{:?}", Pass::live()), "Pass { live: true, .. }");
}

const COPY_V01: &str = "Foo/Foo v01.cbz";
const COPY_V01B: &str = "Foo/Foo v01b.cbz";

/// Two raw copies of one volume in one directory, `v01b` holding `v01`'s art
/// one bit off: `v01` is shown, first by name, and `v01b` is its spare.
/// Answers the store and the two digests, `v01`'s first.
fn two_copies_of_a_volume(fixture: &Fixture) -> (Arc<Library>, String, String) {
    let art = pool(20_000);
    let ordinary = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    let (library, paths) = scanned_with_prints(
        fixture,
        &[
            ("Raw", ("ja", "raw"), COPY_V01, ordinary(art.clone())),
            ("Raw", ("ja", "raw"), COPY_V01B, ordinary(nudged(&art, 1))),
        ],
    );
    let (shown, spare) = (paths[COPY_V01].clone(), paths[COPY_V01B].clone());
    (library, shown, spare)
}

/// Each edition's key with its member's digest, then each spare's digest.
fn members_and_spares(library: &Library) -> (Vec<(String, String)>, Vec<String>) {
    let conn = library.conn();
    let members = conn
        .prepare(
            "SELECT e.key, m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
              ORDER BY e.key",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the members");
    let spares = conn
        .prepare("SELECT sha256 FROM spare ORDER BY sha256")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the spares");
    (members, spares)
}

/// Each digest marked looked up, in digest order.
fn marked(library: &Library) -> Vec<String> {
    lookups(library).into_iter().map(|(d, ..)| d).collect()
}

/// `digests` in digest order, as [`marked`] answers them.
fn in_order(digests: [&str; 2]) -> Vec<String> {
    let mut digests: Vec<String> = digests.into_iter().map(str::to_owned).collect();
    digests.sort();
    digests
}

/// Each stored pair's two digests.
fn paired(library: &Library) -> Vec<(String, String)> {
    stored(library).into_keys().collect()
}

/// Pick `picked` over `other` and derive, as the pick's route does.
fn picked_over(library: &Library, picked: &str, other: &str) {
    let conn = library.conn();
    taiyaku_library::copies::put_pick(&conn, picked, None, &[other.to_owned()])
        .expect("picks the copy");
    derive::derive(&conn).expect("derives the pick");
}

/// Switch `Manga`'s each-copy-an-edition on and derive, as the PATCH does.
fn each_copy_made_an_edition(library: &Library) {
    let conn = library.conn();
    let id: i64 = conn
        .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
            r.get(0)
        })
        .expect("the library");
    taiyaku_library::libraries::set_each_copy_an_edition(&conn, id, true)
        .unwrap_or_else(|_| panic!("switches each copy an edition on"));
    derive::derive(&conn).expect("derives each copy an edition");
}

pub(super) fn pair_of(a: &str, b: &str) -> (String, String) {
    if a < b {
        (a.to_owned(), b.to_owned())
    } else {
        (b.to_owned(), a.to_owned())
    }
}

/// The rows the store's one connection has changed since it opened: an
/// in-memory store hands the pass that connection, so the pass's writes count.
pub(super) fn changes(library: &Library) -> u64 {
    library.conn().total_changes()
}

/// A derive of `library` as it stands writes nothing.
pub(super) fn a_second_derive_writes_nothing(library: &Library) {
    let conn = library.conn();
    let before = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        conn.total_changes(),
        before,
        "a second derive writes nothing"
    );
}

/// The control of the two tests below: with no pick before the switch, the
/// spare holds no mark, is first looked up as `ja-2` beside the shown copy,
/// and the two are paired.
#[test]
fn copies_made_editions_with_no_pick_before_are_paired() {
    let fixture = Fixture::new("match-pass-copies-control");
    let (library, v01, v01b) = two_copies_of_a_volume(&fixture);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);
    assert_eq!(
        members_and_spares(&library),
        (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
        "the fixture: v01 shown, v01b its spare"
    );
    assert_eq!(marked(&library), [v01.as_str()], "only the shown copy");
    assert_eq!(paired(&library), [], "a spare is offered to no file");

    each_copy_made_an_edition(&library);
    kicked(&state);

    assert_eq!(
        members_and_spares(&library),
        (
            vec![
                ("ja".to_owned(), v01.clone()),
                ("ja-2".to_owned(), v01b.clone())
            ],
            vec![]
        ),
        "each copy an edition"
    );
    assert_eq!(marked(&library), in_order([&v01, &v01b]), "both looked up");
    assert_eq!(paired(&library), [pair_of(&v01, &v01b)], "and paired");
    a_second_derive_writes_nothing(&library);
}

/// A pick of the spare and a pass look the picked copy up while the other is
/// a spare, which takes no part. Had the first copy kept its mark, each
/// would hold one from a pass the other was not in, neither would be due once
/// the undo and the switch have both take part, and the pair the control
/// stores would never be scored. The pass forgets the spare's mark, so it is
/// due when it comes back, and its lookup finds the other.
#[test]
fn copies_each_looked_up_while_the_other_was_a_spare_are_paired_once_both_take_part() {
    let fixture = Fixture::new("match-pass-copies-pick-undo");
    let (library, v01, v01b) = two_copies_of_a_volume(&fixture);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);
    assert_eq!(marked(&library), [v01.as_str()], "only the shown copy");

    picked_over(&library, &v01b, &v01);
    assert_eq!(
        members_and_spares(&library),
        (vec![("ja".to_owned(), v01b.clone())], vec![v01.clone()]),
        "the pick shows v01b and v01 is its spare"
    );
    kicked(&state);
    assert_eq!(
        marked(&library),
        [v01b.as_str()],
        "the picked copy is looked up, and v01's mark is forgotten while it is a spare"
    );
    assert_eq!(paired(&library), [], "v01 was not offered to it");

    {
        let conn = library.conn();
        assert!(taiyaku_library::copies::drop_pick(&conn, &v01b).expect("drops the pick"));
        derive::derive(&conn).expect("derives the undo");
    }
    each_copy_made_an_edition(&library);
    kicked(&state);

    assert_eq!(
        members_and_spares(&library),
        (
            vec![
                ("ja".to_owned(), v01.clone()),
                ("ja-2".to_owned(), v01b.clone())
            ],
            vec![]
        ),
        "the same editions as the control"
    );
    assert_eq!(marked(&library), in_order([&v01, &v01b]), "both looked up");
    assert_eq!(
        paired(&library),
        [pair_of(&v01, &v01b)],
        "paired, as with no pick before the switch"
    );
    a_second_derive_writes_nothing(&library);
}

/// The shorter sequence: the pick, a pass and the switch, with no undo. The
/// picked v01b keeps `ja` and v01, a spare through the pass that looked v01b
/// up, takes `ja-2` with no mark, so it is due and finds v01b.
#[test]
fn a_pick_a_pass_and_the_switch_leave_the_copies_paired() {
    let fixture = Fixture::new("match-pass-copies-pick-switch");
    let (library, v01, v01b) = two_copies_of_a_volume(&fixture);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);
    picked_over(&library, &v01b, &v01);
    kicked(&state);
    assert_eq!(
        marked(&library),
        [v01b.as_str()],
        "v01, a spare, holds no mark"
    );
    each_copy_made_an_edition(&library);
    kicked(&state);

    assert_eq!(
        members_and_spares(&library),
        (
            vec![
                ("ja".to_owned(), v01b.clone()),
                ("ja-2".to_owned(), v01.clone())
            ],
            vec![]
        ),
        "the picked copy keeps the key"
    );
    assert_eq!(marked(&library), in_order([&v01, &v01b]), "both looked up");
    assert_eq!(paired(&library), [pair_of(&v01, &v01b)], "and paired");
    a_second_derive_writes_nothing(&library);
}

/// The same shape with no copy in it: A and B of [`four`], which pair at
/// V 0.95 when a pass finds both, are each looked up while the other's work
/// has no volume, so takes no part. Each absence costs the absent file its
/// mark, so once both take part the one that came back is due and finds the
/// other.
#[test]
fn two_volumes_each_looked_up_while_the_other_took_no_part_are_paired_once_both_do() {
    let fixture = Fixture::new("match-pass-apart-then-together");
    let [a, b, ..] = four();
    let files = [a, b];
    let library = planted(&files);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());
    let volume = |digest: &str, volume: Option<f64>| {
        library
            .conn()
            .execute(
                "UPDATE work SET volume = ?2 WHERE content_key = ?1",
                rusqlite::params![digest, volume],
            )
            .expect("sets the work's volume");
    };

    volume("d-b", None);
    kicked(&state);
    assert_eq!(marked(&library), ["d-a"], "A is looked up alone");

    volume("d-b", Some(2.0));
    volume("d-a", None);
    kicked(&state);
    assert_eq!(
        marked(&library),
        ["d-b"],
        "B is looked up alone, and A's mark is forgotten"
    );
    assert_eq!(paired(&library), [], "A was not offered to B");

    volume("d-a", Some(1.0));
    kicked(&state);

    assert_eq!(marked(&library), ["d-a", "d-b"], "both looked up");
    assert_eq!(
        paired(&library),
        [key(&files[0], &files[1])],
        "paired, as a store whose first pass holds both pairs them"
    );
}

/// A pass over a store nothing has changed in since the last looks nothing
/// up, forgets nothing and writes nothing, whether the store holds a spare
/// with no mark, a pick, or each copy as an edition: a mark is forgotten only
/// for a file that takes no part, and no such file holds one once a pass has
/// ended.
#[test]
fn a_pass_with_nothing_changed_looks_nothing_up_and_writes_nothing() {
    let fixture = Fixture::new("match-pass-copies-idle");
    let (library, v01, v01b) = two_copies_of_a_volume(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let again = |stage: &str| {
        let looked = seen.lock().expect("the digests looked up").len();
        let job = state.matches.job().map(|job| job.id);
        let before = (changes(&library), lookups(&library), paired(&library));
        kicked(&state);
        assert_eq!(
            seen.lock().expect("the digests looked up").len(),
            looked,
            "{stage}: nothing is looked up"
        );
        assert_eq!(
            (changes(&library), lookups(&library), paired(&library)),
            before,
            "{stage}: nothing is written, and each mark and pair stands"
        );
        assert_eq!(
            state.matches.job().map(|job| job.id),
            job,
            "{stage}: no job shows"
        );
    };

    kicked(&state);
    assert_eq!(marked(&library), [v01.as_str()], "the fixture: v01 marked");
    again("a spare with no mark");

    picked_over(&library, &v01b, &v01);
    kicked(&state);
    assert_eq!(
        marked(&library),
        [v01b.as_str()],
        "the fixture: v01b marked"
    );
    again("a pick");

    each_copy_made_an_edition(&library);
    kicked(&state);
    assert_eq!(
        (marked(&library), paired(&library)),
        (in_order([&v01, &v01b]), vec![pair_of(&v01, &v01b)]),
        "the fixture: both marked and paired"
    );
    again("each copy an edition");
}

/// A mark is forgotten only once the job lock is free, as a lookup is stored:
/// a rule save's derive writes the whole store under it. D stops taking part
/// with nothing due, so the listing has no job and waits with none.
#[test]
fn a_mark_is_forgotten_once_the_job_lock_is_free() {
    let fixture = Fixture::new("match-pass-forget-job-lock");
    let files = four();
    let library = planted(&files);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());
    kicked(&state);
    assert_eq!(lookups(&library), every_lookup(&files), "the fixture");
    let job = state.matches.job().map(|job| job.id);
    (library.conn())
        .execute(
            "UPDATE work SET volume = NULL WHERE content_key = 'd-d'",
            [],
        )
        .expect("D's work loses its volume");
    let held = test_support::holding_the_job(&state);

    kick(&state);
    std::thread::sleep(POLL * 4);

    let waiting = (lookups(&library), state.matches.settle(Duration::ZERO));
    drop(held);
    assert!(state.matches.settle(SETTLE), "the pass ends");

    assert_eq!(
        waiting,
        (every_lookup(&files), false),
        "(marks, ended) while the lock is held"
    );
    assert_eq!(
        lookups(&library),
        every_lookup(&files[..3]),
        "D's mark is forgotten once it is free, and no other"
    );
    assert_eq!(
        state.matches.job().map(|job| job.id),
        job,
        "with nothing due, no job shows"
    );
}

/// A cancel while a mark waits for the job lock to be forgotten ends the job
/// there, with the listing not looked up: its lookups would offer the absent
/// file to nobody, and the mark is still stored. The next pass forgets it.
/// A, C and D store no pair at the bar, so no derive waits for the lock
/// first; the last lookup takes A out, takes the lock and kicks, so the pass
/// lists again for the job it runs.
#[test]
fn a_cancel_while_a_mark_waits_to_be_forgotten_ends_the_job_with_the_mark_kept() {
    let fixture = Fixture::new("match-pass-forget-cancelled");
    let [a, _, c, d] = four();
    let files = [a, c, d];
    let library = planted(&files);
    let held: Arc<Mutex<Option<test_support::HeldJob>>> = Arc::default();
    let served: Arc<OnceLock<Weak<ServeState>>> = Arc::default();
    let (took, taken) = mpsc::channel::<()>();
    let taking = {
        let (held, served) = (Arc::clone(&held), Arc::clone(&served));
        let looked = AtomicUsize::new(0);
        let last = files.len();
        move |_: &str| {
            if looked.fetch_add(1, Ordering::SeqCst) + 1 == last
                && let Some(state) = served.get().and_then(Weak::upgrade)
            {
                (state.library.conn())
                    .execute(
                        "UPDATE work SET volume = NULL WHERE content_key = 'd-a'",
                        [],
                    )
                    .expect("A's work loses its volume");
                *held.lock().expect("the held lock") = Some(test_support::holding_the_job(&state));
                kick(&state);
                let _ = took.send(());
            }
        }
    };
    let settings = PassSettings {
        workers: 1,
        after_lookup: Some(Arc::new(taking)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    assert!(served.set(Arc::downgrade(&state)).is_ok(), "set once");
    kick(&state);
    taken
        .recv_timeout(SETTLE)
        .expect("the last lookup takes the lock");
    std::thread::sleep(POLL * 4);
    let job = state.matches.job().expect("the pass shows a job");
    let waiting = (lookups(&library), state.matches.settle(Duration::ZERO));

    state.matches.cancel(&job);
    let settled = state.matches.settle(SETTLE);
    let cancelled = lookups(&library);
    drop(held.lock().expect("the held lock").take());

    assert_eq!(
        waiting,
        (every_lookup(&files), false),
        "(marks, ended) while the lock is held"
    );
    assert!(settled, "the pass ends with the lock still held");
    assert_eq!(
        job.ended(),
        Some(JobEnded::Cancelled(Step::Matching)),
        "how the job ended"
    );
    assert_eq!(cancelled, every_lookup(&files), "A's mark is kept");

    kicked(&state);

    assert_eq!(
        lookups(&library),
        every_lookup(&files[1..]),
        "the next pass forgets it"
    );
}

/// A store the build before copies left, upgraded. There a lookup offered a
/// range book as its first volume, so A, B and C of [`four`] hold marks, A
/// and B, partners at V 0.95, have no pair, and A and C hold one planted at
/// 0.99, where a pass scoring them stores 0.7, set to the current versions
/// once upgraded. The upgrade forgets every mark and owes a derive: a pass
/// before it looks nothing up and writes nothing, and the first after it
/// looks each file up again and stores A and B, as a new store's does, A and
/// C left as planted. A second pass looks nothing up and writes nothing.
#[test]
fn a_store_from_before_copies_is_looked_up_again_once_and_gains_the_pair_it_lacked() {
    let fixture = Fixture::new("match-pass-before-copies");
    let [a, b, c, _] = four();
    let files = [a, b, c];
    let db = fixture.join("db");
    std::fs::create_dir_all(&db).expect("makes the store's directory");
    let db = db.join("library.db");
    {
        let conn = taiyaku_library::test_support::store_before_copies(&db);
        plant_root(&conn, 1, "/srv/volumes");
        for (volume, file) in (1_u32..).zip(&files) {
            plant(&conn, file, f64::from(volume));
            conn.execute(
                "INSERT INTO match_lookup (sha256, fingerprint_version, scorer_version)
                 VALUES (?1, ?2, ?3)",
                rusqlite::params![file.digest, fingerprint::VERSION, SCORER_VERSION],
            )
            .expect("marks the file looked up");
        }
        conn.execute(
            "INSERT INTO content_match
               (sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor, runs)
             VALUES ('d-a', 'd-c', 0.99, 39, 40, 40, 40, 40, NULL, '[]')",
            [],
        )
        .expect("plants A and C at 0.99");
    }
    let library = Arc::new(Library::open(&db).expect("opens the store, upgrading it"));
    (library.conn())
        .execute(
            "UPDATE content_match SET fingerprint_version = ?1, scorer_version = ?2
              WHERE sha_a = 'd-a' AND sha_b = 'd-c'",
            rusqlite::params![fingerprint::VERSION, SCORER_VERSION],
        )
        .expect("sets the planted pair to the current versions");
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let data_version = |library: &Library| -> i64 {
        (library.conn())
            .query_row("PRAGMA data_version", [], |r| r.get(0))
            .expect("reads the data version")
    };
    let upgraded = (data_version(&library), lookups(&library), stored(&library));
    assert_eq!(
        upgraded.1,
        Vec::new(),
        "the upgrade forgets every mark, so none says nothing of its set or shape"
    );

    kicked(&state);
    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        0,
        "before the first derive since the upgrade: nothing is looked up"
    );
    assert_eq!(
        (data_version(&library), lookups(&library), stored(&library)),
        upgraded,
        "nothing is written"
    );
    derive::derive(&library.conn()).expect("the first derive since the upgrade");
    kicked(&state);

    let mut looked = seen.lock().expect("the digests looked up").clone();
    looked.sort();
    assert_eq!(
        looked,
        ["d-a", "d-b", "d-c"],
        "each file looked up again, once"
    );
    assert_eq!(lookups(&library), every_lookup(&files), "and marked");
    let pairs = stored(&library);
    let (ab, ac) = (key(&files[0], &files[1]), key(&files[0], &files[2]));
    assert_eq!(
        pairs.keys().collect::<Vec<_>>(),
        [&ab, &ac],
        "the pairs stored: A with its partner, and the one from before"
    );
    assert_eq!(
        pairs[&ab].v,
        scored(&files[0], &files[1]).v,
        "A and B as a new store's first pass scores them"
    );
    assert_eq!(
        (pairs[&ac].v, pairs[&ac].long_paired, pairs[&ac].runs.len()),
        (0.99, 39, 0),
        "A and C as planted"
    );
    let scored_now = scored_pairs.lock().expect("the pairs scored").clone();
    assert!(
        !scored_now.contains(&ac),
        "A and C are not scored again: {scored_now:?}"
    );

    let before = (
        data_version(&library),
        state.matches.job().map(|job| job.id),
    );
    kicked(&state);

    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        3,
        "a second pass looks nothing up"
    );
    assert_eq!(
        (
            data_version(&library),
            state.matches.job().map(|job| job.id)
        ),
        before,
        "writes nothing, and shows no job"
    );
    assert_eq!(
        (lookups(&library), stored(&library)),
        (every_lookup(&files), pairs),
        "each mark and pair stands"
    );
}

/// A state over `library` whose fingerprint pass runs too, on one worker,
/// each print row counted as its file's own pages so that no file is due a
/// read that would replace its planted prints: the pass reads nothing, goes
/// idle and starts the match pass, which runs as `settings` say.
fn with_both_passes(
    library: Arc<Library>,
    fixture: &Fixture,
    settings: PassSettings,
) -> Arc<ServeState> {
    {
        let conn = library.conn();
        conn.execute(
            "UPDATE fingerprint SET pages =
               (SELECT e.pages FROM scan_entry e WHERE e.sha256 = fingerprint.sha256)",
            [],
        )
        .expect("counts each print row as its file's pages");
        let due = fingerprints::due(&conn, fingerprint::VERSION, None).expect("lists");
        assert!(due.is_empty(), "the fixture: nothing is due a fingerprint");
    }
    Arc::new(ServeState {
        library,
        fingerprints: Arc::new(crate::fingerprint_pass::Pass::with(
            test_support::one_worker(),
        )),
        matches: Arc::new(Pass::with(settings)),
        ..test_support::state(fixture)
    })
}

/// `library` as the upgrade to copies leaves a store from before them: each
/// range end NULL until a derive writes it, no file marked looked up, and a
/// derive owed, as `034_copies.sql` writes over a store holding works.
fn as_the_copies_upgrade_leaves_it(library: &Library) {
    library
        .conn()
        .execute_batch(
            "UPDATE work SET volume_end = NULL;
             DELETE FROM match_lookup;
             INSERT INTO derive_owed (id) VALUES (1);",
        )
        .expect("leaves the store as the upgrade does");
}

/// What a pass that looked each file of [`a_raw_volume_beside_range_books`]
/// up by shape leaves, as a new store's leaves it: each file scored against
/// its translation alone, both pairs stored, every file marked, and each raw
/// joined to its English work.
fn looked_up_by_shape(
    library: &Library,
    paths: &BTreeMap<String, String>,
    scored_pairs: &Mutex<Vec<(String, String)>>,
) {
    let scored_pairs = scored_pairs.lock().expect("the pairs scored").clone();
    assert_eq!(
        by_path(paths, &scored_pairs),
        the_two_partners(),
        "the pairs scored: each file and its translation alone"
    );
    assert_eq!(
        by_path(paths, stored(library).keys()),
        the_two_partners(),
        "the pairs stored"
    );
    let mut every: Vec<String> = paths.values().cloned().collect();
    every.sort();
    assert_eq!(marked(library), every, "every file is looked up");
    assert_eq!(
        the_library(&library.conn(), paths),
        each_raw_joined_to_its_english_work(),
        "each work, edition, member and spare"
    );
}

/// A kick of `state`'s pass looks nothing up, writes nothing and starts no
/// job, `seen` holding each digest looked up so far.
fn a_pass_does_nothing(state: &Arc<ServeState>, seen: &Mutex<Vec<String>>, stage: &str) {
    let library = &state.library;
    let looked = seen.lock().expect("the digests looked up").len();
    let before = (
        changes(library),
        lookups(library),
        paired(library),
        state.matches.job().map(|job| job.id),
    );
    kicked(state);
    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        looked,
        "{stage}: nothing is looked up"
    );
    assert_eq!(
        (
            changes(library),
            lookups(library),
            paired(library),
            state.matches.job().map(|job| job.id)
        ),
        before,
        "{stage}: nothing is written, each mark and pair stands, and no job shows"
    );
}

/// The server's start after the upgrade to copies: the fingerprint pass goes
/// idle and starts the match pass while the startup scan walks, before any
/// derive has written a range end. With a derive owed the pass lists nothing:
/// it looks nothing up, writes nothing and shows no job. The startup scan's
/// derive pays it and the scan's end starts the passes again, so with no
/// press the pass looks each file up by shape, leaving the library a new
/// store's pass leaves. A second pass and a second derive write nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn at_the_servers_start_after_the_upgrade_the_pass_waits_for_the_startup_scans_derive() {
    let fixture = Fixture::new("match-pass-upgrade-serve");
    let (library, paths) = a_raw_volume_beside_range_books(&fixture);
    as_the_copies_upgrade_leaves_it(&library);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = with_both_passes(Arc::clone(&library), &fixture, settings);
    let before = (changes(&library), stored(&library).len());

    crate::fingerprint_pass::at_startup(&state);
    assert!(
        state.fingerprints.settle(SETTLE),
        "the fingerprint pass ends"
    );
    assert!(state.matches.settle(SETTLE), "the match pass ends");

    assert_eq!(
        (
            seen.lock().expect("the digests looked up").len(),
            scored_pairs.lock().expect("the pairs scored").len()
        ),
        (0, 0),
        "before the derive: nothing is looked up or scored"
    );
    assert_eq!(
        (
            (changes(&library), stored(&library).len()),
            lookups(&library),
            state.matches.job().map(|job| job.id)
        ),
        (before, Vec::new(), None),
        "nothing is written and no job shows"
    );

    let roots = scan::roots(&library.conn()).expect("lists the directories");
    crate::scan_jobs::spawn(
        Arc::clone(&state),
        roots,
        std::time::Instant::now(),
        crate::scan_jobs::Reread::Batch,
    )
    .await
    .expect("the startup scan ends");
    assert!(
        state.fingerprints.settle(SETTLE),
        "the fingerprint pass ends"
    );
    assert!(state.matches.settle(SETTLE), "the match pass ends");

    assert!(
        !matches::awaiting_a_derive(&library.conn()).expect("reads it"),
        "the startup scan's derive paid the derive owed"
    );
    looked_up_by_shape(&library, &paths, &scored_pairs);
    a_pass_does_nothing(&state, &seen, "a second pass");
    a_second_derive_writes_nothing(&library);
}

/// A `taiyaku library scan` and then the server's start, after the upgrade
/// to copies: the CLI's derive pays the derive owed, so the match pass the
/// fingerprint pass starts at the server's start looks each file up by shape
/// and leaves the library a new store's pass leaves. A second pass looks
/// nothing up and writes nothing.
#[test]
fn after_the_upgrade_a_cli_scan_then_the_servers_start_looks_each_file_up_by_shape() {
    let fixture = Fixture::new("match-pass-upgrade-cli");
    let (library, paths) = a_raw_volume_beside_range_books(&fixture);
    as_the_copies_upgrade_leaves_it(&library);
    derive::derive(&library.conn()).expect("the CLI's derive");
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = with_both_passes(Arc::clone(&library), &fixture, settings);

    crate::fingerprint_pass::at_startup(&state);
    assert!(
        state.fingerprints.settle(SETTLE),
        "the fingerprint pass ends"
    );
    assert!(state.matches.settle(SETTLE), "the match pass ends");

    looked_up_by_shape(&library, &paths, &scored_pairs);
    a_pass_does_nothing(&state, &seen, "a second pass");
}

const TRANSLATION_V01: &str = "Bar/Bar v01.cbz";

/// Two raw copies of a volume beside its English translation, made from the
/// same art as `v01`: each of `v01`'s pages is nearer the translation's (1
/// bit) than `v01b`'s (4 bits), so every vote `v01` casts goes to the
/// translation, and the translation's to `v01` (1 bit against 5), while
/// `v01b`'s pages are nearer `v01`'s (4 bits) than the translation's (5), so
/// its votes go to `v01`. Votes alone never offer `v01` its copy, nor the
/// translation `v01b`, nor `v01b` the translation. Answers the store and each
/// file's digest by its path.
fn two_copies_beside_a_nearer_translation(
    fixture: &Fixture,
) -> (Arc<Library>, BTreeMap<String, String>) {
    let prints = the_three_prints();
    scanned_with_prints(
        fixture,
        &[
            ("Raw", ("ja", "raw"), COPY_V01, prints[COPY_V01].clone()),
            ("Raw", ("ja", "raw"), COPY_V01B, prints[COPY_V01B].clone()),
            (
                "Volumes",
                ("en", "official"),
                TRANSLATION_V01,
                prints[TRANSLATION_V01].clone(),
            ),
        ],
    )
}

/// [`two_copies_beside_a_nearer_translation`]'s prints, by path.
fn the_three_prints() -> BTreeMap<&'static str, Vec<PagePrint>> {
    let art = pool(20_000);
    let ordinary = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    BTreeMap::from([
        (COPY_V01, ordinary(art.clone())),
        (COPY_V01B, ordinary(nudged(&art, 0b1111))),
        (TRANSLATION_V01, ordinary(nudged(&art, 1 << 32))),
    ])
}

/// What passes over [`two_copies_beside_a_nearer_translation`] leave of
/// matching: each stored pair by its two paths with its V, each alignment by
/// its work's slug, its two keys, who made it and its verdict and counts, and
/// each file marked looked up, by its path; each list in order.
fn matching_left(
    library: &Library,
    paths: &BTreeMap<String, String>,
) -> (Vec<String>, Vec<String>, Vec<String>) {
    let mut pairs: Vec<String> = (stored(library).into_iter())
        .map(|(key, pair)| {
            let [a, b] = by_path(paths, [&key]).remove(0);
            format!("{a} + {b} at {}", pair.v)
        })
        .collect();
    pairs.sort();
    let alignments = (library.conn())
        .prepare(
            "SELECT w.slug, a.from_key, a.to_key, a.by, a.verdict, a.slots, a.paired
               FROM alignment a JOIN work w ON w.id = a.work_id
              ORDER BY w.slug, a.from_key, a.to_key",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok(format!(
                    "{} {}-{} {} {:?} {:?} {:?}",
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, Option<String>>(4)?,
                    r.get::<_, Option<i64>>(5)?,
                    r.get::<_, Option<i64>>(6)?,
                ))
            })?
            .collect()
        })
        .expect("reads the alignments");
    let mut marks: Vec<String> = (marked(library).iter())
        .map(|digest| path_of(paths, digest))
        .collect();
    marks.sort();
    (pairs, alignments, marks)
}

/// The pairs every history over [`two_copies_beside_a_nearer_translation`]
/// ends with, as [`matching_left`] names them: each two of the three files.
fn the_three_pairs() -> Vec<String> {
    [
        "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
        "Bar/Bar v01.cbz + Foo/Foo v01b.cbz at 1",
        "Foo/Foo v01.cbz + Foo/Foo v01b.cbz at 1",
    ]
    .map(str::to_owned)
    .to_vec()
}

/// The solver's alignments every history over
/// [`two_copies_beside_a_nearer_translation`] ends with, as [`matching_left`]
/// names them: one for each two of the work's three editions.
fn the_three_alignments() -> Vec<String> {
    [
        r#"bar-v01 en-ja solver Some("sound") Some(40) Some(40)"#,
        r#"bar-v01 en-ja-2 solver Some("sound") Some(40) Some(40)"#,
        r#"bar-v01 ja-ja-2 solver Some("sound") Some(40) Some(40)"#,
    ]
    .map(str::to_owned)
    .to_vec()
}

/// Each of [`two_copies_beside_a_nearer_translation`]'s files, by path, in
/// order.
fn the_three_files() -> Vec<String> {
    [TRANSLATION_V01, COPY_V01, COPY_V01B]
        .map(str::to_owned)
        .to_vec()
}

/// The pairs `scored` has noted since `from`, by path, in [`by_path`]'s order.
fn scored_since(
    scored: &Mutex<Vec<(String, String)>>,
    from: usize,
    paths: &BTreeMap<String, String>,
) -> Vec<[String; 2]> {
    by_path(paths, &scored.lock().expect("the pairs scored")[from..])
}

/// `files`' paths, two by two, as [`by_path`] answers them.
fn named(files: &[[&str; 2]]) -> Vec<[String; 2]> {
    let mut named: Vec<[String; 2]> = (files.iter())
        .map(|pair| {
            let mut both = pair.map(str::to_owned);
            both.sort();
            both
        })
        .collect();
    named.sort();
    named
}

/// The control: a pass with the copies switch off, then the switch on and a
/// pass, over a store of its own.
fn with_no_pick() -> (Arc<Library>, BTreeMap<String, String>, Fixture) {
    let fixture = Fixture::new("match-pass-copies-translation-no-pick");
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());
    kicked(&state);
    each_copy_made_an_edition(&library);
    kicked(&state);
    (library, paths, fixture)
}

/// [`two_copies_beside_a_nearer_translation`] with no pick. With the switch
/// off the set's one member, `v01`, takes part and is scored against the
/// translation alone. With it on `v01b` is due: its votes name `v01`, and
/// the pair linking `v01` to the translation offers it the translation, so
/// each two of the three files are paired, `v01b`'s edition is joined by its
/// own pair with the translation, and every file is marked. A pass with
/// nothing changed looks nothing up and writes nothing, and a second derive
/// writes nothing.
#[test]
fn copies_beside_a_nearer_translation_with_no_pick_before_are_paired() {
    let fixture = Fixture::new("match-pass-copies-translation");
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);
    assert_eq!(
        (
            scored_since(&scored_pairs, 0, &paths),
            matching_left(&library, &paths).2
        ),
        (
            named(&[[TRANSLATION_V01, COPY_V01]]),
            [TRANSLATION_V01, COPY_V01].map(str::to_owned).to_vec()
        ),
        "with the switch off: v01 scored against the translation alone, v01b looked up never"
    );
    let switched_at = scored_pairs.lock().expect("the pairs scored").len();
    each_copy_made_an_edition(&library);
    kicked(&state);

    assert_eq!(
        scored_since(&scored_pairs, switched_at, &paths),
        named(&[[COPY_V01B, COPY_V01], [COPY_V01B, TRANSLATION_V01]]),
        "with it on: v01b scored against v01 and the translation"
    );
    assert_eq!(
        matching_left(&library, &paths),
        (the_three_pairs(), the_three_alignments(), the_three_files()),
        "each pair with its V, each alignment and each mark"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_copies_joined_to_their_translation(),
        "each work, edition, member and spare"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// What [`the_library`] reads once every pair of
/// [`two_copies_beside_a_nearer_translation`] is stored and derived.
fn the_copies_joined_to_their_translation() -> Vec<String> {
    [
        r#"bar-v01 Some(1.0)-None Some("en"): joined by [], members [Bar/Bar v01.cbz], spares []"#,
        r#"bar-v01 Some(1.0)-None Some("ja"): joined by [Bar/Bar v01.cbz + Foo/Foo v01.cbz], members [Foo/Foo v01.cbz], spares []"#,
        r#"bar-v01 Some(1.0)-None Some("ja-2"): joined by [Bar/Bar v01.cbz + Foo/Foo v01b.cbz], members [Foo/Foo v01b.cbz], spares []"#,
    ]
    .map(str::to_owned)
    .to_vec()
}

/// The same files after a pass, a pick of `v01b` and a pass, the pick's undo,
/// then the switch and a pass: `v01b` was looked up while `v01` was its
/// spare, scored then against the translation alone, and `v01` is the copy
/// due last, casting every vote for the translation. Yet the store ends as
/// the control's (`with_no_pick`): pair by pair with each V, alignment by
/// alignment, mark by mark, and work, edition, member and spare, each
/// edition's joining pair among them. A pass with nothing changed looks
/// nothing up and writes nothing, and a second derive writes nothing.
#[test]
fn copies_beside_a_nearer_translation_each_looked_up_while_the_other_was_a_spare_are_paired() {
    let fixture = Fixture::new("match-pass-copies-translation-pick");
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let (control, control_paths, _control_fixture) = with_no_pick();
    let (v01, v01b) = (&paths[COPY_V01], &paths[COPY_V01B]);

    kicked(&state);
    let picked_at = scored_pairs.lock().expect("the pairs scored").len();
    picked_over(&library, v01b, v01);
    kicked(&state);
    assert_eq!(
        scored_since(&scored_pairs, picked_at, &paths),
        named(&[[COPY_V01B, TRANSLATION_V01]]),
        "with the switch off: v01b scored against the translation alone"
    );
    assert!(
        !marked(&library).contains(v01),
        "the fixture: v01's mark forgotten while it is a spare"
    );
    {
        let conn = library.conn();
        assert!(taiyaku_library::copies::drop_pick(&conn, v01b).expect("drops the pick"));
        derive::derive(&conn).expect("derives the undo");
    }
    each_copy_made_an_edition(&library);
    kicked(&state);

    assert_eq!(
        matching_left(&library, &paths),
        (the_three_pairs(), the_three_alignments(), the_three_files()),
        "each pair with its V, each alignment and each mark"
    );
    assert_eq!(
        matching_left(&library, &paths),
        matching_left(&control, &control_paths),
        "matching as the control's"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_library(&control.conn(), &control_paths),
        "each work, edition, member and spare as the control's"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_copies_joined_to_their_translation(),
        "each work, edition, member and spare"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// The same files with the translation read only once both copies have been
/// looked up and paired: its votes name `v01` alone, and scoring a copy
/// scores the other copies of its set too, so it is paired with both, and the
/// store ends as the control's, pair by pair with each V, mark by mark, and
/// work, edition, member and spare. A pass with nothing changed looks
/// nothing up and writes nothing, and a second derive writes nothing.
#[test]
fn a_translation_read_after_both_copies_were_looked_up_is_paired_with_each() {
    let fixture = Fixture::new("match-pass-copies-translation-late");
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let translation = &paths[TRANSLATION_V01];
    library
        .conn()
        .execute("DELETE FROM fingerprint WHERE sha256 = ?1", [translation])
        .expect("leaves the translation unread");
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let (control, control_paths, _control_fixture) = with_no_pick();

    each_copy_made_an_edition(&library);
    kicked(&state);
    assert_eq!(
        matching_left(&library, &paths).0,
        ["Foo/Foo v01.cbz + Foo/Foo v01b.cbz at 1".to_owned()],
        "the fixture: the copies paired before the translation is read"
    );
    let read_at = scored_pairs.lock().expect("the pairs scored").len();
    plant_prints(
        &library.conn(),
        translation,
        &the_three_prints()[TRANSLATION_V01],
    );
    kicked(&state);

    assert_eq!(
        scored_since(&scored_pairs, read_at, &paths),
        named(&[[TRANSLATION_V01, COPY_V01], [TRANSLATION_V01, COPY_V01B]]),
        "the translation scored against each copy"
    );
    assert_eq!(
        matching_left(&library, &paths),
        matching_left(&control, &control_paths),
        "matching as the control's"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_library(&control.conn(), &control_paths),
        "each work, edition, member and spare as the control's"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// [`two_copies_beside_a_nearer_translation`] with the switch off: `v01` is
/// looked up and paired with the translation, and that pair is then set to
/// the first print, as a joined pair keeps its row when this print scores it
/// under the bar. With the switch on both copies are due and the translation
/// is not. Votes alone never offer `v01b` the translation, yet its own
/// lookup, not its set's closing, scores the two: the pair of the first print
/// still links the set.
#[test]
fn a_copys_lookup_is_offered_its_sets_partners_of_another_print() {
    let fixture = Fixture::new("match-pass-copies-earlier-partner");
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let (v01, v01b, translation) = (&paths[COPY_V01], &paths[COPY_V01B], &paths[TRANSLATION_V01]);
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        workers: 1,
        after_lookup: Some({
            let events = Arc::clone(&events);
            Arc::new(move |digest: &str| {
                (events.lock().expect("the events")).push(format!("looked up {digest}"));
            })
        }),
        after_scoring: Some({
            let events = Arc::clone(&events);
            Arc::new(move |a: &str, b: &str| {
                (events.lock().expect("the events")).push(format!("scored {a} {b}"));
            })
        }),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    kicked(&state);
    assert_eq!(
        paired(&library),
        [pair_of(v01, translation)],
        "the fixture: v01 paired with the translation"
    );
    (library.conn())
        .execute(
            "UPDATE content_match SET fingerprint_version = ?1",
            [FIRST_PRINT],
        )
        .expect("the pair is of the first print");
    each_copy_made_an_edition(&library);
    let from = events.lock().expect("the events").len();

    kicked(&state);

    let events = events.lock().expect("the events")[from..].to_vec();
    let at = |event: String| events.iter().position(|seen| *seen == event);
    let (pair, looked) = (pair_of(v01b, translation), format!("looked up {v01b}"));
    assert_eq!(
        (
            at(format!("looked up {v01}")).is_some(),
            at(format!("looked up {translation}"))
        ),
        (true, None),
        "the fixture: both copies are due, the translation is not: {events:?}"
    );
    assert!(
        at(format!("scored {} {}", pair.0, pair.1))
            .zip(at(looked))
            .is_some_and(|(scored, looked)| scored < looked),
        "v01b's lookup scores it against the translation: {events:?}"
    );
}

/// The server's start after the upgrade to copies with no startup scan: the
/// pass the fingerprint pass starts finds a derive owed and lists nothing. A
/// route's derive, the copies switch's, pays it and starts the pass, so with
/// no further press each file is looked up by shape and the library is the
/// one a new store's pass leaves. A second route's derive, a rule save's
/// with nothing changed and no derive owed, lists once, for its own kick:
/// nothing is looked up or written, and no job shows; a second derive writes
/// nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn after_the_upgrade_a_routes_derive_that_pays_the_derive_owed_starts_the_pass() {
    let fixture = Fixture::new("match-pass-upgrade-route");
    let (library, paths) = a_raw_volume_beside_range_books(&fixture);
    as_the_copies_upgrade_leaves_it(&library);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let listings = Arc::new(AtomicUsize::new(0));
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        before_listing: Some(counting(&listings)),
        ..polling()
    };
    let state = with_both_passes(Arc::clone(&library), &fixture, settings);
    let router = test_support::authenticating(crate::build_router(Arc::clone(&state)), &library);
    let id: i64 = (library.conn())
        .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
            r.get(0)
        })
        .expect("the library");
    let switched = |on: bool| {
        let (router, state) = (router.clone(), Arc::clone(&state));
        async move {
            let path = format!("/api/library/libraries/{id}");
            let body = serde_json::json!({ "each_copy_an_edition": on });
            let status =
                (test_support::send_json(&router, axum::http::Method::PATCH, &path, &body).await)
                    .status();
            // Its idle end starts the match pass, which the caller waits for.
            assert!(
                state.fingerprints.settle(SETTLE),
                "the fingerprint pass ends"
            );
            status
        }
    };

    crate::fingerprint_pass::at_startup(&state);
    assert!(
        state.fingerprints.settle(SETTLE),
        "the fingerprint pass ends"
    );
    assert!(state.matches.settle(SETTLE), "the match pass ends");
    assert_eq!(
        (
            seen.lock().expect("the digests looked up").len(),
            scored_pairs.lock().expect("the pairs scored").len(),
            lookups(&library)
        ),
        (0, 0, Vec::new()),
        "before the route's derive: nothing is looked up, scored or marked"
    );

    assert_eq!(switched(true).await, axum::http::StatusCode::OK);
    assert!(
        !matches::awaiting_a_derive(&library.conn()).expect("reads it"),
        "the route's derive paid the derive owed"
    );
    assert!(state.matches.settle(SETTLE), "the match pass ends");
    looked_up_by_shape(&library, &paths, &scored_pairs);

    let looked = seen.lock().expect("the digests looked up").len();
    let listed = listings.load(Ordering::SeqCst);
    let rules = test_support::get_json(&router, "/api/library/rules").await["rules"].clone();
    let saved = test_support::send_json(
        &router,
        axum::http::Method::PUT,
        "/api/library/rules",
        &serde_json::json!({ "rules": rules }),
    )
    .await;
    assert_eq!(saved.status(), axum::http::StatusCode::OK);
    assert!(
        state.fingerprints.settle(SETTLE),
        "the fingerprint pass ends"
    );
    let answered = (
        changes(&library),
        lookups(&library),
        paired(&library),
        state.matches.job().map(|job| job.id),
    );
    assert!(state.matches.settle(SETTLE), "the match pass ends");
    assert_eq!(
        listings.load(Ordering::SeqCst),
        listed + 1,
        "after a second route's derive, with no derive owed: its own listing alone"
    );
    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        looked,
        "after a second route's derive: nothing is looked up"
    );
    assert_eq!(
        (
            changes(&library),
            lookups(&library),
            paired(&library),
            state.matches.job().map(|job| job.id)
        ),
        answered,
        "nothing is written, each mark and pair stands, and no job shows"
    );
    a_second_derive_writes_nothing(&library);
}

/// The copies switch starts the pass once its derive has committed, either
/// way, as a scan's end does. Switched on with no Scan after it, the copy it
/// makes an edition is looked up and paired with the shown copy, which is
/// looked up again as its set now holds a copy. A pass with nothing changed
/// then lists and looks nothing up, and the switch sent as stored derives
/// nothing and starts no pass. Switched off, the pass lists once and looks
/// up the shown copy alone, as its set holds no copy now; the pair stands. A
/// second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_copies_switch_starts_the_pass_either_way() {
    let fixture = Fixture::new("match-pass-copies-switch-starts");
    let (library, v01, v01b) = two_copies_of_a_volume(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let listings = Arc::new(AtomicUsize::new(0));
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        before_listing: Some(counting(&listings)),
        ..polling()
    };
    let state = with_both_passes(Arc::clone(&library), &fixture, settings);
    let router = test_support::authenticating(crate::build_router(Arc::clone(&state)), &library);
    let id: i64 = (library.conn())
        .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
            r.get(0)
        })
        .expect("the library");
    let switched = |on: bool| {
        let (router, state) = (router.clone(), Arc::clone(&state));
        async move {
            let path = format!("/api/library/libraries/{id}");
            let body = serde_json::json!({ "each_copy_an_edition": on });
            let status =
                (test_support::send_json(&router, axum::http::Method::PATCH, &path, &body).await)
                    .status();
            // Its idle end starts the match pass, which the caller waits for.
            assert!(
                state.fingerprints.settle(SETTLE),
                "the fingerprint pass ends"
            );
            status
        }
    };
    let looked_up_since = |from: usize| {
        let mut digests = seen.lock().expect("the digests looked up")[from..].to_vec();
        digests.sort();
        digests
    };
    let counted = || {
        (
            listings.load(Ordering::SeqCst),
            seen.lock().expect("the digests looked up").len(),
        )
    };
    kicked(&state);
    assert_eq!(
        (
            members_and_spares(&library),
            marked(&library),
            paired(&library)
        ),
        (
            (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
            vec![v01.clone()],
            vec![]
        ),
        "the fixture: v01 shown and looked up, v01b its spare"
    );
    let (_, looked) = counted();

    assert_eq!(switched(true).await, axum::http::StatusCode::OK);
    assert!(state.matches.settle(SETTLE), "the match pass ends");

    assert_eq!(
        members_and_spares(&library),
        (
            vec![
                ("ja".to_owned(), v01.clone()),
                ("ja-2".to_owned(), v01b.clone())
            ],
            vec![]
        ),
        "each copy an edition"
    );
    assert_eq!(
        looked_up_since(looked),
        in_order([&v01, &v01b]),
        "the switch's pass looks each copy up"
    );
    assert_eq!(marked(&library), in_order([&v01, &v01b]), "both marked");
    assert_eq!(paired(&library), [pair_of(&v01, &v01b)], "and paired");

    let (listed, _) = counted();
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    assert_eq!(
        listings.load(Ordering::SeqCst),
        listed + 1,
        "a pass with nothing changed lists once"
    );

    let before = counted();
    assert_eq!(switched(true).await, axum::http::StatusCode::OK);
    assert!(state.matches.settle(SETTLE), "the match pass ends");
    assert_eq!(
        counted(),
        before,
        "sent as stored: no listing, nothing looked up"
    );

    let (listed, looked) = counted();
    assert_eq!(switched(false).await, axum::http::StatusCode::OK);
    assert!(state.matches.settle(SETTLE), "the match pass ends");
    assert_eq!(
        (listings.load(Ordering::SeqCst), looked_up_since(looked)),
        (listed + 1, vec![v01.clone()]),
        "switched off: one listing, v01 looked up alone"
    );
    assert_eq!(
        (
            members_and_spares(&library),
            marked(&library),
            paired(&library)
        ),
        (
            (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
            vec![v01.clone()],
            vec![pair_of(&v01, &v01b)]
        ),
        "v01b a spare again, its mark forgotten, the pair standing"
    );
    a_second_derive_writes_nothing(&library);
}

/// The directories and libraries of [`a_copy_in_each_directory`], by id.
struct Shelves {
    manga: i64,
    kids: i64,
    volumes: i64,
    more: i64,
}

/// `v01` under `Volumes` and `v01b`, holding its art one bit off, under
/// `More`, each a directory of `Manga`, and `Kids`, a library holding no
/// directory: `v01` is shown, first by name, and `v01b` is its spare.
/// Answers the store, the two digests, `v01`'s first, and the ids.
fn a_copy_in_each_directory(fixture: &Fixture) -> (Arc<Library>, String, String, Shelves) {
    let art = pool(20_000);
    let ordinary = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    let (library, paths) = scanned_with_prints(
        fixture,
        &[
            ("Volumes", ("ja", "raw"), COPY_V01, ordinary(art.clone())),
            ("More", ("ja", "raw"), COPY_V01B, ordinary(nudged(&art, 1))),
        ],
    );
    let shelves = {
        let conn = library.conn();
        conn.execute("INSERT INTO library (name) VALUES ('Kids')", [])
            .expect("makes Kids");
        let kids = conn.last_insert_rowid();
        let id = |sql: &str| -> i64 { conn.query_row(sql, [], |r| r.get(0)).expect(sql) };
        Shelves {
            manga: id("SELECT id FROM library WHERE name = 'Manga'"),
            kids,
            volumes: id("SELECT id FROM root WHERE path LIKE '%/Volumes'"),
            more: id("SELECT id FROM root WHERE path LIKE '%/More'"),
        }
    };
    let (shown, spare) = (paths[COPY_V01].clone(), paths[COPY_V01B].clone());
    (library, shown, spare, shelves)
}

/// `library` served with a match pass that notes each digest it looks up
/// and counts each listing, started as a scan's end starts it, by the
/// fingerprint pass going idle ([`with_both_passes`]).
struct Watched {
    state: Arc<ServeState>,
    router: axum::Router,
    seen: Arc<Mutex<Vec<String>>>,
    listings: Arc<AtomicUsize>,
}

impl Watched {
    fn over(library: &Arc<Library>, fixture: &Fixture) -> Self {
        let seen: Arc<Mutex<Vec<String>>> = Arc::default();
        let listings = Arc::new(AtomicUsize::new(0));
        let settings = PassSettings {
            after_lookup: Some(noting_digests(&seen)),
            before_listing: Some(counting(&listings)),
            ..polling()
        };
        let state = with_both_passes(Arc::clone(library), fixture, settings);
        let router = test_support::authenticating(crate::build_router(Arc::clone(&state)), library);
        Self {
            state,
            router,
            seen,
            listings,
        }
    }

    /// The listings so far, and how many digests have been looked up.
    fn counted(&self) -> (usize, usize) {
        (
            self.listings.load(Ordering::SeqCst),
            self.seen.lock().expect("the digests looked up").len(),
        )
    }

    /// Each digest looked up after the first `from`, in digest order.
    fn looked_up_since(&self, from: usize) -> Vec<String> {
        let mut digests = self.seen.lock().expect("the digests looked up")[from..].to_vec();
        digests.sort();
        digests
    }

    /// `method` sent to `path` with `body`: its status, once any pass it
    /// started has ended, the fingerprint pass first, as its end starts the
    /// match pass.
    async fn pressed(
        &self,
        method: axum::http::Method,
        path: &str,
        body: &serde_json::Value,
    ) -> axum::http::StatusCode {
        let status = (test_support::send_json(&self.router, method, path, body).await).status();
        assert!(
            self.state.fingerprints.settle(SETTLE),
            "the fingerprint pass ends"
        );
        assert!(self.state.matches.settle(SETTLE), "the match pass ends");
        status
    }

    /// The same press sent again, with nothing left for it to change: it is
    /// refused, nothing lists and nothing is looked up.
    async fn pressed_again(
        &self,
        method: axum::http::Method,
        path: &str,
        body: &serde_json::Value,
    ) {
        let before = self.counted();
        let status = self.pressed(method, path, body).await;
        assert!(status.is_client_error(), "pressed again: refused, {status}");
        assert_eq!(
            self.counted(),
            before,
            "pressed again: no listing, nothing looked up"
        );
    }
}

/// A move starts the pass once its derive has committed, as a scan's end
/// does. With `More` moved from `Manga` into `Kids` and no Scan after it,
/// v01b is Kids' edition of its own and is looked up, and v01 is looked up
/// again as its set now holds a copy; no library reaches both, so neither is
/// offered the other and no pair is stored. The move sent again is refused
/// and starts no pass, a pass with nothing changed looks nothing up, and a
/// second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_move_starts_the_pass() {
    let fixture = Fixture::new("match-pass-move-starts");
    let (library, v01, v01b, shelves) = a_copy_in_each_directory(&fixture);
    let watched = Watched::over(&library, &fixture);
    kicked(&watched.state);
    assert_eq!(
        (members_and_spares(&library), marked(&library)),
        (
            (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
            vec![v01.clone()]
        ),
        "the fixture: v01 shown and looked up, v01b its spare"
    );
    let path = format!("/api/library/roots/{}/move", shelves.more);
    let body = serde_json::json!({ "from": shelves.manga, "library": shelves.kids });
    let (listed, looked) = watched.counted();

    let status = watched
        .pressed(axum::http::Method::POST, &path, &body)
        .await;

    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(
        (watched.counted().0, watched.looked_up_since(looked)),
        (listed + 1, in_order([&v01, &v01b])),
        "one listing: v01b looked up, and v01 again"
    );
    assert_eq!(
        (
            members_and_spares(&library),
            marked(&library),
            paired(&library)
        ),
        (
            (
                vec![
                    ("ja".to_owned(), v01.clone()),
                    ("ja-2".to_owned(), v01b.clone())
                ],
                vec![]
            ),
            in_order([&v01, &v01b]),
            vec![]
        ),
        "each copy an edition and marked, unpaired as no library reaches both"
    );
    watched
        .pressed_again(axum::http::Method::POST, &path, &body)
        .await;
    a_pass_does_nothing(&watched.state, &watched.seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// `Foo v02`, a volume of its own beside [`COPY_V01`].
const FOO_V02: &str = "Foo/Foo v02.cbz";

/// How `digest`'s fingerprint row says its file was read, where it has one.
fn read_as(library: &Library, digest: &str) -> Option<String> {
    use rusqlite::OptionalExtension;
    (library.conn())
        .query_row(
            "SELECT outcome FROM fingerprint WHERE sha256 = ?1",
            [digest],
            |r| r.get(0),
        )
        .optional()
        .unwrap_or_else(|e| panic!("{digest}'s fingerprint row: {e}"))
}

/// A move that gives a library with matching on files only a library with
/// matching off reached starts the passes as a scan's end does: the
/// fingerprint pass reads them and its idle end starts the match pass. Here
/// `More`, holding v02, is `Kids`', with matching off, so v02 has no prints.
/// Moved into `Manga` with no Scan after it, v02 is read and then looked up
/// in one listing; v01, under `Volumes` and its set as it was, is not. The
/// move sent again is refused and starts no pass, a pass with nothing changed
/// looks nothing up, and a second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_move_into_a_matching_library_reads_and_looks_up_what_it_brings() {
    let fixture = Fixture::new("match-pass-move-reads");
    let pages = |from: u64| pool(from).into_iter().map(page).collect::<Vec<_>>();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("ja", "raw"), COPY_V01, pages(20_000)),
            ("More", ("ja", "raw"), FOO_V02, pages(21_000)),
        ],
    );
    let (v01, v02) = (paths[COPY_V01].clone(), paths[FOO_V02].clone());
    let (manga, kids, more) = {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library (name, match_by_content) VALUES ('Kids', 0)",
            [],
        )
        .expect("makes Kids, matching off");
        let kids = conn.last_insert_rowid();
        let id = |sql: &str| -> i64 { conn.query_row(sql, [], |r| r.get(0)).expect(sql) };
        let manga = id("SELECT id FROM library WHERE name = 'Manga'");
        let more = id("SELECT id FROM root WHERE path LIKE '%/More'");
        conn.execute(
            "UPDATE library_root SET library_id = ?1 WHERE library_id = ?2 AND root_id = ?3",
            [kids, manga, more],
        )
        .expect("More is Kids'");
        conn.execute("DELETE FROM fingerprint WHERE sha256 = ?1", [&v02])
            .expect("v02 unread");
        derive::derive(&conn).expect("derives");
        (manga, kids, more)
    };
    let watched = Watched::over(&library, &fixture);
    kicked(&watched.state);
    assert_eq!(
        (read_as(&library, &v02), marked(&library)),
        (None, vec![v01.clone()]),
        "the fixture: v02 unread, v01 alone looked up"
    );
    let path = format!("/api/library/roots/{more}/move");
    let body = serde_json::json!({ "from": kids, "library": manga });
    let (listed, looked) = watched.counted();

    let status = watched
        .pressed(axum::http::Method::POST, &path, &body)
        .await;

    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(
        (
            read_as(&library, &v02),
            watched.counted().0,
            watched.looked_up_since(looked)
        ),
        (Some("whole".to_owned()), listed + 1, vec![v02.clone()]),
        "v02 read whole, then one listing: v02 looked up alone"
    );
    assert_eq!(marked(&library), in_order([&v01, &v02]), "both marked");
    watched
        .pressed_again(axum::http::Method::POST, &path, &body)
        .await;
    a_pass_does_nothing(&watched.state, &watched.seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// Remove from this library starts the pass once its derive has committed.
/// `Kids` and `Manga` each hold `Volumes` and `More`, so v01b is v01's
/// spare; with Volumes removed from Kids and no Scan after it, v01b is Kids'
/// edition of its own and is looked up, v01 is looked up again as its set now
/// holds a copy, and the two are paired, as Manga reaches both. The unlink
/// sent again is refused and starts no pass, a pass with nothing changed looks
/// nothing up, and a second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unlink_starts_the_pass() {
    let fixture = Fixture::new("match-pass-unlink-starts");
    let (library, v01, v01b, shelves) = a_copy_in_each_directory(&fixture);
    {
        let conn = library.conn();
        for dir in [shelves.volumes, shelves.more] {
            conn.execute(
                "INSERT INTO library_root (library_id, root_id) VALUES (?1, ?2)",
                [shelves.kids, dir],
            )
            .expect("Kids holds the directory");
        }
        derive::derive(&conn).expect("derives");
    }
    let watched = Watched::over(&library, &fixture);
    kicked(&watched.state);
    assert_eq!(
        (members_and_spares(&library), marked(&library)),
        (
            (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
            vec![v01.clone()]
        ),
        "the fixture: v01 shown and looked up, v01b its spare"
    );
    let path = format!(
        "/api/library/libraries/{}/dirs/{}",
        shelves.kids, shelves.volumes
    );
    let body = serde_json::Value::Null;
    let (listed, looked) = watched.counted();

    let status = watched
        .pressed(axum::http::Method::DELETE, &path, &body)
        .await;

    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(
        (watched.counted().0, watched.looked_up_since(looked)),
        (listed + 2, in_order([&v01, &v01b])),
        "two listings: v01b looked up, and v01 again, then nothing after the pass's own derive"
    );
    assert_eq!(
        (
            members_and_spares(&library),
            marked(&library),
            paired(&library)
        ),
        (
            (
                vec![
                    ("ja".to_owned(), v01.clone()),
                    ("ja-2".to_owned(), v01b.clone())
                ],
                vec![]
            ),
            in_order([&v01, &v01b]),
            vec![pair_of(&v01, &v01b)]
        ),
        "each copy an edition, marked and paired"
    );
    watched
        .pressed_again(axum::http::Method::DELETE, &path, &body)
        .await;
    a_pass_does_nothing(&watched.state, &watched.seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// Adding a directory another library holds starts the pass once its derive
/// has committed. With `More` linked into `Kids` and no Scan after it, v01b
/// is Kids' edition of its own and is looked up, v01 is looked up again as its
/// set now holds a copy, and the two are paired, as `Manga` reaches both. The
/// link sent again is refused and starts no pass, a pass with nothing changed
/// looks nothing up, and a second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_link_starts_the_pass() {
    let fixture = Fixture::new("match-pass-link-starts");
    let (library, v01, v01b, shelves) = a_copy_in_each_directory(&fixture);
    let more: String = (library.conn())
        .query_row("SELECT path FROM root WHERE id = ?1", [shelves.more], |r| {
            r.get(0)
        })
        .expect("More's path");
    let watched = Watched::over(&library, &fixture);
    kicked(&watched.state);
    assert_eq!(
        (members_and_spares(&library), marked(&library)),
        (
            (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
            vec![v01.clone()]
        ),
        "the fixture: v01 shown and looked up, v01b its spare"
    );
    let path = format!("/api/library/libraries/{}/dirs", shelves.kids);
    let body = serde_json::json!({ "path": more });
    let (listed, looked) = watched.counted();

    let status = watched
        .pressed(axum::http::Method::POST, &path, &body)
        .await;

    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(
        (watched.counted().0, watched.looked_up_since(looked)),
        (listed + 2, in_order([&v01, &v01b])),
        "two listings: v01b looked up, and v01 again, then nothing after the pass's own derive"
    );
    assert_eq!(
        (
            members_and_spares(&library),
            marked(&library),
            paired(&library)
        ),
        (
            (
                vec![
                    ("ja".to_owned(), v01.clone()),
                    ("ja-2".to_owned(), v01b.clone())
                ],
                vec![]
            ),
            in_order([&v01, &v01b]),
            vec![pair_of(&v01, &v01b)]
        ),
        "each copy an edition, marked and paired"
    );
    watched
        .pressed_again(axum::http::Method::POST, &path, &body)
        .await;
    a_pass_does_nothing(&watched.state, &watched.seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// Removing a library whose every directory another library holds starts the
/// pass once its derive has committed. `Manga` holds `Volumes` and `More`
/// and `Kids` holds More, so v01b is an edition of its own, looked up and
/// paired with v01. With Kids removed and no Scan after it, v01b is v01's
/// spare again and its mark is forgotten, and v01 is looked up again alone,
/// as its set holds no copy now; the pair stands. The removal sent again is
/// refused and starts no pass, a pass with nothing changed looks nothing up,
/// and a second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_library_removal_that_only_unlinks_starts_the_pass() {
    let fixture = Fixture::new("match-pass-library-removal-starts");
    let (library, v01, v01b, shelves) = a_copy_in_each_directory(&fixture);
    {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library_root (library_id, root_id) VALUES (?1, ?2)",
            [shelves.kids, shelves.more],
        )
        .expect("Kids holds More");
        derive::derive(&conn).expect("derives");
    }
    let watched = Watched::over(&library, &fixture);
    kicked(&watched.state);
    assert_eq!(
        (
            members_and_spares(&library),
            marked(&library),
            paired(&library)
        ),
        (
            (
                vec![
                    ("ja".to_owned(), v01.clone()),
                    ("ja-2".to_owned(), v01b.clone())
                ],
                vec![]
            ),
            in_order([&v01, &v01b]),
            vec![pair_of(&v01, &v01b)]
        ),
        "the fixture: each copy an edition, marked and paired"
    );
    let path = format!("/api/library/libraries/{}", shelves.kids);
    let body = serde_json::Value::Null;
    let (listed, looked) = watched.counted();

    let status = watched
        .pressed(axum::http::Method::DELETE, &path, &body)
        .await;

    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(
        (watched.counted().0, watched.looked_up_since(looked)),
        (listed + 1, vec![v01.clone()]),
        "one listing: v01 looked up alone"
    );
    assert_eq!(
        (
            members_and_spares(&library),
            marked(&library),
            paired(&library)
        ),
        (
            (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
            vec![v01.clone()],
            vec![pair_of(&v01, &v01b)]
        ),
        "v01b a spare again, its mark forgotten, the pair standing"
    );
    watched
        .pressed_again(axum::http::Method::DELETE, &path, &body)
        .await;
    a_pass_does_nothing(&watched.state, &watched.seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// The work holding `digest` as a member, by its slug.
fn slug_holding(library: &Library, digest: &str) -> String {
    (library.conn())
        .query_row(
            "SELECT w.slug FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id WHERE m.sha256 = ?1",
            [digest],
            |r| r.get(0),
        )
        .unwrap_or_else(|e| panic!("the work holding {digest}: {e}"))
}

/// A pick, its Undo and Remove this directory each start the passes once
/// their derive has committed, so the copy each leaves shown is looked up and
/// marked with no Scan. Over [`a_copy_in_each_directory`], a pick of v01b
/// shows it, its Undo shows v01 again, and Volumes removed leaves v01b shown:
/// after each, one listing looks that copy up alone, and no other is marked.
/// Sent again, each looks nothing up: the pick changes nothing, and the Undo
/// and the removal are refused and start no pass. A pass with nothing changed
/// looks nothing up, and a second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_pick_its_undo_and_a_directory_removal_start_the_pass() {
    let fixture = Fixture::new("match-pass-pick-and-removal-start");
    let (library, v01, v01b, shelves) = a_copy_in_each_directory(&fixture);
    let watched = Watched::over(&library, &fixture);
    kicked(&watched.state);
    assert_eq!(
        (members_and_spares(&library), marked(&library)),
        (
            (vec![("ja".to_owned(), v01.clone())], vec![v01b.clone()]),
            vec![v01.clone()]
        ),
        "the fixture: v01 shown and looked up, v01b its spare"
    );
    let pick = format!("/api/library/copies/{v01b}/pick");
    let presses = [
        (
            "pick v01b",
            axum::http::Method::POST,
            pick.clone(),
            serde_json::json!({ "work": slug_holding(&library, &v01), "edition": "ja" }),
        ),
        (
            "undo the pick",
            axum::http::Method::DELETE,
            pick,
            serde_json::Value::Null,
        ),
        (
            "remove Volumes",
            axum::http::Method::DELETE,
            format!("/api/library/roots/{}", shelves.volumes),
            serde_json::Value::Null,
        ),
    ];
    let mut pressed = Vec::new();
    let mut again = Vec::new();

    for (name, method, path, body) in presses {
        let (listed, looked) = watched.counted();
        let status = watched.pressed(method.clone(), &path, &body).await;
        pressed.push((
            name,
            status.as_u16(),
            watched.counted().0 - listed,
            watched.looked_up_since(looked),
            members_and_spares(&library),
            marked(&library),
        ));
        let (listed, looked) = watched.counted();
        let status = watched.pressed(method, &path, &body).await;
        again.push((
            name,
            status.as_u16(),
            watched.counted().0 - listed,
            watched.looked_up_since(looked),
        ));
    }

    let shown = |member: &str, spares: &[&String]| {
        (
            vec![("ja".to_owned(), member.to_owned())],
            spares
                .iter()
                .map(|spare| (*spare).clone())
                .collect::<Vec<_>>(),
        )
    };
    assert_eq!(
        pressed,
        [
            (
                "pick v01b",
                200,
                1,
                vec![v01b.clone()],
                shown(&v01b, &[&v01]),
                vec![v01b.clone()]
            ),
            (
                "undo the pick",
                200,
                1,
                vec![v01.clone()],
                shown(&v01, &[&v01b]),
                vec![v01.clone()]
            ),
            (
                "remove Volumes",
                200,
                1,
                vec![v01b.clone()],
                shown(&v01b, &[]),
                vec![v01b.clone()]
            ),
        ],
        "each press: one listing, the copy it shows looked up and alone marked"
    );
    assert_eq!(
        again,
        [
            ("pick v01b", 200, 1, vec![]),
            ("undo the pick", 404, 0, vec![]),
            ("remove Volumes", 404, 0, vec![]),
        ],
        "each sent again: nothing looked up"
    );
    a_pass_does_nothing(&watched.state, &watched.seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// One volume under two spellings of its series, which fold to one name
/// (copies spec §4).
const SPACED_V05: &str = "Kaguya-sama Zunousen/Kaguya-sama Zunousen v05.cbz";
const UNDERSCORED_V05: &str = "Kaguya-sama_Zunousen/Kaguya-sama_Zunousen v05.cbz";

/// [`SPACED_V05`]'s English translation, in its own series.
const KAGUYA_EN_V05: &str = "Kaguya/Kaguya v05.cbz";

/// [`SPACED_V05`] in `A` and [`UNDERSCORED_V05`] in `B`, raw copies one bit
/// apart, beside [`KAGUYA_EN_V05`] in `Volumes`, scanned with the switch for
/// each copy an edition off. A first pass pairs A with B and with the English
/// volume, and its derive joins the two spellings onto the English volume's
/// work under one key, so the two originals become one set and neither raw's
/// mark holds. Answers the store and each file's digest by its path.
fn two_spellings_beside_a_translation(
    fixture: &Fixture,
) -> (Arc<Library>, BTreeMap<String, String>) {
    let art = pool(30_000);
    let pages = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    scanned_with_prints(
        fixture,
        &[
            ("A", ("ja", "raw"), SPACED_V05, pages(art.clone())),
            ("B", ("ja", "raw"), UNDERSCORED_V05, pages(nudged(&art, 1))),
            (
                "Volumes",
                ("en", "official"),
                KAGUYA_EN_V05,
                pages(nudged(&art, 1 << 32)),
            ),
        ],
    )
}

/// What [`matching_left`] reads once every pass over
/// [`two_spellings_beside_a_translation`] with each copy an edition has ended:
/// each two of the three files paired, each two editions aligned, each file
/// marked.
fn the_spellings_matched() -> (Vec<String>, Vec<String>, Vec<String>) {
    let aligned =
        |keys: &str| format!("kaguya-v05 {keys} solver Some(\"sound\") Some(40) Some(40)");
    (
        vec![
            format!("{SPACED_V05} + {UNDERSCORED_V05} at 1"),
            format!("{SPACED_V05} + {KAGUYA_EN_V05} at 1"),
            format!("{UNDERSCORED_V05} + {KAGUYA_EN_V05} at 1"),
        ],
        vec![aligned("en-ja"), aligned("en-ja-2"), aligned("ja-ja-2")],
        vec![
            SPACED_V05.to_owned(),
            UNDERSCORED_V05.to_owned(),
            KAGUYA_EN_V05.to_owned(),
        ],
    )
}

/// The pass looks up what its own derive makes due before it ends. With each
/// copy an edition, the first listing pairs A with B and with the English
/// volume, and its derive joins A and B into one set, so neither raw's mark
/// holds; the same pass lists again, looks both up, pairs B with the English
/// volume and aligns their editions. A pass after it, with nothing changed,
/// looks nothing up and writes nothing.
#[test]
fn a_pass_looks_up_what_its_own_derive_makes_due() {
    let fixture = Fixture::new("match-pass-own-derive-due");
    let (library, paths) = two_spellings_beside_a_translation(&fixture);
    each_copy_made_an_edition(&library);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let mut looked: Vec<String> = (seen.lock().expect("the digests looked up").iter())
        .map(|digest| path_of(&paths, digest))
        .collect();
    looked.sort();
    assert_eq!(
        looked,
        [
            SPACED_V05,
            SPACED_V05,
            UNDERSCORED_V05,
            UNDERSCORED_V05,
            KAGUYA_EN_V05
        ],
        "each raw looked up before the derive that joins them and again after it"
    );
    let (pairs, alignments, marks) = matching_left(&library, &paths);
    let (all_paired, all_aligned, all_marked) = the_spellings_matched();
    assert_eq!(pairs, all_paired, "each two files paired");
    assert_eq!(alignments, all_aligned, "each two editions aligned");
    assert_eq!(marks, all_marked, "each file marked");
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// The same files give the same pairs and alignments whatever was pressed
/// before: each copy an edition from the start and one pass, or a pass with
/// the switch off, whose derive makes B a spare of A, then the switch turned
/// on, which derives and starts the pass as the PATCH does.
#[test]
fn the_same_files_give_the_same_pairs_whatever_was_pressed_before() {
    let mut left = Vec::new();
    for (history, on_from_the_start) in [
        ("on from the start", true),
        ("switched on after a pass", false),
    ] {
        let fixture = Fixture::new(if on_from_the_start {
            "match-pass-press-order-on"
        } else {
            "match-pass-press-order-later"
        });
        let (library, paths) = two_spellings_beside_a_translation(&fixture);
        if on_from_the_start {
            each_copy_made_an_edition(&library);
        }
        let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());
        kicked(&state);
        if !on_from_the_start {
            each_copy_made_an_edition(&library);
            kicked(&state);
        }
        let (pairs, alignments, marks) = matching_left(&library, &paths);
        left.push((history, "pairs", pairs));
        left.push((history, "alignments", alignments));
        left.push((history, "marks", marks));
    }

    let (pairs, alignments, marks) = the_spellings_matched();
    assert_eq!(
        left,
        [
            ("on from the start", "pairs", pairs.clone()),
            ("on from the start", "alignments", alignments.clone()),
            ("on from the start", "marks", marks.clone()),
            ("switched on after a pass", "pairs", pairs),
            ("switched on after a pass", "alignments", alignments),
            ("switched on after a pass", "marks", marks),
        ]
    );
}

/// A Split and its Undo each start the passes once their derive has
/// committed. `A` and `B` hold two spellings of a volume, one bit apart: the
/// first pass pairs them at the bar, and its derive makes B's file, the mover,
/// a spare by content of A's, the host. Split, the mover is shown again and one
/// listing looks it up alone, the host's set being as when it was looked up.
/// Undo, one listing looks nothing up and forgets the spare's mark. Sent again,
/// the Split is refused and starts no pass and the Undo looks nothing up; a
/// pass with nothing changed looks nothing up, a second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_split_and_its_undo_start_the_pass() {
    let fixture = Fixture::new("match-pass-split-starts");
    let art = pool(30_000);
    let pages = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("A", ("ja", "raw"), SPACED_V05, pages(art.clone())),
            ("B", ("ja", "raw"), UNDERSCORED_V05, pages(nudged(&art, 1))),
        ],
    );
    let (host, mover) = (paths[SPACED_V05].clone(), paths[UNDERSCORED_V05].clone());
    let watched = Watched::over(&library, &fixture);
    // The pass pairs and joins them, and its listing after its own derive
    // forgets the mark of the file the join made a spare.
    kicked(&watched.state);
    let both_shown = || {
        let (mut members, spares) = members_and_spares(&library);
        members.sort();
        (members, spares)
    };
    let mut both = vec![
        ("ja".to_owned(), host.clone()),
        ("ja".to_owned(), mover.clone()),
    ];
    both.sort();
    let joined = (vec![("ja".to_owned(), host.clone())], vec![mover.clone()]);
    assert_eq!(
        (both_shown(), marked(&library), paired(&library)),
        (
            joined.clone(),
            vec![host.clone()],
            vec![pair_of(&host, &mover)]
        ),
        "the fixture: the mover a spare of the host's, the host alone marked, the two paired"
    );
    let id: i64 = (library.conn())
        .query_row("SELECT id FROM content_match", [], |r| r.get(0))
        .expect("the one pair");
    let path = format!("/api/library/matches/{id}/split");
    let presses = [
        (
            "split",
            axum::http::Method::POST,
            serde_json::json!({ "work": slug_holding(&library, &host), "edition": "ja" }),
        ),
        (
            "undo the split",
            axum::http::Method::DELETE,
            serde_json::Value::Null,
        ),
    ];
    let mut pressed = Vec::new();
    let mut again = Vec::new();

    for (name, method, body) in presses {
        let (listed, looked) = watched.counted();
        let status = watched.pressed(method.clone(), &path, &body).await;
        pressed.push((
            name,
            status.as_u16(),
            watched.counted().0 - listed,
            watched.looked_up_since(looked),
            both_shown(),
            marked(&library),
        ));
        let (listed, looked) = watched.counted();
        let status = watched.pressed(method, &path, &body).await;
        again.push((
            name,
            status.as_u16(),
            watched.counted().0 - listed,
            watched.looked_up_since(looked),
        ));
    }

    assert_eq!(
        pressed,
        [
            (
                "split",
                200,
                1,
                vec![mover.clone()],
                (both, vec![]),
                in_order([&host, &mover])
            ),
            ("undo the split", 200, 1, vec![], joined, vec![host.clone()]),
        ],
        "each press: one listing; the copy it shows marked, and only a spare's mark forgotten"
    );
    assert_eq!(
        again,
        [
            ("split", 404, 0, vec![]),
            ("undo the split", 200, 1, vec![])
        ],
        "each sent again: nothing looked up"
    );
    a_pass_does_nothing(&watched.state, &watched.seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// The pick history over [`two_copies_beside_a_nearer_translation`], over a
/// store of its own: a pass, a pick of `v01b` and a pass, the pick's undo,
/// then the switch and a pass.
fn with_a_pick() -> (Arc<Library>, BTreeMap<String, String>, Fixture) {
    let fixture = Fixture::new("match-pass-copies-translation-pick-control");
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());
    kicked(&state);
    picked_over(&library, &paths[COPY_V01B], &paths[COPY_V01]);
    kicked(&state);
    {
        let conn = library.conn();
        assert!(
            taiyaku_library::copies::drop_pick(&conn, &paths[COPY_V01B]).expect("drops the pick")
        );
        derive::derive(&conn).expect("derives the undo");
    }
    each_copy_made_an_edition(&library);
    kicked(&state);
    (library, paths, fixture)
}

/// [`two_copies_beside_a_nearer_translation`] with both copies unread while
/// a pass looks the translation up alone; then each copy is made an edition
/// and both are read, so both are due in the next listing, and the pair
/// `v01`'s lookup stores with the translation is not among the pairs that
/// listing reads as it lists.
fn both_copies_due_after_the_translation(
    library: &Library,
    paths: &BTreeMap<String, String>,
    state: &Arc<ServeState>,
) {
    let (v01, v01b) = (&paths[COPY_V01], &paths[COPY_V01B]);
    library
        .conn()
        .execute(
            "DELETE FROM fingerprint WHERE sha256 IN (?1, ?2)",
            [v01, v01b],
        )
        .expect("leaves both copies unread");
    kicked(state);
    assert_eq!(
        (paired(library), marked(library)),
        (Vec::new(), vec![paths[TRANSLATION_V01].clone()]),
        "the fixture: the translation looked up alone, before either copy is read"
    );
    each_copy_made_an_edition(library);
    let prints = the_three_prints();
    for copy in [COPY_V01, COPY_V01B] {
        plant_prints(&library.conn(), &paths[copy], &prints[copy]);
    }
}

/// The pairs the lookups store over [`both_copies_due_after_the_translation`]
/// before the closing, as [`matching_left`] names them: `v01` with the
/// translation and with its copy, `v01b` with neither more.
fn the_lookups_pairs() -> Vec<String> {
    [
        "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
        "Foo/Foo v01.cbz + Foo/Foo v01b.cbz at 1",
    ]
    .map(str::to_owned)
    .to_vec()
}

/// Both copies due in one listing, the translation looked up in an earlier
/// pass ([`both_copies_due_after_the_translation`]): `v01b`'s lookup misses
/// the pair `v01`'s stores with the translation, and the set's closing scores
/// `v01b` against it. The store ends as the pick and no-pick histories', pair
/// by pair with each V, alignment, mark, work, edition, member and spare,
/// each edition's joining pair among them. A pass with nothing changed looks
/// nothing up, scores nothing and writes nothing; a second derive writes
/// nothing.
#[test]
fn copies_due_in_one_listing_after_the_translation_end_paired_as_every_other_history() {
    let fixture = Fixture::new("match-pass-copies-together");
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let (no_pick, no_pick_paths, _no_pick_fixture) = with_no_pick();
    let (pick, pick_paths, _pick_fixture) = with_a_pick();

    both_copies_due_after_the_translation(&library, &paths, &state);
    let read_at = scored_pairs.lock().expect("the pairs scored").len();
    kicked(&state);

    assert_eq!(
        matching_left(&library, &paths),
        (the_three_pairs(), the_three_alignments(), the_three_files()),
        "each pair with its V, each alignment and each mark"
    );
    assert_eq!(
        scored_since(&scored_pairs, read_at, &paths),
        named(&[
            [COPY_V01, TRANSLATION_V01],
            [COPY_V01, COPY_V01B],
            [COPY_V01B, TRANSLATION_V01]
        ]),
        "each two of the three files scored once"
    );
    for (history, other, other_paths) in [
        ("the no-pick history's", &no_pick, &no_pick_paths),
        ("the pick history's", &pick, &pick_paths),
    ] {
        assert_eq!(
            matching_left(&library, &paths),
            matching_left(other, other_paths),
            "matching as {history}"
        );
        assert_eq!(
            the_library(&library.conn(), &paths),
            the_library(&other.conn(), other_paths),
            "each work, edition, member and spare as {history}"
        );
    }
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_copies_joined_to_their_translation(),
        "each work, edition, member and spare"
    );
    let scored = scored_pairs.lock().expect("the pairs scored").len();
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    assert_eq!(
        scored_pairs.lock().expect("the pairs scored").len(),
        scored,
        "a pass with nothing changed scores nothing"
    );
    a_second_derive_writes_nothing(&library);
}

/// Where [`a_cancel_before_the_set_is_closed`] cancels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CancelAt {
    /// As the listing's last lookup is stored, before the closing.
    TheLastLookup,
    /// As the closing scores `v01b` against the translation.
    TheClosing,
}

/// A cancel at `at` on the pass in which both copies are due
/// ([`both_copies_due_after_the_translation`]): the job ends cancelled with
/// the lookups' two pairs stored and the copies unmarked, since a copy's mark
/// waits for its set's closing. The next pass looks both copies up again,
/// scores only the pair neither stored, and the store ends as the no-pick
/// history's, pair by pair with each V, alignment by alignment, mark by mark,
/// and work, edition, member and spare. A pass with nothing changed looks
/// nothing up and writes nothing, and a second derive writes nothing.
fn a_cancel_before_the_set_is_closed(name: &str, at: CancelAt) {
    let fixture = Fixture::new(name);
    let (library, paths) = two_copies_beside_a_nearer_translation(&fixture);
    let (v01, v01b) = (paths[COPY_V01].clone(), paths[COPY_V01B].clone());
    let closing_pair = pair_of(&paths[TRANSLATION_V01], &v01b);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let served: Arc<OnceLock<Weak<ServeState>>> = Arc::default();
    // The lookups since the cancel was armed; none counts while it is not.
    let armed: Arc<Mutex<Option<usize>>> = Arc::default();
    let cancel = {
        let served = Arc::clone(&served);
        move || {
            if let Some(state) = served.get().and_then(Weak::upgrade)
                && let Some(job) = state.matches.job()
            {
                state.matches.cancel(&job);
            }
        }
    };
    let after_lookup = {
        let (seen, armed, cancel) = (Arc::clone(&seen), Arc::clone(&armed), cancel.clone());
        move |digest: &str| {
            seen.lock()
                .expect("the digests looked up")
                .push(digest.to_owned());
            let mut armed = armed.lock().expect("the cancel's count");
            if let Some(looked) = armed.as_mut() {
                *looked += 1;
                if at == CancelAt::TheLastLookup && *looked == 2 {
                    *armed = None;
                    cancel();
                }
            }
        }
    };
    let after_scoring = {
        let (scored_pairs, armed) = (Arc::clone(&scored_pairs), Arc::clone(&armed));
        move |a: &str, b: &str| {
            scored_pairs
                .lock()
                .expect("the pairs scored")
                .push((a.to_owned(), b.to_owned()));
            let mut armed = armed.lock().expect("the cancel's count");
            if at == CancelAt::TheClosing
                && armed.is_some()
                && (a.to_owned(), b.to_owned()) == closing_pair
            {
                *armed = None;
                cancel();
            }
        }
    };
    let settings = PassSettings {
        after_lookup: Some(Arc::new(after_lookup)),
        after_scoring: Some(Arc::new(after_scoring)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    assert!(served.set(Arc::downgrade(&state)).is_ok(), "set once");
    let (control, control_paths, _control_fixture) = with_no_pick();

    both_copies_due_after_the_translation(&library, &paths, &state);
    *armed.lock().expect("the cancel's count") = Some(0);
    kicked(&state);

    assert_eq!(
        state.matches.job().and_then(|job| job.ended()),
        Some(JobEnded::Cancelled(Step::Matching)),
        "the cancel stopped the pass"
    );
    assert_eq!(
        *armed.lock().expect("the cancel's count"),
        None,
        "the fixture: the cancel landed"
    );
    let (pairs, _, marks) = matching_left(&library, &paths);
    assert_eq!(
        (pairs, marks),
        (the_lookups_pairs(), vec![TRANSLATION_V01.to_owned()]),
        "the lookups' pairs stored, and the copies' marks waiting for the closing"
    );

    let (looked, read_at) = (
        seen.lock().expect("the digests looked up").len(),
        scored_pairs.lock().expect("the pairs scored").len(),
    );
    kicked(&state);

    let mut again = seen.lock().expect("the digests looked up")[looked..].to_vec();
    again.sort();
    assert_eq!(
        again,
        in_order([&v01, &v01b]),
        "the next pass looks both copies up again"
    );
    assert_eq!(
        scored_since(&scored_pairs, read_at, &paths),
        named(&[[COPY_V01B, TRANSLATION_V01]]),
        "and scores only the pair neither lookup stored"
    );
    assert_eq!(
        matching_left(&library, &paths),
        (the_three_pairs(), the_three_alignments(), the_three_files()),
        "each pair with its V, each alignment and each mark"
    );
    assert_eq!(
        matching_left(&library, &paths),
        matching_left(&control, &control_paths),
        "matching as the control's"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_library(&control.conn(), &control_paths),
        "each work, edition, member and spare as the control's"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// [`a_cancel_before_the_set_is_closed`], the cancel landing as the last
/// lookup of the listing is stored.
#[test]
fn a_cancel_as_the_lookups_end_leaves_the_copies_due_and_the_next_pass_pairs_them() {
    a_cancel_before_the_set_is_closed("match-pass-copies-cancel-lookups", CancelAt::TheLastLookup);
}

/// [`a_cancel_before_the_set_is_closed`], the cancel landing as the closing
/// scores its pair.
#[test]
fn a_cancel_during_the_closing_leaves_the_copies_due_and_the_next_pass_pairs_them() {
    a_cancel_before_the_set_is_closed("match-pass-copies-cancel-closing", CancelAt::TheClosing);
}

const FRENCH_V01: &str = "Baz/Baz v01.cbz";

/// [`two_copies_beside_a_nearer_translation`] with a French edition one bit
/// from `v01b` and five from `v01`: every vote `v01b` casts goes to it, and its
/// own to `v01b`, or to `v01` while `v01b` takes no part. Answers the store
/// and each file's digest by its path.
fn two_copies_beside_a_translation_and_a_french_edition(
    fixture: &Fixture,
) -> (Arc<Library>, BTreeMap<String, String>) {
    let prints = the_four_prints();
    scanned_with_prints(
        fixture,
        &[
            ("Raw", ("ja", "raw"), COPY_V01, prints[COPY_V01].clone()),
            ("Raw", ("ja", "raw"), COPY_V01B, prints[COPY_V01B].clone()),
            (
                "Volumes",
                ("en", "official"),
                TRANSLATION_V01,
                prints[TRANSLATION_V01].clone(),
            ),
            (
                "Francais",
                ("fr", "official"),
                FRENCH_V01,
                prints[FRENCH_V01].clone(),
            ),
        ],
    )
}

/// [`two_copies_beside_a_translation_and_a_french_edition`]'s prints, by path.
fn the_four_prints() -> BTreeMap<&'static str, Vec<PagePrint>> {
    let mut prints = the_three_prints();
    let art = pool(20_000);
    let french = nudged(&art, 0b1111 | 1 << 40)
        .into_iter()
        .map(page)
        .collect();
    prints.insert(FRENCH_V01, french);
    prints
}

/// The pairs both histories over
/// [`two_copies_beside_a_translation_and_a_french_edition`] end with, as
/// [`matching_left`] names them: every two files but the translation and the
/// French edition, whose votes name neither.
fn the_five_pairs() -> Vec<String> {
    [
        "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
        "Bar/Bar v01.cbz + Foo/Foo v01b.cbz at 1",
        "Baz/Baz v01.cbz + Foo/Foo v01.cbz at 1",
        "Baz/Baz v01.cbz + Foo/Foo v01b.cbz at 1",
        "Foo/Foo v01.cbz + Foo/Foo v01b.cbz at 1",
    ]
    .map(str::to_owned)
    .to_vec()
}

/// A pair a copy keeps while it takes no part reaches the other copy of its
/// set at the closing. With each copy an edition, `v01` is paired with the
/// translation while `v01b` is unread; `v01b` is looked up while `v01` is
/// unread, its votes going to the French edition; `v01` read again is looked
/// up, offered `v01b`'s partners, and the closing scores `v01b` against the
/// translation, which only `v01`'s kept pair links to the set. The store ends
/// as one pass over all four files leaves it, pair by pair with each V,
/// alignment, mark, work, edition, member and spare.
#[test]
fn a_pair_a_copy_kept_while_it_took_no_part_reaches_the_other_copy_at_the_closing() {
    let fixture = Fixture::new("match-pass-copies-kept-pair");
    let (library, paths) = two_copies_beside_a_translation_and_a_french_edition(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let control_fixture = Fixture::new("match-pass-copies-kept-pair-control");
    let (control, control_paths) =
        two_copies_beside_a_translation_and_a_french_edition(&control_fixture);
    let control_state =
        test_support::with_a_match_pass(Arc::clone(&control), &control_fixture, polling());
    each_copy_made_an_edition(&control);
    kicked(&control_state);
    let prints = the_four_prints();
    let unread = |copy: &str| {
        library
            .conn()
            .execute("DELETE FROM fingerprint WHERE sha256 = ?1", [&paths[copy]])
            .unwrap_or_else(|e| panic!("leaves {copy} unread: {e}"));
    };

    each_copy_made_an_edition(&library);
    unread(COPY_V01B);
    kicked(&state);
    unread(COPY_V01);
    plant_prints(&library.conn(), &paths[COPY_V01B], &prints[COPY_V01B]);
    kicked(&state);
    assert_eq!(
        matching_left(&library, &paths).0,
        [
            "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
            "Baz/Baz v01.cbz + Foo/Foo v01.cbz at 1",
            "Baz/Baz v01.cbz + Foo/Foo v01b.cbz at 1",
        ]
        .map(str::to_owned)
        .to_vec(),
        "the fixture: v01 paired with the translation, v01b with the French edition alone"
    );
    let read_at = scored_pairs.lock().expect("the pairs scored").len();
    plant_prints(&library.conn(), &paths[COPY_V01], &prints[COPY_V01]);
    kicked(&state);

    assert_eq!(
        matching_left(&library, &paths),
        matching_left(&control, &control_paths),
        "each pair with its V, each alignment and each mark as the control's"
    );
    assert_eq!(
        matching_left(&library, &paths).0,
        the_five_pairs(),
        "each pair with its V"
    );
    assert_eq!(
        scored_since(&scored_pairs, read_at, &paths),
        named(&[[COPY_V01, COPY_V01B], [COPY_V01B, TRANSLATION_V01]]),
        "v01 scored against its copy, and v01b against the translation at the closing"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_library(&control.conn(), &control_paths),
        "each work, edition, member and spare as the control's"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

const TRANSLATION_V01B: &str = "Bar/Bar v01b.cbz";

/// Copies on both sides of a translation: the raw `v01`, 23 pages of the art,
/// and `v01b`, all 40 of them 4 bits off; the English `Bar v01`, `v01`'s
/// pages 1 bit off, and `Bar v01b`, all 40 2 bits off; and a French edition 1
/// bit from `v01b`, which takes every vote `v01b` casts. A file of 23 pages
/// and one of 40 fall under the floor, so no pair links `v01` to `Bar v01b`
/// or `v01b` to `Bar v01`. Answers the store and each file's digest by its
/// path.
fn two_copy_sets_beside_a_french_edition(
    fixture: &Fixture,
) -> (Arc<Library>, BTreeMap<String, String>) {
    let prints = the_two_sets_prints();
    scanned_with_prints(
        fixture,
        &[
            ("Raw", ("ja", "raw"), COPY_V01, prints[COPY_V01].clone()),
            ("Raw", ("ja", "raw"), COPY_V01B, prints[COPY_V01B].clone()),
            (
                "Volumes",
                ("en", "official"),
                TRANSLATION_V01,
                prints[TRANSLATION_V01].clone(),
            ),
            (
                "Volumes",
                ("en", "official"),
                TRANSLATION_V01B,
                prints[TRANSLATION_V01B].clone(),
            ),
            (
                "Francais",
                ("fr", "official"),
                FRENCH_V01,
                prints[FRENCH_V01].clone(),
            ),
        ],
    )
}

/// [`two_copy_sets_beside_a_french_edition`]'s prints, by path.
fn the_two_sets_prints() -> BTreeMap<&'static str, Vec<PagePrint>> {
    let art = pool(20_000);
    let ordinary = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    BTreeMap::from([
        (COPY_V01, ordinary(art[..23].to_vec())),
        (COPY_V01B, ordinary(nudged(&art, 0b1111))),
        (TRANSLATION_V01, ordinary(nudged(&art[..23], 1 << 32))),
        (TRANSLATION_V01B, ordinary(nudged(&art, 1 << 32 | 1 << 33))),
        (FRENCH_V01, ordinary(nudged(&art, 0b1111 | 1 << 40))),
    ])
}

/// One history over [`two_copy_sets_beside_a_french_edition`], on a store of
/// its own.
struct History {
    library: Arc<Library>,
    paths: BTreeMap<String, String>,
    state: Arc<ServeState>,
    /// Each digest the pass has looked up.
    seen: Arc<Mutex<Vec<String>>>,
    _fixture: Fixture,
}

/// With each copy an edition, a pass with `later` unread, then, where they
/// are any, a pass once they are read.
fn two_sets_history(name: &str, later: &[&str]) -> History {
    let fixture = Fixture::new(name);
    let (library, paths) = two_copy_sets_beside_a_french_edition(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    each_copy_made_an_edition(&library);
    for file in later {
        (library.conn())
            .execute("DELETE FROM fingerprint WHERE sha256 = ?1", [&paths[*file]])
            .unwrap_or_else(|e| panic!("leaves {file} unread: {e}"));
    }
    kicked(&state);
    if !later.is_empty() {
        let prints = the_two_sets_prints();
        for file in later {
            plant_prints(&library.conn(), &paths[*file], &prints[*file]);
        }
        kicked(&state);
    }
    History {
        library,
        paths,
        state,
        seen,
        _fixture: fixture,
    }
}

/// The pairs every history over [`two_copy_sets_beside_a_french_edition`]
/// ends with, as [`matching_left`] names them: each copy with the English
/// copy of its length, and `v01b` with the French edition.
fn the_two_sets_pairs() -> Vec<String> {
    [
        "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
        "Bar/Bar v01b.cbz + Foo/Foo v01b.cbz at 1",
        "Baz/Baz v01.cbz + Foo/Foo v01b.cbz at 1",
    ]
    .map(str::to_owned)
    .to_vec()
}

/// What [`the_library`] reads at the end of every history over
/// [`two_copy_sets_beside_a_french_edition`]: one work, each raw copy joined
/// by its pair with the English copy of its length, and the French edition by
/// its pair with `v01b`.
fn the_two_sets_library() -> Vec<String> {
    [
        r#"bar-v01 Some(1.0)-None Some("en"): joined by [], members [Bar/Bar v01b.cbz], spares []"#,
        r#"bar-v01 Some(1.0)-None Some("en-2"): joined by [], members [Bar/Bar v01.cbz], spares []"#,
        r#"bar-v01 Some(1.0)-None Some("fr"): joined by [Baz/Baz v01.cbz + Foo/Foo v01b.cbz], members [Baz/Baz v01.cbz], spares []"#,
        r#"bar-v01 Some(1.0)-None Some("ja"): joined by [Bar/Bar v01b.cbz + Foo/Foo v01b.cbz], members [Foo/Foo v01b.cbz], spares []"#,
        r#"bar-v01 Some(1.0)-None Some("ja-2"): joined by [Bar/Bar v01.cbz + Foo/Foo v01.cbz], members [Foo/Foo v01.cbz], spares []"#,
    ]
    .map(str::to_owned)
    .to_vec()
}

/// The alignments every history over
/// [`two_copy_sets_beside_a_french_edition`] ends with, as
/// [`matching_left`] names them.
fn the_two_sets_alignments() -> Vec<String> {
    [
        r#"bar-v01 en-ja solver Some("sound") Some(40) Some(40)"#,
        r#"bar-v01 en-2-ja-2 solver Some("sound") Some(23) Some(23)"#,
        r#"bar-v01 fr-ja solver Some("sound") Some(40) Some(40)"#,
    ]
    .map(str::to_owned)
    .to_vec()
}

/// Copies due in one listing are paired at their set's closing with the other
/// copies of each file a pair links to the set: in H2, `v01b`'s votes go to
/// the French edition and `v01` is stored with `Bar v01` alone, so only that
/// offer pairs `v01b` with `Bar v01b`. H1 and H3 read the raw copies a pass
/// apart and all at once; the French edition waits with `v01b`, as a file
/// looked up while its votes' file is unread parts histories (O392). Each ends
/// alike per element; a pass with nothing changed and a second derive write
/// nothing.
#[test]
fn copies_due_in_one_listing_are_paired_with_the_copies_of_the_files_linked_to_their_set() {
    let histories = [
        (
            "H1",
            two_sets_history("match-pass-two-sets-h1", &[COPY_V01B, FRENCH_V01]),
        ),
        (
            "H2",
            two_sets_history("match-pass-two-sets-h2", &[COPY_V01, COPY_V01B, FRENCH_V01]),
        ),
        ("H3", two_sets_history("match-pass-two-sets-h3", &[])),
    ];
    let mut every: Vec<String> = [
        COPY_V01,
        COPY_V01B,
        TRANSLATION_V01,
        TRANSLATION_V01B,
        FRENCH_V01,
    ]
    .map(str::to_owned)
    .to_vec();
    every.sort();
    for (name, history) in &histories {
        let (pairs, alignments, marks) = matching_left(&history.library, &history.paths);
        assert_eq!(pairs, the_two_sets_pairs(), "{name}: each pair with its V");
        assert_eq!(
            alignments,
            the_two_sets_alignments(),
            "{name}: each alignment"
        );
        assert_eq!(marks, every, "{name}: each file marked");
        assert_eq!(
            the_library(&history.library.conn(), &history.paths),
            the_two_sets_library(),
            "{name}: each work, edition with the pair that joined it, member and spare"
        );
    }
    for (name, history) in &histories {
        a_pass_does_nothing(
            &history.state,
            &history.seen,
            &format!("{name}: a pass with nothing changed"),
        );
        a_second_derive_writes_nothing(&history.library);
    }
}

const QUX_V01: &str = "Qux/Qux v01.cbz";

/// Two raw volumes of two series, `Foo v01` and `Qux v01`, 4 bits apart,
/// beside `Foo`'s English translation, 1 bit from it, and a French edition 1
/// bit from `Qux`: each raw's votes go to its own neighbour, so no lookup
/// scores the two originals together, nor a raw with the other's neighbour,
/// until a rule makes them copies of one volume. Answers the store and each
/// file's digest by its path.
fn two_originals_a_rule_makes_copies(
    fixture: &Fixture,
) -> (Arc<Library>, BTreeMap<String, String>) {
    let art = pool(20_000);
    let ordinary = |hashes: Vec<PageHash>| hashes.into_iter().map(page).collect::<Vec<_>>();
    scanned_with_prints(
        fixture,
        &[
            ("Raw", ("ja", "raw"), COPY_V01, ordinary(art.clone())),
            (
                "Raw",
                ("ja", "raw"),
                QUX_V01,
                ordinary(nudged(&art, 0b1111)),
            ),
            (
                "Volumes",
                ("en", "official"),
                TRANSLATION_V01,
                ordinary(nudged(&art, 1 << 32)),
            ),
            (
                "Francais",
                ("fr", "official"),
                FRENCH_V01,
                ordinary(nudged(&art, 0b1111 | 1 << 40)),
            ),
        ],
    )
}

/// A rule giving `Qux`'s file `Foo`'s series, saved and derived.
fn qux_filed_as_foo(library: &Library) {
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Qux/', 'path', 'Foo')",
        [],
    )
    .expect("a rule giving Qux's file Foo's series");
    derive::derive(&conn).expect("derives the rule");
}

/// The pairs [`two_originals_a_rule_makes_copies`] ends with once the rule has
/// made the originals copies, as [`matching_left`] names them: every two files
/// but the translation and the French edition.
fn the_rule_pairs() -> Vec<String> {
    [
        "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
        "Bar/Bar v01.cbz + Qux/Qux v01.cbz at 1",
        "Baz/Baz v01.cbz + Foo/Foo v01.cbz at 1",
        "Baz/Baz v01.cbz + Qux/Qux v01.cbz at 1",
        "Foo/Foo v01.cbz + Qux/Qux v01.cbz at 1",
    ]
    .map(str::to_owned)
    .to_vec()
}

/// Two files a rule makes copies after both were looked up are looked up
/// again, each now beside a copy its mark does not name, and their set is
/// closed: the store ends with the pairs, marks and library of the history
/// that saved the rule before any lookup, and keeps the alignment Qux's join
/// wrote before the rule (O699). A pass with nothing changed looks nothing
/// up and writes nothing, and a second derive writes nothing.
#[test]
fn copies_a_rule_makes_after_their_lookups_are_paired_as_when_the_rule_came_first() {
    let control_fixture = Fixture::new("match-pass-rule-first");
    let (control, control_paths) = two_originals_a_rule_makes_copies(&control_fixture);
    let control_state =
        test_support::with_a_match_pass(Arc::clone(&control), &control_fixture, polling());
    qux_filed_as_foo(&control);
    each_copy_made_an_edition(&control);
    kicked(&control_state);
    let fixture = Fixture::new("match-pass-rule-later");
    let (library, paths) = two_originals_a_rule_makes_copies(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    kicked(&state);
    assert_eq!(
        matching_left(&library, &paths).0,
        [
            "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
            "Baz/Baz v01.cbz + Qux/Qux v01.cbz at 1"
        ],
        "the fixture: each raw paired with its own neighbour alone"
    );

    qux_filed_as_foo(&library);
    each_copy_made_an_edition(&library);
    let looked = seen.lock().expect("the digests looked up").len();
    kicked(&state);

    let mut again = seen.lock().expect("the digests looked up")[looked..].to_vec();
    again.sort();
    assert_eq!(
        again,
        in_order([&paths[COPY_V01], &paths[QUX_V01]]),
        "the two originals looked up again, and no other file"
    );
    assert_eq!(
        matching_left(&library, &paths).0,
        the_rule_pairs(),
        "each pair with its V"
    );
    let (pairs, alignments, marks) = matching_left(&library, &paths);
    let (control_pairs, control_alignments, control_marks) =
        matching_left(&control, &control_paths);
    assert_eq!(
        (pairs, marks),
        (control_pairs, control_marks),
        "each pair with its V and each mark as the rule-first history's"
    );
    assert_eq!(
        (alignments, control_alignments),
        (
            vec![
                r#"baz-v01 fr-ja solver Some("sound") Some(40) Some(40)"#.to_owned(),
                r#"foo-v01 ja-ja-2 solver Some("sound") Some(40) Some(40)"#.to_owned()
            ],
            vec![r#"foo-v01 ja-ja-2 solver Some("sound") Some(40) Some(40)"#.to_owned()]
        ),
        "the copies' alignment in both, and the one Qux's join made before the rule"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_library(&control.conn(), &control_paths),
        "each work, edition with the pair that joined it, member and spare as the rule-first history's"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// A mark's other copies by path and the range it records, or `None`.
type MarkRead = Option<(Vec<String>, Option<(f64, f64)>)>;

/// Each looked-up file by path, with what its mark read.
fn marks_by_path(
    library: &Library,
    paths: &BTreeMap<String, String>,
) -> BTreeMap<String, MarkRead> {
    matches::looked_up(&library.conn(), fingerprint::VERSION, SCORER_VERSION)
        .expect("reads the marks")
        .into_iter()
        .map(|(digest, under)| {
            let read = under.map(|under| {
                let copies = under.copies.iter().map(|c| path_of(paths, c)).collect();
                (copies, under.range)
            });
            (path_of(paths, &digest), read)
        })
        .collect()
}

/// As [`copies_a_rule_makes_after_their_lookups_are_paired_as_when_the_rule_came_first`],
/// with the switch on before the first pass: the pass after the rule looks
/// the two originals up again, and the store ends with the rule-first history's
/// pairs, marks and library.
#[test]
fn copies_a_rule_makes_with_the_switch_on_are_paired_as_when_the_rule_came_first() {
    let control_fixture = Fixture::new("match-pass-switch-rule-first");
    let (control, control_paths) = two_originals_a_rule_makes_copies(&control_fixture);
    let control_state =
        test_support::with_a_match_pass(Arc::clone(&control), &control_fixture, polling());
    qux_filed_as_foo(&control);
    each_copy_made_an_edition(&control);
    kicked(&control_state);
    let fixture = Fixture::new("match-pass-switch-then-rule");
    let (library, paths) = two_originals_a_rule_makes_copies(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    each_copy_made_an_edition(&library);
    kicked(&state);
    assert_eq!(
        matching_left(&library, &paths).0,
        [
            "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
            "Baz/Baz v01.cbz + Qux/Qux v01.cbz at 1"
        ],
        "the fixture: each raw paired with its own neighbour alone"
    );

    qux_filed_as_foo(&library);
    let looked = seen.lock().expect("the digests looked up").len();
    kicked(&state);

    let mut again = seen.lock().expect("the digests looked up")[looked..].to_vec();
    again.sort();
    assert_eq!(
        again,
        in_order([&paths[COPY_V01], &paths[QUX_V01]]),
        "the two originals looked up again, and no other file"
    );
    let (pairs, _, marked) = matching_left(&library, &paths);
    let (control_pairs, _, control_marked) = matching_left(&control, &control_paths);
    assert_eq!(pairs, the_rule_pairs(), "each pair with its V");
    assert_eq!(
        pairs, control_pairs,
        "each pair as the rule-first history's"
    );
    assert_eq!(
        marked, control_marked,
        "each file marked as the rule-first history's"
    );
    assert_eq!(
        marks_by_path(&library, &paths),
        marks_by_path(&control, &control_paths),
        "each mark's copies and range as the rule-first history's"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        the_library(&control.conn(), &control_paths),
        "each work, edition with the pair that joined it, member and spare as the rule-first history's"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// A rule save starts the pass once its derive commits, as a scan's end
/// does: with the switch on, a save of the rule that makes the two originals
/// copies lists once and looks the two up again, with no Scan, then once
/// more after the pass's own derive, and each pair is the rule-first
/// history's. The rules saved again as stored list once
/// and look nothing up: nothing is written, each mark and pair stands, and
/// no job shows; a second derive writes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_rule_save_starts_the_pass_and_one_that_changes_nothing_looks_nothing_up() {
    let fixture = Fixture::new("match-pass-rule-save-starts");
    let (library, paths) = two_originals_a_rule_makes_copies(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let listings = Arc::new(AtomicUsize::new(0));
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        before_listing: Some(counting(&listings)),
        ..polling()
    };
    let state = with_both_passes(Arc::clone(&library), &fixture, settings);
    let router = test_support::authenticating(crate::build_router(Arc::clone(&state)), &library);
    let saved = |rules: serde_json::Value| {
        let (router, state) = (router.clone(), Arc::clone(&state));
        async move {
            let body = serde_json::json!({ "rules": rules });
            let status = (test_support::send_json(
                &router,
                axum::http::Method::PUT,
                "/api/library/rules",
                &body,
            )
            .await)
                .status();
            // Its idle end starts the match pass, which the caller waits for.
            assert!(
                state.fingerprints.settle(SETTLE),
                "the fingerprint pass ends"
            );
            status
        }
    };
    each_copy_made_an_edition(&library);
    kicked(&state);
    assert_eq!(
        matching_left(&library, &paths).0,
        [
            "Bar/Bar v01.cbz + Foo/Foo v01.cbz at 1",
            "Baz/Baz v01.cbz + Qux/Qux v01.cbz at 1"
        ],
        "the fixture: each raw paired with its own neighbour alone"
    );

    let looked = seen.lock().expect("the digests looked up").len();
    let listed = listings.load(Ordering::SeqCst);
    let mut rules = test_support::get_json(&router, "/api/library/rules").await["rules"].clone();
    rules
        .as_array_mut()
        .expect("the rules")
        .push(serde_json::json!({
            "ordinal": 99,
            "enabled": true,
            "kind": "prefix",
            "pattern": "Qux/",
            "match_on": "path",
            "set_series": "Foo",
        }));
    assert_eq!(saved(rules).await, axum::http::StatusCode::OK);
    assert!(state.matches.settle(SETTLE), "the match pass ends");
    let mut again = seen.lock().expect("the digests looked up")[looked..].to_vec();
    again.sort();
    assert_eq!(
        listings.load(Ordering::SeqCst),
        listed + 2,
        "the save that makes copies: one listing, and one after the pass's own derive"
    );
    assert_eq!(
        again,
        in_order([&paths[COPY_V01], &paths[QUX_V01]]),
        "the save that makes copies: the two originals looked up again, and no other file"
    );
    assert_eq!(
        matching_left(&library, &paths).0,
        the_rule_pairs(),
        "each pair with its V"
    );

    let looked = seen.lock().expect("the digests looked up").len();
    let listed = listings.load(Ordering::SeqCst);
    let rules = test_support::get_json(&router, "/api/library/rules").await["rules"].clone();
    assert_eq!(saved(rules).await, axum::http::StatusCode::OK);
    let answered = (
        changes(&library),
        lookups(&library),
        paired(&library),
        state.matches.job().map(|job| job.id),
    );
    assert!(state.matches.settle(SETTLE), "the match pass ends");
    assert_eq!(
        listings.load(Ordering::SeqCst),
        listed + 1,
        "the rules saved again as stored: one listing"
    );
    assert_eq!(
        seen.lock().expect("the digests looked up").len(),
        looked,
        "the rules saved again as stored: nothing is looked up"
    );
    assert_eq!(
        (
            changes(&library),
            lookups(&library),
            paired(&library),
            state.matches.job().map(|job| job.id)
        ),
        answered,
        "nothing is written, each mark and pair stands, and no job shows"
    );
    a_second_derive_writes_nothing(&library);
}

const RAW_V01_AS_A_RANGE: &str = "Oshinoko/Oshinoko v08-09.cbz";
const RAW_V01_03_AS_A_VOLUME: &str = "Oshinoko/Oshinoko v07.cbz";

/// `renames` under `fixture`'s directory `dir`, each from its first path to
/// its second, then the directory scanned again and the store derived, as a
/// scan's end derives.
pub(super) fn renamed(library: &Library, fixture: &Fixture, dir: &str, renames: &[(&str, &str)]) {
    let at = fixture.join(dir);
    for (from, to) in renames {
        std::fs::rename(at.join(from), at.join(to))
            .unwrap_or_else(|e| panic!("renames {from} to {to}: {e}"));
    }
    let conn = library.conn();
    let root = (scan::roots(&conn)
        .expect("lists the directories")
        .into_iter())
    .find(|root| root.path.ends_with(dir))
    .expect("the directory");
    scan::scan_root(&conn, &root).expect("scans it again");
    derive::derive(&conn).expect("derives the renames");
}

/// A file renamed into a range or out of one is looked up again by its new
/// shape. The raw volume first shelved as a range book of volumes 8 and 9 and
/// the raw range of three as volume 7 are each offered no file holding their
/// pages, and no pair is stored; renamed as [`a_raw_volume_beside_range_books`]
/// names them, each is looked up again, and the store ends as that fixture's
/// pass leaves it, pair, mark, work, edition, member and spare. A pass with
/// nothing changed looks nothing up and writes nothing; a second derive
/// writes nothing.
#[test]
fn a_file_renamed_into_a_range_or_out_of_one_is_looked_up_by_its_new_shape() {
    let fixture = Fixture::new("match-pass-renamed");
    let (library, shelved) =
        a_raw_volume_beside_range_books_as(&fixture, RAW_V01_AS_A_RANGE, RAW_V01_03_AS_A_VOLUME);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    kicked(&state);
    assert_eq!(
        (stored(&library).len(), marked(&library).len()),
        (0, 5),
        "the fixture: every file looked up, and no pair stored"
    );

    renamed(
        &library,
        &fixture,
        "Raw",
        &[
            (RAW_V01_AS_A_RANGE, RAW_V01),
            (RAW_V01_03_AS_A_VOLUME, RAW_V01_03),
        ],
    );
    let paths: BTreeMap<String, String> = (shelved.into_iter())
        .map(|(path, digest)| {
            let path = match path.as_str() {
                RAW_V01_AS_A_RANGE => RAW_V01.to_owned(),
                RAW_V01_03_AS_A_VOLUME => RAW_V01_03.to_owned(),
                _ => path,
            };
            (path, digest)
        })
        .collect();
    let looked = seen.lock().expect("the digests looked up").len();
    kicked(&state);

    let mut again = seen.lock().expect("the digests looked up")[looked..].to_vec();
    again.sort();
    assert_eq!(
        again,
        in_order([&paths[RAW_V01], &paths[RAW_V01_03]]),
        "the two renamed files looked up again, and no other"
    );
    assert_eq!(
        by_path(&paths, stored(&library).keys()),
        the_two_partners(),
        "the pairs stored"
    );
    let mut every: Vec<String> = paths.values().cloned().collect();
    every.sort();
    assert_eq!(marked(&library), every, "every file is looked up");
    assert_eq!(
        the_library(&library.conn(), &paths),
        each_raw_joined_to_its_english_work(),
        "each work, edition, member and spare"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// A range book numbered by hand is a single volume, and is looked up again
/// among single volumes: the raw range of two, set to volume 2 once every file
/// was looked up, is scored against the single volumes its votes name and
/// paired with those holding 40 of its 60 pages, under the bar. A pass with
/// nothing changed looks nothing up and writes nothing; a second derive
/// writes nothing.
#[test]
fn a_range_book_numbered_by_hand_is_looked_up_among_single_volumes() {
    let fixture = Fixture::new("match-pass-numbered-by-hand");
    let (library, paths) = a_raw_volume_beside_range_books(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored_pairs: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        after_scoring: Some(noting_pairs(&scored_pairs)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    kicked(&state);
    assert_eq!(
        by_path(&paths, stored(&library).keys()),
        the_two_partners(),
        "the fixture: each file paired with its translation alone"
    );

    let range = &paths[RAW_V01_02];
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET volume_hand = 2, volume = 2 WHERE id =
           (SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
             WHERE m.sha256 = ?1)",
        [range],
    )
    .expect("a person numbers the range book 2");
    derive::derive(&conn).expect("derives the number");
    drop(conn);
    let looked = seen.lock().expect("the digests looked up").len();
    let from = scored_pairs.lock().expect("the pairs scored").len();
    kicked(&state);

    assert_eq!(
        seen.lock().expect("the digests looked up")[looked..],
        [range.as_str()],
        "the range book looked up again, and no other file"
    );
    assert_eq!(
        scored_since(&scored_pairs, from, &paths),
        named(&[[RAW_V01_02, EN_V01], [RAW_V01_02, RAW_V01]]),
        "scored against the single volumes its votes name"
    );
    assert_eq!(
        matching_left(&library, &paths).0,
        [
            "Oshi/Oshi v01-03.cbz + Oshinoko/Oshinoko v01-03.cbz at 1",
            "Oshi/Oshi v01.cbz + Oshinoko/Oshinoko v01-02.cbz at 0.6666666666666666",
            "Oshi/Oshi v01.cbz + Oshinoko/Oshinoko v01.cbz at 1",
            "Oshinoko/Oshinoko v01-02.cbz + Oshinoko/Oshinoko v01.cbz at 0.6666666666666666",
        ],
        "each pair with its V"
    );
    assert_eq!(
        the_library(&library.conn(), &paths),
        [
            r#"oshi-v01 Some(1.0)-None Some("en"): joined by [], members [Oshi/Oshi v01.cbz], spares []"#,
            r#"oshi-v01 Some(1.0)-None Some("ja"): joined by [Oshi/Oshi v01.cbz + Oshinoko/Oshinoko v01.cbz], members [Oshinoko/Oshinoko v01.cbz], spares []"#,
            r#"oshi-v01-03 Some(1.0)-Some(3.0) Some("en"): joined by [], members [Oshi/Oshi v01-03.cbz], spares []"#,
            r#"oshi-v01-03 Some(1.0)-Some(3.0) Some("ja"): joined by [Oshi/Oshi v01-03.cbz + Oshinoko/Oshinoko v01-03.cbz], members [Oshinoko/Oshinoko v01-03.cbz], spares []"#,
            r#"oshinoko-v01-02 Some(2.0)-None Some("ja"): joined by [], members [Oshinoko/Oshinoko v01-02.cbz], spares []"#,
        ],
        "each work, edition, member and spare: the numbered book a single volume 2, joined to nothing under the bar"
    );
    a_pass_does_nothing(&state, &seen, "a pass with nothing changed");
    a_second_derive_writes_nothing(&library);
}

/// A mark that says nothing of the set and shape its lookup read, as
/// [`matches::store`] writes one, is looked up once more and marked with
/// them: each pair and mark ends as before, and the next pass looks nothing
/// up and writes nothing.
#[test]
fn a_mark_that_says_nothing_of_its_set_or_shape_is_looked_up_once_more() {
    let fixture = Fixture::new("match-pass-mark-saying-nothing");
    let (library, paths) = a_raw_volume_beside_range_books(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    kicked(&state);
    let before = (stored(&library), lookups(&library));
    let raw = &paths[RAW_V01];
    matches::store(
        &library.conn(),
        &[],
        raw,
        fingerprint::VERSION,
        SCORER_VERSION,
    )
    .expect("marks the raw volume saying nothing");
    let looked = seen.lock().expect("the digests looked up").len();
    kicked(&state);

    assert_eq!(
        seen.lock().expect("the digests looked up")[looked..],
        [raw.as_str()],
        "the raw volume looked up once more, and no other file"
    );
    assert_eq!(
        (stored(&library), lookups(&library)),
        before,
        "each pair and mark as before"
    );
    a_pass_does_nothing(&state, &seen, "the next pass");
}
