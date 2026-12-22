//! Each line's pass rule over one split's scores and the owner's verdicts,
//! and the pairs awaiting the owner
//! (`docs/superpowers/specs/2026-12-02-content-matching-chapters-test-design.md`,
//! "Each line's bar and pass rule"). A split is judged alone: a line passes
//! only where it passes on dev and on held out.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt::Write as _;

use super::super::lookup::{LEADERS, P2_PERCENT, reaches, share};
use super::super::manifest::{
    Adjudication, Kind, Manifest, Member, Split, held, label, split_of, verdict_on,
};
use super::super::rule::{MIN_CHAPTER_SLOTS, SHOWN_NEGATIVE};
use super::super::score::{ROUND, split_name};
use super::super::sheet::{Question, SheetPair};
use super::bars::{Class, Frozen, Negative, chapter_in_volume_class, copy_rule_class};
use super::members::in_no_held_volume;
use super::name::{names_tsv, read_name};
use super::pairs::{CopyClass, chapter_kind, copy_class, volume_kind};
use super::place::{Chapter, Placed, anchor, place};
use super::run::{LookupLine, PairRow};

/// A line's result on one split.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Outcome {
    Passes,
    /// Passes once the owner's "same" has relabelled this many wrong pairs.
    PassesAfter(u32),
    Fails,
    /// Nothing wrong was there to refuse, which shows nothing of the rule.
    Untested,
}

/// One line on one split. A pair is two members' paths as the scores name
/// them, or a link's two folders.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Judged {
    pub outcome: Outcome,
    pub failures: Vec<(String, String)>,
    /// Wrong pairs at or above the bar that fail nothing: line 1's that the
    /// chapter's own volume outscores.
    pub reported: Vec<(String, String)>,
    /// Pairs put to the owner that no verdict answers yet.
    pub to_owner: Vec<(String, String)>,
    pub relabels: u32,
}

/// Line 6 on one held volume and one folder: the number of the last chapter
/// anchored in it and of the last its truth puts in it, the chapters steps 3
/// and 4 placed in it, how many of them are right, how many wrong and how
/// many await the owner, and step 4's by path. The last two are kept apart
/// so a placement no one has judged never reads as a misplacement.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct VolumeLine {
    pub volume: u32,
    pub folder: String,
    pub last_anchor: Option<f64>,
    pub last_chapter: Option<f64>,
    pub by_number: u32,
    pub right: u32,
    pub wrong: u32,
    pub awaiting: u32,
    pub between: Vec<String>,
}

/// The owner's verdicts, by the row each rules on.
pub(super) type Ruled<'v> = BTreeMap<usize, &'v Adjudication>;

/// Each chapter's top C over the dev rows, by manifest position. The
/// held-out run scores a dev chapter against held-out volumes too, so its
/// own volume's score sits in the dev split while a wrong pair sits in held
/// out, and only both together say which holds its top.
type Tops = HashMap<usize, f64>;

/// A folder, and its chapters by manifest position, each where approach B
/// put it.
type Folder<'a> = (&'a str, Vec<(usize, Placed)>);

fn folder(path: &str) -> &str {
    path.rsplit_once('/').map_or("", |(dir, _)| dir)
}

fn file_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

fn member(at: &HashMap<&str, usize>, path: &str) -> Result<usize, String> {
    (at.get(path).copied()).ok_or_else(|| format!("{path}: not a member of the chapters test"))
}

/// One split's rows, each with its two members, `a`'s first.
pub(super) struct Scene<'a> {
    m: &'a Manifest,
    rows: &'a [PairRow],
    at: HashMap<&'a str, usize>,
    pairs: Vec<(usize, usize)>,
    row_of: HashMap<(usize, usize), usize>,
}

impl<'a> Scene<'a> {
    /// Refuses rows of two splits, which would be judged under the first
    /// row's split: held out admits only the verdicts it put to the owner.
    pub(super) fn new(m: &'a Manifest, rows: &'a [PairRow]) -> Result<Self, String> {
        if let Some(row) =
            (rows.iter()).find(|row| rows.first().is_some_and(|f| f.split != row.split))
        {
            return Err(format!(
                "{} and {}: a pair of the other split among the rows judged",
                row.a, row.b
            ));
        }
        let at: HashMap<&str, usize> = (m.members.iter().enumerate())
            .map(|(k, x)| (x.path.as_str(), k))
            .collect();
        let mut pairs = Vec::with_capacity(rows.len());
        let mut row_of = HashMap::with_capacity(2 * rows.len());
        for (k, row) in rows.iter().enumerate() {
            let pair = (member(&at, &row.a)?, member(&at, &row.b)?);
            row_of.insert(pair, k);
            row_of.insert((pair.1, pair.0), k);
            pairs.push(pair);
        }
        Ok(Self {
            m,
            rows,
            at,
            pairs,
            row_of,
        })
    }

    pub(super) fn row(&self, i: usize, j: usize) -> Option<usize> {
        self.row_of.get(&(i, j)).copied()
    }

    fn named(&self, k: usize) -> (String, String) {
        (self.rows[k].a.clone(), self.rows[k].b.clone())
    }

    fn held_out(&self) -> bool {
        (self.rows.first()).is_some_and(|row| row.split == Split::HeldOut)
    }

    /// Row `k`'s chapter and its slots, where the other member is a volume,
    /// pack or omnibus.
    fn chapter_of(&self, k: usize) -> Option<(usize, u32)> {
        let ((i, j), row) = (self.pairs[k], &self.rows[k]);
        let (one, other) = (self.m.members[i].kind, self.m.members[j].kind);
        if chapter_kind(one) && volume_kind(other) {
            Some((i, row.a_slots))
        } else if chapter_kind(other) && volume_kind(one) {
            Some((j, row.b_slots))
        } else {
            None
        }
    }

    /// Row `k`'s chapter and its slots where the chapter is A, the pairs the
    /// chapter-in-volume rule covers: with the chapter as B, C measures how
    /// much of the volume lies in the chapter, so a bar says nothing of it.
    fn chapter_as_a(&self, k: usize) -> Option<(usize, u32)> {
        self.chapter_of(k).filter(|&(i, _)| self.pairs[k].0 == i)
    }

    /// Lines 1 and 2's class of row `k` by the names and the first
    /// measurement's verdicts, then under `verdict`.
    pub(super) fn in_volume(
        &self,
        k: usize,
        verdict: Option<&Adjudication>,
    ) -> (Option<Class>, Option<Class>) {
        let (i, j) = self.pairs[k];
        let (one, other) = (&self.m.members[i], &self.m.members[j]);
        let before = chapter_in_volume_class(label(self.m, one, other));
        let after = verdict.map_or(before, |answer| {
            let answered = Manifest {
                members: Vec::new(),
                adjudications: vec![answer.clone()],
            };
            chapter_in_volume_class(label(&answered, one, other))
        });
        (before, after)
    }

    /// Line 3's class of row `k` likewise, none outside its gates: two
    /// chapters of 8 slots or more that pass the number check.
    fn copy(&self, k: usize, verdict: Option<&Adjudication>) -> (Option<Class>, Option<Class>) {
        let ((i, j), row) = (self.pairs[k], &self.rows[k]);
        let (one, other) = (&self.m.members[i], &self.m.members[j]);
        let gated = chapter_kind(one.kind) && chapter_kind(other.kind);
        if !gated || row.a_slots.min(row.b_slots) < MIN_CHAPTER_SLOTS {
            return (None, None);
        }
        let class = copy_class(self.m, i, j);
        let earlier = verdict_on(self.m, &one.path, &other.path).map(|answer| answer.same);
        let before = copy_rule_class(class, earlier);
        let after = verdict.map_or(before, |answer| copy_rule_class(class, Some(answer.same)));
        (before, after)
    }
}

/// Whether a pair goes to the owner under a rule whose bar is `bar`: an
/// unlabelled pair at or above it, or a labelled negative at or above the
/// lower of it and `SHOWN_NEGATIVE`, as a wrong pair that high may be a
/// right pair misnamed.
fn shown(before: Class, c: f64, bar: Option<f64>) -> bool {
    match before {
        Class::Unlabelled => bar.is_some_and(|bar| c >= bar),
        Class::Negative => c >= bar.map_or(SHOWN_NEGATIVE, |bar| bar.min(SHOWN_NEGATIVE)),
        Class::Positive => false,
    }
}

/// A rule's findings on one split.
#[derive(Default)]
struct Tally {
    failures: Vec<(String, String)>,
    reported: Vec<(String, String)>,
    /// The rows awaiting the owner.
    waiting: BTreeSet<usize>,
    relabels: u32,
    /// Whether the split held a wrong pair for the rule to refuse.
    tested: bool,
}

impl Tally {
    fn count(
        &mut self,
        k: usize,
        classes: (Class, Class),
        c: f64,
        bar: Option<f64>,
        answered: bool,
    ) {
        let (before, after) = classes;
        self.relabels += u32::from(before == Class::Negative && after == Class::Positive);
        self.tested |= after == Class::Negative;
        if !answered && shown(before, c, bar) {
            self.waiting.insert(k);
        }
    }

    fn judged(self, s: &Scene, outcome: Outcome) -> Judged {
        Judged {
            outcome,
            failures: self.failures,
            reported: self.reported,
            to_owner: self.waiting.iter().map(|&k| s.named(k)).collect(),
            relabels: self.relabels,
        }
    }
}

/// Lines 1 to 3's outcome: with no bar or with a failure the rule fails, and
/// with nothing wrong to refuse it is untested.
fn outcome(bar: Option<f64>, t: &Tally) -> Outcome {
    if bar.is_none() || !t.failures.is_empty() {
        Outcome::Fails
    } else if !t.tested {
        Outcome::Untested
    } else if t.relabels > 0 {
        Outcome::PassesAfter(t.relabels)
    } else {
        Outcome::Passes
    }
}

/// Lines 1 and 2's rows, by chapter: each chapter of 8 slots or more
/// against a volume, pack or omnibus, with the row's class before and after
/// its verdict.
fn in_volume_rows(s: &Scene, ruled: &Ruled) -> BTreeMap<usize, Vec<(usize, Class, Class)>> {
    let mut by_chapter: BTreeMap<usize, Vec<(usize, Class, Class)>> = BTreeMap::new();
    for k in 0..s.rows.len() {
        let Some((chapter, slots)) = s.chapter_as_a(k) else {
            continue;
        };
        if slots < MIN_CHAPTER_SLOTS {
            continue;
        }
        if let (Some(before), Some(after)) = s.in_volume(k, ruled.get(&k).copied()) {
            by_chapter
                .entry(chapter)
                .or_default()
                .push((k, before, after));
        }
    }
    by_chapter
}

/// A chapter's top C over its rows.
fn top_c(s: &Scene, scored: &[(usize, Class, Class)]) -> f64 {
    (scored.iter())
        .map(|&(k, ..)| s.rows[k].c)
        .fold(f64::MIN, f64::max)
}

/// Lines 1 and 2 over the rows whose chapter has 8 slots or more. A chapter
/// its truth puts in no held volume fails on any wrong pair at or above the
/// bar (line 2). Any other fails where a wrong volume holds its top C at or
/// above the bar, alone or beside a right one, as the rule could not tell
/// which holds it; a wrong pair under that top is reported (line 1). A dev
/// chapter's top on held out is the higher of its rows there and its dev
/// top in `dev_tops`.
fn in_volume(s: &Scene, bar: Option<f64>, ruled: &Ruled, dev_tops: &Tops) -> Tally {
    let mut t = Tally::default();
    let by_chapter = in_volume_rows(s, ruled);
    for &(k, before, after) in by_chapter.values().flatten() {
        let answered = ruled.contains_key(&k);
        t.count(k, (before, after), s.rows[k].c, bar, answered);
    }
    let Some(bar) = bar else {
        return t;
    };
    for (chapter, scored) in by_chapter {
        let dev_top = dev_tops.get(&chapter).copied().unwrap_or(f64::MIN);
        let top = top_c(s, &scored).max(dev_top);
        let line_two = in_no_held_volume(s.m, chapter);
        for &(k, _, class) in &scored {
            let c = s.rows[k].c;
            if class != Class::Negative || c < bar {
                continue;
            }
            if line_two || c.total_cmp(&top).is_eq() {
                t.failures.push(s.named(k));
            } else {
                t.reported.push(s.named(k));
            }
        }
    }
    t
}

/// The pairs at or above the copy bar between two folders: the numbers,
/// with their extra marks, their copies cover, and whether the folders hold
/// two series.
#[derive(Default)]
struct Link {
    numbers: BTreeSet<(u64, bool)>,
    two_series: bool,
}

/// Line 3 over two chapters of 8 slots or more that pass the number check:
/// a wrong pair at or above the bar fails, and so does a link between two
/// series' folders. Two folders link where the pairs between them at or
/// above the bar, whatever their labels, cover copies of `link_numbers`
/// different numbers, as the rule would link them unaided. The links are
/// returned beside the tally.
fn copies(
    s: &Scene,
    bar: Option<f64>,
    link_numbers: u32,
    ruled: &Ruled,
) -> (Tally, Vec<(String, String)>) {
    let mut t = Tally::default();
    let mut between: BTreeMap<(&str, &str), Link> = BTreeMap::new();
    for k in 0..s.rows.len() {
        let verdict = ruled.get(&k).copied();
        let (Some(before), Some(after)) = s.copy(k, verdict) else {
            continue;
        };
        let row = &s.rows[k];
        t.count(k, (before, after), row.c, bar, verdict.is_some());
        if bar.is_none_or(|bar| row.c < bar) {
            continue;
        }
        if after == Class::Negative {
            t.failures.push(s.named(k));
        }
        let (one, other) = (&s.m.members[s.pairs[k].0], &s.m.members[s.pairs[k].1]);
        let (here, there) = (folder(&one.path), folder(&other.path));
        if here != there {
            let reading = read_name(file_name(&one.path));
            let linked = (between.entry((here.min(there), here.max(there)))).or_default();
            let number = reading.number.map_or(0, f64::to_bits);
            linked.numbers.insert((number, reading.extra));
            linked.two_series |= one.series != other.series;
        }
    }
    let mut links = Vec::new();
    for ((here, there), linked) in between {
        if u32::try_from(linked.numbers.len()).is_ok_and(|n| n >= link_numbers) {
            let link = (here.to_owned(), there.to_owned());
            if linked.two_series {
                t.failures.push(link.clone());
            }
            links.push(link);
        }
    }
    (t, links)
}

/// Each series' volumes by number, in number then path order: the units §4
/// places a chapter in. A pack or omnibus spans several numbers, so it
/// places none.
fn own_volumes(m: &Manifest) -> BTreeMap<&str, Vec<(u32, usize)>> {
    let mut out: BTreeMap<&str, Vec<(u32, usize)>> = BTreeMap::new();
    for (j, y) in m.members.iter().enumerate() {
        if let (Kind::Volume, Some((first, last))) = (y.kind, y.volumes)
            && first == last
        {
            out.entry(y.series.as_str()).or_default().push((first, j));
        }
    }
    for list in out.values_mut() {
        list.sort_by(|a, b| (a.0, &m.members[a.1].path).cmp(&(b.0, &m.members[b.1].path)));
    }
    out
}

/// Member `i` as placement reads it: its name's reading, and against each
/// volume number of its series its best C over that number's editions. §4
/// step 4 scores a chapter against both volumes, so every such pair must
/// have been scored. Only a pair whose A is the chapter gives a score: the
/// frozen bar covers no other, so a pair with the chapter as B neither
/// anchors it nor scores it for step 4.
fn chapter(s: &Scene, i: usize, own: &[(u32, usize)]) -> Result<Chapter, String> {
    let path = &s.m.members[i].path;
    let reading = read_name(file_name(path));
    let mut scores: BTreeMap<u32, f64> = BTreeMap::new();
    let mut slots = 0;
    for &(n, j) in own {
        let k = s.row(i, j).ok_or_else(|| {
            format!(
                "{path} and {}: an own-volume pair approach B reads was never scored",
                s.m.members[j].path
            )
        })?;
        let row = &s.rows[k];
        if s.pairs[k].0 != i {
            slots = row.b_slots;
            continue;
        }
        slots = row.a_slots;
        let best = scores.entry(n).or_insert(row.c);
        *best = best.max(row.c);
    }
    if slots < MIN_CHAPTER_SLOTS {
        scores.clear();
    }
    Ok(Chapter {
        number: reading.number,
        extra: reading.extra,
        range: reading.range,
        slots,
        hint: reading.volume_hint,
        scores,
        copy_anchor: None,
    })
}

/// §4 step 2: a chapter takes the volume its copies in other folders of its
/// series anchored in, where they agree on one. A copy passes the number
/// check at or above the copy bar with both chapters of 8 slots or more, as
/// a short chapter always finds somewhere to align.
fn copy_anchors(s: &Scene, chapters: &mut BTreeMap<usize, Chapter>, bar: f64, copy_bar: f64) {
    let anchors: BTreeMap<usize, u32> = (chapters.iter())
        .filter_map(|(&i, c)| anchor(c, bar).map(|v| (i, v)))
        .collect();
    let mut found: BTreeMap<usize, BTreeSet<u32>> = BTreeMap::new();
    for (k, &(i, j)) in s.pairs.iter().enumerate() {
        let row = &s.rows[k];
        let copy = chapters.contains_key(&i)
            && chapters.contains_key(&j)
            && folder(&s.m.members[i].path) != folder(&s.m.members[j].path)
            && row.a_slots.min(row.b_slots) >= MIN_CHAPTER_SLOTS
            && row.c >= copy_bar
            && matches!(
                copy_class(s.m, i, j),
                CopyClass::Copy | CopyClass::Unlabelled
            );
        if !copy {
            continue;
        }
        for (one, other) in [(i, j), (j, i)] {
            if let Some(&v) = anchors.get(&other) {
                found.entry(one).or_default().insert(v);
            }
        }
    }
    for (i, volumes) in found {
        if let (Some(c), [v]) = (chapters.get_mut(&i), Vec::from_iter(volumes).as_slice()) {
            c.copy_anchor = Some(*v);
        }
    }
}

/// Approach B over each folder of the rows' split whose series holds a
/// volume, a folder's numbers read within it alone (§4 step 3); a Titletree
/// title folder is one folder, every translator's files together. Nothing is
/// placed where the chapter-in-volume rule has no bar.
fn placed<'a>(s: &Scene<'a>, frozen: &Frozen) -> Result<Vec<Folder<'a>>, String> {
    let m: &'a Manifest = s.m;
    let (Some(bar), Some(split)) = (frozen.chapter_in_volume, s.rows.first().map(|r| r.split))
    else {
        return Ok(Vec::new());
    };
    let volumes = own_volumes(m);
    let mut chapters = BTreeMap::new();
    for (i, x) in m.members.iter().enumerate() {
        if let Some(own) = volumes.get(x.series.as_str())
            && chapter_kind(x.kind)
            && x.split == split
        {
            chapters.insert(i, chapter(s, i, own)?);
        }
    }
    if let Some(copy_bar) = frozen.copy {
        copy_anchors(s, &mut chapters, bar, copy_bar);
    }
    let mut folders: BTreeMap<&'a str, Vec<(usize, Chapter)>> = BTreeMap::new();
    for (i, c) in chapters {
        let dir = folder(&m.members[i].path);
        folders.entry(dir).or_default().push((i, c));
    }
    let mut out = Vec::with_capacity(folders.len());
    for (dir, mut list) in folders {
        list.sort_by(|a, b| m.members[a.0].path.cmp(&m.members[b.0].path));
        let series = m.members[list[0].0].series.as_str();
        let held: BTreeSet<u32> = volumes[series].iter().map(|&(n, _)| n).collect();
        let (at, read): (Vec<usize>, Vec<Chapter>) = list.into_iter().unzip();
        out.push((dir, at.into_iter().zip(place(&read, &held, bar)).collect()));
    }
    Ok(out)
}

fn highest(kept: Option<f64>, n: Option<f64>) -> Option<f64> {
    match (kept, n) {
        (Some(a), Some(b)) => Some(a.max(b)),
        (a, b) => a.or(b),
    }
}

fn volume_line<'l>(
    lines: &'l mut BTreeMap<u32, VolumeLine>,
    dir: &str,
    volume: u32,
) -> &'l mut VolumeLine {
    lines.entry(volume).or_insert_with(|| VolumeLine {
        volume,
        folder: dir.to_owned(),
        last_anchor: None,
        last_chapter: None,
        by_number: 0,
        right: 0,
        wrong: 0,
        awaiting: 0,
        between: Vec::new(),
    })
}

/// A chapter's row against one edition of a volume, with the row's class
/// before and after the owner's verdict.
type Edition = (usize, Option<Class>, Option<Class>);

/// What line 6 found: misplacements, the owner's relabels and the pairs
/// awaiting the owner; how many chapters steps 3 and 4 placed and how many
/// of them wrongly; and each volume's line.
struct LineSix {
    tally: Tally,
    by_number: u32,
    wrong: u32,
    lines: Vec<VolumeLine>,
}

/// Line 6 over approach B's placement. A chapter steps 3 and 4 placed is
/// right where its truth or the owner's verdict puts it in that volume, in
/// any edition, and wrong where they put it outside. An unlabelled one goes
/// to the owner against the edition it scores best on.
fn line_six(s: &Scene, folders: &[Folder], ruled: &Ruled) -> LineSix {
    let volumes = own_volumes(s.m);
    let mut six = LineSix {
        tally: Tally::default(),
        by_number: 0,
        wrong: 0,
        lines: Vec::new(),
    };
    for (dir, list) in folders {
        let Some(&(first, _)) = list.first() else {
            continue;
        };
        let own = &volumes[s.m.members[first].series.as_str()];
        let mut by_volume: BTreeMap<u32, VolumeLine> = BTreeMap::new();
        for &(i, at) in list {
            let path = &s.m.members[i].path;
            let number = read_name(file_name(path)).number;
            let mut editions: BTreeMap<u32, Vec<Edition>> = BTreeMap::new();
            for &(n, j) in own {
                if let Some(k) = s.row(i, j) {
                    let (before, after) = s.in_volume(k, ruled.get(&k).copied());
                    editions.entry(n).or_default().push((k, before, after));
                }
            }
            for (&n, scored) in &editions {
                if scored.iter().any(|e| e.2 == Some(Class::Positive)) {
                    let l = volume_line(&mut by_volume, dir, n);
                    l.last_chapter = highest(l.last_chapter, number);
                }
            }
            let v = match at {
                Placed::Anchor(v) => {
                    let l = volume_line(&mut by_volume, dir, v);
                    l.last_anchor = highest(l.last_anchor, number);
                    continue;
                }
                Placed::Number(v) | Placed::Between(v) => v,
                _ => continue,
            };
            six.by_number += 1;
            let l = volume_line(&mut by_volume, dir, v);
            l.by_number += 1;
            if matches!(at, Placed::Between(_)) {
                l.between.push(path.clone());
            }
            let scored = editions.get(&v).map_or(&[][..], Vec::as_slice);
            if let Some(&(_, before, _)) = scored.iter().find(|e| e.2 == Some(Class::Positive)) {
                l.right += 1;
                six.tally.relabels += u32::from(before == Some(Class::Negative));
            } else if let Some(&(k, ..)) = scored.iter().find(|e| e.2 == Some(Class::Negative)) {
                six.wrong += 1;
                l.wrong += 1;
                six.tally.failures.push(s.named(k));
            } else if let Some(&(k, ..)) = (scored.iter()).reduce(|best, e| {
                if s.rows[e.0].c > s.rows[best.0].c {
                    e
                } else {
                    best
                }
            }) {
                l.awaiting += 1;
                six.tally.waiting.insert(k);
            }
        }
        six.lines.extend(by_volume.into_values());
    }
    six
}

/// Each verdict on one of the rows, by row. A verdict on a pair of the other
/// split is that split's to judge; one naming no member, or a pair of this
/// split never scored, is refused, as is a second verdict on one pair.
pub(super) fn ruled<'v>(s: &Scene, verdicts: &'v [Adjudication]) -> Result<Ruled<'v>, String> {
    let split = s.rows.first().map(|row| row.split);
    let mut out = Ruled::new();
    for verdict in verdicts {
        let pair = format!("{} and {}", verdict.a, verdict.b);
        let (i, j) = (member(&s.at, &verdict.a)?, member(&s.at, &verdict.b)?);
        match s.row(i, j) {
            Some(k) => {
                if out.insert(k, verdict).is_some() {
                    return Err(format!("{pair}: two verdicts on one pair"));
                }
            }
            None if Some(split_of(&s.m.members[i], &s.m.members[j])) == split => {
                return Err(format!("{pair}: a verdict on a pair never scored"));
            }
            None => {}
        }
    }
    Ok(out)
}

/// Refuses a verdict on a labelled positive, which no rule puts to the
/// owner, and on held out one on any other pair the frozen bars and line 6
/// never put to the owner. The dev rounds showed pairs against bars still
/// moving, so a dev verdict below the bar it came to stands.
fn admitted(s: &Scene, frozen: &Frozen, folders: &[Folder], ruled: &Ruled) -> Result<(), String> {
    let mut put = BTreeSet::new();
    if s.held_out() {
        let none = Ruled::new();
        put.extend(in_volume(s, frozen.chapter_in_volume, &none, &Tops::new()).waiting);
        put.extend(copies(s, frozen.copy, frozen.link_numbers, &none).0.waiting);
        put.extend(line_six(s, folders, &none).tally.waiting);
    }
    for (&k, verdict) in ruled {
        let pair = format!("{} and {}", verdict.a, verdict.b);
        let positive = Some(Class::Positive);
        if s.in_volume(k, None).0 == positive || s.copy(k, None).0 == positive {
            return Err(format!("{pair}: a verdict on a labelled positive"));
        }
        if s.held_out() && !put.contains(&k) {
            return Err(format!(
                "{pair}: a verdict on a pair never put to the owner, at C {:.6}",
                s.rows[k].c
            ));
        }
    }
    Ok(())
}

/// What every judgement reads, the verdicts checked first.
fn read<'a, 'v>(
    m: &'a Manifest,
    rows: &'a [PairRow],
    frozen: &Frozen,
    verdicts: &'v [Adjudication],
) -> Result<(Scene<'a>, Ruled<'v>, Vec<Folder<'a>>), String> {
    let s = Scene::new(m, rows)?;
    let ruled = ruled(&s, verdicts)?;
    let folders = placed(&s, frozen)?;
    admitted(&s, frozen, &folders, &ruled)?;
    Ok((s, ruled, folders))
}

fn judged_in_volume(s: &Scene, frozen: &Frozen, ruled: &Ruled, dev_tops: &Tops) -> Judged {
    let t = in_volume(s, frozen.chapter_in_volume, ruled, dev_tops);
    let outcome = outcome(frozen.chapter_in_volume, &t);
    t.judged(s, outcome)
}

fn judged_copies(s: &Scene, frozen: &Frozen, ruled: &Ruled) -> (Judged, Vec<(String, String)>) {
    let (t, links) = copies(s, frozen.copy, frozen.link_numbers, ruled);
    let outcome = outcome(frozen.copy, &t);
    (t.judged(s, outcome), links)
}

/// Line 6's judgement. It fails past `frozen.wrong_placements`
/// misplacements, and is untested where nothing was placed by number or the
/// chapter-in-volume rule has no bar.
fn judged_six(
    s: &Scene,
    frozen: &Frozen,
    folders: &[Folder],
    ruled: &Ruled,
) -> (Judged, Vec<VolumeLine>) {
    let six = line_six(s, folders, ruled);
    let relabels = six.tally.relabels;
    let outcome = if frozen.chapter_in_volume.is_none() || six.by_number == 0 {
        Outcome::Untested
    } else if six.wrong > frozen.wrong_placements {
        Outcome::Fails
    } else if relabels > 0 {
        Outcome::PassesAfter(relabels)
    } else {
        Outcome::Passes
    };
    (six.tally.judged(s, outcome), six.lines)
}

/// Lines 1 and 2 on the split `rows` hold, read alone; [`report_text`]
/// gives held out each dev chapter's dev top as well.
pub(super) fn chapter_in_volume(
    m: &Manifest,
    rows: &[PairRow],
    frozen: &Frozen,
    verdicts: &[Adjudication],
) -> Result<Judged, String> {
    let (s, ruled, _) = read(m, rows, frozen, verdicts)?;
    Ok(judged_in_volume(&s, frozen, &ruled, &Tops::new()))
}

/// Line 3 on the split `rows` hold, and the links between folders that
/// `frozen.link_numbers` forms.
pub(super) fn copy_rule(
    m: &Manifest,
    rows: &[PairRow],
    frozen: &Frozen,
    verdicts: &[Adjudication],
) -> Result<(Judged, Vec<(String, String)>), String> {
    let (s, ruled, _) = read(m, rows, frozen, verdicts)?;
    Ok(judged_copies(&s, frozen, &ruled))
}

/// Line 6 on the split `rows` hold, and its line for each held volume and
/// folder.
pub(super) fn approach_b(
    m: &Manifest,
    rows: &[PairRow],
    frozen: &Frozen,
    verdicts: &[Adjudication],
) -> Result<(Judged, Vec<VolumeLine>), String> {
    let (s, ruled, folders) = read(m, rows, frozen, verdicts)?;
    Ok(judged_six(&s, frozen, &folders, &ruled))
}

/// Row `k` as the owner is asked it: where one member can hold the other,
/// whether the held one, as A, lies inside B; else whether the two are one
/// book. The pages are the sheet writer's to fill, as judgement reads no
/// print.
fn sheet_pair(s: &Scene, k: usize) -> SheetPair {
    let (one, other) = (&s.m.members[s.pairs[k].0], &s.m.members[s.pairs[k].1]);
    let (first, second, question) = match held(one, other) {
        Some(true) => (one, other, Question::Inside),
        Some(false) => (other, one, Question::Inside),
        None => (one, other, Question::Same),
    };
    SheetPair {
        a: first.path.clone(),
        b: second.path.clone(),
        question,
        a_pages: Vec::new(),
        b_pages: Vec::new(),
        a_count: 0,
        b_count: 0,
    }
}

/// The next round's pairs for the owner, in the rows' order and at most
/// `ROUND`: every pair a line puts to the owner that no verdict answers.
pub(super) fn to_judge(
    m: &Manifest,
    rows: &[PairRow],
    frozen: &Frozen,
    verdicts: &[Adjudication],
) -> Result<Vec<SheetPair>, String> {
    let (s, ruled, folders) = read(m, rows, frozen, verdicts)?;
    let mut waiting = in_volume(&s, frozen.chapter_in_volume, &ruled, &Tops::new()).waiting;
    waiting.extend(
        copies(&s, frozen.copy, frozen.link_numbers, &ruled)
            .0
            .waiting,
    );
    waiting.extend(line_six(&s, &folders, &ruled).tally.waiting);
    Ok((waiting.into_iter().take(ROUND))
        .map(|k| sheet_pair(&s, k))
        .collect())
}

/// The series whose volumes the first measurement or O340 scored before
/// this test, so the held-out result is read with them and without.
const DISCLOSED: [&str; 4] = ["chainsaw-man", "dandadan", "tongari", "ruridragon"];

/// The report's label column and its dev column, in characters.
pub(super) const LABEL_WIDTH: usize = 56;
pub(super) const DEV_WIDTH: usize = 24;

const SPLITS: [&str; 2] = ["dev", "held out"];

/// One split's two tables, as its run wrote them.
#[derive(Debug, Clone, Copy)]
pub(super) struct Tables<'a> {
    pub rows: &'a [PairRow],
    pub lookups: &'a [LookupLine],
}

/// One split as the report reads it: what every judgement reads, and each
/// rule's judgement.
struct Judgements<'a> {
    s: Scene<'a>,
    ruled: Ruled<'a>,
    folders: Vec<Folder<'a>>,
    lookups: &'a [LookupLine],
    in_volume: Judged,
    copy: Judged,
    links: Vec<(String, String)>,
    six: Judged,
    volumes: Vec<VolumeLine>,
}

/// One rule's judgement among a split's.
type Pick = for<'x> fn(&'x Judgements<'x>) -> &'x Judged;

/// The dev split's judgements and the held-out split's, `None` for one with
/// no rows, as a split not yet scored has none.
type Both<'a> = [Option<Judgements<'a>>; 2];

fn judgements<'a>(
    m: &'a Manifest,
    t: Tables<'a>,
    frozen: &Frozen,
    verdicts: &'a [Adjudication],
    dev_tops: &Tops,
) -> Result<Option<Judgements<'a>>, String> {
    if t.rows.is_empty() {
        return Ok(None);
    }
    let (s, ruled, folders) = read(m, t.rows, frozen, verdicts)?;
    let in_volume = judged_in_volume(&s, frozen, &ruled, dev_tops);
    let (copy, links) = judged_copies(&s, frozen, &ruled);
    let (six, volumes) = judged_six(&s, frozen, &folders, &ruled);
    Ok(Some(Judgements {
        s,
        ruled,
        folders,
        lookups: t.lookups,
        in_volume,
        copy,
        links,
        six,
        volumes,
    }))
}

/// A report line with its dev and held-out figures side by side, `-` for
/// none. Two spaces follow the label and the dev cell, so one that fills its
/// column never runs into the next.
pub(super) fn side_cells(out: &mut String, label: &str, cells: [Option<String>; 2]) {
    let [dev, held_out] = cells.map(|c| c.unwrap_or_else(|| "-".to_owned()));
    let line = format!("{label:<LABEL_WIDTH$}  {dev:<DEV_WIDTH$}  {held_out}");
    let _ = writeln!(out, "{}", line.trim_end());
}

fn side(out: &mut String, label: &str, both: &Both, cell: impl Fn(&Judgements) -> String) {
    side_cells(
        out,
        label,
        [&both[0], &both[1]].map(|j| j.as_ref().map(&cell)),
    );
}

fn columns(out: &mut String) {
    side_cells(out, "", SPLITS.map(|name| Some(name.to_owned())));
}

fn outcome_text(outcome: Outcome) -> String {
    match outcome {
        Outcome::Passes => "passes".to_owned(),
        Outcome::PassesAfter(1) => "passes after 1 relabel".to_owned(),
        Outcome::PassesAfter(n) => format!("passes after {n} relabels"),
        Outcome::Fails => "fails".to_owned(),
        Outcome::Untested => "untested".to_owned(),
    }
}

/// A pair as the report names it, with its C where it is a scored pair: a
/// link's two folders have none.
fn pair_text(s: &Scene, (a, b): &(String, String)) -> String {
    let at = |path: &String| s.at.get(path.as_str()).copied();
    match at(a).zip(at(b)).and_then(|(i, j)| s.row(i, j)) {
        Some(k) => format!("{a} and {b}, C {:.6}", s.rows[k].c),
        None => format!("{a} and {b}"),
    }
}

/// Each split's pairs that `pairs` names, a line each.
fn listed(
    out: &mut String,
    what: &str,
    both: &Both,
    pairs: impl for<'x> Fn(&'x Judgements<'x>) -> &'x [(String, String)],
) {
    for (name, j) in SPLITS.iter().zip(both) {
        let Some(j) = j else {
            continue;
        };
        for pair in pairs(j) {
            let _ = writeln!(out, "{name} {what}: {}", pair_text(&j.s, pair));
        }
    }
}

/// What a rule's judgement found on each split, and the pairs it names.
fn judged_lines(
    out: &mut String,
    both: &Both,
    judged: impl for<'x> Fn(&'x Judgements<'x>) -> &'x Judged,
) {
    side(out, "outcome", both, |j| outcome_text(judged(j).outcome));
    side(out, "failures", both, |j| {
        judged(j).failures.len().to_string()
    });
    side(out, "awaiting the owner", both, |j| {
        judged(j).to_owner.len().to_string()
    });
    side(out, "relabels", both, |j| judged(j).relabels.to_string());
    listed(out, "failure", both, |j| &judged(j).failures);
    listed(out, "awaiting the owner", both, |j| &judged(j).to_owner);
}

/// A rule's bar and the dev negative it stands on.
fn bar_text(bar: Option<f64>, pair: Option<&Negative>, gap: f64) -> String {
    let set = pair.map_or_else(
        || "no dev negative".to_owned(),
        |(a, b, c)| format!("the highest dev negative, {a} and {b} at C {c:.6}"),
    );
    match bar {
        Some(bar) => format!("{bar:.4} (exactly {bar}): {set}, plus the gap {gap}"),
        None => format!("none fits, from {set}"),
    }
}

/// `right of n`, or `-` where there is nothing to count.
fn of(right: usize, n: usize) -> String {
    if n == 0 {
        "-".to_owned()
    } else {
        format!("{right} of {n}")
    }
}

/// Counts by series, each a figure and what it is out of.
type BySeries<'a> = BTreeMap<&'a str, (usize, usize)>;

/// A figure and what it is out of.
fn add(count: &mut (usize, usize), hit: bool) {
    count.0 += usize::from(hit);
    count.1 += 1;
}

/// A count over every series, then each series on a line of its own, the
/// four disclosed first, then every series but those four, each cell as
/// `cell` writes a figure and what it is out of.
fn series_lines(
    out: &mut String,
    label: &str,
    counts: &[Option<BySeries>; 2],
    cell: fn(usize, usize) -> String,
) {
    let cells = |keep: &dyn Fn(&str) -> bool| {
        counts.each_ref().map(|c| {
            c.as_ref().map(|c| {
                let (right, n) = (c.iter())
                    .filter(|(name, _)| keep(name))
                    .fold((0, 0), |(r, n), (_, &(x, y))| (r + x, n + y));
                cell(right, n)
            })
        })
    };
    side_cells(out, label, cells(&|_| true));
    let others: BTreeSet<&str> = (counts.iter().flatten())
        .flat_map(|c| c.keys().copied())
        .filter(|name| !DISCLOSED.contains(name))
        .collect();
    for name in DISCLOSED {
        side_cells(out, &format!("  {name} (disclosed)"), cells(&|s| s == name));
    }
    for &name in &others {
        side_cells(out, &format!("  {name}"), cells(&|s| s == name));
    }
    side_cells(
        out,
        "  every series but the four disclosed",
        cells(&|s| !DISCLOSED.contains(&s)),
    );
}

/// Lines 1 and 2's chapters of one split, by series: how many anchor right,
/// of those a held volume holds, and how many in no held volume a wrong pair
/// at or above the bar would anchor, of those; the extras and ranges among
/// them again, as the design lists them; and, apart, dev chapters in no held
/// volume wrong against held-out volumes, which no held-out series holds. A
/// chapter anchors right only where its top C reaches the bar and no wrong
/// or unlabelled pair shares it.
struct Anchors<'a> {
    right: BySeries<'a>,
    line_two: BySeries<'a>,
    extras_right: (usize, usize),
    extras_line_two: (usize, usize),
    dev_line_two: (usize, usize),
}

/// An extra mark or a chapter range in a member's name.
fn extra_or_range(x: &Member) -> bool {
    let reading = read_name(file_name(&x.path));
    reading.extra || reading.range.is_some()
}

fn anchors<'a>(j: &Judgements<'a>, bar: Option<f64>) -> Anchors<'a> {
    let mut a = Anchors {
        right: BTreeMap::new(),
        line_two: BTreeMap::new(),
        extras_right: (0, 0),
        extras_line_two: (0, 0),
        dev_line_two: (0, 0),
    };
    let split = j.s.rows.first().map(|row| row.split);
    let at_bar = |c: f64| bar.is_some_and(|bar| c >= bar);
    let c = |k: usize| j.s.rows[k].c;
    for (chapter, scored) in in_volume_rows(&j.s, &j.ruled) {
        let x = &j.s.m.members[chapter];
        let own = Some(x.split) == split;
        if in_no_held_volume(j.s.m, chapter) {
            let wrong = (scored.iter()).any(|e| e.2 == Class::Negative && at_bar(c(e.0)));
            if !own {
                add(&mut a.dev_line_two, wrong);
                continue;
            }
            add(a.line_two.entry(x.series.as_str()).or_default(), wrong);
            if extra_or_range(x) {
                add(&mut a.extras_line_two, wrong);
            }
            continue;
        }
        if !own || !scored.iter().any(|e| e.2 == Class::Positive) {
            continue;
        }
        let top = top_c(&j.s, &scored);
        let right = at_bar(top)
            && (scored.iter())
                .filter(|e| c(e.0).total_cmp(&top).is_eq())
                .all(|e| e.2 == Class::Positive);
        add(a.right.entry(x.series.as_str()).or_default(), right);
        if extra_or_range(x) {
            add(&mut a.extras_right, right);
        }
    }
    a
}

fn lines_one_two(out: &mut String, both: &Both, frozen: &Frozen) {
    let bar = frozen.chapter_in_volume;
    let pair = frozen.chapter_in_volume_pair.as_ref();
    let _ = writeln!(
        out,
        "\n## lines 1 and 2: the chapter-in-volume rule\nbar: {}",
        bar_text(bar, pair, frozen.gap)
    );
    columns(out);
    let found = [&both[0], &both[1]].map(|j| j.as_ref().map(|j| anchors(j, bar)));
    let count = |f: fn(&Anchors) -> (usize, usize)| {
        found.each_ref().map(|a| {
            a.as_ref().map(|a| {
                let (hit, n) = f(a);
                of(hit, n)
            })
        })
    };
    series_lines(
        out,
        "line 1: chapters anchored right, of its positives",
        &found
            .each_ref()
            .map(|a| a.as_ref().map(|a| a.right.clone())),
        of,
    );
    side_cells(
        out,
        "line 1: extras and ranges anchored right, of those",
        count(|a| a.extras_right),
    );
    series_lines(
        out,
        "line 2: wrong pair at or above the bar, of its chapters",
        &found
            .each_ref()
            .map(|a| a.as_ref().map(|a| a.line_two.clone())),
        of,
    );
    side_cells(
        out,
        "line 2: extras and ranges wrong at or above the bar",
        count(|a| a.extras_line_two),
    );
    side_cells(
        out,
        "line 2: dev chapters wrong against held-out volumes",
        count(|a| a.dev_line_two),
    );
    side(
        out,
        "line 1: wrong pairs their own volume outscores",
        both,
        |j| j.in_volume.reported.len().to_string(),
    );
    judged_lines(out, both, |j| &j.in_volume);
    listed(out, "outscored", both, |j| &j.in_volume.reported);
}

/// Line 3's figures on one split: the copies, how many reach the bar, those
/// that do not, and the highest pair of two numbers in one series.
struct LineThree {
    copies: usize,
    clearing: usize,
    below: Vec<usize>,
    two_numbers: Option<usize>,
}

fn copy_figures(j: &Judgements, bar: Option<f64>) -> LineThree {
    let s = &j.s;
    let mut found = LineThree {
        copies: 0,
        clearing: 0,
        below: Vec::new(),
        two_numbers: None,
    };
    for k in 0..s.rows.len() {
        let (row, (i, other)) = (&s.rows[k], s.pairs[k]);
        if s.copy(k, j.ruled.get(&k).copied()).1 == Some(Class::Positive) {
            found.copies += 1;
            if bar.is_some_and(|bar| row.c >= bar) {
                found.clearing += 1;
            } else {
                found.below.push(k);
            }
        }
        let (first, second) = (&s.m.members[i], &s.m.members[other]);
        let two_numbers = chapter_kind(first.kind)
            && chapter_kind(second.kind)
            && first.series == second.series
            && row.a_slots.min(row.b_slots) >= MIN_CHAPTER_SLOTS
            && copy_class(s.m, i, other) == CopyClass::DifferentNumber;
        if two_numbers && found.two_numbers.is_none_or(|best| row.c > s.rows[best].c) {
            found.two_numbers = Some(k);
        }
    }
    found
}

fn line_three(out: &mut String, both: &Both, frozen: &Frozen) {
    let bar = frozen.copy;
    let _ = writeln!(
        out,
        "\n## line 3: the copy rule\nbar: {}\nfolders link on copies of {} numbers",
        bar_text(bar, frozen.copy_pair.as_ref(), frozen.gap),
        frozen.link_numbers
    );
    columns(out);
    let found = [&both[0], &both[1]].map(|j| j.as_ref().map(|j| copy_figures(j, bar)));
    let cell = |f: &dyn Fn(&LineThree) -> String| found.each_ref().map(|c| c.as_ref().map(f));
    side_cells(
        out,
        "copies at or above the bar, of all copies",
        cell(&|c| of(c.clearing, c.copies)),
    );
    side(out, "links between folders", both, |j| {
        j.links.len().to_string()
    });
    judged_lines(out, both, |j| &j.copy);
    listed(out, "link", both, |j| &j.links);
    for ((name, j), f) in SPLITS.iter().zip(both).zip(&found) {
        let (Some(j), Some(f)) = (j, f) else {
            continue;
        };
        for &k in &f.below {
            let pair = pair_text(&j.s, &j.s.named(k));
            let _ = writeln!(out, "{name} copy below the bar: {pair}");
        }
        let highest =
            (f.two_numbers).map_or_else(|| "none".to_owned(), |k| pair_text(&j.s, &j.s.named(k)));
        let _ = writeln!(
            out,
            "{name} highest pair of two numbers in one series: {highest}"
        );
    }
}

fn placed_text(at: Option<Placed>) -> String {
    match at {
        Some(Placed::Anchor(v)) => format!("v{v:02}, anchored"),
        Some(Placed::Copy(v)) => format!("v{v:02}, by its copy's anchor"),
        Some(Placed::Number(v)) => format!("v{v:02}, by number"),
        Some(Placed::Between(v)) => format!("v{v:02}, between two volumes"),
        Some(Placed::ItemAfter(v)) => format!("an item after v{v:02}"),
        Some(Placed::ItemBefore(v)) => format!("an item before v{v:02}"),
        Some(Placed::Entry) => "the chapter entry".to_owned(),
        Some(Placed::EntryEnd) => "the end of the chapter entry".to_owned(),
        None => "nowhere, as its series holds no volume or no bar fits".to_owned(),
    }
}

/// Each member's slots, as its rows give them.
fn slots_of(s: &Scene) -> HashMap<usize, u32> {
    let mut out = HashMap::new();
    for (row, &(i, j)) in s.rows.iter().zip(&s.pairs) {
        out.insert(i, row.a_slots);
        out.insert(j, row.b_slots);
    }
    out
}

/// Line 4's chapters on one split, each with what puts it on the line, its
/// slots, its best pair against a volume, pack or omnibus among those with
/// the chapter as A (the pairs a bar covers), its truth, and where approach B
/// sends it; and how many are short, extras, ranges and numberless.
fn line_four_lines(j: &Judgements, bar: Option<f64>) -> (Vec<String>, [usize; 4]) {
    let s = &j.s;
    let slots = slots_of(s);
    let mut best: HashMap<usize, usize> = HashMap::new();
    for k in 0..s.rows.len() {
        if let Some((i, _)) = s.chapter_as_a(k) {
            let kept = best.entry(i).or_insert(k);
            if s.rows[k].c > s.rows[*kept].c {
                *kept = k;
            }
        }
    }
    let placed: HashMap<usize, Placed> = (j.folders.iter())
        .flat_map(|(_, list)| list.iter().copied())
        .collect();
    let split = s.rows.first().map(|row| row.split);
    let (mut lines, mut counts) = (Vec::new(), [0; 4]);
    for (i, one) in s.m.members.iter().enumerate() {
        let Some(&length) =
            (slots.get(&i)).filter(|_| chapter_kind(one.kind) && Some(one.split) == split)
        else {
            continue;
        };
        let reading = read_name(file_name(&one.path));
        let marks = [
            length < MIN_CHAPTER_SLOTS,
            reading.extra,
            reading.range.is_some(),
            reading.number.is_none() && reading.range.is_none(),
        ];
        if !marks.contains(&true) {
            continue;
        }
        let what: Vec<&str> = (marks.iter().zip(["short", "extra", "range", "numberless"]))
            .filter(|(on, _)| **on)
            .map(|(_, name)| name)
            .collect();
        for (count, on) in counts.iter_mut().zip(marks) {
            *count += usize::from(on);
        }
        let pair = best.get(&i).map_or_else(
            || "no pair against a volume with the chapter as A".to_owned(),
            |&k| {
                let reach = if bar.is_some_and(|bar| s.rows[k].c >= bar) {
                    "at or above"
                } else {
                    "under"
                };
                format!("best {}, {reach} the bar", pair_text(s, &s.named(k)))
            },
        );
        let truth = match (one.in_volume, one.after_volume) {
            (Some(v), _) => format!("in v{v:02}"),
            (None, Some(v)) => format!("after v{v:02}"),
            (None, None) => "none".to_owned(),
        };
        lines.push(format!(
            "{}: {}; {length} slots; {pair}; truth {truth}; placed {}",
            one.path,
            what.join(", "),
            placed_text(placed.get(&i).copied())
        ));
    }
    (lines, counts)
}

fn line_four(out: &mut String, both: &Both, frozen: &Frozen) {
    let _ = writeln!(
        out,
        "\n## line 4: short chapters, extras, ranges and numberless chapters"
    );
    columns(out);
    let bar = frozen.chapter_in_volume;
    let found = [&both[0], &both[1]].map(|j| j.as_ref().map(|j| line_four_lines(j, bar)));
    let names = ["short, under 8 slots", "extras", "ranges", "numberless"];
    for (n, what) in names.iter().enumerate() {
        let cells = found
            .each_ref()
            .map(|f| f.as_ref().map(|f| f.1[n].to_string()));
        side_cells(out, what, cells);
    }
    for (name, f) in SPLITS.iter().zip(&found) {
        for line in f.iter().flat_map(|f| &f.0) {
            let _ = writeln!(out, "{name} {line}");
        }
    }
}

/// Line 5 on one split. When the chapter asks: of its chapters of 8 slots or
/// more inside a held volume, how many have such a volume among their
/// leaders (the first measurement's P2), by series, and how many leaders no
/// row scores against their chapter, which count as no hit. When the volume
/// asks: each volume holding a chapter file, with where each of them ranks
/// among its leaders.
struct LineFive<'a> {
    p2: BySeries<'a>,
    unscored: usize,
    volumes: Vec<String>,
    holding_none: usize,
}

fn asks<'a>(j: &Judgements<'a>) -> Result<LineFive<'a>, String> {
    let s = &j.s;
    let split = s.rows.first().map(|row| row.split);
    let slots = slots_of(s);
    let positive = |k: usize| s.in_volume(k, j.ruled.get(&k).copied()).1 == Some(Class::Positive);
    let mut held: HashMap<usize, Vec<usize>> = HashMap::new();
    // Either side: a chapter's truth holds whichever side it was scored on,
    // and line 5 reads no C against a bar.
    for k in 0..s.rows.len() {
        if let Some((i, _)) = s.chapter_of(k)
            && positive(k)
        {
            let (first, second) = s.pairs[k];
            let volume = if first == i { second } else { first };
            held.entry(volume).or_default().push(i);
        }
    }
    let mut found = LineFive {
        p2: BTreeMap::new(),
        unscored: 0,
        volumes: Vec::new(),
        holding_none: 0,
    };
    for line in j.lookups {
        let i = member(&s.at, &line.member)?;
        let one = &s.m.members[i];
        if Some(one.split) != split {
            continue;
        }
        let ranked = (line.ranked.iter())
            .map(|path| member(&s.at, path))
            .collect::<Result<Vec<usize>, String>>()?;
        if chapter_kind(one.kind) {
            let inside = one.in_volume.is_some() && !in_no_held_volume(s.m, i);
            if !inside || slots.get(&i).is_none_or(|&n| n < MIN_CHAPTER_SLOTS) {
                continue;
            }
            let mut hit = false;
            for &leader in &ranked {
                match s.row(i, leader) {
                    Some(k) => hit |= positive(k),
                    None => found.unscored += 1,
                }
            }
            add(found.p2.entry(one.series.as_str()).or_default(), hit);
        } else if volume_kind(one.kind) {
            let Some(chapters) = held.get(&i) else {
                found.holding_none += 1;
                continue;
            };
            let mut ranks: Vec<Option<usize>> = (chapters.iter())
                .map(|c| ranked.iter().position(|r| r == c).map(|p| p + 1))
                .collect();
            ranks.sort_by_key(|r| r.unwrap_or(usize::MAX));
            let ranks: Vec<String> = (ranks.iter())
                .map(|r| r.map_or_else(|| "-".to_owned(), |r| r.to_string()))
                .collect();
            found.volumes.push(format!(
                "{}: holds {} chapter files, ranked {}",
                one.path,
                chapters.len(),
                ranks.join(" ")
            ));
        }
    }
    Ok(found)
}

fn line_five(out: &mut String, both: &Both) -> Result<(), String> {
    let _ = writeln!(out, "\n## line 5: the lookup");
    columns(out);
    let mut found = [None, None];
    for (slot, j) in found.iter_mut().zip(both) {
        *slot = j.as_ref().map(asks).transpose()?;
    }
    let cell = |f: &dyn Fn(&LineFive) -> String| found.each_ref().map(|a| a.as_ref().map(f));
    let p2 = found.each_ref().map(|a| a.as_ref().map(|a| a.p2.clone()));
    series_lines(
        out,
        &format!("P2: a holding volume among a chapter's {LEADERS} leaders"),
        &p2,
        |hits, asked| match asked {
            0 => of(hits, asked),
            _ => format!("{} ({})", of(hits, asked), share(hits, asked)),
        },
    );
    side_cells(
        out,
        &format!("P2 against its {P2_PERCENT}%"),
        cell(&|a| {
            let (hits, asked) = (a.p2.values()).fold((0, 0), |(h, n), &(x, y)| (h + x, n + y));
            match (asked, reaches(hits, asked, P2_PERCENT)) {
                (0, _) => "not measured".to_owned(),
                (_, true) => "holds".to_owned(),
                (_, false) => "fails".to_owned(),
            }
        }),
    );
    side_cells(
        out,
        "P2: leaders no row scores, counted as no hit",
        cell(&|a| a.unscored.to_string()),
    );
    side_cells(
        out,
        "volumes holding a chapter file",
        cell(&|a| a.volumes.len().to_string()),
    );
    side_cells(
        out,
        "volumes holding none",
        cell(&|a| a.holding_none.to_string()),
    );
    for (name, a) in SPLITS.iter().zip(&found) {
        for line in a.iter().flat_map(|a| &a.volumes) {
            let _ = writeln!(out, "{name} {line}");
        }
    }
    Ok(())
}

/// Line 6's placements by number on one split, by series: how many landed
/// right, of how many.
fn placed_by_series<'a>(j: &Judgements<'a>) -> BySeries<'a> {
    let series: HashMap<&str, &str> = (j.folders.iter())
        .filter_map(|(dir, list)| {
            let &(i, _) = list.first()?;
            Some((*dir, j.s.m.members[i].series.as_str()))
        })
        .collect();
    let mut out = BySeries::new();
    for l in &j.volumes {
        if let Some(&name) = series.get(l.folder.as_str()) {
            let n = out.entry(name).or_default();
            n.0 += usize::try_from(l.right).unwrap_or(usize::MAX);
            n.1 += usize::try_from(l.by_number).unwrap_or(usize::MAX);
        }
    }
    out
}

/// Line 6's extras and ranges of 8 slots or more on one split: how many,
/// and how many approach B put in a volume, beside one as an item of their
/// own, and in the chapter entry.
fn extras_placed(j: &Judgements) -> [usize; 4] {
    let slots = slots_of(&j.s);
    let mut counts = [0; 4];
    for &(i, at) in j.folders.iter().flat_map(|(_, list)| list) {
        let long = slots.get(&i).is_some_and(|&n| n >= MIN_CHAPTER_SLOTS);
        if !long || !extra_or_range(&j.s.m.members[i]) {
            continue;
        }
        let place = match at {
            Placed::Anchor(_) | Placed::Copy(_) | Placed::Number(_) | Placed::Between(_) => 1,
            Placed::ItemAfter(_) | Placed::ItemBefore(_) => 2,
            Placed::Entry | Placed::EntryEnd => 3,
        };
        counts[0] += 1;
        counts[place] += 1;
    }
    counts
}

fn number_text(n: Option<f64>) -> String {
    n.map_or_else(|| "-".to_owned(), |n| n.to_string())
}

fn six_lines(out: &mut String, both: &Both, frozen: &Frozen) {
    let _ = writeln!(
        out,
        "\n## line 6: approach B\nwrong placements allowed: {}",
        frozen.wrong_placements
    );
    columns(out);
    let by_series = [&both[0], &both[1]].map(|j| j.as_ref().map(placed_by_series));
    series_lines(
        out,
        "chapters placed by number that landed right",
        &by_series,
        of,
    );
    let extras = [&both[0], &both[1]].map(|j| j.as_ref().map(extras_placed));
    let names = [
        "line 6: extras and ranges of 8 slots or more",
        "  in a volume",
        "  an item beside a volume, by step 5",
        "  the chapter entry, by step 5",
    ];
    for (n, what) in names.iter().enumerate() {
        let cells = (extras.each_ref()).map(|e| e.as_ref().map(|e| e[n].to_string()));
        side_cells(out, what, cells);
    }
    judged_lines(out, both, |j| &j.six);
    for (name, j) in SPLITS.iter().zip(both) {
        for l in j.iter().flat_map(|j| &j.volumes) {
            let between = if l.between.is_empty() {
                String::new()
            } else {
                format!("; step 4: {}", l.between.join(", "))
            };
            let _ = writeln!(
                out,
                "{name} {} v{:02}: last anchor {}, last chapter {}, placed by number {}, right {}, \
                 wrong {}, awaiting the owner {}{between}",
                l.folder,
                l.volume,
                number_text(l.last_anchor),
                number_text(l.last_chapter),
                l.by_number,
                l.right,
                l.wrong,
                l.awaiting
            );
        }
    }
}

/// Line 7, from `names.tsv`'s reading of each split's members.
fn line_seven(out: &mut String, m: &Manifest) {
    let _ = writeln!(out, "\n## line 7: the parser, as names.tsv lists it");
    columns(out);
    let of_split = [Split::Dev, Split::HeldOut].map(|split| {
        let members: Vec<Member> = (m.members.iter())
            .filter(|x| x.split == split)
            .cloned()
            .collect();
        let differs = (names_tsv("", &members).lines())
            .filter(|l| l.ends_with("\tdiffers"))
            .count();
        let numberless = (members.iter())
            .filter(|x| x.kind == Kind::Chapter)
            .map(|x| read_name(file_name(&x.path)))
            .filter(|r| r.number.is_none() && r.range.is_none())
            .count();
        [members.len(), differs, numberless]
    });
    let names = [
        "members",
        "names main reads differently",
        "chapters reading no number",
    ];
    for (n, what) in names.iter().enumerate() {
        side_cells(out, what, of_split.map(|f| Some(f[n].to_string())));
    }
}

/// A rule's outcome over both splits: it passes only where it passes on
/// each, and the relabels it passes after are held out's, as dev's came
/// before the freeze.
fn combined(dev: Outcome, held_out: Outcome) -> Outcome {
    match (dev, held_out) {
        (Outcome::Fails, _) | (_, Outcome::Fails) => Outcome::Fails,
        (Outcome::Untested, _) | (_, Outcome::Untested) => Outcome::Untested,
        (_, after) => after,
    }
}

fn verdict_line(
    out: &mut String,
    rule: &str,
    both: &Both,
    judged: impl for<'x> Fn(&'x Judgements<'x>) -> &'x Judged,
) {
    let [dev, held_out] = [&both[0], &both[1]].map(|j| j.as_ref().map(&judged));
    let waiting: usize = ([dev, held_out].iter().flatten())
        .map(|j| j.to_owner.len())
        .sum();
    let text = match (dev, held_out) {
        (Some(d), Some(h)) => format!(
            "{} (dev {}, held out {})",
            outcome_text(combined(d.outcome, h.outcome)),
            outcome_text(d.outcome),
            outcome_text(h.outcome)
        ),
        (Some(d), None) => format!("dev {}, held out not yet scored", outcome_text(d.outcome)),
        (None, Some(h)) => format!("held out {}, dev not scored", outcome_text(h.outcome)),
        (None, None) => "nothing scored".to_owned(),
    };
    let pending = if waiting > 0 {
        format!("; {waiting} pairs await the owner")
    } else {
        String::new()
    };
    let _ = writeln!(out, "verdict: {rule}: {text}{pending}");
}

/// The chapters test's report: the bars, then lines 1 to 7 as the design
/// gives each, dev and held out side by side, and, last, a `verdict:` line
/// for each rule. A split not yet scored has no rows.
pub(super) fn report_text(
    stamp: &str,
    m: &Manifest,
    dev: Tables,
    held_out: Tables,
    frozen: &Frozen,
    verdicts: &[Adjudication],
) -> Result<String, String> {
    for (t, split) in [(dev, Split::Dev), (held_out, Split::HeldOut)] {
        if let Some(row) = t.rows.iter().find(|row| row.split != split) {
            return Err(format!(
                "{} and {}: a pair of the other split in the {} scores",
                row.a,
                row.b,
                split_name(split)
            ));
        }
    }
    let dev = judgements(m, dev, frozen, verdicts, &Tops::new())?;
    let dev_tops: Tops = dev.as_ref().map_or_else(Tops::new, |j| {
        (in_volume_rows(&j.s, &j.ruled).into_iter())
            .map(|(chapter, scored)| (chapter, top_c(&j.s, &scored)))
            .collect()
    });
    let both: Both = [dev, judgements(m, held_out, frozen, verdicts, &dev_tops)?];
    let mut out = format!("{stamp}\n");
    columns(&mut out);
    side(&mut out, "pairs scored", &both, |j| {
        j.s.rows.len().to_string()
    });
    side(&mut out, "verdicts on them", &both, |j| {
        j.ruled.len().to_string()
    });
    lines_one_two(&mut out, &both, frozen);
    line_three(&mut out, &both, frozen);
    line_four(&mut out, &both, frozen);
    line_five(&mut out, &both)?;
    six_lines(&mut out, &both, frozen);
    line_seven(&mut out, m);
    out.push('\n');
    let rules: [(&str, Pick); 3] = [
        ("the chapter-in-volume rule, lines 1 and 2", |j| {
            &j.in_volume
        }),
        ("the copy rule, line 3", |j| &j.copy),
        ("approach B, line 6", |j| &j.six),
    ];
    for (rule, judged) in rules {
        verdict_line(&mut out, rule, &both, judged);
    }
    Ok(out)
}
