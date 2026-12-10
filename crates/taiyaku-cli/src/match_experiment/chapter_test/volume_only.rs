//! Line 5 with each chapter's votes counted for volume files only, the
//! owner's call for the server's chapter lookup, measured on 5a's material
//! before the match pass is built on it (O766). It finds the fewest leaders a
//! chapter can keep with no chapter losing a volume that anchors it. The
//! count is chosen after reading the held-out figures, so it is a diagnosis,
//! not a bar.
//!
//! It reads 5a's tables, 5a's report and the prints of a copy of 5a's
//! fingerprint cache, and writes into its own evidence directory alone, as
//! 5a's evidence must stay as its runs left it.

use std::collections::{BTreeMap, HashMap};
use std::fmt::Write as _;
use std::path::Path;

use rayon::prelude::*;
use taiyaku_core::PageHash;

use super::super::features::{aligned, oriented};
use super::super::lookup::{Index, LEADERS, Row, at, index, print_all, votes};
use super::super::manifest::{Adjudication, Manifest, Split, label, verdict_on};
use super::super::rule::MIN_CHAPTER_SLOTS;
use super::super::score::split_name;
use super::bars::{Class, Frozen, chapter_in_volume_class};
use super::judge::{DEV_WIDTH, LABEL_WIDTH, Ruled, Scene, ruled};
use super::members::in_no_held_volume;
use super::pairs::{chapter_kind, volume_kind};
use super::run::{PairRow, tables};
use crate::fingerprint::variant::Variant;

/// The most leaders read.
pub(super) const MOST_LEADERS: usize = 10;

const SPLITS: [Split; 2] = [Split::Dev, Split::HeldOut];

/// Each member's slots by manifest position, `None` for one not printed.
type Slots<'p> = [Option<&'p [PageHash]>];

/// An index of the slots of the members `keep` admits. Every other member is
/// indexed as holding nothing, so a vote's member number stays its manifest
/// position, as `lookup::lookup_all` keeps it, and ties fall as 5a's did.
pub(super) fn kept_index(slots: &Slots, keep: impl Fn(usize) -> bool) -> Index {
    let kept: Vec<Vec<PageHash>> = (slots.iter().enumerate())
        .map(|(k, s)| match s {
            Some(s) if keep(k) => s.to_vec(),
            _ => Vec::new(),
        })
        .collect();
    index(&kept)
}

/// Member `query`'s volume files, most votes first: [`votes`] over `idx`,
/// keeping volumes, packs and omnibuses, as 5a's run kept a chapter's.
pub(super) fn volume_leaders(
    idx: &Index,
    m: &Manifest,
    query: usize,
    slots: &[PageHash],
) -> Vec<usize> {
    let query = u32::try_from(query).expect("a member's position fits u32");
    (votes(idx, query, slots).into_iter())
        .map(|(member, _)| at(member))
        .filter(|&t| volume_kind(m.members[t].kind))
        .collect()
}

/// Line 5's chapters on `split`, as 5a's `judge::asks` takes them: a chapter
/// of the split of 8 slots or more that the truth puts inside a held volume.
fn asked(m: &Manifest, split: Split, slots: &Slots) -> Vec<usize> {
    (0..m.members.len())
        .filter(|&i| {
            let x = &m.members[i];
            let long = slots[i]
                .is_some_and(|s| u32::try_from(s.len()).is_ok_and(|n| n >= MIN_CHAPTER_SLOTS));
            x.split == split
                && chapter_kind(x.kind)
                && x.in_volume.is_some()
                && !in_no_held_volume(m, i)
                && long
        })
        .collect()
}

/// Whether a volume holds a chapter, as 5a's line 5 reads it: by
/// `Scene::in_volume` under the owner's verdicts for a pair 5a scored, and,
/// for one it never scored, by the same reading of the names' label with any
/// verdict on the pair.
struct Truth<'a> {
    m: &'a Manifest,
    rows: &'a [PairRow],
    s: Scene<'a>,
    ruled: Ruled<'a>,
    verdicts: Manifest,
}

impl<'a> Truth<'a> {
    fn new(
        m: &'a Manifest,
        rows: &'a [PairRow],
        verdicts: &'a [Adjudication],
    ) -> Result<Self, String> {
        let s = Scene::new(m, rows)?;
        let ruled = ruled(&s, verdicts)?;
        Ok(Self {
            m,
            rows,
            s,
            ruled,
            verdicts: Manifest {
                members: Vec::new(),
                adjudications: verdicts.to_vec(),
            },
        })
    }

    fn row_holds(&self, k: usize) -> bool {
        self.s.in_volume(k, self.ruled.get(&k).copied()).1 == Some(Class::Positive)
    }

    fn holds(&self, chapter: usize, volume: usize) -> bool {
        if let Some(k) = self.s.row(chapter, volume) {
            return self.row_holds(k);
        }
        let (one, other) = (&self.m.members[chapter], &self.m.members[volume]);
        let read = match verdict_on(&self.verdicts, &one.path, &other.path) {
            Some(answer) => {
                let answered = Manifest {
                    members: Vec::new(),
                    adjudications: vec![answer.clone()],
                };
                label(&answered, one, other)
            }
            None => label(self.m, one, other),
        };
        chapter_in_volume_class(read) == Some(Class::Positive)
    }

    /// The pair's C with the chapter as A, the side the chapter-in-volume bar
    /// reads: 5a's row's, or for a pair 5a never scored aligned now from the
    /// prints, which the flag says. `None` where the volume is the shorter.
    fn chapter_c(&self, slots: &Slots, chapter: usize, volume: usize) -> (Option<f64>, bool) {
        let path = |k: usize| self.m.members[k].path.as_str();
        if let Some(k) = self.s.row(chapter, volume) {
            let row = &self.rows[k];
            return ((row.a == path(chapter)).then_some(row.c), false);
        }
        let (Some(x), Some(y)) = (slots[chapter], slots[volume]) else {
            return (None, false);
        };
        let [short, long] = oriented((path(chapter), x), (path(volume), y));
        if short.0 != path(chapter) {
            return (None, false);
        }
        (Some(aligned(short.1, long.1).0.containment), true)
    }

    /// 5a's reading of its three leaders: whether one holds chapter `i`, and
    /// how many no row scores, which 5a counted as no hit.
    fn control(&self, i: usize, three: &[usize]) -> (bool, usize) {
        let (mut hit, mut unscored) = (false, 0);
        for &leader in three {
            match self.s.row(i, leader) {
                Some(k) => hit |= self.row_holds(k),
                None => unscored += 1,
            }
        }
        (hit, unscored)
    }

    /// Among chapter `i`'s first `MOST_LEADERS` volume-only leaders: the
    /// rank of the first that holds it and of the first that anchors it (C at
    /// or over `bar`), how many no row scores, and how many were aligned now.
    fn led(
        &self,
        slots: &Slots,
        i: usize,
        ranked: &[usize],
        bar: f64,
    ) -> (Option<usize>, Option<usize>, usize, usize) {
        let (mut first_hit, mut first_anchor, mut unscored, mut aligned_now) = (None, None, 0, 0);
        for (r, &leader) in ranked.iter().take(MOST_LEADERS).enumerate() {
            unscored += usize::from(self.s.row(i, leader).is_none());
            if !self.holds(i, leader) {
                continue;
            }
            first_hit.get_or_insert(r + 1);
            if first_anchor.is_none() {
                let (c, now) = self.chapter_c(slots, i, leader);
                aligned_now += usize::from(now);
                if c.is_some_and(|c| c >= bar) {
                    first_anchor = Some(r + 1);
                }
            }
        }
        (first_hit, first_anchor, unscored, aligned_now)
    }
}

/// One of line 5's chapters, as both lookups rank its volume files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Asked {
    pub chapter: usize,
    /// 5a's P2: a volume that holds it among the three leaders an index of
    /// every member the split reads gives.
    pub control_hit: bool,
    /// The rank, from 1, of the first volume-only leader that holds it, among
    /// the first `MOST_LEADERS`.
    pub first_hit: Option<usize>,
    /// Each volume that anchors it in 5a's rows (holds it, at C at or over the
    /// chapter-in-volume bar with the chapter as A) and that volume's
    /// volume-only rank, `None` where no vote went to it.
    pub anchors: Vec<(usize, Option<usize>)>,
    /// The rank of the first volume-only leader that anchors it, among the
    /// first `MOST_LEADERS`.
    pub first_anchor: Option<usize>,
}

impl Asked {
    pub(super) fn hit_at(&self, k: usize) -> bool {
        self.first_hit.is_some_and(|r| r <= k)
    }

    /// Whether a volume anchors it and none that does is among its first `k`
    /// leaders.
    pub(super) fn lost_at(&self, k: usize) -> bool {
        !self.anchors.is_empty() && self.first_anchor.is_none_or(|r| r > k)
    }
}

/// The fewest leaders, from 1 to `MOST_LEADERS`, at which every split loses
/// as many anchors as it does at `MOST_LEADERS`; `lost[s][k - 1]` is split
/// `s`'s count at `k` leaders.
pub(super) fn settled(lost: &[[usize; MOST_LEADERS]]) -> usize {
    (1..=MOST_LEADERS)
        .find(|&k| lost.iter().all(|l| l[k - 1] == l[MOST_LEADERS - 1]))
        .unwrap_or(MOST_LEADERS)
}

/// One of 5a's pairs of two chapters of one number and equal length whose A
/// side the server, which puts the smaller digest first, takes from the other
/// member than 5a did, which put the smaller path first; with C both ways.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Turned {
    pub a: String,
    pub b: String,
    pub by_path: f64,
    pub by_digest: f64,
    /// Whether the copy rule reads the pair: 8 slots or more a side.
    pub gated: bool,
}

impl Turned {
    pub(super) fn crosses(&self, bar: f64) -> bool {
        (self.by_path >= bar) != (self.by_digest >= bar)
    }
}

/// One split measured.
pub(super) struct Measured {
    pub split: Split,
    /// The stamp of the 5a scores read.
    pub scored_by: String,
    pub asked: Vec<Asked>,
    /// Chapters whose three leaders here are 5a's `lookup.tsv` line.
    pub reproduced: usize,
    /// 5a's leaders no row scores, which 5a counted as no hit.
    pub control_unscored: usize,
    /// Volume-only leaders among the first `MOST_LEADERS` no row scores.
    pub unscored: usize,
    pub aligned_now: usize,
    /// 5a's same-number rows of equal length.
    pub equal_length: usize,
    pub turned: Vec<Turned>,
}

/// Each same-number row of equal length aligned again from the prints, which
/// must give 5a's integers, and those the server would turn round.
fn turned(
    library: &Path,
    rows: &[PairRow],
    at_path: &HashMap<&str, usize>,
    slots: &Slots,
) -> Result<(usize, Vec<Turned>), String> {
    let slots_of = |p: &str| {
        (at_path.get(p).and_then(|&k| slots[k]))
            .ok_or_else(|| format!("{p}: not a printed member of the chapters test"))
    };
    let equal: Vec<&PairRow> = (rows.iter())
        .filter(|r| r.families.split(',').any(|f| f == "SameNumber") && r.a_slots == r.b_slots)
        .collect();
    let mut paths: Vec<&str> = (equal.iter())
        .flat_map(|r| [r.a.as_str(), r.b.as_str()])
        .collect();
    paths.sort_unstable();
    paths.dedup();
    let digests: HashMap<&str, String> = (paths.par_iter())
        .map(|&p| taiyaku_read::member_digest(&library.join(p)).map(|d| (p, d)))
        .collect::<Result<_, String>>()?;
    let found = (equal.par_iter())
        .map(|row| {
            let (x, y) = (slots_of(&row.a)?, slots_of(&row.b)?);
            let now = aligned(x, y).0;
            if (now.long_paired, now.span_b) != (row.long_paired, row.span_b) {
                return Err(format!(
                    "{} and {}: 5a's row has long_paired {} and span_b {}, aligned now {} and {}",
                    row.a, row.b, row.long_paired, row.span_b, now.long_paired, now.span_b
                ));
            }
            Ok(
                (digests[row.b.as_str()] < digests[row.a.as_str()]).then(|| Turned {
                    a: row.a.clone(),
                    b: row.b.clone(),
                    by_path: row.c,
                    by_digest: aligned(y, x).0.containment,
                    gated: row.a_slots >= MIN_CHAPTER_SLOTS,
                }),
            )
        })
        .collect::<Result<Vec<Option<Turned>>, String>>()?;
    Ok((equal.len(), found.into_iter().flatten().collect()))
}

/// Line 5 on `split` from 5a's tables: 5a's ranking again, then the
/// volume-only one, and the anchors each keeps.
fn measure(
    library: &Path,
    five_a: &Path,
    m: &Manifest,
    split: Split,
    slots: &Slots,
    verdicts: &[Adjudication],
    bar: f64,
) -> Result<Measured, String> {
    let (scored_by, _, rows, lookups) = tables(five_a, split)?;
    let at_path: HashMap<&str, usize> = (m.members.iter().enumerate())
        .map(|(k, x)| (x.path.as_str(), k))
        .collect();
    let member = |path: &str| {
        (at_path.get(path).copied())
            .ok_or_else(|| format!("{path}: not a member of the chapters test"))
    };
    for row in &rows {
        for (path, n) in [(&row.a, row.a_slots), (&row.b, row.b_slots)] {
            let printed = slots[member(path)?].map(<[PageHash]>::len);
            if printed.and_then(|p| u32::try_from(p).ok()) != Some(n) {
                return Err(format!(
                    "{path}: {n} slots in 5a's row, {printed:?} printed from the copied cache"
                ));
            }
        }
    }
    let truth = Truth::new(m, &rows, verdicts)?;
    let reads = |k: usize| split == Split::HeldOut || m.members[k].split == Split::Dev;
    let every = kept_index(slots, reads);
    let volumes = kept_index(slots, |k| reads(k) && volume_kind(m.members[k].kind));
    let five_a_leaders: HashMap<&str, &[String]> = (lookups.iter())
        .map(|l| (l.member.as_str(), l.ranked.as_slice()))
        .collect();
    let mut anchors_of: HashMap<usize, Vec<usize>> = HashMap::new();
    for (k, row) in rows.iter().enumerate() {
        let (i, j) = (member(&row.a)?, member(&row.b)?);
        let kinds = chapter_kind(m.members[i].kind) && volume_kind(m.members[j].kind);
        if kinds && row.c >= bar && truth.row_holds(k) {
            anchors_of.entry(i).or_default().push(j);
        }
    }
    let path = |k: usize| m.members[k].path.as_str();
    let found: Vec<(Asked, [usize; 4])> = (asked(m, split, slots).par_iter())
        .map(|&i| {
            let own = slots[i].unwrap_or_default();
            let three: Vec<usize> = (volume_leaders(&every, m, i, own).into_iter())
                .take(LEADERS)
                .collect();
            let reproduced = (five_a_leaders.get(path(i)))
                .is_some_and(|r| (r.iter().map(String::as_str)).eq(three.iter().map(|&t| path(t))));
            let (control_hit, control_unscored) = truth.control(i, &three);
            let ranked = volume_leaders(&volumes, m, i, own);
            let led = truth.led(slots, i, &ranked, bar);
            let (first_hit, first_anchor, unscored, aligned_now) = led;
            let rank = |v: usize| ranked.iter().position(|&t| t == v).map(|p| p + 1);
            let anchors = (anchors_of.get(&i))
                .map_or_else(Vec::new, |vs| vs.iter().map(|&v| (v, rank(v))).collect());
            let asked = Asked {
                chapter: i,
                control_hit,
                first_hit,
                anchors,
                first_anchor,
            };
            (
                asked,
                [
                    usize::from(reproduced),
                    control_unscored,
                    unscored,
                    aligned_now,
                ],
            )
        })
        .collect();
    let sum = |n: usize| found.iter().map(|(_, c)| c[n]).sum::<usize>();
    let (reproduced, control_unscored, unscored, aligned_now) = (sum(0), sum(1), sum(2), sum(3));
    let (equal_length, turned) = turned(library, &rows, &at_path, slots)?;
    Ok(Measured {
        split,
        scored_by,
        asked: found.into_iter().map(|(a, _)| a).collect(),
        reproduced,
        control_unscored,
        unscored,
        aligned_now,
        equal_length,
        turned,
    })
}

/// A count of what it is out of: `hits of n`.
fn of(hits: usize, n: usize) -> String {
    format!("{hits} of {n}")
}

/// Line 5's P2 rows of a 5a report, by series: each split's hits and
/// chapters asked, `None` for `-`.
pub(super) type ReportP2 = BTreeMap<String, [Option<(usize, usize)>; 2]>;

/// A report cell's count, `None` for `-`.
fn counted(cell: &str) -> Result<Option<(usize, usize)>, String> {
    if cell == "-" {
        return Ok(None);
    }
    let number = |w: &str| (w.parse::<usize>()).map_err(|e| format!("{cell:?}: {e}"));
    match cell.split_whitespace().collect::<Vec<_>>().as_slice() {
        [hits, "of", n, ..] => Ok(Some((number(hits)?, number(n)?))),
        _ => Err(format!("{cell:?}: not a count")),
    }
}

/// The P2 rows of a 5a report's line 5, by series (`every series` for the
/// first row): each split's hits and chapters asked, `None` for `-`.
pub(super) fn five_a_p2(report: &str) -> Result<ReportP2, String> {
    let mut out = BTreeMap::new();
    let lines = (report.lines()).skip_while(|l| !l.starts_with("## line 5"));
    for line in lines.skip(1) {
        if line.starts_with("P2 against") {
            return Ok(out);
        }
        let chars: Vec<char> = line.chars().collect();
        let cell = |from: usize, to: usize| -> String {
            let to = to.min(chars.len());
            (chars.get(from..to)).map_or_else(String::new, |c| {
                c.iter().collect::<String>().trim().to_owned()
            })
        };
        let label = cell(0, LABEL_WIDTH);
        if label.is_empty() {
            continue;
        }
        let series = if label.starts_with("P2: ") {
            "every series"
        } else {
            label.trim_end_matches(" (disclosed)")
        };
        let held_out = LABEL_WIDTH + 2 + DEV_WIDTH + 2;
        let cells = [
            counted(&cell(LABEL_WIDTH + 2, LABEL_WIDTH + 2 + DEV_WIDTH))?,
            counted(&cell(held_out, chars.len()))?,
        ];
        out.insert(series.to_owned(), cells);
    }
    Err("no line 5 in the report".to_owned())
}

/// Each series' count of the chapters `count` admits, of those asked, and
/// `every series` over them all.
fn by_series<'m>(
    m: &'m Manifest,
    asked: &[Asked],
    count: impl Fn(&Asked) -> bool,
) -> BTreeMap<&'m str, (usize, usize)> {
    let mut out: BTreeMap<&str, (usize, usize)> = BTreeMap::new();
    for a in asked {
        for key in [m.members[a.chapter].series.as_str(), "every series"] {
            let n = out.entry(key).or_default();
            n.0 += usize::from(count(a));
            n.1 += 1;
        }
    }
    out
}

/// Refuses a control that is not 5a's: leaders other than 5a's `lookup.tsv`,
/// or a P2 row of 5a's report this ranking does not give.
fn reproduces(
    found: &Measured,
    m: &Manifest,
    expected: &ReportP2,
    column: usize,
) -> Result<(), String> {
    let name = split_name(found.split);
    if found.reproduced != found.asked.len() {
        return Err(format!(
            "{name}: 5a's leaders reproduced for {} of {} chapters",
            found.reproduced,
            found.asked.len()
        ));
    }
    let mine = by_series(m, &found.asked, |a| a.control_hit);
    let keys = (expected.keys().map(String::as_str))
        .chain(mine.keys().copied())
        .filter(|k| *k != "every series but the four disclosed");
    for key in keys {
        let theirs = expected
            .get(key)
            .and_then(|c| c[column])
            .unwrap_or_default();
        let ours = mine.get(key).copied().unwrap_or_default();
        if theirs != ours {
            return Err(format!(
                "{name} {key}: 5a's report reads P2 {theirs:?}, the control {ours:?}"
            ));
        }
    }
    Ok(())
}

/// How many of `asked` `at` admits at each count of leaders, 1 to
/// `MOST_LEADERS`.
fn table(at: impl Fn(&Asked, usize) -> bool, asked: &[Asked]) -> [usize; MOST_LEADERS] {
    std::array::from_fn(|k| asked.iter().filter(|a| at(a, k + 1)).count())
}

/// The split's own log: the stamp, then each figure.
fn split_log(stamped: &str, found: &Measured, bar: f64, copy_bar: f64) -> String {
    let n = found.asked.len();
    let control = found.asked.iter().filter(|a| a.control_hit).count();
    let anchorable = found.asked.iter().filter(|a| !a.anchors.is_empty()).count();
    let joined = |t: [usize; MOST_LEADERS]| {
        (t.iter().map(ToString::to_string))
            .collect::<Vec<_>>()
            .join(" ")
    };
    let differs = (found.turned.iter())
        .filter(|t| t.by_path.to_bits() != t.by_digest.to_bits())
        .count();
    let crosses = found.turned.iter().filter(|t| t.crosses(copy_bar)).count();
    let mut out = format!(
        "{stamped}
"
    );
    let _ = writeln!(out, "split: {}", split_name(found.split));
    let _ = writeln!(out, "5a's tables: {}", found.scored_by);
    let _ = writeln!(out, "chapters asked (line 5's): {n}");
    let _ = writeln!(
        out,
        "5a's three leaders reproduced: {}",
        of(found.reproduced, n)
    );
    let _ = writeln!(
        out,
        "5a's P2 at {LEADERS} leaders: {}; leaders no row scores: {}",
        of(control, n),
        found.control_unscored
    );
    let _ = writeln!(
        out,
        "volume-only P2 at K = 1 to {MOST_LEADERS}: {}",
        joined(table(Asked::hit_at, &found.asked))
    );
    let _ = writeln!(
        out,
        "anchorable (a holding volume at C >= {bar}, the chapter as A): {anchorable}"
    );
    let _ = writeln!(
        out,
        "anchors lost at K = 1 to {MOST_LEADERS}: {}",
        joined(table(Asked::lost_at, &found.asked))
    );
    let _ = writeln!(
        out,
        "volume-only leaders among the first {MOST_LEADERS} no 5a row scores: {}; aligned now: {}",
        found.unscored, found.aligned_now
    );
    let _ = writeln!(
        out,
        "same-number rows of equal length: {}; A by digest not 5a's: {}; C differs: {differs}; across the copy bar {copy_bar}: {crosses}",
        found.equal_length,
        found.turned.len()
    );
    out
}

/// `report.txt`'s rows by series and split: 5a's P2, volume-only P2 at
/// `LEADERS` and at `k`, the chapters a volume anchors and those lost at `k`.
fn series_rows(out: &mut String, m: &Manifest, measured: &[Measured], k: usize) {
    let row = |out: &mut String, cells: [&str; 7]| {
        let [split, series, control, three, settled, anchorable, lost] = cells;
        let _ = writeln!(
            out,
            "{split:<9}{series:<26}{control:>14}{three:>14}{settled:>14}{anchorable:>12}{lost:>10}"
        );
    };
    let (p2_k, lost_k) = (format!("P2 at {k}"), format!("lost at {k}"));
    row(
        out,
        [
            "split",
            "series",
            "5a P2",
            "P2 at 3",
            &p2_k,
            "anchorable",
            &lost_k,
        ],
    );
    for found in measured {
        let a = &found.asked;
        let cols = [
            by_series(m, a, |x| x.control_hit),
            by_series(m, a, |x| x.hit_at(LEADERS)),
            by_series(m, a, |x| x.hit_at(k)),
            by_series(m, a, |x| !x.anchors.is_empty()),
            by_series(m, a, |x| x.lost_at(k)),
        ];
        let names = (cols[0].keys().copied()).filter(|s| *s != "every series");
        for series in names.chain(["every series"]) {
            let Some(&(control, n)) = cols[0].get(series) else {
                continue;
            };
            let count = |c: usize| cols[c][series].0;
            row(
                out,
                [
                    split_name(found.split),
                    series,
                    &of(control, n),
                    &of(count(1), n),
                    &of(count(2), n),
                    &count(3).to_string(),
                    &count(4).to_string(),
                ],
            );
        }
    }
}

/// Each split's volume-only P2 and anchors lost at every count of leaders.
fn leader_rows(out: &mut String, measured: &[Measured]) {
    let hits: Vec<[usize; MOST_LEADERS]> = (measured.iter())
        .map(|f| table(Asked::hit_at, &f.asked))
        .collect();
    let lost: Vec<[usize; MOST_LEADERS]> = (measured.iter())
        .map(|f| table(Asked::lost_at, &f.asked))
        .collect();
    let asked: Vec<usize> = measured.iter().map(|f| f.asked.len()).collect();
    let _ = writeln!(
        out,
        "{:<4}{:>16}{:>16}{:>12}{:>16}",
        "K", "dev P2", "held-out P2", "dev lost", "held-out lost"
    );
    for n in 1..=MOST_LEADERS {
        let _ = writeln!(
            out,
            "{n:<4}{:>16}{:>16}{:>12}{:>16}",
            of(hits[0][n - 1], asked[0]),
            of(hits[1][n - 1], asked[1]),
            lost[0][n - 1],
            lost[1][n - 1]
        );
    }
}

/// Each split's totals at the settled count `k`, and the leaders no 5a row
/// scores.
fn settled_lines(out: &mut String, measured: &[Measured], k: usize) {
    let _ = writeln!(
        out,
        "\nsettled K: {k}, the fewest leaders at which each split loses as many anchors as at {MOST_LEADERS}"
    );
    for found in measured {
        let (a, name) = (&found.asked, split_name(found.split));
        let anchorable = a.iter().filter(|x| !x.anchors.is_empty()).count();
        let _ = writeln!(
            out,
            "{name}: anchors lost at K = {k}: {} anchorable; volume-only P2 at K = {k}: {}; 5a's P2: {}",
            of(a.iter().filter(|x| x.lost_at(k)).count(), anchorable),
            of(a.iter().filter(|x| x.hit_at(k)).count(), a.len()),
            of(a.iter().filter(|x| x.control_hit).count(), a.len()),
        );
        let _ = writeln!(
            out,
            "{name}: volume-only leaders among the first {MOST_LEADERS} no 5a row scores: {}, aligned now from the copied cache: {}; 5a's leaders no row scores: {}",
            found.unscored, found.aligned_now, found.control_unscored
        );
    }
}

/// Each chapter lost at `k`, with every volume that anchors it and that
/// volume's volume-only rank; nothing when none is lost.
fn lost_lines(out: &mut String, m: &Manifest, measured: &[Measured], k: usize) {
    let lost: Vec<(&Measured, &Asked)> = (measured.iter())
        .flat_map(|f| f.asked.iter().filter(|a| a.lost_at(k)).map(move |a| (f, a)))
        .collect();
    if lost.is_empty() {
        return;
    }
    let _ = writeln!(
        out,
        "\n## anchors lost at K = {k}: the chapter, a volume that anchors it, that volume's volume-only rank"
    );
    for (found, a) in lost {
        for &(volume, rank) in &a.anchors {
            let rank = rank.map_or_else(|| "no vote".to_owned(), |r| r.to_string());
            let _ = writeln!(
                out,
                "{}\t{}\t{}\t{rank}",
                split_name(found.split),
                m.members[a.chapter].path,
                m.members[volume].path
            );
        }
    }
}

/// The same-number pairs the server would turn round, and those whose C
/// would land on the other side of the copy bar.
fn turned_lines(out: &mut String, measured: &[Measured], copy_bar: f64) {
    let _ = writeln!(
        out,
        "\n## same-number pairs of equal length: A by digest (the server) against A by path (5a), at the copy bar {copy_bar}"
    );
    for found in measured {
        let differs = (found.turned.iter())
            .filter(|t| t.by_path.to_bits() != t.by_digest.to_bits())
            .count();
        let crossing: Vec<&Turned> = (found.turned.iter())
            .filter(|t| t.crosses(copy_bar))
            .collect();
        let gated = crossing.iter().filter(|t| t.gated).count();
        let _ = writeln!(
            out,
            "{}: {} rows; the digest takes A from the other member in {}; C differs in {differs}; across the bar {} ({gated} inside the copy rule's gate)",
            split_name(found.split),
            found.equal_length,
            found.turned.len(),
            crossing.len()
        );
        for t in crossing {
            let _ = writeln!(
                out,
                "{}\t{}\t{}\tC by path {:.6}\tC by digest {:.6}\t{}",
                split_name(found.split),
                t.a,
                t.b,
                t.by_path,
                t.by_digest,
                if t.gated { "gated" } else { "under 8 slots" }
            );
        }
    }
}

/// `report.txt`: by series and split, then by count of leaders, the settled
/// count, the anchors lost at it, and the same-number pairs the server would
/// turn round.
fn report_text(head: &str, m: &Manifest, measured: &[Measured], copy_bar: f64, k: usize) -> String {
    let mut out = format!("{head}\n");
    let _ = writeln!(
        out,
        "\n## by series: 5a's P2 at {LEADERS} leaders, volume-only P2 at {LEADERS} and at the settled K = {k}, anchorable, anchors lost at K = {k}"
    );
    series_rows(&mut out, m, measured, k);
    let _ = writeln!(out, "\n## by count of leaders, each split's totals");
    leader_rows(&mut out, measured);
    settled_lines(&mut out, measured, k);
    lost_lines(&mut out, m, measured, k);
    turned_lines(&mut out, measured, copy_bar);
    out
}

fn write(path: &Path, text: &str) -> Result<(), String> {
    std::fs::write(path, text).map_err(|e| format!("{}: {e}", path.display()))
}

/// Line 5 with votes for volume files only on both splits, from 5a's tables
/// under `five_a` and the prints of the cache copied to `ev/fp-cache`: each
/// split's log and `report.txt` into `ev`. A member the cache does not
/// answer whole, or a control that is not 5a's, stops it.
pub(super) fn run(
    library: &Path,
    ev: &Path,
    five_a: &Path,
    m: &Manifest,
    frozen: &Frozen,
    verdicts: &[Adjudication],
    stamped: &str,
) -> Result<String, String> {
    let (Some(bar), Some(copy_bar)) = (frozen.chapter_in_volume, frozen.copy) else {
        return Err("bars.json holds no chapter-in-volume or copy bar".to_owned());
    };
    let cache = ev.join("fp-cache");
    let (prints, read) = print_all(&cache, library, m, Variant::Today);
    let whole = |r: &Row| r.error.is_none() && r.cache.is_some_and(|(hits, paths)| hits == paths);
    let missed: Vec<&str> = (read.iter().filter(|r| !whole(r)))
        .map(|r| r.path.as_str())
        .collect();
    if let Some(first) = missed.first() {
        return Err(format!(
            "{} of {} members not answered whole from {}, the first {first}",
            missed.len(),
            read.len(),
            cache.display()
        ));
    }
    let printed = format!(
        "members printed: {}, every one answered whole from {}",
        read.len(),
        cache.display()
    );
    println!("{printed}");
    let slots: Vec<Option<&[PageHash]>> = (prints.iter())
        .map(|p| p.as_ref().map(|p| p.slots.as_slice()))
        .collect();
    let file = five_a.join("held-out/report.txt");
    let text = std::fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?;
    let expected = five_a_p2(&text).map_err(|why| format!("{}: {why}", file.display()))?;
    let mut measured = Vec::new();
    for (column, split) in SPLITS.into_iter().enumerate() {
        let found = measure(library, five_a, m, split, &slots, verdicts, bar)?;
        let log = split_log(stamped, &found, bar, copy_bar);
        print!("{log}");
        write(
            &ev.join(format!("{}.log", split_name(split))),
            &format!("{log}{printed}\n"),
        )?;
        reproduces(&found, m, &expected, column)?;
        measured.push(found);
    }
    let lost: Vec<[usize; MOST_LEADERS]> = (measured.iter())
        .map(|f| table(Asked::lost_at, &f.asked))
        .collect();
    let k = settled(&lost);
    let mut head = format!(
        "{stamped}\n5a's evidence: {}\n{printed}\n",
        five_a.display()
    );
    for found in &measured {
        let _ = writeln!(
            head,
            "{}: 5a's tables {}",
            split_name(found.split),
            found.scored_by
        );
    }
    let _ = writeln!(head, "bars.json: chapter in volume {bar}, copy {copy_bar}");
    let _ = write!(
        head,
        "control: 5a's three leaders over every member each split reads reproduced for every chapter asked, and its P2 on every series row of {}",
        file.display()
    );
    let report = report_text(&head, m, &measured, copy_bar, k);
    write(&ev.join("report.txt"), &report)?;
    Ok(report)
}
