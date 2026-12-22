use std::collections::{BTreeMap, BTreeSet};
use std::panic::AssertUnwindSafe;
use std::path::{Path, PathBuf};

use taiyaku_core::{PageHash, Slot};
use taiyaku_library::pack_cut::{Cut, Piece, Whole};
use taiyaku_read::test_support::TempDir;
use taiyaku_read::volume_range_marked;
use taiyaku_serve::pack_match::Listing;
use taiyaku_serve::volume_match::Entry;

use super::{
    DEV_DIRS, HELD_OUT_DIR, Part, Predicted, RAW_DIR, Span, Truth, Verdict, committed_manifest,
    dev_listing, dev_packs, dev_prediction, dev_truth, find, held_out, held_out_packs,
    held_out_path, held_out_truths, library_path, open_store, paired, recorded_pack_rows,
    refuse_held_out, right_pieces, same_c, truth_of, unusable_file, write_new,
};

const RAW: &str = "/srv/library/Raw";
const VOLUMES: &str = "/srv/library/Volumes";
/// A held-out pack, as its root holds it.
const HELD_PACK: &str = "Kobayashi-san Chi no Meidoragon/DQRIM.TO_Kobayashi-san Maid Drago v10-11";
/// A dev pack, as its root holds it.
const DEV_PACK: &str =
    "Kaguya-sama wa Kokurasetai - Tensai-tachi no Ren'ai Zunosen/[Akasaka Aka] Kaguya-sama v05-08";

#[test]
fn a_held_out_path_is_refused_by_name() {
    let (raw, volumes) = (Path::new(RAW), Path::new(VOLUMES));
    assert!(held_out(raw, HELD_PACK), "under the raw root, relative");
    assert!(
        held_out(raw, &format!("{RAW}/{HELD_PACK}")),
        "under the raw root, absolute as a scan stores it"
    );
    assert!(
        !held_out(volumes, HELD_PACK),
        "the English volumes' directory"
    );
    assert!(!held_out(volumes, &format!("{VOLUMES}/{HELD_PACK}")));
    assert!(!held_out(raw, DEV_PACK), "a dev pack under the raw root");
    assert!(!held_out(raw, &format!("{RAW}/{DEV_PACK}")));
}

#[test]
fn a_held_out_member_under_a_root_above_raw_is_refused() {
    for library in [Path::new("/srv/library"), Path::new("/srv/manga-test")] {
        let top = library.display();
        assert!(
            held_out(library, &format!("{top}/Raw/{HELD_PACK}")),
            "the held-out directory below a root named {top}"
        );
        assert!(held_out(library, &format!("Raw/{HELD_PACK}")), "relative");
        assert!(!held_out(library, &format!("{top}/Volumes/{HELD_PACK}")));
        assert!(!held_out(library, &format!("{top}/Raw/{DEV_PACK}")));
    }
}

/// A root inside the held-out directory, or one of its packs, leaves nothing
/// of that directory in a member's path under it.
#[test]
fn a_held_out_member_of_a_root_inside_the_held_out_directory_is_refused() {
    let (_, pack) = HELD_PACK.split_once('/').expect("a directory and a pack");
    let inside = format!("{HELD_OUT_DIR}/{pack}");
    for (under, member) in [(HELD_OUT_DIR, pack), (inside.as_str(), "001.jpg")] {
        let root = PathBuf::from(format!("{RAW}/{under}"));
        assert!(held_out(&root, member), "relative");
        assert!(
            held_out(&root, &format!("{}/{member}", root.display())),
            "absolute as a scan stores it"
        );
        let english = PathBuf::from(format!("{VOLUMES}/{under}"));
        assert!(
            !held_out(&english, member),
            "the English volumes' directory"
        );
    }
}

#[test]
fn a_member_outside_its_root_is_held_out() {
    let volumes = Path::new(VOLUMES);
    assert!(
        held_out(volumes, &format!("{RAW}/{DEV_PACK}")),
        "a path its root does not hold says nothing of where it is, so it is refused"
    );
    assert!(!held_out(volumes, &format!("{VOLUMES}/{DEV_PACK}")));
}

#[test]
fn a_member_meets_a_recorded_row_by_its_root_name() {
    let raw = Path::new(RAW);
    let named = Some(format!("Raw/{DEV_PACK}"));
    assert_eq!(library_path(raw, &format!("{RAW}/{DEV_PACK}")), named);
    assert_eq!(library_path(raw, DEV_PACK), named);
    assert_eq!(
        library_path(raw, &format!("{VOLUMES}/{DEV_PACK}")),
        None,
        "an absolute path outside its root is under no name"
    );
}

/// `scores.tsv` as the print fix's dev run opens it.
fn scores_head(print: &str) -> String {
    format!(
        "# print_dev 2000-01-01T00:00:00Z HEAD 0000000\n# print {print}\n\
         line\tsource\ta\tb\ttruth\tkind\trecorded\tscore\t\
         recorded_a_slots\trecorded_b_slots\ta_slots\tb_slots\n"
    )
}

fn row(line: &str, a: &str, b: &str, score: &str) -> String {
    format!("{line}\tPr1Dev\t{a}\t{b}\tsame\tpack\t0.5\t{score}\t300\t60\t300\t60\n")
}

#[test]
fn a_held_out_row_is_left_out_before_its_score_is_read() {
    let dev = (
        format!("Raw/{DEV_PACK}"),
        "Volumes/Kaguya/v05.cbz".to_owned(),
    );
    let held = format!("Raw/{HELD_PACK}");
    let rows = [
        row("pack", &dev.0, &dev.1, "0.8125"),
        row("pack", &held, "Volumes/Kobayashi/v10.cbz", "not a number"),
        row("volume", "Volumes/a.cbz", "Volumes/b.cbz", "0.25"),
    ]
    .concat();
    let text = scores_head("c2") + &rows;
    assert_eq!(
        recorded_pack_rows(&text),
        Ok((vec![(dev.0.clone(), dev.1.clone(), 0.8125)], 1)),
        "the dev pack row back, the held-out one counted, the volume row not read"
    );
    let as_b = scores_head("c2") + &row("pack", "Volumes/Kobayashi/v10.cbz", &held, "not a number");
    assert_eq!(
        recorded_pack_rows(&as_b),
        Ok((Vec::new(), 1)),
        "held out as b"
    );
    for print in ["today", "b"] {
        assert!(
            recorded_pack_rows(&(scores_head(print) + &rows)).is_err(),
            "rows written under print {print} are refused"
        );
    }
}

#[test]
fn a_kept_rows_score_must_be_a_number() {
    let text = scores_head("c2") + &row("pack", &format!("Raw/{DEV_PACK}"), "Volumes/v.cbz", "x");
    let why = recorded_pack_rows(&text).expect_err("a dev row's score is read");
    assert!(why.starts_with("row 1:"), "{why}");
}

fn paths(rows: &[(&str, &str, String)]) -> Vec<(String, PathBuf, String)> {
    (rows.iter())
        .map(|(digest, root, path)| ((*digest).to_owned(), PathBuf::from(root), path.clone()))
        .collect()
}

#[test]
fn a_store_holding_a_held_out_member_is_refused() {
    let dev = [
        ("d-dev", RAW, format!("{RAW}/{DEV_PACK}")),
        ("d-english", VOLUMES, format!("{VOLUMES}/{HELD_PACK}")),
    ];
    assert_eq!(refuse_held_out(&paths(&dev)), Ok(()));
    let mut held = dev.to_vec();
    held.push(("d-held-1", RAW, format!("{RAW}/{HELD_PACK}")));
    held.push(("d-held-2", RAW, format!("{RAW}/{HELD_PACK}/02.cbz")));
    let why = refuse_held_out(&paths(&held)).expect_err("two held-out members refuse the store");
    assert_eq!(why.split_whitespace().next(), Some("2"), "{why}");
    for named in ["d-held", "Kobayashi", "Raw/", "v10-11"] {
        assert!(
            !why.contains(named),
            "it names only a count, not {named:?}: {why}"
        );
    }
}

/// A store holding only what `store_paths` reads, so a listing that read
/// on past the refusal fails on the tables `participants` needs instead.
fn store_of(dir: &Path, members: &[(&str, &str, String)]) -> PathBuf {
    let file = dir.join("library.db");
    let conn = rusqlite::Connection::open(&file).expect("a store");
    conn.execute_batch(
        "CREATE TABLE root (id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE);
         CREATE TABLE member (id INTEGER PRIMARY KEY, path TEXT NOT NULL, sha256 TEXT NOT NULL);
         CREATE TABLE member_root (member_id INTEGER NOT NULL, root_id INTEGER NOT NULL);",
    )
    .expect("the tables");
    for (id, (digest, root, path)) in (1_i64..).zip(members) {
        conn.execute("INSERT OR IGNORE INTO root (path) VALUES (?1)", [root])
            .expect("a root");
        conn.execute(
            "INSERT INTO member (id, path, sha256) VALUES (?1, ?2, ?3)",
            rusqlite::params![id, path, digest],
        )
        .expect("a member");
        conn.execute(
            "INSERT INTO member_root (member_id, root_id)
             SELECT ?1, id FROM root WHERE path = ?2",
            rusqlite::params![id, root],
        )
        .expect("its root");
    }
    file
}

#[test]
fn a_dev_listing_refuses_a_held_out_store_before_reading_a_print() {
    let dir = TempDir::new("pack-held-store");
    let file = store_of(
        &dir,
        &[
            ("d-dev", RAW, format!("{RAW}/{DEV_PACK}")),
            ("d-held", RAW, format!("{RAW}/{HELD_PACK}")),
        ],
    );
    let conn = open_store(&file);
    let refused =
        std::panic::catch_unwind(AssertUnwindSafe(|| dev_listing(&conn))).expect_err("refused");
    let why = (refused.downcast_ref::<String>()).expect("a formatted panic");
    assert!(
        why.starts_with("1 "),
        "the held-out refusal, not a later read: {why}"
    );
}

#[test]
fn the_store_is_opened_read_only() {
    let dir = TempDir::new("pack-read-only");
    let file = store_of(&dir, &[("d-dev", RAW, format!("{RAW}/{DEV_PACK}"))]);
    let conn = open_store(&file);
    assert!(
        (conn.execute("DELETE FROM member", [])).is_err(),
        "a write is refused"
    );
}

#[test]
fn an_unusable_file_says_why() {
    let why = unusable_file("TAIYAKU_PACK_STORE", "library.db", true).expect("relative is refused");
    assert!(why.contains("TAIYAKU_PACK_STORE=library.db"), "{why}");
    assert!(unusable_file("TAIYAKU_PACK_RECORDED", "/nope", false).is_some());
    assert_eq!(unusable_file("TAIYAKU_PACK_STORE", "/abs", true), None);
}

/// A run asked for must never pass by skipping. It is asked in a process of
/// its own, since a variable set here would reach every test beside this one.
#[test]
fn a_run_whose_store_is_not_there_fails() {
    let exe = std::env::current_exe().expect("the test binary's own path");
    let run = std::process::Command::new(exe)
        .args(["--exact", "match_experiment::pack_test::pack_dev"])
        .env("TAIYAKU_PACK_STORE", "/nope/library.db")
        .env_remove("TAIYAKU_MATCH_EVIDENCE")
        .output()
        .expect("the test binary runs");
    let said = String::from_utf8_lossy(&run.stdout);
    assert!(!run.status.success(), "{said}");
    assert!(
        said.contains("TAIYAKU_PACK_STORE=/nope/library.db is not an absolute path"),
        "{said}"
    );
}

/// 5e-7 apart is half a step of the sixth place, where rounding no longer
/// agrees.
#[test]
fn two_cs_are_the_same_to_six_places() {
    assert!(same_c(0.812_500_4, 0.812_5));
    assert!(same_c(0.812_5, 0.812_500_4), "either way round");
    assert!(!same_c(0.812_501, 0.812_5));
    assert!(!same_c(5e-7, 0.0), "half a step apart");
    assert!(!same_c(f64::NAN, f64::NAN), "a NaN is the same as nothing");
}

/// The truth is edited by hand after its draft, so a second draft must not
/// take its place.
#[test]
fn a_draft_is_written_once() {
    let dir = TempDir::new("pack-draft");
    let file = dir.path().join("truth.json");
    write_new(&file, "the draft");
    let again = std::panic::catch_unwind(AssertUnwindSafe(|| write_new(&file, "another")));
    assert!(again.is_err(), "a second draft is refused");
    let left = std::fs::read_to_string(&file).expect("the draft");
    assert_eq!(left, "the draft");
}

/// A directory pack under `library` holding a page at each of `pages`.
fn directory_pack(library: &Path, pack: &str, pages: &[&str]) {
    for page in pages {
        let file = library.join(pack).join(page);
        std::fs::create_dir_all(file.parent().expect("a page's directory"))
            .expect("the page's directory");
        std::fs::write(&file, b"named, never decoded").expect("a page");
    }
}

/// Each part as (name, volume, first, pages).
fn parts_of(truth: &Truth) -> Vec<(&str, Option<f64>, u32, u32)> {
    (truth.parts.iter())
        .map(|part| (part.name.as_str(), part.volume, part.first, part.pages))
        .collect()
}

#[test]
fn a_packs_truth_groups_its_pages_by_subdirectory() {
    let library = TempDir::new("pack-truth");
    let pack = "Raw/Series/Series v01-02";
    let pages = [
        "第1巻/001.jpg",
        "第1巻/002.jpg",
        "第1巻/003.jpg",
        "第2巻/001.jpg",
        "第2巻/002.jpg",
    ];
    directory_pack(&library, pack, &pages);
    let truth = truth_of(&library, pack);
    assert_eq!(truth.path, pack);
    assert_eq!(truth.range, (1.0, 2.0), "the range from the pack's name");
    assert_eq!(truth.pages, 5);
    assert_eq!(
        parts_of(&truth),
        [("第1巻", Some(1.0), 0, 3), ("第2巻", Some(2.0), 3, 2)]
    );
}

#[test]
fn a_page_directly_under_the_pack_falls_in_a_part_with_no_name() {
    let library = TempDir::new("pack-truth-top");
    let pack = "Raw/Series/Series v01-02";
    let pages = ["000.jpg", "001.jpg", "おまけ/001.jpg", "第2巻/001.jpg"];
    directory_pack(&library, pack, &pages);
    assert_eq!(
        parts_of(&truth_of(&library, pack)),
        [
            ("", None, 0, 2),
            ("おまけ", None, 2, 1),
            ("第2巻", Some(2.0), 3, 1)
        ],
        "the pages under the pack in one part, a name with no marker reading no volume"
    );
}

#[test]
fn the_held_out_draft_chooses_the_seven_held_out_packs() {
    let packs = held_out_packs(&committed_manifest());
    assert_eq!(packs.len(), 7, "the held-out packs, counted and not named");
    let once: BTreeSet<&String> = packs.iter().collect();
    assert!(once.len() == 7, "one is chosen twice");
    assert!(
        packs.iter().all(held_out_path),
        "one lies outside the held-out directory"
    );
    // The scan reads a file's range by this function too, and a pack it read
    // as a single volume could not be put right once the code is frozen.
    let ranged = (packs.iter())
        .filter_map(|pack| pack.rsplit('/').next())
        .filter(|name| volume_range_marked(name).is_some())
        .count();
    assert_eq!(ranged, 7, "the names that read a range");
}

#[test]
fn a_held_out_draft_that_fails_names_no_pack() {
    let library = TempDir::new("pack-held-draft");
    let seven = |pack: &str| vec![format!("{RAW_DIR}/{pack}"); 7];
    let listed = format!("{HELD_OUT_DIR}/Listed v01-02");
    directory_pack(&library, &seven(&listed)[0], &["第1巻/001.jpg"]);
    let truths = held_out_truths(&library, &seven(&listed)).expect("seven packs that read");
    assert_eq!(truths.len(), 7);

    let apart = format!("{HELD_OUT_DIR}/Apart v01-02");
    let pages = ["1/1.jpg", "01/2.jpg", "1/3.jpg"];
    directory_pack(&library, &seven(&apart)[0], &pages);
    let rangeless = format!("{HELD_OUT_DIR}/Rangeless");
    for (packs, says) in [
        (seven(&listed)[..6].to_vec(), "6 held-out packs"),
        (Vec::new(), "0 held-out packs"),
        (seven(HELD_PACK), "its pages do not list"),
        (seven(&rangeless), "its name reads no range"),
        (seven(&apart), "pages are not together"),
    ] {
        let why = held_out_truths(&library, &packs).expect_err(says);
        assert!(why.contains(says), "the cause, {says:?}: {why}");
        let root = library.display().to_string();
        for named in [
            HELD_OUT_DIR,
            "Kobayashi",
            "Raw",
            "Listed",
            "Apart",
            "Rangeless",
            "v01-02",
            "v10-11",
            ".jpg",
            &root,
        ] {
            assert!(!why.contains(named), "{says:?} names {named:?}: {why}");
        }
    }
}

/// The dev packs' truth, once its file says how it was made.
fn dev_truths() -> Vec<Truth> {
    let file = dev_truth();
    assert!(
        file.stamp.starts_with("# draft_pack_truth "),
        "{}",
        file.stamp
    );
    assert!(!file.note.is_empty(), "the truth says how it was made");
    file.packs
}

/// `paths` are the 29 dev packs once each: 24 under Kaguya's directory and
/// 5 under Oshi no Ko's, none held out, the manifest's dev packs by directory.
fn assert_the_dev_packs(paths: &[&str]) {
    let once: BTreeSet<&str> = paths.iter().copied().collect();
    assert_eq!(once.len(), paths.len(), "a pack named twice");
    assert_eq!(paths.len(), 29);
    let under = |dir: &str| {
        let parent = Path::new(RAW_DIR).join(dir);
        (paths.iter())
            .filter(|path| Path::new(path).parent() == Some(parent.as_path()))
            .count()
    };
    assert_eq!(under(DEV_DIRS[0]), 24, "under Kaguya's directory");
    assert_eq!(under(DEV_DIRS[1]), 5, "under Oshi no Ko's directory");
    let held = paths.iter().filter(|path| held_out_path(path)).count();
    assert_eq!(held, 0, "{held} paths under {RAW_DIR}/{HELD_OUT_DIR}");
    let manifest = dev_packs(&committed_manifest());
    assert_eq!(
        once,
        manifest.iter().map(String::as_str).collect(),
        "the manifest's dev packs"
    );
}

#[test]
fn the_dev_truth_lists_every_dev_pack_once() {
    let truths = dev_truths();
    let paths: Vec<&str> = truths.iter().map(|truth| truth.path.as_str()).collect();
    assert_the_dev_packs(&paths);
    for truth in &truths {
        let mut next = 0;
        for part in &truth.parts {
            assert_eq!(
                part.first, next,
                "{}: {} opens after the part before",
                truth.path, part.name
            );
            assert!(
                part.pages > 0,
                "{}: {} holds no page",
                truth.path,
                part.name
            );
            assert!(
                part.volume.is_some(),
                "{}: {} has no volume, read or filled by hand",
                truth.path,
                part.name
            );
            next += part.pages;
        }
        assert_eq!(
            next, truth.pages,
            "{}: its parts hold its pages",
            truth.path
        );
    }
}

#[test]
fn the_dev_prediction_names_each_dev_pack_once() {
    let file = dev_prediction();
    assert!(
        !file.note.is_empty(),
        "the prediction says how it was written"
    );
    let paths: Vec<&str> = file.packs.iter().map(|p| p.path.as_str()).collect();
    assert_the_dev_packs(&paths);
    let truths: BTreeMap<String, Truth> = (dev_truths().into_iter())
        .map(|truth| (truth.path.clone(), truth))
        .collect();
    for predicted in &file.packs {
        let path = &predicted.path;
        assert!(!predicted.why.is_empty(), "{path}: no why");
        let truth = &truths[path];
        match predicted.outcome.as_str() {
            "whole" => assert!(
                predicted.pieces.is_empty(),
                "{path}: a whole pack has no pieces"
            ),
            "cut" => {
                let pieces = &predicted.pieces;
                assert!(pieces.len() >= 2, "{path}: a cut gives two pieces or more");
                assert_eq!(pieces[0].1, 0, "{path}: the first piece opens the pack");
                for pair in pieces.windows(2) {
                    assert_eq!(pair[0].2 + 1, pair[1].1, "{path}: piece {pair:?}");
                }
                for piece @ &(_, first, last) in pieces {
                    assert!(first <= last, "{path}: {piece:?} ends before it opens");
                }
                assert_eq!(
                    pieces[pieces.len() - 1].2 + 1,
                    truth.pages,
                    "{path}: the last piece"
                );
                let (low, high) = truth.range;
                for (volume, ..) in pieces {
                    assert!(
                        volume.fract() == 0.0 && (low..=high).contains(volume),
                        "{path}: a piece of {volume}, outside its range's numbers"
                    );
                }
                let mut number = low.ceil();
                while number <= high {
                    assert!(
                        pieces.iter().any(|(v, ..)| v.total_cmp(&number).is_eq()),
                        "{path}: no piece of {number}, which its range numbers"
                    );
                    number += 1.0;
                }
            }
            other => panic!("{path}: outcome {other:?} is neither cut nor whole"),
        }
    }
}

/// A pack predicted cut is cut at its truth's parts. Three subdirectories hold
/// one volume twice and their parts are split by hand, so a truth drafted
/// again without the splits has fewer parts than its prediction has pieces.
#[test]
fn a_dev_pack_predicted_cut_is_cut_at_each_part_of_its_truth() {
    let truths: BTreeMap<String, Truth> = (dev_truths().into_iter())
        .map(|truth| (truth.path.clone(), truth))
        .collect();
    let cuts: Vec<Predicted> = (dev_prediction().packs.into_iter())
        .filter(|predicted| predicted.outcome == "cut")
        .collect();
    assert_eq!(cuts.len(), 28, "the packs predicted cut");
    for predicted in &cuts {
        let parts: Vec<(f64, u32, u32)> = (truths[&predicted.path].parts.iter())
            .map(|part| {
                let volume = part.volume.expect("filled in by hand where none reads");
                (volume, part.first, part.first + part.pages - 1)
            })
            .collect();
        assert_eq!(predicted.pieces, parts, "{}", predicted.path);
    }
}

/// A pack's truth of parts (volume, pages), one after the other.
pub(super) fn truth(parts: &[(f64, u32)]) -> Truth {
    let mut first = 0;
    let parts: Vec<Part> = (parts.iter())
        .map(|&(volume, pages)| {
            let part = Part {
                name: format!("v{volume} from {first}"),
                volume: Some(volume),
                first,
                pages,
            };
            first += pages;
            part
        })
        .collect();
    Truth {
        path: "Raw/Series/Series v01-09".to_owned(),
        range: (1.0, 9.0),
        pages: first,
        parts,
    }
}

/// A cut of a pack of `pages` pages into pieces (volume, first), each up to
/// the next.
pub(super) fn cut_at(pages: u32, pieces: &[(f64, u32)]) -> Cut {
    let ends = (pieces.iter().skip(1).map(|&(_, first)| first)).chain([pages]);
    Cut::Pieces(
        (pieces.iter().zip(ends))
            .map(|(&(volume, first), end)| Piece {
                volume,
                first,
                pages: end - first,
                partners: vec![format!("v{volume}")],
                c: 1.0,
            })
            .collect(),
    )
}

#[test]
fn a_piece_within_the_tolerance_of_its_part_is_right() {
    let truth = truth(&[(1.0, 200), (2.0, 200), (3.0, 200)]);
    let cut = cut_at(600, &[(1.0, 0), (2.0, 203), (3.0, 397)]);
    assert_eq!(
        right_pieces(&truth, &cut, 3),
        [Verdict::Right; 3],
        "three pages late and three early, at a tolerance of three"
    );
    assert_eq!(
        right_pieces(&truth, &cut, 2),
        [
            Verdict::Right,
            Verdict::PastTolerance { by: 3 },
            Verdict::PastTolerance { by: 3 }
        ]
    );
}

#[test]
fn a_piece_of_another_volume_is_wrong() {
    let truth = truth(&[(1.0, 200), (2.0, 200)]);
    let cut = cut_at(400, &[(1.0, 0), (3.0, 200)]);
    assert_eq!(
        right_pieces(&truth, &cut, 400),
        [Verdict::Right, Verdict::WrongVolume],
        "whatever the tolerance"
    );
}

#[test]
fn a_piece_sharing_no_page_with_its_volume_is_wrong() {
    let truth = truth(&[(1.0, 200), (2.0, 200)]);
    let cut = cut_at(400, &[(2.0, 0), (1.0, 200)]);
    assert_eq!(
        right_pieces(&truth, &cut, 400),
        [Verdict::WrongVolume; 2],
        "each volume's piece lies over the other's pages"
    );
}

#[test]
fn a_volume_printed_twice_pairs_a_piece_with_each_copy() {
    let truth = truth(&[(7.0, 200), (8.0, 200), (8.0, 210)]);
    let cut = cut_at(610, &[(7.0, 0), (8.0, 201), (8.0, 402)]);
    assert_eq!(right_pieces(&truth, &cut, 2), [Verdict::Right; 3]);
    let thrice = cut_at(610, &[(7.0, 0), (8.0, 201), (8.0, 402), (8.0, 590)]);
    assert_eq!(
        right_pieces(&truth, &thrice, 2),
        [
            Verdict::Right,
            Verdict::Right,
            Verdict::Right,
            Verdict::WrongVolume
        ],
        "a third piece of a volume printed twice has no copy left"
    );
}

#[test]
fn a_second_copys_piece_is_right_where_the_first_copy_has_none() {
    let truth = truth(&[(7.0, 200), (8.0, 200), (8.0, 210)]);
    let cut = cut_at(610, &[(7.0, 0), (8.0, 401)]);
    assert_eq!(
        right_pieces(&truth, &cut, 1),
        [Verdict::Right; 2],
        "the piece of 8 pairs with the copy it holds, not the first"
    );
}

#[test]
fn a_piece_over_two_copies_pairs_with_the_one_it_shares_most_with() {
    let of = |first, pages| Span {
        volume: Some(8.0),
        first,
        pages,
    };
    let copies = [of(0, 200), of(200, 200)];
    assert_eq!(paired(&[of(120, 280)], &copies), [Some(1)]);
    assert_eq!(
        paired(&[of(100, 200)], &copies),
        [Some(0)],
        "a hundred pages of each: the earlier"
    );
    assert_eq!(
        paired(&[of(0, 120), of(120, 280)], &copies),
        [Some(0), Some(1)]
    );
}

/// The first piece opens the pack, and pairs with the part it shares most
/// pages with, v1's own, which opens ten pages in.
#[test]
fn a_leading_extras_part_of_a_volumes_number_fails_its_piece() {
    let truth = truth(&[(1.0, 10), (1.0, 200), (2.0, 200)]);
    let cut = cut_at(410, &[(1.0, 0), (2.0, 210)]);
    assert_eq!(
        right_pieces(&truth, &cut, 3),
        [Verdict::PastTolerance { by: 10 }, Verdict::Right]
    );
}

#[test]
fn a_pack_kept_whole_has_no_piece_to_judge() {
    let whole = Cut::Whole(Whole::NoStretch {
        volume: 2.0,
        best_c: None,
    });
    assert_eq!(right_pieces(&truth(&[(1.0, 200)]), &whole, 0), []);
}

/// `n` hashes fixed by `seed`, by xorshift, so two seeds share no page.
pub(super) fn hashes(seed: u64, n: usize) -> Vec<PageHash> {
    let mut state = seed;
    let mut next = move || {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        state
    };
    (0..n)
        .map(|_| PageHash([next(), next(), next(), next()]))
        .collect()
}

/// A listing of files (key, volume, last volume, slots), all of one library
/// and each slot a page.
fn listing_of(files: &[(&str, f64, Option<f64>, Vec<PageHash>)]) -> Listing {
    let mut listing = Listing {
        entries: Vec::new(),
        tables: Vec::new(),
        pages: Vec::new(),
    };
    for (key, volume, volume_end, slots) in files {
        let pages = u32::try_from(slots.len()).expect("a fixture's pages fit u32");
        listing
            .tables
            .push((0..pages).map(|page| Slot { page, half: None }).collect());
        listing.pages.push(pages);
        listing.entries.push(Entry {
            key: (*key).to_owned(),
            slots: slots.clone(),
            libraries: BTreeSet::from([1]),
            series: None,
            volume: Some(*volume),
            volume_end: *volume_end,
        });
    }
    listing
}

/// Two pages of the pack's own, v5, three more, v6: the pieces open at v5's
/// and v6's first pages but for the first, which opens the pack.
#[test]
fn the_finder_cuts_a_listed_pack_at_its_volumes_stretches() {
    let (v5, v6) = (hashes(1, 40), hashes(2, 40));
    let pack = [hashes(3, 2), v5.clone(), hashes(4, 3), v6.clone()].concat();
    let listing = listing_of(&[
        ("v6", 6.0, None, v6),
        ("pack", 5.0, Some(6.0), pack),
        ("v5", 5.0, None, v5),
    ]);

    let (found, cut) = find(&listing, 1);

    let mut spans: Vec<(f64, &str, u32, u32)> = (found.iter())
        .map(|s| (s.volume, s.partner.as_str(), s.first, s.last))
        .collect();
    spans.sort_by_key(|&(.., first, _)| first);
    assert_eq!(spans, [(5.0, "v5", 2, 41), (6.0, "v6", 45, 84)]);
    let Cut::Pieces(pieces) = cut else {
        panic!("the pack is cut: {cut:?}");
    };
    assert_eq!(
        (pieces.iter())
            .map(|piece| (piece.volume, piece.first, piece.pages))
            .collect::<Vec<_>>(),
        [(5.0, 0, 45), (6.0, 45, 40)]
    );
}
