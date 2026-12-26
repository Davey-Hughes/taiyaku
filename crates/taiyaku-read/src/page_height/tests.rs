use std::path::{Path, PathBuf};

use super::*;
use crate::test_support::{TempDir, jpeg_page, with_exif_orientation, write_zip};
use crate::{PageSizes, count_member};

/// A whole greyscale PNG one pixel wide and `height` high: a header any
/// reader parses and a body any decoder decodes, so the only page here a
/// decoder would refuse is one cut short on purpose. One pixel wide, so a
/// width read for the height reads 1.
fn png(height: u32) -> Vec<u8> {
    let rows: Vec<u8> = (0..height)
        .flat_map(|row| [0, u8::try_from(row % 256).expect("under 256")])
        .collect();
    let stored = u16::try_from(rows.len()).expect("one stored block holds every row");
    // A zlib stream of one final stored block, then the rows' Adler-32.
    let mut zlib = vec![0x78, 0x01, 0x01];
    zlib.extend_from_slice(&stored.to_le_bytes());
    zlib.extend_from_slice(&(!stored).to_le_bytes());
    zlib.extend_from_slice(&rows);
    let (a, b) = rows.iter().fold((1u32, 0u32), |(a, b), &byte| {
        let a = (a + u32::from(byte)) % 65521;
        (a, (b + a) % 65521)
    });
    zlib.extend_from_slice(&((b << 16) | a).to_be_bytes());
    let mut header = Vec::new();
    header.extend_from_slice(&1u32.to_be_bytes());
    header.extend_from_slice(&height.to_be_bytes());
    header.extend_from_slice(&[8, 0, 0, 0, 0]);
    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    for (kind, data) in [
        (&b"IHDR"[..], header),
        (b"IDAT", zlib),
        (b"IEND", Vec::new()),
    ] {
        png.extend_from_slice(
            &u32::try_from(data.len())
                .expect("a small chunk")
                .to_be_bytes(),
        );
        let mut crc = crc32fast::Hasher::new();
        crc.update(kind);
        crc.update(&data);
        png.extend_from_slice(kind);
        png.extend_from_slice(&data);
        png.extend_from_slice(&crc.finalize().to_be_bytes());
    }
    png
}

/// Bytes no image header parser reads, under a page name.
fn garbage() -> Vec<u8> {
    b"not an image header at all".to_vec()
}

/// `dir/name`, a cbz holding `pages` in order.
fn cbz(dir: &Path, name: &str, pages: &[Vec<u8>]) -> PathBuf {
    let path = dir.join(name);
    write_zip(
        &path,
        pages
            .iter()
            .enumerate()
            .map(|(at, page)| (format!("{at:03}.png"), page)),
    );
    path
}

/// `dir/name`, a folder holding `pages` in order.
fn folder(dir: &Path, name: &str, pages: &[Vec<u8>]) -> PathBuf {
    let path = dir.join(name);
    std::fs::create_dir(&path).expect("creates the folder");
    for (at, page) in pages.iter().enumerate() {
        std::fs::write(path.join(format!("{at:03}.png")), page).expect("writes a page");
    }
    path
}

/// The middle height, not the mean: pages 1600, 1600 and 1200 high are a
/// copy 1600 high, where their mean is 1466. A cbz and a folder alike.
#[test]
fn the_median_of_the_page_heights() {
    let dir = TempDir::new("height-median");
    let pages = [png(1600), png(1600), png(1200)];

    assert_eq!(
        median_page_height(&cbz(&dir, "v01.cbz", &pages), Format::Zip),
        Ok(Some(1600)),
        "a cbz"
    );
    assert_eq!(
        median_page_height(&folder(&dir, "v01", &pages), Format::Dir),
        Ok(Some(1600)),
        "a folder"
    );
}

/// Pages left out of a directory's book do not decide its height, though there
/// are more of them than of its own (O987).
#[test]
fn what_is_left_out_of_a_directory_is_not_measured() {
    let dir = TempDir::new("height-left-out");
    let book = folder(&dir, "v01", &[png(1600), png(1600)]);
    folder(&book, "extras", &[png(2400), png(2400), png(2400)]);
    let extras = crate::LeftOut::new("extras", |path, _| path.ends_with("extras"));

    assert_eq!(
        median_page_height(MemberAt::new(&book, Some(&extras)), Format::Dir),
        Ok(Some(1600))
    );
}

/// Of two middle heights, the higher, so the answer is a height a page has:
/// 1200 and 1600 are 1600, where the lower middle is 1200 and their mean 1400.
#[test]
fn of_an_even_count_the_higher_middle() {
    let dir = TempDir::new("height-even");

    assert_eq!(
        median_page_height(&cbz(&dir, "v01.cbz", &[png(1600), png(1200)]), Format::Zip),
        Ok(Some(1600))
    );
}

/// Two pages whose header reads nothing are skipped, leaving 1200, 1600 and
/// 1600: 1600. Read as pages of height zero they would make it 1200, and one
/// failing page failing the file would leave no height at all.
#[test]
fn a_page_whose_header_does_not_read_is_skipped() {
    let dir = TempDir::new("height-skipped");
    let pages = [png(1200), garbage(), garbage(), png(1600), png(1600)];

    assert_eq!(
        median_page_height(&cbz(&dir, "v01.cbz", &pages), Format::Zip),
        Ok(Some(1600)),
        "a cbz"
    );
    assert_eq!(
        median_page_height(&folder(&dir, "v01", &pages), Format::Dir),
        Ok(Some(1600)),
        "a folder"
    );
}

/// No page's header reads: measured, with no height.
#[test]
fn a_member_whose_headers_all_fail_has_no_height() {
    let dir = TempDir::new("height-none");
    let pages = [garbage(), garbage()];

    assert_eq!(
        median_page_height(&cbz(&dir, "v01.cbz", &pages), Format::Zip),
        Ok(None),
        "a cbz"
    );
    assert_eq!(
        median_page_height(&folder(&dir, "v01", &pages), Format::Dir),
        Ok(None),
        "a folder"
    );
}

/// A page cut short in its body, which no decoder can decode, still gives
/// its header's height: the body is never decoded, nor read past the header.
#[test]
fn no_page_body_is_decoded() {
    let dir = TempDir::new("height-truncated");
    let mut page = png(1600);
    // Past the 33 bytes of signature and header, into the image data.
    page.truncate(60);

    assert_eq!(
        median_page_height(&cbz(&dir, "v01.cbz", &[page.clone()]), Format::Zip),
        Ok(Some(1600)),
        "a cbz"
    );
    assert_eq!(
        median_page_height(&folder(&dir, "v01", &[page]), Format::Dir),
        Ok(Some(1600)),
        "a folder"
    );
}

/// A page of each name `pages::is_page_name` admits gives its height, in a
/// folder and in a cbz, whose entries are read forward only. The fixtures
/// are each 5 wide and 7 high, so a width read for the height reads 5.
#[test]
fn every_page_format_reads_its_height() {
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/page-heights");
    let dir = TempDir::new("height-formats");
    for &extension in crate::pages::IMAGE_EXTENSIONS {
        let fixture = match extension {
            "jpeg" => "jpg",
            "tiff" => "tif",
            other => other,
        };
        let bytes = std::fs::read(fixtures.join(format!("page.{fixture}")))
            .unwrap_or_else(|e| panic!("a fixture for .{extension}: {e}"));
        let name = format!("page.{extension}");
        let held = dir.join(extension);
        std::fs::create_dir(&held).expect("creates the folder");
        std::fs::write(held.join(&name), &bytes).expect("writes the page");
        let zipped = dir.join(format!("{extension}.cbz"));
        write_zip(&zipped, [(name, &bytes)]);

        assert_eq!(
            median_page_height(&held, Format::Dir),
            Ok(Some(7)),
            ".{extension} in a folder"
        );
        assert_eq!(
            median_page_height(&zipped, Format::Zip),
            Ok(Some(7)),
            ".{extension} in a cbz"
        );
    }
}

/// A JPEG page is measured as it is drawn, turned by its EXIF orientation
/// where serve turns it (O679): the 5 by 7 fixture page tagged 5 to 8 is 5
/// high, and tagged 1 to 4 is 7, in a cbz and in a folder. EXIF that cannot be
/// read without guessing turns nothing: an orientation outside 1 to 8, or two
/// segments, which viewers follow differently.
#[test]
fn a_jpeg_page_is_measured_by_the_height_it_is_drawn_at() {
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/page-heights");
    let page = std::fs::read(fixtures.join("page.jpg")).expect("reads the fixture");
    let dir = TempDir::new("height-turned");
    let mut pages: Vec<(String, Vec<u8>, u32)> = (0..=9)
        .map(|orientation| {
            let drawn = if (5..=8).contains(&orientation) { 5 } else { 7 };
            (
                format!("orientation {orientation}"),
                with_exif_orientation(&page, orientation),
                drawn,
            )
        })
        .collect();
    for (what, first, last) in [("6, then 1", 6, 1), ("1, then 6", 1, 6)] {
        let tagged = with_exif_orientation(&with_exif_orientation(&page, last), first);
        pages.push((what.to_owned(), tagged, 7));
    }

    let measured: Vec<_> = pages
        .iter()
        .map(|(what, bytes, _)| {
            let held = dir.join(what);
            std::fs::create_dir(&held).expect("creates the folder");
            std::fs::write(held.join("page.jpg"), bytes).expect("writes the page");
            let zipped = dir.join(format!("{what}.cbz"));
            write_zip(&zipped, [("page.jpg", bytes)]);
            (
                what.clone(),
                median_page_height(&zipped, Format::Zip),
                median_page_height(&held, Format::Dir),
            )
        })
        .collect();

    let drawn: Vec<_> = pages
        .iter()
        .map(|(what, _, height)| (what.clone(), Ok(Some(*height)), Ok(Some(*height))))
        .collect();
    assert_eq!(measured, drawn, "(the page, in a cbz, in a folder)");
}

/// The JPEG XL fixture's codestream in a container: its signature and `ftyp`
/// boxes, a `free` box ending at each of `breaks` and one more sized so the
/// codestream starts at byte `at`, then a `jxlc` box holding the codestream
/// and `tail` bytes after it.
fn boxed_jxl(breaks: &[usize], at: usize, tail: usize) -> Vec<u8> {
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/page-heights");
    let codestream = std::fs::read(fixtures.join("page.jxl")).expect("reads the fixture");
    let size = |len: usize| u32::try_from(len).expect("a small box").to_be_bytes();
    let mut page = b"\0\0\0\x0cJXL \r\n\x87\n".to_vec();
    page.extend_from_slice(&size(20));
    page.extend_from_slice(b"ftypjxl \0\0\0\0jxl ");
    for end in breaks.iter().copied().chain([at - 8]) {
        page.extend_from_slice(&size(end - page.len()));
        page.extend_from_slice(b"free");
        page.resize(end, 0);
    }
    page.extend_from_slice(&size(8 + codestream.len() + tail));
    page.extend_from_slice(b"jxlc");
    assert_eq!(page.len(), at, "the codestream starts at byte {at}");
    page.extend_from_slice(&codestream);
    page.resize(page.len() + tail, 0);
    page
}

/// A JPEG XL codestream's header is read with one `read` (imagesize's
/// `jxl`), so a page reads its height from a cbz wherever its codestream
/// starts against the end of what `Kept` holds: at each byte from 8160 to
/// 8200, about the end of its first 8 KiB, and, behind a box ending at byte
/// 8192, from 16352 to 16392. A folder's page alike.
#[test]
fn a_jxl_page_reads_its_height_wherever_its_codestream_starts() {
    let dir = TempDir::new("height-jxl-straddle");
    let first = (8160..=8200).map(|at| (&[][..], at));
    let second = (16352..=16392).map(|at| (&[8192][..], at));
    let mut misread = Vec::new();
    for (breaks, at) in first.chain(second) {
        let page = boxed_jxl(breaks, at, 4096);
        let zipped = dir.join(format!("at-{at}.cbz"));
        write_zip(&zipped, [("page.jxl", &page)]);
        let held = dir.join(format!("at-{at}"));
        std::fs::create_dir(&held).expect("creates the folder");
        std::fs::write(held.join("page.jxl"), &page).expect("writes the page");

        let read = (
            median_page_height(&zipped, Format::Zip),
            median_page_height(&held, Format::Dir),
        );
        if read != (Ok(Some(7)), Ok(Some(7))) {
            misread.push((at, read));
        }
    }

    assert_eq!(
        misread,
        [],
        "(the codestream's first byte, (from a cbz, from a folder))"
    );
}

/// A reader of `bytes` counting what it hands out in `pulled`.
struct Counted<'a> {
    bytes: &'a [u8],
    pulled: &'a std::cell::Cell<usize>,
}

impl std::io::Read for Counted<'_> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.bytes.read(buf)?;
        self.pulled.set(self.pulled.get() + n);
        Ok(n)
    }
}

/// `Kept` reads a page 8 KiB past the last place its parser reads to, or to
/// the page's end, and no further: here the test is the parser, reading from
/// the start, then well past what is kept, then from inside what is kept to
/// past it, then to the page's end. Each read is answered whole.
#[test]
fn a_page_is_read_8_kib_past_its_parsers_last_place() {
    let page: Vec<u8> = (0..40 * 1024)
        .map(|at| u8::try_from(at % 251).expect("under 256"))
        .collect();
    let pulled = std::cell::Cell::new(0);
    let mut kept = Kept::new(Counted {
        bytes: &page,
        pulled: &pulled,
    });

    for start in [0, 20 * 1024, 28 * 1024 + 8, 40 * 1024 - 8] {
        let last = (start + 16).min(page.len());
        let mut read = [0; 16];
        kept.seek(SeekFrom::Start(start as u64)).expect("seeks");
        let n = kept.read(&mut read).expect("reads");

        assert_eq!(
            (&read[..n], pulled.get()),
            (&page[start..last], (last + 8 * 1024).min(page.len())),
            "(the bytes answered, the bytes read) from byte {start}"
        );
    }
}

/// A read that ends where what `Kept` holds ends reads no more of the page,
/// and `fill_buf` there reads on: the page is read further only once a
/// caller asks past what is kept.
#[test]
fn a_page_is_read_on_only_past_what_is_kept() {
    let page = vec![7; 40 * 1024];
    let pulled = std::cell::Cell::new(0);
    let mut kept = Kept::new(Counted {
        bytes: &page,
        pulled: &pulled,
    });
    let mut read = [0; 16];
    kept.read_exact(&mut read)
        .expect("reads the first 16 bytes");
    let held = pulled.get();

    kept.seek(SeekFrom::Start(held as u64 - 16)).expect("seeks");
    kept.read_exact(&mut read).expect("reads to what is kept");
    assert_eq!(pulled.get(), held, "a read to what is kept");
    let ahead = kept.fill_buf().expect("fills").len();
    assert_eq!(
        (ahead, pulled.get()),
        (1 + 8 * 1024, held + 1 + 8 * 1024),
        "(what fill_buf answers, the bytes read) where what is kept ends"
    );
}

/// A member gone, or of a format with no pages to list, is an error, not a
/// height of none: the caller leaves it unmeasured and asks again later.
#[test]
fn a_member_that_does_not_open_is_an_error() {
    let dir = TempDir::new("height-gone");

    assert!(
        median_page_height(&dir.join("gone.cbz"), Format::Zip).is_err(),
        "a cbz gone"
    );
    assert!(
        median_page_height(&dir.join("gone"), Format::Dir).is_err(),
        "a folder gone"
    );
    let not_a_zip = dir.join("v01.cbz");
    std::fs::write(&not_a_zip, garbage()).expect("writes the file");
    assert!(
        median_page_height(&not_a_zip, Format::Zip).is_err(),
        "a cbz that is not a zip"
    );
    let pages = cbz(&dir, "v02.cbz", &[png(1600)]);
    assert!(
        median_page_height(&pages, Format::Tar).is_err(),
        "a format with no page listing, whatever the file holds"
    );
}

/// A page that lists but does not open, as one gone between the listing and
/// its read, leaves the member unmeasured: an error naming that page, not the
/// height of the pages that opened, nor none. The caller measures it again
/// later. Every page of a folder links to nothing, or one of three does, where
/// the two that open, 1600 and 1200, would read 1600.
#[cfg(unix)]
#[test]
fn a_page_that_does_not_open_is_an_error() {
    let dir = TempDir::new("height-unopened");
    let gone = dir.join("gone");
    let every = folder(&dir, "every", &[]);
    for at in 0..2 {
        std::os::unix::fs::symlink(
            gone.join(at.to_string()),
            every.join(format!("{at:03}.png")),
        )
        .expect("links a page to nothing");
    }
    let one = folder(&dir, "one", &[png(1600), png(1200)]);
    std::os::unix::fs::symlink(gone.join("2"), one.join("002.png"))
        .expect("links a page to nothing");

    for (case, member, page) in [
        ("every page", &every, "000.png"),
        ("one page of three", &one, "002.png"),
    ] {
        let answer = median_page_height(member, Format::Dir);
        let named = format!("{}: ", member.join(page).display());
        assert!(
            answer.as_ref().is_err_and(|why| why.starts_with(&named)),
            "{case}: {answer:?}"
        );
    }
}

/// A page whose read fails, as a zip entry's does when its archive's share
/// goes and the system says so, is an error, even with `EINVAL`, which reads
/// as `InvalidInput`; a page cut short in its header, of bytes no parser
/// reads, or whose stream a decompressor refuses, has no height. Taken for no
/// height, the failed read would store the member as measured with none, for
/// good; taken for a failed read, the refused stream would leave it
/// unmeasured for good.
#[test]
fn a_page_whose_read_fails_is_an_error() {
    struct Failing(fn() -> io::Error);
    impl Read for Failing {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            Err((self.0)())
        }
    }
    // EIO, as the system answers a read of a share that went away.
    let failed = || io::Error::from_raw_os_error(5);
    // EINVAL: the system's answer, though its kind is `InvalidInput`.
    let invalid = || io::Error::from_raw_os_error(22);
    // As zstd answers a frame it does not know.
    let refused = || io::Error::other("Unknown frame descriptor");
    let code = |page: io::Result<Option<(u32, u32)>>| page.map_err(|e| e.raw_os_error());
    let page = png(1600);

    assert_eq!(
        code(size_of(Kept::new(Failing(failed)))),
        Err(Some(5)),
        "a read that fails"
    );
    assert_eq!(
        code(size_of(Kept::new(Failing(invalid)))),
        Err(Some(22)),
        "a read the system answers with EINVAL"
    );
    assert_eq!(
        code(size_of(Kept::new(Failing(refused)))),
        Ok(None),
        "a stream a decompressor refuses"
    );
    assert_eq!(
        code(size_of(Kept::new(&page[..8]))),
        Ok(None),
        "a header cut short"
    );
    assert_eq!(
        code(size_of(Kept::new(&garbage()[..]))),
        Ok(None),
        "bytes no parser reads"
    );
    assert_eq!(
        code(size_of(Kept::new(&page[..]))),
        Ok(Some((1, 1600))),
        "a page"
    );
}

/// `dir/name`, a cbz holding `pages` in order, the `corrupt`th packed by
/// zstd and its frame's magic zeroed, so its bytes read and do not decode.
fn cbz_with_a_corrupt_zstd_page(
    dir: &Path,
    name: &str,
    pages: &[Vec<u8>],
    corrupt: usize,
) -> PathBuf {
    use std::io::Write as _;
    let path = dir.join(name);
    let packed = |method| {
        zip::write::SimpleFileOptions::default()
            .last_modified_time(zip::DateTime::default())
            .compression_method(method)
    };
    let mut zip = zip::ZipWriter::new(File::create(&path).expect("creates the cbz"));
    for (at, page) in pages.iter().enumerate() {
        let method = if at == corrupt {
            zip::CompressionMethod::Zstd
        } else {
            zip::CompressionMethod::Stored
        };
        zip.start_file(format!("{at:03}.png"), packed(method))
            .expect("starts a page");
        zip.write_all(page).expect("writes a page");
    }
    zip.finish().expect("finishes the cbz");
    let start = {
        let mut archive =
            zip::ZipArchive::new(File::open(&path).expect("opens the cbz")).expect("reads it");
        let entry = archive
            .by_name(&format!("{corrupt:03}.png"))
            .expect("the zstd page");
        entry
            .data_start()
            .expect("an opened entry knows where its data starts")
    };
    let mut bytes = std::fs::read(&path).expect("reads the cbz");
    let at = usize::try_from(start).expect("a small cbz");
    assert_eq!(
        bytes[at..at + 4],
        [0x28, 0xB5, 0x2F, 0xFD],
        "the fixture: a zstd frame starts there"
    );
    bytes[at..at + 4].fill(0);
    std::fs::write(&path, bytes).expect("writes the cbz back");
    path
}

/// A page whose bytes read and do not decode, a zstd stream whose frame is
/// corrupt, gives no height and is skipped, as a page whose header does not
/// read is: pages 1600, 1200 (the corrupt one) and 1200 are a copy 1600
/// high, where read whole they are 1200, and the corrupt page alone is a copy
/// measured with none. Taken for a failed read, it would leave its copy
/// unmeasured for good.
#[test]
fn a_page_that_reads_and_does_not_decode_is_skipped() {
    let dir = TempDir::new("height-undecoded");
    let three =
        cbz_with_a_corrupt_zstd_page(&dir, "three.cbz", &[png(1600), png(1200), png(1200)], 1);
    let alone = cbz_with_a_corrupt_zstd_page(&dir, "alone.cbz", &[png(1200)], 0);

    assert_eq!(
        [
            median_page_height(&three, Format::Zip),
            median_page_height(&alone, Format::Zip)
        ],
        [Ok(Some(1600)), Ok(None)],
        "(beside two pages, alone)"
    );
}

/// A reflowable book's pages are text, so it has no page height, and is
/// not opened to find that out.
#[test]
fn a_reflowable_book_has_no_height() {
    let dir = TempDir::new("height-reflow");

    assert_eq!(
        median_page_height(&dir.join("gone.epub"), Format::EpubReflow),
        Ok(None)
    );
}

/// A RAR's pages are read through its backend: the fixture's five pages are
/// each 148 high.
#[cfg(rar)]
#[test]
fn a_rar_is_measured_by_its_pages() {
    let rar = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/rar/rar4.rar");

    assert_eq!(median_page_height(&rar, Format::Rar), Ok(Some(148)));
}

/// A zip's count gives each page's drawn width and height, in page order: a
/// single, a page twice as wide, and one stored on its side, which its EXIF
/// orientation turns upright.
#[test]
fn an_archives_pages_are_sized_as_they_are_drawn() {
    let dir = TempDir::new("sizes-drawn");
    let pages = [
        jpeg_page(100, 150),
        jpeg_page(200, 150),
        with_exif_orientation(&jpeg_page(150, 100), 6),
    ];

    assert_eq!(
        count_member(&cbz(&dir, "v01.cbz", &pages)),
        Ok(crate::Counted {
            pages: 3,
            layout: None,
            page_sizes: PageSizes::Read(vec![Some((100, 150)), Some((200, 150)), Some((100, 150))]),
        })
    );
}

/// A page with no size holds its place, so the double after it is still the
/// third page: left out, it would give every later page the size of the next.
#[test]
fn a_page_whose_header_does_not_read_keeps_its_place() {
    let dir = TempDir::new("sizes-unread");
    let pages = [
        jpeg_page(100, 150),
        b"not an image".to_vec(),
        jpeg_page(200, 150),
        with_exif_orientation(&jpeg_page(150, 100), 6),
    ];

    assert_eq!(
        count_member(&cbz(&dir, "v01.cbz", &pages)).map(|counted| counted.page_sizes),
        Ok(PageSizes::Read(vec![
            Some((100, 150)),
            None,
            Some((200, 150)),
            Some((100, 150))
        ]))
    );
}

/// An entry the archive lists and the zip reader refuses to open, its local
/// header damaged, is a page with no size at its own index, as it is a page
/// the count holds; the copy's height is taken from the pages that open.
#[test]
fn a_page_the_zip_reader_refuses_keeps_its_place() {
    let dir = TempDir::new("sizes-refused");
    let pages = [
        jpeg_page(100, 150),
        jpeg_page(100, 170),
        jpeg_page(200, 150),
    ];
    let path = cbz(&dir, "v01.cbz", &pages);
    let mut bytes = std::fs::read(&path).expect("reads the cbz");
    let second = bytes
        .windows(4)
        .enumerate()
        .filter(|(_, window)| window == b"PK\x03\x04")
        .nth(1)
        .map(|(at, _)| at)
        .expect("the second page's local header");
    bytes[second] = 0;
    std::fs::write(&path, bytes).expect("writes the cbz back");

    assert_eq!(
        count_member(&path).map(|counted| (counted.pages, counted.page_sizes)),
        Ok((
            3,
            PageSizes::Read(vec![Some((100, 150)), None, Some((200, 150))])
        ))
    );
    assert_eq!(median_page_height(&path, Format::Zip), Ok(Some(150)));
}

/// Each RAR fixture with pages is sized as a zip of those pages is, one entry
/// a page: an empty page has no size in either.
#[cfg(rar)]
#[test]
fn a_rar_is_sized_as_its_zip_is() {
    let dir = TempDir::new("sizes-rar");
    let fixtures: Vec<_> = crate::test_support::rar_fixtures()
        .into_iter()
        .filter(|fixture| !fixture.pages.is_empty())
        .collect();
    assert!(!fixtures.is_empty(), "no RAR fixture counts");
    for fixture in fixtures {
        let file = &fixture.file;
        let pages = crate::read_edition(std::slice::from_ref(&fixture.path))
            .unwrap_or_else(|e| panic!("{file}: {e}"));
        let zipped = dir.join(format!("{file}.cbz"));
        write_zip(
            &zipped,
            pages.into_iter().map(|page| (page.name, page.bytes)),
        );

        let counted = count_member(&fixture.path);
        let sized = match &counted {
            Ok(crate::Counted {
                page_sizes: PageSizes::Read(sizes),
                ..
            }) => Some(sizes.len()),
            _ => None,
        };
        assert_eq!(sized, Some(fixture.pages.len()), "{file}: {counted:?}");
        assert_eq!(counted, count_member(&zipped), "{file}, and its zip");
    }
}

/// A PDF's boxes are in its layout, so its count measures no page.
#[cfg(pdf)]
#[test]
fn a_pdf_gives_no_page_sizes() {
    let dir = TempDir::new("sizes-pdf");
    let path = crate::test_support::copy_pdf_fixture("colours.pdf", &dir.join("colours.pdf"));

    assert_eq!(
        count_member(&path).map(|counted| (counted.pages, counted.page_sizes)),
        Ok((5, PageSizes::InLayout))
    );
}

/// A page whose image header declares width or height zero reads as `None`,
/// rather than passing zero dimensions to spread detection.
#[test]
fn a_zero_dimension_image_header_reads_no_size() {
    let png_header = |width: u32, height: u32| {
        let mut bytes = b"\x89PNG\r\n\x1a\n".to_vec();
        bytes.extend_from_slice(&13u32.to_be_bytes());
        bytes.extend_from_slice(b"IHDR");
        bytes.extend_from_slice(&width.to_be_bytes());
        bytes.extend_from_slice(&height.to_be_bytes());
        bytes.extend_from_slice(&[8, 0, 0, 0, 0, 0, 0, 0, 0]);
        bytes
    };
    for (width, height) in [(0, 150), (150, 0), (0, 0)] {
        let got =
            size_of(std::io::Cursor::new(png_header(width, height))).expect("header read succeeds");
        assert_eq!(got, None, "{width}x{height} header");
    }
}
