//! A view of a library whose names are aliased as the committed data's paths
//! are, so those paths resolve against a library that keeps its own names
//! (`docs/superpowers/specs/2026-12-21-alias-view-design.md`).

use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::{OsStr, OsString};
use std::fmt::Write as _;
use std::fs;
use std::io::{self, Write as _};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde::de::DeserializeOwned;
use taiyaku_read::natural_cmp;

use super::volume_test::bar::sha256_hex;
use super::{SAMPLE, refuse_unusable, sample};

mod tests;

/// The local map of finds to their replacements, applied to a name by the rule
/// the committed paths follow: exact case, one scan from the left, the longest
/// find that matches at each place, and replaced text never scanned again.
///
/// It has no `Debug`, and no error names a find: either would copy local
/// configuration into a run's output.
pub(super) struct AliasMap {
    /// Longest find first, so the first that matches at a place is the
    /// longest there.
    pairs: Vec<(Vec<u8>, Vec<u8>)>,
}

impl AliasMap {
    /// Reads one `find\treplace` pair a line, skipping empty lines and lines
    /// that start with `#`.
    ///
    /// # Errors
    ///
    /// A carriage return anywhere, since one left in a find would match
    /// nothing and one in a replacement would go into a name; a byte-order
    /// mark at the start, which would go into the first find; a line without
    /// exactly one tab; an empty find, which would match at every place; a
    /// find or a replacement that holds a slash or a NUL byte, since no name
    /// holds either, so such a find would match nothing and such a replacement
    /// would make a path, not a name; a find given twice, since only one of
    /// its replacements could apply; and a map with no pair. Each but the last
    /// names its line by number, and none quotes the line.
    pub(super) fn parse(text: &str) -> Result<AliasMap, String> {
        if text.starts_with('\u{feff}') {
            return Err("alias map line 1: a byte-order mark; save the map without one".to_owned());
        }
        if let Some(at) = text.find('\r') {
            let line = text[..at].matches('\n').count() + 1;
            return Err(format!(
                "alias map line {line}: a carriage return; save the map with Unix line ends"
            ));
        }
        let mut lines_of: BTreeMap<&str, usize> = BTreeMap::new();
        let mut pairs = Vec::new();
        for (index, line) in text.lines().enumerate() {
            let number = index + 1;
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let tabs = line.matches('\t').count();
            let Some((find, replace)) = line.split_once('\t').filter(|_| tabs == 1) else {
                return Err(format!("alias map line {number}: {tabs} tabs, not one"));
            };
            if find.is_empty() {
                return Err(format!("alias map line {number}: an empty find"));
            }
            for (byte, what) in [('/', "a slash"), ('\0', "a NUL byte")] {
                if find.contains(byte) || replace.contains(byte) {
                    return Err(format!(
                        "alias map line {number}: {what}, which no name can hold"
                    ));
                }
            }
            if let Some(first) = lines_of.insert(find, number) {
                return Err(format!(
                    "alias map line {number}: the same find as line {first}"
                ));
            }
            pairs.push((find.as_bytes().to_vec(), replace.as_bytes().to_vec()));
        }
        if pairs.is_empty() {
            return Err("alias map: no pair".to_owned());
        }
        pairs.sort_by_key(|(find, _)| Reverse(find.len()));
        Ok(AliasMap { pairs })
    }

    /// The name as the committed paths would spell it. A name is bytes, since a
    /// file name need not be UTF-8 and its other bytes still have to survive.
    pub(super) fn alias(&self, name: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(name.len());
        let mut at = 0;
        while at < name.len() {
            let rest = &name[at..];
            if let Some((find, replace)) =
                self.pairs.iter().find(|(find, _)| rest.starts_with(find))
            {
                out.extend_from_slice(replace);
                at += find.len();
            } else {
                out.push(name[at]);
                at += 1;
            }
        }
        out
    }

    /// Whether aliasing gives a different name.
    pub(super) fn changes(&self, name: &[u8]) -> bool {
        self.alias(name) != name
    }
}

/// The file a view holds at its root, so a run can tell a view from a library.
pub(super) const MARKER: &str = ".taiyaku-alias-view";

/// One entry of a view.
pub(super) enum Node {
    /// A link to a source path: a file, a symlink, or a directory with no
    /// changed name at any depth.
    Link { name: OsString, target: PathBuf },
    /// A real directory, made because some name below it changes.
    Dir { name: OsString, children: Vec<Node> },
}

impl Node {
    fn name(&self) -> &OsStr {
        match self {
            Node::Link { name, .. } | Node::Dir { name, .. } => name,
        }
    }

    /// The source path this entry stands for. A `Dir` holds no path of its
    /// own, but it is made only when a name below it changes, so it always
    /// has a child, and its source is that child's source's parent.
    fn source(&self) -> Option<&Path> {
        match self {
            Node::Link { target, .. } => Some(target),
            Node::Dir { children, .. } => children.first()?.source()?.parent(),
        }
    }

    fn is_aliased(&self) -> bool {
        self.source().and_then(Path::file_name) != Some(self.name())
    }

    /// The name of the source path this entry stands for, or its own name
    /// for a `Dir` with no child, which [`plan`] never makes.
    fn source_name(&self) -> &OsStr {
        self.source()
            .and_then(Path::file_name)
            .unwrap_or_else(|| self.name())
    }
}

/// What `build` made below the view's root, which is not counted.
pub(super) struct Counts {
    pub directories: usize,
    pub links: usize,
    pub aliased: usize,
}

/// The view of `source` under `map`, its entries in name order.
///
/// # Errors
///
/// A source root that holds [`MARKER`], since a view of a view would link
/// to links; two entries of one directory that alias to one name; an entry
/// whose aliased name is empty, `.` or `..`; a directory that cannot be
/// read; and an entry whose type cannot be read. Each names the library
/// directory it met, not the entry. That path is local and holds the library's
/// own names, so check a refusal before copying it into the repository.
pub(super) fn plan(source: &Path, map: &AliasMap) -> Result<Vec<Node>, String> {
    let names = names_in(source)?;
    if names.iter().any(|name| name == MARKER) {
        return Err(format!(
            "{} holds {MARKER}: it is a view, not a library",
            source.display()
        ));
    }
    Ok(plan_names(source, names, map)?.0)
}

/// The names in `dir`, sorted.
fn names_in(dir: &Path) -> Result<Vec<OsString>, String> {
    let entries = fs::read_dir(dir).map_err(|e| format!("reading {}: {e}", dir.display()))?;
    let mut names = entries
        .map(|entry| entry.map(|entry| entry.file_name()))
        .collect::<io::Result<Vec<_>>>()
        .map_err(|e| format!("reading {}: {e}", dir.display()))?;
    names.sort();
    Ok(names)
}

/// The nodes for `dir`'s entries, and whether any name at or below them
/// changes.
fn plan_names(
    dir: &Path,
    names: Vec<OsString>,
    map: &AliasMap,
) -> Result<(Vec<Node>, bool), String> {
    let mut nodes = Vec::with_capacity(names.len());
    let mut taken = BTreeSet::new();
    let mut changed = false;
    for name in names {
        let aliased = OsString::from_vec(map.alias(name.as_bytes()));
        if aliased.is_empty() || aliased == "." || aliased == ".." {
            return Err(format!(
                "an entry of {} aliases to a name no entry can have",
                dir.display()
            ));
        }
        if !taken.insert(aliased.clone()) {
            return Err(format!(
                "two entries of {} alias to one name",
                dir.display()
            ));
        }
        changed |= aliased != name;
        let path = dir.join(&name);
        // Not `metadata`: following a symlink could enter a loop, or walk a
        // tree outside the source; a link to the symlink reaches its target.
        let kind = fs::symlink_metadata(&path)
            .map_err(|e| format!("reading an entry of {}: {e}", dir.display()))?
            .file_type();
        let node = if kind.is_dir() {
            let (children, below) = plan_names(&path, names_in(&path)?, map)?;
            if below {
                changed = true;
                Node::Dir {
                    name: aliased,
                    children,
                }
            } else {
                Node::Link {
                    name: aliased,
                    target: path,
                }
            }
        } else {
            Node::Link {
                name: aliased,
                target: path,
            }
        };
        nodes.push(node);
    }
    Ok((nodes, changed))
}

/// Makes the view of `nodes` at `view`, which must not exist, so a build
/// never deletes or overwrites. It leaves out [`MARKER`]: a view without one
/// is one whose build did not finish.
///
/// # Errors
///
/// `view` exists, or an entry cannot be made. A failure part way leaves what
/// was made in place, without the marker. The error names `view` and never
/// a path inside it, which would hold a replacement.
pub(super) fn build(view: &Path, nodes: &[Node]) -> Result<Counts, String> {
    fs::create_dir(view).map_err(|e| format!("creating {}: {e}", view.display()))?;
    let mut counts = Counts {
        directories: 0,
        links: 0,
        aliased: 0,
    };
    build_in(view, nodes, &mut counts)
        .map_err(|e| format!("building the view in {}: {e}", view.display()))?;
    Ok(counts)
}

fn build_in(dir: &Path, nodes: &[Node], counts: &mut Counts) -> io::Result<()> {
    for node in nodes {
        counts.aliased += usize::from(node.is_aliased());
        match node {
            Node::Link { name, target } => {
                std::os::unix::fs::symlink(target, dir.join(name))?;
                counts.links += 1;
            }
            Node::Dir { name, children } => {
                let path = dir.join(name);
                fs::create_dir(&path)?;
                counts.directories += 1;
                build_in(&path, children, counts)?;
            }
        }
    }
    Ok(())
}

/// A member list's row, of which the check needs only the path.
#[derive(Deserialize)]
struct Member {
    path: String,
}

/// `manifest.json`, whose rows are under `members`.
#[derive(Deserialize)]
struct Manifest {
    members: Vec<Member>,
}

/// A pair list's row: the two paths it compares.
#[derive(Deserialize)]
struct Pair {
    a: String,
    b: String,
}

/// A committed file's name under `match_experiment/` and its text.
type Committed = (&'static str, &'static str);

/// The name and the text from one literal, so the name a report gives is the
/// file that was read.
macro_rules! committed {
    ($file:literal) => {
        ($file, include_str!($file))
    };
}

fn parsed<T: DeserializeOwned>((file, text): Committed) -> T {
    serde_json::from_str(text).unwrap_or_else(|e| panic!("{file}: {e}"))
}

fn member_paths(file: Committed) -> (&'static str, Vec<String>) {
    let rows: Vec<Member> = parsed(file);
    (file.0, once(rows.into_iter().map(|row| row.path)))
}

fn pair_paths(file: Committed) -> (&'static str, Vec<String>) {
    let rows: Vec<Pair> = parsed(file);
    (
        file.0,
        once(rows.into_iter().flat_map(|row| [row.a, row.b])),
    )
}

/// Every path the committed data names, by the file under
/// `match_experiment/` that names it, each file's paths once.
///
/// # Panics
///
/// A committed file that does not parse.
pub(super) fn committed_paths() -> Vec<(&'static str, Vec<String>)> {
    let manifest = committed!("manifest.json");
    let rows: Manifest = parsed(manifest);
    let sample_paths = sample(SAMPLE).into_iter().map(|(_, path)| path.to_owned());
    vec![
        (
            manifest.0,
            once(rows.members.into_iter().map(|row| row.path)),
        ),
        member_paths(committed!("chapter_test/members.json")),
        member_paths(committed!("volume_test/members.json")),
        member_paths(committed!("print_test/members.json")),
        pair_paths(committed!("print_test/o767_pairs.json")),
        pair_paths(committed!("chapter_test/control_pairs.json")),
        pair_paths(committed!("volume_test/control_pairs.json")),
        ("nas_sample.txt", once(sample_paths)),
    ]
}

/// `paths` with each kept only where it first appears, so a report lists a
/// path a pair list names twice once, in the file's own order.
fn once(paths: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut seen = BTreeSet::new();
    paths
        .into_iter()
        .filter(|path| seen.insert(path.clone()))
        .collect()
}

/// The paths nothing under `view` resolves to. `exists` follows links, so a
/// link whose target has gone is missing: a run reading through it would
/// find nothing.
pub(super) fn missing(view: &Path, paths: &[String]) -> Vec<String> {
    paths
        .iter()
        .filter(|path| !view.join(path).exists())
        .cloned()
        .collect()
}

/// One line a committed file, `<file>\t<present> of <total>`, with each of
/// its missing paths below it, indented. A file with none present was
/// measured on another library, and listing all of its paths would bury the
/// lines that matter.
pub(super) fn report(view: &Path) -> String {
    let mut out = String::new();
    for (file, paths) in committed_paths() {
        let gone = missing(view, &paths);
        if gone.len() == paths.len() {
            let _ = writeln!(out, "{file}\tnone present: measured on another library");
            continue;
        }
        let _ = writeln!(
            out,
            "{file}\t{} of {}",
            paths.len() - gone.len(),
            paths.len()
        );
        for path in gone {
            let _ = writeln!(out, "  {path}");
        }
    }
    out
}

/// The order check's lines: `order changed under aliasing\t<n>`, given when
/// n is 0 too, and below it each directory [`reordered`] lists, indented as
/// [`report`] indents a missing path.
pub(super) fn order_report(nodes: &[Node]) -> String {
    let changed = reordered(nodes);
    let mut out = format!("order changed under aliasing\t{}\n", changed.len());
    for path in changed {
        let _ = writeln!(out, "  {path}");
    }
    out
}

/// The view's real directories, the root as `.`, whose entries `natural_cmp`
/// orders differently by aliased name than by the library's own name.
/// `taiyaku_read` reads pages and members in that order, so a run there could
/// read them in another order, with no error. Each is given by its aliased
/// path. Names are compared within one directory: an order changed only across
/// a member's nested directories, or by two names aliased equal, is missed.
pub(super) fn reordered(nodes: &[Node]) -> Vec<String> {
    let mut out = Vec::new();
    reordered_in(Path::new(""), nodes, &mut out);
    out
}

fn reordered_in(at: &Path, nodes: &[Node], out: &mut Vec<String>) {
    let aliased = natural_order(nodes.iter().map(Node::name));
    let source = natural_order(nodes.iter().map(Node::source_name));
    if aliased != source {
        let path = if at.as_os_str().is_empty() {
            ".".to_owned()
        } else {
            at.to_string_lossy().into_owned()
        };
        out.push(path);
    }
    for node in nodes {
        if let Node::Dir { name, children } = node {
            reordered_in(&at.join(name), children, out);
        }
    }
}

/// The indices of `names` in the order `taiyaku_read` sorts them:
/// `natural_cmp` on each name read lossily, as `pages.rs` reads a path.
/// The sort is stable over the plan's order, so two names it ties keep one
/// order on both sides.
fn natural_order<'a>(names: impl Iterator<Item = &'a OsStr>) -> Vec<usize> {
    let names: Vec<_> = names.map(OsStr::to_string_lossy).collect();
    let mut order: Vec<usize> = (0..names.len()).collect();
    order.sort_by(|&a, &b| natural_cmp(&names[a], &names[b]));
    order
}

/// Whether a view whose parent is `view_parent` sits in `source`, both
/// canonical: such a view becomes part of the library it views, so a walk
/// of the library meets each file again through it. Compared by component,
/// so a sibling whose name only starts with the source's is outside.
pub(super) fn inside(view_parent: &Path, source: &Path) -> bool {
    view_parent.starts_with(source)
}

/// Writes `text` as the view's marker. `create_new` refuses any path
/// already there rather than follow it: a root entry of the library can
/// alias to the marker's name, and the link built for it leads to a library
/// file, which a plain write would overwrite.
fn mark(view: &Path, text: &str) -> Result<(), String> {
    let refused = |e: io::Error| format!("writing the view's {MARKER}: {e}");
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(view.join(MARKER))
        .map_err(refused)?;
    file.write_all(text.as_bytes()).map_err(refused)
}

/// Plans and builds the view of `source` at `view` under the map whose text
/// is `map_text`, hands `emit` the map's sha256, the counts, the
/// [`order_report`] and the [`report`], and only then writes that text as
/// the marker, so a view whose run stopped part way has none.
///
/// The text names no root: the counts go into `docs/notes.md`, where no
/// path of this machine belongs.
fn run(
    map_text: &str,
    source: &Path,
    view: &Path,
    emit: &mut dyn FnMut(&str),
) -> Result<(), String> {
    let map = AliasMap::parse(map_text)?;
    let nodes = plan(source, &map)?;
    let counts = build(view, &nodes)?;
    let text = format!(
        "map sha256\t{}\ndirectories\t{}\nlinks\t{}\naliased\t{}\n{}{}",
        sha256_hex(map_text),
        counts.directories,
        counts.links,
        counts.aliased,
        order_report(&nodes),
        report(view),
    );
    emit(&text);
    mark(view, &text)
}

/// `var`'s value, which `TAIYAKU_ALIAS_MAP` being set makes required.
fn required(var: &str) -> String {
    std::env::var(var).unwrap_or_else(|_| {
        panic!("TAIYAKU_ALIAS_MAP is set but {var} is not: set it to an absolute path.")
    })
}

fn canonical(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

/// Builds the view `TAIYAKU_ALIAS_VIEW` of the library at
/// `TAIYAKU_ALIAS_SOURCE` under the map at `TAIYAKU_ALIAS_MAP` ([`run`]).
/// Unset `TAIYAKU_ALIAS_MAP` skips; once it is set, each variable that is
/// unset or unusable panics, as the experiment's roots do. Run alone:
///
/// ```sh
/// TAIYAKU_ALIAS_MAP=/abs/map.tsv TAIYAKU_ALIAS_SOURCE=/abs/library \
///   TAIYAKU_ALIAS_VIEW=/abs/view cargo test -p taiyaku-cli --bin taiyaku \
///   match_experiment::alias_view::build_alias_view -- --exact --nocapture
/// ```
#[test]
fn build_alias_view() {
    let Ok(map) = std::env::var("TAIYAKU_ALIAS_MAP") else {
        eprintln!("TAIYAKU_ALIAS_MAP unset; skipping");
        return;
    };
    assert!(
        Path::new(&map).is_absolute() && Path::new(&map).is_file(),
        "TAIYAKU_ALIAS_MAP={map} is not an absolute path to a file. cargo runs each \
         package's tests from that package's own directory, so a relative path \
         resolves under crates/taiyaku-cli/ and finds nothing. Pass an absolute path."
    );
    let source = required("TAIYAKU_ALIAS_SOURCE");
    refuse_unusable("TAIYAKU_ALIAS_SOURCE", &source);
    let value = required("TAIYAKU_ALIAS_VIEW");
    let view = Path::new(&value);
    let Some(parent) = (view.parent()).filter(|parent| view.is_absolute() && parent.is_dir())
    else {
        panic!(
            "TAIYAKU_ALIAS_VIEW={value} is not an absolute path in an existing directory. \
             Pass an absolute path whose parent exists."
        );
    };
    assert!(
        fs::symlink_metadata(view).is_err(),
        "TAIYAKU_ALIAS_VIEW={value} exists. A build never deletes or overwrites: \
         name a path that does not exist yet."
    );
    assert!(
        !inside(&canonical(parent), &canonical(Path::new(&source))),
        "TAIYAKU_ALIAS_VIEW={value} is inside TAIYAKU_ALIAS_SOURCE, so the view would \
         be part of the library it views. Put it outside."
    );
    let text = fs::read_to_string(&map).unwrap_or_else(|e| panic!("TAIYAKU_ALIAS_MAP={map}: {e}"));
    let mut emit = |text: &str| print!("{text}");
    if let Err(why) = run(&text, Path::new(&source), view, &mut emit) {
        panic!("{why}");
    }
}
