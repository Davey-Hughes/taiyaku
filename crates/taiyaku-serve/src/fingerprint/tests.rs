use std::ops::Range;

use image::Luma;
use taiyaku_read::test_support::{
    PRINT_FIXTURE, PinnedJoin, PinnedPrint, assert_strip_fixture, print_fixture_pages, print_page,
    strip_fixture_pages,
};

use super::*;

/// The print fixture's pages, as `taiyaku_read` hands a file's pages over.
fn fixture_pages() -> Vec<Page> {
    print_fixture_pages()
        .into_iter()
        .map(|(name, bytes)| Page { name, bytes })
        .collect()
}

/// Print-fixture pages, 96 by 128, page `i` carrying `bars(i)`.
fn print_pages(count: u32, bars: impl Fn(u32) -> [u32; 4]) -> Vec<Page> {
    (0..count)
        .map(|i| Page {
            name: format!("p{i:02}.png"),
            bytes: print_page(96, 128, bars(i), i),
        })
        .collect()
}

/// The strip fixture's entries, as `taiyaku_read` hands a file's pages over.
fn strip_pages() -> Vec<Page> {
    strip_fixture_pages()
        .into_iter()
        .map(|(name, bytes)| Page { name, bytes })
        .collect()
}

/// `page`'s print as the fixtures pin it, each hash as its four words.
pub(crate) fn pinned(page: &PagePrint) -> PinnedPrint {
    PinnedPrint {
        width: page.width,
        height: page.height,
        hash: page.hash.0,
        halves: page.halves.map(|(left, right)| (left.0, right.0)),
    }
}

/// A file's pages as C′ prints them, every entry decoded in memory and the
/// print assembled from the functions here: the oracle. The streaming read and
/// the CLI assemble the same print their own ways and are held to the same
/// pins, so this third assembly is by design: a defect in any one of them
/// cannot pass for the print.
fn joined_prints(pages: &[Page]) -> Vec<PagePrint> {
    let originals: Vec<GrayImage> = pages
        .iter()
        .map(|page| {
            decode_luma(&page.bytes).unwrap_or_else(|e| panic!("{} decodes: {e}", page.name))
        })
        .collect();
    let sizes: Vec<(u32, u32)> = originals.iter().map(GrayImage::dimensions).collect();
    let runs = tight_strip_runs(&sizes);
    let units = units(originals.len(), &runs);
    let page_of = |unit: &Range<usize>| join_strip(&originals[unit.clone()]);
    let seen: Vec<Border> = sampled_pages(originals.len(), &runs)
        .into_iter()
        .map(|page| flat_border(&page_of(&units[page])))
        .collect();
    let border = median_border(&seen);
    units
        .iter()
        .map(|unit| PagePrint {
            entries: u32::try_from(unit.len()).expect("a run's length fits u32"),
            ..describe_page(&page_of(unit), border)
        })
        .collect()
}

/// `got` against `expected`, one assertion a side.
fn assert_border(got: Border, expected: Border) {
    assert_eq!(got.left, expected.left, "left of {got:?}");
    assert_eq!(got.right, expected.right, "right of {got:?}");
    assert_eq!(got.top, expected.top, "top of {got:?}");
    assert_eq!(got.bottom, expected.bottom, "bottom of {got:?}");
}

/// Every page of the print fixture, described with the border its sample
/// gives, is the record `PRINT_FIXTURE` pins for it, field by field. The
/// fixture's doc says what each page separates; cargo-mutants mutating this
/// crate runs only this crate's tests, so this is the copy of the pin that
/// guards the code here.
#[test]
fn the_moved_code_describes_the_print_fixture_as_pinned() {
    let pages = fixture_pages();
    assert_eq!(pages.len(), PRINT_FIXTURE.len(), "one record per page");
    let border = common_border(&pages);
    assert_border(
        border,
        Border {
            left: 6,
            right: 6,
            top: 5,
            bottom: 5,
        },
    );
    for (i, (page, pinned)) in pages.iter().zip(&PRINT_FIXTURE).enumerate() {
        let raw = decode_luma(&page.bytes).unwrap_or_else(|e| panic!("page {i} decodes: {e}"));
        let got = describe_page(&raw, border);
        assert_eq!(got.width, pinned.width, "page {i}'s width");
        assert_eq!(got.height, pinned.height, "page {i}'s height");
        assert_eq!(got.hash.0, pinned.hash, "page {i}'s hash");
        assert_eq!(
            got.halves.map(|(left, right)| (left.0, right.0)),
            pinned.halves,
            "page {i}'s halves"
        );
    }

    let joined = joined_prints(&pages);
    assert_eq!(
        joined.len(),
        PRINT_FIXTURE.len(),
        "no run, so a page per entry"
    );
    for (i, (got, want)) in joined.iter().zip(&PRINT_FIXTURE).enumerate() {
        assert_eq!(got.entries, 1, "page {i}'s entries under the join");
        assert_eq!(pinned(got), *want, "page {i} under the join");
    }
}

/// C′ assembled in memory gives each page the record `STRIP_FIXTURE` pins,
/// entries included. The CLI's measured print made the pin, so the functions
/// here print what was measured; cargo-mutants mutating this crate runs only
/// this crate's tests, so this is the copy of the pin that guards them.
#[test]
fn the_moved_join_describes_the_strip_fixture_as_pinned() {
    let actual: Vec<PinnedJoin> = joined_prints(&strip_pages())
        .iter()
        .map(|page| PinnedJoin {
            entries: page.entries,
            print: pinned(page),
        })
        .collect();
    assert_strip_fixture("C′ in memory", &actual);
}

/// A near-equal height is two pages printed apart, not one cut into strips,
/// whether or not the band repeats and whatever drops near-equal elsewhere.
#[test]
fn two_whole_spreads_the_second_a_few_rows_shorter_do_not_join() {
    let none: Vec<Range<usize>> = vec![];
    let (portrait, spread, shorter) = ((3000, 4500), (6038, 4500), (6038, 4488));
    assert_eq!(
        tight_strip_runs(&[portrait, spread, shorter, portrait]),
        none,
        "HxH v26"
    );
    assert_eq!(
        tight_strip_runs(&[portrait, (3000, 4490), spread, shorter, portrait]),
        none,
        "a near-equal drop at 4500 elsewhere"
    );
    assert_eq!(
        tight_strip_runs(&[spread, spread, shorter]),
        none,
        "the band repeated"
    );
}

#[test]
fn a_band_its_repeat_and_a_markedly_shorter_tail_join() {
    assert_eq!(
        tight_strip_runs(&[(2228, 1500), (2228, 1500), (2228, 200)]),
        vec![0..3]
    );
    let none: Vec<Range<usize>> = vec![];
    let band = (2000, 1500);
    assert_eq!(
        tight_strip_runs(&[band, band, (2000, 1350)]),
        vec![0..3],
        "nine tenths as tall is markedly shorter"
    );
    assert_eq!(
        tight_strip_runs(&[band, band, (2000, 1351)]),
        none,
        "a row more is not"
    );
    assert_eq!(
        tight_strip_runs(&[(2228, 1500), (2228, 1500), (1000, 200)]),
        none,
        "a tail of another width"
    );
}

/// A band reads as a spread, as `describe_page` splits an image wider than
/// tall; a square image is a whole page, however it repeats and whatever
/// follows it.
#[test]
fn a_square_image_is_no_band() {
    let none: Vec<Range<usize>> = vec![];
    assert_eq!(
        tight_strip_runs(&[(1500, 1500), (1500, 1500), (1500, 200)]),
        none,
        "square, repeated, then cut"
    );
    assert_eq!(
        tight_strip_runs(&[(1501, 1500), (1501, 1500), (1501, 200)]),
        vec![0..3],
        "a column wider is a band"
    );
}

/// An entry is in one run at most, which `units` takes as given: a tail
/// joined to its band starts no run, even when it is wider than tall and
/// repeats.
#[test]
fn a_joined_tail_starts_no_run_of_its_own() {
    let (band, tail) = ((2228, 1500), (2228, 600));
    assert_eq!(
        tight_strip_runs(&[band, band, tail, tail, (2228, 100)]),
        vec![0..3]
    );
}

/// A source that cuts at a fixed height cuts other images at it too, so a
/// band with no repeat is vouched for by its height being cut elsewhere, by
/// an image of any width or shape.
#[test]
fn a_band_with_no_repeat_joins_when_its_height_is_cut_elsewhere() {
    assert_eq!(
        tight_strip_runs(&[(1067, 1500), (1067, 100), (2133, 1500), (2133, 100)]),
        vec![2..4],
        "a portrait cut at 1500 vouches for a spread cut at 1500"
    );
    let (band, tail) = ((2228, 1500), (2228, 200));
    assert_eq!(
        tight_strip_runs(&[band, band, tail, (2507, 1500), (2507, 1293)]),
        vec![0..3, 3..5],
        "an illustration's tail at 1293 of 1500"
    );
}

/// Without a repeat or a cut elsewhere, a shorter image after a landscape one
/// is as likely a banner after a page as the tail of one.
#[test]
fn a_band_with_no_repeat_whose_height_is_cut_nowhere_else_does_not_join() {
    let none: Vec<Range<usize>> = vec![];
    assert_eq!(
        tight_strip_runs(&[(1568, 1145), (1568, 563)]),
        none,
        "a spread, then a banner"
    );
    assert_eq!(
        tight_strip_runs(&[(1125, 1500), (1125, 500), (1125, 404)]),
        none,
        "an ad's tail, then a banner"
    );
    assert_eq!(
        tight_strip_runs(&[(1000, 1145), (1000, 1140), (1568, 1145), (1568, 563)]),
        none,
        "a near-equal drop at 1145 elsewhere is no cut"
    );
    assert_eq!(
        tight_strip_runs(&[(1000, 1500), (900, 100), (2133, 1500), (2133, 100)]),
        none,
        "a drop to another width is no cut"
    );
}

/// At the cap a run joins, and a pixel over it, it does not: the same shape
/// a band shorter joins, so only the cap refuses it.
#[test]
fn a_run_joins_at_the_pixel_cap_and_not_a_pixel_over() {
    assert_eq!(STRIP_RUN_PIXELS, 67_108_864);
    let none: Vec<Range<usize>> = vec![];
    let at_cap = [vec![(4096, 2000); 8], vec![(4096, 384)]].concat();
    assert_eq!(tight_strip_runs(&at_cap), vec![0..9], "at the cap");
    let over = [vec![(1613, 1600); 26], vec![(1613, 5)]].concat();
    assert_eq!(tight_strip_runs(&over), none, "a pixel over the cap");
    let under = [vec![(1613, 1600); 25], vec![(1613, 5)]].concat();
    assert_eq!(tight_strip_runs(&under), vec![0..26], "a band shorter");
}

/// A run over the cap is refused as any run the rule refuses: each entry
/// stays a page of its own, and the scan goes on after the band's repeats.
#[test]
fn a_run_far_over_the_cap_leaves_each_entry_a_page_and_the_scan_goes_on() {
    let sizes = [
        vec![(100, 50); 20_000],
        vec![(100, 10), (96, 128)],
        vec![(2228, 1500); 2],
        vec![(2228, 200)],
    ]
    .concat();
    assert_eq!(tight_strip_runs(&sizes), vec![20_002..20_005]);
}

/// Summed in `u32`, these pixels would wrap to under the cap.
#[test]
fn a_runs_pixels_are_summed_past_u32() {
    let none: Vec<Range<usize>> = vec![];
    assert_eq!(
        tight_strip_runs(&[(65_536, 65_535), (65_536, 65_535), (65_536, 100)]),
        none
    );
}

/// A run's parts and its joined page are held at once, a byte a pixel each.
#[test]
fn a_runs_decoded_bytes_are_twice_its_pixels() {
    let at_cap = [vec![(4096, 2000); 8], vec![(4096, 384)]].concat();
    assert_eq!(strip_run_bytes(&at_cap), 1 << 27, "the run at the cap");
    assert_eq!(
        strip_run_bytes(&[(400, 200), (400, 200), (400, 80)]),
        384_000
    );
    assert_eq!(
        strip_run_bytes(&[(u32::MAX, u32::MAX); 3]),
        usize::MAX,
        "a run past usize"
    );
}

#[test]
fn a_joined_strip_stacks_its_parts_in_order() {
    let flat = |height, value| GrayImage::from_fn(4, height, |_, _| Luma([value]));
    let joined = join_strip(&[flat(3, 10), flat(3, 20), flat(1, 30)]);
    assert_eq!(joined.dimensions(), (4, 7));
    assert_eq!(
        [
            joined.get_pixel(0, 2).0[0],
            joined.get_pixel(0, 3).0[0],
            joined.get_pixel(3, 6).0[0]
        ],
        [10, 20, 30]
    );
}

#[test]
fn a_sampled_entry_inside_a_run_measures_the_joined_page_once() {
    assert_eq!(
        sampled_pages(26, &[]),
        border_sample(26).collect::<Vec<_>>()
    );
    assert_eq!(
        sampled_pages(26, std::slice::from_ref(&(1..4))),
        vec![0, 1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22]
    );
    assert_eq!(
        sampled_pages(24, std::slice::from_ref(&(2..5))),
        vec![0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20]
    );
}

/// 26 pages step by two; 25 do too, where a step of the count over thirteen
/// gives one and the count over twelve rounded up gives three; under 24 pages
/// every page is sampled, and a step of zero would panic.
#[test]
fn border_sample_steps_by_a_twelfth_of_the_count_from_the_first() {
    let evens = [0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24];
    assert_eq!(border_sample(26).collect::<Vec<_>>(), evens, "26 pages");
    assert_eq!(border_sample(25).collect::<Vec<_>>(), evens, "25 pages");
    assert_eq!(
        border_sample(11).collect::<Vec<_>>(),
        (0..11).collect::<Vec<_>>(),
        "11 pages"
    );
    assert_eq!(border_sample(0).count(), 0, "no pages");
}

/// Twelve pages, each measured, and twelve is even, so the median has two
/// middle values to choose from. Half the pages carry bars of 4 a side and 10
/// above and below, half 8 and 14, so the upper middle, the lower middle and
/// their average give three different borders. The CLI pins the same pages
/// through its `common_border`.
#[test]
fn median_border_takes_the_upper_middle_of_an_even_sample() {
    let pages = print_pages(12, |i| {
        if i % 2 == 0 {
            [4, 4, 10, 10]
        } else {
            [8, 8, 14, 14]
        }
    });
    let seen: Vec<Border> = pages
        .iter()
        .map(|page| flat_border(&decode_luma(&page.bytes).expect("a print page decodes")))
        .collect();
    assert_border(
        median_border(&seen),
        Border {
            left: 8,
            right: 8,
            top: 14,
            bottom: 14,
        },
    );
}

/// A file none of whose sampled pages decoded has no border to take off.
#[test]
fn median_border_of_no_measurement_is_no_border() {
    assert_border(median_border(&[]), Border::default());
}

/// Twenty-five pages, where a step of the page count over twelve rounded
/// down (2), over thirteen (1) and over twelve rounded up (3) sample three
/// different sets. Pages `6k` have no bars, the other even pages 6, pages
/// `6k + 3` 10 and the rest 2, so the three steps give medians of 6, 2 and
/// 0. The CLI pins the same pages.
#[test]
fn common_border_samples_at_a_step_of_the_count_over_twelve_rounded_down() {
    let pages = print_pages(25, |i| match i % 6 {
        0 => [0; 4],
        2 | 4 => [6; 4],
        3 => [10; 4],
        _ => [2; 4],
    });
    assert_border(
        common_border(&pages),
        Border {
            left: 6,
            right: 6,
            top: 6,
            bottom: 6,
        },
    );
}

/// A portrait page. Every word differs from every other here and in
/// [`landscape`], so a field read into its neighbour's place cannot read back
/// equal.
fn portrait() -> PagePrint {
    PagePrint {
        width: 1200,
        height: 1800,
        hash: PageHash([
            0x0123_4567_89AB_CDEF,
            0x1122_3344_5566_7788,
            0x99AA_BBCC_DDEE_FF00,
            0x0F1E_2D3C_4B5A_6978,
        ]),
        halves: None,
        entries: 1,
    }
}

/// A landscape page with its halves.
fn landscape() -> PagePrint {
    PagePrint {
        width: 2400,
        height: 1700,
        hash: PageHash([
            0xF0E1_D2C3_B4A5_9687,
            0x8877_6655_4433_2211,
            0x00FF_EEDD_CCBB_AA99,
            0x7869_5A4B_3C2D_1E0F,
        ]),
        halves: Some((
            PageHash([
                0x1357_9BDF_0246_8ACE,
                0x2468_ACE0_1357_9BDF,
                0x3579_BDF1_2468_ACE0,
                0x468A_CE02_3579_BDF1,
            ]),
            PageHash([
                0x579B_DF13_468A_CE02,
                0x68AC_E024_579B_DF13,
                0x79BD_F135_68AC_E024,
                0x8ACE_0246_79BD_F135,
            ]),
        )),
        entries: 1,
    }
}

/// A page not decoded, one hashed and one hashed with halves come back in
/// their places, each record the length its tag says.
#[test]
fn a_blob_reads_back_page_for_page() {
    let pages = [None, Some(portrait()), Some(landscape())];
    let blob = encode(&pages);
    assert_eq!(
        blob.len(),
        1 + 41 + 105,
        "a tag; a tag, two sizes and a hash; and two more hashes"
    );
    assert_eq!(blob[0], 0, "the first record's tag");
    assert_eq!(blob[1], 1, "the second record's tag");
    assert_eq!(blob[42], 2, "the third record's tag");
    assert_eq!(blob[2..6], 1200u32.to_le_bytes(), "a width, little-endian");
    assert_eq!(
        blob[6..10],
        1800u32.to_le_bytes(),
        "a height after its width"
    );
    assert_eq!(
        blob[10..18],
        0x0123_4567_89AB_CDEFu64.to_le_bytes(),
        "a hash's first word, little-endian"
    );
    assert_eq!(
        blob[83..91],
        0x1357_9BDF_0246_8ACEu64.to_le_bytes(),
        "the left half's first word, after the whole page's hash"
    );

    let back = decode(&blob).expect("the blob reads back");
    assert_eq!(back.len(), pages.len(), "one page per record");
    for (i, (got, put)) in back.iter().zip(&pages).enumerate() {
        assert_eq!(got, put, "page {i}");
    }
}

/// A blob that ends inside its last record, and one whose first tag is none
/// of the four, are each refused rather than read as fewer pages.
#[test]
fn a_cut_or_unknown_blob_is_refused() {
    let blob = encode(&[None, Some(portrait()), Some(landscape())]);
    assert!(
        decode(&blob[..blob.len() - 1]).is_err(),
        "a blob less its last byte"
    );
    let mut unknown = blob.clone();
    unknown[0] = 4;
    assert!(decode(&unknown).is_err(), "a first tag of 4");
}

/// A joined page is its print's record, then a continuation per further
/// entry, so the blob keeps a record per archive entry; each page reads back
/// with the entries it spans.
#[test]
fn a_joined_page_is_one_record_and_a_continuation_per_further_entry() {
    let joined = PagePrint {
        entries: 3,
        ..portrait()
    };
    let pages = [Some(joined), Some(landscape())];
    let blob = encode(&pages);
    assert_eq!(
        blob.len(),
        41 + 2 + 105,
        "a print, two continuations, then a print with halves"
    );
    assert_eq!(blob[0], 1, "the joined page's record");
    assert_eq!(blob[41..43], [3, 3], "a continuation per further entry");
    assert_eq!(
        blob[43], 2,
        "the next page's record, after the continuations"
    );

    let back = decode(&blob).expect("the blob reads back");
    assert_eq!(back.len(), 2, "one page per print");
    assert_eq!(back[0], Some(joined), "the joined page, with its entries");
    assert_eq!(back[1], Some(landscape()), "the page after it");
    assert_eq!(entry_count(&back), 4, "an entry per record");
    assert_eq!(
        entry_count(&[None, Some(joined)]),
        4,
        "a page not decoded is one entry"
    );

    let claims_none = [Some(PagePrint {
        entries: 0,
        ..portrait()
    })];
    assert_eq!(
        (entry_count(&claims_none), encode(&claims_none).len()),
        (1, 41),
        "a print claiming no entry is one record, and counts one"
    );
}

/// A continuation adds an entry to the page before it, so one with no print
/// before it, first or after a page not decoded, is refused, naming the record.
#[test]
fn a_continuation_with_no_print_before_it_is_refused() {
    for (blob, record) in [(vec![3], 0), (vec![0, 3], 1)] {
        let error = decode(&blob).expect_err("a continuation follows no print");
        assert!(
            error.contains(&format!("record {record}: a continuation follows no print")),
            "{blob:?}: {error}"
        );
    }
}

/// A file with no run is stored byte for byte as the layout without
/// continuations stored it, so a blob changes only where a run is joined. The
/// bytes here are built from that layout's tags and fields, not by `encode`.
#[test]
fn a_file_with_no_run_encodes_as_version_1_did() {
    fn hash(blob: &mut Vec<u8>, words: [u64; 4]) {
        for word in words {
            blob.extend_from_slice(&word.to_le_bytes());
        }
    }
    let (portrait, landscape) = (portrait(), landscape());
    let mut want = vec![0];
    want.push(1);
    want.extend_from_slice(&1200u32.to_le_bytes());
    want.extend_from_slice(&1800u32.to_le_bytes());
    hash(&mut want, portrait.hash.0);
    want.push(2);
    want.extend_from_slice(&2400u32.to_le_bytes());
    want.extend_from_slice(&1700u32.to_le_bytes());
    hash(&mut want, landscape.hash.0);
    let (left, right) = landscape.halves.expect("a landscape page has halves");
    hash(&mut want, left.0);
    hash(&mut want, right.0);
    assert_eq!(encode(&[None, Some(portrait), Some(landscape)]), want);
}

/// A border that would swallow an axis leaves the page whole, each axis tried
/// on its own: a guard that needed both to collapse would hand back a page of
/// no width, or of no height, for the other.
#[test]
fn a_border_that_swallows_one_axis_leaves_the_page_whole() {
    let page = GrayImage::from_pixel(40, 30, image::Luma([128]));
    for swallowing in [
        Border {
            left: 25,
            right: 15,
            top: 0,
            bottom: 0,
        },
        Border {
            left: 0,
            right: 0,
            top: 20,
            bottom: 10,
        },
    ] {
        assert_eq!(
            crop(&page, swallowing).dimensions(),
            (40, 30),
            "{swallowing:?} leaves nothing, so nothing is taken"
        );
    }
}

/// A page too small to measure is left alone, and eight pixels is where
/// that starts. Below it the quarter-per-side cap is one pixel or zero and
/// the scan reduces to noise; the guard exists so a thumbnail or a spacer
/// image cannot report a border and have a quarter of itself removed.
///
/// Both sides of the threshold have to be asserted. Seven alone cannot see
/// the difference between `< 8` and `<= 8`, and eight alone cannot see the
/// guard deleted — and each axis needs its own case, because either one being
/// small is enough to stop the measurement. The CLI pins the same pages.
#[test]
fn a_page_under_eight_pixels_on_either_axis_reports_no_border() {
    let blank = |w, h| GrayImage::from_fn(w, h, |_, _| image::Luma([255u8]));

    // Uniformly white, so every line is flat and the scan would run to its
    // cap on all four sides if it ran at all.
    assert_eq!(flat_border(&blank(7, 20)), Border::default(), "7 wide");
    assert_eq!(flat_border(&blank(20, 7)), Border::default(), "7 tall");

    // At eight it measures, and what it finds is the cap on each side.
    assert_eq!(
        flat_border(&blank(8, 20)),
        Border {
            left: 2,
            right: 2,
            top: 5,
            bottom: 5,
        },
        "8 wide is measured, a quarter per side"
    );
    assert_eq!(
        flat_border(&blank(20, 8)),
        Border {
            left: 5,
            right: 5,
            top: 2,
            bottom: 2,
        },
        "8 tall is measured, a quarter per side"
    );
}
