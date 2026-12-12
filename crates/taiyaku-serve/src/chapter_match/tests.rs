use std::collections::BTreeSet;

use taiyaku_core::{Direction, PageHash, PageRange, Run, Slot, expand};

use super::{CHAPTER_LEADERS, ChapterEntry, leaders, volume_pages, volumes_seen};
use crate::volume_match::Entry;

/// `n` hashes fixed by `seed`, by xorshift, so two fixtures share a page
/// only where a test puts the same hash in both.
fn hashes(seed: u64, n: usize) -> Vec<PageHash> {
    let mut state = seed;
    let mut next = move || {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        state
    };
    (0..n)
        .map(|_| PageHash([next(), next(), next(), next()]))
        .collect()
}

/// `hashes`, each with its lowest bit flipped: a page 1 bit off.
fn off(hashes: &[PageHash]) -> Vec<PageHash> {
    let flip = |h: &PageHash| {
        let mut words = h.0;
        words[0] ^= 1;
        PageHash(words)
    };
    hashes.iter().map(flip).collect()
}

/// A single volume file with no volume number, so a fixture sets only what its
/// test separates.
fn volume(key: &str, slots: &[PageHash], libraries: &[i64]) -> Entry {
    Entry {
        key: key.to_owned(),
        slots: slots.to_vec(),
        libraries: libraries.iter().copied().collect(),
        series: None,
        volume: None,
        volume_end: None,
    }
}

/// A chapter of library 1 whose name hints no volume.
fn chapter(slots: &[PageHash]) -> ChapterEntry {
    ChapterEntry {
        key: "chapter".to_owned(),
        slots: slots.to_vec(),
        libraries: BTreeSet::from([1]),
        volume_hint: None,
    }
}

/// a, a single volume in library 2 alone, holds all six of the chapter's
/// pages unchanged. b, a range book of library 1, holds the first four 1 bit
/// off among pages of its own, and c, a single volume of libraries 1 and 3,
/// the last two 1 bit off. d shares library 1 and holds none of its pages.
/// Every shape is offered and only where a library is shared: b and c lead, a
/// never does, though nearer on every page, and d, with no vote, is no leader.
#[test]
fn a_chapter_is_offered_volumes_of_every_shape_it_shares_a_library_with() {
    let q = hashes(21, 6);
    let own = hashes(22, 4);
    let book = [&own[..2], &off(&q[..4]), &own[2..]].concat();
    let volumes = [
        volume("a", &q, &[2]),
        Entry {
            volume: Some(1.0),
            volume_end: Some(3.0),
            ..volume("b", &book, &[1])
        },
        volume("c", &off(&q[4..]), &[1, 3]),
        volume("d", &hashes(25, 6), &[1]),
    ];
    assert_eq!(leaders(&volumes, &chapter(&q)), [1, 2]);
}

/// d holds two of the chapter's pages and a, b and c one each. The name hints
/// volume 2, which c is, its digest the largest of the three it ties with, so
/// c follows d and the digest orders the rest. With no hint, b, which has no
/// volume, takes no tie for lacking one too.
#[test]
fn a_vote_tie_goes_to_the_hinted_volume_then_the_smaller_digest() {
    let q = hashes(23, 5);
    let at = |key, number, slots: &[PageHash]| Entry {
        volume: number,
        ..volume(key, slots, &[1])
    };
    let volumes = [
        at("a", Some(1.0), &q[..1]),
        at("b", None, &q[1..2]),
        at("c", Some(2.0), &q[2..3]),
        at("d", Some(4.0), &q[3..]),
    ];
    let hinted = ChapterEntry {
        volume_hint: Some(2.0),
        ..chapter(&q)
    };
    assert_eq!(leaders(&volumes, &hinted), [3, 2, 0, 1]);
    assert_eq!(leaders(&volumes, &chapter(&q)), [3, 0, 1, 2]);
}

/// One volume more than [`CHAPTER_LEADERS`] each hold one of the chapter's
/// pages, and the one with the largest digest a second: it leads, the rest
/// follow by digest, and the last of them is cut.
#[test]
fn leaders_stop_at_chapter_leaders() {
    let n = CHAPTER_LEADERS + 1;
    let q = hashes(24, n + 1);
    let mut volumes: Vec<Entry> = (0..n)
        .map(|i| volume(&format!("v{i:02}"), &q[i..=i], &[1]))
        .collect();
    volumes[n - 1].slots.push(q[n]);
    let expected: Vec<usize> = std::iter::once(n - 1)
        .chain(0..CHAPTER_LEADERS - 1)
        .collect();
    assert_eq!(leaders(&volumes, &chapter(&q)), expected);
}

fn paired(a: (u32, u32), b: (u32, u32)) -> Run {
    Run::paired(PageRange::new(a.0, a.1), PageRange::new(b.0, b.1))
}

/// The volume's page 2 is a spread split into two slots, so from page 3 on a
/// page's slot is one more than its number. As B, the volume's slots 8 to 13
/// and 15 to 20 are paired by long runs, pages 7 to 12 and 14 to 19, and its
/// pages 1 and 2 by a run of three before them, too short to count. As A, a
/// run of three, then slots 8 to 13 and a run of exactly four, 15 to 18.
#[test]
fn volume_pages_name_pages_not_slots() {
    let mut wide = [false; 20];
    wide[2] = true;
    let table = expand(&wide, Direction::RightToLeft);
    assert_eq!(table.len(), 21);

    let chapter_first = [
        paired((0, 2), (1, 3)),
        Run::gap(PageRange::new(3, 4)),
        paired((5, 10), (8, 13)),
        paired((11, 16), (15, 20)),
    ];
    assert_eq!(
        volume_pages(&chapter_first, false, (&table, 20)),
        Some((7, 19))
    );

    let volume_first = [
        paired((4, 6), (0, 2)),
        paired((8, 13), (3, 8)),
        Run::gap(PageRange::new(14, 14)),
        paired((15, 18), (10, 13)),
    ];
    assert_eq!(
        volume_pages(&volume_first, true, (&table, 20)),
        Some((7, 17))
    );

    assert_eq!(volume_pages(&chapter_first[..2], false, (&table, 20)), None);
}

/// The volume's page 8 is a strip run of three entries, 8 to 10, read as one
/// page, so its pages after it start at entries 11 and 12, of 13. A long run
/// ending on that page spans to its third entry, 10, as the volume's B and as
/// its A, and so does one where the joined page is the volume's last, of 11
/// entries.
#[test]
fn a_volume_span_ending_on_a_joined_page_takes_its_last_entry() {
    let table: Vec<Slot> = [0, 1, 2, 3, 4, 5, 6, 7, 8, 11, 12]
        .map(|page| Slot { page, half: None })
        .to_vec();
    let chapter_first = [paired((0, 4), (4, 8))];
    assert_eq!(
        volume_pages(&chapter_first, false, (&table, 13)),
        Some((4, 10))
    );
    let volume_first = [paired((4, 8), (0, 4))];
    assert_eq!(
        volume_pages(&volume_first, true, (&table, 13)),
        Some((4, 10))
    );
    assert_eq!(
        volume_pages(&chapter_first, false, (&table[..9], 11)),
        Some((4, 10))
    );
}

/// SHA-256 of `a\nb\n`.
const A_AND_B: &str = "911169ddaaf146aff539f58c26c489af3b892dff0fe283c1c264c65ae5aa59a2";

/// The chapter's libraries are 1 and 3; a is in 1 and b in 2 and 3. A volume
/// in library 2 alone leaves the digest as it was, one in library 3 changes
/// it, and the order the volumes come in does not.
#[test]
fn volumes_seen_reads_only_volumes_sharing_a_library() {
    let libraries = BTreeSet::from([1, 3]);
    let (a, b) = (volume("a", &[], &[1]), volume("b", &[], &[2, 3]));
    let seen = volumes_seen(&[a.clone(), b.clone()], &libraries);
    assert_eq!(seen, A_AND_B);

    let elsewhere = volume("c", &[], &[2]);
    let with_elsewhere = [a.clone(), elsewhere, b.clone()];
    assert_eq!(volumes_seen(&with_elsewhere, &libraries), seen);
    assert_eq!(volumes_seen(&[b.clone(), a.clone()], &libraries), seen);

    let arrived = volume("0", &[], &[3]);
    assert_ne!(volumes_seen(&[a, b, arrived], &libraries), seen);
}
