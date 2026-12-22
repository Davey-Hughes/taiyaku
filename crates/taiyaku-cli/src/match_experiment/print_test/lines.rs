//! Each line's pairs and their truth, read back from the evidence its own
//! measurement recorded, with that line's own classes. A variant is held to
//! the pairs today's bars were set on, so a pair here is exactly a row there.

use std::collections::{BTreeMap, HashMap, HashSet};

use serde::Deserialize;

use super::super::chapter_test::bars::{Class, classes};
use super::super::chapter_test::run::{
    PairRow as ChapterRow, copy_cell, read_scores as read_chapter_scores,
};
use super::super::features::containment_score;
use super::super::manifest::{Adjudication, Kind, Manifest, Member, Split, label, split_of};
use super::super::rule::{Rule, label_name};
use super::super::score::{split_name, sub_class};
use super::super::volume_test::bar::read_pr1;
use super::super::volume_test::members::{PairClass, TestMember, pair_class};
use super::super::volume_test::run::{edition_kind, read_scores};

/// A rule a pair is judged on and the bar it is held to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(super) enum Line {
    /// Two volumes, on V.
    Volume,
    /// A chapter against a volume, on C.
    ChapterInVolume,
    /// Two copies of one chapter, on C.
    Copy,
    /// A volume against a pack, on C.
    Pack,
}

/// The committed bars files, read as they stand rather than retyped: they
/// are frozen, so a figure copied out of them could only drift.
const VOLUME_BAR: &str = include_str!("../volume_test/bar.json");
const CHAPTER_BARS: &str = include_str!("../chapter_test/bars.json");
const PACK_BARS: &str = include_str!("../bars.json");

/// What a committed bars file holds under `key`. A missing or malformed key
/// is a broken checkout, not a case to handle, as the files never change.
fn frozen<T: serde::de::DeserializeOwned>(file: &str, text: &str, key: &str) -> T {
    let json: serde_json::Value =
        serde_json::from_str(text).unwrap_or_else(|e| panic!("{file}: {e}"));
    (json.get(key).cloned())
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_else(|| panic!("{file} holds no {} at {key}", std::any::type_name::<T>()))
}

impl Line {
    pub(super) const ALL: [Line; 4] = [Line::Volume, Line::ChapterInVolume, Line::Copy, Line::Pack];

    pub(super) fn name(self) -> &'static str {
        match self {
            Line::Volume => "volume",
            Line::ChapterInVolume => "chapter-in-volume",
            Line::Copy => "copy",
            Line::Pack => "pack",
        }
    }

    /// The bar today's print is held to, from the file that froze it.
    pub(super) fn today_bar(self) -> f64 {
        match self {
            Line::Volume => frozen("volume_test/bar.json", VOLUME_BAR, "bar"),
            Line::ChapterInVolume => {
                frozen("chapter_test/bars.json", CHAPTER_BARS, "chapter_in_volume")
            }
            Line::Copy => frozen("chapter_test/bars.json", CHAPTER_BARS, "copy"),
            Line::Pack => frozen("bars.json", PACK_BARS, "pack"),
        }
    }

    /// The highest wrong pair the file that froze today's bar records beside
    /// it, and its score; `None` for pack, whose file records the bar alone.
    pub(super) fn recorded_wrong(self) -> Option<(String, String, f64)> {
        let volume = |key| frozen("volume_test/bar.json", VOLUME_BAR, key);
        match self {
            Line::Volume => Some((
                volume("pair_a"),
                volume("pair_b"),
                frozen("volume_test/bar.json", VOLUME_BAR, "max_negative"),
            )),
            Line::ChapterInVolume => Some(frozen(
                "chapter_test/bars.json",
                CHAPTER_BARS,
                "chapter_in_volume_pair",
            )),
            Line::Copy => Some(frozen("chapter_test/bars.json", CHAPTER_BARS, "copy_pair")),
            Line::Pack => None,
        }
    }

    /// The tables this line's bar was first set on. Under today's print their
    /// highest wrong pair must give back the bar the file records, or the
    /// rescoring does not reproduce the measurement it stands on.
    pub(super) fn bar_setters(self) -> &'static [Source] {
        match self {
            Line::Volume => &[Source::Pr1Dev, Source::Pr1HeldOut],
            Line::ChapterInVolume | Line::Copy => &[Source::FiveADev],
            Line::Pack => &[Source::Pr1Dev],
        }
    }
}

/// How far above its highest wrong pair each line first set its bar. A bar
/// set again under a variant must use the same gap, or a variant would win by
/// a looser rule rather than a better print.
pub(super) const GAP: f64 = 0.15;

/// The recorded table a pair was read from. The files a run writes name it
/// as `Debug` spells it, as the control's lines do.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(super) enum Source {
    Pr1Dev,
    Pr1HeldOut,
    O340,
    FiveADev,
    FiveAHeldOut,
    O767,
}

impl Source {
    pub(super) const ALL: [Source; 6] = [
        Source::Pr1Dev,
        Source::Pr1HeldOut,
        Source::O340,
        Source::FiveADev,
        Source::FiveAHeldOut,
        Source::O767,
    ];
}

/// A pair's score and slots as its table recorded them under today's print,
/// `a_slots` being the recorded a's.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Recorded {
    pub score: f64,
    pub a_slots: u32,
    pub b_slots: u32,
}

/// One pair on one line. `a` and `b` are spelt and ordered as the table
/// recorded them, so a rescored pair is found again by its two paths whichever
/// side a variant makes the shorter.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct LinePair {
    pub line: Line,
    pub source: Source,
    pub a: String,
    pub b: String,
    pub truth: bool,
    pub kind: String,
    pub recorded: Recorded,
}

/// A member to print and the direction it reads in.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Reader {
    pub path: String,
    pub ltr: bool,
}

/// A rule's cell as a truth. `unlabelled` and `-` set no bar and are held to
/// none, so they are off the line.
fn truth(cell: &str) -> Option<bool> {
    match cell {
        "positive" => Some(true),
        "negative" => Some(false),
        _ => None,
    }
}

/// The first measurement's pairs on the volume and pack lines, dev then held
/// out.
///
/// A volume pair is a row of two volumes, as `volume_test::bar::derive` set
/// O340's bar on; any other volume-like pair never stood under that bar. A
/// row on either line must carry the label the manifest gives its pair,
/// since a row scored under other names would bring the wrong truth.
pub(super) fn pr1_pairs(m: &Manifest, dev: &str, held_out: &str) -> Result<Vec<LinePair>, String> {
    let at: HashMap<&str, &Member> = (m.members.iter())
        .map(|member| (member.path.as_str(), member))
        .collect();
    let member = |path: &str| {
        (at.get(path).copied()).ok_or_else(|| format!("{path}: not in PR 1's manifest"))
    };
    let mut pairs = Vec::new();
    for (source, text) in [(Source::Pr1Dev, dev), (Source::Pr1HeldOut, held_out)] {
        for row in read_pr1(text)? {
            let (a, b) = (member(&row.a)?, member(&row.b)?);
            let two_volumes = a.kind == Kind::Volume && b.kind == Kind::Volume;
            let volume = truth(&row.class).filter(|_| two_volumes);
            let pack = truth(&row.pack);
            if volume.is_none() && pack.is_none() {
                continue;
            }
            let labelled = label(m, a, b);
            let names = label_name(labelled);
            if row.label != names {
                return Err(format!(
                    "{} and {}: labelled {} in the scores but {names} by the manifest",
                    row.a, row.b, row.label
                ));
            }
            let pair = |line, truth, rule, score| LinePair {
                line,
                source,
                a: row.a.clone(),
                b: row.b.clone(),
                truth,
                kind: sub_class(rule, labelled, a, b),
                recorded: Recorded {
                    score,
                    a_slots: row.a_slots,
                    b_slots: row.b_slots,
                },
            };
            if let Some(truth) = volume {
                pairs.push(pair(Line::Volume, truth, Rule::Volume, row.v()));
            }
            if let Some(truth) = pack {
                let c = containment_score(row.long_paired, row.a_slots, row.span_b);
                pairs.push(pair(Line::Pack, truth, Rule::Pack, c));
            }
        }
    }
    Ok(pairs)
}

/// Whether the owner has called the pair the same book, either way round.
fn called_same(verdicts: &[Adjudication], a: &str, b: &str) -> bool {
    (verdicts.iter()).any(|v| v.same && ((v.a == a && v.b == b) || (v.a == b && v.b == a)))
}

/// O340's pairs, all on the volume line. A damaged pair is outside pass and
/// fail, so it is no pair here; a wrong pair the owner called the same book
/// is a true one. Each row's class must be the one its members give, since the
/// members are the owner's rulings and the kind is read from them.
pub(super) fn o340_pairs(
    members: &[TestMember],
    scores: &str,
    verdicts: &[Adjudication],
) -> Result<Vec<LinePair>, String> {
    let at: HashMap<&str, &TestMember> = (members.iter())
        .map(|member| (member.path.as_str(), member))
        .collect();
    let member = |path: &str| {
        (at.get(path).copied()).ok_or_else(|| format!("{path}: not one of O340's members"))
    };
    let (_, rows) = read_scores(scores)?;
    let mut pairs = Vec::new();
    for row in rows {
        let (a, b) = (member(&row.a)?, member(&row.b)?);
        let class = pair_class(a, b);
        if row.class != class {
            return Err(format!(
                "{} and {}: {:?} in the scores but {class:?} by the members",
                row.a, row.b, row.class
            ));
        }
        let truth = match class {
            PairClass::True => true,
            PairClass::Wrong => called_same(verdicts, &row.a, &row.b),
            PairClass::DifferentSplit => false,
            PairClass::Damaged => continue,
        };
        let kind = edition_kind(a, b);
        let kind = (kind.split_once(' ')).map_or(kind.as_str(), |(_, editions)| editions);
        pairs.push(LinePair {
            line: Line::Volume,
            source: Source::O340,
            kind: kind.to_owned(),
            truth,
            recorded: Recorded {
                score: row.v,
                a_slots: row.a_slots,
                b_slots: row.b_slots,
            },
            a: row.a,
            b: row.b,
        });
    }
    Ok(pairs)
}

/// The kind of copy a path names, by the first rule that applies. Mossyharbour
/// decides before a translator's prefix: its archives slice every page into
/// strips whoever made the chapter, and the strip is what a print must undo.
pub(super) fn family(path: &str) -> &'static str {
    let name = path.rsplit('/').next().unwrap_or(path);
    let translator = name.split_once('_').map(|(prefix, _)| prefix);
    let first = path.split('/').next().unwrap_or(path);
    if path
        .split('/')
        .any(|segment| segment == "Mossyharbour (EN)")
        || name.starts_with("Mossyharbour_")
    {
        "mossyharbour"
    } else if matches!(translator, Some("Official" | "VIZ Media")) {
        "official"
    } else if matches!(translator, Some("MangaPlus" | "MANGA Plus")) {
        "mangaplus"
    } else if first == "Raw" {
        "raw"
    } else if first == "Volumes" {
        "volume"
    } else {
        "translation"
    }
}

/// Every member the lines read, once each, by path. One print per member
/// serves every line, and its slots depend on the direction it is read in, so
/// a member two tables read in opposite directions has no one print to give.
pub(super) fn readers(lists: &[Vec<Reader>]) -> Result<Vec<Reader>, String> {
    let mut ltr: BTreeMap<&str, bool> = BTreeMap::new();
    for reader in lists.iter().flatten() {
        if let Some(before) = ltr.insert(&reader.path, reader.ltr)
            && before != reader.ltr
        {
            return Err(format!(
                "{}: read left to right by one table and right to left by another",
                reader.path
            ));
        }
    }
    Ok((ltr.into_iter())
        .map(|(path, ltr)| Reader {
            path: path.to_owned(),
            ltr,
        })
        .collect())
}

/// A chapter line's kind of copy: on chapter in volume, A's family in B's, A
/// being the chapter; on copy the two families, sorted so a pair names one
/// kind either way round.
fn chapter_kind(line: Line, a: &str, b: &str) -> String {
    if line == Line::ChapterInVolume {
        format!("{} in {}", family(a), family(b))
    } else {
        let mut two = [family(a), family(b)];
        two.sort_unstable();
        two.join("+")
    }
}

/// A row's two members, refused unless the manifest still makes the row the
/// pair of `split` it was scored as: a row scored under other names, or read
/// from the other split's table, would bring the wrong truth.
fn five_a_members(
    m: &Manifest,
    at: &HashMap<&str, usize>,
    split: Split,
    row: &ChapterRow,
) -> Result<(usize, usize), String> {
    let position = |path: &str| {
        (at.get(path).copied()).ok_or_else(|| format!("{path}: not a member of 5a's manifest"))
    };
    let (first, second) = (position(&row.a)?, position(&row.b)?);
    let (one, other) = (&m.members[first], &m.members[second]);
    let pair = format!("{} and {}", row.a, row.b);
    if row.split != split || split_of(one, other) != split {
        return Err(format!(
            "{pair}: not a pair of the {} table",
            split_name(split)
        ));
    }
    let named = label_name(label(m, one, other));
    let copy = copy_cell(m, first, second);
    if row.label != named || row.copy != copy {
        return Err(format!(
            "{pair}: scored as {} and {}, but the manifest makes it {named} and {copy}",
            row.label, row.copy
        ));
    }
    Ok((first, second))
}

/// 5a's pairs on the two chapter lines, dev then held out, each row classed
/// as `chapter_test::bars::classes` classes it, its 8-slot gate included,
/// under every verdict the owner has given on either split: a held-out pair
/// the owner has ruled on is as settled as a dev one. C is the row's, which
/// `read_scores` takes from the integers.
pub(super) fn five_a_pairs(
    m: &Manifest,
    dev: &str,
    held_out: &str,
    verdicts: &[Adjudication],
) -> Result<Vec<LinePair>, String> {
    let at: HashMap<&str, usize> = (m.members.iter().enumerate())
        .map(|(k, member)| (member.path.as_str(), k))
        .collect();
    // The owner's answers come first, so one on a pair the first measurement
    // also judged is the one read, as the bars read them.
    let judged = Manifest {
        members: m.members.clone(),
        adjudications: verdicts.iter().chain(&m.adjudications).cloned().collect(),
    };
    let mut pairs = Vec::new();
    for (source, split, text) in [
        (Source::FiveADev, Split::Dev, dev),
        (Source::FiveAHeldOut, Split::HeldOut, held_out),
    ] {
        let (_, rows) = read_chapter_scores(text)
            .map_err(|why| format!("5a's {} scores: {why}", split_name(split)))?;
        let members = (rows.iter())
            .map(|row| five_a_members(m, &at, split, row))
            .collect::<Result<Vec<_>, _>>()?;
        let (in_volume, copies) = classes(&judged, &rows, &members);
        for ((row, in_volume), copy) in rows.iter().zip(in_volume).zip(copies) {
            for (line, class) in [(Line::ChapterInVolume, in_volume), (Line::Copy, copy)] {
                let truth = match class {
                    Some(Class::Positive) => true,
                    Some(Class::Negative) => false,
                    Some(Class::Unlabelled) | None => continue,
                };
                pairs.push(LinePair {
                    line,
                    source,
                    a: row.a.clone(),
                    b: row.b.clone(),
                    truth,
                    kind: chapter_kind(line, &row.a, &row.b),
                    recorded: Recorded {
                        score: row.c,
                        a_slots: row.a_slots,
                        b_slots: row.b_slots,
                    },
                });
            }
        }
    }
    Ok(pairs)
}

/// One of O767's pairs as `o767_pairs.json` holds it: its line and truth, the
/// direction O767 read it in, and the C and slots O767 recorded under today's
/// print.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct O767Pair {
    name: String,
    a: String,
    b: String,
    ltr: bool,
    line: String,
    truth: bool,
    c: f64,
    a_slots: u32,
    b_slots: u32,
}

fn read_o767(json: &str) -> Result<Vec<O767Pair>, String> {
    serde_json::from_str(json).map_err(|e| format!("o767_pairs.json: {e}"))
}

/// O767's pairs, every one on a chapter line.
pub(super) fn o767_pairs(json: &str) -> Result<Vec<LinePair>, String> {
    (read_o767(json)?.into_iter())
        .map(|p| {
            let line = ([Line::ChapterInVolume, Line::Copy].into_iter())
                .find(|line| line.name() == p.line)
                .ok_or_else(|| format!("{}: {:?} is not a chapter line", p.name, p.line))?;
            Ok(LinePair {
                line,
                source: Source::O767,
                kind: chapter_kind(line, &p.a, &p.b),
                truth: p.truth,
                recorded: Recorded {
                    score: p.c,
                    a_slots: p.a_slots,
                    b_slots: p.b_slots,
                },
                a: p.a,
                b: p.b,
            })
        })
        .collect()
}

/// The members O767's pairs read, each once, in the direction O767 read it.
pub(super) fn o767_readers(json: &str) -> Result<Vec<Reader>, String> {
    let read: Vec<Reader> = (read_o767(json)?.into_iter())
        .flat_map(|p| [p.a, p.b].map(|path| Reader { path, ltr: p.ltr }))
        .collect();
    readers(&[read])
}

/// O767's pairs but those 5a holds on the same line, which are kept once, as
/// 5a's: a pair counted twice would weigh twice among a line's pairs. A pair
/// 5a holds on no line, such as two chapters its copy rule leaves off for
/// their different numbers, stays O767's.
pub(super) fn o767_not_in_five_a(o767: Vec<LinePair>, five_a: &[LinePair]) -> Vec<LinePair> {
    let held: HashSet<(Line, &str, &str)> = (five_a.iter())
        .flat_map(|p| {
            let (a, b) = (p.a.as_str(), p.b.as_str());
            [(p.line, a, b), (p.line, b, a)]
        })
        .collect();
    (o767.into_iter())
        .filter(|p| !held.contains(&(p.line, p.a.as_str(), p.b.as_str())))
        .collect()
}
