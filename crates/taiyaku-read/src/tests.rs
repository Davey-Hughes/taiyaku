use super::*;

/// The ceiling is a number that an arithmetic mutation of
/// `3 * 1024 * 1024 * 1024` could lower below the corpus's largest page.
///
/// Written as the two facts the doc comment above claims rather than as a
/// restatement of the expression, because `assert_eq!(X, 3 * 1024 * 1024 *
/// 1024)` is the expression again and would move with any edit to it. What
/// the constant has to be true of: it must admit the largest page in the
/// corpus, and the `image` default it replaces must not.
#[test]
fn the_decode_ceiling_admits_the_largest_page_in_the_corpus() {
    // The Color Walk art books, at 10200×14039 — the largest pages the
    // corpus holds, and the reason this constant exists. `image` bounds the
    // decoded buffer, which is four bytes a pixel.
    const WIDEST: u64 = 10_200;
    const TALLEST: u64 = 14_039;
    const IMAGE_DEFAULT: u64 = 512 * 1024 * 1024;

    assert_eq!(MAX_DECODE_ALLOC, 3_221_225_472, "three GiB");

    let decoded = WIDEST * TALLEST * 4;
    assert!(
        MAX_DECODE_ALLOC > decoded,
        "must admit a {decoded}-byte decode; the ceiling is {MAX_DECODE_ALLOC}"
    );

    assert!(
        IMAGE_DEFAULT < decoded,
        "and the default this replaces must not, or raising it bought nothing"
    );
}

/// An archive's sizes are read only when it is counted, so the zip and RAR
/// signatures name the size reading: without it no archive already in a
/// library would be measured. A PDF's and a book's do not, since each names
/// cached renders and covers, which would all be made again.
#[test]
fn the_archive_signatures_name_the_size_reading() {
    let mut archives = vec!["zip"];
    if cfg!(rar) {
        archives.push("rar");
    }
    for format in archives {
        let signature = reader_signature(format);
        assert!(
            signature.as_deref().is_some_and(|s| s.ends_with(":sizes1")),
            "{format}: {signature:?}"
        );
    }
    if cfg!(pdf) {
        let signature = reader_signature("pdf");
        assert!(
            signature.as_deref().is_some_and(|s| s.ends_with(":q256mp")),
            "pdf: {signature:?}"
        );
    }
    assert_eq!(
        reader_signature("epub-reflow").as_deref(),
        Some("epub-reflow:v2")
    );
}
