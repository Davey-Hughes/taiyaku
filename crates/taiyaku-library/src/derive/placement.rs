//! Placement by pages: a loose chapter in its series' entry anchors in the
//! volume its pages pair with and moves into that volume's group, under its
//! own edition key, with any loose copies that can follow it (§4 of
//! `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`).
//! It reads only the pairs [`chapter_matches::readable`] gives, so no chapter
//! is placed by its number, nor by a pair waiting on its chapter's lookup, and
//! only where one library with matching on reaches both of a pair's files.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};

use rusqlite::Connection;

use super::{
    Between, Candidate, DeriveReport, Group, GroupKey, Mode, Setup, between_key, canonical_bits,
    chapter_entry_key, copy_sets, joins, measure_files, reaching_of,
};
use crate::chapter_entry::{self, Place};
use crate::chapter_matches::{self, ChapterPair, NewChapterPair};
use crate::chapter_placements::{self, HandPlacement};
use crate::copies::How;
use crate::progress::Watch;

/// Each anchor whose chapter went to its volume's group as a member of an
/// edition of its own, keyed as `derive_in` writes the group, and the copy
/// followers aligned there, each of which reaches its volume through an anchor
/// of its copy set.
pub(super) struct Anchored {
    pub chapter: String,
    pub key: String,
    pub into: GroupKey,
    /// The anchor's own pair, or for a follower its anchored copy's.
    pub pair: ChapterPair,
    /// Empty for an anchor. For a follower, the copy pairs linking it to that
    /// anchored copy, in turn from the follower, each turned to name first the
    /// copy nearer the follower, so its pages reach the volume's through each
    /// copy's (O910).
    pub through: Vec<NewChapterPair>,
}

/// What [`place_chapters`] answers.
pub(super) struct Placement {
    pub groups: BTreeMap<GroupKey, Group>,
    /// The path of every file whose group an early pass leaves for a page
    /// height the store lacks ([`super::fill::early_writes`]), beside those the
    /// copy pick answers ([`copy_sets::Picked::unmeasured`]).
    pub unmeasured: HashSet<String>,
    pub anchored: Vec<Anchored>,
    /// The set each chapter's copy pairs alone put it in, by digest, those split
    /// among them, which tells [`super::retire`] a spare by number from one by
    /// pages.
    pub by_number: HashMap<String, usize>,
}

/// A loose chapter anchored in a volume and the pair that placed it.
struct Anchor {
    movement: ChapterMove,
    pair: ChapterPair,
}

/// A move out of a chapter entry into a volume, by the chapter's own pages
/// or through an anchored copy.
struct ChapterMove {
    /// The chapter's digest.
    chapter: String,
    /// The entry group the chapter sits in.
    entry: GroupKey,
    /// The volume's group, which the chapter goes to.
    group: GroupKey,
    /// The chapter's edition key, in its entry and in the volume's group
    /// alike.
    key: String,
}

/// A loose chapter placed in a volume by hand, with its optional qualifying
/// volume pair into that target volume and whether it shares a library with it.
struct HandMove {
    movement: ChapterMove,
    pair: Option<ChapterPair>,
    shares_library: bool,
}

/// Move hand-placed chapters, anchors and the copies that follow them out of
/// their entries into their volumes' groups, under their own keys and keeping
/// their places, so each volume's edition of its chapters is in number order.
/// Loose chapters follow their directory's placements into the leading series'
/// entry, and unanchored copy-linked series merge into one entry, before linked
/// chapters in each edition are reduced to one shown copy per set where
/// libraries allow it. Then file each edition the placed chapters joined
/// ([`file_joined`]).
///
/// # Errors
///
/// If the store refuses a read or a write.
pub(super) fn place_chapters(
    conn: &Connection,
    mut groups: BTreeMap<GroupKey, Group>,
    setup: &Setup,
    watch: &dyn Watch,
    mode: Mode,
    report: &mut DeriveReport,
) -> Result<Placement, String> {
    let reach = crate::matches::reach(conn)?;
    let pairs = chapter_matches::readable(conn)?;
    let hands = Hands::read(conn)?;
    let placements = chapter_placements::read_all(conn)?;
    let volumes = volume_files(&groups);
    let hand_moves = hand_placements(
        &groups,
        &placements,
        &volumes,
        &reach,
        &pairs,
        &setup.reaching,
        &hands,
    );
    let hand_chapters: HashSet<&str> = hand_moves
        .iter()
        .map(|hand| hand.movement.chapter.as_str())
        .collect();
    let anchors = anchors(&groups, &volumes, &reach, &pairs, &hands, &hand_chapters);
    let loose = loose_chapters(&groups);
    let links = copy_links(&loose, &pairs, &reach);
    let by_hand = chapter_entry::numbered_by_hand(conn)?;
    let by_pages = links_by_pages(&loose, &links, &pairs, &anchors, &by_hand, &reach);
    let sets = chapter_copy_sets(&links, &by_pages);
    // By number alone: a link by pages joins two chapters their own pages
    // placed, and a copy of the one in another volume would hold back a
    // follower of the other.
    let by_number = chapter_copy_sets(&links, &[]);
    let followers = followers(
        &groups,
        &by_number,
        &hand_moves,
        &anchors,
        &volumes,
        &reach,
        &setup.reaching,
        &hands,
    );
    // The pick counted each group as it stood, including entries whose
    // copies can be set aside even when no anchor moves a chapter.
    let before = counted_in(&groups);
    let mut joined: BTreeSet<(GroupKey, String)> = BTreeSet::new();
    // Read where the volumes stand before moved chapters can bring in hands
    // from the works that held them on the last derive.
    let mut standing = BTreeMap::new();
    for movement in hand_moves
        .iter()
        .map(|hand| &hand.movement)
        .chain(anchors.iter().map(|anchor| &anchor.movement))
        .chain(&followers)
    {
        let at = &movement.group;
        standing
            .entry(at.clone())
            .or_insert_with(|| stands_in(at, &groups[at], &hands).map(str::to_owned));
    }
    let mut tallies = joins::Tallies::new();
    let mut moved_anchors = Vec::new();
    let mut record_move = |movement: &ChapterMove, tally: bool, by_hand: bool| -> bool {
        let ChapterMove {
            chapter,
            entry,
            group,
            key,
        } = movement;
        let Some(chapter) = move_into(&mut groups, chapter, entry, group, key) else {
            return false;
        };
        if tally && let Some(series) = &standing[group] {
            let (root, parent, own) = joins::origin(chapter, entry.0.as_deref());
            *tallies
                .entry((root, parent.to_owned(), own.map(str::to_owned)))
                .or_default()
                .entry(Some(series.clone()))
                .or_default() += 1;
        }
        // The grouping counted the chapter in its entry, once per primary,
        // and a primary is what moves, its byte copies with it: it leaves
        // that count for this one. Every derive moves it anew from its
        // pairs or hand placements, so a standing placement is counted on each.
        report.chapters_in_entries = report.chapters_in_entries.saturating_sub(1);
        if by_hand {
            report.chapters_by_hand += 1;
        } else {
            report.chapters_by_pages += 1;
        }
        joined.insert((group.clone(), key.clone()));
        true
    };
    for hand in hand_moves {
        if record_move(&hand.movement, hand.shares_library, true)
            && let Some(pair) = hand.pair
        {
            moved_anchors.push(Anchor {
                movement: hand.movement,
                pair,
            });
        }
    }
    for anchor in anchors {
        if record_move(&anchor.movement, true, false) {
            moved_anchors.push(anchor);
        }
    }
    for movement in &followers {
        record_move(movement, true, false);
    }
    follow_directories(conn, &mut groups, &tallies, setup, &hands)?;
    merge_unanchored_copy_series(conn, &mut groups, &sets, setup, &hands)?;
    let sets_of = (&sets, &by_number);
    let unmeasured = pick_chapter_copies(conn, &mut groups, sets_of, setup, watch, mode, report)?;
    file_joined(conn, &mut groups, &joined, setup, report)?;
    place_spare_chapters(&mut groups, &moved_anchors);
    split_between_volumes(&mut groups, setup, &hands, report);
    let after = counted_in(&groups);
    report.merged = (report.merged + after.0).saturating_sub(before.0);
    report.spares = (report.spares + after.1).saturating_sub(before.1);
    groups.retain(|_, group| !group.editions.is_empty());
    let by_chapter: HashMap<&str, &Anchor> = moved_anchors
        .iter()
        .map(|anchor| (anchor.movement.chapter.as_str(), anchor))
        .collect();
    let mut shown_followers: Vec<(usize, usize, Anchored)> = followers
        .iter()
        .filter_map(|movement| {
            let (key, at) = chapter_edition_holding(&groups, movement)?;
            let &set = sets.get(movement.chapter.as_str())?;
            let (anchor, through) = copy_route(movement, &links, &by_chapter)?;
            Some((
                set,
                at,
                Anchored {
                    chapter: movement.chapter.clone(),
                    key,
                    into: movement.group.clone(),
                    pair: anchor.pair.clone(),
                    through,
                },
            ))
        })
        .collect();
    let mut anchored: Vec<Anchored> = moved_anchors
        .into_iter()
        .filter_map(|anchor| {
            let (key, _) = chapter_edition_holding(&groups, &anchor.movement)?;
            Some(Anchored {
                chapter: anchor.movement.chapter,
                key,
                into: anchor.movement.group,
                pair: anchor.pair,
                through: Vec::new(),
            })
        })
        .collect();
    // A follower's volume pages are some of its anchor's, which are those of
    // every chapter linked to that anchor by pages, so it is left out beside an
    // anchor of its set or a follower of it shown before (O910).
    let mut aligned_sets: BTreeSet<(GroupKey, String, usize)> = anchored
        .iter()
        .filter_map(|anchor| {
            let &set = sets.get(anchor.chapter.as_str())?;
            Some((anchor.into.clone(), anchor.key.clone(), set))
        })
        .collect();
    shown_followers.sort_by(|(_, a_at, a), (_, b_at, b)| {
        (&a.into, &a.key, a_at).cmp(&(&b.into, &b.key, b_at))
    });
    for (set, _, follower) in shown_followers {
        if aligned_sets.insert((follower.into.clone(), follower.key.clone(), set)) {
            anchored.push(follower);
        }
    }
    // A pair split links nothing here, but a spare it made is one by number.
    let split = chapter_matches::split_copies(conn)?;
    let split: Vec<(&str, &str)> = split
        .iter()
        .map(|pair| &pair.new)
        .filter(|pair| chapter_matches::links_copies(pair))
        .map(|pair| (pair.chapter.as_str(), pair.other.as_str()))
        .collect();
    let by_number = chapter_copy_sets(&links, &split)
        .into_iter()
        .map(|(chapter, set)| (chapter.to_owned(), set))
        .collect();
    Ok(Placement {
        groups,
        unmeasured,
        anchored,
        by_number,
    })
}

/// The key of the edition of `movement`'s group that holds its chapter as a
/// member and holds only chapters, and the chapter's place among its members
/// as they are shown, in page order, where `groups` keeps them in the order
/// they moved in: a chapter filed as a spare, or a member beside a volume's own
/// file, has no runs of its own to write.
fn chapter_edition_holding(
    groups: &BTreeMap<GroupKey, Group>,
    movement: &ChapterMove,
) -> Option<(String, usize)> {
    groups
        .get(&movement.group)?
        .editions
        .iter()
        .filter(|(_, candidates)| candidates.iter().all(Candidate::is_chapter))
        .find_map(|(key, candidates)| {
            super::in_page_order(candidates)
                .iter()
                .position(|candidate| candidate.sha256 == movement.chapter)
                .map(|at| (key.clone(), at))
        })
}

/// The anchor nearest the follower `movement` over its copy links, and the
/// copy pairs leading to it from the follower, each turned to name first the
/// copy nearer the follower; `None` where no anchor of its set moved. Nearest
/// by the fewest links, then by the digest order of the copies along the way,
/// the one nearer the follower first ([`copy_links`] sorts each copy's
/// links), so a derive takes the same route as the last. A link by pages
/// ([`links_by_pages`]) is on no route: it joins two anchors, and a route ends
/// at the first.
fn copy_route<'a>(
    movement: &ChapterMove,
    links: &BTreeMap<&str, Vec<(&str, &NewChapterPair)>>,
    anchors: &HashMap<&str, &'a Anchor>,
) -> Option<(&'a Anchor, Vec<NewChapterPair>)> {
    let start = movement.chapter.as_str();
    let mut seen = HashSet::from([start]);
    let mut reached_by: HashMap<&str, (&str, &NewChapterPair)> = HashMap::new();
    let mut pending = VecDeque::from([start]);
    while let Some(at) = pending.pop_front() {
        // Every placed copy of a follower's set moved into the follower's
        // group ([`followers`]), so any anchor reached is there; a follower is
        // no anchor, so the start is never one.
        if let Some(&anchor) = anchors.get(at) {
            let mut through = Vec::new();
            let mut to = at;
            while to != start {
                let (from, pair) = reached_by[to];
                through.push(if pair.chapter == from {
                    pair.clone()
                } else {
                    pair.turned()
                });
                to = from;
            }
            through.reverse();
            return Some((anchor, through));
        }
        for &(next, pair) in links.get(at).into_iter().flatten() {
            if seen.insert(next) {
                reached_by.insert(next, (at, pair));
                pending.push_back(next);
            }
        }
    }
    None
}

/// Move loose chapters to the entry their origin leads to, keeping the
/// chapter's own edition key and its primary directory's library reach.
fn follow_directories(
    conn: &Connection,
    groups: &mut BTreeMap<GroupKey, Group>,
    tallies: &joins::Tallies,
    setup: &Setup,
    hands: &Hands,
) -> Result<(), String> {
    let leads = joins::leads(tallies);
    if leads.is_empty() {
        return Ok(());
    }
    // Decide from the entries as they stand, so arrivals cannot follow twice
    // or change whether another chapter's entry is held.
    let mut following = Vec::new();
    for (entry, group) in groups.iter() {
        if !group.entry || kept_by_hand(group, hands) {
            continue;
        }
        let own = entry.0.as_deref();
        for (key, chapters) in &group.editions {
            for chapter in chapters {
                if chapter.held_by_rule || hands.series.contains_key(&chapter.sha256) {
                    continue;
                }
                if let Some(series) = leads
                    .get(&joins::origin(chapter, own))
                    .and_then(|series| series.as_deref())
                    && Some(series) != own
                {
                    following.push((
                        entry.clone(),
                        key.clone(),
                        chapter.sha256.clone(),
                        chapter.root_id,
                        series,
                    ));
                }
            }
        }
    }
    if following.is_empty() {
        return Ok(());
    }
    let held_addresses = held_entry_addresses(conn)?;
    for (entry, key, chapter, root, series) in following {
        let libraries = reaching_of(&setup.reaching, root);
        let at = chapter_entry_key(series, libraries.to_vec());
        let address = (!libraries.is_empty()).then(|| chapter_entry::address(libraries));
        // An admin-held entry can be found at this address or by its files.
        // Adding a follower there would make its whole origin look held on
        // the next derive and block the chapters that anchored.
        if held_addresses.contains(&(series.to_owned(), address.clone()))
            || groups
                .get(&at)
                .is_some_and(|group| kept_by_hand(group, hands))
        {
            continue;
        }
        groups.entry(at.clone()).or_insert_with(|| Group {
            series: Some(series.to_owned()),
            volume: None,
            through: None,
            issue: None,
            reading_place: None,
            no_volume: false,
            entry: true,
            between: None,
            entry_address: address,
            editions: BTreeMap::new(),
            shown_by: BTreeMap::new(),
            copy_of: BTreeMap::new(),
            automatic: BTreeMap::new(),
            hub_hint: None,
        });
        move_into(groups, &chapter, &entry, &at, &key);
    }
    Ok(())
}

/// The `(sort_title, entry_libraries)` addresses of chapter entries whose
/// series an admin set by hand.
///
/// # Errors
///
/// If the store refuses the read.
pub(super) fn held_entry_addresses(
    conn: &Connection,
) -> Result<HashSet<(String, Option<String>)>, String> {
    conn.prepare(
        "SELECT s.sort_title, w.entry_libraries FROM work w
           JOIN series s ON s.id = w.series_id
          WHERE w.chapter_entry = 1 AND w.series_id_hand IS NOT NULL",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect()
    })
    .map_err(|e| format!("reading chapter entry addresses held by hand: {e}"))
}

type Origin = (i64, String, Option<String>);

#[derive(Default)]
struct OriginInfo {
    series: Option<String>,
    loose_count: usize,
    has_rule_hold: bool,
    chapters: Vec<(GroupKey, String, String, i64)>,
}

/// Merge the unanchored loose chapters one copy set joins, by number or by
/// pages, so they share one winning series' chapter entry before copy folding
/// runs.
fn merge_unanchored_copy_series(
    conn: &Connection,
    groups: &mut BTreeMap<GroupKey, Group>,
    sets: &HashMap<&str, usize>,
    setup: &Setup,
    hands: &Hands,
) -> Result<(), String> {
    if sets.is_empty() {
        return Ok(());
    }
    let volume_bearing: HashSet<String> = groups
        .iter()
        .filter(|(_, group)| {
            !group.entry && group.between.is_none() && effective_volume(group, hands).is_some()
        })
        .filter_map(|(key, group)| stands_in(key, group, hands).map(str::to_owned))
        .collect();

    let mut origin_index: BTreeMap<Origin, usize> = BTreeMap::new();
    let mut origins: Vec<OriginInfo> = Vec::new();
    let mut by_set: BTreeMap<usize, Vec<(usize, String)>> = BTreeMap::new();
    for (entry, group) in groups.iter() {
        // Admin-held entries neither move nor act as magnets for other series.
        if !group.entry || kept_by_hand(group, hands) {
            continue;
        }
        let own = entry.0.as_deref();
        for (key, chapters) in &group.editions {
            for chapter in chapters {
                let (root, parent, own_series) = joins::origin(chapter, own);
                let origin = (root, parent.to_owned(), own_series.map(str::to_owned));
                let idx = *origin_index.entry(origin).or_insert_with(|| {
                    let idx = origins.len();
                    origins.push(OriginInfo {
                        series: own_series.map(str::to_owned),
                        ..OriginInfo::default()
                    });
                    idx
                });
                let info = &mut origins[idx];
                info.loose_count += 1;
                if chapter.held_by_rule {
                    info.has_rule_hold = true;
                } else if !hands.series.contains_key(&chapter.sha256) {
                    info.chapters.push((
                        entry.clone(),
                        key.clone(),
                        chapter.sha256.clone(),
                        chapter.root_id,
                    ));
                }
                if let Some(&set) = sets.get(chapter.sha256.as_str()) {
                    by_set
                        .entry(set)
                        .or_default()
                        .push((idx, chapter.sha256.clone()));
                }
            }
        }
    }
    if origins.len() < 2 {
        return Ok(());
    }

    let mut adjacent: Vec<BTreeSet<usize>> = vec![BTreeSet::new(); origins.len()];
    let mut linked_chapters: Vec<BTreeSet<String>> = vec![BTreeSet::new(); origins.len()];
    for members in by_set.into_values() {
        let distinct: BTreeSet<usize> = members.iter().map(|&(idx, _)| idx).collect();
        if distinct.len() < 2 {
            continue;
        }
        let mut iter = distinct.iter().copied();
        if let Some(first) = iter.next() {
            for other in iter {
                adjacent[first].insert(other);
                adjacent[other].insert(first);
            }
        }
        let distinct_series: BTreeSet<&str> = distinct
            .iter()
            .filter_map(|&idx| origins[idx].series.as_deref())
            .collect();
        // Keep origin-level edges for connectivity, but count only cross-series
        // copy sets toward linked_chapters so duplicate directories cannot tip a tie.
        if distinct_series.len() >= 2 {
            for (idx, sha256) in members {
                linked_chapters[idx].insert(sha256);
            }
        }
    }

    let mut visited = vec![false; origins.len()];
    let mut moves = Vec::new();
    for start in 0..origins.len() {
        if visited[start] || adjacent[start].is_empty() {
            continue;
        }
        let mut component = Vec::new();
        let mut stack = vec![start];
        visited[start] = true;
        while let Some(idx) = stack.pop() {
            component.push(idx);
            for &next in &adjacent[idx] {
                if !visited[next] {
                    visited[next] = true;
                    stack.push(next);
                }
            }
        }
        let series_in_component: BTreeSet<&str> = component
            .iter()
            .filter_map(|&idx| origins[idx].series.as_deref())
            .collect();
        if component.len() < 2 || series_in_component.len() < 2 {
            continue;
        }

        let vol_series: BTreeSet<&str> = series_in_component
            .iter()
            .copied()
            .filter(|series| volume_bearing.contains(*series))
            .collect();
        let winner: String = if let Some(&only) = (vol_series.len() == 1)
            .then(|| vol_series.first())
            .flatten()
        {
            only.to_owned()
        } else if vol_series.len() >= 2 {
            let mut counts: BTreeMap<Option<String>, usize> = BTreeMap::new();
            for &idx in &component {
                if let Some(series) = origins[idx].series.as_deref()
                    && vol_series.contains(series)
                {
                    *counts.entry(Some(series.to_owned())).or_default() +=
                        linked_chapters[idx].len();
                }
            }
            // Reuse joins::leads so strict-majority tie handling matches directory following.
            let tally = joins::Tallies::from([((0, String::new(), None), counts)]);
            let Some(winner) = joins::leads(&tally)
                .into_values()
                .next()
                .and_then(Clone::clone)
            else {
                continue;
            };
            winner
        } else {
            let rule_series: BTreeSet<&str> = component
                .iter()
                .filter(|&&idx| origins[idx].has_rule_hold)
                .filter_map(|&idx| origins[idx].series.as_deref())
                .collect();
            if let Some(&only) = (rule_series.len() == 1)
                .then(|| rule_series.first())
                .flatten()
            {
                only.to_owned()
            } else if rule_series.len() >= 2 {
                continue;
            } else {
                let mut counts: BTreeMap<&str, usize> = BTreeMap::new();
                for &idx in &component {
                    if let Some(series) = origins[idx].series.as_deref() {
                        *counts.entry(series).or_default() += origins[idx].loose_count;
                    }
                }
                let Some((winner, _)) = counts
                    .into_iter()
                    .min_by(|(sa, ca), (sb, cb)| cb.cmp(ca).then_with(|| sa.cmp(sb)))
                else {
                    continue;
                };
                winner.to_owned()
            }
        };

        for idx in component {
            if origins[idx].series.as_deref() == Some(winner.as_str()) {
                continue;
            }
            for (entry, key, sha256, root) in &origins[idx].chapters {
                moves.push((
                    entry.clone(),
                    key.clone(),
                    sha256.clone(),
                    *root,
                    winner.clone(),
                ));
            }
        }
    }

    if moves.is_empty() {
        return Ok(());
    }
    let held_addresses = held_entry_addresses(conn)?;
    for (entry, key, chapter, root, winner) in moves {
        let libraries = reaching_of(&setup.reaching, root);
        let at = chapter_entry_key(&winner, libraries.to_vec());
        let address = (!libraries.is_empty()).then(|| chapter_entry::address(libraries));
        // An admin-held destination entry must stay isolated so incoming
        // chapters cannot inherit or block its hand-set series.
        if held_addresses.contains(&(winner.clone(), address.clone()))
            || groups
                .get(&at)
                .is_some_and(|group| kept_by_hand(group, hands))
        {
            continue;
        }
        groups.entry(at.clone()).or_insert_with(|| Group {
            series: Some(winner),
            volume: None,
            through: None,
            issue: None,
            reading_place: None,
            no_volume: false,
            entry: true,
            between: None,
            entry_address: address,
            editions: BTreeMap::new(),
            shown_by: BTreeMap::new(),
            copy_of: BTreeMap::new(),
            automatic: BTreeMap::new(),
            hub_hint: None,
        });
        move_into(groups, &chapter, &entry, &at, &key);
    }
    Ok(())
}

/// The merges and spares [`copy_sets::counted`] counts across all groups.
fn counted_in(groups: &BTreeMap<GroupKey, Group>) -> (usize, usize) {
    groups
        .values()
        .map(copy_sets::counted)
        .fold((0, 0), |(merged, spares), (m, s)| (merged + m, spares + s))
}

/// Every loose chapter in `groups`' entries, by digest. A byte spare has no
/// place of its own; its primary's reading applies.
fn loose_chapters(groups: &BTreeMap<GroupKey, Group>) -> HashMap<&str, &Candidate> {
    groups
        .values()
        .filter(|group| group.entry)
        .flat_map(|group| group.editions.values().flatten())
        .filter(|file| file.place.is_some())
        .map(|file| (file.sha256.as_str(), file))
        .collect()
}

/// Each loose chapter's links by number, keyed by digest: the chapters a copy
/// pair links it to as copies, in digest order, each with that pair. The pair's
/// stored orientation has no bearing on which files are linked.
/// A rename can leave a readable pair whose chapters no longer agree.
/// The store also keeps pairs after a library stops reaching both files.
fn copy_links<'p>(
    loose: &HashMap<&str, &Candidate>,
    pairs: &'p [ChapterPair],
    reach: &HashMap<i64, BTreeSet<i64>>,
) -> BTreeMap<&'p str, Vec<(&'p str, &'p NewChapterPair)>> {
    let mut links: BTreeMap<&str, Vec<(&str, &NewChapterPair)>> = BTreeMap::new();
    for pair in pairs.iter().map(|pair| &pair.new) {
        let (a, b) = (pair.chapter.as_str(), pair.other.as_str());
        if chapter_matches::links_copies(pair)
            && let (Some(a_file), Some(b_file)) = (loose.get(a), loose.get(b))
            && a_file.place != Some(Place::Numberless)
            && a_file.place == b_file.place
            && shares_matching(a_file, b_file, reach)
        {
            links.entry(a).or_default().push((b, pair));
            links.entry(b).or_default().push((a, pair));
        }
    }
    for linked in links.values_mut() {
        linked.sort_by_key(|&(digest, _)| digest);
    }
    links
}

/// The links by pages ([`chapter_matches::page_links`], O768): two `anchors`
/// on the same pages of one volume file, whatever their numbers, unless a copy
/// pair under the bar or a number given by hand (`by_hand`) says otherwise of
/// the sets `links` makes. Each joins two anchors, so no copy pair need stand
/// behind it: both have a volume pair of their own.
fn links_by_pages<'p>(
    loose: &HashMap<&str, &Candidate>,
    links: &BTreeMap<&'p str, Vec<(&'p str, &'p NewChapterPair)>>,
    pairs: &'p [ChapterPair],
    anchors: &[Anchor],
    by_hand: &'p HashSet<String>,
    reach: &HashMap<i64, BTreeSet<i64>>,
) -> Vec<(&'p str, &'p str)> {
    // Each anchor by the pair that placed it, as stored, so the set's keys
    // outlive the anchors once they move.
    let placed: HashSet<i64> = anchors.iter().map(|anchor| anchor.pair.id).collect();
    let chosen: Vec<&'p NewChapterPair> = pairs
        .iter()
        .filter(|pair| placed.contains(&pair.id))
        .map(|pair| &pair.new)
        .collect();
    let by_number: Vec<(&'p str, &'p str)> = links
        .iter()
        .flat_map(|(&a, linked)| linked.iter().map(move |&(b, _)| (a, b)))
        .collect();
    let refuting: Vec<(&'p str, &'p str)> = pairs
        .iter()
        .map(|pair| &pair.new)
        .filter(|pair| chapter_matches::refutes_copies(pair))
        .map(|pair| (pair.chapter.as_str(), pair.other.as_str()))
        .collect();
    chapter_matches::page_links(&chosen, &by_number, &refuting, by_hand, |a, b| {
        matches!(
            (loose.get(a), loose.get(b)),
            (Some(a_file), Some(b_file)) if shares_matching(a_file, b_file, reach)
        )
    })
}

/// The component of each linked chapter, keyed by digest, over its `links` by
/// number and `by_pages` alike.
fn chapter_copy_sets<'p>(
    links: &BTreeMap<&'p str, Vec<(&'p str, &'p NewChapterPair)>>,
    by_pages: &[(&'p str, &'p str)],
) -> HashMap<&'p str, usize> {
    let mut linked: BTreeMap<&str, Vec<&str>> = links
        .iter()
        .map(|(&digest, to)| (digest, to.iter().map(|&(other, _)| other).collect()))
        .collect();
    for &(a, b) in by_pages {
        linked.entry(a).or_default().push(b);
        linked.entry(b).or_default().push(a);
    }
    let mut sets = HashMap::new();
    for (set, &start) in linked.keys().enumerate() {
        if sets.contains_key(start) {
            continue;
        }
        let mut pending = vec![start];
        while let Some(digest) = pending.pop() {
            if let std::collections::hash_map::Entry::Vacant(entry) = sets.entry(digest) {
                entry.insert(set);
                pending.extend(&linked[digest]);
            }
        }
    }
    sets
}

/// Target volume reference and reach for a follower's library check.
enum FollowerTarget<'a> {
    Anchored(&'a Candidate, BTreeSet<i64>),
    Hand(&'a Candidate, BTreeSet<i64>),
}

/// Each unanchored chapter can follow a hand-placed or anchored member of its
/// set of copies by number (`sets`) only if every placed member of that set
/// names the same group. The same destination must satisfy both the library
/// check and the chapter's series hold.
#[expect(
    clippy::too_many_arguments,
    reason = "reads groups, copy sets, hand and page moves, volume reach and hands together"
)]
fn followers(
    groups: &BTreeMap<GroupKey, Group>,
    sets: &HashMap<&str, usize>,
    hand_moves: &[HandMove],
    anchors: &[Anchor],
    volumes: &VolumeFiles<'_>,
    reach: &HashMap<i64, BTreeSet<i64>>,
    reaching: &HashMap<i64, Vec<i64>>,
    hands: &Hands,
) -> Vec<ChapterMove> {
    enum Placed<'a> {
        Hand(&'a HandMove),
        Anchor(&'a Anchor),
    }

    let mut by_set: HashMap<usize, Vec<Placed<'_>>> = HashMap::new();
    let mut moved = HashSet::new();
    for hand in hand_moves {
        let chapter = hand.movement.chapter.as_str();
        if let Some(&set) = sets.get(chapter) {
            by_set.entry(set).or_default().push(Placed::Hand(hand));
            moved.insert(chapter);
        }
    }
    for anchor in anchors {
        let chapter = anchor.movement.chapter.as_str();
        if let Some(&set) = sets.get(chapter) {
            by_set.entry(set).or_default().push(Placed::Anchor(anchor));
            moved.insert(chapter);
        }
    }
    let destinations: HashMap<_, _> = by_set
        .into_iter()
        .filter_map(|(set, placed)| {
            let group = one_group(placed.iter().map(|one| match one {
                Placed::Hand(hand) => &hand.movement.group,
                Placed::Anchor(anchor) => &anchor.movement.group,
            }))?;
            let standing = stands_in(group, &groups[group], hands);
            let mut targets = Vec::new();
            let mut added_hand_volumes = false;
            for one in placed {
                match one {
                    Placed::Anchor(anchor) => {
                        if let Some(volume) = volumes.get(anchor.pair.new.other.as_str()) {
                            targets.push(FollowerTarget::Anchored(
                                volume.file,
                                matching(volume.file, reach),
                            ));
                        }
                    }
                    Placed::Hand(_) if !added_hand_volumes => {
                        added_hand_volumes = true;
                        for file in files(&groups[group]).filter(|file| !file.is_chapter()) {
                            targets.push(FollowerTarget::Hand(file, libraries_of(file, reaching)));
                        }
                    }
                    Placed::Hand(_) => {}
                }
            }
            Some((set, (group, standing, targets)))
        })
        .collect();
    let mut followers = Vec::new();
    if destinations.is_empty() {
        return followers;
    }
    for (entry, group) in groups {
        if !group.entry || kept_by_hand(group, hands) {
            continue;
        }
        for (key, chapters) in &group.editions {
            for chapter in chapters {
                let digest = chapter.sha256.as_str();
                if moved.contains(digest) {
                    continue;
                }
                let Some((group, standing, targets)) =
                    sets.get(digest).and_then(|set| destinations.get(set))
                else {
                    continue;
                };
                let chapter_matching = matching(chapter, reach);
                let chapter_libs = libraries_of(chapter, reaching);
                if targets.iter().any(|target| {
                    let (volume, allowed) = match target {
                        FollowerTarget::Anchored(volume, volume_reach) => {
                            (*volume, !chapter_matching.is_disjoint(volume_reach))
                        }
                        FollowerTarget::Hand(volume, volume_libs) => {
                            (*volume, !chapter_libs.is_disjoint(volume_libs))
                        }
                    };
                    allowed && !held_outside(chapter, &volume.sha256, entry, hands, *standing)
                }) {
                    followers.push(ChapterMove {
                        chapter: digest.to_owned(),
                        entry: entry.clone(),
                        group: (*group).clone(),
                        key: key.clone(),
                    });
                }
            }
        }
    }
    followers
}

/// Measure the linked copies before reading their order. An early pass
/// leaves the group of a set whose order could change after measuring. A copy
/// [`copy_sets::Filed::Shown`] after the first stays beside the chosen one, so
/// a library that does not reach the chosen one reads its chapters in order
/// (O912). In a volume's group one [`copy_sets::Filed::Apart`] is an edition of
/// its own, as a volume's copy is (copies spec §5; O768).
fn pick_chapter_copies(
    conn: &Connection,
    groups: &mut BTreeMap<GroupKey, Group>,
    (sets, by_number): (&HashMap<&str, usize>, &HashMap<&str, usize>),
    setup: &Setup,
    watch: &dyn Watch,
    mode: Mode,
    report: &mut DeriveReport,
) -> Result<HashSet<String>, String> {
    let mut unmeasured = HashSet::new();
    if sets.is_empty() {
        return Ok(unmeasured);
    }
    let editions: Vec<(GroupKey, String, Vec<ChapterCopies>)> = groups
        .iter()
        .flat_map(|(at, group)| {
            group.editions.iter().filter_map(move |(key, candidates)| {
                let copies = chapter_copies(candidates, sets);
                (!copies.is_empty()).then(|| (at.clone(), key.clone(), copies))
            })
        })
        .collect();
    if editions.is_empty() {
        return Ok(unmeasured);
    }
    if mode == Mode::Full {
        let files = editions.iter().flat_map(|(at, key, sets)| {
            let candidates = &groups[at].editions[key];
            sets.iter()
                .flatten()
                .flatten()
                .map(move |&file| &candidates[file])
        });
        measure_files(conn, files, &setup.frozen, watch, report)?;
    }
    let reading = copy_sets::Reading::unlinked(conn, &setup.frozen)?;
    let mut taken: BTreeMap<GroupKey, BTreeSet<String>> = BTreeMap::new();
    for (at, key, sets) in editions {
        let Some(group) = groups.get_mut(&at) else {
            continue;
        };
        let in_volume = !group.entry;
        let Some(candidates) = group.editions.get_mut(&key) else {
            continue;
        };
        let mut orders = Vec::with_capacity(sets.len());
        for copies in sets {
            let order = copy_sets::chapter_copy_order(
                conn, &reading, &key, candidates, &copies, by_number, in_volume,
            )?;
            if mode == Mode::Early && order.waits {
                unmeasured.extend(
                    copies
                        .iter()
                        .flatten()
                        .map(|&file| candidates[file].path.clone()),
                );
            }
            orders.push((copies, order));
        }
        let apart = file_chapter_copies(candidates, orders);
        if !apart.is_empty() {
            let taken = taken
                .entry(at)
                .or_insert_with(|| group.editions.keys().cloned().collect());
            copy_sets::file_apart(conn, group, &key, apart, taken, report)?;
        }
    }
    Ok(unmeasured)
}

/// The indices of each copy's files in one chapter copy set.
type ChapterCopies = Vec<Vec<usize>>;

/// Each member of this edition in a set is its own copy.
fn chapter_copies(candidates: &[Candidate], sets: &HashMap<&str, usize>) -> Vec<ChapterCopies> {
    let mut by_set: BTreeMap<usize, ChapterCopies> = BTreeMap::new();
    for (at, file) in candidates.iter().enumerate() {
        if let Some(&set) = sets.get(file.sha256.as_str()).filter(|_| file.is_chapter()) {
            by_set.entry(set).or_default().push(vec![at]);
        }
    }
    by_set
        .into_values()
        .filter(|copies| copies.len() > 1)
        .collect()
}

/// File each set's spares under the shown member the order names for it, so
/// their offsets start at that chapter. Every other copy stays a member, or,
/// where the order sets it apart, leaves as the files of an edition of its own,
/// which it answers in pick order.
fn file_chapter_copies(
    candidates: &mut Vec<Candidate>,
    orders: Vec<(ChapterCopies, copy_sets::ChapterOrder)>,
) -> Vec<Vec<Candidate>> {
    let mut slots: Vec<_> = std::mem::take(candidates).into_iter().map(Some).collect();
    let mut editions = Vec::new();
    for (copies, selection) in orders {
        for (nth, (copy, filed)) in selection.order.into_iter().enumerate() {
            let at = copies[copy][0];
            match filed {
                copy_sets::Filed::Shown => {
                    if let Some(file) = &mut slots[at] {
                        file.beside = nth > 0;
                    }
                }
                copy_sets::Filed::Apart => {
                    editions.extend(slots[at].take().map(|own| vec![own]));
                }
                copy_sets::Filed::Under { at: shown, behind } => {
                    let Some(candidate) = slots[at].take() else {
                        continue;
                    };
                    if let Some(file) = &mut slots[copies[shown][0]] {
                        copy_sets::file_spare(
                            &mut file.spares,
                            copy_sets::Spare {
                                candidate,
                                how: How::Name,
                                pair: None,
                                unless_home: None,
                                pages_before: 0,
                                copy_chapter: Some(true),
                                behind,
                            },
                        );
                    }
                }
            }
        }
    }
    candidates.extend(slots.into_iter().flatten());
    editions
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

/// Set `Spare.pages_before` for each anchored chapter that [`file_joined`]
/// filed as a spare of its volume's shown copy so its reader opens the volume
/// page its pair found, keeping its copy's offset where the pair has no run or
/// page counts that disagree with either file.
fn place_spare_chapters(groups: &mut BTreeMap<GroupKey, Group>, anchors: &[Anchor]) {
    for anchor in anchors {
        let pair = &anchor.pair.new;
        let Some(&(chap, vol)) = pair
            .runs
            .iter()
            .min_by_key(|(chap, _)| (chap.start, chap.end))
        else {
            continue;
        };
        let Some(candidates) = groups
            .get_mut(&anchor.movement.group)
            .and_then(|group| group.editions.get_mut(&anchor.movement.key))
        else {
            continue;
        };
        // Only editions whose shown copy is the volume itself; a chapter
        // edition's spares sit on another chapter, not on a volume file.
        if candidates.iter().any(Candidate::is_chapter) {
            continue;
        }
        let mut order: Vec<usize> = (0..candidates.len()).collect();
        order.sort_by(|&a, &b| super::page_order(&candidates[a], &candidates[b]));
        let mut before = 0_u32;
        let mut volume = None;
        let mut holder_starts = vec![0_u32; candidates.len()];
        for idx in order {
            holder_starts[idx] = before;
            let file = &candidates[idx];
            if volume.is_none() && file.sha256 == pair.other {
                volume = Some((before, file.pages));
            }
            before = before.saturating_add(file.pages);
        }
        let Some((volume_offset, volume_pages)) = volume else {
            continue;
        };
        if pair.other_pages != volume_pages || vol.end >= volume_pages {
            continue;
        }
        let target = volume_offset
            .saturating_add(vol.start)
            .saturating_sub(chap.start);
        for (idx, member) in candidates.iter_mut().enumerate() {
            let holder_start = holder_starts[idx];
            for spare in &mut member.spares {
                if spare.candidate.sha256 == anchor.movement.chapter
                    && pair.chapter_pages == spare.candidate.pages
                    && chap.end < spare.candidate.pages
                {
                    spare.pages_before = target.saturating_sub(holder_start);
                }
            }
        }
    }
}

#[derive(Clone, Copy)]
enum SiblingStatus {
    Volume(f64),
    NotSingleVolume,
}

fn earlier_anchor(a: (f64, i8), b: (f64, i8)) -> Ordering {
    a.0.total_cmp(&b.0).then(a.1.cmp(&b.1))
}

fn candidate_place(candidate: &Candidate) -> Option<Place> {
    candidate.place.or_else(|| {
        candidate.chapter.map(|number| Place::Numbered {
            number,
            extra: number.fract() != 0.0,
        })
    })
}

fn is_between_eligible(place: Place) -> bool {
    matches!(
        place,
        Place::Numbered { extra: true, .. } | Place::Range { .. }
    )
}

type SiblingOrigin = (i64, String, String);
type RawSiblingPool = HashMap<SiblingOrigin, BTreeMap<(u64, u8), (f64, SiblingStatus)>>;
type SiblingPool = HashMap<SiblingOrigin, Vec<(f64, u8, SiblingStatus)>>;

/// Split unplaced extras and chapter ranges out of each series' chapter entry
/// when a sibling chapter in the same directory and series sits in a single
/// volume, placing each as a standalone between-volume work keyed by its
/// canonical chapter place and reaching libraries.
fn split_between_volumes(
    groups: &mut BTreeMap<GroupKey, Group>,
    setup: &Setup,
    hands: &Hands,
    report: &mut DeriveReport,
) {
    let mut raw_pool: RawSiblingPool = HashMap::new();
    for (key, group) in groups.iter() {
        let Some(current_series) = stands_in(key, group, hands) else {
            continue;
        };
        let status = if !group.entry
            && group.between.is_none()
            && group.through.is_none()
            && let Some(volume) = effective_volume(group, hands)
        {
            SiblingStatus::Volume(f64::from_bits(canonical_bits(volume)))
        } else {
            SiblingStatus::NotSingleVolume
        };
        for file in files(group) {
            let Some(place) = candidate_place(file) else {
                continue;
            };
            let Some(pos) = chapter_entry::place_position(&place) else {
                continue;
            };
            // Unplaced extras and ranges in the entry never anchor each other
            // or block a later extra from seeing the real sibling below.
            if group.entry && is_between_eligible(place) {
                continue;
            }
            let origin = (
                file.root_id,
                super::parent_of(&file.rel_path).to_owned(),
                current_series.to_owned(),
            );
            raw_pool
                .entry(origin)
                .or_default()
                .entry((canonical_bits(pos.0), pos.1))
                .and_modify(|(_, existing)| match (*existing, status) {
                    (SiblingStatus::NotSingleVolume, SiblingStatus::Volume(v)) => {
                        *existing = SiblingStatus::Volume(v);
                    }
                    (SiblingStatus::Volume(v1), SiblingStatus::Volume(v2)) => {
                        if v2.total_cmp(&v1).is_gt() {
                            *existing = SiblingStatus::Volume(v2);
                        }
                    }
                    (
                        SiblingStatus::Volume(_) | SiblingStatus::NotSingleVolume,
                        SiblingStatus::NotSingleVolume,
                    ) => {}
                })
                .or_insert((f64::from_bits(canonical_bits(pos.0)), status));
        }
    }

    let pool: SiblingPool = raw_pool
        .into_iter()
        .map(|(origin, entries)| {
            let mut sorted: Vec<(f64, u8, SiblingStatus)> = entries
                .into_iter()
                .map(|((_, rank), (num, status))| (num, rank, status))
                .collect();
            sorted.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
            (origin, sorted)
        })
        .collect();

    let anchor_for = |origin: &(i64, String, String), extra_pos: (f64, u8)| -> Option<(f64, i8)> {
        let siblings = pool.get(origin)?;
        let cmp_pos = |num: f64, rank: u8| num.total_cmp(&extra_pos.0).then(rank.cmp(&extra_pos.1));
        if let Some((_, _, status)) = siblings
            .iter()
            .rev()
            .find(|(num, rank, _)| cmp_pos(*num, *rank).is_lt())
        {
            return match *status {
                SiblingStatus::Volume(v) => Some((v, 1)),
                SiblingStatus::NotSingleVolume => None,
            };
        }
        let (_, _, status) = siblings
            .iter()
            .find(|(num, rank, _)| cmp_pos(*num, *rank).is_gt())?;
        match *status {
            SiblingStatus::Volume(v) => Some((v, -1)),
            SiblingStatus::NotSingleVolume => None,
        }
    };

    let mut moves = Vec::new();
    for (entry_key, group) in groups.iter() {
        if !group.entry || kept_by_hand(group, hands) {
            continue;
        }
        let Some(series) = stands_in(entry_key, group, hands) else {
            continue;
        };
        for (edition_key, chapters) in &group.editions {
            for chapter in chapters {
                let Some(place) = chapter.place.filter(|place| is_between_eligible(*place)) else {
                    continue;
                };
                let Some(extra_pos) = chapter_entry::place_position(&place) else {
                    continue;
                };
                let shown_origin = (
                    chapter.root_id,
                    super::parent_of(&chapter.rel_path).to_owned(),
                    series.to_owned(),
                );
                let anchor = anchor_for(&shown_origin, extra_pos).or_else(|| {
                    chapter
                        .spares
                        .iter()
                        .filter_map(|spare| {
                            let spare_origin = (
                                spare.candidate.root_id,
                                super::parent_of(&spare.candidate.rel_path).to_owned(),
                                series.to_owned(),
                            );
                            anchor_for(&spare_origin, extra_pos)
                        })
                        .min_by(|a, b| earlier_anchor(*a, *b))
                });
                if let Some((between_volume, between_side)) = anchor {
                    moves.push((
                        entry_key.clone(),
                        edition_key.clone(),
                        chapter.sha256.clone(),
                        chapter.root_id,
                        series.to_owned(),
                        place,
                        between_volume,
                        between_side,
                    ));
                }
            }
        }
    }

    for (entry_key, edition_key, sha256, root_id, series, place, between_volume, between_side) in
        moves
    {
        let (order, extra, end) = match place {
            Place::Numbered { number, extra } => (number, extra, None),
            Place::Range { first, last } => (first, false, Some(last)),
            Place::Numberless => continue,
        };
        let order = f64::from_bits(canonical_bits(order));
        let end = end.map(|last| f64::from_bits(canonical_bits(last)));
        let libraries = reaching_of(&setup.reaching, root_id);
        let dest_key = between_key(&series, order, extra, end, libraries.to_vec());
        let entry_address = (!libraries.is_empty()).then(|| chapter_entry::address(libraries));
        let incoming = Between {
            volume: between_volume,
            side: between_side,
            order,
            extra,
            end,
        };
        groups
            .entry(dest_key.clone())
            .and_modify(|dest| {
                if let Some(existing) = dest.between.as_mut()
                    && earlier_anchor(
                        (incoming.volume, incoming.side),
                        (existing.volume, existing.side),
                    )
                    .is_lt()
                {
                    existing.volume = incoming.volume;
                    existing.side = incoming.side;
                }
            })
            .or_insert_with(|| Group {
                series: Some(series),
                volume: None,
                through: None,
                issue: None,
                reading_place: None,
                no_volume: false,
                entry: false,
                between: Some(incoming),
                entry_address,
                editions: BTreeMap::new(),
                shown_by: BTreeMap::new(),
                copy_of: BTreeMap::new(),
                automatic: BTreeMap::new(),
                hub_hint: None,
            });
        if move_into(groups, &sha256, &entry_key, &dest_key, &edition_key).is_some() {
            report.chapters_in_entries = report.chapters_in_entries.saturating_sub(1);
            report.between_volumes += 1;
        }
    }
}

/// Works an admin gave a series by hand, keyed by file digest. A hand title or
/// volume is ignored (§4 "Hand wins"). A join guest is kept apart: the store
/// holds the last derive's joins, so a guest reads its stored host's hand only
/// while this derive joins it ([`stands_in`]; switching hosts in one derive
/// reads the old host's hand until the next), and a chapter there through the
/// guest is not held by it ([`held_in`]), to leave with the guest.
#[derive(Default)]
struct Hands {
    /// The series each such work stands in, the one its `series_id` reads from
    /// the hand's, by work, under the digest of each member it holds that is
    /// no guest.
    series: HashMap<String, BTreeMap<i64, String>>,
    /// The work of each member a chapter entry's such work holds, by digest.
    entries: HashMap<String, i64>,
    /// As `series`, of each such work a file is a guest on: every file of an
    /// edition a join brought, the copies it sets aside included, as a
    /// chapter's pair may name any copy. Where a guest shares its host's key
    /// and is the copy shown, the host's own file is one of those set aside,
    /// so it is listed as a guest too.
    guests: HashMap<String, BTreeMap<i64, String>>,
    /// The hand volume (`work.volume_hand`) for single-volume works an admin
    /// renumbered without joining (`e.joined_by IS NULL`), keyed by
    /// non-chapter file digest (`copy_chapter IS NOT 1`).
    volumes: HashMap<String, f64>,
    /// As `volumes`, of each such work a file sits on through a joined edition
    /// (`e.joined_by IS NOT NULL`), including spares (where a same-key guest
    /// won on height, the host's own file sits as a spare under the joined
    /// edition).
    guest_volumes: HashMap<String, f64>,
}

impl Hands {
    /// # Errors
    ///
    /// If the store refuses the read.
    fn read(conn: &Connection) -> Result<Self, String> {
        let rows: Vec<(String, i64, String, bool, bool)> = conn
            .prepare(
                "SELECT m.sha256, w.id, s.sort_title, w.chapter_entry, e.joined_by IS NOT NULL
                   FROM member m
                   JOIN edition e ON e.id = m.edition_id
                   JOIN work w ON w.id = e.work_id
                   JOIN series s ON s.id = w.series_id
                  WHERE w.series_id_hand IS NOT NULL
                  UNION ALL
                 SELECT c.sha256, w.id, s.sort_title, w.chapter_entry, 1
                   FROM spare c
                   JOIN edition e ON e.id = c.edition_id
                   JOIN work w ON w.id = e.work_id
                   JOIN series s ON s.id = w.series_id
                  WHERE w.series_id_hand IS NOT NULL AND e.joined_by IS NOT NULL",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
                })?
                .collect()
            })
            .map_err(|e| format!("reading which works an admin gave a series: {e}"))?;
        let volume_rows: Vec<(String, f64, bool)> = conn
            .prepare(
                "SELECT m.sha256, w.volume_hand, e.joined_by IS NOT NULL
                   FROM member m
                   JOIN edition e ON e.id = m.edition_id
                   JOIN work w ON w.id = e.work_id
                  WHERE w.volume_hand IS NOT NULL
                    AND w.chapter_entry = 0
                    AND m.copy_chapter IS NOT 1
                    AND m.sha256 IS NOT NULL
                  UNION ALL
                 SELECT c.sha256, w.volume_hand, e.joined_by IS NOT NULL
                   FROM spare c
                   JOIN edition e ON e.id = c.edition_id
                   JOIN work w ON w.id = e.work_id
                  WHERE w.volume_hand IS NOT NULL
                    AND w.chapter_entry = 0
                    AND c.copy_chapter IS NOT 1",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .map_err(|e| format!("reading which works an admin numbered by hand: {e}"))?;
        let mut hands = Self::default();
        for (sha256, work, series, entry, guest) in rows {
            if guest {
                hands.guests.entry(sha256).or_default().insert(work, series);
                continue;
            }
            if entry {
                hands.entries.insert(sha256.clone(), work);
            }
            hands.series.entry(sha256).or_default().insert(work, series);
        }
        for (sha256, volume, guest) in volume_rows {
            if guest {
                hands.guest_volumes.insert(sha256, volume);
            } else {
                hands.volumes.insert(sha256, volume);
            }
        }
        Ok(hands)
    }
}

/// The work of each member a chapter entry holds whose work an admin gave a
/// series by hand, by the member's digest: the entry keeps every chapter it
/// holds ([`kept_by_hand`]), so [`super::series_fold`] reads its chapters
/// together.
///
/// # Errors
///
/// If the store refuses the read.
pub(super) fn hand_entry_works(conn: &Connection) -> Result<HashMap<String, i64>, String> {
    Ok(Hands::read(conn)?.entries)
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
    files(entry).any(|file| hands.entries.contains_key(&file.sha256))
}

/// The series `chapter` is held in against an anchor in the volume file of
/// digest `volume`, `None` where nothing holds it (§4 "Hand wins"): that of a
/// volume's work its file sits in which an admin gave one, as the work shows
/// the hand's series whatever its rules read, unless `volume` is a guest on
/// that work, as the chapter goes where the guest it came with goes; else, by
/// a rule's literal `set_series`, its entry's. A chapter in an entry's work an
/// admin gave a series never comes here: its entry keeps it ([`kept_by_hand`]).
fn held_in<'a>(
    chapter: &Candidate,
    volume: &str,
    entry: &'a GroupKey,
    hands: &'a Hands,
) -> Option<BTreeSet<&'a str>> {
    let guest_on = hands.guests.get(volume);
    let by_hand: BTreeSet<&str> = hands
        .series
        .get(&chapter.sha256)
        .into_iter()
        .flatten()
        .filter(|(work, _)| !guest_on.is_some_and(|works| works.contains_key(work)))
        .map(|(_, series)| series.as_str())
        .collect();
    if by_hand.is_empty() {
        chapter
            .held_by_rule
            .then(|| entry.0.as_deref().into_iter().collect())
    } else {
        Some(by_hand)
    }
}

fn held_outside(
    chapter: &Candidate,
    volume: &str,
    entry: &GroupKey,
    hands: &Hands,
    standing: Option<&str>,
) -> bool {
    held_in(chapter, volume, entry, hands)
        .is_some_and(|series| !standing.is_some_and(|at| series.contains(at)))
}

/// The series a volume group stands in: its files' hand series (matching
/// `joins::held`), else the series its files' names read. A guest reads its
/// stored host's hand only while this derive joins it (`joined_by`), not by
/// the store alone on a split (so switching hosts in one derive reads the old
/// host's hand until the next). `None` when files sit in works an admin gave
/// two series, which no held chapter takes as its own.
fn stands_in<'a>(at: &'a GroupKey, group: &Group, hands: &'a Hands) -> Option<&'a str> {
    let standing: BTreeSet<&str> = files(group)
        .flat_map(|file| {
            let as_guest = file.joined_by.and_then(|_| hands.guests.get(&file.sha256));
            hands.series.get(&file.sha256).into_iter().chain(as_guest)
        })
        .flat_map(BTreeMap::values)
        .map(String::as_str)
        .collect();
    match standing.len() {
        0 => at.0.as_deref(),
        1 => standing.into_iter().next(),
        _ => None,
    }
}

struct VolumeFile<'a> {
    group: &'a GroupKey,
    file: &'a Candidate,
    /// Whether an edition shows this file as a member rather than holding it
    /// only as a spare.
    shown: bool,
}

type VolumeFiles<'a> = HashMap<&'a str, VolumeFile<'a>>;

/// The volume files a pair can name, including spares but excluding chapters
/// already grouped beside a volume or in a range book.
fn volume_files<'a>(groups: &'a BTreeMap<GroupKey, Group>) -> VolumeFiles<'a> {
    let mut volumes: VolumeFiles<'_> = HashMap::new();
    for (at, group) in groups {
        if !group.entry && group.volume.is_some() && group.through.is_none() {
            let mut record = |file: &'a Candidate, shown: bool| {
                if file.is_chapter() {
                    return;
                }
                volumes
                    .entry(file.sha256.as_str())
                    .and_modify(|existing| {
                        if shown && !existing.shown {
                            *existing = VolumeFile {
                                group: at,
                                file,
                                shown,
                            };
                        }
                    })
                    .or_insert(VolumeFile {
                        group: at,
                        file,
                        shown,
                    });
            };
            for candidate in group.editions.values().flatten() {
                record(candidate, true);
                for spare in &candidate.spares {
                    record(&spare.candidate, false);
                }
            }
        }
    }
    volumes
}

fn effective_volume(group: &Group, hands: &Hands) -> Option<f64> {
    let hand_volumes: BTreeSet<u64> = files(group)
        .filter(|file| !file.is_chapter())
        .filter_map(|file| {
            if file.joined_by.is_some() {
                hands.guest_volumes.get(&file.sha256)
            } else {
                hands.volumes.get(&file.sha256)
            }
        })
        .map(|volume| canonical_bits(*volume))
        .collect();
    match hand_volumes.len() {
        0 => group.volume,
        1 => hand_volumes.into_iter().next().map(f64::from_bits),
        _ => None,
    }
}

fn libraries_of(file: &Candidate, reaching: &HashMap<i64, Vec<i64>>) -> BTreeSet<i64> {
    std::iter::once(file.root_id)
        .chain(file.copies.iter().map(|copy| copy.root_id))
        .flat_map(|root| reaching_of(reaching, root))
        .copied()
        .collect()
}

fn shares_library(
    chapter: &Candidate,
    target_group: &Group,
    reaching: &HashMap<i64, Vec<i64>>,
) -> bool {
    let chapter_libs = libraries_of(chapter, reaching);
    if chapter_libs.is_empty() {
        return false;
    }
    files(target_group)
        .filter(|file| !file.is_chapter())
        .flat_map(|file| {
            std::iter::once(file.root_id).chain(file.copies.iter().map(|copy| copy.root_id))
        })
        .flat_map(|root| reaching_of(reaching, root))
        .any(|lib| chapter_libs.contains(lib))
}

fn prefer_volume_copy(a: &ChapterPair, b: &ChapterPair, volumes: &VolumeFiles<'_>) -> Ordering {
    let shown = |pair: &ChapterPair| {
        volumes
            .get(pair.new.other.as_str())
            .is_some_and(|volume| volume.shown)
    };
    shown(b)
        .cmp(&shown(a))
        .then_with(|| a.new.other.cmp(&b.new.other))
}

fn best_pair_into(
    chapter: &Candidate,
    target: &GroupKey,
    volumes: &VolumeFiles<'_>,
    reach: &HashMap<i64, BTreeSet<i64>>,
    pairs: &[ChapterPair],
) -> Option<ChapterPair> {
    let mut best: Vec<&ChapterPair> = Vec::new();
    for stored in pairs {
        let pair = &stored.new;
        if pair.chapter != chapter.sha256 || !chapter_matches::anchors(pair) {
            continue;
        }
        let Some(volume) = volumes.get(pair.other.as_str()) else {
            continue;
        };
        if volume.group != target || !shares_matching(chapter, volume.file, reach) {
            continue;
        }
        match best
            .first()
            .map(|first| pair.whole_c().total_cmp(&first.new.whole_c()))
        {
            Some(Ordering::Less) => {}
            Some(Ordering::Equal) => best.push(stored),
            None | Some(Ordering::Greater) => best = vec![stored],
        }
    }
    best.into_iter()
        .min_by(|a, b| prefer_volume_copy(a, b, volumes))
        .cloned()
}

/// Resolve each loose chapter whose digest carries a `chapter_placement`
/// against single-volume groups, matching standing series and effective volume
/// (`volume_hand` or derived `group.volume`).
fn hand_placements(
    groups: &BTreeMap<GroupKey, Group>,
    placements: &HashMap<String, HandPlacement>,
    volumes: &VolumeFiles<'_>,
    reach: &HashMap<i64, BTreeSet<i64>>,
    pairs: &[ChapterPair],
    reaching: &HashMap<i64, Vec<i64>>,
    hands: &Hands,
) -> Vec<HandMove> {
    if placements.is_empty() {
        return Vec::new();
    }
    let mut targets: BTreeMap<(&str, u64), GroupKey> = BTreeMap::new();
    for (at, group) in groups {
        if group.entry || group.through.is_some() {
            continue;
        }
        let Some(series) = stands_in(at, group, hands) else {
            continue;
        };
        let Some(volume) = effective_volume(group, hands) else {
            continue;
        };
        targets
            .entry((series, canonical_bits(volume)))
            .or_insert_with(|| at.clone());
    }
    if targets.is_empty() {
        return Vec::new();
    }
    let mut moves = Vec::new();
    for (entry, group) in groups {
        if !group.entry {
            continue;
        }
        for (key, candidates) in &group.editions {
            for candidate in candidates {
                let Some(placement) = placements.get(&candidate.sha256) else {
                    continue;
                };
                let Some(target) = targets.get(&(
                    placement.series_title.as_str(),
                    canonical_bits(placement.volume),
                )) else {
                    continue;
                };
                moves.push(HandMove {
                    movement: ChapterMove {
                        chapter: candidate.sha256.clone(),
                        entry: entry.clone(),
                        group: target.clone(),
                        key: key.clone(),
                    },
                    pair: best_pair_into(candidate, target, volumes, reach, pairs),
                    shares_library: shares_library(candidate, &groups[target], reaching),
                });
            }
        }
    }
    moves
}

/// Each loose chapter's anchor, by its digest: the best (`whole_c`) of its pairs that
/// [`chapter_matches::anchors`] accepts whose volume file a group with a
/// volume, no range end and no entry holds as a member or spare that is no
/// chapter by its own reading, so no chapter is placed through another, and
/// that one library with matching on reaches with the chapter ([`matching`]).
/// A held chapter anchors only in a group standing in its series ([`held_in`],
/// [`stands_in`]); a chapter of an entry an admin gave a series has none
/// ([`kept_by_hand`]), nor one tied at the best whose name reads neither volume.
fn anchors(
    groups: &BTreeMap<GroupKey, Group>,
    volumes: &VolumeFiles<'_>,
    reach: &HashMap<i64, BTreeSet<i64>>,
    pairs: &[ChapterPair],
    hands: &Hands,
    hand_chapters: &HashSet<&str>,
) -> Vec<Anchor> {
    let mut loose: HashMap<&str, (&GroupKey, &str, &Candidate)> = HashMap::new();
    let mut stands: BTreeMap<&GroupKey, Option<&str>> = BTreeMap::new();
    for (at, group) in groups {
        if !group.entry {
            stands.insert(at, stands_in(at, group, hands));
            continue;
        }
        if kept_by_hand(group, hands) {
            continue;
        }
        for (key, candidates) in &group.editions {
            for candidate in candidates.iter().filter(|candidate| {
                candidate.place.is_some() && !hand_chapters.contains(candidate.sha256.as_str())
            }) {
                loose
                    .entry(candidate.sha256.as_str())
                    .or_insert((at, key.as_str(), candidate));
            }
        }
    }
    // Each chapter's anchors at the best rank read so far.
    let mut best: BTreeMap<&str, Vec<Anchor>> = BTreeMap::new();
    // The rank and volume of each chapter's pairs under the bar.
    let mut under: HashMap<&str, Vec<(f64, &GroupKey)>> = HashMap::new();
    for stored in pairs {
        let pair = &stored.new;
        if !chapter_matches::sits_in(pair) {
            continue;
        }
        let (Some(&(entry, key, chapter)), Some(volume)) = (
            loose.get(pair.chapter.as_str()),
            volumes.get(pair.other.as_str()),
        ) else {
            continue;
        };
        let (group, volume) = (volume.group, volume.file);
        // A pair applies only where one library with matching on reaches
        // both its files, as a volume pair does (the chapters design's "One
        // library"). Read here, as the store keeps a pair past a library's
        // switch to matching off and past a directory's link or unlink.
        if !shares_matching(chapter, volume, reach) {
            continue;
        }
        // Before the best is read, so a held chapter takes its best pair
        // inside its series however much better one outside it scores.
        if held_outside(
            chapter,
            &pair.other,
            entry,
            hands,
            stands.get(group).copied().flatten(),
        ) {
            continue;
        }
        if !chapter_matches::anchors(pair) {
            let of_chapter = under.entry(pair.chapter.as_str()).or_default();
            of_chapter.push((pair.whole_c(), group));
            continue;
        }
        let anchor = Anchor {
            movement: ChapterMove {
                chapter: pair.chapter.clone(),
                entry: entry.clone(),
                group: group.clone(),
                key: key.to_owned(),
            },
            pair: stored.clone(),
        };
        let at_best = best.entry(pair.chapter.as_str()).or_default();
        match at_best.first().map(|first| {
            anchor
                .pair
                .new
                .whole_c()
                .total_cmp(&first.pair.new.whole_c())
        }) {
            Some(Ordering::Less) => {}
            Some(Ordering::Equal) => at_best.push(anchor),
            None | Some(Ordering::Greater) => *at_best = vec![anchor],
        }
    }
    best.into_iter()
        .filter_map(|(chapter, tied)| {
            // Copies of one volume name one group, so they are no tie. Two
            // volume works at the best are a tie the pages leave open,
            // which the chapter's name breaks only where it reads the volume
            // of one of them; no other number may (O765), so a name reading
            // neither leaves the chapter waiting in its entry. A name never
            // weighs against a better pair: only anchors at the best reach here.
            let tied = if one_group(tied.iter().map(|anchor| &anchor.movement.group)).is_some() {
                tied
            } else {
                let read = loose.get(chapter)?.2.volume_hint?.to_bits();
                let named: Vec<Anchor> = tied
                    .into_iter()
                    .filter(|anchor| {
                        groups
                            .get(&anchor.movement.group)
                            .and_then(|group| group.volume)
                            .map(f64::to_bits)
                            == Some(read)
                    })
                    .collect();
                one_group(named.iter().map(|anchor| &anchor.movement.group))?;
                named
            };
            // Among copies of one volume, prefer a copy its edition shows,
            // then the smallest digest, so every derive agrees and aligns from
            // the shown copy.
            let anchor = tied
                .into_iter()
                .min_by(|a, b| prefer_volume_copy(&a.pair, &b.pair, volumes))?;
            // C leaves out a few slots at the chapter's ends, so a volume with
            // part of the chapter can reach the bar where another with more of
            // it does not. Which one prints it is then open, and a chapter
            // waiting is seen where one in the wrong volume is not.
            let rank = anchor.pair.new.whole_c();
            let more_elsewhere = under.get(chapter).is_some_and(|pairs| {
                (pairs.iter())
                    .any(|&(whole, group)| whole > rank && *group != anchor.movement.group)
            });
            (!more_elsewhere).then_some(anchor)
        })
        .collect()
}

/// The group named by every anchor, if they agree and there is at least one.
fn one_group<'a>(mut groups: impl Iterator<Item = &'a GroupKey>) -> Option<&'a GroupKey> {
    let first = groups.next()?;
    groups.all(|group| group == first).then_some(first)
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

fn shares_matching(a: &Candidate, b: &Candidate, reach: &HashMap<i64, BTreeSet<i64>>) -> bool {
    !matching(a, reach).is_disjoint(&matching(b, reach))
}

/// The chapter out of its entry's edition, and that edition's pick
/// with it once it holds nothing, into its destination group under its key.
/// Return the moved chapter for the originating directory's tally.
fn move_into<'a>(
    groups: &'a mut BTreeMap<GroupKey, Group>,
    chapter: &str,
    entry: &GroupKey,
    group: &GroupKey,
    key: &str,
) -> Option<&'a Candidate> {
    if !groups.contains_key(group) {
        return None;
    }
    let entry = groups.get_mut(entry)?;
    let candidates = entry.editions.get_mut(key)?;
    let at = candidates
        .iter()
        .position(|candidate| candidate.sha256 == chapter)?;
    let chapter = candidates.remove(at);
    if candidates.is_empty() {
        entry.editions.remove(key);
        entry.shown_by.remove(key);
        entry.copy_of.remove(key);
        entry.automatic.remove(key);
    }
    let candidates = groups
        .get_mut(group)?
        .editions
        .entry(key.to_owned())
        .or_default();
    candidates.push(chapter);
    candidates.last()
}

mod alignments;
pub(super) use alignments::write_chapter_alignments;

#[cfg(test)]
pub(in crate::derive) mod tests;
