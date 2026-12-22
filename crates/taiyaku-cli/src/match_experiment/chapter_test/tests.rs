use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};

use taiyaku_core::PageHash;
use taiyaku_read::test_support::{TempDir, cbz_pages};
use taiyaku_read::{read_chapter_name, same_chapter_number};

use super::super::Log;
use super::super::features::{containment_score, volume_score};
use super::super::lookup::{LEADERS, P2_PERCENT, print_member, reaches};
use super::super::manifest::{
    Adjudication, Kind, Manifest, Member, Printed, RENUMBERED, Split, TABLE, Transcription,
    apply_truth, label, split_of,
};
use super::super::print_test::freeze::frozen_print;
use super::super::rule::{GAP, MIN_CHAPTER_SLOTS, SHOWN_NEGATIVE, label_name};
use super::super::score::ToJudge;
use super::super::sheet::{Question, slug};
use super::super::volume_test::bar::sha256_hex;
use super::super::volume_test::members::{
    ROWS as O340_ROWS, committed as o340_members, to_manifest,
};
use super::super::volume_test::run::GitFacts;
use super::bars::{Frozen, LINK_NUMBERS, WRONG_PLACEMENTS, derive, dev_verdicts, read_frozen};
use super::control::control_pairs;
use super::judge::{
    Judged, Outcome, Tables, VolumeLine, approach_b, chapter_in_volume, copy_rule, report_text,
    side_cells, to_judge,
};
use super::members::{
    HELD_OUT, ROWS, committed, in_no_held_volume, manifest, name_truth, with_truth,
};
use super::name::{Reading, chapter_text, names_tsv, read_name, same_number};
use super::pairs::{CopyClass, Family, copy_class, pairs, volume_kind};
use super::place::{Chapter, Placed, anchor, place};
use super::run::{
    BARS_FILE, Checkout, LookupLine, PairRow, VERDICTS_PATH, cached_held_out, checkout_facts,
    copy_cell, dev, dev_sheets, freeze, held_out_sheets, lookup_text, preflight, read_lookups,
    read_scores, rejudge, score, scores_text,
};
use super::truth::{Ruling, SHEET_VOLUMES, Wins, extract_missing};
use super::volume_only::{Asked, MOST_LEADERS, five_a_p2, kept_index, settled, volume_leaders};
use crate::fingerprint::variant::Variant;

type Case = (
    &'static str,
    Option<f64>,
    bool,
    Option<(f64, f64)>,
    Option<u32>,
);

/// Each name with its number, extra mark, range and volume hint.
const NAMES: [Case; 20] = [
    (
        "VIZ Media_Chapter 8_ Chapter 8 - Volume 2 (1v0k).cbz",
        Some(8.0),
        false,
        None,
        Some(2),
    ),
    (
        "_q_uintette_Vol.18 Ch.170.5 - Volume 18 Afterword.cbz",
        Some(170.5),
        true,
        None,
        Some(18),
    ),
    (
        "_q_uintette_Ch.193 - Kanna and Mensealer Saikawa (Second Half).cbz",
        Some(193.0),
        false,
        None,
        None,
    ),
    (
        "MangaPlus_Chapter 10_ Put It to Use.cbz",
        Some(10.0),
        false,
        None,
        None,
    ),
    (
        "www.mossyharbour.gg_Chapter 0.1.cbz",
        Some(0.1),
        true,
        None,
        None,
    ),
    (
        "www.mossyharbour.gg_Chapter 246_ The Oni Club and How To Use It.cbz",
        Some(246.0),
        false,
        None,
        None,
    ),
    ("Chapter 118.cbz", Some(118.0), false, None, None),
    (
        "Unknown_Chapter 0_ Oneshot.cbz",
        Some(0.0),
        false,
        None,
        None,
    ),
    (
        "Grand Blue Dreaming - c065_extra (2020).cbz",
        Some(65.0),
        true,
        None,
        None,
    ),
    (
        "Grand Blue Dreaming - c089 (2023).cbz",
        Some(89.0),
        false,
        None,
        None,
    ),
    (
        "Kaguya-sama wo Kataritai - v08 c194.5.cbz",
        Some(194.5),
        true,
        None,
        Some(8),
    ),
    (
        "Spy × Family - c098.1 (2025).cbz",
        Some(98.1),
        true,
        None,
        None,
    ),
    (
        "Kobayashi-san Chi no Meidoragon - v16 c152.5.cbz",
        Some(152.5),
        true,
        None,
        Some(16),
    ),
    (
        "One Piece - Cover Stories - Digital Colored Comics - c035-075 - Buggy's Crew Adventure Chronicles.cbz",
        None,
        false,
        Some((35.0, 75.0)),
        None,
    ),
    ("ch01-15", None, false, Some((1.0, 15.0)), None),
    ("www.mossyharbour.gg_(1v0k).cbz", None, false, None, None),
    ("(1v0k) f.cbz", None, false, None, None),
    ("Oshinoko v13A", None, false, None, Some(13)),
    (
        "Spy × Family - c098 (v2).cbz",
        Some(98.0),
        false,
        None,
        None,
    ),
    ("C9 Scans_Chapter 12.cbz", Some(12.0), false, None, None),
];

#[test]
fn names_read_as_section_1_says() {
    let wrong: Vec<String> = (NAMES.into_iter())
        .filter_map(|(name, number, extra, range, volume_hint)| {
            let want = Reading {
                number,
                extra,
                range,
                volume_hint,
            };
            let got = read_name(name);
            (got != want).then(|| format!("{name}: {got:?}, not {want:?}"))
        })
        .collect();
    assert!(wrong.is_empty(), "{wrong:#?}");
}

#[test]
fn the_number_check_keeps_extras_ranges_and_numberless_apart() {
    let same = [
        ("c001", "Chapter 1"),
        ("c098.1", "Chapter 98.1"),
        ("K Manga_Chapter 96.cbz", "Umlix_Chapter 96.cbz"),
    ];
    let different = [
        ("c089", "c089_extra"),
        ("c035-075", "c035"),
        ("(1v0k) f.cbz", "(1v0k) f.cbz"),
        ("c096", "c097"),
    ];
    let mut wrong = Vec::new();
    for (want, pairs) in [(true, &same[..]), (false, &different[..])] {
        for &(a, b) in pairs {
            for (x, y) in [(a, b), (b, a)] {
                if same_number(&read_name(x), &read_name(y)) != want {
                    wrong.push(format!("same_number({x:?}, {y:?}) is not {want}"));
                }
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

#[test]
fn a_chapter_keeps_its_extra_mark() {
    let cases = [
        (
            "Grand Blue Dreaming - c065_extra (2020).cbz",
            Some("65_extra"),
        ),
        ("Grand Blue Dreaming - c089 (2023).cbz", Some("89")),
        ("Kaguya-sama wo Kataritai - v08 c194.5.cbz", Some("194.5")),
        ("ch01-15", Some("1-15")),
        ("(1v0k) f.cbz", None),
    ];
    let wrong: Vec<String> = (cases.into_iter())
        .filter_map(|(name, want)| {
            let got = chapter_text(&read_name(name));
            (got.as_deref() != want).then(|| format!("{name}: {got:?}, not {want:?}"))
        })
        .collect();
    assert!(wrong.is_empty(), "{wrong:#?}");
}

#[test]
fn committed_chapters_are_what_the_code_reads() {
    let members = committed();
    let chapters: Vec<&Member> = (members.iter())
        .filter(|x| x.kind == Kind::Chapter)
        .collect();
    assert!(!chapters.is_empty(), "members.json holds no chapter");
    let wrong: Vec<String> = (chapters.into_iter())
        .filter_map(|x| {
            let name = x.path.rsplit('/').next().unwrap_or(&x.path);
            let read = chapter_text(&read_name(name));
            (x.chapter != read).then(|| format!("{}: {:?}, read {read:?}", x.path, x.chapter))
        })
        .collect();
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// The names `taiyaku_read`'s own chapter name tests read, each where a right
/// and a wrong reading differ.
const PRODUCT_NAMES: [&str; 12] = [
    "C9 Scans_Ch. 12.cbz",
    "S - c182-228.cbz",
    "S - c182.cbz",
    "c065_extra",
    "c065",
    "Chapter 65",
    "Chapter 65 extra",
    "c100.5",
    "Chapter 8 - Volume 2",
    "Vol.18 Ch.170.5",
    "S (2020).cbz",
    "S - c098 (v2).cbz",
];

/// The last part of each path line 7 lists.
fn listed_names() -> Vec<&'static str> {
    let mut lines = unstamped(include_str!("names.tsv")).lines();
    assert_eq!(
        lines.next().and_then(|h| h.split('\t').next()),
        Some("path")
    );
    let names: Vec<&str> = lines
        .map(|line| {
            let path = line.split('\t').next().unwrap_or(line);
            path.rsplit('/').next().unwrap_or(path)
        })
        .collect();
    assert!(!names.is_empty(), "names.tsv lists no name");
    names
}

/// The server reads chapter pairs at the bars frozen for its print, C′:
/// `chapter_matches` and `print_test/bars.json` state each figure, so neither
/// moves alone.
#[test]
fn the_server_chapter_bars_are_the_frozen_ones() {
    use taiyaku_library::chapter_matches::{COPY_BAR, IN_VOLUME_BAR, MIN_SLOTS};

    let frozen = frozen_print();
    let held = |line: &str, server: f64| {
        let bar = frozen.bar(line);
        assert_eq!(
            server.to_bits(),
            bar.to_bits(),
            "the server's bar is {server}, the {line} line's {bar}"
        );
    };
    held("chapter-in-volume", IN_VOLUME_BAR);
    held("copy", COPY_BAR);
    assert_eq!(MIN_SLOTS, MIN_CHAPTER_SLOTS);
}

/// The copy bar was frozen over `read_name`, so it holds for the server's
/// copy only while the two read every name alike: on each field, a number by
/// its bits, and on its text.
#[test]
fn the_product_reads_every_name_as_the_frozen_reader() {
    let bits = |n: Option<f64>| n.map(f64::to_bits);
    let range_bits = |r: Option<(f64, f64)>| r.map(|(a, b)| (a.to_bits(), b.to_bits()));
    let listed = listed_names();
    let mut wrong = Vec::new();
    for name in listed.iter().copied().chain(PRODUCT_NAMES) {
        let frozen = read_name(name);
        let product = read_chapter_name(name);
        let (text, frozen_text) = (product.text(), chapter_text(&frozen));
        let agree = bits(product.number) == bits(frozen.number)
            && product.extra == frozen.extra
            && range_bits(product.range) == range_bits(frozen.range)
            && product.volume_hint == frozen.volume_hint
            && text == frozen_text;
        if !agree {
            wrong.push(format!(
                "{name}: {product:?} {text:?}, frozen {frozen:?} {frozen_text:?}"
            ));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
    let read: Vec<Reading> = listed.iter().map(|name| read_name(name)).collect();
    let ranges = read.iter().filter(|r| r.range.is_some()).count();
    let extras = read.iter().filter(|r| r.extra).count();
    let hints = read.iter().filter(|r| r.volume_hint.is_some()).count();
    assert!(
        ranges > 0 && extras > 0 && hints > 0,
        "names.tsv held {ranges} ranges, {extras} extras and {hints} volume hints"
    );
}

/// The number check picks which chapters are scored as copies, so the
/// server's must answer as the frozen one does. Each listed name either reader
/// numbers meets every name of its whole number, by either reading, so a
/// fraction meets its whole chapter and an extra its plain one; names of two
/// whole numbers answer no by both readings and would only grow the count.
#[test]
fn the_product_number_check_is_the_frozen_one() {
    let mut by_whole: BTreeMap<u64, Vec<&str>> = BTreeMap::new();
    for name in listed_names() {
        let mut wholes: Vec<u64> = [read_name(name).number, read_chapter_name(name).number]
            .into_iter()
            .flatten()
            .map(|n| n.floor().to_bits())
            .collect();
        wholes.dedup();
        for whole in wholes {
            by_whole.entry(whole).or_default().push(name);
        }
    }
    let mut wrong = Vec::new();
    let mut check = |group: &[&str]| {
        let mut answers = [0_usize; 2];
        for &x in group {
            for &y in group {
                let want = same_number(&read_name(x), &read_name(y));
                let got = same_chapter_number(&read_chapter_name(x), &read_chapter_name(y));
                if got != want {
                    wrong.push(format!("{x:?} and {y:?}: {got}, not {want}"));
                }
                // A name is always of its own number, so only two names
                // count towards the tally that shows the groups are not of one.
                if x != y {
                    answers[usize::from(want)] += 1;
                }
            }
        }
        answers
    };
    let [no, yes] = (by_whole.values()).fold([0, 0], |[no, yes], group| {
        let [n, y] = check(group);
        [no + n, yes + y]
    });
    check(&PRODUCT_NAMES);
    assert!(wrong.is_empty(), "{wrong:#?}");
    assert!(
        no > 0 && yes > 0,
        "names.tsv's pairs of one whole number answered no {no} times and yes {yes}"
    );
}

/// The chapter members of the design's held-out series, by series.
const HELD_OUT_CHAPTERS: [(&str, usize); 11] = [
    ("chainsaw-man", 57),
    ("dandadan", 168),
    ("ruridragon", 156),
    ("tongari", 25),
    ("frieren", 186),
    ("spy-x-family", 162),
    ("grand-blue", 20),
    ("maoujou", 56),
    ("ore-dake", 200),
    ("kobayashi-iruru", 18),
    ("kaguya-kataritai", 206),
];

const DEV_TITLETREE: &str = "Titletree/mangas/MarshFen (EN)/Miss Kobayashi's Dragon Maid/";

#[test]
fn the_held_out_chapters_are_the_designs() {
    let m = manifest();
    let chapters: Vec<&Member> = (m.members.iter())
        .filter(|x| x.kind == Kind::Chapter)
        .collect();
    let mut by_series: BTreeMap<&str, usize> = BTreeMap::new();
    for x in chapters
        .iter()
        .filter(|x| HELD_OUT.contains(&x.series.as_str()))
    {
        *by_series.entry(x.series.as_str()).or_default() += 1;
        assert_eq!(x.split, Split::HeldOut, "{}", x.path);
    }
    let want: BTreeMap<&str, usize> = HELD_OUT_CHAPTERS.into_iter().collect();
    assert_eq!(by_series, want);
    assert_eq!(by_series.values().sum::<usize>(), 1_254);

    let dev: Vec<&&Member> = (chapters.iter())
        .filter(|x| x.path.starts_with(DEV_TITLETREE))
        .collect();
    assert_eq!(dev.len(), 58);
    for x in dev {
        assert_eq!(x.split, Split::Dev, "{}", x.path);
    }
}

#[test]
fn every_titletree_member_has_one_key() {
    for row in &ROWS {
        let titletree = row.dir.starts_with("Titletree/");
        assert_eq!(
            row.edition == "en-web",
            titletree,
            "{}: {}",
            row.dir,
            row.edition
        );
    }
    let m = manifest();
    for x in &m.members {
        let titletree = x.path.starts_with("Titletree/");
        assert_eq!(
            x.edition == "en-web",
            titletree,
            "{}: {}",
            x.path,
            x.edition
        );
    }
}

fn pr1() -> Manifest {
    serde_json::from_str(include_str!("../manifest.json")).expect("manifest.json parses")
}

/// A member's fields as JSON, its split left out.
fn without_split(x: &Member) -> serde_json::Value {
    let mut value = serde_json::to_value(x).expect("a member serialises");
    value
        .as_object_mut()
        .expect("a member is an object")
        .remove("split");
    value
}

#[test]
fn pr1_and_o340_members_keep_their_fields() {
    let m = manifest();
    let by_path: BTreeMap<&str, &Member> =
        (m.members.iter()).map(|x| (x.path.as_str(), x)).collect();
    assert_eq!(by_path.len(), m.members.len(), "two members share a path");
    for x in &m.members {
        assert!(
            !matches!(x.kind, Kind::Issue | Kind::Collected),
            "{}: {:?}",
            x.path,
            x.kind
        );
    }

    let pr1 = pr1();
    let kept = (pr1.members.iter()).filter(|x| !matches!(x.kind, Kind::Issue | Kind::Collected));
    for x in kept {
        let Some(y) = by_path.get(x.path.as_str()) else {
            panic!("{}: PR 1's member is missing", x.path);
        };
        assert_eq!(without_split(y), without_split(x), "{}", x.path);
        let held_out = matches!(x.series.as_str(), "chainsaw-man" | "dandadan");
        let want = if held_out { Split::HeldOut } else { Split::Dev };
        assert_eq!(y.split, want, "{}", x.path);
    }
    assert_eq!(
        serde_json::to_value(&m.adjudications).expect("adjudications serialise"),
        serde_json::to_value(&pr1.adjudications).expect("adjudications serialise"),
    );

    let o340 = to_manifest(&o340_members());
    for x in &o340.members {
        let Some(y) = by_path.get(x.path.as_str()) else {
            panic!("{}: O340's member is missing", x.path);
        };
        assert_eq!(without_split(y), without_split(x), "{}", x.path);
        let held_out = matches!(x.series.as_str(), "tongari" | "ruridragon");
        let want = if held_out { Split::HeldOut } else { Split::Dev };
        assert_eq!(y.split, want, "{}", x.path);
    }
}

/// The text after the first line, which is the stamp.
fn unstamped(text: &str) -> &str {
    text.split_once('\n').map_or("", |(_, rest)| rest)
}

#[test]
fn names_tsv_is_the_committed_list() {
    let written = names_tsv("# test", &manifest().members);
    assert_eq!(unstamped(&written), unstamped(include_str!("names.tsv")));
}

/// The digests in `bars.json` that cover committed text: the members, the
/// names and the dev verdicts in `verdicts.json`. They need no library, so an
/// edit to any of them that leaves its digest behind fails here. The other two
/// cover the dev scores, which only a run with a library reads.
#[test]
fn the_frozen_bars_digest_the_committed_members_names_and_dev_verdicts() {
    let frozen = read_frozen(include_str!("bars.json")).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(
        frozen.members_sha256,
        sha256_hex(include_str!("members.json")),
        "members_sha256"
    );
    assert_eq!(
        frozen.names_sha256,
        sha256_hex(include_str!("names.tsv")),
        "names_sha256"
    );

    let m = manifest();
    let all: Vec<Adjudication> =
        serde_json::from_str(include_str!("verdicts.json")).expect("verdicts.json parses");
    let at: HashMap<&str, usize> = (m.members.iter().enumerate())
        .map(|(k, x)| (x.path.as_str(), k))
        .collect();
    // The verdicts' own pairs stand in for the scored ones, so nothing here
    // checks that a verdict's pair was scored.
    let pairs: Vec<(usize, usize)> = (all.iter())
        .map(|v| (at[v.a.as_str()], at[v.b.as_str()]))
        .collect();
    let dev = dev_verdicts(&m, &at, &pairs, &all).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(
        frozen.dev_verdicts_sha256,
        sha256_hex(&serde_json::to_string(&dev).expect("the verdicts serialise")),
        "dev_verdicts_sha256"
    );
}

/// Each held-out series' volumes the truth sheet may list, in number order:
/// the English volume of each number, or the raw where no English one is
/// held.
fn sheet_candidates(m: &Manifest) -> BTreeMap<&str, BTreeMap<u32, &str>> {
    let mut by_series: BTreeMap<&str, BTreeMap<u32, &str>> = BTreeMap::new();
    let held = (m.members.iter()).filter(|x| x.kind == Kind::Volume && x.split == Split::HeldOut);
    for x in held {
        let Some((n, _)) = x.volumes else { continue };
        let numbered = by_series.entry(x.series.as_str()).or_default();
        match x.edition.as_str() {
            "en" => {
                numbered.insert(n, x.path.as_str());
            }
            "raw" => {
                numbered.entry(n).or_insert(x.path.as_str());
            }
            _ => {}
        }
    }
    by_series
}

/// Each series' lowest whole chapter number, an extra's left out.
fn lowest_whole_chapter(m: &Manifest) -> BTreeMap<&str, f64> {
    let mut lowest: BTreeMap<&str, f64> = BTreeMap::new();
    for x in (m.members.iter()).filter(|x| x.kind == Kind::Chapter) {
        let r = read_name(x.path.rsplit('/').next().unwrap_or(&x.path));
        let Some(n) = r.number.filter(|n| n.fract() == 0.0 && !r.extra) else {
            continue;
        };
        let low = lowest.entry(x.series.as_str()).or_insert(n);
        *low = low.min(n);
    }
    lowest
}

/// The truth sheet lists each series' volumes back from its last held one:
/// all of them where its chapters start at 0 or 1, else at least the last
/// three, so that a contents range can reach the series' lowest chapter.
#[test]
fn the_sheet_lists_each_series_volumes_back_from_its_last() {
    let m = manifest();
    let candidates = sheet_candidates(&m);
    let lowest = lowest_whole_chapter(&m);
    let mut slugs = BTreeSet::new();
    let mut listed: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
    for &volume in SHEET_VOLUMES {
        assert!(slugs.insert(slug(volume)), "{volume}: shares a directory");
        let Some(x) = m.members.iter().find(|x| x.path == volume) else {
            panic!("{volume}: not a member");
        };
        listed.entry(x.series.as_str()).or_default().push(volume);
    }
    assert_eq!(
        listed.keys().collect::<Vec<_>>(),
        candidates.keys().collect::<Vec<_>>(),
        "not every held-out series with a volume held is listed"
    );
    for (series, volumes) in &listed {
        let all: Vec<&str> = candidates[series].values().copied().collect();
        let tail = &all[all.len().saturating_sub(volumes.len())..];
        assert_eq!(volumes.as_slice(), tail, "{series}");
        let wanted = if lowest.get(series).is_some_and(|&n| n <= 1.0) {
            all.len()
        } else {
            all.len().min(3)
        };
        assert!(volumes.len() >= wanted, "{series}: {volumes:#?}");
    }
}

const A: &str = "Volumes/A v01.cbz";
const B: &str = "Volumes/B v01.cbz";
const C: &str = "Volumes/C v01.cbz";

/// A library holding `A` (3 pages) and `B` (2), and where its truth goes.
fn truth_library(tag: &str) -> (TempDir, PathBuf, PathBuf) {
    let dir = TempDir::new(tag);
    let volumes = dir.join("library/Volumes");
    std::fs::create_dir_all(&volumes).expect("create the fixture library");
    let _ = cbz_pages(&volumes, "A v01.cbz", 3, 0);
    let _ = cbz_pages(&volumes, "B v01.cbz", 2, 50);
    let (library, out) = (dir.join("library"), dir.join("truth"));
    (dir, library, out)
}

fn index_lines(out: &Path) -> Vec<String> {
    let index = std::fs::read_to_string(out.join("index.tsv")).expect("the index");
    index.lines().map(str::to_owned).collect()
}

fn index_row(volume: &str, pages: u32) -> String {
    format!("{}\t{pages}\t{volume}", slug(volume))
}

fn pages_in(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = (std::fs::read_dir(dir).expect("the volume's directory"))
        .map(|e| {
            e.expect("an entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    names.sort();
    names
}

#[test]
fn a_rerun_extracts_only_what_the_list_added() {
    let (_dir, library, out) = truth_library("chapter-truth-rerun");
    assert_eq!(extract_missing(&library, &out, &[A], 12, "# one"), Ok(1));
    // Stands for a page someone is transcribing from.
    let kept = out.join(slug(A)).join("p00.jpg");
    std::fs::write(&kept, b"kept").expect("mark a page");

    assert_eq!(extract_missing(&library, &out, &[A, B], 12, "# two"), Ok(1));
    assert_eq!(std::fs::read(&kept).expect("the marked page"), b"kept");
    assert_eq!(pages_in(&out.join(slug(B))), ["p00.jpg", "p01.jpg"]);
    let both = [
        "# two".to_owned(),
        "slug\tpages\tpath".to_owned(),
        index_row(A, 3),
        index_row(B, 2),
    ];
    assert_eq!(index_lines(&out), both);

    assert_eq!(
        extract_missing(&library, &out, &[A, B], 12, "# three"),
        Ok(0)
    );
    assert_eq!(
        index_lines(&out),
        both,
        "nothing extracted, nothing rewritten"
    );

    std::fs::remove_dir_all(out.join(slug(B))).expect("remove B's pages");
    assert_eq!(
        extract_missing(&library, &out, &[B, A], 12, "# four"),
        Ok(1)
    );
    assert_eq!(std::fs::read(&kept).expect("the marked page"), b"kept");
    assert_eq!(
        index_lines(&out),
        [
            "# four".to_owned(),
            "slug\tpages\tpath".to_owned(),
            index_row(B, 2),
            index_row(A, 3),
        ]
    );
}

#[test]
fn a_volume_that_failed_is_extracted_again() {
    let (_dir, library, out) = truth_library("chapter-truth-failed");
    // A failure partway leaves the volume's directory behind.
    std::fs::create_dir_all(out.join(slug(C))).expect("a partial directory");
    let err = extract_missing(&library, &out, &[A, C], 12, "# one").expect_err("C is absent");
    assert!(err.contains("C v01"), "{err}");
    let lines = index_lines(&out);
    assert_eq!(lines[2], index_row(A, 3));
    assert!(
        lines[3].starts_with(&format!("{}\terror: ", slug(C))),
        "{lines:#?}"
    );

    let _ = cbz_pages(&library.join("Volumes"), "C v01.cbz", 4, 90);
    assert_eq!(extract_missing(&library, &out, &[A, C], 12, "# two"), Ok(1));
    assert_eq!(index_lines(&out)[2..], [index_row(A, 3), index_row(C, 4)]);
}

/// A member of the synthetic series `series` named `file`, its volume or
/// its chapter read from the name.
fn synthetic(series: &str, kind: Kind, file: &str) -> Member {
    let r = read_name(file);
    Member {
        path: format!("{series}/{file}"),
        series: series.to_owned(),
        franchise: series.to_owned(),
        edition: "en".to_owned(),
        kind,
        volumes: (kind == Kind::Volume)
            .then(|| r.volume_hint.map(|v| (v, v)))
            .flatten(),
        copy: None,
        chapter: (kind == Kind::Chapter).then(|| chapter_text(&r)).flatten(),
        in_volume: None,
        after_volume: None,
        issue: None,
        issues: None,
        ltr: false,
        split: Split::HeldOut,
        truth: None,
    }
}

/// Series `s`, holding v01–v03 and v05, with `chapters`, and series
/// `bare`, holding no volume, with `Vol.1 Ch.1`.
fn hinted(chapters: &[&str]) -> Manifest {
    let volumes =
        ["v01.cbz", "v02.cbz", "v03.cbz", "v05.cbz"].map(|v| synthetic("s", Kind::Volume, v));
    let members = (volumes.into_iter())
        .chain(chapters.iter().map(|c| synthetic("s", Kind::Chapter, c)))
        .chain([synthetic("bare", Kind::Chapter, "Vol.1 Ch.1.cbz")])
        .collect();
    Manifest {
        members,
        adjudications: Vec::new(),
    }
}

/// The contents page of the volume at `path`, printing `first`–`last`.
fn page(path: &str, first: u32, last: u32) -> Printed {
    Printed {
        path: path.to_owned(),
        first: Some(first),
        last: Some(last),
        issues: None,
    }
}

/// `s`'s contents pages: v02 prints 6–14, and v05, the last held, 30–35.
fn printed() -> Transcription {
    Transcription {
        volumes: vec![page("s/v02.cbz", 6, 14), page("s/v05.cbz", 30, 35)],
    }
}

fn at(m: &Manifest, path: &str) -> usize {
    (m.members.iter())
        .position(|x| x.path == path)
        .unwrap_or_else(|| panic!("{path}: no member"))
}

/// A member's volume, the volume it follows, and its truth.
fn truth_of(m: &Manifest, path: &str) -> (Option<u32>, Option<u32>, Option<String>) {
    let x = &m.members[at(m, path)];
    (x.in_volume, x.after_volume, x.truth.clone())
}

#[test]
fn name_truth_by_example() {
    let mut m = hinted(&[
        "Vol.2 Ch.9.cbz",
        "Vol.5 Ch.30.cbz",
        "Vol.4 Ch.20.cbz",
        "Vol.7 Ch.40.cbz",
        "Vol.18 Ch.170.5.cbz",
        "Vol.2 Ch.0.cbz",
        "Ch.50.cbz",
    ]);
    name_truth(
        &mut m,
        &Transcription {
            volumes: Vec::new(),
        },
        &[],
    )
    .expect("no contents page to disagree with");
    let name = Some("name".to_owned());
    let want = [
        ("s/Vol.2 Ch.9.cbz", (Some(2), None, name.clone()), false),
        ("s/Vol.5 Ch.30.cbz", (Some(5), None, name.clone()), false),
        ("s/Vol.4 Ch.20.cbz", (Some(4), None, name.clone()), true),
        ("s/Vol.7 Ch.40.cbz", (None, Some(5), name), true),
        ("s/Vol.18 Ch.170.5.cbz", (None, None, None), false),
        ("s/Vol.2 Ch.0.cbz", (None, None, None), false),
        ("s/Ch.50.cbz", (None, None, None), false),
        ("bare/Vol.1 Ch.1.cbz", (None, None, None), true),
    ];
    for (path, truth, nowhere) in want {
        assert_eq!(truth_of(&m, path), truth, "{path}");
        assert_eq!(in_no_held_volume(&m, at(&m, path)), nowhere, "{path}");
    }

    let mut m = hinted(&[
        "Vol.3 Ch.10.cbz",
        "Vol.5 Ch.36.cbz",
        "Vol.2 Ch.9.cbz",
        "Vol.7 Ch.40.cbz",
        "Vol.4 Ch.20.cbz",
    ]);
    apply_truth(&mut m, &printed(), RENUMBERED).expect("the pages agree");
    let before = serde_json::to_value(&m.members).expect("members serialise");
    let why = name_truth(&mut m, &printed(), &[]).expect_err("two names disagree with a page");
    assert_eq!(
        why.lines().collect::<Vec<_>>(),
        [
            "s/Vol.3 Ch.10.cbz: in v3 by its name, in v2 by contents:s/v02.cbz",
            "s/Vol.5 Ch.36.cbz: in v5 by its name, after v5 by contents:s/v05.cbz",
        ]
    );
    let after = serde_json::to_value(&m.members).expect("members serialise");
    assert_eq!(after, before, "a refusal sets nothing");
}

#[test]
fn the_owners_ruling_settles_a_disagreement() {
    let library = || {
        let mut m = hinted(&["Vol.3 Ch.10.cbz", "Vol.5 Ch.36.cbz", "Vol.4 Ch.20.cbz"]);
        apply_truth(&mut m, &printed(), RENUMBERED).expect("the pages agree");
        m
    };
    let ruling = |path, wins| Ruling {
        path,
        wins,
        date: "2026-12-02",
    };
    let rulings = [
        ruling("s/Vol.3 Ch.10.cbz", Wins::Print),
        ruling("s/Vol.5 Ch.36.cbz", Wins::Name),
    ];
    let mut m = library();
    name_truth(&mut m, &printed(), &rulings).expect("each disagreement has a ruling");
    assert_eq!(
        truth_of(&m, "s/Vol.3 Ch.10.cbz"),
        (Some(2), None, Some("contents:s/v02.cbz".to_owned()))
    );
    assert_eq!(
        truth_of(&m, "s/Vol.5 Ch.36.cbz"),
        (Some(5), None, Some("name; owner 2026-12-02".to_owned()))
    );
    assert_eq!(
        truth_of(&m, "s/Vol.4 Ch.20.cbz"),
        (Some(4), None, Some("name".to_owned()))
    );

    let stale = [
        rulings[0],
        rulings[1],
        ruling("s/Vol.4 Ch.20.cbz", Wins::Name),
    ];
    assert_eq!(
        name_truth(&mut library(), &printed(), &stale),
        Err(
            "s/Vol.4 Ch.20.cbz: the owner's ruling of 2026-12-02 settles no disagreement"
                .to_owned()
        )
    );
}

#[test]
fn the_truth_is_set_on_the_added_chapters_alone_and_a_rerun_keeps_it() {
    let mut m = hinted(&["Vol.3 Ch.10.cbz", "Vol.4 Ch.20.cbz"]);
    // A chapter of the first measurement, placed by its name, which v02's
    // range contradicts.
    let mut pr1 = synthetic("s", Kind::Chapter, "v01 c012.cbz");
    (pr1.in_volume, pr1.truth) = (Some(1), Some("name".to_owned()));
    m.members.push(pr1.clone());
    let added: Vec<Member> = (m.members.iter())
        .filter(|x| x.kind == Kind::Chapter && x.path != pr1.path)
        .cloned()
        .collect();
    let rulings = [Ruling {
        path: "s/Vol.3 Ch.10.cbz",
        wins: Wins::Name,
        date: "2026-12-02",
    }];
    let (once, _) =
        with_truth(m.clone(), &added, &printed(), &rulings).expect("PR 1's chapter is left out");
    let set = |x: &Member| (x.path.clone(), x.in_volume, x.after_volume, x.truth.clone());
    assert_eq!(
        once.iter().map(set).collect::<Vec<_>>(),
        [
            (
                "s/Vol.3 Ch.10.cbz".to_owned(),
                Some(3),
                None,
                Some("name; owner 2026-12-02".to_owned())
            ),
            (
                "s/Vol.4 Ch.20.cbz".to_owned(),
                Some(4),
                None,
                Some("name".to_owned())
            ),
            ("bare/Vol.1 Ch.1.cbz".to_owned(), None, None, None),
        ]
    );

    let written: BTreeMap<&str, &Member> = once.iter().map(|x| (x.path.as_str(), x)).collect();
    let mut rerun = m.clone();
    for x in &mut rerun.members {
        if let Some(y) = written.get(x.path.as_str()) {
            *x = (*y).clone();
        }
    }
    let (twice, _) = with_truth(rerun, &once, &printed(), &rulings).expect("a rerun");
    let json = |ms: &[Member]| serde_json::to_value(ms).expect("members serialise");
    assert_eq!(json(&twice), json(&once));
}

/// Over every member the test scores: one member per path, a placed member
/// placed once and by a named source, no fractional or zero chapter placed,
/// and each in a directory a table names. It prints the split of each
/// held-out series' chapters that the pre-registration quotes.
#[test]
fn the_chapter_members_are_consistent() {
    let m = manifest();
    let dirs: BTreeSet<&str> = (ROWS.iter().chain(TABLE).chain(&O340_ROWS))
        .map(|r| r.dir)
        .collect();
    let mut paths = BTreeSet::new();
    for x in &m.members {
        assert!(paths.insert(x.path.as_str()), "{}: two members", x.path);
        let both = x.in_volume.is_some() && x.after_volume.is_some();
        assert!(!both, "{}: in a volume and after one", x.path);
        let placed = x.in_volume.is_some() || x.after_volume.is_some();
        assert!(
            !placed || x.truth.is_some(),
            "{}: placed by nothing",
            x.path
        );
        let number = (x.chapter.as_deref())
            .filter(|_| x.kind == Kind::Chapter)
            .and_then(|c| c.parse::<f64>().ok());
        let fractional_or_zero = number.is_some_and(|n| n == 0.0 || n.fract() != 0.0);
        assert!(
            !(placed && fractional_or_zero),
            "{}: a fractional or zero chapter placed",
            x.path
        );
        let dir = x.path.rsplit_once('/').map_or("", |(dir, _)| dir);
        assert!(dirs.contains(dir), "{}: in no row's directory", x.path);
    }
    for series in HELD_OUT {
        let (mut inside, mut nowhere, mut unlabelled) = (0, 0, 0);
        let chapters = (m.members.iter().enumerate())
            .filter(|(_, x)| x.kind == Kind::Chapter && x.series == series);
        for (i, x) in chapters {
            if in_no_held_volume(&m, i) {
                nowhere += 1;
            } else if x.in_volume.is_some() {
                inside += 1;
            } else {
                unlabelled += 1;
            }
        }
        println!(
            "{series:16} {inside:4} inside a held volume  {nowhere:4} in no held volume  \
             {unlabelled:4} unlabelled"
        );
    }
}

/// Series `g` holds v01, v02 and v04 and prints 6–10 in v02 and 16–20 in v04;
/// `h` holds v01 and v05, printing 1–5 and 20–25; `k` holds v01–v03 and
/// prints 1–5 in v01 and 11–15 in v03.
#[test]
fn a_chapter_between_two_ranges_takes_the_volume_not_held() {
    let volumes = [
        ("g", "v01.cbz"),
        ("g", "v02.cbz"),
        ("g", "v04.cbz"),
        ("h", "v01.cbz"),
        ("h", "v05.cbz"),
        ("k", "v01.cbz"),
        ("k", "v02.cbz"),
        ("k", "v03.cbz"),
    ];
    let chapters = [
        ("g", "c010.cbz"),
        ("g", "c011.cbz"),
        ("g", "c015.cbz"),
        ("g", "c016.cbz"),
        ("g", "c012.5.cbz"),
        ("g", "c013_extra.cbz"),
        ("h", "c010.cbz"),
        ("k", "c008.cbz"),
    ];
    let members: Vec<Member> = (volumes.iter())
        .map(|&(s, v)| synthetic(s, Kind::Volume, v))
        .chain(
            chapters
                .iter()
                .map(|&(s, c)| synthetic(s, Kind::Chapter, c)),
        )
        .collect();
    let added: Vec<Member> = (members.iter())
        .filter(|x| x.kind == Kind::Chapter)
        .cloned()
        .collect();
    let t = Transcription {
        volumes: vec![
            page("g/v02.cbz", 6, 10),
            page("g/v04.cbz", 16, 20),
            page("h/v01.cbz", 1, 5),
            page("h/v05.cbz", 20, 25),
            page("k/v01.cbz", 1, 5),
            page("k/v03.cbz", 11, 15),
        ],
    };
    let m = Manifest {
        members,
        adjudications: Vec::new(),
    };
    let (set, for_owner) = with_truth(m.clone(), &added, &t, &[]).expect("nothing disagrees");
    let gap = Some("contents-gap:g/v02.cbz to g/v04.cbz".to_owned());
    let want = [
        (
            "g/c010.cbz",
            (Some(2), None, Some("contents:g/v02.cbz".to_owned())),
        ),
        ("g/c011.cbz", (Some(3), None, gap.clone())),
        ("g/c015.cbz", (Some(3), None, gap)),
        (
            "g/c016.cbz",
            (Some(4), None, Some("contents:g/v04.cbz".to_owned())),
        ),
        ("g/c012.5.cbz", (None, None, None)),
        ("g/c013_extra.cbz", (None, None, None)),
        ("h/c010.cbz", (None, None, None)),
        ("k/c008.cbz", (None, None, None)),
    ];
    let mut placed = m;
    placed.members.retain(|x| x.kind != Kind::Chapter);
    placed.members.extend(set);
    for (path, truth) in want {
        assert_eq!(truth_of(&placed, path), truth, "{path}");
    }
    assert!(in_no_held_volume(&placed, at(&placed, "g/c011.cbz")));
    assert_eq!(
        for_owner,
        ["h/c010.cbz: between h/v01.cbz and h/v05.cbz, with v2–v4 not held"]
    );
}

/// Series `s` holds v01–v03 and v05 and prints 6–14 in v02 and 30–35 in v05,
/// v03 untranscribed; series `o` holds v01–v05 and prints 6–14 in v02 and
/// 15–20 in v03. No page places these chapters, but each names a volume a
/// page rules out, as a later volume prints later chapters.
#[test]
fn a_name_a_printed_range_rules_out_waits_for_the_owner() {
    let mut m = hinted(&["Vol.2 Ch.20.cbz", "Vol.7 Ch.25.cbz", "Vol.3 Ch.21.cbz"]);
    let o = ["v01.cbz", "v02.cbz", "v03.cbz", "v04.cbz", "v05.cbz"];
    m.members.extend(o.map(|v| synthetic("o", Kind::Volume, v)));
    m.members
        .extend(["Vol.3 Ch.3.cbz", "Vol.1 Ch.22.cbz"].map(|c| synthetic("o", Kind::Chapter, c)));
    let mut t = printed();
    t.volumes
        .extend([page("o/v02.cbz", 6, 14), page("o/v03.cbz", 15, 20)]);
    apply_truth(&mut m, &t, RENUMBERED).expect("the pages agree");
    let before = serde_json::to_value(&m.members).expect("members serialise");
    let why = name_truth(&mut m, &t, &[]).expect_err("four names a page rules out");
    assert_eq!(
        why.lines().collect::<Vec<_>>(),
        [
            "s/Vol.2 Ch.20.cbz: in v2 by its name, s/v02.cbz prints 6–14",
            "s/Vol.7 Ch.25.cbz: after v5 by its name, s/v05.cbz prints 30–35",
            "o/Vol.3 Ch.3.cbz: in v3 by its name, o/v02.cbz prints 6–14",
            "o/Vol.1 Ch.22.cbz: in v1 by its name, o/v02.cbz prints 6–14",
        ]
    );
    let after = serde_json::to_value(&m.members).expect("members serialise");
    assert_eq!(after, before, "a refusal sets nothing");

    let ruling = |path, wins| Ruling {
        path,
        wins,
        date: "2026-12-02",
    };
    let rulings = [
        ruling("s/Vol.2 Ch.20.cbz", Wins::Print),
        ruling("s/Vol.7 Ch.25.cbz", Wins::Name),
        ruling("o/Vol.3 Ch.3.cbz", Wins::Print),
        ruling("o/Vol.1 Ch.22.cbz", Wins::Print),
    ];
    name_truth(&mut m, &t, &rulings).expect("each has a ruling");
    let owner = Some("name; owner 2026-12-02".to_owned());
    assert_eq!(truth_of(&m, "s/Vol.2 Ch.20.cbz"), (None, None, None));
    assert_eq!(truth_of(&m, "s/Vol.7 Ch.25.cbz"), (None, Some(5), owner));
    assert_eq!(
        truth_of(&m, "s/Vol.3 Ch.21.cbz"),
        (Some(3), None, Some("name".to_owned()))
    );
}

/// A member of series `series` at `path`, in `split`, its number read
/// from the name.
fn at_path(series: &str, kind: Kind, path: &str, split: Split) -> Member {
    let file = path.rsplit('/').next().unwrap_or(path);
    Member {
        path: path.to_owned(),
        split,
        ..synthetic(series, kind, file)
    }
}

const A_VOLUMES: [&str; 5] = [
    "a/v01.cbz",
    "a/v02.cbz",
    "a/v03.cbz",
    "a/raw/v01.cbz",
    "a/raw/v02.cbz",
];

/// Series `a` holds en v01–v03 and raw v01–v02, its c5 in v01 and its c30
/// after v03; series `b`, in `b_split`, holds v01 and has a c5 of its own.
/// `b`'s volume comes before the chapters and `a`'s after them, so
/// `pairs` meets a pair from either end and must put it in order.
fn two_series(b_split: Split) -> Manifest {
    let a = |kind, file: &str| at_path("a", kind, file, Split::Dev);
    let mut c5 = a(Kind::Chapter, "a/c005.cbz");
    c5.in_volume = Some(1);
    let mut c30 = a(Kind::Chapter, "a/c030.cbz");
    c30.after_volume = Some(3);
    let mut members = vec![
        at_path("b", Kind::Volume, "b/v01.cbz", b_split),
        c30,
        at_path("b", Kind::Chapter, "b/c005.cbz", b_split),
        c5,
    ];
    members.extend(A_VOLUMES.map(|v| a(Kind::Volume, v)));
    for x in members.iter_mut().filter(|x| x.path.starts_with("a/raw/")) {
        x.edition = "raw".to_owned();
    }
    Manifest {
        members,
        adjudications: Vec::new(),
    }
}

type Named<'m> = BTreeMap<(&'m str, &'m str), BTreeSet<Family>>;

/// `pairs`' list by the two paths, each pair checked to come once, as
/// `(i, j)` with `i < j`.
fn named<'m>(m: &'m Manifest, got: &[((usize, usize), BTreeSet<Family>)]) -> Named<'m> {
    let mut out = Named::new();
    for ((i, j), families) in got {
        assert!(i < j, "({i}, {j}) is not in order");
        let (x, y) = (m.members[*i].path.as_str(), m.members[*j].path.as_str());
        let fresh = out.insert((x.min(y), x.max(y)), families.clone());
        assert!(fresh.is_none(), "{x} and {y}: twice");
    }
    out
}

fn expected<'m>(listed: &[(&'m str, &'m str, &[Family])]) -> Named<'m> {
    (listed.iter())
        .map(|&(x, y, f)| ((x.min(y), x.max(y)), f.iter().copied().collect()))
        .collect()
}

#[test]
fn pair_families_by_example() {
    use Family::{EveryVolume as Every, OwnVolumes as Own, SameNumber, SameSeries};
    let (c5, c30, b5, b1) = ("a/c005.cbz", "a/c030.cbz", "b/c005.cbz", "b/v01.cbz");
    let mut listed: Vec<(&str, &str, &[Family])> = vec![
        (c30, b1, &[Every]),
        (b5, b1, &[Own]),
        (c5, b5, &[SameNumber]),
        (c5, c30, &[SameSeries]),
    ];
    for v in A_VOLUMES {
        listed.push((c5, v, &[Own]));
        listed.push((c30, v, &[Own, Every]));
    }
    let all = expected(&listed);

    let m = two_series(Split::Dev);
    assert_eq!(named(&m, &pairs(&m, &[], Split::Dev)), all);
    assert!(pairs(&m, &[], Split::HeldOut).is_empty());

    let mut leaders = vec![Vec::new(); m.members.len()];
    leaders[at(&m, c5)] = vec![at(&m, b1)];
    let mut led = all.clone();
    led.insert((c5, b1), [Own].into());
    assert_eq!(named(&m, &pairs(&m, &leaders, Split::Dev)), led);

    let m = two_series(Split::HeldOut);
    let (b, a): (Named, Named) =
        (all.into_iter()).partition(|((x, y), _)| x.starts_with("b/") || y.starts_with("b/"));
    assert_eq!(named(&m, &pairs(&m, &[], Split::Dev)), a);
    assert_eq!(named(&m, &pairs(&m, &[], Split::HeldOut)), b);
}

/// Two members' series and paths, and their class.
type CopyCase = ((&'static str, String), (&'static str, String), CopyClass);

#[test]
fn copy_classes_by_example() {
    use CopyClass::{Copy, DifferentNumber, Unlabelled, Wrong};
    const WITCH: &str = "Titletree/mangas/Cuvra (EN)/Witch Hat Atelier/";
    const RURI: &str = "Titletree/mangas/Cuvra (EN)/RuriDragon/";
    const KEYSITE: &str = "Titletree/mangas/Mossyharbour (EN)/";
    let cases: [CopyCase; 8] = [
        (
            ("tongari", format!("{WITCH}K Manga_Chapter 96.cbz")),
            ("tongari", format!("{WITCH}Umlix_Chapter 96.cbz")),
            Copy,
        ),
        (
            (
                "spy-x-family",
                "Chapters/Spy × Family/Spy × Family - c112.1 (2025).cbz".to_owned(),
            ),
            (
                "spy-x-family",
                format!("{KEYSITE}Spy X Family/www.mossyharbour.gg_Chapter 112.1.cbz"),
            ),
            Unlabelled,
        ),
        (
            (
                "ruridragon",
                format!("{RURI}Unknown_Chapter 0_ Oneshot.cbz"),
            ),
            ("ruridragon", format!("{RURI}MangaPlus_Chapter 0.cbz")),
            Unlabelled,
        ),
        (
            (
                "dandadan",
                format!("{KEYSITE}Dandadan/www.mossyharbour.gg_Chapter 100.cbz"),
            ),
            (
                "spy-x-family",
                format!("{KEYSITE}Spy X Family/www.mossyharbour.gg_Chapter 100.cbz"),
            ),
            Wrong,
        ),
        (
            (
                "grand-blue",
                "Chapters/Grand Blue Dreaming/Grand Blue Dreaming - c089 (2023).cbz".to_owned(),
            ),
            (
                "grand-blue",
                "Chapters/Grand Blue Dreaming/Grand Blue Dreaming - c089_extra (2023).cbz"
                    .to_owned(),
            ),
            DifferentNumber,
        ),
        (
            (
                "dandadan",
                format!("{KEYSITE}Dandadan/www.mossyharbour.gg_(1v0k).cbz"),
            ),
            (
                "dandadan",
                format!("{KEYSITE}Dandadan/www.mossyharbour.gg_Chapter 5.cbz"),
            ),
            DifferentNumber,
        ),
        (
            (
                "one-piece",
                "Chapters/One Piece/One Piece - c035-075.cbz".to_owned(),
            ),
            (
                "one-piece",
                "Chapters/One Piece/One Piece - c035.cbz".to_owned(),
            ),
            DifferentNumber,
        ),
        (
            (
                "one-piece",
                "Chapters/One Piece/One Piece - c035-075.cbz".to_owned(),
            ),
            (
                "one-piece",
                "Raw/One Piece/One Piece - c035-075.cbz".to_owned(),
            ),
            DifferentNumber,
        ),
    ];
    for ((s, x), (t, y), want) in cases {
        let m = Manifest {
            members: vec![
                at_path(s, Kind::Chapter, &x, Split::HeldOut),
                at_path(t, Kind::Chapter, &y, Split::HeldOut),
            ],
            adjudications: Vec::new(),
        };
        assert_eq!(copy_class(&m, 0, 1), want, "{x} and {y}");
        assert_eq!(copy_class(&m, 1, 0), want, "{y} and {x}");
    }
}

fn chapter_like(kind: Kind) -> bool {
    matches!(kind, Kind::Chapter | Kind::ChapterPack | Kind::Extra)
}

/// Every pair of two chapters the test scores, in either split, with its
/// split and its copy class.
fn classed(m: &Manifest) -> Vec<(usize, usize, Split, CopyClass)> {
    let mut out = Vec::new();
    for split in [Split::Dev, Split::HeldOut] {
        for ((i, j), _) in pairs(m, &[], split) {
            if chapter_like(m.members[i].kind) && chapter_like(m.members[j].kind) {
                out.push((i, j, split, copy_class(m, i, j)));
            }
        }
    }
    out
}

fn reading_of(x: &Member) -> Reading {
    read_name(x.path.rsplit('/').next().unwrap_or(&x.path))
}

#[test]
fn fractional_copies_stay_unlabelled() {
    let m = manifest();
    let mut fractional = 0;
    for (i, j, _, class) in classed(&m) {
        let (x, y) = (&m.members[i], &m.members[j]);
        let (rx, ry) = (reading_of(x), reading_of(y));
        if class == CopyClass::Copy {
            let whole = rx.number.is_some_and(|n| n >= 1.0 && n.fract() == 0.0);
            assert!(
                whole,
                "{} and {}: a copy of {:?}",
                x.path, y.path, rx.number
            );
            assert!(same_number(&rx, &ry), "{} and {}", x.path, y.path);
        }
        let odd = rx.number.is_some_and(|n| n == 0.0 || n.fract() != 0.0);
        if x.series == y.series && same_number(&rx, &ry) && odd {
            fractional += 1;
            assert_eq!(class, CopyClass::Unlabelled, "{} and {}", x.path, y.path);
        }
    }
    assert!(fractional > 0, "no pair of one fractional or zero number");
}

/// The design's line 3 figures, read from the names (`names.tsv`).
#[test]
fn copies_by_name_match_the_design() {
    let m = manifest();
    let mut copies: BTreeMap<(&str, &str), usize> = BTreeMap::new();
    let mut unlabelled: BTreeMap<(&str, &str), usize> = BTreeMap::new();
    for (i, j, split, class) in classed(&m) {
        let series = m.members[i].series.as_str();
        let count = match class {
            CopyClass::Copy => &mut copies,
            CopyClass::Unlabelled => &mut unlabelled,
            CopyClass::Wrong | CopyClass::DifferentNumber => continue,
        };
        assert_eq!(series, m.members[j].series, "{i} and {j}");
        let side = if split == Split::Dev {
            "dev"
        } else {
            "held-out"
        };
        *count.entry((side, series)).or_default() += 1;
    }
    let held_out = |counts: &BTreeMap<(&str, &str), usize>| -> usize {
        (counts.iter())
            .filter(|((side, _), _)| *side == "held-out")
            .map(|(_, n)| n)
            .sum()
    };
    let want_copies = BTreeMap::from([
        (("dev", "kobayashi"), 21),
        (("held-out", "frieren"), 36),
        (("held-out", "ruridragon"), 136),
        (("held-out", "spy-x-family"), 15),
        (("held-out", "tongari"), 11),
    ]);
    assert_eq!(copies, want_copies);
    assert_eq!(held_out(&copies), 198);
    assert_eq!(held_out(&unlabelled), 11);
    let dev: Vec<_> = (unlabelled.iter())
        .filter(|((side, _), _)| *side == "dev")
        .collect();
    assert_eq!(dev, [(&("dev", "kobayashi"), &1)]);
}

#[test]
fn control_pairs_are_ten_distinct_dev_pairs() {
    let m = manifest();
    let listed = control_pairs();
    assert_eq!(listed.len(), 10);
    let mut seen = BTreeSet::new();
    for (a, b) in &listed {
        assert_ne!(a, b);
        assert!(seen.insert((a.min(b), a.max(b))), "{a} and {b}: twice");
        for p in [a, b] {
            let Some(x) = m.members.iter().find(|x| x.path == *p) else {
                panic!("{p}: not a member");
            };
            assert!(!HELD_OUT.contains(&x.series.as_str()), "{p}: held out");
            assert_eq!(x.split, Split::Dev, "{p}");
        }
    }
}

/// The highest wrong C the placement fixtures stand for; each bar is set
/// `GAP` above it, as the rule sets one.
const NEGATIVE: f64 = 0.46;

fn bar() -> f64 {
    NEGATIVE + GAP
}

fn chapter(number: f64) -> Chapter {
    Chapter {
        number: Some(number),
        extra: false,
        range: None,
        slots: 20,
        hint: None,
        scores: BTreeMap::new(),
        copy_anchor: None,
    }
}

fn scored(number: f64, scores: &[(u32, f64)]) -> Chapter {
    Chapter {
        scores: scores.iter().copied().collect(),
        ..chapter(number)
    }
}

fn anchored(number: f64, volume: u32) -> Chapter {
    scored(number, &[(volume, 0.91)])
}

fn extra(number: f64) -> Chapter {
    Chapter {
        extra: true,
        ..chapter(number)
    }
}

fn held(volumes: &[u32]) -> BTreeSet<u32> {
    volumes.iter().copied().collect()
}

/// Alt chapter `c072` clears the bar against v09 too, and its contents page is
/// v10's (§4 step 1).
#[test]
fn an_anchor_takes_the_highest_c_volume() {
    let c072 = scored(72.0, &[(9, 0.68), (10, 0.91)]);
    assert!(
        0.68 >= bar(),
        "v09 must clear the bar for the first to differ"
    );
    assert_eq!(anchor(&c072, bar()), Some(10));
    assert_eq!(place(&[c072], &held(&[9, 10]), bar()), [Placed::Anchor(10)]);
    assert_eq!(anchor(&scored(72.0, &[(10, bar())]), bar()), Some(10));
    assert_eq!(anchor(&scored(72.0, &[(10, NEGATIVE)]), bar()), None);
}

#[test]
fn a_tie_between_two_volumes_anchors_nowhere() {
    let tied = scored(72.0, &[(9, 0.9), (10, 0.9)]);
    assert_eq!(anchor(&tied, bar()), None);
    assert_eq!(place(&[tied], &held(&[9, 10]), bar()), [Placed::Entry]);
    let tied_below_the_top = scored(72.0, &[(8, 0.7), (9, 0.7), (10, 0.9)]);
    assert_eq!(anchor(&tied_below_the_top, bar()), Some(10));
}

#[test]
fn a_copy_follows_its_partners_anchor() {
    let copy = Chapter {
        copy_anchor: Some(4),
        ..scored(30.0, &[(4, NEGATIVE)])
    };
    let anchors_too = Chapter {
        copy_anchor: Some(4),
        ..anchored(30.0, 5)
    };
    assert_eq!(
        place(&[copy.clone(), anchors_too], &held(&[4, 5]), bar()),
        [Placed::Copy(4), Placed::Anchor(5)]
    );
    // Step 3 reads the anchored chapters, and step 2 places one with no
    // anchor, so a copy bounds no number: 31 has no anchor below it.
    let folder = [copy, chapter(31.0), anchored(34.0, 5)];
    assert_eq!(
        place(&folder, &held(&[4, 5]), bar()),
        [Placed::Copy(4), Placed::Entry, Placed::Anchor(5)]
    );
}

#[test]
fn a_chapter_between_two_anchors_of_one_volume_joins_it() {
    let folder = [
        scored(42.0, &[(6, 0.3), (7, 0.5)]),
        anchored(40.0, 6),
        anchored(44.0, 6),
        anchored(46.0, 7),
    ];
    assert_eq!(
        place(&folder, &held(&[6, 7]), bar()),
        [
            Placed::Number(6),
            Placed::Anchor(6),
            Placed::Anchor(6),
            Placed::Anchor(7)
        ]
    );
}

/// A whole chapter below its directory's first anchor goes to the chapter
/// entry, in volume 1 as in any other (§4 step 6): its number says only that
/// no volume after the anchor's holds it. c000 lies below v01's first anchor,
/// c002, while c003, between two anchors in v01, joins v01 by number.
#[test]
fn a_chapter_below_volume_ones_first_anchor_goes_to_the_entry() {
    let folder = [
        chapter(0.0),
        anchored(2.0, 1),
        chapter(3.0),
        anchored(4.0, 1),
        anchored(9.0, 2),
    ];
    assert_eq!(
        place(&folder, &held(&[1, 2]), bar()),
        [
            Placed::Entry,
            Placed::Anchor(1),
            Placed::Number(1),
            Placed::Anchor(1),
            Placed::Anchor(2)
        ]
    );
    let folder = [chapter(1.0), anchored(12.0, 2)];
    assert_eq!(
        place(&folder, &held(&[1, 2]), bar()),
        [Placed::Entry, Placed::Anchor(2)]
    );
}

/// The design gives the higher C, then the hint on a tie, then the earlier
/// volume where neither scored; it is silent on a tie with no hint, which
/// takes the earlier volume too.
#[test]
fn a_chapter_between_adjacent_volumes_joins_the_higher_score() {
    let volumes = held(&[1, 2]);
    let at = |c: Chapter| place(&[anchored(8.0, 1), c, anchored(10.0, 2)], &volumes, bar())[1];
    let hinted = |hint, scores: &[(u32, f64)]| Chapter {
        hint: Some(hint),
        ..scored(9.0, scores)
    };
    assert_eq!(at(scored(9.0, &[(1, 0.3), (2, 0.5)])), Placed::Between(2));
    assert_eq!(at(hinted(2, &[(1, 0.5), (2, 0.3)])), Placed::Between(1));
    assert_eq!(at(hinted(2, &[(1, 0.3), (2, 0.3)])), Placed::Between(2));
    assert_eq!(at(scored(9.0, &[(1, 0.3), (2, 0.3)])), Placed::Between(1));
    assert_eq!(at(hinted(7, &[(1, 0.3), (2, 0.3)])), Placed::Between(1));
    let short = Chapter {
        slots: 5,
        ..chapter(9.0)
    };
    assert_eq!(at(short.clone()), Placed::Between(1));
    let short_with_scores = Chapter {
        scores: BTreeMap::from([(1, 0.3), (2, 0.5)]),
        ..short.clone()
    };
    assert_eq!(at(short_with_scores), Placed::Between(1));
    let short_hinted = Chapter {
        hint: Some(2),
        ..short
    };
    assert_eq!(at(short_hinted), Placed::Between(2));
}

#[test]
fn anchors_sharing_a_number_bound_from_the_nearer_volume() {
    let at_41 = [anchored(41.0, 5), anchored(41.0, 6)];
    for [a, b] in [at_41.clone(), [at_41[1].clone(), at_41[0].clone()]] {
        let folder = [a, b, chapter(42.0), anchored(44.0, 6)];
        assert_eq!(place(&folder, &held(&[5, 6]), bar())[2], Placed::Number(6));
    }
}

#[test]
fn no_number_placement_across_a_missing_volume() {
    let folder = [
        anchored(20.0, 3),
        scored(25.0, &[(3, 0.3), (5, 0.5)]),
        anchored(30.0, 5),
    ];
    assert_eq!(
        place(&folder, &held(&[3, 5]), bar()),
        [Placed::Anchor(3), Placed::Entry, Placed::Anchor(5)]
    );
    // Step 4 asks for two held volumes as well as adjacent numbers.
    let not_held = [anchored(20.0, 3), chapter(25.0), anchored(30.0, 4)];
    assert_eq!(
        place(&not_held, &held(&[3]), bar()),
        [Placed::Anchor(3), Placed::Entry, Placed::Anchor(4)]
    );
}

#[test]
fn extras_ranges_and_numberless_go_by_pages_only() {
    let range = Chapter {
        number: None,
        range: Some((41.0, 43.0)),
        ..chapter(0.0)
    };
    let numberless = Chapter {
        number: None,
        ..chapter(0.0)
    };
    let anchored_extra = Chapter {
        extra: true,
        ..anchored(45.5, 7)
    };
    let folder = [
        extra(42.5),
        range,
        numberless,
        anchored(40.0, 6),
        anchored(44.0, 6),
        anchored_extra,
        anchored(46.0, 7),
    ];
    assert_eq!(
        place(&folder, &held(&[6, 7]), bar()),
        [
            Placed::ItemAfter(6),
            Placed::ItemAfter(6),
            Placed::EntryEnd,
            Placed::Anchor(6),
            Placed::Anchor(6),
            Placed::Anchor(7),
            Placed::Anchor(7)
        ]
    );
}

/// §6: the volume an extra follows holds the nearest whole chapter below it
/// in its directory, and one with none below goes before the volume of the
/// nearest above; where that chapter is in the entry, so is the extra. A
/// whole chapter of the extra's own number is below it (`c009_extra`
/// follows `c009`).
#[test]
fn an_extra_follows_the_volume_of_its_nearest_whole_chapter() {
    let folder = [
        extra(0.1),
        anchored(1.0, 1),
        anchored(8.0, 1),
        extra(8.5),
        anchored(9.0, 2),
        extra(9.0),
        anchored(12.0, 2),
        chapter(14.0),
        extra(14.5),
    ];
    assert_eq!(
        place(&folder, &held(&[1, 2]), bar()),
        [
            Placed::ItemBefore(1),
            Placed::Anchor(1),
            Placed::Anchor(1),
            Placed::ItemAfter(1),
            Placed::Anchor(2),
            Placed::ItemAfter(2),
            Placed::Anchor(2),
            Placed::Entry,
            Placed::Entry
        ]
    );
    let unplaced = [extra(0.5), chapter(1.0)];
    assert_eq!(
        place(&unplaced, &held(&[1]), bar()),
        [Placed::Entry, Placed::Entry]
    );
}

#[test]
fn a_chapter_above_the_last_anchor_goes_to_the_entry() {
    let folder = [
        anchored(40.0, 6),
        anchored(44.0, 6),
        scored(50.0, &[(6, 0.5)]),
    ];
    assert_eq!(
        place(&folder, &held(&[5, 6]), bar()),
        [Placed::Anchor(6), Placed::Anchor(6), Placed::Entry]
    );
    let no_anchor = [chapter(1.0), chapter(2.0)];
    assert_eq!(
        place(&no_anchor, &held(&[1]), bar()),
        [Placed::Entry, Placed::Entry]
    );
}

#[test]
fn a_short_chapter_goes_by_number_only() {
    let short = Chapter {
        slots: 5,
        ..scored(22.0, &[(4, 0.95)])
    };
    assert_eq!(anchor(&short, bar()), None);
    let folder = [anchored(20.0, 3), short, anchored(24.0, 3)];
    assert_eq!(
        place(&folder, &held(&[3, 4]), bar()),
        [Placed::Anchor(3), Placed::Number(3), Placed::Anchor(3)]
    );
    let with_slots = |slots| Chapter {
        slots,
        ..anchored(22.0, 4)
    };
    assert_eq!(anchor(&with_slots(MIN_CHAPTER_SLOTS - 1), bar()), None);
    assert_eq!(anchor(&with_slots(MIN_CHAPTER_SLOTS), bar()), Some(4));
}

/// A directory holding several sources' copies of one number: an unanchored
/// copy goes with its anchored sibling, where its neighbours alone would put
/// it between two volumes.
#[test]
fn a_copy_joins_its_anchored_sibling_in_one_folder() {
    let short_copy = Chapter {
        slots: 5,
        ..chapter(42.0)
    };
    let folder = [
        anchored(41.0, 5),
        anchored(42.0, 6),
        short_copy,
        anchored(43.0, 6),
    ];
    assert_eq!(
        place(&folder, &held(&[5, 6]), bar()),
        [
            Placed::Anchor(5),
            Placed::Anchor(6),
            Placed::Number(6),
            Placed::Anchor(6)
        ]
    );
}

#[test]
fn a_copy_whose_siblings_disagree_goes_to_the_entry() {
    let siblings = [anchored(42.0, 5), anchored(42.0, 6)];
    for [a, b] in [siblings.clone(), [siblings[1].clone(), siblings[0].clone()]] {
        let folder = [anchored(41.0, 5), a, b, chapter(42.0), anchored(43.0, 6)];
        assert_eq!(place(&folder, &held(&[5, 6]), bar())[3], Placed::Entry);
    }
}

/// An extra of a chapter's own number follows the chapter, so it bounds the
/// chapter from above only.
#[test]
fn an_extra_of_the_chapters_own_number_bounds_it_from_above() {
    let extra_in_v07 = Chapter {
        extra: true,
        ..anchored(42.0, 7)
    };
    let folder = [
        anchored(41.0, 6),
        extra_in_v07,
        scored(42.0, &[(6, 0.5), (7, 0.3)]),
        anchored(44.0, 7),
    ];
    assert_eq!(place(&folder, &held(&[6, 7]), bar())[2], Placed::Between(6));
}

/// At one number a whole chapter in a volume says where an extra stands, and
/// one in the entry does not, looking either way.
#[test]
fn an_extra_prefers_a_whole_chapter_in_a_volume_to_one_in_the_entry() {
    let in_volume = Chapter {
        copy_anchor: Some(1),
        ..chapter(1.0)
    };
    let in_entry = chapter(1.0);
    for [a, b] in [[in_volume.clone(), in_entry.clone()], [in_entry, in_volume]] {
        let placed = place(&[extra(0.5), a, b, extra(1.5)], &held(&[1]), bar());
        assert_eq!(
            [placed[0], placed[3]],
            [Placed::ItemBefore(1), Placed::ItemAfter(1)]
        );
    }
}

/// An extra's anchor is a page anchor like a whole chapter's.
#[test]
fn an_anchored_extra_bounds_a_number() {
    let extra_in_v06 = Chapter {
        extra: true,
        ..anchored(44.5, 6)
    };
    let folder = [anchored(40.0, 6), extra_in_v06, chapter(42.0)];
    assert_eq!(
        place(&folder, &held(&[6, 7]), bar()),
        [Placed::Anchor(6), Placed::Anchor(6), Placed::Number(6)]
    );
}

#[test]
fn a_range_goes_by_its_first_number() {
    let range = Chapter {
        number: None,
        range: Some((41.0, 43.0)),
        ..chapter(0.0)
    };
    let folder = [anchored(40.0, 6), anchored(42.0, 7), range];
    assert_eq!(
        place(&folder, &held(&[6, 7]), bar())[2],
        Placed::ItemAfter(6)
    );
}

const STAMP: &str = "# chapter_test synthetic";

/// Series `s` holds v01 and v02: its c001 and c002 are in v01, its c003 in
/// v02, and nothing places c004 or the fractional c001.5. `s/fan/` holds
/// copies of c001 and c001.5. Series `t` holds v01, c001 and c002; series
/// `h`, held out, v01 and c001.
fn bar_series() -> Manifest {
    let dev = |series: &str, kind: Kind, path: &str| at_path(series, kind, path, Split::Dev);
    let mut members = vec![
        dev("s", Kind::Volume, "s/v01.cbz"),
        dev("s", Kind::Volume, "s/v02.cbz"),
        dev("s", Kind::Chapter, "s/c001.cbz"),
        dev("s", Kind::Chapter, "s/c002.cbz"),
        dev("s", Kind::Chapter, "s/c003.cbz"),
        dev("s", Kind::Chapter, "s/c004.cbz"),
        dev("s", Kind::Chapter, "s/c001.5.cbz"),
        dev("s", Kind::Chapter, "s/fan/c001.cbz"),
        dev("s", Kind::Chapter, "s/fan/c001.5.cbz"),
        dev("t", Kind::Volume, "t/v01.cbz"),
        dev("t", Kind::Chapter, "t/c001.cbz"),
        dev("t", Kind::Chapter, "t/c002.cbz"),
        at_path("h", Kind::Volume, "h/v01.cbz", Split::HeldOut),
        at_path("h", Kind::Chapter, "h/c001.cbz", Split::HeldOut),
    ];
    for (path, volume) in [
        ("s/c001.cbz", 1),
        ("s/c002.cbz", 1),
        ("s/c003.cbz", 2),
        ("h/c001.cbz", 1),
    ] {
        let x = (members.iter_mut().find(|x| x.path == path)).expect("a fixture member");
        x.in_volume = Some(volume);
    }
    Manifest {
        members,
        adjudications: Vec::new(),
    }
}

/// `a` against a 200-slot `b` as `run::score` writes the pair: `long_paired`
/// of A's `a_slots` paired within `span_b` slots of B.
fn scored_row(
    m: &Manifest,
    a: &str,
    b: &str,
    a_slots: u32,
    long_paired: u32,
    span_b: u32,
) -> PairRow {
    let (first, second) = (at(m, a), at(m, b));
    let (one, other) = (&m.members[first], &m.members[second]);
    PairRow {
        a: a.to_owned(),
        b: b.to_owned(),
        split: split_of(one, other),
        families: "OwnVolumes".to_owned(),
        label: label_name(label(m, one, other)),
        copy: copy_cell(m, first, second),
        a_slots,
        b_slots: 200,
        long_paired,
        span_b,
        c: containment_score(long_paired, a_slots, span_b),
        v: volume_score(long_paired, a_slots, 200),
        runs: 1,
        verdict: "Match".to_owned(),
    }
}

/// A 100-slot `a` with `long_paired` slots paired in a run of B as long, so
/// C is `long_paired / 100`.
fn c_of_hundred(m: &Manifest, a: &str, b: &str, long_paired: u32) -> PairRow {
    scored_row(m, a, b, 100, long_paired, long_paired)
}

/// The owner's answer on each pair.
fn answers(list: &[(&str, &str, bool)]) -> Vec<Adjudication> {
    (list.iter())
        .map(|&(a, b, same)| Adjudication {
            a: a.to_owned(),
            b: b.to_owned(),
            same,
            date: "2026-12-02".to_owned(),
            by: "owner".to_owned(),
            note: "synthetic".to_owned(),
        })
        .collect()
}

/// `verdicts.json`'s text holding the owner's answer on each pair.
fn verdicts_json(list: &[(&str, &str, bool)]) -> String {
    serde_json::to_string_pretty(&answers(list)).expect("verdicts serialise")
}

fn derived(m: &Manifest, rows: &[PairRow], verdicts: &str) -> Result<Frozen, String> {
    derive(m, &scores_text(STAMP, rows), verdicts)
}

/// Two chapters against each other and a 5-slot chapter score higher than
/// the negative that sets the bar, and neither is the rule's pair. A negative
/// within `GAP` of 1.0 leaves no bar.
#[test]
fn the_chapter_in_volume_bar_is_the_highest_dev_negative_plus_the_gap() {
    let m = bar_series();
    let not_in = c_of_hundred(&m, "s/c001.cbz", "s/v02.cbz", 46);
    let mut rows = vec![
        not_in.clone(),
        c_of_hundred(&m, "s/c001.cbz", "t/v01.cbz", 30),
        c_of_hundred(&m, "s/c001.cbz", "s/c002.cbz", 87),
        scored_row(&m, "s/c003.cbz", "s/v01.cbz", 5, 5, 5),
        c_of_hundred(&m, "s/c002.cbz", "s/v01.cbz", 99),
    ];
    let labels: Vec<&str> = rows.iter().map(|r| r.label.as_str()).collect();
    assert_eq!(
        labels,
        [
            "ChapterNotIn",
            "OtherSeries",
            "ChapterNotIn",
            "ChapterNotIn",
            "ChapterIn"
        ]
    );
    assert!(rows[2].c > not_in.c && rows[3].c > not_in.c);
    assert!(rows[3].a_slots < MIN_CHAPTER_SLOTS);
    let frozen = derived(&m, &rows, "[]").unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(frozen.chapter_in_volume, Some(not_in.c + GAP));
    assert_eq!(
        frozen.chapter_in_volume_pair,
        Some((not_in.a.clone(), not_in.b.clone(), not_in.c))
    );
    assert_eq!(frozen.gap, GAP);
    assert_eq!(
        (frozen.link_numbers, frozen.wrong_placements),
        (LINK_NUMBERS, WRONG_PLACEMENTS)
    );
    assert_eq!(read_frozen(&frozen.text()), Ok(frozen));

    let highest = c_of_hundred(&m, "s/c002.cbz", "s/v02.cbz", 86);
    assert!(highest.c + GAP > 1.0);
    rows.push(highest.clone());
    let frozen = derived(&m, &rows, "[]").unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(frozen.chapter_in_volume, None);
    assert_eq!(
        frozen.chapter_in_volume_pair,
        Some((highest.a, highest.b, highest.c))
    );
}

/// Two numbers in one series score far above the wrong pair, and a short
/// wrong pair higher still; the bar stands on the wrong pair of 8 slots or
/// more that passes the number check.
#[test]
fn the_copy_bar_reads_only_pairs_that_pass_the_number_check() {
    let m = bar_series();
    let wrong = c_of_hundred(&m, "s/c001.cbz", "t/c001.cbz", 20);
    let rows = vec![
        wrong.clone(),
        c_of_hundred(&m, "s/c001.cbz", "s/c002.cbz", 95),
        scored_row(&m, "s/c002.cbz", "t/c002.cbz", 5, 5, 5),
        c_of_hundred(&m, "s/c001.cbz", "s/fan/c001.cbz", 99),
    ];
    let classes: Vec<&str> = rows.iter().map(|r| r.copy.as_str()).collect();
    assert_eq!(classes, ["Wrong", "DifferentNumber", "Wrong", "Copy"]);
    let frozen = derived(&m, &rows, "[]").unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(frozen.copy, Some(wrong.c + GAP));
    assert_eq!(frozen.copy_pair, Some((wrong.a, wrong.b, wrong.c)));
    assert_eq!(frozen.chapter_in_volume, None);
}

/// Under each rule, an unlabelled pair at or above the bar stops the
/// derivation until the owner has judged it, and one below it does not.
#[test]
fn an_unjudged_unlabelled_dev_pair_at_the_bar_is_refused() {
    let m = bar_series();
    let not_in = c_of_hundred(&m, "s/c001.cbz", "s/v02.cbz", 46);
    let low = c_of_hundred(&m, "s/c004.cbz", "s/v02.cbz", 36);
    let high = c_of_hundred(&m, "s/c004.cbz", "s/v01.cbz", 81);
    assert_eq!(
        (low.label.as_str(), high.label.as_str()),
        ("Unlabelled", "Unlabelled")
    );
    assert!(low.c < not_in.c + GAP && high.c >= not_in.c + GAP);
    let below = derived(&m, &[not_in.clone(), low.clone()], "[]");
    assert_eq!(below.map(|f| f.chapter_in_volume), Ok(Some(not_in.c + GAP)));
    let rows = [not_in, low, high.clone()];
    let why = derived(&m, &rows, "[]").expect_err("an unjudged pair at the bar");
    assert!(why.contains(&format!("{} and {}", high.a, high.b)), "{why}");
    let judged = verdicts_json(&[(&high.b, &high.a, false)]);
    let frozen = derived(&m, &rows, &judged).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(frozen.chapter_in_volume, Some(high.c + GAP));

    let wrong = c_of_hundred(&m, "s/c001.cbz", "t/c001.cbz", 20);
    let fraction = c_of_hundred(&m, "s/c001.5.cbz", "s/fan/c001.5.cbz", 81);
    assert_eq!(fraction.copy, "Unlabelled");
    let rows = [wrong.clone(), fraction.clone()];
    let why = derived(&m, &rows, "[]").expect_err("an unjudged copy at the bar");
    assert!(
        why.contains(&format!("{} and {}", fraction.a, fraction.b)),
        "{why}"
    );
    let judged = verdicts_json(&[(&fraction.a, &fraction.b, true)]);
    let frozen = derived(&m, &rows, &judged).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(frozen.copy, Some(wrong.c + GAP));
}

/// A dev verdict moves the bar; verdicts on held-out pairs, added after the
/// freeze, change nothing `bars.json` holds, its digests included.
#[test]
fn held_out_verdicts_do_not_move_the_bars() {
    let m = bar_series();
    let judged = c_of_hundred(&m, "s/c004.cbz", "s/v01.cbz", 56);
    let rows = [
        c_of_hundred(&m, "s/c001.cbz", "s/v02.cbz", 46),
        judged.clone(),
        c_of_hundred(&m, "s/c002.cbz", "s/v01.cbz", 99),
        c_of_hundred(&m, "s/c001.cbz", "t/c001.cbz", 20),
    ];
    let dev_only = verdicts_json(&[(&judged.a, &judged.b, false)]);
    let frozen = derived(&m, &rows, &dev_only).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(frozen.chapter_in_volume, Some(judged.c + GAP));
    let with_held_out = verdicts_json(&[
        (&judged.a, &judged.b, false),
        ("h/c001.cbz", "h/v01.cbz", false),
        ("s/c001.cbz", "h/v01.cbz", true),
    ]);
    assert_eq!(derived(&m, &rows, &with_held_out), Ok(frozen));
}

#[test]
fn scores_round_trip_and_recompute_c_and_v() {
    let m = bar_series();
    let third = PairRow {
        families: "OwnVolumes,SameNumber".to_owned(),
        b_slots: 70,
        v: volume_score(10, 30, 70),
        ..scored_row(&m, "s/c001.cbz", "s/fan/c001.cbz", 30, 10, 10)
    };
    let held_out = c_of_hundred(&m, "h/c001.cbz", "h/v01.cbz", 46);
    assert_eq!(held_out.split, Split::HeldOut);
    let rows = vec![third.clone(), held_out];
    let text = scores_text(STAMP, &rows);
    let (stamp, back) = read_scores(&text).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!((stamp.as_str(), &back), (STAMP, &rows));
    let cells: Vec<&str> = (text.lines().nth(2).expect("the first row"))
        .split('\t')
        .collect();
    let (c_cell, v_cell) = (cells[10], cells[11]);
    assert_eq!((c_cell, v_cell), ("0.333333", "0.142857"));
    assert_ne!(back[0].c, c_cell.parse::<f64>().expect("a number"));
    assert_ne!(back[0].v, v_cell.parse::<f64>().expect("a number"));
    for (cell, doctored) in [(c_cell, "0.333334"), (v_cell, "0.142858")] {
        let bad = text.replacen(&format!("\t{cell}\t"), &format!("\t{doctored}\t"), 1);
        assert_ne!(bad, text);
        assert!(read_scores(&bad).is_err(), "{doctored} was read");
    }
    let short = text.replacen("\tMatch\n", "\n", 1);
    assert!(read_scores(&short).is_err());
    assert!(read_scores(&text.replacen("\tspan_b", "", 1)).is_err());
    assert!(read_scores(&text.replacen(STAMP, "no stamp", 1)).is_err());
}

#[test]
fn lookups_round_trip() {
    let lines = vec![
        LookupLine {
            member: "s/c001.cbz".to_owned(),
            ranked: ["s/v01.cbz", "t/v01.cbz", "s/v02.cbz"]
                .map(str::to_owned)
                .to_vec(),
        },
        LookupLine {
            member: "s/v02.cbz".to_owned(),
            ranked: Vec::new(),
        },
    ];
    let text = lookup_text(STAMP, &lines);
    assert_eq!(read_lookups(&text), Ok((STAMP.to_owned(), lines)));
    assert!(read_lookups(&text.replacen(STAMP, "no stamp", 1)).is_err());
    assert!(read_lookups(&text.replacen("member\tranked", "member", 1)).is_err());
}

/// A cache that exists is refused before the log opens or the control runs;
/// with none, the control runs first and its failure stops the run before
/// any page is read.
#[test]
fn the_dev_run_refuses_a_used_cache() {
    let dir = TempDir::new("chapter-dev-cache");
    let m = bar_series();
    let used = dir.join("used");
    std::fs::create_dir_all(used.join("fp-cache")).expect("an empty cache");
    let refused = dev(&dir.join("library"), &used, &m, STAMP, |_| {
        panic!("the control ran over a used cache")
    });
    let why = refused.expect_err("a used cache");
    assert!(why.contains("fp-cache"), "{why}");
    assert!(
        !used.join("logs").exists(),
        "the log opened before the refusal"
    );

    let fresh = dir.join("fresh");
    let stopped = dev(&dir.join("library"), &fresh, &m, STAMP, |_| {
        Err("the control differs".to_owned())
    });
    assert_eq!(stopped, Err("the control differs".to_owned()));
    assert!(
        !fresh.join("fp-cache").exists(),
        "a page was read after the control failed"
    );
    let log = std::fs::read_to_string(fresh.join("logs/chapter-dev.log")).expect("the run's log");
    assert!(log.contains("control failed: the control differs"), "{log}");
}

/// The highest C the judgement fixtures give a pair no rule reads: under
/// every bar and `SHOWN_NEGATIVE`.
const LOW: f64 = 0.1;

const V05: &str = "s/v05.cbz";
const V06: &str = "s/v06.cbz";
const RAW_V05: &str = "s/raw/v05.cbz";
const C041: &str = "s/fan/c041.cbz";
const C060: &str = "s/fan/c060.cbz";
const TITLETREE_S: &str = "Titletree/mangas/Src (EN)/S";

/// Bars frozen at `chapter_in_volume` and `copy`, the rest as `derive`
/// writes them.
fn frozen_at(chapter_in_volume: Option<f64>, copy: Option<f64>) -> Frozen {
    Frozen {
        chapter_in_volume,
        chapter_in_volume_pair: None,
        copy,
        copy_pair: None,
        gap: GAP,
        link_numbers: LINK_NUMBERS,
        wrong_placements: WRONG_PLACEMENTS,
        members_sha256: String::new(),
        pairs_sha256: String::new(),
        names_sha256: String::new(),
        dev_scores_sha256: String::new(),
        dev_verdicts_sha256: String::new(),
    }
}

/// Both rules' bars `GAP` above the fixtures' highest wrong pair.
fn bars() -> Frozen {
    frozen_at(Some(bar()), Some(bar()))
}

/// A 100-slot `a` against `b` at C `c`, labelled as `run::score` labels it.
fn pair_at(m: &Manifest, a: &str, b: &str, c: f64) -> PairRow {
    PairRow {
        c,
        ..scored_row(m, a, b, 100, 50, 50)
    }
}

/// The same with a 5-slot `a`.
fn short_pair_at(m: &Manifest, a: &str, b: &str, c: f64) -> PairRow {
    PairRow {
        c,
        ..scored_row(m, a, b, 5, 5, 5)
    }
}

/// `given`, and each chapter of `m` against each volume of its series at
/// `LOW` where `given` has no row for the pair: a run scores every
/// own-volume pair, and approach B reads them all.
fn with_own_volumes(m: &Manifest, given: &[PairRow]) -> Vec<PairRow> {
    let mut rows = given.to_vec();
    for x in m.members.iter().filter(|x| x.kind == Kind::Chapter) {
        let own = (m.members.iter()).filter(|y| y.kind == Kind::Volume && y.series == x.series);
        for y in own {
            let scored =
                |r: &PairRow| (r.a == x.path && r.b == y.path) || (r.a == y.path && r.b == x.path);
            if !rows.iter().any(scored) {
                rows.push(pair_at(m, &x.path, &y.path, LOW));
            }
        }
    }
    rows
}

fn pair_of(a: &str, b: &str) -> (String, String) {
    (a.to_owned(), b.to_owned())
}

fn held_out(series: &str, kind: Kind, path: &str) -> Member {
    at_path(series, kind, path, Split::HeldOut)
}

/// Held-out series `s` holds en v05 and v06 and raw v05; its c041 is in v05,
/// and its c060 after v06, the last it holds, so line 2's.
fn judged_series() -> Manifest {
    let mut raw = held_out("s", Kind::Volume, RAW_V05);
    raw.edition = "raw".to_owned();
    let mut c041 = held_out("s", Kind::Chapter, C041);
    c041.in_volume = Some(5);
    let mut c060 = held_out("s", Kind::Chapter, C060);
    c060.after_volume = Some(6);
    Manifest {
        members: vec![
            held_out("s", Kind::Volume, V05),
            held_out("s", Kind::Volume, V06),
            raw,
            c041,
            c060,
        ],
        adjudications: Vec::new(),
    }
}

/// Held-out series `s` holding `volumes`, a `raw/` one in the raw edition,
/// with `chapters`, each in the volume given.
fn placed_series(volumes: &[&str], chapters: &[(&str, Option<u32>)]) -> Manifest {
    let mut members: Vec<Member> = (volumes.iter())
        .map(|v| held_out("s", Kind::Volume, v))
        .collect();
    for x in members.iter_mut().filter(|x| x.path.contains("/raw/")) {
        x.edition = "raw".to_owned();
    }
    for &(path, volume) in chapters {
        let mut x = held_out("s", Kind::Chapter, path);
        x.in_volume = volume;
        members.push(x);
    }
    Manifest {
        members,
        adjudications: Vec::new(),
    }
}

fn in_volume_judged(m: &Manifest, rows: &[PairRow], verdicts: &[Adjudication]) -> Judged {
    chapter_in_volume(m, rows, &bars(), verdicts).unwrap_or_else(|why| panic!("{why}"))
}

fn copy_judged(
    m: &Manifest,
    rows: &[PairRow],
    verdicts: &[Adjudication],
) -> (Judged, Vec<(String, String)>) {
    copy_rule(m, rows, &bars(), verdicts).unwrap_or_else(|why| panic!("{why}"))
}

fn line_six_judged(
    m: &Manifest,
    rows: &[PairRow],
    verdicts: &[Adjudication],
) -> (Judged, Vec<VolumeLine>) {
    approach_b(m, rows, &bars(), verdicts).unwrap_or_else(|why| panic!("{why}"))
}

/// A chapter's top C shared by its own volume and a wrong one fails line 1;
/// shared by two editions of its own volume, it passes.
#[test]
fn a_tie_with_a_wrong_volume_fails() {
    let m = judged_series();
    let tie = [pair_at(&m, C041, V05, 0.9), pair_at(&m, C041, V06, 0.9)];
    let judged = in_volume_judged(&m, &with_own_volumes(&m, &tie), &[]);
    assert_eq!(
        (judged.outcome, judged.failures),
        (Outcome::Fails, vec![pair_of(C041, V06)])
    );
    let editions = [pair_at(&m, C041, V05, 0.9), pair_at(&m, C041, RAW_V05, 0.9)];
    let judged = in_volume_judged(&m, &with_own_volumes(&m, &editions), &[]);
    assert_eq!((judged.outcome, judged.failures), (Outcome::Passes, vec![]));
}

/// A wrong pair at or above the bar under the chapter's own volume is
/// listed and fails nothing.
#[test]
fn a_wrong_pair_the_right_volume_outscores_is_reported_not_failed() {
    let m = judged_series();
    let wrong = pair_at(&m, C041, V06, 0.8);
    assert!(wrong.c >= bar());
    let rows = with_own_volumes(&m, &[pair_at(&m, C041, V05, 0.95), wrong]);
    let judged = in_volume_judged(&m, &rows, &[]);
    assert_eq!((judged.outcome, judged.failures), (Outcome::Passes, vec![]));
    assert_eq!(judged.reported, [pair_of(C041, V06)]);
}

/// Line 2 fails on a pair exactly at the bar, and not on one just under it.
#[test]
fn a_line_two_pair_exactly_at_the_bar_fails() {
    let m = judged_series();
    let at = with_own_volumes(&m, &[pair_at(&m, C060, V06, bar())]);
    let judged = in_volume_judged(&m, &at, &[]);
    assert_eq!(
        (judged.outcome, judged.failures),
        (Outcome::Fails, vec![pair_of(C060, V06)])
    );
    let under = with_own_volumes(&m, &[pair_at(&m, C060, V06, bar() - 0.01)]);
    assert_eq!(in_volume_judged(&m, &under, &[]).outcome, Outcome::Passes);
}

/// With no wrong pair to refuse, the chapter-in-volume rule and the copy
/// rule are untested; one wrong pair under each bar makes each pass.
#[test]
fn untested_when_held_out_has_no_negative() {
    const WEB_C041: &str = "s/web/c041.cbz";
    let mut raw = held_out("s", Kind::Volume, RAW_V05);
    raw.edition = "raw".to_owned();
    let in_v05 = |path| Member {
        in_volume: Some(5),
        ..held_out("s", Kind::Chapter, path)
    };
    let mut m = Manifest {
        members: vec![
            held_out("s", Kind::Volume, V05),
            raw,
            in_v05(C041),
            in_v05(WEB_C041),
        ],
        adjudications: Vec::new(),
    };
    let right = [
        pair_at(&m, C041, V05, 0.9),
        pair_at(&m, WEB_C041, V05, 0.9),
        pair_at(&m, C041, WEB_C041, 0.95),
    ];
    let rows = with_own_volumes(&m, &right);
    assert_eq!(rows[2].copy, "Copy");
    let in_volume = in_volume_judged(&m, &rows, &[]).outcome;
    let copies = copy_judged(&m, &rows, &[]).0.outcome;
    assert_eq!((in_volume, copies), (Outcome::Untested, Outcome::Untested));

    m.members.extend([
        held_out("t", Kind::Volume, "t/v01.cbz"),
        held_out("t", Kind::Chapter, "t/c041.cbz"),
    ]);
    let mut rows = with_own_volumes(&m, &rows);
    rows.extend([
        pair_at(&m, C041, "t/v01.cbz", NEGATIVE),
        pair_at(&m, C041, "t/c041.cbz", NEGATIVE),
    ]);
    let in_volume = in_volume_judged(&m, &rows, &[]).outcome;
    let copies = copy_judged(&m, &rows, &[]).0.outcome;
    assert_eq!((in_volume, copies), (Outcome::Passes, Outcome::Passes));
}

const DANDADAN: &str = "Titletree/mangas/Mossyharbour (EN)/Dandadan";
const SPY: &str = "Titletree/mangas/Mossyharbour (EN)/Spy X Family";

fn numbered(dir: &str, n: u32) -> String {
    format!("{dir}/Chapter {n}.cbz")
}

/// Dandadan's and Spy × Family's folders sharing copies of chapters 10 and
/// 11 at C `at`, each judged one chapter by the owner, and of chapter 12
/// under the bar, judged by the copy rule.
fn two_series_links(at: f64) -> (Judged, Vec<(String, String)>) {
    let members = ([10, 11, 12].into_iter())
        .flat_map(|n| {
            [
                held_out("dandadan", Kind::Chapter, &numbered(DANDADAN, n)),
                held_out("spy-x-family", Kind::Chapter, &numbered(SPY, n)),
            ]
        })
        .collect();
    let m = Manifest {
        members,
        adjudications: Vec::new(),
    };
    let rows = [
        pair_at(&m, &numbered(DANDADAN, 10), &numbered(SPY, 10), at),
        pair_at(&m, &numbered(DANDADAN, 11), &numbered(SPY, 11), at),
        pair_at(&m, &numbered(DANDADAN, 12), &numbered(SPY, 12), NEGATIVE),
    ];
    assert!(rows.iter().all(|r| r.copy == "Wrong"));
    let same = answers(&[
        (&rows[0].a, &rows[0].b, true),
        (&rows[1].b, &rows[1].a, true),
    ]);
    copy_judged(&m, &rows, &same)
}

/// Copies of two numbers at the bar between Dandadan's and Spy × Family's
/// folders link two series, which fails the copy rule, though the owner
/// called every pair at the bar one chapter.
#[test]
fn a_link_between_two_series_fails_the_copy_rule() {
    let (judged, links) = two_series_links(0.9);
    let link = pair_of(DANDADAN, SPY);
    assert_eq!(links, std::slice::from_ref(&link));
    assert_eq!(
        (judged.outcome, judged.failures, judged.relabels),
        (Outcome::Fails, vec![link], 2)
    );
}

/// The copy bar is reached, not passed: copies exactly at it link the two
/// series' folders, and the rule fails.
#[test]
fn a_two_series_link_exactly_at_the_copy_bar_fails() {
    let (judged, links) = two_series_links(bar());
    let link = pair_of(DANDADAN, SPY);
    assert_eq!(links, std::slice::from_ref(&link));
    assert_eq!(
        (judged.outcome, judged.failures),
        (Outcome::Fails, vec![link])
    );
}

/// Two folders of one series sharing copies of one number, from two
/// translators, form no link; a copy of a second number links them.
#[test]
fn copies_of_one_number_form_no_link() {
    let (alpha5, alpha6, beta5) = (
        format!("{TITLETREE_S}/Alpha_Chapter 5.cbz"),
        format!("{TITLETREE_S}/Alpha_Chapter 6.cbz"),
        format!("{TITLETREE_S}/Beta_Chapter 5.cbz"),
    );
    let paths = [
        "s/fan/c005.cbz",
        "s/fan/c006.cbz",
        alpha5.as_str(),
        alpha6.as_str(),
        beta5.as_str(),
    ];
    let m = Manifest {
        members: (paths.iter())
            .map(|p| held_out("s", Kind::Chapter, p))
            .collect(),
        adjudications: Vec::new(),
    };
    let mut rows = vec![
        pair_at(&m, "s/fan/c005.cbz", &alpha5, 0.9),
        pair_at(&m, "s/fan/c005.cbz", &beta5, 0.9),
    ];
    assert!(rows.iter().all(|r| r.copy == "Copy"));
    assert_eq!(copy_judged(&m, &rows, &[]).1, []);
    rows.push(pair_at(&m, "s/fan/c006.cbz", &alpha6, 0.9));
    assert_eq!(
        copy_judged(&m, &rows, &[]).1,
        [pair_of(TITLETREE_S, "s/fan")]
    );
}

/// Series `s` holding v01 to v03, its alt c001 and c003 anchored in v01 and
/// c005 and c007 in v02, so that c002 and c006 go by number; c006's truth
/// puts it in v`c006`, every other chapter in the volume its anchors give.
fn misplaced_series(c006: u32) -> (Manifest, Vec<PairRow>) {
    let fan = |n: u32| format!("s/fan/c{n:03}.cbz");
    let truth = [(1, 1), (2, 1), (3, 1), (5, 2), (6, c006), (7, 2)];
    let chapters: Vec<(String, Option<u32>)> =
        (truth.iter()).map(|&(n, v)| (fan(n), Some(v))).collect();
    let listed: Vec<(&str, Option<u32>)> =
        (chapters.iter()).map(|(p, v)| (p.as_str(), *v)).collect();
    let m = placed_series(&["s/v01.cbz", "s/v02.cbz", "s/v03.cbz"], &listed);
    let anchors = [
        pair_at(&m, &fan(1), "s/v01.cbz", 0.9),
        pair_at(&m, &fan(3), "s/v01.cbz", 0.9),
        pair_at(&m, &fan(5), "s/v02.cbz", 0.9),
        pair_at(&m, &fan(7), "s/v02.cbz", 0.9),
    ];
    let rows = with_own_volumes(&m, &anchors);
    (m, rows)
}

/// One chapter placed by number in a volume its truth puts it outside fails
/// line 6; placed in its own volume, the line passes.
#[test]
fn one_misplacement_fails_line_six() {
    let placed_with = |c006: u32| {
        let (m, rows) = misplaced_series(c006);
        line_six_judged(&m, &rows, &[])
    };
    let (judged, lines) = placed_with(2);
    assert_eq!(judged.outcome, Outcome::Passes);
    assert_eq!(
        lines[0],
        VolumeLine {
            volume: 1,
            folder: "s/fan".to_owned(),
            last_anchor: Some(3.0),
            last_chapter: Some(3.0),
            by_number: 1,
            right: 1,
            wrong: 0,
            awaiting: 0,
            between: Vec::new(),
        }
    );
    let counts: Vec<(u32, u32, u32)> = (lines.iter())
        .map(|l| (l.volume, l.by_number, l.right))
        .collect();
    assert_eq!(counts, [(1, 1, 1), (2, 1, 1)]);
    let (judged, lines) = placed_with(3);
    assert_eq!(
        (judged.outcome, judged.failures),
        (Outcome::Fails, vec![pair_of("s/fan/c006.cbz", "s/v02.cbz")])
    );
    let counts: Vec<(u32, u32, u32)> = (lines.iter())
        .map(|l| (l.volume, l.by_number, l.right))
        .collect();
    assert_eq!(counts, [(1, 1, 1), (2, 1, 0), (3, 0, 0)]);
}

/// The owner's "same" on a labelled negative at the bar relabels it: the
/// rule then passes after one relabel.
#[test]
fn a_relabel_reads_passes_after() {
    let m = judged_series();
    let rows = with_own_volumes(
        &m,
        &[pair_at(&m, C060, V06, bar()), pair_at(&m, C041, V05, 0.9)],
    );
    let unanswered = in_volume_judged(&m, &rows, &[]);
    assert_eq!(unanswered.outcome, Outcome::Fails);
    assert_eq!(unanswered.to_owner, [pair_of(C060, V06)]);
    let judged = in_volume_judged(&m, &rows, &answers(&[(V06, C060, true)]));
    assert_eq!(
        (judged.outcome, judged.relabels),
        (Outcome::PassesAfter(1), 1)
    );
    assert_eq!((judged.failures, judged.to_owner), (vec![], vec![]));
}

fn every_judgement(
    m: &Manifest,
    rows: &[PairRow],
    verdicts: &[Adjudication],
) -> [Result<(), String>; 4] {
    let frozen = bars();
    [
        chapter_in_volume(m, rows, &frozen, verdicts).map(drop),
        copy_rule(m, rows, &frozen, verdicts).map(drop),
        approach_b(m, rows, &frozen, verdicts).map(drop),
        to_judge(m, rows, &frozen, verdicts).map(drop),
    ]
}

/// On held out a verdict stands only on a pair put to the owner: an
/// unlabelled pair at or above a bar, a labelled negative at or above the
/// lower of the bar and `SHOWN_NEGATIVE`, or line 6's pair for an unlabelled
/// chapter placed by number, however low it scores. Every judgement refuses
/// a verdict on a labelled positive, on a pair under those, or naming no
/// member.
#[test]
fn a_verdict_below_the_bar_or_on_a_positive_is_refused() {
    let fan = |n: u32| format!("s/fan/c{n:03}.cbz");
    let (c041, c042, c043, c044) = (fan(41), fan(42), fan(43), fan(44));
    let m = placed_series(
        &[V05, V06, RAW_V05],
        &[
            (&c041, Some(5)),
            (&c042, None),
            (&c043, Some(5)),
            (&c044, None),
        ],
    );
    let shown = pair_at(&m, &c041, V06, 0.55);
    assert!(SHOWN_NEGATIVE <= shown.c && shown.c < bar());
    let given = [
        pair_at(&m, &c041, V05, 0.95),
        pair_at(&m, &c043, V05, 0.95),
        pair_at(&m, &c042, V05, 0.3),
        pair_at(&m, &c042, RAW_V05, 0.2),
        pair_at(&m, &c042, V06, 0.25),
        shown,
        pair_at(&m, &c044, V06, bar()),
        pair_at(&m, &c043, V06, NEGATIVE),
    ];
    let rows = with_own_volumes(&m, &given);
    let accepted = answers(&[(&c042, V05, true), (&c041, V06, false), (&c044, V06, true)]);
    for result in every_judgement(&m, &rows, &accepted) {
        assert_eq!(result, Ok(()));
    }
    let refused = [
        (c041.as_str(), V05),
        (c042.as_str(), V06),
        (c043.as_str(), V06),
        ("s/fan/c099.cbz", V05),
    ];
    for (a, b) in refused {
        for result in every_judgement(&m, &rows, &answers(&[(a, b, true)])) {
            let why = result.expect_err("a verdict on a pair never put to the owner");
            assert!(why.contains(a), "{why}");
        }
    }
}

/// A folder's numbers place its own chapters alone. The `fan` folder's c004
/// lies below that folder's first anchor, in v02, and goes to the entry,
/// though the Titletree folder's anchors 1 and 5 in v01 enclose its number.
/// The Titletree title folder is one folder: one translator's anchors place
/// another's chapter 3.
#[test]
fn numbers_compare_within_one_folder() {
    let titletree = |name: &str| format!("{TITLETREE_S}/{name}.cbz");
    let (alpha1, alpha5) = (titletree("Alpha_Chapter 1"), titletree("Alpha_Chapter 5"));
    let beta3 = titletree("Beta_Chapter 3");
    let m = placed_series(
        &["s/v01.cbz", "s/v02.cbz"],
        &[
            (&alpha1, Some(1)),
            (&alpha5, Some(1)),
            (&beta3, Some(1)),
            ("s/fan/c004.cbz", Some(2)),
            ("s/fan/c010.cbz", Some(2)),
            ("s/fan/c012.cbz", Some(2)),
        ],
    );
    let anchors = [
        pair_at(&m, &alpha1, "s/v01.cbz", 0.9),
        pair_at(&m, &alpha5, "s/v01.cbz", 0.9),
        pair_at(&m, "s/fan/c010.cbz", "s/v02.cbz", 0.9),
        pair_at(&m, "s/fan/c012.cbz", "s/v02.cbz", 0.9),
    ];
    let (judged, lines) = line_six_judged(&m, &with_own_volumes(&m, &anchors), &[]);
    assert_eq!(judged.outcome, Outcome::Passes);
    let line = |volume, folder: &str, last: f64, by_number| VolumeLine {
        volume,
        folder: folder.to_owned(),
        last_anchor: Some(last),
        last_chapter: Some(last),
        by_number,
        right: by_number,
        wrong: 0,
        awaiting: 0,
        between: Vec::new(),
    };
    assert_eq!(
        lines,
        [line(1, TITLETREE_S, 5.0, 1), line(2, "s/fan", 12.0, 0)]
    );
}

/// An unlabelled chapter placed by number goes to the owner as an inside
/// question, against the edition of its volume it scores best on, and the
/// owner's answer decides it.
#[test]
fn an_unlabelled_chapter_placed_by_number_goes_to_the_owner() {
    const V01: &str = "s/v01.cbz";
    const RAW_V01: &str = "s/raw/v01.cbz";
    const C002: &str = "s/fan/c002.cbz";
    let m = placed_series(
        &[V01, RAW_V01, "s/v02.cbz"],
        &[
            ("s/fan/c001.cbz", Some(1)),
            (C002, None),
            ("s/fan/c003.cbz", Some(1)),
        ],
    );
    let given = [
        pair_at(&m, "s/fan/c001.cbz", V01, 0.9),
        pair_at(&m, "s/fan/c003.cbz", V01, 0.9),
        pair_at(&m, C002, RAW_V01, 0.3),
        pair_at(&m, C002, V01, 0.35),
        pair_at(&m, C002, "s/v02.cbz", 0.2),
    ];
    let rows = with_own_volumes(&m, &given);
    let asked = |verdicts: &[Adjudication]| -> Vec<(String, String, Question)> {
        (to_judge(&m, &rows, &bars(), verdicts).unwrap_or_else(|why| panic!("{why}")))
            .into_iter()
            .map(|p| (p.a, p.b, p.question))
            .collect()
    };
    assert_eq!(
        asked(&[]),
        [(C002.to_owned(), V01.to_owned(), Question::Inside)]
    );
    let (judged, lines) = line_six_judged(&m, &rows, &[]);
    assert_eq!(
        (judged.outcome, judged.to_owner),
        (Outcome::Passes, vec![pair_of(C002, V01)])
    );
    let counts = |l: &VolumeLine| (l.volume, l.by_number, l.right, l.wrong, l.awaiting);
    assert_eq!(counts(&lines[0]), (1, 1, 0, 0, 1));

    let not_inside = answers(&[(C002, V01, false)]);
    let (judged, lines) = line_six_judged(&m, &rows, &not_inside);
    assert_eq!(
        (judged.outcome, judged.failures),
        (Outcome::Fails, vec![pair_of(C002, V01)])
    );
    assert_eq!(counts(&lines[0]), (1, 1, 0, 1, 0));
    assert_eq!(asked(&not_inside), []);

    let inside = answers(&[(V01, C002, true)]);
    let (judged, lines) = line_six_judged(&m, &rows, &inside);
    assert_eq!((judged.outcome, judged.to_owner), (Outcome::Passes, vec![]));
    assert_eq!(
        (lines[0].volume, lines[0].by_number, lines[0].right),
        (1, 1, 1)
    );
}

/// A chapter under 8 slots takes no copy's anchor and goes by its number:
/// alt c002 joins v01 between its folder's anchors, where at 100 slots it
/// follows its Titletree copy's anchor into v02.
#[test]
fn a_short_chapter_takes_no_copy_anchor() {
    const C002: &str = "s/fan/c002.cbz";
    let web2 = format!("{TITLETREE_S}/Chapter 2.cbz");
    let m = placed_series(
        &["s/v01.cbz", "s/v02.cbz"],
        &[
            ("s/fan/c001.cbz", Some(1)),
            (C002, Some(1)),
            ("s/fan/c003.cbz", Some(1)),
            (&web2, None),
        ],
    );
    let anchors = [
        pair_at(&m, "s/fan/c001.cbz", "s/v01.cbz", 0.9),
        pair_at(&m, "s/fan/c003.cbz", "s/v01.cbz", 0.9),
        pair_at(&m, &web2, "s/v02.cbz", 0.9),
    ];
    let fan_v01 = |copy: PairRow, own: &[PairRow]| {
        assert_eq!(copy.copy, "Copy");
        let given: Vec<PairRow> = (anchors.iter().chain(own)).cloned().chain([copy]).collect();
        let (_, lines) = line_six_judged(&m, &with_own_volumes(&m, &given), &[]);
        let line = (lines.iter()).find(|l| l.folder == "s/fan" && l.volume == 1);
        line.map(|l| l.by_number)
    };
    assert_eq!(fan_v01(pair_at(&m, C002, &web2, 0.9), &[]), Some(0));
    let short = [
        short_pair_at(&m, C002, "s/v01.cbz", LOW),
        short_pair_at(&m, C002, "s/v02.cbz", LOW),
    ];
    assert_eq!(
        fan_v01(short_pair_at(&m, C002, &web2, 0.9), &short),
        Some(1)
    );
}

/// The dev rounds put pairs to the owner against bars still moving, so a
/// dev verdict under the frozen bar stands, where on held out the same
/// verdict is refused.
#[test]
fn a_dev_verdict_under_the_frozen_bar_stands() {
    let held = placed_series(&[V05, V06], &[(C041, None)]);
    let dev = Manifest {
        members: (held.members.iter())
            .map(|x| Member {
                split: Split::Dev,
                ..x.clone()
            })
            .collect(),
        adjudications: Vec::new(),
    };
    let verdict = answers(&[(C041, V05, true)]);
    for (m, stands) in [(&dev, true), (&held, false)] {
        let rows = with_own_volumes(m, &[]);
        assert!(rows.iter().all(|r| r.label == "Unlabelled" && r.c < bar()));
        for result in every_judgement(m, &rows, &verdict) {
            assert_eq!(result.is_ok(), stands, "{result:?}");
        }
    }
}

/// Approach B reads a chapter against each volume number at its best
/// edition: c010 anchors through raw v02 alone, and so bounds c011. A
/// chapter missing its pair with one of its series' volumes is refused, as
/// step 4 scores it against both.
#[test]
fn approach_b_reads_every_edition_and_refuses_a_missing_pair() {
    const RAW_V02: &str = "s/raw/v02.cbz";
    let fan = |n: u32| format!("s/fan/c{n:03}.cbz");
    let (c010, c011, c012) = (fan(10), fan(11), fan(12));
    let m = placed_series(
        &["s/v01.cbz", "s/v02.cbz", RAW_V02],
        &[(&c010, Some(2)), (&c011, Some(2)), (&c012, Some(2))],
    );
    let anchors = [
        pair_at(&m, &c010, RAW_V02, 0.9),
        pair_at(&m, &c012, "s/v02.cbz", 0.9),
    ];
    let rows = with_own_volumes(&m, &anchors);
    let (_, lines) = line_six_judged(&m, &rows, &[]);
    let counts: Vec<(u32, Option<f64>, u32)> = (lines.iter())
        .map(|l| (l.volume, l.last_anchor, l.by_number))
        .collect();
    assert_eq!(counts, [(2, Some(12.0), 1)]);

    let missing: Vec<PairRow> = (rows.into_iter())
        .filter(|r| !(r.a == c011 && r.b == "s/v01.cbz"))
        .collect();
    let why = approach_b(&m, &missing, &bars(), &[]).expect_err("a missing own-volume pair");
    assert!(why.contains(&format!("{c011} and s/v01.cbz")), "{why}");
}

/// A chapter whose copies anchored in two volumes takes neither, and goes
/// by its number.
#[test]
fn copies_anchored_in_two_volumes_give_no_copy_anchor() {
    const C002: &str = "s/fan/c002.cbz";
    let web2 = format!("{TITLETREE_S}/Chapter 2.cbz");
    let m = placed_series(
        &["s/v01.cbz", "s/v02.cbz"],
        &[
            ("s/fan/c001.cbz", Some(1)),
            (C002, Some(1)),
            ("s/fan/c003.cbz", Some(1)),
            (&web2, None),
            ("s/scan/c002.cbz", None),
        ],
    );
    let given = [
        pair_at(&m, "s/fan/c001.cbz", "s/v01.cbz", 0.9),
        pair_at(&m, "s/fan/c003.cbz", "s/v01.cbz", 0.9),
        pair_at(&m, &web2, "s/v02.cbz", 0.9),
        pair_at(&m, "s/scan/c002.cbz", "s/v01.cbz", 0.9),
        pair_at(&m, C002, &web2, 0.9),
        pair_at(&m, C002, "s/scan/c002.cbz", 0.9),
    ];
    let (_, lines) = line_six_judged(&m, &with_own_volumes(&m, &given), &[]);
    let fan_v01 = (lines.iter()).find(|l| l.folder == "s/fan" && l.volume == 1);
    assert_eq!(fan_v01.map(|l| (l.by_number, l.right)), Some((1, 1)));
}

/// A bar above 1 means no bar fits, and then the rule fails. The rows on
/// which each rule passes with a bar fail both the chapter-in-volume rule
/// and the copy rule with none, though no pair fails either.
#[test]
fn a_rule_with_no_bar_fails() {
    const WEB_C041: &str = "s/web/c041.cbz";
    let mut m = judged_series();
    m.members.extend([
        held_out("s", Kind::Chapter, WEB_C041),
        held_out("t", Kind::Chapter, "t/c041.cbz"),
    ]);
    let given = [
        pair_at(&m, C041, V05, 0.9),
        pair_at(&m, C041, WEB_C041, 0.95),
        pair_at(&m, C041, "t/c041.cbz", NEGATIVE),
    ];
    let rows = with_own_volumes(&m, &given);
    let judged = |frozen: &Frozen| {
        let in_volume = chapter_in_volume(&m, &rows, frozen, &[]);
        let copies = copy_rule(&m, &rows, frozen, &[]);
        let (in_volume, (copies, _)) =
            (in_volume.and_then(|j| Ok((j, copies?)))).unwrap_or_else(|why| panic!("{why}"));
        (
            (in_volume.outcome, in_volume.failures.len()),
            (copies.outcome, copies.failures.len()),
        )
    };
    assert_eq!(
        judged(&bars()),
        ((Outcome::Passes, 0), (Outcome::Passes, 0))
    );
    assert_eq!(
        judged(&frozen_at(None, None)),
        ((Outcome::Fails, 0), (Outcome::Fails, 0))
    );
}

/// Line 6 is untested where it placed no chapter by number, and where the
/// chapter-in-volume rule has no bar: the rows that fail it with a bar
/// leave it untested with none.
#[test]
fn line_six_is_untested_with_nothing_placed_by_number_or_no_bar() {
    let m = judged_series();
    let rows = with_own_volumes(&m, &[pair_at(&m, C041, V05, 0.9)]);
    let (judged, lines) = line_six_judged(&m, &rows, &[]);
    assert_eq!(judged.outcome, Outcome::Untested);
    let counts: Vec<(u32, Option<f64>, u32)> = (lines.iter())
        .map(|l| (l.volume, l.last_anchor, l.by_number))
        .collect();
    assert_eq!(counts, [(5, Some(41.0), 0)]);

    let (m, rows) = misplaced_series(3);
    assert_eq!(line_six_judged(&m, &rows, &[]).0.outcome, Outcome::Fails);
    let no_bar = frozen_at(None, Some(bar()));
    let (judged, _) = approach_b(&m, &rows, &no_bar, &[]).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(judged.outcome, Outcome::Untested);
}

/// Step 4's chapters are listed by path on their volume's line, and step
/// 3's are not. Alt c002, between anchors in v01 and v02, joins v02 on its
/// higher C; c004, between two anchors in v02, joins it by number.
#[test]
fn a_step_four_chapter_is_listed_on_its_volumes_line() {
    let fan = |n: u32| format!("s/fan/c{n:03}.cbz");
    let truth = [(1, 1), (2, 2), (3, 2), (4, 2), (5, 2)];
    let chapters: Vec<(String, Option<u32>)> =
        (truth.iter()).map(|&(n, v)| (fan(n), Some(v))).collect();
    let listed: Vec<(&str, Option<u32>)> =
        (chapters.iter()).map(|(p, v)| (p.as_str(), *v)).collect();
    let m = placed_series(&["s/v01.cbz", "s/v02.cbz"], &listed);
    let given = [
        pair_at(&m, &fan(1), "s/v01.cbz", 0.9),
        pair_at(&m, &fan(3), "s/v02.cbz", 0.9),
        pair_at(&m, &fan(5), "s/v02.cbz", 0.9),
        pair_at(&m, &fan(2), "s/v01.cbz", 0.3),
        pair_at(&m, &fan(2), "s/v02.cbz", 0.4),
    ];
    let (judged, lines) = line_six_judged(&m, &with_own_volumes(&m, &given), &[]);
    assert_eq!(judged.outcome, Outcome::Passes);
    let line = |volume, last: f64, by_number, between: &[String]| VolumeLine {
        volume,
        folder: "s/fan".to_owned(),
        last_anchor: Some(last),
        last_chapter: Some(last),
        by_number,
        right: by_number,
        wrong: 0,
        awaiting: 0,
        between: between.to_vec(),
    };
    assert_eq!(lines, [line(1, 1.0, 0, &[]), line(2, 5.0, 2, &[fan(2)])]);
}

/// A held-out run's world: dev series `s` and held-out series `h` as real
/// archives, `h/c001` a directory of two; the dev scores in `ev`; and the
/// bars they derive, committed once on a clean checkout.
struct HeldOutWorld {
    _dir: TempDir,
    root: PathBuf,
    library: PathBuf,
    ev: PathBuf,
    m: Manifest,
    scores: String,
    bars: String,
}

impl HeldOutWorld {
    fn new(tag: &str) -> Self {
        let dir = TempDir::new(tag);
        let root = dir.path().to_path_buf();
        let library = root.join("library");
        let archives = [
            ("s", "v01.cbz", 6, 0),
            ("s", "c001.cbz", 3, 10),
            ("h", "v01.cbz", 6, 20),
            ("h/c001", "part1.cbz", 2, 30),
            ("h/c001", "part2.cbz", 2, 40),
        ];
        for (sub, name, pages, seed) in archives {
            let at = library.join(sub);
            std::fs::create_dir_all(&at).expect("a library directory");
            let _ = cbz_pages(&at, name, pages, seed);
        }
        let mut c001 = at_path("s", Kind::Chapter, "s/c001.cbz", Split::Dev);
        c001.in_volume = Some(1);
        let m = Manifest {
            members: vec![
                at_path("s", Kind::Volume, "s/v01.cbz", Split::Dev),
                c001,
                held_out("h", Kind::Volume, "h/v01.cbz"),
                held_out("h", Kind::Chapter, "h/c001"),
            ],
            adjudications: Vec::new(),
        };
        let scores = scores_text(STAMP, &[c_of_hundred(&m, "s/c001.cbz", "s/v01.cbz", 90)]);
        let bars = derive(&m, &scores, "[]")
            .unwrap_or_else(|why| panic!("{why}"))
            .text();
        let mut world = Self {
            _dir: dir,
            ev: PathBuf::new(),
            root,
            library,
            m,
            scores,
            bars,
        };
        world.ev = world.evidence("ev");
        world
    }

    /// An evidence directory holding the dev scores and nothing else.
    fn evidence(&self, name: &str) -> PathBuf {
        let ev = self.root.join(name);
        std::fs::create_dir_all(ev.join("dev")).expect("the dev directory");
        std::fs::write(ev.join("dev/scores.tsv"), &self.scores).expect("the dev scores");
        ev
    }

    /// Git's facts on the frozen bars, with `later` the paths the commits
    /// since the freeze touch.
    fn facts(&self, later: Option<&str>) -> GitFacts {
        GitFacts {
            committed: Some(self.bars.clone()),
            touching: Some("f00d\n".to_owned()),
            commit: Some("f00d 1764633600".to_owned()),
            status: Some(String::new()),
            later: later.map(str::to_owned),
        }
    }

    fn preflight(&self, ev: &Path, c: &Checkout) -> Result<Vec<String>, String> {
        preflight(&self.library, ev, &self.m, c).map(|(_, lines)| lines)
    }
}

fn checkout<'a>(bars: Option<&'a str>, verdicts: &'a str, facts: &'a GitFacts) -> Checkout<'a> {
    Checkout {
        bars,
        verdicts,
        facts,
    }
}

/// A held-out member's print found in the cache stops the run: one printed
/// through the run's own cache, and one archive of a directory member alone.
/// A dev member's print, the dev run's, stops nothing. The cache names an
/// entry by the digest, as the preflight reads it.
#[test]
fn the_held_out_run_refuses_a_cached_held_out_member() {
    let w = HeldOutWorld::new("chapter-preflight-cache");
    let facts = w.facts(Some(""));
    let c = checkout(Some(&w.bars), "[]", &facts);
    let lines = w.preflight(&w.ev, &c).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(
        lines.last().map(String::as_str),
        Some("held-out cache hits: 0")
    );

    let cache = w.ev.join("fp-cache");
    let print = |path: &str| {
        let x = &w.m.members[at(&w.m, path)];
        print_member(&cache, &w.library, x, Variant::Today).unwrap_or_else(|why| panic!("{why}"));
    };
    print("s/c001.cbz");
    w.preflight(&w.ev, &c).unwrap_or_else(|why| panic!("{why}"));
    print("h/v01.cbz");
    let digest = taiyaku_read::member_digest(&w.library.join("h/v01.cbz")).expect("a digest");
    assert!(cache.join(format!("{digest}.json")).is_file());
    let why = w
        .preflight(&w.ev, &c)
        .expect_err("a cached held-out volume");
    assert!(
        why.contains("h/v01.cbz") && !why.contains("h/c001"),
        "{why}"
    );

    let part = w.evidence("part");
    let archive = w.library.join("h/c001/part2.cbz");
    crate::cache::member_pages(&part.join("fp-cache"), &archive).expect("one archive printed");
    let why = w
        .preflight(&part, &c)
        .expect_err("one archive of a held-out member cached");
    assert!(why.contains("h/c001") && !why.contains("h/v01"), "{why}");
}

/// Code committed since the freeze stops the run, and so does a commit
/// holding this test's verdicts beside code, or another test's verdicts;
/// commits holding this test's verdicts alone do not.
#[test]
fn the_held_out_run_refuses_a_code_commit_since_the_freeze() {
    let w = HeldOutWorld::new("chapter-preflight-code");
    let run = |later: Option<&str>| {
        let facts = w.facts(later);
        w.preflight(&w.ev, &checkout(Some(&w.bars), "[]", &facts))
    };
    let code = [
        "crates/taiyaku-cli/src/match_experiment/chapter_test/judge.rs\n".to_owned(),
        "Cargo.lock\n".to_owned(),
        "crates/taiyaku-cli/src/match_experiment/volume_test/verdicts.json\n".to_owned(),
        format!("{VERDICTS_PATH}\ncrates/taiyaku-cli/src/match_experiment/chapter_test/run.rs\n"),
    ];
    for later in &code {
        let why = run(Some(later)).expect_err(later);
        assert!(why.contains("commits since the freeze touch"), "{why}");
    }
    assert!(run(None).is_err(), "a freeze git could not read past");
    run(Some(&format!("{VERDICTS_PATH}\n{VERDICTS_PATH}\n"))).unwrap_or_else(|why| panic!("{why}"));
    run(Some("")).unwrap_or_else(|why| panic!("{why}"));
}

/// Each other refusal, one change from a run the preflight lets start.
#[test]
fn the_held_out_run_refuses_a_moved_bar_a_dirty_checkout_or_a_second_run() {
    let w = HeldOutWorld::new("chapter-preflight-refusals");
    let clean = w.facts(Some(""));
    let refused = |bars: Option<&str>, verdicts: &str, facts: &GitFacts, ev: &Path| {
        let why = w.preflight(ev, &checkout(bars, verdicts, facts));
        why.expect_err("refused")
    };
    let bars = Some(w.bars.as_str());
    w.preflight(&w.ev, &checkout(bars, "[]", &clean))
        .unwrap_or_else(|why| panic!("{why}"));

    assert!(refused(None, "[]", &clean, &w.ev).contains("does not exist"));
    let gap = format!("\"gap\": {GAP}");
    assert!(w.bars.contains(&gap), "{}", w.bars);
    let moved = w.bars.replace(&gap, &format!("\"gap\": {}", GAP + 0.01));
    let why = refused(Some(&moved), "[]", &clean, &w.ev);
    assert!(why.contains("differs from the one HEAD commits"), "{why}");
    let head = GitFacts {
        committed: Some(moved.clone()),
        ..clean.clone()
    };
    let why = refused(Some(&moved), "[]", &head, &w.ev);
    assert!(why.contains("not what the dev scores"), "{why}");
    let twice = GitFacts {
        touching: Some("f00d\nbeef\n".to_owned()),
        ..clean.clone()
    };
    assert!(refused(bars, "[]", &twice, &w.ev).contains("2 commits touch"));
    let dirty = GitFacts {
        status: Some(" M crates/taiyaku-cli/src/main.rs\n".to_owned()),
        ..clean.clone()
    };
    assert!(refused(bars, "[]", &dirty, &w.ev).contains("uncommitted"));
    let ruled = verdicts_json(&[("h/c001", "h/v01.cbz", true)]);
    let why = refused(bars, &ruled, &clean, &w.ev);
    assert!(why.contains("held-out pair before"), "{why}");
    let scored = w.evidence("scored");
    std::fs::create_dir_all(scored.join("held-out")).expect("the held-out directory");
    std::fs::write(scored.join("held-out/report.txt"), "a report").expect("a report");
    assert!(refused(bars, "[]", &clean, &scored).contains("scored once"));
}

/// The held-out run asks git about this test's `bars.json`, not O340's, and
/// allows the verdicts file the test compiles in.
#[test]
fn the_held_out_run_asks_git_about_its_own_bars() {
    let asked = std::cell::RefCell::new(Vec::new());
    let facts = checkout_facts(|args| {
        asked.borrow_mut().push(args.join(" "));
        None
    });
    assert!(facts.later.is_none());
    let asked = asked.into_inner();
    assert!(
        asked.contains(&format!("show HEAD:./{BARS_FILE}")),
        "{asked:?}"
    );
    assert!(
        asked.iter().all(|a| !a.contains("volume_test")),
        "{asked:?}"
    );
    let package = Path::new(env!("CARGO_MANIFEST_DIR"));
    assert_eq!(package.join(BARS_FILE), super::source("bars.json"));
    let top = package.join("../..").join(VERDICTS_PATH);
    assert_eq!(
        top.canonicalize().expect("the verdicts"),
        super::source("verdicts.json")
            .canonicalize()
            .expect("the verdicts")
    );
}

/// Dev series `s` holds v01 and v02, its c001–c010 in v01, each against both
/// volumes; held-out `chainsaw-man` holds v01 and its c001. The first
/// `hits` dev chapters lead with v01 in their lookup, the rest with v02.
fn report_world(
    hits: usize,
) -> (
    Manifest,
    Vec<PairRow>,
    Vec<PairRow>,
    Vec<LookupLine>,
    Vec<LookupLine>,
) {
    let dev = |kind, path: &str| at_path("s", kind, path, Split::Dev);
    let mut members = vec![
        dev(Kind::Volume, "s/v01.cbz"),
        dev(Kind::Volume, "s/v02.cbz"),
    ];
    let chapters: Vec<String> = (1..=10).map(|n| format!("s/c{n:03}.cbz")).collect();
    for path in &chapters {
        let mut x = dev(Kind::Chapter, path);
        x.in_volume = Some(1);
        members.push(x);
    }
    let mut c001 = held_out("chainsaw-man", Kind::Chapter, "chainsaw-man/c001.cbz");
    c001.in_volume = Some(1);
    members.extend([
        held_out("chainsaw-man", Kind::Volume, "chainsaw-man/v01.cbz"),
        c001,
    ]);
    let m = Manifest {
        members,
        adjudications: Vec::new(),
    };
    let mut dev_rows = Vec::new();
    let mut dev_lookups = Vec::new();
    for (n, path) in chapters.iter().enumerate() {
        dev_rows.push(pair_at(&m, path, "s/v01.cbz", 0.9));
        dev_rows.push(pair_at(&m, path, "s/v02.cbz", LOW));
        let leader = if n < hits { "s/v01.cbz" } else { "s/v02.cbz" };
        dev_lookups.push(LookupLine {
            member: path.clone(),
            ranked: vec![leader.to_owned()],
        });
    }
    dev_lookups.push(LookupLine {
        member: "s/v01.cbz".to_owned(),
        ranked: chapters[..3].to_vec(),
    });
    let held_rows = vec![pair_at(
        &m,
        "chainsaw-man/c001.cbz",
        "chainsaw-man/v01.cbz",
        0.9,
    )];
    let held_lookups = vec![LookupLine {
        member: "chainsaw-man/c001.cbz".to_owned(),
        ranked: vec!["chainsaw-man/v01.cbz".to_owned()],
    }];
    (m, dev_rows, held_rows, dev_lookups, held_lookups)
}

fn report_of(hits: usize, scored: bool) -> String {
    let (m, dev_rows, held_rows, dev_lookups, held_lookups) = report_world(hits);
    let dev = Tables {
        rows: &dev_rows,
        lookups: &dev_lookups,
    };
    let held = if scored {
        Tables {
            rows: &held_rows,
            lookups: &held_lookups,
        }
    } else {
        Tables {
            rows: &[],
            lookups: &[],
        }
    };
    report_text(STAMP, &m, dev, held, &bars(), &[]).unwrap_or_else(|why| panic!("{why}"))
}

/// The two figures a line gives, dev's and held out's, from its last two
/// cells.
fn cells<'r>(report: &'r str, label: &str) -> [&'r str; 2] {
    let line = (report.lines().find(|l| l.starts_with(label)))
        .unwrap_or_else(|| panic!("no line {label:?} in\n{report}"));
    let cells: Vec<&str> = line[label.len()..]
        .split("  ")
        .map(str::trim)
        .filter(|c| !c.is_empty())
        .collect();
    match cells.as_slice() {
        &[dev, held_out] => [dev, held_out],
        _ => panic!("{line:?} does not hold two cells"),
    }
}

/// Lines 1 to 7 in order, a disclosed series on its own line, P2 read
/// against the first measurement's share, and a `verdict:` line per rule
/// last.
#[test]
fn the_report_gives_each_line_in_order_and_a_verdict_per_rule() {
    let report = report_of(9, true);
    let headings = [
        "## lines 1 and 2",
        "## line 3",
        "## line 4",
        "## line 5",
        "## line 6",
        "## line 7",
    ];
    let at: Vec<usize> = (headings.iter())
        .map(|h| {
            report
                .find(h)
                .unwrap_or_else(|| panic!("no {h} in\n{report}"))
        })
        .collect();
    assert!(at.windows(2).all(|w| w[0] < w[1]), "{report}");
    let last: Vec<&str> = report.lines().rev().take(3).collect();
    assert!(last.iter().all(|l| l.starts_with("verdict: ")), "{report}");
    assert!(
        last[2].contains("chapter-in-volume")
            && last[1].contains("copy")
            && last[0].contains("approach B"),
        "{last:?}"
    );

    assert_eq!(
        cells(&report, "  chainsaw-man (disclosed)"),
        ["-", "1 of 1"]
    );
    assert_eq!(cells(&report, "  s "), ["10 of 10", "-"]);
    assert!(reaches(9, 10, P2_PERCENT) && !reaches(8, 10, P2_PERCENT));
    let p2 = format!("P2 against its {P2_PERCENT}%");
    assert_eq!(cells(&report, &p2), ["holds", "holds"]);
    assert_eq!(cells(&report_of(8, true), &p2), ["fails", "holds"]);
    assert!(
        report.contains("dev s/v01.cbz: holds 10 chapter files, ranked 1 2 3 - - - - - - -"),
        "{report}"
    );

    let unscored = report_of(9, false);
    let last: Vec<&str> = unscored.lines().rev().take(3).collect();
    assert!(
        last.iter().all(|l| l.contains("held out not yet scored")),
        "{last:?}"
    );
}

/// A row of the other split in a split's table is refused, not judged under
/// the wrong regime.
#[test]
fn the_report_refuses_a_table_holding_the_other_split() {
    let (m, dev_rows, held_rows, dev_lookups, _) = report_world(9);
    let mixed: Vec<PairRow> = dev_rows.iter().chain(&held_rows).cloned().collect();
    let dev = Tables {
        rows: &mixed,
        lookups: &dev_lookups,
    };
    let none = Tables {
        rows: &[],
        lookups: &[],
    };
    let why = report_text(STAMP, &m, dev, none, &bars(), &[]).expect_err("a mixed table");
    assert!(why.contains("chainsaw-man/c001.cbz"), "{why}");
    let swapped = Tables {
        rows: &dev_rows,
        lookups: &dev_lookups,
    };
    assert!(report_text(STAMP, &m, none, swapped, &bars(), &[]).is_err());
    assert!(chapter_in_volume(&m, &mixed, &bars(), &[]).is_err());
}

/// A dev round shows the unlabelled pair at the bar as the dev scores stand,
/// though no bar can be frozen yet, with the pages the alignment paired; run
/// again with nothing answered it is the same round; answered, nothing
/// awaits the owner.
#[test]
fn a_dev_round_shows_the_pairs_the_standing_bars_leave_unjudged() {
    let dir = TempDir::new("chapter-dev-round");
    let library = dir.path().join("library");
    let s = library.join("s");
    std::fs::create_dir_all(&s).expect("the series directory");
    let _ = cbz_pages(&s, "v01.cbz", 10, 0);
    let _ = cbz_pages(&s, "v02.cbz", 10, 100);
    let _ = cbz_pages(&s, "c001.cbz", 4, 3);
    let _ = cbz_pages(&s, "c002.cbz", 4, 200);
    let dev = |kind, path: &str| at_path("s", kind, path, Split::Dev);
    let mut c002 = dev(Kind::Chapter, "s/c002.cbz");
    c002.in_volume = Some(2);
    let m = Manifest {
        members: vec![
            dev(Kind::Volume, "s/v01.cbz"),
            dev(Kind::Volume, "s/v02.cbz"),
            dev(Kind::Chapter, "s/c001.cbz"),
            c002,
        ],
        adjudications: Vec::new(),
    };
    let rows = [
        c_of_hundred(&m, "s/c001.cbz", "s/v01.cbz", 90),
        c_of_hundred(&m, "s/c001.cbz", "s/v02.cbz", 10),
        c_of_hundred(&m, "s/c002.cbz", "s/v01.cbz", 20),
        c_of_hundred(&m, "s/c002.cbz", "s/v02.cbz", 30),
    ];
    let ev = dir.path().join("ev");
    let scores = scores_text(STAMP, &rows);
    std::fs::create_dir_all(ev.join("dev")).expect("the dev directory");
    std::fs::write(ev.join("dev/scores.tsv"), &scores).expect("the dev scores");
    std::fs::write(ev.join("dev/lookup.tsv"), lookup_text(STAMP, &[])).expect("the lookups");
    assert!(
        derive(&m, &scores, "[]").is_err(),
        "a bar with a pair awaiting the owner"
    );

    let round = dev_sheets(&library, &ev, &m, "[]", STAMP).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(round, Some(ev.join("dev/to-judge-1.html")));
    assert!(ev.join("dev/to-judge-1.html").is_file());
    let read = || -> ToJudge {
        let text = std::fs::read_to_string(ev.join("dev/to-judge-1.json")).expect("the round");
        serde_json::from_str(&text).expect("the round parses")
    };
    let listed = read();
    assert_eq!(listed.round, 1);
    let named: Vec<(&str, &str, Question)> = (listed.pairs.iter())
        .map(|p| (p.a.as_str(), p.b.as_str(), p.question))
        .collect();
    assert_eq!(named, [("s/c001.cbz", "s/v01.cbz", Question::Inside)]);
    let pair = &listed.pairs[0];
    assert_eq!((pair.a_count, pair.b_count), (4, 10));
    assert_eq!(
        (pair.a_pages.as_slice(), pair.b_pages.as_slice()),
        (&[0, 1, 2, 3][..], &[3, 4, 5, 6][..])
    );

    let again = dev_sheets(&library, &ev, &m, "[]", STAMP).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(again, Some(ev.join("dev/to-judge-1.html")));
    assert!(!ev.join("dev/to-judge-2.json").exists());
    let answered = verdicts_json(&[("s/c001.cbz", "s/v01.cbz", false)]);
    assert_eq!(dev_sheets(&library, &ev, &m, &answered, STAMP), Ok(None));
}

/// The two figures of the line `sub` that first follows the line `line`.
fn cells_under<'r>(report: &'r str, line: &str, sub: &str) -> [&'r str; 2] {
    let at = (report.find(&format!("\n{line}")))
        .unwrap_or_else(|| panic!("no line {line:?} in\n{report}"));
    cells(&report[at + 1..], sub)
}

fn report_tables<'a>(rows: &'a [PairRow], lookups: &'a [LookupLine]) -> Tables<'a> {
    Tables { rows, lookups }
}

/// Dev `s/c001`, in dev v01 at `own`, meets held-out `frieren`'s v01 at
/// `wrong` in the held-out rows: the report on both.
fn dev_chapter_on_held_out(own: f64, wrong: f64) -> String {
    let mut c001 = at_path("s", Kind::Chapter, "s/c001.cbz", Split::Dev);
    c001.in_volume = Some(1);
    let mut f001 = held_out("frieren", Kind::Chapter, "frieren/c001.cbz");
    f001.in_volume = Some(1);
    let m = Manifest {
        members: vec![
            at_path("s", Kind::Volume, "s/v01.cbz", Split::Dev),
            c001,
            held_out("frieren", Kind::Volume, "frieren/v01.cbz"),
            f001,
        ],
        adjudications: Vec::new(),
    };
    let dev = [pair_at(&m, "s/c001.cbz", "s/v01.cbz", own)];
    let held = [
        pair_at(&m, "frieren/c001.cbz", "frieren/v01.cbz", 0.9),
        pair_at(&m, "s/c001.cbz", "frieren/v01.cbz", wrong),
    ];
    let (dev, held) = (report_tables(&dev, &[]), report_tables(&held, &[]));
    report_text(STAMP, &m, dev, held, &bars(), &[]).unwrap_or_else(|why| panic!("{why}"))
}

/// A dev chapter's wrong pair against a held-out volume, at or above the bar
/// but under its own dev volume, is reported on held out, not failed; tying
/// that volume, or above it, it fails.
#[test]
fn a_dev_chapters_held_out_wrong_pair_its_own_volume_outscores_is_reported() {
    let failure = "held out failure: s/c001.cbz and frieren/v01.cbz";
    let outscored = "held out outscored: s/c001.cbz and frieren/v01.cbz";
    assert!(0.8 >= bar());
    let report = dev_chapter_on_held_out(0.95, 0.8);
    assert!(
        report.contains(outscored) && !report.contains(failure),
        "{report}"
    );
    assert_eq!(cells(&report, "outcome")[1], "passes");
    for (own, wrong) in [(0.8, 0.8), (0.95, 0.97)] {
        let report = dev_chapter_on_held_out(own, wrong);
        assert!(
            report.contains(failure) && !report.contains(outscored),
            "{report}"
        );
        assert_eq!(cells(&report, "outcome")[1], "fails");
    }
}

/// Dev series `s` and held-out `chainsaw-man`, disclosed, and `frieren`,
/// each holding v01: `s/c050` and `chainsaw-man/c060` are past it, line
/// 2's, and every other chapter is in it. On held out, dev `s/c050` meets
/// `chainsaw-man`'s v01 wrongly at or above the bar; `chainsaw-man`'s c001
/// leads with its own v01 and `frieren`'s with `chainsaw-man`'s.
fn split_report() -> String {
    let chapter = |series: &str, path: &str, split, in_volume, after_volume| Member {
        in_volume,
        after_volume,
        ..at_path(series, Kind::Chapter, path, split)
    };
    let m = Manifest {
        members: vec![
            at_path("s", Kind::Volume, "s/v01.cbz", Split::Dev),
            chapter("s", "s/c001.cbz", Split::Dev, Some(1), None),
            chapter("s", "s/c050.cbz", Split::Dev, None, Some(1)),
            held_out("chainsaw-man", Kind::Volume, "chainsaw-man/v01.cbz"),
            chapter(
                "chainsaw-man",
                "chainsaw-man/c001.cbz",
                Split::HeldOut,
                Some(1),
                None,
            ),
            chapter(
                "chainsaw-man",
                "chainsaw-man/c060.cbz",
                Split::HeldOut,
                None,
                Some(1),
            ),
            held_out("frieren", Kind::Volume, "frieren/v01.cbz"),
            chapter("frieren", "frieren/c001.cbz", Split::HeldOut, Some(1), None),
        ],
        adjudications: Vec::new(),
    };
    let dev = [
        pair_at(&m, "s/c001.cbz", "s/v01.cbz", 0.95),
        pair_at(&m, "s/c050.cbz", "s/v01.cbz", 0.3),
    ];
    let held = [
        pair_at(&m, "chainsaw-man/c001.cbz", "chainsaw-man/v01.cbz", 0.9),
        pair_at(&m, "chainsaw-man/c060.cbz", "chainsaw-man/v01.cbz", 0.7),
        pair_at(&m, "frieren/c001.cbz", "frieren/v01.cbz", 0.9),
        pair_at(&m, "frieren/c001.cbz", "chainsaw-man/v01.cbz", 0.2),
        pair_at(&m, "s/c050.cbz", "chainsaw-man/v01.cbz", 0.8),
    ];
    let leads = |member: &str, volume: &str| LookupLine {
        member: member.to_owned(),
        ranked: vec![volume.to_owned()],
    };
    let dev_lookups = [leads("s/c001.cbz", "s/v01.cbz")];
    let held_lookups = [
        leads("chainsaw-man/c001.cbz", "chainsaw-man/v01.cbz"),
        leads("frieren/c001.cbz", "chainsaw-man/v01.cbz"),
    ];
    let (dev, held) = (
        report_tables(&dev, &dev_lookups),
        report_tables(&held, &held_lookups),
    );
    report_text(STAMP, &m, dev, held, &bars(), &[]).unwrap_or_else(|why| panic!("{why}"))
}

/// Line 2 and P2 give each series a line of their own, the disclosed among
/// them; a dev chapter in no held volume is no held-out chapter, and its
/// held-out pairs are counted on a line of their own.
#[test]
fn line_two_and_p2_go_by_series_and_count_each_split_its_own_chapters() {
    let report = split_report();
    let line_two = "line 2: wrong pair at or above the bar, of its chapters";
    assert_eq!(cells(&report, line_two), ["0 of 1", "1 of 1"]);
    let disclosed = "  chainsaw-man (disclosed)";
    assert_eq!(cells_under(&report, line_two, disclosed), ["-", "1 of 1"]);
    assert_eq!(cells_under(&report, line_two, "  s "), ["0 of 1", "-"]);
    assert_eq!(
        cells(
            &report,
            "line 2: dev chapters wrong against held-out volumes"
        ),
        ["-", "1 of 1"]
    );

    let p2 = format!("P2: a holding volume among a chapter's {LEADERS} leaders");
    assert_eq!(cells(&report, &p2), ["1 of 1 (100.0%)", "1 of 2 (50.0%)"]);
    assert_eq!(
        cells_under(&report, &p2, disclosed),
        ["-", "1 of 1 (100.0%)"]
    );
    assert_eq!(
        cells_under(&report, &p2, "  frieren"),
        ["-", "0 of 1 (0.0%)"]
    );
    assert_eq!(
        cells_under(&report, &p2, "  every series but the four disclosed"),
        ["1 of 1 (100.0%)", "0 of 1 (0.0%)"]
    );
}

/// Dev series `s` holds v01 and v02. In `s/fan/`, c001, the extra
/// `c001_extra` and the range `ch002-003` are in v01, c004 and the 5-slot
/// `c005_extra` in v02, and c011 and the extras c009 and c010 past it;
/// `s/web/` holds the extra c007 alone, with no truth. `c001_extra` anchors
/// right, the range and c010 anchor in v02, wrongly, c009 goes after v02 as
/// an item, and c007 to the chapter entry.
fn extras_report() -> String {
    let fan = |file: &str| format!("s/fan/{file}");
    let chapter = |path: &str, in_volume, after_volume| Member {
        in_volume,
        after_volume,
        ..at_path("s", Kind::Chapter, path, Split::Dev)
    };
    let m = Manifest {
        members: vec![
            at_path("s", Kind::Volume, "s/v01.cbz", Split::Dev),
            at_path("s", Kind::Volume, "s/v02.cbz", Split::Dev),
            chapter(&fan("c001.cbz"), Some(1), None),
            chapter(&fan("c001_extra.cbz"), Some(1), None),
            chapter(&fan("ch002-003.cbz"), Some(1), None),
            chapter(&fan("c004.cbz"), Some(2), None),
            chapter(&fan("c005_extra.cbz"), Some(2), None),
            chapter(&fan("c009_extra.cbz"), None, Some(2)),
            chapter(&fan("c010_extra.cbz"), None, Some(2)),
            chapter(&fan("c011.cbz"), None, Some(2)),
            chapter("s/web/c007_extra.cbz", None, None),
        ],
        adjudications: Vec::new(),
    };
    let given = [
        pair_at(&m, &fan("c001.cbz"), "s/v01.cbz", 0.9),
        pair_at(&m, &fan("c001_extra.cbz"), "s/v01.cbz", 0.9),
        pair_at(&m, &fan("ch002-003.cbz"), "s/v01.cbz", 0.3),
        pair_at(&m, &fan("ch002-003.cbz"), "s/v02.cbz", 0.65),
        pair_at(&m, &fan("c004.cbz"), "s/v02.cbz", 0.9),
        short_pair_at(&m, &fan("c005_extra.cbz"), "s/v01.cbz", LOW),
        short_pair_at(&m, &fan("c005_extra.cbz"), "s/v02.cbz", 0.9),
        pair_at(&m, &fan("c009_extra.cbz"), "s/v02.cbz", 0.3),
        pair_at(&m, &fan("c010_extra.cbz"), "s/v02.cbz", 0.7),
    ];
    let rows = with_own_volumes(&m, &given);
    let none = report_tables(&[], &[]);
    report_text(STAMP, &m, report_tables(&rows, &[]), none, &bars(), &[])
        .unwrap_or_else(|why| panic!("{why}"))
}

/// Extras and ranges of 8 slots or more have a line of their own under
/// lines 1, 2 and 6, besides line 4's listing; a shorter one is on none.
#[test]
fn extras_and_ranges_have_lines_of_their_own_under_lines_one_two_and_six() {
    let report = extras_report();
    assert!(0.65 >= bar() && 0.7 >= bar() && 0.3 < bar());
    let lines = [
        (
            "line 1: chapters anchored right, of its positives",
            "3 of 4",
        ),
        (
            "line 1: extras and ranges anchored right, of those",
            "1 of 2",
        ),
        (
            "line 2: wrong pair at or above the bar, of its chapters",
            "1 of 3",
        ),
        (
            "line 2: extras and ranges wrong at or above the bar",
            "1 of 2",
        ),
    ];
    for (line, n) in lines {
        assert_eq!(cells(&report, line), [n, "-"], "{line}");
    }
    let six = "line 6: extras and ranges of 8 slots or more";
    assert_eq!(cells(&report, six), ["5", "-"]);
    let placed = [
        ("  in a volume", "3"),
        ("  an item beside a volume, by step 5", "1"),
        ("  the chapter entry, by step 5", "1"),
    ];
    for (line, n) in placed {
        assert_eq!(cells_under(&report, six, line), [n, "-"], "{line}");
    }
}

/// The chapter-in-volume rule covers pairs whose A is the chapter: a
/// chapter scored as B, against a volume of fewer slots, sets no bar and
/// fails no line, however high its C.
#[test]
fn a_chapter_on_the_b_side_is_outside_the_chapter_in_volume_rule() {
    let m = bar_series();
    let not_in = c_of_hundred(&m, "s/c001.cbz", "s/v02.cbz", 46);
    let b_side = scored_row(&m, "s/v02.cbz", "s/c002.cbz", 100, 90, 90);
    assert_eq!(b_side.label, "ChapterNotIn");
    let frozen = derived(&m, &[not_in.clone(), b_side], "[]").unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(frozen.chapter_in_volume, Some(not_in.c + GAP));

    let m = judged_series();
    let rows = with_own_volumes(
        &m,
        &[pair_at(&m, C041, V05, 0.8), pair_at(&m, V06, C041, 0.9)],
    );
    let judged = in_volume_judged(&m, &rows, &[]);
    assert_eq!((judged.outcome, judged.failures), (Outcome::Passes, vec![]));
}

/// Line 4 reads a chapter's best pair, and whether it reaches the bar, from
/// the pairs the chapter-in-volume rule covers, those whose A is the
/// chapter. The range ch001-002, scored as B against v02 at C 0.9, lists its
/// pair against v01 under the bar; ch003-004, scored as B alone, lists none.
#[test]
fn line_four_reads_only_pairs_with_the_chapter_as_a() {
    let (first, second) = ("s/fan/ch001-002.cbz", "s/fan/ch003-004.cbz");
    let chapter = |path: &str, volume| Member {
        in_volume: Some(volume),
        ..at_path("s", Kind::Chapter, path, Split::Dev)
    };
    let m = Manifest {
        members: vec![
            at_path("s", Kind::Volume, "s/v01.cbz", Split::Dev),
            at_path("s", Kind::Volume, "s/v02.cbz", Split::Dev),
            chapter(first, 1),
            chapter(second, 2),
        ],
        adjudications: Vec::new(),
    };
    // A 60-slot volume against a 100-slot range, as `run::score` orders it.
    let as_b = |volume: &str, range: &str, c: f64| PairRow {
        a_slots: 60,
        b_slots: 100,
        ..pair_at(&m, volume, range, c)
    };
    let rows = [
        pair_at(&m, first, "s/v01.cbz", 0.3),
        as_b("s/v02.cbz", first, 0.9),
        as_b("s/v01.cbz", second, 0.7),
        as_b("s/v02.cbz", second, 0.9),
    ];
    assert!(0.9 >= bar() && 0.7 >= bar() && 0.3 < bar());
    let none = report_tables(&[], &[]);
    let report = report_text(STAMP, &m, report_tables(&rows, &[]), none, &bars(), &[])
        .unwrap_or_else(|why| panic!("{why}"));
    let listed = |range: &str| {
        (report.lines())
            .find(|l| l.starts_with(&format!("dev {range}: range;")))
            .unwrap_or_else(|| panic!("no line 4 line for {range} in\n{report}"))
    };
    let best = format!("best {first} and s/v01.cbz, C 0.300000, under the bar;");
    assert!(listed(first).contains(&best), "{}", listed(first));
    let nothing = "no pair against a volume with the chapter as A;";
    assert!(listed(second).contains(nothing), "{}", listed(second));
}

/// The freeze waits on every pair the next dev round would show: a labelled
/// negative at or above `SHOWN_NEGATIVE` sets a bar `derive` allows, but
/// the owner may yet relabel it. Answered, the bars freeze as `derive`
/// gives them.
#[test]
fn the_freeze_refuses_while_a_dev_pair_awaits_the_owner() {
    let dir = TempDir::new("chapter-freeze");
    let dev = |kind, path: &str| at_path("s", kind, path, Split::Dev);
    let chapter = |path: &str, volume| Member {
        in_volume: Some(volume),
        ..dev(Kind::Chapter, path)
    };
    let m = Manifest {
        members: vec![
            dev(Kind::Volume, "s/v01.cbz"),
            dev(Kind::Volume, "s/v02.cbz"),
            chapter("s/c001.cbz", 1),
            chapter("s/c002.cbz", 2),
        ],
        adjudications: Vec::new(),
    };
    let shown = c_of_hundred(&m, "s/c001.cbz", "s/v02.cbz", 56);
    assert!(shown.label == "ChapterNotIn" && shown.c >= SHOWN_NEGATIVE);
    let rows = [
        c_of_hundred(&m, "s/c001.cbz", "s/v01.cbz", 99),
        shown.clone(),
        c_of_hundred(&m, "s/c002.cbz", "s/v01.cbz", 20),
        c_of_hundred(&m, "s/c002.cbz", "s/v02.cbz", 95),
    ];
    let ev = dir.path().join("ev");
    let scores = scores_text(STAMP, &rows);
    std::fs::create_dir_all(ev.join("dev")).expect("the dev directory");
    std::fs::write(ev.join("dev/scores.tsv"), &scores).expect("the dev scores");
    std::fs::write(ev.join("dev/lookup.tsv"), lookup_text(STAMP, &[])).expect("the lookups");
    let derived = derive(&m, &scores, "[]").unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(derived.chapter_in_volume, Some(shown.c + GAP));
    let why = freeze(&ev, &m, "[]").expect_err("a dev pair awaits the owner");
    assert!(why.contains("s/c001.cbz and s/v02.cbz"), "{why}");

    let answered = verdicts_json(&[("s/c001.cbz", "s/v02.cbz", false)]);
    let text = freeze(&ev, &m, &answered).unwrap_or_else(|why| panic!("{why}"));
    let frozen = derive(&m, &scores, &answered).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(text, frozen.text());
    assert_eq!(frozen.chapter_in_volume, Some(shown.c + GAP));
}

/// A dev cell that fills its column, or a label that fills its own, stays
/// apart from the next cell.
#[test]
fn a_full_cell_never_runs_into_the_next() {
    let mut out = String::new();
    let full = "passes after 10 relabels";
    side_cells(
        &mut out,
        "outcome",
        [Some(full.to_owned()), Some("passes".to_owned())],
    );
    assert_eq!(cells(&out, "outcome"), [full, "passes"]);
    let label = "l".repeat(56);
    side_cells(&mut out, &label, [Some("1".to_owned()), None]);
    assert!(out.contains(&format!("{label}  1")), "{out}");
}

/// `w`'s held-out run as if its report had failed once the scores were
/// written: both splits' tables in a new evidence directory, and no report.
/// Dev `s/c001` meets held-out v01 at C 0.6, a labelled negative the
/// owner is shown.
fn scored_held_out(w: &HeldOutWorld, name: &str) -> PathBuf {
    let ev = w.evidence(name);
    let rows = [
        c_of_hundred(&w.m, "s/c001.cbz", "h/v01.cbz", 60),
        c_of_hundred(&w.m, "h/c001", "h/v01.cbz", 30),
    ];
    std::fs::create_dir_all(ev.join("held-out")).expect("the held-out directory");
    for (file, text) in [
        ("dev/lookup.tsv", lookup_text(STAMP, &[])),
        ("held-out/scores.tsv", scores_text(STAMP, &rows)),
        ("held-out/lookup.tsv", lookup_text(STAMP, &[])),
    ] {
        std::fs::write(ev.join(file), text).expect("a table");
    }
    ev
}

/// A rejudge writes `report-first.txt` where the held-out run left none and
/// no held-out verdict exists, and leaves one already there; and it refuses
/// an uncommitted checkout, as the held-out sheets do.
#[test]
fn a_rejudge_writes_a_missing_first_report_and_refuses_a_dirty_checkout() {
    let w = HeldOutWorld::new("chapter-rejudge");
    let clean = w.facts(Some(""));
    let read = |ev: &Path, file: &str| std::fs::read_to_string(ev.join("held-out").join(file)).ok();
    let first = scored_held_out(&w, "first");
    let report = rejudge(&first, &w.m, &checkout(Some(&w.bars), "[]", &clean), STAMP)
        .unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(read(&first, "report-first.txt").as_ref(), Some(&report));
    assert_eq!(read(&first, "report.txt"), Some(report));

    let kept = scored_held_out(&w, "kept");
    std::fs::write(kept.join("held-out/report-first.txt"), "the run's").expect("a first report");
    rejudge(&kept, &w.m, &checkout(Some(&w.bars), "[]", &clean), STAMP)
        .unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(
        read(&kept, "report-first.txt").as_deref(),
        Some("the run's")
    );

    let ruled = verdicts_json(&[("s/c001.cbz", "h/v01.cbz", false)]);
    let later = scored_held_out(&w, "ruled");
    let report = rejudge(
        &later,
        &w.m,
        &checkout(Some(&w.bars), &ruled, &clean),
        STAMP,
    )
    .unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(read(&later, "report-first.txt"), None);
    assert_eq!(read(&later, "report.txt"), Some(report));

    let dirty = GitFacts {
        status: Some(" M crates/taiyaku-cli/src/main.rs\n".to_owned()),
        ..clean.clone()
    };
    let c = checkout(Some(&w.bars), "[]", &dirty);
    let why = rejudge(&first, &w.m, &c, STAMP).expect_err("a dirty checkout");
    assert!(why.contains("uncommitted"), "{why}");
    let why = held_out_sheets(&w.library, &first, &w.m, &c, STAMP).expect_err("a dirty checkout");
    assert!(why.contains("uncommitted"), "{why}");
}

/// A held-out archive that cannot be listed stops the run in the preflight,
/// before any print, naming its member.
#[test]
fn the_held_out_run_refuses_an_archive_it_cannot_list() {
    let w = HeldOutWorld::new("chapter-preflight-list");
    let facts = w.facts(Some(""));
    let c = checkout(Some(&w.bars), "[]", &facts);
    let lines = w.preflight(&w.ev, &c).unwrap_or_else(|why| panic!("{why}"));
    assert!(
        lines.contains(&"held-out archives listed: 3".to_owned()),
        "{lines:?}"
    );
    std::fs::write(w.library.join("h/c001/part2.cbz"), "not an archive").expect("a broken archive");
    let why = w
        .preflight(&w.ev, &c)
        .expect_err("an archive that cannot be listed");
    assert!(why.contains("h/c001") && !why.contains("h/v01"), "{why}");
    assert!(!w.ev.join("fp-cache").exists(), "a page was printed");
}

/// The dev run fingerprints and indexes dev members alone: over a library
/// holding held-out archives it leaves no held-out entry in the cache, and
/// names no held-out member in its rows or its lookup.
#[test]
fn the_dev_run_prints_no_held_out_member() {
    let w = HeldOutWorld::new("chapter-dev-split");
    let ev = w.evidence("dev-run");
    let mut log = Log::create(&ev.join("logs/score.log"), STAMP);
    let (rows, lookups) =
        score(&w.library, &ev, &w.m, Split::Dev, &mut log).unwrap_or_else(|why| panic!("{why}"));
    assert!(ev.join("fp-cache").is_dir(), "the dev members' prints");
    assert_eq!(
        cached_held_out(&ev.join("fp-cache"), &w.library, &w.m),
        Ok(Vec::new())
    );
    let dev = |path: &str| w.m.members[at(&w.m, path)].split == Split::Dev;
    assert!(!rows.is_empty() && rows.iter().all(|r| dev(&r.a) && dev(&r.b)));
    let named = |l: &LookupLine| dev(&l.member) && l.ranked.iter().all(|p| dev(p));
    assert!(!lookups.is_empty() && lookups.iter().all(named));
    let log = std::fs::read_to_string(ev.join("logs/score.log")).expect("the run's log");
    assert!(log.contains("held-out members printed: 0"), "{log}");
}

/// Approach B reads only pairs whose A is the chapter, the ones the
/// chapter-in-volume rule covers. A chapter with more slots than its volume
/// does not anchor there through a pair above the bar, and such a pair gives
/// it no step 4 score: c002, between anchors in v01 and v02, then goes by the
/// earlier volume, which holds it, though it scores higher against v02.
#[test]
fn a_pair_with_the_chapter_as_b_neither_anchors_nor_scores_it() {
    let fan = |n: u32| format!("s/fan/c{n:03}.cbz");
    let volumes = ["s/v01.cbz", "s/v02.cbz"];
    let m = placed_series(&volumes, &[(&fan(1), Some(1)), (&fan(2), Some(2))]);
    let b_side = pair_at(&m, "s/v02.cbz", &fan(2), 0.9);
    assert!(b_side.c >= bar() && b_side.b_slots > b_side.a_slots);
    let given = [pair_at(&m, &fan(1), "s/v01.cbz", 0.9), b_side];
    let (_, lines) = line_six_judged(&m, &with_own_volumes(&m, &given), &[]);
    let v02 = lines.iter().find(|l| l.volume == 2).expect("v02's line");
    assert_eq!(v02.last_anchor, None, "{lines:?}");

    let truth = [(1, 1), (2, 1), (3, 2)];
    let chapters: Vec<(String, Option<u32>)> =
        (truth.iter()).map(|&(n, v)| (fan(n), Some(v))).collect();
    let listed: Vec<(&str, Option<u32>)> =
        (chapters.iter()).map(|(p, v)| (p.as_str(), *v)).collect();
    let m = placed_series(&volumes, &listed);
    let b_side = pair_at(&m, "s/v02.cbz", &fan(2), 0.5);
    assert!(b_side.c < bar());
    let given = [
        pair_at(&m, &fan(1), "s/v01.cbz", 0.9),
        pair_at(&m, &fan(3), "s/v02.cbz", 0.9),
        pair_at(&m, &fan(2), "s/v01.cbz", 0.3),
        b_side,
    ];
    let (judged, lines) = line_six_judged(&m, &with_own_volumes(&m, &given), &[]);
    assert_eq!(judged.outcome, Outcome::Passes, "{lines:?}");
    let between: Vec<(u32, &[String])> = (lines.iter())
        .map(|l| (l.volume, l.between.as_slice()))
        .collect();
    assert_eq!(between, [(1, &[fan(2)][..]), (2, &[][..])]);
}

/// An informative hash, `seed` choosing its bits.
fn spread(seed: u64) -> PageHash {
    PageHash([
        seed.wrapping_mul(0x9E37_79B9_7F4A_7C15),
        seed.wrapping_mul(0xBF58_476D_1CE4_E5B9),
        seed.wrapping_mul(0x94D0_49BB_1331_11EB),
        seed.wrapping_mul(0xD6E8_FEB8_6659_FD93),
    ])
}

#[test]
fn a_chapter_asks_over_volume_files_alone() {
    let m = Manifest {
        members: vec![
            at_path("s", Kind::Chapter, "s/c001.cbz", Split::Dev),
            at_path("s", Kind::Chapter, "s/twin/c001.cbz", Split::Dev),
            at_path("s", Kind::Volume, "s/v01.cbz", Split::Dev),
        ],
        adjudications: Vec::new(),
    };
    let pages: Vec<PageHash> = (1..=4).map(spread).collect();
    let near: Vec<PageHash> = (pages.iter())
        .map(|h| PageHash([h.0[0] ^ 1, h.0[1], h.0[2], h.0[3]]))
        .collect();
    let slots = [Some(&pages[..]), Some(&pages[..]), Some(&near[..])];
    let every = kept_index(&slots, |_| true);
    let volumes = kept_index(&slots, |k| volume_kind(m.members[k].kind));
    assert_eq!(
        volume_leaders(&every, &m, 0, &pages),
        Vec::<usize>::new(),
        "over every member the twin takes each vote"
    );
    assert_eq!(volume_leaders(&volumes, &m, 0, &pages), [2]);
}

#[test]
fn the_settled_count_waits_for_both_splits() {
    let steady = [1; MOST_LEADERS];
    assert_eq!(settled(&[steady, steady]), 1);
    let dev = [2, 1, 0, 0, 0, 0, 0, 0, 0, 0];
    let held_out = [3, 3, 3, 1, 1, 1, 1, 1, 1, 1];
    assert_eq!(settled(&[dev, held_out]), 4);
    assert_eq!(settled(&[held_out, dev]), 4);
    let late = [5, 4, 3, 3, 3, 3, 3, 3, 3, 2];
    assert_eq!(settled(&[dev, late]), MOST_LEADERS);
}

#[test]
fn a_chapter_is_lost_only_where_a_volume_anchors_it_and_none_leads() {
    let asked =
        |anchors: Vec<(usize, Option<usize>)>, hit: Option<usize>, anchor: Option<usize>| Asked {
            chapter: 0,
            control_hit: false,
            first_hit: hit,
            anchors,
            first_anchor: anchor,
        };
    let unanchored = asked(Vec::new(), None, None);
    assert!(!unanchored.lost_at(1) && !unanchored.lost_at(MOST_LEADERS));
    let fourth = asked(vec![(2, Some(4))], Some(4), Some(4));
    assert!(fourth.lost_at(3) && !fourth.lost_at(4));
    assert!(!fourth.hit_at(3) && fourth.hit_at(4));
    let under_the_bar = asked(vec![(7, Some(5))], Some(2), Some(5));
    assert!(under_the_bar.hit_at(3) && under_the_bar.lost_at(3));
    assert!(!under_the_bar.lost_at(5));
    let unled = asked(vec![(2, None)], None, None);
    assert!(unled.lost_at(MOST_LEADERS) && !unled.hit_at(MOST_LEADERS));
}

#[test]
fn line_five_of_a_5a_report_reads_back_as_side_cells_wrote_it() {
    let mut text = "## line 4\n  x  y\n## line 5: the lookup\n".to_owned();
    side_cells(
        &mut text,
        "",
        ["dev", "held out"].map(|c| Some(c.to_owned())),
    );
    let row = |text: &mut String, label: &str, cells: [Option<&str>; 2]| {
        side_cells(text, label, cells.map(|c| c.map(str::to_owned)));
    };
    row(
        &mut text,
        "P2: a holding volume among a chapter's 3 leaders",
        [Some("838 of 884 (94.8%)"), Some("124 of 347 (35.7%)")],
    );
    row(
        &mut text,
        "  dandadan (disclosed)",
        [None, Some("32 of 45 (71.1%)")],
    );
    row(&mut text, "  bisque", [Some("109 of 109 (100.0%)"), None]);
    text.push_str("P2 against its 90%\n  later  5 of 6\n");
    let read = five_a_p2(&text).expect("line 5 reads");
    assert_eq!(read.len(), 3, "{read:?}");
    assert_eq!(read["every series"], [Some((838, 884)), Some((124, 347))]);
    assert_eq!(read["dandadan"], [None, Some((32, 45))]);
    assert_eq!(read["bisque"], [Some((109, 109)), None]);
}
