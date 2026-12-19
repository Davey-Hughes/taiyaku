use super::*;
use serde_json::json;
use std::fs;
use taiyaku_read::test_support::TempDir;

const INDEX: &str = "<!DOCTYPE html><link rel=\"stylesheet\" href=\"/assets/Account-Bpq31sd9.css\"><div id=\"root\"></div>";
const BUILD_ID: &str = "8ef0b5800d6e2ba6efc2e0429c50903674c0d74ae6dd63deec87c44c95bbbfa4";
const CSS: &str = "assets/Account-Bpq31sd9.css";
const FIRST_CSS: &str = "assets/first-paint-5de625c3.css";
const ROUTES_CONTRACT: &str = include_str!("../../../../docs/contracts/document-routes.json");
const GUARDED_THEME: &str = include_str!("../../../../web/public/theme.js");

fn contract_route_ids() -> Vec<String> {
    let contract: serde_json::Value = serde_json::from_str(ROUTES_CONTRACT).unwrap();
    contract["ssr"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| entry["id"].as_str().unwrap().to_owned())
        .collect()
}

struct Fixture {
    web: PathBuf,
    worker: PathBuf,
    metadata: PathBuf,
    _temp: TempDir,
}

impl Fixture {
    fn new() -> Self {
        let temp = TempDir::new("web-renderer");
        let web = temp.join("site");
        let renderer = temp.join("site-renderer");
        fs::create_dir_all(web.join("assets")).unwrap();
        fs::create_dir(&renderer).unwrap();
        fs::write(web.join("index.html"), INDEX).unwrap();
        fs::write(web.join("theme.js"), GUARDED_THEME).unwrap();
        fs::write(web.join(CSS), b"body {}").unwrap();
        fs::write(web.join(FIRST_CSS), b"body { color: red; }").unwrap();
        let fixture = Self {
            web,
            worker: renderer.join("worker.mjs"),
            metadata: renderer.join("pair.json"),
            _temp: temp,
        };
        fs::write(&fixture.worker, b"").unwrap();
        fixture.pair(3, CSS);
        fixture
    }

    fn pair(&self, version: u32, css: &str) {
        let mut routes = serde_json::Map::new();
        for id in contract_route_ids() {
            let value = if id == "account" {
                json!([css])
            } else {
                json!([])
            };
            routes.insert(id, value);
        }
        fs::write(
            &self.metadata,
            json!({
                "version": version,
                "buildId": BUILD_ID,
                "css": routes,
                "historyGuard": { "version": 1, "themeSha256": digest(GUARDED_THEME.as_bytes()) },
                "firstCss": { "original": CSS, "overlay": FIRST_CSS },
                "titleFaces": [],
                "titleCoverage": [],
            })
            .to_string(),
        )
        .unwrap();
    }

    #[cfg(unix)]
    fn start(&self, script: &str) -> WebRenderer {
        fs::write(
            &self.worker,
            format!(
                r#"read_seed() {{
                     IFS= read -r input || return
                     id=${{input#'{{"id":"'}}
                     id=${{id%%'"'*}}
                   }}
                   printf '%s\n' '{{"version":3,"buildId":"{BUILD_ID}"}}'
                   {script}"#,
            ),
        )
        .unwrap();
        WebRenderer::start(Pair::discover(&self.web).unwrap(), PathBuf::from("/bin/sh"))
    }
}

#[test]
fn routes_match_document_routes_contract() {
    let expected = contract_route_ids();
    assert_eq!(ROUTES.as_slice(), expected.as_slice());
}

#[tokio::test]
async fn validates_paired_artifacts() {
    let fixture = Fixture::new();
    let pair = Pair::discover(&fixture.web).unwrap();
    let expected = format!(
        r#"<!DOCTYPE html><link rel="stylesheet" href="/{CSS}"><link rel="stylesheet" href="/{FIRST_CSS}"><div id="root"></div>"#
    );
    assert_eq!(pair.template, expected);
    assert_eq!(pair.css["account"], [CSS]);
    fs::write(fixture.web.join("index.html"), "new build").unwrap();
    assert!(WebRenderer::discover(&fixture.web).is_none());
    fs::write(fixture.web.join("index.html"), INDEX).unwrap();
    let theme = fixture.web.join("theme.js");
    fs::remove_file(&theme).unwrap();
    assert!(Pair::discover(&fixture.web).is_none());
    fs::write(theme, GUARDED_THEME).unwrap();
    let mut metadata: serde_json::Value =
        serde_json::from_slice(&fs::read(&fixture.metadata).unwrap()).unwrap();
    metadata["firstCss"] = json!({"original": CSS, "file": FIRST_CSS});
    fs::write(&fixture.metadata, serde_json::to_vec(&metadata).unwrap()).unwrap();
    assert!(Pair::discover(&fixture.web).is_none());
    fixture.pair(1, CSS);
    assert!(WebRenderer::discover(&fixture.web).is_none());
    fixture.pair(2, CSS);
    assert!(WebRenderer::discover(&fixture.web).is_none());
    fixture.pair(3, CSS);
    fs::write(fixture.web.join(FIRST_CSS), "different CSS").unwrap();
    assert!(Pair::discover(&fixture.web).is_none());
    fs::write(fixture.web.join(FIRST_CSS), "body { color: red; }").unwrap();
    fs::remove_file(&fixture.worker).unwrap();
    assert!(WebRenderer::discover(&fixture.web).is_none());
    fs::remove_file(&fixture.metadata).unwrap();
    fs::write(&fixture.worker, b"").unwrap();
    assert!(WebRenderer::discover(&fixture.web).is_none());
}

#[test]
fn requires_supported_history_guard_and_matching_theme_bytes() {
    let fixture = Fixture::new();
    let theme = fixture.web.join("theme.js");
    let mut pair: serde_json::Value =
        serde_json::from_slice(&fs::read(&fixture.metadata).unwrap()).unwrap();
    pair.as_object_mut().unwrap().remove("historyGuard");
    fs::write(&fixture.metadata, pair.to_string()).unwrap();
    fs::write(&theme, "window.fixtureTheme = 1;").unwrap();
    assert!(
        Pair::discover(&fixture.web).is_none(),
        "an old V2 pair may serve an unguarded script"
    );

    let sha = digest(GUARDED_THEME.as_bytes());
    pair["historyGuard"] = json!({"version": 1, "themeSha256": sha});
    fs::write(&fixture.metadata, pair.to_string()).unwrap();
    assert!(
        Pair::discover(&fixture.web).is_none(),
        "a declaration cannot authorize different script bytes"
    );

    fs::write(&theme, GUARDED_THEME).unwrap();
    pair["historyGuard"]["version"] = json!(2);
    fs::write(&fixture.metadata, pair.to_string()).unwrap();
    assert!(
        Pair::discover(&fixture.web).is_none(),
        "an unsupported guard version must fall back"
    );

    pair["historyGuard"]["version"] = json!(1);
    fs::write(&fixture.metadata, pair.to_string()).unwrap();
    assert_eq!(Pair::discover(&fixture.web).unwrap().theme_version, sha);
}

#[test]
fn requires_css_metadata_for_each_route() {
    let fixture = Fixture::new();
    let complete: serde_json::Value =
        serde_json::from_slice(&fs::read(&fixture.metadata).unwrap()).unwrap();
    for route in contract_route_ids() {
        let mut incomplete = complete.clone();
        incomplete["css"].as_object_mut().unwrap().remove(&route);
        fs::write(&fixture.metadata, incomplete.to_string()).unwrap();
        assert!(Pair::discover(&fixture.web).is_none(), "missing {route}");
    }
}

#[tokio::test(start_paused = true)]
async fn completion_at_deadline_rejects_decoded_html_and_retires_worker() {
    let (reply, mut receive) = oneshot::channel();
    let reusable = finish_job(
        reply,
        Ok(RenderedDocument {
            html: "finished".into(),
            title_order: None,
        }),
        Instant::now(),
    );
    assert_eq!(receive.try_recv().unwrap(), Err(RenderError::Timeout));
    assert!(!reusable);
}

#[test]
fn rejects_unsafe_or_missing_stylesheets() {
    let fixture = Fixture::new();
    for path in [
        "/assets/x-Bpq31sd9.css",
        "assets/../x-Bpq31sd9.css",
        "assets/../assets/Account-Bpq31sd9.css",
        "assets%2fAccount-Bpq31sd9.css",
        "assets\\Account-Bpq31sd9.css",
        "https://example.com/x-Bpq31sd9.css",
        "assets/Account-Bpq31sd9.css?x",
        "assets/Account-Bpq31sd9.css\"",
        "assets/missing-Bpq31sd9.css",
    ] {
        fixture.pair(3, path);
        assert!(Pair::discover(&fixture.web).is_none(), "{path}");
    }
    fixture.pair(3, CSS);
    #[cfg(unix)]
    {
        fs::remove_file(fixture.web.join(CSS)).unwrap();
        std::os::unix::fs::symlink(&fixture.worker, fixture.web.join(CSS)).unwrap();
        assert!(Pair::discover(&fixture.web).is_none());
    }
}

#[test]
fn rejects_pair_without_title_glyph_coverage() {
    let fixture = Fixture::new();
    let mut metadata: serde_json::Value =
        serde_json::from_slice(&fs::read(&fixture.metadata).unwrap()).unwrap();
    metadata.as_object_mut().unwrap().remove("titleCoverage");
    fs::write(&fixture.metadata, metadata.to_string()).unwrap();
    assert!(Pair::discover(&fixture.web).is_none());
}

#[test]
fn title_face_metadata_must_match_the_packaged_declaration_and_asset() {
    let fixture = Fixture::new();
    let original = r#"@font-face{font-family:Shippori Mincho B1;font-style:normal;font-weight:600;src:url(/assets/shippori-mincho-b1-108-600-normal-AbCd1234.woff2)format("woff2");unicode-range:U+591C}"#;
    let contents = original.replace(
        "url(/assets/shippori-mincho-b1-108-600-normal-AbCd1234.woff2)",
        "url(data:font/woff2;base64,d09GMgAAAA==)",
    );
    fs::write(fixture.web.join(CSS), original).unwrap();
    fs::write(
        fixture
            .web
            .join("assets/shippori-mincho-b1-108-600-normal-AbCd1234.woff2"),
        b"wOF2\0\0\0",
    )
    .unwrap();
    let file = format!(
        "assets/title-face-{}.css",
        &digest(contents.as_bytes())[..8]
    );
    fs::write(fixture.web.join(&file), &contents).unwrap();
    let mut metadata: serde_json::Value =
        serde_json::from_slice(&fs::read(&fixture.metadata).unwrap()).unwrap();
    let face = json!({"file": file, "bytes": contents.len(), "ranges": "U+591C"});
    metadata["titleFaces"] = json!([face]);
    let coverage = json!({"fontSha256": digest(b"wOF2\0\0\0"), "ranges": [[0x591c, 0x591c]]});
    metadata["titleCoverage"] = json!([coverage]);
    fs::write(&fixture.metadata, metadata.to_string()).unwrap();
    assert!(Pair::discover(&fixture.web).is_some());

    for (field, value) in [
        ("ranges", json!("U+591D")),
        ("ranges", json!("U+110000")),
        ("ranges", json!("U+591D-591C")),
        ("bytes", json!(contents.len() + 1)),
        ("file", json!("assets/../anything.css")),
    ] {
        let mut wrong = metadata.clone();
        wrong["titleFaces"][0][field] = value;
        fs::write(&fixture.metadata, wrong.to_string()).unwrap();
        assert!(Pair::discover(&fixture.web).is_none(), "{field}");
    }
    for invalid in [json!([]), json!([face, face])] {
        let mut wrong = metadata.clone();
        wrong["titleFaces"] = invalid;
        fs::write(&fixture.metadata, wrong.to_string()).unwrap();
        assert!(Pair::discover(&fixture.web).is_none());
    }
    for malformed in [
        json!([]),
        json!([coverage, coverage]),
        json!([{"fontSha256": "unknown", "ranges": [[0x591c, 0x591c]]}]),
        json!([{"fontSha256": coverage["fontSha256"], "ranges": [[0x591c, 0x591d]]}]),
        json!([{"fontSha256": coverage["fontSha256"], "ranges": [[0x591c, 0x591c], [0x591c, 0x591c]]}]),
        json!([{"fontSha256": coverage["fontSha256"], "ranges": [[0x591c, 0x591b]]}]),
    ] {
        let mut wrong = metadata.clone();
        wrong["titleCoverage"] = malformed;
        fs::write(&fixture.metadata, wrong.to_string()).unwrap();
        assert!(Pair::discover(&fixture.web).is_none());
    }
    fs::write(&fixture.metadata, metadata.to_string()).unwrap();
    fs::write(fixture.web.join(&file), contents.replace('A', "B")).unwrap();
    assert!(Pair::discover(&fixture.web).is_none());

    let substituted = contents.replace("d09GMgAAAA==", "d09GMgAAAQ==");
    let renamed = format!(
        "assets/title-face-{}.css",
        &digest(substituted.as_bytes())[..8]
    );
    fs::write(fixture.web.join(&renamed), &substituted).unwrap();
    metadata["titleFaces"][0]["file"] = json!(renamed);
    metadata["titleFaces"][0]["bytes"] = json!(substituted.len());
    fs::write(&fixture.metadata, metadata.to_string()).unwrap();
    assert!(
        Pair::discover(&fixture.web).is_none(),
        "a rehashed inline payload still has to equal the original WOFF2"
    );
}

#[cfg(unix)]
async fn reserve(renderer: &WebRenderer) -> RenderSlot {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Some(slot) = renderer.try_reserve() {
                return slot;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("worker should become ready")
}

#[cfg(unix)]
async fn render(slot: RenderSlot) -> Result<String, RenderError> {
    slot.render(b"{}", Instant::now() + Duration::from_secs(3))
        .await
        .map(|document| document.html)
}

#[cfg(unix)]
#[tokio::test]
async fn startup_requires_a_matching_handshake() {
    for handshake in [
        r#"{"version":3,"buildId":"wrong"}"#.to_owned(),
        format!(r#"{{"version":2,"buildId":"{BUILD_ID}"}}"#),
    ] {
        let fixture = Fixture::new();
        fs::write(
            &fixture.worker,
            format!(
                "printf '%s\\n' '{handshake}'\n\
                 exec /bin/sleep 30"
            ),
        )
        .unwrap();
        let renderer = WebRenderer::start(
            Pair::discover(&fixture.web).unwrap(),
            PathBuf::from("/bin/sh"),
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(250), reserve(&renderer))
                .await
                .is_err(),
            "{handshake}"
        );
        renderer.shutdown().await;
    }
}

#[cfg(unix)]
#[tokio::test]
async fn single_admission_and_complete_error_reuse_the_worker() {
    let fixture = Fixture::new();
    let renderer = fixture.start(
        r#"read_seed || exit
           printf '{"id":"%s","error":"render_failed"}\n' "$id"
           while read_seed; do printf '{"id":"%s","html":"reused"}\n' "$id"; done"#,
    );
    assert!(renderer.template(&[]).contains(&format!(
        r#"<link rel="stylesheet" href="/{CSS}"><link rel="stylesheet" href="/{FIRST_CSS}">"#
    )));
    assert_eq!(renderer.css("account").unwrap(), [CSS]);
    assert!(renderer.css("unknown").is_none());
    let slot = reserve(&renderer).await;
    assert!(renderer.try_reserve().is_none());
    drop(slot);
    assert_eq!(
        render(reserve(&renderer).await).await,
        Err(RenderError::Worker)
    );
    assert_eq!(
        render(reserve(&renderer).await).await.as_deref(),
        Ok("reused")
    );
    renderer.shutdown().await;
}

#[cfg(unix)]
fn fails_once(failure: &str) -> String {
    format!(
        r#"read_seed || exit
           if [ -f "$0.seen" ]; then
             printf '{{"id":"%s","html":"fresh worker"}}\n' "$id"
             read_seed
           else
             printf '%s' "$$" > "$0.seen"
             {failure}
           fi"#
    )
}

#[cfg(unix)]
#[tokio::test]
async fn rejects_broken_frames_and_starts_fresh() {
    for broken in [
        r#"printf '{"id":"%s","html":"partial"}' "$id""#,
        r#"printf '{"id":"%s","html":false}\n' "$id""#,
        // The external printf puts both lines in one pipe write.
        r#"/usr/bin/printf '{"id":"%s","html":"unexpected"}\n{"id":"%s","html":"extra"}\n' "$id" "$id""#,
        r#"printf '{"id":"%s","error":"reply_too_large"}\n' "$id""#,
        "/usr/bin/head -c 8388637 /dev/zero; exec /bin/sleep 30",
    ] {
        let fixture = Fixture::new();
        let renderer = fixture.start(&fails_once(broken));
        assert_eq!(
            render(reserve(&renderer).await).await,
            Err(RenderError::Protocol),
            "{broken}"
        );
        assert_eq!(
            render(reserve(&renderer).await).await.as_deref(),
            Ok("fresh worker")
        );
        renderer.shutdown().await;
    }
}

#[cfg(unix)]
#[tokio::test]
async fn rejects_previous_jobs_reply_released_after_second_seed() {
    let fixture = Fixture::new();
    let renderer = fixture.start(
        r#"read_seed || exit
           if [ -f "$0.seen" ]; then
             printf '{"id":"%s","html":"fresh worker"}\n' "$id"
             read_seed
           else
             printf '%s' "$$" > "$0.seen"
             printf '{"id":"%s","html":"first job"}\n' "$id"
             previous=$id
             read_seed || exit
             printf '{"id":"%s","html":"stale private HTML"}\n' "$previous"
             read_seed
           fi"#,
    );
    assert_eq!(
        render(reserve(&renderer).await).await.as_deref(),
        Ok("first job")
    );
    assert_eq!(
        render(reserve(&renderer).await).await,
        Err(RenderError::Protocol)
    );
    assert_eq!(
        render(reserve(&renderer).await).await.as_deref(),
        Ok("fresh worker")
    );
    assert_reaped(&wait_for_pid(&fixture).await);
    renderer.shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn oversized_or_multiline_seeds_never_reach_the_pipe() {
    let fixture = Fixture::new();
    let renderer = fixture.start(
        r#"read_seed || exit
           seed=${input#*'"seed":'}
           printf '{"id":"%s","html":"%s"}\n' "$id" "${seed%?}"
           read_seed"#,
    );
    let deadline = Instant::now() + Duration::from_secs(3);
    for seed in [&vec![b'x'; 4 * 1024 * 1024 + 1][..], b"{}\n{}"] {
        assert_eq!(
            reserve(&renderer).await.render(seed, deadline).await,
            Err(RenderError::Seed)
        );
    }
    assert_eq!(render(reserve(&renderer).await).await.as_deref(), Ok("{}"));
    renderer.shutdown().await;
}

#[cfg(unix)]
async fn wait_for_pid(fixture: &Fixture) -> String {
    let marker = fixture.worker.with_extension("mjs.seen");
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if let Ok(pid) = fs::read_to_string(&marker)
                && !pid.is_empty()
            {
                return pid;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap()
}

#[cfg(unix)]
fn assert_reaped(pid: &str) {
    assert!(
        !std::process::Command::new("/bin/kill")
            .args(["-0", pid])
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success(),
        "worker {pid} still exists"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn timed_out_worker_is_reaped_before_replacement() {
    let fixture = Fixture::new();
    let renderer = fixture.start(&fails_once("exec /bin/sleep 30"));
    let slot = reserve(&renderer).await;
    let request = tokio::spawn(slot.render(b"{}", Instant::now() + Duration::from_secs(1)));
    let pid = wait_for_pid(&fixture).await;
    assert_eq!(request.await.unwrap(), Err(RenderError::Timeout));
    assert_eq!(
        render(reserve(&renderer).await).await.as_deref(),
        Ok("fresh worker")
    );
    assert_reaped(&pid);
    renderer.shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn dropping_in_flight_request_discards_the_worker() {
    let fixture = Fixture::new();
    let renderer = fixture.start(&fails_once("exec /bin/sleep 30"));
    let request = tokio::spawn(render(reserve(&renderer).await));
    let pid = wait_for_pid(&fixture).await;
    assert!(renderer.try_reserve().is_none());
    request.abort();
    assert!(request.await.unwrap_err().is_cancelled());
    assert_eq!(
        render(reserve(&renderer).await).await.as_deref(),
        Ok("fresh worker")
    );
    assert_reaped(&pid);
    renderer.shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn shutting_down_reaps_a_busy_worker() {
    let fixture = Fixture::new();
    let renderer = fixture.start(&fails_once("exec /bin/sleep 30"));
    let request = tokio::spawn(render(reserve(&renderer).await));
    let pid = wait_for_pid(&fixture).await;
    renderer.shutdown().await;
    assert_eq!(request.await.unwrap(), Err(RenderError::Unavailable));
    assert_reaped(&pid);
}
