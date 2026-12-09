//! Loose chapters in the match pass, over scanned fixtures with planted
//! prints: a hash a pool gives two files is the same page in both, and a hash
//! drawn afresh is like no other, so which chapter pairs reach the floor, and
//! with which runs, is known by construction.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak, mpsc};
use std::time::Duration;

use taiyaku_core::{Direction, PageHash, PageRange};
use taiyaku_library::chapter_matches::{
    self, COPY_BAR, ChapterMark, FLOOR, IN_VOLUME_BAR, Kind, NewChapterPair,
};
use taiyaku_library::matches::BAR;
use taiyaku_library::progress::Step;
use taiyaku_library::{Library, scan};

use super::tests::{
    a_second_derive_writes_nothing, changes, counting, hash, kicked, noting_digests, noting_pairs,
    nudged, page, pair_of, plant_prints, polling, pool, renamed, scanned_with_prints,
    scanned_with_prints_in, spread, stored,
};
use super::{PassSettings, kick};
use crate::ServeState;
use crate::chapter_match::CHAPTER_SCORER_VERSION;
use crate::fingerprint::{self, PagePrint};
use crate::scan_jobs::JobEnded;
use crate::test_support::{self, Fixture, POLL, SETTLE};
use crate::volume_match::{self, Scored};

/// An ordinary page for each of `hashes`.
fn pages(hashes: &[PageHash]) -> Vec<PagePrint> {
    hashes.iter().copied().map(page).collect()
}

/// Every stored chapter pair, by its chapter and its other side.
fn chapter_pairs(library: &Library) -> BTreeMap<(String, String), NewChapterPair> {
    chapter_matches::pairs(&library.conn())
        .expect("reads the chapter pairs")
        .into_iter()
        .map(|pair| ((pair.new.chapter.clone(), pair.new.other.clone()), pair.new))
        .collect()
}

/// What the pass's scorer gives `x` and `y`, each a digest and its pages,
/// read right to left.
fn scored(x: (&str, &[PagePrint]), y: (&str, &[PagePrint])) -> Scored {
    let slots = |pages: &[PagePrint]| volume_match::slots(pages, Direction::RightToLeft);
    volume_match::score((x.0, &slots(x.1)), (y.0, &slots(y.1)))
}

/// Each pair `seen` holds, the smaller digest first, once.
fn each_once(seen: &Mutex<Vec<(String, String)>>) -> Vec<(String, String)> {
    let mut pairs: Vec<(String, String)> = (seen.lock().expect("the pairs scored").iter())
        .map(|(a, b)| pair_of(a, b))
        .collect();
    pairs.sort();
    pairs.dedup();
    pairs
}

const VOLUME_V01: &str = "Spy/Spy v01.cbz";
const VOLUME_V02: &str = "Spy/Spy v02.cbz";
const ORCHARD_C012: &str = "Spy/Spy c012.cbz";
const VESPER_C012: &str = "Spy x Family/Spy x Family c012.cbz";

/// Orchard's and Vesper Row's chapter 12 hold the same pages, in two directories,
/// and volume 2 holds them 4 bits off, among three decoy volumes. Each
/// chapter's twin is nearer each of its pages than volume 2 is, so votes
/// counted over chapters too, then kept to volume files, would leave a chapter
/// no leader; counted over volume files alone, each finds volume 2.
#[test]
fn a_chapters_twin_does_not_take_its_volumes_votes() {
    let fixture = Fixture::new("match-pass-chapter-twin");
    let art = pool(30_000)[..20].to_vec();
    let v02 = [
        &pool(31_000)[..20],
        &nudged(&art, 0xF)[..],
        &pool(32_000)[..20],
    ]
    .concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            (
                "Volumes",
                ("en", "official"),
                VOLUME_V01,
                pages(&pool(33_000)),
            ),
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            (
                "Volumes",
                ("en", "official"),
                "Spy/Spy v03.cbz",
                pages(&pool(34_000)),
            ),
            (
                "Volumes",
                ("en", "official"),
                "Spy/Spy v04.cbz",
                pages(&pool(35_000)),
            ),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            ("Vesper Row", ("en", "official"), VESPER_C012, pages(&art)),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let (orchard, vesper, volume) = (&paths[ORCHARD_C012], &paths[VESPER_C012], &paths[VOLUME_V02]);
    let pairs = chapter_pairs(&library);
    for chapter in [orchard, vesper] {
        let pair = (pairs.get(&(chapter.clone(), volume.clone())))
            .unwrap_or_else(|| panic!("{chapter} is paired with volume 2: {:?}", pairs.keys()));
        assert_eq!(
            pair.kind,
            Kind::Volume,
            "{chapter} is paired as a chapter in a volume"
        );
        assert!(
            pair.c >= IN_VOLUME_BAR,
            "{chapter} is inside volume 2: C {}",
            pair.c
        );
    }
    let twins = pairs
        .get(&pair_of(orchard, vesper))
        .expect("the twins are paired");
    assert_eq!(
        twins.kind,
        Kind::SameNumber,
        "the twins are paired by number"
    );
    assert!(twins.c >= COPY_BAR, "the twins are copies: C {}", twins.c);
}

/// Two directories hold the same pages in each pair: chapter 12 in both; 23.5
/// in one and 55.5 in the other, extras of two numbers; a pack of chapters 10
/// to 12 and chapter 10; 65 marked extra and 65. Only the chapter 12s are of
/// one number. `C9_Ch. 12` reads 12 though
/// `taiyaku_read::chapter_number` reads 9, and another series' chapter 12,
/// with pages of its own, is scored with each chapter 12 and stored with none.
#[test]
fn only_chapters_of_one_number_are_scored_against_each_other() {
    let fixture = Fixture::new("match-pass-chapter-numbers");
    let [twelve, extra, pack, marked, frieren] =
        [40_000, 41_000, 42_000, 43_000, 44_000].map(|from| pages(&pool(from)[..12]));
    let ours = |file| ("Ours", ("en", "official"), file);
    let theirs = |file| ("Theirs", ("en", "official"), file);
    let shelved = [
        (ours("Bisque/Bisque c012.cbz"), &twelve),
        (theirs("Bisque Doll/Bisque Doll c012.cbz"), &twelve),
        (theirs("Bisque Doll/C9_Ch. 12.cbz"), &twelve),
        (ours("Bisque/Bisque c023.5.cbz"), &extra),
        (theirs("Bisque Doll/Bisque Doll c055.5.cbz"), &extra),
        (ours("Bisque/Bisque c010-012.cbz"), &pack),
        (theirs("Bisque Doll/Bisque Doll c010.cbz"), &pack),
        (ours("Bisque/Bisque c065_extra.cbz"), &marked),
        (theirs("Bisque Doll/Bisque Doll c065.cbz"), &marked),
        (ours("Frieren/Frieren c012.cbz"), &frieren),
    ];
    let files: Vec<_> = (shelved.iter())
        .map(|&((dir, labels, file), prints)| (dir, labels, file, prints.clone()))
        .collect();
    let (library, paths) = scanned_with_prints(&fixture, &files);
    let looked: Arc<Mutex<Vec<String>>> = Arc::default();
    let seen: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&looked)),
        after_scoring: Some(noting_pairs(&seen)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let mut every: Vec<String> = paths.values().cloned().collect();
    every.sort();
    let mut looked = looked.lock().expect("the digests looked up").clone();
    looked.sort();
    assert_eq!(looked, every, "the fixture: each chapter takes part");
    let pair = |a: &str, b: &str| pair_of(&paths[a], &paths[b]);
    let scored = each_once(&seen);
    for (a, b) in [
        (
            "Bisque/Bisque c023.5.cbz",
            "Bisque Doll/Bisque Doll c055.5.cbz",
        ),
        (
            "Bisque/Bisque c010-012.cbz",
            "Bisque Doll/Bisque Doll c010.cbz",
        ),
        (
            "Bisque/Bisque c065_extra.cbz",
            "Bisque Doll/Bisque Doll c065.cbz",
        ),
    ] {
        assert!(
            !scored.contains(&pair(a, b)),
            "{a} and {b} are never scored"
        );
    }
    let twelves = [
        "Bisque/Bisque c012.cbz",
        "Bisque Doll/Bisque Doll c012.cbz",
        "Bisque Doll/C9_Ch. 12.cbz",
    ];
    for twelve in twelves {
        assert!(
            scored.contains(&pair("Frieren/Frieren c012.cbz", twelve)),
            "Frieren's chapter 12 is scored with {twelve}"
        );
    }
    let mut of_twelve = vec![
        pair(twelves[0], twelves[1]),
        pair(twelves[0], twelves[2]),
        pair(twelves[1], twelves[2]),
    ];
    of_twelve.sort();
    let stored: Vec<(String, String)> = chapter_pairs(&library).into_keys().collect();
    assert_eq!(
        stored, of_twelve,
        "the chapter 12s holding one set of pages are stored, and nothing else"
    );
}

/// Volume 2 and a copy of chapter 12 sit in directories of library Comics,
/// which matches by content, and chapter 12 in one of Manga: the Comics copy
/// pairs with the volume, and the Manga chapter, holding the same pages, with
/// neither.
#[test]
fn a_chapter_is_offered_no_file_of_a_library_it_does_not_share() {
    let fixture = Fixture::new("match-pass-chapter-libraries");
    let art = pool(50_000)[..20].to_vec();
    let v02 = [&pool(51_000)[..20], &art[..], &pool(52_000)[..20]].concat();
    let (library, paths) = scanned_with_prints_in(
        &fixture,
        &[
            (
                "Comics volumes",
                ("en", "official"),
                VOLUME_V02,
                pages(&v02),
            ),
            ("Comics chapters", ("en", "official"), VESPER_C012, pages(&art)),
            (
                "Manga chapters",
                ("en", "official"),
                ORCHARD_C012,
                pages(&art),
            ),
        ],
        &[("Comics volumes", "Comics"), ("Comics chapters", "Comics")],
    );
    let looked: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&looked)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let manga = &paths[ORCHARD_C012];
    assert!(
        looked
            .lock()
            .expect("the digests looked up")
            .contains(manga),
        "the fixture: the Manga chapter is looked up"
    );
    let pairs = chapter_pairs(&library);
    assert!(
        pairs.contains_key(&(paths[VESPER_C012].clone(), paths[VOLUME_V02].clone())),
        "the fixture: the Comics copy pairs with the volume holding its pages"
    );
    let naming: Vec<&(String, String)> = (pairs.keys())
        .filter(|(a, b)| a == manga || b == manga)
        .collect();
    assert!(
        naming.is_empty(),
        "no pair names the Manga chapter: {naming:?}"
    );
}

/// Chapter 1 pairs 12 of its 20 pages with volume 1 in two runs of 6 that
/// span 24 of the volume's pages, so C is 12/20 × 12/24, the f64 0.3 itself;
/// chapter 2 pairs 11 of 20 with volume 2 in runs of 6 and 5 spanning 23.
#[test]
fn a_chapter_pair_at_the_floor_is_stored_and_one_under_it_is_not() {
    let fixture = Fixture::new("match-pass-chapter-floor");
    let (one, two) = (pool(60_000), pool(61_000));
    let c001 = pages(&[&one[..12], &pool(62_000)[..8]].concat());
    let c002 = pages(&[&two[..11], &pool(63_000)[..9]].concat());
    let v01 = pages(
        &[
            &pool(64_000)[..10],
            &one[..6],
            &pool(65_000)[..12],
            &one[6..12],
            &pool(66_000)[..6],
        ]
        .concat(),
    );
    let v02 = pages(
        &[
            &pool(67_000)[..10],
            &two[..6],
            &pool(68_000)[..12],
            &two[6..11],
            &pool(69_000)[..7],
        ]
        .concat(),
    );
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, v01.clone()),
            ("Volumes", ("en", "official"), VOLUME_V02, v02.clone()),
            (
                "Chapters",
                ("en", "official"),
                "Spy/Spy c001.cbz",
                c001.clone(),
            ),
            (
                "Chapters",
                ("en", "official"),
                "Spy/Spy c002.cbz",
                c002.clone(),
            ),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let [first, second, in_one, in_two] = [
        "Spy/Spy c001.cbz",
        "Spy/Spy c002.cbz",
        VOLUME_V01,
        VOLUME_V02,
    ]
    .map(|path| paths[path].clone());
    let at = scored((&first, &c001), (&in_one, &v01));
    assert_eq!(
        (at.long_paired, at.span_b, at.c.to_bits()),
        (12, 24, FLOOR.to_bits()),
        "the fixture: 12 slots paired over 24, C exactly the floor"
    );
    let under = scored((&second, &c002), (&in_two, &v02));
    assert_eq!(
        (under.long_paired, under.span_b),
        (11, 23),
        "the fixture: 11 slots paired over 23"
    );
    assert!(
        under.c < FLOOR,
        "the fixture: C under the floor: {}",
        under.c
    );
    let pairs = chapter_pairs(&library);
    assert_eq!(
        pairs.get(&(first, in_one)).map(|pair| pair.c.to_bits()),
        Some(FLOOR.to_bits()),
        "chapter 1, at the floor, is stored"
    );
    assert!(
        !pairs.contains_key(&(second, in_two)),
        "chapter 2, under it, is not"
    );
}

/// Volume 1's 60 pages hold a spread at page 10, two slots, and chapter 1's
/// 20 pages at its pages 30 to 49, which are slots 31 to 50: the pair names
/// the volume's pages, and its runs go from the chapter's pages to them.
#[test]
fn a_chapter_pair_names_the_volume_pages_the_chapter_covers() {
    let fixture = Fixture::new("match-pass-chapter-pages");
    let art = pool(70_000)[..20].to_vec();
    let mut v01 = pages(&[&pool(71_000)[..30], &art[..], &pool(72_000)[..10]].concat());
    v01[10] = spread(73_000, hash(73_001), hash(73_002));
    let slots = volume_match::slots(&v01, Direction::RightToLeft);
    assert_eq!(
        (slots.hashes.len(), slots.hashes[31]),
        (61, art[0]),
        "the fixture: the spread is two slots, so page 30 is slot 31"
    );
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, v01),
            (
                "Chapters",
                ("en", "official"),
                "Spy/Spy c001.cbz",
                pages(&art),
            ),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let key = (paths["Spy/Spy c001.cbz"].clone(), paths[VOLUME_V01].clone());
    let pair = chapter_pairs(&library)
        .remove(&key)
        .expect("the chapter is paired with its volume");
    assert_eq!(
        (pair.volume_pages, pair.runs),
        (
            Some((30, 49)),
            vec![(PageRange::new(0, 19), PageRange::new(30, 49))]
        ),
        "the volume's pages 30 to 49, not its slots"
    );
}

/// Every row of `work`, `edition`, `member` and `content_match`, as text.
fn joined_rows(library: &Library) -> Vec<String> {
    let conn = library.conn();
    let mut rows = Vec::new();
    for table in ["work", "edition", "member", "content_match"] {
        let mut stmt = conn
            .prepare(&format!("SELECT * FROM {table} ORDER BY rowid"))
            .unwrap_or_else(|e| panic!("reads {table}: {e}"));
        let columns = stmt.column_count();
        let read: Vec<String> = stmt
            .query_map([], |r| {
                let values: Vec<String> = (0..columns)
                    .map(|at| r.get_ref(at).map(|value| format!("{value:?}")))
                    .collect::<Result<_, _>>()?;
                Ok(format!("{table}: {}", values.join(", ")))
            })
            .and_then(Iterator::collect)
            .unwrap_or_else(|e| panic!("reads {table}'s rows: {e}"));
        rows.extend(read);
    }
    rows
}

/// Chapter 12 sits whole in volume 2, and Vesper Row's chapter 12 is a copy of it:
/// all three pairs are stored at C 1.0, yet the pass derives nothing, and no
/// work, edition, member or volume pair changes.
#[test]
fn chapter_pairs_join_nothing_and_start_no_derive() {
    let fixture = Fixture::new("match-pass-chapter-no-derive");
    let art = pool(75_000)[..20].to_vec();
    let v02 = [&pool(76_000)[..20], &art[..], &pool(77_000)[..20]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            ("Vesper Row", ("en", "official"), VESPER_C012, pages(&art)),
        ],
    );
    let derives = Arc::new(AtomicUsize::new(0));
    let settings = PassSettings {
        while_deriving: Some(counting(&derives)),
        after_derive: Some(counting(&derives)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let before = joined_rows(&library);

    kicked(&state);

    let (orchard, vesper, volume) = (&paths[ORCHARD_C012], &paths[VESPER_C012], &paths[VOLUME_V02]);
    let mut figures: Vec<(String, String, f64)> = (chapter_pairs(&library).into_values())
        .map(|pair| (pair.chapter, pair.other, pair.c))
        .collect();
    figures.sort_by(|x, y| (&x.0, &x.1).cmp(&(&y.0, &y.1)));
    let (a, b) = pair_of(orchard, vesper);
    let mut expected = vec![
        (orchard.clone(), volume.clone(), 1.0),
        (vesper.clone(), volume.clone(), 1.0),
        (a, b, 1.0),
    ];
    expected.sort_by(|x, y| (&x.0, &x.1).cmp(&(&y.0, &y.1)));
    assert_eq!(figures, expected, "the fixture: each pair stored at C 1.0");
    assert_eq!(
        derives.load(Ordering::SeqCst),
        0,
        "the pass derived nothing"
    );
    assert_eq!(
        joined_rows(&library),
        before,
        "no work, edition, member or volume pair changed"
    );
    a_second_derive_writes_nothing(&library);
}

const RAW_V01: &str = "Oshinoko/Oshinoko v01.cbz";
const EN_V01: &str = "Oshi/Oshi v01.cbz";

/// Raw volume 1 and its translation 4 bits off, and three chapters each
/// holding a third of the raw's pages 2 bits off, on bits the translation
/// flips too: each chapter page is nearer both volumes' pages than they are to
/// each other's, so chapters counted among the volumes would take every vote
/// either volume casts. The volumes pair as they would alone.
#[test]
fn chapters_take_no_vote_from_a_volumes_partner() {
    let fixture = Fixture::new("match-pass-chapter-no-vote");
    let art: Vec<PageHash> = (80_000..80_060).map(hash).collect();
    let (raw, en, near) = (pages(&art), pages(&nudged(&art, 0xF)), nudged(&art, 0x3));
    let chapter_files = [
        "Oshinoko/Oshinoko c001.cbz",
        "Oshinoko/Oshinoko c002.cbz",
        "Oshinoko/Oshinoko c003.cbz",
    ];
    let mut files = vec![
        ("Raw", ("ja", "raw"), RAW_V01, raw.clone()),
        ("Volumes", ("en", "official"), EN_V01, en.clone()),
    ];
    for (file, third) in chapter_files.iter().zip(near.chunks(20)) {
        files.push(("Chapters", ("ja", "raw"), file, pages(third)));
    }
    let (library, paths) = scanned_with_prints(&fixture, &files);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let (raw_d, en_d) = (&paths[RAW_V01], &paths[EN_V01]);
    let chapters: Vec<&String> = chapter_files.iter().map(|file| &paths[*file]).collect();
    let in_raw = chapter_pairs(&library);
    for chapter in &chapters {
        assert!(
            in_raw
                .get(&((*chapter).clone(), raw_d.clone()))
                .is_some_and(|pair| pair.c >= IN_VOLUME_BAR),
            "the fixture: {chapter} is inside the raw"
        );
    }
    let alone = scored((raw_d, &raw), (en_d, &en));
    assert!(alone.v >= BAR, "the fixture: the two pair at the bar alone");
    let volume_pairs = stored(&library);
    assert_eq!(
        volume_pairs.get(&pair_of(raw_d, en_d)).map(|pair| pair.v),
        Some(alone.v),
        "the raw and its translation are paired as without the chapters"
    );
    let naming: Vec<&(String, String)> = (volume_pairs.keys())
        .filter(|(a, b)| chapters.contains(&a) || chapters.contains(&b))
        .collect();
    assert!(
        naming.is_empty(),
        "content_match names no chapter: {naming:?}"
    );
}

const RAW_C001: &str = "Oshinoko/Oshinoko c001.cbz";

/// Raw volume 1 and its translation 4 bits off, which pair at the bar, and
/// chapter 1 holding the raw's first 20 pages: answers the store and each
/// digest by path.
fn a_volume_pair_beside_a_chapter(fixture: &Fixture) -> (Arc<Library>, BTreeMap<String, String>) {
    let art: Vec<PageHash> = (81_000..81_060).map(hash).collect();
    scanned_with_prints(
        fixture,
        &[
            ("Raw", ("ja", "raw"), RAW_V01, pages(&art)),
            (
                "Volumes",
                ("en", "official"),
                EN_V01,
                pages(&nudged(&art, 0xF)),
            ),
            ("Chapters", ("ja", "raw"), RAW_C001, pages(&art[..20])),
        ],
    )
}

/// The volume pair at the bar is derived before the chapter due is scored or
/// stored: no derive reads a chapter, so a join waits on no chapter's lookup.
#[test]
fn a_volume_pair_at_the_bar_is_derived_before_a_chapter_is_looked_up() {
    let fixture = Fixture::new("match-pass-chapter-derive-first");
    let (library, paths) = a_volume_pair_beside_a_chapter(&fixture);
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let (scoring, deriving) = (Arc::clone(&events), Arc::clone(&events));
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&events)),
        after_scoring: Some(Arc::new(move |a: &str, b: &str| {
            scoring.lock().expect("the events").push(format!("{a} {b}"));
        })),
        while_deriving: Some(Arc::new(move || {
            deriving
                .lock()
                .expect("the events")
                .push("derive".to_owned());
        })),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let (raw, en, chapter) = (&paths[RAW_V01], &paths[EN_V01], &paths[RAW_C001]);
    assert!(
        stored(&library)
            .get(&pair_of(raw, en))
            .is_some_and(|pair| pair.v >= BAR),
        "the fixture: the volumes pair at the bar"
    );
    let events = events.lock().expect("the events").clone();
    let derive = (events.iter().position(|event| event == "derive"))
        .unwrap_or_else(|| panic!("the fixture: the volume pair is derived: {events:?}"));
    let chapter_first = (events
        .iter()
        .position(|event| event.contains(chapter.as_str())))
    .unwrap_or_else(|| panic!("the fixture: the chapter is looked up: {events:?}"));
    assert!(
        derive < chapter_first,
        "the derive comes before the chapter is scored or stored: {events:?}"
    );
}

/// With the chapter marks' table gone, the listing's chapter read fails: the
/// pass says so and lists no chapter, and still looks the volumes up and
/// stores their pair.
#[test]
fn a_chapter_read_that_fails_still_looks_the_volumes_up() {
    let fixture = Fixture::new("match-pass-chapter-read-fails");
    let (library, paths) = a_volume_pair_beside_a_chapter(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    (library.conn())
        .execute_batch("DROP TABLE chapter_lookup")
        .expect("drops the chapter marks' table");

    kicked(&state);

    let (raw, en) = (&paths[RAW_V01], &paths[EN_V01]);
    let mut looked = taken(&seen);
    looked.dedup();
    assert_eq!(
        looked,
        sorted([raw, en]),
        "the volumes are looked up, and no chapter"
    );
    assert!(
        stored(&library)
            .get(&pair_of(raw, en))
            .is_some_and(|pair| pair.v >= BAR),
        "the volumes' pair is stored at the bar"
    );
}

/// A pack of chapters 1 to 10, 50 pages, holds all 30 of volume 1's at its
/// pages 10 to 39, so the volume is the shorter side and goes first in the
/// scorer: the pair is stored from the pack's side, its runs from the pack's
/// pages, each slot and page count its own side's, and the volume's pages
/// named. A chapter longer than its volume anchors nothing, whatever its C.
#[test]
fn a_chapter_longer_than_its_volume_is_stored_from_its_own_side() {
    let fixture = Fixture::new("match-pass-chapter-longer");
    let volume = pool(90_000)[..30].to_vec();
    let pack = [&pool(91_000)[..10], &volume[..], &pool(92_000)[..10]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, pages(&volume)),
            (
                "Chapters",
                ("en", "official"),
                "Spy/Spy c001-010.cbz",
                pages(&pack),
            ),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let key = (
        paths["Spy/Spy c001-010.cbz"].clone(),
        paths[VOLUME_V01].clone(),
    );
    let pair = chapter_pairs(&library)
        .remove(&key)
        .expect("the pack is paired with the volume it holds");
    assert!(
        pair.kind == Kind::Volume && pair.c >= IN_VOLUME_BAR,
        "the fixture: the volume lies whole in the pack: {pair:?}"
    );
    assert_eq!(
        (
            pair.chapter_slots,
            pair.other_slots,
            pair.chapter_pages,
            pair.other_pages,
            pair.runs,
            pair.volume_pages,
        ),
        (
            50,
            30,
            50,
            30,
            vec![(PageRange::new(10, 39), PageRange::new(0, 29))],
            Some((0, 29)),
        ),
        "each figure on its own side, the runs from the pack's pages"
    );
    assert!(
        pair.chapter_slots > pair.other_slots,
        "stored as the longer side, which no anchor is"
    );
}

/// Each chapter looked up, by digest, with its mark.
fn marks(library: &Library) -> BTreeMap<String, ChapterMark> {
    chapter_matches::marks(&library.conn())
        .expect("reads the chapter marks")
        .into_iter()
        .collect()
}

/// `digest`'s prints taken out of the store: its file takes no part until
/// they are planted again.
fn held_back(library: &Library, digest: &str) {
    (library.conn())
        .execute("DELETE FROM fingerprint WHERE sha256 = ?1", [digest])
        .unwrap_or_else(|e| panic!("takes {digest}'s prints out: {e}"));
}

/// The digests `seen` holds, sorted, and `seen` emptied for the next pass.
fn taken(seen: &Mutex<Vec<String>>) -> Vec<String> {
    let mut looked = std::mem::take(&mut *seen.lock().expect("the digests looked up"));
    looked.sort();
    looked
}

/// `digests`, sorted.
fn sorted<const N: usize>(digests: [&String; N]) -> Vec<String> {
    let mut digests: Vec<String> = digests.into_iter().cloned().collect();
    digests.sort();
    digests
}

/// Settings noting into `seen` each digest looked up.
fn noting(seen: &Arc<Mutex<Vec<String>>>) -> PassSettings {
    PassSettings {
        after_lookup: Some(noting_digests(seen)),
        ..polling()
    }
}

const VOLUME_V03: &str = "Spy/Spy v03.cbz";
const X_C010: &str = "Spy/Spy c010.cbz";
const Y_C001: &str = "Spy/Spy c001.cbz";
const Z_C002: &str = "Spy/Spy c002.cbz";

/// Volume 1 holds chapter 1's 12 pages and chapter 2's 6, volume 3 holds
/// none, and volume 2 holds chapter 10's 20 pages but has no prints yet:
/// answers the store, each digest by path, and volume 2's pages.
fn three_chapters_beside_volumes(
    fixture: &Fixture,
) -> (Arc<Library>, BTreeMap<String, String>, Vec<PagePrint>) {
    let (x, y, z) = (
        pool(100_000)[..20].to_vec(),
        pool(101_000)[..12].to_vec(),
        pool(102_000)[..6].to_vec(),
    );
    let v01 = [
        &pool(103_000)[..10],
        &y[..],
        &pool(104_000)[..10],
        &z[..],
        &pool(105_000)[..10],
    ]
    .concat();
    let v02 = pages(&[&pool(106_000)[..10], &x[..], &pool(107_000)[..10]].concat());
    let (library, paths) = scanned_with_prints(
        fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, pages(&v01)),
            ("Volumes", ("en", "official"), VOLUME_V02, v02.clone()),
            (
                "Volumes",
                ("en", "official"),
                VOLUME_V03,
                pages(&pool(108_000)),
            ),
            ("Chapters", ("en", "official"), X_C010, pages(&x)),
            ("Chapters", ("en", "official"), Y_C001, pages(&y)),
            ("Chapters", ("en", "official"), Z_C002, pages(&z)),
        ],
    );
    held_back(&library, &paths[VOLUME_V02]);
    (library, paths, v02)
}

/// Pass 1 finds chapter 1 (12 slots) and chapter 2 (6) inside volume 1, and
/// chapter 10 inside no volume, since its volume 2 takes no part yet. Once
/// volume 2 takes part, pass 2 looks up volume 2 and the two chapters no
/// volume anchors, chapter 10 and chapter 2, too short to anchor, and stores
/// chapter 10 inside volume 2; chapter 1, anchored, is not looked up.
#[test]
fn a_new_volume_re_checks_the_chapters_no_volume_anchors() {
    let fixture = Fixture::new("match-pass-chapter-recheck");
    let (library, paths, v02) = three_chapters_beside_volumes(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    let [x, y, z, w, v, decoy] = [X_C010, Y_C001, Z_C002, VOLUME_V01, VOLUME_V02, VOLUME_V03]
        .map(|path| paths[path].clone());
    assert_eq!(
        taken(&seen),
        sorted([&x, &y, &z, &w, &decoy]),
        "the fixture: pass 1 looks up each file taking part"
    );
    let pairs = chapter_pairs(&library);
    for (chapter, slots) in [(&y, 12), (&z, 6)] {
        let pair = (pairs.get(&(chapter.clone(), w.clone())))
            .unwrap_or_else(|| panic!("the fixture: {chapter} pairs with volume 1"));
        assert!(
            pair.c >= IN_VOLUME_BAR && pair.chapter_slots == slots,
            "the fixture: {chapter}, of {slots} slots, is inside volume 1: {pair:?}"
        );
    }
    assert!(
        !pairs.keys().any(|(chapter, _)| *chapter == x),
        "the fixture: chapter 10 pairs with no volume yet: {:?}",
        pairs.keys()
    );

    plant_prints(&library.conn(), &v, &v02);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&v, &x, &z]),
        "volume 2 and the chapters no volume anchors are looked up"
    );
    assert!(
        chapter_pairs(&library)
            .get(&(x.clone(), v.clone()))
            .is_some_and(|pair| pair.c >= IN_VOLUME_BAR),
        "chapter 10 is stored inside volume 2"
    );
}

/// Chapter 1's pair with volume 1 planted under the bar, where a pair from
/// the floor up is still stored: it anchors nothing, so volume 2 arriving
/// looks chapter 1 up again beside the chapters no volume anchors.
#[test]
fn a_chapter_paired_with_its_volume_under_the_bar_is_re_checked_by_a_new_volume() {
    let fixture = Fixture::new("match-pass-chapter-under-the-bar");
    let (library, paths, v02) = three_chapters_beside_volumes(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    kicked(&state);
    let [x, y, z, w, v, decoy] = [X_C010, Y_C001, Z_C002, VOLUME_V01, VOLUME_V02, VOLUME_V03]
        .map(|path| paths[path].clone());
    assert_eq!(
        taken(&seen),
        sorted([&x, &y, &z, &w, &decoy]),
        "the fixture: pass 1 looks up each file taking part"
    );
    let under = f64::midpoint(FLOOR, IN_VOLUME_BAR);
    assert!((FLOOR..IN_VOLUME_BAR).contains(&under), "{under}");
    let planted = (library.conn())
        .execute(
            "UPDATE chapter_match SET c = ?1 WHERE chapter = ?2 AND other = ?3",
            rusqlite::params![under, y, w],
        )
        .expect("planting chapter 1's pair under the bar");
    assert_eq!(planted, 1, "the fixture: chapter 1 pairs with volume 1");

    plant_prints(&library.conn(), &v, &v02);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&v, &x, &y, &z]),
        "chapter 1, under the bar in volume 1, is looked up again"
    );
}

/// A chapter of library Comics that no volume anchors, its pages in a volume
/// of library Manga that takes part only from pass 2: pass 2 looks up the
/// volume alone.
#[test]
fn a_volume_in_a_library_the_chapter_does_not_share_re_checks_nothing() {
    let fixture = Fixture::new("match-pass-chapter-other-library");
    let art = pool(110_000)[..20].to_vec();
    let v02 = pages(&[&pool(111_000)[..20], &art[..], &pool(112_000)[..20]].concat());
    let (library, paths) = scanned_with_prints_in(
        &fixture,
        &[
            (
                "Comics volumes",
                ("en", "official"),
                VOLUME_V01,
                pages(&pool(113_000)),
            ),
            (
                "Comics chapters",
                ("en", "official"),
                ORCHARD_C012,
                pages(&art),
            ),
            ("Manga volumes", ("en", "official"), VOLUME_V02, v02.clone()),
        ],
        &[("Comics volumes", "Comics"), ("Comics chapters", "Comics")],
    );
    let (chapter, volume) = (&paths[ORCHARD_C012], &paths[VOLUME_V02]);
    held_back(&library, volume);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([chapter, &paths[VOLUME_V01]]),
        "the fixture: the chapter and the Comics volume are looked up"
    );
    assert!(
        chapter_pairs(&library).is_empty(),
        "the fixture: no volume anchors the chapter"
    );

    plant_prints(&library.conn(), volume, &v02);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(volume),
        "the Manga volume is looked up, and the Comics chapter is not"
    );
}

const OURS_C012: &str = "Bisque/Bisque c012.cbz";
const OURS_C013: &str = "Bisque/Bisque c013.cbz";
const OURS_MOVED: &str = "Bisque/Bisque - c013.cbz";
const THEIRS_C013: &str = "Bisque Doll/Bisque Doll c013.cbz";

/// The scan of directory `dir` sees a file renamed under it as a new one,
/// and the derive that follows hashes it as it writes the chapter into its
/// entry: `path`'s digest so taken, answered.
fn digest_once_read(library: &Library, dir: &str, path: &str) -> String {
    let conn = library.conn();
    let root = (scan::roots(&conn)
        .expect("lists the directories")
        .into_iter())
    .find(|root| root.path.ends_with(dir))
    .expect("the directory")
    .id;
    conn.query_row(
        "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root, path],
        |r| r.get::<_, Option<String>>(0),
    )
    .unwrap_or_else(|e| panic!("{path}'s entry: {e}"))
    .unwrap_or_else(|| panic!("the derive hashed {path}"))
}

/// Two directories hold the same pages, as chapter 12 in one and chapter 13
/// in the other, so the two are not scored against each other. Renamed to
/// 13, the same bytes, ours is looked up again and paired with theirs; moved
/// keeping its number, it is not looked up.
#[test]
fn a_rename_to_another_number_looks_the_chapter_up_again() {
    let fixture = Fixture::new("match-pass-chapter-rename");
    let art = pages(&pool(115_000)[..12]);
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Ours", ("en", "official"), OURS_C012, art.clone()),
            ("Theirs", ("en", "official"), THEIRS_C013, art),
        ],
    );
    let (ours, theirs) = (&paths[OURS_C012], &paths[THEIRS_C013]);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    let taking_part = |path: &str| {
        chapter_matches::chapters(&library.conn(), fingerprint::VERSION)
            .expect("lists the chapters")
            .into_iter()
            .map(|chapter| (chapter.sha256, chapter.rel_path, chapter.name.text()))
            .find(|(digest, _, _)| digest == ours)
            .is_some_and(|(_, at, reading)| at == path && reading.as_deref() == Some("13"))
    };

    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([ours, theirs]),
        "the fixture: each is looked up"
    );
    assert!(
        chapter_pairs(&library).is_empty(),
        "the fixture: chapters 12 and 13 are not scored against each other"
    );

    renamed(&library, &fixture, "Ours", &[(OURS_C012, OURS_C013)]);
    assert_eq!(
        &digest_once_read(&library, "Ours", OURS_C013),
        ours,
        "the fixture: the same bytes"
    );
    assert!(
        taking_part(OURS_C013),
        "the fixture: ours takes part as 13, its digest kept"
    );
    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(ours),
        "renamed to 13, ours is looked up again"
    );
    assert_eq!(
        chapter_pairs(&library).into_keys().collect::<Vec<_>>(),
        [pair_of(ours, theirs)],
        "the two chapter 13s are paired"
    );

    renamed(&library, &fixture, "Ours", &[(OURS_C013, OURS_MOVED)]);
    assert_eq!(
        &digest_once_read(&library, "Ours", OURS_MOVED),
        ours,
        "the fixture: the same bytes"
    );
    assert!(
        taking_part(OURS_MOVED),
        "the fixture: moved, ours takes part as 13 from its new path"
    );
    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "moved keeping its number, ours is not looked up"
    );
}

/// Chapter 1 sits whole in volume 1 beside a decoy volume. Its lookup and
/// pair are planted again under another scorer version, then under another
/// print version, with a pair with the decoy no lookup finds: each time it is
/// looked up again, the pair it finds is stored under this build's versions,
/// and the pair it does not find is gone.
#[test]
fn a_chapter_scored_under_another_version_is_looked_up_again() {
    let fixture = Fixture::new("match-pass-chapter-versions");
    let art = pool(120_000)[..20].to_vec();
    let v01 = pages(&[&pool(121_000)[..20], &art[..], &pool(122_000)[..20]].concat());
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, v01),
            (
                "Volumes",
                ("en", "official"),
                VOLUME_V02,
                pages(&pool(123_000)),
            ),
            ("Chapters", ("en", "official"), Y_C001, pages(&art)),
        ],
    );
    let [chapter, inside, decoy] = [Y_C001, VOLUME_V01, VOLUME_V02].map(|path| paths[path].clone());
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    let rows = || {
        (chapter_matches::pairs(&library.conn()).expect("reads the chapter pairs"))
            .into_iter()
            .map(|pair| {
                let versions = (pair.fingerprint_version, pair.scorer_version);
                (pair.new.chapter, pair.new.other, versions)
            })
            .collect::<Vec<_>>()
    };
    let current = (fingerprint::VERSION, CHAPTER_SCORER_VERSION);

    kicked(&state);

    taken(&seen);
    let found = chapter_pairs(&library)
        .remove(&(chapter.clone(), inside.clone()))
        .expect("the fixture: chapter 1 pairs with volume 1");
    assert!(found.c >= IN_VOLUME_BAR, "the fixture: {found:?}");
    for (what, versions) in [
        (
            "another scorer",
            (fingerprint::VERSION, CHAPTER_SCORER_VERSION + 1),
        ),
        (
            "another print",
            (fingerprint::VERSION + 1, CHAPTER_SCORER_VERSION),
        ),
    ] {
        let mark = ChapterMark {
            fingerprint_version: versions.0,
            scorer_version: versions.1,
            ..marks(&library)[&chapter].clone()
        };
        let stale = NewChapterPair {
            other: decoy.clone(),
            c: 0.5,
            ..found.clone()
        };
        chapter_matches::store(&library.conn(), &chapter, &[found.clone(), stale], &mark)
            .expect("plants a lookup under other versions");
        assert_eq!(
            rows(),
            [
                (chapter.clone(), inside.clone(), versions),
                (chapter.clone(), decoy.clone(), versions),
            ],
            "the fixture, {what}"
        );

        kicked(&state);

        assert_eq!(
            taken(&seen),
            std::slice::from_ref(&chapter),
            "{what}: the chapter is looked up again"
        );
        assert_eq!(
            rows(),
            [(chapter.clone(), inside.clone(), current)],
            "{what}: the pair found again is stored under this build's versions, the other gone"
        );
        let marked = &marks(&library)[&chapter];
        assert_eq!(
            (marked.fingerprint_version, marked.scorer_version),
            current,
            "{what}: marked under this build's versions"
        );
    }
}

/// With [`three_chapters_beside_volumes`]' volume 2 taking part from the
/// start, two passes after the first look nothing up, write nothing and show
/// no job, a chapter no volume anchors among them.
#[test]
fn a_pass_with_nothing_changed_looks_no_chapter_up_and_writes_nothing() {
    let fixture = Fixture::new("match-pass-chapter-idle");
    let (library, paths, v02) = three_chapters_beside_volumes(&fixture);
    plant_prints(&library.conn(), &paths[VOLUME_V02], &v02);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    let mut every: Vec<String> = paths.values().cloned().collect();
    every.sort();
    assert_eq!(taken(&seen), every, "the fixture: each file is looked up");
    assert_eq!(
        marks(&library).len(),
        3,
        "the fixture: each chapter is marked"
    );
    for stage in ["a second pass", "a third"] {
        let job = state.matches.job().map(|job| job.id);
        let before = (changes(&library), marks(&library), chapter_pairs(&library));

        kicked(&state);

        assert_eq!(
            taken(&seen),
            Vec::<String>::new(),
            "{stage}: nothing is looked up"
        );
        assert_eq!(
            (changes(&library), marks(&library), chapter_pairs(&library)),
            before,
            "{stage}: nothing is written, and each mark and pair stands"
        );
        assert_eq!(
            state.matches.job().map(|job| job.id),
            job,
            "{stage}: no job shows"
        );
    }
}

/// Chapter 12 sits in volume 2 and Vesper Row's chapter 12 is a copy of it. Vesper Row's
/// taking no part alone, with every volume still taking part, its mark is
/// forgotten and its pairs kept, and back, it alone is looked up. With
/// matching switched off, each chapter's mark is forgotten and its pairs
/// kept; switched on again, each is looked up. No pair stored is scored
/// again.
#[test]
fn a_chapter_leaving_the_library_is_forgotten_and_its_pairs_kept() {
    let fixture = Fixture::new("match-pass-chapter-leaves");
    let art = pool(125_000)[..20].to_vec();
    let v02 = [&pool(126_000)[..20], &art[..], &pool(127_000)[..20]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            ("Vesper Row", ("en", "official"), VESPER_C012, pages(&art)),
        ],
    );
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let scored: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scored)),
        ..noting(&seen)
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let matching = |on: bool| {
        (library.conn())
            .execute(
                "UPDATE library SET match_by_content = ?1 WHERE name = 'Manga'",
                [on],
            )
            .expect("switches matching");
    };

    kicked(&state);

    let (orchard, vesper, volume) = (&paths[ORCHARD_C012], &paths[VESPER_C012], &paths[VOLUME_V02]);
    let pairs = chapter_pairs(&library);
    assert_eq!(pairs.len(), 3, "the fixture: {:?}", pairs.keys());
    assert_eq!(
        marks(&library).into_keys().collect::<Vec<_>>(),
        sorted([orchard, vesper]),
        "the fixture: each chapter is marked"
    );
    taken(&seen);
    scored.lock().expect("the pairs scored").clear();

    held_back(&library, vesper);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "the fixture: nothing is looked up"
    );
    assert_eq!(
        marks(&library).into_keys().collect::<Vec<_>>(),
        std::slice::from_ref(orchard),
        "Vesper Row's taking no part alone, its mark is forgotten"
    );
    assert_eq!(chapter_pairs(&library), pairs, "and its pairs kept");

    plant_prints(&library.conn(), vesper, &pages(&art));
    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(vesper),
        "back, Vesper Row's alone is looked up, every volume's mark kept"
    );
    let rescored = each_once(&scored);
    assert!(
        (pairs.keys()).all(|(a, b)| !rescored.contains(&pair_of(a, b))),
        "no pair stored is scored again: {rescored:?}"
    );
    scored.lock().expect("the pairs scored").clear();

    matching(false);
    kicked(&state);

    assert_eq!(
        marks(&library),
        BTreeMap::new(),
        "switched off, each chapter's mark is forgotten"
    );
    assert_eq!(chapter_pairs(&library), pairs, "and its pairs kept");
    scored.lock().expect("the pairs scored").clear();

    matching(true);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([orchard, vesper, volume]),
        "switched on, each is looked up"
    );
    let again = each_once(&scored);
    let rescored: Vec<&(String, String)> = (pairs.keys())
        .filter(|(a, b)| again.contains(&pair_of(a, b)))
        .collect();
    assert!(
        rescored.is_empty(),
        "no pair stored is scored again: {rescored:?}"
    );
    assert_eq!(chapter_pairs(&library), pairs, "each pair stands");
    assert_eq!(
        marks(&library).into_keys().collect::<Vec<_>>(),
        sorted([orchard, vesper]),
        "each chapter is marked again"
    );
}

/// On one worker, a cancel lands while the first chapter's lookup scores its
/// first pair: that lookup is stored, and the next pass looks up the other
/// chapters and no file twice.
#[test]
fn a_cancelled_pass_resumes_without_looking_a_chapter_up_twice() {
    let fixture = Fixture::new("match-pass-chapter-resume");
    let files = ["Spy/Spy c001.cbz", "Spy/Spy c002.cbz", "Spy/Spy c003.cbz"];
    let mut shelved = vec![(
        "Volumes",
        ("en", "official"),
        VOLUME_V01,
        pages(&pool(130_000)),
    )];
    for (file, from) in files.iter().zip([131_000, 132_000, 133_000]) {
        shelved.push((
            "Chapters",
            ("en", "official"),
            file,
            pages(&pool(from)[..12]),
        ));
    }
    let (library, paths) = scanned_with_prints(&fixture, &shelved);
    let chapters: Vec<String> = files.iter().map(|file| paths[*file].clone()).collect();
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let served: Arc<OnceLock<Weak<ServeState>>> = Arc::default();
    let cancelling = {
        let (chapters, served) = (chapters.clone(), Arc::clone(&served));
        let cancelled = AtomicBool::new(false);
        move |a: &str, b: &str| {
            let a_chapter = chapters.iter().any(|chapter| chapter == a || chapter == b);
            if a_chapter
                && !cancelled.swap(true, Ordering::SeqCst)
                && let Some(state) = served.get().and_then(Weak::upgrade)
                && let Some(job) = state.matches.job()
            {
                state.matches.cancel(&job);
            }
        }
    };
    let settings = PassSettings {
        workers: 1,
        after_scoring: Some(Arc::new(cancelling)),
        ..noting(&seen)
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
    let looked: Vec<String> = seen.lock().expect("the digests looked up").clone();
    let looked_chapters: Vec<String> = (looked.iter())
        .filter(|digest| chapters.contains(digest))
        .cloned()
        .collect();
    assert_eq!(
        looked_chapters.len(),
        1,
        "one chapter looked up: {looked:?}"
    );
    assert_eq!(
        marks(&library).into_keys().collect::<Vec<_>>(),
        looked_chapters,
        "the lookup the cancel landed in is stored, and no other"
    );

    kicked(&state);

    let second = state.matches.job().expect("the second pass showed a job");
    assert_ne!(second.id, first.id, "the second pass has a job of its own");
    assert_eq!(
        second.ended(),
        Some(JobEnded::Finished),
        "and ran to its end"
    );
    let looked = taken(&seen);
    let mut distinct = looked.clone();
    distinct.dedup();
    assert_eq!(distinct, looked, "no file looked up twice");
    let mut every: Vec<String> = paths.values().cloned().collect();
    every.sort();
    assert_eq!(looked, every, "every file looked up");
    assert_eq!(
        marks(&library).into_keys().collect::<Vec<_>>(),
        sorted([&chapters[0], &chapters[1], &chapters[2]]),
        "each chapter marked"
    );

    kicked(&state);

    assert_eq!(
        state.matches.job().map(|job| job.id),
        Some(second.id),
        "with nothing due, a kick shows no job"
    );
}

/// A chapter of blank and solid pages casts no vote and is offered nothing:
/// it is looked up once, marked, and stores nothing, and is looked up again
/// only once a volume arrives in its library.
#[test]
fn a_chapter_with_no_informative_slot_is_looked_up_once() {
    let fixture = Fixture::new("match-pass-chapter-blank");
    let (blank, solid) = (PageHash([0; 4]), PageHash([u64::MAX; 4]));
    let empty: Vec<PageHash> = (0..10)
        .map(|at| if at % 2 == 0 { blank } else { solid })
        .collect();
    assert!(
        !empty.iter().any(|&slot| volume_match::informative(slot)),
        "the fixture: no slot is informative"
    );
    let v02 = pages(&pool(136_000));
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            (
                "Volumes",
                ("en", "official"),
                VOLUME_V01,
                pages(&pool(135_000)),
            ),
            ("Volumes", ("en", "official"), VOLUME_V02, v02.clone()),
            ("Chapters", ("en", "official"), Y_C001, pages(&empty)),
        ],
    );
    let [chapter, w, v] = [Y_C001, VOLUME_V01, VOLUME_V02].map(|path| paths[path].clone());
    held_back(&library, &v);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&chapter, &w]),
        "the chapter is looked up"
    );
    assert_eq!(
        marks(&library).into_keys().collect::<Vec<_>>(),
        std::slice::from_ref(&chapter),
        "and marked"
    );
    assert!(chapter_pairs(&library).is_empty(), "and stores nothing");

    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "with nothing changed, it is not looked up again"
    );

    plant_prints(&library.conn(), &v, &v02);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&chapter, &v]),
        "once volume 2 arrives, it is looked up again"
    );
    assert!(
        chapter_pairs(&library).is_empty(),
        "and still stores nothing"
    );

    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "then it is not looked up again"
    );
}

/// Volume 2 is looked up first, then chapter 12, inside it, takes part while
/// a rule save holds the job lock: the chapter is scored, and its pair and
/// mark are stored only once the lock is free.
#[test]
fn a_chapters_lookup_is_stored_once_the_job_lock_is_free() {
    let fixture = Fixture::new("match-pass-chapter-job-lock");
    let art = pool(138_000)[..20].to_vec();
    let v02 = [&pool(139_000)[..20], &art[..], &pool(137_000)[..20]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
        ],
    );
    let (chapter, volume) = (&paths[ORCHARD_C012], &paths[VOLUME_V02]);
    held_back(&library, chapter);
    let (scoring, scored) = mpsc::channel();
    let settings = PassSettings {
        after_scoring: Some(Arc::new(move |_: &str, _: &str| {
            let _ = scoring.send(());
        })),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    kicked(&state);
    assert_eq!(
        marks(&library),
        BTreeMap::new(),
        "the fixture: the chapter takes no part yet"
    );
    while scored.try_recv().is_ok() {}
    plant_prints(&library.conn(), chapter, &pages(&art));
    let held = test_support::holding_the_job(&state);

    kick(&state);
    scored
        .recv_timeout(SETTLE)
        .expect("the chapter is scored with its volume");
    std::thread::sleep(POLL * 4);

    let waiting = (
        marks(&library),
        chapter_pairs(&library),
        state.matches.settle(Duration::ZERO),
    );
    drop(held);
    assert!(state.matches.settle(SETTLE), "the pass ends");

    assert_eq!(
        waiting,
        (BTreeMap::new(), BTreeMap::new(), false),
        "(marks, pairs, ended) while the lock is held"
    );
    assert_eq!(
        marks(&library).into_keys().collect::<Vec<_>>(),
        std::slice::from_ref(chapter),
        "the chapter is marked once the lock is free"
    );
    assert!(
        chapter_pairs(&library)
            .get(&(chapter.clone(), volume.clone()))
            .is_some_and(|pair| pair.c >= IN_VOLUME_BAR),
        "and its pair with its volume stored"
    );
}

const SAME_C011: &str = "Spy/Spy c011.cbz";
const PACK_C001_010: &str = "Spy/Spy c001-010.cbz";

/// Chapter 11 holds exactly volume 1's 20 pages, its digest the larger, so the
/// scorer reads it second; a pack of 50 pages holds all 30 of volume 2's.
/// Both pairs reach the bar. When volume 3 arrives, chapter 11, no longer
/// than its volume, stays anchored, and the pack, longer than its volume, is
/// looked up again.
#[test]
fn a_chapter_no_longer_than_its_volume_is_anchored_and_one_longer_is_not() {
    let fixture = Fixture::new("match-pass-chapter-anchor-length");
    let (same, held) = (pool(140_000)[..20].to_vec(), pool(141_000)[..30].to_vec());
    let pack = [&pool(142_000)[..10], &held[..], &pool(143_000)[..10]].concat();
    let v03 = pages(&pool(144_000));
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Chapters", ("en", "official"), SAME_C011, pages(&same)),
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&held)),
            ("Volumes", ("en", "official"), VOLUME_V03, v03.clone()),
            ("Volumes", ("en", "official"), VOLUME_V01, pages(&same)),
            ("Chapters", ("en", "official"), PACK_C001_010, pages(&pack)),
        ],
    );
    let [eleven, in_one, packed, in_two, arriving] =
        [SAME_C011, VOLUME_V01, PACK_C001_010, VOLUME_V02, VOLUME_V03]
            .map(|path| paths[path].clone());
    held_back(&library, &arriving);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    taken(&seen);
    let pairs = chapter_pairs(&library);
    let figures = |chapter: &String, volume: &String| {
        (pairs.get(&(chapter.clone(), volume.clone())))
            .filter(|pair| pair.c >= IN_VOLUME_BAR)
            .map(|pair| (pair.chapter_slots, pair.other_slots))
    };
    assert!(
        eleven > in_one,
        "the fixture: chapter 11's digest is the larger"
    );
    assert_eq!(
        (figures(&eleven, &in_one), figures(&packed, &in_two)),
        (Some((20, 20)), Some((50, 30))),
        "the fixture: (chapter, volume) slots of each pair at the bar"
    );

    plant_prints(&library.conn(), &arriving, &v03);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&arriving, &packed]),
        "volume 3 and the pack are looked up, and chapter 11 is not"
    );
}

/// Chapter 1 sits in volume 1 of Manga, chapter 2 in volume 2 of Comics, and
/// the chapters' directory is in both libraries. Taken out of Comics, chapter
/// 2 shares no library with volume 2, which no longer anchors it, and it is
/// looked up again, chapter 1 not; once volume 1 takes no part, no listed
/// volume anchors either chapter, and both are looked up again.
#[test]
fn a_chapter_is_looked_up_again_once_its_volume_leaves_its_libraries() {
    let fixture = Fixture::new("match-pass-chapter-anchor-leaves");
    let (one, two) = (pool(145_000)[..12].to_vec(), pool(146_000)[..12].to_vec());
    let v01 = [&pool(147_000)[..10], &one[..], &pool(148_000)[..10]].concat();
    let v02 = [&pool(149_000)[..10], &two[..], &pool(150_000)[..10]].concat();
    let (library, paths) = scanned_with_prints_in(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, pages(&v01)),
            (
                "Comics volumes",
                ("en", "official"),
                VOLUME_V02,
                pages(&v02),
            ),
            ("Chapters", ("en", "official"), Y_C001, pages(&one)),
            ("Chapters", ("en", "official"), Z_C002, pages(&two)),
        ],
        &[("Comics volumes", "Comics")],
    );
    let [first, in_one, second, in_two] =
        [Y_C001, VOLUME_V01, Z_C002, VOLUME_V02].map(|path| paths[path].clone());
    let link = |sql: &str| {
        let conn = library.conn();
        let chapters = (scan::roots(&conn)
            .expect("lists the directories")
            .into_iter())
        .find(|root| root.path.ends_with("Chapters"))
        .expect("the chapters' directory")
        .id;
        conn.execute(sql, rusqlite::params![chapters])
            .expect("links the chapters' directory");
    };
    link(
        "INSERT INTO library_root (library_id, root_id)
         SELECT id, ?1 FROM library WHERE name = 'Comics'",
    );
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    taken(&seen);
    let pairs = chapter_pairs(&library);
    for (chapter, volume) in [(&first, &in_one), (&second, &in_two)] {
        assert!(
            (pairs.get(&(chapter.clone(), volume.clone())))
                .is_some_and(|pair| pair.c >= IN_VOLUME_BAR),
            "the fixture: {chapter} is inside {volume}"
        );
    }

    link(
        "DELETE FROM library_root
          WHERE root_id = ?1 AND library_id = (SELECT id FROM library WHERE name = 'Comics')",
    );
    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(&second),
        "out of Comics, chapter 2 is looked up again, and chapter 1 is not"
    );

    held_back(&library, &in_one);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&first, &second]),
        "with volume 1 taking no part, both chapters are looked up again"
    );
}
