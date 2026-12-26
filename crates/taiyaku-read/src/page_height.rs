//! A member's page height, and each page's size in an archive, read from the
//! pages' image headers alone: no codec decodes a page. A page's size is the
//! size it is drawn at: a JPEG whose EXIF orientation turns it a quarter is as
//! high as it is stored wide, its orientation read as serve reads it to draw
//! the page (O679).

#[cfg(rar)]
use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use zip::result::ZipError;

use crate::format::Format;
use crate::left_out::MemberAt;
use crate::orientation::{read_orientation, turns_a_quarter};
use crate::pages::{self, Archive};

/// The median drawn height of the pages of the member at `path`, read as `format`, over the pages
/// whose header reads: `None` when none does. A page whose header does not read, a zip entry the
/// reader refuses, and a page whose bytes do not decode (a stream its decompressor refuses, a RAR
/// page off its checksum) are skipped, so one damaged page does not decide a copy's height; a page
/// file that does not open, or a read of a page or its archive the system fails, fails the member
/// and leaves the copy unmeasured, so a moment's failure is never stored as its height, nor a
/// median of the pages that opened. Of an even count, the higher middle one, which a page has.
///
/// A reflowable EPUB's pages are text: it has no height, and is not opened.
///
/// # Errors
///
/// If the member cannot be listed: gone, not the container `format` names,
/// or a format whose pages this crate does not list; or if a page it lists
/// does not open, as one gone between the listing and its read, or the
/// system fails a read of it or of its archive.
pub fn median_page_height<'a>(
    member: impl Into<MemberAt<'a>>,
    format: Format,
) -> Result<Option<u32>, String> {
    let member = member.into();
    let path = member.path;
    let mut heights = match format {
        Format::Dir => directory_heights(member)?,
        Format::Zip | Format::Rar => archive_heights(path)?,
        #[cfg(pdf)]
        Format::Pdf => archive_heights(path)?,
        Format::EpubReflow => return Ok(None),
        other => {
            return Err(format!(
                "{}: {} lists no pages to measure",
                path.display(),
                other.token().unwrap_or("a file of no known format")
            ));
        }
    };
    heights.sort_unstable();
    Ok(heights.get(heights.len() / 2).copied())
}

/// The heights of a folder's pages whose header reads. A page file opens
/// seekable, so the parser jumps straight to its dimensions.
fn directory_heights(member: MemberAt<'_>) -> Result<Vec<u32>, String> {
    let mut heights = Vec::new();
    for page in pages::directory_page_paths(member.path, member.left_out)? {
        let unread = |e: io::Error| format!("{}: {e}", page.display());
        let file = File::open(&page).map_err(unread)?;
        let size = size_of(BufReader::new(file)).map_err(unread)?;
        heights.extend(size.map(|(_, height)| height));
    }
    Ok(heights)
}

/// The heights of an archive's pages whose header reads.
fn archive_heights(path: &Path) -> Result<Vec<u32>, String> {
    let archive = pages::open_archive(path)?;
    // Measured by the size rule each page is drawn by, with nothing drawn;
    // a page the rule cannot measure is skipped, as an unreadable header is.
    #[cfg(pdf)]
    if let Archive::Pdf(held) = &archive {
        return Ok((0..held.page_count())
            .filter_map(|page| crate::pdf::page_height(held, page))
            .collect());
    }
    let sizes = sizes_in(archive, path)?;
    Ok(sizes
        .into_iter()
        .flatten()
        .map(|(_, height)| height)
        .collect())
}

/// Each page's drawn width and height in the zip or RAR at `path`, in page
/// order: `None` for a page whose header does not read, so every other page
/// keeps its index.
///
/// # Errors
///
/// If the archive does not open or list, or the system fails a read of it or
/// of a page. A PDF is an error too: its layout holds its pages' boxes.
pub(crate) fn archive_page_sizes(path: &Path) -> Result<Vec<Option<(u32, u32)>>, String> {
    sizes_in(pages::open_archive(path)?, path)
}

/// [`archive_page_sizes`] of `archive`, opened from `path`. A zip entry is read
/// as it inflates, so [`Kept`] reads one no further than [`KEEP_AHEAD`] past
/// the furthest byte asked of it. A RAR backend hands each page over whole,
/// or as none where its bytes do not decode.
fn sizes_in(archive: Archive, path: &Path) -> Result<Vec<Option<(u32, u32)>>, String> {
    match archive {
        Archive::Zip(mut zip) => {
            let mut sizes = Vec::new();
            for name in pages::page_names_from(&zip) {
                let unread = |e: io::Error| format!("{}: {name}: {e}", path.display());
                let entry = match zip.by_name(&name) {
                    Ok(entry) => entry,
                    Err(ZipError::Io(e)) if !says_nothing(&e) => return Err(unread(e)),
                    // An entry the zip reader refuses, encrypted or packed by a
                    // method it lacks, is refused alike at every read.
                    Err(_) => {
                        sizes.push(None);
                        continue;
                    }
                };
                sizes.push(size_of(Kept::new(entry)).map_err(unread)?);
            }
            Ok(sizes)
        }
        #[cfg(rar)]
        Archive::Rar => {
            let mut sizes = HashMap::new();
            let names = pages::rar_for_each_decoded_page(path, &mut |name, bytes| {
                let size = match bytes {
                    Some(bytes) => size_of(io::Cursor::new(bytes)).map_err(|e| e.to_string())?,
                    None => None,
                };
                sizes.insert(name.to_owned(), size);
                Ok(())
            })?;
            // The archive hands its pages over in the order it stores them.
            Ok(names
                .iter()
                .map(|name| sizes.remove(name).flatten())
                .collect())
        }
        #[cfg(pdf)]
        Archive::Pdf(_) => Err(format!(
            "{}: this is a PDF, whose page boxes are read with its layout",
            path.display()
        )),
    }
}

/// A page's width and height as it is drawn, from its image headers: `None`
/// where the header does not read, and an error where reading the page failed,
/// as when its file or its archive's share goes, which the next try may not.
fn size_of(mut page: impl BufRead + Seek) -> io::Result<Option<(u32, u32)>> {
    let size = match imagesize::reader_size(&mut page) {
        Ok(size) => size,
        Err(imagesize::ImageError::IoError(e)) if !says_nothing(&e) => return Err(e),
        Err(_) => return Ok(None),
    };
    page.seek(SeekFrom::Start(0))?;
    let turned = match read_orientation(&mut page) {
        Ok(orientation) => orientation.is_some_and(turns_a_quarter),
        Err(e) if !says_nothing(&e) => return Err(e),
        // Headers whose bytes do not read give no orientation to turn by.
        Err(_) => false,
    };
    let (width, height) = if turned {
        (size.height, size.width)
    } else {
        (size.width, size.height)
    };
    Ok(u32::try_from(width)
        .ok()
        .zip(u32::try_from(height).ok())
        .filter(|&(w, h)| w > 0 && h > 0))
}

/// Whether a failed read is the page's own bytes failing, cut short, corrupt
/// or a stream its decompressor refuses, which read the same at every try,
/// rather than the read itself, which the system answers with an error code.
/// By the code, not the kind: zstd and LZMA refuse a stream as `Other`, and
/// the system can answer `EINVAL`, which reads as `InvalidInput`.
fn says_nothing(e: &io::Error) -> bool {
    e.raw_os_error().is_none()
}

/// A forward-only reader made seekable by keeping what it has read: a read
/// past what is kept reads on to its end, and a seek back rereads what is
/// kept. A read is answered whole, up to the page's end, wherever what is kept
/// ends, as a parser may read a header's fields in one call (imagesize's JPEG
/// XL does). A page is read no further than [`KEEP_AHEAD`] past the furthest
/// byte its parser asks for.
struct Kept<R> {
    inner: R,
    bytes: Vec<u8>,
    at: u64,
}

/// How far past a read's end the page is read once that read asks for more
/// than is kept, so a parser's next few small reads are answered from what is
/// kept rather than each by a read of the member.
const KEEP_AHEAD: u64 = 8 * 1024;

impl<R: Read> Kept<R> {
    fn new(inner: R) -> Self {
        Self {
            inner,
            bytes: Vec::new(),
            at: 0,
        }
    }

    /// Keeps the page to `end` and [`KEEP_AHEAD`] past it, or to the page's
    /// end, unless it is kept to `end` already.
    fn keep_to(&mut self, end: u64) -> io::Result<()> {
        let kept = self.bytes.len() as u64;
        if kept < end {
            let wanted = (end - kept).saturating_add(KEEP_AHEAD);
            self.inner
                .by_ref()
                .take(wanted)
                .read_to_end(&mut self.bytes)?;
        }
        Ok(())
    }

    /// What is kept from the position on.
    fn ahead(&self) -> &[u8] {
        let start =
            usize::try_from(self.at).map_or(self.bytes.len(), |at| at.min(self.bytes.len()));
        &self.bytes[start..]
    }
}

impl<R: Read> Read for Kept<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.keep_to(self.at.saturating_add(buf.len() as u64))?;
        let ahead = self.ahead();
        let n = ahead.len().min(buf.len());
        buf[..n].copy_from_slice(&ahead[..n]);
        self.consume(n);
        Ok(n)
    }
}

impl<R: Read> BufRead for Kept<R> {
    fn fill_buf(&mut self) -> io::Result<&[u8]> {
        self.keep_to(self.at.saturating_add(1))?;
        Ok(self.ahead())
    }

    fn consume(&mut self, amount: usize) {
        self.at += amount as u64;
    }
}

impl<R: Read> Seek for Kept<R> {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let at = match to {
            SeekFrom::Start(at) => Some(at),
            SeekFrom::Current(by) => self.at.checked_add_signed(by),
            SeekFrom::End(by) => {
                self.inner.read_to_end(&mut self.bytes)?;
                (self.bytes.len() as u64).checked_add_signed(by)
            }
        };
        self.at = at.ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidInput, "a seek before the start")
        })?;
        Ok(self.at)
    }
}

#[cfg(test)]
mod tests;
