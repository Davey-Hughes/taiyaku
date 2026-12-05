//! Whether this code still gives the scores the first measurement gave.
//!
//! The chapters test reads its scores beside the first measurement's, which
//! holds only while the fingerprints and the solver are unmoved, so ten of
//! its dev pairs are fingerprinted again from nothing and must come out the
//! same. A held-out member is refused by its name before any page is read,
//! as no held-out page may be fingerprinted before the freeze.

use std::collections::BTreeSet;
use std::path::Path;

use serde::Deserialize;

use super::super::Log;
use super::super::manifest::{Source, Split};
use super::super::score::score_pairs;
use super::super::volume_test::bar::{Pr1Row, read_pr1};
use super::super::volume_test::control::{differs, find, fresh_prints, new_cache};
use super::members::manifest;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pair {
    a: String,
    b: String,
}

/// The sampled pairs, as `control_pairs.json` lists them.
pub(super) fn control_pairs() -> Vec<(String, String)> {
    let listed: Vec<Pair> =
        serde_json::from_str(include_str!("control_pairs.json")).expect("the pairs parse");
    listed.into_iter().map(|pair| (pair.a, pair.b)).collect()
}

/// The first measurement's printed C for `row`. The chapter rule reads C,
/// which `Pr1Row` does not keep, and C can move while V stays put: it reads
/// B's span too. `read_pr1` has checked the columns, so C is the nineteenth
/// cell.
fn c_cell<'t>(text: &'t str, row: &Pr1Row) -> Result<&'t str, String> {
    let start = format!("{}\t{}\t", row.a, row.b);
    (text.lines())
        .find(|line| line.starts_with(&start))
        .and_then(|line| line.split('\t').nth(18))
        .ok_or_else(|| format!("{} and {}: no C in PR 1's scores", row.a, row.b))
}

/// Rescores the sample and compares it with the first measurement's dev
/// rows. Everything that can be refused from the names is refused before the
/// first page is read.
pub(super) fn run(library: &Path, ev: &Path, pr1: &Path, log: &mut Log) -> Result<(), String> {
    let m = manifest();
    let file = pr1.join("dev/scores.tsv");
    let text = std::fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?;
    let dev = read_pr1(&text).map_err(|why| format!("{}: {why}", file.display()))?;
    let sample = control_pairs();
    let position = |path: &str| {
        let k = (m.members.iter().position(|x| x.path == path))
            .ok_or_else(|| format!("{path}: not in the chapters test's manifest"))?;
        if m.members[k].split == Split::HeldOut {
            return Err(format!("{path}: held out, so never read before the freeze"));
        }
        Ok(k)
    };
    let listed = (sample.iter())
        .map(|(a, b)| Ok(((position(a)?, position(b)?), Source::Explicit)))
        .collect::<Result<Vec<_>, String>>()?;
    let rows = (sample.iter())
        .map(|(a, b)| find(a, b, &dev, &[]))
        .collect::<Result<Vec<_>, _>>()?;
    let printed_c = (rows.iter())
        .map(|row| c_cell(&text, row))
        .collect::<Result<Vec<_>, _>>()?;
    let need: BTreeSet<usize> = listed.iter().flat_map(|&((a, b), _)| [a, b]).collect();
    let need: Vec<usize> = need.into_iter().collect();

    let prints = fresh_prints(&new_cache(ev)?, library, &m, &need)?;
    let (scored, unscored) = score_pairs(&m, &prints, &listed);
    if !unscored.is_empty() {
        return Err(format!("{} pairs were not scored", unscored.len()));
    }
    let mut failures = Vec::new();
    for ((score, row), then) in scored.iter().zip(&rows).zip(printed_c) {
        let pair = format!("{} and {}", row.a, row.b);
        let now = format!("{:.6}", score.features.containment);
        let mut why: Vec<String> = differs(row, &score.features, score.runs)
            .into_iter()
            .collect();
        if then != now {
            why.push(format!("C was {then} in PR 1 and is {now} now"));
        }
        if why.is_empty() {
            log.line(&format!("reproduced: {pair}: V {} C {then}", row.v_cell));
        } else {
            let why = why.join(", ");
            log.line(&format!("differs: {pair}: {why}"));
            failures.push(format!("{pair}: {why}"));
        }
    }
    if !failures.is_empty() {
        return Err(format!(
            "{} of {} pairs differ from PR 1: {}",
            failures.len(),
            rows.len(),
            failures.join("; ")
        ));
    }
    log.line(&format!("control: {0} of {0} pairs reproduced", rows.len()));
    Ok(())
}
