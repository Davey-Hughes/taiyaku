//! A work whose editions are books: reflowable EPUBs, read as text blocks
//! rather than as pages.

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{Arc, Mutex, OnceLock},
};

use axum::{
    extract::{Path as AxPath, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use taiyaku_core::{BlockLink, Sidecar};
use taiyaku_library::{EndObservation, account::Access, book_pins};
use taiyaku_read::FileStamp;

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

/// Book and coverless-book edition keys of one work from SQLite.
#[derive(Default)]
pub(crate) struct WorkBookKeys {
    pub(crate) books: HashSet<String>,
    pub(crate) coverless: HashSet<String>,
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

fn book_keys_of(conn: &rusqlite::Connection, work: &crate::Work) -> Result<WorkBookKeys, String> {
    match crate::works::find_row(conn, work)? {
        Some(work_id) => Ok(WorkBookKeys {
            books: taiyaku_library::browse::book_keys(conn, work_id)?,
            coverless: taiyaku_library::browse::coverless_book_keys(conn, work_id)?,
        }),
        None => Ok(WorkBookKeys::default()),
    }
}

#[expect(
    clippy::result_large_err,
    reason = "the `Err` carries a `Response`, for `routes::on_the_grant`'s reason: a \
              routing handler's refusal path, called once per request"
)]
async fn run_book_query<T: Send + 'static>(
    state: &Arc<ServeState>,
    work: &Arc<crate::Work>,
    query: impl FnOnce(&rusqlite::Connection, &crate::Work) -> Result<T, String> + Send + 'static,
) -> Result<T, Response> {
    let state = Arc::clone(state);
    let work = Arc::clone(work);
    let id = work.id.clone();
    match tokio::task::spawn_blocking(move || query(&state.library.read(), &work)).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(why)) => Err(crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("work `{id}`'s books could not be read"),
            &why,
        )),
        Err(why) => Err(crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("work `{id}`'s books could not be read"),
            &why.to_string(),
        )),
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
    run_book_query(state, work, books_of).await
}

/// [`books_of`] and [`taiyaku_library::browse::coverless_book_keys`] in one
/// blocking-pool trip.
#[expect(
    clippy::result_large_err,
    reason = "the `Err` carries a `Response`, for `routes::on_the_grant`'s reason: a \
              routing handler's refusal path, called once per request"
)]
pub(crate) async fn read_book_keys(
    state: &Arc<ServeState>,
    work: &Arc<crate::Work>,
) -> Result<WorkBookKeys, Response> {
    run_book_query(state, work, book_keys_of).await
}

/// `GET /api/works/{work}/book`: each book edition the caller sees, as text
/// blocks, and how the hub's blocks align with each other edition's, through
/// the links a person pinned ([`put_pin`]).
///
/// Refused as `get_sidecar` refuses: a work the grant hides answers 404, and
/// an edition it hides is left out. Reading a book is reading its pages, so an
/// account that may not stream is refused too. Tagged and revalidated on
/// every use ([`sent_book`]), so a pin is seen on the very next read.
pub(crate) async fn get_book(
    State(state): State<Arc<ServeState>>,
    AxPath(id): AxPath<String>,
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
    let sidecar = Arc::clone(view.sidecar());
    let access = crate::auth::access_of(&extensions);
    let answered = tokio::task::spawn_blocking(move || {
        sent_book(response_cache(), &state, &work, &sidecar, &access, &headers)
    })
    .await;
    match answered {
        Ok(Ok(SentBook::Unchanged(tag))) => {
            crate::routes::not_modified(&tag, Some(crate::routes::DOCUMENT_CACHE_CONTROL))
        }
        Ok(Ok(SentBook::Document { body, coding, tag })) => {
            let mut response = (
                [
                    (axum::http::header::CONTENT_TYPE, "application/json"),
                    (
                        axum::http::header::CACHE_CONTROL,
                        crate::routes::DOCUMENT_CACHE_CONTROL,
                    ),
                ],
                body,
            )
                .into_response();
            let headers = response.headers_mut();
            if let Some(tag) = tag {
                headers.insert(
                    axum::http::header::ETAG,
                    axum::http::HeaderValue::from_str(&tag).expect("a tag is quoted hex"),
                );
            }
            // The compression layer adds no `Vary` to an answer that already
            // names its coding, so a coded answer carries its own.
            if let Some(name) = coding.name() {
                headers.insert(
                    axum::http::header::CONTENT_ENCODING,
                    axum::http::HeaderValue::from_static(name),
                );
                headers.insert(
                    axum::http::header::VARY,
                    axum::http::HeaderValue::from_static("accept-encoding"),
                );
            }
            response
        }
        Ok(Err(why)) => crate::routes::unreadable(&format!("work `{id}`'s book"), &why),
        Err(why) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("work `{id}`'s book could not be read"),
            &why.to_string(),
        ),
    }
}

/// [`get_book_image`]'s query: `v`, the version the address claims to name.
#[derive(serde::Deserialize)]
pub(crate) struct BookImageQuery {
    v: Option<String>,
}

/// `GET /api/works/{work}/{edition}/book/images/{index}`: image `index` of
/// book edition `edition`, numbered as [`taiyaku_read::book_with_images`]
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
    axum::extract::Query(query): axum::extract::Query<BookImageQuery>,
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
    let what = format!("image {index} of `{key}` of `{id}`");
    let sha256 = edition.members[0].sha256.clone();
    let books = state.book_cache_dir();
    let description = what.clone();
    let served = tokio::task::spawn_blocking(move || {
        let read = read(&books, &sha256, &path)?;
        let version = read
            .archive
            .as_ref()
            .map(|(digest, _)| crate::cover::book_image_version(digest));
        let names_bytes = version.is_some() && query.v == version;
        // Only the verified namespace is strict. Legacy URLs may already
        // cache bytes served without verification, so no evidence uses them.
        let verified_url = query
            .v
            .as_deref()
            .and_then(|v| v.rsplit_once("-b"))
            .and_then(|(_, generation)| generation.parse::<u32>().ok())
            .is_some_and(|generation| generation >= FIRST_VERIFIED_IMAGE_VERSION);
        if !names_bytes && verified_url {
            return Ok(image_unavailable(format!(
                "{description} no longer has that version"
            )));
        }
        let Some(name) = read.images.get(index as usize) else {
            return Ok(image_unavailable(format!("there is no {description}")));
        };
        let freshness = crate::routes::image_cache_control(names_bytes);
        let tag = version.map(|version| format!("\"{version}-p{index}\""));
        let image = if let Some((_, stamp)) = read.archive {
            if FileStamp::of_path(&path)? != stamp {
                return Ok(image_unavailable(format!("{description} changed")));
            }
            if let Some(tag) = &tag
                && crate::routes::if_none_match_hits(&headers, tag)
            {
                return Ok(crate::routes::not_modified(tag, Some(freshness)));
            }
            taiyaku_read::archive_page_at(&path, name, stamp)?
        } else {
            taiyaku_read::archive_page(&path, name)?
        };
        let mut response = (
            [
                (
                    axum::http::header::CONTENT_TYPE,
                    crate::source::type_from_extension(&image.name).to_string(),
                ),
                (axum::http::header::CACHE_CONTROL, freshness.to_string()),
            ],
            image.bytes,
        )
            .into_response();
        if let Some(tag) = tag {
            response.headers_mut().insert(
                axum::http::header::ETAG,
                axum::http::HeaderValue::from_str(&tag).expect("a tag is quoted hex and index"),
            );
        }
        Ok::<_, String>(response)
    })
    .await;
    match served {
        Ok(Ok(response)) => response,
        Ok(Err(why)) => crate::routes::unreadable(&what, &why),
        Err(why) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("{what} could not be read"),
            &why.to_string(),
        ),
    }
}

fn image_unavailable(message: String) -> Response {
    // The archive could return before the reader retries the same address.
    (
        StatusCode::NOT_FOUND,
        [(
            axum::http::header::CACHE_CONTROL,
            crate::routes::PAGE_CACHE_CONTROL,
        )],
        message,
    )
        .into_response()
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

/// What [`document`] is built from besides the books' files, which their
/// digests stand for.
struct Inputs<'a> {
    work: &'a crate::Work,
    /// The caller's view of the work, whose hub is another edition where the
    /// grant hides the work's own.
    sidecar: &'a Sidecar,
    /// The work's own hub, whose blocks `pins` count, so they are aligned
    /// through only where that is the hub sent.
    pinned_to: &'a str,
    pins: &'a [book_pins::Pin],
    /// [`books_of`]'s.
    book_keys: &'a HashSet<String>,
    /// [`with_character_data`]'s digests.
    characters: &'a HashSet<String>,
    /// The catalog revisions allowed under this request's grant.
    revisions: &'a HashMap<String, String>,
}

type BookEdition<'a> = (
    &'a str,
    &'a taiyaku_core::Edition,
    std::path::PathBuf,
    Option<FileStamp>,
);

/// `inputs`' book editions in the order [`document`] reads them, each with
/// the path of its one file.
fn book_editions<'a>(inputs: &Inputs<'a>) -> Vec<BookEdition<'a>> {
    inputs
        .sidecar
        .editions
        .iter()
        .filter(|(key, e)| is_book(key, e, inputs.book_keys))
        .filter_map(|(key, edition)| {
            let [path] = <[std::path::PathBuf; 1]>::try_from(crate::download::member_paths(
                inputs.work,
                edition,
            ))
            .ok()?;
            let stamp = FileStamp::of_path(&path).ok();
            Some((key.as_str(), edition, path, stamp))
        })
        .collect()
}

/// What [`get_book`] answers a request let through.
enum SentBook {
    /// The tag of the client's copy, which is the document.
    Unchanged(String),
    /// The document, serialized, in `coding`, and its tag where it has one.
    Document {
        body: bytes::Bytes,
        coding: Coding,
        tag: Option<String>,
    },
}

/// [`get_book`]'s answer, `sidecar` the caller's view of `work`: `304` where
/// `headers` hold the tag ([`book_tag`]), else the document `sent` (always
/// [`response_cache`] but in a test) keeps under it, else the document built.
/// A document kept goes in [`coding_of`]'s coding, any other as built.
///
/// Take the tag before reading any book, so a cache hit needs no archive
/// read. A document whose file identities or catalog revisions moved during
/// rendering cannot be kept under that tag. A document which left an edition
/// out is also never kept, as its file may come back under the same digest.
fn sent_book(
    sent: &Mutex<ResponseCache>,
    state: &ServeState,
    work: &crate::Work,
    sidecar: &Sidecar,
    access: &Access,
    headers: &axum::http::HeaderMap,
) -> Result<SentBook, String> {
    let (pins, book_keys, characters) = {
        let conn = state.library.read();
        let pins = pins_of(&conn, work)?;
        let book_keys = books_of(&conn, work)?;
        let characters = with_character_data(&state.library, &conn, work, sidecar, &book_keys);
        (pins, book_keys, characters)
    };
    let revisions = match catalog_revisions(state, work, access, &book_keys) {
        Ok(revisions) => revisions,
        Err(why) => {
            crate::routes::log_line(&mut std::io::stderr(), "book revisions unavailable", &why);
            HashMap::new()
        }
    };
    let own = work.sidecar();
    let inputs = &Inputs {
        work,
        sidecar,
        pinned_to: &own.hub,
        pins: &pins,
        book_keys: &book_keys,
        characters: &characters,
        revisions: &revisions,
    };
    sent_projection(sent, state, inputs, headers, || {
        catalog_revisions(state, work, access, &book_keys)
    })
}

fn sent_projection(
    sent: &Mutex<ResponseCache>,
    state: &ServeState,
    inputs: &Inputs<'_>,
    headers: &axum::http::HeaderMap,
    mut read_revisions: impl FnMut() -> Result<HashMap<String, String>, String>,
) -> Result<SentBook, String> {
    let editions = book_editions(inputs);
    let gone: Vec<&str> = editions
        .iter()
        .filter(|(_, _, path, stamp)| stamp.is_none() && matches!(path.try_exists(), Ok(false)))
        .map(|(key, ..)| *key)
        .collect();
    let stamped: Vec<_> = editions
        .iter()
        .map(|(key, edition, _, stamp)| (*key, *edition, gone.contains(key), *stamp))
        .collect();
    let tag = book_tag(inputs, &stamped);
    let mut current = || {
        // The catalog can wait for a reader. Check the files after that wait,
        // just before using the response tied to their stamps.
        (inputs.revisions.is_empty() || read_revisions().as_ref() == Ok(inputs.revisions))
            && editions
                .iter()
                .all(|(_, _, path, stamp)| *stamp == FileStamp::of_path(path).ok())
    };
    let cached = if crate::routes::if_none_match_hits(headers, &tag) {
        Some(SentBook::Unchanged(tag.clone()))
    } else {
        let kept = sent
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&tag)
            .cloned();
        kept.map(|kept| {
            let coding = coding_of(&kept.body, headers);
            SentBook::Document {
                body: kept.in_coding(coding),
                coding,
                tag: Some(tag.clone()),
            }
        })
    };
    let was_cached = cached.is_some();
    // A cache hit can spend time producing its coding; even a 304 must
    // confirm both the files and the catalog before renewing evidence.
    if let Some(cached) = cached
        && current()
    {
        return Ok(cached);
    }
    let (mut document, left_out, verified) = document(&state.book_cache_dir(), inputs, &editions)?;
    // Parsing and alignment can outlast a scan. Confirm after a cold build;
    // a rejected cache candidate already ruled out tagging this response.
    let stable = !was_cached && current();
    if !stable && let Some(editions) = document["editions"].as_object_mut() {
        for edition in editions
            .values_mut()
            .filter_map(serde_json::Value::as_object_mut)
        {
            edition.remove("progress_revision");
        }
    }
    let body = bytes::Bytes::from(serde_json::to_vec(&document).map_err(|why| why.to_string())?);
    if left_out != gone || !stable || !verified {
        return Ok(SentBook::Document {
            body,
            coding: Coding::Identity,
            tag: None,
        });
    }
    if !left_out.is_empty() {
        return Ok(SentBook::Document {
            body,
            coding: Coding::Identity,
            tag: Some(tag),
        });
    }
    let coding = coding_of(&body, headers);
    let kept = Arc::new(Kept::new(body));
    sent.lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert(tag.clone(), Arc::clone(&kept));
    Ok(SentBook::Document {
        body: kept.in_coding(coding),
        coding,
        tag: Some(tag),
    })
}

fn catalog_revisions(
    state: &ServeState,
    work: &crate::Work,
    access: &Access,
    book_keys: &HashSet<String>,
) -> Result<HashMap<String, String>, String> {
    let conn = state.library.read();
    let snapshot = conn.unchecked_transaction().map_err(|e| e.to_string())?;
    let Some(work_id) = crate::works::find_row(&snapshot, work)? else {
        return Ok(HashMap::new());
    };
    taiyaku_library::finished::epub_revisions(&snapshot, access, work_id, book_keys)
}

/// The version of the document [`get_book`] sends for the same inputs, in
/// its tag ([`book_tag`]): bumped when [`document`] changes what it sends,
/// so a client's copy of the old document is not answered `304`.
const BOOK_RESPONSE_VERSION: u32 = 8;

/// The serialized cache and `304` must share the file identity and catalog
/// eligibility of the response that supplied the revision.
fn book_tag(
    inputs: &Inputs<'_>,
    editions: &[(&str, &taiyaku_core::Edition, bool, Option<FileStamp>)],
) -> String {
    let editions: Vec<serde_json::Value> = editions
        .iter()
        .map(|(key, edition, gone, stamp)| {
            let sha256 = &edition.members[0].sha256;
            serde_json::json!([
                key,
                sha256,
                edition.label,
                edition.members[0].pages,
                edition.spreads,
                inputs.characters.contains(sha256),
                inputs.revisions.get(*key),
                gone,
                format!("{stamp:?}"),
            ])
        })
        .collect();
    let pins: Vec<serde_json::Value> = inputs
        .pins
        .iter()
        .map(|pin| serde_json::json!([pin.edition, pin.hub_block, pin.block]))
        .collect();
    let stamp = serde_json::json!([
        BOOK_RESPONSE_VERSION,
        BOOK_CACHE_VERSION,
        crate::about::this_build(),
        inputs.sidecar.work.title,
        inputs.sidecar.hub,
        inputs.pinned_to,
        editions,
        pins,
    ]);
    format!("\"{}\"", hex_digest(stamp.to_string().as_bytes()))
}

/// The SHA-256 of `bytes`, in lowercase hex.
fn hex_digest(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    use std::fmt::Write;
    Sha256::digest(bytes)
        .iter()
        .fold(String::new(), |mut hex, b| {
            let _ = write!(hex, "{b:02x}");
            hex
        })
}

/// How many documents [`response_cache`] keeps. A document is every book of
/// a work, whole, so few: room for the works being read at once, chosen and
/// not measured.
const RESPONSE_KEPT: usize = 16;

/// Documents sent, by tag.
type ResponseCache = crate::lru::LruCache<String, Arc<Kept>>;

/// A document sent, serialized, and in each coding a request has taken it
/// in: compressed once, by the first such request, rather than by the
/// compression layer for every `200`.
struct Kept {
    body: bytes::Bytes,
    gzip: OnceLock<bytes::Bytes>,
    brotli: OnceLock<bytes::Bytes>,
}

impl Kept {
    const fn new(body: bytes::Bytes) -> Self {
        Self {
            body,
            gzip: OnceLock::new(),
            brotli: OnceLock::new(),
        }
    }

    /// The document in `coding`; requests that take a coding at once wait
    /// for the one compressing it.
    fn in_coding(&self, coding: Coding) -> bytes::Bytes {
        let slot = match coding {
            Coding::Identity => return self.body.clone(),
            Coding::Gzip => &self.gzip,
            Coding::Brotli => &self.brotli,
        };
        slot.get_or_init(|| compressed(&self.body, coding)).clone()
    }
}

/// A coding [`get_book`] sends a document in: the compression layer's
/// (`routes::compression`), least preferred first, as tower-http ranks them
/// among codings a request gives the same weight.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Coding {
    Identity,
    Gzip,
    Brotli,
}

impl Coding {
    /// Its `Content-Encoding`; none for the document as it is.
    const fn name(self) -> Option<&'static str> {
        match self {
            Self::Identity => None,
            Self::Gzip => Some("gzip"),
            Self::Brotli => Some("br"),
        }
    }
}

/// The coding to send `body` in for a request with `headers`: the one the
/// compression layer would have compressed it in, and none where the layer
/// sends it as it is, under 32 bytes (tower-http's `SizeAbove`) or where it
/// answers `406`.
fn coding_of(body: &[u8], headers: &axum::http::HeaderMap) -> Coding {
    const LAYER_SMALLEST: usize = 32;
    if body.len() < LAYER_SMALLEST {
        return Coding::Identity;
    }
    negotiated(headers).unwrap_or(Coding::Identity)
}

/// The coding the compression layer sends a JSON answer in for a request
/// with `headers`; `None` where the layer answers `406`. This is tower-http
/// 0.7's `Encoding::from_headers`, which it keeps private, over the codings
/// the layer is built with (`tests` holds the two to agreeing).
fn negotiated(headers: &axum::http::HeaderMap) -> Option<Coding> {
    let offers = || {
        headers
            .get_all(axum::http::header::ACCEPT_ENCODING)
            .iter()
            .filter_map(|value| value.to_str().ok())
            .flat_map(|value| value.split(','))
            .map(|offer| {
                let mut parts = offer.splitn(2, ';');
                (parts.next().unwrap_or_default().trim(), parts.next())
            })
    };
    // A weight that does not read drops its offer, and a coding the layer
    // does not send is no offer.
    let weight = |q: Option<&str>| q.map_or(Some(1000), |q| q_value(q.trim()));
    let named: Vec<(Coding, u16)> = offers()
        .filter_map(|(name, q)| {
            let coding = [
                ("gzip", Coding::Gzip),
                ("x-gzip", Coding::Gzip),
                ("br", Coding::Brotli),
                ("identity", Coding::Identity),
            ]
            .into_iter()
            .find(|(known, _)| name.eq_ignore_ascii_case(known))?
            .1;
            Some((coding, weight(q)?))
        })
        .collect();
    let best = |offered: &mut dyn Iterator<Item = (Coding, u16)>| {
        offered
            .filter(|&(_, q)| q > 0)
            .max_by_key(|&(coding, q)| (q, coding))
            .map(|(coding, _)| coding)
    };
    let Some(any) = offers().find_map(|(name, q)| (name == "*").then(|| weight(q)).flatten())
    else {
        let refused = named.contains(&(Coding::Identity, 0));
        return best(&mut named.iter().copied()).or((!refused).then_some(Coding::Identity));
    };
    best(
        &mut [Coding::Identity, Coding::Gzip, Coding::Brotli]
            .into_iter()
            .map(|coding| {
                let q = named
                    .iter()
                    .find(|(c, _)| *c == coding)
                    .map_or(any, |&(_, q)| q);
                (coding, q)
            }),
    )
}

/// A weight, `q=` and up to three decimals, in thousandths; `None` for any
/// other text, as tower-http reads one.
fn q_value(text: &str) -> Option<u16> {
    let mut chars = text.strip_prefix(['q', 'Q'])?.strip_prefix('=')?.chars();
    let mut value: u16 = match chars.next()? {
        '0' => 0,
        '1' => 1000,
        _ => return None,
    };
    match chars.next() {
        None => return Some(value),
        Some('.') => {}
        Some(_) => return None,
    }
    let mut place = 100;
    for digit in chars {
        let digit = u16::try_from(digit.to_digit(10)?).ok()?;
        if place == 0 {
            return None;
        }
        value += place * digit;
        place /= 10;
    }
    (value <= 1000).then_some(value)
}

/// `body` in `coding` as the compression layer compresses it: the crates
/// tower-http's codecs call, with their settings, at the layer's quality
/// (`routes::COMPRESSION_QUALITY`). Brotli is told the body's size, which
/// the layer's encoder reads off the one chunk it is handed: it picks its
/// match finder by that size, and a long book left to a small guess grows.
fn compressed(body: &[u8], coding: Coding) -> bytes::Bytes {
    let quality = crate::routes::COMPRESSION_QUALITY;
    let mut out = Vec::new();
    match coding {
        Coding::Identity => out.extend_from_slice(body),
        Coding::Gzip => {
            counted_compression();
            let level = u32::try_from(quality).expect("a quality is not negative");
            let mut encoder = flate2::write::GzEncoder::new(out, flate2::Compression::new(level));
            std::io::Write::write_all(&mut encoder, body).expect("memory takes every byte");
            out = encoder.finish().expect("memory takes every byte");
        }
        Coding::Brotli => {
            counted_compression();
            let params = brotli::enc::backward_references::BrotliEncoderParams {
                quality,
                size_hint: body.len(),
                ..Default::default()
            };
            brotli::enc::BrotliCompress(&mut &body[..], &mut out, &params)
                .expect("memory takes every byte");
        }
    }
    // Boxed, so a copy kept holds its bytes alone: `Bytes` made from a `Vec`
    // keeps the whole capacity it grew to.
    bytes::Bytes::from(out.into_boxed_slice())
}

#[cfg(test)]
thread_local! {
    /// How many documents [`compressed`] has compressed on this thread.
    static COMPRESSIONS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// [`compressed`] is compressing a document: counted on its thread, so a
/// test asks how often it compressed without other tests' requests counted.
#[cfg(test)]
fn counted_compression() {
    COMPRESSIONS.with(|count| count.set(count.get() + 1));
}

/// [`compressed`] counts nothing outside a test.
#[cfg(not(test))]
const fn counted_compression() {}

/// The documents [`get_book`] has sent: a book opened again, by this reader
/// or another whose view sends the same, is sent without being built again.
/// The tag alone keys it, since it names everything a document is built from
/// ([`book_tag`]).
fn response_cache() -> &'static Mutex<ResponseCache> {
    static RESPONSE_CACHE: OnceLock<Mutex<ResponseCache>> = OnceLock::new();
    RESPONSE_CACHE.get_or_init(|| Mutex::new(ResponseCache::new(RESPONSE_KEPT)))
}

/// The document [`get_book`] sends, and the keys of the editions it left out:
/// a book of none, `hub` null, for a work with no book edition, which a
/// reader can then say rather than guess.
///
/// Each book is read through [`read`], kept in `books_dir`. `Err` where a
/// book's file is there and does not read, or where no book reads.
fn document<'a>(
    books_dir: &std::path::Path,
    inputs: &Inputs<'a>,
    editions: &[BookEdition<'a>],
) -> Result<(serde_json::Value, Vec<&'a str>, bool), String> {
    let Inputs {
        work,
        sidecar,
        pinned_to,
        pins,
        characters,
        revisions,
        ..
    } = *inputs;
    let mut books = Vec::new();
    let mut unread = None;
    let mut left_out = Vec::new();
    let mut verified = true;
    for (key, edition, path, stamp) in editions {
        // A file no longer there since the last scan leaves its edition out,
        // logged, rather than closing the book: the hub falls to the first
        // edition read, as it does once a scan counts the file gone, and a
        // pin on a left-out edition, or on a left-out hub, has nothing to
        // hold on. A file still there that does not read closes it, as a
        // retry may read it; a hub left out would send another hub.
        match read(books_dir, &edition.members[0].sha256, path) {
            Ok(book) => {
                let same_file = book
                    .archive
                    .as_ref()
                    .is_some_and(|(_, actual)| Some(*actual) == *stamp);
                verified &= same_file;
                books.push((*key, *edition, book, same_file));
            }
            Err(why) if !matches!(path.try_exists(), Ok(false)) => return Err(why),
            Err(why) => {
                crate::routes::log_line(
                    &mut std::io::stderr(),
                    &format!("work `{}`'s book edition `{key}` was left out", work.id),
                    &why,
                );
                unread.get_or_insert(why);
                left_out.push(*key);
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
        .position(|(key, ..)| *key == sidecar.hub)
        .unwrap_or(0);
    let Some((hub_key, _, hub_book, _)) = books.get(hub) else {
        let none = serde_json::json!({
            "title": sidecar.work.title,
            "hub": null,
            "editions": {},
            "alignments": [],
        });
        return Ok((none, left_out, verified));
    };

    let mut alignments = Vec::new();
    for (key, _, book, _) in &books {
        if key == hub_key {
            continue;
        }
        let pinned: Vec<(usize, usize)> = pins
            .iter()
            .filter(|pin| *hub_key == pinned_to && pin.edition == *key)
            .map(|pin| (pin.hub_block as usize, pin.block as usize))
            .collect();
        let a = &hub_book.book.blocks;
        let b = &book.book.blocks;
        let found = match (&hub_book.archive, &book.archive) {
            (Some((a_sha, _)), Some((b_sha, _))) => {
                aligned(books_dir, (a_sha, a), (b_sha, b), &pinned)
            }
            _ => align_afresh(a, b, &pinned),
        };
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
        .map(|(key, edition, read, same_file)| {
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
                "page_progression_direction": read.book.page_progression_direction,
                "blocks": blocks,
            });
            if let Some((digest, _)) = &read.archive {
                sent["image_version"] = crate::cover::book_image_version(digest).into();
                let member = &edition.members[0];
                if *same_file
                    && *digest == member.sha256
                    && blocks.len() == read.book.blocks.len()
                    && u32::try_from(blocks.len()) == Ok(member.pages)
                    && member.pages > 0
                    && edition.spreads.is_empty()
                {
                    let revision = EndObservation::epub_revision(digest, member.pages);
                    if revisions.get(*key) == Some(&revision) && read.end_images_numbered() {
                        sent["progress_revision"] = revision.into();
                    }
                }
            }
            let served: Vec<(&taiyaku_read::Figure, usize)> = read
                .book
                .figures
                .iter()
                .filter_map(|f| Some((f, read.image_number(&f.src)?)))
                .collect();
            let (starts, documents) =
                document_starts(&read.book.blocks, served.iter().map(|&(f, _)| f));
            let figures: Vec<serde_json::Value> = served
                .iter()
                .zip(documents)
                .map(|(&(f, image), document)| {
                    let mut sent = serde_json::json!({
                        "before": f.before,
                        "image": image,
                        "alt": f.alt,
                        "document": document,
                    });
                    if let Some(link) = &f.link {
                        sent["link"] = linked(serde_json::json!({}), &link.to, link.note);
                    }
                    if f.page {
                        sent["page"] = true.into();
                    }
                    if let Some(&(width, height)) = read.figure_sizes.get(&image) {
                        sent["width"] = width.into();
                        sent["height"] = height.into();
                    }
                    sent
                })
                .collect();
            if !figures.is_empty() {
                sent["figures"] = figures.into();
            }
            sent["document_starts"] = starts.into();
            if characters.contains(&edition.members[0].sha256) {
                sent["characters"] = true.into();
            }
            ((*key).to_string(), sent)
        })
        .collect();
    let document = serde_json::json!({
        "title": sidecar.work.title,
        "hub": hub_key,
        "editions": editions,
        "alignments": alignments,
    });
    Ok((document, left_out, verified))
}

/// Where each spine document of a book starts, and the number of the one each
/// of `figures` (those [`document`] sends) was read from. Documents are
/// numbered in reading order, a figure before the block it is set before: a
/// new one starts at the block an item is or is set before, wherever its
/// document differs from the item before's. A document with no block and no
/// figure sent gets none, so a reader never sets apart one it shows nothing of.
///
/// `figures` must come by `before`, as [`taiyaku_read::Book::figures`] holds
/// them: one out of order would number its document after blocks it precedes.
fn document_starts<'a>(
    blocks: &'a [taiyaku_read::Block],
    figures: impl IntoIterator<Item = &'a taiyaku_read::Figure>,
) -> (Vec<usize>, Vec<usize>) {
    let mut starts = Vec::new();
    let mut last = None;
    let mut number = |document: &'a str, at: usize| {
        if last != Some(document) {
            last = Some(document);
            starts.push(at);
        }
        starts.len() - 1
    };
    let mut blocks = blocks.iter().enumerate().peekable();
    let documents = figures
        .into_iter()
        .map(|figure| {
            while let Some((at, block)) = blocks.next_if(|(at, _)| *at < figure.before) {
                number(&block.id.document, at);
            }
            number(&figure.document, figure.before)
        })
        .collect();
    for (at, block) in blocks {
        number(&block.id.document, at);
    }
    (starts, documents)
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

/// How many alignments, and how many books read, each cache keeps in memory:
/// past this the least recently used go, rather than the caches growing with
/// every book ever opened. Chosen, not measured: room for every edition and
/// pair of the few works being read at once. A book or alignment that goes is
/// still kept on disk ([`read`], [`aligned`]).
const KEPT: usize = 32;

/// The version of how a book is read into a [`ReadBook`], its `images` order
/// included, and how two are aligned into a [`Found`], naming the files
/// [`read`] and [`aligned`] keep on disk. A change to either output (which
/// `tests::a_change_to_the_output_kept_on_disk_bumps_book_cache_version` fails
/// on), or to how [`get_book_image`] sends an image, bumps it and leaves the
/// old files to the sweep. A book image's `?v=` and tag carry it, since an
/// index is a place in `images`: a renumbering gives an image a new address
/// rather than other bytes at one a browser keeps for good.
pub(crate) const BOOK_CACHE_VERSION: u32 = 6;
/// Earlier image URLs could be cached with the wrong archive's bytes.
const FIRST_VERIFIED_IMAGE_VERSION: u32 = 4;

/// An edition's book as [`taiyaku_read::read_book`] reads it, with each
/// block's sentences and marks in UTF-16 units ([`utf16_ranges`]), as
/// [`document`] sends them, and the names of its archive's images, whose
/// places in that list number an image as [`get_book_image`] serves it. A
/// `src` is numbered through [`ReadBook::image_number`].
#[derive(serde::Serialize, serde::Deserialize)]
#[cfg_attr(test, derive(Debug, PartialEq))]
struct ReadBook {
    book: taiyaku_read::Book,
    sentences: Vec<Vec<[usize; 2]>>,
    marks: Vec<Vec<[usize; 2]>>,
    images: Vec<String>,
    figure_sizes: BTreeMap<usize, (u32, u32)>,
    /// Only set when the text and image list came from verified archive bytes
    /// (or a projection kept under their verified digest).
    #[serde(skip)]
    archive: Option<(String, FileStamp)>,
    /// Each name in `images` by its place there, the first where an archive
    /// lists a name twice. Made from `images` ([`ReadBook::indexed`]), so
    /// not kept on disk.
    #[serde(skip)]
    numbers: HashMap<String, usize>,
    /// Each distinct name in `numbers` by its ASCII-lowercased form, to its
    /// number, or to `None` where two distinct names fold alike (O329).
    #[serde(skip)]
    folded: HashMap<String, Option<usize>>,
}

impl ReadBook {
    /// `self` with `numbers` and `folded` made from `images`.
    fn indexed(mut self) -> Self {
        let mut numbers = HashMap::with_capacity(self.images.len());
        for (number, name) in self.images.iter().enumerate() {
            numbers.entry(name.clone()).or_insert(number);
        }
        // From `numbers`' keys, which are distinct, so a name the archive
        // lists twice is one name here and not ambiguous with itself.
        let mut folded = HashMap::with_capacity(numbers.len());
        for (name, &number) in &numbers {
            folded
                .entry(name.to_ascii_lowercase())
                .and_modify(|held: &mut Option<usize>| *held = None)
                .or_insert(Some(number));
        }
        self.numbers = numbers;
        self.folded = folded;
        self
    }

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

    /// The end must retain its local images even if the ordinary projection
    /// can omit unresolved references. Numbering identifies the image; the
    /// reader still has to load it.
    fn end_images_numbered(&self) -> bool {
        // Match web/src/bookPages.ts: JavaScript's \s includes Unicode
        // separators, TAB through CR, and BOM (already default-ignorable).
        static TRAILING_IGNORABLE: OnceLock<regex::Regex> = OnceLock::new();
        let count = self.book.blocks.len();
        let Some(index) = count.checked_sub(1) else {
            return false;
        };
        let Some(ranges) = self.marks.get(index) else {
            return false;
        };
        let last = &self.book.blocks[index];
        let ignored = TRAILING_IGNORABLE.get_or_init(|| {
            regex::Regex::new(r"[\p{Default_Ignorable_Code_Point}\p{Separator}\t-\r]")
                .expect("valid trailing-ignorable character class")
        });
        let visible_end = last
            .text
            .trim_end_matches(|c: char| ignored.is_match(c.encode_utf8(&mut [0; 4])))
            .len();
        self.book
            .figures
            .iter()
            .filter(|figure| figure.before == count)
            .all(|figure| self.image_number(&figure.src).is_some())
            && last
                .marks
                .iter()
                .enumerate()
                .all(|(ordinal, mark)| match &mark.kind {
                    taiyaku_read::MarkKind::Image { src, .. }
                        if mark.range.start >= visible_end =>
                    {
                        ranges.get(ordinal).is_some() && self.image_number(src).is_some()
                    }
                    _ => true,
                })
    }

    fn measure_figures(&mut self, images: &mut taiyaku_read::BookImages<'_>) {
        const MEMBER_LIMIT: u64 = 512 * 1024;
        let mut remaining = 4 * 1024 * 1024;
        let mut attempted = HashSet::new();
        // A full-page figure already has a page reserved in the usual paged
        // layout; ordinary figures get the budget first.
        let figures = &self.book.figures;
        let ordered = figures
            .iter()
            .filter(|f| !f.page)
            .chain(figures.iter().filter(|f| f.page));
        for figure in ordered {
            if attempted.len() == 64 || remaining == 0 {
                break;
            }
            let Some(index) = self.image_number(&figure.src) else {
                continue;
            };
            let name = &self.images[index];
            let mime = crate::source::type_from_extension(name);
            if !matches!(mime, "image/png" | "image/jpeg") || !attempted.insert(index) {
                continue;
            }
            if let Some(page) = images.bounded_page(name, MEMBER_LIMIT, &mut remaining)
                && let Some(size) = figure_size(mime, &page.bytes)
            {
                self.figure_sizes.insert(index, size);
            }
        }
    }
}

fn figure_size(mime: &str, bytes: &[u8]) -> Option<(u32, u32)> {
    use image::metadata::Orientation;

    match (mime, image::guess_format(bytes).ok()?) {
        ("image/png", image::ImageFormat::Png) => png_figure_size(bytes),
        ("image/jpeg", image::ImageFormat::Jpeg) => {
            let orientation = taiyaku_read::unambiguous_exif_orientation(bytes)?;
            let (width, height) = crate::cover::image_dimensions(bytes).ok()?;
            if width == 0 || height == 0 {
                return None;
            }
            match orientation {
                Orientation::Rotate90
                | Orientation::Rotate270
                | Orientation::Rotate90FlipH
                | Orientation::Rotate270FlipH => Some((height, width)),
                _ => Some((width, height)),
            }
        }
        _ => None,
    }
}

fn png_figure_size(bytes: &[u8]) -> Option<(u32, u32)> {
    // A PNG decoder may inflate ancillary profiles while finding dimensions.
    // Validate critical chunks without decoding their contents or ancillary data.
    let bytes = bytes.strip_prefix(b"\x89PNG\r\n\x1a\n")?;
    let (header, mut chunks) = bytes.split_at_checked(25)?;
    let (ihdr, crc) = header[4..].split_at(17);
    if &header[..8] != b"\0\0\0\x0dIHDR" || crc32fast::hash(ihdr).to_be_bytes() != crc {
        return None;
    }
    let width = u32::from_be_bytes(ihdr[4..8].try_into().ok()?);
    let height = u32::from_be_bytes(ihdr[8..12].try_into().ok()?);
    let valid_depth = matches!(
        (ihdr[13], ihdr[12]),
        (0 | 3, 1 | 2 | 4) | (0 | 2 | 3 | 4 | 6, 8) | (0 | 2 | 4 | 6, 16)
    );
    if !(1..=0x7fff_ffff).contains(&width)
        || !(1..=0x7fff_ffff).contains(&height)
        || !valid_depth
        || !matches!(ihdr[14..], [0, 0, 0 | 1])
    {
        return None;
    }

    let palette_limit = match ihdr[13] {
        0 | 4 => 0,
        3 => 3 * (1 << ihdr[12]),
        _ => 768,
    };
    let mut has_palette = false;
    let mut image_bytes = None;
    let mut after_idat = false;
    loop {
        let (length, rest) = chunks.split_at_checked(4)?;
        let length = usize::try_from(u32::from_be_bytes(length.try_into().ok()?)).ok()?;
        let (chunk, rest) = rest.split_at_checked(length.checked_add(4)?)?;
        let (crc, rest) = rest.split_at_checked(4)?;
        let kind = &chunk[..4];
        let critical = kind[0].is_ascii_uppercase();
        if !kind.iter().all(u8::is_ascii_alphabetic)
            || (critical && crc32fast::hash(chunk).to_be_bytes() != crc)
        {
            return None;
        }
        match kind {
            b"PLTE"
                if !has_palette
                    && image_bytes.is_none()
                    && (1..=palette_limit).contains(&length)
                    && length.is_multiple_of(3) =>
            {
                has_palette = true;
            }
            b"IDAT" if !after_idat && (ihdr[13] != 3 || has_palette) => {
                *image_bytes.get_or_insert(0) += length;
            }
            b"IEND" => {
                return (length == 0 && image_bytes.unwrap_or(0) > 0).then_some((width, height));
            }
            b"eXIf" => return None,
            _ if critical => return None,
            _ => after_idat = image_bytes.is_some(),
        }
        chunks = rest;
    }
}

/// One file's place in [`read`]'s cache: empty until the one caller that
/// fills it has read the book, then that read's result, which every caller
/// that took the slot meanwhile is handed, a failure included.
type Slot = Arc<OnceLock<Result<Arc<ReadBook>, String>>>;

/// The book at `path`, read and split into sentences once for that file
/// identity and catalog digest. Requests that miss together, as a book's text
/// and every image it draws do, read it once (O334). Kept on disk in `books` by digest
/// alone too, so a restart or eviction can restore it after verifying the
/// current file's bytes ([`read_file`]).
fn read(
    books: &std::path::Path,
    sha256: &str,
    path: &std::path::Path,
) -> Result<Arc<ReadBook>, String> {
    // Keyed by the path too: two copies of one file share a hash, and a
    // request for a copy still there must not be handed the error of one gone
    // since the scan, or [`document`] would close a book that reads.
    static READ_CACHE: OnceLock<Mutex<ReadCache>> = OnceLock::new();
    read_in(
        READ_CACHE.get_or_init(|| Mutex::new(ReadCache::new(KEPT))),
        Some(books),
        sha256,
        path,
    )
}

/// Books read, by the hash and path [`read`] keys them by, each in its slot.
type ReadCache = crate::lru::LruCache<(String, std::path::PathBuf, Option<FileStamp>), Slot>;

/// [`read`], into `cache` and, where `books` is given, a directory of books
/// kept on disk: the route's are always [`read`]'s own, and a test can hand it
/// a cache of the test's own, which no other test's reads fill or evict from,
/// and keep nothing on disk.
fn read_in(
    cache: &Mutex<ReadCache>,
    books: Option<&std::path::Path>,
    sha256: &str,
    path: &std::path::Path,
) -> Result<Arc<ReadBook>, String> {
    let stamp = FileStamp::of_path(path).ok();
    let key = (sha256.to_string(), path.to_path_buf(), stamp);
    // The lock is never held while a slot fills, so one book's read holds up
    // no other book's.
    let slot = Arc::clone(
        cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get_or_insert_with(&key, Slot::default),
    );
    if slot.get().is_none() {
        missed(sha256);
    }
    let file = books.and_then(|books| read_file(books, sha256));
    // The first caller fills the slot; the rest wait here and are handed its
    // result rather than each reading the book.
    let mut filled = false;
    let mut save = false;
    let mut retry = false;
    let read = slot
        .get_or_init(|| {
            filled = true;
            let opened = std::fs::File::open(path);
            let verified = opened
                .as_ref()
                .ok()
                .and_then(|opened| verified_archive(opened, stamp, FileStamp::of_file));
            // The digest on the edition is only a cache lookup hint. An
            // EPUB replaced before a scan must neither restore nor overwrite
            // the old digest's projection on disk.
            let matching = verified
                .as_ref()
                .is_some_and(|(digest, _)| digest == sha256);
            if matching && let Some(mut kept) = file.as_deref().and_then(restore::<ReadBook>) {
                kept.archive = verified;
                return Ok(Arc::new(kept.indexed()));
            }
            reading(sha256);
            let opened = opened.map_err(|e| format!("{}: {e}", path.display()))?;
            let (mut book, listed) = read_afresh(path, &opened)?;
            let unchanged = stamp == FileStamp::of_file(&opened).ok();
            retry =
                stamp.is_some_and(FileStamp::identifies_file) && (!unchanged || verified.is_none());
            if unchanged && listed {
                book.archive = verified;
                save = matching;
            }
            Ok(Arc::new(book))
        })
        .clone();
    // Written once the slot is filled, so those waiting on it are not held
    // up by the write. A book whose images did not list is not written: on
    // disk the failure would outlast the moment it happened in.
    if save && let (Ok(book), Some(file)) = (&read, &file) {
        keep(file, &**book);
    }
    if read.is_err() {
        failed(sha256);
    }
    if read.is_err() || retry {
        // Waiters share the result but the next request can retry a read
        // failure or lost verification. Take only this slot out: one such
        // retry may already have inserted a newer slot under the same key.
        let mut held = cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if held.get(&key).is_some_and(|kept| Arc::ptr_eq(kept, &slot)) {
            held.remove(&key);
        }
    } else if filled && !kept_whole(sha256) {
        // Past `KEPT` books that read, the least recently used go, so a read
        // that fails evicts nothing.
        cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .evict_oldest_where(KEPT, read_spared);
    }
    read
}

/// Bind the digest to the expected opened file, checking its identity on both
/// sides of the read.
fn verified_archive(
    opened: &std::fs::File,
    stamp: Option<FileStamp>,
    stamp_of: impl Fn(&std::fs::File) -> std::io::Result<FileStamp>,
) -> Option<(String, FileStamp)> {
    let actual = stamp_of(opened).ok()?;
    if !actual.identifies_file() || Some(actual) != stamp {
        return None;
    }
    let digest = archive_digest(opened)?;
    (stamp_of(opened).ok() == stamp).then_some((digest, actual))
}

/// Whether [`read_in`]'s eviction spares `slot` and leaves it out of the
/// count: one still filling that a caller holds, so a request for its book
/// waits on that read rather than reading it again (O680), or one holding a
/// failure, which its own caller takes out. Neither is a book kept.
fn read_spared(slot: &Slot) -> bool {
    match slot.get() {
        None => Arc::strong_count(slot) > 1,
        Some(Err(_)) => true,
        Some(Ok(_)) => false,
    }
}

/// Hash the open file without keeping its compressed contents in memory.
fn archive_digest(mut file: &std::fs::File) -> Option<String> {
    use sha2::{Digest, Sha256};
    use std::fmt::Write;
    use std::io::Read;
    let mut hash = Sha256::new();
    let mut buffer = [0; 8192];
    loop {
        let size = file.read(&mut buffer).ok()?;
        if size == 0 {
            break;
        }
        hash.update(&buffer[..size]);
    }
    Some(hash.finalize().iter().fold(String::new(), |mut hex, byte| {
        let _ = write!(hex, "{byte:02x}");
        hex
    }))
}

/// The text and image numbering read from one open archive.
fn read_afresh(path: &std::path::Path, opened: &std::fs::File) -> Result<(ReadBook, bool), String> {
    let (book, mut images) = taiyaku_read::open_book_with_images(path, opened)?;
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
    let listed = images.is_some();
    let mut read = ReadBook {
        book,
        sentences,
        marks,
        images: images
            .as_ref()
            .map_or_else(Vec::new, taiyaku_read::BookImages::names),
        figure_sizes: BTreeMap::new(),
        archive: None,
        numbers: HashMap::new(),
        folded: HashMap::new(),
    }
    .indexed();
    if let Some(images) = &mut images {
        read.measure_figures(images);
    }
    Ok((read, listed))
}

/// Where [`read`] keeps the book of digest `sha256` on disk in `books`.
fn read_file(books: &std::path::Path, sha256: &str) -> Option<std::path::PathBuf> {
    kept_file(books, format!("{sha256}-read-v{BOOK_CACHE_VERSION}.zst"))
}

/// Where [`aligned`] keeps on disk in `books` the alignment of the books of
/// digests `a_sha` and `b_sha`, in that order, through `pins`: named by
/// the pins' digest, taken sorted as `taiyaku_core::align_texts_pinned` takes
/// them, so one set of pins listed in another order names one file.
fn align_file(
    books: &std::path::Path,
    a_sha: &str,
    b_sha: &str,
    pins: &[(usize, usize)],
) -> Option<std::path::PathBuf> {
    let mut sorted = pins.to_vec();
    sorted.sort_unstable();
    let pins = hex_digest(&serde_json::to_vec(&sorted).ok()?);
    kept_file(
        books,
        format!("{a_sha}-{b_sha}-{pins}-align-v{BOOK_CACHE_VERSION}.zst"),
    )
}

/// `name` in `books`, where the cache sweep reads it as a book file
/// (`cache_sweep::parse`), else `None` and nothing is kept: a name it could
/// not read would never be swept, and a digest that is not 64 hex digits, as
/// a hand-edited sidecar can hold, could name a file outside `books`.
fn kept_file(books: &std::path::Path, name: String) -> Option<std::path::PathBuf> {
    matches!(
        crate::cache_sweep::parse(&name),
        Some(crate::cache_sweep::Parsed::Key { .. })
    )
    .then(|| books.join(name))
}

/// What `file` keeps, where it is there and whole, its use recorded for the
/// cache sweep (`cover::record_use`). A file that does not decompress, fails
/// its checksum or does not parse, as a write cut short or a damaged disk
/// leaves, is no file: the caller makes the value again and [`keep`] writes
/// it over this one.
fn restore<T: serde::de::DeserializeOwned>(file: &std::path::Path) -> Option<T> {
    let compressed = std::fs::read(file).ok()?;
    let json = zstd::stream::decode_all(compressed.as_slice()).ok()?;
    let value = serde_json::from_slice(&json).ok()?;
    let _ = crate::cover::record_use(file);
    Some(value)
}

/// Writes `value` to `file`, compressed and checksummed, and discards a
/// failure as `cover::publish` does: what was made is answered either way, so
/// a cache that cannot be written is slow rather than broken. Staged by
/// `taiyaku_read::atomic::write` under the `zst` extension, so a staging file
/// a crash leaves is one the cache sweep reads as a leftover.
fn keep<T: serde::Serialize>(file: &std::path::Path, value: &T) {
    let Some(dir) = file.parent() else {
        return;
    };
    let Ok(json) = serde_json::to_vec(value) else {
        return;
    };
    let compressed = zstd::stream::Encoder::new(Vec::new(), 0).and_then(|mut encoder| {
        encoder.include_checksum(true)?;
        std::io::Write::write_all(&mut encoder, &json)?;
        encoder.finish()
    });
    if let Ok(compressed) = compressed
        && std::fs::create_dir_all(dir).is_ok()
    {
        let _ = taiyaku_read::atomic::write(file, &compressed, "zst");
    }
}

/// The spine document holding block `block` of the book at `path`, its
/// blocks numbered through the edition as [`document`] sends them, or `None`
/// past its last block. Read through [`read`]'s cache, as a reader taps a
/// book it has just been sent.
pub(crate) fn document_at(
    books: &std::path::Path,
    sha256: &str,
    path: &std::path::Path,
    block: usize,
) -> Result<Option<String>, String> {
    Ok(read(books, sha256, path)?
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
    books: &std::path::Path,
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
    let read = read(books, &edition.members[0].sha256, path).map_err(|why| {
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

/// Whether [`read`] keeps every book in its cache past [`KEPT`] for a read of
/// `sha256`: only while a test holds it whole, since the tests of one `cargo
/// test` process read books into the one cache, and a test that asks whether
/// a book was read once would see it read again whenever other tests' reads
/// evicted it between its requests; and even then not for a hash a test lets
/// evict (`tests::HeldReads::evicting`), so that test can watch which reads
/// evict while no other test's do.
#[cfg(test)]
fn kept_whole(sha256: &str) -> bool {
    KEEPING_WHOLE.load(std::sync::atomic::Ordering::SeqCst) > 0
        && !HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(sha256)
            .is_some_and(|read| read.evicts)
}

/// [`read`] evicts past [`KEPT`]; only a test holds its cache whole.
#[cfg(not(test))]
const fn kept_whole(_: &str) -> bool {
    false
}

/// What a test holds of [`read`]'s reads of one hash (`tests::HeldReads`):
/// how many callers have found it unread, how many it waits for, how many
/// reads have begun, how many callers have been handed a failed read, whether
/// the first of those waits before it takes its slot out ([`failed`]), and
/// whether its reads evict past [`KEPT`] while a test holds the cache whole
/// ([`kept_whole`]).
#[cfg(test)]
struct HeldRead {
    missed: usize,
    wanted: usize,
    reads: usize,
    failures: usize,
    hold_failure: bool,
    evicts: bool,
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
#[derive(serde::Serialize, serde::Deserialize)]
#[cfg_attr(test, derive(Debug, PartialEq))]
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
type Aligned = crate::lru::LruCache<AlignedKey, AlignedSlot>;

/// The alignment of two books through `pins`, cached by their files'
/// `sha256`s and the pins, since aligning a pair is slow (`docs/notes.md`,
/// "Books: Harry Potter read in the browser, end to end") and its answer
/// changes only with them. Requests that miss together align it once (O680).
/// Kept on disk in `books` too ([`align_file`]), so a restart or an
/// eviction restores the alignment rather than aligning the pair again.
fn aligned(
    books: &std::path::Path,
    a: (&str, &[taiyaku_read::Block]),
    b: (&str, &[taiyaku_read::Block]),
    pins: &[(usize, usize)],
) -> Arc<Found> {
    static ALIGN_CACHE: OnceLock<Mutex<Aligned>> = OnceLock::new();
    aligned_in(
        ALIGN_CACHE.get_or_init(|| Mutex::new(Aligned::new(KEPT))),
        Some(books),
        a,
        b,
        pins,
    )
}

/// [`aligned`], into `cache` and, where `books` is given, a directory of
/// alignments kept on disk: the route's are always [`aligned`]'s own, and a
/// test can hand it a cache no other test's alignments fill or evict from,
/// and keep nothing on disk.
fn aligned_in(
    cache: &Mutex<Aligned>,
    books: Option<&std::path::Path>,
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
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get_or_insert_with(&key, AlignedSlot::default),
    );
    if slot.get().is_none() {
        missed_alignment(a_sha);
    }
    let file = books.and_then(|books| align_file(books, a_sha, b_sha, pins));
    let mut filled = false;
    let mut afresh = false;
    let found = Arc::clone(slot.get_or_init(|| {
        filled = true;
        if let Some(kept) = file.as_deref().and_then(restore::<Found>) {
            return Arc::new(kept);
        }
        afresh = true;
        aligning(a_sha);
        align_afresh(a, b, pins)
    }));
    // Written once the slot is filled, as [`read_in`] writes a book.
    if afresh && let Some(file) = &file {
        keep(file, &*found);
    }
    if filled {
        // Past `KEPT` alignments, the least recently used go. A slot still
        // filling is spared, so a request for its pair waits on it rather
        // than aligning the pair again; an empty one no caller holds, left by
        // an alignment that panicked, is not.
        cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .evict_oldest_where(KEPT, |kept| {
                kept.get().is_none() && Arc::strong_count(kept) > 1
            });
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
    let sidecar = match work.sidecar_async().await {
        Ok(sidecar) => sidecar,
        Err(refusal) => return refusal,
    };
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
            &format!("work `{id}`'s pin could not be written"),
            &why,
        ),
        Err(why) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("work `{id}`'s pin could not be written"),
            &why.to_string(),
        ),
    }
}

#[cfg(test)]
mod tests;
