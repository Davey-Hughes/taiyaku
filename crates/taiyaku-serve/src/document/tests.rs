use std::{fs, net::SocketAddr, sync::Arc, time::Duration};

use axum::Router;
use axum::body::Body;
use axum::extract::ConnectInfo;
use axum::http::{Method, Request, StatusCode, header};
use axum::response::Response;
use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use rusqlite::trace::{TraceEvent, TraceEventCodes};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use taiyaku_library::{EndObservation, Progress, account, credential, scan, state};
use tower::ServiceExt as _;

use super::{DocumentRoute, LibraryChip};
use crate::ServeState;
use crate::routes::build_router_serving;
use crate::scan_jobs::{self, JobEnded};
use crate::test_support::{self, Fixture, body_string};
use crate::web::Web;
use crate::web_renderer::WebRenderer;

const INDEX: &str = "<!doctype html><head><title>Taiyaku</title><script src=\"/theme.js\"></script><link rel=\"stylesheet\" href=\"/assets/App-Kd46Fm72.css\"></head><body><div id=\"root\"></div></body>";
const APP_CSS: &str = "assets/App-Kd46Fm72.css";
const CSS: &str = "assets/Library-Kd46Fm72.css";
const ACCOUNT_CSS: &str = "assets/Account-Kd46Fm72.css";
const CONFIG_CSS: &str = "assets/Config-Kd46Fm72.css";
const FIRST_CSS: &str = "assets/first-paint-73a57cd0.css";
const LATIN_SOURCE: &str = "assets/shippori-mincho-b1-latin-600-normal-AbCd1234.woff2";
const LATIN_RULE: &str = r#"@font-face{font-family:Shippori Mincho B1;font-style:normal;font-display:swap;font-weight:600;src:url(/assets/shippori-mincho-b1-latin-600-normal-AbCd1234.woff2)format("woff2");unicode-range:U+??,U+2000-206F}"#;
const THEME: &str = include_str!("../../../../web/public/theme.js");
const ROUTES_CONTRACT: &str = include_str!("../../../../docs/contracts/document-routes.json");
const TITLE: &str = "Second </script> & <Shelf>";
const SUCCESS: &str = r#""html":"<main>rendered</main>""#;

fn display() -> Value {
    json!({
        "version": 2, "coverSize": 104, "seriesAndBooks": "apart",
        "continueStrip": false, "panel": "off", "alwaysShowAligned": true,
        "layout": "grid", "editionSelector": true,
        "theme": "ink", "locale": "sv-SE", "origin": "http://books.example:8080"
    })
}

fn display_cookie(display: &Value) -> String {
    format!(
        "taiyaku_display={}",
        URL_SAFE_NO_PAD.encode(display.to_string())
    )
}

async fn paired_app(
    fixture: &Fixture,
    state: &Arc<ServeState>,
    reply: &str,
) -> (Router, Arc<WebRenderer>) {
    let (router, renderer, _) = paired_title_app(fixture, state, reply, &[], 0).await;
    (router, renderer)
}

async fn paired_title_app(
    fixture: &Fixture,
    state: &Arc<ServeState>,
    reply: &str,
    ranges: &[&str],
    padding: usize,
) -> (Router, Arc<WebRenderer>, Vec<String>) {
    let dist = fixture.join("dist");
    let companion = fixture.join("dist-renderer");
    fs::create_dir_all(dist.join("assets")).unwrap();
    fs::create_dir(&companion).unwrap();
    fs::write(dist.join("index.html"), INDEX).unwrap();
    fs::write(dist.join("theme.js"), THEME).unwrap();
    fs::write(dist.join(CSS), "body {}").unwrap();
    fs::write(dist.join(ACCOUNT_CSS), "body {}").unwrap();
    fs::write(dist.join(CONFIG_CSS), "body {}").unwrap();
    let mut entry = String::new();
    let mut title_faces = Vec::new();
    let mut title_coverage = Vec::new();
    for (index, ranges) in ranges.iter().enumerate() {
        let font_path = format!("assets/shippori-mincho-b1-{index}-600-normal-AbCd1234.woff2");
        let src = format!("url(/{font_path})");
        let mut font = b"wOF2".to_vec();
        font.resize(4 + 3 * padding, 0);
        fs::write(dist.join(font_path), &font).unwrap();
        let rule = format!(
            r#"@font-face{{font-family:Shippori Mincho B1;font-style:normal;font-display:swap;font-weight:600;src:{src}format("woff2");unicode-range:{ranges}}}"#
        );
        let face = rule.replace(
            &src,
            &format!("url(data:font/woff2;base64,{})", STANDARD.encode(&font)),
        );
        let hash: String = Sha256::digest(&face)[..4]
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let file = format!("assets/title-face-{hash}.css");
        fs::write(dist.join(&file), &face).unwrap();
        title_faces.push(json!({"file": file, "bytes": face.len(), "ranges": ranges}));
        let mut points: Vec<_> = ranges
            .split(',')
            .map(|range| u32::from_str_radix(&range[2..], 16).unwrap())
            .collect();
        points.sort_unstable();
        let covered: Vec<_> = points.into_iter().map(|cp| [cp, cp]).collect();
        title_coverage.push(json!({"fontSha256": font_digest(&font), "ranges": covered}));
        entry.push_str(&rule);
    }
    entry.push_str(r#"@font-face{font-family:Shippori Mincho B1;font-style:normal;font-display:swap;font-weight:600;src:url(data:font/woff2;base64,d09GMgU=)format("woff2");unicode-range:U+2020}"#);
    title_coverage
        .push(json!({"fontSha256": font_digest(b"wOF2\x05"), "ranges": [[0x2020, 0x2020]]}));
    entry.push_str(LATIN_RULE);
    title_coverage.push(json!({"fontSha256": font_digest(b"wOF2\x06"), "ranges": [[0, 255]]}));
    fs::write(dist.join(LATIN_SOURCE), b"wOF2\x06").unwrap();
    fs::write(
        dist.join(FIRST_CSS),
        LATIN_RULE.replace(
            &format!("/{LATIN_SOURCE}"),
            "data:font/woff2;base64,d09GMgY=",
        ),
    )
    .unwrap();
    fs::write(dist.join(APP_CSS), entry).unwrap();
    let build_id: String = Sha256::digest(INDEX)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let theme_sha: String = Sha256::digest(THEME)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    fs::write(
        companion.join("pair.json"),
        json!({
            "version": 3,
            "buildId": build_id,
            "css": {
                "library": [CSS],
                "series": [CSS],
                "work-curation": [CSS],
                "proposals": [CONFIG_CSS],
                "account": [ACCOUNT_CSS],
                "about": [ACCOUNT_CSS],
                "config-libraries": [CONFIG_CSS],
                "config-rules": [CONFIG_CSS],
                "config-users": [CONFIG_CSS],
                "config-backup": [CONFIG_CSS],
                "config-split-editions": [CONFIG_CSS],
            },
            "historyGuard": {"version": 1, "themeSha256": theme_sha},
            "firstCss": {"original": APP_CSS, "overlay": FIRST_CSS},
            "titleFaces": title_faces,
            "titleCoverage": title_coverage,
        })
        .to_string(),
    )
    .unwrap();
    fs::write(
        companion.join("worker.mjs"),
        format!(
            r#"printf '%s\n' "$$" > "$0.pid"
               printf '%s\n' '{{"version":3,"buildId":"{build_id}"}}'
               while IFS= read -r message; do
                 id=${{message#'{{"id":"'}}
                 id=${{id%%'"'*}}
                 printf '{{"id":"%s",{reply}}}\n' "$id"
               done"#
        ),
    )
    .unwrap();
    let renderer = Arc::new(WebRenderer::start_test_shell(&dist).await);
    // Route and slot assertions should survive a busy test runner.
    let web = Web::new(&dist, Some(Arc::clone(&renderer)), Duration::from_secs(2));
    let files = title_faces
        .iter()
        .map(|face| face["file"].as_str().unwrap().to_owned())
        .collect();
    (
        build_router_serving(Arc::clone(state), Some(web)),
        renderer,
        files,
    )
}

fn font_digest(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn cookie(state: &ServeState, user: i64, timing: &str) -> String {
    let token = credential::mint_token();
    let conn = state.library.conn();
    account::open_session(&conn, user, &token, None, None).unwrap();
    if timing == "expired" {
        conn.execute(
            "UPDATE session SET expires = datetime('now', '-1 day') WHERE token_sha256 = ?1",
            [credential::token_sha256(&token)],
        )
        .unwrap();
    } else if timing == "slide" {
        conn.execute(
            "UPDATE session SET last_seen = datetime('now', '-16 minutes') WHERE token_sha256 = ?1",
            [credential::token_sha256(&token)],
        )
        .unwrap();
    }
    format!("{}={token}", crate::session::COOKIE_NAME)
}

fn get(url: &str, cookie: &str) -> Request<Body> {
    raw_get(url, &format!("{cookie}; {}", display_cookie(&display())))
}

fn raw_get(url: &str, cookie: &str) -> Request<Body> {
    Request::get(url)
        .header(header::ACCEPT, "text/html,application/xhtml+xml,*/*;q=0.8")
        .header(header::HOST, "books.example:8080")
        .header(header::COOKIE, cookie)
        .body(Body::empty())
        .unwrap()
}

#[tokio::test]
async fn display_mirror_matches_only_the_effective_browser_origin() {
    let fixture = Fixture::new("document-origin");
    let mut state = test_support::state(&fixture);
    state.auth.trusted_proxies = vec!["10.0.0.0/8".parse().unwrap()];
    let state = Arc::new(state);
    let session = cookie(&state, 1, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    let request_for = |session: String| {
        move |origin: Option<&str>, host: &str, trusted: bool, scheme: Option<&str>| {
            let mut value = display();
            if let Some(origin) = origin {
                value["origin"] = json!(origin);
            } else {
                value.as_object_mut().unwrap().remove("origin");
            }
            let mut req = raw_get("/", &format!("{session}; {}", display_cookie(&value)));
            req.headers_mut()
                .insert(header::HOST, host.parse().unwrap());
            if let Some(scheme) = scheme {
                req.headers_mut()
                    .insert("x-forwarded-proto", scheme.parse().unwrap());
                req.headers_mut()
                    .insert("x-forwarded-host", "public.example:443".parse().unwrap());
            }
            let peer = if trusted {
                [10, 0, 0, 1]
            } else {
                [192, 0, 2, 1]
            };
            req.extensions_mut()
                .insert(ConnectInfo(SocketAddr::from((peer, 12345))));
            req
        }
    };
    let ask = request_for(session);
    let host = "Books.Example:8080";
    let http = Some("http://books.example:8080");
    let https = Some("https://public.example");
    let mut repeated_host = ask(http, host, false, None);
    repeated_host
        .headers_mut()
        .append(header::HOST, "books.example:8081".parse().unwrap());
    let mut repeated_scheme = ask(https, host, true, Some("https"));
    repeated_scheme
        .headers_mut()
        .append("x-forwarded-proto", "http".parse().unwrap());
    for req in [
        ask(None, "Books.Example:8081", false, None),
        ask(http, "Books.Example:8081", false, None),
        ask(
            Some("https://books.example:8080"),
            host,
            false,
            Some("https"),
        ),
        ask(https, host, false, Some("https")),
        ask(Some("http://public.example"), host, true, Some("https")),
        ask(
            Some("https://public.example:8443"),
            host,
            true,
            Some("https"),
        ),
        ask(https, host, true, Some("https,http")),
        ask(http, host, true, None),
        ask(
            Some("http://books.example"),
            "books.example:65536",
            false,
            None,
        ),
        repeated_host,
        repeated_scheme,
    ] {
        assert_eq!(body_string(request(&router, req).await).await, INDEX);
    }
    let mut authority_only = ask(http, host, false, None);
    authority_only.headers_mut().remove(header::HOST);
    *authority_only.version_mut() = axum::http::Version::HTTP_2;
    *authority_only.uri_mut() = "http://Books.Example:8080/".parse().unwrap();
    for req in [
        ask(http, host, false, Some("https")),
        ask(
            Some("http://books.example:8081"),
            "Books.Example:8081",
            false,
            None,
        ),
        ask(
            Some("http://books.example"),
            "Books.Example:80",
            false,
            None,
        ),
        ask(
            Some("http://[::1]:8080"),
            "[0:0:0:0:0:0:0:1]:8080",
            false,
            None,
        ),
        ask(
            Some("http://[::ffff:c000:201]"),
            "[::ffff:192.0.2.1]",
            false,
            None,
        ),
        ask(https, host, true, Some("https")),
        ask(Some("http://public.example:443"), host, true, Some("http")),
        authority_only,
    ] {
        renderer.wait_until_ready().await;
        let start = seed(request(&router, req).await).await;
        assert_eq!(start["presentation"]["coverSize"], 104);
        assert!(start["presentation"].get("origin").is_none());
    }
    renderer.shutdown().await;

    for trust_proxy in [false, true] {
        let fixture = Fixture::new("document-secure-origin");
        let mut state = test_support::state(&fixture);
        state.auth.secure_cookies = true;
        if trust_proxy {
            state.auth.trusted_proxies = vec!["10.0.0.0/8".parse().unwrap()];
        }
        let state = Arc::new(state);
        let ask = request_for(cookie(&state, 1, "fresh"));
        let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
        for req in [
            ask(http, host, false, None),
            ask(http, host, false, Some("https")),
        ] {
            assert_eq!(
                body_string(request(&router, req).await).await,
                INDEX,
                "secure-cookie mode alone cannot verify the browser's scheme"
            );
        }
        if trust_proxy {
            let start = seed(request(&router, ask(https, host, true, Some("https"))).await).await;
            assert_eq!(start["presentation"]["coverSize"], 104);
        }
        renderer.shutdown().await;
    }
}

#[tokio::test]
async fn mirrors_only_known_display_values_and_falls_back_for_legacy_cookies() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    let session = cookie(&state, 1, "fresh");
    let (router, renderer) = paired_app(
        &fixture,
        &state,
        r#""html":"<main>rendered</main>","titleOrder":["series:2","series:1"]"#,
    )
    .await;
    let url = "/?show=unread&sort=title";
    let mut invalid = vec!["".into(), "; taiyaku_display=malformed".into()];
    for (key, value) in [
        ("version", json!(1)),
        ("version", json!(3)),
        ("coverSize", json!(145)),
        ("coverSize", json!(242)),
        ("continueStrip", json!("false")),
        ("continueStrip", json!("sideways")),
        ("readingProgress", json!("true")),
        ("showFullGridTitles", json!("true")),
        ("panel", json!("unexpected")),
        ("layout", json!("masonry")),
        ("editionSelector", json!("true")),
        ("locale", json!("en<script>")),
        ("locale", json!("zh-Hant-TW-other")),
        ("account", json!({"admin": true})),
        (
            "collapsedGroups",
            json!({"1": (1..=65).collect::<Vec<_>>()}),
        ),
        (
            "collapsedGroups",
            json!({"1": (1..=33).collect::<Vec<_>>(), "2": (34..=65).collect::<Vec<_>>()}),
        ),
        ("collapsedGroups", json!({"one": [5]})),
        ("collapsedGroups", json!({"1": [5.5]})),
        ("collapsedGroups", json!([5])),
    ] {
        let mut display = display();
        display[key] = value;
        let cookie = display_cookie(&display);
        // Under the cookie's length limit, so a refusal is the slice's own.
        assert!(cookie.len() < "taiyaku_display=".len() + 768, "{key}");
        invalid.push(format!("; {cookie}"));
    }
    for key in ["layout", "editionSelector"] {
        let mut display = display();
        display.as_object_mut().expect("display object").remove(key);
        invalid.push(format!("; {}", display_cookie(&display)));
    }
    let valid = display_cookie(&display());
    invalid.push(format!("; {valid}; {valid}"));
    for extra in invalid {
        let html =
            body_string(request(&router, raw_get(url, &format!("{session}{extra}"))).await).await;
        assert_eq!(html, INDEX);
    }
    let start = seed(request(&router, get(url, &session)).await).await;
    assert_eq!(start["url"], url);
    assert_eq!(start["titleOrder"], json!(["series:2", "series:1"]));
    assert_eq!(
        start["presentation"],
        json!({
            "coverSize": 104, "seriesAndBooks": "apart", "continueStrip": "off",
            "readingProgress": true, "panel": "off", "alwaysShowAligned": true, "showFullGridTitles": false,
            "layout": "grid", "editionSelector": true,
            "theme": "ink", "locale": "sv-SE"
        })
    );
    let mut written = display();
    written["continueStrip"] = json!("covers");
    written["readingProgress"] = json!(false);
    let req = raw_get(url, &format!("{session}; {}", display_cookie(&written)));
    let start = seed(request(&router, req).await).await;
    assert_eq!(start["presentation"]["continueStrip"], "covers");
    assert_eq!(start["presentation"]["readingProgress"], false);
    for (stored, read) in [
        (json!(true), "progress"),
        (json!(false), "off"),
        (json!("progress"), "progress"),
    ] {
        let mut cookie = display();
        cookie["continueStrip"] = stored;
        let req = raw_get(url, &format!("{session}; {}", display_cookie(&cookie)));
        let start = seed(request(&router, req).await).await;
        assert_eq!(start["presentation"]["continueStrip"], read);
    }
    for (stored, read) in [("on-select", "button"), ("button", "button")] {
        let mut cookie = display();
        cookie["panel"] = json!(stored);
        let req = raw_get(url, &format!("{session}; {}", display_cookie(&cookie)));
        let start = seed(request(&router, req).await).await;
        assert_eq!(start["presentation"]["panel"], read, "{stored}");
    }
    let mut updated = display();
    updated["showFullGridTitles"] = json!(true);
    updated["layout"] = json!("table");
    updated["editionSelector"] = json!(false);
    let req = raw_get(url, &format!("{session}; {}", display_cookie(&updated)));
    let start = seed(request(&router, req).await).await;
    assert_eq!(start["presentation"]["showFullGridTitles"], true);
    assert_eq!(start["presentation"]["layout"], "table");
    assert_eq!(start["presentation"]["editionSelector"], false);
    renderer.shutdown().await;
}

#[tokio::test]
async fn a_collapsed_groups_slice_reaches_the_seed() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    let session = cookie(&state, 1, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    let url = "/?show=unread&sort=title";
    let with = |groups: Value| {
        let mut display = display();
        display["collapsedGroups"] = groups;
        raw_get(url, &format!("{session}; {}", display_cookie(&display)))
    };
    let start = seed(request(&router, with(json!({"1": [5]}))).await).await;
    assert_eq!(start["presentation"]["collapsedGroups"], json!({"1": [5]}));
    // 64 in all is the most the slice holds, across every account.
    let most = json!({"1": (1..=32).collect::<Vec<_>>(), "2": (33..=64).collect::<Vec<_>>()});
    let start = seed(request(&router, with(most.clone())).await).await;
    assert_eq!(start["presentation"]["collapsedGroups"], most);
    let start = seed(request(&router, get(url, &session)).await).await;
    assert!(
        start["presentation"].get("collapsedGroups").is_none(),
        "{}",
        start["presentation"]
    );
    renderer.shutdown().await;
}

async fn request(router: &Router, request: Request<Body>) -> Response {
    router.clone().oneshot(request).await.unwrap()
}

async fn seed(response: Response) -> Value {
    rendered_seed(response, CSS).await
}

async fn rendered_seed(response: Response, stylesheet: &str) -> Value {
    assert_eq!(response.status(), StatusCode::OK);
    let headers = response.headers().clone();
    let html = body_string(response).await;
    let (json, _) = html
        .split_once(r#"<script id="document-start" type="application/json">"#)
        .unwrap_or_else(|| panic!("expected a rendered document, got {html}"))
        .1
        .split_once("</script>")
        .expect("closed seed");
    assert!(!json.contains('<'), "{json}");
    assert!(html.contains(r#"<div id="root" data-protected-document><main>rendered</main></div>"#));
    assert!(html.contains(&format!(r#"<link rel="stylesheet" href="/{stylesheet}">"#)));
    let styles = format!(
        r#"<link rel="stylesheet" href="/{APP_CSS}"><link rel="stylesheet" href="/{FIRST_CSS}">"#
    );
    assert!(
        html.contains(&styles),
        "expected adjacent entry and overlay stylesheets"
    );
    assert_eq!(headers[header::CACHE_CONTROL], "private, no-store");
    test_support::assert_the_security_headers(&headers, "/");
    serde_json::from_str(json).expect("valid inert JSON")
}

#[tokio::test]
async fn renders_only_the_authorized_canonical_libraries_list() {
    let nested = test_support::router_over_a_library_nested_in_another();
    let fixture = Fixture::new("document-config-libraries");
    let state = &nested.state;
    let (reader, roots) = {
        let conn = state.library.conn();
        let reader = conn
            .query_row("SELECT id FROM user WHERE name = 'manga'", [], |row| {
                row.get(0)
            })
            .unwrap();
        (reader, scan::roots(&conn).unwrap())
    };
    let admin = cookie(state, 1, "fresh");
    let reader = cookie(state, reader, "fresh");
    let (router, renderer) = paired_app(&fixture, state, SUCCESS).await;
    let _held = test_support::holding_the_job(state);
    let job = scan_jobs::reserve(state, &roots, std::time::Instant::now(), None).unwrap();
    *job.libraries.lock().unwrap() =
        scan_jobs::held_libraries(&state.library.conn(), &roots).unwrap();
    let url = "/config/libraries";
    let list = "/api/library/libraries";
    let device = |path| {
        let mut request = raw_get(path, &display_cookie(&display()));
        request.headers_mut().insert(
            header::AUTHORIZATION,
            test_support::fixture_authorization().parse().unwrap(),
        );
        request
    };
    for path in [
        "/config",
        "/config/roots",
        "/config/unknown",
        "/config/new-library",
        "/config/libraries/",
        "/config/libraries/Kids",
        "/config/libraries/Kids/dirs/1",
    ] {
        assert_eq!(
            body_string(request(&router, get(path, &admin)).await).await,
            INDEX,
            "{path}"
        );
    }
    for req in [
        get(url, &reader),
        device(url),
        raw_get(url, &display_cookie(&display())),
    ] {
        assert_eq!(body_string(request(&router, req).await).await, INDEX);
    }
    for req in [get(list, &reader), device(list)] {
        let response = request(&router, req).await;
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        let body = body_string(response).await;
        assert!(!body.contains("Manga"));
        assert!(!body.contains("Kids"));
    }
    assert_eq!(
        request(&router, raw_get("/api/me", &display_cookie(&display())))
            .await
            .status(),
        StatusCode::UNAUTHORIZED
    );
    renderer.wait_until_ready().await;
    let start = rendered_seed(request(&router, get(url, &admin)).await, CONFIG_CSS).await;
    assert_eq!(start["page"], "configLibraries");
    assert_eq!(start["url"], url);
    assert_eq!(start["account"]["admin"], true);
    assert_eq!(start["libraries"][0]["name"], "Kids");
    assert_eq!(
        start["libraries"][0]["dirs"][0]["last_scan_status"],
        "waiting"
    );
    assert_eq!(start["scans"]["jobs"][0]["step"], "waiting");
    assert_eq!(
        start["scans"]["jobs"][0]["dirs"].as_array().unwrap().len(),
        roots.len()
    );
    for (path, field) in [
        (list, "libraries"),
        ("/api/library/status", "status"),
        ("/api/library/scans", "scans"),
        (
            "/api/library/proposals?state=open&min_score=1",
            "openProposals",
        ),
    ] {
        let response = request(&router, get(path, &admin)).await;
        assert_eq!(response.status(), StatusCode::OK);
        let mut answer: Value = serde_json::from_str(&body_string(response).await).unwrap();
        if field == "libraries" {
            answer = answer["libraries"].take();
        } else if field == "scans" {
            // Elapsed wall time naturally advances between the document and API.
            answer["jobs"][0]["elapsed_secs"] = start["scans"]["jobs"][0]["elapsed_secs"].clone();
        }
        assert_eq!(start[field], answer);
    }
}

#[tokio::test]
async fn account_document_contains_only_its_owners_metadata() {
    let fixture = Fixture::new("document-account");
    let mut state = test_support::state(&fixture);
    state.auth.trusted_proxies = vec!["10.0.0.0/8".parse().unwrap()];
    state.auth.secure_cookies = true;
    let state = Arc::new(state);
    let (second, first_key, second_key) = {
        let conn = state.library.conn();
        let second = account::add(&conn, "second", "test password", "user").unwrap();
        (
            second,
            account::create_key(&conn, 1, "Owner's <tablet>").unwrap(),
            account::create_key(&conn, second, "Other reader").unwrap(),
        )
    };
    let first_token = credential::mint_token();
    let spare_token = credential::mint_token();
    let second_token = credential::mint_token();
    let expired_token = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &first_token, Some("First browser"), None).unwrap();
        account::open_session(&conn, 1, &spare_token, Some("Spare browser"), None).unwrap();
        account::open_session(&conn, second, &second_token, Some("Other browser"), None).unwrap();
        account::open_session(&conn, 1, &expired_token, Some("Expired browser"), None).unwrap();
        conn.execute(
            "UPDATE session SET expires = datetime('now', '-1 day') WHERE token_sha256 = ?1",
            [credential::token_sha256(&expired_token)],
        )
        .unwrap();
        taiyaku_library::test_support::plant_arrangement(
            &conn,
            1,
            &json!({"revision": 3, "items": [
                {"kind": "group", "id": 4, "name": "Reading shelf", "libraries": []},
            ]}),
        );
    }
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    let url = "/account?from=direct";
    let ask = |token: &str, origin: Option<&str>, trusted: bool| {
        let mut cookies = format!("{}={token}", crate::session::COOKIE_NAME);
        if let Some(origin) = origin {
            let mut prefs = display();
            prefs["origin"] = json!(origin);
            cookies.push_str(&format!("; {}", display_cookie(&prefs)));
        }
        let mut req = raw_get(url, &cookies);
        let peer = if trusted {
            [10, 0, 0, 1]
        } else {
            [192, 0, 2, 1]
        };
        req.extensions_mut()
            .insert(ConnectInfo(SocketAddr::from((peer, 12345))));
        req.headers_mut()
            .insert("x-forwarded-proto", "https".parse().unwrap());
        req
    };
    let https = "https://books.example:8080";
    let http = "http://books.example:8080";
    let mut api = ask(&first_token, Some(https), true);
    *api.uri_mut() = "/api/sessions".parse().unwrap();
    let legacy: Value =
        serde_json::from_str(&body_string(request(&router, api).await).await).unwrap();
    assert!(legacy.as_array().unwrap().iter().any(|row| {
        row["user_agent"] == "Expired browser"
            && row["id"] == credential::token_sha256(&expired_token)
    }));
    let mut device = ask("", Some(https), true);
    device.headers_mut().insert(
        header::AUTHORIZATION,
        test_support::fixture_authorization().parse().unwrap(),
    );
    let mut signed_out = ask("", Some(https), true);
    let mut prefs = display();
    prefs["origin"] = json!(https);
    signed_out
        .headers_mut()
        .insert(header::COOKIE, display_cookie(&prefs).parse().unwrap());
    for req in [
        signed_out,
        device,
        ask(&first_token, None, true),
        ask(&first_token, Some(http), true),
        ask(&first_token, Some(http), false),
    ] {
        assert_eq!(body_string(request(&router, req).await).await, INDEX);
    }
    for (token, owner, key, browser, foreign_key, foreign_browser, sessions) in [
        (
            &first_token,
            1,
            "Owner's <tablet>",
            "First browser",
            "Other reader",
            "Other browser",
            2,
        ),
        (
            &second_token,
            second,
            "Other reader",
            "Other browser",
            "Owner's",
            "First browser",
            1,
        ),
    ] {
        renderer.wait_until_ready().await;
        let response = request(&router, ask(token, Some(https), true)).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers()[header::CACHE_CONTROL],
            "private, no-store"
        );
        let html = body_string(response).await;
        assert!(html.contains(&format!(r#"<link rel="stylesheet" href="/{ACCOUNT_CSS}">"#)));
        assert!(!html.contains(CSS));
        assert!(
            html.contains(r#"<div id="root" data-protected-document><main>rendered</main></div>"#),
            "{html}"
        );
        for sensitive in [
            &first_token,
            &spare_token,
            &second_token,
            &first_key,
            &second_key,
        ] {
            assert!(!html.contains(sensitive));
            assert!(!html.contains(&credential::token_sha256(sensitive)));
        }
        assert!(!html.contains(foreign_key));
        assert!(!html.contains(foreign_browser));
        assert!(!html.contains("Expired browser"));
        assert!(!html.contains("<tablet>"));
        let (_, tail) = html
            .split_once(r#"<script id="document-start" type="application/json">"#)
            .unwrap();
        let start: Value = serde_json::from_str(tail.split_once("</script>").unwrap().0).unwrap();
        assert_eq!(start["page"], "account");
        assert_eq!(start["url"], url);
        assert_eq!(start["catalogOrigin"], https);
        assert_eq!(start["account"]["user_id"], owner);
        assert_eq!(
            start["keys"].as_array().unwrap().len(),
            if owner == 1 { 2 } else { 1 }
        );
        assert!(
            start["keys"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["name"] == key)
        );
        // Each account's own arrangement, for the page's Libraries section.
        let groups: Vec<_> = start["arrangement"]["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|item| item["kind"] == "group")
            .map(|group| group["name"].clone())
            .collect();
        if owner == 1 {
            assert_eq!(start["arrangement"]["revision"], 3);
            assert_eq!(groups, [json!("Reading shelf")]);
        } else {
            assert_eq!(start["arrangement"]["revision"], 0);
            assert!(groups.is_empty(), "{groups:?}");
        }
        let rows = start["sessions"].as_array().unwrap();
        assert_eq!(rows.len(), sessions);
        let current: Vec<_> = rows.iter().filter(|row| row["current"] == true).collect();
        assert_eq!(current.len(), 1);
        assert_eq!(current[0]["user_agent"], browser);
        let stored = credential::token_sha256(token);
        let reference =
            Sha256::digest([b"taiyaku:document-session-id:v1\0", stored.as_bytes()].concat());
        let hex: String = reference.iter().map(|byte| format!("{byte:02x}")).collect();
        assert_eq!(current[0]["id"], format!("document-{hex}"));
    }
    renderer.shutdown().await;
}

/// The narrowing a library or series seed carries: both keys, each `null`
/// where the address names none. The web refuses a seed that lacks one.
#[track_caller]
fn assert_narrowing(start: &Value, library: Option<i64>, group: Option<i64>) {
    assert_eq!(start.get("library"), Some(&json!(library)), "library");
    assert_eq!(start.get("group"), Some(&json!(group)), "group");
}

#[tokio::test]
async fn a_document_uses_the_all_library_grant_or_first_decoded_id() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    {
        let conn = state.library.conn();
        conn.execute("UPDATE library SET name = ?1 WHERE id = 2", [TITLE])
            .unwrap();
        conn.execute(
            "INSERT INTO user (id, name, password_hash, role, every_library)
             VALUES (2, 'fixture reader', 'unused', 'user', 0)",
            [],
        )
        .unwrap();
        account::grant_library(&conn, 2, 1).unwrap();
        account::grant_library(&conn, 2, 2).unwrap();
    }
    let cookie = cookie(&state, 2, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    let all = seed(request(&router, get("/", &cookie)).await).await;
    assert_narrowing(&all, None, None);
    assert_eq!(all["account"]["user_id"], 2);
    assert_eq!(all["status"]["restricted"], true);
    assert_eq!(all["grid"]["series"].as_array().unwrap().len(), 2);
    assert!(
        all["scans"]["ended"].is_u64(),
        "populated grid has a baseline"
    );

    let url = "/?library=%32&library=1&%71=&q=hidden";
    renderer.wait_until_ready().await;
    let scoped = seed(request(&router, get(url, &cookie)).await).await;
    assert_eq!(scoped["url"], url);
    assert_narrowing(&scoped, Some(2), None);
    assert_eq!(scoped["grid"]["series"].as_array().unwrap().len(), 1);
    assert_eq!(scoped["grid"]["series"][0]["title"], "Series B");
    assert!(
        scoped["status"]["libraries"]
            .as_array()
            .unwrap()
            .iter()
            .any(|library| { library["id"] == 2 && library["name"] == TITLE })
    );
}

#[tokio::test]
async fn library_links_only_the_titles_in_its_scoped_grid_before_the_overlay() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE series_title SET title = 'Été + 雨 Я' WHERE title = 'Series A'",
            [],
        )
        .unwrap();
        conn.execute("UPDATE work SET title = '雨' WHERE series_id IN (SELECT id FROM series_title WHERE title = 'Series B')", [])
            .unwrap();
        conn.execute("UPDATE library SET name = '밤' WHERE id = 1", [])
            .unwrap();
    }
    let (router, renderer, files) = paired_title_app(
        &fixture,
        &state,
        SUCCESS,
        &["U+042F", "U+96E8", "U+002B", "U+BC24"],
        0,
    )
    .await;
    let cookie = cookie(&state, 1, "fresh");
    let mixed = body_string(request(&router, get("/?library=1", &cookie)).await).await;
    let styles = [APP_CSS, &files[0], &files[1], FIRST_CSS, CSS];
    let positions: Vec<_> = styles
        .iter()
        .map(|file| {
            mixed
                .find(file)
                .unwrap_or_else(|| panic!("missing {file} from scoped mixed title document"))
        })
        .collect();
    assert!(positions.windows(2).all(|pair| pair[0] < pair[1]));
    assert_eq!(mixed.matches("/assets/title-face-").count(), 2);

    state
        .library
        .conn()
        .execute(
            "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, 1, 'raw', 1)",
            [],
        )
        .unwrap();
    for route in [
        "/?library=2",
        "/?library=1&show=multi&sort=added",
        "/?library=1&show=unread",
        "/account",
        "/config/libraries",
    ] {
        renderer.wait_until_ready().await;
        let html = body_string(request(&router, get(route, &cookie)).await).await;
        assert!(html.contains("data-protected-document"), "{route}");
        assert!(!html.contains("/assets/title-face-"), "{route}");
    }
}

#[tokio::test]
async fn library_links_continue_only_titles_when_the_strip_is_drawn() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    {
        let conn = state.library.conn();
        conn.execute("UPDATE work SET title = '雨 Я' WHERE id = 1", [])
            .unwrap();
        conn.execute("UPDATE work SET title = '밤' WHERE id = 2", [])
            .unwrap();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, 1, 'raw', 0)",
            [],
        )
        .unwrap();
        state::put_progress_in_order_with_end(
            &conn,
            &state::ProgressOrder::default(),
            state::Arrival::next(),
            2,
            1,
            &Progress {
                edition: "raw".into(),
                slot: 1,
            },
            state::Numbering::Store,
            |_, at| {
                Ok(Some(EndObservation::Comic {
                    at: at.expect("the final page of the second work").clone(),
                }))
            },
        )
        .expect("records work 2's observed end");
    }
    let (router, renderer, files) = paired_title_app(
        &fixture,
        &state,
        SUCCESS,
        &["U+96E8", "U+042F", "U+BC24"],
        0,
    )
    .await;
    let cookie = cookie(&state, 1, "fresh");
    for (strip, enabled) in [
        (json!(true), true),
        (json!("progress"), true),
        (json!("covers"), true),
        (json!(false), false),
        (json!("off"), false),
    ] {
        let mut prefs = display();
        prefs["continueStrip"] = strip;
        renderer.wait_until_ready().await;
        let html = body_string(
            request(
                &router,
                raw_get(
                    "/?show=unread",
                    &format!("{cookie}; {}", display_cookie(&prefs)),
                ),
            )
            .await,
        )
        .await;
        assert!(html.contains("data-protected-document"));
        assert_eq!(
            html.matches("/assets/title-face-").count(),
            if enabled { 2 } else { 0 }
        );
        assert_eq!(html.contains(&files[0]), enabled);
        assert_eq!(html.contains(&files[1]), enabled);
        assert!(
            !html.contains(&files[2]),
            "finished works are not rendered in Continue"
        );
    }
}

#[tokio::test]
async fn continue_only_titles_obey_the_first_paint_font_budget() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    let ranges: Vec<_> = (0..13)
        .map(|index| format!("U+{:X}", 0x4e00 + index))
        .collect();
    let title: String = (0..13)
        .map(|index| char::from_u32(0x4e00 + index).unwrap())
        .collect();
    {
        let conn = state.library.conn();
        conn.execute("UPDATE work SET title = ?1 WHERE id = 1", [title])
            .unwrap();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, 1, 'raw', 1)",
            [],
        )
        .unwrap();
    }
    let ranges: Vec<_> = ranges.iter().map(String::as_str).collect();
    let (router, _, _) = paired_title_app(&fixture, &state, SUCCESS, &ranges, 0).await;
    let cookie = cookie(&state, 1, "slide");
    let mut prefs = display();
    prefs["continueStrip"] = json!(true);
    let response = request(
        &router,
        raw_get(
            "/?show=unread",
            &format!("{cookie}; {}", display_cookie(&prefs)),
        ),
    )
    .await;
    assert!(response.headers().contains_key(header::SET_COOKIE));
    assert_eq!(body_string(response).await, INDEX);
}

#[tokio::test]
async fn over_budget_title_faces_fall_back_and_keep_session_renewal() {
    for (count, padding) in [(13, 0), (10, 10_000)] {
        let (_, state, fixture) = test_support::state_with_two_scanned_roots();
        let ranges: Vec<_> = (0..count)
            .map(|index| format!("U+{:X}", 0x4e00 + index))
            .collect();
        let title: String = (0..count)
            .map(|index| char::from_u32(0x4e00 + index).unwrap())
            .collect();
        state
            .library
            .conn()
            .execute(
                "UPDATE series_title SET title = ?1 WHERE title = 'Series A'",
                [title],
            )
            .unwrap();
        let ranges: Vec<_> = ranges.iter().map(String::as_str).collect();
        let (router, _, _) = paired_title_app(&fixture, &state, SUCCESS, &ranges, padding).await;
        let cookie = cookie(&state, 1, "slide");
        let response = request(&router, get("/", &cookie)).await;
        assert!(
            response.headers()[header::SET_COOKIE]
                .to_str()
                .unwrap()
                .starts_with(&format!("{cookie};"))
        );
        assert_eq!(body_string(response).await, INDEX);
    }
}

#[tokio::test]
async fn library_links_the_face_for_a_glyph_missing_from_the_overlapping_latin_overlay() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    state
        .library
        .conn()
        .execute(
            "UPDATE series_title SET title = 'Archive ※' WHERE title = 'Series A'",
            [],
        )
        .unwrap();
    let (router, _, files) = paired_title_app(&fixture, &state, SUCCESS, &["U+203B"], 0).await;
    let cookie = cookie(&state, 1, "fresh");
    let html = body_string(request(&router, get("/", &cookie)).await).await;
    assert!(
        html.contains(&files[0]),
        "U+203B is absent from the Latin cmap"
    );
}

#[tokio::test]
async fn library_keeps_source_priority_when_copying_a_face_would_shadow_a_later_inline_glyph() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    state
        .library
        .conn()
        .execute(
            "UPDATE series_title SET title = 'Archive 雨 †' WHERE title = 'Series A'",
            [],
        )
        .unwrap();
    let (router, _, _) = paired_title_app(&fixture, &state, SUCCESS, &["U+96E8,U+2020"], 0).await;
    let cookie = cookie(&state, 1, "fresh");
    assert_eq!(
        body_string(request(&router, get("/", &cookie)).await).await,
        INDEX
    );
}

#[tokio::test]
async fn only_protected_html_uses_the_content_versioned_bootstrap() {
    let fixture = Fixture::new("document-bootstrap");
    let state = Arc::new(test_support::state(&fixture));
    let current = cookie(&state, 1, "fresh");
    let (router, _) = paired_app(&fixture, &state, SUCCESS).await;
    let html = body_string(request(&router, get("/", &current)).await).await;
    let versioned = html
        .split_once(r#"<script src="/theme.js?v="#)
        .expect("the protected document must bypass the unversioned theme cache")
        .1
        .split_once('"')
        .unwrap()
        .0;
    let digest: String = Sha256::digest(THEME)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    assert_eq!(versioned, digest);
    assert!(html.find("/theme.js?v=").unwrap() < html.find("</head>").unwrap());
    let theme = request(&router, get(&format!("/theme.js?v={versioned}"), "")).await;
    assert_eq!(theme.status(), StatusCode::OK);
    assert_eq!(body_string(theme).await, THEME);
    assert_eq!(
        body_string(request(&router, get("/", "")).await).await,
        INDEX
    );
}

#[tokio::test]
async fn only_html_document_gets_with_a_current_cookie_can_render() {
    let fixture = Fixture::new("document-eligibility");
    let state = Arc::new(test_support::state(&fixture));
    let current = cookie(&state, 1, "fresh");
    let expired = cookie(&state, 1, "expired");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    for path in [
        "/?library=&library=2",
        "/?library=9007199254740992",
        "/?library=foo",
        "/?library=01",
        "/?library=999",
        "/?group=0",
        "/?group=03",
        "/?group=abc",
        "/?group=",
        "/?%71=a&q=",
        "/?q=+",
        "/search",
        "/index.html",
    ] {
        let response = request(&router, get(path, &current)).await;
        assert_eq!(body_string(response).await, INDEX, "{path}");
    }
    for credential in [
        "Basic bG9jYWw6Zml4dHVyZQ==",
        &test_support::fixture_authorization(),
    ] {
        let header_only = |url| {
            let mut request = get(url, &expired);
            request
                .headers_mut()
                .insert(header::AUTHORIZATION, credential.parse().unwrap());
            request
        };
        assert_eq!(
            body_string(request(&router, header_only("/")).await).await,
            INDEX
        );
        assert_eq!(
            request(&router, header_only("/api/me")).await.status(),
            StatusCode::OK
        );
    }
    assert_eq!(
        body_string(request(&router, get("/", &expired)).await).await,
        INDEX
    );

    for accept in ["application/json", "text/html;q=0,*/*;q=0.8"] {
        let mut non_html = get("/", &current);
        non_html
            .headers_mut()
            .insert(header::ACCEPT, accept.parse().unwrap());
        assert_eq!(body_string(request(&router, non_html).await).await, INDEX);
    }
    let mut fetch = get("/", &current);
    fetch
        .headers_mut()
        .insert("sec-fetch-dest", "empty".parse().unwrap());
    assert_eq!(body_string(request(&router, fetch).await).await, INDEX);
    let mut head = get("/", &current);
    *head.method_mut() = Method::HEAD;
    let head = request(&router, head).await;
    assert_ne!(head.headers()[header::CACHE_CONTROL], "private, no-store");
    assert!(body_string(head).await.is_empty());

    let mut range = get("/", &current);
    range
        .headers_mut()
        .insert(header::RANGE, "bytes=0-8".parse().unwrap());
    let ranged = request(&router, range).await;
    assert_eq!(ranged.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(body_string(ranged).await, &INDEX[..9]);
    let asset = request(&router, get(&format!("/{CSS}"), &current)).await;
    assert_eq!(asset.headers()[header::CACHE_CONTROL], crate::web::HASHED);
    assert_eq!(body_string(asset).await, "body {}");
    assert_eq!(
        request(&router, get("/api/no-route", &current))
            .await
            .status(),
        StatusCode::NOT_FOUND
    );
    let me: Value =
        serde_json::from_str(&body_string(request(&router, get("/api/me", &current)).await).await)
            .unwrap();
    let mut navigation = get("/", &current);
    navigation
        .headers_mut()
        .insert("sec-fetch-dest", "document".parse().unwrap());
    renderer.wait_until_ready().await;
    let open = seed(request(&router, navigation).await).await;
    assert_eq!(open["account"], me);
    assert_eq!(open["grid"], json!({"series": [], "unfiled": []}));
    assert_eq!(
        open["status"],
        json!({"libraries": [], "arrangement": [], "restricted": false})
    );

    state
        .library
        .conn()
        .execute(
            "INSERT INTO user (id, name, password_hash, role, every_library)
         VALUES (2, 'restricted reader', 'unused', 'user', 0)",
            [],
        )
        .unwrap();
    let restricted = cookie(&state, 2, "fresh");
    renderer.wait_until_ready().await;
    let open = seed(request(&router, get("/", &restricted)).await).await;
    assert_eq!(
        open["status"],
        json!({"libraries": [], "arrangement": [], "restricted": true})
    );
}

#[tokio::test]
async fn a_sliding_cookie_is_reissued_on_success_and_render_fallback() {
    for (reply, rendered) in [(SUCCESS, true), (r#""error":"render_failed""#, false)] {
        let fixture = Fixture::new("document-slide");
        let state = Arc::new(test_support::state(&fixture));
        let cookie = cookie(&state, 1, "slide");
        let (router, _) = paired_app(&fixture, &state, reply).await;
        let response = request(&router, get("/", &cookie)).await;
        let renewed = response
            .headers()
            .get(header::SET_COOKIE)
            .expect("sliding cookie")
            .to_str()
            .unwrap();
        assert!(renewed.starts_with(&format!("{cookie};")));
        assert!(renewed.contains("Max-Age=2592000"));
        if rendered {
            seed(response).await;
        } else {
            assert_eq!(
                response.headers()[header::CACHE_CONTROL],
                "private, no-store"
            );
            assert_eq!(body_string(response).await, INDEX);
        }
    }
}

#[tokio::test]
async fn library_grant_and_directory_reach_are_distinct() {
    let nested = test_support::router_over_a_library_nested_in_another();
    let fixture = Fixture::new("document-nested");
    let state = &nested.state;
    let user = state
        .library
        .conn()
        .query_row("SELECT id FROM user WHERE name = 'manga'", [], |row| {
            row.get(0)
        })
        .unwrap();
    let cookie = cookie(state, user, "fresh");
    let (router, renderer) = paired_app(&fixture, state, SUCCESS).await;
    let roots = scan::roots(&state.library.conn()).unwrap();
    let job = scan_jobs::reserve(state, &roots, std::time::Instant::now(), None).unwrap();
    *job.libraries.lock().unwrap() =
        vec![(nested.manga, "Manga".into()), (nested.kids, "Kids".into())];
    let allowed = seed(
        request(
            &router,
            get(&format!("/?library={}", nested.manga), &cookie),
        )
        .await,
    )
    .await;
    assert_eq!(
        allowed["status"]["libraries"],
        json!([{"id": nested.manga, "name": "Manga", "scanned": true}])
    );
    assert_eq!(
        allowed["grid"]["series"].as_array().unwrap().len(),
        2,
        "the parent reaches both directories"
    );
    assert_eq!(
        allowed["scans"]["libraries"],
        json!([{"id": nested.manga, "step": "waiting"}])
    );
    assert!(allowed["scans"].get("jobs").is_none());
    renderer.wait_until_ready().await;
    let denied = request(&router, get(&format!("/?library={}", nested.kids), &cookie)).await;
    assert_eq!(body_string(denied).await, INDEX);
}

/// Account 1's group, holding Kids alone.
const GROUP: i64 = 5;

/// [`GROUP`] over [`test_support::router_over_a_library_nested_in_another`],
/// whose administrator sees Manga and Kids, so the group draws a narrower
/// grid than every library's.
struct KidsGroup {
    nested: test_support::NestedLibraries,
    router: Router,
    renderer: Arc<WebRenderer>,
    cookie: String,
    group: Value,
    _fixture: Fixture,
}

async fn kids_group(name: &str) -> KidsGroup {
    let nested = test_support::router_over_a_library_nested_in_another();
    let fixture = Fixture::new(name);
    let group = json!({"kind": "group", "id": GROUP, "name": "Shelf", "libraries": [nested.kids]});
    taiyaku_library::test_support::plant_arrangement(
        &nested.state.library.conn(),
        1,
        &json!({"revision": 1, "items": [group]}),
    );
    let cookie = cookie(&nested.state, 1, "fresh");
    let (router, renderer) = paired_app(&fixture, &nested.state, SUCCESS).await;
    KidsGroup {
        nested,
        router,
        renderer,
        cookie,
        group,
        _fixture: fixture,
    }
}

/// The series of the work `slug`.
fn series_of(state: &ServeState, slug: &str) -> i64 {
    state
        .library
        .conn()
        .query_row(
            "SELECT series_id FROM work WHERE slug = ?1",
            [slug],
            |row| row.get(0),
        )
        .unwrap_or_else(|e| panic!("the series of {slug}: {e}"))
}

async fn api_json(router: &Router, url: &str, cookie: &str) -> Value {
    let response = request(router, get(url, cookie)).await;
    assert_eq!(response.status(), StatusCode::OK, "{url}");
    serde_json::from_str(&body_string(response).await).unwrap()
}

#[tokio::test]
async fn embedded_home_carries_the_same_reading_time_as_the_api() {
    let k = kids_group("document-home-reading-time").await;
    k.nested
        .state
        .library
        .conn()
        .execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             SELECT 1, id, 'raw', 0, '2026-08-19T00:00:00Z'
               FROM work WHERE slug = 'kids-book-v01'",
            [],
        )
        .expect("records a saved place in the group");
    let api = api_json(
        &k.router,
        &format!("/api/library/home?group={GROUP}"),
        &k.cookie,
    )
    .await;
    k.renderer.wait_until_ready().await;
    let start = seed(request(&k.router, get(&format!("/?group={GROUP}"), &k.cookie)).await).await;
    assert_eq!(start["home"]["continuing"][0]["slug"], "kids-book-v01");
    assert_eq!(
        start["home"]["continuing"][0]["lastReadAt"],
        "2026-08-19T00:00:00Z"
    );
    assert_eq!(start["home"], api);
    k.renderer.shutdown().await;
}

#[tokio::test]
async fn a_group_address_gets_the_groups_first_page() {
    let url = &format!("/?group={GROUP}");
    assert_eq!(
        DocumentRoute::from_uri(&url.parse().unwrap()),
        Some(DocumentRoute::Library {
            library: None,
            group: Some(GROUP),
            chip: LibraryChip::All
        })
    );
    let k = kids_group("document-group").await;
    let grid = api_json(
        &k.router,
        &format!("/api/library/series?group={GROUP}"),
        &k.cookie,
    )
    .await;
    assert_eq!(
        grid["series"].as_array().unwrap().len(),
        1,
        "the group holds Kids Book alone: {grid}"
    );
    let home = api_json(
        &k.router,
        &format!("/api/library/home?group={GROUP}"),
        &k.cookie,
    )
    .await;
    assert_ne!(
        home,
        api_json(&k.router, "/api/library/home", &k.cookie).await,
        "every library's home lists Manga Book too"
    );
    k.renderer.wait_until_ready().await;
    let grouped = seed(request(&k.router, get(url, &k.cookie)).await).await;
    assert_eq!(grouped["page"], "library");
    assert_eq!(grouped["url"], *url);
    assert_narrowing(&grouped, None, Some(GROUP));
    assert_eq!(
        grouped["status"]["arrangement"],
        json!([k.group, {"kind": "library", "id": k.nested.manga}]),
        "the saved group is read"
    );
    assert_eq!(grouped["grid"], grid);
    assert_eq!(grouped["home"], home);
}

#[tokio::test]
async fn a_series_first_page_under_a_group() {
    let k = kids_group("document-group-series").await;
    let kids = series_of(&k.nested.state, "kids-book-v01");
    let url = format!("/series/{kids}?group={GROUP}");
    assert_eq!(
        DocumentRoute::from_uri(&url.parse().unwrap()),
        Some(DocumentRoute::Series {
            id: kids,
            library: None,
            group: Some(GROUP),
        })
    );
    let api = api_json(
        &k.router,
        &format!("/api/library/series/{kids}?group={GROUP}"),
        &k.cookie,
    )
    .await;
    k.renderer.wait_until_ready().await;
    let start = seed(request(&k.router, get(&url, &k.cookie)).await).await;
    assert_eq!(start["page"], "series");
    assert_eq!(start["url"], url);
    assert_eq!(start["seriesId"], kids);
    assert_narrowing(&start, None, Some(GROUP));
    assert_eq!(start["series"], api);

    // Manga Book's page renders unnarrowed, and the group, which holds none
    // of it, refuses it as the API's 404 does.
    let manga = series_of(&k.nested.state, "manga-book-v01");
    k.renderer.wait_until_ready().await;
    seed(request(&k.router, get(&format!("/series/{manga}"), &k.cookie)).await).await;
    let outside = format!("/series/{manga}?group={GROUP}");
    assert_eq!(
        request(&k.router, get(&format!("/api/library{outside}"), &k.cookie))
            .await
            .status(),
        StatusCode::NOT_FOUND
    );
    k.renderer.wait_until_ready().await;
    assert_eq!(
        body_string(request(&k.router, get(&outside, &k.cookie)).await).await,
        INDEX
    );
}

#[tokio::test]
async fn a_group_and_a_library_together_get_the_plain_page() {
    let k = kids_group("document-group-and-library").await;
    let kids = series_of(&k.nested.state, "kids-book-v01");
    let manga = k.nested.manga;
    for url in [
        format!("/?group={GROUP}&library={manga}"),
        format!("/series/{kids}?library={manga}&group={GROUP}"),
    ] {
        assert_eq!(
            DocumentRoute::from_uri(&url.parse().unwrap()),
            None,
            "{url}"
        );
        k.renderer.wait_until_ready().await;
        assert_eq!(
            body_string(request(&k.router, get(&url, &k.cookie)).await).await,
            INDEX,
            "{url}"
        );
    }
}

#[tokio::test]
async fn a_group_the_caller_lacks_gets_the_plain_page() {
    const THEIRS: i64 = 7;
    let k = kids_group("document-group-lacking").await;
    let state = &k.nested.state;
    let reader = state
        .library
        .conn()
        .query_row("SELECT id FROM user WHERE name = 'manga'", [], |row| {
            row.get(0)
        })
        .unwrap();
    let theirs =
        json!({"kind": "group", "id": THEIRS, "name": "Theirs", "libraries": [k.nested.manga]});
    taiyaku_library::test_support::plant_arrangement(
        &state.library.conn(),
        reader,
        &json!({"revision": 1, "items": [theirs]}),
    );
    let at_theirs = format!("/?group={THEIRS}");
    k.renderer.wait_until_ready().await;
    let drawn =
        seed(request(&k.router, get(&at_theirs, &cookie(state, reader, "fresh"))).await).await;
    assert_eq!(drawn["group"], THEIRS, "its owner draws it");

    let kids = series_of(state, "kids-book-v01");
    for url in [
        "/?group=99".to_owned(),
        at_theirs,
        format!("/series/{kids}?group=99"),
        format!("/series/{kids}?group={THEIRS}"),
    ] {
        k.renderer.wait_until_ready().await;
        assert_eq!(
            body_string(request(&k.router, get(&url, &k.cookie)).await).await,
            INDEX,
            "{url}"
        );
    }
}

fn at_grid(state: &ServeState, action: impl FnOnce() + Send + 'static) {
    let mut action = Some(action);
    state
        .library
        .conn()
        .trace_v2(
            TraceEventCodes::SQLITE_TRACE_STMT,
            Some(move |event: TraceEvent<'_>| {
                if let TraceEvent::Stmt(_, sql) = event
                    && sql.starts_with("SELECT g.id, g.title, g.works")
                    && let Some(action) = action.take()
                {
                    action();
                }
            }),
        )
        .unwrap();
}

#[tokio::test]
async fn scan_completion_preserves_the_pre_grid_markers_and_updates_empty_display() {
    for populated in [false, true] {
        let (state, fixture) = if populated {
            let (_, state, fixture) = test_support::state_with_two_scanned_roots();
            (state, fixture)
        } else {
            let fixture = Fixture::new("document-empty-scan");
            let state = Arc::new(test_support::state(&fixture));
            let root = fixture.join("unscanned");
            fs::create_dir(&root).unwrap();
            scan::add_root(&state.library.conn(), &root).unwrap();
            (state, fixture)
        };
        let cookie = cookie(&state, 1, "fresh");
        let (router, _) = paired_app(&fixture, &state, SUCCESS).await;
        let roots = scan::roots(&state.library.conn()).unwrap();
        let job = scan_jobs::reserve(&state, &roots, std::time::Instant::now(), None).unwrap();
        *job.libraries.lock().unwrap() =
            scan_jobs::held_libraries(&state.library.conn(), &roots).unwrap();
        // The grid's first statement witnesses a synthetic scan completion.
        at_grid(&state, move || job.end(JobEnded::Finished));
        let start = seed(request(&router, get("/", &cookie)).await).await;
        assert_eq!(start["scans"]["ended"], 0);
        assert_eq!(
            start["scans"]["libraries"].as_array().unwrap().is_empty(),
            !populated
        );
        assert_eq!(
            start["grid"]["series"].as_array().unwrap().is_empty(),
            !populated
        );
        if !populated {
            assert_eq!(start["status"]["libraries"][0]["scanned"], false);
        }
        let poll = request(&router, get("/api/library/scans", &cookie)).await;
        let live: Value = serde_json::from_str(&body_string(poll).await).unwrap();
        assert_eq!(live["ended"], 1);
        assert_eq!(live["libraries"], json!([]));
    }
}

#[tokio::test]
async fn an_empty_document_draws_a_scan_that_starts_during_its_grid_read() {
    let fixture = Fixture::new("document-starting-scan");
    let state = Arc::new(test_support::state(&fixture));
    let root = fixture.join("unscanned");
    fs::create_dir(&root).unwrap();
    let roots = {
        let conn = state.library.conn();
        scan::add_root(&conn, &root).unwrap();
        conn.execute(
            "INSERT INTO user (id, name, password_hash, role, every_library)
             VALUES (2, 'reader', 'unused', 'user', 0)",
            [],
        )
        .unwrap();
        account::grant_library(&conn, 2, 1).unwrap();
        scan::roots(&conn).unwrap()
    };
    let cookie = cookie(&state, 2, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;

    let idle = seed(request(&router, get("/?library=1", &cookie)).await).await;
    assert_eq!(idle["grid"], json!({"series": [], "unfiled": []}));
    assert_eq!(idle["status"]["libraries"][0]["scanned"], false);
    assert_eq!(idle["scans"]["libraries"], json!([]));

    let scan_state = Arc::clone(&state);
    at_grid(&state, move || {
        let job = scan_jobs::reserve(&scan_state, &roots, std::time::Instant::now(), None).unwrap();
        *job.libraries.lock().unwrap() = vec![(1, "Granted".into()), (2, "Hidden".into())];
    });
    renderer.wait_until_ready().await;
    let start = seed(request(&router, get("/?library=1", &cookie)).await).await;
    assert_eq!(start["grid"], idle["grid"]);
    assert_eq!(start["scans"]["ended"], idle["scans"]["ended"]);
    assert_eq!(start["scans"]["written"], idle["scans"]["written"]);
    assert_eq!(
        start["scans"]["libraries"],
        json!([{"id": 1, "step": "waiting"}])
    );
    assert!(start["scans"].get("jobs").is_none());
}

#[tokio::test]
async fn timed_out_snapshot_keeps_its_slot_and_reissues_a_resolved_cookie() {
    let fixture = Fixture::new("document-timeout");
    let state = Arc::new(test_support::state(&fixture));
    let sliding = cookie(&state, 1, "slide");
    let fresh = cookie(&state, 1, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    let (entered, entering) = tokio::sync::oneshot::channel();
    let (release, released) = std::sync::mpsc::channel();
    at_grid(&state, move || {
        let _ = entered.send(());
        let _ = released.recv();
    });
    let first = {
        let router = router.clone();
        tokio::spawn(async move { request(&router, get("/", &sliding)).await })
    };
    tokio::time::timeout(Duration::from_secs(3), entering)
        .await
        .unwrap()
        .unwrap();
    let fallback = tokio::time::timeout(Duration::from_secs(5), first)
        .await
        .unwrap()
        .unwrap();
    assert!(fallback.headers().contains_key(header::SET_COOKIE));
    assert_eq!(body_string(fallback).await, INDEX);
    assert!(
        renderer.try_reserve().is_none(),
        "the blocking read still owns admission"
    );
    let next = tokio::time::timeout(Duration::from_secs(1), request(&router, get("/", &fresh)))
        .await
        .unwrap();
    assert_eq!(body_string(next).await, INDEX);

    let pid_file = fixture.join("dist-renderer/worker.mjs.pid");
    let pid = fs::read_to_string(&pid_file).unwrap();
    assert!(
        std::process::Command::new("/bin/kill")
            .args(["-KILL", pid.trim()])
            .status()
            .unwrap()
            .success()
    );
    renderer.wait_until_ready().await;
    assert_ne!(
        fs::read_to_string(pid_file).unwrap(),
        pid,
        "replacement handshook"
    );
    let after_restart =
        tokio::time::timeout(Duration::from_secs(1), request(&router, get("/", &fresh)))
            .await
            .expect("a new worker must not admit a read behind the still-blocked snapshot");
    assert_eq!(body_string(after_restart).await, INDEX);

    release.send(()).unwrap();
    let rendered = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let response = request(&router, get("/", &fresh)).await;
            if response.headers()[header::CACHE_CONTROL] == "private, no-store" {
                break response;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("the replacement can render when the snapshot releases admission");
    seed(rendered).await;
}

fn contract() -> Value {
    serde_json::from_str(ROUTES_CONTRACT).unwrap()
}

fn document_session_id(token: &str) -> String {
    let stored = credential::token_sha256(token);
    let reference =
        Sha256::digest([b"taiyaku:document-session-id:v1\0", stored.as_bytes()].concat());
    let hex: String = reference.iter().map(|byte| format!("{byte:02x}")).collect();
    format!("document-{hex}")
}

#[test]
fn document_route_parses_series_and_work_curation_uris() {
    use super::DocumentRoute;
    use axum::http::Uri;

    assert_eq!(
        DocumentRoute::from_uri(&"/series/12".parse::<Uri>().unwrap()),
        Some(DocumentRoute::Series {
            id: 12,
            library: None,
            group: None,
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/series/12?library=3".parse::<Uri>().unwrap()),
        Some(DocumentRoute::Series {
            id: 12,
            library: Some(3),
            group: None,
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/series/12?group=3".parse::<Uri>().unwrap()),
        Some(DocumentRoute::Series {
            id: 12,
            library: None,
            group: Some(3),
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/?group=9007199254740991".parse::<Uri>().unwrap()),
        Some(DocumentRoute::Library {
            library: None,
            group: Some(super::MAX_LIBRARY_ID),
            chip: super::LibraryChip::All,
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(
            &"/series/12?library=9007199254740991"
                .parse::<Uri>()
                .unwrap()
        ),
        Some(DocumentRoute::Series {
            id: 12,
            library: Some(super::MAX_LIBRARY_ID),
            group: None,
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/?library=9007199254740991".parse::<Uri>().unwrap()),
        Some(DocumentRoute::Library {
            library: Some(super::MAX_LIBRARY_ID),
            group: None,
            chip: super::LibraryChip::All,
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/series/12?library=3&edition=en".parse::<Uri>().unwrap()),
        Some(DocumentRoute::Series {
            id: 12,
            library: Some(3),
            group: None,
        })
    );
    for invalid in [
        "/series",
        "/series/",
        "/series/0",
        "/series/abc",
        "/series/12/extra",
        "/series/9007199254740992",
        "/series/12?library=0",
        "/series/12?library=03",
        "/series/12?library=abc",
        "/series/12?library=",
        "/series/12?group=0",
        "/series/12?group=03",
        "/series/12?group=abc",
        "/series/12?group=",
        "/?group=0",
        "/?group=03",
        "/?group=abc",
        "/?group=",
    ] {
        assert_eq!(
            DocumentRoute::from_uri(&invalid.parse::<Uri>().unwrap()),
            None,
            "{invalid}"
        );
    }

    assert_eq!(
        DocumentRoute::from_uri(&"/works/frieren-v01".parse::<Uri>().unwrap()),
        Some(DocumentRoute::WorkCuration {
            slug: "frieren-v01".to_owned(),
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/works/frieren%20v01".parse::<Uri>().unwrap()),
        Some(DocumentRoute::WorkCuration {
            slug: "frieren v01".to_owned(),
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/works/bisque%20%E2%99%A1".parse::<Uri>().unwrap()),
        Some(DocumentRoute::WorkCuration {
            slug: "bisque ♡".to_owned(),
        })
    );
    assert_eq!(
        DocumentRoute::from_uri(&"/works/a%2Fb".parse::<Uri>().unwrap()),
        Some(DocumentRoute::WorkCuration {
            slug: "a/b".to_owned(),
        })
    );
    for invalid in [
        "/works",
        "/works/",
        "/works/a/b",
        "/works/bad%zz",
        "/works/%FF",
    ] {
        assert_eq!(
            DocumentRoute::from_uri(&invalid.parse::<Uri>().unwrap()),
            None,
            "{invalid}"
        );
    }
}

#[test]
fn document_routes_match_contract() {
    let contract = contract();
    let ssr = contract["ssr"].as_array().unwrap();
    assert_eq!(ssr.len(), 11);
    for entry in ssr {
        let path = entry["path"]
            .as_str()
            .unwrap()
            .replace(":id", "1")
            .replace(":slug", "work-1");
        let uri: axum::http::Uri = path.parse().unwrap();
        let route = super::DocumentRoute::from_uri(&uri)
            .unwrap_or_else(|| panic!("expected SSR route for {path}"));
        assert_eq!(route.css_route(), entry["id"].as_str().unwrap(), "{path}");
        assert_eq!(
            route.is_admin_only(),
            entry["adminOnly"].as_bool().unwrap(),
            "{path}"
        );
    }
    let client_only = contract["clientOnly"].as_array().unwrap();
    assert_eq!(client_only.len(), 10);
    for entry in client_only {
        let path = entry["path"]
            .as_str()
            .unwrap()
            .replace(":work", "1")
            .replace('*', "extra");
        let uri: axum::http::Uri = path.parse().unwrap();
        assert_eq!(super::DocumentRoute::from_uri(&uri), None, "{path}");
    }
}

#[tokio::test]
async fn series_document_renders_matching_api_and_respects_library_and_grants() {
    let (_, state, fixture, ids) = test_support::router_over_a_series_in_two_libraries();
    let reader_id = {
        let conn = state.library.conn();
        let uid = account::add(&conn, "manga-reader", "reader pass", "user").unwrap();
        account::grant_library(&conn, uid, ids.manga).unwrap();
        uid
    };
    let admin = cookie(&state, 1, "fresh");
    let reader = cookie(&state, reader_id, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;

    let all_url = format!("/series/{}", ids.series);
    let kids_url = format!("/series/{}?library={}", ids.series, ids.kids);
    let manga_url = format!("/series/{}?library={}", ids.series, ids.manga);

    // Admin sees all 5 works across both libraries, plus custom_cover flag.
    renderer.wait_until_ready().await;
    let admin_start = seed(request(&router, get(&all_url, &admin)).await).await;
    assert_eq!(admin_start["page"], "series");
    assert_eq!(admin_start["url"], all_url);
    assert_eq!(admin_start["seriesId"], ids.series);
    assert_narrowing(&admin_start, None, None);
    assert_eq!(admin_start["series"]["works"].as_array().unwrap().len(), 5);
    assert_eq!(admin_start["series"]["series"]["custom_cover"], false);
    let api_admin: Value = serde_json::from_str(
        &body_string(
            request(
                &router,
                get(&format!("/api/library/series/{}", ids.series), &admin),
            )
            .await,
        )
        .await,
    )
    .unwrap();
    assert_eq!(admin_start["series"], api_admin);

    // Admin narrowed to Kids sees only the 1 work in Kids.
    renderer.wait_until_ready().await;
    let kids_start = seed(request(&router, get(&kids_url, &admin)).await).await;
    assert_eq!(kids_start["page"], "series");
    assert_eq!(kids_start["url"], kids_url);
    assert_eq!(kids_start["seriesId"], ids.series);
    assert_narrowing(&kids_start, Some(ids.kids), None);
    assert_eq!(kids_start["series"]["works"].as_array().unwrap().len(), 1);
    let api_kids: Value = serde_json::from_str(
        &body_string(
            request(
                &router,
                get(
                    &format!("/api/library/series/{}?library={}", ids.series, ids.kids),
                    &admin,
                ),
            )
            .await,
        )
        .await,
    )
    .unwrap();
    assert_eq!(kids_start["series"], api_kids);

    // Reader granted Manga alone sees 4 works and omits custom_cover.
    renderer.wait_until_ready().await;
    let reader_start = seed(request(&router, get(&manga_url, &reader)).await).await;
    assert_eq!(reader_start["page"], "series");
    assert_eq!(reader_start["seriesId"], ids.series);
    assert_eq!(reader_start["library"], ids.manga);
    assert_eq!(reader_start["series"]["works"].as_array().unwrap().len(), 4);
    assert!(
        reader_start["series"]["series"]
            .get("custom_cover")
            .is_none()
    );

    // Reader asking for withheld Kids library, missing series, or invalid id falls back to SPA shell.
    for fallback_url in [
        kids_url,
        "/series/99999".to_owned(),
        "/series/abc".to_owned(),
        format!("/series/{}?library=0", ids.series),
    ] {
        renderer.wait_until_ready().await;
        assert_eq!(
            body_string(request(&router, get(&fallback_url, &reader)).await).await,
            INDEX,
            "{fallback_url}"
        );
    }
    renderer.shutdown().await;
}

#[tokio::test]
async fn work_curation_document_is_admin_only_and_falls_back_cleanly() {
    let (_, state, fixture) =
        test_support::router_over_two_scanned_volumes_with_a_non_ascii_title();
    let reader_id = account::add(&state.library.conn(), "viewer", "viewer pass", "user").unwrap();
    let admin = cookie(&state, 1, "fresh");
    let reader = cookie(&state, reader_id, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;

    let decoded_slug = "kabushikigaisha-magi-lumière-v01";
    let encoded_slug = "kabushikigaisha-magi-lumi%C3%A8re-v01";
    let url = format!("/works/{encoded_slug}");

    // Non-admin reader, API key, anonymous, and missing slug all fall back to SPA shell.
    let mut device = raw_get(&url, &display_cookie(&display()));
    device.headers_mut().insert(
        header::AUTHORIZATION,
        test_support::fixture_authorization().parse().unwrap(),
    );
    for (label, req) in [
        ("reader", get(&url, &reader)),
        ("api-key", device),
        ("anonymous", raw_get(&url, &display_cookie(&display()))),
        ("missing", get("/works/no-such-work", &admin)),
    ] {
        renderer.wait_until_ready().await;
        let html = body_string(request(&router, req).await).await;
        assert_eq!(
            html, INDEX,
            "{label} must receive SPA fallback, not SSR seed"
        );
    }

    // Admin browser session receives `page: "workCuration"` with decoded slug & curation matching API.
    renderer.wait_until_ready().await;
    let start = seed(request(&router, get(&url, &admin)).await).await;
    assert_eq!(start["page"], "workCuration");
    assert_eq!(start["url"], url);
    assert_eq!(start["slug"], decoded_slug);
    assert_eq!(start["account"]["admin"], true);
    let api_curation: Value = serde_json::from_str(
        &body_string(
            request(
                &router,
                get(
                    &format!("/api/library/works/{encoded_slug}/curation"),
                    &admin,
                ),
            )
            .await,
        )
        .await,
    )
    .unwrap();
    assert_eq!(start["curation"], api_curation);
    assert!(start["scans"].is_object());
    renderer.shutdown().await;
}

#[tokio::test]
async fn all_admin_only_routes_fall_back_for_readers_and_device_credentials() {
    let fixture = Fixture::new("document-admin-only");
    let state = Arc::new(test_support::state(&fixture));
    let reader_id = {
        let conn = state.library.conn();
        account::add(&conn, "reader", "test password", "user").unwrap()
    };
    let reader = cookie(&state, reader_id, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    let contract = contract();
    for entry in contract["ssr"].as_array().unwrap() {
        if entry["adminOnly"] != true {
            continue;
        }
        let path = entry["path"].as_str().unwrap().replace(":slug", "work-1");
        let mut device = raw_get(&path, &display_cookie(&display()));
        device.headers_mut().insert(
            header::AUTHORIZATION,
            test_support::fixture_authorization().parse().unwrap(),
        );
        for req in [
            get(&path, &reader),
            device,
            raw_get(&path, &display_cookie(&display())),
        ] {
            assert_eq!(
                body_string(request(&router, req).await).await,
                INDEX,
                "{path}"
            );
        }
    }
    renderer.shutdown().await;
}

#[tokio::test]
async fn renders_series_and_respects_layout_for_work_title_fonts() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    let (series_a, series_b, work_a, reader_id) = {
        let conn = state.library.conn();
        let series_a: i64 = conn
            .query_row(
                "SELECT id FROM series WHERE id = (SELECT series_id FROM series_title WHERE title = 'Series A')",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let series_b: i64 = conn
            .query_row(
                "SELECT id FROM series WHERE id = (SELECT series_id FROM series_title WHERE title = 'Series B')",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let work_a: i64 = conn
            .query_row(
                "SELECT id FROM work WHERE series_id = ?1 LIMIT 1",
                [series_a],
                |row| row.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE series_title SET title = 'Series A Я' WHERE series_id = ?1",
            [series_a],
        )
        .unwrap();
        conn.execute("UPDATE work SET title = 'Work 雨' WHERE id = ?1", [work_a])
            .unwrap();
        let reader_id = account::add(&conn, "reader", "test password", "user").unwrap();
        account::grant_library(&conn, reader_id, 1).unwrap();
        (series_a, series_b, work_a, reader_id)
    };
    let admin = cookie(&state, 1, "fresh");
    let reader = cookie(&state, reader_id, "fresh");
    let (router, renderer, files) =
        paired_title_app(&fixture, &state, SUCCESS, &["U+042F", "U+96E8"], 0).await;

    for path in [
        "/series/999".to_owned(),
        "/series/0".to_owned(),
        "/series/01".to_owned(),
        format!("/series/{series_a}?library=bad"),
        format!("/series/{series_a}/extra"),
    ] {
        assert_eq!(
            body_string(request(&router, get(&path, &admin)).await).await,
            INDEX,
            "{path}"
        );
    }
    assert_eq!(
        body_string(request(&router, get(&format!("/series/{series_b}"), &reader)).await).await,
        INDEX,
        "a series hidden by a library grant must fall back"
    );

    let scoped_url = format!("/series/{series_a}?library=1&edition=EN");
    renderer.wait_until_ready().await;
    let admin_html = body_string(request(&router, get(&scoped_url, &admin)).await).await;
    assert!(admin_html.contains(&files[0]), "series title font in grid");
    assert!(admin_html.contains(&files[1]), "work title font in grid");
    let (_, tail) = admin_html
        .split_once(r#"<script id="document-start" type="application/json">"#)
        .unwrap();
    let admin_start: Value = serde_json::from_str(tail.split_once("</script>").unwrap().0).unwrap();
    let api_scoped: Value = serde_json::from_str(
        &body_string(
            request(
                &router,
                get(&format!("/api/library/series/{series_a}?library=1"), &admin),
            )
            .await,
        )
        .await,
    )
    .unwrap();
    assert_eq!(admin_start["page"], "series");
    assert_eq!(admin_start["seriesId"], series_a);
    assert_eq!(admin_start["library"], 1);
    assert_eq!(admin_start["url"], scoped_url);
    assert_eq!(admin_start["series"], api_scoped);
    assert!(admin_start.get("openProposals").is_some());
    assert!(admin_start.get("scans").is_some());

    let mut table = display();
    table["layout"] = json!("table");
    renderer.wait_until_ready().await;
    let table_html = body_string(
        request(
            &router,
            raw_get(
                &format!("/series/{series_a}"),
                &format!("{reader}; {}", display_cookie(&table)),
            ),
        )
        .await,
    )
    .await;
    assert!(table_html.contains(&files[0]), "series title font in table");
    assert!(
        !table_html.contains(&files[1]),
        "work-only font omitted in table"
    );
    let (_, tail) = table_html
        .split_once(r#"<script id="document-start" type="application/json">"#)
        .unwrap();
    let reader_start: Value =
        serde_json::from_str(tail.split_once("</script>").unwrap().0).unwrap();
    assert_eq!(reader_start["library"], Value::Null);
    assert!(reader_start.get("openProposals").is_none());
    assert!(reader_start.get("scans").is_none());
    assert_eq!(reader_start["series"]["works"][0]["id"], work_a);
    renderer.shutdown().await;
}

#[tokio::test]
async fn renders_proposals_and_about_documents() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    let reader_id = {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO proposal (kind, subject_id, target_id, score, reason, state)
             VALUES ('same-series', 1, 2, 1.5, 'open match', 'open')",
            [],
        )
        .unwrap();
        account::add(&conn, "reader", "test password", "user").unwrap()
    };
    let admin = cookie(&state, 1, "fresh");
    let reader = cookie(&state, reader_id, "fresh");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;

    let proposals = rendered_seed(
        request(&router, get("/proposals", &admin)).await,
        CONFIG_CSS,
    )
    .await;
    let api_proposals: Value = serde_json::from_str(
        &body_string(
            request(
                &router,
                get("/api/library/proposals?state=open&min_score=1", &admin),
            )
            .await,
        )
        .await,
    )
    .unwrap();
    assert_eq!(proposals["page"], "proposals");
    assert_eq!(proposals["url"], "/proposals");
    assert_eq!(proposals["proposals"], api_proposals);
    assert!(proposals.get("scans").is_some());
    assert!(
        proposals.get("openProposals").is_none(),
        "proposals route must omit duplicate openProposals"
    );

    renderer.wait_until_ready().await;
    let reader_about =
        rendered_seed(request(&router, get("/about", &reader)).await, ACCOUNT_CSS).await;
    assert_eq!(reader_about["page"], "about");
    assert_eq!(reader_about["url"], "/about");
    assert_eq!(reader_about["catalogOrigin"], "http://books.example:8080");
    assert!(reader_about.get("scans").is_none());
    assert!(reader_about.get("openProposals").is_none());

    renderer.wait_until_ready().await;
    let admin_about =
        rendered_seed(request(&router, get("/about", &admin)).await, ACCOUNT_CSS).await;
    assert_eq!(admin_about["page"], "about");
    assert!(admin_about.get("scans").is_some());
    assert!(admin_about.get("openProposals").is_some());
    renderer.shutdown().await;
}

#[tokio::test]
async fn renders_config_rules_users_backup_and_split_editions() {
    let (_base_router, state, fixture) = test_support::router_over_a_file_backed_library();
    let second_token = credential::mint_token();
    let expired_token = credential::mint_token();
    let admin_token = credential::mint_token();
    let (second_id, second_key) = {
        let conn = state.library.conn();
        let db = state.library.path().unwrap().to_path_buf();
        taiyaku_library::backup::take_named(
            &conn,
            &taiyaku_library::backup::directory_for(&db),
            "library-20261110T120000Z-before-v19.db",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series, note)
             VALUES (1, 'prefix', 'Scanned/', 'path', 'Scanned', 'fixture rule')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO proposal (kind, subject_id, target_id, score, reason, state)
             VALUES ('same-series', 1, 1, 1.5, 'open fixture', 'open'),
                    ('align', 1, NULL, 1.0, 'accepted fixture', 'accepted')",
            [],
        )
        .unwrap();
        let second_id = account::add(&conn, "second", "test password", "user").unwrap();
        let second_key = account::create_key(&conn, second_id, "Second key").unwrap();
        account::open_session(&conn, 1, &admin_token, Some("Admin browser"), None).unwrap();
        account::open_session(
            &conn,
            second_id,
            &second_token,
            Some("Second browser"),
            None,
        )
        .unwrap();
        account::open_session(
            &conn,
            second_id,
            &expired_token,
            Some("Expired browser"),
            None,
        )
        .unwrap();
        conn.execute(
            "UPDATE session SET expires = datetime('now', '-1 day') WHERE token_sha256 = ?1",
            [credential::token_sha256(&expired_token)],
        )
        .unwrap();
        (second_id, second_key)
    };
    let admin = format!("{}={admin_token}", crate::session::COOKIE_NAME);
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;

    let rules_start = rendered_seed(
        request(&router, get("/config/rules", &admin)).await,
        CONFIG_CSS,
    )
    .await;
    assert_eq!(rules_start["page"], "configRules");
    for (path, field) in [
        ("/api/library/rules", "rules"),
        ("/api/library/roots", "roots"),
        ("/api/library/proposals?state=accepted", "acceptedProposals"),
        (
            "/api/library/proposals?state=open&min_score=1",
            "openProposals",
        ),
    ] {
        let answer: Value =
            serde_json::from_str(&body_string(request(&router, get(path, &admin)).await).await)
                .unwrap();
        assert_eq!(rules_start[field], answer, "{path}");
    }
    assert!(rules_start.get("scans").is_some());

    renderer.wait_until_ready().await;
    let users_response = request(&router, get("/config/users", &admin)).await;
    assert_eq!(users_response.status(), StatusCode::OK);
    let users_html = body_string(users_response).await;
    let stored_hashes: Vec<String> = {
        let conn = state.library.conn();
        let mut stmt = conn.prepare("SELECT token_sha256 FROM session").unwrap();
        stmt.query_map([], |row| row.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert!(stored_hashes.len() >= 3);
    for secret in [&admin_token, &second_token, &expired_token, &second_key] {
        assert!(!users_html.contains(secret));
        assert!(!users_html.contains(&credential::token_sha256(secret)));
    }
    for hash in &stored_hashes {
        assert!(!users_html.contains(hash));
    }
    assert!(!users_html.contains("Expired browser"));
    let (_, tail) = users_html
        .split_once(r#"<script id="document-start" type="application/json">"#)
        .unwrap();
    let users_json = tail.split_once("</script>").unwrap().0;
    for secret in [&admin_token, &second_token, &expired_token, &second_key] {
        assert!(!users_json.contains(secret));
        assert!(!users_json.contains(&credential::token_sha256(secret)));
    }
    for hash in &stored_hashes {
        assert!(!users_json.contains(hash));
    }
    let users_start: Value = serde_json::from_str(users_json).unwrap();
    assert_eq!(users_start["page"], "configUsers");
    assert!(users_start.get("openProposals").is_some());
    assert!(users_start.get("scans").is_some());
    let api_libs: Value = serde_json::from_str(
        &body_string(request(&router, get("/api/library/libraries", &admin)).await).await,
    )
    .unwrap();
    assert_eq!(users_start["libraries"], api_libs["libraries"]);
    let users = users_start["users"]["users"].as_array().unwrap();
    let admin_user = users.iter().find(|u| u["id"] == 1).unwrap();
    let admin_sessions = admin_user["sessions"].as_array().unwrap();
    let current_sessions: Vec<_> = admin_sessions
        .iter()
        .filter(|s| s["current"] == true)
        .collect();
    assert_eq!(current_sessions.len(), 1);
    assert_eq!(current_sessions[0]["user_agent"], "Admin browser");
    assert_eq!(current_sessions[0]["id"], document_session_id(&admin_token));
    let second_user = users.iter().find(|u| u["id"] == second_id).unwrap();
    assert_eq!(second_user["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(
        second_user["sessions"][0]["id"],
        document_session_id(&second_token)
    );
    assert_eq!(second_user["sessions"][0]["current"], false);

    renderer.wait_until_ready().await;
    let backup_start = rendered_seed(
        request(&router, get("/config/backup", &admin)).await,
        CONFIG_CSS,
    )
    .await;
    let api_backups: Value = serde_json::from_str(
        &body_string(request(&router, get("/api/library/backups", &admin)).await).await,
    )
    .unwrap();
    assert_eq!(backup_start["page"], "configBackup");
    assert_eq!(backup_start["backups"], api_backups);
    assert_eq!(
        backup_start["backups"]["backups"].as_array().unwrap().len(),
        1
    );
    assert!(backup_start.get("openProposals").is_some());
    assert!(backup_start.get("scans").is_some());

    renderer.wait_until_ready().await;
    let split_start = rendered_seed(
        request(&router, get("/config/split-editions", &admin)).await,
        CONFIG_CSS,
    )
    .await;
    let api_split: Value = serde_json::from_str(
        &body_string(request(&router, get("/api/library/split-editions", &admin)).await).await,
    )
    .unwrap();
    assert_eq!(split_start["page"], "configSplitEditions");
    assert_eq!(split_start["splitEditions"], api_split);
    assert!(split_start.get("openProposals").is_some());
    assert!(split_start.get("scans").is_some());
    renderer.shutdown().await;

    let mem_fixture = Fixture::new("document-backup-memory");
    let mem_state = Arc::new(test_support::state(&mem_fixture));
    let mem_admin = cookie(&mem_state, 1, "fresh");
    let (mem_router, mem_renderer) = paired_app(&mem_fixture, &mem_state, SUCCESS).await;
    assert_eq!(
        body_string(request(&mem_router, get("/config/backup", &mem_admin)).await).await,
        INDEX,
        "in-memory DB has no backup directory"
    );
    mem_renderer.shutdown().await;
}

/// `session::tests::two_visitors_do_not_meet` over the pages this server
/// renders: Home's and a series' first paint hold nothing of another visitor's.
#[tokio::test]
async fn two_visitors_do_not_meet_in_a_rendered_page() {
    let (_, state, fixture, [read, _, other]) =
        test_support::router_over_a_live_library_of_two_directories();
    let state = test_support::started_again(state, true);
    let visitor = || {
        let token = credential::mint_token();
        let opened = account::open_visit(
            &state.library.conn(),
            state.library.progress_order(),
            &token,
            None,
            None,
            account::VISITORS_AT_MOST,
        );
        assert_eq!(opened, Ok(account::Visit::Opened));
        format!("{}={token}", crate::session::COOKIE_NAME)
    };
    let (first, second) = (visitor(), visitor());
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;
    let pages = [
        "/".to_owned(),
        format!("/series/{}", series_of(&state, &read)),
    ];
    let mut before = Vec::new();
    for page in &pages {
        renderer.wait_until_ready().await;
        before.push(seed(request(&router, get(page, &second)).await).await);
    }

    test_support::reads_as(&router, &state, &first, &read, &other).await;

    for (page, before) in pages.iter().zip(before) {
        renderer.wait_until_ready().await;
        let own = seed(request(&router, get(page, &first)).await).await;
        assert_ne!(
            own["account"]["user_id"], before["account"]["user_id"],
            "two visitors are two accounts"
        );
        let shown = if page == "/" { "home" } else { "series" };
        assert_ne!(
            own[shown], before[shown],
            "{page} shows its own visitor nothing, so it proves nothing"
        );
        renderer.wait_until_ready().await;
        assert_eq!(
            seed(request(&router, get(page, &second)).await).await,
            before,
            "{page}"
        );
    }
    renderer.shutdown().await;
}

/// `session::tests::a_demos_shared_login_sees_and_ends_its_own_session_alone` over
/// the Account page this server renders, and the same of its keys.
#[tokio::test]
async fn a_shared_logins_account_page_holds_nothing_of_who_else_uses_it() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    let state = test_support::started_again(state, true);
    let token = {
        let conn = state.library.conn();
        let id = account::add(&conn, "shared", "test password", "user").unwrap();
        account::create_key(&conn, id, "Another phone").unwrap();
        let token = credential::mint_token();
        for (token, browser) in [
            (token.as_str(), "This browser"),
            (&credential::mint_token(), "Another browser"),
        ] {
            account::open_session(&conn, id, token, Some(browser), None).unwrap();
        }
        token
    };
    let shared = format!("{}={token}", crate::session::COOKIE_NAME);
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;

    renderer.wait_until_ready().await;
    let response = request(&router, get("/account", &shared)).await;
    let start = rendered_seed(response, ACCOUNT_CSS).await;

    assert_eq!(start["account"]["shared_login"], true);
    assert_eq!(start["keys"], json!([]));
    let sessions = start["sessions"].as_array().unwrap();
    assert_eq!(sessions.len(), 1, "{sessions:?}");
    assert_eq!(sessions[0]["user_agent"], "This browser");
    renderer.shutdown().await;
}

/// `session::tests::without_the_flag_a_visitors_session_is_no_session` for the
/// pages this server renders, which resolve the session apart from the guard.
#[tokio::test]
async fn without_the_flag_no_page_is_rendered_for_a_visitor() {
    let (_, state, fixture) = test_support::state_with_two_scanned_roots();
    let state = test_support::started_again(state, false);
    let token = credential::mint_token();
    let opened = account::open_visit(
        &state.library.conn(),
        state.library.progress_order(),
        &token,
        None,
        None,
        account::VISITORS_AT_MOST,
    );
    assert_eq!(opened, Ok(account::Visit::Opened));
    let visitor = format!("{}={token}", crate::session::COOKIE_NAME);
    let admin = cookie(&state, 1, "admin");
    let (router, renderer) = paired_app(&fixture, &state, SUCCESS).await;

    renderer.wait_until_ready().await;
    let shown = request(&router, get("/", &visitor)).await;
    assert_eq!(
        body_string(shown).await,
        INDEX,
        "the app, with nothing in it"
    );
    renderer.wait_until_ready().await;
    let own = seed(request(&router, get("/", &admin)).await).await;
    assert_eq!(own["account"]["user_id"], 1, "an ordinary account");
    renderer.shutdown().await;
}
