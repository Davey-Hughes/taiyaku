//! The match pass: in the background, the server looks up each file taking
//! part in content matching that it has not looked up yet, scores it against
//! the files the lookup leads to, and stores each pair from the floor up for
//! derive to read. Design:
//! `docs/superpowers/specs/2026-11-19-content-matching-volume-joins-design.md`,
//! §2.
//!
//! One pass at a time across the store, on threads of its own, as the
//! fingerprint pass runs: a coordinator lists the files due, and a few workers
//! look them up. A file's pairs and its looked-up mark are stored in one
//! transaction as its lookup ends, so a pass stopped partway, by a cancel or a
//! restart, resumes at the next file. A copy's mark waits for its set's
//! closing once the listing's lookups end ([`Looking::close`]), so a pass
//! stopped before then looks the copy up again and closes its set.
//!
//! The fingerprint pass starts it as it goes idle uncancelled. Where a listing
//! stored a pair at the bar, the pass derives once its lookups end, as a scan
//! derives: a pair joins only at a derive (spec §2, "After").
//!
//! Loose chapters are listed beside the volumes and looked up after them
//! ([`chapters`]); their pairs are stored apart. Where a listing stored a
//! pair that places its chapter in a volume ([`chapter_matches::anchors`]) or
//! links two chapters as copies ([`chapter_matches::links_copies`]), the pass
//! derives once every chapter is looked up, after the volumes' own derive
//! where one ran, so what those pairs do waits on no scan. A pair scored again
//! under its bar is read off at the next derive.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::io::Write as _;
use std::panic::AssertUnwindSafe;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, TryLockError, mpsc};
use std::time::{Duration, Instant};

use taiyaku_core::Slot;
use taiyaku_library::matches::{self, BAR, FLOOR, NewPair, Participant, Under};
use taiyaku_library::progress::Step;
use taiyaku_library::{chapter_matches, derive, fingerprints, lease};

use crate::ServeState;
use crate::fingerprint::{self, PagePrint};
use crate::fingerprint_pass::priority;
use crate::scan_jobs::{Job, JobEnded, panic_message};
use crate::volume_match::{self, Entry, SCORER_VERSION, Slots};

/// How a pass runs.
pub(crate) struct PassSettings {
    /// Worker threads looking files up side by side.
    pub(crate) workers: usize,
    /// How often a worker, or the derive, waiting for the job lock looks
    /// again.
    pub(crate) poll: Duration,
    /// Asked with each digest once its lookup has been stored, or refused.
    #[cfg(test)]
    pub(crate) after_lookup: Option<DigestHook>,
    /// Asked with each pair as it is scored, the smaller digest first.
    #[cfg(test)]
    pub(crate) after_scoring: Option<PairHook>,
    /// Asked inside each derive the pass runs, once the library's derive has
    /// returned and while the job lock and the lease are still held.
    #[cfg(test)]
    pub(crate) while_deriving: Option<Hook>,
    /// Asked once each derive the pass runs has ended, and the feed's `ended`
    /// has moved.
    #[cfg(test)]
    pub(crate) after_derive: Option<Hook>,
    /// Asked with the line the pass says once each derive it runs has ended.
    #[cfg(test)]
    pub(crate) after_line: Option<LineHook>,
    /// Asked as each listing begins, before it reads the store.
    #[cfg(test)]
    pub(crate) before_listing: Option<Hook>,
}

/// What [`PassSettings::while_deriving`], [`PassSettings::after_derive`] and
/// [`PassSettings::before_listing`] call.
#[cfg(test)]
pub(crate) type Hook = Arc<dyn Fn() + Send + Sync>;

/// What [`PassSettings::after_lookup`] calls.
#[cfg(test)]
pub(crate) type DigestHook = Arc<dyn Fn(&str) + Send + Sync>;

/// What [`PassSettings::after_scoring`] calls.
#[cfg(test)]
pub(crate) type PairHook = Arc<dyn Fn(&str, &str) + Send + Sync>;

/// What [`PassSettings::after_line`] calls.
#[cfg(test)]
pub(crate) type LineHook = Arc<dyn Fn(&str) + Send + Sync>;

impl Default for PassSettings {
    fn default() -> Self {
        Self {
            // The fingerprint pass's number, so neither pass takes more of the
            // machine from its readers than the other.
            workers: 4,
            poll: Duration::from_secs(1),
            #[cfg(test)]
            after_lookup: None,
            #[cfg(test)]
            after_scoring: None,
            #[cfg(test)]
            while_deriving: None,
            #[cfg(test)]
            after_derive: None,
            #[cfg(test)]
            after_line: None,
            #[cfg(test)]
            before_listing: None,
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
    fn looked_up(&self, digest: &str) {
        if let Some(hook) = &self.after_lookup {
            hook(digest);
        }
    }

    #[cfg(not(test))]
    fn looked_up(&self, _: &str) {}

    #[cfg(test)]
    fn scoring(&self, pair: &(String, String)) {
        if let Some(hook) = &self.after_scoring {
            hook(&pair.0, &pair.1);
        }
    }

    #[cfg(not(test))]
    fn scoring(&self, _: &(String, String)) {}

    #[cfg(test)]
    fn deriving(&self) {
        if let Some(hook) = &self.while_deriving {
            hook();
        }
    }

    #[cfg(not(test))]
    fn deriving(&self) {}

    #[cfg(test)]
    fn derived(&self) {
        if let Some(hook) = &self.after_derive {
            hook();
        }
    }

    #[cfg(not(test))]
    fn derived(&self) {}

    #[cfg(test)]
    fn listing(&self) {
        if let Some(hook) = &self.before_listing {
            hook();
        }
    }

    #[cfg(not(test))]
    fn listing(&self) {}

    /// Says `line`, the pass's line once a derive has ended. One body in both
    /// builds, so the call a test reads through `after_line` is the call that
    /// writes the line.
    fn say_derived(&self, line: &str) {
        #[cfg(test)]
        if let Some(hook) = &self.after_line {
            hook(line);
        }
        say(line);
    }
}

/// The match pass in [`ServeState`]: whether one runs, and its job.
#[derive(Default)]
pub struct Pass {
    /// `None` for a pass that never starts.
    settings: Option<PassSettings>,
    state: Mutex<State>,
    /// Where the pass's derives run: `None` for a pass that never starts, or
    /// one whose thread could not be started.
    deriver: Option<Deriver>,
}

/// A derive, as [`Deriver`] is handed it.
type Work = Box<dyn FnOnce() + Send>;

/// The thread that runs the pass's derives, never lowered. A derive holds the
/// job lock and the derive lease throughout: a pressed scan and a CLI derive
/// wait for them, and a rule save, a stamp, a move or a removal is refused.
/// Run on the coordinator, lowered to the idle class, each would wait on an
/// idle-class thread. A thread starts at its spawner's priority and cannot
/// raise its own, and the pass is kicked from the fingerprint pass's lowered
/// coordinator, so the one thread never lowered is this, spawned where the
/// pass is built, with the server.
struct Deriver {
    to: mpsc::Sender<Work>,
}

impl Deriver {
    /// The thread, at the calling thread's priority, or `None`, said.
    fn spawn() -> Option<Self> {
        let (to, from) = mpsc::channel::<Work>();
        let spawned = std::thread::Builder::new()
            .name("match-derive".to_owned())
            .spawn(move || {
                // Until the pass, and with it `to`, is dropped. A panic past
                // `derive_after`'s own catch, which can come only once the
                // derive has ended, leaves the thread to run the next.
                for work in from {
                    if let Err(payload) = std::panic::catch_unwind(AssertUnwindSafe(work)) {
                        say(&format!(
                            "the derive's thread panicked after the derive: {}",
                            panic_message(payload.as_ref())
                        ));
                    }
                }
            });
        match spawned {
            Ok(_) => Some(Self { to }),
            Err(e) => {
                say(&format!("could not start the derive's thread: {e}"));
                None
            }
        }
    }
}

#[derive(Default)]
struct State {
    /// A coordinator is starting or running.
    busy: bool,
    /// A kick came while busy, and since the job's cancel where it has one:
    /// the coordinator lists again before it ends.
    again: bool,
    /// The running pass's job, or the last one's.
    job: Option<Arc<Job>>,
    /// The last listing found a derive owed since the upgrade to copies
    /// ([`matches::awaiting_a_derive`]), so the derive that pays it starts
    /// a pass ([`after_a_route_derive`]).
    owed: bool,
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
            deriver: Deriver::spawn(),
            ..Self::default()
        }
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

/// Start a pass where none runs; where one does, have it list again before it
/// ends, so a file fingerprinted meanwhile is looked up by it rather than by
/// the next. An inert [`Pass`] starts nothing.
pub(crate) fn kick(state: &Arc<ServeState>) {
    let pass = &state.matches;
    if pass.settings.is_none() {
        return;
    }
    {
        let mut held = locked(&pass.state);
        if held.busy {
            held.again = true;
            return;
        }
        held.busy = true;
        held.again = false;
    }
    let coordinating = Arc::clone(state);
    let spawned = std::thread::Builder::new()
        .name("match-pass".to_owned())
        .spawn(move || coordinate(&coordinating));
    if let Err(e) = spawned {
        locked(&pass.state).busy = false;
        say(&format!("could not start: {e}"));
    }
}

/// Start a pass once a route's derive has paid the derive owed since the
/// upgrade to copies, where the last listing found it owed: no pass lists
/// again otherwise until a scan's end or the fingerprint pass going idle, so
/// matching would wait on a press the payment does not need. Where the derive
/// paid nothing, this starts none.
pub(crate) fn after_a_route_derive(state: &Arc<ServeState>) {
    if !locked(&state.matches.state).owed {
        return;
    }
    let owed = (state.library.working()).and_then(|conn| matches::awaiting_a_derive(&conn));
    match owed {
        Ok(false) => kick(state),
        Ok(true) => {}
        Err(why) => say(&why),
    }
}

/// The coordinator: list what is due, look the volumes up, derive where a
/// pair reached the bar, look the chapters up, derive where a chapter pair
/// places its chapter or links two as copies, list again at a kick or after
/// its own derive, and end the job once a listing that neither has outdated is
/// done.
fn coordinate(state: &Arc<ServeState>) {
    let pass = &state.matches;
    let mut ending = Ending {
        pass,
        job: None,
        armed: true,
    };
    let Some(settings) = &pass.settings else {
        return;
    };
    if let Err(why) = priority::lower() {
        say(&format!("looks up at the server's own priority: {why}"));
    }
    let counts = Mutex::new(Counts::default());
    loop {
        settings.listing();
        let mut derived = false;
        if let Some(listing) = listed(state, settings.poll, ending.job.as_deref()) {
            let job = Arc::clone(ending.job.get_or_insert_with(|| started(state)));
            if !job.cancelling() {
                let looking = Looking {
                    state,
                    settings,
                    job: &job,
                    listing: &listing,
                    counts: &counts,
                    next: AtomicUsize::new(0),
                    next_chapter: AtomicUsize::new(0),
                    at_bar: AtomicUsize::new(0),
                    anchoring: AtomicUsize::new(0),
                    linking: AtomicUsize::new(0),
                    kept: Mutex::default(),
                    unmarked: Mutex::default(),
                };
                looking.all();
                looking.close();
                // Before the chapters, so a volume pair at the bar joins
                // without waiting on every chapter's lookup. A change the
                // derive makes to a chapter's volume files reaches the next
                // listing's due rule, as a volume arriving does.
                let at_bar = looking.at_bar.load(Ordering::SeqCst);
                if at_bar > 0 {
                    derived = derive_aside(state, &job, Stored::AtTheBar(at_bar));
                }
                looking.chapters();
                // Once every chapter is looked up, so one derive reads every
                // pair they stored. Or'd into `derived`, never assigned over
                // it: the volume derive's join can make files due, which only
                // listing again looks up.
                let anchoring = looking.anchoring.load(Ordering::SeqCst);
                let linking = looking.linking.load(Ordering::SeqCst);
                if anchoring + linking > 0 {
                    derived |= derive_aside(state, &job, Stored::Placing { anchoring, linking });
                }
            }
        }
        match ending.what_next(derived) {
            Next::Idle => return,
            Next::Again => {}
            Next::Fresh => *locked(&counts) = Counts::default(),
        }
    }
}

/// What a listing found: every file taking part as the lookup reads it, and
/// which of them are due.
struct Listing {
    /// By digest, as [`volume_match::leaders`] needs them.
    entries: Vec<Entry>,
    /// Each entry's slot table, in the same order.
    tables: Vec<Vec<Slot>>,
    /// Each entry's archive entries, its page count ([`entries_in`]), in the
    /// same order.
    pages: Vec<u32>,
    /// Each entry's other copies, the entries of its work whose editions go
    /// by its set's key (`edition.copy_of`), in the same order.
    copies: Vec<Vec<usize>>,
    /// Each entry's partners in the pairs stored as it was listed, of any
    /// versions, in the same order: read once, so which files a lookup is
    /// offered turns on no other lookup of the same listing, whichever worker
    /// ends first. A pair of another print still links its files, so a file
    /// is offered what it and its set were paired with, and scores it again.
    partners: Vec<Vec<usize>>,
    /// The entries no lookup has marked under the pass's versions and the set
    /// and shape they list under now, in order.
    due: Vec<usize>,
    /// Each pair stored under the pass's versions, the smaller digest first,
    /// and each this pass has scored since, so that no pair is scored twice
    /// and a pair of other versions is scored again.
    scored: Mutex<HashSet<(String, String)>>,
    /// The loose chapters taking part, looked up once the entries due are.
    chapters: chapters::Chapters,
}

/// Every file taking part, volume or loose chapter, where any is due a lookup;
/// `None` where none is, the store awaits its first derive since the upgrade
/// to copies ([`matches::awaiting_a_derive`]), the store refuses a read of
/// the volumes, or the marks of the files taking no part could not be
/// forgotten ([`forgotten`]). Each file's prints are read into slots and let
/// go, so a pass holds slots, not blobs.
fn listed(state: &ServeState, poll: Duration, job: Option<&Job>) -> Option<Listing> {
    let read = state.library.working().and_then(|conn| {
        // One snapshot, so a chapter's volumes seen are of the volumes listed
        // beside it, and no digest is listed as both.
        let _snapshot = taiyaku_library::one_snapshot(&conn)
            .map_err(|e| format!("listing the files matched by content: {e}"))?;
        let owed = matches::awaiting_a_derive(&conn)?;
        locked(&state.matches.state).owed = owed;
        if owed {
            return Ok(None);
        }
        Ok(Some((
            matches::participants(&conn, fingerprint::VERSION)?,
            matches::looked_up(&conn, fingerprint::VERSION, SCORER_VERSION)?,
            matches::current(&conn, fingerprint::VERSION, SCORER_VERSION)?,
            matches::scored(&conn)?,
            // No volume's lookup reads a chapter, so a chapter read the store
            // refuses is said and lists no chapter, and the volumes are still
            // looked up. Nor is any chapter's mark forgotten.
            chapters::read(&conn).unwrap_or_else(|why| {
                say(&why);
                chapters::Read::default()
            }),
        )))
    });
    let (taking_part, mut looked_up, current, stored, chapters) =
        read.map_err(|why| say(&why)).ok().flatten()?;
    let mut listing = Listing {
        entries: Vec::with_capacity(taking_part.len()),
        tables: Vec::with_capacity(taking_part.len()),
        pages: Vec::with_capacity(taking_part.len()),
        copies: Vec::new(),
        partners: Vec::new(),
        due: Vec::new(),
        scored: Mutex::new(current),
        chapters: chapters::Chapters::default(),
    };
    let mut sets = Vec::with_capacity(taking_part.len());
    for participant in taking_part {
        let set = (participant.work_id, participant.set_key.clone());
        let Some((entry, table, pages)) = entry_of(participant) else {
            continue;
        };
        listing.tables.push(table);
        sets.push(set);
        listing.pages.push(pages);
        listing.entries.push(entry);
    }
    listing.chapters = chapters::listed(chapters, &listing.entries);
    listing.copies = copies_of(&sets);
    listing.partners = partners_of(&listing.entries, &stored);
    for at in 0..listing.entries.len() {
        // Taken out, so what is left names the files this listing lacks. A
        // mark from another set or shape is none: its lookup was offered
        // other copies' partners and other files than this listing would.
        let read = looked_up.remove(&listing.entries[at].key).flatten();
        if read.is_none_or(|read| read != listing.under(at)) {
            listing.due.push(at);
        }
    }
    let absent: Vec<String> = looked_up.into_keys().collect();
    let chapters_absent = std::mem::take(&mut listing.chapters.absent);
    if !((absent.is_empty() && chapters_absent.is_empty())
        || forgotten(state, poll, job, &absent, &chapters_absent))
    {
        return None;
    }
    (!listing.due.is_empty() || !listing.chapters.due.is_empty()).then_some(listing)
}

impl Listing {
    /// What a lookup of `entries[at]` reads beside its prints, as its mark
    /// records it.
    fn under(&self, at: usize) -> Under {
        let entry = &self.entries[at];
        Under {
            copies: (self.copies[at].iter())
                .map(|&copy| self.entries[copy].key.clone())
                .collect(),
            range: entry.volume.zip(entry.volume_end),
        }
    }
}

/// For each entry, the other entries of its set, `sets` naming each entry's
/// work and set key.
fn copies_of(sets: &[(i64, String)]) -> Vec<Vec<usize>> {
    let mut by_set: HashMap<&(i64, String), Vec<usize>> = HashMap::new();
    for (at, set) in sets.iter().enumerate() {
        by_set.entry(set).or_default().push(at);
    }
    (sets.iter().enumerate())
        .map(|(at, set)| {
            (by_set[set].iter().copied())
                .filter(|&other| other != at)
                .collect()
        })
        .collect()
}

/// For each of `entries`, the entries a pair in `stored` names beside it,
/// in order.
fn partners_of(entries: &[Entry], stored: &HashSet<(String, String)>) -> Vec<Vec<usize>> {
    let at: HashMap<&str, usize> = (entries.iter().enumerate())
        .map(|(at, entry)| (entry.key.as_str(), at))
        .collect();
    let mut partners = vec![Vec::new(); entries.len()];
    for (a, b) in stored {
        if let (Some(&a), Some(&b)) = (at.get(a.as_str()), at.get(b.as_str())) {
            partners[a].push(b);
            partners[b].push(a);
        }
    }
    for each in &mut partners {
        each.sort_unstable();
    }
    partners
}

/// Whether the marks of `absent` and `chapters`, the volume files and the
/// loose chapters looked up that the listing lacks, are forgotten. This
/// listing's lookups offer none of them to any file, so one that kept its
/// mark would come back never due and never offered to the files looked up
/// meanwhile: the listing is not looked up unless they are forgotten first.
/// The write waits for the job lock as a lookup's does; `false` where `job`
/// is cancelled while it waits, or the store refuses, said.
fn forgotten(
    state: &ServeState,
    poll: Duration,
    job: Option<&Job>,
    absent: &[String],
    chapters: &[String],
) -> bool {
    while state.library_job.is_held() {
        if job.is_some_and(Job::cancelling) {
            return false;
        }
        std::thread::sleep(poll);
    }
    let forgot = (state.library.working()).and_then(|conn| {
        if !absent.is_empty() {
            matches::forget(&conn, absent)?;
        }
        if chapters.is_empty() {
            Ok(())
        } else {
            chapter_matches::forget(&conn, chapters)
        }
    });
    forgot.map_err(|why| say(&why)).is_ok()
}

/// `participant` as the lookup reads it: its entry, its slot table and the
/// archive entries it spans ([`entries_in`]); `None`, said, where its prints
/// do not read ([`prints_of`]). [`listed`] reads each participant with this,
/// and so does `pack_match::listed`, so the pack harness lists a file as the
/// pass does.
pub(crate) fn entry_of(participant: Participant) -> Option<(Entry, Vec<Slot>, u32)> {
    let prints = prints_of(&participant.sha256, &participant.prints)?;
    let Slots { hashes, table } = volume_match::slots(&prints, participant.reading);
    let pages = entries_in(&prints);
    let entry = Entry {
        key: participant.sha256,
        slots: hashes,
        libraries: participant.libraries,
        series: participant.series_id,
        volume: Some(participant.volume),
        volume_end: participant.volume_end,
    };
    Some((entry, table, pages))
}

/// The pages of `digest`, whose blob is `prints`, or `None`, said, where the
/// blob does not decode or holds a page with no print: a whole read hashes
/// every page, so either is a store this build cannot read, and the file takes
/// no part.
fn prints_of(digest: &str, prints: &[u8]) -> Option<Vec<PagePrint>> {
    let pages = fingerprint::decode(prints)
        .map_err(|why| {
            say(&format!(
                "{digest}'s prints do not decode, so it takes no part: {why}"
            ));
        })
        .ok()?;
    let prints: Option<Vec<PagePrint>> = pages.into_iter().collect();
    if prints.is_none() {
        say(&format!(
            "{digest} was read whole but a page has no print, so it takes no part"
        ));
    }
    prints
}

/// The archive entries `prints` span, which a pair's page counts, runs and
/// spans are in, as the file's page count is: a print claiming no entry
/// counts one, as [`fingerprint::encode`] still writes its record.
fn entries_in(prints: &[PagePrint]) -> u32 {
    (prints.iter()).fold(0u32, |sum, print| sum.saturating_add(print.entries.max(1)))
}

/// The pass's job, made once something is due, so a pass with nothing to look
/// up never shows: in the pass's state from now, for the feed, and naming the
/// libraries with matching on.
fn started(state: &ServeState) -> Arc<Job> {
    let job = Arc::new(Job::matching(Instant::now()));
    // Best-effort, as the fingerprint pass's are.
    if let Ok(conn) = state.library.working()
        && let Ok(coverage) = fingerprints::coverage(&conn)
    {
        *locked(&job.libraries) = coverage.libraries;
    }
    locked(&state.matches.state).job = Some(Arc::clone(&job));
    job
}

/// A job's count: the files workers have finished with, whatever came of each,
/// of those due in every listing so far.
#[derive(Debug, Default)]
struct Counts {
    done: u64,
    of: u64,
}

/// The lookups of one listing: what every worker shares with the coordinator.
struct Looking<'a> {
    state: &'a ServeState,
    settings: &'a PassSettings,
    job: &'a Job,
    listing: &'a Listing,
    /// The job's count, across every listing of its pass.
    counts: &'a Mutex<Counts>,
    /// The next of `listing.due` a worker takes.
    next: AtomicUsize,
    /// The next of the listing's chapters due a worker takes.
    next_chapter: AtomicUsize,
    /// The pairs from [`BAR`] up that this listing's lookups and its closing
    /// stored.
    at_bar: AtomicUsize,
    /// The chapter pairs this listing's lookups stored that place their
    /// chapter in a volume ([`chapter_matches::anchors`]).
    anchoring: AtomicUsize,
    /// The chapter pairs this listing's lookups stored that link two chapters
    /// as copies of each other ([`chapter_matches::links_copies`]).
    linking: AtomicUsize,
    /// Each pair this listing's lookups stored, by entry, for the closing.
    kept: Mutex<Vec<(usize, usize)>>,
    /// The copies whose lookups stored their pairs and left their marks to
    /// the closing.
    unmarked: Mutex<Vec<usize>>,
}

impl Looking<'_> {
    /// Look up every volume file due on the settings' workers, in order;
    /// return once every worker has stopped. The job's count takes in the
    /// chapters due too, which [`Self::chapters`] looks up after.
    fn all(&self) {
        {
            let mut counts = locked(self.counts);
            counts.of += (self.listing.due.len() + self.listing.chapters.due.len()) as u64;
            self.job.set_count(Step::Matching, counts.done, counts.of);
        }
        self.on_workers("match", &self.listing.due, &self.next, |query| {
            self.one(query);
        });
    }

    /// Hand each of `due` to `one` on the settings' workers, threads named
    /// from `name`, in order, `next` naming the next a worker takes; return
    /// once every worker has stopped.
    fn on_workers(
        &self,
        name: &str,
        due: &[usize],
        next: &AtomicUsize,
        one: impl Fn(usize) + Sync,
    ) {
        let workers = self.settings.workers.max(1).min(due.len());
        std::thread::scope(|scope| {
            for n in 0..workers {
                let spawned = std::thread::Builder::new()
                    .name(format!("{name}-{n}"))
                    .spawn_scoped(scope, || self.work(due, next, &one));
                if let Err(e) = spawned {
                    say(&format!("could not start a worker: {e}"));
                    break;
                }
            }
        });
    }

    /// One worker: take the next of `due` until none is left or the job
    /// cancels.
    fn work(&self, due: &[usize], next: &AtomicUsize, one: &impl Fn(usize)) {
        // Its own, as each thread's priority is: inherited from the
        // coordinator here, but not from whatever thread spawns it next.
        let _ = priority::lower();
        loop {
            // Between files, so a cancel leaves the next file due.
            if self.job.cancelling() {
                return;
            }
            let at = next.fetch_add(1, Ordering::SeqCst);
            let Some(&file) = due.get(at) else {
                return;
            };
            one(file);
            // Counted under the lock, so no count lands after a later one.
            let mut counts = locked(self.counts);
            counts.done += 1;
            self.job.set_count(Step::Matching, counts.done, counts.of);
        }
    }

    /// Look `query` up: score it against each file it is offered
    /// ([`Self::offered`]), and store the pairs from the floor up with its
    /// mark once the job lock is free, a cancel or not: a cancel stops new
    /// work, and the next pass would only score the file again. A copy's mark
    /// is left to its set's closing ([`Self::close`]).
    fn one(&self, query: usize) {
        let entries = &self.listing.entries;
        let (partners, found): (Vec<usize>, Vec<NewPair>) = (self.offered(query).into_iter())
            .filter_map(|leader| Some((leader, self.pair(query, leader)?)))
            .unzip();
        let a_copy = !self.listing.copies[query].is_empty();
        self.until_the_lock_is_free();
        let digest = &entries[query].key;
        let under = self.listing.under(query);
        let mark = [(digest.as_str(), Some(&under))];
        let marks: &[matches::Mark<'_>] = if a_copy { &[] } else { &mark };
        let stored = self.state.library.working().and_then(|conn| {
            matches::store_marking(&conn, &found, marks, fingerprint::VERSION, SCORER_VERSION)
        });
        match stored {
            Ok(()) => {
                self.at_bar.fetch_add(at_bar(&found), Ordering::SeqCst);
                locked(&self.kept).extend(partners.into_iter().map(|partner| (query, partner)));
                if a_copy {
                    locked(&self.unmarked).push(query);
                }
            }
            Err(why) => say(&why),
        }
        self.settings.looked_up(digest);
    }

    /// Close each copy set this listing's lookups stored pairs for, once they
    /// have all ended uncancelled: score each copy against every file a pair,
    /// as listed or stored since, links to any copy of the set, and every
    /// other copy of each such file, where it [`Self::fits`]; then store those
    /// pairs with the marks the set's lookups left, in one transaction. A
    /// lookup follows only the pairs stored as listed, so copies due together
    /// would miss each other's, and a set's pairs would turn on which passes
    /// its copies came in. On the coordinator alone: no worker's timing counts.
    fn close(&self) {
        let listing = self.listing;
        let mut unmarked = locked(&self.unmarked).clone();
        if unmarked.is_empty() || self.job.cancelling() {
            return;
        }
        unmarked.sort_unstable();
        let mut sets = BTreeSet::new();
        for &copy in &unmarked {
            let mut set = listing.copies[copy].clone();
            set.push(copy);
            set.sort_unstable();
            sets.insert(set);
        }
        let mut partners = listing.partners.clone();
        for &(a, b) in locked(&self.kept).iter() {
            partners[a].push(b);
            partners[b].push(a);
        }
        let mut found = Vec::new();
        for set in &sets {
            // Each copy is offered what any copy is linked to and every copy
            // of those files, so the pairs this stores link a copy only to
            // files every copy is offered: one round closes the set. A copy's
            // own lookup may never have scored a linked file's copies: its
            // votes can go elsewhere, and a pair under the floor is not
            // followed.
            let offered: BTreeSet<usize> = (set.iter())
                .flat_map(|&copy| partners[copy].iter().copied())
                .flat_map(|file| std::iter::once(file).chain(listing.copies[file].iter().copied()))
                .collect();
            for &copy in set {
                for &other in offered.iter().filter(|&&other| self.fits(copy, other)) {
                    // Nothing stored and no mark: the copies stay due, so the
                    // next pass looks them up again and closes their sets.
                    if self.job.cancelling() {
                        return;
                    }
                    if let Some(pair) = self.pair(copy, other) {
                        found.push(pair);
                    }
                }
            }
        }
        if self.job.cancelling() {
            return;
        }
        self.until_the_lock_is_free();
        let read: Vec<Under> = (unmarked.iter()).map(|&copy| listing.under(copy)).collect();
        let marks: Vec<matches::Mark<'_>> = (unmarked.iter().zip(&read))
            .map(|(&copy, under)| (listing.entries[copy].key.as_str(), Some(under)))
            .collect();
        let stored = self.state.library.working().and_then(|conn| {
            matches::store_marking(&conn, &found, &marks, fingerprint::VERSION, SCORER_VERSION)
        });
        match stored {
            Ok(()) => {
                self.at_bar.fetch_add(at_bar(&found), Ordering::SeqCst);
            }
            Err(why) => say(&why),
        }
    }

    /// The files `query` is scored against, each once: its leaders, and what
    /// [`Self::widened`] adds from the pairs stored as the listing read them.
    /// A translation from one copy's scans takes every vote that copy casts,
    /// so by votes alone a set's pairs would turn on which copy was looked up
    /// while the other was a spare, which a pick decides. With the copies
    /// switch off a set has one copy taking part: the leaders remain, and the
    /// files `query`'s own stored pairs name, so a pair of another print is
    /// scored again whatever the votes.
    fn offered(&self, query: usize) -> Vec<usize> {
        let leaders = volume_match::leaders(&self.listing.entries, query);
        self.widened(query, leaders, &self.listing.partners)
    }

    /// `first`, then, whatever their votes, the other copies of `query`'s
    /// set, the files `partners` links to those copies, the other copies of
    /// each file so offered, and the files `partners` links to `query`
    /// itself, each where it [`Self::fits`]; each once.
    fn widened(&self, query: usize, first: Vec<usize>, partners: &[Vec<usize>]) -> Vec<usize> {
        let listing = self.listing;
        let fits = |at: &usize| self.fits(query, *at);
        let own: Vec<usize> = (listing.copies[query].iter().copied())
            .filter(fits)
            .collect();
        let mut offered = first;
        offered.extend(&own);
        offered.extend(
            (own.iter())
                .flat_map(|&copy| partners[copy].iter().copied())
                .filter(fits),
        );
        let theirs: Vec<usize> = (offered.iter())
            .flat_map(|&file| listing.copies[file].iter().copied())
            .filter(fits)
            .collect();
        offered.extend(theirs);
        // A partner by a pair of another print, whatever its votes: where the
        // partner was looked up while `query` took no part, this lookup alone
        // can score their pair, whose row goes once both are marked. A pair
        // under the pass's versions is not scored again (`Self::pair`).
        offered.extend(partners[query].iter().copied().filter(fits));
        let mut once = HashSet::new();
        offered.retain(|&at| once.insert(at));
        offered
    }

    /// Whether `query` may be scored against `at` beside its leaders: another
    /// file, sharing a library with it and of its shape, as the leaders are.
    fn fits(&self, query: usize, at: usize) -> bool {
        let (q, e) = (&self.listing.entries[query], &self.listing.entries[at]);
        at != query && !e.libraries.is_disjoint(&q.libraries) && volume_match::same_shape(e, q)
    }

    /// `query` and `leader` scored, as [`matches::store`] takes them, where
    /// no pair stored under the pass's versions and none this pass has scored
    /// is the two and they reach the floor. Named by the side that went first,
    /// the shorter, which is the side the solver's runs start from.
    fn pair(&self, query: usize, leader: usize) -> Option<NewPair> {
        let listing = self.listing;
        let (q, l) = (&listing.entries[query], &listing.entries[leader]);
        let named = named(q.key.clone(), l.key.clone());
        if !locked(&listing.scored).insert(named.clone()) {
            return None;
        }
        self.settings.scoring(&named);
        let slots = |at: usize| Slots {
            hashes: listing.entries[at].slots.clone(),
            table: listing.tables[at].clone(),
        };
        let scored = volume_match::score((&q.key, &slots(query)), (&l.key, &slots(leader)));
        if scored.v < FLOOR {
            return None;
        }
        let (a, b) = if scored.swapped {
            (leader, query)
        } else {
            (query, leader)
        };
        Some(NewPair {
            sha_a: listing.entries[a].key.clone(),
            sha_b: listing.entries[b].key.clone(),
            v: scored.v,
            long_paired: scored.long_paired,
            a_slots: scored.a_slots,
            b_slots: scored.b_slots,
            a_pages: listing.pages[a],
            b_pages: listing.pages[b],
            floor: scored.floor,
            runs: volume_match::page_runs(
                &scored.runs,
                (&listing.tables[a], listing.pages[a]),
                (&listing.tables[b], listing.pages[b]),
            ),
        })
    }

    /// Wait, looking again every poll, until the job lock is free, a cancel or
    /// not. A rule save's derive writes the whole store under the lock, and a
    /// write beside it would wait on the store's own lock or fail.
    fn until_the_lock_is_free(&self) {
        while self.state.library_job.is_held() {
            std::thread::sleep(self.settings.poll);
        }
    }
}

/// What a listing stored that starts one of the pass's derives. The derive
/// after the volumes reads volume pairs from [`BAR`] up and the one after the
/// chapters reads chapter pairs that place their chapter
/// ([`chapter_matches::anchors`]) or link two as copies
/// ([`chapter_matches::links_copies`]), so each line the pass says names its
/// own pairs and the count of the report that shows they took; the report has
/// no separate count for copy-link pairs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stored {
    /// Volume pairs from [`BAR`] up, which join their files at the derive.
    AtTheBar(usize),
    /// Chapter pairs, at least one: those that place their chapter in a
    /// volume, which the derive places by its pages, and those that link two
    /// chapters as copies of each other.
    Placing { anchoring: usize, linking: usize },
}

impl Stored {
    /// What was stored, as each line about the derive it started begins.
    fn said(self) -> String {
        match self {
            Self::AtTheBar(count) => format!("stored {count} {} at the bar", pairs(count)),
            Self::Placing { anchoring, linking } => {
                let place = if anchoring == 1 { "places" } else { "place" };
                let link = if linking == 1 { "links" } else { "link" };
                let placing = format!("that {place} a chapter in a volume");
                let copies = format!("that {link} copies of a chapter");
                match (anchoring, linking) {
                    (_, 0) => format!("stored {anchoring} chapter {} {placing}", pairs(anchoring)),
                    (0, _) => format!("stored {linking} chapter {} {copies}", pairs(linking)),
                    _ => format!(
                        "stored {anchoring} chapter {} {placing} and {linking} {copies}",
                        pairs(anchoring)
                    ),
                }
            }
        }
    }

    /// What `report` counts of the pairs taking: the files standing joined by
    /// content, or the chapters standing placed by their pages (which may be
    /// `0` after copy-link pairs alone).
    fn took(self, report: &derive::DeriveReport) -> String {
        match self {
            Self::AtTheBar(_) => format!(
                "{} {} joined by content",
                report.joined,
                if report.joined == 1 { "file" } else { "files" }
            ),
            Self::Placing { .. } => match report.chapters_by_pages {
                1 => "1 chapter placed by its pages".to_owned(),
                count => format!("{count} chapters placed by their pages"),
            },
        }
    }

    /// When the pairs take where no thread runs the pass's derive.
    fn waiting(self) -> &'static str {
        match self {
            Self::AtTheBar(_) => "they join at the next derive",
            Self::Placing { .. } => "the placement waits for the next derive",
        }
    }
}

/// [`derive_after`] on the pass's [`Deriver`], returning once it has ended,
/// so the coordinator lists again only after the derive; whether one ran.
fn derive_aside(state: &Arc<ServeState>, job: &Arc<Job>, stored: Stored) -> bool {
    let (deriving, job) = (Arc::clone(state), Arc::clone(job));
    let (done, ended) = mpsc::channel::<()>();
    let work: Work = Box::new(move || {
        derive_after(&deriving, &job, stored);
        let _ = done.send(());
    });
    let sent = match &state.matches.deriver {
        Some(deriver) => deriver.to.send(work).is_ok(),
        None => false,
    };
    if !sent {
        say(&format!(
            "{}, but no thread runs the pass's derive, so {}",
            stored.said(),
            stored.waiting()
        ));
        return false;
    }
    // An error is a panic past `derive_after`'s own catch, which the derive's
    // thread has said.
    let _ = ended.recv();
    true
}

/// A pair of `x` and `y` as the pass names it, the smaller digest first.
fn named(x: String, y: String) -> (String, String) {
    if x < y { (x, y) } else { (y, x) }
}

/// How many of `found` reach [`BAR`].
fn at_bar(found: &[NewPair]) -> usize {
    found.iter().filter(|pair| pair.v >= BAR).count()
}

/// "pair" or "pairs", for `count` of them.
fn pairs(count: usize) -> &'static str {
    if count == 1 { "pair" } else { "pairs" }
}

/// Derive the whole store, where this listing stored the pairs `stored`
/// counts, once the job lock and the derive lease are held, as a scan's derive
/// takes them: a derive beside another's, or beside a rule save's, would write
/// works from a store the other is rewriting. Each wait reads `job`'s cancel
/// between tries, so a cancel during either ends the job with no derive, and
/// the pairs wait for the next. A cancel during the derive is read once it
/// has ended. The registry reads the works again, then the feed's `ended`
/// moves, so a page that reads again is served the works it joined (O587).
fn derive_after(state: &ServeState, job: &Job, stored: Stored) {
    let Some(settings) = &state.matches.settings else {
        return;
    };
    // A derive that panics is caught here, not by `Deriver::spawn`'s catch: the
    // works it wrote before the panic are committed and stay, so the registry
    // reads them and `ended` moves for them, as after a derive that returns
    // (O631). Caught rather than guarded, so the refresh and the raise run on
    // the ordinary path, once `derived` has let go of the job lock, the lease
    // and the connection, and never during an unwind.
    let caught = std::panic::catch_unwind(AssertUnwindSafe(|| derived(state, settings, job)));
    let Some(derived) = caught.transpose() else {
        return;
    };
    crate::registry::refresh_before_a_job_says_it_wrote(state);
    state.jobs_ended.ended.fetch_add(1, Ordering::SeqCst);
    settings.derived();
    settings.say_derived(&derived_line(stored, &derived));
}

/// What the pass says once a derive after storing the pairs `stored` counts
/// has ended: what it derived and the count an admin reads to see the pairs
/// took, the files standing joined by content after volume pairs or the
/// chapters standing placed by their pages after chapter pairs (which may be
/// `0` after copy pairs alone); or why it failed; or that it panicked, and
/// what the panic said.
fn derived_line(
    stored: Stored,
    derived: &std::thread::Result<Result<derive::DeriveReport, String>>,
) -> String {
    let said = stored.said();
    match derived {
        Ok(Ok(report)) => format!(
            "{said}, then derived {} series, {} works, {} editions and {} members; {}",
            report.series,
            report.works,
            report.editions,
            report.members,
            stored.took(report)
        ),
        Ok(Err(why)) => format!("{said}, then the derive failed: {why}"),
        Err(payload) => format!(
            "{said}, then the derive panicked: {}",
            panic_message(payload.as_ref())
        ),
    }
}

/// The derive's report, run under the job lock and the lease; `None` where
/// `job` was cancelled first, or the store or the lease refused, said.
fn derived(
    state: &ServeState,
    settings: &PassSettings,
    job: &Job,
) -> Option<Result<derive::DeriveReport, String>> {
    let _job_lock = the_job_lock(state, settings.poll, job)?;
    let working = state.library.working().map_err(|why| say(&why)).ok()?;
    let lease = the_lease(&state.library, job)
        .map_err(|why| say(&why))
        .ok()??;
    Some(lease.holding(|| {
        let report = derive::derive_with(&working, derive::Documents::Reconcile);
        settings.deriving();
        report
    }))
}

/// The job lock, waiting for it where another job holds it, looking again
/// every `poll`; `None` once `job` is cancelled. Polled, never a blocking
/// lock, so a cancel ends the wait at once rather than once the holder lets go.
fn the_job_lock<'a>(
    state: &'a ServeState,
    poll: Duration,
    job: &Job,
) -> Option<crate::JobGuard<'a>> {
    loop {
        if job.cancelling() {
            return None;
        }
        match state.library_job.try_lock() {
            Ok(held) => return Some(held),
            Err(TryLockError::Poisoned(poisoned)) => return Some(poisoned.into_inner()),
            Err(TryLockError::WouldBlock) => {}
        }
        std::thread::sleep(poll);
    }
}

/// The derive lease, waiting for it where another derive holds it, in this
/// process or another; `None` once `job` is cancelled. Each try waits the
/// lease's own short budget, so the cancel is read between tries.
fn the_lease<'a>(
    library: &'a taiyaku_library::Library,
    job: &Job,
) -> Result<Option<lease::DeriveLease<'a>>, String> {
    loop {
        if job.cancelling() {
            return Ok(None);
        }
        if let Some(lease) = library.derive_lease(lease::Wait::No)? {
            return Ok(Some(lease));
        }
    }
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

/// What the coordinator does once a listing is looked up.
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
    /// pass busy and is read here, or finds it idle and starts another;
    /// `derived`, whether the pass ran a derive of its own after the listing
    /// just looked up.
    fn what_next(&mut self, derived: bool) -> Next {
        let mut held = locked(&self.pass.state);
        // Under the lock [`Pass::cancel`] takes, so a cancel lands wholly
        // before this decision, and the job ends cancelled, or finds it ended.
        let cancelling = self.job.as_ref().is_some_and(|job| job.cancelling());
        // The pass's own derive can make files due, as a join puts copies in
        // one set and a mark holds only under its set's copies, so they are
        // looked up now and not at the next press. This ends: a derive that
        // changes nothing makes nothing due, and a listing that finds nothing
        // due derives nothing.
        if held.again || (derived && !cancelling) {
            held.again = false;
            if !cancelling {
                return Next::Again;
            }
            if let Some(job) = self.job.take() {
                job.end(JobEnded::Cancelled(Step::Matching));
            }
            return Next::Fresh;
        }
        if let Some(job) = self.job.take() {
            job.end(if cancelling {
                JobEnded::Cancelled(Step::Matching)
            } else {
                JobEnded::Finished
            });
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
                JobEnded::Cancelled(Step::Matching)
            } else {
                JobEnded::Finished
            });
        }
        held.again = false;
        held.busy = false;
    }
}

/// `what` on stderr, as the pass's. Not `eprintln!`, which panics when
/// nothing reads stderr.
fn say(what: &str) {
    let _ = writeln!(std::io::stderr(), "taiyaku: the match pass: {what}");
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

mod chapters;

#[cfg(test)]
mod chapter_tests;
#[cfg(test)]
mod tests;
