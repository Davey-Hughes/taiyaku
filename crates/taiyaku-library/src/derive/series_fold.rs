//! The narrow fold (O884, `docs/status.md`): a chapter series no volume
//! names takes the one volume series it matches without punctuation, in a
//! library they share, and never two volume series. Seeded rule 4 reads a
//! chapter's series from its file's name, and `Bocchi the Rock - v01 c001`
//! names `Bocchi the Rock` where its volumes read `Bocchi the Rock!`, so
//! without the fold no join by name meets them.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use super::{Alone, GroupKey, Staged, copy_sets::folded, reaching_of};
use crate::chapter_entry;

/// The volume series a derive's entries read, by the libraries reaching their
/// directories and by their names' fold (`copy_sets::folded`).
pub(super) struct Fold {
    volumes: BTreeMap<String, BTreeSet<i64>>,
    by_fold: HashMap<String, Vec<String>>,
}

impl Fold {
    /// Every series an entry in `staged` reads as a volume of (a series, a
    /// volume and no chapter), a byte copy too, and every one `waiting` (an
    /// early pass's still to hash) names, so a pass folds as the full derive
    /// will.
    pub(super) fn read(
        staged: &[Staged],
        waiting: &BTreeSet<(String, i64)>,
        reaching: &HashMap<i64, Vec<i64>>,
    ) -> Self {
        let mut volumes: BTreeMap<String, BTreeSet<i64>> = BTreeMap::new();
        let staged_volumes = staged
            .iter()
            .filter(|entry| entry.volume.is_some() && entry.candidate.chapter.is_none())
            .filter_map(|entry| Some((entry.series.as_deref()?, entry.candidate.root_id)));
        let waiting_volumes = waiting
            .iter()
            .map(|(series, root)| (series.as_str(), *root));
        for (series, root) in staged_volumes.chain(waiting_volumes) {
            volumes
                .entry(series.to_owned())
                .or_default()
                .extend(reaching_of(reaching, root));
        }
        let mut by_fold: HashMap<String, Vec<String>> = HashMap::new();
        for series in volumes.keys() {
            by_fold
                .entry(folded(series))
                .or_default()
                .push(series.clone());
        }
        Self { volumes, by_fold }
    }

    /// The volume series a chapter of `series` in a directory `libraries`
    /// reach is read as, if any. A series a volume names folds into itself
    /// alone, or into one of two, so it never moves.
    fn target(&self, series: &str, libraries: &[i64]) -> Option<&str> {
        let fold = folded(series);
        // A name of no letter or digit says nothing about which series it is.
        if fold.is_empty() {
            return None;
        }
        // Never two volume series: a fold two of them share cannot say which.
        let [volume] = self.by_fold.get(&fold)?.as_slice() else {
            return None;
        };
        (volume != series
            && libraries
                .iter()
                .any(|library| self.volumes[volume].contains(library)))
        .then_some(volume.as_str())
    }

    /// Read each chapter in `staged` as its [`Self::target`] for the libraries
    /// reaching its directory, and answer a line per pair of series for the
    /// report, with the chapters it took. A chapter is a primary, not a byte
    /// copy, and a rule's literal `set_series` holds it. An entry an admin gave
    /// a series keeps every chapter it holds (`kept_by_hand`; `hand_entries`
    /// names its work by its members' digests), and with matching off takes in
    /// any other as a file named with the volume series, as `kept_by_hand` takes
    /// a chapter new to it. Only `Staged::series` changes.
    pub(super) fn apply(
        &self,
        staged: &mut [Staged],
        is_copy: &[bool],
        hand_entries: &HashMap<String, i64>,
        held_addresses: &HashSet<(String, Option<String>)>,
        matching: &HashMap<i64, BTreeSet<i64>>,
        reaching: &HashMap<i64, Vec<i64>>,
    ) -> Vec<String> {
        let chapters: Vec<Chapter<'_>> = (0..staged.len())
            .filter(|&at| !is_copy[at] && staged[at].candidate.is_chapter())
            .filter_map(|at| {
                let entry = &staged[at];
                let series = entry.series.as_deref()?;
                let libraries = reaching_of(reaching, entry.candidate.root_id);
                let target = (!entry.candidate.held_by_rule)
                    .then(|| self.target(series, libraries))
                    .flatten();
                Some(Chapter {
                    at,
                    series,
                    libraries,
                    target,
                })
            })
            .collect();
        // A library with matching on reaches a chapter through its own directory
        // or a byte copy's, as placement reads it, and only there can its pages
        // place it, now or once a pair comes.
        let matched: HashSet<&str> = (staged.iter())
            .filter(|entry| matching.contains_key(&entry.candidate.root_id))
            .map(|entry| entry.candidate.sha256.as_str())
            .collect();
        let mut held: BTreeMap<(i64, &[i64]), Vec<&Chapter<'_>>> = BTreeMap::new();
        for chapter in &chapters {
            if let Some(&work) = hand_entries.get(&staged[chapter.at].candidate.sha256) {
                held.entry((work, chapter.libraries))
                    .or_default()
                    .push(chapter);
            }
        }
        let mut kept: BTreeSet<(&str, &[i64])> = BTreeSet::new();
        let mut into: Vec<(usize, String)> = Vec::new();
        for ((_, libraries), entry) in held {
            if let Some(series) = one_series(&entry) {
                kept.insert((series, libraries));
                into.extend(
                    (entry.iter())
                        .filter(|chapter| chapter.series != series)
                        .map(|chapter| (chapter.at, series.to_owned())),
                );
            } else {
                kept.extend(entry.iter().map(|chapter| (chapter.series, libraries)));
            }
        }
        // Any other folds unless its own series files it under such an entry,
        // where it waits with the rest. A held chapter was read above, and
        // reading it twice would report a fold of a series into itself.
        for chapter in &chapters {
            let Some(volume) = chapter.target else {
                continue;
            };
            let candidate = &staged[chapter.at].candidate;
            if hand_entries.contains_key(&candidate.sha256)
                || kept.contains(&(chapter.series, chapter.libraries))
            {
                continue;
            }
            // There a held entry would keep it from its pages, so none goes into
            // one, found by its files or at one of `held_addresses`, as
            // placement's `follow_directories` adds none.
            let libraries = chapter.libraries;
            if matched.contains(candidate.sha256.as_str()) {
                let address = (!libraries.is_empty()).then(|| chapter_entry::address(libraries));
                if kept.contains(&(volume, libraries))
                    || held_addresses.contains(&(volume.to_owned(), address))
                {
                    continue;
                }
            }
            into.push((chapter.at, volume.to_owned()));
        }
        let mut taken: BTreeMap<(String, String), usize> = BTreeMap::new();
        for (at, volume) in into {
            let from = staged[at]
                .series
                .replace(volume.clone())
                .unwrap_or_default();
            *taken.entry((from, volume)).or_default() += 1;
        }
        taken
            .into_iter()
            .map(|((from, into), n)| {
                let chapters = if n == 1 { "chapter" } else { "chapters" };
                format!("{from} → {into} ({n} {chapters})")
            })
            .collect()
    }

    /// An early pass's keys held back for a chapter still to hash, with the
    /// key it would take once read as its volumes' series beside each, so the
    /// group it will join waits for it as one its own name puts it in does:
    /// `waiting` gains the entry or volume key of each, and the chapters
    /// [`super::join_by_name`] reads are answered with theirs. Neither a rule's
    /// hold nor a hand is read here, so this may hold back a group the full
    /// derive leaves alone, which only delays its write.
    pub(super) fn hold_back(
        &self,
        waiting: &mut BTreeSet<GroupKey>,
        chapters: &BTreeSet<(GroupKey, Vec<i64>)>,
    ) -> BTreeSet<(GroupKey, Vec<i64>)> {
        let mut held = chapters.clone();
        for (key, libraries) in chapters {
            if let Some(twin) = self.twin(key, libraries) {
                waiting.insert(twin.clone());
                held.insert((twin, libraries.clone()));
            }
        }
        let entries: Vec<GroupKey> = waiting
            .iter()
            .filter_map(|key| match &key.3 {
                Some(Alone::Chapters { libraries }) => self.twin(key, libraries),
                _ => None,
            })
            .collect();
        waiting.extend(entries);
        held
    }

    /// `key` in its [`Self::target`] for `libraries`.
    fn twin(&self, key: &GroupKey, libraries: &[i64]) -> Option<GroupKey> {
        let volume = self.target(key.0.as_deref()?, libraries)?;
        Some((Some(volume.to_owned()), key.1, key.2, key.3.clone()))
    }
}

/// A chapter as [`Fold::apply`] reads it: where it sits in `staged`, its
/// series, the libraries reaching its directory, and the volume series it
/// folds into, none where a rule holds it.
struct Chapter<'a> {
    at: usize,
    series: &'a str,
    libraries: &'a [i64],
    target: Option<&'a str>,
}

/// The series the chapters of an entry an admin gave a series keep: the one
/// every chapter of `entry` either reads or folds into, as the fold that
/// filled the entry read them, if there is one. Chapters that all read one
/// series folding into a volume series could keep either, so this answers
/// neither and each keeps its own.
fn one_series<'a>(entry: &[&Chapter<'a>]) -> Option<&'a str> {
    let shared: BTreeSet<&str> = (entry.iter())
        .flat_map(|chapter| [Some(chapter.series), chapter.target])
        .flatten()
        .filter(|&series| {
            (entry.iter()).all(|chapter| chapter.series == series || chapter.target == Some(series))
        })
        .collect();
    let [series] = shared.into_iter().collect::<Vec<_>>()[..] else {
        return None;
    };
    Some(series)
}

#[cfg(test)]
mod tests;
