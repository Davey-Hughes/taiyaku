//! Judging a position save against the positions already stored.
//!
//! The pure half of the checked save in
//! `docs/superpowers/specs/2026-12-16-checked-position-saves-design.md`: no
//! database and no route, so the contract in `docs/contracts/position-saves.json`
//! can pin every row of the spec's table.

use crate::Position;
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};

/// The most ids a save may name in `knew`, repeats and editions included.
const MAX_KNEW: usize = 64;
/// The longest a save id may be, in characters of the ASCII set `valid_id` allows.
const MAX_ID: usize = 64;
/// What a client is told of an id `valid_id` refuses, alone or in `knew`.
const INVALID_ID: &str = "a save id is 1 to 64 characters of A-Z a-z 0-9 _ -";

fn valid_id(id: &str) -> bool {
    (1..=MAX_ID).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// The id a client gives a save: 1 to 64 characters of `A-Z a-z 0-9 _ -`. It
/// is unique among all the devices of an account, for example random, since a
/// repeated one is answered as a retry and its place is not stored.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(try_from = "String")]
pub struct SaveId(String);

impl SaveId {
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for SaveId {
    type Error = String;

    fn try_from(id: String) -> Result<Self, String> {
        if valid_id(&id) {
            Ok(Self(id))
        } else {
            Err(INVALID_ID.into())
        }
    }
}

/// The save ids a client knew of, by edition. Empty means it knew of nothing
/// stored; a save sent without the key is not judged by what it knew.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(try_from = "BTreeMap<String, Vec<String>>")]
pub struct Knew(BTreeMap<String, BTreeSet<String>>);

impl Knew {
    #[must_use]
    pub fn has(&self, edition: &str, save: &str) -> bool {
        self.0.get(edition).is_some_and(|ids| ids.contains(save))
    }

    fn names_any(&self, edition: &str) -> bool {
        self.0.get(edition).is_some_and(|ids| !ids.is_empty())
    }

    fn is_empty(&self) -> bool {
        self.0.values().all(BTreeSet::is_empty)
    }
}

impl TryFrom<BTreeMap<String, Vec<String>>> for Knew {
    type Error = String;

    fn try_from(sent: BTreeMap<String, Vec<String>>) -> Result<Self, String> {
        // A repeat of an id counts, so the total is what the client sent. A
        // repeated edition key in the JSON never reaches here: the map keeps
        // the later list and the earlier one is not counted.
        if sent.values().map(Vec::len).sum::<usize>() > MAX_KNEW {
            return Err(format!("knew names more than {MAX_KNEW} ids"));
        }
        let mut known = BTreeMap::new();
        for (edition, ids) in sent {
            if !ids.iter().all(|id| valid_id(id)) {
                return Err(INVALID_ID.into());
            }
            known.insert(edition, ids.into_iter().collect());
        }
        Ok(Self(known))
    }
}

/// What to do with a save that sent its id or the ids it knew.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// The stored position already carries this save's id: a retry that
    /// landed. Nothing is written.
    Landed,
    /// Nothing that refuses the save is stored: write it.
    Write,
    /// The client did not know the stored position, or a save without a list
    /// was overtaken: answer 409.
    Refuse,
}

/// Whether `own`, the position on the save's edition, is the save itself.
fn landed(own: Option<&Position>, save: Option<&SaveId>) -> bool {
    save.is_some_and(|save| own.and_then(|own| own.save.as_deref()) == Some(save.as_str()))
}

/// `positions` newest first, as `GET` answers them. `overtaken`: a save or
/// mark that arrived later is already written.
///
/// A finish is a position's `end` as `GET` sends it, after it was checked
/// against the catalog, so a caller must not pass raw rows: one with a stale
/// `end` would refuse a save over a finish `GET` does not show.
///
/// A position without an id counts as known: no client could name it, so
/// refusing would never end.
#[must_use]
pub fn judge(
    positions: &[Position],
    edition: &str,
    save: Option<&SaveId>,
    knew: &Knew,
    overtaken: bool,
) -> Verdict {
    let known = |position: &Position| {
        position
            .save
            .as_deref()
            .is_none_or(|id| knew.has(&position.edition, id))
    };
    let own = positions.iter().find(|p| p.edition == edition);
    let newest = positions.first();

    if landed(own, save) {
        return Verdict::Landed;
    }
    match (own, newest) {
        (Some(own), _) if !known(own) => Verdict::Refuse,
        // The position this edition's client knew was cleared.
        (None, _) if knew.names_any(edition) => Verdict::Refuse,
        (_, Some(newest)) if newest.end.is_some() && !known(newest) => Verdict::Refuse,
        // Nothing is stored. What the client knew in another edition was
        // cleared, or a mark that arrived later cleared the volume.
        (_, None) if overtaken || !knew.is_empty() => Verdict::Refuse,
        (_, Some(newest)) if overtaken && !known(newest) => Verdict::Refuse,
        _ => Verdict::Write,
    }
}

/// As [`judge`], for a save that sent no list, as a finish does: it may
/// replace a position its client did not know. One that was overtaken is still
/// refused, since answering it as written would tell its client that it is
/// the position stored.
#[must_use]
pub fn judge_unlisted(
    positions: &[Position],
    edition: &str,
    save: Option<&SaveId>,
    overtaken: bool,
) -> Verdict {
    let own = positions.iter().find(|p| p.edition == edition);
    if landed(own, save) {
        Verdict::Landed
    } else if overtaken {
        Verdict::Refuse
    } else {
        Verdict::Write
    }
}

#[cfg(test)]
mod tests;
