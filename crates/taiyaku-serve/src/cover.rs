//! One cover per edition, for the OPDS entries — and, since M5a, one
//! filmstrip tile per page.
//!
//! A cover and a tile share one decoder (`thumbnail_at`) and one cache-publish
//! path (`at_path`); only the cache key and the output size differ.
//!
//! Cached by the member's `sha256` **and** by the parameters the image was
//! generated with — the long edge (`LONG_EDGE` for a cover, `THUMB_LONG_EDGE`
//! for a tile that did not ask for another — `TILE_LONG_EDGES` are the ones
//! it may ask for) and a format version, both folded into the cache path. A tile
//! is additionally keyed by the page's offset within its member, because a
//! member has one cover but many tiles. Every axis is content-addressed: the
//! same archive under two sidecars generates one cover, an archive that is
//! replaced generates a new one without anything having to notice, and
//! raising a long edge for a higher-DPI screen — or changing the output
//! format or resize algorithm — leaves every previously cached file sitting
//! at its old path, never read again, rather than silently served at the
//! wrong size.
//!
//! That guarantee rests on one thing this module does not check: the
//! sidecar's recorded `sha256` being accurate for the member as it sits on
//! disk. Every other route in this crate reads its file fresh on each request
//! and so self-corrects if a member is edited in place; this cache does not —
//! a `sha256` that has gone stale relative to the bytes it names will go on
//! serving the cover generated under the old contents until the cache
//! directory is cleared by hand.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use image::metadata::Orientation;
use sha2::Digest as _;
use taiyaku_read::{MAX_DECODE_ALLOC, exif_orientation};

use crate::limit::{Priority, PriorityPermit, PrioritySemaphore};

/// The long edge of a generated cover, in pixels.
///
/// Large enough for a grid on a tablet, small enough that generating one is
/// not the slow part of opening a feed.
pub(crate) const LONG_EDGE: u32 = 512;

/// The long edge of a filmstrip tile, in pixels — the size every tile was
/// served at until O134, and still the one a request that does not ask for
/// another gets.
///
/// A cover is 512 because it fills a grid cell; a tile sits in a strip along
/// the bottom edge and there are many of them per volume, so it is sized for
/// the strip rather than for a grid. Folded into the cache path exactly as
/// `LONG_EDGE` is, so changing it invalidates by construction.
pub const THUMB_LONG_EDGE: u32 = 160;

/// The long edges a filmstrip tile is offered at, one per screen density —
/// O134.
///
/// A tile is drawn 160 px tall in the strip, and 96 below the 900 px
/// breakpoint (`web/src/styles/reader.css`'s `--strip-tile`), so one, two and
/// three device pixels per CSS pixel want at most 480 — and a phone, whose
/// tile is the shorter one, wants 320 rather than the 480 an `srcSet`'s `3x`
/// descriptor would have fetched.
///
/// **The web holds the same three** (`web/src/tileSize.ts`'s `TILE_LADDER`),
/// the way `COVER_LONG_EDGES` is held on both sides. A rung added there alone
/// is a `w` this server does not recognise, answered with the 160 px tile —
/// soft rather than broken, and so invisible to any test that does not decode
/// what came back.
pub const TILE_LONG_EDGES: [u32; 3] = [THUMB_LONG_EDGE, 320, 480];

/// `TILE_LONG_EDGES` and `COVER_LONG_EDGES` must never share a value.
///
/// `routes.rs::get_thumb` tries `cover_edge` before `tile_edge`, and
/// `cover_edge` matches on page 0 alone but on *any* size in
/// `COVER_LONG_EDGES` — so a `w` that landed in both arrays would take the
/// cover branch on page 0 and never reach `tile_edge`. Page 0 at exactly the
/// size someone added expecting a sharper tile would be served with an `ETag`,
/// as the archive's own bytes and content type (a JPEG XL page 0 as the JPEG
/// made for it) whenever page 0 already fits that size, silently breaking "a
/// tile is always JPEG" for that one page while the rest of the filmstrip kept
/// working, and every other page's `w` still found `tile_edge`. Today the two
/// are disjoint by construction, not by anything that stops them from drifting
/// apart; this makes drifting apart a build failure instead of a bug report.
const _: () = {
    let mut i = 0;
    while i < TILE_LONG_EDGES.len() {
        let mut j = 0;
        while j < COVER_LONG_EDGES.len() {
            assert!(
                TILE_LONG_EDGES[i] != COVER_LONG_EDGES[j],
                "TILE_LONG_EDGES and COVER_LONG_EDGES share a value: get_thumb's cover_edge \
                 branch runs first and would take it on page 0, silently serving a cover instead \
                 of a tile"
            );
            j += 1;
        }
        i += 1;
    }
};

/// Bumped whenever a change to the output format or the resize algorithm
/// would make an already-cached file the wrong output for the same input.
/// `LONG_EDGE` is folded into the cache path separately, since it is the
/// parameter most likely to move on its own (a higher-DPI target screen);
/// this covers everything else about how a cover is produced.
const FORMAT_VERSION: u32 = 3;

fn has_ascii_extension(member_path: &str, suffix: &str) -> bool {
    member_path
        .len()
        .checked_sub(suffix.len())
        .and_then(|start| member_path.get(start..))
        .is_some_and(|end| end.eq_ignore_ascii_case(suffix))
}

const RENDERED_FORMATS: [(&str, &str); 2] = [(".pdf", "pdf"), (".epub", "epub-reflow")];

fn tag_for_signature(signature: &str) -> String {
    let digest = sha2::Sha256::digest(signature.as_bytes());
    format!(
        "x{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3]
    )
}

fn active_render_tags() -> &'static [(&'static str, String)] {
    static TAGS: LazyLock<Vec<(&'static str, String)>> = LazyLock::new(|| {
        RENDERED_FORMATS
            .iter()
            .filter_map(|&(ext, format)| {
                taiyaku_read::reader_signature(format)
                    .map(|signature| (ext, tag_for_signature(&signature)))
            })
            .collect()
    });
    &TAGS
}

/// Active extension-to-render-tag map sent on `GET /api/me`, shared with
/// [`render_tag`] so the reader appends the same suffix the server checks.
pub(crate) fn render_tags() -> BTreeMap<&'static str, String> {
    active_render_tags()
        .iter()
        .map(|(ext, tag)| (*ext, tag.clone()))
        .collect()
}

/// A member's render tag: `x` + 8 hex digits of `sha256(reader_signature)` for
/// `.pdf` or `.epub` (case-insensitive) when supported; `None` otherwise.
///
/// PDF renders and EPUB covers vary with their reader version, so keys and
/// versions end with this tag to bust caches on reader upgrades. Read from the
/// path so `304` reads no file; misnamed files stay untagged (accepted residual)
/// and remain stale until evicted or cleared.
pub(crate) fn render_tag(member_path: &str) -> Option<String> {
    active_render_tags()
        .iter()
        .find(|(ext, _)| has_ascii_extension(member_path, ext))
        .map(|(_, tag)| tag.clone())
}

/// `render_tag`, with the signature as an argument, for `keyed_path`'s
/// reason: a test can change the signature, and hold one in a build with none.
#[cfg(test)]
fn render_tag_at(member_path: &str, signature: Option<&str>) -> Option<String> {
    let tagged_extension = RENDERED_FORMATS
        .iter()
        .any(|(ext, _)| has_ascii_extension(member_path, ext));
    signature
        .filter(|_| tagged_extension)
        .map(tag_for_signature)
}

/// `key` ended by `tag`, a member's [`render_tag`], where it has one: the one
/// spelling of a tagged name or version, which `cache_sweep`'s `key` reads
/// back.
fn tagged(key: String, tag: Option<&str>) -> String {
    match tag {
        Some(tag) => format!("{key}-{tag}"),
        None => key,
    }
}

/// Where a cover for this member is cached.
///
/// The path itself is the cache invalidation: changing `LONG_EDGE` or bumping
/// `FORMAT_VERSION` changes every path this produces, so a file cached under
/// the old parameters is simply never looked up again rather than served as a
/// stale size or format. `tag` is the member's [`render_tag`], for the same
/// reason.
pub fn cache_path(dir: &Path, sha256: &str, tag: Option<&str>) -> PathBuf {
    cache_path_at(dir, sha256, LONG_EDGE, tag)
}

/// Where a cover for `sha256` at `long_edge` is cached.
pub(crate) fn cache_path_at(
    dir: &Path,
    sha256: &str,
    long_edge: u32,
    tag: Option<&str>,
) -> PathBuf {
    keyed_path(dir, sha256, long_edge, FORMAT_VERSION, tag)
}

/// Where a filmstrip tile for one page of one member is cached, at
/// `long_edge`.
///
/// Keyed on the member's `sha256` *and the page's offset within it*, because
/// a member has one cover and many tiles. The offset rather than the
/// edition-flat index, so a tile survives the edition gaining a member ahead
/// of this one. The long edge is an argument rather than the constant: one
/// page has a file per size a screen has asked for (O134).
pub fn thumb_cache_path(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    tag: Option<&str>,
) -> PathBuf {
    thumb_keyed_path(dir, sha256, offset, long_edge, FORMAT_VERSION, tag)
}

/// `thumb_cache_path`, with the generation parameters as arguments, for
/// `keyed_path`'s reason: a test can vary each one alone without a second copy
/// of `THUMB_LONG_EDGE` or `FORMAT_VERSION`.
fn thumb_keyed_path(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    format_version: u32,
    tag: Option<&str>,
) -> PathBuf {
    dir.join(format!(
        "{}.jpg",
        tile_key_at(sha256, offset, long_edge, format_version, tag)
    ))
}

/// The name of one filmstrip tile: the member, the page's offset within it,
/// the long edge, `FORMAT_VERSION` and the member's [`render_tag`]. Both the
/// tile's cache file name and, quoted, its `ETag` (`routes::get_thumb`), for
/// `page_key`'s reason (O106): a parameter added here reaches both, so a bump
/// that regenerates every tile also changes every tag a client holds.
pub(crate) fn tile_key(sha256: &str, offset: u32, long_edge: u32, tag: Option<&str>) -> String {
    tile_key_at(sha256, offset, long_edge, FORMAT_VERSION, tag)
}

/// `tile_key`, with the format version as an argument, for `keyed_path`'s
/// reason.
fn tile_key_at(
    sha256: &str,
    offset: u32,
    long_edge: u32,
    format_version: u32,
    tag: Option<&str>,
) -> String {
    tagged(
        format!("{sha256}-p{offset}-{long_edge}v{format_version}"),
        tag,
    )
}

/// `cache_path`'s logic, taking the generation parameters as arguments rather
/// than reading the module constants directly, so a test can hold `sha256`
/// fixed and vary only the parameters without needing a second copy of
/// `LONG_EDGE` to change.
fn keyed_path(
    dir: &Path,
    sha256: &str,
    long_edge: u32,
    format_version: u32,
    tag: Option<&str>,
) -> PathBuf {
    dir.join(format!(
        "{}.jpg",
        cover_key_at(sha256, long_edge, format_version, tag)
    ))
}

fn cover_key_at(sha256: &str, long_edge: u32, format_version: u32, tag: Option<&str>) -> String {
    tagged(format!("{sha256}-{long_edge}v{format_version}"), tag)
}

/// Where a **reading-sized** page is cached — one per member, offset and long
/// edge.
///
/// Distinct from `thumb_cache_path` by the `r` in the name rather than by the
/// size alone: a tile and a reading page could in principle be asked for at the
/// same long edge, and two different outputs sharing one path is the one
/// failure a content-addressed cache must not have. A tile is cropped to a
/// strip's proportions in the reader; this is the whole page.
pub fn page_cache_path(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    tag: Option<&str>,
) -> PathBuf {
    dir.join(format!("{}.jpg", page_key(sha256, offset, long_edge, tag)))
}

/// The name of one reading-sized rendering of a page: the member, the page's
/// offset within it, the long edge, the format version and [`render_tag`].
///
/// **It is both the cache file's name and the page's `ETag`** (see
/// `routes::page_etag`), and O106 is why there is one function for both.
/// A tag that lacked a parameter the file name has would stay unchanged when
/// that parameter's bump regenerated every cached page, so a browser holding
/// an old rendering would be answered `304` once its copy went stale, and keep
/// it. A parameter added here reaches both. One that is not the long edge
/// belongs in `cover_version` too, or a cover's versioned address goes on
/// being kept for good over bytes it no longer names.
pub(crate) fn page_key(sha256: &str, offset: u32, long_edge: u32, tag: Option<&str>) -> String {
    page_key_at(sha256, offset, long_edge, PAGE_FORMAT_VERSION, tag)
}

/// `page_key`, with the format version as an argument, for `keyed_path`'s
/// reason: a test can vary the version without a second copy of the constant.
fn page_key_at(
    sha256: &str,
    offset: u32,
    long_edge: u32,
    format_version: u32,
    tag: Option<&str>,
) -> String {
    tagged(
        format!("{sha256}-p{offset}-r{long_edge}v{format_version}"),
        tag,
    )
}

/// The name of a page at full size: the member, the page's offset within it
/// and the member's [`render_tag`]. Not a cache file's name: a full-size page
/// is read, or for a PDF drawn, for each request (O879). It is the stored
/// variant's `ETag`, and the stem [`jxl_jpeg_key`] names the JPEG made for a
/// JPEG XL page by.
pub(crate) fn full_size_key(sha256: &str, offset: u32, tag: Option<&str>) -> String {
    tagged(format!("{sha256}-p{offset}"), tag)
}

/// What a cover's `ETag` is made of but its long edge: so it changes exactly
/// when the `ETag` of any cover size would. A cover is always the JPEG
/// variant (a JPEG XL page's cover is the JPEG made for it), so the JPEG
/// version is in it too.
///
/// Without the edge because one address per edition carries it and the client
/// adds the size, one per screen density. Its alphabet is free:
/// `cover_address` encodes it into the query string.
pub(crate) fn cover_version(sha256: &str, offset: u32, tag: Option<&str>) -> String {
    cover_version_at(sha256, offset, PAGE_FORMAT_VERSION, JXL_JPEG_VERSION, tag)
}

/// What follows `{sha256}-{offset}-` in `cover_version`: the part of a
/// page's or a cover's version that is this server's rather than the page's.
///
/// `GET /api/me` sends it, so the reader can build a page's `?v=` from the
/// member's `sha256` and the page's offset, which the sidecar already holds,
/// without the sidecar carrying a version per page. Made by the same
/// `version_suffix_at` as `cover_version`, so the two cannot spell it
/// differently and leave every page the reader asks for a `v` the server
/// does not recognise.
pub(crate) fn page_version_suffix() -> String {
    version_suffix_at(PAGE_FORMAT_VERSION, JXL_JPEG_VERSION)
}

/// [`page_version_suffix`] for a filmstrip tile: what follows
/// `{sha256}-{offset}-` in [`tile_version`].
pub(crate) fn tile_version_suffix() -> String {
    version_suffix_at(FORMAT_VERSION, JXL_JPEG_VERSION)
}

/// [`cover_version`] for a filmstrip tile: it holds every part of a tile's
/// `ETag` ([`tile_key`]) but the long edge, so it changes whenever the tag of
/// any size would. `FORMAT_VERSION` rather than `PAGE_FORMAT_VERSION`,
/// because a tile is made by `thumbnail_at`, not as a reading-sized page is.
pub(crate) fn tile_version(sha256: &str, offset: u32, tag: Option<&str>) -> String {
    cover_version_at(sha256, offset, FORMAT_VERSION, JXL_JPEG_VERSION, tag)
}

/// One URL version for a custom cover, named by the default JPEG's cache stem.
/// Clients can append any supported `w` to the same address.
pub(crate) fn custom_cover_version(sha256: &str) -> String {
    cover_key_at(sha256, LONG_EDGE, FORMAT_VERSION, None)
}

/// The `ETag` for a cached custom cover at `long_edge`, matching `cover_at`'s cache stem.
pub(crate) fn custom_cover_etag(sha256: &str, long_edge: u32) -> String {
    format!(
        "\"{}\"",
        cover_key_at(sha256, long_edge, FORMAT_VERSION, None)
    )
}

/// The `?v=` of every image of a book edition whose one member has
/// `sha256`: one per edition rather than per image, because the index is
/// already in the address. The images go out as the book holds them, so the
/// `sha256` names an image's bytes only while the numbering and the sending
/// stay as they are, which `crate::book::BOOK_READ_VERSION` names. The
/// alignment version is left out: no alignment numbers or sends an image, so
/// an aligner-only bump moves no image's address (O781).
pub(crate) fn book_image_version(sha256: &str) -> String {
    book_image_version_at(sha256, crate::book::BOOK_VERSIONS)
}

/// `book_image_version` under `versions`, of which it takes the read
/// version alone, so a test can vary either.
pub(crate) fn book_image_version_at(sha256: &str, versions: crate::book::BookVersions) -> String {
    format!("{sha256}-b{}", versions.read)
}

/// `cover_version`, with the versions as arguments, for `page_key_at`'s
/// reason.
fn cover_version_at(
    sha256: &str,
    offset: u32,
    format_version: u32,
    jxl_jpeg_version: u32,
    tag: Option<&str>,
) -> String {
    tagged(
        format!(
            "{sha256}-{offset}-{}",
            version_suffix_at(format_version, jxl_jpeg_version)
        ),
        tag,
    )
}

/// The one spelling of a version's server-side half, shared by
/// `cover_version_at` and the suffixes `GET /api/me` sends.
fn version_suffix_at(format_version: u32, jxl_jpeg_version: u32) -> String {
    jxl_variant_at(&format_version.to_string(), jxl_jpeg_version)
}

/// `key` as the name of its JPEG variant, the rendering a client that does not
/// take JPEG XL is sent. The one place the suffix is spelled, so the cache
/// file of a JPEG XL page's JPEG, the tags that name it and `cover_version`
/// cannot drift apart (O106).
pub(crate) fn jxl_variant_at(key: &str, jxl_jpeg_version: u32) -> String {
    format!("{key}-j{jxl_jpeg_version}")
}

/// The version of the JPEG made for a JPEG XL page. Bumped when a change to
/// how it is made would make one already made the wrong output: it is in the
/// cache file's name, every JPEG-variant tag and `cover_version`, so a bump
/// renames every such file and changes every tag a client holds.
pub(crate) const JXL_JPEG_VERSION: u32 = 1;

/// Above the quality `encode_jpeg` gives covers and tiles: this JPEG is the
/// whole page a reader looks at, and screentone and thin ink survive 90.
const JXL_JPEG_QUALITY: u8 = 90;

/// The name of the JPEG made for one JPEG XL page: the member, the page's
/// offset within it and `JXL_JPEG_VERSION`. Both the cache file's stem and the
/// page's full-size JPEG-variant tag, for `page_key`'s reason (O106). No
/// [`render_tag`]: a page that is drawn is drawn as a JPEG, never JPEG XL.
pub(crate) fn jxl_jpeg_key(sha256: &str, offset: u32) -> String {
    jxl_variant_at(&full_size_key(sha256, offset, None), JXL_JPEG_VERSION)
}

/// Where the JPEG made for one JPEG XL page is cached.
pub fn jxl_jpeg_cache_path(dir: &Path, sha256: &str, offset: u32) -> PathBuf {
    dir.join(format!("{}.jpg", jxl_jpeg_key(sha256, offset)))
}

/// `FORMAT_VERSION`'s counterpart for reading-sized pages, versioned separately
/// so a change to how a *page* is produced does not throw away every cover and
/// tile in a large library, or the reverse.
const PAGE_FORMAT_VERSION: u32 = 4;

/// The largest long edge this server will resize to.
///
/// A ceiling on what a client can ask for, so a hand-edited or hostile `?w=`
/// cannot have a page drawn at any size it names. How many sizes are cached is
/// bounded on the page route alone, by [`PAGE_LONG_EDGES`]: an administrator's
/// `routes::get_copy_page` caches a page at each `?width=` it is asked for.
/// `web/`'s own ladder tops out well below this; the bound exists for requests
/// that did not come from it.
pub const MAX_FIT_LONG_EDGE: u32 = 4096;

/// The long edges a reading page is resized to: each power of two up to the
/// ceiling, the size halfway to the next, and 2200. [`page_rung`] raises a
/// `?w=` to one, so the page route caches a page at no more sizes than these.
///
/// **Every size a reader asks for is here**: `web/src/pageSize.ts`'s
/// `SIZE_LADDER`, and the 512 and 2200 of the iOS app's
/// `TaiyakuRemotePageProvider`. A size added to either alone is sent the next
/// rung up, and asked about again on every use.
pub const PAGE_LONG_EDGES: [u32; 24] = [
    2, 3, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048,
    2200, 3072, 4096,
];

/// [`page_rung`] takes the first rung that is large enough, so the rungs
/// ascend, and a width clamped to the ceiling has to find one, so they end at
/// it.
const _: () = {
    let mut i = 1;
    while i < PAGE_LONG_EDGES.len() {
        assert!(
            PAGE_LONG_EDGES[i - 1] < PAGE_LONG_EDGES[i],
            "PAGE_LONG_EDGES must ascend"
        );
        i += 1;
    }
    assert!(
        PAGE_LONG_EDGES[PAGE_LONG_EDGES.len() - 1] == MAX_FIT_LONG_EDGE,
        "PAGE_LONG_EDGES must end at MAX_FIT_LONG_EDGE"
    );
};

/// The first of [`PAGE_LONG_EDGES`] no smaller than `edge`, or the ceiling.
pub(crate) fn page_rung(edge: u32) -> u32 {
    PAGE_LONG_EDGES
        .into_iter()
        .find(|rung| *rung >= edge)
        .unwrap_or(MAX_FIT_LONG_EDGE)
}

/// The long edges a library cover is served at — O133: one per screen density,
/// for a tile drawn about 256 CSS px on its long edge at one, two and three
/// device pixels per CSS pixel. The web's `library.ts` offers the same three
/// (`COVER_LONG_EDGES` there), and the tile route's cover branch sizes page 0
/// to these and to nothing else, so a cover is never a way to read a page an
/// account may not stream.
pub const COVER_LONG_EDGES: [u32; 3] = [256, 512, 768];

/// Maximum accepted custom cover upload body size (16 MiB).
pub(crate) const MAX_CUSTOM_COVER_BYTES: usize = 16 * 1024 * 1024;

/// Why a custom cover upload was rejected during validation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum CustomCoverReject {
    Empty,
    UnsupportedMediaType(String),
    InvalidImage(String),
}

pub(crate) fn is_avif(bytes: &[u8]) -> bool {
    let Some(size_bytes) = bytes.get(..4) else {
        return false;
    };
    if bytes.get(4..8) != Some(b"ftyp") {
        return false;
    }
    let box_size = u32::from_be_bytes([size_bytes[0], size_bytes[1], size_bytes[2], size_bytes[3]]);
    let (header_len, box_end) = if box_size == 1 {
        let Some(ext) = bytes.get(8..16) else {
            return false;
        };
        let large_size = u64::from_be_bytes([
            ext[0], ext[1], ext[2], ext[3], ext[4], ext[5], ext[6], ext[7],
        ]);
        if large_size < 20 {
            return false;
        }
        let end = usize::try_from(large_size)
            .unwrap_or(usize::MAX)
            .min(bytes.len());
        (16usize, end)
    } else {
        if box_size != 0 && box_size < 12 {
            return false;
        }
        let end = if box_size == 0 {
            bytes.len()
        } else {
            usize::try_from(box_size)
                .unwrap_or(usize::MAX)
                .min(bytes.len())
        };
        (8usize, end)
    };
    let Some(major) = bytes.get(header_len..header_len + 4) else {
        return false;
    };
    if matches!(major, b"avif" | b"avis") {
        return true;
    }
    if major != b"mif1" {
        return false;
    }
    // Skip the 4-byte major brand and 4-byte minor_version before scanning compatible_brands.
    bytes.get(header_len + 8..box_end).is_some_and(|brands| {
        brands
            .as_chunks::<4>()
            .0
            .iter()
            .any(|b| matches!(b, b"avif" | b"avis"))
    })
}

fn sniffed_image_reader(
    page: &[u8],
) -> Result<image::ImageReader<std::io::Cursor<&[u8]>>, std::io::Error> {
    crate::jxl::register();
    let cursor = std::io::Cursor::new(page);
    if is_avif(page) {
        Ok(image::ImageReader::with_format(
            cursor,
            image::ImageFormat::Avif,
        ))
    } else {
        image::ImageReader::new(cursor).with_guessed_format()
    }
}

/// Validates uploaded custom cover bytes by sniffing magic bytes and decoding under `MAX_DECODE_ALLOC`.
pub(crate) fn validate_custom_cover(bytes: &[u8]) -> Result<(), CustomCoverReject> {
    if bytes.is_empty() {
        return Err(CustomCoverReject::Empty);
    }
    crate::jxl::register();
    let is_jxl = bytes.starts_with(crate::source::JXL_CODESTREAM)
        || bytes.starts_with(crate::source::JXL_CONTAINER);
    let guessed = if is_jxl {
        None
    } else if is_avif(bytes) {
        Some(Ok(image::ImageFormat::Avif))
    } else {
        Some(image::guess_format(bytes))
    };
    if let Some(guessed) = guessed {
        match guessed {
            Ok(
                image::ImageFormat::Jpeg
                | image::ImageFormat::Png
                | image::ImageFormat::WebP
                | image::ImageFormat::Gif,
            ) => {}
            Ok(image::ImageFormat::Avif) => {
                #[cfg(not(feature = "avif-dav1d"))]
                return Err(CustomCoverReject::UnsupportedMediaType(
                    "AVIF custom covers require building with the avif-dav1d feature".to_string(),
                ));
            }
            Ok(other) => {
                return Err(CustomCoverReject::UnsupportedMediaType(format!(
                    "unsupported cover image format {other:?}; expected JPEG, PNG, WebP, GIF, AVIF, or JXL"
                )));
            }
            Err(_) => {
                return Err(CustomCoverReject::UnsupportedMediaType(
                    "unsupported cover image format; expected JPEG, PNG, WebP, GIF, AVIF, or JXL"
                        .to_string(),
                ));
            }
        }
    }
    decode_limited(bytes, "custom cover")
        .map(|_| ())
        .map_err(CustomCoverReject::InvalidImage)
}

/// A page's width and height. Constructing an AVIF decoder reads a picture;
/// reader requests do this under a generation permit.
pub(crate) fn image_dimensions(page: &[u8]) -> Result<(u32, u32), String> {
    let mut reader =
        sniffed_image_reader(page).map_err(|e| format!("fit: undecodable page: {e}"))?;
    #[cfg(feature = "avif-dav1d")]
    if reader.format() == Some(image::ImageFormat::Avif) {
        return avif::decoder(page)
            .and_then(|mut decoder| avif::dimensions(&mut decoder))
            .map_err(|e| format!("fit: unreadable dimensions: {e}"));
    }
    let mut limits = image::Limits::default();
    limits.max_alloc = Some(MAX_DECODE_ALLOC);
    reader.limits(limits);
    reader
        .into_dimensions()
        .map_err(|e| format!("fit: unreadable dimensions: {e}"))
}

/// Whether a page already fits inside `long_edge`, its size remembered so
/// [`cached_fits_within`] can answer without another probe.
///
/// **`true` means "serve the original bytes"**: re-encoding a page already
/// within the request costs quality for no pixels gained.
pub(crate) fn fits_within(
    sha256: &str,
    offset: u32,
    page: &[u8],
    long_edge: u32,
) -> Result<bool, String> {
    let dims = image_dimensions(page)?;
    remember_dimensions(sha256, offset, dims);
    Ok(within_long_edge(dims.0, dims.1, long_edge))
}

/// Whether an image `width` by `height` lies within `long_edge`: the one rule
/// for "already small enough", which a page equal to the edge meets.
///
/// **[`fits_within`] and [`thumbnail_at`] both ask it**, so the reading page
/// and a tile or cover cannot disagree about a page exactly at the edge, one
/// handing it back and the other enlarging or re-encoding it (O147).
pub(crate) fn within_long_edge(width: u32, height: u32, long_edge: u32) -> bool {
    width.max(height) <= long_edge
}

/// A page decoded, resized to fit inside `long_edge` and encoded as JPEG.
///
/// **Only for a page [`fits_within`] has said does not fit.** `resize` scales
/// up as readily as down, so on a page already inside `long_edge` this would
/// enlarge it.
///
/// Always JPEG, for `encode_jpeg`'s reason: one declared content type rather
/// than whatever the archive happened to hold. Drawn by the page's EXIF
/// orientation, for [`exif_orientation`]'s reason.
fn resize_to_long_edge(page: &[u8], long_edge: u32) -> Result<Vec<u8>, String> {
    // **Not `thumbnail`'s sampler, and the filter is the reason.** `image`
    // documents it as "a fast integer algorithm where each source pixel
    // contributes to exactly one target pixel… may give aliasing artifacts" —
    // the right trade for a 512px cover and the wrong one for the page a reader
    // is looking at, since manga is screentone and thin ink, the two things
    // that alias worst. Reducing a page to 768px through the fast path visibly
    // breaks up the hatching.
    //
    // `CatmullRom` rather than `Lanczos3`: both cost the same here, and Lanczos
    // rings on high-contrast edges — every panel border and every letter on the
    // page. A little softness is a better failure than haloed ink.
    let (image, orientation) = decode_limited(page, "fit")?;
    resize_decoded(
        &image,
        orientation.or_else(|| exif_orientation(page)),
        long_edge,
    )
}

fn resize_decoded(
    image: &image::DynamicImage,
    orientation: Option<Orientation>,
    long_edge: u32,
) -> Result<Vec<u8>, String> {
    let scaled = image.resize(
        long_edge,
        long_edge,
        image::imageops::FilterType::CatmullRom,
    );
    encode_jpeg(scaled, orientation, "fit")
}

/// A reading-sized page, or the page itself when it already fits.
///
/// `P` is whatever the caller's fetch returned, and **`Original` hands it back
/// untouched. O107 is why.** Handing back the fetched page lets the caller
/// serve that one read, with whatever came with its bytes. The route's content
/// type is what needs this.
#[derive(Debug, PartialEq, Eq)]
pub enum Fitted<P> {
    /// A JPEG at the requested long edge, from the cache or just made.
    Resized(Vec<u8>),
    /// The page as `page` returned it, because it is already within the
    /// requested long edge.
    Original(P),
}

/// What a generation run off the runtime came to: its own answer, or the
/// panic that ended it. Kept apart because the routes answer them apart: a
/// page that cannot be read is the client's 404, a panic is this server's 500.
pub(crate) type Offloaded<T> = Result<Result<T, String>, tokio::task::JoinError>;

/// Read a cached reading-sized page, or make and cache one; an image that
/// fits — or an AVIF page in a build without `avif-dav1d` (O925) — is
/// `Fitted::Original` (uncached: archive bytes are cheapest).
/// Returns `Ok(None)` without caching when `page()` yields `Ok(None)`.
///
/// Reading pages take a permit for resizing or probing AVIF dimensions.
/// Cheap fits (O111) still bypass the queue. Background covers (O133) take a
/// permit before fetching so a cold grid holds no queued page buffers.
pub(crate) async fn cached_or_generated_page<P>(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    tag: Option<&str>,
    priority: Priority,
    page: impl FnOnce() -> Result<Option<P>, String> + Send + 'static,
) -> Offloaded<Option<Fitted<P>>>
where
    P: AsRef<[u8]> + Send + 'static,
{
    page_resized_by(
        dir,
        sha256,
        offset,
        long_edge,
        tag,
        priority,
        page,
        resize_to_long_edge,
    )
    .await
}

/// `cached_or_generated_page`, with the resize as an argument.
///
/// **A seam for one test, and O129 is why.** A permit given back before the
/// resize lets it run holding none, and a test sees that only by holding the
/// resize part-way through and asking for the permit it should still hold.
/// `resize_to_long_edge` takes no closure to hold, so the resize is passed in
/// here; `at_path` already takes its generation the same way.
// Every argument `cached_or_generated_page` takes, and the resize.
#[expect(clippy::too_many_arguments)]
async fn page_resized_by<P>(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    tag: Option<&str>,
    priority: Priority,
    page: impl FnOnce() -> Result<Option<P>, String> + Send + 'static,
    resize: impl FnOnce(&[u8], u32) -> Result<Vec<u8>, String> + Send + 'static,
) -> Offloaded<Option<Fitted<P>>>
where
    P: AsRef<[u8]> + Send + 'static,
{
    let path = page_cache_path(dir, sha256, offset, long_edge, tag);
    let dir = dir.to_path_buf();
    let sha256 = sha256.to_string();
    let pending = if priority == Priority::Background {
        let probe = path.clone();
        if let Some(found) = tokio::task::spawn_blocking(move || cached(&probe)).await? {
            return Ok(Ok(Some(Fitted::Resized(found))));
        }
        PendingPage::Fetch(page)
    } else {
        let probe = path.clone();
        let probe_sha = sha256.clone();
        match tokio::task::spawn_blocking(move || {
            probed(&probe, &probe_sha, offset, long_edge, page)
        })
        .await?
        {
            Ok(Probed::Made(found)) => return Ok(Ok(Some(Fitted::Resized(found)))),
            Ok(Probed::Missing) => return Ok(Ok(None)),
            Ok(Probed::Fits(fetched)) => return Ok(Ok(Some(Fitted::Original(fetched)))),
            Ok(Probed::Avif(fetched)) => PendingPage::Probe(fetched),
            Ok(Probed::NeedsResize(fetched)) => PendingPage::Resize(fetched),
            Err(why) => return Ok(Err(why)),
        }
    };
    let permit = GENERATION_LIMIT.acquire(priority).await;
    tokio::task::spawn_blocking(move || {
        // A request for the same page that queued ahead of this one has made
        // it by now, and a file read is cheaper than a second decode.
        if let Some(found) = cached(&path) {
            return Ok(Some(Fitted::Resized(found)));
        }
        let (fetched, check_fit) = match pending {
            PendingPage::Fetch(page) => {
                let Some(fetched) = page()? else {
                    return Ok(None);
                };
                (fetched, true)
            }
            PendingPage::Probe(fetched) => (fetched, true),
            PendingPage::Resize(fetched) => (fetched, false),
        };
        #[cfg(feature = "avif-dav1d")]
        if check_fit && is_avif(fetched.as_ref()) {
            // The decoder already holds the picture used for the fit check.
            let mut decoder = avif::decoder(fetched.as_ref())
                .map_err(|e| format!("fit: undecodable page: {e}"))?;
            let (width, height) = avif::dimensions(&mut decoder)?;
            remember_dimensions(&sha256, offset, (width, height));
            if within_long_edge(width, height, long_edge) {
                drop(decoder);
                return Ok(Some(Fitted::Original(fetched)));
            }
            return resized(
                permit,
                &path,
                &dir,
                fetched.as_ref(),
                long_edge,
                |_, edge| {
                    let (image, orientation) =
                        avif::decode(decoder).map_err(|e| format!("fit: undecodable page: {e}"))?;
                    resize_decoded(&image, Some(orientation), edge)
                },
            )
            .map(Fitted::Resized)
            .map(Some);
        }
        #[cfg(not(feature = "avif-dav1d"))]
        if check_fit && is_avif(fetched.as_ref()) {
            // Without `avif-dav1d` AVIF cannot be measured or resized; serve the
            // original bytes without recording dimensions or caching (O925).
            return Ok(Some(Fitted::Original(fetched)));
        }
        if check_fit && fits_within(&sha256, offset, fetched.as_ref(), long_edge)? {
            return Ok(Some(Fitted::Original(fetched)));
        }
        resized(permit, &path, &dir, fetched.as_ref(), long_edge, resize)
            .map(Fitted::Resized)
            .map(Some)
    })
    .await
}

enum PendingPage<P, Fetch> {
    Fetch(Fetch),
    Probe(P),
    Resize(P),
}

/// What a reading page's probe found without taking a generation permit.
enum Probed<P> {
    Made(Vec<u8>),
    Missing,
    Fits(P),
    Avif(P),
    NeedsResize(P),
}

/// Check the cache and fetch the page, probing dimensions only for cheap fits.
fn probed<P: AsRef<[u8]>>(
    path: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    page: impl FnOnce() -> Result<Option<P>, String>,
) -> Result<Probed<P>, String> {
    if let Some(found) = cached(path) {
        return Ok(Probed::Made(found));
    }
    let Some(fetched) = page()? else {
        return Ok(Probed::Missing);
    };
    if is_avif(fetched.as_ref()) {
        if cfg!(feature = "avif-dav1d") {
            return Ok(Probed::Avif(fetched));
        }
        // Without `avif-dav1d` AVIF cannot be measured or resized; serve the
        // original bytes without recording dimensions or caching (O925).
        return Ok(Probed::Fits(fetched));
    }
    if fits_within(sha256, offset, fetched.as_ref(), long_edge)? {
        Ok(Probed::Fits(fetched))
    } else {
        Ok(Probed::NeedsResize(fetched))
    }
}

/// `page` resized under `permit` and cached at `path`.
///
/// **The permit is held through the resize and given back before the write.**
/// It bounds decode memory, which the resize is; a cache disk that is slow to
/// write should not hold the next decode back.
fn resized(
    permit: PriorityPermit<'_>,
    path: &Path,
    dir: &Path,
    page: &[u8],
    long_edge: u32,
    resize: impl FnOnce(&[u8], u32) -> Result<Vec<u8>, String>,
) -> Result<Vec<u8>, String> {
    let bytes = resize(page, long_edge)?;
    drop(permit);
    publish(path, dir, &bytes);
    Ok(bytes)
}

/// Writes a generation to its cache file, and discards a failure: the image
/// was made and the client gets it, so a cache that cannot be written is slow
/// rather than broken. `taiyaku_read::atomic::write` is unique per attempt, so
/// two concurrent misses for one file — exactly what a cold OPDS grid produces —
/// each get their own file to write and rename, rather than racing on one
/// shared name, and it cleans up its own temp file on a failed rename.
fn publish(path: &Path, dir: &Path, bytes: &[u8]) {
    if std::fs::create_dir_all(dir).is_ok() {
        let _ = taiyaku_read::atomic::write(path, bytes, "jpg");
    }
}

/// The cached file at `path`, if there is one and it is a whole JPEG.
///
/// **O105: a hit is a whole JPEG, not any file `fs::read` can open.** An empty
/// file served as a cover would never be replaced, because the path is
/// content-addressed and never changes. `None` for a broken file makes the
/// caller treat it as a miss. The caller then regenerates and
/// `atomic::write` renames the new file over the broken one, so the next
/// request is a real hit.
///
/// Every file in these caches came out of `encode_jpeg`, `jpeg_of_jxl` or a
/// page `thumbnail_at` passes on whole, each only ever a [`whole_jpeg`], so the
/// check rejects only what a cut-off copy leaves: an empty, zeroed or short file.
///
/// A marker check rather than a decode, because the hit is the cheap path.
/// It runs outside `GENERATION_LIMIT` so that a warm grid stays fully
/// parallel, and a decode here would cost a warm request about as much as a
/// cold one. The bytes are already in memory, so checking five of them adds
/// nothing. **Damage between the markers is not caught**: that takes a decode.
///
/// **A hit records its use (O11)** in the mtime the cache sweep evicts by: the
/// atime moves or not by how the cache is mounted. The touch follows the
/// decided hit and drops its result, so it can never turn a hit into a miss.
fn cached(path: &Path) -> Option<Vec<u8>> {
    let found = std::fs::read(path).ok()?;
    if !whole_jpeg(&found) {
        return None;
    }
    let _ = record_use(path);
    Some(found)
}

/// Whether `bytes` start with SOI and end with EOI: what `cached` takes as a
/// hit, and so what every generation must make.
fn whole_jpeg(bytes: &[u8]) -> bool {
    bytes.starts_with(b"\xff\xd8\xff") && bytes.ends_with(b"\xff\xd9")
}

/// How stale a cache file's recorded use may grow before a hit sets it to now.
///
/// A day, so a warm read becomes a write at most once a day per file; the
/// sweep then sees a use up to a day late.
pub(crate) const USE_REFRESH_AFTER: std::time::Duration = std::time::Duration::from_hours(24);

/// Sets `path`'s mtime to now when it is more than [`USE_REFRESH_AFTER`] old,
/// and gives the mtime it leaves. An mtime ahead of now, as a clock set back
/// leaves, is young.
pub(crate) fn record_use(path: &Path) -> std::io::Result<std::time::SystemTime> {
    let now = std::time::SystemTime::now();
    let modified = std::fs::metadata(path)?.modified()?;
    if now
        .duration_since(modified)
        .is_ok_and(|age| age > USE_REFRESH_AFTER)
    {
        std::fs::File::options()
            .write(true)
            .open(path)?
            .set_modified(now)?;
        return Ok(now);
    }
    Ok(modified)
}

/// How many generations may decode at once: a cover or a tile, fetching its
/// page and decoding it, or a reading page resizing one it has already fetched.
///
/// **A reading page fetches outside the permit, and covers and tiles fetch
/// inside it.** O111: a page that fits never queues; see
/// `cached_or_generated_page`.
///
/// Unbounded is dangerous at `MAX_DECODE_ALLOC`'s ceiling: the project notes
/// measured four concurrent art-book decodes peaking at 3.0 GB, and the
/// `image` crate's 512 MB *default* is precisely what protected the aligner
/// from exactly this — a cover request raises that ceiling to 3 GiB (above)
/// with no concurrency limit of its own. A cold OPDS grid view issues one
/// cover request per edition at once, so nothing upstream bounds how many
/// decodes could otherwise overlap. Two permits caps the worst case at twice
/// a single decode's ceiling rather than however many requests a client
/// happens to fire together, while still letting one generation proceed
/// while another finishes.
pub(crate) const MAX_CONCURRENT_GENERATIONS: usize = 2;

/// The permits [`MAX_CONCURRENT_GENERATIONS`] describes, handed out by
/// [`Priority`], one budget over covers, tiles, resized pages and the JPEGs of
/// JPEG XL pages: separate budgets would each be safe and add up to one that
/// is not.
///
/// Never taken for a cache hit, or a warm grid would queue behind a limit it
/// does not need. Every wait is an `await`, so a request its client drops
/// leaves the queue at once.
pub(crate) static GENERATION_LIMIT: PrioritySemaphore =
    PrioritySemaphore::new(MAX_CONCURRENT_GENERATIONS);

/// How many pages' sizes [`remember_dimensions`] keeps.
/// This cap on entries and the access queue's compaction bound, a multiple of
/// it (`LruCache::compact_if_needed`), are what bound the cache's memory.
const DIMENSIONS_CACHE_CAP: usize = 4096;

type DimensionsCache = crate::lru::LruCache<(String, u32), (u32, u32)>;

/// Each page's width and height, by its member's `sha256` and its offset
/// within it. Keyed by content, as the image caches are, so an entry never
/// goes stale: a replaced member has another `sha256`.
///
/// Filled by [`fits_within`] from a page's header and by a tile or a cover
/// from the page it has just decoded.
static DIMENSIONS_CACHE: std::sync::LazyLock<std::sync::Mutex<DimensionsCache>> =
    std::sync::LazyLock::new(|| std::sync::Mutex::new(DimensionsCache::new(DIMENSIONS_CACHE_CAP)));

/// The size [`fits_within`] or a tile or cover last read for this page, if it
/// is still held.
pub(crate) fn cached_dimensions(sha256: &str, offset: u32) -> Option<(u32, u32)> {
    let mut cache = DIMENSIONS_CACHE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    cache.get(&(sha256.to_string(), offset)).copied()
}

/// Records a page's size, read from its header by [`fits_within`] or decoded
/// by a tile or a cover ([`thumbnail_at`]).
pub(crate) fn remember_dimensions(sha256: &str, offset: u32, dims: (u32, u32)) {
    let mut cache = DIMENSIONS_CACHE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    cache.insert((sha256.to_string(), offset), dims);
}

/// Whether a page is already known to fit `long_edge`, by the rule
/// [`fits_within`] applies. `false` when its size is not held, which sends the
/// page through [`cached_or_generated_page`] to find out.
pub(crate) fn cached_fits_within(sha256: &str, offset: u32, long_edge: u32) -> bool {
    cached_dimensions(sha256, offset).is_some_and(|(w, h)| within_long_edge(w, h, long_edge))
}

/// Decode a page with this crate's allocation ceiling in force.
///
/// `image::load_from_memory` takes no `Limits`, so it inherits the crate's
/// 512 MB default and rejects this corpus's largest pages outright. Building an
/// `ImageReader` and setting limits explicitly — exactly as
/// `fingerprint.rs::decode_luma` does — is what raises that ceiling without
/// removing it.
///
/// `what` names the caller in the error, so a failure says whether a cover, a
/// tile or a reading page could not be read.
fn decode_limited(
    page: &[u8],
    what: &str,
) -> Result<(image::DynamicImage, Option<Orientation>), String> {
    let mut reader =
        sniffed_image_reader(page).map_err(|e| format!("{what}: undecodable page: {e}"))?;
    #[cfg(feature = "avif-dav1d")]
    if reader.format() == Some(image::ImageFormat::Avif) {
        return avif::decoder(page)
            .and_then(avif::decode)
            .map(|(image, orientation)| (image, Some(orientation)))
            .map_err(|e| format!("{what}: undecodable page: {e}"));
    }
    let mut limits = image::Limits::default();
    limits.max_alloc = Some(MAX_DECODE_ALLOC);
    reader.limits(limits);
    reader
        .decode()
        .map(|image| (image, None))
        .map_err(|e| format!("{what}: undecodable page: {e}"))
}

/// Encode as JPEG, whatever came in, drawn by the page's `orientation` and any
/// transparent ground laid on white by [`onto_white`] first. **The one place a
/// JPEG's EXIF orientation is applied (O679)**, after any shrink, which a
/// square box makes either way up; `None` is drawn as stored. No EXIF is kept.
///
/// Always JPEG: an OPDS entry declares one type per link and a client is
/// entitled to believe it, so emitting whatever the page happened to be would
/// make that declaration a guess. The reading-page route declares the same for
/// the same reason.
fn encode_jpeg(
    mut image: image::DynamicImage,
    orientation: Option<Orientation>,
    what: &str,
) -> Result<Vec<u8>, String> {
    if let Some(orientation) = orientation {
        image.apply_orientation(orientation);
    }
    let mut out = std::io::Cursor::new(Vec::new());
    onto_white(image)
        .write_to(&mut out, image::ImageFormat::Jpeg)
        .map_err(|e| format!("{what}: encoding: {e}"))?;
    Ok(out.into_inner())
}

/// Shrink a page to fit inside `long_edge`, always as a JPEG, handing
/// `decoded_size` the page's width and height as decoded, before any EXIF
/// turn, which is what [`fits_within`] reads from the header. A made
/// tile or cover records it with [`remember_dimensions`].
///
/// **A page within `long_edge` is never enlarged (O147)**, by the rule
/// [`fits_within`] uses, since what this returns is cached under `long_edge`'s
/// name and a small page enlarged once would be served blurred from then on.
fn thumbnail_at(
    page: &[u8],
    long_edge: u32,
    decoded_size: impl FnOnce((u32, u32)),
) -> Result<Vec<u8>, String> {
    // Read before the decode, so the header parse's copy of the page is gone
    // by the time the decoded image is in memory.
    let orientation = exif_orientation(page);
    // Decoded first even for a page handed back whole, so that bytes that are
    // not an image fail as a cover's, not as the page route's "fit".
    let (decoded, container_orientation) = decode_limited(page, "cover")?;
    let orientation = container_orientation.or(orientation);
    decoded_size((decoded.width(), decoded.height()));
    if within_long_edge(decoded.width(), decoded.height(), long_edge) {
        // A whole JPEG is its own bytes, as the reading page hands back a page
        // that fits: a re-encode costs quality and gains no pixels. Only a
        // `whole_jpeg`, for `jpeg_of_jxl`'s reason: bytes after the EOI would be
        // refused by `cached` and made again on every request; and only one
        // `drawn_as_stored`, which says why. Anything else is a JPEG at its own
        // size, for the always-JPEG rule.
        if whole_jpeg(page) && drawn_as_stored(page, orientation) {
            return Ok(page.to_vec());
        }
        return encode_jpeg(decoded, orientation, "cover");
    }
    // `thumbnail`'s own fast sampler, kept for covers and tiles: at 512px and
    // 160px its aliasing is invisible and it is the cheaper of the two. A page
    // a reader actually looks at goes through `resize_to_long_edge` instead,
    // which says why.
    encode_jpeg(
        decoded.thumbnail(long_edge, long_edge),
        orientation,
        "cover",
    )
}

/// Whether `page`, whose orientation `exif_orientation` read, is drawn as
/// stored, and so may be handed back whole: it reads as 1 and holds one EXIF
/// segment at most anywhere in its bytes. The search past the headers is the
/// stricter one, so a page with any doubt is re-encoded rather than trusted.
fn drawn_as_stored(page: &[u8], orientation: Option<image::metadata::Orientation>) -> bool {
    let exif_segments = page
        .windows(10)
        .filter(|window| window.starts_with(b"\xff\xe1") && window.ends_with(b"Exif\0\0"))
        .count();
    exif_segments <= 1 && orientation == Some(image::metadata::Orientation::NoTransforms)
}

/// The JPEG of a JPEG XL page, for a client that does not take JPEG XL: from
/// the cache, or made once at the request's `priority`, so a reader's page
/// goes ahead of tiles and a cover does not.
///
/// A page carrying the data to rebuild the JPEG it was made from is that JPEG's
/// own bytes, with no second generation of loss; any other is decoded, laid on
/// white and encoded at `JXL_JPEG_QUALITY`. A page that cannot be read makes
/// nothing and leaves no file.
pub(crate) async fn cached_or_generated_jxl_jpeg(
    dir: &Path,
    sha256: &str,
    offset: u32,
    priority: Priority,
    page: Vec<u8>,
) -> Offloaded<Vec<u8>> {
    match at_path(
        jxl_jpeg_cache_path(dir, sha256, offset),
        dir.to_path_buf(),
        priority,
        move || Ok(Some(page)),
        |page| jpeg_of_jxl(&page),
    )
    .await
    {
        Ok(Ok(Some(bytes))) => Ok(Ok(bytes)),
        Ok(Ok(None)) => unreachable!("jxl page was provided"),
        Ok(Err(why)) => Ok(Err(why)),
        Err(panic) => Err(panic),
    }
}

/// `cached_or_generated_jxl_jpeg`'s generation. A rebuild is taken only when it
/// is a [`whole_jpeg`]: it ends where its original did, and one whose original
/// had bytes after EOI would be refused by `cached` and made again on every
/// request, so that page is encoded as any other is.
fn jpeg_of_jxl(page: &[u8]) -> Result<Vec<u8>, String> {
    if let Some(original) = crate::jxl::rebuilt_jpeg(page).filter(|jpeg| whole_jpeg(jpeg)) {
        return Ok(original);
    }
    let (decoded, _) = decode_limited(page, "jxl")?;
    let flat = onto_white(decoded);
    let mut out = Vec::new();
    flat.write_with_encoder(image::codecs::jpeg::JpegEncoder::new_with_quality(
        &mut out,
        JXL_JPEG_QUALITY,
    ))
    .map_err(|e| format!("jxl: encoding: {e}"))?;
    Ok(out)
}

/// `image` with any transparent ground laid on white. A JPEG has no alpha, and
/// dropping it would show whatever colour the transparent pixels hold, black
/// as encoders usually leave them, where a page's ground is paper. Every JPEG
/// made here passes through it, so a page, a tile and a cover agree, whatever
/// format the page was.
fn onto_white(image: image::DynamicImage) -> image::RgbImage {
    if !image.color().has_alpha() {
        return image.into_rgb8();
    }
    let mut rgba = image.into_rgba8();
    for pixel in rgba.pixels_mut() {
        let [red, green, blue, alpha] = pixel.0;
        let alpha = u32::from(alpha);
        let over_white = |channel: u8| {
            let blended = (u32::from(channel) * alpha + 255 * (255 - alpha) + 127) / 255;
            u8::try_from(blended).unwrap_or(u8::MAX)
        };
        pixel.0 = [
            over_white(red),
            over_white(green),
            over_white(blue),
            u8::MAX,
        ];
    }
    image::DynamicImage::ImageRgba8(rgba).into_rgb8()
}

/// Read a cached cover, or make one and cache it. Returns `Ok(None)` without
/// caching when `page()` returns `Ok(None)` (e.g. a coverless EPUB).
///
/// A cache that cannot be written is not an error — the cover was generated
/// and the client should get it. Failing here would make a read-only cache
/// directory break the feed rather than merely slow it.
///
/// The cover is cached by the member and its `tag` alone; `offset`, the cover
/// page's offset within it, names only whose size a made cover remembers.
#[cfg(test)]
pub(crate) async fn cached_or_generated(
    dir: &Path,
    sha256: &str,
    offset: u32,
    tag: Option<&str>,
    priority: Priority,
    page: impl FnOnce() -> Result<Option<Vec<u8>>, String> + Send + 'static,
) -> Offloaded<Option<Vec<u8>>> {
    cover_at(
        dir,
        sha256,
        Some(offset),
        LONG_EDGE,
        tag,
        CoverPermit::Queue(priority),
        page,
    )
    .await
    .map(|result| result.map(CoverImage::into_bytes))
}

/// Read a cached cover at `long_edge`, or make one and cache it.
#[cfg(test)]
pub(crate) async fn cached_or_generated_at(
    dir: &Path,
    sha256: &str,
    long_edge: u32,
    priority: Priority,
    page: impl FnOnce() -> Result<Option<Vec<u8>>, String> + Send + 'static,
) -> Offloaded<Option<Vec<u8>>> {
    cover_at(
        dir,
        sha256,
        None,
        long_edge,
        None,
        CoverPermit::Queue(priority),
        page,
    )
    .await
    .map(|result| result.map(CoverImage::into_bytes))
}

pub(crate) enum CoverPermit {
    Queue(Priority),
    Held(PriorityPermit<'static>),
}

pub(crate) enum CoverImage {
    Ready(Vec<u8>),
    Missing(PriorityPermit<'static>),
}

impl CoverImage {
    fn into_bytes(self) -> Option<Vec<u8>> {
        match self {
            Self::Ready(bytes) => Some(bytes),
            Self::Missing(_) => None,
        }
    }
}

/// Read or generate a cover, retaining the permit on a missing original
/// so a caller can retry a target that changed while it queued.
pub(crate) async fn cover_at(
    dir: &Path,
    sha256: &str,
    remember_offset: Option<u32>,
    long_edge: u32,
    tag: Option<&str>,
    permit: CoverPermit,
    page: impl FnOnce() -> Result<Option<Vec<u8>>, String> + Send + 'static,
) -> Offloaded<CoverImage> {
    let remembered = sha256.to_string();
    let path = if long_edge == LONG_EDGE {
        cache_path(dir, sha256, tag)
    } else {
        cache_path_at(dir, sha256, long_edge, tag)
    };
    at_path_with_permit(path, dir.to_path_buf(), permit, page, move |bytes| {
        thumbnail_at(&bytes, long_edge, |dims| {
            if let Some(offset) = remember_offset {
                remember_dimensions(&remembered, offset, dims);
            }
        })
    })
    .await
}

/// Read a cached filmstrip tile at `long_edge`, or make one and cache it.
/// Returns `Ok(None)` without caching when `page()` returns `Ok(None)`.
///
/// **One `long_edge` feeds both the path and the generator**, deliberately as
/// a single argument: a file named for one size holding the pixels of another
/// is a cache poisoning no later request can detect, since the bytes decode
/// perfectly at the wrong size.
///
/// A tile that is made remembers the page's size; a hit decodes nothing and
/// so remembers nothing.
pub(crate) async fn cached_or_generated_thumb(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    tag: Option<&str>,
    priority: Priority,
    page: impl FnOnce() -> Result<Option<Vec<u8>>, String> + Send + 'static,
) -> Offloaded<Option<Vec<u8>>> {
    let remembered = sha256.to_string();
    at_path(
        thumb_cache_path(dir, sha256, offset, long_edge, tag),
        dir.to_path_buf(),
        priority,
        page,
        move |bytes| {
            thumbnail_at(&bytes, long_edge, |dims| {
                remember_dimensions(&remembered, offset, dims);
            })
        },
    )
    .await
}

async fn at_path<P: Send + 'static>(
    path: PathBuf,
    dir: PathBuf,
    priority: Priority,
    page: impl FnOnce() -> Result<Option<P>, String> + Send + 'static,
    generate: impl FnOnce(P) -> Result<Vec<u8>, String> + Send + 'static,
) -> Offloaded<Option<Vec<u8>>> {
    at_path_with_permit(path, dir, CoverPermit::Queue(priority), page, generate)
        .await
        .map(|result| result.map(CoverImage::into_bytes))
}

/// Fetch only once a permit is held so cold requests do not keep the original
/// in memory through the wait. Probe again under the permit in case a request
/// queued ahead of this one populated the cache.
async fn at_path_with_permit<P: Send + 'static>(
    path: PathBuf,
    dir: PathBuf,
    permit: CoverPermit,
    page: impl FnOnce() -> Result<Option<P>, String> + Send + 'static,
    generate: impl FnOnce(P) -> Result<Vec<u8>, String> + Send + 'static,
) -> Offloaded<CoverImage> {
    let permit = match permit {
        CoverPermit::Held(permit) => permit,
        CoverPermit::Queue(priority) => {
            let probe = path.clone();
            if let Some(found) = tokio::task::spawn_blocking(move || cached(&probe)).await? {
                return Ok(Ok(CoverImage::Ready(found)));
            }
            GENERATION_LIMIT.acquire(priority).await
        }
    };
    tokio::task::spawn_blocking(move || {
        if let Some(found) = cached(&path) {
            return Ok(CoverImage::Ready(found));
        }
        let Some(fetched) = page()? else {
            return Ok(CoverImage::Missing(permit));
        };
        let generated = generate(fetched)?;
        // Given back before the write, for `resized`'s reason.
        drop(permit);
        publish(&path, &dir, &generated);
        Ok(CoverImage::Ready(generated))
    })
    .await
}

#[cfg(feature = "avif-dav1d")]
mod avif;

#[cfg(test)]
mod tests;
