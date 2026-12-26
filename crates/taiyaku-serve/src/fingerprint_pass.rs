//! The fingerprint pass: in the background, the server reads each readable
//! file in a library with matching on, and stores its pages' fingerprints
//! under the file's content digest for content matching to compare.
//!
//! One pass at a time across the store, on threads of its own: a coordinator
//! lists the units due, again at each kick, and a few workers read them. It
//! takes no job lock and reserves no directory, so nothing a scan or a library
//! route does waits on it. A row is stored as each file is read, so a pass
//! stopped partway, by a cancel or a restart, resumes at the next file. A pass
//! that goes idle uncancelled starts the match pass ([`crate::match_pass`]),
//! which looks up what it read.
//!
//! A worker records each file it decodes, by digest, before its pages are
//! read, and deletes the record once the read ends, however it ends
//! ([`fingerprints::mark_reading`]). A native crash or a kill for memory
//! ends the process before any row is stored, so `serve`'s start counts each
//! record it finds still reading as a death of that file, before the bind
//! ([`count_last_end`]), and at [`schedule::CUT_READS`] stores the file
//! unreadable for this build, which no later pass reads (O638). A listing
//! holding a file with a death counted runs on one worker, so the next death
//! names that file alone.

pub(crate) mod priority;
mod read;

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::Write as _;
#[cfg(test)]
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::Scope;
use std::time::{Duration, Instant};

use taiyaku_library::fingerprints::{self, Outcome, Row, Unit};
use taiyaku_library::progress::Step;
use taiyaku_library::schedule;

use crate::scan_jobs::{Job, JobEnded, panic_message};
use crate::{ServeState, about, fingerprint};
use read::{LargePages, NotIts, Phase, Read};

/// How a pass runs.
pub(crate) struct PassSettings {
    /// Worker threads reading files side by side.
    pub(crate) workers: usize,
    /// How long after a reader is served a page no file starts.
    pub(crate) quiet: Duration,
    /// How often a waiting worker looks again.
    pub(crate) poll: Duration,
    /// The size from which a page's decode, a file's hash or a folder page's
    /// hash runs one at a time across the workers.
    pub(crate) large_page_bytes: usize,
    /// Asked before each walked page is read, with the file and the page's
    /// index: once for each page of each file read.
    #[cfg(test)]
    pub(crate) after_page: Option<PageHook>,
    /// Asked once a listing has found units due and the pass shows its job,
    /// before any is read.
    #[cfg(test)]
    pub(crate) after_listing: Option<Hook>,
    /// Asked with a file whose stamp has been checked, just before it is
    /// hashed.
    #[cfg(test)]
    pub(crate) before_hashing: Option<FileHook>,
    /// Asked with a file the pass has just hashed, before its stamp is taken
    /// again, and while a large file still hashes alone; a folder's hash holds
    /// no lock here, its large pages having each held it in turn.
    #[cfg(test)]
    pub(crate) after_hashing: Option<FileHook>,
    /// Asked with each page of a folder being hashed, opened and sized, under
    /// the large-page lock where its size takes it there, before any of its
    /// bytes are read.
    #[cfg(test)]
    pub(crate) before_page_read: Option<FileHook>,
    /// Asked with each page of a folder being hashed once its bytes are
    /// hashed and dropped, still under whatever lock its size took.
    #[cfg(test)]
    pub(crate) after_page_read: Option<FileHook>,
    /// Counted up while a worker waits for the large-page lock, and down once
    /// it holds it, so a test can see a worker blocked there.
    #[cfg(test)]
    pub(crate) lock_waiters: Option<Arc<std::sync::atomic::AtomicUsize>>,
    /// Asked with a file whose read has ended in a row, before the row waits
    /// for the job lock.
    #[cfg(test)]
    pub(crate) after_read: Option<FileHook>,
    /// Asked as each worker stops, once it is counted out of the queue.
    #[cfg(test)]
    pub(crate) after_stopping: Option<Hook>,
    /// Asked with a file a worker has found it is not to read, before that is
    /// recorded.
    #[cfg(test)]
    pub(crate) after_passing_over: Option<FileHook>,
    /// Asked once a listing `relist_at_kicks` makes has found what is due,
    /// before that is queued.
    #[cfg(test)]
    pub(crate) after_relisting: Option<Hook>,
}

/// What [`PassSettings::after_page`] calls.
#[cfg(test)]
pub(crate) type PageHook = Arc<dyn Fn(&Path, usize) + Send + Sync>;

/// What [`PassSettings::after_listing`], [`PassSettings::after_stopping`] and
/// [`PassSettings::after_relisting`] call.
#[cfg(test)]
pub(crate) type Hook = Arc<dyn Fn() + Send + Sync>;

/// What [`PassSettings::before_hashing`], [`PassSettings::after_hashing`],
/// [`PassSettings::before_page_read`], [`PassSettings::after_page_read`],
/// [`PassSettings::after_read`] and
/// [`PassSettings::after_passing_over`] call.
#[cfg(test)]
pub(crate) type FileHook = Arc<dyn Fn(&Path) + Send + Sync>;

impl Default for PassSettings {
    fn default() -> Self {
        Self {
            // As many as content matching's timings were taken with.
            workers: 4,
            quiet: Duration::from_secs(30),
            poll: Duration::from_secs(1),
            large_page_bytes: fingerprint::LARGE_PAGE_BYTES,
            #[cfg(test)]
            after_page: None,
            #[cfg(test)]
            after_listing: None,
            #[cfg(test)]
            before_hashing: None,
            #[cfg(test)]
            after_hashing: None,
            #[cfg(test)]
            before_page_read: None,
            #[cfg(test)]
            after_page_read: None,
            #[cfg(test)]
            lock_waiters: None,
            #[cfg(test)]
            after_read: None,
            #[cfg(test)]
            after_stopping: None,
            #[cfg(test)]
            after_passing_over: None,
            #[cfg(test)]
            after_relisting: None,
        }
    }
}

#[cfg_attr(
    not(test),
    expect(
        clippy::unused_self,
        reason = "only the test build's hooks read `self`"
    )
)]
impl PassSettings {
    #[cfg(test)]
    fn walked_page(&self, path: &Path, index: usize) {
        if let Some(hook) = &self.after_page {
            hook(path, index);
        }
    }

    #[cfg(not(test))]
    fn walked_page(&self, _: &std::path::Path, _: usize) {}

    #[cfg(test)]
    fn listed(&self) {
        if let Some(hook) = &self.after_listing {
            hook();
        }
    }

    #[cfg(not(test))]
    fn listed(&self) {}

    #[cfg(test)]
    fn hashing(&self, path: &Path) {
        if let Some(hook) = &self.before_hashing {
            hook(path);
        }
    }

    #[cfg(not(test))]
    fn hashing(&self, _: &std::path::Path) {}

    #[cfg(test)]
    fn hashed(&self, path: &Path) {
        if let Some(hook) = &self.after_hashing {
            hook(path);
        }
    }

    #[cfg(not(test))]
    fn hashed(&self, _: &std::path::Path) {}

    #[cfg(test)]
    fn reading_page(&self, page: &Path) {
        if let Some(hook) = &self.before_page_read {
            hook(page);
        }
    }

    #[cfg(not(test))]
    fn reading_page(&self, _: &std::path::Path) {}

    #[cfg(test)]
    fn read_page(&self, page: &Path) {
        if let Some(hook) = &self.after_page_read {
            hook(page);
        }
    }

    #[cfg(not(test))]
    fn read_page(&self, _: &std::path::Path) {}

    #[cfg(test)]
    fn read_ended(&self, path: &Path) {
        if let Some(hook) = &self.after_read {
            hook(path);
        }
    }

    #[cfg(not(test))]
    fn read_ended(&self, _: &std::path::Path) {}

    #[cfg(test)]
    fn stopped(&self) {
        if let Some(hook) = &self.after_stopping {
            hook();
        }
    }

    #[cfg(not(test))]
    fn stopped(&self) {}

    #[cfg(test)]
    fn passing_over(&self, path: &Path) {
        if let Some(hook) = &self.after_passing_over {
            hook(path);
        }
    }

    #[cfg(not(test))]
    fn passing_over(&self, _: &std::path::Path) {}

    #[cfg(test)]
    fn relisting(&self) {
        if let Some(hook) = &self.after_relisting {
            hook();
        }
    }

    #[cfg(not(test))]
    fn relisting(&self) {}
}

/// The fingerprint pass in [`ServeState`]: whether one runs, and its job.
pub struct Pass {
    /// `None` for a pass that never starts.
    settings: Option<PassSettings>,
    state: Mutex<State>,
    /// Signalled under `state` when a kick sets `again` and when a worker
    /// stops, so a coordinator waiting on its workers lists again at once.
    woken: Condvar,
    /// When a reader was last served, in milliseconds from `epoch`, plus one
    /// so that zero says never: a page request pays one store, and a
    /// download one per chunk its body sends.
    reader: AtomicU64,
    epoch: Instant,
    /// The digests whose reads a cancel ended while the job lock was held, or
    /// whose records the store would not delete as their reads ended, so
    /// their records were left for a coordinator to delete once it finds the
    /// lock free ([`drop_unclaimed_once_free`]; O638, O899).
    unmark_later: Mutex<Vec<String>>,
    /// By directory and path, the digest a folder's walk hashed every page
    /// to where its entry held another, kept for a later pass's walk to
    /// confirm (O898); a pass tries each unit once, so a walk that matches one
    /// is a later pass's. Here, not in the store, since a restart that loses
    /// one costs only a pass's delay; an entry gone or changed since is never
    /// confirmed, as its stamp no longer matches.
    candidates: Mutex<HashMap<(i64, String), Candidate>>,
}

/// A digest a folder's walk hashed every page to, and the digest, size and
/// mtime its entry held as the walk read it: the folder as it was.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Candidate {
    against: (String, i64, i64),
    walked: String,
}

impl Default for Pass {
    fn default() -> Self {
        Self {
            settings: None,
            state: Mutex::default(),
            woken: Condvar::new(),
            reader: AtomicU64::new(0),
            epoch: Instant::now(),
            unmark_later: Mutex::default(),
            candidates: Mutex::default(),
        }
    }
}

#[derive(Default)]
struct State {
    /// A coordinator is starting or running.
    busy: bool,
    /// A kick came while busy, and since the job's cancel where it has one:
    /// the coordinator lists again, at once while its workers read, else
    /// before it ends.
    again: bool,
    /// The running pass's job, or the last one's.
    job: Option<Arc<Job>>,
}

impl std::fmt::Debug for Pass {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Pass")
            .field("live", &self.settings.is_some())
            .finish_non_exhaustive()
    }
}

impl Pass {
    /// A pass [`kick`] starts, as the server runs it.
    #[must_use]
    pub fn live() -> Self {
        Self::with(PassSettings::default())
    }

    pub(crate) fn with(settings: PassSettings) -> Self {
        Self {
            settings: Some(settings),
            ..Self::default()
        }
    }

    /// A page, a book or a chunk of a download was served to a reader now.
    pub(crate) fn reader_seen(&self) {
        self.mark_reader(Instant::now());
    }

    fn mark_reader(&self, at: Instant) {
        let millis = self.millis(at).saturating_add(1);
        self.reader.store(millis, Ordering::Relaxed);
    }

    /// How long before `now` a reader was last served, or `None` for never.
    fn since_reader(&self, now: Instant) -> Option<Duration> {
        let mark = self.reader.load(Ordering::Relaxed).checked_sub(1)?;
        Some(Duration::from_millis(self.millis(now).saturating_sub(mark)))
    }

    fn millis(&self, at: Instant) -> u64 {
        let since = at.saturating_duration_since(self.epoch).as_millis();
        u64::try_from(since).unwrap_or(u64::MAX)
    }

    /// The running pass's job, else the last one's.
    pub(crate) fn job(&self) -> Option<Arc<Job>> {
        locked(&self.state).job.clone()
    }

    /// Ask `job`, a pass's, to stop, and forget a kick it has not yet read: a
    /// cancel stops what was asked of the pass before it, so only a kick after
    /// it starts a fresh pass.
    pub(crate) fn cancel(&self, job: &Job) {
        let mut held = locked(&self.state);
        // A job is ended under this lock, so one not ended here is the running
        // pass's, and the kick forgotten is one it would have read.
        if job.ended().is_none() {
            held.again = false;
        }
        job.request_cancel();
    }

    /// Whether no pass runs once `within` has passed, or sooner.
    #[cfg(test)]
    pub(crate) fn settle(&self, within: Duration) -> bool {
        let deadline = Instant::now() + within;
        loop {
            if !locked(&self.state).busy {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

/// Start a pass where none runs. Where one does, wake it to list again at
/// once, so a file a scan has just found is read by it, ahead of what it has
/// still to read, rather than by the next. An inert [`Pass`] starts nothing.
pub(crate) fn kick(state: &Arc<ServeState>) {
    let pass = &state.fingerprints;
    if pass.settings.is_none() {
        return;
    }
    {
        let mut held = locked(&pass.state);
        if held.busy {
            held.again = true;
            pass.woken.notify_all();
            return;
        }
        held.busy = true;
        held.again = false;
    }
    let coordinating = Arc::clone(state);
    let spawned = std::thread::Builder::new()
        .name("fingerprint-pass".to_owned())
        .spawn(move || coordinate(&coordinating));
    if let Err(e) = spawned {
        locked(&pass.state).busy = false;
        say(&format!("could not start: {e}"));
    }
}

/// Start a pass as the server starts. The scheduler's startup scan passes
/// over a directory that is Off, so no scan's end would start one for it,
/// and a restart is no choice to stop.
pub(crate) fn at_startup(state: &Arc<ServeState>) {
    kick(state);
}

/// Count the reads of the last process's pass its end cut, under this
/// build's layout and stamp, and say each on stderr
/// ([`fingerprints::count_last_end`]; O638); after a clean stop (`stopped`,
/// as [`crate::scheduler::count_last_end`] answers), clear every count.
///
/// **`serve` calls it before the bind**, since a pass of its own would mark
/// files. Never fatal. `writeln!`, not `eprintln!`, which panics with no
/// stderr.
pub(crate) fn count_last_end(library: &taiyaku_library::Library, stopped: bool) {
    let counted = library.working().and_then(|conn| {
        fingerprints::count_last_end(
            &conn,
            stopped,
            fingerprint::VERSION,
            about::this_build().as_deref(),
        )
    });
    let lines = match counted {
        Ok(cut) => cut.into_iter().flat_map(|read| said(&read)).collect(),
        Err(why) => vec![format!(
            "taiyaku: could not count the fingerprint reads the server's end cut: {why}"
        )],
    };
    let mut stderr = std::io::stderr();
    for line in lines {
        let _ = writeln!(stderr, "{line}");
    }
}

/// What a start says of a read it counted: the count, and the row once it is
/// stored.
fn said(read: &fingerprints::CutRead) -> Vec<String> {
    let path = read.path.display();
    let limit = schedule::CUT_READS;
    let mut lines = vec![format!(
        "taiyaku: the server ended while the fingerprint pass read {path}: {} time(s) \
         counted; at {limit} it is stored unreadable for this build",
        read.deaths
    )];
    if read.stored {
        lines.push(format!(
            "taiyaku: stored {path} unreadable for this build: the server ended {limit} times \
             while the fingerprint pass read it"
        ));
    }
    lines
}

/// The coordinator: list what is due, read it, list again at each kick, and
/// end the job once a listing that no kick has outdated is done.
fn coordinate(state: &Arc<ServeState>) {
    let pass = &state.fingerprints;
    let mut ending = Ending {
        pass,
        job: None,
        armed: true,
    };
    let Some(settings) = &pass.settings else {
        return;
    };
    if let Err(why) = priority::lower() {
        say(&format!("reads at the server's own priority: {why}"));
    }
    let build = about::this_build();
    let large = LargePages::new(settings.large_page_bytes);
    #[cfg(test)]
    let large = large.counting(settings.lock_waiters.clone());
    // By the stamp each unit was listed with, so one that stayed due after a
    // read was attempted (it changed with no scan since, or its store refused
    // it) is tried once a pass however often it is listed, while one a scan
    // walked again is read. A unit found not due, or whose digest
    // `record_digest` declined to write, had no read attempted: it leaves
    // through `passed_over`, or a directory covered again mid-pass would wait
    // for the next pass. A store error at either step leaves it tried.
    let mut tried: HashSet<Key> = HashSet::new();
    let passed_over = Mutex::new(Vec::new());
    let counts = Mutex::new(Counts::default());
    loop {
        let units = untried(state, build.as_deref(), &mut tried, &passed_over);
        if !units.is_empty() {
            let job = Arc::clone(ending.job.get_or_insert_with(|| started(state)));
            settings.listed();
            if !job.cancelling() {
                let reading = Reading {
                    state,
                    settings,
                    job: &job,
                    large: &large,
                    build: build.as_deref(),
                    counts: &counts,
                    passed_over: &passed_over,
                    queue: Mutex::default(),
                };
                reading.all(units, &mut tried);
            }
        }
        drop_unclaimed_once_free(state, settings.poll, ending.job.as_deref());
        match ending.what_next(state) {
            Next::Idle => return,
            Next::Again => {}
            Next::Fresh => {
                tried.clear();
                *locked(&counts) = Counts::default();
            }
        }
    }
}

/// Drop the rows no claimed unit holds once the job lock is free, as a row
/// waits to be stored, and delete the read records a cancel or a refused
/// delete left ([`Pass::unmark_later`]). A cancel of `job` ends the wait with
/// nothing dropped or deleted: the next pass does what this one leaves.
fn drop_unclaimed_once_free(state: &ServeState, poll: Duration, job: Option<&Job>) {
    while state.library_job.is_held() {
        if job.is_some_and(Job::cancelling) {
            return;
        }
        std::thread::sleep(poll);
    }
    let later = std::mem::take(&mut *locked(&state.fingerprints.unmark_later));
    for digest in later {
        let unmarked = state
            .library
            .working()
            .and_then(|conn| fingerprints::unmark_reading(&conn, &digest));
        if let Err(why) = unmarked {
            say(&why);
        }
    }
    let dropped = state
        .library
        .working()
        .and_then(|conn| fingerprints::drop_unclaimed(&conn));
    if let Err(why) = dropped {
        say(&why);
    }
}

/// What a worker waits for before it starts a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Wait {
    /// A scan or another library job holds the library job lock.
    JobLock,
    /// A reader was served within the settings' quiet.
    Reader,
}

/// What `pass` waits for at `now`, the job lock first, or `None`. An inert
/// pass has no quiet, and waits for no reader.
pub(crate) fn waits(pass: &Pass, job_lock_held: bool, now: Instant) -> Option<Wait> {
    if job_lock_held {
        return Some(Wait::JobLock);
    }
    let quiet = pass.settings.as_ref()?.quiet;
    pass.since_reader(now)
        .filter(|since| *since < quiet)
        .map(|_| Wait::Reader)
}

/// Every unit due, or none where the store refuses the listing.
fn listed(state: &ServeState, build: Option<&str>) -> Vec<Unit> {
    let due = state
        .library
        .working()
        .and_then(|conn| fingerprints::due(&conn, fingerprint::VERSION, build));
    due.unwrap_or_else(|why| {
        say(&why);
        Vec::new()
    })
}

/// Every unit due that this pass has not tried, in the order listed. A unit
/// passed over since the last listing is untried again, and this listing alone
/// says whether it is due now.
fn untried(
    state: &ServeState,
    build: Option<&str>,
    tried: &mut HashSet<Key>,
    passed_over: &Mutex<Vec<Key>>,
) -> Vec<Unit> {
    for unit in locked(passed_over).drain(..) {
        tried.remove(&unit);
    }
    listed(state, build)
        .into_iter()
        .filter(|unit| !tried.contains(&key(unit)))
        .collect()
}

/// A unit as listed: its entry, and the size and mtime its walk recorded.
type Key = (i64, String, i64, i64);

fn key(unit: &Unit) -> Key {
    (unit.root_id, unit.rel_path.clone(), unit.size, unit.mtime)
}

/// The pass's job, made once something is due, so a pass with nothing to read
/// never shows: in the pass's state from now, for the feed, and naming the
/// libraries with matching on.
fn started(state: &ServeState) -> Arc<Job> {
    let job = Arc::new(Job::fingerprint(Instant::now()));
    // Best-effort, as a scan's own libraries are.
    if let Ok(conn) = state.library.working()
        && let Ok(coverage) = fingerprints::coverage(&conn)
    {
        *locked(&job.libraries) = coverage.libraries;
    }
    locked(&state.fingerprints.state).job = Some(Arc::clone(&job));
    job
}

/// Puts the pass back to idle however the coordinator leaves, a panic
/// included, and ends its job: a pass left busy would turn every later kick
/// into a wish for another look that no coordinator reads.
struct Ending<'a> {
    pass: &'a Pass,
    job: Option<Arc<Job>>,
    /// Cleared once the coordinator has gone idle itself, after which a kick
    /// may have started another pass whose state this must not touch.
    armed: bool,
}

/// What the coordinator does once a listing is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Next {
    /// Nothing: the job has ended and the pass is idle.
    Idle,
    /// List again for the same job: a kick came since the last listing.
    Again,
    /// List again for a job of its own: a kick came as a cancelled job wound
    /// down, and a cancel stops the pass it lands on, not the next one.
    Fresh,
}

impl Ending<'_> {
    /// What comes next, decided under the one lock, so a kick either finds the
    /// pass busy and is read here, or finds it idle and starts another. With
    /// no kick since the last listing the job ends and the pass goes idle,
    /// starting `state`'s match pass unless the job was cancelled; with one it
    /// lists again, after ending a cancelling job.
    fn what_next(&mut self, state: &Arc<ServeState>) -> Next {
        let mut held = locked(&self.pass.state);
        // Under the lock [`Pass::cancel`] takes, so a cancel lands wholly
        // before this decision, and the job ends cancelled, or finds it ended.
        let cancelling = self.job.as_ref().is_some_and(|job| job.cancelling());
        if held.again {
            held.again = false;
            if !cancelling {
                return Next::Again;
            }
            if let Some(job) = self.job.take() {
                job.end(JobEnded::Cancelled(Step::Fingerprinting));
            }
            return Next::Fresh;
        }
        if let Some(job) = self.job.take() {
            job.end(if cancelling {
                JobEnded::Cancelled(Step::Fingerprinting)
            } else {
                JobEnded::Finished
            });
        }
        // A cancel stops the chain with the pass it lands on. Started before
        // the pass reads idle, so whoever finds it idle finds the match pass
        // already started. The match pass never takes this pass's lock, so
        // taking its own inside it cannot deadlock.
        if !cancelling {
            crate::match_pass::kick(state);
        }
        held.busy = false;
        self.armed = false;
        Next::Idle
    }
}

impl Drop for Ending<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let mut held = locked(&self.pass.state);
        if let Some(job) = self.job.take()
            && job.ended().is_none()
        {
            job.end(if job.cancelling() {
                JobEnded::Cancelled(Step::Fingerprinting)
            } else {
                JobEnded::Finished
            });
        }
        held.again = false;
        held.busy = false;
    }
}

/// The reading of one listing and of every listing `relist_at_kicks` adds to
/// it: what every worker shares with the coordinator.
struct Reading<'a> {
    state: &'a ServeState,
    settings: &'a PassSettings,
    job: &'a Job,
    large: &'a LargePages,
    build: Option<&'a str>,
    /// The job's count, across every listing of its pass.
    counts: &'a Mutex<Counts>,
    /// The units found not due, or whose digest `record_digest` declined to
    /// write, since the last listing, across every listing of the pass.
    passed_over: &'a Mutex<Vec<Key>>,
    queue: Mutex<Queue>,
}

/// A job's count: the units workers have finished with, whatever came of each,
/// of those queued by every listing so far. A unit a worker drops at a cancel
/// is not finished with.
#[derive(Debug, Default)]
struct Counts {
    done: u64,
    of: u64,
}

/// The units listed and not yet taken, and who is left to take them.
#[derive(Debug, Default)]
struct Queue {
    /// The next first.
    units: VecDeque<Unit>,
    /// Workers started and not yet stopped.
    workers: usize,
    /// A listing queued a unit whose digest has a death counted: no worker
    /// beyond the one is started for the rest of the reading, and any others
    /// stop once their file is done (O638).
    one: bool,
}

impl Reading<'_> {
    /// Read `units` on the settings' workers, one queue between them, and at
    /// each kick meanwhile list again and queue what is new first; return once
    /// every worker has stopped.
    fn all(&self, units: Vec<Unit>, tried: &mut HashSet<Key>) {
        std::thread::scope(|scope| {
            self.queue_first(scope, units, tried);
            self.relist_at_kicks(scope, tried);
        });
    }

    /// Put `units` at the front of the queue in their order, count them, and
    /// start workers up to the settings' number. Under the queue's lock, so no
    /// worker takes a unit before it is counted, and none stops unseen between
    /// the push and the count of who is left to read it.
    fn queue_first<'scope>(
        &'scope self,
        scope: &'scope Scope<'scope, '_>,
        units: Vec<Unit>,
        tried: &mut HashSet<Key>,
    ) {
        if units.is_empty() {
            return;
        }
        tried.extend(units.iter().map(key));
        let one = self.holds_a_death(&units);
        let mut queue = locked(&self.queue);
        queue.one |= one;
        {
            let mut counts = locked(self.counts);
            counts.of += units.len() as u64;
            self.job
                .set_count(Step::Fingerprinting, counts.done, counts.of);
        }
        for unit in units.into_iter().rev() {
            queue.units.push_front(unit);
        }
        let workers = if queue.one {
            1
        } else {
            self.settings.workers.max(1)
        };
        while queue.workers < workers {
            let spawned = std::thread::Builder::new()
                .name(format!("fingerprint-{}", queue.workers))
                .spawn_scoped(scope, || self.work());
            if let Err(e) = spawned {
                say(&format!("could not start a worker: {e}"));
                break;
            }
            queue.workers += 1;
        }
    }

    /// Until every worker has stopped: at each kick, list again and queue what
    /// is new first, so a volume a scan adds mid-pass is read next rather than
    /// after the backlog. A cancelling job lists nothing, and its kick is left
    /// for [`Ending::what_next`]. Nothing else lists here, and at most twice
    /// for a kick, so however a listing and a worker disagree about a unit it
    /// is not queued again without limit, and the pass ends.
    fn relist_at_kicks<'scope>(
        &'scope self,
        scope: &'scope Scope<'scope, '_>,
        tried: &mut HashSet<Key>,
    ) {
        let pass = &self.state.fingerprints;
        let mut held = locked(&pass.state);
        let mut answered_a_kick = false;
        loop {
            if held.again && !self.job.cancelling() {
                held.again = false;
                answered_a_kick = true;
                drop(held);
                self.relist(scope, tried);
                held = locked(&pass.state);
            } else if locked(&self.queue).workers > 0 {
                held = pass
                    .woken
                    .wait(held)
                    .unwrap_or_else(PoisonError::into_inner);
            } else if answered_a_kick
                && !self.job.cancelling()
                && !locked(self.passed_over).is_empty()
            {
                // A worker can pass a unit over just after a kick's listing
                // has run, and no later kick need come to list it.
                answered_a_kick = false;
                drop(held);
                self.relist(scope, tried);
                held = locked(&pass.state);
            } else {
                return;
            }
        }
    }

    /// Whether any of `units` has a digest whose read a death has ended
    /// ([`fingerprints::read_records`]), so the reading runs on one worker
    /// and the next death names that file alone (O638). A refused read says
    /// so and answers yes, the side that costs only time.
    fn holds_a_death(&self, units: &[Unit]) -> bool {
        let records = self
            .state
            .library
            .working()
            .and_then(|conn| fingerprints::read_records(&conn));
        match records {
            Ok(records) => records.iter().any(|record| {
                record.deaths > 0
                    && units
                        .iter()
                        .any(|unit| unit.sha256.as_ref() == Some(&record.sha256))
            }),
            Err(why) => {
                say(&why);
                true
            }
        }
    }

    /// List again and queue first what this pass has not tried.
    fn relist<'scope>(&'scope self, scope: &'scope Scope<'scope, '_>, tried: &mut HashSet<Key>) {
        let units = untried(self.state, self.build, tried, self.passed_over);
        self.settings.relisting();
        self.queue_first(scope, units, tried);
    }

    /// One worker: take units from the front until the queue is empty or the
    /// job cancels.
    fn work(&self) {
        // Its own, as each thread's priority is: inherited from the
        // coordinator here, but not from whatever thread spawns it next.
        let _ = priority::lower();
        let mut stopping = Stopping {
            reading: self,
            counted_out: false,
        };
        let pass = &self.state.fingerprints;
        loop {
            let unit = {
                let mut queue = locked(&self.queue);
                // A relisting queued a file with a death counted while others
                // read: the extra workers stop between files, so it is read
                // with one left (O638).
                if queue.one && queue.workers > 1 {
                    queue.workers -= 1;
                    stopping.counted_out = true;
                    return;
                }
                let Some(unit) = queue.units.pop_front() else {
                    // Under the lock that queues, so a unit queued after this
                    // look finds the worker gone and starts another.
                    queue.workers -= 1;
                    stopping.counted_out = true;
                    return;
                };
                unit
            };
            // Between files, so that neither a library job nor a reader shares
            // the disk with the pass; taken first, so a worker with nothing
            // left waits for nothing. A cancel meanwhile leaves the unit due.
            if !self
                .waited(|| waits(pass, self.state.library_job.is_held(), Instant::now()).is_some())
            {
                return;
            }
            self.one(&unit);
            // Counted under the lock, so no count lands after a later one.
            let mut counts = locked(self.counts);
            counts.done += 1;
            self.job
                .set_count(Step::Fingerprinting, counts.done, counts.of);
        }
    }

    /// Read `unit` and store what came of it. Nothing is stored, and it stays
    /// due, where it is no longer due, its digest cannot be taken or written,
    /// it changed while it was read, or a cancel stopped the read. A read that
    /// has ended is stored once the job lock is free, cancel or not: a cancel
    /// stops new work, and the next pass would only read the file again.
    fn one(&self, unit: &Unit) {
        let library = &self.state.library;
        let due = library.working().and_then(|conn| {
            // Read as each file's own check reads it, so a library switched off
            // mid-pass leaves the job's list as its files leave the pass.
            *locked(&self.job.libraries) = fingerprints::coverage(&conn)?.libraries;
            // A derive that held the job lock while this worker waited may have
            // taken the digest of a unit listed with none: hashing it again
            // would only have the digest refused (O396).
            let unit = match &unit.sha256 {
                Some(_) => unit.clone(),
                None => Unit {
                    sha256: fingerprints::recorded_digest(&conn, unit)?,
                    ..unit.clone()
                },
            };
            let due = fingerprints::still_due(&conn, &unit, fingerprint::VERSION, self.build)?;
            Ok((unit, due))
        });
        let unit = match due {
            Ok((unit, true)) => unit,
            Ok((unit, false)) => {
                self.pass_over(&unit);
                return;
            }
            Err(why) => {
                say(&why);
                return;
            }
        };
        let digest = match &unit.sha256 {
            Some(digest) => digest.clone(),
            None => match self.digest_of(&unit) {
                Some(digest) => digest,
                None => return,
            },
        };
        // Marked once the job lock is free, as a row is stored, and before any
        // page is read; unmarked however `one` returns from here (O638).
        if !self.waited(|| self.state.library_job.is_held()) {
            return;
        }
        let mut marked = Marked {
            reading: self,
            digest: digest.clone(),
            ended: false,
        };
        if let Err(why) = library
            .working()
            .and_then(|conn| fingerprints::mark_reading(&conn, &digest, &unit.path))
        {
            say(&why);
        }
        let mut between = |phase, index| {
            if phase == Phase::Walk {
                self.settings.walked_page(&unit.path, index);
            }
            !self.job.cancelling()
        };
        // A decoder bug, or a page crafted to find one, ends this file, never
        // the pass: it is stored unreadable for this build. A native crash or
        // a kill ends the process, and the mark above is what the next start
        // counts (O638).
        let read = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            read::read_unit(&unit, &digest, self.build, self.large, &mut between)
        }));
        let row = match read {
            Ok(Read::Stored(row)) => {
                // A folder's walk hashed it to the digest it holds, so a digest
                // an earlier walk read instead was that walk's misread (O898).
                if unit.folder {
                    locked(&self.state.fingerprints.candidates)
                        .remove(&(unit.root_id, unit.rel_path.clone()));
                }
                row
            }
            Ok(Read::Gone | Read::Stopped) => return,
            Ok(Read::NotItsDigest(NotIts::Hashed {
                digest: walked,
                newest,
            })) => {
                self.retake(&unit, &digest, &walked, newest);
                return;
            }
            // Every pass reads such a folder and stores nothing, until its own
            // mtime moves or what ended its read is mended (O347); said, or the
            // cost never shows.
            Ok(Read::NotItsDigest(NotIts::Ended(why))) => {
                say(&format!(
                    "{}: it could not be read whole, so nothing is stored, and each pass \
                     reads it again: {why}",
                    unit.path.display()
                ));
                return;
            }
            Ok(Read::NotItsDigest(NotIts::Changed)) => {
                say(&format!(
                    "{}: its pages do not hash to the digest its scan took, so nothing is \
                     stored, and the next pass reads it again",
                    unit.path.display()
                ));
                return;
            }
            // A file that moved as it was read may have panicked on bytes its
            // digest does not name: it stays due, as a changed file does.
            Err(_) if fingerprints::stamp_of(&unit.path) != Some((unit.size, unit.mtime)) => {
                return;
            }
            Err(payload) => Row {
                sha256: digest,
                version: fingerprint::VERSION,
                outcome: Outcome::Unreadable,
                reason: Some(format!(
                    "reading it panicked: {}",
                    panic_message(payload.as_ref())
                )),
                build: self.build.map(str::to_owned),
                pages: 0,
                prints: Vec::new(),
            },
        };
        self.settings.read_ended(&unit.path);
        self.until_the_lock_is_free();
        // Before the row, so an end between the two counts no death of a
        // file whose read ended.
        marked.end();
        if let Err(why) = library
            .working()
            .and_then(|conn| fingerprints::store(&conn, &row))
        {
            say(&why);
        }
    }

    /// Wait while `busy` holds, looking again every poll: true once it does
    /// not, false where the job cancels first.
    fn waited(&self, busy: impl Fn() -> bool) -> bool {
        loop {
            if self.job.cancelling() {
                return false;
            }
            if !busy() {
                return true;
            }
            std::thread::sleep(self.settings.poll);
        }
    }

    /// Wait, looking again every poll, until the job lock is free, a cancel or
    /// not. A rule save's derive writes the whole store under the lock, and a
    /// write beside it would wait on the store's own lock or fail.
    fn until_the_lock_is_free(&self) {
        while self.state.library_job.is_held() {
            std::thread::sleep(self.settings.poll);
        }
    }

    /// `unit`'s digest, taken as the derive takes one and written onto its
    /// entry; `None` where it changed before or while it was hashed, it could
    /// not be hashed, the store refused the digest, or it is no longer due: its
    /// directory is not covered now, or the digest has a row this build keeps,
    /// as a copy read earlier in the pass has.
    fn digest_of(&self, unit: &Unit) -> Option<String> {
        let stamp = Some((unit.size, unit.mtime));
        if fingerprints::stamp_of(&unit.path) != stamp {
            return None;
        }
        // A file as large as a large page is read and hashed alone. Its hash
        // holds one buffer of it, so that bounds no memory. A directory is hashed
        // one page at a time, each held whole, and its recorded size is its
        // directory's, which bounds none of its pages: so each of its pages as
        // large as a large page hashes alone, as a large page decodes alone,
        // by the size its opened file gives before any of its bytes are read,
        // and holds the lock until they are hashed and dropped. Its other
        // pages hash beside whatever holds it.
        let hash = || {
            self.settings.hashing(&unit.path);
            let digest = if unit.folder {
                taiyaku_read::member_digest_guarded(unit.member(), &mut |page, size, read| {
                    self.large.run(page_size(size), || {
                        self.settings.reading_page(page);
                        let read = read();
                        self.settings.read_page(page);
                        read
                    })
                })
            } else {
                taiyaku_read::member_digest(unit.member())
            };
            if digest.is_ok() {
                self.settings.hashed(&unit.path);
            }
            digest
        };
        let digest = if unit.folder {
            hash()
        } else {
            self.large
                .run(usize::try_from(unit.size).unwrap_or(usize::MAX), hash)
        }
        .map_err(|why| say(&why))
        .ok()?;
        // Bytes that moved while they were hashed give a digest of neither
        // content, which no entry may be given.
        if fingerprints::stamp_of(&unit.path) != stamp {
            return None;
        }
        self.until_the_lock_is_free();
        let hashed = Unit {
            sha256: Some(digest.clone()),
            ..unit.clone()
        };
        let due = {
            let conn = self.state.library.working().map_err(|why| say(&why)).ok()?;
            fingerprints::record_digest(&conn, unit, &digest)
                .map_err(|why| say(&why))
                .ok()?
                && fingerprints::still_due(&conn, &hashed, fingerprint::VERSION, self.build)
                    .map_err(|why| say(&why))
                    .ok()?
        };
        if !due {
            self.pass_over(unit);
        }
        due.then_some(digest)
    }

    /// A folder whose walk hashed every page to `walked`, not to `held`, its
    /// entry's digest (O898). One walk cannot tell a bad read from a wrong held
    /// digest, so `walked` replaces `held` only once a later pass's walk of the
    /// folder as it was agrees ([`Pass::candidates`]); a walk to a third digest
    /// takes its place, and one to `held` forgets it. A misread the page cache
    /// serves two passes alike still swaps, and a third read of it stores a row
    /// keeping it until the folder's mtime or `fingerprint::VERSION` moves, or
    /// the build, where an undecodable page left the row partial or unreadable.
    fn retake(&self, unit: &Unit, held: &str, walked: &str, newest: Option<i64>) {
        let path = unit.path.display();
        // Its digest was taken after a walk recorded the folder's mtime, so a
        // page rewritten since is usually newer. The mtimes are whole seconds:
        // a page rewritten with its time kept, as a copy that keeps times
        // leaves it, or in the same second as the folder's last change, reads
        // as unchanged.
        let why = if newest > Some(unit.mtime) {
            "pages rewritten since the scan"
        } else {
            "the scan's hash did not match unchanged pages"
        };
        let entry = (unit.root_id, unit.rel_path.clone());
        let seen = Candidate {
            against: (held.to_owned(), unit.size, unit.mtime),
            walked: walked.to_owned(),
        };
        let candidates = &self.state.fingerprints.candidates;
        let earlier = locked(candidates).insert(entry.clone(), seen.clone());
        match earlier {
            Some(earlier) if earlier == seen => {}
            Some(earlier) if earlier.against == seen.against => {
                say(&format!(
                    "{path}: its pages hash to neither the digest its scan took nor the one an \
                     earlier pass's read of them did, so nothing is stored or changed, and it \
                     will retake on a later pass if it reads the same: {why}"
                ));
                return;
            }
            _ => {
                say(&format!(
                    "{path}: its pages do not hash to the digest its scan took, so nothing is \
                     stored or changed, and it will retake on a later pass if it reads the \
                     same: {why}"
                ));
                return;
            }
        }
        // A cancel ends the wait for a library job, which may run long; the
        // candidate stays, so the next pass's walk to the same digest takes it.
        if !self.waited(|| self.state.library_job.is_held()) {
            return;
        }
        let taken = self
            .state
            .library
            .working()
            .and_then(|conn| fingerprints::retake_digest(&conn, unit, held, walked));
        locked(candidates).remove(&entry);
        match taken {
            Ok(true) => say(&format!(
                "{path}: its pages do not hash to the digest its scan took, and two passes' \
                 reads of them agree, so it takes theirs: {why}"
            )),
            Ok(false) => say(&format!(
                "{path}: its pages do not hash to the digest its scan took, and two passes' \
                 reads of them agree, but its entry has moved or its directory is paused \
                 since, so nothing is changed: {why}"
            )),
            Err(why) => say(&why),
        }
    }

    /// Leave `unit` for the next listing to judge: it was found not due, or
    /// `record_digest` declined to write its digest, so no read of it was
    /// attempted. A directory covered again by then has it read, and a unit a
    /// copy's row has settled is simply not listed.
    fn pass_over(&self, unit: &Unit) {
        self.settings.passing_over(&unit.path);
        locked(self.passed_over).push(key(unit));
    }
}

/// A digest marked as read ([`fingerprints::mark_reading`]), unmarked once
/// the read ends: by [`Marked::end`] before its row is stored, else as `one`
/// returns, once the job lock is free (O638). A cancel ends that wait, and
/// with the lock still held leaves the record to the coordinator
/// ([`Pass::unmark_later`]), since a write beside a library job waits on the
/// store or fails: a death before then counts it once. A delete the store
/// refuses is left to the coordinator too (O899).
struct Marked<'r, 'a> {
    reading: &'r Reading<'a>,
    digest: String,
    ended: bool,
}

impl Marked<'_, '_> {
    /// Unmark the read, once. A delete the store refuses is left to the
    /// coordinator, as a cancel's is, since a record that stays is counted as
    /// a death by a start after a crash or kill (O899).
    fn end(&mut self) {
        if std::mem::replace(&mut self.ended, true) {
            return;
        }
        if let Err(why) = self
            .reading
            .state
            .library
            .working()
            .and_then(|conn| fingerprints::unmark_reading(&conn, &self.digest))
        {
            say(&why);
            locked(&self.reading.state.fingerprints.unmark_later)
                .push(std::mem::take(&mut self.digest));
        }
    }
}

impl Drop for Marked<'_, '_> {
    fn drop(&mut self) {
        if self.ended {
            return;
        }
        let reading = self.reading;
        if reading.waited(|| reading.state.library_job.is_held())
            || !reading.state.library_job.is_held()
        {
            self.end();
        } else {
            self.ended = true;
            locked(&reading.state.fingerprints.unmark_later).push(std::mem::take(&mut self.digest));
        }
    }
}

/// A worker's leaving, however it leaves, a panic included: counted out of the
/// queue unless it already was, and the coordinator woken to see it go.
struct Stopping<'r, 'a> {
    reading: &'r Reading<'a>,
    /// Counted out already, by the worker that found the queue empty.
    counted_out: bool,
}

impl Drop for Stopping<'_, '_> {
    fn drop(&mut self) {
        if !self.counted_out {
            locked(&self.reading.queue).workers -= 1;
        }
        let pass = &self.reading.state.fingerprints;
        {
            let _held = locked(&pass.state);
            pass.woken.notify_all();
        }
        self.reading.settings.stopped();
    }
}

/// The size by which a folder's page is held to the large-page lock: its own,
/// or, where its file could not say, one that takes the lock.
fn page_size(size: Option<u64>) -> usize {
    size.and_then(|size| usize::try_from(size).ok())
        .unwrap_or(usize::MAX)
}

/// `what` on stderr, as the pass's. Not `eprintln!`, which panics when
/// nothing reads stderr.
fn say(what: &str) {
    let _ = writeln!(std::io::stderr(), "taiyaku: the fingerprint pass: {what}");
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
mod tests;
