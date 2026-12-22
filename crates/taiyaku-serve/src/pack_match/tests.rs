use std::collections::BTreeSet;

use taiyaku_core::{Direction, PageHash, Slot};
use taiyaku_library::matches::{PACK_BAR, Participant};
use taiyaku_library::pack_cut::{Cut, Stretch, Whole, cut};

use super::{Listing, Side, beside, listed, pack_leaders, stretches};
use crate::fingerprint::{self, PagePrint};
use crate::match_pass;
use crate::volume_match::{Entry, Slots, score, slots};

/// `n` hashes fixed by `seed`, by xorshift, so a pair of fixtures shares a
/// page only where a test puts the same hash in both.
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

fn portrait(hash: PageHash) -> PagePrint {
    PagePrint {
        width: 1200,
        height: 1800,
        hash,
        halves: None,
        entries: 1,
    }
}

/// One whole portrait page a hash, so a side's slots are its hashes in order.
fn portraits(hashes: &[PageHash]) -> Slots {
    let prints: Vec<PagePrint> = hashes.iter().copied().map(portrait).collect();
    slots(&prints, Direction::RightToLeft)
}

/// A file of library 1 with no series or volume, so a fixture sets only what
/// its test separates.
fn entry(key: &str, slots: &[PageHash]) -> Entry {
    Entry {
        key: key.to_owned(),
        slots: slots.to_vec(),
        libraries: BTreeSet::from([1]),
        series: None,
        volume: None,
        volume_end: None,
    }
}

/// `entry` as a range book from volume `first` to `last`.
fn ranged(first: f64, last: f64, key: &str, slots: &[PageHash]) -> Entry {
    Entry {
        volume: Some(first),
        volume_end: Some(last),
        ..entry(key, slots)
    }
}

/// `entry` as single volume `volume`.
fn numbered(volume: f64, key: &str, slots: &[PageHash]) -> Entry {
    Entry {
        volume: Some(volume),
        ..entry(key, slots)
    }
}

/// `h` with its lowest `bits` bits flipped: that many bits from it.
fn flipped(h: PageHash, bits: u32) -> PageHash {
    let mut words = h.0;
    words[0] ^= (1 << bits) - 1;
    PageHash(words)
}

/// A file as the stretch search reads it: its key, its slots and the archive
/// entries its pages span.
struct File {
    key: &'static str,
    slots: Slots,
    entries: u32,
}

impl File {
    /// `prints` in reading order right to left.
    fn of(key: &'static str, prints: &[PagePrint]) -> File {
        File {
            key,
            slots: slots(prints, Direction::RightToLeft),
            entries: prints.iter().map(|print| print.entries).sum(),
        }
    }

    /// One whole portrait page of one entry a hash.
    fn portraits(key: &'static str, hashes: &[PageHash]) -> File {
        File {
            key,
            slots: portraits(hashes),
            entries: u32::try_from(hashes.len()).expect("a fixture's page count fits u32"),
        }
    }

    fn side(&self) -> Side<'_> {
        Side {
            key: self.key,
            hashes: &self.slots.hashes,
            table: &self.slots.table,
            entries: self.entries,
        }
    }

    /// The C `score` gives this file against `other`.
    fn c_against(&self, other: &File) -> f64 {
        score((self.key, &self.slots), (other.key, &other.slots)).c
    }
}

fn stretch(volume: f64, partner: &str, c: f64, first: u32, last: u32) -> Stretch {
    Stretch {
        volume,
        partner: partner.to_owned(),
        c,
        first,
        last,
    }
}

/// A pack of volumes 1 to 3, ten pages of each; each volume has four
/// candidates holding 4, 3, 2 and 1 of its pages unchanged, so they take that
/// many of the pack's votes. Kept: the three best of each volume, nine in
/// all, where three in all would keep only the 4-vote file of each volume.
#[test]
fn a_pack_keeps_three_leaders_for_each_volume_of_its_range() {
    let volumes = [hashes(1, 10), hashes(2, 10), hashes(3, 10)];
    let mut entries = vec![ranged(1.0, 3.0, "pack", &volumes.concat())];
    for (number, pages) in (1u32..).zip(&volumes) {
        let shares = [&pages[..4], &pages[4..7], &pages[7..9], &pages[9..]];
        for (k, share) in shares.into_iter().enumerate() {
            entries.push(numbered(
                f64::from(number),
                &format!("v{number}-{k}"),
                share,
            ));
        }
    }
    let at = |number: usize, k: usize| 1 + (number - 1) * 4 + k;

    let kept = pack_leaders(&entries, 0);

    // By votes, then by key: each volume's 4-vote file, then its 3s, its 2s.
    let expected: Vec<usize> = (0..3)
        .flat_map(|k| (1..=3).map(move |number| at(number, k)))
        .collect();
    assert_eq!(kept, expected);
}

/// Pack 1 to 3 of series 1. Files numbered 4 to 8 take 4, 3, 2, 2 and 1 of
/// its votes, the second 2-vote file in the pack's series though its key is
/// later; volume 2 takes 1. Kept: the three best outside the range, the
/// series breaking the tie, beside volume 2's file, all in rank order.
#[test]
fn a_pack_offers_the_best_three_outside_its_range_too() {
    let pages = hashes(4, 13);
    let series = |e: Entry| Entry {
        series: Some(1),
        ..e
    };
    let entries = vec![
        series(ranged(1.0, 3.0, "pack", &pages)),
        numbered(4.0, "a4", &pages[..4]),
        numbered(5.0, "b5", &pages[4..7]),
        numbered(6.0, "c6", &pages[7..9]),
        series(numbered(7.0, "d7", &pages[9..11])),
        numbered(8.0, "e8", &pages[11..12]),
        numbered(2.0, "f2", &pages[12..]),
    ];

    assert_eq!(pack_leaders(&entries, 0), [1, 2, 4, 6]);
}

/// Each file but `voted` holds three of the pack's pages unchanged, where
/// `voted` holds every one 4 bits off, so each would take three votes from
/// it if offered: another pack, a volume of another library, a file with no
/// volume. `unvoted` holds pages of its own and takes none. A single volume
/// is no pack and is offered nothing.
#[test]
fn a_pack_is_offered_no_pack_no_unvoted_file_and_nothing_outside_its_libraries() {
    let pages = hashes(5, 12);
    let near: Vec<PageHash> = pages.iter().map(|&h| flipped(h, 4)).collect();
    let entries = vec![
        ranged(1.0, 3.0, "pack", &pages),
        ranged(1.0, 3.0, "another pack", &pages[..3]),
        Entry {
            libraries: BTreeSet::from([2]),
            ..numbered(2.0, "elsewhere", &pages[3..6])
        },
        entry("no volume", &pages[6..9]),
        numbered(3.0, "unvoted", &hashes(6, 12)),
        numbered(1.0, "voted", &near),
    ];

    assert_eq!(pack_leaders(&entries, 0), [5]);
    assert_eq!(pack_leaders(&entries, 5), Vec::<usize>::new());
}

/// Five pages of the pack's own, then v1's 100, then v2's 100: v2 aligns
/// over the pack's pages 105 to 204, with the C `score` gives it there.
#[test]
fn a_volume_inside_a_pack_gives_its_stretch_in_pack_pages() {
    let v2 = hashes(8, 100);
    let pack = File::portraits("pack", &[hashes(7, 5), hashes(9, 100), v2.clone()].concat());
    let volume = File::portraits("v2", &v2);

    let found = stretches(2.0, volume.side(), pack.side());

    assert_eq!(
        found,
        [stretch(2.0, "v2", volume.c_against(&pack), 105, 204)]
    );
    assert!(found[0].c >= PACK_BAR);
}

/// Separated copies: v8, 30 pages of the pack's own, v8 again. The first
/// look's long runs fall in both copies; each copy's window scores C 1, the
/// first is taken, and the re-look after it finds the second.
#[test]
fn a_volume_printed_twice_gives_two_stretches() {
    let v8 = hashes(10, 40);
    let pack = File::portraits("pack", &[v8.clone(), hashes(11, 30), v8.clone()].concat());
    let volume = File::portraits("v8", &v8);

    let found = stretches(8.0, volume.side(), pack.side());

    assert_eq!(
        found.iter().map(|s| (s.first, s.last)).collect::<Vec<_>>(),
        [(0, 39), (70, 109)]
    );
    assert!(found.iter().all(|s| s.c >= PACK_BAR), "{found:?}");
}

/// Back-to-back copies: v8, then v8 again at once.
#[test]
fn back_to_back_copies_give_two_stretches() {
    let v8 = hashes(30, 40);
    let pack = File::portraits("pack", &[v8.clone(), v8.clone()].concat());
    let volume = File::portraits("v8", &v8);

    let found = stretches(8.0, volume.side(), pack.side());

    assert_eq!(
        found.iter().map(|s| (s.first, s.last)).collect::<Vec<_>>(),
        [(0, 39), (40, 79)]
    );
    assert!(found.iter().all(|s| s.c >= PACK_BAR), "{found:?}");
}

/// A `v07-08` pack holding v8 twice, the copies ten pages apart: its
/// candidates' stretches cut it into v7, then a piece for each copy of v8,
/// the ten pages going with the first. The first look pairs v8's first two
/// pages with the first copy and the rest with the second, so the second
/// copy opens on its cover only if a run too short for C places a copy.
#[test]
fn a_pack_holding_a_volume_twice_cuts_a_piece_for_each_copy() {
    let (v7, v8) = (hashes(31, 40), hashes(32, 40));
    let pack = File::portraits(
        "pack",
        &[v7.clone(), v8.clone(), hashes(33, 10), v8.clone()].concat(),
    );
    let (seven, eight) = (File::portraits("v7", &v7), File::portraits("v8", &v8));

    let found: Vec<Stretch> = [
        stretches(7.0, seven.side(), pack.side()),
        stretches(8.0, eight.side(), pack.side()),
    ]
    .concat();

    let Cut::Pieces(pieces) = cut((7.0, 8.0), pack.entries, &found) else {
        panic!("the pack is cut: {found:?}");
    };
    assert_eq!(
        (pieces.iter())
            .map(|piece| (piece.volume, piece.first, piece.pages))
            .collect::<Vec<_>>(),
        [(7.0, 0, 40), (8.0, 40, 50), (8.0, 90, 40)]
    );
}

/// Five pages of the pack's own, v3 whole, six more of its own, then v3's
/// last 20 pages again. The first look's long runs fall in both prints
/// (slots 5 to 70); the whole copy's window scores above the tail's, and the
/// 26 pages after it are fewer than v3's 40, so they are not looked at
/// again, though v3's tail would clear the bar there with the 26 pages
/// scored first.
#[test]
fn a_volumes_unaligned_tail_is_no_second_stretch() {
    let v3 = hashes(12, 40);
    let pack = File::portraits(
        "pack",
        &[hashes(13, 5), v3.clone(), hashes(14, 6), v3[20..].to_vec()].concat(),
    );
    let volume = File::portraits("v3", &v3);

    let found = stretches(3.0, volume.side(), pack.side());

    assert_eq!(found, [stretch(3.0, "v3", 1.0, 5, 44)]);
}

/// v's pages 8 to 38 at the pack's 68 to 98 and its last after one page of the
/// pack's own, its pages 0 to 3 at the pack's opening, and its pages 4, 5 and
/// 6 alone between, 15 slots further on each time: implied starts 0, 15, 30,
/// 45, 60 and 61. Each lies under half of v's 40 slots after the one before,
/// but the copy's two lie past it from the first, so v's own pages are scored
/// without the four at the opening, whose span would put C below the bar.
#[test]
fn stray_pages_before_a_volume_do_not_join_its_copy() {
    let v = hashes(34, 40);
    let own = hashes(35, 62);
    let pack = File::portraits(
        "pack",
        &[
            &v[..4],
            &own[..15],
            &v[4..5],
            &own[15..30],
            &v[5..6],
            &own[30..45],
            &v[6..7],
            &own[45..61],
            &v[8..39],
            &own[61..],
            &v[39..],
        ]
        .concat(),
    );
    let volume = File::portraits("v", &v);
    assert!(volume.c_against(&pack) < PACK_BAR, "the whole look fails");

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(found, [stretch(1.0, "v", 0.775, 68, 98)]);
}

/// `n` pages fixed by `seed`, their bits set or clear four at a time, so that
/// unlike pages differ by more or less as printed ones do. Over [`hashes`]
/// `solve` pairs nothing of a volume the pack holds under half of.
fn coarse(seed: u64, n: usize) -> Vec<PageHash> {
    (hashes(seed, n).iter())
        .map(|page| PageHash(page.0.map(|word| (word & 0x1111_1111_1111_1111) * 0xf)))
        .collect()
}

/// v1 and v2 of 120 pages each, and another printing of a pack: v1, 120 pages
/// of the pack's own with v2's first page alone among them, then the `part`
/// pages of v2 after its first, where the pack ends.
fn ending_in_part_of_a_volume(seed: u64, part: usize) -> (File, File, File) {
    let (v1, v2) = (coarse(100 + seed, 120), coarse(200 + seed, 120));
    let mut own = coarse(300 + seed, 120);
    own[30] = v2[0];
    let pack = reprinted(400 + seed, &[&v1[..], &own, &v2[1..=part]].concat());
    (
        File::portraits("v1", &v1),
        File::portraits("v2", &v2),
        File::portraits("pack", &pack),
    )
}

/// The pack holds 49 of v2's 120 pages. The copy its last 48 imply runs past
/// the pack's end, and the 49 slots left of its window are nearly all v2's, so
/// scored against them v2 would be held whole and cut from page 240 on, with
/// the 120 pages of no volume before it in v1's piece.
#[test]
fn part_of_a_volume_at_the_packs_end_cuts_no_piece() {
    for seed in 0..4 {
        let (v1, v2, pack) = ending_in_part_of_a_volume(seed, 48);
        let whole_look = v2.c_against(&pack);
        assert!(whole_look < PACK_BAR, "the whole look fails: {whole_look}");

        let found = [
            stretches(1.0, v1.side(), pack.side()),
            stretches(2.0, v2.side(), pack.side()),
        ]
        .concat();

        assert_eq!(
            cut((1.0, 2.0), pack.entries, &found),
            Cut::Whole(Whole::NoStretch {
                volume: 2.0,
                best_c: Some(whole_look)
            }),
            "seed {seed}"
        );
    }
}

/// A window of 60 of v2's 120 slots is scored, one of 59 is not.
#[test]
fn a_window_of_half_the_volume_is_the_shortest_scored() {
    let (_, v2, half) = ending_in_part_of_a_volume(0, 59);
    assert_eq!(spans(&stretches(2.0, v2.side(), half.side())), [(240, 298)]);

    let (_, v2, less) = ending_in_part_of_a_volume(0, 58);
    let found = stretches(2.0, v2.side(), less.side());
    assert!(found.iter().all(|s| s.c < PACK_BAR), "{found:?}");
}

/// v's pages 0 to 19 and 20 to 39 with ten of the pack's own between, and its
/// last page alone further on. The first two runs are one copy, whose window
/// ends a volume after the later run's implied start, so it holds both.
#[test]
fn a_copys_window_reaches_a_volume_past_its_last_run() {
    let v = hashes(52, 41);
    let (inside, after) = (hashes(53, 10), hashes(54, 25));
    let pack = File::portraits(
        "pack",
        &[&v[..20], &inside, &v[20..40], &after, &v[40..]].concat(),
    );
    let volume = File::portraits("v", &v);

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(spans(&found), [(0, 49)]);
}

/// v's first 24 pages, twelve of the pack's own, then v's last 24, so the
/// second part's implied start lies exactly half of v's 40 slots on and opens
/// a copy of its own. As one copy the two would give a stretch over all 60
/// pages. Either part scores 24/40, the first is taken, and the 36 pages left
/// are fewer than v's.
#[test]
fn a_run_half_a_volume_on_opens_another_copy() {
    let v = hashes(47, 40);
    let pack = File::portraits("pack", &[&v[..24], &hashes(48, 12), &v[16..]].concat());
    let volume = File::portraits("v", &v);

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(found, [stretch(1.0, "v", 0.6, 0, 23)]);
}

/// v's first 22 pages, 16 of the pack's own, then v's last 22: the two copies
/// score the same, and the 38 pages beside either are fewer than v's 40, so
/// only the one taken gives a stretch.
#[test]
fn of_two_copies_scoring_the_same_the_earlier_is_taken() {
    let v = hashes(49, 40);
    let pack = File::portraits("pack", &[&v[..22], &hashes(50, 16), &v[18..]].concat());
    let volume = File::portraits("v", &v);

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(found, [stretch(1.0, "v", 0.55, 0, 21)]);
}

/// A pack of three pages cannot hold a run long enough to count towards C, so
/// it is not scored at all; one of four can.
#[test]
fn a_pack_shorter_than_a_long_run_gives_no_stretch() {
    let v = hashes(51, 4);
    let volume = File::portraits("v", &v);
    let (short, long) = (
        File::portraits("pack", &v[..3]),
        File::portraits("pack", &v),
    );

    assert_eq!(stretches(1.0, volume.side(), short.side()), []);
    assert_eq!(
        stretches(1.0, volume.side(), long.side()),
        [stretch(1.0, "v", 1.0, 0, 3)]
    );
}

/// Each 40 slots of the pack hold a page a little like each of v's 40, 96 bits
/// off: eight of them, a different eight each time, where v holds them, and
/// the rest in v's order backwards. The look pairs each eight, so its runs
/// scatter over the pack: the copies with the most pairs tie at a fifth of
/// them, under the share a copy needs without the most, and it stands as a
/// whole. Against one window alone v pairs well enough to clear the bar,
/// since `solve` would rather pair two unlike pages than leave both out.
#[test]
fn scattered_pages_make_no_copy() {
    let v = hashes(37, 40);
    let like: Vec<PageHash> = (v.iter())
        .map(|h| PageHash(h.0.map(|word| word ^ 0xff_ffff)))
        .collect();
    let windows: Vec<Vec<PageHash>> = (0..5)
        .map(|k| {
            let kept = 8 * k..8 * (k + 1);
            let mut rest = (0..40).rev().filter(|at| !kept.contains(at));
            (0..40)
                .map(|at| {
                    if kept.contains(&at) {
                        at
                    } else {
                        rest.next().expect("32 left")
                    }
                })
                .map(|at| like[at])
                .collect()
        })
        .collect();
    let pack = File::portraits("pack", &windows.concat());
    let volume = File::portraits("v", &v);
    assert!(
        (windows.iter()).any(|w| volume.c_against(&File::portraits("pack", w)) >= PACK_BAR),
        "a window alone clears the bar"
    );

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(found, [stretch(1.0, "v", volume.c_against(&pack), 0, 199)]);
    assert!(found[0].c < PACK_BAR);
}

/// `pages` as another printing scans them: about an eighth of each page's bits
/// flipped, which ones fixed by `seed`.
fn reprinted(seed: u64, pages: &[PageHash]) -> Vec<PageHash> {
    let masks = hashes(seed, 3 * pages.len());
    (pages.iter().zip(masks.as_chunks::<3>().0))
        .map(|(page, mask)| {
            PageHash(std::array::from_fn(|k| {
                page.0[k] ^ (mask[0].0[k] & mask[1].0[k] & mask[2].0[k])
            }))
        })
        .collect()
}

/// The first and last pages of each stretch found, all at the bar.
fn spans(found: &[Stretch]) -> Vec<(u32, u32)> {
    assert!(found.iter().all(|s| s.c >= PACK_BAR), "{found:?}");
    found.iter().map(|s| (s.first, s.last)).collect()
}

/// v printed three times in a row, each printing with noise of its own, so
/// the look can share v's pages out over all three with none holding half:
/// the copy with the most pairs is scored whatever its share, and the looks
/// beside it find the other two.
#[test]
fn a_volume_printed_three_times_gives_three_stretches() {
    for fixture in 0..40u64 {
        let v = hashes(1000 + fixture, 40);
        let printings: Vec<PageHash> = (1..=3)
            .flat_map(|printing| reprinted(2000 * printing + fixture, &v))
            .collect();
        let pack = File::portraits("pack", &printings);
        let volume = File::portraits("v", &v);

        let found = stretches(1.0, volume.side(), pack.side());

        assert_eq!(
            spans(&found),
            [(0, 39), (40, 79), (80, 119)],
            "fixture {fixture}"
        );
    }
}

/// v printed four times, ten of its pages clean in each printing, a different
/// ten each time. The look pairs each ten where they are clean, so the four
/// copies tie at a quarter of the pairs, the least share at which a copy
/// without the most is scored.
#[test]
fn copies_tied_at_a_quarter_of_the_pairs_are_scored() {
    let v = hashes(38, 40);
    let printings: Vec<PageHash> = (0..4)
        .flat_map(|k| {
            let mut printing = reprinted(39 + k, &v);
            let clean = 10 * usize::try_from(k).expect("a small count");
            printing[clean..clean + 10].copy_from_slice(&v[clean..clean + 10]);
            printing
        })
        .collect();
    let pack = File::portraits("pack", &printings);
    let volume = File::portraits("v", &v);

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(spans(&found), [(0, 39), (40, 79), (80, 119), (120, 159)]);
}

/// v whole at the pack's 80 to 119 as a far edition has it, each page 96 bits
/// off, among pages of the pack's own. Four stray blocks of v's pages, 80 bits
/// off, two before it and two after, draw the look away, so v's copy holds
/// nine of the 40 pairs, under a quarter, and the blocks eight or seven each.
#[test]
fn the_copy_with_the_most_pairs_is_scored_whatever_its_share() {
    let v = hashes(45, 40);
    let off = |bits: u32, pages: &[PageHash]| -> Vec<PageHash> {
        let word = (1u64 << (bits / 4)) - 1;
        pages
            .iter()
            .map(|page| PageHash(page.0.map(|w| w ^ word)))
            .collect()
    };
    let mut slots = hashes(46, 200);
    slots[80..120].copy_from_slice(&off(96, &v));
    for (window, block) in [(0, 0..8), (40, 8..15), (120, 24..32), (160, 32..40)] {
        slots[window + block.start..window + block.end].copy_from_slice(&off(80, &v[block]));
    }
    let pack = File::portraits("pack", &slots);
    let volume = File::portraits("v", &v);
    assert!(volume.c_against(&pack) < PACK_BAR, "the whole look fails");

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(spans(&found), [(80, 119)]);
}

/// v whole, its last 24 pages noisy, then those 24 again, clean. The look
/// pairs them where they are clean, so the reprinted part holds more pairs
/// than the whole copy and would clear the bar alone; the whole copy is
/// scored too and scores above it.
#[test]
fn a_reprinted_part_holding_the_most_pairs_is_no_stretch() {
    let v = hashes(43, 40);
    let pack = File::portraits(
        "pack",
        &[&v[..16], &reprinted(44, &v[16..]), &v[16..]].concat(),
    );
    let volume = File::portraits("v", &v);
    let part = File::portraits("pack", &v[16..]);
    assert!(
        volume.c_against(&part) >= PACK_BAR,
        "the part clears it alone"
    );

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(spans(&found), [(0, 39)]);
}

/// v8, then 40 pages more: v8 from its fifth page, then four of the pack's
/// own. The re-look after the first copy scores 40 slots against v8's 40,
/// and the pack's key, the smaller, puts the pack's slots first, so its runs
/// read the pack on side a: its pages 0 to 35 are the second copy's, 40 to
/// 75 of the pack, where v8's side is 4 to 39.
#[test]
fn a_second_copy_as_long_as_its_volume_is_found_with_the_pack_first() {
    let v8 = hashes(15, 40);
    let pack = File::portraits(
        "a-pack",
        &[v8.clone(), v8[4..].to_vec(), hashes(16, 4)].concat(),
    );
    let volume = File::portraits("b-v8", &v8);

    let found = stretches(8.0, volume.side(), pack.side());

    assert_eq!(
        found.iter().map(|s| (s.first, s.last)).collect::<Vec<_>>(),
        [(0, 39), (40, 75)]
    );
    assert!(found.iter().all(|s| s.c >= PACK_BAR), "{found:?}");
}

/// v's last page is a strip of three entries joined into one page, its
/// first entry 24, so the stretch ends on entry 26.
#[test]
fn a_stretch_ending_on_a_joined_page_ends_on_its_last_entry() {
    let v = hashes(17, 20);
    let noise = hashes(18, 10);
    let mut prints: Vec<PagePrint> = (noise[..5].iter().chain(&v).chain(&noise[5..]))
        .copied()
        .map(portrait)
        .collect();
    prints[24].entries = 3;
    let pack = File::of("pack", &prints);
    let volume = File::portraits("v", &v);

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(
        found.iter().map(|s| (s.first, s.last)).collect::<Vec<_>>(),
        [(5, 26)]
    );
}

/// The pack's third page is a spread whose halves are its slots 2 and 3, and
/// the volume opens on the second: the stretch opens on the spread's entry,
/// 2, and ends on entry 22, slot 23.
#[test]
fn a_stretch_opening_on_a_spread_half_opens_at_the_spreads_entry() {
    let v = hashes(19, 20);
    let noise = hashes(20, 7);
    let (whole, right, left) = (noise[2], noise[3], noise[4]);
    let spread = PagePrint {
        width: 2400,
        height: 1700,
        hash: whole,
        halves: Some((left, right)),
        entries: 1,
    };
    let prints: Vec<PagePrint> = [portrait(noise[0]), portrait(noise[1]), spread]
        .into_iter()
        .chain(v.iter().copied().map(portrait))
        .chain(noise[5..].iter().copied().map(portrait))
        .collect();
    let pack = File::of("pack", &prints);
    assert_eq!(
        pack.slots.hashes[2..4],
        [right, left],
        "the fixture: a split spread"
    );
    let volume = File::portraits("v", &[vec![left], v].concat());

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(
        found.iter().map(|s| (s.first, s.last)).collect::<Vec<_>>(),
        [(2, 22)]
    );
}

/// The pack holds 30 of the volume's 40 pages after three of its own, so
/// `score` puts the pack first: the stretch is the pack's pages 3 to 32,
/// not the volume's 5 to 34.
#[test]
fn a_pack_shorter_than_its_volume_reads_the_stretch_on_the_packs_side() {
    let shared = hashes(21, 30);
    let own = hashes(22, 10);
    let volume = File::portraits("v", &[&own[..5], &shared[..], &own[5..]].concat());
    let pack = File::portraits("pack", &[hashes(23, 3), shared].concat());

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(found, [stretch(1.0, "v", volume.c_against(&pack), 3, 32)]);
    assert!(found[0].c >= PACK_BAR);
}

#[test]
fn the_slots_beside_a_span_are_the_rest_of_its_segment() {
    assert_eq!(beside(&(10..50), 20, 29), [10..20, 30..50]);
    assert_eq!(
        beside(&(10..50), 10, 49),
        [10..10, 50..50],
        "a span over the whole segment leaves nothing"
    );
}

/// Slots 0 to 9 read against the segment 10 to 49 would leave all of it to
/// look at again, for ever.
#[test]
fn a_span_reaching_out_of_its_segment_stops_the_search() {
    for (start, end) in [(0, 9), (9, 29), (20, 50)] {
        let refused = std::panic::catch_unwind(|| beside(&(10..50), start, end));
        assert!(refused.is_err(), "{start} to {end} of 10..50: {refused:?}");
    }
}

/// 24 of the volume's 40 pages inside the pack, in two runs of 12 ten pages
/// apart: C is 24/40 of the volume times 24/34 of the span, below the bar,
/// so the stretch is given with its C and nothing is looked at again. (With
/// fewer than half its pages paired the solver pairs none, so a C below the
/// bar from long runs needs them spread.) A volume sharing no page gives one
/// stretch of C 0 at pages 0 to 0.
#[test]
fn a_candidate_below_the_bar_gives_one_stretch_carrying_its_c() {
    let v = hashes(24, 40);
    let pack = File::portraits(
        "pack",
        &[
            hashes(25, 5),
            v[..12].to_vec(),
            hashes(26, 10),
            v[12..24].to_vec(),
            hashes(29, 20),
        ]
        .concat(),
    );
    let volume = File::portraits("v", &v);

    let found = stretches(1.0, volume.side(), pack.side());

    assert_eq!(found, [stretch(1.0, "v", volume.c_against(&pack), 5, 38)]);
    assert!(found[0].c < PACK_BAR);

    let stranger = File::portraits("stranger", &hashes(27, 40));
    assert_eq!(
        stretches(1.0, stranger.side(), pack.side()),
        [stretch(1.0, "stranger", 0.0, 0, 0)]
    );
}

/// A participant reads as the pass reads it: its digest, slots, libraries,
/// series and range into its entry, its pages' first entries into its table,
/// with the joined second page spanning two, and four entries. One whose
/// blob ends inside a record is left out.
#[test]
fn listed_reads_a_participant_as_the_volume_pass_does() {
    let h = hashes(28, 3);
    let prints = [
        Some(portrait(h[0])),
        Some(PagePrint {
            entries: 2,
            ..portrait(h[1])
        }),
        Some(portrait(h[2])),
    ];
    let good = Participant {
        sha256: "good".to_owned(),
        prints: fingerprint::encode(&prints),
        work_id: 1,
        set_key: "set".to_owned(),
        series_id: Some(7),
        volume: 2.0,
        volume_end: Some(4.0),
        reading: Direction::LeftToRight,
        libraries: BTreeSet::from([1, 2]),
    };
    let mut cut_short = fingerprint::encode(&prints[..1]);
    cut_short.truncate(10);
    let refused = Participant {
        sha256: "refused".to_owned(),
        prints: cut_short,
        ..good.clone()
    };

    let listing = listed(vec![refused, good.clone()]);

    let whole = |page| Slot { page, half: None };
    let expected = Listing {
        entries: vec![Entry {
            key: "good".to_owned(),
            slots: h.clone(),
            libraries: BTreeSet::from([1, 2]),
            series: Some(7),
            volume: Some(2.0),
            volume_end: Some(4.0),
        }],
        tables: vec![vec![whole(0), whole(1), whole(3)]],
        pages: vec![4],
    };
    assert_eq!(listing, expected);
    let (entry, table, pages) = match_pass::entry_of(good).expect("the pass reads it");
    assert_eq!(
        (&listing.entries[0], &listing.tables[0], listing.pages[0]),
        (&entry, &table, pages)
    );
}
