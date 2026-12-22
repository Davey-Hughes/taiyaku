//! What a chapter file's name says it is, as §1 of the chapters design reads
//! it (`docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`):
//! its number, whether it is an extra, the range a pack of chapters spans, and
//! the volume it hints at.
//!
//! A copy of `taiyaku-cli`'s chapters test reader
//! (`match_experiment/chapter_test/name.rs`, with the `manifest.rs` helpers it
//! calls), because the copy bar was frozen over that reader, and editing it
//! would change the code the bar was frozen with. The bar holds for this copy
//! only while the two agree, which the CLI's
//! `the_product_reads_every_name_as_the_frozen_reader` and
//! `the_product_number_check_is_the_frozen_one` hold.
//!
//! The scanner's [`chapter_number`](crate::chapter_number) gives a range such
//! as `c182-228` the number 182, so it is not the reading the copy bar holds
//! for.

/// A name's reading. Neither a number nor a range is a numberless chapter.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ChapterName {
    pub number: Option<f64>,
    /// `extra` joined to the number, or a fraction.
    pub extra: bool,
    /// The first and last chapter a pack spans.
    pub range: Option<(f64, f64)>,
    pub volume_hint: Option<u32>,
}

impl ChapterName {
    /// The reading as one text: `12`, `182-228` for a range, `None` for a
    /// numberless chapter. A whole number marked extra keeps its mark,
    /// `65_extra`, so it never reads as the plain chapter of its number.
    #[must_use]
    pub fn text(&self) -> Option<String> {
        match (self.number, self.range) {
            (Some(n), _) if self.extra && n.fract() == 0.0 => Some(format!("{n}_extra")),
            (Some(n), _) => Some(n.to_string()),
            (None, Some((first, last))) => Some(format!("{first}-{last}")),
            (None, None) => None,
        }
    }
}

/// The first chapter marker gives the number and the first volume marker the
/// hint, each wherever it stands, since `Chapter 8 - Volume 2` and
/// `Vol.18 Ch.170.5` put them in either order. Bare digits are never a
/// number: in `(1v0k)` or `(2020)` they name a translator or a year.
#[must_use]
pub fn read_chapter_name(file_name: &str) -> ChapterName {
    read_chapter_name_from(file_name, 0)
}

/// [`read_chapter_name`] with the chapter marker sought only where it starts
/// at or after the `from`th char, past a series title with a chapter phrase
/// of its own (O836). The volume hint is still read from the whole name.
///
/// `from` counts chars of `file_name`, and it is the same char of the text
/// read: `stem` cuts only at the end and `without_parens` maps char for
/// char. The byte before the marker stays in view, so `Fooc5` read from 3 is
/// no chapter.
#[must_use]
pub fn read_chapter_name_from(file_name: &str, from: usize) -> ChapterName {
    let text = without_parens(stem(file_name));
    let b = text.as_bytes();
    let start = text.char_indices().nth(from).map_or(b.len(), |(at, _)| at);
    let chapter = (start..b.len()).find_map(|i| chapter_at(b, i));
    let volume = (0..b.len()).find_map(|i| volume_at(b, i));
    let (number, extra, range) = match chapter {
        Some(Marked::One(n, word)) => {
            let n: Option<f64> = n.parse().ok();
            (n, word || n.is_some_and(|n| n.fract() != 0.0), None)
        }
        Some(Marked::Range(first, last)) => {
            (None, false, first.parse().ok().zip(last.parse().ok()))
        }
        None => (None, false, None),
    };
    // A volume range or a fraction hints at no one volume.
    let volume_hint = match volume {
        Some(Marked::One(n, _)) => n.parse().ok(),
        _ => None,
    };
    ChapterName {
        number,
        extra,
        range,
        volume_hint,
    }
}

/// Whether two chapters read one number and one extra mark. A range or a
/// numberless chapter never does: neither says which chapter it is.
#[must_use]
pub fn same_chapter_number(a: &ChapterName, b: &ChapterName) -> bool {
    match (a.number, b.number) {
        (Some(x), Some(y)) => x.total_cmp(&y).is_eq() && a.extra == b.extra,
        _ => false,
    }
}

/// The archive suffixes a name loses before it is read; any other suffix is
/// part of the name, as the `.5` of `c100.5` is.
const ARCHIVES: [&str; 6] = ["cbz", "zip", "cbr", "rar", "cb7", "7z"];

fn stem(name: &str) -> &str {
    match name.rsplit_once('.') {
        Some((stem, ext)) if ARCHIVES.contains(&ext.to_ascii_lowercase().as_str()) => stem,
        _ => name,
    }
}

/// `name` with every parenthesised group blanked, so that a `(2023)` year or a
/// `(2003-2018)` run never reads as a number.
fn without_parens(name: &str) -> String {
    let mut depth = 0_u32;
    (name.chars())
        .map(|c| {
            let inside = depth > 0 || c == '(';
            match c {
                '(' => depth += 1,
                ')' => depth = depth.saturating_sub(1),
                _ => {}
            }
            if inside { ' ' } else { c }
        })
        .collect()
}

/// A marker letter starts a token only after a non-alphanumeric byte, so the
/// `v` in `Dev01` or the `c` in `Dc5` is part of a word, not a marker.
fn starts_token(b: &[u8], i: usize) -> bool {
    i == 0 || !b[i - 1].is_ascii_alphanumeric()
}

fn ends_token(b: &[u8], i: usize) -> bool {
    b.get(i).is_none_or(|c| !c.is_ascii_alphanumeric())
}

fn digits_end(b: &[u8], i: usize) -> usize {
    i + b[i..].iter().take_while(|c| c.is_ascii_digit()).count()
}

enum Marked<'a> {
    /// The number, and whether `extra` is joined to it.
    One(&'a str, bool),
    Range(&'a str, &'a str),
}

/// One kind of marker. Words match in any case; the letter tokens match in
/// lower case only, so a translator such as `C9 Scans` is no chapter.
struct Markers {
    words: [&'static str; 2],
    tokens: &'static [&'static str],
    /// A volume's copy suffix, `v01b` or `v01_DC`: one volume, another copy.
    copy_suffix: bool,
}

const CHAPTER: Markers = Markers {
    words: ["chapter", "ch."],
    tokens: &["ch", "c"],
    copy_suffix: false,
};

const VOLUME: Markers = Markers {
    words: ["volume", "vol."],
    tokens: &["v"],
    copy_suffix: true,
};

fn chapter_at(b: &[u8], i: usize) -> Option<Marked<'_>> {
    marked_at(b, i, &CHAPTER)
}

fn volume_at(b: &[u8], i: usize) -> Option<Marked<'_>> {
    marked_at(b, i, &VOLUME)
}

/// The number a marker starting at `i` gives: a word marker may take one
/// space before it, a token none. A second number joined by `-` makes a
/// range. A number running into letters (`c9scans`) is no marker, unless the
/// letters are a volume's copy suffix.
fn marked_at<'a>(b: &'a [u8], i: usize, markers: &Markers) -> Option<Marked<'a>> {
    if !starts_token(b, i) {
        return None;
    }
    let rest = &b[i..];
    let word = (markers.words.iter())
        .find(|w| rest.len() >= w.len() && rest[..w.len()].eq_ignore_ascii_case(w.as_bytes()))
        .map(|w| i + w.len() + usize::from(b.get(i + w.len()) == Some(&b' ')));
    let start = word.or_else(|| {
        (markers.tokens.iter())
            .find(|t| rest.starts_with(t.as_bytes()))
            .map(|t| i + t.len())
    })?;
    let (first, mut end) = number(b, start)?;
    let mut last = None;
    if b.get(end) == Some(&b'-')
        && let Some((n, after)) = number(b, end + 1)
    {
        (last, end) = (Some(n), after);
    }
    if markers.copy_suffix {
        end = copy_end(b, end);
    }
    if !ends_token(b, end) {
        return None;
    }
    if let Some(last) = last {
        return Some(Marked::Range(first, last));
    }
    let joined = matches!(b.get(end), Some(b'_' | b' '))
        && (b.get(end + 1..end + 6)).is_some_and(|w| w.eq_ignore_ascii_case(b"extra"))
        && ends_token(b, end + 6);
    Some(Marked::One(first, joined))
}

/// Past letters, or `_` and letters, straight after a number; `i` when there
/// are none.
fn copy_end(b: &[u8], i: usize) -> usize {
    let letters = i + usize::from(b.get(i) == Some(&b'_'));
    let end = letters
        + (b.get(letters..).unwrap_or_default().iter())
            .take_while(|c| c.is_ascii_alphabetic())
            .count();
    if end > letters { end } else { i }
}

/// Digits with an optional fraction, `098.1`, and where they end.
fn number(b: &[u8], i: usize) -> Option<(&str, usize)> {
    let whole = digits_end(b, i);
    if whole == i {
        return None;
    }
    let mut end = whole;
    if b.get(whole) == Some(&b'.') && digits_end(b, whole + 1) > whole + 1 {
        end = digits_end(b, whole + 1);
    }
    Some((std::str::from_utf8(&b[i..end]).ok()?, end))
}

#[cfg(test)]
mod tests;
