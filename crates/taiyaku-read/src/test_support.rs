//! Helpers for tests in this crate and, through the `test-support` feature,
//! in crates that depend on it.
//!
//! **Why a feature rather than a copy in each crate.** O104's strace harness
//! is needed by `atomic`'s tests here and by `stamp`'s in `taiyaku-library`,
//! and a second copy of a log parser is a second place for the two to drift
//! apart — one of them silently matching nothing. `taiyaku-library` enables
//! the feature only under `[dev-dependencies]`, so it is compiled into that
//! crate's test builds and any `--all-features` build, and into no binary
//! this workspace ships. The file name is the one the coverage report and
//! `.cargo/mutants.toml` exclude.
//!
//! [`TempDir`] is here for the same reason, and for every crate with tests
//! rather than two: `taiyaku-library`, `taiyaku-serve` and `taiyaku-cli` enable
//! the feature the same way. O117 is why it exists — see its own doc.

use std::path::{Path, PathBuf};

/// One call from a strace log, reduced to what O104's ordering needs.
#[derive(Debug)]
pub enum Call {
    /// A successful write of any kind — `write`, `pwrite64`, `writev`,
    /// `copy_file_range` and the rest — to the files at these paths.
    Write(Vec<PathBuf>),
    /// An `fsync` or `fdatasync` of the file or directory at this path.
    Sync(PathBuf),
    /// A `rename`, `renameat` or `renameat2` of `from` onto `to`.
    Rename { from: PathBuf, to: PathBuf },
}

/// Every syscall that can put bytes into a file, so a write strace did not
/// report cannot hide after a sync.
const WRITES: &[&str] = &[
    "write",
    "writev",
    "pwrite64",
    "pwritev",
    "pwritev2",
    "copy_file_range",
    "sendfile",
    "splice",
    "ftruncate",
    "fallocate",
];

/// Of [`WRITES`], the ones whose arguments are all descriptors and numbers —
/// no data string — so every path in the line is one the call touched.
const DESCRIPTORS_ONLY: &[&str] = &["copy_file_range", "sendfile", "splice"];

/// Run one test of this binary again as a child under `strace`, and return
/// every successful write, sync and rename it made, in order.
///
/// The child is this same test binary, asked for exactly `test` and handed
/// `child` through the environment; the test notices the variable and does
/// only the traced work. `-y` has strace print the path behind every file
/// descriptor, so a call names the file it touched without this parser
/// tracking `openat` and `close`.
///
/// **A missing `strace` fails the test rather than skipping it**, unlike the
/// `NOT MEASURED:` shape `format/tests.rs` uses for `tar`. That test checks
/// that a fixture is well formed; this one is the only thing standing
/// between a later edit and a crash destroying a reader's file, and a skip
/// is a green run that measured nothing.
///
/// # Panics
///
/// If `strace` is not on `PATH`, if the traced child fails, or if strace
/// wrote no log.
#[must_use]
pub fn traced(test: &str, child: (&str, &std::ffi::OsStr), log: &Path) -> Vec<Call> {
    let recorded = strace(
        test,
        child,
        &format!(
            "fsync,fdatasync,rename,renameat,renameat2,{}",
            WRITES.join(",")
        ),
        log,
    );
    rejoined(&recorded)
        .iter()
        .filter_map(|line| call(line))
        .collect()
}

/// Run one test of this binary again as a child under `strace`, tracing the
/// syscalls `trace` names, and return the log as strace wrote it.
///
/// [`traced`]'s runner. Split out for O120, whose test in `taiyaku-serve`
/// asks different syscalls a different question — which thread made a
/// `stat` — and reads the log itself rather than through a second copy of
/// this invocation. Under `-f` each line begins with the id of the thread
/// that made the call.
///
/// # Panics
///
/// If `strace` is not on `PATH`, if the traced child fails, or if strace
/// wrote no log. A missing `strace` fails rather than skips, for
/// [`traced`]'s reason.
#[must_use]
pub fn strace(test: &str, child: (&str, &std::ffi::OsStr), trace: &str, log: &Path) -> String {
    let exe = std::env::current_exe().expect("the test binary's own path");
    let ran = std::process::Command::new("strace")
        .args(["-f", "-qq", "-y", "-e"])
        .arg(format!("trace={trace}"))
        .arg("-o")
        .arg(log)
        .arg(exe)
        .args(["--exact", test, "--nocapture", "--test-threads=1"])
        .env(child.0, child.1)
        .output()
        .expect("`strace` must be on PATH: a traced test cannot observe its syscalls without it");
    assert!(
        ran.status.success(),
        "the traced child failed: {}\n{}",
        String::from_utf8_lossy(&ran.stdout),
        String::from_utf8_lossy(&ran.stderr)
    );
    std::fs::read_to_string(log).expect("strace wrote its log")
}

/// strace's log with every interrupted call put back on one line.
///
/// Under `-f`, a call still in progress when another thread's traced call
/// starts is printed as `1234 write(3</a>, "x", 1 <unfinished ...>` and later
/// finished as `1234 <... write resumed>) = 1`. Either half on its own parses
/// as nothing — a write that silently vanished from the order.
pub(crate) fn rejoined(recorded: &str) -> Vec<String> {
    let mut pending: std::collections::HashMap<&str, String> = std::collections::HashMap::new();
    let mut lines = Vec::new();
    for line in recorded.lines() {
        let pid = line.split_whitespace().next().unwrap_or_default();
        if let Some(head) = line.strip_suffix(" <unfinished ...>") {
            pending.insert(pid, head.to_string());
        } else if let Some(at) = line.find(" resumed>") {
            let head = pending.remove(pid).unwrap_or_default();
            lines.push(format!("{head}{}", &line[at + " resumed>".len()..]));
        } else {
            lines.push(line.to_string());
        }
    }
    lines
}

/// One line of the log as a [`Call`], or nothing for a call that failed or is
/// not one of the three kinds. A call succeeded when what follows its last
/// `) = ` is a non-negative count.
fn call(line: &str) -> Option<Call> {
    let (_, result) = line.rsplit_once(") = ")?;
    result.split_whitespace().next()?.parse::<u64>().ok()?;

    let name = line.split_whitespace().nth(1)?.split('(').next()?;
    let args = &line[line.find('(')? + 1..];
    if name == "fsync" || name == "fdatasync" {
        return Some(Call::Sync(decorated(args).next()?));
    }
    if name.starts_with("rename") {
        let mut quoted = args.split('"').skip(1).step_by(2).map(PathBuf::from);
        return Some(Call::Rename {
            from: quoted.next()?,
            to: quoted.next()?,
        });
    }
    if WRITES.contains(&name) {
        // A data string can hold `<` and `>` of its own — a ComicInfo
        // document is XML — so outside the descriptor-only calls only the
        // first decoration, the destination descriptor, is trusted.
        let paths: Vec<PathBuf> = if DESCRIPTORS_ONLY.contains(&name) {
            decorated(args).collect()
        } else {
            decorated(args).take(1).collect()
        };
        return Some(Call::Write(paths));
    }
    None
}

/// The paths `-y` printed after descriptors in `args`, in order.
fn decorated(args: &str) -> impl Iterator<Item = PathBuf> + '_ {
    args.split('<').skip(1).filter_map(|part| {
        let (path, _) = part.split_once('>')?;
        Some(PathBuf::from(path))
    })
}

/// O104's ordering for a staged file renamed onto `path` inside `dir`: every
/// write to the staged file, then a sync of it, then the rename, then a sync
/// of `dir` — and nothing written to `path` after the rename.
///
/// **A sync before the last write proves nothing**: syncing the empty
/// temporary and then writing to it, or syncing a stamp's staged archive
/// before `finish` writes its central directory, are both that case. So the
/// sync must follow the last write, and at least one write must have been
/// seen at all, or an unrecognised write syscall would make the whole
/// ordering vacuous.
///
/// # Panics
///
/// Naming whichever step is missing or out of order.
pub fn assert_replaced_durably(calls: &[Call], path: &Path, dir: &Path) {
    let renamed = calls
        .iter()
        .position(|c| matches!(c, Call::Rename { to, .. } if to == path))
        .unwrap_or_else(|| panic!("nothing was renamed onto {}: {calls:?}", path.display()));
    let Call::Rename { from: staged, .. } = &calls[renamed] else {
        unreachable!()
    };
    let (before, after) = (&calls[..renamed], &calls[renamed + 1..]);

    let last_write = before.iter().rposition(|c| wrote_to(c, staged)).unwrap_or_else(|| {
        panic!(
            "no write to {} was seen before the rename, so its ordering proves nothing: {calls:?}",
            staged.display()
        )
    });
    assert!(
        before[last_write + 1..]
            .iter()
            .any(|c| matches!(c, Call::Sync(p) if p == staged)),
        "{} was renamed onto {} without being synced after its last write: {calls:?}",
        staged.display(),
        path.display()
    );
    assert!(
        !after.iter().any(|c| wrote_to(c, path)),
        "{} was written to after the rename, where no sync before it covers the bytes: {calls:?}",
        path.display()
    );
    assert!(
        after.iter().any(|c| matches!(c, Call::Sync(p) if p == dir)),
        "{} was not synced after the rename, so the rename may not survive a crash: {calls:?}",
        dir.display()
    );
}

/// Whether `call` wrote to the file at `target`.
fn wrote_to(call: &Call, target: &Path) -> bool {
    matches!(call, Call::Write(paths) if paths.iter().any(|p| p == target))
}

/// A directory of its own for one test, removed with everything in it
/// when dropped.
///
/// **O117.** A fixed name under the temp dir is shared by every run on the
/// machine. Two checkouts running their suites at once, or a `cargo test`
/// beside a `cargo mutants`, would delete and rewrite each other's files
/// mid-test and fail with `disk I/O error` or `NotFound` for a reason that was
/// never the change under test. `docs/notes.md`, "O117", has the reproduction.
///
/// The name is `taiyaku-test-{label}-{pid}-{n}`. The process id separates two
/// runs: a counter alone restarts at nought in every process, which under
/// `cargo nextest` is every test. The counter separates two directories in one
/// process, which under `cargo test` is every test in a crate. The label is
/// only for a person reading the temp dir.
///
/// A directory already at that name is removed first: only a run killed
/// before its `Drop` leaves one, and its process id has since been reused by
/// this one.
///
/// Removal failures on drop are ignored in both directions: a test that
/// passed must not be failed by a directory that will not go, and one that
/// failed must not have its message replaced — a panic during unwinding aborts
/// the process.
///
/// No `tempfile` dependency: the workspace's dependency list is short enough
/// to quote in `docs/status.md`, and this is the whole of what that crate
/// would be used for.
#[derive(Debug)]
pub struct TempDir {
    path: PathBuf,
}

impl TempDir {
    /// A new, empty directory under the temp dir, unique to this process and
    /// this call.
    ///
    /// # Panics
    ///
    /// If `label` holds a `/`, which would leave the directories above the
    /// last one behind on drop, or if the directory cannot be created.
    #[must_use]
    pub fn new(label: &str) -> Self {
        use std::sync::atomic::{AtomicU64, Ordering};
        static COUNTER: AtomicU64 = AtomicU64::new(0);

        assert!(
            !label.contains('/'),
            "a TempDir label is one path component: {label}"
        );
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path =
            std::env::temp_dir().join(format!("taiyaku-test-{label}-{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path)
            .unwrap_or_else(|e| panic!("creating {}: {e}", path.display()));
        Self { path }
    }

    /// The directory itself.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// So `&dir` goes wherever a `&Path` does and `dir.join(…)` reads as it does
/// on a `PathBuf`.
impl std::ops::Deref for TempDir {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.path
    }
}

impl AsRef<Path> for TempDir {
    fn as_ref(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[cfg(test)]
mod tests;

/// A reader that hands back one byte per call, however much is asked for.
///
/// Legal `Read` behaviour, and what a network filesystem does under load. No
/// file written to this host's local disk will produce it, which is why
/// `read_header` takes a `Read` at all, and why the header check in `pages.rs`
/// does too.
#[derive(Debug)]
pub struct OneByteAtATime<'a> {
    pub rest: &'a [u8],
}

impl std::io::Read for OneByteAtATime<'_> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.rest.is_empty() || buf.is_empty() {
            return Ok(0);
        }
        buf[0] = self.rest[0];
        self.rest = &self.rest[1..];
        Ok(1)
    }
}

/// A minimal reflowable EPUB at `dir/name`: one spine document holding each
/// of `paragraphs` as a `<p>`.
#[must_use]
pub fn epub(dir: &Path, name: &str, paragraphs: &[&str]) -> PathBuf {
    epub_with(dir, name, "", paragraphs)
}

/// [`epub`], its package's metadata holding `dc`, Dublin Core elements written
/// as `<dc:title>…</dc:title>`.
#[must_use]
pub fn epub_with(dir: &Path, name: &str, dc: &str, paragraphs: &[&str]) -> PathBuf {
    let files = [
        ("mimetype", "application/epub+zip".to_string()),
        ("META-INF/container.xml", container("content.opf")),
        ("content.opf", package(dc, &[("t", "text.xhtml")])),
        ("text.xhtml", xhtml(paragraphs)),
    ];
    let path = dir.join(name);
    write_zip(&path, files);
    path
}

/// A reflowable EPUB at `dir/name` whose package is `OEBPS/content.opf` and
/// whose spine is `documents` in the order given, each a document's path in
/// the archive with its paragraphs, each paragraph one `<p>`; `dc` as
/// [`epub_with`] takes it. [`crate::read_book`] names each block by its
/// document's path, which is how a haiyaku log names the document too.
///
/// # Panics
///
/// If a document's path does not start `OEBPS/`, the package's directory its
/// manifest href is read against.
#[must_use]
pub fn epub_documents(dir: &Path, name: &str, dc: &str, documents: &[(&str, &[&str])]) -> PathBuf {
    let ids: Vec<String> = (0..documents.len())
        .map(|index| format!("d{index}"))
        .collect();
    let items: Vec<(&str, &str)> = ids
        .iter()
        .zip(documents)
        .map(|(id, (path, _))| {
            let href = path
                .strip_prefix("OEBPS/")
                .unwrap_or_else(|| panic!("{path} is not in the package's directory, OEBPS/"));
            (id.as_str(), href)
        })
        .collect();
    let mut files = vec![
        ("mimetype".to_string(), "application/epub+zip".to_string()),
        (
            "META-INF/container.xml".to_string(),
            container("OEBPS/content.opf"),
        ),
        ("OEBPS/content.opf".to_string(), package(dc, &items)),
    ];
    files.extend(
        documents
            .iter()
            .map(|(path, paragraphs)| ((*path).to_string(), xhtml(paragraphs))),
    );
    let path = dir.join(name);
    write_zip(&path, files);
    path
}

/// An EPUB's `META-INF/container.xml`, naming its package at `package`.
fn container(package: &str) -> String {
    format!(
        r#"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="{package}"/></rootfiles></container>"#
    )
}

/// A package holding `dc` in its metadata and `items`, each an id and an
/// href, as its manifest and, in the order given, its spine.
fn package(dc: &str, items: &[(&str, &str)]) -> String {
    use std::fmt::Write as _;
    let manifest = items
        .iter()
        .fold(String::new(), |mut manifest, (id, href)| {
            let _ = write!(
                manifest,
                r#"<item id="{id}" href="{href}" media-type="application/xhtml+xml"/>"#
            );
            manifest
        });
    let spine = items.iter().fold(String::new(), |mut spine, (id, _)| {
        let _ = write!(spine, r#"<itemref idref="{id}"/>"#);
        spine
    });
    format!(
        r#"<package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">{dc}</metadata><manifest>{manifest}</manifest><spine>{spine}</spine></package>"#
    )
}

/// A spine document holding each of `paragraphs` as a `<p>`.
fn xhtml(paragraphs: &[&str]) -> String {
    use std::fmt::Write as _;
    let body = paragraphs.iter().fold(String::new(), |mut body, p| {
        let _ = write!(body, "<p>{p}</p>");
        body
    });
    format!(r#"<html xmlns="http://www.w3.org/1999/xhtml"><body>{body}</body></html>"#)
}

/// A new zip at `path` holding `entries` in the order given, each with zip's
/// default options but a fixed modification time.
pub(crate) fn write_zip<B: AsRef<[u8]>>(
    path: &Path,
    entries: impl IntoIterator<Item = (impl Into<String>, B)>,
) {
    use std::io::Write;
    // zip's default stamps each entry with the wall clock, so two calls with
    // the same entries could write different bytes and hash apart; a test that
    // needs two members of the same bytes (a fingerprint-cache hit, a shared
    // sha256) would then pass or fail by the clock.
    let options =
        zip::write::SimpleFileOptions::default().last_modified_time(zip::DateTime::default());
    let mut zip = zip::ZipWriter::new(std::fs::File::create(path).expect("create zip"));
    for (name, bytes) in entries {
        zip.start_file(name.into(), options).expect("start entry");
        zip.write_all(bytes.as_ref()).expect("write entry");
    }
    zip.finish().expect("finish zip");
}

/// A flat grey JPEG `width` by `height`, with no EXIF, as an encoder
/// writes one.
#[must_use]
pub fn jpeg_page(width: u32, height: u32) -> Vec<u8> {
    let mut bytes = Vec::new();
    image::GrayImage::from_pixel(width, height, image::Luma([128]))
        .write_to(
            &mut std::io::Cursor::new(&mut bytes),
            image::ImageFormat::Jpeg,
        )
        .expect("a gray image always encodes");
    bytes
}

/// `jpeg` with an EXIF segment after its SOI whose one entry is the
/// orientation tag, set to `orientation`: 1 draws the page as stored, 6
/// turns it a quarter clockwise.
#[must_use]
pub fn with_exif_orientation(jpeg: &[u8], orientation: u8) -> Vec<u8> {
    // APP1, 34 bytes; little-endian TIFF with its one IFD at 8; one entry,
    // tag 0x0112 a single SHORT; its value padded to four bytes; no next IFD.
    let mut exif = b"\xff\xe1\x00\x22".to_vec();
    exif.extend_from_slice(b"Exif\0\0II\x2a\0\x08\0\0\0");
    exif.extend_from_slice(&[1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0]);
    exif.extend_from_slice(&[orientation, 0, 0, 0, 0, 0, 0, 0]);
    let mut tagged = jpeg[..2].to_vec();
    tagged.extend_from_slice(&exif);
    tagged.extend_from_slice(&jpeg[2..]);
    tagged
}

/// `image` encoded as PNG.
#[cfg(feature = "test-support")]
fn png(image: &image::GrayImage) -> Vec<u8> {
    let mut bytes = Vec::new();
    image
        .write_to(
            &mut std::io::Cursor::new(&mut bytes),
            image::ImageFormat::Png,
        )
        .expect("a gray image always encodes");
    bytes
}

/// A cbz of `count` decodable pages that fingerprint differently from each
/// other. Seeds used together must be at least `count` apart, since page `i + 1`
/// of seed `s` is page `i` of seed `s + 1`.
///
/// Not a solid fill: taiyaku-cli's `fingerprint::fingerprint` is a difference
/// hash, so every flat page hashes alike and any alignment would look perfect
/// by accident. The pattern varies along both axes, by page and by `seed`.
// Gated on the feature because `image` encodes PNG only with it.
#[cfg(feature = "test-support")]
#[must_use]
pub fn cbz_pages(dir: &Path, name: &str, count: u32, seed: u32) -> PathBuf {
    let path = dir.join(name);
    write_zip(
        &path,
        (0..count).map(|i| {
            let level = seed.wrapping_add(i).wrapping_mul(101);
            let image = image::GrayImage::from_fn(8, 8, |x, y| {
                let v = x.wrapping_mul(37).wrapping_add(y.wrapping_mul(59)) + level;
                let byte = u8::try_from(v % 256)
                    .expect("v % 256 is in 0..256 by construction, which is exactly u8's range");
                image::Luma([byte])
            });
            (format!("{i:03}.png"), png(&image))
        }),
    );
    path
}

/// One pinned page's print as taiyaku-cli records it, for [`PRINT_FIXTURE`]
/// and [`STRIP_FIXTURE`], each hash as its four words: this crate cannot
/// name `PageHash`.
#[cfg(feature = "test-support")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PinnedPrint {
    pub width: u32,
    pub height: u32,
    pub hash: [u64; 4],
    pub halves: Option<([u64; 4], [u64; 4])>,
}

/// The print fixture's art. It varies along both axes, so no line of it is
/// flat; it never reaches 255, so the bars are the only white; and it moves
/// with `seed`, so no two pages hash alike.
#[cfg(feature = "test-support")]
fn print_ink(x: u32, y: u32, seed: u32) -> u8 {
    let v = (x * 7 + y * 31 + seed * 53) % 180;
    40 + u8::try_from(v).expect("v % 180 is under 180, which fits u8")
}

/// One print-fixture page as greyscale PNG: `width` by `height`, flat 255
/// bars of `[left, right, top, bottom]` pixels, and [`print_ink`] art seeded
/// by `seed` inside them.
#[cfg(feature = "test-support")]
#[must_use]
pub fn print_page(width: u32, height: u32, bars: [u32; 4], seed: u32) -> Vec<u8> {
    let [left, right, top, bottom] = bars;
    png(&image::GrayImage::from_fn(width, height, |x, y| {
        let art = (left..width - right).contains(&x) && (top..height - bottom).contains(&y);
        image::Luma([if art { print_ink(x, y, seed) } else { 255 }])
    }))
}

/// The pages [`PRINT_FIXTURE`] pins, as greyscale PNG named `p00.png` to
/// `p25.png`, in reading order. Every page is 128 tall. Sampled at a step of
/// two, the pages' bars give a common border of 6 a side and 5 above and
/// below, and every page loses it.
#[cfg(feature = "test-support")]
#[must_use]
pub fn print_fixture_pages() -> Vec<(String, Vec<u8>)> {
    (0..26u32)
        .map(|index| {
            let (width, bars) = match index {
                // A full-bleed cover: a minimum in place of the median reads
                // its zero and cancels the crop for every page.
                0 => (96, [0; 4]),
                // Never sampled at a step of two; sampling every page moves
                // the median to 12.
                odd if odd % 2 == 1 => (96, [12; 4]),
                // Wider than tall after the crop too, so it gets halves; odd
                // after it, so a right half cut to the edge differs from one
                // cut `mid` wide.
                8 => (201, [6, 3, 2, 5]),
                // Wider than tall only before the crop, so it gets none.
                10 => (130, [6, 3, 2, 5]),
                // Uneven bars: without evening up each pair, 3 and 2 come
                // off where 6 and 5 should.
                _ => (96, [6, 3, 2, 5]),
            };
            (
                format!("p{index:02}.png"),
                print_page(width, 128, bars, index),
            )
        })
        .collect()
}

/// `dir/print-fixture.cbz`, holding [`print_fixture_pages`] in order.
#[cfg(feature = "test-support")]
#[must_use]
pub fn print_fixture_cbz(dir: &Path) -> PathBuf {
    let path = dir.join("print-fixture.cbz");
    write_zip(&path, print_fixture_pages());
    path
}

/// `dir/print-fixture/`, holding [`print_fixture_pages`] as files.
#[cfg(feature = "test-support")]
#[must_use]
pub fn print_fixture_folder(dir: &Path) -> PathBuf {
    let path = dir.join("print-fixture");
    std::fs::create_dir(&path).expect("create the fixture folder");
    for (name, bytes) in print_fixture_pages() {
        std::fs::write(path.join(name), bytes).expect("write a page");
    }
    path
}

/// What taiyaku-cli's `describe_pages` gives for [`print_fixture_pages`],
/// page by page. The thresholds that decide a content match were set on hashes
/// made this way (`docs/notes.md`, "Edition matching by content"), so every
/// copy of the fingerprint code must give these exactly: a value that changes
/// here changes what those thresholds mean.
#[cfg(feature = "test-support")]
pub const PRINT_FIXTURE: [PinnedPrint; 26] = [
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x5543_C2AA_A835_731C,
            0x5555_570A_AAA8_3855,
            0x2155_5554_0AAA_AAA1,
            0xC739_1554_542A_2AA1,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2553_350B_2E63_1863,
            0x2693_2553_24AB_2AAB,
            0x2AAB_2553_355B_2AAB,
            0x2319_231B_3543_22AB,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0xAA1C_1555_508A_8E7B,
            0xAAA8_3855_5543_C2AA,
            0x0AAA_AAA1_5555_570A,
            0x18EF_22A8_2155_5555,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2AAB_2833_314B_330F,
            0x342B_2AAB_2153_352B,
            0x2553_2AAB_2A83_2553,
            0x0C63_3CE3_2A0B_2553,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x5542_AAAA_8615_31CE,
            0x5555_C2AA_AAA8_1555,
            0x5555_550A_AAAA_A855,
            0xE31D_5555_4B2A_AAA9,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x255B_298B_2E2B_0C63,
            0x2153_355B_2AAB_2AAB,
            0x2A83_2553_342B_2AAB,
            0x318F_339B_2553_22AB,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0xAE15_5550_58AA_A638,
            0xAAAA_1555_5542_AAAA,
            0xAAAA_A855_5555_42AA,
            0x8C63_A3A8_5955_550A,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2AAB_235B_3DC3_31C7,
            0x2AAB_2AAB_2553_250B,
            0x342B_2AAB_2153_355B,
            0x4633_2E33_2A8B_2553,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 189,
        height: 118,
        hash: [
            0x6666_3331_8DC8_4AB5,
            0xCCCC_6666_1111_CCCC,
            0x1111_CCCC_6666_1111,
            0x54AB_2B10_CCCC_6666,
        ],
        halves: Some((
            [
                0x2854_050A_5188_CE73,
                0x42D1_285A_850A_52A1,
                0x0685_6050_AC2A_8685,
                0x9CCE_4211_A150_9428,
            ],
            [
                0x2A5A_050A_42B1_19CC,
                0x6850_2C1A_8585_50D1,
                0x4285_2852_9C2A_8285,
                0x7399_4AC6_A150_142D,
            ],
        )),
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x355B_2AEB_229B_6619,
            0x2553_250B_2AAB_2853,
            0x2153_3553_2AAB_2AA3,
            0x18C7_39C3_243B_2AAB,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 118,
        height: 118,
        hash: [
            0x3860_860C_C983_3664,
            0xE1C6_3871_061C_6186,
            0x871C_61C7_3871_871C,
            0x4CC8_1336_61C5_9870,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2AAB_255B_1C63_18C3,
            0x2AAB_285B_355B_22AB,
            0x2C2B_2AAB_2153_350B,
            0x2319_2F3B_28C3_2553,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2AAA_AA85_7154_CC63,
            0x54A8_AAAA_A554_5554,
            0x5551_D2AA_AA96_9555,
            0x1947_4718_AAAA_1A55,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x254B_2AAB_2B8B_631D,
            0x355B_22AB_2AAB_2553,
            0x2153_350B_2AAB_287B,
            0x0C63_3C63_260B_2AAB,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x9555_552A_8AA3_39CC,
            0x8595_5550_2CAA_AA85,
            0xAA96_8555_54B0_AAAA,
            0xE338_9857_5551_D2AA,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2A1B_3553_2E7B_0C63,
            0x2AAB_2853_254B_22AB,
            0x2AAB_28AB_355B_270B,
            0x338D_238B_2853_351B,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2AAB_A955_5556_C739,
            0x34AA_AAA5_A555_552A,
            0x54D0_AAAA_8695_5554,
            0x9C63_52AA_AAAA_8555,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x20CB_2A3B_39C3_318F,
            0x254B_22AB_2A1B_2553,
            0x3553_270B_2AAB_2853,
            0x0633_1C73_238B_28EB,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x5555_0CAA_EAA9_18C7,
            0xA155_552C_0AAA_A961,
            0xAA94_D554_54AA_AAA5,
            0x338C_8D55_5550_AAAA,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2613_3543_263B_0639,
            0x2A2B_2553_214B_2AAB,
            0x2AAB_285B_2543_22AB,
            0x38C7_31CB_2553_250B,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0xAAA9_7155_1D43_E398,
            0x2AAA_29A5_5555_0D2A,
            0x542A_AAAA_A155_5554,
            0xC671_38AE_AA84_D554,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x20AB_2A8B_3CC3_18C7,
            0x354B_2AAB_2E13_2553,
            0x3553_22AB_2AAB_2553,
            0x6719_273B_28AB_2A5B,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x554B_82AA_A31C_1C53,
            0x5555_152A_AAA9_6855,
            0xA155_5554_2AAA_2AA5,
            0x38C6_C550_542A_2AAA,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2553_3463_239B_6319,
            0x2A13_2553_20AB_2A8B,
            0x2AAB_2553_254B_2AAB,
            0x0863_28C3_3553_22AB,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0xAA68_5555_5662_738E,
            0xAAAA_2855_5555_42AA,
            0x2AAA_2AA1_5555_550A,
            0x6738_2AA2_A155_5554,
        ],
        halves: None,
    },
    PinnedPrint {
        width: 84,
        height: 118,
        hash: [
            0x2AAB_2183_2C73_0C63,
            0x20AB_2AAB_2553_355B,
            0x254B_2AAB_2A13_2553,
            0x218D_231B_2AEB_2513,
        ],
        halves: None,
    },
];

/// One page of [`STRIP_FIXTURE`]: the archive entries it spans, more than one
/// where a strip run is joined, and its print.
#[cfg(feature = "test-support")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PinnedJoin {
    pub entries: u32,
    pub print: PinnedPrint,
}

/// The entries [`STRIP_FIXTURE`] pins, as greyscale PNG named `p00.png` to
/// `p23.png`, in reading order: a full-bleed cover, two portrait pages, and
/// landscape images the strip join must join or keep apart. Every image but
/// the cover has flat bars of 6 a side; a whole page has 5 above and below,
/// and a strip's part only the bar its place in the strip gives it.
#[cfg(feature = "test-support")]
#[must_use]
pub fn strip_fixture_pages() -> Vec<(String, Vec<u8>)> {
    // A tall page cut at fixed heights: every part keeps the side bars, the
    // first alone the bar above and the last alone the bar below.
    let strip = |width: u32, heights: &[u32]| -> Vec<(u32, u32, [u32; 4])> {
        let last = heights.len() - 1;
        (heights.iter().enumerate())
            .map(|(i, &height)| {
                let above = if i == 0 { 5 } else { 0 };
                let below = if i == last { 5 } else { 0 };
                (width, height, [6, 6, above, below])
            })
            .collect()
    };
    let whole = |width: u32, height: u32| (width, height, [6, 6, 5, 5]);
    let mut eleven_bands_and_a_tail = vec![100; 11];
    eleven_bands_and_a_tail.push(40);

    let entries: Vec<(u32, u32, [u32; 4])> = [
        vec![(96, 128, [0; 4])],
        // p01-p12, one page: a band, its exact repeats, and a tail 40 of 100
        // tall. Of the twelve entries `border_sample` takes, eight are parts
        // of strips (p02-p12 even, p20, p22); measured alone, seven lack the
        // bar above and seven the bar below, which with the cover pulls both
        // medians to 0. Measured as the three pages they belong to, they
        // leave the border at 5 above and below.
        strip(160, &eleven_bands_and_a_tail),
        // p13-p14, two pages: a band at 100, a height cut elsewhere, then a
        // page of its width four rows shorter, over nine tenths as tall.
        vec![whole(176, 100), whole(176, 96)],
        // p15-p16, two pages: a band 110 tall and a shorter image cut from
        // it, where no other image of the file 110 tall has one cut from it.
        vec![whole(152, 110), whole(152, 44)],
        vec![whole(96, 128), whole(96, 128)],
        // p19-p21, one page: a band, its repeat, and a tail exactly nine
        // tenths as tall.
        strip(120, &[80, 80, 72]),
        // p22-p23, one page: a band with no repeat and its tail, which join
        // only because p11, as tall as the band, has p12 cut from it.
        strip(144, &[100, 30]),
    ]
    .concat();
    // Seeded after the print fixture's 26 pages, so no page of one is a page
    // of the other.
    (entries.into_iter().zip(0u32..))
        .map(|((width, height, bars), index)| {
            (
                format!("p{index:02}.png"),
                print_page(width, height, bars, 26 + index),
            )
        })
        .collect()
}

/// `dir/strip-fixture.cbz`, holding [`strip_fixture_pages`] in order.
#[cfg(feature = "test-support")]
#[must_use]
pub fn strip_fixture_cbz(dir: &Path) -> PathBuf {
    let path = dir.join("strip-fixture.cbz");
    write_zip(&path, strip_fixture_pages());
    path
}

/// `dir/strip-fixture/`, holding [`strip_fixture_pages`] as files.
#[cfg(feature = "test-support")]
#[must_use]
pub fn strip_fixture_folder(dir: &Path) -> PathBuf {
    let path = dir.join("strip-fixture");
    std::fs::create_dir(&path).expect("create the fixture folder");
    for (name, bytes) in strip_fixture_pages() {
        std::fs::write(path.join(name), bytes).expect("write a page");
    }
    path
}

/// What C′, the tightened strip join and today's flat border, gives for
/// [`strip_fixture_pages`]: one record per page after the strip join, with
/// the entries it spans. The content-match bars stand on prints made
/// this way (O776), so every copy of the join must give these exactly,
/// entries included: a changed value changes what the bars mean, and a page
/// joined or split otherwise changes which entries a match pairs.
#[cfg(feature = "test-support")]
pub const STRIP_FIXTURE: [PinnedJoin; 10] = [
    PinnedJoin {
        entries: 1,
        print: PinnedPrint {
            width: 84,
            height: 118,
            hash: [
                0x5542_AAAA_38D5_C731,
                0x5555_42AA_AAA8_5555,
                0x5155_550A_8AAA_2855,
                0x8CE7_5554_0C2A_2AA1,
            ],
            halves: None,
        },
    },
    PinnedJoin {
        entries: 12,
        print: PinnedPrint {
            width: 148,
            height: 1130,
            hash: [
                0x2492_4512_8945_2492,
                0x4924_4924_9249_A292,
                0x4925_9248_1249_A492,
                0x4924_9249_2492_2494,
            ],
            halves: None,
        },
    },
    PinnedJoin {
        entries: 1,
        print: PinnedPrint {
            width: 164,
            height: 90,
            hash: [
                0x1884_8C66_5213_A5A5,
                0x188C_8C63_6631_3118,
                0x18CC_8C63_6631_3118,
                0x2D2D_9652_6231_3118,
            ],
            halves: Some((
                [
                    0xAAAA_5854_5515_1C73,
                    0x2869_5155_4543_0A8A,
                    0xA151_5555_0D4B_2AAA,
                    0x1C67_551C_2A2A_A2A8,
                ],
                [
                    0x1555_5434_B88E_8E39,
                    0x5554_D4B0_AAAA_8695,
                    0x5150_A2AA_AA8A_1515,
                    0x8EF3_A2AA_1A56_5555,
                ],
            )),
        },
    },
    PinnedJoin {
        entries: 1,
        print: PinnedPrint {
            width: 164,
            height: 86,
            hash: [
                0xC423_6210_2909_9696,
                0xC623_2311_118C_8CC6,
                0x4633_2318_198C_8C46,
                0x5A52_252C_188C_8C42,
            ],
            halves: Some((
                [
                    0xA8AA_AAA1_B1C5_C731,
                    0xAAAA_86A5_5555_5434,
                    0x0A96_1555_5454_B0A8,
                    0x679C_5553_D2A0_AAAA,
                ],
                [
                    0x6A58_5555_0D43_E39C,
                    0x5155_5545_0A8A_AAAA,
                    0x5515_0D4B_2AAA_A868,
                    0x31CE_8E2A_AAA8_6151,
                ],
            )),
        },
    },
    PinnedJoin {
        entries: 1,
        print: PinnedPrint {
            width: 140,
            height: 100,
            hash: [
                0x0C61_4618_934C_6C92,
                0x1863_8631_630C_30C6,
                0x18C7_8C61_C318_318C,
                0xDB64_24D3_8630_630C,
            ],
            halves: Some((
                [
                    0x52AB_A52A_A852_4E9C,
                    0xD4A9_AD0A_AA54_6AB5,
                    0xD429_A552_AA54_4AB5,
                    0x5C71_A55E_2B55_4A95,
                ],
                [
                    0xAAD4_4AAD_94AA_9C78,
                    0x2AD5_4AAD_942B_A942,
                    0x2A55_50A5_B50B_AD52,
                    0x73C5_54B5_954A_AD56,
                ],
            )),
        },
    },
    PinnedJoin {
        entries: 1,
        print: PinnedPrint {
            width: 140,
            height: 34,
            hash: [
                0xB6D9_6DB6_9B6D_26DB,
                0xC924_B249_6C92_DB64,
                0x26DB_49B6_926D_249B,
                0xDB64_B6C9_6DB2_9B6C,
            ],
            halves: Some((
                [
                    0xE1C7_8E1C_38E3_E38E,
                    0x1C70_71C7_C71C_3C71,
                    0xE38E_8E38_78E3_C78E,
                    0x1C71_E1C7_8F1C_38F1,
                ],
                [
                    0xC71C_1C71_E18F_8E18,
                    0x78E3_C70E_1C71_71C7,
                    0x8E1C_38E3_E38E_0E38,
                    0x71C3_C71C_1C71_E1C7,
                ],
            )),
        },
    },
    PinnedJoin {
        entries: 1,
        print: PinnedPrint {
            width: 84,
            height: 118,
            hash: [
                0x50AA_AA9A_15C5_C631,
                0x5542_AAAA_AA15_5555,
                0x5555_42AA_AAA8_5555,
                0x1C65_551A_0AAA_A875,
            ],
            halves: None,
        },
    },
    PinnedJoin {
        entries: 1,
        print: PinnedPrint {
            width: 84,
            height: 118,
            hash: [
                0x5554_0AAA_A8E1_731C,
                0x5555_542A_2AAB_2155,
                0xA554_5554_2AAA_AA85,
                0xCE31_1555_54B0_AAAA,
            ],
            halves: None,
        },
    },
    PinnedJoin {
        entries: 3,
        print: PinnedPrint {
            width: 108,
            height: 222,
            hash: [
                0x4441_0202_8888_6722,
                0x0911_4442_9999_1110,
                0xCCCC_CCCC_2111_0104,
                0xCC4C_2111_8444_3333,
            ],
            halves: None,
        },
    },
    PinnedJoin {
        entries: 2,
        print: PinnedPrint {
            width: 132,
            height: 120,
            hash: [
                0x18E3_8C38_324C_C9B3,
                0x638E_18E3_8E38_638D,
                0x0618_638E_18E3_8E38,
                0x6C9B_1864_C30C_B36C,
            ],
            halves: Some((
                [
                    0x6952_52D4_5565_8D1A,
                    0xA54A_4A56_5695_9569,
                    0xA6A9_A94A_4A94_94A5,
                    0xCA9E_92A5_AD2A_38E3,
                ],
                [
                    0x2A4A_DAB4_A6AA_28EA,
                    0x2D4A_4A52_D4A4_A52A,
                    0x152D_2D52_52D4_D4A5,
                    0x5C50_55A5_3549_45D5,
                ],
            )),
        },
    },
];

/// `actual` against [`STRIP_FIXTURE`], page by page and field by field, each
/// failure naming `what` and the page, then its length: so a page joined or
/// split otherwise fails on the first page it moves, not on the count alone.
///
/// # Panics
///
/// On the first field that differs, or a count of pages that does.
#[cfg(feature = "test-support")]
pub fn assert_strip_fixture(what: &str, actual: &[PinnedJoin]) {
    for (i, (got, want)) in actual.iter().zip(&STRIP_FIXTURE).enumerate() {
        assert_eq!(got.entries, want.entries, "{what}: page {i}'s entries");
        assert_eq!(
            got.print.width, want.print.width,
            "{what}: page {i}'s width"
        );
        assert_eq!(
            got.print.height, want.print.height,
            "{what}: page {i}'s height"
        );
        assert_eq!(got.print.hash, want.print.hash, "{what}: page {i}'s hash");
        assert_eq!(
            got.print.halves, want.print.halves,
            "{what}: page {i}'s halves"
        );
    }
    assert_eq!(
        actual.len(),
        STRIP_FIXTURE.len(),
        "{what}: one record per page after the join"
    );
}

/// How a RAR fixture's manifest describes one entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RarEntryKind {
    File,
    Dir,
    /// A file whose data is encrypted, which refuses the archive it is in.
    Encrypted,
    /// A file stored as a reference to an earlier identical one (rar's `-oi`),
    /// or as a hard link to an earlier name of it (`-oh`): listed as a file,
    /// and read as its target's bytes.
    Reference,
    /// A file of no bytes, which reads as none.
    Empty,
    /// A file continued from or into another volume of a set, whose archive
    /// is refused as one volume.
    Split,
}

/// One `entry` line of a RAR fixture's manifest.
#[derive(Debug, Clone)]
pub struct RarFixtureEntry {
    pub name: String,
    pub kind: RarEntryKind,
    pub size: u64,
}

/// A RAR archive in `fixtures/rar/` and what its manifest says it holds.
#[derive(Debug, Clone)]
pub struct RarFixture {
    /// The archive's file name.
    pub file: String,
    pub path: PathBuf,
    pub format: String,
    /// In archive order.
    pub entries: Vec<RarFixtureEntry>,
    /// In reading order, with each page's sha256.
    pub pages: Vec<(String, String)>,
    /// Entries read by name that are not pages, with their sha256.
    pub others: Vec<(String, String)>,
    /// What an archive that cannot be listed is refused with.
    pub refused: Option<String>,
}

/// Every fixture in `fixtures/rar/`, by file name, from its `<file>.manifest`.
///
/// `make.sh` writes the manifests: tab-separated, one fact a line, each
/// `format <rar4|rar5>`, `entry <name> <file|dir|encrypted|reference|empty|split>
/// <size>`, `page <name> <sha256>`, `other <name> <sha256>` or
/// `refused <text>`.
///
/// # Panics
///
/// Naming the manifest and the line, on a line it cannot read.
#[must_use]
pub fn rar_fixtures() -> Vec<RarFixture> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/rar");
    let mut manifests: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("reading {}: {e}", dir.display()))
        .map(|entry| entry.expect("a directory entry").path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "manifest"))
        .collect();
    manifests.sort();
    manifests
        .iter()
        .map(|manifest| rar_fixture(manifest))
        .collect()
}

fn rar_fixture(manifest: &Path) -> RarFixture {
    let text = std::fs::read_to_string(manifest)
        .unwrap_or_else(|e| panic!("reading {}: {e}", manifest.display()));
    let path = manifest.with_extension("");
    let mut fixture = RarFixture {
        file: path
            .file_name()
            .expect("a manifest names its archive")
            .to_string_lossy()
            .into_owned(),
        path,
        format: String::new(),
        entries: Vec::new(),
        pages: Vec::new(),
        others: Vec::new(),
        refused: None,
    };
    for (index, line) in text.lines().enumerate() {
        let malformed = || -> String { format!("{}:{}: {line:?}", manifest.display(), index + 1) };
        match line.split('\t').collect::<Vec<_>>()[..] {
            ["format", format @ ("rar4" | "rar5")] => format.clone_into(&mut fixture.format),
            ["entry", name, kind, size] => fixture.entries.push(RarFixtureEntry {
                name: name.to_owned(),
                kind: match kind {
                    "file" => RarEntryKind::File,
                    "dir" => RarEntryKind::Dir,
                    "encrypted" => RarEntryKind::Encrypted,
                    "reference" => RarEntryKind::Reference,
                    "empty" => RarEntryKind::Empty,
                    "split" => RarEntryKind::Split,
                    _ => panic!("{}: no such kind", malformed()),
                },
                size: size
                    .parse()
                    .unwrap_or_else(|_| panic!("{}: not a size", malformed())),
            }),
            ["page", name, sha] if is_sha256(sha) => {
                fixture.pages.push((name.to_owned(), sha.to_owned()));
            }
            ["other", name, sha] if is_sha256(sha) => {
                fixture.others.push((name.to_owned(), sha.to_owned()));
            }
            ["refused", text] => fixture.refused = Some(text.to_owned()),
            _ => panic!("{}: not a manifest line", malformed()),
        }
    }
    assert!(
        !fixture.format.is_empty(),
        "{}: no format line",
        manifest.display()
    );
    fixture
}

fn is_sha256(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// `bytes`' sha256 in lower-case hex, as the RAR fixtures' manifests give it.
#[must_use]
pub fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::Digest;
    use std::fmt::Write as _;
    let mut hex = String::with_capacity(64);
    for b in &sha2::Sha256::digest(bytes) {
        let _ = write!(hex, "{b:02x}");
    }
    hex
}

/// A PDF in `fixtures/pdf/` and what its manifest says of it.
#[derive(Debug, Clone, Default)]
pub struct PdfFixture {
    /// The PDF's file name.
    pub file: String,
    /// The PDF itself, in `fixtures/pdf/` beside its manifest.
    pub path: PathBuf,
    /// The PDF's own sha256, which a test holds the file to.
    pub sha256: String,
    /// The page tree's count, where the file opens.
    pub pages: Option<usize>,
    /// A flat page's colour, by its number from 1.
    pub colours: Vec<(usize, [u8; 3])>,
    /// A page's served width and height, by its number from 1.
    pub sizes: Vec<(usize, u32, u32)>,
    /// The pixels a page's images count against the cap, by its number from 1.
    pub pixels: Vec<(usize, u64)>,
    /// A page refused alone, by its number from 1, with what follows
    /// `"{path}: "` in its refusal.
    pub refused_pages: Vec<(usize, String)>,
    /// What follows `"{path}: "` in the file's refusal, where it is refused.
    pub refused: Option<String>,
}

/// Every fixture in `fixtures/pdf/`, by file name, from its `<file>.manifest`.
///
/// `make.py` writes the manifests: tab-separated, one fact a line, each
/// `sha256 <hex>`, `pages <count>`, `colour <page> <rrggbb>`,
/// `size <page> <width> <height>`, `pixels <page> <count>`,
/// `refused page <page> <text>` or `refused file <text>`.
///
/// # Panics
///
/// Naming the manifest and the line, on a line it cannot read.
#[must_use]
pub fn pdf_fixtures() -> Vec<PdfFixture> {
    let dir = pdf_fixtures_dir();
    let mut manifests: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("reading {}: {e}", dir.display()))
        .map(|entry| entry.expect("a directory entry").path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "manifest"))
        .collect();
    manifests.sort();
    manifests
        .iter()
        .map(|manifest| pdf_fixture_from(manifest))
        .collect()
}

/// The fixture `fixtures/pdf/<file>`.
///
/// # Panics
///
/// If there is none, or its manifest does not read.
#[must_use]
pub fn pdf_fixture(file: &str) -> PdfFixture {
    pdf_fixtures()
        .into_iter()
        .find(|fixture| fixture.file == file)
        .unwrap_or_else(|| panic!("no PDF fixture {file}"))
}

fn pdf_fixture_from(manifest: &Path) -> PdfFixture {
    let text = std::fs::read_to_string(manifest)
        .unwrap_or_else(|e| panic!("reading {}: {e}", manifest.display()));
    let path = manifest.with_extension("");
    let mut fixture = PdfFixture {
        file: path
            .file_name()
            .expect("a manifest names its PDF")
            .to_string_lossy()
            .into_owned(),
        path,
        ..PdfFixture::default()
    };
    for (index, line) in text.lines().enumerate() {
        let malformed = || -> String { format!("{}:{}: {line:?}", manifest.display(), index + 1) };
        let number = |text: &str| -> usize {
            text.parse()
                .unwrap_or_else(|_| panic!("{}: not a number", malformed()))
        };
        let pixels = |text: &str| -> u32 {
            text.parse()
                .unwrap_or_else(|_| panic!("{}: not a size", malformed()))
        };
        match line.split('\t').collect::<Vec<_>>()[..] {
            ["sha256", sha] if is_sha256(sha) => sha.clone_into(&mut fixture.sha256),
            ["pages", count] => fixture.pages = Some(number(count)),
            ["colour", page, hex] if hex.len() == 6 => {
                let channel = |at: usize| {
                    u8::from_str_radix(&hex[at..at + 2], 16)
                        .unwrap_or_else(|_| panic!("{}: not a colour", malformed()))
                };
                fixture
                    .colours
                    .push((number(page), [channel(0), channel(2), channel(4)]));
            }
            ["size", page, width, height] => {
                fixture
                    .sizes
                    .push((number(page), pixels(width), pixels(height)));
            }
            ["pixels", page, count] => {
                let count = count
                    .parse()
                    .unwrap_or_else(|_| panic!("{}: not a count", malformed()));
                fixture.pixels.push((number(page), count));
            }
            ["refused", "page", page, text] => {
                fixture.refused_pages.push((number(page), text.to_owned()));
            }
            ["refused", "file", text] => fixture.refused = Some(text.to_owned()),
            _ => panic!("{}: not a manifest line", malformed()),
        }
    }
    assert!(
        !fixture.sha256.is_empty(),
        "{}: no sha256 line",
        manifest.display()
    );
    fixture
}

/// A page as main read it, recorded in `fixtures/pdf/drawn.tsv`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Drawn {
    /// The sha256, in lower-case hex, of the JPEG main drew.
    Jpeg(String),
    /// What followed `"{path}: "` in main's refusal.
    Refused(String),
}

/// Every line of `drawn.tsv`: by file and page from 1, each page of each
/// fixture main opened, and page 1's refusal for a file refused at open.
///
/// # Panics
///
/// Naming the line, on a line it cannot read.
#[must_use]
pub fn drawn_on_main() -> Vec<(String, usize, Drawn)> {
    let path = pdf_fixtures_dir().join("drawn.tsv");
    let text = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("reading {}: {e}", path.display()));
    let line_of = |index: usize, line: &str| -> (String, usize, Drawn) {
        let malformed = || format!("{}:{}: {line:?}", path.display(), index + 1);
        let page = |text: &str| -> usize {
            text.parse()
                .unwrap_or_else(|_| panic!("{}: not a page", malformed()))
        };
        match line.split('\t').collect::<Vec<_>>()[..] {
            [file, number, "refused", text] => (
                file.to_owned(),
                page(number),
                Drawn::Refused(text.to_owned()),
            ),
            [file, number, sha] if is_sha256(sha) => {
                (file.to_owned(), page(number), Drawn::Jpeg(sha.to_owned()))
            }
            _ => panic!("{}: not a drawn line", malformed()),
        }
    };
    text.lines()
        .enumerate()
        .map(|(index, line)| line_of(index, line))
        .collect()
}

/// Page `index`, from 0, of the PDF at `pdf`, drawn by a helper started as
/// `program` with `args`, under the shipped limits but for a drawing
/// allowance of `drawing_allowance` bytes: the JPEG a server reading
/// through that helper serves. The helper is let go after the one page.
///
/// # Errors
///
/// The sentence a reader is told, from the stamp, the open or the page.
#[cfg(pdf)]
pub fn draw_pdf_page_with(
    program: &Path,
    args: &[&str],
    pdf: &Path,
    index: usize,
    drawing_allowance: u64,
) -> Result<Vec<u8>, String> {
    use crate::pdf::Limits;
    use crate::pdf::process::{Helper, HelperCommand};
    let limits = Limits {
        drawing_allowance,
        ..Limits::DEFAULT
    };
    let command = HelperCommand::new(
        program.to_path_buf(),
        args.iter().map(std::ffi::OsString::from).collect(),
    );
    let stamp = crate::FileStamp::of_path(pdf)?;
    let (mut helper, _) = Helper::open(&command, pdf, stamp, &limits)
        .map_err(|failure| failure.sentence().to_owned())?;
    helper
        .page(pdf, index, limits.page_deadline)
        .map_err(|failure| failure.sentence().to_owned())
}

/// The variable under which a test binary run as a PDF helper runs one: the
/// test [`crate::pdf_helper_entry`] writes reads it.
pub const PDF_HELPER_TEST: &str = "TAIYAKU_PDF_HELPER_TEST";

/// Writes `pdf_helper_process`, the test another crate's PDF helpers run
/// as, into the module it is invoked in. That must be the crate's
/// `src/tests.rs`: [`use_this_test_binary_as_pdf_helper`] names the test
/// `tests::pdf_helper_process`. Run any other way, the test does nothing.
#[macro_export]
macro_rules! pdf_helper_entry {
    () => {
        /// The PDF helper this crate's tests start: this binary, run with
        /// only this test and the variable set.
        #[test]
        #[ignore = "the PDF helper process the other tests start, run by them alone"]
        fn pdf_helper_process() {
            if ::std::env::var_os($crate::test_support::PDF_HELPER_TEST).is_some() {
                $crate::run_pdf_helper();
            }
        }
    };
}

/// Makes this test binary, from now on in this process, the program every
/// PDF helper starts as: run with only `tests::pdf_helper_process`, the test
/// [`crate::pdf_helper_entry`] writes, and [`PDF_HELPER_TEST`] set. Another
/// crate's test binary has no `__pdf-helper` subcommand, so a helper started
/// as the shipped one never says hello, and its open is one to try later.
/// This crate's own tests start their helpers as their own binary whatever
/// this says. Does nothing in a build that reads no PDF.
pub fn use_this_test_binary_as_pdf_helper() {
    #[cfg(pdf)]
    crate::pdf::process::use_this_test_binary();
}

/// How the helpers started for the files under a directory open them: see
/// [`pdf_opens_under`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PdfOpens {
    /// Under the limits any other file's open is held to.
    AsUsual,
    /// With no time to: the open is stopped at its deadline, one to try
    /// later.
    TimeOut,
    /// Held to no memory past the file's bytes: an open that needs more dies
    /// of memory, and the file is unreadable. Known to refuse
    /// [`copy_padded_pdf_fixture`]'s copy, where a small file's open may fit.
    RunOutOfMemory,
}

/// Has the helper the document cache starts as it opens a file under `dir`
/// open it as `opens` says, where [`PdfOpens::AsUsual`] forgets `dir`; a
/// test names its own, so tests at once in one process stay apart. The
/// cache starts one so for a count, as a scan's is, and for a read of a
/// file whose page count it does not remember. Any other helper, a job's
/// after a stop or where the read started none, opens under the cache's
/// limits. Does nothing in a build that reads no PDF.
pub fn pdf_opens_under(dir: &Path, opens: PdfOpens) {
    #[cfg(pdf)]
    crate::pdf::process::open_under(dir, opens);
    #[cfg(not(pdf))]
    let _ = (dir, opens);
}

/// How many PDF helpers this process has started for the file at `path`:
/// none in a build that reads no PDF.
#[must_use]
pub fn pdf_helpers_started(path: &Path) -> usize {
    #[cfg(pdf)]
    let started = crate::pdf::process::helpers_started(path);
    #[cfg(not(pdf))]
    let started = {
        let _ = path;
        0
    };
    started
}

/// `fixtures/pdf/<file>` copied to `to`, its directories made, and read
/// from now on by helpers started as this test binary
/// ([`use_this_test_binary_as_pdf_helper`]). A fresh copy's stamp, and the
/// helpers started for it, are its test's own.
///
/// # Panics
///
/// If the fixture does not copy.
#[must_use]
pub fn copy_pdf_fixture(file: &str, to: &Path) -> PathBuf {
    copy_pdf_fixture_with_blanks(file, to, 0)
}

/// [`copy_pdf_fixture`], with 8 MiB of blanks after the file's end: a file
/// that opens under the usual limits and needs more than its own bytes to,
/// so [`PdfOpens::RunOutOfMemory`] refuses it.
///
/// # Panics
///
/// If the fixture does not copy.
#[must_use]
pub fn copy_padded_pdf_fixture(file: &str, to: &Path) -> PathBuf {
    copy_pdf_fixture_with_blanks(file, to, 8 * 1024 * 1024)
}

/// `fixtures/pdf`, where every PDF fixture and `drawn.tsv` are.
fn pdf_fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/pdf")
}

fn copy_pdf_fixture_with_blanks(file: &str, to: &Path, blanks: usize) -> PathBuf {
    let from = pdf_fixtures_dir().join(file);
    let mut bytes =
        std::fs::read(&from).unwrap_or_else(|e| panic!("reading {}: {e}", from.display()));
    bytes.resize(bytes.len() + blanks, b' ');
    if let Some(parent) = to.parent() {
        std::fs::create_dir_all(parent)
            .unwrap_or_else(|e| panic!("creating {}: {e}", parent.display()));
    }
    std::fs::write(to, &bytes).unwrap_or_else(|e| panic!("writing {}: {e}", to.display()));
    use_this_test_binary_as_pdf_helper();
    to.to_path_buf()
}
