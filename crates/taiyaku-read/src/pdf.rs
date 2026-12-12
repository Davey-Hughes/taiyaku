//! PDF members, read through a backend that draws each page. The page rules
//! belong here, above the backend, so that they hold for any backend: what a
//! page is named, the size it is drawn at, the cap on what it may draw, how
//! it is encoded, and how many documents and renders the process holds.
//!
//! The design is `docs/superpowers/specs/2026-12-09-pdf-reading-design.md`.

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek};
use std::path::{Path, PathBuf};
#[cfg(test)]
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError};

use crate::index_cache::FileStamp;
use crate::pages::Page;

#[cfg(feature = "pdf-hayro")]
mod hayro;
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
/// time no image declares. That bound needs measuring and rendering out of
/// process with memory and time limits (O862).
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
    let doc = held.document();
    let page_box = doc.page_box(page);
    let measure = limit().run(|| guarded(|| doc.measure(page)))?;
    Some(drawn_size(page_box, long_edge(page_box, &measure)).1)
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

// --- open documents -----------------------------------------------------------

/// A document the cache holds for one user, let go when this is dropped.
pub(crate) struct Held {
    cache: Arc<Documents>,
    key: Key,
    doc: Arc<dyn Document>,
}

impl Held {
    pub(crate) fn document(&self) -> &dyn Document {
        &*self.doc
    }

    pub(crate) fn page_count(&self) -> usize {
        self.doc.page_count()
    }

    /// Page `index`, from 0, drawn and encoded: the size rule picks its size,
    /// and the cap refuses it before it is drawn.
    pub(crate) fn page(&self, path: &Path, index: usize) -> Result<Page, String> {
        let count = self.page_count();
        if index >= count {
            return Err(format!("{}: no page {index}", path.display()));
        }
        let name = page_name(index, count);
        let number = index + 1;
        let refused = |cause: &str| format!("{}: page {number}: {cause}", path.display());
        let doc = self.document();
        let page_box = doc.page_box(index);
        let bytes = limit().run(|| -> Result<Vec<u8>, String> {
            let measure =
                guarded(|| doc.measure(index)).ok_or_else(|| refused("could not be read"))?;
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
        })?;
        Ok(Page { name, bytes })
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        self.cache.release(&self.key);
    }
}

/// The PDF in `file`, opened from `path`, whose stamp is `stamp`, through the
/// process's document cache: a document already open under that stamp is
/// shared, not parsed again.
pub(crate) fn open(file: File, path: &Path, stamp: FileStamp) -> Result<Held, String> {
    documents().hold(path, stamp, file, &|bytes| backend().open(bytes))
}

/// Sets the bytes of PDF the process holds open at once (spec §4.1). A load
/// waiting for room looks again at once.
pub(crate) fn set_memory_budget(bytes: u64) {
    documents().set_budget(bytes);
}

fn documents() -> &'static Arc<Documents> {
    static DOCUMENTS: OnceLock<Arc<Documents>> = OnceLock::new();
    DOCUMENTS.get_or_init(|| Arc::new(Documents::new(crate::DEFAULT_PDF_MEMORY)))
}

/// A document, by the path it was opened from and the stamp of the file.
type Key = (PathBuf, FileStamp);

/// What opens a document's bytes: the backend, or a test's stand-in.
type Opener<'a> = dyn Fn(Vec<u8>) -> Result<Box<dyn Document>, Refusal> + 'a;

/// The open documents, under a budget of bytes (spec §4).
///
/// A load reserves its file's size first, and waits while the reservation
/// would overrun the budget, letting go of idle documents least recently used
/// first. A file larger than the whole budget waits until nothing else is
/// held, and no other load starts while it waits, so a run of small loads
/// cannot keep it out; it is let go as soon as its last user lets go of it.
/// So the process holds at most the budget, or one file larger than it.
pub(crate) struct Documents {
    state: Mutex<State>,
    changed: Condvar,
    /// The callers waiting in `hold`, which a test waits on rather than on a
    /// time that a loaded machine can overrun.
    #[cfg(test)]
    waiting: AtomicUsize,
}

struct State {
    budget: u64,
    /// The bytes reserved, by documents open and loads under way.
    reserved: u64,
    /// A count that rises at every release, to order idle documents.
    clock: u64,
    /// Loads of files larger than the whole budget waiting for it to empty.
    oversized_waiting: usize,
    entries: HashMap<Key, Entry>,
}

struct Entry {
    /// `None` while its load is under way.
    doc: Option<Arc<dyn Document>>,
    size: u64,
    users: usize,
    last_used: u64,
}

impl Documents {
    pub(crate) fn new(budget: u64) -> Self {
        Self {
            state: Mutex::new(State {
                budget,
                reserved: 0,
                clock: 0,
                oversized_waiting: 0,
                entries: HashMap::new(),
            }),
            changed: Condvar::new(),
            #[cfg(test)]
            waiting: AtomicUsize::new(0),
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

    /// The document in `file`, opened by `opener` unless one is open or
    /// loading under the same path and stamp, which is shared instead.
    pub(crate) fn hold(
        self: &Arc<Self>,
        path: &Path,
        stamp: FileStamp,
        mut file: File,
        opener: &Opener<'_>,
    ) -> Result<Held, String> {
        let key: Key = (path.to_path_buf(), stamp);
        let size = stamp.len();
        let mut state = self.lock();
        // Whether this load is counted among those over the budget waiting.
        let mut counted = false;
        loop {
            if counted && size <= state.budget {
                self.uncount(&mut state, &mut counted);
            }
            if let Some(entry) = state.entries.get_mut(&key) {
                if let Some(doc) = &entry.doc {
                    entry.users += 1;
                    let doc = Arc::clone(doc);
                    self.uncount(&mut state, &mut counted);
                    return Ok(self.held(key, doc));
                }
                // Another caller is loading it: share its load.
                state = self.wait(state);
            } else if state.fits(size) {
                break;
            } else if !state.evict_idle() {
                if !counted && size > state.budget {
                    state.oversized_waiting += 1;
                    counted = true;
                }
                state = self.wait(state);
            }
        }
        self.uncount(&mut state, &mut counted);
        state.reserved += size;
        state.entries.insert(
            key.clone(),
            Entry {
                doc: None,
                size,
                users: 1,
                last_used: 0,
            },
        );
        drop(state);

        let loaded =
            read_whole(&mut file, path).and_then(|bytes| match guarded(|| opener(bytes)) {
                Some(Ok(doc)) if doc.page_count() == 0 => {
                    Err(format!("{}: a PDF with no pages", path.display()))
                }
                Some(Ok(doc)) => Ok(doc),
                Some(Err(Refusal::Password)) => Err(format!(
                    "{}: this PDF needs a password to open, and taiyaku asks for none",
                    path.display()
                )),
                Some(Err(Refusal::Unreadable(cause))) => {
                    Err(format!("{}: not a readable PDF: {cause}", path.display()))
                }
                None => Err(format!(
                    "{}: not a readable PDF: the reader failed on it",
                    path.display()
                )),
            });

        let mut state = self.lock();
        let result = match loaded {
            Ok(doc) => {
                let doc: Arc<dyn Document> = Arc::from(doc);
                if let Some(entry) = state.entries.get_mut(&key) {
                    entry.doc = Some(Arc::clone(&doc));
                }
                Ok(self.held(key, doc))
            }
            Err(e) => {
                // Not kept: a file that fails is tried again by the next
                // caller, as a zip is.
                state.entries.remove(&key);
                state.reserved -= size;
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

    fn held(self: &Arc<Self>, key: Key, doc: Arc<dyn Document>) -> Held {
        Held {
            cache: Arc::clone(self),
            key,
            doc,
        }
    }

    fn release(&self, key: &Key) {
        let mut state = self.lock();
        state.clock += 1;
        let now = state.clock;
        let budget = state.budget;
        let mut freed = 0;
        if let Some(entry) = state.entries.get_mut(key) {
            entry.users -= 1;
            entry.last_used = now;
            if entry.users == 0 && entry.size > budget {
                freed = entry.size;
            }
        }
        if freed > 0 {
            state.entries.remove(key);
            state.reserved -= freed;
        }
        drop(state);
        self.changed.notify_all();
    }

    /// How many documents are open or loading, for the tests.
    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.lock().entries.len()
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
}

impl State {
    /// Whether a load of `size` bytes may start now: within the budget, or, for
    /// a file larger than the whole budget, with nothing else held. Nothing
    /// within the budget starts while a file larger than it waits.
    fn fits(&self, size: u64) -> bool {
        if size > self.budget {
            self.reserved == 0
        } else {
            self.oversized_waiting == 0 && self.reserved + size <= self.budget
        }
    }

    /// Lets go of the idle document used least recently, if any is idle.
    fn evict_idle(&mut self) -> bool {
        let oldest = self
            .entries
            .iter()
            .filter(|(_, entry)| entry.users == 0 && entry.doc.is_some())
            .min_by_key(|(_, entry)| entry.last_used)
            .map(|(key, entry)| (key.clone(), entry.size));
        let Some((key, size)) = oldest else {
            return false;
        };
        self.entries.remove(&key);
        self.reserved -= size;
        true
    }
}

/// The whole of `file`, from its start: its leading bytes were read already,
/// to name its format.
fn read_whole(file: &mut File, path: &Path) -> Result<Vec<u8>, String> {
    let failed = |e: std::io::Error| format!("{}: {e}", path.display());
    file.rewind().map_err(failed)?;
    let mut bytes = Vec::new();
    if let Ok(len) = file.metadata().map(|meta| meta.len())
        && let Ok(len) = usize::try_from(len)
    {
        let _ = bytes.try_reserve_exact(len);
    }
    file.read_to_end(&mut bytes).map_err(failed)?;
    Ok(bytes)
}

// --- the render limit -----------------------------------------------------------

/// How many pages are measured or drawn at once: one a core. A full-size page
/// read runs on the server's blocking pool, which would otherwise draw as
/// many pages at once as there are requests.
struct Limit {
    free: Mutex<usize>,
    returned: Condvar,
}

impl Limit {
    fn run<T>(&self, f: impl FnOnce() -> T) -> T {
        let mut free = self.free.lock().unwrap_or_else(PoisonError::into_inner);
        while *free == 0 {
            free = self
                .returned
                .wait(free)
                .unwrap_or_else(PoisonError::into_inner);
        }
        *free -= 1;
        drop(free);
        let _permit = Permit(self);
        f()
    }
}

/// A permit, given back when dropped, a panic's unwind included.
struct Permit<'a>(&'a Limit);

impl Drop for Permit<'_> {
    fn drop(&mut self) {
        *self.0.free.lock().unwrap_or_else(PoisonError::into_inner) += 1;
        self.0.returned.notify_one();
    }
}

fn limit() -> &'static Limit {
    static LIMIT: OnceLock<Limit> = OnceLock::new();
    LIMIT.get_or_init(|| Limit {
        free: Mutex::new(std::thread::available_parallelism().map_or(1, usize::from)),
        returned: Condvar::new(),
    })
}
