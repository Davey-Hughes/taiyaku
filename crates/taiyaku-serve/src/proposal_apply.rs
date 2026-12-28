//! Apply accepted proposals to the served library using its current rules.

use std::io::Write as _;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use serde::Serialize;
use taiyaku_library::proposal_processing::{self as processing, Batch, Outcome};
use taiyaku_library::{derive, lease};

use crate::{ServeState, fingerprint_pass, registry::Refresh, scan_jobs::panic_message};

#[derive(Clone, Debug, Default, Serialize)]
pub(crate) struct ProposalUpdate {
    requested: i64,
    completed: i64,
    /// Completed in the store at startup, even if the local catalog is stale.
    startup_completed: i64,
    applying_through: Option<i64>,
    retryable_through: Option<i64>,
    phase: Phase,
    latest: Option<Batch>,
    problem: Option<Batch>,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Phase {
    #[default]
    Idle,
    Waiting,
    Applying,
    Failed,
}

#[derive(Default)]
pub(crate) struct Coordinator {
    progress: Mutex<Progress>,
    #[cfg(test)]
    hook: Mutex<Option<Hook>>,
    #[cfg(test)]
    idle: std::sync::Condvar,
}

impl std::fmt::Debug for Coordinator {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Coordinator").finish_non_exhaustive()
    }
}

#[derive(Default)]
struct Progress {
    update: ProposalUpdate,
    /// A peer's batch may project differently in this server's catalog.
    catalog_warning: Option<Batch>,
    failed_through: Option<i64>,
    blocked: Option<Blocker>,
    running: bool,
    wake: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Blocker {
    Storage,
    Lease,
    Refresh,
}

#[derive(PartialEq, Eq)]
enum Retry {
    Accepted,
    Stale,
    CatchUp,
}

impl Progress {
    fn phase(&self) -> Phase {
        if self.update.applying_through.is_some() {
            Phase::Applying
        } else if self.blocked.is_some() || self.failed_through == Some(self.update.requested) {
            Phase::Failed
        } else if self.update.requested > self.update.completed.max(self.update.startup_completed) {
            Phase::Waiting
        } else {
            Phase::Idle
        }
    }

    fn retryable_through(&self, phase: Phase) -> Option<i64> {
        let cutoff = self.update.requested;
        if phase != Phase::Failed || cutoff <= self.update.completed {
            return None;
        }
        match self.blocked {
            Some(_) => Some(cutoff),
            None => self.failed_through.filter(|&through| through == cutoff),
        }
    }
}

impl Coordinator {
    pub(crate) fn snapshot(&self) -> ProposalUpdate {
        let (mut update, catalog_warning) = {
            let progress = locked(&self.progress);
            let phase = progress.phase();
            let update = ProposalUpdate {
                phase,
                retryable_through: progress.retryable_through(phase),
                ..progress.update.clone()
            };
            (update, progress.catalog_warning.clone())
        };
        if let Some(warning) = catalog_warning
            && warning.through <= update.completed
        {
            if let Some(latest) = &mut update.latest {
                include_catalog_warning(latest, &warning);
            }
            match &mut update.problem {
                Some(problem) if problem.through >= warning.through => {
                    include_catalog_warning(problem, &warning);
                }
                _ => update.problem = Some(warning),
            }
        }
        update
    }

    /// Publish the commit while the shared connection is still held, keeping
    /// the feed current even while the worker waits for a library job.
    pub(crate) fn requested(&self, sequence: i64) {
        let mut progress = locked(&self.progress);
        progress.update.requested = progress.update.requested.max(sequence);
        progress.blocked = None;
    }

    fn retry(&self, conn: &rusqlite::Connection, sequence: i64) -> Result<Retry, String> {
        let durable = processing::retry(conn, sequence)?;
        let stored = (!durable).then(|| processing::read(conn)).transpose()?;
        let mut progress = locked(&self.progress);
        if let Some(stored) = stored {
            let newer_request = stored.requested > progress.update.requested;
            let durable_completion = stored.completed > progress.update.completed;
            if match progress.blocked {
                Some(Blocker::Refresh) => newer_request,
                Some(Blocker::Storage) => {
                    newer_request || (durable_completion && stored.completed == stored.requested)
                }
                _ => false,
            } {
                // A newer decision is work for the worker even if the
                // browser's retry names an older cutoff.
                progress.update.requested = stored.requested;
                progress.failed_through = stored.failed_through;
                progress.blocked = None;
                return Ok(Retry::CatchUp);
            }
            let retryable = match progress.blocked {
                Some(Blocker::Lease) => sequence > progress.update.completed,
                Some(Blocker::Refresh) => durable_completion,
                Some(Blocker::Storage) => runnable(&stored),
                None => false,
            };
            if !retryable || sequence != progress.update.requested || sequence != stored.requested {
                return Ok(Retry::Stale);
            }
        }
        progress.update.requested = progress.update.requested.max(sequence);
        if progress.failed_through == Some(sequence) {
            progress.failed_through = None;
        }
        progress.blocked = None;
        Ok(Retry::Accepted)
    }

    /// Publish with the shared connection held so this snapshot and the
    /// handlers' post-commit notifications cannot overtake each other.
    fn loaded(&self, stored: processing::State, catalog_current: bool) -> bool {
        let pending = runnable(&stored);
        let mut progress = locked(&self.progress);
        progress.update.requested = progress.update.requested.max(stored.requested);
        if catalog_current {
            progress.update.completed = stored.completed;
        }
        progress.update.applying_through = None;
        progress.update.latest = stored.latest;
        progress.update.problem = stored.problem;
        progress.failed_through = stored.failed_through;
        progress.blocked = None;
        pending
    }

    fn applying(&self, through: i64) {
        let mut progress = locked(&self.progress);
        progress.update.requested = progress.update.requested.max(through);
        progress.update.applying_through = Some(through);
    }

    fn needs_catalog_refresh(&self, completed: i64) -> bool {
        completed > locked(&self.progress).update.completed
    }

    fn catalog_warning(&self, stored: &processing::State, kept: Vec<String>) {
        let messages = catalog_messages(kept).collect();
        let mut progress = locked(&self.progress);
        let first = stored
            .latest
            .as_ref()
            .filter(|batch| batch.through == stored.completed && batch.outcome == Outcome::Updated)
            .map_or(progress.update.completed + 1, |batch| batch.first);
        progress.catalog_warning = Some(Batch {
            first,
            through: stored.completed,
            outcome: Outcome::Updated,
            messages,
        });
    }

    fn storage_failed(&self, why: &str) {
        let _ = writeln!(std::io::stderr(), "taiyaku: applying proposals: {why}");
        let mut progress = locked(&self.progress);
        progress.update.applying_through = None;
        let through = progress.update.requested;
        progress.blocked = Some(Blocker::Storage);
        if through > progress.update.completed {
            progress.update.problem = Some(Batch {
                first: progress.update.completed + 1,
                through,
                outcome: Outcome::DeriveFailed,
                messages: vec![format!("Could not record proposal processing: {why}")],
            });
        }
    }

    fn blocked_locally(&self, blocker: Blocker, through: i64, outcome: Outcome, message: String) {
        let _ = writeln!(std::io::stderr(), "taiyaku: applying proposals: {message}");
        let mut progress = locked(&self.progress);
        if through < progress.update.requested {
            return;
        }
        progress.update.requested = through;
        progress.blocked = Some(blocker);
        progress.update.problem = Some(Batch {
            first: progress.update.completed + 1,
            through,
            outcome,
            messages: vec![message],
        });
    }

    /// A kick either sets `wake` for this worker or sees `running` clear and
    /// starts another. There is no gap between checking one and changing the other.
    fn idle_unless_woken(&self) -> bool {
        let mut progress = locked(&self.progress);
        if std::mem::take(&mut progress.wake) {
            return false;
        }
        progress.running = false;
        #[cfg(test)]
        self.idle.notify_all();
        true
    }
}

pub(crate) fn retry(state: &Arc<ServeState>, sequence: i64) -> Result<bool, String> {
    let retry = state
        .jobs_ended
        .proposals
        .retry(&state.library.conn(), sequence)?;
    if retry != Retry::Stale {
        kick(state);
    }
    Ok(retry == Retry::Accepted)
}

pub(crate) fn startup(state: &Arc<ServeState>) {
    let coordinator = &state.jobs_ended.proposals;
    let pending = {
        let conn = state.library.conn();
        processing::read(&conn).map(|stored| {
            if coordinator.needs_catalog_refresh(stored.completed) {
                // History sets the baseline for browser notices; only the
                // worker can confirm the served catalog under the derive lease.
                let mut progress = locked(&coordinator.progress);
                progress.update.startup_completed = stored.completed;
                progress.update.requested = stored.requested;
                progress.update.problem = stored.problem;
                progress.failed_through = stored.failed_through;
                true
            } else {
                coordinator.loaded(stored, true)
            }
        })
    };
    match pending {
        Ok(true) => kick(state),
        Ok(false) => {}
        Err(why) => coordinator.storage_failed(&why),
    }
}

pub(crate) fn kick(state: &Arc<ServeState>) {
    let coordinator = &state.jobs_ended.proposals;
    {
        let mut progress = locked(&coordinator.progress);
        if progress.running {
            progress.wake = true;
            return;
        }
        progress.running = true;
    }
    loop {
        let applying = Arc::clone(state);
        let Err(why) = std::thread::Builder::new()
            .name("proposal-apply".into())
            .spawn(move || run(&applying))
        else {
            return;
        };
        coordinator.storage_failed(&format!("starting the proposal worker: {why}"));
        if coordinator.idle_unless_woken() {
            return;
        }
    }
}

fn run(state: &Arc<ServeState>) {
    let coordinator = &state.jobs_ended.proposals;
    loop {
        // A kick already received is covered by the durable read this pass
        // is about to make. A later kick must be checked before going idle.
        locked(&coordinator.progress).wake = false;
        match caught(|| run_batch(state)) {
            Ok(true) => continue,
            Ok(false) => {}
            Err(why) => coordinator.storage_failed(&why),
        }
        #[cfg(test)]
        coordinator.at(Event::BeforeIdle);
        if coordinator.idle_unless_woken() {
            return;
        }
    }
}

/// Whether there is another runnable batch, including after a failed attempt.
fn run_batch(state: &Arc<ServeState>) -> Result<bool, String> {
    let coordinator = &state.jobs_ended.proposals;
    let job = state
        .library_job
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    let working = state.library.working()?;
    let lease = state
        .library
        .derive_lease(lease::Wait::Yes(&mut |_| {}))
        .and_then(|lease| {
            lease.ok_or_else(|| "could not take the proposal update's derive lease".to_owned())
        });
    let lease = match lease {
        Ok(lease) => lease,
        Err(why) => {
            drop(working);
            let conn = state.library.conn();
            let stored = processing::read(&conn)?;
            if !runnable(&stored) && !coordinator.needs_catalog_refresh(stored.completed) {
                return Ok(coordinator.loaded(stored, true));
            }
            drop(conn);
            // A peer may be deriving this cutoff. Only the lease holder
            // can pause it in the store or pair completion with a refresh.
            coordinator.blocked_locally(
                Blocker::Lease,
                stored.requested,
                Outcome::DeriveFailed,
                format!("The decision is saved, but the library update could not take the derive lease: {why}"),
            );
            return Ok(false);
        }
    };
    let (pending, updated) = lease.holding(|| {
        let stored = processing::read(&working)?;
        if coordinator.needs_catalog_refresh(stored.completed) || !runnable(&stored) {
            drop(working);
            return Ok((observe_completion(state, &stored)?, false));
        }
        let through = stored.requested;
        coordinator.applying(through);
        let derived = caught(|| {
            #[cfg(test)]
            coordinator.at(Event::Applying(through));
            derive::derive_with(&working, derive::Documents::Reconcile)
        });
        // Refresh opens its own working connection, which for an in-memory
        // library is the same connection as the one used for the derive.
        drop(working);
        let refreshed = caught(|| {
            #[cfg(test)]
            coordinator.at(Event::BeforeRefresh);
            state.works.refresh_if_moved(&state.library)
        });
        let batch = result(stored.completed + 1, through, derived, refreshed);
        // A failed derive can still have committed works before it failed.
        state.jobs_ended.ended.fetch_add(1, Ordering::SeqCst);
        let conn = state.library.conn();
        processing::finish(&conn, &batch)?;
        let pending = coordinator.loaded(
            processing::read(&conn)?,
            batch.outcome != Outcome::RefreshFailed,
        );
        Ok::<_, String>((pending, batch.outcome == Outcome::Updated))
    })?;
    drop(lease);
    drop(job);
    if updated {
        fingerprint_pass::kick(state);
    }
    Ok(pending)
}

fn runnable(stored: &processing::State) -> bool {
    stored.requested > stored.completed && stored.failed_through != Some(stored.requested)
}

/// Refresh and announce a peer's completion while the derive lease still
/// protects the cutoff the registry is catching up to.
fn observe_completion(state: &ServeState, stored: &processing::State) -> Result<bool, String> {
    let coordinator = &state.jobs_ended.proposals;
    if coordinator.needs_catalog_refresh(stored.completed) {
        match caught(|| {
            #[cfg(test)]
            coordinator.at(Event::BeforeRefresh);
            state.works.refresh_if_moved(&state.library)
        }) {
            Ok(Refresh::Refreshed { kept }) if !kept.is_empty() => {
                coordinator.catalog_warning(stored, kept);
            }
            Ok(_) => {}
            Err(why) => {
                coordinator.blocked_locally(
                    Blocker::Refresh,
                    stored.requested,
                    Outcome::RefreshFailed,
                    format!(
                        "The library was updated, but the catalog could not be refreshed: {why}"
                    ),
                );
                return Ok(false);
            }
        }
        state.jobs_ended.ended.fetch_add(1, Ordering::SeqCst);
    }
    let conn = state.library.conn();
    Ok(coordinator.loaded(processing::read(&conn)?, true))
}

fn include_catalog_warning(batch: &mut Batch, warning: &Batch) {
    if batch.through == warning.through && batch.outcome == Outcome::Updated {
        for message in &warning.messages {
            if !batch.messages.contains(message) {
                batch.messages.push(message.clone());
            }
        }
    }
}

fn catalog_messages(kept: Vec<String>) -> impl Iterator<Item = String> {
    kept.into_iter()
        .map(|why| format!("Catalog entry kept: {why}"))
}

fn result(
    first: i64,
    through: i64,
    derived: Result<derive::DeriveReport, String>,
    refreshed: Result<Refresh, String>,
) -> Batch {
    let (mut outcome, mut messages) = match derived {
        Ok(report) => {
            let mut messages = report.unfoldable;
            messages.extend(
                report
                    .unwritable_documents
                    .into_iter()
                    .map(|why| format!("Could not write library metadata: {why}")),
            );
            (Outcome::Updated, messages)
        }
        Err(why) => (
            Outcome::DeriveFailed,
            vec![format!(
                "The decision is saved and the library may be partly updated: {why}"
            )],
        ),
    };
    match refreshed {
        Ok(Refresh::Refreshed { kept }) => {
            messages.extend(catalog_messages(kept));
        }
        Ok(Refresh::Unmoved) => {}
        Err(why) => {
            let what = if outcome == Outcome::Updated {
                "The library was updated, but the catalog could not be refreshed"
            } else {
                "The catalog could not be refreshed"
            };
            messages.push(format!("{what}: {why}"));
            outcome = Outcome::RefreshFailed;
        }
    }
    Batch {
        first,
        through,
        outcome,
        messages,
    }
}

fn caught<T>(work: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    catch_unwind(AssertUnwindSafe(work)).map_err(|panic| {
        format!(
            "proposal worker panicked: {}",
            panic_message(panic.as_ref())
        )
    })?
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Event {
    Applying(i64),
    BeforeRefresh,
    BeforeIdle,
}

#[cfg(test)]
impl Coordinator {
    fn set_hook(&self, hook: impl FnMut(Event) + Send + 'static) {
        *locked(&self.hook) = Some(Box::new(hook));
    }

    fn at(&self, event: Event) {
        if let Some(hook) = locked(&self.hook).as_mut() {
            hook(event);
        }
    }

    fn settle(&self, within: std::time::Duration) -> bool {
        let (progress, _) = self
            .idle
            .wait_timeout_while(locked(&self.progress), within, |progress| progress.running)
            .unwrap_or_else(PoisonError::into_inner);
        !progress.running
    }
}

#[cfg(test)]
type Hook = Box<dyn FnMut(Event) + Send>;

#[cfg(test)]
mod tests;
