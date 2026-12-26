//! A title that splits, or whose reading-order number is dropped, in the scan that
//! finds a chapter on the pages another has in their volume: the later one is that
//! one's spare, or an edition of its own where the library shows each copy. Each
//! reader has a place and a note on their file's second page, or on the third of a
//! volume. Then volumes that become editions of their own beside a longer copy, as
//! their title splits or in a run.

use super::*;
use crate::derive::chapter_tests::page_at;
use crate::derive::placement::tests::{show_each_copy, volume_pair_runs};

/// A volume of 2002's run, and the one of 2014 that splits the title.
const EARLY_BOOK: &str = "X-Force/X-Force v01 - early (2002).cbz";
const LATE_BOOK: &str = "X-Force/X-Force v01 - late (2014).cbz";
/// The two before their names had a year, one volume's copies.
const UNDATED: [&str; 2] = [
    "X-Force/X-Force v01 - early.cbz",
    "X-Force/X-Force v01 - late.cbz",
];
const CHAPTERS: [&str; 2] = [
    "X-Force/X-Force - c001.4.cbz",
    "X-Force/X-Force - c001.6.cbz",
];
/// The readers of the two chapters, and of the volume.
const READERS: [i64; 3] = [11, 12, 13];

struct Shelf {
    /// Held so that the files outlast the library.
    tree: crate::tests::TempDir,
    library: Library,
    /// The directory of the chapters, an edition `fan`.
    fan: scan::Root,
    /// The directory of the first volume.
    first: scan::Root,
}

impl Shelf {
    /// `volume` and the two `chapters` in the library Comics, the first chapter on
    /// the volume's pages 4 to 6, derived.
    fn of(volume: &str, chapters: &[&str; 2]) -> Self {
        let tree = crate::tests::tempdir("runs-spares");
        let library = Library::open_in_memory().expect("open");
        let (fan, first) = {
            let conn = library.conn();
            let first = shelve(&conn, tree.path(), "first", &[volume], 14);
            archives(&tree.path().join("fan"), chapters, 3);
            let fan = shelved_in(&conn, tree.path(), "fan", &["Comics"], Some("fan"));
            derived(&conn);
            on_its_pages(&conn, chapters[0], volume);
            derived(&conn);
            (fan, first)
        };
        Self {
            tree,
            library,
            fan,
            first,
        }
    }
}

/// `files` of `pages` pages each in a directory `name` of the library Comics.
fn shelve(conn: &Connection, tree: &Path, name: &str, files: &[&str], pages: usize) -> scan::Root {
    archives(&tree.join(name), files, pages);
    shelved_in(conn, tree, name, &["Comics"], None)
}

/// `chapter` is pages 4 to 6 of `volume`, each a member of an edition already.
fn on_its_pages(conn: &Connection, chapter: &str, volume: &str) {
    let (chapter, volume) = (file_name(chapter), file_name(volume));
    volume_pair_runs(conn, &chapter, &volume, 0.95, &[((0, 2), (4, 6))], (3, 14));
}

/// The place and the note of `user` on page `page` of `file`, counted from 0.
pub(super) fn reading(conn: &Connection, user: i64, file: &str, page: u32) {
    let work = read_by(conn, user, file);
    let place = crate::state::progress(conn, work, user)
        .expect("reads the place")
        .remove(0);
    let place = crate::Progress {
        slot: place.slot + page,
        edition: place.edition,
    };
    crate::state::put_progress(conn, work, user, &place).expect("keeps the place");
    let mut notes = crate::state::notes(conn, work, user).expect("reads the note");
    notes.notes[0].slot = place.slot;
    notes.notes[0].at = None;
    crate::state::put_notes(conn, work, user, &notes).expect("keeps the note");
}

/// What the place and the note of `user` open: the series, the edition's key, the
/// file and its page.
pub(super) fn opens(conn: &Connection, user: i64) -> [String; 2] {
    ["progress", "note"].map(|table| {
        let (work, series): (i64, String) = conn
            .query_row(
                &format!(
                    "SELECT w.id, s.sort_title FROM {table} r
                       JOIN work w ON w.id = r.work_id JOIN series s ON s.id = w.series_id
                      WHERE r.user_id = ?1"
                ),
                [user],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("one row of the reader's");
        let (key, slot) = if table == "progress" {
            let place =
                (crate::state::progress(conn, work, user).expect("reads the place")).remove(0);
            (place.edition, place.slot)
        } else {
            let note = (crate::state::notes(conn, work, user)
                .expect("reads the note")
                .notes)
                .remove(0);
            (note.edition, note.slot)
        };
        let (file, page) = page_at(conn, work, &key, slot.into()).expect("a page there");
        format!("{series} {key}: {file} p{page}")
    })
}

/// Each file of a volume or a chapter, as `series key: file`, a spare in brackets.
fn filed(conn: &Connection) -> Vec<String> {
    let mut files: Vec<String> = conn
        .prepare(
            "SELECT s.sort_title || ' ' || e.key || ': ', f.path, f.spare
               FROM (SELECT edition_id, path, 0 AS spare FROM member
                     UNION ALL SELECT edition_id, path, 1 FROM spare) f
               JOIN edition e ON e.id = f.edition_id
               JOIN work w ON w.id = e.work_id JOIN series s ON s.id = w.series_id",
        )
        .and_then(|mut statement| {
            statement
                .query_map([], |r| {
                    let (on, path): (String, String) = (r.get(0)?, r.get(1)?);
                    let file = file_name(&path);
                    Ok(if r.get(2)? {
                        format!("{on}({file})")
                    } else {
                        on + &file
                    })
                })?
                .collect()
        })
        .expect("reads the files");
    files.sort();
    files
}

/// `page` of `file` in the edition `on` names, as [`opens`] answers a place and a note.
pub(super) fn both(on: &str, file: &str, page: u32) -> [String; 2] {
    let at = format!("{on}: {} p{page}", file_name(file));
    [at.clone(), at]
}

/// 2014's volume splits the title in the scan that finds c001.6 on c001.4's pages in
/// 2002's. Its reader goes from its own entry to c001.4, which is shown, under the
/// run's name; the others stay on their files.
#[test]
fn a_split_takes_the_reader_of_a_new_spare_to_the_chapter_shown() {
    let shelf = Shelf::of(EARLY_BOOK, &CHAPTERS);
    let mut conn = shelf.library.conn();
    reading(&conn, READERS[0], CHAPTERS[0], 1);
    reading(&conn, READERS[1], CHAPTERS[1], 1);
    reading(&conn, READERS[2], EARLY_BOOK, 2);
    assert_eq!(
        opens(&conn, 12),
        both("X-Force fan", CHAPTERS[1], 1),
        "the fixture"
    );
    let row = numbers::row_of(&conn, "X-Force");
    shelve(&conn, shelf.tree.path(), "late", &[LATE_BOOK], 20);
    on_its_pages(&conn, CHAPTERS[1], EARLY_BOOK);

    settled(&mut conn);

    assert_eq!(numbers::row_of(&conn, "X-Force (2002)"), row);

    assert_eq!(
        filed(&conn),
        [
            "X-Force (2002) fan: (X-Force - c001.6.cbz)",
            "X-Force (2002) fan: X-Force - c001.4.cbz",
            "X-Force (2002) raw: X-Force v01 - early (2002).cbz",
            "X-Force (2014) raw: X-Force v01 - late (2014).cbz",
        ]
    );
    assert_eq!(opens(&conn, 11), both("X-Force (2002) fan", CHAPTERS[0], 1));
    assert_eq!(opens(&conn, 12), both("X-Force (2002) fan", CHAPTERS[0], 1));
    assert_eq!(opens(&conn, 13), both("X-Force (2002) raw", EARLY_BOOK, 2));
}

/// The two volumes are one work until their names have years. 2002's then has a work
/// of its own, with the chapters, and its directory of chapters has another key: the
/// reader of c001.4 follows the file to both, and that of c001.6 its shown copy.
#[test]
fn a_split_and_a_new_key_take_both_chapters_readers_to_the_new_work() {
    let shelf = Shelf::of(UNDATED[0], &CHAPTERS);
    let mut conn = shelf.library.conn();
    let late = shelve(&conn, shelf.tree.path(), "late", &[UNDATED[1]], 20);
    derived(&conn);
    reading(&conn, READERS[0], CHAPTERS[0], 1);
    reading(&conn, READERS[1], CHAPTERS[1], 1);
    reading(&conn, READERS[2], UNDATED[1], 2);
    on_its_pages(&conn, CHAPTERS[1], UNDATED[0]);
    moved(
        &conn,
        (&shelf.first, UNDATED[0]),
        (&shelf.first, EARLY_BOOK),
    );
    moved(&conn, (&late, UNDATED[1]), (&late, LATE_BOOK));
    let key = format!(
        "UPDATE root SET edition_key = 'en' WHERE id = {}",
        shelf.fan.id
    );
    sql(&conn, &key);

    settled(&mut conn);

    assert_eq!(opens(&conn, 11), both("X-Force (2002) en", CHAPTERS[0], 1));
    assert_eq!(opens(&conn, 12), both("X-Force (2002) en", CHAPTERS[0], 1));
    assert_eq!(opens(&conn, 13), both("X-Force (2014) raw", LATE_BOOK, 2));
}

/// A book beside it drops the 7 of 7 Seeds in the scan that finds c001.6 on c001.4's
/// pages. Chapters whose names have the number and ones whose names do not have the
/// same readers after it.
#[test]
fn a_dropped_number_takes_the_reader_of_a_new_spare_to_the_chapter_shown() {
    let volume = "Mixed/7 Seeds v01.cbz";
    for chapters in [
        ["Seeds/Seeds - c001.4.cbz", "Seeds/Seeds - c001.6.cbz"],
        [
            "7 Seeds/7 Seeds - c001.4.cbz",
            "7 Seeds/7 Seeds - c001.6.cbz",
        ],
    ] {
        let shelf = Shelf::of(volume, &chapters);
        let mut conn = shelf.library.conn();
        reading(&conn, READERS[0], chapters[0], 1);
        reading(&conn, READERS[1], chapters[1], 1);
        reading(&conn, READERS[2], volume, 2);
        assert_eq!(
            opens(&conn, 12),
            both("7 Seeds fan", chapters[1], 1),
            "the fixture"
        );
        added(&conn, &shelf.first, &["Mixed/86 v01.cbz"]);
        on_its_pages(&conn, chapters[1], volume);

        settled(&mut conn);

        assert_eq!(opens(&conn, 11), both("Seeds fan", chapters[0], 1));
        assert_eq!(opens(&conn, 12), both("Seeds fan", chapters[0], 1));
        assert_eq!(opens(&conn, 13), both("Seeds raw", volume, 2));
        let spare = format!("Seeds fan: ({})", file_name(chapters[1]));
        assert!(filed(&conn).contains(&spare), "{:?}", filed(&conn));
    }
}

/// Where the library shows each copy, c001.6 and the smaller volume are editions of
/// their own. Their readers stay on them through a split, be it one that leaves the
/// chapters' work where it is or one that gives 2002 a new work.
#[test]
fn a_split_leaves_the_reader_of_a_copys_own_edition_on_it() {
    let shelf = Shelf::of(UNDATED[0], &CHAPTERS);
    let mut conn = shelf.library.conn();
    let late = shelve(&conn, shelf.tree.path(), "late", &[UNDATED[1]], 20);
    show_each_copy(&conn, "Comics", true);
    on_its_pages(&conn, CHAPTERS[1], UNDATED[0]);
    derived(&conn);
    reading(&conn, READERS[0], CHAPTERS[0], 1);
    reading(&conn, READERS[1], CHAPTERS[1], 1);
    reading(&conn, READERS[2], UNDATED[0], 2);
    assert_eq!(
        opens(&conn, 12),
        both("X-Force fan-2", CHAPTERS[1], 1),
        "the fixture"
    );
    assert_eq!(
        opens(&conn, 13),
        both("X-Force raw-2", UNDATED[0], 2),
        "the fixture"
    );
    moved(
        &conn,
        (&shelf.first, UNDATED[0]),
        (&shelf.first, EARLY_BOOK),
    );
    moved(&conn, (&late, UNDATED[1]), (&late, LATE_BOOK));

    settled(&mut conn);

    let stays = |conn: &Connection, when: &str| {
        assert_eq!(
            opens(conn, 11),
            both("X-Force (2002) fan", CHAPTERS[0], 1),
            "{when}"
        );
        assert_eq!(
            opens(conn, 12),
            both("X-Force (2002) fan-2", CHAPTERS[1], 1),
            "{when}"
        );
        assert_eq!(
            opens(conn, 13),
            both("X-Force (2002) raw", EARLY_BOOK, 2),
            "{when}"
        );
    };
    stays(&conn, "a new work");
    let third = "X-Force/X-Force v01 - third (2020).cbz";
    shelve(&conn, shelf.tree.path(), "third", &[third], 20);

    settled(&mut conn);

    stays(&conn, "another run");
}

/// Two copies of each run's volume, one work until their names have years, each an
/// edition of its own: every reader stays on their file, whichever of the keys
/// `raw-N` the split gives another file.
#[test]
fn a_volumes_copies_keep_their_readers_through_a_split() {
    let names = ["a", "b", "c", "d"];
    for pages in [
        [6, 9, 12, 15],
        [15, 12, 9, 6],
        [6, 15, 9, 12],
        [12, 9, 15, 6],
    ] {
        let tree = crate::tests::tempdir("runs-volume-copies");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        let undated = names.map(|name| format!("X-Force/X-Force v01 - {name}.cbz"));
        let dated = names.map(|name| {
            let year = if name < "c" { 2002 } else { 2014 };
            format!("X-Force/X-Force v01 - {name} ({year}).cbz")
        });
        let roots: Vec<scan::Root> = (0..4)
            .map(|at| shelve(&conn, tree.path(), names[at], &[&undated[at]], pages[at]))
            .collect();
        show_each_copy(&conn, "Comics", true);
        derived(&conn);
        for (user, file) in (11..).zip(&undated) {
            reading(&conn, user, file, 2);
        }
        for (at, root) in roots.iter().enumerate() {
            moved(&conn, (root, &undated[at]), (root, &dated[at]));
        }

        settled(&mut conn);

        for (user, file) in (11..).zip(&dated) {
            let theirs = format!(": {} p2", file_name(file));
            let opened = opens(&conn, user);
            let theirs = opened.iter().all(|at| at.ends_with(&theirs));
            assert!(theirs, "{pages:?}: {file} opens {opened:?}");
        }
    }
}

/// 2014's volume splits the title in the scan that gives a volume's directory the key
/// of another copy of it. The volume is that key's second copy, and its reader is on
/// that edition, not on the one with the plain key.
#[test]
fn a_split_and_a_new_key_take_a_reader_to_a_copys_own_edition() {
    let shelf = Shelf::of(EARLY_BOOK, &CHAPTERS);
    let mut conn = shelf.library.conn();
    let longer = "X-Force/X-Force v01 - longer (2002).cbz";
    archives(&shelf.tree.path().join("longer"), &[longer], 20);
    shelved_in(&conn, shelf.tree.path(), "longer", &["Comics"], Some("en"));
    show_each_copy(&conn, "Comics", true);
    derived(&conn);
    reading(&conn, READERS[2], EARLY_BOOK, 2);
    assert_eq!(
        opens(&conn, 13),
        both("X-Force raw", EARLY_BOOK, 2),
        "the fixture"
    );
    archives(&shelf.tree.path().join("late"), &[LATE_BOOK], 20);
    shelved_in(&conn, shelf.tree.path(), "late", &["Comics"], Some("en"));
    let key = format!(
        "UPDATE root SET edition_key = 'en' WHERE id = {}",
        shelf.first.id
    );
    sql(&conn, &key);

    settled(&mut conn);

    assert_eq!(opens(&conn, 13), both("X-Force (2002) en-2", EARLY_BOOK, 2));
}

/// In a title in runs a volume takes a key under which a longer copy of it is shown.
/// Its reader goes to that copy, where one of a title with no split waits under the
/// old key, and is back on their file once the volume has its old key.
#[test]
fn a_run_takes_a_hidden_volumes_reader_to_the_copy_shown_and_back() {
    let shelf = Shelf::of(EARLY_BOOK, &CHAPTERS);
    let mut conn = shelf.library.conn();
    let longer = "X-Force/X-Force v01 - longer (2002).cbz";
    for (name, file) in [("longer", longer), ("late", LATE_BOOK)] {
        archives(&shelf.tree.path().join(name), &[file], 20);
        shelved_in(&conn, shelf.tree.path(), name, &["Comics"], Some("en"));
    }
    derived(&conn);
    reading(&conn, READERS[2], EARLY_BOOK, 2);
    let theirs = opens(&conn, 13);
    assert_eq!(theirs, both("X-Force raw", EARLY_BOOK, 2), "the fixture");
    let id = shelf.first.id;
    sql(
        &conn,
        &format!("UPDATE root SET edition_key = 'en' WHERE id = {id}"),
    );

    settled(&mut conn);

    let spare = format!("X-Force (2002) en: ({})", file_name(EARLY_BOOK));
    assert!(filed(&conn).contains(&spare), "{:?}", filed(&conn));
    assert_eq!(opens(&conn, 13), both("X-Force (2002) en", longer, 2));
    sql(
        &conn,
        &format!("UPDATE root SET edition_key = NULL WHERE id = {id}"),
    );

    settled(&mut conn);

    assert_eq!(opens(&conn, 13), theirs, "back");
}

/// Two directories are given a run each in the scan that finds the chapter of one on
/// the pages the other's has in a volume that is in neither: the two are copies there,
/// in the title's own series or in the one an admin filed the volume in, and neither
/// reader goes to a run.
#[test]
fn chapters_of_two_runs_on_one_volumes_pages_are_copies_in_its_work() {
    let undated = ["X-Force/X-Force v02 - c.cbz", "X-Force/X-Force v02 - d.cbz"];
    let dated = [
        "X-Force/X-Force v02 - c (2003).cbz",
        "X-Force/X-Force v02 - d (2015).cbz",
    ];
    for filed_in in [None, Some("Hand")] {
        let tree = crate::tests::tempdir("runs-spares");
        let library = Library::open_in_memory().expect("open");
        let mut conn = library.conn();
        shelve(&conn, tree.path(), "volume", &[EARLY_BOOK], 14);
        let roots = [0, 1].map(|at| {
            let name = ["c", "d"][at];
            archives(&tree.path().join(name), &[undated[at], CHAPTERS[at]], 3);
            shelved_in(&conn, tree.path(), name, &["Comics"], Some("fan"))
        });
        derived(&conn);
        on_its_pages(&conn, CHAPTERS[0], EARLY_BOOK);
        derived(&conn);
        if let Some(series) = filed_in {
            an_admin_files(&conn, &file_name(EARLY_BOOK), series);
            derived(&conn);
        }
        let series = filed_in.unwrap_or("X-Force");
        reading(&conn, READERS[0], CHAPTERS[0], 1);
        reading(&conn, READERS[1], CHAPTERS[1], 1);
        assert_eq!(
            opens(&conn, 12),
            both("X-Force fan", CHAPTERS[1], 1),
            "the fixture"
        );
        on_its_pages(&conn, CHAPTERS[1], EARLY_BOOK);
        for (at, root) in roots.iter().enumerate() {
            moved(&conn, (root, undated[at]), (root, dated[at]));
        }

        settled(&mut conn);

        let mut expected = vec![
            format!("{series} fan: (X-Force - c001.6.cbz)"),
            format!("{series} fan: X-Force - c001.4.cbz"),
            format!("{series} raw: X-Force v01 - early (2002).cbz"),
            "X-Force (2003) fan: X-Force v02 - c (2003).cbz".to_owned(),
            "X-Force (2015) fan: X-Force v02 - d (2015).cbz".to_owned(),
        ];
        expected.sort();
        assert_eq!(filed(&conn), expected);
        let shown = both(&format!("{series} fan"), CHAPTERS[0], 1);
        assert_eq!(opens(&conn, 11), shown);
        assert_eq!(opens(&conn, 12), shown);
    }
}

/// The key of a copy's own edition is gone while the library shows no copy apart, and
/// back once it does again: a reader in a run waits under it.
#[test]
fn a_reader_waits_for_a_copys_own_edition_while_none_is_shown() {
    let shelf = Shelf::of(EARLY_BOOK, &CHAPTERS);
    let mut conn = shelf.library.conn();
    show_each_copy(&conn, "Comics", true);
    on_its_pages(&conn, CHAPTERS[1], EARLY_BOOK);
    shelve(&conn, shelf.tree.path(), "late", &[LATE_BOOK], 20);
    derived(&conn);
    reading(&conn, READERS[1], CHAPTERS[1], 1);
    let theirs = both("X-Force (2002) fan-2", CHAPTERS[1], 1);
    assert_eq!(opens(&conn, 12), theirs, "the fixture");
    show_each_copy(&conn, "Comics", false);

    settled(&mut conn);

    for table in ["progress", "note"] {
        let waiting = format!("SELECT count(*) FROM {table} WHERE edition = 'fan-2'");
        assert_eq!(scalar(&conn, &waiting), 1, "{table}");
    }
    show_each_copy(&conn, "Comics", true);

    settled(&mut conn);

    assert_eq!(opens(&conn, 12), theirs);
}

/// Files of the library Comics, which shows each copy, each in a directory of its own
/// with its edition key and pages, derived. The reader is on page 3 of the last.
struct Copies {
    /// Held so that the files outlast the library.
    _tree: crate::tests::TempDir,
    library: Library,
    roots: Vec<scan::Root>,
}

impl Copies {
    fn of(directories: &[(&str, &[&str], usize)]) -> Self {
        let tree = crate::tests::tempdir("runs-copies");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let mut roots = Vec::new();
        for (at, (key, files, pages)) in directories.iter().enumerate() {
            let name = format!("r{at}");
            archives(&tree.path().join(&name), files, *pages);
            roots.push(shelved_in(
                &conn,
                tree.path(),
                &name,
                &["Comics"],
                Some(key),
            ));
        }
        show_each_copy(&conn, "Comics", true);
        derived(&conn);
        let (_, files, _) = directories.last().expect("a directory");
        reading(&conn, READERS[2], files[0], 2);
        drop(conn);
        Self {
            _tree: tree,
            library,
            roots,
        }
    }
}

/// A volume of 2002's run takes the key of a longer copy in the scan that splits the
/// title. It is an edition of its own in another work than its reader's, which 2014's
/// volume keeps, and the reader goes to it, not to the longer copy.
#[test]
fn a_reader_goes_to_a_copy_that_a_split_makes_an_edition_of_another_work() {
    let late = "X-Force/X-Force v01 - late.cbz";
    let longer = "X-Force/X-Force v01 - longer (2002).cbz";
    let shelf = Copies::of(&[
        ("en", &[longer], 20),
        ("en", &[late], 30),
        ("jp", &[EARLY_BOOK], 14),
    ]);
    let mut conn = shelf.library.conn();
    let theirs = both("X-Force jp", EARLY_BOOK, 2);
    assert_eq!(opens(&conn, 13), theirs, "the fixture");
    let [_, late_in, early_in] = &shelf.roots[..] else {
        panic!("three directories");
    };
    moved(&conn, (late_in, late), (late_in, LATE_BOOK));
    let key = format!(
        "UPDATE root SET edition_key = 'en' WHERE id = {}",
        early_in.id
    );
    sql(&conn, &key);

    settled(&mut conn);

    assert_eq!(opens(&conn, 13), both("X-Force (2002) en-2", EARLY_BOOK, 2));
}

/// A longer volume of an earlier year is moved beside the only one of a run, which it
/// hides, and the run has the earlier year's name and work. The reader goes to their
/// own file there, also where that was rewritten in the same scan.
#[test]
fn a_reader_goes_to_their_copy_as_a_longer_one_takes_its_run() {
    let longer = "X-Force/X-Force v02 - longer (2003).cbz";
    let mine = "X-Force/X-Force v02 - mine (2031).cbz";
    for is_rewritten in [false, true] {
        let shelf = Copies::of(&[
            ("en", &[longer], 20),
            ("en", &[LATE_BOOK, "X-Force/X-Force v02 (2015).cbz"], 30),
            ("en", &[mine], 14),
        ]);
        let mut conn = shelf.library.conn();
        let theirs = both("X-Force (2031) en", mine, 2);
        assert_eq!(opens(&conn, 13), theirs, "the fixture");
        moved(&conn, (&shelf.roots[0], longer), (&shelf.roots[2], longer));
        if is_rewritten {
            rewritten(&conn, &shelf.roots[2], mine);
        }

        settled(&mut conn);

        let theirs = both("X-Force (2003) en-2", mine, 2);
        assert_eq!(opens(&conn, 13), theirs, "rewritten: {is_rewritten}");
    }
}

/// The only book of a run is moved to another run's directory, beside a longer copy of
/// its number. Its own run has no book then, and its reader goes to its edition in the
/// other, whether the title still splits or not.
#[test]
fn a_reader_goes_with_a_book_moved_beside_a_longer_copy_in_another_run() {
    let mine = "X-Force/X-Force v02 - mine (2015).cbz";
    let first: &[&str] = &[
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v02 - longer (2003).cbz",
    ];
    let third: &[&str] = &["X-Force/X-Force v02 - other (2030).cbz"];
    let theirs: (&str, &[&str], usize) = ("en", &[mine], 14);
    for (directories, series) in [
        (vec![("en", first, 20), theirs], "X-Force"),
        (
            vec![("en", first, 20), ("en", third, 30), theirs],
            "X-Force (2002)",
        ),
    ] {
        let shelf = Copies::of(&directories);
        let mut conn = shelf.library.conn();
        assert_eq!(
            opens(&conn, 13),
            both("X-Force (2015) en", mine, 2),
            "the fixture"
        );
        let from = shelf.roots.last().expect("their directory");
        moved(&conn, (from, mine), (&shelf.roots[0], mine));

        settled(&mut conn);

        assert_eq!(opens(&conn, 13), both(&format!("{series} en-2"), mine, 2));
    }
}

/// A volume is rewritten and takes the key of a longer copy in the scan that splits the
/// title, and its work stays its own. The reader goes to the volume's own edition there,
/// not to the longer copy.
#[test]
fn a_reader_goes_to_a_rewritten_copys_own_edition_in_their_work() {
    let longer = "X-Force/X-Force v01 - longer (2002).cbz";
    let shelf = Copies::of(&[("en", &[longer], 20), ("jp", &[EARLY_BOOK], 14)]);
    let mut conn = shelf.library.conn();
    let theirs = both("X-Force jp", EARLY_BOOK, 2);
    assert_eq!(opens(&conn, 13), theirs, "the fixture");
    let tree = shelf.roots[0].path.parent().expect("the tree").to_owned();
    archives(&tree.join("late"), &[LATE_BOOK], 30);
    shelved_in(&conn, &tree, "late", &["Comics"], Some("en"));
    let [_, early_in] = &shelf.roots[..] else {
        panic!("two directories");
    };
    rewritten(&conn, early_in, EARLY_BOOK);
    let key = format!(
        "UPDATE root SET edition_key = 'en' WHERE id = {}",
        early_in.id
    );
    sql(&conn, &key);

    settled(&mut conn);

    assert_eq!(opens(&conn, 13), both("X-Force (2002) en-2", EARLY_BOOK, 2));
}

/// A title under two directories' names, not split. c001.2, c001.4 and c001.8 are on
/// one volume's pages, and c001.4 is shown while c001.2 is gone. Then c001.2 is back,
/// c001.1 is gone and c001.4 has the bytes of c001.8, which are an edition of their
/// own. With no split the place and the note stay in their edition, on the same page
/// of c001.2, now shown there: asked for as in a title that split, they would go to
/// the edition of c001.4's bytes.
#[test]
fn a_chapter_that_takes_a_copys_bytes_with_no_split_leaves_its_reader_in_its_edition() {
    let volume = "X-Force/X-Force v01.cbz";
    let [first, back, theirs, copy] =
        [1, 2, 4, 8].map(|n| format!("X-Force/X-Force - c001.{n}.cbz"));
    let tree = crate::tests::tempdir("runs-no-split");
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    shelve(&conn, tree.path(), "a", &[volume], 14);
    let other = "X-Force (2002)/X-Force v02 (2003).cbz";
    shelve(&conn, tree.path(), "b", &[other], 14);
    archives(
        &tree.path().join("fan"),
        &[&first, &back, &theirs, &copy],
        3,
    );
    let fan = shelved_in(&conn, tree.path(), "fan", &["Comics"], Some("fan"));
    show_each_copy(&conn, "Comics", true);
    derived(&conn);
    let (chapter, whole) = (file_name(&first), file_name(volume));
    volume_pair_runs(&conn, &chapter, &whole, 0.95, &[((0, 2), (0, 2))], (3, 14));
    for chapter in [&back, &theirs, &copy] {
        on_its_pages(&conn, chapter, volume);
    }
    derived(&conn);
    let away = tree.path().join("away.cbz");
    std::fs::rename(fan.path.join(&back), &away).expect("takes it away");
    scan::scan_root(&conn, &fan).expect("walks it");
    derived(&conn);
    reading(&conn, READERS[2], &theirs, 1);
    assert_eq!(
        opens(&conn, 13),
        both("X-Force fan", &theirs, 1),
        "the fixture"
    );
    std::fs::rename(&away, fan.path.join(&back)).expect("puts it back");
    std::fs::remove_file(fan.path.join(&first)).expect("deletes it");
    let now = fan.path.join(&theirs);
    std::fs::rename(fan.path.join(&copy), &now).expect("replaces it");
    std::fs::File::options()
        .write(true)
        .open(&now)
        .expect("opens it")
        .set_modified(std::time::SystemTime::now() + std::time::Duration::from_secs(10))
        .expect("stamps it as changed");
    scan::scan_root(&conn, &fan).expect("walks it");

    settled(&mut conn);

    let own = format!("X-Force fan-3: {}", file_name(&theirs));
    assert!(filed(&conn).contains(&own), "{:?}", filed(&conn));
    assert_eq!(opens(&conn, 13), both("X-Force fan", &back, 1));
}
