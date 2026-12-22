use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use taiyaku_read::test_support::TempDir;

use super::{
    AliasMap, MARKER, Node, build, committed_paths, inside, mark, missing, once, order_report,
    plan, reordered, report, run,
};

/// Finds that overlap: `Ab` and `Abc` start at one place, `bc` and `bcd` one
/// place later, so which wins depends on the place and on the length.
const MAP: &str = "Ab\tX\nAbc\tY\nbc\tZ\nbcd\tQ\n";

fn map(text: &str) -> AliasMap {
    AliasMap::parse(text).unwrap_or_else(|e| panic!("{text:?}: {e}"))
}

fn refused(text: &str) -> String {
    match AliasMap::parse(text) {
        Ok(_) => panic!("{text:?} was accepted"),
        Err(e) => e,
    }
}

#[test]
fn the_longest_find_at_a_place_wins() {
    assert_eq!(map(MAP).alias(b"Abcd"), b"Yd");
}

#[test]
fn the_leftmost_place_wins_over_a_longer_find_later() {
    let overlapping = map(MAP);
    let aliased = overlapping.alias(b"Abcd");
    assert_ne!(aliased, b"AQ");
    assert_eq!(aliased, b"Yd");
    assert_eq!(overlapping.alias(b"xbcd"), b"xQ");
    // `bcd` is no longer than `Abc`, so only a find that is longer pins the
    // leftmost place against one that picks the longest find in the name.
    assert_eq!(map("Ab\tX\nbcde\tQ\n").alias(b"Abcde"), b"Xcde");
}

#[test]
fn replaced_text_is_not_scanned_again() {
    assert_eq!(map("Ab\tbc\nbc\tZ\n").alias(b"Ab"), b"bc");
}

#[test]
fn case_must_match() {
    assert_eq!(map(MAP).alias(b"ABC"), b"ABC");
}

#[test]
fn a_name_that_is_not_utf8_is_aliased() {
    assert_eq!(map(MAP).alias(b"\xffAb"), b"\xffX");
}

#[test]
fn changes_says_whether_a_name_would_change() {
    let map = map(MAP);
    assert!(map.changes(b"zAb"));
    assert!(!map.changes(b"zz"));
}

#[test]
fn the_parse_refuses() {
    for text in ["Ab\n", "Ab\tX\tY\n"] {
        assert!(refused(text).contains("tab"), "{text:?}");
    }
    assert!(refused("\tX\n").contains("empty find"));
    assert!(refused("Ab\tX\nAb\tY\n").contains("same find"));
    for text in ["Ab\tX\r\n", "Ab\r\tX\n", "# a comment\r\nAb\tX\n"] {
        assert!(refused(text).contains("carriage return"), "{text:?}");
    }
    for text in ["", "\n", "# only a comment\n"] {
        assert!(refused(text).contains("no pair"), "{text:?}");
    }
    assert!(refused("\u{feff}Ab\tX\n").contains("byte-order mark"));
    let skipped = map("# a comment\n\nAb\tX\n");
    assert_eq!(skipped.alias(b"Ab"), b"X");
}

#[test]
fn the_parse_refuses_what_a_name_cannot_hold() {
    for text in ["A/b\tX\n", "Ab\tX/Y\n"] {
        assert!(refused(text).contains("slash"), "{text:?}");
    }
    for text in ["A\0b\tX\n", "Ab\tX\0\n"] {
        assert!(refused(text).contains("NUL"), "{text:?}");
    }
    let second = refused("Ab\tX\nCd\tY/Z\n");
    assert!(second.contains("line 2"), "{second}");
    assert!(
        !second.contains("Cd") && !second.contains("Y/Z"),
        "{second}"
    );
}

/// The map every planning test uses.
const PLAN_MAP: &str = "Ab\tXy\n";

/// A source tree holding each file in `files`, a path relative to `root`,
/// whose bytes are its own path so each file reads differently.
fn tree(root: &Path, files: &[&str]) {
    for file in files {
        let path = root.join(file);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, file).unwrap();
    }
}

fn planned(source: &Path, map: &AliasMap) -> Vec<Node> {
    plan(source, map).unwrap_or_else(|e| panic!("plan refused: {e}"))
}

fn plan_refused(source: &Path, map: &AliasMap) -> String {
    match plan(source, map) {
        Ok(nodes) => panic!("plan was accepted: {}", shape(source, &nodes)),
        Err(e) => e,
    }
}

/// A plan as text: `name -> target` for a link, with the target relative to
/// `source`, and `name/[children]` for a directory. Stripping `source` also
/// checks that every target lies under it.
fn shape(source: &Path, nodes: &[Node]) -> String {
    let parts: Vec<String> = nodes
        .iter()
        .map(|node| match node {
            Node::Link { name, target } => {
                let under = target
                    .strip_prefix(source)
                    .unwrap_or_else(|_| panic!("{} is outside the source", target.display()));
                format!("{} -> {}", name.to_string_lossy(), under.display())
            }
            Node::Dir { name, children } => {
                format!("{}/[{}]", name.to_string_lossy(), shape(source, children))
            }
        })
        .collect();
    parts.join(", ")
}

#[test]
fn a_directory_with_no_change_below_is_one_link() {
    let source = TempDir::new("alias-unchanged");
    tree(&source, &["keep/a.cbz"]);
    let nodes = planned(&source, &map(PLAN_MAP));
    assert_eq!(shape(&source, &nodes), "keep -> keep");
}

#[test]
fn a_changed_name_below_makes_a_real_directory() {
    let source = TempDir::new("alias-changed");
    tree(&source, &["s/Ab 1/v01.cbz"]);
    let nodes = planned(&source, &map(PLAN_MAP));
    assert_eq!(shape(&source, &nodes), "s/[Xy 1 -> s/Ab 1]");

    let out = TempDir::new("alias-changed-view");
    let view = out.join("view");
    build(&view, &nodes).unwrap_or_else(|e| panic!("build refused: {e}"));
    assert!(fs::symlink_metadata(view.join("s")).unwrap().is_dir());
    assert!(
        fs::symlink_metadata(view.join("s/Xy 1"))
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert_eq!(
        fs::read(view.join("s/Xy 1/v01.cbz")).unwrap(),
        fs::read(source.join("s/Ab 1/v01.cbz")).unwrap()
    );
    assert!(fs::symlink_metadata(view.join(MARKER)).is_err());
}

#[test]
fn a_symlink_in_the_source_is_linked_not_entered() {
    let source = TempDir::new("alias-loop");
    tree(&source, &["Ab.cbz"]);
    std::os::unix::fs::symlink(".", source.join("loop")).unwrap();
    let nodes = planned(&source, &map(PLAN_MAP));
    assert_eq!(shape(&source, &nodes), "Xy.cbz -> Ab.cbz, loop -> loop");
}

#[test]
fn two_names_that_alias_to_one_refuse() {
    let source = TempDir::new("alias-collision");
    tree(&source, &["Ab", "Xy"]);
    let e = plan_refused(&source, &map(PLAN_MAP));
    let dir = source.display().to_string();
    assert!(e.contains(&dir), "{e}");
    let rest = e.replace(&dir, "");
    assert!(!rest.contains("Ab") && !rest.contains("Xy"), "{e}");
}

#[test]
fn an_aliased_name_that_is_no_name_refuses() {
    for (replacement, label) in [("", "empty"), (".", "dot"), ("..", "dotdot")] {
        let source = TempDir::new(&format!("alias-no-name-{label}"));
        tree(&source, &["s/Ab"]);
        let e = plan_refused(&source, &map(&format!("Ab\t{replacement}\n")));
        let dir = source.join("s").display().to_string();
        assert!(e.contains(&dir), "{label}: {e}");
        assert!(!e.replace(&dir, "").contains("Ab"), "{label}: {e}");
    }
}

#[test]
fn a_view_of_a_view_refuses() {
    let source = TempDir::new("alias-marked");
    tree(&source, &[MARKER, "keep/a.cbz"]);
    let e = plan_refused(&source, &map(PLAN_MAP));
    assert!(e.contains(MARKER), "{e}");
}

#[test]
fn build_refuses_an_existing_path() {
    let source = TempDir::new("alias-existing");
    tree(&source, &["s/Ab 1/v01.cbz"]);
    let nodes = planned(&source, &map(PLAN_MAP));
    let view = TempDir::new("alias-existing-view");
    fs::write(view.join("kept"), b"kept").unwrap();
    assert!(build(&view, &nodes).is_err());
    let left: Vec<_> = fs::read_dir(&view)
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    assert_eq!(left, ["kept"]);
    assert_eq!(fs::read(view.join("kept")).unwrap(), b"kept");
}

#[test]
fn build_counts() {
    let source = TempDir::new("alias-counts");
    tree(&source, &["s/Ab 1/v01.cbz"]);
    let out = TempDir::new("alias-counts-view");
    let counts = build(&out.join("view"), &planned(&source, &map(PLAN_MAP))).unwrap();
    assert_eq!(
        (counts.directories, counts.links, counts.aliased),
        (1, 1, 1)
    );
}

#[test]
fn a_real_directory_whose_name_changes_counts_as_aliased() {
    let source = TempDir::new("alias-counts-dir");
    tree(&source, &["Ab/Ab.cbz"]);
    let nodes = planned(&source, &map(PLAN_MAP));
    assert_eq!(shape(&source, &nodes), "Xy/[Xy.cbz -> Ab/Ab.cbz]");
    let out = TempDir::new("alias-counts-dir-view");
    let counts = build(&out.join("view"), &nodes).unwrap();
    assert_eq!(
        (counts.directories, counts.links, counts.aliased),
        (1, 1, 2)
    );
}

#[test]
fn committed_paths_covers_every_file() {
    let paths = committed_paths();
    let files: Vec<&str> = paths.iter().map(|(file, _)| *file).collect();
    assert_eq!(
        files,
        [
            "manifest.json",
            "chapter_test/members.json",
            "volume_test/members.json",
            "print_test/members.json",
            "print_test/o767_pairs.json",
            "chapter_test/control_pairs.json",
            "volume_test/control_pairs.json",
            "nas_sample.txt",
        ]
    );
    for (file, list) in &paths {
        assert!(!list.is_empty(), "{file} names no path");
        let unique: BTreeSet<&String> = list.iter().collect();
        assert_eq!(unique.len(), list.len(), "{file} lists a path twice");
    }
}

#[test]
fn each_path_is_kept_once_where_it_first_appears() {
    let paths = ["bc", "Ab", "bc", "Abc", "Ab"].map(String::from);
    assert_eq!(once(paths), ["bc", "Ab", "Abc"]);
}

#[test]
fn missing_counts_a_dangling_link() {
    let view = TempDir::new("alias-missing");
    tree(&view, &["kept.cbz", "gone.cbz"]);
    std::os::unix::fs::symlink(view.join("gone.cbz"), view.join("link.cbz")).unwrap();
    fs::remove_file(view.join("gone.cbz")).unwrap();
    let paths = ["kept.cbz", "link.cbz", "absent.cbz"].map(String::from);
    assert_eq!(missing(&view, &paths), ["link.cbz", "absent.cbz"]);
}

#[test]
fn a_file_with_nothing_present_is_one_line() {
    let view = TempDir::new("alias-report-empty");
    let text = report(&view);
    let lines: Vec<&str> = text.lines().collect();
    let at = lines
        .iter()
        .position(|line| line.starts_with("print_test/members.json\tnone present"))
        .unwrap_or_else(|| panic!("no none-present line for print_test/members.json"));
    assert_eq!(
        lines[at],
        "print_test/members.json\tnone present: measured on another library"
    );
    let indented = lines[at + 1..]
        .iter()
        .find(|line| line.starts_with(char::is_whitespace));
    assert_eq!(indented, None);
}

#[test]
fn a_file_with_some_present_lists_what_is_missing() {
    let (_, paths) = committed_paths()
        .into_iter()
        .find(|(file, _)| *file == "nas_sample.txt")
        .unwrap();
    let view = TempDir::new("alias-report-some");
    tree(&view, &[paths[0].as_str()]);
    let text = report(&view);
    let lines: Vec<&str> = text.lines().collect();
    let at = lines
        .iter()
        .position(|line| line.starts_with("nas_sample.txt\t"))
        .unwrap_or_else(|| panic!("no line for nas_sample.txt"));
    assert_eq!(lines[at], format!("nas_sample.txt\t1 of {}", paths.len()));
    let listed: Vec<&str> = lines[at + 1..]
        .iter()
        .map_while(|line| line.strip_prefix("  "))
        .collect();
    assert_eq!(listed, paths[1..]);
}

#[test]
fn a_view_inside_its_source_refuses() {
    let source = Path::new("/x/Ab");
    assert!(inside(source, source), "the source itself");
    assert!(inside(Path::new("/x/Ab/c"), source), "below the source");
    assert!(
        !inside(Path::new("/x/Abc"), source),
        "a sibling whose name shares a prefix"
    );
    assert!(!inside(Path::new("/x"), source), "above the source");
}

#[test]
fn the_marker_refuses_a_path_already_there() {
    let view = TempDir::new("alias-mark-new");
    mark(&view, "new").unwrap_or_else(|e| panic!("mark refused: {e}"));
    assert_eq!(fs::read_to_string(view.join(MARKER)).unwrap(), "new");

    let view = TempDir::new("alias-mark-file");
    fs::write(view.join(MARKER), "kept").unwrap();
    assert!(mark(&view, "new").is_err());
    assert_eq!(fs::read_to_string(view.join(MARKER)).unwrap(), "kept");

    // A root entry of the library that aliases to the marker's name leaves
    // a link to a library file where the marker goes.
    let library = TempDir::new("alias-mark-library");
    fs::write(library.join("Ab.cbz"), "library").unwrap();
    let view = TempDir::new("alias-mark-link");
    std::os::unix::fs::symlink(library.join("Ab.cbz"), view.join(MARKER)).unwrap();
    assert!(mark(&view, "new").is_err());
    assert_eq!(
        fs::read_to_string(library.join("Ab.cbz")).unwrap(),
        "library"
    );
}

/// The sha256 of [`PLAN_MAP`]'s text.
const PLAN_MAP_SHA256: &str = "8d3dc824b54125a5e1bb8459ec6e84af36cfd638a1ca0275d0c4760fe7a06cc7";

#[test]
fn a_run_prints_its_marker_before_writing_it_and_names_no_root() {
    let source = TempDir::new("alias-run");
    tree(&source, &["s/Ab 1/v01.cbz"]);
    let out = TempDir::new("alias-run-view");
    let view = out.join("view");
    let mut printed = String::new();
    run(PLAN_MAP, &source, &view, &mut |text| {
        assert!(
            fs::symlink_metadata(view.join(MARKER)).is_err(),
            "marked before printing"
        );
        printed.push_str(text);
    })
    .unwrap_or_else(|e| panic!("run refused: {e}"));
    assert_eq!(fs::read_to_string(view.join(MARKER)).unwrap(), printed);
    let head = format!("map sha256\t{PLAN_MAP_SHA256}\ndirectories\t1\nlinks\t1\naliased\t1\n");
    assert!(printed.starts_with(&head), "{printed}");
    for root in [source.path(), out.path()] {
        let root = root.to_string_lossy();
        assert!(!printed.contains(&*root), "the output names {root}");
    }
}

/// Aliasing `Ab` to `Zz` moves `Ab1.jpg` from before `Ac1.jpg` to after it,
/// so a run through the view would read those pages in another order. The
/// root and the real directory are each listed, by the path the view gives
/// them.
#[test]
fn a_directory_that_aliasing_reorders_is_listed() {
    let source = TempDir::new("alias-order-changed");
    tree(&source, &["Ab1.jpg", "Ac1.jpg", "Ab/Ab1.jpg", "Ab/Ac1.jpg"]);
    let nodes = planned(&source, &map("Ab\tZz\n"));
    assert_eq!(reordered(&nodes), [".", "Zz"]);
    let text = order_report(&nodes);
    assert_eq!(text, "order changed under aliasing\t2\n  .\n  Zz\n");
    assert!(!text.contains("Ab"), "{text}");
}

#[test]
fn a_directory_whose_order_survives_aliasing_is_not_listed() {
    let source = TempDir::new("alias-order-kept");
    tree(&source, &["d/Ab1.jpg", "d/Ab2.jpg"]);
    let nodes = planned(&source, &map("Ab\tXy\n"));
    assert_eq!(
        shape(&source, &nodes),
        "d/[Xy1.jpg -> d/Ab1.jpg, Xy2.jpg -> d/Ab2.jpg]"
    );
    assert_eq!(reordered(&nodes), Vec::<String>::new());

    // `ab1.jpg` now sorts after `B2.jpg` by bytes but not by `natural_cmp`,
    // which folds case, so only a check by bytes would list it.
    let source = TempDir::new("alias-order-case");
    tree(&source, &["d/Ab1.jpg", "d/B2.jpg"]);
    let nodes = planned(&source, &map("Ab\tab\n"));
    assert_eq!(
        shape(&source, &nodes),
        "d/[ab1.jpg -> d/Ab1.jpg, B2.jpg -> d/B2.jpg]"
    );
    assert_eq!(reordered(&nodes), Vec::<String>::new());
}

/// The count line is printed when it is 0 too, so a report without it is
/// one whose build did not check, not one with nothing to report.
#[test]
fn a_run_reports_the_order_check_when_nothing_reorders() {
    let source = TempDir::new("alias-run-order");
    tree(&source, &["s/Ab 1/v01.cbz"]);
    let out = TempDir::new("alias-run-order-view");
    let view = out.join("view");
    let mut printed = String::new();
    run(PLAN_MAP, &source, &view, &mut |text| printed.push_str(text))
        .unwrap_or_else(|e| panic!("run refused: {e}"));
    assert!(
        printed.contains("\norder changed under aliasing\t0\n"),
        "{printed}"
    );
    assert_eq!(fs::read_to_string(view.join(MARKER)).unwrap(), printed);
}
