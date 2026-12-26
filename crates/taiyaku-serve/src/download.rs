//! Downloading a member's own bytes, and an edition as one streamed CBZ.
//!
//! Spec C2, `docs/superpowers/specs/2026-08-23-library-download-design.md`.
//! `cbz.rs` is the layout and `taiyaku_library::comicinfo` is the metadata
//! document; this module is the HTTP part — which shape of body, what headers,
//! and which of the two guards refused.

/// What a downloaded file is called.
///
/// `Series - v01 (raw).cbz`. Series, because that is what groups a downloads
/// directory; the work title when there is no series, as for a book standing
/// alone and every hand-imported work (`import` never writes `series_id`).
/// Both come from names on disk or from text typed by hand, with no
/// validation, so either can sanitise to something with no usable character
/// in it at all — not only `"..."` (empty after `safe`), but `"/"` or
/// `"---"` too (non-empty after `safe`, but pure punctuation, which reads as
/// nothing to a person); when that happens the stem falls through to the
/// title, and if the title is equally unusable, to a constant, `download`,
/// rather than emit a name built from separators alone. Whatever stem wins
/// has its leading dashes, dots and whitespace stripped afterward, so `"- Real
/// Title"`, usable because it has an `R` in it, cannot leave the filename
/// starting with `-`; a leading `-` reads as a flag to ordinary shell tools.
/// An opening bracket stays, because it is part of the name: `[Group] Title`
/// and `(C99) Title` sort and read by it. No volume drops the segment
/// rather than claiming volume 0; a non-finite volume does too, since it has
/// no meaningful two-digit rendering.
///
/// **`extension` is the caller's, not this function's**, because a
/// single-member edition served byte for byte may not be a comic archive at
/// all: `scan_entry.format` admits `pdf` and both epub kinds, and a `.cbz` on
/// a PDF would be a lie told in the filename as well as in the `Content-Type`.
/// Spec §7.
pub(crate) fn download_name(
    series: Option<&str>,
    volume: Option<f64>,
    title: &str,
    label: &str,
    extension: &str,
) -> String {
    // Usable, not merely non-empty: `/` sanitises to `-`, which is non-empty
    // but reads as nothing to a person.
    let usable = |s: &str| s.chars().any(char::is_alphanumeric);
    let safe_series = series.map(safe).filter(|s| usable(s));
    let safe_title = || {
        let t = safe(title);
        usable(&t).then_some(t)
    };
    let stem = strip_leading_separators(
        &safe_series
            .or_else(safe_title)
            .unwrap_or_else(|| "download".to_string()),
    );
    // A non-finite volume (`INFINITY` can round-trip through a SQLite REAL
    // column; NaN cannot, since rusqlite converts a bound NaN to NULL) has
    // no sensible rendering, so it is treated the same as no volume at all
    // rather than risk `volume_text` printing something like `"vNaN"`.
    let volume_part = volume
        .filter(|v| v.is_finite())
        .map_or_else(String::new, |v| format!(" - v{}", volume_text(v)));
    format!("{stem}{volume_part} ({}).{extension}", safe(label))
}

/// A path component nothing can escape from.
///
/// Separators and control characters become `-`; leading dots and the
/// whitespace around them are stripped, repeatedly, until nothing more comes
/// off — so no interleaving of the two (`. .hidden`, `.. . x`) leaves a dot in
/// front, and a title cannot make the download a hidden file. This can strip
/// a title down to the empty string (`"..."` has nothing else in it); that is
/// `download_name`'s problem to catch, not this function's. A title that
/// arrived from a filename can hold anything a filename can, which is why the
/// replacement is not optional.
fn safe(text: &str) -> String {
    let replaced: String = text
        .chars()
        .map(|c| {
            if c == '/' || c == '\\' || c == ':' || c.is_control() {
                '-'
            } else {
                c
            }
        })
        .collect();
    let mut stripped = replaced.trim().to_string();
    loop {
        let next = stripped.trim_start_matches('.').trim().to_string();
        if next == stripped {
            break;
        }
        stripped = next;
    }
    stripped
}

/// Strips `-`, `.` and whitespace from the front of a stem.
///
/// A leading `-` is parsed as a flag by ordinary shell tools, and `safe` writes
/// one for a leading separator, so no name `download_name` builds may begin
/// with one. The dot and the whitespace are here as well as in `safe` because
/// taking a dash off can expose them; one predicate covers all three, so one
/// pass is enough. Everything else is the name's own: taking `[` from
/// `[Oshi no Ko]` would leave its `]` unmatched.
fn strip_leading_separators(stem: &str) -> String {
    stem.trim_start_matches(|c: char| c == '-' || c == '.' || c.is_whitespace())
        .to_string()
}

/// The `Content-Disposition` for a download, in both forms RFC 6266 allows.
///
/// **Both, not one.** This library's titles are routinely non-ASCII
/// (`五等分の花嫁`, for one), and a client that understands only the quoted
/// `filename=` must still get something usable, while one that understands
/// `filename*` must get the real name. The quoted form replaces each character
/// that will not fit in it with `_`, which can leave little of the name; that
/// is why it is the fallback and not the answer.
pub(crate) fn content_disposition(name: &str) -> String {
    let ascii: String = name
        .chars()
        .map(|c| {
            if c.is_ascii() && c != '"' && c != '\\' && !c.is_control() {
                c
            } else {
                '_'
            }
        })
        .collect();
    let mut encoded = String::with_capacity(name.len() * 3);
    for byte in name.as_bytes() {
        let c = *byte as char;
        if c.is_ascii_alphanumeric() || matches!(c, '-' | '.' | '_' | '~') {
            encoded.push(c);
        } else {
            let _ = std::fmt::Write::write_fmt(&mut encoded, format_args!("%{byte:02X}"));
        }
    }
    format!("attachment; filename=\"{ascii}\"; filename*=UTF-8''{encoded}")
}

use std::sync::Arc;

use axum::{
    extract::{Path as AxPath, State},
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
};
use bytes::Bytes;
use taiyaku_library::import::volume_text;
use taiyaku_read::MemberAt;

use crate::fingerprint_pass::Pass;
use crate::{ServeState, cbz};

/// The registered type for a comic archive, and what an OPDS client matches
/// its acquisition link against.
pub(crate) const CBZ_TYPE: &str = "application/vnd.comicbook+zip";

/// The registered type for a comic archive that is a RAR.
const CBR_TYPE: &str = "application/vnd.comicbook-rar";

/// The registered type for an EPUB.
const EPUB_TYPE: &str = "application/epub+zip";

/// What a file is sent as when nothing more is known of it.
const OCTET_STREAM: &str = "application/octet-stream";

/// Every member of an edition, resolved against the document's own directory.
///
/// The other half of [`passthrough_as`]'s job: it builds that test's
/// input, so the root rule — and the scanned-work case where these paths are
/// already absolute and the join is the identity — is not written out again in
/// each caller.
pub(crate) fn member_paths(
    work: &crate::Work,
    edition: &taiyaku_core::Edition,
) -> Vec<std::path::PathBuf> {
    let root = work
        .path
        .parent()
        .unwrap_or(std::path::Path::new("."))
        .to_path_buf();
    edition.members.iter().map(|m| root.join(&m.path)).collect()
}

/// The extension and the type a **passthrough** download of these members
/// would be sent with, or `None` where the download is generated.
///
/// One member that is a file is served byte for byte, and §7's rule is that
/// its type and its extension follow the bytes rather than the route: a
/// single-member edition can be a PDF or an EPUB, and serving one as
/// [`CBZ_TYPE`] under a `.cbz` name would be a lie told twice. Everything
/// else is generated, and generated output is always a `STORE` zip.
///
/// Extracted so [`prepare`] and [`advertised_type`] cannot disagree. A feed
/// advertising one type while the route sends another is that same lie in a
/// third place.
fn passthrough_as(
    library: &taiyaku_library::Library,
    paths: &[std::path::PathBuf],
) -> Option<(String, &'static str)> {
    (paths.len() == 1 && paths[0].is_file()).then(|| sent_as(library, &paths[0]))
}

/// The format of the file at `path`: the one a scan sniffed it as (plan D6),
/// where the file has the size and mtime that scan saw, or else what it sniffs
/// as now. Not the name's, because names lie both ways: a RAR is often named
/// `.cbz` and a zip `.cbr`. `None` where it cannot be read.
fn format_of(
    library: &taiyaku_library::Library,
    path: &std::path::Path,
) -> Option<taiyaku_read::Format> {
    // The connection is held for neither the stat nor a sniff, which may each
    // wait on a network share.
    let stamp = taiyaku_library::fingerprints::stamp_of(path);
    let stored = stamp.and_then(|stamp| stored_format(&library.read(), path, stamp));
    stored.or_else(|| taiyaku_read::sniff(path).ok())
}

/// The extension and the type the file at `path` is sent with: those of its
/// [`format_of`].
///
/// Its own extension is kept where it names that format, as `.zip` names a zip,
/// and otherwise replaced. Only bytes that match no signature take their type
/// from the name; a 7-Zip or tar archive, which this server reads nothing of,
/// is sent as bytes under its own name.
fn sent_as(library: &taiyaku_library::Library, path: &std::path::Path) -> (String, &'static str) {
    use taiyaku_read::Format;
    let format = format_of(library, path);
    let own = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("cbz")
        .to_ascii_lowercase();
    let (names, content_type): (&[&str], _) = match format {
        Some(Format::Zip) => (&["cbz", "zip"], CBZ_TYPE),
        Some(Format::Rar) => (&["cbr", "rar"], CBR_TYPE),
        Some(Format::Pdf) => (&["pdf"], "application/pdf"),
        Some(Format::EpubFixed | Format::EpubReflow) => (&["epub"], EPUB_TYPE),
        Some(Format::SevenZip | Format::Tar | Format::Dir) => (&[], OCTET_STREAM),
        Some(Format::Unknown) | None => (&[], type_for(&own)),
    };
    let extension = match names.first() {
        Some(first) if !names.contains(&own.as_str()) => (*first).to_owned(),
        _ => own,
    };
    (extension, content_type)
}

/// The format a scan sniffed the file at `path` as, from the row of its
/// `stamp`, its size and mtime, under the latest seen library directory to
/// hold it: a file converted in place is not what an older row describes.
/// `None` where there is none or the store fails; [`format_of`] then sniffs.
///
/// A scanned member's path is its directory's with the entry's joined on
/// (`derive`'s `Candidate`), so taking the directory back off finds the entry
/// on `scan_entry`'s `UNIQUE (root_id, rel_path)`, as
/// `proposals::edition_formats` does; `rtrim` is for a directory that is `/`.
fn stored_format(
    conn: &rusqlite::Connection,
    path: &std::path::Path,
    (size, mtime): (i64, i64),
) -> Option<taiyaku_read::Format> {
    let path = path.to_str()?;
    conn.query_row(
        "SELECT e.format FROM root r
           JOIN scan_entry e ON e.root_id = r.id
            AND e.rel_path = substr(?1, length(rtrim(r.path, '/')) + 2)
          WHERE substr(?1, 1, length(rtrim(r.path, '/')) + 1) = rtrim(r.path, '/') || '/'
            AND e.format IS NOT NULL AND e.size = ?2 AND e.mtime = ?3
          ORDER BY e.last_seen DESC
          LIMIT 1",
        rusqlite::params![path, size, mtime],
        |row| row.get::<_, String>(0),
    )
    .ok()
    .and_then(|token| taiyaku_read::Format::from_token(&token))
}

/// What a download of this edition would answer with as its `Content-Type`.
///
/// For [`crate::opds::work_feed`]'s acquisition link, which has to declare
/// the type the route will actually send rather than a constant.
///
/// **Falls back to [`CBZ_TYPE`] rather than failing.** A member missing from
/// disk must not turn one bad edition into a 500 for a whole work's feed,
/// and an entry advertising the wrong type for material that is not there is
/// no worse than a page link to it, which for a *local* member would also 404.
/// (Not for a Stump-only member, where the page link resolves through
/// `PageSource` and this route does not — see `opds::work_feed`, which states
/// that asymmetry where the link is built.)
///
/// The cost, in a feed that otherwise touches no disk, is `metadata` calls and
/// a look in the store per edition of one member, and a sniff where the store
/// has no format for the file as it is; an edition of several is generated and
/// asks nothing. It buys the feed and the route being unable to drift apart.
///
/// **It blocks, so the feed asks it on the blocking pool**, through
/// `opds::advertised_types` — O120.
pub(crate) fn advertised_type(
    library: &taiyaku_library::Library,
    work: &crate::Work,
    edition: &taiyaku_core::Edition,
) -> &'static str {
    match passthrough_as(library, &member_paths(work, edition)) {
        Some((_, content_type)) => content_type,
        // An edition of several holding a PDF too, though `prepare` refuses
        // it (PDF spec §9): an OPDS entry must carry an acquisition link, and
        // that one's refusal names the member downloads instead.
        None => CBZ_TYPE,
    }
}

/// What a file's name says it is: the type [`sent_as`] gives a file whose
/// bytes match no signature, which leaves the name the only word on it.
///
/// **Everywhere else the type follows the bytes, not the route or the name.**
/// A single-member edition may not be a comic archive at all — it may be a
/// PDF or an EPUB — and calling a PDF `application/vnd.comicbook+zip` would be
/// a lie told in the header as well as in the filename. Spec §7. Only the
/// *generated* path is unconditionally [`CBZ_TYPE`], because there the
/// container is this module's own.
fn type_for(extension: &str) -> &'static str {
    match extension {
        "cbz" | "zip" => CBZ_TYPE,
        "pdf" => "application/pdf",
        "epub" => EPUB_TYPE,
        "cbr" | "rar" => CBR_TYPE,
        _ => OCTET_STREAM,
    }
}

/// How much unsent output the producer may run ahead by, in chunks.
///
/// The channel is the backpressure: a bounded sender blocks the blocking
/// thread when the client is slower than the disk, which is what keeps a
/// 1.49 GB volume out of memory. Eight is enough that a fast client never
/// waits on a page read.
///
/// **A chunk, not a page.** Both download shapes send in [`CHUNK_SIZE`] pieces,
/// so a slot is at most one chunk whichever shape produced it, and the
/// high-water mark this constant bounds is `CHANNEL_DEPTH` × `CHUNK_SIZE` —
/// about 512 KB — plus the one page still being read, not `CHANNEL_DEPTH`
/// pages. This corpus's pages run 100 KB–3 MB, with ~430 MB outliers in the
/// Color Walk art books (`taiyaku-read`'s `MAX_ENTRY_CAPACITY_HINT`): eight of
/// those queued at once would be 3.4 GB, larger than the 1.49 GB volume this
/// channel exists to keep out of memory.
pub(crate) const CHANNEL_DEPTH: usize = 8;

/// The size of one piece of output, for both download shapes.
///
/// `passthrough` reads its file this way and `generated` is chunked to match.
/// Below this a fast local disk pays more syscalls for no benefit a bounded
/// channel does not already provide; above it a slow client's queue holds more
/// per slot than [`CHANNEL_DEPTH`] was chosen to bound.
pub(crate) const CHUNK_SIZE: usize = 64 * 1024;

/// How long the producer waits for one send to be accepted before treating
/// the client as gone rather than merely slow.
///
/// **Idle, not total.** [`send_with_timeout`] is called once per
/// [`CHUNK_SIZE`] piece, and the clock restarts on every one it accepts, so
/// this can never cap how long a whole download takes — a legitimate
/// 1.49 GB volume over a slow link must be free to run for hours. It only
/// fires on *silence*.
///
/// **The number, derived rather than picked.** The producer sends
/// [`CHUNK_SIZE`] (64 KiB) pieces. A client that accepts one chunk every `T`
/// seconds is reading at `65536 / T` bytes/sec; at `T` = 600 s (ten minutes)
/// that is about 109 bytes/sec. Ten minutes with *no* chunk accepted
/// therefore means the connection has sustained under ~110 bytes/sec for the
/// whole of that window — not a slow reader on mobile data, a dead one:
/// hyper has stopped polling under TCP backpressure because nothing is
/// reading the socket at all (`DOWNLOAD_LIMIT`'s doc comment below has the
/// mechanism). Ten minutes clears any plausible legitimate stall — a phone
/// locking, a handoff between cell towers — by a wide margin, while still
/// being short enough that a handful of stalled clients cannot wedge the
/// server for an unbounded time.
const IDLE_SEND_TIMEOUT: std::time::Duration = std::time::Duration::from_mins(10);

/// How many downloads — each an open archive and, for a generated download,
/// one page fully in memory while it streams — may run at once.
///
/// **`cover.rs`'s `GENERATION_LIMIT` is the precedent, not the mechanism.**
/// That one is a `limit::PrioritySemaphore`, a queue of three lanes, because
/// a page a reader waits on must go before the tiles and covers queued ahead
/// of it. Downloads have no such order among them, so [`DOWNLOAD_LIMIT`] is a
/// `tokio::sync::Semaphore` instead — already a dependency (`sync` feature),
/// no `Cargo.lock` change — awaited right where the permit is needed:
/// before the producer thread is even spawned, rather than inside it. That
/// bounds the thread count itself, not merely what an already-spawned
/// thread holds, and costs no idle OS thread parked on a permit that is not
/// free yet.
///
/// **The number.** With `CHANNEL_DEPTH` counting chunks, a generated
/// download's peak is dominated by one page `Vec` — this corpus's measured
/// worst case is the Color Walk art books at ~430 MB (`docs/notes.md`,
/// `MAX_ENTRY_CAPACITY_HINT`'s own doc comment) — the same order of
/// magnitude as the decoded buffer `GENERATION_LIMIT` was sized against. Four
/// permits bounds the aggregate at roughly four such pages — under 2 GB in the
/// worst realistic case — while still letting more than one reader download at
/// once without queuing behind a single slow transfer, which two permits would
/// risk on a server with more than one occasional reader.
///
/// **This is a reasoned starting point, not a measured one, and that
/// distinction matters.** `GENERATION_LIMIT` cites an actual measurement.
/// Nothing measured concurrent *downloads*: no deployment's available memory is
/// recorded anywhere in this repository, and no session log shows how many
/// readers download at once. Four is reached by extending `GENERATION_LIMIT`'s
/// own method to the one number available — the corpus's largest page — rather
/// than invented outright; what would settle it properly is either the target
/// deployment's memory budget or an observed concurrent-download count, and
/// neither exists.
///
/// **The cap needs [`IDLE_SEND_TIMEOUT`], applied to every send through
/// [`send_with_timeout`].** A client that stops reading — not merely a slow one
/// — would otherwise leave a producer thread parked in a send indefinitely,
/// holding whichever permit it acquired here. This semaphore alone bounds how
/// many threads can be stuck that way at once and what each one holds
/// meanwhile; it does not reclaim a thread from a connection that never comes
/// back. Without the timeout, four such clients would hold all four permits and
/// every other reader's download — not merely that client's — would block
/// behind them, turning a per-connection leak into a whole-server outage at
/// exactly the threshold meant to bound memory.
///
/// **A guessed number is dangerous, and [`IDLE_SEND_TIMEOUT`] is not guessed.**
/// Panels, the OPDS client this feed exists for, can stall for reasons
/// indistinguishable from a hostile client inside any one send — a phone
/// locking, a handoff between towers — and nothing in this repository measures
/// how long that legitimate case runs. What makes a timeout safe without that
/// measurement is arithmetic: [`IDLE_SEND_TIMEOUT`]'s own doc comment derives
/// ten minutes from this module's chunk size, not from any observed stall, and
/// ten minutes of zero progress on a 64 KiB chunk is under 110 bytes/sec
/// sustained — no plausible legitimate reader, and nowhere near what a tower
/// handoff or a locked phone costs.
///
/// **The timeout is idle, not total.** It is reset by every accepted send, so
/// it cannot sever a real reader mid-volume the way a total-duration cap would;
/// it only reclaims the thread and the permit from a connection that is
/// provably gone.
const MAX_CONCURRENT_DOWNLOADS: usize = 4;

/// The semaphore [`MAX_CONCURRENT_DOWNLOADS`] describes. `const_new` rather
/// than `Arc` + a lazily-initialised heap allocation: a `'static` semaphore
/// hands out `SemaphorePermit<'static>`, which is `Send` and moves into the
/// producer thread's closure exactly as an owned permit would.
static DOWNLOAD_LIMIT: tokio::sync::Semaphore =
    tokio::sync::Semaphore::const_new(MAX_CONCURRENT_DOWNLOADS);

/// One of [`DOWNLOAD_LIMIT`]'s permits.
type Permit = tokio::sync::SemaphorePermit<'static>;

#[cfg(test)]
thread_local! {
    /// How often a request polled on this thread has come to the wait for a
    /// permit, for a test that acts while one waits. Of this thread alone, as
    /// other tests' downloads wait for the same permits.
    static WAITS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// An `mpsc` receiver as the `Stream` `Body::from_stream` wants.
///
/// Hand-written rather than pulling in `tokio-stream`: the workspace's
/// dependency set is deliberately short enough to quote in `docs/status.md`,
/// and this is the whole of what that crate would be used for here.
///
/// Each chunk it hands the body marks a reader: the handler's own mark lapses
/// while the body is still sent (O342), and a stalled client stops marking.
struct ChannelStream {
    rx: tokio::sync::mpsc::Receiver<Result<Bytes, std::io::Error>>,
    pass: Arc<Pass>,
}

impl futures_core::Stream for ChannelStream {
    type Item = Result<Bytes, std::io::Error>;

    fn poll_next(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Self::Item>> {
        let polled = self.rx.poll_recv(cx);
        if let std::task::Poll::Ready(Some(_)) = &polled {
            self.pass.reader_seen();
        }
        polled
    }
}

/// What the route decided to send, before it sends any of it.
enum Shape {
    /// One member's own bytes, from this file, whose length and `tag` are read
    /// off the same handle; `path` names it in a message.
    Passthrough {
        file: std::fs::File,
        path: std::path::PathBuf,
        length: u64,
        content_type: &'static str,
        /// [`passthrough_tag`]'s `ETag` for the file, if it is sent with one.
        tag: Option<String>,
    },
    /// A `STORE` zip built from these members, in this order.
    Generated {
        plan: cbz::Plan,
        /// Each member's absolute path, in order. The metadata document is
        /// entry 0 and is not a member.
        members: Vec<(std::path::PathBuf, Option<taiyaku_read::LeftOut>)>,
        comic_info: Vec<u8>,
        /// [`generated_tag`]'s `ETag` for the zip.
        tag: String,
    },
}

/// A strong `ETag` in the making: a SHA-256 over its parts, each behind its
/// length, so no two lists of parts hash as one.
struct Tag(sha2::Sha256);

impl Tag {
    /// A tag of `kind`, which keeps a file's tag apart from a zip's.
    fn of(kind: &str) -> Self {
        Self(<sha2::Sha256 as sha2::Digest>::new()).with(kind.as_bytes())
    }

    fn with(mut self, part: &[u8]) -> Self {
        use sha2::Digest as _;
        self.0.update((part.len() as u64).to_le_bytes());
        self.0.update(part);
        self
    }

    fn quoted(self) -> String {
        use sha2::Digest as _;
        use std::fmt::Write as _;
        let hex = self.0.finalize().iter().fold(String::new(), |mut hex, b| {
            let _ = write!(hex, "{b:02x}");
            hex
        });
        format!("\"{hex}\"")
    }
}

/// A file's length and modification time, as a tag hashes them: the pair a
/// scan trusts, to the second, to say a file it hashed holds the same bytes.
fn stamp(meta: &std::fs::Metadata) -> Vec<u8> {
    let modified = meta
        .modified()
        .ok()
        .and_then(|at| at.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |since| since.as_nanos());
    [&meta.len().to_le_bytes()[..], &modified.to_le_bytes()[..]].concat()
}

/// The file at `path`, opened, and the metadata of what was opened.
fn opened(path: &std::path::Path) -> Result<(std::fs::File, std::fs::Metadata), String> {
    let file = std::fs::File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let meta = file
        .metadata()
        .map_err(|e| format!("{}: {e}", path.display()))?;
    Ok((file, meta))
}

/// The `ETag` of one member sent as it is: the library's digest of it and the
/// file's [`stamp`], so it changes when a scan hashes other bytes there and
/// when the file is replaced before one has. `None` for an EPUB.
fn passthrough_tag(content_type: &str, sha256: &str, meta: &std::fs::Metadata) -> Option<String> {
    // The iOS app opens a cached EPUB it holds no tag for at once, on its
    // SHA-256 alone. One it holds a tag for it asks the server about before
    // each opening, and a server that does not answer keeps the reader waiting
    // until the request times out.
    if content_type == EPUB_TYPE {
        return None;
    }
    let tag = Tag::of("file").with(sha256.as_bytes()).with(&stamp(meta));
    Some(tag.quoted())
}

/// The `ETag` of a generated zip: every byte [`generated`] writes that is not
/// a page (each local header, the metadata document and the trailer, which
/// state each page's name, length and CRC-32), then each member's digest and
/// `stamp`, empty for a directory. Two zips of one tag differ only in a page
/// that kept its length and CRC-32, in a member that kept its stamp.
fn generated_tag(plan: &cbz::Plan, comic_info: &[u8], members: &[(&str, Vec<u8>)]) -> String {
    let mut tag = Tag::of("zip");
    for index in 0..plan.entries().len() {
        tag = tag.with(&plan.local_header(index));
    }
    tag = tag.with(comic_info).with(&plan.trailer());
    for (sha256, stamp) in members {
        tag = tag.with(sha256.as_bytes()).with(stamp);
    }
    tag.quoted()
}

/// A download is one file, not a per-reader document — but it is still
/// per-*grant*, so `private` stays and only `no-store` goes: a client may
/// keep the volume it just fetched, and asks again before using it. Both routes
/// answer an `If-None-Match` that names the download's tag with a `304`.
const DOWNLOAD_CACHE_CONTROL: &str = "private, no-cache";

/// `GET /api/works/{slug}/{edition}/download`.
///
/// Spec C2 §2, §3, §5. The order of the two guards is the design: the root
/// grant answers 404 because an edition outside the grant does not admit that
/// it exists, and `can_download` answers 403 because "you may see this and may
/// not have it" is a different fact that a 404 would lie about.
///
/// `#[expect(clippy::result_large_err)]` for the reason `put_notes` and
/// `patch_alignments` in `routes.rs` already carry it (there as `#[allow]`):
/// the closure below resolves `prepare`'s
/// `Result<(Shape, String), Response>`, and clippy checks each closure as its
/// own item, so the attribute has to sit on this enclosing fn rather than on
/// `prepare` alone.
#[expect(
    clippy::result_large_err,
    reason = "the closure below resolves prepare's \
              Result<(Shape, String), Response>, and a Response is 128 \
              bytes; every refusal prepare can produce already is one, for \
              the same reason NoSuchWork and NotAPageIndex exist elsewhere \
              in this crate"
)]
pub(crate) async fn edition(
    State(state): State<Arc<ServeState>>,
    AxPath((slug, edition_key)): AxPath<(String, String)>,
    headers: HeaderMap,
    extensions: axum::http::Extensions,
) -> Response {
    state.fingerprints.reader_seen();
    let view = match crate::view::of_edition(&state, &extensions, &slug, &edition_key).await {
        Ok(view) => view,
        Err(refusal) => return refusal,
    };
    if let Some(refusal) = crate::routes::refuse_if_cannot_download(&extensions) {
        return refusal;
    }

    let pass = Arc::clone(&state.fingerprints);
    answer(pass, headers, move || prepare(&state, &slug, &view)).await
}

/// What both handlers answer once an account may have the file: `prepare`'s
/// refusal, a `304`, a `416`, or the download.
///
/// A file passed through is prepared again if the request waited for a permit:
/// one replaced in that time, which has no bound, would go out under the tag
/// of the file before it, to be joined to a part of that. A handle held open
/// through the wait would not show a file rewritten in place. A generated zip
/// is prepared once: [`generated`] holds each page to the plan its tag is of.
#[expect(
    clippy::result_large_err,
    reason = "the spawn_blocking closure below resolves judged's \
              Result<_, Response>, and a Response is 128 bytes; every \
              refusal it can produce already is one"
)]
async fn answer<P>(pass: Arc<Pass>, headers: HeaderMap, prepare: P) -> Response
where
    P: Fn() -> Result<(Shape, String), Response> + Send + Sync + 'static,
{
    let request = Arc::new((prepare, headers));
    let mut waited_for: Option<Permit> = None;
    let (permit, shape, sent) = loop {
        // Everything that can fail happens here, on a blocking thread, before
        // the body exists — because once the body has begun a failure cannot
        // become a status code. Spec §5.
        let judgement = {
            let (request, held) = (Arc::clone(&request), waited_for.take());
            tokio::task::spawn_blocking(move || judged(&request.0, &request.1, held)).await
        };
        let (free, shape, sent) = match judgement {
            Ok(Ok(judged)) => judged,
            Ok(Err(refusal)) => return refusal,
            Err(e) => {
                return crate::routes::panicked("preparing the download", &e);
            }
        };

        // Awaited here, before the producer thread exists at all — see
        // `DOWNLOAD_LIMIT`'s own doc comment for why this bounds the thread
        // count itself rather than merely what an already-spawned thread holds.
        let permit = if let Some(permit) = free {
            permit
        } else {
            #[cfg(test)]
            WAITS.set(WAITS.get() + 1);
            DOWNLOAD_LIMIT
                .acquire()
                .await
                .expect("DOWNLOAD_LIMIT is never closed")
        };
        if let Some(shape) = shape {
            break (permit, shape, sent);
        }
        waited_for = Some(permit);
    };

    // Captured here, inside the async handler, and moved into the producer
    // thread below — not obtained from inside that thread, which is never a
    // tokio worker and would panic if it tried `Handle::current()` itself.
    // `send_with_timeout`'s doc comment has the reasoning.
    let handle = tokio::runtime::Handle::current();

    let (tx, rx) = tokio::sync::mpsc::channel(CHANNEL_DEPTH);
    let (from, upto) = (sent.from, sent.upto);
    std::thread::Builder::new()
        .name("taiyaku-download".to_string())
        .spawn(move || {
            let _permit = permit;
            produce(shape, from, upto, &tx, &handle);
        })
        .expect("spawning the download producer");

    streamed(rx, pass, &sent)
}

/// `prepare`'s download, judged against the request's `headers`, and a permit
/// for it: `held`, or one that is free. In the `Err`, what to answer instead.
///
/// The shape is `None` for a file passed through that has to wait. It is closed
/// here, as it is under a `304` or a `416`: like the `stat` of O120, a close
/// can block on a network mount, so none is left to an async worker.
#[expect(
    clippy::result_large_err,
    reason = "a Response is 128 bytes and every refusal this function can \
              produce already is one"
)]
fn judged(
    prepare: &impl Fn() -> Result<(Shape, String), Response>,
    headers: &HeaderMap,
    held: Option<Permit>,
) -> Result<(Option<Permit>, Option<Shape>, Sent), Response> {
    let (shape, name) = prepare()?;
    let (total, content_type, tag) = match &shape {
        Shape::Passthrough {
            length,
            content_type,
            tag,
            ..
        } => (*length, *content_type, tag.clone()),
        Shape::Generated { plan, tag, .. } => (plan.len(), CBZ_TYPE, Some(tag.clone())),
    };

    if let Some(tag) = &tag
        && crate::routes::if_none_match_hits(headers, tag)
    {
        return Err(crate::routes::not_modified(
            tag,
            Some(DOWNLOAD_CACHE_CONTROL),
        ));
    }
    let Ok((from, upto, partial)) = range_to_send(headers, total, tag.as_deref()) else {
        return Err((
            StatusCode::RANGE_NOT_SATISFIABLE,
            [(header::CONTENT_RANGE, format!("bytes */{total}"))],
            "that range is not inside this file",
        )
            .into_response());
    };

    let permit = held.or_else(|| DOWNLOAD_LIMIT.try_acquire().ok());
    let kept = permit.is_some() || matches!(shape, Shape::Generated { .. });
    let sent = Sent {
        from,
        upto,
        total,
        partial,
        content_type,
        name,
        tag,
    };
    Ok((permit, kept.then_some(shape), sent))
}

/// What a download's headers state, gathered so the two handlers say it once.
struct Sent {
    from: u64,
    upto: u64,
    total: u64,
    partial: bool,
    content_type: &'static str,
    name: String,
    tag: Option<String>,
}

/// The response both handlers return: a streamed body and the headers that
/// describe it.
///
/// One function rather than one per handler. The edition download and the
/// member download differ in *what they produce* and in nothing about how they
/// announce it, and two copies of this block would be two places for a
/// `Content-Range` off-by-one to be fixed in one of.
fn streamed(
    rx: tokio::sync::mpsc::Receiver<Result<Bytes, std::io::Error>>,
    pass: Arc<Pass>,
    sent: &Sent,
) -> Response {
    let mut response = axum::body::Body::from_stream(ChannelStream { rx, pass }).into_response();
    *response.status_mut() = if sent.partial {
        StatusCode::PARTIAL_CONTENT
    } else {
        StatusCode::OK
    };
    let h = response.headers_mut();
    h.insert(
        header::CONTENT_TYPE,
        sent.content_type.parse().expect("static type"),
    );
    h.insert(
        header::CONTENT_LENGTH,
        (sent.upto - sent.from)
            .to_string()
            .parse()
            .expect("a number"),
    );
    h.insert(header::ACCEPT_RANGES, "bytes".parse().expect("static"));
    // What a client resuming sends back as `If-Range` (`range_to_send`).
    if let Some(tag) = &sent.tag {
        h.insert(header::ETAG, tag.parse().expect("quoted hex"));
    }
    h.insert(
        header::CONTENT_DISPOSITION,
        content_disposition(&sent.name)
            .parse()
            .unwrap_or_else(|_| "attachment".parse().expect("static")),
    );
    if sent.partial {
        h.insert(
            header::CONTENT_RANGE,
            format!("bytes {}-{}/{}", sent.from, sent.upto - 1, sent.total)
                .parse()
                .expect("a range"),
        );
    }
    h.insert(
        header::CACHE_CONTROL,
        DOWNLOAD_CACHE_CONTROL.parse().expect("static"),
    );
    response
}

/// Decide the shape and the name, opening whatever has to be opened.
///
/// Runs on a blocking thread. Every refusal this can produce is a complete
/// `Response`, because all of them must be sent instead of a body rather than
/// in the middle of one.
///
/// A bare `Response` in the `Err` rather than a named type like `NoSuchWork`:
/// this function's refusals are each worded their own way, which a shared
/// wrapper type would not shorten. `#[expect(clippy::result_large_err)]` for
/// the same reason `one_slot` in `routes.rs` carries it.
#[expect(
    clippy::result_large_err,
    reason = "a Response is 128 bytes and every refusal this function can \
              produce already is one; a named error type here would only \
              wrap one Response per call site, which one_slot's own doc \
              comment says buys nothing a comment does not already say"
)]
fn prepare(
    state: &Arc<ServeState>,
    slug: &str,
    view: &crate::view::EditionView,
) -> Result<(Shape, String), Response> {
    let work = view.work();
    let edition_key = view.key();
    // The members the account is sent, so a narrowed edition zips only its
    // visible files and a single one is passed through, as `advertised_type`
    // types the feed's link from the same edition (spec §3.8).
    let found = view.edition().ok_or_else(|| {
        crate::routes::not_found(format!("no edition `{edition_key}` in `{slug}`"))
    })?;
    // A scanned work has no document, so its member paths are absolute and
    // this join is the identity — `derive.rs` says so where it writes them.
    let paths = member_paths(work, found);
    if paths.is_empty() {
        return Err(crate::routes::not_found(format!(
            "`{edition_key}` of `{slug}` has no members"
        )));
    }

    // The library rows the name and the metadata document come from. A work
    // this server holds only as a document has no rows, and the fallbacks are
    // what that case gets.
    let (series, volume, title) = {
        let conn = state.library.read();
        conn.query_row(
            "SELECT
               (SELECT COALESCE(
                  (SELECT title FROM series_title
                    WHERE series_id = w.series_id ORDER BY is_primary DESC, title LIMIT 1),
                  (SELECT sort_title FROM series WHERE id = w.series_id))),
               w.volume, w.title
             FROM work w WHERE w.slug = ?1",
            [slug],
            |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, Option<f64>>(1)?,
                    row.get::<_, String>(2)?,
                ))
            },
        )
        .unwrap_or_else(|_| (None, None, work.sidecar().work.title.clone()))
    };

    // Either read below can fail with an error naming a member's path, which
    // goes to the log and not to the account (O267).
    let unreadable =
        |why: &str| crate::routes::unreadable(&format!("`{edition_key}` of `{slug}`"), why);

    if let Some((extension, content_type)) = passthrough_as(&state.library, &paths) {
        let (file, meta) = opened(&paths[0]).map_err(|why| unreadable(&why))?;
        let name = download_name(series.as_deref(), volume, &title, &found.label, &extension);
        return Ok((
            Shape::Passthrough {
                file,
                path: paths[0].clone(),
                length: meta.len(),
                content_type,
                tag: passthrough_tag(content_type, &found.members[0].sha256, &meta),
            },
            name,
        ));
    }

    // PDF spec §9, D5: a PDF's pages have no bytes until each is drawn, so
    // planning an edition holding one would draw every page twice before the
    // first byte, and describing it below starts the drawing. Named by the
    // member route's ordinal (O267), which passes a PDF through whole.
    if let Some(ordinal) = paths
        .iter()
        .position(|path| format_of(&state.library, path) == Some(taiyaku_read::Format::Pdf))
    {
        return Err(crate::routes::not_found(format!(
            "member {ordinal} of `{edition_key}` is a PDF, and a PDF is not packed into a whole edition's download; download each member on its own instead"
        )));
    }

    // Generated. Describe every page first — for an archive member this reads
    // its listing: a zip's central directory, or a RAR's entry headers and the
    // data of a page among them that declares no CRC32, and of every entry of a
    // solid RAR.
    let mut described: Vec<taiyaku_read::PageEntry> = Vec::new();
    let mut members = Vec::new();
    for (member, path) in found.members.iter().zip(paths) {
        let left_out = state
            .left_out(&path, &member.sha256)
            .map_err(|why| unreadable(&why))?;
        let entries = taiyaku_read::member_page_entries(MemberAt::new(&path, left_out.as_ref()))
            .map_err(|why| unreadable(&why))?;
        described.extend(entries);
        members.push((path, left_out));
    }
    if described.is_empty() {
        return Err(crate::routes::not_found(format!(
            "`{edition_key}` of `{slug}` holds no pages"
        )));
    }

    let page_count = u32::try_from(described.len()).unwrap_or(u32::MAX);
    let comic_info = {
        let conn = state.library.read();
        // Several statements read it, and an edit committed between two of
        // them would be in half of the document.
        let snapshot =
            rusqlite::Transaction::new_unchecked(&conn, rusqlite::TransactionBehavior::Deferred)
                .map_err(|e| crate::routes::store_failed(&format!("reading its metadata: {e}")))?;
        taiyaku_library::comicinfo::read(&snapshot, slug, edition_key, page_count).map_or_else(
            |_| {
                // No rows for this work — a document-only library. The
                // document still states what the sidecar knows.
                taiyaku_library::comicinfo::xml(&taiyaku_library::comicinfo::ComicInfo {
                    series: None,
                    number: None,
                    title: Some(title.clone()),
                    page_count,
                    language: None,
                    credits: Vec::new(),
                    notes: Some(found.label.clone()),
                })
                .into_bytes()
            },
            |info| taiyaku_library::comicinfo::xml(&info).into_bytes(),
        )
    };

    // Zero-padded and sequential across the whole edition, width from the
    // total, extension from the source entry. Name order is then reading
    // order, which is the trap `docs/sidecar.md`'s rule 1 exists to document.
    let width = page_count.to_string().len().max(4);
    let mut planned = vec![cbz::PlannedEntry {
        name: "ComicInfo.xml".to_string(),
        size: comic_info.len() as u64,
        crc32: crc32fast::hash(&comic_info),
    }];
    for (index, entry) in described.iter().enumerate() {
        let extension = std::path::Path::new(&entry.name)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("jpg")
            .to_ascii_lowercase();
        planned.push(cbz::PlannedEntry {
            name: format!("{:0width$}.{extension}", index + 1, width = width),
            size: entry.size,
            crc32: entry.crc32,
        });
    }

    let name = download_name(series.as_deref(), volume, &title, &found.label, "cbz");
    let plan = cbz::Plan::of(planned);
    let stamped: Vec<(&str, Vec<u8>)> = found
        .members
        .iter()
        .zip(&members)
        .map(|(member, (path, _))| {
            let meta = std::fs::metadata(path)
                .ok()
                .filter(std::fs::Metadata::is_file);
            (
                member.sha256.as_str(),
                meta.as_ref().map(stamp).unwrap_or_default(),
            )
        })
        .collect();
    let tag = generated_tag(&plan, &comic_info, &stamped);
    Ok((
        Shape::Generated {
            plan,
            members,
            comic_info,
            tag,
        },
        name,
    ))
}

/// `(from, upto, is a 206)`, or `Err(())` for a range outside the file.
///
/// One range only. A multi-range request is answered with the whole file,
/// which RFC 9110 explicitly permits and which is the right trade here: the
/// `multipart/byteranges` body a real answer needs is not something any OPDS
/// client has been observed asking for, and inventing it unmeasured is the
/// mistake spec §5 avoids elsewhere.
fn requested_range(headers: &HeaderMap, total: u64) -> Result<(u64, u64, bool), ()> {
    let Some(value) = headers.get(header::RANGE).and_then(|v| v.to_str().ok()) else {
        return Ok((0, total, false));
    };
    let Some(spec) = value.strip_prefix("bytes=") else {
        return Ok((0, total, false));
    };
    if spec.contains(',') {
        return Ok((0, total, false));
    }
    let (start, end) = spec.split_once('-').ok_or(())?;
    let (from, upto) = match (start.trim(), end.trim()) {
        ("", "") => return Err(()),
        // `bytes=-500`: the last 500 bytes.
        ("", tail) => {
            let n: u64 = tail.parse().map_err(|_| ())?;
            (total.saturating_sub(n), total)
        }
        (head, "") => (head.parse().map_err(|_| ())?, total),
        (head, tail) => {
            let from: u64 = head.parse().map_err(|_| ())?;
            let last: u64 = tail.parse().map_err(|_| ())?;
            (from, last.saturating_add(1).min(total))
        }
    };
    if from >= total || from >= upto {
        return Err(());
    }
    Ok((from, upto, true))
}

/// [`requested_range`], or the whole file where the request's `If-Range` is
/// not `tag`: the client holds part of other bytes, and a range of these joined
/// to it would be neither file (RFC 9110 §13.1.5). Whole values are compared,
/// which is that section's strong comparison as no tag here is weak, and a date
/// never matches, as no download carries `Last-Modified`. Nothing matches a
/// download sent without a tag.
fn range_to_send(
    headers: &HeaderMap,
    total: u64,
    tag: Option<&str>,
) -> Result<(u64, u64, bool), ()> {
    match headers.get(header::IF_RANGE) {
        Some(held) if tag.map(str::as_bytes) != Some(held.as_bytes()) => Ok((0, total, false)),
        _ => requested_range(headers, total),
    }
}

/// What happened when the producer tried to hand one item to the channel.
#[derive(Debug)]
enum SendOutcome {
    /// Accepted. The idle clock restarts on the caller's next send.
    Sent,
    /// The receiver is gone — the client hung up. Not an error: the caller
    /// stops producing.
    Gone,
    /// Nothing was accepted inside the timeout. The client is stalled, not
    /// merely slow; the caller abandons the download.
    TimedOut,
}

/// Send one item down `tx`, giving up after `timeout` of silence.
///
/// `tokio::sync::mpsc::Sender::blocking_send` has no timeout variant, so this
/// drives the async `Sender::send` itself, through `handle`, from inside the
/// caller's own thread. **That is legal only because the producer runs on a
/// dedicated `std::thread`, never a tokio worker** — `Handle::block_on`
/// panics if the calling thread is already inside a runtime, which is
/// exactly the thread kind this function must never be called from.
///
/// Takes `timeout` as a parameter rather than reading [`IDLE_SEND_TIMEOUT`]
/// directly so a test can drive it with milliseconds instead of minutes;
/// every real call site passes that constant.
///
/// **`tokio::time::timeout(timeout, tx.send(item))` must be built *inside*
/// the future handed to `block_on`, not as its argument.**
/// `Timeout::new_with_delay` registers with the runtime's timer driver at
/// construction, not at first poll, and as a plain function argument it would
/// be constructed before `block_on` has entered any runtime context on this
/// thread, and panic: "there is no reactor running, must be called from the
/// context of a Tokio 1.x runtime". Wrapping it in an `async` block defers that
/// construction to the block's first poll, which happens only after `block_on`
/// has entered the context.
fn send_with_timeout(
    tx: &tokio::sync::mpsc::Sender<Result<Bytes, std::io::Error>>,
    item: Result<Bytes, std::io::Error>,
    handle: &tokio::runtime::Handle,
    timeout: std::time::Duration,
) -> SendOutcome {
    match handle.block_on(async { tokio::time::timeout(timeout, tx.send(item)).await }) {
        Ok(Ok(())) => SendOutcome::Sent,
        Ok(Err(_)) => SendOutcome::Gone,
        Err(_) => SendOutcome::TimedOut,
    }
}

/// Send `[from, upto)` of the output down `tx`, then stop.
///
/// Runs on its own thread, not a `spawn_blocking` worker: this holds the
/// thread for the whole download, which for a 1.49 GB volume over a slow
/// connection is minutes, and tokio's blocking pool is sized for short waits.
///
/// `handle` is a `Handle` to the runtime that spawned this thread, captured
/// in the async route handler before the thread existed — see `edition` and
/// `member` below — so [`send_with_timeout`] can drive an async `send` from
/// here without this thread ever being a tokio worker itself.
fn produce(
    shape: Shape,
    from: u64,
    upto: u64,
    tx: &tokio::sync::mpsc::Sender<Result<Bytes, std::io::Error>>,
    handle: &tokio::runtime::Handle,
) {
    let sent = match shape {
        Shape::Passthrough { mut file, path, .. } => {
            passthrough(&mut file, &path, from, upto, tx, handle)
        }
        Shape::Generated {
            plan,
            members,
            comic_info,
            ..
        } => generated(&plan, &members, &comic_info, from, upto, tx, handle),
    };
    if let Err(message) = sent {
        // The body has already begun, so this cannot be a status code. Closing
        // the stream short of `Content-Length` is the only signal available;
        // the log line is what makes it diagnosable. Spec §5.
        eprintln!("taiyaku: download failed mid-stream: {message}");
        // Also under a timeout: if `sent` failed because the client stalled,
        // a plain `blocking_send` here would re-park this thread on the same
        // dead channel `send_with_timeout` above just gave up on. The
        // outcome is discarded either way — this is the last thing `produce`
        // does regardless of whether it lands.
        let _ = send_with_timeout(
            tx,
            Err(std::io::Error::other(message)),
            handle,
            IDLE_SEND_TIMEOUT,
        );
    }
}

/// One member's own bytes, seeking to `from`.
fn passthrough(
    file: &mut std::fs::File,
    path: &std::path::Path,
    from: u64,
    upto: u64,
    tx: &tokio::sync::mpsc::Sender<Result<Bytes, std::io::Error>>,
    handle: &tokio::runtime::Handle,
) -> Result<(), String> {
    use std::io::{Read as _, Seek as _};
    file.seek(std::io::SeekFrom::Start(from))
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let mut left = upto - from;
    let mut buffer = vec![0u8; CHUNK_SIZE];
    while left > 0 {
        let want = usize::try_from(left)
            .unwrap_or(usize::MAX)
            .min(buffer.len());
        let read = file
            .read(&mut buffer[..want])
            .map_err(|e| format!("{}: {e}", path.display()))?;
        if read == 0 {
            return Err(format!("{}: ended early", path.display()));
        }
        match send_with_timeout(
            tx,
            Ok(Bytes::copy_from_slice(&buffer[..read])),
            handle,
            IDLE_SEND_TIMEOUT,
        ) {
            SendOutcome::Sent => {}
            // The client hung up. Not an error; stop reading.
            SendOutcome::Gone => return Ok(()),
            SendOutcome::TimedOut => {
                return Err(format!(
                    "{}: no send accepted in {IDLE_SEND_TIMEOUT:?}; the client \
                     appears to have stalled",
                    path.display()
                ));
            }
        }
        left -= read as u64;
    }
    Ok(())
}

/// The generated zip, produced from zero and clipped to `[from, upto)`.
fn generated(
    plan: &cbz::Plan,
    members: &[(std::path::PathBuf, Option<taiyaku_read::LeftOut>)],
    comic_info: &[u8],
    from: u64,
    upto: u64,
    tx: &tokio::sync::mpsc::Sender<Result<Bytes, std::io::Error>>,
    handle: &tokio::runtime::Handle,
) -> Result<(), String> {
    let mut at = 0u64;
    let mut index = 0usize;
    // `false` once the client has gone. Not `mut`: every capture here (`tx`,
    // `from`, `upto`, `handle`) is `Copy` or already a shared reference, so
    // the closure is `Fn` and calling it never needs a unique borrow of the
    // binding — `let mut send` would trigger `unused_mut` under `-D warnings`.
    //
    // **Chunked at `CHUNK_SIZE`, the way `passthrough` chunks its
    // file** — `CHANNEL_DEPTH`'s doc comment has the reasoning. `clipped`
    // returns a subslice of `bytes` with no copy of its own, so `chunks`
    // below walks that view and each `Bytes::copy_from_slice` below only
    // ever copies one `CHUNK_SIZE` piece, never the whole page or local
    // header at once. Chunking decides how many `Bytes` frames a page becomes
    // in the stream, never their bytes or their order, so it cannot change
    // the zip this produces: the chunking is beneath the entry level
    // `cbz::Plan` reasons about, `Content-Length` is unaffected, and a
    // client sees one continuous body of the same bytes either way.
    //
    // Each chunk goes through `send_with_timeout` rather than a bare
    // `blocking_send`, so a client that stops reading mid-entry is abandoned
    // after `IDLE_SEND_TIMEOUT` of silence instead of parking this thread
    // (and the permit it holds) forever — see that constant's doc comment.
    let send = |bytes: &[u8], at: u64| -> Result<bool, String> {
        let part = cbz::clipped(bytes, at, from, upto);
        for chunk in part.chunks(CHUNK_SIZE) {
            match send_with_timeout(
                tx,
                Ok(Bytes::copy_from_slice(chunk)),
                handle,
                IDLE_SEND_TIMEOUT,
            ) {
                SendOutcome::Sent => {}
                SendOutcome::Gone => return Ok(false),
                SendOutcome::TimedOut => {
                    return Err(format!(
                        "no send accepted in {IDLE_SEND_TIMEOUT:?}; the \
                         client appears to have stalled"
                    ));
                }
            }
        }
        Ok(true)
    };

    // Entry 0 is the metadata document.
    let header = plan.local_header(index);
    if !send(&header, at)? {
        return Ok(());
    }
    at += header.len() as u64;
    if !send(comic_info, at)? {
        return Ok(());
    }
    at += comic_info.len() as u64;
    index += 1;

    for (path, left_out) in members {
        // The plan is authoritative about names and lengths; the member is
        // asked only for bytes. A mismatch means the archive changed since
        // `prepare` listed it, and continuing would produce a file whose own
        // directory lies.
        let mut failed: Option<String> = None;
        let mut gone = false;
        let member = MemberAt::new(path, left_out.as_ref());
        let visited = taiyaku_read::for_each_member_page(member, &mut |entry, bytes| {
            let planned = plan
                .entries()
                .get(index)
                .ok_or_else(|| format!("{}: more pages than the plan named", path.display()))?;
            if planned.size != entry.size || planned.crc32 != entry.crc32 {
                // **Two causes, one refusal, and the message must not pick
                // one.** The plan's size is what the archive *declared*, in a
                // zip's central directory or a RAR's block header;
                // `entry.size` is what `for_each_member_page` actually read.
                // They differ either because the archive was replaced since
                // `prepare` read it, or because a zip entry declares more than
                // it holds and reaches here with a perfectly good crc, as
                // `zip` fails only a read that runs past the declared length
                // and a RAR read refuses any other length itself. Either way
                // the local header already sent states a length these bytes
                // do not have, so the only safe move is to stop.
                return Err(format!(
                    "{}: `{}` is not the {} bytes this download was planned around",
                    path.display(),
                    entry.name,
                    planned.size
                ));
            }
            let header = plan.local_header(index);
            match send(&header, at) {
                Ok(true) => {}
                Ok(false) => {
                    gone = true;
                    return Err(String::new());
                }
                Err(e) => return Err(e),
            }
            at += header.len() as u64;
            match send(bytes, at) {
                Ok(true) => {}
                Ok(false) => {
                    gone = true;
                    return Err(String::new());
                }
                Err(e) => return Err(e),
            }
            at += bytes.len() as u64;
            index += 1;
            // Nothing after `upto` needs producing.
            if at >= upto {
                gone = true;
                return Err(String::new());
            }
            Ok(())
        });
        if let Err(message) = visited {
            if gone {
                return Ok(());
            }
            failed = Some(message);
        }
        if let Some(message) = failed {
            return Err(message);
        }
    }

    // **The third direction the per-page check above cannot catch.** That
    // check runs once per page actually visited, so it sees a member with
    // more pages than planned (the `.get(index)` lookup above fails) and a
    // page whose declared size or crc32 changed. It cannot see a member that
    // lost pages: `for_each_member_page` simply stops early, `visited` comes
    // back `Ok(())`, and nothing above notices `index` never reached
    // `plan.entries().len()`. Uncaught, the trailer below still gets written
    // in full — every central-directory record `plan.trailer()` was built
    // for — at an absolute offset that is short by exactly the missing
    // pages' bytes, so the EOCD's directory offset points into the payload
    // region instead of the directory that follows it. Checked here, once,
    // rather than by threading a page-count comparison through every loop
    // iteration above.
    if index != plan.entries().len() {
        return Err(format!(
            "the plan named {} pages but only {index} were found while \
             streaming; the edition changed during download",
            plan.entries().len()
        ));
    }

    let trailer = plan.trailer();
    let _ = send(&trailer, at)?;
    Ok(())
}

/// `GET /api/works/{slug}/{edition}/members/{ordinal}/download`.
///
/// One member's original bytes, unchanged. `{ordinal}` is the position in the
/// document counting from 0 — `member.ordinal`, which `import.rs` writes and
/// `Edition::locate` returns. **Not the path**: a path is long, holds
/// separators, and is the field `import` reconciles on, so a URL built from one
/// would move under a rescan that followed the content identity rule as
/// designed.
///
/// There is no OPDS mirror of this route. OPDS asks for a publication, and a
/// chapter file inside one is not something a feed has an entry for.
///
/// `#[expect(clippy::result_large_err)]` for the same reason `edition` above
/// carries it: the closure below resolves `prepare_member`'s
/// `Result<_, Response>`, and clippy checks each closure as its own item, so
/// the attribute has to sit on this enclosing fn rather than on
/// `prepare_member` alone.
#[expect(
    clippy::result_large_err,
    reason = "the closure below resolves prepare_member's \
              Result<(Shape, String), Response>, and a Response is 128 \
              bytes; every refusal prepare_member can produce already is \
              one, for the same reason NoSuchWork and NotAPageIndex exist \
              elsewhere in this crate"
)]
pub(crate) async fn member(
    State(state): State<Arc<ServeState>>,
    AxPath((slug, edition_key, raw)): AxPath<(String, String, String)>,
    headers: HeaderMap,
    extensions: axum::http::Extensions,
) -> Response {
    state.fingerprints.reader_seen();
    let view = match crate::view::of_edition(&state, &extensions, &slug, &edition_key).await {
        Ok(view) => view,
        Err(refusal) => return refusal,
    };
    if let Some(refusal) = crate::routes::refuse_if_cannot_download(&extensions) {
        return refusal;
    }
    // Refused here in this server's own words rather than by axum's `Path`
    // rejection in terms of a Rust type — the same reason `page_index` exists
    // (O5).
    let Ok(ordinal) = raw.parse::<usize>() else {
        return crate::routes::not_found(format!(
            "`{raw}` is not a member number; they count from 0"
        ));
    };

    // Taken before the closure below moves `state`: the body marks the pass
    // with each chunk it sends, as `ChannelStream` says.
    let pass = Arc::clone(&state.fingerprints);
    answer(pass, headers, move || {
        prepare_member(&state.library, &slug, &view, ordinal)
    })
    .await
}

/// One member as the shape and the name it is sent with.
///
/// `#[expect(clippy::result_large_err)]` for the same reason `prepare` above
/// carries it: a `Response` is 128 bytes and every refusal this function can
/// produce already is one.
#[expect(
    clippy::result_large_err,
    reason = "a Response is 128 bytes and every refusal this function can \
              produce already is one; a named error type here would only \
              wrap one Response per call site, which one_slot's own doc \
              comment says buys nothing a comment does not already say"
)]
fn prepare_member(
    library: &taiyaku_library::Library,
    slug: &str,
    view: &crate::view::EditionView,
    ordinal: usize,
) -> Result<(Shape, String), Response> {
    let work = view.work();
    let edition_key = view.key();
    // Numbered and counted as the account's document lists the members, so
    // an ordinal past the visible ones is one the edition does not have.
    let found = view.edition().ok_or_else(|| {
        crate::routes::not_found(format!("no edition `{edition_key}` in `{slug}`"))
    })?;
    let held = found.members.get(ordinal).ok_or_else(|| {
        crate::routes::not_found(format!(
            "`{edition_key}` of `{slug}` has {} members; there is no member {ordinal}",
            found.members.len()
        ))
    })?;
    let root = work.path.parent().unwrap_or(std::path::Path::new("."));
    let path = root.join(&held.path);
    if path.is_dir() {
        return Err(crate::routes::not_found(format!(
            "member {ordinal} of `{edition_key}` is a directory of pages, not a file; download the edition instead"
        )));
    }
    let (file, meta) = opened(&path).map_err(|why| {
        crate::routes::unreadable(
            &format!("member {ordinal} of `{edition_key}` of `{slug}`"),
            &why,
        )
    })?;
    let (extension, content_type) = sent_as(library, &path);
    // **A member keeps its own filename**, but for an extension that names
    // another format than its bytes. The edition download gets a name built
    // from the library's rows because it is a file that did not exist before;
    // a member already had one, and it is the name the person who packed it
    // chose.
    let name = path.file_name().map_or_else(
        || format!("member-{ordinal}.{extension}"),
        |n| renamed(std::path::Path::new(n), &extension),
    );
    Ok((
        Shape::Passthrough {
            file,
            path,
            length: meta.len(),
            content_type,
            tag: passthrough_tag(content_type, &held.sha256, &meta),
        },
        name,
    ))
}

/// `name` sent with `extension`: unchanged where its own is that one,
/// with `extension` in place of its own where its own names a format
/// [`sent_as`] types, and with `extension` after it otherwise, so that the
/// last dot of `Foo v1.5` is not taken for an extension.
fn renamed(name: &std::path::Path, extension: &str) -> String {
    let own = name
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase);
    match own.as_deref() {
        Some(own) if own == extension => name.to_string_lossy().into_owned(),
        Some("cbz" | "zip" | "cbr" | "rar" | "pdf" | "epub" | "cb7" | "7z" | "cbt" | "tar") => name
            .with_extension(extension)
            .to_string_lossy()
            .into_owned(),
        _ => format!("{}.{extension}", name.to_string_lossy()),
    }
}

#[cfg(test)]
mod tests;
