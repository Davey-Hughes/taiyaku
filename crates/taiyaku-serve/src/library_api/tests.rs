use crate::test_support;
use taiyaku_library::account::Access;
// Shared through `test_support` rather than copied: `get_json`'s panic is
// load-bearing (see its own doc comment), and two copies would be two places to
// forget it. `get` sends no credential of its own — the fixture's router
// injects one — which is what lets a *reader* fixture answer as a reader
// through the very same helper.
use crate::test_support::{get, get_json};
use tower::ServiceExt as _;

mod checked_marks;

/// The same request with no credentials at all.
///
/// **Takes a bare router deliberately.** `test_support::router_over_a_library`
/// wraps its router in `authenticating`, which injects the fixture's
/// credentials into every request — so a request sent through it is never
/// anonymous, whatever headers the caller omits. Callers must build the router
/// with `crate::build_router` directly.
async fn get_anonymous(
    router: &axum::Router,
    path: &str,
) -> axum::http::Response<axum::body::Body> {
    router
        .clone()
        .oneshot(
            axum::http::Request::builder()
                .uri(path)
                .body(axum::body::Body::empty())
                .unwrap(),
        )
        .await
        .unwrap()
}

/// Every browse route refuses an anonymous request, and refuses it **without a
/// challenge header**.
///
/// The workspace already has `every_route_refuses_an_anonymous_request`, which
/// walks both route lists and derives its own count — this is about the
/// *shape* of the refusal, which spec A2 §4 fixes: no `WWW-Authenticate`,
/// because that header makes the browser raise its own credential dialog
/// instead of the reader's login screen.
#[tokio::test]
async fn the_browse_routes_refuse_anonymously_without_a_challenge_header() {
    let (_authenticated, state, _fixture) = test_support::router_over_a_library().await;
    // The guard as it really is, with nothing injecting credentials.
    let router = crate::build_router(state);
    for path in [
        "/api/library/home",
        "/api/library/series",
        "/api/library/series/1",
        "/api/library/series/1/cover",
        "/api/library/works/w",
        "/api/library/search?q=x",
        "/api/library/status",
    ] {
        let response = get_anonymous(&router, path).await;
        assert_eq!(
            response.status(),
            axum::http::StatusCode::UNAUTHORIZED,
            "{path} answered anonymously"
        );
        assert!(
            !response
                .headers()
                .contains_key(axum::http::header::WWW_AUTHENTICATE),
            "{path} challenged the browser"
        );
    }
}

/// The fixture library holds one **imported** work, so it exercises spec C1
/// §5.4's unfiled bucket rather than the series grid.
#[tokio::test]
async fn the_grid_carries_an_imported_work_in_the_unfiled_bucket() {
    let (router, _state, _fixture) = test_support::router_over_a_library().await;
    let body = get_json(&router, "/api/library/series").await;

    assert_eq!(
        body["series"].as_array().expect("series").len(),
        0,
        "an import creates no series"
    );
    let unfiled = body["unfiled"].as_array().expect("unfiled");
    assert_eq!(unfiled.len(), 1, "the imported work is unfiled");
    assert_eq!(unfiled[0]["title"], "W");
    assert_eq!(
        unfiled[0]["editions"].as_array().expect("editions").len(),
        1
    );
}

/// Every work a library route sends says whether this reader has started it,
/// so the `Unread` chip can ask it of a work in no series as it asks a
/// series' `unread`.
#[tokio::test]
async fn every_work_answer_says_whether_it_is_unread() {
    let (series_router, series_state, _series_fixture) =
        test_support::router_over_a_scanned_work_in_a_series();
    let series_id: i64 = series_state
        .library
        .conn()
        .query_row("SELECT id FROM series", [], |row| row.get(0))
        .expect("the one series");
    let page = get_json(&series_router, &format!("/api/library/series/{series_id}")).await;
    let works = page["works"].as_array().expect("works");
    assert!(!works.is_empty(), "the series page lists its work: {page}");
    for work in works {
        assert!(work["unread"].is_boolean(), "a series page's work: {work}");
    }

    let (router, state, _fixture) = test_support::router_over_a_library().await;
    let grid = get_json(&router, "/api/library/series").await;
    assert_eq!(
        grid["unfiled"][0]["unread"], true,
        "no position yet: {grid}"
    );

    {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             SELECT 1, id, 'raw', 3, '2026-12-02T00:00:00Z' FROM work LIMIT 1",
            [],
        )
        .expect("records a position");
    }
    let grid = get_json(&router, "/api/library/series").await;
    assert_eq!(
        grid["unfiled"][0]["unread"], false,
        "the reader has started it: {grid}"
    );
}

/// An imported work is filed in no series, and the answer says so with
/// `null` rather than by leaving the key out, which the client's type does not
/// allow (spec C1 §5.4).
#[tokio::test]
async fn an_unfiled_work_is_served_with_a_null_series() {
    let (router, state, _fixture) = test_support::router_over_a_library().await;
    let slug = state.works.snapshot()[0].id.clone();
    let body = get_json(&router, &format!("/api/library/works/{slug}")).await;
    assert_eq!(body.get("series"), Some(&serde_json::Value::Null));
}

#[tokio::test]
async fn one_work_is_served_by_slug_and_a_missing_one_is_a_404() {
    let (router, state, _fixture) = test_support::router_over_a_library().await;
    let slug = state.works.snapshot()[0].id.clone();
    {
        // O73: `EditionCard::missing` has to reach the client or
        // nothing can render it. `browse::missing_by_edition` counts a member
        // missing once it has a root but no matching `scan_entry` row — the
        // state `scan::forget_unseen` leaves behind — so giving the fixture's
        // one member a root and no `scan_entry` at all reproduces that
        // without running a second scan just to remove one row.
        let conn = state.library.conn();
        test_support::plant_root(&conn, 1, "/library/w");
        conn.execute("UPDATE member SET root_id = 1", [])
            .expect("files the member under it");
    }

    {
        // Numbered 41 and titled apart from its `sort_title`, so the work's id
        // or the scanned name in the answer fails the assertion below.
        let conn = state.library.conn();
        conn.execute_batch(
            "INSERT INTO series (id, sort_title) VALUES (41, 'Scanned Name');
             INSERT INTO series_title (series_id, title, kind, is_primary)
                  VALUES (41, 'Shown Title', 'english', 1);
             UPDATE work SET series_id = 41;",
        )
        .expect("files the work under a series");
    }

    let body = get_json(&router, &format!("/api/library/works/{slug}")).await;
    assert_eq!(body["slug"], slug);
    assert_eq!(body["title"], "W");
    assert_ne!(
        body["id"], 41,
        "the series must be numbered apart from the work"
    );
    assert_eq!(
        body["series"],
        serde_json::json!({"id": 41, "title": "Shown Title"}),
        "the series the reader links to"
    );
    assert_eq!(
        body["editions"][0]["missing"], 1,
        "the count `browse` computes must reach the client — nothing else \
         forwards it"
    );

    let missing = get(&router, "/api/library/works/no-such-work").await;
    assert_eq!(missing.status(), axum::http::StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn the_home_lists_are_present_and_empty_for_a_reader_who_has_read_nothing() {
    let (router, _state, _fixture) = test_support::router_over_a_library().await;
    let body = get_json(&router, "/api/library/home").await;

    assert_eq!(body["continuing"].as_array().expect("continuing").len(), 0);
    assert_eq!(body["read"].as_array().expect("read").len(), 0);
    assert_eq!(
        body["added"].as_array().expect("added").len(),
        1,
        "the one work is newly added"
    );
}

/// Spec C1 §8: the empty state names what was searched, so a reader can tell
/// "no matches" from "the box didn't hold what I thought it did".
#[tokio::test]
async fn a_search_echoes_the_query_back_so_an_empty_result_can_name_it() {
    let (router, _state, _fixture) = test_support::router_over_a_library().await;

    let hit = get_json(&router, "/api/library/search?q=W").await;
    assert_eq!(hit["query"], "W");
    assert_eq!(
        hit["unfiled"].as_array().expect("unfiled").len(),
        1,
        "the imported work is found by its own title"
    );

    // Not a tokeniser miss: three characters is `TRIGRAM_MIN` exactly, so
    // this goes through the trigram index, which segments CJK fine since
    // migration 8. It misses because this fixture holds no Japanese title —
    // what this half pins is that a non-ASCII `query` round-trips through the
    // URL and back out into the echoed empty state, not any search failure.
    let miss = get_json(&router, "/api/library/search?q=%E4%BA%94%E7%AD%89%E5%88%86").await;
    assert_eq!(miss["query"], "五等分");
    assert_eq!(miss["series"].as_array().expect("series").len(), 0);
    assert_eq!(miss["unfiled"].as_array().expect("unfiled").len(), 0);
}

/// A missing `?q=` is an empty search, not a 400 — the search screen loads
/// before anybody has typed.
#[tokio::test]
async fn a_search_with_no_query_is_empty_rather_than_a_refusal() {
    let (router, _state, _fixture) = test_support::router_over_a_library().await;
    let body = get_json(&router, "/api/library/search").await;
    assert_eq!(body["query"], "");
    assert_eq!(body["series"].as_array().expect("series").len(), 0);
}

/// The cover redirects to the thumbnail route rather than growing a second
/// cover pipeline beside `cover.rs`.
#[tokio::test]
async fn a_series_cover_redirects_to_the_existing_thumbnail_route() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let series_id: i64 = {
        let conn = state.library.conn();
        conn.query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
            .expect("reads the series")
    };

    let response = get(&router, &format!("/api/library/series/{series_id}/cover")).await;
    assert_eq!(
        response.status(),
        axum::http::StatusCode::TEMPORARY_REDIRECT
    );
    let location = response
        .headers()
        .get(axum::http::header::LOCATION)
        .expect("a Location header")
        .to_str()
        .expect("ascii");
    assert!(
        location.starts_with("/api/works/") && location.ends_with("/pages/0/thumb"),
        "points at the thumb route: {location}"
    );
}

/// O262: a slug and an edition key outside ASCII reach the redirect's
/// `Location` percent-encoded, so the header is ASCII and the thumbnail route
/// answers the address it names. The volume is v01, the lowest one
/// `browse::cover_work` falls back to.
///
/// Read with `to_str()` and compared whole: a header carrying a raw `è` fails
/// `to_str()`, and one the response refused fails the status.
#[tokio::test]
async fn a_series_cover_redirect_encodes_a_slug_and_an_edition_key_outside_ascii() {
    let (router, state, _fixture) =
        test_support::router_over_two_scanned_volumes_with_a_non_ascii_title();
    let series_id: i64 = {
        let conn = state.library.conn();
        conn.query_row("SELECT series_id FROM work LIMIT 1", [], |row| row.get(0))
            .expect("reads the series")
    };

    let response = get(&router, &format!("/api/library/series/{series_id}/cover")).await;
    assert_eq!(
        response.status(),
        axum::http::StatusCode::TEMPORARY_REDIRECT
    );
    let location = response
        .headers()
        .get(axum::http::header::LOCATION)
        .expect("a Location header")
        .to_str()
        .expect("a Location of ASCII only, every other byte percent-encoded")
        .to_owned();
    assert_eq!(
        location,
        "/api/works/kabushikigaisha-magi-lumi%C3%A8re-v01/%C3%A9dition/pages/0/thumb"
    );

    let thumb = get(&router, &location).await;
    assert_eq!(
        thumb.status(),
        axum::http::StatusCode::OK,
        "the thumbnail route answers the address the redirect names"
    );
}

/// O133: a caller that says how large it will draw the cover is sent to the
/// tile route at that size, which serves page 0 there — not to the page route,
/// which refuses an account without `can_stream`. A `w` that is not one of the
/// cover sizes, or not a number, keeps the tile, and is not refused.
#[tokio::test]
async fn a_series_cover_asked_for_a_cover_size_redirects_to_the_tile_at_that_size() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let series_id: i64 = {
        let conn = state.library.conn();
        conn.query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
            .expect("reads the series")
    };

    for (w, ends) in [
        ("512", "/pages/0/thumb?w=512"),
        ("1", "/pages/0/thumb"),
        ("1000", "/pages/0/thumb"),
        ("abc", "/pages/0/thumb"),
        ("768&w=256", "/pages/0/thumb?w=768"),
    ] {
        let response = get(
            &router,
            &format!("/api/library/series/{series_id}/cover?w={w}"),
        )
        .await;
        assert_eq!(
            response.status(),
            axum::http::StatusCode::TEMPORARY_REDIRECT,
            "w={w}"
        );
        let location = response
            .headers()
            .get(axum::http::header::LOCATION)
            .expect("a Location header")
            .to_str()
            .expect("ascii");
        assert!(
            location.starts_with("/api/works/") && location.ends_with(ends),
            "w={w} points at {ends}: {location}"
        );
    }
}

/// A series this caller cannot see is a 404, the same answer as one that does
/// not exist — spec C1 §5.1, and the enumeration refusal this project applies
/// elsewhere.
#[tokio::test]
async fn a_series_that_does_not_exist_is_a_404() {
    let (router, _state, _fixture) = test_support::router_over_a_library().await;
    let response = get(&router, "/api/library/series/9999").await;
    assert_eq!(response.status(), axum::http::StatusCode::NOT_FOUND);
}

/// `/api/library/series/{id}`.
#[tokio::test]
async fn one_series_carries_the_series_and_its_works() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let (series_id, slug, key, sha256): (i64, String, String, String) = {
        let conn = state.library.conn();
        conn.query_row(
            "SELECT w.series_id, w.slug, e.key, m.sha256
               FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE m.pages > 0
              ORDER BY w.volume, w.id, e.key, m.ordinal LIMIT 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .expect("reads the series and its first page's member")
    };

    let body = get_json(&router, &format!("/api/library/series/{series_id}")).await;
    assert_eq!(body["series"]["id"], series_id);
    assert_eq!(body["series"]["title"], "Scanned");
    assert_eq!(
        body["series"]["cover"],
        format!(
            "/api/works/{slug}/{key}/pages/0/thumb?v={}",
            crate::cover::cover_version(&sha256, 0, None)
        )
    );

    let works = body["works"].as_array().expect("works");
    assert_eq!(works.len(), 1);
    assert_eq!(works[0]["title"], "Scanned");
    assert_eq!(works[0]["volume"], 1.0);
    assert_eq!(
        works[0]["editions"].as_array().expect("editions").len(),
        2,
        "both editions are visible to an unrestricted reader"
    );
}

/// The grid lists a real series, not only the unfiled bucket.
#[tokio::test]
async fn the_grid_lists_a_series_with_its_counts() {
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let body = get_json(&router, "/api/library/series").await;

    let series = body["series"].as_array().expect("series");
    assert_eq!(series.len(), 1);
    assert_eq!(series[0]["works"], 1);
    assert_eq!(series[0]["editions"], 2);
    assert_eq!(
        series[0]["aligned"], 1,
        "the fixture's work carries a solved edge"
    );
    assert_eq!(body["unfiled"].as_array().expect("unfiled").len(), 0);
}

/// Search reaches a scanned series through `series_fts`.
#[tokio::test]
async fn search_finds_a_scanned_series_through_the_api() {
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let body = get_json(&router, "/api/library/search?q=Scanned").await;
    assert_eq!(body["query"], "Scanned");
    assert_eq!(body["series"].as_array().expect("series").len(), 1);
}

/// A cover for a series that does not exist is a **404, not a 500** — a
/// difference between the two would be an enumeration oracle, since
/// `/series/{id}` already answers 404.
#[tokio::test]
async fn a_cover_for_a_series_that_does_not_exist_is_a_404_like_the_series_itself() {
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();

    let cover = get(&router, "/api/library/series/9999/cover").await;
    let series = get(&router, "/api/library/series/9999").await;
    assert_eq!(
        cover.status(),
        series.status(),
        "a missing series and its cover must be indistinguishable"
    );
    assert_eq!(cover.status(), axum::http::StatusCode::NOT_FOUND);
}

/// The home lists carry a work once a reader has a position on it.
#[tokio::test]
async fn home_carries_a_work_the_reader_has_started() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             SELECT 1, id, 'raw', 0, '2026-08-19T00:00:00Z' FROM work LIMIT 1",
            [],
        )
        .expect("records a position");
    }

    let body = get_json(&router, "/api/library/home").await;
    let continuing = body["continuing"].as_array().expect("continuing");
    assert_eq!(continuing.len(), 1, "the started work is being continued");
    assert_eq!(continuing[0]["title"], "Scanned");
    assert_eq!(continuing[0]["lastReadAt"], "2026-08-19T00:00:00Z");
    let slug = continuing[0]["slug"].as_str().expect("started work's slug");
    assert!(card_on(&body, "added", slug).get("lastReadAt").is_none());
    assert_eq!(body["read"].as_array().expect("read").len(), 0);
}

#[tokio::test]
async fn home_times_belong_to_the_reader_across_editions() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    {
        let conn = state.library.conn();
        conn.execute_batch(
            "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user');
             INSERT INTO progress (user_id, work_id, edition, slot, updated)
             SELECT 1, id, 'raw', 0, '2026-08-19T03:00:00+04:00' FROM work
             UNION ALL
             SELECT 1, id, 'en', 0, '2026-08-19T02:00:00+02:00' FROM work
             UNION ALL
             SELECT 2, id, 'raw', 1, '2026-08-20T00:00:00Z' FROM work;
             DELETE FROM edition WHERE key = 'en';",
        )
        .expect("saves both readers' places and retires en");
    }
    let home = get_json(&router, "/api/library/home").await;
    let continuing = home["continuing"].as_array().expect("continuing");
    assert_eq!(continuing.len(), 1);
    assert_eq!(continuing[0]["opens"], "raw");
    assert_eq!(continuing[0]["lastReadAt"], "2026-08-19T00:00:00Z");
    let slug = continuing[0]["slug"].as_str().expect("started work's slug");

    state
        .library
        .conn()
        .execute(
            "UPDATE progress SET updated = '2026-08-19T00:00:00Z'
             WHERE user_id = 1 AND edition = 'raw'",
            [],
        )
        .expect("ties the two saves in UTC");
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(
        card_on(&home, "continuing", slug)["lastReadAt"],
        "2026-08-19T00:00:00Z"
    );

    state
        .library
        .conn()
        .execute(
            "UPDATE progress SET updated = '2026-08-18T23:00:00Z'
             WHERE user_id = 1 AND edition = 'raw'",
            [],
        )
        .expect("dates the visible save before both imported saves");
    let mut imported_times = Vec::new();
    for time in ["2026-08-19t01:00:00Z", "2026-08-19  02:00:00+02:00"] {
        state
            .library
            .conn()
            .execute(
                "UPDATE progress SET updated = ?1 WHERE user_id = 1 AND edition = 'en'",
                [time],
            )
            .expect("records the newer import's time");
        let home = get_json(&router, "/api/library/home").await;
        imported_times.push(card_on(&home, "continuing", slug)["lastReadAt"].clone());
    }
    assert_eq!(
        imported_times,
        ["2026-08-19T01:00:00Z", "2026-08-19T00:00:00Z"],
        "latest saved times with lowercase t and repeated spaces"
    );

    state
        .library
        .conn()
        .execute_batch(
            "UPDATE progress SET updated = '2024-02-29 03:04' WHERE user_id = 1 AND edition = 'raw';
             UPDATE progress SET updated = 'now' WHERE user_id = 1 AND edition = 'en';",
        )
        .expect("saves a dated visible place and an undated retired place");
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(
        card_on(&home, "continuing", slug)["lastReadAt"],
        "2024-02-29T03:04:00Z",
        "only dated saves can supply a reading time"
    );
}

#[tokio::test]
async fn home_omits_times_that_do_not_name_a_saved_date_and_time() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    for time in [
        "now",
        "2026-08-19",
        "12:34:56",
        "2461271.5",
        "2026-02-29T12:00:00Z",
        "2026-08-19T24:00:00Z",
        "2026-08-19T00:00:00Z\0junk",
        "2026-08-19T00:00:00Z junk",
        "2026-08-19_T00:00:00Z",
        "2026-08-19tt02:00:00+02:00",
        "2026-08-19TT02:00:00+02:00",
        "2026-08-19tT02:00:00+02:00",
        "2026-08-19Tt02:00:00+02:00",
        "2026-08-19 T02:00:00+02:00",
        "2026-08-19t 02:00:00+02:00",
        "2026-08-1902:00:00+02:00",
        "unreadable",
    ] {
        state
            .library
            .conn()
            .execute(
                "INSERT INTO progress (user_id, work_id, edition, slot, updated)
                 SELECT 1, id, 'raw', 0, ?1 FROM work WHERE true
                 ON CONFLICT (user_id, work_id, edition) DO UPDATE SET updated = excluded.updated",
                [time],
            )
            .expect("records a position with an invalid time");
        let home = get_json(&router, "/api/library/home").await;
        let continuing = home["continuing"].as_array().expect("continuing");
        assert_eq!(continuing.len(), 1);
        assert_eq!(continuing[0]["title"], "Scanned");
        assert!(
            continuing[0].get("lastReadAt").is_none(),
            "{time:?} is not a saved date and time: {}",
            continuing[0]["lastReadAt"]
        );
    }
}

/// Saves `slot` of `edition` on work `slug` through `router`, as a reader's
/// `PUT /api/works/{work}/progress` does, numbered as the sidecar it is sent.
async fn put_position(router: &axum::Router, slug: &str, edition: &str, slot: u32) {
    put_progress_body(
        router,
        slug,
        serde_json::json!({"edition": edition, "slot": slot}),
    )
    .await;
}

async fn put_progress_body(router: &axum::Router, slug: &str, body: serde_json::Value) {
    let response = test_support::send_json(
        router,
        axum::http::Method::PUT,
        &format!("/api/works/{slug}/progress"),
        &body,
    )
    .await;
    assert_eq!(
        response.status(),
        axum::http::StatusCode::NO_CONTENT,
        "saves {body} on {slug}"
    );
}

/// The slugs on `home`'s `strip`, in its order.
fn slugs_on(home: &serde_json::Value, strip: &str) -> Vec<String> {
    home[strip]
        .as_array()
        .unwrap_or_else(|| panic!("a strip {strip}: {home}"))
        .iter()
        .map(|card| card["slug"].as_str().expect("a slug").to_string())
        .collect()
}

/// The card of `slug` on `home`'s `strip`.
fn card_on<'a>(home: &'a serde_json::Value, strip: &str, slug: &str) -> &'a serde_json::Value {
    home[strip]
        .as_array()
        .and_then(|cards| cards.iter().find(|card| card["slug"] == slug))
        .unwrap_or_else(|| panic!("{slug} on {strip}: {home}"))
}

#[tokio::test]
async fn an_observed_book_end_leaves_continue_until_the_reader_moves_back() {
    let tmp = test_support::Fixture::new("book-last-and-previous-block");
    let (state, slug) = test_support::one_book(&tmp, &["One.", "Two.", "Three."]);
    let router = test_support::authenticating(crate::build_router(state.clone()), &state.library);
    let book = get_json(&router, &format!("/api/works/{slug}/book")).await;
    assert_eq!(
        book["editions"]["raw"]["blocks"]
            .as_array()
            .expect("blocks")
            .len(),
        3
    );
    let digest: String = state
        .library
        .conn()
        .query_row("SELECT sha256 FROM member", [], |row| row.get(0))
        .expect("the scanned EPUB's digest");
    let revision = taiyaku_library::EndObservation::epub_revision(&digest, 3);
    put_progress_body(
        &router,
        &slug,
        serde_json::json!({
            "edition": "raw", "slot": 2, "end": {"kind": "epub", "revision": revision}
        }),
    )
    .await;
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "read"), std::slice::from_ref(&slug));
    assert!(slugs_on(&home, "continuing").is_empty());

    put_position(&router, &slug, "raw", 1).await;
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&slug));
    assert!(slugs_on(&home, "read").is_empty());
}

#[tokio::test]
async fn a_one_block_book_finishes_only_with_current_end_evidence() {
    let tmp = test_support::Fixture::new("book-last-block");
    let (state, slug) = test_support::one_book(&tmp, &["One block."]);
    let router = test_support::authenticating(crate::build_router(state.clone()), &state.library);
    let book = get_json(&router, &format!("/api/works/{slug}/book")).await;
    let editions: Vec<_> = book["editions"]
        .as_object()
        .unwrap_or_else(|| panic!("the book's editions: {book}"))
        .iter()
        .collect();
    let [(edition, sent)] = <[_; 1]>::try_from(editions)
        .unwrap_or_else(|editions| panic!("the fixture: one edition, not {}", editions.len()));
    assert_eq!(sent["blocks"].as_array().expect("its blocks").len(), 1);
    let digest: String = state
        .library
        .conn()
        .query_row("SELECT sha256 FROM member", [], |row| row.get(0))
        .expect("the scanned EPUB's digest");
    let revision = taiyaku_library::EndObservation::epub_revision(&digest, 1);
    let end = serde_json::json!({"kind": "epub", "revision": revision});
    let comic = serde_json::json!({"kind": "comic", "at": {"sha256": digest, "nth": 0, "page": 0}});
    let unknown = serde_json::json!({"kind": "future"});
    let path = format!("/api/works/{slug}/progress");

    for (claim, finishes) in [
        (None, false),
        (Some(&end), true),
        (None, false),
        (Some(&comic), false),
        (Some(&end), true),
        (Some(&unknown), false),
        (Some(&end), true),
    ] {
        let mut body = serde_json::json!({"edition": edition, "slot": 0});
        if let Some(claim) = claim {
            body["end"] = claim.clone();
        }
        put_progress_body(&router, &slug, body).await;
        let stored: Option<String> = state
            .library
            .conn()
            .query_row("SELECT end_observation FROM progress", [], |row| row.get(0))
            .expect("the winning write");
        assert_eq!(stored.is_some(), finishes, "{claim:?}: persisted evidence");
        let progress = get_json(&router, &path).await;
        let position = &progress["positions"][0];
        assert_eq!(position["slot"], 0);
        assert_eq!(position.get("end"), finishes.then_some(&end), "{claim:?}");
        let home = get_json(&router, "/api/library/home").await;
        let (strip, other) = if finishes {
            ("read", "continuing")
        } else {
            ("continuing", "read")
        };
        assert_eq!(
            slugs_on(&home, strip),
            std::slice::from_ref(&slug),
            "{claim:?}"
        );
        assert!(slugs_on(&home, other).is_empty(), "{claim:?}");
    }

    let tree = tmp.join("tree");
    let _ = taiyaku_read::test_support::epub(
        &tree.join("Book"),
        "Book v01.epub",
        &["A replacement block."],
    );
    {
        let conn = state.library.conn();
        let root = taiyaku_library::scan::roots(&conn)
            .expect("roots")
            .remove(0);
        taiyaku_library::scan::scan_root(&conn, &root).expect("rescans");
        taiyaku_library::derive::derive(&conn).expect("derives the replacement");
        let (new_digest, pages): (String, u32) = conn
            .query_row("SELECT sha256, pages FROM member", [], |row| {
                Ok((row.get(0)?, row.get(1)?))
            })
            .expect("the replacement member");
        assert_ne!(new_digest, digest);
        assert_eq!(pages, 1, "the replacement has the same block count");
    }
    // Deliberately keep the old registry: evidence is checked against the
    // current catalog even when the route still uses the old numbering.
    let progress = get_json(&router, &path).await;
    assert_eq!(progress["positions"][0]["slot"], 0);
    assert!(progress["positions"][0].get("end").is_none());
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&slug));
    assert!(slugs_on(&home, "read").is_empty());
    put_progress_body(
        &router,
        &slug,
        serde_json::json!({"edition": edition, "slot": 0, "end": end}),
    )
    .await;
    let stored: Option<String> = state
        .library
        .conn()
        .query_row("SELECT end_observation FROM progress", [], |row| row.get(0))
        .expect("the stale save still wrote");
    assert!(stored.is_none(), "a stale PUT must not store evidence");
}

#[tokio::test]
async fn an_imported_epub_end_survives_a_hidden_resume_anchor() {
    use taiyaku_library::{migrate, scan, state};

    let tmp = test_support::Fixture::new("book-end-hidden-resume");
    let (serve, slug) = test_support::one_book(&tmp, &["One.", "Two."]);
    let hidden_root = tmp.join("hidden");
    let hidden = hidden_root.join("Comic");
    test_support::write_pages(&hidden, 1);
    let hidden_digest = taiyaku_read::member_digest(&hidden).expect("the hidden member's digest");
    let (end, visible_digest) = {
        let conn = serve.library.conn();
        let (work, edition, book_root, digest): (i64, i64, i64, String) = conn
            .query_row(
                "SELECT e.work_id, e.id, m.root_id, m.sha256
                   FROM edition e JOIN member m ON m.edition_id = e.id",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .expect("the sole scanned EPUB");
        let root = scan::add_root(&conn, &hidden_root).expect("adds the hidden root");
        scan::scan_root(&conn, &root).expect("scans the hidden member");
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
             VALUES (?1, 1, ?2, ?3, 1, ?4)",
            rusqlite::params![
                edition,
                hidden.to_str().expect("path"),
                hidden_digest,
                root.id
            ],
        )
        .expect("the new layout has the hidden member after the book");
        test_support::grant_root(&conn, book_root);
        let end = serde_json::json!({
            "kind": "epub",
            "revision": taiyaku_library::EndObservation::epub_revision(&digest, 2),
        });
        // The document's slot 2 names the last block in a layout with
        // the hidden member first. EPUB import preserves that slot number.
        std::fs::write(
            tmp.join("taiyaku.progress.json"),
            serde_json::json!({
                "taiyaku_progress": 2,
                "positions": [{"edition": "raw", "slot": 2, "updated": "2026-08-02 09:00:00", "end": end}],
            }).to_string(),
        )
        .expect("writes the portable progress document");
        let imported =
            migrate::work(&conn, work, 1, &tmp.join("taiyaku.json")).expect("imports progress");
        assert_eq!(imported.progress, Some(migrate::ProgressOutcome::Applied));
        let saved = state::progress_anchored_in(&conn, work, 1, state::Numbering::Store)
            .expect("reads the imported anchor");
        assert_eq!(saved[0].slot, 2);
        assert_eq!(
            saved[0].at.as_ref().expect("stored anchor").sha256,
            hidden_digest
        );
        (end, digest)
    };
    let works = crate::works::from_library(&serve.library).expect("projects the reordered edition");
    let (router, _) =
        test_support::router_over(serve.library.clone(), crate::Works::fixed(works), &tmp);
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "read"), std::slice::from_ref(&slug));
    assert!(slugs_on(&home, "continuing").is_empty());

    let progress = get_json(&router, &format!("/api/works/{slug}/progress")).await;
    let position = &progress["positions"][0];
    assert_eq!(
        position["slot"], 1,
        "resume falls back to the last visible block"
    );
    assert_eq!(
        position["at"]["sha256"], visible_digest,
        "sends the visible anchor"
    );
    assert_eq!(
        position["end"], end,
        "the visible book revision is still current"
    );
}

async fn put_comic_end(
    router: &axum::Router,
    slug: &str,
    edition: &str,
    slot: u32,
    at: &taiyaku_core::MemberPage,
) {
    put_progress_body(
        router,
        slug,
        serde_json::json!({
            "edition": edition, "slot": slot, "at": at, "end": {"kind": "comic", "at": at}
        }),
    )
    .await;
}

#[tokio::test]
async fn comic_progress_after_a_spread_edit_follows_the_page_and_half() {
    let (_router, state, fixture, [slug, next]) = two_volumes_of_two_editions();
    let library = &state.library;
    let (work, mut doc) = {
        let conn = library.conn();
        let work = conn
            .query_row("SELECT id FROM work WHERE slug = ?1", [&slug], |row| {
                row.get(0)
            })
            .expect("the source work");
        (
            work,
            taiyaku_library::project::sidecar(&conn, work).expect("projects"),
        )
    };
    let source = fixture.path().join("hub/Series/Series - v01/taiyaku.json");
    doc.editions.get_mut("en").expect("hub").credits = vec![3];
    let edit_spreads = |doc: &mut taiyaku_core::Sidecar, spreads: &[u32]| {
        doc.editions.get_mut("en").expect("hub").spreads = spreads.to_vec();
        std::fs::write(&source, doc.to_json()).expect("edits the sidecar");
        let id = taiyaku_library::import::reimport(&library.conn(), doc, &source)
            .expect("reimports")
            .0;
        assert_eq!(id, work);
        let works = crate::works::from_library(library).expect("projects the new registry");
        test_support::router_over(library.clone(), crate::Works::fixed(works), &fixture).0
    };
    let path = format!("/api/works/{slug}/progress");
    let router = edit_spreads(&mut doc, &[0]);
    let early = doc.editions["en"]
        .member_page(3, doc.work.reading)
        .expect("the whole penultimate page");
    put_comic_end(&router, &slug, "en", 3, &early).await;
    let router = edit_spreads(&mut doc, &[]);
    let raw_slot: u32 = library
        .conn()
        .query_row(
            "SELECT slot FROM progress WHERE work_id = ?1",
            [work],
            |row| row.get(0),
        )
        .expect("the slot saved before the edit");
    assert_eq!(raw_slot, 3, "the raw slot now coincides with the end");
    let saved = get_json(&router, &path).await;
    assert_eq!(
        saved["positions"][0]["slot"], 2,
        "the anchor still names the penultimate page"
    );
    assert!(saved["positions"][0].get("end").is_none());
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&slug));
    assert!(slugs_on(&home, "read").is_empty());

    let terminal = doc.editions["en"]
        .member_page(3, doc.work.reading)
        .expect("the terminal credit");
    put_comic_end(&router, &slug, "en", 3, &terminal).await;
    let router = edit_spreads(&mut doc, &[0]);
    let saved = get_json(&router, &path).await;
    assert_eq!(
        saved["positions"][0]["slot"], 4,
        "the same terminal page moved"
    );
    assert_eq!(
        saved["positions"][0]["end"],
        serde_json::json!({"kind": "comic", "at": terminal})
    );
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "read"), std::slice::from_ref(&slug));
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&next));

    let router = edit_spreads(&mut doc, &[3]);
    let first_half = doc.editions["en"]
        .member_page(3, doc.work.reading)
        .expect("first half");
    let last_half = doc.editions["en"]
        .member_page(4, doc.work.reading)
        .expect("terminal half");
    let saved = get_json(&router, &path).await;
    assert_eq!(
        saved["positions"][0]["slot"], 3,
        "the whole page restores on the first half"
    );
    assert_eq!(
        saved["positions"][0]["end"],
        serde_json::json!({"kind": "comic", "at": terminal}),
        "the reader saw both halves"
    );
    put_comic_end(&router, &slug, "en", 3, &first_half).await;
    assert!(
        get_json(&router, &path).await["positions"][0]
            .get("end")
            .is_none()
    );
    put_comic_end(&router, &slug, "en", 4, &last_half).await;
    assert_eq!(
        get_json(&router, &path).await["positions"][0]["end"],
        serde_json::json!({"kind": "comic", "at": last_half})
    );
    let router = edit_spreads(&mut doc, &[]);
    let saved = get_json(&router, &path).await;
    assert_eq!(
        saved["positions"][0]["slot"], 3,
        "the lost half still restores at the end"
    );
    assert!(saved["positions"][0].get("end").is_none());
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&slug));
    assert!(slugs_on(&home, "read").is_empty());
    // The same obsolete half is still accepted as an ordinary anchored save.
    put_comic_end(&router, &slug, "en", 3, &last_half).await;
    let stored: Option<String> = library
        .conn()
        .query_row(
            "SELECT end_observation FROM progress WHERE work_id = ?1",
            [work],
            |row| row.get(0),
        )
        .expect("the approximate save wrote its resume position");
    assert!(stored.is_none());
}

/// `library` served after `pages` of edition `key` of the work `slug` are
/// flagged as spreads, as a scan that measures them flags them.
fn router_after_spreads(
    library: &std::sync::Arc<taiyaku_library::Library>,
    fixture: &test_support::Fixture,
    (slug, key): (&str, &str),
    pages: &[u32],
) -> (axum::Router, std::sync::Arc<crate::ServeState>) {
    for page in pages {
        let flagged = library
            .conn()
            .execute(
                "INSERT INTO page_flag (edition_id, kind, page)
                 SELECT e.id, 'spread', ?3 FROM edition e JOIN work w ON w.id = e.work_id
                  WHERE w.slug = ?1 AND e.key = ?2",
                rusqlite::params![slug, key, page],
            )
            .expect("flags a spread");
        assert_eq!(flagged, 1, "the fixture: one edition {key} of {slug}");
    }
    let works = crate::works::from_library(library).expect("projects the current layout");
    test_support::router_over(library.clone(), crate::Works::fixed(works), fixture)
}

/// The document `router` serves for the work `slug`, in its caller's numbering.
async fn served(router: &axum::Router, slug: &str) -> taiyaku_core::Sidecar {
    let doc = get_json(router, &format!("/api/works/{slug}")).await;
    taiyaku_core::Sidecar::from_json(&doc.to_string()).expect("a sidecar")
}

/// A volume finished while its last page was whole is still finished once a
/// scan flags the page: the place is sent on the spread's first slot with the
/// end it was saved with, and Home offers the next volume.
#[tokio::test]
async fn a_finished_place_is_sent_with_its_end_after_its_last_page_becomes_a_spread() {
    let (router, state, fixture, [slug, next]) = two_volumes_of_two_editions();
    let doc = served(&router, &slug).await;
    let last = doc.editions["en"]
        .member_page(3, doc.work.reading)
        .expect("the whole last page");
    put_comic_end(&router, &slug, "en", 3, &last).await;

    // Page 1 too, so the place's slot is not the one stored.
    let (router, _) = router_after_spreads(&state.library, &fixture, (&slug, "en"), &[1, 3]);

    let saved = get_json(&router, &format!("/api/works/{slug}/progress")).await;
    let position = &saved["positions"][0];
    assert_eq!(position["slot"], 4, "{saved}");
    assert_eq!(position["at"], serde_json::json!(last), "{saved}");
    assert_eq!(
        position["end"],
        serde_json::json!({"kind": "comic", "at": last}),
        "{saved}"
    );
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "read"), std::slice::from_ref(&slug));
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&next));
}

/// A tab opened before the last two pages were flagged names them whole. The
/// end it saw on the last page is the edition's end, so it is saved on that
/// spread's second half, where a tab opened since would save it. Anything less
/// than that page seen to its end is a place and no end.
#[tokio::test]
async fn an_end_seen_on_a_whole_page_now_the_last_spread_is_saved_as_the_end() {
    let (router, state, fixture, [slug, _]) = two_volumes_of_two_editions();
    let before = served(&router, &slug).await;
    let whole = |slot| {
        before.editions["en"]
            .member_page(slot, before.work.reading)
            .expect("a whole page")
    };
    let (penultimate, last) = (whole(2), whole(3));
    let (router, _) = router_after_spreads(&state.library, &fixture, (&slug, "en"), &[2, 3]);
    let after = served(&router, &slug).await;
    let half = |slot| {
        after.editions["en"]
            .member_page(slot, after.work.reading)
            .expect("a half")
    };
    let end = |at: &taiyaku_core::MemberPage| serde_json::json!({"kind": "comic", "at": at});

    for (why, body, slot, ends) in [
        (
            "the last page's end",
            serde_json::json!({"slot": 3, "at": last, "end": end(&last)}),
            5,
            true,
        ),
        (
            "the page before it",
            serde_json::json!({"slot": 2, "at": penultimate, "end": end(&penultimate)}),
            2,
            false,
        ),
        (
            "no end seen",
            serde_json::json!({"slot": 3, "at": last}),
            4,
            false,
        ),
        (
            "a place on one half alone",
            serde_json::json!({"slot": 4, "at": half(4), "end": end(&last)}),
            4,
            false,
        ),
        (
            "a slot of another page, with no page named",
            serde_json::json!({"slot": 1, "end": end(&last)}),
            1,
            false,
        ),
    ] {
        let mut body = body;
        body["edition"] = "en".into();
        put_progress_body(&router, &slug, body).await;

        let saved = get_json(&router, &format!("/api/works/{slug}/progress")).await;
        let position = &saved["positions"][0];
        let at = half(slot);
        assert_eq!(position["slot"], slot, "{why}: {saved}");
        assert_eq!(position["at"], serde_json::json!(at), "{why}: {saved}");
        assert_eq!(
            position.get("end"),
            ends.then_some(&end(&at)),
            "{why}: {saved}"
        );
        let home = get_json(&router, "/api/library/home").await;
        let strip = if ends { "read" } else { "continuing" };
        assert!(
            slugs_on(&home, strip).contains(&slug),
            "{why}: on {strip}: {home}"
        );
    }
}

/// Both of the above for an account sent only the edition's middle member,
/// whose last page is another slot in the numbering it is sent than in the
/// store's.
#[tokio::test]
async fn a_narrowed_editions_last_page_becoming_a_spread_keeps_its_end() {
    use test_support::Reader;

    let merged = test_support::router_over_an_edition_merged_from_two_libraries();
    let library = &merged.state.library;
    let kid = merged.user_id(Reader::KidsOnly);
    let slug = &merged.slug;
    let path = format!("/api/works/{slug}/progress");
    let fixture = test_support::Fixture::new("narrowed-widened-end");
    let as_kid = |pages: &[u32]| {
        let (_, state) = router_after_spreads(library, &fixture, (slug, "raw"), pages);
        test_support::authenticating_as(crate::build_router(state), library, kid)
    };
    let router = as_kid(&[]);
    let doc = served(&router, slug).await;
    let last = doc.editions["raw"]
        .member_page(2, doc.work.reading)
        .expect("part2's whole last page");
    put_comic_end(&router, slug, "raw", 2, &last).await;

    let router = as_kid(&[4]);

    let saved = get_json(&router, &path).await;
    let position = &saved["positions"][0];
    assert_eq!(position["slot"], 2, "the spread's first slot: {saved}");
    assert_eq!(position["end"]["kind"], "comic", "{saved}");
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "read"), std::slice::from_ref(slug));

    put_comic_end(&router, slug, "raw", 2, &last).await;
    let doc = served(&router, slug).await;
    let second_half = doc.editions["raw"]
        .member_page(3, doc.work.reading)
        .expect("its second half");
    let saved = get_json(&router, &path).await;
    let position = &saved["positions"][0];
    assert_eq!(position["slot"], 3, "{saved}");
    assert_eq!(
        position["end"],
        serde_json::json!({"kind": "comic", "at": second_half}),
        "{saved}"
    );
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "read"), std::slice::from_ref(slug));
}

#[tokio::test]
async fn only_the_exact_visible_comic_end_proves_completion() {
    use test_support::Reader;

    let merged = test_support::router_over_an_edition_merged_from_two_libraries();
    let library = &merged.state.library;
    let kid = merged.user_id(Reader::KidsOnly);
    let slug = &merged.slug;
    let path = format!("/api/works/{slug}/progress");
    {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO page_flag (edition_id, kind, page)
             SELECT id, 'spread', 4 FROM edition WHERE key = 'raw'",
            [],
        )
        .expect("the last visible page is a spread");
    }
    let fixture = test_support::Fixture::new("visible-comic-end");
    let rebuild = || {
        let works = crate::works::from_library(library).expect("projects the current layout");
        let (_, state) =
            test_support::router_over(library.clone(), crate::Works::fixed(works), &fixture);
        test_support::authenticating_as(crate::build_router(state), library, kid)
    };
    let router = rebuild();
    let doc = |doc: serde_json::Value| {
        taiyaku_core::Sidecar::from_json(&doc.to_string()).expect("the actual served numbering")
    };
    let visible = doc(get_json(&router, &format!("/api/works/{slug}")).await);
    for (slot, finishes) in [(2, false), (3, true)] {
        let at = visible.editions["raw"]
            .member_page(slot, visible.work.reading)
            .expect("a visible crop");
        put_comic_end(&router, slug, "raw", slot, &at).await;
        let progress = get_json(&router, &path).await;
        assert_eq!(progress["positions"][0]["slot"], slot);
        let end = serde_json::json!({"kind": "comic", "at": at});
        assert_eq!(
            progress["positions"][0].get("end"),
            finishes.then_some(&end)
        );
        let home = get_json(&router, "/api/library/home").await;
        let strip = if finishes { "read" } else { "continuing" };
        assert_eq!(slugs_on(&home, strip), std::slice::from_ref(slug));
    }
    {
        let conn = library.conn();
        conn.execute("DELETE FROM page_flag WHERE kind = 'spread'", [])
            .expect("the visible end is a whole page again");
        taiyaku_library::account::grant_library(&conn, kid, 70).expect("temporarily grants Manga");
    }
    let router = rebuild();
    let full = doc(get_json(&router, &format!("/api/works/{slug}")).await);
    let hidden = full.editions["raw"]
        .member_page(8, full.work.reading)
        .expect("the later member's end");
    put_comic_end(&router, slug, "raw", 8, &hidden).await;
    assert_eq!(
        get_json(&router, &path).await["positions"][0]["end"],
        serde_json::json!({"kind": "comic", "at": hidden})
    );
    library
        .conn()
        .execute(
            "DELETE FROM user_library WHERE user_id = ?1 AND library_id = 70",
            [kid],
        )
        .expect("narrows the grant again");
    let saved = get_json(&router, &path).await;
    assert_eq!(
        saved["positions"][0]["slot"], 2,
        "the hidden page falls back to the visible end"
    );
    assert!(saved["positions"][0].get("end").is_none());
    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(slug));
    assert!(slugs_on(&home, "read").is_empty());
}

/// A series of two volumes, each of two editions: `en`, the hub, from one
/// directory, and `raw` from another, three pages in volume 1. Answers the
/// volumes' slugs in order.
///
/// # Panics
///
/// Panics if the tree cannot be written, a scan or the derive fails, or the
/// store is not that shape.
fn two_volumes_of_two_editions() -> (
    axum::Router,
    std::sync::Arc<crate::ServeState>,
    test_support::Fixture,
    [String; 2],
) {
    two_volumes_with_book(None)
}

fn two_volumes_with_book(
    paragraph: Option<&str>,
) -> (
    axum::Router,
    std::sync::Arc<crate::ServeState>,
    test_support::Fixture,
    [String; 2],
) {
    let fixture = test_support::Fixture::new("next-volume-card");
    for (dir, pages) in [("hub", 4), ("other", 3)] {
        for (volume, more) in [("v01", 0), ("v02", 1)] {
            test_support::write_pages(
                &fixture
                    .path()
                    .join(dir)
                    .join("Series")
                    .join(format!("Series - {volume}")),
                pages + more,
            );
        }
    }
    let library = test_support::library();
    let slugs = {
        let conn = library.conn();
        for (dir, key) in [("hub", Some("en")), ("other", None)] {
            let root = taiyaku_library::scan::add_root(&conn, &fixture.path().join(dir))
                .unwrap_or_else(|e| panic!("adds {dir}: {e}"));
            if let Some(key) = key {
                taiyaku_library::scan::update_root(
                    &conn,
                    root.id,
                    &taiyaku_library::scan::RootPatch {
                        edition_key: Some(Some(key.to_string())),
                        ..Default::default()
                    },
                )
                .unwrap_or_else(|e| panic!("keys {dir} as `{key}`: {e}"));
            }
        }
        for root in taiyaku_library::scan::roots(&conn).expect("lists the roots") {
            taiyaku_library::scan::scan_root(&conn, &root).expect("scans");
        }
        taiyaku_library::derive::derive(&conn).expect("derives the series");
        let works: Vec<(String, f64, String, String)> = conn
            .prepare(
                "SELECT w.slug, w.volume, w.hub,
                        (SELECT group_concat(key, ' ')
                           FROM (SELECT key FROM edition WHERE work_id = w.id ORDER BY key))
                   FROM work w ORDER BY w.volume",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                    .collect()
            })
            .expect("lists the works");
        let shape: Vec<(f64, &str, &str)> = works
            .iter()
            .map(|(_, volume, hub, keys)| (*volume, hub.as_str(), keys.as_str()))
            .collect();
        assert_eq!(
            shape,
            [(1.0, "en", "en raw"), (2.0, "en", "en raw")],
            "the fixture: volumes 1 and 2, each of en, the hub, and raw"
        );
        let slugs: Vec<String> = works.into_iter().map(|(slug, ..)| slug).collect();
        <[String; 2]>::try_from(slugs).expect("two volumes")
    };
    if let Some(paragraph) = paragraph {
        let tree = fixture.join("books");
        test_support::write_test_epub(
            &tree.join("Book/Book v01.epub"),
            "Book",
            None,
            None,
            None,
            &[paragraph],
        );
        let conn = library.conn();
        let root = taiyaku_library::scan::add_root(&conn, &tree).expect("adds the book's root");
        taiyaku_library::scan::scan_root(&conn, &root).expect("scans the book");
        taiyaku_library::derive::derive(&conn).expect("derives the book");
    }
    let works = crate::works::from_library(&library).expect("projects the scanned works");
    let (router, state) = test_support::router_over(library, crate::Works::fixed(works), &fixture);
    (router, state, fixture, slugs)
}

fn marks_reader(
    state: &std::sync::Arc<crate::ServeState>,
    name: &str,
    library: Option<i64>,
) -> axum::Router {
    let user = {
        use taiyaku_library::account;
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO user (name, password_hash, role) VALUES (?1, 'unused', 'user')",
            [name],
        )
        .expect("creates a reader");
        let user = conn.last_insert_rowid();
        if let Some(library) = library {
            account::grant_library(&conn, user, library).expect("grants one library");
        } else {
            account::set_every_library(&conn, user).expect("grants every library");
        }
        user
    };
    test_support::authenticating_as(crate::build_router(state.clone()), &state.library, user)
}

async fn post_marks(
    router: &axum::Router,
    query: &str,
    body: serde_json::Value,
) -> (axum::http::StatusCode, String) {
    let response = test_support::send_json(
        router,
        axum::http::Method::POST,
        &format!("/api/library/marks{query}"),
        &body,
    )
    .await;
    (response.status(), test_support::body_string(response).await)
}

fn mark_work(state: &crate::ServeState, slug: &str) -> (i64, i64) {
    state
        .library
        .conn()
        .query_row(
            "SELECT id, series_id FROM work WHERE slug = ?1",
            [slug],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("the work and its series")
}

fn mark_book(state: &crate::ServeState) -> (String, i64) {
    state
        .library
        .conn()
        .query_row(
            "SELECT slug, series_id FROM work WHERE id = (SELECT work_id FROM edition
         JOIN member ON member.edition_id = edition.id WHERE member.path LIKE '%.epub')",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("the book and its series")
}

#[tokio::test]
async fn a_reader_marks_a_comic_and_book_then_clears_only_their_own_positions() {
    use axum::http::StatusCode;
    use serde_json::json;

    let (_, state, fixture, [first, next]) = two_volumes_with_book(Some("One block."));
    let reader = marks_reader(&state, "marks reader", None);
    let other = marks_reader(&state, "other reader", None);
    let (first_id, comic_series) = mark_work(&state, &first);
    let (next_id, _) = mark_work(&state, &next);
    let (book, book_series) = mark_book(&state);
    let first_progress = format!("/api/works/{first}/progress");
    let book_progress = format!("/api/works/{book}/progress");
    let comic_page = format!("/api/library/series/{comic_series}");

    put_position(&reader, &first, "en", 1).await;
    put_position(&reader, &first, "raw", 0).await;
    put_position(&other, &first, "raw", 1).await;
    let other_before = get_json(&other, &first_progress).await;

    assert_eq!(
        post_marks(&reader, "", json!({
            "action": "read", "works": [first_id, first_id], "series": [book_series, book_series]
        })).await,
        (StatusCode::NO_CONTENT, String::new())
    );
    #[cfg(unix)]
    assert!(
        std::fs::read_dir(state.book_cache_dir())
            .expect("book cache directory")
            .filter_map(Result::ok)
            .any(|entry| entry.path().extension().is_some_and(|ext| ext == "zst")),
        "marking an EPUB populates the server's disk book cache"
    );
    let home = get_json(&reader, "/api/library/home").await;
    assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&next));
    assert_eq!(slugs_on(&home, "read").len(), 2);
    assert_eq!(card_on(&home, "read", &first)["opens"], "raw");
    assert_eq!(card_on(&home, "read", &book)["unread"], false);
    let progress = get_json(&reader, &first_progress).await;
    let positions = progress["positions"].as_array().expect("positions");
    assert_eq!(positions.len(), 2);
    let raw = positions.iter().find(|p| p["edition"] == "raw").unwrap();
    assert_eq!(raw["slot"], 2);
    assert_eq!(raw["end"]["kind"], "comic");
    let en = positions.iter().find(|p| p["edition"] == "en").unwrap();
    assert_eq!(en["slot"], 1);
    assert!(en.get("end").is_none());

    let book_position = &get_json(&reader, &book_progress).await["positions"][0];
    let reopened = get_json(&reader, &format!("/api/works/{book}/book")).await;
    let edition = &reopened["editions"][book_position["edition"].as_str().unwrap()];
    assert_eq!(book_position["slot"], 0);
    assert_eq!(edition["blocks"][0]["text"], "One block.");
    let revision = edition["progress_revision"]
        .as_str()
        .expect("served end evidence");
    assert_eq!(
        book_position["end"],
        json!({"kind": "epub", "revision": revision})
    );
    assert_eq!(
        get_json(&reader, &comic_page).await["works"][0]["unread"],
        false
    );
    assert_eq!(
        get_json(&reader, "/api/library/search?q=Series").await["series"][0]["unread"],
        1
    );

    std::fs::rename(
        fixture.join("books/Book/Book v01.epub"),
        fixture.join("offline.epub"),
    )
    .expect("the EPUB is unavailable by the time the reader clears it");
    let mut clear_ids = std::collections::HashMap::new();
    for (work, series) in [(next_id, vec![]), (first_id, vec![book_series])] {
        let response = test_support::send_json(
            &reader,
            axum::http::Method::POST,
            "/api/library/marks",
            &json!({"action": "unread", "works": [work], "series": series}),
        )
        .await;
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        let clear_id = response
            .headers()
            .get("taiyaku-clear")
            .expect("unread mark returns Taiyaku-Clear header")
            .to_str()
            .expect("header is ASCII")
            .to_owned();
        if work == first_id {
            clear_ids.insert(first_progress.as_str(), clear_id.clone());
            clear_ids.insert(book_progress.as_str(), clear_id);
        }
        let home = get_json(&reader, "/api/library/home").await;
        if work == next_id {
            assert_eq!(slugs_on(&home, "continuing"), std::slice::from_ref(&next));
        } else {
            assert!(slugs_on(&home, "continuing").is_empty());
            assert!(slugs_on(&home, "read").is_empty());
        }
    }
    for path in [&first_progress, &book_progress] {
        let response = get(&reader, path).await;
        assert_eq!(response.status(), StatusCode::OK, "{path}");
        let body: serde_json::Value =
            serde_json::from_str(&test_support::body_string(response).await)
                .expect("progress JSON");
        assert_eq!(
            body,
            json!({"positions": [], "cleared": clear_ids[path.as_str()]})
        );
    }
    assert_eq!(
        get_json(&reader, &comic_page).await["works"][0]["unread"],
        true
    );
    assert_eq!(
        get_json(&reader, "/api/library/search?q=Series").await["series"][0]["unread"],
        2
    );
    assert_eq!(get_json(&other, &first_progress).await, other_before);
}

#[tokio::test]
async fn an_unresolved_terminal_epub_image_rejects_the_whole_batch() {
    use axum::http::StatusCode;
    use serde_json::json;

    let (_, state, fixture, [comic, _]) =
        two_volumes_with_book(Some(r#"One block.<img src="missing.png" alt="ending"/>"#));
    let reader = marks_reader(&state, "marks reader", None);
    let (comic_id, _) = mark_work(&state, &comic);
    let (book, book_series) = mark_book(&state);
    put_position(&reader, &comic, "raw", 0).await;
    let progress = format!("/api/works/{comic}/progress");
    let before = get_json(&reader, &progress).await;
    let doc = get_json(&reader, &format!("/api/works/{book}/book")).await;
    let edition = doc["editions"]
        .as_object()
        .unwrap()
        .values()
        .next()
        .unwrap();
    assert_eq!(edition["blocks"].as_array().unwrap().len(), 1);
    assert!(edition["image_version"].is_string(), "archive was verified");
    assert!(
        edition.get("progress_revision").is_none(),
        "terminal image is unresolved"
    );

    let (status, body) = post_marks(
        &reader,
        "",
        json!({
            "action": "read", "works": [comic_id], "series": [book_series]
        }),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(
        !body.contains("Book")
            && !body.contains("missing.png")
            && !body.contains(fixture.path().to_str().unwrap()),
        "{body}"
    );
    assert_eq!(get_json(&reader, &progress).await, before);
}

#[tokio::test]
async fn a_replaced_epub_on_disk_rejects_the_whole_batch() {
    use axum::http::StatusCode;
    use serde_json::json;

    let (_, state, fixture, [comic, _]) = two_volumes_with_book(Some("Original block."));
    let reader = marks_reader(&state, "marks reader", None);
    let (comic_id, _) = mark_work(&state, &comic);
    let (book, book_series) = mark_book(&state);

    test_support::write_test_epub(
        &fixture.join("books/Book/Book v01.epub"),
        "Book",
        None,
        None,
        None,
        &["Replaced block on disk."],
    );

    let (status, body) = post_marks(
        &reader,
        "",
        json!({
            "action": "read", "works": [comic_id], "series": [book_series]
        }),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert_eq!(
        body,
        "The selection has changed or is unavailable. Refresh and try again."
    );

    let (book_id, _) = mark_work(&state, &book);
    let (status, body) = post_marks(
        &reader,
        "",
        json!({
            "action":"read","works":[comic_id,book_id],"series":[],
            "expected":[
                {"work":comic_id,"slug":comic,"cleared":null,"saves":{}},
                {"work":book_id,"slug":book,"cleared":null,"saves":{}}
            ]
        }),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert_eq!(
        body,
        "The mark was not applied. Review your reading progress before trying again."
    );
    for slug in [&comic, &book] {
        assert_eq!(
            get(&reader, &format!("/api/works/{slug}/progress"))
                .await
                .status(),
            StatusCode::NO_CONTENT
        );
    }
}

#[tokio::test]
async fn a_reader_cannot_mark_explicit_hidden_targets_and_a_series_skips_hidden_siblings() {
    use axum::http::StatusCode;
    use serde_json::json;

    let (_, state, _fixture, ids) = test_support::router_over_a_series_in_two_libraries();
    let reader = marks_reader(&state, "manga", Some(ids.manga));
    let kids = marks_reader(&state, "kids", Some(ids.kids));
    let held = get_json(&reader, &format!("/api/library/series/{}", ids.series)).await;
    let hidden = get_json(&kids, &format!("/api/library/series/{}", ids.series)).await;
    let held_id = held["works"][0]["id"].as_i64().unwrap();
    let hidden_id = hidden["works"][0]["id"].as_i64().unwrap();
    let mut rejection = None;
    for (query, id) in [
        (String::new(), hidden_id),
        (String::new(), i64::MAX),
        (format!("?library={}", ids.kids), held_id),
    ] {
        let (status, body) = post_marks(
            &reader,
            &query,
            json!({"action": "read", "works": [id], "series": []}),
        )
        .await;
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert_eq!(rejection.get_or_insert_with(|| body.clone()), &body);
    }
    for (body, expected) in [
        (
            json!({"action": "read", "works": [], "series": []}),
            StatusCode::BAD_REQUEST,
        ),
        (
            json!({"action": "read", "works": [0], "series": []}),
            StatusCode::BAD_REQUEST,
        ),
        (
            json!({"action": "read", "works": [held_id]}),
            StatusCode::UNPROCESSABLE_ENTITY,
        ),
        (
            json!({"action": "finish", "works": [held_id], "series": []}),
            StatusCode::UNPROCESSABLE_ENTITY,
        ),
        (
            json!({"action": "read", "works": [held_id], "series": [], "user": 1}),
            StatusCode::UNPROCESSABLE_ENTITY,
        ),
    ] {
        assert_eq!(post_marks(&reader, "", body).await.0, expected);
    }
    assert_eq!(
        post_marks(
            &reader,
            "",
            json!({"action": "read", "works": [], "series": [ids.series]})
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    let positions: Vec<i64> = state
        .library
        .conn()
        .prepare("SELECT work_id FROM progress ORDER BY work_id")
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(positions.len(), 4);
    assert!(positions.contains(&held_id) && !positions.contains(&hidden_id));

    let both = marks_reader(&state, "both", None);
    assert_eq!(
        post_marks(
            &both,
            &format!("?library={}", ids.kids),
            json!({
                "action": "read", "works": [], "series": [ids.series]
            })
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    let both_series = get_json(&both, &format!("/api/library/series/{}", ids.series)).await;
    let unread: Vec<_> = both_series["works"]
        .as_array()
        .unwrap()
        .iter()
        .map(|work| work["unread"].as_bool().unwrap())
        .collect();
    assert_eq!(unread, [true, true, true, true, false]);
}

/// A next volume is listed on Continue as the ordinary card, so the client
/// draws and opens it as any other: its keys are a continuing card's, at the
/// top and on each edition, but for the place (O132) and time that only a
/// started card carries. It opens the hub, `en`, though volume 1 was read in
/// `raw`, and is unread.
#[tokio::test]
async fn a_next_volume_card_has_a_continuing_cards_keys() {
    let (router, state, _fixture, [v01, v02]) = two_volumes_of_two_editions();
    put_position(&router, &v01, "raw", 0).await;
    state
        .library
        .conn()
        .execute(
            "UPDATE progress SET updated = '2026-08-19T00:00:00Z'
             WHERE user_id = 1 AND edition = 'raw' AND work_id = (SELECT id FROM work WHERE slug = ?1)",
            [&v01],
        )
        .expect("dates the reader's first position");
    let started = get_json(&router, "/api/library/home").await;
    let continuing = card_on(&started, "continuing", &v01);
    assert_eq!(continuing["lastReadAt"], "2026-08-19T00:00:00Z");
    assert!(card_on(&started, "added", &v01).get("lastReadAt").is_none());
    assert_eq!(
        (&continuing["opens"], &continuing["unread"]),
        (&serde_json::json!("raw"), &serde_json::json!(false)),
        "the fixture: a started card opens the edition read, not the hub"
    );

    let document = get_json(&router, &format!("/api/works/{v01}")).await;
    let raw = &document["editions"]["raw"];
    assert_eq!(
        raw["spreads"],
        serde_json::json!([]),
        "the fixture: no spreads"
    );
    let pages: u64 = raw["members"]
        .as_array()
        .expect("raw's members")
        .iter()
        .map(|member| member["pages"].as_u64().expect("pages"))
        .sum();
    assert_eq!(pages, 3, "the fixture: volume 1's raw");
    let works = state.works.snapshot();
    let work = works.iter().find(|work| work.id == v01).expect("volume 1");
    let doc = work.sidecar();
    let at = doc.editions["raw"]
        .member_page(2, doc.work.reading)
        .expect("raw's last page");
    put_comic_end(&router, &v01, "raw", 2, &at).await;

    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(
        slugs_on(&home, "continuing"),
        std::slice::from_ref(&v02),
        "volume 2 is next"
    );
    assert_eq!(
        slugs_on(&home, "read"),
        std::slice::from_ref(&v01),
        "volume 1 is finished"
    );
    let next = card_on(&home, "continuing", &v02);
    assert!(next.get("lastReadAt").is_none());
    assert!(card_on(&home, "read", &v01).get("lastReadAt").is_none());
    assert_eq!(
        continuing["place"],
        serde_json::json!({"page": 1, "percent": 33}),
        "the fixture: the started card's place"
    );
    let mut started = keys_of(continuing);
    started.retain(|key| key != "place" && key != "lastReadAt");
    assert_eq!(keys_of(next), started, "the card's keys");
    let editions = |card: &serde_json::Value| -> Vec<Vec<String>> {
        card["editions"]
            .as_array()
            .unwrap_or_else(|| panic!("editions: {card}"))
            .iter()
            .map(keys_of)
            .collect()
    };
    assert_eq!(editions(next), editions(continuing), "each edition's keys");
    assert_eq!(
        next["opens"], "en",
        "the hub, not raw, which volume 1 was read in"
    );
    assert_eq!(next["unread"], true, "nothing of volume 2 is read");
}

/// `series_id` and `continued_at` are on `continuing` alone, on a next volume's
/// card as on a part-read one, since other routes share the rest of the card.
#[tokio::test]
async fn only_continuing_cards_carry_their_series_and_date() {
    const KEYS: [&str; 2] = ["series_id", "continued_at"];
    let dated = |card: &serde_json::Value| {
        let at = card["continued_at"]
            .as_str()
            .unwrap_or_else(|| panic!("a date: {card}"));
        let shape: String = at
            .chars()
            .map(|c| if c.is_ascii_digit() { '0' } else { c })
            .collect();
        assert_eq!(shape, "0000-00-00T00:00:00Z", "{at}");
    };
    let (router, state, _fixture, [v01, v02]) = two_volumes_of_two_editions();
    put_position(&router, &v01, "raw", 0).await;
    state
        .library
        .conn()
        .execute("UPDATE progress SET updated = '2026-08-02 07:30:00'", [])
        .expect("sets the time of the position");
    let started = get_json(&router, "/api/library/home").await;
    let series: i64 = state
        .library
        .conn()
        .query_row(
            "SELECT series_id FROM work WHERE slug = ?1",
            [&v01],
            |row| row.get(0),
        )
        .expect("volume 1's series");
    let part_read = card_on(&started, "continuing", &v01);
    assert_eq!(part_read["series_id"], series);
    assert_eq!(part_read["continued_at"], "2026-08-02T07:30:00Z");

    let doc = served(&router, &v01).await;
    let last = doc.editions["raw"]
        .member_page(2, doc.work.reading)
        .expect("raw's last page");
    put_comic_end(&router, &v01, "raw", 2, &last).await;
    let home = get_json(&router, "/api/library/home").await;
    let next = card_on(&home, "continuing", &v02);
    assert_eq!(next["series_id"], series);
    dated(next);
    for (strip, slug) in [("read", &v01), ("added", &v01), ("added", &v02)] {
        let keys = keys_of(card_on(&home, strip, slug));
        assert!(
            KEYS.iter().all(|key| !keys.iter().any(|held| held == key)),
            "{strip}: {keys:?}"
        );
    }

    let (router, state, _fixture) = test_support::router_over_a_library().await;
    state
        .library
        .conn()
        .execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             SELECT 1, id, 'raw', 0, 'not a date' FROM work",
            [],
        )
        .expect("records a position with no readable time");
    let home = get_json(&router, "/api/library/home").await;
    let unfiled = &home["continuing"][0];
    for key in KEYS {
        assert_eq!(
            unfiled.get(key),
            Some(&serde_json::Value::Null),
            "{key}: {unfiled}"
        );
    }
}

/// A store error becomes a **500, not a panic**, on every browse route.
///
/// Every handler funnels its failures through one `failed` helper. Driven by
/// dropping the tables the queries read, which is the bluntest way to make a
/// real `rusqlite` error arrive at the handler rather than a mocked one.
#[tokio::test]
async fn a_store_error_is_a_500_rather_than_a_panic() {
    let (router, state, _fixture) = test_support::router_over_a_library().await;
    {
        let conn = state.library.conn();
        // `series_fts` and the triggers go with the tables they index.
        conn.execute_batch(
            "PRAGMA writable_schema = ON;
             DROP TABLE IF EXISTS series_fts;
             DROP TRIGGER IF EXISTS series_title_ai;
             DROP TRIGGER IF EXISTS series_title_ad;
             DROP TRIGGER IF EXISTS series_title_au;
             DROP TABLE IF EXISTS series_title;
             DROP TABLE IF EXISTS series;",
        )
        .expect("drops the tables the browse queries read");
    }

    // `/api/library/home` is deliberately absent: its queries reach `work`,
    // `edition`, `member` and `progress` and never join `series`, so it still
    // answers 200 here. That independence is the same one spec C1 §5.4 is
    // about — an imported work has no series and the home lists show it
    // anyway — and asserting a 500 from it would have been asserting a
    // coincidence.
    for path in [
        "/api/library/series",
        "/api/library/search?q=x",
        "/api/library/series/1",
        "/api/library/series/1/cover",
    ] {
        let response = get(&router, path).await;
        assert_eq!(
            response.status(),
            axum::http::StatusCode::INTERNAL_SERVER_ERROR,
            "{path} should answer 500 once its tables are gone"
        );
        let body = test_support::body_string(response).await;
        assert!(
            body.contains("reading"),
            "{path}: the message says what it was reading: {body}"
        );
    }
}

/// **A restricted reader cannot fetch the bytes**, not merely fail to see the
/// work listed.
///
/// This is spec C1 §5.1's boundary at the route rather than in the query.
#[tokio::test]
async fn a_restricted_reader_is_refused_the_pages_of_a_root_they_do_not_hold() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let slug = state.works.snapshot()[0].id.clone();
    {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO root (id, path) VALUES (1, '/held'), (2, '/withheld')",
            [],
        )
        .expect("two roots");
        // Every member of the fixture's work lives under the root the reader
        // is NOT granted.
        conn.execute("UPDATE member SET root_id = 2", [])
            .expect("files the material under the withheld root");
        crate::test_support::grant_root(&conn, 1);
    }

    for path in [
        format!("/api/works/{slug}/raw/pages/0"),
        format!("/api/works/{slug}/raw/pages/0/thumb"),
        format!("/api/works/{slug}"),
    ] {
        let response = get(&router, &path).await;
        let status = response.status();
        let body = test_support::body_string(response).await;
        assert_eq!(
            status,
            axum::http::StatusCode::NOT_FOUND,
            "{path} served material from a root the reader was not granted"
        );
        // **The body, not only the status, and that is the whole point.** The
        // fixture's member files do not exist, so `/pages` answers 404 either
        // way. Without the grant check, these routes answer the *filesystem*
        // instead, naming an absolute path; the grant check's own refusal names
        // the work and nothing else.
        assert_eq!(
            body,
            format!("no work `{slug}`"),
            "{path} refused for the wrong reason — this must be the grant, \
             not a missing file"
        );
    }
}

/// The same reader, granted the root the material actually sits under, is
/// served — so the refusal above is the grant working rather than the fixture
/// being broken in some other way.
#[tokio::test]
async fn the_same_reader_granted_the_right_root_is_not_refused() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let slug = state.works.snapshot()[0].id.clone();
    {
        let conn = state.library.conn();
        conn.execute("INSERT INTO root (id, path) VALUES (1, '/held')", [])
            .expect("one root");
        conn.execute("UPDATE member SET root_id = 1", [])
            .expect("files the material under it");
        crate::test_support::grant_root(&conn, 1);
    }

    let response = get(&router, &format!("/api/works/{slug}")).await;
    assert_ne!(
        response.status(),
        axum::http::StatusCode::NOT_FOUND,
        "a granted reader must reach their own material"
    );
}

/// The titles in `listed`, sorted.
fn titles_in(listed: &serde_json::Value) -> Vec<String> {
    let mut titles: Vec<String> = listed
        .as_array()
        .expect("a list of works")
        .iter()
        .map(|work| work["title"].as_str().expect("a title").to_string())
        .collect();
    titles.sort();
    titles
}

/// A reader granted the library `Shelf` browses the work under each of its
/// two directories, and not the work under `Other`: in the grid, in a search, on
/// the home lists and at each work's own address.
#[tokio::test]
async fn the_grid_shows_every_dir_of_a_granted_library() {
    let tmp = test_support::Fixture::new("library-api-granted-library");
    let (router, state) = test_support::router_over_a_granted_two_dir_library(&tmp);
    let shelf = vec![
        "First Directory Work".to_string(),
        "Second Directory Work".to_string(),
    ];

    let grid = get_json(&router, "/api/library/series").await;
    assert_eq!(titles_in(&grid["unfiled"]), shelf, "the grid: {grid}");

    let found = get_json(&router, "/api/library/search?q=Work").await;
    assert_eq!(titles_in(&found["unfiled"]), shelf, "a search: {found}");

    let home = get_json(&router, "/api/library/home").await;
    assert_eq!(titles_in(&home["added"]), shelf, "recently added: {home}");

    for (title, expected) in [
        ("First Directory Work", axum::http::StatusCode::OK),
        ("Second Directory Work", axum::http::StatusCode::OK),
        ("Other Library Work", axum::http::StatusCode::NOT_FOUND),
    ] {
        let slug: String = state
            .library
            .conn()
            .query_row("SELECT slug FROM work WHERE title = ?1", [title], |r| {
                r.get(0)
            })
            .expect("the work's slug");
        let response = get(&router, &format!("/api/library/works/{slug}")).await;
        assert_eq!(response.status(), expected, "{title}");
    }
}

#[tokio::test]
async fn the_grid_carries_the_two_fields_the_chips_sort_and_filter_on() {
    // **Not `router_over_a_library`.** That fixture only imports a work via
    // `import::sidecar`, which per `browse.rs`'s own module docs never writes
    // `series_id` — so the grid it produces has an `unfiled` work and no
    // `series` at all. This fixture inserts a `series` row and files the work
    // under it, the same way `the_grid_lists_a_series_with_its_counts`
    // above does.
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let body = get_json(&router, "/api/library/series").await;
    let first = body["series"]
        .as_array()
        .and_then(|s| s.first())
        .expect("at least one series");
    assert!(first["added"].is_i64(), "added is a number: {first}");
    assert!(first["unread"].is_i64(), "unread is a number: {first}");
}

/// The library a directory is in, read from the store rather than assumed.
fn library_of(conn: &rusqlite::Connection, root: i64) -> i64 {
    test_support::library_of_root(conn, root)
}

/// Two directories, each a library of its own ([`test_support::plant_root`]),
/// with every member of the fixture's one work under the first. Answers the
/// two libraries' ids, the material's first.
///
/// **Directory ids 5 and 6**, so neither library's id is a directory's: a narrowing
/// that read a library id as a directory id would find nothing under either.
fn two_libraries_one_holding_the_work(state: &crate::ServeState) -> (i64, i64) {
    let conn = state.library.conn();
    test_support::plant_root(&conn, 5, "/held");
    test_support::plant_root(&conn, 6, "/elsewhere");
    conn.execute("UPDATE member SET root_id = 5", [])
        .expect("files every member under the first");
    let (held, elsewhere) = (library_of(&conn, 5), library_of(&conn, 6));
    assert!(
        ![5, 6].contains(&held) && ![5, 6].contains(&elsewhere),
        "the libraries {held} and {elsewhere} share a directory's id"
    );
    (held, elsewhere)
}

/// **Over a fixture that actually has a series**: a grid with no series in it
/// answers no series whatever the narrowing, so this one could not tell the
/// narrowing from a handler that dropped the parameter on the floor.
#[tokio::test]
async fn a_library_that_does_not_exist_answers_an_empty_grid_rather_than_an_error() {
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let body = get_json(&router, "/api/library/series?library=999999").await;
    assert_eq!(
        body["series"].as_array().map(Vec::len),
        Some(0),
        "no series, and a 200: {body}"
    );
}

/// The other half: a library that *does* exist answers the material in it,
/// and a second library answers none of it.
///
/// A library that does not exist and a library holding nothing are
/// deliberately the same answer (`browse::library_scope`), so a test that only
/// ever asked for a missing one could not tell the narrowing from a handler
/// that dropped the parameter on the floor.
#[tokio::test]
async fn the_grid_narrows_to_the_library_the_query_names() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let (held, elsewhere) = two_libraries_one_holding_the_work(&state);

    let all = get_json(&router, "/api/library/series").await;
    assert_eq!(
        all["series"].as_array().map(Vec::len),
        Some(1),
        "unnarrowed, the series is listed: {all}"
    );

    let narrowed = get_json(&router, &format!("/api/library/series?library={held}")).await;
    assert_eq!(
        narrowed["series"].as_array().map(Vec::len),
        Some(1),
        "the library the material is in: {narrowed}"
    );

    let other = get_json(&router, &format!("/api/library/series?library={elsewhere}")).await;
    assert_eq!(
        other["series"].as_array().map(Vec::len),
        Some(0),
        "a library holding none of it: {other}"
    );
}

/// **`?library=` leaves imported works out of the unfiled bucket.** `series` and `unfiled` are
/// fetched together, and an imported member sits under no directory, so asking
/// for a library asks for none of them — spec C1 §5.1's NULL-excludes-itself
/// rule, applied in SQL rather than special-cased here. The library asked for
/// exists, so the empty bucket is that rule and not an unknown id.
#[tokio::test]
async fn a_library_scoped_grid_carries_no_unfiled_work() {
    let (router, state, _fixture) = test_support::router_over_a_library().await;
    let shelf = {
        let conn = state.library.conn();
        test_support::plant_root(&conn, 5, "/shelf")
    };

    let all = get_json(&router, "/api/library/series").await;
    assert_eq!(
        all["unfiled"].as_array().map(Vec::len),
        Some(1),
        "the imported work is in the whole-store grid: {all}"
    );

    let scoped = get_json(&router, &format!("/api/library/series?library={shelf}")).await;
    assert_eq!(
        scoped["unfiled"].as_array().map(Vec::len),
        Some(0),
        "and in no library: {scoped}"
    );
}

/// `?library=` reaches the home lists: a position on the fixture's work is
/// continued in the library the work is in, and not in the other one.
#[tokio::test]
async fn the_home_lists_narrow_to_the_library_the_query_names() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let (held, elsewhere) = two_libraries_one_holding_the_work(&state);
    {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             SELECT 1, id, 'raw', 0, '2026-10-17T00:00:00Z' FROM work",
            [],
        )
        .expect("records a position");
    }

    let narrowed = get_json(&router, &format!("/api/library/home?library={held}")).await;
    assert_eq!(
        titles_in(&narrowed["continuing"]),
        ["Scanned"],
        "continued in its own library: {narrowed}"
    );

    let other = get_json(&router, &format!("/api/library/home?library={elsewhere}")).await;
    assert_eq!(
        other["continuing"].as_array().map(Vec::len),
        Some(0),
        "and not in another: {other}"
    );
}

/// `?library=` reaches search: the fixture's series is found in the library
/// it is in, and not in the other one.
#[tokio::test]
async fn search_narrows_to_the_library_the_query_names() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let (held, elsewhere) = two_libraries_one_holding_the_work(&state);

    let narrowed = get_json(
        &router,
        &format!("/api/library/search?q=Scanned&library={held}"),
    )
    .await;
    assert_eq!(
        narrowed["series"].as_array().map(Vec::len),
        Some(1),
        "found in its own library: {narrowed}"
    );

    let other = get_json(
        &router,
        &format!("/api/library/search?q=Scanned&library={elsewhere}"),
    )
    .await;
    assert_eq!(
        other["series"].as_array().map(Vec::len),
        Some(0),
        "and not in another: {other}"
    );
}

#[tokio::test]
async fn complete_search_scopes_volume_titles_and_authors_but_shares_series_aliases() {
    let (router, state, _fixture, _) =
        test_support::router_over_two_scanned_volumes_of_one_series_across_two_roots();
    let second = test_support::second_root_id(&state);
    let (first_library, second_library, series_id) = {
        let conn = state.library.conn();
        let first_library = library_of(&conn, second);
        conn.execute("INSERT INTO library (name) VALUES ('Other')", [])
            .expect("creates another library");
        let second_library = conn.last_insert_rowid();
        conn.execute(
            "UPDATE library_root SET library_id = ?1 WHERE root_id = ?2",
            [second_library, second],
        )
        .expect("moves the second volume into its own library");
        conn.execute(
            "UPDATE scan_entry SET author = 'Zoë García' WHERE root_id = ?1",
            [second],
        )
        .expect("credits the second volume only");
        conn.execute("UPDATE work SET title = 'Moon-Light' WHERE volume = 2", [])
            .expect("renames the second volume only");
        conn.execute(
            "INSERT INTO series_title (series_id, title, kind, is_primary)
             SELECT id, 'ガラス・の森', 'native', 0 FROM series",
            [],
        )
        .expect("adds a Japanese alternate title");
        let series_id: i64 = conn
            .query_row("SELECT id FROM series", [], |r| r.get(0))
            .expect("one shared series");
        (first_library, second_library, series_id)
    };

    for (query, shared) in [
        ("ｶﾞﾗｽ の森", true),
        ("moonlight", false),
        ("zoegarcia", false),
    ] {
        let encoded = crate::opds::percent_encode(query);
        for (library, found) in [(first_library, shared), (second_library, true)] {
            let url = format!("/api/library/search?q={encoded}&library={library}");
            let hits = get_json(&router, &url).await;
            assert_eq!(hits["query"], query);
            assert_eq!(hits["searchVersion"], 2);
            assert_eq!(hits["unfiled"].as_array().map(Vec::len), Some(0));
            let series = hits["series"].as_array().expect("series hits");
            assert_eq!(series.len(), usize::from(found), "{url}: {hits}");
            if found {
                assert_eq!(series[0]["id"], series_id);
                assert_eq!(series[0]["works"], 1);
            }
        }
    }
}

#[tokio::test]
async fn search_returns_ranked_hits_and_interleaved_order() {
    let (router, state, _fixture) = test_support::router_over_a_library().await;
    let (kino_id, oshi_no_ko_id) = {
        let conn = state.library.conn();
        conn.execute_batch(
            "INSERT INTO root (id, path) VALUES (1, '/lib');
             INSERT INTO series (id, sort_title) VALUES (101, 'Kino - Shiori'), (102, 'Oshi no Ko');
             INSERT INTO series_title (series_id, title, kind, is_primary)
               VALUES (101, 'Kino - Shiori', 'english', 1),
                      (102, 'Oshi no Ko', 'english', 1);
             INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
               VALUES (101, 101, 'ck-101', 'kino-1', 'Vol 1', 'ltr', 'raw'),
                      (102, 102, 'ck-102', 'oshi-no-ko-1', 'Vol 1', 'ltr', 'raw'),
                      (103, NULL, 'ck-103', 'oshi', 'Oshi', 'ltr', 'raw');
             INSERT INTO edition (id, work_id, key, label)
               VALUES (101, 101, 'raw', 'raw'),
                      (102, 102, 'raw', 'raw'),
                      (103, 103, 'raw', 'raw');
             INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
               VALUES (101, 101, 0, '/lib/k.cbz', 'sha-101', 2, 1),
                      (102, 102, 0, '/lib/o.cbz', 'sha-102', 2, 1),
                      (103, 103, 0, '/lib/u.cbz', 'sha-103', 2, 1);
             INSERT INTO scan_entry (root_id, rel_path, kind, size, mtime, sha256, pages)
               VALUES (1, 'k.cbz', 'file', 10, 0, 'sha-101', 2),
                      (1, 'o.cbz', 'file', 10, 0, 'sha-102', 2),
                      (1, 'u.cbz', 'file', 10, 0, 'sha-103', 2);",
        )
        .expect("seeds ranking fixture");
        (101_i64, 102_i64)
    };

    let body = get_json(&router, "/api/library/search?q=oshi").await;
    fn ordered_titles(list: &serde_json::Value) -> Vec<&str> {
        list.as_array()
            .expect("a list")
            .iter()
            .map(|item| item["title"].as_str().expect("a title"))
            .collect()
    }
    assert_eq!(body["searchVersion"], 2);
    assert_eq!(
        ordered_titles(&body["series"]),
        ["Oshi no Ko", "Kino - Shiori"]
    );
    assert_eq!(ordered_titles(&body["unfiled"]), ["Oshi"]);
    assert_eq!(
        body["order"],
        serde_json::json!([
            { "kind": "unfiled", "slug": "oshi" },
            { "kind": "series", "id": oshi_no_ko_id },
            { "kind": "series", "id": kino_id },
        ])
    );

    let empty = get_json(&router, "/api/library/search?q=").await;
    assert_eq!(empty["order"], serde_json::json!([]));
    let miss = get_json(&router, "/api/library/search?q=zzzznotfound").await;
    assert_eq!(miss["order"], serde_json::json!([]));

    let grid = get_json(&router, "/api/library/series").await;
    assert!(
        grid.get("order").is_none(),
        "GET /api/library/series must omit order: {grid}"
    );
}

/// The volumes a response's `works` lists, in its order.
fn volumes_in(works: &serde_json::Value) -> Vec<f64> {
    works
        .as_array()
        .unwrap_or_else(|| panic!("an array of works: {works}"))
        .iter()
        .map(|w| {
            w["volume"]
                .as_f64()
                .unwrap_or_else(|| panic!("a volume: {w}"))
        })
        .collect()
}

/// Spec §3.6: `?library=` reaches the series page. Opened from `Kids`' grid,
/// whose tile counts one volume, the page counts and lists that one; with no
/// library it lists all five, and a library that does not exist is a 404.
#[tokio::test]
async fn one_series_narrows_to_the_library_the_query_names() {
    let (router, _state, _fixture, ids) = test_support::router_over_a_series_in_two_libraries();
    let series = ids.series;

    let grid = get_json(
        &router,
        &format!("/api/library/series?library={}", ids.kids),
    )
    .await;
    assert_eq!(grid["series"][0]["id"], series, "Kids' grid: {grid}");
    assert_eq!(grid["series"][0]["works"], 1, "Kids' tile: {grid}");

    let kids = get_json(
        &router,
        &format!("/api/library/series/{series}?library={}", ids.kids),
    )
    .await;
    assert_eq!(kids["series"]["works"], 1, "opened from Kids: {kids}");
    assert_eq!(volumes_in(&kids["works"]), [5.0], "opened from Kids");

    let manga = get_json(
        &router,
        &format!("/api/library/series/{series}?library={}", ids.manga),
    )
    .await;
    assert_eq!(
        volumes_in(&manga["works"]),
        [1.0, 2.0, 3.0, 4.0],
        "opened from Manga"
    );

    let all = get_json(&router, &format!("/api/library/series/{series}")).await;
    assert_eq!(all["series"]["works"], 5, "every library: {all}");
    assert_eq!(
        volumes_in(&all["works"]),
        [1.0, 2.0, 3.0, 4.0, 5.0],
        "every library"
    );

    let response = get(
        &router,
        &format!("/api/library/series/{series}?library=999999"),
    )
    .await;
    assert_eq!(response.status(), axum::http::StatusCode::NOT_FOUND);
}

/// **`?root=` is refused, naming `library`.**
#[tokio::test]
async fn a_grid_asked_for_a_root_is_refused_naming_library() {
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let response = get(&router, "/api/library/series?root=1").await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, axum::http::StatusCode::BAD_REQUEST, "{body}");
    assert!(
        body.contains("`library`") && body.contains("`root`"),
        "the refusal names the parameter to send and the one it refused: {body}"
    );
}

#[tokio::test]
async fn the_work_route_carries_an_alignments_array_and_the_list_routes_do_not() {
    // Not `router_over_a_library`: that fixture's work is imported via
    // `import::sidecar`, which per `browse.rs`'s own module docs never writes
    // `series_id` — so `/api/library/series` answers no series at all and
    // `first()` is `None`. This fixture inserts a `series` row and files the
    // work under it, so `listed` genuinely binds.
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    let grid = get_json(&router, "/api/library/series").await;
    let listed = grid["series"].as_array().and_then(|s| s.first());
    let listed = listed.expect("the fixture's series is listed");
    assert!(
        listed.get("alignments").is_none(),
        "a list route must not carry alignment detail: {listed}"
    );
    let home = get_json(&router, "/api/library/home").await;
    let slug = home["added"][0]["slug"]
        .as_str()
        .expect("a work")
        .to_string();
    let detail = get_json(&router, &format!("/api/library/works/{slug}")).await;
    assert!(
        detail["alignments"].is_array(),
        "the single-work route carries them: {detail}"
    );
}

/// The keys of a JSON object, sorted.
fn keys_of(value: &serde_json::Value) -> Vec<String> {
    let mut keys: Vec<String> = value
        .as_object()
        .unwrap_or_else(|| panic!("an object: {value}"))
        .keys()
        .cloned()
        .collect();
    keys.sort();
    keys
}

/// `/api/library/status` lists libraries, each `{id, name, scanned}`, beside
/// the account's `arrangement` and `restricted`, and carries nothing else at
/// either level: the key lists are compared whole, because a substring check
/// cannot see an added field.
///
/// **Two libraries, one walked and one not**, so `scanned` is read from each
/// library's own directories: a constant either way fails one of them. Directory ids 5
/// and 6, so neither library's id is a directory's, and a walk looked up by the
/// library's id in place of its directories' would find nothing.
#[tokio::test]
async fn the_status_lists_libraries_and_nothing_else() {
    let (router, state, _fixture) = test_support::router_over_a_library().await;
    let (shelf, walked) = {
        let conn = state.library.conn();
        test_support::plant_root(&conn, 5, "/shelf");
        test_support::plant_root(&conn, 6, "/walked");
        conn.execute_batch(
            "INSERT INTO dir_state (root_id, rel_path, mtime, entry_count) VALUES (6, '', 0, 0); \
             UPDATE root SET last_scan_at = '2026-11-10 12:00:00' WHERE id = 6;",
        )
        .expect("the second directory walked, its rows and its last scan");
        (library_of(&conn, 5), library_of(&conn, 6))
    };
    assert!(
        ![5, 6].contains(&shelf) && ![5, 6].contains(&walked),
        "the libraries {shelf} and {walked} share a directory's id"
    );

    let body = get_json(&router, "/api/library/status").await;
    assert_eq!(
        keys_of(&body),
        ["arrangement", "libraries", "restricted"],
        "{body}"
    );
    let libraries = body["libraries"].as_array().expect("a list of libraries");
    assert_eq!(libraries.len(), 2, "the two libraries: {body}");
    for entry in libraries {
        assert_eq!(keys_of(entry), ["id", "name", "scanned"], "{entry}");
    }
    assert_eq!(libraries[0]["id"], shelf, "{body}");
    assert_eq!(libraries[0]["name"], "shelf", "{body}");
    assert_eq!(
        libraries[0]["scanned"], false,
        "nothing has walked it: {body}"
    );
    assert_eq!(libraries[1]["id"], walked, "{body}");
    assert_eq!(libraries[1]["name"], "walked", "{body}");
    assert_eq!(
        libraries[1]["scanned"], true,
        "its directory has been walked: {body}"
    );
    assert_eq!(
        body["arrangement"],
        serde_json::json!([{"kind": "library", "id": shelf}, {"kind": "library", "id": walked}]),
        "{body}"
    );
}

/// Spec §4's N through the routes: the account granted Manga is listed Manga
/// alone, though it reaches Kids' directory inside Manga's and so sees Kids'
/// book on Manga's page; the account granted Kids is listed Kids alone.
#[tokio::test]
async fn the_sidebar_lists_the_libraries_granted_and_not_one_reached() {
    let n = test_support::router_over_a_library_nested_in_another();
    let listed = |body: &serde_json::Value| -> Vec<i64> {
        body["libraries"]
            .as_array()
            .expect("a list of libraries")
            .iter()
            .map(|entry| entry["id"].as_i64().expect("an id"))
            .collect()
    };
    let titles = |body: &serde_json::Value| -> Vec<String> {
        body["series"]
            .as_array()
            .expect("a list of series")
            .iter()
            .map(|card| card["title"].as_str().expect("a title").to_owned())
            .collect()
    };

    let manga = get_json(&n.manga_reader, "/api/library/status").await;
    assert_eq!(listed(&manga), vec![n.manga], "{manga}");
    let kids = get_json(&n.kids_reader, "/api/library/status").await;
    assert_eq!(listed(&kids), vec![n.kids], "{kids}");

    let page = get_json(
        &n.manga_reader,
        &format!("/api/library/series?library={}", n.manga),
    )
    .await;
    assert_eq!(titles(&page), ["Kids Book", "Manga Book"], "{page}");
}

/// The arrangement of `router`'s account, saved at `base` through
/// `PUT /api/me/library-arrangement`: one group, `name`, holding
/// `libraries`. Answers the group's id. One account places a library once,
/// so `Kids only` and `Both` are saved one after the other, never together.
async fn saves_group(router: &axum::Router, base: i64, name: &str, libraries: &[i64]) -> i64 {
    let response = test_support::send_json(
        router,
        axum::http::Method::PUT,
        "/api/me/library-arrangement",
        &serde_json::json!({
            "base": base,
            "items": [{"kind": "group", "name": name, "libraries": libraries}],
        }),
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, axum::http::StatusCode::OK, "saves {name}: {body}");
    let saved: serde_json::Value = serde_json::from_str(&body).expect("a JSON arrangement");
    saved["items"]
        .as_array()
        .expect("the saved items")
        .iter()
        .find(|item| item["name"] == name)
        .and_then(|item| item["id"].as_i64())
        .unwrap_or_else(|| panic!("group {name} in {saved}"))
}

/// The ids of the groups `router`'s account has.
async fn group_ids(router: &axum::Router) -> Vec<i64> {
    let arrangement = get_json(router, "/api/me/library-arrangement").await;
    arrangement["items"]
        .as_array()
        .expect("the arrangement's items")
        .iter()
        .filter(|item| item["kind"] == "group")
        .map(|item| item["id"].as_i64().expect("a group's id"))
        .collect()
}

/// A work over [`test_support::router_over_a_library_nested_in_another`],
/// whose works have one edition each.
struct NestedBook {
    work: i64,
    slug: String,
    series: i64,
    edition: String,
}

/// The work `slug`.
fn nested_book(n: &test_support::NestedLibraries, slug: &str) -> NestedBook {
    n.state
        .library
        .conn()
        .query_row(
            "SELECT w.id, w.slug, w.series_id, e.key FROM work w
             JOIN edition e ON e.work_id = w.id WHERE w.slug = ?1",
            [slug],
            |row| {
                Ok(NestedBook {
                    work: row.get(0)?,
                    slug: row.get(1)?,
                    series: row.get(2)?,
                    edition: row.get(3)?,
                })
            },
        )
        .unwrap_or_else(|e| panic!("the work {slug}: {e}"))
}

/// `?group=` narrows the grid to one of the caller's groups: `Kids only`
/// lists Kids' book, and `Both` lists each book once, though Manga's
/// directory and Kids' both reach Kids' book.
#[tokio::test]
async fn the_grid_narrows_to_the_group_the_query_names() {
    let n = test_support::router_over_a_library_nested_in_another();

    let kids_only = saves_group(&n.admin, 0, "Kids only", &[n.kids]).await;
    let grid = get_json(&n.admin, &format!("/api/library/series?group={kids_only}")).await;
    assert_eq!(titles_in(&grid["series"]), ["Kids Book"], "{grid}");

    let both = saves_group(&n.admin, 1, "Both", &[n.kids, n.manga]).await;
    let grid = get_json(&n.admin, &format!("/api/library/series?group={both}")).await;
    assert_eq!(
        titles_in(&grid["series"]),
        ["Kids Book", "Manga Book"],
        "{grid}"
    );
}

/// `?group=` reaches the home lists, search and a series page as
/// `?library=` does: a position on Manga Book is continued under `Both`
/// and not under `Kids only`, whose search finds Kids Book alone and whose
/// Manga Book page is the 404.
#[tokio::test]
async fn home_search_and_a_series_page_narrow_to_the_group() {
    let n = test_support::router_over_a_library_nested_in_another();
    let manga = nested_book(&n, "manga-book-v01");
    put_position(&n.admin, &manga.slug, &manga.edition, 0).await;

    let kids_only = saves_group(&n.admin, 0, "Kids only", &[n.kids]).await;
    let home = get_json(&n.admin, &format!("/api/library/home?group={kids_only}")).await;
    assert_eq!(
        slugs_on(&home, "continuing"),
        Vec::<String>::new(),
        "{home}"
    );
    let hits = get_json(
        &n.admin,
        &format!("/api/library/search?q=Book&group={kids_only}"),
    )
    .await;
    assert_eq!(titles_in(&hits["series"]), ["Kids Book"], "{hits}");
    let page = get(
        &n.admin,
        &format!("/api/library/series/{}?group={kids_only}", manga.series),
    )
    .await;
    assert_eq!(page.status(), axum::http::StatusCode::NOT_FOUND);

    let both = saves_group(&n.admin, 1, "Both", &[n.kids, n.manga]).await;
    let home = get_json(&n.admin, &format!("/api/library/home?group={both}")).await;
    assert_eq!(
        slugs_on(&home, "continuing"),
        std::slice::from_ref(&manga.slug),
        "{home}"
    );
    let page = get_json(
        &n.admin,
        &format!("/api/library/series/{}?group={both}", manga.series),
    )
    .await;
    assert_eq!(page["series"]["id"], manga.series, "{page}");
}

/// **A group keeps the ranked order** of an unnarrowed search: each title
/// matches `moon` at its own tier (`docs/contracts/library-search-ranking.json`),
/// so the ranking alternates between the group's two libraries, and the
/// group's answer is the unnarrowed one's hits from those two, in its order.
#[tokio::test]
async fn search_under_a_group_keeps_the_ranked_order() {
    use taiyaku_library::scan;
    let fixture = test_support::Fixture::new("library-api-group-search-order");
    let library = test_support::library();
    {
        let conn = library.conn();
        for (name, titles) in [
            ("Near", &["Moon", "Blue Moon Rising"][..]),
            ("Far", &["Moon Garden"]),
            ("Outside", &["Moonlight"]),
        ] {
            let dir = fixture.path().join(name);
            for title in titles {
                test_support::write_pages(&dir.join(title).join(format!("{title} - v01")), 2);
            }
            let added = scan::add_root_checked_in(&conn, &dir, scan::InLibrary::Named(name))
                .unwrap_or_else(|e| panic!("adds {name}'s directory: {e:?}"));
            scan::scan_root(&conn, &added.root)
                .unwrap_or_else(|e| panic!("scans {name}'s directory: {e}"));
        }
        taiyaku_library::derive::derive(&conn).expect("derives the library");
    }
    let works = crate::Works::fixed(
        crate::works::from_library(&library).expect("projects the scanned works"),
    );
    let (router, state) = test_support::router_over(library, works, &fixture);
    let library_id = |name: &str| -> i64 {
        state
            .library
            .conn()
            .query_row("SELECT id FROM library WHERE name = ?1", [name], |row| {
                row.get(0)
            })
            .unwrap_or_else(|e| panic!("library {name}: {e}"))
    };
    let pair = saves_group(&router, 0, "Pair", &[library_id("Near"), library_id("Far")]).await;
    let ids = |list: &serde_json::Value| -> Vec<i64> {
        list.as_array()
            .unwrap_or_else(|| panic!("a list: {list}"))
            .iter()
            .map(|card| card["id"].as_i64().expect("an id"))
            .collect()
    };
    let in_pair =
        ids(&get_json(&router, &format!("/api/library/series?group={pair}")).await["series"]);

    let every = get_json(&router, "/api/library/search?q=moon").await;
    let grouped = get_json(&router, &format!("/api/library/search?q=moon&group={pair}")).await;
    let ordered = |list: &serde_json::Value| -> Vec<String> {
        list.as_array()
            .unwrap_or_else(|| panic!("a list: {list}"))
            .iter()
            .map(|card| card["title"].as_str().expect("a title").to_owned())
            .collect()
    };
    assert_eq!(
        ordered(&every["series"]),
        ["Moon", "Moon Garden", "Moonlight", "Blue Moon Rising"],
        "{every}"
    );
    assert_eq!(
        ordered(&grouped["series"]),
        ["Moon", "Moon Garden", "Blue Moon Rising"],
        "{grouped}"
    );
    assert_eq!(
        ids(&grouped["series"]),
        ids(&every["series"])
            .into_iter()
            .filter(|id| in_pair.contains(id))
            .collect::<Vec<_>>()
    );
    let kept: Vec<&serde_json::Value> = every["order"]
        .as_array()
        .expect("the ranked order")
        .iter()
        .filter(|hit| hit["id"].as_i64().is_some_and(|id| in_pair.contains(&id)))
        .collect();
    assert_eq!(kept.len(), 3, "{every}");
    assert_eq!(grouped["order"], serde_json::json!(kept), "{grouped}");
}

/// `?group=` narrows marks as `?library=` does: under `Kids only`, Manga
/// Book is not in the selection's scope and Kids Book is marked; under a group
/// no one has, Kids Book is refused. Under the id of the administrator's
/// `Both`, which names no group of its own, the account granted Manga is
/// refused Manga Book, which it marks unnarrowed.
#[tokio::test]
async fn marks_narrow_to_the_group() {
    use axum::http::StatusCode;
    let n = test_support::router_over_a_library_nested_in_another();
    let kids_only = saves_group(&n.admin, 0, "Kids only", &[n.kids]).await;
    let query = format!("?group={kids_only}");

    for (query, slug, answer) in [
        ("?group=999", "kids-book-v01", StatusCode::CONFLICT),
        (query.as_str(), "manga-book-v01", StatusCode::CONFLICT),
        (query.as_str(), "kids-book-v01", StatusCode::NO_CONTENT),
    ] {
        let book = nested_book(&n, slug);
        let (status, body) = post_marks(
            &n.admin,
            query,
            serde_json::json!({"action": "read", "works": [book.work], "series": []}),
        )
        .await;
        assert_eq!(status, answer, "marking {slug} under {query}: {body}");
    }

    let both = saves_group(&n.admin, 1, "Both", &[n.kids, n.manga]).await;
    let manga = nested_book(&n, "manga-book-v01");
    let mark = serde_json::json!({"action": "read", "works": [manga.work], "series": []});
    assert!(
        !group_ids(&n.manga_reader).await.contains(&both),
        "the Manga reader has no group {both} of its own"
    );
    for (query, answer) in [
        (format!("?group={both}"), StatusCode::CONFLICT),
        (String::new(), StatusCode::NO_CONTENT),
    ] {
        let (status, body) = post_marks(&n.manga_reader, &query, mark.clone()).await;
        assert_eq!(
            status, answer,
            "the Manga reader marking under {query:?}: {body}"
        );
    }
}

/// A mark as unread under `?group=` clears only what the caller's own group
/// narrows to, and no refusal writes a clear. Under the administrator's
/// `Kids only`, an id it has no group under is a 409, Manga Book (outside the
/// group) a 409, `?group=` beside `?library=` a 400, and Kids Book a 204 whose
/// `Taiyaku-Clear` is the one clear written. The Manga reader has no group
/// under the id of the administrator's `Both`, which holds Manga: Manga Book
/// is a 409 under that id and a 204 unnarrowed, so that 409 is for the group
/// being another account's.
#[tokio::test]
async fn an_unread_under_a_group_clears_only_the_groups_works() {
    use axum::http::{Method, StatusCode};
    let n = test_support::router_over_a_library_nested_in_another();
    let kids_only = saves_group(&n.admin, 0, "Kids only", &[n.kids]).await;
    let kids = nested_book(&n, "kids-book-v01");
    let manga = nested_book(&n, "manga-book-v01");
    let clears = || -> Vec<(i64, String)> {
        let conn = n.state.library.conn();
        let mut stmt = conn
            .prepare("SELECT work_id, clear_id FROM progress_clear ORDER BY user_id, work_id")
            .expect("prepares the clears");
        stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .expect("reads the clears")
            .collect::<Result<_, _>>()
            .expect("each clear")
    };
    let unread = |work: i64| serde_json::json!({"action": "unread", "works": [work], "series": []});
    let refused = async |router: &axum::Router, query: &str, work: i64, answer: StatusCode| {
        let before = clears();
        let response = test_support::send_json(
            router,
            Method::POST,
            &format!("/api/library/marks{query}"),
            &unread(work),
        )
        .await;
        let status = response.status();
        assert!(
            response.headers().get("taiyaku-clear").is_none(),
            "no clear id under {query}"
        );
        let body = test_support::body_string(response).await;
        assert_eq!(
            status, answer,
            "marking {work} unread under {query}: {body}"
        );
        assert_eq!(clears(), before, "no clear written under {query}");
    };

    refused(&n.admin, "?group=999", kids.work, StatusCode::CONFLICT).await;
    refused(
        &n.admin,
        &format!("?group={kids_only}"),
        manga.work,
        StatusCode::CONFLICT,
    )
    .await;
    refused(
        &n.admin,
        &format!("?group={kids_only}&library={}", n.kids),
        kids.work,
        StatusCode::BAD_REQUEST,
    )
    .await;
    assert!(clears().is_empty(), "no refusal wrote a clear");

    let response = test_support::send_json(
        &n.admin,
        Method::POST,
        &format!("/api/library/marks?group={kids_only}"),
        &unread(kids.work),
    )
    .await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    let id = response
        .headers()
        .get("taiyaku-clear")
        .expect("the answer names the clear")
        .to_str()
        .expect("a header of ASCII")
        .to_owned();
    assert_eq!(clears(), [(kids.work, id)], "Kids Book alone is cleared");

    let both = saves_group(&n.admin, 1, "Both", &[n.kids, n.manga]).await;
    assert!(
        !group_ids(&n.manga_reader).await.contains(&both),
        "the Manga reader has no group {both} of its own"
    );
    refused(
        &n.manga_reader,
        &format!("?group={both}"),
        manga.work,
        StatusCode::CONFLICT,
    )
    .await;
    let response = test_support::send_json(
        &n.manga_reader,
        Method::POST,
        "/api/library/marks",
        &unread(manga.work),
    )
    .await;
    assert_eq!(
        response.status(),
        StatusCode::NO_CONTENT,
        "the Manga reader marks Manga Book unread unnarrowed"
    );
}

/// `?library=` and `?group=` together are refused, with one copy, on each
/// of the five routes that take both.
#[tokio::test]
async fn a_group_and_a_library_together_are_refused() {
    const BOTH: &str = "a list is narrowed by `library` or by `group`, not both";
    let n = test_support::router_over_a_library_nested_in_another();
    let both = saves_group(&n.admin, 0, "Both", &[n.kids, n.manga]).await;
    let manga = nested_book(&n, "manga-book-v01");
    let query = format!("library={}&group={both}", n.manga);

    for uri in [
        format!("/api/library/home?{query}"),
        format!("/api/library/series?{query}"),
        format!("/api/library/series/{}?{query}", manga.series),
        format!("/api/library/search?q=Book&{query}"),
    ] {
        let response = get(&n.admin, &uri).await;
        let status = response.status();
        let body = test_support::body_string(response).await;
        assert_eq!(
            (status, body.as_str()),
            (axum::http::StatusCode::BAD_REQUEST, BOTH),
            "{uri}"
        );
    }
    let (status, body) = post_marks(
        &n.admin,
        &format!("?{query}"),
        serde_json::json!({"action": "read", "works": [manga.work], "series": []}),
    )
    .await;
    assert_eq!(
        (status, body.as_str()),
        (axum::http::StatusCode::BAD_REQUEST, BOTH),
        "marks"
    );
}

/// **Another account's group narrows to nothing** (spec, "Anti-goals"): the
/// account granted Manga, which opens Manga Book's page unnarrowed, asking
/// for the id of the administrator's `Both`, which names no group of its
/// own, is listed nothing and refused that page.
#[tokio::test]
async fn another_accounts_group_narrows_to_nothing() {
    let n = test_support::router_over_a_library_nested_in_another();
    let both = saves_group(&n.admin, 0, "Both", &[n.kids, n.manga]).await;
    assert!(
        !group_ids(&n.manga_reader).await.contains(&both),
        "the Manga reader has no group {both} of its own"
    );
    let manga = nested_book(&n, "manga-book-v01");
    get_json(
        &n.manga_reader,
        &format!("/api/library/series/{}", manga.series),
    )
    .await;

    let grid = get_json(
        &n.manga_reader,
        &format!("/api/library/series?group={both}"),
    )
    .await;
    assert_eq!(titles_in(&grid["series"]), Vec::<String>::new(), "{grid}");
    assert_eq!(grid["unfiled"], serde_json::json!([]), "{grid}");
    let page = get(
        &n.manga_reader,
        &format!("/api/library/series/{}?group={both}", manga.series),
    )
    .await;
    assert_eq!(page.status(), axum::http::StatusCode::NOT_FOUND);
}

/// **Each account numbers its own groups** (spec, "The arrangement"): the
/// administrator's first group and the Manga reader's are both group 1, and
/// each account's arrangement, status, `?group=1` grid and `?group=1` mark
/// reach its own alone. The administrator's holds Kids, so its grid lists
/// Kids Book and a mark of Manga Book is refused; the reader's holds Manga,
/// whose directory reaches both books, and the mark is taken.
#[tokio::test]
async fn each_account_numbers_its_own_groups() {
    use axum::http::StatusCode;
    let n = test_support::router_over_a_library_nested_in_another();
    assert_eq!(saves_group(&n.admin, 0, "Kids only", &[n.kids]).await, 1);
    assert_eq!(saves_group(&n.manga_reader, 0, "Mine", &[n.manga]).await, 1);
    let manga = nested_book(&n, "manga-book-v01");
    let mark = serde_json::json!({"action": "read", "works": [manga.work], "series": []});

    for (router, items, titles, marked) in [
        (
            &n.admin,
            serde_json::json!([
                {"kind": "group", "id": 1, "name": "Kids only", "libraries": [n.kids]},
                {"kind": "library", "id": n.manga},
            ]),
            vec!["Kids Book"],
            StatusCode::CONFLICT,
        ),
        (
            &n.manga_reader,
            serde_json::json!([{"kind": "group", "id": 1, "name": "Mine", "libraries": [n.manga]}]),
            vec!["Kids Book", "Manga Book"],
            StatusCode::NO_CONTENT,
        ),
    ] {
        let arrangement = get_json(router, "/api/me/library-arrangement").await;
        assert_eq!(
            arrangement,
            serde_json::json!({"revision": 1, "items": items})
        );
        let status = get_json(router, "/api/library/status").await;
        assert_eq!(status["arrangement"], items, "{status}");
        let grid = get_json(router, "/api/library/series?group=1").await;
        assert_eq!(titles_in(&grid["series"]), titles, "{grid}");
        let (status, body) = post_marks(router, "?group=1", mark.clone()).await;
        assert_eq!(status, marked, "marking Manga Book under {items}: {body}");
    }
}

/// `restricted` says whether the caller sees only the libraries granted to
/// it, read through the guard as each request rebuilds the principal. False
/// for an administrator, even one holding a grant (O86), and for a reader
/// seeing every library; true for a reader granted a library, and for one
/// granted none, who is listed no library.
#[tokio::test]
async fn the_status_says_whether_the_caller_sees_only_granted_libraries() {
    let (router, state, _fixture) = test_support::router_over_a_single_scanned_work();
    let library: i64 = {
        let conn = state.library.conn();
        conn.query_row("SELECT library_id FROM library_root", [], |r| r.get(0))
            .expect("the fixture's one library")
    };
    let status = || async { get_json(&router, "/api/library/status").await };
    let write = |sql: &str| {
        let conn = state.library.conn();
        conn.execute_batch(sql).expect(sql);
    };

    let body = status().await;
    assert_eq!(body["restricted"], false, "an administrator: {body}");

    {
        let conn = state.library.conn();
        taiyaku_library::account::grant_library(&conn, 1, library).expect("grants");
    }
    let body = status().await;
    assert_eq!(
        body["restricted"], false,
        "an administrator holding a grant: {body}"
    );

    write("UPDATE user SET role = 'user' WHERE id = 1");
    let body = status().await;
    assert_eq!(
        body["restricted"], true,
        "a reader granted a library: {body}"
    );
    assert_eq!(
        body["libraries"].as_array().map(Vec::len),
        Some(1),
        "{body}"
    );

    write("DELETE FROM user_library WHERE user_id = 1");
    let body = status().await;
    assert_eq!(body["restricted"], true, "a reader granted none: {body}");
    assert_eq!(body["libraries"], serde_json::json!([]), "{body}");

    write("UPDATE user SET every_library = 1 WHERE id = 1");
    let body = status().await;
    assert_eq!(
        body["restricted"], false,
        "a reader seeing every library: {body}"
    );
    assert_eq!(
        body["libraries"].as_array().map(Vec::len),
        Some(1),
        "{body}"
    );
}

/// The three series [`test_support::router_over_three_unrelated_series`]
/// scans, by id, once [`plant_titles`] has given each more than one title.
struct Titled {
    gotoubun: i64,
    kaguya: i64,
    oshinoko: i64,
}

/// Each series' titles as `/api/library/series/{id}` must carry them, in the
/// order they were written: `(title, kind, primary)`. The first entry of each
/// is the row derivation wrote.
const GOTOUBUN: &[(&str, &str, bool)] = &[
    ("Go-Toubun no Hanayome", "romaji", false),
    ("五等分の花嫁", "native", true),
    ("The Quintessential Quintuplets", "english", false),
];
const KAGUYA: &[(&str, &str, bool)] = &[
    ("Kaguya-sama wa Kokurasetai", "romaji", true),
    ("かぐや様は告らせたい", "native", false),
    ("Kaguya-sama: Love Is War", "alt", false),
];
const OSHINOKO: &[(&str, &str, bool)] = &[
    ("Oshi no Ko", "alt", true),
    ("【推しの子】", "native", false),
];

/// Titles planted beside the one derivation gave each series.
///
/// **Derivation's own row stays in, on every series.** It is `hand = 0` with
/// `kind` at its `alt` default; Go-Toubun's and Kaguya's are re-kinded, and
/// Oshi no Ko's is left exactly as `derive` wrote it. `librarydoc::of`
/// projects only `hand = 1` titles (O80), while `set_series_titles` deletes
/// every row, derivation's included — so a read path answering the
/// document's list would drop the one title nobody typed, and the round trip
/// below would delete it.
///
/// **The ids are checked against the grid, not assumed.** A native primary
/// title sorts after every romaji one, so Go-Toubun, derived first with the
/// lowest id, lists last. The assertion at the end is what says no series' id
/// equals its position in the grid, counted from nought or from one, so a read
/// that found a series by its place in a list could not pass by coincidence.
///
/// **Nor does a work's id equal its series' id**, for Kaguya and Oshi no Ko:
/// the fixture's second Go-Toubun volume moves them apart, and the check below
/// says so. Go-Toubun's first work keeps id 1 beside series 1, which is why the
/// check names the other two and the shape test reads all three.
async fn plant_titles(router: &axum::Router, state: &crate::ServeState) -> Titled {
    let titled = {
        let conn = state.library.conn();
        let id = |sort_title: &str| -> i64 {
            conn.query_row(
                "SELECT id FROM series WHERE sort_title = ?1",
                [sort_title],
                |row| row.get(0),
            )
            .unwrap_or_else(|e| panic!("the fixture's `{sort_title}` series: {e}"))
        };
        let titled = Titled {
            gotoubun: id("Go-Toubun no Hanayome"),
            kaguya: id("Kaguya-sama wa Kokurasetai"),
            oshinoko: id("Oshi no Ko"),
        };
        for series_id in [titled.kaguya, titled.oshinoko] {
            let sharing: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM work WHERE series_id = ?1 AND id = ?1",
                    [series_id],
                    |row| row.get(0),
                )
                .expect("counts the series' works that carry its id");
            assert_eq!(
                sharing, 0,
                "series {series_id} holds a work with its own id, so a read that \
                 took a work's id for the series' would find the right titles by \
                 coincidence"
            );
        }
        for (series_id, primary) in [(titled.gotoubun, false), (titled.kaguya, true)] {
            let rekinded = conn
                .execute(
                    "UPDATE series_title SET kind = 'romaji', is_primary = ?1
                      WHERE series_id = ?2 AND hand = 0",
                    rusqlite::params![primary, series_id],
                )
                .expect("re-kinds derivation's title");
            assert_eq!(rekinded, 1, "series {series_id} holds one derived title");
        }
        for (series_id, want) in [
            (titled.gotoubun, GOTOUBUN),
            (titled.kaguya, KAGUYA),
            (titled.oshinoko, OSHINOKO),
        ] {
            for (title, kind, primary) in &want[1..] {
                conn.execute(
                    "INSERT INTO series_title (series_id, title, kind, is_primary, hand)
                     VALUES (?1, ?2, ?3, ?4, 1)",
                    rusqlite::params![series_id, title, kind, primary],
                )
                .expect("plants a hand title");
            }
        }
        titled
    };

    let grid = get_json(router, "/api/library/series").await;
    let listed = grid["series"].as_array().expect("the grid lists series");
    assert_eq!(listed.len(), 3, "the fixture's three series: {grid}");
    for (at, series) in listed.iter().enumerate() {
        let id = series["id"].as_i64().expect("a series id");
        let at = i64::try_from(at).expect("a small position");
        assert!(
            id != at && id != at + 1,
            "series {id} lists at position {at}, so a read that looked a series \
             up by its place in a list would find the right one by coincidence: \
             {grid}"
        );
    }
    titled
}

/// `series.titles` from `/api/library/series/{id}`, panicking with the whole
/// body when it is not an array.
async fn titles_of(router: &axum::Router, series_id: i64) -> Vec<serde_json::Value> {
    let body = get_json(router, &format!("/api/library/series/{series_id}")).await;
    body["series"]["titles"]
        .as_array()
        .unwrap_or_else(|| panic!("series {series_id} carries no `titles` array: {body}"))
        .clone()
}

/// Each entry of `got` against `want`, field by field, with nothing beside
/// those three fields, then the count.
fn assert_titles(series_id: i64, got: &[serde_json::Value], want: &[(&str, &str, bool)]) {
    for (at, (title, kind, primary)) in want.iter().enumerate() {
        let entry = got
            .get(at)
            .unwrap_or_else(|| panic!("series {series_id} has no title {at}, `{title}`: {got:?}"));
        assert_eq!(
            entry["title"], *title,
            "series {series_id}, title {at}: its text: {entry}"
        );
        assert_eq!(
            entry["kind"], *kind,
            "series {series_id}, title {at}: its kind: {entry}"
        );
        assert_eq!(
            entry["primary"], *primary,
            "series {series_id}, title {at}: whether it is primary: {entry}"
        );
        assert_eq!(
            entry.as_object().map(serde_json::Map::len),
            Some(3),
            "series {series_id}, title {at}: exactly `title`, `kind` and \
             `primary`: {entry}"
        );
    }
    assert_eq!(
        got.len(),
        want.len(),
        "series {series_id}'s titles: {got:?}"
    );
}

/// **O83.** `/api/library/series/{id}` carries every title the series holds,
/// each in the `{title, kind, primary}` shape `PATCH /api/library/series/{id}`
/// takes. That route replaces the whole set, and `SeriesCard.title` is one
/// string, the primary title, so without this a screen could only send a list that drops
/// the series' other titles.
///
/// All three series are asked for, so a read answering a fixed id, or a
/// neighbour's titles, is wrong for at least two of them.
#[tokio::test]
async fn one_series_carries_each_of_its_titles_in_the_shape_the_patch_route_takes() {
    let (router, state, _fixture) = test_support::router_over_three_unrelated_series();
    let titled = plant_titles(&router, &state).await;

    for (series_id, want) in [
        (titled.gotoubun, GOTOUBUN),
        (titled.kaguya, KAGUYA),
        (titled.oshinoko, OSHINOKO),
    ] {
        assert_titles(series_id, &titles_of(&router, series_id).await, want);
    }
}

/// **O83's round trip.** Read a series' titles, correct the romaji one, send
/// the whole list back, and read again: the native and alt titles come back
/// as they went, `kind` and `primary` included, and neither other series'
/// titles move.
#[tokio::test]
async fn a_series_titles_read_corrected_and_sent_back_whole_keep_every_other_title() {
    let (router, state, _fixture) = test_support::router_over_three_unrelated_series();
    let ids = plant_titles(&router, &state).await;
    let corrected = "Kaguya-sama wa Kokurasetai: Tensai-tachi no Ren'ai Zunousen";

    let mut titles = titles_of(&router, ids.kaguya).await;
    let romaji: Vec<usize> = titles
        .iter()
        .enumerate()
        .filter(|(_, title)| title["kind"] == "romaji")
        .map(|(at, _)| at)
        .collect();
    assert_eq!(romaji, [0], "one romaji title, first: {titles:?}");
    titles[0]["title"] = corrected.into();

    let response = test_support::send_json(
        &router,
        axum::http::Method::PATCH,
        &format!("/api/library/series/{}", ids.kaguya),
        &serde_json::json!({ "titles": titles }),
    )
    .await;
    let status = response.status();
    let text = test_support::body_string(response).await;
    assert_eq!(status, axum::http::StatusCode::OK, "{text}");

    assert_titles(
        ids.kaguya,
        &titles_of(&router, ids.kaguya).await,
        &[(corrected, "romaji", true), KAGUYA[1], KAGUYA[2]],
    );
    assert_titles(
        ids.gotoubun,
        &titles_of(&router, ids.gotoubun).await,
        GOTOUBUN,
    );
    assert_titles(
        ids.oshinoko,
        &titles_of(&router, ids.oshinoko).await,
        OSHINOKO,
    );
}

/// **O114.** O83's drive, as a test: Kaguya's derived romaji title corrected
/// through `PATCH /api/library/series/{id}` and the root scanned again, which
/// must leave the same three series, Kaguya's volume on its series, and the
/// corrected titles on it.
#[tokio::test]
async fn a_rescan_after_a_series_titles_correction_keeps_the_series_its_work_and_its_titles() {
    let (router, state, _fixture) = test_support::router_over_three_unrelated_series();
    let ids = plant_titles(&router, &state).await;
    let corrected = "Kaguya-sama wa Kokurasetai: Tensai-tachi no Ren'ai Zunousen";

    let mut titles = titles_of(&router, ids.kaguya).await;
    assert_eq!(
        titles[0]["title"], "Kaguya-sama wa Kokurasetai",
        "the first entry is the text the files gave the series: {titles:?}"
    );
    titles[0]["title"] = corrected.into();
    let response = test_support::send_json(
        &router,
        axum::http::Method::PATCH,
        &format!("/api/library/series/{}", ids.kaguya),
        &serde_json::json!({ "titles": titles }),
    )
    .await;
    let status = response.status();
    let text = test_support::body_string(response).await;
    assert_eq!(status, axum::http::StatusCode::OK, "{text}");

    {
        let conn = state.library.conn();
        for root in taiyaku_library::scan::roots(&conn).expect("reads the roots") {
            taiyaku_library::scan::scan_root(&conn, &root).expect("rescans the root");
        }
        taiyaku_library::derive::derive(&conn).expect("derives again");
    }

    let grid = get_json(&router, "/api/library/series").await;
    let mut listed: Vec<i64> = grid["series"]
        .as_array()
        .expect("the grid lists series")
        .iter()
        .map(|series| series["id"].as_i64().expect("a series id"))
        .collect();
    listed.sort_unstable();
    let mut want = vec![ids.gotoubun, ids.kaguya, ids.oshinoko];
    want.sort_unstable();
    assert_eq!(
        listed, want,
        "the same three series, and no second Kaguya: {grid}"
    );
    let one = get_json(&router, &format!("/api/library/series/{}", ids.kaguya)).await;
    assert_eq!(
        one["works"].as_array().map(Vec::len),
        Some(1),
        "Kaguya's volume stays on series {}: {one}",
        ids.kaguya
    );
    assert_titles(
        ids.kaguya,
        &titles_of(&router, ids.kaguya).await,
        &[(corrected, "romaji", true), KAGUYA[1], KAGUYA[2]],
    );
    assert_titles(
        ids.gotoubun,
        &titles_of(&router, ids.gotoubun).await,
        GOTOUBUN,
    );
    assert_titles(
        ids.oshinoko,
        &titles_of(&router, ids.oshinoko).await,
        OSHINOKO,
    );
}

/// The principal `auth::guard` leaves for the fixture account demoted to a
/// reader with `access`, for a handler called directly. An administrator's
/// access is always `Every` (O86), so a reader is what makes
/// `Access::roots(vec![1])` a restriction.
fn a_reader_with(access: Access) -> crate::auth::Principal {
    crate::auth::Principal {
        user_id: 1,
        role: crate::auth::Role::User,
        can_download: true,
        can_stream: true,
        can_stamp: false,
        access,
        visitor: false,
    }
}

/// **No browse route stalls the runtime** — O116: the property
/// `routes::tests::no_works_route_stalls_the_runtime` and
/// `curation::tests::no_curation_route_stalls_the_runtime` hold for their
/// modules, held for this one.
///
/// **Each access, because none is spared here.** `Every` is answered
/// without the library by `routes::on_the_grant`, but `browse` applies a grant
/// in SQL, so every browse request reads the library whatever the caller holds.
///
/// **Every call is asserted to answer as it does for a reader who can see the
/// series**, so none is free for having been refused, except under `Only`
/// with no directory: there the series, the work and the cover each answer the
/// 404 one outside the grant gets, after asking the library. Every member of
/// the series' one work is under root 1.
///
/// **The watchdog measures each call's first wait on the library's mutex**
/// ([`test_support::the_runtime_stalls_on`]). `series` and `one_series` each
/// ask two questions, so a second wait on the async worker after the first
/// would pass here; each asks both in one trip.
#[tokio::test(flavor = "current_thread")]
async fn no_browse_route_stalls_the_runtime() {
    use crate::library_api::{GridQuery, HomeQuery, SearchQuery, SeriesQuery};
    use axum::extract::{Extension, Path as AxPath, Query, State};
    use axum::http::StatusCode;
    use std::sync::Arc;

    let (_router, state, _fixture) = test_support::router_over_a_scanned_work_in_a_series();
    // Read before any watchdog holds the mutex: this is the fixture, not the
    // measurement.
    let slug: String = {
        let conn = state.library.conn();
        test_support::plant_root(&conn, 1, "/held");
        conn.execute("UPDATE member SET root_id = 1", [])
            .expect("puts every member under root 1");
        conn.query_row("SELECT slug FROM work", [], |row| row.get(0))
            .expect("the fixture's one work")
    };
    let library = Arc::clone(&state.library);
    let mut stalled_on = Vec::new();

    for (grant, access) in [
        ("granted root 1", Access::roots(vec![1])),
        ("every library", Access::Every),
        ("granted nothing", Access::roots(Vec::new())),
    ] {
        let who = || Extension(a_reader_with(access.clone()));
        let found = |status| {
            if access == Access::roots(Vec::new()) {
                StatusCode::NOT_FOUND
            } else {
                status
            }
        };
        let calls: Vec<(&str, StatusCode, _)> = vec![
            (
                "home",
                StatusCode::OK,
                Box::pin(crate::library_api::home(
                    State(Arc::clone(&state)),
                    who(),
                    Query(HomeQuery {
                        library: None,
                        group: None,
                    }),
                ))
                    as std::pin::Pin<Box<dyn std::future::Future<Output = _> + Send>>,
            ),
            (
                "series",
                StatusCode::OK,
                Box::pin(crate::library_api::series(
                    State(Arc::clone(&state)),
                    who(),
                    Query(GridQuery {
                        library: None,
                        group: None,
                        root: None,
                    }),
                )),
            ),
            (
                "one_series",
                found(StatusCode::OK),
                Box::pin(crate::library_api::one_series(
                    State(Arc::clone(&state)),
                    who(),
                    axum::http::Extensions::new(),
                    AxPath(1),
                    Query(SeriesQuery {
                        library: None,
                        group: None,
                    }),
                )),
            ),
            (
                "work",
                found(StatusCode::OK),
                Box::pin(crate::library_api::work(
                    State(Arc::clone(&state)),
                    who(),
                    axum::http::Extensions::new(),
                    AxPath(slug.clone()),
                )),
            ),
            (
                "search",
                StatusCode::OK,
                Box::pin(crate::library_api::search(
                    State(Arc::clone(&state)),
                    who(),
                    Query(SearchQuery {
                        q: "Scanned".to_string(),
                        library: None,
                        group: None,
                    }),
                )),
            ),
            (
                "cover",
                found(StatusCode::TEMPORARY_REDIRECT),
                Box::pin(crate::custom_covers::get_series_cover(
                    State(Arc::clone(&state)),
                    who(),
                    AxPath(1),
                    Query(Vec::new()),
                    axum::http::HeaderMap::new(),
                )),
            ),
            (
                "status",
                StatusCode::OK,
                Box::pin(crate::library_api::status(State(Arc::clone(&state)), who())),
            ),
        ];
        for (handler, expected, call) in calls {
            let (stalled, response) = test_support::the_runtime_stalls_on(&library, call).await;
            let call = format!("library_api::{handler}, {grant}");
            if stalled {
                stalled_on.push(call.clone());
            }
            let status = response.status();
            assert_eq!(
                status,
                expected,
                "{call}: {}",
                test_support::body_string(response).await
            );
        }
    }

    assert!(
        stalled_on.is_empty(),
        "these took the library on the async worker: {stalled_on:?}"
    );
}

/// `address` asked for at the smallest cover size, as the web client's
/// `coverSources` adds `w` to it.
fn at_a_cover_size(address: &str) -> String {
    let join = if address.contains('?') { '&' } else { '?' };
    format!("{address}{join}w=256")
}

/// **Every cover address the list answers carry is kept for good by the
/// thumbnail route**: fetched at a cover size, each is a `200` sent
/// `COVER_CACHE_CONTROL`, which the route sends only for a `v` equal to the
/// version of the page it serves. So the hash and the offset an answer
/// versions its address by are the ones the route locates page 0 in.
///
/// The grid's row, a series page's own row, a search hit, and every edition
/// card of the series page and of home's `added` list. A series row's address
/// is the `307`'s target with the version added.
///
/// Over a scanned library, so the hashes are the scan's and the served
/// registry is projected from the rows the answers read.
#[tokio::test]
async fn every_cover_address_the_list_answers_carry_is_kept_for_good_by_the_thumbnail_route() {
    let (router, state, _fixture) =
        test_support::router_over_two_scanned_volumes_of_decodable_pages();
    let series_id: i64 = {
        let conn = state.library.conn();
        conn.query_row("SELECT id FROM series", [], |row| row.get(0))
            .expect("the fixture's one series")
    };
    let grid = get_json(&router, "/api/library/series").await;
    let one = get_json(&router, &format!("/api/library/series/{series_id}")).await;
    let hits = get_json(&router, "/api/library/search?q=Hanayome").await;
    let home = get_json(&router, "/api/library/home").await;

    let address = |what: &str, value: &serde_json::Value| -> (String, String) {
        let address = value
            .as_str()
            .unwrap_or_else(|| panic!("{what}: a cover address, not {value}"));
        (what.to_string(), address.to_string())
    };
    let rows = [
        address("the grid's row", &grid["series"][0]["cover"]),
        address("the series page's own row", &one["series"]["cover"]),
        address("the search hit", &hits["series"][0]["cover"]),
    ];
    let mut cards = Vec::new();
    for (list, works) in [
        ("the series page", &one["works"]),
        ("home's added", &home["added"]),
    ] {
        let works = works.as_array().unwrap_or_else(|| panic!("{list}: works"));
        assert_eq!(works.len(), 2, "{list}: both volumes");
        for work in works {
            for edition in work["editions"].as_array().expect("editions") {
                let what = format!("{list}: {} {}", work["slug"], edition["key"]);
                cards.push(address(&what, &edition["cover"]));
            }
        }
    }
    assert_eq!(cards.len(), 4, "one edition of each volume, in each list");

    let redirect = get(&router, &format!("/api/library/series/{series_id}/cover")).await;
    assert_eq!(
        redirect.status(),
        axum::http::StatusCode::TEMPORARY_REDIRECT
    );
    let target = redirect.headers()[axum::http::header::LOCATION]
        .to_str()
        .expect("ascii")
        .to_string();
    for (what, address) in &rows {
        assert_eq!(
            address.split_once("?v=").map(|(path, _)| path),
            Some(target.as_str()),
            "{what}: the 307's target, versioned"
        );
    }

    for (what, address) in rows.iter().chain(&cards) {
        let uri = at_a_cover_size(address);
        let response = get(&router, &uri).await;
        let status = response.status();
        let cache = response
            .headers()
            .get(axum::http::header::CACHE_CONTROL)
            .and_then(|value| value.to_str().ok())
            .unwrap_or_default()
            .to_string();
        assert_eq!(
            (status, cache.as_str()),
            (
                axum::http::StatusCode::OK,
                crate::routes::COVER_CACHE_CONTROL
            ),
            "{what}: {uri}"
        );
    }
}

/// A PDF edition's cover addresses, its series row's and its edition card's,
/// are versioned with its page 0 member's render tag (PDF spec §5), and the
/// thumbnail route keeps each for good: without the tag the route would
/// revalidate it, and with it a changed renderer is a new address. A build
/// that reads no PDF makes no work of one.
#[tokio::test]
async fn a_pdf_editions_cover_addresses_carry_its_render_tag_and_are_kept_for_good() {
    let (router, state, _fixture) = test_support::router_over_a_scanned_pdf();
    let held = test_support::edition_holding(&state, "Colours v01.pdf");
    if !taiyaku_read::Format::Pdf.is_readable() {
        assert_eq!(held, None, "a build that reads no PDF makes no work of one");
        return;
    }
    let (slug, key) = held.expect("the PDF is an edition");
    let work = state.works.get(&slug).expect("the work is served");
    let member = work.sidecar().editions[&key].members[0].clone();
    let signature =
        taiyaku_read::reader_signature("pdf").expect("a build that reads PDFs signs them");
    let tag = format!(
        "x{}",
        &taiyaku_read::test_support::sha256_hex(signature.as_bytes())[..8]
    );
    let series_id: i64 = {
        let conn = state.library.conn();
        conn.query_row("SELECT id FROM series", [], |row| row.get(0))
            .expect("the fixture's one series")
    };
    let grid = get_json(&router, "/api/library/series").await;
    let one = get_json(&router, &format!("/api/library/series/{series_id}")).await;
    for (what, address) in [
        ("the grid's row", &grid["series"][0]["cover"]),
        (
            "the series page's card",
            &one["works"][0]["editions"][0]["cover"],
        ),
    ] {
        let address = address
            .as_str()
            .unwrap_or_else(|| panic!("{what}: a cover address, not {address}"));
        assert!(
            address.ends_with(&format!("-{tag}")),
            "{what}: {address} ends with the render tag"
        );
        assert_eq!(
            address,
            super::cover_address(&slug, &key, &member.sha256, Some(&tag)),
            "{what}"
        );
        let uri = at_a_cover_size(address);
        let response = get(&router, &uri).await;
        let cache = response
            .headers()
            .get(axum::http::header::CACHE_CONTROL)
            .and_then(|value| value.to_str().ok())
            .unwrap_or_default()
            .to_string();
        assert_eq!(
            (response.status(), cache.as_str()),
            (
                axum::http::StatusCode::OK,
                crate::routes::COVER_CACHE_CONTROL
            ),
            "{what}: {uri}"
        );
    }
}

/// A cover address's segments are encoded as `encodeURIComponent` encodes a
/// component, which leaves `-_.!~*'()` as they are, and its `v` is the cover
/// version of page 0 of the member named.
#[test]
fn a_cover_address_encodes_its_segments_as_encode_uri_component_does() {
    assert_eq!(
        super::cover_address("a b_c.d-e", "en (scan)/é!*'~", "abc", None),
        format!(
            "/api/works/a%20b_c.d-e/en%20(scan)%2F%C3%A9!*'~/pages/0/thumb?v={}",
            crate::cover::cover_version("abc", 0, None)
        )
    );
}

/// A member's `sha256` is what its sidecar says, so the version is encoded as
/// a segment is: a hash holding `&`, `+`, a space or `#` would otherwise end
/// `v`, or the query, early, or read as other text.
#[test]
fn a_cover_address_encodes_its_version() {
    let version = crate::cover::cover_version("x&y+z #", 0, None);
    assert_eq!(
        super::cover_address("w", "en", "x&y+z #", None),
        format!(
            "/api/works/w/en/pages/0/thumb?v={}",
            version
                .replace('&', "%26")
                .replace('+', "%2B")
                .replace(' ', "%20")
                .replace('#', "%23")
        )
    );
}

/// The address `cover_address`, which the answers call, builds for a hash
/// that is not hex, as an imported sidecar may hold, is one the thumbnail
/// route keeps for good.
#[tokio::test]
async fn a_cover_address_for_a_hash_that_is_not_hex_is_kept_for_good() {
    let (state, _fixture) = test_support::state_with_tall_pages_hashed("x&y+z");
    let router = test_support::authenticating(crate::build_router(state.clone()), &state.library);
    let uri = at_a_cover_size(&super::cover_address("w", "a", "x&y+z", None));
    let response = get(&router, &uri).await;
    let cache = response
        .headers()
        .get(axum::http::header::CACHE_CONTROL)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default()
        .to_string();
    assert_eq!(
        (response.status(), cache.as_str()),
        (
            axum::http::StatusCode::OK,
            crate::routes::COVER_CACHE_CONTROL
        ),
        "{uri}"
    );
}

/// A work card carries a range's end under its own key, and `null` for a
/// single volume, so a screen can name a range by both its ends.
#[test]
fn a_work_card_carries_the_end_of_its_range() {
    let card = |volume_end| taiyaku_library::browse::WorkCard {
        id: 7,
        slug: "w".into(),
        title: "W".into(),
        volume: Some(1.0),
        volume_end,
        editions: Vec::new(),
        aligned: false,
        pages: 2,
        opens: "en".into(),
        unread: true,
        finished: false,
        author: None,
        custom_cover_sha256: None,
        cleared: None,
        place: None,
        issue: None,
        issue_track: None,
    };
    assert_eq!(
        (
            super::work_json(&card(Some(3.0)))
                .get("volume_end")
                .cloned(),
            super::work_json(&card(None)).get("volume_end").cloned()
        ),
        (Some(serde_json::json!(3.0)), Some(serde_json::Value::Null)),
    );
}

/// A part-read work's card carries its place as `place`, its page and
/// percent; a card with none has no such key.
#[test]
fn work_json_carries_place_only_when_part_read() {
    use taiyaku_library::browse::{Place, WorkCard};
    let card = |place| WorkCard {
        id: 7,
        slug: "w".into(),
        title: "W".into(),
        volume: Some(1.0),
        volume_end: None,
        editions: Vec::new(),
        aligned: false,
        pages: 40,
        opens: "en".into(),
        unread: false,
        finished: false,
        author: None,
        custom_cover_sha256: None,
        cleared: None,
        place,
        issue: None,
        issue_track: None,
    };
    assert_eq!(
        super::work_json(&card(Some(Place {
            page: 19,
            percent: 40
        })))
        .get("place"),
        Some(&serde_json::json!({"page": 19, "percent": 40}))
    );
    assert_eq!(super::work_json(&card(None)).get("place"), None);
}

/// An issue says which it is under one key, which any other work goes without, as
/// it does the run of a book with no number where it is in none.
#[test]
fn a_work_card_says_which_issue_it_is() {
    use taiyaku_library::browse::{IssueCard, WorkCard};

    let card = |issue, issue_track| WorkCard {
        id: 7,
        slug: "w".into(),
        title: "W".into(),
        volume: None,
        volume_end: None,
        editions: Vec::new(),
        aligned: false,
        pages: 24,
        opens: "en".into(),
        unread: true,
        finished: false,
        author: None,
        custom_cover_sha256: None,
        cleared: None,
        place: None,
        issue,
        issue_track,
    };
    let said = |issue, issue_track| {
        let json = super::work_json(&card(issue, issue_track));
        (json.get("issue").cloned(), json.get("issue_track").cloned())
    };
    let issue = |title: &str, track, tag: Option<&str>| IssueCard {
        number: "24A".into(),
        title: title.into(),
        track,
        tag: tag.map(str::to_owned),
    };

    assert_eq!(
        said(Some(issue("Batman", Some(0), Some("#24A"))), None),
        (
            Some(serde_json::json!({
                "number": "24A", "title": "Batman", "track": 0, "tag": "#24A",
            })),
            None
        )
    );
    assert_eq!(
        said(Some(issue("Batman Annual", None, None)), None),
        (
            Some(serde_json::json!({
                "number": "24A", "title": "Batman Annual", "track": null, "tag": null,
            })),
            None
        )
    );
    assert_eq!(said(None, Some(1)), (None, Some(serde_json::json!(1))));
    assert_eq!(said(None, None), (None, None));
}

/// A series row's `cover` is null when the series has no cover edition, or
/// when that edition holds no page; an edition card's is null when it holds no
/// page. Otherwise each is its page 0's address.
#[test]
fn a_cover_with_no_page_zero_is_null() {
    use taiyaku_library::browse::{CoverTarget, EditionCard, SeriesCard, WorkCard};
    let target = |page: Option<&str>| CoverTarget {
        work_id: 7,
        slug: "w".into(),
        edition: "en".into(),
        page_zero_sha256: page.map(str::to_string),
        page_zero_path: page.map(|_| "w/en/W v01.cbz".to_string()),
        work_custom_cover_sha256: None,
        edition_custom_cover_sha256: None,
    };
    let row = |cover: Option<CoverTarget>| SeriesCard {
        id: 1,
        title: "S".into(),
        works: 1,
        editions: 1,
        aligned: 0,
        cover_work: None,
        added: 7,
        unread: 1,
        finished: 0,
        cover,
        author: None,
        custom_cover_sha256: None,
    };
    assert_eq!(
        super::series_json(&row(None))["cover"],
        serde_json::Value::Null
    );
    assert_eq!(
        super::series_json(&row(Some(target(None))))["cover"],
        serde_json::Value::Null
    );
    assert_eq!(
        super::series_json(&row(Some(target(Some("abc")))))["cover"],
        super::cover_address("w", "en", "abc", None)
    );

    let card = |key: &str, page: Option<&str>| EditionCard {
        key: key.into(),
        label: key.into(),
        members: 1,
        pages: 2,
        missing: 0,
        page_zero_sha256: page.map(str::to_string),
        page_zero_path: page.map(|_| format!("w/{key}/W v01.cbz")),
        book: false,
        author: None,
        custom_cover_sha256: None,
    };
    let work = WorkCard {
        id: 7,
        slug: "w".into(),
        title: "W".into(),
        volume: Some(1.0),
        volume_end: None,
        editions: vec![
            card("en", None),
            card("fr", Some("abc")),
            card("raw", Some("def")),
        ],
        aligned: false,
        pages: 2,
        opens: "en".into(),
        unread: true,
        finished: false,
        author: None,
        custom_cover_sha256: None,
        cleared: None,
        place: None,
        issue: None,
        issue_track: None,
    };
    let editions = &super::work_json(&work)["editions"];
    assert_eq!(editions[0]["cover"], serde_json::Value::Null);
    assert_eq!(
        editions[1]["cover"],
        super::cover_address("w", "fr", "abc", None)
    );
    assert_eq!(
        editions[2]["cover"],
        super::cover_address("w", "raw", "def", None)
    );
}

/// Spec §3.8's cover version, over
/// [`test_support::router_over_an_edition_merged_from_two_libraries`].
mod narrowing {
    use super::*;
    use crate::test_support::{EditionMergedFromTwoLibraries, Reader};

    /// Every cover address `reader`'s grid, series page and home carry under
    /// `query`, each named by where it was found.
    async fn cover_addresses(
        merged: &EditionMergedFromTwoLibraries,
        reader: Reader,
        query: &str,
    ) -> Vec<(String, String)> {
        let router = merged.router(reader);
        let grid = get_json(router, &format!("/api/library/series{query}")).await;
        let id = &grid["series"][0]["id"];
        let one = get_json(router, &format!("/api/library/series/{id}{query}")).await;
        let home = get_json(router, &format!("/api/library/home{query}")).await;
        let mut addresses = Vec::new();
        for (what, value) in [
            ("the grid's row", &grid["series"][0]["cover"]),
            ("the series page's own row", &one["series"]["cover"]),
        ] {
            addresses.push((what.to_string(), value.to_string()));
        }
        for (list, works) in [
            ("the series page", &one["works"]),
            ("home's added", &home["added"]),
        ] {
            for work in works.as_array().unwrap_or_else(|| panic!("{list}: works")) {
                for edition in work["editions"].as_array().expect("editions") {
                    addresses.push((
                        format!("{list}: {}", edition["key"]),
                        edition["cover"].to_string(),
                    ));
                }
            }
        }
        addresses
            .into_iter()
            .map(|(what, address)| {
                let address: String = serde_json::from_str(&address).unwrap_or_else(|_| {
                    panic!("{reader:?} {query} {what}: an address, not {address}")
                });
                (format!("{reader:?} {query} {what}"), address)
            })
            .collect()
    }

    /// `raw`'s member `file`'s sha256, from the sidecar every account shares.
    fn sha_of(merged: &EditionMergedFromTwoLibraries, file: &str) -> String {
        let work = merged.state.find_blocking(&merged.slug).expect("the work");
        let sidecar = work.sidecar();
        sidecar.editions["raw"]
            .members
            .iter()
            .find(|member| member.path.ends_with(file))
            .unwrap_or_else(|| panic!("no member {file}"))
            .sha256
            .clone()
    }

    /// The pairs `reader`'s work document carries, and the alignments its
    /// `/api/library/works/{slug}` lists with their counts.
    async fn alignments_of(
        merged: &EditionMergedFromTwoLibraries,
        reader: Reader,
    ) -> (Vec<(String, String)>, Vec<serde_json::Value>) {
        let router = merged.router(reader);
        let document = get_json(router, &format!("/api/works/{}", merged.slug)).await;
        let pairs = document["alignments"]
            .as_array()
            .expect("the document's alignments")
            .iter()
            .map(|a| (a["from"].to_string(), a["to"].to_string()))
            .collect();
        let detail = get_json(router, &format!("/api/library/works/{}", merged.slug)).await;
        let listed = detail["alignments"]
            .as_array()
            .expect("the work's alignments")
            .clone();
        (pairs, listed)
    }

    /// An alignment's `slots` and `paired` count its editions in the full
    /// numbering, so the library route lists one only when both its editions
    /// are seen whole, the pairs the work document carries: Manga, who sees
    /// `raw` narrowed, is told neither `raw`↔`en` nor its 9 slots, from which
    /// part2's size follows. The work card's `aligned` says the same.
    #[tokio::test]
    async fn the_work_route_lists_only_the_alignments_the_work_document_carries() {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        let (_, everything) = alignments_of(&merged, Reader::Administrator).await;
        assert_eq!(
            everything,
            [
                serde_json::json!({"from": "en", "to": "fr", "verdict": "sound", "slots": 5, "paired": 5}),
                serde_json::json!({"from": "raw", "to": "en", "verdict": "sound", "slots": 9, "paired": 7}),
            ],
            "the fixture: both alignments carry counts, raw's over its full 9 slots"
        );

        let raw_en = (r#""raw""#.to_string(), r#""en""#.to_string());
        let en_fr = (r#""en""#.to_string(), r#""fr""#.to_string());
        for (reader, pairs) in [
            (Reader::Administrator, vec![raw_en.clone(), en_fr.clone()]),
            (Reader::Both, vec![raw_en.clone(), en_fr.clone()]),
            (Reader::MangaOnly, vec![en_fr.clone()]),
            (Reader::KidsOnly, vec![]),
        ] {
            let (document, listed) = alignments_of(&merged, reader).await;
            let mut sorted = document.clone();
            sorted.sort();
            let mut expected = pairs.clone();
            expected.sort();
            assert_eq!(sorted, expected, "{reader:?}: the work document's pairs");
            let listed: Vec<(String, String)> = listed
                .iter()
                .map(|a| (a["from"].to_string(), a["to"].to_string()))
                .collect();
            let mut listed_sorted = listed.clone();
            listed_sorted.sort();
            assert_eq!(
                listed_sorted, expected,
                "{reader:?}: the library route lists the pairs the work document carries"
            );
        }

        // With `en`↔`fr` gone, Manga's only pair touches `raw`: its card says
        // it has none, and Both's, which sees `raw` whole, that it has one.
        // Narrowed to Manga's library the card still says what the account
        // opens, `raw` whole for Both and the administrator.
        merged
            .state
            .library
            .conn()
            .execute("DELETE FROM alignment WHERE from_key = 'en'", [])
            .expect("drops en↔fr");
        let series: i64 = merged
            .state
            .library
            .conn()
            .query_row("SELECT series_id FROM work", [], |row| row.get(0))
            .expect("the work's series");
        for (reader, query, aligned) in [
            (Reader::MangaOnly, "", false),
            (Reader::Both, "", true),
            (Reader::Both, "?library=70", true),
            (Reader::Administrator, "?library=70", true),
        ] {
            let one = get_json(
                merged.router(reader),
                &format!("/api/library/series/{series}{query}"),
            )
            .await;
            assert_eq!(
                one["works"][0]["aligned"],
                serde_json::json!(aligned),
                "{reader:?} {query}: the work card's `aligned`"
            );
            assert_eq!(
                one["series"]["aligned"],
                serde_json::json!(i64::from(aligned)),
                "{reader:?} {query}: the series card's count"
            );
        }
    }

    /// `raw` as `reader`'s series page opened with `query` lists it: its
    /// files, pages and missing files.
    async fn listed_raw(
        merged: &EditionMergedFromTwoLibraries,
        reader: Reader,
        query: &str,
    ) -> (u64, u64, u64) {
        let series: i64 = merged
            .state
            .library
            .conn()
            .query_row("SELECT series_id FROM work", [], |row| row.get(0))
            .expect("the work's series");
        let one = get_json(
            merged.router(reader),
            &format!("/api/library/series/{series}{query}"),
        )
        .await;
        let raw = one["works"][0]["editions"]
            .as_array()
            .unwrap_or_else(|| panic!("{reader:?} {query}: editions"))
            .iter()
            .find(|edition| edition["key"] == "raw")
            .unwrap_or_else(|| panic!("{reader:?} {query}: raw is listed"))
            .clone();
        let count = |field: &str| {
            raw[field]
                .as_u64()
                .unwrap_or_else(|| panic!("{reader:?} {query}: raw's {field}"))
        };
        (count("members"), count("pages"), count("missing"))
    }

    /// Home opened from a library counts each card on each strip as the series
    /// page does (decision 15): 9 pages of `raw` for the administrator and Both
    /// where Kids' share is 3. The work is on `continuing` once the reader
    /// saves the slot before its last through the progress route, and on `read`
    /// in its place once it observes its last. That end is the last slot the
    /// account's grant sees, stored in the whole edition's numbering: 8, or 4
    /// for Kids, sent part2 alone; not the listing's, which at Kids' library
    /// shows the administrator part2 alone.
    #[tokio::test]
    async fn home_counts_an_edition_by_what_its_account_opens_whichever_library_it_is_opened_from()
    {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        for (reader, query, members, pages, sent, stored) in [
            (Reader::Administrator, "?library=80", 3, 9, 8, 8),
            (Reader::Administrator, "?library=70", 3, 9, 8, 8),
            (Reader::Both, "?library=80", 3, 9, 8, 8),
            (Reader::KidsOnly, "?library=80", 1, 3, 2, 4),
            (Reader::MangaOnly, "?library=70", 2, 6, 5, 8),
        ] {
            merged
                .state
                .library
                .conn()
                .execute("DELETE FROM progress", [])
                .expect("clears positions");
            for (strip, saved) in [
                ("added", None),
                ("continuing", Some((sent - 1, stored - 1))),
                ("read", Some((sent, stored))),
            ] {
                let what = format!("{reader:?} {query} {strip}");
                if let Some((slot, _)) = saved {
                    let router = merged.router(reader);
                    if strip == "read" {
                        let uri = format!("/api/works/{}", merged.slug);
                        let sent = get_json(router, &uri).await;
                        let doc = taiyaku_core::Sidecar::from_json(&sent.to_string())
                            .expect("the reader's numbering");
                        let at = doc.editions["raw"]
                            .member_page(slot, doc.work.reading)
                            .expect("the visible end");
                        put_comic_end(router, &merged.slug, "raw", slot, &at).await;
                    } else {
                        put_position(router, &merged.slug, "raw", slot).await;
                    }
                }
                assert_eq!(
                    stored_on_raw(&merged, reader),
                    saved.map(|(_, full)| full).into_iter().collect::<Vec<_>>(),
                    "{what}: the slot stored"
                );
                let home =
                    get_json(merged.router(reader), &format!("/api/library/home{query}")).await;
                for listed in ["continuing", "read"] {
                    assert_eq!(
                        slugs_on(&home, listed).contains(&merged.slug),
                        listed == strip,
                        "{what}: the work on {listed}: {home}"
                    );
                }
                assert_eq!(
                    raw_of(card_on(&home, strip, &merged.slug), &what),
                    (members, pages),
                    "{what}: the card's raw"
                );
            }
        }
    }

    /// The slots `reader` holds on `raw`, as the store numbers them.
    fn stored_on_raw(merged: &EditionMergedFromTwoLibraries, reader: Reader) -> Vec<u32> {
        merged
            .state
            .library
            .conn()
            .prepare("SELECT slot FROM progress WHERE user_id = ?1 AND edition = 'raw'")
            .and_then(|mut stmt| {
                stmt.query_map([merged.user_id(reader)], |row| row.get(0))?
                    .collect()
            })
            .expect("reads the positions")
    }

    /// The files and pages of `raw` on a work `card`.
    fn raw_of(card: &serde_json::Value, what: &str) -> (u64, u64) {
        let raw = card["editions"]
            .as_array()
            .unwrap_or_else(|| panic!("{what}: editions"))
            .iter()
            .find(|edition| edition["key"] == "raw")
            .unwrap_or_else(|| panic!("{what}: raw is listed"));
        let count = |field: &str| {
            raw[field]
                .as_u64()
                .unwrap_or_else(|| panic!("{what}: raw's {field}"))
        };
        (count("members"), count("pages"))
    }

    /// A series page opened from a library counts each edition it lists by
    /// what the account opens, not by the library's share of it (decision
    /// 15): the cell and the download label promise the pages the work
    /// document and the download give. Kids' directory holds part2 alone, so
    /// a count through the listing's library gives 3 where the administrator
    /// and Both open 9, and Manga's gives 6.
    #[tokio::test]
    async fn a_series_page_counts_an_edition_by_what_its_account_opens_whichever_library_it_is_opened_from()
     {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        for (reader, query, members, pages) in [
            (Reader::Administrator, "?library=80", 3, 9),
            (Reader::Administrator, "?library=70", 3, 9),
            (Reader::Both, "?library=80", 3, 9),
            (Reader::Both, "?library=70", 3, 9),
            (Reader::KidsOnly, "?library=80", 1, 3),
            (Reader::MangaOnly, "?library=70", 2, 6),
        ] {
            let (listed_members, listed_pages, _) = listed_raw(&merged, reader, query).await;
            assert_eq!(
                (listed_members, listed_pages),
                (members, pages),
                "{reader:?} {query}: the series page's raw"
            );

            let document = get_json(
                merged.router(reader),
                &format!("/api/works/{}", merged.slug),
            )
            .await;
            let opened: Vec<u64> = document["editions"]["raw"]["members"]
                .as_array()
                .expect("the document's raw members")
                .iter()
                .map(|member| member["pages"].as_u64().expect("pages"))
                .collect();
            assert_eq!(
                (opened.len() as u64, opened.iter().sum::<u64>()),
                (members, pages),
                "{reader:?}: the work document's raw"
            );

            let sent = merged
                .get(
                    reader,
                    &format!("/api/works/{}/raw/download", merged.slug),
                    None,
                )
                .await;
            assert_eq!(
                sent.status(),
                axum::http::StatusCode::OK,
                "{reader:?}: the download"
            );
            let mut zipped = zip::ZipArchive::new(std::io::Cursor::new(sent.body().as_slice()))
                .expect("the download is a zip");
            let zipped_pages = (0..zipped.len())
                .filter(|&i| {
                    zipped
                        .by_index(i)
                        .expect("an entry")
                        .name()
                        .expect("a name")
                        != "ComicInfo.xml"
                })
                .count() as u64;
            assert_eq!(
                zipped_pages, pages,
                "{reader:?}: the pages the download zips"
            );
        }
    }

    /// A series page opened from a library counts an edition's missing files
    /// by the account too: with part1, under Manga's directory, gone from the
    /// scan, Both's `raw` opened from Kids' library is unreadable, as the
    /// reader would find it, and Kids alone's is whole.
    #[tokio::test]
    async fn a_series_page_counts_missing_files_by_what_its_account_opens() {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        let forgotten = merged
            .state
            .library
            .conn()
            .execute(
                "DELETE FROM scan_entry WHERE rel_path = 'Foo v01 part1.cbz'",
                [],
            )
            .expect("forgets part1");
        assert_eq!(forgotten, 1, "the fixture: part1 was scanned once");
        for (reader, missing) in [
            (Reader::Administrator, 1),
            (Reader::Both, 1),
            (Reader::KidsOnly, 0),
        ] {
            let (_, _, listed) = listed_raw(&merged, reader, "?library=80").await;
            assert_eq!(
                listed, missing,
                "{reader:?} ?library=80: raw's missing files"
            );
        }
    }

    /// A cover address names the page 0 the account is served, so the thumb
    /// keeps it for good: Kids alone sees `raw` as part2, whose first page is
    /// its page 0. An account that sees part1 is versioned by part1's, a
    /// listing narrowed to Kids' library included, since the thumb narrows by
    /// the account's grant and not the listing's.
    #[tokio::test]
    async fn each_cover_address_names_the_page_zero_its_account_is_served() {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        let part1 = crate::cover::cover_version(&sha_of(&merged, "Foo v01 part1.cbz"), 0, None);
        let part2 = crate::cover::cover_version(&sha_of(&merged, "Foo v01 part2.cbz"), 0, None);
        assert_ne!(
            part1, part2,
            "the fixture: part1's and part2's first pages differ"
        );

        for (reader, query, raw) in [
            (Reader::Administrator, "", &part1),
            (Reader::Administrator, "?library=80", &part1),
            (Reader::Both, "?library=80", &part1),
            (Reader::MangaOnly, "", &part1),
            (Reader::KidsOnly, "", &part2),
            (Reader::KidsOnly, "?library=80", &part2),
        ] {
            let addresses = cover_addresses(&merged, reader, query).await;
            let of_raw: Vec<&(String, String)> = addresses
                .iter()
                .filter(|(_, address)| address.contains("/raw/"))
                .collect();
            assert!(!of_raw.is_empty(), "{reader:?} {query}: an address of raw");
            for (what, address) in of_raw {
                assert_eq!(
                    address.split_once("?v=").map(|(_, v)| v),
                    Some(raw.as_str()),
                    "{what}: {address}"
                );
            }
            for (what, address) in &addresses {
                let response = get(merged.router(reader), &at_a_cover_size(address)).await;
                let cache = response
                    .headers()
                    .get(axum::http::header::CACHE_CONTROL)
                    .and_then(|value| value.to_str().ok())
                    .unwrap_or_default()
                    .to_string();
                assert_eq!(
                    (response.status(), cache.as_str()),
                    (
                        axum::http::StatusCode::OK,
                        crate::routes::COVER_CACHE_CONTROL
                    ),
                    "{what}: {address}"
                );
            }
        }
    }
}

/// What an administrator is sent of a work's content matches and a reader is
/// not: spec §6 of
/// `2026-11-19-content-matching-volume-joins-design.md`.
mod content_matches {
    use std::collections::BTreeMap;
    use std::io::Write as _;
    use std::path::Path;

    use taiyaku_library::matches::{self, NewPair, State};
    use taiyaku_library::scan::{self, InLibrary, Root};

    use crate::test_support::{self, Fixture, get, get_json};

    /// The official English volumes: key, edition kind and language.
    pub(super) const VOLUMES: (&str, &str, &str) = ("en", "official", "en");
    /// The Japanese editions.
    pub(super) const RAW: (&str, &str, &str) = ("ja", "raw", "ja");
    /// A Korean edition, under a key the English work lacks.
    const KOREAN: (&str, &str, &str) = ("ko", "official", "ko");

    /// A cbz at `path` of three pages, each naming `path`, so no two files
    /// share bytes.
    pub(super) fn archive(path: &Path) {
        std::fs::create_dir_all(path.parent().expect("a file under a directory"))
            .expect("makes its directory");
        let mut zip = zip::ZipWriter::new(std::fs::File::create(path).expect("creates the cbz"));
        for page in 0..3 {
            zip.start_file(
                format!("{page:03}.jpg"),
                zip::write::SimpleFileOptions::default(),
            )
            .expect("starts a page");
            write!(zip, "{} page {page}", path.display()).expect("writes a page");
        }
        zip.finish().expect("finishes the cbz");
    }

    /// Directories of one library, `Manga`, which matches by content (its
    /// default), laid out as `taiyaku-library`'s join tests lay theirs out:
    /// `Series/vNN/Series vNN.cbz`.
    pub(super) struct Shelf {
        pub(super) fixture: Fixture,
        pub(super) library: std::sync::Arc<taiyaku_library::Library>,
        /// Moves each [`Self::directory_of`] page's pixels, so two files of
        /// one height list are two copies, not one file's bytes twice.
        seed: std::cell::Cell<u32>,
    }

    impl Shelf {
        pub(super) fn new(label: &str) -> Self {
            Self {
                fixture: Fixture::new(label),
                library: test_support::library(),
                seed: std::cell::Cell::new(0),
            }
        }

        /// Directory `name` of `Manga`, its files falling back to the
        /// edition key, kind and language given, holding `files`, added and
        /// scanned.
        pub(super) fn directory(
            &self,
            name: &str,
            labels: (&str, &str, &str),
            files: &[&str],
        ) -> Root {
            for file in files {
                archive(&self.fixture.join(name).join(file));
            }
            self.added(name, labels)
        }

        /// [`Self::directory`], each file written as one PNG page per height
        /// it lists, so the pick's height step reads it.
        pub(super) fn directory_of(
            &self,
            name: &str,
            labels: (&str, &str, &str),
            files: &[(&str, &[u32])],
        ) -> Root {
            for (file, heights) in files {
                let path = self.fixture.join(name).join(file);
                std::fs::create_dir_all(path.parent().expect("a file under a directory"))
                    .expect("makes its directory");
                let mut zip =
                    zip::ZipWriter::new(std::fs::File::create(&path).expect("creates the cbz"));
                for (at, &height) in (0u32..).zip(*heights) {
                    let seed = self.seed.replace(self.seed.get() + 1);
                    zip.start_file(
                        format!("{at:03}.png"),
                        zip::write::SimpleFileOptions::default(),
                    )
                    .expect("starts a page");
                    zip.write_all(&taiyaku_read::test_support::print_page(
                        4, height, [0; 4], seed,
                    ))
                    .expect("writes a page");
                }
                zip.finish().expect("finishes the cbz");
            }
            self.added(name, labels)
        }

        /// Directory `name` of `Manga`, as written already, its files falling
        /// back to the edition key, kind and language given, added and scanned.
        pub(super) fn added(&self, name: &str, (key, kind, language): (&str, &str, &str)) -> Root {
            let at = self.fixture.join(name);
            let conn = self.library.conn();
            let root = scan::add_root_in(&conn, &at, InLibrary::Named("Manga")).expect("adds it");
            conn.execute(
                "UPDATE root SET edition_key = ?2, default_kind = ?3, default_language = ?4
                  WHERE id = ?1",
                rusqlite::params![root.id, key, kind, language],
            )
            .expect("labels it");
            scan::scan_root(&conn, &root).expect("scans it");
            root
        }

        pub(super) fn derive(&self) {
            taiyaku_library::derive::derive(&self.library.conn()).expect("derives");
        }

        /// The digest of `file` under `root`, which a derive wrote back.
        pub(super) fn digest(&self, root: &Root, file: &str) -> String {
            self.library
                .conn()
                .query_row(
                    "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
                    rusqlite::params![root.id, file],
                    |r| r.get(0),
                )
                .unwrap_or_else(|e| panic!("{file}'s digest: {e}"))
        }

        /// `one` and `two` read whole and stored as a pair at `v`, as the
        /// match pass stores one: the pair's id.
        pub(super) fn pair(&self, one: &str, two: &str, v: f64) -> i64 {
            let conn = self.library.conn();
            for digest in [one, two] {
                conn.execute(
                    "INSERT OR IGNORE INTO fingerprint (sha256, version, outcome, pages, prints)
                     VALUES (?1, 1, 'whole', 3, x'00')",
                    [digest],
                )
                .unwrap_or_else(|e| panic!("reads {digest}: {e}"));
            }
            let scored = NewPair {
                sha_a: one.to_owned(),
                sha_b: two.to_owned(),
                v,
                long_paired: 3,
                a_slots: 3,
                b_slots: 3,
                a_pages: 3,
                b_pages: 3,
                floor: None,
                runs: Vec::new(),
            };
            matches::store(&conn, &[scored], one, 1, 1).expect("stores the pair");
            conn.query_row(
                "SELECT id FROM content_match WHERE ?1 IN (sha_a, sha_b) AND ?2 IN (sha_a, sha_b)",
                [one, two],
                |r| r.get(0),
            )
            .expect("the pair's id")
        }

        /// The slug of the one work holding `digest`.
        pub(super) fn slug(&self, digest: &str) -> String {
            let conn = self.library.conn();
            let slugs: Vec<String> = conn
                .prepare(
                    "SELECT DISTINCT w.slug FROM member m
                       JOIN edition e ON e.id = m.edition_id
                       JOIN work w ON w.id = e.work_id
                      WHERE m.sha256 = ?1",
                )
                .and_then(|mut stmt| stmt.query_map([digest], |r| r.get(0))?.collect())
                .unwrap_or_else(|e| panic!("the works holding {digest}: {e}"));
            assert_eq!(slugs.len(), 1, "one work holds {digest}: {slugs:?}");
            slugs[0].clone()
        }

        /// A router and its state, as the fixture account, an administrator in a browser.
        pub(super) fn serve_with_state(&self) -> (axum::Router, std::sync::Arc<crate::ServeState>) {
            let works = crate::works::from_library(&self.library).expect("projects the works");
            test_support::router_over(
                std::sync::Arc::clone(&self.library),
                crate::Works::fixed(works),
                &self.fixture,
            )
        }

        /// A router as the fixture account, an administrator in a browser.
        pub(super) fn serve(&self) -> axum::Router {
            self.serve_with_state().0
        }

        /// The fixture account made a reader of every library, as
        /// `test_support::router_over_a_scanned_work_as_a_reader` makes one.
        pub(super) fn demote(&self) {
            let demoted = self
                .library
                .conn()
                .execute("UPDATE user SET role = 'user' WHERE id = 1", [])
                .expect("demotes the fixture account");
            assert_eq!(
                demoted, 1,
                "the fixture account stops being an administrator"
            );
        }
    }

    /// Each edition's `matched` by key, `None` where the edition carries no
    /// such key.
    fn matched(work: &serde_json::Value) -> BTreeMap<String, Option<serde_json::Value>> {
        work["editions"]
            .as_array()
            .unwrap_or_else(|| panic!("editions: {work}"))
            .iter()
            .map(|edition| {
                (
                    edition["key"].as_str().expect("a key").to_owned(),
                    edition.get("matched").cloned(),
                )
            })
            .collect()
    }

    /// A volume joined by content: its English digest, the pair that joined
    /// the raw, and the pair's V.
    struct Joined {
        en: String,
        ja: String,
        pair: i64,
        v: f64,
    }

    /// Volumes 1 and 2 of the English Oshi and of the raw Oshinoko, each raw
    /// paired with its English volume and joined, at a V of its own: two works
    /// each holding a joined `ja`, so a mark read from the other work shows
    /// on one of them.
    fn joined(label: &str) -> (Shelf, [Joined; 2]) {
        let shelf = Shelf::new(label);
        let english = ["Oshi/v01/Oshi v01.cbz", "Oshi/v02/Oshi v02.cbz"];
        let originals = [
            "Oshinoko/v01/Oshinoko v01.cbz",
            "Oshinoko/v02/Oshinoko v02.cbz",
        ];
        let volumes = shelf.directory("Volumes", VOLUMES, &english);
        let raw = shelf.directory("Raw", RAW, &originals);
        shelf.derive();
        let joined = [(0, 0.93), (1, 0.97)].map(|(n, v)| {
            let en = shelf.digest(&volumes, english[n]);
            let ja = shelf.digest(&raw, originals[n]);
            let pair = shelf.pair(&en, &ja, v);
            Joined { en, ja, pair, v }
        });
        shelf.derive();
        (shelf, joined)
    }

    /// Each raw joined its English volume's work: `GET /api/library/works/{slug}`
    /// omits `matched` and `kept_apart` for every caller while emitting
    /// `"curation": true` for browser admins alone; `GET /api/library/works/{slug}/curation`
    /// sends the admin each work's mark and kept-apart list and refuses a reader with 403.
    #[tokio::test]
    async fn an_admin_sees_the_mark_and_a_reader_sees_neither_key() {
        let (shelf, joined) = joined("marks-admin-reader");
        let slugs = joined.each_ref().map(|volume| {
            let slug = shelf.slug(&volume.en);
            assert_eq!(
                shelf.slug(&volume.ja),
                slug,
                "the fixture: the raw joined its English volume's work"
            );
            slug
        });
        assert_ne!(slugs[0], slugs[1], "the fixture: two works");
        let router = shelf.serve();

        for (slug, volume) in slugs.iter().zip(&joined) {
            let work = get_json(&router, &format!("/api/library/works/{slug}")).await;
            assert_eq!(
                work.get("curation"),
                Some(&serde_json::json!(true)),
                "{work}"
            );
            assert_eq!(
                matched(&work),
                BTreeMap::from([("en".to_owned(), None), ("ja".to_owned(), None)]),
                "lean work response omits `matched`: {work}"
            );
            assert_eq!(
                work.get("kept_apart"),
                None,
                "lean work omits `kept_apart`: {work}"
            );

            let administered =
                get_json(&router, &format!("/api/library/works/{slug}/curation")).await;
            assert_eq!(
                matched(&administered),
                BTreeMap::from([
                    ("en".to_owned(), Some(serde_json::Value::Null)),
                    (
                        "ja".to_owned(),
                        Some(
                            serde_json::json!({"id": volume.pair, "score": volume.v, "accepted": false})
                        )
                    ),
                ]),
                "{slug}'s raw carries its own pair and V, the English null: {administered}"
            );
            assert_eq!(
                administered.get("kept_apart"),
                Some(&serde_json::json!([])),
                "no pair is split: {administered}"
            );
        }

        shelf.demote();
        for slug in &slugs {
            let read = get_json(&router, &format!("/api/library/works/{slug}")).await;
            assert_eq!(
                read.get("curation"),
                None,
                "a reader does not receive `curation`: {read}"
            );
            assert_eq!(
                matched(&read),
                BTreeMap::from([("en".to_owned(), None), ("ja".to_owned(), None)]),
                "a reader sees both editions and no `matched` on either: {read}"
            );
            assert_eq!(read.get("kept_apart"), None, "nor `kept_apart`: {read}");

            let refused = get(&router, &format!("/api/library/works/{slug}/curation")).await;
            assert_eq!(refused.status(), axum::http::StatusCode::FORBIDDEN);
        }
    }

    /// Call 9: the raw paired at 0.70 with its English volume and accepted
    /// joins it, and the curation JSON marks it accepted, so the panel reads
    /// a person's yes apart from the scorer's.
    #[tokio::test]
    async fn an_accepted_join_is_marked_accepted() {
        let shelf = Shelf::new("marks-accepted");
        let volumes = shelf.directory("Volumes", VOLUMES, &["Oshi/v01/Oshi v01.cbz"]);
        let raw = shelf.directory("Raw", RAW, &["Oshinoko/v01/Oshinoko v01.cbz"]);
        shelf.derive();
        let en = shelf.digest(&volumes, "Oshi/v01/Oshi v01.cbz");
        let ja = shelf.digest(&raw, "Oshinoko/v01/Oshinoko v01.cbz");
        let id = shelf.pair(&en, &ja, 0.70);
        assert_eq!(
            shelf.library.conn().execute(
                "UPDATE content_match SET decision = ?2, decided_at = '2026-12-20 09:00:00'
                  WHERE id = ?1",
                rusqlite::params![id, matches::Decision::Accepted.as_str()],
            ),
            Ok(1),
            "an admin accepts the pair"
        );
        shelf.derive();
        let slug = shelf.slug(&en);
        assert_eq!(
            shelf.slug(&ja),
            slug,
            "the fixture: the accept joined the raw to the English work"
        );

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;

        assert_eq!(
            matched(&work),
            BTreeMap::from([
                ("en".to_owned(), Some(serde_json::Value::Null)),
                (
                    "ja".to_owned(),
                    Some(serde_json::json!({"id": id, "score": 0.70, "accepted": true}))
                ),
            ]),
            "the raw's mark names its pair, its V and the accept: {work}"
        );
    }

    /// Volume 1 of Oshi and volume 2 of Oshinoko, paired and split, so every
    /// field of each side's work differs from the other's.
    #[tokio::test]
    async fn kept_apart_names_the_other_volume_on_both_panels() {
        let shelf = Shelf::new("marks-kept-apart");
        let volumes = shelf.directory("Volumes", VOLUMES, &["Oshi/v01/Oshi v01.cbz"]);
        let raw = shelf.directory("Raw", RAW, &["Oshinoko/v02/Oshinoko v02.cbz"]);
        shelf.derive();
        let en = shelf.digest(&volumes, "Oshi/v01/Oshi v01.cbz");
        let ja = shelf.digest(&raw, "Oshinoko/v02/Oshinoko v02.cbz");
        let id = shelf.pair(&en, &ja, 0.95);
        let split = matches::set_state(&shelf.library.conn(), &[id], State::Split, Some(1))
            .expect("splits the pair");
        assert_eq!(split, 1, "the fixture: the pair is split");
        shelf.derive();
        let (english, raw) = (shelf.slug(&en), shelf.slug(&ja));
        assert_ne!(english, raw, "the fixture: each stays on its own work");
        let router = shelf.serve();

        for (panel, other) in [
            (
                &english,
                serde_json::json!({"kind": "volume", "id": id, "split": id, "series": "Oshinoko", "volume": 2.0, "volume_end": null, "slug": raw}),
            ),
            (
                &raw,
                serde_json::json!({"kind": "volume", "id": id, "split": id, "series": "Oshi", "volume": 1.0, "volume_end": null, "slug": english}),
            ),
        ] {
            let work = get_json(&router, &format!("/api/library/works/{panel}/curation")).await;
            assert_eq!(
                work.get("kept_apart"),
                Some(&serde_json::json!([other])),
                "{panel}'s panel names the other volume: {work}"
            );
        }
    }

    /// Names put the raw in the English volume's work, and the pair at the bar
    /// joined nothing: neither edition carries a mark.
    #[tokio::test]
    async fn a_name_joined_edition_has_no_mark() {
        let shelf = Shelf::new("marks-name-joined");
        let volumes = shelf.directory("Volumes", VOLUMES, &["Oshi/v01/Oshi v01.cbz"]);
        let raw = shelf.directory("Raw", RAW, &["Oshi/v01/Oshi v01.cbz"]);
        shelf.derive();
        let en = shelf.digest(&volumes, "Oshi/v01/Oshi v01.cbz");
        let ja = shelf.digest(&raw, "Oshi/v01/Oshi v01.cbz");
        let slug = shelf.slug(&en);
        assert_eq!(
            shelf.slug(&ja),
            slug,
            "the fixture: names put both in one work"
        );
        shelf.pair(&en, &ja, 0.95);
        shelf.derive();
        assert_eq!(shelf.slug(&ja), slug, "the fixture: and there they stay");

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;

        assert_eq!(
            matched(&work),
            BTreeMap::from([
                ("en".to_owned(), Some(serde_json::Value::Null)),
                ("ja".to_owned(), Some(serde_json::Value::Null)),
            ]),
            "no edition joined by content: {work}"
        );
    }

    /// `derive::joins`'s `an_untouched_edition_with_a_new_key_moves_with_its_work`:
    /// the raw's work also holds a Korean edition no pair names, which moves
    /// with the raw's group and carries the pair that moved it, a pair naming
    /// the raw's file and not its own.
    #[tokio::test]
    async fn an_edition_moved_with_its_group_has_no_mark() {
        let shelf = Shelf::new("marks-moved-with-its-group");
        let volumes = shelf.directory("Volumes", VOLUMES, &["Oshi/v01/Oshi v01.cbz"]);
        let raw = shelf.directory("Raw", RAW, &["Oshinoko/v01/Oshinoko v01.cbz"]);
        let korean = shelf.directory("Korean", KOREAN, &["Oshinoko/v01/Oshinoko v01.cbz"]);
        shelf.derive();
        let en = shelf.digest(&volumes, "Oshi/v01/Oshi v01.cbz");
        let ja = shelf.digest(&raw, "Oshinoko/v01/Oshinoko v01.cbz");
        let ko = shelf.digest(&korean, "Oshinoko/v01/Oshinoko v01.cbz");
        let id = shelf.pair(&en, &ja, 0.95);
        shelf.derive();
        let slug = shelf.slug(&en);
        let korean_joined_by: Option<i64> = shelf
            .library
            .conn()
            .query_row(
                "SELECT e.joined_by FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.sha256 = ?1",
                [&ko],
                |r| r.get(0),
            )
            .expect("the Korean edition");
        assert_eq!(
            (shelf.slug(&ja), shelf.slug(&ko), korean_joined_by),
            (slug.clone(), slug.clone(), Some(id)),
            "the fixture: the raw and the Korean joined the English work, the Korean marked \
             with the raw's pair"
        );

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;

        assert_eq!(
            matched(&work),
            BTreeMap::from([
                ("en".to_owned(), Some(serde_json::Value::Null)),
                (
                    "ja".to_owned(),
                    Some(serde_json::json!({"id": id, "score": 0.95, "accepted": false}))
                ),
                ("ko".to_owned(), Some(serde_json::Value::Null)),
            ]),
            "the raw carries the mark, the Korean beside it none: {work}"
        );
    }
}

/// Spec Checks 2 on the browse routes, over
/// [`test_support::router_over_an_edition_with_a_spare`]: one work of one
/// edition, counted and covered by the shown copy, and no answer names the
/// spare.
mod spares {
    use crate::test_support::{self, DrawnFrom, EditionWithASpare};

    /// An edition card as its key, members and pages, and the page its cover
    /// is drawn from.
    type Card = (String, u64, u64, Option<(DrawnFrom, u8)>);

    /// Each edition card of `work`.
    async fn editions(spared: &EditionWithASpare, work: &serde_json::Value) -> Vec<Card> {
        let mut cards = Vec::new();
        for edition in work["editions"].as_array().expect("editions") {
            let cover = edition["cover"].as_str().expect("a cover address");
            cards.push((
                edition["key"].as_str().expect("a key").to_string(),
                edition["members"].as_u64().expect("members"),
                edition["pages"].as_u64().expect("pages"),
                spared.image_at(cover).await,
            ));
        }
        cards
    }

    /// `raw` as one member of the shown copy's 5 pages, covered by its first.
    fn shown_alone() -> Vec<Card> {
        vec![("raw".to_string(), 1, 5, Some((DrawnFrom::Shown, 0)))]
    }

    /// Each series tile of `listing` as its works and editions, and the page
    /// its cover is drawn from; first stating that no work is unfiled.
    async fn tiles(
        spared: &EditionWithASpare,
        listing: &serde_json::Value,
    ) -> Vec<(u64, u64, Option<(DrawnFrom, u8)>)> {
        assert_eq!(
            listing["unfiled"].as_array().map(Vec::len),
            Some(0),
            "{listing}"
        );
        let mut tiles = Vec::new();
        for tile in listing["series"].as_array().expect("series") {
            let cover = tile["cover"].as_str().expect("a cover address");
            tiles.push((
                tile["works"].as_u64().expect("works"),
                tile["editions"].as_u64().expect("editions"),
                spared.image_at(cover).await,
            ));
        }
        tiles
    }

    #[tokio::test]
    async fn the_work_route_names_the_shown_copy_alone() {
        let spared = test_support::router_over_an_edition_with_a_spare();
        let work = spared
            .get_json(&format!("/api/library/works/{}", spared.slug))
            .await;
        spared.assert_names_no_spare(&work, "/api/library/works/{slug}");
        assert_eq!(work.get("curation"), None, "reader omits curation: {work}");
        assert_eq!(work.get("kept_apart"), None, "{work}");
        for edition in work["editions"].as_array().expect("editions") {
            for key in ["copies", "set", "automatic", "matched"] {
                assert_eq!(edition.get(key), None, "{key} on {edition}");
            }
        }
        let admin_resp = spared
            .admin_get(&format!("/api/library/works/{}", spared.slug))
            .await;
        let admin_work: serde_json::Value =
            serde_json::from_slice(admin_resp.body()).expect("admin work json");
        assert_eq!(
            admin_work.get("curation"),
            Some(&serde_json::json!(true)),
            "{admin_work}"
        );
        for edition in admin_work["editions"].as_array().expect("editions") {
            for key in ["copies", "set", "automatic", "matched"] {
                assert_eq!(edition.get(key), None, "{key} on {edition}");
            }
        }
        assert_eq!(editions(&spared, &work).await, shown_alone(), "{work}");
    }

    /// The grid, and the series page its one tile leads to.
    #[tokio::test]
    async fn the_series_listings_hold_one_work_of_one_edition() {
        let spared = test_support::router_over_an_edition_with_a_spare();
        let grid = spared.get_json("/api/library/series").await;
        spared.assert_names_no_spare(&grid, "/api/library/series");
        assert_eq!(
            tiles(&spared, &grid).await,
            [(1, 1, Some((DrawnFrom::Shown, 0)))],
            "{grid}"
        );
        let uri = format!("/api/library/series/{}", grid["series"][0]["id"]);
        let one = spared.get_json(&uri).await;
        spared.assert_names_no_spare(&one, &uri);
        let works = one["works"].as_array().expect("works");
        let slugs: Vec<&str> = works
            .iter()
            .map(|work| work["slug"].as_str().expect("a slug"))
            .collect();
        assert_eq!(slugs, [spared.slug.as_str()], "{one}");
        assert_eq!(editions(&spared, &works[0]).await, shown_alone(), "{one}");
    }

    #[tokio::test]
    async fn search_finds_one_work_of_one_edition() {
        let spared = test_support::router_over_an_edition_with_a_spare();
        let found = spared.get_json("/api/library/search?q=Foo").await;
        spared.assert_names_no_spare(&found, "/api/library/search?q=Foo");
        assert_eq!(
            tiles(&spared, &found).await,
            [(1, 1, Some((DrawnFrom::Shown, 0)))],
            "{found}"
        );
    }

    #[tokio::test]
    async fn the_series_cover_is_the_shown_copys_first_page() {
        let spared = test_support::router_over_an_edition_with_a_spare();
        let grid = spared.get_json("/api/library/series").await;
        let cover = format!("/api/library/series/{}/cover", grid["series"][0]["id"]);
        assert_eq!(
            spared.image_at(&cover).await,
            Some((DrawnFrom::Shown, 0)),
            "{cover}"
        );
    }
}

/// Each edition's copies and chapters on `/api/library/works/{slug}/curation`:
/// sent to an administrator and refused to any reader, while `/api/library/works/{slug}`
/// omits `copies`, `set`, `automatic`, `matched`, and `kept_apart` for every caller.
/// Spec §8 of `2026-11-22-content-matching-copies-design.md`.
mod copies {
    use std::collections::BTreeMap;

    use taiyaku_library::scan::Root;

    use taiyaku_library::chapter_matches::{self, ChapterMark, Kind, NewChapterPair};

    use super::content_matches::{RAW, Shelf, VOLUMES, archive};
    use crate::test_support::{get, get_json};

    /// Every field a volume copy is sent with.
    const FIELDS: [&str; 18] = [
        "sha256",
        "path",
        "pages",
        "height",
        "shown",
        "chapter",
        "shown_by",
        "how",
        "pair",
        "placed",
        "picked",
        "can_pick",
        "chapter_label",
        "placement",
        "can_split",
        "split_pair_id",
        "can_undo_hand",
        "hand_sha256",
    ];

    /// One copy as the curation route sends it, each field read on its own:
    /// `shown_by` is `None` where the copy carries no such key, and `pair`
    /// is the pair's id and score, `placed` the chapter pair's id and C.
    #[derive(Debug, PartialEq)]
    struct Copy {
        sha256: String,
        path: String,
        pages: u64,
        height: Option<u64>,
        shown: bool,
        chapter: bool,
        shown_by: Option<Option<String>>,
        how: String,
        pair: Option<(i64, f64)>,
        placed: Option<(i64, f64)>,
        picked: bool,
        can_pick: bool,
        chapter_label: Option<String>,
        placement: Option<serde_json::Value>,
        can_split: bool,
        split_pair_id: Option<i64>,
        can_undo_hand: bool,
        hand_sha256: Option<String>,
    }

    fn copy(value: &serde_json::Value) -> Copy {
        let fields = value
            .as_object()
            .unwrap_or_else(|| panic!("a copy: {value}"));
        for key in fields.keys() {
            assert!(
                FIELDS.contains(&key.as_str()),
                "{key} is no field of a copy: {value}"
            );
        }
        let field = |name: &str| {
            fields
                .get(name)
                .unwrap_or_else(|| panic!("no {name}: {value}"))
        };
        let text = |name: &str| {
            field(name)
                .as_str()
                .unwrap_or_else(|| panic!("{name}: {value}"))
                .to_owned()
        };
        let flag = |name: &str| {
            field(name)
                .as_bool()
                .unwrap_or_else(|| panic!("{name}: {value}"))
        };
        Copy {
            sha256: text("sha256"),
            path: text("path"),
            pages: field("pages")
                .as_u64()
                .unwrap_or_else(|| panic!("pages: {value}")),
            height: match field("height") {
                serde_json::Value::Null => None,
                height => Some(height.as_u64().unwrap_or_else(|| panic!("height: {value}"))),
            },
            shown: flag("shown"),
            chapter: flag("chapter"),
            shown_by: fields.get("shown_by").map(|by| match by {
                serde_json::Value::Null => None,
                by => Some(
                    by.as_str()
                        .unwrap_or_else(|| panic!("shown_by: {value}"))
                        .to_owned(),
                ),
            }),
            how: text("how"),
            pair: match field("pair") {
                serde_json::Value::Null => None,
                pair => Some((
                    pair["id"]
                        .as_i64()
                        .unwrap_or_else(|| panic!("the pair's id: {value}")),
                    pair["score"]
                        .as_f64()
                        .unwrap_or_else(|| panic!("the pair's score: {value}")),
                )),
            },
            placed: match field("placed") {
                serde_json::Value::Null => None,
                placed => Some((
                    placed["id"]
                        .as_i64()
                        .unwrap_or_else(|| panic!("the placing pair's id: {value}")),
                    placed["c"]
                        .as_f64()
                        .unwrap_or_else(|| panic!("the placing pair's C: {value}")),
                )),
            },
            picked: flag("picked"),
            can_pick: flag("can_pick"),
            chapter_label: match field("chapter_label") {
                serde_json::Value::Null => None,
                label => Some(
                    label
                        .as_str()
                        .unwrap_or_else(|| panic!("chapter_label: {value}"))
                        .to_owned(),
                ),
            },
            placement: match field("placement") {
                serde_json::Value::Null => None,
                other => Some(other.clone()),
            },
            can_split: flag("can_split"),
            split_pair_id: match field("split_pair_id") {
                serde_json::Value::Null => None,
                id => Some(
                    id.as_i64()
                        .unwrap_or_else(|| panic!("split_pair_id: {value}")),
                ),
            },
            can_undo_hand: flag("can_undo_hand"),
            hand_sha256: match field("hand_sha256") {
                serde_json::Value::Null => None,
                sha => Some(
                    sha.as_str()
                        .unwrap_or_else(|| panic!("hand_sha256: {value}"))
                        .to_owned(),
                ),
            },
        }
    }

    /// Each edition's copies by key, `None` where the edition carries no
    /// `copies` key.
    fn copies(work: &serde_json::Value) -> BTreeMap<String, Option<Vec<Copy>>> {
        work["editions"]
            .as_array()
            .unwrap_or_else(|| panic!("editions: {work}"))
            .iter()
            .map(|edition| {
                (
                    edition["key"].as_str().expect("a key").to_owned(),
                    edition.get("copies").map(|listed| {
                        listed
                            .as_array()
                            .unwrap_or_else(|| panic!("copies: {edition}"))
                            .iter()
                            .map(copy)
                            .collect()
                    }),
                )
            })
            .collect()
    }

    /// `rel` under `root` as a spare found by name that no pick names, of
    /// `pages` pages at `height`; a test sets what else it expects.
    fn spare(shelf: &Shelf, root: &Root, rel: &str, pages: u64, height: Option<u64>) -> Copy {
        Copy {
            sha256: shelf.digest(root, rel),
            path: root.path.join(rel).display().to_string(),
            pages,
            height,
            shown: false,
            chapter: false,
            shown_by: None,
            how: "name".to_owned(),
            pair: None,
            placed: None,
            picked: false,
            can_pick: true,
            chapter_label: None,
            placement: None,
            can_split: false,
            split_pair_id: None,
            can_undo_hand: false,
            hand_sha256: None,
        }
    }

    /// `rel` under `root` as the shown copy, shown by `by`.
    fn shown(
        shelf: &Shelf,
        root: &Root,
        rel: &str,
        (pages, height): (u64, Option<u64>),
        by: &str,
    ) -> Copy {
        Copy {
            shown: true,
            shown_by: Some(Some(by.to_owned())),
            ..spare(shelf, root, rel, pages, height)
        }
    }

    fn assert_lean_work(work: &serde_json::Value, expect_curation: bool) {
        assert_eq!(
            work.get("curation"),
            expect_curation.then_some(&serde_json::json!(true)),
            "{work}"
        );
        for key in ["copies", "kept_apart"] {
            assert_eq!(work.get(key), None, "{key} on {work}");
        }
        for edition in work["editions"].as_array().expect("editions") {
            for key in ["copies", "set", "automatic", "matched", "chapters"] {
                assert_eq!(edition.get(key), None, "{key} on {edition}");
            }
        }
    }

    /// Three copies of Foo v01 under one key: `/api/library/works/{slug}`
    /// never emits `copies` (and emits `"curation": true` for admins alone);
    /// `/api/library/works/{slug}/curation` lists v01b shown then v01c and v01
    /// for admins and refuses a reader with 403.
    #[tokio::test]
    async fn an_admin_sees_each_editions_copies_and_a_reader_sees_no_key() {
        let shelf = Shelf::new("copies-admin-reader");
        let raw = shelf.directory_of(
            "Raw",
            RAW,
            &[
                ("Foo/Foo v01.cbz", &[1580; 3]),
                ("Foo/Foo v01b.cbz", &[1560; 5]),
                ("Foo/Foo v01c.cbz", &[1600; 4]),
            ],
        );
        shelf.derive();
        let slug = shelf.slug(&shelf.digest(&raw, "Foo/Foo v01b.cbz"));
        let router = shelf.serve();

        let work = get_json(&router, &format!("/api/library/works/{slug}")).await;
        assert_lean_work(&work, true);

        let administered = get_json(&router, &format!("/api/library/works/{slug}/curation")).await;
        assert_eq!(
            copies(&administered),
            BTreeMap::from([(
                "ja".to_owned(),
                Some(vec![
                    shown(&shelf, &raw, "Foo/Foo v01b.cbz", (5, Some(1560)), "pages"),
                    spare(&shelf, &raw, "Foo/Foo v01c.cbz", 4, Some(1600)),
                    spare(&shelf, &raw, "Foo/Foo v01.cbz", 3, Some(1580)),
                ])
            )]),
            "{administered}"
        );

        shelf.demote();
        let read = get_json(&router, &format!("/api/library/works/{slug}")).await;
        assert_lean_work(&read, false);
        let refused = get(&router, &format!("/api/library/works/{slug}/curation")).await;
        assert_eq!(refused.status(), axum::http::StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn the_work_route_marks_each_file_of_a_chapter_copy() {
        const VOLUME: &str = "Foo/Foo v01.cbz";
        const CHAPTERS: [&str; 2] = ["Foo/Foo v01 c09.cbz", "Foo/Foo v01 c10.cbz"];
        let shelf = Shelf::new("copies-chapter");
        let raw = shelf.directory("Raw", RAW, &[VOLUME, CHAPTERS[0], CHAPTERS[1]]);
        taiyaku_library::libraries::set_match_by_content(
            &shelf.library.conn(),
            raw.libraries[0],
            false,
        )
        .expect("turns matching off");
        shelf.derive();
        let volume = shelf.digest(&raw, VOLUME);
        let url = format!("/api/library/works/{}/curation", shelf.slug(&volume));
        let work = get_json(&shelf.serve(), &url).await;

        let cards = work["editions"][0]["copies"].as_array().expect("copies");
        let flags: Vec<_> = cards
            .iter()
            .map(|card| {
                (
                    card["sha256"].as_str().expect("a digest"),
                    card["chapter"].as_bool(),
                    card["can_pick"].as_bool(),
                )
            })
            .collect();
        let chapters = CHAPTERS.map(|path| shelf.digest(&raw, path));
        assert_eq!(
            flags,
            [
                (volume.as_str(), Some(false), Some(true)),
                (chapters[0].as_str(), Some(true), Some(false)),
                (chapters[1].as_str(), Some(true), Some(false)),
            ],
            "{work}"
        );

        taiyaku_library::libraries::set_each_copy_an_edition(
            &shelf.library.conn(),
            raw.libraries[0],
            true,
        )
        .expect("shows each copy in its own edition");
        shelf.derive();
        let work = get_json(&shelf.serve(), &url).await;
        assert_eq!(work["editions"][0]["set"]["chapter"], false, "{work}");
        assert_eq!(work["editions"][1]["set"]["chapter"], true, "{work}");
        assert_eq!(work["editions"][1]["is_chapter_edition"], true, "{work}");
    }

    /// With the copies switch on, Foo v01b (5 pages) keeps `ja` and v01c (4)
    /// and v01 (3) are editions of their own. Each of the three names the key
    /// its set keeps, the digest of the file it shows and whether a pick names
    /// it, and that file's path, page height and how it was found, as a copy's
    /// row does. Once a pick shows v01, `ja` names it, picked, and names v01b
    /// as the copy the automatic order would show, which no edition names
    /// before the pick. `/api/library/works/{slug}` omits `set` and `automatic`,
    /// and `/curation` refuses a reader with 403.
    #[tokio::test]
    async fn each_copy_edition_names_its_set_to_an_admin_and_to_no_reader() {
        let shelf = Shelf::new("copies-sets");
        let raw = shelf.directory_of(
            "Raw",
            RAW,
            &[
                ("Foo/Foo v01.cbz", &[1600; 3]),
                ("Foo/Foo v01b.cbz", &[1600; 5]),
                ("Foo/Foo v01c.cbz", &[1600; 4]),
            ],
        );
        {
            let conn = shelf.library.conn();
            let manga: i64 = conn
                .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
                    r.get(0)
                })
                .expect("the library");
            taiyaku_library::libraries::set_each_copy_an_edition(&conn, manga, true)
                .expect("turns the switch on");
        }
        shelf.derive();
        let [v01, v01b, v01c] = ["Foo/Foo v01.cbz", "Foo/Foo v01b.cbz", "Foo/Foo v01c.cbz"]
            .map(|file| shelf.digest(&raw, file));
        let slug = shelf.slug(&v01b);
        let router = shelf.serve();
        let lean_address = format!("/api/library/works/{slug}");
        let address = format!("/api/library/works/{slug}/curation");
        // Each edition's key and its `set`, or null where it has none.
        let sets = |work: &serde_json::Value| -> Vec<(String, serde_json::Value)> {
            work["editions"]
                .as_array()
                .expect("editions")
                .iter()
                .map(|edition| {
                    (
                        edition["key"].as_str().expect("a key").to_owned(),
                        edition.get("set").cloned().unwrap_or_default(),
                    )
                })
                .collect()
        };
        let at = |rel: &str| raw.path.join(rel).display().to_string();
        let set = |sha256: &str, rel: &str, pages: u32, picked: bool| {
            serde_json::json!({
                "key": "ja",
                "sha256": sha256,
                "picked": picked,
                "chapter": false,
                "path": at(rel),
                "pages": pages,
                "height": 1600,
                "how": "name",
                "pair": null,
            })
        };
        // Each edition's key and its `automatic`, or null where it has none.
        let automatic = |work: &serde_json::Value| -> Vec<(String, serde_json::Value)> {
            work["editions"]
                .as_array()
                .expect("editions")
                .iter()
                .map(|edition| {
                    (
                        edition["key"].as_str().expect("a key").to_owned(),
                        edition.get("automatic").cloned().unwrap_or_default(),
                    )
                })
                .collect()
        };

        let lean = get_json(&router, &lean_address).await;
        assert_lean_work(&lean, true);

        let administered = get_json(&router, &address).await;
        assert_eq!(
            sets(&administered),
            [
                ("ja".to_owned(), set(&v01b, "Foo/Foo v01b.cbz", 5, false)),
                ("ja-2".to_owned(), set(&v01c, "Foo/Foo v01c.cbz", 4, false)),
                ("ja-3".to_owned(), set(&v01, "Foo/Foo v01.cbz", 3, false)),
            ],
            "{administered}"
        );
        assert!(
            administered["editions"]
                .as_array()
                .expect("editions")
                .iter()
                .all(|edition| edition.get("copies").is_none()),
            "copy-set editions without spares omit copies while still carrying set.pages: {administered}"
        );
        assert!(
            automatic(&administered).iter().all(|(_, of)| of.is_null()),
            "no pick, so no edition names an automatic copy: {administered}"
        );

        taiyaku_library::copies::put_pick(&shelf.library.conn(), &v01, None, &[])
            .expect("picks v01");
        shelf.derive();
        let picked = get_json(&router, &address).await;
        let mut after = sets(&picked);
        assert_eq!(
            after.first(),
            Some(&("ja".to_owned(), set(&v01, "Foo/Foo v01.cbz", 3, true))),
            "{picked}"
        );
        let mut others: Vec<serde_json::Value> =
            after.split_off(1).into_iter().map(|(_, set)| set).collect();
        others.sort_by_key(|set| set["sha256"].as_str().map(str::to_owned));
        let mut expected = vec![
            set(&v01b, "Foo/Foo v01b.cbz", 5, false),
            set(&v01c, "Foo/Foo v01c.cbz", 4, false),
        ];
        expected.sort_by_key(|set| set["sha256"].as_str().map(str::to_owned));
        assert_eq!(others, expected, "{picked}");
        let named: Vec<(String, serde_json::Value)> = automatic(&picked)
            .into_iter()
            .filter(|(_, of)| !of.is_null())
            .collect();
        assert_eq!(
            named,
            [("ja".to_owned(), serde_json::json!(v01b))],
            "the plain key names v01b, which the automatic order shows: {picked}"
        );

        shelf.demote();
        let read = get_json(&router, &lean_address).await;
        assert_lean_work(&read, false);
        assert_eq!(
            get(&router, &address).await.status(),
            axum::http::StatusCode::FORBIDDEN
        );
    }

    /// A copy edition a stored pair joined, the pair naming its file, names
    /// to an admin how it came, by content, and that pair: as the shelf of
    /// three copies above, with a pair written onto `ja-2`, v01c's edition.
    #[tokio::test]
    async fn a_copy_edition_joined_by_content_names_its_pair() {
        let shelf = Shelf::new("copies-sets-content");
        let raw = shelf.directory_of(
            "Raw",
            RAW,
            &[
                ("Foo/Foo v01.cbz", &[1600; 3]),
                ("Foo/Foo v01b.cbz", &[1600; 5]),
                ("Foo/Foo v01c.cbz", &[1600; 4]),
            ],
        );
        {
            let conn = shelf.library.conn();
            let manga: i64 = conn
                .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
                    r.get(0)
                })
                .expect("the library");
            taiyaku_library::libraries::set_each_copy_an_edition(&conn, manga, true)
                .expect("turns the switch on");
        }
        shelf.derive();
        let v01c = shelf.digest(&raw, "Foo/Foo v01c.cbz");
        let other = "f".repeat(64);
        shelf
            .library
            .conn()
            .execute_batch(&format!(
                "INSERT INTO content_match
                   (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
                 VALUES (41, '{v01c}', '{other}', 0.93, 4, 4, 4, 4, 4, '[]');
                 UPDATE edition SET joined_by = 41 WHERE key = 'ja-2';"
            ))
            .expect("a pair joins ja-2");
        let slug = shelf.slug(&v01c);
        let router = shelf.serve();

        let work = get_json(&router, &format!("/api/library/works/{slug}/curation")).await;

        let set = work["editions"]
            .as_array()
            .expect("editions")
            .iter()
            .find(|edition| edition["key"] == "ja-2")
            .map(|edition| edition["set"].clone())
            .expect("ja-2");
        assert_eq!(
            (
                set["sha256"].clone(),
                set["how"].clone(),
                set["pair"].clone()
            ),
            (
                serde_json::json!(v01c),
                serde_json::json!("content"),
                serde_json::json!({"id": 41, "score": 0.93, "accepted": false})
            ),
            "{work}"
        );
    }

    /// Foo v01 in English, one file, beside the raw's two copies of it: the
    /// raw lists both copies and the English carries no `copies` key, where
    /// an empty list or the shown copy alone would read as a list to draw.
    #[tokio::test]
    async fn an_edition_without_spares_has_no_copies_key() {
        let shelf = Shelf::new("copies-none");
        let volumes = shelf.directory_of("Volumes", VOLUMES, &[("Foo/Foo v01.cbz", &[1600; 3])]);
        let raw = shelf.directory_of(
            "Raw",
            RAW,
            &[
                ("Foo/Foo v01.cbz", &[1600; 3]),
                ("Foo/Foo v01b.cbz", &[1600; 5]),
            ],
        );
        shelf.derive();
        let slug = shelf.slug(&shelf.digest(&volumes, "Foo/Foo v01.cbz"));
        assert_eq!(
            shelf.slug(&shelf.digest(&raw, "Foo/Foo v01b.cbz")),
            slug,
            "the fixture: names put both editions in one work"
        );

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;

        assert_eq!(
            copies(&work),
            BTreeMap::from([
                ("en".to_owned(), None),
                (
                    "ja".to_owned(),
                    Some(vec![
                        shown(&shelf, &raw, "Foo/Foo v01b.cbz", (5, Some(1600)), "pages"),
                        spare(&shelf, &raw, "Foo/Foo v01.cbz", 3, Some(1600)),
                    ])
                ),
            ]),
            "{work}"
        );
    }

    /// Four volumes of two copies each, every one shown by a step of its
    /// own: v01b by its pages, v02 by its name, v03b by its height past the
    /// margin, and v04b, which loses every other step, by the admin's pick.
    /// Only the shown copy carries `shown_by`, and only the picked one
    /// reads `picked`.
    #[tokio::test]
    async fn shown_by_names_the_step() {
        let shelf = Shelf::new("copies-shown-by");
        let raw = shelf.directory_of(
            "Raw",
            RAW,
            &[
                ("Foo/Foo v01.cbz", &[1600; 3]),
                ("Foo/Foo v01b.cbz", &[1600; 5]),
                ("Foo/Foo v02.cbz", &[1600; 3]),
                ("Foo/Foo v02b.cbz", &[1600; 3]),
                ("Foo/Foo v03.cbz", &[1200; 5]),
                ("Foo/Foo v03b.cbz", &[1600; 3]),
                ("Foo/Foo v04.cbz", &[1600; 5]),
                ("Foo/Foo v04b.cbz", &[1600; 3]),
            ],
        );
        shelf.derive();
        let loser = shelf.digest(&raw, "Foo/Foo v04b.cbz");
        taiyaku_library::copies::put_pick(&shelf.library.conn(), &loser, Some(1), &[])
            .expect("picks v04b");
        shelf.derive();
        let router = shelf.serve();

        let picked = |copy: Copy| Copy {
            picked: true,
            ..copy
        };
        for (shows, why, spares) in [
            (
                shown(&shelf, &raw, "Foo/Foo v01b.cbz", (5, Some(1600)), "pages"),
                "pages",
                vec![spare(&shelf, &raw, "Foo/Foo v01.cbz", 3, Some(1600))],
            ),
            (
                shown(&shelf, &raw, "Foo/Foo v02.cbz", (3, Some(1600)), "name"),
                "name",
                vec![spare(&shelf, &raw, "Foo/Foo v02b.cbz", 3, Some(1600))],
            ),
            (
                shown(&shelf, &raw, "Foo/Foo v03b.cbz", (3, Some(1600)), "height"),
                "height",
                vec![spare(&shelf, &raw, "Foo/Foo v03.cbz", 5, Some(1200))],
            ),
            (
                picked(shown(
                    &shelf,
                    &raw,
                    "Foo/Foo v04b.cbz",
                    (3, Some(1600)),
                    "pick",
                )),
                "pick",
                vec![spare(&shelf, &raw, "Foo/Foo v04.cbz", 5, Some(1600))],
            ),
        ] {
            let slug = shelf.slug(&shows.sha256);
            let work = get_json(&router, &format!("/api/library/works/{slug}/curation")).await;
            let mut want = vec![shows];
            want.extend(spares);
            assert_eq!(
                copies(&work),
                BTreeMap::from([("ja".to_owned(), Some(want))]),
                "shown by {why}: {work}"
            );
        }
    }

    /// The two spellings of copy_sets' content tests.
    const SPACED: &str = "Kaguya-sama Zunousen";
    const UNDERSCORED: &str = "Kaguya-sama_Zunousen";

    /// `series`'s v05, or the copy `suffix` names, as a path under its
    /// directory.
    fn v05(series: &str, suffix: &str) -> String {
        format!("{series}/{series} v05{suffix}.cbz")
    }

    /// `A`'s v05 and `B`'s, three pages each, paired at 0.97; `B` also
    /// holds v05b and its v05's bytes again as `Zzz v09`. `A`'s shows by its
    /// name and `B`'s edition joins its set, bringing all three as spares by
    /// content. The pair names `B`'s v05 and so its bytes again, and those two
    /// carry it with its score; it does not name v05b, which carries none, as
    /// that pair never scored it.
    #[tokio::test]
    async fn a_content_spare_carries_its_pair_and_score() {
        let shelf = Shelf::new("copies-content-spare");
        let again = "Zzz/Zzz v09.cbz";
        for (dir, rel) in [
            ("A", v05(SPACED, "")),
            ("B", v05(UNDERSCORED, "")),
            ("B", v05(UNDERSCORED, "b")),
        ] {
            archive(&shelf.fixture.join(dir).join(rel));
        }
        std::fs::create_dir_all(shelf.fixture.join("B").join("Zzz")).expect("mkdir Zzz");
        std::fs::copy(
            shelf.fixture.join("B").join(v05(UNDERSCORED, "")),
            shelf.fixture.join("B").join(again),
        )
        .expect("copies B's v05");
        let a = shelf.added("A", RAW);
        let b = shelf.added("B", RAW);
        shelf.derive();
        let host = shelf.digest(&a, &v05(SPACED, ""));
        let id = shelf.pair(&host, &shelf.digest(&b, &v05(UNDERSCORED, "")), 0.97);
        shelf.derive();
        let slug = shelf.slug(&host);

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;

        let by_content = |copy: Copy, pair: Option<(i64, f64)>| Copy {
            how: "content".to_owned(),
            pair,
            ..copy
        };
        assert_eq!(
            copies(&work),
            BTreeMap::from([(
                "ja".to_owned(),
                Some(vec![
                    shown(&shelf, &a, &v05(SPACED, ""), (3, None), "name"),
                    by_content(
                        spare(&shelf, &b, &v05(UNDERSCORED, ""), 3, None),
                        Some((id, 0.97))
                    ),
                    by_content(spare(&shelf, &b, again, 3, None), Some((id, 0.97))),
                    by_content(spare(&shelf, &b, &v05(UNDERSCORED, "b"), 3, None), None),
                ])
            )]),
            "{work}"
        );
    }

    /// `A`'s v05, 5 pages at 1200, and `B`'s, 3 at 1600, paired at 0.97:
    /// `B`'s shows by its height on an edition the pair joined, and as the
    /// pair names it, the shown copy is found by content and carries the
    /// pair, as `A`'s spare does.
    #[tokio::test]
    async fn a_shown_copy_its_pair_names_carries_it() {
        let shelf = Shelf::new("copies-shown-named");
        let a = shelf.directory_of("A", RAW, &[(&v05(SPACED, ""), &[1200; 5])]);
        let b = shelf.directory_of("B", RAW, &[(&v05(UNDERSCORED, ""), &[1600; 3])]);
        shelf.derive();
        let moved = shelf.digest(&b, &v05(UNDERSCORED, ""));
        let id = shelf.pair(&shelf.digest(&a, &v05(SPACED, "")), &moved, 0.97);
        shelf.derive();
        let slug = shelf.slug(&moved);

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;

        assert_eq!(
            copies(&work),
            BTreeMap::from([(
                "ja".to_owned(),
                Some(vec![
                    Copy {
                        how: "content".to_owned(),
                        pair: Some((id, 0.97)),
                        ..shown(&shelf, &b, &v05(UNDERSCORED, ""), (3, Some(1600)), "height")
                    },
                    Copy {
                        how: "content".to_owned(),
                        pair: Some((id, 0.97)),
                        ..spare(&shelf, &a, &v05(SPACED, ""), 5, Some(1200))
                    },
                ])
            )]),
            "{work}"
        );
    }

    /// `A`'s v05 (3 pages at 1650) paired at 0.97 with `B`'s v05 (5 at
    /// 1580), beside which `B` holds v05b (4 at 1610): v05b shows, by its
    /// pages over `A`'s copy within the height margin, on an edition the pair
    /// joined. The pair names `B`'s v05, which carries it, and not v05b, so
    /// the shown copy is found by content and carries no pair; `A`'s copy,
    /// on its own work, is a spare by name.
    #[tokio::test]
    async fn a_shown_copy_its_pair_does_not_name_carries_none() {
        let shelf = Shelf::new("copies-shown-unnamed");
        let a = shelf.directory_of("A", RAW, &[(&v05(SPACED, ""), &[1650; 3])]);
        let b = shelf.directory_of(
            "B",
            RAW,
            &[
                (&v05(UNDERSCORED, ""), &[1580; 5]),
                (&v05(UNDERSCORED, "b"), &[1610; 4]),
            ],
        );
        shelf.derive();
        let host = shelf.digest(&a, &v05(SPACED, ""));
        let id = shelf.pair(&host, &shelf.digest(&b, &v05(UNDERSCORED, "")), 0.97);
        shelf.derive();
        let slug = shelf.slug(&shelf.digest(&b, &v05(UNDERSCORED, "b")));

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;

        assert_eq!(
            copies(&work),
            BTreeMap::from([(
                "ja".to_owned(),
                Some(vec![
                    Copy {
                        how: "content".to_owned(),
                        ..shown(&shelf, &b, &v05(UNDERSCORED, "b"), (4, Some(1610)), "pages")
                    },
                    spare(&shelf, &a, &v05(SPACED, ""), 3, Some(1650)),
                    Copy {
                        how: "content".to_owned(),
                        pair: Some((id, 0.97)),
                        ..spare(&shelf, &b, &v05(UNDERSCORED, ""), 5, Some(1580))
                    },
                ])
            )]),
            "{work}"
        );
    }

    /// The pair from chapter `chapter` to volume `volume` at `c`, stored as
    /// the chapter's lookup stores it: its id.
    fn chapter_pair(shelf: &Shelf, chapter: &str, volume: &str, c: f64) -> i64 {
        let conn = shelf.library.conn();
        chapter_matches::store(
            &conn,
            chapter,
            &[NewChapterPair {
                kind: Kind::Volume,
                chapter: chapter.to_owned(),
                other: volume.to_owned(),
                c,
                long_paired: 10,
                span: 10,
                chapter_slots: 10,
                other_slots: 30,
                chapter_pages: 3,
                other_pages: 3,
                floor: None,
                runs: Vec::new(),
                volume_pages: None,
            }],
            &[volume],
            &ChapterMark {
                reading: None,
                volumes: "volumes".to_owned(),
                libraries: None,
                fingerprint_version: 1,
                scorer_version: 1,
            },
        )
        .unwrap_or_else(|e| panic!("stores {chapter}'s lookup: {e}"));
        conn.query_row(
            "SELECT id FROM chapter_match WHERE chapter = ?1 AND other = ?2",
            [chapter, volume],
            |r| r.get(0),
        )
        .expect("the pair's id")
    }

    /// Foo's v01 and its chapter c001 under `Raw`, c001's pages paired with
    /// v01's at 0.95 as a chapter's lookup stores its pair: derive places c001
    /// in v01 by its pages, a spare by name beside v01's own file, and its
    /// card carries that pair as `placed`, `{id, c}`, `can_pick: false`, and
    /// `placement: { kind: "pages", pair_id, c }`; v01's carries `null` and `can_pick: true`.
    #[tokio::test]
    async fn a_chapter_placed_by_its_pages_carries_its_pair_as_placed() {
        const VOLUME: &str = "Foo/Foo v01.cbz";
        const CHAPTER: &str = "Foo/Foo - c001.cbz";
        let shelf = Shelf::new("copies-placed");
        let raw = shelf.directory("Raw", RAW, &[VOLUME, CHAPTER]);
        shelf.derive();
        let volume = shelf.digest(&raw, VOLUME);
        let id = chapter_pair(&shelf, &shelf.digest(&raw, CHAPTER), &volume, 0.95);
        shelf.derive();

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{}/curation", shelf.slug(&volume)),
        )
        .await;

        assert_eq!(
            copies(&work),
            BTreeMap::from([(
                "ja".to_owned(),
                Some(vec![
                    // Shown with no step: no step of §3 separates a copy of
                    // chapters from the volume's (`separated_by`).
                    Copy {
                        shown: true,
                        shown_by: Some(None),
                        ..spare(&shelf, &raw, VOLUME, 3, None)
                    },
                    Copy {
                        chapter: true,
                        placed: Some((id, 0.95)),
                        can_pick: false,
                        chapter_label: Some("Ch. 1".to_owned()),
                        placement: Some(serde_json::json!({
                            "kind": "pages",
                            "pair_id": id,
                            "c": 0.95,
                        })),
                        can_split: true,
                        split_pair_id: Some(id),
                        ..spare(&shelf, &raw, CHAPTER, 3, None)
                    },
                ])
            )]),
            "{work}"
        );
    }

    /// Foo's v01 under `Raw` and its chapters c001 and c002 under `Chapters`
    /// (key `chapters`), each paired with v01 by its pages, at 0.95 and 0.93:
    /// derive places both in v01 under `chapters`, a chapter edition holding no
    /// spare, which carries `chapters` (and no `copies`) in reading order, each
    /// with `{ kind: "pages", pair_id, c }`; `ja`, holding v01 alone, carries neither.
    #[tokio::test]
    async fn an_edition_of_placed_chapters_with_no_spare_carries_its_copies() {
        const VOLUME: &str = "Foo/Foo v01.cbz";
        const CHAPTERS: [(&str, f64); 2] =
            [("Foo/Foo - c001.cbz", 0.95), ("Foo/Foo - c002.cbz", 0.93)];
        let shelf = Shelf::new("copies-placed-no-spare");
        let raw = shelf.directory("Raw", RAW, &[VOLUME]);
        let chapters = shelf.directory(
            "Chapters",
            ("chapters", "official", "en"),
            &CHAPTERS.map(|(chapter, _)| chapter),
        );
        shelf.derive();
        let volume = shelf.digest(&raw, VOLUME);
        let pairs = CHAPTERS.map(|(chapter, c)| {
            (
                chapter,
                chapter_pair(&shelf, &shelf.digest(&chapters, chapter), &volume, c),
                c,
            )
        });
        shelf.derive();

        let work = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{}/curation", shelf.slug(&volume)),
        )
        .await;

        assert_eq!(
            copies(&work),
            BTreeMap::from([("chapters".to_owned(), None), ("ja".to_owned(), None),]),
            "{work}"
        );
        let chapters_ed = work["editions"]
            .as_array()
            .expect("editions")
            .iter()
            .find(|ed| ed["key"] == "chapters")
            .expect("chapters edition");
        assert_eq!(chapters_ed["is_chapter_edition"], true, "{chapters_ed}");
        let lines = chapters_ed["chapters"].as_array().expect("chapters array");
        assert_eq!(lines.len(), 2, "{chapters_ed}");
        for (line, (rel, id, c)) in lines.iter().zip(pairs) {
            assert_eq!(line["sha256"], shelf.digest(&chapters, rel));
            assert_eq!(
                line["placement"],
                serde_json::json!({ "kind": "pages", "pair_id": id, "c": c })
            );
            assert_eq!(line["can_split"], true);
            assert_eq!(line["split_pair_id"], id);
            assert_eq!(line["can_undo_hand"], false);
            assert_eq!(line["spares"], serde_json::json!([]));
        }
    }
}

mod curation {
    use super::content_matches::{RAW, Shelf, archive};
    use super::get_anonymous;
    use crate::test_support::{self, get, get_json};
    use taiyaku_library::chapter_matches::{self, ChapterMark, Kind, NewChapterPair};
    use taiyaku_library::scan::{self, InLibrary};

    fn store_pair(
        shelf: &Shelf,
        kind: Kind,
        chapter: &str,
        other: &str,
        c: f64,
        (chapter_slots, other_slots): (u32, u32),
    ) -> i64 {
        let conn = shelf.library.conn();
        let (a, b) = if kind == Kind::SameNumber && chapter > other {
            (other, chapter)
        } else {
            (chapter, other)
        };
        chapter_matches::store(
            &conn,
            a,
            &[NewChapterPair {
                kind,
                chapter: a.to_owned(),
                other: b.to_owned(),
                c,
                long_paired: chapter_slots,
                span: chapter_slots,
                chapter_slots,
                other_slots,
                chapter_pages: 3,
                other_pages: 3,
                floor: None,
                runs: Vec::new(),
                volume_pages: None,
            }],
            &[b],
            &ChapterMark {
                reading: None,
                volumes: "volumes".to_owned(),
                libraries: None,
                fingerprint_version: 1,
                scorer_version: 1,
            },
        )
        .expect("stores chapter pair");
        if kind == Kind::SameNumber {
            chapter_matches::store(
                &conn,
                b,
                &[],
                &[],
                &ChapterMark {
                    reading: None,
                    volumes: "volumes".to_owned(),
                    libraries: None,
                    fingerprint_version: 1,
                    scorer_version: 1,
                },
            )
            .expect("records companion lookup");
        }
        conn.query_row(
            "SELECT id FROM chapter_match WHERE kind = ?1 AND chapter = ?2 AND other = ?3",
            rusqlite::params![kind.as_str(), a, b],
            |r| r.get(0),
        )
        .expect("pair id")
    }

    #[tokio::test]
    async fn curation_refuses_a_reader_with_403() {
        let shelf = Shelf::new("curation-refuses-reader");
        let raw = shelf.directory("Raw", RAW, &["Foo/Foo v01.cbz"]);
        shelf.derive();
        let slug = shelf.slug(&shelf.digest(&raw, "Foo/Foo v01.cbz"));
        let path = format!("/api/library/works/{slug}/curation");

        let (_router, state) = shelf.serve_with_state();
        let unauthenticated = crate::build_router(std::sync::Arc::clone(&state));
        assert_eq!(
            get_anonymous(&unauthenticated, &path).await.status(),
            axum::http::StatusCode::UNAUTHORIZED
        );

        let key_router = test_support::key_authenticating(crate::build_router(state));
        assert_eq!(
            get(&key_router, &path).await.status(),
            axum::http::StatusCode::FORBIDDEN
        );

        let router = shelf.serve();
        assert_eq!(
            get(&router, "/api/library/works/no-such-slug/curation")
                .await
                .status(),
            axum::http::StatusCode::NOT_FOUND
        );
        assert_eq!(
            get(&router, &path).await.status(),
            axum::http::StatusCode::OK
        );

        shelf.demote();
        assert_eq!(
            get(&router, &path).await.status(),
            axum::http::StatusCode::FORBIDDEN
        );
    }

    #[tokio::test]
    async fn curation_lists_chapter_lines_with_pages_hand_and_copy_anchor_provenance() {
        let shelf = Shelf::new("curation-provenance");
        let raw = shelf.directory("Raw", RAW, &["S/S v01.cbz"]);
        let fan = shelf.directory_of(
            "Fan",
            ("fan", "fan", "en"),
            &[
                ("S/S - c001.cbz", &[1600; 3]),
                ("S/S - c002.cbz", &[1600; 3]),
                ("S/S - c003 [GroupA].cbz", &[1500; 3]),
                ("S/S - c003 [GroupB].cbz", &[1800; 3]),
                ("S/S - c004.cbz", &[1600; 3]),
            ],
        );
        // Add c005 in a matching-off library under the same `fan` edition key so it joins S v01 by name.
        archive(&shelf.fixture.join("Plain/S/S - v01 c005.cbz"));
        let plain = {
            let conn = shelf.library.conn();
            let root = scan::add_root_in(
                &conn,
                &shelf.fixture.join("Plain"),
                InLibrary::Named("Plain"),
            )
            .expect("adds Plain root");
            taiyaku_library::libraries::set_match_by_content(&conn, root.libraries[0], false)
                .expect("Plain matching off");
            conn.execute(
                "UPDATE root SET edition_key = 'fan', default_kind = 'fan', default_language = 'en'
                  WHERE id = ?1",
                [root.id],
            )
            .expect("labels Plain");
            scan::scan_root(&conn, &root).expect("scans Plain");
            root
        };
        shelf.derive();

        let v01 = shelf.digest(&raw, "S/S v01.cbz");
        let c001 = shelf.digest(&fan, "S/S - c001.cbz");
        let c002 = shelf.digest(&fan, "S/S - c002.cbz");
        let c003_a = shelf.digest(&fan, "S/S - c003 [GroupA].cbz");
        let c003_b = shelf.digest(&fan, "S/S - c003 [GroupB].cbz");
        let c004 = shelf.digest(&fan, "S/S - c004.cbz");
        let c005 = shelf.digest(&plain, "S/S - v01 c005.cbz");

        let p_c001 = store_pair(&shelf, Kind::Volume, &c001, &v01, 0.95, (10, 30));
        let p_c003_anchor = store_pair(&shelf, Kind::Volume, &c003_a, &v01, 0.94, (10, 30));
        let _p_c003_copy = store_pair(&shelf, Kind::SameNumber, &c003_a, &c003_b, 0.88, (10, 10));
        // Even with a volume pair present, a hand placement must win.
        let _p_c002_ignored = store_pair(&shelf, Kind::Volume, &c002, &v01, 0.91, (10, 30));
        taiyaku_library::chapter_placements::put(&shelf.library.conn(), &c002, "S", 1.0, None)
            .expect("hand-places c002");
        shelf.derive();

        let router = shelf.serve();
        let v01_curation = get_json(
            &router,
            &format!("/api/library/works/{}/curation", shelf.slug(&v01)),
        )
        .await;
        let fan_ed = v01_curation["editions"]
            .as_array()
            .expect("editions")
            .iter()
            .find(|ed| ed["key"] == "fan")
            .expect("alt edition");
        assert_eq!(fan_ed["is_chapter_edition"], true, "{fan_ed}");
        let lines = fan_ed["chapters"].as_array().expect("chapters");
        let by_sha = |sha: &str| {
            lines
                .iter()
                .find(|line| line["sha256"] == sha)
                .unwrap_or_else(|| panic!("missing chapter {sha}: {fan_ed}"))
                .clone()
        };

        let line1 = by_sha(&c001);
        assert_eq!(
            line1["placement"],
            serde_json::json!({ "kind": "pages", "pair_id": p_c001, "c": 0.95 })
        );
        assert_eq!(line1["can_split"], true);
        assert_eq!(line1["split_pair_id"], p_c001);
        assert_eq!(line1["can_undo_hand"], false);

        let line2 = by_sha(&c002);
        assert_eq!(
            line2["placement"],
            serde_json::json!({ "kind": "hand", "series": "S", "volume": 1.0 })
        );
        assert_eq!(line2["can_split"], false);
        assert_eq!(line2["split_pair_id"], serde_json::Value::Null);
        assert_eq!(line2["can_undo_hand"], true);
        assert_eq!(line2["hand_sha256"], c002);

        let line3 = by_sha(&c003_b);
        assert_eq!(
            line3["placement"],
            serde_json::json!({ "kind": "copy_anchor", "pair_id": p_c003_anchor, "c": 0.94 })
        );
        assert_eq!(line3["can_split"], true);
        assert_eq!(line3["split_pair_id"], p_c003_anchor);
        assert_eq!(line3["can_undo_hand"], false);
        assert_eq!(line3["shown_by"], "height");
        assert_eq!(line3["spares"].as_array().map(Vec::len), Some(1));
        assert_eq!(line3["spares"][0]["sha256"], c003_a);

        let line5 = by_sha(&c005);
        assert_eq!(line5["placement"], serde_json::json!({ "kind": "name" }));
        assert_eq!(line5["can_split"], false);
        assert_eq!(line5["split_pair_id"], serde_json::Value::Null);
        assert_eq!(line5["can_undo_hand"], false);

        // Unplaced entry chapter (c004) emits placement: null, never kind: "name".
        let entry_curation = get_json(
            &router,
            &format!("/api/library/works/{}/curation", shelf.slug(&c004)),
        )
        .await;
        assert_eq!(entry_curation["chapter_entry"], true, "{entry_curation}");
        let entry_line = &entry_curation["editions"][0]["chapters"][0];
        assert_eq!(entry_line["sha256"], c004);
        assert_eq!(entry_line["placement"], serde_json::Value::Null);
        assert_eq!(entry_line["can_split"], false);
        assert_eq!(entry_line["can_undo_hand"], false);
    }

    #[tokio::test]
    async fn curation_groups_chapter_spares_under_their_shown_chapter_with_can_pick_true() {
        let shelf = Shelf::new("curation-chapter-spares");
        let fan = shelf.directory_of(
            "Fan",
            ("fan", "fan", "en"),
            &[
                ("S/S - c004 [GroupA].cbz", &[1400; 3]),
                ("S/S - c004 [GroupB].cbz", &[1600; 3]),
                ("S/S - c005 [GroupA].cbz", &[1400; 3]),
                ("S/S - c005 [GroupB].cbz", &[1600; 3]),
            ],
        );
        shelf.derive();
        let c4_a = shelf.digest(&fan, "S/S - c004 [GroupA].cbz");
        let c4_b = shelf.digest(&fan, "S/S - c004 [GroupB].cbz");
        let c5_a = shelf.digest(&fan, "S/S - c005 [GroupA].cbz");
        let c5_b = shelf.digest(&fan, "S/S - c005 [GroupB].cbz");
        let p4 = store_pair(&shelf, Kind::SameNumber, &c4_a, &c4_b, 0.85, (10, 10));
        let p5 = store_pair(&shelf, Kind::SameNumber, &c5_a, &c5_b, 0.88, (10, 10));
        shelf.derive();

        let entry = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{}/curation", shelf.slug(&c4_b)),
        )
        .await;
        let chapters = entry["editions"][0]["chapters"]
            .as_array()
            .expect("chapters");
        assert_eq!(chapters.len(), 2, "{entry}");

        assert_eq!(chapters[0]["sha256"], c4_b);
        assert_eq!(chapters[0]["shown_by"], "height");
        assert_eq!(chapters[0]["spares"].as_array().map(Vec::len), Some(1));
        assert_eq!(chapters[0]["spares"][0]["sha256"], c4_a);
        assert_eq!(chapters[0]["spares"][0]["can_pick"], true);
        assert_eq!(
            chapters[0]["spares"][0]["placed"],
            serde_json::json!({ "id": p4, "c": 0.85 })
        );

        assert_eq!(chapters[1]["sha256"], c5_b);
        assert_eq!(chapters[1]["shown_by"], "height");
        assert_eq!(chapters[1]["spares"].as_array().map(Vec::len), Some(1));
        assert_eq!(chapters[1]["spares"][0]["sha256"], c5_a);
        assert_eq!(chapters[1]["spares"][0]["can_pick"], true);
        assert_eq!(
            chapters[1]["spares"][0]["placed"],
            serde_json::json!({ "id": p5, "c": 0.88 })
        );
    }

    #[tokio::test]
    async fn curation_marks_chapter_spare_behind_volume_file_with_can_pick_false() {
        let shelf = Shelf::new("curation-behind-volume");
        let raw = shelf.directory("Raw", RAW, &["S/S v01.cbz", "S/S - c001.cbz"]);
        shelf.derive();
        let v01 = shelf.digest(&raw, "S/S v01.cbz");
        let c001 = shelf.digest(&raw, "S/S - c001.cbz");
        let p = store_pair(&shelf, Kind::Volume, &c001, &v01, 0.95, (10, 30));
        shelf.derive();

        let curation = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{}/curation", shelf.slug(&v01)),
        )
        .await;
        let ed = &curation["editions"][0];
        assert_eq!(ed["is_chapter_edition"], false, "{ed}");
        let copies = ed["copies"].as_array().expect("copies");
        assert_eq!(copies.len(), 2, "{ed}");
        assert_eq!(copies[0]["sha256"], v01);
        assert_eq!(copies[0]["chapter"], false);
        assert_eq!(copies[0]["can_pick"], true);

        assert_eq!(copies[1]["sha256"], c001);
        assert_eq!(copies[1]["chapter"], true);
        assert_eq!(copies[1]["can_pick"], false);
        assert_eq!(copies[1]["can_split"], true);
        assert_eq!(copies[1]["split_pair_id"], p);
        assert_eq!(
            copies[1]["placement"],
            serde_json::json!({ "kind": "pages", "pair_id": p, "c": 0.95 })
        );
    }

    #[tokio::test]
    async fn curation_lists_chapter_kept_apart_on_both_volume_and_entry_works() {
        let shelf = Shelf::new("curation-chapter-kept-apart");
        let raw = shelf.directory("Raw", RAW, &["S/S v01.cbz"]);
        let fan = shelf.directory("Fan", ("fan", "fan", "en"), &["S/S - c001.cbz"]);
        shelf.derive();
        let v01 = shelf.digest(&raw, "S/S v01.cbz");
        let c001 = shelf.digest(&fan, "S/S - c001.cbz");
        let pair_id = store_pair(&shelf, Kind::Volume, &c001, &v01, 0.95, (10, 30));
        chapter_matches::set_state(
            &shelf.library.conn(),
            &[pair_id],
            taiyaku_library::matches::State::Split,
            Some(1),
        )
        .expect("splits chapter pair");
        shelf.derive();

        let (v01_slug, entry_slug) = (shelf.slug(&v01), shelf.slug(&c001));
        let router = shelf.serve();

        let vol_curation =
            get_json(&router, &format!("/api/library/works/{v01_slug}/curation")).await;
        assert_eq!(
            vol_curation["kept_apart"],
            serde_json::json!([{
                "kind": "chapter",
                "id": pair_id,
                "split": pair_id,
                "chapter_sha256": c001,
                "chapter_path": fan.path.join("S/S - c001.cbz").display().to_string(),
                "series": "S",
                "volume": null,
                "volume_end": null,
                "slug": entry_slug,
                "is_volume_side": true,
            }]),
            "{vol_curation}"
        );

        let entry_curation = get_json(
            &router,
            &format!("/api/library/works/{entry_slug}/curation"),
        )
        .await;
        assert_eq!(
            entry_curation["kept_apart"],
            serde_json::json!([{
                "kind": "chapter",
                "id": pair_id,
                "split": pair_id,
                "chapter_sha256": c001,
                "chapter_path": fan.path.join("S/S - c001.cbz").display().to_string(),
                "series": "S",
                "volume": 1.0,
                "volume_end": null,
                "slug": v01_slug,
                "is_volume_side": false,
            }]),
            "{entry_curation}"
        );
    }

    #[tokio::test]
    async fn curation_lists_single_volume_targets_reflecting_volume_hand() {
        let shelf = Shelf::new("curation-target-volumes");
        let raw = shelf.directory(
            "Raw",
            RAW,
            &[
                "Oshi/Oshi v01.cbz",
                "Oshi/Oshi v02-03.cbz",
                "Oshi/Oshi v04.cbz",
                "Oshi/Oshi - c001.cbz",
                "Other/Other v01.cbz",
            ],
        );
        shelf.derive();
        let v01_slug = shelf.slug(&shelf.digest(&raw, "Oshi/Oshi v01.cbz"));
        let v04_slug = shelf.slug(&shelf.digest(&raw, "Oshi/Oshi v04.cbz"));
        let other_slug = shelf.slug(&shelf.digest(&raw, "Other/Other v01.cbz"));
        let entry_slug = shelf.slug(&shelf.digest(&raw, "Oshi/Oshi - c001.cbz"));
        {
            let conn = shelf.library.conn();
            let oshi_id: i64 = conn
                .query_row("SELECT id FROM series WHERE sort_title = 'Oshi'", [], |r| {
                    r.get(0)
                })
                .expect("Oshi series");
            conn.execute(
                "INSERT INTO series_title (series_id, title, kind, is_primary)
                 VALUES (?1, 'Oshi Display', 'english', 1)",
                [oshi_id],
            )
            .expect("display title");
            conn.execute(
                "UPDATE work SET volume_hand = 9.0, volume = 9.0 WHERE slug = ?1",
                [&v04_slug],
            )
            .expect("sets volume_hand");
        }

        let curation = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{entry_slug}/curation"),
        )
        .await;
        assert_eq!(
            curation["target_volumes"],
            serde_json::json!([
                {
                    "series": "Oshi",
                    "series_label": "Oshi Display",
                    "volume": 1.0,
                    "title": "Oshi v01",
                    "slug": v01_slug,
                    "same_series": true,
                },
                {
                    "series": "Oshi",
                    "series_label": "Oshi Display",
                    "volume": 9.0,
                    "title": "Oshi v04",
                    "slug": v04_slug,
                    "same_series": true,
                },
                {
                    "series": "Other",
                    "series_label": "Other",
                    "volume": 1.0,
                    "title": "Other v01",
                    "slug": other_slug,
                    "same_series": false,
                },
            ]),
            "{curation}"
        );
    }

    thread_local! {
        static CURATION_MUTATOR: std::cell::RefCell<Option<taiyaku_library::Library>> =
            const { std::cell::RefCell::new(None) };
    }

    fn mutate_curation_on_first_row(event: rusqlite::trace::TraceEvent<'_>) {
        if let rusqlite::trace::TraceEvent::Row(_) = event
            && let Some(other) = CURATION_MUTATOR.with(|m| m.borrow_mut().take())
        {
            let conn = other.conn();
            conn.execute_batch(
                "INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry)
                 VALUES (2, 'k2', 's-v02', 1, 2.0, 'S v02', 'rtl', 'fan', 0);
                 INSERT INTO edition (id, work_id, key, label) VALUES (20, 2, 'fan', 'Fan');
                 INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
                 VALUES (2, 20, 0, '/srv/fan/S v02.cbz', 'v2', 20, 1);",
            )
            .expect("concurrent writer inserts target volume");
            taiyaku_library::chapter_placements::put(&conn, "c1", "S", 1.0, None)
                .expect("concurrent writer places chapter by hand");
        }
    }

    #[test]
    fn curation_reads_all_sections_from_one_snapshot() {
        let fixture = test_support::Fixture::new("curation-one-snapshot");
        let db = fixture.path().join("library.db");
        let a = taiyaku_library::Library::open(&db).expect("first conn");
        {
            let conn = a.conn();
            conn.execute_batch(
                "INSERT INTO library (id, name, match_by_content) VALUES (1, 'Manga', 1);
                 INSERT INTO root (id, path) VALUES (1, '/srv');
                 INSERT INTO library_root (library_id, root_id) VALUES (1, 1);
                 INSERT INTO series (id, sort_title) VALUES (1, 'S');
                 INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry)
                 VALUES (1, 'k1', 's-v01', 1, 1.0, 'S v01', 'rtl', 'fan', 0);
                 INSERT INTO edition (id, work_id, key, label) VALUES (10, 1, 'fan', 'Fan');
                 INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id, copy_chapter)
                 VALUES (1, 10, 0, '/srv/fan/S - c001.cbz', 'c1', 10, 1, 1);",
            )
            .expect("seeds initial work");
        }
        let b = taiyaku_library::Library::open(&db).expect("second conn");
        CURATION_MUTATOR.with(|m| *m.borrow_mut() = Some(b));

        let admin = crate::auth::Principal {
            user_id: 1,
            role: crate::auth::Role::Admin,
            can_download: true,
            can_stream: true,
            can_stamp: true,
            access: taiyaku_library::account::Access::Every,
            visitor: false,
        };
        let mut conn = a.conn();
        conn.trace_v2(
            rusqlite::trace::TraceEventCodes::SQLITE_TRACE_ROW,
            Some(mutate_curation_on_first_row),
        )
        .expect("installs trace");
        let snapshot_body = crate::library_api::work_curation_body(&conn, &admin, "s-v01")
            .expect("reads curation body")
            .expect("work exists");
        conn.trace_v2(
            rusqlite::trace::TraceEventCodes::empty(),
            None::<fn(rusqlite::trace::TraceEvent<'_>)>,
        )
        .expect("clears trace");

        assert!(
            CURATION_MUTATOR.with(|m| m.borrow().is_none()),
            "concurrent writer must commit during the read"
        );
        assert_eq!(
            snapshot_body["editions"][0]["chapters"][0]["placement"],
            serde_json::json!({ "kind": "name" }),
            "snapshot must keep pre-commit chapter placement: {snapshot_body}"
        );
        assert_eq!(
            snapshot_body["target_volumes"]
                .as_array()
                .expect("targets")
                .len(),
            1,
            "snapshot must keep pre-commit target_volumes: {snapshot_body}"
        );

        let after_body = crate::library_api::work_curation_body(&conn, &admin, "s-v01")
            .expect("reads post-commit curation")
            .expect("work exists");
        assert_eq!(
            after_body["editions"][0]["chapters"][0]["placement"]["kind"],
            "hand"
        );
        assert_eq!(
            after_body["target_volumes"]
                .as_array()
                .expect("targets")
                .len(),
            2
        );
    }

    #[tokio::test]
    async fn curation_emits_cumulative_start_page_for_multi_chapter_editions() {
        let shelf = Shelf::new("curation-chapter-start-page");
        let fan = shelf.directory_of(
            "Fan",
            ("fan", "fan", "en"),
            &[
                ("S/S - c001.cbz", &[1600; 4]),
                ("S/S - c002.cbz", &[1600; 7]),
                ("S/S - c003.cbz", &[1600; 2]),
            ],
        );
        shelf.derive();
        let slug = shelf.slug(&shelf.digest(&fan, "S/S - c001.cbz"));
        let curation = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{slug}/curation"),
        )
        .await;
        let chapters = curation["editions"][0]["chapters"]
            .as_array()
            .expect("chapters");
        assert_eq!(chapters.len(), 3, "{curation}");
        assert_eq!(
            chapters
                .iter()
                .map(|line| (line["pages"].as_u64(), line["start_page"].as_u64()))
                .collect::<Vec<_>>(),
            [(Some(4), Some(0)), (Some(7), Some(4)), (Some(2), Some(11))]
        );
    }

    #[tokio::test]
    async fn work_curation_emits_between_volume_fields_and_null_placement() {
        let shelf = Shelf::new("curation-between-volume");
        let raw = shelf.directory("Raw", RAW, &["S/S v14.cbz"]);
        let fan = shelf.directory(
            "Fan",
            ("fan", "fan", "en"),
            &["S/S - c100.cbz", "S/S - c100.5.cbz"],
        );
        shelf.derive();
        let v14 = shelf.digest(&raw, "S/S v14.cbz");
        let c100 = shelf.digest(&fan, "S/S - c100.cbz");
        let c100_5 = shelf.digest(&fan, "S/S - c100.5.cbz");
        store_pair(&shelf, Kind::Volume, &c100, &v14, 0.9, (10, 30));
        shelf.derive();

        let extra_slug = shelf.slug(&c100_5);
        let curation = get_json(
            &shelf.serve(),
            &format!("/api/library/works/{extra_slug}/curation"),
        )
        .await;
        assert_eq!(curation["chapter_entry"], false, "{curation}");
        assert_eq!(curation["between_volume"], 14.0, "{curation}");
        assert_eq!(curation["between_side"], 1, "{curation}");
        assert_eq!(curation["between_order"], 100.5, "{curation}");
        assert_eq!(curation["between_extra"], true, "{curation}");
        assert_eq!(
            curation["between_end"],
            serde_json::Value::Null,
            "{curation}"
        );
        assert_eq!(
            curation["editions"][0]["chapters"][0]["placement"],
            serde_json::Value::Null,
            "{curation}"
        );
    }
}

#[tokio::test]
async fn library_api_emits_author_and_null_cover_for_coverless_epub() {
    let fixture = test_support::Fixture::new("library-api-epub-author");
    let tree = fixture.path().join("tree");
    let logo_red = test_support::solid_image([220, 40, 40], 64, 64, image::ImageFormat::Png);
    let cover_blue = test_support::solid_image([40, 40, 220], 64, 96, image::ImageFormat::Jpeg);
    test_support::write_test_epub(
        &tree.join("Covered/Covered v01.epub"),
        "Covered",
        Some("Natsume Soseki"),
        Some(&logo_red),
        Some(("images/z_cover.jpg", &cover_blue)),
        &["I am a cat."],
    );
    test_support::write_test_epub(
        &tree.join("Coverless/Coverless v01.epub"),
        "Coverless",
        Some("Marcel Proust"),
        None,
        None,
        &["Longtemps, je me suis couche de bonne heure."],
    );
    std::fs::create_dir_all(tree.join("Comic")).expect("creates comic dir");
    let _ = taiyaku_read::test_support::cbz_pages(&tree.join("Comic"), "Comic v01.cbz", 2, 0);

    let (router, state) = test_support::router_over_scanned_tree(&fixture, &tree);
    let (coverless_series, coverless_work_id, coverless_slug, coverless_key): (
        i64,
        i64,
        String,
        String,
    ) = {
        let conn = state.library.conn();
        conn.query_row(
            "SELECT w.series_id, w.id, w.slug, e.key
               FROM work w JOIN edition e ON e.work_id = w.id
              WHERE w.title = 'Coverless'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .expect("finds coverless work")
    };
    let (covered_series, covered_slug): (i64, String) = {
        let conn = state.library.conn();
        conn.query_row(
            "SELECT series_id, slug FROM work WHERE title = 'Covered'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("finds covered work")
    };
    let (comic_series, comic_slug): (i64, String) = {
        let conn = state.library.conn();
        conn.query_row(
            "SELECT w.series_id, w.slug
               FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE m.path LIKE '%/Comic v01.cbz'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("finds comic work")
    };
    {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             VALUES (1, ?1, ?2, 0, '2026-12-14T00:00:00Z')",
            rusqlite::params![coverless_work_id, coverless_key],
        )
        .expect("seeds progress for /home continuing");
    }

    let tag = crate::cover::render_tag("Coverless v01.epub").expect("epub tag");

    let home = get_json(&router, "/api/library/home").await;
    let continuing = home["continuing"].as_array().expect("continuing");
    let cont_coverless = continuing
        .iter()
        .find(|w| w["slug"] == coverless_slug)
        .expect("coverless in continuing");
    assert_eq!(cont_coverless["author"], "Marcel Proust");
    assert_eq!(cont_coverless["editions"][0]["author"], "Marcel Proust");
    assert_eq!(
        cont_coverless["editions"][0]["cover"],
        serde_json::Value::Null
    );

    let added = home["added"].as_array().expect("added");
    let added_covered = added
        .iter()
        .find(|w| w["slug"] == covered_slug)
        .expect("covered in added");
    assert_eq!(added_covered["author"], "Natsume Soseki");
    assert_eq!(added_covered["editions"][0]["author"], "Natsume Soseki");
    let covered_url = added_covered["editions"][0]["cover"]
        .as_str()
        .expect("covered cover url");
    assert!(
        covered_url.contains("?v=") && covered_url.ends_with(&format!("-{tag}")),
        "{covered_url}"
    );
    let added_comic = added
        .iter()
        .find(|w| w["slug"] == comic_slug)
        .expect("comic in added");
    assert_eq!(added_comic.get("author"), None);
    assert_eq!(added_comic["editions"][0].get("author"), None);

    let grid = get_json(&router, "/api/library/series").await;
    let series = grid["series"].as_array().expect("series");
    let grid_coverless = series
        .iter()
        .find(|s| s["id"] == coverless_series)
        .expect("coverless series");
    assert_eq!(grid_coverless["author"], "Marcel Proust");
    assert_eq!(grid_coverless["cover"], serde_json::Value::Null);
    let grid_covered = series
        .iter()
        .find(|s| s["id"] == covered_series)
        .expect("covered series");
    assert_eq!(grid_covered["author"], "Natsume Soseki");
    assert!(
        grid_covered["cover"]
            .as_str()
            .is_some_and(|c| c.ends_with(&format!("-{tag}"))),
        "{}",
        grid_covered["cover"]
    );
    let grid_comic = series
        .iter()
        .find(|s| s["id"] == comic_series)
        .expect("comic series");
    assert_eq!(grid_comic.get("author"), None);

    let one = get_json(&router, &format!("/api/library/series/{coverless_series}")).await;
    assert_eq!(one["series"]["author"], "Marcel Proust");
    assert_eq!(one["series"]["cover"], serde_json::Value::Null);
    assert_eq!(one["works"][0]["author"], "Marcel Proust");
    assert_eq!(one["works"][0]["editions"][0]["author"], "Marcel Proust");
    assert_eq!(
        one["works"][0]["editions"][0]["cover"],
        serde_json::Value::Null
    );

    let work = get_json(&router, &format!("/api/library/works/{coverless_slug}")).await;
    assert_eq!(work["author"], "Marcel Proust");
    assert_eq!(work["editions"][0]["author"], "Marcel Proust");
    assert_eq!(work["editions"][0]["cover"], serde_json::Value::Null);

    let search = get_json(&router, "/api/library/search?q=Coverless").await;
    assert_eq!(search["series"][0]["author"], "Marcel Proust");
    assert_eq!(search["series"][0]["cover"], serde_json::Value::Null);

    let cover_resp = get(
        &router,
        &format!("/api/library/series/{coverless_series}/cover"),
    )
    .await;
    assert_eq!(cover_resp.status(), axum::http::StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn custom_cover_cascade_and_admin_visibility() {
    use std::io::Write as _;

    let fixture = test_support::Fixture::new("library-api-custom-cover-cascade");
    let tree = fixture.path().join("tree");
    let red = test_support::solid_image([220, 40, 40], 200, 300, image::ImageFormat::Png);
    let red_alt = test_support::solid_image([200, 50, 50], 200, 300, image::ImageFormat::Png);
    let write_cbz = |rel: &str, bytes: &[u8]| {
        let p = tree.join(rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        let mut zip = zip::ZipWriter::new(std::fs::File::create(p).unwrap());
        zip.start_file("001.png", zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(bytes).unwrap();
        zip.finish().unwrap();
    };
    write_cbz("Manga/Manga - v01 [RAW].cbz", &red);
    write_cbz("Manga/Manga - v01 [EN].cbz", &red_alt);
    test_support::write_test_epub(
        &tree.join("Novel/Novel - v01.epub"),
        "Novel",
        Some("Author N"),
        None,
        None,
        &["Chapter one."],
    );

    let db_dir = fixture.path().join("db");
    std::fs::create_dir_all(&db_dir).unwrap();
    let library = taiyaku_library::Library::open(&db_dir.join("library.db")).unwrap();
    {
        let conn = library.conn();
        conn.execute(
            "UPDATE user SET password_hash = ?1 WHERE id = 1",
            [test_support::FIXTURE_PHC],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO api_key (user_id, name, secret_sha256) VALUES (1, 'the suite', ?1)",
            [taiyaku_library::credential::token_sha256(
                test_support::FIXTURE_KEY,
            )],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
             VALUES (99, 'regex', '\\[EN\\]', 'path', 'en')",
            [],
        )
        .unwrap();
        let root = taiyaku_library::scan::add_root(&conn, &tree).unwrap();
        taiyaku_library::scan::scan_root(&conn, &root).unwrap();
        taiyaku_library::derive::derive(&conn).unwrap();
    }
    let library = std::sync::Arc::new(library);
    let works = crate::Works::library(&library).unwrap();
    let (router, state) = test_support::router_over(library, works, &fixture);
    let (manga_series, manga_slug): (i64, String) = state
        .library
        .conn()
        .query_row(
            "SELECT s.id, w.slug
               FROM series s JOIN work w ON w.series_id = s.id
              WHERE w.title LIKE 'Manga%' LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("finds manga work");
    let (novel_series, novel_slug): (i64, String) = state
        .library
        .conn()
        .query_row(
            "SELECT s.id, w.slug
               FROM series s JOIN work w ON w.series_id = s.id
              WHERE w.title LIKE 'Novel%' LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("finds novel work");

    let put_cover = async |uri: &str, bytes: Vec<u8>| -> serde_json::Value {
        let response = router
            .clone()
            .oneshot(
                axum::http::Request::builder()
                    .method("PUT")
                    .uri(uri)
                    .header(axum::http::header::CONTENT_TYPE, "image/png")
                    .body(axum::body::Body::from(bytes))
                    .unwrap(),
            )
            .await
            .unwrap();
        let status = response.status();
        let body = test_support::body_string(response).await;
        assert_eq!(status, axum::http::StatusCode::OK, "PUT {uri}: {body}");
        serde_json::from_str(&body).unwrap()
    };

    // Coverless novel initially has null cover and 404 series cover.
    assert_eq!(
        get(
            &router,
            &format!("/api/library/series/{novel_series}/cover")
        )
        .await
        .status(),
        axum::http::StatusCode::NOT_FOUND
    );

    // 1. Upload work custom cover on coverless EPUB -> cascade across all library endpoints.
    let img1 = test_support::solid_image([40, 200, 40], 120, 160, image::ImageFormat::Png);
    let novel_put = put_cover(
        &format!("/api/library/works/{novel_slug}/cover"),
        img1.clone(),
    )
    .await;
    let novel_url = novel_put["cover"].as_str().unwrap().to_string();
    assert!(novel_url.starts_with(&format!("/api/library/works/{novel_slug}/cover?v=")));

    let home = get_json(&router, "/api/library/home").await;
    let novel_home = home["added"]
        .as_array()
        .unwrap()
        .iter()
        .find(|w| w["slug"] == novel_slug)
        .unwrap();
    assert_eq!(novel_home["editions"][0]["cover"], novel_url);
    assert!(
        novel_home.get("custom_cover").is_none(),
        "list endpoints omit custom_cover"
    );
    assert!(novel_home["editions"][0].get("custom_cover").is_none());

    let grid = get_json(&router, "/api/library/series").await;
    let novel_card = grid["series"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["id"] == novel_series)
        .unwrap();
    assert_eq!(novel_card["cover"], novel_url);
    assert!(
        novel_card.get("custom_cover").is_none(),
        "/series omits custom_cover"
    );

    let search = get_json(&router, "/api/library/search?q=Novel").await;
    assert_eq!(search["series"][0]["cover"], novel_url);
    assert!(
        search["series"][0].get("custom_cover").is_none(),
        "/search omits custom_cover"
    );

    let redirect = get(
        &router,
        &format!("/api/library/series/{novel_series}/cover?w=256"),
    )
    .await;
    assert_eq!(
        redirect.status(),
        axum::http::StatusCode::TEMPORARY_REDIRECT
    );
    assert_eq!(
        redirect.headers()[axum::http::header::LOCATION]
            .to_str()
            .unwrap(),
        format!("/api/library/works/{novel_slug}/cover?w=256")
    );

    // 2. Upload work custom cover on multi-edition Manga, then edition custom cover on `en`.
    let img2 = test_support::solid_image([40, 40, 220], 120, 160, image::ImageFormat::Png);
    let manga_work_put = put_cover(&format!("/api/library/works/{manga_slug}/cover"), img1).await;
    let manga_work_url = manga_work_put["cover"].as_str().unwrap().to_string();
    let manga_ed_put = put_cover(
        &format!("/api/library/works/{manga_slug}/en/cover"),
        img2.clone(),
    )
    .await;
    let manga_ed_url = manga_ed_put["cover"].as_str().unwrap().to_string();
    assert!(manga_ed_url.starts_with(&format!("/api/library/works/{manga_slug}/en/cover?v=")));

    let work_detail = get_json(&router, &format!("/api/library/works/{manga_slug}")).await;
    assert_eq!(work_detail["custom_cover"], true);
    assert_eq!(work_detail["curation"], true);
    let editions = work_detail["editions"].as_array().unwrap();
    let en = editions.iter().find(|e| e["key"] == "en").unwrap();
    let raw = editions.iter().find(|e| e["key"] == "raw").unwrap();
    assert_eq!(en["cover"], manga_ed_url);
    assert_eq!(en["custom_cover"], true);
    assert_eq!(raw["cover"], manga_work_url);
    assert_eq!(raw["custom_cover"], false);

    // 3. Upload series custom cover -> overrides series tile, series detail, and search.
    let series_put = put_cover(&format!("/api/library/series/{manga_series}/cover"), img2).await;
    let series_url = series_put["cover"].as_str().unwrap().to_string();
    assert!(series_url.starts_with(&format!("/api/library/series/{manga_series}/cover?v=")));

    let one = get_json(&router, &format!("/api/library/series/{manga_series}")).await;
    assert_eq!(one["series"]["cover"], series_url);
    assert_eq!(one["series"]["custom_cover"], true);
    assert!(
        one["works"][0].get("custom_cover").is_none(),
        "nested works in series detail omit custom_cover"
    );
    assert!(one["works"][0]["editions"][0].get("custom_cover").is_none());

    let search_manga = get_json(&router, "/api/library/search?q=Manga").await;
    assert_eq!(search_manga["series"][0]["cover"], series_url);
    assert!(search_manga["series"][0].get("custom_cover").is_none());

    // 4. Non-admin browser user AND admin API key must NEVER receive custom_cover booleans.
    let key_router =
        test_support::key_authenticating(crate::build_router(std::sync::Arc::clone(&state)));
    for path in [
        format!("/api/library/series/{manga_series}"),
        format!("/api/library/works/{manga_slug}"),
    ] {
        let json = get_json(&key_router, &path).await;
        assert!(
            !json.to_string().contains("\"custom_cover\""),
            "admin API key on {path} must omit custom_cover: {json}"
        );
        assert!(
            json.get("curation").is_none(),
            "admin API key on {path} must omit curation: {json}"
        );
    }

    let uid = taiyaku_library::account::add(&state.library.conn(), "viewer", "viewer-pass", "user")
        .unwrap();
    let user_router = test_support::authenticating_as(
        crate::build_router(std::sync::Arc::clone(&state)),
        &state.library,
        uid,
    );
    for path in [
        format!("/api/library/series/{manga_series}"),
        format!("/api/library/works/{manga_slug}"),
    ] {
        let json = get_json(&user_router, &path).await;
        assert!(
            !json.to_string().contains("\"custom_cover\""),
            "non-admin on {path} must omit custom_cover: {json}"
        );
        assert!(
            json.get("curation").is_none(),
            "non-admin on {path} must omit curation: {json}"
        );
    }
}

#[tokio::test]
async fn card_endpoints_report_finished_across_progress_and_marks_round_trip() {
    use axum::http::StatusCode;
    use serde_json::json;

    let (_, state, _fixture, [first, next]) = two_volumes_with_book(Some("One block."));
    let reader = marks_reader(&state, "finished reader", None);
    let (first_id, comic_series) = mark_work(&state, &first);
    let (next_id, _) = mark_work(&state, &next);
    let series_path = format!("/api/library/series/{comic_series}");
    let first_work_path = format!("/api/library/works/{first}");
    let next_work_path = format!("/api/library/works/{next}");

    let series_row = |grid: &serde_json::Value| -> serde_json::Value {
        grid["series"]
            .as_array()
            .expect("series array")
            .iter()
            .find(|s| s["id"] == comic_series)
            .cloned()
            .expect("comic series in list")
    };
    let work_in_series = |detail: &serde_json::Value, slug: &str| -> serde_json::Value {
        detail["works"]
            .as_array()
            .expect("works array")
            .iter()
            .find(|w| w["slug"] == slug)
            .cloned()
            .expect("work in series")
    };

    // Initial unstarted state across grid, series detail, work detail, search, and home.
    let grid = get_json(&reader, "/api/library/series").await;
    assert_eq!(series_row(&grid)["unread"], 2);
    assert_eq!(series_row(&grid)["finished"], 0);
    let detail = get_json(&reader, &series_path).await;
    assert_eq!(detail["series"]["unread"], 2);
    assert_eq!(detail["series"]["finished"], 0);
    assert_eq!(work_in_series(&detail, &first)["unread"], true);
    assert_eq!(work_in_series(&detail, &first)["finished"], false);
    let work_json = get_json(&reader, &first_work_path).await;
    assert_eq!(work_json["unread"], true);
    assert_eq!(work_json["finished"], false);
    let search = get_json(&reader, "/api/library/search?q=Series").await;
    assert_eq!(series_row(&search)["finished"], 0);
    let home = get_json(&reader, "/api/library/home").await;
    assert_eq!(card_on(&home, "added", &first)["finished"], false);

    // Mid-read progress on `first`: unread flips false, finished stays false.
    put_position(&reader, &first, "raw", 1).await;
    let detail = get_json(&reader, &series_path).await;
    assert_eq!(detail["series"]["unread"], 1);
    assert_eq!(detail["series"]["finished"], 0);
    assert_eq!(work_in_series(&detail, &first)["unread"], false);
    assert_eq!(work_in_series(&detail, &first)["finished"], false);
    let home = get_json(&reader, "/api/library/home").await;
    assert_eq!(card_on(&home, "continuing", &first)["finished"], false);

    // Mark `first` read via POST /api/library/marks -> unread: false, finished: true.
    assert_eq!(
        post_marks(
            &reader,
            "",
            json!({"action": "read", "works": [first_id], "series": []})
        )
        .await,
        (StatusCode::NO_CONTENT, String::new())
    );
    let detail = get_json(&reader, &series_path).await;
    assert_eq!(detail["series"]["unread"], 1);
    assert_eq!(detail["series"]["finished"], 1);
    assert_eq!(work_in_series(&detail, &first)["unread"], false);
    assert_eq!(work_in_series(&detail, &first)["finished"], true);
    assert_eq!(get_json(&reader, &first_work_path).await["finished"], true);
    let grid = get_json(&reader, "/api/library/series").await;
    assert_eq!(series_row(&grid)["unread"], 1);
    assert_eq!(series_row(&grid)["finished"], 1);
    let search = get_json(&reader, "/api/library/search?q=Series").await;
    assert_eq!(series_row(&search)["finished"], 1);
    let home = get_json(&reader, "/api/library/home").await;
    assert_eq!(card_on(&home, "read", &first)["finished"], true);

    // Finish `next` via PUT /api/works/{next}/progress with a comic end observation.
    let next_sidecar = {
        let conn = state.library.conn();
        taiyaku_library::project::sidecar(&conn, next_id).expect("projects next")
    };
    let next_end_slot = u32::try_from(
        next_sidecar.editions["en"]
            .slots(next_sidecar.work.reading)
            .len()
            - 1,
    )
    .expect("slot");
    let next_end = next_sidecar.editions["en"]
        .member_page(next_end_slot, next_sidecar.work.reading)
        .expect("end page");
    put_comic_end(&reader, &next, "en", next_end_slot, &next_end).await;
    let detail = get_json(&reader, &series_path).await;
    assert_eq!(detail["series"]["unread"], 0);
    assert_eq!(detail["series"]["finished"], 2);
    assert_eq!(work_in_series(&detail, &next)["unread"], false);
    assert_eq!(work_in_series(&detail, &next)["finished"], true);
    assert_eq!(get_json(&reader, &next_work_path).await["finished"], true);

    // Multi-edition supersede: a newer mid-read save on `first`'s other edition
    // (`en`) must clear `finished` even though `raw` retains its end observation.
    state
        .library
        .conn()
        .execute(
            "UPDATE progress SET updated = '2026-12-17 08:00:00' WHERE work_id = ?1",
            [first_id],
        )
        .expect("backdates finished raw");
    put_position(&reader, &first, "en", 0).await;
    let detail = get_json(&reader, &series_path).await;
    assert_eq!(detail["series"]["unread"], 0);
    assert_eq!(detail["series"]["finished"], 1);
    assert_eq!(work_in_series(&detail, &first)["unread"], false);
    assert_eq!(work_in_series(&detail, &first)["finished"], false);
    assert_eq!(get_json(&reader, &first_work_path).await["finished"], false);

    // Mark `next` unread via POST /api/library/marks -> unread increments, finished decrements.
    assert_eq!(
        post_marks(
            &reader,
            "",
            json!({"action": "unread", "works": [next_id], "series": []})
        )
        .await,
        (StatusCode::NO_CONTENT, String::new())
    );
    let detail = get_json(&reader, &series_path).await;
    assert_eq!(detail["series"]["unread"], 1);
    assert_eq!(detail["series"]["finished"], 0);
    assert_eq!(work_in_series(&detail, &next)["unread"], true);
    assert_eq!(work_in_series(&detail, &next)["finished"], false);
    let grid = get_json(&reader, "/api/library/series").await;
    assert_eq!(series_row(&grid)["unread"], 1);
    assert_eq!(series_row(&grid)["finished"], 0);
}

#[tokio::test]
async fn unread_mark_returns_204_with_taiyaku_clear_header_and_populates_work_card_cleared() {
    use axum::http::{Method, StatusCode};
    use serde_json::json;

    let (_, state, _fixture, [first, next]) = two_volumes_with_book(Some("One block."));
    let reader = marks_reader(&state, "clear header reader", None);
    let (first_id, comic_series) = mark_work(&state, &first);
    let series_path = format!("/api/library/series/{comic_series}");

    let work_card = |detail: &serde_json::Value, slug: &str| {
        detail["works"]
            .as_array()
            .expect("works array")
            .iter()
            .find(|w| w["slug"] == slug)
            .cloned()
            .expect("work card")
    };

    let before = get_json(&reader, &series_path).await;
    assert!(
        work_card(&before, &first).get("cleared").is_none(),
        "{before}"
    );
    assert!(
        work_card(&before, &next).get("cleared").is_none(),
        "{before}"
    );

    put_position(&reader, &first, "raw", 1).await;

    let read_response = test_support::send_json(
        &reader,
        Method::POST,
        "/api/library/marks",
        &json!({ "action": "read", "works": [first_id], "series": [] }),
    )
    .await;
    assert_eq!(read_response.status(), StatusCode::NO_CONTENT);
    assert!(read_response.headers().get("taiyaku-clear").is_none());

    let unread_response = test_support::send_json(
        &reader,
        Method::POST,
        "/api/library/marks",
        &json!({ "action": "unread", "works": [first_id], "series": [] }),
    )
    .await;
    assert_eq!(unread_response.status(), StatusCode::NO_CONTENT);
    let clear_id = unread_response
        .headers()
        .get("taiyaku-clear")
        .expect("unread mark includes Taiyaku-Clear header")
        .to_str()
        .expect("header is ASCII")
        .to_owned();
    assert!(
        taiyaku_library::saves::SaveId::try_from(clear_id.clone()).is_ok(),
        "clear id matches SaveId grammar: {clear_id}"
    );

    let after = get_json(&reader, &series_path).await;
    assert_eq!(work_card(&after, &first)["cleared"], json!(clear_id));
    assert!(work_card(&after, &next).get("cleared").is_none(), "{after}");

    let progress_response = get(&reader, &format!("/api/works/{first}/progress")).await;
    assert_eq!(progress_response.status(), StatusCode::OK);
    let progress_body: serde_json::Value =
        serde_json::from_str(&test_support::body_string(progress_response).await)
            .expect("progress JSON");
    assert_eq!(
        progress_body,
        json!({ "positions": [], "cleared": clear_id })
    );
}

#[tokio::test]
async fn checked_marks_require_exact_snapshots_and_never_fall_back_to_unconditional_writes() {
    use axum::http::{Method, StatusCode};
    use serde_json::json;

    let (_, state, _fixture, [first, next]) = two_volumes_with_book(Some("One block."));
    let reader = marks_reader(&state, "queued marks", None);
    let (a, series) = mark_work(&state, &first);
    let (b, _) = mark_work(&state, &next);
    let path = "/api/library/marks";
    let progress = format!("/api/works/{first}/progress");
    put_progress_body(
        &reader,
        &first,
        json!({"edition":"en","slot":0,"save":"tap"}),
    )
    .await;
    let before = get_json(&reader, &progress).await;
    let one = json!({"work": a, "slug": first, "saves":{"en":"tap"}, "cleared":null});
    let two = json!({"work": b, "slug": next, "saves":{}, "cleared":null});
    let batch = |expected| json!({"action":"unread","series":[],"works":[a,b],"expected":expected});
    for bad in [
        batch(json!(null)),
        batch(json!([{"work":a,"slug":first,"saves":{}},two])),
        batch(json!([{"work":a,"slug":first,"saves":{"en":null},"cleared":null},two])),
        batch(json!([{"work":a,"slug":first,"saves":{"en":"bad id"},"cleared":null},two])),
    ] {
        assert_eq!(
            post_marks(&reader, "", bad).await.0,
            StatusCode::UNPROCESSABLE_ENTITY
        );
    }
    for bad in [
        batch(json!([one])),
        batch(json!([one, one])),
        json!({"action":"read","works":[a],"series":[series],"expected":[one]}),
        json!({"action":"read","works":[a,a],"series":[],"expected":[one,two]}),
    ] {
        assert_eq!(
            post_marks(&reader, "", bad).await.0,
            StatusCode::BAD_REQUEST
        );
    }
    for bad in [
        json!({"work":a,"slug":"moved","saves":{"en":"tap"},"cleared":null}),
        json!({"work":a,"slug":first,"saves":{},"cleared":null}),
        json!({"work":a,"slug":first,"saves":{"en":"another"},"cleared":null}),
        json!({"work":a,"slug":first,"saves":{"en":"tap","raw":"old"},"cleared":null}),
        json!({"work":a,"slug":first,"saves":{"en":"tap"},"cleared":"unknown"}),
    ] {
        let response =
            test_support::send_json(&reader, Method::POST, path, &batch(json!([two, bad]))).await;
        assert_eq!(response.status(), StatusCode::CONFLICT);
        assert!(!response.headers().contains_key("taiyaku-checked"));
    }
    assert_eq!(get_json(&reader, &progress).await, before);
    assert_eq!(
        get(&reader, &format!("/api/works/{next}/progress"))
            .await
            .status(),
        StatusCode::NO_CONTENT
    );

    let response =
        test_support::send_json(&reader, Method::POST, path, &batch(json!([two, one]))).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert_eq!(response.headers()["taiyaku-checked"], "1");
    let clear = response.headers()["taiyaku-clear"].to_str().unwrap();
    let read = |clear| {
        json!({"action":"read","works":[a],"series":[],
        "expected":[{"work":a,"slug":first,"saves":{},"cleared":clear}]})
    };
    assert_eq!(
        post_marks(&reader, "", read(json!(null))).await.0,
        StatusCode::CONFLICT
    );
    let response = test_support::send_json(&reader, Method::POST, path, &read(json!(clear))).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert_eq!(response.headers()["taiyaku-checked"], "1");
    assert!(!response.headers().contains_key("taiyaku-clear"));
    let marked = get_json(&reader, &progress).await;
    assert_eq!(marked["cleared"], clear);
    assert_eq!(marked["positions"][0]["end"]["kind"], "comic");
    let legacy = json!({"action":"unread","series":[],"works":[a]});
    let response = test_support::send_json(&reader, Method::POST, path, &legacy).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert!(!response.headers().contains_key("taiyaku-checked"));
}
