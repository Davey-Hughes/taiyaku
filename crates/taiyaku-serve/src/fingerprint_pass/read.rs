//! Reading one file a page at a time for the fingerprint pass.

use std::fmt::Write as _;
use std::ops::Range;
use std::path::Path;
use std::sync::{Mutex, PoisonError};

use sha2::{Digest, Sha256};
use taiyaku_library::fingerprints::{self, Outcome, Row, Unit};
use taiyaku_read::Page;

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
    /// nothing is stored, and it stays due. With the error that ended the read
    /// before every page was hashed, where one did (O347); with none, its pages
    /// changed, as after a page is rewritten in place, which moves no stamp of
    /// the folder's, so no scan takes its digest again.
    NotItsDigest(Option<String>),
    /// `between` said to stop.
    Stopped,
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
    let path = unit.path.as_path();
    let stamp = Some((unit.size, unit.mtime));
    if fingerprints::stamp_of(path) != stamp {
        return Read::Gone;
    }
    // A folder has no one file whose stamp moves when a page is rewritten in
    // place, so the bytes each of its walks reads are checked against the digest.
    let mut running = unit.folder.then(Sha256::new);
    let hashes_to_digest =
        |running: Option<Sha256>| running.is_none_or(|hasher| hex(&hasher.finalize()) == digest);
    // The error that ended the read before every page was hashed, if one did.
    let (prints, outcome, reason, failed, its_digest) = match listing(path) {
        Err(e) => {
            let its_digest = hashes_to_digest(running);
            (
                Vec::new(),
                Outcome::Unreadable,
                Some(e.clone()),
                Some(e),
                its_digest,
            )
        }
        Ok((names, unread)) if names.is_empty() => {
            let why = if unread.is_empty() {
                "it holds no page".to_owned()
            } else {
                unread_reason(&unread)
            };
            let its_digest = hashes_to_digest(running);
            (Vec::new(), Outcome::Unreadable, Some(why), None, its_digest)
        }
        Ok((names, unread)) => {
            let count = names.len();
            let sampled = fingerprint::border_sample(count).map(|entry| (entry, entry..entry + 1));
            let Some(border) = sample(path, sampled, Phase::Sample, large, between) else {
                return Read::Stopped;
            };
            let Some(walk) = walk(path, count, border, large, between, running.as_mut()) else {
                return Read::Stopped;
            };
            let outcome = outcome(&walk.prints, &unread);
            let reason = walk.reason(&unread);
            // Before the join, so a folder that is not its digest, which
            // stores nothing, is not walked again.
            let mut its_digest = hashes_to_digest(running);
            let runs = fingerprint::tight_strip_runs(&walk.sizes);
            let prints = if runs.is_empty() || !its_digest {
                walk.prints
            } else {
                match joined(
                    path,
                    &walk,
                    &runs,
                    unit.folder.then_some(digest),
                    large,
                    between,
                ) {
                    Ok(prints) => prints,
                    Err(Read::Gone) if unit.folder => {
                        its_digest = false;
                        Vec::new()
                    }
                    Err(ended) => return ended,
                }
            };
            (prints, outcome, reason, walk.failed, its_digest)
        }
    };
    if fingerprints::stamp_of(path) != stamp {
        return Read::Gone;
    }
    if !its_digest {
        return Read::NotItsDigest(failed);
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

/// `path`'s page names and the entries it holds that the reader does not read.
fn listing(path: &Path) -> Result<(Vec<String>, Vec<String>), String> {
    Ok((
        taiyaku_read::member_page_names(path)?,
        taiyaku_read::member_unread_entries(path)?,
    ))
}

/// The border `path`'s sampled `pages` agree on, each an index and the
/// entries it spans, joined where they are more than one; `between` is asked
/// under `phase` before each, and `None` is its stop. A page with an entry
/// that cannot be read or decoded is left out, as `common_border` leaves one.
fn sample(
    path: &Path,
    pages: impl Iterator<Item = (usize, Range<usize>)>,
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
            entry_of(path, entries.start).and_then(|page| {
                large.run(page.bytes.len(), || {
                    let raw = fingerprint::decode_luma(&page.bytes).ok()?;
                    Some(fingerprint::flat_border(&raw))
                })
            })
        } else {
            let mut largest = 0;
            (entries.map(|entry| {
                let page = entry_of(path, entry)?;
                largest = largest.max(page.bytes.len());
                large.run(page.bytes.len(), || {
                    fingerprint::decode_luma(&page.bytes).ok()
                })
            }))
            .collect::<Option<Vec<_>>>()
            .map(|parts| with_joined(large, largest, &parts, fingerprint::flat_border))
        };
        seen.extend(measured);
    }
    Some(fingerprint::median_border(&seen))
}

/// Entry `index` of `path`, or `None` when it cannot be read.
fn entry_of(path: &Path, index: usize) -> Option<Page> {
    let index = u32::try_from(index).ok()?;
    taiyaku_read::member_page(path, index).ok()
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

/// Every page of `path`'s `count` in reading order, less `border`, its bytes
/// fed to `running` when there is one; `None` when `between` stops it. A read
/// error ends the walk, and that page and every one after it are not hashed.
fn walk(
    path: &Path,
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
    let walked = taiyaku_read::for_each_member_page(path, &mut |entry, bytes| {
        if let Some(hasher) = running.as_deref_mut() {
            hasher.update(bytes);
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
    path: &Path,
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
    let border = sample(path, sampled, Phase::Join, large, between).ok_or(Read::Stopped)?;
    walk_joined(path, first, &units, border, digest, large, between)
}

/// A page per unit of `units`, each less `border`: an entry alone as it
/// streams past, a run's parts held until its last, then joined. It reads the
/// entries `first` read, so never a read error that ended `first`, and an
/// entry `first` did not hash stays not hashed.
///
/// `Err(Read::Gone)` when an entry `first` hashed does not decode, decodes to
/// another size or is not read, or the bytes do not hash to `digest`, given
/// for a folder: the file changed between the walks.
fn walk_joined(
    path: &Path,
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
    let mut parts = Vec::new();
    let mut largest = 0;
    let mut next = 0;
    // How the walk ended before the last entry `first` read, when it did.
    let mut ended = None;
    let mut read_all = false;
    // The reader's own error ends the walk short of `first.read`, which is all
    // that matters of it: `read_all` stays false.
    let _ = taiyaku_read::for_each_member_page(path, &mut |_, bytes| {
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
/// part's size: the joined page is a buffer at least that part's decode, so
/// it is held to the lock that decode is.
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
/// or above the threshold: a page's decode, a file's hash, or the hash of one
/// of a folder's pages; smaller work runs side by side.
///
/// A page that large decodes to a buffer far past an ordinary page's, and a
/// file or page that large is held whole while it is hashed, so several at
/// once could take memory that one at a time does not. The CLI's
/// `partition_by_size` keeps the same rule for its decodes.
pub(crate) struct LargePages {
    threshold: usize,
    lock: Mutex<()>,
    /// Counted up while a caller waits for the lock, and down once it holds it.
    #[cfg(test)]
    waiting: Option<std::sync::Arc<std::sync::atomic::AtomicUsize>>,
}

impl LargePages {
    pub(crate) fn new(threshold: usize) -> Self {
        Self {
            threshold,
            lock: Mutex::new(()),
            #[cfg(test)]
            waiting: None,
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

    /// `f`, under the lock when `size` is at or above the threshold.
    ///
    /// A panic in `f` poisons the lock, which guards no data, so the next
    /// large page takes it all the same rather than every one after failing.
    pub(crate) fn run<T>(&self, size: usize, f: impl FnOnce() -> T) -> T {
        if size < self.threshold {
            return f();
        }
        #[cfg(test)]
        if let Some(waiting) = &self.waiting {
            waiting.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        let _alone = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        #[cfg(test)]
        if let Some(waiting) = &self.waiting {
            waiting.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
        }
        f()
    }
}

#[cfg(test)]
mod tests;
