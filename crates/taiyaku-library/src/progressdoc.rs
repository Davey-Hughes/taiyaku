//! `taiyaku.progress.json`: every position one reader holds on one work.
//!
//! **Versioned.** A reader holds one position per edition, and the bare
//! `{"edition": …, "slot": …}` shape cannot say that. Version 1 carries
//! resume positions; version 2 also carries the original end observations.
//!
//! **The legacy form is read, and that is not politeness.** Real
//! documents are on disk — `corpus/gotoubun-v01/taiyaku.progress.json` is one
//! — and `taiyaku serve <sidecar>…` runs `migrate::apply_progress` over them
//! at *every* start. A refusal there would drop a reader's position silently,
//! and `export --in-place` would then have nothing to write back.
//!
//! Reading answers [`Recorded`] because a versioned document says when each
//! position was reached and the legacy bare form says nothing at all, so
//! the time is an `Option` here and nowhere else. `migrate::apply_progress`
//! is where the two are told apart — a recorded time is written as the row's
//! own, an absent one is stamped `datetime('now')`. Writing takes
//! `Position`s, which is what the store holds.

use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::{EndObservation, Position, Progress};

/// One position as a document carries it: the place, and when it was reached
/// if the document says.
///
/// **Not [`Position`], because `updated` is not always there.** `Position` is
/// the store's shape and every row has a time; the legacy bare
/// `{"edition": …, "slot": …}` has none, and reading it as a `Position` would
/// mean inventing one here — in the module that reads documents — rather than
/// stamping one in the module that writes rows. So the absence travels, and
/// `state::put_progress_at_with_end` is handed it.
#[derive(Debug, Clone, PartialEq)]
pub struct Recorded {
    pub place: Progress,
    /// `None` for the legacy bare form, which has no such field.
    pub updated: Option<String>,
    /// Only version 2 records original evidence.
    pub end: Option<EndObservation>,
}

const RESUME_VERSION: u32 = 1;
/// The highest version this build reads and writes.
pub const VERSION: u32 = 2;

#[derive(Debug, Clone)]
pub struct ProgressDoc {
    pub taiyaku_progress: u32,
    pub positions: Vec<Position>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename = "ProgressDoc")]
struct WireDoc<V, P> {
    taiyaku_progress: V,
    positions: P,
}

// Select the row shape by version even if `positions` precedes the version
// in the input. In particular, v1 never interprets a field named `end`.
#[derive(Deserialize)]
#[serde(untagged)]
enum ReadDoc {
    Resume(WireDoc<Version<RESUME_VERSION>, Vec<LegacyPosition>>),
    Observed(WireDoc<Version<VERSION>, Vec<Position>>),
}

struct Version<const N: u32>;

impl<'de, const N: u32> Deserialize<'de> for Version<N> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        if u32::deserialize(deserializer)? == N {
            Ok(Self)
        } else {
            Err(serde::de::Error::custom(format!(
                "expected progress version {N}"
            )))
        }
    }
}

#[derive(Serialize, Deserialize)]
struct LegacyPosition {
    edition: String,
    slot: u32,
    updated: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    at: Option<taiyaku_core::MemberPage>,
}

impl<'de> Deserialize<'de> for ProgressDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Ok(match ReadDoc::deserialize(deserializer)? {
            ReadDoc::Resume(doc) => Self {
                taiyaku_progress: RESUME_VERSION,
                positions: doc
                    .positions
                    .into_iter()
                    .map(|p| Position {
                        edition: p.edition,
                        slot: p.slot,
                        updated: p.updated,
                        at: p.at,
                        save: None,
                        end: None,
                    })
                    .collect(),
            },
            ReadDoc::Observed(doc) => Self {
                taiyaku_progress: VERSION,
                positions: doc.positions,
            },
        })
    }
}

impl Serialize for ProgressDoc {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self.taiyaku_progress {
            RESUME_VERSION => WireDoc {
                taiyaku_progress: RESUME_VERSION,
                positions: self
                    .positions
                    .iter()
                    .map(|p| LegacyPosition {
                        edition: p.edition.clone(),
                        slot: p.slot,
                        updated: p.updated.clone(),
                        at: p.at.clone(),
                    })
                    .collect::<Vec<_>>(),
            }
            .serialize(serializer),
            VERSION => WireDoc {
                taiyaku_progress: VERSION,
                positions: &self.positions,
            }
            .serialize(serializer),
            version => Err(serde::ser::Error::custom(unsupported_version(version))),
        }
    }
}

fn unsupported_version(version: u32) -> String {
    format!(
        "this is a taiyaku_progress {version} document and this build reads \
         versions {RESUME_VERSION} and {VERSION}; a newer taiyaku wrote it"
    )
}

/// Read a versioned document or the bare legacy form.
///
/// A declared version determines the shape: a malformed versioned document
/// must not land as bare progress even if it also has `edition` and `slot`.
///
/// # Errors
///
/// Returns an error if the text is neither form, or is a version this build
/// does not know.
pub fn from_json(text: &str) -> Result<Vec<Recorded>, String> {
    #[derive(Deserialize)]
    struct Header {
        #[serde(default, deserialize_with = "present_version")]
        taiyaku_progress: Option<u32>,
    }
    // Only a missing key defaults to None; a declared version must be a number.
    fn present_version<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<u32>, D::Error> {
        u32::deserialize(deserializer).map(Some)
    }
    let invalid = |e| format!("not a readable progress document: {e}");
    let header: Header = serde_json::from_str(text).map_err(invalid)?;
    if let Some(version) = header.taiyaku_progress {
        if !matches!(version, RESUME_VERSION | VERSION) {
            return Err(unsupported_version(version));
        }
        let doc: ProgressDoc = serde_json::from_str(text).map_err(invalid)?;
        return Ok(doc
            .positions
            .into_iter()
            .map(|p| Recorded {
                place: Progress {
                    edition: p.edition,
                    slot: p.slot,
                },
                updated: Some(p.updated),
                end: p.end,
            })
            .collect());
    }
    let legacy: Progress = serde_json::from_str(text).map_err(invalid)?;
    Ok(vec![Recorded {
        place: legacy,
        updated: None,
        end: None,
    }])
}

/// Write version 2 when a position carries evidence, and version 1 otherwise.
///
/// # Errors
///
/// Returns an error if serialisation fails.
pub fn to_json(positions: &[Position]) -> Result<String, String> {
    serde_json::to_string_pretty(&ProgressDoc {
        taiyaku_progress: if positions.iter().any(|p| p.end.is_some()) {
            VERSION
        } else {
            RESUME_VERSION
        },
        positions: positions.to_vec(),
    })
    .map_err(|e| format!("serialising a progress document: {e}"))
}

#[cfg(test)]
mod tests;
