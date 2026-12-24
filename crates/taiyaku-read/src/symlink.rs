//! Telling a symlink that leads back up its own tree from any other.

use std::fs::Metadata;
use std::path::Path;

/// Which directory a path leads to, whatever links it goes through. A walk
/// that keeps the ids of the directories above it meets a loop as an id it
/// already holds.
#[cfg(unix)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirId(u64, u64);

/// Which directory a path leads to, whatever links it goes through. A walk
/// that keeps the ids of the directories above it meets a loop as an id it
/// already holds.
#[cfg(not(unix))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirId(std::path::PathBuf);

impl DirId {
    /// The directory at `path`, whose `std::fs::metadata` is `meta`.
    ///
    /// # Errors
    ///
    /// Where the system gives no file number, if `path` cannot be resolved.
    #[cfg_attr(
        unix,
        expect(
            unused_variables,
            reason = "only a system without file numbers needs the path"
        )
    )]
    pub fn of(path: &Path, meta: &Metadata) -> std::io::Result<Self> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt as _;
            Ok(Self(meta.dev(), meta.ino()))
        }
        #[cfg(not(unix))]
        {
            let _ = meta;
            Ok(Self(std::fs::canonicalize(path)?))
        }
    }
}

/// Whether the system gave up on a path for the number of links in it.
///
/// `ErrorKind::FilesystemLoop` is unstable (`io_error_more`) on MSRV 1.92.
#[must_use]
pub fn is_symlink_loop(err: &std::io::Error) -> bool {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        err.raw_os_error() == Some(40)
    }
    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "dragonfly",
    ))]
    {
        err.raw_os_error() == Some(62)
    }
    #[cfg(windows)]
    {
        err.raw_os_error() == Some(1921)
    }
    #[cfg(not(any(
        target_os = "linux",
        target_os = "android",
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "dragonfly",
        windows,
    )))]
    {
        let _ = err;
        false
    }
}
