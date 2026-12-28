use super::*;
use crate::curation::tests::a_file_backed_library;
use crate::test_support::{self, Fixture, get_json, send_json};
use axum::Router;
use axum::http::{Method, StatusCode};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Barrier, Mutex, mpsc};
use std::time::Duration;
use taiyaku_library::proposal_processing::{self as processing, Outcome};
use taiyaku_library::{Library, proposals};

const WAIT: Duration = Duration::from_secs(5);

fn fixture(label: &str, pairs: usize) -> (Router, Arc<ServeState>, Fixture, Vec<i64>) {
    let (fixture, library, _) = a_file_backed_library(label);
    if pairs > 1 {
        for (index, title) in ["Oshi no Ko", "Bocchi the Rock"]
            .into_iter()
            .take(pairs - 1)
            .enumerate()
        {
            let tree = fixture.join(format!("tree-{index}"));
            for (pages, name) in
                (4 + index * 2..).zip([title.to_owned(), format!("{title} - Full Color Edition")])
            {
                test_support::write_pages(&tree.join(&name).join(format!("{name} - v01")), pages);
            }
            let conn = library.conn();
            let root = taiyaku_library::scan::add_root(&conn, &tree).expect("second root");
            taiyaku_library::scan::scan_root(&conn, &root).expect("second scan");
            taiyaku_library::derive::derive(&conn).expect("derive both roots");
        }
    }
    let mut ids = proposals::open(&library.conn(), 0.0)
        .expect("read proposals")
        .into_iter()
        .map(|proposal| proposal.id)
        .collect::<Vec<_>>();
    ids.sort_unstable();
    assert_eq!(ids.len(), pairs);
    let (router, state) = live(Arc::new(library), &fixture);
    (router, state, fixture, ids)
}

fn live(library: Arc<Library>, fixture: &Fixture) -> (Router, Arc<ServeState>) {
    let works = crate::Works::library(&library).expect("project the works");
    test_support::router_over(library, works, fixture)
}

fn queued(state: &ServeState, id: i64) -> (i64, i64) {
    let conn = state.library.conn();
    let rule = proposals::preview(&conn, id).expect("preview");
    match proposals::accept_queued(&conn, id, &rule).expect("accept") {
        proposals::Offer::Made(accepted) => accepted,
        proposals::Offer::Refused(why) => panic!("refused fixture proposal: {why}"),
    }
}

async fn accept(router: &Router, id: i64, sequence: i64) {
    let path = format!("/api/library/proposals/{id}");
    let rule = get_json(router, &path).await["rule"].clone();
    let response = send_json(router, Method::POST, &format!("{path}/accept"), &rule).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let body: serde_json::Value = serde_json::from_str(&body).expect("accepted JSON");
    assert_eq!(body["sequence"], sequence);
}

async fn retry(router: &Router, sequence: i64) -> StatusCode {
    send_json(
        router,
        Method::POST,
        "/api/library/proposals/retry",
        &serde_json::json!({ "sequence": sequence }),
    )
    .await
    .status()
}

fn sql(state: &ServeState, sql: &str) {
    state.library.conn().execute_batch(sql).expect(sql);
}

fn update(state: &ServeState) -> ProposalUpdate {
    state.jobs_ended.proposals.snapshot()
}

fn settled(state: &ServeState) -> ProposalUpdate {
    assert!(
        state.jobs_ended.proposals.settle(WAIT),
        "worker did not go idle"
    );
    update(state)
}

fn observe(state: &ServeState) -> Arc<Mutex<Vec<(std::thread::ThreadId, i64)>>> {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let writer = Arc::clone(&seen);
    state.jobs_ended.proposals.set_hook(move |event| {
        if let Event::Applying(through) = event {
            writer
                .lock()
                .unwrap()
                .push((std::thread::current().id(), through));
        }
    });
    seen
}

#[tokio::test]
async fn coalesces_before_cutoff() {
    let (router, state, _fixture, ids) = fixture("proposal-coalesced", 2);
    let seen = observe(&state);
    {
        let _job = state.library_job.lock().unwrap();
        accept(&router, ids[0], 1).await;
        accept(&router, ids[1], 2).await;
        let waiting = get_json(&router, "/api/library/scans").await;
        assert_eq!(waiting["proposal_update"]["phase"], "waiting");
        assert_eq!(waiting["proposal_update"]["requested"], 2);
        assert!(waiting["proposal_update"]["applying_through"].is_null());
    }
    let finished = settled(&state);
    assert_eq!(finished.completed, 2);
    let batch = finished.latest.unwrap();
    assert_eq!((batch.first, batch.through), (1, 2));
    assert_eq!(seen.lock().unwrap().len(), 1);
    assert_eq!(state.works.len(), 2);
}

#[tokio::test]
async fn peer_completion_refreshes_the_local_catalog() {
    let (first_router, first, fixture, ids) = fixture("proposal-peer-completion", 2);
    let db = first.library.path().unwrap();
    let (second_router, second) = live(Arc::new(Library::open(db).unwrap()), &fixture);
    let second_job = second.library_job.lock().unwrap();
    let first_job = first.library_job.lock().unwrap();
    let second_passes = observe(&second);
    accept(&first_router, ids[0], 1).await;
    accept(&second_router, ids[1], 2).await;
    drop(first_job);
    assert_eq!(settled(&first).completed, 2);
    assert_eq!(update(&second).completed, 0);
    let before = get_json(&second_router, "/api/works").await;
    assert_eq!(before.as_array().map(Vec::len), Some(4), "{before}");
    drop(second_job);

    assert_eq!(settled(&second).completed, 2);
    let after = get_json(&second_router, "/api/works").await;
    assert_eq!(after.as_array().map(Vec::len), Some(2), "{after}");
    assert!(
        second_passes.lock().unwrap().is_empty(),
        "the peer did the derive"
    );
    assert_eq!(second.jobs_ended.ended.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn peer_completion_waits_for_a_successful_local_refresh() {
    let (router, second, fixture, ids) = fixture("proposal-peer-refresh-failure", 1);
    let db = second.library.path().unwrap();
    let (_first_router, first) = live(Arc::new(Library::open(db).unwrap()), &fixture);
    let second_job = second.library_job.lock().unwrap();
    let second_passes = observe(&second);
    accept(&router, ids[0], 1).await;
    kick(&first);
    assert_eq!(settled(&first).completed, 1);
    sql(&second, "DELETE FROM structure_version");
    drop(second_job);

    let failed = settled(&second);
    assert_eq!(failed.completed, 0);
    assert_eq!(failed.phase, Phase::Failed);
    assert_eq!(failed.problem.unwrap().outcome, Outcome::RefreshFailed);
    let feed = get_json(&router, "/api/library/scans").await;
    assert_eq!(feed["proposal_update"]["retryable_through"], 1);
    assert_eq!(second.works.len(), 2);

    sql(&second, "INSERT INTO structure_version VALUES (1, 10000)");
    assert_eq!(retry(&router, 1).await, StatusCode::NO_CONTENT);
    assert_eq!(settled(&second).completed, 1);
    assert_eq!(second.works.len(), 1);
    assert!(second_passes.lock().unwrap().is_empty());
}

#[tokio::test]
async fn retry_catches_up_after_a_peer_accepts_beyond_a_local_refresh_failure() {
    for (sequence, peer_completed) in [(1, false), (2, false), (2, true)] {
        let (router, second, fixture, ids) = fixture("proposal-retry-after-peer-request", 2);
        let db = second.library.path().unwrap();
        let (_first_router, first) = live(Arc::new(Library::open(db).unwrap()), &fixture);
        let second_job = second.library_job.lock().unwrap();
        accept(&router, ids[0], 1).await;
        kick(&first);
        assert_eq!(settled(&first).completed, 1);
        sql(&second, "DELETE FROM structure_version");
        drop(second_job);
        let failed = settled(&second);
        assert_eq!((failed.requested, failed.completed), (1, 0));
        assert_eq!(failed.problem.unwrap().outcome, Outcome::RefreshFailed);

        assert_eq!(queued(&first, ids[1]).1, 2);
        sql(&second, "INSERT INTO structure_version VALUES (1, 10000)");
        if peer_completed {
            kick(&first);
            assert_eq!(settled(&first).completed, 2);
        }
        let second_job = second.library_job.lock().unwrap();
        assert_eq!(retry(&router, sequence).await, StatusCode::CONFLICT);
        let feed = get_json(&router, "/api/library/scans").await;
        assert_eq!(feed["proposal_update"]["requested"], 2);
        assert_eq!(feed["proposal_update"]["completed"], 0);
        assert_eq!(feed["proposal_update"]["phase"], "waiting");
        drop(second_job);
        assert_eq!(settled(&second).completed, 2);
        assert_eq!(second.works.len(), 2);
    }
}

#[test]
fn startup_serializes_catalog_warnings_with_peer_completion() {
    let (_router, first, fixture, ids) = fixture("proposal-startup-catalog-warning", 2);
    let db = first.library.path().unwrap();
    let (_second_router, second) = live(Arc::new(Library::open(db).unwrap()), &fixture);
    assert_eq!(queued(&first, ids[0]).1, 1);
    kick(&first);
    assert_eq!(settled(&first).completed, 1);

    let (at_refresh, refreshing) = mpsc::channel();
    let (resume, resumed) = mpsc::channel();
    let mut first_refresh = true;
    second.jobs_ended.proposals.set_hook(move |event| {
        if event == Event::BeforeRefresh && first_refresh {
            first_refresh = false;
            at_refresh.send(()).unwrap();
            resumed.recv_timeout(WAIT).unwrap();
        }
    });
    let starting = Arc::clone(&second);
    let startup = std::thread::spawn(move || startup(&starting));
    refreshing.recv_timeout(WAIT).unwrap();

    // A peer that can take the lease finishes its next batch before the
    // starting server projects its catalog.
    let working = first.library.working().unwrap();
    let peer_lease = first.library.derive_lease(lease::Wait::No).unwrap();
    let advanced = peer_lease.is_some();
    if let Some(peer_lease) = peer_lease {
        peer_lease.holding(|| {
            assert_eq!(queued(&first, ids[1]).1, 2);
            taiyaku_library::derive::derive_with(
                &working,
                taiyaku_library::derive::Documents::Reconcile,
            )
            .expect("the peer derives the newer batch");
            processing::finish(
                &working,
                &Batch {
                    first: 2,
                    through: 2,
                    outcome: Outcome::Updated,
                    messages: Vec::new(),
                },
            )
            .expect("the peer records completion under the lease");
        });
    }
    drop(working);
    sql(
        &first,
        "UPDATE work SET reading = 'sideways' WHERE slug = 'go-toubun-no-hanayome-v01'",
    );
    resume.send(()).unwrap();
    startup.join().unwrap();

    let observed = settled(&second);
    let observed_cutoff = if advanced { 2 } else { 1 };
    assert_eq!(observed.completed, observed_cutoff);
    let batch = observed.latest.unwrap();
    assert_eq!(batch.through, observed_cutoff);
    assert!(
        batch
            .messages
            .join(" ")
            .contains("Catalog entry kept: `go-toubun-no-hanayome-v01`")
    );
    assert_eq!(observed.problem, Some(batch));
    assert!(
        !advanced,
        "the peer could take the lease during startup observation"
    );
}

#[tokio::test]
async fn first_poll_does_not_count_startup_history_as_pending() {
    for pending in [false, true] {
        let (_router, peer, fixture, ids) = fixture("proposal-startup-baseline", 2);
        let (router, starting) = live(
            Arc::new(Library::open(peer.library.path().unwrap()).unwrap()),
            &fixture,
        );
        assert_eq!(queued(&peer, ids[0]).1, 1);
        kick(&peer);
        assert_eq!(settled(&peer).completed, 1);
        if pending {
            assert_eq!(queued(&peer, ids[1]).1, 2);
        }

        let lease = peer.library.derive_lease(lease::Wait::No).unwrap().unwrap();
        startup(&starting);
        let first_poll = get_json(&router, "/api/library/scans").await;
        let update = &first_poll["proposal_update"];
        assert_eq!(update["phase"], if pending { "waiting" } else { "idle" });
        assert_eq!(update["requested"], 1 + i64::from(pending));
        assert_eq!(update["startup_completed"], 1);
        assert_eq!(update["completed"], 0, "the local catalog is still stale");
        assert!(update["latest"].is_null());
        assert_eq!(starting.works.len(), 4);
        drop(lease);

        assert_eq!(settled(&starting).completed, 1 + i64::from(pending));
        assert_eq!(starting.works.len(), 3 - usize::from(pending));
    }
}

#[tokio::test]
async fn startup_publishes_earlier_completion_when_pending_batch_refresh_fails() {
    let (_router, first, fixture, ids) = fixture("proposal-startup-pending-refresh-failure", 2);
    let db = first.library.path().unwrap();
    let (router, starting) = live(Arc::new(Library::open(db).unwrap()), &fixture);
    assert_eq!(queued(&first, ids[0]).1, 1);
    kick(&first);
    assert_eq!(settled(&first).completed, 1);
    assert_eq!(queued(&first, ids[1]).1, 2);

    let library = Arc::downgrade(&starting.library);
    let mut applying_pending = false;
    starting.jobs_ended.proposals.set_hook(move |event| {
        if event == Event::Applying(2) {
            applying_pending = true;
        }
        if event == Event::BeforeRefresh && applying_pending {
            library
                .upgrade()
                .unwrap()
                .conn()
                .execute("DELETE FROM structure_version", [])
                .unwrap();
        }
    });

    startup(&starting);
    let failed = settled(&starting);
    assert_eq!(failed.phase, Phase::Failed);
    let batch = failed.latest.unwrap();
    assert_eq!(
        (batch.first, batch.through, batch.outcome),
        (2, 2, Outcome::RefreshFailed)
    );
    let feed = get_json(&router, "/api/library/scans").await;
    assert_eq!(feed["proposal_update"]["completed"], 1);
}

#[tokio::test]
async fn peer_completion_reports_locally_kept_catalog_entries() {
    let (router, second, fixture, ids) = fixture("proposal-peer-kept-warning", 2);
    let db = second.library.path().unwrap();
    let (_first_router, first) = live(Arc::new(Library::open(db).unwrap()), &fixture);
    let second_job = second.library_job.lock().unwrap();
    accept(&router, ids[0], 1).await;
    kick(&first);
    let clean = settled(&first).latest.unwrap();
    assert_eq!(clean.through, 1);
    assert!(clean.messages.is_empty());
    sql(
        &second,
        "UPDATE work SET reading = 'sideways' WHERE slug = 'go-toubun-no-hanayome-v01'",
    );
    drop(second_job);

    let warned = settled(&second);
    assert_eq!(warned.completed, 1);
    let batch = warned.latest.unwrap();
    assert_eq!(
        (batch.first, batch.through, batch.outcome),
        (1, 1, Outcome::Updated)
    );
    assert!(
        batch
            .messages
            .join(" ")
            .contains("Catalog entry kept: `go-toubun-no-hanayome-v01`")
    );
    assert_eq!(warned.problem, Some(batch.clone()));
    assert!(
        processing::read(&first.library.conn())
            .unwrap()
            .problem
            .is_none()
    );

    sql(
        &second,
        "UPDATE work SET reading = 'rtl' WHERE slug = 'go-toubun-no-hanayome-v01'",
    );
    accept(&router, ids[1], 2).await;
    let done = settled(&second);
    assert_eq!(done.completed, 2);
    assert!(done.latest.unwrap().messages.is_empty());
    assert_eq!(done.problem, Some(batch));
}

#[tokio::test]
async fn retries_a_failed_lease_after_repair() {
    let (router, state, fixture, ids) = fixture("proposal-repair-lease", 1);
    let db = state.library.path().unwrap();
    let lock = db.with_file_name("library.db.derive-lock");
    std::fs::write(&lock, b"not a sqlite database").unwrap();
    accept(&router, ids[0], 1).await;
    let failed = settled(&state);
    assert_eq!(failed.phase, Phase::Failed);
    assert_eq!(failed.completed, 0);
    let feed = get_json(&router, "/api/library/scans").await;
    assert_eq!(feed["proposal_update"]["retryable_through"], 1);
    let failure = failed.problem.unwrap();
    assert_eq!(
        (failure.through, failure.outcome),
        (1, Outcome::DeriveFailed)
    );
    // An align suggestion's accept queues the same update and writes no rule.
    assert!(
        failure.messages[0].starts_with(
            "The decision is saved, but the library update could not take the derive lease: "
        ),
        "{:?}",
        failure.messages
    );
    assert!(failure.messages.join(" ").contains("derive lock file"));
    assert_eq!(state.works.len(), 2);
    let stored = processing::read(&state.library.conn()).unwrap();
    assert_eq!(
        (stored.requested, stored.completed, stored.failed_through),
        (1, 0, None)
    );
    assert_eq!(retry(&router, 2).await, StatusCode::CONFLICT);

    std::fs::rename(&lock, fixture.join("broken-lock")).unwrap();
    let other = Library::open(db).unwrap();
    let lease = other.derive_lease(lease::Wait::No).unwrap().unwrap();
    assert_eq!(retry(&router, 1).await, StatusCode::NO_CONTENT);
    assert_eq!(retry(&router, 1).await, StatusCode::CONFLICT);
    assert_eq!(update(&state).completed, 0);
    drop(lease);
    assert_eq!(settled(&state).completed, 1);
    assert_eq!(state.works.len(), 1);
}

#[tokio::test]
async fn accept_during_apply_and_exit() {
    let (router, state, _fixture, ids) = fixture("proposal-while-applying-and-exiting", 3);
    let (at, from_worker) = mpsc::channel();
    let release = Arc::new(Barrier::new(2));
    let worker_release = Arc::clone(&release);
    let mut first_exit = true;
    state.jobs_ended.proposals.set_hook(move |event| {
        at.send((std::thread::current().id(), event)).unwrap();
        if event == Event::Applying(1) || (event == Event::BeforeIdle && first_exit) {
            if event == Event::BeforeIdle {
                first_exit = false;
            }
            worker_release.wait();
        }
    });

    accept(&router, ids[0], 1).await;
    let (worker, event) = from_worker.recv_timeout(WAIT).unwrap();
    assert_eq!(event, Event::Applying(1));
    accept(&router, ids[1], 2).await;
    let applying = update(&state);
    assert_eq!(
        (applying.requested, applying.applying_through),
        (2, Some(1))
    );
    release.wait();
    assert_eq!(
        from_worker.recv_timeout(WAIT).unwrap(),
        (worker, Event::BeforeRefresh)
    );
    assert_eq!(
        from_worker.recv_timeout(WAIT).unwrap(),
        (worker, Event::Applying(2))
    );
    assert_eq!(
        from_worker.recv_timeout(WAIT).unwrap(),
        (worker, Event::BeforeRefresh)
    );
    assert_eq!(
        from_worker.recv_timeout(WAIT).unwrap(),
        (worker, Event::BeforeIdle)
    );
    accept(&router, ids[2], 3).await;
    assert_eq!(update(&state).completed, 2);
    release.wait();

    assert_eq!(
        from_worker.recv_timeout(WAIT).unwrap(),
        (worker, Event::Applying(3))
    );
    assert_eq!(settled(&state).completed, 3);
    assert_eq!(state.works.len(), 3);
}

#[tokio::test]
async fn restart_resumes_only_pending() {
    let (router, before, fixture, ids) = fixture("proposal-restart", 2);
    let db = before.library.path().unwrap().to_owned();
    queued(&before, ids[0]);
    processing::finish(
        &before.library.conn(),
        &Batch {
            first: 1,
            through: 1,
            outcome: Outcome::DeriveFailed,
            messages: vec!["saved failure".into()],
        },
    )
    .unwrap();
    drop((router, before));
    let (router, restarted) = live(Arc::new(Library::open(&db).unwrap()), &fixture);
    let seen = observe(&restarted);
    startup(&restarted);
    let paused = settled(&restarted);
    assert_eq!(paused.phase, Phase::Failed);
    assert_eq!(paused.latest.unwrap().messages, ["saved failure"]);
    assert!(seen.lock().unwrap().is_empty());

    queued(&restarted, ids[1]);
    sql(&restarted, "UPDATE root SET scan_interval_secs = 0");
    drop((router, restarted));
    let library = Arc::new(Library::open(&db).unwrap());
    let works = crate::Works::library(&library).unwrap();
    let stop = Arc::new(tokio::sync::Notify::new());
    let serving = tokio::spawn(crate::serve(
        Arc::clone(&library),
        works,
        crate::ServeOptions {
            addr: "127.0.0.1:0".to_owned(),
            cache: Some(fixture.join("cache")),
            pass: Some(Arc::default()),
            matches: Some(Arc::default()),
            stop: Some(Arc::clone(&stop)),
            ..Default::default()
        },
    ));
    let done = tokio::time::timeout(WAIT, async {
        loop {
            let library = Arc::clone(&library);
            let stored = tokio::task::spawn_blocking(move || processing::read(&library.conn()))
                .await
                .unwrap()
                .unwrap();
            if stored.completed == 2 {
                break stored;
            }
        }
    })
    .await
    .expect("serve resumes pending updates even with scans off");
    assert_eq!(done.problem.unwrap().through, 1);
    stop.notify_one();
    serving.await.unwrap().unwrap();
}

#[tokio::test]
async fn changed_rules_stay_changed() {
    let (router, state, fixture, ids) = fixture("proposal-live-rules", 2);
    {
        let _job = state.library_job.lock().unwrap();
        accept(&router, ids[0], 1).await;
        sql(&state,
            "UPDATE rule SET set_edition_key = 'edited', set_language = 'ja' WHERE note LIKE 'accepted%';
             UPDATE root SET keeps_documents = 1 WHERE id = 1;");
        {
            let conn = state.library.conn();
            let colour = conn
                .query_row(
                    "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
                   WHERE m.path LIKE '%Go-Toubun no Hanayome - Full Color Edition%'",
                    [],
                    |row| row.get(0),
                )
                .expect("the work being folded");
            let mut doc = taiyaku_library::librarydoc::of(&conn, colour).unwrap();
            doc.title = Some("Hand title".into());
            taiyaku_library::librarydoc::apply(&conn, colour, &doc).unwrap();
            taiyaku_library::hand::save(&conn, colour).unwrap();
        }
        accept(&router, ids[1], 2).await;
        test_support::write_pages(
            &fixture
                .join("tree-0")
                .join("Oshi no Ko")
                .join("Oshi no Ko - v02"),
            7,
        );
        let conn = state.library.conn();
        let root = taiyaku_library::scan::roots(&conn)
            .unwrap()
            .into_iter()
            .find(|root| root.id == 2)
            .expect("second root");
        taiyaku_library::scan::scan_root(&conn, &root).expect("walk before the pause");
        drop(conn);
        sql(
            &state,
            "UPDATE root SET paused_at = '2026-12-15' WHERE id = 2;",
        );
    }
    assert_eq!(settled(&state).completed, 2);
    let works = state.works.snapshot();
    assert_eq!(
        works.len(),
        2,
        "the newly walked volume stays unpublished while paused"
    );
    let joined = works
        .iter()
        .find(|work| work.sidecar().editions.contains_key("edited"))
        .expect("the current rule's edition is served");
    let sidecar = joined.sidecar();
    assert_eq!(sidecar.editions.len(), 2);
    assert_eq!(sidecar.work.title, "Hand title");
    assert!(!sidecar.editions.contains_key("full-color-edition"));

    let conn = state.library.conn();
    let work_id = conn
        .query_row("SELECT id FROM work WHERE slug = ?1", [&joined.id], |row| {
            row.get(0)
        })
        .unwrap();
    let path = taiyaku_library::hand::path_for(&conn, work_id)
        .unwrap()
        .expect("joined document path");
    let document = std::fs::read_to_string(path).expect("carried manual title is saved to disk");
    let document: taiyaku_library::librarydoc::LibraryDoc =
        serde_json::from_str(&document).unwrap();
    assert_eq!(document.title.as_deref(), Some("Hand title"));
}

#[tokio::test]
async fn warnings_remain_visible_after_a_clean_batch() {
    let (router, state, _fixture, ids) = fixture("proposal-warning-history", 2);
    sql(
        &state,
        "UPDATE work SET title_hand = 'First title' WHERE id = 1;
                 UPDATE work SET title_hand = 'Second title' WHERE id = 2;",
    );
    let library = Arc::downgrade(&state.library);
    let mut first = true;
    state.jobs_ended.proposals.set_hook(move |event| {
        if event == Event::BeforeRefresh && first {
            first = false;
            library
                .upgrade()
                .unwrap()
                .conn()
                .execute("UPDATE work SET reading = 'sideways' WHERE id = 1", [])
                .unwrap();
        }
    });
    accept(&router, ids[0], 1).await;
    let with_warnings = settled(&state);
    let warned = with_warnings.latest.unwrap();
    assert_eq!(
        (with_warnings.completed, warned.outcome),
        (1, Outcome::Updated)
    );
    let messages = warned.messages.join(" ");
    assert!(
        messages.contains("First title") && messages.contains("Second title"),
        "{messages}"
    );
    assert!(
        messages.contains("Catalog entry kept") && messages.contains("sideways"),
        "{messages}"
    );
    assert_eq!(with_warnings.problem, Some(warned.clone()));

    sql(
        &state,
        "UPDATE work SET reading = 'rtl', title_hand = NULL WHERE id IN (1, 2);",
    );
    accept(&router, ids[1], 2).await;
    let clean = settled(&state);
    assert_eq!(clean.completed, 2);
    assert!(clean.latest.unwrap().messages.is_empty());
    assert_eq!(clean.problem, Some(warned));
}

#[tokio::test]
async fn batch_report_names_unwritable_hand_documents() {
    let (router, state, fixture, ids) = fixture("proposal-unwritable-document", 1);
    sql(&state, "UPDATE root SET keeps_documents = 1");
    {
        let conn = state.library.conn();
        let work_id = conn
            .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |r| r.get(0))
            .unwrap();
        let mut doc = taiyaku_library::librarydoc::of(&conn, work_id).unwrap();
        doc.title = Some("Hand title".into());
        taiyaku_library::librarydoc::apply(&conn, work_id, &doc).unwrap();
        assert!(
            taiyaku_library::hand::save(&conn, work_id)
                .unwrap()
                .persisted
        );
    }
    let metadata = fixture.join("tree/.taiyaku");
    std::fs::rename(&metadata, fixture.join("saved-metadata")).unwrap();
    std::fs::write(&metadata, "a file where the metadata directory should be").unwrap();

    accept(&router, ids[0], 1).await;
    assert_eq!(settled(&state).completed, 1);
    let feed = get_json(&router, "/api/library/scans").await;
    let update = &feed["proposal_update"];
    assert_eq!(update["latest"]["outcome"], "updated");
    assert!(
        update["latest"]["messages"]
            .to_string()
            .contains("Could not write library metadata:"),
        "{update}"
    );
    assert_eq!(update["problem"], update["latest"]);
}

#[tokio::test]
async fn cannot_publish_completion_if_saving_the_result_fails() {
    let (router, state, _fixture, ids) = fixture("proposal-store-unavailable", 1);
    let seen = observe(&state);
    sql(
        &state,
        "CREATE TRIGGER reject_batch BEFORE UPDATE OF latest ON proposal_processing
         BEGIN SELECT RAISE(ABORT, 'cannot save batch'); END;",
    );
    accept(&router, ids[0], 1).await;
    let failed = settled(&state);
    assert_eq!(failed.phase, Phase::Failed);
    assert_eq!((failed.requested, failed.completed), (1, 0));
    assert!(failed.latest.is_none());
    assert!(
        failed
            .problem
            .unwrap()
            .messages
            .join(" ")
            .contains("cannot save batch")
    );
    assert_eq!(
        seen.lock().unwrap().len(),
        1,
        "a storage failure does not spin"
    );
    assert_eq!(state.works.len(), 1);

    let stored = processing::read(&state.library.conn()).unwrap();
    assert_eq!(stored.completed, 0);
    assert!(stored.latest.is_none());
    let feed = get_json(&router, "/api/library/scans").await;
    assert_eq!(feed["proposal_update"]["retryable_through"], 1);
    assert_eq!(retry(&router, 2).await, StatusCode::CONFLICT);

    {
        let _job = state.library_job.lock().unwrap();
        assert_eq!(retry(&router, 1).await, StatusCode::NO_CONTENT);
        assert_eq!(retry(&router, 1).await, StatusCode::CONFLICT);
    }
    assert_eq!(settled(&state).phase, Phase::Failed);
    let feed = get_json(&router, "/api/library/scans").await;
    let update = &feed["proposal_update"];
    assert_eq!(update["completed"], 0);
    assert_eq!(update["retryable_through"], 1);
    assert!(
        update["problem"]["messages"]
            .to_string()
            .contains("cannot save batch")
    );
    assert_eq!(seen.lock().unwrap().len(), 2);

    sql(&state, "DROP TRIGGER reject_batch");
    assert_eq!(retry(&router, 1).await, StatusCode::NO_CONTENT);
    assert_eq!(settled(&state).completed, 1);
    assert_eq!(seen.lock().unwrap().len(), 3);
    assert_eq!(retry(&router, 1).await, StatusCode::CONFLICT);
}

#[tokio::test]
async fn storage_retry_rejects_a_cutoff_the_peer_has_superseded() {
    for peer_finished in [false, true] {
        let (router, state, fixture, ids) = fixture("proposal-storage-peer-retry", 2);
        let (_router, peer) = live(
            Arc::new(Library::open(state.library.path().unwrap()).unwrap()),
            &fixture,
        );
        sql(
            &state,
            "CREATE TRIGGER reject_batch BEFORE UPDATE OF latest ON proposal_processing
             BEGIN SELECT RAISE(ABORT, 'cannot save batch'); END;",
        );
        accept(&router, ids[0], 1).await;
        assert_eq!(settled(&state).retryable_through, Some(1));
        sql(&state, "DROP TRIGGER reject_batch");
        let expected = if peer_finished {
            kick(&peer);
            assert_eq!(settled(&peer).completed, 1);
            1
        } else {
            assert_eq!(queued(&peer, ids[1]).1, 2);
            2
        };
        assert_eq!(retry(&router, 1).await, StatusCode::CONFLICT);
        assert_eq!(settled(&state).completed, expected);
    }
}

const FAIL_LATE: &str = "
    INSERT INTO derive_owed VALUES (1);
    CREATE TRIGGER fail_late BEFORE DELETE ON derive_owed
    BEGIN SELECT RAISE(ABORT, 'test failure after work writes'); END;";

#[tokio::test]
async fn partial_failure_and_retry() {
    let (router, state, _fixture, ids) = fixture("proposal-partial", 1);
    sql(&state, FAIL_LATE);
    accept(&router, ids[0], 1).await;
    let failed = settled(&state);
    assert_eq!(failed.phase, Phase::Failed);
    assert_eq!(failed.completed, 0);
    let feed = get_json(&router, "/api/library/scans").await;
    assert_eq!(feed["proposal_update"]["retryable_through"], 1);
    let failure = failed.latest.unwrap();
    assert_eq!(
        (failure.first, failure.through, failure.outcome),
        (1, 1, Outcome::DeriveFailed)
    );
    assert!(
        failure.messages[0]
            .starts_with("The decision is saved and the library may be partly updated: "),
        "{:?}",
        failure.messages
    );
    assert!(
        failure
            .messages
            .join(" ")
            .contains("test failure after work writes")
    );
    assert_eq!(
        state.works.len(),
        1,
        "the partial writes reached the registry"
    );
    assert_eq!(state.jobs_ended.ended.load(Ordering::SeqCst), 1);
    assert_eq!(retry(&router, 2).await, StatusCode::CONFLICT);
    sql(&state, "DROP TRIGGER fail_late");
    assert_eq!(retry(&router, 1).await, StatusCode::NO_CONTENT);
    assert_eq!(retry(&router, 1).await, StatusCode::CONFLICT);
    let done = settled(&state);
    assert_eq!((done.requested, done.completed), (1, 1));
    assert_eq!(done.problem, Some(failure));
    let feed = get_json(&router, "/api/library/scans").await;
    assert_eq!(
        feed["proposal_update"].get("retryable_through"),
        Some(&serde_json::Value::Null)
    );
    let count: i64 = state
        .library
        .conn()
        .query_row(
            "SELECT count(*) FROM rule WHERE note LIKE 'accepted%'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}

#[tokio::test]
async fn acceptance_beyond_a_failed_cutoff_wakes_the_worker() {
    let (router, state, _fixture, ids) = fixture("proposal-accept-after-failure", 2);
    sql(&state, FAIL_LATE);
    accept(&router, ids[0], 1).await;
    assert_eq!(settled(&state).phase, Phase::Failed);
    sql(&state, "DROP TRIGGER fail_late");
    accept(&router, ids[1], 2).await;
    let done = settled(&state);
    assert_eq!(done.completed, 2);
    assert_eq!(done.problem.unwrap().through, 1);
}

#[tokio::test]
async fn newer_accept_during_failure_gets_a_follow_up() {
    let (router, state, _fixture, ids) = fixture("proposal-accept-during-failure", 2);
    sql(&state, FAIL_LATE);
    let (at, from_worker) = mpsc::channel();
    let release = Arc::new(Barrier::new(2));
    let worker_release = Arc::clone(&release);
    let library = Arc::downgrade(&state.library);
    let mut first = true;
    state.jobs_ended.proposals.set_hook(move |event| {
        if event == Event::BeforeRefresh && first {
            first = false;
            at.send(()).unwrap();
            worker_release.wait();
            library
                .upgrade()
                .unwrap()
                .conn()
                .execute_batch("DROP TRIGGER fail_late")
                .unwrap();
        }
    });
    accept(&router, ids[0], 1).await;
    from_worker.recv_timeout(WAIT).unwrap();
    accept(&router, ids[1], 2).await;
    release.wait();
    let done = settled(&state);
    assert_eq!(done.completed, 2);
    assert_eq!(done.problem.unwrap().through, 1);
}

#[tokio::test]
async fn panic_releases_worker() {
    let (router, state, _fixture, ids) = fixture("proposal-panic", 1);
    state.jobs_ended.proposals.set_hook(|event| {
        if event == Event::Applying(1) {
            panic!("derive panic from fixture");
        }
    });
    accept(&router, ids[0], 1).await;
    let failed = settled(&state);
    assert_eq!(failed.completed, 0);
    assert_eq!(failed.phase, Phase::Failed);
    let failed = failed.latest.unwrap();
    assert_eq!((failed.through, failed.outcome), (1, Outcome::DeriveFailed));
    assert!(
        failed
            .messages
            .join(" ")
            .contains("derive panic from fixture")
    );
    state.jobs_ended.proposals.set_hook(|_| {});
    assert_eq!(retry(&router, 1).await, StatusCode::NO_CONTENT);
    assert_eq!(settled(&state).completed, 1);
}

#[tokio::test]
async fn refresh_failure_does_not_complete() {
    let (router, state, _fixture, ids) = fixture("proposal-refresh-failed", 1);
    let library = Arc::downgrade(&state.library);
    state.jobs_ended.proposals.set_hook(move |event| {
        if event == Event::BeforeRefresh {
            library
                .upgrade()
                .unwrap()
                .conn()
                .execute("DELETE FROM structure_version", [])
                .unwrap();
        }
    });
    accept(&router, ids[0], 1).await;
    let failed = settled(&state);
    assert_eq!(failed.completed, 0);
    assert_eq!(failed.phase, Phase::Failed);
    assert_eq!(
        state.works.len(),
        2,
        "registry still holds the older snapshot"
    );
    let failed = failed.latest.unwrap();
    assert_eq!(
        (failed.through, failed.outcome),
        (1, Outcome::RefreshFailed)
    );
    assert!(failed.messages.join(" ").contains("structure version"));
    assert_eq!(state.jobs_ended.ended.load(Ordering::SeqCst), 1);
    sql(&state, "INSERT INTO structure_version VALUES (1, 10000)");
    state.jobs_ended.proposals.set_hook(|_| {});
    assert_eq!(retry(&router, 1).await, StatusCode::NO_CONTENT);
    assert_eq!(settled(&state).completed, 1);
    assert_eq!(state.works.len(), 1);
}
