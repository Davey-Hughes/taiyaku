use serde::{Deserialize, Serialize};
use taiyaku_core::MemberPage;

/// The content a reader observed at the end of a rendition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum EndObservation {
    Comic { at: MemberPage },
    Epub { revision: String },
}

impl EndObservation {
    /// Bump the epoch when extraction, figure resolution or end eligibility
    /// changes what counts as observing the same EPUB's end.
    #[must_use]
    pub fn epub_revision(archive_sha256: &str, block_count: u32) -> String {
        format!("epub-v1:{archive_sha256}:{block_count}")
    }

    pub(crate) fn from_column(
        row: &rusqlite::Row<'_>,
        index: usize,
    ) -> rusqlite::Result<Option<Self>> {
        row.get::<_, Option<String>>(index)?
            .map(|json| {
                serde_json::from_str(&json).map_err(|e| {
                    rusqlite::Error::FromSqlConversionFailure(
                        index,
                        rusqlite::types::Type::Text,
                        Box::new(e),
                    )
                })
            })
            .transpose()
    }
}

#[cfg(test)]
mod tests {
    use super::EndObservation;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct EpubRevisionVector {
        sha256: String,
        pages: u32,
        expected: String,
    }

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct ProgressProtocolContract {
        epub_revisions: Vec<EpubRevisionVector>,
    }

    #[test]
    fn epub_revision_matches_cross_client_contract() {
        let contract: ProgressProtocolContract = serde_json::from_str(include_str!(
            "../../../docs/contracts/progress-protocol.json"
        ))
        .expect("valid progress-protocol contract JSON");
        assert!(!contract.epub_revisions.is_empty());

        for vector in contract.epub_revisions {
            assert_eq!(
                EndObservation::epub_revision(&vector.sha256, vector.pages),
                vector.expected
            );
        }
    }
}
