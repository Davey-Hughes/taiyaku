use super::*;

/// Fractional chapters are how bonus content is numbered, and plain
/// lexicographic comparison gets them backwards: `c005.5` precedes
/// `c005.cbz` because `5` sorts before `c`, so a whole volume would be
/// assembled out of order.
#[test]
fn a_fractional_chapter_sorts_after_its_whole_number() {
    assert_eq!(natural_cmp("c005.cbz", "c005.5.cbz"), Ordering::Less);
    assert_eq!(natural_cmp("c005.5.cbz", "c005.cbz"), Ordering::Greater);
}

/// Where the decimal point goes, pinned on the token stream rather than on
/// an ordering.
///
/// The ordering test above cannot see this. Reading the `.` of `c005.cbz`
/// as part of the number gives `Number(5.0), Text("cbz")` instead of
/// `Number(5.0), Text(".cbz")` — the same first token, so `c005.cbz`
/// against `c005.5.cbz` still compares `5.0` to `5.5` and still answers
/// `Less`. The lookahead that stops it is `chars[i + 1]`; asking
/// `chars[i - 1]` instead always sees the digit the run just ended on, so
/// every `.` would swallow. Only the tokens show it.
#[test]
fn a_decimal_point_joins_the_number_only_when_digits_follow_it() {
    assert_eq!(
        tokenize("c005.cbz", NumberMode::Decimal),
        vec![
            Token::Text("c".into()),
            Token::Number(5.0),
            Token::Text(".cbz".into()),
        ],
        "the extension's dot is text, not part of the chapter number"
    );
    assert_eq!(
        tokenize("c005.5.cbz", NumberMode::Decimal),
        vec![
            Token::Text("c".into()),
            Token::Number(5.5),
            Token::Text(".cbz".into()),
        ],
        "but a dot with digits after it is"
    );
}

/// Names whose last character is the last character of a loop.
///
/// Every `while` in `tokenize` indexes `chars[i]` behind an `i < len`
/// guard, and every one of those guards is invisible to a test whose names
/// all end in an extension: the digit runs finish in the middle of the
/// string and the bounds are never approached. These three names each end
/// exactly where one of the loops would run off the end — on a digit, on a
/// trailing `.`, and on the digits after a `.` — so a guard that admits one
/// index too many panics instead of passing.
///
/// `c005.` is not a hypothetical: a trailing dot is what a truncated
/// rename leaves behind, and it must tokenize rather than crash.
#[test]
fn a_name_ending_at_a_loop_bound_is_tokenized_rather_than_indexed_past() {
    assert_eq!(
        tokenize("page1", NumberMode::Decimal),
        vec![Token::Text("page".into()), Token::Number(1.0)],
        "ends on a digit: the digit run reaches the end of the string"
    );
    assert_eq!(
        tokenize("c005.", NumberMode::Decimal),
        vec![
            Token::Text("c".into()),
            Token::Number(5.0),
            Token::Text(".".into()),
        ],
        "ends on a dot with nothing after it to look at"
    );
    assert_eq!(
        tokenize("c005.5", NumberMode::Decimal),
        vec![Token::Text("c".into()), Token::Number(5.5)],
        "ends on the digits after the dot"
    );

    // And the ordering still holds across all three, which is what the
    // tokens are for.
    assert_eq!(natural_cmp("page1", "page2"), Ordering::Less);
    assert_eq!(natural_cmp("page2", "page10"), Ordering::Less);
    assert_eq!(natural_cmp("c005.", "c005.5"), Ordering::Less);
}

/// `natural_cmp`'s decisions about mixed tokens, ties and case.
///
/// 1. **Digits before letters.** Swapped, every archive with a cover page
///    opens on the cover instead of page one — visible to a reader on the
///    first page of every such work.
/// 2. **A shorter token list sorts first.** With the final length comparison
///    returning `Equal`, `page1` and `page1a` compare equal, so a sort over
///    names sharing a prefix is unstable — `sort_by` may leave them in any
///    order, and a re-sort of the same directory may answer differently.
/// 3. **Text tokens are lower-cased.** Without it, `Page10.jpg` sorts before
///    `page9.jpg`, because `P` sorts before `p` and the comparison never
///    reaches the numbers — a page sequence split by capitalisation rather
///    than ordered by number.
#[test]
fn natural_order_puts_digits_first_breaks_prefix_ties_and_ignores_case() {
    assert_eq!(
        natural_cmp("9.jpg", "cover.jpg"),
        Ordering::Less,
        "digits before letters, so a numbered page precedes a named one"
    );
    assert_eq!(natural_cmp("cover.jpg", "9.jpg"), Ordering::Greater);

    assert_eq!(
        natural_cmp("page1", "page1a"),
        Ordering::Less,
        "identical as far as either goes, so the shorter token list decides"
    );
    assert_eq!(natural_cmp("page1a", "page1"), Ordering::Greater);

    assert_eq!(
        natural_cmp("Page10.jpg", "page9.jpg"),
        Ordering::Greater,
        "case is folded, so 9 and 10 decide rather than `P` and `p`"
    );
    assert_eq!(
        natural_cmp("Cover.jpg", "cover.jpg"),
        Ordering::Equal,
        "and two names differing only in case are one position, not two"
    );
}

#[test]
fn a_chapter_number_is_taken_from_the_marker_that_precedes_it() {
    assert_eq!(chapter_number("c001"), Some(1.0));
    assert_eq!(chapter_number("Series - c014.cbz"), Some(14.0));
    assert_eq!(chapter_number("ch. 7"), Some(7.0));
    assert_eq!(chapter_number("chapter 128"), Some(128.0));
    assert_eq!(chapter_number("第7話"), Some(7.0));
}

#[test]
fn a_chapter_number_carries_its_decimal_and_never_falls_back() {
    // `member.chapter_declared` is REAL because half-chapters exist.
    assert_eq!(chapter_number("c001.5"), Some(1.5));
    // `volume_number` falls back to the first digit run, which is right for a
    // directory that is a volume by construction. A chapter parser that fell
    // back would answer for every volume file in the library —
    // `Series - v01 (2023).cbz` would carry chapter 1 — and §4's rule 3 would
    // then set a chapter on everything.
    assert_eq!(chapter_number("Series - v01 (2023).cbz"), None);
    assert_eq!(chapter_number("069"), None);
    assert_eq!(chapter_number("[2015] ONE PIECE v077"), None);
}

#[test]
fn a_marker_must_start_a_word_rather_than_end_one() {
    // `c` and `ch` are one and two characters, so without a boundary test they
    // match the tail of ordinary words. This is the no-fallback rule's hole
    // reached by another route — a name with no chapter in it getting a
    // chapter number.
    assert_eq!(chapter_number("Scan by ABC 2019"), None);
    assert_eq!(chapter_number("which 7"), None);
    assert_eq!(chapter_number("Sonic 3"), None);
}

/// A series title with a chapter phrase of its own (O836); 45 chars.
const NGNL: &str = "No Game No Life Chapter 2 - Eastern Union Arc";

#[test]
fn a_title_ends_at_a_char_count_ignoring_case() {
    assert_eq!(
        title_end(&format!("{NGNL} - v01 (2024).cbz"), NGNL),
        Some(45)
    );
    let lower = format!("{} - v01 (2024).cbz", NGNL.to_lowercase());
    assert_eq!(title_end(&lower, NGNL), Some(45));
    assert_eq!(title_end("Ōkami c5.cbz", "ōKAMI"), Some(5));
    assert_eq!(title_end("No Game No Life - v01 (2014).cbz", NGNL), None);
    assert_eq!(title_end("Foo", "Foobar"), None);
}

#[test]
fn a_title_ends_only_where_a_word_does() {
    assert_eq!(title_end("X Chapter 25.cbz", "X Chapter 2"), None);
    assert_eq!(title_end("Fooc5.cbz", "Foo"), None);
    assert_eq!(title_end("Foo c5.cbz", "Foo"), Some(3));
    assert_eq!(title_end("Foo!c5.cbz", "Foo!"), Some(4));
    assert_eq!(title_end("Foo", "Foo"), Some(3));
}

#[test]
fn a_chapter_read_from_an_index_keeps_what_precedes_it_in_view() {
    assert_eq!(
        chapter_number_from(&format!("{NGNL} - c005.cbz"), 45),
        Some(5.0)
    );
    assert_eq!(
        chapter_number_from(&format!("{NGNL} - v01 (2024).cbz"), 45),
        None
    );
    assert_eq!(chapter_number("Fooc5.cbz"), None);
    assert_eq!(chapter_number_from("Fooc5.cbz", 3), None);
    assert_eq!(chapter_number_from("Foo c5.cbz", 3), Some(5.0));
    assert_eq!(chapter_number_from(&format!("{NGNL}.cbz"), 45), None);
    for name in [
        "Kaguya-sama wo Kataritai - v02 c029.cbz",
        "Vol. 3 Ch. 21.cbz",
        "Chapter 15 - Volume 2.cbz",
        "単行本第7話.cbz",
    ] {
        assert_eq!(chapter_number_from(name, 0), chapter_number(name), "{name}");
    }
}

#[test]
fn a_marker_after_a_kanji_still_counts() {
    // The boundary test is ASCII-only for this: every kanji is alphanumeric
    // to Unicode, so `char::is_alphanumeric` would reject the one form of
    // this that is not English.
    assert_eq!(chapter_number("単行本第7話"), Some(7.0));
}

#[test]
fn a_volume_number_is_taken_from_the_marker_that_precedes_it() {
    assert_eq!(volume_number("v069"), Some(69));
    assert_eq!(volume_number("v095-colour-c0"), Some(95));
    assert_eq!(volume_number("第69巻"), Some(69));
    assert_eq!(volume_number("vol. 7"), Some(7));
    assert_eq!(volume_number("raw-v01-src-a"), Some(1));
}

/// With no marker, the first digit run is the best available guess.
#[test]
fn a_bare_number_still_groups() {
    assert_eq!(volume_number("069"), Some(69));
}

/// A trailing year does not distinguish the marker scan from a bare
/// first-digit-run rule: `077` is already the first digit run here, so
/// both agree on `77` regardless of which one runs. Kept as a check that
/// the marker still matches this shape, not as the case that justifies
/// searching for it first — see the next test for that.
#[test]
fn a_year_in_the_name_does_not_win_over_the_volume() {
    assert_eq!(volume_number("ONE PIECE v077 (2015)"), Some(77));
}

/// The case that actually distinguishes the marker scan from a bare
/// first-digit-run rule, and the reason the marker is searched for before
/// falling back: a number appearing *before* the volume marker. The
/// marker scan finds `77`; a bare first-digit-run rule would return `2015`
/// instead.
#[test]
fn a_number_before_the_marker_does_not_win_over_the_volume() {
    assert_eq!(volume_number("[2015] ONE PIECE v077"), Some(77));
}

/// `volume_number`'s fallback is the **first** digit run, and the marker
/// scan tolerates **one** space between the marker and the digits. Two
/// separate decisions, and the tests above prove neither, because both of
/// their fixtures answer the same whichever way the code goes:
///
/// - `a_volume_number_is_taken_from_the_marker_that_precedes_it` asserts
///   `volume_number("vol. 7") == Some(7)` — and the fallback returns 7 for
///   that name anyway, so deleting the `strip_suffix(' ')` that makes the
///   marker scan see `vol.` at all leaves the assertion passing while the
///   code it names never runs. `[2015] Series vol. 7` is the same name with
///   the two answers pulled apart: the marker scan says 7, the fallback says
///   2015.
/// - `a_bare_number_still_groups` has a single digit run (`069`), so `first`
///   and `last` are the same run. `[2015] Series 077` is the distinction the
///   fallback is *defined* by, and it is exactly the shape
///   `a_number_before_the_marker_does_not_win_over_the_volume` already
///   guards for the marker path.
///
/// `volume_number_marked` shares `marked_number` and not this scan, so each
/// scan is checked on its own function.
#[test]
fn the_marker_scan_tolerates_a_space_and_the_fallback_takes_the_first_run() {
    assert_eq!(
        volume_number("[2015] Series vol. 7"),
        Some(7),
        "the marker `vol.` is one space back from the digits and still counts"
    );
    assert_eq!(
        volume_number("[2015] Series 077"),
        Some(2015),
        "no marker anywhere, so the fallback is the FIRST digit run, not the last"
    );
}

/// A name with no digits yields no number rather than a wrong one, so a
/// caller such as `inventory` can report it as unparsed instead of dropping it.
#[test]
fn a_name_with_no_digits_has_no_number_rather_than_a_wrong_one() {
    assert_eq!(volume_number("extras"), None);
}

/// `volume_number_marked` is `volume_number`'s marker scan with the fallback
/// narrowed to an EPUB's or a PDF's leading number, so the two agree on every
/// whole-number case above that does not rely on the fallback — but not in
/// general: see `volume_number_marked_reads_a_decimal_part_volume_number_does_not`
/// for the other place they diverge.
#[test]
fn volume_number_marked_agrees_with_volume_number_wherever_a_marker_is_present() {
    assert_eq!(volume_number_marked("v069"), Some(69.0));
    assert_eq!(volume_number_marked("v095-colour-c0"), Some(95.0));
    assert_eq!(volume_number_marked("第69巻"), Some(69.0));
    assert_eq!(volume_number_marked("vol. 7"), Some(7.0));
    assert_eq!(volume_number_marked("raw-v01-src-a"), Some(1.0));
    assert_eq!(volume_number_marked("ONE PIECE v077 (2015)"), Some(77.0));
    assert_eq!(volume_number_marked("[2015] ONE PIECE v077"), Some(77.0));
}

/// The second place `volume_number_marked` and `volume_number` diverge,
/// beside the bare-digit fallback below: `volume_number`'s own scan has no
/// decimal handling at all, so `v01.5` reads as `1` there, while
/// `marked_number`'s scan — the one `chapter_number` uses — reads it as
/// `1.5`. Intended: half-volumes are as real as half-chapters, and
/// `work.volume` is `REAL` for the same reason `member.chapter_declared` is.
#[test]
fn volume_number_marked_reads_a_decimal_part_volume_number_does_not() {
    assert_eq!(volume_number("v01.5"), Some(1));
    assert_eq!(volume_number_marked("v01.5"), Some(1.5));
}

/// The divergence that is the entire reason `volume_number_marked` exists:
/// with no marker anywhere in the name, `volume_number` falls back to the
/// first bare digit run — right for `inventory`, which is handed a directory
/// that is a volume by construction — while `volume_number_marked` answers
/// `None` (an EPUB's or a PDF's leading number aside), which is right for the
/// scanner's `builtin-volume` rule (§4), applied to every filename in a
/// library rather than to a directory known in advance to be one.
#[test]
fn volume_number_marked_does_not_fall_back_to_a_bare_digit_run() {
    assert_eq!(volume_number("069"), Some(69));
    assert_eq!(volume_number_marked("069"), None);
    // No `v`/`vol`/`第` anywhere, so a bare-fallback parser reads the chapter
    // digits as a volume.
    assert_eq!(volume_number_marked("Kaguya-sama - c001.cbz"), None);
}

/// An EPUB's or a PDF's leading number is its volume, and a marker in the
/// name wins over it. It reads a volume alone, never a range.
#[test]
fn a_books_leading_number_is_its_volume() {
    for (name, volume) in [
        ("1 - Dungeon Crawler Carl.epub", 1.0),
        ("012 - X.EPUB", 12.0),
        ("0 - The Hobbit (Houghton Mifflin Harcourt).epub", 0.0),
        (
            "2 - The Complete Short Stories, Vol. 2 (Norton, Klinger).epub",
            2.0,
        ),
        ("3 - Title v05.epub", 5.0),
        ("1 - Dungeon Crawler Carl (Dandy House).pdf", 1.0),
        ("012 - X.PDF", 12.0),
        ("3 - Title v05.pdf", 5.0),
        // The rule goes by extension alone, so a PDF named as a chapter
        // still reads a volume (O897).
        ("01 - Chapter.pdf", 1.0),
    ] {
        assert_eq!(
            (volume_number_marked(name), volume_range_marked(name)),
            (Some(volume), None),
            "{name}"
        );
    }
}

/// A leading number counts only as one to three digits, then exactly ` - `,
/// at the very start of an EPUB's or a PDF's name: a year is no volume, a
/// comic archive's `01 - Chapter.cbz` numbers a chapter, and a directory has
/// no extension.
#[test]
fn a_leading_number_reads_only_at_the_start_of_a_books_name() {
    for name in [
        "1000 - X.epub",
        "2001 - A Space Odyssey.epub",
        "1 - X.cbz",
        "01 - Chapter.cbz",
        "1 -X.epub",
        "1- X.epub",
        "1 - X",
        "Book 1 - X.epub",
        "1000 - X.pdf",
        "2001 - A Space Odyssey.pdf",
        "1 -X.pdf",
        "Book 1 - X.pdf",
    ] {
        assert_eq!(volume_number_marked(name), None, "{name}");
    }
}

#[test]
fn a_kanji_marker_needs_its_counter_and_the_counter_decides_which_number_it_is() {
    // `第` is an ordinal prefix, not a unit. Without the counter check, both
    // parsers would answer for both forms and every Japanese-named file would
    // take a volume and a chapter with the same value.
    assert_eq!(volume_number_marked("第69巻"), Some(69.0));
    assert_eq!(chapter_number("第69巻"), None);

    assert_eq!(chapter_number("第7話"), Some(7.0));
    assert_eq!(volume_number_marked("第7話"), None);

    assert_eq!(chapter_number("第12章"), Some(12.0));
    assert_eq!(volume_number_marked("第12章"), None);

    // Ambiguous without a counter: neither answers, and a `regex` rule is
    // the documented way to read a layout that writes this.
    assert_eq!(volume_number_marked("第7"), None);
    assert_eq!(chapter_number("第7"), None);
}

/// Each fixture is a name from a real release: a range written straight
/// after its marker, with or without the release's letter suffix, and with
/// an `_` or a space before the marker.
#[test]
fn a_range_reads_its_first_and_last_volume() {
    for (name, range) in [
        ("Oshinoko v01-03", (1.0, 3.0)),
        ("Kobayashi v12-13s", (12.0, 13.0)),
        ("Kobayashi _v01-07A", (1.0, 7.0)),
        ("Kaguya-sama_Zunousen_color_v01-10b", (1.0, 10.0)),
        ("Oshinoko v06-07s fix", (6.0, 7.0)),
    ] {
        assert_eq!(volume_range_marked(name), Some(range), "{name}");
    }
}

/// Names that look like ranges and are not keep the volume they read today
/// and no range: a chapter after a spaced dash, a last volume that is not
/// larger (`v01-01` separates `>` from `>=`), a span of years, and a dash
/// before a chapter marker.
#[test]
fn names_that_are_not_ranges() {
    for (name, volume) in [
        ("Oshinoko v13A", 13.0),
        ("Foo v03-01", 3.0),
        ("Foo v01-01", 1.0),
        ("Series - v01 - 003", 1.0),
        ("Series v01 (2019-2020)", 1.0),
        ("Foo v01-c03", 1.0),
    ] {
        assert_eq!(volume_range_marked(name), None, "{name}");
        assert_eq!(volume_number_marked(name), Some(volume), "{name}");
    }
}

/// A number ends before a point no digit follows, so `number_at` answers
/// the index just past its digits, where a range's `-` and its word's end
/// are looked for: `v01.-03` is no range, and a range's last number ends at
/// the point before a release's `.v2`.
#[test]
fn a_number_ends_before_a_point_no_digit_follows() {
    let at = |name: &str| number_at(&name.chars().collect::<Vec<_>>(), 0);
    assert_eq!(
        [at("001.cbz"), at("12."), at("1.5x")],
        [Some((1.0, 3)), Some((12.0, 2)), Some((1.5, 3))],
        "001.cbz, 12. and 1.5x"
    );
    assert_eq!(
        [
            volume_range_marked("Foo v01.-03"),
            volume_range_marked("Foo v01-03.v2"),
        ],
        [None, Some((1.0, 3.0))],
        "Foo v01.-03 and Foo v01-03.v2"
    );
}

/// The built-in volume rule files a range under its first volume, so the
/// two readers must agree on it.
#[test]
fn a_range_keeps_its_first_volume() {
    assert_eq!(volume_number_marked("Oshinoko v01-03"), Some(1.0));
}

#[test]
fn a_part_reads_its_number() {
    for (name, part) in [
        ("Foo v01 part1", 1.0),
        ("Foo v01 part 2", 2.0),
        ("Foo v01 pt3", 3.0),
        ("Foo v01 pt. 4", 4.0),
        ("Foo v01 (2 of 3)", 2.0),
    ] {
        assert_eq!(part_number(name), Some(part), "{name}");
    }
}

/// `Rampart3` and `Counterpart 2` end in `part`, `Concept2` and
/// `Script 3` in `pt`: each marker needs its own word start, or a word
/// that ends in one reads as a part.
#[test]
fn a_part_starts_a_word() {
    for name in [
        "Counterpart 2",
        "Rampart3",
        "Foo apartment 3",
        "Concept2",
        "Script 3",
    ] {
        assert_eq!(part_number(name), None, "{name}");
    }
}

/// A series title can name a part of its own; a part of a volume follows
/// the volume's number. With no volume marker, the whole name is read.
#[test]
fn a_part_follows_its_volume() {
    let title = "JoJo's Bizarre Adventure Part 4 - Diamond is Unbreakable";
    assert_eq!(part_number(&format!("{title} v01")), None);
    assert_eq!(part_number(&format!("{title} v01 part 2")), Some(2.0));
    assert_eq!(part_number("Foo part 3"), Some(3.0));
}

/// A part follows its volume's number across separators alone: a space,
/// `-`, `_`, `.` and `,`, and a `第N巻`'s counter closes the volume's
/// marker. One separator may stand between the marker and its number. The
/// marker may follow a `(` or `[` there; see
/// `a_part_in_brackets_closes_its_own_pair`.
#[test]
fn a_part_follows_its_volume_across_separators() {
    for (name, part) in [
        ("Foo v01 - Part 1", 1.0),
        ("Foo_v01_pt.5", 5.0),
        ("Foo v01.pt3", 3.0),
        ("Foo v01, part 2", 2.0),
        ("Foo v01 part.1", 1.0),
        ("Foo v01 - (2 of 3)", 2.0),
        ("第1巻 part 2", 2.0),
    ] {
        assert_eq!(part_number(name), Some(part), "{name}");
    }
}

/// O762: a part's marker may follow a `(` or `[` that opens after the volume
/// with only separators between, when that bracket's own pair closes right
/// after the number or after ` of M` within its bounds. A bracket after a
/// title, a pair that does not match, a count out of bounds and a marker
/// inside a word stay no part, as do a marker not right after that bracket,
/// `(2019) (Part 1)` and `( Part 1)`, and `[1 of 2]`, since a count with no
/// marker is read only as `(N of M)`.
#[test]
fn a_part_in_brackets_closes_its_own_pair() {
    for (name, part) in [
        ("Foo v01 (Part 1).cbz", Some(1.0)),
        ("Foo v01 [Part 1].cbz", Some(1.0)),
        ("Foo v01 (Part 1 of 2).cbz", Some(1.0)),
        ("Foo v01 (Part 2 of 2).cbz", Some(2.0)),
        ("Foo v01 [Pt. 3].cbz", Some(3.0)),
        ("Foo v01 [Part 2 OF 3]", Some(2.0)),
        ("Foo v01 (pt2)", Some(2.0)),
        ("Foo v01 - (Part 2)", Some(2.0)),
        ("第1巻 (Part 2)", Some(2.0)),
        ("Foo v01 (Part 1 - Bar)", None),
        ("Foo v01 (Part 1]", None),
        ("Foo v01 (Part 1 of 1)", None),
        ("Foo v01 (Part 3 of 2)", None),
        ("Foo v01 - Bar (Part 1)", None),
        ("Foo v01 (Rampart 3)", None),
        ("Foo v01 (2019) (Part 1).cbz", None),
        ("Foo v01 [1 of 2].cbz", None),
        ("Foo v01 ( Part 1).cbz", None),
        ("Foo v01 (Part 1.5).cbz", Some(1.5)),
        ("Foo v01 (Part1).cbz", Some(1.0)),
    ] {
        assert_eq!(part_number(name), part, "{name}");
    }
}

/// A title between the volume's number and a part's marker names an arc,
/// not a part of the volume: the four names of two arcs and a
/// romaji spelling read their volume and no part, and so does a count
/// of parts after a title.
#[test]
fn a_title_between_the_volume_and_a_part_is_no_part() {
    for (name, volume) in [
        (
            "The Legend of Merra - v01 - Lantern of Tide - Part 1 (2008).cbz",
            1.0,
        ),
        (
            "The Legend of Merra - v02 - Lantern of Tide - Part 2 (2008).cbz",
            2.0,
        ),
        (
            "The Legend of Merra - v06 - Four Lances - Part 1 (2009).cbz",
            6.0,
        ),
        (
            "The Legend of Merra - v07 - Four Lances - Part 2 (2009).cbz",
            7.0,
        ),
        ("Merra no Densetsu v01 - Lantern of Tide - Part 1", 1.0),
        ("Foo v01 - Bar (1 of 2)", 1.0),
    ] {
        assert_eq!(
            (volume_number_marked(name), part_number(name)),
            (Some(volume), None),
            "{name}"
        );
    }
}

/// `(N of M)` is a part only of two or more, and only within its count:
/// `(1 of 1)` is the whole volume. `(1 of 2)` and `(2 of 2)` hold each
/// bound at its edge.
#[test]
fn a_count_of_parts_needs_two_and_holds_its_part() {
    for (name, part) in [
        ("Foo v01 (1 of 1)", None),
        ("Foo v01 (3 of 2)", None),
        ("Foo v01 (1 of 2)", Some(1.0)),
        ("Foo v01 (2 of 2)", Some(2.0)),
    ] {
        assert_eq!(part_number(name), part, "{name}");
    }
}

/// A year is four digits a parenthesis opens on, closed there or going on to
/// the year a span ends in. A count, a page size or a bare span in a
/// directory's name is none, and none of them hides a year after it.
#[test]
fn year_in_parentheses_reads_the_first_year_a_parenthesis_opens_on() {
    for (name, year) in [
        ("X-Force v01 (2013).cbz", Some(2013)),
        ("X-Force v01 (2019-2020).cbz", Some(2019)),
        ("X-Force v01 (2019–2020).cbz", Some(2019)),
        ("X-Force (Icons) (2001) 01 (of 04).cbz", Some(2001)),
        ("X-Force v01 (2013) (2019).cbz", Some(2013)),
        ("X-Force v01 (1900).cbz", Some(1900)),
        ("X-Force v01 (2099).cbz", Some(2099)),
        ("X-Force v01 (1899).cbz", None),
        ("X-Force v01 (2100).cbz", None),
        ("X-Force v01 (1899) (2001).cbz", Some(2001)),
        ("X-Force 01 (of 04).cbz", None),
        ("Luminous Seven by Ivy Crane 2018–2022", None),
        ("2001-2004 X-Force v01.cbz", None),
        ("X-Force v01 (2013", None),
        ("X-Force v01 (2013px).cbz", None),
        ("X-Force v01 (20130).cbz", None),
        ("X-Force v01 (201).cbz", None),
        ("X-Force v01 (二〇一三).cbz", None),
    ] {
        assert_eq!(year_in_parentheses(name), year, "{name}");
    }
}

/// Not a check: run by hand over a library listing (`find <root> -printf
/// '%P\n'`) to see every real name a range or a part answers for, since
/// the fixtures above cannot hold every spelling a library uses.
#[test]
#[ignore = "reads the listing TAIYAKU_NAME_LISTING names"]
fn names_in_a_listing() {
    let listing = std::env::var("TAIYAKU_NAME_LISTING")
        .expect("TAIYAKU_NAME_LISTING names a listing, one path per line");
    let report =
        std::env::var("TAIYAKU_NAME_REPORT").expect("TAIYAKU_NAME_REPORT names the TSV to write");
    let paths = std::fs::read(&listing).expect("the listing reads");
    let paths = String::from_utf8_lossy(&paths);
    let shown = |number: Option<f64>| number.map_or_else(String::new, |n| n.to_string());
    let mut seen = std::collections::BTreeSet::new();
    let mut rows = String::from("name\tvolume\trange\tpart\n");
    for path in paths.lines() {
        let name = path.rsplit('/').next().unwrap_or(path);
        if !seen.insert(name) {
            continue;
        }
        let (range, part) = (volume_range_marked(name), part_number(name));
        if range.is_none() && part.is_none() {
            continue;
        }
        let range = range.map_or_else(String::new, |(first, last)| format!("{first}-{last}"));
        let volume = shown(volume_number_marked(name));
        let part = shown(part);
        rows += &format!("{name}\t{volume}\t{range}\t{part}\n");
    }
    std::fs::write(&report, rows).expect("the report writes");
}
