use super::*;
use axum::response::Response;

fn edition(paths: &[&str]) -> taiyaku_core::Edition {
    let members: Vec<String> = paths
        .iter()
        .map(|path| format!(r#"{{ "path": "{path}", "sha256": "x", "pages": 1 }}"#))
        .collect();
    serde_json::from_str(&format!(
        r#"{{ "label": "e", "members": [{}], "spreads": [] }}"#,
        members.join(",")
    ))
    .expect("an edition")
}

#[test]
fn one_member_the_scan_read_as_a_book_is_a_book_and_nothing_else_is() {
    let books = HashSet::from(["en".to_string()]);
    assert!(is_book("en", &edition(&["Story/Story v01.zip"]), &books));
    assert!(!is_book("raw", &edition(&["Story/Story v01.epub"]), &books));
    assert!(!is_book("en", &edition(&["a.epub", "b.epub"]), &books));
}

/// A work of two book editions, `en` and `ko`, each an EPUB on disk, and a
/// comic edition, `raw`, with `hub` its hub, called as `principal`.
async fn book_of(dir: &std::path::Path, hub: &str, principal: crate::auth::Principal) -> Response {
    get(&books(dir, hub, false), principal).await
}

/// [`book_of`]'s work, slug `t`, held in the library as a scan holds it, so
/// it can be pinned and its books told; with `fr`, a third book edition, a
/// copy of `en`.
fn books(dir: &std::path::Path, hub: &str, fr: bool) -> Arc<crate::ServeState> {
    Arc::new(books_in(dir, hub, fr, crate::test_support::library()))
}

/// [`books`]'s work held in `library`, for a test that needs a library in a
/// file, which can be reopened.
fn books_in(
    dir: &std::path::Path,
    hub: &str,
    fr: bool,
    library: Arc<taiyaku_library::Library>,
) -> crate::ServeState {
    let shelf = dir.to_string_lossy().into_owned();
    let _ = taiyaku_read::test_support::epub(
        dir,
        "en.epub",
        &["CHAPTER ONE", "“Who?” he asked.", "Nobody."],
    );
    let _ = taiyaku_read::test_support::epub_with(
        dir,
        "ko.epub",
        "<dc:language>ko</dc:language>",
        &["1장", "“누구?”", "그가 물었다.", "아무도."],
    );
    let _ = taiyaku_read::test_support::cbz_pages(dir, "raw.cbz", 2, 0);
    let digest = |file: &str| crate::test_support::sha256_of(&dir.join(file));
    let (en, ko, raw) = (digest("en.epub"), digest("ko.epub"), digest("raw.cbz"));
    let json = format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "ltr" }},
          "editions": {{
            "en": {{ "label": "English", "members": [
              {{ "path": "{shelf}/en.epub", "sha256": "{en}", "pages": 3 }} ], "spreads": [] }},
            "ko": {{ "label": "Korean", "members": [
              {{ "path": "{shelf}/ko.epub", "sha256": "{ko}", "pages": 4 }} ], "spreads": [] }},
            "raw": {{ "label": "Raw", "members": [
              {{ "path": "{shelf}/raw.cbz", "sha256": "{raw}", "pages": 2 }} ], "spreads": [] }}{french}
          }},
          "hub": "{hub}",
          "alignments": []
        }}"#,
        french = if fr {
            format!(
                r#", "fr": {{ "label": "French", "members": [
                  {{ "path": "{shelf}/en.epub", "sha256": "{en}", "pages": 3 }} ], "spreads": [] }}"#
            )
        } else {
            String::new()
        },
    );
    let sidecar = Sidecar::from_json(&json).unwrap();
    let mut state = crate::test_support::state(dir);
    state.library = library;
    crate::test_support::held_as_scanned(
        &state.library,
        dir,
        &sidecar,
        &[
            ("en.epub", "epub-reflow"),
            ("ko.epub", "epub-reflow"),
            ("raw.cbz", "zip"),
        ],
    );
    state.works = crate::Works::fixed(vec![crate::Work::new(
        "t".into(),
        dir.join("taiyaku.json"),
        sidecar,
    )]);
    state
}

async fn get(state: &Arc<crate::ServeState>, principal: crate::auth::Principal) -> Response {
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(principal);
    get_book(
        State(Arc::clone(state)),
        AxPath("t".to_string()),
        axum::http::HeaderMap::new(),
        extensions,
    )
    .await
}

async fn put(
    state: &Arc<crate::ServeState>,
    principal: crate::auth::Principal,
    body: &str,
) -> StatusCode {
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(principal);
    extensions.insert(crate::auth::By::Cookie);
    put_pin(
        State(Arc::clone(state)),
        AxPath("t".to_string()),
        extensions,
        axum::body::Bytes::from(body.to_string()),
    )
    .await
    .status()
}

fn reader() -> crate::auth::Principal {
    crate::auth::Principal {
        user_id: 1,
        role: crate::auth::Role::Admin,
        can_download: true,
        can_stream: true,
        can_stamp: false,
        access: taiyaku_library::account::Access::Every,
    }
}

async fn json_of(response: Response) -> serde_json::Value {
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

fn epub_with_spine_attr(
    dir: &std::path::Path,
    name: &str,
    dc: &str,
    spine_attr: &str,
    body: &str,
) -> std::path::PathBuf {
    use std::io::Write;
    let path = dir.join(name);
    let mut zip = zip::ZipWriter::new(std::fs::File::create(&path).expect("create epub"));
    let mut write = |entry: &str, bytes: &[u8]| {
        zip.start_file(entry, zip::write::SimpleFileOptions::default())
            .expect("start entry");
        zip.write_all(bytes).expect("write entry");
    };
    write("mimetype", b"application/epub+zip");
    write(
        "META-INF/container.xml",
        br#"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf"/></rootfiles></container>"#,
    );
    write(
        "content.opf",
        format!(
            r#"<package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">{dc}</metadata><manifest><item id="t0" href="text.xhtml" media-type="application/xhtml+xml"/></manifest><spine{spine_attr}><itemref idref="t0"/></spine></package>"#
        )
        .as_bytes(),
    );
    write(
        "text.xhtml",
        format!(r#"<html xmlns="http://www.w3.org/1999/xhtml"><body>{body}</body></html>"#)
            .as_bytes(),
    );
    zip.finish().expect("finish epub");
    path
}

#[tokio::test]
async fn an_editions_page_progression_direction_is_served() {
    let tmp = crate::test_support::Fixture::new("book-page-progression-direction");
    let shelf = tmp.to_string_lossy().into_owned();
    let _ = epub_with_spine_attr(
        &tmp,
        "ja-rtl.epub",
        "<dc:language>ja</dc:language>",
        r#" page-progression-direction="rtl""#,
        "<p>縦書き。</p>",
    );
    let _ = epub_with_spine_attr(
        &tmp,
        "ja-ltr.epub",
        "<dc:language>ja</dc:language>",
        r#" page-progression-direction="ltr""#,
        "<p>横書き。</p>",
    );
    let _ = epub_with_spine_attr(
        &tmp,
        "ja-default.epub",
        "<dc:language>ja</dc:language>",
        r#" page-progression-direction="default""#,
        "<p>既定。</p>",
    );
    let digest = |file: &str| crate::test_support::sha256_of(&tmp.join(file));
    let (rtl, ltr, def) = (
        digest("ja-rtl.epub"),
        digest("ja-ltr.epub"),
        digest("ja-default.epub"),
    );
    let json = format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "ltr" }},
          "editions": {{
            "rtl": {{ "label": "RTL", "members": [{{ "path": "{shelf}/ja-rtl.epub", "sha256": "{rtl}", "pages": 1 }}], "spreads": [] }},
            "ltr": {{ "label": "LTR", "members": [{{ "path": "{shelf}/ja-ltr.epub", "sha256": "{ltr}", "pages": 1 }}], "spreads": [] }},
            "def": {{ "label": "Default", "members": [{{ "path": "{shelf}/ja-default.epub", "sha256": "{def}", "pages": 1 }}], "spreads": [] }}
          }},
          "hub": "rtl",
          "alignments": []
        }}"#
    );
    let sidecar = Sidecar::from_json(&json).unwrap();
    let mut state = crate::test_support::state(&tmp);
    state.library = crate::test_support::library();
    crate::test_support::held_as_scanned(
        &state.library,
        &tmp,
        &sidecar,
        &[
            ("ja-rtl.epub", "epub-reflow"),
            ("ja-ltr.epub", "epub-reflow"),
            ("ja-default.epub", "epub-reflow"),
        ],
    );
    state.works = crate::Works::fixed(vec![crate::Work::new(
        "t".into(),
        tmp.join("taiyaku.json"),
        sidecar,
    )]);
    let response = get(&Arc::new(state), reader()).await;
    assert_eq!(response.status(), StatusCode::OK);
    let book = json_of(response).await;
    assert_eq!(book["editions"]["rtl"]["page_progression_direction"], "rtl");
    assert_eq!(book["editions"]["ltr"]["page_progression_direction"], "ltr");
    assert!(
        book["editions"]["def"]
            .as_object()
            .unwrap()
            .get("page_progression_direction")
            .is_some_and(serde_json::Value::is_null)
    );
}

#[tokio::test]
async fn a_book_is_sent_as_blocks_with_the_hubs_alignment_to_each_edition() {
    let tmp = crate::test_support::Fixture::new("book-route");
    let response = book_of(&tmp, "en", reader()).await;
    assert_eq!(response.status(), StatusCode::OK);
    let book = json_of(response).await;

    assert_eq!(book["title"], "T");
    assert_eq!(book["hub"], "en");
    let editions = book["editions"].as_object().unwrap();
    assert_eq!(
        editions.keys().collect::<Vec<_>>(),
        ["en", "ko"],
        "the comic is no book"
    );
    assert_eq!(book["editions"]["ko"]["label"], "Korean");
    assert_eq!(book["editions"]["ko"]["language"], "ko");
    assert!(
        book["editions"]["en"]
            .as_object()
            .unwrap()
            .get("language")
            .is_some_and(serde_json::Value::is_null),
        "a book that declares no language says so"
    );
    assert!(
        book["editions"]["en"]
            .as_object()
            .unwrap()
            .get("page_progression_direction")
            .is_some_and(serde_json::Value::is_null),
        "a book that declares no page-progression-direction says so"
    );
    assert_eq!(
        book["editions"]["en"]["blocks"][1]["text"],
        "“Who?” he asked."
    );
    assert_eq!(book["editions"]["en"]["blocks"][1]["heading"], false);
    assert!(
        book["editions"]["en"]["blocks"][1]
            .as_object()
            .unwrap()
            .get("line")
            .is_some_and(serde_json::Value::is_null),
        "a block the book prints no number for says so"
    );

    let alignments = book["alignments"].as_array().unwrap();
    assert_eq!(alignments.len(), 1);
    assert_eq!(alignments[0]["to"], "ko");
    let links: Vec<[usize; 4]> = serde_json::from_value(alignments[0]["links"].clone()).unwrap();
    assert_eq!(links.first().map(|l| (l[0], l[2])), Some((0, 0)));
    assert_eq!(
        links.last().map(|l| (l[1], l[3])),
        Some((3, 4)),
        "{links:?}"
    );
    assert!(
        links
            .windows(2)
            .all(|w| w[0][1] == w[1][0] && w[0][3] == w[1][2]),
        "{links:?}"
    );
}

#[tokio::test]
async fn the_hub_is_the_works_where_it_is_a_book_and_the_first_book_where_not() {
    for (hub, book_hub) in [("ko", "ko"), ("raw", "en")] {
        let tmp = crate::test_support::Fixture::new("book-route-hub");
        let book = json_of(book_of(&tmp, hub, reader()).await).await;
        assert_eq!(book["hub"], book_hub, "the work's hub is {hub}");
        let alignments = book["alignments"].as_array().unwrap();
        assert_eq!(alignments.len(), 1, "{book}");
        assert_ne!(alignments[0]["to"], book_hub);
    }
}

#[tokio::test]
async fn an_account_that_may_not_stream_is_refused_the_text() {
    let tmp = crate::test_support::Fixture::new("book-route-no-stream");
    let principal = crate::auth::Principal {
        can_stream: false,
        role: crate::auth::Role::User,
        ..reader()
    };
    assert_eq!(
        book_of(&tmp, "en", principal).await.status(),
        StatusCode::FORBIDDEN
    );
}

/// [`get_book`] for the work `pick` chooses, the book's or the comic's, of
/// [`crate::test_support::misnamed`]'s library.
async fn misnamed_book(pick: fn(String, String) -> String) -> Response {
    let tmp = crate::test_support::Fixture::new("book-route-misnamed");
    let (state, book, comic) = crate::test_support::misnamed(&tmp);
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(reader());
    get_book(
        State(state),
        AxPath(pick(book, comic)),
        axum::http::HeaderMap::new(),
        extensions,
    )
    .await
}

#[tokio::test]
async fn a_reflowable_epub_named_zip_is_read_as_a_book() {
    let response = misnamed_book(|book, _| book).await;
    assert_eq!(response.status(), StatusCode::OK);
    let story = json_of(response).await;
    let hub = story["hub"].as_str().expect("a book, as the scan read it");
    assert_eq!(story["editions"][hub]["blocks"][1]["text"], "Two.");
}

#[tokio::test]
async fn a_comic_archive_named_epub_is_no_book() {
    let response = misnamed_book(|_, comic| comic).await;
    assert_eq!(response.status(), StatusCode::OK, "not read as a book");
    let comic = json_of(response).await;
    assert_eq!(comic["hub"], serde_json::Value::Null, "{comic}");
}

#[tokio::test]
async fn a_work_with_no_book_edition_is_a_book_of_none() {
    let tmp = crate::test_support::Fixture::new("book-route-comic");
    let state = crate::test_support::state(&tmp);
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(reader());
    let response = get_book(
        State(Arc::new(state)),
        AxPath("t".to_string()),
        axum::http::HeaderMap::new(),
        extensions,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    let book = json_of(response).await;
    assert_eq!(book["hub"], serde_json::Value::Null);
    assert_eq!(book["editions"], serde_json::json!({}));
}

#[tokio::test]
async fn a_pin_starts_a_link_the_book_route_sends_and_unpinning_takes_it_away() {
    let tmp = crate::test_support::Fixture::new("book-pin");
    let state = books(&tmp, "en", false);
    let links = |book: &serde_json::Value| -> Vec<[usize; 4]> {
        serde_json::from_value(book["alignments"][0]["links"].clone()).unwrap()
    };
    let before = links(&json_of(get(&state, reader()).await).await);
    assert!(!before.iter().any(|l| l[0] == 2 && l[2] == 1), "{before:?}");

    let pin = r#"{"edition": "ko", "hub": "en", "hub_block": 2, "block": 1}"#;
    assert_eq!(put(&state, reader(), pin).await, StatusCode::NO_CONTENT);
    let book = json_of(get(&state, reader()).await).await;
    assert!(
        links(&book).iter().any(|l| l[0] == 2 && l[2] == 1),
        "{book}"
    );
    assert_eq!(book["alignments"][0]["pins"], serde_json::json!([[2, 1]]));

    let unpin = r#"{"edition": "ko", "hub": "en", "hub_block": 2, "block": null}"#;
    assert_eq!(put(&state, reader(), unpin).await, StatusCode::NO_CONTENT);
    let book = json_of(get(&state, reader()).await).await;
    assert_eq!(links(&book), before);
    assert_eq!(book["alignments"][0]["pins"], serde_json::json!([]));
}

#[tokio::test]
async fn a_pin_is_an_administrators_and_joins_a_hub_block_to_another_book_editions() {
    let tmp = crate::test_support::Fixture::new("book-pin-refused");
    let state = books(&tmp, "en", false);
    let user = crate::auth::Principal {
        role: crate::auth::Role::User,
        ..reader()
    };
    let pin = |edition: &str, hub_block: u32, block: u32| {
        format!(
            r#"{{"edition": "{edition}", "hub": "en", "hub_block": {hub_block}, "block": {block}}}"#
        )
    };
    assert_eq!(
        put(&state, user, &pin("ko", 1, 1)).await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(put(&state, reader(), "{}").await, StatusCode::BAD_REQUEST);
    assert_eq!(
        put(&state, reader(), &pin("raw", 1, 1)).await,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        put(&state, reader(), &pin("fr", 1, 1)).await,
        StatusCode::NOT_FOUND
    );
    for past in [pin("ko", 3, 1), pin("ko", 1, 4), pin("en", 1, 1)] {
        assert_eq!(
            put(&state, reader(), &past).await,
            StatusCode::UNPROCESSABLE_ENTITY,
            "{past}"
        );
    }
    assert_eq!(
        put(&state, reader(), &pin("ko", 2, 3)).await,
        StatusCode::NO_CONTENT
    );
}

#[tokio::test]
async fn a_pin_holds_on_its_own_edition_alone() {
    let tmp = crate::test_support::Fixture::new("book-pin-own");
    let state = books(&tmp, "en", true);
    let pin = r#"{"edition": "ko", "hub": "en", "hub_block": 2, "block": 1}"#;
    assert_eq!(put(&state, reader(), pin).await, StatusCode::NO_CONTENT);
    let book = json_of(get(&state, reader()).await).await;
    let pins_to = |to: &str| {
        book["alignments"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["to"] == to)
            .map(|a| a["pins"].clone())
    };
    assert_eq!(pins_to("ko"), Some(serde_json::json!([[2, 1]])));
    assert_eq!(pins_to("fr"), Some(serde_json::json!([])));
}

#[tokio::test]
async fn a_pin_out_of_order_with_an_earlier_one_is_not_sent_as_holding() {
    let tmp = crate::test_support::Fixture::new("book-pin-held");
    let state = books(&tmp, "en", false);
    {
        let conn = state.library.conn();
        for (hub_block, block) in [(1, 2), (2, 1)] {
            conn.execute(
                "INSERT INTO book_pin (work_id, edition, hub_block, block) VALUES (1, 'ko', ?1, ?2)",
                rusqlite::params![hub_block, block],
            )
            .unwrap();
        }
    }
    let book = json_of(get(&state, reader()).await).await;
    assert_eq!(book["alignments"][0]["pins"], serde_json::json!([[1, 2]]));
}

#[tokio::test]
async fn pins_hold_only_against_the_works_own_hub() {
    let tmp = crate::test_support::Fixture::new("book-pin-hub");
    let state = books(&tmp, "en", true);
    let pin = r#"{"edition": "ko", "hub": "en", "hub_block": 2, "block": 1}"#;
    assert_eq!(put(&state, reader(), pin).await, StatusCode::NO_CONTENT);
    let work = state.works.get("t").unwrap();
    let mut seen = (*work.sidecar()).clone();
    seen.editions.remove("en");
    seen.hub = "fr".into();
    let (pins, books) = {
        let conn = state.library.conn();
        (
            pins_of(&conn, &work).unwrap(),
            books_of(&conn, &work).unwrap(),
        )
    };
    let characters = HashSet::new();
    let inputs = Inputs {
        work: &work,
        sidecar: &seen,
        pinned_to: "en",
        pins: &pins,
        book_keys: &books,
        characters: &characters,
        revisions: &HashMap::new(),
    };
    let (book, left_out, _) =
        document(&tmp.join("books"), &inputs, &book_editions(&inputs)).unwrap();
    assert!(left_out.is_empty(), "{left_out:?}");
    assert_eq!(book["hub"], "fr");
    let to_ko = book["alignments"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["to"] == "ko")
        .unwrap();
    assert_eq!(to_ko["pins"], serde_json::json!([]), "{book}");
}

/// `call`'s answer while `work`'s document is held for writing, and whether
/// the async worker stalled meanwhile: the hold is let go once the worker has
/// slept `settle` beside `call`, or with no `settle` once `call` answers, and
/// gives up if the worker never did either. A `settle` lets the pin handler's
/// library read finish first; were it slower, the document would be read
/// uncontended and the test would prove less, never fail.
#[expect(
    clippy::result_large_err,
    reason = "the closure `update` takes answers a `Response` for its refusal, as at its \
              other call sites"
)]
async fn while_the_document_is_held<T: Send + 'static>(
    work: &Arc<crate::Work>,
    settle: Option<std::time::Duration>,
    call: impl std::future::Future<Output = T> + Send + 'static,
) -> (bool, T) {
    let (held_tx, held_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
    let holder = {
        let work = Arc::clone(work);
        std::thread::spawn(move || {
            let mut gave_up = false;
            let _ = work.update(|held| {
                held_tx.send(()).expect("the test is waiting for the hold");
                gave_up = release_rx
                    .recv_timeout(std::time::Duration::from_secs(2))
                    .is_err();
                Ok((Arc::clone(held), ()))
            });
            gave_up
        })
    };
    held_rx.recv().expect("the holder is running");
    let request = tokio::spawn(call);
    let answer = if let Some(settle) = settle {
        tokio::time::sleep(settle).await;
        let _ = release_tx.send(());
        request.await
    } else {
        let answer = request.await;
        let _ = release_tx.send(());
        answer
    }
    .expect("the call did not panic");
    (holder.join().expect("the holder does not panic"), answer)
}

/// O122: a pin whose work's document is held by a writer waits for it on
/// the blocking pool and is written once the writer lets go, and the async
/// worker runs other tasks meanwhile.
#[tokio::test(flavor = "current_thread")]
async fn a_pin_waits_for_a_held_document_off_the_async_worker() {
    let tmp = crate::test_support::Fixture::new("book-pin-held");
    let state = books(&tmp, "en", false);
    let work = state.works.get("t").unwrap();
    let pin = r#"{"edition": "ko", "hub": "en", "hub_block": 2, "block": 1}"#;
    let (stalled, status) =
        while_the_document_is_held(&work, Some(std::time::Duration::from_millis(200)), {
            let state = Arc::clone(&state);
            async move { put(&state, reader(), pin).await }
        })
        .await;
    assert!(
        !stalled,
        "put_pin waited for the document on the async worker"
    );
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert_eq!(pins_held(&state), vec![("ko".to_string(), 2, 1)]);
}

/// O122: a pin whose trip to the blocking pool for its work's document fails
/// is a 500 saying where to look, and writes nothing, rather than waiting for
/// the writer on the async worker.
#[tokio::test(flavor = "current_thread")]
async fn a_pin_whose_document_cannot_be_read_off_the_async_worker_is_a_500() {
    let tmp = crate::test_support::Fixture::new("book-pin-offload-fails");
    let state = books(&tmp, "en", false);
    let work = state.works.get("t").unwrap();
    work.fail_the_offload();
    let pin = r#"{"edition": "ko", "hub": "en", "hub_block": 2, "block": 1}"#;
    let (stalled, response) = while_the_document_is_held(&work, None, {
        let state = Arc::clone(&state);
        async move {
            let mut extensions = axum::http::Extensions::new();
            extensions.insert(reader());
            extensions.insert(crate::auth::By::Cookie);
            put_pin(
                State(state),
                AxPath("t".to_string()),
                extensions,
                axum::body::Bytes::from(pin),
            )
            .await
        }
    })
    .await;
    assert!(!stalled, "put_pin read the document on the async worker");
    assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
    assert_eq!(
        crate::test_support::body_string(response).await,
        "work `t` could not be read; the server's log says why"
    );
    assert_eq!(pins_held(&state), Vec::new());
}

/// The `characters` field `book` sends on edition `key`, `None` where it
/// sends none.
fn flag_of<'a>(book: &'a serde_json::Value, key: &str) -> Option<&'a serde_json::Value> {
    book["editions"][key]
        .as_object()
        .expect("the edition is sent")
        .get("characters")
}

/// [`books`]'s `en` stored in haiyaku, a log under its digest, which it
/// answers.
fn store_en(state: &crate::ServeState, dir: &std::path::Path) -> String {
    let en = crate::test_support::sha256_of(&dir.join("en.epub"));
    taiyaku_library::test_support::store_lamp_alone(&mut state.library.conn(), &en);
    en
}

#[tokio::test]
async fn the_book_says_which_editions_have_character_data() {
    let tmp = crate::test_support::Fixture::new("book-characters");
    let state = books(&tmp, "en", false);
    store_en(&state, &tmp);

    let response = get(&state, reader()).await;
    assert_eq!(response.status(), StatusCode::OK);
    let book = json_of(response).await;
    assert_eq!(flag_of(&book, "en"), Some(&serde_json::Value::Bool(true)));
    assert_eq!(flag_of(&book, "ko"), None, "haiyaku holds no log for ko");
}

#[tokio::test]
async fn with_cards_off_the_book_sends_no_flag() {
    let tmp = crate::test_support::Fixture::new("book-characters-off");
    let db = tmp.join("db");
    std::fs::create_dir_all(&db).expect("the database's directory");
    let open = || Arc::new(taiyaku_library::Library::open(&db.join("library.db")).expect("opens"));
    let mut state = books_in(&tmp, "en", false, open());
    let en = store_en(&state, &tmp);
    state
        .library
        .conn()
        .execute("UPDATE haiyaku_schema SET version = 3", [])
        .expect("a later haiyaku's version");
    state.library = open();
    assert!(state.library.cards_off().is_some(), "cards are off");
    assert_eq!(
        taiyaku_library::characters::holds(&state.library.conn(), &en),
        Ok(true),
        "haiyaku's tables still answer for en, so only cards being off keeps its flag back"
    );

    let response = get(&Arc::new(state), reader()).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(flag_of(&json_of(response).await, "en"), None);
}

#[tokio::test]
async fn a_haiyaku_read_that_fails_sends_no_flag_and_the_book_still_opens() {
    let tmp = crate::test_support::Fixture::new("book-characters-unread");
    let state = books(&tmp, "en", false);
    let en = store_en(&state, &tmp);
    {
        let conn = state.library.conn();
        conn.execute_batch("DROP TABLE haiyaku_order_book")
            .expect("drops a table no other table references");
        assert!(
            taiyaku_library::characters::holds(&conn, &en).is_err(),
            "haiyaku's read of en fails"
        );
    }

    let response = get(&state, reader()).await;
    assert_eq!(response.status(), StatusCode::OK);
    let book = json_of(response).await;
    assert_eq!(
        book["editions"]
            .as_object()
            .unwrap()
            .keys()
            .collect::<Vec<_>>(),
        ["en", "ko"],
        "both books are sent"
    );
    assert_eq!(flag_of(&book, "en"), None);
}

#[tokio::test]
async fn each_block_is_sent_with_its_sentences_and_each_alignment_pairs_them() {
    let tmp = crate::test_support::Fixture::new("book-sentences");
    let book = json_of(book_of(&tmp, "en", reader()).await).await;

    assert_eq!(
        book["editions"]["en"]["blocks"][1]["sentences"],
        serde_json::json!([[0, 16]]),
        "“Who?” he asked. is one sentence, sixteen units long"
    );
    let sentences: Vec<[usize; 4]> =
        serde_json::from_value(book["alignments"][0]["sentences"].clone()).unwrap();
    assert_eq!(sentences.first().map(|l| (l[0], l[2])), Some((0, 0)));
    assert_eq!(
        sentences.last().map(|l| (l[1], l[3])),
        Some((3, 4)),
        "every sentence of either book, the one a block holds each: {sentences:?}"
    );
    assert!(
        sentences
            .windows(2)
            .all(|w| w[0][1] == w[1][0] && w[0][3] == w[1][2]),
        "{sentences:?}"
    );
}

/// A work, slug `t`, of a book edition for each of `editions`, `{key}.epub` in
/// `dir` holding its paragraphs, the first edition its hub, held in the
/// library as a scan holds it: each member named by its file's digest as the
/// file stands now, and its block count.
fn shelf(dir: &std::path::Path, editions: &[(&str, &[&str])]) -> Arc<crate::ServeState> {
    let shelf = dir.to_string_lossy();
    let mut listed = Vec::new();
    let mut walked = Vec::new();
    for (key, paragraphs) in editions {
        let path = taiyaku_read::test_support::epub(dir, &format!("{key}.epub"), paragraphs);
        listed.push(format!(
            r#""{key}": {{ "label": "{key}", "members": [
              {{ "path": "{shelf}/{key}.epub", "sha256": "{}", "pages": {} }} ],
              "spreads": [] }}"#,
            crate::test_support::sha256_of(&path),
            paragraphs.len(),
        ));
        walked.push(format!("{key}.epub"));
    }
    let sidecar = Sidecar::from_json(&format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "ltr" }},
          "editions": {{ {} }},
          "hub": "{}",
          "alignments": []
        }}"#,
        listed.join(","),
        editions[0].0,
    ))
    .unwrap();
    let mut state = crate::test_support::state(dir);
    let walked: Vec<(&str, &str)> = walked
        .iter()
        .map(|file| (file.as_str(), "epub-reflow"))
        .collect();
    crate::test_support::held_as_scanned(&state.library, dir, &sidecar, &walked);
    state.works = crate::Works::fixed(vec![crate::Work::new(
        "t".into(),
        dir.join("taiyaku.json"),
        sidecar,
    )]);
    Arc::new(state)
}

/// While one is held, [`read`]'s cache evicts nothing past [`KEPT`]
/// ([`kept_whole`]). A test whose own reads evict reads into a cache of its
/// own ([`read_cache`]), so it evicts no other test's books.
struct KeptWhole;

impl KeptWhole {
    fn hold() -> Self {
        KEEPING_WHOLE.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self
    }
}

impl Drop for KeptWhole {
    fn drop(&mut self) {
        KEEPING_WHOLE.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
    }
}

#[tokio::test]
async fn a_book_is_read_once_for_its_file_identity_and_again_after_a_change() {
    let _whole = KeptWhole::hold();
    let tmp = crate::test_support::Fixture::new("book-read-once");
    let first_block = |book: serde_json::Value| book["editions"]["en"]["blocks"][0]["text"].clone();
    let state = shelf(&tmp, &[("en", &["As first read."])]);
    let digest = crate::test_support::sha256_of(&tmp.join("en.epub"));
    let reads = HeldReads::of(&digest, 0);
    for _ in 0..2 {
        assert_eq!(
            first_block(json_of(get(&state, reader()).await).await),
            "As first read."
        );
    }
    assert_eq!(reads.reads(), 1);

    let _ = taiyaku_read::test_support::epub(&tmp, "en.epub", &["As changed."]);
    assert_eq!(
        first_block(json_of(get(&state, reader()).await).await),
        "As changed.",
        "the changed file cannot reuse a parsed projection under the old catalog digest"
    );
    assert_eq!(reads.reads(), 2);
}

/// A pin of `edition`'s block 1 to the hub's block 1, which the three
/// editions of [`three_pinned`] would link without it.
async fn pin_one_to_one(state: &Arc<crate::ServeState>, edition: &str) {
    let pin = format!(r#"{{"edition": "{edition}", "hub": "en", "hub_block": 1, "block": 1}}"#);
    assert_eq!(put(state, reader(), &pin).await, StatusCode::NO_CONTENT);
}

/// The pins on [`three_pinned`]'s work, as `(edition, hub_block, block)`.
fn pins_held(state: &Arc<crate::ServeState>) -> Vec<(String, u32, u32)> {
    let work = state.works.get("t").unwrap();
    pins_of(&state.library.conn(), &work)
        .unwrap()
        .into_iter()
        .map(|pin| (pin.edition, pin.hub_block, pin.block))
        .collect()
}

/// A work of three book editions, `en` its hub, with `ja` and `ko` pinned to
/// it, which no request has read yet. Every block names `tag`, so no other
/// call's read of the same text can be cached: a book read once is served by
/// its digest.
async fn three_pinned(dir: &std::path::Path, tag: &str) -> Arc<crate::ServeState> {
    let texts = |blocks: [&str; 3]| blocks.map(|block| format!("{block} ({tag})"));
    let (en, ja, ko) = (
        texts(["The hub's first.", "The hub's second.", "Its third."]),
        texts(["残る版の一。", "残る版の二。", "その三。"]),
        texts(["사라질 판의 하나.", "사라질 판의 둘.", "그 셋."]),
    );
    let state = shelf(
        dir,
        &[
            ("en", &en.each_ref().map(String::as_str)),
            ("ja", &ja.each_ref().map(String::as_str)),
            ("ko", &ko.each_ref().map(String::as_str)),
        ],
    );
    pin_one_to_one(&state, "ja").await;
    pin_one_to_one(&state, "ko").await;
    state
}

/// [`three_pinned`]'s book with the files of `gone` removed and no scan
/// since, before any request has read them.
async fn file_gone(dir: &std::path::Path, gone: &[&str]) -> Response {
    let state = three_pinned(dir, &gone.join("+")).await;
    for key in gone {
        std::fs::remove_file(dir.join(format!("{key}.epub"))).unwrap();
    }
    get(&state, reader()).await
}

#[tokio::test]
async fn an_edition_whose_file_went_since_the_scan_is_left_out_with_its_pins() {
    let tmp = crate::test_support::Fixture::new("book-file-gone");
    let response = file_gone(&tmp, &["ko"]).await;
    assert_eq!(response.status(), StatusCode::OK, "the rest still opens");
    let book = json_of(response).await;
    assert_eq!(book["hub"], "en");
    assert_eq!(
        book["editions"]
            .as_object()
            .unwrap()
            .keys()
            .collect::<Vec<_>>(),
        ["en", "ja"]
    );
    let alignments = book["alignments"].as_array().unwrap();
    assert_eq!(alignments.len(), 1, "{book}");
    assert_eq!(alignments[0]["to"], "ja");
    assert_eq!(
        alignments[0]["pins"],
        serde_json::json!([[1, 1]]),
        "a pin of an edition read holds as it did"
    );
}

#[tokio::test]
async fn a_hub_whose_file_went_since_the_scan_leaves_the_book_to_the_first_edition_read() {
    let tmp = crate::test_support::Fixture::new("book-hub-file-gone");
    let response = file_gone(&tmp, &["en"]).await;
    assert_eq!(response.status(), StatusCode::OK, "the rest still opens");
    let book = json_of(response).await;
    assert_eq!(book["hub"], "ja", "{book}");
    let alignments = book["alignments"].as_array().unwrap();
    assert_eq!(alignments.len(), 1, "{book}");
    assert_eq!(alignments[0]["to"], "ko");
    let links: Vec<[usize; 4]> = serde_json::from_value(alignments[0]["links"].clone()).unwrap();
    assert!(
        links.iter().any(|l| l[0] == 1 && l[2] == 1),
        "a pin of 1 to 1 would hold here: {links:?}"
    );
    assert_eq!(
        alignments[0]["pins"],
        serde_json::json!([]),
        "the pins count the blocks of the hub that was not read: {book}"
    );
}

#[tokio::test]
async fn a_book_none_of_whose_files_can_be_read_is_not_found() {
    let tmp = crate::test_support::Fixture::new("book-files-gone");
    let response = file_gone(&tmp, &["en", "ja", "ko"]).await;
    assert_eq!(
        response.status(),
        StatusCode::NOT_FOUND,
        "unreadable, not a book of none"
    );
}

#[tokio::test]
async fn an_edition_whose_file_is_there_but_does_not_read_closes_the_book() {
    // A file that is there may read on a retry, as one on a share that
    // failed for a moment does; leaving it out would hand the book to another
    // hub until then.
    for spoiled in ["en", "ko"] {
        let tmp = crate::test_support::Fixture::new(&format!("book-file-spoiled-{spoiled}"));
        let state = three_pinned(&tmp, &format!("{spoiled} spoiled")).await;
        std::fs::write(tmp.join(format!("{spoiled}.epub")), "no zip at all").unwrap();
        let response = get(&state, reader()).await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND, "{spoiled}");
    }
}

#[tokio::test]
async fn a_pin_counted_in_a_hub_sent_in_place_of_the_works_own_is_refused() {
    let tmp = crate::test_support::Fixture::new("book-hub-file-gone-pinned");
    let state = three_pinned(&tmp, "pinned while en is gone").await;
    std::fs::remove_file(tmp.join("en.epub")).unwrap();
    let book = json_of(get(&state, reader()).await).await;
    assert_eq!(book["hub"], "ja", "{book}");
    let held = pins_held(&state);
    assert_eq!(held.len(), 2, "{held:?}");

    // What the reader asks of the book it was sent, counted in `ja`'s blocks.
    // Counted in `en`'s, the first crosses `ko`'s pin and the second names
    // it, so either would take it away.
    for request in [
        r#"{"edition": "ko", "hub": "ja", "hub_block": 2, "block": 0}"#,
        r#"{"edition": "ko", "hub": "ja", "hub_block": 1, "block": null}"#,
    ] {
        assert_eq!(
            put(&state, reader(), request).await,
            StatusCode::CONFLICT,
            "{request}"
        );
    }
    assert_eq!(pins_held(&state), held, "the pins on `en` are as they were");
}

/// A library of one book in each of `keys`, `Rowling/Stone [key]/Stone
/// [key].epub`, keyed by a rule as editions of one work and derived, its hub
/// `keys[0]`, the key that sorts first, and the `ko` edition's block 1 pinned
/// to the hub's block 1; then the hub's file removed, the directory scanned
/// and the library derived again. Answers the works the library then
/// projects, and the one work's slug.
fn hub_gone(dir: &std::path::Path, keys: &[&str]) -> (Arc<crate::ServeState>, String) {
    let tree = dir.join("tree");
    for key in keys {
        let folder = tree.join(format!("Rowling/Stone [{key}]"));
        std::fs::create_dir_all(&folder).unwrap();
        let blocks = match *key {
            "ko" => ["1장", "“누구?”", "아무도."],
            "ja" => ["第一章", "「誰？」", "誰も。"],
            _ => ["CHAPTER ONE", "“Who?”", "Nobody."],
        };
        let _ = taiyaku_read::test_support::epub(&folder, &format!("Stone [{key}].epub"), &blocks);
    }
    let library = crate::test_support::library();
    let slug = {
        let conn = library.conn();
        let root = taiyaku_library::scan::add_root(&conn, &tree).unwrap();
        taiyaku_library::scan::scan_root(&conn, &root).unwrap();
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on)
             VALUES (99, 'regex', '^Rowling/(?<title>Stone) \\[(?<edition>[a-z]+)\\]/', 'path')",
            [],
        )
        .unwrap();
        taiyaku_library::derive::derive(&conn).unwrap();
        let (work_id, hub, slug): (i64, String, String) = conn
            .query_row("SELECT id, hub, slug FROM work", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .expect("one work of every translation");
        assert_eq!(hub, keys[0]);
        book_pins::pin(
            &conn,
            work_id,
            &book_pins::Pin {
                edition: "ko".to_string(),
                hub_block: 1,
                block: 1,
            },
        )
        .unwrap();

        std::fs::remove_dir_all(tree.join(format!("Rowling/Stone [{}]", keys[0]))).unwrap();
        taiyaku_library::scan::scan_root(&conn, &root).unwrap();
        taiyaku_library::derive::derive(&conn).unwrap();
        slug
    };
    let works = crate::works::from_library(&library).unwrap();
    let mut state = crate::test_support::state(dir);
    state.library = library;
    state.works = crate::Works::fixed(works);
    (Arc::new(state), slug)
}

async fn get_slug(state: &Arc<crate::ServeState>, slug: &str) -> serde_json::Value {
    let response = get_slug_if(state, slug, reader(), None).await;
    assert_eq!(response.status(), StatusCode::OK);
    json_of(response).await
}

#[cfg(unix)]
#[tokio::test]
async fn progress_revision_tracks_a_scanned_same_count_replacement() {
    let tmp = crate::test_support::Fixture::new("book-progress-revision");
    let (state, slug) = crate::test_support::one_book(&tmp, &["Old text."]);
    let dir = tmp.join("tree/Book");
    let path = dir.join("Book v01.epub");
    let previous = crate::test_support::sha256_of(&path);
    let first = get_slug_if(&state, &slug, reader(), None).await;
    let tag = header_of(&first, axum::http::header::ETAG).unwrap();
    let first = json_of(first).await;
    assert_eq!(
        first["editions"]["raw"]["progress_revision"],
        format!("epub-v1:{previous}:1")
    );

    let replacement = taiyaku_read::test_support::epub(&dir, "next.epub", &["New text."]);
    assert_eq!(
        std::fs::metadata(&path).unwrap().len(),
        std::fs::metadata(&replacement).unwrap().len()
    );
    let modified = std::fs::metadata(&path).unwrap().modified().unwrap();
    std::fs::File::open(&replacement)
        .unwrap()
        .set_modified(modified)
        .unwrap();
    std::fs::rename(replacement, &path).unwrap();

    let pending = get_slug_if(&state, &slug, reader(), Some(&tag)).await;
    assert_eq!(pending.status(), StatusCode::OK);
    assert_ne!(header_of(&pending, axum::http::header::ETAG), Some(tag));
    let pending = json_of(pending).await;
    let raw = &pending["editions"]["raw"];
    assert_eq!(raw["blocks"][0]["text"], "New text.");
    assert!(raw.get("progress_revision").is_none());

    // Ensure the scan sees a change as well as the server's file-identity check.
    std::fs::File::open(&path)
        .unwrap()
        .set_modified(modified + std::time::Duration::from_secs(2))
        .unwrap();
    {
        let conn = state.library.conn();
        let root = taiyaku_library::scan::roots(&conn).unwrap().remove(0);
        taiyaku_library::scan::scan_root(&conn, &root).unwrap();
        taiyaku_library::derive::derive(&conn).unwrap();
    }
    let mut refreshed = crate::test_support::state(&tmp);
    refreshed.library = Arc::clone(&state.library);
    refreshed.works = crate::Works::fixed(crate::works::from_library(&state.library).unwrap());
    let latest = get_slug(&Arc::new(refreshed), &slug).await;
    let digest = crate::test_support::sha256_of(&path);
    assert_ne!(previous, digest);
    assert_eq!(
        latest["editions"]["raw"]["progress_revision"],
        format!("epub-v1:{digest}:1")
    );
}

#[cfg(unix)]
#[tokio::test]
async fn book_revalidation_drops_evidence_from_an_unconfirmed_scan() {
    let tmp = crate::test_support::Fixture::new("book-progress-pending-scan");
    let (state, slug) = crate::test_support::one_book(&tmp, &["Still the same text."]);
    let response = get_slug_if(&state, &slug, reader(), None).await;
    let tag = header_of(&response, axum::http::header::ETAG).unwrap();
    let verified = json_of(response).await;
    assert!(verified["editions"]["raw"]["progress_revision"].is_string());

    state.library.conn().execute(
        "UPDATE scan_entry SET held_sha256 = sha256, sha256 = NULL WHERE format = 'epub-reflow'",
        [],
    ).unwrap();
    let pending = get_slug_if(&state, &slug, reader(), Some(&tag)).await;
    assert_eq!(pending.status(), StatusCode::OK);
    let mut expected = verified;
    expected["editions"]["raw"]
        .as_object_mut()
        .unwrap()
        .remove("progress_revision");
    assert_eq!(
        json_of(pending).await,
        expected,
        "old clients still get the whole book shape"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn a_scan_that_loses_confirmation_during_rendering_prevents_evidence() {
    let tmp = crate::test_support::Fixture::new("book-progress-scan-race");
    let (state, slug) = crate::test_support::one_book(&tmp, &["Can still be read."]);
    let digest = crate::test_support::sha256_of(&tmp.join("tree/Book/Book v01.epub"));
    let held = HeldReads::of(&digest, 2);
    let reading = {
        let state = Arc::clone(&state);
        tokio::spawn(async move { get_slug(&state, &slug).await })
    };
    tokio::task::spawn_blocking(move || {
        wait_until(|| held.reads() == 1, "the document did not begin reading");
        state
            .library
            .conn()
            .execute(
                "UPDATE scan_entry SET held_sha256 = sha256, sha256 = NULL WHERE format = 'epub-reflow'",
                [],
            )
            .unwrap();
        held.release();
    })
    .await
    .unwrap();
    let body = reading.await.unwrap();
    assert_eq!(
        body["editions"]["raw"]["blocks"][0]["text"],
        "Can still be read."
    );
    assert!(body["editions"]["raw"].get("progress_revision").is_none());
}

#[cfg(unix)]
#[test]
fn a_warm_body_cannot_use_a_catalog_snapshot_that_lost_confirmation() {
    book_after_late_change(BookReply::Warm, LateChange::Catalog);
}

#[cfg(unix)]
#[test]
fn a_warm_304_cannot_use_a_catalog_snapshot_that_lost_confirmation() {
    book_after_late_change(BookReply::Conditional, LateChange::Catalog);
}

#[cfg(unix)]
#[test]
fn a_warm_body_cannot_survive_an_archive_swap_during_catalog_confirmation() {
    book_after_late_change(BookReply::Warm, LateChange::Archive);
}

#[cfg(unix)]
#[test]
fn a_warm_304_cannot_survive_an_archive_swap_during_catalog_confirmation() {
    book_after_late_change(BookReply::Conditional, LateChange::Archive);
}

#[cfg(unix)]
#[test]
fn a_cold_document_loses_evidence_after_an_archive_swap_during_catalog_confirmation() {
    book_after_late_change(BookReply::Cold, LateChange::Archive);
}

#[cfg(unix)]
enum BookReply {
    Warm,
    Conditional,
    Cold,
}

#[cfg(unix)]
enum LateChange {
    Catalog,
    Archive,
}

#[cfg(unix)]
fn book_after_late_change(reply: BookReply, change: LateChange) {
    let tmp = crate::test_support::Fixture::new("book-warm-confirmation");
    let (state, slug) = crate::test_support::one_book(&tmp, &["Still readable."]);
    let work = state.works.get(&slug).unwrap();
    let sidecar = work.sidecar();
    let sent = Mutex::new(ResponseCache::new(RESPONSE_KEPT));
    let mut headers = accepting("identity");
    let SentBook::Document {
        body,
        tag: Some(tag),
        ..
    } = sent_book(&sent, &state, &work, &sidecar, &Access::Every, &headers).unwrap()
    else {
        panic!("expected a tagged document");
    };
    assert!(
        sent.lock().unwrap().get(&tag).is_some(),
        "warm serialized body"
    );
    let mut expected: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert!(
        expected["editions"]["raw"]
            .as_object_mut()
            .unwrap()
            .remove("progress_revision")
            .is_some()
    );

    let book_keys = books_of(&state.library.read(), &work).unwrap();
    let revisions = catalog_revisions(&state, &work, &Access::Every, &book_keys).unwrap();
    let inputs = Inputs {
        work: &work,
        sidecar: &sidecar,
        pinned_to: &sidecar.hub,
        pins: &[],
        book_keys: &book_keys,
        characters: &HashSet::new(),
        revisions: &revisions,
    };
    if matches!(reply, BookReply::Conditional) {
        headers.insert(axum::http::header::IF_NONE_MATCH, tag.parse().unwrap());
    }
    let cold = Mutex::new(ResponseCache::new(RESPONSE_KEPT));
    let cache = if matches!(reply, BookReply::Cold) {
        &cold
    } else {
        &sent
    };

    let mut replacement = match change {
        LateChange::Catalog => {
            state.library.conn().execute(
                "UPDATE scan_entry SET held_sha256 = sha256, sha256 = NULL WHERE format = 'epub-reflow'",
                [],
            ).unwrap();
            None
        }
        LateChange::Archive => Some(taiyaku_read::test_support::epub(
            &tmp,
            "replacement.epub",
            &["The replacement text."],
        )),
    };
    let mut reads = 0;
    let SentBook::Document { body, tag, .. } =
        sent_projection(cache, &state, &inputs, &headers, || {
            reads += 1;
            // Replace the archive inside the late lookup, after the request has
            // chosen its original tag, while leaving the scan rows untouched.
            let swapped = replacement.take().map(|replacement| {
                std::fs::rename(replacement, tmp.join("tree/Book/Book v01.epub")).unwrap();
            });
            let current = catalog_revisions(&state, &work, &Access::Every, &book_keys);
            if swapped.is_some() {
                assert_eq!(current.as_ref(), Ok(&revisions));
            }
            current
        })
        .unwrap()
    else {
        panic!("the old tag cannot revalidate after the catalog or archive changes");
    };
    let actual: serde_json::Value = serde_json::from_slice(&body).unwrap();
    match (change, reply) {
        (LateChange::Catalog, _) | (_, BookReply::Cold) => assert_eq!(actual, expected),
        (LateChange::Archive, _) => {
            let edition = &actual["editions"]["raw"];
            assert_eq!(edition["blocks"][0]["text"], "The replacement text.");
            assert!(edition.get("progress_revision").is_none());
        }
    }
    assert!(tag.is_none());
    assert_eq!(
        reads, 1,
        "confirm the catalog once at the response boundary"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn catalog_numbering_that_does_not_match_the_projection_cannot_supply_evidence() {
    let tmp = crate::test_support::Fixture::new("book-progress-wrong-count");
    let (state, slug) = crate::test_support::one_book(&tmp, &["Only one."]);
    {
        let conn = state.library.conn();
        conn.execute("UPDATE member SET pages = 2", []).unwrap();
        conn.execute(
            "UPDATE scan_entry SET pages = 2 WHERE format = 'epub-reflow'",
            [],
        )
        .unwrap();
    }
    let mut refreshed = crate::test_support::state(&tmp);
    refreshed.library = Arc::clone(&state.library);
    refreshed.works = crate::Works::fixed(crate::works::from_library(&state.library).unwrap());

    let body = get_slug(&Arc::new(refreshed), &slug).await;
    let raw = &body["editions"]["raw"];
    assert_eq!(raw["blocks"].as_array().unwrap().len(), 1);
    assert_eq!(raw["blocks"][0]["text"], "Only one.");
    assert!(raw.get("progress_revision").is_none());
}

#[tokio::test]
async fn a_book_whose_hub_file_went_is_sent_from_the_translation_left() {
    let tmp = crate::test_support::Fixture::new("book-hub-gone");
    let (state, slug) = hub_gone(&tmp, &["en", "ko"]);
    let work = state.works.get(&slug).unwrap();
    assert_eq!(
        work.sidecar().hub,
        "en",
        "the work keeps the hub whose file went"
    );

    let book = get_slug(&state, &slug).await;
    assert_eq!(book["hub"], "ko", "{book}");
    assert_eq!(
        book["editions"]
            .as_object()
            .unwrap()
            .keys()
            .collect::<Vec<_>>(),
        ["ko"],
        "the edition whose file went is no book"
    );
    assert_eq!(book["editions"]["ko"]["blocks"][1]["text"], "“누구?”");
    assert_eq!(book["alignments"], serde_json::json!([]), "{book}");
}

#[tokio::test]
async fn a_pin_to_a_hub_whose_file_went_holds_between_no_two_translations_left() {
    let tmp = crate::test_support::Fixture::new("book-hub-gone-pinned");
    let (state, slug) = hub_gone(&tmp, &["en", "ja", "ko"]);

    let book = get_slug(&state, &slug).await;
    assert_eq!(book["hub"], "ja", "the first book left: {book}");
    let alignments = book["alignments"].as_array().unwrap();
    assert_eq!(alignments.len(), 1, "{book}");
    assert_eq!(alignments[0]["to"], "ko");
    let links: Vec<[usize; 4]> = serde_json::from_value(alignments[0]["links"].clone()).unwrap();
    assert!(
        links.iter().any(|l| l[0] == 1 && l[2] == 1),
        "a pin of 1 to 1 would hold here: {links:?}"
    );
    assert_eq!(alignments[0]["pins"], serde_json::json!([]), "{book}");

    let mut extensions = axum::http::Extensions::new();
    extensions.insert(reader());
    extensions.insert(crate::auth::By::Cookie);
    let pin = r#"{"edition": "ko", "hub": "ja", "hub_block": 1, "block": 1}"#;
    assert_eq!(
        put_pin(State(state), AxPath(slug), extensions, pin.into())
            .await
            .status(),
        StatusCode::NOT_FOUND,
        "a pin counts the blocks of the work's own hub, which is no book now"
    );
}

#[test]
fn a_sentence_is_counted_in_utf16_units_as_the_browser_counts_it() {
    // An emoji is four bytes, one character and two units.
    let text = "A😀. B.";
    assert_eq!(
        super::utf16_ranges(text, &taiyaku_core::sentences(text)),
        [[0, 4], [5, 7]]
    );
}

/// A one-pixel PNG of the gray `level`, so two images in one archive differ.
fn png(level: u8) -> Vec<u8> {
    sized_png(1, 1, level)
}

fn sized_png(width: u32, height: u32, level: u8) -> Vec<u8> {
    let mut bytes = Vec::new();
    image::GrayImage::from_pixel(width, height, image::Luma([level]))
        .write_to(
            &mut std::io::Cursor::new(&mut bytes),
            image::ImageFormat::Png,
        )
        .expect("encode the fixture PNG");
    bytes
}

/// An EPUB at `dir/name` whose one spine document's body is `body`, beside
/// `images`, each written at its archive path. `epub_with` writes no file
/// but the document, so it can hold no image.
fn illustrated_epub(
    dir: &std::path::Path,
    name: &str,
    body: &str,
    images: &[(&str, &[u8])],
) -> std::path::PathBuf {
    illustrated_epub_at(dir, name, ("", "text.xhtml"), body, images)
}

/// [`illustrated_epub`], its package at `{package}content.opf` and its
/// document at `document`, a path from the package's directory, as published
/// EPUBs file them in folders of their own.
fn illustrated_epub_at(
    dir: &std::path::Path,
    name: &str,
    (package, document): (&str, &str),
    body: &str,
    images: &[(&str, &[u8])],
) -> std::path::PathBuf {
    epub_of(dir, name, (package, ""), &[(document, body)], images)
}

/// An EPUB at `dir/name`, its package at `{package}content.opf` holding the
/// Dublin Core elements `dc` and reading `documents` in order, each a path
/// from the package's directory and its body, beside `images`, each written
/// at its archive path.
fn epub_of(
    dir: &std::path::Path,
    name: &str,
    (package, dc): (&str, &str),
    documents: &[(&str, &str)],
    images: &[(&str, &[u8])],
) -> std::path::PathBuf {
    use std::io::Write;
    let path = dir.join(name);
    let mut zip = zip::ZipWriter::new(std::fs::File::create(&path).expect("create epub"));
    let mut write = |entry: &str, bytes: &[u8]| {
        zip.start_file(entry, zip::write::SimpleFileOptions::default())
            .expect("start entry");
        zip.write_all(bytes).expect("write entry");
    };
    write("mimetype", b"application/epub+zip");
    write(
        "META-INF/container.xml",
        format!(r#"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="{package}content.opf"/></rootfiles></container>"#)
            .as_bytes(),
    );
    let (mut items, mut spine) = (String::new(), String::new());
    for (n, (document, _)) in documents.iter().enumerate() {
        items.push_str(&format!(
            r#"<item id="t{n}" href="{document}" media-type="application/xhtml+xml"/>"#
        ));
        spine.push_str(&format!(r#"<itemref idref="t{n}"/>"#));
    }
    write(
        &format!("{package}content.opf"),
        format!(r#"<package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">{dc}</metadata><manifest>{items}</manifest><spine>{spine}</spine></package>"#)
            .as_bytes(),
    );
    for (document, body) in documents {
        write(
            &format!("{package}{document}"),
            format!(r#"<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>{body}</body></html>"#)
                .as_bytes(),
        );
    }
    for (entry, bytes) in images {
        write(entry, bytes);
    }
    zip.finish().expect("finish epub");
    path
}

/// The body of [`illustrated`]'s `en`: marks of every kind, a figure, and an
/// image of each kind whose file the archive does not hold.
const ILLUSTRATED: &str = concat!(
    r#"<p id="top">😀 <i>é</i></p>"#,
    r#"<img src="map.png" alt="Map"/>"#,
    r#"<p>A<img src="g.png" alt="*"/>b<img src="gone.png" alt="x"/></p>"#,
    r#"<img src="gone.png" alt="Gone"/>"#,
    r##"<p><ruby>坊<rt>ぼっ</rt></ruby> <a href="https://example.com/">out</a> <a href="#top">up</a></p>"##,
);

/// A work, slug `t`, held as a scan holds it: `en`, its hub, an EPUB of
/// [`ILLUSTRATED`] holding `g.png` and `map.png`, which the archive lists in
/// that order; `ko`, a plain EPUB; and `raw`, a comic.
fn illustrated(dir: &std::path::Path) -> Arc<crate::ServeState> {
    let shelf = dir.to_string_lossy().into_owned();
    illustrated_epub(
        dir,
        "en.epub",
        ILLUSTRATED,
        &[("map.png", &png(200)), ("g.png", &png(10))],
    );
    let _ = taiyaku_read::test_support::epub(dir, "ko.epub", &["하나.", "둘.", "셋."]);
    let _ = taiyaku_read::test_support::cbz_pages(dir, "raw.cbz", 2, 0);
    let digest = |file: &str| crate::test_support::sha256_of(&dir.join(file));
    let json = format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "ltr" }},
          "editions": {{
            "en": {{ "label": "English", "members": [
              {{ "path": "{shelf}/en.epub", "sha256": "{en}", "pages": 3 }} ], "spreads": [] }},
            "ko": {{ "label": "Korean", "members": [
              {{ "path": "{shelf}/ko.epub", "sha256": "{ko}", "pages": 3 }} ], "spreads": [] }},
            "raw": {{ "label": "Raw", "members": [
              {{ "path": "{shelf}/raw.cbz", "sha256": "{raw}", "pages": 2 }} ], "spreads": [] }}
          }},
          "hub": "en",
          "alignments": []
        }}"#,
        en = digest("en.epub"),
        ko = digest("ko.epub"),
        raw = digest("raw.cbz"),
    );
    let sidecar = Sidecar::from_json(&json).unwrap();
    let mut state = crate::test_support::state(dir);
    crate::test_support::held_as_scanned(
        &state.library,
        dir,
        &sidecar,
        &[
            ("en.epub", "epub-reflow"),
            ("ko.epub", "epub-reflow"),
            ("raw.cbz", "zip"),
        ],
    );
    state.works = crate::Works::fixed(vec![crate::Work::new(
        "t".into(),
        dir.join("taiyaku.json"),
        sidecar,
    )]);
    Arc::new(state)
}

/// `GET /api/works/t/{edition}/book/images/{index}` as `principal`, sending
/// `if_none_match` where given.
async fn image(
    state: &Arc<crate::ServeState>,
    principal: crate::auth::Principal,
    (edition, index): (&str, &str),
    if_none_match: Option<&str>,
) -> Response {
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(principal);
    let mut headers = axum::http::HeaderMap::new();
    if let Some(tag) = if_none_match {
        headers.insert(
            axum::http::header::IF_NONE_MATCH,
            axum::http::HeaderValue::from_str(tag).unwrap(),
        );
    }
    get_book_image(
        State(Arc::clone(state)),
        AxPath(("t".to_string(), edition.to_string(), index.to_string())),
        axum::extract::Query(BookImageQuery { v: None }),
        headers,
        extensions,
    )
    .await
}

#[tokio::test]
async fn a_books_marks_and_figures_are_sent_in_utf16() {
    let tmp = crate::test_support::Fixture::new("book-marks");
    let book = json_of(get(&illustrated(&tmp), reader()).await).await;
    let en = &book["editions"]["en"];

    assert_eq!(en["blocks"][0]["text"], "😀 é");
    assert_eq!(
        en["blocks"][0]["marks"],
        serde_json::json!([{"kind": "italic", "start": 3, "end": 4}]),
        "the emoji is two units and the space one, where it is five bytes"
    );
    assert_eq!(
        en["blocks"][1]["marks"],
        serde_json::json!([{"kind": "image", "start": 1, "end": 1, "image": 0, "alt": "*"}]),
        "g.png is the archive's first image; gone.png, which it does not hold, is left out"
    );
    assert_eq!(
        en["blocks"][2]["marks"],
        serde_json::json!([
            {"kind": "ruby", "start": 0, "end": 1, "reading": "ぼっ"},
            {"kind": "link", "start": 2, "end": 5, "url": "https://example.com/", "note": false},
            {"kind": "link", "start": 6, "end": 8, "block": 0, "note": false},
        ])
    );
    assert_eq!(
        en["figures"],
        serde_json::json!([{"before": 1, "image": 1, "alt": "Map", "width": 1, "height": 1,
            "document": 0}]),
        "the figure whose file is gone is left out"
    );
    assert_eq!(
        en["document_starts"],
        serde_json::json!([0]),
        "a book of one document starts it at its first block"
    );
}

#[tokio::test]
async fn an_image_set_in_a_link_is_sent_with_the_link() {
    let tmp = crate::test_support::Fixture::new("book-linked-images");
    illustrated_epub(
        &tmp,
        "en.epub",
        concat!(
            r##"<p id="top">Go <a href="#top"><img src="a.png" alt="Up"/></a> on<sup><a href="#top"><img src="b.png" alt="*"/></a></sup>.</p>"##,
            r#"<a href="https://example.com/"><img src="b.png" alt="Ad"/></a><img src="a.png" alt="Plain"/>"#,
        ),
        &[("a.png", &png(10)), ("b.png", &png(200))],
    );
    let book = json_of(get(&one_book(&tmp, "en.epub"), reader()).await).await;
    let en = &book["editions"]["en"];
    assert_eq!(en["blocks"][0]["text"], "Go on.");
    assert_eq!(
        en["blocks"][0]["marks"],
        serde_json::json!([
            {"kind": "image", "start": 3, "end": 3, "image": 0, "alt": "Up",
             "link": {"block": 0, "note": false}},
            {"kind": "image", "start": 5, "end": 5, "image": 1, "alt": "*",
             "link": {"block": 0, "note": true}},
        ])
    );
    assert_eq!(
        en["figures"],
        serde_json::json!([
            {"before": 1, "image": 1, "alt": "Ad", "width": 1, "height": 1, "document": 0,
             "link": {"url": "https://example.com/", "note": false}},
            {"before": 1, "image": 0, "alt": "Plain", "width": 1, "height": 1, "document": 0},
        ])
    );
}

#[tokio::test]
async fn a_figure_that_is_its_documents_whole_content_is_sent_as_a_page() {
    let tmp = crate::test_support::Fixture::new("book-image-page");
    illustrated_epub(
        &tmp,
        "en.epub",
        r#"<div><img src="a.png" alt="Cover"/></div>"#,
        &[("a.png", &png(10))],
    );
    let book = json_of(get(&one_book(&tmp, "en.epub"), reader()).await).await;
    assert_eq!(
        book["editions"]["en"]["figures"],
        serde_json::json!([{"before": 0, "image": 0, "alt": "Cover", "page": true,
            "width": 1, "height": 1, "document": 0}]),
        "an image that is its document's whole content is sent with \"page\": true"
    );
}

#[tokio::test]
async fn the_book_marks_where_each_document_starts() {
    let tmp = crate::test_support::Fixture::new("book-document-starts");
    epub_of(
        &tmp,
        "en.epub",
        ("", ""),
        &[
            ("cover.xhtml", r#"<img src="cover.png" alt="Cover"/>"#),
            (
                "one.xhtml",
                r#"<p>One.</p><p>Two.</p><img src="one.png" alt="One"/>"#,
            ),
            ("gone.xhtml", r#"<img src="gone.png" alt="Gone"/>"#),
            (
                "two.xhtml",
                r#"<img src="two.png" alt="Two"/><p>Three.</p>"#,
            ),
            ("three.xhtml", "<p>Four.</p>"),
        ],
        &[
            ("cover.png", &png(10)),
            ("one.png", &png(100)),
            ("two.png", &png(200)),
        ],
    );
    let book = json_of(get(&one_book(&tmp, "en.epub"), reader()).await).await;
    let en = &book["editions"]["en"];
    assert_eq!(
        en["document_starts"],
        serde_json::json!([0, 0, 2, 3]),
        "the cover and one.xhtml both start at block 0, two.xhtml with its image before \
         block 2, three.xhtml, after the last figure, at its block 3; gone.xhtml, of nothing \
         sent, is not numbered"
    );
    let figures: Vec<serde_json::Value> = en["figures"]
        .as_array()
        .expect("figures are sent")
        .iter()
        .map(|figure| serde_json::json!([figure["before"], figure["document"]]))
        .collect();
    assert_eq!(
        figures,
        [
            serde_json::json!([0, 0]),
            serde_json::json!([2, 1]),
            serde_json::json!([2, 2]),
        ],
        "each figure, as (before, document), names the document it was read from, not the \
         block it is set before"
    );
}

#[tokio::test]
async fn a_block_with_no_marks_sends_no_marks_field() {
    let tmp = crate::test_support::Fixture::new("book-no-marks");
    let book = json_of(book_of(&tmp, "en", reader()).await).await;
    let block = book["editions"]["en"]["blocks"][0].as_object().unwrap();
    assert_eq!(block["text"], "CHAPTER ONE");
    assert!(!block.contains_key("marks"), "{block:?}");
}

#[tokio::test]
async fn an_edition_with_no_figures_sends_no_figures_field() {
    let tmp = crate::test_support::Fixture::new("book-no-figures");
    let book = json_of(get(&illustrated(&tmp), reader()).await).await;
    let ko = book["editions"]["ko"].as_object().unwrap();
    assert!(!ko.contains_key("figures"), "{ko:?}");
}

#[tokio::test]
async fn a_book_image_is_served_by_its_index() {
    let tmp = crate::test_support::Fixture::new("book-image");
    let state = illustrated(&tmp);
    let response = image(&state, reader(), ("en", "1"), None).await;
    assert_eq!(response.status(), StatusCode::OK);
    let headers = response.headers().clone();
    assert_eq!(headers[axum::http::header::CONTENT_TYPE], "image/png");
    assert_eq!(
        headers[axum::http::header::CACHE_CONTROL],
        crate::routes::PAGE_CACHE_CONTROL
    );
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap();
    assert_eq!(bytes.as_ref(), png(200).as_slice(), "map.png, the second");

    #[cfg(unix)]
    {
        let tag = headers[axum::http::header::ETAG].to_str().unwrap();
        let again = image(&state, reader(), ("en", "1"), Some(tag)).await;
        assert_eq!(again.status(), StatusCode::NOT_MODIFIED);
        assert_eq!(
            again.headers()[axum::http::header::CACHE_CONTROL],
            crate::routes::PAGE_CACHE_CONTROL,
            "a 304 without it leaves the client's entry as stale as it was"
        );
        let other = image(&state, reader(), ("en", "0"), None).await;
        assert_ne!(
            other.headers()[axum::http::header::ETAG],
            headers[axum::http::header::ETAG],
            "each image of a member has a tag of its own"
        );
    }
}

#[tokio::test]
async fn a_book_image_past_the_list_is_404() {
    let tmp = crate::test_support::Fixture::new("book-image-past");
    let state = illustrated(&tmp);
    assert_eq!(
        image(&state, reader(), ("en", "2"), None).await.status(),
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        image(&state, reader(), ("en", "x"), None).await.status(),
        StatusCode::BAD_REQUEST
    );
}

#[tokio::test]
async fn a_book_image_of_an_edition_that_is_no_book_is_404() {
    let tmp = crate::test_support::Fixture::new("book-image-comic");
    let state = illustrated(&tmp);
    assert_eq!(
        image(&state, reader(), ("raw", "0"), None).await.status(),
        StatusCode::NOT_FOUND,
        "a comic's pages are the page route's"
    );
    assert_eq!(
        image(&state, reader(), ("nope", "0"), None).await.status(),
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn a_book_image_of_a_hidden_edition_is_404() {
    let tmp = crate::test_support::Fixture::new("book-image-hidden");
    let state = illustrated(&tmp);
    // `ko` is filed under a directory of its own, the one the account is
    // granted, so the work is seen and `en`, still a book, is not.
    let shown = {
        let conn = state.library.conn();
        conn.execute("INSERT INTO root (path) VALUES ('/elsewhere')", [])
            .unwrap();
        let shown = conn.last_insert_rowid();
        conn.execute(
            "UPDATE member SET root_id = ?1 WHERE edition_id = \
             (SELECT id FROM edition WHERE key = 'ko')",
            [shown],
        )
        .unwrap();
        shown
    };
    let principal = crate::auth::Principal {
        role: crate::auth::Role::User,
        access: taiyaku_library::account::Access::roots(vec![shown]),
        ..reader()
    };
    assert_eq!(
        image(&state, principal.clone(), ("en", "0"), None)
            .await
            .status(),
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        image(&state, reader(), ("en", "0"), None).await.status(),
        StatusCode::OK,
        "the 404 is the grant's"
    );
    assert_eq!(
        get(&state, principal).await.status(),
        StatusCode::OK,
        "the work itself is seen, by `ko`"
    );
}

#[tokio::test]
async fn a_book_image_for_an_account_that_may_not_stream_is_refused() {
    let tmp = crate::test_support::Fixture::new("book-image-no-stream");
    let principal = crate::auth::Principal {
        can_stream: false,
        role: crate::auth::Role::User,
        ..reader()
    };
    assert_eq!(
        image(&illustrated(&tmp), principal, ("en", "0"), None)
            .await
            .status(),
        StatusCode::FORBIDDEN
    );
}

/// O861's answer: `archive_page` and `archive_page_at` are never asked a
/// PDF's entry by name, so neither parses a whole PDF only to refuse it. The
/// image route is their only caller outside `taiyaku-read`, and a PDF never
/// reaches its ask: one the scan read as a PDF is no book edition, and one the
/// scan read as a book that is a PDF by now fails `read` as an EPUB first. No helper starts for it either way, in
/// any build. Held as a scan holds it rather than scanned, since a scan's
/// count would start a helper of its own.
#[tokio::test]
async fn the_book_route_refuses_a_pdf_before_reading_any_entry_by_name() {
    for (format, said) in [
        ("pdf", "work `t` has no book edition `en`"),
        (
            "epub-reflow",
            "image 0 of `en` of `t` could not be read; the server's log says why",
        ),
    ] {
        let tmp = crate::test_support::Fixture::new(&format!("book-image-pdf-{format}"));
        let pdf = taiyaku_read::test_support::copy_pdf_fixture("colours.pdf", &tmp.join("v01.pdf"));
        let response = image(
            &one_file_read_as(&tmp, "v01.pdf", format),
            reader(),
            ("en", "0"),
            None,
        )
        .await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND, "read as {format}");
        assert_eq!(
            crate::test_support::body_string(response).await,
            said,
            "read as {format}"
        );
        assert_eq!(
            taiyaku_read::test_support::pdf_helpers_started(&pdf),
            0,
            "read as {format}: no helper opened the PDF"
        );
    }
}

/// A work, slug `t`, of one book edition, `en`, the EPUB `dir/{file}`, held
/// as a scan holds it.
fn one_book(dir: &std::path::Path, file: &str) -> Arc<crate::ServeState> {
    one_file_read_as(dir, file, "epub-reflow")
}

/// A work, slug `t`, of one edition, `en`, the file `dir/{file}`, held as a
/// scan holds one it read as `format`, a format token.
fn one_file_read_as(dir: &std::path::Path, file: &str, format: &str) -> Arc<crate::ServeState> {
    let path = dir.join(file);
    let sha256 = crate::test_support::sha256_of(&path);
    let encoded_path = serde_json::to_string(&path).unwrap();
    let sidecar = Sidecar::from_json(&format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "ltr" }},
          "editions": {{
            "en": {{ "label": "English", "members": [
              {{ "path": {encoded_path}, "sha256": "{sha256}", "pages": 1 }} ], "spreads": [] }}
          }},
          "hub": "en",
          "alignments": []
        }}"#
    ))
    .unwrap();
    let mut state = crate::test_support::state(dir);
    crate::test_support::held_as_scanned(&state.library, dir, &sidecar, &[(file, format)]);
    state.works = crate::Works::fixed(vec![crate::Work::new(
        "t".into(),
        dir.join("taiyaku.json"),
        sidecar,
    )]);
    Arc::new(state)
}

fn confirmed_one_block_book(dir: &std::path::Path, file: &str) -> Arc<crate::ServeState> {
    let state = one_book(dir, file);
    let digest = crate::test_support::sha256_of(&dir.join(file));
    state
        .library
        .conn()
        .execute(
            "UPDATE scan_entry SET sha256 = ?1, pages = 1 WHERE rel_path = ?2",
            rusqlite::params![digest, file],
        )
        .unwrap();
    state
}

#[cfg(unix)]
#[tokio::test]
async fn an_omitted_terminal_image_prevents_progress_evidence() {
    let mut revisions = Vec::new();
    for (name, body) in [
        ("figure.epub", r#"<p>End.</p><img src="missing.png"/>"#),
        ("inline.epub", r#"<p>End.<img src="MAP.png"/></p>"#),
    ] {
        let tmp = crate::test_support::Fixture::new("book-missing-end");
        let path = illustrated_epub(
            &tmp,
            name,
            body,
            &[("map.png", &png(2)), ("Map.png", &png(3))],
        );
        assert_eq!(taiyaku_read::member_page_names(&path).unwrap().len(), 2);
        let state = confirmed_one_block_book(&tmp, name);
        let sent = json_of(get(&state, reader()).await).await;
        let edition = &sent["editions"]["en"];
        assert_eq!(edition["blocks"][0]["text"], "End.");
        assert!(edition["blocks"][0].get("marks").is_none());
        assert!(edition.get("figures").is_none());
        assert!(edition["image_version"].is_string());
        revisions.push(edition.get("progress_revision").cloned());
    }
    assert_eq!(revisions, [None, None], "trailing figure and inline image");
}

#[cfg(unix)]
#[tokio::test]
async fn inline_image_evidence_uses_the_last_visible_text() {
    for (prefix, suffix, earlier) in [
        ("End.", "\u{2063}", false),
        ("終.", " \u{e0100}", false),
        ("終.\u{2063}", "\u{e0100}", false),
        ("終.", "終\u{2063}", true),
        ("終.", "𠮷\u{e0100}", true),
    ] {
        for (src, revision) in [("missing.png", earlier), ("map.png", true)] {
            let tmp = crate::test_support::Fixture::new("book-inline-end-tail");
            let body = format!(r#"<p>{prefix}<img src="{src}"/>{suffix}</p>"#);
            illustrated_epub(&tmp, "end.epub", &body, &[("map.png", &png(2))]);
            let state = confirmed_one_block_book(&tmp, "end.epub");
            let sent = json_of(get(&state, reader()).await).await;
            let edition = &sent["editions"]["en"];
            let block = &edition["blocks"][0];
            assert_eq!(block["text"], format!("{prefix}{suffix}"));
            if src == "map.png" {
                assert_eq!(block["marks"][0]["image"], 0);
            } else {
                assert!(block.get("marks").is_none());
            }
            assert!(edition["image_version"].is_string());
            assert_eq!(
                edition["progress_revision"].is_string(),
                revision,
                "{prefix:?} then {src} then {suffix:?}"
            );
        }
    }
}

#[cfg(unix)]
#[tokio::test]
async fn a_numbered_terminal_image_can_supply_a_revision_before_loading() {
    let tmp = crate::test_support::Fixture::new("book-numbered-end");
    let path = illustrated_epub(
        &tmp,
        "end.epub",
        r#"<p><img src="missing.png"/>End.</p><img src="broken.png"/>"#,
        &[("broken.png", b"not a PNG")],
    );
    let state = confirmed_one_block_book(&tmp, "end.epub");
    let sent = json_of(get(&state, reader()).await).await;
    let edition = &sent["editions"]["en"];
    assert!(edition["blocks"][0].get("marks").is_none());
    assert_eq!(edition["figures"][0]["image"], 0);
    assert_eq!(edition["figures"][0]["before"], 1);
    let digest = crate::test_support::sha256_of(&path);
    assert_eq!(edition["progress_revision"], format!("epub-v1:{digest}:1"));
    assert_eq!(served_bytes(&state, "0").await, b"not a PNG");
}

#[cfg(unix)]
#[test]
fn archive_verification_requires_a_strong_matching_stamp() {
    let tmp = crate::test_support::Fixture::new("book-verification");
    let path = taiyaku_read::test_support::epub(&tmp, "end.epub", &["End."]);
    let stamp = FileStamp::of_path(&path).unwrap();
    assert!(
        stamp.identifies_file(),
        "the fixture needs a modification time"
    );
    let weak = stamp.without_modification_time();
    assert!(!weak.identifies_file());
    let file = std::fs::File::open(&path).unwrap();
    assert_eq!(
        verified_archive(&file, Some(weak), |_| Ok(weak)),
        None,
        "matching weak stamps cannot verify the archive"
    );
    assert_eq!(
        verified_archive(&file, Some(weak), FileStamp::of_file),
        None,
        "a strong stamp must still match the expected stamp"
    );
    assert_eq!(
        verified_archive(&file, Some(stamp), FileStamp::of_file),
        Some((crate::test_support::sha256_of(&path), stamp))
    );
}

#[cfg_attr(unix, ignore = "requires a platform without strong file identity")]
#[tokio::test]
async fn a_book_with_weak_file_identity_still_serves_untagged_text_and_images() {
    use axum::http::header;

    let tmp = crate::test_support::Fixture::new("book-weak-identity");
    let png = png(45);
    illustrated_epub(
        &tmp,
        "end.epub",
        r#"<p>End.</p><img src="map.png"/>"#,
        &[("map.png", &png)],
    );
    let state = confirmed_one_block_book(&tmp, "end.epub");
    for tag in [None, Some("\"a-tag-from-a-verified-copy\"")] {
        let response = get_slug_if(&state, "t", reader(), tag).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert!(!response.headers().contains_key(header::ETAG));
        let book = json_of(response).await;
        let edition = &book["editions"]["en"];
        assert_eq!(edition["blocks"][0]["text"], "End.");
        assert_eq!(edition["figures"][0]["image"], 0);
        assert!(edition.get("progress_revision").is_none());
        assert!(edition.get("image_version").is_none());
    }
    let image = image(&state, reader(), ("en", "0"), None).await;
    assert_eq!(image.status(), StatusCode::OK);
    assert!(!image.headers().contains_key(header::ETAG));
    assert_eq!(
        image.headers()[header::CACHE_CONTROL],
        crate::routes::PAGE_CACHE_CONTROL
    );
    assert_eq!(
        axum::body::to_bytes(image.into_body(), 1 << 20)
            .await
            .unwrap(),
        png
    );
}

#[tokio::test]
async fn an_image_filed_in_a_folder_of_its_own_and_named_with_a_space_is_found_and_served() {
    let tmp = crate::test_support::Fixture::new("book-image-folders");
    illustrated_epub_at(
        &tmp,
        "en.epub",
        ("OEBPS/", "Text/ch1.xhtml"),
        r#"<p>Before.</p><img src="../Images/My%20Map.png" alt="Map"/><p>After.</p>"#,
        &[
            ("OEBPS/Images/0.png", &png(10)),
            ("OEBPS/Images/My Map.png", &png(200)),
        ],
    );
    let state = one_book(&tmp, "en.epub");
    assert_eq!(
        taiyaku_read::member_page_names(&tmp.join("en.epub")).unwrap(),
        ["OEBPS/Images/0.png", "OEBPS/Images/My Map.png"],
        "the fixture: the map is the archive's second image"
    );
    let book = json_of(get(&state, reader()).await).await;
    assert_eq!(
        book["editions"]["en"]["figures"],
        serde_json::json!([{"before": 1, "image": 1, "alt": "Map", "width": 1, "height": 1,
            "document": 0}]),
        "the src, resolved against its document's folder and decoded, names the entry"
    );
    let response = image(&state, reader(), ("en", "1"), None).await;
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap();
    assert_eq!(bytes.as_ref(), png(200).as_slice());
}

/// The bytes `image` serves for `index` of edition `en`, after asserting it
/// answers 200.
async fn served_bytes(state: &Arc<crate::ServeState>, index: &str) -> Vec<u8> {
    let response = image(state, reader(), ("en", index), None).await;
    assert_eq!(response.status(), StatusCode::OK, "image {index} is served");
    axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap()
        .to_vec()
}

#[tokio::test]
async fn an_image_whose_src_differs_from_its_entry_only_by_case_is_sent_and_served() {
    let tmp = crate::test_support::Fixture::new("book-image-case");
    let map = sized_png(40, 70, 200);
    illustrated_epub_at(
        &tmp,
        "en.epub",
        ("OEBPS/", "Text/ch1.xhtml"),
        concat!(
            r#"<p>Before.</p>"#,
            r#"<img src="../images/map.PNG" alt="Map"/>"#,
            r#"<p>A<img src="../IMAGES/A.PNG" alt="*"/>b</p>"#,
            r#"<img src="../Images/Map.png" alt="Map again"/>"#,
        ),
        &[
            ("OEBPS/Images/a.png", &png(10)),
            ("OEBPS/Images/Map.png", &map),
        ],
    );
    let state = one_book(&tmp, "en.epub");
    assert_eq!(
        taiyaku_read::member_page_names(&tmp.join("en.epub")).unwrap(),
        ["OEBPS/Images/a.png", "OEBPS/Images/Map.png"],
        "the fixture: the map is the archive's second image"
    );
    let book = json_of(get(&state, reader()).await).await;
    let en = &book["editions"]["en"];
    assert_eq!(
        en["figures"],
        serde_json::json!([
            {"before": 1, "image": 1, "alt": "Map", "width": 40, "height": 70, "document": 0},
            {"before": 2, "image": 1, "alt": "Map again", "width": 40, "height": 70,
             "document": 0}
        ]),
        "both spellings give the dimensions of the same served image"
    );
    assert_eq!(en["blocks"][1]["text"], "Ab");
    assert_eq!(
        en["blocks"][1]["marks"],
        serde_json::json!([
            {"kind": "image", "start": 1, "end": 1, "image": 0, "alt": "*"}
        ]),
        "an inline image's src names its entry in another case"
    );
    assert_eq!(served_bytes(&state, "1").await, map);
}

#[tokio::test]
async fn figure_sizes_are_restored_from_disk_with_the_jpeg_orientation_applied() {
    use crate::test_support::{marked_jpeg, with_exif_orientation};

    let tmp = crate::test_support::Fixture::new("book-figure-size-on-disk");
    let jpeg = with_exif_orientation(&marked_jpeg(96, 160), 6);
    let uncertain = with_exif_orientation(&jpeg, 1);
    let mut conflicting = jpeg.clone();
    // Extend the same APP1 and IFD0 with a second orientation entry.
    conflicting[4..6].copy_from_slice(&46u16.to_be_bytes());
    conflicting[20..22].copy_from_slice(&2u16.to_le_bytes());
    conflicting.splice(34..34, [0x12, 1, 3, 0, 1, 0, 0, 0, 1, 0, 0, 0]);
    let path = illustrated_epub(
        &tmp,
        "en.epub",
        concat!(
            r#"<p>Before.</p><img src="photo.jpg" alt="Rotated"/>"#,
            r#"<p>Between.</p><img src="uncertain.jpg" alt="Uncertain"/>"#,
            r#"<img src="conflicting.jpg" alt="Conflicting"/><p>After.</p>"#,
        ),
        &[
            ("photo.jpg", &jpeg),
            ("uncertain.jpg", &uncertain),
            ("conflicting.jpg", &conflicting),
        ],
    );
    let state = one_book(&tmp, "en.epub");
    let digest = crate::test_support::sha256_of(&path);
    read_in(&read_cache(), Some(&state.book_cache_dir()), &digest, &path)
        .expect("prepare the book without warming the route's memory cache");
    let reads = HeldReads::of(&digest, 0);

    let book = json_of(get(&state, reader()).await).await;
    assert_eq!(reads.reads(), 0, "a verified restore needs no fresh parse");
    assert_eq!(
        book["editions"]["en"]["figures"],
        serde_json::json!([
            {"before": 1, "image": 1, "alt": "Rotated", "width": 160, "height": 96,
             "document": 0},
            {"before": 2, "image": 2, "alt": "Uncertain", "document": 0},
            {"before": 2, "image": 0, "alt": "Conflicting", "document": 0}
        ])
    );
}

fn png_chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let length = u32::try_from(data.len()).unwrap().to_be_bytes();
    let mut chunk = [length.as_slice(), kind, data].concat();
    let crc = crc32fast::hash(&chunk[4..]);
    chunk.extend_from_slice(&crc.to_be_bytes());
    chunk
}

#[test]
fn png_figure_size_uses_checked_chunks_without_decoding_ancillary_metadata() {
    let png = sized_png(40, 70, 200);
    let with_chunk = |kind, data: &[u8]| {
        let mut bytes = png.clone();
        bytes.splice(33..33, png_chunk(kind, data));
        bytes
    };
    // A small malformed compressed-text chunk (no compression method). Its
    // contents are immaterial to the image's layout.
    let with_text = with_chunk(b"zTXt", b"Comment\0");
    assert_eq!(figure_size("image/png", &with_text), Some((40, 70)));
    // Only a real eXIf chunk warrants dropping the hint, not a string in a chunk.
    let mentions_exif = with_chunk(b"tEXt", b"Comment\0eXIf");
    assert_eq!(figure_size("image/png", &mentions_exif), Some((40, 70)));
    let with_exif = with_chunk(b"eXIf", b"II\x2a\0");
    assert_eq!(figure_size("image/png", &with_exif), None);
    let mut truncated_chunk = mentions_exif;
    truncated_chunk[33..37].copy_from_slice(&256u32.to_be_bytes());
    assert_eq!(figure_size("image/png", &truncated_chunk), None);
    let mut bad_header = png;
    bad_header[32] ^= 1;
    assert_eq!(figure_size("image/png", &bad_header), None);

    let ihdr = png_chunk(b"IHDR", &[0, 0, 0, 2, 0, 0, 0, 1, 1, 3, 0, 0, 0]);
    let palette = png_chunk(b"PLTE", &[0, 0, 0, 255, 255, 255]);
    // One unfiltered row, with palette indices 0 and 1.
    let compressed = b"\x78\x9c\x63\x70\x00\x00\x00\x42\x00\x41";
    let idat = png_chunk(b"IDAT", compressed);
    let iend = png_chunk(b"IEND", b"");
    let indexed =
        |chunks: &[&[u8]]| [b"\x89PNG\r\n\x1a\n".as_slice(), &ihdr, &chunks.concat()].concat();
    let bad_crc = |chunk: &[u8]| {
        let mut corrupt = chunk.to_vec();
        *corrupt.last_mut().unwrap() ^= 1;
        corrupt
    };
    let intact = indexed(&[&palette, &idat, &iend]);
    assert_eq!(figure_size("image/png", &intact), Some((2, 1)));
    let first_idat = png_chunk(b"IDAT", &compressed[..5]);
    let second_idat = png_chunk(b"IDAT", &compressed[5..]);
    let adjacent = indexed(&[&palette, &first_idat, &second_idat, &iend]);
    assert_eq!(figure_size("image/png", &adjacent), Some((2, 1)));
    let bad_palette = indexed(&[&bad_crc(&palette), &idat, &iend]);
    assert!(crate::cover::image_dimensions(&bad_palette).is_err());
    let unexpected_hints = [
        ("bad palette CRC", bad_palette),
        ("missing palette", indexed(&[&idat, &iend])),
        ("late palette", indexed(&[&idat, &palette, &iend])),
        (
            "duplicate palette",
            indexed(&[&palette, &palette, &idat, &iend]),
        ),
        (
            "palette too large for bit depth",
            indexed(&[&png_chunk(b"PLTE", &[0; 9]), &idat, &iend]),
        ),
        ("bad IDAT CRC", indexed(&[&palette, &bad_crc(&idat), &iend])),
        (
            "empty image data",
            indexed(&[&palette, &png_chunk(b"IDAT", b""), &iend]),
        ),
        (
            "split IDAT run",
            indexed(&[
                &palette,
                &first_idat,
                &png_chunk(b"tEXt", b"Comment\0gap"),
                &second_idat,
                &iend,
            ]),
        ),
        ("bad IEND CRC", indexed(&[&palette, &idat, &bad_crc(&iend)])),
        (
            "unknown critical chunk",
            indexed(&[&palette, &png_chunk(b"ABCD", b""), &idat, &iend]),
        ),
    ]
    .into_iter()
    .filter_map(|(label, bytes)| figure_size("image/png", &bytes).map(|_| label))
    .collect::<Vec<_>>();
    assert!(
        unexpected_hints.is_empty(),
        "hints for {unexpected_hints:?}"
    );
}

#[tokio::test]
async fn a_src_whose_case_matches_two_entries_is_left_out_and_an_exact_name_still_wins() {
    let tmp = crate::test_support::Fixture::new("book-image-case-twice");
    illustrated_epub_at(
        &tmp,
        "en.epub",
        ("OEBPS/", "Text/ch1.xhtml"),
        concat!(
            r#"<p>Before.</p>"#,
            r#"<img src="../Images/Map.png" alt="Map"/>"#,
            r#"<p>A<img src="../Images/MAP.png" alt="*"/>b</p>"#,
        ),
        &[
            ("OEBPS/Images/map.png", &png(10)),
            ("OEBPS/Images/MAP.png", &png(200)),
        ],
    );
    let state = one_book(&tmp, "en.epub");
    let book = json_of(get(&state, reader()).await).await;
    let en = &book["editions"]["en"];
    assert_eq!(
        en.get("figures"),
        None,
        "a src that folds to two entries names neither, so no figure is sent"
    );
    let marks = en["blocks"][1]["marks"]
        .as_array()
        .expect("the inline image, named exactly, is sent as a mark");
    assert_eq!(marks.len(), 1, "one mark: {marks:?}");
    assert_eq!(marks[0]["kind"], "image");
    let number = marks[0]["image"]
        .as_u64()
        .expect("the exact name numbers the image");
    // The two names tie in the archive's sort, so the number is not fixed;
    // the bytes say which entry it is.
    assert_eq!(served_bytes(&state, &number.to_string()).await, png(200));
}

#[tokio::test]
async fn a_src_whose_case_differs_from_its_entry_outside_ascii_is_left_out() {
    let tmp = crate::test_support::Fixture::new("book-image-case-outside-ascii");
    // One src in each direction, É named é and ö named Ö, so a fold of
    // either side's case outside ASCII sends a figure. Escaped, so no
    // editor's normalising can change the letters.
    let body = format!(
        concat!(
            r#"<p>Before.</p>"#,
            r#"<img src="../Images/{e_small}.png" alt="E"/>"#,
            r#"<img src="../Images/{o_capital}.png" alt="O"/>"#,
            r#"<p>A<img src="../Images/{e_capital}.png" alt="*"/>b</p>"#,
        ),
        e_small = "\u{e9}",
        e_capital = "\u{c9}",
        o_capital = "\u{d6}",
    );
    illustrated_epub_at(
        &tmp,
        "en.epub",
        ("OEBPS/", "Text/ch1.xhtml"),
        &body,
        &[
            ("OEBPS/Images/0.png", &png(10)),
            ("OEBPS/Images/\u{c9}.png", &png(200)),
            ("OEBPS/Images/\u{f6}.png", &png(100)),
        ],
    );
    let state = one_book(&tmp, "en.epub");
    assert_eq!(
        taiyaku_read::member_page_names(&tmp.join("en.epub")).unwrap(),
        [
            "OEBPS/Images/0.png",
            "OEBPS/Images/\u{c9}.png",
            "OEBPS/Images/\u{f6}.png"
        ],
        "the fixture: É is the archive's second image, and ö is listed too"
    );
    let book = json_of(get(&state, reader()).await).await;
    let en = &book["editions"]["en"];
    assert_eq!(
        en.get("figures"),
        None,
        "a src that differs from its entry only in a letter's case outside ASCII names no entry"
    );
    assert_eq!(
        en["blocks"][1]["marks"],
        serde_json::json!([
            {"kind": "image", "start": 1, "end": 1, "image": 1, "alt": "*"}
        ]),
        "the entry's own name still numbers it"
    );
    assert_eq!(served_bytes(&state, "1").await, png(200));
}

#[tokio::test]
async fn an_image_the_archive_lists_twice_is_one_name_to_a_src_in_another_case() {
    let tmp = crate::test_support::Fixture::new("book-image-case-listed-twice");
    illustrated_epub_at(
        &tmp,
        "en.epub",
        ("OEBPS/", "Text/ch1.xhtml"),
        "<p>Before.</p><img src=\"../images/\u{e9}.png\" alt=\"E\"/><p>After.</p>",
        &[
            ("OEBPS/Images/\u{e9}.png", &png(200)),
            ("OEBPS/Images/@.png", &png(10)),
        ],
    );
    // The second entry's stored name is made `é` in code page 437, a byte
    // that is no UTF-8 and that `zip` reads through that code page, so two
    // entries whose stored names differ are listed under one name.
    let path = tmp.join("en.epub");
    let mut bytes = std::fs::read(&path).expect("read epub");
    let stored = b"Images/@.png";
    let at: Vec<usize> = bytes
        .windows(stored.len())
        .enumerate()
        .filter(|(_, window)| window == stored)
        .map(|(at, _)| at)
        .collect();
    assert_eq!(
        at.len(),
        2,
        "the fixture: the name is stored in the entry's header and in the directory"
    );
    for at in at {
        bytes[at + "Images/".len()] = 0x82;
    }
    std::fs::write(&path, bytes).expect("write epub");
    assert_eq!(
        taiyaku_read::member_page_names(&path).unwrap(),
        ["OEBPS/Images/\u{e9}.png", "OEBPS/Images/\u{e9}.png"],
        "the fixture: the archive lists one name twice"
    );
    let state = one_book(&tmp, "en.epub");
    let book = json_of(get(&state, reader()).await).await;
    assert_eq!(
        book["editions"]["en"]["figures"],
        serde_json::json!([{"before": 1, "image": 0, "alt": "E", "width": 1, "height": 1,
            "document": 0}]),
        "a name the archive lists twice is one name to fold, not two alike"
    );
    assert_eq!(served_bytes(&state, "0").await, png(200));
}

/// While one is held, [`read`]'s reads of its hash are counted, and a read of
/// it waits until `wanted` callers have found it unread ([`reading`]), so
/// callers sent together miss together on every run. Dropped, it lets go.
struct HeldReads(String);

impl HeldReads {
    fn of(sha256: &str, wanted: usize) -> Self {
        HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                sha256.to_string(),
                HeldRead {
                    missed: 0,
                    wanted,
                    reads: 0,
                    failures: 0,
                    hold_failure: false,
                    evicts: false,
                },
            );
        Self(sha256.to_string())
    }

    /// Also has the first caller handed a failed read wait before it takes
    /// its slot out of the map ([`failed`]), until [`HeldReads::release`].
    fn holding_failure(self) -> Self {
        if let Some(read) = HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&self.0)
        {
            read.hold_failure = true;
        }
        self
    }

    /// Also has the hash's reads evict past [`KEPT`] while a test holds
    /// [`read`]'s cache whole, as they would outside a test ([`kept_whole`]).
    fn evicting(self) -> Self {
        if let Some(read) = HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&self.0)
        {
            read.evicts = true;
        }
        self
    }

    /// How many callers have found the hash unread.
    fn missed(&self) -> usize {
        HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&self.0)
            .map_or(0, |read| read.missed)
    }

    /// How many reads of the hash have begun.
    fn reads(&self) -> usize {
        HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&self.0)
            .map_or(0, |read| read.reads)
    }

    /// How many callers have been handed a failed read of the hash.
    fn failures(&self) -> usize {
        HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&self.0)
            .map_or(0, |read| read.failures)
    }

    /// Lets a read, or a caller handed a failed read, held waiting go on.
    fn release(&self) {
        let (held, changed) = &HELD_READS;
        if let Some(read) = held
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&self.0)
        {
            read.wanted = 0;
            read.hold_failure = false;
        }
        changed.notify_all();
    }
}

impl Drop for HeldReads {
    fn drop(&mut self) {
        let (held, changed) = &HELD_READS;
        held.lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.0);
        changed.notify_all();
    }
}

/// [`read`] of `path`, keyed `sha256`, from `n` threads at once, its
/// books kept in `books`.
fn read_together(
    books: &std::path::Path,
    sha256: &str,
    path: &std::path::Path,
    n: usize,
) -> Vec<Result<Arc<ReadBook>, String>> {
    std::thread::scope(|scope| {
        let threads: Vec<_> = (0..n)
            .map(|_| scope.spawn(|| read(books, sha256, path)))
            .collect();
        threads
            .into_iter()
            .map(|thread| thread.join().expect("a read does not panic"))
            .collect()
    })
}

#[test]
fn requests_for_one_book_that_miss_together_read_it_once() {
    let _whole = KeptWhole::hold();
    let tmp = crate::test_support::Fixture::new("book-read-together");
    let path = taiyaku_read::test_support::epub(&tmp, "en.epub", &["Read by four at once."]);
    let sha256 = crate::test_support::sha256_of(&path);
    let held = HeldReads::of(&sha256, 4);

    let results = read_together(&tmp.join("books"), &sha256, &path, 4);

    let first = results[0].as_ref().expect("the book reads");
    assert_eq!(first.book.blocks[0].text, "Read by four at once.");
    for (n, each) in results.iter().enumerate() {
        let each = each.as_ref().expect("the book reads");
        assert!(
            Arc::ptr_eq(each, first),
            "request {n} is handed the one read"
        );
    }
    assert_eq!(
        held.reads(),
        1,
        "four requests that missed together read once"
    );
}

#[test]
fn a_read_that_fails_hands_its_error_to_the_requests_waiting_and_the_next_request_reads_again() {
    let _whole = KeptWhole::hold();
    let tmp = crate::test_support::Fixture::new("book-read-fails-together");
    let path = tmp.join("en.epub");
    std::fs::write(&path, b"no zip: the book read by four at once that fails").unwrap();
    let sha256 = crate::test_support::sha256_of(&path);
    let held = HeldReads::of(&sha256, 4);

    let results = read_together(&tmp.join("books"), &sha256, &path, 4);

    let Err(first) = &results[0] else {
        panic!("a file that is no zip does not read");
    };
    for (n, each) in results.iter().enumerate() {
        assert_eq!(
            each.as_ref().err(),
            Some(first),
            "request {n} is handed the one read's error"
        );
    }
    assert_eq!(
        held.reads(),
        1,
        "four requests that missed together read once"
    );

    // The scan's hash is kept, as after a file repaired under it.
    let _ = taiyaku_read::test_support::epub(&tmp, "en.epub", &["Read again after it failed."]);
    let again = read(&tmp.join("books"), &sha256, &path)
        .expect("a failed read is not kept, so the file reads again");
    assert_eq!(again.book.blocks[0].text, "Read again after it failed.");
    assert_eq!(held.reads(), 2, "the next request read the file again");
}

#[test]
fn a_request_late_to_take_out_its_failed_read_leaves_a_newer_read_in_the_cache() {
    let _whole = KeptWhole::hold();
    let tmp = crate::test_support::Fixture::new("book-read-fails-late");
    let path = tmp.join("en.epub");
    std::fs::write(&path, b"no zip: a failed read taken out late").unwrap();
    let sha256 = crate::test_support::sha256_of(&path);
    std::thread::scope(|scope| {
        // Dropped before the scope joins its threads, a failure included, so
        // the late request is let go and the run does not wait on it.
        let held = HeldReads::of(&sha256, 1).holding_failure();
        let late = scope.spawn(|| read(&tmp.join("books"), &sha256, &path));
        let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while held.failures() < 1 {
            assert!(
                std::time::Instant::now() < until,
                "the late request was never handed the failed read"
            );
            std::thread::sleep(std::time::Duration::from_millis(5));
        }

        // The late request is held with its failed slot still in the map, so
        // this one is handed the same error and takes that slot out.
        assert!(
            read(&tmp.join("books"), &sha256, &path).is_err(),
            "the file does not read"
        );
        assert_eq!(
            held.reads(),
            1,
            "this request is handed the held slot's error"
        );
        let _ = taiyaku_read::test_support::epub(&tmp, "en.epub", &["Read into a newer slot."]);
        let newer = read(&tmp.join("books"), &sha256, &path)
            .expect("the next request reads the file again");
        held.release();
        assert!(
            late.join().expect("a read does not panic").is_err(),
            "the late request is handed the failed read"
        );

        let again = read(&tmp.join("books"), &sha256, &path).expect("the newer read is kept");
        assert!(
            Arc::ptr_eq(&again, &newer),
            "the late request took out its own slot only, not the newer one"
        );
        assert_eq!(held.reads(), 2, "the file was read once more, not twice");
    });
}

/// A cache for [`read_in`] of a test's own, which no other test's reads fill
/// or evict from.
fn read_cache() -> Mutex<ReadCache> {
    Mutex::new(ReadCache::new(KEPT))
}

#[test]
fn a_failed_book_read_is_retried_with_the_same_stamp() {
    let tmp = crate::test_support::Fixture::new("book-read-retry");
    let path = tmp.join("broken.epub");
    std::fs::write(&path, b"not a ZIP: book retry fixture").unwrap();
    let stamp = FileStamp::of_path(&path).unwrap();
    let digest = crate::test_support::sha256_of(&path);
    let reads = HeldReads::of(&digest, 0);
    let cache = read_cache();
    assert!(read_in(&cache, None, &digest, &path).is_err());
    assert_eq!(reads.reads(), 1);
    assert_eq!(FileStamp::of_path(&path).unwrap(), stamp);
    assert!(read_in(&cache, None, &digest, &path).is_err());
    assert_eq!(reads.reads(), 2, "a failed read cannot keep its cache slot");
}

#[cfg(unix)]
#[test]
fn a_book_whose_stamp_changes_during_read_is_not_cached() {
    let tmp = crate::test_support::Fixture::new("book-stamp-during-read");
    let text = "Readable after its timestamp changes.";
    let path = taiyaku_read::test_support::epub(&tmp, "changing.epub", &[text]);
    let digest = crate::test_support::sha256_of(&path);
    let stamp = FileStamp::of_path(&path).expect("the original stamp");
    assert!(stamp.identifies_file(), "the file can be verified");
    let file = std::fs::File::open(&path).expect("the file opens");
    let modified = file.metadata().unwrap().modified().unwrap();
    let cache = read_cache();

    let book = std::thread::scope(|scope| {
        // Hold the reader between verification and parsing. Dropping the hold
        // on failure lets the reader finish before the scope joins it.
        let held = HeldReads::of(&digest, 2);
        let reader = scope.spawn(|| read_in(&cache, None, &digest, &path));
        wait_until(|| held.reads() == 1, "the reader never reached the parse");
        file.set_modified(modified + std::time::Duration::from_secs(3))
            .expect("the modification time changes");
        assert_ne!(FileStamp::of_path(&path).unwrap(), stamp);
        held.release();
        reader
            .join()
            .expect("the reader does not panic")
            .expect("the changed file still reads")
    });

    assert_eq!(book.book.blocks[0].text, text);
    assert!(book.archive.is_none(), "the read lost verification");
    let key = (digest, path, Some(stamp));
    assert!(
        cache.lock().unwrap().get(&key).is_none(),
        "a read that lost verification cannot keep the old cache slot"
    );
}

/// A cache for [`aligned_in`] of a test's own.
fn align_cache() -> Mutex<Aligned> {
    Mutex::new(Aligned::new(KEPT))
}

#[test]
fn a_read_that_fails_with_the_cache_full_evicts_nothing_and_a_book_read_then_evicts_the_oldest() {
    // A cache of the test's own, so its reads evict no other test's books,
    // each hash let evict as outside a test.
    let tmp = crate::test_support::Fixture::new("book-read-fails-full");
    let cache = read_cache();
    let book = |name: &str| {
        let path = taiyaku_read::test_support::epub(
            &tmp,
            &format!("{name}.epub"),
            &[&format!("Book {name} of the full cache.")],
        );
        let sha256 = crate::test_support::sha256_of(&path);
        let reads = HeldReads::of(&sha256, 0).evicting();
        (sha256, path, reads)
    };
    let full: Vec<_> = (0..KEPT).map(|n| book(&n.to_string())).collect();
    for (sha256, path, _) in &full {
        read_in(&cache, None, sha256, path).expect("each book reads");
    }

    let broken = tmp.join("broken.epub");
    std::fs::write(&broken, b"no zip: a read that fails with the cache full").unwrap();
    let broken_sha = crate::test_support::sha256_of(&broken);
    let _broken_reads = HeldReads::of(&broken_sha, 0).evicting();
    assert!(
        read_in(&cache, None, &broken_sha, &broken).is_err(),
        "the file does not read"
    );
    // Oldest first, so the books are used again in the order they were read.
    for (n, (sha256, path, reads)) in full.iter().enumerate() {
        read_in(&cache, None, sha256, path).expect("the book reads");
        assert_eq!(
            reads.reads(),
            1,
            "a read that fails with the cache full evicts nothing: book {n}"
        );
    }

    let (next_sha, next, next_reads) = book("next");
    read_in(&cache, None, &next_sha, &next).expect("the book reads");
    read_in(&cache, None, &next_sha, &next).expect("the book reads");
    assert_eq!(
        next_reads.reads(),
        1,
        "a book read into the full cache is kept"
    );
    for (n, (sha256, path, reads)) in full.iter().enumerate().skip(1).rev() {
        read_in(&cache, None, sha256, path).expect("the book reads");
        assert_eq!(reads.reads(), 1, "book {n} is still kept");
    }
    let (sha256, path, reads) = &full[0];
    read_in(&cache, None, sha256, path).expect("the book reads");
    assert_eq!(
        reads.reads(),
        2,
        "a book read into the full cache evicts the least recently used"
    );
}

/// Reads [`KEPT`] books into `cache` through [`read_in`], calling
/// `after_first` once the first is read, the last let evict as outside a test
/// ([`HeldReads::evicting`]), then the first again, and gives how many times
/// the first was read. `label` is in each book's text, so two tests' books
/// never share a hash, which [`HeldReads`] holds them by.
fn first_of_kept_books_reads(
    dir: &std::path::Path,
    cache: &Mutex<ReadCache>,
    label: &str,
    after_first: impl FnOnce(),
) -> usize {
    let book = |n: usize| {
        let path = taiyaku_read::test_support::epub(
            dir,
            &format!("{n}.epub"),
            &[&format!("Book {n} of {KEPT}, {label}.")],
        );
        (crate::test_support::sha256_of(&path), path)
    };
    let (first_sha, first) = book(1);
    let first_reads = HeldReads::of(&first_sha, 1);
    read_in(cache, None, &first_sha, &first).expect("the book reads");
    after_first();
    for n in 2..KEPT {
        let (sha256, path) = book(n);
        read_in(cache, None, &sha256, &path).expect("each book reads");
    }
    let (last_sha, last) = book(KEPT);
    let _last_reads = HeldReads::of(&last_sha, 1).evicting();
    read_in(cache, None, &last_sha, &last).expect("the book reads");
    read_in(cache, None, &first_sha, &first).expect("the book reads");
    first_reads.reads()
}

#[test]
fn a_cache_holding_kept_books_evicts_none_of_them() {
    let tmp = crate::test_support::Fixture::new("book-read-kept");
    let cache = read_cache();
    assert_eq!(
        first_of_kept_books_reads(&tmp, &cache, "all kept", || {}),
        1,
        "a cache of KEPT books evicts none of them"
    );
}

#[test]
fn a_failed_read_still_in_the_cache_is_not_counted_among_its_books() {
    let tmp = crate::test_support::Fixture::new("book-read-kept-beside-a-failure");
    let cache = read_cache();
    let broken = tmp.join("broken.epub");
    std::fs::write(&broken, b"no zip: a failed read beside KEPT books").unwrap();
    let broken_sha = crate::test_support::sha256_of(&broken);
    std::thread::scope(|scope| {
        // Dropped before the scope joins its threads, a failure included, so
        // the held request is let go and the run does not wait on it.
        let held = HeldReads::of(&broken_sha, 1).holding_failure();
        let mut failing = None;
        // The failed read's slot stays in the cache while its request is
        // held, so the books are read in beside it, and it is newer than the
        // first: counted, it would take that book's place.
        let first_reads = first_of_kept_books_reads(&tmp, &cache, "beside a failure", || {
            failing = Some(scope.spawn(|| read_in(&cache, None, &broken_sha, &broken)));
            wait_until(
                || held.failures() >= 1,
                "the failed read was never handed to its request",
            );
        });
        assert_eq!(
            first_reads, 1,
            "a failed read still in the cache is not counted among its books"
        );
        held.release();
        assert!(
            failing
                .expect("the failing read was sent")
                .join()
                .expect("a read does not panic")
                .is_err(),
            "the file does not read"
        );
    });
}

#[test]
fn a_read_still_running_stays_in_the_cache_while_others_are_evicted() {
    let tmp = crate::test_support::Fixture::new("book-read-running");
    let cache = read_cache();
    let running =
        taiyaku_read::test_support::epub(&tmp, "running.epub", &["Read while others pass."]);
    let running_sha = crate::test_support::sha256_of(&running);
    let passing: Vec<_> = (0..=KEPT)
        .map(|n| {
            let path = taiyaku_read::test_support::epub(
                &tmp,
                &format!("{n}.epub"),
                &[&format!("Book {n}, passing a read still running.")],
            );
            let sha256 = crate::test_support::sha256_of(&path);
            let reads = HeldReads::of(&sha256, 0).evicting();
            (sha256, path, reads)
        })
        .collect();
    let read_running = || read_in(&cache, None, &running_sha, &running);
    std::thread::scope(|scope| {
        // Held until released: three callers are wanted, and two come.
        let held = HeldReads::of(&running_sha, 3);
        let first = scope.spawn(read_running);
        wait_until(|| held.reads() == 1, "the first read never began");

        // Enough other books to cross `KEPT` while the first, the oldest
        // entry, is read.
        for (sha256, path, _) in &passing {
            read_in(&cache, None, sha256, path).expect("each book reads");
        }
        let second = scope.spawn(read_running);
        wait_until(|| held.missed() == 2, "the second request never missed");
        held.release();
        let first = first.join().expect("a read does not panic");
        let second = second.join().expect("a read does not panic");

        assert_eq!(
            held.reads(),
            1,
            "a request after others were evicted waits on the read still running"
        );
        assert!(
            Arc::ptr_eq(
                &first.expect("the book reads"),
                &second.expect("the book reads")
            ),
            "each is handed the one read"
        );
    });
}

#[test]
fn a_copy_still_there_is_read_from_its_own_path_while_a_copy_gone_fails() {
    let _whole = KeptWhole::hold();
    let tmp = crate::test_support::Fixture::new("book-read-copies");
    let there = taiyaku_read::test_support::epub(&tmp, "b.epub", &["The copy still there."]);
    let gone = tmp.join("a.epub");
    let sha256 = crate::test_support::sha256_of(&there);
    std::thread::scope(|scope| {
        let held = HeldReads::of(&sha256, 2);
        let reading_gone = scope.spawn(|| read(&tmp.join("books"), &sha256, &gone));
        let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while held.reads() < 1 {
            assert!(
                std::time::Instant::now() < until,
                "the read of the gone copy never began"
            );
            std::thread::sleep(std::time::Duration::from_millis(5));
        }

        // Sent while the gone copy's read is held, so it would wait on that
        // read if the two copies shared a slot.
        let there_read =
            read(&tmp.join("books"), &sha256, &there).expect("the copy still there reads");
        assert_eq!(there_read.book.blocks[0].text, "The copy still there.");
        assert!(
            reading_gone.join().expect("a read does not panic").is_err(),
            "the gone copy does not read"
        );
        assert_eq!(held.reads(), 2, "each copy read its own file");
    });
}

#[test]
fn one_books_read_does_not_hold_up_anothers() {
    let _whole = KeptWhole::hold();
    let tmp = crate::test_support::Fixture::new("book-read-apart");
    let a = taiyaku_read::test_support::epub(&tmp, "a.epub", &["Held while it reads."]);
    let b = taiyaku_read::test_support::epub(&tmp, "b.epub", &["Read beside the held one."]);
    let (a_sha, b_sha) = (
        crate::test_support::sha256_of(&a),
        crate::test_support::sha256_of(&b),
    );
    let books = tmp.join("books");
    let books = books.as_path();
    std::thread::scope(|scope| {
        // Dropped before the scope joins its threads, a failure included, so
        // the held read is let go and the run does not wait on it.
        let held = HeldReads::of(&a_sha, 2);
        let reading_a = scope.spawn(|| read(books, &a_sha, &a));
        let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while held.reads() < 1 {
            assert!(
                std::time::Instant::now() < until,
                "the read of A never began"
            );
            std::thread::sleep(std::time::Duration::from_millis(5));
        }

        let (sent, got) = std::sync::mpsc::channel();
        // A send after the test gave up on B goes nowhere, and is no failure
        // of its own.
        scope.spawn(move || {
            let _ = sent.send(read(books, &b_sha, &b));
        });
        let read_b = got
            .recv_timeout(std::time::Duration::from_secs(5))
            .expect("B is read while A's read is held");
        assert_eq!(
            read_b.expect("B reads").book.blocks[0].text,
            "Read beside the held one."
        );

        held.release();
        assert!(reading_a.join().expect("A's read does not panic").is_ok());
    });
}

/// While one is held, [`aligned`]'s alignments of pairs whose first file is
/// its hash are counted, and one waits until `wanted` callers have found it
/// unaligned ([`aligning`]); a `wanted` its callers never reach holds it
/// until [`HeldAlignments::release`], or 10 s at most. Dropped, it lets go.
struct HeldAlignments(String);

impl HeldAlignments {
    fn of(a_sha: &str, wanted: usize) -> Self {
        HELD_ALIGNMENTS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                a_sha.to_string(),
                HeldAlignment {
                    missed: 0,
                    wanted,
                    alignments: 0,
                    panics: 0,
                },
            );
        Self(a_sha.to_string())
    }

    fn counted(&self, count: impl Fn(&HeldAlignment) -> usize) -> usize {
        HELD_ALIGNMENTS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&self.0)
            .map_or(0, count)
    }

    /// How many callers have found a pair unaligned.
    fn missed(&self) -> usize {
        self.counted(|held| held.missed)
    }

    /// How many alignments have begun.
    fn alignments(&self) -> usize {
        self.counted(|held| held.alignments)
    }

    /// Has the next alignment panic once it is let go.
    fn panic_once(&self) {
        if let Some(alignment) = HELD_ALIGNMENTS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&self.0)
        {
            alignment.panics = 1;
        }
    }

    /// Lets an alignment held waiting go on.
    fn release(&self) {
        let (held, changed) = &HELD_ALIGNMENTS;
        if let Some(alignment) = held
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&self.0)
        {
            alignment.wanted = 0;
        }
        changed.notify_all();
    }
}

impl Drop for HeldAlignments {
    fn drop(&mut self) {
        let (held, changed) = &HELD_ALIGNMENTS;
        held.lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.0);
        changed.notify_all();
    }
}

/// A book's blocks, one paragraph for each of `texts`.
fn blocks(texts: &[&str]) -> Vec<taiyaku_read::Block> {
    texts
        .iter()
        .enumerate()
        .map(|(ordinal, text)| taiyaku_read::Block {
            id: taiyaku_read::BlockId {
                document: "text.xhtml".into(),
                ordinal,
            },
            kind: taiyaku_read::BlockKind::Paragraph,
            text: (*text).to_string(),
            line: None,
            marks: Vec::new(),
        })
        .collect()
}

/// Waits, at most 10 s, until `done` holds, else fails saying `never`.
fn wait_until(done: impl Fn() -> bool, never: &str) {
    let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !done() {
        assert!(std::time::Instant::now() < until, "{never}");
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

#[test]
fn requests_for_one_alignment_that_miss_together_align_it_once() {
    let cache = align_cache();
    let (en, fr) = (blocks(&["One.", "Two."]), blocks(&["Un.", "Deux."]));
    let align = || {
        aligned_in(
            &cache,
            None,
            ("together-en", &en),
            ("together-fr", &fr),
            &[],
        )
    };
    let (held, first, second) = std::thread::scope(|scope| {
        // Taken inside the scope, so a failure lets the held alignment go
        // before the scope joins its threads.
        // Held until released: three callers are wanted, and two come.
        let held = HeldAlignments::of("together-en", 3);
        let first = scope.spawn(align);
        wait_until(|| held.alignments() == 1, "the first alignment never began");
        let second = scope.spawn(align);
        // Let go only once the second request has missed, so a request that
        // looks at the slot again after its miss still finds it empty.
        wait_until(|| held.missed() == 2, "the second request never missed");
        held.release();
        (
            held,
            first.join().expect("an alignment does not panic"),
            second.join().expect("an alignment does not panic"),
        )
    });

    assert_eq!(held.missed(), 2, "both requests missed");
    assert_eq!(
        held.alignments(),
        1,
        "two requests that missed together align once"
    );
    assert!(
        Arc::ptr_eq(&first, &second),
        "each is handed the one alignment"
    );
    assert_eq!(first.blocks.len(), 2, "{:?}", first.blocks);
    assert!(
        Arc::ptr_eq(&align(), &first),
        "a later request is handed it too"
    );
    assert_eq!(
        (held.missed(), held.alignments()),
        (2, 1),
        "a later request finds it aligned"
    );
}

#[test]
fn one_pairs_alignment_does_not_hold_up_anothers() {
    let cache = align_cache();
    let (en, fr) = (blocks(&["Held while it aligns."]), blocks(&["Tenu."]));
    let (de, it) = (blocks(&["Aligned beside it."]), blocks(&["Accanto."]));
    std::thread::scope(|scope| {
        // Dropped before the scope joins its threads, a failure included, so
        // the held alignment is let go and the run does not wait on it.
        let held = HeldAlignments::of("apart-en", 2);
        let first =
            scope.spawn(|| aligned_in(&cache, None, ("apart-en", &en), ("apart-fr", &fr), &[]));
        wait_until(|| held.alignments() == 1, "the first alignment never began");

        let (sent, got) = std::sync::mpsc::channel();
        let (cache, de, it) = (&cache, &de, &it);
        // A send after the test gave up goes nowhere, and is no failure of
        // its own.
        scope.spawn(move || {
            let _ = sent.send(aligned_in(
                cache,
                None,
                ("apart-de", de),
                ("apart-it", it),
                &[],
            ));
        });
        let other = got
            .recv_timeout(std::time::Duration::from_secs(5))
            .expect("another pair is aligned while the first is held");
        assert_eq!(other.blocks.len(), 1, "{:?}", other.blocks);

        held.release();
        first.join().expect("an alignment does not panic");
        assert_eq!(held.alignments(), 1);
    });
}

#[test]
fn an_alignment_still_running_stays_in_the_cache_while_others_are_evicted() {
    let cache = align_cache();
    let (en, fr) = (
        blocks(&["Aligned while others pass."]),
        blocks(&["Aligné."]),
    );
    let align = || aligned_in(&cache, None, ("running-en", &en), ("running-fr", &fr), &[]);
    std::thread::scope(|scope| {
        // Held until released: three callers are wanted, and two come.
        let held = HeldAlignments::of("running-en", 3);
        let first = scope.spawn(align);
        wait_until(|| held.alignments() == 1, "the first alignment never began");

        // Enough other pairs to cross `KEPT` while the first, the oldest
        // entry, is running.
        for n in 0..=KEPT {
            aligned_in(
                &cache,
                None,
                (&format!("passing-{n}"), &en),
                ("running-fr", &fr),
                &[],
            );
        }
        let (kept, running, oldest_finished) = {
            let mut cached = cache.lock().unwrap();
            let key = |a: &str| (a.to_string(), "running-fr".to_string(), Vec::new());
            (
                cached.len(),
                cached
                    .get(&key("running-en"))
                    .is_some_and(|kept| kept.get().is_none()),
                cached.get(&key("passing-0")).is_some(),
            )
        };

        let second = scope.spawn(align);
        wait_until(|| held.missed() == 2, "the second request never missed");
        held.release();
        let first = first.join().expect("an alignment does not panic");
        let second = second.join().expect("an alignment does not panic");

        assert_eq!(
            held.alignments(),
            1,
            "a request after others were evicted waits on the alignment still running"
        );
        assert!(
            Arc::ptr_eq(&first, &second),
            "each is handed the one alignment"
        );
        assert!(running, "the alignment still running is in the cache");
        assert!(
            !oldest_finished,
            "past KEPT, the least recently used finished alignment goes"
        );
        assert_eq!(
            kept,
            KEPT + 1,
            "KEPT finished alignments stay, and the one still running beside them"
        );
    });
}

#[test]
fn an_empty_slot_a_panicked_alignment_leaves_is_evicted_past_kept() {
    let cache = align_cache();
    let (en, fr) = (blocks(&["Panics while it aligns."]), blocks(&["Panique."]));
    let key = ("orphan-en".to_string(), "orphan-fr".to_string(), Vec::new());
    let held = HeldAlignments::of("orphan-en", 0);
    held.panic_once();
    let panicked = std::thread::scope(|scope| {
        scope
            .spawn(|| aligned_in(&cache, None, ("orphan-en", &en), ("orphan-fr", &fr), &[]))
            .join()
    });
    assert!(panicked.is_err(), "the alignment panics");
    assert!(
        cache
            .lock()
            .unwrap()
            .get(&key)
            .is_some_and(|kept| kept.get().is_none() && Arc::strong_count(kept) == 1),
        "the panic leaves an empty slot no request holds"
    );

    // Enough other pairs to cross `KEPT`.
    for n in 0..=KEPT {
        aligned_in(
            &cache,
            None,
            (&format!("orphan-passing-{n}"), &en),
            ("orphan-fr", &fr),
            &[],
        );
    }
    assert!(
        cache.lock().unwrap().get(&key).is_none(),
        "an empty slot no request holds is evicted, as the oldest"
    );
}

#[test]
fn an_alignment_is_kept_apart_by_its_second_file() {
    let cache = align_cache();
    let en = blocks(&["One.", "Two.", "Three."]);
    let fr = blocks(&["Un et deux.", "Trois."]);
    let de = blocks(&["Eins.", "Zwei.", "Drei."]);
    let (en, fr, de) = (
        ("partner-en", en.as_slice()),
        ("partner-fr", fr.as_slice()),
        ("partner-de", de.as_slice()),
    );
    let held = HeldAlignments::of("partner-en", 0);

    let to_fr = aligned_in(&cache, None, en, fr, &[]);
    let to_de = aligned_in(&cache, None, en, de, &[]);
    assert_eq!(
        held.alignments(),
        2,
        "the first file with another second file is aligned on its own"
    );
    let ends = |found: &Found| found.blocks.last().map(|l| (l.a.end, l.b.end));
    assert_eq!(ends(&to_fr), Some((3, 2)), "{:?}", to_fr.blocks);
    assert_eq!(ends(&to_de), Some((3, 3)), "{:?}", to_de.blocks);

    assert!(Arc::ptr_eq(&aligned_in(&cache, None, en, fr, &[]), &to_fr));
    assert!(Arc::ptr_eq(&aligned_in(&cache, None, en, de, &[]), &to_de));
    assert_eq!(held.alignments(), 2, "each key is aligned once");
}

#[test]
fn an_alignment_is_kept_apart_by_its_pins_and_by_which_file_comes_first() {
    let cache = align_cache();
    let en = blocks(&["One.", "Two.", "Three."]);
    let fr = blocks(&["Un et deux.", "Trois."]);
    let (en, fr) = (("keys-en", en.as_slice()), ("keys-fr", fr.as_slice()));
    let (en_held, fr_held) = (
        HeldAlignments::of("keys-en", 0),
        HeldAlignments::of("keys-fr", 0),
    );

    let plain = aligned_in(&cache, None, en, fr, &[]);
    let pinned = aligned_in(&cache, None, en, fr, &[(1, 1)]);
    let reversed = aligned_in(&cache, None, fr, en, &[]);
    assert_eq!(en_held.alignments(), 2, "other pins align the pair again");
    assert_eq!(
        fr_held.alignments(),
        1,
        "the pair the other way round is aligned on its own"
    );
    let ends = |found: &Found| found.blocks.last().map(|l| (l.a.end, l.b.end));
    assert_eq!(ends(&plain), Some((3, 2)), "{:?}", plain.blocks);
    assert_eq!(ends(&reversed), Some((2, 3)), "{:?}", reversed.blocks);
    assert!(
        pinned
            .blocks
            .iter()
            .any(|l| l.a.start == 1 && l.b.start == 1),
        "{:?}",
        pinned.blocks
    );

    assert!(Arc::ptr_eq(&aligned_in(&cache, None, en, fr, &[]), &plain));
    assert!(Arc::ptr_eq(
        &aligned_in(&cache, None, en, fr, &[(1, 1)]),
        &pinned
    ));
    assert!(Arc::ptr_eq(
        &aligned_in(&cache, None, fr, en, &[]),
        &reversed
    ));
    assert_eq!(
        (en_held.alignments(), fr_held.alignments()),
        (2, 1),
        "each key is aligned once"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn two_book_requests_that_miss_an_alignment_together_align_it_once() {
    let tmp = crate::test_support::Fixture::new("book-aligned-together");
    let state = shelf(
        &tmp,
        &[
            ("en", &["Aligned once for two requests."]),
            ("fr", &["Aligné une fois pour deux requêtes."]),
        ],
    );
    // Held until released: three callers are wanted, and two come.
    let held = HeldAlignments::of(&crate::test_support::sha256_of(&tmp.join("en.epub")), 3);

    // Well inside the hold's 10 s, so requests that could not miss together
    // fail here rather than align once after it.
    let (one, two, ()) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(get(&state, reader()), get(&state, reader()), async {
            // Let go only once both requests have missed, so a request that
            // looks at the slot again after its miss still finds it empty.
            while held.missed() < 2 {
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            }
            held.release();
        })
    })
    .await
    .expect("the two requests miss the alignment together");
    let (one, two) = (json_of(one).await, json_of(two).await);

    assert_eq!(one["alignments"][0]["to"], "fr");
    assert_eq!(one["alignments"], two["alignments"]);
    assert_eq!(held.missed(), 2, "both requests missed");
    assert_eq!(
        held.alignments(),
        1,
        "two requests that missed together align once"
    );
}

/// A book image's `?v=` is its edition's `cover::book_image_version`: an
/// address that carries it is kept for good, `200` and `304` alike, and one
/// carrying any other version, another edition's included, is revalidated.
#[cfg(unix)]
#[tokio::test]
async fn book_image_v_param_upgrades_to_immutable_and_falls_back_on_mismatch() {
    use axum::http::{Request, header};
    use tower::ServiceExt;

    let tmp = crate::test_support::Fixture::new("book-image-v");
    let app = crate::routes::build_router(illustrated(&tmp));
    let en =
        crate::cover::book_image_version(&crate::test_support::sha256_of(&tmp.join("en.epub")));
    let ko =
        crate::cover::book_image_version(&crate::test_support::sha256_of(&tmp.join("ko.epub")));
    let ask = |version: Option<&str>, if_none_match: Option<&str>| {
        let mut uri = "/api/works/t/en/book/images/0".to_string();
        if let Some(version) = version {
            uri.push_str("?v=");
            uri.push_str(version);
        }
        let mut request = Request::get(uri).header(
            header::AUTHORIZATION,
            crate::test_support::fixture_authorization(),
        );
        if let Some(tag) = if_none_match {
            request = request.header(header::IF_NONE_MATCH, tag);
        }
        let request = request.body(axum::body::Body::empty()).unwrap();
        let app = app.clone();
        async move { app.oneshot(request).await.unwrap() }
    };

    let matching = ask(Some(&en), None).await;
    assert_eq!(matching.status(), StatusCode::OK);
    assert_eq!(
        header_of(&matching, header::CACHE_CONTROL).as_deref(),
        Some(crate::routes::COVER_CACHE_CONTROL)
    );
    let tag = header_of(&matching, header::ETAG).expect("the image's tag");
    let revalidated = ask(Some(&en), Some(&tag)).await;
    assert_eq!(revalidated.status(), StatusCode::NOT_MODIFIED);
    assert_eq!(
        header_of(&revalidated, header::CACHE_CONTROL).as_deref(),
        Some(crate::routes::COVER_CACHE_CONTROL)
    );

    let mismatched = ask(Some(&ko), None).await;
    assert_eq!(mismatched.status(), StatusCode::NOT_FOUND);
    assert_eq!(
        header_of(&mismatched, header::CACHE_CONTROL).as_deref(),
        Some(crate::routes::PAGE_CACHE_CONTROL)
    );
    let legacy = en.replace(&format!("-b{BOOK_CACHE_VERSION}"), "-b1");
    for version in [Some("stale"), Some(legacy.as_str()), None] {
        let response = ask(version, None).await;
        assert_eq!(response.status(), StatusCode::OK, "{version:?}");
        assert_eq!(
            header_of(&response, header::CACHE_CONTROL).as_deref(),
            Some(crate::routes::PAGE_CACHE_CONTROL),
            "{version:?}"
        );
    }
}

#[cfg(unix)]
#[tokio::test]
async fn an_old_versioned_image_cannot_read_replacement_bytes_or_return_304() {
    let tmp = crate::test_support::Fixture::new("book-old-version-race");
    let state = illustrated(&tmp);
    let path = tmp.join("en.epub");
    let digest = crate::test_support::sha256_of(&path);
    let version = crate::cover::book_image_version(&digest);
    let tag = format!("\"{version}-p0\"");
    let held = HeldReads::of(&digest, 2);
    let request = |if_none_match: Option<String>| {
        let state = Arc::clone(&state);
        let version = version.clone();
        async move {
            let mut headers = axum::http::HeaderMap::new();
            if let Some(tag) = if_none_match {
                headers.insert(axum::http::header::IF_NONE_MATCH, tag.parse().unwrap());
            }
            let mut extensions = axum::http::Extensions::new();
            extensions.insert(reader());
            get_book_image(
                State(state),
                AxPath(("t".into(), "en".into(), "0".into())),
                axum::extract::Query(BookImageQuery { v: Some(version) }),
                headers,
                extensions,
            )
            .await
        }
    };
    let pending = tokio::spawn(request(None));
    let _tmp = tokio::task::spawn_blocking(move || {
        wait_until(
            || held.reads() == 1,
            "the versioned image did not begin reading",
        );
        let replacement = illustrated_epub(&tmp, "next.epub", ILLUSTRATED, &[("g.png", &png(99))]);
        std::fs::rename(replacement, path).unwrap();
        held.release();
        tmp
    })
    .await
    .unwrap();
    assert!(!pending.await.unwrap().status().is_success());
    let conditional = request(Some(tag)).await;
    assert!(!conditional.status().is_success());
    assert_ne!(conditional.status(), StatusCode::NOT_MODIFIED);
}

/// [`get`], sending `if_none_match` as `If-None-Match` where given.
#[cfg(unix)]
async fn get_if(
    state: &Arc<crate::ServeState>,
    principal: crate::auth::Principal,
    if_none_match: Option<&str>,
) -> Response {
    get_slug_if(state, "t", principal, if_none_match).await
}

async fn get_slug_if(
    state: &Arc<crate::ServeState>,
    slug: &str,
    principal: crate::auth::Principal,
    if_none_match: Option<&str>,
) -> Response {
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(principal);
    let mut headers = axum::http::HeaderMap::new();
    if let Some(tag) = if_none_match {
        headers.insert(
            axum::http::header::IF_NONE_MATCH,
            axum::http::HeaderValue::from_str(tag).unwrap(),
        );
    }
    get_book(
        State(Arc::clone(state)),
        AxPath(slug.to_string()),
        headers,
        extensions,
    )
    .await
}

/// `response`'s header `name`, as text, `None` where it has none.
fn header_of(response: &Response, name: axum::http::header::HeaderName) -> Option<String> {
    response
        .headers()
        .get(name)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string)
}

#[cfg(unix)]
#[tokio::test]
async fn book_endpoint_returns_etag_no_cache_image_version_and_304() {
    let tmp = crate::test_support::Fixture::new("book-etag");
    let state = books(&tmp, "en", false);
    let response = get(&state, reader()).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        header_of(&response, axum::http::header::CACHE_CONTROL).as_deref(),
        Some("private, no-cache")
    );
    let tag = header_of(&response, axum::http::header::ETAG).expect("the book's tag");
    let book = json_of(response).await;
    for key in ["en", "ko"] {
        let sha256 = crate::test_support::sha256_of(&tmp.join(format!("{key}.epub")));
        assert_eq!(
            book["editions"][key]["image_version"],
            crate::cover::book_image_version(&sha256),
            "{key}"
        );
    }

    let again = get_if(&state, reader(), Some(&tag)).await;
    assert_eq!(again.status(), StatusCode::NOT_MODIFIED);
    assert_eq!(header_of(&again, axum::http::header::ETAG), Some(tag));
    assert_eq!(
        header_of(&again, axum::http::header::CACHE_CONTROL).as_deref(),
        Some("private, no-cache"),
        "a 304 without it leaves the client's copy as stale as it was"
    );
    let body = axum::body::to_bytes(again.into_body(), 1 << 20)
        .await
        .unwrap();
    assert!(body.is_empty(), "a 304 sends no body");
}

#[cfg(unix)]
#[tokio::test]
async fn put_pin_changes_book_etag_and_invalidates_serialized_response_cache() {
    let tmp = crate::test_support::Fixture::new("book-etag-pin");
    let state = books(&tmp, "en", false);
    let first = get(&state, reader()).await;
    let tag = header_of(&first, axum::http::header::ETAG).expect("the book's tag");
    assert_eq!(
        json_of(first).await["alignments"][0]["pins"],
        serde_json::json!([])
    );

    let pin = r#"{"edition": "ko", "hub": "en", "hub_block": 1, "block": 1}"#;
    assert_eq!(put(&state, reader(), pin).await, StatusCode::NO_CONTENT);
    let after = get_if(&state, reader(), Some(&tag)).await;
    assert_eq!(
        after.status(),
        StatusCode::OK,
        "a pin is seen on the very next read"
    );
    let moved = header_of(&after, axum::http::header::ETAG).expect("the book's tag");
    assert_ne!(moved, tag, "a pin moves the book's tag");
    assert_eq!(
        json_of(after).await["alignments"][0]["pins"],
        serde_json::json!([[1, 1]]),
        "the document sent is the pinned one, not the one kept under the old tag"
    );
}

#[cfg(unix)]
#[test]
fn book_read_and_align_persist_to_disk_and_survive_memory_clear() {
    let tmp = crate::test_support::Fixture::new("book-kept-on-disk");
    let books = tmp.join("books");
    let en = taiyaku_read::test_support::epub(&tmp, "en.epub", &["Kept on disk.", "Read once."]);
    let fr =
        taiyaku_read::test_support::epub(&tmp, "fr.epub", &["Gardé sur disque.", "Lu une fois."]);
    let (en_sha, fr_sha) = (
        crate::test_support::sha256_of(&en),
        crate::test_support::sha256_of(&fr),
    );
    let (en_reads, fr_reads) = (HeldReads::of(&en_sha, 0), HeldReads::of(&fr_sha, 0));
    let alignments = HeldAlignments::of(&en_sha, 0);
    let pins = [(1, 1)];
    let (first_en, first_fr, first_found) = {
        let (reads, aligns) = (read_cache(), align_cache());
        let read_en = read_in(&reads, Some(&books), &en_sha, &en).expect("en reads");
        let read_fr = read_in(&reads, Some(&books), &fr_sha, &fr).expect("fr reads");
        let found = aligned_in(
            &aligns,
            Some(&books),
            (&en_sha, &read_en.book.blocks),
            (&fr_sha, &read_fr.book.blocks),
            &pins,
        );
        (read_en, read_fr, found)
    };
    let version = BOOK_CACHE_VERSION;
    for sha256 in [&en_sha, &fr_sha] {
        assert!(
            books
                .join(format!("{sha256}-read-v{version}.zst"))
                .is_file(),
            "{sha256}'s read is kept on disk"
        );
    }
    let kept_en = books.join(format!("{en_sha}-read-v{version}.zst"));
    // Old enough to pass the one-day use refresh interval.
    let old_use = std::time::SystemTime::now() - std::time::Duration::from_secs(2 * 24 * 60 * 60);
    std::fs::File::options()
        .write(true)
        .open(&kept_en)
        .and_then(|file| file.set_modified(old_use))
        .expect("backdates the kept book");
    let modified = || std::fs::metadata(&kept_en).unwrap().modified().unwrap();
    let before = modified();
    let kept: Vec<String> = std::fs::read_dir(&books)
        .expect("the books directory")
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|name| name.ends_with(&format!("-align-v{version}.zst")))
        .collect();
    assert_eq!(kept.len(), 1, "{kept:?}");
    assert!(
        kept[0].starts_with(&format!("{en_sha}-{fr_sha}-")),
        "{kept:?}"
    );
    assert!(
        matches!(
            crate::cache_sweep::parse(&kept[0]),
            Some(crate::cache_sweep::Parsed::Key { digest }) if digest == en_sha
        ),
        "the sweep reads the alignment's name as the hub's: {kept:?}"
    );

    // Caches of their own, empty, as a restarted server's are.
    let (reads, aligns) = (read_cache(), align_cache());
    let again_en = read_in(&reads, Some(&books), &en_sha, &en).expect("en is restored");
    assert!(
        modified() > before,
        "a restore records use of the kept book"
    );
    let again_fr = read_in(&reads, Some(&books), &fr_sha, &fr).expect("fr is restored");
    let again_found = aligned_in(
        &aligns,
        Some(&books),
        (&en_sha, &again_en.book.blocks),
        (&fr_sha, &again_fr.book.blocks),
        &pins,
    );
    assert_eq!(
        (en_reads.reads(), fr_reads.reads()),
        (1, 1),
        "each book is restored, not read again"
    );
    assert_eq!(
        alignments.alignments(),
        1,
        "the alignment is restored, not aligned again"
    );
    assert_eq!(*again_en, *first_en);
    assert_eq!(*again_fr, *first_fr);
    assert_eq!(*again_found, *first_found);

    std::fs::write(&en, "no zip: a restore must verify the current bytes").unwrap();
    assert!(read_in(&read_cache(), Some(&books), &en_sha, &en).is_err());
}

#[test]
fn an_empty_unheld_read_slot_is_evicted_past_kept() {
    let tmp = crate::test_support::Fixture::new("book-read-orphan");
    let cache = read_cache();
    let orphan = ("orphan".to_string(), tmp.join("orphan.epub"), None);
    cache
        .lock()
        .unwrap()
        .insert(orphan.clone(), Slot::default());

    for n in 0..KEPT {
        let path = taiyaku_read::test_support::epub(
            &tmp,
            &format!("{n}.epub"),
            &[&format!("Book {n} after an orphan.")],
        );
        let sha256 = crate::test_support::sha256_of(&path);
        let _reads = HeldReads::of(&sha256, 0).evicting();
        read_in(&cache, None, &sha256, &path).expect("each book reads");
    }

    let mut cached = cache.lock().unwrap();
    assert!(
        cached.get(&orphan).is_none(),
        "the orphan is the oldest slot"
    );
    assert_eq!(cached.len(), KEPT);
}

#[test]
fn book_lru_evicts_oldest_without_wiping_other_entries() {
    let tmp = crate::test_support::Fixture::new("book-read-lru");
    let cache = read_cache();
    // One past `KEPT`, each let evict as outside a test ([`HeldReads::evicting`]).
    let held: Vec<_> = (0..=KEPT)
        .map(|n| {
            let path = taiyaku_read::test_support::epub(
                &tmp,
                &format!("{n}.epub"),
                &[&format!("Book {n} of an LRU of {KEPT}.")],
            );
            let sha256 = crate::test_support::sha256_of(&path);
            let reads = HeldReads::of(&sha256, 0).evicting();
            read_in(&cache, None, &sha256, &path).expect("each book reads");
            (sha256, path, reads)
        })
        .collect();

    // The newest first: a hit fills nothing, so it evicts nothing.
    for (n, (sha256, path, reads)) in held.iter().enumerate().skip(1).rev() {
        read_in(&cache, None, sha256, path).expect("the book reads");
        assert_eq!(reads.reads(), 1, "book {n} is still kept");
    }
    let (sha256, path, reads) = &held[0];
    read_in(&cache, None, sha256, path).expect("the book reads");
    assert_eq!(reads.reads(), 2, "the oldest book went to make room");
}

#[cfg(unix)]
#[test]
fn a_book_kept_on_disk_is_not_restored_for_a_copy_whose_file_is_gone() {
    let tmp = crate::test_support::Fixture::new("book-kept-copy-gone");
    let books = tmp.join("books");
    let there = taiyaku_read::test_support::epub(&tmp, "b.epub", &["The copy that read."]);
    let gone = tmp.join("a.epub");
    let sha256 = crate::test_support::sha256_of(&there);
    read_in(&read_cache(), Some(&books), &sha256, &there).expect("the copy there reads");
    assert!(
        read_file(&books, &sha256).is_some_and(|file| file.is_file()),
        "and is kept on disk"
    );

    // A cache of its own, as after a restart, so only the disk holds the book.
    assert!(
        read_in(&read_cache(), Some(&books), &sha256, &gone).is_err(),
        "a copy gone since the scan is not handed the book its digest names"
    );
}

#[cfg(unix)]
#[test]
fn a_kept_file_that_does_not_restore_is_read_afresh_and_written_again() {
    let tmp = crate::test_support::Fixture::new("book-kept-spoiled");
    let books = tmp.join("books");
    let path =
        taiyaku_read::test_support::epub(&tmp, "en.epub", &["Read again over a spoiled file."]);
    let sha256 = crate::test_support::sha256_of(&path);
    let reads = HeldReads::of(&sha256, 0);
    let file = read_file(&books, &sha256).expect("a digest names a file");
    std::fs::create_dir_all(&books).unwrap();
    std::fs::write(&file, b"no zstd frame: a write cut short").unwrap();

    let read = read_in(&read_cache(), Some(&books), &sha256, &path).expect("the book reads");
    assert_eq!(read.book.blocks[0].text, "Read again over a spoiled file.");
    assert_eq!(reads.reads(), 1, "the spoiled file is passed over");
    let again = read_in(&read_cache(), Some(&books), &sha256, &path).expect("the book is restored");
    assert_eq!(
        reads.reads(),
        1,
        "the file written over the spoiled one restores"
    );
    assert_eq!(*again, *read);
}

#[test]
fn a_digest_that_is_none_keeps_nothing_on_disk() {
    // A sidecar is hand-editable, and a digest is put in a file's name.
    let books = std::path::Path::new("/nowhere/books");
    let digest = "a".repeat(64);
    assert!(read_file(books, &digest).is_some());
    for not_one in [
        "../../etc/passwd",
        "short",
        &"A".repeat(64),
        &format!("{digest}/x"),
    ] {
        assert_eq!(read_file(books, not_one), None, "{not_one}");
        assert_eq!(align_file(books, not_one, &digest, &[]), None, "{not_one}");
        assert_eq!(align_file(books, &digest, not_one, &[]), None, "{not_one}");
    }
}

#[test]
fn an_alignment_is_kept_on_disk_by_its_pins_in_any_order() {
    let books = std::path::Path::new("/nowhere/books");
    let (a, b) = ("a".repeat(64), "b".repeat(64));
    let file = |pins: &[(usize, usize)]| align_file(books, &a, &b, pins).expect("a file");
    assert_eq!(file(&[(1, 1), (3, 4)]), file(&[(3, 4), (1, 1)]));
    assert_ne!(file(&[(1, 1)]), file(&[(1, 2)]));
    assert_ne!(file(&[(1, 1)]), file(&[]));
    assert_ne!(
        align_file(books, &a, &b, &[]),
        align_file(books, &b, &a, &[]),
        "the pair the other way round is aligned on its own"
    );
}

#[test]
fn a_books_tag_moves_with_each_input_its_document_is_built_from() {
    use taiyaku_library::book_pins::Pin;
    let tmp = crate::test_support::Fixture::new("book-tag-inputs");
    let (en, ko) = ("e".repeat(64), "c".repeat(64));
    let sidecar = Sidecar::from_json(&format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "ltr" }},
          "editions": {{
            "en": {{ "label": "English", "members": [
              {{ "path": "en.epub", "sha256": "{en}", "pages": 3 }} ], "spreads": [] }},
            "ko": {{ "label": "Korean", "members": [
              {{ "path": "ko.epub", "sha256": "{ko}", "pages": 4 }} ], "spreads": [] }}
          }},
          "hub": "en",
          "alignments": []
        }}"#
    ))
    .unwrap();
    let work = crate::Work::new("t".into(), tmp.join("taiyaku.json"), sidecar.clone());
    let book_keys = HashSet::from(["en".to_string(), "ko".to_string(), "kr".to_string()]);
    let pin = |edition: &str, hub_block, block| Pin {
        edition: edition.into(),
        hub_block,
        block,
    };
    let pins = [pin("ko", 1, 1)];
    let none = HashSet::new();
    let tag = |sidecar: &Sidecar,
               pinned_to: &str,
               pins: &[Pin],
               characters: &HashSet<String>,
               gone: &[&str]| {
        let inputs = Inputs {
            work: &work,
            sidecar,
            pinned_to,
            pins,
            book_keys: &book_keys,
            characters,
            revisions: &HashMap::new(),
        };
        let editions: Vec<_> = sidecar
            .editions
            .iter()
            .map(|(key, edition)| (key.as_str(), edition, gone.contains(&key.as_str()), None))
            .collect();
        book_tag(&inputs, &editions)
    };
    let with = |change: fn(&mut Sidecar)| {
        let mut changed = sidecar.clone();
        change(&mut changed);
        changed
    };
    let base = tag(&sidecar, "en", &pins, &none, &[]);
    assert_eq!(
        tag(&sidecar, "en", &pins, &none, &[]),
        base,
        "the same inputs give the same tag"
    );

    let moved = [
        (
            "title",
            tag(
                &with(|s| s.work.title = "U".into()),
                "en",
                &pins,
                &none,
                &[],
            ),
        ),
        (
            "hub sent",
            tag(&with(|s| s.hub = "ko".into()), "en", &pins, &none, &[]),
        ),
        (
            "label",
            tag(
                &with(|s| s.editions.get_mut("ko").unwrap().label = "Hangul".into()),
                "en",
                &pins,
                &none,
                &[],
            ),
        ),
        (
            "digest",
            tag(
                &with(|s| s.editions.get_mut("ko").unwrap().members[0].sha256 = "d".repeat(64)),
                "en",
                &pins,
                &none,
                &[],
            ),
        ),
        (
            "an edition fewer",
            tag(
                &with(|s| drop(s.editions.remove("ko"))),
                "en",
                &pins,
                &none,
                &[],
            ),
        ),
        (
            "an edition's key",
            tag(
                &with(|s| {
                    let ko = s.editions.remove("ko").unwrap();
                    s.editions.insert("kr".into(), ko);
                }),
                "en",
                &pins,
                &none,
                &[],
            ),
        ),
        ("pinned to", tag(&sidecar, "ko", &pins, &none, &[])),
        ("no pin", tag(&sidecar, "en", &[], &none, &[])),
        (
            "a pin's edition",
            tag(&sidecar, "en", &[pin("kr", 1, 1)], &none, &[]),
        ),
        (
            "a pin's hub block",
            tag(&sidecar, "en", &[pin("ko", 2, 1)], &none, &[]),
        ),
        (
            "a pin's block",
            tag(&sidecar, "en", &[pin("ko", 1, 2)], &none, &[]),
        ),
        (
            "character data",
            tag(&sidecar, "en", &pins, &HashSet::from([ko.clone()]), &[]),
        ),
        ("a file gone", tag(&sidecar, "en", &pins, &none, &["ko"])),
    ];
    for (input, moved) in &moved {
        assert_ne!(*moved, base, "{input} moves the tag");
    }
}

/// [`sent_book`] for [`get`]'s work in `state`, through `sent`: the
/// document, serialized, and its tag, or the tag a `304` answers.
#[cfg(unix)]
fn sent_through(
    sent: &Mutex<ResponseCache>,
    state: &crate::ServeState,
    if_none_match: Option<&str>,
) -> (Option<bytes::Bytes>, Option<String>) {
    let work = state.works.get("t").unwrap();
    let mut headers = axum::http::HeaderMap::new();
    if let Some(tag) = if_none_match {
        headers.insert(
            axum::http::header::IF_NONE_MATCH,
            axum::http::HeaderValue::from_str(tag).unwrap(),
        );
    }
    match sent_book(
        sent,
        state,
        &work,
        &work.sidecar(),
        &Access::Every,
        &headers,
    )
    .expect("the book is sent")
    {
        SentBook::Unchanged(tag) => (None, Some(tag)),
        SentBook::Document { body, tag, .. } => (Some(body), tag),
    }
}

/// The keys of the editions a serialized document sends.
#[cfg(unix)]
fn sent_editions(body: &[u8]) -> Vec<String> {
    let book: serde_json::Value = serde_json::from_slice(body).unwrap();
    book["editions"]
        .as_object()
        .unwrap()
        .keys()
        .cloned()
        .collect()
}

#[cfg(unix)]
#[test]
fn a_document_kept_under_its_tag_is_sent_without_reading_a_book() {
    let sent = Mutex::new(ResponseCache::new(RESPONSE_KEPT));
    let tmp = crate::test_support::Fixture::new("book-sent-kept");
    let paragraphs: &[&str] = &["Sent again without a read."];
    let state = shelf(&tmp, &[("en", paragraphs)]);
    let digest = crate::test_support::sha256_of(&tmp.join("en.epub"));
    let reads = HeldReads::of(&digest, 0);
    let (body, tag) = sent_through(&sent, &state, None);
    let (body, tag) = (body.expect("a document"), tag.expect("its tag"));

    let (again, again_tag) = sent_through(&sent, &state, None);
    assert_eq!(again_tag.as_ref(), Some(&tag));
    assert_eq!(
        again.as_ref().unwrap().as_ptr(),
        body.as_ptr(),
        "the serialized document is reused"
    );
    assert_eq!(reads.reads(), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn a_document_that_left_an_edition_out_is_not_kept_and_its_tag_moves_when_the_file_returns() {
    let sent = Mutex::new(ResponseCache::new(RESPONSE_KEPT));
    let tmp = crate::test_support::Fixture::new("book-sent-file-back");
    let state = three_pinned(&tmp, "left out, then back").await;
    let ko = tmp.join("ko.epub");
    let held = std::fs::read(&ko).unwrap();
    std::fs::remove_file(&ko).unwrap();

    let (body, tag) = sent_through(&sent, &state, None);
    let tag = tag.expect("tagged: its editions are the ones its tag was taken over");
    assert_eq!(sent_editions(&body.expect("a document")), ["en", "ja"]);
    assert!(
        sent.lock().unwrap().get(&tag).is_none(),
        "a document that left an edition out is not kept"
    );
    assert_eq!(
        sent_through(&sent, &state, Some(&tag)),
        (None, Some(tag.clone())),
        "while the file is gone, the copy sent stands"
    );

    std::fs::write(&ko, held).unwrap();
    let (back, back_tag) = sent_through(&sent, &state, Some(&tag));
    assert_ne!(back_tag, Some(tag), "the file back moves the tag");
    assert_eq!(
        sent_editions(&back.expect("a document")),
        ["en", "ja", "ko"]
    );
}

#[cfg(unix)]
#[tokio::test]
async fn a_cached_document_cannot_revalidate_after_an_edition_goes_missing() {
    let _whole = KeptWhole::hold();
    let sent = Mutex::new(ResponseCache::new(RESPONSE_KEPT));
    let tmp = crate::test_support::Fixture::new("book-sent-untagged");
    let state = three_pinned(&tmp, "read, then gone").await;
    let (_, tag) = sent_through(&sent, &state, None);
    assert!(
        tag.is_some(),
        "the book is tagged while its files are there"
    );

    std::fs::remove_file(tmp.join("ko.epub")).unwrap();
    let (body, now) = sent_through(&sent, &state, tag.as_deref());
    assert_eq!(sent_editions(&body.expect("a document")), ["en", "ja"]);
    assert_ne!(tag, now);
}

#[cfg(unix)]
#[tokio::test]
async fn a_missing_editions_tag_does_not_revalidate_an_unreadable_path() {
    let tmp = crate::test_support::Fixture::new("book-gone-unreadable");
    let state = books(&tmp, "en", false);
    let path = tmp.join("ko.epub");
    std::fs::remove_file(&path).unwrap();
    let missing = get(&state, reader()).await;
    assert_eq!(missing.status(), StatusCode::OK);
    let tag = header_of(&missing, axum::http::header::ETAG).expect("missing edition tag");
    assert_eq!(
        get_if(&state, reader(), Some(&tag)).await.status(),
        StatusCode::NOT_MODIFIED
    );

    std::os::unix::fs::symlink(&path, &path).unwrap();
    assert!(
        path.try_exists().is_err(),
        "a symlink loop gives a stat error"
    );
    let unreadable = get_if(&state, reader(), Some(&tag)).await;
    assert_eq!(unreadable.status(), StatusCode::NOT_FOUND);
}

#[cfg(unix)]
#[tokio::test]
async fn text_read_without_an_image_listing_is_served_untagged() {
    let tmp = crate::test_support::Fixture::new("book-unlisted");
    let path = illustrated_epub(&tmp, "end.epub", "<p>End.</p>", &[]);
    let state = confirmed_one_block_book(&tmp, "end.epub");
    let listed = get(&state, reader()).await;
    assert_eq!(listed.status(), StatusCode::OK);
    assert!(header_of(&listed, axum::http::header::ETAG).is_some());
    assert!(json_of(listed).await["editions"]["en"]["progress_revision"].is_string());

    // The ZIP parser accepts a prefix, but a RAR signature prevents a ZIP
    // image listing with or without a RAR backend.
    let mut replacement = b"Rar!\x1a\x07\x00".to_vec();
    replacement.extend(std::fs::read(&path).unwrap());
    std::fs::write(&path, replacement).unwrap();
    let response = get(&state, reader()).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(header_of(&response, axum::http::header::ETAG), None);
    let body = json_of(response).await;
    let edition = &body["editions"]["en"];
    assert_eq!(edition["blocks"][0]["text"], "End.");
    assert!(edition.get("progress_revision").is_none());
    assert!(edition.get("image_version").is_none());
}

#[cfg(unix)]
#[tokio::test]
async fn a_book_images_tag_carries_its_format_version() {
    let tmp = crate::test_support::Fixture::new("book-image-tag-version");
    let state = illustrated(&tmp);
    let response = image(&state, reader(), ("en", "0"), None).await;
    let version =
        crate::cover::book_image_version(&crate::test_support::sha256_of(&tmp.join("en.epub")));
    let tag = header_of(&response, axum::http::header::ETAG).expect("the image's tag");
    assert!(tag.contains(&version), "{tag} carries {version}");
}

/// The digest [`a_change_to_the_output_kept_on_disk_bumps_book_cache_version`]
/// expects of its fixture under [`BOOK_CACHE_VERSION`].
const KEPT_OUTPUT: (u32, &str) = (
    6,
    "fc97337c03813e1fe3537ed07dd8074eb937ec23e3344138f8fa4fa4c6df5188",
);

/// The aligner-only pair [`a_change_to_the_output_kept_on_disk_bumps_book_cache_version`]
/// aligns: a 1:2 split (3), a 2:1 merge (4, 5), a block the translation lacks
/// (6) and every anchor kind, set where the variance, the skip cost and the
/// straight-quote rule each decide a link.
const LONG_EN: [&str; 15] = [
    "CHAPTER THREE",
    "The night train left at 7 and nobody on the platform saw it go.",
    "\"Where are you going?\" she asked. \"Home,\" he said, and did not look back.",
    "The house stood at the end of a long road, past the mill and the river, where the fields gave out and the woods began, and every winter the snow shut it off from the town for weeks at a time, each year.",
    "It was cold in the valley.",
    "He was tired.",
    "A note from the translator: the mill is gone now, and the river has run dry since.",
    "\"Wait!\" she called. \"Wait for me!\"",
    "He waited... and then he walked on.",
    "\"Stay,\" she said.",
    "She found the letter in the drawer, under 3 old maps and a photograph of a man she did not know, folded twice and tied with a red ribbon.",
    "\"Who is he?\" she asked. Nobody answered.",
    "The clock struck 12.",
    "In the morning the snow had stopped, and the road was white as far as she could see by then.",
    "They left together.",
];

/// [`LONG_EN`]'s translation.
const LONG_FR: [&str; 15] = [
    "Chapitre 3",
    "Le train de nuit partit à 7 heures et personne sur le quai ne le vit partir.",
    "“Où vas-tu ?” demanda-t-elle. “Chez moi”, dit-il, et il ne se retourna pas.",
    "La maison se dressait au bout d’une longue route, après le moulin et la rivière, là où les champs s’arrêtaient et où commençaient les bois.",
    "Chaque hiver, la neige la coupait de la ville pendant des semaines.",
    "Il faisait froid et il était fatigué.",
    "“Attends !” cria-t-elle. “Attends-moi !”",
    "Il attendit… puis il reprit sa route.",
    "“Reste avec moi ici”, dit-elle.",
    "“Bien.” Il resta près du feu jusqu’à la fin de la nuit.",
    "Elle trouva la lettre dans le tiroir, sous 3 vieilles cartes et la photographie d’un homme qu’elle ne connaissait pas.",
    "“Qui est-ce ?” demanda-t-elle. Personne ne répondit.",
    "L’horloge sonna 12 coups.",
    "Au matin, la neige avait cessé, et la route était blanche à perte de vue.",
    "Ils partirent ensemble.",
];

/// The French book of [`a_change_to_the_output_kept_on_disk_bumps_book_cache_version`]:
/// a page of its own, then a heading, bold, a superscript and a subscript, a
/// note reference, an image in a link, two numbered verse lines and the note.
const KEPT_FR: &str = concat!(
    r#"<h1 id="top">Chapitre un</h1>"#,
    r#"<p>😀 <b>é</b>, le 1<sup>er</sup> jour.</p>"#,
    r#"<p>Un, puis deux. H<sub>2</sub>O.</p>"#,
    r##"<p>Bouh<sup><a href="#n1">1</a></sup>, dehors, en haut.</p>"##,
    r##"<p><a href="#top">Retour</a> ou <a href="#n1"><img src="g.png" alt="note"/></a>.</p>"##,
    r#"<p>1 Chante, déesse, la colère</p>"#,
    r#"<p>du fils de Pélée,</p>"#,
    r#"<p>3 qui causa tant de maux.</p>"#,
    r#"<aside epub:type="footnote" id="n1"><p>Une note.</p></aside>"#,
);

#[test]
fn a_change_to_the_output_kept_on_disk_bumps_book_cache_version() {
    use taiyaku_read::{LinkTarget, MarkKind};
    // Books and alignments are restored from disk under the version alone, so
    // a reading or an aligner that now makes something else of a file would
    // go unseen until the version moves.
    let tmp = crate::test_support::Fixture::new("book-kept-output");
    let en = illustrated_epub(
        &tmp,
        "en.epub",
        ILLUSTRATED,
        &[("map.png", &png(200)), ("g.png", &png(10))],
    );
    let fr = epub_of(
        &tmp,
        "fr.epub",
        (
            "",
            "<dc:title>Le livre</dc:title><dc:language>fr</dc:language>",
        ),
        &[
            ("cover.xhtml", r#"<img src="cover.png" alt="Couverture"/>"#),
            ("text.xhtml", KEPT_FR),
        ],
        &[("cover.png", &png(50)), ("g.png", &png(10))],
    );
    let read = |path: &std::path::Path| {
        read_afresh(path, &std::fs::File::open(path).unwrap())
            .expect("the fixture reads")
            .0
    };
    let (en, fr) = (read(&en), read(&fr));
    let found = align_afresh(&en.book.blocks, &fr.book.blocks, &[(1, 1)]);
    let long = align_afresh(&blocks(&LONG_EN), &blocks(&LONG_FR), &[]);
    let output = serde_json::to_string(&(&en, &fr, &*found, &*long)).expect("serializes");
    assert_eq!(
        (BOOK_CACHE_VERSION, hex_digest(output.as_bytes()).as_str()),
        KEPT_OUTPUT,
        "what the reading or the aligner makes of this fixture has changed: bump \
         BOOK_CACHE_VERSION, so the books and alignments kept on disk under the old version \
         are read and aligned again, and set KEPT_OUTPUT to the new version and digest in the \
         same commit"
    );

    // Then what the fixture holds, so a reading or an aligner that changed
    // fails on the version first, and a fixture that no longer holds a
    // feature after the bump says which.
    let marks: Vec<&MarkKind> = [&en, &fr]
        .iter()
        .flat_map(|read| &read.book.blocks)
        .flat_map(|block| block.marks.iter().map(|mark| &mark.kind))
        .collect();
    let holds = |what: &str, found: bool| assert!(found, "the fixture holds {what}: {marks:?}");
    holds(
        "italic",
        marks.iter().any(|m| matches!(m, MarkKind::Italic)),
    );
    holds("bold", marks.iter().any(|m| matches!(m, MarkKind::Bold)));
    holds(
        "a superscript",
        marks.iter().any(|m| matches!(m, MarkKind::Sup)),
    );
    holds(
        "a subscript",
        marks.iter().any(|m| matches!(m, MarkKind::Sub)),
    );
    holds(
        "ruby",
        marks.iter().any(|m| matches!(m, MarkKind::Ruby { .. })),
    );
    for note in [false, true] {
        holds(
            "a link to a block, and one to a note",
            marks.iter().any(
                |m| matches!(m, MarkKind::Link { to: LinkTarget::Block(_), note: n } if *n == note),
            ),
        );
    }
    holds(
        "a link to a URL",
        marks.iter().any(|m| {
            matches!(
                m,
                MarkKind::Link {
                    to: LinkTarget::Url(_),
                    ..
                }
            )
        }),
    );
    for linked in [false, true] {
        holds(
            "an image alone, and one in a link",
            marks
                .iter()
                .any(|m| matches!(m, MarkKind::Image { link, .. } if link.is_some() == linked)),
        );
    }
    let every_block = || en.book.blocks.iter().chain(&fr.book.blocks);
    holds(
        "a heading",
        every_block().any(|b| b.kind == taiyaku_read::BlockKind::Heading),
    );
    holds(
        "a numbered verse line",
        every_block().any(|b| b.line.is_some()),
    );
    holds("a page of its own", fr.book.figures.iter().any(|f| f.page));
    holds(
        "a title and a language",
        fr.book.title.is_some() && fr.book.language.is_some(),
    );

    let shaped = |a: usize, b: usize| long.blocks.iter().any(|l| (l.a.len(), l.b.len()) == (a, b));
    holds(
        "a split, a merge and a block one side lacks",
        shaped(1, 2) && shaped(2, 1) && shaped(1, 0),
    );
}

#[tokio::test]
async fn a_book_whose_images_did_not_list_has_no_revision_and_is_not_kept_on_disk() {
    let tmp = crate::test_support::Fixture::new("book-images-unlisted");
    let books = tmp.join("books");
    // Past a 7-Zip signature the zip reader still finds the archive, while
    // the listing refuses the file by its first bytes: the book reads and its
    // images do not list.
    let epub = illustrated_epub(
        &tmp,
        "plain.epub",
        r#"<p>Read with its images unlisted.</p><img src="g.png" alt="*"/>"#,
        &[("g.png", &png(10))],
    );
    let mut bytes = b"7z\xbc\xaf\x27\x1c".to_vec();
    bytes.extend(std::fs::read(&epub).unwrap());
    let path = tmp.join("en.epub");
    std::fs::write(&path, bytes).unwrap();
    assert!(
        taiyaku_read::member_page_names(&path).is_err(),
        "the listing fails"
    );
    let sha256 = crate::test_support::sha256_of(&path);

    let read = read_in(&read_cache(), Some(&books), &sha256, &path).expect("the book reads");
    assert_eq!(read.book.blocks[0].text, "Read with its images unlisted.");
    assert!(read.images.is_empty(), "{:?}", read.images);
    assert!(
        !read_file(&books, &sha256).expect("a file name").exists(),
        "an incomplete projection is not persisted"
    );
    let state = one_book(&tmp, "en.epub");
    state
        .library
        .conn()
        .execute("UPDATE scan_entry SET sha256 = ?1, pages = 1", [&sha256])
        .unwrap();
    let book = json_of(get(&state, reader()).await).await;
    let edition = &book["editions"]["en"];
    assert_eq!(
        edition["blocks"][0]["text"],
        "Read with its images unlisted."
    );
    assert!(edition.get("figures").is_none());
    assert!(edition.get("progress_revision").is_none());
}

/// [`sent_book`] for [`get`]'s work in `state`, through `sent`, for a
/// request whose `Accept-Encoding` is `accept`: the body, its coding and its
/// tag.
#[cfg(unix)]
fn sent_in(
    sent: &Mutex<ResponseCache>,
    state: &crate::ServeState,
    accept: &str,
) -> (bytes::Bytes, Coding, Option<String>) {
    let work = state.works.get("t").unwrap();
    match sent_book(
        sent,
        state,
        &work,
        &work.sidecar(),
        &Access::Every,
        &accepting(accept),
    )
    .expect("the book is sent")
    {
        SentBook::Document { body, coding, tag } => (body, coding, tag),
        SentBook::Unchanged(tag) => panic!("no tag was sent, yet {tag} was answered 304"),
    }
}

/// Headers whose `Accept-Encoding` is `accept`.
fn accepting(accept: &str) -> axum::http::HeaderMap {
    let mut headers = axum::http::HeaderMap::new();
    headers.insert(
        axum::http::header::ACCEPT_ENCODING,
        axum::http::HeaderValue::from_str(accept).unwrap(),
    );
    headers
}

/// One edition of `paragraphs` paragraphs, long enough that compressing them
/// is worth it.
fn a_long_book(dir: &std::path::Path, paragraphs: usize) -> Arc<crate::ServeState> {
    let text: Vec<String> = (0..paragraphs)
        .map(|n| format!("Paragraph {n} says what the one before it said, at length."))
        .collect();
    let text: Vec<&str> = text.iter().map(String::as_str).collect();
    shelf(dir, &[("en", &text)])
}

/// `body`, a JSON answer, as the router's compression layer sends it to a
/// request whose `Accept-Encoding` is `accept`: its status, its coding and
/// its bytes.
async fn through_the_layer(
    body: &bytes::Bytes,
    accept: &str,
) -> (StatusCode, Option<String>, bytes::Bytes) {
    use tower::{Layer, ServiceExt};
    let body = body.clone();
    let answer = tower::service_fn(move |_: axum::http::Request<axum::body::Body>| {
        let body = body.clone();
        async move {
            Ok::<_, std::convert::Infallible>(
                (
                    [(axum::http::header::CONTENT_TYPE, "application/json")],
                    body,
                )
                    .into_response(),
            )
        }
    });
    let request = axum::http::Request::get("/")
        .header(axum::http::header::ACCEPT_ENCODING, accept)
        .body(axum::body::Body::empty())
        .unwrap();
    let response = crate::routes::compression()
        .layer(answer)
        .oneshot(request)
        .await
        .unwrap();
    let status = response.status();
    let coding = header_of_any(response.headers(), axum::http::header::CONTENT_ENCODING);
    let bytes = axum::body::to_bytes(axum::body::Body::new(response.into_body()), usize::MAX)
        .await
        .unwrap();
    (status, coding, bytes)
}

fn header_of_any(
    headers: &axum::http::HeaderMap,
    name: axum::http::header::HeaderName,
) -> Option<String> {
    headers
        .get(name)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string)
}

/// A document's first request in a coding compresses it, and every later one
/// is sent what was kept: compressing a long book costs more than sending it.
#[cfg(unix)]
#[test]
fn a_kept_document_is_compressed_once_in_each_coding_it_is_asked_in() {
    let sent = Mutex::new(ResponseCache::new(RESPONSE_KEPT));
    let tmp = crate::test_support::Fixture::new("book-sent-compressed-once");
    let state = a_long_book(&tmp, 40);
    let count = || COMPRESSIONS.with(std::cell::Cell::get);
    let before = count();
    let brotli = [sent_in(&sent, &state, "br"), sent_in(&sent, &state, "br")];
    let after_brotli = count() - before;
    let gzip = [
        sent_in(&sent, &state, "gzip"),
        sent_in(&sent, &state, "gzip"),
    ];
    assert_eq!(
        [after_brotli, count() - before],
        [1, 2],
        "one compression per coding, however often it is asked in"
    );
    assert_eq!(
        brotli[0], brotli[1],
        "the second is sent what the first kept"
    );
    assert_eq!(gzip[0], gzip[1], "the second is sent what the first kept");
    assert_eq!([brotli[0].1, gzip[0].1], [Coding::Brotli, Coding::Gzip]);
}

/// A document sent compressed is the document once decoded, byte for byte,
/// and is the very bytes the compression layer would have sent for it, so
/// keeping it compressed sends nothing larger.
#[cfg(unix)]
#[tokio::test]
async fn a_document_sent_compressed_decodes_to_the_document_and_is_what_the_layer_sends() {
    let sent = Mutex::new(ResponseCache::new(RESPONSE_KEPT));
    let tmp = crate::test_support::Fixture::new("book-sent-decodes");
    let state = a_long_book(&tmp, 400);
    let (plain, coding, _) = sent_in(&sent, &state, "identity");
    assert_eq!(coding, Coding::Identity);
    let (brotli, coding, _) = sent_in(&sent, &state, "br");
    assert_eq!(coding, Coding::Brotli);
    let (gzip, coding, _) = sent_in(&sent, &state, "gzip");
    assert_eq!(coding, Coding::Gzip);

    let mut from_brotli = Vec::new();
    std::io::Read::read_to_end(
        &mut brotli_decompressor::Decompressor::new(&brotli[..], 4096),
        &mut from_brotli,
    )
    .expect("a brotli stream");
    let mut from_gzip = Vec::new();
    std::io::Read::read_to_end(&mut flate2::read::GzDecoder::new(&gzip[..]), &mut from_gzip)
        .expect("a gzip stream");
    assert!(from_brotli == plain, "brotli decodes to the document");
    assert!(from_gzip == plain, "gzip decodes to the document");
    assert!(brotli.len() < plain.len() / 4, "and is compressed");

    let layer_brotli = through_the_layer(&plain, "br").await;
    let layer_gzip = through_the_layer(&plain, "gzip").await;
    assert_eq!(layer_brotli.1.as_deref(), Some("br"));
    assert_eq!(layer_gzip.1.as_deref(), Some("gzip"));
    assert!(brotli == layer_brotli.2, "brotli as the layer sends it");
    assert!(gzip == layer_gzip.2, "gzip as the layer sends it");
}

#[tokio::test]
async fn short_json_uses_identity_below_the_layer_threshold() {
    for accept in ["gzip", "br"] {
        for (len, expected) in [(31, None), (32, Some(accept))] {
            let body = bytes::Bytes::from(format!("\"{}\"", "x".repeat(len - 2)));
            let (status, layer, _) = through_the_layer(&body, accept).await;
            assert_eq!(status, StatusCode::OK);
            assert_eq!(layer.as_deref(), expected, "{len} bytes, {accept}: layer");
            assert_eq!(
                coding_of(&body, &accepting(accept)).name(),
                expected,
                "{len} bytes, {accept}: book",
            );
        }
    }
}

/// [`negotiated`] picks the coding the compression layer picks, for each way
/// a request can weigh codings: weights and their order, a coding refused
/// with `q=0`, identity alone or refused, the wildcard, codings the layer
/// does not send, case and spaces, and weights that do not read.
#[tokio::test]
async fn the_coding_negotiated_is_the_one_the_compression_layer_picks() {
    let body = bytes::Bytes::from(vec![b' '; 64]);
    for accept in [
        "",
        "br",
        "gzip",
        "identity",
        "gzip, deflate, br, zstd",
        "br;q=0",
        "br;q=0, gzip",
        "gzip;q=0, br;q=0",
        "gzip;q=0.5, br;q=0.8",
        "gzip;q=0.8, br;q=0.5",
        "gzip;q=0.999, br;q=0.998",
        "gzip;q=1, br;q=1",
        "identity;q=0",
        "identity;q=0, gzip",
        "identity, br;q=0.5",
        "*",
        "*;q=0",
        "*;q=0, gzip",
        "*;q=0, identity",
        "br;q=0, *",
        "*;q=0.5, gzip;q=1",
        "*;q=0, identity;q=0",
        "x-gzip",
        "BR",
        "Gzip;Q=0.9, br;q=0.1",
        "deflate",
        "zstd",
        "zstd, gzip;q=0.1",
        "unknown",
        "br;q=0.0001, gzip;q=0.5",
        "br;q=1.5, gzip;q=0.5",
        "br;q= 0.5, gzip;q=0.1",
        "br;q=1., gzip;q=0.5",
        "br;q=.5, gzip;q=0.1",
        " gzip\t; q=0.5 ,\tbr ;\tq=0.8\t",
    ] {
        let (status, layer, _) = through_the_layer(&body, accept).await;
        let picked = (status != StatusCode::NOT_ACCEPTABLE).then(|| match layer.as_deref() {
            None => Coding::Identity,
            Some("gzip") => Coding::Gzip,
            Some("br") => Coding::Brotli,
            Some(other) => panic!("the layer sent {other}"),
        });
        assert_eq!(
            negotiated(&accepting(accept)),
            picked,
            "Accept-Encoding: {accept}"
        );
    }
}

/// [`get`], asked with `Accept-Encoding: accept`.
async fn get_accepting(state: &Arc<crate::ServeState>, accept: &str) -> Response {
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(reader());
    get_book(
        State(Arc::clone(state)),
        AxPath("t".to_string()),
        accepting(accept),
        extensions,
    )
    .await
}

/// A coding refused with `q=0` is not sent: another the request takes is,
/// and where it takes no other, the document as it is.
#[cfg(unix)]
#[tokio::test]
async fn a_coding_refused_with_a_zero_weight_is_not_sent() {
    let tmp = crate::test_support::Fixture::new("book-coding-refused");
    let state = a_long_book(&tmp, 40);
    let gzip = get_accepting(&state, "br;q=0, gzip").await;
    let plain = get_accepting(&state, "br;q=0").await;
    assert_eq!(
        [
            header_of(&gzip, axum::http::header::CONTENT_ENCODING),
            header_of(&plain, axum::http::header::CONTENT_ENCODING),
        ],
        [Some("gzip".to_string()), None]
    );
    assert_eq!(json_of(plain).await["hub"], "en");
}

/// A request that takes the document only as it is gets it so: no coding,
/// the JSON itself, though the document is kept compressed for others.
#[tokio::test]
async fn a_request_taking_identity_alone_is_sent_the_document_as_it_is() {
    let tmp = crate::test_support::Fixture::new("book-identity-alone");
    let state = a_long_book(&tmp, 40);
    let _ = get_accepting(&state, "br").await;
    let plain = get_accepting(&state, "identity").await;
    assert_eq!(
        header_of(&plain, axum::http::header::CONTENT_ENCODING),
        None
    );
    assert_eq!(json_of(plain).await["hub"], "en");
}

/// Through the router a book is sent in its coding once over: the layer
/// leaves an answer that names its coding as it is. The answer keeps its tag,
/// its `Cache-Control` and `Vary: accept-encoding`, and its tag is a `304`.
#[tokio::test]
async fn through_the_router_a_book_is_compressed_once_and_keeps_its_tag_and_vary() {
    use tower::ServiceExt;
    let tmp = crate::test_support::Fixture::new("book-router-coded");
    let app = crate::routes::build_router(a_long_book(&tmp, 40));
    let ask = |if_none_match: Option<&str>| {
        let mut request = axum::http::Request::get("/api/works/t/book")
            .header(axum::http::header::ACCEPT_ENCODING, "br")
            .header(
                axum::http::header::AUTHORIZATION,
                crate::test_support::fixture_authorization(),
            );
        if let Some(tag) = if_none_match {
            request = request.header(axum::http::header::IF_NONE_MATCH, tag);
        }
        let app = app.clone();
        let request = request.body(axum::body::Body::empty()).unwrap();
        async move {
            let response = app.oneshot(request).await.unwrap();
            let status = response.status();
            let headers = response.headers().clone();
            let body = axum::body::to_bytes(response.into_body(), usize::MAX)
                .await
                .unwrap();
            (status, headers, body)
        }
    };
    let (status, headers, body) = ask(None).await;
    assert_eq!(status, StatusCode::OK);
    let named = |name| header_of_any(&headers, name);
    assert_eq!(
        [
            named(axum::http::header::CONTENT_ENCODING),
            named(axum::http::header::VARY),
            named(axum::http::header::CACHE_CONTROL),
        ],
        [
            Some("br".to_string()),
            Some("accept-encoding".to_string()),
            Some(crate::routes::DOCUMENT_CACHE_CONTROL.to_string()),
        ]
    );
    let mut json = Vec::new();
    std::io::Read::read_to_end(
        &mut brotli_decompressor::Decompressor::new(&body[..], 4096),
        &mut json,
    )
    .expect("a brotli stream");
    let book: serde_json::Value =
        serde_json::from_slice(&json).expect("JSON once decoded, so compressed once");
    assert_eq!(book["hub"], "en");

    #[cfg(not(unix))]
    assert!(named(axum::http::header::ETAG).is_none());
    #[cfg(unix)]
    {
        let tag = named(axum::http::header::ETAG).expect("a tag");
        let (status, again, _) = ask(Some(&tag)).await;
        assert_eq!(status, StatusCode::NOT_MODIFIED);
        assert_eq!(
            [
                header_of_any(&again, axum::http::header::ETAG),
                header_of_any(&again, axum::http::header::CACHE_CONTROL),
            ],
            [
                Some(tag),
                Some(crate::routes::DOCUMENT_CACHE_CONTROL.to_string())
            ]
        );
    }
}

/// A document of megabytes, the size of the books kept compressed, is sent
/// in brotli as the very bytes the compression layer sends for it, as
/// brotli picks its settings by the size it is told the input is; and in
/// gzip, which the layer feeds through a small buffer, in no more bytes.
#[tokio::test]
async fn a_large_document_is_compressed_into_no_more_than_the_layer_sends() {
    let body: String = (0..60_000)
        .map(|n| {
            format!(
                "{{\"block\":{n},\"text\":\"Sentence {n} of a long book, {}.\"}},",
                n % 97
            )
        })
        .collect();
    let body = bytes::Bytes::from(format!("[{}]", body.trim_end_matches(',')));
    assert!(body.len() > 3 << 20, "{} bytes", body.len());
    let brotli = compressed(&body, Coding::Brotli);
    let gzip = compressed(&body, Coding::Gzip);
    let layer_brotli = through_the_layer(&body, "br").await.2;
    let layer_gzip = through_the_layer(&body, "gzip").await.2;
    assert_eq!(
        brotli.len(),
        layer_brotli.len(),
        "brotli's size as the layer's"
    );
    assert!(brotli == layer_brotli, "brotli as the layer sends it");
    assert!(
        gzip.len() <= layer_gzip.len(),
        "gzip in {} bytes, the layer's in {}",
        gzip.len(),
        layer_gzip.len()
    );
    assert!(gunzipped(&gzip) == body, "gzip decodes to the document");
}

/// `gzip`, decoded.
fn gunzipped(gzip: &[u8]) -> Vec<u8> {
    let mut plain = Vec::new();
    std::io::Read::read_to_end(&mut flate2::read::GzDecoder::new(gzip), &mut plain)
        .expect("a gzip stream");
    plain
}
