use super::*;

#[tokio::test]
async fn active_preempts_prefetch_and_background_waiters() {
    use std::sync::Arc;
    use tokio::sync::Mutex as AsyncMutex;

    let sem = Arc::new(PrioritySemaphore::new(1));
    let held = sem.acquire(Priority::Active).await;
    let order = Arc::new(AsyncMutex::new(Vec::<&'static str>::new()));

    let mut tasks = Vec::new();
    for (label, prio) in [
        ("background", Priority::Background),
        ("prefetch", Priority::Prefetch),
        ("active", Priority::Active),
    ] {
        let sem = Arc::clone(&sem);
        let order = Arc::clone(&order);
        tasks.push(tokio::spawn(async move {
            let _permit = sem.acquire(prio).await;
            order.lock().await.push(label);
        }));
        tokio::task::yield_now().await;
    }

    drop(held);
    for t in tasks {
        t.await.expect("task completes");
    }
    assert_eq!(
        *order.lock().await,
        vec!["active", "prefetch", "background"]
    );
}

#[tokio::test]
async fn dropped_waiter_cancels_without_consuming_permit() {
    use std::sync::Arc;

    let sem = Arc::new(PrioritySemaphore::new(1));
    let held = sem.acquire(Priority::Active).await;

    let mut bg = Box::pin(sem.acquire(Priority::Background));
    // Poll once so it registers as a pending waiter.
    let waker = std::task::Waker::noop();
    let mut cx = std::task::Context::from_waker(waker);
    assert!(bg.as_mut().poll(&mut cx).is_pending());
    drop(bg);

    let sem_active = Arc::clone(&sem);
    let active_task = tokio::spawn(async move {
        let _permit = sem_active.acquire(Priority::Active).await;
    });
    tokio::task::yield_now().await;

    drop(held);
    tokio::time::timeout(std::time::Duration::from_secs(2), active_task)
        .await
        .expect("active waiter wakes immediately")
        .expect("task joined");

    // Permit was cleanly returned and not leaked by the dropped background waiter.
    assert!(sem.try_acquire().is_some());
}

/// A waiter that `release` handed the permit to, dropped before it ran,
/// gives the permit back: a request whose client left in that window would
/// otherwise take one of the server's two generation permits with it.
#[test]
fn a_waiter_dropped_after_it_was_handed_the_permit_gives_it_back() {
    let sem = PrioritySemaphore::new(1);
    let held = sem.try_acquire().expect("the one permit");
    let mut waiter = Box::pin(sem.acquire(Priority::Active));
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    assert!(
        waiter.as_mut().poll(&mut cx).is_pending(),
        "the fixture: the waiter queues behind the held permit"
    );

    drop(held);
    drop(waiter);

    assert!(
        sem.try_acquire().is_some(),
        "the permit handed to a waiter that never ran is free again"
    );
}

/// An acquire that found a permit free took it at once; dropped before it
/// was ever polled, it gives that permit back.
#[test]
fn an_acquire_granted_at_once_and_dropped_unpolled_gives_its_permit_back() {
    let sem = PrioritySemaphore::new(1);
    let granted = sem.acquire(Priority::Background);
    assert!(
        sem.try_acquire().is_none(),
        "the fixture: the acquire took the one permit when it was made"
    );

    drop(granted);

    assert!(
        sem.try_acquire().is_some(),
        "the permit of an acquire never polled is free again"
    );
}

/// The app's own hint lowers a reading page to the prefetch lane, and only a
/// reading page. A browser's RFC 9218 `Priority` header, which it sends on
/// its own by its own reckoning, lowers nothing, at any urgency: read, it
/// would put pages on screen in the prefetch lane.
#[test]
fn request_priority_reads_only_the_apps_own_header() {
    let mut headers = axum::http::HeaderMap::new();
    assert_eq!(
        request_priority(&headers, Priority::Active),
        Priority::Active
    );
    assert_eq!(
        request_priority(&headers, Priority::Background),
        Priority::Background
    );

    headers.insert("x-taiyaku-priority", "low".parse().unwrap());
    assert_eq!(
        request_priority(&headers, Priority::Active),
        Priority::Prefetch
    );
    assert_eq!(
        request_priority(&headers, Priority::Background),
        Priority::Background
    );

    for urgency in ["u=5, i", "u=6", "u=7", "u=1"] {
        let mut browser = axum::http::HeaderMap::new();
        browser.insert("priority", urgency.parse().unwrap());
        assert_eq!(
            request_priority(&browser, Priority::Active),
            Priority::Active,
            "Priority: {urgency}"
        );
    }
}
