//! What a library directory's walk passes over: what its exclude patterns
//! cover, and the library directories nested in it. The scan's walk and every
//! reader of a book that is a directory of images ask here, so the pages
//! counted, hashed and served are one list (O987).

use std::collections::HashSet;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, OnceLock};

use rusqlite::{Connection, OptionalExtension as _};
use taiyaku_read::LeftOut;

use crate::reach::nested_in;
use crate::scan::{self, Excluder, LeftOutMark, Root};

/// Why a walk passes over an entry whose name is not a dot name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PassedOver {
    /// One of the directory's exclude patterns covers it.
    Excluded,
    /// It is a library directory of its own, which scans its files itself.
    Nested,
    /// It is a link to one.
    LinkToNested,
}

/// Whether the walk of the directory that `excluder` and `nested` belong to
/// passes over the entry at `path`, `rel` beneath it.
///
/// The exclusion is asked first, so a nested directory the patterns cover is
/// reported as excluded, as [`crate::reach`] treats it. A link is compared by
/// its target, so a link to a nested directory does not read its files back
/// under this one's rules.
pub(crate) fn passed_over(
    excluder: &Excluder,
    nested: &HashSet<PathBuf>,
    rel: &str,
    path: &Path,
    is_dir: bool,
) -> Option<PassedOver> {
    if excluder.excludes(rel, is_dir) {
        return Some(PassedOver::Excluded);
    }
    if !is_dir || nested.is_empty() {
        return None;
    }
    if path.is_symlink() {
        let target = path.canonicalize().ok()?;
        return nested.contains(&target).then_some(PassedOver::LinkToNested);
    }
    nested.contains(path).then_some(PassedOver::Nested)
}

/// The canonical paths of the library directories nested in `root`.
pub(crate) fn nested_under(all: &[Root], root: &Root) -> HashSet<PathBuf> {
    all.iter()
        .filter(|other| nested_in(&other.path, &root.path).is_some())
        .map(|other| other.path.clone())
        .collect()
}

/// The rule a walk passes entries over by, as the row of each book it met keeps
/// it. The directory's path is in it, as a row can move to another
/// library directory with the reading taken under this one's rule.
#[derive(serde::Serialize, serde::Deserialize)]
struct Rule {
    root: PathBuf,
    globs: String,
    nested: Vec<PathBuf>,
}

/// The [`Rule`] of `root`'s walk around the directories `nested` in it; `None`
/// where that walk can pass over nothing.
///
/// # Errors
///
/// Returns an error if a path in it is no UTF-8.
pub(crate) fn rule_of(root: &Root, nested: &HashSet<PathBuf>) -> Result<Option<Arc<str>>, String> {
    let globs = root.exclude_globs.clone().unwrap_or_default();
    if globs.trim().is_empty() && nested.is_empty() {
        return Ok(None);
    }
    let mut nested: Vec<PathBuf> = nested.iter().cloned().collect();
    nested.sort();
    serde_json::to_string(&Rule {
        root: root.path.clone(),
        globs,
        nested,
    })
    .map(|rule| Some(Arc::from(rule)))
    .map_err(|e| format!("writing what {} leaves out: {e}", root.path.display()))
}

/// What the walk that wrote `layout`, or the `held_layout` it became, on a
/// directory's row passes over in it; `None` where that can be nothing.
///
/// Read by the row and not by the directory's patterns as they stand: the row's
/// digest, and every page kept under that digest, are of that walk's pages,
/// whatever is edited after it. A walk that passed over nothing leaves its rule
/// too: an excluded directory added since is in no digest, so a page of it kept
/// under this one would stay.
///
/// # Errors
///
/// Returns an error if the rule cannot be read: read whole instead, the book
/// would show what was left out of it.
pub(crate) fn recorded(layout: Option<&str>) -> Result<Option<LeftOut>, String> {
    recorded_at(layout, None)
}

/// [`recorded`], for a directory read at the first path of `spelled` whose
/// library directory knows it by the second: the rule is of paths beneath that
/// directory, and would cover none spelled another way.
fn recorded_at(
    layout: Option<&str>,
    spelled: Option<(PathBuf, PathBuf)>,
) -> Result<Option<LeftOut>, String> {
    let Some((column, rule)) =
        layout.and_then(|column| Some((column, LeftOutMark::rule_in(column)?)))
    else {
        return Ok(None);
    };
    let rule: Rule =
        serde_json::from_str(rule).map_err(|e| format!("reading what a scan left out: {e}"))?;
    let nested: HashSet<PathBuf> = rule.nested.into_iter().collect();
    // Compiled at the first entry asked about: a listing kept from an earlier
    // read asks about none.
    let excluder = OnceLock::new();
    Ok(Some(LeftOut::new(column, move |path, is_dir| {
        let known = spelled
            .as_ref()
            .and_then(|(read_at, known)| Some(known.join(path.strip_prefix(read_at).ok()?)));
        let path = known.as_deref().unwrap_or(path);
        nested_in(path, &rule.root).is_some_and(|rel| {
            let excluder = excluder.get_or_init(|| Excluder::build(Some(&rule.globs)));
            passed_over(excluder, &nested, &rel, path, is_dir).is_some()
        })
    })))
}

/// [`recorded`], of the directory at `rel_path` in the library directory
/// `root_id`, as its last walk left it.
///
/// # Errors
///
/// Returns an error if the store refuses the read or the rule cannot be read.
pub(crate) fn of_entry(
    conn: &Connection,
    root_id: i64,
    rel_path: &str,
) -> Result<Option<LeftOut>, String> {
    let row = entry(conn, root_id, rel_path)?;
    recorded(row.and_then(|row| row.layout).as_deref())
}

/// A directory's row: each digest it holds, with the `layout` it was taken under.
struct Row {
    sha256: Option<String>,
    layout: Option<String>,
    held_sha256: Option<String>,
    held_layout: Option<String>,
}

fn entry(conn: &Connection, root_id: i64, rel_path: &str) -> Result<Option<Row>, String> {
    conn.query_row(
        "SELECT sha256, layout, held_sha256, held_layout FROM scan_entry
          WHERE root_id = ?1 AND rel_path = ?2 AND kind = 'dir'",
        rusqlite::params![root_id, rel_path],
        |r| {
            Ok(Row {
                sha256: r.get(0)?,
                layout: r.get(1)?,
                held_sha256: r.get(2)?,
                held_layout: r.get(3)?,
            })
        },
    )
    .optional()
    .map_err(|e| format!("reading what is left out of {rel_path}: {e}"))
}

/// What to leave out of a member read under a digest.
#[derive(Debug, PartialEq)]
pub enum Taken {
    /// This.
    By(Option<LeftOut>),
    /// No edition has the member under that digest any more, so whoever asks has
    /// to read the store again. Pages read now would be kept under a digest they
    /// are not of.
    Replaced,
}

/// What to leave out of the directory of images at `path`, a member, read
/// under the digest `sha256`.
///
/// A digest the book's row does not have is answered for too, as long as an
/// edition has it: nothing says a derive will ever replace it, and refused, the
/// book would not open again.
///
/// # Errors
///
/// Returns an error if the store refuses a read or the rule cannot be read.
pub fn of_member(conn: &Connection, path: &Path, sha256: &str) -> Result<Taken, String> {
    let roots = scan::roots(conn)?;
    let (known, row) = known_as(conn, &roots, path)?;
    let by = |layout: Option<&str>| {
        let spelled = (known != path).then(|| (path.to_path_buf(), known.clone()));
        recorded_at(layout, spelled).map(Taken::By)
    };
    // A work keeps the digest it was written from until a derive writes it
    // again, so the reading a scan held for it (O320) answers as the current
    // one does.
    let readings = row.map(|row| [(row.sha256, row.layout), (row.held_sha256, row.held_layout)]);
    for (digest, layout) in readings.iter().flatten() {
        if digest.as_deref() == Some(sha256) {
            return by(layout.as_deref());
        }
    }
    // The caller's is out of date.
    let Some(pages) = held_at(conn, path, sha256)? else {
        return Ok(Taken::Replaced);
    };
    // Taken over every page beneath the directory, as `taiyaku align` takes one
    // and as a scan did before a pattern: the edition's alignments number them all.
    let whole = taiyaku_read::member_page_names(path);
    if whole.is_ok_and(|whole| i64::try_from(whole.len()) == Ok(pages)) {
        return Ok(Taken::By(None));
    }
    // No scan answers for the path, so the patterns there are now do, if any.
    let Some(readings) = readings else {
        let rule = match innermost(&roots, &known) {
            Some(root) => rule_of(root, &nested_under(&roots, root))?,
            None => None,
        };
        return by(rule.map(|rule| LeftOutMark::column(None, &rule)).as_deref());
    };
    // An edition a derive does not rewrite, one with hand work on it or a
    // document's (O709), keeps its digest for good, as does one of a book every
    // derive now leaves out. It is read as the row is.
    let [(_, layout), _] = &readings;
    by(layout.as_deref())
}

/// How many pages the file at `path` has in an edition that has it, shown or as
/// a spare, under the digest; `None` where none does. By the path too, as
/// another copy may keep a digest this one has lost.
fn held_at(conn: &Connection, path: &Path, sha256: &str) -> Result<Option<i64>, String> {
    let failed = |e| format!("asking which edition has {sha256}: {e}");
    let mut held = conn
        .prepare_cached(
            "SELECT m.path, w.sidecar_path, m.pages FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              WHERE m.sha256 = ?1
             UNION ALL SELECT path, NULL, pages FROM spare WHERE sha256 = ?1",
        )
        .map_err(failed)?;
    let mut rows = held.query([sha256]).map_err(failed)?;
    while let Some(row) = rows.next().map_err(failed)? {
        let file: String = row.get(0).map_err(failed)?;
        let document: Option<String> = row.get(1).map_err(failed)?;
        // Joined as the server joins them, so the two spell one path alike.
        let beside = document.as_deref().map(Path::new).and_then(Path::parent);
        if beside.unwrap_or(Path::new(".")).join(file) == path {
            return row.get(2).map(Some).map_err(failed);
        }
    }
    Ok(None)
}

/// `path` as a library directory knows it, and its row there. A document's paths
/// are relative to it, and may go up or through a link, so one no row is under
/// is asked for again by what it leads to.
fn known_as(
    conn: &Connection,
    roots: &[Root],
    path: &Path,
) -> Result<(PathBuf, Option<Row>), String> {
    if let Some(row) = row_at(conn, roots, path)? {
        return Ok((path.to_path_buf(), Some(row)));
    }
    let real = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    let row = row_at(conn, roots, &real)?;
    let goes_up = path.components().any(|name| name == Component::ParentDir);
    if row.is_none() && !goes_up && innermost(roots, path).is_some() {
        return Ok((path.to_path_buf(), None));
    }
    Ok((real, row))
}

/// The deepest of `roots` that is `path` or holds it.
fn innermost<'a>(roots: &'a [Root], path: &Path) -> Option<&'a Root> {
    (roots.iter())
        .filter(|root| path.starts_with(&root.path))
        .max_by_key(|root| root.path.components().count())
}

/// The row of the directory at `path`, in whichever library directory's scan
/// recorded it: `scan::take_over` leaves one's row for a path.
fn row_at(conn: &Connection, roots: &[Root], path: &Path) -> Result<Option<Row>, String> {
    for root in roots {
        let rel = if path == root.path {
            String::new()
        } else if let Some(rel) = nested_in(path, &root.path) {
            rel
        } else {
            continue;
        };
        if let Some(row) = entry(conn, root.id, &rel)? {
            return Ok(Some(row));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests;
