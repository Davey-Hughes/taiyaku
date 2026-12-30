//! Where a series row goes as its issues change series
//! (`docs/superpowers/specs/2026-12-25-comics-issues-design.md`).
//!
//! An issue is in its directory's series, and with the rule for issues off in the
//! one its name or a directory above gives. So turning the rule on parts a series
//! into its runs, and turning it off joins them. The row goes with most of its
//! books, as a split title's does ([`super::to_runs`]).
//!
//! **A row goes back to the series it had** as the rule returns. With the rule off
//! the books of several series are in one row, and which of them its edits were made
//! for cannot be read from the books. So the row keeps that name
//! (`series.issue_name`) from the derive that joins them to the one that parts them.

use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::Connection;

use super::{HeldFile, Rows, Runs, books_of, is_edited, parent_of, rel_path};
use crate::scan::Root;

/// What [`decide`] answers.
#[derive(Default)]
pub(super) struct Decided {
    /// Each row holding an issue, or a book that was one as the last derive ended.
    pub(super) holding: BTreeSet<i64>,
    /// Those to rename: the id, the name and the new one. No two are to one name.
    pub(super) named: Vec<(i64, String, String)>,
}

/// How many books or files of a row read each name now.
type Tallies<'r> = BTreeMap<&'r str, usize>;

/// What the store says of a row by its files alone.
#[derive(Default)]
struct Held<'r> {
    has_issue: bool,
    /// By name, its files that are there.
    read: Tallies<'r>,
    /// A file of it is gone, and reads no name.
    has_gone: bool,
    /// A book of it that stays, or a file that is gone, is in a root with no issue, as a
    /// manga's is.
    is_apart: bool,
    /// By name, the files no book of it opens: a hidden one, or one of another
    /// edition.
    behind: Tallies<'r>,
}

/// A row that asks for a name, or has one that another asks for.
struct Asking<'r> {
    id: i64,
    from: &'r str,
    is_edited: bool,
    /// Whether an edited row can take its name, and this one get what is left over: not
    /// where it has edits too, or a book an admin filed, or is a manga's
    /// ([`Held::is_apart`]).
    gives_way: bool,
    /// Whether the row that had its name before the rule was turned off can take it, a
    /// manga's too: its volumes go on to that row, but for files that are gone. So not
    /// where those are all it has, in a root with no issue.
    gives_back: bool,
    /// The names it asks for before its own, the best first.
    names: Vec<Wish<'r>>,
    /// How many of those and its own it has asked for.
    asked: usize,
}

/// What the row that has a name does for those that ask for it ([`Asking`]).
#[derive(Clone, Copy, Default)]
struct Holder {
    gives_way: bool,
    gives_back: bool,
}

struct Wish<'r> {
    name: &'r str,
    /// It is the name the row had before the rule was turned off.
    is_its_own: bool,
    /// How many of the row's books, and then of the files behind them, read it.
    books: usize,
    behind: usize,
}

/// Decide the name of every row that holds an issue, or a book that was one, and of every
/// row that is to go back to the name it had ([module docs](self)), but for one an admin
/// filed a book in: that name, else the one most of its books read ([`offers`]).
///
/// A name that another row leaves here is free. Seen as taken it would be free to the
/// next pass only, and a derive with early passes would end otherwise than one without.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn decide(
    conn: &Connection,
    roots: &[Root],
    runs: &Runs,
    rows: &Rows,
) -> Result<Decided, String> {
    let mut decided = Decided::default();
    if !(runs.reads_issues() || any_labelled(conn)?) {
        return Ok(decided);
    }
    // An annual numbered by its year is no issue, and is of a run all the same.
    let of_issues: BTreeSet<&str> = (runs.read.values())
        .filter(|reads| reads.is_issue)
        .map(|reads| reads.series.as_str())
        .collect();
    let read: BTreeSet<&str> = (runs.read.values())
        .filter(|reads| !reads.is_empty)
        .map(|reads| reads.series.as_str())
        .collect();
    let by_directory = by_directory(runs);
    let held = held(conn, roots, runs, rows, &by_directory)?;
    // Not for the later passes of the derive that keeps them.
    let had = if runs.reads_issues() {
        names_had(conn)?
    } else {
        HashMap::new()
    };
    let mut asking: Vec<Asking<'_>> = Vec::new();
    let nothing = Held::default();
    for (name, &id) in &rows.by_name {
        let held = held.get(&id).unwrap_or(&nothing);
        // Though no file of its own reads it: with the rule off it can have another's
        // books, and that one its own. All kept names are forgotten as this derive ends.
        let had = had.get(&id).and_then(|had| read.get(had.as_str()).copied());
        let stays = held.read.contains_key(name.as_str());
        // One with no issue can be a manga's, which is not to go without its volumes: only
        // where none reads its own name, or with no file at all. It goes back where more of its
        // files read the old name than are in the runs which that title splits into now.
        // Where no more do, but some, it goes back only if the rules for runs leave the row
        // where it is: nothing else would move it, not even to a series that a rule files
        // some of its files in, and its edits would be left with no book.
        let goes_back = match had {
            Some(had) if had != name && !stays => {
                let read_it = held.read.get(had).copied().unwrap_or(0);
                let is_empty = held.read.is_empty() && !held.has_gone;
                is_empty
                    || read_it > in_runs(runs, had, &held.read)
                    || (read_it > 0 && !goes_to_a_run(conn, roots, runs, rows, (id, name), had)?)
            }
            _ => false,
        };
        if !(held.has_issue || goes_back) {
            continue;
        }
        decided.holding.insert(id);
        // One whose files all read its name goes with them, by those that came while the
        // rule was off.
        let has_left = held.has_gone || !stays || held.read.len() > 1;
        if rows.settled.contains(&id) || !has_left {
            continue;
        }
        let mut shown = Tallies::new();
        for book in &books_of(conn, roots, id)? {
            let reads = runs.series_of(book, name).or_else(|| {
                let mut hub = book.files.iter().filter(|file| file.hub && !book.missing);
                hub.find_map(|file| by_directory.get(&directory(file))?.series)
            });
            if let Some(reads) = reads {
                *shown.entry(reads).or_default() += 1;
            }
        }
        let mut names = wishes(&shown, &held.behind, name, had, &of_issues);
        if !held.has_issue {
            // Its own old name alone: where its books go is for the runs' rules.
            names.truncate(1);
        }
        if !names.is_empty() {
            asking.push(Asking::new(conn, (id, name), names, held, rows)?);
        }
    }
    let mut asked_of: BTreeSet<&str> = (asking.iter())
        .flat_map(|row| row.names.iter().map(|wish| wish.name))
        .collect();
    for row in &asking {
        asked_of.remove(row.from);
    }
    for name in asked_of {
        if let Some((name, &id)) = rows.by_name.get_key_value(name) {
            let held = held.get(&id).unwrap_or(&nothing);
            asking.push(Asking::new(conn, (id, name), Vec::new(), held, rows)?);
        }
    }
    decided.named = settle(&mut asking);
    Ok(decided)
}

/// How many files of a row, by what they `read`, are in the runs that `title` splits into
/// now. A rule can file some in a series that is only named as one.
fn in_runs(runs: &Runs, title: &str, read: &Tallies<'_>) -> usize {
    let names = runs.split().get(title).into_iter().flatten();
    names.filter_map(|run| read.get(run.as_str())).sum()
}

/// Whether the rules for runs take the row `name` to a run of `title`
/// ([`super::to_runs`]): only one named as a run of it that no file reads now, and only
/// if the run most of its books are in has no row.
fn goes_to_a_run(
    conn: &Connection,
    roots: &[Root],
    runs: &Runs,
    rows: &Rows,
    (id, name): (i64, &str),
    title: &str,
) -> Result<bool, String> {
    if super::title_of_run(name) != Some(title) || runs.titles_read().contains(name) {
        return Ok(false);
    }
    let books = books_of(conn, roots, id)?;
    let names = runs.split().get(title).into_iter().flatten();
    let held = super::held_of(runs, title, names.map(String::as_str), &books);
    Ok(super::most(held).is_some_and(|(run, _)| !rows.by_name.contains_key(run)))
}

impl<'r> Asking<'r> {
    fn new(
        conn: &Connection,
        (id, from): (i64, &'r str),
        names: Vec<Wish<'r>>,
        held: &Held<'_>,
        rows: &Rows,
    ) -> Result<Self, String> {
        let is_edited = is_edited(conn, id)?;
        let can_give = !(is_edited || rows.settled.contains(&id));
        let is_gone = held.has_gone && held.read.is_empty();
        Ok(Self {
            id,
            from,
            is_edited,
            gives_way: can_give && !held.is_apart,
            gives_back: can_give && !(held.is_apart && is_gone),
            names,
            asked: 0,
        })
    }

    /// Its place among the rows that ask for the name it asked for last, the least
    /// first. The row that has the name comes before all but the edited ones it gives
    /// way to and the one it gives the name back to. Of others an edited one comes first,
    /// then one that had the name before, then the one with most of the books, then the
    /// oldest.
    fn rank(&self, holder: Holder) -> impl Ord + use<> {
        let Some(wish) = self.names.get(self.asked - 1) else {
            return (1, false, false, Reverse(0), Reverse(0), self.id);
        };
        let before_the_holder =
            (self.is_edited && holder.gives_way) || (wish.is_its_own && holder.gives_back);
        (
            if before_the_holder { 0 } else { 2 },
            !self.is_edited,
            !wish.is_its_own,
            Reverse(wish.books),
            Reverse(wish.behind),
            self.id,
        )
    }
}

/// What a row named `own` asks for, the best first: the name it `had` before the rule
/// was turned off, then the names its books read ([`offers`]). What its books hide says
/// whose it is only where it is left with no book.
fn wishes<'r>(
    shown: &Tallies<'r>,
    behind: &Tallies<'r>,
    own: &str,
    had: Option<&'r str>,
    of_issues: &BTreeSet<&'r str>,
) -> Vec<Wish<'r>> {
    let mut names: Vec<&str> = had.into_iter().collect();
    let mut offered = offers(shown, own, of_issues);
    if !shown.contains_key(own) {
        offered.extend(offers(behind, own, of_issues));
    }
    for name in offered {
        if !names.contains(&name) {
            names.push(name);
        }
    }
    let count = |tallies: &Tallies<'_>, name| tallies.get(name).copied().unwrap_or(0);
    (names.into_iter())
        .map(|name| Wish {
            name,
            is_its_own: had == Some(name),
            books: count(shown, name),
            behind: count(behind, name),
        })
        .collect()
}

/// The names of `tallies` that the row `own` can go to, the one with the most first: no
/// fewer read it than still read `own`. On a tie one that issues read (`of_issues`)
/// comes before one that none does, then `own` before any other, and the others by name.
/// Each pass of one derive decides anew, from the name the last gave the row, and has to
/// give it the same.
fn offers<'r>(tallies: &Tallies<'r>, own: &str, of_issues: &BTreeSet<&str>) -> Vec<&'r str> {
    let worth = |name: &str, count: usize| (count, of_issues.contains(name));
    let stay = worth(own, tallies.get(own).copied().unwrap_or(0));
    let mut names: Vec<(&str, (usize, bool))> = (tallies.iter())
        .map(|(&name, &count)| (name, worth(name, count)))
        .filter(|&(name, go)| name != own && go > stay)
        .collect();
    names.sort_by_key(|&(_, go)| Reverse(go));
    names.into_iter().map(|(name, _)| name).collect()
}

/// The renames that give each name to the first of the rows that ask for it
/// ([`Asking::rank`]). One that is refused asks for its next, and last for its own. One
/// that loses its own takes the name that is left over: the old one of the row that took
/// it, or if that has gone too, of the row that took that.
fn settle(asking: &mut [Asking<'_>]) -> Vec<(i64, String, String)> {
    // One that gives its name back gives way to an edited row too. The row that had it can
    // be without edits, and would give way in the next pass of the same derive.
    let asked_back: BTreeSet<&str> = (asking.iter())
        .flat_map(|row| row.names.iter().filter(|wish| wish.name != row.from))
        .filter(|wish| wish.is_its_own)
        .map(|wish| wish.name)
        .collect();
    let holders: HashMap<&str, Holder> = (asking.iter())
        .map(|row| {
            let holder = Holder {
                gives_way: row.gives_way || (row.gives_back && asked_back.contains(row.from)),
                gives_back: row.gives_back,
            };
            (row.from, holder)
        })
        .collect();
    let mut has: BTreeMap<&str, usize> = BTreeMap::new();
    let mut left: Vec<usize> = (0..asking.len()).collect();
    let mut without = Vec::new();
    while let Some(at) = left.pop() {
        let row = &mut asking[at];
        let name = match row.names.get(row.asked) {
            Some(wish) => wish.name,
            None if row.asked == row.names.len() => row.from,
            None => {
                without.push(at);
                continue;
            }
        };
        row.asked += 1;
        let holder = holders.get(name).copied().unwrap_or_default();
        match has.get(name) {
            Some(&first) if asking[first].rank(holder) < asking[at].rank(holder) => {
                left.push(at);
            }
            _ => left.extend(has.insert(name, at)),
        }
    }
    let mut to: BTreeMap<usize, &str> = has.iter().map(|(&name, &at)| (at, name)).collect();
    for at in without {
        let mut name = asking[at].from;
        while let Some(&taker) = has.get(name) {
            name = asking[taker].from;
        }
        to.insert(at, name);
    }
    (to.into_iter())
        .map(|(at, to)| (asking[at].id, asking[at].from, to))
        .filter(|(_, from, to)| from != to)
        .map(|(id, from, to)| (id, from.to_owned(), to.to_owned()))
        .collect()
}

/// Whether any book was an issue as the last derive ended.
fn any_labelled(conn: &Connection) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM work WHERE issue_label IS NOT NULL)",
        [],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading whether any book was an issue: {e}"))
}

/// The name each row had before the rule for issues was turned off, by its id.
fn names_had(conn: &Connection) -> Result<HashMap<i64, String>, String> {
    conn.prepare("SELECT id, issue_name FROM series WHERE issue_name IS NOT NULL")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading the names series had: {e}"))
}

/// The rows to keep the name of ([module docs](self)), as no book is an issue now and one
/// was as the last derive ended. A row with no issue too, for it can get those of
/// other series. None once names are kept: a pass of this derive can have renamed the
/// rows already, or added one.
///
/// # Errors
///
/// If the store refuses the read.
pub(super) fn to_remember(conn: &Connection, runs: &Runs) -> Result<Vec<i64>, String> {
    if runs.reads_issues() {
        return Ok(Vec::new());
    }
    conn.prepare(
        "SELECT id FROM series
          WHERE EXISTS (SELECT 1 FROM work WHERE issue_label IS NOT NULL)
            AND NOT EXISTS (SELECT 1 FROM series WHERE issue_name IS NOT NULL)",
    )
    .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
    .map_err(|e| format!("reading the series to keep the names of: {e}"))
}

/// Forget the names [`to_remember`] kept, once a full derive has put each issue in its
/// series. Not before: a pass that leaves a book where it was would send the row after
/// it. Writes nothing where none is kept.
///
/// # Errors
///
/// If the store refuses the write.
pub(in crate::derive) fn forget_names(conn: &Connection, runs: &Runs) -> Result<(), String> {
    if !runs.reads_issues() || names_had(conn)?.is_empty() {
        return Ok(());
    }
    conn.execute(
        "UPDATE series SET issue_name = NULL WHERE issue_name IS NOT NULL",
        [],
    )
    .map(|_| ())
    .map_err(|e| format!("forgetting the names series had: {e}"))
}

fn directory(file: &HeldFile) -> (i64, &str) {
    (file.root_id, parent_of(&file.rel_path))
}

/// What the kept entries of a directory read, for a file renamed since the last derive,
/// whose old path no entry has.
struct Beside<'r> {
    /// The series of them all, `None` where they read several.
    series: Option<&'r str>,
    has_issue: bool,
}

/// By its root and path.
type Directories<'r> = HashMap<(i64, &'r str), Beside<'r>>;

fn by_directory(runs: &Runs) -> Directories<'_> {
    let mut found = Directories::new();
    for ((root_id, rel_path), reads) in &runs.read {
        let series = reads.series.as_str();
        let beside = (found.entry((*root_id, parent_of(rel_path)))).or_insert(Beside {
            series: Some(series),
            has_issue: false,
        });
        beside.series = beside.series.filter(|one| *one == series);
        beside.has_issue |= reads.is_issue;
    }
    found
}

/// What the files of each series row say of it, by its id.
fn held<'r>(
    conn: &Connection,
    roots: &[Root],
    runs: &'r Runs,
    rows: &Rows,
    by_directory: &Directories<'_>,
) -> Result<HashMap<i64, Held<'r>>, String> {
    let failed = |e| format!("reading the files of every series: {e}");
    let files: Vec<(i64, bool, Option<String>, bool)> = conn
        .prepare(
            "SELECT w.series_id, w.issue_label IS NOT NULL,
                    f.path, f.is_member AND e.key IS w.hub
               FROM work w LEFT JOIN edition e ON e.work_id = w.id
               LEFT JOIN (SELECT edition_id, path, 1 AS is_member FROM member
                          UNION ALL SELECT edition_id, path, 0 FROM spare) f
                 ON f.edition_id = e.id
              WHERE w.series_id IS NOT NULL",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get::<_, Option<bool>>(3)?.unwrap_or(false),
                ))
            })?
            .collect()
        })
        .map_err(failed)?;
    let places = |path: &str| -> Vec<(i64, String)> {
        (roots.iter())
            .filter_map(|root| Some((root.id, rel_path(root, path)?.to_owned())))
            .collect()
    };
    let mut with_issues: HashSet<i64> = (runs.read.iter())
        .filter(|(_, reads)| reads.is_issue)
        .map(|((root_id, _), _)| *root_id)
        .collect();
    for (_, was_one, path, ..) in &files {
        if let Some(path) = path.as_deref().filter(|_| *was_one) {
            with_issues.extend(places(path).into_iter().map(|(root_id, _)| root_id));
        }
    }
    let names: HashMap<i64, &str> = (rows.by_name.iter())
        .map(|(name, &id)| (id, name.as_str()))
        .collect();
    // The last derive marked each book that was an issue, unless the rule was off.
    let was_off = files.iter().all(|(_, was_one, ..)| !was_one);
    let mut gone_beside: BTreeSet<i64> = BTreeSet::new();
    let mut with_others: BTreeSet<i64> = BTreeSet::new();
    let mut held: HashMap<i64, Held<'_>> = HashMap::new();
    for (series_id, was_one, path, is_shown) in files {
        let of_series = held.entry(series_id).or_default();
        of_series.has_issue |= was_one;
        let Some(path) = path else {
            continue;
        };
        let at = places(&path);
        let Some((root_id, reads)) = (at.iter()).find_map(|at| Some((at.0, runs.read.get(at)?)))
        else {
            of_series.has_gone = true;
            of_series.is_apart |=
                !at.is_empty() && at.iter().all(|(root_id, _)| !with_issues.contains(root_id));
            let is_beside = at.iter().any(|(root_id, rel_path)| {
                let beside = by_directory.get(&(*root_id, parent_of(rel_path)));
                beside.is_some_and(|beside| beside.has_issue)
            });
            if is_beside {
                gone_beside.insert(series_id);
            }
            continue;
        };
        of_series.has_issue |= reads.is_issue;
        if !reads.is_issue {
            with_others.insert(series_id);
        }
        let stays = names.get(&series_id) == Some(&reads.series.as_str());
        *of_series.read.entry(reads.series.as_str()).or_default() += 1;
        of_series.is_apart |= stays && !with_issues.contains(&root_id);
        if !is_shown {
            *of_series.behind.entry(reads.series.as_str()).or_default() += 1;
        }
    }
    // A file that is gone can have been a manga's volume, as the other files of its row
    // still are.
    if was_off {
        for id in gone_beside.difference(&with_others) {
            held.entry(*id).or_default().has_issue = true;
        }
    }
    Ok(held)
}
