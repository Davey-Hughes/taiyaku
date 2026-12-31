use std::collections::{BTreeMap, BTreeSet, HashMap};

use rusqlite::{Connection, OptionalExtension as _};
use taiyaku_core::PageRange;

use crate::chapter_matches::{self, ChapterMark, Kind, NewChapterPair};
use crate::derive::joins::tests::{
    RAW, Shelf, VOLUMES, digest, english_and_raw_at, holder, pair, read,
};
use crate::derive::tests::commits_during;
use crate::follow::tests::table;
use crate::matches::{self, Decision, NewPair, State};
use crate::preview::{Placement, grouping, grouping_with_spares};
use crate::proposals::Offer;
use crate::scan::tests::{write_archive, write_sized};
use crate::scan::{self, InLibrary, Root};
use crate::suggestions::{
    self, Blocked, Detail, Listing, Moved, NoSeries, Preview, Side, VolumeSuggestion, page_pairs,
    ways,
};
use crate::{Library, derive, hand, libraries, librarydoc, proposal_processing, rules};

/// One series spelled the two ways the copies design names (its §4), which
/// fold equal.
const SPACED: &str = "Kaguya-sama Zunousen";
const UNDERSCORED: &str = "Kaguya-sama_Zunousen";

/// What each listing holds when none holds a pair: Open, Accepted, Dismissed.
const NOWHERE: [Vec<i64>; 3] = [Vec::new(), Vec::new(), Vec::new()];

/// A label as `Shelf`'s directories take one: key, edition kind and language.
type Label = (&'static str, &'static str, &'static str);

/// Volume `n` of `series` in a directory of its own, as
/// [`english_and_raw_at`] files its two, so no directory follows another.
fn volume(series: &str, n: u32) -> String {
    format!("{series}/v{n:02}/{series} v{n:02}.cbz")
}

/// Each directory, by name, library and label, holding its files, added
/// and scanned, then derived once and every file read whole, nothing paired:
/// [`english_and_raw_at`]'s way of building a store, with any directories.
fn shelved(shelf: &Shelf, conn: &Connection, dirs: &[(&str, &str, Label, &[String])]) -> Vec<Root> {
    let roots: Vec<Root> = dirs
        .iter()
        .map(|&(name, library, label, files)| {
            let files: Vec<&str> = files.iter().map(String::as_str).collect();
            shelf.directory(conn, name, library, label, &files)
        })
        .collect();
    derive::derive(conn).expect("derives");
    for (root, &(_, _, _, files)) in roots.iter().zip(dirs) {
        for file in files {
            read(conn, &digest(conn, root, file), "whole");
        }
    }
    roots
}

/// English Oshi volumes 1 to `n` under `Volumes` and raw Oshinoko volumes 1
/// to `n` under `Raw`, both of Manga, as [`shelved`] builds them.
fn english_and_originals(shelf: &Shelf, conn: &Connection, n: u32) -> (Root, Root) {
    let english: Vec<String> = (1..=n).map(|n| volume("Oshi", n)).collect();
    let originals: Vec<String> = (1..=n).map(|n| volume("Oshinoko", n)).collect();
    let [volumes, raw] = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &english),
            ("Raw", "Manga", RAW, &originals),
        ],
    )
    .try_into()
    .expect("two directories");
    (volumes, raw)
}

/// The digests of English volume `n` and its raw, from [`english_and_originals`].
fn volume_pair(conn: &Connection, (volumes, raw): &(Root, Root), n: u32) -> (String, String) {
    (
        digest(conn, volumes, &volume("Oshi", n)),
        digest(conn, raw, &volume("Oshinoko", n)),
    )
}

/// What a listing shows of `file` under `root`, a member of the one work
/// holding it, in `series` at volume `n` under `label`, with the three
/// pages and three slots [`pair`] stores for each side.
fn side(conn: &Connection, root: &Root, file: &str, series: &str, n: f64, label: Label) -> Side {
    let sha256 = digest(conn, root, file);
    let work_id = holder(conn, &sha256);
    Side {
        slug: slug(conn, work_id),
        sha256,
        work_id,
        series: series.to_owned(),
        volume: Some(n),
        volume_end: None,
        key: label.0.to_owned(),
        kind: Some(label.1.to_owned()),
        path: root.path.join(file).to_string_lossy().into_owned(),
        pages: 3,
        slots: 3,
    }
}

fn slug(conn: &Connection, work_id: i64) -> String {
    conn.query_row("SELECT slug FROM work WHERE id = ?1", [work_id], |r| {
        r.get(0)
    })
    .unwrap_or_else(|e| panic!("work {work_id}'s slug: {e}"))
}

/// The pairs `listing` holds, in its order.
fn listed(conn: &Connection, listing: Listing) -> Vec<i64> {
    suggestions::volumes(conn, listing)
        .unwrap_or_else(|e| panic!("lists {listing:?}: {e}"))
        .iter()
        .map(|suggestion| suggestion.id)
        .collect()
}

/// The pairs each listing holds: Open, Accepted, Dismissed.
fn everywhere(conn: &Connection) -> [Vec<i64>; 3] {
    [Listing::Open, Listing::Accepted, Listing::Dismissed].map(|listing| listed(conn, listing))
}

/// Pair `id` decided `decision` at `at`, as an admin's Accept or Dismiss
/// stores it.
fn decided(conn: &Connection, id: i64, decision: Option<Decision>, at: &str) {
    assert_eq!(
        conn.execute(
            "UPDATE content_match SET decision = ?2, decided_at = ?3 WHERE id = ?1",
            rusqlite::params![id, decision.map(Decision::as_str), at],
        ),
        Ok(1),
        "decides pair {id}"
    );
}

/// A rule giving every raw's file the English series' name.
fn originals_named_oshi(conn: &Connection) {
    rules::create(
        conn,
        &rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: rules::RuleKind::Prefix,
            pattern: "Oshinoko/".to_owned(),
            match_on: rules::MatchOn::Path,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: Some("Oshi".to_owned()),
            note: None,
        },
    )
    .expect("adds the rule");
}

/// The English volume and its raw, each on a work of its own and paired at
/// 0.70, are one open suggestion, `a` the smaller digest (spec §1); a second
/// pair at 0.65 lists after it, by V (call 10).
#[test]
fn an_undecided_pair_under_the_bar_is_open() {
    let shelf = Shelf::new("suggestions-open");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (volumes, raw) = english_and_originals(&shelf, &conn, 2);
    let english = side(&conn, &volumes, &volume("Oshi", 1), "Oshi", 1.0, VOLUMES);
    let japanese = side(&conn, &raw, &volume("Oshinoko", 1), "Oshinoko", 1.0, RAW);
    assert_ne!(english.work_id, japanese.work_id, "the fixture: two works");
    let id = pair(&conn, &english.sha256, &japanese.sha256, 0.70);
    let (a, b) = if english.sha256 < japanese.sha256 {
        (english, japanese)
    } else {
        (japanese, english)
    };

    assert_eq!(
        suggestions::volumes(&conn, Listing::Open),
        Ok(vec![VolumeSuggestion {
            id,
            v: 0.70,
            long_paired: 3,
            a,
            b,
            decided_at: None,
            in_effect: false,
        }]),
        "one open suggestion, a the smaller digest"
    );
    assert_eq!(suggestions::count(&conn, Listing::Open), Ok(1));

    let (en2, ja2) = volume_pair(&conn, &(volumes, raw), 2);
    let second = pair(&conn, &en2, &ja2, 0.65);
    assert_eq!(
        listed(&conn, Listing::Open),
        [id, second],
        "the higher V first"
    );
    assert_eq!(suggestions::count(&conn, Listing::Open), Ok(2));
}

/// A pair at the bar applies by itself, so it is no suggestion.
#[test]
fn a_pair_at_the_bar_is_not_a_suggestion() {
    let shelf = Shelf::new("suggestions-at-bar");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, _, id) = english_and_raw_at(&shelf, &conn, matches::BAR);

    assert_eq!(everywhere(&conn), NOWHERE, "pair {id} at the bar");
    assert_eq!(suggestions::count(&conn, Listing::Open), Ok(0));
}

/// V as the screens and the command line show it, to two decimals: `{:.2}`
/// and the web's `toFixed(2)` round a double's exact value alike, and no
/// double this close to 0.645 is a tie.
fn shown(v: f64) -> String {
    format!("{v:.2}")
}

/// The double just under [`suggestions::OPEN_THRESHOLD`].
fn under_the_threshold() -> f64 {
    f64::from_bits(suggestions::OPEN_THRESHOLD.to_bits() - 1)
}

/// The Open threshold is the owner's 0.65 as V is shown (call 7): a pair shown as
/// 0.65 is listed and counted, one shown as 0.64 is neither, and the count is
/// the listing's length.
#[test]
fn the_open_threshold_is_v_065_as_shown() {
    let shelf = Shelf::new("suggestions-threshold");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = english_and_originals(&shelf, &conn, 3);
    let at = suggestions::OPEN_THRESHOLD;
    assert_eq!(
        [shown(at), shown(under_the_threshold())],
        ["0.65", "0.64"],
        "the threshold and the double under it, as shown"
    );
    let [higher, at_threshold, under] =
        [(1, 0.70), (2, at), (3, under_the_threshold())].map(|(n, v)| {
            let (en, ja) = volume_pair(&conn, &shelved, n);
            pair(&conn, &en, &ja, v)
        });

    assert_eq!(
        listed(&conn, Listing::Open),
        [higher, at_threshold],
        "0.70 and 0.65 as shown, not 0.64"
    );
    assert_eq!(suggestions::count(&conn, Listing::Open), Ok(2), "as listed");
    assert_eq!(suggestions::open_volume(&conn, under), Ok(None));
    assert_eq!(
        suggestions::detail(&conn, under),
        Ok(None),
        "no detail either"
    );
    assert_eq!(
        everywhere(&conn)[1..],
        [Vec::<i64>::new(), Vec::new()],
        "nor anywhere else"
    );
}

/// A decision stays listed under the threshold, so it can be taken back: an
/// accept made before a re-score lowered V is undone, and a dismissal is
/// reopened, after which the threshold leaves the pair out of Open as any other.
#[test]
fn a_decision_under_the_threshold_is_listed_and_taken_back() {
    let shelf = Shelf::new("suggestions-threshold-decided");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let pairs = undecided(&shelf, &conn, 2);
    let (accepted, dismissed) = (pairs[0].2, pairs[1].2);
    assert_eq!(
        suggestions::accept(&conn, accepted, Some(ADMIN)),
        Ok(Offer::Made(()))
    );
    assert_eq!(
        suggestions::dismiss(&conn, dismissed, Some(ADMIN)),
        Ok(Offer::Made(()))
    );
    conn.execute("UPDATE content_match SET v = ?1", [under_the_threshold()])
        .expect("scores both under the threshold");

    assert_eq!(
        everywhere(&conn),
        [vec![], vec![accepted], vec![dismissed]],
        "each decision listed whatever its V"
    );
    assert_eq!(suggestions::unaccept(&conn, accepted), Ok(Offer::Made(())));
    assert_eq!(suggestions::reopen(&conn, dismissed), Ok(Offer::Made(())));
    assert_eq!(everywhere(&conn), NOWHERE, "undecided under the threshold");
    assert_eq!(suggestions::count(&conn, Listing::Open), Ok(0));
}

/// A split pair is kept apart by an admin, so no listing holds it, whatever
/// decision it carries.
#[test]
fn a_split_pair_is_in_no_listing() {
    let shelf = Shelf::new("suggestions-split");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, _, id) = english_and_raw_at(&shelf, &conn, 0.70);
    assert_eq!(
        listed(&conn, Listing::Open),
        [id],
        "the fixture: open before the Split"
    );
    matches::set_state(&conn, &[id], State::Split, None).expect("splits it");

    for decision in [None, Some(Decision::Accepted), Some(Decision::Dismissed)] {
        decided(&conn, id, decision, "2026-12-20 09:00:00");
        assert_eq!(everywhere(&conn), NOWHERE, "split, decided {decision:?}");
    }
}

/// A rule puts the raw in the English series, so both files sit in one work
/// and an accept has nothing to join.
#[test]
fn a_pair_already_in_one_work_is_not_open() {
    let shelf = Shelf::new("suggestions-together");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (en, ja, _) = english_and_raw_at(&shelf, &conn, 0.70);
    originals_named_oshi(&conn);
    derive::derive(&conn).expect("derives the rule");
    assert_eq!(
        holder(&conn, &ja),
        holder(&conn, &en),
        "the fixture: one work holds both"
    );

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());
}

/// Two series under one key whose names do not fold equal: `by_content`
/// links no such copies, so an accept could not apply.
#[test]
fn a_pair_under_one_label_without_equal_series_is_not_open() {
    let shelf = Shelf::new("suggestions-one-label");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 1)]),
            ("More", "Manga", VOLUMES, &[volume("Oshinoko", 1)]),
        ],
    );
    let one = digest(&conn, &roots[0], &volume("Oshi", 1));
    let two = digest(&conn, &roots[1], &volume("Oshinoko", 1));
    pair(&conn, &one, &two, 0.70);

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());
}

/// Raw volume 1 spelled [`SPACED`] and spelled [`UNDERSCORED`], under one key
/// and paired at 0.70: the two directories and the pair.
fn spelled_two_ways(shelf: &Shelf, conn: &Connection) -> (Vec<Root>, i64) {
    let roots = shelved(
        shelf,
        conn,
        &[
            ("a", "Manga", RAW, &[volume(SPACED, 1)]),
            ("b", "Manga", RAW, &[volume(UNDERSCORED, 1)]),
        ],
    );
    let spaced = digest(conn, &roots[0], &volume(SPACED, 1));
    let underscored = digest(conn, &roots[1], &volume(UNDERSCORED, 1));
    let id = pair(conn, &spaced, &underscored, 0.70);
    (roots, id)
}

/// Volume 1 spelled two ways under one key: copies `by_content` would link
/// at the bar, so the pair under it is open.
#[test]
fn a_pair_under_one_label_with_equal_folded_series_is_open() {
    let shelf = Shelf::new("suggestions-spellings");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (roots, id) = spelled_two_ways(&shelf, &conn);
    let spaced = side(&conn, &roots[0], &volume(SPACED, 1), SPACED, 1.0, RAW);
    let underscored = side(
        &conn,
        &roots[1],
        &volume(UNDERSCORED, 1),
        UNDERSCORED,
        1.0,
        RAW,
    );

    let open = suggestions::volumes(&conn, Listing::Open).expect("lists");

    assert_eq!(
        open.iter().map(|s| s.id).collect::<Vec<_>>(),
        [id],
        "the pair is open"
    );
    let mut sides = [open[0].a.clone(), open[0].b.clone()];
    sides.sort_by(|one, two| one.series.cmp(&two.series));
    assert_eq!(
        sides,
        [spaced, underscored],
        "each side in its own spelling"
    );
}

/// Spec §1, by the owner's ruling: under one key, two volume numbers of one
/// series are a file whose number is wrong or a match by chance, which
/// `by_content` never links, so the pair is no suggestion.
#[test]
fn a_pair_under_one_label_of_two_volume_numbers_is_not_open() {
    let shelf = Shelf::new("suggestions-one-label-two-numbers");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("a", "Manga", RAW, &[volume(SPACED, 1)]),
            ("b", "Manga", RAW, &[volume(UNDERSCORED, 2)]),
        ],
    );
    let one = digest(&conn, &roots[0], &volume(SPACED, 1));
    let two = digest(&conn, &roots[1], &volume(UNDERSCORED, 2));
    pair(&conn, &one, &two, 0.70);

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());
}

/// English volume 3 and raw volume 4, paired at 0.70.
fn numbered_apart(shelf: &Shelf, conn: &Connection) -> i64 {
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 3)]),
            ("Raw", "Manga", RAW, &[volume("Oshinoko", 4)]),
        ],
    );
    let en = digest(conn, &roots[0], &volume("Oshi", 3));
    let ja = digest(conn, &roots[1], &volume("Oshinoko", 4));
    pair(conn, &en, &ja, 0.70)
}

/// Under two keys a join follows the pages, not the number, so English 3
/// against raw 4 is open: the same-number ruling binds one key only.
#[test]
fn a_pair_under_two_labels_of_two_volume_numbers_is_open() {
    let shelf = Shelf::new("suggestions-two-labels-two-numbers");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = numbered_apart(&shelf, &conn);

    assert_eq!(listed(&conn, Listing::Open), [id]);
}

/// A pair needs one library with matching on reaching both files: none with
/// Manga off, and none where each directory is in a library of its own.
#[test]
fn a_pair_no_library_with_matching_on_reaches_is_not_open() {
    {
        let shelf = Shelf::new("suggestions-matching-off");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let (_, _, id) = english_and_raw_at(&shelf, &conn, 0.70);
        assert_eq!(
            listed(&conn, Listing::Open),
            [id],
            "the fixture: open with Manga on"
        );
        let manga = libraries::id_of(&conn, "Manga")
            .expect("reads the libraries")
            .expect("Manga");
        libraries::set_match_by_content(&conn, manga, false).expect("switches Manga off");

        assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new(), "Manga off");
    }
    let shelf = Shelf::new("suggestions-two-libraries");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 1)]),
            ("Raw", "Originals", RAW, &[volume("Oshinoko", 1)]),
        ],
    );
    let en = digest(&conn, &roots[0], &volume("Oshi", 1));
    let ja = digest(&conn, &roots[1], &volume("Oshinoko", 1));
    pair(&conn, &en, &ja, 0.70);

    assert_eq!(
        listed(&conn, Listing::Open),
        Vec::<i64>::new(),
        "Manga and Originals each reach one file"
    );
}

/// A range book holds each of its volumes' pages, so against one volume it
/// is no copy of it: two shapes join nothing.
#[test]
fn a_pair_of_two_shapes_is_not_open() {
    let shelf = Shelf::new("suggestions-shapes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let range = "Oshi/Oshi v01-03.cbz".to_owned();
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Volumes", "Manga", VOLUMES, std::slice::from_ref(&range)),
            ("Raw", "Manga", RAW, &[volume("Oshinoko", 1)]),
        ],
    );
    let en = digest(&conn, &roots[0], &range);
    let ja = digest(&conn, &roots[1], &volume("Oshinoko", 1));
    let ends: (Option<f64>, Option<f64>) = conn
        .query_row(
            "SELECT volume, volume_end FROM work WHERE id = ?1",
            [holder(&conn, &en)],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the range book's work");
    assert_eq!(ends, (Some(1.0), Some(3.0)), "the fixture: a range book");
    pair(&conn, &en, &ja, 0.70);

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());
}

/// The raw's volume 1 in two parts: a pair names one file, and a part is
/// not its edition.
#[test]
fn a_file_sharing_its_edition_takes_no_part() {
    let shelf = Shelf::new("suggestions-parts");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let parts = [
        "Oshinoko/v01/Oshinoko v01 part1.cbz".to_owned(),
        "Oshinoko/v01/Oshinoko v01 part2.cbz".to_owned(),
    ];
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 1)]),
            ("Raw", "Manga", RAW, &parts),
        ],
    );
    let en = digest(&conn, &roots[0], &volume("Oshi", 1));
    let part = digest(&conn, &roots[1], &parts[0]);
    let beside: i64 = conn
        .query_row(
            "SELECT count(*) FROM member
              WHERE edition_id = (SELECT edition_id FROM member WHERE sha256 = ?1)",
            [&part],
            |r| r.get(0),
        )
        .expect("counts the part's edition");
    assert_eq!(beside, 2, "the fixture: the part shares its edition");
    pair(&conn, &en, &part, 0.70);

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());
}

/// The title [`spelled_two_ways_and_titled`] gives the underscored series.
const TITLED: &str = "Kaguya-sama: Love Is War";

/// [`spelled_two_ways`], the underscored raw's series titled [`TITLED`]:
/// that raw and the pair.
fn spelled_two_ways_and_titled(shelf: &Shelf, conn: &Connection) -> (String, i64) {
    let (roots, id) = spelled_two_ways(shelf, conn);
    let underscored = digest(conn, &roots[1], &volume(UNDERSCORED, 1));
    assert_eq!(
        conn.execute(
            "UPDATE series_title SET title = ?2
              WHERE series_id = (SELECT series_id FROM work WHERE id = ?1)",
            rusqlite::params![holder(conn, &underscored), TITLED],
        ),
        Ok(1),
        "titles the underscored series"
    );
    (underscored, id)
}

/// Spec §1: one key folds the files' names for the series, as `by_content`
/// folds its groups' keys, and not the titles a person gave them; the side
/// shows the title.
#[test]
fn a_pair_under_one_label_folds_the_files_series_names_not_their_titles() {
    let shelf = Shelf::new("suggestions-fold-names");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (underscored, id) = spelled_two_ways_and_titled(&shelf, &conn);

    let open = suggestions::volumes(&conn, Listing::Open).expect("lists");

    assert_eq!(
        open.iter().map(|s| s.id).collect::<Vec<_>>(),
        [id],
        "the files' names fold equal"
    );
    let shown = [&open[0].a, &open[0].b]
        .into_iter()
        .find(|side| side.sha256 == underscored)
        .map(|side| side.series.as_str());
    assert_eq!(shown, Some(TITLED), "the side shows its series' title");
}

/// The second copy of raw volume 1 that [`paired_with_a_spare`] makes a spare.
const SECOND: &str = "Oshinoko/v01/Oshinoko v01b.cbz";

/// English volume 1 and its raw under Manga, and a second copy of the raw,
/// its spare, under Copies, of library Spares alone; Spares also holds the
/// other two directories. The spare is paired with the English volume at
/// 0.70. Answers Copies, the spare and the pair.
fn paired_with_a_spare(shelf: &Shelf, conn: &Connection) -> (Root, String, i64) {
    let volumes = shelf.directory(conn, "Volumes", "Manga", VOLUMES, &[&volume("Oshi", 1)]);
    let raw = shelf.directory(conn, "Raw", "Manga", RAW, &[&volume("Oshinoko", 1)]);
    let copies = shelf.directory(conn, "Copies", "Spares", RAW, &[SECOND]);
    for root in [&volumes, &raw] {
        scan::add_root_checked_in(conn, &root.path, InLibrary::Named("Spares"))
            .expect("adds it to Spares");
    }
    derive::derive(conn).expect("derives");
    let en = digest(conn, &volumes, &volume("Oshi", 1));
    let shown = digest(conn, &raw, &volume("Oshinoko", 1));
    let spare = digest(conn, &copies, SECOND);
    let spares: Vec<(String, Option<i64>)> = conn
        .prepare("SELECT sha256, root_id FROM spare")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the spares");
    assert_eq!(
        spares,
        [(spare.clone(), Some(copies.id))],
        "the fixture: the copy under Copies is the raw's spare"
    );
    for file in [&en, &shown, &spare] {
        read(conn, file, "whole");
    }
    let id = pair(conn, &en, &spare, 0.70);
    (copies, spare, id)
}

/// Spec §1: derive seats a spare by its own directory. Spares reaches the
/// raw's spare and the English volume, so the pair of the two is open. With
/// Spares off, Manga reaches the English volume and the spare's member, never
/// the spare.
#[test]
fn a_spare_reaches_through_its_own_directory() {
    let shelf = Shelf::new("suggestions-spare-reach");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (copies, spare, id) = paired_with_a_spare(&shelf, &conn);

    let open = suggestions::volumes(&conn, Listing::Open).expect("lists");
    assert_eq!(
        open.iter().map(|s| s.id).collect::<Vec<_>>(),
        [id],
        "Spares reaches the spare and the English volume"
    );
    let path = [&open[0].a, &open[0].b]
        .into_iter()
        .find(|side| side.sha256 == spare)
        .map(|side| side.path.clone());
    assert_eq!(
        path,
        Some(copies.path.join(SECOND).to_string_lossy().into_owned()),
        "a spare shows its own path"
    );

    let spares_library = libraries::id_of(&conn, "Spares")
        .expect("reads the libraries")
        .expect("Spares");
    libraries::set_match_by_content(&conn, spares_library, false).expect("switches Spares off");

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());
}

/// Bytes held in two editions: a pair names a file by its digest, so it
/// cannot say which would move. No derive files a digest twice, so the
/// second edition is written by hand: the raw's file again as the only file
/// of a work of its own, under the raw's directory, which holds its bytes.
#[test]
fn bytes_held_in_two_places_take_no_part() {
    let shelf = Shelf::new("suggestions-bytes-twice");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, ja, id) = english_and_raw_at(&shelf, &conn, 0.70);
    assert_eq!(
        listed(&conn, Listing::Open),
        [id],
        "the fixture: open with the raw held once"
    );
    conn.execute_batch(
        "INSERT INTO series (sort_title) VALUES ('Twice');
         INSERT INTO work (content_key, slug, series_id, volume, title, reading, hub)
         VALUES ('twice-v05', 'twice-v05', last_insert_rowid(), 5, 'Twice v05', 'rtl', 'ja');
         INSERT INTO edition (work_id, key, label, kind)
         VALUES (last_insert_rowid(), 'ja', 'Japanese', 'raw');",
    )
    .expect("writes a second work");
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (last_insert_rowid(), 0, '/elsewhere/Twice v05.cbz', ?1, 3,
                 (SELECT root_id FROM scan_entry WHERE sha256 = ?1))",
        [&ja],
    )
    .expect("holds the raw's bytes there too");

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());
}

/// Spec §6: a dismissed pair a re-score lifts to the bar
/// joins by itself, and one whose files a rule puts in one work is settled,
/// so neither lists under any state.
#[test]
fn a_dismissed_pair_leaves_dismissed_once_it_no_longer_matters() {
    let shelf = Shelf::new("suggestions-dismissed-settled");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = english_and_originals(&shelf, &conn, 2);
    let (en1, ja1) = volume_pair(&conn, &shelved, 1);
    let (en2, ja2) = volume_pair(&conn, &shelved, 2);
    let lifted = pair(&conn, &en1, &ja1, 0.70);
    let together = pair(&conn, &en2, &ja2, 0.70);
    decided(
        &conn,
        lifted,
        Some(Decision::Dismissed),
        "2026-12-20 09:00:00",
    );
    decided(
        &conn,
        together,
        Some(Decision::Dismissed),
        "2026-12-20 10:00:00",
    );
    assert_eq!(
        everywhere(&conn),
        [vec![], vec![], vec![together, lifted]],
        "the fixture: both dismissed"
    );

    let rescored = NewPair {
        sha_a: en1.clone(),
        sha_b: ja1.clone(),
        v: 0.90,
        long_paired: 3,
        a_slots: 3,
        b_slots: 3,
        a_pages: 3,
        b_pages: 3,
        floor: None,
        runs: Vec::new(),
    };
    matches::store(&conn, &[rescored], &en1, 2, 1).expect("re-scores under the next print");
    let now: (f64, Option<String>) = conn
        .query_row(
            "SELECT v, decision FROM content_match WHERE id = ?1",
            [lifted],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads the pair");
    assert_eq!(
        now,
        (0.90, Some("dismissed".to_owned())),
        "the fixture: lifted to the bar, still dismissed"
    );
    assert_eq!(
        everywhere(&conn),
        [vec![], vec![], vec![together]],
        "at the bar, the lifted pair lists nowhere"
    );

    originals_named_oshi(&conn);
    derive::derive(&conn).expect("derives the rule");
    assert_eq!(
        holder(&conn, &ja2),
        holder(&conn, &en2),
        "the fixture: volume 2's files in one work"
    );

    assert_eq!(everywhere(&conn), NOWHERE, "together, it lists nowhere");
}

/// English volumes 1 to 3 and their originals, beside a bystander under Raw, each
/// two paired at 0.70: one open, one accepted and in effect, one dismissed.
/// Answers the two directories.
fn one_in_each_listing(shelf: &Shelf, conn: &Connection) -> (Root, Root) {
    let english: Vec<String> = (1..=3).map(|n| volume("Oshi", n)).collect();
    let originals: Vec<String> = (1..=3)
        .map(|n| volume("Oshinoko", n))
        .chain([volume("Bystander", 1)])
        .collect();
    let [volumes, raw] = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &english),
            ("Raw", "Manga", RAW, &originals),
        ],
    )
    .try_into()
    .expect("two directories");
    let shelved = (volumes, raw);
    let ids: Vec<i64> = (1..=3)
        .map(|n| {
            let (en, ja) = volume_pair(conn, &shelved, n);
            pair(conn, &en, &ja, 0.70)
        })
        .collect();
    let [open, dismissed, accepted] = ids[..] else {
        unreachable!("three pairs")
    };
    decided(
        conn,
        dismissed,
        Some(Decision::Dismissed),
        "2026-12-20 09:00:00",
    );
    decided(
        conn,
        accepted,
        Some(Decision::Accepted),
        "2026-12-20 09:00:00",
    );
    derive::derive(conn).expect("derives the accept");
    assert_eq!(
        everywhere(conn),
        [vec![open], vec![accepted], vec![dismissed]],
        "the fixture: one pair in each listing"
    );
    shelved
}

/// Spec §6, 4: a pair whose file goes leaves every listing, open, dismissed
/// or accepted, and lists where it was once the file is back. The originals'
/// directory goes and returns, each change scanned and derived; a bystander
/// stays under Raw, as a scan that finds its directory empty is refused.
#[test]
fn a_pair_whose_file_is_gone_is_not_listed_and_returns_with_it() {
    let shelf = Shelf::new("suggestions-file-gone");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = one_in_each_listing(&shelf, &conn);
    let was = everywhere(&conn);
    let rescan = |conn: &Connection| {
        scan::scan_root(conn, &shelved.1).expect("scans the originals");
        derive::derive(conn).expect("derives");
    };
    let (here, away) = (
        shelf.path("Raw", "Oshinoko"),
        shelf.path("Away", "Oshinoko"),
    );
    std::fs::create_dir_all(away.parent().expect("a parent")).expect("makes Away");

    std::fs::rename(&here, &away).expect("takes the originals away");
    rescan(&conn);
    assert_eq!(everywhere(&conn), NOWHERE, "the originals gone");

    std::fs::rename(&away, &here).expect("brings the originals back");
    rescan(&conn);
    assert_eq!(everywhere(&conn), was, "the originals back");
}

/// Accepted and Dismissed list the latest decision first, then by id.
#[test]
fn accepted_and_dismissed_list_their_rows_newest_first() {
    let shelf = Shelf::new("suggestions-decided-order");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = english_and_originals(&shelf, &conn, 5);
    let ids: Vec<i64> = (1..=5)
        .map(|n| {
            let (en, ja) = volume_pair(&conn, &shelved, n);
            pair(&conn, &en, &ja, 0.70)
        })
        .collect();
    let accepted = Some(Decision::Accepted);
    let dismissed = Some(Decision::Dismissed);
    decided(&conn, ids[0], accepted, "2026-12-20 09:00:00");
    decided(&conn, ids[1], accepted, "2026-12-20 10:00:00");
    decided(&conn, ids[2], accepted, "2026-12-20 10:00:00");
    decided(&conn, ids[3], dismissed, "2026-12-20 09:00:00");
    decided(&conn, ids[4], dismissed, "2026-12-20 11:00:00");

    assert_eq!(
        listed(&conn, Listing::Accepted),
        [ids[1], ids[2], ids[0]],
        "accepted, newest first, then by id"
    );
    assert_eq!(
        listed(&conn, Listing::Dismissed),
        [ids[4], ids[3]],
        "dismissed, newest first"
    );
    let first = suggestions::volumes(&conn, Listing::Dismissed).expect("lists");
    assert_eq!(
        first[0].decided_at.as_deref(),
        Some("2026-12-20 11:00:00"),
        "a row says when it was decided"
    );
    assert_eq!(
        [Listing::Open, Listing::Accepted, Listing::Dismissed]
            .map(|listing| suggestions::count(&conn, listing)),
        [Ok(0), Ok(3), Ok(2)]
    );
}

/// Spec §6: an accept stays under Accepted, and says whether it is in
/// effect: not until a derive applies it, then with both files on the
/// English work.
#[test]
fn an_accepted_pair_says_whether_it_is_in_effect() {
    let shelf = Shelf::new("suggestions-in-effect");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (en, ja, id) = english_and_raw_at(&shelf, &conn, 0.70);
    decided(&conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
    let english = holder(&conn, &en);
    let effect = |conn: &Connection| -> Vec<(i64, bool, [i64; 2])> {
        suggestions::volumes(conn, Listing::Accepted)
            .expect("lists")
            .iter()
            .map(|s| (s.id, s.in_effect, [s.a.work_id, s.b.work_id]))
            .collect()
    };
    let apart = if en < ja {
        [english, holder(&conn, &ja)]
    } else {
        [holder(&conn, &ja), english]
    };

    assert_eq!(effect(&conn), [(id, false, apart)], "before a derive");

    derive::derive(&conn).expect("derives the accept");

    assert_eq!(
        effect(&conn),
        [(id, true, [english, english])],
        "after it, both on the English work"
    );
}

/// English volumes 1 to 3 and their originals, each two paired at 0.70: the pair
/// left open, one split, and one accepted that no derive has applied.
fn open_split_and_accepted(shelf: &Shelf, conn: &Connection) -> [i64; 3] {
    let shelved = english_and_originals(shelf, conn, 3);
    let ids = [1, 2, 3].map(|n| {
        let (en, ja) = volume_pair(conn, &shelved, n);
        pair(conn, &en, &ja, 0.70)
    });
    matches::set_state(conn, &[ids[1]], State::Split, None).expect("splits it");
    decided(
        conn,
        ids[2],
        Some(Decision::Accepted),
        "2026-12-20 09:00:00",
    );
    ids
}

/// `open_volume` answers the Open listing's row for one pair, and nothing
/// for a pair that listing does not hold.
#[test]
fn open_volume_answers_the_open_listing_for_one_pair() {
    let shelf = Shelf::new("suggestions-open-volume");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [open, split, accepted] = open_split_and_accepted(&shelf, &conn);
    let listing = suggestions::volumes(&conn, Listing::Open).expect("lists");
    assert_eq!(
        listing.iter().map(|s| s.id).collect::<Vec<_>>(),
        [open],
        "the fixture"
    );

    assert_eq!(
        suggestions::open_volume(&conn, open),
        Ok(Some(listing[0].clone()))
    );
    for id in [split, accepted, accepted + 100] {
        assert_eq!(suggestions::open_volume(&conn, id), Ok(None), "pair {id}");
    }
}

/// `detail` answers each pair as the listing its decision names holds it, with
/// the pages of its runs, and nothing for a pair in no listing.
#[test]
fn detail_answers_a_pair_under_the_listing_that_holds_it() {
    let shelf = Shelf::new("suggestions-detail");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    one_in_each_listing(&shelf, &conn);
    assert_eq!(
        conn.execute("UPDATE content_match SET runs = '[[0, 1, 1, 2]]'", []),
        Ok(3),
        "each pair's first two pages with the next one's"
    );

    for listing in [Listing::Open, Listing::Accepted, Listing::Dismissed] {
        let suggestion = suggestions::volumes(&conn, listing)
            .expect("lists")
            .remove(0);
        let id = suggestion.id;
        assert_eq!(
            suggestions::detail(&conn, id),
            Ok(Some(Detail {
                listing,
                suggestion,
                pages: vec![(0, 1), (1, 2)],
            }))
        );
        matches::set_state(&conn, &[id], State::Split, None).expect("splits it");
        assert_eq!(
            suggestions::detail(&conn, id),
            Ok(None),
            "split: {listing:?}"
        );
    }
    assert_eq!(suggestions::detail(&conn, 9999), Ok(None), "no pair");
}

/// English volume 1 of `english`, raw volume `n` spelled [`SPACED`] and raw
/// `other`, the originals under one key in directories of their own. The first raw
/// has joined the English work at 0.95, and the two originals are paired at 0.70.
/// Answers that pair and the English work.
fn joined_raw_and_another(
    shelf: &Shelf,
    conn: &Connection,
    english: &str,
    n: u32,
    other: &str,
) -> (i64, i64) {
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume(english, 1)]),
            ("a", "Manga", RAW, &[volume(SPACED, n)]),
            ("b", "Manga", RAW, &[other.to_owned()]),
        ],
    );
    let en = digest(conn, &roots[0], &volume(english, 1));
    let joined = digest(conn, &roots[1], &volume(SPACED, n));
    let other = digest(conn, &roots[2], other);
    pair(conn, &en, &joined, 0.95);
    derive::derive(conn).expect("derives the join");
    let work = holder(conn, &en);
    assert_eq!(
        (holder(conn, &joined), holder(conn, &other) == work),
        (work, false),
        "the fixture: the first raw on the English work, the other on its own"
    );
    (pair(conn, &joined, &other, 0.70), work)
}

/// Whether accepted pair `id` is in effect, and the works its files are in.
fn effect_of(conn: &Connection, id: i64) -> (bool, [i64; 2]) {
    suggestions::volumes(conn, Listing::Accepted)
        .expect("lists")
        .iter()
        .find(|suggestion| suggestion.id == id)
        .map(|s| (s.in_effect, [s.a.work_id, s.b.work_id]))
        .unwrap_or_else(|| panic!("pair {id} is accepted"))
}

/// A second copy of raw volume `n`, whose first has joined the English
/// volume 1, is open, and accepting it puts both originals on the English work.
fn another_copy_of_a_joined_raw_is_open(label: &str, n: u32) {
    let shelf = Shelf::new(label);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (id, english) =
        joined_raw_and_another(&shelf, &conn, "Love Is War", n, &volume(UNDERSCORED, n));

    assert_eq!(
        listed(&conn, Listing::Open),
        [id],
        "originals of volume {n}"
    );

    decided(&conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
    derive::derive(&conn).expect("derives the accept");
    assert_eq!(
        effect_of(&conn, id),
        (true, [english; 2]),
        "the accept applies: both originals on the English work"
    );
}

/// Spec §1: one key compares the files' own names. The joined raw's work
/// carries the English series' name, which the other raw's does not fold to.
#[test]
fn another_copy_of_a_joined_raw_is_open_by_the_files_series_names() {
    another_copy_of_a_joined_raw_is_open("suggestions-joined-series", 1);
}

/// Spec §1: and the files' own numbers. Both originals are volume 2, and the work
/// the first has joined is the English volume 1.
#[test]
fn another_copy_of_a_joined_raw_is_open_by_the_files_volume_numbers() {
    another_copy_of_a_joined_raw_is_open("suggestions-joined-number", 2);
}

/// Spec §1: a raw that folds equal to the host's series, or carries the
/// host's number, is no copy of the raw that joined it, so an accept would
/// join nothing.
#[test]
fn a_joined_raw_is_not_open_by_its_hosts_name_or_number() {
    for (english, n, other) in [
        ("Love Is War", 1, volume("Love_Is War", 1)),
        (SPACED, 2, volume(UNDERSCORED, 1)),
    ] {
        let shelf = Shelf::new("suggestions-host-name");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let (id, _) = joined_raw_and_another(&shelf, &conn, english, n, &other);

        assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new(), "{other}");

        decided(&conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
        derive::derive(&conn).expect("derives the accept");
        assert!(!effect_of(&conn, id).0, "{other}: the accept joins nothing");
    }
}

/// Raw `one` spelled [`SPACED`] and raw `two` spelled [`UNDERSCORED`] under
/// one key, in works `by_hand` numbers alike as an admin does, are not open at
/// 0.70, and an accept joins nothing: `by_content` reads the names alone.
fn numbered_alike_by_hand_is_not_open(label: &str, one: &str, two: &str, by_hand: (&str, usize)) {
    let shelf = Shelf::new(label);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (one, two) = (format!("{SPACED}/{one}"), format!("{UNDERSCORED}/{two}"));
    // A numbered volume beside each, as a lone book stands in no series.
    let beside = |series: &str| format!("{series}/{series} v05.cbz");
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("a", "Manga", RAW, &[one.clone(), beside(SPACED)]),
            ("b", "Manga", RAW, &[two.clone(), beside(UNDERSCORED)]),
        ],
    );
    let (one, two) = (
        digest(&conn, &roots[0], &one),
        digest(&conn, &roots[1], &two),
    );
    let (sql, works) = by_hand;
    assert_eq!(conn.execute(sql, []), Ok(works), "the fixture: {sql}");
    let shape = |sha256: &str| -> (Option<f64>, Option<f64>) {
        conn.query_row(
            "SELECT volume, volume_end FROM work WHERE id = ?1",
            [holder(&conn, sha256)],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the file's work")
    };
    assert_eq!(
        [shape(&one), shape(&two)],
        [(Some(1.0), None); 2],
        "the fixture: both works are volume 1"
    );
    let id = pair(&conn, &one, &two, 0.70);

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new());

    decided(&conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
    derive::derive(&conn).expect("derives the accept");
    assert!(!effect_of(&conn, id).0, "the accept joins nothing");
}

/// Spec §1: two books whose names give no volume share none to link by.
#[test]
fn a_pair_under_one_label_numbered_only_by_hand_is_not_open() {
    numbered_alike_by_hand_is_not_open(
        "suggestions-hand-numbered",
        "Kaguya-sama Zunousen.cbz",
        "Kaguya-sama_Zunousen.cbz",
        (
            "UPDATE work SET volume = 1, volume_hand = 1
              WHERE volume IS NULL AND series_id IS NOT NULL",
            2,
        ),
    );
}

/// Spec §1: a hand number ends a range on its work, not in its file's name,
/// so a range book numbered 1 is still no copy of volume 1.
#[test]
fn a_range_numbered_by_hand_is_not_open_against_its_first_volume() {
    numbered_alike_by_hand_is_not_open(
        "suggestions-hand-range",
        "Kaguya-sama Zunousen v01-03.cbz",
        "Kaguya-sama_Zunousen v01.cbz",
        (
            "UPDATE work SET volume_end = NULL, volume_hand = 1 WHERE volume_end = 3",
            1,
        ),
    );
}

/// [`spelled_two_ways`], with volume 2 scanned since the last derive, so
/// still to hash: the pair.
fn spelled_two_ways_with_one_to_hash(shelf: &Shelf, conn: &Connection) -> i64 {
    let (roots, id) = spelled_two_ways(shelf, conn);
    write_archive(&shelf.path("a", &volume(SPACED, 2)), 3);
    scan::scan_root(conn, &roots[0]).expect("scans volume 2");
    id
}

/// A listing reads the files' names without hashing a file or writing a row,
/// so a badge's count takes no write lock: here over a one-key pair, with a
/// file scanned since the last derive still to hash.
#[test]
fn a_listing_hashes_and_writes_nothing() {
    let shelf = Shelf::new("suggestions-reads-only");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = spelled_two_ways_with_one_to_hash(&shelf, &conn);
    let unhashed = "SELECT count(*) FROM scan_entry WHERE pages > 0 AND sha256 IS NULL";
    let waiting = |conn: &Connection| -> i64 {
        conn.query_row(unhashed, [], |r| r.get(0))
            .expect("counts the files to hash")
    };
    let before = waiting(&conn);
    assert!(before > 0, "the fixture: volume 2 waits to be hashed");
    conn.pragma_update(None, "query_only", true)
        .expect("refuses every write");

    assert_eq!(listed(&conn, Listing::Open), [id]);
    let open = suggestions::volumes(&conn, Listing::Open).expect("lists Open");
    assert_eq!(
        suggestions::cannot_apply(&conn, &open),
        Ok(HashMap::new()),
        "nothing marked while a file waits"
    );
    assert_eq!(waiting(&conn), before, "nothing hashed");
}

/// The English volume and its raw are open at 0.70 until `sql`, given the
/// raw's digest, takes from the raw the one thing a test names.
fn open_until(label: &str, sql: &str) {
    let shelf = Shelf::new(label);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, ja, id) = english_and_raw_at(&shelf, &conn, 0.70);
    assert_eq!(listed(&conn, Listing::Open), [id], "the fixture: open");
    assert_eq!(conn.execute(sql, [&ja]), Ok(1), "changes the raw's row");

    assert_eq!(listed(&conn, Listing::Open), Vec::<i64>::new(), "{sql}");
}

/// Spec §1: a file read in part is compared by part of its pages.
#[test]
fn a_file_not_read_whole_takes_no_part() {
    open_until(
        "suggestions-read-in-part",
        "UPDATE fingerprint SET outcome = 'partial' WHERE sha256 = ?1",
    );
}

/// Spec §1: a chapter entry's number only places it in its series, so it is
/// no volume.
#[test]
fn a_chapter_entry_takes_no_part() {
    open_until(
        "suggestions-chapter-entry",
        "UPDATE work SET chapter_entry = 1 WHERE id =
           (SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
             WHERE m.sha256 = ?1)",
    );
}

/// Spec §1: a chapter in a volume's work is no copy of the volume.
#[test]
fn a_chapter_by_its_own_reading_takes_no_part() {
    open_until(
        "suggestions-copy-chapter",
        "UPDATE member SET copy_chapter = 1 WHERE sha256 = ?1",
    );
}

/// Spec §1: a volume in no series numbers nothing a join could meet.
#[test]
fn a_file_in_no_series_takes_no_part() {
    open_until(
        "suggestions-no-series",
        "UPDATE work SET series_id = NULL WHERE id =
           (SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
             WHERE m.sha256 = ?1)",
    );
}

/// Spec §1: a book with no volume is not matched as one.
#[test]
fn a_file_with_no_volume_takes_no_part() {
    open_until(
        "suggestions-no-volume",
        "UPDATE work SET volume = NULL WHERE id =
           (SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
             WHERE m.sha256 = ?1)",
    );
}

/// English volume 1 and its raw, paired at 0.70, the raw's bytes twice in its
/// directory: a member and its edition's spare. Answers the pair.
fn with_the_raw_twice(shelf: &Shelf, conn: &Connection) -> i64 {
    let shelved = english_and_originals(shelf, conn, 1);
    let (en, ja) = volume_pair(conn, &shelved, 1);
    std::fs::copy(
        shelf.path("Raw", &volume("Oshinoko", 1)),
        shelf.path("Raw", "Oshinoko/v01/Oshinoko v01 again.cbz"),
    )
    .expect("copies the raw beside itself");
    scan::scan_root(conn, &shelved.1).expect("scans the copy");
    derive::derive(conn).expect("derives the copy");
    let beside: i64 = conn
        .query_row(
            "SELECT count(*) FROM spare s JOIN member m ON m.edition_id = s.edition_id
              WHERE s.sha256 = ?1 AND m.sha256 = ?1",
            [&ja],
            |r| r.get(0),
        )
        .expect("counts the raw's spares of its own bytes");
    assert_eq!(beside, 1, "the fixture: the raw's bytes, member and spare");
    pair(conn, &en, &ja, 0.70)
}

/// A member and its edition's spare of the same bytes are one file held in one
/// place, as derive seats it, so the pair is open.
#[test]
fn a_spare_of_its_own_editions_bytes_is_one_file() {
    let shelf = Shelf::new("suggestions-own-bytes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = with_the_raw_twice(&shelf, &conn);

    assert_eq!(listed(&conn, Listing::Open), [id]);
}

/// Each listing is read back by the name it gives, and no other name is one.
#[test]
fn a_listing_parses_its_own_name_alone() {
    for (listing, name) in [
        (Listing::Open, "open"),
        (Listing::Accepted, "accepted"),
        (Listing::Dismissed, "dismissed"),
    ] {
        assert_eq!(listing.as_str(), name);
        assert_eq!(Listing::parse(name), Some(listing), "{name}");
    }
    for name in ["", "Open", "split"] {
        assert_eq!(Listing::parse(name), None, "{name:?}");
    }
}

fn run(a: (u32, u32), b: (u32, u32)) -> (PageRange, PageRange) {
    (PageRange::new(a.0, a.1), PageRange::new(b.0, b.1))
}

/// The longest run's first, middle and last pair, then the middles of the
/// next two by length, the earlier start winning a tie, ordered by a's page.
#[test]
fn page_pairs_take_the_longest_runs_first() {
    let runs = [
        run((0, 9), (2, 11)),
        run((20, 23), (30, 33)),
        run((40, 41), (50, 51)),
    ];
    let expected = [(0, 2), (4, 6), (9, 11), (21, 31), (40, 50)];
    assert_eq!(page_pairs(&runs), expected);
    let mut turned = runs;
    turned.reverse();
    assert_eq!(page_pairs(&turned), expected, "by length, not by order");
    let tied = [
        run((60, 61), (70, 71)),
        run((0, 9), (2, 11)),
        run((20, 23), (30, 33)),
        run((40, 41), (50, 51)),
    ];
    assert_eq!(page_pairs(&tied), expected, "the earlier start wins a tie");
    assert_eq!(page_pairs(&[run((5, 5), (7, 7))]), [(5, 7)], "one page");
    assert_eq!(page_pairs(&[]), [], "no runs");
}

/// The admin who decides in the tests below: no pair's id, nor the first
/// account's.
const ADMIN: i64 = 70;

/// The library updates asked for before a test decides: no pair's id, so a
/// sequence answered is told from one.
const ASKED: i64 = 40;

/// English Oshi volumes 1 to `n` and their originals, each two paired at 0.70 and
/// open, derived until nothing is left to write, with [`ADMIN`] to decide
/// and [`ASKED`] updates asked for. Answers each volume's digests and pair.
fn undecided(shelf: &Shelf, conn: &Connection, n: u32) -> Vec<(String, String, i64)> {
    let shelved = english_and_originals(shelf, conn, n);
    let pairs: Vec<(String, String, i64)> = (1..=n)
        .map(|n| {
            let (en, ja) = volume_pair(conn, &shelved, n);
            let id = pair(conn, &en, &ja, 0.70);
            (en, ja, id)
        })
        .collect();
    derive::derive(conn).expect("derives");
    conn.execute_batch(&format!(
        "INSERT INTO user (id, name, password_hash, role) VALUES ({ADMIN}, 'judge', '!', 'admin');
         UPDATE proposal_processing SET requested = {ASKED};"
    ))
    .expect("adds the admin and the updates asked for");
    assert_eq!(
        listed(conn, Listing::Open),
        pairs.iter().map(|(_, _, id)| *id).collect::<Vec<_>>(),
        "the fixture: each pair open"
    );
    pairs
}

/// The decision columns of pair `id`: the decision, who made it and when.
fn recorded(conn: &Connection, id: i64) -> (Option<String>, Option<i64>, Option<String>) {
    conn.query_row(
        "SELECT decision, decided_by, decided_at FROM content_match WHERE id = ?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )
    .unwrap_or_else(|e| panic!("pair {id}'s decision: {e}"))
}

/// How many library updates have been asked for.
fn requested(conn: &Connection) -> i64 {
    proposal_processing::read(conn)
        .expect("reads the queue")
        .requested
}

fn now(conn: &Connection) -> String {
    conn.query_row("SELECT datetime('now')", [], |r| r.get(0))
        .expect("reads the clock")
}

/// Asserts pair `id` carries `decision` by [`ADMIN`], made since `before`.
fn assert_decided(conn: &Connection, id: i64, decision: &str, before: &str) {
    let (carried, by, at) = recorded(conn, id);
    assert_eq!((carried.as_deref(), by), (Some(decision), Some(ADMIN)));
    let at = at.expect("a decision says when it was made");
    assert!(
        before <= at.as_str() && at <= now(conn),
        "decided now, not at {at}"
    );
}

/// The web's accept: the decision, its admin and its time on the row, and one
/// library update asked for, whose sequence it answers (spec §2, §11).
#[test]
fn accept_records_the_admin_and_queues_one_update() {
    let shelf = Shelf::new("suggestions-accept-queued");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let pairs = undecided(&shelf, &conn, 2);
    let (en, ja, id) = &pairs[1];
    let before = now(&conn);

    assert_eq!(
        suggestions::accept_queued(&conn, *id, Some(ADMIN)),
        Ok(Offer::Made(ASKED + 1)),
        "the sequence"
    );

    assert_decided(&conn, *id, "accepted", &before);
    assert_eq!(requested(&conn), ASKED + 1, "one update");
    assert_eq!(
        recorded(&conn, pairs[0].2),
        (None, None, None),
        "the other pair is left alone"
    );
    assert_ne!(
        holder(&conn, ja),
        holder(&conn, en),
        "the update joins the files, not the accept"
    );
}

/// Each refusal of an accept and of a Dismiss (spec §2), in either form: a
/// split pair, whatever it carries, a decided one, and one no longer open,
/// at the bar or with a file not read whole.
#[test]
fn a_refused_accept_writes_nothing_and_queues_nothing() {
    let shelf = Shelf::new("suggestions-accept-refused");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let pairs = undecided(&shelf, &conn, 6);
    let [split, split_accepted, accepted, dismissed, at_bar, unread] =
        [0, 1, 2, 3, 4, 5].map(|n: usize| pairs[n].2);
    let at = "2026-12-20 09:00:00";
    decided(&conn, split_accepted, Some(Decision::Accepted), at);
    matches::set_state(&conn, &[split], State::Split, None).expect("splits one");
    matches::set_state(&conn, &[split_accepted], State::Split, None).expect("splits the accepted");
    decided(&conn, accepted, Some(Decision::Accepted), at);
    decided(&conn, dismissed, Some(Decision::Dismissed), at);
    conn.execute(
        "UPDATE content_match SET v = ?2 WHERE id = ?1",
        rusqlite::params![at_bar, matches::BAR],
    )
    .expect("lifts one to the bar");
    conn.execute(
        "UPDATE fingerprint SET outcome = 'partial' WHERE sha256 = ?1",
        [&pairs[5].1],
    )
    .expect("leaves one file not read whole");

    for (id, why) in [
        (split, "is kept apart by a Split; undo the Split first"),
        (
            split_accepted,
            "is kept apart by a Split; undo the Split first",
        ),
        (accepted, "is already accepted"),
        (dismissed, "is already dismissed"),
        (at_bar, "is not an open align suggestion now"),
        (unread, "is not an open align suggestion now"),
    ] {
        let was = recorded(&conn, id);
        let why = format!("pair {id} {why}");
        assert_eq!(
            suggestions::accept_queued(&conn, id, Some(ADMIN)),
            Ok(Offer::Refused(why.clone())),
            "queued"
        );
        for (act, answered) in [
            ("accept", suggestions::accept(&conn, id, Some(ADMIN))),
            ("dismiss", suggestions::dismiss(&conn, id, Some(ADMIN))),
        ] {
            assert_eq!(answered, Ok(Offer::Refused(why.clone())), "{act}");
        }
        assert_eq!(recorded(&conn, id), was, "{why}: the row as it was");
        assert_eq!(requested(&conn), ASKED, "{why}: nothing asked for");
    }
}

/// Undo accept takes back an accept in effect (spec §3): the row carries no
/// decision, one library update is asked for, and that update parts the
/// files and leaves the pair open.
#[test]
fn unaccept_reopens_and_queues_one_update() {
    let shelf = Shelf::new("suggestions-unaccept");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let pairs = undecided(&shelf, &conn, 2);
    let (en, ja, id) = &pairs[1];
    let other = pairs[0].2;
    assert_eq!(
        suggestions::accept_queued(&conn, *id, Some(ADMIN)),
        Ok(Offer::Made(ASKED + 1))
    );
    derive::derive(&conn).expect("derives the accept");
    assert_eq!(
        (holder(&conn, ja), everywhere(&conn)),
        (holder(&conn, en), [vec![other], vec![*id], vec![]]),
        "the fixture: the accept in effect"
    );

    assert_eq!(
        suggestions::unaccept_queued(&conn, *id),
        Ok(Offer::Made(ASKED + 2)),
        "the sequence"
    );

    assert_eq!(
        recorded(&conn, *id),
        (None, None, None),
        "all three cleared"
    );
    assert_eq!(requested(&conn), ASKED + 2, "one update");
    derive::derive(&conn).expect("derives the undo");
    assert_ne!(holder(&conn, ja), holder(&conn, en), "the files apart");
    assert_eq!(
        everywhere(&conn),
        [vec![other, *id], vec![], vec![]],
        "open again"
    );
}

/// Undo accept takes back only an accept, and Reopen only a dismissal. Each
/// refuses any other pair, a split one first, and writes and asks for nothing.
#[test]
fn unaccept_and_reopen_refuse_what_they_do_not_take_back() {
    let shelf = Shelf::new("suggestions-take-back-refused");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let pairs = undecided(&shelf, &conn, 5);
    let [open, accepted, dismissed, split_accepted, split_dismissed] =
        [0, 1, 2, 3, 4].map(|n: usize| pairs[n].2);
    let at = "2026-12-20 09:00:00";
    decided(&conn, accepted, Some(Decision::Accepted), at);
    decided(&conn, dismissed, Some(Decision::Dismissed), at);
    decided(&conn, split_accepted, Some(Decision::Accepted), at);
    decided(&conn, split_dismissed, Some(Decision::Dismissed), at);
    for id in [split_accepted, split_dismissed] {
        matches::set_state(&conn, &[id], State::Split, None).expect("splits it");
    }
    let split = "is kept apart by a Split; undo the Split first";

    for (id, why) in [
        (open, "is not accepted"),
        (dismissed, "is not accepted"),
        (split_accepted, split),
        (split_dismissed, split),
    ] {
        let was = recorded(&conn, id);
        let why = format!("pair {id} {why}");
        assert_eq!(
            suggestions::unaccept(&conn, id),
            Ok(Offer::Refused(why.clone()))
        );
        assert_eq!(
            suggestions::unaccept_queued(&conn, id),
            Ok(Offer::Refused(why.clone())),
            "queued"
        );
        assert_eq!(recorded(&conn, id), was, "{why}: the row as it was");
    }
    for (id, why) in [
        (open, "is not dismissed"),
        (accepted, "is not dismissed"),
        (split_accepted, split),
        (split_dismissed, split),
    ] {
        let was = recorded(&conn, id);
        let why = format!("pair {id} {why}");
        assert_eq!(
            suggestions::reopen(&conn, id),
            Ok(Offer::Refused(why.clone()))
        );
        assert_eq!(recorded(&conn, id), was, "{why}: the row as it was");
    }
    assert_eq!(requested(&conn), ASKED, "nothing asked for");
}

/// A dismissal never changes the library (spec §5): it asks for no update,
/// and a derive after it commits nothing.
#[test]
fn dismiss_queues_nothing_and_a_derive_after_it_writes_nothing() {
    let shelf = Shelf::new("suggestions-dismiss");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let id = undecided(&shelf, &conn, 1)[0].2;
    let before = now(&conn);

    assert_eq!(
        suggestions::dismiss(&conn, id, Some(ADMIN)),
        Ok(Offer::Made(()))
    );

    assert_decided(&conn, id, "dismissed", &before);
    assert_eq!(requested(&conn), ASKED, "no update");
    assert_eq!(everywhere(&conn), [vec![], vec![], vec![id]]);
    let (commits, derived) = commits_during(&mut conn, derive::derive);
    derived.expect("derives");
    assert_eq!(commits, 0, "the derive writes nothing");
}

/// Reopen undoes a Dismiss: the row carries no decision, and the pair is open
/// with no update asked for (spec §5).
#[test]
fn reopen_brings_a_dismissal_back_to_open() {
    let shelf = Shelf::new("suggestions-reopen");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let pairs = undecided(&shelf, &conn, 2);
    let (other, id) = (pairs[0].2, pairs[1].2);
    // The lower id last, so it lists first whether the two share a second, by
    // id, or not, as the newer.
    for id in [id, other] {
        assert_eq!(
            suggestions::dismiss(&conn, id, Some(ADMIN)),
            Ok(Offer::Made(()))
        );
    }
    assert_eq!(
        everywhere(&conn),
        [vec![], vec![], vec![other, id]],
        "the fixture: both dismissed"
    );

    assert_eq!(suggestions::reopen(&conn, id), Ok(Offer::Made(())));

    assert_eq!(recorded(&conn, id), (None, None, None), "all three cleared");
    assert_eq!(everywhere(&conn), [vec![id], vec![], vec![other]]);
    assert_eq!(requested(&conn), ASKED, "no update");
}

/// An id no pair holds is an error and no refusal, so a route can answer it
/// otherwise than a pair the library declines.
#[test]
fn a_missing_pair_is_an_error_not_a_refusal() {
    let shelf = Shelf::new("suggestions-missing");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let missing = undecided(&shelf, &conn, 1)[0].2 + 100;
    let none = format!("there is no pair {missing}");

    for (act, answered) in [
        ("accept", suggestions::accept(&conn, missing, Some(ADMIN))),
        ("unaccept", suggestions::unaccept(&conn, missing)),
        ("dismiss", suggestions::dismiss(&conn, missing, Some(ADMIN))),
        ("reopen", suggestions::reopen(&conn, missing)),
    ] {
        assert_eq!(answered, Err(none.clone()), "{act}");
    }
    for (act, answered) in [
        (
            "accept",
            suggestions::accept_queued(&conn, missing, Some(ADMIN)),
        ),
        ("unaccept", suggestions::unaccept_queued(&conn, missing)),
    ] {
        assert_eq!(answered, Err(none.clone()), "{act}, queued");
    }
    assert_eq!(requested(&conn), ASKED, "nothing asked for");
}

/// The command line's accept and Undo accept ask for no update, as a
/// proposal's accept there does (spec §14): each writes the decision columns
/// and nothing else of the row, and the next derive applies it.
#[test]
fn accept_without_a_queue_writes_the_decision_alone() {
    let shelf = Shelf::new("suggestions-accept-unqueued");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (en, ja, id) = undecided(&shelf, &conn, 1).remove(0);
    let was = matches::pairs(&conn).expect("reads the pair");
    let before = now(&conn);

    assert_eq!(
        suggestions::accept(&conn, id, Some(ADMIN)),
        Ok(Offer::Made(()))
    );

    assert_decided(&conn, id, "accepted", &before);
    assert_eq!(requested(&conn), ASKED, "no update");
    let mut accepted = was.clone();
    accepted[0].decision = Some(Decision::Accepted);
    assert_eq!(
        matches::pairs(&conn),
        Ok(accepted),
        "the rest of the row as it was"
    );
    derive::derive(&conn).expect("derives the accept");
    assert_eq!(holder(&conn, &ja), holder(&conn, &en), "joined");

    assert_eq!(suggestions::unaccept(&conn, id), Ok(Offer::Made(())));

    assert_eq!(recorded(&conn, id), (None, None, None), "all three cleared");
    assert_eq!(requested(&conn), ASKED, "no update");
    assert_eq!(matches::pairs(&conn), Ok(was), "the row as it was");
}

/// The decision and its update are one transaction (spec §11), so a queue
/// that refuses the update leaves an accept and an Undo accept unmade.
#[test]
fn a_decision_whose_update_is_not_recorded_is_not_kept() {
    let shelf = Shelf::new("suggestions-queue-fails");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let pairs = undecided(&shelf, &conn, 2);
    let (open, accepted) = (pairs[0].2, pairs[1].2);
    assert_eq!(
        suggestions::accept(&conn, accepted, Some(ADMIN)),
        Ok(Offer::Made(()))
    );
    let was = recorded(&conn, accepted);
    conn.execute_batch(
        "CREATE TRIGGER reject_queue_write BEFORE UPDATE ON proposal_processing
         BEGIN SELECT RAISE(ABORT, 'simulated queue failure'); END;",
    )
    .expect("makes the queue refuse");

    for (act, answered) in [
        (
            "accept",
            suggestions::accept_queued(&conn, open, Some(ADMIN)),
        ),
        ("unaccept", suggestions::unaccept_queued(&conn, accepted)),
    ] {
        let error = answered.expect_err(act);
        assert!(error.contains("simulated queue failure"), "{act}: {error}");
    }

    assert_eq!(recorded(&conn, open), (None, None, None), "not accepted");
    assert_eq!(recorded(&conn, accepted), was, "still accepted");
}

/// Why a preview moves nothing, as it says each (spec §4).
const HAND: &str = "a file is held where it is by an admin's hand value";
const RULE: &str = "a file is held where it is by a rule's literal set_series";
const SPLIT: &str = "a Split keeps these files apart";
const PIECE: &str = "a file is one part of a copy in several files, which only joins whole";
const KEY: &str = "the join would put two files under one edition key";
const PENDING: &str = "a change not yet applied already decides where these files go";

/// Where a file under `key` of work `work_id`, in `series`, sits.
fn placed(conn: &Connection, work_id: i64, series: &str, key: &str) -> Placement {
    Placement {
        series_id: conn
            .query_row("SELECT series_id FROM work WHERE id = ?1", [work_id], |r| {
                r.get(0)
            })
            .unwrap_or_else(|e| panic!("work {work_id}'s series: {e}")),
        series: Some(series.to_owned()),
        work: slug(conn, work_id),
        edition: key.to_owned(),
    }
}

/// The preview of an accept of pair `id`.
fn previewed(conn: &Connection, id: i64) -> Preview {
    suggestions::preview(conn, id).unwrap_or_else(|e| panic!("previews pair {id}: {e}"))
}

/// The paths an accept of pair `id` would move.
fn moving(conn: &Connection, id: i64) -> Vec<String> {
    previewed(conn, id)
        .moves
        .into_iter()
        .map(|moved| moved.path)
        .collect()
}

/// A preview of no move, for the reason `why`.
fn stays(why: &str) -> Preview {
    Preview {
        moves: Vec::new(),
        reason: Some(why.to_owned()),
        stranded: Vec::new(),
        moves_again: false,
    }
}

/// Spec §4: accepting the pair would move the raw from its own work to the
/// English work's `ja` edition. The preview says so and leaves the pair
/// undecided, no update asked for, every file where it was and nothing for a
/// derive to write.
#[test]
fn the_preview_names_the_file_that_would_move_and_writes_nothing() {
    let shelf = Shelf::new("suggestions-preview");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let (en, ja, id) = undecided(&shelf, &conn, 1).remove(0);
    let (english, originals) = (holder(&conn, &en), holder(&conn, &ja));
    assert_ne!(english, originals, "the fixture: two works");
    let stood = grouping(&conn).expect("reads where each file sits");

    assert_eq!(
        previewed(&conn, id),
        Preview {
            moves: vec![Moved {
                path: shelf
                    .path("Raw", &volume("Oshinoko", 1))
                    .to_string_lossy()
                    .into_owned(),
                before: placed(&conn, originals, "Oshinoko", "ja"),
                after: placed(&conn, english, "Oshi", "ja"),
                volume: Some(1.0),
                volume_end: None,
            }],
            reason: None,
            stranded: Vec::new(),
            moves_again: false,
        }
    );

    assert_eq!(recorded(&conn, id), (None, None, None), "still undecided");
    assert_eq!(requested(&conn), ASKED, "no update");
    assert_eq!(grouping(&conn), Ok(stood), "every file where it was");
    let (commits, derived) = commits_during(&mut conn, derive::derive);
    derived.expect("derives");
    assert_eq!(commits, 0, "the derive writes nothing");
}

/// An accepted join counts in its directory's tally (spec §2), so raw volume
/// 2, beside volume 1 and unmatched, follows it into the English series, which
/// lacks a volume 2. The preview names both, where the accept then puts them.
#[test]
fn the_preview_names_the_volumes_that_would_follow() {
    let shelf = Shelf::new("suggestions-preview-follow");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let originals = ["01", "02-03"].map(|n| format!("Oshinoko/Oshinoko v{n}.cbz"));
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 1)]),
            ("Raw", "Manga", RAW, &originals),
        ],
    );
    let en = digest(&conn, &roots[0], &volume("Oshi", 1));
    let ja = digest(&conn, &roots[1], &originals[0]);
    let id = pair(&conn, &en, &ja, 0.70);

    let moves = previewed(&conn, id).moves;

    let paths: Vec<&str> = moves.iter().map(|moved| moved.path.as_str()).collect();
    assert_eq!(
        paths,
        originals
            .each_ref()
            .map(|file| shelf.path("Raw", file).to_string_lossy().into_owned()),
        "volume 1 and the range that follows it"
    );
    for moved in &moves {
        assert_eq!(
            (
                moved.before.series.as_deref(),
                moved.after.series.as_deref()
            ),
            (Some("Oshinoko"), Some("Oshi")),
            "{}",
            moved.path
        );
    }
    assert_eq!(
        suggestions::accept(&conn, id, None),
        Ok(Offer::Made(())),
        "accepts it"
    );
    derive::derive(&conn).expect("derives the accept");
    let now = grouping(&conn).expect("reads where each file sits");
    for moved in &moves {
        assert_eq!(now.get(&moved.path), Some(&moved.after), "{}", moved.path);
    }
    assert_eq!(
        moves
            .iter()
            .map(|moved| (moved.volume, moved.volume_end))
            .collect::<Vec<_>>(),
        [(Some(1.0), None), (Some(2.0), Some(3.0))],
        "each names the volume or the range it goes to"
    );
}

/// Two spellings under one key: the copy that moves becomes a spare of the
/// other's edition, a member of none, and the preview still names it and where
/// it goes.
#[test]
fn the_preview_names_a_copy_that_becomes_a_spare() {
    let shelf = Shelf::new("suggestions-preview-spare");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (roots, id) = spelled_two_ways(&shelf, &conn);
    let spaced = holder(&conn, &digest(&conn, &roots[0], &volume(SPACED, 1)));
    let underscored = holder(&conn, &digest(&conn, &roots[1], &volume(UNDERSCORED, 1)));

    assert_eq!(
        previewed(&conn, id),
        Preview {
            moves: vec![Moved {
                path: shelf
                    .path("b", &volume(UNDERSCORED, 1))
                    .to_string_lossy()
                    .into_owned(),
                before: placed(&conn, underscored, UNDERSCORED, "ja"),
                after: placed(&conn, spaced, SPACED, "ja"),
                volume: Some(1.0),
                volume_end: None,
            }],
            reason: None,
            stranded: Vec::new(),
            moves_again: false,
        }
    );
}

/// English and raw volumes 9, paired at 0.65, beside `english` and `raw`,
/// paired at 0.70. `by_hand` then gives the work of one of these, the raw's
/// where `of_raw`, the series or the volume its name lacks, so both stand in a
/// series as volume 1. Answers that pair and volume 9's.
fn seated_only_by_hand(
    shelf: &Shelf,
    conn: &Connection,
    (english, raw): (&str, &str),
    of_raw: bool,
    by_hand: &str,
) -> (i64, i64) {
    let ninth = |series: &str| format!("{series}/{series} v09.cbz");
    let roots = shelved(
        shelf,
        conn,
        &[
            (
                "Volumes",
                "Manga",
                VOLUMES,
                &[english.to_owned(), ninth("Oshi")],
            ),
            ("Raw", "Manga", RAW, &[raw.to_owned(), ninth("Oshinoko")]),
        ],
    );
    let en = digest(conn, &roots[0], english);
    let ja = digest(conn, &roots[1], raw);
    let of = holder(conn, if of_raw { &ja } else { &en });
    assert_eq!(conn.execute(by_hand, [of]), Ok(1), "the fixture: {by_hand}");
    derive::derive(conn).expect("derives the hand value");
    for file in [&en, &ja] {
        let stands: (bool, Option<f64>) = conn
            .query_row(
                "SELECT series_id IS NOT NULL, volume FROM work WHERE id = ?1",
                [holder(conn, file)],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("the file's work");
        assert_eq!(
            stands,
            (true, Some(1.0)),
            "the fixture: in a series, volume 1"
        );
    }
    let ninths = pair(
        conn,
        &digest(conn, &roots[0], &ninth("Oshi")),
        &digest(conn, &roots[1], &ninth("Oshinoko")),
        0.65,
    );
    (pair(conn, &en, &ja, 0.70), ninths)
}

/// A raw whose name gives no volume, numbered 1 by hand.
fn a_raw_numbered_by_hand(shelf: &Shelf, conn: &Connection) -> (i64, i64) {
    seated_only_by_hand(
        shelf,
        conn,
        ("Oshi/Oshi v01.cbz", "Oshinoko/Oshinoko.cbz"),
        true,
        "UPDATE work SET volume = 1, volume_hand = 1 WHERE id = ?1",
    )
}

/// An English book whose name gives no volume, numbered 1 by hand.
fn an_english_book_numbered_by_hand(shelf: &Shelf, conn: &Connection) -> (i64, i64) {
    seated_only_by_hand(
        shelf,
        conn,
        ("Oshi/Oshi.cbz", "Oshinoko/Oshinoko v01.cbz"),
        false,
        "UPDATE work SET volume = 1, volume_hand = 1 WHERE id = ?1",
    )
}

/// A raw volume 1 whose name gives no series, put in its series by hand.
fn a_raw_given_its_series_by_hand(shelf: &Shelf, conn: &Connection) -> (i64, i64) {
    seated_only_by_hand(
        shelf,
        conn,
        ("Oshi/Oshi v01.cbz", "v01.cbz"),
        true,
        "UPDATE work SET (series_id, series_id_hand) =
           (SELECT id, id FROM series WHERE sort_title = 'Oshinoko') WHERE id = ?1",
    )
}

/// Spec §1: derive seats a file by the series and the volume its name gives,
/// so a file only a hand value puts in a series' volume joins nothing. Its pair
/// is not open and an accept is refused; volume 9's, beside it, is open.
#[test]
fn a_file_only_a_hand_value_seats_takes_no_part() {
    for (name, build) in [
        (
            "raw-volume",
            a_raw_numbered_by_hand as fn(&Shelf, &Connection) -> (i64, i64),
        ),
        ("english-volume", an_english_book_numbered_by_hand),
        ("raw-series", a_raw_given_its_series_by_hand),
    ] {
        let shelf = Shelf::new(&format!("suggestions-hand-seat-{name}"));
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let (by_hand, ninths) = build(&shelf, &conn);

        assert_eq!(listed(&conn, Listing::Open), [ninths], "{name}");
        assert_eq!(
            suggestions::accept(&conn, by_hand, None),
            Ok(Offer::Refused(format!(
                "pair {by_hand} is not an open align suggestion now"
            ))),
            "{name}"
        );

        decided(
            &conn,
            by_hand,
            Some(Decision::Accepted),
            "2026-12-20 09:00:00",
        );
        derive::derive(&conn).expect("derives the accept");
        assert!(
            !effect_of(&conn, by_hand).0,
            "{name}: derive joins nothing by it"
        );
    }
}

/// A hand value over a name that gives a series and a volume changes nothing
/// derive seats a file by, so the pair lists as it did, whichever side carries
/// the value and whether or not it agrees with the name. On the raw's work it
/// holds the raw; on the English work, the host's, the raw still moves.
#[test]
fn a_hand_value_over_a_name_that_seats_its_file_changes_no_listing() {
    for by_hand in [
        "title_hand = 'Oshi no Ko'",
        "volume = 1, volume_hand = 1",
        "volume = 7, volume_hand = 7",
        "series_id_hand = series_id",
        "(series_id, series_id_hand) = (SELECT id, id FROM series WHERE sort_title = 'Elsewhere')",
    ] {
        for on_raw in [true, false] {
            let shelf = Shelf::new("suggestions-hand-over-a-name");
            let library = Library::open_in_memory().expect("open");
            let conn = library.conn();
            let (en, ja, id) = undecided(&shelf, &conn, 1).remove(0);
            conn.execute("INSERT INTO series (sort_title) VALUES ('Elsewhere')", [])
                .expect("adds a series");
            let of = holder(&conn, if on_raw { &ja } else { &en });
            assert_eq!(
                conn.execute(&format!("UPDATE work SET {by_hand} WHERE id = ?1"), [of]),
                Ok(1),
                "sets {by_hand}"
            );
            derive::derive(&conn).expect("derives the hand value");

            assert_eq!(
                listed(&conn, Listing::Open),
                [id],
                "{by_hand}, on the raw: {on_raw}"
            );
            let preview = previewed(&conn, id);
            if on_raw {
                assert_eq!(preview, stays(HAND), "{by_hand}");
            } else {
                assert_eq!(
                    preview
                        .moves
                        .iter()
                        .map(|moved| &moved.path)
                        .collect::<Vec<_>>(),
                    [&shelf
                        .path("Raw", &volume("Oshinoko", 1))
                        .to_string_lossy()
                        .into_owned()],
                    "{by_hand}"
                );
            }
        }
    }
}

/// Work `work_id` given its own series by hand, which holds it there.
fn held_by_hand(conn: &Connection, work_id: i64) {
    assert_eq!(
        conn.execute(
            "UPDATE work SET series_id_hand = series_id WHERE id = ?1",
            [work_id],
        ),
        Ok(1),
        "an admin sets work {work_id}'s series"
    );
}

/// A rule whose literal `set_series` gives each file under `directory` the
/// series its name already gives it, which holds it there.
fn held_by_a_rule(conn: &Connection, directory: &str) {
    rule_naming(conn, directory, directory);
    derive::derive(conn).expect("derives the rule");
}

/// A rule giving each file under `directory` the series `series`, which no
/// derive has read yet.
fn rule_naming(conn: &Connection, directory: &str, series: &str) {
    rules::create(
        conn,
        &rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: rules::RuleKind::Prefix,
            pattern: format!("{directory}/"),
            match_on: rules::MatchOn::Path,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: Some(series.to_owned()),
            note: None,
        },
    )
    .expect("adds the rule");
}

/// Spec §4: hand still wins, so the accept would move nothing, and the
/// preview says what holds the raw.
#[test]
fn an_accept_a_hand_value_stops_previews_no_move_and_says_why() {
    let shelf = Shelf::new("suggestions-preview-hand");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, ja, id) = undecided(&shelf, &conn, 1).remove(0);
    held_by_hand(&conn, holder(&conn, &ja));

    assert_eq!(previewed(&conn, id), stays(HAND));
}

/// Spec §4: a rule's literal `set_series` on the raw's directory holds the
/// raw. A hand value beside it changes no answer, as the rule alone holds it.
#[test]
fn an_accept_a_rule_stops_previews_no_move_and_names_the_rule() {
    let shelf = Shelf::new("suggestions-preview-rule");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, ja, id) = undecided(&shelf, &conn, 1).remove(0);
    held_by_a_rule(&conn, "Oshinoko");
    assert_eq!(listed(&conn, Listing::Open), [id], "the fixture: open");

    assert_eq!(previewed(&conn, id), stays(RULE));

    held_by_hand(&conn, holder(&conn, &ja));
    assert_eq!(previewed(&conn, id), stays(RULE), "held by both");
}

/// Two copies under one key join before the two-key pairs do, by a link of
/// their own, and what holds the one that would move is named there too.
#[test]
fn a_hold_on_a_copy_under_one_label_is_named() {
    for (why, hold) in [
        (
            HAND,
            (|conn, file| held_by_hand(conn, holder(conn, file))) as fn(&Connection, &str),
        ),
        (RULE, |conn, _| held_by_a_rule(conn, UNDERSCORED)),
    ] {
        let shelf = Shelf::new("suggestions-preview-held-copy");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let (roots, id) = spelled_two_ways(&shelf, &conn);
        let mover = volume(UNDERSCORED, 1);
        assert_eq!(
            moving(&conn, id),
            [shelf.path("b", &mover).to_string_lossy()],
            "the fixture: the underscored copy would move"
        );
        hold(&conn, &digest(&conn, &roots[1], &mover));

        assert_eq!(previewed(&conn, id), stays(why));
    }
}

/// A hand value on the host never stops a join, so the raw still moves. The
/// host's hand document is gone from its directory, and the preview does not
/// write it back as a derive would.
#[test]
fn a_hand_value_on_the_host_stops_nothing() {
    let shelf = Shelf::new("suggestions-preview-hand-host");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (en, _, id) = undecided(&shelf, &conn, 1).remove(0);
    let english = holder(&conn, &en);
    conn.execute("UPDATE root SET keeps_documents = 1", [])
        .expect("every directory keeps documents");
    conn.execute(
        "UPDATE work SET title_hand = 'Oshi no Ko' WHERE id = ?1",
        [english],
    )
    .expect("an admin titles the English work");
    hand::save(&conn, english).expect("saves its document");
    let document = hand::path_for(&conn, english)
        .expect("addresses the work")
        .expect("a work under a directory has an address");
    std::fs::remove_file(&document).expect("takes the document away");

    assert_eq!(
        moving(&conn, id),
        [shelf.path("Raw", &volume("Oshinoko", 1)).to_string_lossy()]
    );

    assert!(!document.exists(), "the preview writes no document");
    derive::derive(&conn).expect("derives");
    assert!(
        document.exists(),
        "the fixture: a derive writes the document back"
    );
}

/// Raw volume 1 in one file, shown for its pages, and in two part files, one
/// copy and its spare, beside `other`'s volume 1 under `label`; the first
/// part is paired with that volume at 0.70.
fn a_part_of_a_copy(shelf: &Shelf, conn: &Connection, other: &str, label: Label) -> i64 {
    let whole = volume(SPACED, 1);
    let parts = [1, 2].map(|n| format!("{SPACED}/v01/{SPACED} v01 part{n}.cbz"));
    write_archive(&shelf.path("Raw", &whole), 7);
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Other", "Manga", label, &[volume(other, 1)]),
            ("Raw", "Manga", RAW, &parts),
        ],
    );
    let part = digest(conn, &roots[1], &parts[0]);
    let spares: i64 = conn
        .query_row(
            "SELECT count(*) FROM spare WHERE edition_id =
               (SELECT edition_id FROM member WHERE sha256 = ?1)",
            [digest(conn, &roots[1], &whole)],
            |r| r.get(0),
        )
        .expect("counts the shown file's spares");
    assert_eq!(spares, 2, "the fixture: both parts are its spares");
    let other = digest(conn, &roots[0], &volume(other, 1));
    pair(conn, &other, &part, 0.70)
}

/// English volume 1 and two copies of its raw, each an edition of its own:
/// one joins the English work at 0.95 and an admin split the other from it.
/// The two copies are paired at 0.70.
fn a_copy_split_from_the_host(shelf: &Shelf, conn: &Connection) -> i64 {
    let copies = [volume("Oshinoko", 1), SECOND.to_owned()];
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 1)]),
            ("Raw", "Manga", RAW, &copies),
        ],
    );
    let manga = libraries::id_of(conn, "Manga")
        .expect("reads the libraries")
        .expect("Manga");
    libraries::set_each_copy_an_edition(conn, manga, true).expect("shows each copy");
    let en = digest(conn, &roots[0], &volume("Oshi", 1));
    let [joined, split] = copies.map(|file| digest(conn, &roots[1], &file));
    pair(conn, &en, &joined, 0.95);
    let apart = pair(conn, &en, &split, 0.95);
    matches::set_state(conn, &[apart], State::Split, None).expect("splits the second copy");
    derive::derive(conn).expect("derives the join and the Split");
    assert_eq!(
        (
            holder(conn, &joined) == holder(conn, &en),
            holder(conn, &split) == holder(conn, &en)
        ),
        (true, false),
        "the fixture: one copy on the English work, the split one on its own"
    );
    pair(conn, &joined, &split, 0.70)
}

/// A part of a spare copy lists as any spare does, as no stored row marks it,
/// and derive joins no copy by one of its parts: under two keys or one, the
/// preview says so.
#[test]
fn an_accept_of_one_part_of_a_copy_previews_no_move_and_says_why() {
    for (other, label) in [("Love Is War", VOLUMES), (UNDERSCORED, RAW)] {
        let shelf = Shelf::new("suggestions-preview-part");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let id = a_part_of_a_copy(&shelf, &conn, other, label);
        assert_eq!(listed(&conn, Listing::Open), [id], "{other}: open");

        assert_eq!(previewed(&conn, id), stays(PIECE), "{other}");
    }
}

/// The Split is between the English volume and one copy, and the accept is of
/// the two copies: it would bring the split file into the English volume's
/// work, so it joins nothing, and the preview names the Split.
#[test]
fn an_accept_a_split_stops_previews_no_move_and_names_the_split() {
    let shelf = Shelf::new("suggestions-preview-split");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = a_copy_split_from_the_host(&shelf, &conn);
    assert_eq!(listed(&conn, Listing::Open), [id], "the fixture: open");

    assert_eq!(previewed(&conn, id), stays(SPLIT));
}

/// English volume 1 of `joined` and of `other`, and raw volume 1, accepted at
/// 0.80 into `joined`'s work. The raw and `other` are paired at 0.70: no work
/// takes both English volumes, which share a key.
fn a_raw_joined_elsewhere(shelf: &Shelf, conn: &Connection, joined: &str, other: &str) -> i64 {
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Joined", "Manga", VOLUMES, &[volume(joined, 1)]),
            ("Other", "Manga", VOLUMES, &[volume(other, 1)]),
            ("Raw", "Manga", RAW, &[volume("Oshinoko", 1)]),
        ],
    );
    let [joined, other, raw] = [(0, joined), (1, other), (2, "Oshinoko")]
        .map(|(at, series): (usize, _)| digest(conn, &roots[at], &volume(series, 1)));
    let accepted = pair(conn, &joined, &raw, 0.80);
    decided(
        conn,
        accepted,
        Some(Decision::Accepted),
        "2026-12-20 09:00:00",
    );
    derive::derive(conn).expect("derives the accept");
    assert_eq!(
        holder(conn, &raw),
        holder(conn, &joined),
        "the fixture: the raw joined"
    );
    pair(conn, &other, &raw, 0.70)
}

/// Gin's English is left behind when its originals join Hana at 0.80, and takes in
/// Yuki, under `yuki`'s key, at 0.78, both accepted. Aoi, the oldest, holds
/// `ko`, and is paired with Hana at 0.70: that join would leave Gin's Korean
/// behind too, beside its English and so beside Yuki. With `split`, an admin
/// split Yuki from Gin's Korean.
fn a_join_leaving_files_behind(shelf: &Shelf, conn: &Connection, yuki: Label, split: bool) -> i64 {
    let dirs: [(&str, &str, Label); 6] = [
        ("Korean", "Aoi", ("ko", "official", "ko")),
        ("English", "Hana", VOLUMES),
        ("Scans", "Gin", ("en", "fan", "en")),
        ("Raw", "Gin", RAW),
        ("RawKo", "Gin", ("ko", "raw", "ko")),
        ("Yuki", "Yuki", yuki),
    ];
    let files = dirs.map(|(_, series, _)| [volume(series, 1)]);
    let shelves: Vec<(&str, &str, Label, &[String])> = dirs
        .iter()
        .zip(&files)
        .map(|(&(name, _, label), files)| (name, "Manga", label, files.as_slice()))
        .collect();
    let roots = shelved(shelf, conn, &shelves);
    let digests: Vec<String> = roots
        .iter()
        .zip(&files)
        .map(|(root, [file])| digest(conn, root, file))
        .collect();
    let [aoi, hana, gin_en, gin_ja, gin_ko, yuki] = &digests[..] else {
        unreachable!("six files")
    };
    if split {
        let apart = pair(conn, yuki, gin_ko, 0.95);
        matches::set_state(conn, &[apart], State::Split, None).expect("splits Yuki from Gin");
    }
    for (one, two, v) in [(hana, gin_ja, 0.80), (gin_en, yuki, 0.78)] {
        let id = pair(conn, one, two, v);
        decided(conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
    }
    derive::derive(conn).expect("derives the accepts");
    assert_eq!(
        [gin_ja, gin_ko, yuki].map(|file| holder(conn, file)),
        [hana, hana, gin_en].map(|file| holder(conn, file)),
        "the fixture: Gin's originals on Hana's work, Yuki on Gin's"
    );
    pair(conn, aoi, hana, 0.70)
}

/// [`left_behind`]'s pair, for volume 1.
fn a_copy_left_behind_for_its_key(shelf: &Shelf, conn: &Connection) -> i64 {
    left_behind(shelf, conn, 1).id
}

/// What [`left_behind`] builds: the `ja-2` the English work holds, the copy
/// that joined it, the one left behind and the pair of those two.
struct LeftBehind {
    holds: String,
    joined: String,
    left: String,
    id: i64,
}

/// Two copies of raw volume `n`, each an edition of its own, `ja` and `ja-2`.
/// The first joins the English work at 0.95, which holds a `ja-2` already, so
/// the second is left behind. The two copies are paired at 0.70.
fn left_behind(shelf: &Shelf, conn: &Connection, n: u32) -> LeftBehind {
    let copies = [
        volume("Oshinoko", n),
        format!("Oshinoko/v{n:02}/Oshinoko v{n:02}b.cbz"),
    ];
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", n)]),
            (
                "Scans",
                "Manga",
                ("ja-2", "fan", "ja"),
                &[volume("Oshi", n)],
            ),
            ("Raw", "Manga", RAW, &copies),
        ],
    );
    let manga = libraries::id_of(conn, "Manga")
        .expect("reads the libraries")
        .expect("Manga");
    libraries::set_each_copy_an_edition(conn, manga, true).expect("shows each copy");
    let en = digest(conn, &roots[0], &volume("Oshi", n));
    let holds = digest(conn, &roots[1], &volume("Oshi", n));
    let [joined, left] = copies.map(|file| digest(conn, &roots[2], &file));
    pair(conn, &en, &joined, 0.95);
    derive::derive(conn).expect("derives the join");
    assert_eq!(
        (
            holder(conn, &joined) == holder(conn, &en),
            holder(conn, &left) == holder(conn, &en)
        ),
        (true, false),
        "the fixture: one copy on the English work, the other left behind"
    );
    let id = pair(conn, &joined, &left, 0.70);
    LeftBehind {
        holds,
        joined,
        left,
        id,
    }
}

/// English volume 1, its alt translation and its raw. An accept of the raw
/// with the English at 0.75 waits for a derive, which will put the raw on the
/// work holding both; the raw and the alt translation are paired at 0.70.
fn settled_by_an_accept_not_derived(shelf: &Shelf, conn: &Connection) -> i64 {
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 1)]),
            ("Fan", "Manga", ("fan", "fan", "en"), &[volume("Oshi", 1)]),
            ("Raw", "Manga", RAW, &[volume("Oshinoko", 1)]),
        ],
    );
    let [en, fan, raw] = [(0, "Oshi"), (1, "Oshi"), (2, "Oshinoko")]
        .map(|(at, series): (usize, _)| digest(conn, &roots[at], &volume(series, 1)));
    let waiting = pair(conn, &en, &raw, 0.75);
    decided(
        conn,
        waiting,
        Some(Decision::Accepted),
        "2026-12-20 09:00:00",
    );
    pair(conn, &fan, &raw, 0.70)
}

/// English volume 1 with its raw, accepted into its work at 0.80, and an alt
/// translation of another name an admin split from the raw. The alt translation
/// and the English volume are paired at 0.70.
fn a_file_split_from_a_guest(shelf: &Shelf, conn: &Connection) -> i64 {
    let roots = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Oshi", 1)]),
            ("Raw", "Manga", RAW, &[volume("Oshinoko", 1)]),
            ("Fan", "Manga", ("fan", "fan", "en"), &[volume("Star", 1)]),
        ],
    );
    let [en, raw, fan] = [(0, "Oshi"), (1, "Oshinoko"), (2, "Star")]
        .map(|(at, series): (usize, _)| digest(conn, &roots[at], &volume(series, 1)));
    let accepted = pair(conn, &en, &raw, 0.80);
    decided(
        conn,
        accepted,
        Some(Decision::Accepted),
        "2026-12-20 09:00:00",
    );
    let apart = pair(conn, &raw, &fan, 0.95);
    matches::set_state(conn, &[apart], State::Split, None).expect("splits the alt translation");
    derive::derive(conn).expect("derives the accept and the Split");
    pair(conn, &en, &fan, 0.70)
}

/// One raw volume under three spellings and one key. The second joined the
/// first's set by an accept at 0.80, and an admin split the third from the
/// first. The second and the third are paired at 0.70.
fn a_copy_split_from_its_set(shelf: &Shelf, conn: &Connection) -> i64 {
    let spellings = [SPACED, UNDERSCORED, "Kaguya sama Zunousen"];
    let files = spellings.map(|series| [volume(series, 1)]);
    let roots = shelved(
        shelf,
        conn,
        &[
            ("a", "Manga", RAW, &files[0]),
            ("b", "Manga", RAW, &files[1]),
            ("c", "Manga", RAW, &files[2]),
        ],
    );
    let [first, second, third] = [0, 1, 2].map(|at| digest(conn, &roots[at], &files[at][0]));
    let accepted = pair(conn, &first, &second, 0.80);
    decided(
        conn,
        accepted,
        Some(Decision::Accepted),
        "2026-12-20 09:00:00",
    );
    let apart = pair(conn, &first, &third, 0.95);
    matches::set_state(conn, &[apart], State::Split, None).expect("splits the third");
    derive::derive(conn).expect("derives the accept and the Split");
    pair(conn, &second, &third, 0.70)
}

/// What [`every_open_suggestion_previews_a_move_or_a_reason`] builds, each a
/// store whose open pair an accept cannot join, with what the preview says.
type Refused = (&'static str, fn(&Shelf, &Connection) -> i64, &'static str);
const REFUSED: [Refused; 9] = [
    (
        "the-movers-key-is-taken",
        |shelf, conn| a_raw_joined_elsewhere(shelf, conn, "Oshi", "Oshi Colour"),
        KEY,
    ),
    (
        "the-key-of-a-file-it-brings-is-taken",
        |shelf, conn| a_raw_joined_elsewhere(shelf, conn, "Oshi Colour", "Oshi"),
        KEY,
    ),
    (
        "a-file-left-behind-meets-its-key",
        |shelf, conn| a_join_leaving_files_behind(shelf, conn, ("ko", "raw", "ko"), false),
        KEY,
    ),
    (
        "a-file-left-behind-meets-a-split",
        |shelf, conn| a_join_leaving_files_behind(shelf, conn, ("fan", "raw", "en"), true),
        SPLIT,
    ),
    (
        "a-copy-left-behind-for-its-key",
        a_copy_left_behind_for_its_key,
        KEY,
    ),
    (
        "a-copy-split-from-the-host",
        a_copy_split_from_the_host,
        SPLIT,
    ),
    (
        "a-file-split-from-a-guest",
        a_file_split_from_a_guest,
        SPLIT,
    ),
    (
        "a-copy-split-from-its-set",
        a_copy_split_from_its_set,
        SPLIT,
    ),
    (
        "settled-by-an-accept-not-derived",
        settled_by_an_accept_not_derived,
        PENDING,
    ),
];

/// Every way derive refuses an accepted pair, or finds it settled already,
/// previews no move and says which.
#[test]
fn an_accept_derive_refuses_previews_no_move_and_says_why() {
    let mut wrong = Vec::new();
    for (name, build, why) in REFUSED {
        let shelf = Shelf::new(&format!("suggestions-refused-{name}"));
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let id = build(&shelf, &conn);
        assert!(
            listed(&conn, Listing::Open).contains(&id),
            "the fixture {name}: open"
        );
        let preview = previewed(&conn, id);
        if preview != stays(why) {
            wrong.push((name, preview));
        }
    }
    assert_eq!(wrong, [], "each says why it moves nothing");
}

/// A split pair is in no listing, and an accept of it joins nothing while the
/// Split stands.
#[test]
fn a_split_pair_previews_no_move_and_names_the_split() {
    let shelf = Shelf::new("suggestions-preview-split-pair");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = undecided(&shelf, &conn, 1)[0].2;
    matches::set_state(&conn, &[id], State::Split, None).expect("splits it");

    assert_eq!(previewed(&conn, id), stays(SPLIT));
}

/// A preview says what its own accept changes. With volume 1's accept, or a
/// rule on volume 1's raw, waiting for a derive, the preview of volume 2 names
/// volume 2's raw alone; and held, volume 2 moves nothing and says why.
#[test]
fn a_preview_leaves_out_what_another_change_has_yet_to_move() {
    for waiting in ["an accept", "a rule"] {
        let shelf = Shelf::new("suggestions-preview-pending");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let pairs = undecided(&shelf, &conn, 2);
        let (_, ja, id) = &pairs[1];
        if waiting == "an accept" {
            assert_eq!(
                suggestions::accept(&conn, pairs[0].2, Some(ADMIN)),
                Ok(Offer::Made(())),
                "accepts volume 1"
            );
        } else {
            rule_naming(&conn, "Oshinoko/v01", "Elsewhere");
        }
        let stood = grouping(&conn).expect("reads where each file sits");

        assert_eq!(
            moving(&conn, *id),
            [shelf.path("Raw", &volume("Oshinoko", 2)).to_string_lossy()],
            "{waiting} waiting"
        );

        held_by_hand(&conn, holder(&conn, ja));
        assert_eq!(previewed(&conn, *id), stays(HAND), "{waiting} waiting");
        assert_eq!(
            grouping(&conn),
            Ok(stood),
            "{waiting} waits still: the preview applied nothing"
        );
    }
}

/// An accept that nothing stops and nothing follows still gives a reason: the
/// pair is in effect, so accepting it again moves nothing.
#[test]
fn a_preview_of_an_accept_in_effect_says_the_matches_decide() {
    let shelf = Shelf::new("suggestions-preview-no-reason");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = undecided(&shelf, &conn, 1)[0].2;
    decided(&conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
    derive::derive(&conn).expect("derives the accept");

    assert_eq!(
        previewed(&conn, id),
        stays("the library's matches already decide where these files go")
    );
}

/// A store in a file, in a directory of its own, for a second connection to it.
fn in_a_file(label: &str) -> (crate::tests::TempDir, Library) {
    let store = crate::tests::tempdir(label);
    let library = Library::open(&store.path().join("library.db")).expect("open");
    (store, library)
}

/// A pair whose accept moves a file, or with `refused` one a taken key stops,
/// which offers a rule and so tries that rule too, and what its preview
/// answers while nothing else uses the store.
fn previewed_alone(
    shelf: &Shelf,
    conn: &Connection,
    refused: bool,
) -> (i64, suggestions::Explained) {
    let id = if refused {
        Kanzenban::new(shelf, conn).volumes[0].2
    } else {
        undecided(shelf, conn, 1)[0].2
    };
    let alone = suggestions::explain(conn, id).expect("explains the preview");
    let tries_a_rule = matches!(
        &alone.blocked,
        Some(Blocked::KeyTaken { ways, .. }) if ways.set_series.is_ok()
    );
    assert_eq!(
        (alone.preview.moves.is_empty(), tries_a_rule),
        (refused, refused),
        "the fixture"
    );
    (id, alone)
}

/// A preview needs no write lock (O1023), so opening a row holds up no
/// reader's save: with another connection's write under way and no wait
/// allowed, it answers as it does alone.
#[test]
fn a_preview_takes_no_write_lock() {
    for refused in [false, true] {
        let shelf = Shelf::new("suggestions-preview-writer");
        let (_store, library) = in_a_file("suggestions-preview-writer-store");
        let conn = library.conn();
        let (id, alone) = previewed_alone(&shelf, &conn, refused);
        let writer = library.working().expect("a second connection");
        writer
            .execute_batch("BEGIN IMMEDIATE; DELETE FROM content_match;")
            .expect("another write is under way");
        conn.busy_timeout(std::time::Duration::ZERO)
            .expect("waits for no lock");

        assert_eq!(
            suggestions::explain(&conn, id),
            Ok(alone),
            "refused: {refused}"
        );
    }
}

/// A preview answers from one state of the store: in a read transaction, the
/// one that transaction sees, whatever another connection has committed since,
/// and after it the store as it then stands.
#[test]
fn a_preview_reads_one_state_of_the_store() {
    for refused in [false, true] {
        let shelf = Shelf::new("suggestions-preview-snapshot");
        let (_store, library) = in_a_file("suggestions-preview-snapshot-store");
        let conn = library.conn();
        let (id, alone) = previewed_alone(&shelf, &conn, refused);
        let writer = library.working().expect("a second connection");
        let reading = crate::one_snapshot(&conn)
            .expect("begins to read")
            .expect("in no transaction yet");
        assert_eq!(
            recorded(&conn, id),
            (None, None, None),
            "the state it reads"
        );
        writer
            .execute_batch("DELETE FROM content_match")
            .expect("another connection commits");

        assert_eq!(
            suggestions::explain(&conn, id),
            Ok(alone),
            "refused: {refused}: the state it reads"
        );
        drop(reading);
        assert_eq!(
            suggestions::explain(&conn, id),
            Err(format!("there is no pair {id}")),
            "refused: {refused}: the store as it stands"
        );
    }
}

/// Nothing of one preview serves the next: where another connection's scan or
/// accept changed what this accept would move, a new preview names exactly the
/// files the accept and its derive then move, from and to where they do.
#[test]
fn a_preview_after_a_change_elsewhere_names_what_the_accept_then_moves() {
    for change in ["a scan", "another accept"] {
        let shelf = Shelf::new("suggestions-preview-changed");
        let (_store, library) = in_a_file("suggestions-preview-changed-store");
        let conn = library.conn();
        let english = ["01", "05"].map(|n| format!("Oshi/Oshi v{n}.cbz"));
        let originals = ["01", "05", "02-03"].map(|n| format!("Oshinoko/Oshinoko v{n}.cbz"));
        let roots = shelved(
            &shelf,
            &conn,
            &[
                ("Volumes", "Manga", VOLUMES, &english),
                ("Raw", "Manga", RAW, &originals),
            ],
        );
        let [id, other] = [0, 1].map(|n: usize| {
            pair(
                &conn,
                &digest(&conn, &roots[0], &english[n]),
                &digest(&conn, &roots[1], &originals[n]),
                0.70,
            )
        });
        let first = previewed(&conn, id);

        let elsewhere = library.working().expect("a second connection");
        if change == "a scan" {
            write_archive(&shelf.path("Raw", "Oshinoko/Oshinoko v07.cbz"), 3);
            scan::scan_root(&elsewhere, &roots[1]).expect("scans the new file");
        } else {
            assert_eq!(
                suggestions::accept(&elsewhere, other, None),
                Ok(Offer::Made(())),
                "accepts the other pair"
            );
        }
        derive::derive(&elsewhere).expect("derives the change");

        let second = previewed(&conn, id);
        assert_ne!(second, first, "the fixture: {change} changes the answer");
        let stood = grouping_with_spares(&conn).expect("reads where each file sits");
        assert_eq!(
            suggestions::accept(&conn, id, None),
            Ok(Offer::Made(())),
            "{change}: accepts it"
        );
        derive::derive(&conn).expect("derives the accept");
        let stands = grouping_with_spares(&conn).expect("reads where each file sits");
        let moved: Vec<_> = stood
            .iter()
            .filter(|(path, at)| stands.get(*path) != Some(*at))
            .map(|(path, at)| (path.clone(), Some(at.clone()), stands.get(path).cloned()))
            .collect();
        assert_eq!(
            second
                .moves
                .into_iter()
                .map(|moved| (moved.path, Some(moved.before), Some(moved.after)))
                .collect::<Vec<_>>(),
            moved,
            "{change}"
        );
    }
}

/// An id no pair holds is an error, as it is to the decisions.
#[test]
fn a_missing_pair_has_no_preview() {
    let library = Library::open_in_memory().expect("open");

    assert_eq!(
        suggestions::preview(&library.conn(), 7),
        Err("there is no pair 7".to_owned())
    );
}

/// Builds a store and answers nothing, as the listing finds its pairs.
type Fixture = fn(&Shelf, &Connection);

/// A store for each way §1 reads a pair as open, beside [`REFUSED`]'s.
const OPEN_FIXTURES: [(&str, Fixture); 17] = [
    ("english-and-originals", |shelf, conn| {
        undecided(shelf, conn, 2);
    }),
    ("two-spellings", |shelf, conn| {
        spelled_two_ways(shelf, conn);
    }),
    ("two-spellings-titled", |shelf, conn| {
        spelled_two_ways_and_titled(shelf, conn);
    }),
    ("two-spellings-to-hash", |shelf, conn| {
        spelled_two_ways_with_one_to_hash(shelf, conn);
    }),
    ("two-numbers", |shelf, conn| {
        numbered_apart(shelf, conn);
    }),
    ("a-spare", |shelf, conn| {
        paired_with_a_spare(shelf, conn);
    }),
    ("the-raw-twice", |shelf, conn| {
        with_the_raw_twice(shelf, conn);
    }),
    ("one-in-each-listing", |shelf, conn| {
        one_in_each_listing(shelf, conn);
    }),
    ("beside-a-split-and-an-accept", |shelf, conn| {
        open_split_and_accepted(shelf, conn);
    }),
    ("a-joined-originals-series", |shelf, conn| {
        joined_raw_and_another(shelf, conn, "Love Is War", 1, &volume(UNDERSCORED, 1));
    }),
    ("a-joined-originals-number", |shelf, conn| {
        joined_raw_and_another(shelf, conn, "Love Is War", 2, &volume(UNDERSCORED, 2));
    }),
    ("a-part-under-two-labels", |shelf, conn| {
        a_part_of_a_copy(shelf, conn, "Love Is War", VOLUMES);
    }),
    ("a-part-under-one-label", |shelf, conn| {
        a_part_of_a_copy(shelf, conn, UNDERSCORED, RAW);
    }),
    ("a-held-raw", |shelf, conn| {
        undecided(shelf, conn, 1);
        held_by_a_rule(conn, "Oshinoko");
    }),
    ("a-raw-numbered-by-hand", |shelf, conn| {
        a_raw_numbered_by_hand(shelf, conn);
    }),
    ("an-english-book-numbered-by-hand", |shelf, conn| {
        an_english_book_numbered_by_hand(shelf, conn);
    }),
    ("a-raw-given-its-series-by-hand", |shelf, conn| {
        a_raw_given_its_series_by_hand(shelf, conn);
    }),
];

/// The Open listing reads §1 from the stored works and a preview asks derive,
/// so each open suggestion of every fixture above moves a file or says why not.
/// A listing that reads one of these stores otherwise than derive fails here.
#[test]
fn every_open_suggestion_previews_a_move_or_a_reason() {
    let mut silent = Vec::new();
    let mut check = |name: &'static str, build: &dyn Fn(&Shelf, &Connection)| {
        let shelf = Shelf::new(&format!("suggestions-every-{name}"));
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        build(&shelf, &conn);
        let open = listed(&conn, Listing::Open);
        assert_ne!(open, Vec::<i64>::new(), "the fixture {name}: lists a pair");
        for id in open {
            let Preview { moves, reason, .. } = previewed(&conn, id);
            if moves.is_empty() && reason.is_none() {
                silent.push((name, id));
            }
        }
    };
    for (name, build) in OPEN_FIXTURES {
        check(name, &build);
    }
    for (name, build, _) in REFUSED {
        check(name, &|shelf, conn| {
            build(shelf, conn);
        });
    }
    assert_eq!(silent, [], "open, and neither a move nor a reason");
}

/// Each Open pair and what the list marks it by, as its preview words that
/// refusal. Read with every write refused, as the list's pool reads.
fn marked(conn: &Connection) -> Vec<(i64, Option<String>)> {
    let listed = suggestions::volumes(conn, Listing::Open).expect("lists Open");
    conn.pragma_update(None, "query_only", true)
        .expect("refuses every write");
    let refused = suggestions::cannot_apply(conn, &listed);
    conn.pragma_update(None, "query_only", false)
        .expect("writes again");
    let refused = refused.expect("reads what an accept cannot apply");
    listed
        .iter()
        .map(|suggestion| {
            let mark = refused.get(&suggestion.id);
            (
                suggestion.id,
                mark.map(|mark| suggestions::refused_because(mark.why).to_owned()),
            )
        })
        .collect()
}

/// What reading the marks of one open row and of three takes, as the times
/// `held_work` looks up a volume's work, the times the copies are picked and
/// the times what the joins read of the library is read: over `joined` volumes
/// already joined to their originals, with one more row, last, whose pair links two
/// copies under one key where `one_key`.
fn cost_of_marks(joined: u32, one_key: bool) -> [[usize; 3]; 2] {
    let shelf = Shelf::new("suggestions-marks-cost");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let named = |of: &str, n: u32| {
        let letter = char::from_u32(u32::from('A') + n).expect("a letter");
        volume(&format!("{of} {letter}"), 1)
    };
    let english: Vec<String> = (0..joined + 3).map(|n| named("English", n)).collect();
    let mut originals: Vec<String> = (0..joined + 3).map(|n| named("Raw", n)).collect();
    if one_key {
        originals.push(volume(SPACED, 1));
    }
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Volumes", "Manga", VOLUMES, &english),
            ("Raw", "Manga", RAW, &originals),
            ("Again", "Manga", RAW, &[volume(UNDERSCORED, 1)]),
        ],
    );
    let mut open: Vec<i64> = Vec::new();
    for (n, (en, ja)) in english.iter().zip(&originals).enumerate() {
        let (en, ja) = (digest(&conn, &roots[0], en), digest(&conn, &roots[1], ja));
        if n < joined as usize {
            pair(&conn, &en, &ja, 0.95);
        } else {
            open.push(pair(&conn, &en, &ja, 0.70));
        }
    }
    if one_key {
        let spaced = digest(&conn, &roots[1], &volume(SPACED, 1));
        let underscored = digest(&conn, &roots[2], &volume(UNDERSCORED, 1));
        open.push(pair(&conn, &spaced, &underscored, 0.70));
    }
    derive::derive(&conn).expect("joins the pairs at the bar");
    assert_eq!(
        listed(&conn, Listing::Open).len(),
        open.len(),
        "the fixture"
    );

    [&open[..1], &open[..]].map(|rows| readings(&conn, rows))
}

/// What the marks of `rows` take to read, counted as [`cost_of_marks`] says.
fn readings(conn: &Connection, rows: &[i64]) -> [usize; 3] {
    let counts = [
        &derive::HELD_WORK_CALLS,
        &derive::copy_sets::PICKS_ACCEPTING,
        &derive::joins::ASKED_READS,
    ];
    for count in counts {
        count.set(0);
    }
    derive::refused_if_accepted(conn, rows)
        .expect("reads what derive would refuse")
        .expect("no file waits to be hashed");
    counts.map(std::thread::LocalKey::get)
}

/// Two rows of one volume look it up once, so a third between volumes the
/// others name adds nothing.
#[test]
fn rows_that_share_volumes_look_each_up_once() {
    let shelf = Shelf::new("suggestions-marks-shared");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (volumes, raw) = english_and_originals(&shelf, &conn, 2);
    let [en, ja] = [(&volumes, "Oshi"), (&raw, "Oshinoko")]
        .map(|(root, series)| [1, 2].map(|n| digest(&conn, root, &volume(series, n))));
    let rows = [
        pair(&conn, &en[0], &ja[0], 0.70),
        pair(&conn, &en[1], &ja[1], 0.70),
        pair(&conn, &en[0], &ja[1], 0.70),
    ];

    let two = readings(&conn, &rows[..2]);
    assert!(two[0] > 0, "the fixture: a row looks its volumes up");
    assert_eq!(readings(&conn, &rows), two);
}

/// A list of N rows is not N readings of the library: the volumes joined
/// already add nothing to a row, and the copies are picked, and the joins'
/// part read, once for all of them. Only a pair that links two copies under
/// one key has the copies picked again.
#[test]
fn the_marks_of_a_list_read_the_library_once() {
    let [one, three] = cost_of_marks(2, false);
    assert_eq!(
        [one, three],
        cost_of_marks(8, false),
        "2 or 8 joined volumes"
    );
    assert!(one[0] > 0, "the fixture: a row looks its volumes up");
    assert_eq!(three[0], 3 * one[0], "each row its own volumes");
    assert_eq!([&one[1..], &three[1..]], [[1, 1], [1, 1]], "read once");

    let [_, with_one_key] = cost_of_marks(2, true);
    assert_eq!(with_one_key[1], 2, "a pick of its own for the linking pair");
}

/// English volume 1 and its raw, open at 0.70, the raw's work held in its
/// series by an admin's hand.
fn a_raw_held_by_hand(shelf: &Shelf, conn: &Connection) {
    let (_, ja, _) = undecided(shelf, conn, 1).remove(0);
    held_by_hand(conn, holder(conn, &ja));
}

/// A store built for a test, whatever the builder answers.
type Store = Box<dyn Fn(&Shelf, &Connection)>;

/// The list marks each Open pair with the refusal its preview gives, pair for
/// pair, over stores that between them hold every refusal a preview can give
/// and pairs that apply. The two stores where something waits for a derive
/// are left out here and pinned by the two tests after this one.
#[test]
fn the_mark_is_the_refusal_the_preview_gives() {
    let waiting = ["two-spellings-to-hash", "settled-by-an-accept-not-derived"];
    let mut stores: Vec<(&str, Store)> = OPEN_FIXTURES
        .into_iter()
        .map(|(name, build)| (name, Box::new(build) as Store))
        .collect();
    for (name, build, _) in REFUSED {
        stores.push((
            name,
            Box::new(move |shelf: &Shelf, conn: &Connection| {
                build(shelf, conn);
            }),
        ));
    }
    stores.push(("a-raw-held-by-hand", Box::new(a_raw_held_by_hand)));
    let mut disagree = Vec::new();
    let mut given = BTreeSet::new();
    for (name, build) in &stores {
        if waiting.contains(name) {
            continue;
        }
        let shelf = Shelf::new(&format!("suggestions-mark-{name}"));
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        build(&shelf, &conn);
        for (id, mark) in marked(&conn) {
            let reason = previewed(&conn, id).reason;
            if mark != reason {
                disagree.push((*name, id, mark.clone(), reason));
            }
            given.insert(mark);
        }
    }

    assert_eq!(disagree, [], "marked as previewed");
    assert_eq!(
        given,
        [
            None,
            Some(HAND),
            Some(KEY),
            Some(PIECE),
            Some(RULE),
            Some(SPLIT)
        ]
        .into_iter()
        .map(|why| why.map(str::to_owned))
        .collect::<BTreeSet<_>>(),
        "every refusal a preview gives, and pairs that apply"
    );
}

/// The key an accept would meet can be several joins away from the pair's
/// volumes: three volumes joined in a line by better pairs accepted before,
/// and an open pair between the last and a second English one. The first join
/// stored is the furthest of the two.
#[test]
fn a_key_taken_two_joins_away_marks_the_row() {
    let shelf = Shelf::new("suggestions-mark-two-joins");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let names = ["Oshi", "Oshinoko", "Star", "Idol"].map(|series| volume(series, 1));
    let labels = [VOLUMES, RAW, ("fan", "fan", "en"), VOLUMES];
    let directories = ["First", "Second", "Third", "Fourth"];
    let dirs: Vec<(&str, &str, Label, &[String])> = (0..4)
        .map(|at| {
            let files = std::slice::from_ref(&names[at]);
            (directories[at], "Manga", labels[at], files)
        })
        .collect();
    let roots = shelved(&shelf, &conn, &dirs);
    let [first, second, third, other] =
        [0, 1, 2, 3].map(|at| digest(&conn, &roots[at], &names[at]));
    for (one, two) in [(&first, &second), (&second, &third)] {
        let accepted = pair(&conn, one, two, 0.80);
        let at = "2026-12-20 09:00:00";
        decided(&conn, accepted, Some(Decision::Accepted), at);
    }
    let id = pair(&conn, &third, &other, 0.70);
    derive::derive(&conn).expect("joins the three");

    assert_eq!(marked(&conn), [(id, Some(KEY.to_owned()))]);
    assert_eq!(previewed(&conn, id), stays(KEY));
}

/// An accept waiting for a derive will put the raw on the work holding both
/// English volumes, which settles its pair with the alt translation. The join
/// step finds nothing to refuse there, so the list leaves the pair unmarked;
/// its preview says the waiting change decides it.
#[test]
fn a_pair_a_waiting_change_settles_is_left_unmarked() {
    let shelf = Shelf::new("suggestions-mark-settled");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = settled_by_an_accept_not_derived(&shelf, &conn);

    assert_eq!(marked(&conn), [(id, None)]);
    assert_eq!(previewed(&conn, id), stays(PENDING));
}

/// A file scanned since the last derive waits to be hashed, and the early
/// grouping the list reads holds back what it would join, so the list marks
/// nothing until a derive has hashed it.
#[test]
fn the_list_marks_nothing_while_a_file_waits_to_be_hashed() {
    let shelf = Shelf::new("suggestions-mark-to-hash");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = a_raw_joined_elsewhere(&shelf, &conn, "Oshi", "Oshi Colour");
    let key = Some(KEY.to_owned());
    assert_eq!(marked(&conn), [(id, key.clone())], "the fixture: marked");
    let raw = scan::roots(&conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with("Raw"))
        .expect("the originals' directory");
    write_archive(&shelf.path("Raw", &volume("Oshinoko", 2)), 3);
    scan::scan_root(&conn, &raw).expect("scans volume 2");

    assert_eq!(marked(&conn), [(id, None)], "a file waits");
    derive::derive(&conn).expect("derives");
    assert_eq!(marked(&conn), [(id, key)], "hashed, and marked again");
}

/// What an accept of pair `id` finds in its way, beside its preview's reason,
/// which the blocker's kind must word.
#[track_caller]
fn blocked(conn: &Connection, id: i64) -> Blocked {
    let explained = suggestions::explain(conn, id).expect("explains the preview");
    let Some(blocked) = explained.blocked else {
        panic!("nothing blocks it: {:?}", explained.preview);
    };
    let why = match &blocked {
        Blocked::KeyTaken { .. } => derive::Refusal::KeyTaken,
        Blocked::HeldByRule { .. } => derive::Refusal::HeldByRule,
        Blocked::HeldByHand { .. } => derive::Refusal::HeldByHand,
        Blocked::Split { .. } => derive::Refusal::Split,
        Blocked::PartOfACopy { .. } => derive::Refusal::PartOfACopy,
    };
    assert_eq!(
        explained.preview.reason.as_deref(),
        Some(suggestions::refused_because(why)),
        "pair {id}: the blocker is the refusal the sentence words"
    );
    blocked
}

/// The two files of stored pair `id`.
fn files_of(conn: &Connection, id: i64) -> BTreeSet<String> {
    conn.query_row(
        "SELECT sha_a, sha_b FROM content_match WHERE id = ?1",
        [id],
        |r| Ok(BTreeSet::from([r.get(0)?, r.get(1)?])),
    )
    .unwrap_or_else(|e| panic!("pair {id}'s files: {e}"))
}

/// A taken key names the file showing it and the one that would bring it,
/// both under the key, in the two works the join would make one: here the
/// two English volumes, not the raw the accept joined first.
#[test]
fn a_taken_key_names_its_holder_and_the_file_it_would_meet() {
    for (joined, other) in [("Oshi", "Oshi Colour"), ("Oshi Colour", "Oshi")] {
        let shelf = Shelf::new("suggestions-blocked-key");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let id = a_raw_joined_elsewhere(&shelf, &conn, joined, other);
        let english = |dir: &str, series: &str| {
            let root = scan::roots(&conn)
                .expect("reads the directories")
                .into_iter()
                .find(|root| root.path.ends_with(dir))
                .expect("the directory");
            digest(&conn, &root, &volume(series, 1))
        };
        let both = BTreeSet::from([english("Joined", joined), english("Other", other)]);

        let Blocked::KeyTaken {
            key,
            holder,
            moving,
            ways,
        } = blocked(&conn, id)
        else {
            panic!("{joined}: a key taken");
        };
        assert_eq!(key, "en", "{joined}");
        assert_eq!(
            BTreeSet::from([holder.sha256.clone(), moving.sha256.clone()]),
            both,
            "{joined}: the two English volumes, one holding the key"
        );
        assert_eq!((holder.key.as_str(), moving.key.as_str()), ("en", "en"));
        assert_ne!(holder.work_id, moving.work_id, "{joined}: two works");
        assert!(
            moving
                .dir
                .as_deref()
                .is_some_and(|dir| dir.ends_with("/v01/")),
            "{joined}: {:?} is its directory within its own",
            moving.dir
        );
        assert_eq!(ways.suggested_key, "en-v01", "{joined}: free in both works");
    }
}

/// A copy left behind for its key is the one that would be a second, and the
/// file named as holding the key is the one that shows it, whichever of the
/// two copies has the smaller digest: a pair names its files in that order,
/// which says nothing of which one was left.
#[test]
fn a_copy_left_behind_names_what_holds_its_key_in_either_order() {
    let mut orders = BTreeSet::new();
    // A digest follows the scratch path, so volumes are built until both
    // orders have come up.
    for n in 1..=64 {
        let shelf = Shelf::new("suggestions-blocked-left");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let LeftBehind {
            holds,
            joined,
            left,
            id,
        } = left_behind(&shelf, &conn, n);
        let Blocked::KeyTaken {
            key,
            holder,
            moving,
            ways,
        } = blocked(&conn, id)
        else {
            panic!("volume {n}: a key taken");
        };
        let order = joined < left;
        assert_eq!(
            (key.as_str(), &holder.sha256, &moving.sha256),
            ("ja-2", &holds, &left),
            "volume {n}, the joined copy first: {order}"
        );
        assert_eq!(holder.key, "ja-2", "volume {n}: it shows the key");
        assert_eq!(ways.suggested_key, format!("ja-2-v{n:02}"));
        orders.insert(order);
        if orders.len() == 2 {
            return;
        }
    }
    panic!("64 volumes gave one order of digests alone: {orders:?}");
}

/// English Monster volumes 1 and 2 and the raw ones, which their names put on
/// two works, and the raw kanzenban volumes in a directory of their own beside
/// the raw ones. Each kanzenban volume is paired with its English one at 0.70,
/// and an accept is refused for the `ja` key the raw volume shows there.
struct Kanzenban {
    /// Volumes 1 and 2, each its English digest, its kanzenban's and the pair.
    volumes: [(String, String, i64); 2],
}

impl Kanzenban {
    fn new(shelf: &Shelf, conn: &Connection) -> Self {
        let file = |series: &str, n: u32| format!("{series}/{series} v{n:02}.cbz");
        let named = |series: &str| [1, 2].map(|n| file(series, n));
        let [english, raw]: [Root; 2] = shelved(
            shelf,
            conn,
            &[
                ("Volumes", "Manga", VOLUMES, &named("Monster")),
                (
                    "Raw",
                    "Manga",
                    RAW,
                    &[named("Monster"), named("Monster - Kanzenban")].concat(),
                ),
            ],
        )
        .try_into()
        .expect("two directories");
        let volumes = [1, 2].map(|n| {
            let en = digest(conn, &english, &file("Monster", n));
            let own = digest(conn, &raw, &file("Monster - Kanzenban", n));
            let id = pair(conn, &en, &own, 0.70);
            (en, own, id)
        });
        let taken = Some(suggestions::refused_because(derive::Refusal::KeyTaken).to_owned());
        let mut marks = marked(conn);
        marks.sort_unstable();
        assert_eq!(
            marks,
            volumes.each_ref().map(|&(.., id)| (id, taken.clone())),
            "the fixture: both open, both refused for the key"
        );
        Self { volumes }
    }
}

/// Which rule of a taken key a test saves.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Way {
    OwnKey,
    SameEdition,
}

/// Save the rule `way` fills in for `blocked`, as the rule editor does, and
/// derive it. Answers the pattern it matches.
fn save_way(conn: &Connection, blocked: &Blocked, way: Way) -> String {
    let Blocked::KeyTaken { moving, ways, .. } = blocked else {
        panic!("a key taken, not {blocked:?}");
    };
    let pattern = ways.pattern.clone().expect("a rule is offered");
    let series = || ways.set_series.clone().expect("a series is offered");
    rules::create(
        conn,
        &rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: moving.root_id,
            kind: rules::RuleKind::Prefix,
            pattern: pattern.clone(),
            match_on: rules::MatchOn::Path,
            set_edition_key: (way == Way::OwnKey).then(|| ways.suggested_key.clone()),
            set_kind: None,
            set_language: None,
            set_series: (way == Way::SameEdition).then(series),
            note: None,
        },
    )
    .expect("saves the rule");
    derive::derive(conn).expect("derives the rule");
    pattern
}

/// Each edition key of work `work_id`, with how many files it shows and how
/// many it keeps as spares.
fn shown_and_spare(conn: &Connection, work_id: i64) -> Vec<(String, i64, i64)> {
    conn.prepare(
        "SELECT key, (SELECT count(*) FROM member m WHERE m.edition_id = e.id),
                (SELECT count(*) FROM spare s WHERE s.edition_id = e.id)
           FROM edition e WHERE work_id = ?1 ORDER BY key",
    )
    .and_then(|mut stmt| {
        stmt.query_map([work_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect()
    })
    .unwrap_or_else(|e| panic!("the editions of work {work_id}: {e}"))
}

/// The first way out of a taken key: a rule giving the moving file's directory
/// the suggested key clears the refusal of every row in that directory. Each
/// stays open with an accept that applies, and an accept then makes the file an
/// edition of its own beside the one that held the key. A derive that kept the
/// old edition beside the new one would show each file twice, and a file in two
/// editions is on no list.
#[test]
fn an_edition_key_of_its_own_clears_a_taken_key() {
    let shelf = Shelf::new("suggestions-way-own-key");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = Kanzenban::new(&shelf, &conn);
    let [(en, own, id), (.., other)] = &shelved.volumes;
    let pattern = save_way(&conn, &blocked(&conn, *id), Way::OwnKey);
    assert_eq!(pattern, "Monster - Kanzenban/", "the whole directory");

    let mut marks = marked(&conn);
    marks.sort_unstable();
    assert_eq!(
        marks,
        [(*id, None), (*other, None)],
        "both open and unmarked"
    );
    assert_eq!(
        shown_and_spare(&conn, holder(&conn, own)),
        [("ja-kanzenban".to_owned(), 1, 0)],
        "the old edition went with its key"
    );
    let preview = previewed(&conn, *id);
    assert_eq!((preview.moves.len(), preview.reason), (1, None));

    assert_eq!(
        suggestions::accept(&conn, *id, None),
        Ok(Offer::Made(())),
        "the accept is taken"
    );
    derive::derive(&conn).expect("derives the accept");

    assert_eq!(holder(&conn, own), holder(&conn, en), "one volume");
    assert_eq!(
        shown_and_spare(&conn, holder(&conn, en)),
        [("en", 1, 0), ("ja", 1, 0), ("ja-kanzenban", 1, 0)].map(|(key, shown, spare)| (
            key.to_owned(),
            shown,
            spare
        )),
        "beside the edition that held the key"
    );
}

/// The first way out where the old edition stays, as it does while something is
/// set by hand on it: its file is in two editions, so its row is on no list
/// until the hand value goes. The row beside it is cleared all the same.
#[test]
fn an_old_edition_that_stays_takes_its_row_off_the_list() {
    let shelf = Shelf::new("suggestions-way-own-key-kept");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = Kanzenban::new(&shelf, &conn);
    let [(_, own, id), (.., other)] = &shelved.volumes;
    let labelled = |label: Option<&str>| {
        assert_eq!(
            conn.execute(
                "UPDATE edition SET label_hand = ?1 WHERE work_id = ?2 AND key = 'ja'",
                rusqlite::params![label, holder(&conn, own)],
            ),
            Ok(1),
            "an admin sets the old edition's label"
        );
    };
    labelled(Some("Kanzenban"));

    save_way(&conn, &blocked(&conn, *id), Way::OwnKey);
    assert_eq!(everywhere(&conn), [vec![*other], vec![], vec![]]);

    labelled(None);
    derive::derive(&conn).expect("derives with the label cleared");
    assert_eq!(listed(&conn, Listing::Open), [*id, *other]);
}

/// The second way out: a rule giving the directory the holder's series files
/// both volumes as copies of the holder's edition, so neither row is left.
#[test]
fn the_holders_series_makes_the_files_copies_of_its_edition() {
    let shelf = Shelf::new("suggestions-way-same-edition");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = Kanzenban::new(&shelf, &conn);

    save_way(
        &conn,
        &blocked(&conn, shelved.volumes[0].2),
        Way::SameEdition,
    );

    assert_copies(&conn, &shelved);
}

/// Every kanzenban volume is a spare of the raw edition beside its English
/// one, and no pair is on any list.
fn assert_copies(conn: &Connection, shelved: &Kanzenban) {
    assert_eq!(everywhere(conn), NOWHERE);
    for (en, ..) in &shelved.volumes {
        assert_eq!(
            shown_and_spare(conn, holder(conn, en)),
            [("en".to_owned(), 1, 0), ("ja".to_owned(), 1, 1)]
        );
    }
}

/// Series `id` shown as `title`, as an admin's correction leaves it.
fn retitled(conn: &Connection, id: i64, title: &str) {
    librarydoc::set_series_titles(
        conn,
        id,
        &[librarydoc::SeriesTitle {
            title: title.to_owned(),
            kind: librarydoc::TitleKind::Native,
            primary: true,
        }],
    )
    .expect("corrects the title");
}

/// The series of work `work_id`.
fn series_of(conn: &Connection, work_id: i64) -> i64 {
    conn.query_row("SELECT series_id FROM work WHERE id = ?1", [work_id], |r| {
        r.get(0)
    })
    .expect("the work's series")
}

/// A series whose title an admin corrected is shown by that title and found
/// by the name its files give it, so the rule sets the name: setting the title
/// would file the volumes in a second series called that.
#[test]
fn a_corrected_title_is_not_the_series_a_rule_sets() {
    let shelf = Shelf::new("suggestions-way-corrected-title");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = Kanzenban::new(&shelf, &conn);
    let (en, _, id) = &shelved.volumes[0];
    let monster = series_of(&conn, holder(&conn, en));
    retitled(&conn, monster, "Naoki Monster");
    let found = blocked(&conn, *id);
    let Blocked::KeyTaken {
        holder: held, ways, ..
    } = &found
    else {
        panic!("a key taken");
    };
    assert_eq!(held.series, "Naoki Monster", "the row shows the title");
    assert_eq!(ways.set_series.as_deref(), Ok("Monster"));
    assert_eq!(
        ways.suggested_key, "ja-kanzenban",
        "the words after its name"
    );

    save_way(&conn, &found, Way::SameEdition);

    assert_copies(&conn, &shelved);
    assert_eq!(series_of(&conn, holder(&conn, en)), monster);
}

/// English Monster volume 1 under Volumes, and `originals` under Raw, all read.
/// Answers the two directories and the pair, at 0.70, of the English volume
/// with raw `moving`.
fn with_originals(
    shelf: &Shelf,
    conn: &Connection,
    originals: &[&str],
    moving: &str,
) -> (Root, Root, i64) {
    let originals: Vec<String> = originals.iter().map(|&file| file.to_owned()).collect();
    let [volumes, raw]: [Root; 2] = shelved(
        shelf,
        conn,
        &[
            ("Volumes", "Manga", VOLUMES, &[volume("Monster", 1)]),
            ("Raw", "Manga", RAW, &originals),
        ],
    )
    .try_into()
    .expect("two directories");
    let en = digest(conn, &volumes, &volume("Monster", 1));
    let id = pair(conn, &en, &digest(conn, &raw, moving), 0.70);
    (volumes, raw, id)
}

/// Where the moving file's directory holds the holder too, or another series,
/// a rule on it would reach them, so both ways match the file by its own path.
/// Each does what its row says, and still does once the directory has been
/// scanned again.
#[test]
fn a_shared_directory_is_matched_by_the_files_own_path() {
    let one = ["Shelf/Monster v01.cbz", "Shelf/Kanzenban v01.cbz"];
    let below = ["Shelf/Monster/Monster v01.cbz", "Shelf/Kanzenban v01.cbz"];
    let nested = [
        "Kanzenban/Monster/Monster v01.cbz",
        "Kanzenban/Kanzenban v01.cbz",
    ];
    let top = ["Monster v01.cbz", "Kanzenban v01.cbz"];
    let others = ["Originals/Monster v01.cbz", "Shelf/Kanzenban v01.cbz"];
    for [held, file] in [one, below, nested, top, others] {
        for way in [Way::OwnKey, Way::SameEdition] {
            let at = format!("{file} beside {held}, {way:?}");
            let shelf = Shelf::new("suggestions-way-shared");
            let library = Library::open_in_memory().expect("open");
            let conn = library.conn();
            let berserk = file.replace("Kanzenban v01", "Berserk v01");
            let (volumes, raw, id) = with_originals(&shelf, &conn, &[held, file, &berserk], file);
            let work_of = |root: &Root, file: &str| holder(&conn, &digest(&conn, root, file));
            let en = || work_of(&volumes, &volume("Monster", 1));
            assert_eq!(en(), work_of(&raw, held), "{at}: the fixture, by name");
            let other = work_of(&raw, &berserk);

            let pattern = save_way(&conn, &blocked(&conn, id), way);
            assert_eq!(pattern, file, "{at}");

            for scanned in [false, true] {
                let at = format!("{at}, scanned again: {scanned}");
                if scanned {
                    scan::scan_root(&conn, &raw).expect("scans again");
                    derive::derive(&conn).expect("derives");
                }
                let key = |key: &str, spares| (key.to_owned(), 1, spares);
                match way {
                    Way::OwnKey => {
                        assert_eq!(marked(&conn), [(id, None)], "{at}: an accept applies");
                        assert_eq!(
                            shown_and_spare(&conn, work_of(&raw, file)),
                            [key("ja-kanzenban", 0)],
                            "{at}"
                        );
                        assert_eq!(
                            shown_and_spare(&conn, en()),
                            [key("en", 0), key("ja", 0)],
                            "{at}"
                        );
                    }
                    Way::SameEdition => {
                        assert_eq!(everywhere(&conn), NOWHERE, "{at}");
                        assert_eq!(
                            shown_and_spare(&conn, en()),
                            [key("en", 0), key("ja", 1)],
                            "{at}"
                        );
                    }
                }
                assert_eq!(work_of(&raw, &berserk), other, "{at}: the other series");
                assert_eq!(shown_and_spare(&conn, other), [key("ja", 0)], "{at}");
            }
        }
    }
}

/// A directory below the moving file's whose files another rule keys apart is
/// an edition of its own, which a rule on the whole directory would fold in.
#[test]
fn a_directory_holding_another_key_is_matched_by_the_files_own_path() {
    let shelf = Shelf::new("suggestions-way-other-key");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [held, file, colour] = [
        "Monster/Monster v01.cbz",
        "Kanzenban/Kanzenban v01.cbz",
        "Kanzenban/Colour/Kanzenban v01.cbz",
    ];
    let (_, _, id) = with_originals(&shelf, &conn, &[held, file, colour], file);
    rules::create(
        &conn,
        &rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: rules::RuleKind::Prefix,
            pattern: "Kanzenban/Colour/".to_owned(),
            match_on: rules::MatchOn::Path,
            set_edition_key: Some("ja-colour".to_owned()),
            set_kind: None,
            set_language: None,
            set_series: None,
            note: None,
        },
    )
    .expect("keys the colour edition");
    derive::derive(&conn).expect("derives");

    assert_eq!(save_way(&conn, &blocked(&conn, id), Way::OwnKey), file);
}

/// A misnumbered file sits beside the holder in the holder's own series, so
/// neither the series nor the key of that directory's files tells the two
/// apart: a rule on it would give both one key again.
#[test]
fn a_directory_holding_the_holder_in_one_series_is_not_matched() {
    let shelf = Shelf::new("suggestions-way-one-series");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [held, file] = ["Monster/Monster v01.cbz", "Monster/Monster v02.cbz"];
    let (_, _, id) = with_originals(&shelf, &conn, &[held, file], file);
    assert_eq!(save_way(&conn, &blocked(&conn, id), Way::OwnKey), file);
    let after = suggestions::explain(&conn, id).expect("explains the preview");
    assert_eq!(after.preview.reason, None, "an accept applies now");
}

/// Where the moving edition holds a copy in another directory, no one rule
/// matches its files: the copy would keep the key, and the accept be refused
/// as before. So neither rule is offered.
#[test]
fn an_edition_in_two_places_is_offered_no_rule() {
    let shelf = Shelf::new("suggestions-way-two-places");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let file = "Kanzenban/Kanzenban v01.cbz";
    let copy = "Copies/Kanzenban v01.cbz";
    let (_, _, id) = with_originals(
        &shelf,
        &conn,
        &["Monster/Monster v01.cbz", file, copy],
        file,
    );
    let Blocked::KeyTaken { moving, ways, .. } = blocked(&conn, id) else {
        panic!("a key taken");
    };
    assert_eq!(
        shown_and_spare(&conn, moving.work_id),
        [("ja".to_owned(), 1, 1)],
        "the fixture: one edition, its copy elsewhere"
    );
    assert_eq!(ways.pattern, None);
}

/// The suggested key is free on every work the rule touches: the holder's,
/// which the file would join, the moving file's own, and volume 2's, whose file
/// is in the same directory.
#[test]
fn the_suggested_key_is_free_on_every_work_the_rule_touches() {
    let [held, moving, second] = [
        "Monster/Monster v01.cbz",
        "Kanzenban/Kanzenban v01.cbz",
        "Kanzenban/Kanzenban v02.cbz",
    ];
    for taken in [None, Some(held), Some(moving), Some(second)] {
        let shelf = Shelf::new("suggestions-way-free-key");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let (_, _, id) = with_originals(&shelf, &conn, &[held, moving, second], moving);
        if let Some(file) = taken {
            let label = ("ja-kanzenban", "raw", "ja");
            shelf.directory(&conn, "Digital", "Manga", label, &[file]);
            derive::derive(&conn).expect("derives");
        }
        let Blocked::KeyTaken { ways, .. } = blocked(&conn, id) else {
            panic!("a key taken");
        };
        assert_eq!(ways.pattern.as_deref(), Some("Kanzenban/"));
        let free = if taken.is_some() {
            "ja-kanzenban-2"
        } else {
            "ja-kanzenban"
        };
        assert_eq!(ways.suggested_key, free, "taken beside {taken:?}");
    }
}

/// No series files the moving file beside a holder that a join brought: the
/// holder's own name is another series', and the volume's own series would
/// give the key to the moving file and put the holder out. Nor does one where
/// the names give two volumes, as a rule sets no volume.
#[test]
fn no_series_is_offered_where_it_would_not_make_a_copy() {
    let shelf = Shelf::new("suggestions-way-joined-holder");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [joined, file] = ["Monsutaa/Monsutaa v01.cbz", "Kanzenban/Kanzenban v01.cbz"];
    let (volumes, raw, id) = with_originals(&shelf, &conn, &[joined, file], file);
    let en = digest(&conn, &volumes, &volume("Monster", 1));
    // A decision like the one asked of `id`, so the closer pair stands.
    let first = pair(&conn, &en, &digest(&conn, &raw, joined), 0.80);
    let accepted = suggestions::accept(&conn, first, None).expect("accepts the first");
    assert!(matches!(accepted, Offer::Made(_)), "{accepted:?}");
    derive::derive(&conn).expect("derives the join");
    let Blocked::KeyTaken {
        holder: held, ways, ..
    } = blocked(&conn, id)
    else {
        panic!("a key taken");
    };
    assert_eq!(held.work_id, holder(&conn, &en), "the fixture: joined");
    assert_eq!(ways.set_series, Err(NoSeries::Holder));
    assert!(ways.pattern.is_some(), "a key of its own is still offered");

    let shelf = Shelf::new("suggestions-way-two-volumes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [held, file] = ["Monster/Monster v01.cbz", "Kanzenban/Kanzenban v02.cbz"];
    let (_, _, id) = with_originals(&shelf, &conn, &[held, file], file);
    let Blocked::KeyTaken { ways, .. } = blocked(&conn, id) else {
        panic!("a key taken");
    };
    assert_eq!(ways.set_series, Err(NoSeries::Volume));
    assert!(ways.pattern.is_some(), "a key of its own is still offered");
}

/// The work holding `sha256`, shown or a spare.
fn kept_on(conn: &Connection, sha256: &str) -> i64 {
    conn.query_row(
        "SELECT e.work_id FROM edition e
          WHERE e.id IN (SELECT edition_id FROM member WHERE sha256 = ?1
                         UNION SELECT edition_id FROM spare WHERE sha256 = ?1)",
        [sha256],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("the work holding {sha256}: {e}"))
}

/// The stored pairs that hold two files together now: at the bar or accepted,
/// and both files on one work.
fn joins(conn: &Connection) -> BTreeSet<i64> {
    let pairs: Vec<(i64, String, String)> = conn
        .prepare(
            "SELECT id, sha_a, sha_b FROM content_match
              WHERE state <> 'split' AND (v >= ?1 OR decision = 'accepted')",
        )
        .and_then(|mut stmt| {
            stmt.query_map([matches::BAR], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the pairs");
    pairs
        .into_iter()
        .filter(|(_, a, b)| kept_on(conn, a) == kept_on(conn, b))
        .map(|(id, ..)| id)
        .collect()
}

/// Each file a directory holds, by path, with the works holding it.
fn works_by_path(conn: &Connection) -> BTreeMap<String, BTreeSet<i64>> {
    let mut works: BTreeMap<String, BTreeSet<i64>> = BTreeMap::new();
    conn.prepare(
        "SELECT f.path, e.work_id
           FROM (SELECT path, edition_id FROM member
                 UNION SELECT path, edition_id FROM spare) f
           JOIN edition e ON e.id = f.edition_id",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Result<Vec<(String, i64)>, _>>()
    })
    .expect("reads the works")
    .into_iter()
    .for_each(|(path, work)| {
        works.entry(path).or_default().insert(work);
    });
    works
}

/// Files under the directories `Volumes`, `Raw`, `French` and `Fan`, each named
/// with its directory first, as [`shelved`] builds them. Answers how to read a
/// file's digest by that name.
fn shelved_by_label(
    shelf: &Shelf,
    conn: &Connection,
    files: &[&str],
) -> impl Fn(&str) -> String + use<> {
    let labels: [(&str, Label); 4] = [
        ("Volumes", VOLUMES),
        ("Raw", RAW),
        ("French", ("fr", "official", "fr")),
        ("Fan", ("fan", "fan", "en")),
    ];
    let held = labels.map(|(name, _)| {
        files
            .iter()
            .filter_map(|file| file.strip_prefix(name)?.strip_prefix('/'))
            .map(str::to_owned)
            .collect::<Vec<String>>()
    });
    let dirs: Vec<(&str, &str, Label, &[String])> = labels
        .iter()
        .zip(&held)
        .map(|(&(name, label), files)| (name, "Manga", label, files.as_slice()))
        .collect();
    let digests: HashMap<String, String> = shelved(shelf, conn, &dirs)
        .iter()
        .zip(&dirs)
        .flat_map(|(root, (name, _, _, files))| {
            files
                .iter()
                .map(move |file| (format!("{name}/{file}"), digest(conn, root, file)))
        })
        .collect();
    move |file| {
        digests
            .get(file)
            .unwrap_or_else(|| panic!("{file} is on the shelf"))
            .clone()
    }
}

/// The two files whose pair each case of [`no_way_out_takes_a_join_apart`]
/// opens, and the raw file that holds their key.
const ENGLISH: &str = "Volumes/Monster/v01/Monster v01.cbz";
const MOVING: &str = "Raw/Kanzenban/Kanzenban v01.cbz";
const HOLDING: &str = "Raw/Monster/Monster v01.cbz";

/// A rule is offered only where it takes no join apart, an accepted one or a
/// measured one, and moves no file it does not match: not the moving file's
/// join, not that of another file in its directory, not one that took a file
/// out of a volume the rule fills, and not a file that followed its directory
/// there. Every rule that is offered leaves every join, and every file it does
/// not match, where it was. A library whose names put every edition where it
/// belongs is offered both.
#[test]
fn no_way_out_takes_a_join_apart() {
    // What each case adds to the files above and the kanzenban's volume 2, the
    // two files it joins, what each rule would match, and the second's series.
    type Case = (
        &'static str,
        &'static [&'static str],
        Option<(&'static str, &'static str)>,
        (&'static str, Result<&'static str, NoSeries>),
    );
    let whole = "Kanzenban/";
    let english_2 = "Volumes/Monster/v02/Monster v02.cbz";
    let second = "Raw/Kanzenban/Kanzenban v02.cbz";
    let cases: [Case; 15] = [
        ("nothing joined", &[], None, (whole, Ok("Monster"))),
        (
            "every edition of every volume in the volume its name gives",
            &[
                "Volumes/Monster/v02/Monster v02.cbz",
                "Raw/Monster/Monster v02.cbz",
                "French/Monster/Monster v01.cbz",
                "French/Monster/Monster v02.cbz",
                "Fan/Monster/Monster v01.cbz",
                "Fan/Monster/Monster v02.cbz",
            ],
            None,
            (whole, Ok("Monster")),
        ),
        (
            "a volume 3 under the same path in another top directory",
            &["Fan/Kanzenban/Kanzenban v03.cbz"],
            None,
            (whole, Ok("Monster")),
        ),
        (
            "volume 2 on another volume",
            &["Volumes/Monster/v03/Monster v03.cbz"],
            Some((second, "Volumes/Monster/v03/Monster v03.cbz")),
            (whole, Err(NoSeries::Others)),
        ),
        (
            "volume 2 with a book of another series, whose series volume 1 follows",
            &["Fan/Zoku/Zoku v02.cbz"],
            Some((second, "Fan/Zoku/Zoku v02.cbz")),
            (whole, Err(NoSeries::Moving)),
        ),
        (
            "the moving file with a book of another series",
            &["Fan/Zoku/Zoku v01.cbz"],
            Some((MOVING, "Fan/Zoku/Zoku v01.cbz")),
            (whole, Err(NoSeries::Moving)),
        ),
        (
            "an original on the volume that volume 2 would go to",
            &[
                "Volumes/Monster/v02/Monster v02.cbz",
                "Raw/Monsutaa/Monsutaa v02.cbz",
            ],
            Some(("Raw/Monsutaa/Monsutaa v02.cbz", english_2)),
            (whole, Err(NoSeries::Unmatched)),
        ),
        (
            "an original that left the volume that volume 2 would go to",
            &[
                "Raw/Monster/Monster v02.cbz",
                "Volumes/Naoki/v02/Naoki v02.cbz",
            ],
            Some((
                "Raw/Monster/Monster v02.cbz",
                "Volumes/Naoki/v02/Naoki v02.cbz",
            )),
            (whole, Err(NoSeries::Unmatched)),
        ),
        (
            "another language that left the volume the moving file would go to",
            &[
                "French/Monster/Monster v01.cbz",
                "Volumes/Abara/v01/Abara v01.cbz",
                "Raw/Abara/Abara v01.cbz",
            ],
            Some((
                "French/Monster/Monster v01.cbz",
                "Volumes/Abara/v01/Abara v01.cbz",
            )),
            (whole, Err(NoSeries::Unmatched)),
        ),
        (
            "another directory's volume 1, whose volume 2 followed to where volume 2 would go",
            &[
                "Fan/Kaibutsu/Kaibutsu v01.cbz",
                "Fan/Kaibutsu/Kaibutsu v02.cbz",
            ],
            Some(("Fan/Kaibutsu/Kaibutsu v01.cbz", ENGLISH)),
            (whole, Err(NoSeries::Unmatched)),
        ),
        (
            "a copy that another spelling took from where volume 2 would go",
            &["Raw/Monster/Monster v02.cbz", "Raw/MONSTER/MONSTER v02.cbz"],
            Some(("Raw/Monster/Monster v02.cbz", "Raw/MONSTER/MONSTER v02.cbz")),
            (whole, Err(NoSeries::Unmatched)),
        ),
        (
            "a copy of the edition that holds the key",
            &["Raw/monster/monster v01.cbz"],
            Some(("Raw/monster/monster v01.cbz", HOLDING)),
            (whole, Ok("Monster")),
        ),
        (
            "volume 2 with a copy elsewhere",
            &["Raw/kanzenban/kanzenban v02.cbz"],
            Some((second, "Raw/kanzenban/kanzenban v02.cbz")),
            ("Kanzenban/Kanzenban v01.cbz", Ok("Monster")),
        ),
        (
            "an original on a volume the rule leaves alone",
            &[
                "Volumes/Monster/v03/Monster v03.cbz",
                "Raw/Monsutaa/Monsutaa v03.cbz",
            ],
            Some((
                "Raw/Monsutaa/Monsutaa v03.cbz",
                "Volumes/Monster/v03/Monster v03.cbz",
            )),
            (whole, Ok("Monster")),
        ),
        (
            "the volume that holds the key with another book",
            &["Fan/Zoku/Zoku v01.cbz"],
            Some((ENGLISH, "Fan/Zoku/Zoku v01.cbz")),
            (whole, Ok("Monster")),
        ),
    ];
    let mut wrong = Vec::new();
    for (named, beside, joined, (pattern, series)) in cases {
        for (accepted, v) in [(true, 0.80), (false, 0.95)] {
            for way in [Way::OwnKey, Way::SameEdition] {
                let at = format!("{named}, accepted {accepted}, {way:?}");
                let shelf = Shelf::new("suggestions-way-joins");
                let library = Library::open_in_memory().expect("open");
                let conn = library.conn();
                let files = [&[ENGLISH, HOLDING, MOVING, second], beside].concat();
                let sha = shelved_by_label(&shelf, &conn, &files);
                if let Some((one, two)) = joined {
                    let id = pair(&conn, &sha(one), &sha(two), v);
                    if accepted {
                        decided(&conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
                    }
                    derive::derive(&conn).expect("derives the join");
                    assert_eq!(joins(&conn), BTreeSet::from([id]), "{at}: the fixture");
                }
                let id = pair(&conn, &sha(ENGLISH), &sha(MOVING), 0.70);
                let found = blocked(&conn, id);
                let Blocked::KeyTaken {
                    holder,
                    moving,
                    ways,
                    ..
                } = &found
                else {
                    panic!("{at}: a key taken, not {found:?}");
                };
                assert_eq!(moving.sha256, sha(MOVING), "{at}: the fixture");
                // Of two copies the pick may show the one another spelling
                // brought, and then it is the holder and its name gives
                // another series.
                let brought = joined.is_some_and(|(one, _)| holder.sha256 == sha(one));
                let series = if brought {
                    Err(NoSeries::Holder)
                } else {
                    series
                };
                assert_eq!(ways.pattern.as_deref(), Some(pattern), "{at}");
                let offered = ways.set_series.as_deref().map_err(|why| *why);
                if offered != series {
                    wrong.push(format!("{at}: offered {offered:?}, not {series:?}"));
                }

                if way == Way::SameEdition && offered.is_err() {
                    continue;
                }
                let (stood, works) = (joins(&conn), works_by_path(&conn));
                save_way(&conn, &found, way);
                if joins(&conn) != stood {
                    wrong.push(format!("{at}: a join came apart"));
                }
                let under = shelf.path("Raw", pattern);
                let under = under.to_str().expect("a path in UTF-8");
                let now = works_by_path(&conn);
                for (path, on) in works.iter().filter(|(path, _)| !path.starts_with(under)) {
                    if now.get(path) != Some(on) {
                        wrong.push(format!("{at}: {path}, which it does not match, moved"));
                    }
                }
                match way {
                    Way::OwnKey => assert_eq!(marked(&conn), [(id, None)], "{at}"),
                    Way::SameEdition => assert_eq!(
                        kept_on(&conn, &sha(MOVING)),
                        kept_on(&conn, &sha(HOLDING)),
                        "{at}: a copy beside the holder"
                    ),
                }
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

/// `chapter` paired by its pages with each of `volumes` at its score, as the
/// match pass stores it, and derived.
fn placed_by_pages(conn: &Connection, chapter: &str, volumes: &[(String, f64)]) {
    paired_by_pages(conn, chapter, volumes, &[]);
    derive::derive(conn).expect("derives the placement");
}

/// `chapter` paired with each of `volumes` at its score, its pages on each
/// volume's as `runs` say, as the match pass stores it.
fn paired_by_pages(
    conn: &Connection,
    chapter: &str,
    volumes: &[(String, f64)],
    runs: &[(PageRange, PageRange)],
) {
    let pairs: Vec<NewChapterPair> = volumes
        .iter()
        .map(|(volume, c)| NewChapterPair {
            kind: Kind::Volume,
            chapter: chapter.to_owned(),
            other: volume.clone(),
            c: *c,
            // Placement ranks a chapter's pairs by these counts, not by `c`.
            long_paired: 100,
            span: derive::span_at(100, *c),
            chapter_slots: 100,
            other_slots: 300,
            chapter_pages: 3,
            other_pages: 3,
            floor: None,
            runs: runs.to_vec(),
            volume_pages: None,
        })
        .collect();
    let asked: Vec<&str> = volumes.iter().map(|(volume, _)| volume.as_str()).collect();
    let mark = ChapterMark {
        reading: None,
        volumes: "volumes".to_owned(),
        libraries: None,
        fingerprint_version: 3,
        scorer_version: 3,
    };
    chapter_matches::store(conn, chapter, &pairs, &asked, &mark).expect("stores the chapter pairs");
}

/// English volume 1, the raw volume 1 it is paired with and that raw's second
/// copy, as [`extras_on_a_raw`] shelves them.
const OSHI: &str = "Volumes/Oshi/v01/Oshi v01.cbz";
const ORIGINAL: &str = "Raw/Oshinoko/v01/Oshinoko v01.cbz";
const ORIGINAL_AGAIN: &str = "Raw/Oshinoko/v01/Oshinoko v01b.cbz";
/// A raw volume 1 its name puts beside [`OSHI`], under the key the pair's raw
/// would take there.
const IN_THE_WAY: &str = "Raw/Oshi/v01/Oshi v01.cbz";

/// What stops an accept on [`extras_on_a_raw`]'s shelf.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stop {
    Nothing,
    Key,
    Hand,
}

/// One way to build [`extras_on_a_raw`].
#[derive(Debug, Clone, Copy)]
struct Extras {
    /// The library shows each copy as an edition of its own.
    apart: bool,
    /// The raw has a second copy beside it.
    twice: bool,
    /// The directory holding the extras: `Fan`, or `Volumes`, whose key the
    /// English volume has.
    under: &'static str,
    stop: Stop,
}

impl Extras {
    /// Every way there is.
    fn all() -> Vec<Self> {
        let mut ways = Vec::new();
        for apart in [false, true] {
            for twice in [false, true] {
                for under in ["Fan", "Volumes"] {
                    for stop in [Stop::Nothing, Stop::Key, Stop::Hand] {
                        ways.push(Self {
                            apart,
                            twice,
                            under,
                            stop,
                        });
                    }
                }
            }
        }
        ways
    }

    /// The one extra, under two numbers.
    fn chapters(self) -> [String; 2] {
        ["001.4", "001.6"].map(|c| format!("{}/Oshinoko/Oshinoko - c{c}.cbz", self.under))
    }
}

/// English volume 1 and its raw, paired at 0.70, and one extra under two
/// numbers on the same pages of the raw (O768), so copies of each other, as
/// `extras` says, derived until nothing is left to write. Answers the pair.
fn extras_on_a_raw(shelf: &Shelf, conn: &Connection, extras: Extras) -> i64 {
    let chapters = extras.chapters();
    let mut files = vec![OSHI, ORIGINAL];
    files.extend(chapters.iter().map(String::as_str));
    if extras.twice {
        files.push(ORIGINAL_AGAIN);
    }
    if extras.stop == Stop::Key {
        files.push(IN_THE_WAY);
    }
    let sha = shelved_by_label(shelf, conn, &files);
    let manga = libraries::id_of(conn, "Manga")
        .expect("reads the libraries")
        .expect("Manga");
    libraries::set_each_copy_an_edition(conn, manga, extras.apart).expect("sets the switch");
    let all = PageRange::new(0, 2);
    for chapter in &chapters {
        paired_by_pages(conn, &sha(chapter), &[(sha(ORIGINAL), 0.97)], &[(all, all)]);
    }
    if extras.stop == Stop::Hand {
        held_by_hand(conn, holder(conn, &sha(ORIGINAL)));
    }
    let id = pair(conn, &sha(OSHI), &sha(ORIGINAL), 0.70);
    for _ in 0..2 {
        derive::derive(conn).expect("derives");
    }
    assert_eq!(listed(conn, Listing::Open), [id], "{extras:?}: open");
    id
}

/// Where each file on `shelf` sits, shown or a spare, by its path there.
fn filed(shelf: &Shelf, conn: &Connection) -> BTreeMap<String, Placement> {
    grouping_with_spares(conn)
        .expect("reads where each file sits")
        .into_iter()
        .map(|(path, at)| (on_shelf(shelf, &path), at))
        .collect()
}

/// `path` as it is under `shelf`.
fn on_shelf(shelf: &Shelf, path: &str) -> String {
    let shelf = shelf.path("", "");
    std::path::Path::new(path)
        .strip_prefix(&shelf)
        .expect("a file on the shelf")
        .to_string_lossy()
        .into_owned()
}

/// The mark, the preview and the derive after the accept say one thing of a
/// pair whose raw has two extras of two numbers on the same pages, copies of
/// each other (O768), and perhaps a second copy of its own, whether copies are
/// spares or editions: the same refusal, or no refusal and each file where the
/// preview says, with nothing else moved. The switch and the copies only decide
/// the keys.
#[test]
fn an_accept_does_what_its_mark_and_its_preview_say_beside_copies_of_two_numbers() {
    for extras in Extras::all() {
        let shelf = Shelf::new("suggestions-extras-accept");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let id = extras_on_a_raw(&shelf, &conn, extras);
        let [extra, again] = extras.chapters();
        let before = filed(&shelf, &conn);
        assert_eq!(
            before[&extra].edition != before[&again].edition,
            extras.apart,
            "{extras:?}: the fixture: two copies, apart or not"
        );
        let marks = suggestions::cannot_apply(
            &conn,
            &suggestions::volumes(&conn, Listing::Open).expect("lists"),
        )
        .expect("marks the list");
        let mark = marks.get(&id).map(|mark| mark.why);
        let preview = previewed(&conn, id);
        assert_eq!(
            filed(&shelf, &conn),
            before,
            "{extras:?}: neither moves one"
        );

        assert_eq!(suggestions::accept(&conn, id, None), Ok(Offer::Made(())));
        let report = derive::derive(&conn).expect("derives the accept");

        let refused = report
            .refused_joins
            .iter()
            .find(|refused| refused.pair == id)
            .map(|refused| refused.why);
        let expected = match extras.stop {
            Stop::Nothing => None,
            Stop::Key => Some(derive::Refusal::KeyTaken),
            Stop::Hand => Some(derive::Refusal::HeldByHand),
        };
        assert_eq!(
            (refused, mark, preview.reason.as_deref()),
            (
                expected,
                expected,
                expected.map(suggestions::refused_because)
            ),
            "{extras:?}: what the derive, the mark and the preview refuse"
        );
        let mut then = before.clone();
        for moved in &preview.moves {
            let path = on_shelf(&shelf, &moved.path);
            assert_eq!(
                then.insert(path, moved.after.clone()),
                Some(moved.before.clone())
            );
        }
        let now = filed(&shelf, &conn);
        assert_eq!(now, then, "{extras:?}: each file where the preview says");

        if expected.is_some() {
            assert_eq!(now, before, "{extras:?}: refused, so nothing moves");
            continue;
        }
        // Under the English volume's own key the extras are its spares, or
        // editions beside it.
        let own = match (extras.under, extras.apart) {
            ("Fan", _) => ["fan", "fan-2"],
            (_, false) => ["en", "en"],
            // The copy is numbered before the extra gives up the volume's key.
            (_, true) => ["en-3", "en-2"],
        };
        let mut keys = BTreeMap::from([
            (OSHI.to_owned(), "en"),
            (ORIGINAL.to_owned(), "ja"),
            (extra, own[0]),
            (again, own[usize::from(extras.apart)]),
        ]);
        if extras.twice {
            let key = if extras.apart { "ja-2" } else { "ja" };
            keys.insert(ORIGINAL_AGAIN.to_owned(), key);
        }
        for (path, at) in &now {
            assert_eq!(
                at.work, now[OSHI].work,
                "{extras:?}: {path} is with the English"
            );
        }
        assert_eq!(
            now.iter()
                .map(|(path, at)| (path.clone(), at.edition.as_str()))
                .collect::<BTreeMap<_, _>>(),
            keys,
            "{extras:?}: the keys"
        );
    }
}

/// Reader `user`'s one place: the file and the slot it opens. Each edition here
/// is one file. `None` for the file where the place waits under a key no
/// edition of its work has.
fn opened(shelf: &Shelf, conn: &Connection, user: i64) -> (Option<String>, u32) {
    let work: i64 = conn
        .query_row(
            "SELECT work_id FROM progress WHERE user_id = ?1",
            [user],
            |r| r.get(0),
        )
        .expect("the reader's one place");
    let at = crate::state::progress(conn, work, user)
        .expect("reads the place")
        .remove(0);
    let path: Option<String> = conn
        .query_row(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2",
            rusqlite::params![work, at.edition],
            |r| r.get(0),
        )
        .optional()
        .expect("reads the edition's file");
    (path.map(|path| on_shelf(shelf, &path)), at.slot)
}

/// A reader of their own, from 2 on as the store holds user 1 already, with a place
/// on each edition of the raw's work on [`extras_on_a_raw`]'s shelf. Answers them.
fn a_reader_on_each_edition(
    shelf: &Shelf,
    conn: &Connection,
    extras: Extras,
) -> std::ops::Range<i64> {
    let filed = filed(shelf, conn);
    let raw = kept_on(
        conn,
        &conn
            .query_row(
                "SELECT sha256 FROM member WHERE path = ?1",
                [shelf.path("", ORIGINAL).to_string_lossy()],
                |r| r.get::<_, String>(0),
            )
            .expect("the raw is shown"),
    );
    let editions: BTreeSet<&str> = filed
        .iter()
        .filter(|(path, _)| *path != OSHI)
        .map(|(_, at)| at.edition.as_str())
        .collect();
    let count = match (extras.apart, extras.twice) {
        (false, _) => 2,
        (true, false) => 3,
        (true, true) => 4,
    };
    assert_eq!(
        editions.len(),
        count,
        "{extras:?}: the fixture: {editions:?}"
    );
    let users = 2..2 + i64::try_from(count).expect("a few");
    for (user, key) in users.clone().zip(&editions) {
        conn.execute(
            "INSERT INTO user (id, name, password_hash, role)
             VALUES (?1, 'reader ' || ?1, '!', 'user')",
            [user],
        )
        .expect("a reader");
        let place = crate::Progress {
            edition: (*key).to_owned(),
            slot: 1,
        };
        crate::state::put_progress(conn, raw, user, &place).expect("a place");
    }
    users
}

/// A reader's place on each edition of a raw's work follows its file as an
/// accept moves it, and Undo brings it back to the same page: on the raw, on
/// its extras, and on the copies that are editions of their own. Where the
/// extras have the English volume's key and copies are spares, they go behind
/// that volume, and their reader with them.
#[test]
fn a_place_on_each_edition_an_accept_moves_follows_it_and_returns_on_undo() {
    for extras in Extras::all() {
        if extras.stop != Stop::Nothing {
            continue;
        }
        let shelf = Shelf::new("suggestions-extras-readers");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let id = extras_on_a_raw(&shelf, &conn, extras);
        let before = filed(&shelf, &conn);
        let users = a_reader_on_each_edition(&shelf, &conn, extras);
        let places = || -> Vec<(Option<String>, u32)> {
            users
                .clone()
                .map(|user| opened(&shelf, &conn, user))
                .collect()
        };
        let read = places();
        let files: BTreeSet<&String> = read.iter().filter_map(|(path, _)| path.as_ref()).collect();
        assert_eq!(files.len(), read.len(), "{extras:?}: the fixture: {read:?}");

        assert_eq!(suggestions::accept(&conn, id, None), Ok(Offer::Made(())));
        let joined = derive::derive(&conn).expect("derives the accept");

        let with = &filed(&shelf, &conn)[OSHI].work;
        for user in users.clone() {
            let work: i64 = conn
                .query_row(
                    "SELECT work_id FROM progress WHERE user_id = ?1",
                    [user],
                    |r| r.get(0),
                )
                .expect("the reader's one place");
            assert_eq!(
                &slug(&conn, work),
                with,
                "{extras:?}: reader {user} went along"
            );
        }
        let mut then = read.clone();
        if extras.under == "Volumes" && !extras.apart {
            // The extra is a spare of the English volume now, so its reader
            // opens that.
            then[0].0 = Some(OSHI.to_owned());
        }
        assert_eq!(places(), then, "{extras:?}: where the accept leaves each");
        assert_eq!(joined.waiting_rows, 0, "{extras:?}: no place waits");

        assert_eq!(suggestions::unaccept(&conn, id), Ok(Offer::Made(())));
        let undone = derive::derive(&conn).expect("derives the undo");

        assert_eq!(filed(&shelf, &conn), before, "{extras:?}: each file back");
        assert_eq!(places(), read, "{extras:?}: the same page after the undo");
        assert_eq!(undone.waiting_rows, 0, "{extras:?}: no place waits");
    }
}

/// A place on a key no edition has, naming a page of the English volume, changes
/// nothing a preview of the accept says, and the preview moves no row in the
/// library. The derive after the accept puts each file where the preview said and
/// sends the place to the English edition.
#[test]
fn a_stray_changes_nothing_an_accepts_preview_says() {
    for extras in Extras::all() {
        if extras.stop != Stop::Nothing {
            continue;
        }
        let shelf = Shelf::new("suggestions-extras-stray");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let id = extras_on_a_raw(&shelf, &conn, extras);
        a_reader_on_each_edition(&shelf, &conn, extras);
        let before = filed(&shelf, &conn);
        let without = previewed(&conn, id);
        assert!(!without.moves.is_empty(), "{extras:?}: the fixture");
        let (english, key): (i64, String) = conn
            .query_row(
                "SELECT e.work_id, e.key FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.path = ?1",
                [shelf.path("", OSHI).to_string_lossy()],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("the English volume is shown");
        let place = crate::Progress {
            edition: key.clone(),
            slot: 1,
        };
        crate::state::put_progress(&conn, english, 1, &place).expect("a place");
        conn.execute("UPDATE progress SET edition = 'old' WHERE user_id = 1", [])
            .expect("off its key");
        let rows = table(&conn, "progress");

        assert_eq!(previewed(&conn, id), without, "{extras:?}");

        assert_eq!(table(&conn, "progress"), rows, "{extras:?}: no row moves");
        assert_eq!(suggestions::accept(&conn, id, None), Ok(Offer::Made(())));
        derive::derive(&conn).expect("derives the accept");
        let mut then = before;
        for moved in without.moves {
            then.insert(on_shelf(&shelf, &moved.path), moved.after);
        }
        assert_eq!(filed(&shelf, &conn), then, "{extras:?}: where it said");
        assert_eq!(
            opened(&shelf, &conn, 1),
            (Some(OSHI.to_owned()), 1),
            "{extras:?}: the stray"
        );
        let at = &crate::state::progress(&conn, english, 1).expect("reads the place")[0];
        assert_eq!(at.edition, key, "{extras:?}: on the English edition");
    }
}

/// A chapter's name never gives the volume its pages place it in, so one there
/// is no sign of a join: way 2 is withheld only where the rule would move a
/// chapter it does not match out of a volume. One it does match goes along with
/// its volume, and one that fits two volumes equally well is in neither.
#[test]
fn a_chapter_placed_by_its_pages_withholds_a_series_only_where_the_rule_moves_it() {
    let second = "Raw/Kanzenban/Kanzenban v02.cbz";
    let beside = "Raw/Monster/Monster v02.cbz";
    let [raw, own, fan] = [
        "Raw/Monster/Monster c001.cbz",
        "Raw/Kanzenban/Kanzenban c001.cbz",
        "Fan/Sonota/Sonota c001.cbz",
    ];
    let cases: [(&str, &[&str], Result<&str, NoSeries>); 7] = [
        (raw, &[HOLDING], Ok("Monster")),
        (raw, &[beside], Ok("Monster")),
        (own, &[MOVING], Ok("Monster")),
        (own, &[second], Ok("Monster")),
        (fan, &[MOVING], Err(NoSeries::Moving)),
        (fan, &[second], Err(NoSeries::Others)),
        (fan, &[HOLDING, MOVING], Ok("Monster")),
    ];
    let mut wrong = Vec::new();
    for (chapter, volumes, series) in cases {
        let at = format!("{chapter} in {volumes:?}");
        let shelf = Shelf::new("suggestions-way-chapters");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let files = [ENGLISH, HOLDING, MOVING, beside, second, chapter];
        let sha = shelved_by_label(&shelf, &conn, &files);
        let volumes: Vec<String> = volumes.iter().map(|volume| sha(volume)).collect();
        let scored: Vec<(String, f64)> = volumes.iter().map(|sha| (sha.clone(), 0.97)).collect();
        placed_by_pages(&conn, &sha(chapter), &scored);
        let placed = || {
            volumes
                .iter()
                .any(|volume| kept_on(&conn, volume) == kept_on(&conn, &sha(chapter)))
        };
        assert_eq!(placed(), volumes.len() == 1, "{at}: the fixture");

        let id = pair(&conn, &sha(ENGLISH), &sha(MOVING), 0.70);
        let found = blocked(&conn, id);
        let Blocked::KeyTaken { ways, .. } = &found else {
            panic!("{at}: a key taken, not {found:?}");
        };
        assert_eq!(ways.pattern.as_deref(), Some("Kanzenban/"), "{at}");
        let offered = ways.set_series.as_deref().map_err(|why| *why);
        if offered != series {
            wrong.push(format!("{at}: offered {offered:?}, not {series:?}"));
        }
        if offered.is_ok() {
            save_way(&conn, &found, Way::SameEdition);
            assert!(placed(), "{at}: the chapter is in its volume");
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

/// A chapter a rule holds in a series goes past a better pair outside it, so a
/// rule bringing that pair's volume into the series would move the chapter to
/// it, and way 2 is withheld.
#[test]
fn no_series_is_offered_where_a_chapter_held_in_it_would_change_volume() {
    let second = "Raw/Kanzenban/Kanzenban v02.cbz";
    let chapter = "Raw/Loose/Loose c001.cbz";
    let shelf = Shelf::new("suggestions-way-held-chapter");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let files = [ENGLISH, HOLDING, MOVING, second, chapter];
    let sha = shelved_by_label(&shelf, &conn, &files);
    rule_naming(&conn, "Loose", "Monster");
    let scored = [(sha(HOLDING), 0.97), (sha(second), 0.99)];
    placed_by_pages(&conn, &sha(chapter), &scored);
    assert_eq!(
        kept_on(&conn, &sha(chapter)),
        kept_on(&conn, &sha(HOLDING)),
        "the chapter is in its own series"
    );

    let id = pair(&conn, &sha(ENGLISH), &sha(MOVING), 0.70);
    let Blocked::KeyTaken { ways, .. } = blocked(&conn, id) else {
        panic!("a key taken");
    };
    assert_eq!(ways.set_series, Err(NoSeries::Unmatched));
    rule_naming(&conn, "Kanzenban", "Monster");
    derive::derive(&conn).expect("derives the rule");
    assert_eq!(
        kept_on(&conn, &sha(chapter)),
        kept_on(&conn, &sha(second)),
        "that rule moves it"
    );
}

/// The dry run opens no file, so one still to hash is in neither of its
/// answers, and way 2 waits for it: for a raw whose join the rule would undo,
/// walked again since it was joined, and for a new file of another series,
/// which the rule moves nowhere.
#[test]
fn no_series_is_offered_while_a_file_waits_to_be_hashed() {
    let second = "Raw/Kanzenban/Kanzenban v02.cbz";
    let english_2 = "Volumes/Monster/v02/Monster v02.cbz";
    let joined = "Raw/Monsutaa/Monsutaa v02.cbz";
    let cases = [
        (vec![english_2, joined], joined, Err(NoSeries::Unmatched)),
        (vec![], "Raw/Zoku/Zoku v01.cbz", Ok("Monster")),
    ];
    for (beside, waits, hashed) in cases {
        let shelf = Shelf::new("suggestions-way-to-hash");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let files = [vec![ENGLISH, HOLDING, MOVING, second], beside].concat();
        let sha = shelved_by_label(&shelf, &conn, &files);
        let path = shelf.path("Raw", waits.strip_prefix("Raw/").expect("a raw file"));
        if files.contains(&waits) {
            let id = pair(&conn, &sha(joined), &sha(english_2), 0.95);
            derive::derive(&conn).expect("derives the join");
            assert_eq!(joins(&conn), BTreeSet::from([id]), "{waits}: the fixture");
            std::fs::File::options()
                .write(true)
                .open(&path)
                .and_then(|file| file.set_modified(std::time::SystemTime::UNIX_EPOCH))
                .expect("touches the file");
        } else {
            write_archive(&path, 3);
        }
        let id = pair(&conn, &sha(ENGLISH), &sha(MOVING), 0.70);
        let raw = scan::roots(&conn)
            .expect("reads the directories")
            .into_iter()
            .find(|root| root.path.ends_with("Raw"))
            .expect("the originals' directory");
        scan::scan_root(&conn, &raw).expect("walks the originals again");
        let offered = || {
            let Blocked::KeyTaken { ways, .. } = blocked(&conn, id) else {
                panic!("{waits}: a key taken");
            };
            assert_eq!(ways.pattern.as_deref(), Some("Kanzenban/"), "{waits}");
            ways.set_series
        };
        assert_eq!(offered(), Err(NoSeries::Waiting), "{waits}: a file waits");
        derive::derive(&conn).expect("hashes it");
        assert_eq!(offered().as_deref().map_err(|why| *why), hashed, "{waits}");
    }
}

/// Two files their own names put in one volume are parted by a rule on one of
/// them just as joined ones are, so no series is offered: not for the moving
/// file's volume, and not for that of another file the rule matches.
#[test]
fn no_way_out_parts_files_that_share_a_volume_by_name() {
    const FAN: Label = ("fan", "fan", "en");
    let cases = [
        ("Zoku/Zoku v02.cbz", Ok("Monster")),
        ("Kanzenban/Kanzenban v02.cbz", Err(NoSeries::Others)),
        ("Kanzenban/Kanzenban v01.cbz", Err(NoSeries::Moving)),
    ];
    for (beside, series) in cases {
        let shelf = Shelf::new("suggestions-way-shared-volume");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let english = [volume("Monster", 1)];
        let [held, first, second] = [
            "Monster/Monster v01.cbz",
            "Kanzenban/Kanzenban v01.cbz",
            "Kanzenban/Kanzenban v02.cbz",
        ];
        let roots = shelved(
            &shelf,
            &conn,
            &[
                ("Volumes", "Manga", VOLUMES, &english),
                ("Fan", "Manga", FAN, &[beside.to_owned()]),
                (
                    "Raw",
                    "Manga",
                    RAW,
                    &[held, first, second].map(str::to_owned),
                ),
            ],
        );
        let sha = |root: usize, file: &str| digest(&conn, &roots[root], file);
        let shares = [first, second]
            .iter()
            .filter(|file| kept_on(&conn, &sha(2, file)) == kept_on(&conn, &sha(1, beside)))
            .count();
        assert_eq!(
            shares,
            usize::from(series.is_err()),
            "{beside}: the fixture"
        );

        let id = pair(&conn, &sha(0, &english[0]), &sha(2, first), 0.70);
        let Blocked::KeyTaken { moving, ways, .. } = blocked(&conn, id) else {
            panic!("{beside}: a key taken");
        };
        assert_eq!(moving.sha256, sha(2, first), "{beside}: the fixture");
        assert_eq!(ways.pattern.as_deref(), Some("Kanzenban/"), "{beside}");
        assert_eq!(
            ways.set_series.as_deref().map_err(|why| *why),
            series,
            "{beside}"
        );
    }
}

/// The web words each reason by what the API sends for it (`NoSeries` in
/// `web/src/alignSuggestions.ts`), so two words swapped here would have a row
/// give the wrong reason.
#[test]
fn each_reason_for_no_series_goes_out_as_the_word_the_web_reads() {
    let words = [
        (NoSeries::Hand, "hand"),
        (NoSeries::Holder, "holder"),
        (NoSeries::Volume, "volume"),
        (NoSeries::Moving, "moving"),
        (NoSeries::Others, "others"),
        (NoSeries::Unmatched, "unmatched"),
        (NoSeries::Waiting, "waiting"),
    ];
    for (why, word) in words {
        assert_eq!(why.as_str(), word, "{why:?}");
    }
}

/// A hand value on the moving file's volume outranks what a rule sets. The
/// join step nearly always names the hand value first, so this asks the choice
/// itself.
#[test]
fn no_series_is_offered_for_a_file_held_by_hand() {
    let holder = suggestions::Named {
        volume: Some(1.0),
        ..suggestions::Named::default()
    };
    let named = |series: &str| (Some(series.to_owned()), Some(1.0_f64.to_bits()), None);
    let offered = |by_hand| {
        ways::set_series(
            by_hand,
            Some("Monster".to_owned()),
            &holder,
            Some(&named("Monster")),
            Some(&named("Kanzenban")),
        )
    };
    assert_eq!(offered(false), Ok("Monster".to_owned()));
    assert_eq!(offered(true), Err(NoSeries::Hand));
}

/// A hand value on another volume of the moving file's directory outranks the
/// rule there too: the rule would not make that file a copy, so none sets a
/// series for the directory.
#[test]
fn no_series_is_offered_where_a_hand_value_holds_a_file_beside_it() {
    let shelf = Shelf::new("suggestions-way-hand-beside");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let shelved = Kanzenban::new(&shelf, &conn);
    let [(.., id), (_, second, _)] = &shelved.volumes;
    let offered = || {
        let Blocked::KeyTaken { ways, .. } = blocked(&conn, *id) else {
            panic!("a key taken");
        };
        assert_eq!(ways.pattern.as_deref(), Some("Monster - Kanzenban/"));
        ways.set_series
    };
    assert_eq!(offered(), Ok("Monster".to_owned()));
    held_by_hand(&conn, holder(&conn, second));
    assert_eq!(offered(), Err(NoSeries::Others));
}

/// A hand value names its series by the title the screens show, which an admin
/// may have corrected.
#[test]
fn a_hand_series_is_named_by_its_shown_title() {
    let shelf = Shelf::new("suggestions-blocked-hand-title");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, ja, id) = undecided(&shelf, &conn, 1).remove(0);
    let work = holder(&conn, &ja);
    held_by_hand(&conn, work);
    retitled(&conn, series_of(&conn, work), "Oshi no Ko");
    let Blocked::HeldByHand { file, hand } = blocked(&conn, id) else {
        panic!("held by hand");
    };
    assert_eq!(
        (file.series.as_str(), hand.series.as_deref()),
        ("Oshi no Ko", Some("Oshi no Ko"))
    );
}

/// A set of copies whose page heights are not all read may show another copy
/// once they are, so the list marks nothing until a derive has measured them.
#[test]
fn the_list_marks_nothing_while_copies_wait_to_be_measured() {
    let shelf = Shelf::new("suggestions-mark-to-measure");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [held, file, copy] = [
        "Monster/Monster v01.cbz",
        "Kanzenban/Kanzenban v01.cbz",
        "Copies/Kanzenban v01.cbz",
    ];
    let (_, _, id) = with_originals(&shelf, &conn, &[held, file, copy], file);
    let key = Some(KEY.to_owned());
    assert_eq!(marked(&conn), [(id, key.clone())], "the fixture: marked");
    let heights = conn
        .execute("DELETE FROM page_height", [])
        .expect("drops the heights");
    assert!(heights > 0, "the fixture: the copies were measured");

    assert_eq!(marked(&conn), [(id, None)], "copies wait");
    derive::derive(&conn).expect("derives");
    assert_eq!(marked(&conn), [(id, key)], "measured, and marked again");
}

/// An accept that would make two files copies of one edition brings one no
/// derive has measured, as it was alone under its key, and none will while the
/// pair is open. Only that pair goes unmarked, not the others on the list.
#[test]
fn a_pair_whose_accept_brings_an_unmeasured_copy_leaves_the_other_marks() {
    let shelf = Shelf::new("suggestions-mark-beside-copies");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [one, two] = ["Raw/Zoku/Zoku v01.cbz", "Raw/ZOKU/ZOKU v01.cbz"];
    let sha = shelved_by_label(&shelf, &conn, &[ENGLISH, HOLDING, MOVING, one, two]);
    let copies = pair(&conn, &sha(one), &sha(two), 0.75);
    let id = pair(&conn, &sha(ENGLISH), &sha(MOVING), 0.70);

    let key = Some(KEY.to_owned());
    assert_eq!(marked(&conn), [(copies, None), (id, key)]);
    assert_eq!(
        suggestions::accept(&conn, copies, None),
        Ok(Offer::Made(()))
    );
    derive::derive(&conn).expect("derives");
    let spares: i64 = conn
        .query_row("SELECT COUNT(*) FROM spare", [], |r| r.get(0))
        .expect("counts the spares");
    assert_eq!(spares, 1, "an accept makes them copies");
}

/// Forget every page height, so each set of copies waits to be measured again.
fn forget_heights(conn: &Connection) {
    let heights = conn
        .execute("DELETE FROM page_height", [])
        .expect("drops the heights");
    assert!(heights > 0, "the fixture: copies were measured");
}

/// A copy that does not read is measured by no derive, so a set waiting in
/// another series must not hide the marks for good, joined to a volume there or
/// not. It hides the mark of a pair that names one of its files, and of no pair
/// it is tied to only by a Split or by a pair under the bar.
#[test]
fn a_set_to_measure_in_another_series_leaves_the_marks() {
    let shelf = Shelf::new("suggestions-mark-beside-a-set");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [one, two] = ["Raw/Zoku/Zoku v01.cbz", "Raw/Copies/Zoku v01.cbz"];
    let french = "French/Suite/Suite v01.cbz";
    let files = [ENGLISH, HOLDING, MOVING, one, two, french];
    let sha = shelved_by_label(&shelf, &conn, &files);
    let id = pair(&conn, &sha(ENGLISH), &sha(MOVING), 0.70);
    pair(&conn, &sha(one), &sha(french), 0.95);
    let under = pair(&conn, &sha(ENGLISH), &sha(one), 0.68);
    let split = pair(&conn, &sha(ENGLISH), &sha(two), 0.95);
    matches::set_state(&conn, &[split], State::Split, None).expect("splits them");
    let key = Some(KEY.to_owned());
    let marks = marked(&conn);
    assert_eq!(marks[0], (id, key.clone()), "the fixture: marked");
    assert!(marks[1].1.is_some(), "the fixture: {marks:?}");
    forget_heights(&conn);

    assert_eq!(marked(&conn), [(id, key), (under, None)]);
}

/// A pair of two copies under one key is refused as the copies are picked, and
/// a set of copies to measure in its volume hides that refusal too.
#[test]
fn a_set_to_measure_hides_the_refusal_of_a_pair_of_copies() {
    let shelf = Shelf::new("suggestions-mark-copies-to-measure");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = a_copy_split_from_its_set(&shelf, &conn);
    let split = [(id, Some(SPLIT.to_owned()))];
    assert_eq!(marked(&conn), split, "the fixture: marked");
    forget_heights(&conn);

    assert_eq!(marked(&conn), [(id, None)]);
    derive::derive(&conn).expect("measures the set");
    assert_eq!(marked(&conn), split, "measured, and marked again");
}

/// Where one volume's copies wait to be measured, its pair alone goes unmarked:
/// the next volume of the same series keeps its mark.
#[test]
fn a_set_to_measure_leaves_the_next_volumes_mark() {
    let shelf = Shelf::new("suggestions-mark-next-volume");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let file = |label: &str, series: &str, n: u32| format!("{label}/{}", volume(series, n));
    let files = [1, 2].map(|n| {
        [
            file("Volumes", "Monster", n),
            file("Raw", "Monster", n),
            file("Raw", "Kanzenban", n),
        ]
    });
    let copy = "Raw/Copies/Kanzenban v01.cbz".to_owned();
    let all: Vec<&str> = files
        .iter()
        .flatten()
        .chain([&copy])
        .map(String::as_str)
        .collect();
    let sha = shelved_by_label(&shelf, &conn, &all);
    let [first, second] = files
        .each_ref()
        .map(|[english, _, moving]| (sha(english), sha(moving)));
    let (english, moving) = first;
    let first = pair(&conn, &english, &moving, 0.72);
    let second = pair(&conn, &second.0, &second.1, 0.70);
    let key = Some(KEY.to_owned());
    assert_eq!(
        marked(&conn),
        [(first, key.clone()), (second, key.clone())],
        "the fixture: both marked"
    );
    // The set waits where its files' names put it, wherever its work stands.
    let set = holder(&conn, &sha(&copy));
    assert_eq!(
        conn.execute(
            "UPDATE work SET volume = 9, volume_hand = 9 WHERE id = ?1",
            [set],
        ),
        Ok(1),
        "an admin renumbers the set's work"
    );
    derive::derive(&conn).expect("derives the hand value");
    let hand = Some(HAND.to_owned());
    assert_eq!(marked(&conn), [(first, hand), (second, key.clone())]);
    forget_heights(&conn);

    assert_eq!(marked(&conn), [(first, None), (second, key)]);
}

/// Two French copies of volume 1 of `series`: an official one of more pages,
/// shown until the two are measured, and a taller one that shows once they are,
/// whose directory a rule calls raw where `raw`. Answers their names.
fn two_french_copies(shelf: &Shelf, conn: &Connection, series: &str, raw: bool) -> [String; 2] {
    let copies = [
        format!("{series}/{series} v01.cbz"),
        format!("Alt/{series} v01.cbz"),
    ];
    write_sized(&shelf.path("French", &copies[0]), &[(20, 30); 4], 1);
    write_sized(&shelf.path("French", &copies[1]), &[(20, 60); 3], 101);
    if raw {
        rules::create(
            conn,
            &rules::NewRule {
                ordinal: None,
                enabled: true,
                root_id: None,
                kind: rules::RuleKind::Prefix,
                pattern: "Alt/".to_owned(),
                match_on: rules::MatchOn::Path,
                set_edition_key: None,
                set_kind: Some("raw".to_owned()),
                set_language: None,
                set_series: None,
                note: None,
            },
        )
        .expect("adds the rule");
    }
    copies
}

/// A set that waits beside the pair's file, or in a volume other pairs lead to
/// from there, holds neither file of the pair and still settles it. Unmeasured
/// it shows an official copy, so its volume outranks the Kanzenban's, which a
/// hand value holds, and the accept is refused; measured it shows a raw one, the
/// Kanzenban's hosts, and the accept applies. The list must not name a refusal
/// its preview does not.
#[test]
fn a_set_that_could_change_which_volume_moves_leaves_the_pair_unmarked() {
    for (at, linked) in [("Monster", false), ("Monstre", true)] {
        let shelf = Shelf::new("suggestions-mark-host");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let [_, alt] = two_french_copies(&shelf, &conn, at, true);
        let [raw, fan, old] = [
            volume("Monster", 1),
            volume("Kanzenban", 1),
            volume("Deluxe", 1),
        ];
        let roots = shelved(
            &shelf,
            &conn,
            &[
                ("Raw", "Manga", RAW, std::slice::from_ref(&raw)),
                (
                    "Fan",
                    "Manga",
                    ("fan", "fan", "en"),
                    std::slice::from_ref(&fan),
                ),
                (
                    "Old",
                    "Manga",
                    ("ja-old", "raw", "ja"),
                    std::slice::from_ref(&old),
                ),
                ("French", "Manga", ("fr", "official", "fr"), &[]),
            ],
        );
        let [raw, fan, old] =
            [(0, &raw), (1, &fan), (2, &old)].map(|(at, file)| digest(&conn, &roots[at], file));
        if linked {
            // The farther pair is stored first, so one walk of the pairs in
            // their stored order does not reach the set.
            let alt = digest(&conn, &roots[3], &alt);
            read(&conn, &alt, "whole");
            // Accepted, so a derive links them before the pair asked of. None
            // has yet: joined, the set's work would stand at the pair's volume.
            for id in [pair(&conn, &alt, &old, 0.95), pair(&conn, &old, &raw, 0.95)] {
                decided(&conn, id, Some(Decision::Accepted), "2026-12-20 09:00:00");
            }
        }
        held_by_hand(&conn, holder(&conn, &fan));
        let id = pair(&conn, &raw, &fan, 0.70);
        let stored = matches::pairs(&conn).expect("reads the pairs").len();
        assert_eq!(stored, if linked { 3 } else { 1 }, "the fixture: {at}");
        forget_heights(&conn);

        assert_eq!(marked(&conn), [(id, None)], "{at}");
        let Preview { moves, reason, .. } = previewed(&conn, id);
        assert_eq!((moves.is_empty(), reason), (false, None), "{at}: applies");
    }
}

/// A pair no one decided leads to a set too. Gin's two files are one volume, and
/// its fan one is left behind for its key when the raw joins Hana at 0.95, the
/// host while its French set shows an official copy. Measured, that set shows a
/// raw one, Gin's volume outranks Hana's and nothing takes its files apart.
#[test]
fn a_set_where_a_measured_join_leads_leaves_the_pair_unmarked() {
    let shelf = Shelf::new("suggestions-mark-join");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    two_french_copies(&shelf, &conn, "Hana", true);
    let [gin, hana] = [volume("Gin", 1), volume("Hana", 1)];
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Raw", "Manga", RAW, std::slice::from_ref(&gin)),
            (
                "Fan",
                "Manga",
                ("fan", "fan", "en"),
                std::slice::from_ref(&gin),
            ),
            (
                "Old",
                "Manga",
                ("fan", "raw", "ja"),
                std::slice::from_ref(&hana),
            ),
            ("French", "Manga", ("fr", "official", "fr"), &[]),
        ],
    );
    let [raw, fan, host] =
        [(0, &gin), (1, &gin), (2, &hana)].map(|(at, file)| digest(&conn, &roots[at], file));
    // One height for both, as for a set whose taller copy did not read: the
    // copy of more pages shows.
    conn.execute("UPDATE page_height SET height = 30", [])
        .expect("levels the heights");
    pair(&conn, &host, &raw, 0.95);
    derive::derive(&conn).expect("joins the raw");
    let id = pair(&conn, &raw, &fan, 0.70);
    assert_eq!(
        marked(&conn),
        [(id, Some(KEY.to_owned()))],
        "the fixture: left behind while the set shows the official copy"
    );
    forget_heights(&conn);

    assert_eq!(marked(&conn), [(id, None)]);
    assert_eq!(previewed(&conn, id), stays(PENDING));
}

/// A set in a series of its own, no pair leading to it, can still settle a
/// pair: an admin put its work at the volume of one of the pair's files. That
/// volume keeps a work of its own only while the set shows the copy the work
/// there is keyed by. Unmeasured the set shows the other, so the volume takes
/// the older work and hosts, and the pair's other file, which a hand value
/// holds, would have to move. The list must not name that refusal, as the
/// preview, which measures the set first, does not.
#[test]
fn a_set_whose_work_stands_at_the_pairs_volume_leaves_the_pair_unmarked() {
    let shelf = Shelf::new("suggestions-mark-address");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [_, taller] = two_french_copies(&shelf, &conn, "Aria", false);
    let [one, two] = [volume("Monster", 1), volume("Monster", 2)];
    let roots = shelved(
        &shelf,
        &conn,
        &[
            ("Raw", "Manga", RAW, std::slice::from_ref(&one)),
            (
                "Old",
                "Manga",
                ("ja-old", "raw", "ja"),
                std::slice::from_ref(&two),
            ),
            ("French", "Manga", ("fr", "official", "fr"), &[]),
        ],
    );
    let one = digest(&conn, &roots[0], &one);
    let two = digest(&conn, &roots[1], &two);
    let set = holder(&conn, &digest(&conn, &roots[2], &taller));
    let [first, second] = [&one, &two].map(|file| holder(&conn, file));
    assert!(set < first && first < second, "the fixture: oldest first");
    assert_eq!(
        conn.execute(
            "UPDATE work SET volume = 2, volume_hand = 2, series_id = ?2, series_id_hand = ?2
              WHERE id = ?1",
            [set, series_of(&conn, first)],
        ),
        Ok(1),
        "an admin puts the set's work at Monster 2"
    );
    derive::derive(&conn).expect("derives the hand value");
    held_by_hand(&conn, first);
    let id = pair(&conn, &one, &two, 0.70);
    assert_eq!(marked(&conn), [(id, None)], "the fixture: applies");
    forget_heights(&conn);

    assert_eq!(marked(&conn), [(id, None)]);
    let Preview { moves, reason, .. } = previewed(&conn, id);
    assert_eq!((moves.is_empty(), reason), (false, None), "applies");
}

/// A rule's literal series names the file it holds and the rule; a hand
/// value names the file and the value.
#[test]
fn a_hold_names_the_held_file_and_what_holds_it() {
    let shelf = Shelf::new("suggestions-blocked-rule");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, ja, id) = undecided(&shelf, &conn, 1).remove(0);
    held_by_a_rule(&conn, "Oshinoko");
    let rule: i64 = conn
        .query_row("SELECT id FROM rule WHERE pattern = 'Oshinoko/'", [], |r| {
            r.get(0)
        })
        .expect("the rule");
    let Blocked::HeldByRule { file, rule: named } = blocked(&conn, id) else {
        panic!("held by a rule");
    };
    assert_eq!(
        (file.sha256, named.map(|named| (named.id, named.set_series))),
        (ja, Some((rule, Some("Oshinoko".to_owned()))))
    );

    let shelf = Shelf::new("suggestions-blocked-hand");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    a_raw_held_by_hand(&shelf, &conn);
    let (id, ja) = conn
        .query_row(
            "SELECT id, CASE WHEN sha_a IN (SELECT m.sha256 FROM member m
                                           JOIN edition e ON e.id = m.edition_id
                                           JOIN work w ON w.id = e.work_id
                                          WHERE w.series_id_hand IS NOT NULL)
                        THEN sha_a ELSE sha_b END
               FROM content_match",
            [],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)),
        )
        .expect("the pair and its held raw");
    let Blocked::HeldByHand { file, hand } = blocked(&conn, id) else {
        panic!("held by hand");
    };
    assert_eq!(
        (file.sha256, hand.series.as_deref()),
        (ja, Some("Oshinoko"))
    );
}

/// A Split names its stored pair and both its files; a part of a copy names
/// the part the pair names and every part of its copy.
#[test]
fn a_split_and_a_part_name_their_files() {
    let shelf = Shelf::new("suggestions-blocked-split");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = a_copy_split_from_the_host(&shelf, &conn);
    let split: i64 = conn
        .query_row(
            "SELECT id FROM content_match WHERE state = 'split'",
            [],
            |r| r.get(0),
        )
        .expect("the split pair");
    let Blocked::Split { files, pair } = blocked(&conn, id) else {
        panic!("kept apart by a Split");
    };
    assert_eq!(pair, Some(split));
    assert_eq!(
        files
            .map(|file| file.sha256)
            .into_iter()
            .collect::<BTreeSet<_>>(),
        files_of(&conn, split)
    );

    let shelf = Shelf::new("suggestions-blocked-part");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = a_part_of_a_copy(&shelf, &conn, "Love Is War", VOLUMES);
    let parts: BTreeSet<String> = conn
        .prepare("SELECT sha256 FROM spare")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("the spares");
    let Blocked::PartOfACopy { part, copy } = blocked(&conn, id) else {
        panic!("a part of a copy");
    };
    assert!(
        files_of(&conn, id).contains(&part.sha256),
        "the pair's part"
    );
    assert_eq!(
        copy.into_iter()
            .map(|file| file.sha256)
            .collect::<BTreeSet<_>>(),
        parts
    );
}
