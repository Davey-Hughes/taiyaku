use super::*;

fn reading(
    number: Option<f64>,
    extra: bool,
    range: Option<(f64, f64)>,
    volume_hint: Option<u32>,
) -> ChapterName {
    ChapterName {
        number,
        extra,
        range,
        volume_hint,
    }
}

/// The letter tokens match in lower case only, so a scanlator called `C4`
/// numbers nothing and the `Ch.` after it gives the chapter.
#[test]
fn a_scanlator_named_c4_is_no_chapter_marker() {
    assert_eq!(
        read_chapter_name("C4 Scans_Ch. 12.cbz"),
        reading(Some(12.0), false, None, None)
    );
}

/// A pack says which chapters it spans, not which chapter it is.
#[test]
fn a_chapter_range_reads_no_number() {
    assert_eq!(
        read_chapter_name("S - c182-228.cbz"),
        reading(None, false, Some((182.0, 228.0)), None)
    );
}

#[test]
fn extra_joined_to_the_number_marks_it() {
    assert_eq!(
        read_chapter_name("c065_extra"),
        reading(Some(65.0), true, None, None)
    );
    assert_eq!(
        read_chapter_name("c065"),
        reading(Some(65.0), false, None, None)
    );
}

/// A fraction numbers bonus pages between two chapters.
#[test]
fn a_fraction_is_an_extra() {
    assert_eq!(
        read_chapter_name("c100.5"),
        reading(Some(100.5), true, None, None)
    );
}

#[test]
fn the_volume_marker_hints_on_either_side() {
    assert_eq!(
        read_chapter_name("Chapter 8 - Volume 2"),
        reading(Some(8.0), false, None, Some(2))
    );
    assert_eq!(
        read_chapter_name("Vol.18 Ch.170.5"),
        reading(Some(170.5), true, None, Some(18))
    );
}

/// Bare digits name a year or a scanlator, and parentheses hide a marker too:
/// `(v2)` names no volume.
#[test]
fn digits_in_parentheses_are_no_number() {
    assert_eq!(
        read_chapter_name("S (2020).cbz"),
        reading(None, false, None, None)
    );
    assert_eq!(
        read_chapter_name("S - c098 (v2).cbz"),
        reading(Some(98.0), false, None, None)
    );
}

#[test]
fn one_number_with_and_without_extra_are_two_chapters() {
    let [plain, extra] = ["c065", "c065_extra"].map(read_chapter_name);
    assert!(!same_chapter_number(&plain, &extra));
    assert!(!same_chapter_number(&extra, &plain));
    assert!(same_chapter_number(
        &plain,
        &read_chapter_name("Chapter 65")
    ));
    assert!(same_chapter_number(
        &extra,
        &read_chapter_name("Chapter 65 extra")
    ));
}

/// Neither a range nor a numberless chapter says which chapter it is, so
/// neither is a copy of any chapter by its number.
#[test]
fn a_range_or_numberless_chapter_shares_no_number() {
    let range = read_chapter_name("S - c182-228.cbz");
    let numberless = read_chapter_name("S (2020).cbz");
    let first = read_chapter_name("S - c182.cbz");
    let pairs = [
        (range, range),
        (numberless, numberless),
        (range, numberless),
        (range, first),
        (first, range),
    ];
    for (a, b) in pairs {
        assert!(!same_chapter_number(&a, &b), "{a:?} and {b:?}");
    }
}

/// A chapter's mark records this text and its candidates of one number come
/// from it, so a whole number marked extra keeps its mark and a fraction
/// needs none.
#[test]
fn the_text_names_the_number_its_extra_mark_or_the_range() {
    let text = |name| read_chapter_name(name).text();
    assert_eq!(text("c065"), Some("65".to_owned()));
    assert_eq!(text("c065_extra"), Some("65_extra".to_owned()));
    assert_eq!(text("c100.5"), Some("100.5".to_owned()));
    assert_eq!(text("S - c182-228.cbz"), Some("182-228".to_owned()));
    assert_eq!(text("S (2020).cbz"), None);
}

/// Kept, `.7z` would join `c012` to a fraction, `012.7`, that runs into a
/// letter and is no marker.
#[test]
fn an_archive_suffix_is_dropped_before_the_name_is_read() {
    assert_eq!(
        read_chapter_name("S - c012.7z"),
        reading(Some(12.0), false, None, None)
    );
}

/// A dot starts a fraction only where digits follow it.
#[test]
fn a_dot_without_digits_after_it_ends_the_number() {
    assert_eq!(
        read_chapter_name("S - c012.Raw"),
        reading(Some(12.0), false, None, None)
    );
}

#[test]
fn a_marker_after_a_closed_parenthesis_reads() {
    assert_eq!(
        read_chapter_name("S (2020) c012.cbz"),
        reading(Some(12.0), false, None, None)
    );
}

/// A marker letter inside a word, the `c` of `Dc5` or the `v` of `Dev01`,
/// marks nothing, and neither does a marker or an `extra` running into
/// letters.
#[test]
fn a_marker_and_its_extra_each_stand_alone_as_a_token() {
    let plain = reading(Some(12.0), false, None, None);
    assert_eq!(read_chapter_name("Dc5 Dev01 c012"), plain);
    assert_eq!(read_chapter_name("c4scans c012"), plain);
    assert_eq!(
        read_chapter_name("c065_extras"),
        reading(Some(65.0), false, None, None)
    );
}

/// `v01b` or `v01_DC` is one volume in another copy.
#[test]
fn a_volume_copy_suffix_still_hints_at_its_volume() {
    for name in ["S v01b c012", "S v01_DC c012"] {
        assert_eq!(
            read_chapter_name(name),
            reading(Some(12.0), false, None, Some(1)),
            "{name}"
        );
    }
}

/// An `_` followed by no letter is no suffix, and the suffix stops at the
/// first byte that is not a letter.
#[test]
fn a_copy_suffix_ends_past_its_letters_alone() {
    assert_eq!(copy_end(b"v01b", 3), 4);
    assert_eq!(copy_end(b"v01_DC2", 3), 6);
    assert_eq!(copy_end(b"v01_2", 3), 3);
    assert_eq!(copy_end(b"v01", 3), 3);
}
