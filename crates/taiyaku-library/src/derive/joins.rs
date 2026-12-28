//! Which stored pairs apply at this derive (spec §1 and §4 of
//! `docs/superpowers/specs/2026-11-19-content-matching-volume-joins-design.md`):
//! the match table, the fingerprints and the libraries are read on the
//! connection derive is given, so a preview sees what a derive would.
//!
//! Who takes part is read from the groups this derive's files and rules make,
//! never from the works the last derive wrote, so the same files, rules and
//! match rows give the same answer. The works are asked only which hold a
//! file by an admin's hand value, which lives nowhere else, and which of
//! those editions a join brought in, since a host's hand values are not its
//! guest's.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension};
use taiyaku_core::{
    Alignment, Direction, Edition, Half, PageRange, Quality, Run, RunEntry, Slot, SlotSpan,
    SolverInfo, Source, average_run_length, paired_slots, rounded_avg_run, verdict,
};

use super::{Blocker, Candidate, DeriveReport, Documents, Group, GroupKey, Refusal, RefusedJoin};
use crate::copies::How;
use crate::follow::{Onto, Row};
use crate::librarydoc::{EditionKind, parse_edition_kind};
use crate::matches::{self, Decision, Pair, State};

/// The page hash the match pass's solver reads, as `align` records its own.
pub(super) const SOLVER_HASH: &str = "dhash-16";

/// A pair that applies, and where its two files sit in this derive's groups:
/// `(group, edition key)`, the pair's smaller digest first.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Edge {
    pub pair: i64,
    pub v: f64,
    /// An admin accepted the pair, so it goes before every pair the scorer
    /// alone put at the bar (call 4 of the align suggestions spec).
    pub accepted: bool,
    pub at: [(GroupKey, String); 2],
}

/// What [`applicable`] finds.
#[derive(Debug, Default)]
pub(super) struct Applicable {
    /// Pairs between the files of two groups.
    pub edges: Vec<Edge>,
    /// Pairs whose files names already put in one group, which join nothing.
    pub together: Vec<Edge>,
    /// Each group a rule's literal series or an admin's hand value holds
    /// where it is: it never moves to join another, though another may join
    /// it, since hand values on the host never stop a join.
    pub held: BTreeSet<GroupKey>,
    /// Of those, each group only an admin's hand values hold, and the series
    /// the works holding them stand in, where that is one: a hand value keeps
    /// a work where it stands (spec §4), so a group whose work followed there
    /// before the admin's edit follows there again, and no other.
    pub stands: BTreeMap<GroupKey, String>,
    /// Each digest a work an admin set by hand holds, which names the file a
    /// hand value holds.
    pub by_hand: HashSet<String>,
    /// Each file of a pair an admin split, with the files it is split from:
    /// neither joins a component holding the other (spec §5).
    pub apart: HashMap<String, BTreeSet<String>>,
    /// Each pair of `edges` or `together` naming a spare, with the spares it
    /// names. It links the spare's set as a pair of its shown copy would,
    /// since a content link belongs to the copy set (copies spec §4); a pair
    /// of the shown copy marks the edition before it.
    pub spared: HashMap<i64, BTreeSet<String>>,
    /// Each split pair, and each pair naming one file of a spare copy in
    /// several files, which [`seats`] leaves out.
    pub refused: Vec<RefusedJoin>,
}

/// What [`apply`] did with the pairs that apply.
#[derive(Debug, Default)]
pub(super) struct Joins {
    /// Each digest that joined another group's work, and the host group it
    /// joined.
    pub moved: BTreeMap<String, GroupKey>,
    /// Every pair that applies whose two files end in one group, its `at`
    /// naming that group.
    pub aligned: Vec<Edge>,
    /// Each edition a join brought into another group's work: the group it
    /// ended in, and its key.
    pub guests: BTreeSet<Side>,
}

/// An edition as a join sees it: its group, and its key there.
type Side = (GroupKey, String);

/// Each group as it ranks for hosting a component, best first: the best kind
/// of its editions in that component (official, fan, raw, then any other or
/// none), its series' age, its work's age, then its key.
pub(super) type Rank = (u8, Age, (bool, i64), GroupKey);

/// A series' age: its row's id, or after every row by its title where it has
/// none yet, as this derive's own series rows are minted after [`apply`].
type Age = (bool, i64, Option<String>);

/// A group's [`Rank`] after its kind: its series' age, then its work's.
type Standing = (Age, (bool, i64));

/// Editions the applied pairs and names link so far, at most one per key: a
/// file whose key the component holds stays out (spec §4, "Edition labels").
/// A group's editions are in more than one once a join leaves some behind,
/// for a key the other side holds or for a Split.
#[derive(Default, Clone)]
struct Component {
    /// The group ranking best by the editions it holds here.
    host: GroupKey,
    groups: Vec<GroupKey>,
    /// Each edition key the host's work will hold, and the group whose
    /// edition it is.
    keys: BTreeMap<String, GroupKey>,
    /// The edges that linked it, as indices into the sorted edges, in order.
    applied: Vec<usize>,
}

/// What linking reads and never changes.
struct Ground<'g> {
    groups: &'g BTreeMap<GroupKey, Group>,
    edges: &'g [Edge],
    held: &'g BTreeSet<GroupKey>,
    by_hand: &'g HashSet<String>,
    apart: &'g HashMap<String, BTreeSet<String>>,
    /// Each edition's kind, as [`kind_rank`] ranks it.
    kinds: BTreeMap<Side, u8>,
    /// Each group's [`Rank`] after its kind.
    standing: &'g BTreeMap<GroupKey, Standing>,
}

impl<'g> Ground<'g> {
    /// The digests of an edition's files, its spares' too: a Split keeps a
    /// set apart whichever of its copies the split pair names, as a pair
    /// links it whichever copy it names.
    fn files(&self, (group, key): &Side) -> Vec<&'g str> {
        self.groups
            .get(group)
            .and_then(|group| group.editions.get(key))
            .into_iter()
            .flatten()
            .flat_map(|candidate| {
                std::iter::once(candidate.sha256.as_str()).chain(
                    candidate
                        .spares
                        .iter()
                        .map(|spare| spare.candidate.sha256.as_str()),
                )
            })
            .collect()
    }

    /// Whether a file of `one` is split from a file of any of `others`.
    fn parted<'s>(&self, one: &Side, others: impl IntoIterator<Item = &'s Side>) -> bool {
        self.parted_files(one, others).is_some()
    }

    /// The first file of `one` split from a file of any of `others`, and
    /// that file.
    fn parted_files<'s>(
        &self,
        one: &Side,
        others: impl IntoIterator<Item = &'s Side>,
    ) -> Option<[String; 2]> {
        let from: Vec<(&str, &BTreeSet<String>)> = self
            .files(one)
            .into_iter()
            .filter_map(|file| self.apart.get(file).map(|apart| (file, apart)))
            .collect();
        if from.is_empty() {
            return None;
        }
        others.into_iter().find_map(|other| {
            self.files(other).into_iter().find_map(|file| {
                from.iter()
                    .find(|(_, apart)| apart.contains(file))
                    .map(|(own, _)| [(*own).to_owned(), file.to_owned()])
            })
        })
    }

    /// [`Refusal::KeyTaken`]: `holder` shows the key `moving` would bring.
    fn key_taken(&self, holder: &Side, moving: &Side) -> (Refusal, Blocker) {
        let shown = |(group, key): &Side| {
            self.groups
                .get(group)
                .and_then(|group| group.editions.get(key))
                .and_then(|files| files.first())
                .map(|file| file.sha256.clone())
                .unwrap_or_default()
        };
        (
            Refusal::KeyTaken,
            Blocker::KeyTaken {
                key: moving.1.clone(),
                holder: shown(holder),
                moving: shown(moving),
            },
        )
    }

    /// How `group` ranks by the editions `keys` holds of it.
    fn rank(&self, keys: &BTreeMap<String, GroupKey>, group: &GroupKey) -> Rank {
        let kind = keys
            .iter()
            .filter(|(_, of)| *of == group)
            .map(|(key, _)| {
                self.kinds
                    .get(&(group.clone(), key.clone()))
                    .copied()
                    .unwrap_or(3)
            })
            .min()
            .unwrap_or(3);
        let (age, work) = self.standing[group].clone();
        (kind, age, work, group.clone())
    }

    /// The component holding `keys`, linked by `applied`.
    fn component(&self, keys: BTreeMap<String, GroupKey>, mut applied: Vec<usize>) -> Component {
        let mut groups: Vec<GroupKey> = Vec::new();
        for group in keys.values() {
            if !groups.contains(group) {
                groups.push(group.clone());
            }
        }
        let host = groups
            .iter()
            .min_by_key(|group| self.rank(&keys, group))
            .cloned()
            .unwrap_or_default();
        applied.sort_unstable();
        applied.dedup();
        Component {
            host,
            groups,
            keys,
            applied,
        }
    }

    /// The edges of `applied` whose two editions are both in `within`.
    fn within<'a>(
        &'a self,
        applied: &'a [usize],
        within: &'a BTreeSet<Side>,
    ) -> impl Iterator<Item = usize> + 'a {
        applied
            .iter()
            .copied()
            .filter(|one| self.edges[*one].at.iter().all(|side| within.contains(side)))
    }
}

/// Each edition `keys` holds.
fn sides(keys: &BTreeMap<String, GroupKey>) -> impl Iterator<Item = Side> + '_ {
    keys.iter().map(|(key, group)| (group.clone(), key.clone()))
}

/// The components the pairs link so far.
#[derive(Default)]
struct Linking {
    components: Vec<Component>,
    /// Each edition by the component it is in.
    of: BTreeMap<Side, usize>,
    /// Each edition a join left behind that no pair has taken in since.
    left: BTreeSet<Side>,
    /// Each group a join took part in, even one a join then left behind: it
    /// stays where it is rather than follow its directory.
    touched: BTreeSet<GroupKey>,
}

impl Linking {
    /// Link the two components edge `at` names, the losing side's editions
    /// joining the winner's host, unless that would move a held group, put
    /// two files under one key or a split pair's two files in one component,
    /// or part a group's editions left behind. Answers which, having linked
    /// nothing.
    #[expect(
        clippy::similar_names,
        reason = "won and lost hold the sides of the components win and lose index"
    )]
    fn link(&mut self, ground: &Ground<'_>, at: usize) -> Result<(), (Refusal, Blocker)> {
        let edge = &ground.edges[at];
        let (ca, cb) = (self.of[&edge.at[0]], self.of[&edge.at[1]]);
        if ca == cb {
            return Ok(());
        }
        let rank = |c: &Component| ground.rank(&c.keys, &c.host);
        let (win, lose) = if rank(&self.components[ca]) <= rank(&self.components[cb]) {
            (ca, cb)
        } else {
            (cb, ca)
        };
        let moving = if lose == ca { &edge.at[0] } else { &edge.at[1] };
        let (winning, losing) = (&self.components[win], &self.components[lose]);
        let won: Vec<Side> = sides(&winning.keys).collect();
        let lost: BTreeSet<Side> = sides(&losing.keys).collect();
        let taken = |side: &Side| winning.keys.contains_key(&side.1);
        let named = |side: &Side| {
            losing
                .applied
                .iter()
                .any(|one| ground.edges[*one].at.contains(side))
        };
        // A held group never moves, though it may host.
        if let Some(why) = hold(ground.groups, ground.held, ground.by_hand, &losing.groups) {
            return Err(why);
        }
        if let Some(files) = ground.parted_files(moving, &won) {
            return Err((Refusal::Split, Blocker::Split { files }));
        }
        // Two files under one key are copies under one label, which content
        // matching does not settle: the moving file needs its key free, and
        // another edition of its side whose key is taken stays behind, unless
        // a join already made names its file, which leaving it there would
        // undo.
        let blocked = std::iter::once(moving)
            .filter(|&side| taken(side))
            .chain(lost.iter().filter(|&side| taken(side) && named(side)))
            .next();
        if let Some(side) = blocked {
            let holder = (winning.keys[&side.1].clone(), side.1.clone());
            return Err(ground.key_taken(&holder, side));
        }
        // Of the losing side, only what the moving file reaches joins, never
        // through a file split from one on the winning side, or whose key that
        // side holds. The rest is left behind, in parts its edges and names
        // still tie together.
        let free: BTreeSet<Side> = lost
            .iter()
            .filter(|side| !taken(side) && !ground.parted(side, &won))
            .cloned()
            .collect();
        let joining = reach(
            ground.edges,
            &losing.applied,
            &free,
            BTreeSet::from([moving.clone()]),
        );
        let mut rest: BTreeSet<Side> = lost.difference(&joining).cloned().collect();
        let mut parts = Vec::new();
        while let Some(first) = rest.first().cloned() {
            let part = reach(
                ground.edges,
                &losing.applied,
                &rest,
                BTreeSet::from([first]),
            );
            rest.retain(|side| !part.contains(side));
            parts.push(part);
        }
        let mut keys = winning.keys.clone();
        keys.extend(
            joining
                .iter()
                .map(|(group, key)| (key.clone(), group.clone())),
        );
        let mut applied = winning.applied.clone();
        applied.extend(ground.within(&losing.applied, &joining));
        applied.push(at);
        let grown = ground.component(keys, applied);
        // Names tie a group's editions left behind: a part joins each
        // component holding editions left behind of one of its groups, the
        // winner's too, and so whatever that one holds. Where that would put
        // two files under one key, a split pair's files together or a held
        // group under another host, the edge applies nothing, so a group's
        // editions left behind are never in two components.
        let mut unions: Vec<(BTreeSet<usize>, Vec<usize>)> = Vec::new();
        for (index, part) in parts.iter().enumerate() {
            let mut union: (BTreeSet<usize>, Vec<usize>) = (
                self.left
                    .iter()
                    .filter(|side| part.iter().any(|one| one.0 == side.0))
                    .map(|side| self.of[side])
                    .filter(|component| *component != lose)
                    .collect(),
                vec![index],
            );
            unions.retain(|(components, members)| {
                if components.is_disjoint(&union.0) {
                    return true;
                }
                union.0.extend(components);
                union.1.extend(members);
                false
            });
            unions.push(union);
        }
        let mut planned = Vec::new();
        for (components, members) in &unions {
            let mut all: Vec<Side> = Vec::new();
            let mut applied = Vec::new();
            for &one in components {
                let component = if one == win {
                    &grown
                } else {
                    &self.components[one]
                };
                all.extend(sides(&component.keys));
                applied.extend(&component.applied);
            }
            for &member in members {
                all.extend(parts[member].iter().cloned());
                applied.extend(ground.within(&losing.applied, &parts[member]));
            }
            let mut keys = BTreeMap::new();
            for (n, side) in all.iter().enumerate() {
                if let Some(files) = ground.parted_files(side, &all[n + 1..]) {
                    return Err((Refusal::Split, Blocker::Split { files }));
                }
                if let Some(holder) = keys.insert(side.1.clone(), side.0.clone()) {
                    return Err(ground.key_taken(&(holder, side.1.clone()), side));
                }
            }
            let component = ground.component(keys, applied);
            let guests = component
                .groups
                .iter()
                .filter(|group| **group != component.host);
            if let Some(why) = hold(ground.groups, ground.held, ground.by_hand, guests) {
                return Err(why);
            }
            planned.push((components.clone(), component));
        }
        let took_part: Vec<GroupKey> = winning
            .groups
            .iter()
            .chain(&losing.groups)
            .cloned()
            .collect();
        self.touched.extend(took_part);
        for side in &joining {
            self.left.remove(side);
            self.of.insert(side.clone(), win);
        }
        for part in &parts {
            self.left.extend(part.iter().cloned());
        }
        self.components[win] = grown;
        self.components[lose] = Component::default();
        for (components, component) in planned {
            let into = if components.contains(&win) {
                win
            } else if let Some(&first) = components.first() {
                first
            } else {
                self.components.push(Component::default());
                self.components.len() - 1
            };
            for &one in &components {
                self.components[one] = Component::default();
            }
            for side in sides(&component.keys) {
                self.of.insert(side, into);
            }
            self.components[into] = component;
        }
        Ok(())
    }

    /// Why the two editions `edge` names, of one group, end in two components,
    /// where they do: names would keep them together, so a join took one and
    /// left the other for a Split or for its key.
    fn left_apart(&self, ground: &Ground<'_>, edge: &Edge) -> Option<(Refusal, Blocker)> {
        let [one, two] = &edge.at;
        let (at, beside) = (self.of.get(one)?, self.of.get(two)?);
        if at == beside {
            return None;
        }
        let with =
            |component: &usize| -> Vec<Side> { sides(&self.components[*component].keys).collect() };
        let parted = ground
            .parted_files(one, &with(beside))
            .or_else(|| ground.parted_files(two, &with(at)));
        Some(if let Some(files) = parted {
            (Refusal::Split, Blocker::Split { files })
        } else {
            // The key that kept the two apart is one's, shown in the other's
            // component. The pair's order is its digests', which says nothing
            // of which was left behind, so both are asked.
            let held = |side: &Side, across: &usize| {
                let group = self.components[*across].keys.get(&side.1)?;
                Some(ground.key_taken(&(group.clone(), side.1.clone()), side))
            };
            held(two, at)
                .or_else(|| held(one, beside))
                .unwrap_or_else(|| ground.key_taken(one, two))
        })
    }
}

/// Join the groups the pairs that apply link (spec §4): each component
/// becomes its host's group, the host keeping its series, volume and hub.
/// Edges are taken best first (accepted ones, by call 4 of the align
/// suggestions spec, then V, a pair within one series, the older series of
/// the two, the newer and the digests), so the outcome depends on neither
/// scan order nor the order the pairs were stored in.
/// The groups no join touched then [`follow`] their directories, where the
/// files joins moved and the copies `moved` names lead.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn apply(
    conn: &Connection,
    mut groups: BTreeMap<GroupKey, Group>,
    moved: &[super::copy_sets::Moved],
    lost: Option<super::runs::Lost<'_>>,
    report: &mut DeriveReport,
) -> Result<(BTreeMap<GroupKey, Group>, Joins), String> {
    let _snapshot =
        crate::one_snapshot(conn).map_err(|e| format!("reading what joins apply: {e}"))?;
    let Applicable {
        mut edges,
        mut together,
        held,
        stands,
        by_hand,
        apart,
        spared,
        refused,
    } = applicable(conn, &groups, &matches::pairs(conn)?)?;
    report.refused_joins.extend(refused);
    // A copy a pair moved into another spelling's set counts in its
    // directory's tally as a file a join moved does (copies spec §4).
    let mut tallies: Tallies = BTreeMap::new();
    for copy in moved {
        let (root, at, _) = &copy.origin;
        *tallies
            .entry((*root, at.clone(), copy.from_series.clone()))
            .or_default()
            .entry(copy.to_series.clone())
            .or_default() += 1;
    }
    if edges.is_empty() && together.is_empty() && tallies.is_empty() {
        return Ok((groups, Joins::default()));
    }
    let mut standings = Standings::by(lost);
    standings.read(conn, &groups, &edges, &together)?;
    in_order(&mut edges, &groups, &standings, &spared);
    in_order(&mut together, &groups, &standings, &spared);
    let (ground, linking, refused) = link(
        &groups,
        (&edges, &together),
        (&held, &by_hand, &apart),
        &standings,
    );
    report.refused_joins.extend(refused);

    // What each component but a whole group alone writes: its host, the hub
    // it takes where its work is new or its own hub left (the host's best
    // edition here, in a part left behind hosting nothing too), and each guest
    // edition with the pair that marks it, the first linking edge naming its
    // file, else the first naming another file of its group, which marks
    // nothing.
    let Linking {
        components,
        mut touched,
        ..
    } = linking;
    let mut joined = Vec::new();
    for component in components {
        let Component {
            host,
            groups: linked,
            keys,
            applied,
        } = component;
        let whole = groups
            .get(&host)
            .is_some_and(|group| group.editions.len() == keys.len());
        if linked.is_empty() || (linked.len() == 1 && whole) {
            continue;
        }
        touched.extend(linked);
        let hub_hint = keys
            .iter()
            .filter(|(_, group)| **group == host)
            .min_by_key(|(key, group)| {
                let kind = ground.kinds.get(&((*group).clone(), (*key).clone()));
                (kind.copied().unwrap_or(3), *key)
            })
            .map(|(key, _)| key.clone());
        let within: BTreeSet<Side> = sides(&keys).collect();
        let mut guests = Vec::new();
        for (key, from) in keys {
            if from == host {
                continue;
            }
            let side = (from.clone(), key.clone());
            // Every pair between this edition and the rest of its component,
            // best first, not only the one that linked it: a pair through a
            // spare may link first, and the shown copy's own still marks it.
            let between: Vec<&Edge> = edges
                .iter()
                .filter(|edge| {
                    edge.at.contains(&side) && edge.at.iter().all(|end| within.contains(end))
                })
                .collect();
            let own_spares: HashSet<&str> = groups[&from]
                .editions
                .get(&key)
                .into_iter()
                .flatten()
                .flat_map(|candidate| &candidate.spares)
                .map(|spare| spare.candidate.sha256.as_str())
                .collect();
            let through_spare = |edge: &Edge| {
                spared.get(&edge.pair).is_some_and(|files| {
                    files.iter().any(|file| own_spares.contains(file.as_str()))
                })
            };
            let mark = between
                .iter()
                .find(|edge| !through_spare(edge))
                .map(|edge| edge.pair)
                .or_else(|| {
                    applied
                        .iter()
                        .find(|one| edges[**one].at.contains(&side))
                        .or_else(|| {
                            applied
                                .iter()
                                .find(|one| edges[**one].at.iter().any(|(group, _)| *group == from))
                        })
                        .or(applied.first())
                        .map(|first| edges[*first].pair)
                });
            let Some(mark) = mark else {
                continue;
            };
            // Each spare a pair between them names, with the first such pair,
            // so each link has a row offering its Split.
            let mut through: HashMap<&str, (i64, f64)> = HashMap::new();
            for edge in &between {
                for file in spared.get(&edge.pair).into_iter().flatten() {
                    if own_spares.contains(file.as_str()) {
                        through.entry(file.as_str()).or_insert((edge.pair, edge.v));
                    }
                }
            }
            guests.push((from, key, mark, through));
        }
        joined.push((host, hub_hint, guests));
    }

    // Every guest leaves its group before any arrives, so a host can take in
    // a key one of its own editions leaves for another component. Why an
    // edition shows its copy goes with it, as do the key its set keeps and the
    // copy the automatic order would show: the key it leaves may take another
    // edition, which must not show its copy for the reason of the one gone,
    // nor name a set it is no copy of or a copy it does not hold.
    let mut moved = BTreeMap::new();
    let mut ends: BTreeMap<Side, GroupKey> = BTreeMap::new();
    let mut arriving = Vec::new();
    for (host, _, guests) in &joined {
        let series = groups[host].series.clone();
        for (from, key, pair, through) in guests {
            let (mut moving, shown_by, copy_of, automatic) = groups
                .get_mut(from)
                .map(|group| {
                    (
                        group.editions.remove(key).unwrap_or_default(),
                        group.shown_by.remove(key),
                        group.copy_of.remove(key),
                        group.automatic.remove(key),
                    )
                })
                .unwrap_or_default();
            for candidate in &mut moving {
                candidate.joined_by = Some(*pair);
                // A spare a joining pair names is a copy by content on the
                // host's work, with that pair, so a Split finds the file the
                // pair names; one already by content keeps the pair that found
                // it, whose Split would sit on no row once written over.
                for spare in &mut candidate.spares {
                    if spare.how != How::Content
                        && let Some(&found) = through.get(spare.candidate.sha256.as_str())
                    {
                        spare.how = How::Content;
                        spare.pair = Some(found);
                    }
                }
                moved.insert(candidate.sha256.clone(), host.clone());
                report.joined += 1;
                let (root, at, own) = origin(candidate, from.0.as_deref());
                *tallies
                    .entry((root, at.to_owned(), own.map(str::to_owned)))
                    .or_default()
                    .entry(series.clone())
                    .or_default() += 1;
            }
            ends.insert((from.clone(), key.clone()), host.clone());
            arriving.push((
                host.clone(),
                key.clone(),
                moving,
                (shown_by, copy_of, automatic),
            ));
        }
    }
    for (host, key, moving, (shown_by, copy_of, automatic)) in arriving {
        if let Some(into) = groups.get_mut(&host) {
            if let Some(by) = shown_by {
                into.shown_by.insert(key.clone(), by);
            }
            if let Some(of) = copy_of {
                into.copy_of.insert(key.clone(), of);
            }
            if let Some(digest) = automatic {
                into.automatic.insert(key.clone(), digest);
            }
            into.editions.insert(key, moving);
        }
    }
    for (host, hub_hint, _) in joined {
        if let Some(into) = groups.get_mut(&host) {
            into.hub_hint = hub_hint;
        }
    }
    groups.retain(|_, group| !group.editions.is_empty());
    let followed = follow(&mut groups, &tallies, &touched, (&held, &stands), report);

    let end = |(group, key): &(GroupKey, String)| {
        ends.get(&(group.clone(), key.clone()))
            .or_else(|| followed.get(group))
            .cloned()
            .unwrap_or_else(|| group.clone())
    };
    // A host takes part in a join, so it never follows: each guest ends
    // in its host.
    let guests = ends
        .iter()
        .map(|((_, key), host)| (host.clone(), key.clone()))
        .collect();
    let mut aligned = Vec::new();
    for edge in edges.into_iter().chain(together) {
        let [one, two] = edge.at.each_ref().map(end);
        if one == two {
            let [(_, one_key), (_, two_key)] = edge.at;
            aligned.push(Edge {
                pair: edge.pair,
                v: edge.v,
                accepted: edge.accepted,
                at: [(one, one_key), (two, two_key)],
            });
        }
    }
    Ok((
        groups,
        Joins {
            moved,
            aligned,
            guests,
        },
    ))
}

/// Edges in the order linking takes them ([`apply`]'s doc).
fn in_order(
    edges: &mut [Edge],
    groups: &BTreeMap<GroupKey, Group>,
    standings: &Standings<'_>,
    spared: &HashMap<i64, BTreeSet<String>>,
) {
    edges.sort_by_cached_key(|edge| {
        let [one, two] = edge
            .at
            .each_ref()
            .map(|(group, _)| &standings.ages[&group.0]);
        (
            !edge.accepted,
            std::cmp::Reverse(OrdF64(edge.v)),
            edge.at[0].0.0 != edge.at[1].0.0,
            one.min(two).clone(),
            one.max(two).clone(),
            edge.at.each_ref().map(|side| file(groups, side).to_owned()),
            // Two pairs between one set and another at one score tie on all
            // of the above: the one of their shown copies first, then by the
            // spares named.
            spared.get(&edge.pair).cloned(),
        )
    });
}

/// Link `edges`, in order ([`in_order`]), and answer what linking read, what
/// it linked, and each pair of them or of `together` it refused. `stay` is
/// [`Applicable::held`], [`Applicable::by_hand`] and [`Applicable::apart`].
fn link<'g>(
    groups: &'g BTreeMap<GroupKey, Group>,
    (edges, together): (&'g [Edge], &[Edge]),
    stay: Stay<'g>,
    standings: &'g Standings<'_>,
) -> (Ground<'g>, Linking, Vec<RefusedJoin>) {
    // Each group an edge links, a component of its own to begin with.
    let mut linking = Linking::default();
    let mut kinds = BTreeMap::new();
    let mut seen = BTreeSet::new();
    for (group, _) in edges.iter().flat_map(|edge| &edge.at) {
        if !seen.insert(group) {
            continue;
        }
        let mut keys = BTreeMap::new();
        for (key, candidates) in &groups[group].editions {
            let side = (group.clone(), key.clone());
            linking.of.insert(side.clone(), linking.components.len());
            kinds.insert(
                side,
                kind_rank(super::resolved_metadata(candidates).kind.as_deref()),
            );
            keys.insert(key.clone(), group.clone());
        }
        linking.components.push(Component {
            host: group.clone(),
            groups: vec![group.clone()],
            keys,
            applied: Vec::new(),
        });
    }
    let (held, by_hand, apart) = stay;
    let ground = Ground {
        groups,
        edges,
        held,
        by_hand,
        apart,
        kinds,
        standing: &standings.of,
    };
    let mut refused = Vec::new();
    for (at, edge) in edges.iter().enumerate() {
        if let Err((why, blocked_by)) = linking.link(&ground, at) {
            refused.push(RefusedJoin {
                pair: edge.pair,
                why,
                blocked_by,
            });
        }
    }
    for edge in together {
        if let Some((why, blocked_by)) = linking.left_apart(&ground, edge) {
            refused.push(RefusedJoin {
                pair: edge.pair,
                why,
                blocked_by,
            });
        }
    }
    (ground, linking, refused)
}

/// What keeps files where they are: [`Applicable::held`],
/// [`Applicable::by_hand`] and [`Applicable::apart`].
type Stay<'g> = (
    &'g BTreeSet<GroupKey>,
    &'g HashSet<String>,
    &'g HashMap<String, BTreeSet<String>>,
);

#[cfg(test)]
thread_local! {
    /// How many times [`Asked::read`] has run on the calling thread.
    pub(crate) static ASKED_READS: std::cell::Cell<usize> =
        const { std::cell::Cell::new(0) };
}

/// What the join step reads of one grouping, read once to answer for many
/// pairs what derive would refuse of each, taken as accepted alone.
pub(super) struct Asked<'g> {
    seated: Seated<'g>,
    found: Applicable,
    standings: Standings<'g>,
}

impl<'g> Asked<'g> {
    /// `lost` is what [`apply`] is given, or an answer could differ from the
    /// derive's.
    ///
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn read(
        conn: &Connection,
        groups: &'g BTreeMap<GroupKey, Group>,
        pairs: &[Pair],
        lost: super::runs::Lost<'g>,
    ) -> Result<Self, String> {
        #[cfg(test)]
        ASKED_READS.with(|reads| reads.set(reads.get() + 1));
        let seated = Seated::read(conn, groups)?;
        let found = seated.applicable(conn, pairs)?;
        Ok(Self {
            seated,
            found,
            standings: Standings::by(Some(lost)),
        })
    }

    /// Why the join step would refuse `pair`, given as accepted. It links only
    /// the edges that lead to the pair's volumes: a link reads and changes
    /// nothing but the volumes its edges tie together, so no other edge can
    /// change the answer, and only those volumes' works are looked up.
    ///
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn refused(
        &mut self,
        conn: &Connection,
        pair: &Pair,
    ) -> Result<Option<RefusedJoin>, String> {
        let (edge, spares) = match self.seated.judge(pair) {
            None => return Ok(None),
            Some(Err(why)) => return Ok(Some(why)),
            Some(Ok(applies)) => applies,
        };
        let found = &mut self.found;
        if !spares.is_empty() {
            found.spared.insert(pair.id, spares);
        }
        let mut leading: BTreeSet<&GroupKey> = edge.at.iter().map(|(group, _)| group).collect();
        loop {
            let before = leading.len();
            for one in &found.edges {
                let [a, b] = one.at.each_ref().map(|(group, _)| group);
                if leading.contains(a) || leading.contains(b) {
                    leading.extend([a, b]);
                }
            }
            if leading.len() == before {
                break;
            }
        }
        let mut edges: Vec<Edge> = found
            .edges
            .iter()
            .filter(|one| one.pair != pair.id && leading.contains(&one.at[0].0))
            .cloned()
            .collect();
        let mut together = Vec::new();
        if edge.at[0].0 == edge.at[1].0 {
            together.push(edge);
        } else {
            edges.push(edge);
        }
        let groups = self.seated.groups;
        self.standings.read(conn, groups, &edges, &together)?;
        in_order(&mut edges, groups, &self.standings, &found.spared);
        let stay = (&found.held, &found.by_hand, &found.apart);
        let (_, _, refused) = link(groups, (&edges, &together), stay, &self.standings);
        Ok(refused.into_iter().find(|one| one.pair == pair.id))
    }
}

/// What `reached` reaches within `within`, through `linked` (indices into
/// `edges`) and through names, which tie the editions of one group, taken
/// until nothing more is reached, so the order of the edges does not matter.
fn reach(
    edges: &[Edge],
    linked: &[usize],
    within: &BTreeSet<(GroupKey, String)>,
    mut reached: BTreeSet<(GroupKey, String)>,
) -> BTreeSet<(GroupKey, String)> {
    loop {
        let before = reached.len();
        for &one in linked {
            let [a, b] = &edges[one].at;
            for (from, to) in [(a, b), (b, a)] {
                if reached.contains(from) && within.contains(to) {
                    reached.insert(to.clone());
                }
            }
        }
        for side in within {
            if reached.iter().any(|(group, _)| *group == side.0) {
                reached.insert(side.clone());
            }
        }
        if reached.len() == before {
            return reached;
        }
    }
}

/// Each edition holding a file a join brought to its work, by work and key.
///
/// # Errors
///
/// If the store refuses the read.
pub(super) fn guests(conn: &Connection) -> Result<BTreeSet<(i64, String)>, String> {
    conn.prepare("SELECT work_id, key FROM edition WHERE joined_by IS NOT NULL")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading which editions a join brought in: {e}"))
}

/// An edition, by work and key.
type At = (i64, String);

/// What [`PARTED`] answers: the edition a row is on, the file it names, an
/// edition showing that file, and whether a join brought in either edition.
type Named = (At, String, At, bool);

/// Send each place and note after the file it names, off an edition written with
/// another to the one written that shows it, where a join brought in either or
/// the file, or had the first (`guests`): what is keyed to an edition moves with
/// it (spec §4). Before [`move_left_behind`], which brings rows to those keys.
/// None is deleted: each stood on a key of its own, and one that cannot land
/// keeps its own, as does then every row bound for that key. Those that move all
/// leave before any lands, so files can change places. A spare takes none
/// (copies spec §4); a chapter's are [`super::reading`]'s.
///
/// # Errors
///
/// If the store refuses a read or a write, and as [`crate::follow::follow`].
pub(super) fn follow_files(
    conn: &Connection,
    written_editions: &BTreeSet<(i64, String)>,
    guests: &BTreeSet<(i64, String)>,
    joined: &BTreeMap<String, GroupKey>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("sending readers' rows after their files: {e}");
    let named: Vec<Named> = conn
        .prepare(PARTED)
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                let (from, to) = ((r.get(0)?, r.get(1)?), (r.get(3)?, r.get(4)?));
                Ok((from, r.get(2)?, to, r.get(5)?))
            })?
            .collect()
        })
        .map_err(failed)?;
    let mut parted: BTreeMap<At, (BTreeSet<String>, BTreeSet<At>)> = BTreeMap::new();
    for (from, file, to, marked) in named {
        if written_editions.contains(&from)
            && written_editions.contains(&to)
            && (marked || guests.contains(&from) || joined.contains_key(&file))
        {
            let (files, onto) = parted.entry(from).or_default();
            files.insert(file);
            onto.insert(to);
        }
    }
    if parted.is_empty() {
        return Ok(());
    }
    let from: Vec<&At> = parted.keys().collect();
    let from = serde_json::to_string(&from).map_err(|e| format!("naming editions: {e}"))?;
    let awaited: Vec<(At, Row, At)> = conn
        .prepare(AWAITED)
        .and_then(|mut stmt| {
            stmt.query_map([from], |r| {
                let user_id = r.get(2)?;
                let row = match r.get(3)? {
                    Some(id) => Row::Note { user_id, id },
                    None => Row::Position { user_id },
                };
                Ok(((r.get(0)?, r.get(1)?), row, (r.get(4)?, r.get(5)?)))
            })?
            .collect()
        })
        .map_err(failed)?;
    let mut stay: Vec<(At, Row)> = awaited
        .into_iter()
        .filter(|(.., other)| !written_editions.contains(other))
        .map(|(from, row, _)| (from, row))
        .collect();
    // No edition's key, since no path and no key a person types holds a NUL.
    let between = |key: &str| format!("\0{key}");
    loop {
        let tx = crate::Nested::open(conn, "derive_follow_files").map_err(failed)?;
        for ((work, key), (files, _)) in &parted {
            let files = serde_json::to_string(files).map_err(|e| format!("naming files: {e}"))?;
            for table in ["progress", "note"] {
                tx.execute(
                    &format!(
                        "UPDATE {table} SET edition = ?3 WHERE work_id = ?1 AND edition = ?2
                            AND at_sha256 IN (SELECT value FROM json_each(?4))"
                    ),
                    rusqlite::params![work, key, between(key), files],
                )
                .map_err(failed)?;
            }
        }
        let mut waiting = 0;
        for ((work, key), row) in &stay {
            let (table, user, id) = match row {
                Row::Position { user_id } => ("progress", user_id, None),
                Row::Note { user_id, id } => ("note", user_id, Some(id)),
            };
            let one = id.map_or("?5 IS NULL", |_| "id = ?5");
            waiting += tx
                .execute(
                    &format!(
                        "UPDATE {table} SET edition = ?2
                      WHERE work_id = ?1 AND edition = ?3 AND user_id = ?4 AND {one}"
                    ),
                    rusqlite::params![work, key, between(key), user, id],
                )
                .map_err(failed)?;
        }
        let (mut positions, mut notes, stood) = (0, 0, stay.len());
        for (from, (_, onto)) in &parted {
            let (work, key) = from;
            let onto: Vec<Onto> = (onto.iter().cloned())
                .map(|(work_id, key)| Onto { work_id, key })
                .collect();
            let off = (*work, &*between(key));
            let followed = crate::follow::follow(&tx, off, &onto, crate::follow::How::Move)?;
            positions += followed.positions;
            notes += followed.notes;
            stay.extend(
                followed
                    .waiting
                    .into_iter()
                    .map(|left| (from.clone(), left.row)),
            );
        }
        // Uncommitted, and again with the rows that wait on their keys, where
        // each can hold up another.
        if stay.len() > stood {
            continue;
        }
        report.moved_positions += positions;
        report.moved_notes += notes;
        report.waiting_rows += waiting;
        // Uncommitted, so rows that wait cost a later derive no write.
        if positions + notes > 0 {
            tx.commit().map_err(failed)?;
        }
        return Ok(());
    }
}

/// Each edition a reader's row stands on and file the row names that its work
/// holds neither shown nor as a spare, with each edition showing the file, and
/// whether a join brought in either edition.
const PARTED: &str = "
    SELECT DISTINCT r.work_id, r.edition, r.at_sha256, t.work_id, t.key,
           e.joined_by IS NOT NULL OR t.joined_by IS NOT NULL
      FROM (SELECT work_id, edition, at_sha256 FROM progress
            UNION SELECT work_id, edition, at_sha256 FROM note) r
      JOIN edition e ON e.work_id = r.work_id AND e.key = r.edition
      JOIN member m ON m.sha256 = r.at_sha256 AND m.copy_chapter IS NOT 1
      JOIN edition t ON t.id = m.edition_id
     WHERE NOT EXISTS (SELECT 1 FROM member h JOIN edition o ON o.id = h.edition_id
                        WHERE o.work_id = r.work_id AND h.sha256 = r.at_sha256)
       AND NOT EXISTS (SELECT 1 FROM spare h JOIN edition o ON o.id = h.edition_id
                        WHERE o.work_id = r.work_id AND h.sha256 = r.at_sha256)";

/// Each row on one of `?1`'s editions whose reader has another place, or a note
/// of its id, that a fold can bring to the edition it is bound for, where one of
/// the two would be given up: on an edition with a file of that one's, or naming
/// the same file. With the edition the other stands on. Asked once for them all,
/// as it reads the whole store.
const AWAITED: &str = "
    WITH reading(user_id, id, work_id, edition, at_sha256) AS (
        SELECT user_id, NULL, work_id, edition, at_sha256 FROM progress
        UNION ALL SELECT user_id, id, work_id, edition, at_sha256 FROM note),
    file(edition_id, sha256, path) AS (
        SELECT edition_id, sha256, path FROM member
        UNION ALL SELECT edition_id, sha256, path FROM spare),
    bound AS MATERIALIZED (
        SELECT r.* FROM reading r JOIN json_each(?1) p
            ON r.work_id = p.value ->> 0 AND r.edition = p.value ->> 1),
    kin AS MATERIALIZED (
        SELECT DISTINCT m.sha256, o.work_id, o.key
          FROM member m JOIN file f ON f.edition_id = m.edition_id
          JOIN member h ON h.sha256 = f.sha256 OR h.path = f.path
          JOIN edition o ON o.id = h.edition_id
         WHERE m.sha256 IN (SELECT at_sha256 FROM bound))
    SELECT b.work_id, b.edition, b.user_id, b.id, q.work_id, q.edition
      FROM bound b JOIN kin k ON k.sha256 = b.at_sha256
      JOIN reading q ON q.user_id = b.user_id AND q.id IS b.id
                    AND q.work_id = k.work_id AND q.edition = k.key
    UNION
    SELECT b.work_id, b.edition, b.user_id, b.id, q.work_id, q.edition
      FROM bound b JOIN reading q ON q.user_id = b.user_id AND q.id IS b.id
                                 AND q.at_sha256 = b.at_sha256";

/// Move each edition a join brought in, or holding a file this derive joined,
/// off a work this derive did not give its key, onto the work it placed one of
/// its files on under that key, with its readers' state (spec §4,
/// [`crate::fold::move_edition`]). By path, as new bytes leave the old digest
/// on the stale member; by key, as the move does not ask whether the target
/// holds one. A refusal is counted, and answered by edition with its place in
/// `unfoldable`. A work whose hub moved, or is a guest's now, takes the hub
/// its `content_key` was hashed over (`hubs`), and its hand document follows.
///
/// # Errors
///
/// If the store refuses a read or a write.
pub(super) fn move_left_behind(
    conn: &Connection,
    written: &BTreeSet<i64>,
    written_editions: &BTreeSet<(i64, String)>,
    hubs: &BTreeMap<i64, String>,
    joined: &BTreeMap<String, GroupKey>,
    documents: Documents,
    report: &mut DeriveReport,
) -> Result<BTreeMap<(i64, String), usize>, String> {
    let mut refused = BTreeMap::new();
    let failed = |e: rusqlite::Error| format!("reading which editions a join left behind: {e}");
    let rows: Vec<(i64, String, bool, Option<i64>, String, String)> = conn
        .prepare(
            "SELECT e.work_id, e.key, e.joined_by IS NOT NULL, m.root_id, m.path, m.sha256
               FROM edition e JOIN member m ON m.edition_id = e.id
              ORDER BY e.work_id, e.key, m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                ))
            })?
            .collect()
        })
        .map_err(failed)?;
    let given = |work: i64, key: &str| written_editions.contains(&(work, key.to_owned()));
    let placed: HashMap<(i64, &str, &str), i64> = rows
        .iter()
        .filter(|(work, key, ..)| given(*work, key))
        .filter_map(|(work, key, _, root, path, _)| {
            Some((((*root)?, path.as_str(), key.as_str()), *work))
        })
        .collect();
    // Each edition left behind: whether a join brought it or its file in, and
    // the work its first member placed under its key is on.
    // The same of each work no group was written onto, by work.
    let mut left: BTreeMap<(i64, &str), (bool, Option<i64>)> = BTreeMap::new();
    let mut strays: BTreeMap<i64, BTreeMap<&str, (bool, Option<i64>)>> = BTreeMap::new();
    for (work, key, marked, root, path, sha256) in &rows {
        if given(*work, key) {
            continue;
        }
        let (joins, into) = if written.contains(work) {
            left.entry((*work, key.as_str())).or_default()
        } else {
            strays
                .entry(*work)
                .or_default()
                .entry(key.as_str())
                .or_default()
        };
        *joins |= *marked || joined.contains_key(sha256);
        if into.is_none() {
            *into = root.and_then(|root| placed.get(&(root, path.as_str(), key.as_str())).copied());
        }
    }
    for ((from, key), (joins, into)) in left {
        let (true, Some(into)) = (joins, into) else {
            continue;
        };
        let hub = hubs.get(&from);
        let tx = crate::Nested::open(conn, "derive_move_left_behind")
            .map_err(|e| format!("starting to move edition `{key}` off work {from}: {e}"))?;
        // Before the move, while the edition the hub names, which addresses
        // the hand document, still stands.
        let held_at = match documents {
            Documents::Reconcile => crate::hand::path_for(&tx, from)?,
            Documents::Skip => None,
        };
        match crate::fold::move_edition(&tx, from, into, key)? {
            crate::fold::Outcome::Folded(moved) => {
                if let Some(hub) = hub {
                    tx.execute(
                        "UPDATE work SET hub = ?2 WHERE id = ?1 AND hub = ?3",
                        rusqlite::params![from, hub, key],
                    )
                    .map_err(|e| format!("giving work {from} a hub it holds: {e}"))?;
                }
                tx.commit().map_err(|e| {
                    format!("committing the move of edition `{key}` off work {from}: {e}")
                })?;
                // A new hub can sit under another root, which moves the
                // document's address; after the commit, as `write_work`
                // renames after a rekey, so a rollback never strands it.
                if let Some(old) = held_at {
                    crate::hand::rename_from(conn, from, &old)?;
                }
                report.moved_editions += 1;
                report.kept_editions = report.kept_editions.saturating_sub(1);
                report.count_moved(&moved);
            }
            crate::fold::Outcome::Refused(why)
            | crate::fold::Outcome::EntryProgressConflict(why) => {
                report.unmoved_editions += 1;
                refused.insert((from, key.to_owned()), report.unfoldable.len());
                report.unfoldable.push(why);
            }
        }
    }
    let held: Vec<(i64, String, bool)> = conn
        .prepare(
            "SELECT w.id, w.hub, EXISTS (SELECT 1 FROM edition e WHERE e.work_id = w.id
                                           AND e.key = w.hub AND e.joined_by IS NULL)
               FROM work w",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .map_err(failed)?;
    for (from, hub, own) in &held {
        let Some(given) = hubs.get(from).filter(|given| !own && *given != hub) else {
            continue;
        };
        let held_at = match documents {
            Documents::Reconcile => crate::hand::path_for(conn, *from)?,
            Documents::Skip => None,
        };
        conn.execute(
            "UPDATE work SET hub = ?2 WHERE id = ?1",
            rusqlite::params![from, given],
        )
        .map_err(|e| format!("giving work {from} a hub of its own: {e}"))?;
        if let Some(old) = held_at {
            crate::hand::rename_from(conn, *from, &old)?;
        }
    }
    // [`super::superseded`] folds a work no group was written onto into the
    // one work holding all its files, so of one whose files went to several,
    // each edition bound elsewhere than its hub's moves first.
    let hubs: HashMap<i64, String> = held.into_iter().map(|(id, hub, _)| (id, hub)).collect();
    for (from, editions) in strays {
        let Some(hub) = hubs.get(&from) else {
            continue;
        };
        let bound = editions.get(hub.as_str()).and_then(|(_, into)| *into);
        for (key, (joins, into)) in editions {
            let (true, Some(into)) = (joins, into) else {
                continue;
            };
            if key == hub || bound == Some(into) {
                continue;
            }
            match crate::fold::move_edition(conn, from, into, key)? {
                crate::fold::Outcome::Folded(moved) => {
                    report.moved_editions += 1;
                    report.count_moved(&moved);
                }
                crate::fold::Outcome::Refused(why)
                | crate::fold::Outcome::EntryProgressConflict(why) => {
                    report.unmoved_editions += 1;
                    refused.insert((from, key.to_owned()), report.unfoldable.len());
                    report.unfoldable.push(why);
                }
            }
        }
    }
    Ok(refused)
}

/// How many of the files that joined from each [`origin`] went to each
/// series. The origin names the series a file's name gave it, so a directory
/// holding two series leads only the one whose files joined.
pub(super) type Tallies = BTreeMap<(i64, String, Option<String>), BTreeMap<Option<String>, usize>>;

/// Where a file comes from, as [`Tallies`] keys it: its root, its parent
/// directory under that root, and `series`, the one its name gave it.
pub(super) fn origin<'a>(
    candidate: &'a Candidate,
    series: Option<&'a str>,
) -> (i64, &'a str, Option<&'a str>) {
    (
        candidate.root_id,
        super::parent_of(&candidate.rel_path),
        series,
    )
}

type Leads<'a> = BTreeMap<(i64, &'a str, Option<&'a str>), &'a Option<String>>;

/// An origin leads only where one series has more placements than any other.
pub(super) fn leads(tallies: &Tallies) -> Leads<'_> {
    tallies
        .iter()
        .filter_map(|((root, at, own), counts)| {
            let (series, most) = counts.iter().max_by_key(|(_, n)| **n)?;
            counts
                .iter()
                .all(|(other, n)| other == series || n < most)
                .then_some(((*root, at.as_str(), own.as_deref()), series))
        })
        .collect()
}

/// Move each group no join touched into the series its files' origins lead
/// to (spec §4, "Directories follow"), keeping its volume. An origin leads
/// to the series more of its joined files went to than any other, so a tie
/// moves nothing. A group moves when every file of it, read under the
/// group's own series, leads to one series that lacks its volume (one it
/// holds means a match was expected and not found), and nothing holds it but
/// hand values on a work standing there (`stands`). Groups go in key order.
/// Answers each group that followed, by its key before and after.
fn follow(
    groups: &mut BTreeMap<GroupKey, Group>,
    tallies: &Tallies,
    touched: &BTreeSet<GroupKey>,
    (held, stands): (&BTreeSet<GroupKey>, &BTreeMap<GroupKey, String>),
    report: &mut DeriveReport,
) -> BTreeMap<GroupKey, GroupKey> {
    let leads = leads(tallies);
    let mut followed = BTreeMap::new();
    let keys: Vec<GroupKey> = groups.keys().cloned().collect();
    for key in keys {
        if touched.contains(&key) {
            continue;
        }
        let group = &groups[&key];
        let Some(volume) = group.volume else {
            continue;
        };
        let mut leading = group.editions.values().flatten().map(|candidate| {
            leads
                .get(&origin(candidate, group.series.as_deref()))
                .copied()
        });
        let Some(Some(series)) = leading.next() else {
            continue;
        };
        if !leading.all(|lead| lead == Some(series))
            || (held.contains(&key) && stands.get(&key) != series.as_ref())
        {
            continue;
        }
        // The range's end too: a range follows as a range, to an address of
        // its own beside the volume it starts at.
        let to: GroupKey = (
            series.clone(),
            Some(volume.to_bits()),
            group.through.map(f64::to_bits),
            None,
        );
        if groups.contains_key(&to) {
            continue;
        }
        if let Some(mut group) = groups.remove(&key) {
            group.series.clone_from(series);
            groups.insert(to.clone(), group);
            followed.insert(key, to);
            report.followed += 1;
        }
    }
    followed
}

/// Align each two editions a content link puts on one work: the two each
/// pair in `aligned` names, and each edition in `guests` with its work's hub
/// (spec §4, "Alignments"); drop the solver's alignment of any other two
/// where one's shown copy changed (`changed`), except those touching `owned`
/// ([`super::placement::write_chapter_alignments`]). In whole pages
/// ([`solved`]), starting at the hub (`Anchor::Hub`), else higher-ranked kind,
/// else smaller key. A person's alignment keeps the solver's out, and is never
/// dropped ([`crate::import::put_solver_alignment`]).
///
/// # Errors
///
/// If the store refuses a read or a write, or `joins` names a group by a
/// key `work_ids` lacks: both key a group as the map [`apply`] returned does,
/// never as it was before, so a miss is a defect and not a group to skip.
pub(super) fn write_alignments(
    conn: &Connection,
    joins: &Joins,
    changed: &BTreeSet<(i64, String)>,
    owned: &BTreeSet<(i64, String)>,
    work_ids: &BTreeMap<GroupKey, i64>,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let work_of = |group: &GroupKey| {
        work_ids
            .get(group)
            .copied()
            .ok_or_else(|| format!("no work was written for group {group:?}"))
    };
    let mut wanted: BTreeMap<i64, BTreeSet<[String; 2]>> = BTreeMap::new();
    for edge in &joins.aligned {
        let [(group, one), (_, two)] = &edge.at;
        wanted
            .entry(work_of(group)?)
            .or_default()
            .insert(ordered(one, two));
    }
    for (group, key) in &joins.guests {
        let work_id = work_of(group)?;
        let hub: String = conn
            .query_row("SELECT hub FROM work WHERE id = ?1", [work_id], |r| {
                r.get(0)
            })
            .map_err(|e| format!("reading the hub of work {work_id}: {e}"))?;
        if hub != *key {
            wanted
                .entry(work_id)
                .or_default()
                .insert(ordered(&hub, key));
        }
    }
    // Every solver's alignment touching an edition whose shown copy changed
    // numbers the old copy's pages, whatever put it there: solved again only
    // where the joins want its two editions, as a derive from scratch solves
    // them, so a pick and its undo leave the library the same inputs give,
    // and dropped, counted, elsewhere.
    let mut touching = conn
        .prepare_cached(
            "SELECT from_key, to_key FROM alignment
              WHERE work_id = ?1 AND by = 'solver' AND ?2 IN (from_key, to_key)",
        )
        .map_err(|e| format!("reading the solver's alignments of a changed copy: {e}"))?;
    let mut stale: BTreeSet<(i64, [String; 2])> = BTreeSet::new();
    for (work_id, key) in changed {
        let held: Vec<(String, String)> = touching
            .query_map(rusqlite::params![work_id, key], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .and_then(Iterator::collect)
            .map_err(|e| {
                format!("reading the alignments of edition `{key}` of work {work_id}: {e}")
            })?;
        for (from, to) in held {
            // Chapter editions aligned on this derive belong to
            // `write_chapter_alignments`, which updates or drops them once.
            if owned.contains(&(*work_id, from.clone())) || owned.contains(&(*work_id, to.clone()))
            {
                continue;
            }
            let two = ordered(&from, &to);
            if !wanted.get(work_id).is_some_and(|keys| keys.contains(&two)) {
                stale.insert((*work_id, two));
            }
        }
    }
    for (work_id, [one, two]) in stale {
        if drop_solver_alignment(conn, work_id, &one, &two)? {
            report.dropped_alignments += 1;
        }
    }
    if wanted.is_empty() {
        return Ok(());
    }
    // Solved from the stored pair, not split, of whatever score, naming the
    // two files the editions show: one copy's runs number pages another copy
    // does not hold, so where no such pair is stored, or its page count on
    // either side is not its edition's, the solver's alignment goes, counted.
    let pairs: HashMap<[String; 2], Pair> = matches::pairs(conn)?
        .into_iter()
        .filter(|pair| pair.state != State::Split)
        .map(|pair| (ordered(&pair.new.sha_a, &pair.new.sha_b), pair))
        .collect();
    for (work_id, keys) in wanted {
        for [one, two] in keys {
            let shown = (
                shown_file(conn, work_id, &one)?,
                shown_file(conn, work_id, &two)?,
            );
            let found = match &shown {
                (Some(first), Some(second)) => pairs.get(&ordered(first, second)).map(|pair| {
                    if pair.new.sha_a == *first {
                        (pair, &one, &two)
                    } else {
                        (pair, &two, &one)
                    }
                }),
                _ => None,
            };
            let solved = match found {
                Some((pair, a_key, b_key)) => {
                    if (
                        edition_pages(conn, work_id, a_key)?,
                        edition_pages(conn, work_id, b_key)?,
                    ) == (i64::from(pair.new.a_pages), i64::from(pair.new.b_pages))
                    {
                        let from_is_a = starts_at_a(conn, work_id, a_key, b_key)?;
                        let (from, to) = if from_is_a {
                            (a_key, b_key)
                        } else {
                            (b_key, a_key)
                        };
                        let (from_layout, reading) = layout(conn, work_id, from)?;
                        let (to_layout, _) = layout(conn, work_id, to)?;
                        crate::import::put_solver_alignment(
                            conn,
                            work_id,
                            &alignment_of(
                                pair,
                                from_is_a,
                                (from, &from_layout),
                                (to, &to_layout),
                                reading,
                            ),
                        )?;
                        true
                    } else {
                        report.unwritten_alignments += 1;
                        false
                    }
                }
                None => false,
            };
            if !solved
                && !owned.contains(&(work_id, one.clone()))
                && !owned.contains(&(work_id, two.clone()))
                && drop_solver_alignment(conn, work_id, &one, &two)?
            {
                report.dropped_alignments += 1;
            }
        }
    }
    Ok(())
}

/// Two keys or digests, the smaller first.
fn ordered(one: &str, two: &str) -> [String; 2] {
    if one <= two {
        [one.to_owned(), two.to_owned()]
    } else {
        [two.to_owned(), one.to_owned()]
    }
}

/// The one file edition `key` of `work_id` shows, `None` where it shows
/// several or none: a pair names one file.
fn shown_file(conn: &Connection, work_id: i64, key: &str) -> Result<Option<String>, String> {
    let files: Vec<String> = conn
        .prepare_cached(
            "SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2",
        )
        .and_then(|mut stmt| {
            stmt.query_map(rusqlite::params![work_id, key], |r| r.get(0))?
                .collect()
        })
        .map_err(|e| format!("reading the files edition `{key}` of work {work_id} shows: {e}"))?;
    Ok(match <[String; 1]>::try_from(files) {
        Ok([file]) => Some(file),
        Err(_) => None,
    })
}

/// Delete the solver's alignment between editions `one` and `two` of
/// `work_id`, either way round, unless a person answers for it as
/// [`crate::import::put_solver_alignment`] reads one: true when one went.
pub(super) fn drop_solver_alignment(
    conn: &Connection,
    work_id: i64,
    one: &str,
    two: &str,
) -> Result<bool, String> {
    let failed = |e: rusqlite::Error| {
        format!("dropping the solver's alignment `{one}`-`{two}` of work {work_id}: {e}")
    };
    let naming =
        "work_id = ?1 AND ((from_key = ?2 AND to_key = ?3) OR (from_key = ?3 AND to_key = ?2))";
    let standing: bool = conn
        .query_row(
            &format!("SELECT EXISTS (SELECT 1 FROM alignment WHERE {naming} AND by = 'solver')"),
            rusqlite::params![work_id, one, two],
            |r| r.get(0),
        )
        .map_err(failed)?;
    if !standing {
        return Ok(false);
    }
    let answered: bool = conn
        .query_row(
            &format!(
                "SELECT EXISTS (SELECT 1 FROM alignment a WHERE {naming}
                    AND (a.by = 'hand' OR EXISTS (SELECT 1 FROM run
                                                  WHERE run.alignment_id = a.id
                                                    AND run.by = 'hand')))"
            ),
            rusqlite::params![work_id, one, two],
            |r| r.get(0),
        )
        .map_err(failed)?;
    if answered {
        return Ok(false);
    }
    conn.execute(
        &format!("DELETE FROM alignment WHERE {naming} AND by = 'solver'"),
        rusqlite::params![work_id, one, two],
    )
    .map_err(failed)
    .map(|dropped| dropped > 0)
}

/// The pages edition `key` of `work_id` holds, over all its members.
fn edition_pages(conn: &Connection, work_id: i64, key: &str) -> Result<i64, String> {
    conn.prepare_cached(
        "SELECT coalesce(sum(m.pages), 0) FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE e.work_id = ?1 AND e.key = ?2",
    )
    .and_then(|mut stmt| stmt.query_row(rusqlite::params![work_id, key], |r| r.get(0)))
    .map_err(|e| format!("counting the pages of edition `{key}` of work {work_id}: {e}"))
}

/// Whether the alignment between editions `a` and `b` of `work_id` starts at
/// `a`: see [`write_alignments`].
pub(super) fn starts_at_a(
    conn: &Connection,
    work_id: i64,
    a: &str,
    b: &str,
) -> Result<bool, String> {
    let failed =
        |e: rusqlite::Error| format!("reading where an alignment of work {work_id} starts: {e}");
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .map_err(failed)?;
    if hub == a || hub == b {
        return Ok(hub == a);
    }
    let mut kind = conn
        .prepare_cached("SELECT kind FROM edition WHERE work_id = ?1 AND key = ?2")
        .map_err(failed)?;
    let mut rank = |key: &str| -> Result<u8, String> {
        let stored: Option<Option<String>> = kind
            .query_row(rusqlite::params![work_id, key], |r| r.get(0))
            .optional()
            .map_err(failed)?;
        Ok(kind_rank(stored.flatten().as_deref()))
    };
    Ok((rank(a)?, a) <= (rank(b)?, b))
}

/// Edition `key` of `work_id` as the store holds it, and its work's direction.
pub(super) fn layout(
    conn: &Connection,
    work_id: i64,
    key: &str,
) -> Result<(Edition, Direction), String> {
    crate::project::layout(conn, work_id, key)?
        .ok_or_else(|| format!("work {work_id} holds no edition `{key}`"))
}

/// `runs` less each page pair of which one is a spread and the other is not,
/// `from` and `to` each side's spreads: it covers two slots against one, and a
/// run reads only where its sides cover as many.
pub(super) fn cut_at_spreads(
    runs: &[(PageRange, PageRange)],
    from: &BTreeSet<u32>,
    to: &BTreeSet<u32>,
) -> Vec<(PageRange, PageRange)> {
    let mut cut = Vec::with_capacity(runs.len());
    for &(a, b) in runs {
        // Both sides' spreads, as places in the run.
        let within = |spreads: &BTreeSet<u32>, side: PageRange| -> BTreeSet<u32> {
            spreads
                .range(side.start..=side.end)
                .map(|page| page - side.start)
                .collect()
        };
        let mut piece = |first: u32, end: u32| {
            if first < end {
                let of = |side: PageRange| PageRange::new(side.start + first, side.start + end - 1);
                cut.push((of(a), of(b)));
            }
        };
        let mut next = 0;
        for at in &within(from, a) ^ &within(to, b) {
            piece(next, at);
            next = at + 1;
        }
        piece(next, a.len());
    }
    cut
}

/// The solver's alignment of `pair` from edition `from` to `to`, each a key and
/// its layout: the pass's whole-page runs, turned round when the from side is
/// the pair's b, as [`solved`] stores them.
fn alignment_of(
    pair: &Pair,
    from_is_a: bool,
    from: (&str, &Edition),
    to: (&str, &Edition),
    reading: Direction,
) -> Alignment {
    let new = &pair.new;
    let runs = if from_is_a {
        new.runs.clone()
    } else {
        new.runs.iter().map(|&(a, b)| (b, a)).collect()
    };
    let solver = new.floor.map(|floor| SolverInfo {
        hash: SOLVER_HASH.to_owned(),
        floor,
    });
    solved(&runs, from, to, reading, solver)
}

/// The solver's alignment of the whole-page `runs` from edition `from` to
/// `to`, each a key and its layout: the runs cut at the spreads, and an
/// unpaired run for each stretch of the from side no run covers, so every page
/// reads on one run and the figures, in slots, are those of the runs stored.
///
/// A page written without a half names its first slot, so a paired run that ends
/// on a spread names the half read last, or it would leave it out. An unpaired
/// run names pages alone: a slot no run names is unpaired too, and the cut
/// ([`super::spreads::recut`]) keeps only whole-page spans.
pub(super) fn solved(
    runs: &[(PageRange, PageRange)],
    (from_key, from): (&str, &Edition),
    (to_key, to): (&str, &Edition),
    reading: Direction,
    solver: Option<SolverInfo>,
) -> Alignment {
    let pages = from.total_pages();
    let [from, to] =
        [from, to].map(|edition| edition.spreads.iter().copied().collect::<BTreeSet<u32>>());
    let mut runs = cut_at_spreads(runs, &from, &to);
    runs.sort_by_key(|(from, _)| from.start);
    let mut filled = Vec::with_capacity(2 * runs.len() + 1);
    let mut next = 0;
    for (from, to) in runs {
        if from.start > next {
            filled.push(Run::gap(PageRange::new(next, from.start - 1)));
        }
        next = from.end + 1;
        filled.push(Run::paired(from, to));
    }
    if next < pages {
        filled.push(Run::gap(PageRange::new(next, pages - 1)));
    }
    let slots_before =
        |page: u32, spreads: &BTreeSet<u32>| page + spreads.range(..page).map(|_| 1).sum::<u32>();
    let in_slots = |range: PageRange, spreads: &BTreeSet<u32>| {
        PageRange::new(
            slots_before(range.start, spreads),
            slots_before(range.end + 1, spreads) - 1,
        )
    };
    let counted: Vec<Run> = filled
        .iter()
        .map(|run| Run {
            a: in_slots(run.a, &from),
            b: run.b.map(|b| in_slots(b, &to)),
        })
        .collect();
    let slots = slots_before(pages, &from);
    let last = match reading {
        Direction::RightToLeft => Half::Left,
        Direction::LeftToRight => Half::Right,
    };
    let span = |range: PageRange, half: Option<Half>| SlotSpan {
        start: Slot {
            page: range.start,
            half: None,
        },
        end: Slot {
            page: range.end,
            half,
        },
    };
    Alignment {
        from: from_key.to_owned(),
        to: to_key.to_owned(),
        by: Source::Solver,
        solver,
        quality: Some(Quality {
            verdict: verdict(&counted, usize::try_from(slots).unwrap_or(usize::MAX)),
            slots,
            paired: paired_slots(&counted),
            avg_run: rounded_avg_run(average_run_length(&counted)),
        }),
        runs: filled
            .iter()
            .map(|run| {
                // The cut leaves both sides of a run ending on a spread or
                // neither.
                let half = run.b.and(from.contains(&run.a.end).then_some(last));
                RunEntry {
                    a: span(run.a, half),
                    b: run.b.map(|b| span(b, half)),
                    margin: None,
                    by: None,
                    note: None,
                }
            })
            .collect(),
    }
}

/// An edition kind's rank, best first: official, fan, raw, then any other or
/// none.
pub(super) fn kind_rank(kind: Option<&str>) -> u8 {
    kind.and_then(|kind| parse_edition_kind(kind).ok())
        .map_or(3, |kind| match kind {
            EditionKind::Official => 0,
            EditionKind::Fan => 1,
            EditionKind::Raw => 2,
        })
}

/// A V, ordered by `f64::total_cmp`: a stored V is never NaN.
#[derive(Clone, Copy, PartialEq)]
struct OrdF64(f64);

impl Eq for OrdF64 {}

impl PartialOrd for OrdF64 {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for OrdF64 {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.0.total_cmp(&other.0)
    }
}

/// The digest of the first file the edition at `(group, key)` shows, which
/// orders edges by their sides: not always a file the edge's pair names, as
/// a pair may name a spare ([`Applicable::spared`]).
fn file<'g>(groups: &'g BTreeMap<GroupKey, Group>, (group, key): &(GroupKey, String)) -> &'g str {
    groups
        .get(group)
        .and_then(|group| group.editions.get(key))
        .and_then(|candidates| candidates.first())
        .map_or("", |candidate| candidate.sha256.as_str())
}

/// Each series' [`Age`] and each group's [`Standing`] over one grouping, each
/// looked up the first time an edge names it and kept. A work's age is the row
/// [`super::held_work`] would write the group onto, which depends on every
/// group ([`super::Placed`]), so one of these answers for one grouping only.
#[derive(Default)]
pub(super) struct Standings<'r> {
    /// Which run a lost book is of, as the derive writes by it: a work's age
    /// can rest on it. The default, `None`, is for the pick of a book's copies
    /// alone, whose pairs link one volume under two series' names: their ages
    /// differ, so no work's age is asked.
    lost: Option<super::runs::Lost<'r>>,
    placed: Option<super::Placed<'r>>,
    ages: BTreeMap<Option<String>, Age>,
    of: BTreeMap<GroupKey, Standing>,
}

impl<'r> Standings<'r> {
    /// Those of a grouping whose lost books are of the runs `lost` says.
    fn by(lost: Option<super::runs::Lost<'r>>) -> Self {
        Self {
            lost,
            ..Self::default()
        }
    }

    /// Read the age of each series the edges' groups are in, never minting
    /// one, and the standing of each group `edges` links; `together` links
    /// none.
    ///
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn read(
        &mut self,
        conn: &Connection,
        groups: &BTreeMap<GroupKey, Group>,
        edges: &[Edge],
        together: &[Edge],
    ) -> Result<(), String> {
        let mut stmt = conn
            .prepare_cached("SELECT id FROM series WHERE sort_title = ?1 ORDER BY id LIMIT 1")
            .map_err(|e| format!("reading the series' ages: {e}"))?;
        for (group, _) in edges.iter().chain(together).flat_map(|edge| &edge.at) {
            let Some(group) = groups.get(group) else {
                continue;
            };
            if self.ages.contains_key(&group.series) {
                continue;
            }
            let id: Option<i64> = match &group.series {
                Some(title) => stmt
                    .query_row([title], |r| r.get(0))
                    .optional()
                    .map_err(|e| format!("reading the age of series `{title}`: {e}"))?,
                None => None,
            };
            self.ages.insert(
                group.series.clone(),
                (id.is_none(), id.unwrap_or_default(), group.series.clone()),
            );
        }
        for (key, _) in edges.iter().flat_map(|edge| &edge.at) {
            if self.of.contains_key(key) {
                continue;
            }
            let placed = match &mut self.placed {
                Some(placed) => placed,
                none => none.insert(super::Placed::of(conn, groups, self.lost)?),
            };
            let group = &groups[key];
            let age = self.ages[&group.series].clone();
            let work = match age {
                (false, series_id, _) => {
                    super::held_work(conn, Some(series_id), group, placed)?.map(|(id, _, _)| id)
                }
                (true, ..) => None,
            };
            self.of.insert(
                key.clone(),
                (age, (work.is_none(), work.unwrap_or_default())),
            );
        }
        Ok(())
    }

    /// The [`Standing`] of `group`, which [`Self::read`] has read.
    pub(super) fn of(&self, group: &GroupKey) -> Standing {
        self.of[group].clone()
    }
}

/// Where a file that takes part sits: its group, its edition's key, each
/// library with matching on that reaches its directory or a copy's, and
/// whether it is a spare of that edition.
struct Seat<'g> {
    group: &'g GroupKey,
    key: &'g str,
    libraries: BTreeSet<i64>,
    spare: bool,
}

/// What tells whether a pair applies to a grouping, read once for every pair.
struct Seated<'g> {
    groups: &'g BTreeMap<GroupKey, Group>,
    /// [`seats`].
    seats: HashMap<&'g str, Option<Seat<'g>>>,
    /// [`parts_of_spares`] of every edition.
    parts: HashSet<&'g str>,
    /// Each digest on a work an admin numbered by hand ([`shape`]).
    numbered: HashSet<String>,
}

/// What [`Seated::judge`] says of a pair: that it applies, naming these spares
/// ([`Applicable::spared`]), or why it is refused.
type Judged = Result<(Edge, BTreeSet<String>), RefusedJoin>;

impl<'g> Seated<'g> {
    /// # Errors
    ///
    /// If the store refuses a read.
    fn read(conn: &Connection, groups: &'g BTreeMap<GroupKey, Group>) -> Result<Self, String> {
        let failed = |e: rusqlite::Error| format!("reading which matches apply: {e}");
        let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
        // Of any fingerprint layout: the match pass scores only files it read
        // whole under its own, so a stored pair already says which layout.
        let whole: HashSet<String> = conn
            .prepare("SELECT sha256 FROM fingerprint WHERE outcome = 'whole'")
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .map_err(failed)?;
        // By digest, in an edition no join brought in: a host's hand volume
        // numbers the host.
        let numbered: HashSet<String> = conn
            .prepare(
                "SELECT m.sha256 FROM member m
                   JOIN edition e ON e.id = m.edition_id
                   JOIN work w ON w.id = e.work_id
                  WHERE e.joined_by IS NULL AND w.volume_hand IS NOT NULL",
            )
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .map_err(failed)?;
        Ok(Self {
            groups,
            seats: seats(groups, &matches::reach(conn)?, &whole),
            parts: groups
                .values()
                .flat_map(|group| group.editions.values())
                .flat_map(|candidates| parts_of_spares(candidates))
                .collect(),
            numbered,
        })
    }

    /// Whether `pair` applies, or why it is refused before any join; `None`
    /// where it is no pair a join reads.
    fn judge(&self, pair: &Pair) -> Option<Judged> {
        let files = [pair.new.sha_a.as_str(), pair.new.sha_b.as_str()];
        if pair.state == State::Split {
            return Some(Err(RefusedJoin {
                pair: pair.id,
                why: Refusal::Split,
                blocked_by: Blocker::Split {
                    files: files.map(str::to_owned),
                },
            }));
        }
        if !pair.at_bar() {
            return None;
        }
        let [Some(Some(a)), Some(Some(b))] = files.map(|file| self.seats.get(file)) else {
            return files
                .iter()
                .find(|file| self.parts.contains(*file) && !self.seats.contains_key(**file))
                .map(|part| {
                    Err(RefusedJoin {
                        pair: pair.id,
                        why: Refusal::PartOfACopy,
                        blocked_by: Blocker::PartOfACopy {
                            part: (*part).to_owned(),
                            copy: copy_of_part(self.groups, part),
                        },
                    })
                });
        };
        if a.key == b.key || a.libraries.is_disjoint(&b.libraries) {
            return None;
        }
        // The match pass scores no such pair, so only a store from before
        // ranges holds one, and a new store of the same files joins nothing
        // by it. The pair stays stored.
        let shape = |seat: &Seat<'_>| shape(&self.groups[seat.group], &self.numbered);
        if shape(a) != shape(b) {
            return None;
        }
        let spares = [(files[0], a), (files[1], b)]
            .into_iter()
            .filter(|(_, seat)| seat.spare)
            .map(|(file, _)| file.to_owned())
            .collect();
        let edge = Edge {
            pair: pair.id,
            v: pair.new.v,
            accepted: pair.decision == Some(Decision::Accepted),
            at: [a, b].map(|seat| (seat.group.clone(), seat.key.to_owned())),
        };
        Some(Ok((edge, spares)))
    }

    /// [`applicable`], of the grouping read.
    fn applicable(&self, conn: &Connection, pairs: &[Pair]) -> Result<Applicable, String> {
        let (held, stands, by_hand) = held(conn, self.groups)?;
        let mut found = Applicable {
            held,
            stands,
            by_hand,
            ..Applicable::default()
        };
        for pair in pairs {
            if pair.state == State::Split {
                let (a, b) = (&pair.new.sha_a, &pair.new.sha_b);
                found.apart.entry(a.clone()).or_default().insert(b.clone());
                found.apart.entry(b.clone()).or_default().insert(a.clone());
            }
            match self.judge(pair) {
                None => {}
                Some(Err(why)) => found.refused.push(why),
                Some(Ok((edge, spares))) => {
                    if !spares.is_empty() {
                        found.spared.insert(pair.id, spares);
                    }
                    if edge.at[0].0 == edge.at[1].0 {
                        found.together.push(edge);
                    } else {
                        found.edges.push(edge);
                    }
                }
            }
        }
        Ok(found)
    }
}

/// The stored `pairs` that apply to `groups`, the groups held where they are,
/// the files kept apart, and the pairs naming a spare. A pair applies when it
/// is at the bar ([`Pair::at_bar`]: V at least [`matches::BAR`], or
/// accepted), no admin split it, both files take part, one library with
/// matching on reaches both, their editions' keys differ and they are of one
/// [`shape`]: two files under one key are copies under one label, which
/// content matching does not settle.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn applicable(
    conn: &Connection,
    groups: &BTreeMap<GroupKey, Group>,
    pairs: &[Pair],
) -> Result<Applicable, String> {
    let _snapshot =
        crate::one_snapshot(conn).map_err(|e| format!("reading which matches apply: {e}"))?;
    Seated::read(conn, groups)?.applicable(conn, pairs)
}

/// A group's shape: `None` for a single volume, else a range book's first
/// and last volume. A range book holds each of its volumes' pages, so against
/// one volume it is no copy of that volume, and it matches only another copy
/// of its range (copies spec §2). A book whose work a person numbered by hand
/// (`numbered`, by digest) is one volume, its end gone
/// ([`super::end_after`]), which is the shape the match pass offers it in.
fn shape(group: &Group, numbered: &HashSet<String>) -> Option<(Option<u64>, u64)> {
    let by_hand = group
        .editions
        .values()
        .flatten()
        .any(|file| numbered.contains(&file.sha256));
    group
        .through
        .filter(|_| !by_hand)
        .map(|last| (group.volume.map(f64::to_bits), last.to_bits()))
}

/// Each digest the groups hold, seated where it sits if it takes part (spec
/// §1): chapter-free, in a group with a series and a volume, read whole, and
/// the only file of its edition or one of its spares, as a pair naming a copy
/// of a set links the whole set (copies spec §4). A library with
/// matching on that reaches its directory or a copy's, is the pair's to ask,
/// since a pair needs one library reaching both files. Bytes held in two
/// places take no part: a pair names a file by its digest, so it cannot say
/// which of the two would move.
fn seats<'g>(
    groups: &'g BTreeMap<GroupKey, Group>,
    reach: &HashMap<i64, BTreeSet<i64>>,
    whole: &HashSet<String>,
) -> HashMap<&'g str, Option<Seat<'g>>> {
    let mut seats: HashMap<&str, Option<Seat<'_>>> = HashMap::new();
    for (group_key, group) in groups {
        for (key, candidates) in &group.editions {
            let parts = parts_of_spares(candidates);
            let spares = candidates
                .iter()
                .flat_map(|candidate| &candidate.spares)
                .filter(|spare| !parts.contains(spare.candidate.sha256.as_str()))
                .map(|spare| (&spare.candidate, true));
            let mut here = HashSet::new();
            for (file, spare) in candidates.iter().map(|file| (file, false)).chain(spares) {
                // A spare holding its edition's bytes again is that one file.
                if !here.insert(file.sha256.as_str()) {
                    continue;
                }
                let libraries: BTreeSet<i64> = std::iter::once(file.root_id)
                    .chain(file.copies.iter().map(|copy| copy.root_id))
                    .filter_map(|root| reach.get(&root))
                    .flatten()
                    .copied()
                    .collect();
                // A group in no series stands alone, its volume numbering it
                // within no series, so it neither hosts nor joins a series'
                // volume; and as none of its files joins, no origin in no
                // series leads a group to `follow`.
                let takes_part = group.series.is_some()
                    && group.volume.is_some()
                    && !file.is_chapter()
                    && (spare || candidates.len() == 1)
                    && whole.contains(&file.sha256);
                let seat = takes_part.then(|| Seat {
                    group: group_key,
                    key,
                    libraries,
                    spare,
                });
                seats
                    .entry(file.sha256.as_str())
                    .and_modify(|twice| *twice = None)
                    .or_insert(seat);
            }
        }
    }
    seats
}

/// Each spare of an edition that is one file of a copy in several, by digest.
/// A pair naming one spare cannot identify a copy of several files. Without
/// copy boundaries on the spare rows, every part and chapter among them is one
/// where more than one is present.
fn parts_of_spares(candidates: &[Candidate]) -> HashSet<&str> {
    let parts: HashSet<&str> = candidates
        .iter()
        .flat_map(|candidate| &candidate.spares)
        .filter(|spare| spare.candidate.chapter.is_some() || spare.candidate.part.is_some())
        .map(|spare| spare.candidate.sha256.as_str())
        .collect();
    if parts.len() < 2 {
        HashSet::new()
    } else {
        parts
    }
}

/// Every file of `group`, its spares too: a set is held whichever copy it
/// shows, as a pair naming any copy of it would move it.
fn files_of(group: &Group) -> impl Iterator<Item = &Candidate> {
    group.editions.values().flatten().flat_map(|candidate| {
        std::iter::once(candidate).chain(candidate.spares.iter().map(|spare| &spare.candidate))
    })
}

/// Whether a rule's literal `set_series` names the series of a file of
/// `group`, which holds the group whatever an admin's hand values do.
fn held_by_rule(group: &Group) -> bool {
    files_of(group).any(|candidate| candidate.held_by_rule)
}

/// What keeps `moving` where it is, where `held` ([`held`]'s answer) holds one
/// of its groups: a rule if one holds any of them, else an admin's hand value,
/// with the file it holds, a hand value's among `by_hand`.
pub(super) fn hold<'g>(
    groups: &BTreeMap<GroupKey, Group>,
    held: &BTreeSet<GroupKey>,
    by_hand: &HashSet<String>,
    moving: impl IntoIterator<Item = &'g GroupKey>,
) -> Option<(Refusal, Blocker)> {
    let mut found = None;
    for group in moving.into_iter().filter(|group| held.contains(group)) {
        let group = groups.get(group);
        if let Some(file) = group.and_then(|group| files_of(group).find(|file| file.held_by_rule)) {
            let blocker = Blocker::HeldByRule {
                file: file.sha256.clone(),
                rule: file.series_rule,
            };
            return Some((Refusal::HeldByRule, blocker));
        }
        if found.is_none() {
            let file = group
                .and_then(|group| files_of(group).find(|file| by_hand.contains(&file.sha256)))
                .map(|file| file.sha256.clone())
                .unwrap_or_default();
            found = Some((Refusal::HeldByHand, Blocker::HeldByHand { file }));
        }
    }
    found
}

/// Where one pick's sets of copies still wait for a page height, read once to
/// ask of many pairs.
#[derive(Default)]
pub(super) struct Heights<'g> {
    /// Each volume a waiting set could change.
    waiting: BTreeSet<GroupKey>,
    /// The volumes holding each file.
    holding: HashMap<&'g str, BTreeSet<&'g GroupKey>>,
    /// The volumes each pair at the bar leads between.
    links: Vec<BTreeSet<&'g GroupKey>>,
}

impl<'g> Heights<'g> {
    /// # Errors
    ///
    /// If the store refuses a read.
    pub(super) fn read(
        conn: &Connection,
        picked: &'g super::copy_sets::Picked,
        pairs: &[Pair],
    ) -> Result<Self, String> {
        let mut heights = Self::default();
        if picked.unmeasured.is_empty() {
            return Ok(heights);
        }
        let failed = |e: rusqlite::Error| format!("reading where a set to measure stands: {e}");
        // A waiting set counts at the volume its work stands at too, as a hand
        // value puts one at another's address: [`super::held_work`] passes over
        // that work only while the set shows the copy it is keyed by, and the
        // work a volume takes ranks it for hosting.
        let mut stored_at = conn
            .prepare_cached(
                "SELECT s.sort_title, w.volume, w.volume_end FROM member m
                   JOIN edition e ON e.id = m.edition_id
                   JOIN work w ON w.id = e.work_id
                   JOIN series s ON s.id = w.series_id
                  WHERE m.sha256 = ?1",
            )
            .map_err(failed)?;
        for (key, group) in &picked.groups {
            for file in files_of(group) {
                heights.holding.entry(&file.sha256).or_default().insert(key);
                if !picked.unmeasured.contains(&file.path) {
                    continue;
                }
                heights.waiting.insert(key.clone());
                let addresses = stored_at
                    .query_map([&file.sha256], |r| {
                        let [volume, through] = [r.get::<_, Option<f64>>(1)?, r.get(2)?];
                        let bits = [volume, through].map(|n| n.map(f64::to_bits));
                        Ok((Some(r.get(0)?), bits[0], bits[1], None))
                    })
                    .map_err(failed)?;
                for address in addresses {
                    heights.waiting.insert(address.map_err(failed)?);
                }
            }
        }
        heights.links = pairs
            .iter()
            .filter(|pair| pair.state != State::Split && pair.at_bar())
            .map(|pair| heights.volumes(pair))
            .collect();
        Ok(heights)
    }

    /// The volumes holding a file of `pair`.
    fn volumes(&self, pair: &Pair) -> BTreeSet<&'g GroupKey> {
        [&pair.new.sha_a, &pair.new.sha_b]
            .into_iter()
            .filter_map(|file| self.holding.get(file.as_str()))
            .flatten()
            .copied()
            .collect()
    }

    /// Whether a page height the pick waits for could change what derive
    /// refuses of `pair`, taken as accepted: once measured, a set may show a
    /// copy of another kind, or take other keys. The kinds and keys of a volume
    /// help choose the host of all the pairs lead to from it, so which side
    /// moves. So it asks whether a set waits in a volume holding a file of the
    /// pair, or in one the pairs at the bar lead to from there.
    pub(super) fn waits(&self, pair: &Pair) -> bool {
        let mut reached = self.volumes(pair);
        loop {
            let before = reached.len();
            for volumes in &self.links {
                if !reached.is_disjoint(volumes) {
                    reached.extend(volumes);
                }
            }
            if reached.len() == before {
                break;
            }
        }
        reached
            .into_iter()
            .any(|volume| self.waiting.contains(volume))
    }
}

/// The files of the copy in several that `part` is one of: the parts its
/// edition's shown file holds as spares, by digest.
fn copy_of_part(groups: &BTreeMap<GroupKey, Group>, part: &str) -> Vec<String> {
    let holding = groups
        .values()
        .flat_map(|group| group.editions.values())
        .find(|candidates| {
            candidates.iter().any(|candidate| {
                candidate
                    .spares
                    .iter()
                    .any(|spare| spare.candidate.sha256 == part)
            })
        });
    let mut copy: Vec<String> = holding
        .map(|candidates| {
            parts_of_spares(candidates)
                .into_iter()
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();
    copy.sort_unstable();
    copy
}

/// Each group holding a file whose series a rule's literal `set_series`
/// names, or whose bytes sit in a work an admin gave a title, volume or
/// series by hand. Not where they sit there in an edition a join brought in:
/// that work is the host's, and hand values on the host never stop a join.
/// With [`Applicable::stands`], read from the series those works stand in,
/// and [`Applicable::by_hand`].
pub(super) fn held(conn: &Connection, groups: &BTreeMap<GroupKey, Group>) -> Result<Held, String> {
    let rows: Vec<(String, Option<String>)> = conn
        .prepare(
            "SELECT m.sha256, s.sort_title FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
               LEFT JOIN series s ON s.id = w.series_id
              WHERE e.joined_by IS NULL
                AND (w.title_hand IS NOT NULL OR w.volume_hand IS NOT NULL
                     OR w.series_id_hand IS NOT NULL)",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading which works an admin set by hand: {e}"))?;
    let mut by_hand: HashMap<String, BTreeSet<Option<String>>> = HashMap::new();
    for (sha256, series) in rows {
        by_hand.entry(sha256).or_default().insert(series);
    }
    let mut held = BTreeSet::new();
    let mut stands = BTreeMap::new();
    for (key, group) in groups {
        let by_rule = held_by_rule(group);
        if !by_rule && !files_of(group).any(|candidate| by_hand.contains_key(&candidate.sha256)) {
            continue;
        }
        held.insert(key.clone());
        if by_rule {
            continue;
        }
        let standing: BTreeSet<&Option<String>> = files_of(group)
            .filter_map(|candidate| by_hand.get(&candidate.sha256))
            .flatten()
            .collect();
        if let [Some(series)] = standing.into_iter().collect::<Vec<_>>()[..] {
            stands.insert(key.clone(), series.clone());
        }
    }
    Ok((held, stands, by_hand.into_keys().collect()))
}

/// What [`held`] answers: [`Applicable::held`], [`Applicable::stands`] and
/// [`Applicable::by_hand`].
pub(super) type Held = (
    BTreeSet<GroupKey>,
    BTreeMap<GroupKey, String>,
    HashSet<String>,
);

#[cfg(test)]
pub(crate) mod tests;
