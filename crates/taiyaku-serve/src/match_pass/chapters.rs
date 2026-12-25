//! Loose chapters in the match pass (chapters design §3): listed beside the
//! volumes, and once the volumes are looked up, their sets closed and any
//! derive their pairs started has ended, each chapter due is looked up on the
//! same workers, over the volume files and the chapters reading its number. Its
//! pairs from [`FLOOR`] up are stored apart from `content_match`
//! ([`chapter_matches`]), and those that place their chapter in a volume
//! ([`chapter_matches::anchors`]) and those that link two chapters as copies
//! ([`chapter_matches::links_copies`]) are each counted towards the pass's
//! derive after the chapters.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::Mutex;
use std::sync::atomic::Ordering;

use rusqlite::Connection;
use taiyaku_core::{Direction, Slot};
use taiyaku_library::chapter_matches::{
    self, Chapter, ChapterMark, FLOOR, IN_VOLUME_BAR, Kind, MIN_SLOTS, NewChapterPair,
};
use taiyaku_read::{ChapterName, same_chapter_number};

use super::{Looking, entries_in, locked, named, prints_of, say};
use crate::chapter_match::{self, CHAPTER_SCORER_VERSION, ChapterEntry};
use crate::fingerprint;
use crate::volume_match::{self, Entry, Slots};

/// What a listing reads of the chapters, in the snapshot it reads the
/// volumes in.
#[derive(Default)]
pub(super) struct Read {
    taking_part: Vec<Chapter>,
    marks: HashMap<String, ChapterMark>,
    scored: HashSet<(String, String)>,
    /// The volume files each chapter, by digest, is inside at
    /// [`IN_VOLUME_BAR`] in a pair scored under this build's versions.
    inside: HashMap<String, Vec<String>>,
    /// The volume files each chapter, by digest, is paired with in a pair
    /// scored under other versions.
    stale: HashMap<String, Vec<String>>,
}

/// The chapters taking part, each chapter looked up with its mark, the
/// chapter pairs stored under this build's versions, and the volumes of each
/// chapter's `volume` pairs of other versions: only the chapter's own lookup
/// can score such a pair again, a volume's lookup never seeing a chapter.
pub(super) fn read(conn: &Connection) -> Result<Read, String> {
    let current = chapter_matches::current(conn, fingerprint::VERSION, CHAPTER_SCORER_VERSION)?;
    let mut inside: HashMap<String, Vec<String>> = HashMap::new();
    for (kind, chapter, other, c) in &current {
        if *kind == Kind::Volume && *c >= IN_VOLUME_BAR {
            inside
                .entry(chapter.clone())
                .or_default()
                .push(other.clone());
        }
    }
    let mut stale: HashMap<String, Vec<String>> = HashMap::new();
    for (kind, chapter, other, _) in
        chapter_matches::stale(conn, fingerprint::VERSION, CHAPTER_SCORER_VERSION)?
    {
        if kind == Kind::Volume {
            stale.entry(chapter).or_default().push(other);
        }
    }
    Ok(Read {
        taking_part: chapter_matches::chapters(conn, fingerprint::VERSION)?,
        marks: chapter_matches::marks(conn)?,
        scored: (current.into_iter())
            .map(|(_, chapter, other, _)| named(chapter, other))
            .collect(),
        inside,
        stale,
    })
}

/// The chapters a listing found.
#[derive(Default)]
pub(super) struct Chapters {
    /// By digest, as [`chapter_matches::chapters`] lists them.
    entries: Vec<ChapterEntry>,
    /// Each entry's slot table, in the same order.
    tables: Vec<Vec<Slot>>,
    /// Each entry's archive entries, its page count
    /// ([`entries_in`]), in the same order.
    pages: Vec<u32>,
    /// What each entry's name reads, in the same order.
    names: Vec<ChapterName>,
    /// Each entry's volumes, as indices into the listing's volume entries,
    /// that take part and share a library with it and are paired with it in a
    /// pair of other versions, in the same order: its lookup scores each again
    /// whatever its votes.
    stale: Vec<Vec<usize>>,
    /// The entries due a lookup ([`listed`]), in order.
    pub(super) due: Vec<usize>,
    /// The chapters marked looked up that take no part, whose marks the
    /// listing forgets.
    pub(super) absent: Vec<String>,
    /// Each chapter pair stored under this build's versions, and each this
    /// pass has scored since, the smaller digest first, so that no pair is
    /// scored twice.
    scored: Mutex<HashSet<(String, String)>>,
    /// The digest of the volume files sharing a library with each set of
    /// libraries a chapter has ([`chapter_match::volumes_seen`]): it reads
    /// the set alone, so each set's is taken once.
    seen: HashMap<BTreeSet<i64>, String>,
}

/// The chapters `read` found, each read into slots, beside `volumes`, the
/// listing's volume files.
///
/// A chapter is due where it has no mark, or its mark was made under other
/// versions, or reads another number than its name now does, or names other
/// libraries with matching on than reach it now (O778), or a volume of its
/// pairs of other versions takes part beside it (O864). One no volume anchors
/// is due too where the volume files sharing a library with it differ from
/// those its mark records: its leaders may be among them.
pub(super) fn listed(read: Read, volumes: &[Entry]) -> Chapters {
    let Read {
        taking_part,
        mut marks,
        scored,
        inside,
        stale,
    } = read;
    let mut chapters = Chapters {
        scored: Mutex::new(scored),
        ..Chapters::default()
    };
    let at: HashMap<&str, usize> = (volumes.iter().enumerate())
        .map(|(at, volume)| (volume.key.as_str(), at))
        .collect();
    for chapter in taking_part {
        let Some(prints) = prints_of(&chapter.sha256, &chapter.prints) else {
            continue;
        };
        // A loose chapter has no work to say which way it reads, so it reads
        // the way derive writes every work: right to left. A series a library
        // document sets left to right reads its volumes the other way, so its
        // chapters' spreads pair their halves crossed and score lower.
        let Slots { hashes, table } = volume_match::slots(&prints, Direction::RightToLeft);
        if !chapters.seen.contains_key(&chapter.libraries) {
            let seen = chapter_match::volumes_seen(volumes, &chapter.libraries);
            chapters.seen.insert(chapter.libraries.clone(), seen);
        }
        // A volume anchors the chapter where the chapter, of `MIN_SLOTS` or
        // more, is inside it at `IN_VOLUME_BAR`, the volume is listed and
        // shares a library with it, and the chapter is no longer than it: a
        // chapter longer than its volume holds the volume rather than sitting
        // in it, as a pack of chapters holds a volume's pages. A pair of this
        // build's print version was scored on these slots and the volume's as
        // listed, so their counts are the pair's own.
        let anchored = || {
            u32::try_from(hashes.len()).unwrap_or(u32::MAX) >= MIN_SLOTS
                && (inside.get(&chapter.sha256).into_iter().flatten())
                    .filter_map(|volume| at.get(volume.as_str()).map(|&v| &volumes[v]))
                    .any(|volume| {
                        !volume.libraries.is_disjoint(&chapter.libraries)
                            && hashes.len() <= volume.slots.len()
                    })
        };
        // Its candidates of one number are the chapters of the number its
        // name reads that share one of its libraries, which no volume
        // anchoring it stands in for: a change in either makes it due anchored
        // or not, as does a mark that names no libraries.
        let libraries = chapter_matches::libraries_mark(&chapter.libraries);
        // Only the chapter's lookup scores its pair with a volume. One made
        // while the volume took no part, as when it was not printed again
        // yet, left their pair of other versions in the store, so the volume
        // taking part beside it makes it due anchored or not: an anchor stands
        // in for leaders a new volume might bring, not for a pair the store
        // holds that no lookup has scored under this build's versions.
        let stale_here: Vec<usize> = (stale.get(&chapter.sha256).into_iter().flatten())
            .filter_map(|volume| at.get(volume.as_str()).copied())
            .filter(|&v| !volumes[v].libraries.is_disjoint(&chapter.libraries))
            .collect();
        // Taken out, so what is left names the chapters this listing lacks.
        let due = marks.remove(&chapter.sha256).is_none_or(|mark| {
            mark.fingerprint_version != fingerprint::VERSION
                || mark.scorer_version != CHAPTER_SCORER_VERSION
                || mark.reading != chapter.name.text()
                || mark.libraries.as_deref() != Some(libraries.as_str())
                || !stale_here.is_empty()
                || (mark.volumes != chapters.seen[&chapter.libraries] && !anchored())
        });
        if due {
            chapters.due.push(chapters.entries.len());
        }
        chapters.tables.push(table);
        chapters.pages.push(entries_in(&prints));
        chapters.names.push(chapter.name);
        chapters.stale.push(stale_here);
        chapters.entries.push(ChapterEntry {
            key: chapter.sha256,
            slots: hashes,
            libraries: chapter.libraries,
            volume_hint: chapter.name.volume_hint.map(f64::from),
        });
    }
    chapters.absent = marks.into_keys().collect();
    chapters
}

impl Chapters {
    /// The other chapters sharing a library with `at` whose names read its
    /// number, in order: two chapters of two numbers are copies only where a
    /// volume holds both on the same pages, which their volume pairs show
    /// (`chapter_matches::same_pages`), so a chapter's copies are scored by
    /// number, not by votes, which a copy's twin in the same volume would take.
    fn of_its_number(&self, at: usize) -> impl Iterator<Item = usize> + '_ {
        let (entry, name) = (&self.entries[at], &self.names[at]);
        (0..self.entries.len()).filter(move |&other| {
            other != at
                && !self.entries[other].libraries.is_disjoint(&entry.libraries)
                && same_chapter_number(name, &self.names[other])
        })
    }
}

/// What a chapter is scored against.
#[derive(Debug, Clone, Copy)]
enum Other {
    /// A volume file, by its index in the listing's entries.
    Volume(usize),
    /// Another chapter, by its index in the listing's chapters.
    Chapter(usize),
}

impl Looking<'_> {
    /// Look up every chapter due on the settings' workers, in order; return
    /// once every worker has stopped.
    pub(super) fn chapters(&self) {
        let due = &self.listing.chapters.due;
        self.on_workers("match-chapter", due, &self.next_chapter, |at| {
            self.chapter(at);
        });
    }

    /// Look chapter `at` up: score it against its leaders among the volume
    /// files and the volumes of its pairs of other versions
    /// ([`Chapters::stale`]), then against the chapters
    /// [`Chapters::of_its_number`], and store the pairs from the floor up with
    /// its mark once the job lock is free, a cancel or not, as a volume's
    /// lookup is stored.
    fn chapter(&self, at: usize) {
        let chapters = &self.listing.chapters;
        let entry = &chapters.entries[at];
        let mut volumes = chapter_match::leaders(&self.listing.entries, entry);
        for &volume in &chapters.stale[at] {
            if !volumes.contains(&volume) {
                volumes.push(volume);
            }
        }
        let found: Vec<NewChapterPair> = (volumes.iter().copied().map(Other::Volume))
            .chain(chapters.of_its_number(at).map(Other::Chapter))
            .filter_map(|other| self.chapter_pair(at, other))
            .collect();
        let scored_against: Vec<&str> = (volumes.iter())
            .map(|&volume| self.listing.entries[volume].key.as_str())
            .collect();
        self.until_the_lock_is_free();
        let mark = ChapterMark {
            reading: chapters.names[at].text(),
            volumes: chapters.seen[&entry.libraries].clone(),
            libraries: Some(chapter_matches::libraries_mark(&entry.libraries)),
            fingerprint_version: fingerprint::VERSION,
            scorer_version: CHAPTER_SCORER_VERSION,
        };
        let stored = (self.state.library.working()).and_then(|conn| {
            chapter_matches::store(&conn, &entry.key, &found, &scored_against, &mark)
        });
        match stored {
            // Only a pair that places its chapter or links two as copies
            // starts a derive.
            Ok(()) => {
                let count = |accepts: fn(&NewChapterPair) -> bool| {
                    found.iter().filter(|pair| accepts(pair)).count()
                };
                (self.anchoring).fetch_add(count(chapter_matches::anchors), Ordering::SeqCst);
                (self.linking).fetch_add(count(chapter_matches::links_copies), Ordering::SeqCst);
            }
            Err(why) => say(&why),
        }
        self.settings.looked_up(&entry.key);
    }

    /// Chapter `at` and `other` scored, as [`chapter_matches::store`] takes
    /// them, where no stored pair and no pair this pass has scored is the two
    /// and they reach the floor.
    fn chapter_pair(&self, at: usize, other: Other) -> Option<NewChapterPair> {
        let (listing, chapters) = (self.listing, &self.listing.chapters);
        let (kind, key, slots, table, pages) = match other {
            Other::Volume(v) => (
                Kind::Volume,
                &listing.entries[v].key,
                &listing.entries[v].slots,
                &listing.tables[v],
                listing.pages[v],
            ),
            Other::Chapter(c) => (
                Kind::SameNumber,
                &chapters.entries[c].key,
                &chapters.entries[c].slots,
                &chapters.tables[c],
                chapters.pages[c],
            ),
        };
        let chapter = &chapters.entries[at];
        let pair = named(chapter.key.clone(), key.clone());
        if !locked(&chapters.scored).insert(pair.clone()) {
            return None;
        }
        self.settings.scoring(&pair);
        let scored = volume_match::score(
            (
                &chapter.key,
                &Slots {
                    hashes: chapter.slots.clone(),
                    table: chapters.tables[at].clone(),
                },
            ),
            (
                key,
                &Slots {
                    hashes: slots.clone(),
                    table: table.clone(),
                },
            ),
        );
        let chapter_scored = chapter_match::score_chapter(&scored, kind);
        if chapter_scored.c < FLOOR {
            return None;
        }
        // The scorer's runs go from the shorter side, so the chapter's own
        // figures are A's only where it went first.
        let chapter_is_a = !scored.swapped;
        let (chapter_slots, other_slots) = if chapter_is_a {
            (scored.a_slots, scored.b_slots)
        } else {
            (scored.b_slots, scored.a_slots)
        };
        let own = (chapters.tables[at].as_slice(), chapters.pages[at]);
        let runs = if chapter_is_a {
            volume_match::page_runs(&chapter_scored.runs, own, (table, pages))
        } else {
            (volume_match::page_runs(&chapter_scored.runs, (table, pages), own).into_iter())
                .map(|(volume, chapter)| (chapter, volume))
                .collect()
        };
        let volume_pages = match kind {
            Kind::Volume => {
                chapter_match::volume_pages(&chapter_scored.runs, !chapter_is_a, (table, pages))
            }
            Kind::SameNumber => None,
        };
        Some(NewChapterPair {
            kind,
            chapter: chapter.key.clone(),
            other: key.clone(),
            c: chapter_scored.c,
            long_paired: chapter_scored.long_paired,
            span: chapter_scored.span_b,
            chapter_slots,
            other_slots,
            chapter_pages: chapters.pages[at],
            other_pages: pages,
            floor: scored.floor,
            runs,
            volume_pages,
        })
    }
}
