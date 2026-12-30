//! Which titles are several runs, and which run each file belongs to (O962):
//! `docs/superpowers/specs/2026-12-22-comics-runs-design.md`, "Rule 2: runs".
//!
//! A title splits where one volume of it stands in two directories under two
//! years. Its directories are then taken oldest first: each goes on with the
//! latest run that ends before it begins, or starts a run, named after the
//! title and its first year. A directory is never divided, and a title whose
//! runs would all start in one year stays whole.
//!
//! **Names only, never pages.** An early pass decides before any file is
//! hashed, and has to name the runs a full derive will. The cost is that a
//! reissue in another directory shows as a second series, which a person can
//! see and a rule can join, where a hidden book is seen by nobody.
//!
//! **Nor where an admin filed a book.** Its work stands in the admin's series
//! whatever its files read, and read under the title alone they would be
//! copies of another run's book of their number.
//!
//! **A series' row goes with its books** ([`carry`]). What a person gave a
//! series hangs on the row, and a derive finds a row by its name alone, so one
//! whose books read another name would be left with the edits and no books. A
//! comic's issues change series as they start or stop being read as issues, and
//! [`of_issues`] says where the row of theirs goes.
//!
//! **A title can lose its reading-order number and get it back** by what else
//! is in its directory, a split or none ([`Respelled`]). Its row and its books
//! are followed from one spelling to the other as from a title to its runs. Only
//! a file says which two names those are: a series `Seeds` elsewhere is no other
//! spelling of `7 Seeds`.

use std::cmp::Reverse;
use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;

use rusqlite::Connection;

use super::{Seen, holds_no_pages, parent_of};
use crate::rules::Engine;
use crate::rules::shape::{Shape, holding_dir, numbered_title};
use crate::scan::Root;

mod of_issues;

pub(super) use of_issues::forget_names;

/// What a file's name and the rules say of it, as far as runs go.
pub(super) struct File<'a> {
    pub root_id: i64,
    pub rel_path: &'a str,
    pub title: &'a str,
    /// `title` with the number its name opens with, or without it
    /// ([`crate::rules::Resolved::other_spelling`]).
    pub other_spelling: Option<&'a str>,
    pub volume: Option<f64>,
    /// The last volume of a range.
    pub through: Option<f64>,
    pub edition_key: &'a str,
    /// The year in its name ([`taiyaku_read::year_in_parentheses`]).
    pub year: Option<u32>,
    /// A volume, no chapter, its series given by no rule's literal
    /// `set_series`. One an admin filed counts as any other.
    pub counts: bool,
}

/// A root's id and a directory in it. The directory is [`holding_dir`]'s, so
/// a volume in a directory of its own is held by the series' directory.
type Directory<'a> = (i64, &'a str);

fn directory(root_id: i64, rel_path: &str) -> Directory<'_> {
    (root_id, holding_dir(rel_path))
}

/// The run of each edition key a directory holds of one title.
type RunOfKey = BTreeMap<String, String>;

/// A title as its files read now, and the name they would read were the number
/// theirs open with read the other way.
#[derive(Clone)]
struct Spelling {
    title: String,
    other: String,
}

/// Each title some of whose books stand in a series under its other
/// [`Spelling`], with that one: the last derive read their number the other way,
/// or an older one did and they were missing since. Empty wherever no number was
/// lost or regained, so no lookup asks anything more there.
#[derive(Clone, Default)]
pub(super) struct Respelled(BTreeSet<(String, String)>);

impl Respelled {
    /// Whether `a` and `b` are two names of one title, by its runs
    /// ([`of_one_title`]) or by its number.
    pub(super) fn of_one_title(&self, a: &str, b: &str) -> bool {
        let are = |(title, other): &(String, String)| {
            (is_named(a, title) && is_named(b, other)) || (is_named(a, other) && is_named(b, title))
        };
        of_one_title(a, b) || self.0.iter().any(are)
    }

    fn names(&self, series: &str) -> bool {
        let is_either =
            |(title, other): &(String, String)| is_named(series, title) || is_named(series, other);
        self.0.iter().any(is_either)
    }
}

/// Whether `series` is `title` or a run of it.
fn is_named(series: &str, title: &str) -> bool {
    series == title || titles_of_run(series).any(|of| of == title)
}

/// The runs of every title that splits.
pub(crate) struct Runs {
    split: BTreeMap<String, Vec<String>>,
    /// By title, then by [`Directory`].
    held: HashMap<String, HashMap<(i64, String), RunOfKey>>,
    titles_read: BTreeSet<String>,
    /// What each kept entry reads once its series is its run's, by its root and
    /// path.
    read: HashMap<(i64, String), Reads>,
    /// The spellings of each entry whose title has two, by its root and path.
    spelled: HashMap<(i64, String), Spelling>,
    /// The same by root, directory and the title with its number. Every file of
    /// those three reads the number one way, so this answers for one that is gone.
    spelled_in: HashMap<(i64, String, String), Spelling>,
    /// Set by [`carry`], from the rows as it finds them.
    respelled: Respelled,
}

/// What a kept entry in a series reads.
struct Reads {
    series: String,
    /// It is a comic's issue.
    is_issue: bool,
    /// The rule for issues took its volume away
    /// ([`crate::rules::Resolved::has_no_volume`]).
    has_no_volume: bool,
    /// It holds no pages, as a directory of files does not, so it is no book.
    is_empty: bool,
}

impl Runs {
    /// Decide the runs of `files`, which have to be every root's: a title is
    /// decided whole. Their order decides nothing.
    pub(super) fn read(files: &[File<'_>]) -> Self {
        let mut titles: BTreeMap<&str, BTreeMap<&str, Vec<Volume<'_>>>> = BTreeMap::new();
        for file in files {
            if let Some(volume) = Volume::of(file) {
                titles
                    .entry(file.title)
                    .or_default()
                    .entry(file.edition_key)
                    .or_default()
                    .push(volume);
            }
        }
        let mut runs = Self {
            split: BTreeMap::new(),
            held: HashMap::new(),
            titles_read: BTreeSet::new(),
            read: HashMap::new(),
            spelled: HashMap::new(),
            spelled_in: HashMap::new(),
            respelled: Respelled::default(),
        };
        for file in files {
            let (Some(other), Some(numbered)) =
                (file.other_spelling, numbered_title(file.rel_path))
            else {
                continue;
            };
            let spelling = Spelling {
                title: file.title.to_owned(),
                other: other.to_owned(),
            };
            let at = (file.root_id, file.rel_path.to_owned());
            let dir = parent_of(file.rel_path).to_owned();
            runs.spelled.insert(at, spelling.clone());
            runs.spelled_in
                .insert((file.root_id, dir, numbered.to_owned()), spelling);
        }
        for (title, keys) in titles {
            let mut years = BTreeSet::new();
            for (key, volumes) in keys {
                if !restarts(&volumes) {
                    continue;
                }
                let directories = first_years(&volumes);
                let starts: BTreeSet<u32> = directories.iter().map(|&(_, year)| year).collect();
                // One name for every run tells none of them apart, and would
                // only cut off the directories that are in no run.
                if starts.len() < 2 {
                    continue;
                }
                years.extend(starts);
                let held = runs.held.entry(title.to_owned()).or_default();
                for ((root_id, dir), year) in directories {
                    held.entry((root_id, dir.to_owned()))
                        .or_default()
                        .insert(key.to_owned(), run_name(title, year));
                }
            }
            if !years.is_empty() {
                let names = years.into_iter().map(|year| run_name(title, year));
                runs.split.insert(title.to_owned(), names.collect());
            }
        }
        runs
    }

    /// The run a file of `title` belongs to, `None` where it keeps the title.
    ///
    /// Any file is answered by its directory, one `read` was not given too:
    /// by the run of its own edition key there, else by the first run there by
    /// name, so a chapter goes with the volumes beside it. A series a literal
    /// rule set keeps its name, and nothing here can tell, so the caller must
    /// not ask for its run.
    pub(super) fn name_of(
        &self,
        root_id: i64,
        rel_path: &str,
        title: &str,
        edition_key: &str,
    ) -> Option<&str> {
        let held = self.held.get(title)?;
        let (root_id, dir) = directory(root_id, rel_path);
        let runs = held.get(&(root_id, dir.to_owned()))?;
        runs.get(edition_key)
            .or_else(|| runs.values().min())
            .map(String::as_str)
    }

    /// Each split title with its runs, two at least, earliest first. Two that
    /// start in one year are one name here, as they are one series.
    pub(super) fn split(&self) -> &BTreeMap<String, Vec<String>> {
        &self.split
    }

    /// Record what every kept entry reads once each is its run's, under its root.
    pub(super) fn record_read<'s>(&mut self, kept: impl Iterator<Item = (&'s Root, &'s Seen)>) {
        let mut titles: BTreeSet<&str> = BTreeSet::new();
        for (root, seen) in kept {
            let Some(series) = seen.series.as_deref() else {
                continue;
            };
            titles.insert(series);
            let reads = Reads {
                series: series.to_owned(),
                is_issue: seen.resolved.issue().is_some(),
                has_no_volume: seen.resolved.has_no_volume(),
                is_empty: holds_no_pages(&seen.entry),
            };
            self.read
                .insert((root.id, seen.entry.rel_path.clone()), reads);
        }
        self.titles_read = titles.into_iter().map(str::to_owned).collect();
    }

    /// Every series a kept entry reads once each is its run's, so a series row
    /// under any other name is one no file reads, though a work an admin filed
    /// can stand there. A title that splits is here only where an entry of it is
    /// in no run or has it from a literal rule.
    pub(super) fn titles_read(&self) -> &BTreeSet<String> {
        &self.titles_read
    }

    /// The series the hub of `book` files under now, `title` being the one its
    /// row is named for: what a file of it reads, else the run its directory
    /// holds, else `None`. The directory is for a file renamed since the last
    /// derive, whose old path no entry has. A file removed looks the same, and
    /// counts too: a split comes more often of years added to file names. A
    /// missing book went before this scan, so only a file read now speaks for it.
    fn series_of(&self, book: &Book, title: &str) -> Option<&str> {
        book.files.iter().filter(|file| file.hub).find_map(|file| {
            let by_directory = || self.name_of(file.root_id, &file.rel_path, title, &file.key);
            self.reads(file)
                .or_else(|| (!book.missing).then(by_directory).flatten())
        })
    }

    fn reads(&self, file: &HeldFile) -> Option<&str> {
        self.entry(file).map(|reads| reads.series.as_str())
    }

    /// Whether any kept entry is a comic's issue, as none is with the rule for them off.
    fn reads_issues(&self) -> bool {
        self.read.values().any(|reads| reads.is_issue)
    }

    fn entry(&self, file: &HeldFile) -> Option<&Reads> {
        self.read.get(&(file.root_id, file.rel_path.clone()))
    }

    /// Whether `book` stands at a volume no more, its file read as an issue or as
    /// another book of a run.
    fn lost_its_volume(&self, book: &Book) -> bool {
        let mut hub = book.files.iter().filter(|file| file.hub);
        hub.find_map(|file| self.entry(file))
            .is_some_and(|reads| reads.has_no_volume)
    }

    /// The spellings of the file at `rel_path`, if its title has two. One that is
    /// gone is read as the files of its number and title beside it are.
    fn spelling_of(&self, root_id: i64, rel_path: &str) -> Option<&Spelling> {
        let at = (root_id, rel_path.to_owned());
        if self.read.contains_key(&at) {
            return self.spelled.get(&at);
        }
        let numbered = numbered_title(rel_path)?.to_owned();
        let dir = parent_of(rel_path).to_owned();
        self.spelled_in.get(&(root_id, dir, numbered))
    }

    /// The title and the series that the file at `rel_path`, in an edition `key`,
    /// reads now, where `series` is named by the other spelling of that title.
    fn respelled_from(
        &self,
        series: &str,
        (root_id, rel_path, key): (i64, &str, &str),
    ) -> Option<(&str, &str)> {
        let spelling = self.spelling_of(root_id, rel_path)?;
        let title = spelling.title.as_str();
        is_named(series, &spelling.other).then(|| {
            let run = self.name_of(root_id, rel_path, title, key);
            (title, run.unwrap_or(title))
        })
    }

    /// What `book` of the row `series` says of that name, by its hub's files
    /// before the others.
    fn said_by(&self, book: &Book, series: &str) -> Said<'_> {
        let hub = book.files.iter().filter(|file| file.hub);
        let others = book.files.iter().filter(|file| !file.hub);
        for file in hub.chain(others) {
            let is_read = self.reads(file).is_some();
            if !is_read && book.missing {
                continue;
            }
            let at = (file.root_id, file.rel_path.as_str(), file.key.as_str());
            if let Some((title, series)) = self.respelled_from(series, at) {
                return Said::Respelled { title, series };
            }
            if is_read {
                return Said::Another;
            }
        }
        Said::Nothing
    }
}

/// What a book says of the name of the row it is in ([`Runs::said_by`]).
enum Said<'r> {
    /// Its title is spelled the other way now, and it is in this series.
    Respelled { title: &'r str, series: &'r str },
    /// A file of it reads that name still, or one that is no other spelling of it.
    Another,
    /// No file of it is there, and nothing beside where one was says how it read.
    Nothing,
}

/// The runs, asked of a book none of whose files any group holds: nothing but
/// the directory it was in says which run's it is.
#[derive(Clone, Copy)]
pub(super) struct Lost<'r> {
    pub runs: &'r Runs,
    pub roots: &'r [Root],
}

impl<'r> Lost<'r> {
    fn rel_path(&self, root_id: i64, path: &str) -> Option<String> {
        let root = self.roots.iter().find(|root| root.id == root_id)?;
        rel_path(root, path).map(str::to_owned)
    }

    /// The run of the book whose file stood at `path` in an edition `key`, its
    /// row in `series`: what the file reads if it is read, else what its
    /// directory holds. `None` where the title does not split now, or that
    /// directory is in none of its runs, and its number is read as it was.
    pub(super) fn run_of(
        &self,
        root_id: i64,
        path: &str,
        key: &str,
        series: &str,
    ) -> Option<&'r str> {
        let at = (root_id, self.rel_path(root_id, path)?);
        if let Some((_, now)) = self.runs.respelled_from(series, (root_id, &at.1, key)) {
            return Some(now);
        }
        let title = self.split_title(series)?;
        let read = self.runs.read.get(&at).map(|reads| reads.series.as_str());
        read.or_else(|| self.runs.name_of(root_id, &at.1, title, key))
    }

    /// The title of `series` that splits now, its own name or the one it is a
    /// run of.
    fn split_title<'s>(&self, series: &'s str) -> Option<&'s str> {
        [Some(series), title_of_run(series)]
            .into_iter()
            .flatten()
            .find(|title| self.runs.split.contains_key(*title))
    }

    /// Whether the books of `series` can be in several series now: a title that
    /// splits, a run of one, or either spelling of a title whose number is read
    /// the other way.
    pub(super) fn parts(&self, series: &str) -> bool {
        self.split_title(series).is_some() || self.runs.respelled.names(series)
    }

    /// [`Respelled::of_one_title`].
    pub(super) fn of_one_title(&self, a: &str, b: &str) -> bool {
        self.runs.respelled.of_one_title(a, b)
    }
}

/// The series the rules alone read of the paths files stood at when the last
/// derive ended, no run asked. A file that has left its path is read there still,
/// among the books it stood with, as a directory's name and a reading order's
/// number say nothing of a directory a scan finds empty.
pub(super) struct Readings<'r> {
    conn: &'r Connection,
    engine: &'r Engine,
    roots: &'r [Root],
    /// By root, read once one is asked of.
    shapes: HashMap<i64, Shape>,
    /// By title, whether it split, once that is asked.
    split: HashMap<String, bool>,
}

impl<'r> Readings<'r> {
    pub(super) fn new(conn: &'r Connection, engine: &'r Engine, roots: &'r [Root]) -> Self {
        Self {
            conn,
            engine,
            roots,
            shapes: HashMap::new(),
            split: HashMap::new(),
        }
    }

    /// Whether the title of `series`, its own name or the one it is a run of, split
    /// as the last derive ended: a split had put a book in one of its runs
    /// ([`Self::split_into`]).
    ///
    /// # Errors
    ///
    /// Returns an error if SQLite refuses a statement.
    pub(super) fn did_split(&mut self, series: &str) -> Result<bool, String> {
        for title in [Some(series), title_of_run(series)].into_iter().flatten() {
            let split = if let Some(split) = self.split.get(title) {
                *split
            } else {
                let mut split = false;
                for (run, path) in books_in_runs(self.conn, title)? {
                    split = split || self.split_into(&path, &run)?;
                }
                self.split.insert(title.to_owned(), split);
                split
            };
            if split {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Whether a split put the book whose file stood at `path` in `series`: a run
    /// of the title the rules read there. One the rules give the series itself, by
    /// a name or as a rule types it, is there with no split.
    ///
    /// A rule changed since is read as it is now, so one that joins the runs takes
    /// their readers with their books.
    ///
    /// # Errors
    ///
    /// Returns an error if SQLite refuses a statement.
    pub(super) fn split_into(&mut self, path: &str, series: &str) -> Result<bool, String> {
        // The files of a root inside another are the inner one's.
        let under = (self.roots.iter())
            .filter_map(|root| Some((root, rel_path(root, path)?)))
            .min_by_key(|(_, at)| at.len());
        let (Some(title), Some((root, at))) = (title_of_run(series), under) else {
            return Ok(false);
        };
        let shape = match self.shapes.entry(root.id) {
            Entry::Occupied(shape) => shape.into_mut(),
            Entry::Vacant(shape) => shape.insert(shape_as_derived(self.conn, root)?),
        };
        let resolved = self.engine.resolve(root, shape, at);
        Ok(resolved.series.as_deref() == Some(title))
    }
}

/// The books in the runs of `title` that no admin filed, each as its run and the file
/// that tells what gives it its series: its hub's, or a translation's where a directory
/// holds that and not the hub's, which can have gone before the last derive. A book none
/// of whose files is held was there as that derive ended, as it is not marked missing.
///
/// None that a split left there as it ended before, its file moved: one the last derive
/// had at another path, or whose path it had another book's file at.
fn books_in_runs(conn: &Connection, title: &str) -> Result<Vec<(String, String)>, String> {
    let is_held = crate::browse::held_by("c", "r");
    let mut books: Vec<(String, String)> = conn
        .prepare_cached(&format!(
            "SELECT s.sort_title, m.path
               FROM series s
               JOIN work w ON w.series_id = s.id
               JOIN member m ON m.id = (
                    SELECT c.id FROM edition e JOIN member c ON c.edition_id = e.id
                     WHERE e.work_id = w.id AND c.ordinal = 0
                     ORDER BY EXISTS (SELECT 1 FROM (SELECT id AS root_id FROM root) r
                                       WHERE {is_held}) DESC,
                              e.key = w.hub DESC, e.key
                     LIMIT 1)
              WHERE substr(s.sort_title, 1, length(?1)) = ?1
                AND w.series_id_hand IS NULL AND w.missing_since IS NULL
                AND NOT EXISTS (
                    SELECT 1 FROM (SELECT sha256, path FROM member
                                   UNION ALL SELECT sha256, path FROM spare) o
                     WHERE o.sha256 IN (
                               SELECT m.sha256 UNION ALL
                               SELECT he.sha256 FROM root hr
                                CROSS JOIN scan_entry he ON he.root_id = hr.id
                                WHERE substr(m.path, 1, length(hr.path) + 1) = hr.path || '/'
                                  AND he.rel_path = substr(m.path, length(hr.path) + 2))
                       AND (o.sha256 = m.sha256) <> (o.path = m.path))",
        ))
        .and_then(|mut stmt| {
            stmt.query_map([title], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the books in the runs of `{title}`: {e}"))?;
    books.retain(|(run, _)| title_of_run(run) == Some(title));
    Ok(books)
}

/// The shape the books of `root` make where the last derive filed them.
fn shape_as_derived(conn: &Connection, root: &Root) -> Result<Shape, String> {
    let paths: Vec<String> = conn
        .prepare(
            "SELECT path FROM member WHERE root_id = ?1
             UNION SELECT path FROM spare WHERE root_id = ?1",
        )
        .and_then(|mut stmt| stmt.query_map([root.id], |r| r.get(0))?.collect())
        .map_err(|e| {
            format!(
                "reading the files derived under {}: {e}",
                root.path.display()
            )
        })?;
    let books: Vec<&str> = (paths.iter())
        .filter_map(|path| rel_path(root, path))
        .collect();
    Ok(Shape::of_books(&books))
}

/// Where `path` lies under `root`.
fn rel_path<'p>(root: &Root, path: &'p str) -> Option<&'p str> {
    let at = Path::new(path).strip_prefix(&root.path).ok()?;
    at.to_str()
}

fn run_name(title: &str, year: u32) -> String {
    format!("{title} ({year})")
}

/// A [`File`] that counts.
struct Volume<'a> {
    directory: Directory<'a>,
    first: f64,
    through: Option<f64>,
    year: Option<u32>,
}

impl<'a> Volume<'a> {
    fn of(file: &File<'a>) -> Option<Self> {
        let first = file.volume.filter(|_| file.counts)?;
        Some(Self {
            directory: directory(file.root_id, file.rel_path),
            first,
            through: file.through,
            year: file.year,
        })
    }

    fn last(&self) -> f64 {
        self.through.unwrap_or(self.first)
    }
}

/// Whether two of `volumes` are one volume in two directories under two
/// years. One volume is what [`super::own_key`] groups as one, by the bits of
/// its number and its range's end: only those hide each other.
fn restarts(volumes: &[Volume<'_>]) -> bool {
    let mut dated: HashMap<_, (HashSet<Directory<'_>>, HashSet<u32>)> = HashMap::new();
    for volume in volumes {
        if let Some(year) = volume.year {
            let (directories, years) = dated
                .entry((volume.first.to_bits(), volume.through.map(f64::to_bits)))
                .or_default();
            directories.insert(volume.directory);
            years.insert(year);
        }
    }
    // Two of each are enough: files of which no two differ in both are all in
    // one directory or all of one year.
    dated
        .values()
        .any(|(directories, years)| directories.len() > 1 && years.len() > 1)
}

/// What one directory holds of a title under one key.
struct Held {
    lowest: f64,
    highest: f64,
    /// `None` where no name gives a year.
    year: Option<u32>,
}

/// A run by its first year and its highest volume so far.
struct Run {
    year: u32,
    highest: f64,
}

/// The first year of the run each directory belongs to. One with no dated
/// volume belongs to none.
fn first_years<'a>(volumes: &[Volume<'a>]) -> Vec<(Directory<'a>, u32)> {
    let mut directories: BTreeMap<Directory<'a>, Held> = BTreeMap::new();
    for volume in volumes {
        let held = directories.entry(volume.directory).or_insert(Held {
            lowest: volume.first,
            highest: volume.last(),
            year: None,
        });
        held.lowest = held.lowest.min(volume.first);
        held.highest = held.highest.max(volume.last());
        held.year = held.year.into_iter().chain(volume.year).min();
    }
    let mut dated: Vec<(Directory<'a>, u32, Held)> = directories
        .into_iter()
        .filter_map(|(directory, held)| Some((directory, held.year?, held)))
        .collect();
    // Stable, so directories equal in both stay in the map's order, by root
    // and path. The order the files were read in must not reach a name.
    dated.sort_by(|(_, a_year, a), (_, b_year, b)| {
        a_year.cmp(b_year).then(a.lowest.total_cmp(&b.lowest))
    });

    let mut runs: Vec<Run> = Vec::new();
    dated
        .into_iter()
        .map(|(directory, year, held)| {
            let ended = runs.iter_mut().rfind(|run| run.highest < held.lowest);
            let first_year = if let Some(run) = ended {
                run.highest = held.highest;
                run.year
            } else {
                runs.push(Run {
                    year,
                    highest: held.highest,
                });
                year
            };
            (directory, first_year)
        })
        .collect()
}

/// The title of a series named as [`run_name`] names a run.
fn title_of_run(series: &str) -> Option<&str> {
    let (title, year) = series.strip_suffix(')')?.rsplit_once(" (")?;
    let is_year = year.len() == 4 && year.bytes().all(|b| b.is_ascii_digit());
    is_year.then_some(title)
}

/// The titles `series` is a run of, the nearest first: a directory named as a run can
/// give its files a title that itself splits.
fn titles_of_run(series: &str) -> impl Iterator<Item = &str> {
    std::iter::successors(title_of_run(series), |title| title_of_run(title))
}

/// Whether `a` and `b` are two names of one title: the title alone and one of
/// its runs, or two of its runs. Compared as text: a title can hold what a
/// pattern reads as its own.
pub(super) fn of_one_title(a: &str, b: &str) -> bool {
    let title = |series| titles_of_run(series).last().unwrap_or(series);
    a != b && title(a) == title(b)
}

/// The series rows by the titles they can be named for: a row's own name, each
/// title it is a run of, and the other spelling of either. Read once a derive, as
/// every group asks.
pub(super) struct Families {
    rows: HashMap<String, Vec<(i64, String)>>,
    respelled: Respelled,
}

impl Families {
    /// With no `runs`, by the names alone.
    pub(super) fn read(conn: &Connection, runs: Option<&Runs>) -> Result<Self, String> {
        let mut rows: HashMap<String, Vec<(i64, String)>> = HashMap::new();
        for (id, name) in series_rows(conn)? {
            for title in titles_of_run(&name) {
                let of_title = rows.entry(title.to_owned()).or_default();
                of_title.push((id, name.clone()));
            }
            rows.entry(name.clone()).or_default().push((id, name));
        }
        let respelled = runs.map(|runs| runs.respelled.clone()).unwrap_or_default();
        let mut spelled = Vec::new();
        for (title, other) in &respelled.0 {
            for (of, from) in [(title, other), (other, title)] {
                let of_from = rows.get(from).cloned().unwrap_or_default();
                spelled.push((of.clone(), of_from));
            }
        }
        for (of, from) in spelled {
            rows.entry(of).or_default().extend(from);
        }
        Ok(Self { rows, respelled })
    }

    /// [`Respelled::of_one_title`].
    fn of_one_title(&self, a: &str, b: &str) -> bool {
        self.respelled.of_one_title(a, b)
    }

    /// The rows of every title that stands under two names, by id.
    pub(super) fn of_two_names(&self) -> BTreeSet<i64> {
        let of_two = self.rows.values().filter(|rows| rows.len() > 1);
        of_two.flatten().map(|&(id, _)| id).collect()
    }

    /// The rows under another name of `series`' title ([`Self::of_one_title`]),
    /// which a split, its end or a number read the other way can have left a book
    /// of `series` in, by id. None in a library where no title stands under two
    /// names.
    pub(super) fn beside(&self, series: &str) -> Vec<i64> {
        let mut ids: Vec<i64> = [Some(series), title_of_run(series)]
            .into_iter()
            .flatten()
            .filter_map(|title| self.rows.get(title))
            .flatten()
            .filter(|(_, name)| self.of_one_title(name, series))
            .map(|&(id, _)| id)
            .collect();
        ids.sort_unstable();
        ids.dedup();
        ids
    }
}

/// Every series row and its name, by id.
fn series_rows(conn: &Connection) -> Result<Vec<(i64, String)>, String> {
    conn.prepare("SELECT id, sort_title FROM series ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the series: {e}"))
}

/// A work of a series row.
struct Book {
    /// An admin filed it in the row.
    filed: bool,
    /// Marked missing, so its series has not shown it since. The mark outlasts
    /// the files' return until this derive ends.
    missing: bool,
    /// Its number where a chapter can be placed in it by hand: a single
    /// volume.
    volume: Option<f64>,
    files: Vec<HeldFile>,
}

/// A file of any of a [`Book`]'s editions, by its place under a root that holds
/// it: once for each such root its path lies in.
struct HeldFile {
    root_id: i64,
    rel_path: String,
    /// The key of its edition.
    key: String,
    /// Whether that edition is the book's hub.
    hub: bool,
}

/// The books of the row `series_id`, by id, each with its files in page order.
fn books_of(conn: &Connection, roots: &[Root], series_id: i64) -> Result<Vec<Book>, String> {
    type Row = (i64, bool, bool, Option<f64>, i64, String, String, bool);
    let rows: Vec<Row> = conn
        .prepare_cached(
            "SELECT w.id, w.series_id_hand IS NOT NULL, w.missing_since IS NOT NULL,
                    CASE WHEN w.chapter_entry = 0 AND w.between_volume IS NULL
                              AND w.volume_end IS NULL
                         THEN COALESCE(w.volume_hand, w.volume) END,
                    r.root_id, m.path, e.key, e.key = w.hub
               FROM work w
               JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
               JOIN member_root r ON r.member_id = m.id
              WHERE w.series_id = ?1
              ORDER BY w.id, e.id, m.ordinal, r.root_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([series_id], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                    r.get(7)?,
                ))
            })?
            .collect()
        })
        .map_err(|e| format!("reading the books of series {series_id}: {e}"))?;
    let mut books: BTreeMap<i64, Book> = BTreeMap::new();
    for (work_id, filed, missing, volume, root_id, path, key, hub) in rows {
        let book = books.entry(work_id).or_insert(Book {
            filed,
            missing,
            volume,
            files: Vec::new(),
        });
        // A copy of the file at another path is in a root this path is not in.
        let rel_path = roots
            .iter()
            .find(|root| root.id == root_id)
            .and_then(|root| Path::new(&path).strip_prefix(&root.path).ok());
        if let Some(rel_path) = rel_path {
            book.files.push(HeldFile {
                root_id,
                rel_path: rel_path.to_string_lossy().into_owned(),
                key,
                hub,
            });
        }
    }
    Ok(books.into_values().collect())
}

/// Each of the runs `names` of `title` that any of `books` is in, in that order,
/// with how many are.
fn held_of<'r>(
    runs: &Runs,
    title: &str,
    names: impl Iterator<Item = &'r str>,
    books: &[Book],
) -> Vec<(&'r str, usize)> {
    let held: Vec<&str> = books
        .iter()
        .filter_map(|book| runs.series_of(book, title))
        .collect();
    names
        .map(|name| {
            let count = held.iter().filter(|series| **series == name).count();
            (name, count)
        })
        .filter(|&(_, count)| count > 0)
        .collect()
}

/// The run with the most books, the first on a tie.
fn most<'r>(held: impl IntoIterator<Item = (&'r str, usize)>) -> Option<(&'r str, usize)> {
    held.into_iter().min_by_key(|&(_, count)| Reverse(count))
}

/// Whether a person has edited the series `id`.
fn is_edited(conn: &Connection, id: i64) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM series
                         WHERE id = ?1 AND (custom_cover_sha256 IS NOT NULL
                                            OR cover_work_id IS NOT NULL
                                            OR reading_hand IS NOT NULL))
             OR EXISTS (SELECT 1 FROM series_title WHERE series_id = ?1 AND hand = 1)
             OR EXISTS (SELECT 1 FROM reading_direction_series
                         WHERE target_id = ?1 AND direction IS NOT NULL)
             OR EXISTS (SELECT 1 FROM series_tag WHERE series_id = ?1)
             OR EXISTS (SELECT 1 FROM collection_item WHERE series_id = ?1)
             OR EXISTS (SELECT 1 FROM external_id WHERE series_id = ?1)
             OR EXISTS (SELECT 1 FROM credit WHERE series_id = ?1)",
        [id],
        |r| r.get(0),
    )
    .map_err(|e| format!("reading whether series {id} was edited: {e}"))
}

/// The series rows as [`carry`] finds them.
#[derive(Clone)]
struct Rows {
    /// The oldest of each name, the one [`super::series_id_of`] answers.
    by_name: BTreeMap<String, i64>,
    /// Those an admin filed a book in. Renamed, the book would be in a series
    /// nobody chose. And once [`of_issues`] has decided, those holding an issue,
    /// which go where it says.
    settled: HashSet<i64>,
}

impl Rows {
    fn read(conn: &Connection) -> Result<Self, String> {
        let mut by_name = BTreeMap::new();
        for (id, name) in series_rows(conn)? {
            by_name.entry(name).or_insert(id);
        }
        let settled = conn
            .prepare("SELECT DISTINCT series_id_hand FROM work WHERE series_id_hand IS NOT NULL")
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .map_err(|e| format!("reading the series an admin filed books in: {e}"))?;
        Ok(Self { by_name, settled })
    }

    /// Each renamed, by its id, its name and the new one, all at once: one can take the
    /// name another leaves.
    fn rename<'r>(&mut self, renames: impl Iterator<Item = (i64, &'r str, &'r str)>) {
        let renames: Vec<_> = renames.collect();
        for (_, from, _) in &renames {
            self.by_name.remove(*from);
        }
        for (id, _, to) in renames {
            self.by_name.insert(to.to_owned(), id);
        }
    }
}

/// A series row to rename.
struct Rename<'r> {
    id: i64,
    from: &'r str,
    to: &'r str,
}

/// What stands in series under the other spelling of its title, for [`Runs`].
///
/// A book an admin filed there under a title that keeps its number counts only where
/// the last derive dropped that: one can file it there with the number read as it
/// ever was.
fn respelled(conn: &Connection, roots: &[Root], runs: &Runs) -> Result<Respelled, String> {
    let mut found = BTreeSet::new();
    let others: BTreeSet<&str> = (runs.spelled.values())
        .map(|spelling| spelling.other.as_str())
        .collect();
    if others.is_empty() {
        return Ok(Respelled(found));
    }
    let failed = |e| format!("reading the books of titles spelled two ways: {e}");
    let mut files = conn
        .prepare(
            "SELECT f.path, w.series_id_hand IS NOT NULL
               FROM work w JOIN edition e ON e.work_id = w.id
               JOIN (SELECT edition_id, path FROM member
                     UNION ALL SELECT edition_id, path FROM spare) f ON f.edition_id = e.id
              WHERE w.series_id = ?1",
        )
        .map_err(failed)?;
    let mut as_derived: HashMap<i64, Shape> = HashMap::new();
    for (id, name) in series_rows(conn)? {
        let mut names = std::iter::once(name.as_str()).chain(titles_of_run(&name));
        if !names.any(|name| others.contains(name)) {
            continue;
        }
        let held: Vec<(String, bool)> = files
            .query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))
            .and_then(Iterator::collect)
            .map_err(failed)?;
        for (path, filed) in held {
            for root in roots {
                let Some(at) = rel_path(root, &path) else {
                    continue;
                };
                let Some(spelling) = runs.spelling_of(root.id, at) else {
                    continue;
                };
                if !is_named(&name, &spelling.other) {
                    continue;
                }
                if filed && numbered_title(at) == Some(&spelling.title) {
                    let shape = match as_derived.entry(root.id) {
                        Entry::Occupied(shape) => shape.into_mut(),
                        Entry::Vacant(shape) => shape.insert(shape_as_derived(conn, root)?),
                    };
                    if shape.reading_order(at).is_none() {
                        continue;
                    }
                }
                found.insert((spelling.title.clone(), spelling.other.clone()));
            }
        }
    }
    Ok(Respelled(found))
}

/// Rename the series rows whose books read another name of their title now: as
/// it splits, for the first time or again ([`to_runs`]), as it is read whole
/// under a row with a year ([`to_the_title`]), left by a split or by a rule that
/// named the series so, or as its number is read the other way ([`respelled_rows`]),
/// with a split or without. Chapters placed by hand in a book go where it does. No
/// row takes a name another has. Called before anything finds a row by its
/// name. Names only, so an early pass renames what the full derive would.
/// Writes nothing where no name moves.
///
/// # Errors
///
/// If the store refuses a read or a write.
pub(super) fn carry(conn: &Connection, roots: &[Root], runs: &mut Runs) -> Result<(), String> {
    runs.respelled = respelled(conn, roots, runs)?;
    let to_carry = to_carry(conn, roots, runs)?;
    if to_carry.is_empty() {
        return Ok(());
    }

    let failed = |e: rusqlite::Error| format!("renaming the series whose books moved: {e}");
    let tx = crate::Nested::open(conn, "carry_series").map_err(failed)?;
    for id in to_carry.remembering {
        tx.execute(
            "UPDATE series SET issue_name = sort_title WHERE id = ?1",
            [id],
        )
        .map_err(failed)?;
    }
    // No order of theirs matters, though one can take the name another leaves: nothing
    // looks a row up by its name before they are all renamed.
    for (id, from, to) in to_carry.renames {
        rename(&tx, id, &from, &to).map_err(failed)?;
    }
    for (sha256, series) in to_carry.placed {
        crate::chapter_placements::move_to(&tx, &sha256, &series)?;
    }
    tx.commit().map_err(failed)
}

/// Whether [`carry`] would write, for a reader that may not. Until the derive
/// that does, a series' row can stand under a name no file reads.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn waits_to_carry(
    conn: &Connection,
    roots: &[Root],
    runs: &mut Runs,
) -> Result<bool, String> {
    runs.respelled = respelled(conn, roots, runs)?;
    Ok(!to_carry(conn, roots, runs)?.is_empty())
}

/// What [`carry`] writes.
struct ToCarry {
    /// The rows to keep the name of ([`of_issues::to_remember`]).
    remembering: Vec<i64>,
    /// The rows to rename, by id, from one name to another.
    renames: Vec<(i64, String, String)>,
    /// Each hand placement to move, with the series it is to name.
    placed: Vec<(String, String)>,
}

impl ToCarry {
    fn is_empty(&self) -> bool {
        self.remembering.is_empty() && self.renames.is_empty() && self.placed.is_empty()
    }
}

fn to_carry(conn: &Connection, roots: &[Root], runs: &Runs) -> Result<ToCarry, String> {
    let read = Rows::read(conn)?;
    // First, for it alone says where a row holding an issue goes.
    let of_issues::Decided { holding, named } = of_issues::decide(conn, roots, runs, &read)?;
    let mut rows = read.clone();
    rows.rename(named.iter().map(|(id, from, to)| (*id, &**from, &**to)));
    rows.settled.extend(&holding);
    let mut spelled = respelled_rows(conn, roots, runs, &rows)?;
    // The rows named as runs that no file reads, by title.
    let mut unread: BTreeMap<&str, Vec<(&str, i64)>> = BTreeMap::new();
    for (name, &id) in &rows.by_name {
        if let Some(title) = title_of_run(name)
            && !runs.titles_read().contains(name)
        {
            unread.entry(title).or_default().push((name, id));
        }
    }
    let mut renames: Vec<Rename<'_>> = Vec::new();
    for (title, names) in runs.split() {
        let mut offered = unread.get(title.as_str()).cloned().unwrap_or_default();
        let of_title = spelled.remove(title.as_str()).unwrap_or_default();
        offered.extend(of_title.iter().map(|row| (row.name, row.id)));
        renames.extend(to_runs(conn, roots, runs, &rows, title, names, &offered)?);
    }
    for (&title, unread) in &unread {
        // A title that splits can still be read, by a directory with no year.
        if runs.titles_read().contains(title)
            && !runs.split().contains_key(title)
            && !rows.by_name.contains_key(title)
        {
            renames.extend(to_the_title(conn, roots, runs, &rows, title, unread)?);
        }
    }
    for (title, of_title) in spelled {
        let is_taken =
            |name| rows.by_name.contains_key(name) || renames.iter().any(|r| r.to == name);
        let most = of_title
            .iter()
            .min_by_key(|row| (Reverse(row.books), row.id));
        if let Some(&SpelledRow { name, id, .. }) = most
            && !is_taken(title)
        {
            renames.push(Rename {
                id,
                from: name,
                to: title,
            });
        }
    }
    // Not those of issues, which have no volume for a chapter to be in: a placement
    // names the series they were volumes of, and holds once they are again. By the names
    // as `read`, for a placement names a series as the last derive left it.
    let placed = placed_after(conn, roots, runs, &read, &renames)?;
    // Again after any rename, as a row can want a name that one has just left. And one that
    // was to go to a run can have been left without it, if another row took the name: only
    // the name it had can bring its edits back, and that is forgotten as this derive ends.
    let mut of_issues: BTreeMap<i64, (String, String)> = (named.into_iter())
        .map(|(id, from, to)| (id, (from, to)))
        .collect();
    if !(renames.is_empty() && of_issues.is_empty()) {
        let mut after = Rows {
            settled: read.settled.clone(),
            ..rows.clone()
        };
        after.rename(renames.iter().map(|r| (r.id, r.from, r.to)));
        for (id, from, to) in of_issues::decide(conn, roots, runs, &after)?.named {
            of_issues.entry(id).or_insert((from, String::new())).1 = to;
        }
    }
    let of_runs = (renames.iter()).map(|r| (r.id, r.from.to_owned(), r.to.to_owned()));
    let of_issues = (of_issues.into_iter())
        .filter(|(_, (from, to))| from != to)
        .map(|(id, (from, to))| (id, from, to));
    Ok(ToCarry {
        remembering: of_issues::to_remember(conn, runs)?,
        renames: of_runs.chain(of_issues).collect(),
        placed,
    })
}

/// A series row every book of which reads the other spelling of its name now.
struct SpelledRow<'r> {
    name: &'r str,
    id: i64,
    books: usize,
}

/// The rows to go to the other spelling of their name, by the title their books
/// read now. None that shows a book of any other title, whose edits would go with
/// it, and none that is settled ([`Rows::settled`]).
fn respelled_rows<'r>(
    conn: &Connection,
    roots: &[Root],
    runs: &'r Runs,
    rows: &'r Rows,
) -> Result<BTreeMap<&'r str, Vec<SpelledRow<'r>>>, String> {
    let mut found: BTreeMap<&str, Vec<SpelledRow<'_>>> = BTreeMap::new();
    let others: BTreeSet<&str> = (runs.respelled.0.iter())
        .map(|(_, other)| other.as_str())
        .collect();
    for (name, &id) in &rows.by_name {
        if rows.settled.contains(&id) || !others.iter().any(|other| is_named(name, other)) {
            continue;
        }
        let mut titles = BTreeSet::new();
        let mut books = 0;
        for book in books_of(conn, roots, id)? {
            match runs.said_by(&book, name) {
                Said::Respelled { title, .. } => {
                    titles.insert(Some(title));
                    books += 1;
                }
                Said::Another => {
                    titles.insert(None);
                }
                Said::Nothing => {}
            }
        }
        if let (Some(Some(title)), 1) = (titles.first(), titles.len()) {
            let of_title = found.entry(title).or_default();
            of_title.push(SpelledRow { name, id, books });
        }
    }
    Ok(found)
}

/// The rows the runs `names` of `title` take, none that has one, as edits are
/// never merged. One of `unread`, the rows named as the title's runs that no
/// file reads and those of its other spelling, can go to the run most of its
/// books are in: its first year or its number moved. The title's own goes to
/// the run most of its books are in, of those no row of `unread` holds more of,
/// unless more of its books still read the title.
fn to_runs<'r>(
    conn: &Connection,
    roots: &[Root],
    runs: &'r Runs,
    rows: &'r Rows,
    title: &'r str,
    names: &'r [String],
    unread: &[(&'r str, i64)],
) -> Result<Vec<Rename<'r>>, String> {
    let mut rowless: Vec<&str> = names
        .iter()
        .map(String::as_str)
        .filter(|name| !rows.by_name.contains_key(*name))
        .collect();
    let mut renames = Vec::new();
    if rowless.is_empty() {
        return Ok(renames);
    }
    let mut offered: Vec<(&str, usize, &str, i64)> = Vec::new();
    for &(name, id) in unread {
        if rows.settled.contains(&id) {
            continue;
        }
        let books = books_of(conn, roots, id)?;
        let held = held_of(runs, title, names.iter().map(String::as_str), &books);
        if let Some((run, count)) = most(held) {
            offered.push((run, count, name, id));
        }
    }
    if let Some(&id) = rows.by_name.get(title)
        && !rows.settled.contains(&id)
    {
        let books = books_of(conn, roots, id)?;
        let stays = |book: &&Book| runs.series_of(book, title) == Some(title);
        let staying = books.iter().filter(stays).count();
        let mut held = held_of(runs, title, rowless.iter().copied(), &books);
        held.retain(|&(run, count)| {
            let mut others = offered.iter().filter(|(to, ..)| *to == run);
            others.all(|&(_, theirs, ..)| theirs <= count)
        });
        if let Some((run, count)) = most(held)
            && count >= staying
        {
            rowless.retain(|name| *name != run);
            renames.push(Rename {
                id,
                from: title,
                to: run,
            });
        }
    }
    for run in rowless {
        let most = offered
            .iter()
            .filter(|(to, ..)| *to == run)
            .min_by_key(|&&(_, count, _, id)| (Reverse(count), id));
        if let Some(&(_, _, from, id)) = most {
            renames.push(Rename { id, from, to: run });
        }
    }
    Ok(renames)
}

/// The row of `unread`, those named as runs of `title` that no file reads,
/// that takes the title back: one a person edited before one nobody did, then
/// the one with the most books of the title, then the oldest. One with no book
/// of it is passed over: its edits would land on another run's books.
fn to_the_title<'r>(
    conn: &Connection,
    roots: &[Root],
    runs: &Runs,
    rows: &Rows,
    title: &'r str,
    unread: &[(&'r str, i64)],
) -> Result<Option<Rename<'r>>, String> {
    let mut offered = Vec::new();
    for &(name, id) in unread {
        if rows.settled.contains(&id) {
            continue;
        }
        let books = books_of(conn, roots, id)?;
        let of_title = |book: &&Book| book.files.iter().any(|f| runs.reads(f) == Some(title));
        let count = books.iter().filter(of_title).count();
        if count > 0 {
            offered.push((!is_edited(conn, id)?, Reverse(count), id, name));
        }
    }
    Ok(offered.into_iter().min().map(|(_, _, id, from)| Rename {
        id,
        from,
        to: title,
    }))
}

/// Each hand placement to move, as its chapter's digest and the series it is
/// to name: that of the book standing at its volume, read before the
/// `renames`. One whose volume no book has, as where that is an issue now, or
/// whose book says nothing, as a missing one whose files are not back, goes where
/// its row does.
fn placed_after(
    conn: &Connection,
    roots: &[Root],
    runs: &Runs,
    rows: &Rows,
    renames: &[Rename<'_>],
) -> Result<Vec<(String, String)>, String> {
    // A book can leave a run that keeps its name, so every run of a title that
    // splits is asked. Under a title read whole a year is a series' own name
    // while a file reads it.
    let of_a_run = |series: &str| {
        let title = title_of_run(series)?;
        let read = |name: &str| runs.titles_read().contains(name);
        let asked = runs.split().contains_key(title) || (read(title) && !read(series));
        asked.then(|| title.to_owned())
    };
    let mut held: HashMap<i64, Vec<Book>> = HashMap::new();
    let mut moved = Vec::new();
    for (sha256, placement) in crate::chapter_placements::read_all(conn)? {
        let series = placement.series_title;
        let title = if runs.split().contains_key(&series) {
            Some(series.clone())
        } else {
            of_a_run(&series)
        };
        if title.is_none() && !runs.respelled.names(&series) {
            continue;
        }
        let Some(&id) = rows.by_name.get(&series) else {
            continue;
        };
        let books = match held.entry(id) {
            Entry::Occupied(books) => books.into_mut(),
            Entry::Vacant(books) => books.insert(books_of(conn, roots, id)?),
        };
        // The chapter is in the book shown at its volume. A missing one there is
        // asked where no other stands, for its files can be back.
        let at_volume = |missing: bool| {
            let mut books = books.iter().filter(|book| book.missing == missing);
            books.find(|book| book.volume == Some(placement.volume))
        };
        let book = at_volume(false)
            .or_else(|| at_volume(true))
            .filter(|book| !runs.lost_its_volume(book));
        let to = if book.is_some_and(|book| book.filed) {
            series.as_str()
        } else {
            let respelled = |book| match runs.said_by(book, &series) {
                Said::Respelled { series, .. } => Some(series),
                Said::Another | Said::Nothing => None,
            };
            let of_title = |book| runs.series_of(book, title.as_deref()?);
            book.and_then(|book| respelled(book).or_else(|| of_title(book)))
                .or_else(|| renames.iter().find(|r| r.id == id).map(|r| r.to))
                .unwrap_or(&series)
        };
        if to != series {
            moved.push((sha256, to.to_owned()));
        }
    }
    Ok(moved)
}

/// The series row `id` named `to`, and its title `from` with it unless a person
/// typed that. Where the row holds `to` among its titles already, `from` goes:
/// the store refuses a row the same title twice.
fn rename(conn: &Connection, id: i64, from: &str, to: &str) -> rusqlite::Result<()> {
    conn.execute(
        "UPDATE series SET sort_title = ?2 WHERE id = ?1",
        rusqlite::params![id, to],
    )?;
    conn.execute(
        "UPDATE OR IGNORE series_title SET title = ?3
          WHERE series_id = ?1 AND title = ?2 AND hand = 0",
        rusqlite::params![id, from, to],
    )?;
    conn.execute(
        "DELETE FROM series_title WHERE series_id = ?1 AND title = ?2 AND hand = 0",
        rusqlite::params![id, from],
    )?;
    Ok(())
}

#[cfg(test)]
pub(in crate::derive) mod tests;
