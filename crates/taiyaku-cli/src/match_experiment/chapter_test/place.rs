//! Approach B's placement of one directory's chapters, as §4 of the chapters
//! design gives it (`docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`);
//! line 6 of the chapters test judges where it puts them.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};

use super::super::rule::MIN_CHAPTER_SLOTS;

/// A chapter as placement reads it: its name's reading, its slots, and what
/// its pages matched.
#[derive(Debug, Clone)]
pub(super) struct Chapter {
    pub number: Option<f64>,
    pub extra: bool,
    pub range: Option<(f64, f64)>,
    pub slots: u32,
    pub hint: Option<u32>,
    /// C against each held volume number, the best over that volume's
    /// editions; empty under `MIN_CHAPTER_SLOTS`.
    pub scores: BTreeMap<u32, f64>,
    /// The volume a copy of this chapter in another directory anchored in.
    pub copy_anchor: Option<u32>,
}

/// Where §4 puts a chapter, by the step that put it there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Placed {
    Anchor(u32),
    Copy(u32),
    Number(u32),
    Between(u32),
    /// An extra or range as an item of its own right after the volume.
    ItemAfter(u32),
    /// An extra or range as an item of its own right before the volume.
    ItemBefore(u32),
    /// The chapter entry, at the chapter's number.
    Entry,
    /// The end of the chapter entry, where a numberless chapter goes.
    EntryEnd,
}

impl Placed {
    fn volume(self) -> Option<u32> {
        match self {
            Self::Anchor(v) | Self::Copy(v) | Self::Number(v) | Self::Between(v) => Some(v),
            Self::ItemAfter(_) | Self::ItemBefore(_) | Self::Entry | Self::EntryEnd => None,
        }
    }
}

/// §4 step 1: the volume with the highest C, where it reaches `bar`. The
/// highest rather than the first over the bar, since a chapter can clear the
/// bar against a neighbouring volume too. Two volumes sharing the top say
/// nothing about which holds the chapter, and a short chapter always finds
/// somewhere to align.
pub(super) fn anchor(c: &Chapter, bar: f64) -> Option<u32> {
    if c.slots < MIN_CHAPTER_SLOTS {
        return None;
    }
    let (&volume, &best) = c.scores.iter().max_by(|a, b| a.1.total_cmp(b.1))?;
    let tops = (c.scores.values())
        .filter(|s| s.total_cmp(&best).is_eq())
        .count();
    (best >= bar && tops == 1).then_some(volume)
}

/// Neither an extra nor a range: the chapters steps 3 and 4 place by number.
fn whole(c: &Chapter) -> bool {
    c.number.is_some() && !c.extra && c.range.is_none()
}

/// §4 steps 1 to 6 over one directory's chapters, in the directory's order.
/// Numbers are compared within the directory alone, because two sources can
/// number one series differently.
pub(super) fn place(folder: &[Chapter], held: &BTreeSet<u32>, bar: f64) -> Vec<Placed> {
    let by_pages: Vec<Option<Placed>> = (folder.iter())
        .map(|c| (anchor(c, bar).map(Placed::Anchor)).or(c.copy_anchor.map(Placed::Copy)))
        .collect();
    // Step 3 reads "anchored chapters", and step 2 places a chapter "with no
    // anchor": a copy bounds no number. Nor does a range, which says no one
    // number (§1). An extra's anchor is a page anchor like any other.
    let anchors: Vec<(f64, (bool, u32))> = (folder.iter().zip(&by_pages))
        .filter_map(|(c, p)| match p {
            Some(Placed::Anchor(v)) => c.number.map(|n| (n, (c.extra, *v))),
            _ => None,
        })
        .collect();
    let numbered: Vec<Option<Placed>> = (folder.iter().zip(&by_pages))
        .map(|(c, p)| match (p, c.number) {
            (Some(p), _) => Some(*p),
            (None, Some(n)) if whole(c) => Some(by_number(c, n, &anchors, held)),
            _ => None,
        })
        .collect();
    // Step 5 reads where the whole chapters went, the entry included.
    let wholes: Vec<(f64, Option<u32>)> = (folder.iter().zip(&numbered))
        .filter_map(|(c, p)| match (whole(c), c.number, p) {
            (true, Some(n), Some(p)) => Some((n, p.volume())),
            _ => None,
        })
        .collect();
    (folder.iter().zip(numbered))
        .map(|(c, p)| p.unwrap_or_else(|| as_item(c, &wholes)))
        .collect()
}

/// Number order, then the rest of the key between chapters of one number, so
/// the nearest of several chapters sharing a number does not hang on the
/// directory's order. For an anchor the rest is its extra mark, since an
/// extra follows the whole chapter of its number, then its volume. For a
/// whole chapter it is where the chapter went, with the entry placed so that
/// a chapter in a volume is preferred over one in the entry (`as_item`).
fn number_order<T: Ord>(a: &(f64, T), b: &(f64, T)) -> Ordering {
    a.0.total_cmp(&b.0).then(a.1.cmp(&b.1))
}

/// Steps 3, 4 and 6 for a whole chapter its pages placed nowhere. An
/// anchored chapter of its own number bounds it from both sides: a directory
/// can hold several sources' copies of one chapter, which belong together, so
/// the copy joins its sibling's volume, and siblings anchored in two volumes
/// leave it to the entry. Of anchors sharing the nearest number, the later
/// volume bounds the chapter from below and the earlier from above, since a
/// chapter after one in a volume sits in no earlier volume, and one before it
/// in no later.
fn by_number(c: &Chapter, n: f64, anchors: &[(f64, (bool, u32))], held: &BTreeSet<u32>) -> Placed {
    let from_n = |a: &(f64, (bool, u32))| a.0.total_cmp(&n).then(a.1.0.cmp(&false));
    let below = (anchors.iter())
        .filter(|a| from_n(a).is_le())
        .max_by(|a, b| number_order(a, b));
    let above = (anchors.iter())
        .filter(|a| from_n(a).is_ge())
        .min_by(|a, b| number_order(a, b));
    match (below.map(|a| a.1.1), above.map(|a| a.1.1)) {
        (Some(lo), Some(hi)) if lo == hi => Placed::Number(lo),
        (Some(lo), Some(hi))
            if lo.checked_add(1) == Some(hi) && held.contains(&lo) && held.contains(&hi) =>
        {
            Placed::Between(between(c, lo, hi))
        }
        // One bound alone places nothing: below the first anchor a chapter may
        // sit in an earlier volume or, below volume 1's, in none, as a prologue.
        _ => Placed::Entry,
    }
}

/// Step 4: the volume with the higher C, then the hinted one, then the
/// earlier. A short chapter counts as unscored, since it goes by its number
/// only. The design is silent on a tie with no hint, which takes the earlier
/// as when neither volume scored.
fn between(c: &Chapter, lo: u32, hi: u32) -> u32 {
    let scored = c.slots >= MIN_CHAPTER_SLOTS;
    if let (true, Some(a), Some(b)) = (scored, c.scores.get(&lo), c.scores.get(&hi)) {
        match a.total_cmp(b) {
            Ordering::Greater => return lo,
            Ordering::Less => return hi,
            Ordering::Equal => {}
        }
    }
    if c.hint == Some(hi) { hi } else { lo }
}

/// Step 5 for an extra, a range or a numberless chapter its pages placed
/// nowhere (§6): after the volume holding the nearest whole chapter below
/// it, else before the volume holding the nearest above, else in the entry.
/// A range goes by its first number, and a whole chapter of an extra's own
/// number is below the extra. At one number a chapter in a volume is
/// preferred over one in the entry, which says nothing of where the number
/// stands: the entry sorts before every volume looking below, and after every
/// volume looking above.
fn as_item(c: &Chapter, wholes: &[(f64, Option<u32>)]) -> Placed {
    let Some(at) = c.number.or(c.range.map(|(first, _)| first)) else {
        return Placed::EntryEnd;
    };
    let below = (wholes.iter())
        .filter(|w| w.0 <= at)
        .max_by(|a, b| number_order(a, b))
        .map(|w| w.1);
    let above = (wholes.iter())
        .filter(|w| w.0 > at)
        .map(|&(n, v)| (n, (v.is_none(), v)))
        .min_by(number_order)
        .map(|w| w.1.1);
    match (below, above) {
        (Some(Some(v)), _) => Placed::ItemAfter(v),
        (None, Some(Some(v))) => Placed::ItemBefore(v),
        _ => Placed::Entry,
    }
}
