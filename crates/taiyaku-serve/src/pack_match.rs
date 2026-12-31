//! A range pack's lookup and its stretch search: which single volumes a pack
//! is scored against, and where in the pack's pages each aligns. Design:
//! the spec `2026-11-22-content-matching-pack-cuts-design.md`,
//! §3 and §4.
//!
//! Part B's match pass will call it (spec §3), and it is public so that a
//! measurement can run it from outside this crate.
//! Derive decides a cut from stored stretches with `taiyaku_library::pack_cut`
//! instead, since `taiyaku-library` cannot depend on this crate.

use std::collections::BTreeMap;
use std::ops::Range;

use taiyaku_core::{PageHash, PageRange, Run, Slot};
use taiyaku_library::matches::{PACK_BAR, Participant};
use taiyaku_library::pack_cut::Stretch;

use crate::chapter_match::volume_pages;
use crate::match_pass;
use crate::volume_match::{Entry, LEADERS, LONG_RUN, Slots, same, score, votes};

/// Files as the match pass lists them, parallel by index.
#[derive(Debug, Clone, PartialEq)]
pub struct Listing {
    pub entries: Vec<Entry>,
    /// Each entry's slot table.
    pub tables: Vec<Vec<Slot>>,
    /// Each entry's archive entries, its page count.
    pub pages: Vec<u32>,
}

/// `participants` read by the match pass's own participant step, so a pack
/// and its candidates are measured as the pass would read them. A file whose
/// prints the pass refuses is left out, said.
#[must_use]
pub fn listed(participants: Vec<Participant>) -> Listing {
    let mut listing = Listing {
        entries: Vec::with_capacity(participants.len()),
        tables: Vec::with_capacity(participants.len()),
        pages: Vec::with_capacity(participants.len()),
    };
    for participant in participants {
        let Some((entry, table, pages)) = match_pass::entry_of(participant) else {
            continue;
        };
        listing.entries.push(entry);
        listing.tables.push(table);
        listing.pages.push(pages);
    }
    listing
}

/// One file of a stretch search: its digest, its slots and their table, and
/// the archive entries it spans.
#[derive(Debug, Clone, Copy)]
pub struct Side<'a> {
    pub key: &'a str,
    pub hashes: &'a [PageHash],
    pub table: &'a [Slot],
    pub entries: u32,
}

impl Listing {
    /// Entry `at` as a side of a stretch search.
    #[must_use]
    pub fn side(&self, at: usize) -> Side<'_> {
        Side {
            key: &self.entries[at].key,
            hashes: &self.entries[at].slots,
            table: &self.tables[at],
            entries: self.pages[at],
        }
    }
}

/// The single volumes the range pack `entries[pack]` is scored against, as
/// indices into `entries` in rank order; none for a file with no range. Its
/// slots vote over the files of one volume sharing a library with it, ranked
/// by votes, then its series, then digest; a file with no vote is not offered.
/// Kept: the [`LEADERS`] best of each whole number of its range, not
/// [`LEADERS`] in all (O392), and the [`LEADERS`] best numbered outside it,
/// so a stretch of a volume the name leaves out can still be found (spec §3).
#[must_use]
pub fn pack_leaders(entries: &[Entry], pack: usize) -> Vec<usize> {
    let p = &entries[pack];
    let (Some(first), Some(last)) = (p.volume, p.volume_end) else {
        return Vec::new();
    };
    let candidates = (entries.iter().enumerate())
        .filter(|&(at, e)| at != pack && e.volume.is_some() && e.volume_end.is_none())
        .filter(|&(_, e)| !e.libraries.is_disjoint(&p.libraries));
    let mut ranked: Vec<(usize, u32)> = votes(&p.slots, candidates).into_iter().collect();
    ranked.sort_by(|&(x, x_votes), &(y, y_votes)| {
        let (x, y) = (&entries[x], &entries[y]);
        (y_votes.cmp(&x_votes))
            .then_with(|| same(y.series, p.series).cmp(&same(x.series, p.series)))
            .then_with(|| x.key.cmp(&y.key))
    });
    let numbered = |volume: f64| volume.fract() == 0.0 && first <= volume && volume <= last;
    // Each number of the range keeps its own leaders, and the files outside it
    // share one group, `None`. By bits, as `pack_cut::cut` matches a stretch
    // to its number by `total_cmp`.
    let mut offered: BTreeMap<Option<u64>, usize> = BTreeMap::new();
    (ranked.into_iter())
        .map(|(at, _)| at)
        .filter(|&at| {
            let group = (entries[at].volume)
                .filter(|&volume| numbered(volume))
                .map(f64::to_bits);
            let count = offered.entry(group).or_default();
            *count += 1;
            *count <= LEADERS
        })
        .collect()
}

/// The stretches of `pack` that `candidate`, of volume `volume`, aligns
/// over, by first page (spec §4). The first look, over the whole pack, gives
/// its stretch whatever its C, so a pack kept whole can name its best; a look
/// clearing [`PACK_BAR`] looks again before and after its long runs where at
/// least the candidate's slots remain, and a re-look gives a stretch only at
/// the bar. A look whose runs fall in several copies takes its best copy's.
/// A stretch spans its long runs in the pack's archive entries
/// ([`volume_pages`]), and is 0 to 0 with none.
///
/// # Panics
///
/// If the pack holds more than `u32::MAX` slots, as [`score`] does.
#[must_use]
pub fn stretches(volume: f64, candidate: Side<'_>, pack: Side<'_>) -> Vec<Stretch> {
    let search = Search {
        key: candidate.key,
        candidate: Slots {
            hashes: candidate.hashes.to_vec(),
            table: candidate.table.to_vec(),
        },
        pack,
    };
    let mut found = Vec::new();
    let mut looks: Vec<(Range<usize>, bool)> = vec![(0..pack.hashes.len(), true)];
    while let Some((segment, first_look)) = looks.pop() {
        if segment.len() < slot_at(LONG_RUN)
            || (!first_look && segment.len() < candidate.hashes.len())
        {
            continue;
        }
        let copy = search.best_copy(&segment);
        let cleared = copy.c >= PACK_BAR;
        if first_look || cleared {
            let (first, last) = copy.pages(pack);
            found.push(Stretch {
                volume,
                partner: candidate.key.to_owned(),
                c: copy.c,
                first,
                last,
            });
        }
        if let (true, Some((start, end))) = (cleared, copy.span()) {
            for rest in beside(&segment, slot_at(start), slot_at(end)) {
                looks.push((rest, false));
            }
        }
    }
    found.sort_by_key(|stretch| stretch.first);
    found
}

/// The slots of `segment` before slot `start` and after slot `end`, the first
/// and last of a span inside it.
///
/// # Panics
///
/// If the span is not inside `segment`. Each side is then a strict sub-range
/// of the segment, which is all that ends the search: a side as long as its
/// segment would be looked at again for ever.
fn beside(segment: &Range<usize>, start: usize, end: usize) -> [Range<usize>; 2] {
    assert!(
        segment.contains(&start) && segment.contains(&end),
        "slots {start} to {end} are not inside {segment:?}, so the search would not end"
    );
    [segment.start..start, end + 1..segment.end]
}

/// One candidate's stretch search over one pack.
struct Search<'a> {
    key: &'a str,
    candidate: Slots,
    pack: Side<'a>,
}

/// The candidate scored against some of the pack's slots: its C, and its
/// paired runs and long runs with the pack's side moved to the whole pack's
/// slots.
struct Look {
    c: f64,
    pack_is_a: bool,
    paired: Vec<Run>,
    long: Vec<Run>,
}

impl Search<'_> {
    /// The candidate scored against the pack's slots `range`.
    fn scored_in(&self, range: Range<usize>) -> Look {
        let slots = Slots {
            hashes: self.pack.hashes[range.clone()].to_vec(),
            table: self.pack.table[range.clone()].to_vec(),
        };
        let scored = score((self.key, &self.candidate), (self.pack.key, &slots));
        // `score` puts the shorter side first, or on equal lengths the smaller
        // key, so the pack is side a where it swapped the two.
        let pack_is_a = scored.swapped;
        let offset = u32::try_from(range.start).expect("a file's slot count fits u32");
        let paired: Vec<Run> = (scored.runs.iter())
            .filter(|run| run.b.is_some())
            .map(|run| in_whole_pack(run, pack_is_a, offset))
            .collect();
        let long = (paired.iter())
            .filter(|run| run.a.len() >= LONG_RUN)
            .cloned()
            .collect();
        Look {
            c: scored.c,
            pack_is_a,
            paired,
            long,
        }
    }

    /// The look at `segment`, or where its paired runs fall in several copies
    /// of the candidate, as `solve` can share one out over them, the look at
    /// the window of highest C, the earlier on a tie (spec §4, "Each copy
    /// scored alone"). Scored are the copy with more pairs than any other and
    /// each with one in [`COPY_SHARE`], but none whose window is under half the
    /// candidate's slots; with none to score, the look stands. A copy of fewer
    /// pairs is not, since against a window as short as a volume `solve` can
    /// pair an unrelated one well enough to clear [`PACK_BAR`].
    fn best_copy(&self, segment: &Range<usize>) -> Look {
        let whole = self.scored_in(segment.clone());
        let copies = whole.copies(self.candidate.hashes.len(), segment);
        if copies.len() < 2 {
            return whole;
        }
        let paired: u32 = copies.iter().map(|copy| copy.paired).sum();
        let most = copies.iter().map(|copy| copy.paired).max();
        let tied = copies
            .iter()
            .filter(|copy| Some(copy.paired) == most)
            .count()
            > 1;
        (copies.into_iter())
            .filter(|copy| {
                (!tied && Some(copy.paired) == most) || COPY_SHARE * copy.paired >= paired
            })
            // `score` measures C over the shorter side, so in a window cut short,
            // by the segment's edge or by pages the pack lacks, a part of a
            // volume scores as all of it.
            .filter(|copy| 2 * copy.window.len() >= self.candidate.hashes.len())
            .map(|copy| self.scored_in(copy.window))
            .reduce(|best, next| if next.c > best.c { next } else { best })
            .unwrap_or(whole)
    }
}

/// A copy without the most pairs is scored from one in this many of the look's.
/// Of a volume printed n times some copy holds at least one in n, so four
/// reaches a volume printed four times over, also where its copies tie, and a
/// whole copy beside a part printed again that holds up to three quarters of
/// the pairs (spec §4).
const COPY_SHARE: u32 = 4;

/// One copy of the candidate that a look's paired runs imply: the pack slots
/// a whole copy would hold, and how many of its slots the look paired.
struct Copy {
    window: Range<usize>,
    paired: u32,
}

impl Look {
    /// The pack's side of a paired run, and the candidate's.
    fn sides(&self, run: &Run) -> Option<(PageRange, PageRange)> {
        let b = run.b?;
        Some(if self.pack_is_a {
            (run.a, b)
        } else {
            (b, run.a)
        })
    }

    /// The long runs' first and last pack slots.
    fn span(&self) -> Option<(u32, u32)> {
        let on_pack = (self.long.iter()).filter_map(|run| self.sides(run).map(|(pack, _)| pack));
        let first = on_pack.clone().map(|side| side.start).min()?;
        let last = on_pack.map(|side| side.end).max()?;
        Some((first, last))
    }

    /// The long runs' first and last pages, in the pack's archive entries.
    fn pages(&self, pack: Side<'_>) -> (u32, u32) {
        volume_pages(&self.long, self.pack_is_a, (pack.table, pack.entries)).unwrap_or((0, 0))
    }

    /// Each copy of a candidate of `len` slots that the paired runs imply, its
    /// window in pack slots within `segment`, in order. A run's implied
    /// start is where a whole copy holding it would open: its first pack slot
    /// less its first candidate slot. Runs too short to count towards C still
    /// place a copy, since `solve` can leave one copy only a page or two.
    fn copies(&self, len: usize, segment: &Range<usize>) -> Vec<Copy> {
        let len = i64::try_from(len).expect("a file's slot count fits i64");
        let mut copies: Vec<(i64, i64, u32)> = Vec::new();
        for (pack, candidate) in self.paired.iter().filter_map(|run| self.sides(run)) {
            let start = i64::from(pack.start) - i64::from(candidate.start);
            match copies.last_mut() {
                // A copy printed again opens at least a volume later, and pages
                // a pack adds inside one copy move it a few, so half a volume
                // tells them apart. It counts from the copy's first run: pages
                // paired by chance between two copies step from one to the
                // other by less than that each time (spec §4).
                Some((first, last, paired)) if 2 * (start - *first) < len => {
                    *last = start;
                    *paired += pack.len();
                }
                _ => copies.push((start, start, pack.len())),
            }
        }
        let bound = |slot: usize| i64::try_from(slot).expect("a file's slot count fits i64");
        let (low, high) = (bound(segment.start), bound(segment.end));
        let within = |slot: i64| {
            usize::try_from(slot.clamp(low, high)).expect("a slot inside the segment fits usize")
        };
        (copies.into_iter())
            .map(|(first, last, paired)| Copy {
                window: within(first)..within(last + len),
                paired,
            })
            .collect()
    }
}

/// `run`, scored against the pack's slots from `offset`, with the pack's side
/// moved to the whole pack's slots.
fn in_whole_pack(run: &Run, pack_is_a: bool, offset: u32) -> Run {
    let shifted = |side: PageRange| PageRange::new(side.start + offset, side.end + offset);
    if pack_is_a {
        Run {
            a: shifted(run.a),
            b: run.b,
        }
    } else {
        Run {
            a: run.a,
            b: run.b.map(shifted),
        }
    }
}

fn slot_at(index: u32) -> usize {
    usize::try_from(index).expect("a slot index fits usize")
}

#[cfg(test)]
mod tests;
