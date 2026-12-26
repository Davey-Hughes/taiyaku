//! Reading one file a page at a time for the fingerprint pass.

use std::fmt::Write as _;
use std::ops::Range;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::thread::{self, ThreadId};

use sha2::{Digest, Sha256};
use taiyaku_library::fingerprints::{self, Outcome, Row, Unit};
use taiyaku_read::{MemberAt, Page};

use crate::fingerprint::{self, Border, PagePrint};

/// What reading one unit came to.
#[derive(Debug)]
pub(crate) enum Read {
    /// The row to store under the digest the read was given.
    Stored(Row),
    /// The unit changed or went while it was read, so what was read need not
    /// be its digest's content: nothing is stored, and it stays due.
    Gone,
    /// A folder whose pages do not hash to the digest the read was given:
    /// nothing is stored, and it stays due. How far the read got decides what
    /// the pass does next ([`NotIts`]).
    NotItsDigest(NotIts),
    /// `between` said to stop.
    Stopped,
}

/// How a folder's read came to be [`Read::NotItsDigest`].
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum NotIts {
    /// The walk hashed every page, to `digest`. A page rewritten in place
    /// since the scan, which moves no stamp of the folder's, a scan that
    /// hashed bytes the pages do not hold, and a bad read by this walk all
    /// look alike to one walk: the pass takes `digest` in place of the held
    /// one only where a later pass's walk hashes the folder to it too (O898).
    /// `newest` is the newest of the pages' own mtimes as the walk read them,
    /// which suggests, by whole-second mtimes, whether a page moved since the
    /// scan.
    Hashed { digest: String, newest: Option<i64> },
    /// The error that ended the read before every page was hashed (O347).
    /// No digest of the pages was taken, so nothing changes, and every pass
    /// reads the folder again until its own mtime moves or the error is mended.
    Ended(String),
    /// No one walk hashed every page to a digest of its own: the folder lists
    /// no page, or its pages changed between the walk and a strip join's
    /// second walk. The next pass reads it again.
    Changed,
}

/// Where a read is when it asks `between` whether to go on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Phase {
    /// Before a page of the border sample is read.
    Sample,
    /// Before a page of the walk is read.
    Walk,
    /// For a file holding a strip run: before a sampled page of the joined
    /// file is read, by its page, then before each entry of the second walk,
    /// by its entry.
    Join,
}

/// `unit`'s pages as the pass stores them under `digest`, stamped `build`:
/// the border its sampled pages agree on, then every page in reading order,
/// one in memory, each decoded through `large`, a strip run joined ([`joined`]).
/// `between` is asked before each page ([`Phase`]); `false` stores nothing.
///
/// Keyed by digest, a row read while the unit changed could hold another
/// content's pages: so its stamp must be the scan's before and after, the
/// bytes each walk of a folder reads must hash to `digest`, and an archive's
/// reader holds each page to the checksum the archive declares for it.
pub(crate) fn read_unit(
    unit: &Unit,
    digest: &str,
    build: Option<&str>,
    large: &LargePages,
    between: &mut dyn FnMut(Phase, usize) -> bool,
) -> Read {
    let member = unit.member();
    let path = member.path;
    let stamp = Some((unit.size, unit.mtime));
    if fingerprints::stamp_of(path) != stamp {
        return Read::Gone;
    }
    // A folder has no one file whose stamp moves when a page is rewritten in
    // place, so the bytes each of its walks reads are checked against the digest.
    let mut running = unit.folder.then(Sha256::new);
    // What a folder's walk hashed, where it is not `digest`.
    let not_digest = |running: Option<Sha256>| {
        running
            .map(|hasher| hex(&hasher.finalize()))
            .filter(|hashed| hashed != digest)
    };
    let (prints, outcome, reason, not_its) = match listing(member) {
        Err(e) => {
            let not_its = not_digest(running).map(|_| NotIts::Ended(e.clone()));
            (Vec::new(), Outcome::Unreadable, Some(e), not_its)
        }
        Ok((names, unread)) if names.is_empty() => {
            let why = if unread.is_empty() {
                "it holds no page".to_owned()
            } else {
                unread_reason(&unread)
            };
            let not_its = not_digest(running).map(|_| NotIts::Changed);
            (Vec::new(), Outcome::Unreadable, Some(why), not_its)
        }
        Ok((names, unread)) => {
            let count = names.len();
            let sampled = fingerprint::border_sample(count).map(|entry| (entry, entry..entry + 1));
            let Some(border) = sample(member, sampled, &[], Phase::Sample, large, between) else {
                return Read::Stopped;
            };
            let Some(walk) = walk(member, count, border, large, between, running.as_mut()) else {
                return Read::Stopped;
            };
            let outcome = outcome(&walk.prints, &unread);
            let reason = walk.reason(&unread);
            // Before the join, so a folder that is not its digest, which
            // stores nothing, is not walked again.
            let mut not_its = not_digest(running).map(|hashed| match &walk.failed {
                Some(why) => NotIts::Ended(why.clone()),
                None => NotIts::Hashed {
                    digest: hashed,
                    newest: walk.newest,
                },
            });
            let runs = fingerprint::tight_strip_runs(&walk.sizes);
            let prints = if runs.is_empty() || not_its.is_some() {
                walk.prints
            } else {
                match joined(
                    member,
                    &walk,
                    &runs,
                    unit.folder.then_some(digest),
                    large,
                    between,
                ) {
                    Ok(prints) => prints,
                    Err(Read::Gone) if unit.folder => {
                        not_its = Some(NotIts::Changed);
                        Vec::new()
                    }
                    Err(ended) => return ended,
                }
            };
            (prints, outcome, reason, not_its)
        }
    };
    if fingerprints::stamp_of(path) != stamp {
        return Read::Gone;
    }
    if let Some(not_its) = not_its {
        return Read::NotItsDigest(not_its);
    }
    Read::Stored(Row {
        sha256: digest.to_owned(),
        version: fingerprint::VERSION,
        outcome,
        reason,
        build: build.map(str::to_owned),
        // The entries, as the scan counts the file's pages: a row numbering
        // other pages than the scan's is due again, so a joined file stored
        // with its count of joined pages would be read on every pass.
        pages: u32::try_from(fingerprint::entry_count(&prints))
            .expect("a member's page count fits a u32, as taiyaku_read counts pages"),
        prints: fingerprint::encode(&prints),
    })
}

/// `member`'s page names and the entries it holds that the reader does not read.
fn listing(member: MemberAt<'_>) -> Result<(Vec<String>, Vec<String>), String> {
    Ok((
        taiyaku_read::member_page_names(member)?,
        taiyaku_read::member_unread_entries(member)?,
    ))
}

/// The border `member`'s sampled `pages` agree on, each an index and the
/// entries it spans, joined where they are more than one: a run under a hold
/// on `large` by what it decodes to ([`fingerprint::strip_run_bytes`]) as the
/// first walk's `sizes` give it, taken before its first part decodes; a
/// sample of single entries needs no `sizes`. `between` is asked under
/// `phase` before each, and `None` is its stop. A page with an entry that
/// cannot be read or decoded is left out, as `common_border` leaves one.
fn sample(
    member: MemberAt<'_>,
    pages: impl Iterator<Item = (usize, Range<usize>)>,
    sizes: &[(u32, u32)],
    phase: Phase,
    large: &LargePages,
    between: &mut dyn FnMut(Phase, usize) -> bool,
) -> Option<Border> {
    let mut seen = Vec::new();
    for (index, entries) in pages {
        if !between(phase, index) {
            return None;
        }
        let measured = if entries.len() == 1 {
            entry_of(member, entries.start).and_then(|page| {
                large.run(page.bytes.len(), || {
                    let raw = fingerprint::decode_luma(&page.bytes).ok()?;
                    Some(fingerprint::flat_border(&raw))
                })
            })
        } else {
            let decoded = fingerprint::strip_run_bytes(&sizes[entries.clone()]);
            large.run(decoded, || {
                let mut largest = 0;
                (entries.map(|entry| {
                    let page = entry_of(member, entry)?;
                    largest = largest.max(page.bytes.len());
                    large.run(page.bytes.len(), || {
                        fingerprint::decode_luma(&page.bytes).ok()
                    })
                }))
                .collect::<Option<Vec<_>>>()
                .map(|parts| with_joined(large, largest, &parts, fingerprint::flat_border))
            })
        };
        seen.extend(measured);
    }
    Some(fingerprint::median_border(&seen))
}

/// Entry `index` of `member`, or `None` when it cannot be read.
fn entry_of(member: MemberAt<'_>, index: usize) -> Option<Page> {
    let index = u32::try_from(index).ok()?;
    taiyaku_read::member_page(member, index).ok()
}

/// What a walk took from a unit's pages.
struct Walk {
    /// One per page in reading order, `None` for a page not hashed.
    prints: Vec<Option<PagePrint>>,
    /// Each page's decoded width and height in reading order, [`UNSIZED`]
    /// for a page not hashed.
    sizes: Vec<(u32, u32)>,
    /// How many pages it read: all, unless a read error ended it.
    read: usize,
    /// Each page the decoder refused, by name, with its words.
    undecoded: Vec<(String, String)>,
    /// The read error that ended the walk early.
    failed: Option<String>,
    /// The newest of a folder's pages' own mtimes, in whole seconds, as the
    /// walk read them; `None` for a file, whose pages have none of their own.
    newest: Option<i64>,
}

impl Walk {
    /// Why the unit was not read whole, or `None` if it was.
    fn reason(&self, unread: &[String]) -> Option<String> {
        let mut why = Vec::new();
        match self.undecoded.as_slice() {
            [] => {}
            [(name, e)] => why.push(format!("{name} did not decode: {e}")),
            [(first, e), ..] => {
                let names: Vec<&str> = self.undecoded.iter().map(|(n, _)| n.as_str()).collect();
                why.push(format!("{} did not decode; {first}: {e}", names.join(", ")));
            }
        }
        why.extend(self.failed.clone());
        if !unread.is_empty() {
            why.push(unread_reason(unread));
        }
        (!why.is_empty()).then(|| why.join("; "))
    }
}

/// Every page of `member`'s `count` in reading order, less `border`, its bytes
/// fed to `running` when there is one; `None` when `between` stops it. A read
/// error ends the walk, and that page and every one after it are not hashed.
fn walk(
    member: MemberAt<'_>,
    count: usize,
    border: Border,
    large: &LargePages,
    between: &mut dyn FnMut(Phase, usize) -> bool,
    mut running: Option<&mut Sha256>,
) -> Option<Walk> {
    if !between(Phase::Walk, 0) {
        return None;
    }
    let mut prints = Vec::with_capacity(count);
    let mut sizes = Vec::with_capacity(count);
    let mut undecoded = Vec::new();
    let mut stopped = false;
    let mut read_all = false;
    let mut newest = None;
    let walked = taiyaku_read::for_each_member_page(member, &mut |entry, bytes| {
        if let Some(hasher) = running.as_deref_mut() {
            hasher.update(bytes);
            let page = fingerprints::stamp_of(&member.path.join(&entry.name));
            newest = newest.max(page.map(|(_, mtime)| mtime));
        }
        let described = large.run(bytes.len(), || {
            fingerprint::decode_luma(bytes)
                .map(|raw| (raw.dimensions(), fingerprint::describe_page(&raw, border)))
        });
        match described {
            Ok((size, print)) => {
                prints.push(Some(print));
                sizes.push(size);
            }
            Err(e) => {
                undecoded.push((entry.name.clone(), e));
                prints.push(None);
                sizes.push(UNSIZED);
            }
        }
        // The walk lists the member again, so a page added since the read's
        // own listing would be read with no ask before it: the walk ends at
        // the count listed, and the stamp check after it finds the change.
        let next = prints.len();
        if next >= count {
            read_all = true;
            return Err(String::new());
        }
        // Asked here, before the walk reads the next page, so a stop costs
        // no page read past the one it follows.
        if !between(Phase::Walk, next) {
            stopped = true;
            return Err(String::new());
        }
        Ok(())
    });
    if stopped {
        return None;
    }
    let failed = walked.err().filter(|_| !read_all);
    let read = prints.len();
    if failed.is_some() && prints.len() < count {
        prints.resize(count, None);
        sizes.resize(count, UNSIZED);
    }
    Some(Walk {
        prints,
        sizes,
        read,
        undecoded,
        failed,
        newest,
    })
}

/// The size a page not hashed is given: it starts no run, is cut from no
/// band and vouches for none. Left out, its neighbours would look adjacent;
/// and the sizes are not cut at it, since a cut anywhere in the file vouches
/// for a band.
const UNSIZED: (u32, u32) = (0, 0);

/// `first`'s file with its strip `runs` each joined into one page: the border
/// measured again on the joined file's sampled pages, then a second walk
/// ([`walk_joined`]). `Err` is the read's end instead, stopped or gone.
///
/// Read twice rather than held: the runs are known only once every entry's
/// size is, and holding each decoded entry until then would hold the file.
fn joined(
    member: MemberAt<'_>,
    first: &Walk,
    runs: &[Range<usize>],
    digest: Option<&str>,
    large: &LargePages,
    between: &mut dyn FnMut(Phase, usize) -> bool,
) -> Result<Vec<Option<PagePrint>>, Read> {
    let count = first.prints.len();
    let units = fingerprint::units(count, runs);
    let sampled = (fingerprint::sampled_pages(count, runs).into_iter())
        .map(|page| (page, units[page].clone()));
    let border =
        sample(member, sampled, &first.sizes, Phase::Join, large, between).ok_or(Read::Stopped)?;
    walk_joined(member, first, &units, border, digest, large, between)
}

/// A page per unit of `units`, each less `border`: an entry alone as it
/// streams past, a run's parts held until its last, then joined, under a hold
/// on `large` by what the run decodes to, taken before its first part decodes.
/// It reads the entries `first` read, so never a read error that ended
/// `first`, and an entry `first` did not hash stays not hashed.
///
/// `Err(Read::Gone)` when an entry `first` hashed does not decode, decodes to
/// another size or is not read, or the bytes do not hash to `digest`, given
/// for a folder: the file changed between the walks.
fn walk_joined(
    member: MemberAt<'_>,
    first: &Walk,
    units: &[Range<usize>],
    border: Border,
    digest: Option<&str>,
    large: &LargePages,
    between: &mut dyn FnMut(Phase, usize) -> bool,
) -> Result<Vec<Option<PagePrint>>, Read> {
    let mut running = digest.map(|digest| (digest, Sha256::new()));
    if !between(Phase::Join, 0) {
        return Err(Read::Stopped);
    }
    let mut prints = Vec::with_capacity(units.len());
    // Before `parts`, so it drops after them: a walk that ends inside a run
    // frees the run's parts before the lock goes.
    let mut held: Option<Held<'_>> = None;
    let mut parts = Vec::new();
    let mut largest = 0;
    let mut next = 0;
    // How the walk ended before the last entry `first` read, when it did.
    let mut ended = None;
    let mut read_all = false;
    // The reader's own error ends the walk short of `first.read`, which is all
    // that matters of it: `read_all` stays false.
    let _ = taiyaku_read::for_each_member_page(member, &mut |_, bytes| {
        if let Some((_, hasher)) = running.as_mut() {
            hasher.update(bytes);
        }
        let entry = next;
        next += 1;
        // A unit's page is pushed as its last entry passes, so this entry's
        // unit is the one after the last page pushed.
        let unit = &units[prints.len()];
        let size = first.sizes[entry];
        let sized_as_first = |raw: &image::GrayImage| raw.dimensions() == size;
        if unit.len() == 1 && first.prints[entry].is_none() {
            prints.push(None);
        } else if unit.len() == 1 {
            let print = large.run(bytes.len(), || {
                let raw = fingerprint::decode_luma(bytes)
                    .ok()
                    .filter(sized_as_first)?;
                Some(fingerprint::describe_page(&raw, border))
            });
            let Some(print) = print else {
                ended = Some(Read::Gone);
                return Err(String::new());
            };
            prints.push(Some(print));
        } else {
            if entry == unit.start {
                held = Some(large.hold(fingerprint::strip_run_bytes(&first.sizes[unit.clone()])));
            }
            let part = large.run(bytes.len(), || {
                fingerprint::decode_luma(bytes).ok().filter(sized_as_first)
            });
            let Some(part) = part else {
                ended = Some(Read::Gone);
                return Err(String::new());
            };
            parts.push(part);
            largest = largest.max(bytes.len());
            if entry + 1 == unit.end {
                let print = with_joined(large, largest, &parts, |joined| PagePrint {
                    entries: u32::try_from(unit.len())
                        .expect("a run's length fits a u32, as its file's page count does"),
                    ..fingerprint::describe_page(joined, border)
                });
                parts.clear();
                largest = 0;
                prints.push(Some(print));
                // What the run held is gone, so its hold goes before the next
                // entry is asked about.
                held = None;
            }
        }
        if next >= first.read {
            read_all = true;
            return Err(String::new());
        }
        if !between(Phase::Join, next) {
            ended = Some(Read::Stopped);
            return Err(String::new());
        }
        Ok(())
    });
    if let Some(ended) = ended {
        return Err(ended);
    }
    if !read_all || running.is_some_and(|(digest, hasher)| hex(&hasher.finalize()) != digest) {
        return Err(Read::Gone);
    }
    // Every unit after the last entry read is one entry not hashed.
    prints.resize(units.len(), None);
    Ok(prints)
}

/// `f` of a run's `parts` joined, under `large` at `largest`, its largest
/// part's encoded size: the joined page is a buffer at least that part's
/// decode, so it is held to the lock that decode is. A run that holds the
/// lock by what it decodes to passes through; one under the threshold still
/// joins under its largest part's lock.
fn with_joined<T>(
    large: &LargePages,
    largest: usize,
    parts: &[image::GrayImage],
    f: impl FnOnce(&image::GrayImage) -> T,
) -> T {
    large.run(largest, || f(&fingerprint::join_strip(parts)))
}

/// Whole when every page is hashed and no entry is left unread, partial when
/// some page is hashed, unreadable when none is.
fn outcome(prints: &[Option<PagePrint>], unread: &[String]) -> Outcome {
    let hashed = prints.iter().flatten().count();
    if hashed == 0 {
        Outcome::Unreadable
    } else if hashed == prints.len() && unread.is_empty() {
        Outcome::Whole
    } else {
        Outcome::Partial
    }
}

fn unread_reason(unread: &[String]) -> String {
    format!("the reader does not read {}", unread.join(", "))
}

/// `bytes` in lower-case hex, as `taiyaku_read::member_digest` writes a digest.
fn hex(bytes: &[u8]) -> String {
    bytes.iter().fold(String::new(), |mut hex, b| {
        let _ = write!(hex, "{b:02x}");
        hex
    })
}

/// One at a time, across every worker sharing this, for work holding bytes at
/// or above the threshold: a page's decode, a file's hash, the hash of one of
/// a folder's pages, or a strip run, by its parts and joined page in greyscale
/// ([`fingerprint::strip_run_bytes`]); smaller work runs side by side.
///
/// A page that large decodes to a buffer far past an ordinary page's, and a
/// directory's page that large is held whole while it is hashed, so several at
/// once could take memory that one at a time does not. The CLI keeps the same
/// rule for its decodes, a strip run's by `variant::unit_bytes`.
pub(crate) struct LargePages {
    threshold: usize,
    lock: Mutex<()>,
    /// The thread holding `lock` through a [`Held`]. Its own holds pass: a
    /// strip run's parts decode through `run` on that thread while the run
    /// holds the lock, which is not reentrant, so they would wait on the run.
    holder: Mutex<Option<ThreadId>>,
    /// Counted up while a caller waits for the lock, and down once it holds it.
    #[cfg(test)]
    waiting: Option<std::sync::Arc<std::sync::atomic::AtomicUsize>>,
    /// Counted up for each call, of any size, on the thread holding the lock,
    /// which runs under that hold.
    #[cfg(test)]
    passing: Option<std::sync::Arc<std::sync::atomic::AtomicUsize>>,
}

impl LargePages {
    pub(crate) fn new(threshold: usize) -> Self {
        Self {
            threshold,
            lock: Mutex::new(()),
            holder: Mutex::new(None),
            #[cfg(test)]
            waiting: None,
            #[cfg(test)]
            passing: None,
        }
    }

    /// These pages, counting their waiters on `waiting`.
    #[cfg(test)]
    pub(crate) fn counting(
        self,
        waiting: Option<std::sync::Arc<std::sync::atomic::AtomicUsize>>,
    ) -> Self {
        Self { waiting, ..self }
    }

    /// These pages, counting on `passing` the calls their holder makes.
    #[cfg(test)]
    pub(crate) fn counting_passes(
        self,
        passing: Option<std::sync::Arc<std::sync::atomic::AtomicUsize>>,
    ) -> Self {
        Self { passing, ..self }
    }

    /// `f`, under [`LargePages::hold`] at `size`.
    pub(crate) fn run<T>(&self, size: usize, f: impl FnOnce() -> T) -> T {
        let _held = self.hold(size);
        f()
    }

    /// The lock until the [`Held`] drops, when `size` is at or above the
    /// threshold and this thread does not hold it already; else nothing.
    ///
    /// A panic while it is held poisons the lock, which guards no data, so the
    /// next large page takes it all the same rather than every one after failing.
    pub(crate) fn hold(&self, size: usize) -> Held<'_> {
        let here = thread::current().id();
        #[cfg(test)]
        if let Some(passing) = &self.passing
            && *self.holder() == Some(here)
        {
            passing.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        // The size first, so a page under the threshold, as nearly every page
        // is, takes no lock: `holder` is shared by every worker.
        if size < self.threshold || *self.holder() == Some(here) {
            return Held {
                pages: self,
                alone: None,
            };
        }
        #[cfg(test)]
        if let Some(waiting) = &self.waiting {
            waiting.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        let alone = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        #[cfg(test)]
        if let Some(waiting) = &self.waiting {
            waiting.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
        }
        *self.holder() = Some(here);
        Held {
            pages: self,
            alone: Some(alone),
        }
    }

    fn holder(&self) -> MutexGuard<'_, Option<ThreadId>> {
        self.holder.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// [`LargePages`]'s lock as [`LargePages::hold`] took it, or nothing;
/// dropping it lets the lock go.
#[must_use]
pub(crate) struct Held<'a> {
    pages: &'a LargePages,
    alone: Option<MutexGuard<'a, ()>>,
}

impl Drop for Held<'_> {
    /// Clears the holder while `alone`, which drops after this, still holds
    /// the lock: cleared after it, it could wipe the next holder's mark, and
    /// that thread's own runs would wait on it.
    fn drop(&mut self) {
        if self.alone.is_some() {
            *self.pages.holder() = None;
        }
    }
}

#[cfg(test)]
mod tests;
