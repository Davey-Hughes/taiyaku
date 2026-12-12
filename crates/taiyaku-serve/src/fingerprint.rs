//! Reducing a decoded page to a structural hash, and a file's pages to the
//! records the fingerprint pass stores.
//!
//! The one copy of the algorithm, so the CLI and the server hash a page alike.
//! The thresholds that decide a content match were set on hashes made this
//! way (`docs/notes.md`, "Edition matching by content"), so a change here
//! changes what they mean, and raises [`VERSION`].

use std::io::Cursor;
use std::ops::Range;

use image::GrayImage;
use taiyaku_core::PageHash;

use taiyaku_read::{MAX_DECODE_ALLOC, Page};

/// The algorithm and [`encode`]'s layout together: raised by a change to
/// either, so a row stored another way is read again. At 2 the algorithm
/// joins a strip run into one page ([`tight_strip_runs`]) and the layout
/// gains the `CONTINUED` record that keeps a record per entry.
///
/// The cap ([`STRIP_RUN_PIXELS`]) left it at 2: no run the join keeps in the
/// material it was measured on comes near the cap, and a file whose reads
/// died for memory is stored unreadable for its build alone, so the next
/// build reads it again (O638; `docs/notes.md`, "O857: a strip run's bound").
pub const VERSION: u32 = 2;

/// Hash grid edge. 16 gives the 256 bits `PageHash` carries.
const GRID: u32 = 16;

/// At or above this encoded size, a page's decode, a file's hash or a folder
/// page's hash runs on its own: in the server one at a time across the store,
/// every fingerprint worker sharing one lock (`fingerprint_pass`'s
/// `LargePages`), as does a strip run at or above it in what it decodes to
/// ([`strip_run_bytes`]); in the CLI, for a decode, outside its parallel batch.
///
/// Archival scans exist whose pages decode to hundreds of megabytes each
/// (`docs/notes.md`, "Art books cannot be aligned, and the solver does not say
/// so"), so page size has to bound concurrency; ordinary pages decode side by side.
pub const LARGE_PAGE_BYTES: usize = 32 * 1024 * 1024;

/// Decode an encoded page, guessing its format and bounded by
/// `MAX_DECODE_ALLOC`. Guessing through `ImageReader` is what reaches the
/// JPEG XL hooks `crate::jxl::register` installs; `image::load_from_memory`
/// neither reaches them nor takes limits.
///
/// # Errors
///
/// A page that does not decode within `MAX_DECODE_ALLOC`, in the decoder's words.
pub fn decode_page(bytes: &[u8]) -> Result<image::DynamicImage, String> {
    let mut limits = image::Limits::default();
    limits.max_alloc = Some(MAX_DECODE_ALLOC);
    let mut reader = image::ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .map_err(|e| e.to_string())?;
    reader.limits(limits);
    reader.decode().map_err(|e| e.to_string())
}

/// Decode an encoded page to greyscale.
///
/// # Errors
///
/// As [`decode_page`].
pub fn decode_luma(bytes: &[u8]) -> Result<GrayImage, String> {
    Ok(decode_page(bytes)?.to_luma8())
}

/// A border to remove from every page of a member, in pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Border {
    pub left: u32,
    pub right: u32,
    pub top: u32,
    pub bottom: u32,
}

impl Border {
    /// The same border with each opposing pair evened up to the larger of the two.
    ///
    /// A letterbox is centred by construction — the padding exists to fit an image
    /// of one aspect into a frame of another — so an honest measurement of it is
    /// symmetric. An asymmetric result means one side was mismeasured, and the
    /// cheapest thing that goes wrong is a single-column scan seam near an edge
    /// truncating that side's scan. Trusting it moves the centre of the page, which
    /// for a joined spread moves the line the two pages are split along, and that
    /// costs more than the bars did.
    ///
    /// The larger rather than the smaller: the smaller is the mismeasurement. The
    /// exposure is a page with a genuine one-sided margin, where this over-crops
    /// the other side. Capped at a quarter per side by `flat_border`.
    #[must_use]
    pub fn symmetric(self) -> Self {
        let horizontal = self.left.max(self.right);
        let vertical = self.top.max(self.bottom);
        Border {
            left: horizontal,
            right: horizontal,
            top: vertical,
            bottom: vertical,
        }
    }
}

/// One decoded page as [`describe_page`] records it: its size once the border
/// is off, its hash, and its halves' hashes when it is wider than tall.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PagePrint {
    pub width: u32,
    pub height: u32,
    pub hash: PageHash,
    pub halves: Option<(PageHash, PageHash)>,
    /// The archive entries the page spans, at least one: a strip run's
    /// length where its parts are joined into this page.
    pub entries: u32,
}

/// The pages [`common_border`] measures: the first, then every
/// `page_count / 12`th, so every page of a file under 24. Public so a caller
/// that reads a file a page at a time measures the same pages.
pub fn border_sample(page_count: usize) -> impl Iterator<Item = usize> {
    (0..page_count).step_by((page_count / 12).max(1))
}

/// The border a file's measured pages agree on: each side's median, the upper
/// of the two middles when the count is even, evened up by
/// [`Border::symmetric`]. No measurement gives no border.
#[must_use]
pub fn median_border(seen: &[Border]) -> Border {
    if seen.is_empty() {
        return Border::default();
    }
    let median_of = |mut v: Vec<u32>| {
        v.sort_unstable();
        v[v.len() / 2]
    };
    Border {
        left: median_of(seen.iter().map(|b| b.left).collect()),
        right: median_of(seen.iter().map(|b| b.right).collect()),
        top: median_of(seen.iter().map(|b| b.top).collect()),
        bottom: median_of(seen.iter().map(|b| b.bottom).collect()),
    }
    .symmetric()
}

/// The flat border to take off every page of a member.
///
/// Some scans are letterboxed: Tongari volume 9 is spreads padded into 1920×1080,
/// twenty per cent of its width being flat white bars. Splitting such a page down
/// the middle leaves each half a fifth blank, which shifts the content within the
/// hash grid and wrecks the comparison against a clean page.
///
/// This is not an autocrop to the inked bounding box, which moves with
/// whatever each page happens to contain; that crop adds more variance than
/// it removes.
///
/// Per-member rather than per-page, and that distinction is the whole point. A
/// letterbox is identical on every page of a volume, so removing it is stable.
/// Trimming each page independently is not: pages whose art reaches the edge
/// trim less than their neighbours and the content then sits differently in
/// each hash. That is the same failure as the ink-bounding-box autocrop,
/// arrived at from a different direction.
///
/// Sampled rather than exhaustive because a bar present on pages spread through
/// the volume is present throughout, and decoding twice costs real time.
///
/// The **median** across samples, not the minimum. A minimum is wrong: a
/// single full-bleed page — a cover, typically the first thing sampled — has no
/// border at all and drops the minimum to zero, cancelling the trim for the
/// entire member. A median survives a handful of such pages.
#[must_use]
pub fn common_border(pages: &[Page]) -> Border {
    let seen: Vec<Border> = border_sample(pages.len())
        .filter_map(|i| decode_luma(&pages[i].bytes).ok())
        .map(|luma| flat_border(&luma))
        .collect();
    median_border(&seen)
}

/// `page` less `border`; the page whole when the border is zero or would
/// leave it no width or no height.
#[must_use]
pub fn crop(page: &GrayImage, border: Border) -> GrayImage {
    let (w, h) = page.dimensions();
    let width = w.saturating_sub(border.left + border.right);
    let height = h.saturating_sub(border.top + border.bottom);
    if width == 0 || height == 0 || (border == Border::default()) {
        page.clone()
    } else {
        image::imageops::crop_imm(page, border.left, border.top, width, height).to_image()
    }
}

/// How many flat lines sit at each edge of one page.
#[must_use]
pub fn flat_border(page: &GrayImage) -> Border {
    /// How much a line may vary and still count as flat.
    const FLAT: u8 = 2;
    /// Never take more than this fraction from one side.
    const MAX_SIDE: u32 = 4;

    let (w, h) = page.dimensions();
    if w < 8 || h < 8 {
        return Border::default();
    }

    let flat_column = |x: u32| {
        let first = page.get_pixel(x, 0).0[0];
        (0..h).all(|y| page.get_pixel(x, y).0[0].abs_diff(first) <= FLAT)
    };
    let flat_row = |y: u32| {
        let first = page.get_pixel(0, y).0[0];
        (0..w).all(|x| page.get_pixel(x, y).0[0].abs_diff(first) <= FLAT)
    };

    let mut left = 0;
    while left < w / MAX_SIDE && flat_column(left) {
        left += 1;
    }
    let mut right = w - 1;
    while right > w - 1 - w / MAX_SIDE && flat_column(right) {
        right -= 1;
    }
    let mut top = 0;
    while top < h / MAX_SIDE && flat_row(top) {
        top += 1;
    }
    let mut bottom = h - 1;
    while bottom > h - 1 - h / MAX_SIDE && flat_row(bottom) {
        bottom -= 1;
    }

    if right <= left || bottom <= top {
        Border::default()
    } else {
        Border {
            left,
            right: w - 1 - right,
            top,
            bottom: h - 1 - bottom,
        }
    }
}

/// What the pass stores for one page: `raw` less `border`, hashed, with each
/// half hashed too when the page is wider than tall, as a joined spread is
/// matched half by half against two single pages. It spans one entry; the
/// caller that joined a run into `raw` gives it the run's length.
#[must_use]
pub fn describe_page(raw: &GrayImage, border: Border) -> PagePrint {
    let luma = &crop(raw, border);
    let (width, height) = luma.dimensions();
    let halves = (width > height).then(|| {
        let mid = width / 2;
        (
            fingerprint(&image::imageops::crop_imm(luma, 0, 0, mid, height).to_image()),
            fingerprint(&image::imageops::crop_imm(luma, mid, 0, mid, height).to_image()),
        )
    });
    PagePrint {
        width,
        height,
        hash: fingerprint(luma),
        halves,
        entries: 1,
    }
}

/// Reduce a page to its difference hash.
///
/// Resize to a `(GRID+1) x GRID` grid and record, for each cell, whether it is
/// brighter than the cell to its right. Only the comparisons are kept, which is
/// what makes the result independent of exposure and of the page's resolution.
///
/// Chosen over a DCT-based perceptual hash because at equal width the two
/// scored within noise of each other on the corpus, and this one needs
/// no transform.
#[must_use]
pub fn fingerprint(page: &GrayImage) -> PageHash {
    let small =
        image::imageops::resize(page, GRID + 1, GRID, image::imageops::FilterType::Lanczos3);

    let mut words = [0u64; 4];
    let mut bit = 0usize;
    for y in 0..GRID {
        for x in 0..GRID {
            if small.get_pixel(x, y).0[0] > small.get_pixel(x + 1, y).0[0] {
                words[bit / 64] |= 1 << (bit % 64);
            }
            bit += 1;
        }
    }
    PageHash(words)
}

/// The strip join's runs, as ranges of entries, each at least two long and at
/// most [`STRIP_RUN_PIXELS`] in pixels: a band, an image wider than tall, with
/// its exact repeats, then a last image cut from it (`is_cut`); a lone band
/// joins only when another image, of any width, is cut at the band's height.
///
/// Two whole pages printed apart can differ by a few rows, which is no cut;
/// and a lone landscape page followed by a shorter banner looks like a band
/// and its tail. A source that cuts at a fixed height cuts other images at it
/// too, so a cut elsewhere vouches for a band that does not repeat (O776).
#[must_use]
pub fn tight_strip_runs(sizes: &[(u32, u32)]) -> Vec<Range<usize>> {
    runs_joining(sizes, |run| {
        let (band, tail) = (sizes[run.start], sizes[run.end - 1]);
        let repeated = run.len() > 2;
        is_cut(band, tail)
            && (repeated || height_cut_outside(sizes, band.1, run))
            && run_pixels(&sizes[run.clone()]) <= STRIP_RUN_PIXELS
    })
}

/// The most pixels a strip run joins at. A run's decoded parts and its joined
/// page are held at once, and a band takes every repeat that follows it, so
/// without a cap a file of many small bands has no bound on what its join
/// holds (O857). A run over it does not join: each of its entries is a page
/// of its own.
pub const STRIP_RUN_PIXELS: u64 = 1 << 26;

/// A run's pixels, its parts' width × height summed in `u64` and saturating,
/// so that no run of `u32` sizes wraps under the cap.
fn run_pixels(run: &[(u32, u32)]) -> u64 {
    (run.iter()).fold(0, |sum, &(width, height)| {
        sum.saturating_add(u64::from(width) * u64::from(height))
    })
}

/// The bytes `run`'s sizes decode to while it joins: its parts and its joined
/// page, a byte a pixel each in greyscale, so twice its pixels, and
/// `usize::MAX` where that does not fit. The read takes the large-page lock
/// by it, so a run of many small parts locks as one large page does.
#[must_use]
pub fn strip_run_bytes(run: &[(u32, u32)]) -> usize {
    usize::try_from(run_pixels(run).saturating_mul(2)).unwrap_or(usize::MAX)
}

/// The runs `sizes` holds: each band, an image wider than tall, takes its
/// exact repeats, then the next image when `joins` accepts the run from the
/// band to that image. When it does not, scanning resumes after the repeats.
/// Public because the CLI's looser rule, which its ink-box prints were
/// measured with, is this scan with another test, and holds only while the
/// scan is unchanged.
pub fn runs_joining(
    sizes: &[(u32, u32)],
    joins: impl Fn(&Range<usize>) -> bool,
) -> Vec<Range<usize>> {
    let mut runs = Vec::new();
    let mut start = 0;
    while start < sizes.len() {
        let (width, height) = sizes[start];
        let mut end = start + 1;
        if width > height {
            while sizes.get(end) == Some(&(width, height)) {
                end += 1;
            }
            let run = start..end + 1;
            if run.end <= sizes.len() && joins(&run) {
                runs.push(run);
                end += 1;
            }
        }
        start = end;
    }
    runs
}

/// Whether `below` is cut from `above`: as wide, and at most nine tenths as
/// tall, so that two whole pages a few rows apart in height are no cut. The
/// heights are widened so the products cannot overflow.
fn is_cut(above: (u32, u32), below: (u32, u32)) -> bool {
    below.0 == above.0 && u64::from(below.1) * 10 <= u64::from(above.1) * 9
}

/// Whether an image `height` tall, at an index outside `run`, has the image
/// after it cut from it ([`is_cut`]). Outside, so a candidate never vouches
/// for itself.
fn height_cut_outside(sizes: &[(u32, u32)], height: u32, run: &Range<usize>) -> bool {
    (sizes.windows(2).enumerate())
        .any(|(i, pair)| !run.contains(&i) && pair[0].1 == height && is_cut(pair[0], pair[1]))
}

/// A run's parts stacked top to bottom in order, as wide as the first; a run's
/// parts are all that wide. Some sources slice each page into bands, each of
/// which reads as a spread and is split in half, so none of their pages
/// matches a whole page until its bands are joined again.
pub fn join_strip(parts: &[GrayImage]) -> GrayImage {
    let width = parts.first().map_or(0, GrayImage::width);
    let mut joined = GrayImage::new(width, parts.iter().map(GrayImage::height).sum());
    let mut top = 0;
    for part in parts {
        image::imageops::replace(&mut joined, part, 0, i64::from(top));
        top += part.height();
    }
    joined
}

/// Every entry of a file in one unit, in order: a run's entries together,
/// every other entry alone. A unit is one page of the joined file.
#[must_use]
pub fn units(entries: usize, runs: &[Range<usize>]) -> Vec<Range<usize>> {
    let mut units = Vec::new();
    let mut next = 0;
    for run in runs {
        units.extend((next..run.start).map(|entry| entry..entry + 1));
        units.push(run.clone());
        next = run.end;
    }
    units.extend((next..entries).map(|entry| entry..entry + 1));
    units
}

/// The pages a file's border is measured on: [`border_sample`]'s entries,
/// each read as the page holding it after the join. An entry inside a run
/// measures the joined page, and a page sampled twice is measured once: a
/// part has the page's bar above only when first and below only when last,
/// so parts measured alone would pull the median off the bars.
#[must_use]
pub fn sampled_pages(entries: usize, runs: &[Range<usize>]) -> Vec<usize> {
    let units = units(entries, runs);
    let mut pages: Vec<usize> = border_sample(entries)
        .map(|entry| units.partition_point(|unit| unit.end <= entry))
        .collect();
    pages.dedup();
    pages
}

/// A record's tag: the page did not decode.
const NOT_DECODED: u8 = 0;
/// A record's tag: the page is hashed.
const HASHED: u8 = 1;
/// A record's tag: the page is hashed, and so are its halves.
const WITH_HALVES: u8 = 2;
/// A record's tag: the entry is a further part of the page before it, whose
/// record holds the print. It has no payload.
const CONTINUED: u8 = 3;

/// A file's pages as the blob the pass stores: one record per page in
/// reading order, a tag byte, then for a hashed page its width and height as
/// `u32` and its hash as four `u64`, then for a page with halves the left
/// and right halves' hashes the same way, all little-endian. A joined page's
/// record is followed by a `CONTINUED` record per further entry, so the
/// blob keeps one record per archive entry, as the file's page count does.
#[must_use]
pub fn encode(pages: &[Option<PagePrint>]) -> Vec<u8> {
    let mut blob = Vec::new();
    for page in pages {
        let Some(print) = page else {
            blob.push(NOT_DECODED);
            continue;
        };
        blob.push(if print.halves.is_some() {
            WITH_HALVES
        } else {
            HASHED
        });
        blob.extend_from_slice(&print.width.to_le_bytes());
        blob.extend_from_slice(&print.height.to_le_bytes());
        put_hash(&mut blob, print.hash);
        if let Some((left, right)) = print.halves {
            put_hash(&mut blob, left);
            put_hash(&mut blob, right);
        }
        let further = print.entries.saturating_sub(1) as usize;
        blob.extend(std::iter::repeat_n(CONTINUED, further));
    }
    blob
}

/// The archive entries `pages` spans: each page's entries, and one for a
/// page not decoded, as [`encode`] writes a record for each. A print
/// claiming no entry counts one, as [`encode`] still writes its record.
#[must_use]
pub fn entry_count(pages: &[Option<PagePrint>]) -> usize {
    pages
        .iter()
        .map(|page| page.map_or(1, |print| print.entries.max(1) as usize))
        .sum()
}

fn put_hash(blob: &mut Vec<u8>, hash: PageHash) {
    for word in hash.0 {
        blob.extend_from_slice(&word.to_le_bytes());
    }
}

/// The pages a blob [`encode`] wrote holds, each `CONTINUED` record one
/// more entry of the page before it.
///
/// # Errors
///
/// A tag none of the four, a blob that ends inside a record, or a
/// continuation with no print before it: a short read taken as fewer pages
/// would misplace every page after it, and a stray continuation would give a
/// page an entry it does not span. Each names the record, counted from 0.
pub fn decode(blob: &[u8]) -> Result<Vec<Option<PagePrint>>, String> {
    let mut rest = blob;
    let mut pages: Vec<Option<PagePrint>> = Vec::new();
    let mut record = 0;
    while let Some((&tag, after)) = rest.split_first() {
        rest = after;
        match tag {
            NOT_DECODED => pages.push(None),
            HASHED | WITH_HALVES => {
                let width = u32::from_le_bytes(take(&mut rest, record)?);
                let height = u32::from_le_bytes(take(&mut rest, record)?);
                let hash = take_hash(&mut rest, record)?;
                let halves = if tag == WITH_HALVES {
                    Some((take_hash(&mut rest, record)?, take_hash(&mut rest, record)?))
                } else {
                    None
                };
                pages.push(Some(PagePrint {
                    width,
                    height,
                    hash,
                    halves,
                    entries: 1,
                }));
            }
            CONTINUED => match pages.last_mut() {
                Some(Some(print)) => print.entries += 1,
                _ => return Err(format!("record {record}: a continuation follows no print")),
            },
            other => return Err(format!("record {record}: unknown record tag {other}")),
        }
        record += 1;
    }
    Ok(pages)
}

fn take<const N: usize>(rest: &mut &[u8], record: usize) -> Result<[u8; N], String> {
    let (head, tail) = rest
        .split_first_chunk::<N>()
        .ok_or_else(|| format!("record {record}: the blob ends inside it"))?;
    *rest = tail;
    Ok(*head)
}

fn take_hash(rest: &mut &[u8], record: usize) -> Result<PageHash, String> {
    let mut words = [0u64; 4];
    for word in &mut words {
        *word = u64::from_le_bytes(take(rest, record)?);
    }
    Ok(PageHash(words))
}

#[cfg(test)]
pub(crate) mod tests;
