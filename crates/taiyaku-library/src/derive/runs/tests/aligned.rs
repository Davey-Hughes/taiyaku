//! Align suggestions in a title split into runs: what the list marks, what a
//! row offers and what its preview says, against what the derive then does.
//! Each asks the join step, which ranks a volume by the work it would be
//! written to, so by which run a lost book is of.

use super::*;
use crate::derive::Refusal;
use crate::preview::{Grouping, grouping_with_spares};
use crate::suggestions::{self, Blocked, Listing, NoSeries, WaysOut};

/// Files of 2014's run. Those with an edition's name have its key.
const SECOND: &str = "X-Force/X-Force v02 (2014).cbz";
const SIXTH_RAW: &str = "X-Force/X-Force v06 - Raw (2015).cbz";
const SIXTH_FRENCH: &str = "X-Force/X-Force v06 - French (2015).cbz";
const SEVENTH_KOREAN: &str = "X-Force/X-Force v07 - Korean (2016).cbz";
/// A raw of another title.
const CABLE: &str = "Cable/Cable v06.cbz";

/// The digest of `file` in `root`'s directory, its pages all read.
fn whole(conn: &Connection, root: &scan::Root, file: &str) -> String {
    let sha256 = taiyaku_read::member_digest(&root.path.join(file)).expect("hashes it");
    read(conn, &sha256, "whole");
    sha256
}

/// A rule for each edition a file's name can give.
fn keyed_by_name(conn: &Connection) {
    for (name, key) in [("Raw", "ja"), ("French", "fr"), ("Korean", "ko")] {
        sql(
            conn,
            &format!(
                "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
                 VALUES (100, 'regex', '- {name}', 'name', '{key}')"
            ),
        );
    }
}

/// The open pairs, by id, each with why the list says an accept cannot apply.
fn marks(conn: &Connection) -> BTreeMap<i64, Option<Refusal>> {
    let listed = suggestions::volumes(conn, Listing::Open).expect("lists Open");
    let marks = suggestions::cannot_apply(conn, &listed).expect("reads the marks");
    listed
        .iter()
        .map(|pair| (pair.id, marks.get(&pair.id).map(|mark| mark.why)))
        .collect()
}

/// The two open pairs of [`beside_a_lost_book`].
struct Open {
    /// 2014's volume 2 and the Korean volume 7, which a rule holds in the run.
    seventh: i64,
    /// Another title's raw and the French of volume 6, which has a raw.
    raw: i64,
}

/// 2002's volume 2 was lost as the title split, so its work, the oldest at
/// number 2, is left in the series 2014's run took. 2014's own volume 2 came
/// then, and is on the work of its volume 6 by a pair at the bar, so nothing but
/// that lost book is at its address.
fn beside_a_lost_book(conn: &Connection, tree: &Path) -> Open {
    keyed_by_name(conn);
    let [early, later] = x_force_whole(conn, tree);
    let lost = read_by(conn, 11, EARLY[1]);
    added(conn, &later, &[SIXTH_RAW, SIXTH_FRENCH, SEVENTH_KOREAN]);
    let cable = walked(conn, tree, "c", &[CABLE], Some("ja"));
    derived(conn);
    taken(conn, &early, &[EARLY[1]]);
    added(conn, &later, &[FIRST_OF_2014, SECOND]);
    let [second, sixth, french, seventh] =
        [SECOND, SIXTH_RAW, SIXTH_FRENCH, SEVENTH_KOREAN].map(|file| whole(conn, &later, file));
    let raw = whole(conn, &cable, CABLE);
    pair(conn, &second, &sixth, 0.95);
    derived(conn);
    a_rule_files(conn, "v07", "X-Force (2014)");
    derived(conn);

    let on = |file: &str| -> i64 {
        let named = format!(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE '%/{file}'"
        );
        scalar(conn, &named)
    };
    assert_eq!(on(SECOND), on(SIXTH_RAW), "the fixture: {:?}", books(conn));
    assert!(lost < on(SIXTH_RAW) && lost < on(SEVENTH_KOREAN));
    let left = format!(
        "SELECT count(*) FROM work w JOIN series s ON s.id = w.series_id
          WHERE w.id = {lost} AND w.volume = 2 AND w.missing_since IS NOT NULL
            AND s.sort_title = 'X-Force (2014)'"
    );
    assert_eq!(scalar(conn, &left), 1, "the fixture: the lost book's work");
    Open {
        seventh: pair(conn, &second, &seventh, 0.70),
        raw: pair(conn, &raw, &french, 0.70),
    }
}

/// Where each file is once the moves of the preview of `id` are made.
fn foretold(conn: &Connection, id: i64) -> Grouping {
    let preview = suggestions::preview(conn, id).expect("previews");
    assert!(!preview.moves.is_empty(), "{:?}", preview.reason);
    let mut files = grouping_with_spares(conn).expect("reads where the files are");
    for moved in preview.moves {
        files.insert(moved.path, moved.after);
    }
    files
}

/// Volume 2 has no work of its own, so it is the one to move, which nothing
/// stops. By the lost book's work it would be the older, and the rule would hold
/// volume 7 where it is.
#[test]
fn a_lost_book_of_another_run_marks_no_pair() {
    let tree = crate::tests::tempdir("aligned-mark");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let open = beside_a_lost_book(&conn, tree.path());

    assert_eq!(
        marks(&conn),
        BTreeMap::from([(open.seventh, None), (open.raw, Some(Refusal::KeyTaken))])
    );
    let foretold = foretold(&conn, open.seventh);
    let accepted = suggestions::accept(&conn, open.seventh, None).expect("accepts");
    assert_eq!(accepted, crate::proposals::Offer::Made(()));
    settled(&mut conn);

    assert_eq!(grouping_with_spares(&conn), Ok(foretold));
    let listed = suggestions::volumes(&conn, Listing::Accepted).expect("lists Accepted");
    assert_eq!(listed.len(), 1);
    assert!(listed[0].in_effect, "{:?}", books(&conn));
}

/// Volume 6 keeps volume 2 whatever holds it, so the rule that makes the raw a
/// copy of its raw moves that file alone. By the lost book's work volume 2
/// would be the older, and the rule would part the two.
#[test]
fn a_lost_book_of_another_run_withholds_no_series() {
    let tree = crate::tests::tempdir("aligned-rule");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let open = beside_a_lost_book(&conn, tree.path());

    let explained = suggestions::explain(&conn, open.raw).expect("explains");
    assert_eq!(explained.preview.moves, []);
    let Some(Blocked::KeyTaken { moving, ways, .. }) = explained.blocked else {
        panic!("{:?}", explained.blocked);
    };
    assert_eq!(ways.set_series.as_deref(), Ok("X-Force (2014)"));

    let before = grouping_with_spares(&conn).expect("reads where the files are");
    let pattern = ways.pattern.expect("a pattern");
    sql(
        &conn,
        &format!(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             VALUES (100, {}, 'prefix', '{pattern}', 'path', 'X-Force (2014)')",
            moving.root_id.expect("its directory"),
        ),
    );
    settled(&mut conn);

    let after = grouping_with_spares(&conn).expect("reads where the files are");
    let moved: Vec<&String> = (before.iter())
        .filter(|(path, at)| after.get(*path) != Some(*at))
        .map(|(path, _)| path)
        .collect();
    assert_eq!(moved, [&moving.path], "{:?}", books(&conn));
    let raw = SIXTH_RAW.rsplit('/').next().expect("its name");
    let [copy, shown] = [&moving.path, &format!("/{raw}")].map(|path| {
        let at = after.iter().find(|(file, _)| file.ends_with(path.as_str()));
        at.expect("a file held").1
    });
    assert_eq!(copy, shown, "a copy of volume 6's raw");
}

/// A file that splits the title is hashed and no derive has renamed its series
/// yet. The list, on a connection that refuses a write, marks nothing until one
/// has, and an opened row leaves the name to it. A mark made of the row's old
/// name would take the title for the newer series, so 2014's held volume 5 for
/// the one to move.
#[test]
fn a_series_waiting_for_its_runs_name_is_read_and_not_renamed() {
    const FOURTH_RAW: &str = "X-Force/X-Force v04 - Raw (2014).cbz";
    const ORIGINALS: [&str; 2] = ["Cable/Cable v04.cbz", "Cable/Cable v05.cbz"];
    let tree = crate::tests::tempdir("aligned-waiting");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    keyed_by_name(&conn);
    let [_, later] = x_force_whole(&conn, tree.path());
    added(&conn, &later, &[FOURTH_RAW]);
    let cable = walked(&conn, tree.path(), "c", &ORIGINALS, Some("ja"));
    derived(&conn);
    let [taken, held] = [(LATER[1], ORIGINALS[0]), (LATER[2], ORIGINALS[1])]
        .map(|(file, raw)| [whole(&conn, &later, file), whole(&conn, &cable, raw)])
        .map(|[file, raw]| pair(&conn, &file, &raw, 0.70));
    sql(
        &conn,
        "UPDATE work SET volume_hand = 5 WHERE id = (
             SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
              WHERE m.path LIKE '%/X-Force v05 (2015).cbz')",
    );
    let marked = BTreeMap::from([(taken, Some(Refusal::KeyTaken)), (held, None)]);
    assert_eq!(marks(&conn), marked, "the fixture");
    added(&conn, &later, &[FIRST_OF_2014]);
    let first = taiyaku_read::member_digest(&later.path.join(FIRST_OF_2014)).expect("hashes it");
    sql(
        &conn,
        &format!("UPDATE scan_entry SET sha256 = '{first}' WHERE rel_path = '{FIRST_OF_2014}'"),
    );
    let before = rows(&conn);

    conn.pragma_update(None, "query_only", true)
        .expect("refuses every write");
    let waiting = marks(&conn);
    conn.pragma_update(None, "query_only", false)
        .expect("takes writes again");
    let explained = suggestions::explain(&conn, taken).expect("explains");

    assert_eq!(waiting, BTreeMap::from([(taken, None), (held, None)]));
    assert!(matches!(explained.blocked, Some(Blocked::KeyTaken { .. })));
    assert_eq!(rows(&conn), before, "a series renamed by a reader");
    derived(&conn);
    assert_ne!(rows(&conn), before, "the fixture: the derive renames it");
    assert_eq!(marks(&conn), marked);
}

/// A French volume of X-Force, which keeps a rule off its whole directory.
const THIRD_FRENCH: &str = "X-Force/X-Force v03 - French (2014).cbz";

/// The rule a row's first way out fills in, as its editor saves it, and the
/// ways it is one of: `moving`, of the last of `directories`, is paired with
/// the French edition of Cable's volume of its number, whose other edition holds
/// its key.
fn key_way(
    conn: &Connection,
    tree: &Path,
    directories: &[&[&str]],
    moving: &str,
) -> (i64, WaysOut, rules::NewRule) {
    keyed_by_name(conn);
    let (_, number) = moving.split_once(" v").expect("a volume");
    let volume = format!("Cable/Cable v{}", &number[..2]);
    let [english, french] = ["", " - French"].map(|name| format!("{volume}{name}.cbz"));
    let cable = walked(conn, tree, "cable", &[&english, &french], None);
    derived(conn);
    let roots: Vec<scan::Root> = (0..)
        .zip(directories)
        .map(|(n, files): (u32, _)| walked(conn, tree, &format!("comics-{n}"), files, None))
        .collect();
    derived(conn);
    let french = whole(conn, &cable, &french);
    let other = whole(conn, roots.last().expect("a directory"), moving);
    let id = pair(conn, &french, &other, 0.70);

    let explained = suggestions::explain(conn, id).expect("explains");
    let Some(Blocked::KeyTaken { moving, ways, .. }) = explained.blocked else {
        panic!("{:?}: {:?}", explained.blocked, books(conn));
    };
    assert_eq!(moving.sha256, other, "the fixture: X-Force's file moves");
    let rule = rules::NewRule {
        ordinal: None,
        enabled: true,
        root_id: moving.root_id,
        kind: rules::RuleKind::Prefix,
        pattern: ways.pattern.clone().expect("a rule is offered"),
        match_on: rules::MatchOn::Path,
        set_edition_key: Some(ways.suggested_key.clone()),
        set_kind: None,
        set_language: None,
        set_series: None,
        note: None,
    };
    (id, ways, rule)
}

/// The names X-Force's files read, before `rule` and once it is saved and
/// derived.
fn x_force_before_and_after(conn: &Connection, rule: &rules::NewRule) -> [BTreeSet<String>; 2] {
    let names = || -> BTreeSet<String> {
        let mut shelf = shelf(conn);
        shelf.remove("Cable");
        shelf.into_keys().collect()
    };
    let before = names();
    rules::create(conn, rule).expect("saves the rule");
    derived(conn);
    [before, names()]
}

fn series<const N: usize>(names: [&str; N]) -> BTreeSet<String> {
    names.map(str::to_owned).into()
}

/// A key of its own for one run's files leaves the other run alone under the
/// old key, so nothing restarts and the title is one series again: its two
/// volumes 1 become two editions of one. The way out says so, whether its rule
/// matches the run's directory or its volume 1 alone. The series the other way
/// would set moves the run it does not match, so that way is not offered.
#[test]
fn a_way_out_that_ends_a_split_names_the_title() {
    let directory: &[&str] = &[FIRST_OF_2014, SECOND];
    let file_alone: &[&str] = &[FIRST_OF_2014, THIRD_FRENCH];
    for (later, moving, pattern) in [
        (directory, SECOND, "X-Force/"),
        (file_alone, FIRST_OF_2014, FIRST_OF_2014),
    ] {
        let tree = crate::tests::tempdir("aligned-ends-split");
        let library = store();
        let conn = library.conn();
        let (_, ways, rule) = key_way(&conn, tree.path(), &[&EARLY, later], moving);

        assert_eq!(ways.pattern.as_deref(), Some(pattern));
        assert_eq!(ways.ends_split.as_deref(), Some("X-Force"), "{pattern}");
        assert_eq!(ways.set_series, Err(NoSeries::Unmatched), "{pattern}");
        assert_eq!(
            x_force_before_and_after(&conn, &rule),
            [
                series(["X-Force (2002)", "X-Force (2014)"]),
                series(["X-Force"])
            ],
            "{pattern}: what the derive then does"
        );
    }
}

/// A title whose runs stay two after the rule is not named, as saying they
/// become one series would be untrue: where a volume 1 of 2014 that the rule
/// does not match still stands beside 2002's, and where two other runs do.
#[test]
fn a_way_out_that_leaves_a_split_names_no_title() {
    let file_alone: &[&[&str]] = &[&EARLY, &[FIRST_OF_2014, SECOND, THIRD_FRENCH]];
    let third_run: &[&[&str]] = &[
        &EARLY,
        &[FIRST_OF_2014],
        &["X-Force/X-Force v01 (2019).cbz"],
    ];
    for (directories, moving, pattern) in [
        (file_alone, SECOND, SECOND),
        (third_run, third_run[2][0], "X-Force/"),
    ] {
        let tree = crate::tests::tempdir("aligned-keeps-split");
        let library = store();
        let conn = library.conn();
        let (_, ways, rule) = key_way(&conn, tree.path(), directories, moving);

        assert_eq!(ways.pattern.as_deref(), Some(pattern));
        assert_eq!(ways.ends_split, None, "{pattern}");
        let [_, after] = x_force_before_and_after(&conn, &rule);
        assert!(
            after.is_superset(&series(["X-Force (2002)", "X-Force (2014)"])),
            "{pattern}: what the derive then does: {after:?}"
        );
    }
}

/// A title in two directories that repeats no volume was never split.
#[test]
fn a_way_out_in_a_title_that_never_split_names_none() {
    let tree = crate::tests::tempdir("aligned-no-split");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let directories: &[&[&str]] = &[
        &["X-Force/X-Force v03 (2002).cbz"],
        &[FIRST_OF_2014, SECOND],
    ];
    let (_, ways, rule) = key_way(&conn, tree.path(), directories, SECOND);

    assert_eq!(ways.ends_split, None);
    assert_eq!(
        x_force_before_and_after(&conn, &rule),
        [series(["X-Force"]), series(["X-Force"])]
    );
}

/// The rule is tried on the preview's own copy: with another connection's write
/// under way and no wait allowed the row still names the title, and the store
/// has no rule and no series it had not.
#[test]
fn a_way_out_that_ends_a_split_is_tried_away_from_the_store() {
    let tree = crate::tests::tempdir("aligned-split-writer");
    let library = Library::open(&tree.path().join("library.db")).expect("open");
    let mut conn = library.conn();
    let directories: &[&[&str]] = &[&EARLY, &[FIRST_OF_2014, SECOND]];
    let (id, ways, _) = key_way(&conn, tree.path(), directories, SECOND);
    let held = |conn: &Connection| {
        (
            rules::read(conn).expect("reads the rules").0.len(),
            rows(conn),
            grouping_with_spares(conn),
        )
    };
    let before = held(&conn);
    let writer = library.working().expect("a second connection");
    writer
        .execute_batch("BEGIN IMMEDIATE")
        .expect("another write is under way");
    conn.busy_timeout(Duration::ZERO)
        .expect("waits for no lock");

    let (commits, explained) = commits_during(&mut conn, |conn| suggestions::explain(conn, id));

    let Some(Blocked::KeyTaken { ways: again, .. }) = explained.expect("explains").blocked else {
        panic!("not a taken key");
    };
    assert_eq!(again.ends_split.as_deref(), Some("X-Force"));
    assert_eq!(again, ways);
    assert_eq!((commits, held(&conn)), (0, before));
}
