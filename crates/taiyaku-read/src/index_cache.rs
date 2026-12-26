use std::collections::{HashMap, VecDeque};
use std::fs::{self, File};
use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::SystemTime;

use crate::LeftOut;

const DEFAULT_INDEX_CAPACITY: usize = 128;
const MAX_POOLED_HANDLES: usize = 32;
const MAX_HANDLES_PER_ARCHIVE: usize = 2;

#[cfg(any(test, feature = "test-support"))]
mod test_support;

/// The filesystem identity and change times of an opened archive.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct FileStamp {
    len: u64,
    modified: Option<SystemTime>,
    #[cfg(unix)]
    ino: u64,
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    changed: (i64, i64),
}

impl FileStamp {
    /// The file's size in bytes when it was stamped.
    #[cfg(pdf)]
    pub(crate) fn len(&self) -> u64 {
        self.len
    }

    /// The stamp as bytes, which [`FileStamp::from_bytes`] reads back: how
    /// the server names to a PDF helper the file it means.
    #[cfg(pdf)]
    pub(crate) fn to_bytes(self) -> Vec<u8> {
        use std::time::{Duration, UNIX_EPOCH};
        let (when, since) = match self.modified.map(|time| time.duration_since(UNIX_EPOCH)) {
            None => (0, Duration::ZERO),
            Some(Ok(after)) => (1, after),
            Some(Err(before)) => (2, before.duration()),
        };
        let mut bytes = Vec::new();
        bytes.extend(self.len.to_le_bytes());
        bytes.push(when);
        bytes.extend(since.as_secs().to_le_bytes());
        bytes.extend(since.subsec_nanos().to_le_bytes());
        #[cfg(unix)]
        {
            bytes.extend(self.ino.to_le_bytes());
            bytes.extend(self.dev.to_le_bytes());
            bytes.extend(self.changed.0.to_le_bytes());
            bytes.extend(self.changed.1.to_le_bytes());
        }
        bytes
    }

    /// The stamp [`FileStamp::to_bytes`] gave `bytes`, or `None` where they
    /// are not one.
    #[cfg(pdf)]
    pub(crate) fn from_bytes(bytes: &[u8]) -> Option<Self> {
        use std::time::{Duration, UNIX_EPOCH};
        fn next<const N: usize>(rest: &mut &[u8]) -> Option<[u8; N]> {
            let (head, tail) = rest.split_first_chunk::<N>()?;
            *rest = tail;
            Some(*head)
        }
        let mut rest = bytes;
        let len = u64::from_le_bytes(next(&mut rest)?);
        let [when] = next(&mut rest)?;
        let secs = u64::from_le_bytes(next(&mut rest)?);
        let nanos = u32::from_le_bytes(next(&mut rest)?);
        let since = (nanos < 1_000_000_000).then(|| Duration::new(secs, nanos))?;
        let modified = match when {
            0 => None,
            1 => Some(UNIX_EPOCH.checked_add(since)?),
            2 => Some(UNIX_EPOCH.checked_sub(since)?),
            _ => return None,
        };
        let stamp = Self {
            len,
            modified,
            #[cfg(unix)]
            ino: u64::from_le_bytes(next(&mut rest)?),
            #[cfg(unix)]
            dev: u64::from_le_bytes(next(&mut rest)?),
            #[cfg(unix)]
            changed: (
                i64::from_le_bytes(next(&mut rest)?),
                i64::from_le_bytes(next(&mut rest)?),
            ),
        };
        rest.is_empty().then_some(stamp)
    }

    pub(crate) fn from_metadata(meta: &fs::Metadata) -> Self {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        Self {
            len: meta.len(),
            modified: meta.modified().ok(),
            #[cfg(unix)]
            ino: meta.ino(),
            #[cfg(unix)]
            dev: meta.dev(),
            #[cfg(unix)]
            changed: (meta.ctime(), meta.ctime_nsec()),
        }
    }

    /// The stamp of the file currently named by `path`.
    ///
    /// # Errors
    ///
    /// Returns an error when the file's metadata cannot be read.
    pub fn of_path(path: &Path) -> Result<Self, String> {
        let meta = fs::metadata(path).map_err(|e| format!("{}: {e}", path.display()))?;
        Ok(Self::from_metadata(&meta))
    }

    /// The stamp of the open file, even if its path now names another file.
    ///
    /// # Errors
    ///
    /// Returns an error when the handle's metadata cannot be read.
    pub fn of_file(file: &File) -> std::io::Result<Self> {
        file.metadata().map(|meta| Self::from_metadata(&meta))
    }

    /// Whether the stamp can distinguish an equal-size replacement with the
    /// same modification time.
    #[must_use]
    pub const fn identifies_file(self) -> bool {
        cfg!(unix) && self.modified.is_some()
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) struct CacheStats {
    pub(crate) hits: usize,
    pub(crate) misses: usize,
}

/// An in-place listing change within one filesystem timestamp tick can go unnoticed.
#[derive(Debug, Clone)]
struct DirStamp {
    path: PathBuf,
    modified: Option<SystemTime>,
    #[cfg(unix)]
    ino: u64,
}

impl DirStamp {
    fn capture(path: &Path) -> Option<Self> {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        let meta = fs::metadata(path).ok()?;
        Some(Self {
            path: path.to_path_buf(),
            modified: meta.modified().ok(),
            #[cfg(unix)]
            ino: meta.ino(),
        })
    }

    fn matches(&self) -> bool {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        let Ok(meta) = fs::metadata(&self.path) else {
            return false;
        };
        let mod_ok = meta.modified().ok() == self.modified;
        #[cfg(unix)]
        {
            mod_ok && meta.ino() == self.ino
        }
        #[cfg(not(unix))]
        {
            mod_ok
        }
    }
}

#[derive(Debug)]
enum CacheEntry {
    Zip {
        stamp: FileStamp,
        entries: Arc<[(String, usize)]>,
    },
    Dir {
        /// [`LeftOut::rule`] of what the listing leaves out: an edited exclude
        /// pattern moves no directory's stamp.
        rule: Option<Arc<str>>,
        dirs: Vec<DirStamp>,
        paths: Arc<[PathBuf]>,
    },
}

#[derive(Debug)]
pub(crate) struct ArchiveIndexCache {
    capacity: usize,
    clock: u64,
    entries: HashMap<PathBuf, (CacheEntry, u64)>,
    order: VecDeque<(PathBuf, u64)>,
    stats: CacheStats,
}

impl ArchiveIndexCache {
    pub(crate) fn with_capacity(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            clock: 0,
            entries: HashMap::new(),
            order: VecDeque::new(),
            stats: CacheStats::default(),
        }
    }

    #[cfg(test)]
    pub(crate) fn stats(&self) -> CacheStats {
        self.stats
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }

    fn next_tick(&mut self) -> u64 {
        self.clock = self.clock.wrapping_add(1);
        self.clock
    }

    fn touch(&mut self, key: &Path) {
        let tick = self.next_tick();
        if let Some((_, stamp)) = self.entries.get_mut(key) {
            *stamp = tick;
            self.order.push_back((key.to_path_buf(), tick));
        }
        self.compact_order_if_needed();
    }

    fn insert(&mut self, key: PathBuf, value: CacheEntry) {
        let tick = self.next_tick();
        self.entries.insert(key.clone(), (value, tick));
        self.order.push_back((key, tick));
        while self.entries.len() > self.capacity {
            let Some((oldest, oldest_tick)) = self.order.pop_front() else {
                break;
            };
            if self
                .entries
                .get(&oldest)
                .is_some_and(|(_, current)| *current == oldest_tick)
            {
                self.entries.remove(&oldest);
            }
        }
        self.compact_order_if_needed();
    }

    fn compact_order_if_needed(&mut self) {
        if self.order.len() > self.capacity.saturating_mul(4).max(32) {
            let entries = &self.entries;
            self.order
                .retain(|(k, t)| entries.get(k).is_some_and(|(_, cur)| cur == t));
        }
    }

    /// The page listing of `zip`, the archive at `path`, filed under `stamp`.
    /// `stamp` must come from the handle `zip` reads: another file's stamp
    /// would file this file's entry numbers as that file's.
    pub(crate) fn zip_entries(
        &mut self,
        path: &Path,
        stamp: FileStamp,
        zip: &zip::ZipArchive<BufReader<File>>,
    ) -> ZipEntries {
        if let Some((CacheEntry::Zip { stamp: s, entries }, _)) = self.entries.get(path)
            && *s == stamp
        {
            let hit = Arc::clone(entries);
            self.stats.hits += 1;
            self.touch(path);
            return hit;
        }
        self.stats.misses += 1;
        let built: ZipEntries = crate::pages::page_entries_from(zip).into();
        self.insert(
            path.to_path_buf(),
            CacheEntry::Zip {
                stamp,
                entries: Arc::clone(&built),
            },
        );
        built
    }

    pub(crate) fn dir_paths(
        &mut self,
        root: &Path,
        left_out: Option<&LeftOut>,
    ) -> Result<Arc<[PathBuf]>, String> {
        let asked = left_out.map(LeftOut::rule);
        let hit = match self.entries.get(root) {
            Some((CacheEntry::Dir { rule, dirs, paths }, _))
                if rule.as_ref() == asked
                    && !dirs.is_empty()
                    && dirs.iter().all(DirStamp::matches) =>
            {
                Some(Arc::clone(paths))
            }
            _ => None,
        };
        if let Some(paths) = hit {
            self.stats.hits += 1;
            self.touch(root);
            return Ok(paths);
        }
        self.stats.misses += 1;
        let mut dirs: Vec<DirStamp> = Vec::new();
        let mut unstamped = false;
        let built: Arc<[PathBuf]> =
            crate::pages::directory_page_paths_walked(root, left_out, &mut |dir| {
                match DirStamp::capture(dir) {
                    Some(stamp) => dirs.push(stamp),
                    None => unstamped = true,
                }
            })?
            .into();
        // A directory without a stamp could change unseen, so a listing that
        // walked one is served once and not kept.
        if !unstamped {
            self.insert(
                root.to_path_buf(),
                CacheEntry::Dir {
                    rule: asked.cloned(),
                    dirs,
                    paths: Arc::clone(&built),
                },
            );
        }
        Ok(built)
    }
}

struct PooledZip {
    path: PathBuf,
    stamp: FileStamp,
    zip: zip::ZipArchive<BufReader<File>>,
    entries: Option<Arc<[(String, usize)]>>,
}

struct ZipHandlePool {
    handles: VecDeque<PooledZip>,
}

impl ZipHandlePool {
    fn new() -> Self {
        Self {
            handles: VecDeque::new(),
        }
    }

    fn checkout(&mut self, path: &Path, stamp: FileStamp) -> Option<PooledZip> {
        // Drop any stale handle for this path first so replaced files never linger.
        self.handles.retain(|h| h.path != path || h.stamp == stamp);
        let pos = self
            .handles
            .iter()
            .rposition(|h| h.path == path && h.stamp == stamp)?;
        self.handles.remove(pos)
    }

    fn checkin(&mut self, item: PooledZip) {
        self.handles
            .retain(|h| h.path != item.path || h.stamp == item.stamp);
        let count_for_path = self.handles.iter().filter(|h| h.path == item.path).count();
        if count_for_path >= MAX_HANDLES_PER_ARCHIVE {
            return;
        }
        while self.handles.len() >= MAX_POOLED_HANDLES {
            self.handles.pop_front();
        }
        self.handles.push_back(item);
    }
}

static INDEX_CACHE: LazyLock<Mutex<ArchiveIndexCache>> =
    LazyLock::new(|| Mutex::new(ArchiveIndexCache::with_capacity(DEFAULT_INDEX_CAPACITY)));

static HANDLE_POOL: LazyLock<Mutex<ZipHandlePool>> =
    LazyLock::new(|| Mutex::new(ZipHandlePool::new()));

/// [`ArchiveIndexCache::zip_entries`] in the shared cache.
pub(crate) fn zip_page_entries(
    path: &Path,
    stamp: FileStamp,
    zip: &zip::ZipArchive<BufReader<File>>,
) -> ZipEntries {
    let mut guard = INDEX_CACHE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    guard.zip_entries(path, stamp, zip)
}

pub(crate) fn dir_page_paths(
    root: &Path,
    left_out: Option<&LeftOut>,
) -> Result<Arc<[PathBuf]>, String> {
    let mut guard = INDEX_CACHE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    guard.dir_paths(root, left_out)
}

pub(crate) type ZipEntries = Arc<[(String, usize)]>;

/// A zip open on one file, the stamp taken of that file through the same
/// handle, and its page listing when one is known.
pub(crate) struct HeldZip {
    pub(crate) stamp: FileStamp,
    pub(crate) zip: zip::ZipArchive<BufReader<File>>,
    pub(crate) entries: Option<ZipEntries>,
}

/// A pooled handle on the file now at `path`, when the pool holds one.
pub(crate) fn checkout_zip(path: &Path) -> Option<HeldZip> {
    let stamp = FileStamp::of_path(path).ok()?;
    let mut pool = HANDLE_POOL
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let pooled = pool.checkout(path, stamp)?;
    Some(HeldZip {
        stamp: pooled.stamp,
        zip: pooled.zip,
        entries: pooled.entries,
    })
}

pub(crate) fn checkin_zip(
    path: PathBuf,
    stamp: FileStamp,
    zip: zip::ZipArchive<BufReader<File>>,
    entries: Option<ZipEntries>,
) {
    let mut pool = HANDLE_POOL
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    pool.checkin(PooledZip {
        path,
        stamp,
        zip,
        entries,
    });
}

#[cfg(test)]
mod tests;
