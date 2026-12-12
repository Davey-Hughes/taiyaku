//! A JPEG page's EXIF orientation, read from its headers alone: how a viewer
//! draws the page. One reading for the two that need it, so they cannot
//! disagree: serve draws a tile, a cover and a resized page turned by it
//! (O679), and a copy's page height is measured as the page is drawn.

use std::io::{self, Read};

use image::ImageDecoder as _;
use image::codecs::jpeg::JpegDecoder;
use image::metadata::Orientation;

/// How a viewer draws `page`, by its EXIF orientation: `None` where that
/// cannot be told without guessing, which a generator draws as stored.
///
/// Only a JPEG's EXIF is read. An encode writes no EXIF, so a page a viewer
/// turns or flips, handed back at a size it fits and resized at a smaller one,
/// would be drawn turned at one size and not at the other; turned by its
/// orientation at every size, it is drawn the same way at each.
#[must_use]
pub fn exif_orientation(page: &[u8]) -> Option<Orientation> {
    oriented(page, walk(page))
}

/// The JPEG orientation safe to use for sizing before a browser loads it.
/// Browsers can disagree on repeated orientation tags even in one EXIF
/// segment, so require a well-formed IFD0 with at most one orientation tag.
#[must_use]
pub fn unambiguous_exif_orientation(page: &[u8]) -> Option<Orientation> {
    let walked = walk(page);
    if let Walk::Ended {
        first_exif: Some(tiff),
        ..
    } = walked
    {
        check_orientation_tags(tiff)?;
    }
    oriented(page, walked)
}

fn check_orientation_tags(tiff: &[u8]) -> Option<()> {
    let little_endian = match tiff.get(..4)? {
        b"II\x2a\0" => true,
        b"MM\0\x2a" => false,
        _ => return None,
    };
    let short = |bytes| {
        if little_endian {
            u16::from_le_bytes(bytes)
        } else {
            u16::from_be_bytes(bytes)
        }
    };
    let long = |bytes| {
        if little_endian {
            u32::from_le_bytes(bytes)
        } else {
            u32::from_be_bytes(bytes)
        }
    };
    let offset = usize::try_from(long(tiff.get(4..8)?.try_into().ok()?)).ok()?;
    if offset < 8 {
        return None;
    }
    let (count, entries) = tiff.get(offset..)?.split_at_checked(2)?;
    let entries_len = usize::from(short(count.try_into().ok()?)) * 12;
    // Reserve the following four-byte next-IFD pointer as well. Only IFD0
    // describes the image; IFD1 can separately describe its thumbnail.
    entries.get(..entries_len + 4)?;
    let mut seen = false;
    for entry in entries[..entries_len].as_chunks::<12>().0 {
        if short(entry[..2].try_into().ok()?) != 0x0112 {
            continue;
        }
        let format = short(entry[2..4].try_into().ok()?);
        let count = long(entry[4..8].try_into().ok()?);
        let value = short(entry[8..10].try_into().ok()?);
        if seen || format != 3 || count != 1 || !(1..=8).contains(&value) {
            return None;
        }
        seen = true;
    }
    Some(())
}

/// How many EXIF segments a JPEG's headers hold, walked marker by marker from
/// its SOI to its first scan, where a decoder stops reading them: one in
/// another segment's bytes, or in an image appended after the EOI, is not a
/// header a viewer turns by. `None` where the markers cannot be walked.
#[must_use]
pub fn header_exif_segments(jpeg: &[u8]) -> Option<usize> {
    match walk(jpeg) {
        Walk::Ended { exif_segments, .. } => Some(exif_segments),
        Walk::Refused | Walk::Short => None,
    }
}

/// [`exif_orientation`] of the page `page` reads, from its start: read on
/// only until its headers end, at most as far again past their end. An error
/// only where a read fails.
pub(crate) fn read_orientation(mut page: impl Read) -> io::Result<Option<Orientation>> {
    let mut headers = Vec::new();
    loop {
        // Three bytes first, so a page that is no JPEG is read no further
        // than its signature; then as much again as is held, so the walks
        // over what is held cost no more than twice its length in all.
        let wanted = headers.len().max(3) as u64;
        let read = page.by_ref().take(wanted).read_to_end(&mut headers)?;
        let walked = walk(&headers);
        let more = match walked {
            Walk::Short => true,
            Walk::Ended { end, .. } => end > headers.len(),
            Walk::Refused => false,
        };
        if !more || read == 0 {
            return Ok(oriented(&headers, walked));
        }
    }
}

/// Whether `orientation` turns a page a quarter, so it is drawn as wide as it
/// is stored high: EXIF 5 to 8.
#[must_use]
pub(crate) fn turns_a_quarter(orientation: Orientation) -> bool {
    matches!(
        orientation,
        Orientation::Rotate90
            | Orientation::Rotate270
            | Orientation::Rotate90FlipH
            | Orientation::Rotate270FlipH
    )
}

/// How far a walk of a JPEG's headers got through the bytes it was given.
#[derive(Clone, Copy)]
enum Walk<'a> {
    /// To its first scan, the headers ending at `end` past that scan's own
    /// header, or to its EOI, `end` past it, with `exif_segments` before.
    Ended {
        end: usize,
        exif_segments: usize,
        first_exif: Option<&'a [u8]>,
    },
    /// To bytes no JPEG starts with, or a segment whose length is under 2:
    /// no more of the page walks past them.
    Refused,
    /// To the end of the bytes given, before either.
    Short,
}

/// The walk of `jpeg`'s headers, marker by marker from its SOI.
fn walk(jpeg: &[u8]) -> Walk<'_> {
    if jpeg.len() < 3 {
        return Walk::Short;
    }
    if !jpeg.starts_with(b"\xff\xd8\xff") {
        return Walk::Refused;
    }
    let byte = |at: usize| jpeg.get(at).copied();
    let length = |at: usize| Some(usize::from(u16::from_be_bytes([byte(at)?, byte(at + 1)?])));
    let (mut at, mut exif_segments) = (2, 0);
    let mut first_exif = None;
    loop {
        // A decoder skips stray bytes on its way to the next marker, and reads
        // the segments after them; so does the walk.
        loop {
            match byte(at) {
                None => return Walk::Short,
                Some(0xff) => break,
                Some(_) => at += 1,
            }
        }
        let Some(marker) = byte(at + 1) else {
            return Walk::Short;
        };
        match marker {
            0xff => at += 1,
            0xd9 => {
                return Walk::Ended {
                    end: at + 2,
                    exif_segments,
                    first_exif,
                };
            }
            // A decoder reads the scan's own header before it stops, so the
            // headers run to its end; past the bytes given, the end is still
            // where they would have to run to.
            0xda => {
                let Some(length) = length(at + 2) else {
                    return Walk::Short;
                };
                return Walk::Ended {
                    end: at + 2 + length,
                    exif_segments,
                    first_exif,
                };
            }
            // 0x00 after 0xFF is a stuffed byte, no marker, and the rest have
            // no length.
            0x00 | 0x01 | 0xd0..=0xd7 => at += 2,
            _ => {
                let Some(length) = length(at + 2) else {
                    return Walk::Short;
                };
                if length < 2 {
                    return Walk::Refused;
                }
                let Some(body) = jpeg.get(at + 4..at + 2 + length) else {
                    return Walk::Short;
                };
                if marker == 0xe1
                    && let Some(tiff) = body.strip_prefix(b"Exif\0\0")
                {
                    exif_segments += 1;
                    first_exif.get_or_insert(tiff);
                }
                at += 2 + length;
            }
        }
    }
}

/// The orientation the headers `walked` from `jpeg` give.
fn oriented(jpeg: &[u8], walked: Walk<'_>) -> Option<Orientation> {
    // Two EXIF segments in the headers are `None`, whatever each says: `image`
    // reads the last and Chromium the first, so a viewer may follow either.
    // Headers the decoder refuses are `None`; an orientation `image` cannot
    // parse reads as 1. The decoder is handed the headers alone, as it reads
    // no further, so a page and its headers read the same.
    let Walk::Ended {
        end,
        exif_segments: ..=1,
        ..
    } = walked
    else {
        return None;
    };
    JpegDecoder::new(io::Cursor::new(jpeg.get(..end)?))
        .and_then(|mut decoder| decoder.orientation())
        .ok()
}

#[cfg(test)]
mod tests;
