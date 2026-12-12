use super::*;

/// A pixel coordinate `GrayImage::from_fn` hands `ink`'s closure.
///
/// # Panics
///
/// Panics if `v` exceeds `u16::MAX`. It cannot at `ink`'s call sites:
/// every `GrayImage::from_fn` call in this file passes a literal, small
/// width and height (the largest is 400x100, at the padded-page
/// fixture), so `v` is always under 400, far below `u16::MAX` — a
/// property of this file's fixtures, verified by inspection, not a
/// general bound on image dimensions.
fn coord16(v: u32) -> u16 {
    u16::try_from(v).expect("pixel coordinate exceeds u16::MAX")
}

/// Ink that varies both across the page and down it, so that no single line
/// of it reads as flat. A fixture whose content is uniform down a column
/// cannot tell a bar from artwork, which is the way these tests fail
/// silently rather than loudly. Never reaches 255, so white stays white.
fn ink(x: u32, y: u32) -> u8 {
    40 + u8::try_from((coord16(x) * 7 + coord16(y) * 31) % 180)
        .expect("value % 180 is always < 180, which fits u8")
}

/// A `Page` carrying `image` as encoded PNG, which is what the entry points
/// take: `common_border` and `describe_pages` both decode before measuring.
pub(crate) fn encoded(name: &str, image: &GrayImage) -> Page {
    let mut out = Cursor::new(Vec::new());
    image::DynamicImage::ImageLuma8(image.clone())
        .write_to(&mut out, image::ImageFormat::Png)
        .expect("a greyscale image encodes as PNG");
    Page {
        name: name.into(),
        bytes: out.into_inner(),
    }
}

/// A flat bar comes off; a margin with anything in it stays. The second half
/// is what separates this from an autocrop to the ink: that one moves with the
/// content, and this must not.
#[test]
fn a_uniform_bar_is_trimmed_and_a_varying_margin_is_not() {
    // 40 wide: 8 columns of flat white, 24 of content, 8 flat again.
    let letterboxed = GrayImage::from_fn(40, 20, |x, y| {
        let inside = (8..32).contains(&x);
        // Content must vary down the page as well as across it, or every
        // column is vertically flat and the trim cannot tell them apart.
        image::Luma([if inside { ink(x, y) } else { 255 }])
    });
    let trimmed = crop(&letterboxed, flat_border(&letterboxed));
    assert_eq!(trimmed.dimensions(), (24, 20), "flat bars should come off");

    // Same shape, but the left margin carries a mark. Nothing may be cropped,
    // because the margin is part of the artwork.
    let inked_margin = GrayImage::from_fn(40, 20, |x, y| {
        let inside = (8..32).contains(&x);
        let mark = x < 8 && y == 10;
        image::Luma([if mark {
            0
        } else if inside {
            ink(x, y)
        } else {
            255
        }])
    });
    // The right bar is still flat and may go; the inked left one may not.
    let kept = crop(&inked_margin, flat_border(&inked_margin));
    assert_eq!(kept.dimensions(), (32, 20));
    assert_eq!(
        kept.get_pixel(0, 10).0[0],
        0,
        "the inked left margin must survive"
    );

    // An entirely blank page must survive rather than collapse to nothing.
    let blank = GrayImage::from_fn(30, 20, |_, _| image::Luma([255]));
    let (w, h) = crop(&blank, flat_border(&blank)).dimensions();
    assert!(w > 0 && h > 0, "a blank page must not vanish");
}

/// The reason a letterbox trim must be symmetric, which is the whole point of
/// doing it at all.
///
/// Trimming a padded spread is only useful if the two pages inside it still
/// split down the middle afterwards. Detection alone does not give that: a
/// one-column scan seam at x=8 stops the left scan dead, so the two bars read
/// unequal, and cropping unequal amounts leaves the content off-centre and
/// the halves cut in the wrong place. Taking the larger of each opposing pair
/// from both sides keeps the split between the two pages.
#[test]
fn a_letterbox_comes_off_both_sides_equally_so_a_spread_still_splits_in_half() {
    // A padded spread, 400 wide: 40 flat columns, 320 of content, 40 flat.
    // The seam at x=8 is the real artifact — one column of scanner noise. It
    // has to vary *down* the column to register, because a column is judged
    // flat against its own top pixel rather than against white, so a uniform
    // off-white column would read as just another bar.
    let padded = GrayImage::from_fn(400, 100, |x, y| {
        let inside = (40..360).contains(&x);
        image::Luma([if inside {
            ink(x, y)
        } else if x == 8 {
            230 + (y % 20) as u8
        } else {
            255
        }])
    });

    // Detection on its own is lopsided: the seam truncates the left scan.
    let found = flat_border(&padded);
    assert_eq!(found.left, 8, "the seam stops the left scan early");
    assert_eq!(found.right, 40, "the right bar is measured correctly");

    // Symmetrising takes the larger of each opposing pair.
    let even = found.symmetric();
    assert_eq!((even.left, even.right), (40, 40));
    let vertical = found.top.max(found.bottom);
    assert_eq!((even.top, even.bottom), (vertical, vertical));

    // Which is the property that matters: the midpoint of the cropped page
    // still falls where the two pages of the spread meet.
    let trimmed = crop(&padded, even);
    assert_eq!(trimmed.dimensions(), (320, 100));
    assert_eq!(
        trimmed.width() / 2,
        160,
        "the split must land between the two pages"
    );

    // An already-even border is left exactly as it is.
    let square = Border {
        left: 5,
        right: 5,
        top: 2,
        bottom: 2,
    };
    assert_eq!(square.symmetric(), square);
}

/// A page too small to measure is left alone, and eight pixels is where
/// that starts. Below it the quarter-per-side cap is one pixel or zero and
/// the scan reduces to noise; the guard exists so a thumbnail or a spacer
/// image cannot report a border and have a quarter of itself removed.
///
/// Both sides of the threshold have to be asserted. Seven alone cannot
/// see the difference between `< 8` and `<= 8`, and eight alone cannot see
/// the guard deleted — and each axis needs its own case, because either one
/// being small is enough to stop the measurement.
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

/// No side gives up more than a quarter of the page, on any of the four.
///
/// The cap is what separates this from an autocrop to the ink: a page whose
/// margins are genuinely wide — a single panel floating in white — would
/// otherwise be trimmed to the panel, which is exactly the content-following
/// crop that adds variance rather than removing it.
///
/// Every one of the four scans has its own bound written out separately,
/// and each is a small piece of arithmetic on `w` or `h`. The other
/// letterbox fixtures in this module have bars narrower than the cap, so in
/// them no cap decides what comes off.
#[test]
fn no_side_gives_up_more_than_a_quarter_of_the_page() {
    // 40x40 with a 10x10 panel in the middle: fifteen flat lines on every
    // side, and a cap of ten. What comes off is the cap, not the fifteen.
    let framed = GrayImage::from_fn(40, 40, |x, y| {
        let panel = (15..25).contains(&x) && (15..25).contains(&y);
        image::Luma([if panel { ink(x, y) } else { 255 }])
    });

    assert_eq!(
        flat_border(&framed),
        Border {
            left: 10,
            right: 10,
            top: 10,
            bottom: 10,
        },
        "fifteen flat lines a side, but a quarter is the most that may go"
    );

    // And the page that survives it is half of each axis, not the panel.
    assert_eq!(crop(&framed, flat_border(&framed)).dimensions(), (20, 20));
}

/// A letterbox across the top and bottom is measured the same way as one
/// down the sides. Every other letterbox fixture in this module pads left and
/// right, because that is the shape the corpus has, so the horizontal scan
/// needs one of its own.
#[test]
fn a_letterbox_above_and_below_comes_off_the_same_way_as_one_at_the_sides() {
    // 60x40: eight flat rows at each end, content spanning the full width
    // between them, so nothing may come off the sides.
    let banded = GrayImage::from_fn(60, 40, |x, y| {
        let inside = (8..32).contains(&y);
        image::Luma([if inside { ink(x, y) } else { 255 }])
    });

    assert_eq!(
        flat_border(&banded),
        Border {
            left: 0,
            right: 0,
            top: 8,
            bottom: 8,
        },
    );
    assert_eq!(crop(&banded, flat_border(&banded)).dimensions(), (60, 24));
}

/// `crop` removes a border from both axes, and refuses one that would leave
/// nothing behind.
///
/// A page of zero width or height is worse than an uncropped one: every stage
/// after this resizes it to the hash grid.
#[test]
fn crop_takes_the_vertical_border_off_and_refuses_one_that_would_leave_nothing() {
    let page = GrayImage::from_fn(40, 40, |x, y| image::Luma([ink(x, y)]));

    // Three and two rather than a matching pair: with a matching pair, a crop
    // that started at `bottom` rather than `top` would still pass the first-row
    // check below.
    let vertical = Border {
        left: 0,
        right: 0,
        top: 3,
        bottom: 2,
    };
    let trimmed = crop(&page, vertical);
    assert_eq!(trimmed.dimensions(), (40, 35));
    assert_eq!(
        trimmed.get_pixel(0, 0).0[0],
        page.get_pixel(0, 3).0[0],
        "the crop starts below the top border, not at the top of the page"
    );

    // A border that would swallow an axis leaves the page whole, and each
    // axis has to be tried on its own: a guard that required *both* to
    // collapse would still return a zero-width page for one of them.
    for swallowing in [
        Border {
            left: 40,
            right: 0,
            top: 0,
            bottom: 0,
        },
        Border {
            left: 0,
            right: 0,
            top: 40,
            bottom: 0,
        },
    ] {
        assert_eq!(
            crop(&page, swallowing).dimensions(),
            (40, 40),
            "{swallowing:?} leaves nothing, so nothing is taken"
        );
    }

    // An absent border is not a crop at all.
    assert_eq!(crop(&page, Border::default()).dimensions(), (40, 40));
}

/// Page order is what the whole alignment is indexed by, so a partition that
/// loses or reorders indices would misalign an entire edition while looking
/// perfectly healthy. Both halves must come back in ascending order and
/// together account for every page exactly once.
#[test]
fn partitioning_by_size_keeps_every_page_exactly_once_and_in_order() {
    let small = 1024;
    let huge = LARGE_PAGE_BYTES + 1;
    let (parallel, alone) = partition_by_size(&[small, huge, small, huge, small]);

    assert_eq!(parallel, vec![0, 2, 4]);
    assert_eq!(alone, vec![1, 3]);

    // Exactly at the threshold counts as large: the bound is what protects
    // memory, so it should err towards caution.
    let (p, a) = partition_by_size(&[LARGE_PAGE_BYTES]);
    assert!(p.is_empty());
    assert_eq!(a, vec![0]);

    assert_eq!(partition_by_size(&[]), (vec![], vec![]));
}

/// The threshold is a memory bound, and the test has to be written in
/// page sizes rather than in the constant's own name.
///
/// `partition_by_size` above says everything about the rule except how big the
/// pages it sorts actually are, because it is written in terms of
/// `LARGE_PAGE_BYTES` and so agrees with the constant whatever it says. The two
/// ways `32 * 1024 * 1024` can be got wrong leave 1 MB and 33 KB — both of
/// which send ordinary manga pages down the one-at-a-time path, costing only
/// wall-clock, which nothing fails on.
#[test]
fn the_large_page_rule_keeps_ordinary_pages_parallel_and_archival_scans_alone() {
    // Three megabytes is the top of the ordinary range; a Color Walk page
    // is 430 MB, and twelve of those at once is the ten gigabytes the rule
    // exists to prevent.
    let (parallel, alone) = partition_by_size(&[3 * 1024 * 1024, 430 * 1024 * 1024]);
    assert_eq!(parallel, vec![0], "a 3 MB page decodes alongside others");
    assert_eq!(alone, vec![1], "a 430 MB page decodes on its own");

    // And the bound itself: twelve of these at once is 384 MB decoded.
    assert_eq!(LARGE_PAGE_BYTES, 32 * 1024 * 1024);
}

/// A page with enough structure to survive being resized to the hash grid.
fn textured_page() -> GrayImage {
    let mut x = 0x2545_F491_4F6C_DD1Du64;
    GrayImage::from_fn(200, 280, |_, _| {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        // 60..=179, so brightening cannot saturate and destroy the very
        // comparisons this is meant to preserve.
        image::Luma([60 + (x % 120) as u8])
    })
}

/// The point of a difference hash is that it encodes relationships between
/// regions rather than their absolute values, so the same artwork scanned
/// at a different exposure still hashes the same. Two editions never share
/// a gamma curve, so without this the whole approach fails.
#[test]
fn brightening_a_page_does_not_change_its_hash() {
    let page = textured_page();
    let brighter = GrayImage::from_fn(page.width(), page.height(), |x, y| {
        image::Luma([page.get_pixel(x, y).0[0].saturating_add(20)])
    });

    assert_eq!(fingerprint(&page), fingerprint(&brighter));
}

/// The member's letterbox is a median over sampled pages, and each of the
/// three decisions in that sentence is load-bearing.
///
/// The **median** is why a full-bleed cover cannot cancel the trim for the
/// whole volume — it reports no border, it is page zero, and page zero is
/// always sampled. A minimum would do exactly that.
///
/// The **sampling step** decides which pages get a vote, and getting it
/// wrong is invisible: the function still returns a border, still of a
/// plausible size, measured from the wrong pages.
#[test]
fn a_letterbox_is_the_median_of_sampled_pages_so_a_full_bleed_cover_cannot_cancel_it() {
    // Twenty-four pages, so the step is two and the twelve even ones are
    // sampled. Page zero is a full-bleed cover with no bars at all, the
    // other even pages carry ten pixels a side, and the odd ones carry
    // twenty. The sample is therefore eleven tens and one zero, median ten.
    // Every page would be that plus twelve twenties, median twenty; page
    // zero alone would be nothing.
    let pages: Vec<Page> = (0..24u32)
        .map(|index| {
            let bar = match index {
                0 => 0,
                even if even % 2 == 0 => 10,
                _ => 20,
            };
            let image = GrayImage::from_fn(100, 20, |x, y| {
                let inside = (bar..100 - bar).contains(&x);
                image::Luma([if inside { ink(x, y) } else { 255 }])
            });
            encoded(&format!("p{index:02}.png"), &image)
        })
        .collect();

    assert_eq!(
        common_border(&pages),
        Border {
            left: 10,
            right: 10,
            top: 0,
            bottom: 0,
        },
    );
}

/// Half hashes exist so a scanned spread can be matched against the two
/// single pages another edition holds, which fixes both the rule and the
/// split: wider than tall, cut down the middle.
///
/// A square page is not a spread. Neither is a portrait one. And a split
/// anywhere but the middle produces two hashes that match nothing, while
/// still being two hashes of the right type in the right place.
#[test]
fn only_a_page_wider_than_it_is_tall_gets_halves_and_they_split_at_its_middle() {
    // The two halves carry the same texture transposed, so each is dense in
    // both directions — no flat line, and so no border to confuse the
    // dimensions — while still being structurally different from each
    // other. Asserted below rather than assumed.
    let landscape = GrayImage::from_fn(120, 60, |x, y| {
        image::Luma([if x < 60 { ink(x, y) } else { ink(y, x) }])
    });
    let portrait = GrayImage::from_fn(60, 120, |x, y| image::Luma([ink(x, y)]));
    let square = GrayImage::from_fn(80, 80, |x, y| image::Luma([ink(x, y)]));

    let pages = [
        encoded("wide.png", &landscape),
        encoded("tall.png", &portrait),
        encoded("square.png", &square),
    ];
    let described = describe_pages(&pages).expect("all three decode");

    assert_eq!((described[0].width, described[0].height), (120, 60));
    assert_eq!(described[0].hash, fingerprint(&landscape));

    let left = image::imageops::crop_imm(&landscape, 0, 0, 60, 60).to_image();
    let right = image::imageops::crop_imm(&landscape, 60, 0, 60, 60).to_image();
    assert_ne!(
        fingerprint(&left),
        fingerprint(&right),
        "the halves must hash differently or nothing below this can fail"
    );
    assert_ne!(
        fingerprint(&left),
        fingerprint(&landscape),
        "a half must hash differently from the whole, for the same reason"
    );
    assert_eq!(
        described[0].halves,
        Some((fingerprint(&left), fingerprint(&right))),
        "the split is the midpoint, and the halves are in page order"
    );

    assert!(
        described[1].halves.is_none(),
        "a portrait page holds one page"
    );
    assert!(
        described[2].halves.is_none(),
        "a square page is not a spread"
    );
}

/// Distance is over the bits that *differ*, which is the whole content of
/// the word: `credits` prints this number for a person to read as "distance
/// 2" or "distance 99", and an or in place of the xor turns it into a count
/// of set bits — a number that rises with how dark two pages are rather
/// than with how unlike they are, and never reaches zero for a match.
#[test]
fn hamming_counts_the_bits_that_differ_and_nothing_else() {
    let hash = PageHash([u64::MAX, 0, 0xAAAA_AAAA_AAAA_AAAA, 1]);

    assert_eq!(hamming(hash, hash), 0, "a page is distance 0 from itself");
    assert_eq!(
        hamming(hash, PageHash([0; 4])),
        97,
        "64 bits, then none, then every other one, then one"
    );
    assert_eq!(
        hamming(hash, PageHash([0; 4])),
        hamming(PageHash([0; 4]), hash),
        "distance does not depend on which page is named first"
    );
}

/// What `describe_pages` gives for the print fixture, page by page, so a
/// second copy of this code can be held to it bit for bit. The fixture
/// separates the median from a minimum, a step of two from every page, the
/// evened-up border from the measured one, halves cut after the crop from
/// before it, a right half cut `mid` wide from one cut to the edge, and wider
/// from wider-or-equal; its hashes are pairwise distinct, so two pages swapped
/// cannot pass.
#[test]
fn pr1_describes_the_print_fixture_as_pinned() {
    use taiyaku_read::test_support::{PRINT_FIXTURE, TempDir, print_fixture_cbz};

    let dir = TempDir::new("print-fixture");
    let pages = taiyaku_read::read_edition(&[print_fixture_cbz(&dir)]).expect("the fixture reads");
    assert_eq!(pages.len(), PRINT_FIXTURE.len(), "one record per page");
    assert_eq!(
        common_border(&pages),
        Border {
            left: 6,
            right: 6,
            top: 5,
            bottom: 5,
        },
        "the median of pages 0, 2, …, 24, each pair evened up to its larger side"
    );

    assert_describes_the_print_fixture(
        "describe_pages",
        &describe_pages(&pages).expect("every page decodes"),
    );
}

/// Today's print is the server's, strip join and all, so it gives the strip
/// fixture's pinned records, entries included, read from an archive.
#[test]
fn todays_print_describes_the_strip_fixture_as_pinned() {
    use taiyaku_read::test_support::{TempDir, strip_fixture_cbz};

    let dir = TempDir::new("strip-fixture");
    let pages = taiyaku_read::read_edition(&[strip_fixture_cbz(&dir)]).expect("the fixture reads");
    assert_describes_the_strip_fixture(
        "describe_pages",
        &describe_pages(&pages).expect("every page decodes"),
    );
}

/// `page`'s print as the fixtures pin it, each hash as its four words.
pub(crate) fn pinned(page: &crate::cache::CachedPage) -> taiyaku_read::test_support::PinnedPrint {
    taiyaku_read::test_support::PinnedPrint {
        width: page.width,
        height: page.height,
        hash: page.hash.0,
        halves: page.halves.map(|(left, right)| (left.0, right.0)),
    }
}

/// Holds `described` to `STRIP_FIXTURE` page by page, entries included.
pub(crate) fn assert_describes_the_strip_fixture(
    what: &str,
    described: &[crate::cache::CachedPage],
) {
    use taiyaku_read::test_support::{PinnedJoin, assert_strip_fixture};

    let actual: Vec<PinnedJoin> = described
        .iter()
        .map(|page| PinnedJoin {
            entries: page.entries,
            print: pinned(page),
        })
        .collect();
    assert_strip_fixture(what, &actual);
}

/// Holds `described` to `PRINT_FIXTURE` page by page; a failure prints what
/// `what` gave as a literal to re-pin from, should the print change on purpose.
pub(crate) fn assert_describes_the_print_fixture(
    what: &str,
    described: &[crate::cache::CachedPage],
) {
    use taiyaku_read::test_support::{PRINT_FIXTURE, PinnedPrint};

    fn words(hash: [u64; 4]) -> String {
        let hex: Vec<String> = hash
            .iter()
            .map(|word| {
                let digits = format!("{word:016X}");
                let groups: Vec<&str> = (0..4).map(|k| &digits[k * 4..k * 4 + 4]).collect();
                format!("0x{}", groups.join("_"))
            })
            .collect();
        format!("[{}]", hex.join(", "))
    }

    let actual: Vec<PinnedPrint> = described.iter().map(pinned).collect();
    assert_eq!(actual.len(), PRINT_FIXTURE.len(), "one record per page");
    for (i, a) in actual.iter().enumerate() {
        for (j, b) in actual.iter().enumerate().skip(i + 1) {
            assert_ne!(
                a.hash, b.hash,
                "pages {i} and {j} hash alike, so swapping them could not fail"
            );
        }
    }

    let records: Vec<String> = actual
        .iter()
        .map(|page| {
            let halves = page.halves.map_or_else(
                || "None".to_string(),
                |(left, right)| format!("Some(({}, {}))", words(left), words(right)),
            );
            format!(
                "    PinnedPrint {{ width: {}, height: {}, hash: {}, halves: {halves} }},",
                page.width,
                page.height,
                words(page.hash)
            )
        })
        .collect();
    let literal = format!("[\n{}\n]", records.join("\n"));
    for (i, (got, pinned)) in actual.iter().zip(&PRINT_FIXTURE).enumerate() {
        assert_eq!(
            got.hash, pinned.hash,
            "page {i}'s hash; {what} gives:\n{literal}"
        );
        assert_eq!(
            got.width, pinned.width,
            "page {i}'s width; {what} gives:\n{literal}"
        );
        assert_eq!(
            got.height, pinned.height,
            "page {i}'s height; {what} gives:\n{literal}"
        );
        assert_eq!(
            got.halves, pinned.halves,
            "page {i}'s halves; {what} gives:\n{literal}"
        );
    }
}

/// The border of each side as `common_border` gives it, one assertion a side.
fn assert_border(pages: &[Page], expected: Border) {
    let got = common_border(pages);
    assert_eq!(got.left, expected.left, "left of {got:?}");
    assert_eq!(got.right, expected.right, "right of {got:?}");
    assert_eq!(got.top, expected.top, "top of {got:?}");
    assert_eq!(got.bottom, expected.bottom, "bottom of {got:?}");
}

/// Print-fixture pages, 96 by 128, page `i` carrying `bars(i)`.
fn print_pages(count: u32, bars: impl Fn(u32) -> [u32; 4]) -> Vec<Page> {
    (0..count)
        .map(|i| Page {
            name: format!("p{i:02}.png"),
            bytes: taiyaku_read::test_support::print_page(96, 128, bars(i), i),
        })
        .collect()
}

/// Twelve pages are sampled whole, and twelve is even, so the median has two
/// middle values to choose from. Half the pages carry bars of 4 a side and 10
/// above and below, half 8 and 14, so the upper middle, the lower middle and
/// their average give three different borders. Pinned as `common_border`
/// gives it, so a second copy of the code must choose the same middle.
#[test]
fn pr1_takes_the_upper_middle_of_an_even_sample() {
    let pages = print_pages(12, |i| {
        if i % 2 == 0 {
            [4, 4, 10, 10]
        } else {
            [8, 8, 14, 14]
        }
    });
    assert_border(
        &pages,
        Border {
            left: 8,
            right: 8,
            top: 14,
            bottom: 14,
        },
    );
}

/// Twenty-five pages, where a step of the page count over twelve rounded
/// down (2), over thirteen (1) and over twelve rounded up (3) sample three
/// different sets. Pages `6k` have no bars, the other even pages 6, pages
/// `6k + 3` 10 and the rest 2, so the three steps give medians of 6, 2 and
/// 0. Pinned as `common_border` gives it.
#[test]
fn pr1_samples_at_a_step_of_the_page_count_over_twelve_rounded_down() {
    let pages = print_pages(25, |i| match i % 6 {
        0 => [0; 4],
        2 | 4 => [6; 4],
        3 => [10; 4],
        _ => [2; 4],
    });
    assert_border(
        &pages,
        Border {
            left: 6,
            right: 6,
            top: 6,
            bottom: 6,
        },
    );
}
