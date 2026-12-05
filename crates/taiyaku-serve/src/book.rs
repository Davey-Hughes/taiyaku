//! A work whose editions are books: reflowable EPUBs, read as text blocks
//! rather than as pages.

use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, OnceLock},
};

use axum::{
    extract::{Path as AxPath, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use taiyaku_core::{BlockLink, Sidecar};
use taiyaku_library::book_pins;

use crate::ServeState;

/// Whether `edition`, keyed `key`, is a book: one member, in `books`, the
/// editions [`books_of`] answers.
///
/// Told by what the scan read the file as, never by its name, so the reader
/// the web opens on the library's word (`browse::books_among`), this route
/// and the feed agree about one file: a reflowable EPUB named `.zip` is a
/// book, and a comic archive named `.epub` is not.
pub(crate) fn is_book(key: &str, edition: &taiyaku_core::Edition, books: &HashSet<String>) -> bool {
    edition.members.len() == 1 && books.contains(key)
}

/// The keys of `work`'s editions the library's scan read as books
/// (`browse::book_keys`), none for a work the library holds no row for.
pub(crate) fn books_of(
    conn: &rusqlite::Connection,
    work: &crate::Work,
) -> Result<HashSet<String>, String> {
    match crate::works::find_row(conn, work)? {
        Some(work_id) => taiyaku_library::browse::book_keys(conn, work_id),
        None => Ok(HashSet::new()),
    }
}

/// [`books_of`], asked on the blocking pool, since the library's lock is a
/// blocking one; `Err` is the 500 to send where the library cannot answer.
#[expect(
    clippy::result_large_err,
    reason = "the `Err` carries a `Response`, for `routes::on_the_grant`'s reason: a \
              routing handler's refusal path, called once per request"
)]
pub(crate) async fn read_books(
    state: &Arc<ServeState>,
    work: &Arc<crate::Work>,
) -> Result<HashSet<String>, Response> {
    let state = Arc::clone(state);
    let work = Arc::clone(work);
    let id = work.id.clone();
    match tokio::task::spawn_blocking(move || books_of(&state.library.conn(), &work)).await {
        Ok(Ok(books)) => Ok(books),
        Ok(Err(why)) => Err(crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("work `{id}`'s books could not be read"),
            &why,
        )),
        Err(why) => Err(crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("work `{id}`'s books could not be read"),
            &why.to_string(),
        )),
    }
}

/// `GET /api/works/{work}/book`: each book edition the caller sees, as text
/// blocks, and how the hub's blocks align with each other edition's, through
/// the links a person pinned ([`put_pin`]).
///
/// Refused as `get_sidecar` refuses: a work the grant hides answers 404, and
/// an edition it hides is left out. Reading a book is reading its pages, so an
/// account that may not stream is refused too.
pub(crate) async fn get_book(
    State(state): State<Arc<ServeState>>,
    AxPath(id): AxPath<String>,
    extensions: axum::http::Extensions,
) -> Response {
    state.fingerprints.reader_seen();
    let view = match crate::view::of_work(&state, &extensions, &id).await {
        Ok(view) => view,
        Err(refusal) => return refusal,
    };
    let Some(work) = state.works.get(&id) else {
        return (StatusCode::NOT_FOUND, format!("no work `{id}`")).into_response();
    };
    if work.is_missing() {
        return crate::routes::missing_work(&id);
    }
    if let Some(refusal) = crate::routes::refuse_if_cannot_stream(&extensions) {
        return refusal;
    }
    let sidecar = Arc::clone(view.sidecar());
    let read = tokio::task::spawn_blocking(move || {
        let (pins, books, characters) = {
            let conn = state.library.conn();
            let pins = pins_of(&conn, &work)?;
            let books = books_of(&conn, &work)?;
            let characters = with_character_data(&state.library, &conn, &work, &sidecar, &books);
            (pins, books, characters)
        };
        document(
            &work,
            &sidecar,
            &work.sidecar().hub,
            &pins,
            &books,
            &characters,
        )
    })
    .await;
    match read {
        Ok(Ok(document)) => axum::Json(document).into_response(),
        Ok(Err(why)) => crate::routes::unreadable(&format!("work `{id}`'s book"), &why),
        Err(why) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("work `{id}`'s book could not be read"),
            &why.to_string(),
        ),
    }
}

/// `GET /api/works/{work}/{edition}/book/images/{index}`: image `index` of
/// book edition `edition`, numbered as [`taiyaku_read::member_page_names`]
/// lists the archive's images, which is how [`document`] numbers a mark's or a
/// figure's `image`.
///
/// Refused as [`get_book`] refuses, and an edition the caller does not see,
/// or one that is no book, answers 404: a comic's pages are the page route's,
/// counted and translated as the book's images are not. Read from the file
/// alone, never the page source: only a local file is ever read as a book.
pub(crate) async fn get_book_image(
    State(state): State<Arc<ServeState>>,
    AxPath((id, key, raw)): AxPath<(String, String, String)>,
    headers: axum::http::HeaderMap,
    extensions: axum::http::Extensions,
) -> Response {
    state.fingerprints.reader_seen();
    let view = match crate::view::of_work(&state, &extensions, &id).await {
        Ok(view) => view,
        Err(refusal) => return refusal,
    };
    let Some(work) = state.works.get(&id) else {
        return (StatusCode::NOT_FOUND, format!("no work `{id}`")).into_response();
    };
    if work.is_missing() {
        return crate::routes::missing_work(&id);
    }
    if let Some(refusal) = crate::routes::refuse_if_cannot_stream(&extensions) {
        return refusal;
    }
    let Ok(index) = raw.parse::<u32>() else {
        return (
            StatusCode::BAD_REQUEST,
            format!("`{raw}` is not an image number; the images of `{key}` are numbered from 0"),
        )
            .into_response();
    };
    let (edition, path) = match book_edition(&state, &view, &work, &id, &key).await {
        Ok(found) => found,
        Err(refusal) => return refusal,
    };
    // `Stored`: a book's images are sent as the book holds them, whatever the
    // client accepts, so the tag names no other rendering.
    let tag = crate::routes::page_etag(
        &edition.members[0].sha256,
        index,
        None,
        crate::routes::PageVariant::Stored,
    );
    let freshness = crate::routes::PAGE_CACHE_CONTROL;
    if crate::routes::if_none_match_hits(&headers, &tag) {
        return crate::routes::not_modified(&tag, Some(freshness));
    }
    let what = format!("image {index} of `{key}` of `{id}`");
    let sha256 = edition.members[0].sha256.clone();
    let served = tokio::task::spawn_blocking(move || {
        // Named by the list `read` keeps for the file's hash and path, the
        // one the book's `image` numbers were taken from, so an index past it
        // is a plain 404 rather than a file that would not read, logged as
        // one, and the archive's pages are not listed and sorted again to
        // find it.
        let read = read(&sha256, &path)?;
        let Some(name) = read.images.get(index as usize) else {
            return Ok(None);
        };
        taiyaku_read::archive_page(&path, name).map(Some)
    })
    .await;
    match served {
        Ok(Ok(Some(image))) => (
            [
                (
                    axum::http::header::CONTENT_TYPE,
                    crate::source::type_from_extension(&image.name).to_string(),
                ),
                (axum::http::header::ETAG, tag),
                (axum::http::header::CACHE_CONTROL, freshness.to_string()),
            ],
            image.bytes,
        )
            .into_response(),
        Ok(Ok(None)) => crate::routes::not_found(format!("there is no {what}")),
        Ok(Err(why)) => crate::routes::unreadable(&what, &why),
        Err(why) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("{what} could not be read"),
            &why.to_string(),
        ),
    }
}

/// Edition `key` as `view` holds it, where the scan read it as a book
/// ([`is_book`]), and the path of its one file; else the 404 an edition the
/// work does not have gets. Both routes that read one book edition's file ask
/// here, so an edition the grant hides is refused alike by each. `Err` is the
/// response to send.
#[expect(
    clippy::result_large_err,
    reason = "the `Err` carries a `Response`, for `routes::on_the_grant`'s reason: a \
              routing handler's refusal path, called once per request"
)]
pub(crate) async fn book_edition<'v>(
    state: &Arc<ServeState>,
    view: &'v crate::view::View,
    work: &Arc<crate::Work>,
    id: &str,
    key: &str,
) -> Result<(&'v taiyaku_core::Edition, std::path::PathBuf), Response> {
    let books = read_books(state, work).await?;
    let no_book = || crate::routes::not_found(format!("work `{id}` has no book edition `{key}`"));
    // The edition as the view holds it, which a refresh of the work cannot
    // have changed since the grant was checked against it.
    let Some(edition) = view
        .sidecar()
        .editions
        .get(key)
        .filter(|edition| is_book(key, edition, &books))
    else {
        return Err(no_book());
    };
    let Ok([path]) =
        <[std::path::PathBuf; 1]>::try_from(crate::download::member_paths(work, edition))
    else {
        return Err(no_book());
    };
    Ok((edition, path))
}

/// The document [`get_book`] sends: a book of none, `hub` null, for a work
/// with no book edition, which a reader can then say rather than guess.
///
/// `sidecar` is the caller's view of the work, whose hub is another edition
/// where the grant hides the work's own; `pins` count the blocks of the work's
/// own hub, `pinned_to`, so they are aligned through only where that is the
/// hub sent. `book_keys` are [`books_of`]'s, and `characters`
/// [`with_character_data`]'s digests. `Err` where a book's file is there and
/// does not read, or where no book reads.
fn document(
    work: &crate::Work,
    sidecar: &Sidecar,
    pinned_to: &str,
    pins: &[book_pins::Pin],
    book_keys: &HashSet<String>,
    characters: &HashSet<String>,
) -> Result<serde_json::Value, String> {
    let mut books = Vec::new();
    let mut unread = None;
    for (key, edition) in sidecar
        .editions
        .iter()
        .filter(|(key, e)| is_book(key, e, book_keys))
    {
        let paths = crate::download::member_paths(work, edition);
        let [path] = paths.as_slice() else {
            continue;
        };
        // A file no longer there since the last scan leaves its edition out,
        // logged, rather than closing the book: the hub falls to the first
        // edition read, as it does once a scan counts the file gone, and a
        // pin on a left-out edition, or on a left-out hub, has nothing to
        // hold on. A file still there that does not read closes it, as a
        // retry may read it; a hub left out would send another hub.
        match read(&edition.members[0].sha256, path) {
            Ok(book) => books.push((key, edition, book)),
            Err(why) if !matches!(path.try_exists(), Ok(false)) => return Err(why),
            Err(why) => {
                crate::routes::log_line(
                    &mut std::io::stderr(),
                    &format!("work `{}`'s book edition `{key}` was left out", work.id),
                    &why,
                );
                unread.get_or_insert(why);
            }
        }
    }
    if books.is_empty()
        && let Some(why) = unread
    {
        return Err(why);
    }
    let hub = books
        .iter()
        .position(|(key, ..)| **key == sidecar.hub)
        .unwrap_or(0);
    let Some((hub_key, hub_edition, hub_book)) = books.get(hub) else {
        return Ok(serde_json::json!({
            "title": sidecar.work.title,
            "hub": null,
            "editions": {},
            "alignments": [],
        }));
    };

    let mut alignments = Vec::new();
    for (key, edition, book) in &books {
        if key == hub_key {
            continue;
        }
        let pinned: Vec<(usize, usize)> = pins
            .iter()
            .filter(|pin| **hub_key == pinned_to && pin.edition == **key)
            .map(|pin| (pin.hub_block as usize, pin.block as usize))
            .collect();
        let found = aligned(
            (&hub_edition.members[0].sha256, &hub_book.book.blocks),
            (&edition.members[0].sha256, &book.book.blocks),
            &pinned,
        );
        let links = &found.blocks;
        // A pin the aligner passed over, out of order or past a book's end,
        // holds nothing, so it is not sent as holding.
        let held: Vec<&(usize, usize)> = pinned
            .iter()
            .filter(|(hub, block)| {
                links
                    .iter()
                    .any(|l| l.a.start == *hub && l.b.start == *block)
            })
            .collect();
        let sent = |links: &[BlockLink]| -> Vec<[usize; 4]> {
            links
                .iter()
                .map(|l| [l.a.start, l.a.end, l.b.start, l.b.end])
                .collect()
        };
        alignments.push(serde_json::json!({
            "to": key,
            "links": sent(links),
            "sentences": sent(&found.sentences),
            "pins": held,
        }));
    }

    let editions: serde_json::Map<String, serde_json::Value> = books
        .iter()
        .map(|(key, edition, read)| {
            let blocks: Vec<serde_json::Value> = read
                .book
                .blocks
                .iter()
                .zip(&read.sentences)
                .zip(&read.marks)
                .map(|((b, sentences), units)| {
                    let mut block = serde_json::json!({
                        "text": b.text,
                        "heading": b.kind == taiyaku_read::BlockKind::Heading,
                        "line": b.line,
                        "sentences": sentences,
                    });
                    let marks = marks(b, units, read);
                    if !marks.is_empty() {
                        block["marks"] = marks.into();
                    }
                    block
                })
                .collect();
            let mut sent = serde_json::json!({
                "label": edition.label,
                "language": read.book.language,
                "blocks": blocks,
            });
            let figures: Vec<serde_json::Value> = read
                .book
                .figures
                .iter()
                .filter_map(|f| {
                    let image = read.image_number(&f.src)?;
                    let mut sent = serde_json::json!({
                        "before": f.before,
                        "image": image,
                        "alt": f.alt,
                    });
                    if let Some(link) = &f.link {
                        sent["link"] = linked(serde_json::json!({}), &link.to, link.note);
                    }
                    if f.page {
                        sent["page"] = true.into();
                    }
                    Some(sent)
                })
                .collect();
            if !figures.is_empty() {
                sent["figures"] = figures.into();
            }
            if characters.contains(&edition.members[0].sha256) {
                sent["characters"] = true.into();
            }
            ((*key).clone(), sent)
        })
        .collect();
    Ok(serde_json::json!({
        "title": sidecar.work.title,
        "hub": hub_key,
        "editions": editions,
        "alignments": alignments,
    }))
}

/// The digests of `sidecar`'s book editions haiyaku holds a log for, which
/// [`document`] flags so the reader asks for character cards on those alone.
///
/// None while cards are off, and haiyaku's tables are then left unread: they
/// are not known to be at the version this build reads. A read that fails
/// leaves its edition unflagged, logged, so a damaged haiyaku table costs the
/// book its cards and never the book itself.
fn with_character_data(
    library: &taiyaku_library::Library,
    conn: &rusqlite::Connection,
    work: &crate::Work,
    sidecar: &Sidecar,
    book_keys: &HashSet<String>,
) -> HashSet<String> {
    let mut held = HashSet::new();
    if library.cards_off().is_some() {
        return held;
    }
    for (key, edition) in sidecar
        .editions
        .iter()
        .filter(|(key, e)| is_book(key, e, book_keys))
    {
        let sha256 = &edition.members[0].sha256;
        match taiyaku_library::characters::holds(conn, sha256) {
            Ok(true) => {
                held.insert(sha256.clone());
            }
            Ok(false) => {}
            Err(why) => crate::routes::log_line(
                &mut std::io::stderr(),
                &format!(
                    "work `{}`'s book edition `{key}` is sent without its character data",
                    work.id
                ),
                &why,
            ),
        }
    }
    held
}

/// `block`'s marks as [`document`] sends them, at `units`, their ranges in
/// UTF-16 units. An image is numbered by its place in `read`'s images
/// ([`ReadBook::image_number`]), as a figure is, and one the archive does not
/// list is left out, as there is no image to serve for it. A link's fields
/// sit on its mark, and an image's link in its `link` ([`linked`]).
fn marks(
    block: &taiyaku_read::Block,
    units: &[[usize; 2]],
    read: &ReadBook,
) -> Vec<serde_json::Value> {
    use taiyaku_read::MarkKind;
    block
        .marks
        .iter()
        .zip(units)
        .filter_map(|(mark, &[start, end])| {
            let mut sent = serde_json::json!({ "start": start, "end": end });
            let kind = match &mark.kind {
                MarkKind::Italic => "italic",
                MarkKind::Bold => "bold",
                MarkKind::Sup => "sup",
                MarkKind::Sub => "sub",
                MarkKind::Ruby { reading } => {
                    sent["reading"] = reading.as_str().into();
                    "ruby"
                }
                MarkKind::Link { to, note } => {
                    sent = linked(sent, to, *note);
                    "link"
                }
                MarkKind::Image { src, alt, link } => {
                    sent["image"] = read.image_number(src)?.into();
                    sent["alt"] = alt.as_str().into();
                    if let Some(link) = link {
                        sent["link"] = linked(serde_json::json!({}), &link.to, link.note);
                    }
                    "image"
                }
            };
            sent["kind"] = kind.into();
            Some(sent)
        })
        .collect()
}

/// `sent` with where a link goes, as [`document`] sends it: `block`, a block
/// index in the edition, or `url`, and `note`.
fn linked(
    mut sent: serde_json::Value,
    to: &taiyaku_read::LinkTarget,
    note: bool,
) -> serde_json::Value {
    sent["note"] = note.into();
    match to {
        taiyaku_read::LinkTarget::Block(block) => sent["block"] = (*block).into(),
        taiyaku_read::LinkTarget::Url(url) => sent["url"] = url.as_str().into(),
    }
    sent
}

/// How many alignments, and how many books read, each cache keeps: past this
/// it starts again rather than grow with every book ever opened. Chosen, not
/// measured: room for every edition and pair of the few works being read at
/// once, while a full cache of books holds no more than that many books.
const KEPT: usize = 32;

/// An edition's book as [`taiyaku_read::read_book`] reads it, with each
/// block's sentences and marks in UTF-16 units ([`utf16_ranges`]), as
/// [`document`] sends them, and the names of its archive's images, whose
/// places in that list number an image as [`get_book_image`] serves it. A
/// `src` is numbered through [`ReadBook::image_number`].
struct ReadBook {
    book: taiyaku_read::Book,
    sentences: Vec<Vec<[usize; 2]>>,
    marks: Vec<Vec<[usize; 2]>>,
    images: Vec<String>,
    /// Each name in `images` by its place there, the first where an archive
    /// lists a name twice.
    numbers: HashMap<String, usize>,
    /// Each distinct name in `numbers` by its ASCII-lowercased form, to its
    /// number, or to `None` where two distinct names fold alike (O329).
    folded: HashMap<String, Option<usize>>,
}

impl ReadBook {
    /// The number of the image `src` names, a path in the archive as
    /// [`taiyaku_read::Book`] resolves it: the entry of that exact name, else
    /// the one entry whose name differs from it only in ASCII letter case, as
    /// `taiyaku_read`'s `member_entry` folds a name (O329: books name an image
    /// in one case and file it in the other). `None` where no entry matches,
    /// or where the folded name is two entries', since picking one could
    /// show the wrong picture; the design leaves out an image not listed.
    fn image_number(&self, src: &str) -> Option<usize> {
        if let Some(&number) = self.numbers.get(src) {
            return Some(number);
        }
        *self.folded.get(&src.to_ascii_lowercase())?
    }
}

/// One file's place in [`read`]'s cache: empty until the one caller that
/// fills it has read the book, then that read's result, which every caller
/// that took the slot meanwhile is handed, a failure included.
type Slot = Arc<OnceLock<Result<Arc<ReadBook>, String>>>;

/// The book at `path`, read and split into sentences once for that `path`
/// and the `sha256` the scan recorded of its file: a reader asks for the
/// whole book again after every pin, and reading one unzips and parses every
/// chapter, while only a new file, which the next scan hashes anew, changes
/// what it holds. Requests that miss together, as a book's text and every
/// image it draws do after a restart or once the cache has emptied at
/// [`KEPT`], read it once (O334).
fn read(sha256: &str, path: &std::path::Path) -> Result<Arc<ReadBook>, String> {
    // Keyed by the path too: two copies of one file share a hash, and a
    // request for a copy still there must not be handed the error of one gone
    // since the scan, or [`document`] would close a book that reads.
    static CACHE: OnceLock<Mutex<HashMap<(String, std::path::PathBuf), Slot>>> = OnceLock::new();
    read_in(CACHE.get_or_init(Mutex::default), sha256, path)
}

/// [`read`], into `cache`: the route's is always [`read`]'s own, and a test
/// can hand it one of the test's own, which no other test's reads fill or
/// empty, so the books in it when it empties at [`KEPT`] are the test's alone.
fn read_in(
    cache: &Mutex<HashMap<(String, std::path::PathBuf), Slot>>,
    sha256: &str,
    path: &std::path::Path,
) -> Result<Arc<ReadBook>, String> {
    let key = (sha256.to_string(), path.to_path_buf());
    // The lock is never held while a slot fills, so one book's read holds up
    // no other book's.
    let slot = Arc::clone(
        cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(key.clone())
            .or_default(),
    );
    if slot.get().is_none() {
        missed(sha256);
    }
    // The first caller fills the slot; the rest wait here and are handed its
    // result rather than each reading the book.
    let mut filled = false;
    let read = slot
        .get_or_init(|| {
            filled = true;
            reading(sha256);
            read_afresh(path)
        })
        .clone();
    if read.is_err() {
        // A failure is handed to those waiting rather than tried again by
        // each in turn, then leaves the map, so the next request reads again:
        // [`document`] closes a book whose file does not read because a retry
        // may read it. Only this slot goes, not a newer one put since.
        failed(sha256);
        let mut held = cache.lock().unwrap_or_else(|e| e.into_inner());
        if held.get(&key).is_some_and(|kept| Arc::ptr_eq(kept, &slot)) {
            held.remove(&key);
        }
    } else if filled {
        // Emptied whole, all but this book, once it holds more than `KEPT`
        // books that read, a slot still filling or failed not counted, so it
        // keeps no more books than that and a read that fails empties
        // nothing. A slot still filling when it goes is filled for those that
        // took it; the next request for its file reads again.
        let mut held = cache.lock().unwrap_or_else(|e| e.into_inner());
        let books = held
            .values()
            .filter(|kept| matches!(kept.get(), Some(Ok(_))))
            .count();
        if books > KEPT && !kept_whole(sha256) {
            held.retain(|_, kept| Arc::ptr_eq(kept, &slot));
        }
    }
    read
}

/// The book at `path` read, split and its images listed, as [`read`] keeps
/// it.
fn read_afresh(path: &std::path::Path) -> Result<Arc<ReadBook>, String> {
    let book = taiyaku_read::read_book(path)?;
    let sentences = book
        .blocks
        .iter()
        .map(|b| utf16_ranges(&b.text, &taiyaku_core::sentences(&b.text)))
        .collect();
    let marks = book
        .blocks
        .iter()
        .map(|b| {
            let ranges: Vec<std::ops::Range<usize>> =
                b.marks.iter().map(|m| m.range.clone()).collect();
            utf16_ranges(&b.text, &ranges)
        })
        .collect();
    // A listing that fails leaves the book without images rather than
    // unread: its text is all it needs to be read.
    let images = taiyaku_read::member_page_names(path).unwrap_or_default();
    let mut numbers = HashMap::with_capacity(images.len());
    for (number, name) in images.iter().enumerate() {
        numbers.entry(name.clone()).or_insert(number);
    }
    // From `numbers`' keys, which are distinct, so a name the archive lists
    // twice is one name here and not ambiguous with itself.
    let mut folded = HashMap::with_capacity(numbers.len());
    for (name, &number) in &numbers {
        folded
            .entry(name.to_ascii_lowercase())
            .and_modify(|held: &mut Option<usize>| *held = None)
            .or_insert(Some(number));
    }
    Ok(Arc::new(ReadBook {
        book,
        sentences,
        marks,
        images,
        numbers,
        folded,
    }))
}

/// The spine document holding block `block` of the book at `path`, its
/// blocks numbered through the edition as [`document`] sends them, or `None`
/// past its last block. Read through [`read`]'s cache, as a reader taps a
/// book it has just been sent.
pub(crate) fn document_at(
    sha256: &str,
    path: &std::path::Path,
    block: usize,
) -> Result<Option<String>, String> {
    Ok(read(sha256, path)?
        .book
        .blocks
        .get(block)
        .map(|block| block.id.document.clone()))
}

/// The length in UTF-16 code units of block `block` of `work`'s book edition
/// `key`, as `sidecar` holds it, read through [`read`]'s cache; `None` where
/// the book has no such block. `Err` where `sidecar` has no edition `key`,
/// the edition is not one file, or its file does not read.
pub(crate) fn block_units(
    work: &crate::Work,
    sidecar: &Sidecar,
    key: &str,
    block: u32,
) -> Result<Option<usize>, String> {
    let edition = sidecar
        .editions
        .get(key)
        .ok_or_else(|| format!("work `{}` has no edition `{key}`", work.id))?;
    let paths = crate::download::member_paths(work, edition);
    let [path] = paths.as_slice() else {
        return Err(format!(
            "work `{}`'s book edition `{key}` is not one file",
            work.id
        ));
    };
    let read = read(&edition.members[0].sha256, path).map_err(|why| {
        format!(
            "work `{}`'s book edition `{key}` did not read: {why}",
            work.id
        )
    })?;
    Ok(usize::try_from(block)
        .ok()
        .and_then(|block| read.book.blocks.get(block))
        .map(|block| block.text.encode_utf16().count()))
}

/// How many tests hold [`read`]'s cache whole (`tests::KeptWhole`).
#[cfg(test)]
static KEEPING_WHOLE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// Whether [`read`] keeps its cache past [`KEPT`] for a read of `sha256`:
/// only while a test holds it whole, since the tests of one `cargo test`
/// process read books into the one cache, and a test that asks whether a book
/// was read once would see it read again whenever another test emptied the
/// cache between its requests; and even then not for a hash a test lets empty
/// it (`tests::HeldReads::emptying`), so that test can watch which reads
/// empty it while no other test's can.
#[cfg(test)]
fn kept_whole(sha256: &str) -> bool {
    KEEPING_WHOLE.load(std::sync::atomic::Ordering::SeqCst) > 0
        && !HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(sha256)
            .is_some_and(|read| read.empties)
}

/// [`read`] empties its cache at [`KEPT`]; only a test holds it whole.
#[cfg(not(test))]
const fn kept_whole(_: &str) -> bool {
    false
}

/// What a test holds of [`read`]'s reads of one hash (`tests::HeldReads`):
/// how many callers have found it unread, how many it waits for, how many
/// reads have begun, how many callers have been handed a failed read, whether
/// the first of those waits before it takes its slot out ([`failed`]), and
/// whether its reads empty the cache at [`KEPT`] while a test holds it whole
/// ([`kept_whole`]).
#[cfg(test)]
struct HeldRead {
    missed: usize,
    wanted: usize,
    reads: usize,
    failures: usize,
    hold_failure: bool,
    empties: bool,
}

/// The hashes tests hold [`read`]'s reads of, and the condition [`reading`]
/// waits on. Only a hash a test registers is touched, so other tests reading
/// books in the same process are not held.
#[cfg(test)]
static HELD_READS: (
    Mutex<std::collections::BTreeMap<String, HeldRead>>,
    std::sync::Condvar,
) = (
    Mutex::new(std::collections::BTreeMap::new()),
    std::sync::Condvar::new(),
);

/// A caller of [`read`] has found `sha256` unread: counted for a held hash,
/// so a test can have the read wait until every caller it sends is past the
/// cache's check, and no timing decides whether they missed together.
#[cfg(test)]
fn missed(sha256: &str) {
    let (held, changed) = &HELD_READS;
    if let Some(read) = held
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get_mut(sha256)
    {
        read.missed += 1;
        changed.notify_all();
    }
}

/// [`read`] is about to read `sha256`'s file: counted for a held hash, then
/// waiting while fewer callers have missed it than the test wants, or until
/// the test lets go ([`wait_while`]).
#[cfg(test)]
fn reading(sha256: &str) {
    let mut reads = HELD_READS.0.lock().unwrap_or_else(|e| e.into_inner());
    let Some(read) = reads.get_mut(sha256) else {
        return;
    };
    read.reads += 1;
    wait_while(&HELD_READS.1, reads, sha256, |read| {
        read.missed < read.wanted
    });
}

/// A caller of [`read`] has been handed a failed read of `sha256` and is
/// about to take its slot out of the map: counted for a held hash, and the
/// first such caller waits there while the test holds it ([`wait_while`]),
/// so a test can have the slot taken out and a newer one put before it looks.
#[cfg(test)]
fn failed(sha256: &str) {
    let mut reads = HELD_READS.0.lock().unwrap_or_else(|e| e.into_inner());
    let Some(read) = reads.get_mut(sha256) else {
        return;
    };
    read.failures += 1;
    if read.failures == 1 {
        wait_while(&HELD_READS.1, reads, sha256, |read| read.hold_failure);
    }
}

/// Waits on `changed`, [`HELD_READS`]'s or [`HELD_ALIGNMENTS`]'s, while
/// `held` is true of `key`'s entry, until the test lets go or drops it. At
/// most 10 s, so a mistake fails a test rather than hangs it.
#[cfg(test)]
fn wait_while<T>(
    changed: &std::sync::Condvar,
    mut entries: std::sync::MutexGuard<'_, std::collections::BTreeMap<String, T>>,
    key: &str,
    held: impl Fn(&T) -> bool,
) {
    let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while let Some(entry) = entries.get(key)
        && held(entry)
    {
        let left = until.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return;
        }
        entries = changed
            .wait_timeout(entries, left)
            .unwrap_or_else(|e| e.into_inner())
            .0;
    }
}

/// [`read`] counts and holds nothing outside a test.
#[cfg(not(test))]
const fn missed(_: &str) {}

/// [`read`] counts and holds nothing outside a test.
#[cfg(not(test))]
const fn reading(_: &str) {}

/// [`read`] counts and holds nothing outside a test.
#[cfg(not(test))]
const fn failed(_: &str) {}

/// Two books' links, block by block and, inside those, sentence by sentence,
/// each sentence numbered through its book.
struct Found {
    blocks: Vec<BlockLink>,
    sentences: Vec<BlockLink>,
}

/// What [`aligned`] keys an alignment by: the `sha256`s of the two files in
/// the order aligned, then the pins between them.
type AlignedKey = (String, String, Vec<(usize, usize)>);

/// One alignment's place in [`aligned`]'s cache: empty until the one caller
/// that fills it has aligned the pair, then that alignment, which every
/// caller that took the slot meanwhile is handed.
type AlignedSlot = Arc<OnceLock<Arc<Found>>>;

/// Alignments by [`AlignedKey`], each in its slot.
type Aligned = HashMap<AlignedKey, AlignedSlot>;

/// The alignment of two books through `pins`, cached by their files'
/// `sha256`s and the pins, since aligning a pair is slow (`docs/notes.md`,
/// "Books: Harry Potter read in the browser, end to end") and its answer
/// changes only with them. Requests that miss together align it once (O680).
fn aligned(
    a: (&str, &[taiyaku_read::Block]),
    b: (&str, &[taiyaku_read::Block]),
    pins: &[(usize, usize)],
) -> Arc<Found> {
    static CACHE: OnceLock<Mutex<Aligned>> = OnceLock::new();
    aligned_in(CACHE.get_or_init(Mutex::default), a, b, pins)
}

/// [`aligned`], into `cache`: the route's is always [`aligned`]'s own, and a
/// test can hand it one no other test's alignments fill or empty.
fn aligned_in(
    cache: &Mutex<Aligned>,
    (a_sha, a): (&str, &[taiyaku_read::Block]),
    (b_sha, b): (&str, &[taiyaku_read::Block]),
    pins: &[(usize, usize)],
) -> Arc<Found> {
    let key = (a_sha.to_string(), b_sha.to_string(), pins.to_vec());
    // The lock is never held while a slot fills, so one pair's alignment
    // holds up no other pair's.
    let slot = Arc::clone(
        cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(key)
            .or_default(),
    );
    if slot.get().is_none() {
        missed_alignment(a_sha);
    }
    let mut filled = false;
    let found = Arc::clone(slot.get_or_init(|| {
        filled = true;
        aligning(a_sha);
        align_afresh(a, b, pins)
    }));
    if filled {
        // Emptied of every finished alignment but this one once it holds
        // more than `KEPT`. A slot still filling stays, so a request for its
        // pair waits on it rather than aligning the pair again; an empty one
        // no caller holds, left by an alignment that panicked, goes.
        let mut held = cache.lock().unwrap_or_else(|e| e.into_inner());
        let done = held.values().filter(|kept| kept.get().is_some()).count();
        if done > KEPT {
            held.retain(|_, kept| {
                (kept.get().is_none() && Arc::strong_count(kept) > 1) || Arc::ptr_eq(kept, &slot)
            });
        }
    }
    found
}

/// `a`'s and `b`'s blocks aligned through `pins`, then their sentences
/// inside those links, as [`aligned`] keeps them.
fn align_afresh(
    a: &[taiyaku_read::Block],
    b: &[taiyaku_read::Block],
    pins: &[(usize, usize)],
) -> Arc<Found> {
    let texts = |blocks: &[taiyaku_read::Block]| -> Vec<String> {
        blocks.iter().map(|b| b.text.clone()).collect()
    };
    let (a, b) = (texts(a), texts(b));
    let a: Vec<&str> = a.iter().map(String::as_str).collect();
    let b: Vec<&str> = b.iter().map(String::as_str).collect();
    let blocks = taiyaku_core::align_texts_pinned(&a, &b, pins);
    let split = |texts: &[&str]| -> Vec<Vec<String>> {
        texts
            .iter()
            .map(|t| {
                taiyaku_core::sentences(t)
                    .into_iter()
                    .map(|r| t[r].to_string())
                    .collect()
            })
            .collect()
    };
    let sentences = taiyaku_core::align_sentences(&split(&a), &split(&b), &blocks);
    Arc::new(Found { blocks, sentences })
}

/// What a test holds of [`aligned`]'s alignments of pairs whose first file
/// is one hash (`tests::HeldAlignments`): how many callers have found one
/// unaligned, how many it waits for, how many alignments have begun, and how
/// many more are to panic once let go.
#[cfg(test)]
struct HeldAlignment {
    missed: usize,
    wanted: usize,
    alignments: usize,
    panics: usize,
}

/// The first hashes tests hold [`aligned`]'s alignments of, and the
/// condition [`aligning`] waits on. Only a hash a test registers is touched.
#[cfg(test)]
static HELD_ALIGNMENTS: (
    Mutex<std::collections::BTreeMap<String, HeldAlignment>>,
    std::sync::Condvar,
) = (
    Mutex::new(std::collections::BTreeMap::new()),
    std::sync::Condvar::new(),
);

/// A caller of [`aligned`] has found a pair whose first file is `a_sha`
/// unaligned: counted for a held hash, as [`missed`] counts a read.
#[cfg(test)]
fn missed_alignment(a_sha: &str) {
    let (held, changed) = &HELD_ALIGNMENTS;
    if let Some(alignment) = held
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get_mut(a_sha)
    {
        alignment.missed += 1;
        changed.notify_all();
    }
}

/// [`aligned`] is about to align a pair whose first file is `a_sha`:
/// counted for a held hash, then waiting while fewer callers have missed it
/// than the test wants, or until the test lets go ([`wait_while`]), then
/// panicking if the test asked for a panic, so it can watch what becomes of
/// the slot an alignment that panics leaves.
#[cfg(test)]
fn aligning(a_sha: &str) {
    let (held, changed) = &HELD_ALIGNMENTS;
    let mut alignments = held.lock().unwrap_or_else(|e| e.into_inner());
    let Some(alignment) = alignments.get_mut(a_sha) else {
        return;
    };
    alignment.alignments += 1;
    changed.notify_all();
    wait_while(changed, alignments, a_sha, |alignment| {
        alignment.missed < alignment.wanted
    });
    let mut alignments = held.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(alignment) = alignments.get_mut(a_sha)
        && alignment.panics > 0
    {
        alignment.panics -= 1;
        // Let go first, so the panic poisons no lock another test takes.
        drop(alignments);
        panic!("a test has this alignment panic");
    }
}

/// [`aligned`] counts and holds nothing outside a test.
#[cfg(not(test))]
const fn missed_alignment(_: &str) {}

/// [`aligned`] counts and holds nothing outside a test.
#[cfg(not(test))]
const fn aligning(_: &str) {}

/// `ranges` of `text`'s bytes as the browser counts the same text: in UTF-16
/// code units, which is how a note's run of text is counted too.
fn utf16_ranges(text: &str, ranges: &[std::ops::Range<usize>]) -> Vec<[usize; 2]> {
    // Most blocks have no marks, and the table below is a word per byte.
    if ranges.is_empty() {
        return Vec::new();
    }
    let mut units = Vec::with_capacity(text.len() + 1);
    let mut n = 0;
    for (at, c) in text.char_indices() {
        units.resize(at + 1, n);
        n += c.len_utf16();
    }
    units.resize(text.len() + 1, n);
    ranges
        .iter()
        .map(|r| [units[r.start], units[r.end]])
        .collect()
}

/// The pins on `work`, none for a work the library holds no row for.
fn pins_of(conn: &rusqlite::Connection, work: &crate::Work) -> Result<Vec<book_pins::Pin>, String> {
    match crate::works::find_row(conn, work)? {
        Some(work_id) => book_pins::pins(conn, work_id),
        None => Ok(Vec::new()),
    }
}

/// What `PUT /api/works/{work}/book/pins` asks: that the hub's block
/// `hub_block` and `edition`'s block `block` start one link, or, with `block`
/// null, that the pin at `hub_block` go. `hub` is the hub of the book the
/// blocks were counted in, as [`get_book`] sent it.
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct PinRequest {
    edition: String,
    hub: String,
    hub_block: u32,
    block: Option<u32>,
}

/// `PUT /api/works/{work}/book/pins`: pin a link of a book's alignment, or
/// unpin one, answering 204. An administrator's, as correcting a pairing is
/// (O58): an alignment is every reader's. `edition` is a book edition other
/// than the hub, and each block one its book has, by its member's count,
/// counted in a book sent with the work's own hub, or 409.
pub(crate) async fn put_pin(
    State(state): State<Arc<ServeState>>,
    AxPath(id): AxPath<String>,
    extensions: axum::http::Extensions,
    body: axum::body::Bytes,
) -> Response {
    let Some(principal) = extensions.get::<crate::auth::Principal>() else {
        return crate::routes::NoPrincipal.into_response();
    };
    if let Some(refusal) = crate::session::administering_or_forbidden(principal, &extensions) {
        return refusal;
    }
    let request: PinRequest = match serde_json::from_slice(&body) {
        Ok(request) => request,
        Err(why) => return (StatusCode::BAD_REQUEST, format!("not a pin: {why}")).into_response(),
    };
    let Some(work) = state.works.get(&id) else {
        return (StatusCode::NOT_FOUND, format!("no work `{id}`")).into_response();
    };
    let books = match read_books(&state, &work).await {
        Ok(books) => books,
        Err(refusal) => return refusal,
    };
    let sidecar = work.sidecar();
    let blocks = |key: &str| {
        sidecar
            .editions
            .get(key)
            .filter(|edition| is_book(key, edition, &books))
            .map(|edition| edition.members[0].pages)
    };
    let (Some(hub_blocks), Some(edition_blocks)) = (blocks(&sidecar.hub), blocks(&request.edition))
    else {
        return (
            StatusCode::NOT_FOUND,
            format!(
                "work `{id}` has no book edition `{}` beside a book hub to pin",
                request.edition
            ),
        )
            .into_response();
    };
    // Pins are kept in the blocks of the work's own hub. `get_book` sends
    // another hub while that hub's file is gone with no scan since, and a pin
    // counted in its blocks would join other blocks here and take away the
    // pins it would seem to cross.
    if request.hub != sidecar.hub {
        return (
            StatusCode::CONFLICT,
            format!(
                "this pin counts the blocks of `{}`, and work `{id}`'s pins count those of its \
                 hub `{}`",
                request.hub, sidecar.hub
            ),
        )
            .into_response();
    }
    let past = request.hub_block >= hub_blocks
        || request.block.is_some_and(|block| block >= edition_blocks)
        || request.edition == sidecar.hub;
    if past {
        return (
            StatusCode::UNPROCESSABLE_ENTITY,
            format!(
                "a pin joins a block of the hub, of {hub_blocks}, to a block of another edition, \
                 of {edition_blocks}; this one does not"
            ),
        )
            .into_response();
    }
    let written = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        let Some(work_id) = crate::works::find_row(&conn, &work)? else {
            return Err(format!(
                "work `{}` has no row in the library to pin on",
                work.id
            ));
        };
        match request.block {
            Some(block) => book_pins::pin(
                &conn,
                work_id,
                &book_pins::Pin {
                    edition: request.edition,
                    hub_block: request.hub_block,
                    block,
                },
            ),
            None => {
                book_pins::unpin(&conn, work_id, &request.edition, request.hub_block).map(|_| ())
            }
        }
    })
    .await;
    match written {
        Ok(Ok(())) => StatusCode::NO_CONTENT.into_response(),
        Ok(Err(why)) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("work `{id}`'s pin could not be written"),
            &why,
        ),
        Err(why) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("work `{id}`'s pin could not be written"),
            &why.to_string(),
        ),
    }
}

#[cfg(test)]
mod tests;
