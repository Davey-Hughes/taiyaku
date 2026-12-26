use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File};
use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard, PoisonError};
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
    /// How often a look waited for another's walk of its directory.
    pub(crate) waits: usize,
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
        dirs: Arc<[DirStamp]>,
        paths: Arc<[PathBuf]>,
    },
}

/// A directory's listing as it is filed: the stamps of the directories it
/// walked, and its pages' paths.
type FiledDir = (Arc<[DirStamp]>, Arc<[PathBuf]>);

/// What a walk is known by: its directory, and [`LeftOut::rule`] of what it
/// leaves out, since its listing answers only a look under the same rule.
type WalkKey = (PathBuf, Option<Arc<str>>);

/// The listings filed, behind a lock of their own, taken for each look and
/// each filing and let go between them: a listing is checked against the
/// filesystem and built with the lock free, since every archive and directory
/// read by any thread comes through the one shared cache, and a directory on
/// a slow share would hold them all for the length of its walk. Looks share a
/// directory's walk ([`ArchiveIndexCache::dir_hit_or_walk`]). An archive's
/// listing is read from a handle its caller has open, which is cheap, so two
/// threads that miss one each build it, and the later is filed.
#[derive(Debug)]
pub(crate) struct ArchiveIndexCache {
    filed: Mutex<Filed>,
    /// Told each time a walk ends, whatever came of it.
    walk_ended: Condvar,
}

#[derive(Debug)]
struct Filed {
    capacity: usize,
    clock: u64,
    entries: HashMap<PathBuf, (CacheEntry, u64)>,
    order: VecDeque<(PathBuf, u64)>,
    /// The walks under way, each by the look that put it here.
    walking: HashSet<WalkKey>,
    stats: CacheStats,
}

/// A walk's place in [`Filed::walking`], given up when the walk ends by any
/// way out, an error or a panic among them: a place left behind would hold
/// every later look at the directory for good.
struct Walking<'a> {
    cache: &'a ArchiveIndexCache,
    key: WalkKey,
}

impl Drop for Walking<'_> {
    fn drop(&mut self) {
        self.cache.filed().walking.remove(&self.key);
        self.cache.walk_ended.notify_all();
    }
}

impl ArchiveIndexCache {
    pub(crate) fn with_capacity(capacity: usize) -> Self {
        Self {
            filed: Mutex::new(Filed {
                capacity: capacity.max(1),
                clock: 0,
                entries: HashMap::new(),
                order: VecDeque::new(),
                walking: HashSet::new(),
                stats: CacheStats::default(),
            }),
            walk_ended: Condvar::new(),
        }
    }

    fn filed(&self) -> MutexGuard<'_, Filed> {
        self.filed.lock().unwrap_or_else(PoisonError::into_inner)
    }

    #[cfg(test)]
    pub(crate) fn stats(&self) -> CacheStats {
        self.filed().stats
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.filed().entries.len()
    }
}

impl Filed {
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

    /// The listing filed for the archive at `path` under `stamp`, made the
    /// most recently used and counted a hit; a miss is counted where none is.
    fn zip_hit(&mut self, path: &Path, stamp: FileStamp) -> Option<ZipEntries> {
        if let Some((CacheEntry::Zip { stamp: s, entries }, _)) = self.entries.get(path)
            && *s == stamp
        {
            let hit = Arc::clone(entries);
            self.stats.hits += 1;
            self.touch(path);
            return Some(hit);
        }
        self.stats.misses += 1;
        None
    }

    /// The listing filed for the directory `root` under `asked` and the stamps
    /// of the directories it walked, for its caller to check with the lock let
    /// go.
    fn dir_filed(&self, root: &Path, asked: Option<&Arc<str>>) -> Option<FiledDir> {
        match self.entries.get(root) {
            Some((CacheEntry::Dir { rule, dirs, paths }, _))
                if rule.as_ref() == asked && !dirs.is_empty() =>
            {
                Some((Arc::clone(dirs), Arc::clone(paths)))
            }
            _ => None,
        }
    }
}

impl ArchiveIndexCache {
    /// The page listing of `zip`, the archive at `path`, filed under `stamp`.
    /// `stamp` must come from the handle `zip` reads: another file's stamp
    /// would file this file's entry numbers as that file's.
    pub(crate) fn zip_entries(
        &self,
        path: &Path,
        stamp: FileStamp,
        zip: &zip::ZipArchive<BufReader<File>>,
    ) -> ZipEntries {
        self.zip_entries_built(path, stamp, || crate::pages::page_entries_from(zip).into())
    }

    /// [`Self::zip_entries`], its listing built by `list` on a miss.
    fn zip_entries_built(
        &self,
        path: &Path,
        stamp: FileStamp,
        list: impl FnOnce() -> ZipEntries,
    ) -> ZipEntries {
        let hit = self.filed().zip_hit(path, stamp);
        if let Some(hit) = hit {
            return hit;
        }
        let built = list();
        self.filed().insert(
            path.to_path_buf(),
            CacheEntry::Zip {
                stamp,
                entries: Arc::clone(&built),
            },
        );
        built
    }

    pub(crate) fn dir_paths(
        &self,
        root: &Path,
        left_out: Option<&LeftOut>,
    ) -> Result<Arc<[PathBuf]>, String> {
        self.dir_paths_walked(root, left_out.map(LeftOut::rule), |root, on_dir| {
            crate::pages::directory_page_paths_walked(root, left_out, on_dir)
        })
    }

    /// [`Self::dir_paths`], its listing walked by `walk` on a miss and kept as
    /// the one under `rule`. `walk` must not look for `root` under `rule` in
    /// this cache, since that look would wait for it.
    fn dir_paths_walked(
        &self,
        root: &Path,
        rule: Option<&Arc<str>>,
        walk: impl FnOnce(&Path, &mut dyn FnMut(&Path)) -> Result<Vec<PathBuf>, String>,
    ) -> Result<Arc<[PathBuf]>, String> {
        let _walking = match self.dir_hit_or_walk(root, rule) {
            Ok(hit) => return Ok(hit),
            Err(walking) => walking,
        };
        let mut dirs: Vec<DirStamp> = Vec::new();
        let mut unstamped = false;
        let built: Arc<[PathBuf]> = walk(root, &mut |dir| match DirStamp::capture(dir) {
            Some(stamp) => dirs.push(stamp),
            None => unstamped = true,
        })?
        .into();
        // A directory without a stamp could change unseen, so a listing that
        // walked one is served once and not kept.
        if !unstamped {
            // The stamps were taken before the listing was read, so where a
            // change has made it old meanwhile the next look builds it again.
            self.filed().insert(
                root.to_path_buf(),
                CacheEntry::Dir {
                    rule: rule.cloned(),
                    dirs: dirs.into(),
                    paths: Arc::clone(&built),
                },
            );
        }
        Ok(built)
    }

    /// The listing filed for the directory `root` under `rule`, or the right to
    /// walk it, no other look walking it under that rule until that is dropped:
    /// a page of covers asks for one directory many times at once, and a walk is
    /// slow on a share. A look that meets such a walk waits for it, looks again,
    /// and walks next if it finds no listing it can use. A good listing waits
    /// for nothing, nor does any look for another directory's walk, or for one
    /// under another rule.
    fn dir_hit_or_walk(
        &self,
        root: &Path,
        rule: Option<&Arc<str>>,
    ) -> Result<Arc<[PathBuf]>, Walking<'_>> {
        let key: WalkKey = (root.to_path_buf(), rule.cloned());
        // The listing this look has found old, known again by its stamps'
        // address. Held, so that no newer listing can be given the same one.
        let mut old: Option<Arc<[DirStamp]>> = None;
        let mut filed = self.filed();
        loop {
            if let Some((dirs, paths)) = filed.dir_filed(root, rule)
                && !old.as_ref().is_some_and(|old| Arc::ptr_eq(old, &dirs))
            {
                // One `stat` for each directory the listing walked, the lock
                // free.
                drop(filed);
                let good = dirs.iter().all(DirStamp::matches);
                filed = self.filed();
                if good {
                    filed.stats.hits += 1;
                    filed.touch(root);
                    return Ok(paths);
                }
                // Looked for again before a walk, since one may have ended
                // and filed another while the lock was free.
                old = Some(dirs);
            } else if filed.walking.contains(&key) {
                filed.stats.waits += 1;
                filed = self
                    .walk_ended
                    .wait_while(filed, |filed| filed.walking.contains(&key))
                    .unwrap_or_else(PoisonError::into_inner);
            } else {
                filed.stats.misses += 1;
                filed.walking.insert(key.clone());
                return Err(Walking { cache: self, key });
            }
        }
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

static INDEX_CACHE: LazyLock<ArchiveIndexCache> =
    LazyLock::new(|| ArchiveIndexCache::with_capacity(DEFAULT_INDEX_CAPACITY));

static HANDLE_POOL: LazyLock<Mutex<ZipHandlePool>> =
    LazyLock::new(|| Mutex::new(ZipHandlePool::new()));

/// [`ArchiveIndexCache::zip_entries`] in the shared cache.
pub(crate) fn zip_page_entries(
    path: &Path,
    stamp: FileStamp,
    zip: &zip::ZipArchive<BufReader<File>>,
) -> ZipEntries {
    INDEX_CACHE.zip_entries(path, stamp, zip)
}

pub(crate) fn dir_page_paths(
    root: &Path,
    left_out: Option<&LeftOut>,
) -> Result<Arc<[PathBuf]>, String> {
    INDEX_CACHE.dir_paths(root, left_out)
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
    let mut pool = HANDLE_POOL.lock().unwrap_or_else(PoisonError::into_inner);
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
    let mut pool = HANDLE_POOL.lock().unwrap_or_else(PoisonError::into_inner);
    pool.checkin(PooledZip {
        path,
        stamp,
        zip,
        entries,
    });
}

#[cfg(test)]
mod tests;
