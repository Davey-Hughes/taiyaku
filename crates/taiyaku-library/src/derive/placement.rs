//! Placement by pages: a loose chapter in its series' entry anchors in the
//! volume its pages pair with and moves into that volume's group, under its
//! own edition key (§4 of
//! `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`).
//! It reads only the pairs [`chapter_matches::readable`] gives, so no chapter
//! is placed by its number, nor by a pair waiting on its chapter's lookup, and
//! only where one library with matching on reaches both of a pair's files.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::Connection;

use super::{Candidate, DeriveReport, Group, GroupKey, Setup, copy_sets};
use crate::chapter_matches::{self, ChapterPair};

/// A loose chapter anchored in a volume: what its move reads.
struct Anchor {
    /// The chapter's digest.
    chapter: String,
    /// The digest of the volume file its pair names.
    volume: String,
    /// The pair's C.
    c: f64,
    /// The entry group the chapter sits in.
    entry: GroupKey,
    /// The volume's group, which the chapter goes to.
    group: GroupKey,
    /// The chapter's edition key, in its entry and in the volume's group
    /// alike.
    key: String,
}

/// Move each loose chapter its readable pairs anchor out of its entry into
/// its volume's group, under its own key and keeping its place, so the
/// volume's edition of its chapters is in number order; then file each
/// edition they joined ([`file_joined`]).
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn place_chapters(
    conn: &Connection,
    mut groups: BTreeMap<GroupKey, Group>,
    setup: &Setup,
    report: &mut DeriveReport,
) -> Result<BTreeMap<GroupKey, Group>, String> {
    let anchors = anchors(
        &groups,
        &crate::matches::reach(conn)?,
        &chapter_matches::readable(conn)?,
        &Hands::read(conn)?,
    );
    // The pick counted each group's merges and spares as it stood; the groups
    // a placement changes are counted again once it is done.
    let touched: BTreeSet<GroupKey> = anchors
        .iter()
        .flat_map(|anchor| [anchor.entry.clone(), anchor.group.clone()])
        .collect();
    let before = counted_in(&groups, &touched);
    let mut joined: BTreeSet<(GroupKey, String)> = BTreeSet::new();
    for anchor in &anchors {
        if move_into(&mut groups, anchor) {
            // The grouping counted the chapter in its entry, once per primary,
            // and a primary is what moves, its byte copies with it: it leaves
            // that count for this one. Every derive moves it anew from its
            // pairs, so a standing placement is counted on each.
            report.chapters_in_entries = report.chapters_in_entries.saturating_sub(1);
            report.chapters_by_pages += 1;
            joined.insert((anchor.group.clone(), anchor.key.clone()));
        }
    }
    file_joined(conn, &mut groups, &joined, setup, report)?;
    let after = counted_in(&groups, &touched);
    report.merged = (report.merged + after.0).saturating_sub(before.0);
    report.spares = (report.spares + after.1).saturating_sub(before.1);
    groups.retain(|_, group| !group.editions.is_empty());
    Ok(groups)
}

/// The merges and spares [`copy_sets::counted`] counts in the groups
/// `touched` names.
fn counted_in(groups: &BTreeMap<GroupKey, Group>, touched: &BTreeSet<GroupKey>) -> (usize, usize) {
    touched
        .iter()
        .filter_map(|at| groups.get(at))
        .map(copy_sets::counted)
        .fold((0, 0), |(merged, spares), (m, s)| (merged + m, spares + s))
}

/// File each edition placed chapters joined that holds a copy of the volume
/// that is no chapter, whole or in parts: the chapters under one key are one
/// copy ([`copy_sets::copies_of`]), one more of that edition, which the copy
/// pick files (§4 of the chapters design). The volume's own file shows
/// whatever the chapters' pages ([`copy_sets::pick_edition`]), so they are its
/// spares, or an edition of their own where a library reaching them would
/// lose them (copies spec §5). An edition of chapters alone is one copy, every
/// file of which it shows, so the chapters joining it are members there.
///
/// # Errors
///
/// If the store refuses a read.
fn file_joined(
    conn: &Connection,
    groups: &mut BTreeMap<GroupKey, Group>,
    joined: &BTreeSet<(GroupKey, String)>,
    setup: &Setup,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let beside: Vec<&(GroupKey, String)> = joined
        .iter()
        .filter(|(at, key)| {
            groups
                .get(at)
                .and_then(|group| group.editions.get(key))
                .is_some_and(|candidates| copy_sets::copies_of(candidates).len() > 1)
        })
        .collect();
    if beside.is_empty() {
        return Ok(());
    }
    // Unlinked, so the chapters are spares by name, even beside a copy a
    // volume pair brought: that pair scored two volumes' pages, never theirs.
    let reading = copy_sets::Reading::unlinked(conn, &setup.frozen)?;
    let mut taken: BTreeMap<&GroupKey, BTreeSet<String>> = BTreeMap::new();
    for (at, key) in beside {
        let Some(group) = groups.get_mut(at) else {
            continue;
        };
        let taken = taken
            .entry(at)
            .or_insert_with(|| group.editions.keys().cloned().collect());
        // The files it finds waiting on a height are dropped: no height can
        // change what this edition shows, as a copy of chapters shows only
        // where every copy is one, so no pass need wait for one.
        copy_sets::pick_edition(conn, &reading, group, key, taken, report)?;
    }
    Ok(())
}

/// The works an admin gave a series by hand, read by the digests of the
/// members they hold. A hand title or volume is not read, as it titles or
/// numbers its work and leaves the series of the chapters in it alone (§4
/// "Hand wins").
#[derive(Default)]
struct Hands {
    /// Every such work's series, the one its `series_id` reads from the
    /// hand's, by the digest of each member it holds.
    series: HashMap<String, BTreeSet<String>>,
    /// The digest of each member a chapter entry's such work holds.
    entries: HashSet<String>,
}

impl Hands {
    /// # Errors
    ///
    /// If the store refuses the read.
    fn read(conn: &Connection) -> Result<Self, String> {
        let rows: Vec<(String, String, bool)> = conn
            .prepare(
                "SELECT m.sha256, s.sort_title, w.chapter_entry FROM member m
                   JOIN edition e ON e.id = m.edition_id
                   JOIN work w ON w.id = e.work_id
                   JOIN series s ON s.id = w.series_id
                  WHERE w.series_id_hand IS NOT NULL",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .map_err(|e| format!("reading which works an admin gave a series: {e}"))?;
        let mut hands = Self::default();
        for (sha256, series, entry) in rows {
            if entry {
                hands.entries.insert(sha256.clone());
            }
            hands.series.entry(sha256).or_default().insert(series);
        }
        Ok(hands)
    }
}

/// Every file `group` holds: each candidate and each of its spares.
fn files(group: &Group) -> impl Iterator<Item = &Candidate> {
    group.editions.values().flatten().flat_map(|candidate| {
        std::iter::once(candidate).chain(candidate.spares.iter().map(|spare| &spare.candidate))
    })
}

/// Whether an admin gave the entry group `entry`'s work a series by hand, so
/// that the entry keeps every loose chapter it holds and none anchors (§4
/// "Linking by hand": the link is a rule's literal `set_series`, [`held_in`]).
/// The hand sits on the entry's row: a chapter placed out of it would leave the
/// hand behind, and those left could lose the row, found by the series their
/// names read. Read from every file of the group, as `joins::held` reads one,
/// so a chapter new to the entry waits with the rest. A hand series on a
/// volume's work holds only the chapters in that work ([`held_in`]).
fn kept_by_hand(entry: &Group, hands: &Hands) -> bool {
    files(entry).any(|file| hands.entries.contains(&file.sha256))
}

/// The series a held chapter anchors in, `None` where nothing holds it (§4
/// "Hand wins"): where its file sits in a volume's work an admin gave a
/// series, the series that work stands in, as the work shows the hand's
/// series whatever its rules read; else, where a rule's literal `set_series`
/// named its series, its entry's, which is that series. A chapter whose file
/// sits in an entry's work an admin gave a series never comes here: its
/// entry keeps it ([`kept_by_hand`]).
fn held_in<'a>(
    chapter: &Candidate,
    entry: &'a GroupKey,
    hands: &'a Hands,
) -> Option<BTreeSet<&'a str>> {
    match hands.series.get(&chapter.sha256) {
        Some(series) => Some(series.iter().map(String::as_str).collect()),
        None => chapter
            .held_by_rule
            .then(|| entry.0.as_deref().into_iter().collect()),
    }
}

/// The series a volume group's work stands in: an admin's hand series where
/// its files sit in works that stand in one, as `joins::held` reads where a
/// group stands, else the series its files' names read. `None` where they
/// sit in works an admin gave two series, which no held chapter takes as its
/// own.
fn stands_in<'a>(at: &'a GroupKey, group: &Group, hands: &'a Hands) -> Option<&'a str> {
    let standing: BTreeSet<&str> = files(group)
        .filter_map(|file| hands.series.get(&file.sha256))
        .flatten()
        .map(String::as_str)
        .collect();
    match standing.len() {
        0 => at.0.as_deref(),
        1 => standing.into_iter().next(),
        _ => None,
    }
}

/// Each loose chapter's anchor, by its digest: the best of its pairs that
/// [`chapter_matches::anchors`] accepts whose volume file a group with a
/// volume, no range end and no entry holds as a member or spare that is no
/// chapter by its own reading, so no chapter is placed through another, and
/// that one library with matching on reaches with the chapter ([`matching`]).
/// A held chapter anchors only in a group standing in its series ([`held_in`],
/// [`stands_in`]); a chapter of an entry an admin gave a series has none
/// ([`kept_by_hand`]), nor one tied at the best C whose name reads neither volume.
fn anchors(
    groups: &BTreeMap<GroupKey, Group>,
    reach: &HashMap<i64, BTreeSet<i64>>,
    pairs: &[ChapterPair],
    hands: &Hands,
) -> Vec<Anchor> {
    let mut loose: HashMap<&str, (&GroupKey, &str, &Candidate)> = HashMap::new();
    let mut volumes: HashMap<&str, (&GroupKey, &Candidate)> = HashMap::new();
    let mut stands: BTreeMap<&GroupKey, Option<&str>> = BTreeMap::new();
    for (at, group) in groups {
        if group.entry {
            if kept_by_hand(group, hands) {
                continue;
            }
        } else {
            stands.insert(at, stands_in(at, group, hands));
        }
        for (key, candidates) in &group.editions {
            for candidate in candidates {
                if group.entry {
                    if candidate.place.is_some() {
                        loose.entry(candidate.sha256.as_str()).or_insert((
                            at,
                            key.as_str(),
                            candidate,
                        ));
                    }
                } else if group.volume.is_some() && group.through.is_none() {
                    let files = std::iter::once(candidate)
                        .chain(candidate.spares.iter().map(|spare| &spare.candidate));
                    for file in files.filter(|file| !file.is_chapter()) {
                        volumes.entry(file.sha256.as_str()).or_insert((at, file));
                    }
                }
            }
        }
    }
    // Each chapter's anchors at the best C read so far.
    let mut best: BTreeMap<&str, Vec<Anchor>> = BTreeMap::new();
    for pair in pairs.iter().map(|pair| &pair.new) {
        if !chapter_matches::anchors(pair) {
            continue;
        }
        let (Some(&(entry, key, chapter)), Some(&(group, volume))) = (
            loose.get(pair.chapter.as_str()),
            volumes.get(pair.other.as_str()),
        ) else {
            continue;
        };
        // A pair applies only where one library with matching on reaches
        // both its files, as a volume pair does (the chapters design's "One
        // library"). Read here, as the store keeps a pair past a library's
        // switch to matching off and past a directory's link or unlink.
        if matching(chapter, reach).is_disjoint(&matching(volume, reach)) {
            continue;
        }
        // Before the best C is read, so a held chapter takes its best pair
        // inside its series however much better one outside it scores.
        if held_in(chapter, entry, hands).is_some_and(|series| {
            !stands
                .get(group)
                .copied()
                .flatten()
                .is_some_and(|at| series.contains(at))
        }) {
            continue;
        }
        let anchor = Anchor {
            chapter: pair.chapter.clone(),
            volume: pair.other.clone(),
            c: pair.c,
            entry: entry.clone(),
            group: group.clone(),
            key: key.to_owned(),
        };
        let at_best = best.entry(pair.chapter.as_str()).or_default();
        match at_best.first().map(|first| anchor.c.total_cmp(&first.c)) {
            Some(Ordering::Less) => {}
            Some(Ordering::Equal) => at_best.push(anchor),
            None | Some(Ordering::Greater) => *at_best = vec![anchor],
        }
    }
    best.into_iter()
        .filter_map(|(chapter, tied)| {
            // Copies of one volume name one group, so they are no tie. Two
            // volume works at the best C are a tie the pages leave open,
            // which the chapter's name breaks only where it reads the volume
            // of one of them; no other number may (O765), so a name reading
            // neither leaves the chapter waiting in its entry. A name never
            // weighs against a higher C: only anchors at the best reach here.
            let tied = if one_group(&tied) {
                tied
            } else {
                let read = loose.get(chapter)?.2.volume_hint?.to_bits();
                let named: Vec<Anchor> = tied
                    .into_iter()
                    .filter(|anchor| {
                        groups
                            .get(&anchor.group)
                            .and_then(|group| group.volume)
                            .map(f64::to_bits)
                            == Some(read)
                    })
                    .collect();
                if !one_group(&named) {
                    return None;
                }
                named
            };
            // The smallest digest among copies of one volume, so every derive
            // agrees.
            tied.into_iter().min_by(|a, b| a.volume.cmp(&b.volume))
        })
        .collect()
}

/// Whether `tied` names one group, and at least one anchor.
fn one_group(tied: &[Anchor]) -> bool {
    tied.first()
        .is_some_and(|first| tied.iter().all(|anchor| anchor.group == first.group))
}

/// The libraries with matching on ([`crate::matches::reach`]) that reach
/// `file` through its directory or a copy's.
fn matching(file: &Candidate, reach: &HashMap<i64, BTreeSet<i64>>) -> BTreeSet<i64> {
    std::iter::once(file.root_id)
        .chain(file.copies.iter().map(|copy| copy.root_id))
        .filter_map(|root| reach.get(&root))
        .flatten()
        .copied()
        .collect()
}

/// The anchored chapter out of its entry's edition, and that edition's pick
/// with it once it holds nothing, into its volume's group under its key.
/// Whether it moved.
fn move_into(groups: &mut BTreeMap<GroupKey, Group>, anchor: &Anchor) -> bool {
    if !groups.contains_key(&anchor.group) {
        return false;
    }
    let Some(entry) = groups.get_mut(&anchor.entry) else {
        return false;
    };
    let Some(candidates) = entry.editions.get_mut(&anchor.key) else {
        return false;
    };
    let Some(at) = candidates
        .iter()
        .position(|candidate| candidate.sha256 == anchor.chapter)
    else {
        return false;
    };
    let chapter = candidates.remove(at);
    if candidates.is_empty() {
        entry.editions.remove(&anchor.key);
        entry.shown_by.remove(&anchor.key);
        entry.copy_of.remove(&anchor.key);
        entry.automatic.remove(&anchor.key);
    }
    let Some(volume) = groups.get_mut(&anchor.group) else {
        return false;
    };
    volume
        .editions
        .entry(anchor.key.clone())
        .or_default()
        .push(chapter);
    true
}

#[cfg(test)]
pub(in crate::derive) mod tests;
