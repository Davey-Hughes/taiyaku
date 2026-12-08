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
