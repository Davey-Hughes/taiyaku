//! Reading an EPUB as an ordered list of text blocks.
//!
//! The measurement design's §4
//! (`docs/superpowers/specs/2026-09-30-book-alignment-measurement-design.md`):
//! an aligner for books matches paragraphs the way `solve` matches pages, and
//! this is where a book becomes paragraphs. A block is one block-level
//! element that carries text of its own, in spine order and document order.
//!
//! **Strict XML, refused by name.** Every spine document is parsed with
//! `roxmltree`, and one that is not well-formed fails the whole read with its
//! path in the error. A recovering HTML parser would guess, and an aligner
//! scoring text a guess produced cannot say which of its mistakes are its own.
//!
//! **What this leaves out.** Notes are not taken out of the flow, verse lines
//! are not told from prose, and no page markers are kept: the spec's
//! `NoteBody`, `VerseLine` and `page_marker` are not read. A printed line
//! number is, as its line's ([`Block::line`]), so that it is neither text
//! nor a block of its own.

use std::{
    cell::Cell,
    collections::{HashMap, HashSet, hash_map::Entry},
    fs::File,
    io::{Read, Seek},
    path::Path,
    rc::Rc,
};

use self::styles::{Rules, Sheet, Styles};

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Block {
    pub id: BlockId,
    pub kind: BlockKind,
    /// Whitespace collapsed to single spaces and trimmed; soft hyphens removed.
    pub text: String,
    /// The verse line's number where the book prints one (see [`numbered`]).
    pub line: Option<u32>,
    /// How the book sets parts of `text`, sorted by start, a longer mark first
    /// where two start together. Kept beside `text` rather than in it, so that
    /// every offset already counted in `text` (notes, sentences, alignments)
    /// stays where it was.
    pub marks: Vec<Mark>,
}

/// A part of a block's text the book sets apart, and how.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Mark {
    /// Byte offsets into [`Block::text`], always on character boundaries.
    pub range: std::ops::Range<usize>,
    pub kind: MarkKind,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum MarkKind {
    Italic,
    Bold,
    Sup,
    Sub,
    /// A gloss set over the range, which is its base text.
    Ruby {
        reading: String,
    },
    /// `note` where the link is a footnote reference, to be opened in place
    /// rather than followed.
    Link {
        to: LinkTarget,
        note: bool,
    },
    /// An image inside a paragraph, at an empty range where it stands.
    Image {
        src: String,
        alt: String,
        link: Option<ImageLink>,
    },
}

/// The link an image is set in. It rides on the image, not on a
/// [`MarkKind::Link`], because a link's range covers text and an image takes
/// none: a link holding only an image would cover nothing.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ImageLink {
    pub to: LinkTarget,
    /// As [`MarkKind::Link`]'s `note`.
    pub note: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum LinkTarget {
    /// An index into [`Book::blocks`].
    Block(usize),
    Url(String),
}

/// An image standing between blocks rather than inside one.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Figure {
    /// The spine document it was read from, its path as [`BlockId::document`]
    /// spells it, which the block it comes before may not share.
    pub document: String,
    /// The index into [`Book::blocks`] of the block it comes before, the block
    /// count where it comes after the last.
    pub before: usize,
    /// The image's path inside the archive.
    pub src: String,
    pub alt: String,
    pub link: Option<ImageLink>,
    /// Whether it is its spine document's whole content, no block of text or
    /// other image beside it: a cover or a full-page illustration, which the
    /// book means as a page of its own rather than a picture between
    /// paragraphs.
    pub page: bool,
}

/// Where a block sits: its spine document, and its place among that
/// document's blocks, counting from 0.
///
/// Stable within one file and no further: a re-published edition may number
/// its blocks differently.
#[derive(
    Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, serde::Serialize, serde::Deserialize,
)]
pub struct BlockId {
    /// The document's path inside the EPUB archive, as resolved from the package.
    pub document: String,
    pub ordinal: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum BlockKind {
    /// `h1` to `h6`. Only markup decides this: a heading dressed as a `<p>`
    /// stays a paragraph, which is why the aligner must not lean on structure.
    Heading,
    Paragraph,
}

/// The package spine's `page-progression-direction` when it names one (`ltr`
/// or `rtl`); `default`, absent or unknown values leave it `None`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PageProgressionDirection {
    Ltr,
    Rtl,
}

/// An EPUB's text, in reading order.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Book {
    /// The package's first `dc:title`, or `None` if it has none.
    pub title: Option<String>,
    /// The package's primary `dc:creator` (preferring role `"aut"`), or `None` if it has none.
    // Skipped in `ReadBook`'s disk cache (`BOOK_READ_VERSION`): the reader never uses it, so cached readings stay valid.
    #[serde(skip)]
    pub author: Option<String>,
    /// The package's first `dc:language`, as written, or `None` if it has none.
    pub language: Option<String>,
    /// The package spine's `page-progression-direction`, where it declares `ltr` or `rtl`.
    pub page_progression_direction: Option<PageProgressionDirection>,
    /// The resolved archive entry name of the book's raster cover image, if any.
    #[serde(skip)]
    pub cover_entry: Option<String>,
    pub blocks: Vec<Block>,
    /// The images standing between blocks, in reading order.
    pub figures: Vec<Figure>,
}

/// Elements whose text is a block of its own. Anything else is inline, and
/// its text joins the nearest enclosing block.
const BLOCK_ELEMENTS: &[&str] = &[
    "address",
    "article",
    "aside",
    "blockquote",
    "body",
    "caption",
    "dd",
    "div",
    "dt",
    "figcaption",
    "figure",
    "footer",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "header",
    "li",
    "nav",
    "ol",
    "p",
    "pre",
    "section",
    "table",
    "tbody",
    "td",
    "tfoot",
    "th",
    "thead",
    "tr",
    "ul",
];

/// Elements whose text is never read: not part of the book's prose. `rt` and
/// `rp` are ruby's reading glosses and their fallback brackets, set over the
/// text in print rather than in its line, so reading them in would lengthen
/// every glossed passage the aligner measures.
const SKIPPED_ELEMENTS: &[&str] = &["head", "script", "style", "rt", "rp"];

/// The spine's document types. A spine item of any other type (an image, say)
/// carries no text to read, so it is passed over rather than refused.
const DOCUMENT_TYPES: &[&str] = &["application/xhtml+xml", "text/html"];

const SOFT_HYPHEN: char = '\u{ad}';

/// Read the EPUB at `path` into blocks.
///
/// # Errors
///
/// Returns an error naming the file, and where it applies the document inside
/// it, when the file is not a zip, when `META-INF/container.xml` or the package
/// it names is missing or malformed, when the spine names an item the manifest
/// lacks, when an href climbs out of the archive, when a spine document is not
/// well-formed XML or nests its elements deeper than this reader walks, or when
/// the package, a document or the whole book holds more than this reader reads.
pub fn read_book(path: &Path) -> Result<Book, String> {
    let named = |e: String| format!("{}: {e}", path.display());
    let file = File::open(path).map_err(|e| named(e.to_string()))?;
    let reader = std::io::BufReader::with_capacity(crate::pages::ARCHIVE_BUFFER, file);
    let mut archive = zip::ZipArchive::new(reader).map_err(|e| named(e.to_string()))?;
    read_source(&mut Source::new(&mut archive)).map_err(named)
}

/// Read the resolved raster cover image from the EPUB at `path`, if it has one.
///
/// Opens the archive and inspects only `META-INF/container.xml`, the OPF
/// package, and at most one wrapper or opening spine document without reading
/// the book's text.
///
/// # Errors
///
/// Returns an error naming `path` if the file cannot be opened as a zip, or if
/// `META-INF/container.xml` or the package document is missing or malformed.
pub fn epub_cover(path: &Path) -> Result<Option<crate::Page>, String> {
    let named = |e: String| format!("{}: {e}", path.display());
    let file = File::open(path).map_err(|e| named(e.to_string()))?;
    let reader = std::io::BufReader::with_capacity(crate::pages::ARCHIVE_BUFFER, file);
    let mut archive = zip::ZipArchive::new(reader).map_err(|e| named(e.to_string()))?;
    let mut source = Source::new(&mut archive);
    let package = open_package(&mut source).map_err(named)?;
    let Some(entry_name) = resolve_cover_entry(&package, &mut source) else {
        return Ok(None);
    };
    let entry = archive
        .by_name(&entry_name)
        .map_err(|e| format!("{}: {entry_name}: {e}", path.display()))?;
    crate::pages::read_entry(entry, path, entry_name).map(Some)
}

/// Read the text and ordered image names from the same opened EPUB. An
/// unsupported container header leaves its image listing unavailable.
///
/// # Errors
///
/// Returns an error if the open file cannot be read as an EPUB.
pub fn book_with_images(path: &Path, file: &File) -> Result<(Book, Option<Vec<String>>), String> {
    let (book, images) = open_book_with_images(path, file)?;
    Ok((book, images.map(|images| images.names())))
}

/// An EPUB's images, held on the same ZIP handle as its parsed text.
#[derive(Debug)]
pub struct BookImages<'a> {
    path: &'a Path,
    archive: zip::ZipArchive<std::io::BufReader<&'a File>>,
}

impl BookImages<'_> {
    /// The ordered image names used for numbering figures and inline images.
    #[must_use]
    pub fn names(&self) -> Vec<String> {
        crate::pages::page_names_from(&self.archive)
    }

    /// Read an image within the limits of [`crate::archive_page_bounded`].
    pub fn bounded_page(
        &mut self,
        name: &str,
        member_limit: u64,
        remaining: &mut u64,
    ) -> Option<crate::Page> {
        crate::pages::bounded_entry_page(
            &mut self.archive,
            self.path,
            name,
            member_limit,
            remaining,
        )
        .ok()
    }
}

/// Keep the ZIP open for bounded image reads after parsing the text. A header
/// that cannot supply a ZIP listing leaves the image archive unavailable.
///
/// # Errors
///
/// Returns an error if the open file cannot be read as an EPUB.
pub fn open_book_with_images<'a>(
    path: &'a Path,
    mut file: &'a File,
) -> Result<(Book, Option<BookImages<'a>>), String> {
    let named = |e: String| format!("{}: {e}", path.display());
    file.rewind().map_err(|e| named(e.to_string()))?;
    let listable = crate::pages::refuse_unsupported_container(&mut file, path)
        .is_ok_and(|format| format != crate::Format::Rar);
    file.rewind().map_err(|e| named(e.to_string()))?;
    let reader = std::io::BufReader::with_capacity(crate::pages::ARCHIVE_BUFFER, file);
    let mut archive = zip::ZipArchive::new(reader).map_err(|e| named(e.to_string()))?;
    let book = read_source(&mut Source::new(&mut archive)).map_err(named)?;
    Ok((book, listable.then_some(BookImages { path, archive })))
}

fn open_package<R: Read + Seek>(source: &mut Source<'_, R>) -> Result<Package, String> {
    const CONTAINER: &str = "META-INF/container.xml";
    let container = source.text(CONTAINER, MAX_TEXT_BYTES)?;
    let package_path = package_path(&source.parse(CONTAINER, &container)?)?;
    let package = source.text(&package_path, MAX_TEXT_BYTES)?;
    Package::read(&source.parse(&package_path, &package)?, &package_path)
}

fn read_source<R: Read + Seek>(source: &mut Source<'_, R>) -> Result<Book, String> {
    let package = open_package(source)?;
    let cover_entry = resolve_cover_entry(&package, source);
    // Only the cover is looked for in these, and they can be as large as all
    // that is read after them.
    drop((
        package.manifest,
        package.meta_covers,
        package.guide_references,
    ));

    let mut blocks = Vec::new();
    let mut figures = Vec::new();
    let mut sheets = Sheets::default();
    let mut room = Room {
        left: MAX_BOOK_BYTES,
        full: false,
    };
    let mut anchors = Vec::with_capacity(package.spine.len());
    for document in &package.spine {
        let text = numbered_references(&source.text(document, MAX_TEXT_BYTES)?);
        let parsed = source.parse(document, &text)?;
        let styles = document_styles(source, document, &parsed, &mut sheets);
        let walk = document_blocks(&parsed, document, styles, room, &source.left);
        room = walk.room;
        // A stylesheet that cannot be read is left out, as an image or a link
        // whose path cannot be is, but one that spent what the book may take
        // ends the read as a document would.
        source
            .left
            .take(0)
            .map_err(|e| format!("{document}: {e}"))?;
        if room.full {
            return Err(format!(
                "{document}: the book's text and marks take more than {MAX_BOOK_BYTES} bytes"
            ));
        }
        let (numbered, went) = numbered(walk.out);
        let first = blocks.len();
        let figures_from = figures.len();
        // Only a lone image: two set together with no text, a logo above a
        // title graphic say, would each fill a page, parting what the book
        // shows as one.
        let alone = numbered.is_empty() && walk.figures.len() == 1;
        // A figure before a block `numbered` took out, or after the last,
        // comes before the next block kept: the next document's first, or
        // the block count at the book's end.
        figures.extend(walk.figures.into_iter().map(|figure| Figure {
            before: first + went.get(figure.before).copied().unwrap_or(numbered.len()),
            page: alone,
            ..figure
        }));
        anchors.push(Anchors {
            first,
            went,
            kept: numbered.len(),
            figures: figures_from..figures.len(),
            ids: walk.ids,
            links: walk.links,
        });
        for (ordinal, (walked, line)) in numbered.into_iter().enumerate() {
            blocks.push(Block {
                id: BlockId {
                    document: document.to_string(),
                    ordinal,
                },
                kind: walked.kind,
                text: walked.text,
                line,
                marks: walked.marks,
            });
        }
    }
    join_links(
        &package.spine,
        &anchors,
        &mut blocks,
        &mut figures,
        &source.left,
    );
    source.left.take(0)?;
    Ok(Book {
        title: package.title,
        author: package.author,
        language: package.language,
        page_progression_direction: package.page_progression_direction,
        cover_entry,
        blocks,
        figures,
    })
}

/// What one spine document's links, and the links into it, need once every
/// document is read: a link may point at a document not yet read.
struct Anchors {
    /// Where the document's blocks start in [`Book::blocks`].
    first: usize,
    /// Each walked block's index among the blocks [`numbered`] kept.
    went: Vec<usize>,
    /// How many blocks [`numbered`] kept.
    kept: usize,
    /// Where the document's figures sit in [`Book::figures`].
    figures: std::ops::Range<usize>,
    /// See [`Walk::ids`].
    ids: HashMap<String, (usize, bool)>,
    /// See [`Walk::links`].
    links: Vec<ReadLink>,
}

/// A link as its document's walk read it, before its target is known.
struct ReadLink {
    href: String,
    /// Whether its own markup makes it a note reference.
    reference: bool,
    /// Whether it sits inside a note.
    from_note: bool,
}

/// The schemes a link may leave the book by. Any other (`javascript:`,
/// `data:`, a file) is nothing a reader should be sent to.
const WEB_SCHEMES: &[&str] = &["http", "https", "mailto"];

/// Give each link mark in `blocks`, and each image's link there and in
/// `figures`, its target, in place of the index into its document's
/// [`Walk::links`] it was read with, and drop each whose target cannot be
/// found: a broken link is never worth refusing a book over. An image whose
/// link is dropped is kept, unlinked.
fn join_links(
    spine: &[Rc<str>],
    anchors: &[Anchors],
    blocks: &mut [Block],
    figures: &mut [Figure],
    left: &Allowance,
) {
    let by_path: HashMap<&str, &Anchors> = spine.iter().map(Rc::as_ref).zip(anchors).collect();
    let total = blocks.len();
    for (document, anchor) in spine.iter().zip(anchors) {
        let targets: Vec<Option<(LinkTarget, bool)>> = anchor
            .links
            .iter()
            .map(|link| {
                link_target(&link.href, document, &by_path, total, left).map(|(to, into_note)| {
                    // A note's way back to its reference, often set as the
                    // reference is, would otherwise open the text as a note.
                    let back_out = link.from_note && !into_note;
                    (to, !back_out && (link.reference || into_note))
                })
            })
            .collect();
        let joined = |read: usize| targets.get(read).cloned().flatten();
        let join_image = |link: &mut Option<ImageLink>| {
            if let Some(ImageLink {
                to: LinkTarget::Block(read),
                ..
            }) = *link
            {
                *link = joined(read).map(|(to, note)| ImageLink { to, note });
            }
        };
        for block in &mut blocks[anchor.first..anchor.first + anchor.kept] {
            block.marks.retain_mut(|mark| match &mut mark.kind {
                MarkKind::Link {
                    to: LinkTarget::Block(read),
                    ..
                } => match joined(*read) {
                    Some((to, note)) => {
                        mark.kind = MarkKind::Link { to, note };
                        true
                    }
                    None => false,
                },
                MarkKind::Image { link, .. } => {
                    join_image(link);
                    true
                }
                _ => true,
            });
        }
        for figure in &mut figures[anchor.figures.clone()] {
            join_image(&mut figure.link);
        }
    }
}

/// Where `href`, a link in `document`, goes, and whether its target sits
/// inside a note. An in-book target is the block holding the element its
/// fragment names, or the block after where that element stands if it holds
/// none; a document named alone is its first block.
fn link_target(
    href: &str,
    document: &str,
    by_path: &HashMap<&str, &Anchors>,
    total: usize,
    left: &Allowance,
) -> Option<(LinkTarget, bool)> {
    let href = href.trim();
    if let Some(scheme) = scheme(href) {
        return WEB_SCHEMES
            .iter()
            .any(|web| web.eq_ignore_ascii_case(scheme))
            .then(|| (LinkTarget::Url(href.to_string()), false));
    }
    let (path, fragment) = href.split_once('#').unwrap_or((href, ""));
    // `href="#"` is a link to nowhere, kept for a script or a style.
    if path.is_empty() && fragment.is_empty() {
        return None;
    }
    let path = if path.is_empty() {
        let bytes = u64::try_from(document.len()).unwrap_or(u64::MAX);
        left.take(bytes).ok()?;
        document.to_string()
    } else {
        let directory = document.rsplit_once('/').map_or("", |(dir, _)| dir);
        left.resolve(directory, path).ok()?
    };
    let anchor = by_path.get(path.as_str())?;
    let (walked, into_note) = if fragment.is_empty() {
        (0, false)
    } else {
        *anchor
            .ids
            .get(fragment)
            .or_else(|| percent_decode(fragment).and_then(|id| anchor.ids.get(&id)))?
    };
    // An id at or after the document's last block names no block of its own
    // there, and lands on the next document's first, if there is one.
    let kept = anchor.went.get(walked).copied().unwrap_or(anchor.kept);
    let at = anchor.first + kept;
    (at < total).then_some((LinkTarget::Block(at), into_note))
}

/// The scheme `href` opens on, if it is an absolute URL.
fn scheme(href: &str) -> Option<&str> {
    let (scheme, _) = href.split_once(':')?;
    let mut chars = scheme.chars();
    (chars.next()?.is_ascii_alphabetic()
        && chars.all(|c| c.is_ascii_alphanumeric() || "+-.".contains(c)))
    .then_some(scheme)
}

/// The styles `document` answers to: its linked stylesheets, then its
/// `<style>` elements. A sheet that is missing, is not UTF-8 or is past
/// [`MAX_TEXT_BYTES`] adds none, nor does one whose rules are past
/// [`MAX_STYLE_BYTES`], since styling is not worth refusing a book over. What
/// reading its sheets takes from [`MAX_READ_BYTES`] can still have the book
/// refused, as nothing else bounds that time.
fn document_styles<R: Read + Seek>(
    source: &mut Source<'_, R>,
    document: &str,
    parsed: &roxmltree::Document<'_>,
    sheets: &mut Sheets,
) -> Styles {
    let linked = sheets.linked(source, document, parsed);
    let mut own = Sheet::default();
    let mut left = MAX_STYLE_BYTES;
    for style in outermost(parsed.root(), "style") {
        // Its text was taken with the document's, read and parsed.
        if let Some(rules) = Rules::of(node_text(style), left) {
            left -= rules.kept();
            if source.left.take(rules.bytes()).is_ok() {
                own.lay(&rules);
            }
        }
    }
    Styles::new([linked, Rc::new(own)])
}

/// The stylesheets a book's documents link, each read once, and the sheet the
/// last document's come to. An element is so matched against two sheets
/// however many its document links.
struct Sheets {
    /// What each sheet says, in the order they were first linked, nothing for
    /// one that could not be read or kept.
    rules: Vec<Rules>,
    /// Each sheet's place in `rules` by its path.
    places: HashMap<String, usize>,
    /// How many more bytes of paths and rules may be kept.
    left: usize,
    /// The places of the sheets the last document linked, and the one sheet
    /// they come to, since most of a book's chapters link the same. No other
    /// list's is kept: each can take what all the sheets do, and a book can
    /// link them in any number of lists.
    last: (Vec<usize>, Rc<Sheet>),
}

impl Default for Sheets {
    fn default() -> Self {
        Self {
            rules: Vec::new(),
            places: HashMap::new(),
            left: MAX_STYLE_BYTES,
            last: (Vec::new(), Rc::default()),
        }
    }
}

impl Sheets {
    /// The stylesheets `document` links as one, the later laid over the
    /// earlier. Laying them is taken from what the read may take, since each
    /// document can link another list.
    fn linked<R: Read + Seek>(
        &mut self,
        source: &mut Source<'_, R>,
        document: &str,
        parsed: &roxmltree::Document<'_>,
    ) -> Rc<Sheet> {
        let directory = document.rsplit_once('/').map_or("", |(dir, _)| dir);
        let mut places = Vec::new();
        for link in parsed.descendants().filter(|n| is_named(n, "link")) {
            let stylesheet = link.attribute("rel").is_some_and(|rel| {
                rel.split_whitespace()
                    .any(|r| r.eq_ignore_ascii_case("stylesheet"))
            });
            if let Some(path) = link
                .attribute("href")
                .filter(|_| stylesheet)
                .and_then(|href| source.left.resolve(directory, href).ok())
                && let Some(place) = self.place(source, path)
                && !self.rules[place].is_empty()
            {
                places.push(place);
            }
        }
        if places != self.last.0 {
            // Let go first, so that no two lists' are held at once.
            self.last = (Vec::new(), Rc::default());
            let mut sheet = Sheet::default();
            for &place in &places {
                let rules = &self.rules[place];
                if source.left.take(rules.bytes()).is_err() {
                    break;
                }
                sheet.lay(rules);
            }
            self.last = (places, Rc::new(sheet));
        }
        Rc::clone(&self.last.1)
    }

    /// Where the sheet at `path` stands in `rules`, read if it was not yet;
    /// `None` once there is no room to keep its path.
    fn place<R: Read + Seek>(&mut self, source: &mut Source<'_, R>, path: String) -> Option<usize> {
        if let Some(&place) = self.places.get(&path) {
            return Some(place);
        }
        self.left = self.left.checked_sub(size_of::<String>() + path.len())?;
        let rules = source
            .stylesheet(&path)
            .and_then(|css| Rules::of(css, self.left))
            .unwrap_or_default();
        self.left -= rules.kept();
        let place = self.rules.len();
        self.rules.push(rules);
        self.places.insert(path, place);
        Some(place)
    }
}

/// The most an entry may inflate to and be read as text, here
/// ([`Source::text`]) and by `format::zip_flavour`, and the most one file may
/// take to parse ([`cost::of`]). Reading a document takes some seven times its
/// text, so this bounds the memory a small archive can ask for. It stands far
/// out from what books hold (`docs/notes.md`, "The EPUB reader's limits against
/// real books"), since a refusal costs the whole book. A page's read has no
/// limit, and `pages::MAX_ENTRY_CAPACITY_HINT` says what sizes it instead.
pub(crate) const MAX_TEXT_BYTES: u64 = 32 << 20;

/// The most nodes one file may parse to: its elements, comments and runs of
/// text. And the most attributes and references to entities it may hold. The
/// parser takes some seventy bytes for each, where `<a/>` is four. A book set
/// word by word, each in a `span` of its own for a reader to follow, holds
/// three nodes a word.
const MAX_NODES: u32 = 1_000_000;

/// The most one read of a book may take in all, in bytes: what its entries
/// inflate to, what they cost to parse, each time they are read, and the work a
/// document asks for that its own size does not bound: the paths it names
/// ([`Allowance::resolve`]) and the stylesheets laid for it ([`Rules::bytes`]).
/// No other limit bounds how long a read lasts.
const MAX_READ_BYTES: u64 = 256 << 20;

/// What opening an entry takes from [`MAX_READ_BYTES`] beside its text: about
/// the bytes that could be read in the time.
const ENTRY_BYTES: u64 = 16 << 10;

/// The most that may be kept of the stylesheets a book's documents link, their
/// rules ([`Rules::kept`]) and their paths, and the most of the rules in one
/// document's `<style>` elements. A rule laid for a document to answer to takes
/// many times as much ([`Sheet`]). What else a sheet holds, a font written
/// into it say, is let go once it is read, and only the limits on any text hold
/// there: [`MAX_TEXT_BYTES`] and [`MAX_READ_BYTES`].
const MAX_STYLE_BYTES: usize = 4 << 20;

/// The most a book's blocks, marks, links and ids may take together
/// ([`Room`]). Its files' own limits do not bound them: a spine may name one
/// document any number of times, and a mark open around a run of paragraphs is
/// kept again for each.
const MAX_BOOK_BYTES: usize = 192 << 20;

/// How many more bytes one read of a book may take ([`MAX_READ_BYTES`]), held
/// by all that takes from them. `None` once more was asked for than was left:
/// nothing further is read, whatever became of what asked.
#[derive(Clone, Default, Debug)]
struct Allowance(Rc<Cell<Option<u64>>>);

impl Allowance {
    fn of(bytes: u64) -> Self {
        Self(Rc::new(Cell::new(Some(bytes))))
    }

    fn take(&self, bytes: u64) -> Result<(), String> {
        let left = self.0.get().and_then(|left| left.checked_sub(bytes));
        self.0.set(left);
        match left {
            Some(_) => Ok(()),
            None => Err(format!(
                "the book takes more than {MAX_READ_BYTES} bytes to read"
            )),
        }
    }

    /// [`resolve`], its bytes taken: `base` can be a thousand times as long as
    /// the element that names `href`, and is gone through for each.
    fn resolve(&self, base: &str, href: &str) -> Result<String, String> {
        let bytes = (base.len() + href.len()).min(MAX_PATH_BYTES);
        self.take(u64::try_from(bytes).unwrap_or(u64::MAX))?;
        resolve(base, href)
    }
}

/// An EPUB's archive in one read of the book, and how much more that read may
/// take. A file's own limits do not bound it: a spine may name one document
/// any number of times, and a package one page as its cover.
struct Source<'a, R> {
    archive: &'a mut zip::ZipArchive<R>,
    left: Allowance,
}

impl<'a, R: Read + Seek> Source<'a, R> {
    fn new(archive: &'a mut zip::ZipArchive<R>) -> Self {
        Self {
            archive,
            left: Allowance::of(MAX_READ_BYTES),
        }
    }

    /// The text of the entry `name`, refused where it holds more than `limit`
    /// bytes: a zip entry declares its own size, which nothing holds it to, and
    /// a few kilobytes of archive inflate to gigabytes, read at every scan that
    /// meets the file. One byte past the limit is asked for, to tell an entry
    /// that ends there from one that goes on.
    fn text(&mut self, name: &str, limit: u64) -> Result<String, String> {
        let named = |e: String| format!("{name}: {e}");
        self.left.take(ENTRY_BYTES).map_err(named)?;
        let entry = self
            .archive
            .by_name(name)
            .map_err(|e| named(e.to_string()))?;
        let mut text = String::new();
        let mut bounded = entry.take(limit.saturating_add(1));
        let read = bounded.read_to_string(&mut text);
        let unread = bounded.limit();
        drop(bounded);
        // Taken whatever the read gave: a file refused is inflated all the same.
        self.left
            .take(limit.saturating_add(1) - unread)
            .map_err(named)?;
        // Before the read's own error: the limit may fall inside a character,
        // which reads as text that is not UTF-8.
        if unread == 0 {
            return Err(named(format!("more than {limit} bytes of text")));
        }
        read.map_err(|e| named(e.to_string()))?;
        Ok(text)
    }

    /// The text of the stylesheet at `path`, if it can be read. Taken twice, as
    /// a document's is, once to read it and once to parse it.
    fn stylesheet(&mut self, path: &str) -> Option<String> {
        let css = self.text(path, MAX_TEXT_BYTES).ok()?;
        let bytes = u64::try_from(css.len()).unwrap_or(u64::MAX);
        self.left.take(bytes).ok()?;
        Some(css)
    }

    /// `text`, the entry `name`'s, parsed. This is the one way XML is parsed,
    /// so a file that would take too much to parse, or is nested past
    /// [`MAX_DEPTH`], is refused here, and no walk of one needs a bound of its
    /// own.
    fn parse<'t>(&mut self, name: &str, text: &'t str) -> Result<roxmltree::Document<'t>, String> {
        cost::of(text)
            .and_then(|cost| self.left.take(cost))
            .and_then(|()| parse_xml(text))
            .map_err(|e| format!("{name}: {e}"))
    }
}

/// How many elements deep a document may nest, its root element the first,
/// before it is refused. Each walk of a parsed document ([`Walk`],
/// [`first_raster_in`], [`walk_spine0_lone`]) calls itself once a level, and
/// one that overruns its thread's stack ends the process on a signal nothing
/// catches, at every scan that meets the file. 512 is far past what books nest,
/// tags a conversion left unclosed among them, and is walked on a spawned
/// thread's stack even unoptimised (`docs/notes.md`, "The EPUB reader's limits
/// against real books").
const MAX_DEPTH: usize = 512;

/// XHTML documents routinely carry a `<!DOCTYPE>`, which `roxmltree` refuses
/// unless told otherwise. The DTD itself is never fetched. Through
/// [`Source::parse`] alone, which counts first what this would take.
fn parse_xml(text: &str) -> Result<roxmltree::Document<'_>, String> {
    let options = roxmltree::ParsingOptions {
        allow_dtd: true,
        // The parser counts the document itself among its nodes.
        nodes_limit: MAX_NODES + 1,
        ..roxmltree::ParsingOptions::default()
    };
    let doc = roxmltree::Document::parse_with_options(text, options).map_err(|e| match e {
        roxmltree::Error::NodesLimitReached => {
            format!("more than {MAX_NODES} elements, comments and runs of text")
        }
        e => e.to_string(),
    })?;
    within_depth(&doc)?;
    Ok(doc)
}

/// Refuse `doc` if it nests an element more than [`MAX_DEPTH`] deep. Read in
/// one pass and without recursion, being what stands between a deep document
/// and the walks that recurse.
fn within_depth(doc: &roxmltree::Document<'_>) -> Result<(), String> {
    let mut node = doc.root();
    // How many nodes `node` sits inside. Only the document's root node and
    // elements hold others, so an element's count is its depth among
    // elements, the root element's being 1.
    let mut depth = 0_usize;
    loop {
        if node.is_element() && depth > MAX_DEPTH {
            return Err(format!("an element is nested more than {MAX_DEPTH} deep"));
        }
        if let Some(child) = node.first_child() {
            node = child;
            depth += 1;
            continue;
        }
        // The next node in document order: the sibling after `node`, or
        // after the nearest node around it that has one.
        loop {
            if let Some(next) = node.next_sibling() {
                node = next;
                break;
            }
            let Some(parent) = node.parent() else {
                return Ok(());
            };
            node = parent;
            depth -= 1;
        }
    }
}

/// `text` with each XHTML named character reference written as the numeric
/// one it stands for, `&nbsp;` as `&#160;`: the parser declares none of them,
/// since it reads no DTD. A name no XHTML DTD declares is left for the parser
/// to refuse, as it refuses anything else not well-formed.
fn numbered_references(text: &str) -> String {
    use std::fmt::Write as _;
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find('&') {
        out.push_str(&rest[..at]);
        rest = &rest[at..];
        let name_len = rest[1..]
            .find(|c: char| !c.is_ascii_alphanumeric())
            .unwrap_or(rest.len() - 1);
        let name = &rest[1..=name_len];
        let ends = rest[1 + name_len..].starts_with(';');
        match entities::NAMED.binary_search_by(|(known, _)| known.cmp(&name)) {
            Ok(i) if ends => {
                let _ = write!(out, "&#{};", entities::NAMED[i].1);
                rest = &rest[name_len + 2..];
            }
            _ => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out.push_str(rest);
    out
}

fn package_path(container: &roxmltree::Document<'_>) -> Result<String, String> {
    container
        .descendants()
        .find(|n| is_named(n, "rootfile"))
        .and_then(|n| n.attribute("full-path"))
        .map(str::to_string)
        .ok_or_else(|| "META-INF/container.xml: no rootfile names a package".to_string())
}

struct ManifestItem {
    id: String,
    /// The path inside the archive its href leads to, if to one.
    path: Option<String>,
    media_type: String,
    properties: String,
}

/// A `<meta name="cover">`.
struct MetaCover {
    content: String,
    /// The first item in the manifest whose href is `content` as written, else
    /// the first whose href is but for its case: where two items lead to one
    /// file, the one meant.
    by_href: Option<usize>,
}

struct GuideReference {
    ref_type: String,
    href: String,
}

struct Package {
    base: String,
    title: Option<String>,
    author: Option<String>,
    language: Option<String>,
    page_progression_direction: Option<PageProgressionDirection>,
    /// Each readable spine document's path inside the archive, in spine order.
    /// Shared, since a spine may name one item any number of times.
    spine: Vec<Rc<str>>,
    manifest: Vec<ManifestItem>,
    meta_covers: Vec<MetaCover>,
    guide_references: Vec<GuideReference>,
}

impl Package {
    fn read(doc: &roxmltree::Document<'_>, package_path: &str) -> Result<Self, String> {
        let base = match package_path.rfind('/') {
            Some(slash) => &package_path[..slash],
            None => "",
        };

        let mut manifest = Vec::new();
        let mut by_id = HashMap::new();
        let mut path_bytes = 0;
        for item in doc.descendants().filter(|n| is_named(n, "item")) {
            let Some(href) = item.attribute("href") else {
                continue;
            };
            let id = item.attribute("id").unwrap_or("");
            // Each item's path repeats the package's directory.
            path_bytes += u64::try_from(base.len() + href.len()).unwrap_or(u64::MAX);
            if path_bytes > MAX_TEXT_BYTES {
                return Err(format!(
                    "{package_path}: more than {MAX_TEXT_BYTES} bytes of paths in the manifest"
                ));
            }
            let index = manifest.len();
            manifest.push(ManifestItem {
                id: id.to_string(),
                path: resolve(base, href.trim()).ok(),
                media_type: item.attribute("media-type").unwrap_or("").to_string(),
                properties: item.attribute("properties").unwrap_or("").to_string(),
            });
            if !id.is_empty() {
                by_id.insert(id, (index, href));
            }
        }

        let mut spine = Vec::new();
        let mut paths: HashMap<&str, Rc<str>> = HashMap::new();
        for itemref in doc.descendants().filter(|n| is_named(n, "itemref")) {
            let idref = itemref
                .attribute("idref")
                .ok_or_else(|| format!("{package_path}: a spine itemref has no idref"))?;
            let &(index, href) = by_id.get(idref).ok_or_else(|| {
                format!("{package_path}: the spine names `{idref}`, which the manifest lacks")
            })?;
            if DOCUMENT_TYPES.contains(&manifest[index].media_type.as_str()) {
                let path = match paths.entry(idref) {
                    Entry::Occupied(path) => Rc::clone(path.get()),
                    Entry::Vacant(place) => {
                        let path =
                            resolve(base, href).map_err(|e| format!("{package_path}: {e}"))?;
                        Rc::clone(place.insert(path.into()))
                    }
                };
                spine.push(path);
            }
        }

        let page_progression_direction = doc
            .descendants()
            .find(|n| is_named(n, "spine"))
            .and_then(|n| n.attribute("page-progression-direction"))
            .and_then(|value| {
                let value = value.trim();
                if value.eq_ignore_ascii_case("ltr") {
                    Some(PageProgressionDirection::Ltr)
                } else if value.eq_ignore_ascii_case("rtl") {
                    Some(PageProgressionDirection::Rtl)
                } else {
                    None
                }
            });

        let metadata_root = doc
            .descendants()
            .find(|n| is_named(n, "metadata"))
            .unwrap_or_else(|| doc.root());
        let first = |name: &str| {
            doc.descendants()
                .find(|n| is_named(n, name))
                .and_then(|n| n.text())
                .map(|text| text.trim().to_string())
                .filter(|text| !text.is_empty())
        };
        let contents: Vec<&str> = metadata_root
            .descendants()
            .filter(|n| is_named(n, "meta"))
            .filter_map(|meta| {
                let name = meta.attribute("name")?;
                if !name.trim().eq_ignore_ascii_case("cover") {
                    return None;
                }
                let content = meta.attribute("content")?.trim();
                (!content.is_empty()).then_some(content)
            })
            .collect();
        let hrefs = doc
            .descendants()
            .filter(|n| is_named(n, "item"))
            .filter_map(|n| n.attribute("href"));
        let meta_covers = contents
            .iter()
            .zip(first_written(&contents, hrefs))
            .map(|(content, by_href)| MetaCover {
                content: (*content).to_string(),
                by_href,
            })
            .collect();

        let guide_references = doc
            .descendants()
            .find(|n| is_named(n, "guide"))
            .into_iter()
            .flat_map(|g| g.descendants())
            .filter(|n| is_named(n, "reference"))
            .filter_map(|n| {
                let ref_type = n.attribute("type")?.trim();
                let href = n.attribute("href")?.trim();
                (!href.is_empty()).then(|| GuideReference {
                    ref_type: ref_type.to_string(),
                    href: href.to_string(),
                })
            })
            .collect();

        Ok(Self {
            base: base.to_string(),
            title: first("title"),
            author: parse_author(metadata_root),
            language: first("language"),
            page_progression_direction,
            spine,
            manifest,
            meta_covers,
            guide_references,
        })
    }
}

/// For each of `contents`, the place of the first of `hrefs` that is written so,
/// else of the first that is but for its case. Each href is looked up once,
/// however many `contents` there are.
fn first_written<'a>(
    contents: &[&str],
    hrefs: impl Iterator<Item = &'a str>,
) -> Vec<Option<usize>> {
    if contents.is_empty() {
        return Vec::new();
    }
    let mut exact: HashMap<&str, Option<usize>> =
        contents.iter().map(|content| (*content, None)).collect();
    let mut folded: HashMap<String, Option<usize>> = contents
        .iter()
        .map(|content| (content.to_ascii_lowercase(), None))
        .collect();
    for (at, href) in hrefs.enumerate() {
        let href = href.trim();
        if let Some(first) = exact.get_mut(href) {
            first.get_or_insert(at);
        }
        if let Some(first) = folded.get_mut(&href.to_ascii_lowercase()) {
            first.get_or_insert(at);
        }
    }
    contents
        .iter()
        .map(|content| exact[content].or(folded[&content.to_ascii_lowercase()]))
        .collect()
}

fn node_text(node: roxmltree::Node<'_, '_>) -> String {
    node.descendants()
        .filter(roxmltree::Node::is_text)
        .filter_map(|n| n.text())
        .collect()
}

fn collapse_whitespace(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for word in text.split_whitespace() {
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

/// The elements called `name` in `node`, but for those inside another of that
/// name: each is read with all the text it holds, and one text inside hundreds
/// of them would be read as often.
fn outermost<'a, 'input>(
    node: roxmltree::Node<'a, 'input>,
    name: &'static str,
) -> impl Iterator<Item = roxmltree::Node<'a, 'input>> {
    // A node's descendants are numbered on from it, so this is the number after
    // those of the last one found.
    let mut past = 0;
    node.descendants().filter(move |n| {
        let at = n.id().get_usize();
        let found = at >= past && is_named(n, name);
        if found {
            past = at + n.descendants().len();
        }
        found
    })
}

fn parse_author(metadata: roxmltree::Node<'_, '_>) -> Option<String> {
    let mut aut_ids = HashSet::new();
    for meta in outermost(metadata, "meta") {
        let Some(refines) = meta.attribute("refines") else {
            continue;
        };
        let Some(property) = meta.attribute("property") else {
            continue;
        };
        if property.trim().eq_ignore_ascii_case("role")
            && let Some(id) = refines.trim().strip_prefix('#')
            && node_text(meta).trim().eq_ignore_ascii_case("aut")
        {
            aut_ids.insert(id);
        }
    }
    let mut first_creator = None;
    for creator in outermost(metadata, "creator") {
        let name = collapse_whitespace(&node_text(creator));
        if name.is_empty() {
            continue;
        }
        let is_aut = creator
            .attributes()
            .any(|a| a.name() == "role" && a.value().trim().eq_ignore_ascii_case("aut"))
            || creator
                .attribute("id")
                .is_some_and(|id| aut_ids.contains(id));
        if is_aut {
            return Some(name);
        }
        if first_creator.is_none() {
            first_creator = Some(name);
        }
    }
    first_creator
}

/// Central-directory lookup for archive file entries, supporting exact matches
/// with an unambiguous ASCII case-insensitive fallback (O329).
struct ArchiveEntries {
    exact: HashSet<String>,
    folded: HashMap<String, Option<String>>,
}

impl ArchiveEntries {
    fn scan<R: Read + Seek>(archive: &zip::ZipArchive<R>) -> Self {
        let mut exact = HashSet::new();
        let mut folded: HashMap<String, Option<String>> = HashMap::new();
        for i in 0..archive.len() {
            let Ok(entry) = archive.by_index_data(i) else {
                continue;
            };
            if !entry.is_file() {
                continue;
            }
            let Ok(name) = entry.name() else {
                continue;
            };
            let name = name.into_owned();
            if exact.insert(name.clone()) {
                folded
                    .entry(name.to_ascii_lowercase())
                    .and_modify(|existing| *existing = None)
                    .or_insert_with(|| Some(name));
            }
        }
        Self { exact, folded }
    }

    fn resolve(&self, path: &str) -> Option<String> {
        if self.exact.contains(path) {
            return Some(path.to_string());
        }
        self.folded
            .get(&path.to_ascii_lowercase())
            .and_then(Clone::clone)
    }
}

/// A package's manifest by each name a cover may be given under, the first
/// item's where several share one: a package may name as many covers as it
/// lists items.
struct ManifestIndex<'p> {
    /// The package's directory.
    base: &'p str,
    items: &'p [ManifestItem],
    ids: HashMap<&'p str, &'p ManifestItem>,
    paths: HashMap<&'p str, &'p ManifestItem>,
    /// By path in ASCII lowercase.
    folded: HashMap<String, &'p ManifestItem>,
}

impl<'p> ManifestIndex<'p> {
    fn of(pkg: &'p Package) -> Self {
        let mut index = Self {
            base: &pkg.base,
            items: &pkg.manifest,
            ids: HashMap::new(),
            paths: HashMap::new(),
            folded: HashMap::new(),
        };
        for item in &pkg.manifest {
            index.ids.entry(&item.id).or_insert(item);
            if let Some(path) = &item.path {
                index.paths.entry(path).or_insert(item);
                index
                    .folded
                    .entry(path.to_ascii_lowercase())
                    .or_insert(item);
            }
        }
        index
    }

    /// The item whose file is at `path`, in any case if none is in this one.
    fn at(&self, path: &str) -> Option<&'p ManifestItem> {
        self.paths
            .get(path)
            .or_else(|| self.folded.get(&path.to_ascii_lowercase()))
            .copied()
    }

    /// The item `cover` means by its content: an id, or in some books an href.
    fn named(&self, cover: &MetaCover, left: &Allowance) -> Option<&'p ManifestItem> {
        self.ids
            .get(cover.content.as_str())
            .copied()
            .or_else(|| self.items.get(cover.by_href?))
            .or_else(|| self.at(&left.resolve(self.base, &cover.content).ok()?))
    }
}

fn resolve_cover_entry<R: Read + Seek>(
    pkg: &Package,
    source: &mut Source<'_, R>,
) -> Option<String> {
    let entries = ArchiveEntries::scan(source.archive);
    let manifest = ManifestIndex::of(pkg);

    for item in &pkg.manifest {
        if item
            .properties
            .split_whitespace()
            .any(|p| p == "cover-image")
            && let Some(entry) = resolve_manifest_raster(item, &entries)
        {
            return Some(entry);
        }
    }

    for cover in &pkg.meta_covers {
        if let Some(item) = manifest.named(cover, &source.left)
            && let Some(path) = &item.path
            && let Some(entry) =
                resolve_cover_target(&manifest, path, &item.media_type, &entries, source)
        {
            return Some(entry);
        }
    }

    for reference in &pkg.guide_references {
        if reference.ref_type.eq_ignore_ascii_case("cover")
            && let Some(entry) = resolve_guide_cover(&manifest, &reference.href, &entries, source)
        {
            return Some(entry);
        }
    }

    if let Some(first_doc) = pkg.spine.first()
        && let Some(entry) = resolve_spine0_lone_image(&manifest, first_doc, &entries, source)
    {
        return Some(entry);
    }

    None
}

fn has_svg_extension(path: &str) -> bool {
    Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("svg"))
}

fn is_svg_media_type(media_type: &str) -> bool {
    media_type.trim().eq_ignore_ascii_case("image/svg+xml")
}

fn is_raster_media_type(media_type: &str) -> bool {
    matches!(
        media_type.trim().to_ascii_lowercase().as_str(),
        "image/jpeg"
            | "image/jpg"
            | "image/png"
            | "image/webp"
            | "image/gif"
            | "image/bmp"
            | "image/x-ms-bmp"
            | "image/avif"
            | "image/tiff"
            | "image/x-tiff"
            | "image/jxl"
    )
}

fn is_document_media_type(media_type: &str) -> bool {
    let mt = media_type.trim();
    DOCUMENT_TYPES.iter().any(|t| mt.eq_ignore_ascii_case(t))
}

fn is_document_path(path: &str) -> bool {
    Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| {
            matches!(
                e.to_ascii_lowercase().as_str(),
                "xhtml" | "html" | "htm" | "xht"
            )
        })
}

fn is_raster_candidate(path: &str, media_type: &str) -> bool {
    if is_svg_media_type(media_type)
        || has_svg_extension(path)
        || is_document_media_type(media_type)
    {
        return false;
    }
    crate::pages::is_page_name(path) || is_raster_media_type(media_type)
}

fn resolve_manifest_raster(item: &ManifestItem, entries: &ArchiveEntries) -> Option<String> {
    let resolved = item.path.as_deref()?;
    is_raster_candidate(resolved, &item.media_type)
        .then(|| entries.resolve(resolved))
        .flatten()
}

fn resolve_cover_target<R: Read + Seek>(
    manifest: &ManifestIndex<'_>,
    resolved: &str,
    media_type: &str,
    entries: &ArchiveEntries,
    source: &mut Source<'_, R>,
) -> Option<String> {
    // A package can name one item's path as its cover any number of times.
    let bytes = u64::try_from(resolved.len()).unwrap_or(u64::MAX);
    source.left.take(bytes).ok()?;
    if is_document_media_type(media_type)
        || (media_type.trim().is_empty() && is_document_path(resolved))
    {
        extract_wrapper_cover(manifest, resolved, entries, source)
    } else {
        is_raster_candidate(resolved, media_type)
            .then(|| entries.resolve(resolved))
            .flatten()
    }
}

fn resolve_guide_cover<R: Read + Seek>(
    manifest: &ManifestIndex<'_>,
    href: &str,
    entries: &ArchiveEntries,
    source: &mut Source<'_, R>,
) -> Option<String> {
    let resolved = source.left.resolve(manifest.base, href.trim()).ok()?;
    let media_type = manifest
        .at(&resolved)
        .map_or("", |item| item.media_type.as_str());
    resolve_cover_target(manifest, &resolved, media_type, entries, source)
}

fn read_matched_xml<R: Read + Seek>(
    source: &mut Source<'_, R>,
    entries: &ArchiveEntries,
    path: &str,
) -> Option<(String, String)> {
    let matched = entries.resolve(path)?;
    let raw_text = source.text(&matched, MAX_TEXT_BYTES).ok()?;
    let doc_dir = matched
        .rsplit_once('/')
        .map_or("", |(dir, _)| dir)
        .to_string();
    Some((doc_dir, numbered_references(&raw_text)))
}

fn resolve_doc_raster(
    raw_src: &str,
    doc_dir: &str,
    manifest: &ManifestIndex<'_>,
    entries: &ArchiveEntries,
    left: &Allowance,
) -> Option<String> {
    let src = raw_src.trim();
    if src.is_empty() || scheme(src).is_some() {
        return None;
    }
    let resolved = left.resolve(doc_dir, src).ok()?;
    let media_type = manifest
        .at(&resolved)
        .map_or("", |item| item.media_type.as_str());
    is_raster_candidate(&resolved, media_type)
        .then(|| entries.resolve(&resolved))
        .flatten()
}

fn extract_wrapper_cover<R: Read + Seek>(
    manifest: &ManifestIndex<'_>,
    doc_path: &str,
    entries: &ArchiveEntries,
    source: &mut Source<'_, R>,
) -> Option<String> {
    let (doc_dir, text) = read_matched_xml(source, entries, doc_path)?;
    let doc = source.parse(doc_path, &text).ok()?;
    let root = doc
        .descendants()
        .find(|n| is_named(n, "body"))
        .unwrap_or_else(|| doc.root());
    first_raster_in(root, &doc_dir, manifest, entries, &source.left)
}

fn first_raster_in(
    node: roxmltree::Node<'_, '_>,
    doc_dir: &str,
    manifest: &ManifestIndex<'_>,
    entries: &ArchiveEntries,
    left: &Allowance,
) -> Option<String> {
    for child in node.children() {
        if !child.is_element() {
            continue;
        }
        let name = child.tag_name().name();
        if matches!(name, "head" | "style" | "script") {
            continue;
        }
        if matches!(name, "img" | "image")
            && let Some(src) = image_src(&child)
            && let Some(resolved) = resolve_doc_raster(src, doc_dir, manifest, entries, left)
        {
            return Some(resolved);
        }
        if let Some(found) = first_raster_in(child, doc_dir, manifest, entries, left) {
            return Some(found);
        }
    }
    None
}

fn resolve_spine0_lone_image<R: Read + Seek>(
    manifest: &ManifestIndex<'_>,
    doc_path: &str,
    entries: &ArchiveEntries,
    source: &mut Source<'_, R>,
) -> Option<String> {
    let (doc_dir, text) = read_matched_xml(source, entries, doc_path)?;
    let doc = source.parse(doc_path, &text).ok()?;
    let body = doc.descendants().find(|n| is_named(n, "body"))?;
    let mut images = Vec::new();
    let mut has_text = false;
    walk_spine0_lone(body, false, &mut images, &mut has_text, &|src| {
        resolve_doc_raster(src, &doc_dir, manifest, entries, &source.left)
    });
    if has_text || images.len() != 1 {
        return None;
    }
    images.pop().flatten()
}

/// Separate from `Walk` / `SKIPPED_ELEMENTS` so cover detection ignores SVG
/// `<title>` and `<desc>` without shifting `Book::blocks`.
fn walk_spine0_lone(
    node: roxmltree::Node<'_, '_>,
    in_svg: bool,
    images: &mut Vec<Option<String>>,
    has_text: &mut bool,
    resolve_img: &impl Fn(&str) -> Option<String>,
) {
    if *has_text || images.len() > 1 {
        return;
    }
    for child in node.children() {
        if child.is_text() {
            if child.text().is_some_and(|t| !t.trim().is_empty()) {
                *has_text = true;
                return;
            }
        } else if child.is_element() {
            let name = child.tag_name().name();
            if matches!(name, "head" | "title" | "style" | "script")
                || (in_svg && matches!(name, "title" | "desc"))
            {
                continue;
            }
            if matches!(name, "img" | "image") {
                images.push(image_src(&child).and_then(resolve_img));
                if images.len() > 1 {
                    return;
                }
            }
            walk_spine0_lone(
                child,
                in_svg || name == "svg",
                images,
                has_text,
                resolve_img,
            );
            if *has_text || images.len() > 1 {
                return;
            }
        }
    }
}

fn image_src<'a>(element: &roxmltree::Node<'a, '_>) -> Option<&'a str> {
    if is_named(element, "img") {
        element.attribute("src")
    } else {
        // SVG 2's `href`, else SVG 1.1's `xlink:href`.
        element.attribute("href").or_else(|| {
            element
                .attributes()
                .find(|a| a.name() == "href")
                .map(|a| a.value())
        })
    }
}

/// `href` as a path inside the archive: percent-decoded, any fragment dropped,
/// and its `.` and `..` segments resolved against `base`, the package's
/// directory. An href that climbs above the archive's root is refused rather
/// than clamped, since clamping would read some other file, and so is one too
/// long to be a file's ([`MAX_PATH_BYTES`]).
fn resolve(base: &str, href: &str) -> Result<String, String> {
    if base.len() + href.len() > MAX_PATH_BYTES {
        return Err(format!("a path of more than {MAX_PATH_BYTES} bytes"));
    }
    let without_fragment = href.split('#').next().unwrap_or(href);
    let decoded = percent_decode(without_fragment)
        .ok_or_else(|| format!("`{href}` is not valid percent-encoded UTF-8"))?;
    let mut segments: Vec<&str> = base.split('/').filter(|s| !s.is_empty()).collect();
    for segment in decoded.split('/') {
        match segment {
            "" | "." => {}
            ".." => {
                segments
                    .pop()
                    .ok_or_else(|| format!("`{href}` climbs out of the archive"))?;
            }
            other => segments.push(other),
        }
    }
    Ok(segments.join("/"))
}

/// The longest a path inside the archive may be, its directory's among it, as
/// Linux bounds a file's. Each image and link in a document is resolved from
/// the document's directory, which a zip entry's name could make 64 KiB long.
const MAX_PATH_BYTES: usize = 4096;

fn percent_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = bytes.get(i + 1..i + 3)?;
            if !hex.iter().all(u8::is_ascii_hexdigit) {
                return None;
            }
            out.push(u8::from_str_radix(std::str::from_utf8(hex).ok()?, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

/// The longest a paragraph may be and still be read as a verse line that opens
/// on its number: a printed line, which prose that opens on a year is not.
const LINE_LENGTH: usize = 120;

/// `blocks` with the verse line numbers a book prints taken out of the text.
/// No markup says what a line number is (each publisher names its own
/// classes), so it is read from its shape: a paragraph of a number alone
/// numbers the next paragraph, and a paragraph no longer than [`LINE_LENGTH`]
/// opening on a number and a space numbers itself. Either is taken only where
/// the next or the last such number bears it out, the two numbers differing by
/// the lines between them, give or take [`LINE_SLACK`]: line numbers count
/// lines, and an address, a list or a year opening a note counts nothing.
fn numbered(blocks: Vec<Walked>) -> (Vec<(Walked, Option<u32>)>, Vec<usize>) {
    /// A number a paragraph may print for a line: where, its value, which
    /// line it numbers counted in lines, and whether it stands alone.
    struct Candidate {
        at: usize,
        n: u32,
        line: usize,
        alone: bool,
    }
    let mut candidates = Vec::new();
    let mut lines = 0;
    for (at, Walked { kind, text, .. }) in blocks.iter().enumerate() {
        if *kind != BlockKind::Paragraph {
            continue;
        }
        if let Some(n) = number(text) {
            candidates.push(Candidate {
                at,
                n,
                line: lines,
                alone: true,
            });
            continue;
        }
        if let Some(n) = opening_number(text) {
            candidates.push(Candidate {
                at,
                n,
                line: lines,
                alone: false,
            });
        }
        lines += 1;
    }
    let agree = |a: &Candidate, b: &Candidate| {
        let numbers = i64::from(b.n) - i64::from(a.n);
        let (Ok(later), Ok(earlier)) = (i64::try_from(b.line), i64::try_from(a.line)) else {
            return false;
        };
        let between = later - earlier;
        (numbers == 0 && between == 0)
            || (between > 0 && numbers > 0 && (numbers - between).abs() <= LINE_SLACK)
    };
    let mut taken = std::collections::HashMap::new();
    for (i, c) in candidates.iter().enumerate() {
        let before = i.checked_sub(1).map(|j| &candidates[j]);
        let after = candidates.get(i + 1);
        if before.is_some_and(|b| agree(b, c)) || after.is_some_and(|a| agree(c, a)) {
            taken.insert(c.at, c);
        }
    }

    let mut out = Vec::with_capacity(blocks.len());
    let mut went = Vec::with_capacity(blocks.len());
    let mut pending = None;
    for (at, walked) in blocks.into_iter().enumerate() {
        // A number alone, taken out, maps to the next block kept (the line it
        // numbers), so that a link to it still lands.
        went.push(out.len());
        match taken.get(&at) {
            Some(c) if c.alone => pending = Some(c.n),
            Some(c) => {
                pending = None;
                out.push((without_opening_number(walked), Some(c.n)));
            }
            None if walked.kind == BlockKind::Paragraph => out.push((walked, pending.take())),
            None => out.push((walked, None)),
        }
    }
    (out, went)
}

/// `walked` with the number it opens on, and the space after it, cut away.
fn without_opening_number(walked: Walked) -> Walked {
    let cut = walked
        .text
        .find(' ')
        .map_or(walked.text.len(), |space| space + 1);
    let mut marks: Vec<Mark> = walked
        .marks
        .into_iter()
        .filter_map(|mark| {
            let range = mark.range.start.saturating_sub(cut)..mark.range.end.saturating_sub(cut);
            let image = matches!(mark.kind, MarkKind::Image { .. });
            (image || !range.is_empty()).then_some(Mark {
                range,
                kind: mark.kind,
            })
        })
        .collect();
    // Clipping can bring a mark that started inside the number level with
    // one that started after it, and shorter.
    sort_marks(&mut marks);
    Walked {
        kind: walked.kind,
        text: walked.text[cut..].to_string(),
        marks,
    }
}

fn sort_marks(marks: &mut [Mark]) {
    marks.sort_by(|a, b| {
        a.range
            .start
            .cmp(&b.range.start)
            .then(b.range.end.cmp(&a.range.end))
    });
}

/// How far two line numbers may differ from the lines counted between them
/// and still bear each other out: a line some printings split in two.
const LINE_SLACK: i64 = 2;

/// The number a short paragraph opens on, a space after it.
fn opening_number(text: &str) -> Option<u32> {
    if text.chars().count() > LINE_LENGTH {
        return None;
    }
    text.split_once(' ').and_then(|(head, _)| number(head))
}

/// `text` as a line number: one to five digits and nothing else.
fn number(text: &str) -> Option<u32> {
    (1..=5)
        .contains(&text.len())
        .then_some(text)
        .filter(|t| t.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|t| t.parse().ok())
}

/// The document's blocks, in document order: each run of text between block
/// boundaries is a block of the innermost block element holding it. Text a
/// block element holds outside its nested blocks is split around them, as a
/// browser lays it out, so a loose line after a paragraph stays after it.
fn document_blocks(
    doc: &roxmltree::Document<'_>,
    document: &str,
    styles: Styles,
    room: Room,
    left: &Allowance,
) -> Walk {
    let mut walk = Walk {
        styles,
        room,
        left: left.clone(),
        document: document.to_string(),
        directory: document
            .rsplit_once('/')
            .map_or("", |(dir, _)| dir)
            .to_string(),
        ..Walk::default()
    };
    for sup in doc.descendants().filter(|n| is_named(n, "sup")) {
        // Those around an element already held are held.
        for around in sup.ancestors() {
            if !walk.around_sups.insert(around.id()) {
                break;
            }
        }
    }
    if let Some(body) = doc.descendants().find(|n| is_named(n, "body")) {
        let mut around: Vec<_> = body.ancestors().collect();
        let mut stands = Notes::default();
        walk.in_sup = around.iter().any(|n| is_named(n, "sup"));
        while let Some(node) = around.pop() {
            stands = walk.notes.enter(node);
        }
        walk.record_id(body, stands);
        walk.within(body, BlockKind::Paragraph);
        walk.flush(BlockKind::Paragraph);
    }
    walk
}

/// How much more of a book may be kept, in bytes: each block, mark, link and id
/// as it is read, the strings it holds among them.
#[derive(Clone, Copy, Default, Debug)]
struct Room {
    left: usize,
    /// Whether more was asked for than was left. The walk then reads no
    /// further, and the book is refused.
    full: bool,
}

impl Room {
    fn take(&mut self, bytes: usize) {
        self.full |= bytes > self.left;
        self.left = self.left.saturating_sub(bytes);
    }
}

/// A block as the walk reads it, before any verse number is taken out.
#[derive(Debug)]
struct Walked {
    kind: BlockKind,
    text: String,
    marks: Vec<Mark>,
}

#[derive(Default)]
struct Walk {
    out: Vec<Walked>,
    /// The current block's text as the document holds it, uncollapsed.
    text: String,
    /// The current block's closed marks, as ranges of `text`.
    marks: Vec<Mark>,
    /// The marks still open, innermost last, each with where it opened in
    /// `text`.
    open: Vec<(MarkKind, usize)>,
    /// Where the italic now in force opened in `text`, if it is. Italic and
    /// bold are states a tag, a class or a style turns on and off, so they
    /// are kept apart from `open`'s marks, which a tag alone sets.
    italic: Option<usize>,
    /// Where the bold now in force opened in `text`, if it is.
    bold: Option<usize>,
    /// The stylesheets the document being read answers to.
    styles: Styles,
    /// Each `id` the document gives an element, the first where two share
    /// one: the index in `out` of the block it falls in (of the next block
    /// read, if it holds no text), and whether it sits inside a note.
    ids: HashMap<String, (usize, bool)>,
    /// Each link read. Its mark stands in for the target with its index
    /// here, since the target may lie in a document not yet read;
    /// [`join_links`] puts the target in.
    links: Vec<ReadLink>,
    /// Where the element being read stands towards the notes around it.
    notes: Notes,
    /// Whether each group of notes looked into opens on a heading
    /// ([`Self::opens_on_heading`]).
    openings: HashMap<roxmltree::NodeId, bool>,
    /// The elements that hold a `sup`, however deep, and each `sup`.
    around_sups: HashSet<roxmltree::NodeId>,
    /// Whether the element being read is a `sup` or sits inside one.
    in_sup: bool,
    /// The path of the document being read, which each figure keeps.
    document: String,
    /// The directory of the document being read, which its images' paths
    /// are relative to.
    directory: String,
    /// The images read standing between blocks, each `before` the index in
    /// `out` of the block after it.
    figures: Vec<Figure>,
    /// What the book may still keep, this document's share taken as it is
    /// read.
    room: Room,
    /// What the read may still take.
    left: Allowance,
}

impl Walk {
    /// Read `node`'s children, `kind` being the kind of the innermost block
    /// element around them.
    fn within(&mut self, node: roxmltree::Node<'_, '_>, kind: BlockKind) {
        for child in node.children() {
            self.child(child, kind);
        }
    }

    /// Read one child of a block: text joins the block, and an element is read
    /// under the italic and bold its tag, class and style leave in force.
    fn child(&mut self, child: roxmltree::Node<'_, '_>, kind: BlockKind) {
        if self.room.full {
            return;
        }
        if child.is_text() {
            self.text.push_str(child.text().unwrap_or(""));
        } else if child.is_element() {
            let name = child.tag_name().name();
            if SKIPPED_ELEMENTS.contains(&name) {
                return;
            }
            let outside = (self.italic, self.bold, self.notes, self.in_sup);
            self.in_sup |= name == "sup";
            let stands = self.notes.enter(child);
            self.enter_style(child);
            let block = BLOCK_ELEMENTS.contains(&name);
            if !block {
                self.record_id(child, stands);
            }
            match name {
                "ruby" => self.ruby(child, kind),
                _ if block => {
                    self.flush(kind);
                    // After the flush, since the text before it is a block
                    // of its own, and the element's is the next.
                    self.record_id(child, stands);
                    let inner = kind_of(child);
                    self.within(child, inner);
                    self.flush(inner);
                }
                "br" => self.text.push(' '),
                "img" | "image" => self.image(child),
                "a" => match child.attribute("href") {
                    Some(href) => {
                        let mark = MarkKind::Link {
                            to: LinkTarget::Block(self.links.len()),
                            note: false,
                        };
                        self.room.take(size_of::<ReadLink>() + href.len());
                        let from_note = self.noted(child, stands);
                        self.links.push(ReadLink {
                            href: href.to_string(),
                            reference: self.is_note_reference(child),
                            from_note,
                        });
                        self.marked_within(mark, child, kind);
                    }
                    None => self.within(child, kind),
                },
                name => match inline_mark(name) {
                    Some(mark) => self.marked_within(mark, child, kind),
                    None => self.within(child, kind),
                },
            }
            self.turn(MarkKind::Italic, outside.0.is_some());
            self.turn(MarkKind::Bold, outside.1.is_some());
            self.notes = outside.2;
            self.in_sup = outside.3;
        }
    }

    /// Keep `mark` for the current block, with the address its link leads to,
    /// which [`join_links`] copies into each mark of that link. An image is
    /// taken for the figure it may end as. Any other mark over nothing ends as
    /// none ([`Self::flush`]), and each block that a style sets leaves one.
    fn mark(&mut self, mark: Mark) {
        if mark.range.is_empty() && !matches!(mark.kind, MarkKind::Image { .. }) {
            return;
        }
        let address = |to: &LinkTarget| match to {
            LinkTarget::Block(read) => self.links.get(*read).map_or(0, |link| link.href.len()),
            LinkTarget::Url(url) => url.len(),
        };
        let strings = match &mark.kind {
            MarkKind::Italic | MarkKind::Bold | MarkKind::Sup | MarkKind::Sub => 0,
            MarkKind::Ruby { reading } => reading.len(),
            MarkKind::Link { to, .. } => address(to),
            MarkKind::Image { src, alt, link } => {
                let link = link.as_ref().map_or(0, |link| address(&link.to));
                size_of::<Figure>() + self.document.len() + src.len() + alt.len() + link
            }
        };
        self.room.take(size_of::<Mark>() + strings);
        self.marks.push(mark);
    }

    /// Read `element`'s children under `mark`.
    fn marked_within(&mut self, mark: MarkKind, element: roxmltree::Node<'_, '_>, kind: BlockKind) {
        self.open.push((mark, self.text.len()));
        self.within(element, kind);
        if let Some((mark, start)) = self.open.pop() {
            self.mark(Mark {
                range: start..self.text.len(),
                kind: mark,
            });
        }
    }

    /// Record `element`, an `img` or an SVG `image`, where it stands in the
    /// text, as an empty [`MarkKind::Image`] mark, with the innermost link
    /// open around it: whether it is a figure or sits in a line is known only
    /// once its block ends ([`Self::flush`]). An image whose path is not one
    /// inside the archive is left out, since an image is never worth refusing
    /// a book over.
    fn image(&mut self, element: roxmltree::Node<'_, '_>) {
        let Some(src) = image_src(&element)
            .map(str::trim)
            .filter(|src| !src.is_empty() && scheme(src).is_none())
            .and_then(|src| self.left.resolve(&self.directory, src).ok())
        else {
            return;
        };
        let (alt, _) = collapse_mapped(element.attribute("alt").unwrap_or(""));
        let link = self.open.iter().rev().find_map(|(mark, _)| match mark {
            MarkKind::Link { to, note } => Some(ImageLink {
                to: to.clone(),
                note: *note,
            }),
            _ => None,
        });
        let at = self.text.len();
        self.mark(Mark {
            range: at..at,
            kind: MarkKind::Image { src, alt, link },
        });
    }

    /// Whether `element`, which `stands` so, is a note or sits inside one. Asked
    /// only of an element with an id or a link, since a group is looked into
    /// to tell.
    fn noted(&mut self, element: roxmltree::Node<'_, '_>, stands: Notes) -> bool {
        match stands {
            Notes::Outside => false,
            // A group linked to itself lands on its first block: a group's
            // heading, or, where it opens on none, a note set in a `div`.
            Notes::Listed => !self.opens_on_heading(element),
            Notes::Untyped | Notes::Typed => true,
        }
    }

    /// Whether the first thing `group` holds, read down through any groups
    /// inside it, is a heading. Kept for each group gone through, so that one
    /// inside hundreds is gone through once.
    fn opens_on_heading(&mut self, group: roxmltree::Node<'_, '_>) -> bool {
        let mut passed = Vec::new();
        let mut node = group;
        let opens = loop {
            if let Some(&known) = self.openings.get(&node.id()) {
                break known;
            }
            passed.push(node.id());
            let first = node.children().find(|c| {
                c.is_element() || (c.is_text() && c.text().is_some_and(|t| !t.trim().is_empty()))
            });
            match first {
                Some(c) if is_heading(c) => break true,
                Some(c) if c.is_element() && is_note_group(c) => node = c,
                _ => break false,
            }
        };
        self.openings
            .extend(passed.into_iter().map(|id| (id, opens)));
        opens
    }

    /// Record where `element`'s id falls, and whether it is in a note, going by
    /// how it `stands`.
    fn record_id(&mut self, element: roxmltree::Node<'_, '_>, stands: Notes) {
        if let Some(id) = element.attribute("id") {
            let noted = self.noted(element, stands);
            let at = self.out.len();
            self.room
                .take(size_of::<(String, (usize, bool))>() + id.len());
            self.ids.entry(id.to_string()).or_insert((at, noted));
        }
    }

    /// Whether the link `a` is a note reference by its own markup: so typed, or
    /// set as a superscript, the way printed books set a note's number.
    fn is_note_reference(&self, a: roxmltree::Node<'_, '_>) -> bool {
        epub_types(a).any(|t| t == "noteref") || self.in_sup || self.around_sups.contains(&a.id())
    }

    /// Put `element`'s italic and bold in force: what its class or style says,
    /// else what its tag implies, else what it inherits.
    fn enter_style(&mut self, element: roxmltree::Node<'_, '_>) {
        let name = element.tag_name().name();
        let style = self.styles.of(
            name,
            element.attribute("class").unwrap_or(""),
            element.attribute("style"),
        );
        let (tag_italic, tag_bold) = tag_style(name);
        let italic = style.italic.or(tag_italic).unwrap_or(self.italic.is_some());
        let bold = style.bold.or(tag_bold).unwrap_or(self.bold.is_some());
        self.turn(MarkKind::Italic, italic);
        self.turn(MarkKind::Bold, bold);
    }

    /// Set whether `kind`, italic or bold, is on at the end of the text so
    /// far: a mark opens where it turns on and closes where it turns off, so
    /// the same state is never marked twice over the same text.
    fn turn(&mut self, kind: MarkKind, on: bool) {
        let at = self.text.len();
        let slot = if kind == MarkKind::Italic {
            &mut self.italic
        } else {
            &mut self.bold
        };
        match (slot.take(), on) {
            (None, true) => *slot = Some(at),
            (Some(start), true) => *slot = Some(start),
            (Some(start), false) => self.mark(Mark {
                range: start..at,
                kind,
            }),
            (None, false) => {}
        }
    }

    /// Read a `ruby` element: its bases join the text, and each `rt` marks
    /// the base read since the ruby opened or since the previous `rt`, so
    /// `<ruby>漢<rt>かん</rt>字<rt>じ</rt></ruby>` glosses each character on
    /// its own. The `rp` fallback parentheses are never text.
    fn ruby(&mut self, ruby: roxmltree::Node<'_, '_>, kind: BlockKind) {
        let mut base = self.text.len();
        for child in ruby.children() {
            if is_named(&child, "rt") {
                let raw: String = child
                    .descendants()
                    .filter(roxmltree::Node::is_text)
                    .filter_map(|n| n.text())
                    .collect();
                let (reading, _) = collapse_mapped(&raw);
                if !reading.is_empty() && base < self.text.len() {
                    self.mark(Mark {
                        range: base..self.text.len(),
                        kind: MarkKind::Ruby { reading },
                    });
                }
                base = self.text.len();
            } else {
                self.child(child, kind);
            }
        }
    }

    /// End the current block. A mark still open is cut here and opens again
    /// at the start of the next block, so italics set around several
    /// paragraphs mark each of them and no mark crosses a block.
    fn flush(&mut self, kind: BlockKind) {
        if self.text.is_empty() {
            // Every mark open here opened at 0 and covers nothing, so none is
            // cut. Hundreds can be open around a million empty blocks.
            self.figures_alone();
            return;
        }
        let end = self.text.len();
        let mut open = std::mem::take(&mut self.open);
        for (mark, start) in &mut open {
            self.mark(Mark {
                range: *start..end,
                kind: mark.clone(),
            });
            *start = 0;
        }
        self.open = open;
        for kind in [MarkKind::Italic, MarkKind::Bold] {
            let slot = if kind == MarkKind::Italic {
                &mut self.italic
            } else {
                &mut self.bold
            };
            if let Some(start) = slot.as_mut().map(std::mem::take) {
                self.mark(Mark {
                    range: start..end,
                    kind,
                });
            }
        }
        let (text, at) = collapse_mapped(&self.text);
        self.text.clear();
        let at = |offset: usize| at[offset] as usize;
        if text.is_empty() {
            self.figures_alone();
            return;
        }
        let mut marks: Vec<Mark> = std::mem::take(&mut self.marks)
            .into_iter()
            .filter_map(|mark| {
                if let MarkKind::Image { .. } = mark.kind {
                    // On the space between two words it stands before the
                    // second, as a range starting there would.
                    let mut at = at(mark.range.start);
                    if text.as_bytes().get(at) == Some(&b' ') {
                        at += 1;
                    }
                    return Some(Mark {
                        range: at..at,
                        kind: mark.kind,
                    });
                }
                let range = within_words(&text, at(mark.range.start)..at(mark.range.end));
                (!range.is_empty()).then_some(Mark {
                    range,
                    kind: mark.kind,
                })
            })
            .collect();
        sort_marks(&mut marks);
        // A vector is made with room for four, and most blocks have one or
        // none: [`Room`] counts what is held.
        marks.shrink_to_fit();
        // The block, and its place in `Anchors::went`.
        self.room
            .take(size_of::<Block>() + size_of::<usize>() + self.document.len() + text.len());
        self.out.push(Walked { kind, text, marks });
    }

    /// End a block of no text: its images are the figures between its
    /// neighbours, never a block.
    fn figures_alone(&mut self) {
        for mark in std::mem::take(&mut self.marks) {
            if let MarkKind::Image { src, alt, link } = mark.kind {
                self.figures.push(Figure {
                    document: self.document.clone(),
                    before: self.out.len(),
                    src,
                    alt,
                    link,
                    page: false,
                });
            }
        }
    }
}

/// The EPUB structural vocabulary's namespace, which `epub:type` belongs to.
const OPS: &str = "http://www.idpf.org/2007/ops";

/// The `epub:type` values that make an element a note.
const NOTE_TYPES: &[&str] = &["footnote", "endnote", "rearnote", "note"];

/// The `epub:type` values that make an element a list of notes: what sits
/// inside one is a note, but the list itself, the groups it sets its notes
/// in ([`NOTE_GROUPS`]) and their headings are not.
const NOTE_LIST_TYPES: &[&str] = &["footnotes", "endnotes", "rearnotes", "notes"];

/// `node`'s `epub:type` values. One with no namespace counts too, as some
/// books write it that way.
fn epub_types<'a>(node: roxmltree::Node<'a, '_>) -> impl Iterator<Item = &'a str> {
    node.attributes()
        .filter(|a| a.name() == "type" && a.namespace().is_none_or(|ns| ns == OPS))
        .flat_map(|a| a.value().split_whitespace())
}

/// Where an element stands towards the notes around it, followed down from the
/// document's root: found from each element's ancestors, those of a document
/// nested deep would be read again for each.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
enum Notes {
    /// In no note: outside every list of notes, or in a heading of one.
    #[default]
    Outside,
    /// In a list of notes, and in nothing there but the groups it sets them in.
    Listed,
    /// In a note its list alone makes one: the first element there that is no
    /// group and no heading.
    Untyped,
    /// In an element typed as a note.
    Typed,
}

impl Notes {
    /// Go into `element` from where its parent stands, and say where it stands
    /// itself: a list of notes stands as what is around it says, and what it
    /// holds is in it.
    fn enter(&mut self, element: roxmltree::Node<'_, '_>) -> Self {
        let typed = |types: &[&str]| epub_types(element).any(|t| types.contains(&t));
        if *self == Self::Typed || typed(NOTE_TYPES) {
            *self = Self::Typed;
            return Self::Typed;
        }
        // Down from the list: a heading met among the groups is the list's or
        // a group's, where a contents entry or a "see Notes" points, and opened
        // as a note it would show a title instead of notes. The first element
        // that is no group is an untyped note, and a heading inside it is the
        // note's, its links the note's way back.
        if *self == Self::Listed {
            if is_heading(element) {
                *self = Self::Outside;
            } else if !is_note_group(element) {
                *self = Self::Untyped;
            }
        }
        let stands = *self;
        if typed(NOTE_LIST_TYPES) {
            *self = Self::Listed;
        }
        stands
    }
}

/// The elements a notes list groups its notes in, by chapter say, rather than
/// set a note as.
const NOTE_GROUPS: &[&str] = &["div", "section", "nav", "header", "hgroup", "ol", "ul"];

fn is_note_group(node: roxmltree::Node<'_, '_>) -> bool {
    NOTE_GROUPS.contains(&node.tag_name().name())
}

/// The italic and bold a tag implies, before any stylesheet is read.
fn tag_style(name: &str) -> (Option<bool>, Option<bool>) {
    match name {
        "i" | "em" | "cite" => (Some(true), None),
        "b" | "strong" => (None, Some(true)),
        _ => (None, None),
    }
}

/// The mark an inline element sets over its text, if any.
fn inline_mark(name: &str) -> Option<MarkKind> {
    match name {
        "sup" => Some(MarkKind::Sup),
        "sub" => Some(MarkKind::Sub),
        _ => None,
    }
}

/// `range` of collapsed `text` without a space at either end: whitespace
/// inside an element's edges collapses into the space between words, which
/// belongs to neither.
fn within_words(text: &str, range: std::ops::Range<usize>) -> std::ops::Range<usize> {
    let bytes = text.as_bytes();
    let mut range = range;
    if range.start < range.end && bytes[range.start] == b' ' {
        range.start += 1;
    }
    if range.start < range.end && bytes[range.end - 1] == b' ' {
        range.end -= 1;
    }
    range
}

fn kind_of(node: roxmltree::Node<'_, '_>) -> BlockKind {
    if is_heading(node) {
        BlockKind::Heading
    } else {
        BlockKind::Paragraph
    }
}

fn is_heading(node: roxmltree::Node<'_, '_>) -> bool {
    matches!(
        node.tag_name().name(),
        "h1" | "h2" | "h3" | "h4" | "h5" | "h6"
    )
}

/// Unicode whitespace, no-break spaces included, becomes one space, the ends
/// are trimmed and soft hyphens removed. A no-break space is layout, never
/// content to align on.
///
/// The second value maps each byte offset of `text`, and its length, to the
/// collapsed text. A character kept maps to where it now stands; whitespace or
/// a soft hyphen maps to the end of what was kept before it, so that a range
/// ending there ends with that word, and a range starting there starts on the
/// space [`within_words`] steps over.
fn collapse_mapped(text: &str) -> (String, Vec<u32>) {
    let mut out = String::with_capacity(text.len());
    // In 32 bits, far over [`MAX_TEXT_BYTES`]: the map is the most a read holds
    // for each byte of text.
    let mut at = Vec::with_capacity(text.len() + 1);
    let mut gap = false;
    for c in text.chars() {
        if c.is_whitespace() {
            gap = true;
        } else if c != SOFT_HYPHEN {
            if gap && !out.is_empty() {
                out.push(' ');
            }
            gap = false;
        }
        let here = u32::try_from(out.len()).unwrap_or(u32::MAX);
        at.extend(std::iter::repeat_n(here, c.len_utf8()));
        if !c.is_whitespace() && c != SOFT_HYPHEN {
            out.push(c);
        }
    }
    at.push(u32::try_from(out.len()).unwrap_or(u32::MAX));
    // Kept with its book, and `text` may be blank for the most part.
    out.shrink_to_fit();
    (out, at)
}

/// Matched on the local name alone: packages and documents in the wild mix
/// prefixed, default and missing namespaces for the same elements.
fn is_named(node: &roxmltree::Node<'_, '_>, name: &str) -> bool {
    node.is_element() && node.tag_name().name() == name
}

mod cost;
mod entities;
mod styles;

#[cfg(test)]
mod tests;
