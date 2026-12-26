//! A member's layout as the store keeps it: a PDF's and an archive's. It is
//! read at the scan with the member's count (spec §8), so no derive opens a
//! file to learn it. A directory has none, and its row keeps what the scan left
//! out of it in the same column (`crate::left_out`).

use serde::{Deserialize, Serialize};
use taiyaku_core::Direction;
use taiyaku_read::Format;

/// What a member's direction and spreads are decided from, as
/// `scan_entry.layout` holds it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Layout {
    /// Whether the file declares it reads right to left: a PDF may, and an
    /// archive declares no direction.
    #[serde(rename = "rtl")]
    pub(crate) right_to_left: bool,
    /// The pages, from 0, that are joined spreads, judged by
    /// `taiyaku_core::spread_flags` over this file's pages alone: an
    /// edition's are these moved by the pages of the members before it.
    pub(crate) spreads: Vec<u32>,
}

impl Layout {
    /// The layout a PDF's count read.
    ///
    /// Its spreads are `spread_flags`' verdict, stored with the count and kept
    /// while the PDF signature stands, so a change to `spread_flags` must raise
    /// the render version in `taiyaku_read::reader_signature("pdf")`. That
    /// counts every PDF again but corrects layouts and files holding no spreads
    /// only, since a file holding some keeps them (`derive::spreads::wanted`).
    /// It also renames every PDF's cached pages and `ETag`s (`render_tag` in
    /// taiyaku-serve).
    pub(crate) fn of(read: &taiyaku_read::MemberLayout) -> Self {
        Self {
            right_to_left: read.declares_right_to_left,
            spreads: spreads_of((0..).zip(read.page_boxes.iter().copied())),
        }
    }

    /// The layout of a zip or RAR whose pages are drawn at `sizes`, in page
    /// order. A page with no size, its header unread, is no spread and is left
    /// out of what an ordinary page is judged to be.
    ///
    /// Kept while the zip and RAR signatures stand, as [`Self::of`]'s is, so a
    /// change to `spread_flags` must raise the size reading they name too.
    pub(crate) fn of_archive(sizes: &[Option<(u32, u32)>]) -> Self {
        Self {
            right_to_left: false,
            spreads: spreads_of(
                (0..)
                    .zip(sizes)
                    .filter_map(|(page, size)| size.map(|size| (page, size))),
            ),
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

/// The pages `spread_flags` flags among `pages`, each a page's number and size.
fn spreads_of(pages: impl Iterator<Item = (u32, (u32, u32))>) -> Vec<u32> {
    let (numbers, sizes): (Vec<u32>, Vec<(u32, u32)>) = pages.unzip();
    numbers
        .into_iter()
        .zip(taiyaku_core::spread_flags(&sizes))
        .filter_map(|(page, spread)| spread.then_some(page))
        .collect()
}

/// An edition's spread flags, from its members' `(pages, layout)` in member
/// order: each member's spreads moved by the pages of the members before it.
/// A member with no layout, a directory of images or a file whose sizes are
/// still to be read, flags none and still moves the flags after it (spec §8).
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
