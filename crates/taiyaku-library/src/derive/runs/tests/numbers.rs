//! A series whose name loses its reading-order number, or gets it back, by what
//! else is in its directory: its row, the chapters placed in it and its readers.

use super::*;

/// Beside one another, one book of each title: the first's number is read as a
/// reading order's, and is the title's own once [`SECOND`] repeats it.
const FIRST: &str = "Mixed/7 Seeds v01.cbz";
const SECOND: &str = "Mixed/7 Seeds v02.cbz";
const BESIDE: &str = "Mixed/86 v01.cbz";
/// A book of a title spelled with no number, in another directory.
const PLAIN: &str = "Other/Seeds v05.cbz";
/// Two of the numbered title in a directory that gives it no company.
const NUMBERED: [&str; 2] = ["Alone/7 Seeds v05.cbz", "Alone/7 Seeds v06.cbz"];

struct Shelf {
    /// Held so that the files outlast the library.
    _tree: crate::tests::TempDir,
    library: Library,
    root: scan::Root,
}

impl Shelf {
    /// `files` in one root, derived.
    fn of(files: &[&str]) -> Self {
        let tree = crate::tests::tempdir("numbers");
        let library = store();
        let root = {
            let conn = library.conn();
            let root = walked(&conn, tree.path(), "a", files, None);
            derived(&conn);
            root
        };
        Self {
            _tree: tree,
            library,
            root,
        }
    }
}

/// The id of the one row named `series`.
pub(super) fn row_of(conn: &Connection, series: &str) -> i64 {
    let of_name: Vec<i64> = (rows(conn).into_iter())
        .filter_map(|(id, name)| (name == series).then_some(id))
        .collect();
    assert_eq!(of_name.len(), 1, "{series} among {:?}", rows(conn));
    of_name[0]
}

/// A cover, a tag and a typed title given to `series`. Answers its row.
fn edited(conn: &Connection, series: &str) -> i64 {
    let id = row_of(conn, series);
    sql(
        conn,
        &format!(
            "UPDATE series SET custom_cover_sha256 = 'cover' WHERE id = {id};
             INSERT OR IGNORE INTO tag (id, name) VALUES (1, 'plants');
             INSERT INTO series_tag (series_id, tag_id) VALUES ({id}, 1);
             INSERT INTO series_title (series_id, title, hand) VALUES ({id}, 'Typed', 1);"
        ),
    );
    id
}

/// `series` is the row `id` with what [`edited`] gave it.
fn assert_edited(conn: &Connection, id: i64, series: &str) {
    assert_eq!(row_of(conn, series), id, "{series} in {:?}", rows(conn));
    let kept = format!(
        "SELECT count(*) FROM series s JOIN series_tag t ON t.series_id = s.id
          WHERE s.id = {id} AND s.custom_cover_sha256 = 'cover'"
    );
    assert_eq!(scalar(conn, &kept), 1, "the cover and the tag of {series}");
    let named = [(series.to_owned(), false), ("Typed".to_owned(), true)];
    assert_eq!(titles(conn, id), named);
    assert_titles_are_indexed(conn);
}

/// Each way a number is lost or regained by the whole title: the files before,
/// what comes and what goes, and the name before and after.
type Turn = (
    &'static [&'static str],
    &'static [&'static str],
    &'static [&'static str],
    [&'static str; 2],
);
const TURNS: [Turn; 4] = [
    (&[FIRST, BESIDE], &[SECOND], &[], ["Seeds", "7 Seeds"]),
    (&[FIRST, BESIDE], &[], &[BESIDE], ["Seeds", "7 Seeds"]),
    (&[FIRST], &[BESIDE], &[], ["7 Seeds", "Seeds"]),
    (
        &[FIRST, SECOND, BESIDE],
        &[],
        &[SECOND],
        ["7 Seeds", "Seeds"],
    ),
];

#[test]
fn a_series_keeps_its_row_as_its_number_goes_and_comes_back() {
    for (files, coming, going, [before, after]) in TURNS {
        let shelf = Shelf::of(files);
        let mut conn = shelf.library.conn();
        let id = edited(&conn, before);
        added(&conn, &shelf.root, coming);
        taken(&conn, &shelf.root, going);

        settled(&mut conn);

        assert_edited(&conn, id, after);
        assert!(!shelf_names(&conn).contains(before), "{before} is gone");

        added(&conn, &shelf.root, going);
        taken(&conn, &shelf.root, coming);
        settled(&mut conn);
        assert_edited(&conn, id, before);
    }
}

/// Every series a book is shown in.
fn shelf_names(conn: &Connection) -> BTreeSet<String> {
    super::shelf(conn).into_keys().collect()
}

/// The row stays with [`PLAIN`] or [`NUMBERED`] in half of them, so the book is
/// found in another series than its own.
#[test]
fn a_book_rewritten_as_its_number_changes_keeps_its_reader() {
    for stays in [false, true] {
        for (files, coming, going, [before, after]) in TURNS {
            let shelf = Shelf::of(files);
            let mut conn = shelf.library.conn();
            if stays && before == "Seeds" {
                added(&conn, &shelf.root, &[PLAIN]);
            } else if stays {
                added(&conn, &shelf.root, &NUMBERED);
            }
            derived(&conn);
            let count = books(&conn).len();
            let row = row_of(&conn, before);
            let work = read_by(&conn, 11, FIRST);
            rewritten(&conn, &shelf.root, FIRST);
            added(&conn, &shelf.root, coming);
            taken(&conn, &shelf.root, going);

            let books = settled(&mut conn);

            let case = format!("{before} to {after}, others in its row: {stays}: {books:?}");
            assert_eq!(reads(&conn, 11), on_its_book(work, after, FIRST), "{case}");
            assert_eq!(books.len(), count + coming.len(), "{case}");
            let kept = if stays { before } else { after };
            assert_eq!(row_of(&conn, kept), row, "{case}");
        }
    }
}

/// Its new name and bytes leave it only its number and the directory it was in.
#[test]
fn a_book_replaced_as_its_number_changes_keeps_its_reader() {
    let new = "Mixed/7 Seeds v01 again.cbz";
    for stays in [false, true] {
        for (files, coming, going, [before, after]) in TURNS {
            let shelf = Shelf::of(files);
            let mut conn = shelf.library.conn();
            if stays && before == "Seeds" {
                added(&conn, &shelf.root, &[PLAIN]);
            } else if stays {
                added(&conn, &shelf.root, &NUMBERED);
            }
            derived(&conn);
            let work = read_by(&conn, 11, FIRST);
            taken(&conn, &shelf.root, &[FIRST]);
            archives(&shelf.root.path, &[new], 3);
            added(&conn, &shelf.root, coming);
            taken(&conn, &shelf.root, going);

            let books = settled(&mut conn);

            let case = format!("{before} to {after}, others in its row: {stays}: {books:?}");
            assert_eq!(reads(&conn, 11), on_its_book(work, after, new), "{case}");
        }
    }
}

/// The store as a scan that dropped no number left it: each of `files`' works in a
/// row of the title its name gives.
fn as_numbered(conn: &Connection, files: &[(&str, String)]) {
    for (file, series) in files {
        an_admin_files(conn, &file_name(file), series);
        sql(
            conn,
            &format!(
                "INSERT INTO series_title (series_id, title, hand)
                 SELECT id, sort_title, 0 FROM series s WHERE sort_title = '{series}'
                    AND NOT EXISTS (SELECT 1 FROM series_title t WHERE t.series_id = s.id)"
            ),
        );
    }
    sql(
        conn,
        "UPDATE work SET series_id_hand = NULL;
         DELETE FROM series WHERE NOT EXISTS (SELECT 1 FROM work WHERE series_id = series.id)",
    );
}

const FANTASTIC: [&str; 4] = [
    "Run/01. Fantastic Four v01.cbz",
    "Run/02. Fantastic Four v02.cbz",
    "Run/02. Fantastic Four v03.cbz",
    "Run/03. Fantastic Four v04.cbz",
];

/// The row of the second number holds the most books, or as many as each other and
/// is the oldest. The others keep what they were given, with no book.
#[test]
fn numbered_series_become_one_with_the_row_of_the_most_books() {
    let [first, second, third, fourth] = FANTASTIC;
    for (files, row) in [
        (vec![first, second, third, fourth], "02. Fantastic Four"),
        (vec![fourth, second, first], "03. Fantastic Four"),
    ] {
        let shelf = Shelf::of(&files);
        let mut conn = shelf.library.conn();
        let name = |file: &str| file_name(file)[.."02. Fantastic Four".len()].to_owned();
        let named: Vec<(&str, String)> = files.iter().map(|file| (*file, name(file))).collect();
        as_numbered(&conn, &named);
        let id = edited(&conn, row);
        let others = rows(&conn);
        let works: Vec<i64> = (files.iter().zip(11..))
            .map(|(file, user)| read_by(&conn, user, file))
            .collect();
        for file in &files {
            rewritten(&conn, &shelf.root, file);
        }

        let books = settled(&mut conn);

        assert_edited(&conn, id, "Fantastic Four");
        assert_eq!(books.len(), files.len(), "{books:?}");
        for ((file, work), user) in files.iter().zip(works).zip(11..) {
            let theirs = on_its_book(work, "Fantastic Four", file);
            assert_eq!(reads(&conn, user), theirs, "{file}");
        }
        let kept: Vec<_> = others.into_iter().filter(|(row, _)| *row != id).collect();
        let still: Vec<_> = (rows(&conn).into_iter())
            .filter(|(row, _)| *row != id)
            .collect();
        assert_eq!(still, kept, "an emptied row keeps its name");
    }
}

/// Three directories of X-Force, the first two numbered. Company drops the number
/// in the scan that brings the third, whose volume 1 is another year's.
#[test]
fn a_number_lost_as_its_title_splits_keeps_its_row_and_readers() {
    let (early, late) = (
        "One/2. X-Force v01 (2002).cbz",
        "Two/2. X-Force v03 (2014).cbz",
    );
    let beside = ["One/3. Cable v01.cbz", "Two/3. Cable v02.cbz"];
    let first_of_2014 = "Three/X-Force v01 (2014).cbz";
    for changed in [early, late] {
        let shelf = Shelf::of(&[early, late]);
        let mut conn = shelf.library.conn();
        let id = edited(&conn, "2. X-Force");
        let work = read_by(&conn, 11, changed);
        rewritten(&conn, &shelf.root, changed);
        added(&conn, &shelf.root, &beside);
        added(&conn, &shelf.root, &[first_of_2014]);

        let books = settled(&mut conn);

        assert_edited(&conn, id, "X-Force (2002)");
        let run = if changed == early {
            "X-Force (2002)"
        } else {
            "X-Force (2014)"
        };
        assert_eq!(
            reads(&conn, 11),
            on_its_book(work, run, changed),
            "{books:?}"
        );
        assert_eq!(books.len(), 5, "{books:?}");

        taken(&conn, &shelf.root, &beside);
        taken(&conn, &shelf.root, &[first_of_2014]);
        rewritten_again(&conn, &shelf.root, changed);
        settled(&mut conn);
        assert_edited(&conn, id, "2. X-Force");
        assert_eq!(reads(&conn, 11), on_its_book(work, "2. X-Force", changed));
    }
}

/// [`rewritten`], with bytes it never had.
fn rewritten_again(conn: &Connection, root: &scan::Root, file: &str) {
    archives(&root.path, &[file], 5);
    scan::scan_root(conn, root).expect("walks it");
}

/// The upgrade of a title whose two runs one numbered series held, the second
/// run's volume 1 hidden behind the first's.
#[test]
fn a_numbered_title_that_splits_at_the_upgrade_keeps_its_row() {
    let files = [
        "One/02. X-Force v01 (2002).cbz",
        "One/02. X-Force v02 (2003).cbz",
        "Two/02. X-Force v03 (2014).cbz",
    ];
    let hidden = "Two/02. X-Force v01 (2014).cbz";
    let shelf = Shelf::of(&files);
    let mut conn = shelf.library.conn();
    as_numbered(&conn, &files.map(|file| (file, "02. X-Force".to_owned())));
    let id = edited(&conn, "02. X-Force");
    let works = files.map(|file| {
        read_by(
            &conn,
            i64::try_from(file.len()).expect("fits") + digit(file),
            file,
        )
    });
    for file in files {
        rewritten(&conn, &shelf.root, file);
    }
    added(&conn, &shelf.root, &[hidden]);

    settled(&mut conn);

    assert_edited(&conn, id, "X-Force (2002)");
    let runs = ["X-Force (2002)", "X-Force (2002)", "X-Force (2014)"];
    for ((file, work), run) in files.iter().zip(works).zip(runs) {
        let user = i64::try_from(file.len()).expect("fits") + digit(file);
        assert_eq!(reads(&conn, user), on_its_book(work, run, file));
    }
}

fn digit(file: &str) -> i64 {
    let volume = taiyaku_read::volume_number_marked(file).expect("a volume");
    #[expect(clippy::cast_possible_truncation, reason = "a small whole number")]
    let volume = volume as i64;
    volume
}

/// The two titles are never one: each keeps its row, its edits and its reader as
/// the other's files come, go and change.
#[test]
fn an_unrelated_series_of_the_same_words_is_no_other_spelling() {
    let numbered = [NUMBERED[0], NUMBERED[1]];
    // Named by its directory, or by a rule of an admin's.
    let by_directory = ["7 Seeds/v05.cbz", "7 Seeds/v06.cbz"];
    let by_rule = ["Ruled/ruled 5 v05.cbz", "Ruled/ruled 6 v06.cbz"];
    for ours in [numbered, by_directory, by_rule] {
        let shelf = Shelf::of(&[]);
        let mut conn = shelf.library.conn();
        a_rule_files(&conn, "^ruled", "7 Seeds");
        added(&conn, &shelf.root, &ours);
        added(&conn, &shelf.root, &[PLAIN]);
        derived(&conn);
        let (seven, plain) = (row_of(&conn, "7 Seeds"), row_of(&conn, "Seeds"));
        edited(&conn, "Seeds");
        let ours_read = read_by(&conn, 11, ours[0]);
        let theirs_read = read_by(&conn, 12, PLAIN);

        rewritten(&conn, &shelf.root, PLAIN);
        rewritten(&conn, &shelf.root, ours[0]);
        settled(&mut conn);
        assert_edited(&conn, plain, "Seeds");
        assert_eq!(reads(&conn, 11), on_its_book(ours_read, "7 Seeds", ours[0]));
        assert_eq!(reads(&conn, 12), on_its_book(theirs_read, "Seeds", PLAIN));

        // Volume 5 of the one goes as the other's changes.
        taken(&conn, &shelf.root, &[PLAIN]);
        rewritten_again(&conn, &shelf.root, ours[0]);
        settled(&mut conn);
        assert_eq!(row_of(&conn, "7 Seeds"), seven, "{ours:?}");
        assert_edited(&conn, plain, "Seeds");
        assert_eq!(reads(&conn, 12), on_its_book(theirs_read, "Seeds", PLAIN));
        added(&conn, &shelf.root, &[PLAIN]);
        taken(&conn, &shelf.root, &ours);
        settled(&mut conn);
        assert_edited(&conn, plain, "Seeds");
        assert_eq!(row_of(&conn, "7 Seeds"), seven, "{ours:?}");
        assert_eq!(reads(&conn, 11)[0].0, ours_read, "{ours:?}");
    }
}

/// The numbered title's book goes in the scan that brings one of its volume to a
/// series of the words alone. It takes neither the book's reader nor its work.
#[test]
fn a_new_book_takes_no_reader_of_an_unrelated_series() {
    let shelf = Shelf::of(&[NUMBERED[0], NUMBERED[1], "Other/Seeds v09.cbz"]);
    let mut conn = shelf.library.conn();
    let work = read_by(&conn, 11, NUMBERED[0]);
    taken(&conn, &shelf.root, &[NUMBERED[0]]);
    added(&conn, &shelf.root, &[PLAIN]);

    let books = settled(&mut conn);

    assert!(
        books.contains(&"Seeds: Seeds v05.cbz".to_owned()),
        "{books:?}"
    );
    assert_eq!(reads(&conn, 11)[0].0, work, "{books:?}");
    let seeds = row_of(&conn, "Seeds");
    let taker = format!("SELECT count(*) FROM work WHERE id = {work} AND series_id = {seeds}");
    assert_eq!(scalar(&conn, &taker), 0, "{books:?}");
}

/// A rule puts one file of the numbered title in the plain one's series, with the
/// number read as it ever was beside it. The row is not the numbered title's.
#[test]
fn a_file_a_rule_names_says_nothing_of_the_number() {
    let [ruled, beside] = NUMBERED;
    let shelf = Shelf::of(&[]);
    let mut conn = shelf.library.conn();
    a_rule_files(&conn, "^7 Seeds v05", "Seeds");
    added(&conn, &shelf.root, &[ruled]);
    derived(&conn);
    let id = edited(&conn, "Seeds");

    added(&conn, &shelf.root, &[beside]);
    settled(&mut conn);

    assert_edited(&conn, id, "Seeds");
}

/// An admin files a book of the numbered title with the plain one's, whose
/// translation is then renamed as one of a numbered book. Its reader stays, as with
/// any two series.
#[test]
fn a_book_filed_with_its_number_makes_no_other_spelling() {
    let shelf = Shelf::of(&NUMBERED);
    let mut conn = shelf.library.conn();
    let translated = walked(&conn, shelf._tree.path(), "b", &[PLAIN], Some("en"));
    derived(&conn);
    an_admin_files(&conn, &file_name(NUMBERED[1]), "Seeds");
    derived(&conn);
    let work = read_by(&conn, 11, PLAIN);
    let renamed = "Alone/7 Seeds v05 en.cbz";
    moved(&conn, (&translated, PLAIN), (&translated, renamed));

    let books = settled(&mut conn);

    let both = "7 Seeds: 7 Seeds v05.cbz, 7 Seeds v05 en.cbz".to_owned();
    assert!(books.contains(&both), "{books:?}");
    assert_eq!(reads(&conn, 11)[0].0, work, "{books:?}");
}

/// The row with the most books has one missing, so it takes the name from no other.
#[test]
fn a_missing_book_counts_for_no_row_of_a_number() {
    let [first, second, third, _] = FANTASTIC;
    // One each is shown, and the older row has the name.
    let shelf = Shelf::of(&[first, second, third]);
    let mut conn = shelf.library.conn();
    let name = |file: &str| file_name(file)[.."02. Fantastic Four".len()].to_owned();
    as_numbered(
        &conn,
        &[first, second, third].map(|file| (file, name(file))),
    );
    let id = edited(&conn, "01. Fantastic Four");
    sql(
        &conn,
        "UPDATE work SET missing_since = '2026-01-01' WHERE volume = 2",
    );
    taken(&conn, &shelf.root, &[second]);

    settled(&mut conn);

    assert_edited(&conn, id, "Fantastic Four");
}

/// In one scan a split ends, which gives a run's row the plain name back, and a
/// number goes, which would give a second row that name.
#[test]
fn a_split_that_ends_as_a_number_goes_gives_one_row_the_name() {
    let (early, late) = ("One/X v01 (2002).cbz", "Two/X v01 (2014).cbz");
    let shelf = Shelf::of(&[early, late, "Alone/7 X v05.cbz"]);
    let mut conn = shelf.library.conn();
    let id = edited(&conn, "X (2002)");
    let numbered = row_of(&conn, "7 X");
    taken(&conn, &shelf.root, &[late]);
    added(&conn, &shelf.root, &["Alone/8 Y v01.cbz"]);

    settled(&mut conn);

    assert_edited(&conn, id, "X");
    assert_eq!(row_of(&conn, "7 X"), numbered);
}

/// Another book of the plain title has the volume the numbered one stood at, in
/// the scan that gives that its number back.
#[test]
fn a_book_at_a_renamed_books_old_address_takes_no_reader() {
    let shelf = Shelf::of(&[FIRST, BESIDE, PLAIN]);
    let mut conn = shelf.library.conn();
    let work = read_by(&conn, 11, FIRST);
    rewritten(&conn, &shelf.root, FIRST);
    let arriving = "Other/Seeds v01.cbz";
    added(&conn, &shelf.root, &[SECOND, arriving]);

    let books = settled(&mut conn);

    assert_eq!(
        reads(&conn, 11),
        on_its_book(work, "7 Seeds", FIRST),
        "{books:?}"
    );
    assert!(
        books.contains(&"Seeds: Seeds v01.cbz".to_owned()),
        "{books:?}"
    );
}

/// A book of the plain title in the row keeps the row there, and an admin's in it
/// does too, one that is to read the other spelling among them.
#[test]
fn a_row_with_another_book_or_a_filed_one_keeps_its_name() {
    for filed in [None, Some(BESIDE), Some(FIRST)] {
        let shelf = Shelf::of(&[FIRST, BESIDE]);
        let mut conn = shelf.library.conn();
        if let Some(file) = filed {
            an_admin_files(&conn, &file_name(file), "Seeds");
        } else {
            added(&conn, &shelf.root, &[PLAIN]);
            derived(&conn);
        }
        let id = edited(&conn, "Seeds");
        added(&conn, &shelf.root, &[SECOND]);

        settled(&mut conn);

        assert_edited(&conn, id, "Seeds");
        assert_ne!(row_of(&conn, "7 Seeds"), id);
    }
}

/// Volume 1's book goes to the other spelling, and [`PLAIN`]'s stays, or all go.
#[test]
fn a_chapter_placed_by_hand_follows_its_books_number() {
    let chapter = "Mixed/Another c013.cbz";
    for stays in [false, true] {
        let shelf = Shelf::of(&[FIRST, BESIDE, chapter]);
        let mut conn = shelf.library.conn();
        if stays {
            added(&conn, &shelf.root, &[PLAIN]);
        }
        let sha256 = digest_of(&conn, &file_name(chapter));
        crate::chapter_placements::put(&conn, &sha256, "Seeds", 1.0, None).expect("places it");
        derived(&conn);
        let hiding = |series: &str| format!("{series}: 7 Seeds v01.cbz, hiding Another c013.cbz");
        assert!(
            books(&conn).contains(&hiding("Seeds")),
            "{:?}",
            books(&conn)
        );

        added(&conn, &shelf.root, &[SECOND]);
        let after = settled(&mut conn);
        assert_eq!(placements(&conn), [("7 Seeds".to_owned(), 1.0)]);
        assert!(after.contains(&hiding("7 Seeds")), "{after:?}");

        taken(&conn, &shelf.root, &[SECOND]);
        let back = settled(&mut conn);
        assert_eq!(placements(&conn), [("Seeds".to_owned(), 1.0)]);
        assert!(back.contains(&hiding("Seeds")), "{back:?}");
    }
}

/// Whether the marks of the Align list wait for a derive.
fn marks_wait(conn: &Connection) -> bool {
    derive::refused_if_accepted(conn, &[])
        .expect("reads what a derive would refuse")
        .is_none()
}

/// Its company goes, which leaves no file to hash, so the derive has only to
/// give the row the number back.
#[test]
fn a_series_waiting_for_its_number_marks_nothing() {
    let shelf = Shelf::of(&[FIRST, BESIDE]);
    let mut conn = shelf.library.conn();
    let row = row_of(&conn, "Seeds");
    assert!(!marks_wait(&conn), "the fixture");
    taken(&conn, &shelf.root, &[BESIDE]);

    assert!(marks_wait(&conn));

    settled(&mut conn);
    assert_eq!(row_of(&conn, "7 Seeds"), row, "the derive renames it");
    assert!(!marks_wait(&conn));
}

/// [`PLAIN`] keeps the row its name, so only the chapter an admin placed has
/// another series to go to.
#[test]
fn a_chapter_waiting_to_follow_its_book_marks_nothing() {
    let chapter = "Mixed/Another c013.cbz";
    let shelf = Shelf::of(&[FIRST, BESIDE, chapter, PLAIN]);
    let mut conn = shelf.library.conn();
    let sha256 = digest_of(&conn, &file_name(chapter));
    crate::chapter_placements::put(&conn, &sha256, "Seeds", 1.0, None).expect("places it");
    derived(&conn);
    let row = row_of(&conn, "Seeds");
    assert!(!marks_wait(&conn), "the fixture");
    taken(&conn, &shelf.root, &[BESIDE]);

    assert!(marks_wait(&conn));

    settled(&mut conn);
    assert_eq!(row_of(&conn, "Seeds"), row, "the row keeps its name");
    assert_eq!(placements(&conn), [("7 Seeds".to_owned(), 1.0)]);
    assert!(!marks_wait(&conn));
}

/// Two directories' chapters stand in one entry until one gets its number back.
#[test]
fn a_chapter_rewritten_as_its_number_comes_back_keeps_its_reader() {
    let ours = "Mixed/7 Seeds v05 c040.cbz";
    let theirs = "Other/Seeds v05 c041.cbz";
    let shelf = Shelf::of(&[ours, BESIDE, theirs]);
    let mut conn = shelf.library.conn();
    let entry = read_by(&conn, 11, ours);
    assert_eq!(entry, read_by(&conn, 12, theirs), "the fixture");
    rewritten(&conn, &shelf.root, ours);
    added(&conn, &shelf.root, &["Mixed/7 Seeds v05 c042.cbz"]);

    settled(&mut conn);

    let read = reads(&conn, 11);
    assert_eq!(read, on_its_book(read[0].0, "7 Seeds", ours));
    let read = reads(&conn, 12);
    assert_eq!(read, on_its_book(read[0].0, "Seeds", theirs));
}

#[test]
fn an_early_pass_follows_a_number_too() {
    for (files, coming, going, [before, after]) in TURNS {
        let shelf = Shelf::of(files);
        let conn = shelf.library.conn();
        let id = edited(&conn, before);
        let work = read_by(&conn, 11, FIRST);
        rewritten(&conn, &shelf.root, FIRST);
        added(&conn, &shelf.root, coming);
        taken(&conn, &shelf.root, going);

        for pass in filled(&conn) {
            assert!(pass.contains(&(id, after.to_owned())), "{after}: {pass:?}");
        }

        assert_edited(&conn, id, after);
        assert_eq!(reads(&conn, 11), on_its_book(work, after, FIRST));
    }
}
