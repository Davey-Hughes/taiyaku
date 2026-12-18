use super::*;
use taiyaku_read::test_support::TempDir;

/// A single unparsed candidate (name with no digits) is printed in the
/// inventory table, not silently dropped. This is the case the inventory
/// command exists to catch: a candidate that reached the page threshold and
/// then vanished would hide a parse failure.
#[test]
fn a_single_unparsed_candidate_is_reported() {
    let root = TempDir::new("inventory-unparsed");
    // Create one directory with no volume number in its name, above threshold.
    let unparsed = root.join("extras");
    std::fs::create_dir_all(&unparsed).unwrap();
    for page in 0..70 {
        std::fs::write(unparsed.join(format!("{page}.jpg")), b"x").unwrap();
    }

    let walked = walk(&root, 60).unwrap();

    // Verify the candidate was found.
    assert_eq!(walked.candidates.len(), 1);
    assert_eq!(walked.candidates[0].path.file_name().unwrap(), "extras");

    // Grouped by the same function `command` uses, rather than by a copy of
    // it written here: a copy agrees with itself whatever `command` does.
    let groups = group_by_volume(&walked.candidates, None);

    // The unparsed group (None key) exists with one member.
    assert_eq!(groups.len(), 1);
    assert_eq!(groups[0].0, None);
    assert_eq!(groups[0].1.len(), 1);

    // And it is printed, though a group of one would be skipped if its
    // name had parsed.
    let (volume, copies) = &groups[0];
    assert!(
        should_print_group(*volume, copies.len()),
        "an unparsed group is printed however few copies it has"
    );
    assert!(
        !should_print_group(Some(1), copies.len()),
        "test setup: a group this size only prints because it is unparsed"
    );
}

/// `settled` counts duplicate sets whose copies all share one signature,
/// and it is printed against `duplicated`, so it can never exceed it.
/// `largest == copies` is trivially true for a group of one, so the gate is
/// on the group's size, not on whether its name parsed.
#[test]
fn a_group_of_one_is_not_a_settled_duplicate() {
    assert!(
        !is_settled(1, 1),
        "one copy agreeing with itself is not a settled duplicate set"
    );
    assert!(is_settled(2, 2), "two copies of one signature");
    assert!(!is_settled(2, 1), "two copies, two signatures");
    assert!(!is_settled(3, 2), "two of three share a signature");
}

#[test]
fn a_pattern_overrides_the_default_parse() {
    let pattern = Pattern::parse("第{}巻").unwrap();

    assert_eq!(pattern.find("第69巻"), Some(69));
    assert_eq!(pattern.find("v69"), None, "the literal must match too");
}

#[test]
fn a_pattern_without_a_placeholder_is_refused() {
    let error = Pattern::parse("v").unwrap_err();

    assert!(error.contains("{}"), "unhelpful: {error}");
}

#[test]
fn a_pattern_with_two_placeholders_is_refused() {
    let error = Pattern::parse("v{}-{}").unwrap_err();

    assert!(error.contains("two"), "unhelpful: {error}");
}

/// An empty prefix on a multi-byte name it must match.
#[test]
fn an_empty_prefix_finds_the_number_before_a_multibyte_suffix() {
    let pattern = Pattern::parse("{}巻").unwrap();

    assert_eq!(pattern.find("第69巻"), Some(69));
}

/// The same empty-prefix pattern on a name with no digits at all finds nothing.
#[test]
fn an_empty_prefix_on_a_name_with_no_digits_finds_nothing() {
    let pattern = Pattern::parse("{}巻").unwrap();

    assert_eq!(pattern.find("extras"), None);
}

/// A placeholder with nothing before or after it, on a short name.
#[test]
fn an_empty_pattern_on_a_short_name_finds_nothing() {
    let pattern = Pattern::parse("{}").unwrap();

    assert_eq!(pattern.find("abc"), None);
}

/// The candidate rule: the deepest directory that still holds a whole
/// edition. Stated that way rather than as "a directory that directly holds
/// images" because `docs/sidecar.md` records that some editions nest — a
/// volume split into chapter directories holds no images of its own, and
/// the chapter directories are not what a person means by a copy.
#[test]
fn a_nested_volume_is_one_candidate_not_seven_and_not_zero() {
    let root = TempDir::new("inventory-nested");
    let volume = root.join("v01");
    for chapter in ["c001", "c002", "c003"] {
        let dir = volume.join(chapter);
        std::fs::create_dir_all(&dir).unwrap();
        for page in 0..4 {
            std::fs::write(dir.join(format!("{page}.jpg")), b"x").unwrap();
        }
    }

    let walked = walk(&root, 10).unwrap();
    let paths: Vec<&Path> = walked.candidates.iter().map(|c| c.path.as_path()).collect();
    assert_eq!(paths, vec![volume.as_path()]);
    assert_eq!(walked.candidates[0].pages, 12);
    assert!(
        walked.excluded.is_empty(),
        "chapters are not excluded copies"
    );
}

/// What falls below the threshold is counted and its page range reported,
/// so a threshold that nearly cut something real is visible.
#[test]
fn material_below_the_threshold_is_excluded_and_its_range_recorded() {
    let root = TempDir::new("inventory-short");
    for (name, pages) in [("v01", 12u32), ("jump-24", 3), ("jump-31", 5)] {
        let dir = root.join(name);
        std::fs::create_dir_all(&dir).unwrap();
        for page in 0..pages {
            std::fs::write(dir.join(format!("{page}.jpg")), b"x").unwrap();
        }
    }

    let walked = walk(&root, 10).unwrap();
    assert_eq!(walked.candidates.len(), 1);
    assert_eq!(walked.excluded, vec![3, 5]);
}

/// A symlink pointing back at its own directory must fail at the first revisit
/// with a named symlink-cycle error rather than descending to `MAX_DEPTH` or
/// silently truncating.
#[test]
#[cfg(unix)]
fn a_symlink_cycle_errors_naming_the_cycle_instead_of_a_truncated_ok() {
    let root = TempDir::new("inventory-cycle");
    std::os::unix::fs::symlink(&root, root.join("loop")).unwrap();

    let mut walked = Walked::default();
    let error = totals(&root, &mut walked).unwrap_err();
    assert!(
        error.contains("symlink cycle"),
        "the cycle should be named: {error}"
    );
    assert_eq!(
        walked.dirs, 1,
        "the cycle should fail on its first revisit before descending"
    );
}

/// A two-link-per-level symlink cycle beneath real directories hits `ELOOP`
/// before `MAX_DEPTH`, and must fail with a named symlink-cycle error.
#[test]
#[cfg(unix)]
fn a_two_link_cycle_beneath_real_directories_errors_naming_the_cycle() {
    let root = TempDir::new("inventory-two-link-cycle");
    let mut deepest = root.to_path_buf();
    for level in 1..=11 {
        deepest = deepest.join(format!("d{level:02}"));
    }
    std::fs::create_dir_all(&deepest).unwrap();
    std::os::unix::fs::symlink(".", deepest.join(".hop")).unwrap();
    std::os::unix::fs::symlink(".hop", deepest.join("loop")).unwrap();

    let mut walked = Walked::default();
    let error = totals(&root, &mut walked).unwrap_err();
    assert!(
        error.contains("symlink cycle"),
        "the cycle should be named: {error}"
    );
    assert_eq!(
        walked.dirs, 12,
        "the two-link cycle should fail on its first revisit at d11"
    );
}

/// Mutual symlinks (`a -> b`, `b -> a`) fail `metadata` with `ELOOP`, which
/// must surface as a symlink-cycle error rather than being ignored as non-dirs.
#[test]
#[cfg(unix)]
fn a_direct_symlink_loop_errors_naming_the_cycle() {
    let root = TempDir::new("inventory-direct-loop");
    std::os::unix::fs::symlink("b", root.join("a")).unwrap();
    std::os::unix::fs::symlink("a", root.join("b")).unwrap();

    let mut walked = Walked::default();
    let error = totals(&root, &mut walked).unwrap_err();
    assert!(
        error.contains("symlink cycle"),
        "the cycle should be named: {error}"
    );
}

/// A non-cyclic sibling symlink is walked normally once the ancestor stack
/// pops after finishing the first branch.
#[test]
#[cfg(unix)]
fn a_non_cyclic_sibling_symlink_is_walked_without_cycle_error() {
    let root = TempDir::new("inventory-sibling-link");
    std::fs::create_dir_all(root.join("a")).unwrap();
    std::fs::write(root.join("a/000.jpg"), b"x").unwrap();
    std::fs::create_dir_all(root.join("b")).unwrap();
    std::os::unix::fs::symlink("../a", root.join("b/link")).unwrap();

    let mut walked = Walked::default();
    let measured = totals(&root, &mut walked).unwrap();
    assert_eq!(measured.pages, 2);
}

/// A dangling symlink returns `NotFound` from `metadata` and must not fail as
/// a symlink cycle.
#[test]
#[cfg(unix)]
fn a_dangling_symlink_does_not_error_as_a_cycle() {
    let root = TempDir::new("inventory-dangling");
    std::os::unix::fs::symlink("missing", root.join("broken")).unwrap();
    std::fs::write(root.join("000.jpg"), b"x").unwrap();

    let mut walked = Walked::default();
    let measured = totals(&root, &mut walked).unwrap();
    assert_eq!(measured.pages, 1);
}

/// The inclusive side of the `MAX_DEPTH` ceiling.
///
/// `a_directory_nested_past_the_limit_errors_naming_the_depth` nests past
/// `MAX_DEPTH`, where `>`, `>=` and `==` all refuse alike; this test pins
/// the exact `MAX_DEPTH` boundary so a directory nested to the ceiling is
/// walked in full rather than refused.
#[test]
fn a_directory_nested_exactly_to_the_limit_is_walked_rather_than_refused() {
    let root = TempDir::new("inventory-at-limit");
    // The root is depth zero, so `MAX_DEPTH` directories below it put the
    // deepest one exactly at the ceiling.
    let mut deepest = root.to_path_buf();
    for level in 0..MAX_DEPTH {
        deepest = deepest.join(format!("d{level}"));
    }
    std::fs::create_dir_all(&deepest).unwrap();
    std::fs::write(deepest.join("000.jpg"), b"x").unwrap();

    let mut walked = Walked::default();
    let measured = totals(&root, &mut walked);
    let measured = measured.expect("32 levels is at the ceiling, not past it");
    assert_eq!(measured.pages, 1, "the page at the bottom is counted");
    assert_eq!(
        walked.dirs,
        MAX_DEPTH as usize + 1,
        "every directory on the way down, and the root"
    );
}

/// A non-cyclic directory tree nested past `MAX_DEPTH` errors naming the
/// depth ceiling rather than being walked without bound.
#[test]
fn a_directory_nested_past_the_limit_errors_naming_the_depth() {
    let root = TempDir::new("inventory-deep");
    let mut deepest = root.to_path_buf();
    for level in 0..(MAX_DEPTH + 5) {
        deepest = deepest.join(format!("d{level}"));
    }
    std::fs::create_dir_all(&deepest).unwrap();

    let mut walked = Walked::default();
    let error = totals(&root, &mut walked).unwrap_err();
    assert!(
        error.contains(&MAX_DEPTH.to_string()),
        "the depth ceiling should be named: {error}"
    );
}

/// Both halves of `find`'s match have to hold at the same position, and the
/// scan must carry on past a place where only one of them does. `v` is an
/// ordinary letter as well as a volume marker, and a name that contains one
/// before the real one is not a name with no number in it.
#[test]
fn a_prefix_not_followed_by_digits_does_not_end_the_scan() {
    let pattern = Pattern::parse("v{}").unwrap();

    assert_eq!(pattern.find("one-piece-v-tankoubon-v069"), Some(69));
    assert_eq!(pattern.find("no-digits-at-all"), None);
}

/// A numbered volume with one copy is not printed: one copy is not a
/// duplicate, and this is a table of duplicates. The unparsed group is the
/// exception, and it is the only one.
#[test]
fn a_numbered_volume_prints_only_once_it_has_more_than_one_copy() {
    assert!(
        !should_print_group(Some(7), 1),
        "one copy of volume 7 is not a duplicate"
    );
    assert!(should_print_group(Some(7), 2));
    assert!(
        should_print_group(None, 1),
        "an unparsed name is printed however few copies it has"
    );
}

/// The range of what fell short, printed twice in two formats from one
/// measurement.
#[test]
fn the_excluded_range_spans_what_fell_short_of_the_threshold() {
    assert_eq!(excluded_span(&[3, 5, 28]), Some((3, 28)));
    assert_eq!(
        excluded_span(&[7]),
        Some((7, 7)),
        "one exclusion is its own range"
    );
    assert_eq!(excluded_span(&[]), None, "nothing fell short");
}

/// Copies of one volume land in one group; a name that parses to nothing
/// gets its own group, at the end, rather than joining somebody else's.
#[test]
fn candidates_group_by_volume_number_with_unparsed_names_last() {
    let candidates: Vec<Candidate> = ["v02-a", "extras", "v01-a", "v01-b"]
        .iter()
        .map(|name| Candidate {
            path: PathBuf::from(name),
            pages: 100,
        })
        .collect();

    let grouped: Vec<(Option<u32>, usize)> = group_by_volume(&candidates, None)
        .iter()
        .map(|(volume, copies)| (*volume, copies.len()))
        .collect();

    assert_eq!(grouped, vec![(Some(1), 2), (Some(2), 1), (None, 1)]);
}

/// What the signature column counts: the size of the largest set of copies
/// that agree, not the size of any other set.
///
/// Three distinct copies is the case that separates it from its inverse.
/// With two copies of one signature and one of another, "how many agree"
/// and "how many disagree with the odd one out" are both 2, and a test
/// built on that shape cannot tell the two apart.
#[test]
fn agreement_counts_the_copies_sharing_the_most_common_signature() {
    let digests = |all: &[&str]| all.iter().map(|d| (*d).to_string()).collect::<Vec<_>>();

    assert_eq!(agreement(&digests(&["a", "b", "c"])), 1, "all distinct");
    assert_eq!(agreement(&digests(&["a", "a", "b", "c"])), 2, "two of four");
    assert_eq!(agreement(&digests(&["a", "a", "a"])), 3, "identical");
    assert_eq!(agreement(&[]), 1, "nothing to disagree about");
}

/// The signature column, which is the whole verdict on a duplicate set.
#[test]
fn the_signature_column_says_what_the_copies_agree_on() {
    let row = |copies, largest| Row {
        volume: Some(1),
        copies,
        largest,
        paths: Vec::new(),
    };

    assert_eq!(row(3, 1).column(), "distinct");
    assert_eq!(row(3, 3).column(), "identical");
    assert_eq!(row(3, 2).column(), "2 of 3");
}

/// The footer's two numbers, and the relationship between them: `settled`
/// is printed against `duplicated` as its denominator, so a table where it
/// exceeded that would be reporting a fraction of more than one whole.
#[test]
fn the_footer_counts_duplicated_sets_and_the_settled_ones_among_them() {
    let row = |copies, largest| Row {
        volume: Some(1),
        copies,
        largest,
        paths: Vec::new(),
    };
    let table = [
        row(1, 1), // the unparsed group: printed, but not a duplicate
        row(2, 2), // two copies of one signature: duplicated and settled
        row(3, 2), // three copies, two agreeing: duplicated, not settled
    ];

    assert_eq!(counts(&table), (2, 1));
    assert_eq!(counts(&[]), (0, 0));
}

/// A group that is not printed is not signed and not counted. Reading the
/// pages of every single-copy volume to decide it is not a duplicate is
/// work for a line nobody sees.
#[test]
fn only_the_groups_worth_printing_become_rows() {
    let root = TempDir::new("inventory-rows");
    // Two identical copies of volume 1, one of volume 2, one unparsed.
    for name in ["v01-a", "v01-b", "v02-only", "extras"] {
        let dir = root.join(name);
        std::fs::create_dir_all(&dir).unwrap();
        for page in 0..12 {
            std::fs::write(dir.join(format!("{page:03}.jpg")), b"x").unwrap();
        }
    }

    let walked = walk(&root, 10).unwrap();
    let groups = group_by_volume(&walked.candidates, None);
    let table = rows(&groups).unwrap();
    assert_eq!(groups.len(), 3, "volume 2 is a group, it is just not a row");
    let shape: Vec<(Option<u32>, usize, usize)> = table
        .iter()
        .map(|row| (row.volume, row.copies, row.largest))
        .collect();
    assert_eq!(shape, vec![(Some(1), 2, 2), (None, 1, 1)]);
    assert_eq!(counts(&table), (1, 1), "one duplicate set, and it agrees");
}

/// The first argument is the directory to walk, and it is recognised by
/// *not* being a flag. A filter that kept flags instead would refuse every
/// real invocation with "needs a directory to walk", which reads as the
/// user's mistake rather than the command's.
#[test]
fn the_command_walks_the_directory_it_is_given() {
    let root = TempDir::new("inventory-command");
    for name in ["v01-a", "v01-b"] {
        let dir = root.join(name);
        std::fs::create_dir_all(&dir).unwrap();
        for page in 0..12 {
            std::fs::write(dir.join(format!("{page:03}.jpg")), b"x").unwrap();
        }
    }

    let walked = command(&[
        root.to_string_lossy().to_string(),
        "--min-pages".to_string(),
        "10".to_string(),
    ]);
    let refused = command(&["--min-pages".to_string(), "10".to_string()]);
    walked.expect("an argument that is not a flag is the directory to walk");
    assert!(
        refused.unwrap_err().contains("needs a directory"),
        "a run with no directory says so"
    );
}
