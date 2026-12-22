use super::*;
use crate::matches::PACK_BAR;

fn stretch(volume: f64, c: f64, first: u32, last: u32) -> Stretch {
    Stretch {
        volume,
        partner: format!("v{volume}"),
        c,
        first,
        last,
    }
}

fn piece(volume: f64, first: u32, pages: u32, partners: &[&str], c: f64) -> Piece {
    Piece {
        volume,
        first,
        pages,
        partners: partners.iter().map(|&partner| partner.to_owned()).collect(),
        c,
    }
}

/// Each piece as (volume, first page, pages); a panic naming the reason when
/// the pack stays whole.
fn spans(cut: &Cut) -> Vec<(f64, u32, u32)> {
    match cut {
        Cut::Pieces(pieces) => pieces
            .iter()
            .map(|p| (p.volume, p.first, p.pages))
            .collect(),
        Cut::Whole(why) => panic!("the pack stayed whole: {why:?}"),
    }
}

/// Handed over out of page order, so the pieces' order is the cut's own.
#[test]
fn three_volumes_in_their_own_stretches_cut_at_each_stretch_start() {
    let stretches = [
        stretch(2.0, 0.8, 104, 200),
        stretch(3.0, 0.7, 203, 295),
        stretch(1.0, 0.9, 5, 98),
    ];
    assert_eq!(
        cut((1.0, 3.0), 300, &stretches),
        Cut::Pieces(vec![
            piece(1.0, 0, 104, &["v1"], 0.9),
            piece(2.0, 104, 99, &["v2"], 0.8),
            piece(3.0, 203, 97, &["v3"], 0.7),
        ])
    );
}

#[test]
fn a_stretch_at_the_bar_counts() {
    let stretches = [
        stretch(1.0, 0.9, 5, 98),
        stretch(2.0, PACK_BAR, 104, 200),
        stretch(3.0, 0.7, 203, 295),
    ];
    assert_eq!(
        spans(&cut((1.0, 3.0), 300, &stretches)),
        [(1.0, 0, 104), (2.0, 104, 99), (3.0, 203, 97)]
    );
}

/// The best C is the highest in either order, not the first or last given.
#[test]
fn a_volume_with_no_stretch_names_its_best_c() {
    let (one, three) = (stretch(1.0, 0.9, 5, 98), stretch(3.0, 0.7, 203, 295));
    let (low, high) = (stretch(2.0, 0.3, 0, 0), stretch(2.0, 0.4, 110, 150));
    for below in [[low.clone(), high.clone()], [high, low]] {
        let stretches = [vec![one.clone()], below.to_vec(), vec![three.clone()]].concat();
        assert_eq!(
            cut((1.0, 3.0), 300, &stretches),
            Cut::Whole(Whole::NoStretch {
                volume: 2.0,
                best_c: Some(0.4)
            }),
            "v2 at {:?}",
            below.map(|s| s.c)
        );
    }
    assert_eq!(
        cut((1.0, 3.0), 300, &[one.clone(), three]),
        Cut::Whole(Whole::NoStretch {
            volume: 2.0,
            best_c: None
        })
    );
    // Of two numbers without a stretch, the lower is named.
    assert_eq!(
        cut((1.0, 3.0), 300, &[one]),
        Cut::Whole(Whole::NoStretch {
            volume: 2.0,
            best_c: None
        })
    );
}

#[test]
fn a_stretch_outside_the_range_keeps_the_pack_whole() {
    let in_range = [
        stretch(1.0, 0.9, 5, 98),
        stretch(2.0, 0.8, 104, 200),
        stretch(3.0, 0.7, 203, 280),
    ];
    for odd in [4.0, 2.5] {
        let mut stretches = in_range.to_vec();
        stretches.push(stretch(odd, 0.9, 285, 299));
        assert_eq!(
            cut((1.0, 3.0), 300, &stretches),
            Cut::Whole(Whole::OutsideRange {
                volume: odd,
                partner: format!("v{odd}")
            }),
            "a stretch of {odd}"
        );
    }
    // A pack that is not what its name says is named so before a number
    // without a stretch is.
    let without_two = [stretch(1.0, 0.9, 5, 98), stretch(4.0, 0.9, 203, 280)];
    assert_eq!(
        cut((1.0, 3.0), 300, &without_two),
        Cut::Whole(Whole::OutsideRange {
            volume: 4.0,
            partner: "v4".to_owned()
        })
    );
}

/// v5 opens before v4, so neither the order given nor the number decides
/// which is named.
#[test]
fn of_two_stretches_outside_the_range_the_first_in_the_pack_is_named() {
    let one = stretch(1.0, 0.9, 5, 98);
    let (five, four) = (stretch(5.0, 0.9, 104, 200), stretch(4.0, 0.9, 203, 295));
    for stretches in [[one.clone(), five.clone(), four.clone()], [four, five, one]] {
        assert_eq!(
            cut((1.0, 3.0), 300, &stretches),
            Cut::Whole(Whole::OutsideRange {
                volume: 5.0,
                partner: "v5".to_owned()
            })
        );
    }
}

/// The lookup offers candidates numbered outside the range, so a pack whose
/// own volumes all clear the bar meets their stretches below it.
#[test]
fn a_stretch_outside_the_range_below_the_bar_does_not_count() {
    let stretches = [
        stretch(1.0, 0.9, 5, 98),
        stretch(2.0, 0.8, 104, 200),
        stretch(4.0, 0.3, 150, 250),
        stretch(3.0, 0.7, 203, 295),
    ];
    assert_eq!(
        spans(&cut((1.0, 3.0), 300, &stretches)),
        [(1.0, 0, 104), (2.0, 104, 99), (3.0, 203, 97)]
    );
}

/// Range (1, 2): with a number of the range left without a stretch, that
/// refusal is given before an overlap is looked for.
#[test]
fn two_volumes_sharing_a_page_keep_the_pack_whole() {
    let stretches = [stretch(2.0, 0.8, 110, 200), stretch(1.0, 0.9, 0, 110)];
    assert_eq!(
        cut((1.0, 2.0), 300, &stretches),
        Cut::Whole(Whole::Overlap {
            first: 1.0,
            second: 2.0
        })
    );
}

/// v2's four stretches are one copy: "en" reaches past the first "raw", a
/// later "raw" lies inside both, and the last opens inside "en" only. The
/// earliest has the later name, and "raw" is given three times.
#[test]
fn one_volumes_overlapping_stretches_merge() {
    let two = |partner: &str, c, first, last| Stretch {
        volume: 2.0,
        partner: partner.to_owned(),
        c,
        first,
        last,
    };
    let stretches = [
        stretch(1.0, 0.9, 5, 98),
        two("raw", 0.55, 180, 195),
        two("en", 0.8, 110, 200),
        stretch(3.0, 0.7, 203, 295),
        two("raw", 0.6, 100, 150),
        two("raw", 0.7, 120, 140),
    ];
    assert_eq!(
        cut((1.0, 3.0), 300, &stretches),
        Cut::Pieces(vec![
            piece(1.0, 0, 100, &["v1"], 0.9),
            piece(2.0, 100, 103, &["en", "raw"], 0.8),
            piece(3.0, 203, 97, &["v3"], 0.7),
        ])
    );
}

/// v2's two stretches have page 150 alone in common. Kept apart they would be
/// refused as an overlap of v2 with itself.
#[test]
fn one_volumes_stretches_sharing_a_single_page_merge() {
    let stretches = [
        stretch(1.0, 0.9, 5, 98),
        stretch(2.0, 0.8, 104, 150),
        stretch(2.0, 0.6, 150, 200),
        stretch(3.0, 0.7, 203, 295),
    ];
    assert_eq!(
        spans(&cut((1.0, 3.0), 300, &stretches)),
        [(1.0, 0, 104), (2.0, 104, 99), (3.0, 203, 97)]
    );
}

/// Shaped as Kaguya `v05-08`, which holds its v08 twice: two pieces of
/// volume 8, not an overlap refusal.
#[test]
fn a_volume_printed_twice_gives_two_pieces() {
    let stretches = [
        stretch(5.0, 0.9, 0, 190),
        stretch(6.0, 0.9, 200, 390),
        stretch(7.0, 0.9, 400, 590),
        stretch(8.0, 0.9, 600, 790),
        stretch(8.0, 0.9, 800, 990),
    ];
    assert_eq!(
        spans(&cut((5.0, 8.0), 1000, &stretches)),
        [
            (5.0, 0, 200),
            (6.0, 200, 200),
            (7.0, 400, 200),
            (8.0, 600, 200),
            (8.0, 800, 200),
        ]
    );
}
