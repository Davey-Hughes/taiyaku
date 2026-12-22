use std::collections::{BTreeMap, HashMap};
use std::io::Read as _;
use std::path::{Path, PathBuf};

use taiyaku_core::PageHash;
use taiyaku_read::test_support::{TempDir, cbz_pages, jpeg_page, strip_fixture_cbz};

use crate::cache::member_pages_as;
use crate::fingerprint::variant::Variant;

use super::super::Rng;
use super::super::chapter_test::members::manifest as five_a_committed;
use super::super::chapter_test::run::{
    PairRow as ChapterRow, copy_cell, read_verdicts, scores_text as chapter_scores,
};
use super::super::features::{containment_score, volume_score};
use super::super::lookup::Print;
use super::super::manifest::{Adjudication, Kind, Manifest, Member, Split, label, split_of};
use super::super::rule::{self, MIN_CHAPTER_SLOTS, label_name};
use super::super::score::scores_tsv;
use super::super::volume_test::members::{PairClass, TestMember, to_manifest};
use super::super::volume_test::run::GitFacts;
use super::super::volume_test::run::{PairRow, scores_text};
use super::choose::{
    Choice, LineResult, chapters_brought, choice, choose, highest_wrong, line_result,
};
use super::freeze::{FrozenLine, FrozenPrint, PredictedLine, Prediction, Share};
use super::held_out::{self, Checkout, HeldScored, preflight, report_text};
use super::held_out::{
    AKANE_BANASHI, DirRow, GOBLIN_SLAYER, HeldPair, INITIAL_D, INITIAL_D_OMNIBUS, JUJUTSU_KAISEN,
    JUJUTSU_KAISEN_0, KIMETSU_GAKUEN, KIMETSU_NO_YAIBA, KUSURIYA, MAOMAOS_NOTES, NewKind,
    NewMember, YEAR_ONE, ZELDA, ZELDA_LEGENDARY, chapters_in_page_names, draft, draft_from,
    held_pairs, name_digest, truth_by_names,
};
use super::lines::{
    GAP, Line, LinePair, Reader, Recorded, Source, family, five_a_pairs, o340_pairs,
    o767_not_in_five_a, o767_pairs, o767_readers, pr1_pairs, readers,
};
use super::rescore::{
    self, ReaderSlots, Rescored, Tables, control, control_txt, dev, read_scores, read_slots,
    rescore, slots_tsv,
};
use super::{StripRow, strip_rows, strips_tsv};

const RAW_V1: &str = "Raw/S/S v01.cbz";
const EN_V1: &str = "Volumes/S/S v01.cbz";
const EN_V2: &str = "Volumes/S/S v02.cbz";
const PACK: &str = "Volumes/S/S v01-03.cbz";
const CHAPTER: &str = "Chapters/S/S c001.cbz";
const OTHER_V1: &str = "Volumes/T/T v01.cbz";

fn held_members() -> Vec<NewMember> {
    let mut chapter = new_member(CHAPTER, AKANE_BANASHI, NewKind::Chapter, Some("001"));
    chapter.in_volume = Some(EN_V1.to_owned());
    vec![
        chapter,
        new_member(EN_V1, AKANE_BANASHI, NewKind::Volume, Some("01")),
        new_member(EN_V2, AKANE_BANASHI, NewKind::Volume, Some("02")),
    ]
}

fn held_freeze(members: &[NewMember]) -> (FrozenPrint, Prediction) {
    let mut frozen = FrozenPrint {
        print: "b".to_owned(),
        gap: 0.15,
        lines: BTreeMap::new(),
        dev_scores_sha256: BTreeMap::new(),
        members_sha256: name_digest(members),
    };
    let mut prediction = Prediction {
        print: frozen.print.clone(),
        lines: BTreeMap::new(),
    };
    for line in Line::ALL {
        frozen.lines.insert(
            line.name().to_owned(),
            FrozenLine {
                bar: 0.75,
                kept: false,
                highest_wrong: None,
            },
        );
        prediction.lines.insert(
            line.name().to_owned(),
            PredictedLine {
                wrong_at_bar: 0,
                shares: BTreeMap::new(),
                built_in: Vec::new(),
            },
        );
    }
    (frozen, prediction)
}

struct HeldRun {
    members: Vec<NewMember>,
    facts: [GitFacts; 2],
    bars: String,
    prediction: String,
}

impl HeldRun {
    fn new() -> Self {
        let members = held_members();
        let (bars, prediction) = held_freeze(&members);
        let bars = serde_json::to_string(&bars).unwrap();
        let prediction = serde_json::to_string(&prediction).unwrap();
        let facts = [&bars, &prediction].map(|text| GitFacts {
            committed: Some(text.clone()),
            touching: Some("abc123\n".to_owned()),
            commit: Some("abc123 0\n".to_owned()),
            status: Some(String::new()),
            later: Some(String::new()),
        });
        Self {
            members,
            facts,
            bars,
            prediction,
        }
    }

    fn preflight(&self, variant: Variant, out: &Path) -> Result<String, String> {
        preflight(
            &self.facts[0],
            &self.facts[1],
            (&self.bars, &self.prediction),
            variant,
            &self.members,
            out,
        )
    }

    fn checkout(&self) -> Checkout<'_> {
        Checkout {
            bars: &self.bars,
            prediction: &self.prediction,
            facts: [&self.facts[0], &self.facts[1]],
            members: &self.members,
        }
    }
}

#[test]
fn an_edited_frozen_file_is_refused() {
    let out = TempDir::new("held-edited");
    for i in 0..2 {
        let mut run = HeldRun::new();
        run.facts[i].committed.as_mut().unwrap().push('\n');
        let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
        let file = ["bars.json", "prediction.json"][i];
        assert!(why.contains(file) && why.contains("differs"), "{why}");
    }
}

#[test]
fn a_frozen_file_touched_twice_is_refused() {
    let out = TempDir::new("held-touch");
    for i in 0..2 {
        let mut run = HeldRun::new();
        run.facts[i].touching = Some("abc123\ndef456\n".to_owned());
        let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
        let file = ["bars.json", "prediction.json"][i];
        assert!(
            why.contains(file) && why.contains("2 commits touch"),
            "{why}"
        );
    }
}

#[test]
fn bars_and_prediction_from_different_commits_are_refused() {
    let out = TempDir::new("held-split-freeze");
    let mut run = HeldRun::new();
    run.facts[1].touching = Some("def456\n".to_owned());
    let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
    assert!(why.contains("same commit"), "{why}");
}

#[test]
fn code_after_the_freeze_is_refused_but_truth_and_verdicts_are_not() {
    let out = TempDir::new("held-later");
    let mut run = HeldRun::new();
    let later = run.facts[0].later.as_mut().unwrap();
    later.push_str("crates/taiyaku-cli/src/match_experiment/print_test/members.json\n");
    later.push_str("crates/taiyaku-cli/src/match_experiment/print_test/verdicts.json\n");
    run.members[0].in_volume = Some(EN_V2.to_owned());
    let stamp = run
        .preflight(Variant::InkFile, out.path())
        .expect("only truth and verdicts");
    assert!(
        stamp.contains("abc123") && stamp.contains("members_sha256"),
        "{stamp}"
    );
    run.facts[1].later = Some("crates/taiyaku-cli/src/cache.rs\n".to_owned());
    let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
    assert!(
        why.contains("src/cache.rs") && why.contains("since the freeze"),
        "{why}"
    );
}

#[test]
fn uncommitted_changes_are_refused() {
    let out = TempDir::new("held-dirty");
    let mut run = HeldRun::new();
    run.facts[0].status = Some(" M docs/status.md\n".to_owned());
    let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
    assert!(why.contains("uncommitted changes"), "{why}");
}

#[test]
fn another_variant_is_refused() {
    let out = TempDir::new("held-print");
    let why = HeldRun::new()
        .preflight(Variant::InkPage, out.path())
        .unwrap_err();
    assert!(
        why.contains("TAIYAKU_MATCH_PRINT") && why.contains("frozen"),
        "{why}"
    );
}

#[test]
fn a_changed_member_name_is_refused() {
    let out = TempDir::new("held-name");
    let mut run = HeldRun::new();
    run.members[2].path = "Volumes/S/Renamed v02.cbz".to_owned();
    let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
    assert!(why.contains("members_sha256"), "{why}");
}

#[test]
fn a_pair_waiting_for_its_truth_is_refused() {
    let out = TempDir::new("held-truth");
    let mut run = HeldRun::new();
    run.members[0].in_volume = None;
    let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
    for path in [CHAPTER, EN_V1, EN_V2] {
        assert!(
            why.contains(path) && why.contains("waiting for truth"),
            "{why}"
        );
    }
    let waiting = held_out::waiting(&run.members).unwrap();
    assert_eq!(
        waiting
            .iter()
            .map(|pair| pair.b.as_str())
            .collect::<Vec<_>>(),
        [EN_V1, EN_V2]
    );
}

#[test]
fn a_second_run_is_refused() {
    let out = TempDir::new("held-repeat");
    let run = HeldRun::new();
    for name in [
        "scores.tsv",
        "run.txt",
        "report-first.txt",
        "report.txt",
        "scores.sha256",
    ] {
        let file = out.join(name);
        std::fs::write(&file, "").unwrap();
        let why = run.preflight(Variant::InkFile, out.path()).unwrap_err();
        assert!(why.contains(name) && why.contains("once"), "{why}");
        std::fs::remove_file(file).unwrap();
    }
}

#[test]
fn a_used_held_out_cache_is_refused() {
    let out = TempDir::new("held-cache");
    std::fs::create_dir(out.join("fp-cache")).unwrap();
    std::fs::write(out.join("fp-cache/print.json"), "").unwrap();
    let why = HeldRun::new()
        .preflight(Variant::InkFile, out.path())
        .unwrap_err();
    assert!(
        why.contains("fp-cache") && why.contains("would not all be its own"),
        "{why}"
    );
}

fn held_score(line: Line, truth: bool, score: f64, slots: (u32, u32)) -> HeldScored {
    HeldScored {
        pair: HeldPair {
            line,
            a: "A.cbz".to_owned(),
            b: "B.cbz".to_owned(),
            truth: Some(truth),
            kind: "synthetic".to_owned(),
            built_in: (!truth).then_some("partner"),
        },
        score,
        a_slots: slots.0,
        b_slots: slots.1,
    }
}

fn held_verdict(a: &str, b: &str, same: bool) -> Adjudication {
    Adjudication {
        a: a.to_owned(),
        b: b.to_owned(),
        same,
        date: "2026-12-07".to_owned(),
        by: "fixture owner".to_owned(),
        note: "fixture pages".to_owned(),
    }
}

#[test]
fn a_wrong_pair_at_the_bar_fails_the_line_unless_the_owner_calls_it_the_same() {
    let (frozen, mut prediction) = held_freeze(&[]);
    let line = Line::Volume;
    prediction.lines.get_mut(line.name()).unwrap().built_in =
        vec!["partner".to_owned(), "neighbour".to_owned()];
    prediction
        .lines
        .get_mut(line.name())
        .unwrap()
        .shares
        .insert("synthetic".to_owned(), Share { at_bar: 1, of: 2 });
    let exact = held_score(line, false, 0.75, (8, 8));
    let mut other = held_score(line, true, 0.8, (8, 8));
    other.pair.a = "Other.cbz".to_owned();
    other.pair.kind = "unpredicted kind".to_owned();
    let rows = [exact, other];
    let (report, passes) = report_text(STAMP, &frozen, &prediction, &rows, &[]);
    assert!(!passes, "{report}");
    for expected in [
        "bar 0.75",
        "wrong at bar: A.cbz and B.cbz",
        "partner: highest 0.75",
        "neighbour: none",
        "synthetic: 0 of 0 (predicted 1 of 2)",
        "unpredicted kind: 1 of 1 (unpredicted)",
    ] {
        assert!(report.contains(expected), "{expected}: {report}");
    }
    let verdict = held_verdict("B.cbz", "A.cbz", true);
    let (report, passes) = report_text(STAMP, &frozen, &prediction, &rows, &[verdict]);
    assert!(passes, "{report}");
    assert!(
        report.contains("relabelled: A.cbz and B.cbz") && report.contains("fixture owner"),
        "{report}"
    );
    assert!(
        report.contains("synthetic: 1 of 1 (predicted 1 of 2)"),
        "{report}"
    );
    assert!(
        !report.contains("wrong at bar: A.cbz and B.cbz"),
        "{report}"
    );
}

#[test]
fn the_held_out_slot_gate_checks_the_chapter_or_both_copies_as_in_five_a() {
    let (frozen, prediction) = held_freeze(&[]);
    let long = MIN_CHAPTER_SLOTS;
    let short = long - 1;
    for (line, slots, judged) in [
        (Line::ChapterInVolume, (short, long), false),
        (Line::ChapterInVolume, (long, short), true),
        (Line::Copy, (short, long), false),
        (Line::Copy, (long, short), false),
        (Line::Copy, (long, long), true),
        (Line::Volume, (short, short), true),
        (Line::Pack, (short, short), true),
    ] {
        let row = held_score(line, false, 1.0, slots);
        let (report, passes) = report_text(STAMP, &frozen, &prediction, &[row], &[]);
        assert_eq!(passes, !judged, "{line:?} {slots:?}: {report}");
        assert_eq!(
            report.contains("outside slot gate: A.cbz and B.cbz"),
            !judged,
            "{report}"
        );
    }
}

#[test]
fn the_held_out_run_is_reserved_before_printing_and_only_once() {
    let scratch = TempDir::new("held-reservation");
    let run = HeldRun::new();
    let library = scratch.join("no-library");
    let out = scratch.join("out");
    let outcomes = std::thread::scope(|scope| {
        let attempt =
            || held_out::measure(&library, &out, &run.checkout(), Variant::InkFile, STAMP);
        let one = scope.spawn(attempt);
        let two = scope.spawn(attempt);
        [
            one.join().unwrap().unwrap_err(),
            two.join().unwrap().unwrap_err(),
        ]
    });
    assert_eq!(
        outcomes.iter().filter(|why| why.contains(CHAPTER)).count(),
        1,
        "{outcomes:?}"
    );
    assert_eq!(
        outcomes.iter().filter(|why| why.contains("once")).count(),
        1,
        "{outcomes:?}"
    );
    assert!(out.join("run.txt").is_file() && !out.join("scores.tsv").exists());
    let why = run.preflight(Variant::InkFile, &out).unwrap_err();
    assert!(why.contains("run.txt") && why.contains("once"), "{why}");
}

#[test]
fn an_unready_held_out_run_never_starts_printing() {
    let scratch = TempDir::new("held-unready");
    let mut run = HeldRun::new();
    run.members[0].in_volume = None;
    let out = scratch.join("out");
    let why = held_out::measure(
        &scratch.join("no-library"),
        &out,
        &run.checkout(),
        Variant::InkFile,
        STAMP,
    )
    .unwrap_err();
    assert!(why.contains("waiting for truth"), "{why}");
    assert!(!out.exists());
}

#[test]
fn rejudge_reads_only_the_complete_saved_run_and_owner_verdicts() {
    let dir = TempDir::new("held-rejudge");
    let (library, _) = scratch(&dir);
    let mut run = HeldRun::new();
    run.members[0].in_volume = None;
    run.members[0].after_volumes = true;
    // Score the fixture's two wrong chapter pairs at or above the bar.
    let mut frozen: FrozenPrint = serde_json::from_str(&run.bars).unwrap();
    frozen.lines.get_mut("chapter-in-volume").unwrap().bar = 0.0;
    run.bars = serde_json::to_string(&frozen).unwrap();
    run.facts[0].committed = Some(run.bars.clone());
    let out = dir.join("out");
    let (initial, passes) =
        held_out::measure(&library, &out, &run.checkout(), Variant::InkFile, STAMP).unwrap();
    assert!(!passes, "{initial}");
    let scores = std::fs::read_to_string(out.join("scores.tsv")).unwrap();
    assert!(
        scores.contains("abc123") && scores.contains(CHAPTER),
        "{scores}"
    );
    std::fs::rename(&library, dir.join("unavailable-library")).unwrap();
    std::fs::rename(out.join("fp-cache"), dir.join("unavailable-cache")).unwrap();
    let verdicts = [
        held_verdict(EN_V1, CHAPTER, true),
        held_verdict(CHAPTER, EN_V2, true),
    ];
    let mut previous_report = std::fs::File::open(out.join("report.txt")).unwrap();
    let (report, passes) =
        held_out::rejudge(&out, &run.checkout(), &verdicts, "# rejudge").unwrap();
    assert!(passes && report.contains("relabelled:"), "{report}");
    let mut previously_opened = String::new();
    previous_report
        .read_to_string(&mut previously_opened)
        .unwrap();
    assert_eq!(
        previously_opened, initial,
        "a reader of the original report must see it whole"
    );
    assert_eq!(
        std::fs::read_to_string(out.join("report-first.txt")).unwrap(),
        initial
    );
    assert_eq!(
        std::fs::read_to_string(out.join("report.txt")).unwrap(),
        report
    );
    assert_eq!(
        std::fs::read_to_string(out.join("scores.tsv")).unwrap(),
        scores
    );
    assert!(!out.join("fp-cache").exists());
    let digest = out.join("scores.sha256");
    let hash = std::fs::read_to_string(&digest).unwrap();
    std::fs::write(&digest, hash.trim_end()).unwrap();
    let why = held_out::rejudge(&out, &run.checkout(), &verdicts, "# rejudge").unwrap_err();
    assert!(why.contains("scores.sha256"), "{why}");
    assert_eq!(
        std::fs::read_to_string(out.join("report.txt")).unwrap(),
        report
    );
    assert_eq!(
        std::fs::read_to_string(out.join("report-first.txt")).unwrap(),
        initial
    );
    assert_eq!(
        std::fs::read_to_string(out.join("scores.tsv")).unwrap(),
        scores
    );
    std::fs::write(&digest, hash).unwrap();
    std::fs::write(out.join("scores.tsv"), scores + "\n").unwrap();
    let why = held_out::rejudge(&out, &run.checkout(), &verdicts, "# rejudge").unwrap_err();
    assert!(why.contains("scores.sha256"), "{why}");
    assert_eq!(
        std::fs::read_to_string(out.join("report.txt")).unwrap(),
        report
    );
}

#[test]
fn a_runtime_bar_keeps_the_exact_frozen_threshold() {
    let line: FrozenLine =
        serde_json::from_str(r#"{"bar":0.15012999610011699,"kept":false,"highest_wrong":null}"#)
            .unwrap();
    assert_eq!(line.bar.to_bits(), 0.150_129_996_100_116_99_f64.to_bits());
}

fn test_member(path: &str, series: &str, edition: &str, number: u32) -> TestMember {
    TestMember {
        path: path.to_owned(),
        series: series.to_owned(),
        edition: edition.to_owned(),
        number,
    }
}

/// Two series, built as `volume_test/tests.rs` builds its manifest: every
/// member a volume through `to_manifest`, then the pack and the chapter
/// given their kinds and what they hold.
fn pr1_manifest() -> Manifest {
    let mut m = to_manifest(&[
        test_member(RAW_V1, "s", "raw", 1),
        test_member(EN_V1, "s", "en", 1),
        test_member(EN_V2, "s", "en", 2),
        test_member(PACK, "s", "en", 1),
        test_member(CHAPTER, "s", "en", 1),
        test_member(OTHER_V1, "t", "en", 1),
    ]);
    let pack = &mut m.members[3];
    pack.kind = Kind::Pack;
    pack.volumes = Some((1, 3));
    let chapter = &mut m.members[4];
    chapter.kind = Kind::Chapter;
    chapter.volumes = None;
    chapter.chapter = Some("1".to_owned());
    chapter.in_volume = Some(1);
    m
}

/// One row of the first measurement's `scores.tsv`: its volume, chapter and pack cells, then
/// a's and b's slots, the slots in long runs and the span of b they cover.
/// The label is the manifest's, and V and C are printed from the integers
/// as the scorer prints them.
fn pr1_row(
    m: &Manifest,
    a: &str,
    b: &str,
    cells: [&str; 3],
    counts: (u32, u32, u32, u32),
) -> String {
    let at = |path: &str| {
        (m.members.iter())
            .find(|x| x.path == path)
            .expect("a fixture member")
    };
    let [volume, chapter, pack] = cells;
    let (a_slots, b_slots, long_paired, span_b) = counts;
    format!(
        "{a}\t{b}\texplicit\t{}\t{volume}\t{chapter}\t{pack}\t{a_slots}\t{b_slots}\tSound\t-\t-\t\
         1.00\t{long_paired}\t1\t{long_paired}\t{span_b}\t{:.6}\t{:.6}\t0.000\n",
        label_name(label(m, at(a), at(b))),
        volume_score(long_paired, a_slots, b_slots),
        containment_score(long_paired, a_slots, span_b),
    )
}

/// A table under the scorer's own stamp line and columns.
fn pr1_table(rows: &[String]) -> String {
    scores_tsv("# stamp", &Manifest::default(), &[]) + &rows.concat()
}

#[test]
fn pr1_rows_join_the_volume_line_by_their_volume_cell_and_the_pack_line_by_their_pack_cell() {
    let m = pr1_manifest();
    let dev = pr1_table(&[
        pr1_row(&m, RAW_V1, EN_V1, ["positive", "-", "-"], (20, 20, 18, 20)),
        pr1_row(&m, EN_V1, OTHER_V1, ["negative", "-", "-"], (20, 20, 2, 20)),
        pr1_row(&m, CHAPTER, EN_V1, ["-", "positive", "-"], (10, 20, 10, 10)),
    ]);
    let held_out = pr1_table(&[pr1_row(
        &m,
        EN_V2,
        PACK,
        ["negative", "-", "positive"],
        (20, 60, 15, 18),
    )]);
    let pairs = pr1_pairs(&m, &dev, &held_out).unwrap_or_else(|why| panic!("{why}"));

    let volume: Vec<_> = (pairs.iter())
        .filter(|p| p.line == Line::Volume)
        .map(|p| {
            (
                p.source,
                p.a.as_str(),
                p.b.as_str(),
                p.truth,
                p.kind.as_str(),
            )
        })
        .collect();
    assert_eq!(
        volume,
        [
            (Source::Pr1Dev, RAW_V1, EN_V1, true, "raw-en"),
            (Source::Pr1Dev, EN_V1, OTHER_V1, false, "en-en"),
        ]
    );
    let pack: Vec<&LinePair> = pairs.iter().filter(|p| p.line == Line::Pack).collect();
    assert_eq!(
        pack,
        [&LinePair {
            line: Line::Pack,
            source: Source::Pr1HeldOut,
            a: EN_V2.to_owned(),
            b: PACK.to_owned(),
            truth: true,
            kind: "pack".to_owned(),
            recorded: Recorded {
                score: (15.0 / 20.0) * (15.0 / 18.0),
                a_slots: 20,
                b_slots: 60,
            },
        }]
    );
    assert_eq!(pairs.len(), 3, "the chapter's row joins neither line");
}

#[test]
fn a_volume_score_comes_from_the_integers_not_the_printed_cell() {
    let m = pr1_manifest();
    let dev = pr1_table(&[pr1_row(
        &m,
        RAW_V1,
        EN_V1,
        ["positive", "-", "-"],
        (3, 3, 2, 3),
    )]);
    assert!(dev.contains("\t0.666667\t"), "{dev}");
    let pairs = pr1_pairs(&m, &dev, &pr1_table(&[])).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(
        pairs[0].recorded,
        Recorded {
            score: 2.0 / 3.0,
            a_slots: 3,
            b_slots: 3,
        }
    );
}

const T_RAW: &str = "Raw/T/T v01.cbz";
const T_V1: &str = "Volumes/T/T v01.cbz";
const T_V2: &str = "Volumes/T/T v02.cbz";
const H_BW: &str = "Volumes/H/H v35.cbz";
const H_COLOUR: &str = "Volumes/HC/H v35.cbz";
const P_BW: &str = "Volumes/P/P v01.cbz";
const P_CABINET: &str = "Volumes/PC/P v01.cbz";

fn o340_members() -> Vec<TestMember> {
    vec![
        test_member(T_RAW, "tongari", "raw", 1),
        test_member(T_V1, "tongari", "en", 1),
        test_member(T_V2, "tongari", "en", 2),
        test_member(H_BW, "hunter-x-hunter", "bw", 35),
        test_member(H_COLOUR, "hunter-x-hunter", "colour", 35),
        test_member(P_BW, "parasyte", "bw", 1),
        test_member(P_CABINET, "parasyte", "colored-cabinet", 1),
    ]
}

/// A row of O340's `scores.tsv` between two 20-slot volumes.
fn o340_row(a: &str, b: &str, class: PairClass, kind: &str, long_paired: u32) -> PairRow {
    PairRow {
        a: a.to_owned(),
        b: b.to_owned(),
        class,
        edition_kind: kind.to_owned(),
        v: volume_score(long_paired, 20, 20),
        long_paired,
        a_slots: 20,
        b_slots: 20,
        verdict: "Sound".to_owned(),
        separation: "-".to_owned(),
    }
}

fn same(a: &str, b: &str) -> Adjudication {
    Adjudication {
        a: a.to_owned(),
        b: b.to_owned(),
        same: true,
        date: "2026-12-06".to_owned(),
        by: "owner".to_owned(),
        note: "looked at the pages".to_owned(),
    }
}

#[test]
fn o340_rows_judge_wrong_and_different_split_as_wrong_and_damaged_off_the_line() {
    let members = o340_members();
    let scores = scores_text(
        "# stamp",
        &[
            o340_row(T_RAW, T_V1, PairClass::True, "tongari raw-en", 18),
            o340_row(T_RAW, T_V2, PairClass::Wrong, "-", 15),
            o340_row(P_BW, P_CABINET, PairClass::DifferentSplit, "-", 17),
            o340_row(H_BW, H_COLOUR, PairClass::Damaged, "-", 19),
        ],
    );
    let read = |verdicts: &[Adjudication]| {
        o340_pairs(&members, &scores, verdicts).unwrap_or_else(|why| panic!("{why}"))
    };
    let truths = |pairs: &[LinePair]| -> Vec<(String, bool, String)> {
        (pairs.iter())
            .map(|p| (p.b.clone(), p.truth, p.kind.clone()))
            .collect()
    };
    let expected = |wrong_pair: bool| {
        vec![
            (T_V1.to_owned(), true, "raw-en".to_owned()),
            (T_V2.to_owned(), wrong_pair, "-".to_owned()),
            (P_CABINET.to_owned(), false, "-".to_owned()),
        ]
    };

    let pairs = read(&[]);
    assert_eq!(truths(&pairs), expected(false));
    assert!(
        (pairs.iter()).all(|p| p.line == Line::Volume && p.source == Source::O340),
        "{pairs:?}"
    );
    assert_eq!(
        pairs[0].recorded,
        Recorded {
            score: 0.9,
            a_slots: 20,
            b_slots: 20,
        }
    );

    let relabelled = read(&[same(T_V2, T_RAW)]);
    assert_eq!(truths(&relabelled), expected(true));
}

#[test]
fn rows_that_disagree_with_their_manifest_or_members_are_refused() {
    let m = pr1_manifest();
    let empty = pr1_table(&[]);
    let row = pr1_row(&m, RAW_V1, EN_V1, ["positive", "-", "-"], (20, 20, 18, 20));
    let stranger = pr1_table(&[row.replacen(EN_V1, "Volumes/S/elsewhere.cbz", 1)]);
    let why = pr1_pairs(&m, &stranger, &empty).expect_err("a path the manifest lacks");
    assert!(why.contains("elsewhere.cbz"), "{why}");
    for (row, from, to) in [
        (row, "\tSameVolume\t", "\tNeighbour\t"),
        (
            pr1_row(
                &m,
                EN_V2,
                PACK,
                ["negative", "-", "positive"],
                (20, 60, 15, 18),
            ),
            "\tInPack\t",
            "\tNotInPack\t",
        ),
    ] {
        assert!(row.contains(from), "{row}");
        let relabelled = pr1_table(&[row.replacen(from, to, 1)]);
        let why =
            pr1_pairs(&m, &relabelled, &empty).expect_err("a label the manifest does not give");
        assert!(
            why.contains(to.trim()) && why.contains(from.trim()),
            "{why}"
        );
    }

    let members = o340_members();
    let stranger = scores_text(
        "# stamp",
        &[o340_row(
            T_RAW,
            "Volumes/T/elsewhere.cbz",
            PairClass::Wrong,
            "-",
            0,
        )],
    );
    let why = o340_pairs(&members, &stranger, &[]).expect_err("a path the members lack");
    assert!(why.contains("elsewhere.cbz"), "{why}");
    let misclassed = scores_text(
        "# stamp",
        &[o340_row(T_RAW, T_V2, PairClass::True, "tongari raw-en", 0)],
    );
    let why = o340_pairs(&members, &misclassed, &[]).expect_err("a class the members do not give");
    assert!(why.contains("True") && why.contains("Wrong"), "{why}");
}

#[test]
fn family_names_the_source_of_a_copy() {
    let cases = [
        (
            "Chapters/Sousou no Frieren - Alt Translated/Sousou no Frieren - Alt Translated - c029.cbz",
            "translation",
        ),
        (
            "Titletree/mangas/Cuvra (EN)/RuriDragon/Official_Chapter 12.cbz",
            "official",
        ),
        (
            "Titletree/mangas/Cuvra (EN)/RuriDragon/VIZ Media_Chapter 12_ Chapter 12 - Volume 2 (1v0k).cbz",
            "official",
        ),
        (
            "Titletree/mangas/Cuvra (EN)/RuriDragon/MangaPlus_Chapter 12_ Making Something Fun for Everyone.cbz",
            "mangaplus",
        ),
        (
            "Titletree/mangas/Mossyharbour (EN)/Sousou No Frieren/Chapter 120.cbz",
            "mossyharbour",
        ),
        ("Raw/RuriDragon/DQRIM.NET-Ruri Dragon v01s.cbz", "raw"),
        ("Volumes/RuriDragon/RuriDragon - v02 (2025).cbz", "volume"),
        (
            "Titletree/mangas/Mossyharbour (EN)/X/Official_Chapter 1.cbz",
            "mossyharbour",
        ),
    ];
    for (path, expected) in cases {
        assert_eq!(family(path), expected, "{path}");
    }
}

#[test]
fn todays_bars_are_read_from_the_committed_files() {
    assert_eq!(
        Line::ALL.map(Line::today_bar),
        [0.87, 0.9, 0.566_666_666_666_666_7, 0.495_655_848_546_315_06]
    );
    let gap = |text: &str| {
        let json: serde_json::Value = serde_json::from_str(text).expect("a bars file parses");
        json["gap"].as_f64()
    };
    assert_eq!(GAP, rule::GAP);
    assert_eq!(gap(include_str!("../volume_test/bar.json")), Some(GAP));
    assert_eq!(gap(include_str!("../chapter_test/bars.json")), Some(GAP));
    assert_eq!(
        Line::ALL.map(Line::name),
        ["volume", "chapter-in-volume", "copy", "pack"]
    );
    assert_eq!(
        Line::ALL.map(Line::bar_setters),
        [
            &[Source::Pr1Dev, Source::Pr1HeldOut][..],
            &[Source::FiveADev],
            &[Source::FiveADev],
            &[Source::Pr1Dev],
        ]
    );
}

#[test]
fn a_member_read_in_two_directions_is_refused() {
    let reader = |path: &str, ltr| Reader {
        path: path.to_owned(),
        ltr,
    };
    let union = readers(&[
        vec![reader(EN_V2, false), reader(EN_V1, true)],
        vec![reader(EN_V1, true)],
    ]);
    assert_eq!(union, Ok(vec![reader(EN_V1, true), reader(EN_V2, false)]));

    let why = readers(&[vec![reader(EN_V1, true)], vec![reader(EN_V1, false)]])
        .expect_err("one member read both ways");
    assert!(why.contains(EN_V1), "{why}");
}

const O767_PAIRS: &str = include_str!("o767_pairs.json");

const V01: &str = "Volumes/S/S - v01.cbz";
const V02: &str = "Volumes/S/S - v02.cbz";
const C001: &str = "Chapters/S/S - c001.cbz";
const C001_OFFICIAL: &str = "Titletree/mangas/Cuvra (EN)/S/Official_Chapter 1.cbz";
const C002: &str = "Chapters/S/S - c002.cbz";
const C003: &str = "Chapters/S/S - c003.cbz";
const C003_OFFICIAL: &str = "Titletree/mangas/Cuvra (EN)/S/Official_Chapter 3.cbz";
const C004: &str = "Chapters/S/S - c004.cbz";

/// A member of series `s` in `split`, as `chapter_test/tests.rs` builds its
/// own: a volume holding volume `number`, or chapter `number` of volume
/// `in_volume`.
fn five_a_member(
    path: &str,
    kind: Kind,
    number: u32,
    in_volume: Option<u32>,
    split: Split,
) -> Member {
    Member {
        path: path.to_owned(),
        series: "s".to_owned(),
        franchise: "s".to_owned(),
        edition: "en".to_owned(),
        kind,
        volumes: (kind == Kind::Volume).then_some((number, number)),
        copy: None,
        chapter: (kind == Kind::Chapter).then(|| number.to_string()),
        in_volume,
        after_volume: None,
        issue: None,
        issues: None,
        ltr: false,
        split,
        truth: None,
    }
}

/// Series `s`: v01 holding c001 (and its official copy) and c002, v02
/// holding c003 (and its official copy), and a c004 nothing places.
fn five_a_manifest(split: Split) -> Manifest {
    let member =
        |path, kind, number, in_volume| five_a_member(path, kind, number, in_volume, split);
    Manifest {
        members: vec![
            member(V01, Kind::Volume, 1, None),
            member(V02, Kind::Volume, 2, None),
            member(C001, Kind::Chapter, 1, Some(1)),
            member(C001_OFFICIAL, Kind::Chapter, 1, Some(1)),
            member(C002, Kind::Chapter, 2, Some(1)),
            member(C003, Kind::Chapter, 3, Some(2)),
            member(C003_OFFICIAL, Kind::Chapter, 3, Some(2)),
            member(C004, Kind::Chapter, 4, None),
        ],
        adjudications: Vec::new(),
    }
}

/// `a` against `b` as 5a's `scores.tsv` holds the pair: `long_paired` of
/// A's `a_slots` paired within as many slots of B's `b_slots`, the label and
/// copy class the manifest's.
fn five_a_row(m: &Manifest, a: &str, b: &str, counts: (u32, u32, u32)) -> ChapterRow {
    let at = |path: &str| {
        (m.members.iter())
            .position(|x| x.path == path)
            .unwrap_or_else(|| panic!("{path}: not a fixture member"))
    };
    let (first, second) = (at(a), at(b));
    let (one, other) = (&m.members[first], &m.members[second]);
    let (a_slots, b_slots, long_paired) = counts;
    ChapterRow {
        a: a.to_owned(),
        b: b.to_owned(),
        split: split_of(one, other),
        families: "OwnVolumes".to_owned(),
        label: label_name(label(m, one, other)),
        copy: copy_cell(m, first, second),
        a_slots,
        b_slots,
        long_paired,
        span_b: long_paired,
        c: containment_score(long_paired, a_slots, long_paired),
        v: volume_score(long_paired, a_slots, b_slots),
        runs: 1,
        verdict: "Match".to_owned(),
    }
}

/// One row of each case the chapter rules tell apart, each chapter against a
/// 200-slot member.
fn five_a_rows(m: &Manifest) -> Vec<ChapterRow> {
    [
        (C001, V01, 20, 20),
        (C001, V02, 20, 3),
        (C003, V02, 7, 7),
        (C003, C003_OFFICIAL, 7, 7),
        (C001, C001_OFFICIAL, 20, 18),
        (C001, C002, 20, 2),
        (C004, V01, 20, 15),
        (C004, V02, 20, 1),
    ]
    .map(|(a, b, a_slots, long_paired)| five_a_row(m, a, b, (a_slots, 200, long_paired)))
    .to_vec()
}

type Truth<'p> = (Line, Source, &'p str, &'p str, bool, &'p str);

fn line_truths(pairs: &[LinePair]) -> Vec<Truth<'_>> {
    (pairs.iter())
        .map(|p| {
            (
                p.line,
                p.source,
                p.a.as_str(),
                p.b.as_str(),
                p.truth,
                p.kind.as_str(),
            )
        })
        .collect()
}

/// What `five_a_rows` brings under the owner's "same" on c004 and v01.
fn five_a_truths(source: Source) -> Vec<Truth<'static>> {
    vec![
        (
            Line::ChapterInVolume,
            source,
            C001,
            V01,
            true,
            "translation in volume",
        ),
        (
            Line::ChapterInVolume,
            source,
            C001,
            V02,
            false,
            "translation in volume",
        ),
        (
            Line::Copy,
            source,
            C001,
            C001_OFFICIAL,
            true,
            "official+translation",
        ),
        (
            Line::ChapterInVolume,
            source,
            C004,
            V01,
            true,
            "translation in volume",
        ),
    ]
}

const STAMP: &str = "# print_test synthetic";

#[test]
fn five_a_rows_take_the_chapter_rules_classes_under_the_owners_verdicts() {
    let m = five_a_manifest(Split::Dev);
    let rows = five_a_rows(&m);
    let cells: Vec<(&str, &str)> = (rows.iter())
        .map(|r| (r.label.as_str(), r.copy.as_str()))
        .collect();
    assert_eq!(
        cells,
        [
            ("ChapterIn", "-"),
            ("ChapterNotIn", "-"),
            ("ChapterIn", "-"),
            ("ChapterNotIn", "Copy"),
            ("ChapterNotIn", "Copy"),
            ("ChapterNotIn", "DifferentNumber"),
            ("Unlabelled", "-"),
            ("Unlabelled", "-"),
        ]
    );
    assert!(rows[2].a_slots < MIN_CHAPTER_SLOTS && rows[3].a_slots < MIN_CHAPTER_SLOTS);
    let (dev, empty) = (chapter_scores(STAMP, &rows), chapter_scores(STAMP, &[]));
    let read = |verdicts: &[Adjudication]| {
        five_a_pairs(&m, &dev, &empty, verdicts).unwrap_or_else(|why| panic!("{why}"))
    };

    let pairs = read(&[same(C004, V01)]);
    assert_eq!(line_truths(&pairs), five_a_truths(Source::FiveADev));
    assert_eq!(
        pairs[2].recorded,
        Recorded {
            score: 0.9,
            a_slots: 20,
            b_slots: 200,
        }
    );
    let mut unjudged = five_a_truths(Source::FiveADev);
    unjudged.pop();
    assert_eq!(line_truths(&read(&[])), unjudged);
}

#[test]
fn held_out_rows_are_classed_as_dev_rows_are() {
    let m = five_a_manifest(Split::HeldOut);
    let rows = five_a_rows(&m);
    assert!(rows.iter().all(|r| r.split == Split::HeldOut));
    let (held_out, empty) = (chapter_scores(STAMP, &rows), chapter_scores(STAMP, &[]));
    let pairs = five_a_pairs(&m, &empty, &held_out, &[same(V01, C004)])
        .unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(line_truths(&pairs), five_a_truths(Source::FiveAHeldOut));
}

#[test]
fn five_a_rows_of_the_other_split_or_under_other_names_are_refused() {
    let m = five_a_manifest(Split::Dev);
    let rows = five_a_rows(&m);
    let empty = chapter_scores(STAMP, &[]);
    let why = five_a_pairs(&m, &empty, &chapter_scores(STAMP, &rows), &[])
        .expect_err("dev rows in the held-out table");
    assert!(why.contains(C001) && why.contains("held-out"), "{why}");

    let held = five_a_manifest(Split::HeldOut);
    let why = five_a_pairs(&held, &chapter_scores(STAMP, &rows), &empty, &[])
        .expect_err("rows the manifest makes held out, in the dev table");
    assert!(why.contains(C001) && why.contains("dev"), "{why}");

    let mut relabelled = rows.clone();
    relabelled[0].label = "ChapterNotIn".to_owned();
    let mut reclassed = rows.clone();
    reclassed[4].copy = "Wrong".to_owned();
    for (changed, k, to) in [(relabelled, 0, "ChapterNotIn"), (reclassed, 4, "Wrong")] {
        let why = five_a_pairs(&m, &chapter_scores(STAMP, &changed), &empty, &[])
            .expect_err("a row under names the manifest does not give");
        assert!(why.contains(&rows[k].b) && why.contains(to), "{why}");
    }

    let mut stranger = rows[0].clone();
    stranger.b = "Volumes/S/elsewhere.cbz".to_owned();
    let why = five_a_pairs(&m, &chapter_scores(STAMP, &[stranger]), &empty, &[])
        .expect_err("a path the manifest lacks");
    assert!(why.contains("elsewhere.cbz"), "{why}");
}

const FRIEREN_C029: &str =
    "Chapters/Sousou no Frieren - Alt Translated/Sousou no Frieren - Alt Translated - c029.cbz";
const FRIEREN_C030: &str =
    "Chapters/Sousou no Frieren - Alt Translated/Sousou no Frieren - Alt Translated - c030.cbz";
const FRIEREN_V04: &str = "Volumes/Sousou no Frieren/Sousou no Frieren - v04 (2022).cbz";
const RURI_MP12: &str = "Titletree/mangas/Cuvra (EN)/RuriDragon/MangaPlus_Chapter 12_ Making Something Fun for Everyone.cbz";
const RURI_MP14: &str = "Titletree/mangas/Cuvra (EN)/RuriDragon/MangaPlus_Chapter 14_ I Wanna Learn About You, Maeda.cbz";
const RURI_OFF12: &str = "Titletree/mangas/Cuvra (EN)/RuriDragon/Official_Chapter 12.cbz";
const RURI_OFF14: &str = "Titletree/mangas/Cuvra (EN)/RuriDragon/Official_Chapter 14.cbz";
const RURI_V02: &str = "Volumes/RuriDragon/RuriDragon - v02 (2025).cbz";

#[test]
fn the_o767_pairs_load_on_their_lines() {
    let pairs = o767_pairs(O767_PAIRS).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(pairs.len(), 23);
    assert!(pairs.iter().all(|p| p.source == Source::O767), "{pairs:?}");
    let count = |line, truth| {
        (pairs.iter())
            .filter(|p| p.line == line && p.truth == truth)
            .count()
    };
    assert_eq!(
        [
            count(Line::ChapterInVolume, true),
            count(Line::ChapterInVolume, false),
            count(Line::Copy, true),
            count(Line::Copy, false),
        ],
        [7, 9, 4, 3]
    );
    for p in &pairs {
        let volumes = [family(&p.a), family(&p.b)].map(|f| f == "volume");
        let expected = [false, p.line == Line::ChapterInVolume];
        assert_eq!(
            volumes, expected,
            "a chapter against a volume, or two chapters: {p:?}"
        );
    }
    let at = |a: &str, b: &str| {
        (pairs.iter())
            .find(|p| p.a == a && p.b == b)
            .unwrap_or_else(|| panic!("{a} and {b}: not an O767 pair"))
    };
    let mangaplus = at(RURI_MP12, RURI_V02);
    assert!(
        (mangaplus.recorded.score - 0.947_368).abs() < 1e-6,
        "{mangaplus:?}"
    );
    assert_eq!(
        (
            mangaplus.line,
            mangaplus.truth,
            mangaplus.kind.as_str(),
            mangaplus.recorded.a_slots,
            mangaplus.recorded.b_slots,
        ),
        (Line::ChapterInVolume, true, "mangaplus in volume", 19, 193)
    );
    assert_eq!(
        at(FRIEREN_C029, FRIEREN_V04).recorded,
        Recorded {
            score: 0.0,
            a_slots: 18,
            b_slots: 190,
        }
    );
    assert_eq!(at(RURI_MP12, RURI_OFF12).kind, "mangaplus+official");

    let volume_line =
        O767_PAIRS.replacen("\"line\": \"chapter-in-volume\"", "\"line\": \"volume\"", 1);
    let why = o767_pairs(&volume_line).expect_err("an O767 pair on the volume line");
    assert!(why.contains("c029-v04") && why.contains("volume"), "{why}");

    let readers = o767_readers(O767_PAIRS).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(readers.len(), 21);
    assert!(readers.iter().all(|r| !r.ltr), "{readers:?}");
}

/// Every O767 pair is a row of 5a's tables, so each is written as one here,
/// by 5a's own manifest and verdicts, to see which lines 5a holds it on.
#[test]
fn a_pair_5a_holds_on_its_line_is_kept_once_as_5as() {
    let m = five_a_committed();
    let o767 = o767_pairs(O767_PAIRS).unwrap_or_else(|why| panic!("{why}"));
    let (mut dev, mut held_out) = (Vec::new(), Vec::new());
    for p in &o767 {
        let counts = (p.recorded.a_slots, p.recorded.b_slots, 0);
        let row = five_a_row(&m, &p.a, &p.b, counts);
        match row.split {
            Split::Dev => dev.push(row),
            Split::HeldOut => held_out.push(row),
        }
    }
    assert_eq!((dev.len(), held_out.len()), (3, 20));
    let verdicts = read_verdicts(include_str!("../chapter_test/verdicts.json"))
        .unwrap_or_else(|why| panic!("{why}"));
    let five_a = five_a_pairs(
        &m,
        &chapter_scores(STAMP, &dev),
        &chapter_scores(STAMP, &held_out),
        &verdicts,
    )
    .unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(five_a.len(), 20);
    for p in &five_a {
        let theirs = (o767.iter())
            .find(|o| o.line == p.line && o.a == p.a && o.b == p.b)
            .unwrap_or_else(|| panic!("{p:?}: on no line of O767's"));
        assert_eq!((theirs.truth, &theirs.kind), (p.truth, &p.kind), "{p:?}");
    }

    let kept = o767_not_in_five_a(o767, &five_a);
    assert_eq!(
        line_truths(&kept),
        [
            (
                Line::Copy,
                Source::O767,
                FRIEREN_C029,
                FRIEREN_C030,
                false,
                "translation+translation"
            ),
            (
                Line::Copy,
                Source::O767,
                RURI_MP12,
                RURI_MP14,
                false,
                "mangaplus+mangaplus"
            ),
            (
                Line::Copy,
                Source::O767,
                RURI_OFF12,
                RURI_OFF14,
                false,
                "official+official"
            ),
        ]
    );

    let flipped: Vec<LinePair> = (five_a.iter())
        .map(|p| LinePair {
            a: p.b.clone(),
            b: p.a.clone(),
            ..p.clone()
        })
        .collect();
    let o767 = o767_pairs(O767_PAIRS).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(
        o767_not_in_five_a(o767, &flipped),
        kept,
        "a pair either way round"
    );

    for reader in o767_readers(O767_PAIRS).unwrap_or_else(|why| panic!("{why}")) {
        let member = (m.members.iter())
            .find(|x| x.path == reader.path)
            .unwrap_or_else(|| panic!("{}: not one of 5a's members", reader.path));
        assert_eq!(
            member.ltr, reader.ltr,
            "{}: read as 5a reads it",
            reader.path
        );
    }
}

/// A pair on `line` from `source`, scored `score` under a print that gives
/// it the score and the 20 and 200 slots its table recorded.
fn scored(line: Line, source: Source, a: &str, b: &str, truth: bool, score: f64) -> Rescored {
    Rescored {
        pair: LinePair {
            line,
            source,
            a: a.to_owned(),
            b: b.to_owned(),
            truth,
            kind: "-".to_owned(),
            recorded: Recorded {
                score,
                a_slots: 20,
                b_slots: 200,
            },
        },
        score,
        a_slots: 20,
        b_slots: 200,
    }
}

fn wrong_pair(a: &str, b: &str, score: f64) -> Option<(String, String, f64)> {
    Some((a.to_owned(), b.to_owned(), score))
}

#[test]
fn a_line_keeps_its_bar_while_its_highest_wrong_pair_is_under_it() {
    let volume = |source, a, b, truth, score| scored(Line::Volume, source, a, b, truth, score);
    let rescored = [
        volume(Source::Pr1Dev, RAW_V1, OTHER_V1, false, 0.5),
        volume(Source::Pr1HeldOut, EN_V1, OTHER_V1, false, 0.8699),
        volume(Source::Pr1Dev, RAW_V1, EN_V1, true, 0.87),
        volume(Source::O340, T_RAW, T_V1, true, 0.86),
        scored(Line::Copy, Source::FiveADev, C001, C002, false, 0.95),
    ];
    assert_eq!(
        line_result(&rescored, Line::Volume),
        LineResult {
            line: Line::Volume,
            bar: Some(0.87),
            reset: false,
            highest_wrong: wrong_pair(EN_V1, OTHER_V1, 0.8699),
            trues: 2,
            trues_at_bar: 1,
        }
    );
}

#[test]
fn a_wrong_pair_at_the_bar_sets_it_again_at_that_pair_plus_the_gap() {
    let today = 0.566_666_666_666_666_7;
    assert_eq!(Line::Copy.today_bar().to_bits(), f64::to_bits(today));
    let copy = |source, a, b, truth, score| scored(Line::Copy, source, a, b, truth, score);
    let rescored = [
        copy(Source::FiveADev, C001, C002, false, 0.3),
        copy(Source::FiveADev, C002, C003, false, today),
        copy(Source::FiveADev, C001, C001_OFFICIAL, true, 0.70),
        copy(Source::FiveAHeldOut, C003, C003_OFFICIAL, true, 0.72),
    ];
    assert_eq!(
        line_result(&rescored, Line::Copy),
        LineResult {
            line: Line::Copy,
            bar: Some(today + GAP),
            reset: true,
            highest_wrong: wrong_pair(C002, C003, today),
            trues: 2,
            trues_at_bar: 1,
        }
    );
}

#[test]
fn a_bar_set_again_over_one_brings_no_true_pair() {
    let (line, source) = (Line::ChapterInVolume, Source::FiveADev);
    let rescored = [
        scored(line, source, C001, V02, false, 0.9),
        scored(line, source, C001, V01, true, 1.0),
    ];
    assert_eq!(
        line_result(&rescored, Line::ChapterInVolume),
        LineResult {
            line: Line::ChapterInVolume,
            bar: None,
            reset: true,
            highest_wrong: wrong_pair(C001, V02, 0.9),
            trues: 1,
            trues_at_bar: 0,
        }
    );
}

/// The bars were first set on some tables alone, but a wrong pair from any
/// table at the bar would be applied, so every table's wrong pairs reset it.
#[test]
fn a_wrong_pair_from_a_table_no_bar_was_set_on_resets_it_too() {
    for (line, setter, other) in [
        (Line::Volume, Source::Pr1Dev, Source::O340),
        (
            Line::ChapterInVolume,
            Source::FiveADev,
            Source::FiveAHeldOut,
        ),
        (Line::Copy, Source::FiveADev, Source::O767),
        (Line::Pack, Source::Pr1Dev, Source::Pr1HeldOut),
    ] {
        let setters = line.bar_setters();
        assert!(
            setters.contains(&setter) && !setters.contains(&other),
            "{line:?}"
        );
        let today = line.today_bar();
        let rescored = [
            scored(line, setter, EN_V1, OTHER_V1, false, today - 0.1),
            scored(line, other, EN_V2, OTHER_V1, false, today),
        ];
        let result = line_result(&rescored, line);
        assert!(result.reset, "{line:?}: {result:?}");
        assert_eq!(
            result.highest_wrong,
            wrong_pair(EN_V2, OTHER_V1, today),
            "{line:?}"
        );
        let control = highest_wrong(&rescored, line, setters).map(|r| r.pair.a.as_str());
        assert_eq!(control, Some(EN_V1), "{line:?}: the setters' own highest");
    }
}

/// Today's line results bring these true pairs to each line's bar, in
/// `Line::ALL`'s order.
const TODAY_AT_BAR: [usize; 4] = [10, 20, 30, 40];

/// One print's results: each line bringing `at_bar` true pairs to its bar,
/// and `chapters` of 5a's 1000 chapters with a true pair.
fn print_results(at_bar: [usize; 4], chapters: usize) -> (Vec<LineResult>, (usize, usize)) {
    let lines = (Line::ALL.into_iter().zip(at_bar))
        .map(|(line, trues_at_bar)| LineResult {
            line,
            bar: Some(line.today_bar()),
            reset: false,
            highest_wrong: None,
            trues: 100,
            trues_at_bar,
        })
        .collect();
    (lines, (chapters, 1000))
}

type Results = (Vec<LineResult>, (usize, usize));

fn all_four(a: Results, b: Results, c: Results) -> BTreeMap<Variant, Results> {
    BTreeMap::from([
        (Variant::Today, print_results(TODAY_AT_BAR, 500)),
        (Variant::InkPage, a),
        (Variant::InkFile, b),
        (Variant::JoinOnly, c),
    ])
}

#[test]
fn a_variant_is_eligible_only_if_every_line_brings_as_many_true_pairs_as_today() {
    let level = || print_results(TODAY_AT_BAR, 500);
    let c = || print_results(TODAY_AT_BAR, 1000);
    let short_on_pack = print_results([11, 25, 30, 39], 900);
    assert_eq!(
        choose(&all_four(short_on_pack, level(), c())),
        Choice::Chosen(Variant::InkFile)
    );
    let level_on_pack = print_results([11, 25, 30, 40], 900);
    assert_eq!(
        choose(&all_four(level_on_pack, level(), c())),
        Choice::Chosen(Variant::InkPage),
        "one more true pair on pack makes A eligible, and its lead wins"
    );
}

#[test]
fn b_wins_unless_a_brings_five_points_more_of_5as_chapters() {
    for (a, b, chosen) in [
        (600, 551, Variant::InkFile),
        (600, 550, Variant::InkPage),
        (600, 600, Variant::InkFile),
        (600, 610, Variant::InkFile),
    ] {
        let results = all_four(
            print_results(TODAY_AT_BAR, a),
            print_results(TODAY_AT_BAR, b),
            print_results(TODAY_AT_BAR, 1000),
        );
        assert_eq!(choose(&results), Choice::Chosen(chosen), "A {a}, B {b}");
    }
}

#[test]
fn c_wins_only_when_neither_a_nor_b_is_eligible() {
    let eligible = || print_results(TODAY_AT_BAR, 500);
    let short = || print_results([9, 20, 30, 40], 500);
    let c = || print_results(TODAY_AT_BAR, 1000);
    assert_eq!(
        choose(&all_four(eligible(), short(), c())),
        Choice::Chosen(Variant::InkPage)
    );
    assert_eq!(
        choose(&all_four(short(), eligible(), c())),
        Choice::Chosen(Variant::InkFile)
    );
    assert_eq!(
        choose(&all_four(short(), short(), c())),
        Choice::Chosen(Variant::JoinOnly)
    );
}

#[test]
fn with_no_variant_eligible_the_lane_stops() {
    let results = all_four(
        print_results([9, 20, 30, 40], 1000),
        print_results([10, 19, 30, 40], 1000),
        print_results([10, 20, 29, 40], 1000),
    );
    assert_eq!(choose(&results), Choice::NoneEligible);
}

#[test]
fn the_choice_counts_5as_chapters_alone() {
    let in_volume = |source, chapter, volume, truth, score| {
        scored(Line::ChapterInVolume, source, chapter, volume, truth, score)
    };
    let five_a = vec![
        in_volume(Source::FiveADev, C001, V01, true, 0.95),
        in_volume(Source::FiveADev, C002, V01, true, 0.5),
        in_volume(Source::FiveADev, C002, V02, true, 0.92),
        in_volume(Source::FiveAHeldOut, C003, V02, true, 0.9),
        in_volume(Source::FiveADev, C004, V01, true, 0.85),
        in_volume(Source::FiveADev, C004, V02, false, 0.99),
    ];
    assert_eq!(chapters_brought(&five_a, 0.9), (3, 4));

    let mut more = five_a.clone();
    more.extend([
        in_volume(Source::O767, C004, V01, true, 1.0),
        in_volume(Source::O767, C001_OFFICIAL, V01, true, 1.0),
        scored(Line::Copy, Source::FiveADev, C004, C003_OFFICIAL, true, 1.0),
    ]);
    assert_eq!(chapters_brought(&more, 0.9), (3, 4));
}

fn print_of(slots: Vec<PageHash>) -> Print {
    let pages = u32::try_from(slots.len()).expect("a test's slot count fits u32");
    Print {
        slots,
        table: Vec::new(),
        pages,
        entries: pages,
        bytes: 0,
        hits: 0,
        paths: 1,
    }
}

/// A pair recorded with `a` the shorter side at 10 slots against `b`'s 20.
fn recorded_pair(line: Line, a: &str, b: &str) -> LinePair {
    LinePair {
        line,
        source: Source::FiveADev,
        a: a.to_owned(),
        b: b.to_owned(),
        truth: true,
        kind: "-".to_owned(),
        recorded: Recorded {
            score: 0.5,
            a_slots: 10,
            b_slots: 20,
        },
    }
}

#[test]
fn a_pair_whose_short_side_flips_is_matched_to_its_recorded_row() {
    let mut rng = Rng(7);
    let twenty: Vec<PageHash> = (0..20).map(|_| rng.hash()).collect();
    let twenty_five: Vec<PageHash> = (twenty.iter().copied())
        .chain((0..5).map(|_| rng.hash()))
        .collect();
    let prints = HashMap::from([
        (C001.to_owned(), print_of(twenty_five.clone())),
        (C001_OFFICIAL.to_owned(), print_of(twenty.clone())),
        (EN_V1.to_owned(), print_of(twenty)),
        (RAW_V1.to_owned(), print_of(twenty_five)),
    ]);
    let flips = recorded_pair(Line::Copy, C001, C001_OFFICIAL);
    let stays = recorded_pair(Line::Volume, EN_V1, RAW_V1);
    let rescored =
        rescore(&[flips.clone(), stays.clone()], &prints).unwrap_or_else(|why| panic!("{why}"));
    assert_eq!(
        rescored,
        [
            Rescored {
                pair: flips.clone(),
                score: 1.0,
                a_slots: 25,
                b_slots: 20,
            },
            Rescored {
                pair: stays,
                score: 0.8,
                a_slots: 20,
                b_slots: 25,
            },
        ]
    );

    let unprinted = LinePair {
        b: "Chapters/S/unprinted.cbz".to_owned(),
        ..flips
    };
    let why = rescore(&[unprinted], &prints).expect_err("a member with no print");
    assert!(why.contains("unprinted.cbz"), "{why}");
}

#[test]
fn the_control_names_a_pair_whose_score_moved() {
    let same = scored(Line::Volume, Source::Pr1Dev, RAW_V1, EN_V1, true, 0.9);
    let decimal = 0.947_368_421_052_631_6;
    let mut a_unit_off = scored(
        Line::ChapterInVolume,
        Source::O767,
        C001,
        V01,
        true,
        decimal,
    );
    a_unit_off.score = 18.0 / 19.0;
    assert_ne!(a_unit_off.score.to_bits(), f64::to_bits(decimal));
    let mut moved = scored(Line::Copy, Source::FiveADev, C001, C002, false, 0.5);
    moved.score = 0.6;
    let mut slots = scored(Line::Pack, Source::Pr1HeldOut, EN_V2, PACK, true, 0.75);
    slots.b_slots = 199;
    assert_eq!(
        control(&[same, a_unit_off, moved, slots]),
        [
            format!("copy\tFiveADev\t{C001}\t{C002}\t0.500000 -> 0.600000\t20/200 -> 20/200"),
            format!("pack\tPr1HeldOut\t{EN_V2}\t{PACK}\t0.750000 -> 0.750000\t20/200 -> 20/199"),
        ]
    );
}

/// A scratch library of three fixture archives, each its own bytes, and a
/// table of two pairs over them: the two volumes on the volume line, and the
/// chapter against the first on chapter in volume.
fn scratch(dir: &TempDir) -> (PathBuf, Tables) {
    let library = dir.join("library");
    for (path, seed) in [(EN_V1, 1), (EN_V2, 2), (CHAPTER, 40)] {
        let file = library.join(path);
        let (Some(parent), Some(name)) = (file.parent(), file.file_name()) else {
            panic!("{path}: a library path names a file in a directory");
        };
        std::fs::create_dir_all(parent).expect("the scratch library");
        let _ = cbz_pages(parent, &name.to_string_lossy(), 9, seed);
    }
    let pair = |line, a: &str, b: &str| LinePair {
        line,
        source: Source::Pr1Dev,
        a: a.to_owned(),
        b: b.to_owned(),
        truth: true,
        kind: "-".to_owned(),
        recorded: Recorded {
            score: 1.0,
            a_slots: 9,
            b_slots: 9,
        },
    };
    let tables = Tables {
        pairs: vec![
            pair(Line::Volume, EN_V1, EN_V2),
            pair(Line::ChapterInVolume, CHAPTER, EN_V1),
        ],
        readers: [EN_V1, EN_V2, CHAPTER]
            .map(|path| Reader {
                path: path.to_owned(),
                ltr: false,
            })
            .to_vec(),
        files: BTreeMap::new(),
    };
    (library, tables)
}

/// The names in `dir`, sorted; none where it does not exist.
fn listing(dir: &Path) -> Vec<String> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut names: Vec<String> = (entries.map(|entry| entry.expect("a listed entry")))
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

#[test]
fn print_dev_refuses_a_used_cache() {
    let dir = TempDir::new("print-dev-used-cache");
    let (library, tables) = scratch(&dir);
    for (planted, run) in [
        (Variant::Today, Variant::InkPage),
        (Variant::InkFile, Variant::Today),
        (Variant::JoinOnly, Variant::JoinOnly),
    ] {
        let out = dir.join(format!("{}-under-{}", planted.name(), run.name()));
        let cache = out.join("fp-cache");
        member_pages_as(&cache, &library.join(EN_V2), planted).expect("an entry to plant");
        let planted_entries = listing(&cache);
        assert_eq!(planted_entries.len(), 1, "{planted_entries:?}");
        let why = dev(&library, &out, &tables, run, STAMP).expect_err("a used cache");
        assert!(
            why.contains("fp-cache") && why.contains("would not all be its own"),
            "{why}"
        );
        assert_eq!(
            listing(&cache),
            planted_entries,
            "a page was read past the refusal"
        );
        assert_eq!(listing(&out), ["fp-cache"], "a table was written");
    }
    let fresh = dir.join("fresh");
    dev(&library, &fresh, &tables, Variant::InkPage, STAMP).expect("an unused cache runs");
    assert_eq!(listing(&fresh.join("fp-cache")).len(), 3);
    assert_eq!(listing(&fresh), ["fp-cache", "scores.tsv", "slots.tsv"]);
}

/// A strip member's row of `slots.tsv` counts its pages as the print makes
/// them, a joined strip run one, under the entries its archive lists.
#[test]
fn a_strip_members_slots_row_counts_pages_under_entries() {
    let dir = TempDir::new("print-dev-strip");
    let (library, tables) = scratch(&dir);
    let strip = strip_fixture_cbz(&dir);
    std::fs::copy(&strip, library.join(EN_V2)).expect("the strip fixture as a volume");
    let out = dir.join("out");

    dev(&library, &out, &tables, Variant::JoinOnly, STAMP).expect("the run");

    let slots = std::fs::read_to_string(out.join("slots.tsv")).expect("its slots");
    let (_, rows) = read_slots(&slots).expect("its rows");
    let row = (rows.iter().find(|row| row.path == EN_V2)).expect("the strip member's row");
    assert_eq!(
        (row.pages, row.entries, row.slots),
        (10, 24, 13),
        "ten pages over 24 entries, three of them spreads"
    );
}

#[test]
fn print_dev_refuses_a_finished_run_a_missing_member_and_an_unread_pair() {
    let dir = TempDir::new("print-dev-refusals");
    let (library, tables) = scratch(&dir);
    let done = dir.join("done");
    dev(&library, &done, &tables, Variant::JoinOnly, STAMP).expect("the first run");
    let slots = std::fs::read_to_string(done.join("slots.tsv")).expect("its slots");
    let nine = |path: &str| ReaderSlots {
        path: path.to_owned(),
        pages: 9,
        entries: 9,
        slots: 9,
    };
    assert_eq!(
        read_slots(&slots),
        Ok((
            Variant::JoinOnly,
            vec![nine(EN_V1), nine(EN_V2), nine(CHAPTER)]
        ))
    );
    let scores = std::fs::read_to_string(done.join("scores.tsv")).expect("its scores");
    let why = dev(&library, &done, &tables, Variant::JoinOnly, STAMP).expect_err("a second run");
    assert!(why.contains("scores.tsv"), "{why}");
    assert_eq!(
        std::fs::read_to_string(done.join("scores.tsv")).expect("its scores"),
        scores
    );

    let absent = "Volumes/S/S v03.cbz";
    let mut missing = Tables {
        pairs: tables.pairs.clone(),
        readers: tables.readers.clone(),
        files: BTreeMap::new(),
    };
    missing.readers.push(Reader {
        path: absent.to_owned(),
        ltr: false,
    });
    let out = dir.join("missing");
    let why =
        dev(&library, &out, &missing, Variant::JoinOnly, STAMP).expect_err("a missing member");
    assert!(why.contains(absent), "{why}");
    assert!(!out.exists(), "a page was read past the refusal");

    let mut unread = Tables {
        pairs: tables.pairs.clone(),
        readers: tables.readers.clone(),
        files: BTreeMap::new(),
    };
    unread.readers.retain(|reader| reader.path != CHAPTER);
    let out = dir.join("unread");
    let why = dev(&library, &out, &unread, Variant::JoinOnly, STAMP).expect_err("an unread pair");
    assert!(why.contains(CHAPTER), "{why}");
    assert!(!out.exists(), "a page was read past the refusal");
}

#[test]
fn a_member_that_fails_to_print_stops_the_run() {
    let dir = TempDir::new("print-dev-failed-member");
    let (library, tables) = scratch(&dir);
    std::fs::write(library.join(CHAPTER), b"not an archive").expect("a member that cannot print");
    let out = dir.join("a");
    let why = dev(&library, &out, &tables, Variant::InkPage, STAMP)
        .expect_err("a member that does not print");
    assert!(why.contains(CHAPTER) && why.contains("1 of 3"), "{why}");
    assert!(
        !out.join("scores.tsv").exists() && !out.join("slots.tsv").exists(),
        "a table was written without the member's pair"
    );
}

/// Each line's highest wrong pair as its bars file records it, from the
/// first table its bar was set on, in `Line::ALL`'s order; pack's at its bar
/// less the gap.
fn bar_pairs() -> Vec<Rescored> {
    let mut pairs: Vec<Rescored> = [Line::Volume, Line::ChapterInVolume, Line::Copy]
        .map(|line| {
            let (a, b, score) = line.recorded_wrong().expect("a pair beside the bar");
            scored(line, line.bar_setters()[0], &a, &b, false, score)
        })
        .to_vec();
    let pack = Line::Pack.today_bar() - GAP;
    pairs.push(scored(Line::Pack, Source::Pr1Dev, EN_V1, PACK, false, pack));
    pairs
}

#[test]
fn the_control_holds_each_bar_to_the_pair_its_file_records() {
    let mut rescored = bar_pairs();
    rescored.push(scored(Line::Copy, Source::O767, C001, C002, false, 0.99));
    let files = BTreeMap::from([(Source::FiveADev, "5a/dev/scores.tsv".to_owned())]);
    let (text, reproduced) = control_txt(STAMP, &rescored, &files);
    assert!(reproduced, "{text}");
    assert!(text.starts_with(STAMP), "{text}");
    assert!(
        text.contains("FiveADev\t2 pairs\t0 moved\t5a/dev/scores.tsv\n"),
        "{text}"
    );
    assert!(text.contains("O767\t1 pairs\t0 moved\t-\n"), "{text}");
    for line in Line::ALL {
        let row = (text.lines())
            .find(|row| row.starts_with(&format!("{}\t", line.name())))
            .unwrap_or_else(|| panic!("no row for {}: {text}", line.name()));
        assert!(row.ends_with("\treproduced"), "{row}");
    }

    for (k, line) in Line::ALL.into_iter().enumerate() {
        let mut moved = rescored.clone();
        moved[k].pair.recorded.score += 0.001;
        moved[k].score += 0.001;
        let (text, reproduced) = control_txt(STAMP, &moved, &files);
        assert!(!reproduced, "{}: {text}", line.name());
        let row = (text.lines())
            .find(|row| row.starts_with(&format!("{}\t", line.name())))
            .unwrap_or_else(|| panic!("no row for {}: {text}", line.name()));
        assert!(row.ends_with("\tdiffers"), "{row}");
    }

    let mut slots = rescored.clone();
    slots[0].b_slots += 1;
    let (text, reproduced) = control_txt(STAMP, &slots, &files);
    assert!(!reproduced, "{text}");
    assert!(text.contains("Pr1Dev\t2 pairs\t1 moved\t-\n"), "{text}");
    assert!(text.contains("\nmoved\tvolume\t"), "{text}");
}

#[test]
fn a_runs_tables_read_back_as_written() {
    let mut flipped = scored(Line::Copy, Source::FiveAHeldOut, C001, C002, true, 0.5);
    (flipped.score, flipped.a_slots) = (18.0 / 19.0, 25);
    let rescored = vec![
        scored(Line::Volume, Source::O340, EN_V1, EN_V2, false, 0.1 + 0.2),
        flipped,
    ];
    let text = rescore::scores_tsv(STAMP, Variant::InkFile, &rescored);
    assert_eq!(read_scores(&text), Ok((Variant::InkFile, rescored)));
    assert!(read_scores(&text.replacen("# print b", "# print B", 1)).is_err());
    assert!(read_scores(&text.replacen(STAMP, "no stamp", 1)).is_err());

    let rows = vec![ReaderSlots {
        path: EN_V1.to_owned(),
        pages: 20,
        entries: 60,
        slots: 22,
    }];
    let text = slots_tsv(STAMP, Variant::JoinOnly, &rows);
    assert_eq!(read_slots(&text), Ok((Variant::JoinOnly, rows)));
    assert!(read_slots(&text.replacen("\tentries", "", 1)).is_err());
}

/// A true pair on each line, in `Line::ALL`'s order, then the pairs today's
/// bars were recorded beside, so today's run reproduces every bar.
fn choice_pairs() -> Vec<Rescored> {
    let mut pairs = vec![
        scored(Line::Volume, Source::Pr1Dev, EN_V1, EN_V2, true, 0.95),
        scored(
            Line::ChapterInVolume,
            Source::FiveADev,
            CHAPTER,
            EN_V1,
            true,
            0.95,
        ),
        scored(Line::Copy, Source::FiveADev, C001, C002, true, 0.9),
        scored(Line::Pack, Source::Pr1Dev, EN_V1, PACK, true, 0.9),
    ];
    pairs.extend(bar_pairs());
    pairs
}

/// Four runs of `today`'s pairs: A loses the volume line's true pair, B
/// keeps every line but closes the copy pair's gate and moves v01's slots.
fn write_runs(ev: &Path, today: &[Rescored]) {
    for variant in Variant::ALL {
        let mut rescored = today.to_vec();
        let mut slots = vec![ReaderSlots {
            path: EN_V1.to_owned(),
            pages: 20,
            entries: 20,
            slots: 20,
        }];
        match variant {
            Variant::InkPage => rescored[0].score = 0.5,
            Variant::InkFile => (rescored[2].a_slots, slots[0].slots) = (7, 22),
            Variant::Today | Variant::JoinOnly => {}
        }
        let out = ev.join(variant.name());
        std::fs::create_dir_all(&out).expect("a run's directory");
        let tables = [
            ("scores.tsv", rescore::scores_tsv(STAMP, variant, &rescored)),
            ("slots.tsv", slots_tsv(STAMP, variant, &slots)),
        ];
        for (name, text) in tables {
            std::fs::write(out.join(name), text).expect("a run's table");
        }
    }
}

#[test]
fn the_choice_reads_the_four_runs_and_names_its_clause() {
    let dir = TempDir::new("print-choice");
    let ev = dir.join("dev");
    write_runs(&ev, &choice_pairs());
    assert_eq!(choice(&ev, STAMP), Ok(Choice::Chosen(Variant::InkFile)));
    let text = std::fs::read_to_string(ev.join("choice.txt")).expect("choice.txt");
    assert!(text.starts_with(STAMP), "{text}");
    assert!(
        text.contains("\nchoice: b (B is eligible and A is not)\n"),
        "{text}"
    );
    assert!(
        text.contains("\na: not eligible: volume 0 against today's 1\n"),
        "{text}"
    );
    assert!(text.contains("\nb: eligible\n"), "{text}");
    assert!(text.contains("\n  today\t1 of 1\t100.00%\n"), "{text}");
    assert!(
        text.contains(&format!("\nb\t{EN_V1}\ttoday 20\tb 22\n")),
        "{text}"
    );
    assert!(
        text.contains(&format!(
            "\nb\tcopy\tFiveADev\t{C001}\t{C002}\t20/200 -> 7/200\n"
        )),
        "{text}"
    );

    let b = std::fs::read_to_string(ev.join("b/scores.tsv")).expect("b's scores");
    std::fs::write(ev.join("a/scores.tsv"), b).expect("b's scores under a");
    let why = choice(&ev, STAMP).expect_err("a run under another print");
    assert!(why.contains("a/scores.tsv"), "{why}");
}

#[test]
fn the_choice_refuses_a_today_run_whose_bar_pair_differs() {
    let dir = TempDir::new("print-choice-control");
    let ev = dir.join("dev");
    let mut pairs = choice_pairs();
    let volume = (pairs.iter_mut())
        .find(|r| r.pair.line == Line::Volume && !r.pair.truth)
        .expect("the volume bar's pair");
    (volume.pair.recorded.score, volume.score) = (0.7, 0.7);
    write_runs(&ev, &pairs);
    assert_eq!(control(&rescore_today(&ev)), Vec::<String>::new());
    let why = choice(&ev, STAMP).expect_err("a today's run that gives the volume bar another pair");
    assert!(why.contains("today") && why.contains("volume\t"), "{why}");
    assert!(!ev.join("choice.txt").exists(), "the choice was written");
}

/// Today's pairs as `<ev>/today/scores.tsv` holds them.
fn rescore_today(ev: &Path) -> Vec<Rescored> {
    let text = std::fs::read_to_string(ev.join("today/scores.tsv")).expect("today's scores");
    read_scores(&text).expect("today's scores read back").1
}

fn freeze_tables() -> BTreeMap<Variant, String> {
    let mut rows = vec![
        scored(Line::Volume, Source::O340, "vol-a", "vol-b", true, 0.95),
        scored(Line::Copy, Source::FiveADev, "copy-a", "copy-b", true, 0.9),
        scored(Line::Copy, Source::FiveADev, "copy-c", "copy-d", true, 0.55),
        scored(Line::Copy, Source::FiveADev, "copy-e", "copy-f", false, 0.4),
    ];
    rows[0].pair.kind = "en-en".to_owned();
    rows[1].pair.kind = "official+translation".to_owned();
    rows[2].pair.kind = "official+translation".to_owned();
    rows[3].pair.kind = "wrong-only".to_owned();
    Variant::ALL
        .into_iter()
        .map(|variant| {
            let mut run = rows.clone();
            match variant {
                Variant::InkPage => run[0].score = 0.5,
                Variant::InkFile => {
                    run[1].score = 0.75;
                    run[2].score = 0.74;
                    run[3].score = 0.6;
                }
                Variant::Today | Variant::JoinOnly => {}
            }
            (variant, rescore::scores_tsv(STAMP, variant, &run))
        })
        .collect()
}

#[test]
fn the_frozen_files_are_what_the_dev_scores_derive() {
    use super::super::volume_test::bar::sha256_hex;
    use serde_json::{Value, json};

    let dev = freeze_tables();
    let members = [new_member(
        "volume.cbz",
        "fixture",
        NewKind::Volume,
        Some("1"),
    )];
    let (bars, prediction) = super::freeze::frozen_texts(&dev, &members).expect("freeze texts");
    let bars: Value = serde_json::from_str(&bars).expect("bars JSON");
    let prediction: Value = serde_json::from_str(&prediction).expect("prediction JSON");
    assert_eq!(bars["print"], "b");
    assert_eq!(bars["gap"], 0.15);
    assert_eq!(bars["members_sha256"], name_digest(&members));
    for (variant, text) in &dev {
        assert_eq!(bars["dev_scores_sha256"][variant.name()], sha256_hex(text));
    }
    assert_eq!(
        bars["lines"],
        json!({
            "volume": {"bar": 0.87, "kept": true, "highest_wrong": null},
            "chapter-in-volume": {"bar": 0.9, "kept": true, "highest_wrong": null},
            "copy": {"bar": 0.75, "kept": false, "highest_wrong": ["copy-e", "copy-f", 0.6]},
            "pack": {"bar": 0.495_655_848_546_315_06, "kept": true, "highest_wrong": null}
        })
    );
    assert_eq!(
        prediction,
        json!({
            "print": "b",
            "lines": {
                "volume": {"wrong_at_bar": 0, "shares": {"en-en": {"at_bar": 1, "of": 1}},
                           "built_in": ["neighbour", "other adaptation", "spin-off"]},
                "chapter-in-volume": {"wrong_at_bar": 0, "shares": {},
                                      "built_in": ["partner", "newer than any volume"]},
                "copy": {"wrong_at_bar": 0, "shares": {"official+translation": {"at_bar": 1, "of": 2}},
                         "built_in": ["partner", "same number, other series"]},
                "pack": {"wrong_at_bar": 0, "shares": {}, "built_in": ["other game", "not inside"]}
            }
        })
    );
}

fn freeze_fixture(
    dir: &TempDir,
    dev: &BTreeMap<Variant, String>,
    recorded: &str,
) -> (PathBuf, PathBuf) {
    let evidence = dir.join("dev");
    for (variant, text) in dev {
        let run = evidence.join(variant.name());
        std::fs::create_dir_all(&run).expect("fixture run directory");
        std::fs::write(run.join("scores.tsv"), text).expect("fixture scores");
    }
    std::fs::write(evidence.join("choice.txt"), recorded).expect("fixture choice");
    let out = dir.join("out");
    std::fs::create_dir(&out).expect("freeze output directory");
    (evidence, out)
}

const RECORDED_CHOICE_B: &str = "# fixture\n\nchoice: b (B is eligible and A is not)\n";

fn freeze_tables_with_control() -> BTreeMap<Variant, String> {
    let mut dev = freeze_tables();
    for (&variant, text) in &mut dev {
        let (_, mut rows) = read_scores(text).unwrap();
        rows.extend(bar_pairs());
        *text = rescore::scores_tsv(STAMP, variant, &rows);
    }
    dev
}

fn record_freeze_choice(ev: &Path) -> String {
    for variant in Variant::ALL {
        std::fs::write(
            ev.join(variant.name()).join("slots.tsv"),
            slots_tsv(STAMP, variant, &[]),
        )
        .unwrap();
    }
    assert_eq!(choice(ev, STAMP), Ok(Choice::Chosen(Variant::InkFile)));
    std::fs::read_to_string(ev.join("choice.txt")).unwrap()
}

#[test]
fn the_freeze_writes_both_files_from_the_dev_scores() {
    let dir = TempDir::new("print-freeze");
    let dev = freeze_tables_with_control();
    let (ev, out) = freeze_fixture(&dir, &dev, "");
    let recorded = record_freeze_choice(&ev);
    super::freeze::write(&ev, &out, &[]).expect("freeze");
    let (bars, prediction) = super::freeze::frozen_texts(&dev, &[]).expect("derived texts");
    assert_eq!(
        std::fs::read_to_string(out.join("bars.json")).unwrap(),
        bars
    );
    assert_eq!(
        std::fs::read_to_string(out.join("prediction.json")).unwrap(),
        prediction
    );
    assert_eq!(
        std::fs::read_to_string(ev.join("choice.txt")).unwrap(),
        recorded
    );
}

#[test]
fn the_freeze_refuses_a_stale_bar_even_if_the_recorded_print_still_wins() {
    let dir = TempDir::new("print-freeze-stale-bar");
    let dev = freeze_tables_with_control();
    let (ev, out) = freeze_fixture(&dir, &dev, "");
    let recorded = record_freeze_choice(&ev);
    assert!(recorded.contains("\n  b\tbar 0.75\tset again\thighest wrong 0.6 copy-e and copy-f"));

    let variant = Variant::InkFile;
    let (_, mut rows) = read_scores(&dev[&variant]).unwrap();
    rows[3].score = 0.595;
    std::fs::write(
        ev.join("b/scores.tsv"),
        rescore::scores_tsv(STAMP, variant, &rows),
    )
    .unwrap();

    let why = super::freeze::write(&ev, &out, &[]).expect_err("stale copy bar");
    assert!(why.contains("choice.txt") && why.contains("copy"), "{why}");
    assert!(listing(&out).is_empty());
    assert_eq!(
        std::fs::read_to_string(ev.join("choice.txt")).unwrap(),
        recorded
    );
}

#[test]
fn the_freeze_refuses_a_changed_today_score_even_if_the_choice_and_bars_stand() {
    let dir = TempDir::new("print-freeze-today-control");
    let dev = freeze_tables_with_control();
    let (ev, out) = freeze_fixture(&dir, &dev, "");
    let recorded = record_freeze_choice(&ev);

    let variant = Variant::Today;
    let (_, mut rows) = read_scores(&dev[&variant]).unwrap();
    rows[0].score = 0.94;
    std::fs::write(
        ev.join("today/scores.tsv"),
        rescore::scores_tsv(STAMP, variant, &rows),
    )
    .unwrap();

    let why = super::freeze::write(&ev, &out, &[]).expect_err("today's control differs");
    assert!(
        why.contains("today") && why.contains("reproduce") && why.contains("vol-a"),
        "{why}"
    );
    assert!(listing(&out).is_empty());
    assert_eq!(
        std::fs::read_to_string(ev.join("choice.txt")).unwrap(),
        recorded
    );
}

#[test]
fn the_freeze_refuses_if_either_output_already_exists() {
    for (existing, other) in [
        ("bars.json", "prediction.json"),
        ("prediction.json", "bars.json"),
    ] {
        let dir = TempDir::new("print-freeze-existing");
        let (ev, out) = freeze_fixture(&dir, &freeze_tables(), RECORDED_CHOICE_B);
        std::fs::write(out.join(existing), "already frozen").unwrap();
        let why = super::freeze::write(&ev, &out, &[]).expect_err("existing freeze file");
        assert!(why.contains(existing) && why.contains("already"), "{why}");
        assert_eq!(
            std::fs::read_to_string(out.join(existing)).unwrap(),
            "already frozen"
        );
        assert!(!out.join(other).exists());
    }
}

#[test]
fn the_freeze_refuses_a_missing_ambiguous_or_different_recorded_choice() {
    for recorded in [
        "# fixture\n",
        "# fixture\nchoice: a (another result)\n",
        "# fixture\nchoice: b (one result)\nchoice: a (another result)\n",
    ] {
        let dir = TempDir::new("print-freeze-choice");
        let (ev, out) = freeze_fixture(&dir, &freeze_tables_with_control(), recorded);
        let why = super::freeze::write(&ev, &out, &[]).expect_err("bad recorded choice");
        assert!(why.contains("choice.txt"), "{why}");
        assert_eq!(
            std::fs::read_to_string(ev.join("choice.txt")).unwrap(),
            recorded
        );
        assert!(listing(&out).is_empty());
    }
}

#[test]
fn the_freeze_refuses_when_no_print_is_eligible() {
    let dir = TempDir::new("print-freeze-none");
    let mut dev = freeze_tables_with_control();
    for variant in [Variant::InkFile, Variant::JoinOnly] {
        let (_, mut rows) = read_scores(&dev[&variant]).unwrap();
        rows[0].score = 0.5;
        dev.insert(variant, rescore::scores_tsv(STAMP, variant, &rows));
    }
    let (ev, out) = freeze_fixture(
        &dir,
        &dev,
        "# fixture\nchoice: none (no print is eligible)\n",
    );
    let why = super::freeze::write(&ev, &out, &[]).expect_err("no eligible print");
    assert!(why.contains("no print is eligible"), "{why}");
    assert!(listing(&out).is_empty());
}

#[test]
fn the_freeze_refuses_when_the_chosen_print_has_a_line_without_a_bar() {
    let dir = TempDir::new("print-freeze-no-bar");
    let mut dev = freeze_tables_with_control();
    // Neither print brought a true pack pair, so B stays eligible when its bar exceeds 1.
    for (variant, text) in &mut dev {
        let (_, mut rows) = read_scores(text).unwrap();
        let mut wrong = scored(Line::Pack, Source::Pr1Dev, "single", "pack", false, 0.2);
        if *variant == Variant::InkFile {
            wrong.score = 0.9;
        }
        rows.push(wrong);
        *text = rescore::scores_tsv(STAMP, *variant, &rows);
    }
    let (ev, out) = freeze_fixture(&dir, &dev, RECORDED_CHOICE_B);
    let why = super::freeze::write(&ev, &out, &[]).expect_err("no pack bar");
    assert!(why.contains("b has no bar on pack"), "{why}");
    assert!(listing(&out).is_empty());
}

#[test]
fn the_freeze_refuses_dev_runs_of_different_pairs() {
    let dir = TempDir::new("print-freeze-different-pairs");
    let mut dev = freeze_tables();
    let (_, mut rows) = read_scores(&dev[&Variant::InkFile]).unwrap();
    rows[0].pair.a = "other-vol".to_owned();
    dev.insert(
        Variant::InkFile,
        rescore::scores_tsv(STAMP, Variant::InkFile, &rows),
    );
    let (ev, out) = freeze_fixture(&dir, &dev, RECORDED_CHOICE_B);
    let why = super::freeze::write(&ev, &out, &[]).expect_err("mismatched dev pairs");
    assert!(
        why.contains("b/scores.tsv") && why.contains("not the pairs"),
        "{why}"
    );
    assert!(listing(&out).is_empty());
}

/// A member of the new material as its name gives it, with no truth.
fn new_member(path: &str, series: &str, kind: NewKind, number: Option<&str>) -> NewMember {
    NewMember {
        path: path.to_owned(),
        series: series.to_owned(),
        kind,
        number: number.map(str::to_owned),
        part: None,
        family: family(path).to_owned(),
        ltr: false,
        holds: Vec::new(),
        in_volume: None,
        after_volumes: false,
        truth: None,
        holds_truth: None,
    }
}

/// An English volume, named as the NAS names one.
fn new_volume(dir: &str, series: &str, number: &str) -> NewMember {
    let path = format!("Volumes/{dir}/{dir} v{number}.cbz");
    new_member(&path, series, NewKind::Volume, Some(number))
}

/// A Japanese volume, named as the staged originals are.
fn new_raw(dir: &str, series: &str, number: &str) -> NewMember {
    let path = format!("Raw/{dir}/{dir} - v{number} (raw).cbz");
    new_member(&path, series, NewKind::Raw, Some(number))
}

/// A whole chapter from `source`, with its translator's prefix on its name.
fn new_chapter(source: &str, dir: &str, series: &str, prefix: &str, number: &str) -> NewMember {
    let path = format!("Chapters/Titletree/mangas/{source}/{dir}/{prefix}_Chapter {number}.cbz");
    new_member(&path, series, NewKind::Chapter, Some(number))
}

/// One part of a chapter Mossyharbour cut into parts.
fn new_part(dir: &str, series: &str, number: &str, part: u32) -> NewMember {
    let path =
        format!("Chapters/Titletree/mangas/Mossyharbour (EN)/{dir}/Chapter {number}.{part}.cbz");
    NewMember {
        part: Some(part),
        ..new_member(&path, series, NewKind::Chapter, Some(number))
    }
}

/// A held pair as (a, b, truth, kind, built-in).
type Held<'a> = (
    &'a str,
    &'a str,
    Option<bool>,
    &'a str,
    Option<&'static str>,
);

/// The pairs on `line`, sorted.
fn held_on(pairs: &[HeldPair], line: Line) -> Vec<Held<'_>> {
    let mut on: Vec<Held<'_>> = (pairs.iter())
        .filter(|p| p.line == line)
        .map(|p| {
            (
                p.a.as_str(),
                p.b.as_str(),
                p.truth,
                p.kind.as_str(),
                p.built_in,
            )
        })
        .collect();
    on.sort_unstable();
    on
}

/// `held` with each pair's two paths in order, for a line that pairs
/// members of one kind and so has no side of its own for either.
fn unordered(held: Vec<Held<'_>>) -> Vec<Held<'_>> {
    let mut held: Vec<Held<'_>> = (held.into_iter())
        .map(|(a, b, truth, kind, built_in)| {
            let (a, b) = if a <= b { (a, b) } else { (b, a) };
            (a, b, truth, kind, built_in)
        })
        .collect();
    held.sort_unstable();
    held
}

fn sorted(mut held: Vec<Held<'_>>) -> Vec<Held<'_>> {
    held.sort_unstable();
    held
}

const JJK: &str = "Jujutsu Kaisen";
const JJK_0_VOLUME: &str = "Volumes/Jujutsu Kaisen 0/Jujutsu Kaisen 0.cbz";
const MARSHFEN: &str = "MarshFen (EN)";
const CIRVOX: &str = "Cirvox (Understory) (ALL)";

#[test]
fn a_raw_volume_is_true_against_its_number_and_wrong_against_its_neighbours() {
    let originals = ["00", "01", "02"].map(|n| new_raw(JJK, JUJUTSU_KAISEN, n));
    let zero = new_member(JJK_0_VOLUME, JUJUTSU_KAISEN_0, NewKind::Volume, None);
    let english = ["01", "02", "03"].map(|n| new_volume(JJK, JUJUTSU_KAISEN, n));
    let members: Vec<NewMember> = (originals.iter().chain([&zero]).chain(&english))
        .cloned()
        .collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let raw_en: Vec<Held<'_>> = (held_on(&pairs, Line::Volume).into_iter())
        .filter(|p| p.3 == "raw-en")
        .collect();
    let [r0, r1, r2] = originals.each_ref().map(|m| m.path.as_str());
    let [e1, e2, e3] = english.each_ref().map(|m| m.path.as_str());
    let (right, next) = ((Some(true), None), (Some(false), Some("neighbour")));
    let expected = [
        (r0, JJK_0_VOLUME, right),
        (r0, e1, next),
        (r1, JJK_0_VOLUME, next),
        (r1, e1, right),
        (r1, e2, next),
        (r2, e1, next),
        (r2, e2, right),
        (r2, e3, next),
    ]
    .map(|(a, b, (truth, built_in))| (a, b, truth, "raw-en", built_in));
    assert_eq!(raw_en, sorted(expected.to_vec()));
    assert!(
        !(pairs.iter()).any(|p| (p.a == r1 && p.b == e3) || (p.a == e3 && p.b == r1)),
        "raw v01 is paired with English v03"
    );
}

#[test]
fn a_chapter_is_true_only_in_the_volume_its_truth_names() {
    let volumes = ["03", "04", "05"].map(|n| new_volume("Akane-banashi", AKANE_BANASHI, n));
    let in_v04 = |mut chapter: NewMember| {
        chapter.in_volume = Some(volumes[1].path.clone());
        chapter.truth = Some("contents".to_owned());
        chapter
    };
    let whole = in_v04(new_chapter(
        MARSHFEN,
        "Akane-banashi",
        AKANE_BANASHI,
        "Official",
        "30",
    ));
    let part = in_v04(new_part("Akane-banashi", AKANE_BANASHI, "30", 2));
    let members: Vec<NewMember> = (volumes.iter().chain([&whole, &part])).cloned().collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let mut expected = Vec::new();
    for (chapter, kind) in [
        (&whole, "official in volume"),
        (&part, "mossyharbour in volume"),
    ] {
        for (volume, truth) in volumes.iter().zip([false, true, false]) {
            expected.push((
                chapter.path.as_str(),
                volume.path.as_str(),
                Some(truth),
                kind,
                None,
            ));
        }
    }
    assert_eq!(held_on(&pairs, Line::ChapterInVolume), sorted(expected));
}

#[test]
fn a_chapter_newer_than_any_volume_is_wrong_against_all() {
    let volumes = ["01", "02"].map(|n| new_volume("Akane-banashi", AKANE_BANASHI, n));
    let mut chapter = new_chapter(MARSHFEN, "Akane-banashi", AKANE_BANASHI, "Official", "228");
    chapter.after_volumes = true;
    chapter.truth = Some("name".to_owned());
    let members: Vec<NewMember> = (volumes.iter().chain([&chapter])).cloned().collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let newer = (
        Some(false),
        "official in volume",
        Some("newer than any volume"),
    );
    let expected: Vec<Held<'_>> = (volumes.iter())
        .map(|v| {
            (
                chapter.path.as_str(),
                v.path.as_str(),
                newer.0,
                newer.1,
                newer.2,
            )
        })
        .collect();
    assert_eq!(held_on(&pairs, Line::ChapterInVolume), sorted(expected));
}

#[test]
fn a_partner_series_chapter_is_wrong_against_the_other_series_volumes() {
    let zero = new_member(JJK_0_VOLUME, JUJUTSU_KAISEN_0, NewKind::Volume, None);
    let main = ["01", "02"].map(|n| new_volume(JJK, JUJUTSU_KAISEN, n));
    let kimetsu = new_volume("Kimetsu no Yaiba", KIMETSU_NO_YAIBA, "01");
    let goblin = new_volume("Goblin Slayer", GOBLIN_SLAYER, "01");
    let zero_c1 = new_chapter(
        MARSHFEN,
        "Jujutsu Kaisen 0",
        JUJUTSU_KAISEN_0,
        "Official",
        "1",
    );
    let main_c1 = new_chapter(MARSHFEN, JJK, JUJUTSU_KAISEN, "Official", "1");
    let year_one_c1 = new_chapter(
        MARSHFEN,
        "Goblin Slayer Year One",
        YEAR_ONE,
        "Official",
        "1",
    );
    let members: Vec<NewMember> = ([&zero, &main[0], &main[1], &kimetsu, &goblin].into_iter())
        .chain([&zero_c1, &main_c1, &year_one_c1])
        .cloned()
        .collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let (waits, partner) = ((None, None), (Some(false), Some("partner")));
    let [m1, m2] = main.each_ref().map(|m| m.path.as_str());
    let expected = [
        (&zero_c1, JJK_0_VOLUME, waits),
        (&zero_c1, m1, partner),
        (&zero_c1, m2, partner),
        (&main_c1, JJK_0_VOLUME, partner),
        (&main_c1, m1, waits),
        (&main_c1, m2, waits),
        (&year_one_c1, goblin.path.as_str(), partner),
    ]
    .map(|(c, v, (truth, built_in))| (c.path.as_str(), v, truth, "official in volume", built_in));
    assert_eq!(
        held_on(&pairs, Line::ChapterInVolume),
        sorted(expected.to_vec())
    );
}

#[test]
fn a_chapter_without_truth_leaves_its_pairs_waiting() {
    let volumes = ["01", "02"].map(|n| new_volume(JJK, JUJUTSU_KAISEN, n));
    let whole = new_chapter(CIRVOX, JJK, JUJUTSU_KAISEN, "TQZ Scans", "1");
    let part = new_part(JJK, JUJUTSU_KAISEN, "1", 1);
    let members: Vec<NewMember> = (volumes.iter().chain([&whole, &part])).cloned().collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let on = held_on(&pairs, Line::ChapterInVolume);
    assert_eq!(on.len(), 4, "{on:?}");
    for (chapter, volume, truth, _, built_in) in on {
        assert_eq!((truth, built_in), (None, None), "{chapter} in {volume}");
    }
}

#[test]
fn copies_pair_whole_chapters_of_one_number() {
    let official = new_chapter(MARSHFEN, JJK, JUJUTSU_KAISEN, "Official", "1");
    let tqz = new_chapter(CIRVOX, JJK, JUJUTSU_KAISEN, "TQZ Scans", "1");
    let part = new_part(JJK, JUJUTSU_KAISEN, "1", 1);
    let next = new_chapter(MARSHFEN, JJK, JUJUTSU_KAISEN, "Official", "2");
    let zero = new_chapter(
        MARSHFEN,
        "Jujutsu Kaisen 0",
        JUJUTSU_KAISEN_0,
        "Official",
        "1",
    );
    let kimetsu = new_chapter(
        MARSHFEN,
        "Kimetsu no Yaiba",
        KIMETSU_NO_YAIBA,
        "Official",
        "1",
    );
    let kusuriya = new_chapter(MARSHFEN, "Kusuriya", KUSURIYA, "Official", "054");
    let maomao = new_chapter(
        MARSHFEN,
        "Maomao's Notes",
        MAOMAOS_NOTES,
        "MANGA Plus",
        "54",
    );
    let members = [
        &official, &tqz, &part, &next, &zero, &kimetsu, &kusuriya, &maomao,
    ]
    .map(Clone::clone);
    let pairs = held_pairs(&members).expect("the pairs");
    let (same, partner, other) = (
        (Some(true), None),
        (Some(false), Some("partner")),
        (Some(false), Some("same number, other series")),
    );
    let expected = [
        (&official, &tqz, "official+translation", same),
        (&official, &zero, "official+official", partner),
        (&tqz, &zero, "official+translation", partner),
        (&official, &kimetsu, "official+official", other),
        (&tqz, &kimetsu, "official+translation", other),
        (&zero, &kimetsu, "official+official", other),
        (&kusuriya, &maomao, "mangaplus+official", partner),
    ]
    .map(|(a, b, kind, (truth, built_in))| {
        (a.path.as_str(), b.path.as_str(), truth, kind, built_in)
    });
    let copies = held_on(&pairs, Line::Copy);
    assert_eq!(unordered(copies.clone()), unordered(expected.to_vec()));
    assert!(
        !(copies.iter()).any(|p| p.0 == part.path || p.1 == part.path),
        "a part is on the copy line"
    );
}

#[test]
fn an_omnibus_holds_only_the_singles_its_truth_lists() {
    let zelda = "The Legend of Zelda";
    let singles = ["03", "04", "09"].map(|n| new_volume(zelda, ZELDA, n));
    let legendary = NewMember {
        holds: vec![singles[0].path.clone(), singles[2].path.clone()],
        ..new_member(
            "Volumes/The Legend of Zelda (Legendary Edition)/The Legend of Zelda - Legendary Edition v03.cbz",
            ZELDA_LEGENDARY,
            NewKind::Omnibus,
            Some("03"),
        )
    };
    let members: Vec<NewMember> = (singles.iter().chain([&legendary])).cloned().collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let expected = (singles.iter().zip([None, Some("other game"), None]))
        .map(|(single, built_in)| {
            let truth = Some(built_in.is_none());
            (
                single.path.as_str(),
                legendary.path.as_str(),
                truth,
                "pack",
                built_in,
            )
        })
        .collect();
    assert_eq!(held_on(&pairs, Line::Pack), sorted(expected));
}

#[test]
fn an_omnibus_without_its_contents_waits_for_its_truth() {
    let singles = ["01", "02", "03"].map(|n| new_volume("Inisharu Di", INITIAL_D, n));
    let omnibus = new_member(
        "Volumes/Inisharu Di (Omnibus Edition)/Inisharu Di (Omnibus Edition) v01.cbz",
        INITIAL_D_OMNIBUS,
        NewKind::Omnibus,
        Some("01"),
    );
    let members: Vec<NewMember> = (singles.iter().chain([&omnibus])).cloned().collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let waiting: Vec<Held<'_>> = (singles.iter())
        .map(|s| (s.path.as_str(), omnibus.path.as_str(), None, "pack", None))
        .collect();
    assert_eq!(held_on(&pairs, Line::Pack), sorted(waiting));

    let mut members = members;
    members[3].holds_truth = Some(vec![singles[0].path.clone(), singles[1].path.clone()]);
    let pairs = held_pairs(&members).expect("the pairs");
    let judged = (singles.iter().zip([None, None, Some("not inside")]))
        .map(|(s, built_in)| {
            let truth = Some(built_in.is_none());
            (
                s.path.as_str(),
                omnibus.path.as_str(),
                truth,
                "pack",
                built_in,
            )
        })
        .collect();
    assert_eq!(held_on(&pairs, Line::Pack), sorted(judged));
}

#[test]
fn a_spin_off_volume_is_wrong_against_every_main_volume() {
    let gakuen = ["01", "02"].map(|n| new_volume("Kimetsu Gakuen", KIMETSU_GAKUEN, n));
    let main = ["01", "02", "03"].map(|n| new_volume("Kimetsu no Yaiba", KIMETSU_NO_YAIBA, n));
    let members: Vec<NewMember> = (gakuen.iter().chain(&main)).cloned().collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let mut expected = Vec::new();
    for spin_off in &gakuen {
        for volume in &main {
            let (a, b) = (spin_off.path.as_str(), volume.path.as_str());
            expected.push((a, b, Some(false), "en-en", Some("spin-off")));
        }
    }
    assert_eq!(expected.len(), 6);
    assert_eq!(
        unordered(held_on(&pairs, Line::Volume)),
        unordered(expected)
    );
}

#[test]
fn an_other_adaptation_raw_is_wrong_against_its_number() {
    let raw = new_raw(
        "Kusuriya no Hitorigoto - Nazotoki Techou",
        MAOMAOS_NOTES,
        "02",
    );
    let english = ["01", "02", "03", "04"].map(|n| new_volume("Kusuriya", KUSURIYA, n));
    let members: Vec<NewMember> = ([&raw].into_iter().chain(&english)).cloned().collect();
    let pairs = held_pairs(&members).expect("the pairs");
    let expected = (english[..3].iter())
        .map(|v| {
            (
                raw.path.as_str(),
                v.path.as_str(),
                Some(false),
                "raw-en",
                Some("other adaptation"),
            )
        })
        .collect();
    assert_eq!(held_on(&pairs, Line::Volume), sorted(expected));
}

#[test]
fn chapters_in_page_names_reads_the_kusuriya_form() {
    let entries = [
        "c069 (v14) - p001.jpg",
        "c069 (v14) - p002.jpg",
        "c070 (v14) - p000.jpg",
    ]
    .map(str::to_owned);
    assert_eq!(chapters_in_page_names(&entries), ["069", "070"]);

    let titled = [
        "Kusuriya v14/Kusuriya - c071 (v14) - p001 [Digital].jpg",
        "Kusuriya v14/cover.jpg",
        "Kusuriya v14/c072 - p001.jpg",
    ]
    .map(str::to_owned);
    assert_eq!(chapters_in_page_names(&titled), ["071"]);
}

/// The held-out run refuses members the frozen digest does not cover, so an
/// edit to a committed name that leaves the digest behind fails here first.
#[test]
fn the_frozen_bars_digest_the_committed_members() {
    let members: Vec<NewMember> =
        serde_json::from_str(include_str!("members.json")).expect("members.json parses");
    assert_eq!(
        super::freeze::frozen_print().members_sha256,
        name_digest(&members),
        "members_sha256"
    );
}

/// A member's field, by name, and a change to it.
type FieldChange = (&'static str, fn(&mut NewMember));

#[test]
fn the_name_digest_ignores_truth_and_nothing_else() {
    let single = new_volume("Inisharu Di", INITIAL_D, "01");
    let omnibus = NewMember {
        holds: vec![single.path.clone()],
        ..new_member(
            "Volumes/Inisharu Di (Omnibus Edition)/v01.cbz",
            INITIAL_D_OMNIBUS,
            NewKind::Omnibus,
            Some("01"),
        )
    };
    let members = [omnibus, single];
    let digest = name_digest(&members);
    let changed = |change: fn(&mut NewMember)| {
        let mut members = members.clone();
        change(&mut members[0]);
        name_digest(&members)
    };
    let truths: [FieldChange; 4] = [
        ("in_volume", |m| m.in_volume = Some("X v01.cbz".to_owned())),
        ("after_volumes", |m| m.after_volumes = true),
        ("truth", |m| m.truth = Some("contents".to_owned())),
        ("holds_truth", |m| m.holds_truth = Some(Vec::new())),
    ];
    for (field, change) in truths {
        assert_eq!(changed(change), digest, "{field} moved the digest");
    }
    let names: [FieldChange; 8] = [
        ("path", |m| m.path.push('x')),
        ("series", |m| m.series = INITIAL_D.to_owned()),
        ("kind", |m| m.kind = NewKind::Volume),
        ("number", |m| m.number = Some("1".to_owned())),
        ("part", |m| m.part = Some(1)),
        ("family", |m| m.family = "raw".to_owned()),
        ("ltr", |m| m.ltr = true),
        ("holds", |m| m.holds.clear()),
    ];
    for (field, change) in names {
        assert_ne!(changed(change), digest, "{field} kept the digest");
    }
}

#[test]
fn a_truth_that_names_what_its_member_cannot_hold_is_refused() {
    let jjk = new_volume(JJK, JUJUTSU_KAISEN, "01");
    let kimetsu = new_volume("Kimetsu no Yaiba", KIMETSU_NO_YAIBA, "01");
    let chapter = new_chapter(MARSHFEN, JJK, JUJUTSU_KAISEN, "Official", "1");
    let refused = |change: &dyn Fn(&mut Vec<NewMember>)| {
        let mut members = vec![jjk.clone(), kimetsu.clone(), chapter.clone()];
        change(&mut members);
        held_pairs(&members).expect_err("a truth no member can give")
    };
    let why = refused(&|m| m[2].in_volume = Some(kimetsu.path.clone()));
    assert!(
        why.contains(&chapter.path) && why.contains(&kimetsu.path),
        "{why}"
    );
    let why = refused(&|m| {
        m[2].in_volume = Some(jjk.path.clone());
        m[2].after_volumes = true;
    });
    assert!(why.contains(&chapter.path), "{why}");
    let why = refused(&|m| m[1].series = "kimetsu".to_owned());
    assert!(why.contains("\"kimetsu\""), "{why}");
    let why = refused(&|m| {
        m[0].kind = NewKind::Raw;
        m[0].number = None;
    });
    assert!(why.contains(&jjk.path), "{why}");
    let why = refused(&|m| {
        m[0].kind = NewKind::Raw;
        m[0].number = Some("one".to_owned());
    });
    assert!(why.contains(&jjk.path) && why.contains("one"), "{why}");
    let why = refused(&|m| {
        let mut omnibus = new_member(
            "Volumes/Z/Z v01.cbz",
            ZELDA_LEGENDARY,
            NewKind::Omnibus,
            None,
        );
        omnibus.holds = vec![jjk.path.clone()];
        m.push(omnibus);
    });
    assert!(why.contains(&jjk.path), "{why}");
}

/// A staged directory's row, read right to left.
fn dir_row(dir: &'static str, series: &'static str, kind: NewKind) -> DirRow {
    DirRow {
        dir,
        series,
        kind,
        ltr: false,
    }
}

/// A drafted member's name fields on one line: series, kind, number, part
/// and family, then `ltr` when it reads left to right.
fn read_as(m: &NewMember) -> String {
    let number = m.number.as_deref().unwrap_or("-");
    let part = m
        .part
        .map_or_else(|| "-".to_owned(), |part| part.to_string());
    let ltr = if m.ltr { " ltr" } else { "" };
    format!(
        "{} {:?} {number} {part} {}{ltr}",
        m.series, m.kind, m.family
    )
}

const JJK_CIRVOX: &str = "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Jujutsu Kaisen";

#[test]
fn draft_reads_each_name_by_its_directory_row() {
    let rows = [
        dir_row(JJK_CIRVOX, JUJUTSU_KAISEN, NewKind::Chapter),
        dir_row("Raw/Jujutsu Kaisen", JUJUTSU_KAISEN, NewKind::Raw),
        dir_row("Volumes/Jujutsu Kaisen", JUJUTSU_KAISEN, NewKind::Volume),
        DirRow {
            ltr: true,
            ..dir_row(
                "Volumes/Jujutsu Kaisen 0",
                JUJUTSU_KAISEN_0,
                NewKind::Volume,
            )
        },
    ];
    let chapter = |name: &str| format!("{JJK_CIRVOX}/{name}");
    let paths = [
        chapter("TQZ Scans_Chapter 1.cbz"),
        chapter("Official_Vol.1 Ch.002 - Ryomen Sukuna.cbz"),
        chapter("Mossyharbour_Chapter 3.2.cbz"),
        chapter("TQZ Scans_Chapter 10.50.cbz"),
        chapter("Official_Oneshot.cbz"),
        chapter("TQZ Scans_Chapter 4-5.cbz"),
        chapter("cover.jpg"),
        "Raw/Jujutsu Kaisen/Jujutsu Kaisen - v00 (raw).cbz".to_owned(),
        "Raw/Jujutsu Kaisen/Jujutsu Kaisen (raw).cbz".to_owned(),
        "Volumes/Jujutsu Kaisen/Jujutsu Kaisen v01 (2019) (Digital).cbz".to_owned(),
        "Volumes/Jujutsu Kaisen 0/Jujutsu Kaisen 0 (2021) (Digital).cbz".to_owned(),
        "Volumes/Kimetsu no Yaiba/Kimetsu no Yaiba v01.cbz".to_owned(),
        chapter("Jujutsu Kaisen - c065_extra (2020).cbz"),
        chapter("TQZ Scans_Chapter 66 Extra.cbz"),
    ];
    let (members, unread) = draft_from(&rows, &paths);
    let at = |k: usize| paths[k].as_str();
    let read: Vec<(&str, String)> = (members.iter())
        .map(|m| (m.path.as_str(), read_as(m)))
        .collect();
    let expected = [
        (at(0), "jujutsu-kaisen Chapter 1 - translation"),
        (at(1), "jujutsu-kaisen Chapter 002 - official"),
        (at(2), "jujutsu-kaisen Chapter 3 2 mossyharbour"),
        (at(3), "jujutsu-kaisen Chapter 10.50 - translation"),
        (at(7), "jujutsu-kaisen Raw 00 - raw"),
        (at(9), "jujutsu-kaisen Volume 01 - volume"),
        (at(10), "jujutsu-kaisen-0 Volume - - volume ltr"),
    ];
    assert_eq!(read, expected.map(|(path, read)| (path, read.to_owned())));
    assert_eq!(
        unread,
        [
            format!("{}: no chapter number", at(4)),
            format!("{}: no chapter number", at(5)),
            format!("{}: not an archive", at(6)),
            format!("{}: no volume number", at(8)),
            format!("{}: no row names its directory", at(11)),
            format!("{}: an extra, which its number does not place", at(12)),
            format!("{}: an extra, which its number does not place", at(13)),
        ]
    );
    let no_truth = |m: &NewMember| {
        m.holds.is_empty()
            && m.in_volume.is_none()
            && !m.after_volumes
            && m.truth.is_none()
            && m.holds_truth.is_none()
    };
    assert!(members.iter().all(no_truth), "a draft holds a truth");
}

#[test]
fn draft_names_a_path_no_row_places() {
    let path = "Elsewhere/Elsewhere v01.cbz".to_owned();
    let (members, unread) = draft(std::slice::from_ref(&path));
    assert!(members.is_empty(), "{members:?}");
    assert_eq!(unread, [format!("{path}: no row names its directory")]);
}

const ZELDA_DIR: &str = "Volumes/The Legend of Zelda";
const LEGENDARY_DIR: &str = "Volumes/The Legend of Zelda (Legendary Edition)";

fn omnibus_rows() -> [DirRow; 4] {
    [
        dir_row(ZELDA_DIR, ZELDA, NewKind::Volume),
        dir_row(LEGENDARY_DIR, ZELDA_LEGENDARY, NewKind::Omnibus),
        dir_row("Volumes/Inisharu Di", INITIAL_D, NewKind::Volume),
        dir_row(
            "Volumes/Inisharu Di (Omnibus Edition)",
            INITIAL_D_OMNIBUS,
            NewKind::Omnibus,
        ),
    ]
}

fn zelda_single(name: &str) -> String {
    format!("{ZELDA_DIR}/The Legend of Zelda {name}.cbz")
}

fn zelda_legendary(name: &str) -> String {
    format!("{LEGENDARY_DIR}/The Legend of Zelda - Legendary Edition {name}.cbz")
}

#[test]
fn an_omnibus_holds_the_singles_its_name_titles() {
    let paths = [
        zelda_single("v01 - Ocarina of Time Part 1 (2008) (Digital)"),
        zelda_single("v02 - Ocarina of Time Part 2"),
        zelda_single("v03 - Majora's Mask"),
        zelda_single("v09 - A Link to the Past"),
        zelda_legendary("v01 - Ocarina of Time"),
        zelda_legendary("v03 - Majora's Mask & A Link to the Past"),
        "Volumes/Inisharu Di/Inisharu Di v01.cbz".to_owned(),
        "Volumes/Inisharu Di/Inisharu Di v02.cbz".to_owned(),
        "Volumes/Inisharu Di (Omnibus Edition)/Inisharu Di (Omnibus Edition) v01.cbz".to_owned(),
    ];
    let (members, unread) = draft_from(&omnibus_rows(), &paths);
    assert_eq!(unread, Vec::<String>::new());
    let holds: Vec<(&str, Vec<&str>)> = (members.iter())
        .filter(|m| m.kind == NewKind::Omnibus)
        .map(|m| {
            (
                m.path.as_str(),
                m.holds.iter().map(String::as_str).collect(),
            )
        })
        .collect();
    let at = |k: usize| paths[k].as_str();
    assert_eq!(
        holds,
        [
            (at(4), vec![at(0), at(1)]),
            (at(5), vec![at(2), at(3)]),
            (at(8), vec![]),
        ]
    );
}

#[test]
fn an_omnibus_holds_no_single_by_title_unless_every_single_has_one() {
    let majora = zelda_single("v03 - Majora's Mask");
    let untitled = zelda_single("v09");
    let both = zelda_legendary("v03 - Majora's Mask & A Link to the Past");
    let paths = [majora.clone(), untitled.clone(), both.clone()];
    let (members, unread) = draft_from(&omnibus_rows(), &paths);
    assert!(members.iter().all(|m| m.holds.is_empty()), "{members:?}");
    assert_eq!(
        unread,
        [format!(
            "{untitled}: names no title, so no omnibus of {ZELDA_LEGENDARY} holds a single by title"
        )]
    );

    let link = zelda_single("v09 - A Link to the Past");
    let minish = zelda_single("v08 - The Minish Cap");
    let nameless = zelda_legendary("v05");
    let paths = [
        majora.clone(),
        link.clone(),
        minish.clone(),
        both,
        nameless.clone(),
    ];
    let (members, unread) = draft_from(&omnibus_rows(), &paths);
    assert_eq!(members[3].holds, [majora, link]);
    assert_eq!(
        unread,
        [
            format!("{nameless}: names no single's title"),
            format!("{minish}: no omnibus of {ZELDA_LEGENDARY} names its title"),
        ]
    );
}

#[test]
fn a_chapter_takes_the_one_volume_whose_page_names_carry_it() {
    let [v13, v14] = ["13", "14"].map(|n| new_volume("Kusuriya", KUSURIYA, n));
    let notes_volume = new_volume("Maomao's Notes", MAOMAOS_NOTES, "14");
    let kusuriya = |number| new_chapter(MARSHFEN, "Kusuriya", KUSURIYA, "Official", number);
    let mut c68 = kusuriya("68");
    c68.in_volume = Some(v14.path.clone());
    c68.truth = Some("contents".to_owned());
    let notes_chapter = new_chapter(MARSHFEN, "Maomao's Notes", MAOMAOS_NOTES, "Official", "069");
    let chapters = [
        c68,
        kusuriya("69"),
        notes_chapter,
        kusuriya("70"),
        kusuriya("71"),
    ];
    let mut members: Vec<NewMember> = ([&v13, &v14, &notes_volume].into_iter())
        .chain(&chapters)
        .cloned()
        .collect();
    let entries = |names: &[&str]| names.iter().map(|n| (*n).to_owned()).collect::<Vec<_>>();
    let pages = HashMap::from([
        (
            v13.path.as_str(),
            entries(&["c068 (v13) - p001.jpg", "c070 (v13) - p020.jpg"]),
        ),
        (
            v14.path.as_str(),
            entries(&["c069 (v14) - p001.jpg", "c070 (v14) - p002.jpg"]),
        ),
        (
            notes_volume.path.as_str(),
            entries(&["c069 (v14) - p001.jpg"]),
        ),
    ]);
    let digest = name_digest(&members);
    let refused = truth_by_names(&mut members, |path| {
        (pages.get(path).cloned()).ok_or_else(|| format!("{path}: not a volume"))
    })
    .expect("every volume lists");
    let truths: Vec<(&str, Option<&str>, Option<&str>)> = (members[3..].iter())
        .map(|m| (m.path.as_str(), m.in_volume.as_deref(), m.truth.as_deref()))
        .collect();
    let [c68, c69, notes_chapter, c70, c71] = chapters.each_ref().map(|c| c.path.as_str());
    let (v13, v14) = (v13.path.as_str(), v14.path.as_str());
    assert_eq!(
        truths,
        [
            (c68, Some(v14), Some("contents")),
            (c69, Some(v14), Some("name")),
            (
                notes_chapter,
                Some(notes_volume.path.as_str()),
                Some("name")
            ),
            (c70, None, None),
            (c71, None, None),
        ]
    );
    assert_eq!(
        refused,
        [
            format!("{c68}: in the page names of {v13}, which its truth does not name"),
            format!("{c70}: in the page names of {v13} and {v14}"),
        ]
    );
    assert_eq!(name_digest(&members), digest, "a truth moved the digest");
}

/// An archive at `path` below `library` holding `entries` in order.
fn zip_at(library: &Path, path: &str, entries: &[(&str, Vec<u8>)]) {
    use std::io::Write;
    let file = library.join(path);
    std::fs::create_dir_all(file.parent().expect("a directory")).expect("the directory");
    let mut zip = zip::ZipWriter::new(std::fs::File::create(&file).expect("the archive"));
    for (name, bytes) in entries {
        zip.start_file(*name, zip::write::SimpleFileOptions::default())
            .expect("an entry");
        zip.write_all(bytes).expect("the entry's bytes");
    }
    zip.finish().expect("the archive closes");
}

#[test]
fn the_strip_check_counts_a_strip_archive() {
    let library = TempDir::new("print-strip-check");
    let strip = new_part(JJK, JUJUTSU_KAISEN, "1", 1);
    let volume = new_volume(JJK, JUJUTSU_KAISEN, "01");
    let band = || jpeg_page(300, 200);
    let strips = [
        ("001.jpg", band()),
        ("002.jpg", band()),
        ("003.jpg", jpeg_page(300, 50)),
    ];
    zip_at(library.path(), &strip.path, &strips);
    // A lone spread, then a shorter banner: the check reads the print under
    // test's rule, which joins no band that neither repeats nor is cut elsewhere.
    let pages = [
        ("001.jpg", jpeg_page(200, 300)),
        ("002.jpg", jpeg_page(200, 300)),
        ("003.jpg", jpeg_page(300, 200)),
        ("004.jpg", jpeg_page(300, 100)),
    ];
    zip_at(library.path(), &volume.path, &pages);
    let rows = strip_rows(library.path(), &[strip.clone(), volume.clone()]).expect("the sizes");
    let row = |m: &NewMember, entries, runs, pages| StripRow {
        path: m.path.clone(),
        family: m.family.clone(),
        entries,
        runs,
        pages,
    };
    assert_eq!(rows, [row(&strip, 3, 1, 1), row(&volume, 4, 0, 4)]);
    assert_eq!(
        strips_tsv("# stamp", &rows),
        format!(
            "# stamp\npath\tfamily\tentries\truns\tpages\n\
             {}\tmossyharbour\t3\t1\t1\n{}\tvolume\t4\t0\t4\n\
             # mossyharbour: 1 archives, 1 with a strip run\n\
             # volume: 1 archives, 0 with a strip run\n",
            strip.path, volume.path
        )
    );
}
