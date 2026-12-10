use std::ops::Range;

use image::{GrayImage, Luma};
use taiyaku_read::test_support::{print_fixture_pages, print_page};
use taiyaku_serve::fingerprint::{border_sample, fingerprint};

use super::*;
use crate::fingerprint::tests::{assert_describes_the_print_fixture, encoded};

/// A print-fixture page as encoded PNG: `print_page`'s art is about half
/// below 128 in every line, so its ink box is its art box.
fn page(index: u32, size: (u32, u32), bars: [u32; 4], seed: u32) -> Page {
    Page {
        name: format!("p{index:02}.png"),
        bytes: print_page(size.0, size.1, bars, seed),
    }
}

/// 100x100 white, black over `columns` by `rows`, and `dot` at (5, 50).
fn block(columns: Range<u32>, rows: Range<u32>, dot: u8) -> GrayImage {
    GrayImage::from_fn(100, 100, |x, y| {
        Luma([if columns.contains(&x) && rows.contains(&y) {
            0
        } else if (x, y) == (5, 50) {
            dot
        } else {
            255
        }])
    })
}

#[test]
fn a_run_of_strips_ending_in_a_shorter_remnant_is_one_page() {
    let (s, r, p) = ((2228, 1500), (2228, 200), (800, 1200));
    assert_eq!(strip_runs(&[s, s, r, p]), vec![0..3]);
    assert_eq!(strip_runs(&[s, r, s, s, r]), vec![0..2, 2..5]);
    assert_eq!(
        strip_runs(&[(2228, 1500), (2000, 1500), (2000, 200)]),
        vec![1..3]
    );
}

/// A run of full spreads is how a volume of spreads reads too, so only a
/// shorter last image marks one page cut into strips.
#[test]
fn a_run_without_a_shorter_last_image_is_left_alone() {
    let none: Vec<Range<usize>> = vec![];
    let s = (2228, 1500);
    assert_eq!(strip_runs(&[s, s, s]), none, "Go-Toubun v04's spreads");
    assert_eq!(strip_runs(&[s, s, (2228, 1800)]), none);
    assert_eq!(
        strip_runs(&[(1000, 1500), (1000, 200)]),
        none,
        "first not wider than tall"
    );
    assert_eq!(
        strip_runs(&[(1500, 1500), (1500, 200)]),
        none,
        "square is not wider"
    );
}

/// A and B keep the rule they were measured with, so their recorded results
/// stand; it joins what the tightened rule refuses.
#[test]
fn a_and_b_keep_the_rule_they_were_measured_with() {
    let (portrait, spread) = ((3000, 4500), (6038, 4500));
    assert_eq!(
        strip_runs(&[portrait, spread, (6038, 4488), portrait]),
        vec![1..3]
    );
    assert_eq!(strip_runs(&[(1568, 1145), (1568, 563)]), vec![0..2]);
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
fn the_ink_box_is_the_rows_and_columns_with_one_percent_of_pixels_below_128() {
    assert_eq!(
        ink_border(&block(20..80, 10..90, 255)),
        Border {
            left: 20,
            right: 20,
            top: 10,
            bottom: 10
        }
    );
    assert_eq!(
        ink_border(&block(20..80, 10..90, 0)).left,
        5,
        "1 of 100 in column 5 is 1%"
    );
    assert_eq!(
        ink_border(&block(20..80, 10..90, 128)).left,
        20,
        "128 is not ink"
    );
}

#[test]
fn a_page_without_an_ink_box_wider_and_taller_than_8_keeps_its_size() {
    let white = GrayImage::from_fn(100, 100, |_, _| Luma([255]));
    assert_eq!(ink_border(&white), Border::default());
    assert_eq!(
        ink_border(&block(20..29, 10..90, 255)),
        Border::default(),
        "last column 28 = 20 + 8"
    );
    assert_eq!(
        ink_border(&block(20..30, 10..90, 255)),
        Border {
            left: 20,
            right: 70,
            top: 10,
            bottom: 10
        }
    );
    assert_eq!(
        ink_border(&block(20..80, 10..19, 255)),
        Border::default(),
        "last row 18 = 10 + 8"
    );
    assert_eq!(
        ink_border(&block(20..80, 10..20, 255)),
        Border {
            left: 20,
            right: 20,
            top: 10,
            bottom: 80
        }
    );
}

#[test]
fn the_file_ink_box_is_each_sides_median_and_stays_off_centre() {
    let b = |left, right| Border {
        left,
        right,
        top: 0,
        bottom: 0,
    };
    assert_eq!(median_ink_border(&[b(1, 9), b(3, 7), b(5, 5)]), b(3, 7));
    assert_eq!(
        median_ink_border(&[b(1, 9), b(3, 7)]),
        b(3, 9),
        "the upper middle, as median_border"
    );
    assert_eq!(median_ink_border(&[]), Border::default());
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

#[test]
fn each_print_is_chosen_by_its_name_and_an_unset_name_is_todays() {
    let names: Vec<&str> = Variant::ALL.iter().map(|v| v.name()).collect();
    assert_eq!(names, ["today", "a", "b", "c2"]);
    for variant in Variant::ALL {
        assert_eq!(Variant::chosen(Some(variant.name())), Ok(variant));
    }
    assert_eq!(Variant::chosen(None), Ok(Variant::Today));
}

#[test]
fn todays_print_and_the_join_alone_describe_the_print_fixture_as_pinned() {
    let pages: Vec<Page> = print_fixture_pages()
        .into_iter()
        .map(|(name, bytes)| Page { name, bytes })
        .collect();
    for variant in [Variant::Today, Variant::JoinOnly] {
        let described = describe_pages_as(&pages, variant).expect("every page decodes");
        assert!(
            described.iter().all(|page| page.entries == 1),
            "the fixture holds no strip run"
        );
        assert_describes_the_print_fixture(
            &format!("describe_pages_as(_, {})", variant.name()),
            &described,
        );
    }
}

/// The print fixture cannot tell a flat border from an ink box: its bars are
/// flat white and its art about half ink, so both measure the bars. A flat
/// black bar is flat and ink at once, so the two part here.
#[test]
fn the_join_alone_takes_a_flat_black_bar_off_as_todays_print_does() {
    let pages: Vec<Page> = (0..3)
        .map(|seed: u32| {
            let art = |x: u32, y: u32| {
                let level = (x * 7 + y * 31 + seed * 53) % 180;
                40 + u8::try_from(level).expect("under 180 fits u8")
            };
            let barred = GrayImage::from_fn(200, 300, |x, y| {
                Luma([if (20..180).contains(&x) { art(x, y) } else { 0 }])
            });
            encoded(&format!("p{seed:02}.png"), &barred)
        })
        .collect();
    let print = |variant| {
        describe_pages_as(&pages, variant)
            .expect("every page decodes")
            .iter()
            .map(|page| (page.width, page.height, page.hash))
            .collect::<Vec<_>>()
    };
    let today = print(Variant::Today);
    let sizes: Vec<(u32, u32)> = today.iter().map(|&(w, h, _)| (w, h)).collect();
    assert_eq!(sizes, [(160, 300); 3], "today takes the black bars off");
    assert_eq!(
        print(Variant::JoinOnly),
        today,
        "with no strip run, the join alone is today's print"
    );
    for variant in [Variant::InkPage, Variant::InkFile] {
        let widths: Vec<u32> = print(variant).iter().map(|&(w, _, _)| w).collect();
        assert_eq!(
            widths,
            [200; 3],
            "an ink box keeps a black bar, under {}",
            variant.name()
        );
    }
}

#[test]
fn a_strip_run_becomes_one_page_under_every_variant_but_today() {
    let mut pages = vec![
        page(0, (300, 200), [0; 4], 1),
        page(1, (300, 200), [0; 4], 2),
        page(2, (300, 50), [0; 4], 3),
    ];
    pages.extend((3..8).map(|i| page(i, (200, 300), [0; 4], i + 1)));

    let today = describe_pages_as(&pages, Variant::Today).expect("every page decodes");
    let entries: Vec<u32> = today.iter().map(|page| page.entries).collect();
    assert_eq!(entries, [1; 8]);

    for variant in [Variant::InkPage, Variant::InkFile, Variant::JoinOnly] {
        let described = describe_pages_as(&pages, variant).expect("every page decodes");
        let entries: Vec<u32> = described.iter().map(|page| page.entries).collect();
        assert_eq!(entries, [3, 1, 1, 1, 1, 1], "under {}", variant.name());
    }

    let joined = &describe_pages_as(&pages, Variant::JoinOnly).expect("every page decodes")[0];
    assert_eq!((joined.width, joined.height), (300, 450));
    let parts: Vec<GrayImage> = pages[..3]
        .iter()
        .map(|page| decode_luma(&page.bytes).expect("a fixture page decodes"))
        .collect();
    assert_eq!(
        joined.hash,
        fingerprint(&join_strip(&parts)),
        "the page is the three entries joined in order"
    );
}

#[test]
fn the_join_alone_reads_the_tightened_rule_and_a_and_b_the_measured_one() {
    let mut pages = vec![
        page(0, (300, 200), [0; 4], 1),
        page(1, (300, 150), [0; 4], 2),
    ];
    pages.extend((2..5).map(|i| page(i, (200, 300), [0; 4], i + 1)));
    let entries = |variant| -> Vec<u32> {
        describe_pages_as(&pages, variant)
            .expect("every page decodes")
            .iter()
            .map(|page| page.entries)
            .collect()
    };
    assert_eq!(
        entries(Variant::JoinOnly),
        [1; 5],
        "a lone band whose height is cut nowhere else"
    );
    for variant in [Variant::InkPage, Variant::InkFile] {
        assert_eq!(entries(variant), [2, 1, 1, 1], "under {}", variant.name());
    }
}

#[test]
fn ink_page_crops_each_page_to_its_own_box_and_ink_file_crops_every_page_alike() {
    let pages: Vec<Page> = [[10, 10, 10, 10], [30, 10, 10, 10], [50, 10, 10, 10]]
        .into_iter()
        .zip(0..)
        .map(|(bars, i)| page(i, (200, 300), bars, i))
        .collect();
    let sizes = |variant| -> Vec<(u32, u32)> {
        describe_pages_as(&pages, variant)
            .expect("every page decodes")
            .iter()
            .map(|page| (page.width, page.height))
            .collect()
    };
    assert_eq!(
        sizes(Variant::InkPage),
        [(180, 280), (160, 280), (140, 280)]
    );
    assert_eq!(sizes(Variant::InkFile), [(160, 280); 3]);
    assert_eq!(
        sizes(Variant::JoinOnly),
        [(140, 280); 3],
        "the evened-up flat border"
    );
    assert_eq!(sizes(Variant::Today), [(140, 280); 3]);
}

#[test]
fn an_undecodable_page_fails_the_member_under_every_variant() {
    let pages = vec![
        page(0, (200, 300), [0; 4], 0),
        Page {
            name: "p01.png".into(),
            bytes: b"not an image".to_vec(),
        },
        page(2, (200, 300), [0; 4], 2),
    ];
    for variant in Variant::ALL {
        let error = describe_pages_as(&pages, variant).expect_err("a page does not decode");
        assert!(
            error.contains("p01.png"),
            "under {}: {error}",
            variant.name()
        );
    }
}

/// The runs were cut on the header sizes, so pixels of another size would
/// join or crop a page the runs did not describe.
#[test]
fn a_page_whose_pixels_differ_from_its_header_size_fails() {
    let pages = [page(0, (200, 300), [0; 4], 0)];
    let error = decode_unit(&pages, &[(200, 299)]).expect_err("the sizes differ");
    assert!(error.contains("p00.png"), "{error}");
}
