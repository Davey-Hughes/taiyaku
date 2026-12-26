//! Which titles split into runs, and which run each file belongs to: first
//! over files given as a directory and a name, whose volume, range and year the
//! scanner's own readers read, then over scanned libraries, by the series a
//! derive files each book under.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use rusqlite::Connection;

use super::{File, Runs};
use crate::derive::chapter_tests::{
    archives, digest_of, entry_id, entry_of, file_name, shelved_in,
};
use crate::derive::copy_pair;
use crate::derive::joins::tests::{pair, read};
use crate::derive::rekey_tests::{keyed, rule};
use crate::derive::tests::{commits_during, pause, scalar};
use crate::progress::{Step, Watch};
use crate::scan::tests::{write_archive_labelled, write_pages};
use crate::{Library, derive, preview, rules, scan};

mod numbers;
mod spares;

/// What a [`File`] borrows.
#[derive(Clone)]
struct Book {
    root_id: i64,
    rel_path: String,
    title: String,
    volume: Option<f64>,
    through: Option<f64>,
    edition_key: &'static str,
    year: Option<u32>,
    counts: bool,
}

/// `title` and `rest`, such as `v01 (2013)`, as a file in `dir` of the first
/// root, under the key `en`. It counts where `rest` gives a volume and no
/// chapter.
fn book(dir: &str, title: &str, rest: &str) -> Book {
    let name = format!("{title} {rest}.cbz");
    let range = taiyaku_read::volume_range_marked(&name);
    let volume = taiyaku_read::volume_number_marked(&name);
    Book {
        root_id: 1,
        rel_path: format!("{dir}/{name}"),
        title: title.to_owned(),
        volume,
        through: range.map(|(_, last)| last),
        edition_key: "en",
        year: taiyaku_read::year_in_parentheses(&name),
        counts: volume.is_some() && taiyaku_read::chapter_number(&name).is_none(),
    }
}

/// Files of `Foo`, each as its directory and the rest of its name.
fn foo<const N: usize>(files: [(&str, &str); N]) -> Vec<Book> {
    files.map(|(dir, rest)| book(dir, "Foo", rest)).to_vec()
}

fn runs_of(books: &[Book]) -> Runs {
    let files: Vec<File<'_>> = books
        .iter()
        .map(|book| File {
            root_id: book.root_id,
            rel_path: &book.rel_path,
            title: &book.title,
            other_spelling: None,
            volume: book.volume,
            through: book.through,
            edition_key: book.edition_key,
            year: book.year,
            counts: book.counts,
        })
        .collect();
    Runs::read(&files)
}

fn run_of<'r>(runs: &'r Runs, book: &Book) -> Option<&'r str> {
    runs.name_of(book.root_id, &book.rel_path, &book.title, book.edition_key)
}

/// The run of each of `books`, in order.
fn names(books: &[Book]) -> Vec<Option<String>> {
    let runs = runs_of(books);
    books
        .iter()
        .map(|book| run_of(&runs, book).map(str::to_owned))
        .collect()
}

/// `Foo`'s runs of these years, as [`names`] gives them.
fn foos<const N: usize>(years: [u32; N]) -> Vec<Option<String>> {
    years.map(|year| Some(format!("Foo ({year})"))).to_vec()
}

/// Fails where a title splits or a file is given a run.
fn assert_whole(books: &[Book]) {
    let runs = runs_of(books);
    assert!(runs.split().is_empty(), "{:?}", runs.split());
    for book in books {
        assert_eq!(run_of(&runs, book), None, "{}", book.rel_path);
    }
}

/// Five titles that restart, without the issues whose run number reads as a
/// volume (O961).
fn the_five_titles() -> Vec<Book> {
    const TITLES: [(&str, &str, &[&str]); 15] = [
        (
            "Unsworn Z-Kin",
            "Collected/Z-Kin/2017-2019 Homecoming/04.04 Unsworn Z-Kin 011-022 [End]",
            &["v02 (2019)", "v03 (2019)"],
        ),
        (
            "Unsworn Z-Kin",
            "Collected/Z-Kin/2017-2019 Homecoming/04.01 Quiet Harvest 001-005 [LS], Unsworn Z-Kin 001-010",
            &["v01 (2019)"],
        ),
        (
            "Unsworn Z-Kin",
            "Collected/Z-Kin/Miscellaneous Series/2006-2010 First Light Z-Kin",
            &["v01 (2009)", "v02 (2010)"],
        ),
        (
            "Luminous Seven",
            "Collected/Luminous Seven/15. Luminous Seven 2025–2026",
            &["v01 (2026)"],
        ),
        (
            "Luminous Seven",
            "Collected/Luminous Seven/11. A New Harbor Dawns 2014-2015",
            &["v01 (2014)", "v02 (2014)", "v03 (2015)", "v04 (2015)"],
        ),
        (
            "Luminous Seven",
            "Collected/Luminous Seven/10. Luminous Seven by Nora Winslade 2012-2014",
            &["v01 (2013)", "v02 (2013)", "v03 (2014)"],
        ),
        (
            "Luminous Seven",
            "Collected/Luminous Seven/14. Luminous Seven by Owen Marsh 2022–2025",
            &[
                "v01 (2023)",
                "v02 (2024)",
                "v03 (2024)",
                "v04 (2024)",
                "v05 (2025)",
                "v06 (2025)",
            ],
        ),
        (
            "Luminous Seven",
            "Collected/Luminous Seven/13. Luminous Seven by Ivy Crane 2018–2022",
            &[
                "v01 (2019)",
                "v02 (2019)",
                "v03 (2019)",
                "v04 (2020)",
                "v05 (2020)",
                "v06 (2021)",
                "v07",
                "v08 (2022)",
                "v09 (2022)",
                "v10 (2022)",
                "v11 (2023)",
            ],
        ),
        (
            "Captain Meridia",
            "Collected/Captain Meridia/11.  Hugo Pemberly 2012–2015",
            &[
                "v01 (2013)",
                "v02 (2013)",
                "v03 (2014)",
                "v04 (2014)",
                "v05 (2014)",
            ],
        ),
        (
            "Captain Meridia",
            "Collected/Captain Meridia/13. Tess Vale 2018",
            &["v01 (2018)", "v02 (2018)"],
        ),
        (
            "Z-Trial Z-Kin",
            "Collected/Z-Kin/2001-2004 Modern era/01.01 Z-Trial Z-Kin 001-045 [End]",
            &["v01 (2022)", "v04 (2024)"],
        ),
        (
            "Z-Trial Z-Kin",
            "Collected/Z-Kin/2007-2012 Post-Siege of K era/18.13 Z-Trial Z-Kin 001-005",
            &["v01 (2013)"],
        ),
        (
            "Z-Guard",
            "Collected/Z-Kin/2012-2015 Harbor Now/02.05 Z-Guard 001-015 [End]",
            &["v01 (2014)", "v02 (2015)", "v03 (2015)"],
        ),
        (
            "Z-Guard",
            "Collected/Z-Kin/2001-2004 Modern era/01.05 Z-Guard 116-129 [End], Z-Quartz-001-026 [End]",
            &["v01 (2002)", "v02 (2003)"],
        ),
        (
            "Z-Guard",
            "Collected/Z-Kin/2017-2019 Homecoming/04.02 Z-Guard 001-010 [End]",
            &["v01 (2019)", "v02 (2019)"],
        ),
    ];
    TITLES
        .iter()
        .flat_map(|(title, dir, files)| files.iter().map(|rest| book(dir, title, rest)))
        .collect()
}

/// How many books each run holds, one that keeps its title under that title.
fn counts(books: &[Book]) -> BTreeMap<String, usize> {
    let mut held = BTreeMap::new();
    for (book, run) in books.iter().zip(names(books)) {
        *held
            .entry(run.unwrap_or_else(|| book.title.clone()))
            .or_default() += 1;
    }
    held
}

/// `expected` as [`counts`] gives it.
fn counted<const N: usize>(expected: [(&str, usize); N]) -> BTreeMap<String, usize> {
    BTreeMap::from(expected.map(|(run, books)| (run.to_owned(), books)))
}

/// The design's table.
#[test]
fn the_five_titles_split_as_designed() {
    let books = the_five_titles();
    assert_eq!(
        counts(&books),
        counted([
            ("Captain Meridia (2013)", 5),
            ("Captain Meridia (2018)", 2),
            ("Luminous Seven (2013)", 3),
            ("Luminous Seven (2014)", 4),
            ("Luminous Seven (2019)", 11),
            ("Luminous Seven (2023)", 6),
            ("Luminous Seven (2026)", 1),
            ("Unsworn Z-Kin (2009)", 2),
            ("Unsworn Z-Kin (2019)", 3),
            ("Z-Guard (2002)", 2),
            ("Z-Guard (2014)", 3),
            ("Z-Guard (2019)", 2),
            ("Z-Trial Z-Kin (2013)", 1),
            ("Z-Trial Z-Kin (2022)", 2),
        ])
    );
    let split: Vec<(String, Vec<String>)> = [
        ("Captain Meridia", vec![2013, 2018]),
        ("Luminous Seven", vec![2013, 2014, 2019, 2023, 2026]),
        ("Unsworn Z-Kin", vec![2009, 2019]),
        ("Z-Guard", vec![2002, 2014, 2019]),
        ("Z-Trial Z-Kin", vec![2013, 2022]),
    ]
    .map(|(title, years)| {
        let runs = years.iter().map(|year| format!("{title} ({year})"));
        (title.to_owned(), runs.collect())
    })
    .to_vec();
    assert_eq!(*runs_of(&books).split(), BTreeMap::from_iter(split));
}

/// Issues whose run number reads as volume 3 go with the run before them, and
/// move no other book (O961).
#[test]
fn issues_read_as_a_volume_join_the_run_before_them() {
    const DIR: &str = "Collected/Z-Kin/2007-2012 Post-Siege of K era/10.07 Z-Guard 017-020";
    let mut books = the_five_titles();
    books.retain(|book| book.title == "Z-Guard");
    books.extend(
        [
            "v3 017 (2009)",
            "v3 018 (2009)",
            "v3 019 (2009)",
            "v3 020 (2009)",
        ]
        .map(|rest| book(DIR, "Z-Guard", rest)),
    );
    assert_eq!(
        counts(&books),
        counted([
            ("Z-Guard (2002)", 6),
            ("Z-Guard (2014)", 3),
            ("Z-Guard (2019)", 2),
        ])
    );
}

/// No volume repeats, so three directories are one series whatever their
/// years, though a later volume is older than an earlier one.
#[test]
fn a_title_that_never_restarts_stays_one_series() {
    let thor = |dir, rest| book(dir, "Thor Epic Collection", rest);
    assert_whole(&[
        thor("Thor/1", "v01 (2013)"),
        thor("Thor/1", "v02 (2016)"),
        thor("Thor/2", "v03 (2017)"),
        thor("Thor/2", "v04 (2015)"),
        thor("Thor/3", "v16 (2013)"),
    ]);
}

#[test]
fn one_volume_twice_in_one_year_is_two_copies() {
    assert_whole(&foo([
        ("A", "v01 (2013)"),
        ("A", "v02 (2014)"),
        ("B", "v01 (2013)"),
    ]));
}

/// A year is what tells a run from a copy, so a file with none is a copy.
#[test]
fn a_file_with_no_year_causes_no_split() {
    assert_whole(&foo([
        ("A", "v01 (2013)"),
        ("B", "v01"),
        ("B", "v02 (2019)"),
    ]));
}

/// A translation and the edition it was made from come out in different years
/// and are one series.
#[test]
fn two_edition_keys_are_decided_apart() {
    let mut books = foo([("en", "v01 (2003)"), ("ja", "v01 (2001)")]);
    books[1].edition_key = "ja";
    assert_whole(&books);
}

/// A volume's own directory is no directory of its own here: the one above it
/// holds both files.
#[test]
fn a_repeat_inside_one_directory_splits_nothing() {
    assert_whole(&foo([
        ("Comics/A", "v01 (2013)"),
        ("Comics/A", "v01 (2019)"),
    ]));
    assert_whole(&foo([
        ("Comics/A/Foo v01 (2013)", "v01 (2013)"),
        ("Comics/A/Foo v01 (2019)", "v01 (2019)"),
    ]));
}

/// Two roots can hold one path, and are two directories.
#[test]
fn one_path_in_two_roots_is_two_directories() {
    let mut books = foo([("A", "v01 (2013)"), ("A", "v01 (2019)")]);
    books[1].root_id = 2;
    assert_eq!(names(&books), foos([2013, 2019]));
}

#[test]
fn a_chapter_or_a_series_a_rule_sets_causes_no_split() {
    let mut by_rule = foo([("A", "v01 (2013)"), ("B", "v01 (2019)")]);
    by_rule[1].counts = false;
    assert_whole(&by_rule);

    let chapter = foo([("A", "v01 (2013)"), ("B", "v01 c001 (2019)")]);
    assert_whole(&chapter);
}

/// A range is a book of its own, so it repeats another of the same range and
/// never its first volume.
#[test]
fn a_range_repeats_only_the_same_range() {
    assert_whole(&foo([("A", "v01 (2013)"), ("B", "v01-03 (2019)")]));
    assert_whole(&foo([("A", "v01-02 (2013)"), ("B", "v01-03 (2019)")]));
    let ranges = foo([("A", "v01-03 (2013)"), ("B", "v01-03 (2019)")]);
    assert_eq!(names(&ranges), foos([2013, 2019]));
}

/// A run that ends in `v01-03` holds volume 3, so a directory from volume 3
/// on starts another, and one from volume 4 on goes on with it.
#[test]
fn a_ranges_end_is_its_runs_highest_volume() {
    let holds = |next| {
        names(&foo([
            ("A", "v01-03 (2013)"),
            ("B", "v01-03 (2019)"),
            ("C", next),
        ]))
    };
    assert_eq!(holds("v03 (2020)"), foos([2013, 2019, 2020]));
    assert_eq!(holds("v04 (2020)"), foos([2013, 2019, 2019]));
}

/// A volume with no year is in its directory all the same, at either end of
/// what the directory holds.
#[test]
fn an_undated_volume_counts_towards_what_its_directory_holds() {
    let highest = foo([
        ("A", "v01 (2013)"),
        ("B", "v01 (2019)"),
        ("B", "v02"),
        ("C", "v02 (2020)"),
    ]);
    // C goes past B, which holds volume 2, to A, which does not.
    assert_eq!(names(&highest), foos([2013, 2019, 2019, 2013]));
    let lowest = foo([
        ("A", "v01 (2013)"),
        ("B", "v01 (2019)"),
        ("C", "v01"),
        ("C", "v02 (2020)"),
    ]);
    assert_eq!(names(&lowest), foos([2013, 2019, 2020, 2020]));
}

/// The run that started last, not the one a directory joined last, and only
/// one whose books all come before the directory's.
#[test]
fn a_directory_joins_the_run_that_started_last() {
    let books = foo([
        ("A", "v01 (2009)"),
        ("B", "v01 (2010)"),
        ("B", "v02 (2010)"),
        // B holds volume 2.
        ("C", "v02 (2011)"),
        // Both runs come before volume 3, and A's was joined last.
        ("D", "v03 (2012)"),
        // Both hold volume 2 by now.
        ("E", "v02 (2013)"),
    ]);
    assert_eq!(names(&books), foos([2009, 2010, 2010, 2009, 2010, 2013]));
}

/// The first book of a run is in the directory that starts it, however the
/// directories are named.
#[test]
fn directories_of_one_year_go_by_their_lowest_volume() {
    let books = foo([
        ("Old", "v01 (2009)"),
        ("A", "v02 (2019)"),
        ("B", "v01 (2019)"),
    ]);
    assert_eq!(names(&books), foos([2009, 2019, 2019]));
}

/// Nothing says when it came out, so it is no run's, and it leaves the runs
/// around it as they are.
#[test]
fn an_undated_directory_keeps_the_plain_title() {
    let books = foo([
        ("A", "v01 (2013)"),
        ("B", "v01 (2019)"),
        ("C", "v01"),
        ("C", "v02"),
    ]);
    let mut expected = foos([2013, 2019]);
    expected.extend([None, None]);
    assert_eq!(names(&books), expected);
    assert_eq!(runs_of(&books).split()["Foo"], ["Foo (2013)", "Foo (2019)"]);
}

/// A file that takes no part in the decision goes with the run in its
/// directory, though `read` never saw it, and its own year and volume move
/// nothing.
#[test]
fn a_chapter_beside_a_run_takes_its_name() {
    let mut books = foo([
        ("A", "v01 (2013)"),
        ("B", "v01 (2019)"),
        ("B", "v09 c001 (2010)"),
        ("C", "v02 (2020)"),
    ]);
    assert_eq!(names(&books), foos([2013, 2019, 2019, 2019]));

    let chapter = books.remove(2);
    let runs = runs_of(&books);
    assert_eq!(run_of(&runs, &chapter), Some("Foo (2019)"));
    let own_directory = book("B/Foo v01 (2019)", "Foo", "c002");
    assert_eq!(run_of(&runs, &own_directory), Some("Foo (2019)"));

    let elsewhere = book("D", "Foo", "c003");
    assert_eq!(run_of(&runs, &elsewhere), None);
    let another_title = book("B", "Bar", "c001");
    assert_eq!(run_of(&runs, &another_title), None);
}

/// A directory can hold two keys whose titles restart in different places. A
/// file goes by its own key's run, and one whose key has none by the first.
#[test]
fn a_file_goes_by_its_own_keys_run_first() {
    let mut books = foo([
        ("A", "v01 (2003)"),
        ("B", "v01 (2010)"),
        ("C", "v01 (2001)"),
        ("B", "v02 (2005)"),
        ("D", "v01 (2008)"),
    ]);
    for book in &mut books[2..] {
        book.edition_key = "ja";
    }
    assert_eq!(names(&books), foos([2003, 2010, 2001, 2001, 2008]));

    let runs = runs_of(&books);
    let mut other = book("B", "Foo", "c001");
    other.edition_key = "fr";
    assert_eq!(run_of(&runs, &other), Some("Foo (2001)"));
    assert_eq!(
        runs.split()["Foo"],
        ["Foo (2001)", "Foo (2003)", "Foo (2008)", "Foo (2010)"]
    );
}

/// A volume goes with the run in its directory though its own key never
/// restarts, so the two keys' books there stay in one series.
#[test]
fn a_volume_of_a_key_that_never_restarts_goes_with_its_directory() {
    let mut books = foo([
        ("A", "v01 (2003)"),
        ("B", "v02 (2010)"),
        ("A", "v01 (2001)"),
        ("B", "v01 (2008)"),
    ]);
    for book in &mut books[2..] {
        book.edition_key = "ja";
    }
    assert_eq!(names(&books), foos([2001, 2008, 2001, 2008]));
}

/// `A` and `B` repeat volume 2 under two years and both start in 2013. One
/// name for both tells nothing apart, and would only cut `C` off from them.
#[test]
fn runs_that_all_start_in_one_year_split_nothing() {
    let mut books = foo([
        ("A", "v01 (2013)"),
        ("A", "v02 (2014)"),
        ("B", "v01 (2013)"),
        ("B", "v02 (2013)"),
        ("C", "v03"),
    ]);
    assert_whole(&books);

    // Another key's runs are still its own, and take what lies beside them.
    books.extend(foo([("A", "v01 (2001)"), ("B", "v01 (2008)")]));
    for book in &mut books[5..] {
        book.edition_key = "ja";
    }
    let mut expected = foos([2001, 2001, 2008, 2008]);
    expected.push(None);
    expected.extend(foos([2001, 2008]));
    assert_eq!(names(&books), expected);
    assert_eq!(runs_of(&books).split()["Foo"], ["Foo (2001)", "Foo (2008)"]);
}

/// Their names cannot tell them from two copies of one run.
#[test]
fn two_runs_from_one_year_share_a_name() {
    let books = foo([
        ("A", "v01 (2013)"),
        ("B", "v01 (2019)"),
        ("C", "v01 (2019)"),
    ]);
    assert_eq!(names(&books), foos([2013, 2019, 2019]));
    assert_eq!(runs_of(&books).split()["Foo"], ["Foo (2013)", "Foo (2019)"]);
}

/// Two scans can read one library's roots in different orders. `C` and `D`
/// start in one year at one volume, so only their paths say which goes first.
#[test]
fn the_order_files_are_read_in_decides_nothing() {
    let tied = foo([
        ("A", "v01 (2009)"),
        ("B", "v01 (2010)"),
        ("C", "v02 (2019)"),
        ("D", "v02 (2019)"),
    ]);
    assert_eq!(names(&tied), foos([2009, 2010, 2010, 2009]));

    let books = [the_five_titles(), tied].concat();
    let reversed: Vec<Book> = books.iter().rev().cloned().collect();
    let mut backwards = names(&reversed);
    backwards.reverse();
    assert_eq!(backwards, names(&books));
    assert_eq!(runs_of(&reversed).split(), runs_of(&books).split());
}

/// X-Force's three runs, as the files of a directory each.
const X_FORCE: [(&str, &[&str]); 3] = [
    (
        "2002",
        &[
            "X-Force/X-Force v01 (2002).cbz",
            "X-Force/X-Force v02 (2003).cbz",
        ],
    ),
    (
        "2014",
        &[
            "X-Force/X-Force v01 (2014).cbz",
            "X-Force/X-Force v02 (2014).cbz",
            "X-Force/X-Force v03 (2015).cbz",
        ],
    ),
    (
        "2019",
        &[
            "X-Force/X-Force v01 (2019).cbz",
            "X-Force/X-Force v02 (2020).cbz",
        ],
    ),
];

/// `files` as archives in `tree`'s directory `name`, added to the library
/// `Comics` and walked, with the edition key `key` where one is given.
fn walked(
    conn: &Connection,
    tree: &Path,
    name: &str,
    files: &[&str],
    key: Option<&str>,
) -> scan::Root {
    archives(&tree.join(name), files, 2);
    shelved_in(conn, tree, name, &["Comics"], key)
}

/// [`X_FORCE`] under `tree`, a root to a run, walked and not derived.
fn x_force(conn: &Connection, tree: &Path) -> [scan::Root; 3] {
    X_FORCE.map(|(name, files)| walked(conn, tree, name, files, None))
}

fn derived(conn: &Connection) -> derive::DeriveReport {
    derive::derive(conn).expect("derives")
}

/// The files each series shows, by name: a member of any of its works, and no
/// spare.
fn shelf(conn: &Connection) -> BTreeMap<String, Vec<String>> {
    let shown: Vec<(String, String)> = conn
        .prepare(
            "SELECT s.sort_title, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
               JOIN series s ON s.id = w.series_id
              ORDER BY 1, w.volume, 2",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the members");
    let mut shelf: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for (series, path) in shown {
        shelf.entry(series).or_default().push(file_name(&path));
    }
    shelf
}

/// [`shelf`]'s answer, spelled out.
fn shelved<const N: usize>(expected: [(&str, &[&str]); N]) -> BTreeMap<String, Vec<String>> {
    expected
        .into_iter()
        .map(|(series, files)| {
            let files = files.iter().map(|file| (*file).to_owned()).collect();
            (series.to_owned(), files)
        })
        .collect()
}

/// [`X_FORCE`] with every book of each run shown in it.
fn every_run_shown() -> BTreeMap<String, Vec<String>> {
    X_FORCE
        .iter()
        .map(|(year, files)| {
            let files = files.iter().map(|file| file_name(file)).collect();
            (format!("X-Force ({year})"), files)
        })
        .collect()
}

/// [`every_run_shown`] with `book` in X-Force itself.
fn every_run_shown_but(book: &str) -> BTreeMap<String, Vec<String>> {
    let mut shelf = every_run_shown();
    for files in shelf.values_mut() {
        files.retain(|file| file != book);
    }
    shelf.insert("X-Force".to_owned(), vec![book.to_owned()]);
    shelf
}

fn works_and_spares(conn: &Connection) -> (i64, i64) {
    (
        scalar(conn, "SELECT count(*) FROM work"),
        scalar(conn, "SELECT count(*) FROM spare"),
    )
}

/// The `(root id, rel_path)` of every entry read as `series`.
fn paths_of(conn: &Connection, series: &str) -> Vec<(i64, String)> {
    derive::rel_paths_for_series(conn, series).expect("reads the paths")
}

/// The runs a derive of the store names its series by.
fn runs_of_the_store(conn: &Connection) -> Runs {
    let (engine, _) = rules::Engine::load(conn).expect("rules");
    let roots = scan::roots(conn).expect("lists");
    let paused = scan::paused(conn).expect("reads the pauses");
    derive::runs_of_store(conn, &engine, &roots, &paused).expect("reads the runs")
}

/// A literal `set_series` of X-Force for each file name `pattern` matches.
fn a_rule_files_in_x_force(conn: &Connection, pattern: &str) {
    a_rule_files(conn, pattern, "X-Force");
}

/// A literal `set_series` of `series` for each file name `pattern` matches.
fn a_rule_files(conn: &Connection, pattern: &str, series: &str) {
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (100, 'regex', ?1, 'name', ?2)",
        [pattern, series],
    )
    .expect("writes the rule");
}

/// The work showing the file `name` filed by hand in `series`.
fn an_admin_files(conn: &Connection, name: &str, series: &str) {
    conn.execute(
        "INSERT INTO series (sort_title)
         SELECT ?1 WHERE NOT EXISTS (SELECT 1 FROM series WHERE sort_title = ?1)",
        [series],
    )
    .expect("adds the series");
    let filed = conn
        .execute(
            "UPDATE work SET series_id_hand = s.id, series_id = s.id
               FROM (SELECT id FROM series WHERE sort_title = ?2) s
              WHERE work.id IN (SELECT e.work_id FROM edition e
                                  JOIN member m ON m.edition_id = e.id
                                 WHERE m.path LIKE '%/' || ?1)",
            [name, series],
        )
        .expect("files the work");
    assert_eq!(filed, 1, "the fixture: one work shows {name}");
}

/// Every work as `series: the files it shows`, with `, hiding` and its spares
/// where it has any. A work that lost its file shows as one with none.
fn books(conn: &Connection) -> Vec<String> {
    let files = |sql: &str, work: i64| -> String {
        let paths: Vec<String> = conn
            .prepare(sql)
            .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
            .expect("reads the files");
        let names: Vec<String> = paths.iter().map(|path| file_name(path)).collect();
        names.join(", ")
    };
    let works: Vec<(i64, Option<String>)> = conn
        .prepare(
            "SELECT w.id, s.sort_title FROM work w LEFT JOIN series s ON s.id = w.series_id
              ORDER BY s.sort_title, w.volume, w.id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the works");
    works
        .into_iter()
        .map(|(work, series)| {
            let shown = files(
                "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE e.work_id = ?1 ORDER BY 1",
                work,
            );
            let hidden = files(
                "SELECT c.path FROM spare c JOIN edition e ON e.id = c.edition_id
                  WHERE e.work_id = ?1 ORDER BY 1",
                work,
            );
            let series = series.unwrap_or_default();
            if hidden.is_empty() {
                format!("{series}: {shown}")
            } else {
                format!("{series}: {shown}, hiding {hidden}")
            }
        })
        .collect()
}

/// [`books`] after a derive, which two more leave as they are, writing
/// nothing.
fn settled(conn: &mut Connection) -> Vec<String> {
    derived(conn);
    let settled = books(conn);
    for _ in 0..2 {
        let (commits, _) = commits_during(conn, derived);
        assert_eq!(books(conn), settled);
        assert_eq!(commits, 0, "a derive with nothing to change");
    }
    settled
}

/// The directories here give years too, each older than its books: a run is
/// named by its files' own names.
#[test]
fn each_run_is_a_series_with_all_its_volumes_shown() {
    let tree = crate::tests::tempdir("runs-shown");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    walked(
        &conn,
        tree.path(),
        "Collected",
        &[
            "01. New Mutants (1991)/X-Force v01 (2002).cbz",
            "01. New Mutants (1991)/X-Force v02 (2003).cbz",
            "02. Marvel Now (2012)/X-Force v01 (2014).cbz",
            "02. Marvel Now (2012)/X-Force v02 (2014).cbz",
            "02. Marvel Now (2012)/X-Force v03 (2015).cbz",
            "03. Dawn of X (2012)/X-Force v01 (2019).cbz",
            "03. Dawn of X (2012)/X-Force v02 (2020).cbz",
        ],
        None,
    );

    let report = derived(&conn);

    assert_eq!(shelf(&conn), every_run_shown());
    assert_eq!(works_and_spares(&conn), (7, 0));
    assert_eq!(
        report.split_series,
        ["X-Force → X-Force (2002), X-Force (2014), X-Force (2019)"]
    );
    assert_eq!(
        runs_of_the_store(&conn).titles_read(),
        &every_run_shown().into_keys().collect(),
        "no entry reads the title alone"
    );
}

#[test]
fn numbered_runs_are_split_and_joined() {
    let tree = crate::tests::tempdir("runs-numbered");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    walked(
        &conn,
        tree.path(),
        "Collected",
        &[
            "10. Nora Winslade 2012-2014/01. Luminous Seven v01 - New Departure (2013).cbz",
            "10. Nora Winslade 2012-2014/02. Luminous Seven v02 - Road Trip (2013).cbz",
            "11. A New Harbor Dawns/01. Luminous Seven v01 - The Fall (2014).cbz",
            "11. A New Harbor Dawns/02. Luminous Seven v02 - Original Sin (2014).cbz",
        ],
        None,
    );

    derived(&conn);

    assert_eq!(
        shelf(&conn),
        shelved([
            (
                "Luminous Seven (2013)",
                &[
                    "01. Luminous Seven v01 - New Departure (2013).cbz",
                    "02. Luminous Seven v02 - Road Trip (2013).cbz",
                ]
            ),
            (
                "Luminous Seven (2014)",
                &[
                    "01. Luminous Seven v01 - The Fall (2014).cbz",
                    "02. Luminous Seven v02 - Original Sin (2014).cbz",
                ]
            ),
        ])
    );
}

#[test]
fn a_translation_and_a_japanese_edition_from_other_years_stay_one_work() {
    let tree = crate::tests::tempdir("runs-editions");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    walked(
        &conn,
        tree.path(),
        "ja",
        &["Foo/Foo v01 (2001).cbz"],
        Some("ja"),
    );
    walked(
        &conn,
        tree.path(),
        "en",
        &["Foo/Foo v01 (2003).cbz"],
        Some("en"),
    );

    let report = derived(&conn);

    assert_eq!(
        shelf(&conn),
        shelved([("Foo", &["Foo v01 (2003).cbz", "Foo v01 (2001).cbz"])])
    );
    assert_eq!(works_and_spares(&conn), (1, 0));
    assert_eq!(scalar(&conn, "SELECT count(DISTINCT key) FROM edition"), 2);
    assert!(report.split_series.is_empty(), "{:?}", report.split_series);
}

/// A directory with no key of its own files its books under the default, as
/// one keyed so does.
#[test]
fn a_keyed_directory_and_one_with_no_key_can_hold_one_titles_runs() {
    let tree = crate::tests::tempdir("runs-default-key");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    walked(&conn, tree.path(), "a", &["Foo/Foo v01 (2001).cbz"], None);
    walked(
        &conn,
        tree.path(),
        "b",
        &["Foo/Foo v01 (2003).cbz"],
        Some(derive::DEFAULT_EDITION_KEY),
    );

    derived(&conn);

    assert_eq!(
        shelf(&conn),
        shelved([
            ("Foo (2001)", &["Foo v01 (2001).cbz"]),
            ("Foo (2003)", &["Foo v01 (2003).cbz"]),
        ])
    );
}

/// Each is a book of its own beside v01 already, so it hides nothing: a range
/// is another work, and a chapter is no volume.
#[test]
fn a_range_or_a_chapter_beside_a_volume_splits_nothing() {
    for beside in ["Foo/Foo v01-03 (2014).cbz", "Foo/Foo v01 c001 (2014).cbz"] {
        let tree = crate::tests::tempdir("runs-no-clash");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        walked(&conn, tree.path(), "a", &["Foo/Foo v01 (2002).cbz"], None);
        walked(&conn, tree.path(), "b", &[beside], None);

        let report = derived(&conn);

        assert!(report.split_series.is_empty(), "{beside}");
        assert_eq!(shelf(&conn).into_keys().collect::<Vec<_>>(), ["Foo"]);
    }
}

/// What a volume speaks for is no book, so its name gives no run.
#[test]
fn a_file_inside_a_volume_splits_nothing() {
    let tree = crate::tests::tempdir("runs-inside-a-volume");
    write_pages(&tree.path().join("Comics/Foo/Foo v01 (2002)"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let inside = "Foo/Foo v01 (2002)/Extras/Foo v01 (1999).cbz";
    walked(&conn, tree.path(), "Comics", &[inside], None);

    let report = derived(&conn);

    assert_eq!(report.suppressed, 2, "the fixture: v01 speaks for both");
    assert!(report.split_series.is_empty(), "{:?}", report.split_series);
    assert_eq!(shelf(&conn), shelved([("Foo", &["Foo v01 (2002)"])]));
    let read = paths_of(&conn, "Foo");
    assert!(
        read.iter().any(|(_, path)| path == inside),
        "the readers of every row name it so too: {read:?}"
    );
}

#[test]
fn a_rule_that_names_the_series_holds_a_title_together() {
    let tree = crate::tests::tempdir("runs-rule-holds");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    a_rule_files_in_x_force(&conn, "^X-Force");
    x_force(&conn, tree.path());

    let report = derived(&conn);

    assert_eq!(shelf(&conn).into_keys().collect::<Vec<_>>(), ["X-Force"]);
    assert_eq!(
        works_and_spares(&conn),
        (3, 4),
        "one work to a volume, showing one of its books"
    );
    assert!(report.split_series.is_empty(), "{:?}", report.split_series);
}

#[test]
fn a_book_a_rule_files_keeps_its_series_beside_a_run() {
    let tree = crate::tests::tempdir("runs-rule-one-book");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    a_rule_files_in_x_force(&conn, r"\(2003\)");
    x_force(&conn, tree.path());

    derived(&conn);

    assert_eq!(shelf(&conn), every_run_shown_but("X-Force v02 (2003).cbz"));
}

/// The one volume the two directories share is a book an admin filed.
#[test]
fn a_book_an_admin_filed_splits_its_title_and_stays_where_it_was_filed() {
    let tree = crate::tests::tempdir("runs-hand-counts");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "a", &["Foo/Foo v01 (2002).cbz"], None);
    derived(&conn);
    an_admin_files(&conn, "Foo v01 (2002).cbz", "Foo");
    walked(
        &conn,
        tree.path(),
        "b",
        &["Foo/Foo v01 (2014).cbz", "Foo/Foo v02 (2014).cbz"],
        None,
    );

    assert_eq!(
        settled(&mut conn),
        [
            "Foo: Foo v01 (2002).cbz",
            "Foo (2014): Foo v01 (2014).cbz",
            "Foo (2014): Foo v02 (2014).cbz",
        ]
    );
    let report = derived(&conn);
    assert_eq!(report.split_series, ["Foo → Foo (2002), Foo (2014)"]);
}

/// Back under the title, the two would be one volume of it, and one of them
/// would hide the other.
#[test]
fn books_of_two_runs_filed_by_hand_stay_two_works() {
    let tree = crate::tests::tempdir("runs-hand-two-runs");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    x_force(&conn, tree.path());
    derived(&conn);
    an_admin_files(&conn, "X-Force v01 (2002).cbz", "First");
    an_admin_files(&conn, "X-Force v01 (2014).cbz", "Second");

    assert_eq!(
        settled(&mut conn),
        [
            "First: X-Force v01 (2002).cbz",
            "Second: X-Force v01 (2014).cbz",
            "X-Force (2002): X-Force v02 (2003).cbz",
            "X-Force (2014): X-Force v02 (2014).cbz",
            "X-Force (2014): X-Force v03 (2015).cbz",
            "X-Force (2019): X-Force v01 (2019).cbz",
            "X-Force (2019): X-Force v02 (2020).cbz",
        ]
    );
}

/// The filed book is the one volume that parts the two directories.
#[test]
fn a_book_filed_by_hand_takes_no_other_runs_book() {
    let tree = crate::tests::tempdir("runs-hand-one-of-two");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "a", &["Foo/Foo v01 (2002).cbz"], None);
    walked(&conn, tree.path(), "b", &["Foo/Foo v01 (2014).cbz"], None);
    derived(&conn);
    an_admin_files(&conn, "Foo v01 (2014).cbz", "Foo Reborn");

    assert_eq!(
        settled(&mut conn),
        [
            "Foo (2002): Foo v01 (2002).cbz",
            "Foo Reborn: Foo v01 (2014).cbz",
        ]
    );
}

#[test]
fn a_run_filed_whole_takes_no_other_runs_book() {
    let tree = crate::tests::tempdir("runs-hand-whole-run");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [first, (second, files), _] = X_FORCE;
    for (name, files) in [first, (second, files)] {
        walked(&conn, tree.path(), name, files, None);
    }
    derived(&conn);
    for book in files {
        an_admin_files(&conn, &file_name(book), "X-Force by Spurrier");
    }

    assert_eq!(
        settled(&mut conn),
        [
            "X-Force (2002): X-Force v01 (2002).cbz",
            "X-Force (2002): X-Force v02 (2003).cbz",
            "X-Force by Spurrier: X-Force v01 (2014).cbz",
            "X-Force by Spurrier: X-Force v02 (2014).cbz",
            "X-Force by Spurrier: X-Force v03 (2015).cbz",
        ]
    );
}

/// An undated directory keeps the title, so a filed book of the same number
/// read under the title would be a copy of its book.
#[test]
fn a_book_filed_by_hand_hides_no_undated_one() {
    let tree = crate::tests::tempdir("runs-hand-undated");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [first, second, _] = X_FORCE;
    for (name, files) in [first, second, ("undated", &["X-Force/X-Force v01.cbz"])] {
        walked(&conn, tree.path(), name, files, None);
    }
    derived(&conn);
    an_admin_files(&conn, "X-Force v01 (2014).cbz", "Second");

    assert_eq!(
        settled(&mut conn),
        [
            "Second: X-Force v01 (2014).cbz",
            "X-Force: X-Force v01.cbz",
            "X-Force (2002): X-Force v01 (2002).cbz",
            "X-Force (2002): X-Force v02 (2003).cbz",
            "X-Force (2014): X-Force v02 (2014).cbz",
            "X-Force (2014): X-Force v03 (2015).cbz",
        ]
    );
}

#[test]
fn a_book_filed_by_hand_keeps_its_second_copy() {
    let tree = crate::tests::tempdir("runs-hand-second-copy");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    archives(&tree.path().join("a"), &["Foo/Foo v01 (2002) (alt).cbz"], 3);
    walked(&conn, tree.path(), "a", &["Foo/Foo v01 (2002).cbz"], None);
    walked(&conn, tree.path(), "b", &["Foo/Foo v01 (2014).cbz"], None);
    walked(&conn, tree.path(), "c", &["Foo/Foo v01 (2019).cbz"], None);
    derived(&conn);
    an_admin_files(&conn, "Foo v01 (2002) (alt).cbz", "Foo Classic");

    assert_eq!(
        settled(&mut conn),
        [
            "Foo (2014): Foo v01 (2014).cbz",
            "Foo (2019): Foo v01 (2019).cbz",
            "Foo Classic: Foo v01 (2002) (alt).cbz, hiding Foo v01 (2002).cbz",
        ]
    );
}

/// With matching off a chapter joins the volume its name gives, by the series
/// both are read under.
#[test]
fn a_chapter_of_a_volume_filed_by_hand_joins_it() {
    let tree = crate::tests::tempdir("runs-hand-chapter");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, second, _] = x_force(&conn, tree.path());
    crate::libraries::set_match_by_content(&conn, second.libraries[0], false)
        .expect("switches matching off");
    derived(&conn);
    an_admin_files(&conn, "X-Force v02 (2014).cbz", "Second");
    archives(
        &tree.path().join("2014"),
        &["X-Force/X-Force v02 c013.cbz"],
        3,
    );
    scan::scan_root(&conn, &second).expect("walks it");

    assert_eq!(
        settled(&mut conn),
        [
            "Second: X-Force v02 (2014).cbz, hiding X-Force v02 c013.cbz",
            "X-Force (2002): X-Force v01 (2002).cbz",
            "X-Force (2002): X-Force v02 (2003).cbz",
            "X-Force (2014): X-Force v01 (2014).cbz",
            "X-Force (2014): X-Force v03 (2015).cbz",
            "X-Force (2019): X-Force v01 (2019).cbz",
            "X-Force (2019): X-Force v02 (2020).cbz",
        ]
    );
}

/// Its files read as any other's do, so the readers of names answer them under
/// their run.
#[test]
fn a_book_an_admin_filed_keeps_its_series_beside_a_run() {
    let tree = crate::tests::tempdir("runs-hand-named");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [(first, files), rest @ ..] = X_FORCE;
    let root = walked(&conn, tree.path(), first, files, None);
    derived(&conn);
    let book = "X-Force v02 (2003).cbz";
    an_admin_files(&conn, book, "X-Force");
    for (name, files) in rest {
        walked(&conn, tree.path(), name, files, None);
    }

    derived(&conn);

    assert_eq!(shelf(&conn), every_run_shown_but(book));
    assert_eq!(
        runs_of_the_store(&conn).titles_read(),
        &every_run_shown().into_keys().collect()
    );
    assert_eq!(paths_of(&conn, "X-Force"), []);
    assert_eq!(
        paths_of(&conn, "X-Force (2002)"),
        files
            .iter()
            .map(|path| (root.id, (*path).to_owned()))
            .collect::<Vec<_>>()
    );
}

/// The series names in the store after each early pass that wrote a volume.
struct SeriesAtEachPass<'c> {
    conn: &'c Connection,
    passes: RefCell<Vec<BTreeSet<String>>>,
}

impl Watch for SeriesAtEachPass<'_> {
    fn at(&self, _step: Step, _done: u64, _of: Option<u64>) {}

    fn cancelled(&self) -> bool {
        false
    }

    fn written(&self, _works: u64) {
        let series = self
            .conn
            .prepare("SELECT sort_title FROM series")
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .expect("reads the series");
        self.passes.borrow_mut().push(series);
    }
}

#[test]
fn early_passes_name_the_runs_the_full_derive_does() {
    let tree = crate::tests::tempdir("runs-early");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    x_force(&conn, tree.path());
    let watch = SeriesAtEachPass {
        conn: &conn,
        passes: RefCell::default(),
    };

    derive::derive_filling_at(
        &conn,
        derive::Documents::Reconcile,
        &[],
        &watch,
        &derive::Cadence {
            floor: Duration::ZERO,
            factor: 0,
            now: &Instant::now,
        },
    )
    .expect("derives");

    assert_eq!(shelf(&conn), every_run_shown());
    let passes = watch.passes.into_inner();
    let runs: BTreeSet<String> = every_run_shown().into_keys().collect();
    assert!(
        passes.iter().all(|series| series.is_subset(&runs)),
        "{passes:?}"
    );
    assert_eq!(passes.len(), 6, "a pass after each volume but the last");
}

#[test]
fn pausing_a_directory_changes_no_run() {
    let tree = crate::tests::tempdir("runs-paused");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [first, ..] = x_force(&conn, tree.path());
    derived(&conn);
    let works = |conn: &Connection| -> Vec<(i64, i64)> {
        conn.prepare("SELECT id, series_id FROM work ORDER BY id")
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .expect("reads the works")
    };
    let before = works(&conn);

    pause(&conn, &first);
    derived(&conn);

    assert_eq!(shelf(&conn), every_run_shown());
    assert_eq!(works(&conn), before);
}

/// The readers of every row name a paused directory's as its derive did: the
/// book added under the pause would make the run a year older, and no derive
/// reads it before a Scan.
#[test]
fn a_book_waiting_for_scan_names_no_run() {
    let tree = crate::tests::tempdir("runs-waiting");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [first, ..] = x_force(&conn, tree.path());
    derived(&conn);
    pause(&conn, &first);
    let waiting = "X-Force/X-Force v00 (2001).cbz";
    archives(&tree.path().join("2002"), &[waiting], 2);
    scan::scan_root(&conn, &first).expect("walks it");

    derived(&conn);

    assert_eq!(shelf(&conn), every_run_shown());
    let held = X_FORCE[0].1.iter().copied();
    assert_eq!(
        paths_of(&conn, "X-Force (2002)"),
        std::iter::once(waiting)
            .chain(held)
            .map(|path| (first.id, path.to_owned()))
            .collect::<Vec<_>>()
    );
}

/// Counted against a library as large whose titles never restart, since a
/// derive with nothing to change may still commit.
#[test]
fn a_second_derive_writes_nothing() {
    let second = |names: [&str; 3]| {
        let tree = crate::tests::tempdir("runs-second-derive");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        for ((directory, files), name) in X_FORCE.into_iter().zip(names) {
            let files: Vec<String> = files.iter().map(|f| f.replace("X-Force", name)).collect();
            let files: Vec<&str> = files.iter().map(String::as_str).collect();
            walked(&conn, tree.path(), directory, &files, None);
        }
        let first = derived(&conn);
        assert_eq!((first.series, first.works), (3, 7), "the fixture");
        let (commits, report) = commits_during(&mut conn, derived);
        (commits, report.split_series.len())
    };

    let (whole, split) = (second(["Bar", "Baz", "Foo"]), second(["X-Force"; 3]));

    assert_eq!((whole.1, split.1), (0, 1), "the fixture: one splits");
    assert_eq!(split.0, whole.0);
}

#[test]
fn loose_chapters_and_paths_agree_with_the_derive() {
    let tree = crate::tests::tempdir("runs-readers");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [_, second, _] = x_force(&conn, tree.path());
    derived(&conn);

    let asked = BTreeSet::from(["X-Force", "X-Force (2014)"]);
    let paths = derive::rel_paths_by_series(&conn, &asked).expect("reads the paths");
    let files = X_FORCE[1].1.iter();
    assert_eq!(
        paths,
        BTreeMap::from([
            ("X-Force".to_owned(), vec![]),
            (
                "X-Force (2014)".to_owned(),
                files.map(|path| (second.id, (*path).to_owned())).collect()
            ),
        ])
    );

    let chapter = "X-Force c012.cbz";
    archives(&tree.path().join("2014/X-Force"), &[chapter], 2);
    scan::scan_root(&conn, &second).expect("walks it");
    let loose: Vec<_> = derive::loose_chapters(&conn)
        .expect("reads the loose chapters")
        .into_iter()
        .map(|loose| (loose.rel_path, loose.series))
        .collect();
    assert_eq!(
        loose,
        [(
            format!("X-Force/{chapter}"),
            Some("X-Force (2014)".to_owned())
        )]
    );
    derived(&conn);
    assert_eq!(entry_of(&conn, "X-Force (2014)"), [chapter]);
}

#[test]
fn a_preview_names_the_runs_a_scan_would() {
    let tree = crate::tests::tempdir("runs-preview");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [_, second, _] = x_force(&conn, tree.path());
    derived(&conn);
    let mut proposed = rules::read(&conn).expect("reads the rules").0;
    proposed.push(rules::Rule {
        root_id: Some(second.id),
        pattern: r"\.cbz$".to_owned(),
        set_series: None,
        set_language: Some("en".to_owned()),
        ..crate::tests::a_rule_setting_series("")
    });

    let edited = proposed.len() - 1;
    let (impact, table) =
        preview::preview_with_rows(&conn, &proposed, Some(edited), 50).expect("previews");

    let series = |placed: &Option<preview::Placement>| placed.clone().and_then(|at| at.series);
    let named: Vec<_> = table
        .rows
        .iter()
        .filter(|row| row.matched)
        .map(|row| (series(&row.before), series(&row.after)))
        .collect();
    let run = Some("X-Force (2014)".to_owned());
    assert_eq!(named, vec![(run.clone(), run); 3]);
    assert_eq!((impact.series_after, impact.works_rehomed), (3, 0));
}

/// X-Force as one series of five books: two of 2002 in the root `a`, and
/// three of 2014 going on from them in `b`, where [`first_of_2014`] parts them.
fn x_force_whole(conn: &Connection, tree: &Path) -> [scan::Root; 2] {
    let files: [(&str, &[&str]); 2] = [
        (
            "a",
            &[
                "X-Force/X-Force v01 (2002).cbz",
                "X-Force/X-Force v02 (2003).cbz",
            ],
        ),
        (
            "b",
            &[
                "X-Force/X-Force v03 (2014).cbz",
                "X-Force/X-Force v04 (2014).cbz",
                "X-Force/X-Force v05 (2015).cbz",
            ],
        ),
    ];
    let roots = files.map(|(name, files)| walked(conn, tree, name, files, None));
    derived(conn);
    assert_eq!(
        rows(conn),
        named(&[(1, "X-Force")]),
        "the fixture: one series"
    );
    roots
}

const FIRST_OF_2014: &str = "X-Force/X-Force v01 (2014).cbz";

/// `files` added to `root`'s directory, and the root walked.
fn added(conn: &Connection, root: &scan::Root, files: &[&str]) {
    archives(&root.path, files, 2);
    scan::scan_root(conn, root).expect("walks it");
}

/// `files` taken out of `root`'s directory, and the root walked.
fn taken(conn: &Connection, root: &scan::Root, files: &[&str]) {
    for file in files {
        std::fs::remove_file(root.path.join(file)).expect("removes the file");
    }
    scan::scan_root(conn, root).expect("walks it");
}

/// Every series row, by id.
fn rows(conn: &Connection) -> Vec<(i64, String)> {
    conn.prepare("SELECT id, sort_title FROM series ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the series")
}

/// [`rows`]' answer, spelled out.
fn named(expected: &[(i64, &str)]) -> Vec<(i64, String)> {
    expected
        .iter()
        .map(|&(id, name)| (id, name.to_owned()))
        .collect()
}

/// The titles of the series `id`, each with whether a person typed it.
fn titles(conn: &Connection, id: i64) -> Vec<(String, bool)> {
    conn.prepare("SELECT title, hand FROM series_title WHERE series_id = ?1 ORDER BY hand, title")
        .and_then(|mut stmt| {
            stmt.query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the titles")
}

/// What each hand placement names.
fn placements(conn: &Connection) -> Vec<(String, f64)> {
    conn.prepare("SELECT series_title, volume FROM chapter_placement ORDER BY 1, 2")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the placements")
}

fn sql(conn: &Connection, batch: &str) {
    conn.execute_batch(batch)
        .unwrap_or_else(|e| panic!("{batch}: {e}"));
}

/// The search index of the titles holds what the table does.
fn assert_titles_are_indexed(conn: &Connection) {
    sql(
        conn,
        "INSERT INTO series_fts (series_fts, rank) VALUES ('integrity-check', 1)",
    );
}

#[test]
fn a_lone_run_keeps_its_row_when_a_second_arrives() {
    let tree = crate::tests::tempdir("carry-lone-run");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    sql(
        &conn,
        "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = 1;
         INSERT INTO tag (id, name) VALUES (1, 'mutants');
         INSERT INTO series_tag (series_id, tag_id) VALUES (1, 1);
         INSERT INTO series_title (series_id, title, hand) VALUES (1, 'The Black Vault', 1);",
    );
    walked(&conn, tree.path(), first, of_2002, None);

    settled(&mut conn);

    let mut runs = every_run_shown();
    runs.remove("X-Force (2019)");
    assert_eq!(shelf(&conn), runs);
    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")])
    );
    assert_eq!(
        titles(&conn, 1),
        [
            ("X-Force (2014)".to_owned(), false),
            ("The Black Vault".to_owned(), true)
        ]
    );
    assert_titles_are_indexed(&conn);
    let kept = scalar(
        &conn,
        "SELECT count(*) FROM series s JOIN series_tag t ON t.series_id = s.id
          WHERE s.id = 1 AND s.custom_cover_sha256 = 'cover'",
    );
    assert_eq!(kept, 1, "the cover and the tag");
}

#[test]
fn the_row_goes_to_the_run_with_most_of_its_books() {
    let run_of_the_row = |without: &[&str]| {
        let tree = crate::tests::tempdir("carry-most");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [_, later] = x_force_whole(&conn, tree.path());
        for file in without {
            sql(
                &conn,
                &format!(
                    "DELETE FROM work WHERE id IN (SELECT e.work_id FROM edition e
                       JOIN member m ON m.edition_id = e.id WHERE m.path LIKE '%/{file}')"
                ),
            );
        }
        added(&conn, &later, &[FIRST_OF_2014]);
        settled(&mut conn);
        rows(&conn)
    };

    assert_eq!(
        run_of_the_row(&[]),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")]),
        "two books of 2002 and three of 2014"
    );
    assert_eq!(
        run_of_the_row(&["X-Force v05 (2015).cbz"]),
        named(&[(1, "X-Force (2002)"), (2, "X-Force (2014)")]),
        "two books of each"
    );
}

/// The two books of 2002 are in the root `2002` and, copied, in the one above
/// it, whose path theirs begins with too.
#[test]
fn a_book_two_roots_hold_is_counted_once() {
    let tree = crate::tests::tempdir("carry-two-roots");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v02 (2003).cbz",
    ];
    walked(&conn, tree.path(), "all/2002", &early, None);
    derived(&conn);
    let all = tree.path().join("all");
    std::fs::create_dir_all(all.join("again/X-Force")).expect("makes the directory");
    for file in early {
        std::fs::copy(all.join("2002").join(file), all.join("again").join(file)).expect("copies");
    }
    shelved_in(&conn, tree.path(), "all", &["Everything"], None);
    let later = walked(
        &conn,
        tree.path(),
        "2014",
        &[
            "X-Force/X-Force v03 (2014).cbz",
            "X-Force/X-Force v04 (2014).cbz",
            "X-Force/X-Force v05 (2015).cbz",
        ],
        None,
    );
    derived(&conn);
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM member_root"),
        7,
        "the fixture: two books in two roots"
    );
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")])
    );
}

#[test]
fn a_book_of_many_files_is_counted_once() {
    let tree = crate::tests::tempdir("carry-chapters");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let chapters = [11, 12, 13, 14].map(|n| format!("X-Force/X-Force c0{n}.cbz"));
    added(&conn, &early, &chapters.each_ref().map(String::as_str));
    added(&conn, &later, &["X-Force/X-Force v06 (2015).cbz"]);
    derived(&conn);
    let books = "SELECT count(*) FROM work WHERE series_id = 1";
    assert_eq!(
        scalar(&conn, books),
        7,
        "the fixture: 2002's chapters are one"
    );
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0], (1, "X-Force (2014)".to_owned()));
}

/// Both books are read in the 2002 directory's edition, and hold a
/// translation of 2014's too.
#[test]
fn a_book_counts_by_the_edition_it_is_read_in() {
    let tree = crate::tests::tempdir("carry-hub");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let of_2002 = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v02 (2003).cbz",
    ];
    let of_2014 = [
        "X-Force/X-Force v01 (2014).cbz",
        "X-Force/X-Force v02 (2015).cbz",
    ];
    walked(&conn, tree.path(), "a", &of_2002, Some("ja"));
    derived(&conn);
    walked(&conn, tree.path(), "b", &of_2014, Some("en"));
    derived(&conn);
    let read_in = "SELECT count(*) FROM work w WHERE w.hub = 'ja' AND 'en' =
                     (SELECT key FROM edition WHERE work_id = w.id ORDER BY id LIMIT 1)";
    assert_eq!(
        scalar(&conn, read_in),
        2,
        "the fixture: the translation first"
    );
    walked(&conn, tree.path(), "c", &of_2014[..1], Some("ja"));

    settled(&mut conn);

    assert_eq!(rows(&conn)[0], (1, "X-Force (2002)".to_owned()));
}

/// The one book of 2014 is a new file by the scan that parts it from 2002's,
/// so no work holds the path that is read, and only its directory says whose
/// row it is.
#[test]
fn a_book_whose_file_was_replaced_counts_by_its_directory() {
    let tree = crate::tests::tempdir("carry-replaced");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let was = "X-Force/X-Force v01 (2014).cbz";
    let root = walked(&conn, tree.path(), "b", &[was], None);
    derived(&conn);
    std::fs::remove_file(root.path.join(was)).expect("removes the file");
    added(&conn, &root, &["X-Force/X-Force v01 - Again (2014).cbz"]);
    walked(
        &conn,
        tree.path(),
        "a",
        &["X-Force/X-Force v01 (2002).cbz"],
        None,
    );

    derived(&conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")])
    );
}

/// Its one book is there by a rule, which puts it in no run.
#[test]
fn a_row_with_no_book_in_a_run_keeps_its_name() {
    let tree = crate::tests::tempdir("carry-no-book");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    a_rule_files_in_x_force(&conn, "v09");
    let by_rule = "X-Force/X-Force v09 (2004).cbz";
    walked(&conn, tree.path(), "special", &[by_rule], None);
    derived(&conn);
    x_force(&conn, tree.path());

    settled(&mut conn);

    let mut runs = every_run_shown();
    runs.insert("X-Force".to_owned(), vec![file_name(by_rule)]);
    assert_eq!(shelf(&conn), runs);
    assert_eq!(rows(&conn)[0], (1, "X-Force".to_owned()));
}

/// 2002 leaves the row its books were in behind, empty, so on its return one
/// run has a row and the other's is under the plain title.
#[test]
fn a_run_that_returns_gives_the_other_its_name_again() {
    let tree = crate::tests::tempdir("carry-returns");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    let gone = walked(&conn, tree.path(), first, of_2002, None);
    walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    scan::remove_root(&conn, gone.id).expect("removes 2002");
    let whole = named(&[(1, "X-Force (2002)"), (2, "X-Force")]);
    assert_eq!(rows(&conn), whole, "the fixture");
    sql(
        &conn,
        "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = 2",
    );

    shelved_in(&conn, tree.path(), first, &["Comics"], None);
    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2002)"), (2, "X-Force (2014)")])
    );
    let covered = "SELECT id FROM series WHERE custom_cover_sha256 = 'cover'";
    assert_eq!(scalar(&conn, covered), 2);
    assert_eq!(shelf(&conn)["X-Force (2014)"].len(), 3);
}

#[test]
fn a_directory_named_like_another_run_holds_no_row_back() {
    let tree = crate::tests::tempdir("carry-named-before");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, (second, of_2014), (third, of_2019)] = X_FORCE;
    walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    let before = ["X-Force (2019)/X-Force (2019) v05.cbz"];
    walked(&conn, tree.path(), "before", &before, None);
    derived(&conn);
    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force"), (2, "X-Force (2019)")]),
        "the fixture: a row named like the run to come"
    );
    walked(&conn, tree.path(), third, of_2019, None);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2019)")])
    );
    assert_eq!(shelf(&conn)["X-Force (2014)"].len(), 3);
}

/// The undated books are in a directory of their own, which is in no run.
#[test]
fn a_row_most_of_whose_books_are_in_no_run_keeps_its_name() {
    let of_2014 = [
        "X-Force/X-Force v01 (2014).cbz",
        "X-Force/X-Force v02 (2014).cbz",
        "X-Force/X-Force v03 (2015).cbz",
    ];
    let undated = [
        "X-Force/X-Force v11.cbz",
        "X-Force/X-Force v12.cbz",
        "X-Force/X-Force v13.cbz",
    ];
    for (still, dated, stays) in [(3, 1, true), (2, 2, false), (1, 3, false)] {
        let tree = crate::tests::tempdir("carry-undated");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        walked(&conn, tree.path(), "undated", &undated[..still], None);
        walked(&conn, tree.path(), "2014", &of_2014[..dated], None);
        derived(&conn);
        assert_eq!(rows(&conn), named(&[(1, "X-Force")]), "the fixture");
        let of_2002 = ["X-Force/X-Force v01 (2002).cbz"];
        walked(&conn, tree.path(), "2002", &of_2002, None);

        settled(&mut conn);

        let first = if stays { "X-Force" } else { "X-Force (2014)" };
        let case = format!("{still} undated, {dated} of 2014");
        assert_eq!(rows(&conn)[0], (1, first.to_owned()), "{case}");
        assert_eq!(rows(&conn).len(), 3, "{case}");
        assert_eq!(shelf(&conn)["X-Force"].len(), still, "{case}");
        assert_eq!(shelf(&conn)["X-Force (2014)"].len(), dated, "{case}");
    }
}

/// Its books are all of 2014, a run that has a row by a directory's own name.
#[test]
fn a_row_whose_run_already_has_one_keeps_its_name() {
    let tree = crate::tests::tempdir("carry-run-has-one");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    let before = ["X-Force (2014)/X-Force (2014) v09.cbz"];
    walked(&conn, tree.path(), "before", &before, None);
    derived(&conn);
    walked(&conn, tree.path(), first, of_2002, None);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force"), (2, "X-Force (2014)"), (3, "X-Force (2002)")])
    );
    assert_eq!(shelf(&conn)["X-Force (2014)"].len(), 4);
}

/// Most of the row's books are of 2014, whose own row was left behind when
/// the title was whole.
#[test]
fn a_row_goes_back_to_the_smaller_run_each_time_a_title_splits() {
    let tree = crate::tests::tempdir("carry-rounds");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let of_2002 = ["X-Force/X-Force v01 (2002).cbz"];
    walked(&conn, tree.path(), "2002", &of_2002, None);
    let [_, (second, of_2014), _] = X_FORCE;
    let later = walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    sql(
        &conn,
        "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = 1",
    );
    let split = named(&[(1, "X-Force (2002)"), (2, "X-Force (2014)")]);
    assert_eq!(rows(&conn), split, "the fixture");

    for round in 1..=3 {
        taken(&conn, &later, &[FIRST_OF_2014]);
        settled(&mut conn);
        let whole = named(&[(1, "X-Force"), (2, "X-Force (2014)")]);
        assert_eq!(rows(&conn), whole, "round {round}");

        added(&conn, &later, &[FIRST_OF_2014]);
        settled(&mut conn);
        assert_eq!(rows(&conn), split, "round {round}");
        assert_eq!(shelf(&conn)["X-Force (2002)"], [file_name(of_2002[0])]);
    }
}

/// 2014's run becomes 2013's by an undated book of the title's row, which holds
/// that one of the run and 2014's row three. The title's row holds as well:
/// nothing, two books that become 2002's, which has a row, and one that starts
/// a run of its own, which has none.
#[test]
fn a_row_gives_way_to_one_with_more_of_the_runs_books() {
    type Beside<'f> = (&'f [&'f str], &'f str, &'f str);
    let beside: [Beside<'_>; 3] = [
        (&[], "", "X-Force"),
        (
            &["X-Force/X-Force v05.cbz", "X-Force/X-Force v06.cbz"],
            "X-Force/X-Force v05 (2003).cbz",
            "X-Force",
        ),
        (
            &["X-Force/X-Force v01.cbz"],
            "X-Force/X-Force v01 (2019).cbz",
            "X-Force (2019)",
        ),
    ];
    for (undated, dated, becomes) in beside {
        let tree = crate::tests::tempdir("carry-gives-way");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let of_2002 = ["X-Force/X-Force v01 (2002).cbz"];
        walked(&conn, tree.path(), "2002", &of_2002, None);
        let [_, (second, of_2014), _] = X_FORCE;
        walked(&conn, tree.path(), second, of_2014, None);
        let first = ["X-Force/X-Force v00.cbz"];
        let before = walked(&conn, tree.path(), "before", &first, None);
        let others = walked(&conn, tree.path(), "others", undated, None);
        derived(&conn);
        sql(
            &conn,
            "UPDATE series SET custom_cover_sha256 = 'cover' WHERE sort_title = 'X-Force (2014)'",
        );
        let mut expected = rows(&conn);
        assert_eq!(shelf(&conn)["X-Force"].len(), 1 + undated.len());
        let renamed = |root: &scan::Root, from: &str, to: &str| {
            std::fs::rename(root.path.join(from), root.path.join(to)).expect("renames the file");
            scan::scan_root(&conn, root).expect("walks it");
        };
        renamed(&before, first[0], "X-Force/X-Force v00 (2013).cbz");
        if let Some(from) = undated.first() {
            renamed(&others, from, dated);
        }

        settled(&mut conn);

        for (_, name) in &mut expected {
            match name.as_str() {
                "X-Force" => becomes.clone_into(name),
                "X-Force (2014)" => "X-Force (2013)".clone_into(name),
                _ => {}
            }
        }
        assert_eq!(rows(&conn), expected, "beside {undated:?}");
        assert_eq!(covered(&conn), "X-Force (2013)", "beside {undated:?}");
        assert_eq!(shelf(&conn)["X-Force (2013)"].len(), 4);
    }
}

/// One book each, of the run that starts in 2013.
#[test]
fn a_row_gives_way_to_none_with_as_many_books() {
    let tree = crate::tests::tempdir("carry-as-many");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let of_2002 = ["X-Force/X-Force v01 (2002).cbz"];
    walked(&conn, tree.path(), "2002", &of_2002, None);
    walked(&conn, tree.path(), "2014", &[FIRST_OF_2014], None);
    let first = ["X-Force/X-Force v00.cbz"];
    let before = walked(&conn, tree.path(), "before", &first, None);
    derived(&conn);
    let mut expected = rows(&conn);
    assert_eq!(expected[0], (1, "X-Force".to_owned()), "the fixture");
    let to = before.path.join("X-Force/X-Force v00 (2013).cbz");
    std::fs::rename(before.path.join(first[0]), to).expect("renames the file");
    scan::scan_root(&conn, &before).expect("walks it");

    settled(&mut conn);

    "X-Force (2013)".clone_into(&mut expected[0].1);
    assert_eq!(rows(&conn), expected);
}

/// The name of the series that has the custom cover.
fn covered(conn: &Connection) -> String {
    let named = "SELECT sort_title FROM series WHERE custom_cover_sha256 = 'cover'";
    conn.query_row(named, [], |r| r.get(0))
        .expect("one series has the cover")
}

/// The row shows one book of 2002 and two of 2014.
#[test]
fn a_missing_book_gives_its_run_no_row() {
    let tree = crate::tests::tempdir("carry-missing");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let of_2002 = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v02 (2003).cbz",
        "X-Force/X-Force v03 (2003).cbz",
    ];
    let of_2014 = [
        "X-Force/X-Force v04 (2014).cbz",
        "X-Force/X-Force v05 (2014).cbz",
    ];
    let early = walked(&conn, tree.path(), "a", &of_2002, None);
    let later = walked(&conn, tree.path(), "b", &of_2014, None);
    derived(&conn);
    taken(&conn, &early, &of_2002[1..]);
    derived(&conn);
    let missing = "SELECT count(*) FROM work WHERE missing_since IS NOT NULL";
    assert_eq!(scalar(&conn, missing), 2, "the fixture");
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")])
    );
}

/// Every book of 2014 went, and is back in the scan that adds 2002, still
/// marked missing.
#[test]
fn a_lone_run_whose_books_return_keeps_its_row() {
    let tree = crate::tests::tempdir("carry-return");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    let root = walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    sql(
        &conn,
        "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = 1",
    );
    taken(&conn, &root, of_2014);
    derived(&conn);
    let missing = "SELECT count(*) FROM work WHERE missing_since IS NOT NULL";
    assert_eq!(scalar(&conn, missing), 3, "the fixture");
    added(&conn, &root, of_2014);
    walked(&conn, tree.path(), first, of_2002, None);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")])
    );
    assert_eq!(covered(&conn), "X-Force (2014)");
    assert_eq!(scalar(&conn, missing), 0);
}

/// The plain title's row is left with three undated books and one of 2014,
/// every one missing, when 2014 becomes 2013.
#[test]
fn a_row_of_missing_books_takes_no_runs_name() {
    let tree = crate::tests::tempdir("carry-all-missing");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let undated = [
        "X-Force/X-Force v11.cbz",
        "X-Force/X-Force v12.cbz",
        "X-Force/X-Force v13.cbz",
    ];
    let of_2014 = [
        "X-Force/X-Force v05 (2014).cbz",
        "X-Force/X-Force v06 (2014).cbz",
    ];
    let plain = walked(&conn, tree.path(), "undated", &undated, None);
    let later = walked(&conn, tree.path(), "2014", &of_2014, None);
    derived(&conn);
    taken(&conn, &later, &of_2014[1..]);
    derived(&conn);
    let of_2002 = ["X-Force/X-Force v05 (2002).cbz"];
    walked(&conn, tree.path(), "2002", &of_2002, None);
    derived(&conn);
    taken(&conn, &plain, &undated);
    derived(&conn);
    sql(
        &conn,
        "UPDATE series SET custom_cover_sha256 = 'cover' WHERE sort_title = 'X-Force (2014)'",
    );
    let before = rows(&conn);
    assert_eq!(before[0], (1, "X-Force".to_owned()), "the fixture");
    assert_eq!(covered(&conn), "X-Force (2014)", "the fixture");
    added(&conn, &later, &["X-Force/X-Force v00 (2013).cbz"]);

    settled(&mut conn);

    assert_eq!(covered(&conn), "X-Force (2013)");
    assert_eq!(rows(&conn).len(), before.len());
    assert_eq!(rows(&conn)[0], before[0]);
}

/// Two rows of one name are no error to the store, and a derive files under
/// the older.
#[test]
fn of_two_rows_of_one_name_the_older_is_renamed() {
    let tree = crate::tests::tempdir("carry-twins");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, later] = x_force_whole(&conn, tree.path());
    sql(&conn, "INSERT INTO series (sort_title) VALUES ('X-Force')");
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force"), (3, "X-Force (2002)")])
    );
}

#[test]
fn a_name_a_person_already_typed_is_no_obstacle() {
    let tree = crate::tests::tempdir("carry-typed");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, later] = x_force_whole(&conn, tree.path());
    sql(
        &conn,
        "INSERT INTO series_title (series_id, title, hand) VALUES (1, 'X-Force (2014)', 1)",
    );
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")])
    );
    assert_eq!(titles(&conn, 1), [("X-Force (2014)".to_owned(), true)]);
    assert_titles_are_indexed(&conn);
}

#[test]
fn a_title_a_person_typed_keeps_its_text() {
    let tree = crate::tests::tempdir("carry-hand-title");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, later] = x_force_whole(&conn, tree.path());
    sql(
        &conn,
        "UPDATE series_title SET hand = 1 WHERE series_id = 1",
    );
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0], (1, "X-Force (2014)".to_owned()));
    assert_eq!(titles(&conn, 1), [("X-Force".to_owned(), true)]);
}

/// Every library document in the directories of `roots`, by path.
fn documents(roots: &[scan::Root]) -> BTreeMap<std::path::PathBuf, String> {
    let dirs = roots.iter().map(|root| root.path.join(".taiyaku"));
    dirs.filter_map(|dir| std::fs::read_dir(dir).ok())
        .flatten()
        .map(|entry| entry.expect("reads the directory").path())
        .map(|path| {
            let text = std::fs::read_to_string(&path).expect("reads the document");
            (path, text)
        })
        .collect()
}

/// The titles a person typed are in each book's document, the plain one among
/// them, and a document names its series by title.
#[test]
fn a_document_naming_the_title_undoes_no_rename() {
    let tree = crate::tests::tempdir("carry-documents");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let roots = x_force_whole(&conn, tree.path());
    sql(&conn, "UPDATE root SET keeps_documents = 1");
    let typed = ["X-Force", "The Black Vault"].map(|title| crate::librarydoc::SeriesTitle {
        title: title.to_owned(),
        kind: crate::librarydoc::TitleKind::English,
        primary: title == "X-Force",
    });
    crate::librarydoc::set_series_titles(&conn, 1, &typed).expect("types the titles");
    for work in 1..=5 {
        crate::hand::save(&conn, work).expect("saves the document");
    }
    let written = documents(&roots);
    assert_eq!(written.len(), 5, "the fixture");
    assert!(written.values().all(|text| text.contains("\"X-Force\"")));
    settled(&mut conn);

    type Step = fn(&Connection, &scan::Root);
    let steps: [(Step, [&str; 2]); 2] = [
        (
            |conn, later| added(conn, later, &[FIRST_OF_2014]),
            ["X-Force (2014)", "X-Force (2002)"],
        ),
        (
            |conn, later| taken(conn, later, &[FIRST_OF_2014]),
            ["X-Force", "X-Force (2002)"],
        ),
    ];
    for (step, [first, second]) in steps {
        step(&conn, &roots[1]);
        settled(&mut conn);
        assert_eq!(rows(&conn), named(&[(1, first), (2, second)]));
        let hand = [("The Black Vault", true), ("X-Force", true)];
        let kept = titles(&conn, 1).into_iter().filter(|(_, hand)| *hand);
        assert_eq!(
            kept.collect::<Vec<_>>(),
            hand.map(|(title, hand)| (title.to_owned(), hand))
        );
        assert_eq!(documents(&roots), written);
    }
}

#[test]
fn a_run_that_goes_gives_the_plain_name_back() {
    let tree = crate::tests::tempdir("carry-back");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    let gone = walked(&conn, tree.path(), first, of_2002, None);
    walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    let both = named(&[(1, "X-Force (2002)"), (2, "X-Force (2014)")]);
    assert_eq!(rows(&conn), both, "the fixture");
    sql(
        &conn,
        "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = 1",
    );

    scan::remove_root(&conn, gone.id).expect("removes 2002");
    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, "X-Force (2002)"), (2, "X-Force")]));
    assert_eq!(titles(&conn, 2), [("X-Force".to_owned(), false)]);
    assert_eq!(shelf(&conn).into_keys().collect::<Vec<_>>(), ["X-Force"]);
}

/// Every edit there is, each on the row of the smaller run.
#[test]
fn a_row_with_edits_takes_the_plain_name_first() {
    let edits = [
        "",
        "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = 2",
        "UPDATE series SET cover_work_id = 3 WHERE id = 2",
        "UPDATE series SET reading_hand = 'ltr' WHERE id = 2",
        "INSERT INTO series_title (series_id, title, hand) VALUES (2, 'The Black Vault', 1)",
        "INSERT INTO user (id, name, password_hash) VALUES (7, 'reader', 'hash');
         INSERT INTO reading_direction_series (user_id, target_id, direction, revision)
         VALUES (7, 2, 'ltr', 1)",
        "INSERT INTO tag (id, name) VALUES (1, 'mutants');
         INSERT INTO series_tag (series_id, tag_id) VALUES (2, 1)",
        "INSERT INTO collection (id, name) VALUES (1, 'Mutants');
         INSERT INTO collection_item (collection_id, ordinal, series_id) VALUES (1, 0, 2)",
        "INSERT INTO external_id (series_id, provider, external_id) VALUES (2, 'mal', '1')",
        "INSERT INTO person (id, name) VALUES (1, 'Someone');
         INSERT INTO credit (person_id, role, series_id) VALUES (1, 'author', 2)",
    ];
    for edit in edits {
        let tree = crate::tests::tempdir("carry-edited");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [_, later, _] = {
            let [(first, of_2002), (second, of_2014), _] = X_FORCE;
            [
                walked(&conn, tree.path(), first, of_2002, None),
                walked(&conn, tree.path(), second, of_2014, None),
                walked(&conn, tree.path(), "none", &[], None),
            ]
        };
        derived(&conn);
        assert_eq!(
            rows(&conn),
            named(&[(1, "X-Force (2002)"), (2, "X-Force (2014)")]),
            "the fixture"
        );
        sql(&conn, edit);
        taken(
            &conn,
            &later,
            &[
                "X-Force/X-Force v01 (2014).cbz",
                "X-Force/X-Force v02 (2014).cbz",
            ],
        );

        settled(&mut conn);

        let expected = if edit.is_empty() {
            named(&[(1, "X-Force"), (2, "X-Force (2014)")])
        } else {
            named(&[(1, "X-Force (2002)"), (2, "X-Force")])
        };
        assert_eq!(rows(&conn), expected, "after: {edit}");
    }
}

#[test]
fn the_row_with_most_books_takes_the_plain_name() {
    let tree = crate::tests::tempdir("carry-most-back");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    let early = walked(&conn, tree.path(), first, of_2002, None);
    let late = walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    taken(&conn, &early, &["X-Force/X-Force v02 (2003).cbz"]);
    taken(&conn, &late, &["X-Force/X-Force v01 (2014).cbz"]);

    settled(&mut conn);

    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2002)"), (2, "X-Force")]),
        "one book of 2002 and two of 2014"
    );
}

/// The older row has the later name, and the two a book each that the scan
/// left where it was.
#[test]
fn of_rows_alike_the_oldest_takes_the_plain_name() {
    let tree = crate::tests::tempdir("carry-alike");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let late = walked(
        &conn,
        tree.path(),
        "b",
        &[
            "X-Force/X-Force v01 (2014).cbz",
            "X-Force/X-Force v02 (2014).cbz",
        ],
        None,
    );
    derived(&conn);
    walked(
        &conn,
        tree.path(),
        "a",
        &["X-Force/X-Force v01 (2002).cbz"],
        None,
    );
    derived(&conn);
    assert_eq!(
        rows(&conn),
        named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")]),
        "the fixture: the older row has the later name"
    );
    let renumbered = |file: &str| late.path.join("X-Force").join(file);
    std::fs::rename(
        renumbered("X-Force v01 (2014).cbz"),
        renumbered("X-Force v03 (2014).cbz"),
    )
    .expect("renames the file");
    scan::scan_root(&conn, &late).expect("walks it");

    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, "X-Force"), (2, "X-Force (2002)")]));
}

#[test]
fn an_earlier_year_renames_a_run_in_place() {
    let tree = crate::tests::tempdir("carry-earlier-year");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, second, _] = x_force(&conn, tree.path());
    derived(&conn);
    let before = named(&[
        (1, "X-Force (2002)"),
        (2, "X-Force (2014)"),
        (3, "X-Force (2019)"),
    ]);
    assert_eq!(rows(&conn), before, "the fixture");
    added(&conn, &second, &["X-Force/X-Force v00 (2013).cbz"]);

    settled(&mut conn);

    let after = named(&[
        (1, "X-Force (2002)"),
        (2, "X-Force (2013)"),
        (3, "X-Force (2019)"),
    ]);
    assert_eq!(rows(&conn), after);
    assert_eq!(titles(&conn, 2), [("X-Force (2013)".to_owned(), false)]);
    assert_eq!(shelf(&conn)["X-Force (2013)"].len(), 4);
}

/// The later book of 2014 is in a new directory, which reads as a run of the
/// old name.
#[test]
fn a_run_whose_name_other_files_take_leaves_them_its_row() {
    let tree = crate::tests::tempdir("carry-name-taken");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, second, _] = x_force(&conn, tree.path());
    derived(&conn);
    added(&conn, &second, &["X-Force/X-Force v00 (2013).cbz"]);
    let another = "X-Force/X-Force v01 - Again (2014).cbz";
    walked(&conn, tree.path(), "again", &[another], None);

    settled(&mut conn);

    let after = named(&[
        (1, "X-Force (2002)"),
        (2, "X-Force (2014)"),
        (3, "X-Force (2019)"),
        (4, "X-Force (2013)"),
    ]);
    assert_eq!(rows(&conn), after);
    assert_eq!(shelf(&conn)["X-Force (2014)"], [file_name(another)]);
}

#[test]
fn a_series_an_admin_filed_a_book_in_is_not_renamed() {
    let tree = crate::tests::tempdir("carry-filed");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, later] = x_force_whole(&conn, tree.path());
    an_admin_files(&conn, "X-Force v04 (2014).cbz", "X-Force");
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    let split = named(&[(1, "X-Force"), (2, "X-Force (2002)"), (3, "X-Force (2014)")]);
    assert_eq!(rows(&conn), split);
    assert_eq!(shelf(&conn)["X-Force"], ["X-Force v04 (2014).cbz"]);

    an_admin_files(&conn, "X-Force v05 (2015).cbz", "X-Force (2014)");
    added(&conn, &later, &["X-Force/X-Force v00 (2013).cbz"]);
    settled(&mut conn);

    let earlier = named(&[
        (1, "X-Force"),
        (2, "X-Force (2002)"),
        (3, "X-Force (2014)"),
        (4, "X-Force (2013)"),
    ]);
    assert_eq!(rows(&conn), earlier, "another first year");
    assert_eq!(shelf(&conn)["X-Force (2014)"], ["X-Force v05 (2015).cbz"]);
}

#[test]
fn a_run_an_admin_filed_a_book_in_gives_no_plain_name_back() {
    let tree = crate::tests::tempdir("carry-filed-back");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    let gone = walked(&conn, tree.path(), first, of_2002, None);
    walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    an_admin_files(&conn, "X-Force v03 (2015).cbz", "X-Force (2014)");

    scan::remove_root(&conn, gone.id).expect("removes 2002");
    settled(&mut conn);

    let after = named(&[(1, "X-Force (2002)"), (2, "X-Force (2014)"), (3, "X-Force")]);
    assert_eq!(rows(&conn), after);
    assert_eq!(shelf(&conn)["X-Force (2014)"], ["X-Force v03 (2015).cbz"]);
}

/// As a pattern `[Oshi no Ko]` is any one of its letters, `O` among them.
#[test]
fn a_bracketed_title_is_matched_as_text() {
    let tree = crate::tests::tempdir("carry-brackets");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let of_2020 = [
        "[Oshi no Ko]/[Oshi no Ko] v01 (2020).cbz",
        "[Oshi no Ko]/[Oshi no Ko] v02 (2020).cbz",
    ];
    walked(&conn, tree.path(), "2020", &of_2020, None);
    walked(
        &conn,
        tree.path(),
        "o",
        &["O (2014)/O (2014) v01.cbz"],
        None,
    );
    derived(&conn);
    let beside = |series: &str| {
        let families = super::Families::read(&conn, None).expect("reads the rows");
        families.beside(series)
    };
    let whole = rows(&conn);
    let id_of = |name: &str| whole.iter().find(|(_, held)| held == name).expect(name).0;
    let (ko, o) = (id_of("[Oshi no Ko]"), id_of("O (2014)"));
    assert_eq!((beside("[Oshi no Ko]"), beside("O")), (vec![], vec![o]));
    assert_eq!(beside("[Oshi no Ko] (2014)"), [ko]);

    let of_2014 = ["[Oshi no Ko]/[Oshi no Ko] v01 (2014).cbz"];
    let root = walked(&conn, tree.path(), "2014", &of_2014, None);
    settled(&mut conn);
    let split = rows(&conn);
    assert_eq!(split.len(), 3);
    assert!(split.contains(&(ko, "[Oshi no Ko] (2020)".to_owned())));
    assert!(split.contains(&(o, "O (2014)".to_owned())));
    let beside = |series: &str| {
        let families = super::Families::read(&conn, None).expect("reads the rows");
        families.beside(series)
    };
    let runs: Vec<i64> = split
        .iter()
        .map(|&(id, _)| id)
        .filter(|&id| id != o)
        .collect();
    assert_eq!(beside("[Oshi no Ko]"), runs);
    assert_eq!(beside("[Oshi no Ko] (2020)"), runs[1..]);
    assert_eq!(beside("[Oshi no Ko] (2014)"), [ko]);
    assert!(beside("O (2014)").is_empty());

    scan::remove_root(&conn, root.id).expect("removes 2014");
    settled(&mut conn);
    let back = rows(&conn);
    assert!(back.contains(&(ko, "[Oshi no Ko]".to_owned())), "{back:?}");
    assert!(back.contains(&(o, "O (2014)".to_owned())), "{back:?}");
}

/// The row goes with the 2014 books, and the book the chapter is in with
/// 2002's. The chapter's own directory is 2014's.
#[test]
fn a_chapter_placed_by_hand_follows_its_volume() {
    let tree = crate::tests::tempdir("carry-placement");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, later] = x_force_whole(&conn, tree.path());
    let (moving, dormant) = ("X-Force c013.cbz", "X-Force c090.cbz");
    for chapter in [moving, dormant] {
        added(&conn, &later, &[&format!("X-Force/{chapter}")]);
    }
    derived(&conn);
    for (chapter, volume) in [(moving, 2.0), (dormant, 9.0)] {
        let sha256 = digest_of(&conn, chapter);
        crate::chapter_placements::put(&conn, &sha256, "X-Force", volume, None).expect("places it");
    }
    derived(&conn);
    let in_volume_two = |conn: &Connection, series: &str| {
        let row = format!("{series}: X-Force v02 (2003).cbz, hiding {moving}");
        books(conn).contains(&row)
    };
    assert!(in_volume_two(&conn, "X-Force"), "{:?}", books(&conn));

    added(&conn, &later, &[FIRST_OF_2014]);
    settled(&mut conn);

    assert_eq!(rows(&conn)[0], (1, "X-Force (2014)".to_owned()));
    assert!(in_volume_two(&conn, "X-Force (2002)"), "{:?}", books(&conn));
    assert_eq!(
        placements(&conn),
        [
            ("X-Force (2002)".to_owned(), 2.0),
            ("X-Force (2014)".to_owned(), 9.0)
        ],
        "a volume with no book is one of the row's"
    );

    taken(&conn, &later, &[FIRST_OF_2014]);
    settled(&mut conn);

    assert_eq!(rows(&conn)[0], (1, "X-Force".to_owned()));
    assert!(in_volume_two(&conn, "X-Force"), "{:?}", books(&conn));
    let back = [("X-Force".to_owned(), 2.0), ("X-Force".to_owned(), 9.0)];
    assert_eq!(placements(&conn), back);
}

/// By their directory the two books would be 2002's. One is in the plain
/// title by a rule, the other by an admin.
#[test]
fn a_chapter_placed_in_a_book_that_stays_stays_with_it() {
    for by_rule in [true, false] {
        let tree = crate::tests::tempdir("carry-placement-stays");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [_, later] = x_force_whole(&conn, tree.path());
        if by_rule {
            a_rule_files_in_x_force(&conn, r"v02 \(2003\)");
        } else {
            an_admin_files(&conn, "X-Force v02 (2003).cbz", "X-Force");
        }
        let chapter = "X-Force c013.cbz";
        added(&conn, &later, &[&format!("X-Force/{chapter}")]);
        derived(&conn);
        let sha256 = digest_of(&conn, chapter);
        crate::chapter_placements::put(&conn, &sha256, "X-Force", 2.0, None).expect("places it");
        added(&conn, &later, &[FIRST_OF_2014]);

        let books = settled(&mut conn);

        let row = format!("X-Force: X-Force v02 (2003).cbz, hiding {chapter}");
        assert!(books.contains(&row), "by a rule: {by_rule}, {books:?}");
        assert_eq!(placements(&conn), [("X-Force".to_owned(), 2.0)]);
    }
}

/// 2014's first volume goes, which joins the title, and comes back. The row
/// holds it as missing beside 2002's, the one the chapter is in, and it is the
/// older of the two.
#[test]
fn a_chapter_placed_beside_a_missing_book_stays_with_the_one_shown() {
    let tree = crate::tests::tempdir("carry-placement-missing");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, (second, of_2014), _] = X_FORCE;
    let later = walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    let chapter = "X-Force c013.cbz";
    let of_2002 = ["X-Force/X-Force v01 (2002).cbz", "X-Force/X-Force c013.cbz"];
    walked(&conn, tree.path(), "2002", &of_2002, None);
    derived(&conn);
    let sha256 = digest_of(&conn, chapter);
    crate::chapter_placements::put(&conn, &sha256, "X-Force (2002)", 1.0, None).expect("places it");
    derived(&conn);
    taken(&conn, &later, &[FIRST_OF_2014]);
    derived(&conn);
    assert_eq!(placements(&conn), [("X-Force".to_owned(), 1.0)]);
    added(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    assert_eq!(placements(&conn), [("X-Force (2002)".to_owned(), 1.0)]);
    let row = format!("X-Force (2002): X-Force v01 (2002).cbz, hiding {chapter}");
    assert!(books.contains(&row), "{books:?}");
}

/// The chapter's book is the only one of its number the row has, and goes and
/// comes back marked missing in the scan that gives the row to 2014. With a
/// volume 2 of its own there, 2014 would hide the chapter in the wrong book.
#[test]
fn a_chapter_follows_a_missing_book_that_is_back() {
    for beside in [&[FIRST_OF_2014][..], &X_FORCE[1].1[..2]] {
        let tree = crate::tests::tempdir("carry-placement-back");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        let chapter = "X-Force c013.cbz";
        added(&conn, &later, &["X-Force/X-Force c013.cbz"]);
        derived(&conn);
        let sha256 = digest_of(&conn, chapter);
        crate::chapter_placements::put(&conn, &sha256, "X-Force", 2.0, None).expect("places it");
        derived(&conn);
        let second = ["X-Force/X-Force v02 (2003).cbz"];
        taken(&conn, &early, &second);
        derived(&conn);
        assert_eq!(placements(&conn), [("X-Force".to_owned(), 2.0)]);
        added(&conn, &early, &second);
        added(&conn, &later, beside);

        let books = settled(&mut conn);

        assert_eq!(rows(&conn)[0], (1, "X-Force (2014)".to_owned()));
        assert_eq!(
            placements(&conn),
            [("X-Force (2002)".to_owned(), 2.0)],
            "beside {beside:?}"
        );
        let row = format!("X-Force (2002): X-Force v02 (2003).cbz, hiding {chapter}");
        assert!(books.contains(&row), "beside {beside:?}: {books:?}");
    }
}

/// The directory of volume 4 goes from 2014's run to 2002's as 2014 gets a
/// volume past it, and every run keeps its name. Volume 3 stays where it is.
#[test]
fn a_chapter_follows_a_book_from_one_run_to_another() {
    let tree = crate::tests::tempdir("carry-placement-run");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    walked(&conn, tree.path(), first, of_2002, None);
    let later = walked(&conn, tree.path(), second, of_2014, None);
    let (moving, staying) = ("X-Force c013.cbz", "X-Force c020.cbz");
    let beside = [
        "X-Force/X-Force v04 (2016).cbz",
        "X-Force/X-Force c013.cbz",
        "X-Force/X-Force c020.cbz",
    ];
    walked(&conn, tree.path(), "2016", &beside, None);
    derived(&conn);
    for (chapter, volume) in [(moving, 4.0), (staying, 3.0)] {
        let sha256 = digest_of(&conn, chapter);
        crate::chapter_placements::put(&conn, &sha256, "X-Force (2014)", volume, None)
            .expect("places it");
    }
    let fourth = |run: &str| format!("{run}: X-Force v04 (2016).cbz, hiding {moving}");
    let third = format!("X-Force (2014): X-Force v03 (2015).cbz, hiding {staying}");
    let before = settled(&mut conn);
    assert!(before.contains(&fourth("X-Force (2014)")), "{before:?}");
    assert!(before.contains(&third), "{before:?}");
    added(&conn, &later, &["X-Force/X-Force v05 (2016).cbz"]);

    let after = settled(&mut conn);

    assert!(after.contains(&fourth("X-Force (2002)")), "{after:?}");
    assert!(after.contains(&third), "{after:?}");
    assert_eq!(
        placements(&conn),
        [
            ("X-Force (2002)".to_owned(), 4.0),
            ("X-Force (2014)".to_owned(), 3.0)
        ]
    );
}

/// 2014's run is 2013's now, and other files read as 2014's, as in
/// [`a_run_whose_name_other_files_take_leaves_them_its_row`].
#[test]
fn a_chapter_follows_a_run_whose_name_other_files_take() {
    let tree = crate::tests::tempdir("carry-placement-taken");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [_, second, _] = x_force(&conn, tree.path());
    let chapter = "X-Force c013.cbz";
    added(&conn, &second, &["X-Force/X-Force c013.cbz"]);
    derived(&conn);
    let sha256 = digest_of(&conn, chapter);
    crate::chapter_placements::put(&conn, &sha256, "X-Force (2014)", 2.0, None).expect("places it");
    derived(&conn);
    added(&conn, &second, &["X-Force/X-Force v00 (2013).cbz"]);
    let another = "X-Force/X-Force v01 - Again (2014).cbz";
    walked(&conn, tree.path(), "again", &[another], None);

    let books = settled(&mut conn);

    let row = format!("X-Force (2013): X-Force v02 (2014).cbz, hiding {chapter}");
    assert!(books.contains(&row), "{books:?}");
    assert_eq!(placements(&conn), [("X-Force (2013)".to_owned(), 2.0)]);
}

/// The series rows after each early pass that wrote a volume.
struct RowsAtEachPass<'c> {
    conn: &'c Connection,
    passes: RefCell<Vec<Vec<(i64, String)>>>,
}

impl Watch for RowsAtEachPass<'_> {
    fn at(&self, _step: Step, _done: u64, _of: Option<u64>) {}

    fn cancelled(&self) -> bool {
        false
    }

    fn written(&self, _works: u64) {
        self.passes.borrow_mut().push(rows(self.conn));
    }
}

#[test]
fn an_early_pass_carries_the_row_too() {
    let tree = crate::tests::tempdir("carry-early");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [(first, of_2002), (second, of_2014), _] = X_FORCE;
    walked(&conn, tree.path(), second, of_2014, None);
    derived(&conn);
    walked(&conn, tree.path(), first, of_2002, None);
    let watch = RowsAtEachPass {
        conn: &conn,
        passes: RefCell::default(),
    };

    derive::derive_filling_at(
        &conn,
        derive::Documents::Reconcile,
        &[],
        &watch,
        &derive::Cadence {
            floor: Duration::ZERO,
            factor: 0,
            now: &Instant::now,
        },
    )
    .expect("derives");

    let carried = named(&[(1, "X-Force (2014)"), (2, "X-Force (2002)")]);
    assert_eq!(watch.passes.into_inner(), std::slice::from_ref(&carried));
    assert_eq!(rows(&conn), carried);
}

/// The title never split: a rule gave the series a year, and goes.
#[test]
fn a_row_a_rule_gave_a_year_takes_the_plain_name() {
    let tree = crate::tests::tempdir("carry-rule-year");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    sql(
        &conn,
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (100, 'regex', 'Berserk', 'name', 'Berserk (2003)')",
    );
    let files = ["Berserk/Berserk v01.cbz", "Berserk/Berserk v02.cbz"];
    walked(&conn, tree.path(), "manga", &files, None);
    derived(&conn);
    assert_eq!(rows(&conn), named(&[(1, "Berserk (2003)")]), "the fixture");
    sql(&conn, "DELETE FROM rule WHERE ordinal = 100");

    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, "Berserk")]));
    assert_eq!(shelf(&conn)["Berserk"].len(), 2);
}

/// `Daredevil (2019)` is what its directory and files call the series, before
/// there is a `Daredevil` and with a book of its own there or gone.
#[test]
fn a_series_named_like_a_run_is_not_renamed() {
    for gone in [false, true] {
        let tree = crate::tests::tempdir("carry-daredevil");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let only = "Daredevil (2019)/Daredevil (2019) v01.cbz";
        let root = walked(&conn, tree.path(), "a", &[only], None);
        derived(&conn);
        sql(
            &conn,
            "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = 1",
        );
        if gone {
            taken(&conn, &root, &[only]);
        }
        added(&conn, &root, &["Daredevil/Daredevil v01 (1998).cbz"]);

        settled(&mut conn);

        assert_eq!(
            rows(&conn),
            named(&[(1, "Daredevil (2019)"), (2, "Daredevil")]),
            "its own book gone: {gone}"
        );
    }
}

/// A rule takes one of its two books into `Daredevil`, and the other still
/// reads the name.
#[test]
fn a_row_files_still_read_keeps_its_name() {
    let tree = crate::tests::tempdir("carry-still-read");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let both = [
        "Daredevil (2019)/Daredevil (2019) v01.cbz",
        "Daredevil (2019)/Daredevil (2019) v02.cbz",
    ];
    let root = walked(&conn, tree.path(), "a", &both, None);
    added(
        &conn,
        &root,
        &["Daredevil (2019)/Daredevil (2019) c013.cbz"],
    );
    derived(&conn);
    let sha256 = digest_of(&conn, "Daredevil (2019) c013.cbz");
    crate::chapter_placements::put(&conn, &sha256, "Daredevil (2019)", 2.0, None)
        .expect("places it");
    sql(
        &conn,
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (100, 'regex', 'v02', 'name', 'Daredevil')",
    );

    settled(&mut conn);

    assert_eq!(placements(&conn), [("Daredevil (2019)".to_owned(), 2.0)]);

    assert_eq!(
        rows(&conn),
        named(&[(1, "Daredevil (2019)"), (2, "Daredevil")])
    );
}

#[test]
fn a_preview_renames_no_row() {
    let tree = crate::tests::tempdir("carry-preview");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    x_force(&conn, tree.path());
    derived(&conn);
    let before = rows(&conn);
    let mut proposed = rules::read(&conn).expect("reads the rules").0;
    proposed.push(rules::Rule {
        pattern: r"\.cbz$".to_owned(),
        ..crate::tests::a_rule_setting_series("X-Force")
    });

    let edited = proposed.len() - 1;
    let (impact, _) =
        preview::preview_with_rows(&conn, &proposed, Some(edited), 50).expect("previews");

    assert_eq!(impact.series_after, 1, "the fixture: the rule joins them");
    assert_eq!(rows(&conn), before);
}

/// A reader `user` who opens `file`. Answers the work showing it.
fn read_by(conn: &Connection, user: i64, file: &str) -> i64 {
    sql(
        conn,
        &format!("INSERT INTO user (id, name, password_hash) VALUES ({user}, 'reader {user}', '')"),
    );
    opened(conn, user, file)
}

/// The place and a note of the reader `user`, both on the first page of
/// `file` and nowhere else. Answers the work showing it, and not one a file
/// that had its name was on.
fn opened(conn: &Connection, user: i64, file: &str) -> i64 {
    for rows in ["progress", "note"] {
        sql(conn, &format!("DELETE FROM {rows} WHERE user_id = {user}"));
    }
    let (work, edition, slot): (i64, String, u32) = conn
        .query_row(
            "SELECT e.work_id, e.key,
                    (SELECT ifnull(sum(p.pages), 0) FROM member p
                      WHERE p.edition_id = m.edition_id AND p.ordinal < m.ordinal)
               FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
              WHERE m.path LIKE '%/' || ?1
              ORDER BY w.missing_since IS NULL DESC,
                       EXISTS (SELECT 1 FROM scan_entry s JOIN root r ON r.id = s.root_id
                                WHERE s.sha256 = m.sha256
                                  AND m.path = rtrim(r.path, '/') || '/' || s.rel_path) DESC,
                       e.key = w.hub DESC",
            [file_name(file)],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect(file);
    let place = crate::Progress {
        edition: edition.clone(),
        slot,
    };
    crate::state::put_progress(conn, work, user, &place).expect("saves the place");
    let note = crate::Note {
        text: None,
        id: format!("note {user}"),
        edition,
        slot,
        region: None,
        color: None,
        body: String::new(),
        created: "2026-12-22T09:00:00Z".to_owned(),
        updated: "2026-12-22T09:00:00Z".to_owned(),
        stale: false,
        at: None,
    };
    let notes = crate::Notes {
        taiyaku_notes: crate::NOTES_VERSION,
        work: String::new(),
        notes: vec![note],
    };
    crate::state::put_notes(conn, work, user, &notes).expect("saves the note");
    work
}

/// Where the place and the note of the reader `user` stand: each one's work,
/// with its series and the file its page is in, which its anchor names where
/// the work holds that, and its slot otherwise.
fn reads(conn: &Connection, user: i64) -> Vec<(i64, String)> {
    let files: Vec<(i64, String, String)> = conn
        .prepare(
            "SELECT w.id, s.sort_title,
                    (SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                      WHERE e.work_id = w.id AND e.key = r.edition
                        AND (m.sha256 = r.at_sha256
                             OR r.slot >= (SELECT ifnull(sum(p.pages), 0) FROM member p
                                            WHERE p.edition_id = m.edition_id
                                              AND p.ordinal < m.ordinal))
                      ORDER BY m.sha256 = r.at_sha256 DESC, m.ordinal DESC LIMIT 1)
               FROM (SELECT 1 AS kind, work_id, edition, slot, at_sha256 FROM progress
                      WHERE user_id = ?1
                     UNION ALL
                     SELECT 2, work_id, edition, slot, at_sha256 FROM note
                      WHERE user_id = ?1) r
               JOIN work w ON w.id = r.work_id JOIN series s ON s.id = w.series_id
              ORDER BY r.kind",
        )
        .and_then(|mut stmt| {
            stmt.query_map([user], |r| {
                let path: Option<String> = r.get(2)?;
                Ok((r.get(0)?, r.get(1)?, path.unwrap_or_default()))
            })?
            .collect()
        })
        .expect("reads the reader's rows");
    files
        .into_iter()
        .map(|(work, series, path)| (work, format!("{series}: {}", file_name(&path))))
        .collect()
}

/// Both of a reader's rows in `file` of `work`, in `series`.
fn on_its_book(work: i64, series: &str, file: &str) -> Vec<(i64, String)> {
    vec![(work, format!("{series}: {}", file_name(file))); 2]
}

/// `file` with other bytes at its path, and the root walked.
fn rewritten(conn: &Connection, root: &scan::Root, file: &str) {
    archives(&root.path, &[file], 3);
    scan::scan_root(conn, root).expect("walks it");
}

/// `file` of the root `from` is `now` in `onto`, whose directory is made where it
/// is new, and both walked.
fn moved(conn: &Connection, (from, file): (&scan::Root, &str), (onto, now): (&scan::Root, &str)) {
    let now = onto.path.join(now);
    std::fs::create_dir_all(now.parent().expect("a directory")).expect("makes the directory");
    std::fs::rename(from.path.join(file), now).expect("moves it");
    for root in [from, onto] {
        scan::scan_root(conn, root).expect("walks it");
    }
}

/// The title of `work` typed by hand and kept in its document.
fn titled(conn: &Connection, work: i64, title: &str) {
    let mut doc = crate::librarydoc::of(conn, work).expect("projects");
    doc.title = Some(title.to_owned());
    crate::librarydoc::apply(conn, work, &doc).expect("types the title");
    crate::hand::save(conn, work).expect("saves the document");
}

/// The title each work shows, by id.
fn work_titles(conn: &Connection) -> Vec<(i64, String)> {
    conn.prepare("SELECT id, title FROM work ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the titles")
}

/// X-Force's row goes to the run that gets the new book. Beside 2002's, the
/// new book's address is the one 2014's volume 3 still stands at.
#[test]
fn a_split_moves_no_reader() {
    let third = "X-Force/X-Force v03 (2004).cbz";
    for (count, arriving, first_row) in [
        (3, FIRST_OF_2014, "X-Force (2014)"),
        (1, third, "X-Force (2002)"),
    ] {
        let tree = crate::tests::tempdir("readers-split");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let later = walked(&conn, tree.path(), "b", &LATER[..count], None);
        let early = walked(&conn, tree.path(), "a", &EARLY, None);
        derived(&conn);
        let of_2002 = read_by(&conn, 11, EARLY[0]);
        let of_2014 = read_by(&conn, 12, LATER[0]);
        let root = if arriving == third { &early } else { &later };
        added(&conn, root, &[arriving]);

        settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, first_row, "the fixture");
        assert_eq!(
            reads(&conn, 11),
            on_its_book(of_2002, "X-Force (2002)", EARLY[0])
        );
        assert_eq!(
            reads(&conn, 12),
            on_its_book(of_2014, "X-Force (2014)", LATER[0])
        );
    }
}

/// Two books of 2002, and three of 2014 that go on from them.
const EARLY: [&str; 2] = [
    "X-Force/X-Force v01 (2002).cbz",
    "X-Force/X-Force v02 (2003).cbz",
];
const LATER: [&str; 3] = [
    "X-Force/X-Force v03 (2014).cbz",
    "X-Force/X-Force v04 (2014).cbz",
    "X-Force/X-Force v05 (2015).cbz",
];

/// 2002's volume 3 splits the title and keeps its row, so 2014's stands at the
/// address the new book's group is written to first.
#[test]
fn a_book_arriving_at_a_rewritten_books_old_address_takes_no_reader() {
    let tree = crate::tests::tempdir("readers-arriving");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &EARLY, None);
    let later = walked(&conn, tree.path(), "b", &LATER[..1], None);
    derived(&conn);
    let work = read_by(&conn, 11, LATER[0]);
    rewritten(&conn, &later, LATER[0]);
    added(&conn, &early, &["X-Force/X-Force v03 (2004).cbz"]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2002)", "the fixture");
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2014)", LATER[0])
    );
}

/// 2002's volume 1 is renumbered in the scan that gives the row to 2014, and
/// another book has its old name.
#[test]
fn a_book_with_a_renumbered_books_old_name_takes_no_reader() {
    let tree = crate::tests::tempdir("readers-renumbered");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let work = read_by(&conn, 11, EARLY[0]);
    let renumbered = "X-Force/X-Force v09 (2002).cbz";
    std::fs::rename(early.path.join(EARLY[0]), early.path.join(renumbered)).expect("renames it");
    rewritten(&conn, &early, EARLY[0]);
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2002)", renumbered)
    );
}

/// Every book of the title in turn, the row going to either run.
#[test]
fn a_file_rewritten_in_the_scan_that_splits_its_title_keeps_its_reader() {
    for (count, first_row) in [(3, "X-Force (2014)"), (1, "X-Force (2002)")] {
        for changed in EARLY.iter().chain(&LATER[..count]) {
            let tree = crate::tests::tempdir("readers-split-rewritten");
            let library = Library::open_in_memory().expect("open");
            let mut conn = library.conn();
            let early = walked(&conn, tree.path(), "a", &EARLY, None);
            let later = walked(&conn, tree.path(), "b", &LATER[..count], None);
            derived(&conn);
            let (root, run) = if EARLY.contains(changed) {
                (&early, "X-Force (2002)")
            } else {
                (&later, "X-Force (2014)")
            };
            let work = read_by(&conn, 11, changed);
            rewritten(&conn, root, changed);
            added(&conn, &later, &[FIRST_OF_2014]);

            let books = settled(&mut conn);

            assert_eq!(rows(&conn)[0].1, first_row, "the fixture");
            assert_eq!(
                reads(&conn, 11),
                on_its_book(work, run, changed),
                "{changed} rewritten, the row {first_row}"
            );
            assert_eq!(books.len(), 3 + count, "a work to a file: {books:?}");
        }
    }
}

/// 2014's volume 1 goes, and with it what kept the runs apart. Its reader
/// waits on it, whichever run's row the title takes.
#[test]
fn a_file_rewritten_as_its_title_stops_splitting_keeps_its_reader() {
    for (count, first_row) in [(3, "X-Force (2002)"), (1, "X-Force")] {
        for changed in EARLY.iter().chain(&LATER[..count]) {
            let tree = crate::tests::tempdir("readers-joined-rewritten");
            let library = Library::open_in_memory().expect("open");
            let mut conn = library.conn();
            let early = walked(&conn, tree.path(), "a", &EARLY, None);
            let later = walked(&conn, tree.path(), "b", &LATER[..count], None);
            added(&conn, &later, &[FIRST_OF_2014]);
            derived(&conn);
            let root = if EARLY.contains(changed) {
                &early
            } else {
                &later
            };
            let work = read_by(&conn, 11, changed);
            let gone = read_by(&conn, 12, FIRST_OF_2014);
            rewritten(&conn, root, changed);
            taken(&conn, &later, &[FIRST_OF_2014]);

            settled(&mut conn);

            assert_eq!(rows(&conn)[0].1, first_row, "the fixture");
            assert_eq!(
                reads(&conn, 11),
                on_its_book(work, "X-Force", changed),
                "{changed} rewritten, 2002's row {first_row}"
            );
            let waits = if count == 3 {
                "X-Force"
            } else {
                "X-Force (2014)"
            };
            assert_eq!(reads(&conn, 12), on_its_book(gone, waits, FIRST_OF_2014));
        }
    }
}

/// The missing book and the other run's book of its number stand in the
/// title's row, the missing one's work the older and then the newer. Each
/// keeps its reader and its typed title when the other's file changes too, or
/// is renamed as the book goes, and the missing one when its file comes back
/// with other bytes.
#[test]
fn a_missing_book_takes_no_reader_when_its_title_stops_splitting() {
    let again = "X-Force/X-Force v01 - Again (2002).cbz";
    for (missing_is_older, file) in [
        (true, EARLY[0]),
        (false, EARLY[0]),
        (true, again),
        (false, again),
    ] {
        let tree = crate::tests::tempdir("readers-missing");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let mut later = LATER.to_vec();
        later.push(FIRST_OF_2014);
        let mut dirs = [("a", EARLY.to_vec()), ("b", later)];
        if missing_is_older {
            dirs.reverse();
        }
        let mut roots = dirs.map(|(name, files)| {
            let root = walked(&conn, tree.path(), name, &files, None);
            derived(&conn);
            root
        });
        if missing_is_older {
            roots.reverse();
        }
        let [early, later] = roots;
        sql(&conn, "UPDATE root SET keeps_documents = 1");
        let shown = read_by(&conn, 11, EARLY[0]);
        let missing = read_by(&conn, 12, FIRST_OF_2014);
        assert_eq!(missing < shown, missing_is_older, "the fixture");
        titled(&conn, missing, "The Black Vault");
        let titles = work_titles(&conn);
        let written = documents(&[early.clone(), later.clone()]);
        assert_eq!(written.len(), 1, "the fixture");
        taken(&conn, &later, &[FIRST_OF_2014]);
        std::fs::rename(early.path.join(EARLY[0]), early.path.join(file)).expect("names it");
        scan::scan_root(&conn, &early).expect("walks it");

        for step in ["gone", "rewritten"] {
            if step == "rewritten" {
                rewritten(&conn, &early, file);
            }
            settled(&mut conn);

            let case = format!("the missing work older: {missing_is_older}, {file}, {step}");
            assert_eq!(
                reads(&conn, 11),
                on_its_book(shown, "X-Force", file),
                "{case}"
            );
            assert_eq!(
                reads(&conn, 12),
                on_its_book(missing, "X-Force", FIRST_OF_2014),
                "{case}"
            );
            assert_eq!(work_titles(&conn), titles, "{case}");
            assert_eq!(
                documents(&[early.clone(), later.clone()]),
                written,
                "{case}"
            );
        }

        rewritten(&conn, &later, FIRST_OF_2014);
        settled(&mut conn);

        assert_eq!(reads(&conn, 11), on_its_book(shown, "X-Force (2002)", file));
        assert_eq!(
            reads(&conn, 12),
            on_its_book(missing, "X-Force (2014)", FIRST_OF_2014)
        );
        assert_eq!(work_titles(&conn), titles);
    }
}

/// Filed by hand in the title's own series before the title split.
#[test]
fn a_book_filed_in_its_titles_series_is_found_when_rewritten() {
    let tree = crate::tests::tempdir("readers-filed");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    an_admin_files(&conn, &file_name(EARLY[1]), "X-Force");
    let work = read_by(&conn, 11, EARLY[1]);
    added(&conn, &later, &[FIRST_OF_2014]);
    settled(&mut conn);
    rewritten(&conn, &early, EARLY[1]);

    let books = settled(&mut conn);

    assert_eq!(reads(&conn, 11), on_its_book(work, "X-Force", EARLY[1]));
    assert_eq!(books.len(), 6, "a work to a file: {books:?}");
}

/// 2002's volume 1 has the number of its volume 9 by hand, and changes as 2014
/// takes the title's row. Its row is the address of volume 9 then: found by
/// its path it would be written by the two in turn.
#[test]
fn a_book_numbered_by_hand_takes_no_other_books_reader_in_a_split() {
    let tree = crate::tests::tempdir("readers-numbered");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let ninth = "X-Force/X-Force v09 (2010).cbz";
    added(&conn, &early, &[ninth]);
    added(&conn, &later, &["X-Force/X-Force v06 (2015).cbz"]);
    derived(&conn);
    let numbered = read_by(&conn, 11, EARLY[0]);
    let work = read_by(&conn, 12, ninth);
    sql(
        &conn,
        &format!("UPDATE work SET volume = 9, volume_hand = 9 WHERE id = {numbered}"),
    );
    rewritten(&conn, &early, EARLY[0]);
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(reads(&conn, 12), on_its_book(work, "X-Force (2002)", ninth));
}

/// A rule holds the two runs together until it goes, so the longer volume 1
/// hides the other. The hidden one becomes a book nobody has read, with
/// either's file rewritten in the same scan or neither's, and with its own run
/// the one that keeps the row.
#[test]
fn a_spare_that_becomes_a_work_takes_no_reader() {
    let of_2002 = [
        EARLY[0],
        "X-Force/X-Force v03 (2004).cbz",
        "X-Force/X-Force v04 (2004).cbz",
    ];
    let of_2019 = [
        "X-Force/X-Force v01 (2019).cbz",
        "X-Force/X-Force v02 (2020).cbz",
        "X-Force/X-Force v05 (2021).cbz",
    ];
    for (first, second, run) in [
        (&of_2002[..], &of_2019[..], "X-Force (2002)"),
        (&of_2019[..2], &of_2002[..], "X-Force (2019)"),
    ] {
        let (shown, hidden) = (first[0], second[0]);
        for changed in [None, Some(shown), Some(hidden)] {
            let tree = crate::tests::tempdir("readers-spare");
            let library = Library::open_in_memory().expect("open");
            let mut conn = library.conn();
            a_rule_files_in_x_force(&conn, "^X-Force");
            let of_shown = walked(&conn, tree.path(), "first", first, None);
            let of_hidden = walked(&conn, tree.path(), "second", second, None);
            archives(&of_shown.path, &[shown], 4);
            scan::scan_root(&conn, &of_shown).expect("walks it");
            derived(&conn);
            let hiding = format!(
                "X-Force: {}, hiding {}",
                file_name(shown),
                file_name(hidden)
            );
            assert_eq!(books(&conn)[0], hiding, "the fixture");
            let work = read_by(&conn, 11, shown);
            sql(&conn, "DELETE FROM rule WHERE ordinal = 100");
            if let Some(file) = changed {
                let root = if file == shown { &of_shown } else { &of_hidden };
                rewritten(&conn, root, file);
            }

            let books = settled(&mut conn);

            assert_eq!(
                reads(&conn, 11),
                on_its_book(work, run, shown),
                "{changed:?} rewritten"
            );
            let count = first.len() + second.len();
            assert_eq!(books.len(), count, "a work to a file: {books:?}");
        }
    }
}

/// 2002's volume 1 goes as a file of another name and other bytes comes, once
/// beside 2014's missing one, the older work, and once alone.
#[test]
fn a_replaced_book_keeps_its_reader_beside_a_missing_one() {
    let tree = crate::tests::tempdir("readers-replaced");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let later = walked(&conn, tree.path(), "b", &LATER, None);
    added(&conn, &later, &[FIRST_OF_2014]);
    derived(&conn);
    let early = walked(&conn, tree.path(), "a", &EARLY, None);
    derived(&conn);
    let shown = read_by(&conn, 11, EARLY[0]);
    let missing = read_by(&conn, 12, FIRST_OF_2014);
    assert!(missing < shown, "the fixture");
    taken(&conn, &later, &[FIRST_OF_2014]);
    settled(&mut conn);
    let another = "X-Force/X-Force v01 - Again (2002).cbz";
    std::fs::remove_file(early.path.join(EARLY[0])).expect("removes the file");
    added(&conn, &early, &[another]);

    settled(&mut conn);

    assert_eq!(reads(&conn, 11), on_its_book(shown, "X-Force", another));
    assert_eq!(
        reads(&conn, 12),
        on_its_book(missing, "X-Force", FIRST_OF_2014)
    );
}

/// One volume took the number of another as that went, and that one comes back at
/// its own name with other bytes, the longer of the two and so the one shown.
/// Its work is the older of the two at the number, or the newer. No title
/// splits here.
#[test]
fn a_book_that_comes_back_beside_another_of_its_number_is_its_own_work() {
    let [v01, v02] = ["Foo/Foo v01.cbz", "Foo/Foo v02.cbz"];
    for (back, other, again) in [
        (v01, v02, "Foo/Foo v01 - Again.cbz"),
        (v02, v01, "Foo/Foo v02 - Again.cbz"),
    ] {
        let tree = crate::tests::tempdir("readers-back");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let root = walked(&conn, tree.path(), "a", &[v01, v02], None);
        derived(&conn);
        let work = read_by(&conn, 11, back);
        let beside = read_by(&conn, 12, other);
        assert_eq!(work < beside, back == v01, "the fixture");
        std::fs::rename(root.path.join(other), root.path.join(again)).expect("renames it");
        taken(&conn, &root, &[back]);
        settled(&mut conn);
        assert_eq!(reads(&conn, 12), on_its_book(beside, "Foo", again));
        archives(&root.path, &[back], 4);
        scan::scan_root(&conn, &root).expect("walks it");

        let books = settled(&mut conn);

        let one = format!("Foo: {}, hiding {}", file_name(back), file_name(again));
        assert_eq!(books, [one]);
        assert_eq!(reads(&conn, 11), on_its_book(work, "Foo", back));
        // Their file is hidden there, as another of its number.
        assert_eq!(reads(&conn, 12), on_its_book(work, "Foo", back));
    }
}

/// Two works stand at one number, the older missing, as a file of another title
/// took that number while its own was gone. It comes back with other bytes, so
/// both hold a file the one book now shows, and one derive settles which has
/// it. No title splits here.
#[test]
fn a_translation_back_beside_another_of_its_number_settles_in_one_derive() {
    let [first, back] = ["Foo/Foo v01 - Korean.cbz", "Foo/Foo v03 - Korean.cbz"];
    let [other, joined] = ["Bar/Bar v03 (2016).cbz", "Foo/Foo v03 (2016).cbz"];
    let tree = crate::tests::tempdir("readers-two-rows");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let ko = walked(&conn, tree.path(), "ko", &[first, back], Some("ko"));
    let raw = walked(&conn, tree.path(), "a", &[], None);
    derived(&conn);
    let work = read_by(&conn, 11, back);
    added(&conn, &raw, &[other]);
    taken(&conn, &ko, &[back]);
    derived(&conn);
    std::fs::create_dir_all(raw.path.join("Foo")).expect("makes the directory");
    std::fs::rename(raw.path.join(other), raw.path.join(joined)).expect("renames it");
    scan::scan_root(&conn, &raw).expect("walks it");
    let apart = settled(&mut conn);
    archives(&ko.path, &[back], 4);
    scan::scan_root(&conn, &ko).expect("walks it");

    let books = settled(&mut conn);

    let v01 = "Foo: Foo v01 - Korean.cbz";
    let both = "Foo: Foo v03 (2016).cbz, Foo v03 - Korean.cbz";
    let [of_2016, of_ko] = ["Foo: Foo v03 (2016).cbz", "Foo: Foo v03 - Korean.cbz"];
    assert_eq!(apart, [v01, of_ko, of_2016], "the fixture");
    assert_eq!(books, [v01, both]);
    assert_eq!(reads(&conn, 11), on_its_book(work, "Foo", back));
}

/// A file gone from the directory `root`, with one of the same number and other
/// bytes there under another name. Answers that name.
fn replaced(conn: &Connection, root: &scan::Root, file: &str) -> String {
    let again = file.replace(" (", " - Again (");
    std::fs::remove_file(root.path.join(file)).expect("removes the file");
    added(conn, root, &[&again]);
    again
}

/// Every book of the title in turn, the row going to either run, the book
/// marked missing before its title splits or gone in the same scan. An early
/// pass meets it first or none does.
#[test]
fn a_book_replaced_as_its_title_splits_keeps_its_reader() {
    for (count, first_row) in [(3, "X-Force (2014)"), (1, "X-Force (2002)")] {
        for changed in EARLY.iter().chain(&LATER[..count]) {
            for (missing, early_passes) in [(false, false), (true, false), (false, true)] {
                let tree = crate::tests::tempdir("readers-again");
                let library = Library::open_in_memory().expect("open");
                let mut conn = library.conn();
                let early = walked(&conn, tree.path(), "a", &EARLY, None);
                let later = walked(&conn, tree.path(), "b", &LATER[..count], None);
                derived(&conn);
                let (root, run) = if EARLY.contains(changed) {
                    (&early, "X-Force (2002)")
                } else {
                    (&later, "X-Force (2014)")
                };
                let work = read_by(&conn, 11, changed);
                if missing {
                    let aside = tree.path().join("aside");
                    std::fs::rename(root.path.join(changed), &aside).expect("takes it");
                    scan::scan_root(&conn, root).expect("walks it");
                    settled(&mut conn);
                    std::fs::rename(&aside, root.path.join(changed)).expect("puts it back");
                }
                let again = replaced(&conn, root, changed);
                added(&conn, &later, &[FIRST_OF_2014]);
                let case = format!("{changed}, missing: {missing}, early: {early_passes}");
                if early_passes {
                    // An early pass counts new books alone, and 2002 has none.
                    let passes = filled(&conn);
                    assert!(passes.is_empty() || run == "X-Force (2014)", "{case}");
                }

                let books = settled(&mut conn);

                // A missing book no longer counts for its run.
                if !missing {
                    assert_eq!(rows(&conn)[0].1, first_row, "the fixture, {case}");
                }
                assert_eq!(reads(&conn, 11), on_its_book(work, run, &again), "{case}");
                assert_eq!(
                    books.len(),
                    3 + count,
                    "a work to a file, {case}: {books:?}"
                );
            }
        }
    }
}

/// A book of either run goes as its title splits, and the other run gets one of
/// its number. Nothing in its own directory has that, so its reader waits on it.
#[test]
fn a_book_of_another_run_takes_no_lost_books_reader() {
    for (lost, arriving) in [
        (EARLY[1], "X-Force/X-Force v02 (2014).cbz"),
        (LATER[0], "X-Force/X-Force v03 (2004).cbz"),
    ] {
        let tree = crate::tests::tempdir("readers-moved");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        added(&conn, &later, &["X-Force/X-Force v06 (2015).cbz"]);
        derived(&conn);
        let work = read_by(&conn, 11, lost);
        let [from, to] = if lost == EARLY[1] {
            [&early, &later]
        } else {
            [&later, &early]
        };
        taken(&conn, from, &[lost]);
        added(&conn, to, &[arriving]);
        added(&conn, &later, &[FIRST_OF_2014]);

        settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
        assert_eq!(
            reads(&conn, 11),
            on_its_book(work, "X-Force (2014)", lost),
            "{arriving} arrives"
        );
    }
}

/// 2002's volume 2 can't be read as its title splits, so no group holds it,
/// and both runs have another book of its number. It is there all the same,
/// and its reader is in it.
#[test]
fn a_book_that_cannot_be_read_is_not_lost() {
    let tree = crate::tests::tempdir("readers-unreadable");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let work = read_by(&conn, 11, EARLY[1]);
    std::fs::write(early.path.join(EARLY[1]), "no archive").expect("breaks the file");
    added(&conn, &early, &["X-Force/X-Force v02 - Again (2003).cbz"]);
    added(
        &conn,
        &later,
        &[FIRST_OF_2014, "X-Force/X-Force v02 (2014).cbz"],
    );

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2014)", EARLY[1])
    );
}

/// The one book of 2002's second directory goes as its title splits, so that
/// directory is in no run, and nothing but its address says whose it was.
#[test]
fn a_lost_book_whose_directory_is_in_no_run_is_its_addresss() {
    let second_of_2014 = "X-Force/X-Force v02 (2014).cbz";
    let tree = crate::tests::tempdir("readers-no-directory");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "a", &EARLY[..1], None);
    let second = walked(&conn, tree.path(), "c", &EARLY[1..], None);
    let later = walked(&conn, tree.path(), "b", &LATER, None);
    derived(&conn);
    let work = read_by(&conn, 11, EARLY[1]);
    taken(&conn, &second, &[EARLY[1]]);
    added(&conn, &later, &[FIRST_OF_2014, second_of_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2014)", second_of_2014)
    );
}

/// A book of 2002 with no number goes as its title splits, and another arrives
/// in its directory. Neither has an address, so they are two books.
#[test]
fn a_book_with_no_number_takes_no_lost_ones_reader() {
    let [lost, another] = [
        "X-Force/X-Force - Annual (2002).cbz",
        "X-Force/X-Force - Special (2002).cbz",
    ];
    let tree = crate::tests::tempdir("readers-no-number");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    added(&conn, &early, &[lost]);
    added(&conn, &later, &["X-Force/X-Force v06 (2015).cbz"]);
    derived(&conn);
    let work = read_by(&conn, 11, lost);
    let unnumbered = "SELECT count(*) FROM work w JOIN series s ON s.id = w.series_id
                       WHERE w.volume IS NULL AND s.sort_title = 'X-Force'";
    assert_eq!(scalar(&conn, unnumbered), 1, "the fixture");
    taken(&conn, &early, &[lost]);
    added(&conn, &early, &[another]);
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(reads(&conn, 11), on_its_book(work, "X-Force (2014)", lost));
}

/// 2014's volume 1 arrives paired by content with the Japanese of its volume 6,
/// at the address of 2002's lost volume 1. It is a new book beside a volume 6
/// that has a reader, so the two are volume 6.
#[test]
fn a_lost_books_age_ranks_no_book_of_another_run() {
    let sixth = "X-Force/X-Force v06 (2015).cbz";
    let tree = crate::tests::tempdir("readers-ranked");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    sql(
        &conn,
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (100, 'regex', 'v06', 'name', 'ja')",
    );
    let [early, later] = x_force_whole(&conn, tree.path());
    added(&conn, &later, &[sixth]);
    derived(&conn);
    let lost = read_by(&conn, 11, EARLY[0]);
    let work = read_by(&conn, 12, sixth);
    assert!(lost < work, "the fixture");
    let again = replaced(&conn, &early, EARLY[0]);
    added(&conn, &later, &[FIRST_OF_2014]);
    let [first, sixth_of] = [FIRST_OF_2014, sixth].map(|file| {
        let sha256 = taiyaku_read::member_digest(&later.path.join(file)).expect("hashes it");
        read(&conn, &sha256, "whole");
        sha256
    });
    pair(&conn, &first, &sixth_of, 0.95);

    settled(&mut conn);

    let volume = format!("SELECT volume FROM work WHERE id = {work}");
    let joined: f64 = conn.query_row(&volume, [], |r| r.get(0)).expect("reads it");
    assert_eq!(joined.to_bits(), 6f64.to_bits());
    let held = format!(
        "SELECT count(*) FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE e.work_id = {work}"
    );
    assert_eq!(scalar(&conn, &held), 2, "{:?}", books(&conn));
    assert_eq!(reads(&conn, 12), on_its_book(work, "X-Force (2014)", sixth));
    assert_eq!(
        reads(&conn, 11),
        on_its_book(lost, "X-Force (2002)", &again)
    );
}

/// Two rows at one number, one there by hand, the older. The file of the other
/// is hidden by a longer one arriving, and its reader stays with its copies.
#[test]
fn a_hidden_books_row_comes_before_the_first_at_its_number() {
    let [first, ninth] = ["Foo/Foo v01.cbz", "Foo/Foo v09.cbz"];
    let tree = crate::tests::tempdir("readers-hidden");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = walked(&conn, tree.path(), "a", &[first, ninth], None);
    derived(&conn);
    let numbered = read_by(&conn, 11, first);
    let work = read_by(&conn, 12, ninth);
    assert!(numbered < work, "the fixture");
    sql(
        &conn,
        &format!("UPDATE work SET volume = 9, volume_hand = 9 WHERE id = {numbered}"),
    );
    rewritten(&conn, &root, first);
    let longer = "Foo/Foo v09 - Again.cbz";
    archives(&root.path, &[longer], 4);
    scan::scan_root(&conn, &root).expect("walks it");

    let books = settled(&mut conn);

    let hiding = "Foo: Foo v09 - Again.cbz, hiding Foo v09.cbz";
    assert!(books.iter().any(|book| book == hiding), "{books:?}");
    assert_eq!(reads(&conn, 12), on_its_book(work, "Foo", longer));
}

/// The copy a reader is in moves to a longer book's number in another series of
/// its title's name, which hides it. The number it leaves keeps the other copy,
/// and the reader with it, whether or not the title has two runs.
#[test]
fn a_copy_moved_under_another_name_of_its_title_leaves_its_reader() {
    for (first, moved, left, longer, to) in [
        (
            &[][..],
            "Foo/Foo v01.cbz",
            "Foo/Foo v01 - Again.cbz",
            "Foo (1999)/Foo (1999) v03.cbz",
            "Foo (1999)/Foo (1999) v03 - Again.cbz",
        ),
        (
            &[(EARLY[0], "a"), (FIRST_OF_2014, "b")][..],
            EARLY[1],
            "X-Force/X-Force v02 - Again (2003).cbz",
            LATER[0],
            "X-Force/X-Force v03 - Again (2014).cbz",
        ),
    ] {
        let tree = crate::tests::tempdir("readers-copy-moved");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        for (file, root) in first {
            archives(&tree.path().join(root), &[file], 2);
        }
        archives(&tree.path().join("a"), &[moved], 3);
        archives(&tree.path().join("b"), &[longer], 5);
        let from = walked(&conn, tree.path(), "a", &[left], None);
        let onto = walked(&conn, tree.path(), "b", &[], None);
        derived(&conn);
        let work = read_by(&conn, 11, moved);
        let count = books(&conn).len();
        std::fs::rename(from.path.join(moved), onto.path.join(to)).expect("moves it");
        for root in [&from, &onto] {
            scan::scan_root(&conn, root).expect("walks it");
        }

        let books = settled(&mut conn);

        let hiding = format!("{}, hiding {}", file_name(longer), file_name(to));
        assert!(
            books.iter().any(|book| book.ends_with(&hiding)),
            "{books:?}"
        );
        assert_eq!(books.len(), count, "{books:?}");
        let gone = "SELECT count(*) FROM work WHERE missing_since IS NOT NULL";
        assert_eq!(scalar(&conn, gone), 0, "{books:?}");
        let read = reads(&conn, 11);
        assert_eq!(read[0].0, work);
        assert!(read[0].1.ends_with(&file_name(left)), "{read:?}");
        assert_eq!(read[0], read[1]);
    }
}

/// A book is away for one scan as its translation moves to its number in another
/// series of its title's name. No title splits, so its work is its series', and
/// its reader waits there for it.
#[test]
fn a_translation_moved_under_another_name_of_its_title_takes_no_reader() {
    let [first, beside] = ["Foo/Foo v01.cbz", "Foo (1999)/Foo (1999) v02.cbz"];
    let korean = "Foo/Foo v01 - Korean.cbz";
    let moved = "Foo (1999)/Foo (1999) v01 - Korean.cbz";
    let tree = crate::tests::tempdir("readers-translation-moved");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = walked(&conn, tree.path(), "a", &[first, beside], None);
    derived(&conn);
    let ko = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    let work = read_by(&conn, 11, first);
    assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
    let aside = tree.path().join("aside");
    std::fs::rename(root.path.join(first), &aside).expect("takes it");
    std::fs::create_dir_all(ko.path.join("Foo (1999)")).expect("makes the directory");
    std::fs::rename(ko.path.join(korean), ko.path.join(moved)).expect("moves it");
    for root in [&root, &ko] {
        scan::scan_root(&conn, root).expect("walks it");
    }
    settled(&mut conn);
    std::fs::rename(&aside, root.path.join(first)).expect("puts it back");
    scan::scan_root(&conn, &root).expect("walks it");

    settled(&mut conn);

    assert_eq!(reads(&conn, 11), on_its_book(work, "Foo", first));
    assert_eq!(reads(&conn, 12), on_its_book(work, "Foo", korean));
}

/// A directory has a run's name and no title splits. Its Korean goes as its
/// English moves to the directory of the title alone, so nothing reads that name
/// any more. The reader waits with the work, as a mover's does. The English can
/// have a directory of its own in the one so named, or its name from the directory
/// alone, or the file alone the name and nothing read the title.
#[test]
fn a_volume_moved_from_a_directory_named_as_a_run_leaves_its_reader() {
    let korean = "Foo (1999)/Foo (1999) v01 - Korean.cbz";
    for (first, beside, now) in [
        (
            "Foo (1999)/Foo (1999) v01/Foo (1999) v01.cbz",
            "Foo/Foo v02.cbz",
            "Foo/Foo v01.cbz",
        ),
        (
            "Foo (1999)/Foo (1999) v01.cbz",
            "Foo/Foo v02.cbz",
            "Foo/Foo v01.cbz",
        ),
        (
            "Foo (1999)/Foo v01.cbz",
            "Foo/Foo v02.cbz",
            "Foo/Foo v01.cbz",
        ),
        (
            "Shelf/Foo (1999) v01.cbz",
            "Foo (2005)/Foo (2005) v02.cbz",
            "Foo (2005)/Foo (2005) v01.cbz",
        ),
    ] {
        let tree = crate::tests::tempdir("readers-directory-emptied");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let ko = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        derived(&conn);
        let root = walked(&conn, tree.path(), "a", &[first, beside], None);
        derived(&conn);
        let work = read_by(&conn, 11, first);
        assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
        moved(&conn, (&root, first), (&root, now));
        let emptied = root.path.join(first);
        let emptied = emptied.parent().expect("a directory");
        std::fs::remove_dir(emptied).expect("removes the directory");
        scan::scan_root(&conn, &root).expect("walks it");
        taken(&conn, &ko, &[korean]);

        let books = settled(&mut conn);

        let series = now.split('/').next().expect("a directory");
        let shown = format!("{series}: {}", file_name(now));
        assert!(books.contains(&shown), "the fixture: {books:?}");
        let theirs = on_its_book(work, "Foo (1999)", first);
        assert_eq!(reads(&conn, 11), theirs, "{first}: {books:?}");
    }
}

/// One directory holds a title and a series named as a run of it, and no title
/// splits. A translation takes a number of the title alone, and its English goes
/// on reading the other name: the reader waits with the work, as a mover's does.
#[test]
fn a_translation_renumbered_beside_a_series_named_as_a_run_leaves_its_reader() {
    let [first, second] = ["Foo/Foo (1999) v01.cbz", "Foo/Foo v02.cbz"];
    let korean = "Foo/Foo (1999) v01 - Korean.cbz";
    let renumbered = "Foo/Foo v02 - Korean.cbz";
    let tree = crate::tests::tempdir("readers-translation-renumbered");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "a", &[first, second], None);
    derived(&conn);
    let ko = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    let work = read_by(&conn, 11, korean);
    assert_eq!(work, read_by(&conn, 12, first), "the fixture");
    std::fs::rename(ko.path.join(korean), ko.path.join(renumbered)).expect("renumbers it");
    scan::scan_root(&conn, &ko).expect("walks it");

    let books = settled(&mut conn);

    let joined = format!("Foo: {}, {}", file_name(second), file_name(renumbered));
    assert!(books.contains(&joined), "the fixture: {books:?}");
    assert_eq!(reads(&conn, 11), on_its_book(work, "Foo (1999)", korean));
    assert_eq!(reads(&conn, 12), on_its_book(work, "Foo (1999)", first));
}

/// The Korean of 2002's volume 2 is left as its English goes in the scan that
/// gives the title's row to 2014. It has no run of its own, so its series is
/// the title's, a new row.
#[test]
fn a_translation_left_by_a_split_keeps_its_reader() {
    let tree = crate::tests::tempdir("readers-translation");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    let work = read_by(&conn, 11, korean);
    assert_eq!(work, read_by(&conn, 12, EARLY[1]), "the fixture");
    taken(&conn, &early, &[EARLY[1]]);
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(reads(&conn, 11), on_its_book(work, "X-Force", korean));
}

/// The English of 2002's volume 2 is rewritten in the scan that gives the
/// title's row to 2014. Its work is keyed by the English, so the Korean, whose
/// group is written first, leaves it.
#[test]
fn a_translation_takes_no_reader_in_a_split() {
    let tree = crate::tests::tempdir("readers-translation-first");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    derived(&conn);
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    let work = read_by(&conn, 11, EARLY[1]);
    assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
    rewritten(&conn, &early, EARLY[1]);
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2002)", EARLY[1])
    );
}

/// 2002's volume 2 and its Korean are one work, keyed by whichever was scanned
/// first. As the title splits, that one keeps the work and the other's reader
/// goes with their file to its new one, on the page they were on; and back, as
/// the title stops splitting. The English is rewritten in either scan or in
/// none, and an early pass may write its new work before the full derive.
#[test]
fn a_volume_that_leaves_its_translation_in_a_split_takes_its_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    for korean_first in [true, false] {
        for (changed, early_passes) in [
            (None, false),
            (None, true),
            (Some("splits"), false),
            (Some("splits"), true),
            (Some("joins"), false),
        ] {
            let tree = crate::tests::tempdir("readers-translation-keyed");
            let library = Library::open_in_memory().expect("open");
            let mut conn = library.conn();
            let ko = shelved_in(&conn, tree.path(), "ko", &["Comics"], Some("ko"));
            if korean_first {
                added(&conn, &ko, &[korean]);
                derived(&conn);
            }
            let early = walked(&conn, tree.path(), "a", &EARLY, None);
            let later = walked(&conn, tree.path(), "b", &LATER, None);
            derived(&conn);
            if !korean_first {
                added(&conn, &ko, &[korean]);
                derived(&conn);
            }
            let work = read_by(&conn, 11, EARLY[1]);
            assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
            let place = &crate::state::progress(&conn, work, 11).expect("reads the place")[0];
            let second = crate::Progress {
                edition: place.edition.clone(),
                slot: 1,
            };
            crate::state::put_progress(&conn, work, 11, &second).expect("turns the page");
            let case = format!(
                "the Korean first: {korean_first}, rewritten as it {changed:?}, early: {early_passes}"
            );
            if changed == Some("splits") {
                rewritten(&conn, &early, EARLY[1]);
            }
            added(&conn, &early, &[THIRD_OF_2002]);
            added(&conn, &later, &[FIRST_OF_2014]);
            if early_passes {
                assert!(!filled(&conn).is_empty(), "the fixture");
            }

            let books = settled(&mut conn);

            let place = |work: i64| {
                crate::state::progress(&conn, work, 11).expect("reads the place")[0].slot
            };
            let (english, translated) = (reads(&conn, 11), reads(&conn, 12));
            let of_2002 = on_its_book(english[0].0, "X-Force (2002)", EARLY[1]);
            assert_eq!(english, of_2002, "{case}: {books:?}");
            assert_eq!(place(english[0].0), 1, "{case}");
            let of_ko = on_its_book(translated[0].0, "X-Force", korean);
            assert_eq!(translated, of_ko, "{case}: {books:?}");
            let kept = if korean_first { translated } else { english };
            assert_eq!(kept[0].0, work, "{case}");
            if changed == Some("joins") {
                rewritten(&conn, &early, EARLY[1]);
            }
            taken(&conn, &early, &[THIRD_OF_2002]);
            taken(&conn, &later, &[FIRST_OF_2014]);

            let books = settled(&mut conn);

            let place = |work: i64| {
                crate::state::progress(&conn, work, 11).expect("reads the place")[0].slot
            };
            assert_eq!(
                rows(&conn)
                    .iter()
                    .filter(|(_, name)| name == "X-Force")
                    .count(),
                1
            );
            let one = reads(&conn, 11)[0].0;
            let english = on_its_book(one, "X-Force", EARLY[1]);
            assert_eq!(reads(&conn, 11), english, "back, {case}: {books:?}");
            assert_eq!(place(one), 1, "back, {case}");
            let translated = on_its_book(one, "X-Force", korean);
            assert_eq!(reads(&conn, 12), translated, "back, {case}: {books:?}");
        }
    }
}

/// 2002's volume 2 joined a work its Korean had made, then took volume 1's
/// number, and another file took its own and its readers. The split parts that
/// one from the Korean, and they go with it, though their rows name the file
/// they opened, which has a work too.
#[test]
fn readers_shown_another_book_of_their_number_go_with_it_in_a_split() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let [renumbered, other] = [
        "X-Force/X-Force v01 - Again (2002).cbz",
        "X-Force/X-Force v02 - Again (2003).cbz",
    ];
    let tree = crate::tests::tempdir("readers-shown-another");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let ko = shelved_in(&conn, tree.path(), "ko", &["Comics"], Some("ko"));
    added(&conn, &ko, &[korean]);
    derived(&conn);
    let [early, later] = x_force_whole(&conn, tree.path());
    let work = read_by(&conn, 11, EARLY[1]);
    std::fs::rename(early.path.join(EARLY[1]), early.path.join(renumbered)).expect("renames it");
    added(&conn, &early, &[other]);
    settled(&mut conn);
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force", other),
        "the fixture"
    );
    added(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let of_2002 = on_its_book(read[0].0, "X-Force (2002)", other);
    assert_eq!(read, of_2002, "{books:?}");
}

/// 2002's volume 2 joined a work its Korean had made, and the title splits while
/// the Korean is gone, so the work is 2002's. The Korean comes back as another
/// work's. The English is rewritten then: its work still names the Korean as its
/// hub, but is keyed by the English.
#[test]
fn a_work_a_split_took_from_its_translation_is_the_books_that_kept_it() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let tree = crate::tests::tempdir("readers-hub-gone");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let ko = shelved_in(&conn, tree.path(), "ko", &["Comics"], Some("ko"));
    added(&conn, &ko, &[korean]);
    derived(&conn);
    let [early, later] = x_force_whole(&conn, tree.path());
    let work = read_by(&conn, 11, EARLY[1]);
    taken(&conn, &ko, &[korean]);
    derived(&conn);
    added(&conn, &later, &[FIRST_OF_2014]);
    settled(&mut conn);
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2002)", EARLY[1]),
        "the fixture"
    );
    rewritten(&conn, &ko, korean);
    settled(&mut conn);
    rewritten(&conn, &early, EARLY[1]);

    let books = settled(&mut conn);

    let of_2002 = on_its_book(work, "X-Force (2002)", EARLY[1]);
    assert_eq!(reads(&conn, 11), of_2002, "{books:?}");
}

/// 2002's volume 2 is put in 2014's directory, beside a longer book of the number
/// its new name gives or its own does, in a title of two runs or in the scan that
/// splits it. That book hides it, and is none its reader opened: they wait with
/// their own, and are on their file once it is back.
#[test]
fn a_volume_hidden_by_another_runs_book_leaves_its_reader() {
    let [second, fifth] = [
        "X-Force/X-Force v02 (2015).cbz",
        "X-Force/X-Force v05 (2016).cbz",
    ];
    let again = "X-Force/X-Force v05 - Again (2016).cbz";
    for (longer, now, splits_then) in [
        (fifth, again, false),
        (second, EARLY[1], false),
        (fifth, again, true),
    ] {
        let tree = crate::tests::tempdir("readers-volume-hidden");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let early = walked(&conn, tree.path(), "a", &EARLY, None);
        archives(&tree.path().join("b"), &[longer], 4);
        let later = walked(&conn, tree.path(), "b", &[], None);
        if !splits_then {
            added(&conn, &later, &[FIRST_OF_2014]);
        }
        derived(&conn);
        let work = read_by(&conn, 11, EARLY[1]);
        let other = read_by(&conn, 12, longer);
        if splits_then {
            added(&conn, &later, &[FIRST_OF_2014]);
        }
        moved(&conn, (&early, EARLY[1]), (&later, now));

        let books = settled(&mut conn);

        let case = format!("beside {longer} as {now}, the title splitting then: {splits_then}");
        let hiding = format!("{}, hiding {}", file_name(longer), file_name(now));
        let hidden = books.iter().any(|book| book.ends_with(&hiding));
        assert!(hidden, "the fixture, {case}: {books:?}");
        let theirs = on_its_book(work, "X-Force (2002)", EARLY[1]);
        assert_eq!(reads(&conn, 11), theirs, "{case}: {books:?}");
        moved(&conn, (&later, now), (&early, EARLY[1]));

        let books = settled(&mut conn);

        assert_eq!(reads(&conn, 11), theirs, "back, {case}: {books:?}");
        let theirs = on_its_book(other, "X-Force (2014)", longer);
        assert_eq!(reads(&conn, 12), theirs, "back, {case}: {books:?}");
    }
}

/// 2002's volume 2 joins 2014's volume 5 in a directory of another library, which
/// shows it as an edition of its own beside the longer book, though the switch that
/// shows each copy is off. Its reader goes to that edition, which shows their file,
/// and is on their own work again once the file is back.
#[test]
fn a_volume_shown_as_another_runs_copy_takes_its_reader() {
    let longer = "X-Force/X-Force v05 (2016).cbz";
    let now = "X-Force/X-Force v05 - Again (2016).cbz";
    let tree = crate::tests::tempdir("readers-volume-copy");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = shelved_in(&conn, tree.path(), "a", &["Comics"], None);
    added(&conn, &early, &EARLY);
    archives(&tree.path().join("b"), &[longer], 4);
    let later = shelved_in(&conn, tree.path(), "b", &["Comics"], None);
    added(&conn, &later, &[FIRST_OF_2014]);
    let kids = shelved_in(&conn, tree.path(), "c", &["Kids"], None);
    added(&conn, &kids, &["X-Force/X-Force v01 - Again (2014).cbz"]);
    derived(&conn);
    spares::reading(&conn, 11, EARLY[1], 1);
    spares::reading(&conn, 12, longer, 1);
    let theirs = reads(&conn, 11);
    let others = reads(&conn, 12);
    let their_page = spares::both("X-Force (2002) raw", EARLY[1], 1);
    let others_page = spares::both("X-Force (2014) raw", longer, 1);
    assert_eq!(spares::opens(&conn, 11), their_page, "the fixture");
    assert_eq!(spares::opens(&conn, 12), others_page, "the fixture");
    moved(&conn, (&early, EARLY[1]), (&kids, now));

    settled(&mut conn);

    let shown = spares::both("X-Force (2014) raw-2", now, 1);
    assert_eq!(spares::opens(&conn, 11), shown);
    assert_eq!(reads(&conn, 11)[0].0, others[0].0, "the longer book's work");
    assert_eq!(spares::opens(&conn, 12), others_page);
    assert_eq!(reads(&conn, 12), others);
    moved(&conn, (&kids, now), (&early, EARLY[1]));

    settled(&mut conn);

    assert_eq!(spares::opens(&conn, 11), their_page, "back");
    assert_eq!(reads(&conn, 11), theirs, "back");
    assert_eq!(spares::opens(&conn, 12), others_page, "back");
    assert_eq!(reads(&conn, 12), others, "back");
}

/// 2002's volume 2 and its Korean are one work until the title splits, and the
/// split ends as 2002's directory is emptied: into 2014's, whose book is
/// renumbered or gone, or into a new one. The English reader goes with their file,
/// back to one work with the Korean. A directory whose name differs from the run's
/// by case alone gave no series its name: only the split did.
#[test]
fn a_volume_moved_as_its_title_stops_splitting_takes_its_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    for (dir, korean_first) in [
        ("X-Force", true),
        ("X-Force", false),
        ("x-force (2002)", true),
    ] {
        for (renumbered, onto_new) in [(true, false), (false, false), (false, true)] {
            let tree = crate::tests::tempdir("readers-split-emptied");
            let library = Library::open_in_memory().expect("open");
            let mut conn = library.conn();
            let ko = shelved_in(&conn, tree.path(), "ko", &["Comics"], Some("ko"));
            if korean_first {
                added(&conn, &ko, &[korean]);
                derived(&conn);
            }
            let of_2002 = EARLY.map(|file| format!("{dir}/{}", file_name(file)));
            let early = walked(&conn, tree.path(), "a", &[&of_2002[1]], None);
            derived(&conn);
            added(&conn, &ko, &[korean]);
            derived(&conn);
            let work = read_by(&conn, 11, EARLY[1]);
            assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
            added(&conn, &early, &[&of_2002[0]]);
            let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
            settled(&mut conn);
            let read = reads(&conn, 11);
            let parted = on_its_book(read[0].0, "X-Force (2002)", EARLY[1]);
            assert_eq!(read, parted, "the fixture");
            if renumbered {
                moved(&conn, (&later, FIRST_OF_2014), (&later, LATER[0]));
            } else {
                taken(&conn, &later, &[FIRST_OF_2014]);
            }
            for file in &of_2002 {
                let name = file_name(file);
                if onto_new {
                    let now = format!("New/X-Force/{name}");
                    moved(&conn, (&early, file), (&early, &now));
                } else {
                    let now = format!("X-Force/{name}");
                    moved(&conn, (&early, file), (&later, &now));
                }
            }

            let books = settled(&mut conn);

            let case = format!(
                "out of {dir}, the Korean first: {korean_first}, 2014's renumbered: \
                 {renumbered}, into a new directory: {onto_new}, {books:?}"
            );
            let one = format!("X-Force: {}, {}", file_name(EARLY[1]), file_name(korean));
            assert!(books.contains(&one), "the fixture, {case}");
            let read = reads(&conn, 12);
            assert_eq!(read, on_its_book(read[0].0, "X-Force", korean), "{case}");
            let theirs = on_its_book(read[0].0, "X-Force", EARLY[1]);
            assert_eq!(reads(&conn, 11), theirs, "{case}");
        }
    }
}

/// As before, but what the rules read where 2002's volume 2 was says a split put it
/// in its run, though a file still reads that series, from a directory named so.
/// Or the title was read from beside another file, both gone from there now: a
/// number before each is a reading order's by the two. A library around theirs holds
/// no such book, so it reads no order there.
#[test]
fn a_volume_is_read_where_it_was_as_its_title_stops_splitting() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let ordered = [
        "X-Force/1. X-Force v01 (2002).cbz",
        "X-Force/2. X-Force v02 (2003).cbz",
    ];
    let named_so = "X-Force (2002)/X-Force v07 (2008).cbz";
    for (root, of_2002, beside) in [("a", EARLY, Some(named_so)), ("shelf/a", ordered, None)] {
        let tree = crate::tests::tempdir("readers-read-where-it-was");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        derived(&conn);
        if let Some((outer, _)) = root.split_once('/') {
            shelved_in(&conn, tree.path(), outer, &["Shelf"], None);
        }
        let early = walked(&conn, tree.path(), root, &of_2002, None);
        walked(&conn, tree.path(), "c", beside.as_slice(), None);
        derived(&conn);
        let work = read_by(&conn, 11, of_2002[1]);
        assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
        let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
        settled(&mut conn);
        let read = reads(&conn, 11);
        let parted = on_its_book(read[0].0, "X-Force (2002)", of_2002[1]);
        assert_eq!(read, parted, "the fixture");
        moved(&conn, (&later, FIRST_OF_2014), (&later, LATER[0]));
        for file in of_2002 {
            moved(&conn, (&early, file), (&later, file));
        }

        let books = settled(&mut conn);

        let one = format!("X-Force: {}, {}", file_name(of_2002[1]), file_name(korean));
        assert!(books.contains(&one), "the fixture: {books:?}");
        let theirs = on_its_book(work, "X-Force", of_2002[1]);
        assert_eq!(reads(&conn, 11), theirs, "{books:?}");
        assert_eq!(
            reads(&conn, 12),
            on_its_book(work, "X-Force", korean),
            "{books:?}"
        );
    }
}

/// No title splits. A volume leaves its translation, whose series is named as a run
/// by a directory or by an admin who filed the two there. Its reader waits with the
/// work, as a mover's does, and no later derive calls them.
#[test]
fn a_volume_that_leaves_its_translation_with_no_split_leaves_its_reader() {
    let named_so = [
        "X-Force (2002)/X-Force v02 (2003).cbz",
        "X-Force (2002)/X-Force v02 - Korean (2003).cbz",
    ];
    let filed = [EARLY[1], "X-Force/X-Force v02 - Korean (2003).cbz"];
    for ([english, korean], now, is_filed) in [
        (named_so, EARLY[1], false),
        (filed, "X-Force/X-Force v03 (2004).cbz", true),
    ] {
        let tree = crate::tests::tempdir("readers-no-split-left");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        derived(&conn);
        let root = walked(&conn, tree.path(), "a", &[english, LATER[2]], None);
        derived(&conn);
        if is_filed {
            an_admin_files(&conn, &file_name(korean), "X-Force (2002)");
            derived(&conn);
        }
        let work = read_by(&conn, 11, english);
        assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
        moved(&conn, (&root, english), (&root, now));

        let books = settled(&mut conn);

        let shown = format!("X-Force: {}", file_name(now));
        assert!(books.contains(&shown), "the fixture: {books:?}");
        let left = on_its_book(work, "X-Force (2002)", english);
        assert_eq!(reads(&conn, 11), left, "{books:?}");
        added(&conn, &root, &[LATER[1]]);

        let books = settled(&mut conn);

        assert_eq!(reads(&conn, 11), left, "later: {books:?}");
        let theirs = on_its_book(work, "X-Force (2002)", korean);
        assert_eq!(reads(&conn, 12), theirs, "{books:?}");
    }
}

/// A volume and its Korean are one work, keyed by the Korean, and another copy of
/// the volume comes in the scan that splits the title, beside it or in another
/// directory of its run, or is what splits it. The copy hides the file where it
/// was, so its reader goes with it to the work of their run, as they stay on the
/// one work of a title that doesn't split, and is on their file once the copy goes.
#[test]
fn a_volume_hidden_by_a_copy_as_its_title_splits_takes_its_reader() {
    let second = "X-Force/X-Force v02 - Korean (2003).cbz";
    let first = "X-Force/X-Force v01 - Korean (2014).cbz";
    let [again, elsewhere, of_2014] = [
        "X-Force/X-Force v02 - Again (2003).cbz",
        "X-Force (2002)/X-Force v02 - Again (2003).cbz",
        "X-Force/X-Force v01 - Again (2014).cbz",
    ];
    let of_2002 = "X-Force (2002)";
    for (korean, theirs, (copy, pages), beside, other, run) in [
        (
            second,
            EARLY[1],
            (again, 4),
            &EARLY[..1],
            FIRST_OF_2014,
            of_2002,
        ),
        (
            second,
            again,
            (EARLY[1], 2),
            &EARLY[..1],
            FIRST_OF_2014,
            of_2002,
        ),
        (
            second,
            EARLY[1],
            (elsewhere, 4),
            &EARLY[..1],
            FIRST_OF_2014,
            of_2002,
        ),
        (
            first,
            of_2014,
            (FIRST_OF_2014, 4),
            &[],
            EARLY[0],
            "X-Force (2014)",
        ),
    ] {
        for early_passes in [false, true] {
            let tree = crate::tests::tempdir("readers-copy-as-it-splits");
            let library = Library::open_in_memory().expect("open");
            let mut conn = library.conn();
            walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
            derived(&conn);
            let root = walked(&conn, tree.path(), "a", &[theirs], None);
            derived(&conn);
            let work = read_by(&conn, 11, theirs);
            assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
            archives(&root.path, &[copy], pages);
            added(&conn, &root, beside);
            walked(&conn, tree.path(), "b", &[other], None);
            if early_passes {
                filled(&conn);
            }

            let books = settled(&mut conn);

            let case = format!("{theirs} behind {copy}, early: {early_passes}");
            let hiding = format!("{run}: {}, hiding {}", file_name(copy), file_name(theirs));
            assert!(books.contains(&hiding), "the fixture, {case}: {books:?}");
            let read = reads(&conn, 11);
            assert_eq!(read, on_its_book(read[0].0, run, copy), "{case}: {books:?}");
            taken(&conn, &root, &[copy]);

            let books = settled(&mut conn);

            let theirs = on_its_book(read[0].0, run, theirs);
            assert_eq!(reads(&conn, 11), theirs, "shown, {case}: {books:?}");
            let translated = on_its_book(work, "X-Force", korean);
            assert_eq!(reads(&conn, 12), translated, "{case}: {books:?}");
        }
    }
}

/// 2002's volume 2 goes behind a longer book of 2014 in the scan that splits the
/// title. Its work is its Korean's, and its reader waits there through a later scan
/// and is on their file in the scan that shows it. The file is a book of 2014's
/// number then, or back in its run. Or another file came where it was, behind a
/// copy of its own, which leaves the reader's work no edition for them.
#[test]
fn a_volume_shown_again_after_its_title_split_calls_its_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let [longer, behind] = [LATER[2], "X-Force/X-Force v05 - Again (2015).cbz"];
    for (replaced, goes_back) in [(false, false), (false, true), (true, false)] {
        let tree = crate::tests::tempdir("readers-shown-again");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        derived(&conn);
        let early = walked(&conn, tree.path(), "a", &[EARLY[1]], None);
        archives(&tree.path().join("b"), &[longer], 4);
        let later = walked(&conn, tree.path(), "b", &[], None);
        derived(&conn);
        let work = read_by(&conn, 11, EARLY[1]);
        assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
        moved(&conn, (&early, EARLY[1]), (&later, behind));
        added(&conn, &early, &EARLY[..1]);
        added(&conn, &later, &[FIRST_OF_2014]);

        let books = settled(&mut conn);

        let hiding = format!(
            "X-Force (2014): {}, hiding {}",
            file_name(longer),
            file_name(behind)
        );
        assert!(books.contains(&hiding), "the fixture: {books:?}");
        let waits = on_its_book(work, "X-Force", EARLY[1]);
        assert_eq!(reads(&conn, 11), waits, "{books:?}");
        if replaced {
            archives(&early.path, &["X-Force/X-Force v02 - Again (2003).cbz"], 4);
            rewritten(&conn, &early, EARLY[1]);
        }
        added(&conn, &later, &[LATER[0]]);

        let books = settled(&mut conn);

        let left = if replaced { "" } else { EARLY[1] };
        let waits = on_its_book(work, "X-Force", left);
        assert_eq!(reads(&conn, 11), waits, "the scan after it: {books:?}");
        let (run, now) = if goes_back {
            moved(&conn, (&later, behind), (&early, EARLY[1]));
            ("X-Force (2002)", EARLY[1])
        } else {
            taken(&conn, &later, &[longer]);
            ("X-Force (2014)", behind)
        };

        let books = settled(&mut conn);

        let read = reads(&conn, 11);
        assert_eq!(read, on_its_book(read[0].0, run, now), "{books:?}");
        let translated = on_its_book(work, "X-Force", korean);
        assert_eq!(reads(&conn, 12), translated, "{books:?}");
    }
}

/// A longer book of 2014's hides another of its number, whose reader stays with the
/// work, and then takes the work to 2002's directory. The one it hid is shown again
/// where it was, with the bytes it had or others, and its reader is on it.
#[test]
fn a_volume_shown_as_the_book_that_hid_it_leaves_takes_its_reader() {
    let longer = "X-Force/X-Force v05 - Again (2015).cbz";
    for is_rewritten in [false, true] {
        let tree = crate::tests::tempdir("readers-hider-leaves");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        added(&conn, &later, &[FIRST_OF_2014]);
        settled(&mut conn);
        let work = read_by(&conn, 11, LATER[2]);
        archives(&later.path, &[longer], 4);
        scan::scan_root(&conn, &later).expect("walks it");
        settled(&mut conn);
        let hidden = on_its_book(work, "X-Force (2014)", longer);
        assert_eq!(reads(&conn, 11), hidden, "the fixture");
        moved(&conn, (&later, longer), (&early, longer));
        if is_rewritten {
            rewritten(&conn, &later, LATER[2]);
        }

        let books = settled(&mut conn);

        let gone = format!("X-Force (2002): {}", file_name(longer));
        assert!(books.contains(&gone), "the fixture: {books:?}");
        let read = reads(&conn, 11);
        let theirs = on_its_book(read[0].0, "X-Force (2014)", LATER[2]);
        assert_eq!(read, theirs, "rewritten: {is_rewritten}, {books:?}");
    }
}

/// A longer copy hides 2002's volume 2, and the two go to 2014's directory as the
/// title stops splitting, onto the work of their Korean. The reader goes there with
/// the copy that hides their file, and is on the file once that goes.
#[test]
fn a_volume_hidden_already_as_its_title_stops_splitting_takes_its_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let longer = "X-Force/X-Force v02 - Again (2003).cbz";
    let tree = crate::tests::tempdir("readers-hidden-already");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    let early = walked(&conn, tree.path(), "a", &EARLY, None);
    let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    let work = read_by(&conn, 11, EARLY[1]);
    let translated = read_by(&conn, 12, korean);
    assert_ne!(work, translated, "the fixture");
    archives(&early.path, &[longer], 4);
    scan::scan_root(&conn, &early).expect("walks it");
    settled(&mut conn);
    let hidden = on_its_book(work, "X-Force (2002)", longer);
    assert_eq!(reads(&conn, 11), hidden, "the fixture");
    moved(&conn, (&later, FIRST_OF_2014), (&later, LATER[0]));
    for file in EARLY.into_iter().chain([longer]) {
        moved(&conn, (&early, file), (&later, file));
    }

    let books = settled(&mut conn);

    let hidden = on_its_book(translated, "X-Force", longer);
    assert_eq!(reads(&conn, 11), hidden, "{books:?}");
    taken(&conn, &later, &[longer]);

    let books = settled(&mut conn);

    let theirs = on_its_book(translated, "X-Force", EARLY[1]);
    assert_eq!(reads(&conn, 11), theirs, "{books:?}");
}

/// A rule joins the runs of a title whose English and Korean the split parted. What
/// it reads now is what tells whether a split put a book in its run, so the reader
/// goes with their file to the work of the two.
#[test]
fn a_rule_that_joins_the_runs_takes_their_readers() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let tree = crate::tests::tempdir("readers-rule-joins");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    walked(&conn, tree.path(), "a", &EARLY, None);
    walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    let work = read_by(&conn, 11, EARLY[1]);
    let translated = read_by(&conn, 12, korean);
    assert_ne!(work, translated, "the fixture");
    a_rule_files_in_x_force(&conn, "X-Force");

    let books = settled(&mut conn);

    let one = format!("X-Force: {}, {}", file_name(EARLY[1]), file_name(korean));
    assert!(books.contains(&one), "the fixture: {books:?}");
    let theirs = on_its_book(translated, "X-Force", EARLY[1]);
    assert_eq!(reads(&conn, 11), theirs, "{books:?}");
}

/// 2002's volume 2 and its Korean are one work, keyed by the English, which takes it
/// to its run as the title splits. A longer copy hides the English and goes, and
/// the reader is on their file again.
#[test]
fn a_volume_whose_longer_copy_comes_and_goes_after_a_split_keeps_its_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let longer = "X-Force/X-Force v02 - Again (2003).cbz";
    let tree = crate::tests::tempdir("readers-copy-goes");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &[EARLY[1]], None);
    derived(&conn);
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    let work = read_by(&conn, 11, EARLY[1]);
    assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
    added(&conn, &early, &EARLY[..1]);
    walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    archives(&early.path, &[longer], 4);
    scan::scan_root(&conn, &early).expect("walks it");
    settled(&mut conn);
    let hidden = on_its_book(work, "X-Force (2002)", longer);
    assert_eq!(reads(&conn, 11), hidden, "the fixture");
    taken(&conn, &early, &[longer]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2002)", EARLY[1]);
    assert_eq!(read, theirs, "{books:?}");
    let read = reads(&conn, 12);
    let theirs = on_its_book(read[0].0, "X-Force", korean);
    assert_eq!(read, theirs, "{books:?}");
}

/// A work takes its series from its hub's file. The Korean one keys it and moves to a
/// directory named as a run, with no split. The English reads the plain title still,
/// which is no sign of one, so its reader stays, and is on the file once that goes
/// there too.
#[test]
fn a_translation_moved_to_a_directory_named_as_a_run_moves_no_reader() {
    let [korean, renamed] = [
        "Foo/Foo v03 - Korean.cbz",
        "Foo (1999)/Foo (1999) v03 - Korean.cbz",
    ];
    let [english, followed] = ["Foo/Foo v03.cbz", "Foo (1999)/Foo (1999) v03.cbz"];
    let tree = crate::tests::tempdir("readers-hub-moves");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let translated = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    let root = walked(&conn, tree.path(), "a", &[english], None);
    derived(&conn);
    let work = read_by(&conn, 11, english);
    assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
    moved(&conn, (&translated, korean), (&translated, renamed));

    let books = settled(&mut conn);

    let theirs = on_its_book(work, "Foo (1999)", english);
    assert_eq!(reads(&conn, 11), theirs, "{books:?}");
    let theirs = on_its_book(work, "Foo (1999)", renamed);
    assert_eq!(reads(&conn, 12), theirs, "{books:?}");
    moved(&conn, (&root, english), (&root, followed));

    let books = settled(&mut conn);

    let theirs = on_its_book(work, "Foo (1999)", followed);
    assert_eq!(reads(&conn, 11), theirs, "{books:?}");
}

/// The same with a rule that files the English alone in a series named as a run. The
/// Korean is on that work still, and reads the plain title.
#[test]
fn a_rule_that_files_one_language_in_a_run_moves_no_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let tree = crate::tests::tempdir("readers-rule-one-language");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "a", &[EARLY[1]], None);
    derived(&conn);
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    let work = read_by(&conn, 11, EARLY[1]);
    assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
    a_rule_files(&conn, "X-Force v0[12] .200[23]", "X-Force (2002)");

    let books = settled(&mut conn);

    let theirs = on_its_book(work, "X-Force (2002)", EARLY[1]);
    assert_eq!(reads(&conn, 11), theirs, "{books:?}");
    let theirs = on_its_book(work, "X-Force (2002)", korean);
    assert_eq!(reads(&conn, 12), theirs, "{books:?}");
}

/// An admin files 2002's volume 2 in its run, and the title stops splitting as the
/// file is rewritten, or goes to another directory. The Korean's work has it then,
/// and the filed one no file.
#[test]
fn a_filed_work_left_with_no_file_keeps_no_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    for is_rewritten in [true, false] {
        let tree = crate::tests::tempdir("readers-filed-emptied");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        derived(&conn);
        let early = walked(&conn, tree.path(), "a", &EARLY, None);
        let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
        settled(&mut conn);
        let filed = read_by(&conn, 11, EARLY[1]);
        let translated = read_by(&conn, 12, korean);
        assert_ne!(filed, translated, "the fixture");
        an_admin_files(&conn, &file_name(EARLY[1]), "X-Force (2002)");
        settled(&mut conn);
        if is_rewritten {
            taken(&conn, &later, &[FIRST_OF_2014]);
            rewritten(&conn, &early, EARLY[1]);
        } else {
            moved(&conn, (&later, FIRST_OF_2014), (&later, LATER[0]));
            for file in EARLY {
                moved(&conn, (&early, file), (&later, file));
            }
        }

        let books = settled(&mut conn);

        let case = format!("rewritten: {is_rewritten}, {books:?}");
        let theirs = on_its_book(translated, "X-Force", EARLY[1]);
        assert_eq!(reads(&conn, 11), theirs, "{case}");
        let theirs = on_its_book(translated, "X-Force", korean);
        assert_eq!(reads(&conn, 12), theirs, "{case}");
    }
}

/// A longer copy hides 2002's volume 2, which is renumbered as the title stops
/// splitting, and its reader goes with it. Where an admin filed the work, which has
/// the copy still, it keeps its reader.
#[test]
fn a_filed_work_with_a_file_keeps_its_reader() {
    let longer = "X-Force/X-Force v02 - Again (2003).cbz";
    let renumbered = "X-Force/X-Force v05 (2003).cbz";
    for is_filed in [true, false] {
        let tree = crate::tests::tempdir("readers-filed-keeps");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let early = walked(&conn, tree.path(), "a", &EARLY, None);
        let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
        settled(&mut conn);
        let work = read_by(&conn, 11, EARLY[1]);
        archives(&early.path, &[longer], 4);
        scan::scan_root(&conn, &early).expect("walks it");
        settled(&mut conn);
        let hidden = on_its_book(work, "X-Force (2002)", longer);
        assert_eq!(reads(&conn, 11), hidden, "the fixture");
        if is_filed {
            an_admin_files(&conn, &file_name(longer), "X-Force (2002)");
        }
        taken(&conn, &later, &[FIRST_OF_2014]);
        moved(&conn, (&early, EARLY[1]), (&early, renumbered));

        let books = settled(&mut conn);

        let read = reads(&conn, 11);
        let theirs = if is_filed {
            on_its_book(work, "X-Force (2002)", longer)
        } else {
            on_its_book(read[0].0, "X-Force", renumbered)
        };
        assert_eq!(read, theirs, "filed: {is_filed}, {books:?}");
    }
}

/// A longer copy in a directory named as the run hides 2002's volume 2 as the title
/// splits. The copy reads the run by its directory's name, and the reader's own file
/// by the split, so the reader goes with theirs as that ends.
#[test]
fn a_volume_behind_a_directory_named_as_its_run_takes_its_reader_as_a_split_ends() {
    let longer = "X-Force (2002)/X-Force v02 - Again (2003).cbz";
    let tree = crate::tests::tempdir("readers-behind-a-named-run");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &EARLY, None);
    archives(&early.path, &[longer], 4);
    scan::scan_root(&conn, &early).expect("walks it");
    derived(&conn);
    let own = read_by(&conn, 11, EARLY[1]);
    let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);

    let books = settled(&mut conn);

    let hidden = format!(
        "X-Force (2002): {}, hiding {}",
        file_name(longer),
        file_name(EARLY[1])
    );
    assert!(books.contains(&hidden), "the fixture: {books:?}");
    let behind = on_its_book(own, "X-Force (2002)", longer);
    assert_eq!(reads(&conn, 11)[0].1, behind[0].1, "the fixture: {books:?}");
    taken(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force", EARLY[1]);
    assert_eq!(read, theirs, "{books:?}");
}

/// The other way about: the reader's file is the one in the directory named as the
/// run, and a longer copy the split files there hides it. The work goes with the copy
/// as the split ends, and the reader stays on theirs.
#[test]
fn a_volume_in_a_directory_named_as_a_run_keeps_its_reader_as_the_split_ends() {
    let theirs = "X-Force (2002)/X-Force v02 - Again (2003).cbz";
    let tree = crate::tests::tempdir("readers-in-a-named-run");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &[theirs], None);
    derived(&conn);
    let work = read_by(&conn, 11, theirs);
    archives(&early.path, &EARLY, 4);
    scan::scan_root(&conn, &early).expect("walks it");
    let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);

    let books = settled(&mut conn);

    let hidden = format!(
        "X-Force (2002): {}, hiding {}",
        file_name(EARLY[1]),
        file_name(theirs)
    );
    assert!(books.contains(&hidden), "the fixture: {books:?}");
    assert_eq!(reads(&conn, 11)[0].0, work, "the fixture: {books:?}");
    taken(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let own = on_its_book(read[0].0, "X-Force (2002)", theirs);
    assert_eq!(read, own, "{books:?}");
}

/// A split of one volume of 2003's and one of 2015's, which an admin files, ends. A
/// longer copy in a directory named as the run hides 2003's, so no book in the runs is
/// there by the split, and the reader's own file alone tells of it.
#[test]
fn a_volume_behind_the_one_book_of_its_run_takes_its_reader_as_a_split_ends() {
    let longer = "X-Force (2003)/X-Force v02 - Again (2003).cbz";
    let filed = "X-Force/X-Force v02 (2015).cbz";
    let tree = crate::tests::tempdir("readers-behind-the-one-book");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &EARLY[1..], None);
    let later = walked(&conn, tree.path(), "b", &[filed], None);
    settled(&mut conn);
    let work = read_by(&conn, 11, EARLY[1]);
    an_admin_files(&conn, &file_name(filed), "X-Force (2015)");
    archives(&early.path, &[longer], 4);
    scan::scan_root(&conn, &early).expect("walks it");
    settled(&mut conn);
    let hidden = on_its_book(work, "X-Force (2003)", longer);
    assert_eq!(reads(&conn, 11), hidden, "the fixture");
    taken(&conn, &later, &[filed]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force", EARLY[1]);
    assert_eq!(read, theirs, "{books:?}");
}

/// The reader's file is in a directory named as the run, behind a longer copy a split
/// files there. An admin files that work and 2015's, so what they show is asked for no
/// other work, and the path the copy had alone tells of the split. The copies go as it
/// ends, the reader's file is renumbered in that scan, and they are on its new work.
#[test]
fn a_volume_renumbered_as_the_copy_that_hid_it_goes_takes_its_reader() {
    let [theirs, renumbered] = [
        "X-Force (2003)/X-Force v02 - Again (2003).cbz",
        "X-Force (2003)/X-Force v05 (2003).cbz",
    ];
    let of_2015 = "X-Force/X-Force v02 (2015).cbz";
    let tree = crate::tests::tempdir("readers-renumbered-as-a-copy-goes");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &[theirs], None);
    derived(&conn);
    let work = read_by(&conn, 11, theirs);
    archives(&early.path, &EARLY[1..], 4);
    scan::scan_root(&conn, &early).expect("walks it");
    let later = walked(&conn, tree.path(), "b", &[of_2015], None);
    settled(&mut conn);
    let hidden = on_its_book(work, "X-Force (2003)", EARLY[1]);
    assert_eq!(reads(&conn, 11), hidden, "the fixture");
    an_admin_files(&conn, &file_name(EARLY[1]), "X-Force (2003)");
    an_admin_files(&conn, &file_name(of_2015), "X-Force (2015)");
    taken(&conn, &later, &[of_2015]);
    taken(&conn, &early, &EARLY[1..]);
    moved(&conn, (&early, theirs), (&early, renumbered));

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let own = on_its_book(read[0].0, "X-Force (2003)", renumbered);
    assert_eq!(read, own, "{books:?}");
}

/// 2002's volume 1 is in one work with a translation from a directory named as the
/// run, which the work stays with as the split ends. The volume leaves for the title's
/// own row, and its reader goes with it.
#[test]
fn a_volume_leaving_a_translation_in_a_directory_named_as_its_run_takes_its_reader() {
    let korean = "X-Force (2002)/X-Force v01 - Korean (2002).cbz";
    let tree = crate::tests::tempdir("readers-leaving-a-translation");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    derived(&conn);
    walked(&conn, tree.path(), "a", &EARLY, None);
    let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    let work = read_by(&conn, 11, EARLY[0]);
    assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
    taken(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force", EARLY[0]);
    assert_eq!(read, theirs, "{books:?}");
    let korean = on_its_book(work, "X-Force (2002)", korean);
    assert_eq!(reads(&conn, 12), korean, "{books:?}");
}

/// A translation is in the title's own row while the title splits. It is renumbered as
/// the split ends, to a volume whose work it joins, and its reader goes with it.
#[test]
fn a_translation_renumbered_as_a_split_ends_takes_its_reader() {
    let [korean, renumbered] = [
        "X-Force/X-Force v03 - Korean (2004).cbz",
        "X-Force/X-Force v01 - Korean (2004).cbz",
    ];
    let tree = crate::tests::tempdir("readers-of-a-renumbered-translation");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let translated = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    walked(&conn, tree.path(), "a", &EARLY, None);
    let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    read_by(&conn, 11, korean);
    taken(&conn, &later, &[FIRST_OF_2014]);
    moved(&conn, (&translated, korean), (&translated, renumbered));

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force", renumbered);
    assert_eq!(read, theirs, "{books:?}");
}

/// 2014's volume 3 is a copy of 2002's, hidden by it in one work. As the title splits
/// that work folds into the translation's in a directory named as 2002's run, and the
/// copy's reader goes to 2014's in the same derive.
#[test]
fn a_reader_of_a_hidden_copy_goes_to_its_run_as_its_work_folds() {
    let korean = "X-Force (2002)/X-Force v03 - Korean (2004).cbz";
    let copy = "X-Force/X-Force v03 - Again (2004).cbz";
    let tree = crate::tests::tempdir("readers-of-a-folded-work");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    walked(&conn, tree.path(), "b", &[copy], None);
    settled(&mut conn);
    let work = read_by(&conn, 11, copy);
    walked(&conn, tree.path(), "a", &[EARLY[0], THIRD_OF_2002], None);
    settled(&mut conn);
    assert_eq!(work, read_by(&conn, 12, THIRD_OF_2002), "the fixture");
    walked(
        &conn,
        tree.path(),
        "c",
        &["X-Force/X-Force v01 (2030).cbz"],
        None,
    );

    derived(&conn);

    let books = books(&conn);
    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2004)", copy);
    assert_eq!(read, theirs, "{books:?}");
    let read = reads(&conn, 12);
    let theirs = on_its_book(read[0].0, "X-Force (2002)", THIRD_OF_2002);
    assert_eq!(read, theirs, "{books:?}");
}

/// The split of 2015's volume 2 and 2031's ends as 2031's moves to 2015's directory,
/// and leaves its work in its run. Both files then move on, out of a translation's
/// work. The title does not split, so no reader is moved a derive late ([`settled`]).
#[test]
fn a_book_left_in_a_run_by_a_split_that_ended_moves_no_reader() {
    let [early, late] = [
        "X-Force/X-Force v02 (2015).cbz",
        "X-Force/X-Force v02 (2031).cbz",
    ];
    let [early_now, late_now] = [
        "X-Force (2002)/X-Force v02 (2015).cbz",
        "X-Force (2002)/X-Force v02 (2031).cbz",
    ];
    let korean = ["X-Force/X-Force v02 - Korean (2003).cbz"];
    let tree = crate::tests::tempdir("readers-of-a-split-that-ended");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "ko", &korean, Some("ko"));
    let b = walked(&conn, tree.path(), "b", &[early], None);
    let c = walked(&conn, tree.path(), "c", &[late], None);
    settled(&mut conn);
    read_by(&conn, 11, early);
    read_by(&conn, 12, late);
    moved(&conn, (&c, late), (&b, late));
    settled(&mut conn);
    moved(&conn, (&b, late), (&c, late_now));
    moved(&conn, (&b, early), (&c, early_now));

    let books = settled(&mut conn);

    let left = "X-Force (2031): X-Force v02 (2031).cbz".to_owned();
    assert!(books.contains(&left), "the fixture: {books:?}");
}

/// 2002's volume 2 goes as the split of its title ends, or goes behind volume 1, and
/// its work stays in the run. The next scan finds it a translation there but not
/// that volume, which is still gone, or rewritten where it is, its old name another
/// book's or nobody's. The title does not split, so volume 1's reader is left where
/// its translation goes and not moved a derive late ([`settled`]).
#[test]
fn a_volume_that_left_a_run_as_its_split_ended_moves_no_reader_later() {
    let [named, korean, renumbered] = [
        "X-Force (2002)/X-Force v02 - Korean (2003).cbz",
        "X-Force/X-Force v01 - Korean (2002).cbz",
        "X-Force/X-Force v03 - Korean (2004).cbz",
    ];
    let behind = "X-Force/X-Force v01 - Again (2002).cbz";
    for rewritten_later in [&[][..], &[behind], &[behind, EARLY[1]]] {
        let tree = crate::tests::tempdir("readers-of-a-volume-that-left");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        archives(&tree.path().join("a"), &EARLY[..1], 4);
        let early = walked(&conn, tree.path(), "a", &EARLY[1..], None);
        let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
        settled(&mut conn);
        let ko = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        settled(&mut conn);
        taken(&conn, &later, &[FIRST_OF_2014]);
        if rewritten_later.is_empty() {
            taken(&conn, &early, &EARLY[1..]);
        } else {
            added(&conn, &ko, &[named]);
            moved(&conn, (&early, EARLY[1]), (&early, behind));
        }
        let books = settled(&mut conn);
        let work = read_by(&conn, 11, korean);
        assert_eq!(work, read_by(&conn, 12, EARLY[0]), "the fixture: {books:?}");
        added(&conn, &ko, &[named]);
        for file in rewritten_later {
            rewritten(&conn, &early, file);
        }
        moved(&conn, (&ko, korean), (&ko, renumbered));

        let books = settled(&mut conn);

        let [left, named] = [EARLY[1], named].map(file_name);
        let left = format!("X-Force (2002): {left}, {named}");
        assert!(books.contains(&left), "the fixture: {books:?}");
    }
}

/// 2015's volume 2 is in one work with a translation. Both move to directories named as
/// 2002's run, which has a volume 2 of 2031's, and so splits by its own years. The work
/// stays with the translation, and the volume's reader goes with the volume.
#[test]
fn a_volume_leaving_a_translation_as_a_run_splits_takes_its_reader() {
    let run = "X-Force (2002)";
    let [korean, early, late] = [
        "X-Force v02 - Korean (2003).cbz",
        "X-Force v02 (2015).cbz",
        "X-Force v02 (2031).cbz",
    ];
    let [was_korean, was_early] = [korean, early].map(|file| format!("X-Force/{file}"));
    let [now_korean, now_early, late] = [korean, early, late].map(|file| format!("{run}/{file}"));
    let tree = crate::tests::tempdir("readers-of-a-run-that-splits");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let ko = walked(&conn, tree.path(), "ko", &[&was_korean], Some("ko"));
    let b = walked(&conn, tree.path(), "b", &[&was_early], None);
    walked(&conn, tree.path(), "c", &[&late], None);
    settled(&mut conn);
    let work = read_by(&conn, 11, &was_early);
    assert_eq!(work, read_by(&conn, 12, &was_korean), "the fixture");
    moved(&conn, (&ko, &was_korean), (&ko, &now_korean));
    moved(&conn, (&b, &was_early), (&b, &now_early));

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2002) (2015)", &now_early);
    assert_eq!(read, theirs, "{books:?}");
    assert_eq!(reads(&conn, 12), on_its_book(work, run, &now_korean));
}

/// The volumes in two directories named as 2002's run split that name by their own
/// years. A chapter leaves one for the title's own directory, and its reader goes with
/// it, as from any other run.
#[test]
fn a_chapter_leaving_a_run_of_a_run_takes_its_reader() {
    let [was, now] = [
        "X-Force (2002)/X-Force c031.cbz",
        "X-Force/X-Force c031.cbz",
    ];
    let tree = crate::tests::tempdir("readers-of-a-run-of-a-run");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = walked(
        &conn,
        tree.path(),
        "a",
        &[
            "X-Force (2002)/X-Force v03 (2004).cbz",
            "X-Force/X-Force c011.cbz",
        ],
        None,
    );
    let of_2032 = ["X-Force (2002)/X-Force v03 (2032).cbz", was];
    let c = walked(&conn, tree.path(), "c", &of_2032, None);
    settled(&mut conn);
    let work = read_by(&conn, 11, was);
    let run = on_its_book(work, "X-Force (2002) (2032)", was);
    assert_eq!(reads(&conn, 11), run, "the fixture");
    moved(&conn, (&c, was), (&a, now));

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force", now);
    assert_eq!(read, theirs, "{books:?}");
}

/// 2030's chapter joins 2014's in the title's own entry as the split ends, and is
/// rewritten there. Its reader's anchor found it until then, and their place is still
/// stored at the slot it had alone.
#[test]
fn a_chapter_rewritten_after_its_split_ended_keeps_its_reader() {
    let [of_2014, of_2030] = ["X-Force/X-Force c023.cbz", "X-Force/X-Force c032.cbz"];
    let tree = crate::tests::tempdir("readers-of-a-chapter-rewritten");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let b = walked(&conn, tree.path(), "b", &[FIRST_OF_2014, of_2014], None);
    let first = "X-Force/X-Force v01 (2030).cbz";
    let c = walked(&conn, tree.path(), "c", &[first, of_2030], None);
    settled(&mut conn);
    read_by(&conn, 11, of_2030);
    taken(&conn, &b, &[FIRST_OF_2014]);
    settled(&mut conn);
    let read = reads(&conn, 11);
    assert_eq!(
        read,
        on_its_book(read[0].0, "X-Force", of_2030),
        "the fixture"
    );
    rewritten(&conn, &c, of_2030);

    let books = settled(&mut conn);

    assert_eq!(reads(&conn, 11), read, "{books:?}");
}

/// 2032's volume is moved behind 2004's, and its reader stays on the work it left. It
/// is rewritten there as the title splits again, and 2004's book shows it: their
/// anchor names no file, and nothing is at the path their work had.
#[test]
fn a_volume_rewritten_where_it_was_moved_behind_another_takes_its_reader() {
    let [of_2004, of_2032] = [
        "X-Force/X-Force v03 (2004).cbz",
        "X-Force/X-Force v03 - Again (2032).cbz",
    ];
    let tree = crate::tests::tempdir("readers-moved-behind-rewritten");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let later = walked(&conn, tree.path(), "c", &[of_2032], None);
    archives(&tree.path().join("a"), &[of_2004], 4);
    let early = walked(&conn, tree.path(), "a", &[], None);
    settled(&mut conn);
    read_by(&conn, 11, of_2032);
    moved(&conn, (&later, of_2032), (&early, of_2032));
    let books = settled(&mut conn);
    let hiding = format!("{}, hiding {}", file_name(of_2004), file_name(of_2032));
    let hidden = books.iter().any(|book| book.ends_with(&hiding));
    assert!(hidden, "the fixture: {books:?}");
    archives(&early.path, &[of_2032], 5);
    added(&conn, &early, &[]);
    added(&conn, &later, &["X-Force/X-Force v03 (2032).cbz"]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2004)", of_2032);
    assert_eq!(read, theirs, "{books:?}");
}

/// 2003's volume 2 is gone for a scan in which volume 3 takes its name, and is back as
/// volume 3. What is at its path meanwhile is a book the library had already, and not
/// theirs rewritten, so the reader's anchor still names their file. Where nothing
/// splits, an admin has filed volume 2 in a series named as a run.
#[test]
fn a_volume_gone_as_another_takes_its_name_keeps_its_reader() {
    for (is_split, early_passes) in [(false, false), (true, false), (false, true), (true, true)] {
        let tree = crate::tests::tempdir("readers-of-a-name-taken");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        archives(&tree.path().join("a"), &[THIRD_OF_2002], 3);
        let early = walked(&conn, tree.path(), "a", &EARLY[1..], None);
        if is_split {
            let of_2015 = ["X-Force/X-Force v02 (2015).cbz"];
            walked(&conn, tree.path(), "b", &of_2015, None);
        }
        settled(&mut conn);
        read_by(&conn, 11, EARLY[1]);
        if !is_split {
            an_admin_files(&conn, &file_name(EARLY[1]), "X-Force (2002)");
        }
        let aside = tree.path().join("aside.cbz");
        std::fs::rename(early.path.join(EARLY[1]), &aside).expect("takes it away");
        moved(&conn, (&early, THIRD_OF_2002), (&early, EARLY[1]));
        if early_passes {
            filled(&conn);
        }
        settled(&mut conn);
        std::fs::rename(aside, early.path.join(THIRD_OF_2002)).expect("brings it back");
        scan::scan_root(&conn, &early).expect("walks it");

        let books = settled(&mut conn);

        let read = reads(&conn, 11);
        let (_, series) = &read[0];
        let series = series.split(": ").next().expect("a series");
        let theirs = on_its_book(read[0].0, series, THIRD_OF_2002);
        assert_eq!(
            read, theirs,
            "split: {is_split}, early: {early_passes}, {books:?}"
        );
    }
}

/// 2002's volume 2 goes behind another number's name, whose old one a new book takes.
/// It is gone for a scan and back, and its reader is on it: the new book at the path
/// they opened it at was in the library before it went.
#[test]
fn a_volume_gone_after_a_new_book_took_its_old_name_keeps_its_reader() {
    let [korean, renumbered] = [
        "X-Force/X-Force v02 - Korean (2003).cbz",
        "X-Force/X-Force v03 - Korean (2004).cbz",
    ];
    let tree = crate::tests::tempdir("readers-of-an-old-name-taken");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let ko = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
    let early = walked(&conn, tree.path(), "a", &EARLY, None);
    settled(&mut conn);
    walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    read_by(&conn, 11, EARLY[1]);
    moved(&conn, (&ko, korean), (&ko, renumbered));
    moved(&conn, (&early, EARLY[1]), (&early, THIRD_OF_2002));
    settled(&mut conn);
    rewritten(&conn, &early, EARLY[1]);
    settled(&mut conn);
    let aside = tree.path().join("aside.cbz");
    std::fs::rename(early.path.join(THIRD_OF_2002), &aside).expect("takes it away");
    scan::scan_root(&conn, &early).expect("walks it");
    settled(&mut conn);
    std::fs::rename(aside, early.path.join(THIRD_OF_2002)).expect("brings it back");
    scan::scan_root(&conn, &early).expect("walks it");

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2002)", THIRD_OF_2002);
    assert_eq!(read, theirs, "{books:?}");
}

/// 2014's volume 1 is rewritten, and 2002's longer one moved to its directory hides it,
/// in that scan or the next. Its reader's rows name bytes no file has, and the work
/// they are on shows them the longer book, which is no reason to follow that one when it
/// goes to a directory of its own.
#[test]
fn a_volume_rewritten_before_it_is_hidden_keeps_its_reader() {
    let korean = "X-Force/X-Force v01 - Korean (2002).cbz";
    for (scans_between, early_passes) in [(false, false), (true, false), (false, true)] {
        let tree = crate::tests::tempdir("readers-rewritten-hidden");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
        archives(&tree.path().join("a"), &EARLY[..1], 5);
        let early = walked(&conn, tree.path(), "a", &[], None);
        let third = walked(&conn, tree.path(), "c", &[], None);
        settled(&mut conn);
        read_by(&conn, 11, FIRST_OF_2014);
        read_by(&conn, 12, EARLY[0]);
        rewritten(&conn, &later, FIRST_OF_2014);
        if scans_between {
            settled(&mut conn);
        }
        moved(&conn, (&early, EARLY[0]), (&later, EARLY[0]));
        if early_passes {
            filled(&conn);
        }

        let books = settled(&mut conn);

        let case = format!("a scan between: {scans_between}, early: {early_passes}");
        let hiding = format!(", hiding {}", file_name(FIRST_OF_2014));
        let hidden = books.iter().any(|book| book.ends_with(&hiding));
        assert!(hidden, "the fixture, {case}: {books:?}");
        moved(&conn, (&later, EARLY[0]), (&third, EARLY[0]));

        let books = settled(&mut conn);

        for (user, run, file) in [
            (11, "X-Force (2014)", FIRST_OF_2014),
            (12, "X-Force (2002)", EARLY[0]),
        ] {
            let read = reads(&conn, user);
            let theirs = on_its_book(read[0].0, run, file);
            assert_eq!(read, theirs, "{case}: {books:?}");
        }
    }
}

/// A longer copy hides 2002's volume 2 as the title splits and as that file is
/// rewritten, or one scan after it is. The reader is carried off their Korean's work, or
/// stays on their own. The copy goes to 2014's directory, and the reader is on their
/// file.
#[test]
fn a_volume_rewritten_behind_a_copy_as_its_title_splits_keeps_its_reader() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let longer = "X-Force/X-Force v02 - Again (2003).cbz";
    for (translated, scans_between) in [(true, false), (true, true), (false, false), (false, true)]
    {
        let tree = crate::tests::tempdir("readers-rewritten-behind");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        if translated {
            walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
            derived(&conn);
        }
        let early = walked(&conn, tree.path(), "a", &[EARLY[1]], None);
        derived(&conn);
        let work = read_by(&conn, 11, EARLY[1]);
        if translated {
            assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
        }
        rewritten(&conn, &early, EARLY[1]);
        if scans_between {
            settled(&mut conn);
        }
        archives(&early.path, &[longer], 4);
        added(&conn, &early, &EARLY[..1]);
        let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);

        let books = settled(&mut conn);

        let case = format!("translated: {translated}, a scan between: {scans_between}");
        let hiding = format!(
            "X-Force (2002): {}, hiding {}",
            file_name(longer),
            file_name(EARLY[1])
        );
        assert!(books.contains(&hiding), "the fixture, {case}: {books:?}");
        moved(&conn, (&early, longer), (&later, longer));

        let books = settled(&mut conn);

        let read = reads(&conn, 11);
        let theirs = on_its_book(read[0].0, "X-Force (2002)", EARLY[1]);
        assert_eq!(read, theirs, "{case}: {books:?}");
        if translated {
            let theirs = on_its_book(work, "X-Force", korean);
            assert_eq!(reads(&conn, 12), theirs, "{case}: {books:?}");
        }
    }
}

/// One reader has a place in 2002's volumes 2 and 3, each on a work with its Korean.
/// The English are renumbered 3 and 4 and the Korean are not, so volume 2's place goes
/// where volume 3's was, once that is off it.
#[test]
fn a_reader_of_two_volumes_is_carried_off_both_in_one_derive() {
    let korean = [
        "X-Force/X-Force v01 - Korean (2002).cbz",
        "X-Force/X-Force v02 - Korean (2003).cbz",
        "X-Force/X-Force v03 - Korean (2004).cbz",
        "New/X-Force/X-Force v01 - Korean (2014).cbz",
    ];
    let fourth = "X-Force/X-Force v04 (2005).cbz";
    let tree = crate::tests::tempdir("readers-of-two");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    walked(&conn, tree.path(), "ko", &korean, Some("ko"));
    derived(&conn);
    let files = [EARLY[0], EARLY[1], THIRD_OF_2002];
    let early = walked(&conn, tree.path(), "a", &files, None);
    walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    read_by(&conn, 11, EARLY[1]);
    let third = read_by(&conn, 12, THIRD_OF_2002);
    assert_eq!(third, read_by(&conn, 13, korean[2]), "the fixture");
    for rows in ["progress", "note"] {
        sql(
            &conn,
            &format!("UPDATE {rows} SET user_id = 11 WHERE user_id = 12"),
        );
    }
    moved(&conn, (&early, THIRD_OF_2002), (&early, fourth));
    moved(&conn, (&early, EARLY[1]), (&early, THIRD_OF_2002));

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let read: BTreeSet<&str> = read.iter().map(|(_, page)| page.as_str()).collect();
    let theirs = [THIRD_OF_2002, fourth].map(|file| format!("X-Force (2002): {}", file_name(file)));
    let theirs: BTreeSet<&str> = theirs.iter().map(String::as_str).collect();
    assert_eq!(read, theirs, "{books:?}");
}

/// The key a directory is given or gives back as its title splits, which can itself be
/// what splits it: 2002's books, 2014's and the Korean's before the scan and after it.
type Keys = [Option<&'static str>; 3];

/// Each file under a key holds one place of a reader's, and the scan that splits the
/// title gives some another key: 2002's and 2014's, or one of them the other's, which is
/// what splits the title, or the Korean one that 2002's leaves. Each place and note goes
/// with its file to the work and the key that show it, and back as the scan that ends the
/// split gives the keys back. 2002's volume 2 and chapter are rewritten in either scan or
/// in none.
#[test]
fn books_given_another_key_as_their_title_splits_keep_their_readers() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let chapters = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    let cases: [(Keys, Keys); 4] = [
        (
            [None, None, Some("ko")],
            [Some("en"), Some("en"), Some("ko")],
        ),
        ([Some("en"), None, Some("ko")], [None, None, Some("ko")]),
        ([None, Some("en"), Some("ko")], [None, None, Some("ko")]),
        ([None, None, Some("ko")], [None, None, Some("aa")]),
    ];
    for (before, after) in cases {
        for korean_first in [true, false] {
            for (changed, early_passes) in [(false, false), (true, false), (true, true)] {
                let tree = crate::tests::tempdir("readers-rekeyed");
                let library = Library::open_in_memory().expect("open");
                let mut conn = library.conn();
                let ko = shelved_in(&conn, tree.path(), "ko", &["Comics"], before[2]);
                if korean_first {
                    added(&conn, &ko, &[korean]);
                    derived(&conn);
                }
                let early = walked(&conn, tree.path(), "a", &EARLY, before[0]);
                let later = walked(&conn, tree.path(), "b", &LATER, before[1]);
                // Under two keys the runs stand beside each other in one title.
                let arrives = before[0] == before[1];
                if !arrives {
                    added(&conn, &later, &[FIRST_OF_2014]);
                }
                derived(&conn);
                if !korean_first {
                    added(&conn, &ko, &[korean]);
                }
                added(&conn, &early, &chapters[..1]);
                added(&conn, &later, &chapters[1..]);
                settled(&mut conn);
                assert_eq!(rows(&conn), named(&[(1, "X-Force")]), "the fixture");
                let readers = [
                    (11, EARLY[0], "X-Force (2002)"),
                    (12, EARLY[1], "X-Force (2002)"),
                    (13, LATER[0], "X-Force (2014)"),
                    (14, chapters[0], "X-Force (2002)"),
                    (15, chapters[1], "X-Force (2014)"),
                    (16, korean, "X-Force"),
                ];
                for (user, file, _) in readers {
                    read_by(&conn, user, file);
                }
                let given = |conn: &Connection, keys: Keys| {
                    for (root, key) in [&early, &later, &ko].into_iter().zip(keys) {
                        keyed(conn, root, key);
                    }
                };
                let are_on_their_books = |conn: &Connection, splits: bool, books: &[String]| {
                    for (user, file, run) in readers {
                        let read = reads(conn, user);
                        let series = if splits { run } else { "X-Force" };
                        assert_eq!(
                            read,
                            on_its_book(read[0].0, series, file),
                            "{before:?} to {after:?}, splits: {splits}, the Korean first: \
                             {korean_first}, rewritten: {changed}, early: {early_passes}: \
                             {books:?}"
                        );
                    }
                };
                if changed {
                    rewritten(&conn, &early, EARLY[1]);
                    rewritten(&conn, &early, chapters[0]);
                }
                given(&conn, after);
                if arrives {
                    added(&conn, &later, &[FIRST_OF_2014]);
                }
                if early_passes {
                    filled(&conn);
                }

                let books = settled(&mut conn);

                are_on_their_books(&conn, true, &books);
                if changed {
                    archives(&early.path, &[EARLY[1], chapters[0]], 5);
                }
                given(&conn, before);
                if arrives {
                    taken(&conn, &later, &[FIRST_OF_2014]);
                }

                let books = settled(&mut conn);

                are_on_their_books(&conn, false, &books);
            }
        }
    }
}

/// 2002's volume 2 is rewritten in the scan that splits its title and gives its directory
/// another key. The row that named the file as it was follows it there, and the report
/// counts it as moved and not as waiting under the old key.
#[test]
fn a_row_that_follows_its_rewritten_file_to_another_key_is_not_counted_waiting() {
    let tree = crate::tests::tempdir("readers-rekeyed-count");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let work = read_by(&conn, 11, EARLY[1]);
    rewritten(&conn, &early, EARLY[1]);
    keyed(&conn, &early, Some("en"));
    keyed(&conn, &later, Some("en"));
    added(&conn, &later, &[FIRST_OF_2014]);

    let report = derived(&conn);

    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2002)", EARLY[1])
    );
    assert_eq!(
        (
            report.moved_positions,
            report.moved_notes,
            report.waiting_rows
        ),
        (1, 1, 0)
    );
}

/// One reader has a place on each of 2002's two copies of volume 2, which a rule keeps
/// under two keys. The scan that splits the title gives them one key and rewrites the
/// copy of the older place. The newer place takes the key from the older one, which
/// waits, and still names the file it was saved on.
#[test]
fn a_place_that_took_anothers_key_in_a_split_keeps_its_page() {
    let again = "X-Force/X-Force v02 - Again (2003).cbz";
    let tree = crate::tests::tempdir("readers-one-key");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    rule(&conn, 99, "Again", "en");
    let [early, later] = x_force_whole(&conn, tree.path());
    archives(&early.path, &[EARLY[1]], 5);
    added(&conn, &early, &[again]);
    settled(&mut conn);
    let work = read_by(&conn, 11, EARLY[1]);
    assert_eq!(work, read_by(&conn, 12, again), "the fixture");
    sql(
        &conn,
        "UPDATE progress SET user_id = 11, updated = '2026-12-01 00:00:00' WHERE user_id = 12",
    );
    let newer = digest_of(&conn, &file_name(EARLY[1]));
    rewritten(&conn, &early, again);
    keyed(&conn, &early, Some("en"));
    keyed(&conn, &later, Some("en"));
    added(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    let places: Vec<(String, String)> = conn
        .prepare("SELECT edition, at_sha256 FROM progress WHERE user_id = 11 ORDER BY updated DESC")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the places");
    assert_eq!(places.len(), 2, "{books:?}");
    assert_eq!(places[0], ("en".to_owned(), newer), "{books:?}");
    assert_ne!(places[1].0, "en", "{books:?}");
}

/// The same with the older place's copy in a directory of its own, under a key already,
/// which the split makes a run. That place makes way for the newer one as the other's
/// directory takes the key, and goes with its file to the work that shows it.
#[test]
fn a_place_that_made_way_for_another_in_a_split_goes_with_its_file() {
    let again = "X-Force/X-Force v02 - Again (2003).cbz";
    let tree = crate::tests::tempdir("readers-made-way");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    walked(&conn, tree.path(), "c", &[again], Some("en"));
    settled(&mut conn);
    let work = read_by(&conn, 11, EARLY[1]);
    assert_eq!(work, read_by(&conn, 12, again), "the fixture");
    sql(
        &conn,
        "UPDATE progress SET user_id = 11, updated = '2026-12-01 00:00:00' WHERE user_id = 12;
         DELETE FROM note",
    );
    keyed(&conn, &early, Some("en"));
    keyed(&conn, &later, Some("en"));
    added(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let read: BTreeSet<&str> = read.iter().map(|(_, page)| page.as_str()).collect();
    let theirs = [
        format!("X-Force (2002): {}", file_name(EARLY[1])),
        format!("X-Force (2003): {}", file_name(again)),
    ];
    assert_eq!(
        read,
        theirs.iter().map(String::as_str).collect(),
        "{books:?}"
    );
}

/// A person labelled the edition of 2002's volume 2, so it stands as the scan that splits
/// the title gives its directory another key, and the reader stays on it.
#[test]
fn a_reader_stays_on_an_edition_that_stands_as_its_title_splits() {
    let tree = crate::tests::tempdir("readers-edition-stands");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let work = read_by(&conn, 11, EARLY[1]);
    sql(
        &conn,
        &format!("UPDATE edition SET label_hand = 'Scans' WHERE work_id = {work}"),
    );
    let on_edition = "SELECT edition FROM progress WHERE user_id = 11";
    let edition = |conn: &Connection| -> String {
        conn.query_row(on_edition, [], |r| r.get(0))
            .expect("one place")
    };
    let labelled = edition(&conn);
    keyed(&conn, &early, Some("en"));
    keyed(&conn, &later, Some("en"));
    added(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2002)", EARLY[1]),
        "{books:?}"
    );
    assert_eq!(edition(&conn), labelled, "{books:?}");
}

/// A chapter is rewritten in the scan that gives its directory another key, and no title
/// splits. Its reader waits under the old key, as in any title without runs.
#[test]
fn a_chapter_rewritten_as_it_takes_another_key_waits_where_no_title_splits() {
    let chapter = "X-Force (2014)/X-Force c050.cbz";
    let tree = crate::tests::tempdir("readers-rekeyed-unsplit");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    walked(&conn, tree.path(), "a", &EARLY[..1], None);
    let later = walked(&conn, tree.path(), "b", &[chapter], None);
    derived(&conn);
    read_by(&conn, 11, chapter);
    let keys = || -> Vec<String> {
        conn.prepare(
            "SELECT edition FROM progress WHERE user_id = 11
             UNION ALL SELECT edition FROM note WHERE user_id = 11",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the keys")
    };
    let before = keys();
    rewritten(&conn, &later, chapter);
    keyed(&conn, &later, Some("en"));

    let report = derived(&conn);

    assert_eq!(keys(), before);
    assert_eq!((report.moved_positions, report.moved_notes), (0, 0));
}

/// A reader has a place on each of two books, and neither names its file. A new book
/// splits the title, and one book is hidden behind the other, whose work takes its own. The
/// newer place is all that is left there, and is not taken for the older one and pointed
/// at the hidden book.
#[test]
fn a_place_naming_no_file_is_not_taken_for_one_whose_work_folded_into_its_own() {
    let shown = "X-Force (2002)/X-Force v01 - Again (2014).cbz";
    let hidden = "X-Force/X-Force v01 - Again (2002).cbz";
    let tree = crate::tests::tempdir("readers-folded-unnamed");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let later = walked(&conn, tree.path(), "b", &[shown], None);
    walked(&conn, tree.path(), "a", &[hidden], None);
    settled(&mut conn);
    let work = read_by(&conn, 11, shown);
    assert_ne!(work, read_by(&conn, 12, hidden), "the fixture");
    sql(
        &conn,
        "UPDATE progress SET user_id = 11, updated = '2026-12-01 00:00:00' WHERE user_id = 12;
         UPDATE progress SET at_sha256 = NULL, at_nth = NULL, at_page = NULL, at_half = NULL;
         DELETE FROM note",
    );
    added(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    let places: Vec<(i64, Option<String>)> = conn
        .prepare("SELECT work_id, at_sha256 FROM progress WHERE user_id = 11")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the places");
    assert_eq!(places, [(work, None)], "{books:?}");
    assert_eq!(books.len(), 2, "{books:?}");
}

/// A volume is rewritten and given another key as a translation of another number takes
/// its own. The volume keeps its work, though the translation had one, whose content the
/// two would answer to if the work's hub were not followed to its new key.
#[test]
fn a_rewritten_volume_given_another_key_keeps_its_work_beside_a_translation() {
    let tree = crate::tests::tempdir("work-rekeyed");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = walked(&conn, tree.path(), "a", &["Foo/Foo v01.cbz"], None);
    let german = walked(
        &conn,
        tree.path(),
        "de",
        &["Foo/Foo v02 - German.cbz"],
        Some("de"),
    );
    derived(&conn);
    let work = read_by(&conn, 11, "Foo/Foo v01.cbz");
    rewritten(&conn, &root, "Foo/Foo v01.cbz");
    keyed(&conn, &root, Some("en"));
    moved(
        &conn,
        (&german, "Foo/Foo v02 - German.cbz"),
        (&german, "Foo/Foo v01 - German.cbz"),
    );

    let books = settled(&mut conn);

    // The work the translation had waits for its file.
    assert_eq!(
        books,
        [
            "Foo: Foo v01.cbz, Foo v01 - German.cbz",
            "Foo: Foo v02 - German.cbz"
        ]
    );
    let kept = scalar(&conn, "SELECT work_id FROM edition WHERE key = 'en'");
    assert_eq!(kept, work);
}

/// A derive with an early pass after each group it hashes but the last.
/// Answers the series rows after each pass that wrote a volume.
fn filled(conn: &Connection) -> Vec<Vec<(i64, String)>> {
    let watch = RowsAtEachPass {
        conn,
        passes: RefCell::default(),
    };
    derive::derive_filling_at(
        conn,
        derive::Documents::Reconcile,
        &[],
        &watch,
        &derive::Cadence {
            floor: Duration::ZERO,
            factor: 0,
            now: &Instant::now,
        },
    )
    .expect("derives");
    watch.passes.into_inner()
}

/// 2002's third book, hashed before any of 2014's, so an early pass writes it.
const THIRD_OF_2002: &str = "X-Force/X-Force v03 (2004).cbz";

/// The full derive's early passes meet 2002's changed file before 2014's.
#[test]
fn an_early_pass_keeps_a_reader_too() {
    let tree = crate::tests::tempdir("readers-early");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    let work = read_by(&conn, 11, EARLY[0]);
    rewritten(&conn, &early, EARLY[0]);
    added(&conn, &early, &[THIRD_OF_2002]);
    added(&conn, &later, &[FIRST_OF_2014]);

    assert!(!filled(&conn).is_empty(), "the fixture");

    let books = settled(&mut conn);
    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "X-Force (2002)", EARLY[0])
    );
    assert_eq!(books.len(), 7, "a work to a file: {books:?}");
}

/// 2002's volume 2 and its Korean are both rewritten as 2014 takes the row. A
/// pass that has hashed the Korean alone sees no other group in their work,
/// and leaves it all the same.
#[test]
fn an_early_pass_leaves_a_split_work_to_the_full_derive() {
    let korean = "X-Force/X-Force v02 - Korean (2003).cbz";
    let ends = [false, true].map(|early_passes| {
        let tree = crate::tests::tempdir("readers-early-translation");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        let ko = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        derived(&conn);
        let work = read_by(&conn, 11, EARLY[1]);
        assert_eq!(work, read_by(&conn, 12, korean), "the fixture");
        rewritten(&conn, &early, EARLY[1]);
        rewritten(&conn, &ko, korean);
        added(&conn, &early, &[THIRD_OF_2002]);
        added(&conn, &later, &[FIRST_OF_2014]);
        if early_passes {
            assert!(!filled(&conn).is_empty(), "the fixture");
        }

        let books = settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
        assert_eq!(
            reads(&conn, 11),
            on_its_book(work, "X-Force (2002)", EARLY[1]),
            "early passes: {early_passes}"
        );
        let korean = reads(&conn, 12).into_iter().map(|(_, at)| at);
        (books, korean.collect::<Vec<_>>())
    });
    assert_eq!(ends[1], ends[0], "with early passes and without");
}

/// Each run's chapter in the title's one entry is rewritten as 2014 takes the
/// row. A pass that has hashed 2002's alone leaves the entry.
#[test]
fn an_early_pass_leaves_a_split_entry_to_the_full_derive() {
    let [of_2002, of_2014] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    let ends = [false, true].map(|early_passes| {
        let tree = crate::tests::tempdir("readers-early-entry");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        added(&conn, &early, &[of_2002]);
        added(&conn, &later, &[of_2014, "X-Force/X-Force v06 (2015).cbz"]);
        derived(&conn);
        let entry = read_by(&conn, 11, of_2002);
        assert_eq!(entry, read_by(&conn, 12, of_2014), "the fixture");
        rewritten(&conn, &early, of_2002);
        rewritten(&conn, &later, of_2014);
        added(&conn, &early, &[THIRD_OF_2002]);
        added(&conn, &later, &[FIRST_OF_2014]);
        if early_passes {
            assert!(!filled(&conn).is_empty(), "the fixture");
        }

        let books = settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
        assert_eq!(
            reads(&conn, 12),
            on_its_book(entry, "X-Force (2014)", of_2014),
            "early passes: {early_passes}"
        );
        let in_2002 = reads(&conn, 11).into_iter().map(|(_, at)| at);
        (books, in_2002.collect::<Vec<_>>())
    });
    assert_eq!(ends[1], ends[0], "with early passes and without");
}

/// A loose chapter in each run's directory, in the title's one entry. The
/// entry stays with the run the title's row goes to, and the other run's
/// reader goes with their chapter to an entry of that run's own.
#[test]
fn a_split_leaves_a_chapters_reader_in_the_chapter() {
    let [of_2002, of_2014] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    for (count, first_row) in [(3, "X-Force (2014)"), (1, "X-Force (2002)")] {
        let tree = crate::tests::tempdir("readers-chapters");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let early = walked(&conn, tree.path(), "a", &EARLY, None);
        let later = walked(&conn, tree.path(), "b", &LATER[..count], None);
        added(&conn, &early, &[of_2002]);
        added(&conn, &later, &[of_2014]);
        if count == 3 {
            added(&conn, &later, &["X-Force/X-Force v06 (2015).cbz"]);
        }
        derived(&conn);
        let entry = read_by(&conn, 11, of_2002);
        assert_eq!(entry, read_by(&conn, 12, of_2014), "the fixture");
        added(&conn, &later, &[FIRST_OF_2014]);

        settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, first_row, "the fixture");
        let (first, second) = (reads(&conn, 11), reads(&conn, 12));
        assert_eq!(first, on_its_book(first[0].0, "X-Force (2002)", of_2002));
        assert_eq!(second, on_its_book(second[0].0, "X-Force (2014)", of_2014));
        let kept = if count == 3 { second[0].0 } else { first[0].0 };
        assert_eq!(kept, entry);
        assert_ne!(first[0].0, second[0].0);
    }
}

/// The reader's chapter is rewritten as 2014 takes the title's row, so only
/// its path says which entry they are in: 2002's where the title's chapters
/// are all its own, though 2014 gets its first in the same scan, and 2014's
/// where each run has one. 2002's is a new one then, which its reader goes to.
#[test]
fn a_chapter_rewritten_in_the_scan_that_splits_its_title_keeps_its_reader() {
    let [of_2002, of_2014] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    for (beside, arriving, changed, run) in [
        (None, None, of_2002, "X-Force (2002)"),
        (None, Some(of_2014), of_2002, "X-Force (2002)"),
        (Some(of_2014), None, of_2014, "X-Force (2014)"),
        (Some(of_2014), None, of_2002, "X-Force (2002)"),
    ] {
        let tree = crate::tests::tempdir("readers-chapter-rewritten");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let early = walked(&conn, tree.path(), "a", &EARLY, None);
        let later = walked(&conn, tree.path(), "b", &LATER, None);
        added(&conn, &early, &[of_2002]);
        added(&conn, &later, beside.as_slice());
        added(&conn, &later, &["X-Force/X-Force v06 (2015).cbz"]);
        derived(&conn);
        let entry = read_by(&conn, 11, changed);
        let root = if changed == of_2002 { &early } else { &later };
        rewritten(&conn, root, changed);
        added(&conn, &later, arriving.as_slice());
        added(&conn, &later, &[FIRST_OF_2014]);

        settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
        let case = format!("{changed} rewritten beside {beside:?}, {arriving:?} arriving");
        let read = reads(&conn, 11);
        assert_eq!(read, on_its_book(read[0].0, run, changed), "{case}");
        let leaves = beside.is_some() && changed == of_2002;
        assert_eq!(read[0].0 != entry, leaves, "{case}");
    }
}

/// Each run has an entry, and one of the two chapters is rewritten or renamed as
/// the title stops splitting, which makes them one entry.
#[test]
fn a_chapter_changed_as_its_title_stops_splitting_keeps_its_reader() {
    let [of_2002, of_2014] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    for (changed, now) in [
        (of_2002, of_2002),
        (of_2014, of_2014),
        (of_2002, "X-Force/X-Force c014.cbz"),
        (of_2014, "X-Force/X-Force c051.cbz"),
    ] {
        let tree = crate::tests::tempdir("readers-chapter-joined");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let early = walked(&conn, tree.path(), "a", &EARLY, None);
        let later = walked(&conn, tree.path(), "b", &LATER, None);
        added(&conn, &early, &[of_2002]);
        added(&conn, &later, &[of_2014, FIRST_OF_2014]);
        derived(&conn);
        let first = read_by(&conn, 11, of_2002);
        assert_ne!(first, read_by(&conn, 12, of_2014), "the fixture");
        let root = if changed == of_2002 { &early } else { &later };
        if now == changed {
            rewritten(&conn, root, changed);
        } else {
            std::fs::rename(root.path.join(changed), root.path.join(now)).expect("renames it");
            scan::scan_root(&conn, root).expect("walks it");
        }
        taken(&conn, &later, &[FIRST_OF_2014]);

        let books = settled(&mut conn);

        assert_eq!(
            entry_of(&conn, "X-Force").len(),
            2,
            "the fixture: {books:?}"
        );
        for (user, file) in [(11, of_2002), (12, of_2014)] {
            let file = if file == changed { now } else { file };
            let read = reads(&conn, user);
            let case = format!("{changed} is {now}, {books:?}");
            assert_eq!(read, on_its_book(read[0].0, "X-Force", file), "{case}");
        }
    }
}

/// A directory of no run has an entry under the title's own name, whose chapter
/// is renamed as the title stops splitting. The one entry then is that one's: a
/// run's, which holds another of its chapters, leaves its reader to follow.
#[test]
fn a_chapter_renamed_beside_the_runs_keeps_its_reader_as_they_join() {
    let [of_2002, of_none] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c060.cbz"];
    let tree = crate::tests::tempdir("readers-chapter-beside");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &EARLY, None);
    let later = walked(&conn, tree.path(), "b", &LATER, None);
    let other = walked(&conn, tree.path(), "c", &[], None);
    added(&conn, &early, &[of_2002]);
    added(&conn, &later, &[FIRST_OF_2014]);
    added(&conn, &other, &[of_none]);
    derived(&conn);
    read_by(&conn, 11, of_2002);
    let entry = read_by(&conn, 12, of_none);
    assert_eq!(
        reads(&conn, 12)[0].1,
        "X-Force: X-Force c060.cbz",
        "the fixture"
    );
    let now = "X-Force/X-Force c061.cbz";
    std::fs::rename(other.path.join(of_none), other.path.join(now)).expect("renames it");
    scan::scan_root(&conn, &other).expect("walks it");
    taken(&conn, &later, &[FIRST_OF_2014]);

    let books = settled(&mut conn);

    for (user, file) in [(11, of_2002), (12, now)] {
        let read = reads(&conn, user);
        assert_eq!(read, on_its_book(entry, "X-Force", file), "{books:?}");
    }
}

/// A title that stopped splitting while a chapter was gone has two entries under
/// its one name, and the chapter, back again, takes the others to the entry it
/// was in. One of those is rewritten in that scan.
#[test]
fn a_chapter_rewritten_as_two_entries_of_its_title_join_keeps_its_reader() {
    let [of_2002, of_none] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c060.cbz"];
    let tree = crate::tests::tempdir("readers-chapter-two-entries");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let other = walked(&conn, tree.path(), "c", &[of_none], None);
    derived(&conn);
    let entry = read_by(&conn, 12, of_none);
    let early = walked(&conn, tree.path(), "a", &EARLY, None);
    let later = walked(&conn, tree.path(), "b", &LATER, None);
    added(&conn, &early, &[of_2002]);
    added(&conn, &later, &[FIRST_OF_2014]);
    derived(&conn);
    let kept = tree.path().join("kept.cbz");
    std::fs::rename(other.path.join(of_none), &kept).expect("moves it out");
    scan::scan_root(&conn, &other).expect("walks it");
    taken(&conn, &later, &[FIRST_OF_2014]);
    settled(&mut conn);
    assert_ne!(read_by(&conn, 11, of_2002), entry, "the fixture");
    std::fs::rename(&kept, other.path.join(of_none)).expect("moves it back");
    scan::scan_root(&conn, &other).expect("walks it");
    rewritten(&conn, &early, of_2002);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    assert_eq!(read, on_its_book(entry, "X-Force", of_2002), "{books:?}");
}

/// 2002's chapter was rewritten in the scan before the one that splits the
/// title, so its reader's page is in no file, and what they read is known by
/// where they stand in the entry. The chapter keeps its name, or gets another.
#[test]
fn a_chapter_rewritten_before_its_title_splits_keeps_its_reader() {
    let [of_2002, of_2014] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    for file in [of_2002, "X-Force/X-Force c014.cbz"] {
        let tree = crate::tests::tempdir("readers-chapter-earlier");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        added(&conn, &early, &[of_2002]);
        added(&conn, &later, &[of_2014, "X-Force/X-Force v06 (2015).cbz"]);
        derived(&conn);
        read_by(&conn, 11, of_2002);
        rewritten(&conn, &early, of_2002);
        settled(&mut conn);
        std::fs::rename(early.path.join(of_2002), early.path.join(file)).expect("names it");
        scan::scan_root(&conn, &early).expect("walks it");
        added(&conn, &later, &[FIRST_OF_2014]);

        settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
        let read = reads(&conn, 11);
        assert_eq!(read, on_its_book(read[0].0, "X-Force (2002)", file));
    }
}

/// The second page of a chapter of two is read as each run's chapters part and
/// the chapter is rewritten, longer or shorter. Its reader is on the same page
/// of it, or its last, at the slot it has beside the chapters left there.
#[test]
fn a_rewritten_chapters_reader_keeps_their_page_as_its_title_splits() {
    let first = "X-Force/X-Force c012.cbz";
    let [of_2002, of_2014] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    for (changed, pages, slot) in [
        (of_2002, 3, 3),
        (of_2002, 1, 2),
        (of_2014, 3, 1),
        (of_2014, 1, 0),
    ] {
        let tree = crate::tests::tempdir("readers-chapter-page");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        added(&conn, &early, &[first, of_2002]);
        added(&conn, &later, &[of_2014, "X-Force/X-Force v06 (2015).cbz"]);
        derived(&conn);
        let entry = read_by(&conn, 11, changed);
        let place = &crate::state::progress(&conn, entry, 11).expect("reads the place")[0];
        let second = crate::Progress {
            edition: place.edition.clone(),
            slot: place.slot + 1,
        };
        crate::state::put_progress(&conn, entry, 11, &second).expect("turns the page");
        let root = if changed == of_2002 { &early } else { &later };
        archives(&root.path, &[changed], pages);
        scan::scan_root(&conn, root).expect("walks it");
        added(&conn, &later, &[FIRST_OF_2014]);

        settled(&mut conn);

        let work = reads(&conn, 11)[0].0;
        let place = &crate::state::progress(&conn, work, 11).expect("reads the place")[0];
        assert_eq!(place.slot, slot, "{changed} of {pages} pages");
    }
}

/// Chapter 13 becomes 2002's chapter 14 as the title splits and other bytes
/// take its name: those the reader's place was saved on, their name taken then
/// or before, or the ones that took it before. The reader's page is in the file
/// they read, by its bytes, in 2014's directory too.
#[test]
fn a_chapters_reader_follows_its_bytes_before_its_name() {
    let [of_2002, of_2014] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c050.cbz"];
    let renamed = "X-Force/X-Force c014.cbz";
    for (before, saved, run) in [
        (false, true, "X-Force (2002)"),
        (true, true, "X-Force (2002)"),
        (true, false, "X-Force (2002)"),
        (true, true, "X-Force (2014)"),
    ] {
        let tree = crate::tests::tempdir("readers-chapter-renamed");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let [early, later] = x_force_whole(&conn, tree.path());
        added(&conn, &early, &[of_2002]);
        added(&conn, &later, &[of_2014, "X-Force/X-Force v06 (2015).cbz"]);
        derived(&conn);
        read_by(&conn, 11, of_2002);
        let mut bytes = std::fs::read(early.path.join(of_2002)).expect("reads it");
        rewritten(&conn, &early, of_2002);
        if before {
            settled(&mut conn);
        }
        if !saved {
            bytes = std::fs::read(early.path.join(of_2002)).expect("reads it");
            archives(&early.path, &[of_2002], 4);
        }
        let to = if run == "X-Force (2002)" {
            &early
        } else {
            &later
        };
        std::fs::write(to.path.join(renamed), bytes).expect("writes it");
        scan::scan_root(&conn, &early).expect("walks it");
        added(&conn, &later, &[FIRST_OF_2014]);

        settled(&mut conn);

        assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
        let read = reads(&conn, 11);
        assert_eq!(
            read,
            on_its_book(read[0].0, run, renamed),
            "its name taken before: {before}, the bytes saved on: {saved}"
        );
    }
}

/// Both chapters of a title that is one series are rewritten, the first longer.
/// The reader of the second stays at the slot they had, though another title of
/// the library splits.
#[test]
fn a_rewritten_chapters_reader_is_carried_in_no_title_of_one_name() {
    let [first, second] = ["Foo/Foo c001.cbz", "Foo/Foo c002.cbz"];
    let tree = crate::tests::tempdir("readers-chapter-whole");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = walked(&conn, tree.path(), "Foo", &[first, second], None);
    x_force(&conn, tree.path());
    derived(&conn);
    let entry = read_by(&conn, 11, second);
    rewritten(&conn, &root, first);
    rewritten(&conn, &root, second);

    settled(&mut conn);

    let place = &crate::state::progress(&conn, entry, 11).expect("reads the place")[0];
    assert_eq!(place.slot, 2);
}

/// One volume is in two parts, a part in each run's directory. As its title
/// splits, one run has its work and the other a new one for the part it has. The
/// reader of each part is on the work that shows it, also where the part was rewritten
/// before, and an unchanged derive after that writes nothing.
#[test]
fn a_volume_in_the_directories_of_two_runs_parts_its_readers() {
    let [one, two] = [
        "X-Force/X-Force v01 Part 1 (2002).cbz",
        "X-Force/X-Force v01 Part 2.cbz",
    ];
    for is_rewritten in [false, true] {
        let tree = crate::tests::tempdir("readers-parts");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let early = walked(&conn, tree.path(), "a", &[one], None);
        let of_2014 = [two, "X-Force/X-Force v02 (2014).cbz"];
        let later = walked(&conn, tree.path(), "b", &of_2014, None);
        derived(&conn);
        let work = read_by(&conn, 11, one);
        assert_eq!(work, read_by(&conn, 12, two), "the fixture");
        if is_rewritten {
            rewritten(&conn, &later, two);
            settled(&mut conn);
        }
        added(&conn, &early, &["X-Force/X-Force v02 (2003).cbz"]);

        let books = settled(&mut conn);

        assert_eq!(books.len(), 4, "no work without a file: {books:?}");
        let first = on_its_book(work, "X-Force (2002)", one);
        let read = reads(&conn, 12);
        let second = on_its_book(read[0].0, "X-Force (2014)", two);
        assert_eq!(read, second, "rewritten: {is_rewritten}, {books:?}");
        assert_ne!(read[0].0, work, "{books:?}");
        let (commits, _) = commits_during(&mut conn, derived);
        assert_eq!((reads(&conn, 11), reads(&conn, 12)), (first, second));
        assert_eq!(commits, 0, "a derive with nothing to change");
    }
}

/// The title's entry is keyed by its two Korean chapters, which no run has, and
/// holds one of 2002's. As the title splits one Korean chapter goes and the
/// other is renamed, so of the names in the entry only 2002's is still there.
/// The entry is the renamed one's by its bytes.
#[test]
fn a_renamed_chapters_entry_goes_to_no_other_run() {
    let [gone, was, now] = [
        "X-Force/X-Force c040.cbz",
        "X-Force/X-Force c041.cbz",
        "X-Force/X-Force c042.cbz",
    ];
    let of_2002 = "X-Force/X-Force c013.cbz";
    let tree = crate::tests::tempdir("readers-entry-renamed");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let ko = walked(&conn, tree.path(), "ko", &[gone, was], Some("ko"));
    let [early, later] = x_force_whole(&conn, tree.path());
    added(&conn, &early, &[of_2002]);
    derived(&conn);
    let entry = read_by(&conn, 11, was);
    assert_eq!(entry, read_by(&conn, 12, of_2002), "the fixture");
    std::fs::rename(ko.path.join(was), ko.path.join(now)).expect("renames it");
    taken(&conn, &ko, &[gone]);
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    assert_eq!(reads(&conn, 11), on_its_book(entry, "X-Force", now));
    let read = reads(&conn, 12);
    assert_eq!(read, on_its_book(read[0].0, "X-Force (2002)", of_2002));
}

/// An entry's one chapter becomes a volume beside a longer book of that number:
/// under the other name of a title that never splits, or another run's. That book
/// hides it, so its reader waits in the entry, and is on their file once it is
/// shown.
#[test]
fn a_chapter_hidden_by_a_volume_of_another_name_leaves_its_reader() {
    for (first, chapter, longer, now, series) in [
        (
            &[][..],
            "Foo/Foo c041.cbz",
            "Foo (1999)/Foo (1999) v02 - Third.cbz",
            "Foo (1999)/Foo (1999) v02.cbz",
            ["Foo", "Foo (1999)"],
        ),
        (
            &[(EARLY[0], "a"), (EARLY[1], "a"), (FIRST_OF_2014, "b")][..],
            "X-Force/X-Force c041.cbz",
            LATER[0],
            "X-Force/X-Force v03 - Again (2014).cbz",
            ["X-Force (2002)", "X-Force (2014)"],
        ),
    ] {
        let tree = crate::tests::tempdir("readers-chapter-hidden");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        for (file, root) in first {
            archives(&tree.path().join(root), &[file], 2);
        }
        archives(&tree.path().join("b"), &[longer], 4);
        let early = walked(&conn, tree.path(), "a", &[chapter], None);
        let later = walked(&conn, tree.path(), "b", &[], None);
        derived(&conn);
        let entry = read_by(&conn, 11, chapter);
        let other = read_by(&conn, 12, longer);
        moved(&conn, (&early, chapter), (&later, now));

        let books = settled(&mut conn);

        let hiding = format!(
            "{}: {}, hiding {}",
            series[1],
            file_name(longer),
            file_name(now)
        );
        assert!(books.contains(&hiding), "the fixture: {books:?}");
        let waits = on_its_book(entry, series[0], chapter);
        assert_eq!(reads(&conn, 11), waits, "{books:?}");
        taken(&conn, &later, &[longer]);

        let books = settled(&mut conn);

        let read = reads(&conn, 11);
        assert_eq!(
            read,
            on_its_book(read[0].0, series[1], now),
            "shown: {books:?}"
        );
        assert_eq!(reads(&conn, 12)[0].0, other, "{books:?}");
    }
}

/// A chapter is put in another run's directory, beside a longer copy its pages
/// match. That run's entry has it aside and shows the same chapter, so its reader
/// is there, and on their file once the copy is gone.
#[test]
fn a_chapter_beside_a_copy_in_another_runs_entry_takes_its_reader() {
    let [chapter, copy] = [
        "X-Force/X-Force c041.cbz",
        "X-Force/X-Force c041 - Again.cbz",
    ];
    let tree = crate::tests::tempdir("readers-chapter-copy");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(
        &conn,
        tree.path(),
        "a",
        &[EARLY[0], EARLY[1], chapter],
        None,
    );
    archives(&tree.path().join("b"), &[copy], 4);
    let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    derived(&conn);
    read_by(&conn, 11, chapter);
    let entry = read_by(&conn, 12, copy);
    let [one, two] = [chapter, copy].map(file_name);
    copy_pair(&conn, &one, &two, 0.95, 8, 8);
    moved(&conn, (&early, chapter), (&later, chapter));

    let books = settled(&mut conn);

    let shown = entry_of(&conn, "X-Force (2014)");
    assert_eq!(shown, [file_name(copy)], "the fixture: {books:?}");
    let theirs = on_its_book(entry, "X-Force (2014)", copy);
    assert_eq!(reads(&conn, 11), theirs, "{books:?}");
    taken(&conn, &later, &[copy]);

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2014)", chapter);
    assert_eq!(read, theirs, "{books:?}");
}

/// A title stops splitting, and its series has two entries: a run's, with the
/// chapters, and its own, its translation renamed or moved in the same scan. The
/// first is written by the derive that joins them and by none after it, whether the
/// other's key is now a volume's or, its own chapter gone earlier, the first's too.
#[test]
fn an_entry_beside_an_emptied_one_is_written_once() {
    let [korean, theirs] = ["Foo/Foo c042.cbz", "Foo/Foo c030.cbz"];
    for (own, now) in [
        (None, "Foo/Foo v02 - Korean (2003).cbz"),
        (Some("Foo/Foo c031.cbz"), "New/Foo/Foo c042.cbz"),
    ] {
        let tree = crate::tests::tempdir("readers-two-entries");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let first = walked(&conn, tree.path(), "a", own.as_slice(), None);
        let [one, two] = ["Foo/Foo v01 (2014).cbz", "Foo/Foo v02 (2015).cbz"];
        let [three, last] = ["Foo/Foo v03 (2016).cbz", "Foo/Foo v03 (2032).cbz"];
        walked(&conn, tree.path(), "b", &[one, two, three], None);
        let ended = walked(&conn, tree.path(), "c", &[last, theirs], None);
        let gone = |root: &scan::Root, file: &str| {
            std::fs::remove_file(root.path.join(file)).expect("removes the file");
            scan::scan_root(&conn, root).expect("walks it");
        };
        if own.is_some() {
            derived(&conn);
        }
        let translated = walked(&conn, tree.path(), "ko", &[korean], Some("ko"));
        derived(&conn);
        let entry = read_by(&conn, 11, theirs);
        assert_ne!(entry, read_by(&conn, 12, korean), "the fixture");
        if let Some(own) = own {
            gone(&first, own);
            derived(&conn);
        }
        gone(&ended, last);
        moved(&conn, (&translated, korean), (&translated, now));

        let books = settled(&mut conn);

        let read = reads(&conn, 11);
        assert_eq!(read, on_its_book(entry, "Foo", theirs), "{now}: {books:?}");
    }
}

/// No title splits. An entry's two chapters become volumes, one or both of them
/// under the title's other name, and a new chapter arrives in a later scan. It has
/// their entry, as no series beside it holds one with a chapter of theirs, and
/// each of their readers is on their file.
#[test]
fn a_chapter_made_a_volume_of_another_name_keeps_no_entry_from_its_series() {
    let [first, second, third] = ["Foo/Foo c041.cbz", "Foo/Foo c044.cbz", "Foo/Foo c042.cbz"];
    let elsewhere = "Foo (1999)/Foo (1999) v03.cbz";
    for other in ["Foo/Foo v01 - Again.cbz", "Foo (1999)/Foo (1999) v04.cbz"] {
        let tree = crate::tests::tempdir("readers-entry-passed-over");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let beside = "Foo (1999)/Foo (1999) v01.cbz";
        let root = walked(&conn, tree.path(), "b", &[first, second, beside], None);
        derived(&conn);
        let entry = read_by(&conn, 11, first);
        assert_eq!(entry, read_by(&conn, 12, second), "the fixture");
        moved(&conn, (&root, first), (&root, elsewhere));
        moved(&conn, (&root, second), (&root, other));
        settled(&mut conn);
        added(&conn, &root, &[third]);

        let books = settled(&mut conn);

        assert_eq!(entry_id(&conn, "Foo"), entry, "{books:?}");
        assert_eq!(entry_of(&conn, "Foo"), [file_name(third)], "{books:?}");
        for (user, now) in [(11, elsewhere), (12, other)] {
            let series = now.split('/').next().expect("a directory");
            let read = reads(&conn, user);
            let theirs = on_its_book(read[0].0, series, now);
            assert_eq!(read, theirs, "{books:?}");
        }
    }
}

/// A chapter goes, and the title splits while its entry holds another, so the entry
/// is that one's run's. It comes back in the other run's directory with the bytes it
/// had, and its reader is on the entry that has it.
#[test]
fn a_chapter_back_in_another_run_takes_its_reader() {
    let [chapter, other] = ["X-Force/X-Force c010.cbz", "X-Force/X-Force c032.cbz"];
    let tree = crate::tests::tempdir("readers-chapter-back");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let early = walked(&conn, tree.path(), "a", &[chapter, other, EARLY[0]], None);
    derived(&conn);
    let entry = read_by(&conn, 11, chapter);
    assert_eq!(entry, read_by(&conn, 12, other), "the fixture");
    let away = tree.path().join("away.cbz");
    std::fs::rename(early.path.join(chapter), &away).expect("moves it away");
    scan::scan_root(&conn, &early).expect("walks it");
    settled(&mut conn);
    let later = walked(&conn, tree.path(), "b", &[FIRST_OF_2014], None);
    settled(&mut conn);
    std::fs::rename(&away, later.path.join(chapter)).expect("brings it back");
    scan::scan_root(&conn, &later).expect("walks it");

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2014)", chapter);
    assert_eq!(read, theirs, "{books:?}");
    let theirs = on_its_book(entry, "X-Force (2002)", other);
    assert_eq!(reads(&conn, 12), theirs, "{books:?}");
}

/// The title splits, and two of its chapters are in directories no run has. One
/// becomes the first volume of a run, which takes the title's row and the entry in
/// it, and the entry's other chapter has a new one. The first's reader is on the
/// volume, as they are in a title that doesn't split.
#[test]
fn a_chapter_that_becomes_a_runs_first_volume_takes_its_reader() {
    let [chapter, other] = ["X-Force/X-Force c010.cbz", "X-Force/X-Force c032.cbz"];
    let beside_2030 = "New/X-Force/X-Force c032.cbz";
    let tree = crate::tests::tempdir("readers-chapter-first-volume");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let of_2014 = "New/X-Force/X-Force v01 (2014).cbz";
    let of_2030 = "New/X-Force/X-Force v01 (2030).cbz";
    let later = walked(&conn, tree.path(), "b", &[of_2014], None);
    let early = walked(&conn, tree.path(), "a", &[chapter], None);
    let last = walked(&conn, tree.path(), "c", &[beside_2030, of_2030], None);
    derived(&conn);
    moved(&conn, (&last, beside_2030), (&later, other));
    settled(&mut conn);
    let entry = read_by(&conn, 11, chapter);
    assert_eq!(entry, read_by(&conn, 12, other), "the fixture");
    moved(&conn, (&early, chapter), (&early, EARLY[1]));

    let books = settled(&mut conn);

    let read = reads(&conn, 11);
    let theirs = on_its_book(read[0].0, "X-Force (2003)", EARLY[1]);
    assert_eq!(read, theirs, "{books:?}");
    let read = reads(&conn, 12);
    let theirs = on_its_book(read[0].0, "X-Force", other);
    assert_eq!(read, theirs, "{books:?}");
}

/// A chapter rewritten since its reader's place was saved is put in a volume of
/// its own run. No run's chapter is in the way there, so the place waits on the
/// entry, as it does in a title that never split.
#[test]
fn a_rewritten_chapters_reader_waits_as_a_volume_of_its_run_takes_it() {
    let [of_2002, beside] = ["X-Force/X-Force c013.cbz", "X-Force/X-Force c012.cbz"];
    let tree = crate::tests::tempdir("readers-chapter-taken");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    added(&conn, &early, &[of_2002, beside]);
    added(&conn, &later, &[FIRST_OF_2014]);
    derived(&conn);
    let entry = read_by(&conn, 11, of_2002);
    rewritten(&conn, &early, of_2002);
    settled(&mut conn);
    let sha256 = digest_of(&conn, &file_name(of_2002));
    crate::chapter_placements::put(&conn, &sha256, "X-Force (2002)", 2.0, None).expect("places it");

    settled(&mut conn);

    assert_eq!(
        entry_of(&conn, "X-Force (2002)"),
        [file_name(beside)],
        "the fixture"
    );
    assert_eq!(reads(&conn, 11)[0].0, entry);
}

/// 2014's extra leaves the title's entry for a work of its own, after the
/// volume its chapter is put in, as 2002's chapter there is rewritten and 2014
/// takes the row. The entry is 2002's then.
#[test]
fn an_extra_leaving_a_split_entry_keeps_no_other_run_from_it() {
    let of_2002 = "X-Force/X-Force c013.cbz";
    let of_2014 = ["X-Force/X-Force c050.cbz", "X-Force/X-Force c050.5.cbz"];
    let tree = crate::tests::tempdir("readers-extra");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let [early, later] = x_force_whole(&conn, tree.path());
    added(&conn, &early, &[of_2002]);
    added(&conn, &later, &of_2014);
    added(&conn, &later, &["X-Force/X-Force v06 (2015).cbz"]);
    derived(&conn);
    let entry = read_by(&conn, 11, of_2002);
    assert_eq!(entry, read_by(&conn, 12, of_2014[1]), "the fixture");
    let sha256 = digest_of(&conn, &file_name(of_2014[0]));
    crate::chapter_placements::put(&conn, &sha256, "X-Force", 4.0, None).expect("places it");
    rewritten(&conn, &early, of_2002);
    added(&conn, &later, &[FIRST_OF_2014]);

    settled(&mut conn);

    let extras = "SELECT count(*) FROM work WHERE between_volume IS NOT NULL";
    assert_eq!(scalar(&conn, extras), 1, "the fixture");
    assert_eq!(rows(&conn)[0].1, "X-Force (2014)", "the fixture");
    assert_eq!(
        reads(&conn, 11),
        on_its_book(entry, "X-Force (2002)", of_2002)
    );
}

/// One file of [`readers_stay_on_their_books`], whatever its name and bytes
/// have been: a volume, or a chapter.
#[derive(Clone)]
struct Kept {
    /// The directory of [`SHELVES`] it is named for, which gives its years and
    /// language wherever it is.
    of: usize,
    /// The one it is in, and which of [`INSIDE`] there.
    place: (usize, usize),
    chapter: bool,
    number: usize,
    again: bool,
    bytes: usize,
    there: bool,
}

/// The directories, each with its first year and its edition key. A
/// translation has the years of the first.
const SHELVES: [(&str, usize, Option<&str>); 4] = [
    ("a", 2002, None),
    ("b", 2014, None),
    ("c", 2030, None),
    ("ko", 2002, Some("ko")),
];

/// The title's directories in each of those. The last names a run, so its files read
/// that with no split, and the title stands under two names in the twin too.
const INSIDE: [&str; 3] = ["X-Force", "New/X-Force", "X-Force (2002)"];

/// How the files of a library of [`readers_stay_on_their_books`] are named.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Names {
    /// Nothing that can part the title: no year that reads as one, and no number.
    Twin,
    Years,
    /// With the number 2 before a volume's title and none of the years. Beside
    /// [`COMPANY`] it is dropped until another volume there has it.
    Numbers,
    /// With both.
    NumbersAndYears,
}

impl Names {
    fn are_numbered(self) -> bool {
        matches!(self, Self::Numbers | Self::NumbersAndYears)
    }
}

/// A book of another title in the first directory of a root, under another number.
const COMPANY: &str = "X-Force/9. Cable v01.cbz";

impl Kept {
    /// Its path under the tree.
    fn file(&self, names: Names) -> String {
        let (root, inside) = (SHELVES[self.place.0].0, INSIDE[self.place.1]);
        if self.chapter {
            return format!("{root}/{inside}/X-Force c{:03}.cbz", self.number);
        }
        let (_, first_year, key) = SHELVES[self.of];
        let again = if self.again { " - Again" } else { "" };
        let korean = if key.is_some() { " - Korean" } else { "" };
        let year = first_year + self.number - 1;
        let year = match names {
            Names::Twin | Names::Numbers => format!("y{year}"),
            Names::Years | Names::NumbersAndYears => year.to_string(),
        };
        let before = match names {
            Names::Twin | Names::Years => "",
            Names::Numbers | Names::NumbersAndYears => "2. ",
        };
        format!(
            "{root}/{inside}/{before}X-Force v{:02}{again}{korean} ({year}).cbz",
            self.number
        )
    }

    /// Another directory of the title that `dice` give what is in `place`: in any
    /// root of its language.
    fn elsewhere(place: (usize, usize), dice: &mut Dice) -> (usize, usize) {
        let places: Vec<(usize, usize)> = (0..SHELVES.len())
            .filter(|root| SHELVES[*root].2 == SHELVES[place.0].2)
            .flat_map(|root| (0..INSIDE.len()).map(move |inside| (root, inside)))
            .filter(|other| *other != place)
            .collect();
        places[dice.below(places.len())]
    }

    /// A number `dice` give a file of this one's kind and name. No chapter's is
    /// for two directories.
    fn numbered(&self, dice: &mut Dice) -> usize {
        if self.chapter {
            10 * (self.of + 1) + dice.below(4)
        } else {
            1 + dice.below(3)
        }
    }
}

/// The numbers a seed gives, the same on every run.
struct Dice(u64);

impl Dice {
    fn below(&mut self, bound: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        usize::try_from(self.0 >> 32).expect("32 bits fit") % bound
    }
}

/// What becomes of one file between two scans.
enum Change {
    /// It is at its path with the bytes it has now, whatever was there.
    Written,
    Gone,
    /// It was this.
    Moved(Kept),
    /// An admin files the work that has it in this series, or with `""` in the one
    /// it is in.
    Filed(&'static str),
}

/// What [`Changing::change`] is asked for, as often as each is here.
const ACTS: [usize; 12] = [0, 0, 1, 2, 2, 2, 3, 3, 4, 5, 6, 7];

/// Every file there has been, and the changes a seed makes to them.
struct Changing {
    books: Vec<Kept>,
    dice: Dice,
    written: usize,
    names: Names,
    /// Which roots have [`COMPANY`], where the names are numbered.
    company: [bool; 4],
}

impl Changing {
    /// One file arriving, going, rewritten, renamed or moved, a directory emptied
    /// into another, a chapter made a volume, or a volume filed by an admin, none of
    /// them a file in `changed`: one whose name and bytes both change has nothing to
    /// be found by. None where the change drawn can't be made.
    ///
    /// Of numbered names there are only volumes, none moved to another directory,
    /// and [`COMPANY`] comes and goes in place of that: a chapter, and a file in the
    /// directory named as a run, have their series from the directory's name, and one
    /// moved to where its number is read the other way is not a title's change.
    fn change(&mut self, act: usize, changed: &BTreeSet<usize>) -> Vec<(usize, Change)> {
        let numbered = self.names.are_numbered();
        if numbered && matches!(act, 4 | 5) {
            let root = self.dice.below(SHELVES.len());
            self.company[root] = !self.company[root];
            return Vec::new();
        }
        let mut candidates: Vec<usize> = (0..self.books.len())
            .filter(|at| self.books[*at].there == (act != 0) && !changed.contains(at))
            .collect();
        match act {
            6 => candidates.retain(|at| self.books[*at].chapter),
            7 => candidates.retain(|at| !self.books[*at].chapter),
            _ => {}
        }
        if act == 0 && (candidates.is_empty() || self.dice.below(2) == 0) {
            let of = self.dice.below(SHELVES.len());
            let inside = [0, 0, 0, if numbered { 1 } else { 2 }][self.dice.below(4)];
            let mut book = Kept {
                of,
                place: (of, inside),
                chapter: self.dice.below(4) == 0 && !numbered,
                number: 0,
                again: self.dice.below(2) == 0,
                bytes: self.written + 1,
                there: true,
            };
            book.number = book.numbered(&mut self.dice);
            if !self.fits(&book, None) {
                return Vec::new();
            }
            self.written += 1;
            self.books.push(book);
            return vec![(self.books.len() - 1, Change::Written)];
        }
        if candidates.is_empty() {
            return Vec::new();
        }
        let at = candidates[self.dice.below(candidates.len())];
        let change = match act {
            0 => {
                if self.dice.below(2) == 0 {
                    self.written += 1;
                    self.books[at].bytes = self.written;
                }
                self.books[at].there = true;
                Change::Written
            }
            1 => {
                self.books[at].there = false;
                Change::Gone
            }
            2 => {
                self.written += 1;
                self.books[at].bytes = self.written;
                Change::Written
            }
            3 | 6 => {
                let mut to = self.books[at].clone();
                if act == 6 {
                    to.chapter = false;
                    if self.dice.below(2) == 0 {
                        to.place = Kept::elsewhere(to.place, &mut self.dice);
                    }
                }
                to.number = to.numbered(&mut self.dice);
                to.again = !to.chapter && self.dice.below(2) == 0;
                if !self.fits(&to, Some(at)) {
                    return Vec::new();
                }
                Change::Moved(std::mem::replace(&mut self.books[at], to))
            }
            7 if numbered => Change::Filed(["", "Elsewhere"][self.dice.below(2)]),
            7 => Change::Filed(["X-Force", "X-Force (2002)", "X-Force (2014)"][self.dice.below(3)]),
            _ => {
                let place = self.books[at].place;
                let onto = Kept::elsewhere(place, &mut self.dice);
                let all = (0..self.books.len())
                    .filter(|at| self.books[*at].there && self.books[*at].place == place);
                let all: Vec<usize> = if act == 4 { vec![at] } else { all.collect() };
                if all.iter().any(|at| changed.contains(at)) {
                    return Vec::new();
                }
                return (all.into_iter())
                    .map(|at| {
                        let was = self.books[at].clone();
                        self.books[at].place = onto;
                        (at, Change::Moved(was))
                    })
                    .collect();
            }
        };
        vec![(at, change)]
    }

    /// Whether `book`, the one at `own` where it is not new, has a name no
    /// other file has had last.
    fn fits(&self, book: &Kept, own: Option<usize>) -> bool {
        !(self.books.iter().enumerate()).any(|(at, other)| {
            Some(at) != own
                && file_name(&other.file(Names::Years)) == file_name(&book.file(Names::Years))
        })
    }
}

/// What is changed before one scan, the files as they are then, and whether early
/// passes read them first.
struct Scan {
    books: Vec<Kept>,
    changes: Vec<(usize, Change)>,
    /// [`Changing::company`]
    company: [bool; 4],
    early: bool,
}

/// The ten scans of the library `seed` gives, its files named so.
fn scans(seed: u64, names: Names) -> Vec<Scan> {
    let mut shelf = Changing {
        books: Vec::new(),
        dice: Dice(seed * 0x9E37_79B9),
        written: 0,
        names,
        company: [names.are_numbered(); 4],
    };
    let mut scans = Vec::new();
    for scan in 0..10 {
        let count = if scan == 0 {
            8
        } else {
            1 + shelf.dice.below(4)
        };
        let mut changes = Vec::new();
        for _ in 0..count {
            let act = if scan == 0 {
                0
            } else {
                ACTS[shelf.dice.below(ACTS.len())]
            };
            let changed = changes.iter().map(|(at, _)| *at).collect();
            changes.extend(shelf.change(act, &changed));
        }
        scans.push(Scan {
            books: shelf.books.clone(),
            changes,
            company: shelf.company,
            early: shelf.dice.below(2) != 0,
        });
    }
    scans
}

/// A library of [`readers_stay_on_their_books`]: the one whose title splits, or its
/// twin.
struct Shelf {
    tree: crate::tests::TempDir,
    library: Library,
    roots: [scan::Root; 4],
    names: Names,
}

/// Whether a reader is on their own file.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Sees {
    Theirs,
    /// It is shown, and they are not on it.
    Another,
    /// No work shows it.
    Hidden,
}

impl Shelf {
    fn new(names: Names) -> Self {
        let tree = crate::tests::tempdir(match names {
            Names::Twin => "readers-twin",
            _ => "readers-any",
        });
        let library = Library::open_in_memory().expect("open");
        let roots = {
            let conn = library.conn();
            SHELVES.map(|(name, _, key)| walked(&conn, tree.path(), name, &[], key))
        };
        Self {
            tree,
            library,
            roots,
            names,
        }
    }

    fn path(&self, book: &Kept) -> PathBuf {
        self.tree.path().join(book.file(self.names))
    }

    /// `change` made to `book`, which has its new name and bytes. A file is of a size
    /// no other bytes have, since a walk reads one again by its size and its time.
    fn make(&self, book: &Kept, change: &Change) {
        let path = self.path(book);
        match change {
            Change::Written => {
                let label = "x".repeat(20 * book.bytes);
                write_archive_labelled(&path, 2 + book.bytes % 3, "jpg", &label);
            }
            Change::Gone => std::fs::remove_file(path).expect("removes the file"),
            Change::Moved(was) => {
                let directory = path.parent().expect("a directory");
                std::fs::create_dir_all(directory).expect("makes the directory");
                std::fs::rename(self.path(was), path).expect("moves the file");
            }
            Change::Filed(series) => {
                let works = self.holding(book).into_keys();
                for work in works {
                    if series.is_empty() {
                        let own = "UPDATE work SET series_id_hand = series_id WHERE id";
                        sql(&self.library.conn(), &format!("{own} = {work}"));
                        continue;
                    }
                    sql(
                        &self.library.conn(),
                        &format!(
                            "INSERT INTO series (sort_title) SELECT '{series}'
                              WHERE NOT EXISTS (SELECT 1 FROM series WHERE sort_title = '{series}');
                             UPDATE work SET series_id_hand = s.id, series_id = s.id
                               FROM (SELECT id FROM series WHERE sort_title = '{series}') s
                              WHERE work.id = {work}"
                        ),
                    );
                }
            }
        }
    }

    /// Whether one work has `book`'s file, and no other language's beside it.
    fn is_alone(&self, book: &Kept) -> bool {
        let works = self.holding(book);
        let conn = self.library.conn();
        let editions = |work| format!("SELECT count(*) FROM edition WHERE work_id = {work}");
        works.len() == 1 && works.keys().all(|work| scalar(&conn, &editions(work)) == 1)
    }

    /// The works that have `book`'s file, each with whether it shows it.
    fn holding(&self, book: &Kept) -> BTreeMap<i64, bool> {
        let path = self.path(book);
        let bytes = taiyaku_read::member_digest(&path).expect("hashes it");
        self.library
            .conn()
            .prepare(
                "SELECT w.id, max(f.shown)
                   FROM (SELECT edition_id, path, sha256, 1 AS shown FROM member
                         UNION ALL SELECT edition_id, path, sha256, 0 FROM spare) f
                   JOIN edition e ON e.id = f.edition_id JOIN work w ON w.id = e.work_id
                  WHERE w.missing_since IS NULL AND f.path = ?1 AND f.sha256 = ?2
                  GROUP BY w.id",
            )
            .and_then(|mut stmt| {
                stmt.query_map([path.to_string_lossy().as_ref(), &bytes], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })?
                .collect()
            })
            .expect("reads the works")
    }

    /// The reader `user` opens `book`, and has no other. One hidden here they opened
    /// before the copy that hides it came, so they are on the work that has it aside.
    fn open(&self, user: i64, book: &Kept) {
        let holding = self.holding(book);
        let file = book.file(self.names);
        let conn = self.library.conn();
        sql(
            &conn,
            &format!(
                "INSERT OR IGNORE INTO user (id, name, password_hash) VALUES ({user}, 'reader {user}', '')"
            ),
        );
        if holding.values().any(|shown| *shown) {
            opened(&conn, user, &file);
            return;
        }
        let hider = "SELECT m.path FROM spare s JOIN member m ON m.edition_id = s.edition_id
                       JOIN edition e ON e.id = s.edition_id JOIN work w ON w.id = e.work_id
                      WHERE w.missing_since IS NULL AND s.path LIKE '%/' || ?1 ORDER BY m.ordinal";
        let hider: String = conn
            .query_row(hider, [file_name(&file)], |r| r.get(0))
            .expect(&file);
        opened(&conn, user, &hider);
        let bytes = taiyaku_read::member_digest(&self.path(book)).expect("hashes it");
        for rows in ["progress", "note"] {
            sql(
                &conn,
                &format!(
                    "UPDATE {rows} SET at_sha256 = '{bytes}', at_nth = 0, at_page = 0, at_half = NULL
                      WHERE user_id = {user}"
                ),
            );
        }
    }

    /// Whether the reader `user` is on `book`, theirs, and the works their place and
    /// their note are on.
    fn sees(&self, user: i64, book: &Kept) -> (Sees, Vec<i64>) {
        let holding = self.holding(book);
        let read = reads(&self.library.conn(), user);
        let name = format!(": {}", file_name(&book.file(self.names)));
        let is_on = |(work, page): &(i64, String)| {
            holding.get(work) == Some(&true) && page.ends_with(&name)
        };
        let sees = if !holding.values().any(|shown| *shown) {
            Sees::Hidden
        } else if read.iter().all(is_on) {
            Sees::Theirs
        } else {
            Sees::Another
        };
        (sees, read.into_iter().map(|(work, _)| work).collect())
    }

    /// [`COMPANY`] put in the roots that have it, and taken out of the others.
    fn keep(&self, company: [bool; 4]) {
        for (root, there) in self.roots.iter().zip(company) {
            let path = root.path.join(COMPANY);
            if there && !path.exists() {
                archives(&root.path, &[COMPANY], 2);
            } else if !there && path.exists() {
                std::fs::remove_file(path).expect("removes the file");
            }
        }
    }

    /// The files walked and derived, after early passes where `early`.
    fn derive(&self, early: bool) {
        let conn = self.library.conn();
        for root in &self.roots {
            scan::scan_root(&conn, root).expect("walks it");
        }
        if early {
            filled(&conn);
        } else {
            derived(&conn);
        }
    }

    /// A derive with nothing changed. Answers whether it wrote, and whether it wrote a
    /// reader's row.
    fn derive_again(&self) -> (bool, bool) {
        let mut conn = self.library.conn();
        let before = every_row(&conn);
        let (commits, _) = commits_during(&mut conn, derived);
        (commits > 0, every_row(&conn) != before)
    }
}

/// Every reader's place and note: whose, on which work, and the page it names.
fn every_row(conn: &Connection) -> Vec<(i64, i64, i64, String)> {
    conn.prepare(
        "SELECT user_id, work_id, slot, ifnull(at_sha256, '') || ifnull(at_page, '') FROM progress
         UNION ALL
         SELECT user_id, work_id, slot, ifnull(at_sha256, '') || ifnull(at_page, '') FROM note
          ORDER BY 1, 2, 3, 4",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
            .collect()
    })
    .expect("reads the rows")
}

/// One library of [`readers_stay_on_their_books`] beside its twin, and their readers.
struct Pair {
    split: Shelf,
    twin: Shelf,
    /// By the file each opened, the works their rows are on in the first library.
    readers: BTreeMap<usize, Vec<i64>>,
    said: Vec<String>,
    /// The readers off their shown file where the twin's are too.
    mains: BTreeSet<usize>,
    /// Those off theirs while the twin hides it.
    unsaid: BTreeSet<usize>,
    /// The derives with nothing changed that wrote, and not in the twin.
    late: usize,
}

impl Pair {
    fn new(said: String, names: Names) -> Self {
        Self {
            split: Shelf::new(names),
            twin: Shelf::new(Names::Twin),
            readers: BTreeMap::new(),
            said: vec![said],
            mains: BTreeSet::new(),
            unsaid: BTreeSet::new(),
            late: 0,
        }
    }

    /// `scan`'s changes made to both libraries, and a scan of each. Every reader of a
    /// file that is there is judged, and one opens each file shown for the first time.
    fn scan(&mut self, scan: &Scan) {
        let Scan { books, early, .. } = scan;
        self.said.push(format!("scan, early passes: {early}"));
        for (at, change) in &scan.changes {
            let book = &books[*at];
            let file = book.file(self.split.names);
            self.said.push(match change {
                Change::Written => format!("  {file} is written, bytes {}", book.bytes),
                Change::Gone => format!("  {file} goes"),
                Change::Moved(was) => format!("  {} is now {file}", was.file(self.split.names)),
                Change::Filed(series) => format!("  {file} is filed in {series}"),
            });
            if matches!(change, Change::Filed(_))
                && !(self.split.is_alone(book) && self.twin.is_alone(book))
            {
                self.said.push("    not filed".to_owned());
                continue;
            }
            self.split.make(book, change);
            self.twin.make(book, change);
        }
        self.said.push(format!("  company: {:?}", scan.company));
        self.split.keep(scan.company);
        self.split.derive(*early);
        self.twin.derive(*early);
        let shown = |shelf: &Shelf| self::books(&shelf.library.conn()).join("\n    ");
        self.said.push(format!("  so\n    {}", shown(&self.split)));
        self.said.push(format!("  and\n    {}", shown(&self.twin)));
        let case = self.said.join("\n");

        let (writes, moves) = self.split.derive_again();
        let (twin_writes, twin_moves) = self.twin.derive_again();
        assert!(
            !moves || twin_moves,
            "an idle derive moves a reader\n{case}"
        );
        self.late += usize::from(writes && !twin_writes);

        for (at, was) in &mut self.readers {
            let book = &books[*at];
            let user = user_of(*at);
            for shelf in [&self.split, &self.twin] {
                let rows = reads(&shelf.library.conn(), user).len();
                assert_eq!(
                    rows,
                    2,
                    "the rows of the reader of {}\n{case}",
                    book.file(self.split.names)
                );
            }
            if !book.there {
                *was = reads(&self.split.library.conn(), user)
                    .into_iter()
                    .map(|(work, _)| work)
                    .collect();
                continue;
            }
            let who = format!("the reader of {}", book.file(self.split.names));
            let (sees, on) = self.split.sees(user, book);
            let (twin, _) = self.twin.sees(user, book);
            match (sees, twin) {
                (Sees::Theirs, Sees::Another) => self.twin.open(user, book),
                (Sees::Theirs, _) => {}
                (Sees::Another, Sees::Theirs) => {
                    panic!("{who} is off it, on {on:?}, and the twin's is on it\n{case}")
                }
                (Sees::Another, Sees::Another) => {
                    self.mains.insert(*at);
                    self.split.open(user, book);
                    self.twin.open(user, book);
                }
                (Sees::Another, Sees::Hidden) => {
                    self.unsaid.insert(*at);
                }
                (Sees::Hidden, _) => {
                    let has_it = self.split.holding(book);
                    let conn = self.split.library.conn();
                    for (work, was) in on.iter().zip(&*was) {
                        let folded = format!("SELECT count(*) FROM work WHERE id = {was}");
                        assert!(
                            work == was || has_it.contains_key(work) || scalar(&conn, &folded) == 0,
                            "{who} went from work {was} to {work} as it is hidden\n{case}"
                        );
                    }
                }
            }
            *was = self.split.sees(user, book).1;
        }
        for (at, book) in books.iter().enumerate().filter(|(_, book)| book.there) {
            let is_shown = self.split.holding(book).values().any(|shown| *shown);
            if is_shown && !self.readers.contains_key(&at) {
                self.split.open(user_of(at), book);
                self.twin.open(user_of(at), book);
                self.readers
                    .insert(at, self.split.sees(user_of(at), book).1);
            }
        }
    }
}

/// The reader of the file at `at` in [`Changing::books`].
fn user_of(at: usize) -> i64 {
    11 + i64::try_from(at).expect("few files")
}

/// Small libraries of one title in four directories, one a translation's, their files
/// arriving, going, coming back, changing and moving between directories.
///
/// What is right is known without asking the store: the check makes each change, so it
/// knows where every reader's file is. Beside each library is a twin with the same
/// changes and no year in a file's name, whose title never splits. A reader off a file
/// that is shown is a defect of the split where the twin's reader is on it. One the
/// twin has off theirs opens it again, so that both start the next scan alike: a twin
/// left on the wrong book can be right by a file coming to it.
#[test]
fn readers_stay_on_their_books() {
    // Seeds that fail, or change a count, as one of the rules of [`reading::follow_runs`]
    // is taken out. One picked at random can fail as it is, for one of several causes: a
    // file gone for a scan and back with other bytes, a translation that leaves a work its
    // reader stays on, and others that no rule covers. So a failing seed is no proof of a
    // new defect until it is seen to pass without the change.
    let seeds = [
        8, 11, 12, 17, 31, 55, 89, 151, 152, 184, 201, 240, 355, 402, 408, 471,
    ];
    assert_eq!(tallied(&seeds, Names::Years), (15, 1, 2));
}

/// The same with a reading-order number before every title, that rule 1 drops and
/// keeps as another title's book comes to its directory and goes. The twin's names have
/// no number. As above a seed picked at random can fail as it is: where two directories
/// read the number two ways at once, one title is two series, and what was one book of
/// the twin's is two.
#[test]
fn readers_stay_on_their_books_as_numbers_change() {
    let seeds = [
        16, 18, 30, 48, 75, 76, 104, 135, 144, 146, 150, 167, 181, 194, 215, 224,
    ];
    assert_eq!(tallied(&seeds, Names::Numbers), (8, 1, 1));
    // With years beside the number, so that a title splits as its number changes too.
    let seeds = [5, 7, 10, 11, 14];
    assert_eq!(tallied(&seeds, Names::NumbersAndYears), (1, 0, 0));
}

/// Over the libraries of `seeds`: how many readers were off their file in the twin
/// too, how many in the library while the twin had their file hidden, and how many
/// scans were followed by an idle derive that wrote only there.
fn tallied(seeds: &[u64], names: Names) -> (usize, usize, usize) {
    let (mut mains, mut unsaid, mut late) = (0, 0, 0);
    for &seed in seeds {
        let mut pair = Pair::new(format!("seed {seed}"), names);
        for scan in scans(seed, names) {
            pair.scan(&scan);
        }
        mains += pair.mains.len();
        unsaid += pair.unsaid.len();
        late += pair.late;
    }
    (mains, unsaid, late)
}
