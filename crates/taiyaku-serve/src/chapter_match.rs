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
use taiyaku_core::{PageHash, Run, Slot};

use crate::volume_match::{Entry, LONG_RUN, page_entries, same, votes};

/// Recorded in each chapter's mark, so a chapter looked up under another C,
/// chapter vote, [`CHAPTER_LEADERS`], number check or
/// [`FLOOR`](taiyaku_library::chapter_matches::FLOOR) is looked up again: a
/// pair under the floor is never stored, so a floor lowered alone would leave
/// a marked chapter's pairs between the two floors unstored.
pub const CHAPTER_SCORER_VERSION: u32 = 1;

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

/// The first and last archive entry of the volume's pages that a pair's long
/// runs pair, or `None` with no long run: the first page's first entry and
/// the last page's last, so the span holds every entry of a strip run read as
/// one page, and a chapter ending on one is inside its volume. `runs` are the
/// scorer's, in slots, `table` is the volume's slot table with `entries` its
/// file's entries, and `volume_is_a` says which side of the runs it is.
/// Entries, so the stored span names what a reader opens however the
/// volume's spreads were split.
pub fn volume_pages(
    runs: &[Run],
    volume_is_a: bool,
    (table, entries): (&[Slot], u32),
) -> Option<(u32, u32)> {
    let sides = (runs.iter())
        .filter(|run| run.a.len() >= LONG_RUN)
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
