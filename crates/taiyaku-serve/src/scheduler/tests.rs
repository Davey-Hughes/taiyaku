use std::time::Instant;

use taiyaku_library::{derive, scan, schedule};

use super::Scheduler;
use crate::scan_jobs::Reread;
use crate::{ServeState, scan_jobs, test_support};

/// The clock a tick here is handed, unless it reads the store's own, so
/// `last_scan_at` decides what is due.
const NOW: &str = "2026-11-10 12:00:00";
/// Due under Automatic at [`NOW`], whose interval is 15 minutes.
const AN_HOUR_BEFORE: &str = "2026-11-10 11:00:00";

/// The fixture's two directories, A first by path.
fn a_and_b(state: &ServeState) -> (scan::Root, scan::Root) {
    let roots = scan::roots(&state.library.conn()).expect("lists the directories");
    let [a, b] = <[scan::Root; 2]>::try_from(roots).expect("the fixture holds two directories");
    assert!(a.path < b.path, "sanity: a is first by path");
    (a, b)
}

/// Set `root`'s stored interval (`None` is Automatic, 0 is Off) and when it
/// was last scanned.
fn schedule_of(state: &ServeState, root: &scan::Root, interval: Option<i64>, last_scan_at: &str) {
    state
        .library
        .conn()
        .execute(
            "UPDATE root SET scan_interval_secs = ?2, last_scan_at = ?3 WHERE id = ?1",
            rusqlite::params![root.id, interval, last_scan_at],
        )
        .expect("sets the schedule");
}

fn ids(roots: &[scan::Root]) -> Vec<i64> {
    roots.iter().map(|root| root.id).collect()
}

/// End the job reserved on `id` at `started` without a scan, as `spawn_job`
/// lands a report.
fn finish(state: &ServeState, id: i64, started: Instant) {
    scan_jobs::finish_reservation(
        &mut state
            .scans
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
        id,
        started,
        serde_json::json!({}),
    );
}

/// The ids each call of a tick's `start` was handed, one entry per call.
fn started_ids(
    scheduler: &mut Scheduler,
    state: &ServeState,
    now: &str,
) -> Result<Vec<Vec<i64>>, String> {
    let mut calls = Vec::new();
    scheduler.tick(state, now, |roots, _| calls.push(ids(&roots)))?;
    Ok(calls)
}

/// Spec §4: the first tick is the startup scan.
#[test]
fn the_first_tick_takes_every_directory_that_is_not_off_due_or_not() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, NOW);
    schedule_of(&state, &b, Some(0), AN_HOUR_BEFORE);

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(
        calls,
        [vec![a.id]],
        "a, not due, is scanned at startup, and b, which is Off, is not"
    );
}

/// Spec §4, "One job": the due directories are reserved under one start
/// instant, before the job starts, as no library's.
#[test]
fn a_tick_starts_its_due_directories_as_one_job() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, None, AN_HOUR_BEFORE);

    let mut calls = Vec::new();
    Scheduler {
        first: false,
        counts_take_ups: true,
    }
    .tick(&state, NOW, |roots, started| {
        // Read when the job starts, so a reservation made only after it
        // reads as none.
        let scans = state
            .scans
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let held: Vec<_> = roots
            .iter()
            .map(|root| {
                scans
                    .get(&root.id)
                    .map(|slot| (slot.started == started, slot.done, slot.library))
            })
            .collect();
        calls.push((ids(&roots), held));
    })
    .expect("the tick reads the store");

    let reserved = Some((true, false, None));
    assert_eq!(
        calls,
        [(vec![a.id, b.id], vec![reserved, reserved])],
        "one job of both, each slot reserved, not done, at the instant the job was handed, \
         with no library"
    );
}

/// Spec §4, "A busy directory": a due directory a press holds is passed over,
/// and the scan that held it writes the `last_scan_at` that satisfies its timer.
#[test]
fn a_tick_passes_over_a_directory_a_press_holds_and_the_press_satisfies_its_timer() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, None, AN_HOUR_BEFORE);
    let pressed = Instant::now();
    scan_jobs::reserve(
        &state,
        std::slice::from_ref(&a),
        pressed,
        Some(a.libraries[0]),
    )
    .expect("the press reserves a");

    let mut scheduler = Scheduler {
        first: false,
        counts_take_ups: true,
    };
    let calls = started_ids(&mut scheduler, &state, NOW).expect("the tick reads the store");
    assert_eq!(calls, [vec![b.id]], "the tick starts b, and passes over a");

    let now = {
        let conn = state.library.conn();
        scan::scan_root(&conn, &a).expect("the press scans a");
        schedule::now(&conn).expect("reads the store's clock")
    };
    finish(&state, a.id, pressed);

    let calls = started_ids(&mut scheduler, &state, &now).expect("the tick reads the store");
    assert_eq!(
        calls,
        Vec::<Vec<i64>>::new(),
        "a was just scanned, so it is not due, and b's slot is still the batch's"
    );
}

/// Spec §4, "A change between ticks": each tick reads the schedule again.
#[test]
fn a_change_between_ticks_is_read_at_the_next_tick() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, None, NOW);

    let mut scheduler = Scheduler {
        first: false,
        counts_take_ups: true,
    };

    // Each job ends without a scan, so a is still due by its last scan, and
    // only the Off below can be why the last tick passes over it.
    for said in [
        "the first tick starts a, which is due",
        "a's finished slot does not hold it, and a is still due",
    ] {
        let mut calls = Vec::new();
        scheduler
            .tick(&state, NOW, |roots, started| {
                calls.push((ids(&roots), started));
            })
            .expect("the tick reads the store");
        let jobs: Vec<Vec<i64>> = calls.iter().map(|(job, _)| job.clone()).collect();
        assert_eq!(jobs, [vec![a.id]], "{said}");
        finish(&state, a.id, calls[0].1);
    }
    let off = scan::RootPatch {
        scan_interval_secs: Some(Some(0)),
        ..scan::RootPatch::default()
    };
    assert!(
        scan::update_root(&state.library.conn(), a.id, &off).expect("sets a to Off"),
        "a's row is there to patch"
    );

    let calls = started_ids(&mut scheduler, &state, NOW).expect("the tick reads the store");
    assert_eq!(
        calls,
        Vec::<Vec<i64>>::new(),
        "a is Off now, so it is not scanned"
    );
}

/// The plan's own rule: the startup scan lasts until a tick has read the
/// store and reserved its batch or found nothing to start, so a first tick
/// whose read fails leaves the next tick the first.
#[test]
fn a_first_tick_that_cannot_read_the_store_leaves_the_next_tick_the_first() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, NOW);
    schedule_of(&state, &b, Some(0), NOW);
    let mut scheduler = Scheduler::new();

    state
        .library
        .conn()
        .execute_batch("ALTER TABLE library_root RENAME TO library_root_away")
        .expect("moves the table the read needs out of its way");
    let failed = started_ids(&mut scheduler, &state, NOW);
    state
        .library
        .conn()
        .execute_batch("ALTER TABLE library_root_away RENAME TO library_root")
        .expect("puts it back");
    assert!(failed.is_err(), "the read fails: {failed:?}");

    let calls = started_ids(&mut scheduler, &state, NOW).expect("the tick reads the store");
    assert_eq!(
        calls,
        [vec![a.id]],
        "the next tick is still the startup scan, so it takes a, which is not due"
    );
}

/// The plan's own rule, its other half: a first tick that reads the store and
/// finds nothing to start ends the startup scan, so a directory set to
/// Automatic later is scanned when it falls due, not at the next tick.
#[test]
fn a_first_tick_with_nothing_to_start_ends_the_startup_scan() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    let mut scheduler = Scheduler::new();

    let calls = started_ids(&mut scheduler, &state, NOW).expect("the tick reads the store");
    assert_eq!(
        calls,
        Vec::<Vec<i64>>::new(),
        "the fixture: both are Off, so the first tick starts nothing"
    );

    schedule_of(&state, &a, None, NOW);
    let calls = started_ids(&mut scheduler, &state, NOW).expect("the tick reads the store");
    assert_eq!(
        calls,
        Vec::<Vec<i64>>::new(),
        "a, Automatic now and scanned at NOW, is not due, and the startup scan is over"
    );
}

/// Each slot's start instant and whether it is done, in `roots`' order.
fn slots(state: &ServeState, roots: &[&scan::Root]) -> Vec<Option<(Instant, bool)>> {
    let scans = state
        .scans
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    roots
        .iter()
        .map(|root| scans.get(&root.id).map(|slot| (slot.started, slot.done)))
        .collect()
}

/// `spawn` carries its `Scheduler` from tick to tick, so only its first tick
/// is the startup scan. The startup batch writes each directory's
/// `last_scan_at`, so under Automatic neither is due again for 15 minutes.
/// Clearing b's makes b due, so the tick that takes b again is a later one; a
/// startup tick would take a with it, in the same reservation.
#[tokio::test]
async fn spawn_runs_the_startup_scan_once_and_keeps_its_scheduler_between_ticks() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    let every = std::time::Duration::from_millis(20);
    let ticking = super::spawn(std::sync::Arc::clone(&state), every, false);

    let mut startup = None;
    for _ in 0..500 {
        let now = slots(&state, &[&a, &b]);
        if now.iter().all(|slot| slot.is_some_and(|(_, done)| done)) {
            startup = Some(now);
            break;
        }
        tokio::time::sleep(every).await;
    }
    let startup = startup.expect("the startup scan never finished both directories");
    state
        .library
        .conn()
        .execute("UPDATE root SET last_scan_at = NULL WHERE id = ?1", [b.id])
        .expect("makes b due");

    let mut later = None;
    for _ in 0..500 {
        let now = slots(&state, &[&a, &b]);
        if now[1].map(|(started, _)| started) != startup[1].map(|(started, _)| started) {
            later = Some(now);
            break;
        }
        tokio::time::sleep(every).await;
    }
    ticking.abort();
    let later = later.expect("no tick took b again once it was due");

    assert_eq!(
        later[0], startup[0],
        "the tick that took b again, now due, left a alone, so it was not a startup tick"
    );
}

/// `root`'s stored word once it reads `wanted`, or the last word read when
/// ten seconds pass first.
async fn until_stored(state: &ServeState, root: &scan::Root, wanted: &str) -> Option<String> {
    let deadline = Instant::now() + std::time::Duration::from_secs(10);
    loop {
        let seen = stored(state, root);
        if seen.as_deref() == Some(wanted) || Instant::now() > deadline {
            return seen;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
}

fn stored(state: &ServeState, root: &scan::Root) -> Option<String> {
    state
        .library
        .conn()
        .query_row(
            "SELECT last_scan_status FROM root WHERE id = ?1",
            [root.id],
            |r| r.get(0),
        )
        .expect("reads the status")
}

/// A startup scan queued behind another startup scan (a tick after a panic
/// is a startup tick, and takes a directory taken off Off meanwhile) has not
/// started: every page reads `waiting` for its directory until the first
/// ends, then `ok`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_startup_scan_queued_behind_another_reads_waiting_until_it_runs() {
    let (router, state, _fixture) = test_support::state_with_two_scanned_roots_on_disk();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, NOW);
    schedule_of(&state, &b, Some(0), NOW);
    let (said, heard) = std::sync::mpsc::channel::<()>();
    let (release, released) = std::sync::mpsc::channel::<()>();
    let mut released = Some(released);
    let mut first = Vec::new();
    Scheduler::new()
        .tick(&state, NOW, |roots, started| {
            let (said, released) = (said.clone(), released.take().expect("one batch"));
            first.push(scan_jobs::spawn_job(
                std::sync::Arc::clone(&state),
                roots,
                started,
                move |state, roots, running| {
                    scan_jobs::run_watched(
                        &state.library,
                        roots,
                        Reread::Batch,
                        &state.library_job,
                        running,
                        |conn, root, _| {
                            scan::scan_root(conn, root)
                                .map(taiyaku_library::progress::Outcome::Done)
                        },
                        |conn, _, _| {
                            let _ = said.send(());
                            let _ = released.recv();
                            taiyaku_library::derive::derive(conn)
                                .map(taiyaku_library::progress::Outcome::Done)
                        },
                    )
                },
            ));
        })
        .expect("the first startup tick");
    heard
        .recv_timeout(std::time::Duration::from_secs(10))
        .expect("the first startup scan derives");
    schedule_of(&state, &b, None, NOW);

    let mut second = Vec::new();
    Scheduler::new()
        .tick(&state, NOW, |roots, started| {
            second.push(scan_jobs::spawn(
                std::sync::Arc::clone(&state),
                roots,
                started,
                Reread::Batch,
            ));
        })
        .expect("the second startup tick");
    let queued = test_support::last_scan_words(&router, b.id).await;
    drop(release);
    for job in first.into_iter().chain(second) {
        job.await.expect("a startup scan ends");
    }
    let after = test_support::last_scan_words(&router, b.id).await;

    assert_eq!(
        [queued, after],
        [
            test_support::every_page_reads(true, "waiting"),
            test_support::every_page_reads(false, "ok"),
        ],
        "(queued, after)"
    );
}

/// A stop while a scan waits for the job lock leaves its `waiting` stored,
/// which the next start reads as `interrupted` (O186), and that start's
/// scan of the directory heals it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_scan_cut_while_queued_reads_interrupted_until_the_next_startup_scan() {
    let (_router, state, fixture) = test_support::state_with_two_scanned_roots_on_disk();
    let (_, b) = a_and_b(&state);
    let held = test_support::holding_the_job(&state);
    let started = Instant::now();
    scan_jobs::reserve(&state, std::slice::from_ref(&b), started, None).expect("reserves b");
    let cut = scan_jobs::spawn(
        std::sync::Arc::clone(&state),
        vec![b.clone()],
        started,
        Reread::Dir,
    );
    let queued = until_stored(&state, &b, "waiting").await;

    // The next process: its own state over the same store, whose job lock the
    // cut scan never takes.
    let next = std::sync::Arc::new(ServeState {
        library: std::sync::Arc::new(test_support::the_store_elsewhere(&state)),
        works: crate::Works::fixed(Vec::new()),
        source: std::sync::Arc::new(crate::LocalLibrary),
        cache_dir: fixture.join("next-covers"),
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
    });
    super::interrupt_cut_derives(&next.library);
    let at_start = stored(&next, &b);
    let now = schedule::now(&next.library.conn()).expect("the store's clock");
    let mut startup = Vec::new();
    Scheduler::new()
        .tick(&next, &now, |roots, started| {
            startup.push(scan_jobs::spawn(
                std::sync::Arc::clone(&next),
                roots,
                started,
                Reread::Batch,
            ));
        })
        .expect("the startup tick");
    for job in startup {
        job.await.expect("the startup scan ends");
    }
    let healed = stored(&next, &b);
    drop(held);
    cut.await.expect("the cut scan's thread ends");

    assert_eq!(
        (queued, at_start, healed),
        (
            Some("waiting".to_string()),
            Some("interrupted".to_string()),
            Some("ok".to_string())
        ),
        "(queued, at the next start, after its startup scan)"
    );
}

/// Spec §3, Goal 5: the startup scan, which takes every directory not Off,
/// passes over one a cancel paused.
#[test]
fn the_first_tick_after_a_start_passes_over_a_paused_directory() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, NOW);
    schedule_of(&state, &b, None, NOW);
    scan::pause(&state.library.conn(), std::slice::from_ref(&a)).expect("pauses a");

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(calls, [vec![b.id]], "b alone; a is paused");
}

/// Spec §3, Goal 5: a later tick passes over a paused directory however due.
#[test]
fn a_later_tick_passes_over_a_paused_directory_that_is_due() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, None, AN_HOUR_BEFORE);
    scan::pause(&state.library.conn(), std::slice::from_ref(&a)).expect("pauses a");

    let calls = started_ids(
        &mut Scheduler {
            first: false,
            counts_take_ups: true,
        },
        &state,
        NOW,
    )
    .expect("the tick reads the store");

    assert_eq!(calls, [vec![b.id]], "b alone; a is paused though due");
}

/// `root`'s pause, last scan and stored word.
fn pause_and_last_scan(
    state: &ServeState,
    root: &scan::Root,
) -> (bool, Option<String>, Option<String>) {
    state
        .library
        .conn()
        .query_row(
            "SELECT paused_at IS NOT NULL, last_scan_at, last_scan_status FROM root WHERE id = ?1",
            [root.id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("reads the directory")
}

/// Spec §7, "Pause": a directory that a cancelled job pauses after a tick
/// read the schedule, as one can before the batch holds the job lock, is not
/// walked: the batch answers it on its own slot, leaves its pause and its
/// last scan as they are, and walks the rest.
#[test]
fn a_batch_does_not_walk_a_directory_paused_after_its_tick_read_the_schedule() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    // Dated, so a walk of a would move its last scan.
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, None, AN_HOUR_BEFORE);
    let mut taken = Vec::new();
    Scheduler::new()
        .tick(&state, NOW, |roots, _| taken = roots)
        .expect("the tick reads the store");
    assert_eq!(
        ids(&taken),
        [a.id, b.id],
        "sanity: the startup tick takes both"
    );
    scan::pause(&state.library.conn(), std::slice::from_ref(&a)).expect("pauses a");
    let job = test_support::a_planted_job();
    let mut walked = Vec::new();

    let reports = scan_jobs::run_watched(
        &state.library,
        &taken,
        Reread::Batch,
        &state.library_job,
        &scan_jobs::Running::new(&job, None),
        |conn, root, watch| {
            walked.push(root.id);
            scan::scan_root_watched(conn, root, watch)
        },
        |conn, fresh, watch| {
            derive::derive_watched(conn, derive::Documents::Reconcile, fresh, watch)
        },
    )
    .expect("the batch answers");

    assert_eq!(
        (walked, &reports[0], reports[1].get("error")),
        (
            vec![b.id],
            &serde_json::json!({ "error": scan_jobs::PAUSED }),
            None
        ),
        "(the walks entered, a's slot, b's error)"
    );
    assert_eq!(
        pause_and_last_scan(&state, &a),
        (
            true,
            Some(AN_HOUR_BEFORE.to_string()),
            Some("ok".to_string())
        ),
        "a's (pause, last scan, word)"
    );
}

/// Spec §9, O320: the batch's one derive freezes a directory paused after its
/// tick read the schedule, so a file the directory's last walk found waits
/// for Scan: no digest, no member.
#[test]
fn a_batch_hashes_none_of_a_directory_paused_after_its_tick_read_the_schedule() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, None, AN_HOUR_BEFORE);
    let mut taken = Vec::new();
    Scheduler::new()
        .tick(&state, NOW, |roots, _| taken = roots)
        .expect("the tick reads the store");
    assert_eq!(
        ids(&taken),
        [a.id, b.id],
        "sanity: the startup tick takes both"
    );
    let gamma = "Gamma/Gamma - v01";
    let gamma_path = a.path.join(gamma).display().to_string();
    test_support::write_pages(&a.path.join(gamma), 2);
    scan::scan_root(&state.library.conn(), &a).expect("walks a");
    scan::pause(&state.library.conn(), std::slice::from_ref(&a)).expect("pauses a");
    let gamma_of = |state: &ServeState| -> (Option<String>, i64) {
        let conn = state.library.conn();
        let digest = conn
            .query_row(
                "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
                rusqlite::params![a.id, gamma],
                |r| r.get(0),
            )
            .expect("a's walk recorded Gamma");
        let members = conn
            .query_row(
                "SELECT count(*) FROM member WHERE path = ?1",
                [&gamma_path],
                |r| r.get(0),
            )
            .expect("counts Gamma's members");
        (digest, members)
    };
    assert_eq!(
        gamma_of(&state),
        (None, 0),
        "the fixture: Gamma walked, not hashed"
    );
    let job = test_support::a_planted_job();

    scan_jobs::run_watched(
        &state.library,
        &taken,
        Reread::Batch,
        &state.library_job,
        &scan_jobs::Running::new(&job, None),
        scan::scan_root_watched,
        |conn, fresh, watch| {
            derive::derive_watched(conn, derive::Documents::Reconcile, fresh, watch)
        },
    )
    .expect("the batch answers");

    assert_eq!(gamma_of(&state), (None, 0), "Gamma's (digest, members)");
}

/// Mark `root` held, as its job's start marks it: a store the server finds so
/// at its start is one a stop cut that job in.
fn cut(state: &ServeState, root: &scan::Root) {
    scan::mark_held(&state.library.conn(), std::slice::from_ref(root))
        .expect("marks the directory held");
}

/// Whether `root` is marked held.
fn is_held(state: &ServeState, root: &scan::Root) -> bool {
    state
        .library
        .conn()
        .query_row(
            "SELECT scan_held_at IS NOT NULL FROM root WHERE id = ?1",
            [root.id],
            |r| r.get(0),
        )
        .expect("reads the mark")
}

/// Design O314 §5, ruling 9: a start scans again a directory whose
/// scan a stop cut, whatever its schedule. b, Off as well and not cut, is left
/// alone.
#[test]
fn the_first_tick_takes_an_off_directory_whose_scan_a_stop_cut() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(
        calls,
        [vec![a.id]],
        "a, Off and cut, is scanned again; b, Off, is not"
    );
}

/// Design O314 §5, ruling 9: a directory a cancel paused stays paused
/// until Scan is pressed, though a stop cut its scan too.
#[test]
fn the_first_tick_passes_over_a_paused_directory_whose_scan_a_stop_cut() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, None, NOW);
    cut(&state, &a);
    scan::pause(&state.library.conn(), std::slice::from_ref(&a)).expect("pauses a");

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(calls, [vec![b.id]], "b alone; a is paused");
}

/// O275: a directory added Off with "Don't scan yet" has had no scan, so none
/// was cut, and a start leaves it for Scan. b, Off and cut, sits beside it.
#[test]
fn the_first_tick_passes_over_an_off_directory_never_scanned() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    state
        .library
        .conn()
        .execute(
            "UPDATE root SET scan_interval_secs = 0, last_scan_at = NULL, last_scan_status = NULL \
             WHERE id = ?1",
            [a.id],
        )
        .expect("makes a an Off directory never scanned");
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &b);

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(calls, [vec![b.id]], "b alone; a was never scanned");
}

/// A cut is read at the startup tick alone, so it adds no scan to an
/// Automatic or Every directory's timer: a later tick takes each as its timer
/// says, cut or not, and the startup tick takes both, as it did before.
#[test]
fn a_cut_adds_no_scan_to_an_automatic_or_every_directorys_timer() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, NOW);
    schedule_of(
        &state,
        &b,
        Some(schedule::MIN_INTERVAL_SECS),
        AN_HOUR_BEFORE,
    );
    cut(&state, &a);

    let mut later = Vec::new();
    Scheduler {
        first: false,
        counts_take_ups: true,
    }
    .tick(&state, NOW, |roots, started| {
        later.push(ids(&roots));
        // Ended at once, so the startup tick after it finds them free.
        for root in &roots {
            finish(&state, root.id, started);
        }
    })
    .expect("the later tick reads the store");
    let startup =
        started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(
        (later, startup),
        (vec![vec![b.id]], vec![vec![a.id, b.id]]),
        "(a later tick: b, due under Every, and not a, Automatic and not due though cut; \
         the startup tick: both)"
    );
}

/// Design O314 §5, ruling 9: the scan a start takes up clears the cut
/// as it ends, so the start after it leaves the Off directory alone.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_cut_scan_taken_up_to_its_end_is_not_taken_up_again() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    let mut taken_up = Vec::new();
    Scheduler::new()
        .tick(&state, NOW, |roots, started| {
            taken_up.push(scan_jobs::spawn(
                std::sync::Arc::clone(&state),
                roots,
                started,
                Reread::Batch,
            ));
        })
        .expect("the startup tick");
    assert_eq!(
        taken_up.len(),
        1,
        "the fixture: the startup tick takes a up"
    );
    for job in taken_up {
        job.await.expect("the scan taken up ends");
    }

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(
        (stored(&state, &a), is_held(&state, &a), calls),
        (Some("ok".to_string()), false, Vec::<Vec<i64>>::new()),
        "(a's word, whether a is held, what the next startup tick takes)"
    );
}

/// `root`'s count of take-ups ([`scan::count_take_ups`]).
fn take_ups(state: &ServeState, root: &scan::Root) -> i64 {
    state
        .library
        .conn()
        .query_row(
            "SELECT scan_take_ups FROM root WHERE id = ?1",
            [root.id],
            |r| r.get(0),
        )
        .expect("reads the count")
}

/// A start whose take-up the process dies in: a new scheduler's startup tick,
/// whose `start` marks its batch held, as the job's start marks every
/// directory it holds, runs no job and frees each slot, as the next process
/// starts with none held. The store keeps every mark, as a death leaves it.
/// The start reads how the process before it ended first, as serve reads it
/// before the bind. Answers the ids each call of `start` was handed.
fn a_start_that_dies(state: &ServeState) -> Vec<Vec<i64>> {
    let stopped = super::count_last_end(&state.library);
    let mut calls = Vec::new();
    Scheduler::after(stopped)
        .tick(state, NOW, |roots, started| {
            calls.push(ids(&roots));
            scan::mark_held(&state.library.conn(), &roots).expect("marks the batch held");
            for root in &roots {
                finish(state, root.id, started);
            }
        })
        .expect("the startup tick reads the store");
    calls
}

/// O456, the owner's ruling C: a start takes up a scan an earlier process cut
/// [`schedule::TAKE_UPS`] times at most. Each take-up here ends as
/// a death ends it, with the mark in place, and the start after the last
/// pauses the Off directory, as a cancel would, and takes nothing. b, Off as
/// well and never cut, is left alone throughout.
#[test]
fn a_cut_scan_whose_every_take_up_dies_is_taken_up_so_many_times_and_then_paused() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);

    let mut starts = Vec::new();
    let mut paused = Vec::new();
    for _ in 0..=schedule::TAKE_UPS {
        starts.push(a_start_that_dies(&state));
        paused.push(pause_and_last_scan(&state, &a).0);
    }

    let each = usize::try_from(schedule::TAKE_UPS).expect("a count");
    let mut taken = vec![vec![vec![a.id]]; each];
    taken.push(Vec::new());
    let mut paused_after = vec![false; each];
    paused_after.push(true);
    assert_eq!(
        (starts, paused, is_held(&state, &a), take_ups(&state, &a)),
        (taken, paused_after, true, schedule::TAKE_UPS),
        "(what each start takes, whether a is paused after each, whether a is held, its \
         take-ups)"
    );
    assert!(
        !pause_and_last_scan(&state, &b).0,
        "b, never cut, is not paused"
    );
}

/// O456, the owner's ruling C, for a directory that is not Off: an Automatic
/// directory whose every take-up dies is taken by each start up to the count,
/// as every start takes it, and then paused, so neither the next start nor a
/// later tick that finds it due takes it.
#[test]
fn an_automatic_directory_whose_every_take_up_dies_is_paused_and_taken_no_more() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    for _ in 0..schedule::TAKE_UPS {
        assert_eq!(
            a_start_that_dies(&state),
            [vec![a.id]],
            "the fixture: each start up to the count takes a"
        );
    }

    let at_the_next_start = a_start_that_dies(&state);
    let paused = pause_and_last_scan(&state, &a).0;
    let when_due = started_ids(
        &mut Scheduler {
            first: false,
            counts_take_ups: true,
        },
        &state,
        NOW,
    )
    .expect("the later tick reads the store");

    assert_eq!(
        (at_the_next_start, paused, when_due),
        (Vec::<Vec<i64>>::new(), true, Vec::<Vec<i64>>::new()),
        "(what the next start takes, whether a is paused, what a later tick takes with a due)"
    );
}

/// O456: a pressed scan of a directory a start paused at the limit clears its
/// take-ups as it clears the pause, so where the pressed scan is cut too, as
/// one the process dies in is, the next start takes it up again, as it takes
/// up a first cut.
#[test]
fn a_pressed_scan_that_is_cut_is_taken_up_again_after_a_pause_at_the_limit() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    for _ in 0..=schedule::TAKE_UPS {
        a_start_that_dies(&state);
    }
    assert!(
        pause_and_last_scan(&state, &a).0,
        "the fixture: the start after the last take-up paused a"
    );
    let job = test_support::a_planted_job();

    let pressed = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        scan_jobs::run_watched(
            &state.library,
            std::slice::from_ref(&a),
            Reread::Dir,
            &crate::LibraryJob::default(),
            &scan_jobs::Running::new(&job, None),
            |_, _, _| panic!("the process stops in the pressed scan's walk"),
            |conn, fresh, watch| {
                derive::derive_watched(conn, derive::Documents::Reconcile, fresh, watch)
            },
        )
    }));
    assert!(pressed.is_err(), "the fixture: the pressed scan is cut");
    let after_the_press = (
        pause_and_last_scan(&state, &a).0,
        is_held(&state, &a),
        take_ups(&state, &a),
    );

    let calls = a_start_that_dies(&state);

    assert_eq!(
        (after_the_press, calls),
        ((false, true, 0), vec![vec![a.id]]),
        "((paused, held, take-ups) once the press is cut, what the next start takes)"
    );
}

/// O456: the startup tick counts a take-up of each held directory it takes,
/// and none of one it takes only because it is not Off, whose scan nothing
/// cut.
#[test]
fn the_startup_tick_counts_a_take_up_of_each_held_directory_it_takes_alone() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, None, NOW);
    cut(&state, &a);

    let calls = a_start_that_dies(&state);

    assert_eq!(
        (calls, take_ups(&state, &a), take_ups(&state, &b)),
        (vec![vec![a.id, b.id]], 1, 0),
        "(the startup tick's batch, a's take-ups, b's)"
    );
}

/// O456, the backstop: a start's take-ups run as one job, which marks every
/// directory it holds, so where that job dies each is counted, whether the
/// death was in its scan or not, and each is paused at
/// [`schedule::TAKE_UPS`], though no death was marked as reading it. b, Automatic and never
/// cut, joins a's take-ups, is counted from the start after its first, and is
/// paused a start after a.
#[test]
fn a_death_in_a_take_up_counts_every_directory_its_job_held() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, None, AN_HOUR_BEFORE);
    cut(&state, &a);

    let each = usize::try_from(schedule::TAKE_UPS).expect("a count");
    let starts: Vec<Vec<Vec<i64>>> = (0..each + 2).map(|_| a_start_that_dies(&state)).collect();

    let mut taken = vec![vec![vec![a.id, b.id]]; each];
    taken.push(vec![vec![b.id]]);
    taken.push(Vec::new());
    assert_eq!(
        (
            starts,
            pause_and_last_scan(&state, &a).0,
            pause_and_last_scan(&state, &b).0,
            take_ups(&state, &b)
        ),
        (taken, true, true, schedule::TAKE_UPS),
        "(what each start takes, whether a is paused, whether b is, b's take-ups)"
    );
}

/// A start whose take-up the process dies in while reading the files of
/// `dies_in`, as [`a_start_that_dies`], unless a start paused it: then the
/// derive leaves its files alone and the take-up ends, clearing each mark of
/// its batch. The start counts the earlier process's cut read first, as serve
/// counts it before the bind. Answers the ids each call of `start` was handed.
fn a_start_that_dies_reading(state: &ServeState, dies_in: &scan::Root) -> Vec<Vec<i64>> {
    let stopped = super::count_last_end(&state.library);
    let mut calls = Vec::new();
    Scheduler::after(stopped)
        .tick(state, NOW, |roots, started| {
            calls.push(ids(&roots));
            let ends = pause_and_last_scan(state, dies_in).0;
            let conn = state.library.conn();
            scan::mark_held(&conn, &roots).expect("marks the batch held");
            if ends {
                scan::mark_reading(&conn, None).expect("clears the read mark");
                let dirs: Vec<(i64, std::path::PathBuf)> = roots
                    .iter()
                    .map(|root| (root.id, root.path.clone()))
                    .collect();
                scan::unmark_held(&conn, &dirs).expect("clears the batch's marks");
            } else {
                scan::mark_reading(&conn, Some(dies_in.id)).expect("marks the read");
            }
            drop(conn);
            for root in &roots {
                finish(state, root.id, started);
            }
        })
        .expect("the startup tick reads the store");
    calls
}

/// O456: a take-up of a that dies each time reading the files of b, which
/// its job does not hold, as the store-wide derive reads another directory's
/// files, counts cut reads of b alone; the start that counts
/// [`schedule::CUT_READS`] pauses b, short of a's backstop, and its take-up
/// of a runs to its end, so a is neither paused nor held.
#[test]
fn a_death_reading_a_directory_the_job_does_not_hold_pauses_that_directory_alone() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);

    let each = usize::try_from(schedule::CUT_READS).expect("a count");
    let starts: Vec<Vec<Vec<i64>>> = (0..each + 2)
        .map(|_| a_start_that_dies_reading(&state, &b))
        .collect();

    let mut taken = vec![vec![vec![a.id]]; each + 1];
    taken.push(Vec::new());
    assert_eq!(
        (
            starts,
            [
                pause_and_last_scan(&state, &a).0,
                pause_and_last_scan(&state, &b).0
            ],
            [is_held(&state, &a), is_held(&state, &b)]
        ),
        (taken, [false, true], [false, false]),
        "(what each start takes, (a, b) paused, (a, b) held)"
    );
}

/// O456: a startup tick pauses no directory whose take-up a scan still holds,
/// as one after a panicked tick finds while the take-ups it started run, and
/// pauses each other at the limit; the next startup tick, once the slot is
/// free, pauses the one it held.
#[test]
fn a_startup_tick_pauses_no_directory_a_running_scan_holds() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    cut(&state, &b);
    for _ in 0..schedule::TAKE_UPS {
        a_start_that_dies(&state);
    }
    let running = Instant::now();
    scan_jobs::reserve(&state, std::slice::from_ref(&a), running, None)
        .expect("a take-up holds a's slot");

    let while_held =
        started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");
    let paused_while_held = (
        pause_and_last_scan(&state, &a).0,
        pause_and_last_scan(&state, &b).0,
    );
    finish(&state, a.id, running);
    let once_free =
        started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(
        (
            while_held,
            paused_while_held,
            once_free,
            pause_and_last_scan(&state, &a).0
        ),
        (
            Vec::<Vec<i64>>::new(),
            (false, true),
            Vec::<Vec<i64>>::new(),
            true
        ),
        "(what a tick takes while a's slot is held, whether a and b are paused then, what a \
         tick takes once it is free, whether a is paused then)"
    );
}

/// O456: the startup tick counts the directories its batch holds alone, so a
/// held directory a press already holds is neither taken nor counted, while
/// b, held beside it, is both.
#[test]
fn the_startup_tick_counts_no_take_up_of_a_held_directory_a_press_holds() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, None, AN_HOUR_BEFORE);
    cut(&state, &a);
    cut(&state, &b);
    scan_jobs::reserve(
        &state,
        std::slice::from_ref(&a),
        Instant::now(),
        Some(a.libraries[0]),
    )
    .expect("the press reserves a");

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");

    assert_eq!(
        (calls, take_ups(&state, &a), take_ups(&state, &b)),
        (vec![vec![b.id]], 0, 1),
        "(the startup tick's batch, a's take-ups, b's)"
    );
}

/// O456: a later tick counts nothing, though it takes a held directory its
/// timer finds due: only a start takes up a scan an earlier process cut.
#[test]
fn a_later_tick_counts_no_take_up_of_a_held_directory_it_takes() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, None, AN_HOUR_BEFORE);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);

    let mut calls = Vec::new();
    Scheduler {
        first: false,
        counts_take_ups: true,
    }
    .tick(&state, NOW, |roots, started| {
        calls.push(ids(&roots));
        for root in &roots {
            finish(&state, root.id, started);
        }
    })
    .expect("the later tick reads the store");

    assert_eq!(
        (calls, take_ups(&state, &a)),
        (vec![vec![a.id]], 0),
        "(the later tick's batch, a's take-ups)"
    );
}

/// O456, the owner's (c): the startup tick after a clean stop the server
/// before it recorded ([`super::count_last_end`]) takes up the held directory
/// whose scan the stop cut (Design O314 §5, ruling 9) and counts no take-up
/// of it: the stop killed nothing, and the start cleared the death's. It
/// records that it ran, so a clean stop of this server is recorded in turn.
#[test]
fn the_startup_tick_after_a_clean_stop_takes_the_cut_scan_up_and_counts_no_take_up() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    a_start_that_dies(&state);
    assert!(
        scan::record_stop(&state.library.conn()).expect("records the stop"),
        "the fixture: that start's stop is recorded"
    );
    let stopped = super::count_last_end(&state.library);

    let calls =
        started_ids(&mut Scheduler::after(stopped), &state, NOW).expect("the tick reads the store");
    let recorded = scan::record_stop(&state.library.conn()).expect("records this stop");

    assert_eq!(
        (stopped, calls, take_ups(&state, &a), recorded),
        (true, vec![vec![a.id]], 0, true),
        "(read as a clean stop, what the startup tick takes, a's take-ups, whether this \
         server's stop is recorded)"
    );
}

/// O456: a startup tick that takes nothing has still counted every take-up
/// the last end left, none, so it records that it ran too, and a clean stop
/// after it is recorded; before it, none is.
#[test]
fn a_startup_tick_with_nothing_to_start_records_that_it_ran() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    let before = scan::record_stop(&state.library.conn()).expect("asks to record a stop");

    let calls = started_ids(&mut Scheduler::new(), &state, NOW).expect("the tick reads the store");
    let after = scan::record_stop(&state.library.conn()).expect("records the stop");

    assert_eq!(
        (before, calls, after),
        (false, Vec::<Vec<i64>>::new(), true),
        "(a stop recorded before the startup tick, what it takes, a stop recorded after it)"
    );
}

/// `root`'s cut reads and take-ups.
fn counts(state: &ServeState, root: &scan::Root) -> (i64, i64) {
    state
        .library
        .conn()
        .query_row(
            "SELECT scan_cut_reads, scan_take_ups FROM root WHERE id = ?1",
            [root.id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads the counts")
}

/// The server stops cleanly, as the CLI records it once `serve` returns.
fn a_recorded_clean_stop(state: &ServeState) {
    assert!(
        scan::record_stop(&state.library.conn()).expect("records the stop"),
        "the fixture: the stop is recorded"
    );
}

/// O456, the owner's reset: the start after a recorded clean stop clears the
/// cut reads the deaths before it left, so b, whose files the deaths before
/// the stop read one short of the limit, and the stop too, is paused only by
/// the start after the [`schedule::CUT_READS`]th death after the stop.
#[test]
fn a_recorded_clean_stop_clears_the_cut_reads_so_the_deaths_after_it_count_from_none() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    for _ in 1..schedule::CUT_READS {
        a_start_that_dies_reading(&state, &b);
    }
    a_start_that_dies_reading(&state, &b);
    let at_the_stop = counts(&state, &b).0;
    a_recorded_clean_stop(&state);

    let mut paused = Vec::new();
    for _ in 0..=schedule::CUT_READS {
        a_start_that_dies_reading(&state, &b);
        paused.push(pause_and_last_scan(&state, &b).0);
    }

    let each = usize::try_from(schedule::CUT_READS).expect("a count");
    let mut paused_after = vec![false; each];
    paused_after.push(true);
    assert_eq!(
        (at_the_stop, paused),
        (schedule::CUT_READS - 1, paused_after),
        "(b's cut reads as the server stopped, whether b is paused after each start after the \
         stop)"
    );
}

/// O456, the owner's reset, for the backstop: the start after a recorded
/// clean stop clears the take-ups the deaths before it left and, as the stop
/// killed nothing, counts none of its own. So a, whose cut scan was taken up
/// to the limit, the last take-up stopped, is taken up again, and is paused
/// only once [`schedule::TAKE_UPS`] more starts have taken it up and died.
#[test]
fn a_recorded_clean_stop_clears_the_take_ups_so_the_deaths_after_it_count_from_none() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    for _ in 1..schedule::TAKE_UPS {
        a_start_that_dies(&state);
    }
    a_start_that_dies(&state);
    let at_the_stop = take_ups(&state, &a);
    a_recorded_clean_stop(&state);

    let mut paused = Vec::new();
    for _ in 0..=schedule::TAKE_UPS + 1 {
        a_start_that_dies(&state);
        paused.push(pause_and_last_scan(&state, &a).0);
    }

    let each = usize::try_from(schedule::TAKE_UPS + 1).expect("a count");
    let mut paused_after = vec![false; each];
    paused_after.push(true);
    assert_eq!(
        (at_the_stop, paused),
        (schedule::TAKE_UPS, paused_after),
        "(a's take-ups as the server stopped, whether a is paused after each start after the \
         stop)"
    );
}

/// O456, the owner's reset: a recorded clean stop clears the counts, never a
/// pause, so a directory a start paused at the limit stays paused, and the
/// start after the stop takes nothing, until Scan is pressed.
#[test]
fn a_directory_paused_at_a_limit_stays_paused_across_a_recorded_clean_stop() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    for _ in 0..=schedule::TAKE_UPS {
        a_start_that_dies(&state);
    }
    assert!(
        pause_and_last_scan(&state, &a).0,
        "the fixture: the start after the last take-up paused a"
    );
    a_recorded_clean_stop(&state);

    let calls = a_start_that_dies(&state);

    assert_eq!(
        (calls, pause_and_last_scan(&state, &a).0, counts(&state, &a)),
        (Vec::<Vec<i64>>::new(), true, (0, 0)),
        "(what the start after the stop takes, whether a is paused, a's (cut reads, take-ups))"
    );
}

/// O456: a startup tick that cannot read the store has counted no take-up,
/// so it records no start: a clean stop before the next tick records
/// nothing, and the start after counts the take-up the death before left.
#[test]
fn a_startup_tick_that_cannot_read_the_store_records_no_start() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    let mut scheduler = Scheduler::after(super::count_last_end(&state.library));
    state
        .library
        .conn()
        .execute_batch("ALTER TABLE library_root RENAME TO library_root_away")
        .expect("moves the table the read needs out of its way");
    let failed = started_ids(&mut scheduler, &state, NOW);
    state
        .library
        .conn()
        .execute_batch("ALTER TABLE library_root_away RENAME TO library_root")
        .expect("puts it back");
    assert!(failed.is_err(), "the fixture: the read fails: {failed:?}");

    let recorded = scan::record_stop(&state.library.conn()).expect("asks to record the stop");
    let calls = a_start_that_dies(&state);

    assert_eq!(
        (recorded, calls, take_ups(&state, &a)),
        (false, vec![vec![a.id]], 1),
        "(whether the stop was recorded, what the next start takes, a's take-ups)"
    );
}

/// O456: a start that cannot read how the server before it ended counts it as
/// a death would be counted, so its startup tick counts a take-up of the
/// held directory, the backstop.
#[test]
fn a_start_that_cannot_read_the_last_end_counts_the_take_ups() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    state
        .library
        .conn()
        .execute_batch("ALTER TABLE server_run RENAME TO server_run_away")
        .expect("moves the table the read needs out of its way");
    let stopped = super::count_last_end(&state.library);
    state
        .library
        .conn()
        .execute_batch("ALTER TABLE server_run_away RENAME TO server_run")
        .expect("puts it back");

    let calls =
        started_ids(&mut Scheduler::after(stopped), &state, NOW).expect("the tick reads the store");

    assert_eq!(
        (stopped, calls, take_ups(&state, &a)),
        (false, vec![vec![a.id]], 1),
        "(read as a clean stop, what the startup tick takes, a's take-ups)"
    );
}

/// O456: a take-up that runs to its end clears the count with the mark, so
/// the directory's next cut is taken up as its first was, though the take-ups
/// before it used up every one the count allows.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_take_up_that_runs_to_its_end_clears_the_count_for_the_next_cut() {
    let (_router, state, _fixture) = test_support::state_with_two_scanned_roots();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    cut(&state, &a);
    for _ in 1..schedule::TAKE_UPS {
        a_start_that_dies(&state);
    }
    let mut last = Vec::new();
    Scheduler::new()
        .tick(&state, NOW, |roots, started| {
            last.push(scan_jobs::spawn(
                std::sync::Arc::clone(&state),
                roots,
                started,
                Reread::Batch,
            ));
        })
        .expect("the startup tick");
    assert_eq!(
        last.len(),
        1,
        "the fixture: the last take-up the count allows takes a up"
    );
    for job in last {
        job.await.expect("the scan taken up ends");
    }
    let ended = (is_held(&state, &a), take_ups(&state, &a));
    cut(&state, &a);

    let calls = a_start_that_dies(&state);

    assert_eq!(
        (ended, calls, take_ups(&state, &a)),
        ((false, 0), vec![vec![a.id]], 1),
        "((held, take-ups) once the take-up ends, what the start after the next cut takes, \
         a's take-ups then)"
    );
}

/// Design O314 §5, ruling 9, at the first point a stop can cut a job: a
/// scan of an Off directory cut while it waits for the job lock, which never
/// walked, is taken up at the next start.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_scan_of_an_off_directory_cut_while_queued_is_taken_up_at_the_next_start() {
    let (_router, state, fixture) = test_support::state_with_two_scanned_roots_on_disk();
    let (a, b) = a_and_b(&state);
    schedule_of(&state, &a, Some(0), NOW);
    schedule_of(&state, &b, Some(0), NOW);
    let held = test_support::holding_the_job(&state);
    let started = Instant::now();
    scan_jobs::reserve(&state, std::slice::from_ref(&b), started, None).expect("reserves b");
    let queued = scan_jobs::spawn(
        std::sync::Arc::clone(&state),
        vec![b.clone()],
        started,
        Reread::Dir,
    );
    assert_eq!(
        until_stored(&state, &b, "waiting").await.as_deref(),
        Some("waiting"),
        "the fixture: b's scan is queued"
    );

    // The next process: its own state over the same store, whose job lock the
    // queued scan never takes.
    let next = std::sync::Arc::new(ServeState {
        library: std::sync::Arc::new(test_support::the_store_elsewhere(&state)),
        cache_dir: fixture.join("next-covers"),
        ..test_support::state(fixture.path())
    });
    scan::interrupt_derives(&next.library.conn()).expect("rewrites the cut words");
    let now = schedule::now(&next.library.conn()).expect("the store's clock");
    let mut calls = Vec::new();
    let mut startup = Vec::new();
    Scheduler::new()
        .tick(&next, &now, |roots, started| {
            calls.push(ids(&roots));
            startup.push(scan_jobs::spawn(
                std::sync::Arc::clone(&next),
                roots,
                started,
                Reread::Batch,
            ));
        })
        .expect("the startup tick");
    for job in startup {
        job.await.expect("the startup scan ends");
    }
    let after = (stored(&next, &b), is_held(&next, &b));
    drop(held);
    queued.await.expect("the queued scan's thread ends");

    assert_eq!(
        (calls, after),
        (vec![vec![b.id]], (Some("ok".to_string()), false)),
        "(what the startup tick takes, then b's word and whether it is held)"
    );
}
