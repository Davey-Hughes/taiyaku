//! Admin hand placements (`chapter_placement`, migration 51): placing a chapter
//! directly into a single volume of a series by digest, overriding page
//! anchors, filename grouping, and `split` state.
//!
//! **Key convention:** `series_title` stores the standing canonical series key
//! `series.sort_title`, matching `derive`'s `GroupKey.0`, `reconcile_series`,
//! `Hands`, and `follow_directories` (not display-title overrides in
//! `series_title`).

use std::collections::HashMap;

use rusqlite::Connection;

/// A hand placement assigning a chapter digest to a single volume of a series.
#[derive(Debug, Clone, PartialEq)]
pub struct HandPlacement {
    pub chapter_sha256: String,
    /// Standing canonical series key (`series.sort_title`).
    pub series_title: String,
    pub volume: f64,
}

/// Record or overwrite the hand placement for `sha256`, targeting `(series_title, volume)`.
///
/// `series_title` must be the standing `series.sort_title` key used by
/// `derive` (`GroupKey.0` and `reconcile_series`).
///
/// # Errors
///
/// Returns an error if `volume` is not finite or SQLite refuses the write.
pub fn put(
    conn: &Connection,
    sha256: &str,
    series_title: &str,
    volume: f64,
    by: Option<i64>,
) -> Result<(), String> {
    if !volume.is_finite() {
        return Err(format!("invalid hand-placement volume {volume}"));
    }
    conn.execute(
        "INSERT INTO chapter_placement (chapter_sha256, series_title, volume, placed_by)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT (chapter_sha256) DO UPDATE SET
           series_title = excluded.series_title,
           volume = excluded.volume,
           placed_by = excluded.placed_by,
           placed_at = datetime('now')",
        rusqlite::params![sha256, series_title, volume, by],
    )
    .map(drop)
    .map_err(|e| format!("storing hand placement for chapter {sha256}: {e}"))
}

/// Name `series_title` in the hand placement for `sha256`, whose book is found
/// under that key now. Who placed it and when stay: nobody placed it again.
///
/// # Errors
///
/// Returns an error if SQLite refuses the write.
pub(crate) fn move_to(conn: &Connection, sha256: &str, series_title: &str) -> Result<(), String> {
    conn.execute(
        "UPDATE chapter_placement SET series_title = ?2 WHERE chapter_sha256 = ?1",
        [sha256, series_title],
    )
    .map(drop)
    .map_err(|e| format!("moving the hand placement for chapter {sha256}: {e}"))
}

/// Remove the hand placement for `sha256`, answering whether one existed.
///
/// # Errors
///
/// Returns an error if SQLite refuses the delete.
pub fn delete(conn: &Connection, sha256: &str) -> Result<bool, String> {
    conn.execute(
        "DELETE FROM chapter_placement WHERE chapter_sha256 = ?1",
        [sha256],
    )
    .map(|removed| removed > 0)
    .map_err(|e| format!("removing hand placement for chapter {sha256}: {e}"))
}

/// Every hand placement stored, keyed by `chapter_sha256`.
///
/// # Errors
///
/// Returns an error if SQLite refuses the read.
pub fn read_all(conn: &Connection) -> Result<HashMap<String, HandPlacement>, String> {
    conn.prepare("SELECT chapter_sha256, series_title, volume FROM chapter_placement")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                let chapter_sha256: String = r.get(0)?;
                let placement = HandPlacement {
                    chapter_sha256: chapter_sha256.clone(),
                    series_title: r.get(1)?,
                    volume: r.get(2)?,
                };
                Ok((chapter_sha256, placement))
            })?
            .collect()
        })
        .map_err(|e| format!("reading hand chapter placements: {e}"))
}

/// Every hand placement whose chapter digest is held as a member or spare of `work_id`,
/// keyed by `chapter_sha256`.
///
/// # Errors
///
/// Returns an error if SQLite refuses the read.
pub fn for_work(conn: &Connection, work_id: i64) -> Result<HashMap<String, HandPlacement>, String> {
    let failed =
        |e: rusqlite::Error| format!("reading hand chapter placements of work {work_id}: {e}");
    conn.prepare(
        "SELECT cp.chapter_sha256, cp.series_title, cp.volume
           FROM chapter_placement cp
          WHERE cp.chapter_sha256 IN (
                  SELECT m.sha256 FROM member m
                    JOIN edition e ON e.id = m.edition_id
                   WHERE e.work_id = ?1 AND m.sha256 IS NOT NULL
                  UNION
                  SELECT s.sha256 FROM spare s
                    JOIN edition e ON e.id = s.edition_id
                   WHERE e.work_id = ?1
                )",
    )
    .and_then(|mut stmt| {
        stmt.query_map([work_id], |r| {
            let chapter_sha256: String = r.get(0)?;
            let placement = HandPlacement {
                chapter_sha256: chapter_sha256.clone(),
                series_title: r.get(1)?,
                volume: r.get(2)?,
            };
            Ok((chapter_sha256, placement))
        })?
        .collect()
    })
    .map_err(failed)
}

#[cfg(test)]
mod tests;
