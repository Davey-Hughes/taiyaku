//! The directory scans the server answers for without a press (spec
//! `docs/superpowers/specs/2026-11-10-pre-deploy-design.md`, §4): at its
//! start, the scans an earlier process cut as they waited or derived; then each
//! directory's scan on its schedule, as one job per tick (O51). The first tick
//! takes every directory not Off, and every one whose scan a stop cut, whatever
//! its schedule (Design O314 §5, ruling 9), but pauses until Scan is pressed
//! one whose files [`schedule::CUT_READS`] processes were reading as they
//! ended, and, the backstop, every one a scan held that it has taken up
//! [`schedule::TAKE_UPS`] times without the scan ending (O456). A clean stop
//! counts toward neither, and the start after it clears both counts
//! ([`count_last_end`]).

use std::io::Write as _;
use std::sync::Arc;
use std::time::{Duration, Instant};

use taiyaku_library::{scan, schedule};

use crate::ServeState;
use crate::scan_jobs::{self, Reread};

/// How often the scheduler reads the schedule. A `PATCH`, an add or a removal
/// is read at the next tick, so nothing has to wake it.
pub(crate) const TICK: Duration = Duration::from_secs(30);

// A directory is scanned up to a tick after it falls due; a tick as long as
// the shortest interval would let that lateness reach a whole interval.
const _: () = assert!(TICK.as_secs() < schedule::MIN_INTERVAL_SECS.cast_unsigned());

/// Rewrite every directory an earlier process left `waiting` or `deriving` to
/// `interrupted` (O186), and say so on stderr where one was.
///
/// **`serve` calls it before the bind.** Only this server writes either word,
/// and until it listens no scan of its own has begun, so each is a scan that a
/// stop, a panic or a refused write (O272) left without its last word; later,
/// it could rewrite a running scan's.
///
/// Never fatal, like the session sweeps beside its call. Not `eprintln!`,
/// which panics when nothing reads stderr.
pub(crate) fn interrupt_cut_derives(library: &taiyaku_library::Library) {
    let line = match taiyaku_library::scan::interrupt_derives(&library.conn()) {
        Ok(0) => return,
        Ok(marked) => {
            format!(
                "marked {marked} directory scan(s) cut while waiting or deriving as interrupted"
            )
        }
        Err(why) => {
            format!(
                "could not mark directory scans cut while waiting or deriving as interrupted: {why}"
            )
        }
    };
    let _ = writeln!(std::io::stderr(), "{line}");
}

/// Read how the server before this one ended ([`scan::count_last_end`]):
/// count a cut read of the directory it was reading as it ended, and say it
/// on stderr, or count nothing after a clean stop (O456), which it answers
/// for [`spawn`], whose startup tick then counts no take-up either.
///
/// **`serve` calls it before the bind**, as [`interrupt_cut_derives`], since
/// later it would count a running scan's read. Never fatal: a refused read
/// counts nothing and answers false, so the take-ups, the backstop, still count.
/// Not `eprintln!`, which panics with no stderr.
pub(crate) fn count_last_end(library: &taiyaku_library::Library) -> bool {
    let (lines, stopped) = match scan::count_last_end(&library.conn()) {
        Ok(scan::LastEnd::Stopped) => (Vec::new(), true),
        Ok(scan::LastEnd::Cut(counted)) => (
            counted
                .into_iter()
                .map(|dir| {
                    format!(
                        "taiyaku: the server ended while a scan read the files of {}: {} \
                         time(s) counted; at {} the scan is paused until Scan is pressed",
                        dir.path.display(),
                        dir.cut_reads,
                        schedule::CUT_READS
                    )
                })
                .collect(),
            false,
        ),
        Err(why) => (
            vec![format!(
                "taiyaku: could not count the scans the server's end cut while reading: {why}"
            )],
            false,
        ),
    };
    let mut stderr = std::io::stderr();
    for line in lines {
        let _ = writeln!(stderr, "{line}");
    }
    stopped
}

/// Pause each directory a start gives up ([`schedule::GIVE_UP`];
/// [`scan::pause_taken_up`]), and say each on stderr, so a scan that kills
/// the process stops restarting a server under a restart policy (O456). One
/// a scan holds is left to it: after a panicked tick the next is a startup
/// tick, while the take-ups it started may still run.
///
/// Never fatal: the schedule leaves a directory at a limit out even if the
/// pause is refused, though another job's derive may still read its files.
/// `writeln!`, not `eprintln!`, which panics with no stderr.
fn pause_taken_up(state: &ServeState) {
    // The guard drops with this statement, as the tick's own read's does.
    let roots = scan::roots(&state.library.conn());
    let paused = roots.and_then(|roots| {
        let free = scan_jobs::not_held(state, roots);
        let conn = state.library.working()?;
        scan::pause_taken_up(&conn, schedule::GIVE_UP, &free)
    });
    let lines = match paused {
        Ok(paused) => paused
            .into_iter()
            .map(|dir| match dir.why {
                scan::GaveUp::CutReads(times) => format!(
                    "taiyaku: paused {} until Scan is pressed: the server ended {times} times \
                     while a scan read its files",
                    dir.path.display()
                ),
                scan::GaveUp::TakenUp(times) => format!(
                    "taiyaku: paused {} until Scan is pressed: {times} starts took up a cut \
                     scan of it and none of them ended",
                    dir.path.display()
                ),
            })
            .collect(),
        Err(why) => vec![format!(
            "taiyaku: could not pause the directories whose cut scan a start gave up: {why}"
        )],
    };
    let mut stderr = std::io::stderr();
    for line in lines {
        let _ = writeln!(stderr, "{line}");
    }
}

/// What one tick takes, carried from tick to tick.
pub(crate) struct Scheduler {
    /// Whether the next tick is the startup scan, which takes every directory
    /// that is not Off, due or not (spec §4), and every one whose scan a stop
    /// cut, whatever its schedule ([`schedule::scheduled`]), counting a
    /// take-up of each of those, after it pauses each one a start gives up
    /// ([`schedule::GIVE_UP`]; O456). It stays set until a tick
    /// has read the store and either reserved its batch or found nothing to
    /// start, so a failed read, or a batch a press's reservation refused, is
    /// tried again whole at the next tick, and counts nothing.
    first: bool,
    /// Whether the startup tick counts those take-ups: not after a clean stop
    /// of the server before ([`count_last_end`]), which cut those scans and
    /// killed none.
    counts_take_ups: bool,
}

impl Scheduler {
    /// A start's scheduler after a server that did not stop cleanly, a death
    /// among its ends: its startup tick counts take-ups.
    #[cfg(test)]
    pub(crate) fn new() -> Self {
        Self::after(false)
    }

    /// A start's scheduler after a server that stopped cleanly or not,
    /// `stopped` ([`count_last_end`]).
    pub(crate) fn after(stopped: bool) -> Self {
        Self {
            first: true,
            counts_take_ups: !stopped,
        }
    }

    /// End the startup tick, once, and record that it ran
    /// ([`scan::mark_started`]), so a clean stop of this server may be
    /// recorded from now on: until then the take-ups the last end left are
    /// still to count, and a stop must leave them to the next start. Never
    /// fatal: a refused record leaves this server's stop counted as a death
    /// would be.
    fn started(&mut self, state: &ServeState) {
        if !std::mem::replace(&mut self.first, false) {
            return;
        }
        if let Err(why) = state
            .library
            .working()
            .and_then(|conn| scan::mark_started(&conn))
        {
            // Not `eprintln!`, which panics when nothing reads stderr.
            let _ = writeln!(
                std::io::stderr(),
                "taiyaku: could not record that the startup scans began, so this server's \
                 stop will count as a death: {why}"
            );
        }
    }

    /// Reserve, as one batch under no library, every directory this tick
    /// takes whose slot no scan holds, sorted by path, and hand the batch and
    /// its start instant to `start`. Nothing is started where none is left,
    /// or where [`scan_jobs::reserve`] refuses the batch: a press raced the
    /// tick, and the next tick takes it again.
    ///
    /// `now` is the store's clock in its `datetime()` shape
    /// ([`schedule::now`]); a test hands its own.
    ///
    /// # Errors
    ///
    /// The store's own words where the schedule could not be read.
    pub(crate) fn tick(
        &mut self,
        state: &ServeState,
        now: &str,
        mut start: impl FnMut(Vec<scan::Root>, Instant),
    ) -> Result<(), String> {
        if self.first {
            pause_taken_up(state);
        }
        // The guard drops with this statement: a job's `Library::working`
        // takes the same mutex where the library is in memory.
        let listed = schedule::scheduled(&state.library.conn(), now)?;
        let taken = listed
            .into_iter()
            .filter(|listed| self.first || listed.due)
            .map(|listed| listed.root)
            .collect();
        // A directory a scan holds is passed over, and that scan writes the
        // `last_scan_at` that satisfies its timer (spec §4).
        let batch = scan_jobs::not_held(state, taken);
        if batch.is_empty() {
            self.started(state);
            return Ok(());
        }
        let started = Instant::now();
        if scan_jobs::reserve(state, &batch, started, None).is_err() {
            return Ok(());
        }
        if self.first && self.counts_take_ups {
            // Once the batch holds its slots, so a batch a press refused
            // counts nothing, and before its job starts, so a job that kills
            // the process has been counted (O456). Best-effort, as the job's
            // own marks are: a refused count takes the scan up uncounted.
            if let Err(why) = state
                .library
                .working()
                .and_then(|conn| scan::count_take_ups(&conn, &batch))
            {
                // Not `eprintln!`, which panics when nothing reads stderr.
                let _ = writeln!(
                    std::io::stderr(),
                    "taiyaku: could not count a take-up of a cut scan: {why}"
                );
            }
        }
        // Before the job starts, as the count is: a job that kills the
        // process leaves the record with no stop, which reads as a death.
        self.started(state);
        start(batch, started);
        Ok(())
    }
}

/// Run a [`Scheduler`]'s tick every `every`, the first at once, each on the
/// blocking pool since it reads the store, and start each batch with
/// [`scan_jobs::spawn`] as a [`Reread::Batch`].
///
/// **`serve` spawns it after the bind**, so the server answers while the
/// startup scan runs, **and after [`interrupt_cut_derives`]**, which would
/// otherwise rewrite this batch's `deriving` to `interrupted` (O186), and
/// [`count_last_end`], whose answer is `stopped`.
pub(crate) fn spawn(
    state: Arc<ServeState>,
    every: Duration,
    stopped: bool,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut ticks = tokio::time::interval(every);
        ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut scheduler = Scheduler::after(stopped);
        loop {
            ticks.tick().await;
            let ticking = Arc::clone(&state);
            let ticked = tokio::task::spawn_blocking(move || {
                let mut scheduler = scheduler;
                // Read apart from the tick, whose own read takes the guard.
                let now = schedule::now(&ticking.library.conn());
                let outcome = now.and_then(|now| {
                    scheduler.tick(&ticking, &now, |roots, started| {
                        scan_jobs::spawn(Arc::clone(&ticking), roots, started, Reread::Batch);
                    })
                });
                (scheduler, outcome)
            })
            .await;
            let line = match ticked {
                Ok((kept, outcome)) => {
                    scheduler = kept;
                    outcome
                        .err()
                        .map(|why| format!("taiyaku: a scheduled scan could not start: {why}"))
                }
                Err(panicked) => {
                    // The panic took the scheduler with it, so the next tick
                    // is a startup tick.
                    scheduler = Scheduler::after(stopped);
                    Some(format!("taiyaku: a scheduled scan panicked: {panicked}"))
                }
            };
            if let Some(line) = line {
                // Not `eprintln!`, which panics when nothing reads stderr.
                let _ = writeln!(std::io::stderr(), "{line}");
            }
        }
    })
}

#[cfg(test)]
mod tests;
