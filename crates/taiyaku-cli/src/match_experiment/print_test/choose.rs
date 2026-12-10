//! What each print brings to each line's bar, the print the rule chooses
//! from that, and `choice.txt`, which shows the figures it chose on.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::Path;

use sha2::{Digest, Sha256};

use crate::fingerprint::variant::Variant;

use super::super::rule::MIN_CHAPTER_SLOTS;
use super::lines::{GAP, Line, Source};
use super::rescore::{ReaderSlots, Rescored, control_txt, put, read_scores, read_slots};

/// One line under one print.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct LineResult {
    pub line: Line,
    /// `None` where the bar was set again above 1.0, which no score reaches.
    pub bar: Option<f64>,
    /// Whether a wrong pair reached today's bar, so the bar was set again.
    pub reset: bool,
    /// The line's highest wrong pair from any table, and its score.
    pub highest_wrong: Option<(String, String, f64)>,
    pub trues: usize,
    pub trues_at_bar: usize,
}

/// Whether `score` reaches `bar`: at or above it, as every bar is applied.
fn reaches(score: f64, bar: f64) -> bool {
    score >= bar
}

/// `line` under the print `rescored` was scored with. Today's bar stays
/// unless a wrong pair reaches it; then it is set again the way the line
/// first set it, that pair plus the line's gap. Every table's wrong pairs
/// count, not only the tables the bar was first set on, as the bar would be
/// applied to pairs like any of them.
pub(super) fn line_result(rescored: &[Rescored], line: Line) -> LineResult {
    let today = line.today_bar();
    let wrong = highest_wrong_of(rescored, line, |_| true);
    let reset_at = wrong
        .map(|w| w.score)
        .filter(|&score| reaches(score, today));
    let bar = match reset_at {
        Some(score) => Some(score + GAP).filter(|&bar| bar <= 1.0),
        None => Some(today),
    };
    let trues: Vec<f64> = (rescored.iter())
        .filter(|r| r.pair.line == line && r.pair.truth)
        .map(|r| r.score)
        .collect();
    LineResult {
        line,
        bar,
        reset: reset_at.is_some(),
        highest_wrong: wrong.map(|w| (w.pair.a.clone(), w.pair.b.clone(), w.score)),
        trues: trues.len(),
        trues_at_bar: bar.map_or(0, |bar| {
            trues.iter().filter(|&&score| reaches(score, bar)).count()
        }),
    }
}

/// The highest wrong pair on `line` from `sources`' tables.
pub(super) fn highest_wrong<'r>(
    rescored: &'r [Rescored],
    line: Line,
    sources: &[Source],
) -> Option<&'r Rescored> {
    highest_wrong_of(rescored, line, |source| sources.contains(&source))
}

/// The first of two equal wrong pairs, as the bars files name theirs, so a
/// rerun names the same pair.
fn highest_wrong_of(
    rescored: &[Rescored],
    line: Line,
    from: impl Fn(Source) -> bool,
) -> Option<&Rescored> {
    (rescored.iter())
        .filter(|r| r.pair.line == line && !r.pair.truth && from(r.pair.source))
        .reduce(|best, r| if r.score > best.score { r } else { best })
}

/// The tables whose chapters the choice counts.
const FIVE_A: [Source; 2] = [Source::FiveADev, Source::FiveAHeldOut];

/// Of 5a's chapters with a true pair on chapter in volume, those with one
/// that reaches `at`, and how many there are; A is the chapter on that line.
/// 5a's chapters alone: O767's pairs are the ones the variants were built on,
/// so counting them would favour the variant built closest to them.
pub(super) fn chapters_brought(rescored: &[Rescored], at: f64) -> (usize, usize) {
    let mut brought: BTreeMap<&str, bool> = BTreeMap::new();
    for r in rescored.iter().filter(|r| {
        r.pair.line == Line::ChapterInVolume && r.pair.truth && FIVE_A.contains(&r.pair.source)
    }) {
        *brought.entry(&r.pair.a).or_default() |= reaches(r.score, at);
    }
    let reached = brought.values().filter(|&&reached| reached).count();
    (reached, brought.len())
}

/// The percentage points of 5a's chapters A must bring beyond B to be
/// chosen over it: the history favours one crop per file.
pub(super) const LEAD: f64 = 5.0;

/// What the dev run decides.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Choice {
    Chosen(Variant),
    /// No variant brings every line as many true pairs as today's print, so
    /// the lane stops before the held-out run.
    NoneEligible,
}

/// The print the rule chooses from each print's line results and the 5a
/// chapters it brings, today's print among them as the control.
///
/// # Panics
///
/// Where a print has no results: the one left out could be the one chosen.
pub(super) fn choose(results: &BTreeMap<Variant, (Vec<LineResult>, (usize, usize))>) -> Choice {
    decide(results).0
}

/// [`choose`]'s choice and the clause of the rule that made it, so the
/// clause `choice.txt` names is the one that decided.
fn decide(
    results: &BTreeMap<Variant, (Vec<LineResult>, (usize, usize))>,
) -> (Choice, &'static str) {
    let of = |variant: Variant| {
        (results.get(&variant))
            .unwrap_or_else(|| panic!("no results under the {} print", variant.name()))
    };
    let (today, _) = of(Variant::Today);
    let eligible = |variant| {
        let (lines, chapters) = of(variant);
        brings_as_many(lines, today).then_some(*chapters)
    };
    match (eligible(Variant::InkPage), eligible(Variant::InkFile)) {
        (Some(a), Some(b)) if leads(a, b) => (
            Choice::Chosen(Variant::InkPage),
            "A and B are eligible, and A brings 5 points more of 5a's chapters",
        ),
        (Some(_), None) => (
            Choice::Chosen(Variant::InkPage),
            "A is eligible and B is not",
        ),
        (Some(_), Some(_)) => (
            Choice::Chosen(Variant::InkFile),
            "A and B are eligible, and A brings under 5 points more of 5a's chapters",
        ),
        (None, Some(_)) => (
            Choice::Chosen(Variant::InkFile),
            "B is eligible and A is not",
        ),
        (None, None) if eligible(Variant::JoinOnly).is_some() => (
            Choice::Chosen(Variant::JoinOnly),
            "neither A nor B is eligible, and C is",
        ),
        (None, None) => (
            Choice::NoneEligible,
            "no print is eligible: the lane stops before the held-out run",
        ),
    }
}

/// Whether a print brings every line at least as many true pairs at its bar
/// as today's print. A loss on the volume line would take apart joins
/// readers already see, and no other line's gain pays for a loss.
fn brings_as_many(lines: &[LineResult], today: &[LineResult]) -> bool {
    (today.iter())
        .all(|t| (lines.iter()).any(|l| l.line == t.line && l.trues_at_bar >= t.trues_at_bar))
}

/// Whether A's chapters lead B's by `LEAD` points. The two shares are counts
/// over one denominator, so the lead is weighed on the counts, as whole
/// numbers f64 holds exactly: a difference of two shares rounds, and can
/// fall short of a lead it has.
fn leads((a, chapters): (usize, usize), (b, of): (usize, usize)) -> bool {
    assert_eq!(
        chapters, of,
        "5a's chapters with a true pair are the same under every print"
    );
    100.0 * whole(a) >= 100.0 * whole(b) + LEAD * whole(chapters)
}

/// A count as the whole number an `f64` holds exactly.
fn whole(count: usize) -> f64 {
    f64::from(u32::try_from(count).expect("a count of pairs or chapters fits u32"))
}

/// Whether a chapter line's 8-slot gate lets a pair with these slots on, as
/// 5a's classes apply it: the chapter, a, on chapter in volume; both copies
/// on copy.
fn gated(line: Line, a_slots: u32, b_slots: u32) -> bool {
    match line {
        Line::ChapterInVolume => a_slots >= MIN_CHAPTER_SLOTS,
        Line::Copy => a_slots.min(b_slots) >= MIN_CHAPTER_SLOTS,
        Line::Volume | Line::Pack => true,
    }
}

/// One print's dev run as the choice reads it.
struct Run {
    lines: Vec<LineResult>,
    chapters: (usize, usize),
    /// The chapter-line pairs whose gate this print's slots open or close.
    /// Dev keeps the classes its tables recorded, so they are shown, not
    /// moved off their line.
    flips: Vec<String>,
    slots: BTreeMap<String, usize>,
    /// What names each pair, digested: the four runs must hold one set of
    /// pairs in one order, or no line compares like with like.
    pairs: Vec<u8>,
}

fn run_of(rescored: &[Rescored], slots: Vec<ReaderSlots>) -> Run {
    let flips = (rescored.iter())
        .filter(|r| {
            let (line, recorded) = (r.pair.line, &r.pair.recorded);
            gated(line, recorded.a_slots, recorded.b_slots) != gated(line, r.a_slots, r.b_slots)
        })
        .map(|r| {
            let (pair, recorded) = (&r.pair, &r.pair.recorded);
            format!(
                "{}\t{:?}\t{}\t{}\t{}/{} -> {}/{}",
                pair.line.name(),
                pair.source,
                pair.a,
                pair.b,
                recorded.a_slots,
                recorded.b_slots,
                r.a_slots,
                r.b_slots
            )
        })
        .collect();
    let mut digest = Sha256::new();
    for r in rescored {
        let (pair, recorded) = (&r.pair, &r.pair.recorded);
        digest.update(format!(
            "{}\t{:?}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\n",
            pair.line.name(),
            pair.source,
            pair.a,
            pair.b,
            pair.truth,
            pair.kind,
            recorded.score,
            recorded.a_slots,
            recorded.b_slots
        ));
    }
    Run {
        lines: (Line::ALL.iter())
            .map(|&line| line_result(rescored, line))
            .collect(),
        chapters: chapters_brought(rescored, Line::ChapterInVolume.today_bar()),
        flips,
        slots: (slots.into_iter())
            .map(|row| (row.path, row.slots))
            .collect(),
        pairs: digest.finalize().to_vec(),
    }
}

/// The volumes the lines read: both sides of a volume or pack pair, and the
/// volume a chapter is set against.
fn volumes(rescored: &[Rescored]) -> BTreeSet<String> {
    (rescored.iter())
        .flat_map(|r| match r.pair.line {
            Line::Volume | Line::Pack => vec![r.pair.a.clone(), r.pair.b.clone()],
            Line::ChapterInVolume => vec![r.pair.b.clone()],
            Line::Copy => Vec::new(),
        })
        .collect()
}

/// The choice from the four dev runs under `ev`, `<ev>/<print>/`, written
/// to `<ev>/choice.txt`. A run written under another print than its
/// directory names, runs that hold different pairs, and a today's run that
/// does not reproduce the recorded tables, pair by pair or at the pair a
/// bar was recorded beside, are refused: no comparison between such runs
/// would hold.
pub(super) fn choice(ev: &Path, stamp: &str) -> Result<Choice, String> {
    let mut runs = BTreeMap::new();
    let mut today_volumes = BTreeSet::new();
    for variant in Variant::ALL {
        let dir = ev.join(variant.name());
        let read = |name: &str| {
            let file = dir.join(name);
            let text =
                std::fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?;
            Ok::<_, String>((file, text))
        };
        let (file, text) = read("scores.tsv")?;
        let (under, rescored) =
            read_scores(&text).map_err(|why| format!("{}: {why}", file.display()))?;
        if under != variant {
            return Err(format!(
                "{}: written under the {} print",
                file.display(),
                under.name()
            ));
        }
        let (file, text) = read("slots.tsv")?;
        let (under, slots) =
            read_slots(&text).map_err(|why| format!("{}: {why}", file.display()))?;
        if under != variant {
            return Err(format!(
                "{}: written under the {} print",
                file.display(),
                under.name()
            ));
        }
        if variant == Variant::Today {
            check_today_control(&dir, stamp, &rescored)?;
            today_volumes = volumes(&rescored);
        }
        runs.insert(variant, run_of(&rescored, slots));
    }
    let today = &runs[&Variant::Today];
    for (variant, run) in &runs {
        if run.pairs != today.pairs || run.slots.keys().ne(today.slots.keys()) {
            return Err(format!(
                "{}: not the pairs and members today's run holds",
                ev.join(variant.name()).display()
            ));
        }
    }
    let (text, choice) = choice_txt(stamp, &runs, &today_volumes);
    put(&ev.join("choice.txt"), &text)?;
    Ok(choice)
}

/// The scores alone must reproduce the recorded pairs and bar setters.
pub(super) fn check_today_control(
    path: &Path,
    stamp: &str,
    rescored: &[Rescored],
) -> Result<(), String> {
    let (text, reproduced) = control_txt(stamp, rescored, &BTreeMap::new());
    if reproduced {
        return Ok(());
    }
    let differs: Vec<&str> = text
        .lines()
        .filter(|line| line.starts_with("moved\t") || line.ends_with("\tdiffers"))
        .collect();
    Err(format!(
        "{}: today's run does not reproduce the recorded tables, so it is no control: {}",
        path.display(),
        differs.join("; ")
    ))
}

/// A share of chapters, to two places.
fn share((reached, of): (usize, usize)) -> String {
    if of == 0 {
        "no chapter".to_owned()
    } else {
        format!("{:.2}%", 100.0 * whole(reached) / whole(of))
    }
}

/// `run`'s result on `line`.
fn result_on(run: &Run, line: Line) -> &LineResult {
    (run.lines.iter())
        .find(|result| result.line == line)
        .unwrap_or_else(|| panic!("no result on {}", line.name()))
}

/// Each line under each print: its bar, kept or set again, its highest
/// wrong pair, and its true pairs at the bar against today's.
fn line_rows(out: &mut String, runs: &BTreeMap<Variant, Run>) {
    let today = &runs[&Variant::Today];
    let _ = writeln!(
        out,
        "# each line under each print: its bar, kept or set again; its highest wrong pair; true pairs at the bar, of all, against today's"
    );
    for line in Line::ALL {
        let _ = writeln!(out, "{}", line.name());
        for (variant, run) in runs {
            let result = result_on(run, line);
            let bar = (result.bar).map_or_else(|| "none".to_owned(), |bar| bar.to_string());
            let kept = if result.reset { "set again" } else { "kept" };
            let wrong = (result.highest_wrong.as_ref()).map_or_else(
                || "none".to_owned(),
                |(a, b, score)| format!("{score} {a} and {b}"),
            );
            let _ = writeln!(
                out,
                "  {}\tbar {bar}\t{kept}\thighest wrong {wrong}\ttrue at the bar {} of {}\ttoday {}",
                variant.name(),
                result.trues_at_bar,
                result.trues,
                result_on(today, line).trues_at_bar
            );
        }
    }
}

/// Each print but today's, eligible or not, and the lines it is short on.
fn eligible_rows(out: &mut String, runs: &BTreeMap<Variant, Run>) {
    let today = &runs[&Variant::Today];
    let _ = writeln!(
        out,
        "\n# eligible: every line brings as many true pairs to its bar as today's print"
    );
    for (variant, run) in (runs.iter()).filter(|(variant, _)| **variant != Variant::Today) {
        let short: Vec<String> = (Line::ALL.into_iter())
            .filter_map(|line| {
                let (result, todays) = (result_on(run, line), result_on(today, line));
                (result.trues_at_bar < todays.trues_at_bar).then(|| {
                    format!(
                        "{} {} against today's {}",
                        line.name(),
                        result.trues_at_bar,
                        todays.trues_at_bar
                    )
                })
            })
            .collect();
        if short.is_empty() {
            let _ = writeln!(out, "{}: eligible", variant.name());
        } else {
            let _ = writeln!(
                out,
                "{}: not eligible: {}",
                variant.name(),
                short.join("; ")
            );
        }
    }
}

/// `choice.txt`: the line rows and the eligibility rows; per print, 5a's
/// chapters brought; the volumes whose slots moved and the chapter pairs
/// whose gate a print flips; then the choice and the clause that made it.
fn choice_txt(
    stamp: &str,
    runs: &BTreeMap<Variant, Run>,
    volumes: &BTreeSet<String>,
) -> (String, Choice) {
    let results = (runs.iter())
        .map(|(&variant, run)| (variant, (run.lines.clone(), run.chapters)))
        .collect();
    let (choice, clause) = decide(&results);
    let today = &runs[&Variant::Today];
    let mut out = format!("{stamp}\n\n");
    line_rows(&mut out, runs);
    let _ = writeln!(
        out,
        "\n# 5a's chapters with a true pair at C {} or above against a volume",
        Line::ChapterInVolume.today_bar()
    );
    for (variant, run) in runs {
        let (reached, of) = run.chapters;
        let _ = writeln!(
            out,
            "  {}\t{reached} of {of}\t{}",
            variant.name(),
            share(run.chapters)
        );
    }
    eligible_rows(&mut out, runs);
    let _ = writeln!(out, "\n# volumes whose slot count differs from today's");
    for (variant, run) in runs {
        for path in volumes {
            let (Some(slots), Some(todays)) = (run.slots.get(path), today.slots.get(path)) else {
                continue;
            };
            if slots != todays {
                let name = variant.name();
                let _ = writeln!(out, "{name}\t{path}\ttoday {todays}\t{name} {slots}");
            }
        }
    }
    let _ = writeln!(
        out,
        "\n# chapter pairs whose {MIN_CHAPTER_SLOTS}-slot gate a print flips, recorded slots -> this print's"
    );
    for (variant, run) in runs {
        for flip in &run.flips {
            let _ = writeln!(out, "{}\t{flip}", variant.name());
        }
    }
    let chosen = match choice {
        Choice::Chosen(variant) => variant.name(),
        Choice::NoneEligible => "none",
    };
    let _ = writeln!(out, "\nchoice: {chosen} ({clause})");
    (out, choice)
}
