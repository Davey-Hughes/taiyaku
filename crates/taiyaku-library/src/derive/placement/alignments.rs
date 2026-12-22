//! Solver alignments between a volume's editions and the chapter editions
//! placed in it (§4 "Into a volume" and §7 of
//! `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`).

use std::collections::{BTreeMap, BTreeSet, HashMap};

use rusqlite::Connection;
use taiyaku_core::{PageRange, SolverInfo};

use super::Anchored;
use crate::chapter_matches::NewChapterPair;
use crate::derive::{DeriveReport, GroupKey, joins};

/// A member's position and length within its edition.
struct MemberSpan {
    ordinal: usize,
    offset: u32,
    pages: u32,
}

/// Every member of one edition, indexed by digest, with the edition's total
/// pages and whether every member is a chapter.
struct EditionMembers {
    total_pages: u32,
    all_chapters: bool,
    count: usize,
    by_sha256: HashMap<String, MemberSpan>,
}

/// Validated, edition-offset runs from one placed anchor against one volume
/// edition, waiting on direction and overlap resolution.
struct CandidateRuns {
    k_ordinal: usize,
    /// Paired edition-offset runs, built as `(chapter, volume)` and oriented
    /// to `(from, to)` once the alignment direction is chosen.
    runs: Vec<(PageRange, PageRange)>,
    floor: Option<f32>,
}

/// What one placed chapter reads onto its volume file: its pages as its pairs
/// number them, its runs, chapter pages to volume pages, and the lowest floor
/// among the pairs they came from.
struct Route {
    chapter_pages: u32,
    runs: Vec<(PageRange, PageRange)>,
    floor: Option<f32>,
}

/// Write one solver alignment between each chapter edition `anchored` names
/// and each edition holding, as a member, a volume file its anchors pair with,
/// offsetting every run by the pages of the members before its file. A copy
/// follower's runs are its copy pairs' carried onto its anchored copy's
/// ([`route`]), and taken as an anchor's are. Drop any other solver alignment
/// touching such a chapter edition, counted in `report.dropped_alignments`.
///
/// # Errors
///
/// If the store refuses a read or a write, or `anchored` names a group
/// `work_ids` lacks.
pub(in crate::derive) fn write_chapter_alignments(
    conn: &Connection,
    anchored: &[Anchored],
    work_ids: &BTreeMap<GroupKey, i64>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    if anchored.is_empty() {
        return Ok(());
    }
    let mut by_work: BTreeMap<i64, BTreeMap<&str, Vec<&Anchored>>> = BTreeMap::new();
    for anchor in anchored {
        let work_id = work_ids
            .get(&anchor.into)
            .copied()
            .ok_or_else(|| format!("no work was written for group {:?}", anchor.into))?;
        by_work
            .entry(work_id)
            .or_default()
            .entry(anchor.key.as_str())
            .or_default()
            .push(anchor);
    }
    for (work_id, by_key) in by_work {
        let editions = read_editions(conn, work_id)?;
        for (k_key, anchors) in by_key {
            let mut written_others: BTreeSet<String> = BTreeSet::new();
            if let Some(k_ed) = editions.get(k_key)
                && k_ed.all_chapters
            {
                let mut by_volume: BTreeMap<&str, Vec<CandidateRuns>> = BTreeMap::new();
                for (k_span, anchor) in anchors.into_iter().filter_map(|anchor| {
                    k_ed.by_sha256
                        .get(&anchor.chapter)
                        .map(|span| (span, anchor))
                }) {
                    let volume_editions: Vec<(&str, &MemberSpan)> = editions
                        .iter()
                        .filter(|(v_key, _)| v_key.as_str() != k_key)
                        .filter_map(|(v_key, v_ed)| {
                            v_ed.by_sha256
                                .get(&anchor.pair.new.other)
                                .map(|v_span| (v_key.as_str(), v_span))
                        })
                        .collect();
                    if volume_editions.is_empty() {
                        // No edition shows this volume file (it is a spare), so
                        // write no alignment from its runs.
                        report.unwritten_alignments += 1;
                        continue;
                    }
                    let pair = &anchor.pair.new;
                    let route = route(anchor);
                    for (v_key, v_span) in volume_editions {
                        let Some(route) = &route else {
                            report.unwritten_alignments += 1;
                            continue;
                        };
                        if route.chapter_pages != k_span.pages || pair.other_pages != v_span.pages {
                            report.unwritten_alignments += 1;
                            continue;
                        }
                        if route.runs.is_empty() {
                            continue;
                        }
                        let Some(shifted) = shift_runs(&route.runs, k_span, v_span) else {
                            report.unwritten_alignments += 1;
                            continue;
                        };
                        by_volume.entry(v_key).or_default().push(CandidateRuns {
                            k_ordinal: k_span.ordinal,
                            runs: shifted,
                            floor: route.floor,
                        });
                    }
                }

                for (v_key, candidates) in by_volume {
                    let from_is_v = joins::starts_at_a(conn, work_id, v_key, k_key)?;
                    let mut oriented: Vec<CandidateRuns> = candidates
                        .into_iter()
                        .map(|mut candidate| {
                            if from_is_v {
                                for (k, v) in &mut candidate.runs {
                                    std::mem::swap(k, v);
                                }
                            }
                            candidate
                                .runs
                                .sort_by_key(|(from, _)| (from.start, from.end));
                            candidate
                        })
                        .collect();
                    // Take anchors in from-side order before rejecting overlaps
                    // on either side, breaking ties by chapter ordinal.
                    oriented.sort_by_key(|candidate| {
                        let first = candidate
                            .runs
                            .first()
                            .map_or((u32::MAX, u32::MAX), |(from, _)| (from.start, from.end));
                        (first.0, first.1, candidate.k_ordinal)
                    });

                    let mut accepted: Vec<(PageRange, PageRange)> = Vec::new();
                    let mut lowest_floor: Option<f32> = None;
                    for candidate in oriented {
                        if overlaps_any(&candidate.runs, &accepted) {
                            report.unwritten_alignments += 1;
                            continue;
                        }
                        accepted.extend(candidate.runs);
                        if let Some(floor) = candidate.floor {
                            lowest_floor = Some(match lowest_floor {
                                Some(lowest) => lowest.min(floor),
                                None => floor,
                            });
                        }
                    }
                    if accepted.is_empty() {
                        continue;
                    }
                    let (from_key, to_key) = if from_is_v {
                        (v_key, k_key)
                    } else {
                        (k_key, v_key)
                    };
                    let (from_layout, reading) = joins::layout(conn, work_id, from_key)?;
                    let (to_layout, _) = joins::layout(conn, work_id, to_key)?;
                    let solver = lowest_floor.map(|floor| SolverInfo {
                        hash: joins::SOLVER_HASH.to_owned(),
                        floor,
                    });
                    let alignment = joins::solved(
                        &accepted,
                        (from_key, &from_layout),
                        (to_key, &to_layout),
                        reading,
                        solver,
                    );
                    crate::import::put_solver_alignment(conn, work_id, &alignment)?;
                    written_others.insert(v_key.to_owned());
                }
            }

            drop_other_solver_alignments(conn, work_id, k_key, &written_others, report)?;
        }
    }
    Ok(())
}

/// `anchor`'s [`Route`]: an anchor's pair as stored, or a follower's copy
/// pairs and then its anchored copy's pair, each page carried through each
/// copy in turn. A page a pair leaves unpaired reads on no run. A follower's
/// is `None` where two pairs number one copy's pages differently or
/// [`page_map`] refuses any of its pairs, the anchor's included, as decision 6
/// refuses an anchor's pair counting other pages than its files hold;
/// [`shift_runs`] checks an anchor's own runs, and not their lengths, which
/// the scan's `volume_match::page_runs` always makes equal.
fn route(anchor: &Anchored) -> Option<Route> {
    let pair = &anchor.pair.new;
    let Some(first) = anchor.through.first() else {
        return Some(Route {
            chapter_pages: pair.chapter_pages,
            runs: pair.runs.clone(),
            floor: pair.floor,
        });
    };
    let mut pages: BTreeMap<u32, u32> = (0..first.chapter_pages).map(|page| (page, page)).collect();
    let mut along = first.chapter_pages;
    let mut floor: Option<f32> = None;
    for step in anchor.through.iter().chain(std::iter::once(pair)) {
        if step.chapter_pages != along {
            return None;
        }
        let onto = page_map(step)?;
        pages = pages
            .into_iter()
            .filter_map(|(page, at)| onto.get(&at).map(|&to| (page, to)))
            .collect();
        along = step.other_pages;
        floor = match (floor, step.floor) {
            (Some(lowest), Some(this)) => Some(lowest.min(this)),
            (lowest, this) => lowest.or(this),
        };
    }
    let mut runs: Vec<(PageRange, PageRange)> = Vec::new();
    for (page, to) in pages {
        match runs.last_mut() {
            Some((from, onto)) if from.end + 1 == page && onto.end + 1 == to => {
                from.end = page;
                onto.end = to;
            }
            _ => runs.push((PageRange::new(page, page), PageRange::new(to, to))),
        }
    }
    Some(Route {
        chapter_pages: first.chapter_pages,
        runs,
        floor,
    })
}

/// The page of `pair`'s other side each page of its chapter side reads on,
/// `None` where a run leaves either side's pages, the two sides of a run differ
/// in length, or a page is paired twice on either side.
fn page_map(pair: &NewChapterPair) -> Option<BTreeMap<u32, u32>> {
    let mut onto = BTreeMap::new();
    let mut taken = BTreeSet::new();
    for &(from, to) in &pair.runs {
        if from.end >= pair.chapter_pages || to.end >= pair.other_pages || from.len() != to.len() {
            return None;
        }
        for k in 0..from.len() {
            if onto.insert(from.start + k, to.start + k).is_some() || !taken.insert(to.start + k) {
                return None;
            }
        }
    }
    Some(onto)
}

/// Every edition of `work_id` that holds at least one member, with each
/// member's page offset and count in ordinal order.
fn read_editions(
    conn: &Connection,
    work_id: i64,
) -> Result<BTreeMap<String, EditionMembers>, String> {
    let rows: Vec<(String, String, i64, Option<bool>)> = conn
        .prepare_cached(
            "SELECT e.key, m.sha256, m.pages, m.copy_chapter
               FROM edition e
               JOIN member m ON m.edition_id = e.id
              WHERE e.work_id = ?1
              ORDER BY e.key, m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map([work_id], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
            })?
            .collect()
        })
        .map_err(|e| format!("reading the members of work {work_id}: {e}"))?;

    let mut editions: BTreeMap<String, EditionMembers> = BTreeMap::new();
    for (key, sha256, pages_i64, copy_chapter) in rows {
        let pages = u32::try_from(pages_i64)
            .map_err(|_| format!("member pages {pages_i64} out of range on work {work_id}"))?;
        let edition = editions.entry(key).or_insert_with(|| EditionMembers {
            total_pages: 0,
            all_chapters: true,
            count: 0,
            by_sha256: HashMap::new(),
        });
        let offset = edition.total_pages;
        let ordinal = edition.count;
        edition.total_pages = edition
            .total_pages
            .checked_add(pages)
            .ok_or_else(|| format!("edition pages overflow on work {work_id}"))?;
        edition.count += 1;
        edition.all_chapters &= copy_chapter == Some(true);
        edition.by_sha256.entry(sha256).or_insert(MemberSpan {
            ordinal,
            offset,
            pages,
        });
    }
    Ok(editions)
}

/// Shift an anchor's runs onto the two editions' page coordinates, returning
/// `None` if any run falls outside its file's pages or overlaps another run
/// from the same anchor.
fn shift_runs(
    runs: &[(PageRange, PageRange)],
    k_span: &MemberSpan,
    v_span: &MemberSpan,
) -> Option<Vec<(PageRange, PageRange)>> {
    let mut shifted: Vec<(PageRange, PageRange)> = Vec::with_capacity(runs.len());
    for &(chap, vol) in runs {
        if chap.end >= k_span.pages || vol.end >= v_span.pages {
            return None;
        }
        let sk = PageRange::new(
            k_span.offset.checked_add(chap.start)?,
            k_span.offset.checked_add(chap.end)?,
        );
        let sv = PageRange::new(
            v_span.offset.checked_add(vol.start)?,
            v_span.offset.checked_add(vol.end)?,
        );
        if shifted
            .iter()
            .any(|&(ek, ev)| ranges_overlap(sk, ek) || ranges_overlap(sv, ev))
        {
            return None;
        }
        shifted.push((sk, sv));
    }
    Some(shifted)
}

fn overlaps_any(candidate: &[(PageRange, PageRange)], existing: &[(PageRange, PageRange)]) -> bool {
    candidate.iter().any(|&(c_from, c_to)| {
        existing
            .iter()
            .any(|&(e_from, e_to)| ranges_overlap(c_from, e_from) || ranges_overlap(c_to, e_to))
    })
}

fn ranges_overlap(a: PageRange, b: PageRange) -> bool {
    a.start <= b.end && b.start <= a.end
}

/// Drop every solver alignment touching `k_key` on `work_id` whose other side
/// is not in `written_others`, counting each drop once.
fn drop_other_solver_alignments(
    conn: &Connection,
    work_id: i64,
    k_key: &str,
    written_others: &BTreeSet<String>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let existing: Vec<(String, String)> = conn
        .prepare_cached(
            "SELECT from_key, to_key FROM alignment
              WHERE work_id = ?1 AND by = 'solver' AND ?2 IN (from_key, to_key)",
        )
        .and_then(|mut stmt| {
            stmt.query_map(rusqlite::params![work_id, k_key], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?
            .collect()
        })
        .map_err(|e| {
            format!(
                "reading the solver's alignments of chapter edition `{k_key}` of work \
                 {work_id}: {e}"
            )
        })?;
    for (from, to) in existing {
        let other = if from == k_key { &to } else { &from };
        if !written_others.contains(other)
            && joins::drop_solver_alignment(conn, work_id, &from, &to)?
        {
            report.dropped_alignments += 1;
        }
    }
    Ok(())
}
