use std::ops::Range;

use image::{GrayImage, Luma};
use taiyaku_core::PageHash;
use taiyaku_read::test_support::{
    STRIP_FIXTURE, print_fixture_pages, print_page, strip_fixture_pages,
};
use taiyaku_serve::fingerprint::{crop, fingerprint};

use super::*;
use crate::fingerprint::tests::{
    assert_describes_the_print_fixture, assert_describes_the_strip_fixture, encoded,
};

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

/// The pixel cap is the tightened rule's alone: A and B join a run far over
/// it, as the rule they were measured with does.
#[test]
fn the_measured_rule_keeps_no_cap() {
    let sizes = [vec![(100, 50); 20_000], vec![(100, 10)]].concat();
    assert_eq!(strip_runs(&sizes), vec![0..20_001]);
    let none: Vec<Range<usize>> = vec![];
    assert_eq!(tight_strip_runs(&sizes), none);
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

/// C′ as measured, held to the strip fixture page by page, so that every copy
/// of the join is held to the same records. The pinned hashes are pairwise
/// distinct, so two pages swapped cannot pass.
#[test]
fn the_measured_join_describes_the_strip_fixture_as_pinned() {
    for (i, a) in STRIP_FIXTURE.iter().enumerate() {
        for (j, b) in STRIP_FIXTURE.iter().enumerate().skip(i + 1) {
            assert_ne!(a.print.hash, b.print.hash, "pages {i} and {j} hash alike");
        }
    }
    let pages: Vec<Page> = strip_fixture_pages()
        .into_iter()
        .map(|(name, bytes)| Page { name, bytes })
        .collect();
    assert_describes_the_strip_fixture(
        "the measured JoinOnly",
        &describe_pages_as(&pages, Variant::JoinOnly).expect("every page decodes"),
    );
}

/// The print fixture cannot tell a flat border from an ink box: its bars are
/// flat white and its art about half ink, so both measure the bars. A flat
/// black bar is flat and ink at once, so the two part here.
#[test]
fn a_flat_black_bar_comes_off_under_the_flat_border_and_stays_under_an_ink_box() {
    let barred: Vec<GrayImage> = (0..3)
        .map(|seed: u32| {
            let art = |x: u32, y: u32| {
                let level = (x * 7 + y * 31 + seed * 53) % 180;
                40 + u8::try_from(level).expect("under 180 fits u8")
            };
            GrayImage::from_fn(200, 300, |x, y| {
                Luma([if (20..180).contains(&x) { art(x, y) } else { 0 }])
            })
        })
        .collect();
    let pages: Vec<Page> = (barred.iter().zip(0u32..))
        .map(|(page, seed)| encoded(&format!("p{seed:02}.png"), page))
        .collect();
    let bars = Border {
        left: 20,
        right: 20,
        top: 0,
        bottom: 0,
    };
    let art: Vec<(u32, u32, PageHash)> = barred
        .iter()
        .map(|page| (160, 300, fingerprint(&crop(page, bars))))
        .collect();
    let print = |variant| {
        describe_pages_as(&pages, variant)
            .expect("every page decodes")
            .iter()
            .map(|page| (page.width, page.height, page.hash))
            .collect::<Vec<_>>()
    };
    for variant in [Variant::Today, Variant::JoinOnly] {
        assert_eq!(
            print(variant),
            art,
            "{} takes the black bars off and hashes the art",
            variant.name()
        );
    }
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
fn a_strip_run_becomes_one_page_under_every_variant() {
    let mut pages = vec![
        page(0, (300, 200), [0; 4], 1),
        page(1, (300, 200), [0; 4], 2),
        page(2, (300, 50), [0; 4], 3),
    ];
    pages.extend((3..8).map(|i| page(i, (200, 300), [0; 4], i + 1)));

    for variant in Variant::ALL {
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

/// A unit described alone goes back in its place, since slots, runs and the
/// whole alignment are read from page order. The run's smallest part is the
/// threshold, so its unit alone is large and the units around it are not.
#[test]
fn a_large_unit_keeps_its_place_in_reading_order() {
    let mut pages = vec![page(0, (60, 90), [0; 4], 1)];
    pages.extend(
        [(300, 200), (300, 200), (300, 60)]
            .into_iter()
            .zip(1..)
            .map(|(size, i)| page(i, size, [0; 4], i + 1)),
    );
    pages.extend((4..6).map(|i| page(i, (60, 90), [0; 4], i + 1)));
    let large = (pages[1..4].iter().map(|page| page.bytes.len()).min()).expect("a run");
    let small = pages.iter().filter(|page| page.bytes.len() < large).count();
    assert_eq!(small, 3, "the fixture: only the run's parts are large");

    let in_order =
        describe_at(&pages, Variant::JoinOnly, LARGE_PAGE_BYTES).expect("every page decodes");
    let one_alone = describe_at(&pages, Variant::JoinOnly, large).expect("every page decodes");
    let entries: Vec<u32> = one_alone.iter().map(|page| page.entries).collect();
    assert_eq!(entries, [1, 3, 1, 1], "the joined unit in its place");
    let print = |pages: &[CachedPage]| -> Vec<(u32, u32, PageHash)> {
        pages
            .iter()
            .map(|page| (page.width, page.height, page.hash))
            .collect()
    };
    assert_eq!(
        print(&one_alone),
        print(&in_order),
        "each page prints alike whether its unit is described alone or in order"
    );
}

/// A unit goes alone by the bytes it holds at its largest, as the server's
/// read takes its lock: a page by its encoded bytes, and a strip run by what
/// its parts and joined page decode to, or its largest part where that is
/// more. A run's smallest form is two entries.
#[test]
fn a_unit_is_sized_by_its_largest_page_and_a_run_by_what_it_decodes_to() {
    let mut pages: Vec<Page> = [(300, 200), (300, 200), (300, 200), (300, 60)]
        .into_iter()
        .zip(0..)
        .map(|(size, i)| page(i, size, [0; 4], i + 1))
        .collect();
    let sizes: Vec<(u32, u32)> = (pages.iter())
        .map(|page| page_size(&page.bytes).expect("a header"))
        .collect();
    assert_eq!(sizes, [(300, 200), (300, 200), (300, 200), (300, 60)]);
    let encoded: Vec<usize> = pages.iter().map(|page| page.bytes.len()).collect();
    for (entry, bytes) in encoded.iter().enumerate() {
        assert!(
            *bytes < 120_000,
            "the fixture: entry {entry} encodes to {bytes}, under a 300x200 page's pixels doubled"
        );
    }

    assert_eq!(
        unit_bytes(&pages, &sizes, &(0..1)),
        encoded[0],
        "a page by its encoded bytes"
    );
    assert_eq!(
        unit_bytes(&pages, &sizes, &(2..4)),
        156_000,
        "a run of two by what it decodes to"
    );
    assert_eq!(
        unit_bytes(&pages, &sizes, &(1..4)),
        276_000,
        "a run of three by what it decodes to"
    );

    pages[2].bytes.resize(300_000, 0);
    assert_eq!(
        unit_bytes(&pages, &sizes, &(1..4)),
        300_000,
        "a run by its largest part where that is more"
    );
}

/// A JPEG XL page is read only through the decoding hooks, so a page sized
/// by another route than `decode_page`'s guess would fail the member.
#[test]
fn a_jpeg_xl_page_is_sized_from_its_header() {
    taiyaku_serve::jxl::register();
    let band: &[u8] = include_bytes!("../../../../taiyaku-serve/fixtures/jxl/band.jxl");
    assert_eq!(page_size(band), Ok((128, 96)), "band.jxl's header");
    let decoded = decode_luma(band).expect("the fixture decodes");
    assert_eq!(decoded.dimensions(), (128, 96), "the size it decodes to");
}
