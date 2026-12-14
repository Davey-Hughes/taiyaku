//! PDF members, read through a backend that draws each page. The page rules
//! belong here, above the backend, so that they hold for any backend: what a
//! page is named, the size it is drawn at, the cap on what it may draw, how
//! it is encoded, and how many documents and renders the process holds.
//!
//! The design is `docs/superpowers/specs/2026-12-09-pdf-reading-design.md`.

use std::collections::HashMap;
use std::fs::File;
use std::path::{Path, PathBuf};
#[cfg(test)]
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::Duration;

use crate::MemberLayout;
use crate::index_cache::FileStamp;
use crate::pages::Page;
use frames::NotOpened;
use process::{JobFailure, Limit, OpenFailure, start_reader};
use remembered::{Lasts, Remembered};

mod frames;
#[cfg(feature = "pdf-hayro")]
mod hayro;
pub(crate) mod helper;
pub(crate) mod process;
#[cfg(test)]
mod process_tests;
mod remembered;
#[cfg(test)]
mod tests;

/// The long edge a page is drawn at, at least: a page drawn from a tiny image
/// does not come out tiny.
pub(crate) const FLOOR: u32 = 1024;
/// The long edge a page that paints any visible glyph or path is drawn at, at
/// least, so its text is sharp at the sizes a reader asks for.
pub(crate) const VECTOR: u32 = 2400;
/// The long edge a page is drawn at, at most: `cover::MAX_FIT_LONG_EDGE`, the
/// largest size a reader asks for, so nothing is drawn that no client takes.
pub(crate) const CEILING: u32 = 4096;
/// The most pixels the images a page draws may declare in all. A page over it
/// is refused before it is drawn. It is a count of what the images declare,
/// not a bound on the memory or time a page takes: a decoder can hold several
/// bytes a pixel, and drawing a page's patterns and paths takes memory and
/// time no image declares. The helper's [`Limits`] bound those (O862).
pub(crate) const PIXEL_CAP: u64 = 256 * 1024 * 1024;
/// The JPEG quality every page is encoded at.
const QUALITY: u8 = 90;
/// How a page is drawn, beyond what the signature names: raised by any change
/// to the drawing that the backend's version, the encoding, the size rule and
/// the cap do not capture, so that every PDF is counted again and every cached
/// rendering is keyed anew.
const RENDER_VERSION: u32 = 1;

/// One image a page draws, as `measure` saw it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct DrawnImage {
    /// The pixels the image declares with its masks, which the cap counts;
    /// 0 where the page drew the same image before.
    pub(crate) pixels: u64,
    /// Its pixels per point along its denser axis, as drawn.
    pub(crate) pixels_per_point: f64,
    /// The area it covers on the page, in square points.
    pub(crate) area: f64,
}

/// What a page draws, found by interpreting it without rasterising anything.
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct Measure {
    pub(crate) images: Vec<DrawnImage>,
    /// Whether the page paints a glyph or a path that can be seen: invisible
    /// text, as OCR lays over a scan, and a fill of no opacity do not count.
    pub(crate) paints: bool,
    /// Whether the page nests what it draws too deeply for every image in it
    /// to be counted, so the cap cannot be checked and the page is refused.
    pub(crate) too_deep: bool,
}

/// Why a PDF will not open. Each becomes the file's refusal, with its path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Refusal {
    /// A user password guards it. An owner password alone, which only guards
    /// permissions, opens with no password and is not refused.
    Password,
    /// It does not parse, with the backend's cause.
    Unreadable(String),
}

/// A way of drawing PDF pages.
pub(crate) trait Backend: Sync + std::fmt::Debug {
    /// The backend's part of the reader signature: its engine and version.
    fn signature(&self) -> String;
    /// Parses the document whole, from bytes it keeps for the document's life.
    fn open(&self, bytes: Vec<u8>) -> Result<Box<dyn Document>, Refusal>;
}

/// An open PDF, shared between threads by the document cache.
pub(crate) trait Document: Send + Sync {
    fn page_count(&self) -> usize;
    /// The page's box in points, width and height: its `CropBox` within its
    /// `MediaBox`, turned by its `/Rotate`.
    fn page_box(&self, page: usize) -> (f64, f64);
    /// What the page draws, found by interpreting it with nothing rasterised.
    fn measure(&self, page: usize) -> Measure;
    /// The page drawn on white at exactly `width` by `height` pixels, as RGB.
    fn render(&self, page: usize, width: u32, height: u32) -> Result<Vec<u8>, String>;
    /// Whether its catalog's `/ViewerPreferences` `/Direction` is `/R2L`.
    fn declares_right_to_left(&self) -> bool;
}

/// Every compiled PDF backend, the one the library uses first.
static BACKENDS: &[&dyn Backend] = &[
    #[cfg(feature = "pdf-hayro")]
    &hayro::Hayro,
];

/// The backend that reads every PDF.
fn backend() -> &'static dyn Backend {
    BACKENDS
        .first()
        .copied()
        .expect("the pdf cfg is set only when a backend is compiled")
}

/// What a PDF is counted under, as `reader_signature` gives it: the backend,
/// taiyaku's render version, the encoding, the size rule and the cap.
pub(crate) fn signature() -> String {
    format!(
        "pdf:{}:r{RENDER_VERSION}:jpeg{QUALITY}:{FLOOR}-{VECTOR}-{CEILING}:q{}mp",
        backend().signature(),
        PIXEL_CAP / (1024 * 1024)
    )
}

/// The names a PDF of `count` pages lists its pages under, in order: numbered
/// from 1, padded to four digits or to the count's width where it is wider.
/// No reader sees one; `.jpg` lets a name agree with the bytes it names.
pub(crate) fn page_names(count: usize) -> Vec<String> {
    (0..count).map(|index| page_name(index, count)).collect()
}

/// The name page `index`, from 0, of `count` is listed under, as in
/// [`page_names`], without building the others.
fn page_name(index: usize, count: usize) -> String {
    let width = count.to_string().len().max(4);
    format!("page-{:0width$}.jpg", index + 1)
}

/// The long edge a page is drawn at, from its box and what it draws (spec §2):
/// the long edge at which its densest large image keeps its own pixels, or
/// [`VECTOR`] where it paints anything visible, whichever is larger, held
/// between [`FLOOR`] and [`CEILING`]. Only an image covering a quarter of the
/// box counts, so an inset thumbnail does not set the size.
pub(crate) fn long_edge(page_box: (f64, f64), measure: &Measure) -> u32 {
    let (width, height) = page_box;
    let long = width.max(height);
    let image = measure
        .images
        .iter()
        .filter(|image| image.area >= width * height / 4.0)
        .map(|image| long * image.pixels_per_point)
        .fold(0.0_f64, f64::max)
        .round();
    let vector = if measure.paints { VECTOR } else { 0 };
    // Clamped before the cast, so no drawn size outside the rule's bounds is
    // ever converted.
    #[expect(
        clippy::cast_possible_truncation,
        clippy::cast_sign_loss,
        reason = "rounded and clamped to 0..=CEILING first, so the cast is exact"
    )]
    let image = image.clamp(0.0, f64::from(CEILING)) as u32;
    image.max(vector).clamp(FLOOR, CEILING)
}

/// The width and height a page is drawn at: the long edge, and the box's
/// shape for the short one, rounded.
pub(crate) fn drawn_size(page_box: (f64, f64), long: u32) -> (u32, u32) {
    let (width, height) = page_box;
    let ratio = width.min(height) / width.max(height);
    let ratio = if ratio.is_finite() { ratio } else { 1.0 };
    // `ratio` is within (0, 1], so the product stays within `long`.
    #[expect(
        clippy::cast_possible_truncation,
        clippy::cast_sign_loss,
        reason = "rounded and within 1..=long, a u32, so the cast is exact"
    )]
    let short = (f64::from(long) * ratio).round().max(1.0) as u32;
    if width >= height {
        (long, short)
    } else {
        (short, long)
    }
}

/// The pixels a page's images declare in all, the count [`PIXEL_CAP`] caps.
fn declared_pixels(measure: &Measure) -> u64 {
    measure
        .images
        .iter()
        .fold(0_u64, |sum, image| sum.saturating_add(image.pixels))
}

/// The page's served height, from the size rule alone, with nothing drawn:
/// what `median_page_height` takes for a PDF. `None` for a page the backend
/// fails to read.
pub(crate) fn page_height(held: &Held, page: usize) -> Option<u32> {
    held.height(page)
}

/// Page `index`'s served height, as [`page_height`] gives it, measured in
/// the calling process with no permit. `None` for no such page too.
pub(crate) fn measure_height(doc: &dyn Document, index: usize) -> Option<u32> {
    if index >= doc.page_count() {
        return None;
    }
    let page_box = doc.page_box(index);
    let measure = guarded(|| doc.measure(index))?;
    Some(drawn_size(page_box, long_edge(page_box, &measure)).1)
}

/// The layout of `doc`, read in the calling process with no permit: the
/// direction it declares, and each page's box as [`MemberLayout`] gives it.
pub(crate) fn read_layout(doc: &dyn Document) -> MemberLayout {
    MemberLayout {
        declares_right_to_left: doc.declares_right_to_left(),
        page_boxes: (0..doc.page_count())
            .map(|page| {
                let (width, height) = doc.page_box(page);
                (hundredths(width), hundredths(height))
            })
            .collect(),
    }
}

/// `points` in hundredths of a point, rounded, and at least 1: a box no
/// wider than that, or one that does not read as a number, is not taken as
/// no width, which a ratio of its edges would divide by.
#[expect(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "cast only at 1 or more, and a float cast saturates at u32::MAX"
)]
fn hundredths(points: f64) -> u32 {
    let hundredths = (points * 100.0).round();
    if hundredths >= 1.0 {
        hundredths as u32
    } else {
        1
    }
}

/// Page `index`, from 0, of `doc`, read from `path`, drawn and encoded in
/// the calling process with no permit: the size rule picks its size, and the
/// cap refuses it before it is drawn. The `Err` is the page's own refusal.
pub(crate) fn draw_page(doc: &dyn Document, path: &Path, index: usize) -> Result<Vec<u8>, String> {
    if index >= doc.page_count() {
        return Err(no_page(path, index));
    }
    let number = index + 1;
    let refused = |cause: &str| format!("{}: page {number}: {cause}", path.display());
    let page_box = doc.page_box(index);
    let measure = guarded(|| doc.measure(index)).ok_or_else(|| refused("could not be read"))?;
    if declared_pixels(&measure) > PIXEL_CAP {
        return Err(format!(
            "{}: page {number} draws images of more than {} megapixels, which taiyaku does not render",
            path.display(),
            PIXEL_CAP / (1024 * 1024)
        ));
    }
    if measure.too_deep {
        return Err(format!(
            "{}: page {number} nests what it draws too deeply to measure, so taiyaku does not render it",
            path.display()
        ));
    }
    let (width, height) = drawn_size(page_box, long_edge(page_box, &measure));
    let rgb = guarded(|| doc.render(index, width, height))
        .ok_or_else(|| refused("could not be drawn"))?
        .map_err(|e| refused(&e))?;
    encode(&rgb, width, height).map_err(|e| refused(&e))
}

/// The refusal of a page `index`, from 0, that the file at `path` lacks.
pub(crate) fn no_page(path: &Path, index: usize) -> String {
    format!("{}: no page {index}", path.display())
}

/// `rgb`, `width` by `height`, as a JPEG at [`QUALITY`]: greyscale where every
/// pixel is grey, so a page of black text is not stored in three channels.
fn encode(rgb: &[u8], width: u32, height: u32) -> Result<Vec<u8>, String> {
    use image::{ExtendedColorType, ImageEncoder as _, codecs::jpeg::JpegEncoder};
    let (pixels, _) = rgb.as_chunks::<3>();
    let grey = pixels.iter().all(|&[r, g, b]| r == g && g == b);
    let mut out = Vec::new();
    let encoder = JpegEncoder::new_with_quality(&mut out, QUALITY);
    let result = if grey {
        let luma: Vec<u8> = pixels.iter().map(|&[r, _, _]| r).collect();
        encoder.write_image(&luma, width, height, ExtendedColorType::L8)
    } else {
        encoder.write_image(rgb, width, height, ExtendedColorType::Rgb8)
    };
    result.map(|()| out).map_err(|e| e.to_string())
}

/// `f`, with a panic inside it turned into `None`. A malformed PDF that
/// trips an assertion in the backend refuses the page or the file it is in,
/// rather than taking the request, or the scan, down with it.
fn guarded<T>(f: impl FnOnce() -> T) -> Option<T> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).ok()
}

// --- the limits -----------------------------------------------------------------

/// What a helper process, and PDF work as a whole, is held to (the O862
/// spec's "The limits"): constants, not settings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Limits {
    /// How long a page job may take before its helper is stopped.
    pub(crate) page_deadline: Duration,
    /// How long starting a helper and opening its file may take, before
    /// what the file's size adds.
    pub(crate) open_deadline_base: Duration,
    /// What each GiB of the file adds to the open's deadline: a slow disk
    /// takes longer over a larger file.
    pub(crate) open_deadline_per_gib: Duration,
    /// The memory a helper may take to draw a page, past its footprint.
    pub(crate) drawing_allowance: u64,
    /// A helper's own memory, with no file open.
    pub(crate) process_base: u64,
    /// What parsing any file takes past its bytes, whatever its size.
    pub(crate) parse_fixed: u64,
    /// What parsing a file takes past its bytes besides
    /// [`Limits::parse_fixed`], in percent of its size.
    pub(crate) parse_percent_of_size: u64,
    /// The most helpers alive at once.
    pub(crate) helpers: usize,
    /// The most pages drawn or measured at once.
    pub(crate) pages_at_once: usize,
    /// How long a refusal the machine may have caused is remembered: an
    /// open that failed for now, or a page whose helper died other than at
    /// its limits. Long enough that a file's pages do not each start a
    /// helper to fail the same way, short enough that a busy spell passes.
    pub(crate) forget_after: Duration,
}

const GIB: u64 = 1024 * 1024 * 1024;
const NANOS_PER_SEC: u32 = 1_000_000_000;

impl Limits {
    pub(crate) const DEFAULT: Self = Self {
        page_deadline: Duration::from_secs(30),
        open_deadline_base: Duration::from_secs(30),
        open_deadline_per_gib: Duration::from_secs(64),
        drawing_allowance: GIB,
        process_base: 64 * 1024 * 1024,
        parse_fixed: 16 * 1024 * 1024,
        parse_percent_of_size: 35,
        helpers: 16,
        pages_at_once: 4,
        forget_after: Duration::from_mins(10),
    };

    /// What a helper holding a file of `size` bytes takes once it has opened
    /// it, before it draws: the file, what parsing it takes past its bytes,
    /// and the process. The budget of open PDFs counts this.
    pub(crate) fn footprint(&self, size: u64) -> u64 {
        let share = u128::from(size) * u128::from(self.parse_percent_of_size) / 100;
        size.saturating_add(u64::try_from(share).unwrap_or(u64::MAX))
            .saturating_add(self.parse_fixed)
            .saturating_add(self.process_base)
    }

    /// The memory limit of a helper for a file of `size` bytes: its
    /// footprint, and room to draw a page.
    pub(crate) fn memory_limit(&self, size: u64) -> u64 {
        self.footprint(size).saturating_add(self.drawing_allowance)
    }

    /// How long a helper may take to start and open a file of `size` bytes,
    /// in whole seconds rounded up: the sentence of an open stopped at its
    /// deadline names it, and a fraction of a second there is noise.
    pub(crate) fn open_deadline(&self, size: u64) -> Duration {
        let added = self.open_deadline_per_gib.as_nanos() * u128::from(size) / u128::from(GIB);
        let total = self.open_deadline_base.as_nanos().saturating_add(added);
        let secs = total.div_ceil(u128::from(NANOS_PER_SEC));
        Duration::from_secs(u64::try_from(secs).unwrap_or(u64::MAX))
    }

    /// How many pages draw at once: one a core, at most [`Limits::pages_at_once`],
    /// and at least one.
    pub(crate) fn permits(&self) -> usize {
        std::thread::available_parallelism()
            .map_or(1, usize::from)
            .min(self.pages_at_once)
            .max(1)
    }
}

// --- open documents -----------------------------------------------------------

/// An open PDF's pages, drawn or measured one job at a time, each under the
/// limits its cache holds as the job starts. A job stopped at its time limit,
/// or at the memory limit of a helper that had taken no job before, fails as
/// [`JobFailure::Stopped`]; one past the memory limit of a helper that had
/// taken a job runs once more on a fresh helper first. One whose helper dies
/// any other way fails as [`JobFailure::Died`], one whose fresh helper does
/// not open the file as [`JobFailure::NotReopened`], and a page's own refusal
/// is [`JobFailure::Refused`].
pub(crate) trait Reader: Send {
    fn page_count(&self) -> usize;
    /// Page `index`, from 0, as [`draw_page`] draws it.
    fn page(&mut self, index: usize, limits: &Limits) -> Result<Vec<u8>, JobFailure>;
    /// Page `index`'s served height, as [`measure_height`] gives it.
    fn height(&mut self, index: usize, limits: &Limits) -> Result<Option<u32>, JobFailure>;
    /// The file's layout, as [`read_layout`] reads it.
    fn layout(&mut self, limits: &Limits) -> Result<MemberLayout, JobFailure>;
    /// The process its helper runs as, where it has one, for the tests.
    #[cfg(test)]
    fn pid(&self) -> Option<u32> {
        None
    }
}

/// A document the cache holds for one user, let go when this is dropped.
pub(crate) struct Held {
    cache: Arc<Documents>,
    key: Key,
    page_count: usize,
}

impl Held {
    pub(crate) fn page_count(&self) -> usize {
        self.page_count
    }

    /// Page `index`, from 0, as its reader draws it. A page past the count,
    /// or one remembered as refused, is refused without a job.
    pub(crate) fn page(&self, path: &Path, index: usize) -> Result<Page, String> {
        if index >= self.page_count {
            return Err(no_page(path, index));
        }
        let bytes = self.cache.job(&self.key, index, |reader, limits| {
            reader.page(index, limits)
        })?;
        Ok(Page {
            name: page_name(index, self.page_count),
            bytes,
        })
    }

    /// Page `index`'s served height, as its reader measures it: `None` for
    /// a page it fails to read, or whose job stops it, and without a job for
    /// a page past the count or one remembered as refused.
    pub(crate) fn height(&self, index: usize) -> Option<u32> {
        if index >= self.page_count {
            return None;
        }
        self.cache
            .job(&self.key, index, |reader, limits| {
                reader.height(index, limits)
            })
            .ok()
            .flatten()
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        self.cache.release(&self.key);
    }
}

/// The PDF in `file`, opened from `path`, whose stamp is `stamp`, through the
/// process's document cache: a document already open under that stamp is
/// shared, not opened again.
pub(crate) fn open(file: File, path: &Path, stamp: FileStamp) -> Result<Held, String> {
    // A helper opens the file by its path, and refuses it unless it still
    // has `stamp`, which was taken from this handle: so the two are one file.
    drop(file);
    documents()
        .hold(path, stamp, &start_reader)
        .map_err(|failure| failure.sentence().to_owned())
}

/// The page count of the PDF at `path`, whose stamp is `stamp`, and its
/// layout, from one helper of the process's document cache: the count a scan
/// takes. A failed open remembered for page reads is tried again here, and
/// forgotten once the file opens, so the next scan retries a file a busy
/// machine failed.
pub(crate) fn count(path: &Path, stamp: FileStamp) -> Result<(usize, MemberLayout), OpenFailure> {
    documents().count(path, stamp, &start_reader)
}

/// Sets the budget the open PDFs' helpers are held to, each by its footprint
/// (spec §4.1). A load waiting for room looks again at once.
pub(crate) fn set_memory_budget(bytes: u64) {
    documents().set_budget(bytes);
}

fn documents() -> &'static Arc<Documents> {
    static DOCUMENTS: OnceLock<Arc<Documents>> = OnceLock::new();
    DOCUMENTS.get_or_init(|| Arc::new(Documents::new(crate::DEFAULT_PDF_MEMORY, Limits::DEFAULT)))
}

/// A document, by the path it was opened from and the stamp of the file.
type Key = (PathBuf, FileStamp);

/// What starts a document's reader under the limits it is given, with the
/// page count of the file where one is remembered: helpers, or a test's
/// stand-in.
type Opener<'a> =
    dyn Fn(&Path, FileStamp, &Limits, Option<usize>) -> Result<Box<dyn Reader>, OpenFailure> + 'a;

/// What parses a document's bytes: the backend.
type Parser<'a> = dyn Fn(Vec<u8>) -> Result<Box<dyn Document>, Refusal> + 'a;

/// A reader its document's users share, one job at a time.
type Shared = Arc<Mutex<Box<dyn Reader>>>;

/// The open documents, each a reader, under a budget of bytes (spec §4).
///
/// A load reserves its reader's footprint, and waits while that would overrun
/// the budget or pass the cap on helpers, letting go of idle readers least
/// recently used first. A file over the whole budget waits until nothing else
/// is held, and no other load starts while it waits, so small loads cannot
/// keep it out; it is let go with its last user. So the reservations come to
/// at most the budget, or one file's over it, and no more pages draw at once
/// than its permits.
pub(crate) struct Documents {
    state: Mutex<State>,
    /// Wakes the loads waiting in `hold`.
    changed: Condvar,
    /// Wakes the jobs waiting for a permit.
    returned: Condvar,
    /// The callers waiting in `hold`, which a test waits on rather than on a
    /// time that a loaded machine can overrun.
    #[cfg(test)]
    waiting: AtomicUsize,
    /// Each file's jobs waiting for its reader, and running, for the tests.
    #[cfg(test)]
    files: Mutex<HashMap<PathBuf, FileJobs>>,
}

#[cfg(test)]
#[derive(Default)]
struct FileJobs {
    queued: usize,
    running: usize,
}

struct State {
    budget: u64,
    limits: Limits,
    /// How many jobs may run at once, from `limits`.
    permits: usize,
    /// The jobs running, each holding a permit.
    jobs: usize,
    /// The bytes reserved, by readers open, loading or stopping.
    reserved: u64,
    /// Readers taken out of `entries` and not yet dropped. Each keeps its
    /// reservation and its place among the helpers until it is, since a
    /// helper holds its memory until it has exited.
    stopping: usize,
    /// A count that rises at every release, to order idle documents.
    clock: u64,
    /// Loads of files larger than the whole budget waiting for it to empty.
    oversized_waiting: usize,
    entries: HashMap<Key, Entry>,
    remembered: Remembered,
}

struct Entry {
    /// `None` while its load is under way.
    loaded: Option<Loaded>,
    /// What its load reserved against the budget.
    footprint: u64,
    users: usize,
    last_used: u64,
}

/// An entry's reader, and the page count it gave on opening, which a new
/// user takes without waiting for a job.
struct Loaded {
    reader: Shared,
    page_count: usize,
}

/// An entry taken out of the cache, whose reader is still to be dropped.
struct Stopping {
    reader: Option<Shared>,
    footprint: u64,
}

impl Documents {
    pub(crate) fn new(budget: u64, limits: Limits) -> Self {
        Self {
            state: Mutex::new(State {
                budget,
                limits,
                permits: limits.permits(),
                jobs: 0,
                reserved: 0,
                stopping: 0,
                clock: 0,
                oversized_waiting: 0,
                entries: HashMap::new(),
                remembered: Remembered::new(remembered::BOUND),
            }),
            changed: Condvar::new(),
            returned: Condvar::new(),
            #[cfg(test)]
            waiting: AtomicUsize::new(0),
            #[cfg(test)]
            files: Mutex::new(HashMap::new()),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn wait<'a>(&self, state: MutexGuard<'a, State>) -> MutexGuard<'a, State> {
        #[cfg(test)]
        self.waiting.fetch_add(1, Ordering::SeqCst);
        let state = self
            .changed
            .wait(state)
            .unwrap_or_else(PoisonError::into_inner);
        #[cfg(test)]
        self.waiting.fetch_sub(1, Ordering::SeqCst);
        state
    }

    pub(crate) fn set_budget(&self, bytes: u64) {
        self.lock().budget = bytes;
        self.changed.notify_all();
    }

    /// Sets the limits that loads and jobs from now on are held to: a
    /// helper a job starts again, after one stopped, is held to these.
    #[cfg(test)]
    pub(crate) fn set_limits(&self, limits: Limits) {
        let mut state = self.lock();
        state.limits = limits;
        state.permits = limits.permits();
        drop(state);
        self.changed.notify_all();
        self.returned.notify_all();
    }

    /// A reader of the file at `path`, stamped `stamp`, started by `opener`
    /// unless one is open or loading under the same path and stamp, which is
    /// shared instead. A file remembered as failing to open is refused at
    /// once, and one with a page remembered as refused is given its count,
    /// so that its reader starts no helper until a job needs one.
    pub(crate) fn hold(
        self: &Arc<Self>,
        path: &Path,
        stamp: FileStamp,
        opener: &Opener<'_>,
    ) -> Result<Held, OpenFailure> {
        self.load(path, stamp, opener, Purpose::Read)
    }

    /// The page count of the file at `path`, stamped `stamp`, from a reader
    /// held as [`Documents::hold`] holds one, but opened afresh whatever is
    /// remembered of the file: a failed open remembered is forgotten once
    /// a helper has had the file open for the count. With the file's layout,
    /// from one job on that reader. A layout job that fails, which reads no
    /// page, is refused as an open failing so is, and is not remembered; a
    /// fresh helper that does not open the file is refused as its open is.
    pub(crate) fn count(
        self: &Arc<Self>,
        path: &Path,
        stamp: FileStamp,
        opener: &Opener<'_>,
    ) -> Result<(usize, MemberLayout), OpenFailure> {
        let held = self.load(path, stamp, opener, Purpose::Count)?;
        let layout = self.layout(&held.key);
        // A shared reader may have no helper, and a layout job whose fresh
        // helper did not open the file either shows no helper had it open.
        if !matches!(layout, Err(JobFailure::NotReopened(_))) {
            self.lock().remembered.forget_open(path, stamp);
        }
        let layout = layout.map_err(|failure| match failure {
            JobFailure::NotReopened(open) => open,
            // The file's own doing, as a memory death while it opens is:
            // the O862 design's "A helper that fails to open its file".
            JobFailure::Refused(sentence) | JobFailure::Stopped(Limit::Memory, sentence) => {
                OpenFailure::Unreadable(sentence)
            }
            failure => OpenFailure::TryLater(failure.sentence().to_owned()),
        })?;
        Ok((held.page_count(), layout))
    }

    fn load(
        self: &Arc<Self>,
        path: &Path,
        stamp: FileStamp,
        opener: &Opener<'_>,
        purpose: Purpose,
    ) -> Result<Held, OpenFailure> {
        let key: Key = (path.to_path_buf(), stamp);
        let mut state = self.lock();
        // Whether this load is counted among those over the budget waiting.
        let mut counted = false;
        let (footprint, limits, known) = loop {
            let footprint = state.limits.footprint(stamp.len());
            if counted && footprint <= state.budget {
                self.uncount(&mut state, &mut counted);
            }
            if let Some(entry) = state.entries.get_mut(&key) {
                if let Some(loaded) = &entry.loaded {
                    entry.users += 1;
                    let page_count = loaded.page_count;
                    self.uncount(&mut state, &mut counted);
                    return Ok(self.held(key, page_count));
                }
                // Another caller is loading it: share its load.
                state = self.wait(state);
            } else if purpose == Purpose::Read
                && let Some(sentence) = state.refused_open(path, stamp)
            {
                self.uncount(&mut state, &mut counted);
                return Err(OpenFailure::TryLater(sentence));
            } else if state.fits(footprint) && state.under_cap() {
                let known = match purpose {
                    Purpose::Read => state.remembered.count(path, stamp),
                    Purpose::Count => None,
                };
                break (footprint, state.limits, known);
            } else if let Some(stopping) = state.take_idle() {
                drop(state);
                self.stop(stopping);
                state = self.lock();
            } else {
                if !counted && footprint > state.budget {
                    state.oversized_waiting += 1;
                    counted = true;
                }
                state = self.wait(state);
            }
        };
        self.uncount(&mut state, &mut counted);
        state.reserved += footprint;
        state.entries.insert(
            key.clone(),
            Entry {
                loaded: None,
                footprint,
                users: 1,
                last_used: 0,
            },
        );
        drop(state);

        let started = opener(path, stamp, &limits, known);
        let remember = match &started {
            Err(OpenFailure::TryLater(sentence)) if still_stamped(path, stamp) => {
                Some(sentence.clone())
            }
            _ => None,
        };

        let mut state = self.lock();
        let result = match started {
            Ok(reader) => {
                let page_count = reader.page_count();
                if let Some(entry) = state.entries.get_mut(&key) {
                    entry.loaded = Some(Loaded {
                        reader: Arc::new(Mutex::new(reader)),
                        page_count,
                    });
                }
                Ok(self.held(key, page_count))
            }
            Err(e) => {
                // Not kept: an unreadable file is tried again by the next
                // caller, as a zip is. One to try later is remembered, so
                // its pages do not each start a helper to fail the same way.
                state.entries.remove(&key);
                state.reserved -= footprint;
                if let Some(sentence) = remember {
                    state.remembered.remember_open(path, stamp, sentence);
                }
                Err(e)
            }
        };
        drop(state);
        self.changed.notify_all();
        result
    }

    /// Takes a load out of the count of those over the budget waiting, if it
    /// is in it, and wakes the loads that wait behind it.
    fn uncount(&self, state: &mut State, counted: &mut bool) {
        if *counted {
            state.oversized_waiting -= 1;
            *counted = false;
            self.changed.notify_all();
        }
    }

    fn held(self: &Arc<Self>, key: Key, page_count: usize) -> Held {
        Held {
            cache: Arc::clone(self),
            key,
            page_count,
        }
    }

    fn release(&self, key: &Key) {
        let mut state = self.lock();
        state.clock += 1;
        let now = state.clock;
        let budget = state.budget;
        let mut over = false;
        if let Some(entry) = state.entries.get_mut(key) {
            entry.users -= 1;
            entry.last_used = now;
            over = entry.users == 0 && entry.footprint > budget;
        }
        let stopping = if over { state.take(key) } else { None };
        drop(state);
        if let Some(stopping) = stopping {
            self.stop(stopping);
        }
        self.changed.notify_all();
    }

    /// Drops `stopping`'s reader with the state unlocked, since dropping a
    /// helper waits for it to exit; then gives back its reservation and its
    /// place among the helpers. The wait is bounded: a helper exits once its
    /// stdin closes, mid-job too, and one that has not within `EXIT_WAIT` is
    /// killed. It falls on the thread loading or letting go of a file, which
    /// in the server is a blocking one, never an async worker.
    fn stop(&self, stopping: Stopping) {
        drop(stopping.reader);
        let mut state = self.lock();
        state.reserved -= stopping.footprint;
        state.stopping -= 1;
        drop(state);
        self.changed.notify_all();
    }

    /// `run` for page `index`, from 0, on `key`'s reader once no other job
    /// has it, under a permit and the limits held as it starts; or, with no
    /// job, a remembered refusal: the page's, or, once it has the reader, its
    /// file's failed open. The reader comes first, so a job queued behind
    /// another on the same file holds no permit while it waits. A page that
    /// stops its helper is remembered for as long as [`Lasts`] says, and so is
    /// a fresh helper's open that failed for now; a job a helper took forgets
    /// a failed open.
    fn job<T>(
        &self,
        key: &Key,
        index: usize,
        run: impl FnOnce(&mut dyn Reader, &Limits) -> Result<T, JobFailure>,
    ) -> Result<T, String> {
        let (path, stamp) = (&key.0, key.1);
        let refused = || self.lock().refused_page(path, stamp, index);
        if let Some(sentence) = refused() {
            return Err(sentence);
        }
        let reader = self.reader(key);
        #[cfg(test)]
        self.note(path, |jobs| jobs.queued += 1);
        let mut reader = reader.lock().unwrap_or_else(PoisonError::into_inner);
        #[cfg(test)]
        self.note(path, |jobs| jobs.queued -= 1);
        // Asked again: the job this one waited behind may have been for the
        // same page, and stopped its helper. And a failed open remembered
        // answers each job of its file, as it does a load, so that its pages
        // do not each start a helper to fail the same way while the reader
        // stays cached; it is asked with the reader held, as every job that
        // remembers one holds it.
        let remembered = {
            let mut state = self.lock();
            state
                .refused_page(path, stamp, index)
                .or_else(|| state.refused_open(path, stamp))
        };
        if let Some(sentence) = remembered {
            return Err(sentence);
        }
        let (permit, limits) = self.permit();
        #[cfg(test)]
        self.note(path, |jobs| jobs.running += 1);
        let result = run(&mut **reader, &limits);
        #[cfg(test)]
        self.note(path, |jobs| jobs.running -= 1);
        drop(permit);
        // Remembered with the reader still held, so a job waiting for it
        // finds the refusal.
        match &result {
            Err(JobFailure::NotReopened(OpenFailure::TryLater(sentence))) => {
                if still_stamped(path, stamp) {
                    self.lock()
                        .remembered
                        .remember_open(path, stamp, sentence.clone());
                }
            }
            Err(JobFailure::NotReopened(OpenFailure::Unreadable(_))) => {}
            taken => {
                let count = reader.page_count();
                let mut state = self.lock();
                // A helper had the file open for this job, a fresh one or
                // not, so an open that failed before was the machine's doing
                // and has passed.
                state.remembered.forget_open(path, stamp);
                if let Err(JobFailure::Stopped(_, sentence) | JobFailure::Died(sentence)) = taken {
                    let lasts = if matches!(taken, Err(JobFailure::Stopped(..))) {
                        Lasts::UntilChanged
                    } else {
                        Lasts::AWhile
                    };
                    state.remembered.remember_page(
                        path,
                        stamp,
                        index,
                        count,
                        sentence.clone(),
                        lasts,
                    );
                }
            }
        }
        result.map_err(|failure| failure.sentence().to_owned())
    }

    /// The layout of `key`'s file, from a job on its reader once no other
    /// job has it, under a permit and the limits held as it starts. Nothing
    /// remembered of the file answers it, and nothing it meets is
    /// remembered: it is a count's, which heeds neither.
    fn layout(&self, key: &Key) -> Result<MemberLayout, JobFailure> {
        let reader = self.reader(key);
        let mut reader = reader.lock().unwrap_or_else(PoisonError::into_inner);
        let (permit, limits) = self.permit();
        let layout = reader.layout(&limits);
        drop(permit);
        layout
    }

    /// `key`'s reader, which its users keep in the cache while they hold it.
    fn reader(&self, key: &Key) -> Shared {
        let state = self.lock();
        let loaded = state
            .entries
            .get(key)
            .and_then(|entry| entry.loaded.as_ref())
            .expect("a document stays open while it is held");
        Arc::clone(&loaded.reader)
    }

    /// One of the permits, given back when the `Permit` is dropped. A page
    /// read runs on the server's blocking pool, which would otherwise draw as
    /// many pages at once as there are requests.
    fn permit(&self) -> (Permit<'_>, Limits) {
        let mut state = self.lock();
        while state.jobs >= state.permits {
            state = self
                .returned
                .wait(state)
                .unwrap_or_else(PoisonError::into_inner);
        }
        state.jobs += 1;
        (Permit(self), state.limits)
    }

    /// How many documents are open or loading, for the tests.
    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.lock().entries.len()
    }

    /// The refusal remembered for the file at `path`, stamped `stamp`,
    /// having failed to open, for the tests.
    #[cfg(test)]
    pub(crate) fn remembered_open(&self, path: &Path, stamp: FileStamp) -> Option<String> {
        self.lock().refused_open(path, stamp)
    }

    /// The refusal remembered for page `index`, from 0, of the file at
    /// `path`, stamped `stamp`, for the tests.
    #[cfg(test)]
    pub(crate) fn remembered_page(
        &self,
        path: &Path,
        stamp: FileStamp,
        index: usize,
    ) -> Option<String> {
        self.lock().refused_page(path, stamp, index)
    }

    /// The bytes reserved against the budget, for the tests.
    #[cfg(test)]
    pub(crate) fn reserved(&self) -> u64 {
        self.lock().reserved
    }

    /// How many loads of files larger than the budget wait, for the tests.
    #[cfg(test)]
    pub(crate) fn oversized_waiting(&self) -> usize {
        self.lock().oversized_waiting
    }

    /// How many callers wait in `hold`, for any reason, for the tests.
    #[cfg(test)]
    pub(crate) fn waiting(&self) -> usize {
        self.waiting.load(Ordering::SeqCst)
    }

    #[cfg(test)]
    fn note(&self, path: &Path, change: impl FnOnce(&mut FileJobs)) {
        let mut files = self.files.lock().unwrap_or_else(PoisonError::into_inner);
        change(files.entry(path.to_path_buf()).or_default());
    }

    /// Whether a job on the file at `path` runs, for the tests.
    #[cfg(test)]
    pub(crate) fn in_job(&self, path: &Path) -> bool {
        let files = self.files.lock().unwrap_or_else(PoisonError::into_inner);
        files.get(path).is_some_and(|jobs| jobs.running > 0)
    }

    /// How many jobs on the file at `path` wait for its reader, for the
    /// tests.
    #[cfg(test)]
    pub(crate) fn queued(&self, path: &Path) -> usize {
        let files = self.files.lock().unwrap_or_else(PoisonError::into_inner);
        files.get(path).map_or(0, |jobs| jobs.queued)
    }

    /// The process the helper of the file at `path` runs as, if it is open
    /// and has one, for the tests.
    #[cfg(test)]
    pub(crate) fn pid(&self, path: &Path) -> Option<u32> {
        let reader = {
            let state = self.lock();
            let (_, entry) = state.entries.iter().find(|(key, _)| key.0 == path)?;
            Arc::clone(&entry.loaded.as_ref()?.reader)
        };
        let reader = reader.lock().unwrap_or_else(PoisonError::into_inner);
        reader.pid()
    }
}

/// What a document is loaded for, which says whether the load heeds what is
/// remembered of its file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Purpose {
    /// Its pages: a failed open remembered is the answer, and a page count
    /// remembered spares its reader a helper until a job needs one.
    Read,
    /// Its count, at a scan: the file is opened whatever is remembered.
    Count,
}

/// Whether the file at `path` still has `stamp`: an open failed for a file
/// changed or gone since is not remembered, since no later caller asks under
/// that stamp.
fn still_stamped(path: &Path, stamp: FileStamp) -> bool {
    FileStamp::of_path(path).is_ok_and(|now| now == stamp)
}

/// A permit, given back when dropped, a panic's unwind included.
struct Permit<'a>(&'a Documents);

impl Drop for Permit<'_> {
    fn drop(&mut self) {
        self.0.lock().jobs -= 1;
        self.0.returned.notify_one();
    }
}

impl State {
    /// The refusal remembered for page `index`, from 0, of the file at
    /// `path` stamped `stamp`, unless it is forgotten by now.
    fn refused_page(&mut self, path: &Path, stamp: FileStamp, index: usize) -> Option<String> {
        self.remembered
            .page(path, stamp, index, self.limits.forget_after)
    }

    /// The refusal remembered for the file at `path` stamped `stamp`,
    /// having failed to open, unless it is forgotten by now.
    fn refused_open(&mut self, path: &Path, stamp: FileStamp) -> Option<String> {
        self.remembered.open(path, stamp, self.limits.forget_after)
    }

    /// Whether a load reserving `footprint` fits now: within the budget, or,
    /// for one larger than the whole budget, with nothing else held. Nothing
    /// within the budget starts while one larger than it waits.
    fn fits(&self, footprint: u64) -> bool {
        if footprint > self.budget {
            self.reserved == 0
        } else {
            self.oversized_waiting == 0 && self.reserved + footprint <= self.budget
        }
    }

    /// Whether another reader may start within the cap on helpers: each
    /// entry, loading or open, is one, and so is each reader stopping.
    fn under_cap(&self) -> bool {
        self.entries.len() + self.stopping < self.limits.helpers
    }

    /// Takes the idle reader used least recently out, if any is idle.
    fn take_idle(&mut self) -> Option<Stopping> {
        let oldest = self
            .entries
            .iter()
            .filter(|(_, entry)| entry.users == 0 && entry.loaded.is_some())
            .min_by_key(|(_, entry)| entry.last_used)
            .map(|(key, _)| key.clone())?;
        self.take(&oldest)
    }

    /// Takes `key`'s entry out, to be stopped: its reservation and its place
    /// among the helpers stay until [`Documents::stop`] gives them back.
    fn take(&mut self, key: &Key) -> Option<Stopping> {
        let entry = self.entries.remove(key)?;
        self.stopping += 1;
        Some(Stopping {
            reader: entry.loaded.map(|loaded| loaded.reader),
            footprint: entry.footprint,
        })
    }
}

/// The document in `bytes`, read from `path`, as `parser` parses it; or why
/// it does not open, with the sentence a reader is told. A helper answers
/// with these, so a file is refused in the same words wherever it opens.
fn opened(
    path: &Path,
    bytes: Vec<u8>,
    parser: &Parser<'_>,
) -> Result<Box<dyn Document>, (NotOpened, String)> {
    match guarded(|| parser(bytes)) {
        Some(Ok(doc)) if doc.page_count() == 0 => Err((
            NotOpened::NoPages,
            format!("{}: a PDF with no pages", path.display()),
        )),
        Some(Ok(doc)) => Ok(doc),
        Some(Err(Refusal::Password)) => Err((
            NotOpened::Password,
            format!(
                "{}: this PDF needs a password to open, and taiyaku asks for none",
                path.display()
            ),
        )),
        Some(Err(Refusal::Unreadable(cause))) => Err((
            NotOpened::Unreadable,
            format!("{}: not a readable PDF: {cause}", path.display()),
        )),
        None => Err((
            NotOpened::Unreadable,
            format!(
                "{}: not a readable PDF: the reader failed on it",
                path.display()
            ),
        )),
    }
}
