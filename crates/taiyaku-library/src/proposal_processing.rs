//! Durable progress for applying accepted proposals to the library.

use rusqlite::{Connection, Transaction, params};
use serde::{Deserialize, Serialize};

/// Whether both deriving the library and refreshing the catalog succeeded.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    Updated,
    DeriveFailed,
    RefreshFailed,
}

/// The result of one application attempt, with an inclusive sequence range.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct Batch {
    pub first: i64,
    pub through: i64,
    pub outcome: Outcome,
    pub messages: Vec<String>,
}

/// One snapshot of the store's proposal processing progress.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct State {
    pub requested: i64,
    pub completed: i64,
    /// Blocks progress only when it equals `requested`.
    pub failed_through: Option<i64>,
    pub latest: Option<Batch>,
    /// The most recent failure or update with warnings.
    pub problem: Option<Batch>,
}

pub(crate) fn enqueue(tx: &Transaction<'_>) -> Result<i64, String> {
    tx.query_row(
        "UPDATE proposal_processing SET requested = requested + 1
          WHERE id = 1 RETURNING requested",
        [],
        |row| row.get(0),
    )
    .map_err(|err| format!("recording a pending proposal update: {err}"))
}

/// Read the sequence markers and both results together.
///
/// # Errors
///
/// If the store cannot be read or a saved result cannot be decoded.
pub fn read(conn: &Connection) -> Result<State, String> {
    let (requested, completed, failed_through, latest, problem) = conn
        .query_row(
            "SELECT requested, completed, failed_through, latest, problem
               FROM proposal_processing WHERE id = 1",
            [],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, Option<String>>(4)?,
                ))
            },
        )
        .map_err(|err| format!("reading proposal processing: {err}"))?;
    let decode = |saved: Option<&str>| saved.map(serde_json::from_str).transpose();
    Ok(State {
        requested,
        completed,
        failed_through,
        latest: decode(latest.as_deref())
            .map_err(|err| format!("reading the latest proposal update: {err}"))?,
        problem: decode(problem.as_deref())
            .map_err(|err| format!("reading the last proposal update problem: {err}"))?,
    })
}

/// Publish a result while holding the derive lease. Work requested after
/// this batch's cutoff remains outstanding.
///
/// # Errors
///
/// If the result cannot be saved or its range no longer matches outstanding work.
pub fn finish(conn: &Connection, batch: &Batch) -> Result<(), String> {
    let updated = batch.outcome == Outcome::Updated;
    let problem = !updated || !batch.messages.is_empty();
    let saved = serde_json::to_string(batch)
        .map_err(|err| format!("serializing the proposal update: {err}"))?;
    let changed = conn
        .execute(
            "UPDATE proposal_processing
                SET completed = CASE WHEN ?1 THEN ?2 ELSE completed END,
                    failed_through = CASE WHEN ?1 THEN NULL ELSE ?2 END,
                    latest = ?3,
                    problem = CASE WHEN ?4 THEN ?3 ELSE problem END
              WHERE id = 1 AND completed = ?5 - 1 AND ?2 BETWEEN ?5 AND requested
                AND (failed_through IS NULL OR failed_through < ?2)",
            params![updated, batch.through, saved, problem, batch.first],
        )
        .map_err(|err| {
            format!(
                "saving the proposal update through {}: {err}",
                batch.through
            )
        })?;
    if changed != 1 {
        return Err(format!(
            "proposal update {} through {} does not match outstanding work",
            batch.first, batch.through
        ));
    }
    Ok(())
}

/// Unpause the currently blocking cutoff once. A stale or duplicate retry
/// leaves the store unchanged.
///
/// # Errors
///
/// If the retry cannot be recorded.
pub fn retry(conn: &Connection, sequence: i64) -> Result<bool, String> {
    conn.execute(
        "UPDATE proposal_processing SET failed_through = NULL
          WHERE id = 1 AND requested = ?1 AND failed_through = ?1",
        [sequence],
    )
    .map(|changed| changed == 1)
    .map_err(|err| format!("retrying the proposal update through {sequence}: {err}"))
}

#[cfg(test)]
mod tests;
