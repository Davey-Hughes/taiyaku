//! Copies of one volume under one key, and which one its edition shows:
//! `docs/superpowers/specs/2026-11-22-content-matching-copies-design.md` §1
//! and §3. The copies an edition does not show are [`Spare`]s of the shown
//! copy's first file, so a join, a follow or a Split carries them with it;
//! a copy some library would lose as a spare is an edition of its own (§5).

use std::cmp::{Ordering, Reverse};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::Connection;

use super::{
    Blocker, Candidate, DeriveReport, Group, GroupKey, Mode, Refusal, RefusedJoin, joins,
    page_order,
};
use crate::copies::{How, ShownBy, tall_enough};
use crate::matches::{Decision, Pair, State};
use crate::progress::{Unwatched, Watch};

/// A file whose pages its edition shows through another file.
#[derive(Clone)]
pub(super) struct Spare {
    pub candidate: Candidate,
    pub how: How,
    /// The stored pair and its score, where `how` is [`How::Content`].
    pub pair: Option<(i64, f64)>,
    /// How a host's copy was found, where only the shown copy's pair made it
    /// a spare by content: it is one only where the set leaves the work
    /// holding it, which [`super::settle_brought`] reads once that work is
    /// known.
    pub unless_home: Option<How>,
    /// The pages of its copy before its own first, counted from the first
    /// page of the file holding it: a chapter after the first of a copy of
    /// several files opens its page in the whole copy (§6), where its own page
    /// number would open a page of an earlier chapter. [`super::spare_rows`]
    /// adds the pages before the holding file.
    pub pages_before: u32,
    /// The copy's chapter reading. A byte alias of the holding candidate
    /// inherits the holding copy's reading until that copy becomes a spare.
    pub copy_chapter: Option<bool>,
    /// Whether a copy of its own volume, or one its chapter pairs with, is
    /// shown ahead of it, which need not be the file holding it: not so where
    /// only a volume's pages make it a copy (O768), or for bytes held twice.
    pub behind: bool,
}

/// A copy a stored pair moved from its own spelling's group into its host's
/// set (§4): where it comes from, as [`joins::origin`] gives it, and the
/// series it left and joined, which the tally of "Directories follow" counts
/// as it counts a file a join moved, so the spelling's other volumes follow.
pub(super) struct Moved {
    pub origin: (i64, String, Option<String>),
    pub from_series: Option<String>,
    pub to_series: Option<String>,
    /// The key of the edition it left, and every path of every file that
    /// edition brought, which [`super::retire`] reads the edition left on the
    /// mover's work against.
    pub key: String,
    pub paths: Vec<String>,
}

/// The copies among one edition's candidates, each as indices into them in
/// page order. Chapter-free parts form a copy apart from chapters joined by
/// name, so the volume can show all its original parts without showing the
/// chapters in their sequence. Each whole file is a copy on its own.
/// Loose chapters, including ranges and numberless chapters, form one copy
/// together: exact copies aside, every chapter of an entry edition shows.
pub(super) fn copies_of(candidates: &[Candidate]) -> Vec<Vec<usize>> {
    let mut copies = Vec::new();
    let mut parts = Vec::new();
    let mut chapters = Vec::new();
    for (at, candidate) in candidates.iter().enumerate() {
        if candidate.is_chapter() {
            chapters.push(at);
        } else if candidate.part.is_some() {
            parts.push(at);
        } else {
            copies.push(vec![at]);
        }
    }
    for mut pieces in [parts, chapters] {
        if !pieces.is_empty() {
            pieces.sort_by(|&a, &b| page_order(&candidates[a], &candidates[b]));
            copies.push(pieces);
        }
    }
    copies
}

/// The file of `copy` whose page height stands for it: the most pages, the
/// first in page order among equals. [`super::measure_heights`] measures this
/// file and no other, so the height the pick reads is one that was measured.
pub(super) fn measured_file<'c>(
    candidates: &'c [Candidate],
    copy: &[usize],
) -> Option<&'c Candidate> {
    copy.iter()
        .map(|&at| &candidates[at])
        .reduce(|a, b| if b.pages > a.pages { b } else { a })
}

/// Show one copy in each edition of two or more and file the rest, in order,
/// as spares of its first file (§3), or, where [`Reach::spare`] says no, as
/// editions of their own keyed `<key>-N`, each keeping a key its stored edition gives it and
/// the rest taking the lowest free N from 2 in pick order (§5), counting the spares, the
/// merges and those editions. First the copies stored pairs find under other spellings join
/// their hosts' sets ([`by_content`]), each answered as [`Moved`]. The admin's picks are
/// read and never written: a pick no copy holds waits for its bytes to come
/// back (§7). In [`Mode::Early`] it measures nothing.
///
/// # Errors
///
/// If the store refuses a read or a write.
pub(super) fn pick(
    conn: &Connection,
    mut groups: BTreeMap<GroupKey, Group>,
    frozen: &HashSet<i64>,
    watch: &dyn Watch,
    mode: Mode,
    report: &mut DeriveReport,
) -> Result<Picked, String> {
    let linked = by_content(conn, &mut groups, None, &mut joins::Standings::default())?;
    pick_linked(conn, groups, linked, (frozen, watch, mode), report)
}

/// [`pick`] in [`Mode::Early`], with pair `accepting` read as accepted
/// ([`crate::matches::pairs_accepting`]): a pair under one key links its copies
/// here, before any join, so an accept is read here first. Answers each pair it
/// would not link too. `standings` is of `groups`, for a caller that picks
/// from one grouping again and again.
///
/// # Errors
///
/// As [`pick`]'s.
pub(super) fn pick_accepting(
    conn: &Connection,
    mut groups: BTreeMap<GroupKey, Group>,
    frozen: &HashSet<i64>,
    accepting: Option<i64>,
    standings: &mut joins::Standings<'_>,
) -> Result<(Picked, Vec<RefusedJoin>), String> {
    #[cfg(test)]
    PICKS_ACCEPTING.with(|picks| picks.set(picks.get() + 1));
    let mut report = DeriveReport::default();
    let linked = by_content(conn, &mut groups, accepting, standings)?;
    let how = (frozen, &Unwatched as &dyn Watch, Mode::Early);
    let picked = pick_linked(conn, groups, linked, how, &mut report)?;
    Ok((picked, report.refused_joins))
}

#[cfg(test)]
thread_local! {
    /// How many times [`pick_accepting`] has run on the calling thread.
    pub(crate) static PICKS_ACCEPTING: std::cell::Cell<usize> =
        const { std::cell::Cell::new(0) };
}

/// The rest of [`pick`], over the groups [`by_content`] linked.
fn pick_linked(
    conn: &Connection,
    mut groups: BTreeMap<GroupKey, Group>,
    mut linked: Linked,
    (frozen, watch, mode): (&HashSet<i64>, &dyn Watch, Mode),
    report: &mut DeriveReport,
) -> Result<Picked, String> {
    let mut known = Known::read(conn)?;
    let reach = Reach::read(conn)?;
    report.refused_joins.append(&mut linked.refused);
    if mode == Mode::Full && !linked.grown.is_empty() {
        // A set a pair grew held one copy, or fewer, when grouping measured,
        // so its copies may have no height yet; measured now, as any set's,
        // so §3's height step reads every copy it can.
        let grown = linked
            .grown
            .iter()
            .filter_map(|(group, key)| groups.get(group)?.editions.get(key));
        super::measure_heights(conn, grown, frozen, watch, report)?;
        known.heights = crate::copies::heights(conn)?;
    }
    let reading = Reading {
        known,
        reach,
        linked,
        frozen,
    };
    let mut unmeasured: HashSet<String> = HashSet::new();
    for group in groups.values_mut() {
        let mut taken: BTreeSet<String> = group.editions.keys().cloned().collect();
        // The keys before any copy leaves as an edition of its own: such an
        // edition holds one copy, so there is nothing in it to pick.
        let keys: Vec<String> = taken.iter().cloned().collect();
        for key in &keys {
            unmeasured.extend(pick_edition(
                conn, &reading, group, key, &mut taken, report,
            )?);
        }
        let (merged, spares) = counted(group);
        report.merged += merged;
        report.spares += spares;
    }
    Ok(Picked {
        groups,
        moved: reading.linked.moved,
        unmeasured,
    })
}

/// What `group` counts toward [`DeriveReport::merged`] and
/// [`DeriveReport::spares`]: the files each edition shows beyond its first,
/// and the spares it holds.
pub(super) fn counted(group: &Group) -> (usize, usize) {
    group
        .editions
        .values()
        .fold((0, 0), |(merged, spares), candidates| {
            (
                merged + candidates.len().saturating_sub(1),
                spares + candidates.iter().map(|c| c.spares.len()).sum::<usize>(),
            )
        })
}

/// What the pick of an edition reads beyond its group: the store's word on
/// each copy, the libraries reaching each directory, the pairs [`by_content`]
/// applied, and the directories read frozen. The pick reads it once per
/// derive; placement reads its own, linking no copies
/// ([`Reading::unlinked`]), as a volume pair scored no chapter's pages.
pub(super) struct Reading<'f> {
    known: Known,
    reach: Reach,
    linked: Linked,
    frozen: &'f HashSet<i64>,
}

impl<'f> Reading<'f> {
    /// What a pick reads where no stored pair links copies, so each copy it
    /// files beside the shown one is a spare by name.
    ///
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn unlinked(conn: &Connection, frozen: &'f HashSet<i64>) -> Result<Self, String> {
        Ok(Self {
            known: Known::read(conn)?,
            reach: Reach::read(conn)?,
            linked: Linked::default(),
            frozen,
        })
    }
}

/// Show one copy of `group`'s edition `key` where it holds two or more, and
/// file the rest as spares of its first file, or as editions of their own
/// under keys `taken` does not hold, which it then holds, counting those
/// editions in `report`. Why the edition shows its copy, and which copy
/// Automatic would show, are named only where no pick of it has named them.
/// Answers the path of each of the edition's files where its order waits on a
/// page height the store lacks ([`waits_on_height`]), and none otherwise.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn pick_edition(
    conn: &Connection,
    reading: &Reading<'_>,
    group: &mut Group,
    key: &str,
    taken: &mut BTreeSet<String>,
    report: &mut DeriveReport,
) -> Result<Vec<String>, String> {
    let Reading {
        known,
        reach,
        linked,
        frozen,
    } = reading;
    let Some(candidates) = group.editions.get_mut(key) else {
        return Ok(Vec::new());
    };
    let copies = copies_of(candidates);
    if copies.len() < 2 {
        return Ok(Vec::new());
    }
    let waiting = if waits_on_height(candidates, &copies, known, frozen, true) {
        candidates
            .iter()
            .map(|candidate| candidate.path.clone())
            .collect()
    } else {
        Vec::new()
    };
    let stays = |shown: usize, copy: usize| reach.spare(candidates, &copies[shown], &copies[copy]);
    let Ordered {
        order,
        by,
        automatic,
    } = order_of(conn, key, candidates, &copies, known, frozen, &stays)?;
    // Named before `show` files the copies away from `candidates`. A pick
    // already run on this edition (a placement runs one again) named it from
    // the whole set: its other copies are spares by now, and the steps over
    // the copy it shows would name the picked copy Automatic.
    if let Some(&first) = automatic.and_then(|copy| copies[copy].first()) {
        group
            .automatic
            .entry(key.to_owned())
            .or_insert_with(|| candidates[first].sha256.clone());
    }
    let apart_here: HashSet<usize> = match order.split_first() {
        Some((&shown, rest)) => rest
            .iter()
            .copied()
            .filter(|&copy| !stays(shown, copy))
            .collect(),
        None => HashSet::new(),
    };
    let editions = show(candidates, &copies, &order, linked, |copy| {
        apart_here.contains(&copy)
    });
    file_apart(conn, group, key, editions, taken, report)?;
    if let Some(by) = by {
        group.shown_by.entry(key.to_owned()).or_insert(by);
    }
    Ok(waiting)
}

/// File each of `editions`, copies of `group`'s edition `key` it does not
/// show and keeps from being its spares, as an edition of its own keyed
/// `<key>-N` (§5): each keeping a key its stored edition gives it, the rest
/// taking the lowest free N from 2 in order, under keys `taken` does not
/// hold, which it then holds; each a copy of `key` and counted in
/// `report.copy_editions`. A volume's copies come here from
/// [`pick_edition`], and chapter copies placed in a volume from placement.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn file_apart(
    conn: &Connection,
    group: &mut Group,
    key: &str,
    editions: Vec<Vec<Candidate>>,
    taken: &mut BTreeSet<String>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    if editions.is_empty() {
        return Ok(());
    }
    let kept = group.editions.get(key).map_or(&[][..], Vec::as_slice);
    let mut apart: Vec<Vec<&Candidate>> = editions.iter().map(|own| own.iter().collect()).collect();
    // Chapters that stay beside a volume's own file become an edition too, after
    // these copies: no copy takes the key their stored edition gives them, or a
    // place on one of them would open the copy's pages.
    if !kept.iter().all(Candidate::is_chapter) {
        apart.push(kept.iter().filter(|file| file.is_chapter()).collect());
    }
    let (held, mut stored) = stored_keys(conn, group, key, &apart)?;
    let mut given: BTreeSet<String> = stored.drain(editions.len()..).flatten().collect();
    // Each copy keeps the key it was shown under while it stays apart, so one
    // gone or picked moves no other copy's readers; claimed first, so the
    // copies new to a key of their own skip them. `taken` bars no claim: the
    // keys filed before this one reserved its stored keys there, and a copy kept
    // from its own would change its number on every derive (O973).
    let mut own_keys: Vec<Option<String>> = Vec::with_capacity(editions.len());
    for own in stored {
        own_keys
            .push(own.filter(|own| !group.editions.contains_key(own) && given.insert(own.clone())));
    }
    taken.extend(held.into_iter().chain(given));
    for (edition, own) in editions.into_iter().zip(own_keys) {
        let own = own.unwrap_or_else(|| {
            let own = next_key(key, taken);
            taken.insert(own.clone());
            own
        });
        group.copy_of.insert(own.clone(), key.to_owned());
        report.copy_editions += 1;
        group.editions.insert(own, edition);
    }
    Ok(())
}

/// What [`pick`] answers.
pub(super) struct Picked {
    pub groups: BTreeMap<GroupKey, Group>,
    pub moved: Vec<Moved>,
    /// The path of every file in a set whose order waits on a page height the
    /// store lacks ([`waits_on_height`]), which an early pass leaves
    /// ([`super::fill::early_writes`]).
    pub unmeasured: HashSet<String>,
}

/// Whether the order of `copies` waits on a page height the store lacks: the
/// height step orders two or more of them, every copy or all but the one an
/// applying pick shows, and a copy's [`measured_file`] is one
/// [`super::measure_heights`] would measure now, held nowhere frozen and with
/// no `page_height` row. Its file, once measured, could show another copy.
fn waits_on_height(
    candidates: &[Candidate],
    copies: &[Vec<usize>],
    known: &Known,
    frozen: &HashSet<i64>,
    picks_apply: bool,
) -> bool {
    let picked = picks_apply
        && copies.iter().any(|copy| {
            copy.iter()
                .any(|&at| known.picks.contains_key(&candidates[at].sha256))
        });
    copies.len().saturating_sub(usize::from(picked)) >= 2
        && copies.iter().any(|copy| {
            measured_file(candidates, copy).is_some_and(|file| {
                !frozen.contains(&file.root_id) && !known.heights.contains_key(&file.sha256)
            })
        })
}

/// What [`by_content`] did: each joining pair's score, by its id; each
/// host's set it grew, as group and key; each copy it moved; and each pair it
/// would not link, for a hold on the side that would move or for a Split.
#[derive(Default)]
struct Linked {
    scores: HashMap<i64, f64>,
    grown: Vec<(GroupKey, String)>,
    moved: Vec<Moved>,
    refused: Vec<RefusedJoin>,
}

/// A set the pairs link so far: its editions, as group and key, its host
/// first, and the edges that linked it, as indices into the sorted edges.
#[derive(Default)]
struct Linking {
    sides: Vec<(GroupKey, String)>,
    applied: Vec<usize>,
}

/// A chapter-free copy a stored volume pair may link: a copy of one file, in
/// a group with a volume, read whole, and the libraries with matching on that
/// reach its directory or a copy's.
struct Seat {
    group: GroupKey,
    key: String,
    libraries: BTreeSet<i64>,
}

/// A series name with case, spaces and punctuation folded away, so
/// `Kaguya-sama Zunousen` and `Kaguya-sama_Zunousen` agree (§4). The one
/// fold derive reads two spellings of a series by, so a copy linked across
/// them and a chapter series read as its volumes' ([`super::series_fold`])
/// agree on which names are one.
pub(crate) fn folded(series: &str) -> String {
    series
        .chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

/// Each copy a pair may link, by digest, among the editions `pairs` name.
fn seats(
    conn: &Connection,
    groups: &BTreeMap<GroupKey, Group>,
    pairs: &[Pair],
) -> Result<HashMap<String, Seat>, String> {
    let named: HashSet<&str> = pairs
        .iter()
        .flat_map(|pair| [pair.new.sha_a.as_str(), pair.new.sha_b.as_str()])
        .collect();
    let whole: HashSet<String> = conn
        .prepare("SELECT sha256 FROM fingerprint WHERE outcome = 'whole'")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .map_err(|e| format!("reading which copies pairs find: {e}"))?;
    let reach = crate::matches::reach(conn)?;
    // Bytes held in two places take no part: a pair names a file by its
    // digest, so it cannot say which of the two would move.
    let mut held_at: HashMap<String, usize> = HashMap::new();
    for candidate in groups
        .values()
        .flat_map(|group| group.editions.values().flatten())
    {
        *held_at.entry(candidate.sha256.clone()).or_default() += 1;
    }
    let mut seats: HashMap<String, Seat> = HashMap::new();
    for (group_key, group) in groups {
        // A group in no series keys by its path and not its volume, so it has
        // no volume to meet another's at: it takes no part.
        if group.volume.is_none() || group.series.is_none() {
            continue;
        }
        for (key, candidates) in &group.editions {
            if !candidates.iter().any(|c| named.contains(c.sha256.as_str())) {
                continue;
            }
            for copy in copies_of(candidates) {
                let [only] = copy[..] else {
                    continue;
                };
                let file = &candidates[only];
                // A byte alias can add matching reach, but it cannot make a
                // chapter joined by name an endpoint of a volume pair.
                if file.is_chapter()
                    || held_at.get(&file.sha256) != Some(&1)
                    || !whole.contains(&file.sha256)
                {
                    continue;
                }
                let libraries = std::iter::once(file.root_id)
                    .chain(file.copies.iter().map(|copy| copy.root_id))
                    .filter_map(|root| reach.get(&root))
                    .flatten()
                    .copied()
                    .collect();
                seats.insert(
                    file.sha256.clone(),
                    Seat {
                        group: group_key.clone(),
                        key: key.clone(),
                        libraries,
                    },
                );
            }
        }
    }
    Ok(seats)
}

/// The two copies `pair` links, where it links any. One volume and range end,
/// as a pair across volumes is a file whose number is wrong or a match by
/// chance, and neither may hide a volume.
fn links(seats: &HashMap<String, Seat>, pair: &Pair) -> Option<joins::Edge> {
    let (a, b) = (seats.get(&pair.new.sha_a)?, seats.get(&pair.new.sha_b)?);
    if a.key != b.key
        || a.group == b.group
        || (a.group.1, a.group.2) != (b.group.1, b.group.2)
        || a.group.0.as_deref().map(folded) != b.group.0.as_deref().map(folded)
        || a.libraries.is_disjoint(&b.libraries)
    {
        return None;
    }
    Some(joins::Edge {
        pair: pair.id,
        v: pair.new.v,
        accepted: pair.decision == Some(Decision::Accepted),
        at: [a, b].map(|seat| (seat.group.clone(), seat.key.clone())),
    })
}

/// Those of `asked`, given as accepted, that [`by_content`] would link or
/// refuse: an accept of any other leaves the pick as it is, as a pair that
/// links no two copies is read for nothing else there.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn linking(
    conn: &Connection,
    groups: &BTreeMap<GroupKey, Group>,
    asked: &[Pair],
) -> Result<HashSet<i64>, String> {
    let seats = seats(conn, groups, asked)?;
    Ok(asked
        .iter()
        .filter(|pair| links(&seats, pair).is_some())
        .map(|pair| pair.id)
        .collect())
}

/// Join into one set two copies a stored pair finds to be one volume under
/// two spellings (§4): each a copy of one file, whichever its set shows, as
/// a link belongs to the set; in groups of one volume, under one key, apart,
/// their series folding equal, reached by one library with matching on, the
/// pair at the bar and not split. The host is the joins' host order's; a held
/// group never moves, though it may host; no set holds both files of a split
/// pair. Pairs go accepted first, then best, then by their files, so storage
/// order decides nothing; each mover's edition joins its host's set.
#[expect(
    clippy::similar_names,
    reason = "seats and sets are two of this module's domain words"
)]
fn by_content(
    conn: &Connection,
    groups: &mut BTreeMap<GroupKey, Group>,
    accepting: Option<i64>,
    standings: &mut joins::Standings<'_>,
) -> Result<Linked, String> {
    let failed = |e: rusqlite::Error| format!("reading which copies pairs find: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    // Each file of a split pair, with the files it is split from: a Split
    // keeps two files apart, and a third copy paired with both would
    // otherwise put them in one set again.
    let mut apart: HashMap<String, BTreeSet<String>> = HashMap::new();
    let mut pairs: Vec<Pair> = Vec::new();
    for pair in crate::matches::pairs_accepting(conn, accepting)? {
        if pair.state == State::Split {
            let (a, b) = (pair.new.sha_a, pair.new.sha_b);
            apart.entry(a.clone()).or_default().insert(b.clone());
            apart.entry(b).or_default().insert(a);
        } else if pair.at_bar() {
            pairs.push(pair);
        }
    }
    if pairs.is_empty() {
        return Ok(Linked::default());
    }
    let seats = seats(conn, groups, &pairs)?;
    let mut edges: Vec<(joins::Edge, [String; 2])> = Vec::new();
    for pair in pairs {
        if let Some(edge) = links(&seats, &pair) {
            edges.push((edge, [pair.new.sha_a, pair.new.sha_b]));
        }
    }
    if edges.is_empty() {
        return Ok(Linked::default());
    }
    edges.sort_by(|(one, a), (two, b)| {
        two.accepted
            .cmp(&one.accepted)
            .then_with(|| two.v.total_cmp(&one.v))
            .then_with(|| a.cmp(b))
    });
    let (held, _, by_hand) = joins::held(conn, groups)?;
    let plain: Vec<joins::Edge> = edges.iter().map(|(edge, _)| edge.clone()).collect();
    standings.read(conn, groups, &plain, &[])?;
    let rank = |(group, key): &(GroupKey, String)| -> joins::Rank {
        let kind = groups[group]
            .editions
            .get(key)
            .and_then(|candidates| {
                candidates.iter().find(|c| {
                    seats
                        .get(&c.sha256)
                        .is_some_and(|seat| seat.group == *group)
                })
            })
            .and_then(|file| super::resolved_metadata(std::slice::from_ref(file)).kind);
        let (age, work) = standings.of(group);
        (joins::kind_rank(kind.as_deref()), age, work, group.clone())
    };
    let files = |(group, key): &(GroupKey, String)| -> Vec<&str> {
        groups
            .get(group)
            .and_then(|group| group.editions.get(key))
            .into_iter()
            .flatten()
            .map(|candidate| candidate.sha256.as_str())
            .collect()
    };
    // The first file of `one` split from a file of `two`, and that file.
    let parted = |one: &[(GroupKey, String)], two: &[(GroupKey, String)]| -> Option<[String; 2]> {
        one.iter().flat_map(files).find_map(|own| {
            let from = apart.get(own)?;
            two.iter()
                .flat_map(files)
                .find(|file| from.contains(*file))
                .map(|file| [own.to_owned(), file.to_owned()])
        })
    };

    let mut refused: Vec<RefusedJoin> = Vec::new();
    let mut sets: Vec<Linking> = Vec::new();
    let mut of: BTreeMap<(GroupKey, String), usize> = BTreeMap::new();
    for (at, (edge, _)) in edges.iter().enumerate() {
        let [one, two] = edge.at.each_ref().map(|side| {
            *of.entry(side.clone()).or_insert_with(|| {
                sets.push(Linking {
                    sides: vec![side.clone()],
                    applied: Vec::new(),
                });
                sets.len() - 1
            })
        });
        if one == two {
            continue;
        }
        let (win, lose) = if rank(&sets[one].sides[0]) <= rank(&sets[two].sides[0]) {
            (one, two)
        } else {
            (two, one)
        };
        let moving = sets[lose].sides.iter().map(|(group, _)| group);
        let why = joins::hold(groups, &held, &by_hand, moving).or_else(|| {
            parted(&sets[one].sides, &sets[two].sides)
                .map(|files| (Refusal::Split, Blocker::Split { files }))
        });
        if let Some((why, blocked_by)) = why {
            refused.push(RefusedJoin {
                pair: edge.pair,
                why,
                blocked_by,
            });
            continue;
        }
        let losing = std::mem::take(&mut sets[lose]);
        for side in &losing.sides {
            of.insert(side.clone(), win);
        }
        sets[win].sides.extend(losing.sides);
        sets[win].applied.extend(losing.applied);
        sets[win].applied.push(at);
    }

    let mut linked = Linked {
        refused,
        ..Linked::default()
    };
    for Linking { sides, mut applied } in sets {
        let Some((host, movers)) = sides.split_first() else {
            continue;
        };
        if movers.is_empty() {
            continue;
        }
        applied.sort_unstable();
        for mover in movers {
            let Some((edge, files)) = applied
                .iter()
                .map(|&at| &edges[at])
                .find(|(edge, _)| edge.at.contains(mover))
            else {
                continue;
            };
            let hosting = groups
                .get(&host.0)
                .is_some_and(|group| group.editions.contains_key(&host.1));
            let Some(mut moving) = groups
                .get_mut(&mover.0)
                .filter(|_| hosting)
                .and_then(|group| group.editions.remove(&mover.1))
            else {
                continue;
            };
            // Every file the edition brings came by the pair, so none is a
            // spare by name or bytes, which would keep the host's work from
            // a removal its derive sends them back from.
            let paths: Vec<String> = moving
                .iter()
                .flat_map(|file| {
                    file.paths()
                        .chain(file.spares.iter().flat_map(|spare| spare.candidate.paths()))
                })
                .cloned()
                .collect();
            // Each file by the pair between this set and its mover that names
            // it, best first, so a copy shown keeps its own pair as its mark;
            // else by the pair that linked the mover.
            let between: Vec<&(joins::Edge, [String; 2])> = edges
                .iter()
                .filter(|(one, _)| {
                    one.at.contains(mover) && one.at.iter().all(|end| sides.contains(end))
                })
                .collect();
            for file in &mut moving {
                let own = between
                    .iter()
                    .find(|(_, named)| named.contains(&file.sha256))
                    .map(|(one, _)| one);
                if let Some(own) = own {
                    linked.scores.insert(own.pair, own.v);
                }
                file.joined_by = Some(own.map_or(edge.pair, |own| own.pair));
                if files.contains(&file.sha256) {
                    let (root, at, own) = joins::origin(file, mover.0.0.as_deref());
                    linked.moved.push(Moved {
                        origin: (root, at.to_owned(), own.map(str::to_owned)),
                        from_series: mover.0.0.clone(),
                        to_series: host.0.0.clone(),
                        key: mover.1.clone(),
                        paths: paths.clone(),
                    });
                }
            }
            linked.scores.insert(edge.pair, edge.v);
            if let Some(into) = groups
                .get_mut(&host.0)
                .and_then(|group| group.editions.get_mut(&host.1))
            {
                into.extend(moving);
            }
        }
        linked.grown.push(host.clone());
    }
    groups.retain(|_, group| !group.editions.is_empty());
    Ok(linked)
}

/// Which libraries reach each directory, and which of them show each copy as
/// an edition of its own, read once per derive (§5).
struct Reach {
    /// Each directory's libraries ([`crate::reach::of_libraries`]), by id.
    by_root: HashMap<i64, BTreeSet<i64>>,
    /// The libraries with `each_copy_an_edition` on.
    apart: HashSet<i64>,
}

impl Reach {
    fn read(conn: &Connection) -> Result<Self, String> {
        let switches: Vec<(i64, bool)> = conn
            .prepare("SELECT id, each_copy_an_edition FROM library")
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .map_err(|e| format!("reading which libraries show each copy apart: {e}"))?;
        let roots = crate::scan::roots(conn)?;
        let mut reach = Self {
            by_root: HashMap::new(),
            apart: HashSet::new(),
        };
        for (library, on) in switches {
            for root in crate::reach::of_libraries(&roots, &[library]) {
                reach.by_root.entry(root).or_default().insert(library);
            }
            if on {
                reach.apart.insert(library);
            }
        }
        Ok(reach)
    }

    /// The libraries reaching `file`, through its directory or a copy's.
    fn of_file(&self, file: &Candidate) -> BTreeSet<i64> {
        std::iter::once(file.root_id)
            .chain(file.copies.iter().map(|copy| copy.root_id))
            .filter_map(|root| self.by_root.get(&root))
            .flatten()
            .copied()
            .collect()
    }

    /// The libraries reaching every file of `copy`.
    fn of_whole(&self, candidates: &[Candidate], copy: &[usize]) -> BTreeSet<i64> {
        copy.iter()
            .map(|&at| self.of_file(&candidates[at]))
            .reduce(|a, b| a.intersection(&b).copied().collect())
            .unwrap_or_default()
    }

    /// Whether `copy` of `candidates` is a spare beside `shown`: every
    /// library reaching one of its files reaches every file of `shown` and
    /// has the switch off. Otherwise an account of some library would lose a
    /// volume, or pages of one, its library holds, or a library that asked to
    /// see each copy would not.
    fn spare(&self, candidates: &[Candidate], shown: &[usize], copy: &[usize]) -> bool {
        let whole = self.of_whole(candidates, shown);
        !self.shows_apart(candidates, copy)
            && copy
                .iter()
                .flat_map(|&at| self.of_file(&candidates[at]))
                .all(|library| whole.contains(&library))
    }

    /// Whether a library with the switch on reaches a file of `copy`.
    fn shows_apart(&self, candidates: &[Candidate], copy: &[usize]) -> bool {
        copy.iter()
            .flat_map(|&at| self.of_file(&candidates[at]))
            .any(|library| self.apart.contains(&library))
    }

    /// Whether `copy` can leave an edition showing the copies `shown` of
    /// `copies`: every library reaching a file of it that reaches none of those
    /// whole, and so would lose the chapter from its place, has the switch on.
    fn can_leave(
        &self,
        candidates: &[Candidate],
        copies: &[Vec<usize>],
        shown: &[usize],
        copy: usize,
    ) -> bool {
        let keeps: BTreeSet<i64> = shown
            .iter()
            .flat_map(|&kept| self.of_whole(candidates, &copies[kept]))
            .collect();
        copies[copy]
            .iter()
            .flat_map(|&at| self.of_file(&candidates[at]))
            .all(|library| keeps.contains(&library) || self.apart.contains(&library))
    }
}

/// `<key>-N` for the least N from 2 that `taken` does not hold.
fn next_key(key: &str, taken: &BTreeSet<String>) -> String {
    let mut n = 2;
    loop {
        let own = format!("{key}-{n}");
        if !taken.contains(&own) {
            return own;
        }
        n += 1;
    }
}

/// A stored member's digest and path, and whether its work is the group's own.
type StoredMember = ((String, String), bool);

/// The works holding any of the files named by their digests or their paths,
/// each with whether it stands at an address by its files alone.
pub(crate) const WORKS_HOLDING_FILES: &str = "SELECT DISTINCT w.id,
        w.series_id_hand IS NULL AND w.volume_hand IS NULL
        AND s.sort_title IS ?3 AND w.volume IS ?4 AND w.volume_end IS ?5
   FROM member m
   JOIN edition e ON e.id = m.edition_id
   JOIN work w ON w.id = e.work_id
   LEFT JOIN series s ON s.id = w.series_id
  WHERE m.sha256 IN (SELECT value FROM json_each(?1))
     OR m.path IN (SELECT value FROM json_each(?2))
  ORDER BY w.id";

/// What the works holding one of a set's files store (the files `group` shows
/// under `key`, and `apart` the copies leaving as editions): the keys holding
/// none of the set's files, which no copy takes, as readers' rows may wait there
/// or a rule or a hand document may have made the edition; and, for each of
/// `apart`, the `<key>-N` holding the most of its files, counted first in the
/// group's own work. A number another volume gave a copy is not its here where
/// this volume's work holds an edition of that number for other files, or a
/// place there would open the copy's pages.
fn stored_keys(
    conn: &Connection,
    group: &Group,
    key: &str,
    apart: &[Vec<&Candidate>],
) -> Result<(BTreeSet<String>, Vec<Option<String>>), String> {
    let failed = |e: rusqlite::Error| format!("reading the keys beside edition `{key}`: {e}");
    let held_by = |files: &[&Candidate]| -> (HashSet<String>, HashSet<String>) {
        let digests = files
            .iter()
            .flat_map(|file| {
                std::iter::once(file.sha256.clone()).chain(
                    file.spares
                        .iter()
                        .map(|spare| spare.candidate.sha256.clone()),
                )
            })
            .collect();
        let paths = files
            .iter()
            .flat_map(|file| {
                file.paths()
                    .chain(file.spares.iter().flat_map(|spare| spare.candidate.paths()))
                    .cloned()
            })
            .collect();
        (digests, paths)
    };
    let is_of = |(digests, paths): &(HashSet<String>, HashSet<String>),
                 (digest, path): &(String, String)| {
        digests.contains(digest) || paths.contains(path)
    };
    let kept = group.editions.get(key).into_iter().flatten();
    let files: Vec<&Candidate> = kept.chain(apart.iter().flatten().copied()).collect();
    let set = held_by(&files);
    let (own_digests, own_paths): (HashSet<&String>, HashSet<&String>) = {
        let own = || {
            group
                .editions
                .values()
                .flatten()
                .filter(|file| !file.is_chapter())
        };
        (
            own().map(|file| &file.sha256).collect(),
            own().flat_map(Candidate::paths).collect(),
        )
    };
    // One read for the whole set, so a work holding several of its files comes
    // back once.
    let listed = |named: Vec<&str>| {
        serde_json::to_string(&named)
            .map_err(|e| format!("naming the files beside edition `{key}`: {e}"))
    };
    let named = [
        listed(files.iter().map(|file| file.sha256.as_str()).collect())?,
        listed(files.iter().map(|file| file.path.as_str()).collect())?,
    ];
    // Whether a work stands at the group's address by its files alone: a number
    // or a series an admin gave it is not theirs. A work whose content another
    // group now has counts too, which `held_work` would pass over (O971).
    let holding: Vec<(i64, bool)> = conn
        .prepare_cached(WORKS_HOLDING_FILES)
        .and_then(|mut works| {
            let [digests, paths] = named;
            let at = rusqlite::params![digests, paths, group.series, group.volume, group.through];
            works
                .query_map(at, |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(failed)?;
    let mut editions = conn
        .prepare_cached(
            "SELECT e.key, m.sha256, m.path FROM edition e
               LEFT JOIN member m ON m.edition_id = e.id
              WHERE e.work_id = ?1",
        )
        .map_err(failed)?;
    // Each work numbers its `<key>-N` editions for itself, so one key can name
    // another volume's files too: they are counted first in the group's own work
    // (O768), the one at its address or, where none is, the one that held a file
    // of the volume's at the path it has, as the number is read from the path;
    // and where none did, the one that held one by its bytes, renamed since.
    let mut works = Vec::with_capacity(holding.len());
    for (work, addressed) in holding {
        let rows: Vec<(String, Option<(String, String)>)> = editions
            .query_map([work], |r| {
                let digest: Option<String> = r.get(1)?;
                Ok((r.get(0)?, digest.zip(r.get(2)?)))
            })
            .and_then(Iterator::collect)
            .map_err(failed)?;
        let held = || rows.iter().filter_map(|(_, file)| file.as_ref());
        let standing = (
            addressed,
            held().any(|(_, path)| own_paths.contains(path)),
            held().any(|(digest, _)| own_digests.contains(digest)),
        );
        works.push((standing, rows));
    }
    let nearest = works.iter().map(|(standing, _)| *standing).max();
    let mut stored: BTreeMap<String, Vec<StoredMember>> = BTreeMap::new();
    for (standing, rows) in works {
        let home = standing != (false, false, false) && Some(standing) == nearest;
        for (edition, file) in rows {
            let members = stored.entry(edition).or_default();
            members.extend(file.map(|file| (file, home)));
        }
    }
    let count = |members: &[StoredMember], files: &(HashSet<String>, HashSet<String>)| {
        members
            .iter()
            .filter(|(file, _)| is_of(files, file))
            .count()
    };
    // Whether this volume's own work holds the key for none of `files`, though
    // another volume's may hold them under it.
    let anothers = |members: &[StoredMember], files: &(HashSet<String>, HashSet<String>)| {
        let mut home = members.iter().filter(|(_, home)| *home).peekable();
        home.peek().is_some() && home.all(|(file, _)| !is_of(files, file))
    };
    let held = stored
        .iter()
        .filter(|(_, members)| count(members, &set) == 0 || anothers(members, &set))
        .map(|(edition, _)| edition.clone())
        .collect();
    let own = apart
        .iter()
        .map(|copy| {
            let theirs = held_by(copy);
            let at_home = |members: &[StoredMember]| {
                let home = members.iter().filter(|(_, home)| *home);
                let holds = home
                    .clone()
                    .filter(|(file, _)| is_of(&theirs, file))
                    .count();
                (holds, if holds > 0 { home.count() } else { 0 })
            };
            stored
                .iter()
                .filter(|(edition, members)| {
                    super::copy_set_of(edition) == Some(key)
                        && count(members, &theirs) > 0
                        && !anothers(members, &theirs)
                })
                // Of two holding as many, the one of more members: a chapter's
                // copy set apart stands alone in its edition.
                .min_by_key(|(edition, members)| {
                    let n = edition
                        .rsplit_once('-')
                        .and_then(|(_, n)| n.parse::<u32>().ok());
                    (
                        Reverse(at_home(members)),
                        Reverse(count(members, &theirs)),
                        Reverse(members.len()),
                        n,
                    )
                })
                .map(|(edition, _)| edition.clone())
        })
        .collect();
    Ok((held, own))
}

/// What the store says of every copy, read once per derive: each measured
/// digest's page height, and each picked digest's pick id.
struct Known {
    heights: HashMap<String, Option<u32>>,
    picks: BTreeMap<String, i64>,
}

impl Known {
    fn read(conn: &Connection) -> Result<Self, String> {
        Ok(Self {
            heights: crate::copies::heights(conn)?,
            picks: crate::copies::picks(conn)?,
        })
    }
}

/// What §3 orders one copy by.
struct Facts<'c> {
    /// The id of the newest pick naming one of its files' digests.
    pick: Option<i64>,
    /// Its largest file's page height: `None` unmeasured, or measured with
    /// no page header read.
    height: Option<u32>,
    /// Whether its largest file's height was measured at all.
    measured: bool,
    pages: u64,
    /// Its first file's `rel_path`, which the name step reads.
    first: &'c str,
    /// Its digests in page order: they break a tie of names, as two
    /// directories can hold one `rel_path` and walk order must not decide.
    digests: Vec<&'c str>,
    frozen: bool,
    /// Whether a file of it reads a chapter: in a volume's group, chapters
    /// joined by their name, which show only where no copy reads none.
    chapter: bool,
}

fn facts_of<'c>(
    candidates: &'c [Candidate],
    copy: &[usize],
    known: &Known,
    frozen: &HashSet<i64>,
) -> Facts<'c> {
    let files: Vec<&Candidate> = copy.iter().map(|&at| &candidates[at]).collect();
    let reading = measured_file(candidates, copy).and_then(|file| known.heights.get(&file.sha256));
    Facts {
        pick: files
            .iter()
            .filter_map(|file| known.picks.get(&file.sha256).copied())
            .max(),
        height: reading.copied().flatten(),
        measured: reading.is_some(),
        pages: files.iter().map(|file| u64::from(file.pages)).sum(),
        first: files.first().map_or("", |file| file.rel_path.as_str()),
        digests: files.iter().map(|file| file.sha256.as_str()).collect(),
        frozen: files.iter().any(|file| frozen.contains(&file.root_id)),
        chapter: files.iter().any(|file| file.is_chapter()),
    }
}

/// Whether copy `copy` of `facts` may show: one holding a chapter only where
/// every copy holds one. The volume's own file is the copy its work shows
/// (design, Delivery 3), whatever a chapter copy's height, pages, name or pick.
fn may_show(facts: &[Facts<'_>], copy: usize) -> bool {
    !facts[copy].chapter || facts.iter().all(|other| other.chapter)
}

/// What [`order_of`] answers for one edition's copies.
struct Ordered {
    /// The copies in pick order, as indices into `copies`.
    order: Vec<usize>,
    /// The step that put the first ahead of the next that stays beside it as
    /// a spare; none where no copy stays, as an edition of one copy shows it
    /// for no reason.
    by: Option<ShownBy>,
    /// Where a pick orders them, the copy Automatic would show,
    /// which the admin's panel names beside the pick (copies spec §7).
    automatic: Option<usize>,
}

/// The copies in pick order, the step that put the first ahead of the next
/// that `stays` beside it as a spare, given the shown copy and another, and
/// the copy Automatic would show where a pick applies.
fn order_of(
    conn: &Connection,
    key: &str,
    candidates: &[Candidate],
    copies: &[Vec<usize>],
    known: &Known,
    frozen: &HashSet<i64>,
    stays: &dyn Fn(usize, usize) -> bool,
) -> Result<Ordered, String> {
    let facts: Vec<Facts<'_>> = copies
        .iter()
        .map(|copy| facts_of(candidates, copy, known, frozen))
        .collect();
    let by_height = facts.iter().all(|copy| copy.height.is_some());
    // Step 1: of two picks in one set, the later, whose id is the higher.
    let picked = (0..facts.len())
        .filter(|&copy| may_show(&facts, copy))
        .filter_map(|copy| facts[copy].pick.map(|id| (id, copy)))
        .max()
        .map(|(_, copy)| copy);
    let spared = |order: &[usize]| match order.split_first() {
        Some((&first, rest)) => rest.iter().copied().find(|&copy| stays(first, copy)),
        None => None,
    };
    let Some(picked) = picked else {
        let (order, by) = unpicked_order(conn, key, &facts, by_height, &spared)?;
        return Ok(Ordered {
            order,
            by,
            automatic: None,
        });
    };
    let order = by_steps_starting(&facts, Some(picked), by_height);
    // A pick reads no height, so a paused copy measured later cannot move it:
    // the hold in [`unpicked_order`] is for an order that would change once
    // it is measured.
    let by = spared(&order).map(|_| ShownBy::Pick);
    // Automatic would order the copies by the steps, unless a
    // paused copy waits on its height: then the hold keeps the copy the work
    // shows, which once this derive is written is the picked one. Taken from
    // no stored row, so a second derive keeps what the first wrote.
    let automatic = if waits_on_a_pause(&facts) {
        picked
    } else {
        by_steps(&facts, by_height)
            .first()
            .copied()
            .unwrap_or(picked)
    };
    Ok(Ordered {
        order,
        by,
        automatic: Some(automatic),
    })
}

/// The copies of `facts` in the order of §3's steps after the pick, each
/// ordering only what the steps before it left tied.
fn by_steps(facts: &[Facts<'_>], by_height: bool) -> Vec<usize> {
    by_steps_starting(facts, None, by_height)
}

/// Order `facts` by §3's steps, placing `first` ahead of the rest when picked.
fn by_steps_starting(facts: &[Facts<'_>], first: Option<usize>, by_height: bool) -> Vec<usize> {
    let mut left: Vec<usize> = (0..facts.len())
        .filter(|&copy| Some(copy) != first)
        .collect();
    let mut order: Vec<usize> = first.into_iter().collect();
    while let Some(next) = best(facts, &left, by_height) {
        order.push(next);
        left.retain(|&copy| copy != next);
    }
    order
}

/// How [`chapter_copy_order`] files one copy of a set.
#[derive(Clone, Copy)]
pub(super) enum Filed {
    /// A member of the edition: the first copy, and each one that is neither
    /// a spare nor apart (O912).
    Shown,
    /// A spare of the shown copy `at`, and whether it would be one with no
    /// chapter linked to another by a volume's pages ([`Spare::behind`]).
    Under { at: usize, behind: bool },
    /// An edition of its own.
    Apart,
}

/// What [`chapter_copy_order`] answers for one set in an edition.
pub(super) struct ChapterOrder {
    /// The copies, best first, each a spare only of one before it.
    pub order: Vec<(usize, Filed)>,
    /// Whether measuring could change the order.
    pub waits: bool,
}

/// Order chapter copies by hand pick first, then height, page count and name.
/// While unpicked and a paused copy's height is unknown, keep the copy the
/// store shows (O320).
///
/// Each after the first is a spare of the first shown copy [`Reach::spare`]
/// allows: read against the first alone, a library that does not reach it would
/// be shown every other copy it does reach (O768). In a volume's edition
/// (`in_volume`) one that a library showing each copy as an edition of its own
/// reaches is that where [`Reach::can_leave`] allows. Any other stays shown.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn chapter_copy_order(
    conn: &Connection,
    reading: &Reading<'_>,
    key: &str,
    candidates: &[Candidate],
    copies: &[Vec<usize>],
    // Each chapter's set as its pairs alone make it.
    by_number: &HashMap<&str, usize>,
    in_volume: bool,
) -> Result<ChapterOrder, String> {
    let facts: Vec<_> = copies
        .iter()
        .map(|copy| facts_of(candidates, copy, &reading.known, reading.frozen))
        .collect();
    let picked = (0..facts.len())
        .filter_map(|copy| facts[copy].pick.map(|id| (id, copy)))
        .max()
        .map(|(_, copy)| copy);
    let order = if let Some(picked) = picked {
        by_steps_starting(&facts, Some(picked), true)
    } else {
        let mut order = by_steps(&facts, true);
        if waits_on_a_pause(&facts)
            && let Some(shown) = shown_chapter_copy(conn, key, &facts)?
        {
            order.retain(|&copy| copy != shown);
            order.insert(0, shown);
        }
        order
    };
    let reach = &reading.reach;
    let mut shown: Vec<usize> = Vec::new();
    // The copies its pairs alone would show.
    let mut ahead: Vec<usize> = Vec::new();
    let set = |copy: usize| by_number.get(candidates[copies[copy][0]].sha256.as_str());
    let order = order
        .into_iter()
        .map(|copy| {
            let own = &copies[copy];
            let behind = ahead.iter().any(|&kept| {
                set(kept).is_some()
                    && set(kept) == set(copy)
                    && reach.spare(candidates, &copies[kept], own)
            });
            let under = shown
                .iter()
                .copied()
                .find(|&kept| reach.spare(candidates, &copies[kept], own));
            let filed = if let Some(at) = under {
                Filed::Under { at, behind }
            } else if in_volume
                && !shown.is_empty()
                && reach.shows_apart(candidates, own)
                && reach.can_leave(candidates, copies, &shown, copy)
            {
                Filed::Apart
            } else {
                shown.push(copy);
                Filed::Shown
            };
            if !behind && !matches!(filed, Filed::Apart) {
                ahead.push(copy);
            }
            (copy, filed)
        })
        .collect();
    let waits = waits_on_height(candidates, copies, &reading.known, reading.frozen, true);
    Ok(ChapterOrder { order, waits })
}

/// The copy the store shows under this key, only when exactly one copy of
/// the set is a member. Before the first pick, both may still be members;
/// there is then no single copy to hold.
fn shown_chapter_copy(
    conn: &Connection,
    key: &str,
    facts: &[Facts<'_>],
) -> Result<Option<usize>, String> {
    let failed =
        |e: rusqlite::Error| format!("reading which chapter copy edition `{key}` shows: {e}");
    let mut member = conn
        .prepare_cached(
            "SELECT EXISTS(
                 SELECT 1 FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.sha256 = ?1 AND e.key = ?2
             )",
        )
        .map_err(failed)?;
    let mut shown = None;
    for (copy, facts) in facts.iter().enumerate() {
        for digest in &facts.digests {
            if member
                .query_row(rusqlite::params![digest, key], |row| row.get(0))
                .map_err(failed)?
            {
                if shown.replace(copy).is_some() {
                    return Ok(None);
                }
                break;
            }
        }
    }
    Ok(shown)
}

/// Whether a copy of `facts` is paused before it was measured, so its height
/// is not known and cannot be until its directory resumes (O320).
fn waits_on_a_pause(facts: &[Facts<'_>]) -> bool {
    facts.iter().any(|copy| copy.frozen && !copy.measured)
}

/// The copies of `facts` in §3's order with no pick, and the step that put
/// the first ahead of the next `spared` finds beside it as a spare.
fn unpicked_order(
    conn: &Connection,
    key: &str,
    facts: &[Facts<'_>],
    by_height: bool,
    spared: &dyn Fn(&[usize]) -> Option<usize>,
) -> Result<(Vec<usize>, Option<ShownBy>), String> {
    let mut order = by_steps(facts, by_height);
    let mut by = match (order.first(), spared(&order)) {
        (Some(&first), Some(next)) => separated_by(facts, first, next, by_height),
        _ => None,
    };
    // A paused directory's copy cannot be measured, so the pick would be made
    // without it and made again once it is: until then the set keeps the copy
    // its work shows, and why (O320). No pick applies here, so a stored `pick`
    // is a pick gone, and the steps below it wait on the paused copy: no step
    // is named, or the edition would offer an undo no pick answers.
    if waits_on_a_pause(facts)
        && let Some((held, held_by)) = shown_now(conn, key, facts)?
        && may_show(facts, held)
    {
        order.retain(|&copy| copy != held);
        order.insert(0, held);
        by = held_by.filter(|by| *by != ShownBy::Pick && spared(&order).is_some());
    }
    Ok((order, by))
}

/// The first of `among` by §3's order, each step ordering only what the
/// steps before it left tied: height, where `by_height`; pages, most first;
/// then the name, in natural order. A copy holding no chapter comes before
/// every step ([`may_show`]).
fn best(facts: &[Facts<'_>], among: &[usize], by_height: bool) -> Option<usize> {
    let has_whole = among.iter().any(|&copy| !facts[copy].chapter);
    let eligible = among
        .iter()
        .copied()
        .filter(|&copy| !has_whole || !facts[copy].chapter);
    let tallest = eligible.clone().filter_map(|copy| facts[copy].height).max();
    let tall = |copy: &usize| !by_height || tall_enough(facts[*copy].height, tallest);
    let most = eligible
        .clone()
        .filter(tall)
        .map(|copy| facts[copy].pages)
        .max();
    eligible
        .filter(|copy| tall(copy) && Some(facts[*copy].pages) == most)
        .min_by(|&a, &b| by_name(&facts[a], &facts[b]))
}

fn by_name(a: &Facts<'_>, b: &Facts<'_>) -> Ordering {
    taiyaku_read::natural_cmp(a.first, b.first).then_with(|| a.digests.cmp(&b.digests))
}

/// The step that put `first` ahead of `second`, by the order of [`best`]:
/// none where `second` holds a chapter and `first` none, which no step of
/// §3's names.
fn separated_by(
    facts: &[Facts<'_>],
    first: usize,
    second: usize,
    by_height: bool,
) -> Option<ShownBy> {
    if facts[second].chapter && !facts[first].chapter {
        return None;
    }
    let tallest = facts
        .iter()
        .filter(|copy| copy.chapter == facts[first].chapter)
        .filter_map(|copy| copy.height)
        .max();
    Some(
        if by_height && !tall_enough(facts[second].height, tallest) {
            ShownBy::Height
        } else if facts[first].pages != facts[second].pages {
            ShownBy::Pages
        } else {
            ShownBy::Name
        },
    )
}

/// The copy whose digests are exactly a stored edition of `key`'s members,
/// with the reason that edition gives for showing it. Of several such
/// editions, the one holding most of the set, its spares counted, is the
/// set's: a work no derive writes, where a fold or a move was refused, can
/// hold one copy's bytes too, and the copy it shows is not the one the set's
/// work shows. Of two holding as much, the lower edition id, so the hold
/// names one copy on every derive while the pause stands.
#[expect(
    clippy::similar_names,
    reason = "spared holds what the spares statement reads, as held does for members"
)]
fn shown_now(
    conn: &Connection,
    key: &str,
    facts: &[Facts<'_>],
) -> Result<Option<(usize, Option<ShownBy>)>, String> {
    let failed = |e: rusqlite::Error| format!("reading which copy edition `{key}` shows: {e}");
    let mut editions = conn
        .prepare_cached(
            "SELECT DISTINCT e.id, e.shown_by FROM edition e
               JOIN member m ON m.edition_id = e.id
              WHERE e.key = ?1 AND m.sha256 = ?2",
        )
        .map_err(failed)?;
    let mut members = conn
        .prepare_cached("SELECT sha256 FROM member WHERE edition_id = ?1")
        .map_err(failed)?;
    let mut spares = conn
        .prepare_cached("SELECT DISTINCT sha256 FROM spare WHERE edition_id = ?1")
        .map_err(failed)?;
    let set: HashSet<&str> = facts
        .iter()
        .flat_map(|copy| copy.digests.iter().copied())
        .collect();
    // How much of the set the best edition so far holds, and its id, the
    // lower ranking higher; then the copy it shows, and why.
    let mut rank: Option<(usize, Reverse<i64>)> = None;
    let mut shown = None;
    for (at, copy) in facts.iter().enumerate() {
        let Some(first) = copy.digests.first() else {
            continue;
        };
        let mut digests = copy.digests.clone();
        digests.sort_unstable();
        let found: Vec<(i64, Option<String>)> = editions
            .query_map(rusqlite::params![key, first], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .and_then(Iterator::collect)
            .map_err(failed)?;
        for (edition, by) in found {
            let mut held: Vec<String> = members
                .query_map([edition], |r| r.get(0))
                .and_then(Iterator::collect)
                .map_err(failed)?;
            held.sort_unstable();
            if !held.iter().map(String::as_str).eq(digests.iter().copied()) {
                continue;
            }
            let spared: Vec<String> = spares
                .query_map([edition], |r| r.get(0))
                .and_then(Iterator::collect)
                .map_err(failed)?;
            let holds = held.len()
                + spared
                    .iter()
                    .filter(|digest| set.contains(digest.as_str()))
                    .count();
            if rank.is_none_or(|rank| (holds, Reverse(edition)) > rank) {
                rank = Some((holds, Reverse(edition)));
                shown = Some((at, by.as_deref().and_then(ShownBy::parse)));
            }
        }
    }
    Ok(shown)
}

/// Whether edition `key` of `group` no longer shows the copy it showed when
/// last written, `held` its members and `spared` its spares, each a digest
/// and a path: a file it showed is now a spare or shown under another key, or
/// one it shows now was its spare. Any change of shown copy answers yes, so
/// [`super::drop_flags_off_old_copies`] carries no flag of the old copy onto
/// the new one's pages (copies spec §6); new bytes at the path it shows from,
/// or a file this edition did not hold taking its place, are no change of copy.
pub(super) fn shown_copy_changed(
    group: &Group,
    key: &str,
    held: &[(&str, &str)],
    spared: &[(&str, &str)],
) -> bool {
    let (mut shown, mut shown_at) = (HashSet::new(), HashSet::new());
    let (mut elsewhere, mut elsewhere_at) = (HashSet::new(), HashSet::new());
    for (other, candidates) in &group.editions {
        for candidate in candidates {
            if other == key {
                shown.insert(candidate.sha256.as_str());
                shown_at.extend(candidate.paths().map(String::as_str));
            } else {
                elsewhere.insert(candidate.sha256.as_str());
                elsewhere_at.extend(candidate.paths().map(String::as_str));
            }
            for spare in &candidate.spares {
                elsewhere.insert(spare.candidate.sha256.as_str());
                elsewhere_at.extend(spare.candidate.paths().map(String::as_str));
            }
        }
    }
    let is_shown =
        |(digest, path): &(&str, &str)| shown.contains(digest) || shown_at.contains(path);
    let moved = held.iter().any(|file| {
        !is_shown(file) && (elsewhere.contains(file.0) || elsewhere_at.contains(file.1))
    });
    // A spare holding a member's own bytes shows the same pages.
    let held_bytes: HashSet<&str> = held.iter().map(|(digest, _)| *digest).collect();
    let promoted = spared
        .iter()
        .any(|file| is_shown(file) && !held_bytes.contains(file.0));
    moved || promoted
}

/// Keep the first copy of `order` as the edition's candidates and file each
/// other copy's files after it as spares of its first file, each followed by
/// the spares it held; answer each copy `apart` names, in order, as the
/// files of an edition of its own, each keeping its spares.
fn show(
    candidates: &mut Vec<Candidate>,
    copies: &[Vec<usize>],
    order: &[usize],
    linked: &Linked,
    apart: impl Fn(usize) -> bool,
) -> Vec<Vec<Candidate>> {
    let Some((&shown, rest)) = order.split_first() else {
        return Vec::new();
    };
    // A shown copy a pair brought, whichever copy of the mover's set it is,
    // may be the one its own work showed, so the set may take that work by
    // its content and the host's work wait: the host's copies are then spares
    // by content, as one by name would fold the host's work and its rows onto
    // the set's, where a Split leaves them with the moved copy. Where the set
    // lands on the host's work after all, [`super::settle_brought`] files
    // them as they were found.
    let brought = copies[shown].iter().find_map(|&at| {
        candidates[at]
            .joined_by
            .filter(|pair| linked.scores.contains_key(pair))
    });
    let mut slots: Vec<Option<Candidate>> =
        std::mem::take(candidates).into_iter().map(Some).collect();
    let mut take = |copy: usize| -> Vec<Candidate> {
        copies[copy]
            .iter()
            .filter_map(|&at| slots[at].take())
            .collect()
    };
    let mut kept = take(shown);
    let mut spares = Vec::new();
    let mut editions = Vec::new();
    for &copy in rest {
        if apart(copy) {
            editions.push(take(copy));
            continue;
        }
        let mut before = 0_u32;
        let files = take(copy);
        let chapter = files.iter().any(Candidate::is_chapter);
        for mut candidate in files {
            let pages = candidate.pages;
            // A copy a pair brought into the set is a spare by content, with
            // that pair, and so are its bytes again; it marks an edition only
            // where it is shown.
            let own = candidate.joined_by.take();
            let pair = own
                .or(brought)
                .and_then(|pair| linked.scores.get(&pair).map(|&v| (pair, v)));
            let hosts = own.is_none() && pair.is_some();
            file_spare(
                &mut spares,
                Spare {
                    candidate,
                    how: if pair.is_some() {
                        How::Content
                    } else {
                        How::Name
                    },
                    pair,
                    unless_home: hosts.then_some(How::Name),
                    pages_before: before,
                    copy_chapter: Some(chapter),
                    behind: true,
                },
            );
            before = before.saturating_add(pages);
        }
    }
    if let Some(first) = kept.first_mut() {
        first.spares.extend(spares);
    }
    *candidates = kept;
    editions
}

/// File a copy and then the spares it held: the store writes only the spares
/// of shown files, so nesting a held spare would lose its row.
pub(super) fn file_spare(spares: &mut Vec<Spare>, mut spare: Spare) {
    let held = std::mem::take(&mut spare.candidate.spares);
    let (behind, before, chapter, pair, unless_home) = (
        spare.behind,
        spare.pages_before,
        spare.copy_chapter,
        spare.pair,
        spare.unless_home,
    );
    spares.push(spare);
    spares.extend(held.into_iter().map(|mut spare| {
        spare.pages_before = spare.pages_before.saturating_add(before);
        spare.copy_chapter = spare.copy_chapter.or(chapter);
        spare.behind |= behind;
        if pair.is_some() {
            if unless_home.is_some() {
                spare.unless_home = Some(spare.how);
            }
            spare.how = How::Content;
            spare.pair = pair;
        }
        spare
    }));
}

#[cfg(test)]
pub(in crate::derive) mod tests;
