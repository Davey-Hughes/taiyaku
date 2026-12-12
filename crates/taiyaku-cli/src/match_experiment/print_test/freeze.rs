//! The chosen print's bars and prediction, derived from the four dev tables.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{self, Write as _};
use std::path::Path;

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::value::RawValue;

use super::super::volume_test::bar::sha256_hex;
use super::Variant;
use super::choose::{Choice, chapters_brought, check_today_control, choose, line_result};
use super::held_out::{NewMember, name_digest};
use super::lines::{GAP, Line};
use super::rescore::{Rescored, read_scores};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::match_experiment) struct FrozenPrint {
    pub print: String,
    pub gap: f64,
    pub lines: BTreeMap<String, FrozenLine>,
    pub dev_scores_sha256: BTreeMap<String, String>,
    pub members_sha256: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::match_experiment) struct FrozenLine {
    #[serde(deserialize_with = "exact_bar")]
    pub bar: f64,
    pub kept: bool,
    pub highest_wrong: Option<(String, String, f64)>,
}

/// `print_test/bars.json` as the checkout holds it, which the server's bars
/// are held to.
pub(in crate::match_experiment) fn frozen_print() -> FrozenPrint {
    serde_json::from_str(include_str!("bars.json"))
        .unwrap_or_else(|e| panic!("print_test/bars.json: {e}"))
}

impl FrozenPrint {
    /// The bar frozen for `line`, a panic naming the line where none is.
    pub(in crate::match_experiment) fn bar(&self, line: &str) -> f64 {
        (self.lines.get(line))
            .unwrap_or_else(|| panic!("print_test/bars.json has no {line} line"))
            .bar
    }
}

fn exact_bar<'de, D: Deserializer<'de>>(de: D) -> Result<f64, D::Error> {
    // Rounding the JSON decimal one ULP up could let a wrong pair at the bar pass.
    let value = <&RawValue>::deserialize(de)?;
    value.get().parse().map_err(serde::de::Error::custom)
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Prediction {
    pub print: String,
    pub lines: BTreeMap<String, PredictedLine>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct PredictedLine {
    pub wrong_at_bar: u32,
    pub shares: BTreeMap<String, Share>,
    pub built_in: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Share {
    pub at_bar: usize,
    pub of: usize,
}

pub(super) fn frozen_texts(
    dev: &BTreeMap<Variant, String>,
    members: &[NewMember],
) -> Result<(String, String), String> {
    let (bars, prediction) = derive(dev, &read_runs(dev)?, members)?;
    Ok((json(&bars)?, json(&prediction)?))
}

fn derive(
    dev: &BTreeMap<Variant, String>,
    runs: &BTreeMap<Variant, Vec<Rescored>>,
    members: &[NewMember],
) -> Result<(FrozenPrint, Prediction), String> {
    let results = runs
        .iter()
        .map(|(&variant, rows)| {
            let lines = Line::ALL.map(|line| line_result(rows, line)).to_vec();
            let chapters = chapters_brought(rows, Line::ChapterInVolume.today_bar());
            (variant, (lines, chapters))
        })
        .collect();
    let Choice::Chosen(variant) = choose(&results) else {
        return Err("no print is eligible to freeze".to_owned());
    };
    let mut bars = FrozenPrint {
        print: variant.name().to_owned(),
        gap: GAP,
        lines: BTreeMap::new(),
        dev_scores_sha256: dev
            .iter()
            .map(|(variant, text)| (variant.name().to_owned(), sha256_hex(text)))
            .collect(),
        members_sha256: name_digest(members),
    };
    let mut prediction = Prediction {
        print: bars.print.clone(),
        lines: BTreeMap::new(),
    };
    for result in &results[&variant].0 {
        let name = result.line.name();
        let bar = result
            .bar
            .ok_or_else(|| format!("{} has no bar on {name}", variant.name()))?;
        bars.lines.insert(
            name.to_owned(),
            FrozenLine {
                bar,
                kept: !result.reset,
                highest_wrong: result.highest_wrong.clone(),
            },
        );
        prediction.lines.insert(
            name.to_owned(),
            predict_line(&runs[&variant], result.line, bar),
        );
    }
    Ok((bars, prediction))
}

fn read_runs(dev: &BTreeMap<Variant, String>) -> Result<BTreeMap<Variant, Vec<Rescored>>, String> {
    let mut runs = BTreeMap::new();
    for variant in Variant::ALL {
        let file = format!("{}/scores.tsv", variant.name());
        let text = dev
            .get(&variant)
            .ok_or_else(|| format!("{file}: missing"))?;
        let (under, rows) = read_scores(text).map_err(|why| format!("{file}: {why}"))?;
        if under != variant {
            return Err(format!("{file}: written under the {} print", under.name()));
        }
        if rows
            .iter()
            .any(|row| !row.score.is_finite() || !row.pair.recorded.score.is_finite())
        {
            return Err(format!("{file}: a score is not finite"));
        }
        runs.insert(variant, rows);
    }
    for (&variant, rows) in &runs {
        if rows
            .iter()
            .map(|row| &row.pair)
            .ne(runs[&Variant::Today].iter().map(|row| &row.pair))
        {
            return Err(format!(
                "{}/scores.tsv: not the pairs today's run holds",
                variant.name()
            ));
        }
    }
    Ok(runs)
}

fn predict_line(rows: &[Rescored], line: Line, bar: f64) -> PredictedLine {
    let built_in: &[&str] = match line {
        Line::Volume => &["neighbour", "other adaptation", "spin-off"],
        Line::ChapterInVolume => &["partner", "newer than any volume"],
        Line::Copy => &["partner", "same number, other series"],
        Line::Pack => &["other game", "not inside"],
    };
    let mut shares = BTreeMap::new();
    for row in rows
        .iter()
        .filter(|row| row.pair.line == line && row.pair.truth)
    {
        let share = shares
            .entry(row.pair.kind.clone())
            .or_insert(Share { at_bar: 0, of: 0 });
        share.of += 1;
        share.at_bar += usize::from(row.score >= bar);
    }
    PredictedLine {
        wrong_at_bar: 0,
        shares,
        built_in: built_in.iter().map(|&family| family.to_owned()).collect(),
    }
}

fn json(value: &impl Serialize) -> Result<String, String> {
    serde_json::to_string_pretty(value)
        .map(|text| text + "\n")
        .map_err(|e| e.to_string())
}

/// Freeze once, from the same four scores tables that `print_choice` used.
pub(super) fn write(dev: &Path, out: &Path, members: &[NewMember]) -> Result<(), String> {
    let bars = out.join("bars.json");
    let prediction = out.join("prediction.json");
    for path in [&bars, &prediction] {
        match fs::symlink_metadata(path) {
            Ok(_) => return Err(format!("{}: already frozen", path.display())),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(file_error(path, &e)),
        }
    }
    let dev_texts = Variant::ALL
        .into_iter()
        .map(|variant| {
            let path = dev.join(variant.name()).join("scores.tsv");
            read(&path).map(|text| (variant, text))
        })
        .collect::<Result<_, _>>()?;
    let runs = read_runs(&dev_texts)?;
    let today = Variant::Today;
    check_today_control(
        &dev.join(today.name()).join("scores.tsv"),
        dev_texts[&today].lines().next().unwrap_or_default(),
        &runs[&today],
    )?;
    let (frozen, predicted) = derive(&dev_texts, &runs, members)?;
    check_choice(&dev.join("choice.txt"), &frozen)?;
    let (bars_text, prediction_text) = (json(&frozen)?, json(&predicted)?);

    // Exclusive creation keeps another freeze from replacing either file.
    // If a write fails, remove only the files this invocation created.
    let mut bars_file = File::create_new(&bars).map_err(|e| file_error(&bars, &e))?;
    let mut prediction_file = match File::create_new(&prediction) {
        Ok(file) => file,
        Err(e) => {
            drop(bars_file);
            return Err(undo(file_error(&prediction, &e), &[&bars]));
        }
    };
    let result = bars_file
        .write_all(bars_text.as_bytes())
        .map_err(|e| file_error(&bars, &e))
        .and_then(|()| {
            prediction_file
                .write_all(prediction_text.as_bytes())
                .map_err(|e| file_error(&prediction, &e))
        });
    drop(prediction_file);
    drop(bars_file);
    result.map_err(|why| undo(why, &[&prediction, &bars]))
}

fn check_choice(path: &Path, frozen: &FrozenPrint) -> Result<(), String> {
    let text = read(path)?;
    let choices: Vec<&str> = text
        .lines()
        .filter_map(|line| line.strip_prefix("choice: "))
        .collect();
    let [recorded] = choices.as_slice() else {
        return Err(format!("{}: expected one choice line", path.display()));
    };
    let (chosen, _) = recorded
        .split_once(" (")
        .filter(|(_, clause)| clause.ends_with(')'))
        .ok_or_else(|| format!("{}: malformed choice line", path.display()))?;
    if chosen != frozen.print {
        return Err(format!(
            "{}: recorded choice {chosen} disagrees with {} from scores.tsv",
            path.display(),
            frozen.print
        ));
    }

    let prefix = format!("  {chosen}\tbar ");
    let mut recorded_bars = BTreeMap::new();
    let mut line = "";
    let bar_rows = text
        .lines()
        .skip_while(|row| !frozen.lines.contains_key(*row))
        .take_while(|row| !row.is_empty());
    for row in bar_rows {
        if frozen.lines.contains_key(row) {
            line = row;
            continue;
        }
        let Some((bar, _)) = row.strip_prefix(&prefix).and_then(|r| r.split_once('\t')) else {
            continue;
        };
        if recorded_bars.insert(line, bar).is_some() {
            return Err(format!(
                "{}: duplicate {chosen} bar on {line}",
                path.display()
            ));
        }
    }
    for (line, frozen_line) in &frozen.lines {
        let bar = recorded_bars
            .get(line.as_str())
            .ok_or_else(|| format!("{}: missing {chosen} bar on {line}", path.display()))?;
        // choice.txt prints the shortest decimal that round-trips to the bar.
        if bar.parse::<f64>() != Ok(frozen_line.bar) {
            return Err(format!(
                "{}: {chosen} bar on {line} is {bar}, but scores.tsv gives {}",
                path.display(),
                frozen_line.bar
            ));
        }
    }
    Ok(())
}

fn read(path: &Path) -> Result<String, String> {
    fs::read_to_string(path).map_err(|e| file_error(path, &e))
}

fn file_error(path: &Path, error: &io::Error) -> String {
    format!("{}: {error}", path.display())
}

fn undo(mut why: String, paths: &[&Path]) -> String {
    for path in paths {
        if let Err(e) = fs::remove_file(path) {
            why.push_str(&format!("; could not remove {}: {e}", path.display()));
        }
    }
    why
}
