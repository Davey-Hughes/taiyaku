//! What a directory of page images holds that is no part of its book.

use std::path::Path;
use std::sync::Arc;

/// The entries a library directory's walk passes over, for a reader of a book
/// that is a directory of images: the scan counts the book without them, so a
/// reader that took them in would number its pages differently (O987).
///
/// This crate knows no exclude patterns, so whoever holds them answers for each
/// entry met, the outermost first; nothing under a covered directory is asked
/// about, as nothing there is walked.
#[derive(Clone)]
pub struct LeftOut {
    rule: Arc<str>,
    covers: Arc<Covers>,
}

type Covers = dyn Fn(&Path, bool) -> bool + Send + Sync;

impl LeftOut {
    /// `covers` is asked with an entry's path and whether it is a directory.
    /// `rule` stands for it wherever two are compared, a kept page listing
    /// among them, so it must differ wherever their answers can.
    pub fn new(
        rule: impl Into<Arc<str>>,
        covers: impl Fn(&Path, bool) -> bool + Send + Sync + 'static,
    ) -> Self {
        Self {
            rule: rule.into(),
            covers: Arc::new(covers),
        }
    }

    /// The `rule` it was made with.
    #[must_use]
    pub fn rule(&self) -> &Arc<str> {
        &self.rule
    }

    pub(crate) fn covers(&self, path: &Path, is_dir: bool) -> bool {
        (self.covers)(path, is_dir)
    }
}

impl std::fmt::Debug for LeftOut {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("LeftOut").field(&self.rule).finish()
    }
}

impl PartialEq for LeftOut {
    fn eq(&self, other: &Self) -> bool {
        self.rule == other.rule
    }
}

impl Eq for LeftOut {}

/// A member's path, and what a directory there holds that is not its book's.
///
/// A plain path converts into one that leaves nothing out, which is right only
/// where no library directory holds the member, as on the command line.
#[derive(Debug, Clone, Copy)]
pub struct MemberAt<'a> {
    pub path: &'a Path,
    pub left_out: Option<&'a LeftOut>,
}

impl<'a> MemberAt<'a> {
    #[must_use]
    pub fn new(path: &'a Path, left_out: Option<&'a LeftOut>) -> Self {
        Self { path, left_out }
    }
}

impl<'a, P: AsRef<Path> + ?Sized> From<&'a P> for MemberAt<'a> {
    fn from(path: &'a P) -> Self {
        Self::new(path.as_ref(), None)
    }
}
