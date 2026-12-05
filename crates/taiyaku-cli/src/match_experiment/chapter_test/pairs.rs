//! Which pairs the chapters test scores, and what two chapters are by their
//! names alone (`docs/superpowers/specs/2026-12-02-content-matching-chapters-test-design.md`,
//! "What is scored" and line 3's copies).

use std::collections::{BTreeMap, BTreeSet};

use super::super::manifest::{Kind, Manifest, Member, Split, split_of};
use super::members::in_no_held_volume;
use super::name::{Reading, read_name, same_number};

/// Why a pair is scored. A pair may have several reasons, and is scored once.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Family {
    /// A chapter against its own series' volumes, and against its leaders.
    OwnVolumes,
    /// A chapter the truth puts in no held volume, against every volume.
    EveryVolume,
    /// Two chapters reading one number and one extra mark, of any series.
    SameNumber,
    /// Two chapters of one series.
    SameSeries,
}

/// A chapter, a chapter range or numberless chapter, or an extra: the A side
/// of every family.
pub(super) fn chapter_kind(kind: Kind) -> bool {
    matches!(kind, Kind::Chapter | Kind::ChapterPack | Kind::Extra)
}

/// What a chapter is set against. Not `manifest::volume_like`, which counts
/// a collected edition and no pack or omnibus.
pub(super) fn volume_kind(kind: Kind) -> bool {
    matches!(kind, Kind::Volume | Kind::Pack | Kind::Omnibus)
}

fn reading(x: &Member) -> Reading {
    read_name(x.path.rsplit('/').next().unwrap_or(&x.path))
}

/// Every pair of `split`, each once as `(i, j)` with `i < j`, with all
/// the families that put it there. `leaders[i]` is member `i`'s lookup
/// leaders; a slice shorter than the members gives the rest none. A pair is
/// held out when either member is (`manifest::split_of`), so a dev chapter
/// against a held-out volume is scored only with the held-out pairs.
pub(super) fn pairs(
    m: &Manifest,
    leaders: &[Vec<usize>],
    split: Split,
) -> Vec<((usize, usize), BTreeSet<Family>)> {
    let ms = &m.members;
    let mut out: BTreeMap<(usize, usize), BTreeSet<Family>> = BTreeMap::new();
    let mut add = |i: usize, j: usize, family: Family| {
        if i != j && split_of(&ms[i], &ms[j]) == split {
            out.entry((i.min(j), i.max(j))).or_default().insert(family);
        }
    };
    let chapters: Vec<usize> = (0..ms.len())
        .filter(|&i| chapter_kind(ms[i].kind))
        .collect();
    let volumes: Vec<usize> = (0..ms.len()).filter(|&j| volume_kind(ms[j].kind)).collect();
    for &i in &chapters {
        let own = volumes.iter().filter(|&&j| ms[j].series == ms[i].series);
        let led = leaders.get(i).map_or(&[][..], Vec::as_slice);
        for &j in own.chain(led) {
            add(i, j, Family::OwnVolumes);
        }
        if in_no_held_volume(m, i) {
            for &j in &volumes {
                add(i, j, Family::EveryVolume);
            }
        }
    }
    let readings: Vec<Reading> = chapters.iter().map(|&i| reading(&ms[i])).collect();
    for (x, &i) in chapters.iter().enumerate() {
        for (y, &j) in chapters.iter().enumerate().skip(x + 1) {
            if same_number(&readings[x], &readings[y]) {
                add(i, j, Family::SameNumber);
            }
            if ms[i].series == ms[j].series {
                add(i, j, Family::SameSeries);
            }
        }
    }
    out.into_iter().collect()
}

/// Line 3's reading of two chapters by name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum CopyClass {
    /// One series, one whole number from 1 up and one extra mark.
    Copy,
    /// One series and one fractional or zero number: sources number their
    /// extras their own way, so the name cannot say.
    Unlabelled,
    /// One number in two series.
    Wrong,
    /// Two numbers, or a range or numberless chapter, which says no one
    /// number.
    DifferentNumber,
}

/// What members `a` and `b` are by their names, the same either way round.
pub(super) fn copy_class(m: &Manifest, a: usize, b: usize) -> CopyClass {
    let (x, y) = (&m.members[a], &m.members[b]);
    let (rx, ry) = (reading(x), reading(y));
    if !same_number(&rx, &ry) {
        CopyClass::DifferentNumber
    } else if x.series != y.series {
        CopyClass::Wrong
    } else if rx.number.is_some_and(|n| n >= 1.0 && n.fract() == 0.0) {
        CopyClass::Copy
    } else {
        CopyClass::Unlabelled
    }
}
