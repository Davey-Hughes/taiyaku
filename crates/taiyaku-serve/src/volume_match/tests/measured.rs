//! The bars were measured with one scorer, and hold only for a scorer that gives
//! what it gives: its figures for a table of pairs, the bits in which two hashes
//! differ, and how many set bits let a hash say anything.

use taiyaku_core::{Direction, Half, PageHash, Slot};

use super::super::{LONG_RUN, hamming, informative, score, slots};
use super::{half, hashes, portrait, whole, with_ones};
use crate::fingerprint::PagePrint;

/// One side of a pair: its key and its pages as the pass prints them.
type Side = (String, Vec<PagePrint>);

/// Runs as A's first and last slot, and B's where the run is paired.
type Runs = &'static [((u32, u32), Option<(u32, u32)>)];

/// What the measured scorer gives for a pair.
struct Figures {
    /// "{x} against {y}"
    pair: &'static str,
    swapped: bool,
    a_slots: u32,
    b_slots: u32,
    long_paired: u32,
    span_b: u32,
    /// V, C and the floor by their bits.
    v: u64,
    c: u64,
    floor: Option<u32>,
    runs: Runs,
}

/// The scorer the bars were measured with gives these figures for [`pairs`],
/// and the bars hold only for a scorer that does: a figure that moves needs a
/// new measurement, not a new row.
const FIGURES: &[Figures] = &[
    Figures {
        pair: "mixed against read",
        swapped: false,
        a_slots: 6,
        b_slots: 6,
        long_paired: 6,
        span_b: 6,
        v: 0x3ff0_0000_0000_0000,
        c: 0x3ff0_0000_0000_0000,
        floor: Some(0x3f3f_8000),
        runs: &[((0, 5), Some((0, 5)))],
    },
    Figures {
        pair: "mixed against read",
        swapped: false,
        a_slots: 6,
        b_slots: 6,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: Some(0x3f3f_8000),
        runs: &[
            ((0, 0), Some((0, 0))),
            ((1, 1), Some((2, 2))),
            ((2, 2), None),
            ((3, 5), Some((3, 5))),
        ],
    },
    Figures {
        pair: "gap chapter against gap volume",
        swapped: false,
        a_slots: 16,
        b_slots: 32,
        long_paired: 16,
        span_b: 22,
        v: 0x3fe0_0000_0000_0000,
        c: 0x3fe7_45d1_745d_1746,
        floor: Some(0x3f40_8000),
        runs: &[((0, 7), Some((5, 12))), ((8, 15), Some((19, 26)))],
    },
    Figures {
        pair: "short-run chapter against short-run volume",
        swapped: false,
        a_slots: 17,
        b_slots: 30,
        long_paired: 12,
        span_b: 16,
        v: 0x3fd9_9999_9999_999a,
        c: 0x3fe0_f0f0_f0f0_f0f1,
        floor: Some(0x3f40_8000),
        runs: &[
            ((0, 2), Some((2, 4))),
            ((3, 4), None),
            ((5, 10), Some((11, 16))),
            ((11, 16), Some((21, 26))),
        ],
    },
    Figures {
        pair: "a against b",
        swapped: true,
        a_slots: 10,
        b_slots: 14,
        long_paired: 4,
        span_b: 4,
        v: 0x3fd2_4924_9249_2492,
        c: 0x3fd9_9999_9999_999a,
        floor: Some(0x3f41_0000),
        runs: &[
            ((0, 0), None),
            ((1, 3), Some((2, 4))),
            ((4, 4), None),
            ((5, 8), Some((7, 10))),
            ((9, 9), None),
        ],
    },
    Figures {
        pair: "a against b",
        swapped: false,
        a_slots: 6,
        b_slots: 6,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 5), None)],
    },
    Figures {
        pair: "b against a",
        swapped: true,
        a_slots: 6,
        b_slots: 6,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 5), None)],
    },
    Figures {
        pair: "a against b",
        swapped: false,
        a_slots: 6,
        b_slots: 6,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 5), None)],
    },
    Figures {
        pair: "00-x against 00-y",
        swapped: false,
        a_slots: 24,
        b_slots: 24,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 23), None)],
    },
    Figures {
        pair: "00-y against 00-x",
        swapped: true,
        a_slots: 24,
        b_slots: 24,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 23), None)],
    },
    Figures {
        pair: "01-x against 01-y",
        swapped: false,
        a_slots: 23,
        b_slots: 40,
        long_paired: 13,
        span_b: 14,
        v: 0x3fd4_cccc_cccc_cccd,
        c: 0x3fe0_cb87_27c0_65c3,
        floor: Some(0x3f40_8000),
        runs: &[
            ((0, 0), Some((13, 13))),
            ((1, 1), None),
            ((2, 3), Some((16, 17))),
            ((4, 5), None),
            ((6, 6), Some((20, 20))),
            ((7, 8), Some((22, 23))),
            ((9, 9), None),
            ((10, 16), Some((25, 31))),
            ((17, 22), Some((33, 38))),
        ],
    },
    Figures {
        pair: "02-x against 02-y",
        swapped: false,
        a_slots: 32,
        b_slots: 47,
        long_paired: 6,
        span_b: 6,
        v: 0x3fc0_5726_20ae_4c41,
        c: 0x3fc8_0000_0000_0000,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 2), None),
            ((3, 3), Some((2, 2))),
            ((4, 4), None),
            ((5, 5), Some((4, 4))),
            ((6, 6), None),
            ((7, 9), Some((6, 8))),
            ((10, 10), None),
            ((11, 12), Some((9, 10))),
            ((13, 14), None),
            ((15, 16), Some((13, 14))),
            ((17, 17), None),
            ((18, 20), Some((15, 17))),
            ((21, 21), None),
            ((22, 24), Some((19, 21))),
            ((25, 25), None),
            ((26, 31), Some((23, 28))),
        ],
    },
    Figures {
        pair: "03-x against 03-y",
        swapped: true,
        a_slots: 24,
        b_slots: 28,
        long_paired: 7,
        span_b: 7,
        v: 0x3fd0_0000_0000_0000,
        c: 0x3fd2_aaaa_aaaa_aaab,
        floor: Some(0x3f3e_0000),
        runs: &[
            ((0, 1), Some((7, 8))),
            ((2, 2), None),
            ((3, 9), Some((9, 15))),
            ((10, 12), Some((17, 19))),
            ((13, 14), None),
            ((15, 15), Some((21, 21))),
            ((16, 18), None),
            ((19, 21), Some((25, 27))),
            ((22, 23), None),
        ],
    },
    Figures {
        pair: "04-x against 04-y",
        swapped: true,
        a_slots: 36,
        b_slots: 37,
        long_paired: 16,
        span_b: 29,
        v: 0x3fdb_acf9_14c1_bad0,
        c: 0x3fcf_6310_aca0_dbb5,
        floor: Some(0x3f3e_0000),
        runs: &[
            ((0, 0), None),
            ((1, 1), Some((5, 5))),
            ((2, 2), None),
            ((3, 7), Some((6, 10))),
            ((8, 8), None),
            ((9, 9), Some((13, 13))),
            ((10, 10), None),
            ((11, 14), Some((15, 18))),
            ((15, 15), None),
            ((16, 18), Some((20, 22))),
            ((19, 19), None),
            ((20, 20), Some((24, 24))),
            ((21, 21), None),
            ((22, 22), Some((26, 26))),
            ((23, 23), None),
            ((24, 30), Some((28, 34))),
            ((31, 35), None),
        ],
    },
    Figures {
        pair: "05-x against 05-y",
        swapped: false,
        a_slots: 32,
        b_slots: 32,
        long_paired: 15,
        span_b: 20,
        v: 0x3fde_0000_0000_0000,
        c: 0x3fd6_8000_0000_0000,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 0), Some((0, 0))),
            ((1, 1), None),
            ((2, 3), Some((3, 4))),
            ((4, 4), None),
            ((5, 5), Some((5, 5))),
            ((6, 7), Some((7, 8))),
            ((8, 8), None),
            ((9, 9), Some((10, 10))),
            ((10, 10), None),
            ((11, 17), Some((12, 18))),
            ((18, 19), None),
            ((20, 21), Some((21, 22))),
            ((22, 29), Some((24, 31))),
            ((30, 31), None),
        ],
    },
    Figures {
        pair: "05-y against 05-x",
        swapped: true,
        a_slots: 32,
        b_slots: 32,
        long_paired: 15,
        span_b: 19,
        v: 0x3fde_0000_0000_0000,
        c: 0x3fd7_af28_6bca_1af3,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 0), Some((0, 0))),
            ((1, 2), None),
            ((3, 4), Some((2, 3))),
            ((5, 5), Some((5, 5))),
            ((6, 6), None),
            ((7, 8), Some((6, 7))),
            ((9, 9), None),
            ((10, 10), Some((9, 9))),
            ((11, 11), None),
            ((12, 18), Some((11, 17))),
            ((19, 20), None),
            ((21, 22), Some((20, 21))),
            ((23, 23), None),
            ((24, 31), Some((22, 29))),
        ],
    },
    Figures {
        pair: "06-x against 06-y",
        swapped: true,
        a_slots: 38,
        b_slots: 42,
        long_paired: 15,
        span_b: 34,
        v: 0x3fd6_db6d_b6db_6db7,
        c: 0x3fc6_4a80_6572_ec2f,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 0), Some((0, 0))),
            ((1, 2), None),
            ((3, 8), Some((3, 8))),
            ((9, 9), None),
            ((10, 11), Some((10, 11))),
            ((12, 12), None),
            ((13, 17), Some((13, 17))),
            ((18, 18), None),
            ((19, 19), Some((19, 19))),
            ((20, 20), None),
            ((21, 23), Some((22, 24))),
            ((24, 24), Some((26, 26))),
            ((25, 25), None),
            ((26, 27), Some((28, 29))),
            ((28, 28), None),
            ((29, 32), Some((33, 36))),
            ((33, 34), None),
            ((35, 36), Some((38, 39))),
            ((37, 37), Some((41, 41))),
        ],
    },
    Figures {
        pair: "07-x against 07-y",
        swapped: true,
        a_slots: 21,
        b_slots: 43,
        long_paired: 5,
        span_b: 5,
        v: 0x3fbd_c477_11dc_4771,
        c: 0x3fce_79e7_9e79_e79e,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 1), None),
            ((2, 3), Some((8, 9))),
            ((4, 5), Some((11, 12))),
            ((6, 10), Some((14, 18))),
            ((11, 12), Some((20, 21))),
            ((13, 14), Some((23, 24))),
            ((15, 17), Some((27, 29))),
            ((18, 20), Some((31, 33))),
        ],
    },
    Figures {
        pair: "08-x against 08-y",
        swapped: true,
        a_slots: 10,
        b_slots: 45,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: Some(0x3f40_8000),
        runs: &[
            ((0, 0), Some((3, 3))),
            ((1, 3), None),
            ((4, 6), Some((7, 9))),
            ((7, 7), None),
            ((8, 9), Some((11, 12))),
        ],
    },
    Figures {
        pair: "09-x against 09-y",
        swapped: false,
        a_slots: 31,
        b_slots: 42,
        long_paired: 10,
        span_b: 11,
        v: 0x3fce_79e7_9e79_e79e,
        c: 0x3fd2_c4b1_2c4b_12c4,
        floor: Some(0x3f40_8000),
        runs: &[
            ((0, 2), None),
            ((3, 8), Some((1, 6))),
            ((9, 9), None),
            ((10, 13), Some((8, 11))),
            ((14, 14), None),
            ((15, 17), Some((14, 16))),
            ((18, 19), None),
            ((20, 22), Some((19, 21))),
            ((23, 23), None),
            ((24, 26), Some((23, 25))),
            ((27, 27), None),
            ((28, 30), Some((27, 29))),
        ],
    },
    Figures {
        pair: "10-x against 10-y",
        swapped: false,
        a_slots: 16,
        b_slots: 16,
        long_paired: 11,
        span_b: 11,
        v: 0x3fe6_0000_0000_0000,
        c: 0x3fe6_0000_0000_0000,
        floor: Some(0x3f0d_0000),
        runs: &[
            ((0, 2), None),
            ((3, 9), Some((0, 6))),
            ((10, 11), None),
            ((12, 15), Some((7, 10))),
        ],
    },
    Figures {
        pair: "10-y against 10-x",
        swapped: true,
        a_slots: 16,
        b_slots: 16,
        long_paired: 11,
        span_b: 13,
        v: 0x3fe6_0000_0000_0000,
        c: 0x3fe2_9d89_d89d_89d9,
        floor: Some(0x3f0d_0000),
        runs: &[
            ((0, 6), Some((3, 9))),
            ((7, 10), Some((12, 15))),
            ((11, 15), None),
        ],
    },
    Figures {
        pair: "11-x against 11-y",
        swapped: true,
        a_slots: 13,
        b_slots: 34,
        long_paired: 5,
        span_b: 5,
        v: 0x3fc2_d2d2_d2d2_d2d3,
        c: 0x3fd8_9d89_d89d_89d9,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 0), Some((0, 0))),
            ((1, 1), None),
            ((2, 3), Some((1, 2))),
            ((4, 4), None),
            ((5, 9), Some((3, 7))),
            ((10, 10), None),
            ((11, 12), Some((9, 10))),
        ],
    },
    Figures {
        pair: "12-x against 12-y",
        swapped: false,
        a_slots: 21,
        b_slots: 42,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 20), None)],
    },
    Figures {
        pair: "13-x against 13-y",
        swapped: false,
        a_slots: 43,
        b_slots: 45,
        long_paired: 14,
        span_b: 29,
        v: 0x3fd3_e93e_93e9_3e94,
        c: 0x3fc4_1e62_2141_e623,
        floor: Some(0x3f3e_0000),
        runs: &[
            ((0, 3), None),
            ((4, 4), Some((0, 0))),
            ((5, 5), None),
            ((6, 9), Some((1, 4))),
            ((10, 13), Some((6, 9))),
            ((14, 14), None),
            ((15, 15), Some((11, 11))),
            ((16, 16), None),
            ((17, 18), Some((13, 14))),
            ((19, 19), None),
            ((20, 20), Some((16, 16))),
            ((21, 21), None),
            ((22, 24), Some((17, 19))),
            ((25, 25), None),
            ((26, 27), Some((21, 22))),
            ((28, 28), None),
            ((29, 34), Some((24, 29))),
            ((35, 35), None),
            ((36, 36), Some((30, 30))),
            ((37, 37), None),
            ((38, 40), Some((32, 34))),
            ((41, 41), None),
            ((42, 42), Some((35, 35))),
        ],
    },
    Figures {
        pair: "14-x against 14-y",
        swapped: false,
        a_slots: 26,
        b_slots: 35,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: Some(0x3f3e_0000),
        runs: &[
            ((0, 0), Some((1, 1))),
            ((1, 1), None),
            ((2, 2), Some((2, 2))),
            ((3, 4), None),
            ((5, 7), Some((4, 6))),
            ((8, 8), None),
            ((9, 9), Some((8, 8))),
            ((10, 11), None),
            ((12, 14), Some((10, 12))),
            ((15, 15), None),
            ((16, 16), Some((14, 14))),
            ((17, 18), None),
            ((19, 19), Some((15, 15))),
            ((20, 22), None),
            ((23, 25), Some((19, 21))),
        ],
    },
    Figures {
        pair: "15-x against 15-y",
        swapped: false,
        a_slots: 9,
        b_slots: 9,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 8), None)],
    },
    Figures {
        pair: "15-y against 15-x",
        swapped: true,
        a_slots: 9,
        b_slots: 9,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: None,
        runs: &[((0, 8), None)],
    },
    Figures {
        pair: "16-x against 16-y",
        swapped: false,
        a_slots: 31,
        b_slots: 34,
        long_paired: 19,
        span_b: 24,
        v: 0x3fe1_e1e1_e1e1_e1e2,
        c: 0x3fdf_0dc3_70dc_370e,
        floor: Some(0x3f40_8000),
        runs: &[
            ((0, 0), None),
            ((1, 8), Some((1, 8))),
            ((9, 9), None),
            ((10, 16), Some((9, 15))),
            ((17, 17), None),
            ((18, 20), Some((18, 20))),
            ((21, 21), None),
            ((22, 25), Some((21, 24))),
            ((26, 26), None),
            ((27, 27), Some((25, 25))),
            ((28, 28), Some((27, 27))),
            ((29, 30), Some((29, 30))),
        ],
    },
    Figures {
        pair: "17-x against 17-y",
        swapped: false,
        a_slots: 18,
        b_slots: 28,
        long_paired: 5,
        span_b: 5,
        v: 0x3fc6_db6d_b6db_6db7,
        c: 0x3fd1_c71c_71c7_1c72,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 0), Some((0, 0))),
            ((1, 1), None),
            ((2, 3), Some((1, 2))),
            ((4, 4), None),
            ((5, 6), Some((3, 4))),
            ((7, 8), None),
            ((9, 13), Some((6, 10))),
            ((14, 14), None),
            ((15, 16), Some((12, 13))),
            ((17, 17), None),
        ],
    },
    Figures {
        pair: "18-x against 18-y",
        swapped: false,
        a_slots: 40,
        b_slots: 40,
        long_paired: 13,
        span_b: 28,
        v: 0x3fd4_cccc_cccc_cccd,
        c: 0x3fc3_5075_0750_7508,
        floor: Some(0x3f40_0000),
        runs: &[
            ((0, 1), None),
            ((2, 3), Some((0, 1))),
            ((4, 6), None),
            ((7, 7), Some((4, 4))),
            ((8, 8), None),
            ((9, 13), Some((6, 10))),
            ((14, 14), None),
            ((15, 15), Some((12, 12))),
            ((16, 19), None),
            ((20, 20), Some((17, 17))),
            ((21, 21), None),
            ((22, 24), Some((18, 20))),
            ((25, 25), None),
            ((26, 28), Some((22, 24))),
            ((29, 29), None),
            ((30, 37), Some((26, 33))),
            ((38, 38), None),
            ((39, 39), Some((35, 35))),
        ],
    },
    Figures {
        pair: "19-x against 19-y",
        swapped: true,
        a_slots: 17,
        b_slots: 20,
        long_paired: 0,
        span_b: 0,
        v: 0x0000_0000_0000_0000,
        c: 0x0000_0000_0000_0000,
        floor: Some(0x3f3e_8000),
        runs: &[
            ((0, 2), Some((4, 6))),
            ((3, 3), None),
            ((4, 5), Some((7, 8))),
            ((6, 6), None),
            ((7, 9), Some((10, 12))),
            ((10, 10), None),
            ((11, 12), Some((13, 14))),
            ((13, 15), Some((16, 18))),
            ((16, 16), None),
        ],
    },
    Figures {
        pair: "spreads against pages",
        swapped: true,
        a_slots: 15,
        b_slots: 15,
        long_paired: 15,
        span_b: 15,
        v: 0x3ff0_0000_0000_0000,
        c: 0x3ff0_0000_0000_0000,
        floor: Some(0x3f40_0000),
        runs: &[((0, 14), Some((0, 14)))],
    },
];

/// The slots of a side with a page split in two, which the measured scorer
/// gives in reading order; `None` for a side of whole pages.
fn split_slots(key: &str, direction: Direction) -> Option<Vec<Slot>> {
    let (first, second) = match direction {
        Direction::RightToLeft => (Half::Right, Half::Left),
        Direction::LeftToRight => (Half::Left, Half::Right),
    };
    match key {
        "mixed" => Some(vec![
            whole(0),
            half(1, first),
            half(1, second),
            whole(2),
            whole(3),
            whole(4),
        ]),
        "spreads" => Some(vec![
            whole(0),
            half(1, first),
            half(1, second),
            whole(2),
            whole(3),
            whole(4),
            half(5, first),
            half(5, second),
            whole(6),
            whole(7),
            whole(8),
            half(9, first),
            half(9, second),
            whole(10),
            whole(11),
        ]),
        _ => None,
    }
}

/// A fixed-seed xorshift, so every pair is the same on every run.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn hash(&mut self) -> PageHash {
        PageHash([self.next(), self.next(), self.next(), self.next()])
    }
}

fn flip(h: PageHash, bits: &[usize]) -> PageHash {
    let mut words = h.0;
    for &bit in bits {
        words[bit / 64] ^= 1 << (bit % 64);
    }
    PageHash(words)
}

fn landscape(hash: PageHash, halves: Option<(PageHash, PageHash)>) -> PagePrint {
    PagePrint {
        width: 2400,
        height: 1700,
        hash,
        halves,
        entries: 1,
    }
}

fn portrait_side(key: &str, hashes: &[PageHash]) -> Side {
    (
        key.to_owned(),
        hashes.iter().copied().map(portrait).collect(),
    )
}

/// `pool[start..start + len]`, each page kept, dropped, replaced or nudged by
/// `rng`: two such sides over one pool share runs of every length.
fn drawn(pool: &[PageHash], rng: &mut Rng, start: usize, len: usize) -> Vec<PageHash> {
    let mut pages = Vec::new();
    for &page in &pool[start..start + len] {
        match rng.next() % 10 {
            0 => {}
            1 => pages.push(rng.hash()),
            2 => pages.push(flip(page, &[0, 77, 154, 231])),
            _ => pages.push(page),
        }
    }
    pages
}

/// The pair whose short run comes before its long ones in B.
const SHORT_RUN_PAIR: &str = "short-run chapter against short-run volume";

/// A side holding a spread, a wide page without halves and a jacket, read both
/// ways; two chapters inside a volume (one with the volume's own pages between
/// its two long runs, one with a short run before them); a run of 3 and a run
/// of 4; unrelated sides of one length; 20 pairs drawn from one pool (every
/// fifth cut to equal lengths and named both ways round); and a side holding
/// spreads against the pool's pages one a slot.
fn pairs() -> Vec<(Side, Side, Direction)> {
    let rtl = Direction::RightToLeft;
    let mut pairs = Vec::new();

    let h = hashes(7, 9);
    let jacket = PagePrint {
        width: 4200,
        ..landscape(h[6], Some((h[7], h[8])))
    };
    let mixed = vec![
        portrait(h[0]),
        landscape(h[1], Some((h[2], h[3]))),
        portrait(h[4]),
        landscape(h[5], None),
        jacket,
    ];
    for direction in [rtl, Direction::LeftToRight] {
        pairs.push((
            ("mixed".to_owned(), mixed.clone()),
            portrait_side("read", &[h[0], h[3], h[2], h[4], h[5], h[6]]),
            direction,
        ));
    }

    let (chapter, between) = (hashes(12, 16), hashes(13, 16));
    let volume = [
        &between[..5],
        &chapter[..8],
        &between[5..11],
        &chapter[8..],
        &between[11..],
    ]
    .concat();
    pairs.push((
        portrait_side("gap chapter", &chapter),
        portrait_side("gap volume", &volume),
        rtl,
    ));

    let (chapter, between) = (hashes(14, 17), hashes(15, 15));
    let volume = [
        &between[..2],
        &chapter[..3],
        &between[2..8],
        &chapter[5..11],
        &between[8..12],
        &chapter[11..],
        &between[12..],
    ]
    .concat();
    pairs.push((
        portrait_side("short-run chapter", &chapter),
        portrait_side("short-run volume", &volume),
        rtl,
    ));

    let shared = hashes(1, 7);
    let noise = hashes(2, 10);
    let (three, four) = (&shared[..3], &shared[3..]);
    let short = [&noise[..1], three, &noise[1..2], four, &noise[2..3]].concat();
    let long = [&noise[3..5], three, &noise[5..7], four, &noise[7..]].concat();
    pairs.push((portrait_side("a", &long), portrait_side("b", &short), rtl));

    let (x, y) = (hashes(5, 6), hashes(6, 6));
    pairs.push((portrait_side("a", &x), portrait_side("b", &y), rtl));
    pairs.push((portrait_side("b", &x), portrait_side("a", &y), rtl));

    let (x, y) = (hashes(8, 6), hashes(9, 6));
    pairs.push((portrait_side("a", &x), portrait_side("b", &y), rtl));

    let pool = hashes(40, 90);
    for k in 0..20u64 {
        let mut rng = Rng(1000 + k);
        let span = |rng: &mut Rng| 12 + usize::try_from(rng.next() % 40).expect("under 40");
        let (x_len, y_len) = (span(&mut rng), span(&mut rng));
        let start = |rng: &mut Rng, len: usize| {
            usize::try_from(rng.next() % u64::try_from(pool.len() - len).expect("fits u64"))
                .expect("fits usize")
        };
        let x_start = start(&mut rng, x_len);
        let y_start =
            (x_start + usize::try_from(rng.next() % 10).expect("under 10")).min(pool.len() - y_len);
        let x = drawn(&pool, &mut rng, x_start, x_len);
        let mut y = drawn(&pool, &mut rng, y_start, y_len);
        if k % 5 == 0 {
            y.resize(x.len(), pool[0]);
        }
        let (kx, ky) = (format!("{k:02}-x"), format!("{k:02}-y"));
        pairs.push((portrait_side(&kx, &x), portrait_side(&ky, &y), rtl));
        if k % 5 == 0 {
            pairs.push((portrait_side(&ky, &x), portrait_side(&kx, &y), rtl));
        }
    }

    let joined: Vec<_> = (0..12)
        .map(|i| {
            let (right, left) = (pool[10 + 2 * i], pool[11 + 2 * i]);
            match i % 4 {
                1 => landscape(flip(right, &[5]), Some((left, right))),
                _ => portrait(right),
            }
        })
        .collect();
    let pages: Vec<PageHash> = (0..12)
        .flat_map(|i| match i % 4 {
            1 => vec![pool[10 + 2 * i], pool[11 + 2 * i]],
            _ => vec![pool[10 + 2 * i]],
        })
        .collect();
    pairs.push((
        ("spreads".to_owned(), joined),
        portrait_side("pages", &pages),
        rtl,
    ));
    pairs
}

#[test]
fn the_scorer_gives_the_measured_figures() {
    let pairs = pairs();
    assert_eq!(FIGURES.len(), pairs.len(), "a row for each pair");
    let mut with_halves = 0;
    for (i, ((x, y, direction), want)) in pairs.iter().zip(FIGURES).enumerate() {
        assert_eq!(want.pair, format!("{} against {}", x.0, y.0), "row {i}");
        // Pairs may share a name, so a failure gives the row too.
        let name = format!("row {i}, {} ({direction:?})", want.pair);
        let [x_slots, y_slots] = [x, y].map(|(key, prints)| {
            let split = split_slots(key, *direction);
            with_halves += usize::from(split.is_some());
            let table = split.unwrap_or_else(|| (0..).take(prints.len()).map(whole).collect());
            let hashes: Vec<PageHash> = (table.iter())
                .map(|slot| {
                    let print = prints[usize::try_from(slot.page).expect("a page fits usize")];
                    let halves = || print.halves.expect("a split page has halves");
                    match slot.half {
                        None => print.hash,
                        Some(Half::Left) => halves().0,
                        Some(Half::Right) => halves().1,
                    }
                })
                .collect();
            let got = slots(prints, *direction);
            assert_eq!(got.table, table, "{name}: {key}");
            assert_eq!(got.hashes, hashes, "{name}: {key}");
            got
        });

        let got = score((&x.0, &x_slots), (&y.0, &y_slots));
        assert_eq!(got.swapped, want.swapped, "{name}: swapped");
        assert_eq!(got.a_slots, want.a_slots, "{name}: A's slots");
        assert_eq!(got.b_slots, want.b_slots, "{name}: B's slots");
        assert_eq!(got.long_paired, want.long_paired, "{name}: long paired");
        assert_eq!(got.span_b, want.span_b, "{name}: B's span");
        assert_eq!(got.v.to_bits(), want.v, "{name}: V is {}", got.v);
        assert_eq!(got.c.to_bits(), want.c, "{name}: C is {}", got.c);
        let floor = got.floor.map(f32::to_bits);
        assert_eq!(floor, want.floor, "{name}: the floor is {:?}", got.floor);
        let runs: Vec<_> = (got.runs.iter())
            .map(|run| ((run.a.start, run.a.end), run.b.map(|b| (b.start, b.end))))
            .collect();
        assert_eq!(runs, want.runs, "{name}: runs");
    }

    // Pairs without one of these would not hold the scorer to it.
    let with_long_runs = FIGURES.iter().filter(|f| f.long_paired > 0).count();
    assert!(
        (FIGURES.len().div_ceil(2)..FIGURES.len()).contains(&with_long_runs),
        "{with_long_runs} of {} pairs with long runs",
        FIGURES.len()
    );
    assert!(
        (FIGURES.iter().flat_map(|f| f.runs))
            .any(|((start, end), b)| b.is_some() && end - start + 1 == LONG_RUN),
        "no run of exactly LONG_RUN, where the filter decides"
    );
    assert!(
        (FIGURES.iter()).any(|f| f.swapped && f.a_slots == f.b_slots),
        "no equal-length pair named larger key first"
    );
    assert!(with_halves >= 3, "{with_halves} sides with halves");
    assert!(
        FIGURES.iter().any(|f| f.c != f.v),
        "no pair where C and V differ"
    );
    assert!(
        FIGURES.iter().any(|f| f.span_b > f.long_paired),
        "no pair with B's own pages between its long runs"
    );
    let short_run = (FIGURES.iter())
        .find(|f| f.pair == SHORT_RUN_PAIR)
        .expect("the short-run pair is scored");
    let paired: Vec<(u32, u32)> = short_run.runs.iter().filter_map(|run| run.1).collect();
    let every_run =
        (paired.first().zip(paired.last())).map_or(0, |(first, last)| last.1 - first.0 + 1);
    assert!(
        short_run.span_b < every_run,
        "the long runs span {} of B and every run {every_run}: the short run is not paired",
        short_run.span_b
    );
}

/// The bits set, and whether that many can say anything.
const INFORMATIVE: [(usize, bool); 12] = [
    (0, false),
    (1, false),
    (7, false),
    (8, true),
    (9, true),
    (64, true),
    (128, true),
    (247, true),
    (248, true),
    (249, false),
    (255, false),
    (256, false),
];

#[test]
fn distance_and_informative_count_bits() {
    let mut values: Vec<(String, PageHash, bool)> = Vec::new();
    for (n, want) in INFORMATIVE {
        let high = PageHash(with_ones(256 - n).0.map(|word| !word));
        values.push((format!("{n} low bits"), with_ones(n), want));
        values.push((format!("{n} high bits"), high, want));
    }
    values.extend(
        (hashes(11, 6).into_iter().enumerate()).map(|(i, h)| (format!("random {i}"), h, true)),
    );

    for (name, x, want) in &values {
        assert_eq!(informative(*x), *want, "{name}");
        for (other, y, _) in &values {
            let mut differing = 0;
            for bit in 0..256 {
                let of = |h: &PageHash| (h.0[bit / 64] >> (bit % 64)) & 1;
                if of(x) != of(y) {
                    differing += 1;
                }
            }
            assert_eq!(hamming(*x, *y), differing, "{name} against {other}");
        }
    }
}
