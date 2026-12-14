use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Barrier, Condvar, Mutex, PoisonError, Weak, mpsc};
use std::time::{Duration, Instant};

use super::process::helpers_started;
use super::remembered::{Lasts, Remembered};
use super::*;
use crate::test_support::{
    Drawn, PdfFixture, TempDir, copy_pdf_fixture, drawn_on_main, pdf_fixture, pdf_fixtures,
    sha256_hex,
};
use crate::{
    Format, archive_page, for_each_member_page, median_page_height, member_entry, member_page,
    member_page_entries, member_page_names, member_page_sizes, member_pages, member_unread_entries,
    read_edition, reader_signature,
};

/// The page `page`, from 1, of `fixture`, read and decoded.
fn decoded(fixture: &PdfFixture, page: usize) -> image::DynamicImage {
    let read = member_page(&fixture.path, u32::try_from(page - 1).unwrap())
        .unwrap_or_else(|e| panic!("{}: page {page}: {e}", fixture.file));
    assert_eq!(read.name, page_names(fixture.pages.unwrap())[page - 1]);
    image::load_from_memory_with_format(&read.bytes, image::ImageFormat::Jpeg)
        .unwrap_or_else(|e| panic!("{}: page {page}: {e}", fixture.file))
}

/// Whether `got` is `want` give or take what JPEG moves a flat colour by.
fn near(got: [u8; 3], want: [u8; 3]) -> bool {
    got.iter().zip(want).all(|(&g, w)| g.abs_diff(w) <= 6)
}

/// The colour at the middle of `image`.
fn middle(image: &image::DynamicImage) -> [u8; 3] {
    let rgb = image.to_rgb8();
    rgb.get_pixel(rgb.width() / 2, rgb.height() / 2).0
}

/// The one page `drawn.tsv` records that no test draws: make.py's rule for
/// `fan-out-masks.pdf`, whose page 2 hayro draws mask by mask at the page's
/// size, far past nextest's slow mark in a debug build.
const NOT_DRAWN: (&str, usize) = ("fan-out-masks.pdf", 2);

/// Each fixture is the file `make.py` wrote: a fixture edited by hand, or
/// regenerated without its manifest, fails here rather than in a test that
/// leans on it.
#[test]
fn every_fixture_is_the_file_its_manifest_names() {
    let fixtures = pdf_fixtures();
    assert_eq!(fixtures.len(), 25, "{fixtures:?}");
    for fixture in fixtures {
        let bytes = std::fs::read(&fixture.path).unwrap();
        assert_eq!(sha256_hex(&bytes), fixture.sha256, "{}", fixture.file);
    }
}

/// Every page main drew but `NOT_DRAWN` is drawn to the same JPEG bytes, and
/// every page main refused is refused with the same sentence, so no reader
/// change moves a pixel or a refusal unseen. The bytes are the same at the
/// AVX2 and AVX-512 levels hayro's SIMD dispatch picks on the two CI
/// runners. Four threads read the pages, which keeps the test within
/// nextest's slow mark.
#[test]
fn every_fixture_page_is_the_jpeg_main_drew() {
    let fixtures = pdf_fixtures();
    let drawn = drawn_on_main();
    for fixture in &fixtures {
        if !["heavy.pdf", "slow.pdf"].contains(&fixture.file.as_str()) {
            assert!(
                drawn.iter().any(|(file, ..)| *file == fixture.file),
                "{}: no page in drawn.tsv",
                fixture.file
            );
        }
    }
    let (skipped, lines): (Vec<_>, Vec<_>) = drawn
        .into_iter()
        .partition(|(file, page, _)| (file.as_str(), *page) == NOT_DRAWN);
    let skipped: Vec<_> = skipped.iter().map(|(f, p, _)| (f.as_str(), *p)).collect();
    assert_eq!(skipped, [NOT_DRAWN]);
    let next = AtomicUsize::new(0);
    let failures: Vec<String> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..4)
            .map(|_| {
                scope.spawn(|| {
                    let mut failures = Vec::new();
                    while let Some((file, page, drawn)) =
                        lines.get(next.fetch_add(1, Ordering::Relaxed))
                    {
                        let path = &fixtures
                            .iter()
                            .find(|fixture| fixture.file == *file)
                            .unwrap_or_else(|| panic!("no PDF fixture {file}"))
                            .path;
                        let want = match drawn {
                            Drawn::Jpeg(sha) => Ok(sha.clone()),
                            Drawn::Refused(text) => Err(format!("{}: {text}", path.display())),
                        };
                        let got = member_page(path, u32::try_from(page - 1).unwrap())
                            .map(|read| sha256_hex(&read.bytes));
                        if got != want {
                            failures.push(format!("{file}: page {page}: {got:?}, main {want:?}"));
                        }
                    }
                    failures
                })
            })
            .collect();
        workers
            .into_iter()
            .flat_map(|worker| worker.join().unwrap())
            .collect()
    });
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    let mut read: Vec<&str> = lines.iter().map(|(file, ..)| file.as_str()).collect();
    read.sort_unstable();
    read.dedup();
    for file in read {
        let fixture = fixtures.iter().find(|fixture| fixture.file == file);
        let path = &fixture.expect("a fixture read above").path;
        assert!(helpers_started(path) >= 1, "{file}: read by no helper");
    }
}

/// Pages 1 and 3 of `heavy.pdf` and `slow.pdf` read at their manifest's
/// size and colour; page 2 of each is drawn only by the tests of the limits
/// it is made to reach.
#[test]
fn heavy_and_slow_read_at_their_manifest_sizes() {
    for file in ["heavy.pdf", "slow.pdf"] {
        let fixture = pdf_fixture(file);
        assert_eq!(member_pages(&fixture.path), Ok(3), "{file}");
        let pages: Vec<usize> = fixture.colours.iter().map(|&(page, _)| page).collect();
        assert_eq!(pages, [1, 3], "{file}");
        for &(page, colour) in &fixture.colours {
            let image = decoded(&fixture, page);
            let got = middle(&image);
            assert!(near(got, colour), "{file}: page {page}: {got:?}");
            let &(_, width, height) = fixture.sizes.iter().find(|size| size.0 == page).unwrap();
            assert_eq!(
                (image.width(), image.height()),
                (width, height),
                "{file}: page {page}"
            );
        }
    }
}

/// Page n is an image of page n, for every n: the order a PDF's page tree
/// gives is the order its pages are served in, whether the file is encrypted
/// with an owner password or not at all.
#[test]
fn page_n_is_an_image_of_page_n() {
    for file in ["colours.pdf", "owner-password.pdf"] {
        let fixture = pdf_fixture(file);
        let count = fixture.pages.unwrap();
        assert_eq!(
            member_pages(&fixture.path),
            Ok(u32::try_from(count).unwrap())
        );
        assert_eq!(member_page_names(&fixture.path), Ok(page_names(count)));
        for &(page, colour) in &fixture.colours {
            let got = middle(&decoded(&fixture, page));
            assert!(
                near(got, colour),
                "{file}: page {page}: {got:?} for {colour:?}"
            );
        }
        assert!(member_page(&fixture.path, u32::try_from(count).unwrap()).is_err());
    }
}

/// A page all of whose pixels are grey is stored as one channel; a page in
/// colour as three.
#[test]
fn a_grey_page_is_a_greyscale_jpeg() {
    let fixture = pdf_fixture("colours.pdf");
    for &(page, [r, g, b]) in &fixture.colours {
        let colour = decoded(&fixture, page).color();
        let want = if r == g && g == b {
            image::ColorType::L8
        } else {
            image::ColorType::Rgb8
        };
        assert_eq!(colour, want, "page {page}");
    }
}

/// Each page is served at the size `make.py` works out from the spec's rule
/// by a second hand: a page turned by `/Rotate` is as wide as its box is high,
/// a cropped page is its `CropBox`'s shape, an image page keeps its image's
/// pixels, and a page that paints anything is at least 2400 on its long edge.
#[test]
fn each_page_is_served_at_the_size_the_rule_gives() {
    for file in ["boxes.pdf", "sizes.pdf", "colours.pdf"] {
        let fixture = pdf_fixture(file);
        assert!(!fixture.sizes.is_empty(), "{file}");
        for &(page, width, height) in &fixture.sizes {
            let image = decoded(&fixture, page);
            assert_eq!(
                (image.width(), image.height()),
                (width, height),
                "{file}: page {page}"
            );
        }
    }
}

/// A page's height for `median_page_height` is the height it is served at,
/// found with nothing drawn.
#[test]
fn the_median_height_is_of_the_served_heights() {
    for file in ["boxes.pdf", "sizes.pdf"] {
        let fixture = pdf_fixture(file);
        let mut heights: Vec<u32> = fixture.sizes.iter().map(|&(_, _, h)| h).collect();
        heights.sort_unstable();
        assert_eq!(
            median_page_height(&fixture.path, Format::Pdf),
            Ok(heights.get(heights.len() / 2).copied()),
            "{file}"
        );
    }
}

/// The size rule's terms, each alone.
#[test]
fn the_long_edge_is_held_between_the_floor_and_the_ceiling() {
    let page = (360.0, 480.0);
    let image = |pixels_per_point: f64, area: f64| DrawnImage {
        pixels: 1,
        pixels_per_point,
        area,
    };
    let measure = |images, paints| Measure {
        images,
        paints,
        too_deep: false,
    };
    let whole = 360.0 * 480.0;
    // Nothing drawn: the floor.
    assert_eq!(long_edge(page, &measure(vec![], false)), FLOOR);
    // A page that paints: the vector size.
    assert_eq!(long_edge(page, &measure(vec![], true)), VECTOR);
    // An image keeps its pixels, over the vector size where it is denser.
    assert_eq!(
        long_edge(page, &measure(vec![image(6.25, whole)], true)),
        3000
    );
    // A quarter of the page counts; less does not.
    assert_eq!(
        long_edge(page, &measure(vec![image(6.25, whole / 4.0)], false)),
        3000
    );
    assert_eq!(
        long_edge(page, &measure(vec![image(6.25, whole / 4.0 - 1.0)], false)),
        FLOOR
    );
    // The densest large image sets it, never past the ceiling.
    assert_eq!(
        long_edge(
            page,
            &measure(vec![image(2.5, whole), image(5.0, whole)], false)
        ),
        2400
    );
    assert_eq!(
        long_edge(page, &measure(vec![image(100.0, whole)], false)),
        CEILING
    );
    assert_eq!(drawn_size((360.0, 480.0), 2000), (1500, 2000));
    assert_eq!(drawn_size((200.0, 100.0), 2400), (2400, 1200));
}

/// Names are numbered from 1, four digits wide or as wide as the count.
#[test]
fn page_names_are_padded_to_four_digits_or_the_count() {
    assert_eq!(page_names(2), ["page-0001.jpg", "page-0002.jpg"]);
    let many = page_names(12_345);
    assert_eq!(many[0], "page-00001.jpg");
    assert_eq!(many[12_344], "page-12345.jpg");
}

/// A page whose images declare more than the cap is refused before it is
/// drawn, alone, and the other pages read. The cap counts masks, whatever
/// their `/Subtype`; what a pattern, a Type 3 glyph (at each showing) or a
/// soft mask draws, inline images among it; an image drawn again once; a
/// size given twice at the larger; a CCITT image at the width hayro decodes
/// it at; and a JBIG2 or JPEG 2000 image at its codestream's size, or,
/// behind another filter, as over the cap where drawn.
#[test]
fn a_page_over_the_pixel_cap_is_refused_and_its_neighbours_read() {
    for file in [
        "over-cap.pdf",
        "hidden-images.pdf",
        "both-keys.pdf",
        "untyped-masks.pdf",
        "ccitt-columns.pdf",
        "hidden-inline.pdf",
        "codestreams.pdf",
        "chained-codestream.pdf",
        "inherited-resources.pdf",
    ] {
        let fixture = pdf_fixture(file);
        let count = u32::try_from(fixture.pages.unwrap()).unwrap();
        assert_eq!(member_pages(&fixture.path), Ok(count), "{file}");
        let document = backend()
            .open(std::fs::read(&fixture.path).unwrap())
            .unwrap();
        for &(page, ref text) in &fixture.refused_pages {
            // Measured first, so a page the cap lets through fails here
            // rather than being drawn: hayro draws some of these slowly.
            let measure = document.measure(page - 1);
            assert!(declared_pixels(&measure) > PIXEL_CAP, "{file}: page {page}");
            let error = member_page(&fixture.path, u32::try_from(page - 1).unwrap()).unwrap_err();
            assert_eq!(error, format!("{}: {text}", fixture.path.display()));
        }
        for &(page, colour) in &fixture.colours {
            let got = middle(&decoded(&fixture, page));
            assert!(near(got, colour), "{file}: page {page}: {got:?}");
        }
        for &(page, width, height) in &fixture.sizes {
            let got = decoded(&fixture, page);
            assert_eq!(
                (got.width(), got.height()),
                (width, height),
                "{file}: page {page}"
            );
        }
    }
}

/// A page whose content drawn through a tiling pattern or a soft mask comes
/// within reach of hayro's nesting limit is refused alone, with its own
/// sentence, whatever that content holds, and the other pages are not: a
/// chain of soft masks at the least depth that reaches, and a level short of
/// it, and a pattern met past the limit. Each chain fans out, so the one a
/// level short is measured in time only if each key is interpreted once,
/// and one reaching with a new key at each meeting is refused in time only
/// if `measure` interprets nothing more out of sight once within reach.
#[test]
fn a_page_nesting_within_reach_of_the_limit_is_refused_and_its_neighbours_read() {
    for file in ["fan-out-masks.pdf", "deep-nesting.pdf"] {
        let fixture = pdf_fixture(file);
        let count = fixture.pages.unwrap();
        assert_eq!(
            member_pages(&fixture.path),
            Ok(u32::try_from(count).unwrap()),
            "{file}"
        );
        let document = backend()
            .open(std::fs::read(&fixture.path).unwrap())
            .unwrap();
        assert!(!fixture.refused_pages.is_empty(), "{file}");
        for page in 1..=count {
            // Measured first, so a page let through fails here rather than
            // being drawn: hayro draws some of these slowly.
            let refused = fixture
                .refused_pages
                .iter()
                .find(|refused| refused.0 == page);
            let measure = document.measure(page - 1);
            assert_eq!(measure.too_deep, refused.is_some(), "{file}: page {page}");
            if let Some((_, text)) = refused {
                let error =
                    member_page(&fixture.path, u32::try_from(page - 1).unwrap()).unwrap_err();
                assert_eq!(error, format!("{}: {text}", fixture.path.display()));
            }
        }
        for &(page, colour) in &fixture.colours {
            let got = middle(&decoded(&fixture, page));
            assert!(near(got, colour), "{file}: page {page}: {got:?}");
        }
    }
}

/// JBIG2, JPEG 2000 and CCITT images whose dictionaries and data agree on
/// their size each count that size and read:
/// the cap's reading of a codestream or a fax refuses no ordinary scan.
#[test]
fn ordinary_coded_images_count_their_own_size_and_read() {
    let fixture = pdf_fixture("coded-images.pdf");
    assert_eq!(fixture.colours.len(), 3);
    for &(page, colour) in &fixture.colours {
        let image = decoded(&fixture, page);
        let got = middle(&image);
        assert!(near(got, colour), "page {page}: {got:?}");
        let &(_, width, height) = fixture.sizes.iter().find(|size| size.0 == page).unwrap();
        assert_eq!(
            (image.width(), image.height()),
            (width, height),
            "page {page}"
        );
    }
    let document = backend()
        .open(std::fs::read(&fixture.path).unwrap())
        .unwrap();
    assert_eq!(fixture.pixels.len(), 3);
    for &(page, pixels) in &fixture.pixels {
        let measure = document.measure(page - 1);
        assert_eq!(declared_pixels(&measure), pixels, "page {page}");
    }
}

/// Files that do not open are refused with their own sentence, by every call
/// that opens a member, and none panics: a file that needs a password, one cut
/// short, one with no pages, and one that is no PDF past its header.
#[test]
fn a_pdf_that_does_not_open_is_refused_with_its_reason() {
    let refused: Vec<PdfFixture> = pdf_fixtures()
        .into_iter()
        .filter(|fixture| fixture.refused.is_some())
        .collect();
    let files: Vec<&str> = refused.iter().map(|f| f.file.as_str()).collect();
    assert_eq!(
        files,
        [
            "cut-short.pdf",
            "no-pages.pdf",
            "not-a-pdf.pdf",
            "user-password.pdf"
        ]
    );
    for fixture in refused {
        let path = &fixture.path;
        let want = format!("{}: {}", path.display(), fixture.refused.unwrap());
        let calls = [
            ("member_pages", member_pages(path).map(|_| ())),
            ("member_page_names", member_page_names(path).map(|_| ())),
            ("member_page", member_page(path, 0).map(|_| ())),
            ("member_page_entries", member_page_entries(path).map(|_| ())),
            (
                "read_edition",
                read_edition(std::slice::from_ref(path)).map(|_| ()),
            ),
            (
                "median_page_height",
                median_page_height(path, Format::Pdf).map(|_| ()),
            ),
        ];
        for (call, got) in calls {
            assert_eq!(got, Err(want.clone()), "{}: {call}", fixture.file);
        }
    }
}

/// What a PDF answers beside its pages: every page drawn by a listing or a
/// walk as `member_page` draws it, no entries beside them, and no stored
/// sizes to sign.
#[test]
fn a_pdf_holds_its_pages_and_nothing_else() {
    let fixture = pdf_fixture("boxes.pdf");
    let path = &fixture.path;
    let pages: Vec<Page> = (0..2).map(|i| member_page(path, i).unwrap()).collect();
    let entries = member_page_entries(path).unwrap();
    let mut walked = Vec::new();
    for_each_member_page(path, &mut |entry, bytes| {
        walked.push((entry.clone(), bytes.to_vec()));
        Ok(())
    })
    .unwrap();
    for (index, page) in pages.iter().enumerate() {
        assert_eq!(entries[index].name, page.name);
        assert_eq!(entries[index].size, page.bytes.len() as u64);
        assert_eq!(entries[index].crc32, crc32fast::hash(&page.bytes));
        assert_eq!(walked[index], (entries[index].clone(), page.bytes.clone()));
    }
    let read = read_edition(std::slice::from_ref(path)).unwrap();
    assert_eq!(
        read.iter().map(|p| &p.bytes).collect::<Vec<_>>(),
        pages.iter().map(|p| &p.bytes).collect::<Vec<_>>()
    );
    assert_eq!(member_entry(path, "ComicInfo.xml"), Ok(None));
    assert_eq!(member_unread_entries(path), Ok(vec![]));
    assert_eq!(
        member_page_sizes(path),
        Err(format!(
            "{}: a PDF's pages have no stored size to sign",
            path.display()
        ))
    );
    assert!(archive_page(path, "page-0001.jpg").is_err());
}

/// Asked for an entry, a PDF answers from its leading bytes that it holds
/// none, with no helper started: `taiyaku credits` asks every member for its
/// `ComicInfo.xml`, and a helper parses the whole file as it opens it.
#[test]
fn a_pdf_answers_it_holds_no_entry_without_starting_a_helper() {
    let dir = TempDir::new("pdf-entry");
    let path = copy_pdf_fixture("colours.pdf", &dir.join("colours.pdf"));
    assert_eq!(member_entry(&path, "ComicInfo.xml"), Ok(None));
    assert_eq!(helpers_started(&path), 0);
}

/// The signature names the hayro that `Cargo.lock` holds, so a version bump
/// that leaves the constant behind counts no PDF again and keys no cache anew.
#[test]
fn the_signature_names_the_locked_hayro() {
    let lock_path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Cargo.lock");
    let lock = std::fs::read_to_string(&lock_path).unwrap();
    let locked = lock
        .split("[[package]]")
        .find(|package| package.contains("\nname = \"hayro\"\n"))
        .and_then(|package| {
            package
                .lines()
                .find_map(|line| line.strip_prefix("version = \""))
                .map(|version| version.trim_end_matches('"').to_owned())
        })
        .expect("Cargo.lock holds hayro");
    assert_eq!(
        reader_signature("pdf"),
        Some(format!(
            "pdf:hayro-{locked}:r1:jpeg90:1024-2400-4096:q256mp"
        ))
    );
}

/// The JBIG2 and JPEG 2000 decoders `hayro.rs` reads a codestream's size
/// with are the ones hayro decodes with: `Cargo.lock` holds one version of
/// each, so a hayro that moves to another cannot leave the cap reading sizes
/// with a decoder hayro no longer uses.
#[test]
fn the_codestream_sizes_are_read_by_hayros_own_decoders() {
    let lock_path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Cargo.lock");
    let lock = std::fs::read_to_string(&lock_path).unwrap();
    for name in ["hayro-jbig2", "hayro-jpeg2000"] {
        let entry = format!("\nname = \"{name}\"\n");
        let versions = lock
            .split("[[package]]")
            .filter(|package| package.contains(&entry))
            .count();
        assert_eq!(versions, 1, "{name}");
    }
}

// --- the document cache ----------------------------------------------------------

/// The limits the cache's bookkeeping tests hold their readers to: a
/// reader's footprint is its file's size, so a budget counts the bytes a
/// test writes.
const SIZES_ONLY: Limits = Limits {
    process_base: 0,
    parse_fixed: 0,
    parse_percent_of_size: 0,
    ..Limits::DEFAULT
};

/// What a test's stand-in readers record: each file opened and each reader
/// stopped, in order, and how many pages draw at once where that is given.
#[derive(Clone, Default)]
struct Log {
    opens: Arc<Mutex<Vec<String>>>,
    stopped: Arc<Mutex<Vec<String>>>,
    drawing: Option<Arc<AtOnce>>,
}

/// The layout the stand-in readers of one page answer.
fn one_page_layout() -> MemberLayout {
    MemberLayout {
        declares_right_to_left: false,
        page_boxes: vec![(60000, 80000)],
    }
}

/// A stand-in reader of one page, which draws nothing. It adds its file's
/// name to its log's stopped readers when dropped, as a helper is stopped.
struct Blank {
    name: String,
    log: Log,
}

impl Reader for Blank {
    fn page_count(&self) -> usize {
        1
    }
    fn page(&mut self, _: usize, _: &Limits) -> Result<Vec<u8>, JobFailure> {
        if let Some(drawing) = &self.log.drawing {
            drawing.draw();
        }
        Ok(Vec::new())
    }
    fn height(&mut self, _: usize, _: &Limits) -> Result<Option<u32>, JobFailure> {
        Ok(None)
    }
    fn layout(&mut self, _: &Limits) -> Result<MemberLayout, JobFailure> {
        Ok(one_page_layout())
    }
}

impl Drop for Blank {
    fn drop(&mut self) {
        let mut stopped = self
            .log
            .stopped
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        stopped.push(self.name.clone());
    }
}

/// How many stand-in pages draw at once, and the most that ever did. A page
/// draws until as many draw as `permits`, or as are left where fewer are,
/// so the most reaches the permits however the threads are timed; then a
/// moment more, so that a page let in past the permits is counted with it.
struct AtOnce {
    permits: usize,
    counts: Mutex<Counts>,
    changed: Condvar,
}

struct Counts {
    now: usize,
    most: usize,
    /// The pages not yet drawn, those drawing included.
    left: usize,
}

impl AtOnce {
    fn new(permits: usize, pages: usize) -> Self {
        Self {
            permits,
            counts: Mutex::new(Counts {
                now: 0,
                most: 0,
                left: pages,
            }),
            changed: Condvar::new(),
        }
    }

    fn draw(&self) {
        let mut counts = self.counts.lock().unwrap();
        counts.now += 1;
        counts.most = counts.most.max(counts.now);
        self.changed.notify_all();
        let deadline = Instant::now() + SETTLE;
        while counts.now < self.permits.min(counts.left) && Instant::now() < deadline {
            counts = self
                .changed
                .wait_timeout(counts, Duration::from_millis(50))
                .unwrap()
                .0;
        }
        drop(counts);
        std::thread::sleep(Duration::from_millis(200));
        let mut counts = self.counts.lock().unwrap();
        counts.now -= 1;
        counts.left -= 1;
        self.changed.notify_all();
    }

    fn most(&self) -> usize {
        self.counts.lock().unwrap().most
    }
}

/// Past their bound, the remembered refusals forget the oldest first, pages
/// and failed opens counted together (Review Focus 5); a failed open
/// forgotten leaves its room.
#[test]
fn remembered_refusals_forget_the_oldest_past_their_bound() {
    let dir = TempDir::new("pdf-remembered-bound");
    let path = make(dir.path(), "a.pdf", 1);
    let stamp = FileStamp::of_path(&path).unwrap();
    // Nothing fades within the test: only the bound forgets.
    let never = Duration::MAX;
    let mut remembered = Remembered::new(2);
    let kept = |remembered: &mut Remembered| -> Vec<Option<String>> {
        (0..3)
            .map(|index| remembered.page(&path, stamp, index, never))
            .collect()
    };
    let page = |n: usize| Some(format!("page {n}"));
    let lasts = Lasts::UntilChanged;
    for index in 0..3 {
        remembered.remember_page(&path, stamp, index, 3, format!("page {}", index + 1), lasts);
    }
    assert_eq!(kept(&mut remembered), [None, page(2), page(3)]);
    assert_eq!(remembered.count(&path, stamp), Some(3));
    remembered.remember_open(&path, stamp, "open".to_owned());
    assert_eq!(kept(&mut remembered), [None, None, page(3)]);
    assert_eq!(
        remembered.open(&path, stamp, never),
        Some("open".to_owned())
    );
    remembered.forget_open(&path, stamp);
    assert_eq!(remembered.open(&path, stamp, never), None);
    remembered.remember_page(&path, stamp, 0, 3, "page 1".to_owned(), lasts);
    assert_eq!(kept(&mut remembered), [page(1), None, page(3)]);
}

/// Writes a file of `size` bytes at `dir`/`name`.
fn make(dir: &Path, name: &str, size: usize) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, vec![b'x'; size]).unwrap();
    path
}

/// Holds the file at `path` from `cache`, counting each open in `opens`.
fn hold(cache: &Arc<Documents>, path: &Path, opens: &Arc<Mutex<Vec<String>>>) -> Held {
    let log = Log {
        opens: Arc::clone(opens),
        ..Log::default()
    };
    hold_logged(cache, path, &log)
}

/// Holds the file at `path` from `cache` through a stand-in reader that
/// records in `log`.
fn hold_logged(cache: &Arc<Documents>, path: &Path, log: &Log) -> Held {
    let stamp = FileStamp::of_path(path).unwrap();
    let name = path.file_name().unwrap().to_string_lossy().into_owned();
    cache
        .hold(path, stamp, &|_, _, _, _| {
            log.opens.lock().unwrap().push(name.clone());
            // Slow enough that a second caller arrives while this one loads.
            std::thread::sleep(Duration::from_millis(50));
            Ok(Box::new(Blank {
                name: name.clone(),
                log: log.clone(),
            }) as Box<dyn Reader>)
        })
        .unwrap()
}

/// Holds the file at `path` on another thread, sending it when it is held.
fn hold_elsewhere(
    cache: &Arc<Documents>,
    path: PathBuf,
    opens: &Arc<Mutex<Vec<String>>>,
) -> (std::thread::JoinHandle<()>, mpsc::Receiver<Held>) {
    let (tx, rx) = mpsc::channel();
    let (cache, opens) = (Arc::clone(cache), Arc::clone(opens));
    let thread = std::thread::spawn(move || tx.send(hold(&cache, &path, &opens)).unwrap());
    (thread, rx)
}

/// Whether `rx` hears within a short wait, which is long enough for a caller
/// already seen waiting to arrive were it let in by mistake.
fn arrives(rx: &mpsc::Receiver<Held>) -> Option<Held> {
    rx.recv_timeout(Duration::from_millis(300)).ok()
}

/// How long a test waits for what must happen, as `taiyaku-serve`'s
/// `test_support::SETTLE` does, short of nextest's kill: a thread started on
/// a loaded machine can take far longer than [`arrives`] waits to run.
pub(super) const SETTLE: Duration = Duration::from_secs(60);

/// Waits until `holds` answers true, failing as `what` once [`SETTLE`] has
/// passed.
pub(super) fn until(what: &str, holds: impl Fn() -> bool) {
    let deadline = Instant::now() + SETTLE;
    while !holds() {
        assert!(Instant::now() < deadline, "{what}: not within {SETTLE:?}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// Two callers wanting one file share one load, and a document stays open
/// for the next caller after its users let it go.
#[test]
fn two_loads_of_one_file_share_one_document() {
    let dir = TempDir::new("pdf-cache-shared");
    let a = make(dir.path(), "a.pdf", 10);
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let callers = [
        hold_elsewhere(&cache, a.clone(), &opens),
        hold_elsewhere(&cache, a.clone(), &opens),
    ];
    let both: Vec<Held> = callers
        .into_iter()
        .map(|(thread, rx)| {
            thread.join().unwrap();
            rx.recv().unwrap()
        })
        .collect();
    assert_eq!(
        *opens.lock().unwrap(),
        ["a.pdf"],
        "one load for two callers"
    );
    drop(both);
    let again = hold(&cache, &a, &opens);
    assert_eq!(
        *opens.lock().unwrap(),
        ["a.pdf"],
        "kept for the next caller"
    );
    assert_eq!(cache.len(), 1);
    drop(again);
}

/// A load that would overrun the budget waits while the documents in use fill
/// it, and starts once one is let go; an idle document is let go for it at
/// once, least recently used first.
#[test]
fn a_load_waits_for_room_in_the_budget() {
    let dir = TempDir::new("pdf-cache-budget");
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let a = hold(&cache, &make(dir.path(), "a.pdf", 60), &opens);

    let (waiting, rx) = hold_elsewhere(&cache, make(dir.path(), "b.pdf", 60), &opens);
    until("b waits", || cache.waiting() == 1);
    assert!(arrives(&rx).is_none(), "b loaded beside a in use");
    drop(a);
    let b = rx.recv_timeout(SETTLE).expect("b loads once a is let go");
    waiting.join().unwrap();
    assert_eq!(cache.len(), 1, "a, idle, was let go for b");
    drop(b);

    // Idle documents go least recently used first.
    let c = hold(&cache, &make(dir.path(), "c.pdf", 30), &opens);
    drop(c);
    let d = hold(&cache, &make(dir.path(), "d.pdf", 50), &opens);
    assert_eq!(cache.len(), 2, "b went for d, and c stayed");
    drop(d);
    assert_eq!(*opens.lock().unwrap(), ["a.pdf", "b.pdf", "c.pdf", "d.pdf"]);
}

/// A file larger than the whole budget waits until nothing else is held, and
/// is let go as soon as its last user lets go of it.
#[test]
fn a_file_over_the_budget_is_held_alone() {
    let dir = TempDir::new("pdf-cache-over");
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let a = hold(&cache, &make(dir.path(), "a.pdf", 10), &opens);

    let (waiting, rx) = hold_elsewhere(&cache, make(dir.path(), "big.pdf", 150), &opens);
    until("big waits", || cache.oversized_waiting() == 1);
    assert!(arrives(&rx).is_none(), "big loaded beside a in use");
    drop(a);
    let big = rx.recv_timeout(SETTLE).expect("big loads once a is let go");
    waiting.join().unwrap();
    assert_eq!(cache.len(), 1);
    drop(big);
    assert_eq!(cache.len(), 0, "big is let go with its last user");
}

/// A file larger than the budget, once waiting, goes before a smaller load
/// that would fit beside what is held, so small loads cannot keep it out.
#[test]
fn a_file_over_the_budget_is_not_kept_out_by_smaller_loads() {
    let dir = TempDir::new("pdf-cache-starved");
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let a = hold(&cache, &make(dir.path(), "a.pdf", 60), &opens);

    let (big_waiting, big_rx) = hold_elsewhere(&cache, make(dir.path(), "big.pdf", 150), &opens);
    until("big waits", || cache.oversized_waiting() == 1);
    assert!(arrives(&big_rx).is_none(), "big loaded beside a in use");
    let (small_waiting, small_rx) =
        hold_elsewhere(&cache, make(dir.path(), "small.pdf", 30), &opens);
    until("small waits behind big", || cache.waiting() == 2);
    assert!(
        arrives(&small_rx).is_none(),
        "small loaded ahead of big, which was waiting"
    );
    drop(a);
    let big = big_rx
        .recv_timeout(SETTLE)
        .expect("big loads once a is let go");
    big_waiting.join().unwrap();
    assert!(arrives(&small_rx).is_none(), "small loaded beside big");
    drop(big);
    let small = small_rx
        .recv_timeout(SETTLE)
        .expect("small loads once big is let go");
    small_waiting.join().unwrap();
    assert_eq!(*opens.lock().unwrap(), ["a.pdf", "big.pdf", "small.pdf"]);
    drop(small);
}

/// A budget raised while a load waits lets it start, so `--pdf-memory` set
/// as the server starts reaches a load already queued on the default.
#[test]
fn a_raised_budget_lets_a_waiting_load_start() {
    let dir = TempDir::new("pdf-cache-raised");
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let a = hold(&cache, &make(dir.path(), "a.pdf", 60), &opens);

    let (waiting, rx) = hold_elsewhere(&cache, make(dir.path(), "b.pdf", 60), &opens);
    until("b waits", || cache.waiting() == 1);
    assert!(arrives(&rx).is_none(), "b loaded beside a in use");
    cache.set_budget(200);
    let b = rx
        .recv_timeout(SETTLE)
        .expect("b loads once the budget has room");
    waiting.join().unwrap();
    assert_eq!(cache.len(), 2, "a, in use, stays beside b");
    drop((a, b));
}

/// Two loads of one file over the budget, both waiting, share one load, and
/// once both let go a load within the budget starts: the load that shares
/// takes itself out of the count of those waiting, or every later load
/// within the budget waits for it for good. Each caller is counted before
/// the test goes on, since one that arrived after the load would share it
/// without ever being counted.
#[test]
fn a_shared_load_over_the_budget_leaves_no_load_waiting() {
    let dir = TempDir::new("pdf-cache-shared-over");
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let a = hold(&cache, &make(dir.path(), "a.pdf", 60), &opens);

    let big = make(dir.path(), "big.pdf", 150);
    let (first_waiting, first_rx) = hold_elsewhere(&cache, big.clone(), &opens);
    until("the first caller of big waits", || {
        cache.oversized_waiting() == 1
    });
    assert!(arrives(&first_rx).is_none(), "big loaded beside a in use");
    let (second_waiting, second_rx) = hold_elsewhere(&cache, big, &opens);
    until("the second caller of big waits", || {
        cache.oversized_waiting() == 2
    });
    assert!(arrives(&second_rx).is_none(), "big loaded beside a in use");
    drop(a);
    let first = first_rx
        .recv_timeout(SETTLE)
        .expect("big loads once a is let go");
    let second = second_rx
        .recv_timeout(SETTLE)
        .expect("the second caller shares big");
    first_waiting.join().unwrap();
    second_waiting.join().unwrap();
    assert_eq!(
        cache.oversized_waiting(),
        0,
        "the caller that shared big left the count"
    );
    drop((first, second));

    let (small_waiting, small_rx) =
        hold_elsewhere(&cache, make(dir.path(), "small.pdf", 30), &opens);
    let small = small_rx
        .recv_timeout(SETTLE)
        .expect("small loads once big is let go");
    small_waiting.join().unwrap();
    assert_eq!(*opens.lock().unwrap(), ["a.pdf", "big.pdf", "small.pdf"]);
    drop(small);
}

/// A file over the budget that waits, and fits once the budget is raised,
/// takes itself out of the count of those over the budget, or it waits
/// behind its own count for good. It is counted before the budget is
/// raised, since one that arrived after would never be counted.
#[test]
fn a_budget_raised_past_a_waiting_file_lets_it_start() {
    let dir = TempDir::new("pdf-cache-raised-over");
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let a = hold(&cache, &make(dir.path(), "a.pdf", 60), &opens);

    let (waiting, rx) = hold_elsewhere(&cache, make(dir.path(), "big.pdf", 150), &opens);
    until("big waits", || cache.oversized_waiting() == 1);
    assert!(arrives(&rx).is_none(), "big loaded beside a in use");
    cache.set_budget(200);
    until("big, within the raised budget, leaves the count", || {
        cache.oversized_waiting() == 0
    });
    assert!(
        arrives(&rx).is_none(),
        "big loaded beside a, over the raised budget"
    );
    drop(a);
    let big = rx.recv_timeout(SETTLE).expect("big loads once a is let go");
    waiting.join().unwrap();
    assert_eq!(cache.len(), 1, "a, idle, was let go for big");
    drop(big);
    assert_eq!(cache.len(), 1, "big, within the raised budget, is kept");
}

/// A load reserves its reader's footprint, not its file's size: the file,
/// the parse's share of it and its fixed amount, and the process. So a
/// second file that the budget would hold beside the first by their sizes
/// waits for it.
#[test]
fn a_load_reserves_its_footprint() {
    let dir = TempDir::new("pdf-cache-footprint");
    let limits = Limits {
        parse_percent_of_size: 25,
        parse_fixed: 6,
        process_base: 14,
        ..Limits::DEFAULT
    };
    let cache = Arc::new(Documents::new(100, limits));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let a = hold(&cache, &make(dir.path(), "a.pdf", 40), &opens);
    assert_eq!(
        cache.reserved(),
        70,
        "40 bytes, a quarter more, the parse's fixed amount and the process"
    );

    let (waiting, rx) = hold_elsewhere(&cache, make(dir.path(), "b.pdf", 40), &opens);
    until("b waits", || cache.waiting() == 1);
    assert!(arrives(&rx).is_none(), "b loaded beside a in use");
    drop(a);
    let b = rx.recv_timeout(SETTLE).expect("b loads once a is let go");
    waiting.join().unwrap();
    assert_eq!(cache.len(), 1, "a, idle, was let go for b");
    assert_eq!(cache.reserved(), 70);
    drop(b);
}

/// Over the budget, the idle reader used least recently is stopped, and no
/// more than the load needs; a reader in use is not stopped.
#[test]
fn over_the_budget_the_least_recent_idle_reader_is_stopped_and_a_busy_one_is_not() {
    let dir = TempDir::new("pdf-cache-stopped");
    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    let log = Log::default();
    let [a, b, c] = ["a.pdf", "b.pdf", "c.pdf"]
        .map(|name| hold_logged(&cache, &make(dir.path(), name, 30), &log));
    drop(b);
    drop(a);
    let d = hold_logged(&cache, &make(dir.path(), "d.pdf", 30), &log);
    assert_eq!(
        *log.stopped.lock().unwrap(),
        ["b.pdf"],
        "b, idle longest, alone"
    );
    let e = hold_logged(&cache, &make(dir.path(), "e.pdf", 30), &log);
    assert_eq!(
        *log.stopped.lock().unwrap(),
        ["b.pdf", "a.pdf"],
        "then a, and not c, in use"
    );
    drop((c, d, e));
}

/// No more readers are open than the cap on helpers, whatever room the
/// budget has: a load past it stops the idle reader used least recently,
/// and with none idle it waits until one is let go.
#[test]
fn the_seventeenth_file_stops_an_idle_reader() {
    let dir = TempDir::new("pdf-cache-cap");
    let files: Vec<PathBuf> = (1..=17)
        .map(|n| make(dir.path(), &format!("{n:02}.pdf"), 1))
        .collect();
    let cache = Arc::new(Documents::new(1000, SIZES_ONLY));
    let log = Log::default();
    for file in &files[..16] {
        drop(hold_logged(&cache, file, &log));
    }
    let seventeenth = hold_logged(&cache, &files[16], &log);
    assert_eq!(
        *log.stopped.lock().unwrap(),
        ["01.pdf"],
        "the one idle longest"
    );
    assert_eq!(cache.len(), 16);
    drop(seventeenth);

    let cache = Arc::new(Documents::new(1000, SIZES_ONLY));
    let opens = Arc::new(Mutex::new(Vec::new()));
    let mut in_use: Vec<Held> = files[..16]
        .iter()
        .map(|file| hold(&cache, file, &opens))
        .collect();
    let (waiting, rx) = hold_elsewhere(&cache, files[16].clone(), &opens);
    until("the seventeenth waits", || cache.waiting() == 1);
    assert!(
        arrives(&rx).is_none(),
        "a seventeenth loaded beside sixteen in use"
    );
    drop(in_use.remove(0));
    let seventeenth = rx
        .recv_timeout(SETTLE)
        .expect("the seventeenth loads once one is let go");
    waiting.join().unwrap();
    assert_eq!(cache.len(), 16);
    drop((in_use, seventeenth));
}

/// No more pages draw at once than the permits, one a core and at most four,
/// however many are asked for: eight files' pages, asked for together.
#[test]
fn no_more_than_four_pages_draw_at_once() {
    const FILES: usize = 8;
    let permits = std::thread::available_parallelism()
        .map_or(1, usize::from)
        .min(4);
    let dir = TempDir::new("pdf-cache-permits");
    let cache = Arc::new(Documents::new(1000, SIZES_ONLY));
    let drawing = Arc::new(AtOnce::new(permits, FILES));
    let log = Log {
        drawing: Some(Arc::clone(&drawing)),
        ..Log::default()
    };
    let all_held = Arc::new(Barrier::new(FILES));
    let threads: Vec<_> = (0..FILES)
        .map(|n| {
            let path = make(dir.path(), &format!("{n}.pdf"), 1);
            let (cache, log, all_held) = (Arc::clone(&cache), log.clone(), Arc::clone(&all_held));
            std::thread::spawn(move || {
                let held = hold_logged(&cache, &path, &log);
                all_held.wait();
                held.page(&path, 0).map(|_| ())
            })
        })
        .collect();
    for thread in threads {
        thread.join().unwrap().unwrap();
    }
    assert_eq!(drawing.most(), permits, "the most pages drawing at once");
}

/// A stand-in reader of one page, which waits to draw it until its test
/// lets it, by sending or by hanging up.
struct Gated(mpsc::Receiver<()>);

impl Reader for Gated {
    fn page_count(&self) -> usize {
        1
    }
    fn page(&mut self, _: usize, _: &Limits) -> Result<Vec<u8>, JobFailure> {
        let _ = self.0.recv_timeout(SETTLE);
        Ok(Vec::new())
    }
    fn height(&mut self, _: usize, _: &Limits) -> Result<Option<u32>, JobFailure> {
        Ok(None)
    }
    fn layout(&mut self, _: &Limits) -> Result<MemberLayout, JobFailure> {
        Ok(one_page_layout())
    }
}

/// A job waiting for its file's reader holds no permit, so it keeps no other
/// file's job waiting: with two permits, while one job draws a page of x and
/// a second waits for x's reader, a page of y draws.
#[test]
fn a_job_waiting_for_its_files_reader_holds_no_permit() {
    let limits = Limits {
        pages_at_once: 2,
        ..SIZES_ONLY
    };
    assert_eq!(limits.permits(), 2, "two permits need two cores");
    let dir = TempDir::new("pdf-cache-reader-first");
    let (x, y) = (make(dir.path(), "x.pdf", 1), make(dir.path(), "y.pdf", 1));
    let cache = Arc::new(Documents::new(1000, limits));
    let (go, gate) = mpsc::channel();
    let gate = Mutex::new(Some(gate));
    let held_x = cache
        .hold(&x, FileStamp::of_path(&x).unwrap(), &|_, _, _, _| {
            let gate = gate.lock().unwrap().take().expect("x opens once");
            Ok(Box::new(Gated(gate)) as Box<dyn Reader>)
        })
        .unwrap();
    let held_y = hold_logged(&cache, &y, &Log::default());
    std::thread::scope(|scope| {
        // Dropped by a failed assertion's unwind too, which lets x's jobs end.
        let go = go;
        let first = scope.spawn(|| held_x.page(&x, 0).map(|_| ()));
        until("the first job on x draws", || cache.in_job(&x));
        let second = scope.spawn(|| held_x.page(&x, 0).map(|_| ()));
        until("the second job waits for x's reader", || {
            cache.queued(&x) == 1
        });
        let (done, other) = mpsc::channel();
        scope.spawn(move || done.send(held_y.page(&y, 0).map(|_| ())));
        assert_eq!(
            other.recv_timeout(SETTLE),
            Ok(Ok(())),
            "y's page waited for a permit"
        );
        assert!(cache.in_job(&x), "x's first job ended before y's page drew");
        drop(go);
        first.join().unwrap().unwrap();
        second.join().unwrap().unwrap();
    });
}

/// A stand-in reader of one page whose page jobs fail as `page` says and
/// whose layout job fails as `layout` says.
#[derive(Clone)]
struct Failing {
    page: JobFailure,
    layout: JobFailure,
}

impl Reader for Failing {
    fn page_count(&self) -> usize {
        1
    }
    fn page(&mut self, _: usize, _: &Limits) -> Result<Vec<u8>, JobFailure> {
        Err(self.page.clone())
    }
    fn height(&mut self, _: usize, _: &Limits) -> Result<Option<u32>, JobFailure> {
        panic!("a job asked for a height")
    }
    fn layout(&mut self, _: &Limits) -> Result<MemberLayout, JobFailure> {
        Err(self.layout.clone())
    }
}

/// A count whose layout job meets a fresh helper that does not open the
/// file is refused as that open is, so an unreadable file is not tried again
/// at every scan; one to try later stays one.
#[test]
fn a_count_whose_layout_job_cannot_reopen_is_refused_as_the_open_is() {
    let dir = TempDir::new("pdf-cache-layout-not-reopened");
    let path = make(dir.path(), "a.pdf", 1);
    let stamp = FileStamp::of_path(&path).unwrap();
    for failure in [
        OpenFailure::Unreadable("a.pdf: not a readable PDF".into()),
        OpenFailure::TryLater("a.pdf: changed".into()),
    ] {
        let cache = Arc::new(Documents::new(1000, SIZES_ONLY));
        let not_reopened = JobFailure::NotReopened(failure.clone());
        let counted = cache.count(&path, stamp, &|_, _, _, _| {
            Ok(Box::new(Failing {
                page: not_reopened.clone(),
                layout: not_reopened.clone(),
            }) as Box<dyn Reader>)
        });
        assert_eq!(counted, Err(failure));
    }
}

/// A count whose layout job fails is refused as an open failing so is (the
/// O862 design, "A helper that fails to open its file"): a refusal, or a
/// memory stop on its helper's first job, is the file's own doing and leaves
/// it unreadable; a deadline, any other death, or a helper short of room or
/// making way may be the machine's, and is one to try later.
#[test]
fn a_count_whose_layout_job_fails_is_refused_as_an_open_failing_so_is() {
    let dir = TempDir::new("pdf-cache-layout-failed");
    let path = make(dir.path(), "a.pdf", 1);
    let stamp = FileStamp::of_path(&path).unwrap();
    let unreadable =
        |why: &str| -> Result<(), OpenFailure> { Err(OpenFailure::Unreadable(why.to_owned())) };
    let try_later =
        |why: &str| -> Result<(), OpenFailure> { Err(OpenFailure::TryLater(why.to_owned())) };
    let cases = [
        (JobFailure::Refused("refused".into()), unreadable("refused")),
        (
            JobFailure::Stopped(Limit::Memory, "memory".into()),
            unreadable("memory"),
        ),
        (
            JobFailure::Stopped(Limit::Time, "time".into()),
            try_later("time"),
        ),
        (JobFailure::Died("died".into()), try_later("died")),
        (JobFailure::ShortOfRoom("short".into()), try_later("short")),
        (
            JobFailure::MadeWay("made way".into()),
            try_later("made way"),
        ),
    ];
    let counted: Vec<_> = cases
        .iter()
        .map(|(layout, _)| {
            let cache = Arc::new(Documents::new(1000, SIZES_ONLY));
            let reader = Failing {
                page: layout.clone(),
                layout: layout.clone(),
            };
            cache
                .count(&path, stamp, &|_, _, _, _| {
                    Ok(Box::new(reader.clone()) as Box<dyn Reader>)
                })
                .map(|_| ())
        })
        .collect();
    let want: Vec<_> = cases.into_iter().map(|(_, want)| want).collect();
    assert_eq!(counted, want);
}

/// A count that shares a reader whose fresh helper did not open the file
/// for now, as a page job found, forgets that failed open only where its
/// layout job's helper had the file open: one that stopped it, not a fresh
/// one that did not open it either.
#[test]
fn a_count_forgets_a_failed_open_only_where_its_layout_job_had_the_file_open() {
    let dir = TempDir::new("pdf-cache-count-forgets-open");
    let path = make(dir.path(), "a.pdf", 1);
    let stamp = FileStamp::of_path(&path).unwrap();
    let busy = OpenFailure::TryLater("a.pdf: busy".into());
    let slow = "a.pdf: slow".to_owned();
    let cases = [
        (
            JobFailure::NotReopened(busy.clone()),
            busy.clone(),
            Some(busy.sentence().to_owned()),
        ),
        (
            JobFailure::Stopped(Limit::Time, slow.clone()),
            OpenFailure::TryLater(slow),
            None,
        ),
    ];
    for (layout, counted, remembered) in cases {
        let cache = Arc::new(Documents::new(1000, SIZES_ONLY));
        let reader = Failing {
            page: JobFailure::NotReopened(busy.clone()),
            layout,
        };
        let opener = |_: &Path, _: FileStamp, _: &Limits, _: Option<usize>| {
            Ok(Box::new(reader.clone()) as Box<dyn Reader>)
        };
        let held = cache.hold(&path, stamp, &opener).unwrap();
        let page = held.page(&path, 0).map(|_| ());
        assert_eq!(page, Err(busy.sentence().to_owned()));
        drop(held);
        let before = cache.remembered_open(&path, stamp);
        assert_eq!(before.as_deref(), Some(busy.sentence()));
        let count = cache.count(&path, stamp, &opener).map(|_| ());
        assert_eq!(count, Err(counted.clone()), "{counted:?}");
        assert_eq!(
            cache.remembered_open(&path, stamp),
            remembered,
            "{counted:?}"
        );
    }
}

/// A stand-in reader of one page that no job may reach.
struct Unasked;

impl Reader for Unasked {
    fn page_count(&self) -> usize {
        1
    }
    fn page(&mut self, _: usize, _: &Limits) -> Result<Vec<u8>, JobFailure> {
        panic!("a job asked for a page")
    }
    fn height(&mut self, _: usize, _: &Limits) -> Result<Option<u32>, JobFailure> {
        panic!("a job asked for a height")
    }
    fn layout(&mut self, _: &Limits) -> Result<MemberLayout, JobFailure> {
        panic!("a job asked for a layout")
    }
}

/// A page past the count is refused, and has no height, without a job.
#[test]
fn a_page_past_the_count_reaches_no_reader() {
    let dir = TempDir::new("pdf-cache-past-the-count");
    let path = make(dir.path(), "a.pdf", 1);
    let cache = Arc::new(Documents::new(1000, SIZES_ONLY));
    let held = cache
        .hold(&path, FileStamp::of_path(&path).unwrap(), &|_, _, _, _| {
            Ok(Box::new(Unasked) as Box<dyn Reader>)
        })
        .unwrap();
    assert_eq!(held.page(&path, 1).map(|_| ()), Err(no_page(&path, 1)));
    assert_eq!(held.height(1), None);
}

/// What stand-in readers saw of their cache as each was dropped: `None`
/// where its state was locked, else the readers stopping and the bytes
/// reserved.
type Seen = Arc<Mutex<Vec<Option<(usize, u64)>>>>;

/// A stand-in reader of one page that records in [`Seen`] as it is dropped.
struct Watched {
    cache: Weak<Documents>,
    seen: Seen,
}

impl Reader for Watched {
    fn page_count(&self) -> usize {
        1
    }
    fn page(&mut self, _: usize, _: &Limits) -> Result<Vec<u8>, JobFailure> {
        Ok(Vec::new())
    }
    fn height(&mut self, _: usize, _: &Limits) -> Result<Option<u32>, JobFailure> {
        Ok(None)
    }
    fn layout(&mut self, _: &Limits) -> Result<MemberLayout, JobFailure> {
        Ok(one_page_layout())
    }
}

impl Drop for Watched {
    fn drop(&mut self) {
        let seen = self.cache.upgrade().and_then(|cache| {
            cache
                .state
                .try_lock()
                .ok()
                .map(|state| (state.stopping, state.reserved))
        });
        self.seen
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(seen);
    }
}

/// A reader is dropped with its cache's state unlocked, since a helper's
/// drop waits for it to exit, and keeps its reservation and its place among
/// the helpers until its drop has ended: both when it is stopped for room
/// and when it is let go over the budget.
#[test]
fn a_reader_is_dropped_unlocked_and_keeps_its_room_until_dropped() {
    let dir = TempDir::new("pdf-cache-dropped");
    let seen = Seen::default();
    let watched = |cache: &Arc<Documents>, path: &Path| {
        let weak = Arc::downgrade(cache);
        cache
            .hold(path, FileStamp::of_path(path).unwrap(), &|_, _, _, _| {
                Ok(Box::new(Watched {
                    cache: weak.clone(),
                    seen: Arc::clone(&seen),
                }) as Box<dyn Reader>)
            })
            .unwrap()
    };

    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    drop(watched(&cache, &make(dir.path(), "a.pdf", 60)));
    let b = watched(&cache, &make(dir.path(), "b.pdf", 60));
    assert_eq!(*seen.lock().unwrap(), [Some((1, 60))], "a, stopped for b");
    assert_eq!((cache.reserved(), cache.lock().stopping), (60, 0));
    drop(b);

    let cache = Arc::new(Documents::new(100, SIZES_ONLY));
    seen.lock().unwrap().clear();
    drop(watched(&cache, &make(dir.path(), "c.pdf", 150)));
    assert_eq!(*seen.lock().unwrap(), [Some((1, 150))], "c, let go");
    assert_eq!((cache.reserved(), cache.lock().stopping), (0, 0));
}

/// Every request and reply reads back as it was written, in order: an open
/// with a real file's stamp and a path that is not UTF-8, each refusal kind,
/// an empty JPEG and a height of none among them. A stream ends cleanly only
/// between frames, and a frame over [`MAX_FRAME`] is refused both ways.
#[test]
fn every_frame_reads_back_as_written() {
    use std::os::unix::ffi::OsStrExt as _;

    use super::frames::{
        self, MAX_FRAME, NotOpened, Reply, Request, read_reply, read_request, write_reply,
        write_request,
    };

    let fixture = pdf_fixture("colours.pdf");
    let stamp = FileStamp::of_path(&fixture.path).unwrap();
    let path = PathBuf::from(std::ffi::OsStr::from_bytes(b"/library/caf\xe9/v01.pdf"));
    let requests = [
        Request::Open {
            memory_limit: 5 << 30,
            drawing_allowance: 1 << 30,
            stamp,
            path,
        },
        Request::Open {
            memory_limit: 0,
            drawing_allowance: u64::MAX,
            stamp,
            path: fixture.path.clone(),
        },
        Request::Page(0),
        Request::Page(u32::MAX),
        Request::Height(7),
    ];
    let mut stream = Vec::new();
    for request in &requests {
        write_request(&mut stream, request).unwrap();
    }
    let mut input = stream.as_slice();
    for request in &requests {
        assert_eq!(read_request(&mut input).unwrap().as_ref(), Some(request));
    }
    assert_eq!(read_request(&mut input).unwrap(), None);

    let replies = [
        Reply::Opened(5),
        Reply::NotOpened(NotOpened::Password, "a.pdf: needs a password".into()),
        Reply::NotOpened(NotOpened::Unreadable, "b.pdf: not a readable PDF".into()),
        Reply::NotOpened(NotOpened::NoPages, "c.pdf: a PDF with no pages".into()),
        Reply::NotOpened(NotOpened::Changed, "d.pdf: changed".into()),
        Reply::Drawn(vec![0xff, 0xd8, b'\n', 0, 0xff, 0xd9]),
        Reply::Drawn(Vec::new()),
        Reply::Refused("café.pdf: page 2 could not be drawn".into()),
        Reply::Height(Some(2400)),
        Reply::Height(None),
    ];
    let mut stream = Vec::new();
    for reply in &replies {
        write_reply(&mut stream, reply).unwrap();
    }
    let mut input = stream.as_slice();
    for reply in &replies {
        assert_eq!(read_reply(&mut input).unwrap().as_ref(), Some(reply));
    }
    assert_eq!(read_reply(&mut input).unwrap(), None);

    let mut one = Vec::new();
    write_reply(&mut one, &Reply::Opened(5)).unwrap();
    for cut in 1..one.len() {
        assert!(read_reply(&mut &one[..cut]).is_err(), "cut to {cut} bytes");
    }
    let unknown = [1, 0, 0, 0, b'Z'];
    assert!(read_reply(&mut &unknown[..]).is_err());
    for code in [0, 5] {
        let no_such_kind = [3, 0, 0, 0, b'N', code, b'x'];
        assert!(read_reply(&mut &no_such_kind[..]).is_err(), "kind {code}");
    }
    let neither = [6, 0, 0, 0, b'Y', 2, 7, 0, 0, 0];
    assert!(read_reply(&mut &neither[..]).is_err());
    let short = [3, 0, 0, 0, b'P', 1, 0];
    assert!(read_request(&mut &short[..]).is_err());

    let most = usize::try_from(MAX_FRAME).unwrap();
    let largest = Reply::Drawn(vec![7; most - 1]);
    let mut stream = Vec::new();
    write_reply(&mut stream, &largest).unwrap();
    assert_eq!(read_reply(&mut stream.as_slice()).unwrap(), Some(largest));
    let mut stream = Vec::new();
    assert!(write_reply(&mut stream, &Reply::Drawn(vec![7; most])).is_err());
    assert!(stream.is_empty(), "{} bytes written", stream.len());
    let over = [&(MAX_FRAME + 1).to_le_bytes()[..], b"J"].concat();
    assert!(read_reply(&mut over.as_slice()).is_err());
    assert!(frames::hello().ends_with('\n'));
}

/// A box's edge is in hundredths of a point, rounded half away from zero,
/// and at least 1, whatever the backend gives: none is taken as no width.
#[test]
fn a_box_edge_is_in_hundredths_of_a_point_and_at_least_1() {
    let cases = [
        (600.0, 60000),
        (0.125, 13),
        (0.124, 12),
        (0.004, 1),
        (0.0, 1),
        (-5.0, 1),
        (f64::NAN, 1),
        (f64::INFINITY, u32::MAX),
    ];
    for (points, want) in cases {
        assert_eq!(hundredths(points), want, "{points}");
    }
}

/// A layout request is its tag alone, and a layout reply its tag, the
/// direction as one byte, 1 for right to left, and each page's box as two
/// `u32`s: each reads back as written. A direction neither 0 nor 1, and a
/// box cut short, are refused.
#[test]
fn a_layout_frame_reads_back() {
    use std::io::ErrorKind;

    use super::frames::{Reply, Request, read_reply, read_request, write_reply, write_request};

    let mut stream = Vec::new();
    write_request(&mut stream, &Request::Layout).unwrap();
    assert_eq!(stream, [1, 0, 0, 0, b'L']);
    assert_eq!(
        read_request(&mut stream.as_slice()).unwrap(),
        Some(Request::Layout)
    );

    let right_to_left = MemberLayout {
        declares_right_to_left: true,
        page_boxes: vec![(60000, 80000), (1, u32::MAX)],
    };
    let mut stream = Vec::new();
    write_reply(&mut stream, &Reply::Layout(right_to_left.clone())).unwrap();
    let boxes = [60000_u32, 80000, 1, u32::MAX]
        .map(u32::to_le_bytes)
        .concat();
    assert_eq!(stream, [&[18, 0, 0, 0, b'L', 1][..], &boxes].concat());
    assert_eq!(
        read_reply(&mut stream.as_slice()).unwrap(),
        Some(Reply::Layout(right_to_left))
    );
    let none_declared = MemberLayout {
        declares_right_to_left: false,
        page_boxes: Vec::new(),
    };
    let mut stream = Vec::new();
    write_reply(&mut stream, &Reply::Layout(none_declared.clone())).unwrap();
    assert_eq!(stream, [2, 0, 0, 0, b'L', 0]);
    assert_eq!(
        read_reply(&mut stream.as_slice()).unwrap(),
        Some(Reply::Layout(none_declared))
    );

    let cut_short = [9, 0, 0, 0, b'L', 1, 0, 0, 0, 0, 0, 0, 0];
    let neither = [2, 0, 0, 0, b'L', 2];
    for (frame, what) in [(&cut_short[..], "cut short"), (&neither[..], "neither")] {
        let read = read_reply(&mut &frame[..]);
        assert!(
            matches!(&read, Err(e) if e.kind() == ErrorKind::InvalidData),
            "{what}: {read:?}"
        );
    }
}

/// A stamp reads back from its bytes as it was, two files' stamps differ, and
/// bytes cut short or run long are no stamp.
#[test]
fn a_stamp_reads_back_from_its_bytes() {
    let dir = TempDir::new("stamp-bytes");
    let stamps = [
        FileStamp::of_path(&make(&dir, "one.pdf", 10)).unwrap(),
        FileStamp::of_path(&make(&dir, "two.pdf", 10)).unwrap(),
    ];
    assert_ne!(stamps[0], stamps[1]);
    assert_ne!(stamps[0].to_bytes(), stamps[1].to_bytes());
    for stamp in stamps {
        let bytes = stamp.to_bytes();
        assert_eq!(FileStamp::from_bytes(&bytes), Some(stamp));
        for cut in 0..bytes.len() {
            assert_eq!(FileStamp::from_bytes(&bytes[..cut]), None, "cut to {cut}");
        }
        assert_eq!(FileStamp::from_bytes(&[&bytes[..], &[0]].concat()), None);
    }
    // After the size, a byte says how the modified time was read, 0 to 2;
    // past its seconds, its nanoseconds are under one second.
    let bytes = stamps[0].to_bytes();
    let mut when = bytes.clone();
    when[8] = 3;
    assert_eq!(FileStamp::from_bytes(&when), None);
    let mut nanos = bytes;
    nanos[17..21].copy_from_slice(&1_000_000_000_u32.to_le_bytes());
    assert_eq!(FileStamp::from_bytes(&nanos), None);
    nanos[17..21].copy_from_slice(&999_999_999_u32.to_le_bytes());
    assert!(FileStamp::from_bytes(&nanos).is_some());
}

/// A page whose JPEG is too large for a frame is refused rather than sent,
/// since a reply that cannot be sent ends its helper; the largest JPEG a
/// frame holds is sent.
#[test]
fn a_jpeg_too_large_for_a_frame_is_refused() {
    use super::frames::{MAX_FRAME, Reply, write_reply};
    use super::helper::drawn;

    let path = Path::new("/library/v01.pdf");
    let most = usize::try_from(MAX_FRAME).unwrap();
    let largest = drawn(vec![7; most - 1], path, 1);
    assert!(matches!(&largest, Reply::Drawn(jpeg) if jpeg.len() == most - 1));
    write_reply(&mut std::io::sink(), &largest).unwrap();
    // Matched rather than compared whole, so a failure prints no 64 MiB.
    match drawn(vec![7; most], path, 1) {
        Reply::Refused(sentence) => assert_eq!(
            sentence,
            "/library/v01.pdf: page 2 draws to a JPEG of 64 MiB or more, which taiyaku does not serve"
        ),
        Reply::Drawn(jpeg) => panic!("a JPEG of {} bytes was sent", jpeg.len()),
        other => panic!("{other:?}"),
    }
}

/// Each limit is the spec's figure, and each sum follows its formula: a
/// footprint is the file, 35 % of it, the parse's fixed 16 MiB and the
/// process base, saturating; the memory limit adds the drawing allowance; an
/// open's deadline grows by 64 s a GiB; and pages draw one a core, at most
/// four, at least one.
#[test]
fn the_limits_follow_their_formulas() {
    const MIB: u64 = 1024 * 1024;
    let limits = Limits::DEFAULT;
    assert_eq!(limits.page_deadline, Duration::from_secs(30));
    assert_eq!(limits.helpers, 16);
    assert_eq!(limits.forget_after, Duration::from_secs(600));
    assert_eq!(limits.footprint(0), 16 * MIB + 64 * MIB);
    assert_eq!(limits.footprint(400), 400 + 140 + 16 * MIB + 64 * MIB);
    assert_eq!(limits.footprint(u64::MAX), u64::MAX);
    assert_eq!(
        limits.memory_limit(400),
        400 + 140 + 16 * MIB + 64 * MIB + 1024 * MIB
    );
    assert_eq!(limits.memory_limit(u64::MAX), u64::MAX);
    assert_eq!(limits.open_deadline(0), Duration::from_secs(30));
    assert_eq!(limits.open_deadline(512 * MIB), Duration::from_secs(62));
    assert_eq!(
        limits.open_deadline(3 * 1024 * MIB),
        Duration::from_secs(222)
    );
    let cores = std::thread::available_parallelism().map_or(1, usize::from);
    assert_eq!(limits.permits(), cores.min(4));
    let none = Limits {
        pages_at_once: 0,
        ..limits
    };
    assert_eq!(none.permits(), 1);
}

/// An open's deadline is whole seconds, rounded up, so the sentence of an
/// open stopped at it never names a fraction of a second: a file a byte
/// past a whole second's worth adds the next second.
#[test]
fn an_open_deadline_is_whole_seconds() {
    const MIB: u64 = 1024 * 1024;
    let limits = Limits {
        open_deadline_base: Duration::from_secs(30),
        open_deadline_per_gib: Duration::from_secs(64),
        ..Limits::DEFAULT
    };
    assert_eq!(limits.open_deadline(0), Duration::from_secs(30));
    assert_eq!(limits.open_deadline(1), Duration::from_secs(31));
    assert_eq!(limits.open_deadline(MIB), Duration::from_secs(31));
    assert_eq!(limits.open_deadline(16 * MIB), Duration::from_secs(31));
    assert_eq!(limits.open_deadline(16 * MIB + 1), Duration::from_secs(32));
    let fractional = Limits {
        open_deadline_base: Duration::from_millis(200),
        open_deadline_per_gib: Duration::ZERO,
        ..limits
    };
    assert_eq!(fractional.open_deadline(0), Duration::from_secs(1));
}
