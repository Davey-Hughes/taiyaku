use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

use super::*;
use crate::test_support::{PdfFixture, TempDir, pdf_fixture, pdf_fixtures, sha256_hex};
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

/// Each fixture is the file `make.py` wrote: a fixture edited by hand, or
/// regenerated without its manifest, fails here rather than in a test that
/// leans on it.
#[test]
fn every_fixture_is_the_file_its_manifest_names() {
    let fixtures = pdf_fixtures();
    assert_eq!(fixtures.len(), 20, "{fixtures:?}");
    for fixture in fixtures {
        let bytes = std::fs::read(&fixture.path).unwrap();
        assert_eq!(sha256_hex(&bytes), fixture.sha256, "{}", fixture.file);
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

/// A stand-in document of one page, which draws nothing.
struct Blank;

impl Document for Blank {
    fn page_count(&self) -> usize {
        1
    }
    fn page_box(&self, _: usize) -> (f64, f64) {
        (1.0, 1.0)
    }
    fn measure(&self, _: usize) -> Measure {
        Measure::default()
    }
    fn render(&self, _: usize, width: u32, height: u32) -> Result<Vec<u8>, String> {
        Ok(vec![255; (width * height * 3) as usize])
    }
}

/// Writes a file of `size` bytes at `dir`/`name`.
fn make(dir: &Path, name: &str, size: usize) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, vec![b'x'; size]).unwrap();
    path
}

/// Holds the file at `path` from `cache`, counting each open in `opens`.
fn hold(cache: &Arc<Documents>, path: &Path, opens: &Arc<Mutex<Vec<String>>>) -> Held {
    let file = File::open(path).unwrap();
    let stamp = FileStamp::from_metadata(&file.metadata().unwrap());
    let opens = Arc::clone(opens);
    let name = path.file_name().unwrap().to_string_lossy().into_owned();
    cache
        .hold(path, stamp, file, &move |_| {
            opens.lock().unwrap().push(name.clone());
            // Slow enough that a second caller arrives while this one loads.
            std::thread::sleep(Duration::from_millis(50));
            Ok(Box::new(Blank) as Box<dyn Document>)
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
const SETTLE: Duration = Duration::from_secs(60);

/// Waits until `holds` answers true, failing as `what` once [`SETTLE`] has
/// passed.
fn until(what: &str, holds: impl Fn() -> bool) {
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
    let cache = Arc::new(Documents::new(100));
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
    let cache = Arc::new(Documents::new(100));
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
    let cache = Arc::new(Documents::new(100));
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
    let cache = Arc::new(Documents::new(100));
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
    let cache = Arc::new(Documents::new(100));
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
    let cache = Arc::new(Documents::new(100));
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
    let cache = Arc::new(Documents::new(100));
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
