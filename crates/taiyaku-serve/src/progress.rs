//! Where you were, kept as a row rather than inside the sidecar.
//!
//! Position is server-side because it has to survive a different machine and
//! because a progress tracker needs to read it. It is recorded in **slots**,
//! not pages: a slot is the addressed unit everywhere else in the format, and
//! a page would lose which half of a joined spread was reached.
//!
//! It is a row in `taiyaku-library`'s `progress` table rather than a field in
//! `taiyaku.json`, which stays a pure alignment document that diffs
//! meaningfully in git. `taiyaku_library::state::progress`/`put_progress` own
//! the storage, and this module's job is bridging `work: &Work` — keyed by
//! slug — to the numeric `work_id` those functions need
//! (`works::find_row`, `works::row_id_for_write`).

use rusqlite::Connection;
use serde::{Deserialize, Deserializer};
use taiyaku_core::{FromFull, MemberPage, Sidecar, SlotOf};
use taiyaku_library::account::Access;
use taiyaku_library::saves::{Knew, KnewClear, SaveId};
use taiyaku_library::state::{self, Arrival, Checked, Numbering, Put};
use taiyaku_library::{EndObservation, Library, Position, Progress};

use crate::view::View;
use crate::works::{self, Mint, NoRow, Work};

/// Every position this reader holds on this work, in `state::progress`'s order,
/// shown or not: what a save is placed against. A reader is sent [`sent_in`].
///
/// An empty vector where nothing was ever recorded. "Never opened" is an empty
/// set and "on the first page" is a set holding slot 0, and conflating them
/// would reopen a work at its cover forever.
///
/// A work with no `work` row answers empty: `works::find_row` creates none.
///
/// Each slot is in `numbered` (O244), and each `at` names the stored page
/// unless it is a spare (O240). No evidence is carried.
///
/// # Errors
///
/// Returns an error if SQLite fails, or if a stored position's anchor has
/// some but not all of `at_sha256`, `at_nth` and `at_page` set, or a half
/// with none of them: a state `taiyaku_library::state::put_progress_at`
/// cannot write.
pub fn load(
    library: &Library,
    work: &Work,
    user_id: i64,
    numbered: &Sidecar,
) -> Result<Vec<Position>, String> {
    let conn = library.read();
    let Some(work_id) = works::find_row(&conn, work)? else {
        return Ok(Vec::new());
    };
    let spares = state::spare_digests_of(&conn, work_id)?;
    let mut positions =
        state::progress_anchored_in(&conn, work_id, user_id, Numbering::Document(numbered))?;
    for position in &mut positions {
        crate::view::withhold_spare(&mut position.at, numbered, &spares);
        position.end = None;
    }
    Ok(positions)
}

/// The positions `account` is sent on this work, newest first but for those on
/// an edition the work no longer has, which come last (`state::progress`), each
/// numbered as `view` sends its edition, with the evidence that still holds.
///
/// The one place that narrows them, so a checked save is judged by what a read
/// would answer. `conn` is the caller's for the same reason: the check reads in
/// its own write transaction ([`store_checked`]).
///
/// # Errors
///
/// As [`load`], or if the current layout cannot be read.
pub(crate) fn sent_in(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    view: &View,
    account: &Access,
) -> Result<Vec<Position>, String> {
    let full = view.full();
    let spares = state::spare_digests_of(conn, work_id)?;
    let mut positions = state::progress_anchored_for_reader(
        conn,
        work_id,
        user_id,
        Numbering::Document(full),
        account,
    )?;
    // A position on an edition outside the grant is left out, as
    // `get_sidecar` leaves the edition out, and so is one past a narrowed
    // edition's end; one on a page it hides is sent as the nearest page before
    // it (spec §3.8).
    positions.retain_mut(|position| {
        // A spare's digest is sent to no reader.
        crate::view::withhold_spare(&mut position.at, full, &spares);
        let slot = match view.slot_from_full(&position.edition, position.slot) {
            Some(FromFull::Visible(slot)) => slot,
            Some(FromFull::Hidden { fallback }) => {
                // A comic observation names the saved page; an EPUB revision
                // is independent of the resume block.
                if matches!(position.end, Some(EndObservation::Comic { .. })) {
                    position.end = None;
                }
                fallback
            }
            Some(FromFull::Outside) | None => return false,
        };
        // Found in the numbering the stored slot was resolved in (settled
        // call 10).
        let resolves = full
            .editions
            .get(&position.edition)
            .zip(position.at.as_ref())
            .and_then(|(edition, at)| edition.slot_of(at, full.work.reading))
            .is_some();
        let at = view.anchor_sent(&position.edition, slot, position.at.as_ref(), resolves);
        position.end = observation_sent(position, view, slot, at.as_ref());
        position.at = at;
        position.slot = slot;
        true
    });
    Ok(positions)
}

/// Read `account`'s shown positions and active mark-as-unread clear id from one
/// deferred snapshot so the pair matches even if an unread mark commits mid-read.
///
/// # Errors
///
/// As [`load`], or if starting the snapshot or reading the clear row fails.
pub(crate) fn read_snapshot(
    conn: &Connection,
    work: &Work,
    user_id: i64,
    view: &View,
    account: &Access,
) -> Result<(Vec<Position>, Option<String>), String> {
    let _snapshot = taiyaku_library::one_snapshot(conn)
        .map_err(|e| format!("starting a progress snapshot: {e}"))?;
    let Some(work_id) = works::find_row(conn, work)? else {
        return Ok((Vec::new(), None));
    };
    let positions = sent_in(conn, work_id, user_id, view, account)?;
    let cleared = state::progress_clear_in(conn, work_id, user_id)?;
    Ok((positions, cleared))
}

/// The body a read and a refused save both answer with.
pub(crate) fn body_sent(positions: &[Position], cleared: Option<&str>) -> serde_json::Value {
    let mut body = serde_json::json!({ "positions": positions });
    if let Some(cleared) = cleared {
        body["cleared"] = serde_json::json!(cleared);
    }
    body
}

/// Record where the reader got to, unless a save of theirs on this work that
/// arrived after `arrival` is already written, which answers as a written one
/// would: the stored position is the newer (`state::put_progress_in_order_with_end`).
/// For a body with neither `save`, `knew` nor `knew_clear`; [`store_checked`] takes the rest.
///
/// The library row bridging `work`'s slug to a numeric `work_id` is minted
/// here if none exists and `mint` allows it — see `works::row_id_for_write`.
///
/// The slot is in `numbered`, the document the reader's view was numbered
/// from, and the page it names there is stored with it (O244).
///
/// # Errors
///
/// [`NoRow::Gone`] if the work's row is gone and `mint` mints none, and
/// [`NoRow::Failed`] if SQLite fails.
#[expect(clippy::too_many_arguments)]
pub fn store(
    library: &Library,
    work: &Work,
    user_id: i64,
    progress: &Progress,
    numbered: &Sidecar,
    arrival: Arrival,
    mint: Mint,
    observation: Option<(&Access, EndObservation)>,
) -> Result<(), NoRow> {
    let conn = library.saving().map_err(NoRow::Failed)?;
    let work_id = works::row_id_for_write(&conn, work, mint)?;
    state::put_progress_in_order_with_end(
        &conn,
        library.progress_order(),
        arrival,
        work_id,
        user_id,
        progress,
        Numbering::Document(numbered),
        |tx, saved| {
            let Some((account, end)) = observation else {
                return Ok(None);
            };
            accepted(tx, account, work_id, &progress.edition, saved, end)
        },
    )
    .map_err(NoRow::Failed)?;
    Ok(())
}

/// Record `put` as `state::put_checked_progress` does: judged by the positions
/// a read would answer `account` now, which a refusal answers.
///
/// # Errors
///
/// As [`store`].
#[expect(clippy::too_many_arguments)]
pub(crate) fn store_checked(
    library: &Library,
    work: &Work,
    user_id: i64,
    put: Put<'_>,
    save: Option<&SaveId>,
    knew: Option<&Knew>,
    knew_clear: Option<&KnewClear>,
    view: &View,
    account: &Access,
    arrival: Arrival,
    mint: Mint,
    end: Option<EndObservation>,
) -> Result<Checked, NoRow> {
    let conn = library.saving().map_err(NoRow::Failed)?;
    let work_id = works::row_id_for_write(&conn, work, mint)?;
    state::put_checked_progress(
        &conn,
        library.progress_order(),
        arrival,
        work_id,
        user_id,
        put,
        save,
        knew,
        knew_clear,
        Numbering::Document(view.full()),
        // On `tx`, never `library.read()`: for an in-memory library that waits
        // for the connection this save already holds.
        |tx| sent_in(tx, work_id, user_id, view, account),
        |tx, saved| {
            let (Put::Place(progress), Some(end)) = (put, end) else {
                return Ok(None);
            };
            accepted(tx, account, work_id, &progress.edition, saved, end)
        },
    )
    .map_err(NoRow::Failed)
}

/// `end`, if it matches the current end of `edition` and the page `saved`
/// that the save in `conn`'s transaction stores.
fn accepted(
    conn: &Connection,
    account: &Access,
    work_id: i64,
    edition: &str,
    saved: Option<&MemberPage>,
    end: EndObservation,
) -> Result<Option<EndObservation>, String> {
    let accepts = taiyaku_library::finished::accepts_observation(
        conn, account, work_id, edition, saved, &end,
    )?;
    Ok(accepts.then_some(end))
}

/// A position as a reader's `PUT` sends it: [`Progress`] and the page the
/// slot showed in the reader's layout (O240). Serve's own, so `Progress`
/// stays the library's write shape; unknown keys are ignored, as there.
#[derive(Debug, Deserialize)]
pub(crate) struct Body {
    pub(crate) edition: String,
    pub(crate) slot: u32,
    #[serde(default)]
    pub(crate) at: Option<MemberPage>,
    #[serde(default, deserialize_with = "optional_observation")]
    pub(crate) end: Option<EndObservation>,
    /// This save's id. Without it the server makes one.
    #[serde(default, deserialize_with = "given")]
    pub(crate) save: Option<SaveId>,
    /// The ids of the saves the client knew. Without the key the save may
    /// replace a position the client did not know.
    #[serde(default, deserialize_with = "given")]
    pub(crate) knew: Option<Knew>,
    /// The mark-as-unread clear id the client knew: omitted skips the clear
    /// check for pre-O928 clients, `null` asserts no clear was known, and a
    /// string asserts that exact clear id was known.
    #[serde(default, deserialize_with = "optional_knew_clear")]
    pub(crate) knew_clear: Option<KnewClear>,
}

// A `null` is refused: read as a missing `knew`, it would turn a checked save
// into an unchecked one.
fn given<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    deserializer: D,
) -> Result<Option<T>, D::Error> {
    T::deserialize(deserializer).map(Some)
}

// Keeps omitted (`None`) distinct from explicit `null` (`Some(KnewClear::None)`)
// while rejecting malformed ids and wrong JSON types.
fn optional_knew_clear<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<KnewClear>, D::Error> {
    Option::<SaveId>::deserialize(deserializer)
        .map(|clear| Some(clear.map_or(KnewClear::None, KnewClear::Known)))
}

// An unrecognized observation is still an ordinary position save.
fn optional_observation<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<EndObservation>, D::Error> {
    Ok(serde_json::from_value(serde_json::Value::deserialize(deserializer)?).ok())
}

impl Body {
    /// The slot this save is written on, `sent` the one its page was found at
    /// and `last` the edition's last as sent: `sent`, or `last` for an end
    /// seen on a whole page that is now the last spread. That reader saw both
    /// halves, and an end counts only with the position on it.
    pub(crate) fn saved_on(&self, view: &View, sent: u32, last: u32) -> u32 {
        let Some(EndObservation::Comic { at }) = &self.end else {
            return sent;
        };
        if self.at.as_ref().is_some_and(|original| original != at) {
            return sent;
        }
        match view.slot_of_anchor(&self.edition, at) {
            Some(found @ SlotOf::Widened(first)) if first == sent && found.reaches(last) => last,
            Some(SlotOf::Exact(_) | SlotOf::Widened(_) | SlotOf::PageOnly(_)) | None => sent,
        }
    }

    /// Translate a comic observation only from the page this request names,
    /// where that page reaches `sent`, the slot saved ([`Self::saved_on`]).
    /// Placement alone may have followed a stamp or a lost half.
    pub(crate) fn observation(
        &mut self,
        view: &View,
        sent: u32,
        full: u32,
    ) -> Option<EndObservation> {
        match self.end.take()? {
            EndObservation::Comic { at }
                if self.at.as_ref().is_none_or(|original| *original == at)
                    && view
                        .slot_of_anchor(&self.edition, &at)
                        .is_some_and(|found| found.reaches(sent)) =>
            {
                let doc = view.full();
                let at = doc
                    .editions
                    .get(&self.edition)?
                    .member_page(full, doc.work.reading)?;
                Some(EndObservation::Comic { at })
            }
            EndObservation::Comic { .. } => None,
            end @ EndObservation::Epub { .. } => Some(end),
        }
    }
}

/// Carry catalog-validated evidence into the exact projection this response
/// uses. The registry may still be numbered from a different layout.
fn observation_sent(
    position: &Position,
    view: &View,
    slot: u32,
    at: Option<&MemberPage>,
) -> Option<EndObservation> {
    let doc = view.sidecar();
    let edition = doc.editions.get(&position.edition)?;
    match position.end.as_ref()? {
        EndObservation::Comic { at: original } => {
            let full = view.full();
            let found = full
                .editions
                .get(&position.edition)?
                .slot_of(original, full.work.reading)?;
            // `slot` is `position.slot` in the numbering sent, so what was
            // found at one is at the other.
            let sent = match found {
                SlotOf::Exact(at) if at == position.slot => SlotOf::Exact(slot),
                SlotOf::Widened(first) if first == position.slot => SlotOf::Widened(slot),
                SlotOf::Exact(_) | SlotOf::Widened(_) | SlotOf::PageOnly(_) => return None,
            };
            let last = edition.slots(doc.work.reading).len().checked_sub(1)?;
            if position.at.as_ref() != Some(original) || !sent.reaches(u32::try_from(last).ok()?) {
                return None;
            }
            Some(EndObservation::Comic { at: at?.clone() })
        }
        EndObservation::Epub { revision } => {
            let [member] = edition.members.as_slice() else {
                return None;
            };
            (edition.spreads.is_empty()
                && *revision == EndObservation::epub_revision(&member.sha256, member.pages))
            .then(|| EndObservation::Epub {
                revision: revision.clone(),
            })
        }
    }
}

/// What a position's `at` decides (settled call 9).
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Placed {
    /// Write it on this slot, in the account's numbering.
    Slot(u32),
    /// Keep the stored row's slot and page: a body with `save` or `knew` gives
    /// the row a new id, and one with neither writes nothing.
    Kept,
    /// Refuse it: a page the account is not sent, and not the row's.
    Refused,
}

/// Where a position's `at` puts it on `edition` as `view` sends it, `stored`
/// the page its row there names. A page found wins over the slot sent, a
/// half no longer held going to its page's first slot (pre-deploy decision
/// 6). Equality decides only a page not found, and writes no place, since the
/// writer would tie the row to the page its slot shows now. Asked first, it
/// would skip the write that makes this edition the one resumed (spec gap 4).
pub(crate) fn place(
    view: &View,
    edition: &str,
    at: &MemberPage,
    stored: Option<&MemberPage>,
) -> Placed {
    match view.slot_of_anchor(edition, at) {
        Some(SlotOf::Exact(slot) | SlotOf::Widened(slot) | SlotOf::PageOnly(slot)) => {
            Placed::Slot(slot)
        }
        None if stored == Some(at) => Placed::Kept,
        None => Placed::Refused,
    }
}

#[cfg(test)]
mod tests;
