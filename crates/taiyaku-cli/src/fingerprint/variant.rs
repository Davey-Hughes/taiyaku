//! The candidate prints the O776 measurement chose between: the control, the
//! print the server made before it; A, a per-page ink box; B, one ink box per
//! file; C′, the tightened strip join alone. A and B carry the measured strip
//! join, the looser rule their recorded results were measured with. The ink
//! box's three thresholds are the ones O767 measured.
//!
//! `today` is the shipped print, the one the server makes, and that is C′, so
//! `today` and `c2` print alike, and the control is made only by a checkout
//! before O776's server change. `c2` keeps its name because the frozen files
//! name the chosen print by it, and the results and cache entries filed under
//! it are C′'s.
//!
//! C′ is assembled from `taiyaku_serve::fingerprint`'s join and flat border,
//! the server's own print, so what was measured is what the server prints.

use std::io::Cursor;
use std::ops::Range;

use image::GrayImage;
use rayon::prelude::*;
use taiyaku_read::Page;
use taiyaku_serve::fingerprint::{
    Border, LARGE_PAGE_BYTES, decode_luma, describe_page, flat_border, join_strip, median_border,
    runs_joining, sampled_pages, strip_run_bytes, tight_strip_runs, units,
};

use crate::cache::CachedPage;

/// The variable naming the print a measurement run makes.
const PRINT_VARIABLE: &str = "TAIYAKU_MATCH_PRINT";

/// One candidate print.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Variant {
    /// The shipped print, the one the server makes: C′, as
    /// [`Variant::JoinOnly`] prints it. The control the measurement held every
    /// line to is the print before it, made only by a checkout before O776's
    /// server change.
    Today,
    /// A: the measured strip join, then each page cropped to its own ink box.
    InkPage,
    /// B: the measured strip join, then every page cropped to the file's ink box.
    InkFile,
    /// C′: the tightened strip join, then today's flat border.
    JoinOnly,
}

impl Variant {
    pub const ALL: [Variant; 4] = [
        Variant::Today,
        Variant::InkPage,
        Variant::InkFile,
        Variant::JoinOnly,
    ];

    /// The name the command line and the files a run writes give it.
    pub fn name(self) -> &'static str {
        match self {
            Variant::Today => "today",
            Variant::InkPage => "a",
            Variant::InkFile => "b",
            // Not "c": the cache entries and results under that name were made
            // by a looser join, and must never be read as C′'s (O776).
            Variant::JoinOnly => "c2",
        }
    }

    /// The print named exactly `name`.
    ///
    /// # Errors
    ///
    /// A name none of the four has, listing theirs.
    pub fn from_name(name: &str) -> Result<Variant, String> {
        Self::ALL
            .into_iter()
            .find(|variant| variant.name() == name)
            .ok_or_else(|| {
                let names: Vec<&str> = Self::ALL.iter().map(|variant| variant.name()).collect();
                format!(
                    "no print is named {name:?}: the prints are {}",
                    names.join(", ")
                )
            })
    }

    /// The print a value of `TAIYAKU_MATCH_PRINT` names, today's when it is unset.
    ///
    /// # Errors
    ///
    /// A value naming no print, an empty one included: run as today's, a
    /// misspelt variant would measure the control under the variant's name.
    pub fn chosen(value: Option<&str>) -> Result<Variant, String> {
        value.map_or(Ok(Variant::Today), |name| {
            Self::from_name(name).map_err(|e| format!("{PRINT_VARIABLE}: {e}"))
        })
    }

    /// The print `TAIYAKU_MATCH_PRINT` names.
    ///
    /// # Errors
    ///
    /// As [`Variant::chosen`], and a value that is not Unicode.
    pub fn selected() -> Result<Variant, String> {
        match std::env::var(PRINT_VARIABLE) {
            Ok(value) => Self::chosen(Some(&value)),
            Err(std::env::VarError::NotPresent) => Self::chosen(None),
            Err(e) => Err(format!("{PRINT_VARIABLE}: {e}")),
        }
    }

    /// Refuses `TAIYAKU_MATCH_PRINT` set where a command makes none of the
    /// prints: ignored, it would pass a run off as made by the print it names.
    ///
    /// # Errors
    ///
    /// The variable set, to any value, with `why` after its name.
    pub fn refuse_unused(why: &str) -> Result<(), String> {
        match std::env::var_os(PRINT_VARIABLE) {
            Some(_) => Err(format!("{PRINT_VARIABLE} {why}")),
            None => Ok(()),
        }
    }
}

/// A pixel darker than this is ink.
pub const INK_BELOW: u8 = 128;
/// A row or column is inked when at least this percentage of its pixels are ink.
pub const INK_PERCENT: u32 = 1;
/// A box whose last column or row is no more than this past its first is no
/// box, so a blank page or a speck keeps the page whole rather than cropping
/// it to a sliver.
pub const MIN_INK_BOX: u32 = 8;

/// The measured strip join's runs, as ranges of entries, each at least two
/// long: a run of images of equal width, each as tall as the first except the
/// last, which is shorter, where the first is wider than tall. A run with no
/// shorter last image is left alone, since a volume of spreads reads the same.
///
/// A and B keep this rule rather than [`tight_strip_runs`]: their recorded
/// results were measured with it, and they stand only while it is unchanged.
pub fn strip_runs(sizes: &[(u32, u32)]) -> Vec<Range<usize>> {
    runs_joining(sizes, |run| {
        let ((width, height), (w, h)) = (sizes[run.start], sizes[run.end - 1]);
        w == width && h < height
    })
}

/// The border that leaves `page`'s ink box: the rows and columns where at
/// least [`INK_PERCENT`] of the pixels are darker than [`INK_BELOW`]. No box,
/// or one within [`MIN_INK_BOX`], gives no border, and the page keeps its size.
pub fn ink_border(page: &GrayImage) -> Border {
    let (width, height) = page.dimensions();
    let mut columns = vec![0u32; width as usize];
    let mut rows = vec![0u32; height as usize];
    for (x, y, pixel) in page.enumerate_pixels() {
        if pixel.0[0] < INK_BELOW {
            columns[x as usize] += 1;
            rows[y as usize] += 1;
        }
    }
    let inked = |count: u32, length: u32| {
        u64::from(count) * 100 >= u64::from(length) * u64::from(INK_PERCENT)
    };
    let column = |x: &u32| inked(columns[*x as usize], height);
    let row = |y: &u32| inked(rows[*y as usize], width);
    let (Some(left), Some(right), Some(top), Some(bottom)) = (
        (0..width).find(column),
        (0..width).rev().find(column),
        (0..height).find(row),
        (0..height).rev().find(row),
    ) else {
        return Border::default();
    };
    if right <= left + MIN_INK_BOX || bottom <= top + MIN_INK_BOX {
        return Border::default();
    }
    Border {
        left,
        right: width - 1 - right,
        top,
        bottom: height - 1 - bottom,
    }
}

/// The ink box a file's measured pages agree on: each side's median, the
/// upper middle of an even count, as [`median_border`] takes it, but not
/// evened up, since an ink box can sit off centre. No measurement gives no border.
pub fn median_ink_border(seen: &[Border]) -> Border {
    if seen.is_empty() {
        return Border::default();
    }
    let median_of = |side: fn(&Border) -> u32| {
        let mut values: Vec<u32> = seen.iter().map(side).collect();
        values.sort_unstable();
        values[values.len() / 2]
    };
    Border {
        left: median_of(|b| b.left),
        right: median_of(|b| b.right),
        top: median_of(|b| b.top),
        bottom: median_of(|b| b.bottom),
    }
}

/// A page's width and height from its header alone. The format is guessed
/// through `ImageReader`, as `decode_page` guesses it, so a format only the
/// decoding hooks read is sized as it would be decoded.
///
/// # Errors
///
/// Bytes no reader recognises, or a header that gives no size.
pub fn page_size(bytes: &[u8]) -> Result<(u32, u32), String> {
    image::ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .map_err(|e| e.to_string())?
        .into_dimensions()
        .map_err(|e| e.to_string())
}

/// A unit's entries decoded and, for a run, joined. The runs were cut on the
/// header sizes, so an entry whose pixels are another size is an error.
fn decode_unit(pages: &[Page], sizes: &[(u32, u32)]) -> Result<GrayImage, String> {
    let mut parts = pages
        .iter()
        .zip(sizes)
        .map(|(page, &size)| {
            let luma = decode_luma(&page.bytes).map_err(|e| format!("{}: {e}", page.name))?;
            if luma.dimensions() == size {
                Ok(luma)
            } else {
                Err(format!(
                    "{}: decodes to {:?} where its header gives {size:?}",
                    page.name,
                    luma.dimensions()
                ))
            }
        })
        .collect::<Result<Vec<_>, String>>()?;
    Ok(if parts.len() == 1 {
        parts.swap_remove(0)
    } else {
        join_strip(&parts)
    })
}

/// A file's pages as `variant` prints them, one record per page after the
/// strip join, each carrying the entries it spans.
///
/// Sizes come from the headers, so the runs and the units are known before a
/// page is decoded, and a worker holds one unit at a time. A unit holding a
/// large page, or a strip run whose parts and joined page decode to that many
/// bytes, is described alone, by `partition_by_size`'s rule.
///
/// # Errors
///
/// A page whose header or pixels do not decode, or whose pixels are not the
/// size its header gives, named.
pub fn describe_pages_as(pages: &[Page], variant: Variant) -> Result<Vec<CachedPage>, String> {
    describe_at(pages, variant, LARGE_PAGE_BYTES)
}

/// [`describe_pages_as`] with `large` as the large-page threshold, so a test
/// can send a unit of small pages down the one-at-a-time path. Today's print
/// is [`super::describe_pages`], at the constant.
fn describe_at(pages: &[Page], variant: Variant, large: usize) -> Result<Vec<CachedPage>, String> {
    type Measure = fn(&GrayImage) -> Border;
    type Agree = fn(&[Border]) -> Border;
    type Join = fn(&[(u32, u32)]) -> Vec<Range<usize>>;
    let (measure, agree, join): (Measure, Option<Agree>, Join) = match variant {
        Variant::Today => return super::describe_pages(pages),
        Variant::InkPage => (ink_border, None, strip_runs),
        Variant::InkFile => (ink_border, Some(median_ink_border), strip_runs),
        Variant::JoinOnly => (flat_border, Some(median_border), tight_strip_runs),
    };

    let sizes = pages
        .iter()
        .map(|page| page_size(&page.bytes).map_err(|e| format!("{}: {e}", page.name)))
        .collect::<Result<Vec<_>, String>>()?;
    let runs = join(&sizes);
    let units = units(pages.len(), &runs);
    let decode = |unit: &Range<usize>| decode_unit(&pages[unit.clone()], &sizes[unit.clone()]);

    let file_border = agree
        .map(|agree| {
            let seen = sampled_pages(pages.len(), &runs)
                .into_iter()
                .map(|page| Ok(measure(&decode(&units[page])?)))
                .collect::<Result<Vec<_>, String>>()?;
            Ok::<_, String>(agree(&seen))
        })
        .transpose()?;

    let describe = |unit: &Range<usize>| -> Result<CachedPage, String> {
        let page = decode(unit)?;
        let print = describe_page(&page, file_border.unwrap_or_else(|| measure(&page)));
        let entries = u32::try_from(unit.len()).map_err(|e| e.to_string())?;
        Ok(CachedPage {
            entries,
            ..CachedPage::from(print)
        })
    };
    let bytes: Vec<usize> = (units.iter())
        .map(|unit| unit_bytes(pages, &sizes, unit))
        .collect();
    let (parallel, alone) = super::partition_at(&bytes, large);
    let mut described = parallel
        .par_iter()
        .map(|&i| Ok((i, describe(&units[i])?)))
        .collect::<Result<Vec<_>, String>>()?;
    for i in alone {
        described.push((i, describe(&units[i])?));
    }
    described.sort_unstable_by_key(|&(i, _)| i);
    Ok(described.into_iter().map(|(_, page)| page).collect())
}

/// The bytes `unit` holds at its largest, which decide whether it is described
/// alone: its largest encoded page, and for a strip run at least what its parts
/// and joined page decode to, the measure the server's read locks a run by.
fn unit_bytes(pages: &[Page], sizes: &[(u32, u32)], unit: &Range<usize>) -> usize {
    let encoded = (pages[unit.clone()].iter())
        .map(|page| page.bytes.len())
        .max()
        .unwrap_or(0);
    if unit.len() > 1 {
        encoded.max(strip_run_bytes(&sizes[unit.clone()]))
    } else {
        encoded
    }
}

#[cfg(test)]
mod tests;
