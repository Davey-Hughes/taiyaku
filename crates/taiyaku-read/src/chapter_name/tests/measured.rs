//! The copy bar was measured with one reader, and holds only for a reader that
//! answers these names as that one does. The names are invented.

use super::super::{read_chapter_name, same_chapter_number};

/// A name, its number, extra mark, range, volume hint and text.
type Case = (
    &'static str,
    Option<f64>,
    bool,
    Option<(f64, f64)>,
    Option<u32>,
    Option<&'static str>,
);

/// The reader the copy bar was measured with gives these readings, and the bar
/// holds only for a reader that does: a reading that moves needs a new
/// measurement, not a new row.
const CASES: [Case; 89] = [
    ("C9_Ch. 12.cbz", Some(12.0), false, None, None, Some("12")),
    (
        "S - c182-228.cbz",
        None,
        false,
        Some((182.0, 228.0)),
        None,
        Some("182-228"),
    ),
    ("S - c182.cbz", Some(182.0), false, None, None, Some("182")),
    ("c065_extra", Some(65.0), true, None, None, Some("65_extra")),
    ("c065", Some(65.0), false, None, None, Some("65")),
    ("Chapter 65", Some(65.0), false, None, None, Some("65")),
    (
        "Chapter 65 extra",
        Some(65.0),
        true,
        None,
        None,
        Some("65_extra"),
    ),
    ("c100.5", Some(100.5), true, None, None, Some("100.5")),
    (
        "Chapter 8 - Volume 2",
        Some(8.0),
        false,
        None,
        Some(2),
        Some("8"),
    ),
    (
        "Vol.18 Ch.170.5",
        Some(170.5),
        true,
        None,
        Some(18),
        Some("170.5"),
    ),
    ("S (2020).cbz", None, false, None, None, None),
    (
        "S - c098 (v2).cbz",
        Some(98.0),
        false,
        None,
        None,
        Some("98"),
    ),
    (
        "Paper Lanterns - v1 c0.cbz",
        Some(0.0),
        false,
        None,
        Some(1),
        Some("0"),
    ),
    (
        "Paper Lanterns - c82.cbz",
        Some(82.0),
        false,
        None,
        None,
        Some("82"),
    ),
    (
        "Paper Lanterns - v01 (2003).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "Tin Harbour_Chapter 10.cbz",
        Some(10.0),
        false,
        None,
        None,
        Some("10"),
    ),
    (
        "Paper Lanterns - c158 (2024).cbz",
        Some(158.0),
        false,
        None,
        None,
        Some("158"),
    ),
    ("Paper Lanterns - v01.cbz", None, false, None, Some(1), None),
    (
        "Tin Harbour_Chapter 24.5.cbz",
        Some(24.5),
        true,
        None,
        None,
        Some("24.5"),
    ),
    ("Paper Lanterns v01", None, false, None, Some(1), None),
    (
        "Paper Lanterns - v1 c13.5.cbz",
        Some(13.5),
        true,
        None,
        Some(1),
        Some("13.5"),
    ),
    (
        "Paper Lanterns v01 (1990) (Digital).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "Tin Harbour_Chapter 10_ A Late Ferry.cbz",
        Some(10.0),
        false,
        None,
        None,
        Some("10"),
    ),
    (
        "Paper Lanterns - c007.5.cbz",
        Some(7.5),
        true,
        None,
        None,
        Some("7.5"),
    ),
    (
        "_tin_harbour_Vol.1 Ch.2 - The Ferry and the Fog.cbz",
        Some(2.0),
        false,
        None,
        Some(1),
        Some("2"),
    ),
    (
        "Paper Lanterns (Coloured) - v01.cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "[Paper Lanterns] - c131 (2023).cbz",
        Some(131.0),
        false,
        None,
        None,
        Some("131"),
    ),
    (
        "Chapter 246.cbz",
        Some(246.0),
        false,
        None,
        None,
        Some("246"),
    ),
    ("Paper Lanterns v01-06", None, false, None, None, None),
    (
        "_tin_harbour_Ch.171 - The Ferry and the Tide.cbz",
        Some(171.0),
        false,
        None,
        None,
        Some("171"),
    ),
    (
        "Tin Harbour_Chapter 10_ Chapter 10 - Volume 2 (4v2q).cbz",
        Some(10.0),
        false,
        None,
        Some(2),
        Some("10"),
    ),
    (
        "Paper Lanterns - c180 - Side Story 01.cbz",
        Some(180.0),
        false,
        None,
        None,
        Some("180"),
    ),
    ("Paper_Lanterns_v02", None, false, None, Some(2), None),
    (
        "Tin Harbour_Chapter 25_ Chapter 25 [4v2q].cbz",
        Some(25.0),
        false,
        None,
        None,
        Some("25"),
    ),
    (
        "Paper Lanterns - c035-075 - The Lamplighter's Rounds.cbz",
        None,
        false,
        Some((35.0, 75.0)),
        None,
        Some("35-75"),
    ),
    (
        "Paper Lanterns (Half-Coloured) - v01 (2020).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "[Paper Lanterns] - v01.cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "[Paper Lanterns] - v01 (2023).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    ("Paper Lanterns v01b", None, false, None, Some(1), None),
    (
        "Paper Lanterns - c399.5 (2025).cbz",
        Some(399.5),
        true,
        None,
        None,
        Some("399.5"),
    ),
    (
        "Paper Lanterns - v01 (Coloured).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    ("Paper_Lanterns_v05b", None, false, None, Some(5), None),
    ("v07.cbz", None, false, None, Some(7), None),
    (
        "Paper Lanterns - v01 - (2023).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "Paper Lanterns - c065_extra (2020).cbz",
        Some(65.0),
        true,
        None,
        None,
        Some("65_extra"),
    ),
    ("Paper Lanterns v01-10b", None, false, None, None, None),
    (
        "Paper Lanterns - v01 - Coloured (Digital).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "Tin Harbour_Chapter 22.1_ Illustration.cbz",
        Some(22.1),
        true,
        None,
        None,
        Some("22.1"),
    ),
    (
        "_tin_harbour_Vol.16 Ch.152.5 - Volume 16 Afterword.cbz",
        Some(152.5),
        true,
        None,
        Some(16),
        Some("152.5"),
    ),
    (
        "Paper Lanterns - c486-490 - The Rounds of Pier 7.cbz",
        None,
        false,
        Some((486.0, 490.0)),
        None,
        Some("486-490"),
    ),
    (
        "Tin Harbour_Chapter 25_ Is the Ferry Late_.cbz",
        Some(25.0),
        false,
        None,
        None,
        Some("25"),
    ),
    (
        "Tin Harbour_Chapter 33.1_ Chapter 33.1 [4v2q].cbz",
        Some(33.1),
        true,
        None,
        None,
        Some("33.1"),
    ),
    ("Paper_Lanterns_v01_HQ", None, false, None, Some(1), None),
    ("Paper_Lanterns_v01-07A", None, false, None, None, None),
    ("v02-08b", None, false, None, None, None),
    ("v04-09", None, false, None, None, None),
    ("Look Up (2022).cbz", None, false, None, None, None),
    (
        "Paper Lanterns v02 HQ-Print.cbz",
        None,
        false,
        None,
        Some(2),
        None,
    ),
    (
        "Tin Harbour_Chapter 15.5_ Volume 2 Extras.cbz",
        Some(15.5),
        true,
        None,
        Some(2),
        Some("15.5"),
    ),
    (
        "_tin_harbour_Ch.192 - The Long Crossing (First Half).cbz",
        Some(192.0),
        false,
        None,
        None,
        Some("192"),
    ),
    (
        "Paper Lanterns - v14 - Side Stories 1 (2025).cbz",
        None,
        false,
        None,
        Some(14),
        None,
    ),
    ("Paper_Lanterns_v01-03", None, false, None, None, None),
    (
        "ch03-17",
        None,
        false,
        Some((3.0, 17.0)),
        None,
        Some("3-17"),
    ),
    ("Paper Lanterns v06-07s fix", None, false, None, None, None),
    ("Look Up.cbz", None, false, None, None, None),
    (
        "Paper Lanterns - v13 - How to Fold (2008).cbz",
        None,
        false,
        None,
        Some(13),
        None,
    ),
    (
        "Paper Lanterns - v00 - The Lamplighter's Rounds.cbz",
        None,
        false,
        None,
        Some(0),
        None,
    ),
    (
        "Paper Lanterns - v01 (2021) (Coloured).cbz",
        None,
        false,
        None,
        Some(1),
        None,
    ),
    (
        "Look Up (Large Edition 3-in-1) (2018).cbz",
        None,
        false,
        None,
        None,
        None,
    ),
    ("Paper Lanterns v01s.cbz", None, false, None, Some(1), None),
    ("[Paper Lanterns] 05.cbz", None, false, None, None, None),
    ("[紙灯] 紙灯籠 第05巻.cbz", None, false, None, None, None),
    (
        "Tin Harbour_Chapter 26_ Is the Ferry from Pier 4 Late_.cbz",
        Some(26.0),
        false,
        None,
        None,
        Some("26"),
    ),
    (
        "_tin_harbour_Vol.1 Ch.9.5 - Volume 1 Extras.cbz",
        Some(9.5),
        true,
        None,
        Some(1),
        Some("9.5"),
    ),
    (
        "_tin_harbour_Vol.2 Ch.12.cbz",
        Some(12.0),
        false,
        None,
        Some(2),
        Some("12"),
    ),
    ("Tin Harbour_(4v2q) f.cbz", None, false, None, None, None),
    ("Tin Harbour_(4v2q).cbz", None, false, None, None, None),
    (
        "Tin Harbour_Chapter 211.1_ Chapter 212_ The Lamplighter's Rounds.cbz",
        Some(211.1),
        true,
        None,
        None,
        Some("211.1"),
    ),
    (
        "Tin Harbour_Chapter 214.1_ Chapter\u{a0}215_ The Lamplighter's Rounds.cbz",
        Some(214.1),
        true,
        None,
        None,
        Some("214.1"),
    ),
    (
        "Paper Lanterns - c100 (2024).cbz",
        Some(100.0),
        false,
        None,
        None,
        Some("100"),
    ),
    (
        "Paper Lanterns - c65.5.cbz",
        Some(65.5),
        true,
        None,
        None,
        Some("65.5"),
    ),
    (
        "Tin Harbour_Chapter 39.1_ Side Story 2.cbz",
        Some(39.1),
        true,
        None,
        None,
        Some("39.1"),
    ),
    (
        "Paper Lanterns - c1134 (2024).cbz",
        Some(1134.0),
        false,
        None,
        None,
        Some("1134"),
    ),
    (
        "Paper Lanterns - c097.82.cbz",
        Some(97.82),
        true,
        None,
        None,
        Some("97.82"),
    ),
    (
        "Paper Lanterns - c097.83.cbz",
        Some(97.83),
        true,
        None,
        None,
        Some("97.83"),
    ),
    ("Paper Lanterns v13A", None, false, None, Some(13), None),
    (
        "_tin_harbour_Vol.1 Ch.12.cbz",
        Some(12.0),
        false,
        None,
        Some(1),
        Some("12"),
    ),
    ("Pâpér Làntèrns v02.cbz", None, false, None, Some(2), None),
    (
        "Paper Lanterns - The Lamplighter of the Long Crossing at Pier Seven - c007.cbz",
        Some(7.0),
        false,
        None,
        None,
        Some("7"),
    ),
];

/// The names that the reader the copy bar was measured with takes for one
/// chapter, a group each; it holds every other two apart. A group moves only
/// with a new measurement, as a reading does.
const ONE_CHAPTER: &[&[&str]] = &[
    &[
        "C9_Ch. 12.cbz",
        "_tin_harbour_Vol.2 Ch.12.cbz",
        "_tin_harbour_Vol.1 Ch.12.cbz",
    ],
    &[
        "c065_extra",
        "Chapter 65 extra",
        "Paper Lanterns - c065_extra (2020).cbz",
    ],
    &["c065", "Chapter 65"],
    &[
        "Tin Harbour_Chapter 10.cbz",
        "Tin Harbour_Chapter 10_ A Late Ferry.cbz",
        "Tin Harbour_Chapter 10_ Chapter 10 - Volume 2 (4v2q).cbz",
    ],
    &[
        "Tin Harbour_Chapter 25_ Chapter 25 [4v2q].cbz",
        "Tin Harbour_Chapter 25_ Is the Ferry Late_.cbz",
    ],
];

fn bits(n: Option<f64>) -> Option<u64> {
    n.map(f64::to_bits)
}

fn range_bits(range: Option<(f64, f64)>) -> Option<(u64, u64)> {
    range.map(|(first, last)| (first.to_bits(), last.to_bits()))
}

#[test]
fn every_name_reads_as_it_was_measured() {
    let mut wrong = Vec::new();
    for (name, number, extra, range, volume_hint, text) in CASES {
        let read = read_chapter_name(name);
        let agree = bits(read.number) == bits(number)
            && read.extra == extra
            && range_bits(read.range) == range_bits(range)
            && read.volume_hint == volume_hint
            && read.text().as_deref() == text;
        if !agree {
            wrong.push(format!(
                "{name}: {read:?} {:?}, measured {number:?} {extra} {range:?} {volume_hint:?} {text:?}",
                read.text()
            ));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
    // A table without one of these would not hold the reader to it.
    assert!(CASES.iter().any(|case| case.2), "no extra");
    assert!(CASES.iter().any(|case| case.3.is_some()), "no range");
    assert!(CASES.iter().any(|case| case.4.is_some()), "no volume hint");
}

#[test]
fn two_names_are_one_chapter_only_where_measured() {
    // A misspelt name would otherwise show up as a wrong answer from the reader.
    for name in ONE_CHAPTER.iter().copied().flatten() {
        assert!(
            CASES.iter().any(|case| case.0 == *name),
            "{name:?} is in ONE_CHAPTER and not in CASES"
        );
    }
    let mut wrong = Vec::new();
    let mut one = Vec::new();
    let mut two = Vec::new();
    for (x, number, ..) in CASES {
        for (y, ..) in CASES {
            let want = if x == y {
                number.is_some()
            } else {
                (ONE_CHAPTER.iter()).any(|group| group.contains(&x) && group.contains(&y))
            };
            let got = same_chapter_number(&read_chapter_name(x), &read_chapter_name(y));
            if got != want {
                wrong.push(format!("{x:?} and {y:?}: {got}, measured {want}"));
            }
            // A name against itself says nothing of telling two names apart.
            if x != y {
                if want { &mut one } else { &mut two }.push((x, y));
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
    assert!(!one.is_empty(), "no two names are one chapter");
    for apart in [
        ("c100.5", "Paper Lanterns - c100 (2024).cbz"),
        ("c065", "c065_extra"),
        (
            "Paper Lanterns - c097.82.cbz",
            "Paper Lanterns - c097.83.cbz",
        ),
    ] {
        assert!(two.contains(&apart), "{apart:?} is not held apart");
    }
}
