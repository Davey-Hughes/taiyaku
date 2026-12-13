//! The pages that stopped a helper, and the opens that failed for now, so
//! that the next request for them is refused at once rather than starting a
//! helper to fail the same way (the O862 spec's "Remembered refusals"). In
//! memory only, by path and stamp: a restart or a new stamp forgets them,
//! and what the machine may have caused is forgotten after a while too.

use std::collections::{HashMap, VecDeque};
use std::path::Path;
use std::time::{Duration, Instant};

use super::Key;
use crate::index_cache::FileStamp;

/// How many pages and failed opens are remembered at once, every file's
/// together, so that a library with many bad pages holds a bounded memory of
/// them: past it, the oldest is forgotten first.
pub(crate) const BOUND: usize = 4096;

/// How long a refusal is remembered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Lasts {
    /// Until its file changes or the server restarts: a page stopped at its
    /// time limit, or at the memory limit of a helper that had taken no job
    /// before, which the page itself is the cause of.
    UntilChanged,
    /// Until the limits' `forget_after` has passed: the machine may have
    /// been the cause, and may not be the next time.
    AWhile,
}

/// One thing remembered of a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Memory {
    /// Page `index`, from 0, stopped a helper.
    Page(usize),
    /// The file did not open, for a cause a later try may not meet.
    Open,
}

/// A refusal, with when it was remembered and for how long.
#[derive(Debug)]
struct Memo {
    sentence: String,
    at: Instant,
    lasts: Lasts,
}

impl Memo {
    fn new(sentence: String, lasts: Lasts) -> Self {
        Self {
            sentence,
            at: Instant::now(),
            lasts,
        }
    }

    /// Whether it is forgotten by now, things that last a while being
    /// forgotten `forget_after` once they were remembered.
    fn faded(&self, forget_after: Duration) -> bool {
        self.lasts == Lasts::AWhile && self.at.elapsed() >= forget_after
    }
}

/// What is remembered of one file.
#[derive(Debug, Default)]
struct Refused {
    /// The page count the helper that a remembered page stopped had given.
    count: Option<usize>,
    pages: HashMap<usize, Memo>,
    open: Option<Memo>,
}

/// The refusals remembered, each with the sentence it was refused with.
#[derive(Debug)]
pub(crate) struct Remembered {
    bound: usize,
    files: HashMap<Key, Refused>,
    /// Every page and open remembered, the oldest first.
    order: VecDeque<(Key, Memory)>,
}

impl Remembered {
    /// Remembers at most `bound` pages and opens.
    pub(crate) fn new(bound: usize) -> Self {
        Self {
            bound,
            files: HashMap::new(),
            order: VecDeque::new(),
        }
    }

    /// The refusal of page `index`, from 0, of the file at `path` stamped
    /// `stamp`, if it stopped a helper and is not forgotten by now, with
    /// `forget_after` the limits'. One forgotten is let go.
    pub(crate) fn page(
        &mut self,
        path: &Path,
        stamp: FileStamp,
        index: usize,
        forget_after: Duration,
    ) -> Option<String> {
        let key = (path.to_path_buf(), stamp);
        let memo = self.files.get(&key)?.pages.get(&index)?;
        if !memo.faded(forget_after) {
            return Some(memo.sentence.clone());
        }
        self.forget(&key, Memory::Page(index));
        None
    }

    /// Remembers that page `index`, from 0, of the file at `path` stamped
    /// `stamp`, whose helper counted `count` pages, stopped that helper and
    /// was refused with `sentence`, for as long as `lasts` says.
    pub(crate) fn remember_page(
        &mut self,
        path: &Path,
        stamp: FileStamp,
        index: usize,
        count: usize,
        sentence: String,
        lasts: Lasts,
    ) {
        let key = (path.to_path_buf(), stamp);
        let file = self.files.entry(key.clone()).or_default();
        file.count = Some(count);
        let again = file
            .pages
            .insert(index, Memo::new(sentence, lasts))
            .is_some();
        self.remembered(key, Memory::Page(index), again);
    }

    /// The page count of the file at `path` stamped `stamp`, where a page
    /// of it is remembered.
    pub(crate) fn count(&self, path: &Path, stamp: FileStamp) -> Option<usize> {
        self.files.get(&(path.to_path_buf(), stamp))?.count
    }

    /// The refusal of the file at `path` stamped `stamp`, if it failed to
    /// open for a cause a later try may not meet and is not forgotten by
    /// now, with `forget_after` the limits'. One forgotten is let go.
    pub(crate) fn open(
        &mut self,
        path: &Path,
        stamp: FileStamp,
        forget_after: Duration,
    ) -> Option<String> {
        let key = (path.to_path_buf(), stamp);
        let memo = self.files.get(&key)?.open.as_ref()?;
        if !memo.faded(forget_after) {
            return Some(memo.sentence.clone());
        }
        self.forget(&key, Memory::Open);
        None
    }

    /// Remembers, for a while, that the file at `path` stamped `stamp`
    /// failed to open, refused with `sentence`.
    pub(crate) fn remember_open(&mut self, path: &Path, stamp: FileStamp, sentence: String) {
        let key = (path.to_path_buf(), stamp);
        let file = self.files.entry(key.clone()).or_default();
        let again = file
            .open
            .replace(Memo::new(sentence, Lasts::AWhile))
            .is_some();
        self.remembered(key, Memory::Open, again);
    }

    /// Forgets that the file at `path` stamped `stamp` failed to open.
    pub(crate) fn forget_open(&mut self, path: &Path, stamp: FileStamp) {
        let key = (path.to_path_buf(), stamp);
        if self.files.get(&key).is_some_and(|file| file.open.is_some()) {
            self.forget(&key, Memory::Open);
        }
    }

    /// Puts `memory` of `key`'s file last in the order, as the newest,
    /// taking it from where it was if it was `again` remembered; then
    /// forgets the oldest past the bound.
    fn remembered(&mut self, key: Key, memory: Memory, again: bool) {
        if again {
            self.unorder(&key, memory);
        }
        self.order.push_back((key, memory));
        while self.order.len() > self.bound {
            let Some((key, memory)) = self.order.pop_front() else {
                break;
            };
            self.let_go(&key, memory);
        }
    }

    /// Forgets `memory` of `key`'s file, which is remembered.
    fn forget(&mut self, key: &Key, memory: Memory) {
        self.unorder(key, memory);
        self.let_go(key, memory);
    }

    fn unorder(&mut self, key: &Key, memory: Memory) {
        self.order
            .retain(|(held, kept)| !(held == key && *kept == memory));
    }

    /// Takes `memory` out of `key`'s file, and lets go of the file once
    /// nothing of it is remembered, its count with it.
    fn let_go(&mut self, key: &Key, memory: Memory) {
        let Some(file) = self.files.get_mut(key) else {
            return;
        };
        match memory {
            Memory::Page(index) => {
                file.pages.remove(&index);
            }
            Memory::Open => file.open = None,
        }
        if file.pages.is_empty() && file.open.is_none() {
            self.files.remove(key);
        }
    }
}
