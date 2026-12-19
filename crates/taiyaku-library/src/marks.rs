//! Resolve and write a manual mark in the same listing and reader scope as its selection.

use std::collections::HashSet;

use rusqlite::{Connection, Transaction, params};

use crate::account::{self, Access};
use crate::browse::{self, MARK_BATCH, OpeningEdition, WorkIdentity};
use crate::finished::{self, ManualEnd, ManualProof};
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

#[derive(Debug, PartialEq, Eq)]
pub struct Prepared {
    user: i64,
    library: Option<i64>,
    selection: Selection,
    action: Action,
    targets: Vec<Target>,
    books: Vec<BookInput>,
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
    library: Option<i64>,
    selection: &Selection,
    action: Action,
) -> Result<Prepared, MarkError> {
    let _snapshot = crate::one_snapshot(conn)
        .map_err(|e| MarkError::Store(format!("starting a read of the mark selection: {e}")))?;
    resolve(conn, user, library, selection, action, None)
}

/// Apply the prepared mark in one transaction, skipping works with a newer
/// committed arrival. `verify` checks already prepared EPUB evidence against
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
    if skip.len() == prepared.targets.len() {
        return Ok(None);
    }

    let current = resolve(
        &held.tx,
        user,
        prepared.library,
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
    library: Option<i64>,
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
        library,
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
        library,
        selection,
        action,
        targets,
        books,
    })
}

#[cfg(test)]
mod tests;
