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
//! `thumbnails` beside it is read as Tachidesk's ([`super::tachidesk`]).
//!
//! Like [`super::Engine`], a shape is read from the facts a scan already
//! wrote and never from the disk, so a rule edit re-derives from the store
//! alone.

use std::collections::{BTreeSet, HashMap, HashSet};

use taiyaku_read::Format;

use super::tachidesk::{MANGAS, dirs_holding};
use crate::scan::Root;

/// The series directories of one root, by `rel_path`, and the directories
/// holding a `mangas` directory.
///
/// [`Shape::default`] holds none, so under it every entry is lone.
#[derive(Debug, Default)]
pub struct Shape {
    series_dirs: BTreeSet<String>,
    /// Each directory, by `rel_path`, that an entry's names show holds one
    /// named exactly `mangas`, from any entry at or below it: a paused root's
    /// frozen entries may lack the directory's own row.
    mangas_holders: BTreeSet<String>,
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
        let mut held: HashMap<&'a str, Held> = HashMap::new();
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
                Some(Format::Dir) if reads_a_volume(name(rel_path)) => count(&mut held, rel_path),
                // One holding another root's directory is no book: that root
                // scans what is beneath, so its pages are a walk's from before
                // it, and derive makes it no member. One named as a volume
                // above still counts, as derive keeps it a member (O246).
                Some(Format::Dir) => {
                    if pages.is_some_and(|pages| pages > 0) && !holds_a_root(nested, rel_path) {
                        with_pages.push(rel_path);
                    }
                }
                Some(format) if format.is_readable() => count(&mut held, rel_path),
                _ => {}
            }
        }
        for dir in with_pages {
            if !containers.contains(dir) {
                count(&mut held, dir);
            }
        }
        let series_dirs = held
            .into_iter()
            .filter(|(_, held)| held.books > 1 || held.numbered)
            .map(|(dir, _)| dir.to_owned())
            .collect();
        Self {
            series_dirs,
            mangas_holders: mangas_holders.into_iter().map(str::to_owned).collect(),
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
    /// Tachidesk's layout, so the `thumbnails` beside it is the layout's.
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
}

/// The directory holding `rel_path`: its parent, then up past every directory
/// below a root's top whose name reads a volume, since a volume or a range
/// directory belongs to the series above it. A root is no series, so nothing
/// is above a top directory to belong to: one named `Berserk v01-03` is the
/// series of the volumes it holds. `""` at the root.
#[must_use]
pub fn holding_dir(rel_path: &str) -> &str {
    let mut dir = parent(rel_path);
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
