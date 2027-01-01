//! Assembling an edition's flat page sequence from its members.
#![cfg_attr(
    not(any(rar, pdf)),
    expect(
        clippy::infallible_destructuring_match,
        reason = "a build without RAR or PDF opens only zips, so a match on an archive has one arm"
    )
)]

use std::{
    collections::HashSet,
    fmt::Write as _,
    fs::File,
    io::{BufReader, Read, Seek},
    path::{Path, PathBuf},
    rc::Rc,
};

use crate::format::Format;
use crate::index_cache::{FileStamp, HeldZip};
use crate::left_out::{LeftOut, MemberAt};
use crate::naming::natural_cmp;
use crate::page_height::archive_page_sizes;
#[cfg(rar)]
use crate::rar::backend;
use crate::symlink::DirId;

pub(crate) const IMAGE_EXTENSIONS: &[&str] = &[
    "jpg", "jpeg", "png", "webp", "gif", "bmp", "avif", "tif", "tiff", "jxl",
];

/// How a zip or RAR's page sizes are read, named in [`reader_signature`]. A change
/// to the reading or `taiyaku_core::spread_flags` must raise this so scans recount,
/// updating stored layouts and unflagged files (flagged files keep theirs).
const SIZE_READING: &str = "sizes1";

/// What this reader counts as a page in a container of `format` (`scan_entry.format`)
/// and which backend opens it. Scans store this with each count and recount without
/// re-hashing when it differs, so changes to page rules or [`SIZE_READING`] must
/// change it too.
///
/// `epub-reflow` carries a version token, bumped whenever what the scan reads from a
/// book changes (cover, author, block offsets), so a recount runs without
/// re-hashing. `None` elsewhere: directories recount on every walk, and RAR or PDF
/// without a backend have no count.
#[must_use]
pub fn reader_signature(format: &str) -> Option<String> {
    let pages = || IMAGE_EXTENSIONS.join(",");
    if Some(format) == Format::EpubReflow.token() {
        return Some("epub-reflow:v2".to_string());
    }
    // A RAR's signature holds the part its backend gives (ruling P2-R5).
    // libarchive's version is the one pkg-config gave when this crate's build
    // script last ran.
    #[cfg(rar)]
    if Some(format) == Format::Rar.token() {
        return Some(format!(
            "{format}:{}:{}:{SIZE_READING}",
            backend().signature(),
            pages()
        ));
    }
    // A PDF's pages are drawn, so its signature names how: the backend, the
    // render version, the encoding, the size rule and the cap.
    #[cfg(pdf)]
    if Some(format) == Format::Pdf.token() {
        return Some(crate::pdf::signature());
    }
    (Some(format) == Format::Zip.token()).then(|| format!("{format}:{}:{SIZE_READING}", pages()))
}

/// The most a `Vec::with_capacity` hint for one archive entry's raw bytes may
/// reserve, before `read_archive`/`member_page` read the entry for real.
///
/// `entry.size()` is the uncompressed-size field the `zip` crate reads
/// straight from the archive's central directory — metadata the archive
/// declares about itself, never checked against the real bytes until they are
/// inflated. `usize::try_from(entry.size())` alone does not bound it: on every
/// host this crate actually targets (64-bit; it does not compile to wasm) the
/// conversion is infallible, so a `.cbz` that misstates the field — hand-
/// edited, or merely corrupt — sails straight through to `with_capacity`,
/// which reserves the declared size immediately.
///
/// It is a hint, not a limit, and that is what should size it:
/// `read_to_end` grows the buffer to the true size regardless of what was
/// reserved up front, so a hint that is too small costs one reallocation and
/// nothing else — being tight is free. The number that matters is therefore
/// not "large enough to cover the biggest page the corpus holds"; it is
/// "large enough that an ordinary page never reallocates, small enough that a
/// lying declared size cannot turn one request into a large reservation."
/// Real pages on this corpus run 100 KB–3 MB
/// (`taiyaku-cli::fingerprint::LARGE_PAGE_BYTES`'s doc comment). 32 MiB clears
/// that with roughly an order of magnitude to spare — and lands on the same
/// number `LARGE_PAGE_BYTES` independently draws as the line between an
/// ordinary page and an unusual one, on this same corpus, for an unrelated
/// decision (parallel vs. sequential decode).
///
/// The corpus does hold pages bigger than 32 MiB — the Color Walk art
/// books' ~430 MB archival TIFFs (`lib.rs`) — and this ceiling is
/// deliberately below them: reading one costs a few reallocations
/// instead of none, which the hint-not-limit property above makes harmless.
/// Deliberately not `MAX_DECODE_ALLOC` either: that 3 GiB ceiling bounds a
/// *decoded* pixel buffer, and even at the corpus's own worst case
/// (10200×14039, 24-bit) that buffer is only 1.33× the encoded file's
/// bytes — ~430 MB on disk, ~546 MiB decoded — and it is not a number this
/// hint should be derived from either way.
///
/// **This clamp is per entry, and `read_archive` collects every page before
/// returning**, so a crafted archive of N lying entries reserves the ceiling
/// N times over, simultaneously, before any of them is freed: at 32 MiB, 100
/// such entries reserve at most 3.125 GiB in aggregate.
const MAX_ENTRY_CAPACITY_HINT: u64 = 32 * 1024 * 1024;

pub struct Page {
    pub name: String,
    pub bytes: Vec<u8>,
}

/// Hand-written so a page prints as its name and size. Deriving it would dump
/// several megabytes of JPEG into any error or test failure that touches one.
impl std::fmt::Debug for Page {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Page({}, {} bytes)", self.name, self.bytes.len())
    }
}

/// Whether an entry name is a page.
///
/// Public because the duplicate inventory counts pages without reading them and
/// must not carry its own copy of this list — which entries are pages is
/// normative (`docs/sidecar.md`, "How a member becomes pages"), and a second
/// list is a duplication (O10). A change to what this answers must change
/// [`reader_signature`] too, or a zip counted before it keeps its old count.
#[must_use]
pub fn is_page_name(name: &str) -> bool {
    Path::new(name)
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| IMAGE_EXTENSIONS.contains(&e.to_ascii_lowercase().as_str()))
}

/// Flatten an edition into one page sequence.
///
/// An edition is a list of members, not a single file: one Japanese volume
/// corresponds to five or six chapter archives of an alt translation. Both
/// sides flatten before anything else happens, so volume-against-chapters stops
/// being a special case. Members are ordered naturally rather than as given,
/// because a shell glob sorts `c005.5` ahead of `c005`.
///
/// A zip entry name that is not valid UTF-8 does not fail this: `zip`'s decode
/// cannot fail — a name that is valid UTF-8 is read as UTF-8 whatever the UTF-8
/// flag says, and any other bytes are mapped through codepage 437 — so a
/// mis-encoded entry is garbled, never refused, and still takes its place in
/// the natural-order page sequence.
///
/// # Errors
///
/// Returns an error on the first member, in natural order, that fails: its
/// path is neither a readable directory nor an openable archive, it names a
/// recognised-but-unsupported container — 7-Zip, tar, or RAR in a build
/// without a RAR backend, named as such rather than reported as a corrupt
/// cbz — it holds no entry this crate reads as a page, or one of its pages'
/// bytes cannot be read back: a directory entry removed or made unreadable
/// since listing, or an archive entry whose compressed data does not decode.
/// In the no-pages case, for a directory member, the message also lists the
/// extensions it did hold, so a `.webp`-only release is distinguishable from
/// an empty one; an archive with no page entries just says so.
pub fn read_edition(members: &[PathBuf]) -> Result<Vec<Page>, String> {
    let mut ordered = members.to_vec();
    ordered.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));
    read_members_in_order(&ordered)
}

/// Flatten an edition whose member order is already decided.
///
/// The sidecar's `members` array *is* the page order — `docs/sidecar.md`
/// rule 1 — and its paths may point into unrelated trees, so sorting them by
/// name can reorder the volume. `read_edition` sorts because its caller hands
/// it shell globs; a caller holding a sidecar must not.
///
/// A zip entry name that is not valid UTF-8 does not fail this: `zip`'s decode
/// cannot fail — a name that is valid UTF-8 is read as UTF-8 whatever the UTF-8
/// flag says, and any other bytes are mapped through codepage 437 — so a
/// mis-encoded entry is garbled, never refused, and still takes its place in
/// that member's own natural-order page sequence.
///
/// # Errors
///
/// Returns an error on the first member, in the given order, that fails: its
/// path is neither a readable directory nor an openable archive, it names a
/// recognised-but-unsupported container — 7-Zip, tar, or RAR in a build
/// without a RAR backend, named as such rather than reported as a corrupt
/// cbz — it holds no entry this crate reads as a page, or one of its pages'
/// bytes cannot be read back: a directory entry removed or made unreadable
/// since listing, or an archive entry whose compressed data does not decode.
/// In the no-pages case, for a directory member, the message also lists the
/// extensions it did hold, so a `.webp`-only release is distinguishable from
/// an empty one; an archive with no page entries just says so.
pub fn read_members_in_order(members: &[PathBuf]) -> Result<Vec<Page>, String> {
    let mut pages = Vec::new();
    for member in members {
        pages.extend(read_member(member)?);
    }
    Ok(pages)
}

/// Read one member, which may be a cbz archive or a directory of page images.
///
/// Directories are not an edge case: most of the Japanese editions in the test
/// corpus are stored as loose images rather than as archives.
fn read_member(path: &Path) -> Result<Vec<Page>, String> {
    let pages = if path.is_dir() {
        read_directory(path)?
    } else {
        read_archive(path)?
    };
    if pages.is_empty() {
        return Err(format!(
            "{}: no page images{}",
            path.display(),
            skipped(path)
        ));
    }
    Ok(pages)
}

/// Describe what a member held instead of pages, so an empty read is
/// diagnosable rather than merely disappointing.
fn skipped(path: &Path) -> String {
    let mut extensions: Vec<String> = Vec::new();
    if path.is_dir()
        && let Ok(entries) = std::fs::read_dir(path)
    {
        for entry in entries.flatten() {
            if let Some(ext) = entry.path().extension().and_then(|e| e.to_str()) {
                let ext = ext.to_ascii_lowercase();
                if !extensions.contains(&ext) {
                    extensions.push(ext);
                }
            }
        }
    }
    extensions.sort();
    if extensions.is_empty() {
        String::new()
    } else {
        format!(
            ". It holds {}, none of which taiyaku reads as a page",
            extensions
                .iter()
                .map(|e| format!(".{e}"))
                .collect::<Vec<_>>()
                .join(", ")
        )
    }
}

/// The paths of a directory's pages, in reading order, without reading them.
pub(crate) fn directory_page_paths(
    root: &Path,
    left_out: Option<&LeftOut>,
) -> Result<Vec<PathBuf>, String> {
    directory_page_paths_walked(root, left_out, &mut |_| {})
}

/// [`directory_page_paths`], showing `on_dir` each directory it walks, the
/// root and every nested one, just before that directory is read.
/// [`crate::index_cache`] stamps each one there: a stamp taken before the read
/// is older than any change the read missed, so the change moves the
/// directory away from its stamp. A stamp taken after the read would record
/// the changed directory as the one that was listed.
pub(crate) fn directory_page_paths_walked(
    root: &Path,
    left_out: Option<&LeftOut>,
    on_dir: &mut dyn FnMut(&Path),
) -> Result<Vec<PathBuf>, String> {
    let mut found: Vec<PathBuf> = directory_walk(root, left_out, on_dir)?
        .into_iter()
        .filter(|path| is_page_name(&path.to_string_lossy()))
        .collect();
    found.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));
    Ok(found)
}

/// Every file under a directory, in no order, less dotfiles and whatever sits
/// in a dot-directory, and less what `left_out` covers.
fn directory_files(root: &Path, left_out: Option<&LeftOut>) -> Result<Vec<PathBuf>, String> {
    directory_walk(root, left_out, &mut |_| {})
}

/// [`directory_files`], showing `on_dir` each directory before it is read.
///
/// A link to a directory above it is left out, whether the book holds that
/// directory or sits in it: it leads back to pages the walk lists anyway or to
/// other books, and two of them would double the paths at every level. Any
/// other link is followed, so a directory two links name is listed under each.
fn directory_walk(
    root: &Path,
    left_out: Option<&LeftOut>,
    on_dir: &mut dyn FnMut(&Path),
) -> Result<Vec<PathBuf>, String> {
    let mut found: Vec<PathBuf> = Vec::new();
    // Each directory with the ids of those above it, which its siblings share.
    let mut pending: Vec<(PathBuf, Rc<[DirId]>)> = vec![(root.to_path_buf(), ids_above(root))];
    while let Some((dir, above)) = pending.pop() {
        on_dir(&dir);
        // After `on_dir`, which may put another directory at this path. One that
        // gives no id is left to `read_dir`, whose error names it.
        let ancestors: Rc<[DirId]> = above.iter().cloned().chain(dir_id(&dir)).collect();
        let entries = std::fs::read_dir(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        for entry in entries.flatten() {
            let path = entry.path();
            let base = path
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .to_string();
            if base.starts_with('.') {
                continue;
            }
            let meta = std::fs::metadata(&path);
            let is_dir = meta.as_ref().is_ok_and(std::fs::Metadata::is_dir);
            if left_out.is_some_and(|left_out| left_out.covers(&path, is_dir)) {
                continue;
            }
            match meta {
                Ok(meta) if is_dir => {
                    let is_loop =
                        DirId::of(&path, &meta).is_ok_and(|child| ancestors.contains(&child));
                    if !is_loop {
                        pending.push((path, Rc::clone(&ancestors)));
                    }
                }
                _ => found.push(path),
            }
        }
    }
    Ok(found)
}

/// The ids of the directories `root` sits in, outermost last, by where it really
/// is: a link inside it that climbs with `..` climbs from there.
fn ids_above(root: &Path) -> Rc<[DirId]> {
    let real = std::fs::canonicalize(root).unwrap_or_default();
    real.ancestors().skip(1).filter_map(dir_id).collect()
}

fn dir_id(path: &Path) -> Option<DirId> {
    let meta = std::fs::metadata(path).ok()?;
    DirId::of(path, &meta).ok()
}

fn read_directory(root: &Path) -> Result<Vec<Page>, String> {
    directory_page_paths(root, None)?
        .into_iter()
        .map(|path| {
            let bytes = std::fs::read(&path).map_err(|e| format!("{}: {e}", path.display()))?;
            Ok(Page {
                name: path
                    .strip_prefix(root)
                    .unwrap_or(&path)
                    .to_string_lossy()
                    .to_string(),
                bytes,
            })
        })
        .collect()
}

/// Name a container taiyaku cannot read, from its leading bytes.
///
/// Zip-based archives and directories are read, and RAR and PDF each with its backend.
/// Recognising the others is not a step towards reading them — it is so the
/// error can say which format it found rather than reporting a corrupt zip,
/// since the extension is frequently wrong about what is actually inside.
///
/// **The recognition itself lives in `format.rs`**, because the scanner needs
/// the same answer as a token rather than as prose and two tables of magic
/// numbers would drift. This is the prose half; that is the decision half.
///
/// An EPUB is **not** named here, deliberately. Telling one from a plain zip
/// means opening the archive and reading its `mimetype` entry, and this
/// function runs inside `open_archive` — once per page served. `read_member`
/// already reports a page-less archive as holding no page images.
fn unsupported_container(bytes: &[u8]) -> Option<&'static str> {
    match crate::format::from_header(bytes) {
        crate::Format::SevenZip => Some("a 7-Zip archive"),
        #[cfg(not(rar))]
        crate::Format::Rar => Some("a RAR archive"),
        crate::Format::Tar => Some("a tar archive"),
        #[cfg(not(pdf))]
        crate::Format::Pdf => Some("a PDF"),
        _ => None,
    }
}

/// The names of an already-open archive's page entries, in reading order.
///
/// Takes the open `ZipArchive` rather than a path, so a caller that already
/// holds one — `read_archive`, `member_page` — can order its entries without
/// opening the path a second time. A second open reads whatever file is at
/// that path *now*, which need not be the file the first handle is still
/// reading if the path was replaced in between (an atomic rename-over during
/// a re-download, say). Two handles on two different files agreeing only by
/// name is a silent content mismatch, not a clean error, so this is the one
/// place — for both listing and reading — that decides archive page order.
pub(crate) fn page_entries_from<R: Read + Seek>(zip: &zip::ZipArchive<R>) -> Vec<(String, usize)> {
    let mut entries: Vec<(String, usize)> = (0..zip.len())
        .filter_map(|i| {
            // From the central directory the open already parsed, never the
            // entry's local header: `by_index` seeks to each local header, a
            // round trip per page on a network share. The shared borrow holds
            // this, since nothing reaches the reader through it. So an entry
            // whose local header is damaged is listed and fails when read,
            // rather than dropping out and moving every later page back one.
            let entry = zip.by_index_data(i).ok()?;
            if !entry.is_file() || !zip_can_read(&entry) {
                return None;
            }
            let name = entry.name().ok()?.into_owned();
            // A change to what this listing skips or reads must change
            // `reader_signature` too, or a zip counted before it keeps its old
            // count.
            is_listed_page(&name).then_some((name, i))
        })
        .collect();
    // Central-directory order is not guaranteed to be page order.
    entries.sort_by(|(a, _), (b, _)| natural_cmp(a, b));
    entries
}

pub(crate) fn page_names_from<R: Read + Seek>(zip: &zip::ZipArchive<R>) -> Vec<String> {
    page_entries_from(zip)
        .into_iter()
        .map(|(name, _)| name)
        .collect()
}

/// Whether a name is a resource fork or a dotfile, which the archive listing
/// never reads as a page whatever its extension. A folder's walk skips dotfiles
/// itself and asks this only to tell a companion.
fn is_fork_or_dotfile(name: &str) -> bool {
    name.starts_with("__MACOSX")
        || name
            .rsplit('/')
            .next()
            .is_some_and(|base| base.starts_with('.'))
}

/// Whether an archive entry of this name is listed as a page, in every
/// container. Resource forks and dotfiles are not pages.
fn is_listed_page(name: &str) -> bool {
    !is_fork_or_dotfile(name) && is_page_name(name)
}

/// Whether `zip` will open an entry for reading with no password, judged
/// from the central directory alone: the refusals `by_index` makes before it
/// reads a byte of the entry's data. An encrypted entry, one carrying AES
/// settings whatever its flag says, and one in a method `zip` cannot decode
/// are not pages. Listing them would give a locked archive pages that all
/// fail, and move every page after one to a new index.
fn zip_can_read(entry: &zip::read::ZipFileEntry<'_>) -> bool {
    use zip::HasZipMetadata as _;
    #[expect(
        deprecated,
        reason = "`Unsupported` is how `zip` marks a method it has no decoder for"
    )]
    let undecodable = matches!(entry.compression(), zip::CompressionMethod::Unsupported(_));
    !entry.encrypted() && entry.get_metadata().aes_settings().is_none() && !undecodable
}

/// Refuse a file whose leading bytes name a container taiyaku cannot read, or
/// give the format they name.
///
/// Takes a `Read` so a short read is reachable from a test; a local file never
/// comes back short. The header is filled by `format::read_header`, because the
/// tar magic sits at offset 257 and one `read` may stop before it. A read error
/// assumes no header, and the zip reader then gives the answer.
pub(crate) fn refuse_unsupported_container(
    source: &mut impl Read,
    path: &Path,
) -> Result<crate::Format, String> {
    let (header, read) = crate::format::read_header(source).unwrap_or(([0u8; 512], 0));
    let format = crate::format::from_header(&header[..read]);
    match unsupported_container(&header[..read]) {
        // A build with a RAR backend reads this file, so the build is the cause.
        #[cfg(not(rar))]
        Some(kind) if format == crate::Format::Rar => Err(format!(
            "{}: this is {kind}, and this build of taiyaku reads no RAR (it was built without the rar-libarchive feature); convert it to zip or unpack it first",
            path.display()
        )),
        // A build with a PDF backend reads this file, so the build is the cause.
        #[cfg(not(pdf))]
        Some(kind) if format == crate::Format::Pdf => Err(format!(
            "{}: this is {kind}, and this build of taiyaku reads no PDF (it was built without the pdf-hayro feature)",
            path.display()
        )),
        Some(kind) => Err(format!(
            "{}: this is {kind}. taiyaku reads zip-based archives and directories of page images; convert it or unpack it first",
            path.display()
        )),
        None => Ok(format),
    }
}

/// An archive `open_archive` let in: a zip, open, a RAR, which the backend
/// opens again on each call, or a PDF, held open by the document cache.
pub(crate) enum Archive {
    Zip(zip::ZipArchive<BufReader<File>>),
    #[cfg(rar)]
    Rar,
    #[cfg(pdf)]
    Pdf(crate::pdf::Held),
}

/// Open an archive, naming its format first if taiyaku cannot read it.
///
/// The single door in, so that listing an archive, reading one page of it and
/// reading all of it cannot differ in what they say about a container taiyaku
/// does not support. Going straight to `ZipArchive::new` would report a
/// perfectly good RAR file as an unreadable cbz — and `member_pages`, which
/// lists rather than reads, is the path `align` takes when it records a member.
pub(crate) fn open_archive(path: &Path) -> Result<Archive, String> {
    open_archive_stamped(path).map(|(archive, _)| archive)
}

/// [`open_archive`], with the stamp of the file it opened.
fn open_archive_stamped(path: &Path) -> Result<(Archive, FileStamp), String> {
    let file = File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    archive_of(file, path)
}

/// The archive in `file`, opened from `path`, and `file`'s stamp.
///
/// The stamp comes from this handle, never from `path`: it vouches for the
/// central directory parsed here, and a file renamed over `path` after the
/// open would otherwise pair this file's listing and handle with that file's
/// stamp, so every later read of the new file would be served the old one's
/// pages (O384's race, on a zip). Taken before the parse, so a write that
/// lands during the parse moves the file away from the stamp rather than
/// under it.
fn archive_of(mut file: File, path: &Path) -> Result<(Archive, FileStamp), String> {
    let stamp = file
        .metadata()
        .map(|meta| FileStamp::from_metadata(&meta))
        .map_err(|e| format!("{}: {e}", path.display()))?;

    // Look at the bytes before handing them to the zip reader, so an archive in
    // another format is named rather than reported as a corrupt zip.
    match refuse_unsupported_container(&mut file, path)? {
        #[cfg(rar)]
        crate::Format::Rar => Ok((Archive::Rar, stamp)),
        // Cached under this handle's stamp, which the helper opening the file
        // checks, so the document and the stamp it is cached under are one
        // file's.
        #[cfg(pdf)]
        crate::Format::Pdf => {
            crate::pdf::open(file, path, stamp).map(|held| (Archive::Pdf(held), stamp))
        }
        _ => {
            file.rewind()
                .map_err(|e| format!("{}: {e}", path.display()))?;
            zip::ZipArchive::new(BufReader::with_capacity(ARCHIVE_BUFFER, file))
                .map(|zip| (Archive::Zip(zip), stamp))
                .map_err(|e| format!("{}: not a readable cbz: {e}", path.display()))
        }
    }
}

/// The buffer every archive is opened through.
///
/// `zip` parses each central-directory entry with several small reads, so
/// an unbuffered file pays reads per page even when no local header is
/// touched, each a round trip on a network share. Through this buffer a
/// central directory that fits in it arrives in one read, whatever the page
/// count. `format::zip_flavour` opens through it too.
pub(crate) const ARCHIVE_BUFFER: usize = 64 * 1024;

/// The names of an archive's page entries, in reading order.
fn archive_page_names(path: &Path) -> Result<Vec<String>, String> {
    match open_archive(path)? {
        Archive::Zip(zip) => Ok(page_names_from(&zip)),
        #[cfg(rar)]
        Archive::Rar => rar_page_names(path),
        #[cfg(pdf)]
        Archive::Pdf(held) => Ok(crate::pdf::page_names(held.page_count())),
    }
}

fn read_archive(path: &Path) -> Result<Vec<Page>, String> {
    let mut zip = match open_archive(path)? {
        Archive::Zip(zip) => zip,
        #[cfg(rar)]
        Archive::Rar => {
            let names = rar_page_names(path)?;
            return rar_visit_keeping(path, &names, |name, bytes| Page {
                name: name.to_owned(),
                bytes: bytes.to_vec(),
            });
        }
        #[cfg(pdf)]
        Archive::Pdf(held) => {
            return (0..held.page_count())
                .map(|index| held.page(path, index))
                .collect();
        }
    };
    let names = page_names_from(&zip);

    names
        .into_iter()
        .map(|name| {
            let mut entry = zip
                .by_name(&name)
                .map_err(|e| format!("{}: {name}: {e}", path.display()))?;
            // `entry.size()` is unverified archive metadata a hostile or
            // corrupt .cbz can misstate arbitrarily — see
            // `MAX_ENTRY_CAPACITY_HINT`'s doc comment. Clamped rather than
            // passed straight to `with_capacity`, so the reservation this
            // hint drives is bounded by construction; `read_to_end` still
            // grows the buffer to the real size regardless of the hint. The
            // clamp is what makes the cast that follows provably safe —
            // clippy verifies it against `MAX_ENTRY_CAPACITY_HINT`'s value
            // rather than needing to be told so.
            let hint = entry.size().min(MAX_ENTRY_CAPACITY_HINT) as usize;
            let mut bytes = Vec::with_capacity(hint);
            entry
                .read_to_end(&mut bytes)
                .map_err(|e| format!("{}: {name}: {e}", path.display()))?;
            Ok(Page { name, bytes })
        })
        .collect()
}

/// A member's page count, as `member_pages` reports it.
///
/// # Panics
///
/// Panics if `n` exceeds `u32::MAX`. It cannot in this crate: `n` is
/// `names.len()`, the number of page-image entries `member_page_names`
/// actually found — real directory entries `directory_page_paths` walked, or
/// archive entries `page_names_from` read out of a zip's already-parsed
/// central directory. Unlike `MAX_ENTRY_CAPACITY_HINT`'s `entry.size()`,
/// which one unchecked field can misstate arbitrarily, this count cannot be
/// inflated without the directory or archive actually holding that many
/// entries: reaching `u32::MAX` would take either that many real directory
/// entries or a zip whose central directory alone ran past 100 GB, the same
/// physical-limit argument `taiyaku-core::solve`'s `page_index` makes for a
/// page count. Panicking rather than clamping is deliberate for the same
/// reason `page_index` panics rather than clamps: a clamp here would report
/// a wrong page count for the edition, exactly the silently-wrong result a
/// clamp was rejected for elsewhere on this branch.
fn page_count(n: usize) -> u32 {
    u32::try_from(n).expect("page count exceeds u32::MAX")
}

/// The names of a member's pages, in reading order.
///
/// Read from a zip's central directory, a directory's listing or a RAR's entry
/// headers, so serving one page costs a page, not the volume; but listing a
/// solid RAR5 decodes every entry (O380).
///
/// A zip entry name that is not valid UTF-8 does not fail this: `zip`'s decode
/// cannot fail — a name that is valid UTF-8 is read as UTF-8 whatever the UTF-8
/// flag says, and any other bytes are mapped through codepage 437 — so a
/// mis-encoded entry is garbled, never refused, and the garbled name is what
/// comes back in this listing.
///
/// # Errors
///
/// For a directory, returns an error if `path`, or a directory nested under
/// it, cannot be listed. For an archive, returns an error if the file cannot
/// be opened, if its leading bytes identify a recognised-but-unsupported
/// container — 7-Zip, tar, RAR in a build without a RAR backend, or PDF in a
/// build without a PDF backend, named as such rather than reported as a
/// corrupt cbz — if it parses as neither a zip archive nor a RAR archive the
/// backend can list, or if it is a PDF that needs a password, does not parse,
/// or has no pages.
pub fn member_page_names<'a>(member: impl Into<MemberAt<'a>>) -> Result<Vec<String>, String> {
    let MemberAt { path, left_out } = member.into();
    if path.is_dir() {
        Ok(directory_page_paths(path, left_out)?
            .iter()
            .map(|p| {
                p.strip_prefix(path)
                    .unwrap_or(p)
                    .to_string_lossy()
                    .to_string()
            })
            .collect())
    } else {
        archive_page_names(path)
    }
}

/// The cover page of the member at `path`, if it has one.
///
/// Dispatches by the container bytes ([`crate::format::sniff`]) rather than
/// filename extension: a reflowable EPUB resolves its OPF or opening-page
/// raster cover (returning `Ok(None)` when none exists), while all other
/// containers return page 0 via [`member_page`].
///
/// # Errors
///
/// Returns an error if `path` cannot be sniffed or read, or if a non-EPUB
/// member has no page 0.
pub fn member_cover<'a>(member: impl Into<MemberAt<'a>>) -> Result<Option<Page>, String> {
    let member = member.into();
    match crate::format::sniff(member.path)? {
        Format::EpubReflow => crate::book::epub_cover(member.path),
        _ => member_page(member, 0).map(Some),
    }
}

/// One page, addressed by its index within the member.
///
/// The name comes back with the bytes because the caller cannot recover it:
/// `taiyaku-serve` needs the extension to say what it is serving, and asking
/// for the listing again to find out would read the archive twice.
///
/// A zip entry name that is not valid UTF-8 does not fail this either: `zip`'s
/// decode cannot fail — a name that is valid UTF-8 is read as UTF-8 whatever
/// the UTF-8 flag says, and any other bytes are mapped through codepage 437 —
/// so it comes back garbled rather than refused, at whatever `index` its
/// position in the natural-order sort gives it.
///
/// # Errors
///
/// Returns an error if `path` cannot be opened as a directory or an
/// archive — including a recognised-but-unsupported container such as
/// 7-Zip, tar, RAR in a build without a RAR backend, or PDF in a build
/// without a PDF backend, named as such, and a PDF refused as
/// [`member_page_names`] refuses one — if `index` is at or past the
/// member's page count (`"no page {index}"`), if the located page's bytes
/// cannot be read back: a directory entry removed or made unreadable since
/// listing, or an archive entry whose compressed data does not decode, or if
/// a PDF's page is refused alone: its images declare more pixels than the
/// cap, it nests what it draws too deeply to measure, or the backend cannot
/// read or draw it.
pub fn member_page<'a>(member: impl Into<MemberAt<'a>>, index: u32) -> Result<Page, String> {
    let MemberAt { path, left_out } = member.into();
    let i = index as usize;
    if path.is_dir() {
        let paths = crate::index_cache::dir_page_paths(path, left_out)?;
        let page = paths
            .get(i)
            .ok_or_else(|| format!("{}: no page {index}", path.display()))?;
        let bytes = std::fs::read(page).map_err(|e| format!("{}: {e}", page.display()))?;
        return Ok(Page {
            name: page
                .strip_prefix(path)
                .unwrap_or(page)
                .to_string_lossy()
                .to_string(),
            bytes,
        });
    }
    if let Some(held) = crate::index_cache::checkout_zip(path) {
        return zip_member_page(path, held, i);
    }
    match open_archive_stamped(path)? {
        (Archive::Zip(zip), stamp) => zip_member_page(
            path,
            HeldZip {
                stamp,
                zip,
                entries: None,
            },
            i,
        ),
        #[cfg(rar)]
        (Archive::Rar, _) => rar_member_page(path, i),
        #[cfg(pdf)]
        (Archive::Pdf(held), _) => held.page(path, i),
    }
}

/// Page `index` of the zip `held` holds open, listed from its own central
/// directory (or the index cached under its stamp), and the handle given
/// back to the pool after the read.
fn zip_member_page(path: &Path, held: HeldZip, index: usize) -> Result<Page, String> {
    let HeldZip {
        stamp,
        mut zip,
        entries,
    } = held;
    let entries =
        entries.unwrap_or_else(|| crate::index_cache::zip_page_entries(path, stamp, &zip));
    let (name, at) = entries
        .get(index)
        .ok_or_else(|| format!("{}: no page {index}", path.display()))?;
    let entry = zip
        .by_index(*at)
        .map_err(|e| format!("{}: {name}: {e}", path.display()))?;
    let page = read_entry(entry, path, name.clone())?;
    crate::index_cache::checkin_zip(path.to_path_buf(), stamp, zip, Some(entries));
    Ok(page)
}

/// One page of the archive at `path`, by the name [`member_page_names`]
/// listed it under, for a caller that keeps the listing: the entry is found
/// by that name, in a zip's central directory or a RAR's entry headers,
/// without sorting the pages again, and reads as [`member_page`] reads it at
/// the name's index.
///
/// # Errors
///
/// Returns an error if `path` cannot be opened as an archive — a directory
/// among them, whose pages only a listing finds — including a
/// recognised-but-unsupported container named as such, if it parses as
/// neither a zip archive nor a RAR archive the backend can list, if the
/// archive holds no entry of that name, or if its compressed data does not
/// decode.
pub fn archive_page(path: &Path, name: &str) -> Result<Page, String> {
    archive_page_in(path, name, None, None)
}

/// Read an image entry only from the ZIP identified by `expected`.
///
/// # Errors
///
/// Returns an error if the archive or entry cannot be read, or if the file
/// changes before or while the entry is read.
pub fn archive_page_at(path: &Path, name: &str, expected: FileStamp) -> Result<Page, String> {
    let page = archive_page_in(path, name, Some(expected), None)?;
    check_archive_stamp(path, FileStamp::of_path(path)?, Some(expected))?;
    Ok(page)
}

fn check_archive_stamp(
    path: &Path,
    stamp: FileStamp,
    expected: Option<FileStamp>,
) -> Result<(), String> {
    if expected.is_some_and(|expected| expected != stamp) {
        return Err(format!("{}: archive changed while reading", path.display()));
    }
    Ok(())
}

/// Read a stored or deflated ZIP member by the same name as [`archive_page`].
/// Both byte limits apply to compressed input and uncompressed output.
/// Charge `remaining` for the larger allowance before opening the member.
pub fn archive_page_bounded(
    path: &Path,
    name: &str,
    member_limit: u64,
    remaining: &mut u64,
) -> Option<Page> {
    archive_page_in(path, name, None, Some((member_limit, remaining))).ok()
}

fn archive_page_in(
    path: &Path,
    name: &str,
    expected: Option<FileStamp>,
    budget: Option<(u64, &mut u64)>,
) -> Result<Page, String> {
    let bounded = budget.is_some();
    if let Some(mut held) = crate::index_cache::checkout_zip(path) {
        check_archive_stamp(path, held.stamp, expected)?;
        let page = entry_page(&mut held.zip, path, name, budget);
        if bounded || page.is_ok() {
            crate::index_cache::checkin_zip(path.to_path_buf(), held.stamp, held.zip, held.entries);
        }
        return page;
    }
    match open_archive_stamped(path)? {
        (Archive::Zip(mut zip), stamp) => {
            check_archive_stamp(path, stamp, expected)?;
            let page = entry_page(&mut zip, path, name, budget);
            if bounded || page.is_ok() {
                crate::index_cache::checkin_zip(path.to_path_buf(), stamp, zip, None);
            }
            page
        }
        // List first so a cut or refused entry after the requested page still
        // refuses an ordinary RAR read, as it does a listing.
        #[cfg(rar)]
        (Archive::Rar, _) if expected.is_none() => {
            if bounded {
                return Err(format!("{}: not a ZIP archive", path.display()));
            }
            rar_entries(path)?;
            rar_page(path, name.to_string())
        }
        #[cfg(rar)]
        (Archive::Rar, _) => Err(format!("{}: expected a ZIP archive", path.display())),
        // A PDF's pages are drawn by number, and no entry is stored under a
        // name to read.
        #[cfg(pdf)]
        (Archive::Pdf(_), _) => Err(format!("{}: not a ZIP archive", path.display())),
    }
}

/// The entry `name` of `zip`, opened from `path`, read whole if within `budget`.
fn entry_page(
    zip: &mut zip::ZipArchive<BufReader<File>>,
    path: &Path,
    name: &str,
    budget: Option<(u64, &mut u64)>,
) -> Result<Page, String> {
    let zip_error = |e| format!("{}: {name}: {e}", path.display());
    let Some((member_limit, remaining)) = budget else {
        let entry = zip.by_name(name).map_err(zip_error)?;
        return read_entry(entry, path, name.to_string());
    };
    bounded_entry_page(zip, path, name, member_limit, remaining)
}

pub(crate) fn bounded_entry_page<R: Read + Seek>(
    zip: &mut zip::ZipArchive<R>,
    path: &Path,
    name: &str,
    member_limit: u64,
    remaining: &mut u64,
) -> Result<Page, String> {
    let zip_error = |e| format!("{}: {name}: {e}", path.display());
    let index = zip
        .index_for_name(name)
        .ok_or_else(|| zip_error(zip::result::ZipError::FileNotFound))?;
    let data = zip.by_index_data(index).map_err(zip_error)?;
    if !matches!(
        data.compression(),
        zip::CompressionMethod::Stored | zip::CompressionMethod::Deflated
    ) {
        return Err(format!(
            "{}: {name}: compression method unavailable for a bounded read",
            path.display()
        ));
    }
    let limit = member_limit.min(*remaining);
    let size = data.size();
    let compressed = data.compressed_size();
    if size >= limit || compressed > limit {
        return Err(format!(
            "{}: {name}: exceeds the read budget",
            path.display()
        ));
    }
    // Leave room for the EOF/CRC check within the cap, even if the archive
    // understates the size. Charge both sides of the read even on failure:
    // the ZIP reader takes at most the declared compressed size.
    let allowance = size + 1;
    *remaining -= allowance.max(compressed);
    let mut entry = zip.by_index(index).map_err(zip_error)?;
    let mut bytes = Vec::new();
    if let Err(why) = entry.by_ref().take(allowance).read_to_end(&mut bytes) {
        return Err(format!("{}: {name}: {why}", path.display()));
    }
    if bytes.len() as u64 != size {
        return Err(format!("{}: {name}: incorrect member size", path.display()));
    }
    Ok(Page {
        name: name.to_string(),
        bytes,
    })
}

/// `entry`, the page `name` of the archive at `path`, read whole.
pub(crate) fn read_entry(
    mut entry: zip::read::ZipFile<'_, BufReader<File>>,
    path: &Path,
    name: String,
) -> Result<Page, String> {
    // Same reasoning as `read_archive` above: `entry.size()` is unverified
    // archive metadata, clamped to `MAX_ENTRY_CAPACITY_HINT` so the hint it
    // drives is bounded by construction; `read_to_end` still grows the
    // buffer to fit the real size regardless. The clamp is what makes the
    // cast provably safe, so clippy verifies it rather than needing an
    // `#[expect]` to be told so.
    let hint = entry.size().min(MAX_ENTRY_CAPACITY_HINT) as usize;
    let mut bytes = Vec::with_capacity(hint);
    entry
        .read_to_end(&mut bytes)
        .map_err(|e| format!("{}: {name}: {e}", path.display()))?;
    Ok(Page { name, bytes })
}

/// The buffer a file is hashed through ([`member_digest_guarded`]), all its
/// hash holds of the file: an archive runs to hundreds of megabytes, and
/// several are hashed at once. The size archives are opened through
/// ([`ARCHIVE_BUFFER`]), so a file on a network share is not hashed in reads
/// smaller than it is listed in.
const HASH_BUFFER: usize = ARCHIVE_BUFFER;

/// Content hash of a member, so a reader can tell the archive was replaced.
///
/// Over the file for an archive, and over every page in order for a directory —
/// a directory has no single file to hash, and hashing the pages is what
/// actually identifies the content. A directory's pages are read and hashed
/// one at a time, each released before the next is read, so hashing a folder
/// holds one page's bytes and its list of paths at once, whatever its size.
/// An archive is read and hashed a buffer at a time ([`HASH_BUFFER`]).
///
/// [`member_digest_guarded`] with a guard that only reads.
///
/// # Errors
///
/// For a directory, returns an error if it, or a directory nested under it,
/// cannot be listed, or if one of its page files cannot be read back —
/// removed or made unreadable since listing. A directory that lists cleanly
/// but holds no pages is *not* an error here: it hashes to the digest of
/// nothing, because this reads pages directly rather than through
/// `read_member`'s emptiness check. For a single file, returns an error if
/// it cannot be read.
pub fn member_digest<'a>(member: impl Into<MemberAt<'a>>) -> Result<String, String> {
    member_digest_guarded(member, &mut |_, _, read| read())
}

/// What [`member_digest_guarded`] runs each of a folder's pages through: the
/// page's path, its size as the opened file gives it (`None` where the file
/// cannot say), and the read that takes its bytes, hashes them and drops them,
/// to be called once: a second call is an error. What the guard returns is the
/// page's result.
pub type PageGuard<'a> = dyn FnMut(&Path, Option<u64>, &mut dyn FnMut() -> Result<(), String>) -> Result<(), String>
    + 'a;

/// [`member_digest`], with each of a folder's pages read inside `guard`.
///
/// Each page is opened, and its size taken from the open file, before `guard`
/// is called; its bytes are read, hashed and dropped inside the read `guard`
/// is handed, so whatever `guard` holds around that read is held from before
/// the page's first byte is read until its buffer is gone, and let go before
/// the next page is opened. The pages, their order, the digest and the errors
/// are [`member_digest`]'s. A single file is hashed with no call to `guard`:
/// its hash holds one buffer ([`HASH_BUFFER`]), which needs no bounding.
///
/// # Errors
///
/// As [`member_digest`], and whatever `guard` returns for a page; a page
/// `guard` returns from without reading is an error, since its bytes would be
/// missing from the digest.
pub fn member_digest_guarded<'a>(
    member: impl Into<MemberAt<'a>>,
    guard: &mut PageGuard<'_>,
) -> Result<String, String> {
    use sha2::{Digest, Sha256};
    let MemberAt { path, left_out } = member.into();
    let mut hasher = Sha256::new();
    if path.is_dir() {
        for page in directory_page_paths(path, left_out)? {
            let failed = |e: std::io::Error| format!("{}: {e}", page.display());
            let mut file = File::open(&page).map_err(failed)?;
            let size = file.metadata().ok().map(|meta| meta.len());
            let mut read = false;
            guard(&page, size, &mut || {
                if read {
                    return Err(format!("{}: read twice by its guard", page.display()));
                }
                let mut bytes = Vec::new();
                // Sized from the size the file gave, as `std::fs::read` sizes
                // its buffer.
                if let Some(size) = size.and_then(|size| usize::try_from(size).ok()) {
                    let _ = bytes.try_reserve_exact(size);
                }
                file.read_to_end(&mut bytes).map_err(failed)?;
                hasher.update(&bytes);
                drop(bytes);
                read = true;
                Ok(())
            })?;
            if !read {
                return Err(format!("{}: its guard did not read it", page.display()));
            }
        }
    } else {
        let failed = |e: std::io::Error| format!("{}: {e}", path.display());
        let mut file = File::open(path).map_err(failed)?;
        let mut buffer = vec![0; HASH_BUFFER];
        loop {
            match file.read(&mut buffer) {
                Ok(0) => break,
                Ok(read) => hasher.update(&buffer[..read]),
                // Read again, as `std::fs::read` does.
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                Err(e) => return Err(failed(e)),
            }
        }
    }
    Ok(hasher.finalize().iter().fold(String::new(), |mut hex, b| {
        let _ = write!(hex, "{b:02x}");
        hex
    }))
}

/// How many pages a member holds, from its listing ([`member_page_names`]).
///
/// A zip entry name that is not valid UTF-8 does not fail this: `zip`'s decode
/// cannot fail — a name that is valid UTF-8 is read as UTF-8 whatever the UTF-8
/// flag says, and any other bytes are mapped through codepage 437 — so a
/// mis-encoded entry is garbled, never refused, and if its extension still
/// matches, it still counts toward the total.
///
/// # Errors
///
/// Returns an error if the member cannot be listed — the same conditions as
/// `member_page_names`: an unreadable directory, an unopenable archive, a
/// recognised-but-unsupported container named as such, or an archive that
/// does not parse. If the member opens and lists fine but holds no entry
/// this crate reads as a page, returns `read_member`'s error for it, which —
/// for a directory — names the extensions found instead, so a `.webp`-only
/// release reads differently from an empty one.
pub fn member_pages(path: &Path) -> Result<u32, String> {
    let names = member_page_names(path)?;
    if names.is_empty() {
        // A member that opened fine and holds nothing taiyaku reads as a page.
        // `read_member` is the only place that names what it held instead, so
        // borrow its diagnostic rather than reporting a bare zero. A container
        // taiyaku cannot open at all is named by `open_archive` above, before
        // this line is reached.
        read_member(path)?;
    }
    Ok(page_count(names.len()))
}

/// Why [`count_member`] gave no count.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CountFailure {
    /// The member is the cause, as with any member that does not read: a
    /// scan stores it as uncounted.
    Unreadable(String),
    /// The machine may be the cause, not the member: a PDF whose reader ran
    /// out of time or stopped while it opened the file or read its layout,
    /// or that changed while it did. A scan tries it again next time.
    TryLater(String),
}

impl CountFailure {
    /// The sentence a reader is told.
    #[must_use]
    pub fn message(&self) -> &str {
        match self {
            Self::Unreadable(message) | Self::TryLater(message) => message,
        }
    }
}

#[cfg(pdf)]
impl From<crate::pdf::process::OpenFailure> for CountFailure {
    fn from(failure: crate::pdf::process::OpenFailure) -> Self {
        use crate::pdf::process::OpenFailure;
        match failure {
            OpenFailure::Unreadable(sentence) => Self::Unreadable(sentence),
            OpenFailure::TryLater(sentence) => Self::TryLater(sentence),
        }
    }
}

/// How a PDF member's pages are laid out, read with its count (spec §8): what
/// a work's reading direction and an edition's spreads are decided from,
/// without opening the file again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemberLayout {
    /// Whether the file declares it reads right to left: its catalog's
    /// `/ViewerPreferences` `/Direction` is `/R2L`.
    pub declares_right_to_left: bool,
    /// Each page's box, in order, as width and height in hundredths of a
    /// point, rounded and at least 1: its `CropBox` within its `MediaBox`,
    /// turned by its `/Rotate`, so a page is as wide as it is shown.
    pub page_boxes: Vec<(u32, u32)>,
}

/// Each page's drawn width and height, with the count.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PageSizes {
    /// Not measured here: a PDF, whose layout holds its boxes.
    InLayout,
    /// One per page, in page order; `None` where the header does not read.
    Read(Vec<Option<(u32, u32)>>),
    /// The system failed a read, or the file changed under it: the cause. The
    /// next read may give the sizes; the count stands.
    TryLater(String),
}

/// A member's page count, as [`count_member`] gives it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Counted {
    pub pages: u32,
    /// A PDF's layout, read with its count; `None` for any other member.
    pub layout: Option<MemberLayout>,
    pub page_sizes: PageSizes,
}

/// A member's page count, as [`member_pages`] gives it, telling a member
/// that does not read from one that may read later: the count a scan
/// stores; with a PDF's layout, or the size of each of an archive's pages. A
/// PDF is counted, and its layout read, by one helper process (O862), which
/// may run out of time or stop while it opens the file because the machine is
/// busy.
///
/// Sizes that do not read never cost the count. Only an archive is measured: a
/// directory, which a scan's walk counts, gives `PageSizes::TryLater`.
///
/// # Errors
///
/// [`CountFailure::TryLater`] for a PDF whose helper ran out of time or
/// stopped while it opened the file or read its layout, or that changed
/// while it did; and [`CountFailure::Unreadable`] for any other member that
/// gives no count, with `member_pages`' error for it.
pub fn count_member(path: &Path) -> Result<Counted, CountFailure> {
    #[cfg(pdf)]
    if let Some(stamp) = pdf_stamp(path) {
        return crate::pdf::count(path, stamp)
            .map(|(pages, layout)| Counted {
                pages: page_count(pages),
                layout: Some(layout),
                page_sizes: PageSizes::InLayout,
            })
            .map_err(CountFailure::from);
    }
    let pages = member_pages(path).map_err(CountFailure::Unreadable)?;
    let page_sizes = match archive_page_sizes(path) {
        Ok(sizes) if page_count(sizes.len()) == pages => PageSizes::Read(sizes),
        Ok(sizes) => PageSizes::TryLater(format!(
            "{}: changed while taiyaku counted it: {pages} pages listed and {} measured",
            path.display(),
            sizes.len()
        )),
        Err(cause) => PageSizes::TryLater(cause),
    };
    Ok(Counted {
        pages,
        layout: None,
        page_sizes,
    })
}

/// A member's page count, as [`count_member`] gives it, without a PDF's
/// layout or an archive's page sizes.
///
/// # Errors
///
/// As [`count_member`].
pub fn count_member_pages(path: &Path) -> Result<u32, CountFailure> {
    count_member(path).map(|counted| counted.pages)
}

/// The stamp of the file at `path` where its first bytes are a PDF's, taken
/// from the handle they were read through, as [`archive_of`] takes one;
/// `None` for anything else, which [`member_pages`] then names.
#[cfg(pdf)]
fn pdf_stamp(path: &Path) -> Option<FileStamp> {
    let mut file = File::open(path).ok()?;
    let stamp = FileStamp::of_file(&file).ok()?;
    let format = refuse_unsupported_container(&mut file, path).ok()?;
    (format == Format::Pdf).then_some(stamp)
}

/// The uncompressed byte size of each of a member's pages, in reading order,
/// from its listing ([`member_page_names`]).
///
/// Directory pages are sized from their metadata and archive entries from the
/// zip central directory or the RAR entry headers, which record the
/// uncompressed size. Uncompressed on both sides deliberately: a directory of
/// loose images and a `.cbz` of the same scan then produce the same list, and
/// seeing through packaging is the whole job of the signature this feeds.
///
/// A listing, not a read (a solid RAR5 aside) — the property that lets an
/// inventory run over a storage server and decide what is worth copying.
///
/// A zip entry name that is not valid UTF-8 does not fail this: `zip`'s decode
/// cannot fail — a name that is valid UTF-8 is read as UTF-8 whatever the UTF-8
/// flag says, and any other bytes are mapped through codepage 437 — so a
/// mis-encoded entry is garbled, never refused, and its size is still listed at
/// the position the garbled name sorts to.
///
/// # Errors
///
/// For a directory, returns an error if it, or a directory nested under it,
/// cannot be listed, or if a page file's metadata cannot be read — removed
/// or made unreadable since listing. For an archive, returns an error if it
/// cannot be opened, if its leading bytes identify a recognised-but-
/// unsupported container — 7-Zip, tar, RAR in a build without a RAR
/// backend, or PDF in a build without a PDF backend, named as such — if it
/// parses as neither a zip archive nor a RAR archive the backend can list, or
/// if a listed entry cannot be looked up again by name. Every PDF is refused:
/// its pages are drawn, not stored, so none has a stored size to sign.
pub fn member_page_sizes<'a>(member: impl Into<MemberAt<'a>>) -> Result<Vec<u64>, String> {
    let MemberAt { path, left_out } = member.into();
    if path.is_dir() {
        return directory_page_paths(path, left_out)?
            .iter()
            .map(|page| {
                std::fs::metadata(page)
                    .map(|meta| meta.len())
                    .map_err(|e| format!("{}: {e}", page.display()))
            })
            .collect();
    }
    let mut zip = match open_archive(path)? {
        Archive::Zip(zip) => zip,
        #[cfg(rar)]
        Archive::Rar => {
            let (pages, _) = rar_pages(path)?;
            return Ok(pages.iter().map(|page| page.size).collect());
        }
        // A drawn page has no size until it is drawn, and a list of drawn
        // sizes would sign nothing a zip of the same pages could match.
        #[cfg(pdf)]
        Archive::Pdf(_) => {
            return Err(format!(
                "{}: a PDF's pages have no stored size to sign",
                path.display()
            ));
        }
    };
    let names = page_names_from(&zip);
    names
        .iter()
        .map(|name| {
            zip.by_name(name)
                .map(|entry| entry.size())
                .map_err(|e| format!("{}: {name}: {e}", path.display()))
        })
        .collect()
}

/// One page entry, described without decoding it where its container allows.
///
/// The triple a `STORE` zip's local header needs, and the reason this exists
/// beside `member_page_names` and `member_page_sizes` rather than replacing
/// them: those two are listings, and this one hashes. A **zip**'s three come
/// out of its central directory and a **RAR**'s out of its entry headers, but
/// listing a solid RAR decodes every entry, and a RAR page whose header gives a
/// BLAKE2 hash and no CRC32 is read to compute one. A **directory** has no crc
/// anywhere, so each of its pages is read once. Spec C2 §4 records why that
/// beat data descriptors, and why folding the listings onto this would regress.
///
/// `size` is the **uncompressed** size on both sides, which is what a `STORE`
/// output writes and what makes a directory of loose images and a `.cbz` of the
/// same scan produce the same list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PageEntry {
    pub name: String,
    pub size: u64,
    pub crc32: u32,
}

/// One directory page, described and read together: the member-relative
/// name, the entry built from the bytes actually read, and those bytes
/// themselves.
///
/// Shared by `member_page_entries` and `for_each_member_page`'s directory
/// branches. Not shared with `member_page_names`, `member_page_sizes` or
/// `member_pages` — those three are deliberately separate listings that never
/// read a page's bytes, and folding them in here would cost every scanner call
/// a read it does not need.
fn directory_page_entry(member: &Path, page: &Path) -> Result<(PageEntry, Vec<u8>), String> {
    let name = page
        .strip_prefix(member)
        .unwrap_or(page)
        .to_string_lossy()
        .to_string();
    // Read rather than `metadata` + read: the size that goes into the header
    // and the bytes that were hashed then provably come from the same read,
    // where a stat first would leave a window in which the file changed size
    // between the two.
    let bytes = std::fs::read(page).map_err(|e| format!("{}: {e}", page.display()))?;
    let entry = PageEntry {
        name,
        size: bytes.len() as u64,
        crc32: crc32fast::hash(&bytes),
    };
    Ok((entry, bytes))
}

/// Every page of a member, described in reading order.
///
/// The name is the same one `member_page_names` reports — whole path relative
/// to the member for a directory, the bare entry name for an archive — and a
/// zip entry name not valid UTF-8 arrives garbled rather than refused, for
/// the reason that function's doc comment gives.
///
/// # Errors
///
/// For a directory, returns an error if it, or a directory nested under it,
/// cannot be listed, or if a page cannot be read back — removed or made
/// unreadable since listing. For an archive, returns an error if it cannot be
/// opened, if its leading bytes identify a recognised-but-unsupported
/// container — 7-Zip, tar, RAR in a build without a RAR backend, or PDF in a
/// build without a PDF backend, named as such — if it parses as neither a zip
/// archive nor a RAR archive the backend can list, if a listed zip entry
/// cannot be looked up again by name, or if a RAR page whose header declares
/// no CRC32 cannot be read or does not match the BLAKE2 hash it declares in
/// its place. A PDF's pages are drawn to be described, so a PDF is refused
/// as [`member_page`] refuses the file, or at the first page it refuses.
pub fn member_page_entries<'a>(member: impl Into<MemberAt<'a>>) -> Result<Vec<PageEntry>, String> {
    let MemberAt { path, left_out } = member.into();
    if path.is_dir() {
        return directory_page_paths(path, left_out)?
            .iter()
            .map(|page| directory_page_entry(path, page).map(|(entry, _bytes)| entry))
            .collect();
    }
    let mut zip = match open_archive(path)? {
        Archive::Zip(zip) => zip,
        #[cfg(rar)]
        Archive::Rar => return rar_page_entries(path),
        #[cfg(pdf)]
        Archive::Pdf(held) => {
            return (0..held.page_count())
                .map(|index| held.page(path, index).map(|page| drawn_page_entry(&page)))
                .collect();
        }
    };
    let names = page_names_from(&zip);
    names
        .iter()
        .map(|name| {
            let entry = zip
                .by_name(name)
                .map_err(|e| format!("{}: {name}: {e}", path.display()))?;
            Ok(PageEntry {
                name: name.clone(),
                size: entry.size(),
                crc32: entry.crc32(),
            })
        })
        .collect()
}

/// A page-visiting closure: one page's entry and bytes in, an early-stop
/// decision out. Named so `for_each_member_page`'s signature reads as a type
/// rather than as the unnamed `dyn FnMut(...)` clippy flags as too complex to
/// inline — the same fix `taiyaku-cli::duplicates::Fingerprint` uses for the
/// identical complaint on an identically-shaped closure type.
type PageVisitor<'a> = dyn FnMut(&PageEntry, &[u8]) -> Result<(), String> + 'a;

/// Every page of a member, handed to `f` one at a time, in reading order.
///
/// **One page in memory at a time, and one archive open for a zip.** A RAR is
/// opened twice, or once more per page where it does not store its pages in
/// reading order, and holds more than one page's bytes only for an entry a
/// later file reference or hard link reads: each is kept until its last
/// reference has passed, whether or not that reference is a page.
/// `member_page` opens per index, right for a route serving one page and
/// wrong for a download reading two hundred of them: this is that loop with
/// the open hoisted out. `read_edition` holds *every* page.
///
/// The `PageEntry` travels with the bytes so a caller that planned an output
/// from `member_page_entries` can check that the member still matches as it
/// streams, on both `size` and `crc32`. A lying crc32 fails inside the read, as
/// `zip`'s `Crc32Reader` checks it. The `size` is, for an archive, the byte
/// count the read produced, not the declared one `member_page_entries` takes
/// from the listing, since a zip entry that declares more than it holds reads
/// back whole with a good crc32: the plan and the stream then disagree on
/// `size`, and the caller can refuse an archive replaced or corrupted
/// mid-download rather than send a file whose local header states a length its
/// payload does not have.
///
/// **`f`'s `Err` stops the walk on the spot** and is returned unchanged. A
/// client that hung up must not cost the rest of the volume.
///
/// # Errors
///
/// The errors of [`member_page_entries`], plus whatever `f` returns, plus — for
/// an archive — an entry that does not decode or runs past its declared size.
pub fn for_each_member_page<'a>(
    member: impl Into<MemberAt<'a>>,
    f: &mut PageVisitor<'_>,
) -> Result<(), String> {
    let MemberAt { path, left_out } = member.into();
    if path.is_dir() {
        for page in directory_page_paths(path, left_out)? {
            let (entry, bytes) = directory_page_entry(path, &page)?;
            f(&entry, &bytes)?;
        }
        return Ok(());
    }

    let mut zip = match open_archive(path)? {
        Archive::Zip(zip) => zip,
        #[cfg(rar)]
        Archive::Rar => return rar_for_each_page(path, f),
        #[cfg(pdf)]
        Archive::Pdf(held) => {
            for index in 0..held.page_count() {
                let page = held.page(path, index)?;
                f(&drawn_page_entry(&page), &page.bytes)?;
            }
            return Ok(());
        }
    };
    let names = page_names_from(&zip);
    for name in names {
        let mut handle = zip
            .by_name(&name)
            .map_err(|e| format!("{}: {name}: {e}", path.display()))?;
        // crc32 is read now but not trusted yet: `read_to_end` below validates
        // it against the real bytes (`zip`'s `Crc32Reader`) and errors on a
        // mismatch, so by the time `f` sees it, it is proven rather than
        // merely declared.
        let crc32 = handle.crc32();
        // `size()` is unverified archive metadata — see
        // `MAX_ENTRY_CAPACITY_HINT`'s doc comment — so it drives a bounded
        // hint here, never the entry `f` receives. `read_to_end` grows the
        // buffer to the real size regardless of what was reserved.
        let hint = handle.size().min(MAX_ENTRY_CAPACITY_HINT) as usize;
        let mut bytes = Vec::with_capacity(hint);
        handle
            .read_to_end(&mut bytes)
            .map_err(|e| format!("{}: {name}: {e}", path.display()))?;
        drop(handle);
        // Built from the bytes just read, not `handle.size()`'s declared
        // figure — see this function's doc comment for why the two must be
        // able to disagree.
        let entry = PageEntry {
            name: name.clone(),
            size: bytes.len() as u64,
            crc32,
        };
        f(&entry, &bytes)?;
    }
    Ok(())
}

/// One named entry's raw bytes, read directly rather than filtered through
/// `is_page_name` — for a member's metadata, `ComicInfo.xml` above all, which
/// `page_names_from` deliberately excludes from the page sequence and which no
/// page-reading function in this module can see.
///
/// Matched case-insensitively and only at the member's own level — an archive
/// entry's bare name, or a directory's direct child — since that is where
/// every `ComicInfo.xml` this crate has read sits: beside the pages, never
/// nested under them the way `directory_page_paths` walks to find images.
///
/// `Ok(None)`, never an error, means the member holds no entry of that name —
/// the common case, since most members carry no `ComicInfo.xml` at all, and
/// that absence is not a failure to read them.
///
/// # Errors
///
/// For a directory, returns an error if it cannot be listed, or if the
/// matched entry cannot be read back. For an archive, returns an error if it
/// cannot be opened, if its leading bytes identify a recognised-but-
/// unsupported container — 7-Zip, tar, or RAR in a build without a RAR
/// backend, named as such rather than reported as a corrupt cbz — if it parses
/// as neither a zip archive nor a RAR archive the backend can list, or if the
/// matched entry cannot be read back.
pub fn member_entry(path: &Path, name: &str) -> Result<Option<Vec<u8>>, String> {
    if path.is_dir() {
        let dir = std::fs::read_dir(path).map_err(|e| format!("{}: {e}", path.display()))?;
        for entry in dir {
            let entry = entry.map_err(|e| format!("{}: {e}", path.display()))?;
            let matches = entry
                .file_name()
                .to_string_lossy()
                .eq_ignore_ascii_case(name);
            if matches && entry.path().is_file() {
                let bytes = std::fs::read(entry.path())
                    .map_err(|e| format!("{}: {e}", entry.path().display()))?;
                return Ok(Some(bytes));
            }
        }
        return Ok(None);
    }
    // A PDF holds no entry beside its pages. Opening one may start a helper
    // that parses the whole file, for an answer its leading bytes give.
    #[cfg(pdf)]
    if pdf_stamp(path).is_some() {
        return Ok(None);
    }

    let mut zip = match open_archive(path)? {
        Archive::Zip(zip) => zip,
        #[cfg(rar)]
        Archive::Rar => {
            let matched = rar_entries(path)?
                .into_iter()
                .find(|entry| entry.readable && entry.name.eq_ignore_ascii_case(name));
            return matched
                .map(|entry| backend().read(path, &entry.name))
                .transpose();
        }
        // A PDF holds no entries beside its pages.
        #[cfg(pdf)]
        Archive::Pdf(_) => return Ok(None),
    };
    let Some(matched) = entry_named(&mut zip, name) else {
        return Ok(None);
    };
    let mut entry = zip
        .by_name(&matched)
        .map_err(|e| format!("{}: {matched}: {e}", path.display()))?;
    // Same reasoning as `read_archive` and `member_page` above: `entry.size()`
    // is unverified archive metadata, clamped to `MAX_ENTRY_CAPACITY_HINT` so
    // the hint it drives is bounded by construction.
    let hint = entry.size().min(MAX_ENTRY_CAPACITY_HINT) as usize;
    let mut bytes = Vec::with_capacity(hint);
    entry
        .read_to_end(&mut bytes)
        .map_err(|e| format!("{}: {matched}: {e}", path.display()))?;
    Ok(Some(bytes))
}

/// The name, as the archive spells it, of its first file entry named `name`
/// in any ASCII case that `zip` opens.
///
/// Names are matched in the central directory the open already parsed, as
/// [`page_entries_from`] lists from it, and only an entry of the name is
/// opened: `by_index` seeks to an entry's local header, a round trip on a
/// network share for each page ahead of a volume's `ComicInfo.xml`.
fn entry_named<R: Read + Seek>(zip: &mut zip::ZipArchive<R>, name: &str) -> Option<String> {
    (0..zip.len()).find_map(|i| {
        let entry = zip.by_index_data(i).ok()?;
        let entry_name = entry.name().ok()?;
        let named = (entry.is_file() && entry_name.eq_ignore_ascii_case(name))
            .then(|| entry_name.into_owned())?;
        // One `zip` will not open (locked, in a method it cannot decode, its
        // local header damaged) is passed over for the next of the name.
        zip.by_index(i).is_ok().then_some(named)
    })
}

/// The file entries of a member that are neither a page nor a companion, in
/// natural order: a page in a format this crate does not read, an entry `zip`
/// will not open, a file of a type it does not know. Each is something a later
/// reader may read, so a file holding one has not been read whole.
///
/// A companion is a resource fork or dotfile the listing skips, or a file of a
/// type in [`COMPANION_EXTENSIONS`], at any depth. Each comes back named as
/// [`member_page_names`] names a page: an archive entry's name, a directory
/// file's path under the member.
///
/// # Errors
///
/// As [`member_page_names`]: a directory that cannot be listed, or an archive
/// that cannot be opened, is a container this crate does not read, or parses
/// as neither a zip archive nor a RAR archive the backend can list.
pub fn member_unread_entries<'a>(member: impl Into<MemberAt<'a>>) -> Result<Vec<String>, String> {
    let MemberAt { path, left_out } = member.into();
    let mut unread: Vec<String> = if path.is_dir() {
        directory_files(path, left_out)?
            .iter()
            .filter(|file| !is_page_name(&file.to_string_lossy()))
            .map(|file| {
                file.strip_prefix(path)
                    .unwrap_or(file)
                    .to_string_lossy()
                    .to_string()
            })
            .filter(|name| !is_companion(name))
            .collect()
    } else {
        match open_archive(path)? {
            Archive::Zip(zip) => {
                let pages: HashSet<String> = page_names_from(&zip).into_iter().collect();
                (0..zip.len())
                    .filter_map(|i| {
                        let entry = zip.by_index_data(i).ok()?;
                        let name = entry.name().ok()?.into_owned();
                        (entry.is_file() && !pages.contains(&name) && !is_companion(&name))
                            .then_some(name)
                    })
                    .collect()
            }
            #[cfg(rar)]
            Archive::Rar => rar_unread_entries(path)?,
            // A PDF is read whole: every page is drawn, and nothing beside
            // them waits for a later reader.
            #[cfg(pdf)]
            Archive::Pdf(_) => Vec::new(),
        }
    };
    unread.sort_by(|a, b| natural_cmp(a, b));
    Ok(unread)
}

/// A drawn page's entry, sized and checksummed from the bytes drawn, which
/// the same page draws the same each time.
#[cfg(pdf)]
fn drawn_page_entry(page: &Page) -> PageEntry {
    PageEntry {
        name: page.name.clone(),
        size: page.bytes.len() as u64,
        crc32: crc32fast::hash(&page.bytes),
    }
}

/// The types, in lower case, of the files a release carries beside its pages
/// that are not images; `ComicInfo.xml`, `Thumbs.db` and `desktop.ini` are
/// among them by type. An image type the reader cannot decode yet stays out,
/// so a file holding one is partial and read again once the reader learns it.
const COMPANION_EXTENSIONS: &[&str] = &[
    "txt", "nfo", "url", "sfv", "md5", "sha1", "xml", "json", "htm", "html", "md", "rtf", "ini",
    "db", "ds_store",
];

/// Whether an entry is one a member carries beside its pages that the reader
/// knows is not a page.
fn is_companion(name: &str) -> bool {
    is_fork_or_dotfile(name)
        || Path::new(name)
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| COMPANION_EXTENSIONS.contains(&e.to_ascii_lowercase().as_str()))
}

/// Every entry of a RAR, held to [`rar_listing_holds`].
#[cfg(rar)]
fn rar_entries(path: &Path) -> Result<Vec<crate::rar::Entry>, String> {
    let entries = backend().entries(path)?;
    rar_listing_holds(path, &entries)?;
    Ok(entries)
}

/// Refuses a RAR listing that holds no entries, since libarchive lists a file
/// cut short after its signature as an empty archive, and one where two
/// regular files share a name, since a read by name hands over the first one's
/// bytes for either.
#[cfg(rar)]
fn rar_listing_holds(path: &Path, entries: &[crate::rar::Entry]) -> Result<(), String> {
    if entries.is_empty() {
        return Err(format!(
            "{}: not a readable RAR archive: no entries",
            path.display()
        ));
    }
    let mut names = std::collections::HashSet::new();
    let repeated = entries
        .iter()
        .filter(|entry| entry.readable)
        .find(|entry| !names.insert(entry.name.as_str()));
    if let Some(entry) = repeated {
        return Err(format!(
            "{}: not a readable RAR archive: two entries are named `{}`",
            path.display(),
            entry.name
        ));
    }
    Ok(())
}

/// The positions in `entries` of a RAR's pages, in reading order, by the rules
/// a zip's follow.
#[cfg(rar)]
fn rar_page_positions(entries: &[crate::rar::Entry]) -> Vec<usize> {
    let mut pages: Vec<usize> = (0..entries.len())
        .filter(|&at| entries[at].readable && is_listed_page(&entries[at].name))
        .collect();
    // Stable, so pages of names the order takes as equal keep archive order.
    pages.sort_by(|&a, &b| natural_cmp(&entries[a].name, &entries[b].name));
    pages
}

/// A RAR's page entries in reading order, and whether the archive already
/// stores them in that order.
#[cfg(rar)]
fn rar_pages(path: &Path) -> Result<(Vec<crate::rar::Entry>, bool), String> {
    let entries = rar_entries(path)?;
    let positions = rar_page_positions(&entries);
    let stored_in_order = positions.is_sorted();
    let pages = positions
        .into_iter()
        .map(|at| entries[at].clone())
        .collect();
    Ok((pages, stored_in_order))
}

/// One page of a RAR, by its index in reading order. Listed and read through
/// one open of the file, so that a file renamed over `path` between the two
/// cannot hand over another archive's page at that index (O384).
#[cfg(rar)]
fn rar_member_page(path: &Path, index: usize) -> Result<Page, String> {
    let no_page = || format!("{}: no page {index}", path.display());
    let mut name = None;
    let bytes = backend().read_listed(path, &mut |entries| {
        rar_listing_holds(path, entries)?;
        let at = *rar_page_positions(entries).get(index).ok_or_else(no_page)?;
        name = Some(entries[at].name.clone());
        Ok(at)
    })?;
    Ok(Page {
        name: name.ok_or_else(no_page)?,
        bytes,
    })
}

/// A RAR's regular files that are neither a page nor a companion.
#[cfg(rar)]
fn rar_unread_entries(path: &Path) -> Result<Vec<String>, String> {
    Ok(rar_entries(path)?
        .into_iter()
        .filter(|entry| {
            entry.readable && !is_listed_page(&entry.name) && !is_companion(&entry.name)
        })
        .map(|entry| entry.name)
        .collect())
}

/// The names of a RAR's pages, in reading order.
#[cfg(rar)]
fn rar_page_names(path: &Path) -> Result<Vec<String>, String> {
    let (pages, _) = rar_pages(path)?;
    Ok(pages.into_iter().map(|page| page.name).collect())
}

#[cfg(rar)]
fn rar_page(path: &Path, name: String) -> Result<Page, String> {
    let bytes = backend().read(path, &name)?;
    Ok(Page { name, bytes })
}

/// Described from the bytes the backend handed over, which it has held to the
/// size and the CRC32 or BLAKE2 hash their header declares, so a stream
/// checked against [`member_page_entries`]' plan is checked on the bytes it
/// sends. A page whose header declares a BLAKE2 hash and no CRC32 has only
/// its bytes to give one.
#[cfg(rar)]
fn rar_page_entry(name: &str, bytes: &[u8]) -> PageEntry {
    PageEntry {
        name: name.to_owned(),
        size: bytes.len() as u64,
        crc32: crc32fast::hash(bytes),
    }
}

/// A RAR's pages described from their headers, which declare the size and the
/// CRC32 a whole read of each meets, a reference's being its target's (plan
/// D7), so a generated download can plan before it sends a byte. Only a page
/// whose header declares a BLAKE2 hash and no CRC32 is read for its bytes, but
/// the listing decodes a solid archive whole, as does the visit for such a
/// page. A page damaged on disk is refused when the download reads it, as a
/// zip's is, or here: by a solid archive's listing, or by the read of a page
/// held to its BLAKE2 hash.
#[cfg(rar)]
fn rar_page_entries(path: &Path) -> Result<Vec<PageEntry>, String> {
    let (pages, _) = rar_pages(path)?;
    let unchecked: Vec<String> = pages
        .iter()
        .filter(|page| page.crc.is_none())
        .map(|page| page.name.clone())
        .collect();
    // An empty visit still decodes every entry of a solid archive.
    let hashed = if unchecked.is_empty() {
        Vec::new()
    } else {
        rar_visit_keeping(path, &unchecked, rar_page_entry)?
    };
    let mut hashed = hashed.into_iter();
    pages
        .into_iter()
        .map(|page| match page.crc {
            Some(crc32) => Ok(PageEntry {
                name: page.name,
                size: page.size,
                crc32,
            }),
            None => hashed
                .next()
                .ok_or_else(|| format!("{}: {}: not read", path.display(), page.name)),
        })
        .collect()
}

/// What `keep` makes of each page in `names`, from one visit, in the order of
/// `names`. A page the visit never handed over is an error.
#[cfg(rar)]
fn rar_visit_keeping<T>(
    path: &Path,
    names: &[String],
    keep: impl Fn(&str, &[u8]) -> T,
) -> Result<Vec<T>, String> {
    let wanted: std::collections::HashSet<&str> = names.iter().map(String::as_str).collect();
    let mut kept = std::collections::HashMap::new();
    backend().visit(path, &|name| wanted.contains(name), &mut |name, bytes| {
        kept.entry(name.to_owned())
            .or_insert_with(|| keep(name, bytes));
        Ok(())
    })?;
    names
        .iter()
        .map(|name| {
            kept.remove(name)
                .ok_or_else(|| format!("{}: {name}: not read", path.display()))
        })
        .collect()
}

#[cfg(rar)]
fn rar_for_each_page(path: &Path, f: &mut PageVisitor<'_>) -> Result<(), String> {
    let (pages, stored_in_order) = rar_pages(path)?;
    // Either way one page is in memory at a time, besides what a later
    // reference reads. A visit decodes each page once, but hands them over in
    // archive order; a read per name keeps the reading order, and in a solid
    // archive decodes every entry before it.
    if stored_in_order {
        let wanted: std::collections::HashSet<&str> =
            pages.iter().map(|page| page.name.as_str()).collect();
        let mut handed = 0;
        backend().visit(path, &|name| wanted.contains(name), &mut |name, bytes| {
            handed += 1;
            f(&rar_page_entry(name, bytes), bytes)
        })?;
        return match pages.get(handed) {
            Some(page) => Err(format!("{}: {}: not read", path.display(), page.name)),
            None => Ok(()),
        };
    }
    for page in pages {
        let bytes = backend().read(path, &page.name)?;
        f(&rar_page_entry(&page.name, &bytes), &bytes)?;
    }
    Ok(())
}

/// Each page of the RAR at `path`, in archive order, handed to `f` with its
/// bytes or with `None` where they do not decode, through
/// [`Backend::visit_decoding`](crate::rar::Backend::visit_decoding); and the
/// names of those pages in reading order. A page the visit never hands over is
/// an error.
#[cfg(rar)]
pub(crate) fn rar_for_each_decoded_page(
    path: &Path,
    f: &mut crate::rar::DecodingVisitor<'_>,
) -> Result<Vec<String>, String> {
    let names = rar_page_names(path)?;
    let wanted: std::collections::HashSet<&str> = names.iter().map(String::as_str).collect();
    let mut handed = std::collections::HashSet::new();
    backend().visit_decoding(path, &|name| wanted.contains(name), &mut |name, bytes| {
        handed.insert(name.to_owned());
        f(name, bytes)
    })?;
    match names.iter().find(|name| !handed.contains(*name)) {
        Some(name) => Err(format!("{}: {name}: not read", path.display())),
        None => Ok(names),
    }
}

#[cfg(test)]
mod tests;

#[cfg(all(test, rar))]
mod rar_tests;
