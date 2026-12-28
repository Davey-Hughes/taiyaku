//! Loose chapters in the match pass, over scanned fixtures with planted
//! prints: a hash a pool gives two files is the same page in both, and a hash
//! drawn afresh is like no other, so which chapter pairs reach the floor, and
//! with which runs, is known by construction.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak, mpsc};
use std::time::Duration;

use taiyaku_core::{Direction, PageHash, PageRange};
use taiyaku_library::chapter_matches::{
    self, COPY_BAR, ChapterMark, FLOOR, IN_VOLUME_BAR, Kind, NewChapterPair,
};
use taiyaku_library::matches::{self, BAR, NewPair};
use taiyaku_library::progress::{Outcome, Step, Unwatched};
use taiyaku_library::{Library, derive, scan};

use super::tests::{
    a_second_derive_writes_nothing, changes, hash, kicked, noting_digests, noting_pairs, nudged,
    page, pair_of, plant_prints, polling, pool, renamed, scanned_with_prints,
    scanned_with_prints_in, spread, stored,
};
use super::{Hook, LineHook, PassSettings, kick, listed};
use crate::ServeState;
use crate::chapter_match::CHAPTER_SCORER_VERSION;
use crate::fingerprint::{self, PagePrint};
use crate::scan_jobs::{JobEnded, job_derive};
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

/// Orchard's and Vesper Row's chapter 12 hold the same pages, in two
/// directories, and volume 2 holds them 4 bits off, among three decoy volumes.
/// Each chapter's twin is nearer each of its pages than volume 2 is, so votes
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

    let (orchard, vesper, volume) = (
        &paths[ORCHARD_C012],
        &paths[VESPER_C012],
        &paths[VOLUME_V02],
    );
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

/// Chapter 12 in whole pages, and a copy of it as a strip whose pages 5 and 12
/// are each a run of three entries read as one page, hashed as the whole
/// pages are: 20 pages over 24 entries. The two pair at the copy bar; the row
/// keeps the strip's 24 entries, and its runs go round the joined pages, its
/// entries 5 to 7 and 14 to 16.
#[test]
fn a_strip_copy_of_a_chapter_is_stored_with_its_entry_count_and_no_joined_page_in_its_runs() {
    let fixture = Fixture::new("match-pass-chapter-strip");
    let art = pool(36_000)[..20].to_vec();
    let strip: Vec<PagePrint> = (art.iter().enumerate())
        .map(|(at, &hash)| match at {
            5 | 12 => PagePrint {
                height: 4_500,
                entries: 3,
                ..page(hash)
            },
            _ => page(hash),
        })
        .collect();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            ("Strip", ("en", "official"), VESPER_C012, strip),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let (whole, strip) = (&paths[ORCHARD_C012], &paths[VESPER_C012]);
    let pair = (chapter_pairs(&library).remove(&pair_of(whole, strip)))
        .expect("the strip copy pairs with the chapter");
    assert!(
        pair.kind == Kind::SameNumber && pair.c >= COPY_BAR,
        "the fixture: copies of one number, C {}",
        pair.c
    );
    // A pair of one number is stored with its smaller digest first.
    let strip_first = pair.chapter == *strip;
    let (whole_pages, strip_pages) = if strip_first {
        (pair.other_pages, pair.chapter_pages)
    } else {
        (pair.chapter_pages, pair.other_pages)
    };
    assert_eq!(
        (whole_pages, strip_pages),
        (20, 24),
        "the strip's entries, not its 20 pages"
    );
    let runs: Vec<(PageRange, PageRange)> = (pair.runs.iter())
        .map(|&(x, y)| if strip_first { (y, x) } else { (x, y) })
        .collect();
    let range = PageRange::new;
    assert_eq!(
        runs,
        [
            (range(0, 4), range(0, 4)),
            (range(6, 11), range(8, 13)),
            (range(13, 19), range(17, 23))
        ],
        "the chapter's pages to the strip's entries, round its joined pages"
    );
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
            (
                "Comics chapters",
                ("en", "official"),
                VESPER_C012,
                pages(&art),
            ),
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

/// A file the works hold: its work's volume, whether that work is an entry,
/// its edition's key, `member` or `spare`, and its digest.
type Held = (Option<f64>, bool, String, String, String);

/// Every file the works hold: the volumes' works by volume and then the
/// entries, each by edition key, its members in their order before its
/// spares.
fn held(library: &Library) -> Vec<Held> {
    (library.conn())
        .prepare(
            "SELECT w.volume, w.chapter_entry, e.key, 'member', m.sha256, 0, m.ordinal
               FROM member m JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
             UNION ALL
             SELECT w.volume, w.chapter_entry, e.key, 'spare', s.sha256, 1, 0
               FROM spare s JOIN edition e ON e.id = s.edition_id
               JOIN work w ON w.id = e.work_id
             ORDER BY 2, 1, 3, 6, 7, 5",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })?
            .collect()
        })
        .expect("reads the files the works hold")
}

/// A file volume `volume`'s work holds under `key`, as `how`.
fn in_volume(volume: f64, key: &str, how: &str, digest: &str) -> Held {
    (
        Some(volume),
        false,
        key.to_owned(),
        how.to_owned(),
        digest.to_owned(),
    )
}

/// A hook that records `event` each time it is asked.
fn noting_event(into: &Arc<Mutex<Vec<String>>>, event: &'static str) -> Hook {
    let into = Arc::clone(into);
    Arc::new(move || {
        into.lock().expect("the events").push(event.to_owned());
    })
}

/// A hook that records each line the pass says.
fn noting_lines(into: &Arc<Mutex<Vec<String>>>) -> LineHook {
    let into = Arc::clone(into);
    Arc::new(move |line: &str| {
        into.lock().expect("the lines").push(line.to_owned());
    })
}

/// Volume 2 holding chapter 12's 20 pages between 40 of its own, Orchard's
/// chapter 12 under `en`, the volume's key, and Vesper Row's, the same
/// pages, under `vesper`: answers the store and each digest by path.
fn chapter_12_twice_inside_volume_2(fixture: &Fixture) -> (Arc<Library>, BTreeMap<String, String>) {
    let art = pool(75_000)[..20].to_vec();
    let v02 = [&pool(76_000)[..20], &art[..], &pool(77_000)[..20]].concat();
    scanned_with_prints(
        fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            (
                "Vesper Row",
                ("vesper", "official"),
                VESPER_C012,
                pages(&art),
            ),
        ],
    )
}

/// Chapter 12 sits whole in volume 2, and Vesper Row's chapter 12, under a
/// key of its own, is a copy of it: all three pairs are stored at C 1.0.
/// Once the chapters are looked up the pass derives once, which places
/// Orchard's chapter as the volume file's spare under its key and Vesper
/// Row's as volume 2's edition `vesper`, so no entry holds a chapter 12.
#[test]
fn chapter_pairs_at_their_bars_derive_once_the_chapters_are_looked_up() {
    let fixture = Fixture::new("match-pass-chapter-derive");
    let (library, paths) = chapter_12_twice_inside_volume_2(&fixture);
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        before_listing: Some(noting_event(&events, "listing")),
        after_lookup: Some(noting_digests(&events)),
        while_deriving: Some(noting_event(&events, "derive")),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    let (orchard, vesper, volume) = (
        &paths[ORCHARD_C012],
        &paths[VESPER_C012],
        &paths[VOLUME_V02],
    );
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
    let mut events = events.lock().expect("the events").clone();
    // The two chapters are looked up side by side, in either order.
    if let Some(chapters) = events.get_mut(2..4) {
        chapters.sort();
    }
    let mut expected = vec!["listing".to_owned(), volume.clone()];
    expected.extend(sorted([orchard, vesper]));
    expected.extend(["derive", "listing"].map(str::to_owned));
    assert_eq!(
        events, expected,
        "the volume, then the chapters are looked up, then one derive, and the \
         pass lists again after it"
    );
    assert_eq!(
        held(&library),
        placed_in_volume_2(&paths),
        "volume 2 holds both chapter 12s, and no entry holds one"
    );
    a_second_derive_writes_nothing(&library);
}

/// The line the pass says after its chapter derive names the chapter pairs
/// that started it, the two that place a chapter apart from the one that links
/// the chapters as copies, and the chapters standing placed by their pages,
/// not pairs at the volumes' bar and files joined by content, which the derive
/// left as they were.
#[test]
fn a_chapter_derive_says_the_chapters_placed_by_their_pages() {
    let fixture = Fixture::new("match-pass-chapter-derive-line");
    let (library, _) = chapter_12_twice_inside_volume_2(&fixture);
    let lines: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_line: Some(noting_lines(&lines)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    assert_eq!(
        *lines.lock().expect("the lines"),
        [
            "stored 2 chapter pairs that place a chapter in a volume and 1 that links copies of a \
             chapter, then derived 2 series, 1 works, 2 editions and 2 members; 2 chapters placed \
             by their pages"
        ],
        "the pass said its chapter derive's line once"
    );
}

/// What volume 2's work holds once [`chapter_12_twice_inside_volume_2`]'s
/// chapters are placed by their pages: its own file under `en` with
/// Orchard's chapter 12 as its spare, and Vesper Row's as the member of its
/// edition `vesper`; and no entry holds a chapter 12.
fn placed_in_volume_2(paths: &BTreeMap<String, String>) -> [Held; 3] {
    [
        in_volume(2.0, "en", "member", &paths[VOLUME_V02]),
        in_volume(2.0, "en", "spare", &paths[ORCHARD_C012]),
        in_volume(2.0, "vesper", "member", &paths[VESPER_C012]),
    ]
}

/// Each chapter's mark and each stored volume pair, as the store holds them.
type MarksAndPairs = (
    BTreeMap<String, ChapterMark>,
    BTreeMap<(String, String), NewPair>,
);

/// Once the pass's derive has placed both chapter 12s in volume 2, the pass
/// lists once more and ends. Vesper Row's chapter 12, the member of volume
/// 2's edition `vesper`, is still listed as a chapter, so its mark, which its
/// placement rests on, stands; and it is no volume, so it is not looked up as
/// one: nothing is due, and no volume pair is written.
#[test]
fn a_chapter_the_pass_places_keeps_its_mark_and_the_pass_ends() {
    let fixture = Fixture::new("match-pass-chapter-placed-mark");
    let (library, paths) = chapter_12_twice_inside_volume_2(&fixture);
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let at_the_derive: Arc<Mutex<Option<MarksAndPairs>>> = Arc::default();
    let (reading, into) = (Arc::clone(&library), Arc::clone(&at_the_derive));
    let settings = PassSettings {
        after_lookup: Some(noting_digests(&events)),
        // Once the derive has let the connection go, and before the pass
        // lists again.
        after_derive: Some(Arc::new(move || {
            let read = (marks(&reading), stored(&reading));
            *into.lock().expect("the store at the derive") = Some(read);
        })),
        ..noting_steps(&events)
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    // Bounded, so a pass that keeps listing fails here rather than hanging.
    kicked(&state);

    let (orchard, vesper, volume) = (
        &paths[ORCHARD_C012],
        &paths[VESPER_C012],
        &paths[VOLUME_V02],
    );
    assert_eq!(
        held(&library),
        placed_in_volume_2(&paths),
        "the fixture: the pass's derive placed both chapter 12s in volume 2"
    );
    let events = events.lock().expect("the events").clone();
    let from_the_derive =
        (events.iter().position(|event| event == "derive")).map(|at| events[at..].to_vec());
    assert_eq!(
        from_the_derive,
        Some(["derive", "listing"].map(str::to_owned).to_vec()),
        "one derive, then one listing that looks nothing up, and the pass ends: {events:?}"
    );
    let (marked, paired) = (at_the_derive.lock().expect("the store at the derive"))
        .take()
        .expect("the fixture: the pass derives");
    assert_eq!(
        marked.keys().cloned().collect::<Vec<String>>(),
        sorted([orchard, vesper]),
        "the fixture: both chapter 12s are marked at the derive"
    );
    assert_eq!(
        listed_as_chapters(&library),
        sorted([orchard, vesper]),
        "both chapter 12s are still listed as chapters, Vesper Row's in volume 2 among them"
    );
    assert_eq!(
        marks(&library),
        marked,
        "each chapter 12's mark stands as it was at the derive"
    );
    assert_eq!(
        matches::awaiting_a_derive(&library.conn()),
        Ok(false),
        "the store awaits no derive, so a listing reads the files"
    );
    assert_eq!(
        listed(&state, POLL, None).map(|listing| (listing.due, listing.chapters.due)),
        None,
        "a listing finds no file due, no chapter among them"
    );
    let taking_part: Vec<(String, String)> =
        (matches::participants(&library.conn(), fingerprint::VERSION))
            .expect("lists the files taking part as volumes")
            .into_iter()
            .map(|participant| (participant.sha256, participant.set_key))
            .collect();
    assert_eq!(
        taking_part,
        [(volume.clone(), "en".to_owned())],
        "volume 2's own file takes part as a volume, not Vesper Row's chapter 12 beside it"
    );
    assert_eq!(
        stored(&library),
        paired,
        "the volume pairs stand as they were at the derive"
    );
}

/// The digests [`chapter_matches::chapters`] lists as chapters taking part,
/// sorted.
fn listed_as_chapters(library: &Library) -> Vec<String> {
    let mut digests: Vec<String> =
        (chapter_matches::chapters(&library.conn(), fingerprint::VERSION))
            .expect("lists the chapters taking part")
            .into_iter()
            .map(|chapter| chapter.sha256)
            .collect();
    digests.sort();
    digests
}

/// Each directory walked again and the store derived as a pressed Scan's job
/// derives the directories it walked ([`job_derive`]).
fn scanned_again(library: &Library) {
    let conn = library.conn();
    let roots = scan::roots(&conn).expect("lists the directories");
    for root in &roots {
        scan::scan_root(&conn, root).expect("walks it again");
    }
    let fresh: Vec<i64> = roots.iter().map(|root| root.id).collect();
    let outcome = job_derive(&conn, &fresh, &Unwatched).expect("derives as a scan job does");
    assert!(
        matches!(outcome, Outcome::Done(_)),
        "the scan's derive ends: {outcome:?}"
    );
}

/// Once the pass has placed both chapter 12s in volume 2, a scan walks each
/// directory again and derives: Vesper Row's chapter 12, still marked, still
/// holds the pairs its placement reads, so it stays volume 2's edition
/// `vesper`. The pass kicked after the scan looks nothing up and writes
/// nothing.
#[test]
fn a_scan_after_the_pass_keeps_the_placement() {
    let fixture = Fixture::new("match-pass-chapter-placed-scan");
    let (library, paths) = chapter_12_twice_inside_volume_2(&fixture);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    kicked(&state);
    assert_eq!(
        taken(&seen),
        sorted([
            &paths[ORCHARD_C012],
            &paths[VESPER_C012],
            &paths[VOLUME_V02]
        ]),
        "the fixture: each file is looked up"
    );
    assert_eq!(
        held(&library),
        placed_in_volume_2(&paths),
        "the fixture: the pass placed both chapter 12s in volume 2"
    );

    scanned_again(&library);

    assert_eq!(
        held(&library),
        placed_in_volume_2(&paths),
        "after the scan, Vesper Row's chapter 12 is still volume 2's edition vesper"
    );
    assert_eq!(
        listed_as_chapters(&library),
        sorted([&paths[ORCHARD_C012], &paths[VESPER_C012]]),
        "after the scan, both chapter 12s are listed as chapters"
    );
    a_kick_looks_nothing_up_and_writes_nothing(&state, &library, &seen, "the pass after the scan");
}

/// [`polling`], noting each listing and each derive the pass runs in
/// `events`.
fn noting_steps(events: &Arc<Mutex<Vec<String>>>) -> PassSettings {
    PassSettings {
        before_listing: Some(noting_event(events, "listing")),
        while_deriving: Some(noting_event(events, "derive")),
        ..polling()
    }
}

/// Each stored chapter pair's chapter, other side, kind, C, and the
/// chapter's and the other side's slots, by chapter and other side.
fn chapter_figures(library: &Library) -> Vec<(String, String, Kind, f64, u32, u32)> {
    (chapter_pairs(library).into_values())
        .map(|pair| {
            let slots = (pair.chapter_slots, pair.other_slots);
            (
                pair.chapter,
                pair.other,
                pair.kind,
                pair.c,
                slots.0,
                slots.1,
            )
        })
        .collect()
}

/// Chapter 12's 20 pages hold 15 of volume 2's, and the 5 at its end are more
/// than C leaves out, so its pair is stored at C 0.75, between `COPY_BAR` and
/// `IN_VOLUME_BAR`: it places nothing, so the pass lists once and derives
/// nothing.
#[test]
fn a_volume_pair_between_the_bars_starts_no_derive() {
    let fixture = Fixture::new("match-pass-chapter-between-the-bars");
    let art = pool(150_000)[..15].to_vec();
    let v02 = [&pool(151_000)[..20], &art[..], &pool(152_000)[..20]].concat();
    let chapter = [&art[..], &pool(153_000)[..5]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&chapter)),
        ],
    );
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let state =
        test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting_steps(&events));

    kicked(&state);

    let (orchard, volume) = (&paths[ORCHARD_C012], &paths[VOLUME_V02]);
    assert!(
        (COPY_BAR..IN_VOLUME_BAR).contains(&0.75),
        "the fixture: 0.75 is between the bars"
    );
    assert_eq!(
        chapter_figures(&library),
        [(orchard.clone(), volume.clone(), Kind::Volume, 0.75, 20, 55)],
        "the fixture: the chapter's one pair, at C 0.75 on 20 slots"
    );
    assert_eq!(
        *events.lock().expect("the events"),
        ["listing"],
        "the pass derives nothing"
    );
}

/// Chapter 12 opens on a page volume 2 does not print and closes on two more,
/// and its 15 others are volume 2's: C leaves the three out, so the chapter is
/// placed in volume 2, and its pair keeps all 18 of its slots.
#[test]
fn a_chapter_with_pages_added_at_its_ends_is_placed_in_its_volume() {
    let fixture = Fixture::new("match-pass-chapter-added-ends");
    let art = pool(150_000)[..15].to_vec();
    let v02 = [&pool(151_000)[..20], &art[..], &pool(152_000)[..20]].concat();
    let added = pool(153_000);
    let chapter = [&added[..1], &art[..], &added[1..3]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&chapter)),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let (orchard, volume) = (&paths[ORCHARD_C012], &paths[VOLUME_V02]);
    assert_eq!(
        chapter_figures(&library),
        [(orchard.clone(), volume.clone(), Kind::Volume, 1.0, 18, 55)],
        "the chapter's one pair, over its 15 slots between the ends"
    );
    assert_eq!(
        held(&library),
        [
            in_volume(2.0, "en", "member", volume),
            in_volume(2.0, "en", "spare", orchard),
        ],
        "the chapter is placed in volume 2"
    );
}

/// Volume 2 prints all 20 of chapter 12's pages with one of its own in between,
/// and volume 3 the first 16 alone. C leaves the other 4 out against volume 3
/// and is higher there, yet the chapter is placed in volume 2, which its name
/// does not say.
#[test]
fn a_chapter_goes_to_the_volume_holding_all_of_it_over_a_higher_c() {
    let fixture = Fixture::new("match-pass-chapter-whole-over-part");
    let art = pool(150_000)[..20].to_vec();
    let own = pool(151_000);
    let v02 = [
        &own[..20],
        &art[..10],
        &own[20..21],
        &art[10..],
        &own[21..30],
    ]
    .concat();
    let v03 = [&pool(152_000)[..20], &art[..16], &pool(153_000)[..20]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Volumes", ("en", "official"), VOLUME_V03, pages(&v03)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let chapter = &paths[ORCHARD_C012];
    let c = |volume: &str| chapter_pairs(&library)[&(chapter.clone(), paths[volume].clone())].c;
    assert!(
        IN_VOLUME_BAR <= c(VOLUME_V02) && c(VOLUME_V02) < c(VOLUME_V03),
        "the fixture: both at the bar, volume 3 higher"
    );
    assert_eq!(
        held(&library),
        [
            in_volume(2.0, "en", "member", &paths[VOLUME_V02]),
            in_volume(2.0, "en", "spare", chapter),
            in_volume(3.0, "en", "member", &paths[VOLUME_V03]),
        ],
        "the chapter is placed in volume 2"
    );
}

/// Volume 3 prints the first 16 of chapter 12's pages, and volume 2 all 20
/// around three pages of its own, under the bar: the chapter waits. It is looked
/// up again when a volume arrives that holds all 20 in a row: volume 5, and,
/// once that file is another library's and the chapter waits again, another
/// edition's volume 2, volume 5's stored pair standing in for neither.
#[test]
fn a_waiting_chapter_is_looked_up_again_once_a_volume_arrives() {
    let fixture = Fixture::new("match-pass-chapter-waits");
    let art = pool(160_000)[..20].to_vec();
    let near = nudged(&art, 0xF);
    let own = pool(161_000);
    let v02 = [
        &own[..20],
        &near[..10],
        &own[20..23],
        &near[10..],
        &own[23..30],
    ]
    .concat();
    let v03 = [&pool(162_000)[..20], &near[..16], &pool(163_000)[..20]].concat();
    let whole_in = |from: u64| pages(&[&pool(from)[..20], &art, &pool(from + 100)[..10]].concat());
    let (v05, clean) = (whole_in(164_000), whole_in(165_000));
    let (gone, again) = ("Spy/Spy v05.cbz", "Spy/Spy v02 [again].cbz");
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Volumes", ("en", "official"), VOLUME_V03, pages(&v03)),
            ("Gone", ("gone", "official"), gone, v05.clone()),
            ("Again", ("again", "official"), again, clean.clone()),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
        ],
    );
    held_back(&library, &paths[gone]);
    held_back(&library, &paths[again]);
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());
    let chapter = &paths[ORCHARD_C012];
    let stands = || {
        (held(&library).into_iter())
            .find(|file| file.4 == *chapter)
            .map(|file| (file.0, file.1))
            .expect("a work holds the chapter")
    };

    kicked(&state);

    let c = |volume: &str| chapter_pairs(&library)[&(chapter.clone(), paths[volume].clone())].c;
    assert!(
        c(VOLUME_V02) < IN_VOLUME_BAR && IN_VOLUME_BAR <= c(VOLUME_V03),
        "the fixture: volume 2 under the bar, volume 3 at it"
    );
    assert_eq!(stands(), (None, true), "the chapter waits in the entry");

    plant_prints(&library.conn(), &paths[gone], &v05);
    kicked(&state);

    assert_eq!(stands(), (Some(5.0), false), "volume 5 places it");

    created(&library, "Third", true);
    linked(&library, "Gone", "Third");
    unlinked(&library, "Gone", "Manga");
    derive::derive(&library.conn()).expect("derives without volume 5");
    assert_eq!(stands(), (None, true), "without volume 5 it waits again");

    plant_prints(&library.conn(), &paths[again], &clean);
    kicked(&state);

    assert_eq!(
        stands(),
        (Some(2.0), false),
        "volume 2's new file places it"
    );
}

/// Orchard's and Vesper Row's chapter 12 hold the same first 12 of their 20
/// pages, which no volume holds: their pair of one number is stored at C 0.6,
/// between `COPY_BAR` and `IN_VOLUME_BAR`, and links the two as copies, so the
/// pass derives once the chapters are looked up, lists again after it, and
/// says the pair as one that links copies, not one that places a chapter.
#[test]
fn a_copy_pair_between_the_bars_starts_one() {
    let fixture = Fixture::new("match-pass-chapter-copy-pair");
    let art = pool(155_000)[..12].to_vec();
    let orchard = [&art[..], &pool(168_000)[..8]].concat();
    let vesper = [&art[..], &pool(169_000)[..8]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            (
                "Volumes",
                ("en", "official"),
                VOLUME_V01,
                pages(&pool(156_000)),
            ),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&orchard)),
            (
                "Vesper Row",
                ("vesper", "official"),
                VESPER_C012,
                pages(&vesper),
            ),
        ],
    );
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let lines: Arc<Mutex<Vec<String>>> = Arc::default();
    let settings = PassSettings {
        after_line: Some(noting_lines(&lines)),
        ..noting_steps(&events)
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);

    kicked(&state);

    assert!(
        (COPY_BAR..IN_VOLUME_BAR).contains(&0.6),
        "the fixture: 0.6 is between the bars"
    );
    let (smaller, larger) = pair_of(&paths[ORCHARD_C012], &paths[VESPER_C012]);
    assert_eq!(
        chapter_figures(&library),
        [(smaller, larger, Kind::SameNumber, 0.6, 20, 20)],
        "the fixture: the chapters' one pair, of one number at C 0.6 on 20 slots each"
    );
    assert_eq!(
        *events.lock().expect("the events"),
        ["listing", "derive", "listing"],
        "one derive, and a listing after it"
    );
    assert_eq!(
        *lines.lock().expect("the lines"),
        [
            "stored 1 chapter pair that links copies of a chapter, then derived 2 series, 2 \
             works, 3 editions and 3 members; 0 chapters placed by their pages"
        ],
        "the pass said its derive's line once, naming the copy pair"
    );
}

/// Orchard's and Vesper Row's chapter 12 are the same 7 pages, so their pair
/// is stored at C 1.0 on 7 slots a side, under `MIN_SLOTS`: it links nothing,
/// so the pass lists once and derives nothing.
#[test]
fn a_copy_pair_under_eight_slots_starts_no_derive() {
    let fixture = Fixture::new("match-pass-chapter-copy-pair-under-eight-slots");
    let art = pool(170_000)[..7].to_vec();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            (
                "Volumes",
                ("en", "official"),
                VOLUME_V01,
                pages(&pool(171_000)),
            ),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            (
                "Vesper Row",
                ("vesper", "official"),
                VESPER_C012,
                pages(&art),
            ),
        ],
    );
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let state =
        test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting_steps(&events));

    kicked(&state);

    let (smaller, larger) = pair_of(&paths[ORCHARD_C012], &paths[VESPER_C012]);
    assert_eq!(
        chapter_figures(&library),
        [(smaller, larger, Kind::SameNumber, 1.0, 7, 7)],
        "the fixture: the chapters' one pair, of one number at C 1.0 on 7 slots each"
    );
    assert_eq!(
        *events.lock().expect("the events"),
        ["listing"],
        "the pass derives nothing"
    );
}

/// Chapter 12's 7 pages sit whole in volume 2, so its pair is stored at
/// C 1.0 on 7 slots, under `MIN_SLOTS`: it places nothing, so the pass lists
/// once and derives nothing.
#[test]
fn a_pair_under_eight_slots_starts_no_derive() {
    let fixture = Fixture::new("match-pass-chapter-under-eight-slots");
    let art = pool(157_000)[..7].to_vec();
    let v02 = [&pool(158_000)[..20], &art[..], &pool(159_000)[..20]].concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
        ],
    );
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let state =
        test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting_steps(&events));

    kicked(&state);

    let (orchard, volume) = (&paths[ORCHARD_C012], &paths[VOLUME_V02]);
    assert_eq!(
        chapter_figures(&library),
        [(orchard.clone(), volume.clone(), Kind::Volume, 1.0, 7, 47)],
        "the fixture: the chapter's one pair, at C 1.0 on 7 slots"
    );
    assert_eq!(
        *events.lock().expect("the events"),
        ["listing"],
        "the pass derives nothing"
    );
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
/// chapter 1 holding the raw's first `chapter_pages` pages: answers the store
/// and each digest by path.
fn a_volume_pair_beside_a_chapter(
    fixture: &Fixture,
    chapter_pages: usize,
) -> (Arc<Library>, BTreeMap<String, String>) {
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
            (
                "Chapters",
                ("ja", "raw"),
                RAW_C001,
                pages(&art[..chapter_pages]),
            ),
        ],
    )
}

/// The volume pair at the bar is derived before the chapter due is scored or
/// stored: the pass derives once the volumes are looked up, before any
/// chapter, so a join waits on no chapter's lookup.
#[test]
fn a_volume_pair_at_the_bar_is_derived_before_a_chapter_is_looked_up() {
    let fixture = Fixture::new("match-pass-chapter-derive-first");
    let (library, paths) = a_volume_pair_beside_a_chapter(&fixture, 20);
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let scoring = Arc::clone(&events);
    let settings = PassSettings {
        before_listing: Some(noting_event(&events, "listing")),
        after_lookup: Some(noting_digests(&events)),
        after_scoring: Some(Arc::new(move |a: &str, b: &str| {
            scoring.lock().expect("the events").push(format!("{a} {b}"));
        })),
        while_deriving: Some(noting_event(&events, "derive")),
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
    let steps: Vec<&String> = (events.iter())
        .filter(|event| ["listing", "derive"].contains(&event.as_str()))
        .collect();
    assert_eq!(
        steps,
        ["listing", "derive", "derive", "listing"],
        "the chapter, inside the raw at its bar, is derived after the volumes, \
         and the pass lists again after both: {events:?}"
    );
}

/// The volume pair at the bar is derived, and chapter 1, 7 of the raw's
/// pages, pairs with the raw under `MIN_SLOTS`, so the chapters start no
/// derive: the pass still lists again after its volume derive, as a join can
/// make files due.
#[test]
fn a_volume_derive_beside_a_chapter_under_its_bar_lists_again() {
    let fixture = Fixture::new("match-pass-chapter-under-its-bar-lists-again");
    let (library, paths) = a_volume_pair_beside_a_chapter(&fixture, 7);
    let events: Arc<Mutex<Vec<String>>> = Arc::default();
    let state =
        test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting_steps(&events));

    kicked(&state);

    let (raw, en, chapter) = (&paths[RAW_V01], &paths[EN_V01], &paths[RAW_C001]);
    assert!(
        stored(&library)
            .get(&pair_of(raw, en))
            .is_some_and(|pair| pair.v >= BAR),
        "the fixture: the volumes pair at the bar"
    );
    let figures: Vec<(String, String, Kind, f64, u32)> = (chapter_pairs(&library).into_values())
        .map(|pair| {
            (
                pair.chapter,
                pair.other,
                pair.kind,
                pair.c,
                pair.chapter_slots,
            )
        })
        .collect();
    assert_eq!(
        figures,
        [(chapter.clone(), raw.clone(), Kind::Volume, 1.0, 7)],
        "the fixture: the chapter's one pair, inside the raw on 7 slots"
    );
    assert_eq!(
        *events.lock().expect("the events"),
        ["listing", "derive", "listing"],
        "one derive, and a listing after it"
    );
}

/// With the chapter marks' table gone, the listing's chapter read fails: the
/// pass says so and lists no chapter, and still looks the volumes up and
/// stores their pair.
#[test]
fn a_chapter_read_that_fails_still_looks_the_volumes_up() {
    let fixture = Fixture::new("match-pass-chapter-read-fails");
    let (library, paths) = a_volume_pair_beside_a_chapter(&fixture, 20);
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
        chapter_matches::store(
            &library.conn(),
            &chapter,
            &[found.clone(), stale],
            &[&inside, &decoy],
            &mark,
        )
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

/// Chapter 1 sits whole in volume 1. Its mark alone is planted again under the
/// scorer version before this one, with no pair left to make it due: it is
/// looked up again, and its pair and mark are stored under this build's versions.
#[test]
fn a_chapter_marked_under_the_scorer_before_this_one_is_looked_up_again() {
    let fixture = Fixture::new("match-pass-chapter-scorer-before");
    let art = pool(120_000)[..20].to_vec();
    let v01 = pages(&[&pool(121_000)[..20], &art[..], &pool(122_000)[..20]].concat());
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, v01),
            ("Chapters", ("en", "official"), Y_C001, pages(&art)),
        ],
    );
    let [chapter, inside] = [Y_C001, VOLUME_V01].map(|path| paths[path].clone());
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    let pairs_and_mark = || {
        let mark = &marks(&library)[&chapter];
        (
            chapter_pairs(&library).into_keys().collect::<Vec<_>>(),
            (mark.fingerprint_version, mark.scorer_version),
        )
    };

    kicked(&state);

    taken(&seen);
    let mark = ChapterMark {
        scorer_version: CHAPTER_SCORER_VERSION - 1,
        ..marks(&library)[&chapter].clone()
    };
    chapter_matches::store(&library.conn(), &chapter, &[], &[&inside], &mark)
        .expect("plants the mark alone under the scorer before this one");
    assert_eq!(
        pairs_and_mark(),
        (
            Vec::new(),
            (fingerprint::VERSION, CHAPTER_SCORER_VERSION - 1)
        ),
        "the fixture: no pair, and the mark of the scorer before"
    );

    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(&chapter),
        "the chapter is looked up again"
    );
    assert_eq!(
        pairs_and_mark(),
        (
            vec![(chapter.clone(), inside.clone())],
            (fingerprint::VERSION, CHAPTER_SCORER_VERSION)
        ),
        "its pair and mark stored under this build's versions"
    );
}

/// Every stored chapter pair by its chapter and its other side, with the
/// fingerprint and scorer versions it was scored under.
fn versioned_pairs(library: &Library) -> BTreeMap<(String, String), (NewChapterPair, (u32, u32))> {
    chapter_matches::pairs(&library.conn())
        .expect("reads the chapter pairs")
        .into_iter()
        .map(|pair| {
            let versions = (pair.fingerprint_version, pair.scorer_version);
            (
                (pair.new.chapter.clone(), pair.new.other.clone()),
                (pair.new, versions),
            )
        })
        .collect()
}

/// `digest`'s prints marked as read under `version`: under another than this
/// build's, its file takes no part, as one not printed again yet.
fn printed_under(library: &Library, digest: &str, version: u32) {
    let marked = (library.conn())
        .execute(
            "UPDATE fingerprint SET version = ?2 WHERE sha256 = ?1",
            rusqlite::params![digest, version],
        )
        .unwrap_or_else(|e| panic!("marks {digest}'s prints under version {version}: {e}"));
    assert_eq!(marked, 1, "the fixture: {digest} has prints");
}

/// A pair of `chapter` and `other` planted with figures no scoring of this
/// fixture gives, so a row that keeps any of them was not scored again.
fn planted(chapter: &str, other: &str) -> NewChapterPair {
    NewChapterPair {
        kind: Kind::Volume,
        chapter: chapter.to_owned(),
        other: other.to_owned(),
        c: 0.5,
        long_paired: 1,
        span: 2,
        chapter_slots: 3,
        other_slots: 4,
        chapter_pages: 5,
        other_pages: 6,
        floor: None,
        runs: Vec::new(),
        volume_pages: Some((7, 8)),
    }
}

/// The pair a lookup stores for a chapter of 20 whole pages, `chapter_pages`,
/// inside a volume of whole pages, `volume_pages`, at its pages `first` to
/// `first` + 19: every figure from the pass's scorer.
fn inside_at(
    (chapter, chapter_pages): (&str, &[PagePrint]),
    (volume, volume_pages): (&str, &[PagePrint]),
    first: u32,
) -> NewChapterPair {
    let at = scored((chapter, chapter_pages), (volume, volume_pages));
    assert!(
        !at.swapped && at.c >= IN_VOLUME_BAR,
        "the fixture: the chapter, the shorter side, is inside the volume: C {}",
        at.c
    );
    NewChapterPair {
        kind: Kind::Volume,
        chapter: chapter.to_owned(),
        other: volume.to_owned(),
        c: at.c,
        long_paired: at.long_paired,
        span: at.span_b,
        chapter_slots: at.a_slots,
        other_slots: at.b_slots,
        chapter_pages: 20,
        other_pages: u32::try_from(volume_pages.len()).expect("a page count fits u32"),
        floor: at.floor,
        runs: vec![(PageRange::new(0, 19), PageRange::new(first, first + 19))],
        volume_pages: Some((first, first + 19)),
    }
}

/// Chapter 1's pages sit in volume 1 as they are and in volume 2 4 bits off,
/// so each votes for volume 1, and volume 2 is none of the chapter's leaders.
/// A pair with volume 2 planted under the print before, with figures no
/// scoring gives, beside the chapter's lookup and its pair with volume 1: the
/// chapter's next lookup scores the pair with volume 2 again whatever its
/// votes, and stores it under this build's versions with every figure of its
/// new score.
#[test]
fn a_stale_pair_with_a_volume_outside_the_chapters_leaders_is_scored_again() {
    let fixture = Fixture::new("match-pass-chapter-stale-outside");
    let art = pool(130_000)[..20].to_vec();
    let v01 = pages(&[&pool(131_000)[..20], &art[..], &pool(132_000)[..20]].concat());
    let v02 = pages(
        &[
            &pool(133_000)[..10],
            &nudged(&art, 0xF)[..],
            &pool(134_000)[..10],
        ]
        .concat(),
    );
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, v01),
            ("Volumes", ("en", "official"), VOLUME_V02, v02.clone()),
            ("Chapters", ("en", "official"), Y_C001, pages(&art)),
        ],
    );
    let [chapter, leader, outside] =
        [Y_C001, VOLUME_V01, VOLUME_V02].map(|path| paths[path].clone());
    let scoring: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let settings = PassSettings {
        after_scoring: Some(noting_pairs(&scoring)),
        ..polling()
    };
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, settings);
    let chapters_scored = || {
        let scored: Vec<(String, String)> = (each_once(&scoring).into_iter())
            .filter(|(a, b)| *a == chapter || *b == chapter)
            .collect();
        scoring.lock().expect("the pairs scored").clear();
        scored
    };

    kicked(&state);

    assert_eq!(
        chapters_scored(),
        [pair_of(&chapter, &leader)],
        "the fixture: the chapter is scored against volume 1 alone, its one leader"
    );
    let found = chapter_pairs(&library)
        .remove(&(chapter.clone(), leader.clone()))
        .expect("the fixture: chapter 1 pairs with volume 1");
    let before = (fingerprint::VERSION - 1, CHAPTER_SCORER_VERSION);
    let mark = ChapterMark {
        fingerprint_version: before.0,
        scorer_version: before.1,
        ..marks(&library)[&chapter].clone()
    };
    chapter_matches::store(
        &library.conn(),
        &chapter,
        &[found.clone(), planted(&chapter, &outside)],
        &[&leader, &outside],
        &mark,
    )
    .expect("plants a lookup under the print before");
    assert_eq!(
        versioned_pairs(&library)
            .into_iter()
            .map(|(pair, (_, versions))| (pair, versions))
            .collect::<BTreeMap<_, _>>(),
        BTreeMap::from([
            ((chapter.clone(), leader.clone()), before),
            ((chapter.clone(), outside.clone()), before),
        ]),
        "the fixture: both pairs under the print before"
    );

    kicked(&state);

    let mut both = vec![pair_of(&chapter, &leader), pair_of(&chapter, &outside)];
    both.sort();
    assert_eq!(
        chapters_scored(),
        both,
        "the chapter's lookup scores its leader and the volume of its stale pair"
    );
    let current = (fingerprint::VERSION, CHAPTER_SCORER_VERSION);
    let pairs = versioned_pairs(&library);
    assert_eq!(
        pairs.get(&(chapter.clone(), outside.clone())),
        Some(&(
            inside_at((&chapter, &pages(&art)), (&outside, &v02), 10),
            current
        )),
        "the pair with volume 2 is stored under this build's versions, every figure its new score's"
    );
    assert_eq!(
        pairs.get(&(chapter.clone(), leader.clone())),
        Some(&(found, current)),
        "the pair with volume 1 is stored again as it scores"
    );
}

/// Chapter 1 sits in volumes 1 and 2, two editions of its volume, each
/// holding half its pages as they are and half 4 bits off, so each is a
/// leader and an anchor. With its lookup and both pairs planted under the
/// print before and volume 2 not printed again, its lookup keeps the pair
/// with volume 2, and a pass while volume 2 waits looks nothing up. Volume 2
/// printed again, the next pass looks up it and the chapter, anchored by
/// volume 1, and stores the pair with its new score; the pass after looks
/// nothing up.
#[test]
fn a_stale_pair_with_a_volume_printed_again_later_is_scored_again() {
    let fixture = Fixture::new("match-pass-chapter-stale-later");
    let art = pool(140_000)[..20].to_vec();
    let off = nudged(&art, 0xF);
    let v01 = pages(
        &[
            &pool(141_000)[..20],
            &art[..10],
            &off[10..],
            &pool(142_000)[..20],
        ]
        .concat(),
    );
    let v02 = pages(
        &[
            &pool(143_000)[..10],
            &off[..10],
            &art[10..],
            &pool(144_000)[..10],
        ]
        .concat(),
    );
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, v01.clone()),
            ("Volumes", ("en", "official"), VOLUME_V02, v02.clone()),
            ("Chapters", ("en", "official"), Y_C001, pages(&art)),
        ],
    );
    let [chapter, anchor, waiting] =
        [Y_C001, VOLUME_V01, VOLUME_V02].map(|path| paths[path].clone());
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    let (before, current) = (
        (fingerprint::VERSION - 1, CHAPTER_SCORER_VERSION),
        (fingerprint::VERSION, CHAPTER_SCORER_VERSION),
    );
    let versions = || {
        (versioned_pairs(&library).into_iter())
            .map(|(pair, (_, versions))| (pair, versions))
            .collect::<BTreeMap<_, _>>()
    };

    kicked(&state);

    taken(&seen);
    let pairs = chapter_pairs(&library);
    let in_anchor = inside_at((&chapter, &pages(&art)), (&anchor, &v01), 20);
    assert_eq!(
        (
            pairs.get(&(chapter.clone(), anchor.clone())),
            pairs.get(&(chapter.clone(), waiting.clone()))
        ),
        (
            Some(&in_anchor),
            Some(&inside_at((&chapter, &pages(&art)), (&waiting, &v02), 10))
        ),
        "the fixture: the chapter is inside both volumes, each a leader"
    );
    let mark = ChapterMark {
        fingerprint_version: before.0,
        scorer_version: before.1,
        ..marks(&library)[&chapter].clone()
    };
    chapter_matches::store(
        &library.conn(),
        &chapter,
        &[in_anchor.clone(), planted(&chapter, &waiting)],
        &[&anchor, &waiting],
        &mark,
    )
    .expect("plants a lookup under the print before");
    printed_under(&library, &waiting, before.0);

    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(&chapter),
        "the fixture: the chapter, of the print before, is looked up"
    );
    assert_eq!(
        versions(),
        BTreeMap::from([
            ((chapter.clone(), anchor.clone()), current),
            ((chapter.clone(), waiting.clone()), before),
        ]),
        "the pair with volume 1 is scored again, and the one with volume 2 waits for it"
    );
    assert_eq!(
        versioned_pairs(&library)[&(chapter.clone(), waiting.clone())].0,
        planted(&chapter, &waiting),
        "the waiting pair keeps its figures"
    );

    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "while volume 2 is not printed again, nothing is looked up"
    );

    printed_under(&library, &waiting, current.0);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&chapter, &waiting]),
        "volume 2 printed again, it and the chapter anchored by volume 1 are looked up"
    );
    let rescored = versioned_pairs(&library);
    assert_eq!(
        rescored.get(&(chapter.clone(), waiting.clone())),
        Some(&(
            inside_at((&chapter, &pages(&art)), (&waiting, &v02), 10),
            current
        )),
        "the pair with volume 2 is stored under this build's versions, every figure its new score's"
    );
    assert_eq!(
        rescored.get(&(chapter.clone(), anchor.clone())),
        Some(&(in_anchor, current)),
        "the pair with volume 1 stands"
    );

    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "the stale pair scored again, nothing keeps the chapter due"
    );
    assert_eq!(versioned_pairs(&library), rescored, "and each pair stands");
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
        a_kick_looks_nothing_up_and_writes_nothing(&state, &library, &seen, stage);
    }
}

/// `state`'s pass kicked, noting each digest it looks up in `seen`: it looks
/// nothing up, writes nothing, leaves each chapter mark and pair standing and
/// shows no job. `stage` names the pass in each message.
fn a_kick_looks_nothing_up_and_writes_nothing(
    state: &Arc<ServeState>,
    library: &Library,
    seen: &Mutex<Vec<String>>,
    stage: &str,
) {
    let job = state.matches.job().map(|job| job.id);
    let before = (changes(library), marks(library), chapter_pairs(library));

    kicked(state);

    assert_eq!(
        taken(seen),
        Vec::<String>::new(),
        "{stage}: nothing is looked up"
    );
    assert_eq!(
        (changes(library), marks(library), chapter_pairs(library)),
        before,
        "{stage}: nothing is written, and each mark and pair stands"
    );
    assert_eq!(
        state.matches.job().map(|job| job.id),
        job,
        "{stage}: no job shows"
    );
}

/// Chapter 12 sits in volume 2 and Vesper Row's chapter 12 is a copy of
/// it. Vesper Row's taking no part alone, with every volume still taking
/// part, its mark is forgotten and its pairs kept, and back, it alone is
/// looked up. With matching switched off, each chapter's mark is forgotten
/// and its pairs kept; switched on again, each is looked up. No pair
/// stored is scored again.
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

    let (orchard, vesper, volume) = (
        &paths[ORCHARD_C012],
        &paths[VESPER_C012],
        &paths[VOLUME_V02],
    );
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
/// the chapters' directory is in both libraries. With volume 2's directory
/// moved from Comics to Third, which the chapters' directory is not in,
/// chapter 2 shares no library with volume 2, which no longer anchors it, and
/// it is looked up again, chapter 1 not: the volume moves, so neither
/// chapter's libraries change. Once volume 1 takes no part, no listed volume
/// anchors either chapter, and both are looked up again.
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
    linked(&library, "Chapters", "Comics");
    created(&library, "Third", true);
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

    linked(&library, "Comics volumes", "Third");
    unlinked(&library, "Comics volumes", "Comics");
    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(&second),
        "volume 2 out of Comics, chapter 2 is looked up again, and chapter 1 is not"
    );

    held_back(&library, &in_one);
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([&first, &second]),
        "with volume 1 taking no part, both chapters are looked up again"
    );
}

/// `sql` changing one row of `library_root`, run with library `name` as ?1
/// and directory `dir`, by its path's last part, as ?2.
fn refiled(library: &Library, sql: &str, name: &str, dir: &str) {
    let conn = library.conn();
    let root = (scan::roots(&conn)
        .expect("lists the directories")
        .into_iter())
    .find(|root| root.path.ends_with(dir))
    .unwrap_or_else(|| panic!("the fixture: directory {dir}"))
    .id;
    let changed = conn
        .execute(sql, rusqlite::params![name, root])
        .unwrap_or_else(|e| panic!("refiles {dir} for {name}: {e}"));
    assert_eq!(changed, 1, "the fixture: {dir} refiled for {name}");
}

/// Directory `dir` filed under library `name` too.
fn linked(library: &Library, dir: &str, name: &str) {
    refiled(
        library,
        "INSERT INTO library_root (library_id, root_id)
         SELECT id, ?2 FROM library WHERE name = ?1",
        name,
        dir,
    );
}

/// Directory `dir` taken out of library `name`.
fn unlinked(library: &Library, dir: &str, name: &str) {
    refiled(
        library,
        "DELETE FROM library_root
          WHERE root_id = ?2 AND library_id = (SELECT id FROM library WHERE name = ?1)",
        name,
        dir,
    );
}

/// Library `name`, created with matching by content on or off.
fn created(library: &Library, name: &str, matching: bool) {
    (library.conn())
        .execute(
            "INSERT INTO library (name, match_by_content) VALUES (?1, ?2)",
            rusqlite::params![name, matching],
        )
        .unwrap_or_else(|e| panic!("creates library {name}: {e}"));
}

/// The id of library `name`, as a chapter's mark names it alone.
fn alone(library: &Library, name: &str) -> String {
    taiyaku_library::libraries::id_of(&library.conn(), name)
        .expect("reads the libraries")
        .unwrap_or_else(|| panic!("the fixture: library {name}"))
        .to_string()
}

/// Chapter 12 of library Manga and a copy of it in library Comics share no
/// library, so neither is scored against the other. With the copy's directory
/// filed under Manga too, the next pass looks the copy up, and not the Manga
/// chapter, whose libraries stand, and stores their pair (O778): no volume
/// file is in either library, so the volume files each shares a library with
/// stay the same.
#[test]
fn two_chapters_of_one_number_that_come_to_share_a_library_are_scored() {
    let fixture = Fixture::new("match-pass-chapter-come-to-share");
    let art = pool(160_000)[..20].to_vec();
    let (library, paths) = scanned_with_prints_in(
        &fixture,
        &[
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            ("Vesper Row", ("en", "official"), VESPER_C012, pages(&art)),
        ],
        &[("Vesper Row", "Comics")],
    );
    let (orchard, vesper) = (&paths[ORCHARD_C012], &paths[VESPER_C012]);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([orchard, vesper]),
        "the fixture: each chapter is looked up"
    );
    assert_eq!(
        chapter_pairs(&library),
        BTreeMap::new(),
        "the fixture: sharing no library, the two are not paired"
    );

    linked(&library, "Vesper Row", "Manga");
    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(vesper),
        "the copy, in Manga too, is looked up again, and the Manga chapter is not"
    );
    let pair = (chapter_pairs(&library).remove(&pair_of(orchard, vesper)))
        .expect("the two chapters' pair is stored");
    assert!(
        pair.kind == Kind::SameNumber && pair.c >= COPY_BAR,
        "they pair as copies: {pair:?}"
    );
}

/// Chapter 12 sits whole in volume 2, both of library Manga, and a volume of
/// library Comics holds none of its pages. With the chapter's directory filed
/// under Comics too, the next pass looks the chapter up again though volume 2
/// still anchors it: its candidates of one number are the chapters sharing a
/// library with it, which no volume stands in for.
#[test]
fn an_anchored_chapter_is_due_when_its_libraries_change() {
    let fixture = Fixture::new("match-pass-chapter-anchored-libraries");
    let art = pool(161_000)[..20].to_vec();
    let v02 = [&pool(162_000)[..20], &art[..], &pool(163_000)[..20]].concat();
    let (library, paths) = scanned_with_prints_in(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V02, pages(&v02)),
            ("Chapters", ("en", "official"), ORCHARD_C012, pages(&art)),
            (
                "Comics volumes",
                ("en", "official"),
                VOLUME_V01,
                pages(&pool(164_000)),
            ),
        ],
        &[("Comics volumes", "Comics")],
    );
    let (chapter, volume) = (&paths[ORCHARD_C012], &paths[VOLUME_V02]);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    taken(&seen);
    assert!(
        (chapter_pairs(&library).get(&(chapter.clone(), volume.clone())))
            .is_some_and(|pair| pair.c >= IN_VOLUME_BAR),
        "the fixture: the chapter is inside volume 2"
    );

    linked(&library, "Chapters", "Comics");
    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(chapter),
        "the chapter, anchored, is looked up again once Comics reaches it"
    );
}

/// Chapter 12 of library Manga and a copy of it in library Comics, and library
/// Third, with matching off, reaching both: they share no library with
/// matching on, so neither is scored against the other. Third switched on,
/// the next pass looks both up and stores their pair: the libraries with
/// matching on reaching each gained Third, while those reaching it at all,
/// Third among them from the start, stay the same.
#[test]
fn switching_matching_on_for_a_library_both_chapters_reach_makes_them_due() {
    let fixture = Fixture::new("match-pass-chapter-switched-on");
    let art = pool(165_000)[..20].to_vec();
    let (library, paths) = scanned_with_prints_in(
        &fixture,
        &[
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&art)),
            ("Vesper Row", ("en", "official"), VESPER_C012, pages(&art)),
        ],
        &[("Vesper Row", "Comics")],
    );
    created(&library, "Third", false);
    linked(&library, "Orchard", "Third");
    linked(&library, "Vesper Row", "Third");
    let (orchard, vesper) = (&paths[ORCHARD_C012], &paths[VESPER_C012]);
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([orchard, vesper]),
        "the fixture: each chapter is looked up"
    );
    assert_eq!(
        chapter_pairs(&library),
        BTreeMap::new(),
        "the fixture: sharing no library with matching on, the two are not paired"
    );

    (library.conn())
        .execute(
            "UPDATE library SET match_by_content = 1 WHERE name = 'Third'",
            [],
        )
        .expect("switches Third's matching on");
    kicked(&state);

    assert_eq!(
        taken(&seen),
        sorted([orchard, vesper]),
        "Third switched on, both chapters are looked up again"
    );
    let pair = (chapter_pairs(&library).remove(&pair_of(orchard, vesper)))
        .expect("the two chapters' pair is stored");
    assert!(
        pair.kind == Kind::SameNumber && pair.c >= COPY_BAR,
        "they pair as copies: {pair:?}"
    );
}

/// Chapter 12 of library Manga is looked up. With its directory filed under
/// library Third too, which has matching off, its libraries with matching on
/// stand, so the next pass looks nothing up.
#[test]
fn a_chapter_whose_libraries_are_unchanged_is_not_due() {
    let fixture = Fixture::new("match-pass-chapter-libraries-stand");
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[(
            "Orchard",
            ("en", "official"),
            ORCHARD_C012,
            pages(&pool(166_000)[..20]),
        )],
    );
    created(&library, "Third", false);
    let chapter = &paths[ORCHARD_C012];
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));

    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(chapter),
        "the fixture: the chapter is looked up"
    );

    linked(&library, "Orchard", "Third");
    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "in Third too, with matching off, the chapter is not looked up"
    );
}

/// Chapter 12 of library Manga is looked up, then its mark is planted as the
/// migration that added a mark's libraries leaves one: under this build's
/// versions, reading its number and its volume files as they stand, with no
/// libraries. The next pass looks it up again and marks Manga; the one after
/// looks nothing up.
#[test]
fn a_mark_stored_without_libraries_is_due_once() {
    let fixture = Fixture::new("match-pass-chapter-mark-without-libraries");
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[(
            "Orchard",
            ("en", "official"),
            ORCHARD_C012,
            pages(&pool(167_000)[..20]),
        )],
    );
    let chapter = &paths[ORCHARD_C012];
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, noting(&seen));
    kicked(&state);
    assert_eq!(
        taken(&seen),
        std::slice::from_ref(chapter),
        "the fixture: the chapter is looked up"
    );
    let before = marks(&library)[chapter].clone();
    let planted = (library.conn())
        .execute(
            "UPDATE chapter_lookup SET libraries = NULL WHERE sha256 = ?1",
            [chapter],
        )
        .expect("plants a mark with no libraries");
    assert_eq!(planted, 1, "the fixture: the chapter is marked");
    assert_eq!(
        marks(&library)[chapter],
        ChapterMark {
            libraries: None,
            ..before
        },
        "the fixture: the mark stands but for its libraries"
    );
    assert_eq!(
        (before.fingerprint_version, before.scorer_version),
        (fingerprint::VERSION, CHAPTER_SCORER_VERSION),
        "the fixture: marked under this build's versions"
    );

    kicked(&state);

    assert_eq!(
        taken(&seen),
        std::slice::from_ref(chapter),
        "a mark with no libraries is due"
    );
    assert_eq!(
        marks(&library)[chapter].libraries,
        Some(alone(&library, "Manga")),
        "looked up, the chapter's mark names Manga"
    );

    kicked(&state);

    assert_eq!(
        taken(&seen),
        Vec::<String>::new(),
        "once marked with its libraries, it is not due again"
    );
}

/// A chapter with 16 story pages matching volume pages 20..=35 plus 1 isolated
/// stray page matching volume page 80 omits the length-1 stray run from
/// `chapter_match.runs` (O914).
#[test]
fn a_length_one_stray_match_is_omitted_from_stored_chapter_runs() {
    let fixture = Fixture::new("match-pass-chapter-stray-run");
    let story = pool(170_000)[..16].to_vec();
    let stray = hash(171_000);
    let chapter_pages = [&story[..], &[stray]].concat();
    let mid_noise: Vec<PageHash> = (173_000..173_044).map(hash).collect();
    let vol_pages = [
        &pool(172_000)[..20],
        &story[..],
        &mid_noise[..],
        &[stray],
        &pool(174_000)[..10],
    ]
    .concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, pages(&vol_pages)),
            (
                "Chapters",
                ("en", "official"),
                "Spy/Spy c001.cbz",
                pages(&chapter_pages),
            ),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let key = (paths["Spy/Spy c001.cbz"].clone(), paths[VOLUME_V01].clone());
    let pair = chapter_pairs(&library)
        .remove(&key)
        .expect("the chapter pairs with volume 1");
    assert_eq!(
        pair.runs,
        vec![(PageRange::new(0, 15), PageRange::new(20, 35))],
        "only the 16-page story run is stored, omitting the stray length-1 run"
    );
    assert_eq!(pair.long_paired, 16);
    assert_eq!(pair.span, 16);
    assert_eq!(pair.volume_pages, Some((20, 35)));
}

/// A 38-page chapter split `1 + 3 + 34` by inserted volume pages bridges all
/// three runs, crosses `IN_VOLUME_BAR`, anchors in the volume, and sets
/// `volume_pages` to include the bridged first page.
#[test]
fn a_front_matter_split_chapter_bridges_and_anchors() {
    let fixture = Fixture::new("match-pass-chapter-front-matter-bridge");
    let art = pool(180_000)[..38].to_vec();
    let vol_pages = [
        &art[..1],
        &pool(181_000)[..2],
        &art[1..4],
        &pool(182_000)[..1],
        &art[4..38],
        &pool(183_000)[..30],
    ]
    .concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Volumes", ("en", "official"), VOLUME_V01, pages(&vol_pages)),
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

    let (chapter, volume) = (&paths["Spy/Spy c001.cbz"], &paths[VOLUME_V01]);
    let pair = chapter_pairs(&library)
        .remove(&(chapter.clone(), volume.clone()))
        .expect("the front-matter-split chapter pairs with volume 1");
    assert!(
        pair.c >= IN_VOLUME_BAR,
        "bridged pair crosses IN_VOLUME_BAR: {}",
        pair.c
    );
    assert_eq!(pair.long_paired, 38);
    assert_eq!(pair.span, 41);
    assert_eq!(
        pair.runs,
        vec![
            (PageRange::new(0, 0), PageRange::new(0, 0)),
            (PageRange::new(1, 3), PageRange::new(3, 5)),
            (PageRange::new(4, 37), PageRange::new(7, 40)),
        ]
    );
    assert_eq!(pair.volume_pages, Some((0, 40)));
    assert_eq!(
        held(&library),
        [
            in_volume(1.0, "en", "member", volume),
            in_volume(1.0, "en", "spare", chapter),
        ],
        "bridged chapter places into volume 1"
    );
}

/// Two same-number chapters with two long runs (`5` and `7`, C = 0.36) and
/// tight short runs (`1 + 2 + 1`) between them do not bridge across `COPY_BAR`,
/// and omit the short runs from `chapter_match.runs`.
#[test]
fn a_same_number_chapter_pair_does_not_bridge_short_runs() {
    let fixture = Fixture::new("match-pass-chapter-copy-no-bridge");
    let shared = pool(190_000);
    let ch_a = [
        &shared[0..5],
        &[hash(191_000)],
        &shared[5..7],
        &[hash(191_001)],
        &shared[7..8],
        &[hash(191_002)],
        &shared[8..9],
        &[hash(191_003)],
        &shared[9..16],
    ]
    .concat();
    let ch_b = [
        &shared[0..5],
        &[hash(192_000)],
        &shared[5..7],
        &[hash(192_001)],
        &shared[7..8],
        &[hash(192_002)],
        &shared[8..9],
        &[hash(192_003)],
        &shared[9..16],
        &pool(193_000)[..2],
    ]
    .concat();
    let (library, paths) = scanned_with_prints(
        &fixture,
        &[
            ("Orchard", ("en", "official"), ORCHARD_C012, pages(&ch_a)),
            (
                "Vesper Row",
                ("vesper", "official"),
                VESPER_C012,
                pages(&ch_b),
            ),
        ],
    );
    let state = test_support::with_a_match_pass(Arc::clone(&library), &fixture, polling());

    kicked(&state);

    let (orchard, vesper) = (&paths[ORCHARD_C012], &paths[VESPER_C012]);
    let pair = chapter_pairs(&library)
        .remove(&pair_of(orchard, vesper))
        .expect("the pair reaches FLOOR and is stored");
    assert_eq!(pair.kind, Kind::SameNumber);
    assert!(
        pair.c < COPY_BAR,
        "unbridged same-number pair stays below COPY_BAR: {}",
        pair.c
    );
    assert_eq!(pair.long_paired, 12);
    assert_eq!(pair.span, 20);
    assert_eq!(
        pair.runs,
        vec![
            (PageRange::new(0, 4), PageRange::new(0, 4)),
            (PageRange::new(13, 19), PageRange::new(13, 19)),
        ],
        "short runs in the gap are neither bridged nor stored"
    );
}
