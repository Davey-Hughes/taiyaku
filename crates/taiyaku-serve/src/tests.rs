use super::StumpConfig;

/// `UreqTransport::new` trims a trailing slash for the transport; the
/// resolution cache key has to agree, or `https://storage:10801/` and
/// `https://storage:10801` are one instance to every request and two to the
/// cache — silently discarding every prior resolution the first time someone
/// happens to type the slash.
#[test]
fn a_trailing_slash_is_trimmed_once_at_construction() {
    let with_slash = StumpConfig::new("https://storage:10801/", "key");
    let without = StumpConfig::new("https://storage:10801", "key");

    assert_eq!(with_slash.base, without.base);
    assert_eq!(with_slash.base, "https://storage:10801");
}

/// A one-member work whose archive name is distinct from every other
/// fixture's, so a `FakeTransport`'s recorded request bodies can tell
/// which work triggered them — `crate::test_support::work` reuses
/// `c1.cbz`/`c2.cbz` for every caller, which would make two such works
/// indistinguishable in a GraphQL request body.
fn distinct_work(dir: &std::path::Path, member_name: &str) -> crate::Work {
    use std::io::Write;

    let root = dir;

    let archive = format!("{member_name}.cbz");
    let mut zip = zip::ZipWriter::new(std::fs::File::create(root.join(&archive)).unwrap());
    zip.start_file("p1.jpg", zip::write::SimpleFileOptions::default())
        .unwrap();
    zip.write_all(b"p1.jpg").unwrap();
    zip.finish().unwrap();

    let json = format!(
        r#"{{
              "taiyaku": 1,
              "work": {{ "title": "{member_name}", "reading": "rtl" }},
              "editions": {{
                "raw": {{ "label": "Raw", "members": [
                  {{ "path": "{archive}", "sha256": "{member_name}-sha", "pages": 1 }}
                ], "spreads": [] }}
              }},
              "hub": "raw",
              "alignments": []
            }}"#
    );
    let path = root.join("taiyaku.json");
    std::fs::write(&path, &json).unwrap();

    crate::Work::new(
        member_name.to_string(),
        path,
        taiyaku_core::Sidecar::from_json(&json).unwrap(),
    )
}

/// `--refresh-stump` applies to every work it was handed, not just the
/// first, and a work with nothing recorded is not a failure — the flag is
/// typed once and most works in a library will have no cache file, so one
/// refusing would be the worse answer.
#[test]
fn refreshing_forgets_every_work_and_tolerates_one_with_nothing_recorded() {
    let tmp = crate::test_support::Fixture::new("lib-forget-recorded");
    let recorded = distinct_work(&tmp, "recorded");
    let tmp2 = crate::test_support::Fixture::new("lib-forget-untouched");
    let untouched = distinct_work(&tmp2, "untouched");
    let mut resolutions = crate::stump::cache::Resolutions::new();
    resolutions.insert("hash".into(), Some("book-1".into()));
    crate::stump::cache::store(&recorded, "http://storage:10801", &resolutions).unwrap();

    super::forget_all_works([&recorded, &untouched]);

    let gone = !crate::stump::cache::path_for(&recorded).exists();
    let still_absent = !crate::stump::cache::path_for(&untouched).exists();
    assert!(gone, "the recorded work's cache file must be removed");
    assert!(still_absent, "and the one that never had one is untouched");
}

/// One work whose file cannot be removed must not stop the works after it.
/// A library is served from several sidecars and one read-only directory
/// among them must not silently leave every later work still believing a
/// stale resolution.
///
/// Staged by taking write permission off one work's *directory*, since on
/// Unix that is what governs deleting a file within it. Under root, or a
/// filesystem ignoring the mode bits, that does not hold and the test
/// would pass without measuring anything — so it says so and skips.
#[test]
fn one_work_that_cannot_be_forgotten_does_not_stop_the_others() {
    let tmp = crate::test_support::Fixture::new("lib-forget-stuck");
    let stuck = distinct_work(&tmp, "stuck");
    let tmp2 = crate::test_support::Fixture::new("lib-forget-after");
    let after = distinct_work(&tmp2, "after");
    let mut resolutions = crate::stump::cache::Resolutions::new();
    resolutions.insert("hash".into(), Some("book-1".into()));
    for work in [&stuck, &after] {
        crate::stump::cache::store(work, "http://storage:10801", &resolutions).unwrap();
    }

    let stuck_dir = stuck.path.parent().unwrap().to_path_buf();
    let mut locked = std::fs::metadata(&stuck_dir).unwrap().permissions();
    locked.set_readonly(true);
    std::fs::set_permissions(&stuck_dir, locked).unwrap();
    let deletable_anyway = std::fs::remove_file(crate::stump::cache::path_for(&stuck)).is_ok();

    if deletable_anyway {
        let mut open = std::fs::metadata(&stuck_dir).unwrap().permissions();
        #[allow(clippy::permissions_set_readonly_false)]
        open.set_readonly(false);
        let _ = std::fs::set_permissions(&stuck_dir, open);
        eprintln!(
            "NOT MEASURED: one_work_that_cannot_be_forgotten_does_not_stop_the_others \
                 (a read-only directory still allows deletion here)"
        );
        return;
    }

    super::forget_all_works([&stuck, &after]);

    let stuck_remains = crate::stump::cache::path_for(&stuck).exists();
    let later_forgotten = !crate::stump::cache::path_for(&after).exists();
    // Restore before cleanup: `remove_dir_all` needs to unlink the files
    // inside, which the locked directory forbids.
    let mut open = std::fs::metadata(&stuck_dir).unwrap().permissions();
    #[allow(clippy::permissions_set_readonly_false)]
    open.set_readonly(false);
    let _ = std::fs::set_permissions(&stuck_dir, open);

    assert!(
        stuck_remains,
        "the precondition: this work's file genuinely could not be removed"
    );
    assert!(
        later_forgotten,
        "a work after the failure must still be forgotten"
    );
}

/// O8: resolution reports each work as it finishes rather than handing
/// back one aggregate at the end.
///
/// If every work's answers arrived together, a twenty-work library would serve
/// all twenty from disk until the twentieth had been asked about. Reporting per
/// work makes the first work usable while the last is still being resolved.
#[test]
fn each_work_is_learned_as_it_finishes_rather_than_all_at_the_end() {
    use crate::stump::http::test_support::FakeTransport;

    let tmp = crate::test_support::Fixture::new("lib-progressive-first");
    let first = distinct_work(&tmp, "alpha");
    let tmp2 = crate::test_support::Fixture::new("lib-progressive-second");
    let second = distinct_work(&tmp2, "bravo");
    // Stump answers, and what it answers is "no such book" — an answer
    // rather than an outage, so the breaker does not fire and both works
    // are asked about.
    let fake = FakeTransport::new().on_post("/api/graphql", r#"{"data":{"media":{"nodes":[]}}}"#);

    let mut batches: Vec<Vec<String>> = Vec::new();
    super::resolve_all_works(
        &fake,
        &[first, second],
        "http://storage:10801",
        &mut |learned| {
            let mut keys: Vec<String> = learned.keys().cloned().collect();
            keys.sort();
            batches.push(keys);
        },
    );

    assert_eq!(
        batches.len(),
        2,
        "one report per work, not one at the end: {batches:?}"
    );
    assert_eq!(
        batches[0],
        vec!["alpha-sha".to_string()],
        "the first work's answers must arrive before the second is asked about"
    );
    assert_eq!(batches[1], vec!["bravo-sha".to_string()]);
}

/// The circuit breaker must span works, not stop at the boundary of the first
/// one. Against an unreachable instance, the second work's member must never
/// be asked about at all — proven by asserting on the fake's recorded
/// requests, not merely on what was learned.
#[test]
fn resolve_all_works_stops_asking_after_the_first_transport_failure() {
    use crate::stump::http::test_support::FakeTransport;

    let tmp = crate::test_support::Fixture::new("lib-resolve-all-first");
    let first = distinct_work(&tmp, "alpha");
    let tmp2 = crate::test_support::Fixture::new("lib-resolve-all-second");
    let second = distinct_work(&tmp2, "bravo");
    // No handlers registered, so every POST is a transport-level error —
    // standing in for an unreachable instance, the convention every
    // other test in this crate uses.
    let unreachable = FakeTransport::new();

    let mut resolutions = crate::stump::cache::Resolutions::new();
    super::resolve_all_works(
        &unreachable,
        &[first, second],
        "http://storage:10801",
        &mut |learned| resolutions.extend(learned),
    );

    let requests = unreachable.requests();
    assert!(
        resolutions.is_empty(),
        "nothing was resolved: {resolutions:?}"
    );
    assert_eq!(
        requests.len(),
        1,
        "only the first work's first (failing) member should be attempted, not one \
             lookup per work: {requests:?}"
    );
    assert!(
        !requests.iter().any(|r| r.contains("bravo")),
        "the second work must never be asked about once the first aborted by \
             transport failure: {requests:?}"
    );
}

/// The tile cache is a *sibling* of the cover cache, not the same
/// directory and not a child of it — the arrangement `thumb_cache_dir`'s
/// own doc comment argues for, on the grounds that only one of the two is
/// cheap to rebuild. `thumb_cache_dir` could return `PathBuf::default()`,
/// the empty path, and every tile in every library would share one directory
/// in the process's working directory.
#[test]
fn the_tile_cache_is_a_sibling_of_the_cover_cache() {
    let tmp = crate::test_support::Fixture::new("thumb-dir");
    let state = crate::test_support::state(&tmp);
    let covers = state.cache_dir.clone();
    let thumbs = state.thumb_cache_dir();

    assert_ne!(thumbs, covers, "not the same directory");
    assert_eq!(
        thumbs.parent(),
        covers.parent(),
        "siblings: same parent, different leaf"
    );
    assert_eq!(thumbs.file_name().unwrap(), "thumbs");
    assert!(
        !thumbs.as_os_str().is_empty(),
        "an empty path would put every library's tiles in one place"
    );
}

/// The sibling invariant above, re-asserted at a *resolved* root. The two are
/// different claims: that one holds `cache_dir` fixed from the fixture, this
/// one takes whatever `cache_root` produced and checks the tiles still land
/// beside the covers and inside the application's directory.
///
/// The derivation touches no file at all, so the work is an empty `Vec` here;
/// a work's archives are built, and the paths exercised against real bytes,
/// by `serve_caches_covers_and_tiles_under_the_resolved_root` below.
#[test]
fn a_resolved_root_keeps_covers_and_thumbs_as_siblings() {
    let state = crate::ServeState {
        library: crate::test_support::library(),
        works: crate::Works::fixed(Vec::new()),
        source: std::sync::Arc::new(crate::LocalLibrary),
        cache_dir: crate::cache_root::cache_root(
            None,
            Some(std::ffi::OsStr::new("/var/cache/fixture")),
            None,
        )
        .covers(),
        dictionaries: None,
        log: None,
        auth: crate::session::AuthConfig::default(),
        scans: Default::default(),
        jobs_ended: Default::default(),
        library_job: Default::default(),
        fingerprints: Default::default(),
        matches: Default::default(),
        dirs: Vec::new(),
        custom_covers_dir: None,
    };
    let covers = state.cache_dir.clone();
    let thumbs = state.thumb_cache_dir();

    assert_eq!(
        covers,
        std::path::PathBuf::from("/var/cache/fixture/taiyaku/covers")
    );
    assert_eq!(
        thumbs,
        std::path::PathBuf::from("/var/cache/fixture/taiyaku/thumbs"),
        "tiles land beside the covers, inside the application's own directory"
    );
    assert_eq!(covers.parent(), thumbs.parent(), "siblings");
}

/// A fixture makes its directory up front and removes it when the scope
/// that held it ends. Both halves are asserted: a `Drop` that removed a
/// directory which had never been created would pass an
/// existence-after check and prove nothing.
#[test]
fn a_fixture_removes_its_directory_when_it_is_dropped() {
    let path = {
        let fixture = crate::test_support::Fixture::new("drop-guard");
        let path = fixture.path().to_path_buf();
        assert!(path.is_dir(), "the fixture creates its directory up front");
        path
    };
    assert!(
        !path.exists(),
        "and removes it when the scope that held it ends: {}",
        path.display()
    );
}

/// **And it removes it when the scope unwinds**, since a panicking test never
/// reaches a cleanup line.
///
/// `catch_unwind` rather than `#[should_panic]`, because the assertion
/// has to run *after* the unwind rather than being the thing that panics.
#[test]
fn a_fixture_removes_its_directory_when_the_scope_unwinds() {
    let seen = std::sync::Arc::new(std::sync::Mutex::new(None));
    let captured = std::sync::Arc::clone(&seen);
    let outcome = std::panic::catch_unwind(move || {
        let fixture = crate::test_support::Fixture::new("drop-unwind");
        *captured.lock().unwrap() = Some(fixture.path().to_path_buf());
        panic!("as a failing assertion would");
    });

    assert!(outcome.is_err(), "the closure must actually have panicked");
    let path = seen
        .lock()
        .unwrap()
        .clone()
        .expect("the fixture was made before the panic");
    assert!(
        !path.exists(),
        "unwinding must still remove it: {}",
        path.display()
    );
}

/// Aborting on the *last* work must say nothing: there is nothing left to
/// skip, and a sentence promising to skip "0 work(s)" — or, with the
/// subtraction mutated, some other number of works that do not exist — is
/// worse than silence.
///
/// The abort test above asserts which requests were made, which is the
/// right thing for it to assert and cannot see any of this.
#[test]
fn the_skipping_notice_counts_only_the_works_actually_left() {
    assert_eq!(
        crate::skipping_notice(1, 0),
        None,
        "gave up on the only work: nothing follows it"
    );
    assert_eq!(
        crate::skipping_notice(3, 2),
        None,
        "gave up on the last of three: nothing follows it either"
    );

    let two_left = crate::skipping_notice(3, 0).expect("two works follow the first");
    assert!(
        two_left.contains("remaining 2 work(s)"),
        "must count what is left, not what there was: {two_left}"
    );
    let one_left = crate::skipping_notice(3, 1).expect("one work follows the second");
    assert!(one_left.contains("remaining 1 work(s)"), "{one_left}");
}

/// How long a socket test waits for `serve` to answer before it fails.
///
/// A bound on a starved run: a test that builds its fixture library inside
/// the spawned task, before it calls `serve`, waits for that build as well as
/// for the answer, and with every test thread busy, as in `scripts/mutants.sh`'s
/// baseline, the build waits behind the rest for a CPU. A passing test returns
/// at the first answer and never waits this out. It stays short of nextest's
/// kill in `.config/nextest.toml`, so a wait that runs out fails with the
/// test's own message rather than a bare `TIMEOUT`.
const SERVE_ANSWERS_WITHIN: std::time::Duration = std::time::Duration::from_secs(30);

/// Polls until `ask` succeeds, `serving` ends, or [`SERVE_ANSWERS_WITHIN`]
/// has passed, and gives back the first answer, or `None` on the other two.
///
/// Only an I/O error, a failed connection or a timeout means "not yet". Any
/// other error, an error status above all, is `serve`'s answer, so the test
/// fails at once and names it rather than waiting out the deadline and blaming
/// the bind.
///
/// `ask` is handed the time left and must bound its request by it, or a server
/// that binds but never answers holds the blocking `ureq` call for good.
async fn first_answer<T>(
    serving: &tokio::task::JoinHandle<Result<(), String>>,
    mut ask: impl FnMut(std::time::Duration) -> Result<T, ureq::Error>,
) -> Option<T> {
    let deadline = std::time::Instant::now() + SERVE_ANSWERS_WITHIN;
    loop {
        if serving.is_finished() {
            return None;
        }
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return None;
        }
        match ask(left) {
            Ok(answer) => return Some(answer),
            Err(ureq::Error::Io(_) | ureq::Error::ConnectionFailed | ureq::Error::Timeout(_)) => {}
            Err(answered) => {
                serving.abort();
                panic!("serve answered, but not with a success: {answered}");
            }
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
}

/// `serve` actually binds and answers.
///
/// The one thing in this crate that opens a socket, and so — by the design
/// its own doc comment states — the one thing a `oneshot` router test
/// cannot drive. `serve_caches_covers_and_tiles_under_the_resolved_root`
/// below covers the second thing about this function that only a socket
/// can observe.
///
/// The port is taken by binding and releasing, which is racy in principle;
/// the poll below is what makes it deterministic in practice, and a genuine
/// collision fails loudly rather than passing wrongly.
///
/// **`multi_thread` is required, not stylistic.** `ureq` is a blocking
/// client — deliberately, per `stump::http`'s doc — so polling with it on
/// the default current-thread runtime blocks the very runtime that is
/// supposed to be driving `serve`, and the test deadlocks rather than failing.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_binds_the_address_and_answers_on_it() {
    let tmp = crate::test_support::Fixture::new("serve-bind");
    let works = vec![crate::test_support::work(&tmp)];

    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);

    // The cache root is pinned by the flag rather than left to resolve,
    // so this test neither reads the environment it happens to run under
    // nor can write a cache into a real `$HOME`. It lives under the
    // fixture's own temp directory, which goes when `tmp` is dropped.
    let cache = tmp.join("cache");

    let serving = tokio::spawn({
        let addr = addr.clone();
        async move {
            crate::serve(
                crate::test_support::library(),
                crate::Works::fixed(works),
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });

    // Poll rather than sleep a fixed time: the bind is the thing under
    // test, so waiting for it is the assertion.
    let url = format!("http://{addr}/api/works");
    let answered = first_answer(&serving, |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
            .map(|mut r| r.body_mut().read_to_string().unwrap_or_default())
    })
    .await;

    serving.abort();

    let body = answered.expect("serve must bind the address and answer on it");
    assert!(
        body.contains("\"t\""),
        "and answer with the works it was given: {body}"
    );
}

/// O123: `serve` does not return while a line finished before its stop is
/// still waiting to be written. The test holds the log, as a blocking task
/// still running at a stop holds the server's state, so the log's own `Drop`
/// cannot write it, and holds its file across the stop, so the writer cannot.
/// `multi_thread` and the poll are `serve_binds_the_address_and_answers_on_it`'s.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_returns_once_every_line_finished_before_its_stop_is_written() {
    let tmp = crate::test_support::Fixture::new("serve-log-close");
    let works = vec![crate::test_support::work(&tmp)];
    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let path = tmp.join("requests.jsonl");
    let log = std::sync::Arc::new(crate::reqlog::Log::new(&path).unwrap());
    let stop = std::sync::Arc::new(tokio::sync::Notify::new());

    let mut serving = tokio::spawn({
        let options = crate::ServeOptions {
            addr: addr.clone(),
            cache: Some(tmp.join("cache")),
            log: Some(std::sync::Arc::clone(&log)),
            stop: Some(std::sync::Arc::clone(&stop)),
            ..crate::ServeOptions::default()
        };
        async move {
            crate::serve(
                crate::test_support::library(),
                crate::Works::fixed(works),
                options,
            )
            .await
        }
    });
    let url = format!("http://{addr}/api/works");
    let ask = |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
            .map(|mut r| r.body_mut().read_to_string().unwrap_or_default())
    };
    first_answer(&serving, ask).await.expect("serve answers");

    let (locked, is_locked) = std::sync::mpsc::channel();
    let (release, released) = std::sync::mpsc::channel::<()>();
    let holding = std::thread::spawn({
        let log = std::sync::Arc::clone(&log);
        move || {
            let held = log.hold_file();
            let _ = locked.send(());
            let _ = released.recv();
            drop(held);
        }
    });
    is_locked.recv().unwrap();
    first_answer(&serving, ask)
        .await
        .expect("serve answers again");
    stop.notify_one();
    let returned_while_held =
        tokio::time::timeout(std::time::Duration::from_millis(150), &mut serving)
            .await
            .is_ok();
    release.send(()).unwrap();
    holding.join().unwrap();
    assert!(
        !returned_while_held,
        "serve returned while a line finished before its stop was still queued"
    );
    serving.await.unwrap().unwrap();
    let lines = crate::test_support::lines_on_disk_within(&path, 2, SERVE_ANSWERS_WITHIN);
    assert!(lines.len() >= 2, "both lines are written: {lines:?}");
}

/// O123: a stop whose log cannot write returns within its share of the stop's
/// budget, [`crate::SHUTDOWN_GRACE`] and [`crate::REQUEST_LOG_DRAIN`], which
/// the CLI sums inside `docker stop`'s time. The test holds the log's file
/// across the stop and past that budget, so the writer holds a line it cannot
/// write, as on a disk that hangs; that `serve` waited the drain first is what
/// shows it did.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_stops_within_its_budget_while_the_log_cannot_write() {
    let tmp = crate::test_support::Fixture::new("serve-log-stuck");
    let works = vec![crate::test_support::work(&tmp)];
    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let log = std::sync::Arc::new(crate::reqlog::Log::new(&tmp.join("requests.jsonl")).unwrap());
    let stop = std::sync::Arc::new(tokio::sync::Notify::new());

    let mut serving = tokio::spawn({
        let options = crate::ServeOptions {
            addr: addr.clone(),
            cache: Some(tmp.join("cache")),
            log: Some(std::sync::Arc::clone(&log)),
            stop: Some(std::sync::Arc::clone(&stop)),
            ..crate::ServeOptions::default()
        };
        async move {
            crate::serve(
                crate::test_support::library(),
                crate::Works::fixed(works),
                options,
            )
            .await
        }
    });
    let url = format!("http://{addr}/api/works");
    let ask = |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
            .map(|mut r| r.body_mut().read_to_string().unwrap_or_default())
    };
    first_answer(&serving, ask).await.expect("serve answers");

    let (locked, is_locked) = std::sync::mpsc::channel();
    let (release, released) = std::sync::mpsc::channel::<()>();
    let holding = std::thread::spawn({
        let log = std::sync::Arc::clone(&log);
        move || {
            let held = log.hold_file();
            let _ = locked.send(());
            let _ = released.recv();
            drop(held);
        }
    });
    is_locked.recv().unwrap();
    first_answer(&serving, ask)
        .await
        .expect("serve answers again");
    let budget = crate::SHUTDOWN_GRACE + crate::REQUEST_LOG_DRAIN;
    let stopped = std::time::Instant::now();
    stop.notify_one();
    let returned = tokio::time::timeout(budget, &mut serving).await;
    let took = stopped.elapsed();
    release.send(()).unwrap();
    holding.join().unwrap();
    let served = returned.unwrap_or_else(|_| {
        panic!("serve was still stopping {budget:?} after its stop, with the log's file held")
    });
    served.unwrap().unwrap();
    assert!(
        took >= crate::REQUEST_LOG_DRAIN,
        "serve returned after {took:?}, without waiting for the log, so its writer held no line"
    );
}

/// O186: a scan an earlier process cut during its derive reads `interrupted`
/// by the time `serve` answers, and a finished one keeps its status.
///
/// The registry is fixed, so this `serve` starts no scan of its own.
/// `multi_thread` and the poll are `serve_binds_the_address_and_answers_on_it`'s,
/// for its reasons.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_marks_a_scan_cut_during_its_derive_interrupted_before_it_listens() {
    let tmp = crate::test_support::Fixture::new("serve-interrupted");
    let works = vec![crate::test_support::work(&tmp)];
    let library = crate::test_support::library();
    let (cut, done) = {
        let conn = library.conn();
        let add = |name: &str, status: &str| {
            let dir = tmp.join(name);
            std::fs::create_dir_all(&dir).expect("makes the directory");
            let root = taiyaku_library::scan::add_root(&conn, &dir).expect("adds the directory");
            conn.execute(
                "UPDATE root SET last_scan_status = ?2 WHERE id = ?1",
                rusqlite::params![root.id, status],
            )
            .expect("sets the status");
            root.id
        };
        (add("cut", "deriving"), add("done", "ok"))
    };

    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = tmp.join("cache");

    let serving = tokio::spawn({
        let addr = addr.clone();
        let library = std::sync::Arc::clone(&library);
        async move {
            crate::serve(
                library,
                crate::Works::fixed(works),
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });

    let url = format!("http://{addr}/api/works");
    let answered = first_answer(&serving, |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
    })
    .await
    .is_some();
    serving.abort();
    assert!(answered, "serve must bind the address and answer on it");

    let conn = library.conn();
    let status = |id: i64| -> Option<String> {
        conn.query_row(
            "SELECT last_scan_status FROM root WHERE id = ?1",
            [id],
            |r| r.get(0),
        )
        .expect("reads the status")
    };
    assert_eq!(
        (status(cut), status(done)),
        (Some("interrupted".to_string()), Some("ok".to_string()))
    );
}

/// O456: `serve` counts the read mark an earlier process left as one more
/// cut read of that directory, and clears the mark, by the time it answers; a
/// directory with no mark keeps its count. The CLI's
/// `serve_counts_a_read_its_last_end_cut_and_pauses_that_directory_alone_at_the_limit`
/// holds that the count comes before the bind.
///
/// The registry is fixed, so this `serve` starts no scan of its own and no
/// tick pauses anything. `multi_thread` and the poll are
/// `serve_binds_the_address_and_answers_on_it`'s, for its reasons.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_counts_a_read_an_earlier_process_cut_and_clears_its_mark() {
    let tmp = crate::test_support::Fixture::new("serve-cut-reads");
    let works = vec![crate::test_support::work(&tmp)];
    let library = crate::test_support::library();
    let (cut, unread) = {
        let conn = library.conn();
        let add = |name: &str| {
            let dir = tmp.join(name);
            std::fs::create_dir_all(&dir).expect("makes the directory");
            let root = taiyaku_library::scan::add_root(&conn, &dir).expect("adds the directory");
            conn.execute(
                "UPDATE root SET scan_cut_reads = 1 WHERE id = ?1",
                [root.id],
            )
            .expect("sets one cut read");
            root.id
        };
        let (cut, unread) = (add("cut"), add("unread"));
        taiyaku_library::scan::mark_reading(&conn, Some(cut)).expect("marks cut as read");
        (cut, unread)
    };

    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = tmp.join("cache");

    let serving = tokio::spawn({
        let addr = addr.clone();
        let library = std::sync::Arc::clone(&library);
        async move {
            crate::serve(
                library,
                crate::Works::fixed(works),
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });

    let url = format!("http://{addr}/api/works");
    let answered = first_answer(&serving, |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
    })
    .await
    .is_some();
    serving.abort();
    assert!(answered, "serve must bind the address and answer on it");

    let conn = library.conn();
    let read = |id: i64| -> (i64, bool) {
        conn.query_row(
            "SELECT scan_cut_reads, scan_reading_at IS NOT NULL FROM root WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads the count and the mark")
    };
    assert_eq!(
        (read(cut), read(unread)),
        ((2, false), (1, false)),
        "(cut's cut reads and whether it is marked, unread's)"
    );
}

/// O456, the owner's (c) and reset: `serve` counts no read mark a clean stop
/// of the server before it left ([`taiyaku_library::scan::record_stop`]) and
/// clears the mark and the cut read a death left, by the time it answers, and
/// deletes the record, so a death of its own is counted at the next start.
/// The twin of [`serve_counts_a_read_an_earlier_process_cut_and_clears_its_mark`].
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_counts_no_read_a_recorded_clean_stop_cut_and_clears_its_mark() {
    let tmp = crate::test_support::Fixture::new("serve-stopped-reads");
    let works = vec![crate::test_support::work(&tmp)];
    let library = crate::test_support::library();
    let cut = {
        let conn = library.conn();
        let dir = tmp.join("cut");
        std::fs::create_dir_all(&dir).expect("makes the directory");
        let root = taiyaku_library::scan::add_root(&conn, &dir).expect("adds the directory");
        conn.execute(
            "UPDATE root SET scan_cut_reads = 1 WHERE id = ?1",
            [root.id],
        )
        .expect("sets one cut read");
        taiyaku_library::scan::mark_started(&conn).expect("the last server's tick ran");
        taiyaku_library::scan::mark_reading(&conn, Some(root.id)).expect("marks cut as read");
        assert!(
            taiyaku_library::scan::record_stop(&conn).expect("records the stop"),
            "the fixture: the stop is recorded"
        );
        root.id
    };

    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = tmp.join("cache");

    let serving = tokio::spawn({
        let addr = addr.clone();
        let library = std::sync::Arc::clone(&library);
        async move {
            crate::serve(
                library,
                crate::Works::fixed(works),
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });

    let url = format!("http://{addr}/api/works");
    let answered = first_answer(&serving, |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
    })
    .await
    .is_some();
    serving.abort();
    assert!(answered, "serve must bind the address and answer on it");

    let conn = library.conn();
    let read: (i64, bool) = conn
        .query_row(
            "SELECT scan_cut_reads, scan_reading_at IS NOT NULL FROM root WHERE id = ?1",
            [cut],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads the count and the mark");
    let records: i64 = conn
        .query_row("SELECT COUNT(*) FROM server_run", [], |r| r.get(0))
        .expect("reads the record");
    assert_eq!(
        (read, records),
        ((0, false), 0),
        "((cut's cut reads, whether it is marked), records of a server's run left)"
    );
}

/// Serve `library` over fixed works until it answers, then stop it (O638's
/// starts, which need no pass of their own).
async fn served_until_it_answers(
    tmp: &crate::test_support::Fixture,
    library: &std::sync::Arc<taiyaku_library::Library>,
) {
    let works = vec![crate::test_support::work(tmp)];
    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = tmp.join("cache");
    let serving = tokio::spawn({
        let addr = addr.clone();
        let library = std::sync::Arc::clone(library);
        async move {
            crate::serve(
                library,
                crate::Works::fixed(works),
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });
    let url = format!("http://{addr}/api/works");
    let answered = first_answer(&serving, |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
    })
    .await
    .is_some();
    serving.abort();
    assert!(answered, "serve must bind the address and answer on it");
}

/// A fingerprint pass's read of `d-x` marked, at two deaths counted: what two
/// earlier ends of the server left, and a third life reading it again.
/// Planted by hand, so the fixture holds whatever the start step does.
fn a_read_at_two_deaths(conn: &rusqlite::Connection) {
    conn.execute(
        "INSERT INTO fingerprint_reading (sha256, path, deaths, reading_at)
         VALUES ('d-x', '/srv/x/X v01.cbz', 2, datetime('now'))",
        [],
    )
    .expect("plants the read");
}

/// O638: `serve` counts a fingerprint read the server before it left marked,
/// after an end that was not a recorded clean stop, as that file's death, by
/// the time it answers: at the third it stores the file unreadable for this
/// build and deletes the record. The registry is fixed, so no pass of its own
/// runs.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_counts_a_death_the_fingerprint_pass_s_read_left_and_stores_the_file_at_the_limit() {
    let tmp = crate::test_support::Fixture::new("serve-fingerprint-deaths");
    let library = crate::test_support::library();
    a_read_at_two_deaths(&library.conn());

    served_until_it_answers(&tmp, &library).await;

    let conn = library.conn();
    let row = taiyaku_library::fingerprints::read(&conn, "d-x")
        .expect("reads the store")
        .expect("a row stored");
    assert_eq!(
        (row.outcome, row.reason.as_deref(), row.build, row.version),
        (
            taiyaku_library::fingerprints::Outcome::Unreadable,
            Some("reading it ended the server 3 times"),
            crate::about::this_build(),
            crate::fingerprint::VERSION,
        )
    );
    assert_eq!(
        taiyaku_library::fingerprints::read_records(&conn).expect("reads the records"),
        [],
        "the record gone"
    );
}

/// O638 and O456's reset: after a recorded clean stop, `serve` counts no
/// fingerprint read the stop cut, deletes every record and stores nothing,
/// by the time it answers. The twin of
/// [`serve_counts_a_death_the_fingerprint_pass_s_read_left_and_stores_the_file_at_the_limit`].
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_counts_no_fingerprint_read_a_recorded_clean_stop_cut() {
    let tmp = crate::test_support::Fixture::new("serve-fingerprint-stopped");
    let library = crate::test_support::library();
    {
        let conn = library.conn();
        a_read_at_two_deaths(&conn);
        taiyaku_library::scan::mark_started(&conn).expect("the last server's tick ran");
        assert!(
            taiyaku_library::scan::record_stop(&conn).expect("records the stop"),
            "the fixture: the stop is recorded"
        );
    }

    served_until_it_answers(&tmp, &library).await;

    let conn = library.conn();
    assert_eq!(
        taiyaku_library::fingerprints::read(&conn, "d-x").expect("reads the store"),
        None,
        "no row"
    );
    assert_eq!(
        taiyaku_library::fingerprints::read_records(&conn).expect("reads the records"),
        [],
        "no record"
    );
}

/// O456: a stopping server whose store another connection holds the write
/// lock of gives up its record of the clean stop within
/// [`crate::RECORD_STOP_WAIT`], not the store's longer busy timeout, so the
/// stop stays inside `docker stop`'s ten seconds; and the next start counts
/// that stop as a death, the read it cut included.
#[test]
fn a_stop_whose_record_the_store_s_lock_refuses_gives_up_in_time_and_counts_as_a_death() {
    let tmp = crate::test_support::Fixture::new("serve-stop-refused");
    let store = tmp.join("library.db");
    let library = taiyaku_library::Library::open(&store).expect("opens the store");
    let cut = {
        let conn = library.conn();
        let dir = tmp.join("cut");
        std::fs::create_dir_all(&dir).expect("makes the directory");
        let root = taiyaku_library::scan::add_root(&conn, &dir).expect("adds the directory");
        taiyaku_library::scan::mark_started(&conn).expect("the server's tick ran");
        taiyaku_library::scan::mark_reading(&conn, Some(root.id)).expect("marks cut as read");
        root
    };
    let holder = rusqlite::Connection::open(&store).expect("opens a second connection");
    holder
        .execute_batch("BEGIN IMMEDIATE;")
        .expect("holds the write lock");

    let began = std::time::Instant::now();
    crate::record_stop(&library);
    let waited = began.elapsed();
    holder.execute_batch("ROLLBACK;").expect("lets the lock go");
    let last = taiyaku_library::scan::count_last_end(&library.conn()).expect("reads the last end");

    assert!(
        waited < std::time::Duration::from_secs(4),
        "the record waited {waited:?}, as long as the store's busy timeout"
    );
    assert_eq!(
        last,
        taiyaku_library::scan::LastEnd::Cut(vec![taiyaku_library::scan::CutRead {
            id: cut.id,
            path: cut.path.clone(),
            cut_reads: 1
        }]),
        "the last end is a death"
    );
}

/// Spec §4: a live `serve` scans every directory that is not Off once it
/// listens, with no press and before any is due.
///
/// In memory, so the startup job holds the one connection from its first walk
/// to its derive, and a poll never reads a status between them. `multi_thread`
/// for the reason `serve_binds_the_address_and_answers_on_it` gives.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_scans_each_directory_but_an_off_one_once_it_listens() {
    let tmp = crate::test_support::Fixture::new("serve-startup-scan");
    let library = crate::test_support::library();
    let (a, b) = {
        let conn = library.conn();
        let add = |name: &str, series: &str| {
            let dir = tmp.join(name);
            crate::test_support::write_pages(&dir.join(series).join(format!("{series} - v01")), 2);
            taiyaku_library::scan::add_root(&conn, &dir)
                .expect("adds the directory")
                .id
        };
        let (a, b) = (add("a", "Alpha"), add("b", "Beta"));
        conn.execute("UPDATE root SET scan_interval_secs = 0 WHERE id = ?1", [b])
            .expect("sets b to Off");
        (a, b)
    };
    let works = crate::Works::library(&library).expect("projects the empty library");

    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = tmp.join("cache");

    let serving = tokio::spawn({
        let library = std::sync::Arc::clone(&library);
        async move {
            crate::serve(
                library,
                works,
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });

    let status = |id: i64| -> Option<String> {
        library
            .conn()
            .query_row(
                "SELECT last_scan_status FROM root WHERE id = ?1",
                [id],
                |r| r.get(0),
            )
            .expect("reads the status")
    };
    let mut scanned = false;
    for _ in 0..500 {
        if serving.is_finished() {
            break;
        }
        if status(a).as_deref() == Some("ok") {
            scanned = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    serving.abort();
    assert!(
        scanned,
        "serve never scanned a, which is not Off, within ten seconds"
    );
    assert_eq!(status(b), None, "b is Off, so serve never scanned it");
}

/// `serve` hands `ServeOptions::web` on to the router, which the router's own
/// tests cannot see: they call `build_router_serving` with a directory
/// themselves. Through a socket, a deep link answers the app's `index.html`.
///
/// `multi_thread` and the poll are `serve_binds_the_address_and_answers_on_it`'s,
/// for its reasons.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_serves_the_web_app_it_is_given() {
    let tmp = crate::test_support::Fixture::new("serve-web");
    let works = vec![crate::test_support::work(&tmp)];
    let dist = tmp.join("dist");
    std::fs::create_dir_all(&dist).expect("makes the app directory");
    std::fs::write(dist.join("index.html"), "<!doctype html><p>the app</p>")
        .expect("writes index.html");

    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = tmp.join("cache");

    let serving = tokio::spawn({
        let addr = addr.clone();
        async move {
            crate::serve(
                crate::test_support::library(),
                crate::Works::fixed(works),
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    web: Some(dist),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });

    let url = format!("http://{addr}/read/x");
    let answered = first_answer(&serving, |left| {
        ureq::get(&url)
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
            .map(|mut r| r.body_mut().read_to_string().unwrap_or_default())
    })
    .await;
    serving.abort();

    let body = answered.expect("serve must answer a deep link when it is given an app");
    assert!(body.contains("the app"), "{body}");
}

/// `serve` builds its `ServeState` from the *resolved* root, and generated
/// files really land under it.
///
/// The sibling tests assign `cache_dir` themselves, and the bind test asks for
/// `/api/works`, which writes nothing. This one goes through a socket rather
/// than a `oneshot` router: `serve` is where the resolution meets the state,
/// and a test that builds the state itself cannot see that line at all.
///
/// **Both leaves, not just the covers.** A cover exercises `cache_dir`
/// directly and a tile exercises `thumb_cache_dir`, which is derived from it —
/// so this also pins the sibling arrangement against a root that was resolved
/// rather than typed into a fixture, with real bytes on both sides.
///
/// The fixture's pages are real PNGs (`work_with_real_pages`) because both
/// routes decode: the shared two-member fixture's "jpegs" are their own
/// filenames, and every request here would 404 on the decode instead of
/// writing anything.
///
/// It also checks that `serve` *creates* the root rather than leaving the
/// first request to, which is checkable only from here, before any request
/// that would create it in passing.
///
/// `multi_thread` and the poll are `serve_binds_the_address_and_answers_on_it`'s,
/// for its reasons.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_caches_covers_and_tiles_under_the_resolved_root() {
    let (work, fixture) = crate::test_support::work_with_real_pages();
    let sha = work
        .sidecar()
        .editions
        .get("a")
        .expect("the fixture's one edition")
        .members[0]
        .sha256
        .clone();

    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);

    // Pinned by the flag under the fixture's own temp directory: the test
    // must not read the environment it happens to run under, and must not
    // be able to write into a real `$HOME`.
    let cache = fixture.path().join("cache");
    let serving = tokio::spawn({
        let addr = addr.clone();
        let cache = cache.clone();
        async move {
            crate::serve(
                crate::test_support::library(),
                crate::Works::fixed(vec![work]),
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });

    let bound = first_answer(&serving, |left| {
        ureq::get(&format!("http://{addr}/api/works"))
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
    })
    .await
    .is_some();
    // Here rather than with the assertions below: the requests between carry
    // no deadline, and against a server that never answered the first of
    // them would wait for good.
    if !bound {
        serving.abort();
        panic!("serve must bind before anything else is asserted");
    }

    // Read *before* any request that would create it lazily, which is what
    // makes it an observation of `cache_root::create` being called at all
    // rather than of `cover.rs` making the directory on its way past.
    // `serve` binds after it creates, so an answered request means it ran.
    let created_at_startup = cache.join("covers").is_dir();

    // `ureq` reports a non-2xx as an `Err` by default (see
    // `stump::http::get_bytes`, which turns that off deliberately), so the
    // status is carried as the message a failure prints rather than
    // unwrapped here.
    let cover = ureq::get(&format!("http://{addr}/opds/v1.2/works/w/a/cover"))
        .header(
            "authorization",
            crate::test_support::fixture_authorization(),
        )
        .call()
        .map(|r| r.status().as_u16())
        .map_err(|e| e.to_string());
    let tile = ureq::get(&format!("http://{addr}/api/works/w/a/pages/0/thumb"))
        .header(
            "authorization",
            crate::test_support::fixture_authorization(),
        )
        .call()
        .map(|r| r.status().as_u16())
        .map_err(|e| e.to_string());

    // Read before the assertions, so a failing one still leaves no server
    // running. The temp tree is `fixture`'s business: it goes when this
    // function returns *or* unwinds, so a failing assertion does not leak it.
    let expected_cover = crate::cover::cache_path(&cache.join("covers"), &sha, None);
    let expected_tile = crate::cover::thumb_cache_path(
        &cache.join("thumbs"),
        &sha,
        0,
        crate::cover::THUMB_LONG_EDGE,
        None,
    );
    let cover_cached = expected_cover.is_file();
    let tile_cached = expected_tile.is_file();

    serving.abort();

    assert!(
        created_at_startup,
        "Important 5: the cache root is created at startup, not by whichever request \
             first happens to want it: {}",
        cache.join("covers").display()
    );
    assert_eq!(cover, Ok(200), "the cover route must have answered");
    assert_eq!(tile, Ok(200), "the tile route must have answered");
    assert!(
        cover_cached,
        "the generated cover must be written under the root `serve` resolved, not \
             under a path baked into the state: {}",
        expected_cover.display()
    );
    assert!(
        tile_cached,
        "and the tile beside it, in the sibling `thumbs` under the same root: {}",
        expected_tile.display()
    );
}

/// **`serve` keeps a live registry current on its own.** `/api/works` is a
/// listing, so it never takes a lookup's miss path; only the refresher
/// `serve` spawns can make a volume derived after startup appear in it.
///
/// `multi_thread` for the reason
/// `serve_binds_the_address_and_answers_on_it` gives: `ureq` blocks.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_keeps_a_live_library_current_without_a_request_naming_the_work() {
    let fixture = crate::test_support::Fixture::new("serve-live");
    let library = crate::test_support::scanned_file_backed_library(&fixture);
    // Off, so no startup scan ends and starts a pass after the one waited on
    // below, which reads the store the fixture holds.
    library
        .conn()
        .execute("UPDATE root SET scan_interval_secs = 0", [])
        .expect("turns the directory Off");
    let pass = std::sync::Arc::new(crate::fingerprint_pass::Pass::live());
    let works = crate::Works::library(&library).expect("projects the scanned works");
    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = fixture.path().join("cache");

    let serving = tokio::spawn({
        let addr = addr.clone();
        let pass = std::sync::Arc::clone(&pass);
        async move {
            crate::serve(
                library,
                works,
                crate::ServeOptions {
                    addr,
                    cache: Some(cache),
                    pass: Some(pass),
                    ..crate::ServeOptions::default()
                },
            )
            .await
        }
    });
    let slug = crate::test_support::add_a_volume_elsewhere(&fixture, "Scanned - v02");

    let url = format!("http://{addr}/api/works");
    let wanted = format!("\"{slug}\"");
    let mut listed = false;
    for _ in 0..250 {
        if serving.is_finished() {
            break;
        }
        if let Ok(mut r) = ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .call()
            && r.body_mut()
                .read_to_string()
                .unwrap_or_default()
                .contains(&wanted)
        {
            listed = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    serving.abort();
    assert!(
        pass.settle(crate::test_support::SETTLE),
        "the server's pass ends"
    );
    assert!(listed, "`/api/works` never listed {slug}");
}

/// **`serve` sweeps a live library's cache on its own** (O11): a cover no
/// member holds goes without any request, and so does the member's own cover,
/// which is over `cache_max` alone and goes only if the cap reaches the sweep.
/// Of two staging files, the one dated an hour before the start goes and the
/// one dated an hour ahead stays, so the cut-off is taken at the start.
#[tokio::test]
async fn serve_sweeps_a_live_library_s_cache_once_it_is_listening() {
    let fixture = crate::test_support::Fixture::new("serve-sweeps");
    let library = crate::test_support::scanned_file_backed_library(&fixture);
    // Off, so no startup scan ends and starts a pass after the one waited on
    // below, which reads the store the fixture holds.
    library
        .conn()
        .execute("UPDATE root SET scan_interval_secs = 0", [])
        .expect("turns the directory Off");
    let pass = std::sync::Arc::new(crate::fingerprint_pass::Pass::live());
    let works = crate::Works::library(&library).expect("projects the scanned works");
    let digest: String = library
        .conn()
        .query_row("SELECT sha256 FROM member", [], |row| row.get(0))
        .expect("reads the one member's digest");
    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let cache = fixture.path().join("cache");
    let covers = cache.join("covers");
    let unheld = crate::cover::cache_path(&covers, &"0123456789abcdef".repeat(4), None);
    let held = crate::cover::cache_path(&covers, &digest, None);
    std::fs::create_dir_all(&covers).expect("makes the covers directory");
    std::fs::write(&unheld, b"x").expect("plants an unheld cover");
    std::fs::write(&held, [0; 100]).expect("plants the member's cover");
    let (leftover, young) = (
        taiyaku_read::atomic::temp_path(&held, "jpg"),
        taiyaku_read::atomic::temp_path(&held, "jpg"),
    );
    let (now, hour) = (
        std::time::SystemTime::now(),
        std::time::Duration::from_secs(3600),
    );
    for (staging, modified) in [(&leftover, now - hour), (&young, now + hour)] {
        std::fs::write(staging, b"x").expect("plants a staging file");
        std::fs::File::options()
            .write(true)
            .open(staging)
            .and_then(|file| file.set_modified(modified))
            .expect("dates a staging file");
    }

    let served = std::sync::Arc::clone(&pass);
    let serving = tokio::spawn(async move {
        crate::serve(
            library,
            works,
            crate::ServeOptions {
                addr,
                cache: Some(cache),
                cache_max: 99,
                pass: Some(served),
                ..crate::ServeOptions::default()
            },
        )
        .await
    });
    for _ in 0..250 {
        if serving.is_finished() || !(unheld.exists() || held.exists() || leftover.exists()) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    serving.abort();
    assert!(
        pass.settle(crate::test_support::SETTLE),
        "the server's pass ends"
    );
    assert!(!unheld.exists(), "{} was never swept", unheld.display());
    assert!(!held.exists(), "{} was never evicted", held.display());
    assert!(!leftover.exists(), "{} was never swept", leftover.display());
    assert!(young.exists(), "{} was swept", young.display());
}

/// A running server sweeps again after its start: a session that has expired
/// and a login-attempt window that has lapsed, both planted once the server
/// answers and so after the sweep above its bind, go with no restart.
/// `multi_thread` and the poll are `serve_binds_the_address_and_answers_on_it`'s.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_sweeps_expired_sessions_and_lapsed_login_attempts_while_it_runs() {
    let tmp = crate::test_support::Fixture::new("serve-sweeps-running");
    let works = vec![crate::test_support::work(&tmp)];
    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let library = crate::test_support::library();
    let planted = |library: &taiyaku_library::Library| -> i64 {
        library
            .conn()
            .query_row(
                "SELECT (SELECT COUNT(*) FROM session WHERE token_sha256 = 'expired')
                      + (SELECT COUNT(*) FROM login_attempt WHERE key = 'lapsed')",
                [],
                |row| row.get(0),
            )
            .expect("counts the planted rows")
    };

    let serving = tokio::spawn({
        let options = crate::ServeOptions {
            addr: addr.clone(),
            cache: Some(tmp.join("cache")),
            sweep_every: Some(std::time::Duration::from_millis(50)),
            ..crate::ServeOptions::default()
        };
        let library = std::sync::Arc::clone(&library);
        async move { crate::serve(library, crate::Works::fixed(works), options).await }
    });
    let url = format!("http://{addr}/api/works");
    first_answer(&serving, |left| {
        ureq::get(&url)
            .header(
                "authorization",
                crate::test_support::fixture_authorization(),
            )
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
    })
    .await
    .expect("serve answers");
    library
        .conn()
        .execute_batch(
            "INSERT INTO session (token_sha256, user_id, expires)
             VALUES ('expired', 1, datetime('now', '-1 hour'));
             INSERT INTO login_attempt (key, window_start, count)
             VALUES ('lapsed', datetime('now', '-1 day'), 3);",
        )
        .expect("plants an expired session and a lapsed window");
    assert_eq!(planted(&library), 2, "the fixture: both rows are planted");

    let deadline = std::time::Instant::now() + SERVE_ANSWERS_WITHIN;
    while planted(&library) > 0 && std::time::Instant::now() < deadline {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    serving.abort();

    assert_eq!(
        planted(&library),
        0,
        "the rows a running server left unswept"
    );
}

/// `serve` sweeps idle visitors at its start, without `--demo` too: the hourly
/// sweep is an hour away, and a server restarted daily would seldom reach it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_deletes_idle_visitors_at_its_start() {
    let tmp = crate::test_support::Fixture::new("serve-sweeps-visitors");
    let works = vec![crate::test_support::work(&tmp)];
    let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("a free port");
    let addr = probe.local_addr().unwrap().to_string();
    drop(probe);
    let library = crate::test_support::library();
    {
        let conn = library.conn();
        taiyaku_library::account::open_visit(
            &conn,
            library.progress_order(),
            "t",
            None,
            None,
            taiyaku_library::account::VISITORS_AT_MOST,
        )
        .expect("lets a visitor in");
        conn.execute(
            "UPDATE session SET last_seen = datetime('now', '-26 hours')",
            [],
        )
        .expect("backdates the visit");
    }

    let serving = tokio::spawn({
        let options = crate::ServeOptions {
            addr: addr.clone(),
            cache: Some(tmp.join("cache")),
            ..crate::ServeOptions::default()
        };
        let library = std::sync::Arc::clone(&library);
        async move { crate::serve(library, crate::Works::fixed(works), options).await }
    });
    let url = format!("http://{addr}/api/demo");
    first_answer(&serving, |left| {
        ureq::get(&url)
            .config()
            .timeout_global(Some(left))
            .build()
            .call()
    })
    .await
    .expect("serve answers");
    serving.abort();

    assert_eq!(
        taiyaku_library::account::visitors(&library.conn()),
        Ok(0),
        "the idle visitor outlived the start"
    );
}

/// Every connection [`serve`]'s listener accepts has `TCP_NODELAY` set.
#[tokio::test]
async fn every_connection_the_listener_accepts_is_sent_without_delay() {
    use axum::serve::Listener;
    let mut listener = super::listen("127.0.0.1:0").await.expect("a loopback port");
    let addr = listener.local_addr().unwrap();
    let mut held = Vec::new();
    for _ in 0..2 {
        held.push(tokio::net::TcpStream::connect(addr).await.unwrap());
        let (accepted, _) = listener.accept().await;
        assert!(
            accepted.nodelay().unwrap(),
            "an accepted connection has TCP_NODELAY set"
        );
    }
}

taiyaku_read::pdf_helper_entry!();

/// A PDF this crate's tests copy is read by a real helper started as this
/// test binary, whose `__pdf-helper` is no subcommand. A build that reads no
/// PDF refuses the copy, naming the feature it was built without.
#[test]
fn a_pdf_reads_through_this_test_binarys_helper() {
    use taiyaku_read::test_support::{TempDir, copy_pdf_fixture, pdf_helpers_started};
    let dir = TempDir::new("serve-pdf-helper");
    let path = copy_pdf_fixture("colours.pdf", &dir.join("colours.pdf"));
    let pages = taiyaku_read::member_pages(&path);
    if taiyaku_read::Format::Pdf.is_readable() {
        assert_eq!(pages, Ok(5));
        assert_eq!(pdf_helpers_started(&path), 1);
    } else {
        let error = pages.unwrap_err();
        assert!(error.contains("pdf-hayro"), "{error}");
    }
}

/// A visitor uses a `--demo` server that has no password, so the warning that
/// every route refuses would be untrue of it.
#[test]
fn the_warning_of_no_password_says_who_a_demo_lets_in() {
    assert_eq!(
        crate::no_password_warning(false),
        "WARNING: this library has no account with a password, so every route will \
         answer 401. Run `taiyaku library user promote <name>` against the same \
         --db to set one — it promotes the account this library already has, so \
         every note and reading position already recorded belongs to it."
    );

    let demo = crate::no_password_warning(true);
    assert!(!demo.contains("401"), "{demo}");
    assert!(demo.contains("visitors --demo lets in"), "{demo}");
    assert!(
        demo.contains("library user promote <name>"),
        "the advice is the same: {demo}"
    );
}
