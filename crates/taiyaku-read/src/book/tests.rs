use super::*;
use std::{fmt::Write as _, path::PathBuf};

use crate::test_support::TempDir;

#[test]
fn a_text_only_epub_has_an_empty_image_listing() {
    let dir = TempDir::new("epub-image-list");
    let path = crate::test_support::epub(&dir, "text.epub", &["One paragraph."]);
    let file = File::open(&path).unwrap();
    let (book, images) = book_with_images(&path, &file).unwrap();
    assert_eq!(book.blocks[0].text, "One paragraph.");
    assert_eq!(images, Some(vec![]));
}

/// An EPUB whose package sits at `package_path`, listing `manifest` (id, href,
/// media type) and reading `spine` (ids) in that order, with `files` (archive
/// path, contents) written into the archive in the order given.
struct Epub<'a> {
    package_path: &'a str,
    manifest: &'a [(&'a str, &'a str, &'a str)],
    spine: &'a [&'a str],
    files: &'a [(&'a str, &'a str)],
}

const XHTML: &str = "application/xhtml+xml";

#[cfg(unix)]
#[test]
fn bounded_epub_images_stay_with_the_parsed_book_when_its_path_is_replaced() {
    let dir = TempDir::new("epub-open-images");
    let replacement = TempDir::new("epub-replacement-images");
    let write = |dir: &Path, text: &str, art: &str| {
        Epub {
            package_path: "content.opf",
            manifest: &[("d", "doc.xhtml", XHTML), ("f", "cover.png", "image/png")],
            spine: &["d"],
            files: &[("doc.xhtml", &xhtml(text)), ("cover.png", art)],
        }
        .write(dir)
    };
    let path = write(&dir, "<p>Original text.</p>", "original image");
    let file = File::open(&path).unwrap();
    let (book, images) = open_book_with_images(&path, &file).unwrap();
    let mut images = images.unwrap();
    std::fs::rename(
        write(&replacement, "<p>New text.</p>", "replacement image"),
        &path,
    )
    .unwrap();

    assert_eq!(book.blocks[0].text, "Original text.");
    assert_eq!(images.names(), ["cover.png"]);
    let mut remaining = 512;
    let art = images
        .bounded_page("cover.png", 512, &mut remaining)
        .unwrap();
    assert_eq!(art.bytes, b"original image");
    assert_eq!(
        crate::archive_page(&path, "cover.png").unwrap().bytes,
        b"replacement image"
    );
}

impl Epub<'_> {
    fn write(&self, dir: &Path) -> PathBuf {
        let mut items = String::new();
        for (id, href, media) in self.manifest {
            write!(
                items,
                r#"<item id="{id}" href="{href}" media-type="{media}"/>"#
            )
            .expect("write");
        }
        let mut itemrefs = String::new();
        for id in self.spine {
            write!(itemrefs, r#"<itemref idref="{id}"/>"#).expect("write");
        }
        let package = format!(
            r#"<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title> Beowulf </dc:title><dc:language>en-US</dc:language></metadata>
  <manifest>{items}</manifest>
  <spine>{itemrefs}</spine>
</package>"#
        );
        let container = format!(
            r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="{}" media-type="application/oebps-package+xml"/></rootfiles>
</container>"#,
            self.package_path
        );

        let path = dir.join("book.epub");
        let file = std::fs::File::create(&path).expect("create");
        let mut zip = zip::ZipWriter::new(file);
        let mut put = |name: &str, text: &str| {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .expect("start");
            std::io::Write::write_all(&mut zip, text.as_bytes()).expect("write");
        };
        put("mimetype", "application/epub+zip");
        put("META-INF/container.xml", &container);
        put(self.package_path, &package);
        for (name, text) in self.files {
            put(name, text);
        }
        zip.finish().expect("finish");
        path
    }
}

fn xhtml(body: &str) -> String {
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title><style>p {{ x: y }}</style></head>
<body>{body}</body></html>"#
    )
}

/// One spine document, `doc.xhtml`, beside the package at the archive root.
fn one_document(dir: &Path, body: &str) -> Book {
    let doc = xhtml(body);
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("d", "doc.xhtml", XHTML)],
        spine: &["d"],
        files: &[("doc.xhtml", &doc)],
    }
    .write(dir);
    read_book(&path).expect("reads")
}

fn texts(book: &Book) -> Vec<(BlockKind, &str)> {
    book.blocks
        .iter()
        .map(|b| (b.kind, b.text.as_str()))
        .collect()
}

#[test]
fn documents_are_read_in_spine_order_not_manifest_or_archive_order() {
    let dir = TempDir::new("book");
    let (one, two, three) = (
        xhtml("<p>one</p>"),
        xhtml("<p>two</p>"),
        xhtml("<p>three</p>"),
    );
    let path = Epub {
        package_path: "content.opf",
        manifest: &[
            ("c", "c.xhtml", XHTML),
            ("a", "a.xhtml", XHTML),
            ("b", "b.xhtml", XHTML),
        ],
        spine: &["a", "b", "c"],
        files: &[("b.xhtml", &two), ("c.xhtml", &three), ("a.xhtml", &one)],
    }
    .write(dir.path());

    let book = read_book(&path).expect("reads");
    let read: Vec<&str> = book.blocks.iter().map(|b| b.text.as_str()).collect();
    assert_eq!(read, ["one", "two", "three"]);
}

#[test]
fn headings_are_h1_to_h6_and_a_heading_dressed_as_a_paragraph_stays_one() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        r#"<h2>CHAPTER ONE</h2><h4>THE BOY WHO LIVED</h4>
           <p class="chapter-title"><span class="caps">VI</span></p><p>Text.</p>"#,
    );
    assert_eq!(
        texts(&book),
        [
            (BlockKind::Heading, "CHAPTER ONE"),
            (BlockKind::Heading, "THE BOY WHO LIVED"),
            (BlockKind::Paragraph, "VI"),
            (BlockKind::Paragraph, "Text."),
        ]
    );
}

#[test]
fn inline_markup_joins_its_block_and_whitespace_collapses() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<p class=\"first\"><span class=\"drop\">N</span>ot for the\n   first <i>time</i>,\nan argu\u{ad}ment<br/>broke&#160;&#160;out.</p>",
    );
    assert_eq!(
        texts(&book),
        [(
            BlockKind::Paragraph,
            "Not for the first time, an argument broke out."
        )]
    );
}

#[test]
fn an_element_holding_only_no_break_spaces_is_no_block() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<div id=\"ch1\">&#160;</div><h2>제 <span>1</span> 장</h2>",
    );
    assert_eq!(texts(&book), [(BlockKind::Heading, "제 1 장")]);
}

#[test]
fn a_nested_block_is_its_own_block_after_its_parents_own_text() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<blockquote>Addressed: <p>Mr. H. Potter</p><p>The Cupboard under the Stairs</p></blockquote><p>After.</p>",
    );
    assert_eq!(
        texts(&book),
        [
            (BlockKind::Paragraph, "Addressed:"),
            (BlockKind::Paragraph, "Mr. H. Potter"),
            (BlockKind::Paragraph, "The Cupboard under the Stairs"),
            (BlockKind::Paragraph, "After."),
        ]
    );
}

#[test]
fn loose_text_between_paragraphs_is_a_block_of_its_own_in_order() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<h3>PART ONE</h3>All happy families.<p>Everything was confusion.</p>On the third day<p>Next.</p>",
    );
    assert_eq!(
        texts(&book),
        [
            (BlockKind::Heading, "PART ONE"),
            (BlockKind::Paragraph, "All happy families."),
            (BlockKind::Paragraph, "Everything was confusion."),
            (BlockKind::Paragraph, "On the third day"),
            (BlockKind::Paragraph, "Next."),
        ]
    );
}

#[test]
fn a_heading_holding_a_nested_block_keeps_its_text_on_both_sides_a_heading() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<h2>CHAPTER <div>ONE</div> ENDS</h2>");
    assert_eq!(
        texts(&book),
        [
            (BlockKind::Heading, "CHAPTER"),
            (BlockKind::Paragraph, "ONE"),
            (BlockKind::Heading, "ENDS"),
        ]
    );
}

#[test]
fn script_and_head_text_is_never_read() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<script>var x = 1;</script><p>Kept.</p>");
    assert_eq!(texts(&book), [(BlockKind::Paragraph, "Kept.")]);
}

#[test]
fn ids_name_the_document_and_count_only_the_blocks_it_kept() {
    let dir = TempDir::new("book");
    let (first, second) = (xhtml("<p>a</p><div> </div><p>b</p>"), xhtml("<p>c</p>"));
    let path = Epub {
        package_path: "OEBPS/content.opf",
        manifest: &[
            ("one", "text/one.xhtml", XHTML),
            ("two", "text/two.xhtml", XHTML),
        ],
        spine: &["one", "two"],
        files: &[
            ("OEBPS/text/one.xhtml", &first),
            ("OEBPS/text/two.xhtml", &second),
        ],
    }
    .write(dir.path());

    let ids: Vec<(String, usize)> = read_book(&path)
        .expect("reads")
        .blocks
        .into_iter()
        .map(|b| (b.id.document, b.id.ordinal))
        .collect();
    assert_eq!(
        ids,
        [
            ("OEBPS/text/one.xhtml".to_string(), 0),
            ("OEBPS/text/one.xhtml".to_string(), 1),
            ("OEBPS/text/two.xhtml".to_string(), 0),
        ]
    );
}

#[test]
fn an_href_is_resolved_against_the_packages_directory_through_dot_dot_and_escapes() {
    let dir = TempDir::new("book");
    let doc = xhtml("<p>found</p>");
    let path = Epub {
        package_path: "epub/content.opf",
        manifest: &[("d", "../text/chapter%201.xhtml#start", XHTML)],
        spine: &["d"],
        files: &[("text/chapter 1.xhtml", &doc)],
    }
    .write(dir.path());

    let book = read_book(&path).expect("reads");
    assert_eq!(book.blocks[0].id.document, "text/chapter 1.xhtml");
    assert_eq!(book.blocks[0].text, "found");
}

#[test]
fn an_href_climbing_out_of_the_archive_is_refused() {
    let dir = TempDir::new("book");
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("d", "../outside.xhtml", XHTML)],
        spine: &["d"],
        files: &[],
    }
    .write(dir.path());

    let error = read_book(&path).expect_err("refused");
    assert!(error.contains("climbs out of the archive"), "{error}");
}

#[test]
fn a_spine_item_that_is_not_a_document_is_passed_over() {
    let dir = TempDir::new("book");
    let doc = xhtml("<p>text</p>");
    let path = Epub {
        package_path: "content.opf",
        manifest: &[
            ("img", "cover.jpg", "image/jpeg"),
            ("d", "doc.xhtml", XHTML),
        ],
        spine: &["img", "d"],
        files: &[("doc.xhtml", &doc)],
    }
    .write(dir.path());

    assert_eq!(
        texts(&read_book(&path).expect("reads")),
        [(BlockKind::Paragraph, "text")]
    );
}

#[test]
fn a_document_that_is_not_well_formed_is_refused_by_name() {
    let dir = TempDir::new("book");
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("d", "broken.xhtml", XHTML)],
        spine: &["d"],
        files: &[("broken.xhtml", "<html><body><p>unclosed</body></html>")],
    }
    .write(dir.path());

    let error = read_book(&path).expect_err("refused");
    assert!(error.contains("broken.xhtml"), "{error}");
    assert!(error.contains("book.epub"), "{error}");
}

/// `inner` inside `depth` elements, each opened by `open` and closed by
/// `close`.
fn nested(depth: usize, open: &str, close: &str, inner: &str) -> String {
    format!("{}{inner}{}", open.repeat(depth), close.repeat(depth))
}

/// How many elements below `body` reach [`MAX_DEPTH`] exactly: `html` and
/// `body` are the first two.
const TO_THE_BOUND: usize = MAX_DEPTH - 2;

/// The environment variable that makes
/// [`a_document_nested_past_any_stack_is_refused_and_never_walked`] the child
/// of itself, its value the walker the child feeds the document to.
const ABYSS_CHILD: &str = "TAIYAKU_TEST_ABYSS_CHILD";

/// A document nested 100,000 elements deep, about 1.3 MB of markup, is
/// refused by name through each way a document is walked, and never walked:
/// each walker calls itself once a level, and so deep a walk overruns any
/// thread's stack. That ends the process on a signal, which no test in the
/// same process outlives to report, so each walker is fed the document in a
/// child running this test again. "1 passed", because a filter that matched
/// nothing passes too.
#[test]
fn a_document_nested_past_any_stack_is_refused_and_never_walked() {
    const DEPTH: usize = 100_000;
    if let Some(walker) = std::env::var_os(ABYSS_CHILD) {
        let dir = TempDir::new("book-abyss");
        let deep = xhtml(&nested(DEPTH, "<span>", "</span>", "text"));
        let shallow = xhtml("<p>Text.</p>");
        let item = |id: &str, href: &str| {
            format!(r#"<item id="{id}" href="{href}" media-type="{XHTML}"/>"#)
        };
        let write = |manifest: &str, spine: &str, guide: &str| {
            CustomEpub {
                filename: "book.epub",
                package_path: "content.opf",
                opf_version: "2.0",
                metadata: "",
                manifest,
                spine,
                guide,
                files: &[
                    ("deep.xhtml", deep.as_bytes()),
                    ("shallow.xhtml", shallow.as_bytes()),
                ],
            }
            .write(dir.path())
        };
        let both = item("deep", "deep.xhtml") + &item("shallow", "shallow.xhtml");
        match walker.to_str().expect("a walker's name") {
            // `walk_spine0_lone`, looking in the first spine document for a
            // lone image to call the cover.
            "lone" => {
                let path = write(&both, r#"<itemref idref="deep"/>"#, "");
                assert_eq!(epub_cover(&path).map(|cover| cover.is_some()), Ok(false));
                let error = read_book(&path).expect_err("refused");
                assert!(error.contains("book.epub: deep.xhtml: "), "{error}");
                assert!(error.contains("nested"), "{error}");
            }
            // `Walk`, reading a spine document's blocks. The first spine
            // document is shallow, so the cover's walk meets nothing deep.
            "blocks" => {
                let spine = r#"<itemref idref="shallow"/><itemref idref="deep"/>"#;
                let error = read_book(&write(&both, spine, "")).expect_err("refused");
                assert!(error.contains("book.epub: deep.xhtml: "), "{error}");
                assert!(error.contains("nested"), "{error}");
            }
            // `first_raster_in`, looking in the document the guide calls the
            // cover for its image. No cover is found there, and the book is
            // read all the same: the spine holds nothing deep.
            "wrapper" => {
                let guide = r#"<reference type="cover" href="deep.xhtml"/>"#;
                let path = write(&both, r#"<itemref idref="shallow"/>"#, guide);
                assert_eq!(epub_cover(&path).map(|cover| cover.is_some()), Ok(false));
                let book = read_book(&path).expect("read");
                assert_eq!(texts(&book), [(BlockKind::Paragraph, "Text.")]);
                assert_eq!(book.cover_entry, None);
            }
            other => panic!("no walker is called `{other}`"),
        }
        return;
    }
    let exe = std::env::current_exe().expect("the test binary's own path");
    for walker in ["lone", "blocks", "wrapper"] {
        let ran = std::process::Command::new(&exe)
            .args([
                "--exact",
                "book::tests::a_document_nested_past_any_stack_is_refused_and_never_walked",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(ABYSS_CHILD, walker)
            .output()
            .expect("the test binary runs again");
        let stdout = String::from_utf8_lossy(&ran.stdout);
        let stderr = String::from_utf8_lossy(&ran.stderr);
        assert!(
            ran.status.success(),
            "{walker}: {}\n{stdout}\n{stderr}",
            ran.status
        );
        assert!(stdout.contains("1 passed"), "{walker}:\n{stdout}\n{stderr}");
    }
}

/// [`MAX_DEPTH`] is the last depth read, on a test thread's stack and through
/// the costliest thing to nest: a link, whose walk calls three functions a
/// level where a `span`'s calls two. One element deeper is refused whatever
/// the element.
#[test]
fn a_document_nested_to_the_bound_is_read_and_one_deeper_is_refused() {
    let dir = TempDir::new("book-depth");
    for (open, close) in [
        (r##"<a href="#x">"##, "</a>"),
        ("<div>", "</div>"),
        ("<ruby>", "</ruby>"),
    ] {
        let book = one_document(dir.path(), &nested(TO_THE_BOUND, open, close, "Text."));
        assert_eq!(texts(&book), [(BlockKind::Paragraph, "Text.")], "{open}");

        let path = Epub {
            package_path: "content.opf",
            manifest: &[("d", "deep.xhtml", XHTML)],
            spine: &["d"],
            files: &[(
                "deep.xhtml",
                &xhtml(&nested(TO_THE_BOUND + 1, open, close, "Text.")),
            )],
        }
        .write(dir.path());
        let error = read_book(&path).expect_err("refused");
        assert_eq!(
            error,
            format!(
                "{}: deep.xhtml: an element is nested more than {MAX_DEPTH} deep",
                path.display()
            ),
            "{open}"
        );
    }
    // An element one deeper than the bound is refused wherever it stands
    // among its siblings, after text as well as first.
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("d", "deep.xhtml", XHTML)],
        spine: &["d"],
        files: &[(
            "deep.xhtml",
            &xhtml(&nested(TO_THE_BOUND, "<span>", "</span>", "Text.<br/>")),
        )],
    }
    .write(dir.path());
    let error = read_book(&path).expect_err("refused");
    assert!(error.contains("nested more than"), "{error}");
}

/// An entry's text is read to its limit and no further: an entry a few
/// kilobytes long in the archive can inflate to gigabytes, and one read whole
/// takes the process's memory with it. An entry at the limit is read, and one
/// past it is refused by name and by size, a character cut by the read
/// included, which must not read as text that is not UTF-8. The read stops a
/// byte past the limit, so the character that is cut begins at that byte.
#[test]
fn an_entrys_text_is_read_to_its_limit_and_refused_by_name_past_it() {
    let mut zip = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    for (name, bytes) in [
        ("at.txt", "four".as_bytes()),
        ("over.txt", b"fiver"),
        ("cut.txt", "fouré".as_bytes()),
        ("latin1.txt", b"\xe9"),
    ] {
        zip.start_file(name, zip::write::SimpleFileOptions::default())
            .expect("start");
        std::io::Write::write_all(&mut zip, bytes).expect("write");
    }
    let mut archive = zip::ZipArchive::new(zip.finish().expect("finish")).expect("opens");
    let mut source = Source::new(&mut archive);

    assert_eq!(source.text("at.txt", 4), Ok("four".to_string()));
    for name in ["over.txt", "cut.txt"] {
        assert_eq!(
            source.text(name, 4),
            Err(format!("{name}: more than 4 bytes of text")),
        );
    }
    let error = source.text("latin1.txt", 4).expect_err("not UTF-8");
    assert!(error.contains("UTF-8"), "{error}");
}

/// The package is read to the same limit as a document, here past it by its
/// padding alone: the limit is on what an entry inflates to, whatever it holds.
#[test]
fn a_package_past_the_text_limit_is_refused_by_name() {
    let dir = TempDir::new("book-package-limit");
    let padding = " ".repeat(usize::try_from(MAX_TEXT_BYTES).expect("fits"));
    let path = CustomEpub {
        filename: "book.epub",
        package_path: "content.opf",
        opf_version: "2.0",
        metadata: &padding,
        manifest: r#"<item id="d" href="doc.xhtml" media-type="application/xhtml+xml"/>"#,
        spine: r#"<itemref idref="d"/>"#,
        guide: "",
        files: &[("doc.xhtml", xhtml("<p>Text.</p>").as_bytes())],
    }
    .write(dir.path());

    let error = read_book(&path).expect_err("refused");
    assert_eq!(
        error,
        format!(
            "{}: content.opf: more than {MAX_TEXT_BYTES} bytes of text",
            path.display()
        )
    );
    assert_eq!(epub_cover(&path).map(|cover| cover.is_some()), Err(error));
}

/// `doc.xhtml` holding `document` whole, alone in a book's spine.
fn whole_document(dir: &Path, document: &str) -> PathBuf {
    Epub {
        package_path: "content.opf",
        manifest: &[("d", "doc.xhtml", XHTML)],
        spine: &["d"],
        files: &[("doc.xhtml", document)],
    }
    .write(dir)
}

/// `body` in a document whose DOCTYPE declares `entities`.
fn with_entities(entities: &str, body: &str) -> String {
    format!("<!DOCTYPE html [{entities}]><html><body>{body}</body></html>")
}

/// What a file that takes too much to parse is refused with.
fn past_parsing() -> String {
    format!(
        "more than {MAX_TEXT_BYTES} bytes to parse, its entities expanded and its names looked for"
    )
}

/// What `read_book` refuses `path` with, past the path and the document.
fn refusal(path: &Path) -> String {
    let error = read_book(path).map(|_| "read").expect_err("refused");
    let named = format!("{}: doc.xhtml: ", path.display());
    error
        .strip_prefix(&named)
        .unwrap_or_else(|| panic!("names the document: {error}"))
        .to_owned()
}

/// A few kilobytes of archive that name one large entity over and over, in
/// text or in an attribute, or nest small ones, are refused before the parser
/// expands them. Forty megabytes of text here, where a thousand names would be
/// a gigabyte.
#[test]
fn a_document_whose_entities_expand_past_the_text_limit_is_refused() {
    let dir = TempDir::new("book-entities");
    let past = past_parsing();
    let large = format!(r#"<!ENTITY e "{}">"#, "x ".repeat(1 << 19));
    // Within the 255 references the parser follows inside one.
    let nested = format!(
        r#"<!ENTITY inner "{}"><!ENTITY outer "{}">"#,
        "x ".repeat(1 << 13),
        "&inner;".repeat(250)
    );
    for (what, document) in [
        ("text", with_entities(&large, &"&e;".repeat(40))),
        (
            "attributes",
            with_entities(&large, &r#"<i title="&e;&e;"/>"#.repeat(20)),
        ),
        (
            "nested",
            with_entities(&nested, &"<p>&outer;</p>".repeat(10)),
        ),
    ] {
        let path = whole_document(dir.path(), &document);
        assert_eq!(refusal(&path), past, "{what}");
        assert_eq!(
            epub_cover(&path).map(|cover| cover.is_some()),
            Ok(false),
            "{what}: a cover is looked for there and none found"
        );
    }
}

/// The package and the container are parsed under the same limits.
#[test]
fn a_package_or_container_whose_entities_expand_is_refused() {
    let dir = TempDir::new("book-package-entities");
    let doctype = format!(r#"<!DOCTYPE p [<!ENTITY e "{}">]>"#, "x ".repeat(1 << 19));
    let references = "&e;".repeat(40);
    let container = |inner: &str| {
        format!(r#"{doctype}<container><rootfile full-path="c.opf"/>{inner}</container>"#)
    };
    let plain = r#"<container><rootfile full-path="c.opf"/></container>"#.to_owned();
    for (name, container, package) in [
        (
            "META-INF/container.xml",
            container(&references),
            "<package/>".to_owned(),
        ),
        (
            "c.opf",
            plain,
            format!("{doctype}<package><title>{references}</title></package>"),
        ),
    ] {
        let path = dir.path().join("book.epub");
        let mut zip = zip::ZipWriter::new(File::create(&path).expect("create"));
        for (name, text) in [("META-INF/container.xml", container), ("c.opf", package)] {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .expect("start");
            std::io::Write::write_all(&mut zip, text.as_bytes()).expect("write");
        }
        zip.finish().expect("finish");
        let error = format!("{}: {name}: {}", path.display(), past_parsing());
        assert_eq!(read_book(&path).err().as_ref(), Some(&error));
        assert_eq!(epub_cover(&path).err().as_ref(), Some(&error));
    }
}

/// Entities as books use them are read: none declared under a DOCTYPE, a few
/// small ones of the book's own, one inside another, in text and in an
/// attribute, and a named reference no DOCTYPE declares.
#[test]
fn a_document_with_a_few_small_entities_is_read() {
    let dir = TempDir::new("book-small-entities");
    let document = with_entities(
        r#"<!ENTITY house "A &amp; B"><!ENTITY imprint '&house; <i>Books</i>'>"#,
        r#"<p>&imprint;,&nbsp;caf&eacute;</p><p>&house;<img src="a.png" alt="&house;"/></p>"#,
    );
    let book = read_book(&whole_document(dir.path(), &document)).expect("reads");
    assert_eq!(
        texts(&book),
        [
            (BlockKind::Paragraph, "A & B Books, café"),
            (BlockKind::Paragraph, "A & B"),
        ]
    );
    assert!(
        matches!(&book.blocks[1].marks[0].kind, MarkKind::Image { alt, .. } if alt == "A & B"),
        "{:?}",
        book.blocks[1].marks
    );
}

/// A document parses to [`MAX_NODES`] nodes and no more, however few bytes
/// each takes: elements, and elements an entity holds.
#[test]
fn a_document_of_too_many_nodes_is_refused() {
    let dir = TempDir::new("book-nodes");
    let most = usize::try_from(MAX_NODES).expect("fits");
    // `html` and `body` are two, and the text one.
    let at_the_limit =
        |more: usize| with_entities("", &format!("{}t", "<a/>".repeat(most - 3 + more)));
    let book = read_book(&whole_document(dir.path(), &at_the_limit(0))).expect("reads");
    assert_eq!(texts(&book), [(BlockKind::Paragraph, "t")]);

    let past = format!("more than {MAX_NODES} elements, comments and runs of text");
    let path = whole_document(dir.path(), &at_the_limit(1));
    assert_eq!(refusal(&path), past);
    let entity = format!(r#"<!ENTITY e "{}">"#, "<a/>".repeat(1000));
    let path = whole_document(
        dir.path(),
        &with_entities(&entity, &"&e;".repeat(most / 1000)),
    );
    assert_eq!(refusal(&path), past);
}

/// What a book keeps is bounded over all its documents: a spine that names one
/// document again and again, and marks open around a run of paragraphs, each
/// kept once for every one of them.
#[test]
fn a_book_that_keeps_too_much_is_refused() {
    let dir = TempDir::new("book-room");
    let past = format!("the book's text and marks take more than {MAX_BOOK_BYTES} bytes");
    let document = xhtml(&"<p>x</p>".repeat(10_000));
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("d", "doc.xhtml", XHTML)],
        spine: &["d"; 250],
        files: &[("doc.xhtml", &document)],
    }
    .write(dir.path());
    assert_eq!(refusal(&path), past);

    let paragraphs = "<p>x</p>".repeat(10_000);
    let marked = nested(400, "<sup>", "</sup>", &paragraphs);
    let path = whole_document(dir.path(), &xhtml(&marked));
    assert_eq!(refusal(&path), past);

    let address = "x".repeat(100_000);
    let linked = format!(
        r#"<a href="http://{address}">{}</a>"#,
        "<p>x</p>".repeat(3_000)
    );
    let path = whole_document(dir.path(), &xhtml(&linked));
    assert_eq!(refusal(&path), past);
}

/// What a read may take, far more than any test here does.
fn plenty() -> Allowance {
    Allowance::of(u64::MAX)
}

/// Everything a book keeps is taken from its room as it is read, the strings
/// it holds among it: each piece here is added to a document that has what
/// stands around it already.
#[test]
fn everything_a_book_keeps_is_taken_from_its_room() {
    const ROOM: usize = 1 << 30;
    let name = "d".repeat(500);
    let taken = |document: &str, body: &str| {
        let text = xhtml(body);
        let doc = parse_xml(&text).expect("parses");
        let room = Room {
            left: ROOM,
            full: false,
        };
        let walk = document_blocks(&doc, document, Styles::default(), room, &plenty());
        assert!(!walk.room.full);
        ROOM - walk.room.left
    };
    let in_document = |body: &str| taken("d", body);
    let long = "x".repeat(1000);
    let block = size_of::<Block>() + size_of::<usize>();
    for (what, without, with, least) in [
        (
            "a block",
            String::new(),
            format!("<p>{long}</p>"),
            block + 1000,
        ),
        (
            "an id",
            "<p>x</p>".to_owned(),
            format!(r#"<p id="{long}">x</p>"#),
            size_of::<(String, (usize, bool))>() + 1000,
        ),
        (
            "a mark over nothing",
            r#"<p>x</p>"#.to_owned(),
            r#"<p>x<b/><sup/></p>"#.to_owned(),
            0,
        ),
        (
            "a block set bold",
            "<p>x</p>".to_owned(),
            r#"<p style="font-weight: bold">x</p>"#.to_owned(),
            size_of::<Mark>(),
        ),
        (
            "a mark",
            "<p>x</p>".to_owned(),
            "<p><i>x</i></p>".to_owned(),
            size_of::<Mark>(),
        ),
        (
            "a reading",
            "<p><ruby>x<rt>y</rt></ruby></p>".to_owned(),
            format!("<p><ruby>x<rt>y{long}</rt></ruby></p>"),
            1000,
        ),
        // The link's address is kept with the link, and again in its mark or
        // in the image it holds.
        (
            "a link",
            "<p>x</p>".to_owned(),
            format!(r#"<p><a href="http://{long}">x</a></p>"#),
            size_of::<ReadLink>() + size_of::<Mark>() + 2 * 1000,
        ),
        (
            "an image",
            "<p>x</p>".to_owned(),
            format!(r#"<p>x<img src="{long}" alt="{long}"/></p>"#),
            size_of::<Mark>() + size_of::<Figure>() + 2 * 1000,
        ),
        (
            "an image's link",
            r#"<p>x<img src="a.png"/></p>"#.to_owned(),
            format!(r#"<p>x<a href="http://{long}"><img src="a.png"/></a></p>"#),
            size_of::<ReadLink>() + 2 * 1000,
        ),
    ] {
        let more = in_document(&with) - in_document(&without);
        assert!(more >= least, "{what}: {more} of {least}");
        assert!(more <= least + 100, "{what}: {more} of {least}");
    }
    // A block and a figure keep their document's path.
    for body in ["<p>x</p>", r#"<img src="a.png"/>"#] {
        assert_eq!(taken(&name, body) - in_document(body), name.len() - 1);
    }
}

/// A block is kept in no more memory than its text and marks fill: the room
/// counts those, and a hundred thousand blocks can be kept.
#[test]
fn a_block_is_kept_in_the_memory_it_fills() {
    let text = xhtml(&format!("<p>a <i>b</i>{}</p>", " ".repeat(1000)));
    let doc = parse_xml(&text).expect("parses");
    let room = Room {
        left: 1 << 20,
        full: false,
    };
    let walk = document_blocks(&doc, "d", Styles::default(), room, &plenty());
    let block = &walk.out[0];
    assert_eq!((block.text.as_str(), block.marks.len()), ("a b", 1));
    assert_eq!((block.text.capacity(), block.marks.capacity()), (3, 1));
}

/// A walk that has filled the room reads no further: what it kept past that
/// would be bounded by its document alone.
#[test]
fn a_walk_ends_where_the_room_is_full() {
    let text = xhtml(&"<p>x</p>".repeat(10_000));
    let doc = parse_xml(&text).expect("parses");
    let blocks = |left: usize| {
        let room = Room { left, full: false };
        let walk = document_blocks(&doc, "d", Styles::default(), room, &plenty());
        (walk.room.full, walk.out.len())
    };
    assert_eq!(blocks(1 << 30), (false, 10_000));
    let (full, read) = blocks(10_000);
    assert!(full);
    assert!(read < 100, "{read}");
}

/// What reading the EPUB at `path` takes of the `left` it is given, and what
/// comes of it.
fn read_within(path: &Path, left: u64) -> (Option<u64>, Result<Book, String>) {
    let mut archive = zip::ZipArchive::new(File::open(path).expect("open")).expect("opens");
    let mut source = Source {
        left: Allowance::of(left),
        ..Source::new(&mut archive)
    };
    let book = read_source(&mut source);
    (source.left.0.get().map(|rest| left - rest), book)
}

/// Every entry a read inflates and every file it parses is taken from what the
/// read may take, each time it does: a document the spine names again, a page
/// each cover `<meta>` names again, one of them no text at all, and a
/// stylesheet. A read that comes to more is refused under the name of the
/// document it had come to, though a stylesheet was the last of it.
#[test]
fn a_read_takes_what_it_inflates_and_parses_each_time() {
    let dir = TempDir::new("book-read-budget");
    let blank = |bytes: usize| format!("<html><body>{}</body></html>", " ".repeat(bytes));
    let (long, page) = (blank(100_000), blank(50_000));
    let latin1 = [&[0xe9][..], &[b' '; 70_000]].concat();
    let css = " ".repeat(30_000);
    let styled = r#"<html><head><link rel="stylesheet" href="s.css"/></head><body/></html>"#;
    let write = |covers: &[&str], spine: &[&str]| {
        let named = |ids: &[&str], tag: &dyn Fn(&str) -> String| -> String {
            ids.iter().map(|id| tag(id)).collect()
        };
        let item = |id: &str| format!(r#"<item id="{id}" href="{id}" media-type="{XHTML}"/>"#);
        CustomEpub {
            filename: "book.epub",
            package_path: "content.opf",
            opf_version: "2.0",
            metadata: &named(covers, &|id| {
                format!(r#"<meta name="cover" content="{id}"/>"#)
            }),
            manifest: &named(&["empty", "long", "page", "latin1", "styled"], &item),
            spine: &named(spine, &|id| format!(r#"<itemref idref="{id}"/>"#)),
            guide: "",
            files: &[
                ("empty", b"<html><body/></html>"),
                ("long", long.as_bytes()),
                ("page", page.as_bytes()),
                ("latin1", &latin1),
                ("styled", styled.as_bytes()),
                ("s.css", css.as_bytes()),
            ],
        }
        .write(dir.path())
    };
    let taken = |covers: &[&str], spine: &[&str]| {
        let (taken, book) = read_within(&write(covers, spine), MAX_READ_BYTES);
        book.expect("reads");
        taken.expect("has some left")
    };
    let least = taken(&[], &["empty"]);
    let entry = ENTRY_BYTES;
    for (what, covers, spine, more) in [
        (
            "documents",
            &[][..],
            &["empty", "long", "long"][..],
            2 * (entry + 200_000),
        ),
        (
            "covers",
            &["page", "page", "page"],
            &["empty"],
            3 * (entry + 100_000),
        ),
        (
            "no text",
            &["latin1", "latin1"],
            &["empty"],
            2 * (entry + 70_000),
        ),
        (
            "a stylesheet",
            &[],
            &["empty", "styled"],
            2 * entry + 2 * 30_000,
        ),
    ] {
        let more_taken = taken(covers, spine) - least;
        assert!(more_taken >= more, "{what}: {more_taken} of {more}");
        assert!(more_taken <= more + 2_000, "{what}: {more_taken} of {more}");
    }

    for last in ["long", "styled"] {
        let spine = ["empty", last];
        let all = taken(&[], &spine);
        let path = write(&[], &spine);
        assert!(read_within(&path, all).1.is_ok(), "{last}");
        let past = format!("{last}: the book takes more than {MAX_READ_BYTES} bytes to read");
        assert_eq!(read_within(&path, all - 1), (None, Err(past)), "{last}");
    }
}

/// Work a document or a package asks for by naming a path is taken by the
/// path's length, the directory it is resolved from among it: an element of a
/// few bytes can stand in a document whose directory is thousands long. And
/// the stylesheets a document links are laid out of the same allowance each
/// time they are not the last document's, as its own `<style>` is.
#[test]
fn a_read_takes_the_paths_it_resolves_and_the_sheets_it_lays() {
    let dir = TempDir::new("book-read-work");
    let long = "d".repeat(2_000);
    let taken = |metadata: &str, guide: &str, spine: &[&str], page: &str| {
        let item = |id: &str, href: &str| {
            format!(r#"<item id="{id}" href="{href}" media-type="{XHTML}"/>"#)
        };
        let sheet = |links: &str| format!("<html><head>{links}</head><body/></html>");
        let link = |href: &str| format!(r#"<link rel="stylesheet" href="{href}"/>"#);
        let path = CustomEpub {
            filename: "book.epub",
            package_path: &format!("{long}/c.opf"),
            opf_version: "2.0",
            metadata,
            manifest: &(item("e", "../e")
                + &item("page", "page")
                + &item("one", "../one")
                + &item("two", "../two")
                + r#"<item id="far" href="far" media-type="image/png"/>"#),
            spine: &spine.iter().fold(String::new(), |all, id| {
                all + &format!(r#"<itemref idref="{id}"/>"#)
            }),
            guide,
            files: &[
                ("e", b"<html><body/></html>"),
                (&format!("{long}/page"), page.as_bytes()),
                ("one", sheet(&link("1.css")).as_bytes()),
                ("two", sheet(&(link("1.css") + &link("2.css"))).as_bytes()),
                ("1.css", ".a{font-style:italic}".repeat(1_000).as_bytes()),
                ("2.css", b".b{font-style:italic}"),
            ],
        }
        .write(dir.path());
        let (taken, book) = read_within(&path, MAX_READ_BYTES);
        book.expect("reads");
        let taken = taken.expect("has some left");
        assert!(read_within(&path, taken).1.is_ok());
        let (left, less) = read_within(&path, taken - 1);
        assert!(left.is_none() && less.is_err(), "{spine:?} {page}");
        taken
    };
    // Each beside what the same markup takes where it names nothing.
    let page = |body: &str| format!("<html><body>{body}</body></html>");
    let in_page = |element: &str| taken("", "", &["e", "page"], &page(&element.repeat(10)));
    let in_package = |meta: &str, reference: &str, body: &str| {
        taken(&meta.repeat(10), &reference.repeat(10), &["e"], &page(body))
    };
    let least = 10 * 2_000;
    for (what, named, unnamed) in [
        (
            "images",
            in_page(r#"<img src="a"/>"#),
            in_page(r#"<img alt="a"/>"#),
        ),
        (
            "links",
            in_page(r#"<a href="a"/>"#),
            in_page(r#"<a name="a"/>"#),
        ),
        (
            "links within",
            in_page(r##"<a href="#a"/>"##),
            in_page(r##"<a name="#a"/>"##),
        ),
        (
            "stylesheets",
            in_page(r#"<link rel="stylesheet" href="page"/>"#),
            in_page(r#"<link rel="stylesheet" name="page"/>"#),
        ),
        (
            "covers",
            in_package(r#"<meta name="cover" content="a"/>"#, "", ""),
            in_package(r#"<meta name="other" content="a"/>"#, "", ""),
        ),
        (
            "covers by an id",
            in_package(r#"<meta name="cover" content="far"/>"#, "", ""),
            in_package(r#"<meta name="other" content="far"/>"#, "", ""),
        ),
        (
            "guide covers",
            in_package("", r#"<reference type="cover" href="../a"/>"#, ""),
            in_package("", r#"<reference type="other" href="../a"/>"#, ""),
        ),
        (
            "images of a cover page",
            in_package(
                r#"<meta name="cover" content="page"/>"#,
                "",
                &r#"<img src="a"/>"#.repeat(10),
            ),
            in_package(
                r#"<meta name="cover" content="page"/>"#,
                "",
                &r#"<img alt="a"/>"#.repeat(10),
            ) + 9 * least,
        ),
    ] {
        let more = named - unnamed;
        assert!(more >= least, "{what}: {more}");
        // A missing stylesheet is an entry opened, once.
        assert!(more <= 3 * least + ENTRY_BYTES, "{what}: {more}");
    }

    let spine = |ids: &[&str]| taken("", "", ids, "<html/>");
    let one = spine(&["e", "one", "one"]) - spine(&["e", "one"]);
    let laid = spine(&["e", "one", "two", "one", "two"]) - spine(&["e", "one", "two"]);
    let two = spine(&["e", "one", "two", "two"]) - spine(&["e", "one", "two"]);
    let sheet = 1_000 * 25;
    assert!(
        one < ENTRY_BYTES + 1_000,
        "the last document's list again: {one}"
    );
    assert!(laid - one - two >= 2 * sheet, "{laid} {one} {two}");

    let own = |css: &str| {
        let style = format!(
            "<html><head><style>{}</style></head><body/></html>",
            css.repeat(1_000)
        );
        taken("", "", &["e", "page"], &style)
    };
    let more = own(".a{font-style:italic}") - own(".a{font-other:italic}");
    assert_eq!(more, sheet);
}

/// Each item's path repeats the package's directory, and a path longer than a
/// file's can be is no path: a document there refuses the book, and an image
/// or a link is left out.
#[test]
fn paths_are_bounded_each_and_together() {
    let dir = TempDir::new("book-paths");
    let package_path = format!("{}/c.opf", "d".repeat(60_000));
    let items = vec![("d", "doc.xhtml", XHTML); 600];
    let path = Epub {
        package_path: &package_path,
        manifest: &items,
        spine: &["d"],
        files: &[],
    }
    .write(dir.path());
    assert_eq!(
        read_book(&path),
        Err(format!(
            "{}: {package_path}: more than {MAX_TEXT_BYTES} bytes of paths in the manifest",
            path.display()
        ))
    );

    let of_bytes = |bytes: usize| "p".repeat(bytes);
    let body = format!(
        r#"<p>a<img src="{}"/><img src="{}"/></p>"#,
        of_bytes(MAX_PATH_BYTES),
        of_bytes(MAX_PATH_BYTES + 1)
    );
    let read = |name: &str| {
        let path = Epub {
            package_path: "c.opf",
            manifest: &[("d", name, XHTML)],
            spine: &["d"; 3],
            files: &[(name, &xhtml(&body))],
        }
        .write(dir.path());
        read_book(&path).map_err(|e| e.replace(&path.display().to_string(), ""))
    };
    let book = read("doc.xhtml").expect("reads");
    assert_eq!(book.blocks.len(), 3);
    assert_eq!(book.blocks[2].marks.len(), 1);
    let past = format!(": c.opf: a path of more than {MAX_PATH_BYTES} bytes");
    assert_eq!(read(&of_bytes(MAX_PATH_BYTES + 1)), Err(past));
    assert!(read(&of_bytes(MAX_PATH_BYTES)).is_ok());
}

/// A novel can stand in one document with each word in an element of its own,
/// for a reader to follow, or each with its reading.
#[test]
fn a_novel_set_word_by_word_in_one_document_is_read() {
    let dir = TempDir::new("book-words");
    for (words, word, ruby) in [
        (170_000, "<span>word</span> ", 0),
        (101_000, "<ruby>w<rt>r</rt></ruby> ", 101_000),
    ] {
        let path = Epub {
            package_path: "c.opf",
            manifest: &[("d", "d.xhtml", XHTML)],
            spine: &["d"],
            files: &[("d.xhtml", &xhtml(&format!("<p>{}</p>", word.repeat(words))))],
        }
        .write(dir.path());
        let book = read_book(&path).expect("reads");
        assert_eq!(book.blocks[0].text.split(' ').count(), words);
        assert_eq!(book.blocks[0].marks.len(), ruby);
    }
}

/// The books of `sheets` (a name and its text) and `documents`, each the links
/// of its head by those names and the same sentence, its last word in the
/// class `it`: whether that word is italic in each document.
fn italic_in_each(dir: &Path, sheets: &[(String, String)], documents: &[Vec<&str>]) -> Vec<bool> {
    let names: Vec<String> = (0..documents.len()).map(|n| format!("{n}.xhtml")).collect();
    let texts: Vec<String> = documents
        .iter()
        .map(|linked| {
            let links: String = linked
                .iter()
                .map(|href| format!(r#"<link rel="stylesheet" href="{href}"/>"#))
                .collect();
            format!(r#"<html><head>{links}</head><body><p>a <b class="it">b</b></p></body></html>"#)
        })
        .collect();
    let files: Vec<(&str, &str)> = sheets
        .iter()
        .map(|(name, css)| (name.as_str(), css.as_str()))
        .chain(
            names
                .iter()
                .map(String::as_str)
                .zip(texts.iter().map(String::as_str)),
        )
        .collect();
    let path = Epub {
        package_path: "c.opf",
        manifest: &names
            .iter()
            .map(|name| (name.as_str(), name.as_str(), XHTML))
            .collect::<Vec<_>>(),
        spine: &names.iter().map(String::as_str).collect::<Vec<_>>(),
        files: &files,
    }
    .write(dir);
    let book = read_book(&path).expect("reads");
    assert_eq!(book.blocks.len(), documents.len());
    book.blocks
        .iter()
        .map(|block| block.marks.iter().any(|mark| mark.kind == MarkKind::Italic))
        .collect()
}

/// A font of `bytes` written into a stylesheet.
fn font(bytes: usize) -> String {
    let base64 = "AbC/".repeat(bytes / 4);
    format!("@font-face {{ font-family: F; src: url(data:font/otf;base64,{base64}) }}\n")
}

/// A rule kept in `bytes` that sets nothing a test looks for.
fn kept_css(bytes: usize) -> String {
    let one = ".x { font-weight: normal }";
    let least = Rules::of(one.to_owned(), usize::MAX).expect("fits").kept();
    one.replace('x', &"x".repeat(bytes - least + 1))
}

/// `css` and rules that say nothing of italic or bold after it, `bytes` in all.
fn padded_css(css: &str, bytes: usize) -> String {
    let filler = ".other { margin: 0 0 0 1em }\n";
    let mut text = css.to_owned();
    while text.len() + filler.len() <= bytes {
        text += filler;
    }
    let rest = bytes - text.len();
    text + &" ".repeat(rest)
}

/// A stylesheet is counted once however many documents link it, each beside
/// one of its own: every chapter of a long book keeps its styling.
#[test]
fn a_sheet_every_chapter_links_beside_its_own_is_counted_once() {
    let dir = TempDir::new("book-chapter-sheets");
    for (common, chapters) in [(60_000, 60), (20_000, 300)] {
        let own: Vec<String> = (0..chapters).map(|n| format!("{n}.css")).collect();
        let mut sheets = vec![(
            "common.css".to_owned(),
            padded_css(".it { font-style: italic }", common),
        )];
        sheets.extend(
            own.iter()
                .map(|name| (name.clone(), ".own { color: red }".to_owned())),
        );
        let documents: Vec<Vec<&str>> = own.iter().map(|name| vec!["common.css", name]).collect();
        let italic = italic_in_each(dir.path(), &sheets, &documents);
        assert_eq!(italic, vec![true; chapters], "{common} bytes");
    }
}

/// What a sheet holds beside the rules that are kept of it is no part of what
/// may be: a book with its font written into its stylesheet, or a stylesheet to
/// each page, keeps its italics.
#[test]
fn what_is_not_kept_of_a_stylesheet_does_not_count() {
    let dir = TempDir::new("book-style-font");
    let italic = ".it { font-style: italic }";
    let sheets = [("s.css".to_owned(), font(MAX_STYLE_BYTES + 4) + italic)];
    let documents = vec![vec!["s.css"]; 3];
    assert_eq!(italic_in_each(dir.path(), &sheets, &documents), [true; 3]);

    let book = styled(
        dir.path(),
        &format!("<style>{}{italic}</style>", font(MAX_STYLE_BYTES + 4)),
        r#"<p>a <span class="it">word</span> b</p>"#,
        &[],
    );
    assert_eq!(marked(&book.blocks[0]), [(&MarkKind::Italic, "word")]);

    let names: Vec<String> = (0..30).map(|n| format!("{n}.css")).collect();
    let page = padded_css(italic, MAX_STYLE_BYTES / 25);
    let sheets: Vec<_> = names.iter().map(|n| (n.clone(), page.clone())).collect();
    let documents: Vec<Vec<&str>> = names.iter().map(|n| vec![n.as_str()]).collect();
    assert_eq!(italic_in_each(dir.path(), &sheets, &documents), [true; 30]);
}

/// What may be kept of a book's stylesheets is one allowance over all its
/// documents, not one for each: of four sheets of three tenths of it, each
/// linked by a document of its own, the third is the last that fits. A small
/// one after them does, and one read before is still at hand.
#[test]
fn the_style_limit_is_one_over_all_a_books_documents() {
    let dir = TempDir::new("book-style-allowance");
    let css = kept_css(MAX_STYLE_BYTES * 3 / 10) + ".it { font-style: italic }";
    let names = ["1.css", "2.css", "3.css", "4.css"];
    let sheets = names.map(|name| (name.to_owned(), css.clone()));
    let small = [("5.css".to_owned(), ".it { font-style: italic }".to_owned())];
    let documents: Vec<Vec<&str>> = names
        .iter()
        .chain(&["5.css", "1.css"])
        .map(|name| vec![*name])
        .collect();
    assert_eq!(
        italic_in_each(dir.path(), &[&sheets[..], &small].concat(), &documents),
        [true, true, true, false, true, true]
    );
}

/// The paths of the sheets linked are kept too, and count with them, those
/// that lead to no file among them.
#[test]
fn the_paths_of_stylesheets_count_towards_the_style_limit() {
    let dir = TempDir::new("book-style-paths");
    let css = kept_css(5_000) + ".it { font-style: italic }";
    let sheets = [("s.css".to_owned(), css)];
    let missing: Vec<String> = (0..MAX_STYLE_BYTES / 4_000)
        .map(|n| format!("{n:04000}"))
        .collect();
    let after = |count: usize| {
        let mut links: Vec<&str> = missing[..count].iter().map(String::as_str).collect();
        links.push("s.css");
        italic_in_each(dir.path(), &sheets, &[links])
    };
    assert_eq!(after(10), [true]);
    assert_eq!(after(missing.len()), [false]);
}

/// Each document's sheets are laid in the order it links them, whatever order
/// or company another document linked the same ones in.
#[test]
fn each_document_lays_the_sheets_it_links_in_its_own_order() {
    let dir = TempDir::new("book-style-order");
    let sheets = [
        ("on.css", ".it { font-style: italic }"),
        ("off.css", ".it { font-style: normal }"),
        ("none.css", ".x { color: red }"),
    ]
    .map(|(name, css)| (name.to_owned(), css.to_owned()));
    let documents = [
        (vec!["on.css", "off.css"], false),
        (vec!["off.css", "on.css"], true),
        (vec!["off.css", "none.css", "on.css"], true),
        (vec!["off.css"], false),
        (vec![], false),
        (vec!["on.css", "off.css", "on.css"], true),
        (vec!["missing.css", "on.css"], true),
        (vec!["none.css"], false),
    ];
    let (links, expected): (Vec<_>, Vec<_>) = documents.into_iter().unzip();
    assert_eq!(italic_in_each(dir.path(), &sheets, &links), expected);
}

/// An element read with all the text it holds is read once, not again for each
/// of its name around it.
#[test]
fn an_element_inside_another_of_its_name_is_not_read_again() {
    let text = "<a><b>1<c><b>2</b></c></b><c><b>3<b/></b></c></a>";
    let doc = parse_xml(text).expect("parses");
    let read: Vec<String> = outermost(doc.root(), "b").map(node_text).collect();
    assert_eq!(read, ["12", "3"]);
}

/// A cover `<meta>` names the first item under an id, else the first at a
/// path, in its own case before any other.
#[test]
fn a_cover_names_the_first_item_of_an_id_or_a_path() {
    let item = |id: &str, path: &str, media_type: &str| ManifestItem {
        id: id.to_owned(),
        path: Some(path.to_owned()),
        media_type: media_type.to_owned(),
        properties: String::new(),
    };
    let package = Package {
        base: "in".to_owned(),
        title: None,
        author: None,
        language: None,
        page_progression_direction: None,
        spine: Vec::new(),
        manifest: vec![
            item("a", "in/COVER.jpg", "1"),
            item("a", "in/b", "2"),
            item("in", "in/cover.jpg", "3"),
            item("", "in/cover.jpg", "4"),
            item("b", "in/a", "5"),
        ],
        meta_covers: Vec::new(),
        guide_references: Vec::new(),
    };
    let index = ManifestIndex::of(&package);
    let named = |content: &str| {
        let cover = MetaCover {
            content: content.to_owned(),
            by_href: None,
        };
        index
            .named(&cover, &plenty())
            .map(|item| item.media_type.as_str())
    };
    assert_eq!(named("a"), Some("1"), "the first of an id, before a path");
    assert_eq!(named("b"), Some("5"), "an id before a path");
    assert_eq!(named("cover.jpg"), Some("3"));
    assert_eq!(named("./COVER.jpg"), Some("1"));
    assert_eq!(named("Cover.jpg"), Some("1"), "the first in any case");
    assert_eq!(named("../in/A"), Some("5"));
    assert_eq!(named("none.jpg"), None);
    assert_eq!(named("../../a"), None);
}

/// Where a manifest lists one file twice, a cover `<meta>` that gives an href
/// means the item that writes it so, and that item's media type says whether
/// the file is an image: by its path alone the first would be taken. An href
/// that differs in case alone comes next, and an id before either.
#[test]
fn a_cover_named_by_an_href_is_the_item_that_writes_it() {
    let dir = TempDir::new("book-cover-href");
    let cover = |content: &str, items: &str| {
        let path = CustomEpub {
            filename: "book.epub",
            package_path: "content.opf",
            opf_version: "2.0",
            metadata: &format!(r#"<meta name="cover" content="{content}"/>"#),
            manifest: &format!(r#"{items}<item id="d" href="d.xhtml" media-type="{XHTML}"/>"#),
            spine: r#"<itemref idref="d"/>"#,
            guide: "",
            files: &[
                ("d.xhtml", xhtml("<p>x</p>").as_bytes()),
                ("a.png", b"a"),
                ("b.png", b"b"),
            ],
        }
        .write(dir.path());
        read_book(&path).expect("reads").cover_entry
    };
    let item = |id: &str, href: &str, media_type: &str| {
        format!(r#"<item id="{id}" href="{href}" media-type="{media_type}"/>"#)
    };
    let drawn = item("1", "./a.png", "image/svg+xml");
    let picture = |href: &str| item("2", href, "image/png");
    let named = Some("a.png".to_owned());
    assert_eq!(
        cover("a.png", &(drawn.clone() + &picture(" a.png "))),
        named
    );
    assert_eq!(cover("A.png", &(drawn.clone() + &picture("a.png"))), named);
    assert_eq!(cover("./a.png", &(drawn.clone() + &picture("a.png"))), None);
    assert_eq!(
        cover(
            "a.png",
            &(item("1", "A.png", "image/svg+xml") + &picture("a.png"))
        ),
        named
    );
    let by_id = item("a.png", "b.png", "image/png");
    assert_eq!(
        cover("a.png", &(picture("a.png") + &by_id)),
        Some("b.png".to_owned())
    );
}

/// No part of a small book is looked for again and again in another: the item
/// each cover `<meta>` names among the manifest's, and the notes around each
/// element that has an id. Either is minutes of work where it grows as the
/// product of the two, and under a second as it is.
#[test]
fn a_small_book_is_read_in_little_time() {
    let dir = TempDir::new("book-time");
    let read = |metadata: &str, items: &str, body: &str| {
        let manifest = format!(r#"{items}<item id="d" href="d.xhtml" media-type="{XHTML}"/>"#);
        let path = CustomEpub {
            filename: "book.epub",
            package_path: "content.opf",
            opf_version: "2.0",
            metadata,
            manifest: &manifest,
            spine: r#"<itemref idref="d"/>"#,
            guide: "",
            files: &[("d.xhtml", xhtml(body).as_bytes())],
        }
        .write(dir.path());
        let started = std::time::Instant::now();
        read_book(&path).expect("reads");
        started.elapsed()
    };
    let covers = r#"<meta name="cover" content="none"/>"#.repeat(40_000);
    let items = r#"<item href="b"/>"#.repeat(40_000);
    let mut ids = String::new();
    for n in 0..20_000 {
        write!(ids, r#"<b id="{n}"/>"#).expect("write");
    }
    let attributes: String = (0..500).map(|n| format!(r#" a{n}="""#)).collect();
    let noted = nested(200, &format!("<i{attributes}>"), "</i>", &ids);
    for (what, took) in [
        ("covers", read(&covers, &items, "<p>x</p>")),
        ("notes", read("", "", &noted)),
    ] {
        assert!(
            took < std::time::Duration::from_secs(20),
            "{what}: {took:?}"
        );
    }
}

/// Styling is bounded and never refuses a book: a sheet past what is left of
/// [`MAX_STYLE_BYTES`] adds nothing, and one that fits is read after it. A
/// document's own `<style>` elements are bounded the same way.
#[test]
fn stylesheets_past_the_limit_are_left_out() {
    let dir = TempDir::new("book-style-limit");
    let italic = ".it { font-style: italic }";
    let bold = ".it { font-weight: bold }";
    let kept = |css: &str| Rules::of(css.to_owned(), usize::MAX).expect("fits").kept();
    // Rules kept in `bytes`, the short one among them.
    let filled = |css: &str, bytes: usize| kept_css(bytes - kept(css)) + css;
    let read = |first: &str, second: &str, own: &str| {
        let linked = |href: &str| format!(r#"<link rel="stylesheet" href="{href}"/>"#);
        let document = format!(
            r#"<html><head>{}{}<style>{own}</style></head><body><p>a <span class="it">b</span></p></body></html>"#,
            linked("1.css"),
            linked("2.css"),
        );
        let path = Epub {
            package_path: "content.opf",
            manifest: &[("d", "doc.xhtml", XHTML)],
            spine: &["d"],
            files: &[
                ("doc.xhtml", &document),
                ("1.css", first),
                ("2.css", second),
            ],
        }
        .write(dir.path());
        let book = read_book(&path).expect("reads");
        let has = |kind: &MarkKind| book.blocks[0].marks.iter().any(|mark| mark.kind == *kind);
        (has(&MarkKind::Italic), has(&MarkKind::Bold))
    };
    let half = MAX_STYLE_BYTES / 2;
    let sheets =
        |first: usize, second: usize| read(&filled(italic, first), &filled(bold, second), "");
    assert_eq!(sheets(half, half - 1000), (true, true), "both fit");
    assert_eq!(sheets(half, half), (true, false), "their paths count too");
    assert_eq!(
        sheets(MAX_STYLE_BYTES, half),
        (false, true),
        "the first does not fit"
    );
    let own = |bytes: usize| read("", "", &filled(italic, bytes)).0;
    assert!(own(MAX_STYLE_BYTES));
    assert!(!own(MAX_STYLE_BYTES + 1));
    // Short rules are kept in many times their text.
    let many = |rules: usize| ".a,".repeat(rules) + italic;
    let most = MAX_STYLE_BYTES / kept(".a { font-style: italic }");
    assert!(many(most).len() < MAX_STYLE_BYTES / 8);
    assert!(read("", "", &many(most / 2)).0);
    assert!(!read("", "", &many(most)).0);
    // Two elements share what one may keep.
    let half = filled(italic, half + 1);
    assert_eq!(
        read(
            "",
            "",
            &format!(
                "{half}</style><style>{}",
                half.replace("style: italic", "weight: bold")
            )
        ),
        (true, false)
    );
}

/// A block of no text goes through none of the marks open around it: a small
/// file can hold a million such blocks inside hundreds. What it holds beside
/// text is read all the same.
#[test]
fn an_empty_block_leaves_the_marks_open_around_it_alone() {
    let mut walk = Walk {
        room: Room {
            left: 1 << 20,
            full: false,
        },
        ..Walk::default()
    };
    // Where no block starts one, to tell a mark gone through from one not.
    walk.open.push((MarkKind::Sup, 7));
    walk.flush(BlockKind::Paragraph);
    walk.mark(Mark {
        range: 0..0,
        kind: MarkKind::Image {
            src: "a.png".to_owned(),
            alt: String::new(),
            link: None,
        },
    });
    walk.flush(BlockKind::Paragraph);
    assert_eq!(walk.open, [(MarkKind::Sup, 7)]);
    assert_eq!((walk.figures.len(), walk.out.len()), (1, 0));

    let dir = TempDir::new("book-empty-blocks");
    let book = one_document(
        dir.path(),
        r##"<sup><a href="#to"><p/><p id="to"/><p><img src="a.png"/></p><p/><p>x</p><p/></a><p> <img src="b.png"/> </p>y</sup>"##,
    );
    let read: Vec<_> = book.blocks.iter().map(marked).collect();
    let link = MarkKind::Link {
        to: LinkTarget::Block(0),
        note: true,
    };
    assert_eq!(
        read,
        [
            vec![(&MarkKind::Sup, "x"), (&link, "x")],
            vec![(&MarkKind::Sup, "y")]
        ]
    );
    let figures: Vec<_> = book
        .figures
        .iter()
        .map(|f| (f.src.as_str(), f.before))
        .collect();
    assert_eq!(figures, [("a.png", 0), ("b.png", 1)]);
}

#[test]
fn a_spine_id_the_manifest_lacks_is_refused_by_name() {
    let dir = TempDir::new("book");
    let path = Epub {
        package_path: "content.opf",
        manifest: &[],
        spine: &["ghost"],
        files: &[],
    }
    .write(dir.path());

    let error = read_book(&path).expect_err("refused");
    assert!(error.contains("`ghost`"), "{error}");
}

#[test]
fn a_zip_with_no_container_is_refused() {
    let dir = TempDir::new("book");
    let path = dir.path().join("not-an-epub.zip");
    let mut zip = zip::ZipWriter::new(std::fs::File::create(&path).expect("create"));
    zip.start_file("page.png", zip::write::SimpleFileOptions::default())
        .expect("start");
    zip.finish().expect("finish");

    let error = read_book(&path).expect_err("refused");
    assert!(error.contains("META-INF/container.xml"), "{error}");
}

#[test]
fn the_packages_title_and_language_are_read() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<p>x</p>");
    assert_eq!(book.title.as_deref(), Some("Beowulf"));
    assert_eq!(book.language.as_deref(), Some("en-US"));
}

#[test]
fn a_package_with_no_metadata_has_no_title_or_language() {
    let dir = TempDir::new("book");
    let book = read_book(&crate::test_support::epub(dir.path(), "b.epub", &["x"])).unwrap();
    assert_eq!((book.title, book.language), (None, None));
}

#[test]
fn spine_page_progression_direction_is_read_for_rtl_and_ltr_and_none_otherwise() {
    let read_with_spine = |label: &str, spine_attrs: &str| {
        let dir = TempDir::new(label);
        let package = format!(
            r#"<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:language>ja</dc:language></metadata>
  <manifest><item id="d" href="doc.xhtml" media-type="{XHTML}"/></manifest>
  <spine{spine_attrs}><itemref idref="d"/></spine>
</package>"#
        );
        let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>"#;
        let path = dir.path().join("book.epub");
        let file = std::fs::File::create(&path).expect("create");
        let mut zip = zip::ZipWriter::new(file);
        let doc = xhtml("<p>本文。</p>");
        for (name, text) in [
            ("mimetype", "application/epub+zip"),
            ("META-INF/container.xml", container),
            ("content.opf", package.as_str()),
            ("doc.xhtml", doc.as_str()),
        ] {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .expect("start");
            std::io::Write::write_all(&mut zip, text.as_bytes()).expect("write");
        }
        zip.finish().expect("finish");
        read_book(&path).expect("reads").page_progression_direction
    };

    assert_eq!(
        read_with_spine("ppd-rtl", r#" page-progression-direction="rtl""#),
        Some(PageProgressionDirection::Rtl)
    );
    assert_eq!(
        read_with_spine("ppd-rtl-case", r#" page-progression-direction=" RTL ""#),
        Some(PageProgressionDirection::Rtl)
    );
    assert_eq!(
        read_with_spine("ppd-ltr", r#" page-progression-direction="ltr""#),
        Some(PageProgressionDirection::Ltr)
    );
    assert_eq!(
        read_with_spine("ppd-default", r#" page-progression-direction="default""#),
        None
    );
    assert_eq!(read_with_spine("ppd-absent", ""), None);
    assert_eq!(
        read_with_spine("ppd-unknown", r#" page-progression-direction="ttb""#),
        None
    );
}

#[test]
fn percent_decoding_refuses_a_truncated_or_non_hex_escape() {
    assert_eq!(percent_decode("a%20b").as_deref(), Some("a b"));
    assert_eq!(percent_decode("a%2"), None);
    assert_eq!(percent_decode("a%zzb"), None);
    assert_eq!(percent_decode("a%+fb"), None, "a sign is no hex digit");
}

#[test]
fn ruby_glosses_are_not_read_into_the_text() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<p><ruby>漢<rp>(</rp><rt>かん</rt><rp>)</rp></ruby>字を読む。</p>",
    );
    assert_eq!(book.blocks[0].text, "漢字を読む。");
}

#[test]
fn xhtmls_named_references_read_as_their_characters() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<p>A&nbsp;B&mdash;C caf&eacute; &amp; &lt;b&gt;</p>",
    );
    // The no-break space is whitespace, collapsed with the rest.
    assert_eq!(book.blocks[0].text, "A B—C café & <b>");
}

#[test]
fn a_named_reference_no_xhtml_dtd_declares_is_refused_by_name() {
    // And a known name without its `;`, which is no reference at all.
    for body in ["<p>&bogus;</p>", "<p>&nbsp x</p>"] {
        let dir = TempDir::new("book");
        let doc = xhtml(body);
        let path = Epub {
            package_path: "content.opf",
            manifest: &[("d", "doc.xhtml", XHTML)],
            spine: &["d"],
            files: &[("doc.xhtml", &doc)],
        }
        .write(dir.path());

        let error = read_book(&path).expect_err(body);
        assert!(error.contains("doc.xhtml"), "{body}: {error}");
    }
}

fn lines(book: &Book) -> Vec<(&str, Option<u32>)> {
    book.blocks
        .iter()
        .map(|b| (b.text.as_str(), b.line))
        .collect()
}

/** Lines `first..=last` of a poem, `<p>` each, the text `line N`. */
fn verse(first: u32, last: u32) -> String {
    (first..=last).map(|n| format!("<p>line {n}</p>")).collect()
}

#[test]
fn a_paragraph_of_a_number_alone_numbers_the_next_line_and_is_no_block() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        &format!(
            "{}<div>10</div>{}<div>15</div>{}",
            verse(6, 9),
            verse(10, 14),
            verse(15, 16)
        ),
    );
    let numbered: Vec<_> = lines(&book)
        .into_iter()
        .filter(|(_, n)| n.is_some())
        .collect();
    assert_eq!(numbered, [("line 10", Some(10)), ("line 15", Some(15))]);
    assert_eq!(book.blocks.len(), 11, "no block of a number alone");
}

#[test]
fn a_verse_line_opening_on_its_number_has_it_as_its_line() {
    // Lattimore sets the number before a line break, Fitzgerald repeats the
    // number standing alone at the line's start; either is the line's.
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        &format!(
            "<p>335 <br/>Then resourceful Odysseus answered her:</p>{}\
             <p>340 I will lie now</p><div>345</div><p>345 as I have before</p>",
            verse(336, 339)
        ),
    );
    let numbered: Vec<_> = lines(&book)
        .into_iter()
        .filter(|(_, n)| n.is_some())
        .collect();
    assert_eq!(
        numbered,
        [
            ("Then resourceful Odysseus answered her:", Some(335)),
            ("I will lie now", Some(340)),
            ("as I have before", Some(345)),
        ]
    );
}

#[test]
fn a_number_no_other_bears_out_is_the_text_s_own() {
    // An address, a list of one of each, a year: no second number counts the
    // lines between, so none is a line's number.
    let dir = TempDir::new("book");
    let long = format!(
        "1883 {}",
        "was the year he was born, and the rest of a long paragraph. ".repeat(3)
    );
    let book = one_document(
        dir.path(),
        &format!(
            "<h2>1</h2><p>4 Privet Drive</p><p>1 wand</p><p>1 cauldron</p>\
             <p>1919 A NOTE BY THE TRANSLATOR</p><p>{long}</p><p>978014</p>"
        ),
    );
    assert_eq!(
        lines(&book),
        [
            ("1", None),
            ("4 Privet Drive", None),
            ("1 wand", None),
            ("1 cauldron", None),
            ("1919 A NOTE BY THE TRANSLATOR", None),
            (long.trim(), None),
            ("978014", None),
        ]
    );
    assert_eq!(book.blocks[0].kind, BlockKind::Heading);
}

/// Each mark of `block`, as the text it covers.
fn marked(block: &Block) -> Vec<(&MarkKind, &str)> {
    block
        .marks
        .iter()
        .map(|m| (&m.kind, &block.text[m.range.clone()]))
        .collect()
}

#[test]
fn inline_tags_mark_their_text() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<p>A <i>big</i> <b>bold</b> x<sup>2</sup> H<sub>2</sub>O <em>e</em> \
         <strong>s</strong> <cite>c</cite></p>",
    );
    let block = &book.blocks[0];
    assert_eq!(block.text, "A big bold x2 H2O e s c");
    assert_eq!(
        marked(block),
        [
            (&MarkKind::Italic, "big"),
            (&MarkKind::Bold, "bold"),
            (&MarkKind::Sup, "2"),
            (&MarkKind::Sub, "2"),
            (&MarkKind::Italic, "e"),
            (&MarkKind::Bold, "s"),
            (&MarkKind::Italic, "c"),
        ]
    );
    assert_eq!(block.marks[2].range, 12..13, "the first 2, in x2");
    assert_eq!(block.marks[3].range, 15..16, "the second 2, in H2O");
}

#[test]
fn marks_survive_collapsing_whitespace() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<p>  one\n <i> two  three </i>  four</p>");
    let block = &book.blocks[0];
    assert_eq!(block.text, "one two three four");
    assert_eq!(marked(block), [(&MarkKind::Italic, "two three")]);
}

#[test]
fn marks_follow_the_verse_number_cut() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        &format!(
            "<p>5 Sing <i>goddess</i></p>{}<p>10 the wrath</p>",
            verse(6, 9)
        ),
    );
    let block = &book.blocks[0];
    assert_eq!(block.text, "Sing goddess");
    assert_eq!(block.line, Some(5));
    assert_eq!(marked(block), [(&MarkKind::Italic, "goddess")]);
}

#[test]
fn a_mark_over_a_cut_verse_number_is_clipped_or_dropped() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        &format!(
            "<p><b>5</b> Sing <i>goddess</i></p>{}<p>10 the wrath</p>",
            verse(6, 9)
        ),
    );
    let block = &book.blocks[0];
    assert_eq!(block.text, "Sing goddess");
    assert_eq!(block.line, Some(5));
    assert_eq!(marked(block), [(&MarkKind::Italic, "goddess")]);

    let book = one_document(
        dir.path(),
        &format!(
            "<p><i>5 Sing</i> goddess</p>{}<p>10 the wrath</p>",
            verse(6, 9)
        ),
    );
    let block = &book.blocks[0];
    assert_eq!(block.text, "Sing goddess");
    assert_eq!(marked(block), [(&MarkKind::Italic, "Sing")]);
}

#[test]
fn nested_marks_are_each_kept() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<p><b>a <i>b</i></b></p>");
    assert_eq!(
        marked(&book.blocks[0]),
        [(&MarkKind::Bold, "a b"), (&MarkKind::Italic, "b")]
    );
}

#[test]
fn a_mark_over_nothing_is_dropped() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<p>x<i> </i>y</p>");
    assert_eq!(book.blocks[0].text, "x y");
    assert_eq!(book.blocks[0].marks, Vec::<Mark>::new());
}

#[test]
fn a_mark_around_blocks_marks_each_block_it_holds() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<div><i>a<p>b</p>c</i></div>");
    let read: Vec<_> = book.blocks.iter().map(marked).collect();
    assert_eq!(
        read,
        [
            [(&MarkKind::Italic, "a")],
            [(&MarkKind::Italic, "b")],
            [(&MarkKind::Italic, "c")],
        ]
    );
}

#[test]
fn ruby_marks_its_base_with_its_reading() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<p><ruby>坊<rp>(</rp><rt>ぼっ</rt><rp>)</rp></ruby>ちゃん</p>",
    );
    let block = &book.blocks[0];
    assert_eq!(block.text, "坊ちゃん");
    assert_eq!(
        marked(block),
        [(
            &MarkKind::Ruby {
                reading: "ぼっ".into()
            },
            "坊"
        )]
    );
}

#[test]
fn each_base_in_one_ruby_has_its_own_reading() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<p><ruby>漢<rt>かん</rt>字<rt>じ</rt></ruby></p>",
    );
    assert_eq!(
        marked(&book.blocks[0]),
        [
            (
                &MarkKind::Ruby {
                    reading: "かん".into()
                },
                "漢"
            ),
            (
                &MarkKind::Ruby {
                    reading: "じ".into()
                },
                "字"
            ),
        ]
    );
}

#[test]
fn rb_elements_are_bases() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        "<p><ruby><rb>東京</rb><rt>とうきょう</rt></ruby></p>",
    );
    assert_eq!(
        marked(&book.blocks[0]),
        [(
            &MarkKind::Ruby {
                reading: "とうきょう".into()
            },
            "東京"
        )]
    );
}

#[test]
fn a_ruby_with_no_reading_is_no_mark() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<p><ruby>字<rt></rt></ruby></p>");
    assert_eq!(book.blocks[0].text, "字");
    assert!(book.blocks[0].marks.is_empty());
}

#[test]
fn marks_hold_over_multibyte_text_and_a_no_break_space() {
    let dir = TempDir::new("book");
    let book = one_document(dir.path(), "<p>日本&#160;<i>語</i></p>");
    let block = &book.blocks[0];
    assert_eq!(block.text, "日本 語");
    assert_eq!(marked(block), [(&MarkKind::Italic, "語")]);
}

#[test]
fn collapsing_maps_every_raw_offset() {
    let raw = " a\u{ad}b  c ";
    let (text, at) = collapse_mapped(raw);
    assert_eq!(text, "ab c");
    assert_eq!(at.len(), raw.len() + 1);
    assert_eq!(at[raw.find('a').unwrap()], 0);
    assert_eq!(at[raw.find('b').unwrap()], 1);
    assert_eq!(at[raw.find('c').unwrap()], 3);
    assert_eq!(at[raw.len()] as usize, text.len());
}

#[test]
fn numbering_maps_each_block_to_where_it_went() {
    let walked: Vec<Walked> = ["line 1", "2", "line 2", "line 3", "4", "line 4"]
        .into_iter()
        .map(|text| Walked {
            kind: BlockKind::Paragraph,
            text: text.to_string(),
            marks: Vec::new(),
        })
        .collect();
    let (out, at) = numbered(walked);
    assert_eq!(out.len(), 4);
    assert_eq!(at, [0, 1, 1, 2, 3, 3]);
}

/// One chapter at `text/ch.xhtml` whose `<head>` holds `head`, with `files`
/// beside it, read as a book.
fn styled(dir: &Path, head: &str, body: &str, files: &[(&str, &[u8])]) -> Book {
    let doc = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title>{head}</head><body>{body}</body></html>"#
    );
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("d", "text/ch.xhtml", XHTML)],
        spine: &["d"],
        files: &[("text/ch.xhtml", &doc)],
    }
    .write(dir);
    if files.is_empty() {
        return read_book(&path).expect("reads");
    }
    let mut zip = zip::ZipWriter::new_append(
        std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&path)
            .expect("open"),
    )
    .expect("append");
    for (name, bytes) in files {
        zip.start_file(*name, zip::write::SimpleFileOptions::default())
            .expect("start");
        std::io::Write::write_all(&mut zip, bytes).expect("write");
    }
    zip.finish().expect("finish");
    read_book(&path).expect("reads")
}

const STYLESHEET: &str = r#"<link rel="stylesheet" href="../css/style.css"/>"#;

#[test]
fn a_class_a_stylesheet_sets_italic_marks_italic() {
    let dir = TempDir::new("book");
    let book = styled(
        dir.path(),
        STYLESHEET,
        r#"<p>a <span class="it">word</span> b</p>"#,
        &[("css/style.css", b".it { font-style: italic }")],
    );
    assert_eq!(marked(&book.blocks[0]), [(&MarkKind::Italic, "word")]);
}

#[test]
fn an_inline_style_element_counts() {
    let dir = TempDir::new("book");
    let book = styled(
        dir.path(),
        "<style>.it { font-style: italic }</style>",
        r#"<p>a <span class="it">word</span> b</p>"#,
        &[],
    );
    assert_eq!(marked(&book.blocks[0]), [(&MarkKind::Italic, "word")]);
}

#[test]
fn normal_inside_italic_ends_it() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        r#"<p><i>a <span style="font-style:normal">b</span> c</i></p>"#,
    );
    assert_eq!(
        marked(&book.blocks[0]),
        [(&MarkKind::Italic, "a"), (&MarkKind::Italic, "c")]
    );
}

#[test]
fn a_tag_inside_the_same_state_adds_no_second_mark() {
    let dir = TempDir::new("book");
    let book = styled(
        dir.path(),
        "<style>.it { font-style: italic }</style>",
        r#"<p><span class="it">a <i>b</i> c</span></p>"#,
        &[],
    );
    assert_eq!(marked(&book.blocks[0]), [(&MarkKind::Italic, "a b c")]);
}

#[test]
fn a_class_on_a_block_marks_the_text_it_holds() {
    let dir = TempDir::new("book");
    let book = styled(
        dir.path(),
        "<style>p.q { font-weight: bold }</style>",
        r#"<p class="q">one</p><p>two</p>"#,
        &[],
    );
    assert_eq!(marked(&book.blocks[0]), [(&MarkKind::Bold, "one")]);
    assert!(book.blocks[1].marks.is_empty());
}

#[test]
fn a_missing_or_unreadable_stylesheet_leaves_the_book_readable() {
    let dir = TempDir::new("book");
    let head = r#"<link rel="stylesheet" href="../css/absent.css"/>
        <link rel="stylesheet" href="../css/bad.css"/>"#;
    let body = r#"<p>a <span class="it">word</span> b</p>"#;
    let book = styled(
        dir.path(),
        head,
        body,
        &[("css/bad.css", &[0xff, 0xfe, 0x2e, 0x69, 0x74])],
    );
    assert_eq!(book.blocks[0].text, "a word b");
    assert!(book.blocks[0].marks.is_empty());
}

/// A book of two spine documents, `text.xhtml` then `notes.xhtml`, with
/// `outside.xhtml` in the manifest but not the spine; each body may use
/// `epub:type`.
fn linked(dir: &Path, text: &str, notes: &str) -> Book {
    let page = |body: &str| {
        format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>t</title></head><body>{body}</body></html>"#
        )
    };
    let (text, notes, outside) = (page(text), page(notes), page("<p id=\"o\">Out.</p>"));
    let path = Epub {
        package_path: "content.opf",
        manifest: &[
            ("t", "text.xhtml", XHTML),
            ("n", "notes.xhtml", XHTML),
            ("o", "outside.xhtml", XHTML),
        ],
        spine: &["t", "n"],
        files: &[
            ("text.xhtml", &text),
            ("notes.xhtml", &notes),
            ("outside.xhtml", &outside),
        ],
    }
    .write(dir);
    read_book(&path).expect("reads")
}

/// Each link in `book`, as the text it covers, where it goes and whether it
/// is a note.
fn links(book: &Book) -> Vec<(&str, &LinkTarget, bool)> {
    book.blocks
        .iter()
        .flat_map(|block| {
            block.marks.iter().filter_map(|m| match &m.kind {
                MarkKind::Link { to, note } => Some((&block.text[m.range.clone()], to, *note)),
                _ => None,
            })
        })
        .collect()
}

/// The index of the block whose text is `text`.
fn block_of(book: &Book, text: &str) -> usize {
    book.blocks
        .iter()
        .position(|b| b.text == text)
        .expect("a block holds the text")
}

#[test]
fn a_noteref_links_to_its_note_block_and_is_a_note() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p>Text<a epub:type="noteref" href="notes.xhtml#n1">1</a>.</p>"#,
        r#"<aside id="n1" epub:type="footnote"><p>The note.</p></aside>"#,
    );
    let note = block_of(&book, "The note.");
    assert_eq!(links(&book), [("1", &LinkTarget::Block(note), true)]);
}

/// A `sup` makes note references of the links inside it, however deep, and of
/// none that comes after it.
#[test]
fn a_sup_reaches_the_links_inside_it_and_no_further() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p>A<sup><i>x<a href="notes.xhtml">1</a></i> <a href="notes.xhtml">2</a></sup> <a href="notes.xhtml">3</a></p><p><a href="notes.xhtml">4</a></p>"#,
        "<p>One.</p>",
    );
    let read: Vec<(&str, bool)> = links(&book)
        .into_iter()
        .map(|(text, _, note)| (text, note))
        .collect();
    assert_eq!(read, [("1", true), ("2", true), ("3", false), ("4", false)]);
}

#[test]
fn a_sup_link_is_a_note() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r##"<p>A<sup><a href="notes.xhtml#n2">2</a></sup> b<a href="#n3"><sup>3</sup></a></p><p id="n3">Three.</p>"##,
        r#"<p id="n2">Two.</p>"#,
    );
    assert_eq!(
        links(&book),
        [
            ("2", &LinkTarget::Block(block_of(&book, "Two.")), true),
            ("3", &LinkTarget::Block(block_of(&book, "Three.")), true),
        ]
    );
}

#[test]
fn a_link_into_an_endnote_section_is_a_note() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p>See <a href="notes.xhtml#e1">this</a>.</p>"#,
        r#"<section epub:type="endnotes"><ol><li id="e1"><p>An endnote.</p></li></ol></section>"#,
    );
    let note = block_of(&book, "An endnote.");
    assert_eq!(links(&book), [("this", &LinkTarget::Block(note), true)]);
}

#[test]
fn a_plain_in_book_link_is_not_a_note() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p>Go and <a href="text.xhtml#ch2">see chapter 2</a>.</p><h2 id="ch2">Chapter 2</h2>"#,
        "<p>Notes.</p>",
    );
    let heading = block_of(&book, "Chapter 2");
    assert_eq!(
        links(&book),
        [("see chapter 2", &LinkTarget::Block(heading), false)]
    );
}

#[test]
fn an_id_on_an_inline_element_targets_its_paragraph() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r##"<p><a href="notes.xhtml#x">go</a></p>"##,
        r#"<p>Before.</p><p>Lead <span id="x">here</span></p>"#,
    );
    let paragraph = block_of(&book, "Lead here");
    assert_eq!(links(&book), [("go", &LinkTarget::Block(paragraph), false)]);
}

#[test]
fn a_link_to_a_document_alone_targets_its_first_block() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p><a href="notes.xhtml">the notes</a></p>"#,
        "<h1>Notes</h1><p>One.</p>",
    );
    let first = block_of(&book, "Notes");
    assert_eq!(
        links(&book),
        [("the notes", &LinkTarget::Block(first), false)]
    );
}

#[test]
fn a_web_link_is_a_url() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p><a href="https://example.org/a">web</a> <a href="mailto:a@example.org">mail</a> <a href="javascript:void(0)">script</a></p>"#,
        "<p>Notes.</p>",
    );
    assert_eq!(
        links(&book),
        [
            (
                "web",
                &LinkTarget::Url("https://example.org/a".into()),
                false
            ),
            (
                "mail",
                &LinkTarget::Url("mailto:a@example.org".into()),
                false
            ),
        ]
    );
}

#[test]
fn an_unresolvable_link_is_no_mark() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r##"<p><a href="notes.xhtml#absent">a</a> <a href="outside.xhtml#o">b</a> <a href="../../text.xhtml#t">c</a> <a href="#">d</a></p>"##,
        "<p>Notes.</p>",
    );
    assert_eq!(book.blocks[0].text, "a b c d");
    assert_eq!(links(&book), []);
}

#[test]
fn a_link_to_a_dropped_verse_number_goes_to_the_next_block() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p><a href="notes.xhtml#l10">line ten</a></p>"#,
        &format!(
            "{}<p id=\"l10\">10</p>{}<p>15</p>{}",
            verse(6, 9),
            verse(10, 14),
            verse(15, 16)
        ),
    );
    assert!(
        book.blocks.iter().all(|b| b.text != "10"),
        "the number is cut"
    );
    let line = block_of(&book, "line 10");
    assert_eq!(
        links(&book),
        [("line ten", &LinkTarget::Block(line), false)]
    );
}

#[test]
fn links_into_note_and_notes_and_footnotes_sections_are_notes() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p><a href="notes.xhtml#a">a</a> <a href="notes.xhtml#b">b</a> <a href="notes.xhtml#c">c</a></p>"#,
        r#"<aside id="a" epub:type="note"><p>Note.</p></aside>
           <section epub:type="notes"><p id="b">Notes.</p></section>
           <section epub:type="footnotes"><p id="c">Footnotes.</p></section>"#,
    );
    assert_eq!(
        links(&book),
        [
            ("a", &LinkTarget::Block(block_of(&book, "Note.")), true),
            ("b", &LinkTarget::Block(block_of(&book, "Notes.")), true),
            ("c", &LinkTarget::Block(block_of(&book, "Footnotes.")), true),
        ]
    );
}

#[test]
fn a_link_to_a_notes_section_itself_is_no_note() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p><a href="notes.xhtml#notes">notes</a> <a href="notes.xhtml#one">one</a></p>"#,
        r#"<section id="notes" epub:type="endnotes"><h2>Notes</h2>
           <aside id="one" epub:type="endnote"><p>One.</p></aside></section>"#,
    );
    assert_eq!(
        links(&book),
        [
            ("notes", &LinkTarget::Block(block_of(&book, "Notes")), false),
            ("one", &LinkTarget::Block(block_of(&book, "One.")), true),
        ]
    );
}

#[test]
fn a_notes_lists_headings_are_no_notes_though_the_notes_under_them_are() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p><a href="notes.xhtml#title">title</a> <a href="notes.xhtml#part">part</a> <a href="notes.xhtml#n1">one</a> <a href="notes.xhtml#n2">two</a></p>"#,
        r#"<section epub:type="endnotes"><h2 id="title">Notes</h2><h3><span id="part">Part</span> 1</h3>
           <aside id="n1" epub:type="endnote"><p>One.</p></aside>
           <aside epub:type="endnote"><h4 id="n2">Two</h4><p>Said.</p></aside></section>"#,
    );
    assert_eq!(
        links(&book),
        [
            ("title", &LinkTarget::Block(block_of(&book, "Notes")), false),
            ("part", &LinkTarget::Block(block_of(&book, "Part 1")), false),
            ("one", &LinkTarget::Block(block_of(&book, "One.")), true),
            ("two", &LinkTarget::Block(block_of(&book, "Two")), true),
        ]
    );
}

#[test]
fn a_heading_inside_a_note_of_a_notes_list_is_the_notes_typed_or_not() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p id="r1">See<a href="notes.xhtml#n1"><sup>1</sup></a> <a href="notes.xhtml#n2">two</a> <a href="notes.xhtml#n3">three</a> <a href="notes.xhtml#top">top</a>.</p>"#,
        r#"<section epub:type="endnotes"><header><h2 id="top">Notes</h2></header><ol>
           <li id="n1"><h4><a href="text.xhtml#r1"><sup>1</sup></a></h4><p>One.</p></li>
           <li><h4 id="n2">Two</h4><p>Said.</p></li></ol>
           <aside epub:type="endnote"><h4 id="n3"><a href="text.xhtml#r1"><sup>3</sup></a> Three</h4></aside></section>"#,
    );
    let text = LinkTarget::Block(block_of(&book, "See1 two three top."));
    assert_eq!(
        links(&book),
        [
            ("1", &LinkTarget::Block(block_of(&book, "1")), true),
            ("two", &LinkTarget::Block(block_of(&book, "Two")), true),
            (
                "three",
                &LinkTarget::Block(block_of(&book, "3 Three")),
                true
            ),
            ("top", &LinkTarget::Block(block_of(&book, "Notes")), false),
            ("1", &text, false),
            ("3", &text, false),
        ]
    );
}

#[test]
fn a_heading_of_a_group_of_notes_and_the_group_itself_are_no_notes() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p><a href="notes.xhtml#notes">notes</a> <a href="notes.xhtml#c1">c1</a> <a href="notes.xhtml#g2">g2</a> <a href="notes.xhtml#n1">one</a> <a href="notes.xhtml#n2">two</a></p>"#,
        r#"<section epub:type="endnotes"><div class="title"><h1 id="notes">Notes</h1></div>
           <section><h3 id="c1">Chapter 1</h3><ol><li id="n1"><p>One.</p></li></ol></section>
           <section id="g2"><h3>Chapter 2</h3><div id="n2"><p>Two.</p></div></section></section>"#,
    );
    assert_eq!(
        links(&book),
        [
            ("notes", &LinkTarget::Block(block_of(&book, "Notes")), false),
            (
                "c1",
                &LinkTarget::Block(block_of(&book, "Chapter 1")),
                false
            ),
            (
                "g2",
                &LinkTarget::Block(block_of(&book, "Chapter 2")),
                false
            ),
            ("one", &LinkTarget::Block(block_of(&book, "One.")), true),
            ("two", &LinkTarget::Block(block_of(&book, "Two.")), true),
        ]
    );
}

/// A document whose `body` or `html` is the notes list, as one that holds
/// nothing else may be typed, and one that is a single note. Under a list that
/// is the `html`, the `body` is no group of notes and so the note itself, its
/// heading with it.
#[test]
fn a_notes_type_on_the_body_or_the_document_counts() {
    let dir = TempDir::new("book-body-notes");
    let text = xhtml(r#"<p><a href="b.xhtml#n1">one</a> <a href="b.xhtml#top">top</a></p>"#);
    for (from, to, top) in [
        ("<body>", r#"<body type="endnotes">"#, false),
        ("<html ", r#"<html type="footnotes" "#, true),
        ("<body>", r#"<body type="footnote">"#, true),
        ("<html ", r#"<html type="footnote" "#, true),
        ("<body>", r#"<body type="chapter">"#, false),
    ] {
        let notes = xhtml(r#"<h2 id="top">Notes</h2><p id="n1">One.</p>"#).replace(from, to);
        let path = Epub {
            package_path: "content.opf",
            manifest: &[("a", "a.xhtml", XHTML), ("b", "b.xhtml", XHTML)],
            spine: &["a", "b"],
            files: &[("a.xhtml", &text), ("b.xhtml", &notes)],
        }
        .write(dir.path());
        let book = read_book(&path).expect("reads");
        let one = LinkTarget::Block(block_of(&book, "One."));
        let heading = LinkTarget::Block(block_of(&book, "Notes"));
        assert_eq!(
            links(&book),
            [
                ("one", &one, !to.contains("chapter")),
                ("top", &heading, top)
            ],
            "{to}"
        );
    }
}

/// A group of notes is looked into only where an id or a link asks what it
/// opens on, and each group once: one of hundreds inside one another, before
/// a long run of comments, would else be gone through from each.
#[test]
fn a_group_of_notes_is_looked_into_once_and_only_where_it_is_asked_of() {
    let walked = |outer: &str, group: &str| {
        let body = nested(49, group, "</div>", "<h2>Notes</h2>");
        let body = nested(1, outer, "</div>", &body);
        let text = xhtml(&format!(r#"<section type="endnotes">{body}</section>"#));
        let doc = parse_xml(&text).expect("parses");
        let room = Room {
            left: 1 << 20,
            full: false,
        };
        document_blocks(&doc, "d", Styles::default(), room, &plenty())
            .openings
            .len()
    };
    let (plain, linked) = ("<div>", r#"<div id="a">"#);
    assert_eq!(walked(plain, plain), 0);
    assert_eq!(walked(linked, plain), 50);
    assert_eq!(walked(linked, linked), 50);

    // What is known of a group stands for each around it.
    let text = "<div><div><p/></div></div>";
    let doc = parse_xml(text).expect("parses");
    let inner = doc.root_element().first_child().expect("a group");
    let mut walk = Walk::default();
    assert!(!walk.opens_on_heading(doc.root_element()));
    walk.openings = HashMap::from([(inner.id(), true)]);
    assert!(walk.opens_on_heading(doc.root_element()));
}

#[test]
fn a_link_back_out_of_a_note_is_a_plain_jump_whatever_its_markup() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p id="ref1">Text<a epub:type="noteref" href="notes.xhtml#n1"><sup>1</sup></a>.</p>"#,
        r##"<aside id="n1" epub:type="footnote"><p><a href="text.xhtml#ref1"><sup>1</sup></a> The note, <a epub:type="noteref" href="#n2">2</a>.</p></aside>
           <aside id="n2" epub:type="footnote"><p>Two.</p></aside>"##,
    );
    assert_eq!(
        links(&book),
        [
            (
                "1",
                &LinkTarget::Block(block_of(&book, "1 The note, 2.")),
                true
            ),
            ("1", &LinkTarget::Block(block_of(&book, "Text1.")), false),
            ("2", &LinkTarget::Block(block_of(&book, "Two.")), true),
        ]
    );
}

#[test]
fn an_id_on_the_body_targets_its_documents_first_block() {
    let dir = TempDir::new("book");
    let text = xhtml(r#"<p><a href="b.xhtml#top">top</a></p>"#);
    let other = xhtml("<p>First.</p><p>Second.</p>").replace("<body>", r#"<body id="top">"#);
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("a", "a.xhtml", XHTML), ("b", "b.xhtml", XHTML)],
        spine: &["a", "b"],
        files: &[("a.xhtml", &text), ("b.xhtml", &other)],
    }
    .write(dir.path());
    let book = read_book(&path).expect("reads");
    let first = block_of(&book, "First.");
    assert_eq!(links(&book), [("top", &LinkTarget::Block(first), false)]);
}

#[test]
fn a_links_href_resolves_against_its_own_documents_directory() {
    let dir = TempDir::new("book");
    let chapter =
        xhtml(r#"<p><a href="../notes/n.xhtml#x">see</a> <a href="n.xhtml#x">not here</a></p>"#);
    let notes = xhtml(r#"<p>Before.</p><p id="x">The target.</p>"#);
    let path = Epub {
        package_path: "OEBPS/content.opf",
        manifest: &[
            ("c", "text/ch1.xhtml", XHTML),
            ("n", "notes/n.xhtml", XHTML),
        ],
        spine: &["c", "n"],
        files: &[
            ("OEBPS/text/ch1.xhtml", &chapter),
            ("OEBPS/notes/n.xhtml", &notes),
        ],
    }
    .write(dir.path());
    let book = read_book(&path).expect("reads");
    assert_eq!(book.blocks[2].id.document, "OEBPS/notes/n.xhtml");
    let target = block_of(&book, "The target.");
    assert_eq!(links(&book), [("see", &LinkTarget::Block(target), false)]);
}

/// One spine document, `text/doc.xhtml`, a directory below the package.
fn in_text_directory(dir: &Path, body: &str) -> Book {
    let doc = xhtml(body);
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("d", "text/doc.xhtml", XHTML)],
        spine: &["d"],
        files: &[("text/doc.xhtml", &doc)],
    }
    .write(dir);
    read_book(&path).expect("reads")
}

/// Each inline image in `book`: its block's text, where it stands, its path
/// and its alt text.
fn images(book: &Book) -> Vec<(&str, std::ops::Range<usize>, &str, &str)> {
    book.blocks
        .iter()
        .flat_map(|block| {
            block.marks.iter().filter_map(|m| match &m.kind {
                MarkKind::Image { src, alt, .. } => Some((
                    block.text.as_str(),
                    m.range.clone(),
                    src.as_str(),
                    alt.as_str(),
                )),
                _ => None,
            })
        })
        .collect()
}

/// A figure read from spine document `document`, set before block `before`.
fn figure(document: &str, before: usize, src: &str, alt: &str) -> Figure {
    Figure {
        document: document.to_string(),
        before,
        src: src.to_string(),
        alt: alt.to_string(),
        link: None,
        page: false,
    }
}

/// [`figure`], the whole of its spine document.
fn page(document: &str, before: usize, src: &str, alt: &str) -> Figure {
    Figure {
        page: true,
        ..figure(document, before, src, alt)
    }
}

/// Each inline image in `book` by its path, and where its link goes and
/// whether it calls a note.
fn image_links(book: &Book) -> Vec<(&str, Option<(&LinkTarget, bool)>)> {
    book.blocks
        .iter()
        .flat_map(|block| {
            block.marks.iter().filter_map(|m| match &m.kind {
                MarkKind::Image { src, link, .. } => {
                    Some((src.as_str(), link.as_ref().map(|l| (&l.to, l.note))))
                }
                _ => None,
            })
        })
        .collect()
}

#[test]
fn an_image_set_in_a_link_carries_it_though_the_link_covers_no_text() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        concat!(
            r#"<p>Go <a href="notes.xhtml#x"><img src="next.png"/></a> on,"#,
            r#"<a epub:type="noteref" href="notes.xhtml#n1"> <img src="star.png"/> </a><img src="plain.png"/>"#,
            r#" <a href="https://example.com/"><img src="out.png"/></a><a href="nowhere.xhtml"><img src="broken.png"/></a>.</p>"#,
        ),
        r#"<p id="x">There.</p><aside id="n1" epub:type="footnote"><p>The note.</p></aside>"#,
    );
    assert_eq!(book.blocks[0].text, "Go on, .", "the text is as it was");
    let there = LinkTarget::Block(block_of(&book, "There."));
    let note = LinkTarget::Block(block_of(&book, "The note."));
    let out = LinkTarget::Url("https://example.com/".to_string());
    assert_eq!(
        image_links(&book),
        [
            ("next.png", Some((&there, false))),
            ("star.png", Some((&note, true))),
            ("plain.png", None),
            ("out.png", Some((&out, false))),
            ("broken.png", None),
        ]
    );
    assert_eq!(links(&book), [], "no link mark covers nothing");
}

#[test]
fn a_figure_set_in_a_link_carries_it_joined_in_its_own_document() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        concat!(
            r#"<p>Start.</p><div><a href="https://example.com/"><img src="ad.png"/></a></div>"#,
            r#"<p><a href="notes.xhtml#x"><img src="next.png"/></a></p><p>Mid.</p>"#,
            r#"<a href="nowhere.xhtml"><img src="broken.png"/></a>"#,
        ),
        r##"<p id="x">There.</p><p><a href="#y"><img src="back.png"/></a></p><p id="y">Why.</p>"##,
    );
    let read: Vec<&str> = book.blocks.iter().map(|b| b.text.as_str()).collect();
    assert_eq!(read, ["Start.", "Mid.", "There.", "Why."]);
    let linked = |document, before, src, to: LinkTarget| Figure {
        link: Some(ImageLink { to, note: false }),
        ..figure(document, before, src, "")
    };
    assert_eq!(
        book.figures,
        [
            linked(
                "text.xhtml",
                1,
                "ad.png",
                LinkTarget::Url("https://example.com/".into())
            ),
            linked("text.xhtml", 1, "next.png", LinkTarget::Block(2)),
            figure("text.xhtml", 2, "broken.png", ""),
            linked("notes.xhtml", 3, "back.png", LinkTarget::Block(3)),
        ]
    );
}

#[test]
fn an_image_alone_between_paragraphs_is_a_figure() {
    let dir = TempDir::new("book");
    let book = in_text_directory(
        dir.path(),
        r#"<p>a</p><div><img src="../img/map.png" alt="Map"/></div><p>b</p>"#,
    );
    let read: Vec<&str> = book.blocks.iter().map(|b| b.text.as_str()).collect();
    assert_eq!(read, ["a", "b"]);
    assert_eq!(
        book.figures,
        [figure("text/doc.xhtml", 1, "img/map.png", "Map")]
    );
    assert_eq!(images(&book), []);
}

#[test]
fn an_image_inside_a_paragraph_is_an_inline_mark() {
    let dir = TempDir::new("book");
    let book = in_text_directory(dir.path(), r#"<p>x <img src="g.png" alt="*"/> y</p>"#);
    assert_eq!(book.blocks[0].text, "x y");
    assert_eq!(images(&book), [("x y", 2..2, "text/g.png", "*")]);
    assert_eq!(book.figures, []);
}

#[test]
fn an_svg_image_is_read_by_its_xlink_href() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        r#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="cover.jpg"/></svg>"#,
    );
    assert!(book.blocks.is_empty());
    assert_eq!(book.figures, [page("doc.xhtml", 0, "cover.jpg", "")]);
}

#[test]
fn an_image_alone_in_its_document_is_a_page_and_one_beside_text_is_not() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<div><img src="cover.png" alt="Cover"/></div>"#,
        r#"<p>Text.</p><img src="map.png" alt="Map"/><p>More.</p>"#,
    );
    let read: Vec<&str> = book.blocks.iter().map(|b| b.text.as_str()).collect();
    assert_eq!(read, ["Text.", "More."]);
    assert_eq!(
        book.figures,
        [
            page("text.xhtml", 0, "cover.png", "Cover"),
            figure("notes.xhtml", 1, "map.png", "Map")
        ]
    );
}

#[test]
fn two_images_alone_in_their_document_are_not_pages() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<div><img src="logo.png" alt="Logo"/><img src="title.png" alt="Title"/></div>"#,
        r#"<p>Text.</p>"#,
    );
    assert_eq!(
        book.figures,
        [
            figure("text.xhtml", 0, "logo.png", "Logo"),
            figure("text.xhtml", 0, "title.png", "Title")
        ]
    );
}

#[test]
fn a_figure_after_the_last_block_has_before_equal_to_the_block_count() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        r#"<p>a</p><p>b</p><img src="end.png" alt="The end"/>"#,
    );
    assert_eq!(book.blocks.len(), 2);
    assert_eq!(book.figures, [figure("doc.xhtml", 2, "end.png", "The end")]);
}

#[test]
fn an_image_whose_src_climbs_out_is_left_out() {
    let dir = TempDir::new("book");
    let book = one_document(
        dir.path(),
        r#"<p>x <img src="../in.png"/> y</p><div><img src="../../out.png"/></div>"#,
    );
    assert_eq!(book.blocks[0].text, "x y");
    assert_eq!(images(&book), []);
    assert_eq!(book.figures, []);
}

#[test]
fn figures_follow_the_blocks_numbering_kept_across_documents() {
    let dir = TempDir::new("book");
    let book = linked(
        dir.path(),
        r#"<p>Start.</p><img src="a.png"/>"#,
        &format!(
            "{}<p>10</p><img src=\"b.png\"/>{}<p>15</p>{}",
            verse(6, 9),
            verse(10, 14),
            verse(15, 16)
        ),
    );
    let line = block_of(&book, "line 10");
    assert_eq!(
        book.figures,
        [
            figure("text.xhtml", 1, "a.png", ""),
            figure("notes.xhtml", line, "b.png", "")
        ]
    );
}

#[test]
fn a_figure_keeps_the_document_it_was_read_from() {
    let dir = TempDir::new("book");
    let (one, two) = (
        xhtml(r#"<p>One.</p><img src="one.png"/>"#),
        xhtml(r#"<img src="two.png"/><p>Two.</p>"#),
    );
    let path = Epub {
        package_path: "content.opf",
        manifest: &[("one", "one.xhtml", XHTML), ("two", "two.xhtml", XHTML)],
        spine: &["one", "two"],
        files: &[("one.xhtml", &one), ("two.xhtml", &two)],
    }
    .write(dir.path());
    let book = read_book(&path).expect("reads");
    let set_before: Vec<usize> = book.figures.iter().map(|f| f.before).collect();
    assert_eq!(
        set_before,
        [1, 1],
        "the fixture: one's last image and two's first both stand between the book's two blocks"
    );
    assert_eq!(book.figures[0].document, book.blocks[0].id.document);
    assert_eq!(book.figures[1].document, book.blocks[1].id.document);
    assert_ne!(book.figures[0].document, book.figures[1].document);
}

#[test]
fn an_inline_image_follows_the_verse_number_cut() {
    let dir = TempDir::new("book");
    let book = in_text_directory(
        dir.path(),
        &format!(
            r#"<p>5 Sing <img src="g.png"/>goddess</p>{}<p>10 the wrath</p>"#,
            verse(6, 9)
        ),
    );
    assert_eq!(book.blocks[0].line, Some(5));
    assert_eq!(images(&book), [("Sing goddess", 5..5, "text/g.png", "")]);
}

struct CustomEpub<'a> {
    filename: &'a str,
    package_path: &'a str,
    opf_version: &'a str,
    metadata: &'a str,
    manifest: &'a str,
    spine: &'a str,
    guide: &'a str,
    files: &'a [(&'a str, &'a [u8])],
}

impl CustomEpub<'_> {
    fn write(&self, dir: &Path) -> PathBuf {
        let guide = if self.guide.is_empty() {
            String::new()
        } else {
            format!("<guide>{}</guide>", self.guide)
        };
        let package = format!(
            r#"<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/opf" version="{}">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">{}</metadata>
  <manifest>{}</manifest>
  <spine>{}</spine>
  {guide}
</package>"#,
            self.opf_version, self.metadata, self.manifest, self.spine
        );
        let container = format!(
            r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="{}" media-type="application/oebps-package+xml"/></rootfiles>
</container>"#,
            self.package_path
        );
        let path = dir.join(self.filename);
        let file = std::fs::File::create(&path).expect("create");
        let mut zip = zip::ZipWriter::new(file);
        let mut put = |name: &str, bytes: &[u8]| {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .expect("start");
            std::io::Write::write_all(&mut zip, bytes).expect("write");
        };
        put("mimetype", b"application/epub+zip");
        put("META-INF/container.xml", container.as_bytes());
        put(self.package_path, package.as_bytes());
        for (name, bytes) in self.files {
            put(name, bytes);
        }
        zip.finish().expect("finish");
        path
    }
}

#[test]
fn epub3_cover_image_wins_over_alphabetical_first_image() {
    let dir = TempDir::new("epub3-cover");
    let ch1 = xhtml("<p>Chapter one.</p>");
    let path = CustomEpub {
        filename: "book.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "3.0",
        metadata: r#"<dc:title>Test</dc:title>"#,
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="cov" href="images/z_cover.jpg" media-type="image/jpeg" properties="cover-image"/>"#,
            r#"<item id="c1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="c1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/images/z_cover.jpg", b"z-cover-bytes"),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let book = read_book(&path).expect("reads");
    assert_eq!(
        book.cover_entry.as_deref(),
        Some("OEBPS/images/z_cover.jpg")
    );
    let cover = crate::epub_cover(&path)
        .expect("epub_cover reads")
        .expect("cover exists");
    assert_eq!(cover.name, "OEBPS/images/z_cover.jpg");
    assert_eq!(cover.bytes, b"z-cover-bytes");
}

#[test]
fn epub2_meta_cover_resolves_image_and_xhtml_wrapper() {
    let dir = TempDir::new("epub2-meta-cover");
    let ch1 = xhtml("<p>Body text.</p>");

    // Reversed attribute order (content before name), percent-encoded href, ASCII case mismatch.
    let direct = CustomEpub {
        filename: "direct.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: r#"<meta content="c1" name="Cover"/>"#,
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="c1" href="Images/My%20Cover.jpg" media-type="image/jpeg"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/images/my cover.jpg", b"my-cover-bytes"),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let book = read_book(&direct).expect("reads");
    assert_eq!(
        book.cover_entry.as_deref(),
        Some("OEBPS/images/my cover.jpg")
    );
    let cover = crate::epub_cover(&direct)
        .expect("epub_cover reads")
        .expect("cover exists");
    assert_eq!(cover.name, "OEBPS/images/my cover.jpg");
    assert_eq!(cover.bytes, b"my-cover-bytes");

    // XHTML wrapper referenced by <meta name="cover" content="cover-doc"/> containing SVG <image>.
    let wrapper_doc = xhtml(
        r#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../Images/Cover.JPG"/></svg>"#,
    );
    let wrapped = CustomEpub {
        filename: "wrapped.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: r#"<meta name="cover" content="cover-doc"/>"#,
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="cover-doc" href="xhtml/cover.xhtml" media-type="application/xhtml+xml"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/images/cover.jpg", b"wrapped-cover-bytes"),
            ("OEBPS/xhtml/cover.xhtml", wrapper_doc.as_bytes()),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let wrapped_book = read_book(&wrapped).expect("reads");
    assert_eq!(
        wrapped_book.cover_entry.as_deref(),
        Some("OEBPS/images/cover.jpg")
    );
    let wrapped_cover = crate::epub_cover(&wrapped)
        .expect("epub_cover reads")
        .expect("cover exists");
    assert_eq!(wrapped_cover.name, "OEBPS/images/cover.jpg");
    assert_eq!(wrapped_cover.bytes, b"wrapped-cover-bytes");

    // Fallback: <meta name="cover" content="..."> matching manifest href directly when no id matches.
    let by_href = CustomEpub {
        filename: "by-href.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: r#"<meta name="cover" content="images/z_cover.jpg"/>"#,
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="cov" href="images/z_cover.jpg" media-type="image/jpeg"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/images/z_cover.jpg", b"href-cover-bytes"),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let href_book = read_book(&by_href).expect("reads");
    assert_eq!(
        href_book.cover_entry.as_deref(),
        Some("OEBPS/images/z_cover.jpg")
    );
}

#[test]
fn guide_cover_reference_strips_fragment_and_extracts_wrapper_image() {
    let dir = TempDir::new("guide-cover");
    let cover_doc =
        xhtml(r#"<div id="top"><img src="../images/guide_cover.png#x" alt="Cover"/></div>"#);
    let ch1 = xhtml("<p>Body.</p>");
    let path = CustomEpub {
        filename: "guide.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: "",
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="covdoc" href="xhtml/cover.xhtml" media-type="application/xhtml+xml"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: r#"<reference type="Cover" title="Cover" href="xhtml/cover.xhtml#top"/>"#,
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/images/guide_cover.png", b"guide-cover-bytes"),
            ("OEBPS/xhtml/cover.xhtml", cover_doc.as_bytes()),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let book = read_book(&path).expect("reads");
    assert_eq!(
        book.cover_entry.as_deref(),
        Some("OEBPS/images/guide_cover.png")
    );
    let cover = crate::epub_cover(&path)
        .expect("epub_cover reads")
        .expect("cover exists");
    assert_eq!(cover.name, "OEBPS/images/guide_cover.png");
    assert_eq!(cover.bytes, b"guide-cover-bytes");

    let direct_path = CustomEpub {
        filename: "guide-direct.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: "",
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="cov" href="images/z_cover.jpg" media-type="image/jpeg"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: r#"<reference type="cover" href="images/z_cover.jpg#page"/>"#,
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/images/z_cover.jpg", b"guide-direct-bytes"),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());
    assert_eq!(
        read_book(&direct_path)
            .expect("reads")
            .cover_entry
            .as_deref(),
        Some("OEBPS/images/z_cover.jpg")
    );
}

#[test]
fn spine0_lone_image_fallback_ignores_svg_title_desc_and_rejects_mixed_text() {
    let dir = TempDir::new("spine0-fallback");
    let lone_svg = xhtml(
        r#"<svg xmlns="http://www.w3.org/2000/svg"><title>Cover</title><desc>Art</desc><image href="../img/real.png"/></svg>"#,
    );
    let ch1 = xhtml("<p>Hello.</p>");
    let lone_path = CustomEpub {
        filename: "lone.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: "",
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="cov" href="xhtml/cover.xhtml" media-type="application/xhtml+xml"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="cov"/><itemref idref="ch1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/img/real.png", b"real-cover-bytes"),
            ("OEBPS/xhtml/cover.xhtml", lone_svg.as_bytes()),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let book = read_book(&lone_path).expect("reads");
    assert_eq!(book.cover_entry.as_deref(), Some("OEBPS/img/real.png"));
    let cover = crate::epub_cover(&lone_path)
        .expect("epub_cover reads")
        .expect("cover exists");
    assert_eq!(cover.name, "OEBPS/img/real.png");
    assert_eq!(cover.bytes, b"real-cover-bytes");
    // Book::blocks and SKIPPED_ELEMENTS remain untouched by the cover-only spine[0] check.
    assert!(!SKIPPED_ELEMENTS.contains(&"title") && !SKIPPED_ELEMENTS.contains(&"desc"));
    assert_eq!(
        texts(&book),
        [
            (BlockKind::Paragraph, "CoverArt"),
            (BlockKind::Paragraph, "Hello."),
        ]
    );

    let mixed_doc = xhtml(r#"<p>Preface</p><img src="../img/real.png"/>"#);
    let mixed_path = CustomEpub {
        filename: "mixed.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: "",
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/img/real.png", b"real-cover-bytes"),
            ("OEBPS/xhtml/ch1.xhtml", mixed_doc.as_bytes()),
        ],
    }
    .write(dir.path());

    let mixed_book = read_book(&mixed_path).expect("reads");
    assert_eq!(mixed_book.cover_entry, None);
    assert!(crate::epub_cover(&mixed_path).expect("reads").is_none());
}

#[test]
fn inline_svg_cover_and_text_only_epub_return_no_cover() {
    let dir = TempDir::new("no-cover");
    let svg_doc = xhtml(r#"<svg xmlns="http://www.w3.org/2000/svg"><path d="M0 0 L10 10"/></svg>"#);
    let ch1 = xhtml("<p>Paragraph.</p>");
    let inline_svg_path = CustomEpub {
        filename: "inline-svg.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "2.0",
        metadata: "",
        manifest: concat!(
            r#"<item id="logo" href="images/logo.jpg" media-type="image/jpeg"/>"#,
            r#"<item id="cov" href="xhtml/cover.html" media-type="application/xhtml+xml"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: r#"<reference type="cover" href="xhtml/cover.html"/>"#,
        files: &[
            ("OEBPS/images/logo.jpg", b"unrelated-logo"),
            ("OEBPS/xhtml/cover.html", svg_doc.as_bytes()),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let inline_book = read_book(&inline_svg_path).expect("reads");
    assert_eq!(inline_book.cover_entry, None);
    assert!(
        crate::epub_cover(&inline_svg_path)
            .expect("reads")
            .is_none()
    );

    let text_only_path = crate::test_support::epub(dir.path(), "text-only.epub", &["One line."]);
    let text_only_book = read_book(&text_only_path).expect("reads");
    assert_eq!(text_only_book.cover_entry, None);
    assert!(crate::epub_cover(&text_only_path).expect("reads").is_none());

    let svg_prop_path = CustomEpub {
        filename: "svg-prop.epub",
        package_path: "OEBPS/content.opf",
        opf_version: "3.0",
        metadata: "",
        manifest: concat!(
            r#"<item id="logo" href="images/logo.jpg" media-type="image/jpeg"/>"#,
            r#"<item id="cov" href="images/cover.svg" media-type="image/svg+xml" properties="cover-image"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/logo.jpg", b"unrelated-logo"),
            ("OEBPS/images/cover.svg", b"<svg/>"),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());

    let svg_prop_book = read_book(&svg_prop_path).expect("reads");
    assert_eq!(svg_prop_book.cover_entry, None);
    assert!(crate::epub_cover(&svg_prop_path).expect("reads").is_none());
}

#[test]
fn author_extraction_prefers_first_aut_role_epub2_and_epub3() {
    let dir = TempDir::new("authors");
    let ch1 = xhtml("<p>Text.</p>");

    let epub2 = CustomEpub {
        filename: "epub2.epub",
        package_path: "content.opf",
        opf_version: "2.0",
        metadata: r#"<dc:creator opf:role="trl">Translator</dc:creator><dc:creator opf:role="aut">Marcel Proust</dc:creator>"#,
        manifest: r#"<item id="d" href="ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        spine: r#"<itemref idref="d"/>"#,
        guide: "",
        files: &[("ch1.xhtml", ch1.as_bytes())],
    }
    .write(dir.path());
    assert_eq!(
        read_book(&epub2).expect("reads").author.as_deref(),
        Some("Marcel Proust")
    );

    let epub3 = CustomEpub {
        filename: "epub3.epub",
        package_path: "content.opf",
        opf_version: "3.0",
        metadata: concat!(
            r#"<dc:creator id="c1">Translator</dc:creator>"#,
            r#"<dc:creator id="c2">Alessandro Manzoni</dc:creator>"#,
            r##"<meta refines="#c1" property="role">trl</meta>"##,
            r##"<meta refines="#c2" property="role">aut</meta>"##,
        ),
        manifest: r#"<item id="d" href="ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        spine: r#"<itemref idref="d"/>"#,
        guide: "",
        files: &[("ch1.xhtml", ch1.as_bytes())],
    }
    .write(dir.path());
    assert_eq!(
        read_book(&epub3).expect("reads").author.as_deref(),
        Some("Alessandro Manzoni")
    );

    let multi_aut = CustomEpub {
        filename: "multi-aut.epub",
        package_path: "content.opf",
        opf_version: "2.0",
        metadata: concat!(
            "<dc:creator opf:role=\"aut\">  Nisioisin,   Illustrated\n  by  Vofan </dc:creator>",
            r#"<dc:creator opf:role="aut">Second Author</dc:creator>"#,
        ),
        manifest: r#"<item id="d" href="ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        spine: r#"<itemref idref="d"/>"#,
        guide: "",
        files: &[("ch1.xhtml", ch1.as_bytes())],
    }
    .write(dir.path());
    assert_eq!(
        read_book(&multi_aut).expect("reads").author.as_deref(),
        Some("Nisioisin, Illustrated by Vofan")
    );

    let no_roles = CustomEpub {
        filename: "no-roles.epub",
        package_path: "content.opf",
        opf_version: "2.0",
        metadata: r#"<dc:creator>   </dc:creator><dc:creator>First Writer</dc:creator><dc:creator>Second Writer</dc:creator>"#,
        manifest: r#"<item id="d" href="ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        spine: r#"<itemref idref="d"/>"#,
        guide: "",
        files: &[("ch1.xhtml", ch1.as_bytes())],
    }
    .write(dir.path());
    assert_eq!(
        read_book(&no_roles).expect("reads").author.as_deref(),
        Some("First Writer")
    );

    let no_creators = CustomEpub {
        filename: "none.epub",
        package_path: "content.opf",
        opf_version: "2.0",
        metadata: r#"<dc:title>Only Title</dc:title>"#,
        manifest: r#"<item id="d" href="ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        spine: r#"<itemref idref="d"/>"#,
        guide: "",
        files: &[("ch1.xhtml", ch1.as_bytes())],
    }
    .write(dir.path());
    assert_eq!(read_book(&no_creators).expect("reads").author, None);
}

#[test]
fn member_cover_sniffs_misnamed_archives_and_reader_signature() {
    let dir = TempDir::new("member-cover");

    let comic_path = dir.path().join("comic.epub");
    {
        let mut zip = zip::ZipWriter::new(std::fs::File::create(&comic_path).expect("create"));
        for (name, bytes) in [("002.jpg", &b"page-two"[..]), ("001.jpg", &b"page-one"[..])] {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .expect("start");
            std::io::Write::write_all(&mut zip, bytes).expect("write");
        }
        zip.finish().expect("finish");
    }
    let comic_cover = crate::member_cover(&comic_path)
        .expect("comic.epub reads")
        .expect("page 0 exists");
    assert_eq!(comic_cover.name, "001.jpg");
    assert_eq!(comic_cover.bytes, b"page-one");

    let ch1 = xhtml("<p>Story.</p>");
    let story_path = CustomEpub {
        filename: "story.zip",
        package_path: "OEBPS/content.opf",
        opf_version: "3.0",
        metadata: "",
        manifest: concat!(
            r#"<item id="logo" href="images/000_logo.png" media-type="image/png"/>"#,
            r#"<item id="cov" href="images/z_cover.jpg" media-type="image/jpeg" properties="cover-image"/>"#,
            r#"<item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>"#,
        ),
        spine: r#"<itemref idref="ch1"/>"#,
        guide: "",
        files: &[
            ("OEBPS/images/000_logo.png", b"logo-bytes"),
            ("OEBPS/images/z_cover.jpg", b"z-cover-bytes"),
            ("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes()),
        ],
    }
    .write(dir.path());
    let story_cover = crate::member_cover(&story_path)
        .expect("story.zip reads")
        .expect("opf cover exists");
    assert_eq!(story_cover.name, "OEBPS/images/z_cover.jpg");
    assert_eq!(story_cover.bytes, b"z-cover-bytes");

    let coverless_path = crate::test_support::epub(dir.path(), "coverless.zip", &["No images."]);
    assert!(
        crate::member_cover(&coverless_path)
            .expect("coverless reads")
            .is_none()
    );

    assert_eq!(
        crate::reader_signature("epub-reflow"),
        Some("epub-reflow:v2".to_string())
    );
}
