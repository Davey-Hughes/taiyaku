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

    /// Whether the client knew `position`. One without an id counts as known,
    /// so refusing can always terminate.
    fn covers(&self, position: &Position) -> bool {
        position
            .save
            .as_deref()
            .is_none_or(|id| self.has(&position.edition, id))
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

/// What a save says it knew about prior mark-as-unread clears on this work.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KnewClear {
    /// The client knew of no clear (`"knew_clear": null`).
    None,
    /// The client knew this clear id (`"knew_clear": "<id>"`).
    Known(SaveId),
}

impl KnewClear {
    fn matches(&self, cleared: &str) -> bool {
        match self {
            Self::None => false,
            Self::Known(id) => id.as_str() == cleared,
        }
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

/// Whether a clear-aware save did not know the active mark-as-unread clear id.
/// Omitting `knew_clear` (`None`) skips the check for pre-O928 clients.
fn clear_unknown(cleared: Option<&str>, knew_clear: Option<&KnewClear>) -> bool {
    match (knew_clear, cleared) {
        (Some(known), Some(stored)) => !known.matches(stored),
        _ => false,
    }
}

/// `positions` in [`crate::state::progress`]'s order, as `GET` answers them,
/// with the active `cleared` id when set. `knew_clear` is `None` when omitted
/// (skip check), `Some(KnewClear::None)` when no clear was known, or
/// `Some(KnewClear::Known(id))`.
///
/// `end` is not inspected by `judge`.
#[must_use]
pub fn judge(
    positions: &[Position],
    cleared: Option<&str>,
    edition: &str,
    save: Option<&SaveId>,
    knew: &Knew,
    knew_clear: Option<&KnewClear>,
    overtaken: bool,
) -> Verdict {
    let own = positions.iter().find(|p| p.edition == edition);
    let newest = positions.first();

    if landed(own, save) {
        return Verdict::Landed;
    }
    if clear_unknown(cleared, knew_clear) {
        return Verdict::Refuse;
    }
    match (own, newest) {
        (Some(own), _) if !knew.covers(own) => Verdict::Refuse,
        // The position this edition's client knew was cleared.
        (None, _) if knew.names_any(edition) => Verdict::Refuse,
        // The client did not know the volume's newest position in another edition (O930).
        (_, Some(newest)) if !knew.covers(newest) => Verdict::Refuse,
        // Nothing is stored. What the client knew in another edition was
        // cleared, or a mark that arrived later cleared the volume.
        (_, None) if overtaken || !knew.is_empty() => Verdict::Refuse,
        _ => Verdict::Write,
    }
}

/// As [`judge`], where the work has only one of the save's edition and the
/// first position's, `retired` when that is not the save's. The place on the
/// other is no reason to refuse: the work can show only one of the two, and a
/// save on a retired edition replaces nothing the work shows. Such a save is
/// written too where the place its client knew there is gone while another is
/// stored, since a derive moves a place to its edition's new key.
pub(crate) fn judge_across(
    positions: &[Position],
    cleared: Option<&str>,
    edition: &str,
    retired: bool,
    save: Option<&SaveId>,
    knew: &Knew,
    knew_clear: Option<&KnewClear>,
) -> Verdict {
    let own = positions.iter().find(|p| p.edition == edition);
    if landed(own, save) {
        return Verdict::Landed;
    }
    let unknown = match own {
        Some(own) => !knew.covers(own),
        None => !retired && knew.names_any(edition),
    };
    if unknown || clear_unknown(cleared, knew_clear) {
        Verdict::Refuse
    } else {
        Verdict::Write
    }
}

/// As [`judge`], for a save that sent no list, as a finish does: it may
/// replace a position its client did not know. One that did not know the
/// active mark-as-unread clear or was overtaken is still refused, since
/// answering it as written would undo the clear or claim it is stored.
#[must_use]
pub fn judge_unlisted(
    positions: &[Position],
    cleared: Option<&str>,
    edition: &str,
    save: Option<&SaveId>,
    knew_clear: Option<&KnewClear>,
    overtaken: bool,
) -> Verdict {
    let own = positions.iter().find(|p| p.edition == edition);
    if landed(own, save) {
        Verdict::Landed
    } else if clear_unknown(cleared, knew_clear) || overtaken {
        Verdict::Refuse
    } else {
        Verdict::Write
    }
}

#[cfg(test)]
mod tests;
