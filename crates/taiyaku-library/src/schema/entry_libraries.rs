//! Migration 42: the address column and its index (`042_entry_libraries.sql`),
//! then each chapter entry's address. A Rust pass because the address is the
//! set of libraries reaching a directory, which [`reach`] decides from
//! nesting and the outer directory's excludes, and SQL cannot call it. Derive
//! keys an entry by the same function and the same encoder, so a backfilled
//! row stands where derive's group for those chapters looks for it.

use std::cmp::Reverse;
use std::collections::BTreeMap;

use rusqlite::Connection;

use crate::{chapter_entry, reach, scan};

/// **Each entry takes the set reaching most of its members.** A member counts
/// once, for the directory it is filed under (`member.root_id`, its primary),
/// not each directory holding a copy (`member_root`): a byte-identical chapter
/// in two libraries is one member, filed by its primary directory
/// (overlapping-libraries decision 12). A tie goes to the lowest set in id
/// order, the order derive sorts entry keys in, never the text's (`"10"` sorts
/// before `"2"`). An entry with no member stays NULL, found by its files.
pub(super) fn address_each_entry(conn: &Connection) -> Result<(), String> {
    conn.execute_batch(include_str!("042_entry_libraries.sql"))
        .map_err(|e| format!("adding the entry address: {e}"))?;
    let reaching = reach::libraries_reaching_each(&scan::roots(conn)?);
    let listing = |e: rusqlite::Error| format!("listing the chapter entries' members: {e}");
    let members: Vec<(i64, i64)> = conn
        .prepare(
            "SELECT e.work_id, m.root_id FROM work w
               JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE w.chapter_entry = 1 AND m.root_id IS NOT NULL",
        )
        .and_then(|mut statement| {
            statement
                .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect()
        })
        .map_err(listing)?;
    let mut counts: BTreeMap<i64, BTreeMap<&[i64], usize>> = BTreeMap::new();
    for (work, root) in &members {
        let set = reaching.get(root).map(Vec::as_slice).unwrap_or_default();
        *counts.entry(*work).or_default().entry(set).or_default() += 1;
    }
    for (work, sets) in counts {
        let address = (sets.into_iter())
            .min_by_key(|&(set, count)| (Reverse(count), set))
            .and_then(|(set, _)| (!set.is_empty()).then(|| chapter_entry::address(set)));
        conn.execute(
            "UPDATE work SET entry_libraries = ?1 WHERE id = ?2",
            rusqlite::params![address, work],
        )
        .map_err(|e| format!("addressing chapter entry {work}: {e}"))?;
    }
    Ok(())
}
