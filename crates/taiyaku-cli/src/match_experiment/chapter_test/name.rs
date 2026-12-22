//! What a name says a chapter is, as §1 of the chapters design reads it
//! (`docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`):
//! its number, whether it is an extra, the range a pack of chapters spans, and
//! the volume it hints at. Line 7 lists every member's reading beside main's
//! (`names.tsv`), so the owner sees each name the two read differently.

use std::fmt::Write as _;

use taiyaku_read::{chapter_number, volume_number_marked};

use super::super::manifest::{Member, digits_end, ends_token, starts_token, stem, without_parens};

/// A name's reading. Neither a number nor a range is a numberless chapter.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(super) struct Reading {
    pub number: Option<f64>,
    pub extra: bool,
    pub range: Option<(f64, f64)>,
    pub volume_hint: Option<u32>,
}

/// The first chapter marker gives the number and the first volume marker the
/// hint, each wherever it stands, since `Chapter 8 - Volume 2` and
/// `Vol.18 Ch.170.5` put them in either order. Bare digits are never a
/// number: in `(1v0k)` or `(2020)` they name a translator or a year.
pub(super) fn read_name(file_name: &str) -> Reading {
    let text = without_parens(stem(file_name));
    let b = text.as_bytes();
    let chapter = (0..b.len()).find_map(|i| chapter_at(b, i));
    let volume = (0..b.len()).find_map(|i| volume_at(b, i));
    let (number, extra, range) = match chapter {
        Some(Marked::One(n, word, _)) => {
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
        Some(Marked::One(n, ..)) => n.parse().ok(),
        _ => None,
    };
    Reading {
        number,
        extra,
        range,
        volume_hint,
    }
}

/// Whether two chapters read one number and one extra mark. A range or a
/// numberless chapter never does: neither says which chapter it is.
pub(super) fn same_number(a: &Reading, b: &Reading) -> bool {
    match (a.number, b.number) {
        (Some(x), Some(y)) => x.total_cmp(&y).is_eq() && a.extra == b.extra,
        _ => false,
    }
}

/// The reading as a member's `chapter`. A whole number marked extra keeps its
/// mark, because `manifest::apply_truth` places a chapter whose text parses as
/// a whole number, and an extra may be printed anywhere or nowhere.
pub(super) fn chapter_text(r: &Reading) -> Option<String> {
    match (r.number, r.range) {
        (Some(n), _) if r.extra && n.fract() == 0.0 => Some(format!("{n}_extra")),
        (Some(n), _) => Some(n.to_string()),
        (None, Some((first, last))) => Some(format!("{first}-{last}")),
        (None, None) => None,
    }
}

const NAMES_HEADER: &str =
    "path\tmain chapter\tmain volume\tnumber\textra\trange\tvolume hint\treadings";

/// Line 7's list: each member's name read by main and by `read_name`, marked
/// `differs` where the two disagree on the number or the volume.
pub(super) fn names_tsv(stamp: &str, members: &[Member]) -> String {
    let cell = |n: Option<f64>| n.map_or_else(|| "-".to_owned(), |n| n.to_string());
    let mut out = format!("{stamp}\n{NAMES_HEADER}\n");
    for m in members {
        let name = m.path.rsplit('/').next().unwrap_or(&m.path);
        let r = read_name(name);
        let (chapter, volume) = (chapter_number(name), volume_number_marked(name));
        let hint = r.volume_hint.map(f64::from);
        let differs = chapter != r.number || volume != hint;
        let range = r
            .range
            .map_or_else(|| "-".to_owned(), |(a, b)| format!("{a}-{b}"));
        let _ = writeln!(
            out,
            "{}\t{}\t{}\t{}\t{}\t{range}\t{}\t{}",
            m.path,
            cell(chapter),
            cell(volume),
            cell(r.number),
            if r.extra { "extra" } else { "-" },
            cell(hint),
            if differs { "differs" } else { "same" },
        );
    }
    out
}

pub(in crate::match_experiment) enum Marked<'a> {
    /// The number as named, whether `extra` is joined to it, and where the
    /// number ends, a copy suffix included.
    One(&'a str, bool, usize),
    Range(&'a str, &'a str),
}

/// One kind of marker. Words match in any case; the letter tokens match in
/// lower case, as `manifest`'s `chapter_at` and `volume_at` read them, so a
/// translator such as `C9 Scans` is no chapter.
struct Markers {
    words: [&'static str; 2],
    tokens: &'static [&'static str],
    /// A volume's copy suffix, `v01b` or `v01_DC`, as `manifest`'s `volume_at`
    /// reads it: one volume, another copy.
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

pub(in crate::match_experiment) fn chapter_at(b: &[u8], i: usize) -> Option<Marked<'_>> {
    marked_at(b, i, &CHAPTER)
}

pub(in crate::match_experiment) fn volume_at(b: &[u8], i: usize) -> Option<Marked<'_>> {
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
    Some(Marked::One(first, joined, end))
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
