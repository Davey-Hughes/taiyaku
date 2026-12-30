//! Which books of a root are comic issues, and what only the directory
//! around one can say of it
//! (`docs/superpowers/specs/2026-12-25-comics-issues-design.md`).
//!
//! [`read_issue_name`] reads one name. Here a doubtful number is settled by a
//! certain one of its title in the same directory, and words after a `vN` by
//! another file that shares them. The numbers a directory's names open with
//! are told from titles, as in `100 Bullets`, and so is a run's `vN` from a
//! volume.
//!
//! A directory of issues named as a volume is a series of its own, where any
//! other belongs to the series above it. A root with no issue has nothing
//! here, so its books are read as if there were no such rule.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt;

use taiyaku_read::{
    Certainty, IssueName, IssueNumber, RunName, directory_title, is_bare_volume, read_issue_name,
    read_run_name,
};

use super::{Leading, climb, name, parent, reads_a_volume};

/// A comic issue, as its name gives it, and written as its title shows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Issue {
    pub title: String,
    pub number: IssueNumber,
    pub subtitle: Option<String>,
}

impl fmt::Display for Issue {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} #{}", self.title, self.number.as_str())?;
        match &self.subtitle {
            Some(subtitle) => write!(f, " - {subtitle}"),
            None => Ok(()),
        }
    }
}

/// What [`super::Shape`] knows of its root's issues.
#[derive(Debug, Default)]
pub(super) struct Issues {
    /// Each issue, by `rel_path`.
    pub(super) books: BTreeMap<String, Issue>,
    /// Each book, by `rel_path`, whose `vN` is a run's number.
    pub(super) runs: BTreeSet<String>,
    /// The reading-order number of each book that has a place in one.
    pub(super) places: BTreeMap<String, f64>,
    /// The directories that hold an issue themselves.
    pub(super) dirs: BTreeSet<String>,
    /// The series of the books in a directory, where the issues around it give
    /// another than [`super::Shape::series_of`] does.
    pub(super) series: BTreeMap<String, String>,
}

impl Issues {
    /// What `books` say, beside the `reading_order` and the `series_dirs` the
    /// shape read from the same ones.
    pub(super) fn of(
        books: &[&str],
        reading_order: &BTreeMap<String, usize>,
        series_dirs: &BTreeSet<String>,
    ) -> Self {
        let mut by_dir: BTreeMap<&str, BTreeSet<&str>> = BTreeMap::new();
        for book in books {
            by_dir.entry(parent(book)).or_default().insert(book);
        }
        let mut found = Self::default();
        let mut numbers = HashMap::new();
        for (dir, books) in &by_dir {
            let held = found.add(&read(books, reading_order));
            if !held.is_empty() {
                found.dirs.insert((*dir).to_owned());
                numbers.insert(*dir, held);
            }
        }
        if numbers.is_empty() {
            return found;
        }
        let tree = Tree::of(numbers);
        for dir in by_dir.keys() {
            let before = series_dirs.get(climb(dir)).map(|dir| name(dir));
            if let Some(series) = tree.series(dir, series_dirs)
                && before != Some(series.as_str())
            {
                found.series.insert((*dir).to_owned(), series);
            }
        }
        found
    }

    /// Settles one directory's names and answers its issues' numbers, none
    /// where it holds no issue.
    fn add(&mut self, names: &[Name]) -> HashSet<IssueNumber> {
        let read = || names.iter().filter_map(|n| Some((n, n.issue.as_ref()?)));
        let mut certain: HashSet<String> = HashSet::new();
        let mut same_words: HashMap<String, HashSet<&IssueNumber>> = HashMap::new();
        for (_, issue) in read() {
            match issue.certainty {
                Certainty::Certain => {
                    certain.insert(key(&issue.title));
                }
                Certainty::BesideItsWords => {
                    let numbers = same_words.entry(key(&issue.title)).or_default();
                    numbers.insert(&issue.number);
                }
                Certainty::BesideACertainOne => {}
            }
        }
        let settled = |issue: &IssueName| match issue.certainty {
            Certainty::Certain => true,
            Certainty::BesideACertainOne => certain.contains(&key(&issue.title)),
            Certainty::BesideItsWords => same_words[&key(&issue.title)].len() > 1,
        };
        let issues: Vec<_> = read().filter(|(_, issue)| settled(issue)).collect();
        if issues.is_empty() {
            return HashSet::new();
        }
        for (name, issue) in &issues {
            let issue = Issue {
                title: issue.title.clone(),
                number: issue.number.clone(),
                subtitle: issue.subtitle.clone(),
            };
            self.books.insert(name.book.to_owned(), issue);
        }
        self.add_runs(names);
        let places = || names.iter().filter_map(|n| Some((n.book, n.place?)));
        if places().count() * 2 > names.len() {
            self.places
                .extend(places().map(|(book, place)| (book.to_owned(), place)));
        }
        issues
            .iter()
            .map(|(_, issue)| issue.number.clone())
            .collect()
    }

    /// Marks the books of a directory of issues whose `vN` is a run's: an
    /// issue's, and that of any file whose title and `vN` an issue has too, or
    /// two extras of a run do.
    ///
    /// Two files that share a `vN` prove no run by themselves. A manga's volume
    /// can be there twice, beside a loose chapter that reads as an issue.
    fn add_runs(&mut self, names: &[Name]) {
        let shared = |run: &RunName| (key(&run.title), run.volume.clone());
        let mut runs = HashSet::new();
        let mut extras: HashMap<_, HashSet<&str>> = HashMap::new();
        for name in names {
            let Some(run) = &name.run else { continue };
            if self.books.contains_key(name.book) {
                runs.insert(shared(run));
            } else if run.extra {
                extras.entry(shared(run)).or_default().insert(&run.rest);
            }
        }
        runs.extend(
            (extras.into_iter()).filter_map(|(run, rests)| (rests.len() > 1).then_some(run)),
        );
        for name in names {
            let is_a_runs = (name.run.as_ref()).is_some_and(|run| runs.contains(&shared(run)))
                || (self.books.contains_key(name.book) && reads_a_volume(super::name(name.book)));
            if is_a_runs {
                self.runs.insert(name.book.to_owned());
            }
        }
    }
}

/// One book of a directory, its name read without its reading-order number.
struct Name<'a> {
    book: &'a str,
    /// The reading-order number, where the name opens with one.
    place: Option<f64>,
    issue: Option<IssueName>,
    run: Option<RunName>,
}

/// Reads the names of one directory's `books`.
///
/// A leading number is dropped where `reading_order` holds one, unless two
/// issues of one title open with it, as `100 Bullets 001` and `002` do, or no
/// title would be left. One that opens with a zero, or that a dot follows, is
/// otherwise no title's, whatever stands beside it.
fn read<'a>(books: &BTreeSet<&'a str>, reading_order: &BTreeMap<String, usize>) -> Vec<Name<'a>> {
    let numbered: Vec<_> = (books.iter())
        .filter_map(|book| {
            let leading = Leading::of(name(book))
                .filter(|leading| leading.dotted || reading_order.contains_key(*book))?;
            let rest = &name(book)[leading.len..];
            leaves_a_title(name(book), &leading).then_some((*book, leading, rest))
        })
        .collect();
    let mut issues: HashMap<_, HashSet<IssueNumber>> = HashMap::new();
    for (_, leading, rest) in &numbered {
        if let Some(issue) = read_issue_name(rest) {
            let numbers = issues.entry((leading.number, key(&issue.title)));
            numbers.or_default().insert(issue.number);
        }
    }
    let dropped: HashMap<&str, (&Leading, &str)> = (numbered.iter())
        .filter(|(_, leading, rest)| {
            let is_the_titles = read_issue_name(rest)
                .is_some_and(|issue| issues[&(leading.number, key(&issue.title))].len() > 1);
            leading.dotted || leading.zero_padded() || !is_the_titles
        })
        .map(|(book, leading, rest)| (*book, (leading, *rest)))
        .collect();
    (books.iter())
        .map(|book| {
            let (place, name) = match dropped.get(book) {
                Some((leading, rest)) => (place(leading.number), *rest),
                None => (None, name(book)),
            };
            Name {
                book,
                place,
                issue: read_issue_name(name),
                run: read_run_name(name),
            }
        })
        .collect()
}

/// Whether a title is left of `name` once its `leading` number is dropped, with
/// what stands in parentheses set aside.
fn leaves_a_title(name: &str, leading: &Leading) -> bool {
    let rest = &name[leading.len..];
    let title = directory_title(rest.rsplit_once('.').map_or(rest, |(stem, _)| stem));
    if title.is_empty() {
        return false;
    }
    match read_issue_name(name) {
        // The 52 of `52 001` is all the title there is.
        Some(issue) if issue.certainty != Certainty::BesideACertainOne => {
            issue.title.trim_end_matches('.') != leading.number
        }
        // `52 1` may be an issue of 52, and `11. 1602` is the book after `10.`.
        _ => leading.dotted || title.contains(char::is_alphabetic),
    }
}

/// A leading number as a place in the reading order, which a year never is.
fn place(number: &str) -> Option<f64> {
    let year = number.len() == 4 && (number.starts_with("19") || number.starts_with("20"));
    if year { None } else { number.parse().ok() }
}

/// Titles that differ only in case are one title.
fn key(title: &str) -> String {
    title.to_lowercase()
}

/// The directories of a root that holds issues.
struct Tree<'a> {
    /// The numbers of the issues each directory holds itself.
    numbers: HashMap<&'a str, HashSet<IssueNumber>>,
    /// The directories that hold an issue at any depth.
    above: HashSet<&'a str>,
    /// The volumes of a story, which stay in the series above them.
    volumes: HashSet<&'a str>,
}

impl<'a> Tree<'a> {
    fn of(numbers: HashMap<&'a str, HashSet<IssueNumber>>) -> Self {
        let mut above = HashSet::new();
        for dir in numbers.keys() {
            let mut at = *dir;
            // Every directory above `at` went in with it.
            while !at.is_empty() && above.insert(at) {
                at = parent(at);
            }
        }
        let mut tree = Self {
            numbers,
            above,
            volumes: HashSet::new(),
        };
        tree.volumes = tree.volumes_of_a_story();
        tree
    }

    /// The directories named as volumes of the title above them that hold
    /// issues and restart no number: `Naruto/Naruto v01` and `Naruto v02`,
    /// where the runs of a comic each start again.
    fn volumes_of_a_story(&self) -> HashSet<&'a str> {
        let mut by_story: HashMap<&str, Vec<&'a str>> = HashMap::new();
        for dir in self.numbers.keys() {
            let story = parent(dir);
            let title = |dir| key(&directory_title(&self.series_name(dir)));
            if !story.is_empty() && reads_a_volume(name(dir)) && title(dir) == title(story) {
                by_story.entry(story).or_default().push(dir);
            }
        }
        let restarts = |dirs: &[&str]| {
            let mut seen = HashSet::new();
            let mut numbers = dirs.iter().flat_map(|dir| &self.numbers[dir]);
            numbers.any(|number| !seen.insert(number))
        };
        (by_story.into_values())
            .filter(|dirs| dirs.len() > 1 && !restarts(dirs))
            .flatten()
            .collect()
    }

    /// The series of the books with no volume in `dir`, or `None` where they
    /// are in none.
    fn series(&self, dir: &str, series_dirs: &BTreeSet<String>) -> Option<String> {
        let mut at = dir;
        while !parent(at).is_empty() && reads_a_volume(name(at)) && !self.is_a_run(at) {
            at = parent(at);
        }
        let holds_a_series = series_dirs.contains(at) || self.numbers.contains_key(at);
        (!at.is_empty() && holds_a_series).then(|| self.series_name(at))
    }

    /// Whether `dir`, named as a volume, is a series of its own.
    fn is_a_run(&self, dir: &str) -> bool {
        self.numbers.contains_key(dir) && !self.volumes.contains(dir)
    }

    /// `dir`'s name, after the one above it where it says nothing alone.
    fn series_name(&self, dir: &str) -> String {
        let (own, above) = (name(dir), parent(dir));
        if !self.above.contains(above) {
            return own.to_owned();
        }
        let extras = ["one shots", "annuals", "specials"];
        if is_bare_volume(own) {
            format!("{} {own}", self.series_name(above))
        } else if extras.contains(&own.to_lowercase().as_str()) {
            format!("{} - {own}", self.series_name(above))
        } else {
            own.to_owned()
        }
    }
}
