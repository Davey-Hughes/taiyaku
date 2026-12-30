//! Per-database, content-addressed custom cover store with ref-counted GC.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension as _, Transaction, TransactionBehavior};
use sha2::{Digest as _, Sha256};

/// Where custom cover files for `db` live: `<db>.custom-covers`.
#[must_use]
pub fn directory_for(db: &Path) -> PathBuf {
    let mut directory = db.as_os_str().to_os_string();
    directory.push(".custom-covers");
    PathBuf::from(directory)
}

/// Whether `s` is a canonical 64-character lowercase hex SHA-256 digest.
#[must_use]
pub fn is_valid_sha256(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn validate_sha256(sha256: &str) -> Result<(), String> {
    if !is_valid_sha256(sha256) {
        return Err(format!(
            "invalid custom cover digest `{sha256}`: expected 64 lowercase hex characters"
        ));
    }
    Ok(())
}

/// Path inside `dir` for `sha256`, rejecting anything other than 64 lowercase hex characters.
///
/// # Errors
///
/// Returns an error if `sha256` fails [`is_valid_sha256`].
pub fn path_for(dir: &Path, sha256: &str) -> Result<PathBuf, String> {
    validate_sha256(sha256)?;
    Ok(dir.join(sha256))
}

/// Store `bytes` under its lowercase SHA-256 digest inside `dir` atomically, deduplicating if present.
///
/// # Errors
///
/// Returns an error if `dir` cannot be created or if staging, syncing, or renaming the file fails.
pub fn write_bytes(dir: &Path, bytes: &[u8]) -> Result<String, String> {
    write_bytes_with_sync(dir, bytes, taiyaku_read::atomic::sync_directory_of)
}

fn write_bytes_with_sync(
    dir: &Path,
    bytes: &[u8],
    mut sync_directory_of: impl FnMut(&Path) -> std::io::Result<()>,
) -> Result<String, String> {
    let digest = Sha256::digest(bytes);
    let mut sha256 = String::with_capacity(64);
    for byte in digest {
        let _ = write!(sha256, "{byte:02x}");
    }
    std::fs::create_dir_all(dir).map_err(|e| format!("creating {}: {e}", dir.display()))?;
    let target = path_for(dir, &sha256)?;
    match std::fs::symlink_metadata(&target) {
        Ok(meta) if meta.is_file() => {
            // The original write may have renamed the file but failed its sync.
            sync_directory_of(&target)
                .map_err(|e| format!("syncing the directory of {}: {e}", target.display()))?;
        }
        Ok(_) => {
            return Err(format!(
                "{}: exists and is not a regular file",
                target.display()
            ));
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            taiyaku_read::atomic::write(&target, bytes, "cover")?;
        }
        Err(e) => return Err(format!("checking {}: {e}", target.display())),
    }
    // The cover directory's own entry must survive before SQLite names the blob,
    // even when reusing a file from a publication whose parent sync failed.
    sync_directory_of(dir)
        .map_err(|e| format!("syncing the parent directory of {}: {e}", dir.display()))?;
    Ok(sha256)
}

/// Read the raw bytes stored for `sha256` under `dir`, returning `Ok(None)` when absent.
///
/// # Errors
///
/// Returns an error if `sha256` is invalid or reading the file fails.
pub fn read_bytes(dir: &Path, sha256: &str) -> Result<Option<Vec<u8>>, String> {
    let path = path_for(dir, sha256)?;
    match std::fs::read(&path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("reading {}: {e}", path.display())),
    }
}

/// Whether any `series`, `work`, or `edition` row references `sha256`.
///
/// # Errors
///
/// Returns an error if SQLite refuses the query.
pub fn is_referenced(conn: &Connection, sha256: &str) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM series WHERE custom_cover_sha256 = ?1)
             OR EXISTS (SELECT 1 FROM work WHERE custom_cover_sha256 = ?1)
             OR EXISTS (SELECT 1 FROM edition WHERE custom_cover_sha256 = ?1)
             OR EXISTS (SELECT 1 FROM work, json_each(work.issue_put_away) e
                         WHERE e.value ->> 'cover' = ?1)",
        [sha256],
        |row| row.get(0),
    )
    .map_err(|e| format!("checking references to custom cover `{sha256}`: {e}"))
}

/// Delete `dir/<sha256>` when no row in `series`, `work`, or `edition` still references it.
///
/// Call after committing the reference change. An immediate transaction keeps
/// publishers from reusing the file between the reference check and unlink.
///
/// Returns `Ok(true)` if the file was removed, or `Ok(false)` if still referenced or absent.
///
/// # Errors
///
/// Returns an error if `sha256` is invalid, SQLite refuses the transaction or
/// query, or unlinking fails.
pub fn gc_if_unreferenced(conn: &Connection, dir: &Path, sha256: &str) -> Result<bool, String> {
    let path = path_for(dir, sha256)?;
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)
        .map_err(|e| format!("starting custom cover collection: {e}"))?;
    if is_referenced(&tx, sha256)? {
        return Ok(false);
    }
    let removed = match std::fs::remove_file(&path) {
        Ok(()) => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(e) => return Err(format!("removing {}: {e}", path.display())),
    };
    tx.commit()
        .map_err(|e| format!("committing custom cover collection: {e}"))?;
    Ok(removed)
}

#[expect(
    clippy::option_option,
    reason = "distinguishes a missing target (None) from a present target whose previous custom cover was unset (Some(None))"
)]
fn swap_cover(
    conn: &Connection,
    label: &'static str,
    sha256: Option<&str>,
    read_prev: impl FnOnce(&Connection) -> rusqlite::Result<Option<(i64, Option<String>)>>,
    write_next: impl FnOnce(&Connection, i64, Option<&str>) -> rusqlite::Result<usize>,
) -> Result<Option<Option<String>>, String> {
    if let Some(digest) = sha256 {
        validate_sha256(digest)?;
    }
    let tx = crate::Nested::open(conn, label)
        .map_err(|e| format!("starting `{label}` transaction: {e}"))?;
    let Some((id, prev)) = read_prev(&tx).map_err(|e| format!("{label}: reading target: {e}"))?
    else {
        return Ok(None);
    };
    write_next(&tx, id, sha256).map_err(|e| format!("{label}: updating target: {e}"))?;
    tx.commit()
        .map_err(|e| format!("committing `{label}` transaction: {e}"))?;
    Ok(Some(prev))
}

/// Set or clear `series.custom_cover_sha256` for `series_id`, returning `None` if missing or the previous digest.
///
/// # Errors
///
/// Returns an error if `sha256` is invalid or SQLite refuses the transaction.
pub fn set_series_cover(
    conn: &Connection,
    series_id: i64,
    sha256: Option<&str>,
) -> Result<Option<Option<String>>, String> {
    swap_cover(
        conn,
        "set_series_cover",
        sha256,
        |tx| {
            tx.query_row(
                "SELECT id, custom_cover_sha256 FROM series WHERE id = ?1",
                [series_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
        },
        |tx, id, next| {
            tx.execute(
                "UPDATE series SET custom_cover_sha256 = ?1 WHERE id = ?2",
                rusqlite::params![next, id],
            )
        },
    )
}

/// Set or clear `work.custom_cover_sha256` for `slug`, returning `None` if missing or the previous digest.
///
/// # Errors
///
/// Returns an error if `sha256` is invalid or SQLite refuses the transaction.
pub fn set_work_cover(
    conn: &Connection,
    slug: &str,
    sha256: Option<&str>,
) -> Result<Option<Option<String>>, String> {
    swap_cover(
        conn,
        "set_work_cover",
        sha256,
        |tx| {
            tx.query_row(
                "SELECT id, custom_cover_sha256 FROM work WHERE slug = ?1",
                [slug],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
        },
        |tx, id, next| {
            tx.execute(
                "UPDATE work SET custom_cover_sha256 = ?1 WHERE id = ?2",
                rusqlite::params![next, id],
            )
        },
    )
}

/// Set or clear `edition.custom_cover_sha256` for `(slug, edition_key)`, returning `None` if missing or the previous digest.
///
/// # Errors
///
/// Returns an error if `sha256` is invalid or SQLite refuses the transaction.
pub fn set_edition_cover(
    conn: &Connection,
    slug: &str,
    edition_key: &str,
    sha256: Option<&str>,
) -> Result<Option<Option<String>>, String> {
    swap_cover(
        conn,
        "set_edition_cover",
        sha256,
        |tx| {
            tx.query_row(
                "SELECT edition.id, edition.custom_cover_sha256
                   FROM edition JOIN work ON work.id = edition.work_id
                  WHERE work.slug = ?1 AND edition.key = ?2",
                rusqlite::params![slug, edition_key],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
        },
        |tx, id, next| {
            tx.execute(
                "UPDATE edition SET custom_cover_sha256 = ?1 WHERE id = ?2",
                rusqlite::params![next, id],
            )
        },
    )
}

#[cfg(test)]
mod tests;
