use std::io::Write as _;
use std::sync::Arc;

use axum::{
    Router,
    body::Body,
    http::{HeaderMap, Request, StatusCode, header},
};
use tower::ServiceExt as _;

use crate::ServeState;
use crate::test_support::{
    self, Fixture, Mark, colour_of, drawn_marks, jxl_fixture, marked_jpeg, marks_of, solid_image,
    with_exif_orientation,
};

fn header_str(headers: &HeaderMap, name: header::HeaderName) -> &str {
    headers
        .get(&name)
        .unwrap_or_else(|| panic!("missing header {name}"))
        .to_str()
        .expect("ascii header")
}

fn long_edge_of(bytes: &[u8]) -> u32 {
    let img = image::load_from_memory(bytes).expect("decodable image");
    img.width().max(img.height())
}

fn custom_covers_root(state: &ServeState) -> std::path::PathBuf {
    taiyaku_library::custom_cover::directory_for(
        state
            .library
            .path()
            .expect("test uses a file-backed library"),
    )
}

async fn send(
    router: &Router,
    method: &str,
    uri: &str,
    content_type: Option<&str>,
    body: Vec<u8>,
    extra_headers: &[(&str, &str)],
) -> (StatusCode, HeaderMap, Vec<u8>) {
    let mut req = Request::builder().method(method).uri(uri);
    if let Some(ct) = content_type {
        req = req.header(header::CONTENT_TYPE, ct);
    }
    for (k, v) in extra_headers {
        req = req.header(*k, *v);
    }
    let response = router
        .clone()
        .oneshot(req.body(Body::from(body)).unwrap())
        .await
        .expect("router answers");
    let status = response.status();
    let headers = response.headers().clone();
    let bytes = axum::body::to_bytes(response.into_body(), 32 * 1024 * 1024)
        .await
        .expect("reads response body")
        .to_vec();
    (status, headers, bytes)
}

async fn send_json(
    router: &Router,
    method: &str,
    uri: &str,
    content_type: Option<&str>,
    body: Vec<u8>,
) -> (StatusCode, serde_json::Value) {
    let (status, _, bytes) = send(router, method, uri, content_type, body, &[]).await;
    let json = serde_json::from_slice(&bytes).unwrap_or_else(|e| {
        panic!(
            "expected JSON on {method} {uri} ({status}), got {}: {e}",
            String::from_utf8_lossy(&bytes)
        )
    });
    (status, json)
}

fn write_cbz(path: &std::path::Path, entries: &[(&str, &[u8])]) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("mkdir cbz parent");
    }
    let file = std::fs::File::create(path).expect("creates cbz");
    let mut zip = zip::ZipWriter::new(file);
    for (name, data) in entries {
        zip.start_file(*name, zip::write::SimpleFileOptions::default())
            .expect("starts cbz entry");
        zip.write_all(data).expect("writes cbz entry");
    }
    zip.finish().expect("finishes cbz");
}

fn scanned_real_series_two_editions(fixture: &Fixture) -> (Router, Arc<ServeState>, i64, String) {
    let tree = fixture.path().join("tree");
    let red_tall = solid_image([220, 40, 40], 900, 1200, image::ImageFormat::Png);
    let red_alt = solid_image([200, 50, 50], 900, 1200, image::ImageFormat::Png);
    write_cbz(
        &tree.join("Manga/Manga - v01 [RAW].cbz"),
        &[("001.png", &red_tall)],
    );
    write_cbz(
        &tree.join("Manga/Manga - v01 [EN].cbz"),
        &[("001.png", &red_alt)],
    );
    let db_dir = fixture.path().join("db");
    std::fs::create_dir_all(&db_dir).expect("creates db dir");
    let library = taiyaku_library::Library::open(&db_dir.join("library.db")).expect("opens db");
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
        .expect("adds [EN] edition rule");
        let root = taiyaku_library::scan::add_root(&conn, &tree).expect("adds root");
        taiyaku_library::scan::scan_root(&conn, &root).expect("scans tree");
        taiyaku_library::derive::derive(&conn).expect("derives library");
    }
    let library = Arc::new(library);
    let works = crate::Works::library(&library).expect("projects works");
    let (router, state) = test_support::router_over(library, works, fixture);
    let (series_id, slug): (i64, String) = state
        .library
        .conn()
        .query_row("SELECT series_id, slug FROM work LIMIT 1", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("finds scanned series and slug");
    (router, state, series_id, slug)
}

#[cfg(feature = "avif-dav1d")]
fn encode_test_avif(rgb: [u8; 3], width: u32, height: u32) -> Vec<u8> {
    use image::ImageEncoder as _;
    let page = image::RgbImage::from_pixel(width, height, image::Rgb(rgb));
    let mut out = Vec::new();
    image::codecs::avif::AvifEncoder::new_with_speed_quality(&mut out, 10, 80)
        .write_image(page.as_raw(), width, height, image::ExtendedColorType::Rgb8)
        .expect("encodes AVIF");
    out
}

#[tokio::test]
async fn series_uses_later_custom_art_when_the_first_volume_has_no_pages() {
    let fixture = Fixture::new("custom-covers-pageless");
    let (router, state, series_id, first) = scanned_real_series_two_editions(&fixture);
    let tree = fixture.path().join("tree");
    let art = solid_image([40, 200, 40], 320, 480, image::ImageFormat::Png);
    write_cbz(
        &tree.join("Manga/Manga - v02 [RAW].cbz"),
        &[("001.png", &art)],
    );
    let later: String = {
        let conn = state.library.conn();
        let roots = taiyaku_library::scan::roots(&conn).expect("finds root");
        taiyaku_library::scan::scan_root(&conn, &roots[0]).expect("scans second volume");
        taiyaku_library::derive::derive(&conn).expect("derives second volume");
        conn.execute(
            "UPDATE member SET pages = 0 WHERE edition_id IN
                (SELECT e.id FROM edition e JOIN work w ON w.id = e.work_id WHERE w.slug = ?1)",
            [&first],
        )
        .unwrap();
        conn.query_row(
            "SELECT slug FROM work WHERE series_id = ?1 AND slug != ?2",
            rusqlite::params![series_id, first],
            |row| row.get(0),
        )
        .expect("finds second volume")
    };
    let work_cover = format!("/api/library/works/{later}/cover");
    let (status, uploaded) = send_json(&router, "PUT", &work_cover, Some("image/png"), art).await;
    assert_eq!(status, StatusCode::OK, "{uploaded}");

    let series_cover = format!("/api/library/series/{series_id}/cover");
    let (status, grid) = send_json(&router, "GET", "/api/library/series", None, vec![]).await;
    assert_eq!(status, StatusCode::OK);
    let listed = grid["series"][0]["cover"].as_str();
    let (status, headers, _) = send(&router, "GET", &series_cover, None, vec![], &[]).await;
    assert_eq!(
        (listed, status),
        (uploaded["cover"].as_str(), StatusCode::TEMPORARY_REDIRECT)
    );
    let location = header_str(&headers, header::LOCATION);
    assert_eq!(location, work_cover);
    let (status, _, body) = send(&router, "GET", location, None, vec![], &[]).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(colour_of(&body), "green");

    state
        .library
        .conn()
        .execute(
            "UPDATE series SET cover_work_id = (SELECT id FROM work WHERE slug = ?1) WHERE id = ?2",
            rusqlite::params![first, series_id],
        )
        .unwrap();
    let (_, grid) = send_json(&router, "GET", "/api/library/series", None, vec![]).await;
    let (status, _, _) = send(&router, "GET", &series_cover, None, vec![], &[]).await;
    assert!(grid["series"][0]["cover"].is_null());
    assert_eq!(status, StatusCode::NOT_FOUND);
}

#[test]
fn series_cover_resolution_reads_one_statement_for_the_legacy_redirect() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};
    use taiyaku_library::account::Access;

    use super::{CoverLocation, CoverTargetKind, resolve_cover_location};

    let fixture = Fixture::new("series-cover-resolution-statements");
    let (_, state, id, slug) = scanned_real_series_two_editions(&fixture);
    let target = CoverTargetKind::Series(id);
    let mut conn = state.library.conn();
    let root = taiyaku_library::scan::roots(&conn).expect("finds root")[0].id;
    let access = Access::roots(vec![root]);
    let (statements, traced) = std::sync::mpsc::channel();
    let resolve =
        |conn: &rusqlite::Connection, access| resolve_cover_location(conn, access, &target, &[]);

    conn.trace_v2(
        TraceEventCodes::SQLITE_TRACE_STMT,
        Some(move |event: TraceEvent<'_>| {
            if let TraceEvent::Stmt(_, _) = event {
                statements.send(()).expect("records a SQL statement");
            }
        }),
    )
    .expect("installs trace");
    let fallback = resolve(&conn, &access).expect("resolves cover");
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears trace");
    assert!(matches!(fallback, Some(CoverLocation::Redirect(location))
        if location == format!("/api/works/{slug}/en/pages/0/thumb")));
    assert_eq!(
        traced.try_iter().count(),
        1,
        "legacy redirect SQL statements"
    );

    let digest = "a".repeat(64);
    taiyaku_library::custom_cover::set_series_cover(&conn, id, Some(&digest))
        .expect("sets series override");
    assert!(
        matches!(resolve(&conn, &access).expect("resolves override"),
        Some(CoverLocation::Custom(found)) if found == digest)
    );
    assert!(
        resolve(&conn, &Access::roots(vec![root + 1]))
            .expect("resolves under a different grant")
            .is_none()
    );
}

#[tokio::test]
async fn series_work_and_edition_upload_fetch_resize_cache_replace_and_delete() {
    let fixture = Fixture::new("custom-covers-crud");
    let (router, state, series_id, slug) = scanned_real_series_two_editions(&fixture);
    let covers_dir = custom_covers_root(&state);

    let green_tall = solid_image([40, 200, 40], 900, 1200, image::ImageFormat::Png);
    let blue_tall = solid_image([40, 40, 220], 900, 1200, image::ImageFormat::WebP);

    // 1. Work upload -> 200 JSON { cover, custom_cover: true } and disk file present.
    let (status, put_work) = send_json(
        &router,
        "PUT",
        &format!("/api/library/works/{slug}/cover"),
        Some("image/png"),
        green_tall.clone(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{put_work}");
    assert_eq!(put_work["custom_cover"], true);
    let work_url = put_work["cover"]
        .as_str()
        .expect("work cover URL")
        .to_string();
    assert!(
        work_url.starts_with(&format!("/api/library/works/{slug}/cover?v=")),
        "{work_url}"
    );
    let work_sha = taiyaku_library::custom_cover::write_bytes(&covers_dir, &green_tall).unwrap();
    assert!(covers_dir.join(&work_sha).is_file());

    // Default ?w= is 512; missing ?v= -> PAGE_CACHE_CONTROL; matching ETag -> 304 PAGE_CACHE_CONTROL.
    let (status, headers, body) = send(
        &router,
        "GET",
        &format!("/api/library/works/{slug}/cover"),
        None,
        Vec::new(),
        &[],
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(header_str(&headers, header::CONTENT_TYPE), "image/jpeg");
    assert_eq!(
        header_str(&headers, header::CACHE_CONTROL),
        crate::routes::PAGE_CACHE_CONTROL
    );
    assert_eq!(long_edge_of(&body), 512);
    assert_eq!(colour_of(&body), "green");
    let default_tag = header_str(&headers, header::ETAG).to_string();

    let (again, headers_304, body_304) = send(
        &router,
        "GET",
        &format!("/api/library/works/{slug}/cover"),
        None,
        Vec::new(),
        &[("if-none-match", &default_tag)],
    )
    .await;
    assert_eq!(again, StatusCode::NOT_MODIFIED);
    assert!(body_304.is_empty());
    assert_eq!(
        header_str(&headers_304, header::CACHE_CONTROL),
        crate::routes::PAGE_CACHE_CONTROL
    );

    // Sized ?w=256, 512, 768 with matching ?v= -> COVER_CACHE_CONTROL on both 200 and 304.
    let mut seen_tags = std::collections::HashSet::new();
    for edge in crate::cover::COVER_LONG_EDGES {
        let sized_url = format!("{work_url}&w={edge}");
        let (status, headers, body) = send(&router, "GET", &sized_url, None, Vec::new(), &[]).await;
        assert_eq!(status, StatusCode::OK, "{sized_url}");
        assert_eq!(long_edge_of(&body), edge, "{sized_url}");
        assert_eq!(
            header_str(&headers, header::CACHE_CONTROL),
            crate::routes::COVER_CACHE_CONTROL,
            "{sized_url}"
        );
        let tag = header_str(&headers, header::ETAG).to_string();
        assert!(
            seen_tags.insert(tag.clone()),
            "distinct tag per size {edge}"
        );

        let (again, headers_304, empty) = send(
            &router,
            "GET",
            &sized_url,
            None,
            Vec::new(),
            &[("if-none-match", &tag)],
        )
        .await;
        assert_eq!(again, StatusCode::NOT_MODIFIED, "{sized_url}");
        assert!(empty.is_empty());
        assert_eq!(
            header_str(&headers_304, header::CACHE_CONTROL),
            crate::routes::COVER_CACHE_CONTROL,
            "{sized_url} 304"
        );
    }

    // Wrong ?v= or unrecognized ?w= falls back to 512 and PAGE_CACHE_CONTROL.
    for uri in [
        format!("/api/library/works/{slug}/cover?v=wrong&w=512"),
        format!("{work_url}&w=999"),
    ] {
        let (status, headers, body) = send(&router, "GET", &uri, None, Vec::new(), &[]).await;
        assert_eq!(status, StatusCode::OK, "{uri}");
        assert_eq!(long_edge_of(&body), 512, "{uri}");
        assert_eq!(
            header_str(&headers, header::CACHE_CONTROL),
            crate::routes::PAGE_CACHE_CONTROL,
            "{uri}"
        );
    }

    // 2. Replace work cover -> old file GC'd immediately, new cover served.
    let (status, put_work_2) = send_json(
        &router,
        "PUT",
        &format!("/api/library/works/{slug}/cover"),
        Some("image/webp"),
        blue_tall.clone(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{put_work_2}");
    let work_url_2 = put_work_2["cover"].as_str().unwrap().to_string();
    assert_ne!(work_url_2, work_url);
    assert!(
        !covers_dir.join(&work_sha).exists(),
        "replaced digest must be GC'd"
    );

    // 3. Edition upload overrides work cover; DELETE reverts to work's custom cover URL.
    let (status, put_edition) = send_json(
        &router,
        "PUT",
        &format!("/api/library/works/{slug}/en/cover"),
        Some("image/png"),
        green_tall.clone(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{put_edition}");
    assert_eq!(put_edition["custom_cover"], true);
    let (_, _, ed_body) = send(
        &router,
        "GET",
        &format!("/api/library/works/{slug}/en/cover"),
        None,
        Vec::new(),
        &[],
    )
    .await;
    assert_eq!(colour_of(&ed_body), "green");

    let (status, del_edition) = send_json(
        &router,
        "DELETE",
        &format!("/api/library/works/{slug}/en/cover"),
        None,
        Vec::new(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{del_edition}");
    assert_eq!(del_edition["custom_cover"], false);
    assert_eq!(del_edition["cover"], work_url_2);
    assert!(!covers_dir.join(&work_sha).exists());

    // Edition GET inherits work custom cover (blue).
    let (status, _, ed_inherited) = send(
        &router,
        "GET",
        &format!("/api/library/works/{slug}/en/cover"),
        None,
        Vec::new(),
        &[],
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(colour_of(&ed_inherited), "blue");

    // 4. Shared digest between work and series: clearing series keeps shared file until work clears.
    let (status, put_series_shared) = send_json(
        &router,
        "PUT",
        &format!("/api/library/series/{series_id}/cover"),
        Some("image/webp"),
        blue_tall.clone(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{put_series_shared}");
    let shared_sha = taiyaku_library::custom_cover::write_bytes(&covers_dir, &blue_tall).unwrap();
    let (status, _) = send_json(
        &router,
        "DELETE",
        &format!("/api/library/series/{series_id}/cover"),
        None,
        Vec::new(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        covers_dir.join(&shared_sha).is_file(),
        "shared digest must remain while work still references it"
    );

    // Delete work cover -> shared file now GC'd, fallback is built-in thumb; DELETE is idempotent.
    let (status, del_work) = send_json(
        &router,
        "DELETE",
        &format!("/api/library/works/{slug}/cover"),
        None,
        Vec::new(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{del_work}");
    assert_eq!(del_work["custom_cover"], false);
    assert!(
        del_work["cover"]
            .as_str()
            .is_some_and(|u| u.starts_with(&format!("/api/works/{slug}/"))
                && u.contains("/pages/0/thumb?v=")),
        "{del_work}"
    );
    assert!(!covers_dir.join(&shared_sha).exists());
    let (status, del_work_again) = send_json(
        &router,
        "DELETE",
        &format!("/api/library/works/{slug}/cover"),
        None,
        Vec::new(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(del_work_again, del_work);

    // 5. Series custom cover with EXIF orientation 6: served directly (not 307) and orientation applied.
    let untagged = marked_jpeg(800, 1200);
    assert_eq!(
        marks_of(&untagged),
        [Mark::Red, Mark::Green, Mark::Blue, Mark::White]
    );
    let turned = with_exif_orientation(&untagged, 6);
    let (status, put_series) = send_json(
        &router,
        "PUT",
        &format!("/api/library/series/{series_id}/cover"),
        Some("image/jpeg"),
        turned,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{put_series}");
    assert_eq!(put_series["custom_cover"], true);
    let series_url = put_series["cover"].as_str().unwrap().to_string();
    assert!(
        series_url.starts_with(&format!("/api/library/series/{series_id}/cover?v=")),
        "{series_url}"
    );

    let (status, headers, series_bytes) = send(
        &router,
        "GET",
        &format!("{series_url}&w=512"),
        None,
        Vec::new(),
        &[],
    )
    .await;
    assert_eq!(
        status,
        StatusCode::OK,
        "series custom cover serves directly"
    );
    assert_eq!(
        header_str(&headers, header::CACHE_CONTROL),
        crate::routes::COVER_CACHE_CONTROL
    );
    assert_eq!(long_edge_of(&series_bytes), 512);
    assert_eq!(
        marks_of(&series_bytes),
        drawn_marks(6),
        "EXIF orientation 6 must be applied on series custom cover"
    );

    let (status, del_series) = send_json(
        &router,
        "DELETE",
        &format!("/api/library/series/{series_id}/cover"),
        None,
        Vec::new(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{del_series}");
    assert_eq!(del_series["custom_cover"], false);
    assert!(
        del_series["cover"]
            .as_str()
            .is_some_and(|u| u.contains("/pages/0/thumb?v=")),
        "{del_series}"
    );
    let (status, _, _) = send(
        &router,
        "GET",
        &format!("/api/library/series/{series_id}/cover"),
        None,
        Vec::new(),
        &[],
    )
    .await;
    assert_eq!(status, StatusCode::TEMPORARY_REDIRECT);
}

#[tokio::test]
async fn auth_grants_missing_targets_and_memory_library() {
    let fixture = Fixture::new("custom-covers-auth-grants");
    let (admin_router, state, series_id, slug) = scanned_real_series_two_editions(&fixture);
    let png = solid_image([40, 200, 40], 100, 120, image::ImageFormat::Png);

    // Put real custom covers on all three targets first using admin browser session.
    let mut series_cover_url = String::new();
    let mut work_cover_url = String::new();
    let mut edition_cover_url = String::new();
    for (uri, dst) in [
        (
            format!("/api/library/series/{series_id}/cover"),
            &mut series_cover_url,
        ),
        (
            format!("/api/library/works/{slug}/cover"),
            &mut work_cover_url,
        ),
        (
            format!("/api/library/works/{slug}/raw/cover"),
            &mut edition_cover_url,
        ),
    ] {
        let (status, json) =
            send_json(&admin_router, "PUT", &uri, Some("image/png"), png.clone()).await;
        assert_eq!(status, StatusCode::OK, "{uri}");
        *dst = json["cover"].as_str().unwrap().to_string();
    }

    // Admin API key must receive 403 on PUT & DELETE across all three routes.
    let key_router = test_support::key_authenticating(crate::build_router(Arc::clone(&state)));
    for uri in [
        format!("/api/library/series/{series_id}/cover"),
        format!("/api/library/works/{slug}/cover"),
        format!("/api/library/works/{slug}/raw/cover"),
    ] {
        for method in ["PUT", "DELETE"] {
            let body = if method == "PUT" {
                png.clone()
            } else {
                Vec::new()
            };
            let (status, _, _) = send(&key_router, method, &uri, None, body, &[]).await;
            assert_eq!(
                status,
                StatusCode::FORBIDDEN,
                "API key {method} {uri} must be 403"
            );
        }
    }

    // Create a second non-admin user restricted to an empty second library (cannot see this work/series).
    let uid = {
        let conn = state.library.conn();
        let uid = taiyaku_library::account::add(&conn, "reader", "secret-pass", "user")
            .expect("creates non-admin user");
        conn.execute("UPDATE user SET every_library = 0 WHERE id = ?1", [uid])
            .expect("restricts grant");
        conn.execute("INSERT INTO library (id, name) VALUES (99, 'Empty')", [])
            .expect("creates empty library");
        conn.execute(
            "INSERT INTO user_library (user_id, library_id) VALUES (?1, 99)",
            [uid],
        )
        .expect("grants empty library");
        uid
    };
    let user_router = test_support::authenticating_as(
        crate::build_router(Arc::clone(&state)),
        &state.library,
        uid,
    );

    // Non-admin receives 403 on PUT & DELETE (even when hidden!).
    for uri in [
        format!("/api/library/series/{series_id}/cover"),
        format!("/api/library/works/{slug}/cover"),
        format!("/api/library/works/{slug}/raw/cover"),
    ] {
        for method in ["PUT", "DELETE"] {
            let body = if method == "PUT" {
                png.clone()
            } else {
                Vec::new()
            };
            let (status, _, _) = send(&user_router, method, &uri, None, body, &[]).await;
            assert_eq!(
                status,
                StatusCode::FORBIDDEN,
                "non-admin {method} {uri} must be 403"
            );
        }
    }

    // Restricted-grant user probing hidden cover URLs WITH valid ?v= gets 404 (never 403 or 200).
    for url in [&series_cover_url, &work_cover_url, &edition_cover_url] {
        let (status, _, _) = send(&user_router, "GET", url, None, Vec::new(), &[]).await;
        assert_eq!(
            status,
            StatusCode::NOT_FOUND,
            "hidden GET {url} must be 404"
        );
    }

    // Missing targets answer 404 across GET/PUT/DELETE.
    for uri in [
        "/api/library/series/99999/cover".to_string(),
        "/api/library/works/no-such-slug/cover".to_string(),
        format!("/api/library/works/{slug}/no-such-edition/cover"),
    ] {
        let (get_s, _, _) = send(&admin_router, "GET", &uri, None, Vec::new(), &[]).await;
        let (put_s, _, _) = send(
            &admin_router,
            "PUT",
            &uri,
            Some("image/png"),
            png.clone(),
            &[],
        )
        .await;
        let (del_s, _, _) = send(&admin_router, "DELETE", &uri, None, Vec::new(), &[]).await;
        assert_eq!(get_s, StatusCode::NOT_FOUND, "GET {uri}");
        assert_eq!(put_s, StatusCode::NOT_FOUND, "PUT {uri}");
        assert_eq!(del_s, StatusCode::NOT_FOUND, "DELETE {uri}");
    }

    // `:memory:` library without `custom_covers_dir` -> 409 Conflict on PUT and DELETE.
    let mem_fixture = Fixture::new("custom-covers-memory");
    let mem_state = Arc::new(test_support::state(&mem_fixture));
    let mem_slug = mem_state.works.snapshot()[0].id.clone();
    let mem_router = test_support::authenticating(
        crate::build_router(Arc::clone(&mem_state)),
        &mem_state.library,
    );
    for method in ["PUT", "DELETE"] {
        let body = if method == "PUT" {
            png.clone()
        } else {
            Vec::new()
        };
        let (status, json) = send_json(
            &mem_router,
            method,
            &format!("/api/library/works/{mem_slug}/cover"),
            None,
            body,
        )
        .await;
        assert_eq!(status, StatusCode::CONFLICT, "{method} on :memory: {json}");
        assert!(json["error"].as_str().is_some(), "{json}");
    }

    // `:memory:` library WITH explicit `custom_covers_dir` override succeeds cleanly.
    let mut overridden = test_support::state(&mem_fixture);
    let override_dir = mem_fixture.path().join("custom-covers-override");
    overridden.custom_covers_dir = Some(override_dir.clone());
    {
        let conn = overridden.library.conn();
        let doc = taiyaku_core::Sidecar::from_json(
            r#"{
              "taiyaku": 1,
              "work": { "title": "MemWork", "reading": "rtl" },
              "editions": { "raw": { "label": "Raw", "members": [], "spreads": [] } },
              "hub": "raw",
              "alignments": []
            }"#,
        )
        .unwrap();
        taiyaku_library::import::scanned(&conn, &doc, None).unwrap();
    }
    let override_state = Arc::new(overridden);
    let override_router = test_support::authenticating(
        crate::build_router(Arc::clone(&override_state)),
        &override_state.library,
    );
    let (status, put_override) = send_json(
        &override_router,
        "PUT",
        "/api/library/works/memwork/cover",
        Some("image/png"),
        png,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "overridden :memory: {put_override}");
    let (get_status, _, _) = send(
        &override_router,
        "GET",
        put_override["cover"].as_str().unwrap(),
        None,
        Vec::new(),
        &[],
    )
    .await;
    assert_eq!(get_status, StatusCode::OK);
    assert!(override_dir.exists());
}

#[tokio::test]
async fn upload_authorizes_before_polling_the_body_on_every_target() {
    use std::pin::Pin;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::task::{Context, Poll};

    struct ObservedBody {
        polled: Arc<AtomicBool>,
        data: Option<axum::body::Bytes>,
    }

    impl futures_core::Stream for ObservedBody {
        type Item = Result<axum::body::Bytes, std::io::Error>;

        fn poll_next(mut self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Option<Self::Item>> {
            self.polled.store(true, Ordering::Relaxed);
            Poll::Ready(self.data.take().map(Ok))
        }
    }

    let fixture = Fixture::new("custom-covers-upload-body");
    let (admin, state, series_id, slug) = scanned_real_series_two_editions(&fixture);
    let uid = taiyaku_library::account::add(&state.library.conn(), "reader", "secret-pass", "user")
        .unwrap();
    let reader = test_support::authenticating_as(
        crate::build_router(Arc::clone(&state)),
        &state.library,
        uid,
    );
    let device = test_support::key_authenticating(crate::build_router(Arc::clone(&state)));
    let limit = 16 * 1024 * 1024;
    let oversized = axum::body::Bytes::from(vec![0; limit + 1]);
    let at_limit = oversized.slice(..limit);

    for uri in [
        format!("/api/library/series/{series_id}/cover"),
        format!("/api/library/works/{slug}/cover"),
        format!("/api/library/works/{slug}/raw/cover"),
    ] {
        for (caller, router, data, expected, reads_body) in [
            ("reader", &reader, &oversized, StatusCode::FORBIDDEN, false),
            ("device", &device, &oversized, StatusCode::FORBIDDEN, false),
            (
                "admin over limit",
                &admin,
                &oversized,
                StatusCode::PAYLOAD_TOO_LARGE,
                true,
            ),
            (
                "admin at limit",
                &admin,
                &at_limit,
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                true,
            ),
        ] {
            let polled = Arc::new(AtomicBool::new(false));
            let body = Body::from_stream(ObservedBody {
                polled: Arc::clone(&polled),
                data: Some(data.clone()),
            });
            let response = router
                .clone()
                .oneshot(Request::put(&uri).body(body).unwrap())
                .await
                .unwrap();
            assert_eq!(polled.load(Ordering::Relaxed), reads_body, "{caller} {uri}");
            assert_eq!(response.status(), expected, "{caller} {uri}");
        }
    }
}

#[tokio::test]
async fn library_and_opds_custom_versions_match_the_default_cached_jpeg() {
    let fixture = Fixture::new("custom-covers-render-version");
    let (router, state, _, slug) = scanned_real_series_two_editions(&fixture);
    let opds = test_support::key_authenticating(crate::build_router(Arc::clone(&state)));
    let (status, uploaded) = send_json(
        &router,
        "PUT",
        &format!("/api/library/works/{slug}/cover"),
        Some("image/png"),
        solid_image([40, 200, 40], 800, 900, image::ImageFormat::Png),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    let (status, details) = send_json(
        &router,
        "GET",
        &format!("/api/library/works/{slug}"),
        None,
        vec![],
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let library_url = details["editions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|edition| edition["key"] == "raw")
        .unwrap()["cover"]
        .as_str()
        .unwrap();
    assert_eq!(uploaded["cover"], library_url);
    let (status, _, feed) = send(
        &opds,
        "GET",
        &format!("/opds/v1.2/works/{slug}"),
        None,
        vec![],
        &[],
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let feed = String::from_utf8(feed).unwrap();
    let opds_path = format!("/opds/v1.2/works/{slug}/raw/cover");
    let opds_version = feed
        .split_once(&format!("href=\"{opds_path}?v="))
        .expect("versioned OPDS thumbnail link")
        .1
        .split_once('"')
        .unwrap()
        .0;
    let opds_url = format!("{opds_path}?v={opds_version}");
    let digest: String = state
        .library
        .read()
        .query_row(
            "SELECT custom_cover_sha256 FROM work WHERE slug = ?1",
            [&slug],
            |row| row.get(0),
        )
        .unwrap();

    for (client, url, supports_widths) in [
        (&router, library_url, true),
        (&opds, opds_url.as_str(), false),
    ] {
        for edge in [None, Some(256), Some(512), Some(768)] {
            let request = edge.map_or_else(|| url.to_string(), |edge| format!("{url}&w={edge}"));
            let (status, headers, jpeg) = send(client, "GET", &request, None, vec![], &[]).await;
            assert_eq!(status, StatusCode::OK, "{request}");
            assert_eq!(header_str(&headers, header::CONTENT_TYPE), "image/jpeg");
            assert_eq!(
                header_str(&headers, header::CACHE_CONTROL),
                crate::routes::COVER_CACHE_CONTROL
            );
            let rendered_edge = edge
                .filter(|_| supports_widths)
                .unwrap_or(crate::cover::LONG_EDGE);
            assert_eq!(long_edge_of(&jpeg), rendered_edge, "{request}");
            let path = crate::cover::cache_path_at(&state.cache_dir, &digest, rendered_edge, None);
            assert_eq!(std::fs::read(&path).unwrap(), jpeg);
            let stem = path.file_stem().unwrap().to_str().unwrap();
            assert_eq!(header_str(&headers, header::ETAG), format!("\"{stem}\""));
            if edge.is_none() {
                assert_eq!(url.split_once("?v=").unwrap().1, stem, "{url}");
            }
        }
        let path = url.split_once('?').unwrap().0;
        let page_version = crate::cover::cover_version(&digest, 0, None);
        let stale = format!("{path}?v={page_version}");
        let (status, headers, _) = send(client, "GET", &stale, None, vec![], &[]).await;
        assert_eq!(status, StatusCode::OK, "{stale}");
        assert_eq!(
            header_str(&headers, header::CACHE_CONTROL),
            crate::routes::PAGE_CACHE_CONTROL
        );
    }
}

#[tokio::test(flavor = "current_thread")]
async fn no_custom_cover_route_stalls_the_runtime() {
    use axum::body::Bytes;
    use axum::extract::{Extension, Path as AxPath, Query, State};

    let fixture = Fixture::new("custom-covers-no-stall");
    let (_router, state, series_id, slug) = scanned_real_series_two_editions(&fixture);
    let png = Bytes::from(solid_image(
        [40, 200, 40],
        100,
        120,
        image::ImageFormat::Png,
    ));
    let admin = || {
        Extension(crate::auth::Principal {
            user_id: 1,
            role: crate::auth::Role::Admin,
            can_download: true,
            can_stream: true,
            can_stamp: false,
            access: taiyaku_library::account::Access::Every,
            visitor: false,
        })
    };
    let library = Arc::clone(&state.library);
    let browser = test_support::from_a_browser;
    let upload = || {
        let mut request = Request::new(Body::from(png.clone()));
        *request.extensions_mut() = browser();
        request
    };

    for (name, call) in [
        (
            "put_work_cover",
            Box::pin(super::put_work_cover(
                State(Arc::clone(&state)),
                admin(),
                AxPath(slug.clone()),
                upload(),
            )) as std::pin::Pin<Box<dyn std::future::Future<Output = _> + Send>>,
        ),
        (
            "get_work_cover",
            Box::pin(super::get_work_cover(
                State(Arc::clone(&state)),
                admin(),
                AxPath(slug.clone()),
                Query(Vec::new()),
                HeaderMap::new(),
            )),
        ),
        (
            "put_edition_cover",
            Box::pin(super::put_edition_cover(
                State(Arc::clone(&state)),
                admin(),
                AxPath((slug.clone(), "raw".to_string())),
                upload(),
            )),
        ),
        (
            "get_edition_cover",
            Box::pin(super::get_edition_cover(
                State(Arc::clone(&state)),
                admin(),
                AxPath((slug.clone(), "raw".to_string())),
                Query(Vec::new()),
                HeaderMap::new(),
            )),
        ),
        (
            "put_series_cover",
            Box::pin(super::put_series_cover(
                State(Arc::clone(&state)),
                admin(),
                AxPath(series_id),
                upload(),
            )),
        ),
        (
            "get_series_cover",
            Box::pin(super::get_series_cover(
                State(Arc::clone(&state)),
                admin(),
                AxPath(series_id),
                Query(Vec::new()),
                HeaderMap::new(),
            )),
        ),
        (
            "delete_edition_cover",
            Box::pin(super::delete_edition_cover(
                State(Arc::clone(&state)),
                admin(),
                browser(),
                AxPath((slug.clone(), "raw".to_string())),
            )),
        ),
        (
            "delete_work_cover",
            Box::pin(super::delete_work_cover(
                State(Arc::clone(&state)),
                admin(),
                browser(),
                AxPath(slug.clone()),
            )),
        ),
        (
            "delete_series_cover",
            Box::pin(super::delete_series_cover(
                State(Arc::clone(&state)),
                admin(),
                browser(),
                AxPath(series_id),
            )),
        ),
    ] {
        let (stalled, resp) = test_support::the_runtime_stalls_on(&library, call).await;
        assert!(!stalled, "{name} stalled the async runtime");
        assert_eq!(resp.status(), StatusCode::OK, "{name}");
    }
}

async fn replace_original_while_cover_get_is_queued(opds: bool) {
    use std::time::Duration;
    use taiyaku_library::custom_cover;
    use tokio::time::{sleep, timeout};

    let fixture = Fixture::new("custom-cover-replace-queued");
    let (router, state, _, slug) = scanned_real_series_two_editions(&fixture);
    let work_uri = format!("/api/library/works/{slug}/cover");
    let (status, json) = send_json(
        &router,
        "PUT",
        &work_uri,
        Some("image/png"),
        solid_image([220, 40, 40], 64, 80, image::ImageFormat::Png),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let url = json["cover"].as_str().unwrap();
    let version = url.split_once("?v=").unwrap().1;
    let get_uri = if opds {
        format!("/opds/v1.2/works/{slug}/raw/cover?v={version}")
    } else {
        url.to_string()
    };

    let bound = Duration::from_secs(5);
    let held = test_support::HeldPermits::every();
    let limiter = &crate::cover::GENERATION_LIMIT;
    let before = limiter.waiting();
    let get = send(&router, "GET", &get_uri, None, Vec::new(), &[]);
    tokio::pin!(get);
    timeout(bound, async {
        tokio::select! {
            (status, _, _) = &mut get => panic!("cold cover completed without a permit: {status}"),
            () = async {
                while limiter.waiting() <= before {
                    sleep(Duration::from_millis(5)).await;
                }
            } => {}
        }
    })
    .await
    .expect("GET queued after resolving the old cover");

    let db_path = state.library.path().unwrap().to_path_buf();
    let dir = custom_covers_root(&state);
    // The independent writer publishes already validated pixels, so it never
    // waits for the permits this test is holding.
    let digest = tokio::task::spawn_blocking(move || {
        let mut conn = rusqlite::Connection::open(db_path).unwrap();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .unwrap();
        let blue = solid_image([40, 40, 220], 64, 80, image::ImageFormat::Png);
        let digest = custom_cover::write_bytes(&dir, &blue).unwrap();
        let old = custom_cover::set_work_cover(&tx, &slug, Some(&digest))
            .unwrap()
            .flatten()
            .unwrap();
        tx.commit().unwrap();
        assert!(custom_cover::gc_if_unreferenced(&conn, &dir, &old).unwrap());
        digest
    })
    .await
    .unwrap();

    // A waiter behind this GET claims the slot if the GET releases it before
    // retrying. Leave that waiter queued until the response is complete.
    let competing = limiter.acquire(crate::limit::Priority::Background);
    held.let_one_go();
    let answer = timeout(bound, &mut get).await;
    drop(competing);
    let (status, headers, body) = answer.expect("GET must reuse its generation permit");
    assert_eq!(status, StatusCode::OK);
    assert_eq!(colour_of(&body), "blue");
    assert_eq!(
        header_str(&headers, header::CACHE_CONTROL),
        crate::routes::PAGE_CACHE_CONTROL
    );
    assert_eq!(
        header_str(&headers, header::ETAG),
        crate::cover::custom_cover_etag(&digest, crate::cover::LONG_EDGE)
    );
}

#[tokio::test]
async fn library_cover_get_retries_after_replacement() {
    replace_original_while_cover_get_is_queued(false).await;
}

#[tokio::test]
async fn opds_cover_get_retries_after_replacement() {
    replace_original_while_cover_get_is_queued(true).await;
}

#[tokio::test]
async fn upload_waits_for_a_generation_permit() {
    use std::time::Duration;
    use tokio::time::{sleep, timeout};

    let fixture = Fixture::new("custom-covers-upload-permit");
    let (router, _state, _series_id, slug) = scanned_real_series_two_editions(&fixture);
    let uri = format!("/api/library/works/{slug}/cover");
    let corrupt_jpeg = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00".to_vec();
    let png = solid_image([40, 200, 40], 100, 120, image::ImageFormat::Png);
    let bound = Duration::from_secs(5);
    let held = test_support::HeldPermits::every();
    // The queue is process-wide; nextest isolates this upload from other tests.
    let limiter = &crate::cover::GENERATION_LIMIT;
    let before = limiter.waiting();
    let corrupt = send(
        &router,
        "PUT",
        &uri,
        Some("image/jpeg"),
        corrupt_jpeg.clone(),
        &[],
    );
    tokio::pin!(corrupt);
    let queued = timeout(bound, async {
        tokio::select! {
            biased;
            (status, _, _) = &mut corrupt => Err(status),
            () = async {
                while limiter.waiting() <= before {
                    sleep(Duration::from_millis(5)).await;
                }
            } => Ok(()),
        }
    })
    .await;
    if !matches!(queued, Ok(Ok(()))) {
        drop(held);
        panic!("upload did not queue while every permit was held: {queued:?}");
    }

    let missing = timeout(
        bound,
        send(
            &router,
            "PUT",
            "/api/library/works/no-such-slug/cover",
            Some("image/jpeg"),
            corrupt_jpeg,
            &[],
        ),
    )
    .await;
    held.let_one_go();
    let rejected = timeout(bound, &mut corrupt).await;
    let reused = timeout(
        bound,
        send(&router, "PUT", &uri, Some("image/png"), png, &[]),
    )
    .await;
    drop(held);

    assert_eq!(
        missing.expect("missing target needs no permit").0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        rejected
            .expect("one permit lets the corrupt upload finish")
            .0,
        StatusCode::BAD_REQUEST
    );
    assert_eq!(
        reused
            .expect("the valid upload reuses the only free permit")
            .0,
        StatusCode::OK
    );
}

#[tokio::test]
async fn upload_validation_and_size_limit_enforcement() {
    let fixture = Fixture::new("custom-covers-validation");
    let (router, _state, series_id, slug) = scanned_real_series_two_editions(&fixture);
    let uri = format!("/api/library/works/{slug}/cover");

    // Empty body -> 400.
    let (status, json) = send_json(&router, "PUT", &uri, Some("image/png"), Vec::new()).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{json}");
    assert!(json["error"].as_str().is_some());

    // Spoofed Content-Type: image/jpeg carrying SVG or HTML -> 415.
    for payload in [
        b"<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".to_vec(),
        b"<!DOCTYPE html><html><body>hi</body></html>".to_vec(),
        b"%PDF-1.7\n1 0 obj\n<<>>\nendobj\n".to_vec(),
    ] {
        let (status, json) = send_json(&router, "PUT", &uri, Some("image/jpeg"), payload).await;
        assert_eq!(status, StatusCode::UNSUPPORTED_MEDIA_TYPE, "{json}");
        assert!(json["error"].as_str().is_some());
    }

    // Corrupt JPEG -> 400.
    let (status, json) = send_json(
        &router,
        "PUT",
        &uri,
        Some("image/jpeg"),
        b"\xff\xd8\xff\xe0\x00\x10JFIF\x00".to_vec(),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{json}");
    assert!(json["error"].as_str().is_some());

    // > 16 MiB -> 413 Payload Too Large.
    let too_big = vec![0xff_u8; crate::cover::MAX_CUSTOM_COVER_BYTES + 1];
    let (status, _, _) = send(&router, "PUT", &uri, Some("image/jpeg"), too_big, &[]).await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);

    // Valid PNG, WebP, GIF, JPEG, JXL -> 200 and GET returns resized JPEG.
    let formats = [
        (
            "png",
            solid_image([220, 40, 40], 100, 150, image::ImageFormat::Png),
        ),
        (
            "webp",
            solid_image([40, 220, 40], 100, 150, image::ImageFormat::WebP),
        ),
        (
            "gif",
            solid_image([40, 40, 220], 100, 150, image::ImageFormat::Gif),
        ),
        (
            "jpeg",
            solid_image([180, 180, 40], 100, 150, image::ImageFormat::Jpeg),
        ),
        ("jxl", jxl_fixture("lossless.jxl").to_vec()),
    ];
    for (name, bytes) in formats {
        let target = format!("/api/library/series/{series_id}/cover");
        let (status, json) = send_json(&router, "PUT", &target, None, bytes).await;
        assert_eq!(status, StatusCode::OK, "{name}: {json}");
        let (get_s, get_h, get_b) = send(&router, "GET", &target, None, Vec::new(), &[]).await;
        assert_eq!(get_s, StatusCode::OK, "{name} GET");
        assert_eq!(header_str(&get_h, header::CONTENT_TYPE), "image/jpeg");
        assert_eq!(
            image::guess_format(&get_b).expect("valid image"),
            image::ImageFormat::Jpeg,
            "{name} must serve JPEG"
        );
    }

    // AVIF: accepted under avif-dav1d, refused with 415 naming AVIF without it.
    #[cfg(feature = "avif-dav1d")]
    {
        let avif = encode_test_avif([40, 40, 220], 80, 100);
        let (status, json) = send_json(&router, "PUT", &uri, Some("image/avif"), avif).await;
        assert_eq!(status, StatusCode::OK, "AVIF under avif-dav1d: {json}");
        let (get_s, _, get_b) = send(&router, "GET", &uri, None, Vec::new(), &[]).await;
        assert_eq!(get_s, StatusCode::OK);
        assert_eq!(colour_of(&get_b), "blue");
    }

    #[cfg(not(feature = "avif-dav1d"))]
    {
        // Minimal valid ftyp+avif header box.
        let avif_stub = b"\x00\x00\x00\x1cftypavif\x00\x00\x00\x00avif\x00\x00\x00\x00".to_vec();
        let (status, json) = send_json(&router, "PUT", &uri, None, avif_stub).await;
        assert_eq!(status, StatusCode::UNSUPPORTED_MEDIA_TYPE, "{json}");
        assert!(
            json["error"]
                .as_str()
                .unwrap_or_default()
                .to_ascii_lowercase()
                .contains("avif"),
            "{json}"
        );
    }
}

#[tokio::test]
async fn reader_filmstrip_thumb_is_unaffected_by_custom_covers() {
    let fixture = Fixture::new("custom-covers-filmstrip-invariant");
    let (router, _state, _series_id, slug) = scanned_real_series_two_editions(&fixture);

    // Upload blue custom covers to both work and edition `raw`.
    let blue = solid_image([40, 40, 220], 900, 1200, image::ImageFormat::Png);
    let (s1, _) = send_json(
        &router,
        "PUT",
        &format!("/api/library/works/{slug}/cover"),
        Some("image/png"),
        blue.clone(),
    )
    .await;
    let (s2, _) = send_json(
        &router,
        "PUT",
        &format!("/api/library/works/{slug}/raw/cover"),
        Some("image/png"),
        blue,
    )
    .await;
    assert_eq!((s1, s2), (StatusCode::OK, StatusCode::OK));

    // Reader filmstrip `/pages/0/thumb` (160px) and sized `?w=512` MUST still return RED archive page 0!
    for uri in [
        format!("/api/works/{slug}/raw/pages/0/thumb"),
        format!("/api/works/{slug}/raw/pages/0/thumb?w=512"),
    ] {
        let (status, _, bytes) = send(&router, "GET", &uri, None, Vec::new(), &[]).await;
        assert_eq!(status, StatusCode::OK, "{uri}");
        assert_eq!(
            colour_of(&bytes),
            "red",
            "{uri} must keep serving archive page 0 for reader filmstrip"
        );
    }

    // While custom cover route serves BLUE.
    let (status, _, bytes) = send(
        &router,
        "GET",
        &format!("/api/library/works/{slug}/raw/cover"),
        None,
        Vec::new(),
        &[],
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(colour_of(&bytes), "blue");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_put_and_delete_of_identical_bytes_never_leaves_dangling_digest() {
    let fixture = Fixture::new("custom-covers-write-gc-race");
    let (router, state, series_id, slug) = scanned_real_series_two_editions(&fixture);
    let covers_dir = custom_covers_root(&state);
    let green = solid_image([40, 200, 40], 400, 500, image::ImageFormat::Png);

    // PUT on a missing target writes nothing to disk.
    let missing_uri = "/api/library/works/no-such-slug/cover";
    let (missing_status, _) = send_json(
        &router,
        "PUT",
        missing_uri,
        Some("image/png"),
        green.clone(),
    )
    .await;
    assert_eq!(missing_status, StatusCode::NOT_FOUND);
    assert!(
        !covers_dir.exists() || std::fs::read_dir(&covers_dir).unwrap().next().is_none(),
        "missing target must leave no cover files on disk"
    );

    let series_uri = format!("/api/library/series/{series_id}/cover");
    let work_uri = format!("/api/library/works/{slug}/cover");
    let raw_uri = format!("/api/library/works/{slug}/raw/cover");

    for round in 0..40 {
        let (seed_s, _) =
            send_json(&router, "PUT", &work_uri, Some("image/png"), green.clone()).await;
        assert_eq!(seed_s, StatusCode::OK, "round {round} seed");

        // Race PUT(series, green) and PUT(raw, green) against DELETE(work).
        let (put_series, put_raw, del_work) = tokio::join!(
            send_json(
                &router,
                "PUT",
                &series_uri,
                Some("image/png"),
                green.clone()
            ),
            send_json(&router, "PUT", &raw_uri, Some("image/png"), green.clone()),
            send_json(&router, "DELETE", &work_uri, None, Vec::new()),
        );
        assert_eq!(put_series.0, StatusCode::OK, "round {round} series PUT");
        assert_eq!(put_raw.0, StatusCode::OK, "round {round} raw PUT");
        assert_eq!(del_work.0, StatusCode::OK, "round {round} work DELETE");

        for (label, url) in [
            ("series", put_series.1["cover"].as_str().unwrap()),
            ("raw", put_raw.1["cover"].as_str().unwrap()),
        ] {
            let (get_s, _, body) = send(&router, "GET", url, None, Vec::new(), &[]).await;
            assert_eq!(
                get_s,
                StatusCode::OK,
                "round {round} {label} GET {url} returned dangling digest"
            );
            assert_eq!(colour_of(&body), "green");
        }

        let (clear_series, clear_raw) = tokio::join!(
            send_json(&router, "DELETE", &series_uri, None, Vec::new()),
            send_json(&router, "DELETE", &raw_uri, None, Vec::new()),
        );
        assert_eq!(clear_series.0, StatusCode::OK);
        assert_eq!(clear_raw.0, StatusCode::OK);
    }

    assert!(
        std::fs::read_dir(&covers_dir).unwrap().next().is_none(),
        "all unreferenced digests must be GC'd after clearing all targets"
    );
}

#[tokio::test]
async fn put_custom_cover_preserves_bytes_when_another_connection_clears_the_last_reference() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};
    use sha2::{Digest as _, Sha256};
    use taiyaku_library::{Library, custom_cover};

    let fixture = Fixture::new("custom-cover-clear-before-put-transaction");
    let (router, state, series_id, slug) = scanned_real_series_two_editions(&fixture);
    let dir = custom_covers_root(&state);
    let bytes = solid_image([40, 200, 40], 32, 32, image::ImageFormat::Png);
    let digest: String = Sha256::digest(&bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let (seed_status, _) = send_json(
        &router,
        "PUT",
        &format!("/api/library/works/{slug}/cover"),
        Some("image/png"),
        bytes.clone(),
    )
    .await;
    assert_eq!(seed_status, StatusCode::OK);

    let clearer =
        Library::open(state.library.path().expect("file-backed library")).expect("opens clearer");
    let clear_dir = dir.clone();
    let clear_digest = digest.clone();
    let (cleared, clear_result) = std::sync::mpsc::channel();
    let mut clear = Some((clearer, cleared));
    state
        .library
        .conn()
        .trace_v2(
            TraceEventCodes::SQLITE_TRACE_STMT,
            Some(move |event: TraceEvent<'_>| {
                // This callback runs before BEGIN IMMEDIATE takes the writer lock.
                if let TraceEvent::Stmt(_, sql) = event
                    && sql.trim_start().starts_with("BEGIN IMMEDIATE")
                    && let Some((clearer, cleared)) = clear.take()
                {
                    let result: Result<_, String> = (|| {
                        let conn = clearer.conn();
                        let previous = custom_cover::set_work_cover(&conn, &slug, None)?;
                        let collected =
                            custom_cover::gc_if_unreferenced(&conn, &clear_dir, &clear_digest)?;
                        Ok((previous.flatten(), collected))
                    })();
                    let _ = cleared.send(result);
                }
            }),
        )
        .expect("installs trace on the publishing connection");

    let (status, _) = send_json(
        &router,
        "PUT",
        &format!("/api/library/series/{series_id}/cover"),
        Some("image/png"),
        bytes.clone(),
    )
    .await;
    state
        .library
        .conn()
        .trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears trace");

    assert_eq!(
        clear_result
            .try_recv()
            .expect("clear ran before the PUT's first writer transaction"),
        Ok((Some(digest.clone()), true)),
        "clear committed and collected the old original"
    );
    assert_eq!(status, StatusCode::OK);
    let committed: String = state
        .library
        .read()
        .query_row(
            "SELECT custom_cover_sha256 FROM series WHERE id = ?1",
            [series_id],
            |row| row.get(0),
        )
        .expect("another connection reads the committed series digest");
    assert_eq!(committed, digest);
    let original = custom_cover::read_bytes(&dir, &committed).expect("reads original");
    assert!(
        original.as_deref() == Some(bytes.as_slice()),
        "the committed custom-cover reference lost its original bytes"
    );
}
