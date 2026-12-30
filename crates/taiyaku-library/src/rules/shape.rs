//! Which directories of a root hold a series, read from its scan entries
//! (`docs/superpowers/specs/2026-12-02-books-with-no-series-design.md`,
//! "The rule").
//!
//! A directory holding several books, or numbered books, is a series
//! directory, and its books are in a series named after it. A directory
//! holding exactly one unnumbered book is that book's own directory, and the
//! book stands alone. A directory holding only directories, and a root, are
//! never series directories. A directory below a root's top named as a volume
//! or a range belongs to the series above it, so what it holds counts towards
//! the directory holding it ([`holding_dir`]). At a root's top no series is
//! above it, so a directory there holds its own books whatever its name reads.
//!
//! **A book** is a readable book file the scan admits (one whose format
//! [`Format::is_readable`]), a directory of page images, or a directory whose
//! name reads a volume. A PDF is a book in a build that reads PDFs. A loose
//! image or sidecar does not count: a PDF in a build that reads none, a
//! fixed-layout EPUB or an unknown file is no book, so it leaves a one-shot's
//! directory the book's own, and it makes no container of the directory of
//! images it sits in. A directory with a directory or a readable file beneath
//! it is a container and counts nothing, unless its name reads a volume.
//!
//! **Numbered** means the name reads a volume
//! ([`taiyaku_read::volume_number_marked`]) or a chapter
//! ([`taiyaku_read::chapter_number`]). The chapter counts so that every
//! chapters directory stays a series and no manga series comes apart.
//!
//! A shape also knows which directories hold a `mangas` directory, so the
//! `thumbnails` beside it is read as Titletree's ([`super::titletree`]).
//!
//! **A reading-order number** opens a book's name to say where the book comes
//! in its directory, `03. ` or `01.05 `, and is no part of its series
//! (`docs/superpowers/specs/2026-12-22-comics-runs-design.md`, "Rule 1"). A
//! title can open with a number too, so a shape tells them apart by the books
//! of the one directory: a number that starts with a zero and a digit is a
//! reading order's, and so is any other where the books carry different
//! numbers, unless two books of one title carry it, as `100 Bullets v01` and
//! `v02` do: another range end, chapter or part is another book too, and a
//! copy is not. A number before a dash, `01 - Foo`, is none, since dropping it
//! would leave the dash to open the series.
//!
//! What a shape knows of comic issues is in [`issues`], and an engine asks for
//! it only where the rule for them is on.
//!
//! Like [`super::Engine`], a shape is read from the facts a scan already
//! wrote and never from the disk, so a rule edit re-derives from the store
//! alone.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::sync::LazyLock;

use regex::Regex;
use taiyaku_read::Format;

use super::titletree::{MANGAS, dirs_holding};
use super::{SEEDED_RULE_FOUR_PATTERN, captured_series};
use crate::scan::Root;
pub use issues::Issue;
use issues::Issues;

mod issues;

/// The series directories of one root, by `rel_path`, the directories holding
/// a `mangas` directory, and the books a reading order numbers.
///
/// [`Shape::default`] holds none, so under it every entry is lone and no
/// number is a reading order's.
#[derive(Debug, Default)]
pub struct Shape {
    series_dirs: BTreeSet<String>,
    /// Each directory, by `rel_path`, that an entry's names show holds one
    /// named exactly `mangas`, from any entry at or below it: a paused root's
    /// frozen entries may lack the directory's own row.
    mangas_holders: BTreeSet<String>,
    /// Each book, by `rel_path`, whose name opens with a reading-order number,
    /// and how many bytes the number and its separator take.
    reading_order: BTreeMap<String, usize>,
    issues: Issues,
}

impl Shape {
    /// The shape that scan entries of one root make, given as `(rel_path,
    /// format token, pages)` in any order, all of the root's or some of them,
    /// beside `nested`, the `rel_path` of each other root in it ([`roots_within`]).
    ///
    /// A directory's `pages` is the walk's recursive total, so every directory
    /// above a directory of images has pages too; only a directory or a
    /// readable file beneath it tells a container apart, so a directory with
    /// pages is counted once every entry has been seen.
    #[must_use]
    pub fn of<'a>(
        entries: impl IntoIterator<Item = (&'a str, Option<&'a str>, Option<u32>)>,
        nested: &[String],
    ) -> Self {
        let mut books = Vec::new();
        let mut containers: HashSet<&'a str> = HashSet::new();
        let mut with_pages = Vec::new();
        let mut mangas_holders: HashSet<&'a str> = HashSet::new();
        for (rel_path, format, pages) in entries {
            mangas_holders.extend(dirs_holding(rel_path, MANGAS));
            let format = format.and_then(Format::from_token);
            // A sidecar beside page images leaves them a directory of images;
            // `is_readable` answers yes for a directory, read as pages.
            if format.is_some_and(Format::is_readable) {
                let mut at = rel_path;
                while !at.is_empty() {
                    at = parent(at);
                    // Every directory above `at` went in with it.
                    if !containers.insert(at) {
                        break;
                    }
                }
            }
            match format {
                Some(Format::Dir) if reads_a_volume(name(rel_path)) => books.push(rel_path),
                // One holding another root's directory is no book: that root
                // scans what is beneath, so its pages are a walk's from before
                // it, and derive makes it no member. One named as a volume
                // above still counts, as derive keeps it a member (O246).
                Some(Format::Dir) => {
                    if pages.is_some_and(|pages| pages > 0) && !holds_a_root(nested, rel_path) {
                        with_pages.push(rel_path);
                    }
                }
                Some(format) if format.is_readable() => books.push(rel_path),
                _ => {}
            }
        }
        books.extend(
            with_pages
                .into_iter()
                .filter(|dir| !containers.contains(dir)),
        );
        Self {
            mangas_holders: mangas_holders.into_iter().map(str::to_owned).collect(),
            ..Self::of_books(&books)
        }
    }

    /// The shape `books` make, each by its `rel_path`, for paths known to be a
    /// book's whether or not a scan still finds them. No directory is known to
    /// hold a `mangas` one.
    pub(crate) fn of_books(books: &[&str]) -> Self {
        let mut held: HashMap<&str, Held> = HashMap::new();
        for book in books {
            count(&mut held, book);
        }
        let series_dirs = held
            .into_iter()
            .filter(|(_, held)| held.books > 1 || held.numbered)
            .map(|(dir, _)| dir.to_owned())
            .collect();
        let reading_order = reading_orders(books);
        Self {
            issues: Issues::of(books, &reading_order, &series_dirs),
            series_dirs,
            mangas_holders: BTreeSet::new(),
            reading_order,
        }
    }

    /// The shape of root `root_id`, from every `scan_entry` row it has. For
    /// tests alone: a derive reads a paused root's shape from the entries it
    /// passes (O320), so a caller that must agree with it asks the derive.
    ///
    /// # Errors
    ///
    /// Returns a message naming the root if the roots or its entries cannot be
    /// read.
    #[cfg(test)]
    pub(crate) fn read(conn: &rusqlite::Connection, root_id: i64) -> Result<Self, String> {
        let roots = crate::scan::roots(conn)?;
        let nested = roots
            .iter()
            .find(|root| root.id == root_id)
            .map_or_else(Vec::new, |root| roots_within(&roots, root));
        let rows: Vec<(String, Option<String>, Option<u32>)> = conn
            .prepare("SELECT rel_path, format, pages FROM scan_entry WHERE root_id = ?1")
            .and_then(|mut stmt| {
                stmt.query_map([root_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .map_err(|e| format!("reading the scan entries of root {root_id}: {e}"))?;
        Ok(Self::of(
            rows.iter()
                .map(|(rel_path, format, pages)| (rel_path.as_str(), format.as_deref(), *pages)),
            &nested,
        ))
    }

    /// Whether an entry this shape was read from is `<dir>/mangas` (`mangas`
    /// where `dir` is `""`) or lies beneath it: whether `dir` holds
    /// Titletree's layout, so the `thumbnails` beside it is the layout's.
    #[must_use]
    pub fn holds_mangas(&self, dir: &str) -> bool {
        self.mangas_holders.contains(dir)
    }

    /// The name of the series directory holding `rel_path`, or `None` where
    /// the directory holding it is no series directory: the book's own, one
    /// holding only directories, or the root.
    #[must_use]
    pub fn series_of(&self, rel_path: &str) -> Option<&str> {
        self.series_dirs
            .get(holding_dir(rel_path))
            .map(|dir| name(dir))
    }

    /// How many bytes to drop from the front of `rel_path`'s name to leave out
    /// its reading-order number and the separator after it, or `None` where
    /// the name opens with no such number.
    #[must_use]
    pub fn reading_order(&self, rel_path: &str) -> Option<usize> {
        self.reading_order.get(rel_path).copied()
    }

    /// The comic issue `rel_path` is.
    #[must_use]
    pub fn issue(&self, rel_path: &str) -> Option<&Issue> {
        self.issues.books.get(rel_path)
    }

    /// Whether the `vN` in `rel_path`'s name is a run's number and no volume,
    /// whether or not it reads as an issue: `Fantastic Four v3 Annual 1999`
    /// beside issues of that run.
    #[must_use]
    pub fn volume_is_a_runs(&self, rel_path: &str) -> bool {
        self.issues.runs.contains(rel_path)
    }

    /// The series of a book with no volume at `rel_path` where issues are read,
    /// or `None` where that is [`Shape::series_of`]'s answer.
    #[must_use]
    pub fn issue_series(&self, rel_path: &str) -> Option<&str> {
        let series = self.issues.series.get(parent(rel_path))?;
        Some(series.as_str())
    }

    /// Where `rel_path` comes in its directory by the number its name opens
    /// with, if the directory holds issues and more than half its books carry
    /// one.
    #[must_use]
    pub fn reading_place(&self, rel_path: &str) -> Option<f64> {
        self.issues.places.get(rel_path).copied()
    }

    /// Whether `rel_path` stands in a directory that holds an issue.
    pub(super) fn is_beside_issues(&self, rel_path: &str) -> bool {
        self.issues.dirs.contains(parent(rel_path))
    }
}

/// The directory holding `rel_path`: its parent, then up past every directory
/// below a root's top whose name reads a volume, since a volume or a range
/// directory belongs to the series above it. A root is no series, so nothing
/// is above a top directory to belong to: one named `Berserk v01-03` is the
/// series of the volumes it holds. `""` at the root.
#[must_use]
pub fn holding_dir(rel_path: &str) -> &str {
    climb(parent(rel_path))
}

/// The directory the books in `dir` are held by, as [`holding_dir`] says.
fn climb(mut dir: &str) -> &str {
    while !parent(dir).is_empty() && reads_a_volume(name(dir)) {
        dir = parent(dir);
    }
    dir
}

/// The directory a series-less entry's captured title is scoped by: the one
/// above [`holding_dir`], `""` above a root's top directory.
///
/// Two translations of one book sit in directories of their own under one
/// directory, so a title rule still groups them, while equal titles under two
/// different directories stay apart.
#[must_use]
pub fn standalone_scope(rel_path: &str) -> &str {
    parent(holding_dir(rel_path))
}

/// The `rel_path` under `root` of every other root inside it, whose files
/// that root scans (overlapping-libraries spec §4).
#[must_use]
pub fn roots_within(roots: &[Root], root: &Root) -> Vec<String> {
    roots
        .iter()
        .filter_map(|other| other.path.strip_prefix(&root.path).ok())
        .map(|rel| rel.to_string_lossy().into_owned())
        .filter(|rel| !rel.is_empty())
        .collect()
}

/// Whether one of `within` ([`roots_within`]) is `rel_path` or beneath it.
#[must_use]
pub fn holds_a_root(within: &[String], rel_path: &str) -> bool {
    within.iter().any(|inner| {
        rel_path.is_empty()
            || inner
                .strip_prefix(rel_path)
                .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
    })
}

/// What one directory holds, as far as being a series directory goes.
#[derive(Default)]
struct Held {
    books: usize,
    numbered: bool,
}

/// Count `book` towards the directory holding it.
fn count<'a>(held: &mut HashMap<&'a str, Held>, book: &'a str) {
    let dir = holding_dir(book);
    // A root is a library's top, never a series, whatever it holds.
    if dir.is_empty() {
        return;
    }
    let held = held.entry(dir).or_default();
    held.books += 1;
    held.numbered |= numbered(name(book));
}

/// A number, an optional `.`, then spaces with the rest of the name after
/// them, which no dash opens.
static LEADING_NUMBER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(?<dropped>(?<number>\d+(\.\d+)?)\.? +)[^ \-–—]").expect("a valid pattern")
});

/// Seeded rule 4, to read a title as the rule would with no number before it.
static RULE_FOUR: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(SEEDED_RULE_FOUR_PATTERN).expect("a valid pattern"));

/// The number a book's name opens with, a reading order's or its title's own.
struct Leading<'a> {
    number: &'a str,
    /// The bytes the number and its separator take.
    len: usize,
    /// Whether the separator is a dot and a space.
    dotted: bool,
    /// The title after them, where [`RULE_FOUR`] reads one.
    title: Option<&'a str>,
}

impl<'a> Leading<'a> {
    fn of(name: &'a str) -> Option<Self> {
        let caps = LEADING_NUMBER.captures(name)?;
        let len = caps.name("dropped")?.len();
        let number = caps.name("number")?.as_str();
        Some(Self {
            number,
            len,
            dotted: name[number.len()..].starts_with('.'),
            title: RULE_FOUR
                .captures(&name[len..])
                .as_ref()
                .and_then(captured_series),
        })
    }

    /// Whether a zero stands before the number's next digit, which a title's
    /// own number is taken never to have, whatever stands beside the book.
    fn zero_padded(&self) -> bool {
        self.number
            .strip_prefix('0')
            .is_some_and(|rest| rest.starts_with(char::is_numeric))
    }
}

/// The number `rel_path`'s name opens with and the separator after it, a reading
/// order's or its title's own.
pub(super) fn leading_number(rel_path: &str) -> Option<&str> {
    let name = name(rel_path);
    name.get(..Leading::of(name)?.len)
}

/// The series seeded rule 4 captures from a name that opens with a number, that
/// number with it.
pub(crate) fn numbered_title(rel_path: &str) -> Option<&str> {
    leading_number(rel_path)?;
    captured_series(&RULE_FOUR.captures(name(rel_path))?)
}

/// The volume, its range's end, the chapter and the part a name reads, as bits
/// to be hashed. Two books of one title alike in all four are copies.
type Numbering = [Option<u64>; 4];

fn numbering(name: &str) -> Numbering {
    [
        taiyaku_read::volume_number_marked(name),
        taiyaku_read::volume_range_marked(name).map(|(_, last)| last),
        taiyaku_read::chapter_number(name),
        taiyaku_read::part_number(name),
    ]
    .map(|number| number.map(f64::to_bits))
}

/// Which of `books` a reading order numbers, as [`Shape::reading_order`]
/// answers it: the module doc's rule, each directory's books read apart from
/// every other's.
fn reading_orders(books: &[&str]) -> BTreeMap<String, usize> {
    let leading: Vec<_> = books
        .iter()
        .filter_map(|book| Some((*book, Leading::of(name(book))?)))
        .collect();
    let mut numbers: HashMap<&str, HashSet<&str>> = HashMap::new();
    let mut numberings: HashMap<(&str, &str, &str), HashSet<Numbering>> = HashMap::new();
    for (book, Leading { number, title, .. }) in &leading {
        let dir = parent(book);
        numbers.entry(dir).or_default().insert(number);
        if let Some(title) = title {
            numberings
                .entry((dir, number, title))
                .or_default()
                .insert(numbering(name(book)));
        }
    }
    leading
        .iter()
        .filter(|(book, leading)| {
            let dir = parent(book);
            let is_the_titles = leading
                .title
                .and_then(|title| numberings.get(&(dir, leading.number, title)))
                .is_some_and(|numberings| numberings.len() > 1);
            leading.zero_padded() || (numbers[dir].len() > 1 && !is_the_titles)
        })
        .map(|(book, leading)| ((*book).to_owned(), leading.len))
        .collect()
}

fn numbered(name: &str) -> bool {
    reads_a_volume(name) || taiyaku_read::chapter_number(name).is_some()
}

fn reads_a_volume(name: &str) -> bool {
    taiyaku_read::volume_number_marked(name).is_some()
}

/// The directory `rel_path` sits in, `""` at the top of the root: a scan
/// writes every `rel_path` with `/` between its names.
fn parent(rel_path: &str) -> &str {
    rel_path.rsplit_once('/').map_or("", |(parent, _)| parent)
}

/// The last name in `rel_path`.
fn name(rel_path: &str) -> &str {
    rel_path.rsplit_once('/').map_or(rel_path, |(_, name)| name)
}

#[cfg(test)]
mod tests;
