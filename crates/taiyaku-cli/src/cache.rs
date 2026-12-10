//! Caching what decoding costs, keyed by content and print.
//!
//! Decoding dominates alignment by orders of magnitude, and it produces the
//! same answer every time for the same bytes. Caching it makes re-solving
//! cheap, which is what makes tuning the solver bearable.
//!
//! The key is the member's SHA-256, so the cache invalidates correctly when an
//! archive is re-downloaded and is shared between every pairing that uses it.
//! A variant print's entry sits in a file of its own and names its print, so
//! no print reads or overwrites another's.
//! Fingerprints are per-member, not per-pair: five editions of one volume means
//! five cached entries, after which all twenty pairings are free.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use taiyaku_core::PageHash;
use taiyaku_serve::fingerprint::PagePrint;

use crate::fingerprint::variant::{Variant, describe_pages_as};

/// What decoding a page tells us, stored so it never has to be decoded again.
///
/// Dimensions are kept alongside the hashes because whether a page is a joined
/// spread is decided relative to its edition, and that decision may change
/// while the pixels do not. Half hashes are stored for every landscape page
/// regardless, so a later change of mind about the spread rule costs nothing.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CachedPage {
    pub width: u32,
    pub height: u32,
    pub hash: PageHash,
    /// Left and right halves, present for any landscape page.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub halves: Option<(PageHash, PageHash)>,
    /// The archive entries the page spans, more than one where a strip run is
    /// joined. Not written when one, so an entry of today's print is written
    /// as it was before the field, and one written then reads back as one.
    #[serde(default = "one_entry", skip_serializing_if = "is_one_entry")]
    pub entries: u32,
}

fn one_entry() -> u32 {
    1
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "skip_serializing_if hands the field by reference"
)]
fn is_one_entry(entries: &u32) -> bool {
    *entries == 1
}

impl From<PagePrint> for CachedPage {
    fn from(print: PagePrint) -> Self {
        CachedPage {
            width: print.width,
            height: print.height,
            hash: print.hash,
            halves: print.halves,
            entries: 1,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CachedMember {
    /// Format of the cache entry itself, so a change of hash can invalidate.
    pub version: u32,
    pub sha256: String,
    /// The variant print that made the pages, by name. None for today's, and
    /// then not written, so today's entries keep the bytes the recorded
    /// caches hold.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub print: Option<String>,
    pub pages: Vec<CachedPage>,
}

/// Bumped when the stored hashes would no longer be comparable. A variant
/// print leaves it alone: the print field and the file name keep the prints
/// apart, so the recorded caches stay valid entries of today's print.
const CACHE_VERSION: u32 = 1;

/// The name an entry records for `variant`'s print, none for today's.
fn print_name(variant: Variant) -> Option<&'static str> {
    (variant != Variant::Today).then(|| variant.name())
}

/// Today's entry is `{digest}.json` and a variant's `{digest}.{name}.json`,
/// so a variant run never writes over the entry today's print reads.
fn entry_path(root: &Path, digest: &str, variant: Variant) -> PathBuf {
    match print_name(variant) {
        None => root.join(format!("{digest}.json")),
        Some(name) => root.join(format!("{digest}.{name}.json")),
    }
}

/// Fingerprint a member as `variant` prints it, reading from the cache when
/// the bytes are unchanged.
///
/// Returns the pages and whether the work was avoided, so callers can report
/// honestly rather than implying a cold run was fast. An entry is read only
/// when its version, digest and print all agree.
pub fn member_pages_as(
    root: &Path,
    member: &Path,
    variant: Variant,
) -> Result<(Vec<CachedPage>, bool), String> {
    let digest = taiyaku_read::member_digest(member)?;
    let path = entry_path(root, &digest, variant);
    let print = print_name(variant);

    if let Ok(text) = std::fs::read_to_string(&path)
        && let Ok(entry) = serde_json::from_str::<CachedMember>(&text)
        && entry.version == CACHE_VERSION
        && entry.sha256 == digest
        && entry.print.as_deref() == print
    {
        return Ok((entry.pages, true));
    }

    let decoded = describe_pages_as(
        &taiyaku_read::read_edition(&[member.to_path_buf()])?,
        variant,
    )?;
    let entry = CachedMember {
        version: CACHE_VERSION,
        sha256: digest,
        print: print.map(str::to_owned),
        pages: decoded.clone(),
    };
    // A cache that cannot be written is a slow cache, not a broken one.
    if std::fs::create_dir_all(root).is_ok() {
        let _ = std::fs::write(&path, serde_json::to_string(&entry).unwrap_or_default());
    }
    Ok((decoded, false))
}

/// [`member_pages_as`] under today's print, the one its callers measure.
pub fn member_pages(root: &Path, member: &Path) -> Result<(Vec<CachedPage>, bool), String> {
    member_pages_as(root, member, Variant::Today)
}

#[cfg(test)]
mod tests;
