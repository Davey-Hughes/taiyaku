//! Resolve and write a manual mark in the same listing and reader scope as its selection.

use std::{
    collections::{BTreeMap, HashSet},
    fmt,
};

use rusqlite::{Connection, Transaction, params};
use serde::{Deserialize, de};

use crate::account::{self, Access};
use crate::browse::{self, MARK_BATCH, OpeningEdition, Scope, WorkIdentity};
use crate::finished::{self, ManualEnd, ManualProof};
use crate::saves::SaveId;
use crate::state::{self, Arrival, Numbering, ProgressOrder};
use crate::{EndObservation, Progress};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Selection {
    pub works: Vec<i64>,
    pub series: Vec<i64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Read,
    Unread,
}

#[derive(Debug, PartialEq, Eq)]
pub enum MarkError {
    Invalid,
    Changed,
    Store(String),
}

/// One work as last observed by a client making a checked mark. An explicit
/// null clear id means the client saw no prior mark-as-unread clear.
#[derive(Debug, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Expected {
    pub work: i64,
    pub slug: String,
    #[serde(deserialize_with = "Option::deserialize")]
    pub cleared: Option<SaveId>,
    #[serde(deserialize_with = "unique_saves")]
    pub saves: BTreeMap<String, SaveId>,
}

fn unique_saves<'de, D: de::Deserializer<'de>>(
    deserializer: D,
) -> Result<BTreeMap<String, SaveId>, D::Error> {
    struct UniqueSaves;

    impl<'de> de::Visitor<'de> for UniqueSaves {
        type Value = BTreeMap<String, SaveId>;

        fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
            formatter.write_str("a map of edition names to save IDs with no repeated names")
        }

        fn visit_map<A: de::MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut saves = BTreeMap::new();
            while let Some((edition, save)) = map.next_entry()? {
                if saves.insert(edition, save).is_some() {
                    return Err(de::Error::custom("duplicate edition name in saves"));
                }
            }
            Ok(saves)
        }
    }

    deserializer.deserialize_map(UniqueSaves)
}

#[derive(Debug, PartialEq, Eq)]
pub struct Prepared {
    user: i64,
    scope: Scope,
    selection: Selection,
    action: Action,
    targets: Vec<Target>,
    books: Vec<BookInput>,
    expected: Option<Vec<Expected>>,
}

/// Scan facts needed to verify one EPUB ending against the file itself.
#[derive(Debug, PartialEq, Eq)]
pub struct BookInput {
    pub work: i64,
    pub edition: String,
    pub path: String,
    pub digest: String,
    pub block_count: u32,
    pub revision: String,
}

impl Prepared {
    /// EPUB inputs in work order. These are candidates for file verification.
    #[must_use]
    pub fn books(&self) -> &[BookInput] {
        &self.books
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Target {
    work: i64,
    identity: WorkIdentity,
    read: Option<ReadTarget>,
}

#[derive(Debug, PartialEq, Eq)]
struct ReadTarget {
    edition: OpeningEdition,
    end: ManualEnd,
}

/// Resolve the selection and any required end candidates in one read snapshot.
///
/// # Errors
///
/// Returns `Invalid` for an empty selection or nonpositive IDs, `Changed` for
/// a selection that is no longer usable, and `Store` for database errors.
pub fn prepare(
    conn: &Connection,
    user: i64,
    scope: impl Into<Scope>,
    selection: &Selection,
    action: Action,
) -> Result<Prepared, MarkError> {
    let _snapshot = crate::one_snapshot(conn)
        .map_err(|e| MarkError::Store(format!("starting a read of the mark selection: {e}")))?;
    resolve(conn, user, scope.into(), selection, action, None)
}

/// Prepare a mark conditional on a complete progress snapshot for each work.
/// The comparison happens inside [`apply`], after any time spent checking files.
///
/// # Errors
///
/// As [`prepare`]. Also returns [`MarkError::Invalid`] for series, duplicates,
/// or a missing or extra expectation.
pub fn prepare_checked(
    conn: &Connection,
    user: i64,
    scope: impl Into<Scope>,
    selection: &Selection,
    action: Action,
    expected: Vec<Expected>,
) -> Result<Prepared, MarkError> {
    let mut works: HashSet<_> = selection.works.iter().copied().collect();
    if !selection.series.is_empty()
        || selection.works.len() != works.len()
        || expected.len() != works.len()
        || expected.iter().any(|e| !works.remove(&e.work))
    {
        return Err(MarkError::Invalid);
    }
    let mut prepared = prepare(conn, user, scope, selection, action)?;
    prepared.expected = Some(expected);
    Ok(prepared)
}

/// Check every saved edition, including any the reader might no longer see.
/// A missing id has no safe value to compare. The join distinguishes an
/// empty work from a changed slug or clear, in one indexed query per work.
fn matches_snapshot(
    tx: &Transaction<'_>,
    user: i64,
    expected: &[Expected],
) -> rusqlite::Result<bool> {
    let mut query = tx.prepare(
        "SELECT p.edition, p.save_id FROM work w
           LEFT JOIN progress_clear c ON c.user_id = ?1 AND c.work_id = w.id
           LEFT JOIN progress p ON p.user_id = ?1 AND p.work_id = w.id
          WHERE w.id = ?2 AND w.slug = ?3 AND c.clear_id IS ?4",
    )?;
    for item in expected {
        let clear = item.cleared.as_ref().map(SaveId::as_str);
        let mut rows = query.query(params![user, item.work, item.slug, clear])?;
        let mut found = false;
        let mut count = 0;
        while let Some(row) = rows.next()? {
            found = true;
            if let Some(edition) = row.get::<_, Option<String>>(0)? {
                let Some(save) = row.get::<_, Option<String>>(1)? else {
                    return Ok(false);
                };
                if item.saves.get(&edition).map(SaveId::as_str) != Some(save.as_str()) {
                    return Ok(false);
                }
                count += 1;
            }
        }
        if !found || count != item.saves.len() {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Apply the prepared mark in one transaction. A newer committed arrival
/// skips a work for ordinary marks and refuses the entire batch for checked
/// marks. `verify` checks already prepared EPUB evidence against
/// the given scan facts; it must not open or decode files under the write lock.
/// Returns the shared clear id written to `progress_clear` when
/// [`Action::Unread`] updates at least one target work, or `None` otherwise.
///
/// # Errors
///
/// Returns `Changed` if a remaining selection or end changed or an EPUB
/// cannot be verified, and `Store` if the write fails or cannot become newest.
pub fn apply(
    conn: &Connection,
    order: &ProgressOrder,
    arrival: Arrival,
    prepared: &Prepared,
    verify: impl Fn(&BookInput) -> bool,
) -> Result<Option<String>, MarkError> {
    let user = prepared.user;
    let held = order
        .begin(conn)
        .map_err(|e| MarkError::Store(format!("starting a mark write for user {user}: {e}")))?;
    let skip: HashSet<_> = prepared
        .targets
        .iter()
        .map(|target| target.work)
        .filter(|&work| held.superseded(user, work, arrival))
        .collect();
    if prepared.expected.is_some() && !skip.is_empty() {
        return Err(MarkError::Changed);
    }
    if skip.len() == prepared.targets.len() {
        return Ok(None);
    }

    let current = resolve(
        &held.tx,
        user,
        prepared.scope,
        &prepared.selection,
        prepared.action,
        Some(&skip),
    )?;
    let expected = prepared
        .targets
        .iter()
        .filter(|target| !skip.contains(&target.work));
    if !current.targets.iter().eq(expected)
        || !prepared
            .books
            .iter()
            .filter(|book| !skip.contains(&book.work))
            .all(verify)
    {
        return Err(MarkError::Changed);
    }

    if let Some(snapshot) = &prepared.expected
        && !matches_snapshot(&held.tx, user, snapshot).map_err(|e| {
            MarkError::Store(format!("checking saved positions for user {user}: {e}"))
        })?
    {
        return Err(MarkError::Changed);
    }

    let clear_id = if prepared.action == Action::Unread && !current.targets.is_empty() {
        Some(
            held.tx
                .query_row(&format!("SELECT {}", state::RANDOM_SAVE_ID), [], |row| {
                    row.get::<_, String>(0)
                })
                .map_err(|e| MarkError::Store(format!("generating a clear id: {e}")))?,
        )
    } else {
        None
    };

    for target in &current.targets {
        write_target(&held.tx, user, target, clear_id.as_deref())?;
    }
    held.commit(
        user,
        arrival,
        current.targets.iter().map(|target| target.work),
    )
    .map_err(|e| MarkError::Store(format!("committing a mark for user {user}: {e}")))?;
    Ok(clear_id)
}

fn write_target(
    tx: &Transaction<'_>,
    user: i64,
    target: &Target,
    clear_id: Option<&str>,
) -> Result<(), MarkError> {
    let work = target.work;
    let Some(read) = &target.read else {
        tx.execute(
            "DELETE FROM progress WHERE user_id = ?1 AND work_id = ?2",
            params![user, work],
        )
        .map_err(|e| {
            MarkError::Store(format!(
                "clearing progress for work {work}, user {user}: {e}"
            ))
        })?;
        // Record the tombstone even when no progress row existed so offline
        // reads on another device cannot undo the mark.
        let clear_id =
            clear_id.ok_or_else(|| MarkError::Store("missing clear id for unread mark".into()))?;
        tx.execute(
            "INSERT INTO progress_clear (user_id, work_id, clear_id)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(user_id, work_id) DO UPDATE SET clear_id = excluded.clear_id",
            params![user, work, clear_id],
        )
        .map_err(|e| {
            MarkError::Store(format!(
                "recording progress clear for work {work}, user {user}: {e}"
            ))
        })?;
        return Ok(());
    };

    let progress = Progress {
        edition: read.edition.key.clone(),
        slot: read.end.slot,
    };
    let at =
        state::progress_anchor(tx, work, &progress, Numbering::Store).map_err(MarkError::Store)?;
    if at.as_ref() != Some(&read.end.at) {
        return Err(MarkError::Changed);
    }
    let end = match &read.end.proof {
        ManualProof::Paged(proof) => proof.clone(),
        ManualProof::Book { revision, .. } => EndObservation::Epub {
            revision: revision.clone(),
        },
    };
    state::upsert_live_progress(tx, work, user, &progress, None, at.as_ref(), Some(&end))
        .map_err(MarkError::Store)
}

/// Resolve inside the caller's snapshot, including a write transaction
/// rechecking the selection. In a recheck, the expanded work set decides
/// whether an empty series matters, since its prepared works may be superseded.
fn resolve(
    conn: &Connection,
    user: i64,
    scope: Scope,
    selection: &Selection,
    action: Action,
    skip: Option<&HashSet<i64>>,
) -> Result<Prepared, MarkError> {
    if (selection.works.is_empty() && selection.series.is_empty())
        || selection
            .works
            .iter()
            .chain(&selection.series)
            .any(|id| *id <= 0)
    {
        return Err(MarkError::Invalid);
    }
    let mut selection = selection.clone();
    for ids in [&mut selection.works, &mut selection.series] {
        ids.sort_unstable();
        ids.dedup();
    }
    let mut account = account::access_for(conn, user).map_err(MarkError::Store)?;
    // As for the reader's principal, a retained grant only applies when the
    // account is no longer an administrator.
    if !matches!(account, Access::Every)
        && account::by_id(conn, user)
            .map_err(MarkError::Store)?
            .is_some_and(|account| account.role == "admin")
    {
        account = Access::Every;
    }
    let pending = |work: &i64| skip.is_none_or(|ids| !ids.contains(work));
    let explicit: Vec<_> = selection.works.iter().copied().filter(pending).collect();
    let require_series_match = skip.is_none();
    let works = browse::marked_works(
        conn,
        &account,
        scope,
        &explicit,
        &selection.series,
        require_series_match,
    )
    .map_err(MarkError::Store)?
    .ok_or(MarkError::Changed)?;
    let mut targets: Vec<_> = works
        .into_iter()
        .filter(|(work, _)| pending(work))
        .map(|(work, identity)| Target {
            work,
            identity,
            read: None,
        })
        .collect();
    let mut books = Vec::new();
    if action == Action::Read {
        for chunk in targets.chunks_mut(MARK_BATCH) {
            let ids: Vec<_> = chunk.iter().map(|target| target.work).collect();
            let mut openings =
                browse::opening_editions(conn, &account, user, &ids).map_err(MarkError::Store)?;
            let asked: Vec<_> = openings
                .iter()
                .map(|(&work, e)| (work, e.key.clone()))
                .collect();
            let mut ends =
                finished::manual_ends(conn, &account, &asked).map_err(MarkError::Store)?;
            for target in chunk {
                let edition = openings.remove(&target.work).ok_or(MarkError::Changed)?;
                let end = ends
                    .remove(&(target.work, edition.key.clone()))
                    .ok_or(MarkError::Changed)?;
                if let ManualProof::Book {
                    path,
                    block_count,
                    revision,
                } = &end.proof
                {
                    books.push(BookInput {
                        work: target.work,
                        edition: edition.key.clone(),
                        path: path.clone(),
                        digest: end.at.sha256.clone(),
                        block_count: *block_count,
                        revision: revision.clone(),
                    });
                }
                target.read = Some(ReadTarget { edition, end });
            }
        }
    }
    Ok(Prepared {
        user,
        scope,
        selection,
        action,
        targets,
        books,
        expected: None,
    })
}

#[cfg(test)]
mod tests;
