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
    taiyaku_read::test_support::epub(
        dir,
        "en.epub",
        &["CHAPTER ONE", "“Who?” he asked.", "Nobody."],
    );
    taiyaku_read::test_support::epub_with(
        dir,
        "ko.epub",
        "<dc:language>ko</dc:language>",
        &["1장", "“누구?”", "그가 물었다.", "아무도."],
    );
    taiyaku_read::test_support::cbz_pages(dir, "raw.cbz", 2, 0);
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
    get_book(State(state), AxPath(pick(book, comic)), extensions).await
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
    let response = get_book(State(Arc::new(state)), AxPath("t".to_string()), extensions).await;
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
    let book = document(&work, &seen, "en", &pins, &books, &HashSet::new()).unwrap();
    assert_eq!(book["hub"], "fr");
    let to_ko = book["alignments"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["to"] == "ko")
        .unwrap();
    assert_eq!(to_ko["pins"], serde_json::json!([]), "{book}");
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

/// While one is held, [`read`]'s cache is not emptied at [`KEPT`]
/// ([`kept_whole`]).
struct KeptWhole {
    _holding: Holding,
}

/// How a [`KeptWhole`] holds [`HOLDING`], until it is dropped.
enum Holding {
    Shared {
        _guard: std::sync::RwLockReadGuard<'static, ()>,
    },
    Alone {
        _guard: std::sync::RwLockWriteGuard<'static, ()>,
    },
}

/// Taken shared by each test that holds [`read`]'s cache whole, and alone by
/// one whose own reads empty it ([`KeptWhole::alone`]), since the tests of
/// one `cargo test` process share the cache and that test would empty the
/// others' books out from under them.
static HOLDING: std::sync::RwLock<()> = std::sync::RwLock::new(());

impl KeptWhole {
    fn hold() -> Self {
        let held = HOLDING
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        KEEPING_WHOLE.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self {
            _holding: Holding::Shared { _guard: held },
        }
    }

    /// Held whole while no other test holds it, for a test that lets its own
    /// reads empty it ([`HeldReads::emptying`]).
    fn alone() -> Self {
        let held = HOLDING
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        KEEPING_WHOLE.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self {
            _holding: Holding::Alone { _guard: held },
        }
    }
}

impl Drop for KeptWhole {
    fn drop(&mut self) {
        KEEPING_WHOLE.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
    }
}

#[tokio::test]
async fn a_book_is_read_once_for_its_files_hash_and_again_for_a_new_one() {
    // The file is changed under the hash the scan recorded, so a second read
    // of it would send the changed text. The cache is held whole, so that
    // other tests reading books in the same process cannot empty it between
    // the requests and have the file read again.
    let _whole = KeptWhole::hold();
    let tmp = crate::test_support::Fixture::new("book-read-once");
    let first_block = |book: serde_json::Value| book["editions"]["en"]["blocks"][0]["text"].clone();
    let state = shelf(&tmp, &[("en", &["As first read."])]);
    assert_eq!(
        first_block(json_of(get(&state, reader()).await).await),
        "As first read."
    );

    taiyaku_read::test_support::epub(&tmp, "en.epub", &["As changed."]);
    assert_eq!(
        first_block(json_of(get(&state, reader()).await).await),
        "As first read.",
        "a second request reads no file for a hash already read"
    );
    assert_eq!(
        first_block(json_of(get(&shelf(&tmp, &[("en", &["As changed."])]), reader()).await).await),
        "As changed.",
        "a new hash is read afresh"
    );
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
        taiyaku_read::test_support::epub(&folder, &format!("Stone [{key}].epub"), &blocks);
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
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(reader());
    let response = get_book(
        State(Arc::clone(state)),
        AxPath(slug.to_string()),
        extensions,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    json_of(response).await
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
    let mut bytes = Vec::new();
    image::GrayImage::from_pixel(1, 1, image::Luma([level]))
        .write_to(
            &mut std::io::Cursor::new(&mut bytes),
            image::ImageFormat::Png,
        )
        .expect("a one-pixel image always encodes");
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
    write(
        &format!("{package}content.opf"),
        format!(r#"<package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"/><manifest><item id="t" href="{document}" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="t"/></spine></package>"#)
            .as_bytes(),
    );
    write(
        &format!("{package}{document}"),
        format!(r#"<html xmlns="http://www.w3.org/1999/xhtml"><body>{body}</body></html>"#)
            .as_bytes(),
    );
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
    taiyaku_read::test_support::epub(dir, "ko.epub", &["하나.", "둘.", "셋."]);
    taiyaku_read::test_support::cbz_pages(dir, "raw.cbz", 2, 0);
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
        serde_json::json!([{"before": 1, "image": 1, "alt": "Map"}]),
        "the figure whose file is gone is left out"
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
            {"before": 1, "image": 1, "alt": "Ad",
             "link": {"url": "https://example.com/", "note": false}},
            {"before": 1, "image": 0, "alt": "Plain"},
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
        serde_json::json!([{"before": 0, "image": 0, "alt": "Cover", "page": true}]),
        "an image that is its document's whole content is sent with \"page\": true"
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

/// A work, slug `t`, of one book edition, `en`, the EPUB `dir/{file}`, held
/// as a scan holds it.
fn one_book(dir: &std::path::Path, file: &str) -> Arc<crate::ServeState> {
    let shelf = dir.to_string_lossy().into_owned();
    let sha256 = crate::test_support::sha256_of(&dir.join(file));
    let sidecar = Sidecar::from_json(&format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "ltr" }},
          "editions": {{
            "en": {{ "label": "English", "members": [
              {{ "path": "{shelf}/{file}", "sha256": "{sha256}", "pages": 1 }} ], "spreads": [] }}
          }},
          "hub": "en",
          "alignments": []
        }}"#
    ))
    .unwrap();
    let mut state = crate::test_support::state(dir);
    crate::test_support::held_as_scanned(&state.library, dir, &sidecar, &[(file, "epub-reflow")]);
    state.works = crate::Works::fixed(vec![crate::Work::new(
        "t".into(),
        dir.join("taiyaku.json"),
        sidecar,
    )]);
    Arc::new(state)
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
        serde_json::json!([{"before": 1, "image": 1, "alt": "Map"}]),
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
    illustrated_epub_at(
        &tmp,
        "en.epub",
        ("OEBPS/", "Text/ch1.xhtml"),
        concat!(
            r#"<p>Before.</p>"#,
            r#"<img src="../images/map.PNG" alt="Map"/>"#,
            r#"<p>A<img src="../IMAGES/A.PNG" alt="*"/>b</p>"#,
        ),
        &[
            ("OEBPS/Images/a.png", &png(10)),
            ("OEBPS/Images/Map.png", &png(200)),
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
        serde_json::json!([{"before": 1, "image": 1, "alt": "Map"}]),
        "a figure's src names its entry in another case"
    );
    assert_eq!(en["blocks"][1]["text"], "Ab");
    assert_eq!(
        en["blocks"][1]["marks"],
        serde_json::json!([
            {"kind": "image", "start": 1, "end": 1, "image": 0, "alt": "*"}
        ]),
        "an inline image's src names its entry in another case"
    );
    assert_eq!(served_bytes(&state, "1").await, png(200));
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
        serde_json::json!([{"before": 1, "image": 0, "alt": "E"}]),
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
                    empties: false,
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

    /// Also has the hash's reads empty [`read`]'s cache at [`KEPT`] while
    /// it is held whole, as they would outside a test ([`kept_whole`]).
    fn emptying(self) -> Self {
        if let Some(read) = HELD_READS
            .0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&self.0)
        {
            read.empties = true;
        }
        self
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

/// [`read`] of `path`, keyed `sha256`, from `n` threads at once.
fn read_together(
    sha256: &str,
    path: &std::path::Path,
    n: usize,
) -> Vec<Result<Arc<ReadBook>, String>> {
    std::thread::scope(|scope| {
        let threads: Vec<_> = (0..n).map(|_| scope.spawn(|| read(sha256, path))).collect();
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

    let results = read_together(&sha256, &path, 4);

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

    let results = read_together(&sha256, &path, 4);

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
    taiyaku_read::test_support::epub(&tmp, "en.epub", &["Read again after it failed."]);
    let again = read(&sha256, &path).expect("a failed read is not kept, so the file reads again");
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
        let late = scope.spawn(|| read(&sha256, &path));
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
        assert!(read(&sha256, &path).is_err(), "the file does not read");
        assert_eq!(
            held.reads(),
            1,
            "this request is handed the held slot's error"
        );
        taiyaku_read::test_support::epub(&tmp, "en.epub", &["Read into a newer slot."]);
        let newer = read(&sha256, &path).expect("the next request reads the file again");
        held.release();
        assert!(
            late.join().expect("a read does not panic").is_err(),
            "the late request is handed the failed read"
        );

        let again = read(&sha256, &path).expect("the newer read is kept");
        assert!(
            Arc::ptr_eq(&again, &newer),
            "the late request took out its own slot only, not the newer one"
        );
        assert_eq!(held.reads(), 2, "the file was read once more, not twice");
    });
}

#[test]
fn a_read_that_fails_with_the_cache_full_empties_nothing_and_a_book_read_then_empties_the_rest() {
    // Held whole and alone, so no other test's read empties the cache and no
    // test holding it whole runs while this one's reads empty it; the file
    // that fails and the book read after it are let empty it, as outside a
    // test.
    let _whole = KeptWhole::alone();
    let tmp = crate::test_support::Fixture::new("book-read-fails-full");
    let book = |name: &str, text: &str| {
        let path = taiyaku_read::test_support::epub(&tmp, name, &[text]);
        (crate::test_support::sha256_of(&path), path)
    };
    let (kept_sha, kept) = book("kept.epub", "Kept while another fails.");
    let kept_reads = HeldReads::of(&kept_sha, 1);
    read(&kept_sha, &kept).expect("the book reads");
    for n in 1..KEPT {
        let (sha256, path) = book(
            &format!("{n}.epub"),
            &format!("Book {n} of the full cache."),
        );
        read(&sha256, &path).expect("each book reads");
    }

    let broken = tmp.join("broken.epub");
    std::fs::write(&broken, b"no zip: a read that fails with the cache full").unwrap();
    let broken_sha = crate::test_support::sha256_of(&broken);
    let _broken_reads = HeldReads::of(&broken_sha, 1).emptying();
    assert!(
        read(&broken_sha, &broken).is_err(),
        "the file does not read"
    );
    read(&kept_sha, &kept).expect("the book reads");
    assert_eq!(
        kept_reads.reads(),
        1,
        "a read that fails with the cache full leaves the books in it"
    );

    let (next_sha, next) = book("next.epub", "Read into the full cache.");
    let next_reads = HeldReads::of(&next_sha, 1).emptying();
    read(&next_sha, &next).expect("the book reads");
    read(&next_sha, &next).expect("the book reads");
    assert_eq!(
        next_reads.reads(),
        1,
        "a book read into the full cache is kept"
    );
    read(&kept_sha, &kept).expect("the book reads");
    assert_eq!(
        kept_reads.reads(),
        2,
        "a book read into the full cache empties it of every other book"
    );
}

/// Reads [`KEPT`] books into `cache` through [`read_in`], the last let empty
/// it as outside a test ([`HeldReads::emptying`]), then the first again, and
/// gives how many times the first was read. `label` is in each book's text,
/// so two tests' books never share a hash, which [`HeldReads`] holds them by.
fn first_of_kept_books_reads(
    dir: &std::path::Path,
    cache: &Mutex<HashMap<(String, std::path::PathBuf), Slot>>,
    label: &str,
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
    read_in(cache, &first_sha, &first).expect("the book reads");
    for n in 2..KEPT {
        let (sha256, path) = book(n);
        read_in(cache, &sha256, &path).expect("each book reads");
    }
    let (last_sha, last) = book(KEPT);
    let _last_reads = HeldReads::of(&last_sha, 1).emptying();
    read_in(cache, &last_sha, &last).expect("the book reads");
    read_in(cache, &first_sha, &first).expect("the book reads");
    first_reads.reads()
}

#[test]
fn a_cache_holding_kept_books_empties_none_of_them() {
    let tmp = crate::test_support::Fixture::new("book-read-kept");
    let cache = Mutex::default();
    assert_eq!(
        first_of_kept_books_reads(&tmp, &cache, "all kept"),
        1,
        "a cache of KEPT books empties none of them"
    );
}

#[test]
fn a_failed_read_still_in_the_cache_is_not_counted_among_its_books() {
    let tmp = crate::test_support::Fixture::new("book-read-kept-beside-a-failure");
    let cache = Mutex::default();
    let broken = tmp.join("broken.epub");
    std::fs::write(&broken, b"no zip: a failed read beside KEPT books").unwrap();
    let broken_sha = crate::test_support::sha256_of(&broken);
    std::thread::scope(|scope| {
        // Dropped before the scope joins its threads, a failure included, so
        // the held request is let go and the run does not wait on it.
        let held = HeldReads::of(&broken_sha, 1).holding_failure();
        let failing = scope.spawn(|| read_in(&cache, &broken_sha, &broken));
        let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while held.failures() < 1 {
            assert!(
                std::time::Instant::now() < until,
                "the failed read was never handed to its request"
            );
            std::thread::sleep(std::time::Duration::from_millis(5));
        }

        // The failed read's slot stays in the cache while its request is
        // held, so the books are read in beside it.
        assert_eq!(
            first_of_kept_books_reads(&tmp, &cache, "beside a failure"),
            1,
            "a failed read still in the cache is not counted among its books"
        );
        held.release();
        assert!(
            failing.join().expect("a read does not panic").is_err(),
            "the file does not read"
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
        let reading_gone = scope.spawn(|| read(&sha256, &gone));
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
        let there_read = read(&sha256, &there).expect("the copy still there reads");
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
    std::thread::scope(|scope| {
        // Dropped before the scope joins its threads, a failure included, so
        // the held read is let go and the run does not wait on it.
        let held = HeldReads::of(&a_sha, 2);
        let reading_a = scope.spawn(|| read(&a_sha, &a));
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
            let _ = sent.send(read(&b_sha, &b));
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
    let cache = Mutex::default();
    let (en, fr) = (blocks(&["One.", "Two."]), blocks(&["Un.", "Deux."]));
    let align = || aligned_in(&cache, ("together-en", &en), ("together-fr", &fr), &[]);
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
    let cache = Mutex::default();
    let (en, fr) = (blocks(&["Held while it aligns."]), blocks(&["Tenu."]));
    let (de, it) = (blocks(&["Aligned beside it."]), blocks(&["Accanto."]));
    std::thread::scope(|scope| {
        // Dropped before the scope joins its threads, a failure included, so
        // the held alignment is let go and the run does not wait on it.
        let held = HeldAlignments::of("apart-en", 2);
        let first = scope.spawn(|| aligned_in(&cache, ("apart-en", &en), ("apart-fr", &fr), &[]));
        wait_until(|| held.alignments() == 1, "the first alignment never began");

        let (sent, got) = std::sync::mpsc::channel();
        let (cache, de, it) = (&cache, &de, &it);
        // A send after the test gave up goes nowhere, and is no failure of
        // its own.
        scope.spawn(move || {
            let _ = sent.send(aligned_in(cache, ("apart-de", de), ("apart-it", it), &[]));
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
fn an_alignment_still_running_stays_in_the_cache_while_others_empty_it() {
    let cache = Mutex::default();
    let (en, fr) = (
        blocks(&["Aligned while others pass."]),
        blocks(&["Aligné."]),
    );
    let align = || aligned_in(&cache, ("running-en", &en), ("running-fr", &fr), &[]);
    std::thread::scope(|scope| {
        // Held until released: three callers are wanted, and two come.
        let held = HeldAlignments::of("running-en", 3);
        let first = scope.spawn(align);
        wait_until(|| held.alignments() == 1, "the first alignment never began");

        // Enough other pairs to cross `KEPT` while the first is running.
        for n in 0..=KEPT {
            aligned_in(
                &cache,
                (&format!("passing-{n}"), &en),
                ("running-fr", &fr),
                &[],
            );
        }
        let (finished, running) = {
            let cached = cache.lock().unwrap();
            let finished = cached.values().filter(|kept| kept.get().is_some()).count();
            let key = (
                "running-en".to_string(),
                "running-fr".to_string(),
                Vec::new(),
            );
            (
                finished,
                cached.get(&key).is_some_and(|kept| kept.get().is_none()),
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
            "a request after the cache emptied waits on the alignment still running"
        );
        assert!(
            Arc::ptr_eq(&first, &second),
            "each is handed the one alignment"
        );
        assert!(running, "the alignment still running is in the cache");
        assert_eq!(
            finished, 1,
            "past KEPT, only the newest finished alignment stays"
        );
    });
}

#[test]
fn an_empty_slot_a_panicked_alignment_leaves_goes_when_the_cache_empties() {
    let cache = Mutex::default();
    let (en, fr) = (blocks(&["Panics while it aligns."]), blocks(&["Panique."]));
    let key = ("orphan-en".to_string(), "orphan-fr".to_string(), Vec::new());
    let held = HeldAlignments::of("orphan-en", 0);
    held.panic_once();
    let panicked = std::thread::scope(|scope| {
        scope
            .spawn(|| aligned_in(&cache, ("orphan-en", &en), ("orphan-fr", &fr), &[]))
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
            (&format!("orphan-passing-{n}"), &en),
            ("orphan-fr", &fr),
            &[],
        );
    }
    assert!(
        !cache.lock().unwrap().contains_key(&key),
        "an empty slot no request holds goes when the cache empties"
    );
}

#[test]
fn an_alignment_is_kept_apart_by_its_second_file() {
    let cache = Mutex::default();
    let en = blocks(&["One.", "Two.", "Three."]);
    let fr = blocks(&["Un et deux.", "Trois."]);
    let de = blocks(&["Eins.", "Zwei.", "Drei."]);
    let (en, fr, de) = (
        ("partner-en", en.as_slice()),
        ("partner-fr", fr.as_slice()),
        ("partner-de", de.as_slice()),
    );
    let held = HeldAlignments::of("partner-en", 0);

    let to_fr = aligned_in(&cache, en, fr, &[]);
    let to_de = aligned_in(&cache, en, de, &[]);
    assert_eq!(
        held.alignments(),
        2,
        "the first file with another second file is aligned on its own"
    );
    let ends = |found: &Found| found.blocks.last().map(|l| (l.a.end, l.b.end));
    assert_eq!(ends(&to_fr), Some((3, 2)), "{:?}", to_fr.blocks);
    assert_eq!(ends(&to_de), Some((3, 3)), "{:?}", to_de.blocks);

    assert!(Arc::ptr_eq(&aligned_in(&cache, en, fr, &[]), &to_fr));
    assert!(Arc::ptr_eq(&aligned_in(&cache, en, de, &[]), &to_de));
    assert_eq!(held.alignments(), 2, "each key is aligned once");
}

#[test]
fn an_alignment_is_kept_apart_by_its_pins_and_by_which_file_comes_first() {
    let cache = Mutex::default();
    let en = blocks(&["One.", "Two.", "Three."]);
    let fr = blocks(&["Un et deux.", "Trois."]);
    let (en, fr) = (("keys-en", en.as_slice()), ("keys-fr", fr.as_slice()));
    let (en_held, fr_held) = (
        HeldAlignments::of("keys-en", 0),
        HeldAlignments::of("keys-fr", 0),
    );

    let plain = aligned_in(&cache, en, fr, &[]);
    let pinned = aligned_in(&cache, en, fr, &[(1, 1)]);
    let reversed = aligned_in(&cache, fr, en, &[]);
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

    assert!(Arc::ptr_eq(&aligned_in(&cache, en, fr, &[]), &plain));
    assert!(Arc::ptr_eq(&aligned_in(&cache, en, fr, &[(1, 1)]), &pinned));
    assert!(Arc::ptr_eq(&aligned_in(&cache, fr, en, &[]), &reversed));
    assert_eq!(
        (en_held.alignments(), fr_held.alignments()),
        (2, 1),
        "each key is aligned once"
    );
}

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
