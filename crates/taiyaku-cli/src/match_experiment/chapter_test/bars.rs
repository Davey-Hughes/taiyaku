//! The chapters test's bars, each set on the dev scores and the owner's dev
//! verdicts alone, and `bars.json`, which freezes them before any held-out
//! page is read.

use std::collections::{BTreeSet, HashMap};
use std::fmt::Write as _;

use serde::{Deserialize, Serialize};

use super::super::manifest::{Adjudication, Label, Manifest, Split, label, split_of, verdict_on};
use super::super::rule::{GAP, MIN_CHAPTER_SLOTS, dev_outcome, label_name};
use super::super::volume_test::bar::sha256_hex;
use super::pairs::{CopyClass, chapter_kind, copy_class, volume_kind};
use super::run::{PairRow, copy_cell, read_scores};

/// Copies at or above the copy bar must cover this many different numbers
/// before two folders are one series. It is frozen with the bars, so the
/// held-out run cannot choose it after seeing its copies.
pub(super) const LINK_NUMBERS: u32 = 2;

/// Chapters line 6 may place by number in a volume their truth puts them
/// outside, frozen with the bars for the same reason.
pub(super) const WRONG_PLACEMENTS: u32 = 0;

/// The members and names the bars are frozen over, digested so a change to
/// either after the freeze shows.
const MEMBERS_JSON: &str = include_str!("members.json");
const NAMES_TSV: &str = include_str!("names.tsv");

/// A rule's highest dev negative: its two members and its C.
pub(super) type Negative = (String, String, f64);

/// `bars.json`. A bar is `None` where none fits; its pair is the highest dev
/// negative, the one it stands on or the one that leaves no room for it, and
/// `None` only when the rule met no negative. No stamp: deriving again from
/// the same files must give the same bytes.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Frozen {
    pub chapter_in_volume: Option<f64>,
    pub chapter_in_volume_pair: Option<Negative>,
    pub copy: Option<f64>,
    pub copy_pair: Option<Negative>,
    pub gap: f64,
    pub link_numbers: u32,
    pub wrong_placements: u32,
    pub members_sha256: String,
    pub pairs_sha256: String,
    pub names_sha256: String,
    pub dev_scores_sha256: String,
    pub dev_verdicts_sha256: String,
}

impl Frozen {
    /// The text `bars.json` holds.
    pub(super) fn text(&self) -> String {
        serde_json::to_string_pretty(self).expect("the bars serialise") + "\n"
    }
}

pub(super) fn read_frozen(text: &str) -> Result<Frozen, String> {
    serde_json::from_str(text).map_err(|e| format!("bars.json: {e}"))
}

/// A pair as one rule reads it; a pair outside the rule's gates has none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::match_experiment) enum Class {
    Positive,
    Negative,
    Unlabelled,
}

fn class_name(class: Option<Class>) -> &'static str {
    match class {
        Some(Class::Positive) => "positive",
        Some(Class::Negative) => "negative",
        Some(Class::Unlabelled) => "unlabelled",
        None => "-",
    }
}

/// Lines 1 and 2's reading of a label. Every label is named, so a new one
/// fails to compile here until it is placed.
pub(super) fn chapter_in_volume_class(label: Label) -> Option<Class> {
    use Label as L;
    match label {
        L::ChapterIn => Some(Class::Positive),
        L::ChapterNotIn | L::OtherSeries { .. } | L::CoverStories => Some(Class::Negative),
        L::Unlabelled => Some(Class::Unlabelled),
        L::SameVolume { .. }
        | L::Neighbour
        | L::SameSeriesOther
        | L::PackOverlap
        | L::InPack
        | L::NotInPack
        | L::InCollected
        | L::NotInCollected
        | L::Omnibus => None,
    }
}

/// Line 3's reading of two chapters by name and the owner's answer. A pair
/// named as one book is relabelled only by "same", as `manifest::label`
/// relabels.
pub(super) fn copy_rule_class(class: CopyClass, same: Option<bool>) -> Option<Class> {
    match (class, same) {
        (CopyClass::DifferentNumber, _) => None,
        (CopyClass::Copy, _) | (CopyClass::Wrong | CopyClass::Unlabelled, Some(true)) => {
            Some(Class::Positive)
        }
        (CopyClass::Wrong, _) | (CopyClass::Unlabelled, Some(false)) => Some(Class::Negative),
        (CopyClass::Unlabelled, None) => Some(Class::Unlabelled),
    }
}

/// One rule's bar over `rows` read as `classes`; its highest negative, the
/// first of two equal ones, so a rerun names the same pair; and why the bar
/// cannot be frozen yet, where an unlabelled pair at or above it awaits the
/// owner. An answer on such a pair can only raise the bar or leave it, as
/// only negatives set a bar: "no" makes a negative above the one the bar
/// stands on, and "yes" a positive.
fn bar(
    rule: &str,
    rows: &[PairRow],
    classes: &[Option<Class>],
) -> (Option<f64>, Option<Negative>, Option<String>) {
    let scored: Vec<(bool, f64)> = (rows.iter().zip(classes))
        .filter_map(|(row, class)| match class {
            Some(Class::Positive) => Some((true, row.c)),
            Some(Class::Negative) => Some((false, row.c)),
            _ => None,
        })
        .collect();
    let bar = dev_outcome(&scored).bar;
    let highest = (rows.iter().zip(classes))
        .filter(|(_, class)| **class == Some(Class::Negative))
        .fold(None, |best: Option<&PairRow>, (row, _)| match best {
            Some(kept) if kept.c >= row.c => Some(kept),
            _ => Some(row),
        });
    let unfrozen = bar.and_then(|bar| {
        let waiting: Vec<String> = (rows.iter().zip(classes))
            .filter(|(row, class)| **class == Some(Class::Unlabelled) && row.c >= bar)
            .map(|(row, _)| format!("{} and {} (C {:.6})", row.a, row.b, row.c))
            .collect();
        (!waiting.is_empty()).then(|| {
            format!(
                "{} unlabelled dev pairs at or above the {rule} bar {bar} have no verdict: {}",
                waiting.len(),
                waiting.join("; ")
            )
        })
    });
    (
        bar,
        highest.map(|row| (row.a.clone(), row.b.clone(), row.c)),
        unfrozen,
    )
}

fn position(at: &HashMap<&str, usize>, path: &str) -> Result<usize, String> {
    (at.get(path).copied()).ok_or_else(|| format!("{path}: not a member of the chapters test"))
}

/// Each row's two members, refused unless the manifest still makes the row
/// the dev pair it was scored as.
fn scored_pairs(
    m: &Manifest,
    at: &HashMap<&str, usize>,
    rows: &[PairRow],
) -> Result<Vec<(usize, usize)>, String> {
    let mut pairs = Vec::with_capacity(rows.len());
    for row in rows {
        let (first, second) = (position(at, &row.a)?, position(at, &row.b)?);
        let (one, other) = (&m.members[first], &m.members[second]);
        let pair = format!("{} and {}", row.a, row.b);
        if row.split != Split::Dev || split_of(one, other) != Split::Dev {
            return Err(format!("{pair}: a held-out pair in the dev scores"));
        }
        let named = label_name(label(m, one, other));
        let copy = copy_cell(m, first, second);
        if row.label != named || row.copy != copy {
            return Err(format!(
                "{pair}: scored as {} and {}, but the manifest makes it {named} and {copy}",
                row.label, row.copy
            ));
        }
        pairs.push((first, second));
    }
    Ok(pairs)
}

/// The verdicts on dev pairs, in the file's order; each must name a pair the
/// dev scores hold, once.
pub(super) fn dev_verdicts(
    m: &Manifest,
    at: &HashMap<&str, usize>,
    pairs: &[(usize, usize)],
    all: &[Adjudication],
) -> Result<Vec<Adjudication>, String> {
    let mut ruled = BTreeSet::new();
    let mut dev = Vec::new();
    for verdict in all {
        let (first, second) = (position(at, &verdict.a)?, position(at, &verdict.b)?);
        if split_of(&m.members[first], &m.members[second]) == Split::HeldOut {
            continue;
        }
        let named = |&pair: &(usize, usize)| pair == (first, second) || pair == (second, first);
        let Some(row) = pairs.iter().position(named) else {
            return Err(format!(
                "{} and {}: a verdict on a dev pair never scored",
                verdict.a, verdict.b
            ));
        };
        if !ruled.insert(row) {
            return Err(format!(
                "{} and {}: two verdicts on one pair",
                verdict.a, verdict.b
            ));
        }
        dev.push(verdict.clone());
    }
    Ok(dev)
}

/// Each row as lines 1 and 2 read it and as line 3 reads it, under the
/// owner's verdicts in `judged`, of either split.
pub(in crate::match_experiment) fn classes(
    judged: &Manifest,
    rows: &[PairRow],
    pairs: &[(usize, usize)],
) -> (Vec<Option<Class>>, Vec<Option<Class>>) {
    let mut in_volume = Vec::with_capacity(rows.len());
    let mut copies = Vec::with_capacity(rows.len());
    for (row, &(first, second)) in rows.iter().zip(pairs) {
        let (one, other) = (&judged.members[first], &judged.members[second]);
        // The rule covers pairs whose A is the chapter: with the chapter as
        // B, C measures how much of the volume lies in the chapter.
        let chapter_slots =
            (chapter_kind(one.kind) && volume_kind(other.kind)).then_some(row.a_slots);
        in_volume.push(
            chapter_slots
                .filter(|&slots| slots >= MIN_CHAPTER_SLOTS)
                .and_then(|_| chapter_in_volume_class(label(judged, one, other))),
        );
        let two_chapters = chapter_kind(one.kind) && chapter_kind(other.kind);
        copies.push(
            (two_chapters && row.a_slots.min(row.b_slots) >= MIN_CHAPTER_SLOTS)
                .then(|| {
                    let same = verdict_on(judged, &one.path, &other.path).map(|v| v.same);
                    copy_rule_class(copy_class(judged, first, second), same)
                })
                .flatten(),
        );
    }
    (in_volume, copies)
}

/// The bars `scores`, the dev `scores.tsv`, and the verdicts in
/// `verdicts` derive, refused while an unlabelled dev pair at or above a bar
/// has no verdict. Only verdicts on dev pairs are read, and only they are
/// digested: held-out verdicts join the file after the freeze, and the bars
/// must derive the same once they have.
pub(super) fn derive(m: &Manifest, scores: &str, verdicts: &str) -> Result<Frozen, String> {
    let (frozen, unfrozen) = standing(m, scores, verdicts)?;
    match unfrozen.into_iter().next() {
        Some(why) => Err(why),
        None => Ok(frozen),
    }
}

/// The bars as the dev scores and verdicts stand, and why each that cannot
/// be frozen yet cannot: the bars a dev round puts pairs to the owner by.
pub(super) fn standing(
    m: &Manifest,
    scores: &str,
    verdicts: &str,
) -> Result<(Frozen, Vec<String>), String> {
    let (_, rows) = read_scores(scores).map_err(|why| format!("the dev scores: {why}"))?;
    let all: Vec<Adjudication> =
        serde_json::from_str(verdicts).map_err(|e| format!("verdicts.json: {e}"))?;
    let at: HashMap<&str, usize> = (m.members.iter().enumerate())
        .map(|(k, member)| (member.path.as_str(), k))
        .collect();
    let pairs = scored_pairs(m, &at, &rows)?;
    let dev = dev_verdicts(m, &at, &pairs, &all)?;
    // The owner's answers come first, so one on a pair the first measurement
    // also judged is the one read.
    let judged = Manifest {
        members: m.members.clone(),
        adjudications: dev.iter().chain(&m.adjudications).cloned().collect(),
    };
    let (in_volume, copies) = classes(&judged, &rows, &pairs);
    let (chapter_in_volume, chapter_in_volume_pair, unfrozen_in_volume) =
        bar("chapter-in-volume", &rows, &in_volume);
    let (copy, copy_pair, unfrozen_copy) = bar("copy", &rows, &copies);

    let mut pairs_text = String::new();
    for ((row, civ), copy) in rows.iter().zip(&in_volume).zip(&copies) {
        let _ = writeln!(
            pairs_text,
            "{}\t{}\t{}\t{}",
            row.a,
            row.b,
            class_name(*civ),
            class_name(*copy)
        );
    }
    let dev_text = serde_json::to_string(&dev).expect("verdicts serialise");
    let frozen = Frozen {
        chapter_in_volume,
        chapter_in_volume_pair,
        copy,
        copy_pair,
        gap: GAP,
        link_numbers: LINK_NUMBERS,
        wrong_placements: WRONG_PLACEMENTS,
        members_sha256: sha256_hex(MEMBERS_JSON),
        pairs_sha256: sha256_hex(&pairs_text),
        names_sha256: sha256_hex(NAMES_TSV),
        dev_scores_sha256: sha256_hex(scores),
        dev_verdicts_sha256: sha256_hex(&dev_text),
    };
    let unfrozen = [unfrozen_in_volume, unfrozen_copy].into_iter().flatten();
    Ok((frozen, unfrozen.collect()))
}
