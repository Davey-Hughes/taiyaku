//! Every recorded pair scored again under one print, the control that
//! holds today's print to the scores its tables recorded, and the dev run
//! that prints every member once and writes down what each pair scores.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt::Write as _;
use std::path::Path;

use rayon::prelude::*;

use super::super::features::{aligned, oriented};
use super::super::lookup::{Print, naming, print_path};
use super::super::volume_test::run::cache_is_unused;
use super::choose::highest_wrong;
use super::lines::{GAP, Line, LinePair, Reader, Recorded, Source};
use crate::fingerprint::variant::Variant;

/// A recorded pair and what one print gives it. The slots are the recorded
/// a's and b's whichever side the print makes the shorter, so the pair is
/// still its table's row.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Rescored {
    pub pair: LinePair,
    pub score: f64,
    pub a_slots: u32,
    pub b_slots: u32,
}

/// The pair's score on `line`, V on the volume line and C on the rest, and
/// a's and b's slots in the order given. The prints are oriented and aligned
/// as every line's scorer does: the side this print makes the shorter is
/// aligned first, whichever side the caller names first.
pub(super) fn score_pair(
    line: Line,
    a: &str,
    b: &str,
    prints: &HashMap<String, Print>,
) -> Result<(f64, u32, u32), String> {
    let slots = |path: &str| {
        (prints.get(path))
            .map(|print| print.slots.as_slice())
            .ok_or_else(|| format!("{path}: no print"))
    };
    let [short, long] = oriented((a, slots(a)?), (b, slots(b)?));
    let (features, _) = aligned(short.1, long.1);
    let score = if line == Line::Volume {
        features.volume
    } else {
        features.containment
    };
    Ok(if short.0 == a {
        (score, features.a_slots, features.b_slots)
    } else {
        (score, features.b_slots, features.a_slots)
    })
}

/// Every pair scored again, each as its own row in its own place. A pair one
/// of whose members has no print is refused rather than left out, since a
/// pair left out could be the wrong pair a bar stands on.
pub(super) fn rescore(
    pairs: &[LinePair],
    prints: &HashMap<String, Print>,
) -> Result<Vec<Rescored>, String> {
    (pairs.par_iter())
        .map(|pair| {
            let (score, a_slots, b_slots) = score_pair(pair.line, &pair.a, &pair.b, prints)?;
            Ok(Rescored {
                pair: pair.clone(),
                score,
                a_slots,
                b_slots,
            })
        })
        .collect()
}

/// A score as the tables print it. A score read back from a decimal can sit
/// a unit in the last place from the one its integers give, so the control
/// compares scores to these six places.
fn six(score: f64) -> String {
    format!("{score:.6}")
}

/// Whether a pair's score, to six places, or its slots differ from what its
/// table recorded.
fn moved(r: &Rescored) -> bool {
    let recorded = &r.pair.recorded;
    six(r.score) != six(recorded.score)
        || (r.a_slots, r.b_slots) != (recorded.a_slots, recorded.b_slots)
}

/// A line for each pair whose score or slots differ from what its table
/// recorded. Under today's print there must be none, or the rescoring does
/// not reproduce the measurements whose bars it is held to.
pub(super) fn control(rescored: &[Rescored]) -> Vec<String> {
    (rescored.iter())
        .filter(|r| moved(r))
        .map(|r| {
            let (pair, recorded) = (&r.pair, &r.pair.recorded);
            format!(
                "{}\t{:?}\t{}\t{}\t{} -> {}\t{}/{} -> {}/{}",
                pair.line.name(),
                pair.source,
                pair.a,
                pair.b,
                six(recorded.score),
                six(r.score),
                recorded.a_slots,
                recorded.b_slots,
                r.a_slots,
                r.b_slots,
            )
        })
        .collect()
}

/// `control.txt`: each table's pairs and how many moved, every pair that
/// moved, then each line's highest wrong pair on the tables its bar was set
/// on beside the pair its bars file records, pack's plus the gap beside its
/// bar. Whether all of it was reproduced comes back with the text: a bar
/// held to a pair this code scores differently says nothing of a variant.
pub(super) fn control_txt(
    stamp: &str,
    rescored: &[Rescored],
    files: &BTreeMap<Source, String>,
) -> (String, bool) {
    let mut out = format!("{stamp}\n");
    let mut reproduced = true;
    for source in Source::ALL {
        let of = rescored.iter().filter(|r| r.pair.source == source);
        let (pairs, moved) = of.fold((0, 0), |(n, m), r| (n + 1, m + usize::from(moved(r))));
        reproduced &= moved == 0;
        let file = files.get(&source).map_or("-", String::as_str);
        let _ = writeln!(out, "{source:?}\t{pairs} pairs\t{moved} moved\t{file}");
    }
    for line in control(rescored) {
        let _ = writeln!(out, "moved\t{line}");
    }
    for line in Line::ALL {
        let found = highest_wrong(rescored, line, line.bar_setters());
        let shown = found.map_or_else(
            || "none".to_owned(),
            |w| format!("{} and {} at {}", w.pair.a, w.pair.b, w.score),
        );
        let (recorded, same) = if let Some((a, b, score)) = line.recorded_wrong() {
            let same = found.is_some_and(|w| {
                let pair = &w.pair;
                let named = (pair.a == a && pair.b == b) || (pair.a == b && pair.b == a);
                named && six(w.score) == six(score)
            });
            (format!("{a} and {b} at {score}"), same)
        } else {
            let bar = line.today_bar();
            let with_gap = found.map(|w| w.score + GAP);
            let same = with_gap.is_some_and(|reset| six(reset) == six(bar));
            let gives = with_gap.map_or_else(|| "none".to_owned(), |reset| reset.to_string());
            (
                format!("the bar {bar}, which it gives {gives} with the gap"),
                same,
            )
        };
        reproduced &= same;
        let verdict = if same { "reproduced" } else { "differs" };
        let _ = writeln!(
            out,
            "{}\thighest wrong {shown}\trecorded {recorded}\t{verdict}",
            line.name()
        );
    }
    let verdict = if reproduced { "reproduced" } else { "differs" };
    let _ = writeln!(out, "control: {verdict}");
    (out, reproduced)
}

/// What one dev run reads: every line's pairs, the members they read and the
/// direction each is read in, and the file each table came from, which the
/// control names.
pub(super) struct Tables {
    pub pairs: Vec<LinePair>,
    pub readers: Vec<Reader>,
    pub files: BTreeMap<Source, String>,
}

/// One member's row of `slots.tsv`. A joined strip is one page of several
/// entries, so pages under entries show the join, and the slots show where
/// a crop moved the spreads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct ReaderSlots {
    pub path: String,
    pub pages: u32,
    pub entries: u32,
    pub slots: usize,
}

/// A member's print through [`print_path`], the one body every line prints
/// through, and the entries its archives list: a joined strip is one page
/// of several entries.
fn print_reader(
    cache: &Path,
    library: &Path,
    reader: &Reader,
    variant: Variant,
) -> Result<(Print, u32), String> {
    let (print, edition) = print_path(cache, library, &reader.path, reader.ltr, variant)?;
    let entries = (edition.iter())
        .map(|path| taiyaku_read::member_pages(path))
        .sum::<Result<u32, String>>()
        .map_err(|e| naming(&reader.path, e))?;
    Ok((print, entries))
}

/// Every reader's print by path and its row of `slots.tsv`, the members
/// printed in parallel as `fresh_prints` prints them. A member that fails
/// stops the run, each named, since a pair left out could be the wrong pair
/// a bar stands on; so does an answer from the cache, which no page of this
/// run gave.
fn print_readers(
    cache: &Path,
    library: &Path,
    readers: &[Reader],
    variant: Variant,
) -> Result<(HashMap<String, Print>, Vec<ReaderSlots>), String> {
    let printed: Vec<Result<(Print, u32), String>> = (readers.par_iter())
        .map(|reader| print_reader(cache, library, reader, variant))
        .collect();
    let failed: Vec<&str> = (printed.iter())
        .filter_map(|print| print.as_ref().err())
        .map(String::as_str)
        .collect();
    if !failed.is_empty() {
        return Err(format!(
            "{} of {} members did not print, so no pair was scored: {}",
            failed.len(),
            readers.len(),
            failed.join("; ")
        ));
    }
    let (mut prints, mut rows, mut hit) = (HashMap::new(), Vec::new(), Vec::new());
    for (reader, printed) in readers.iter().zip(printed) {
        let (print, entries) = printed?;
        if print.hits > 0 {
            hit.push(reader.path.as_str());
        }
        rows.push(ReaderSlots {
            path: reader.path.clone(),
            pages: print.pages,
            entries,
            slots: print.slots.len(),
        });
        prints.insert(reader.path.clone(), print);
    }
    if !hit.is_empty() {
        return Err(format!(
            "answered from the fingerprint cache, not from their pages: {}",
            hit.join("; ")
        ));
    }
    Ok((prints, rows))
}

/// The dev run under `variant` into `out`: every reader printed once into
/// `out/fp-cache`, every pair scored again, and `slots.tsv` and
/// `scores.tsv` written; under today's print `control.txt` too, and a run
/// that does not reproduce the recorded tables fails. A finished run, a
/// used cache, a member missing from the library and a pair no reader reads
/// are refused before a page is read.
pub(super) fn dev(
    library: &Path,
    out: &Path,
    tables: &Tables,
    variant: Variant,
    stamp: &str,
) -> Result<(), String> {
    let scores = out.join("scores.tsv");
    if scores.exists() {
        return Err(format!(
            "{}: this print has run here already",
            scores.display()
        ));
    }
    let cache = out.join("fp-cache");
    cache_is_unused(&cache)?;
    let missing: Vec<&str> = (tables.readers.iter())
        .map(|reader| reader.path.as_str())
        .filter(|path| !library.join(path).exists())
        .collect();
    if !missing.is_empty() {
        return Err(format!(
            "not under {}: {}",
            library.display(),
            missing.join("; ")
        ));
    }
    let read: BTreeSet<&str> = (tables.readers.iter())
        .map(|reader| reader.path.as_str())
        .collect();
    let unread: BTreeSet<&str> = (tables.pairs.iter())
        .flat_map(|pair| [pair.a.as_str(), pair.b.as_str()])
        .filter(|path| !read.contains(path))
        .collect();
    if !unread.is_empty() {
        let unread: Vec<&str> = unread.into_iter().collect();
        return Err(format!(
            "read by a pair and by no reader, so in no direction: {}",
            unread.join("; ")
        ));
    }
    let (prints, slots) = print_readers(&cache, library, &tables.readers, variant)?;
    let rescored = rescore(&tables.pairs, &prints)?;
    put(&out.join("slots.tsv"), &slots_tsv(stamp, variant, &slots))?;
    put(&scores, &scores_tsv(stamp, variant, &rescored))?;
    if variant == Variant::Today {
        let (text, reproduced) = control_txt(stamp, &rescored, &tables.files);
        let file = out.join("control.txt");
        put(&file, &text)?;
        if !reproduced {
            return Err(format!(
                "today's print does not reproduce the recorded tables: {}",
                file.display()
            ));
        }
    }
    Ok(())
}

/// Writes `text` to `file`, its directory made first.
pub(super) fn put(file: &Path, text: &str) -> Result<(), String> {
    let fail = |e: std::io::Error| format!("{}: {e}", file.display());
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir).map_err(fail)?;
    }
    std::fs::write(file, text).map_err(fail)
}

pub(in crate::match_experiment) const SCORES_COLUMNS: &str = "line\tsource\ta\tb\ttruth\tkind\trecorded\tscore\t\
                              recorded_a_slots\trecorded_b_slots\ta_slots\tb_slots";
const SLOTS_COLUMNS: &str = "path\tpages\tentries\tslots";

/// A run's file opens with the stamp, then the print it was written under,
/// then its columns.
fn head(stamp: &str, variant: Variant, columns: &str) -> String {
    format!("{stamp}\n# print {}\n{columns}\n", variant.name())
}

/// The print a run's file was written under, and its rows, refused unless it
/// opens as [`head`] writes it.
pub(in crate::match_experiment) fn read_head<'t>(
    text: &'t str,
    columns: &str,
) -> Result<(Variant, std::str::Lines<'t>), String> {
    let mut lines = text.lines();
    if !lines.next().is_some_and(|stamp| stamp.starts_with("# ")) {
        return Err("no stamp on the first line".to_owned());
    }
    let print = (lines.next().and_then(|line| line.strip_prefix("# print ")))
        .ok_or("no print on the second line")?;
    let variant = Variant::from_name(print)?;
    if lines.next() != Some(columns) {
        return Err(format!("the columns are not {columns:?}"));
    }
    Ok((variant, lines))
}

/// `scores.tsv`: a row for every pair, its table's columns and what this
/// print gives it. Scores are written whole, as an `f64`'s shortest text
/// reads back to the same value: a wrong pair at a bar read back a unit
/// under it would leave the bar standing.
pub(super) fn scores_tsv(stamp: &str, variant: Variant, rescored: &[Rescored]) -> String {
    let mut out = head(stamp, variant, SCORES_COLUMNS);
    for r in rescored {
        let (pair, recorded) = (&r.pair, &r.pair.recorded);
        let _ = writeln!(
            out,
            "{}\t{:?}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
            pair.line.name(),
            pair.source,
            pair.a,
            pair.b,
            pair.truth,
            pair.kind,
            recorded.score,
            r.score,
            recorded.a_slots,
            recorded.b_slots,
            r.a_slots,
            r.b_slots,
        );
    }
    out
}

/// The print a `scores.tsv` was written under, and its pairs.
pub(super) fn read_scores(text: &str) -> Result<(Variant, Vec<Rescored>), String> {
    let (variant, rows) = read_head(text, SCORES_COLUMNS)?;
    let rescored = (rows.enumerate())
        .map(|(k, row)| read_score(row).map_err(|why| format!("row {}: {why}", k + 1)))
        .collect::<Result<_, _>>()?;
    Ok((variant, rescored))
}

fn read_score(row: &str) -> Result<Rescored, String> {
    let cells: Vec<&str> = row.split('\t').collect();
    let &[
        line,
        source,
        a,
        b,
        truth,
        kind,
        recorded,
        score,
        a_was,
        b_was,
        a_slots,
        b_slots,
    ] = cells.as_slice()
    else {
        return Err(format!("{} cells", cells.len()));
    };
    let number = |cell: &str| cell.parse::<f64>().map_err(|e| format!("{cell:?}: {e}"));
    let count = |cell: &str| cell.parse::<u32>().map_err(|e| format!("{cell:?}: {e}"));
    let line = (Line::ALL.into_iter())
        .find(|named| named.name() == line)
        .ok_or_else(|| format!("{line:?} is no line"))?;
    let source = (Source::ALL.into_iter())
        .find(|named| format!("{named:?}") == source)
        .ok_or_else(|| format!("{source:?} is no table"))?;
    Ok(Rescored {
        pair: LinePair {
            line,
            source,
            a: a.to_owned(),
            b: b.to_owned(),
            truth: truth.parse().map_err(|e| format!("{truth:?}: {e}"))?,
            kind: kind.to_owned(),
            recorded: Recorded {
                score: number(recorded)?,
                a_slots: count(a_was)?,
                b_slots: count(b_was)?,
            },
        },
        score: number(score)?,
        a_slots: count(a_slots)?,
        b_slots: count(b_slots)?,
    })
}

/// `slots.tsv`: each member's pages, the entries they were read from and
/// its slots under this print.
pub(super) fn slots_tsv(stamp: &str, variant: Variant, rows: &[ReaderSlots]) -> String {
    let mut out = head(stamp, variant, SLOTS_COLUMNS);
    for row in rows {
        let _ = writeln!(
            out,
            "{}\t{}\t{}\t{}",
            row.path, row.pages, row.entries, row.slots
        );
    }
    out
}

/// The print a `slots.tsv` was written under, and its members' rows.
pub(super) fn read_slots(text: &str) -> Result<(Variant, Vec<ReaderSlots>), String> {
    let (variant, rows) = read_head(text, SLOTS_COLUMNS)?;
    let rows = (rows.enumerate())
        .map(|(k, row)| {
            let cells: Vec<&str> = row.split('\t').collect();
            let &[path, pages, entries, slots] = cells.as_slice() else {
                return Err(format!("row {}: {} cells", k + 1, cells.len()));
            };
            let fail = |cell: &str| format!("row {}: {cell:?} is no count", k + 1);
            Ok(ReaderSlots {
                path: path.to_owned(),
                pages: pages.parse().map_err(|_| fail(pages))?,
                entries: entries.parse().map_err(|_| fail(entries))?,
                slots: slots.parse().map_err(|_| fail(slots))?,
            })
        })
        .collect::<Result<_, String>>()?;
    Ok((variant, rows))
}
