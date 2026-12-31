//! A chapter's place in its series' chapter entry, and the entry's title
//! words. See `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`,
//! §1 for what a chapter is and §6 for the entry.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};

use rusqlite::Connection;
use taiyaku_read::{natural_cmp, read_chapter_name_from, title_end};

/// Where a chapter sits in its entry.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum Place {
    /// `extra` for a fraction or a name marked extra.
    Numbered {
        number: f64,
        extra: bool,
    },
    /// A pack sits at its first number but is never that chapter: it spans
    /// several, so nothing may write `first` as its number.
    Range {
        first: f64,
        last: f64,
    },
    Numberless,
}

/// `file_name`'s place read from the whole name, as [`place_in`] with no
/// series: `derive::is_loose` and the corpus check ask it only whether the
/// name marks an extra or a range.
pub(crate) fn place_of(file_name: &str, declared: Option<f64>) -> Place {
    place_in(file_name, None, declared)
}

/// `file_name`'s place by `read_chapter_name_from`, after `series` where
/// [`title_end`] finds the name begins with it and a word ends there, else
/// from the start, unless the member declares a number (`hand` or
/// `comicinfo`, [`declared_chapters`]), which wins because it is how a
/// misread name is fixed. The entry's own placing (`derive::classify`) skips
/// a title that reads a chapter of its own where the rules read the chapter
/// after it, because that phrase is no place of this file (O836): read whole,
/// `… Chapter 2 - Eastern Union Arc - c005` would sit at 2.
pub(crate) fn place_in(file_name: &str, series: Option<&str>, declared: Option<f64>) -> Place {
    if let Some(number) = declared {
        return Place::Numbered {
            number,
            extra: number.fract() != 0.0,
        };
    }
    let from = series
        .and_then(|series| title_end(file_name, series))
        .unwrap_or(0);
    let name = read_chapter_name_from(file_name, from);
    match (name.number, name.range) {
        (Some(number), _) => Place::Numbered {
            number,
            extra: name.extra,
        },
        // The reader keeps a range as written, and a pack named high to low
        // still holds its lower number first.
        (None, Some((a, b))) => Place::Range {
            first: a.min(b),
            last: a.max(b),
        },
        (None, None) => Place::Numberless,
    }
}

/// Number order; at one number the plain chapter, then an extra, then a
/// range, which holds that chapter and those after it; every numberless
/// chapter last, since nothing says where it falls. Ties go by
/// `natural_cmp` of the paths so that two derives give one order.
pub(crate) fn place_order(a: &Place, a_rel_path: &str, b: &Place, b_rel_path: &str) -> Ordering {
    match (place_position(a), place_position(b)) {
        (Some((x, x_rank)), Some((y, y_rank))) => x.total_cmp(&y).then(x_rank.cmp(&y_rank)),
        (Some(_), None) => Ordering::Less,
        (None, Some(_)) => Ordering::Greater,
        (None, None) => Ordering::Equal,
    }
    .then_with(|| natural_cmp(a_rel_path, b_rel_path))
}

/// The number a place sits at and its rank among the places at that number;
/// `None` for a numberless chapter.
pub(crate) fn place_position(place: &Place) -> Option<(f64, u8)> {
    match *place {
        Place::Numbered { number, extra } => Some((number, u8::from(extra))),
        Place::Range { first, .. } => Some((first, 2)),
        Place::Numberless => None,
    }
}

/// Title for a between-volume work (`Extra N` for an extra, `Chapters N–M`
/// for a range); plain single chapters and numberless chapters do not form
/// between-volume works.
pub(crate) fn between_title(place: &Place) -> Option<String> {
    match *place {
        Place::Numbered {
            number,
            extra: true,
        } => Some(format!("Extra {number}")),
        Place::Range { first, last } => Some(format!("Chapters {first}–{last}")),
        Place::Numbered { extra: false, .. } | Place::Numberless => None,
    }
}

/// The chapter number a member records: none for a range, which is no one
/// chapter, or for a numberless chapter.
pub(crate) fn number(place: &Place) -> Option<f64> {
    match *place {
        Place::Numbered { number, .. } => Some(number),
        Place::Range { .. } | Place::Numberless => None,
    }
}

/// `Chapters` with no number, `Chapter N` for one number, or `Chapters N–M`
/// from the lowest to the highest number the entry holds.
pub(crate) fn entry_title<'p>(places: impl IntoIterator<Item = &'p Place>) -> String {
    let span = (places.into_iter())
        .filter_map(|place| match *place {
            Place::Numbered { number, .. } => Some((number, number)),
            Place::Range { first, last } => Some((first, last)),
            Place::Numberless => None,
        })
        .reduce(|(lo, hi), (first, last)| (lo.min(first), hi.max(last)));
    match span {
        None => "Chapters".to_string(),
        Some((lo, hi)) if lo.total_cmp(&hi).is_eq() => format!("Chapter {lo}"),
        Some((lo, hi)) => format!("Chapters {lo}–{hi}"),
    }
}

/// A chapter entry's address, `work.entry_libraries`: the ids of the
/// libraries it is keyed by, ascending, joined by `,` (`[2, 10]` is
/// `"2,10"`). The one encoder, so equal text is an equal address and nothing
/// parses it: a caller handing ids out of order or twice would give one set
/// two addresses, and its rows would no longer find each other.
pub(crate) fn address(libraries: &[i64]) -> String {
    debug_assert!(
        libraries.windows(2).all(|pair| pair[0] < pair[1]),
        "an address is written from ascending, distinct ids: {libraries:?}"
    );
    (libraries.iter())
        .map(i64::to_string)
        .collect::<Vec<_>>()
        .join(",")
}

/// The digests of the members whose chapter number an administrator gave by
/// hand: a person's number, which no rule by pages overrides (§5 of the
/// chapters design). A number lost to a placement or a spare is not here (O952).
///
/// # Errors
///
/// If the store refuses a read.
pub(crate) fn numbered_by_hand(conn: &Connection) -> Result<HashSet<String>, String> {
    numbered_by_hand_where(conn, "", [])
}

/// Those of [`numbered_by_hand`] among `digests`, a JSON list, found by them so a
/// request need not read every member.
///
/// # Errors
///
/// If the store refuses a read.
pub(crate) fn numbered_by_hand_among(
    conn: &Connection,
    digests: &str,
) -> Result<HashSet<String>, String> {
    numbered_by_hand_where(conn, AMONG, [digests])
}

/// Keeps the members of the files a JSON list names, its one parameter.
const AMONG: &str = "AND sha256 IN (SELECT value FROM json_each(?1))";

/// [`numbered_by_hand`], of the members that the clause `also` keeps too, under its
/// `params`.
fn numbered_by_hand_where(
    conn: &Connection,
    also: &str,
    params: impl rusqlite::Params,
) -> Result<HashSet<String>, String> {
    conn.prepare(&format!(
        "SELECT DISTINCT sha256 FROM member
          WHERE chapter_declared IS NOT NULL AND chapter_source = 'hand' {also}"
    ))
    .and_then(|mut statement| statement.query_map(params, |row| row.get(0))?.collect())
    .map_err(|e| format!("reading the chapter numbers given by hand: {e}"))
}

/// Each member's declared chapter number by digest, the number [`place_in`]
/// takes over the name. `filename` is not declared, being the derive's own
/// reading of the name, nor is a number with no source, which
/// `derive::chapter_after` overwrites.
///
/// One digest can sit in two members with two numbers. A hand number wins,
/// being a person's fix, then the oldest member's, so every derive reads one
/// number and gives the entry one order.
pub(crate) fn declared_chapters(conn: &Connection) -> Result<HashMap<String, f64>, String> {
    declared_chapters_where(conn, "", [])
}

/// Those of [`declared_chapters`] for `digests`, as [`numbered_by_hand_among`] takes
/// them.
pub(crate) fn declared_chapters_among(
    conn: &Connection,
    digests: &str,
) -> Result<HashMap<String, f64>, String> {
    declared_chapters_where(conn, AMONG, [digests])
}

/// [`declared_chapters`], of the members that the clause `also` keeps too, under its
/// `params`.
fn declared_chapters_where(
    conn: &Connection,
    also: &str,
    params: impl rusqlite::Params,
) -> Result<HashMap<String, f64>, String> {
    let reading = |e: rusqlite::Error| format!("reading the declared chapter numbers: {e}");
    let mut statement = conn
        .prepare(&format!(
            "SELECT sha256, chapter_declared FROM member
             WHERE chapter_declared IS NOT NULL
               AND chapter_source IS NOT NULL AND chapter_source <> 'filename' {also}
             ORDER BY chapter_source = 'hand' DESC, id"
        ))
        .map_err(reading)?;
    let rows = statement
        .query_map(params, |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, f64>(1)?))
        })
        .map_err(reading)?;
    let mut declared = HashMap::new();
    for row in rows {
        let (sha256, number) = row.map_err(reading)?;
        declared.entry(sha256).or_insert(number);
    }
    Ok(declared)
}

#[cfg(test)]
mod tests;
