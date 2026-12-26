//! A loose chapter's lookup: the volume files it asks of, the volume pages a
//! pair of it covers, and the volume files it saw, from which the pass tells
//! when it is due again.
//!
//! A chapter asks over volume files only, so a copy of it takes no vote from
//! the volume holding both; its copies are found by number instead. A volume's
//! own lookup never sees a chapter.

use std::collections::BTreeSet;
use std::fmt::Write as _;

use sha2::{Digest, Sha256};
use taiyaku_core::{PageHash, PageRange, Run, Slot};
use taiyaku_library::chapter_matches::{Kind, containment_score};

use crate::volume_match::{Entry, LONG_RUN, Scored, hamming, page_entries, same, votes};

/// Recorded in each chapter's mark, so a chapter looked up under another C,
/// chapter vote, [`CHAPTER_LEADERS`], number check or
/// [`FLOOR`](taiyaku_library::chapter_matches::FLOOR) is looked up again: a
/// pair under the floor is never stored, so a floor lowered alone would leave
/// a marked chapter's pairs between the two floors unstored.
pub const CHAPTER_SCORER_VERSION: u32 = 4;

/// Greatest unmatched gap on the shorter side when bridging a short run onto
/// an accepted run in a volume–chapter pair.
pub const MAX_BRIDGE_GAP_A: u32 = 1;

/// Greatest unmatched gap on the longer side when bridging a short run onto
/// an accepted run in a volume–chapter pair.
pub const MAX_BRIDGE_GAP_B: u32 = 4;

/// The most unpaired slots at a chapter's two ends, counted together, that C
/// leaves out. A translator's credits spread is two. This and
/// `MIN_PAIRED_FOR_ENDS` are measured, not free to raise (O942).
const MAX_LEFT_OUT_ENDS: u32 = 4;

/// The fewest paired slots that vouch for leaving a chapter's ends out.
const MIN_PAIRED_FOR_ENDS: u32 = 10;

/// Two of a volume's slots at most this many bits apart are copies of one
/// page, as its blank pages are.
const COPY_BITS: u32 = 26;

/// Chapter-only scoring output built from the solver's paired runs.
#[derive(Debug, Clone, PartialEq)]
pub struct ChapterScored {
    pub c: f64,
    pub long_paired: u32,
    pub span_b: u32,
    pub runs: Vec<Run>,
}

fn within_bridge_gap(earlier: (PageRange, PageRange), later: (PageRange, PageRange)) -> bool {
    let gap_a = later
        .0
        .start
        .saturating_sub(earlier.0.end)
        .saturating_sub(1);
    let gap_b = later
        .1
        .start
        .saturating_sub(earlier.1.end)
        .saturating_sub(1);
    gap_a <= MAX_BRIDGE_GAP_A && gap_b <= MAX_BRIDGE_GAP_B
}

fn seed_bounds(paired: &[(PageRange, PageRange)], accepted: &[bool]) -> Option<(u32, u32, u32)> {
    let mut long_paired = 0u32;
    let mut first_b = u32::MAX;
    let mut last_b = 0u32;
    let mut any = false;
    for (&(a, b), &ok) in paired.iter().zip(accepted) {
        if ok {
            long_paired += a.len();
            first_b = first_b.min(b.start);
            last_b = last_b.max(b.end);
            any = true;
        }
    }
    any.then_some((long_paired, first_b, last_b))
}

/// The chapter slots C counts: all of them, less a few unpaired ones before
/// the first of the accepted `runs` and after the last. A chapter carries
/// pages its volume does not print, credits or colour pages, and they say
/// nothing about which volume holds the rest.
fn counted_slots(a_slots: u32, long_paired: u32, runs: &[Run], volume: &[PageHash]) -> u32 {
    let (Some(first), Some(last)) = (runs.first(), runs.last()) else {
        return a_slots;
    };
    let ends = first.a.start + (a_slots - 1 - last.a.end);
    if ends > MAX_LEFT_OUT_ENDS || long_paired < MIN_PAIRED_FOR_ENDS {
        return a_slots;
    }
    // Blank pages pair with any volume's blank pages, so a stretch of copies
    // vouches for nothing. Only the paired slots are searched for them, as a
    // pack may hold a volume twice.
    let at = |slot: u32| usize::try_from(slot).expect("a slot index fits usize");
    let paired: Vec<PageHash> = (runs.iter())
        .filter_map(|run| run.b)
        .flat_map(|b| &volume[at(b.start)..=at(b.end)])
        .copied()
        .collect();
    let copies = (paired.iter().enumerate())
        .filter(|&(x, &page)| {
            (paired.iter().enumerate())
                .any(|(y, &other)| x != y && hamming(page, other) <= COPY_BITS)
        })
        .count();
    if copies * 4 > paired.len() {
        a_slots
    } else {
        a_slots - ends
    }
}

/// Score a chapter pair from [`Scored`] without modifying volume scoring.
///
/// Seeds with paired runs of at least [`LONG_RUN`]. For [`Kind::Volume`],
/// bridges short runs within `(`[`MAX_BRIDGE_GAP_A`]`, `[`MAX_BRIDGE_GAP_B`]`)`
/// to fixpoint while keeping `C >= base_c`, recovering split front matter; for
/// [`Kind::SameNumber`], omits short runs without bridging so interior noise
/// cannot inflate copy scores. Unaccepted stray runs are omitted from `runs`.
///
/// For [`Kind::Volume`], C then leaves out a few unpaired slots at the
/// chapter's ends (`counted_slots`). `other` is the other file's slots.
///
/// # Panics
///
/// Panics if a run of `scored` lies outside `other`.
#[must_use]
pub fn score_chapter(scored: &Scored, kind: Kind, other: &[PageHash]) -> ChapterScored {
    let paired: Vec<(PageRange, PageRange)> = scored
        .runs
        .iter()
        .filter_map(|run| run.b.map(|b| (run.a, b)))
        .collect();
    let mut accepted: Vec<bool> = paired.iter().map(|(a, _)| a.len() >= LONG_RUN).collect();

    let Some((mut long_paired, mut first_b, mut last_b)) = seed_bounds(&paired, &accepted) else {
        return ChapterScored {
            c: 0.0,
            long_paired: 0,
            span_b: 0,
            runs: Vec::new(),
        };
    };

    // Guard against the unbridged seed C rather than intermediate C so a
    // chained outer run (such as a chapter's opening page after a bridged
    // 3-page section) is kept while loose boundary noise cannot drag C, counted
    // over the whole chapter, below seed.
    let base_c = containment_score(long_paired, scored.a_slots, last_b - first_b + 1);

    if kind == Kind::Volume {
        loop {
            let mut changed = false;
            for idx in 0..paired.len() {
                if accepted[idx] {
                    continue;
                }
                let candidate = paired[idx];
                let prev_fits =
                    idx > 0 && accepted[idx - 1] && within_bridge_gap(paired[idx - 1], candidate);
                let next_fits = idx + 1 < paired.len()
                    && accepted[idx + 1]
                    && within_bridge_gap(candidate, paired[idx + 1]);
                if !prev_fits && !next_fits {
                    continue;
                }
                let next_lp = long_paired + candidate.0.len();
                let next_first = first_b.min(candidate.1.start);
                let next_last = last_b.max(candidate.1.end);
                let c_next = containment_score(next_lp, scored.a_slots, next_last - next_first + 1);
                if c_next >= base_c {
                    accepted[idx] = true;
                    long_paired = next_lp;
                    first_b = next_first;
                    last_b = next_last;
                    changed = true;
                }
            }
            if !changed {
                break;
            }
        }
    }

    let span_b = last_b - first_b + 1;
    let runs: Vec<Run> = paired
        .into_iter()
        .zip(accepted)
        .filter(|&(_, ok)| ok)
        .map(|((a, b), _)| Run::paired(a, b))
        .collect();
    // A volume shorter than its chapter goes first in `scored`, so the ends
    // its runs leave are its own. At equal lengths the digests say which goes
    // first, and the score must not turn on them.
    let longer = !scored.swapped && scored.b_slots > scored.a_slots;
    let counted = if kind == Kind::Volume && longer {
        counted_slots(scored.a_slots, long_paired, &runs, other)
    } else {
        scored.a_slots
    };
    let c = containment_score(long_paired, counted, span_b);
    ChapterScored {
        c,
        long_paired,
        span_b,
        runs,
    }
}

/// How many of a chapter's leaders are scored. More than a volume's
/// [`LEADERS`](crate::volume_match::LEADERS): a chapter's pages sit in every
/// edition of its volume and in every range book holding it, so the volume it
/// anchors in can rank below several others holding it too.
pub const CHAPTER_LEADERS: usize = 10;

/// A loose chapter taking part in the lookup.
#[derive(Debug, Clone, PartialEq)]
pub struct ChapterEntry {
    /// The file's digest.
    pub key: String,
    pub slots: Vec<PageHash>,
    /// The libraries with matching on that reach the chapter.
    pub libraries: BTreeSet<i64>,
    /// The volume its name places it in, as [`Entry::volume`] reads one, which
    /// only breaks a tie in votes.
    pub volume_hint: Option<f64>,
}

/// The volume files `chapter` should be scored against, at most
/// [`CHAPTER_LEADERS`], best first, as indices into `volumes`, which are
/// sorted by key.
///
/// Each informative slot of the chapter votes for the file holding its nearest
/// informative slot among the volume files sharing a library with it, of any
/// shape, since a chapter's volume may be held only in a range book; a distance
/// tie goes to the earlier slot, by digest and then position. Files tied on
/// votes go to the one whose volume is the hint, then the smaller digest.
pub fn leaders(volumes: &[Entry], chapter: &ChapterEntry) -> Vec<usize> {
    let shared =
        (volumes.iter().enumerate()).filter(|&(_, v)| !v.libraries.is_disjoint(&chapter.libraries));
    let hinted = |v: &Entry| same(v.volume, chapter.volume_hint);
    let mut ranked: Vec<(usize, u32)> = votes(&chapter.slots, shared).into_iter().collect();
    ranked.sort_by(|&(x, x_votes), &(y, y_votes)| {
        let (x, y) = (&volumes[x], &volumes[y]);
        (y_votes.cmp(&x_votes))
            .then_with(|| hinted(y).cmp(&hinted(x)))
            .then_with(|| x.key.cmp(&y.key))
    });
    ranked
        .into_iter()
        .take(CHAPTER_LEADERS)
        .map(|(v, _)| v)
        .collect()
}

/// The first and last archive entry of the volume's pages that a pair's
/// accepted runs pair, or `None` when `runs` holds no paired run: the first
/// page's first entry and the last page's last, so the span holds every entry
/// of a strip run read as one page, and a chapter ending on one is inside its
/// volume. `runs` are the accepted runs from [`score_chapter`], in slots,
/// `table` is the volume's slot table with `entries` its file's entries, and
/// `volume_is_a` says which side of the runs it is. Entries, so the stored
/// span names what a reader opens however the volume's spreads were split.
///
/// # Panics
///
/// Panics if a slot index in `runs` exceeds `usize::MAX` or lies outside
/// `table`.
#[must_use]
pub fn volume_pages(
    runs: &[Run],
    volume_is_a: bool,
    (table, entries): (&[Slot], u32),
) -> Option<(u32, u32)> {
    let sides = runs
        .iter()
        .filter_map(|run| run.b.map(|b| if volume_is_a { run.a } else { b }));
    let first = sides.clone().map(|side| side.start).min()?;
    let last = sides.map(|side| side.end).max()?;
    let at = |slot: u32| usize::try_from(slot).expect("a slot index fits usize");
    Some((
        table[at(first)].page,
        page_entries(table, at(last), entries).1,
    ))
}

/// A digest of the volume files sharing a library with `libraries`: SHA-256
/// over their sorted digests, each followed by a newline, in lowercase hex. A
/// chapter's mark keeps it, so a volume arriving in or leaving a library the
/// chapter shares makes it due again while nothing anchors it. It reads the set
/// of libraries alone, so a pass computes it once per set, not per chapter.
pub fn volumes_seen(volumes: &[Entry], libraries: &BTreeSet<i64>) -> String {
    let mut keys: Vec<&str> = (volumes.iter())
        .filter(|v| !v.libraries.is_disjoint(libraries))
        .map(|v| v.key.as_str())
        .collect();
    keys.sort_unstable();
    let mut hasher = Sha256::new();
    for key in keys {
        hasher.update(key.as_bytes());
        hasher.update(b"\n");
    }
    hasher.finalize().iter().fold(String::new(), |mut hex, b| {
        let _ = write!(hex, "{b:02x}");
        hex
    })
}

#[cfg(test)]
mod tests;
