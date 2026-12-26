use std::collections::BTreeSet;

use taiyaku_core::{Direction, PageHash, PageRange, Run, Slot, expand};
use taiyaku_library::chapter_matches::{COPY_BAR, IN_VOLUME_BAR, Kind};

use super::{
    CHAPTER_LEADERS, ChapterEntry, ChapterScored, MAX_BRIDGE_GAP_A, MAX_BRIDGE_GAP_B, leaders,
    score_chapter, volume_pages, volumes_seen,
};
use crate::volume_match::{Entry, Scored};

mod ends;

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
/// page's slot is one more than its number. `runs` are the accepted runs from
/// `score_chapter`: as B, the volume's slots 8 to 13 and 15 to 20 map to pages
/// 7 to 12 and 14 to 19; as A, slots 8 to 13 and 15 to 18 map to pages 7 to
/// 17; a gap run alone yields `None`.
#[test]
fn volume_pages_name_pages_not_slots() {
    let mut wide = [false; 20];
    wide[2] = true;
    let table = expand(&wide, Direction::RightToLeft);
    assert_eq!(table.len(), 21);

    let chapter_first = [
        Run::gap(PageRange::new(3, 4)),
        paired((5, 10), (8, 13)),
        paired((11, 16), (15, 20)),
    ];
    assert_eq!(
        volume_pages(&chapter_first, false, (&table, 20)),
        Some((7, 19))
    );

    let volume_first = [
        paired((8, 13), (3, 8)),
        Run::gap(PageRange::new(14, 14)),
        paired((15, 18), (10, 13)),
    ];
    assert_eq!(
        volume_pages(&volume_first, true, (&table, 20)),
        Some((7, 17))
    );

    assert_eq!(volume_pages(&chapter_first[..1], false, (&table, 20)), None);
    assert_eq!(volume_pages(&[], false, (&table, 20)), None);
}

/// Accepted short runs bridged by [`score_chapter`] (such as a chapter's first
/// page split by inserted volume front matter) are included in the returned
/// volume page span.
#[test]
fn volume_pages_includes_bridged_short_runs() {
    let table = expand(&[false; 20], Direction::RightToLeft);
    let accepted = [
        paired((0, 0), (1, 1)),
        paired((1, 3), (4, 6)),
        paired((4, 13), (8, 17)),
    ];
    assert_eq!(volume_pages(&accepted, false, (&table, 20)), Some((1, 17)));
}

fn scored_with(a_slots: u32, runs: Vec<Run>) -> Scored {
    Scored {
        v: 0.0,
        c: 0.0,
        long_paired: 0,
        a_slots,
        b_slots: 190,
        span_b: 0,
        runs,
        floor: Some(0.6),
        swapped: false,
    }
}

/// The slots of [`scored_with`]'s volume, no two of them near each other.
fn plain_volume() -> Vec<PageHash> {
    hashes(31, 190)
}

/// `hash` with its lowest `bits` bits flipped, at most 64.
fn apart(hash: PageHash, bits: u32) -> PageHash {
    let mut words = hash.0;
    words[0] ^= u64::MAX >> (64 - bits);
    PageHash(words)
}

/// C of a chapter pairing `paired` slots in one run from volume slot 40, with
/// `head` slots before it and `tail` after, against `volume`.
fn c_with_ends(kind: Kind, volume: &[PageHash], (head, run, tail): (u32, u32, u32)) -> f64 {
    let runs = vec![paired((head, head + run - 1), (40, 39 + run))];
    score_chapter(&scored_with(head + run + tail, runs), kind, volume).c
}

fn assert_c(got: f64, long_paired: u32, counted: u32) {
    let expected = f64::from(long_paired) / f64::from(counted);
    assert!((got - expected).abs() < 1e-12, "C {got}, not {expected}");
}

/// A 20-slot chapter closing on a two-slot credits spread its volume does not
/// print, or opening on two pages it does not, is scored over its other 18.
#[test]
fn pages_added_at_a_chapters_end_are_left_out_of_its_count() {
    let volume = plain_volume();
    assert_c(c_with_ends(Kind::Volume, &volume, (0, 18, 2)), 18, 18);
    assert_c(c_with_ends(Kind::Volume, &volume, (2, 18, 0)), 18, 18);
}

/// The two ends count together: four slots are left out however they are
/// split, and a fifth puts all five back in the count.
#[test]
fn more_than_four_unpaired_end_slots_all_count() {
    let volume = plain_volume();
    assert_c(c_with_ends(Kind::Volume, &volume, (1, 20, 3)), 20, 20);
    assert_c(c_with_ends(Kind::Volume, &volume, (0, 20, 5)), 20, 25);
    assert_c(c_with_ends(Kind::Volume, &volume, (3, 20, 2)), 20, 25);
}

/// Ten paired slots are enough to leave an end out, nine are not.
#[test]
fn a_chapter_pairing_under_ten_slots_keeps_its_ends_in_the_count() {
    let volume = plain_volume();
    assert_c(c_with_ends(Kind::Volume, &volume, (0, 10, 2)), 10, 10);
    assert_c(c_with_ends(Kind::Volume, &volume, (0, 9, 2)), 9, 11);
}

/// Slots left unpaired between two runs stay in the count and in the span
/// while the end slots leave it.
#[test]
fn an_unpaired_slot_inside_a_chapter_still_counts() {
    let runs = vec![paired((1, 10), (40, 49)), paired((13, 22), (52, 61))];
    let got = score_chapter(&scored_with(24, runs), Kind::Volume, &plain_volume());
    assert_eq!((got.long_paired, got.span_b), (20, 22));
    let expected = (20.0 / 22.0) * (20.0 / 22.0);
    assert!((got.c - expected).abs() < 1e-12, "C {}", got.c);
}

/// A volume's run of blank pages pairs any chapter's blank pages, so twelve
/// near-identical slots do not vouch for the pages left out beside them.
#[test]
fn a_paired_run_of_near_identical_pages_keeps_the_ends_in_the_count() {
    let mut volume = plain_volume();
    let blank = volume[40];
    volume[40..52].fill(blank);
    assert_c(c_with_ends(Kind::Volume, &volume, (0, 12, 3)), 12, 15);
}

/// Of twelve paired slots, three alike are a quarter and leave the ends out;
/// four are more. Copies 26 bits apart are alike and 27 are not.
#[test]
fn up_to_a_quarter_of_the_paired_pages_may_be_alike() {
    let alike = |count: usize, bits: u32| {
        let mut volume = plain_volume();
        let page = volume[40];
        volume[41..40 + count].fill(apart(page, bits));
        volume
    };
    assert_c(c_with_ends(Kind::Volume, &alike(3, 26), (0, 12, 3)), 12, 12);
    assert_c(c_with_ends(Kind::Volume, &alike(4, 26), (0, 12, 3)), 12, 15);
    // Two pairs of copies, one at the distance under test: four alike at 26
    // bits, two at 27.
    let mut two_pairs = plain_volume();
    two_pairs[41] = apart(two_pairs[40], 26);
    two_pairs[43] = two_pairs[42];
    assert_c(c_with_ends(Kind::Volume, &two_pairs, (0, 12, 3)), 12, 15);
    two_pairs[41] = apart(two_pairs[40], 27);
    assert_c(c_with_ends(Kind::Volume, &two_pairs, (0, 12, 3)), 12, 12);
}

/// A pack holding the volume twice repeats every paired page outside the
/// stretch the chapter pairs, which says nothing against the pairing.
#[test]
fn a_pack_holding_the_volume_twice_still_leaves_the_ends_out() {
    let mut pack = plain_volume();
    pack.extend(plain_volume());
    assert_c(c_with_ends(Kind::Volume, &pack, (0, 18, 2)), 18, 18);
}

/// Two copies of a chapter are scored over every slot, and so is a volume
/// shorter than the chapter, whose own ends are the ones the runs leave.
#[test]
fn only_a_chapter_inside_a_volume_leaves_its_ends_out() {
    let volume = plain_volume();
    assert_c(c_with_ends(Kind::SameNumber, &volume, (0, 18, 2)), 18, 20);
    let swapped = Scored {
        swapped: true,
        ..scored_with(20, vec![paired((0, 17), (40, 57))])
    };
    assert_c(score_chapter(&swapped, Kind::Volume, &volume).c, 18, 20);
}

/// Which of two files as long as each other goes first is their digests' to
/// say, so neither order leaves the ends out.
#[test]
fn a_volume_as_long_as_its_chapter_scores_the_same_in_either_order() {
    let runs = vec![paired((0, 17), (2, 19))];
    for swapped in [false, true] {
        let scored = Scored {
            b_slots: 20,
            swapped,
            ..scored_with(20, runs.clone())
        };
        let got = score_chapter(&scored, Kind::Volume, &hashes(32, 20));
        assert_c(got.c, 18, 20);
    }
}

/// A 38-slot chapter split `1 + 3 + 34` by two inserted volume pages and one
/// inserted volume page bridges outward across both gaps (`gap_b = 1` then
/// `gap_b = 2`), keeping `c >= IN_VOLUME_BAR` and accepting all three runs.
#[test]
fn score_chapter_bridges_tight_front_matter_runs_like_frieren_c001() {
    let runs = vec![
        paired((0, 0), (0, 0)),
        paired((1, 3), (3, 5)),
        paired((4, 37), (7, 40)),
    ];
    let scored = scored_with(38, runs.clone());
    let got = score_chapter(&scored, Kind::Volume, &plain_volume());
    let expected_c = (38.0_f64 / 38.0) * (38.0_f64 / 41.0);
    assert_eq!(got.long_paired, 38);
    assert_eq!(got.span_b, 41);
    assert_eq!(got.c.to_bits(), expected_c.to_bits());
    assert!(got.c >= IN_VOLUME_BAR, "bridged C crosses bar: {}", got.c);
    assert_eq!(got.runs, runs);
}

/// An isolated length-1 stray match 50 slots away in the volume is dropped from
/// accepted runs and excluded from `long_paired` and `span_b`.
#[test]
fn score_chapter_drops_isolated_length_one_stray_runs() {
    let story = paired((0, 17), (10, 27));
    let stray = paired((19, 19), (77, 77));
    let scored = scored_with(
        20,
        vec![story.clone(), Run::gap(PageRange::new(18, 18)), stray],
    );
    let got = score_chapter(&scored, Kind::Volume, &plain_volume());
    assert_eq!(got.long_paired, 18);
    assert_eq!(got.span_b, 18);
    assert_eq!(got.runs, vec![story]);
}

/// Short runs exceeding `MAX_BRIDGE_GAP_B` (both interior and outer) or
/// `MAX_BRIDGE_GAP_A` are not bridged even when absorbing them raises `C`.
#[test]
fn score_chapter_refuses_short_run_past_gap_bound() {
    // Interior short run with gap_b = MAX_BRIDGE_GAP_B + 1 on both sides.
    let left = paired((0, 9), (0, 9));
    let mid = paired(
        (10, 11),
        (10 + MAX_BRIDGE_GAP_B + 1, 11 + MAX_BRIDGE_GAP_B + 1),
    );
    let right_b = 11 + MAX_BRIDGE_GAP_B + 1 + MAX_BRIDGE_GAP_B + 2;
    let right = paired((12, 21), (right_b, right_b + 9));
    let interior = score_chapter(
        &scored_with(22, vec![left.clone(), mid, right.clone()]),
        Kind::Volume,
        &plain_volume(),
    );
    assert_eq!(interior.long_paired, 20);
    assert_eq!(interior.runs, vec![left, right]);

    // Outer short run with gap_b = MAX_BRIDGE_GAP_B + 1 where c_next > base_c.
    let seed_a = paired((0, 4), (0, 4));
    let seed_b = paired((8, 12), (25, 29));
    let expected_seeds = vec![seed_a.clone(), seed_b.clone()];
    let outer_start = 29 + MAX_BRIDGE_GAP_B + 2;
    let outer = paired((13, 15), (outer_start, outer_start + 2));
    let outer_scored = score_chapter(
        &scored_with(16, vec![seed_a.clone(), seed_b.clone(), outer]),
        Kind::Volume,
        &plain_volume(),
    );
    assert_eq!(outer_scored.long_paired, 10);
    assert_eq!(outer_scored.span_b, 30);
    assert_eq!(outer_scored.runs, expected_seeds);

    // Outer short run with gap_a = MAX_BRIDGE_GAP_A + 1 where c_next > base_c.
    let gap_a_run = paired(
        (12 + MAX_BRIDGE_GAP_A + 2, 14 + MAX_BRIDGE_GAP_A + 2),
        (30, 32),
    );
    let gap_a_scored = score_chapter(
        &scored_with(17, vec![seed_a, seed_b, gap_a_run]),
        Kind::Volume,
        &plain_volume(),
    );
    assert_eq!(gap_a_scored.long_paired, 10);
    assert_eq!(gap_a_scored.span_b, 30);
    assert_eq!(gap_a_scored.runs, expected_seeds);
}

/// An outer short run within the gap bounds whose volume gap widens `span_b`
/// enough to push `C` below `base_c` is rejected, even at a positive volume
/// offset (`first_b > 0`) and on the exact `+ 1` span boundary.
#[test]
fn score_chapter_refuses_outer_short_run_that_lowers_c() {
    let main = paired((0, 17), (0, 17));
    let outer = paired(
        (18, 18),
        (17 + MAX_BRIDGE_GAP_B + 1, 17 + MAX_BRIDGE_GAP_B + 1),
    );
    let got = score_chapter(
        &scored_with(20, vec![main.clone(), outer]),
        Kind::Volume,
        &plain_volume(),
    );
    assert_eq!(got.long_paired, 18);
    assert_eq!(got.span_b, 18);
    // The two slots the refused run leaves at the end are not counted.
    assert_c(got.c, 18, 18);
    assert_eq!(got.runs, vec![main]);

    // Seed at volume pages 20..=29 (base_c = (10/12)*(10/10) = 0.8333) plus a
    // trailing 1-page run at 32 (c_next = (11/12)*(11/13) = 0.7756 < base_c),
    // where dropping `+ 1` on `next_span` or flipping `-` on `base_c` would accept it.
    let offset_seed = paired((0, 9), (20, 29));
    let near_tie = paired((10, 10), (32, 32));
    let offset_got = score_chapter(
        &scored_with(12, vec![offset_seed.clone(), near_tie]),
        Kind::Volume,
        &plain_volume(),
    );
    assert_eq!(offset_got.long_paired, 10);
    assert_eq!(offset_got.span_b, 10);
    assert_eq!(offset_got.runs, vec![offset_seed]);
}

/// A trailing short run after an accepted seed bridges via the preceding accepted
/// run, and is kept when `c_next >= base_c` on the exact `last_b - first_b + 1` span.
#[test]
fn score_chapter_bridges_trailing_short_run_after_seed() {
    let seed = paired((0, 7), (10, 17));
    let trailing = paired((8, 9), (19, 20));
    let got = score_chapter(
        &scored_with(10, vec![seed.clone(), trailing.clone()]),
        Kind::Volume,
        &plain_volume(),
    );
    let expected_c = (10.0_f64 / 10.0) * (10.0_f64 / 11.0);
    assert_eq!(got.long_paired, 10);
    assert_eq!(got.span_b, 11);
    assert_eq!(got.c.to_bits(), expected_c.to_bits());
    assert_eq!(got.runs, vec![seed, trailing]);
}

/// Pairs with only short runs (`< LONG_RUN`) yield zero score and empty runs.
#[test]
fn score_chapter_returns_zero_without_a_long_run() {
    let scored = scored_with(
        7,
        vec![
            paired((0, 0), (0, 0)),
            paired((1, 3), (2, 4)),
            paired((4, 6), (6, 8)),
        ],
    );
    let empty = ChapterScored {
        c: 0.0,
        long_paired: 0,
        span_b: 0,
        runs: Vec::new(),
    };
    assert_eq!(score_chapter(&scored, Kind::Volume, &plain_volume()), empty);
    assert_eq!(
        score_chapter(&scored, Kind::SameNumber, &plain_volume()),
        empty
    );
}

/// Same-number chapter pairs never bridge short runs (so noisy interior
/// chains cannot cross `COPY_BAR`), while `< LONG_RUN` runs are still omitted
/// from accepted runs.
#[test]
fn score_chapter_does_not_bridge_same_number_pairs_while_omitting_short_runs() {
    let head = paired((0, 3), (0, 3));
    let tail = paired((12, 16), (15, 19));
    let runs = vec![
        head.clone(),
        paired((4, 4), (5, 5)),
        paired((5, 6), (7, 8)),
        paired((7, 8), (10, 11)),
        paired((10, 11), (12, 13)),
        tail.clone(),
        paired((18, 19), (20, 21)),
    ];
    let got = score_chapter(&scored_with(20, runs), Kind::SameNumber, &plain_volume());
    let expected_c = (9.0_f64 / 20.0) * (9.0_f64 / 20.0);
    assert_eq!(got.long_paired, 9);
    assert_eq!(got.span_b, 20);
    assert_eq!(got.c.to_bits(), expected_c.to_bits());
    assert!(
        got.c < COPY_BAR,
        "unbridged copy stays below COPY_BAR: {}",
        got.c
    );
    assert_eq!(got.runs, vec![head, tail]);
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
