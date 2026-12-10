//! Whether the chapter rules' bars, frozen from dev, hold on chapters no
//! measurement has scored
//! (`docs/superpowers/specs/2026-12-02-content-matching-chapters-test-design.md`).
//!
//! The bars are a prediction only while the held-out series stay unread, so
//! nothing here opens one of their members before the freeze but the truth
//! sheet, which writes out the first pages of `truth::SHEET_VOLUMES` for
//! their contents pages and scores nothing: the members and their names come
//! from directory listings alone.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use super::manifest::{Kind, Transcription};
use super::volume_test::pr1_evidence;
use super::{Log, git, material, refuse_unusable, sheet, stamp};

pub(in crate::match_experiment) mod bars;
mod control;
mod judge;
pub(in crate::match_experiment) mod members;
pub(in crate::match_experiment) mod name;
mod pairs;
mod place;
pub(in crate::match_experiment) mod run;
mod tests;
mod truth;
mod volume_only;

fn source(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src/match_experiment/chapter_test")
        .join(file)
}

/// Drafts the added members from names alone into the committed
/// `members.json`, and prints each directory's count to be read against `ls`.
#[test]
fn draft_chapter_test_members() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let members = members::draft(&material.library).unwrap_or_else(|why| panic!("{why}"));
    for row in &members::ROWS {
        let n = (members.iter())
            .filter(|m| {
                m.path
                    .rsplit_once('/')
                    .is_some_and(|(dir, _)| dir == row.dir)
            })
            .count();
        println!("{n:5}  {}", row.dir);
    }
    println!("{:5}  in all", members.len());
    let out = source("members.json");
    let json = serde_json::to_string_pretty(&members).expect("members serialise");
    std::fs::write(&out, json + "\n").unwrap_or_else(|e| panic!("{}: {e}", out.display()));
}

/// Writes line 7's list, `names.tsv`, over every member the test scores, and
/// prints how many lines differ from main and how many chapters read no
/// number, the counts the owner's sheet gives.
#[test]
fn chapter_test_names() {
    if material().is_none() {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    }
    let m = members::manifest();
    let text = name::names_tsv(&stamp("chapter_test_names"), &m.members);
    let differs = text.lines().filter(|l| l.ends_with("\tdiffers")).count();
    let numberless = (m.members.iter())
        .filter(|x| x.kind == Kind::Chapter)
        .map(|x| name::read_name(x.path.rsplit('/').next().unwrap_or(&x.path)))
        .filter(|r| r.number.is_none() && r.range.is_none())
        .count();
    println!("{} members", m.members.len());
    println!("{differs} lines marked differs");
    println!("{numberless} chapters read no number");
    let out = source("names.tsv");
    std::fs::write(&out, &text).unwrap_or_else(|e| panic!("{}: {e}", out.display()));
}

/// The first pages of each of `truth::SHEET_VOLUMES` not yet extracted,
/// for someone to transcribe into `truth/transcription.json`, and, once
/// that file exists, the sheet the owner checks the transcription against.
/// A volume added to the list is extracted on the next run, leaving the
/// pages already transcribed as they are.
#[test]
fn chapter_truth_sheet() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let out = material.evidence.join("truth");
    let stamp = stamp("chapter_truth_sheet");
    let extracted = truth::extract_missing(
        &material.library,
        &out,
        truth::SHEET_VOLUMES,
        truth::PAGES,
        &stamp,
    )
    .unwrap_or_else(|why| panic!("{why}"));
    println!("{extracted} volumes extracted");
    let transcription = out.join("transcription.json");
    if transcription.is_file() {
        if let Err(why) = sheet::truth_render(&material.library, &out, &transcription) {
            panic!("{why}");
        }
        println!("{}", out.join("sheet.html").display());
    }
}

/// Writes the added members' truth into the committed `members.json`, as
/// [`members::with_truth`] sets it from `truth/transcription.json` and the
/// owner's rulings in `truth::OWNER`. While a name and a contents page
/// disagree with no ruling it lists each and writes nothing, and it writes
/// nothing while the transcription has no owner confirmation.
#[test]
fn apply_chapter_truth() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let file = material.evidence.join("truth/transcription.json");
    let text = std::fs::read_to_string(&file).unwrap_or_else(|e| panic!("{}: {e}", file.display()));
    let parsed: Transcription =
        serde_json::from_str(&text).unwrap_or_else(|e| panic!("{}: {e}", file.display()));
    let (added, for_owner) = members::with_truth(
        members::manifest(),
        &members::committed(),
        &parsed,
        truth::OWNER,
    )
    .unwrap_or_else(|why| panic!("{why}"));
    let mut by_source: BTreeMap<&str, usize> = BTreeMap::new();
    for x in &added {
        let source =
            (x.truth.as_deref()).map_or("none", |t| t.split([':', ';']).next().unwrap_or(t));
        *by_source.entry(source).or_default() += 1;
    }
    for (source, n) in &by_source {
        println!("{n:5}  truth {source}");
    }
    println!(
        "{} chapters between two printed ranges with several volumes not held, for the owner:",
        for_owner.len()
    );
    for line in &for_owner {
        println!("  {line}");
    }
    let raw: serde_json::Value = serde_json::from_str(&text).expect("parsed above");
    let Some(owner) = raw["owner"]["date"].as_str() else {
        panic!("{}: no owner confirmation; nothing written", file.display());
    };
    println!("transcription owner-confirmed {owner}");
    let out = source("members.json");
    let json = serde_json::to_string_pretty(&added).expect("members serialise");
    std::fs::write(&out, json + "\n").unwrap_or_else(|e| panic!("{}: {e}", out.display()));
}

/// Rescores ten of the first measurement's dev pairs ([`control::run`]),
/// reading no held-out member.
#[test]
fn chapter_control() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let pr1 = pr1_evidence();
    let ev = &material.evidence;
    let mut log = Log::create(&ev.join("logs/control.log"), &stamp("chapter_control"));
    if let Err(why) = control::run(&material.library, ev, &pr1, &mut log) {
        log.line(&format!("control failed: {why}"));
        panic!("{why}");
    }
}

/// The bars the dev scores and the owner's dev verdicts derive, as the text
/// `bars.json` must hold.
fn derived_bars(ev: &Path) -> String {
    let file = ev.join("dev/scores.tsv");
    let scores =
        std::fs::read_to_string(&file).unwrap_or_else(|e| panic!("{}: {e}", file.display()));
    let frozen = bars::derive(&members::manifest(), &scores, VERDICTS)
        .unwrap_or_else(|why| panic!("{}: {why}", file.display()));
    frozen.text()
}

/// The dev run ([`run::dev`]), opened by the control ([`control::run`]).
#[test]
fn score_chapter_dev() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let pr1 = pr1_evidence();
    let ev = &material.evidence;
    let scored = run::dev(
        &material.library,
        ev,
        &members::manifest(),
        &stamp("score_chapter_dev"),
        |log| control::run(&material.library, ev, &pr1, log),
    );
    if let Err(why) = scored {
        panic!("{why}");
    }
}

/// Writes `bars.json` from the dev scores and `verdicts.json`
/// ([`run::freeze`]). Bars already there are refused, because a second
/// freeze could follow a look at the held-out results.
#[test]
fn freeze_chapter_bars() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let out = source("bars.json");
    assert!(
        !out.exists(),
        "{}: the bars are already frozen, and are never frozen twice",
        out.display()
    );
    let text = run::freeze(&material.evidence, &members::manifest(), VERDICTS)
        .unwrap_or_else(|why| panic!("{why}"));
    std::fs::write(&out, &text).unwrap_or_else(|e| panic!("{}: {e}", out.display()));
    println!("{text}");
}

/// `bars.json` is, byte for byte, what the dev scores and verdicts derive.
#[test]
fn the_frozen_bars_are_their_own_arithmetic() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let file = source("bars.json");
    let held = std::fs::read_to_string(&file).unwrap_or_else(|e| panic!("{}: {e}", file.display()));
    assert_eq!(
        derived_bars(&material.evidence),
        held,
        "{}: not what the dev scores and verdicts derive",
        file.display()
    );
    let frozen = bars::read_frozen(&held).unwrap_or_else(|why| panic!("{why}"));
    let shown = |bar: Option<f64>, pair: &Option<(String, String, f64)>| {
        let bar = bar.map_or_else(|| "none fits".to_owned(), |bar| format!("{bar}"));
        match pair {
            Some((a, b, c)) => format!("{bar}, highest negative {c} from {a} and {b}"),
            None => format!("{bar}, no negative"),
        }
    };
    println!(
        "frozen: chapter in volume {}",
        shown(frozen.chapter_in_volume, &frozen.chapter_in_volume_pair)
    );
    println!("frozen: copy {}", shown(frozen.copy, &frozen.copy_pair));
    println!(
        "frozen: gap {}, link numbers {}, wrong placements {}",
        frozen.gap, frozen.link_numbers, frozen.wrong_placements
    );
}

/// The owner's verdicts on this test's pairs, dev and held out.
const VERDICTS: &str = include_str!("chapter_test/verdicts.json");

/// `bars.json` as the checkout holds it, `None` before the freeze.
fn bars_text() -> Option<String> {
    let file = source("bars.json");
    match std::fs::read_to_string(&file) {
        Ok(text) => Some(text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => panic!("{}: {e}", file.display()),
    }
}

/// Prints a report's `verdict:` lines, which close it.
fn print_verdicts(report: &str) {
    for line in report.lines().filter(|l| l.starts_with("verdict: ")) {
        println!("{line}");
    }
}

/// Prints the next round's sheet, or that no pair awaits the owner.
fn print_round(round: Result<Option<PathBuf>, String>) {
    match round {
        Ok(Some(sheet)) => println!("{}", sheet.display()),
        Ok(None) => println!("no pair awaits the owner"),
        Err(why) => panic!("{why}"),
    }
}

/// Writes `dev/report.txt` ([`run::dev_report`]).
#[test]
fn chapter_dev_report() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let stamped = stamp("chapter_dev_report");
    let report = run::dev_report(&material.evidence, &members::manifest(), VERDICTS, &stamped)
        .unwrap_or_else(|why| panic!("{why}"));
    print_verdicts(&report);
}

/// The next dev round for the owner ([`run::dev_sheets`]).
#[test]
fn chapter_dev_sheets() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    print_round(run::dev_sheets(
        &material.library,
        &material.evidence,
        &members::manifest(),
        VERDICTS,
        &stamp("chapter_dev_sheets"),
    ));
}

/// The held-out run ([`run::held_out`]), which its preflight refuses
/// before the freeze.
#[test]
fn score_chapter_held_out() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let (bars, facts) = (bars_text(), run::checkout_facts(git));
    let checkout = run::Checkout {
        bars: bars.as_deref(),
        verdicts: VERDICTS,
        facts: &facts,
    };
    let report = run::held_out(
        &material.library,
        &material.evidence,
        &members::manifest(),
        &checkout,
        &stamp("score_chapter_held_out"),
    )
    .unwrap_or_else(|why| panic!("{why}"));
    print_verdicts(&report);
}

/// The next held-out round for the owner ([`run::held_out_sheets`]).
#[test]
fn chapter_held_out_sheets() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let (bars, facts) = (bars_text(), run::checkout_facts(git));
    let checkout = run::Checkout {
        bars: bars.as_deref(),
        verdicts: VERDICTS,
        facts: &facts,
    };
    print_round(run::held_out_sheets(
        &material.library,
        &material.evidence,
        &members::manifest(),
        &checkout,
        &stamp("chapter_held_out_sheets"),
    ));
}

/// Rewrites `held-out/report.txt` from the saved tables and the owner's
/// verdicts ([`run::rejudge`]).
#[test]
fn rejudge_chapter_held_out() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let (bars, facts) = (bars_text(), run::checkout_facts(git));
    let checkout = run::Checkout {
        bars: bars.as_deref(),
        verdicts: VERDICTS,
        facts: &facts,
    };
    let report = run::rejudge(
        &material.evidence,
        &members::manifest(),
        &checkout,
        &stamp("rejudge_chapter_held_out"),
    )
    .unwrap_or_else(|why| panic!("{why}"));
    print_verdicts(&report);
}

/// Line 5 with each chapter's votes counted for volume files only
/// ([`volume_only::run`]), from 5a's tables under
/// `TAIYAKU_MATCH_5A_EVIDENCE` and a copy of its fingerprint cache in
/// `$TAIYAKU_MATCH_EVIDENCE/fp-cache`. 5a's evidence is only read, so the
/// run's own directory must lie outside it.
#[test]
fn chapter_lookup_volume_only() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let Ok(five_a) = std::env::var("TAIYAKU_MATCH_5A_EVIDENCE") else {
        panic!("TAIYAKU_MATCH_LIBRARY is set but TAIYAKU_MATCH_5A_EVIDENCE is not");
    };
    refuse_unusable("TAIYAKU_MATCH_5A_EVIDENCE", &five_a);
    let real =
        |p: &Path| std::fs::canonicalize(p).unwrap_or_else(|e| panic!("{}: {e}", p.display()));
    let five_a = real(Path::new(&five_a));
    assert!(
        !real(&material.evidence).starts_with(&five_a),
        "TAIYAKU_MATCH_EVIDENCE lies inside 5a's evidence, which this run never writes"
    );
    let held = bars_text().expect("the bars are frozen");
    let frozen = bars::read_frozen(&held).unwrap_or_else(|why| panic!("{why}"));
    let verdicts = run::read_verdicts(VERDICTS).unwrap_or_else(|why| panic!("{why}"));
    let report = volume_only::run(
        &material.library,
        &material.evidence,
        &five_a,
        &members::manifest(),
        &frozen,
        &verdicts,
        &stamp("chapter_lookup_volume_only"),
    )
    .unwrap_or_else(|why| panic!("{why}"));
    print!("{report}");
}
