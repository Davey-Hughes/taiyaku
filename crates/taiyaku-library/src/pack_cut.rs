//! Whether a range-named pack is cut into one piece per volume, decided from
//! the stretches its candidates align over. Design:
//! `docs/superpowers/specs/2026-11-22-content-matching-pack-cuts-design.md`, §4.
//!
//! Pure, and in this crate rather than the serve crate that finds the
//! stretches, so derive can decide a cut from stored stretches.

use crate::matches::PACK_BAR;

/// One candidate's stretch of a pack, `first..=last` in the pack's pages
/// (archive entries, from 0). A stretch below [`PACK_BAR`] is carried only so
/// a refusal can name the best C.
#[derive(Debug, Clone, PartialEq)]
pub struct Stretch {
    /// The candidate's volume number.
    pub volume: f64,
    /// The candidate's key.
    pub partner: String,
    pub c: f64,
    pub first: u32,
    pub last: u32,
}

/// One volume's piece of a cut pack: `pages` pages of the pack from `first`.
#[derive(Debug, Clone, PartialEq)]
pub struct Piece {
    pub volume: f64,
    pub first: u32,
    pub pages: u32,
    /// The candidates whose stretches the piece holds, sorted.
    pub partners: Vec<String>,
    /// The highest C among those stretches.
    pub c: f64,
}

/// Why a pack stays whole.
#[derive(Debug, Clone, PartialEq)]
pub enum Whole {
    /// A number of the range has no stretch at the bar; `best_c` is the
    /// highest C of its stretches below it, if it has any.
    NoStretch { volume: f64, best_c: Option<f64> },
    /// A stretch at the bar is of a volume the range does not number, so the
    /// pack is not what its name says.
    OutsideRange { volume: f64, partner: String },
    /// Stretches of two volumes share a page; `first` is the volume whose
    /// stretch opens earlier.
    Overlap { first: f64, second: f64 },
}

/// A pack's cut, or why it has none.
#[derive(Debug, Clone, PartialEq)]
pub enum Cut {
    /// In page order; together they hold every page of the pack once. None for
    /// a range with no whole number in it, where no stretch can be missing.
    Pieces(Vec<Piece>),
    Whole(Whole),
}

/// The cut of a pack of `pages` pages named for volumes `range.0..=range.1`,
/// from its candidates' `stretches`, each inside the pack's pages. It stands
/// only if each whole number of the range has a stretch at the bar, no stretch
/// at the bar has another number, and no two volumes' stretches share a page.
/// A piece opens where its stretch does, so its cover is a page that aligned
/// with its volume; the pages before the first stretch go with the first
/// piece, a gap with the piece before it.
#[must_use]
pub fn cut(range: (f64, f64), pages: u32, stretches: &[Stretch]) -> Cut {
    let numbered = |volume: f64| volume.fract() == 0.0 && range.0 <= volume && volume <= range.1;
    let mut kept: Vec<&Stretch> = stretches.iter().filter(|s| s.c >= PACK_BAR).collect();
    kept.sort_by_key(|s| s.first);
    if let Some(odd) = kept.iter().find(|s| !numbered(s.volume)) {
        return Cut::Whole(Whole::OutsideRange {
            volume: odd.volume,
            partner: odd.partner.clone(),
        });
    }
    let merged = merged(&kept);
    let mut number = range.0.ceil();
    while number <= range.1 {
        let of_number = |volume: f64| volume.total_cmp(&number).is_eq();
        if !merged.iter().any(|m| of_number(m.volume)) {
            // With none of this number's stretches at the bar, all are below.
            let best_c = (stretches.iter())
                .filter(|s| of_number(s.volume))
                .map(|s| s.c)
                .reduce(f64::max);
            return Cut::Whole(Whole::NoStretch {
                volume: number,
                best_c,
            });
        }
        number += 1.0;
    }
    // In page order, a page shared by any two is shared by two neighbours;
    // one volume's merged stretches share none, so these are two volumes.
    if let Some(pair) = merged.windows(2).find(|pair| pair[1].first <= pair[0].last) {
        return Cut::Whole(Whole::Overlap {
            first: pair[0].volume,
            second: pair[1].volume,
        });
    }
    let ends: Vec<u32> = (merged.iter().skip(1).map(|m| m.first))
        .chain([pages])
        .collect();
    let pieces = (merged.into_iter().zip(ends).enumerate())
        .map(|(at, (m, end))| {
            let first = if at == 0 { 0 } else { m.first };
            Piece {
                volume: m.volume,
                first,
                pages: end - first,
                partners: m.partners,
                c: m.c,
            }
        })
        .collect();
    Cut::Pieces(pieces)
}

/// One volume's stretches that share pages, as one.
struct Merged {
    volume: f64,
    first: u32,
    last: u32,
    partners: Vec<String>,
    c: f64,
}

/// `kept` in page order with each volume's stretches that share a page
/// merged into the union of their pages, every partner, the highest C.
fn merged(kept: &[&Stretch]) -> Vec<Merged> {
    let mut by_volume = kept.to_vec();
    by_volume.sort_by(|a, b| a.volume.total_cmp(&b.volume).then(a.first.cmp(&b.first)));
    let mut merged: Vec<Merged> = Vec::new();
    for stretch in by_volume {
        match merged.last_mut() {
            Some(m) if m.volume.total_cmp(&stretch.volume).is_eq() && stretch.first <= m.last => {
                m.last = m.last.max(stretch.last);
                m.partners.push(stretch.partner.clone());
                m.c = m.c.max(stretch.c);
            }
            _ => merged.push(Merged {
                volume: stretch.volume,
                first: stretch.first,
                last: stretch.last,
                partners: vec![stretch.partner.clone()],
                c: stretch.c,
            }),
        }
    }
    for m in &mut merged {
        m.partners.sort();
        m.partners.dedup();
    }
    merged.sort_by(|a, b| a.first.cmp(&b.first).then(a.volume.total_cmp(&b.volume)));
    merged
}

#[cfg(test)]
mod tests;
