//! A PDF member's layout as the store keeps it. It is read at the scan with
//! the member's count (spec §8), so no derive opens a PDF to learn it.

use serde::{Deserialize, Serialize};
use taiyaku_core::Direction;
use taiyaku_read::Format;

/// What a PDF member's direction and spreads are decided from, as
/// `scan_entry.layout` holds it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Layout {
    /// Whether the file declares it reads right to left.
    #[serde(rename = "rtl")]
    pub(crate) right_to_left: bool,
    /// The pages, from 0, that are joined spreads, judged by
    /// `taiyaku_core::spread_flags` over this file's page boxes alone: an
    /// edition's are these moved by the pages of the members before it.
    pub(crate) spreads: Vec<u32>,
}

impl Layout {
    /// The layout a PDF's count read.
    ///
    /// Its spreads are `spread_flags`' verdict, stored with the count and kept
    /// while the PDF signature stands, so a change to `spread_flags` must raise
    /// the render version in `taiyaku_read::reader_signature("pdf")`. That
    /// counts every PDF again but corrects layouts and editions holding no
    /// spreads only, since one holding spreads keeps them (`import.rs`'s
    /// `Scope::Scan`). It also renames every PDF's cached pages and `ETag`s
    /// (`render_tag` in taiyaku-serve).
    pub(crate) fn of(read: &taiyaku_read::MemberLayout) -> Self {
        Self {
            right_to_left: read.declares_right_to_left,
            spreads: (0..)
                .zip(taiyaku_core::spread_flags(&read.page_boxes))
                .filter_map(|(page, spread)| spread.then_some(page))
                .collect(),
        }
    }

    /// This layout as `scan_entry.layout` holds it, such as
    /// `{"rtl":false,"spreads":[2,5]}`.
    pub(crate) fn to_column(&self) -> String {
        serde_json::to_string(self).expect("a flag and a list of numbers always serialise")
    }

    /// The layout [`Self::to_column`] wrote, or `None` for text it did not.
    pub(crate) fn from_column(text: &str) -> Option<Self> {
        serde_json::from_str(text).ok()
    }
}

/// An edition's spread flags, from its members' `(pages, layout)` in member
/// order: each member's spreads moved by the pages of the members before it.
/// A member with no layout, any file but a PDF, flags none and still moves
/// the flags after it (spec §8, D6).
pub(crate) fn edition_spreads(members: &[(u32, Option<&Layout>)]) -> Vec<u32> {
    let mut before = 0_u32;
    let mut spreads = Vec::new();
    for &(pages, layout) in members {
        spreads.extend(
            layout
                .into_iter()
                .flat_map(|layout| &layout.spreads)
                .map(|page| before.saturating_add(*page)),
        );
        before = before.saturating_add(pages);
    }
    spreads
}

/// The direction a new work reads, from every member of every edition (spec
/// §8, D7): a work of PDFs alone reads right to left only where each declares
/// it does, and left to right otherwise; any other work, one of no members
/// too, keeps the right-to-left default.
pub(crate) fn reading_of<'a>(
    members: impl IntoIterator<Item = (Format, Option<&'a Layout>)>,
) -> Direction {
    let mut left_to_right = false;
    for (format, layout) in members {
        if format != Format::Pdf {
            return Direction::RightToLeft;
        }
        left_to_right |= !layout.is_some_and(|layout| layout.right_to_left);
    }
    if left_to_right {
        Direction::LeftToRight
    } else {
        Direction::RightToLeft
    }
}

#[cfg(test)]
mod tests;
