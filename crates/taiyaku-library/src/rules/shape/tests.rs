use super::*;
use crate::Library;
use crate::test_support::plant_root;

/// One scan entry as `Shape::of` takes it: `(rel_path, format token, pages)`.
type Entry = (&'static str, Option<&'static str>, Option<u32>);

/// A file the scan sniffed as `format`.
fn file(rel_path: &'static str, format: &'static str) -> Entry {
    (rel_path, Some(format), None)
}

/// A file no signature matched, so its format is NULL.
fn unknown(rel_path: &'static str) -> Entry {
    (rel_path, None, None)
}

/// A directory, with the walk's recursive total of page images beneath it.
fn dir(rel_path: &'static str, pages: u32) -> Entry {
    (rel_path, Some("dir"), Some(pages))
}

/// Each entry's `rel_path` beside the series `Shape::of(entries)` gives it,
/// so a failure names the entry it is about.
fn series_of_each(entries: &[Entry]) -> Vec<(&'static str, Option<String>)> {
    series_of_each_within(entries, &[])
}

/// [`series_of_each`] in a root holding other roots at `nested`.
fn series_of_each_within(
    entries: &[Entry],
    nested: &[&str],
) -> Vec<(&'static str, Option<String>)> {
    let nested: Vec<String> = nested.iter().map(|&rel| rel.to_owned()).collect();
    let shape = Shape::of(entries.iter().copied(), &nested);
    entries
        .iter()
        .map(|(rel_path, _, _)| (*rel_path, shape.series_of(rel_path).map(str::to_owned)))
        .collect()
}

fn series(name: &str) -> Option<String> {
    Some(name.to_owned())
}

#[test]
fn a_directory_of_two_books_is_a_series_directory() {
    let entries = [
        dir("Pair", 0),
        file("Pair/A.epub", "epub-reflow"),
        file("Pair/B.epub", "epub-reflow"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("Pair", None),
            ("Pair/A.epub", series("Pair")),
            ("Pair/B.epub", series("Pair")),
        ]
    );
}

#[test]
fn a_directory_of_one_unnumbered_book_is_its_own() {
    let entries = [
        dir("Look Back", 0),
        file("Look Back/Look Back (2022).cbz", "zip"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("Look Back", None),
            ("Look Back/Look Back (2022).cbz", None)
        ]
    );
}

#[test]
fn one_numbered_book_makes_a_series_directory() {
    let entries = [
        dir("S", 0),
        file("S/S - v01.cbz", "zip"),
        dir("U", 0),
        file("U/U - c001.cbz", "zip"),
        dir("T", 0),
        file("T/1 - X.epub", "epub-reflow"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("S", None),
            ("S/S - v01.cbz", series("S")),
            ("U", None),
            ("U/U - c001.cbz", series("U")),
            ("T", None),
            ("T/1 - X.epub", series("T")),
        ]
    );
}

/// A PDF's leading number numbers it as an EPUB's does, so one makes a series
/// directory, in a build that reads PDFs. A build without a PDF backend counts
/// no PDF as a book, so its directory holds none.
#[test]
fn one_numbered_pdf_makes_a_series_directory() {
    let entries = [dir("P", 0), file("P/1 - X.pdf", "pdf")];
    let held = if taiyaku_read::Format::Pdf.is_readable() {
        series("P")
    } else {
        None
    };
    assert_eq!(
        series_of_each(&entries),
        [("P", None), ("P/1 - X.pdf", held)]
    );
}

#[test]
fn the_root_is_never_a_series_directory() {
    let entries = [
        dir("", 0),
        file("A.epub", "epub-reflow"),
        file("B.epub", "epub-reflow"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [("", None), ("A.epub", None), ("B.epub", None)]
    );
}

#[test]
fn a_directory_holding_only_directories_is_not_one() {
    let entries = [
        dir("Author", 0),
        dir("Author/One", 0),
        file("Author/One/One.epub", "epub-reflow"),
        dir("Author/Two", 0),
        file("Author/Two/Two.epub", "epub-reflow"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("Author", None),
            ("Author/One", None),
            ("Author/One/One.epub", None),
            ("Author/Two", None),
            ("Author/Two/Two.epub", None),
        ]
    );
}

#[test]
fn a_volume_named_directory_belongs_to_the_series_above() {
    let entries = [
        dir("S", 0),
        dir("S/S v01-05", 0),
        file("S/S v01-05/S v01.cbz", "zip"),
        file("S/S v01-05/S v02.cbz", "zip"),
        dir("R", 20),
        dir("R/R - v01", 20),
        dir("R/R - v01/c001", 20),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("S", None),
            ("S/S v01-05", series("S")),
            ("S/S v01-05/S v01.cbz", series("S")),
            ("S/S v01-05/S v02.cbz", series("S")),
            ("R", None),
            ("R/R - v01", series("R")),
            ("R/R - v01/c001", series("R")),
        ]
    );
}

/// `W - v01` holds one directory of images with no number in its name, so
/// the volume directory's own name is all that makes `W` a series directory:
/// it counts as a numbered book though it holds one.
#[test]
fn a_volume_named_directory_is_a_numbered_book_of_the_series_above() {
    let entries = [
        dir("W", 20),
        dir("W/W - v01", 20),
        dir("W/W - v01/scans", 20),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("W", None),
            ("W/W - v01", series("W")),
            ("W/W - v01/scans", series("W")),
        ]
    );
}

/// A root is no series, so a directory at its top is never a volume of one
/// above it: named with the range of the volumes it holds, it is their series
/// directory, and a directory per volume at the top is each its own. Below the
/// top a volume directory still belongs to the directory above it.
#[test]
fn a_top_directory_named_as_a_volume_or_a_range_is_never_climbed_from() {
    let entries = [
        dir("Berserk v01-03 (Digital)", 0),
        file("Berserk v01-03 (Digital)/Berserk Vol. 01.cbz", "zip"),
        file("Berserk v01-03 (Digital)/Berserk Vol. 02.cbz", "zip"),
        file("Berserk v01-03 (Digital)/Berserk Vol. 03.cbz", "zip"),
        dir("Vagabond (Vol. 1-2) [Digital]", 0),
        file("Vagabond (Vol. 1-2) [Digital]/Vagabond v01.cbz", "zip"),
        file("Vagabond (Vol. 1-2) [Digital]/Vagabond v02.cbz", "zip"),
        dir("Monster v01", 0),
        file("Monster v01/Monster v01.cbz", "zip"),
    ];
    let berserk = series("Berserk v01-03 (Digital)");
    let vagabond = series("Vagabond (Vol. 1-2) [Digital]");
    assert_eq!(
        series_of_each(&entries),
        [
            ("Berserk v01-03 (Digital)", None),
            (
                "Berserk v01-03 (Digital)/Berserk Vol. 01.cbz",
                berserk.clone()
            ),
            (
                "Berserk v01-03 (Digital)/Berserk Vol. 02.cbz",
                berserk.clone()
            ),
            ("Berserk v01-03 (Digital)/Berserk Vol. 03.cbz", berserk),
            ("Vagabond (Vol. 1-2) [Digital]", None),
            (
                "Vagabond (Vol. 1-2) [Digital]/Vagabond v01.cbz",
                vagabond.clone()
            ),
            ("Vagabond (Vol. 1-2) [Digital]/Vagabond v02.cbz", vagabond),
            ("Monster v01", None),
            ("Monster v01/Monster v01.cbz", series("Monster v01")),
        ]
    );
    assert_eq!(
        [
            holding_dir("Berserk v01-03 (Digital)/Berserk Vol. 01.cbz"),
            holding_dir("Monster v01/Monster v01.cbz"),
            holding_dir("Monster/Monster v01/Monster v01.cbz"),
            holding_dir("Seinen/Monster v01-09/Monster v01.cbz"),
        ],
        [
            "Berserk v01-03 (Digital)",
            "Monster v01",
            "Monster",
            "Seinen"
        ],
        "a top directory holds its books; below the top one climbs"
    );
}

#[test]
fn unreadable_files_do_not_count() {
    let entries = [
        dir("Lone", 0),
        file("Lone/Book.epub", "epub-reflow"),
        file("Lone/Book.7z", "7z"),
        file("Lone/Book (fixed).epub", "epub-fixed"),
        unknown("Lone/notes"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("Lone", None),
            ("Lone/Book.epub", None),
            ("Lone/Book.7z", None),
            ("Lone/Book (fixed).epub", None),
            ("Lone/notes", None),
        ]
    );
}

/// `Q`'s two book directories each hold a cover image beside their EPUB, so
/// each has pages and is still no directory of images: the EPUB beneath it is
/// the book.
#[test]
fn a_directory_of_images_counts_as_a_book_and_a_container_does_not() {
    let entries = [
        dir("S", 5),
        dir("S/A", 3),
        dir("S/B", 2),
        dir("Q", 2),
        dir("Q/Book", 1),
        file("Q/Book/Book.epub", "epub-reflow"),
        dir("Q/Other", 1),
        file("Q/Other/Other.epub", "epub-reflow"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("S", None),
            ("S/A", series("S")),
            ("S/B", series("S")),
            ("Q", None),
            ("Q/Book", None),
            ("Q/Book/Book.epub", None),
            ("Q/Other", None),
            ("Q/Other/Other.epub", None),
        ]
    );
}

/// Each of `P`'s two directories is needed for `P` to hold several books, so
/// neither may read as a container for the sidecar beside its images.
#[test]
fn a_sidecar_beside_page_images_leaves_them_a_book() {
    let entries = [
        dir("S", 30),
        dir("S/Chapter 1", 10),
        unknown("S/Chapter 1/ComicInfo.xml"),
        dir("S/Chapter 2", 20),
        unknown("S/Chapter 2/ComicInfo.xml"),
        dir("P", 5),
        dir("P/Side A", 2),
        unknown("P/Side A/ComicInfo.xml"),
        dir("P/Side B", 3),
        file("P/Side B/Side B.7z", "7z"),
        file("P/Side B/Side B (fixed).epub", "epub-fixed"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("S", None),
            ("S/Chapter 1", series("S")),
            ("S/Chapter 1/ComicInfo.xml", None),
            ("S/Chapter 2", series("S")),
            ("S/Chapter 2/ComicInfo.xml", None),
            ("P", None),
            ("P/Side A", series("P")),
            ("P/Side A/ComicInfo.xml", None),
            ("P/Side B", series("P")),
            ("P/Side B/Side B.7z", None),
            ("P/Side B/Side B (fixed).epub", None),
        ]
    );
}

/// `Shelf/S` and `Shelf/T` have pages from the directories of images beneath
/// them; were they books, `Shelf` would hold two.
#[test]
fn a_directory_holding_directories_of_images_is_a_container() {
    let entries = [
        dir("Shelf", 10),
        dir("Shelf/S", 5),
        dir("Shelf/S/A", 3),
        dir("Shelf/S/B", 2),
        dir("Shelf/T", 5),
        dir("Shelf/T/C", 3),
        dir("Shelf/T/D", 2),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("Shelf", None),
            ("Shelf/S", None),
            ("Shelf/S/A", series("S")),
            ("Shelf/S/B", series("S")),
            ("Shelf/T", None),
            ("Shelf/T/C", series("T")),
            ("Shelf/T/D", series("T")),
        ]
    );
}

/// Manga's `x/a` keeps the page count of its walk from before Kids, at
/// `x/a/kids`, took the rows beneath it over. Read as a book, it would make
/// `x` hold two and file `Book.epub` in a series. `y - v01` holds Kids too
/// and is still a book of `y`, as derive still makes it a member (O246).
#[test]
fn a_directory_holding_another_root_is_no_book() {
    let entries = [
        dir("x", 2),
        file("x/Book.epub", "epub-reflow"),
        dir("x/a", 2),
        dir("y", 2),
        dir("y/y - v01", 2),
    ];
    assert_eq!(
        series_of_each_within(&entries, &["x/a/kids", "y/y - v01/kids"]),
        [
            ("x", None),
            ("x/Book.epub", None),
            ("x/a", None),
            ("y", None),
            ("y/y - v01", series("y")),
        ]
    );
}

#[test]
fn standalone_scope_is_the_directory_above_the_books_own() {
    assert_eq!(
        standalone_scope("Homer/The Iliad (X)/The Iliad (X).epub"),
        "Homer"
    );
    assert_eq!(standalone_scope("Look Back/Look Back.cbz"), "");
    assert_eq!(standalone_scope("Book.epub"), "");
}

/// `Pair` holds two books in root 1 and one in root 2, so it is a series
/// directory in the first root alone.
#[test]
fn read_takes_one_roots_entries() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/one");
    plant_root(&conn, 2, "/two");
    for (root_id, rel_path, kind, format, pages) in [
        (1, "Pair", "dir", Some("dir"), Some(0)),
        (1, "Pair/A.epub", "file", Some("epub-reflow"), None),
        (1, "Pair/B.epub", "file", Some("epub-reflow"), None),
        (1, "Pages", "dir", Some("dir"), Some(5)),
        (1, "Pages/A", "dir", Some("dir"), Some(3)),
        (1, "Pages/B", "dir", Some("dir"), Some(2)),
        (2, "Pair", "dir", Some("dir"), Some(0)),
        (2, "Pair/C.epub", "file", Some("epub-reflow"), None),
    ] {
        conn.execute(
            "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages)
             VALUES (?1, ?2, ?3, ?4, 1, 0, ?5)",
            rusqlite::params![root_id, rel_path, kind, format, pages],
        )
        .expect("a scan entry");
    }
    let one = Shape::read(&conn, 1).expect("root 1's shape");
    let two = Shape::read(&conn, 2).expect("root 2's shape");
    assert_eq!(one.series_of("Pair/A.epub"), Some("Pair"));
    assert_eq!(one.series_of("Pages/A"), Some("Pages"));
    assert_eq!(two.series_of("Pair/C.epub"), None);
}

/// A book makes a container of every directory above it, not only of the one
/// holding it, so given some of a root's entries, as a paused root's derive
/// passes them, a directory two levels up whose child has no entry is still
/// no book, and `P/one.cbz` is still the only book in `P`.
#[test]
fn every_directory_above_a_book_is_a_container() {
    let entries = [
        dir("P", 8),
        dir("P/D", 5),
        file("P/D/Inner/x.cbz", "zip"),
        file("P/one.cbz", "zip"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("P", None),
            ("P/D", None),
            ("P/D/Inner/x.cbz", None),
            ("P/one.cbz", None),
        ]
    );
}

/// A directory with no page images and no book beneath it is no book, so a
/// one-shot beside an empty directory still stands alone.
#[test]
fn a_directory_of_no_pages_is_no_book() {
    let entries = [
        dir("Look Back", 0),
        dir("Look Back/Extras", 0),
        file("Look Back/Look Back (2022).cbz", "zip"),
    ];
    assert_eq!(
        series_of_each(&entries),
        [
            ("Look Back", None),
            ("Look Back/Extras", None),
            ("Look Back/Look Back (2022).cbz", None),
        ]
    );
}

/// Root 1's shape reads the roots nested in it: the directory one sits at
/// is no book of root 1's, so `S/A.epub` stands alone.
#[test]
fn read_takes_the_roots_nested_in_its_own() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/m");
    plant_root(&conn, 2, "/m/S/kids");
    for (rel_path, kind, format, pages) in [
        ("S", "dir", Some("dir"), Some(3)),
        ("S/A.epub", "file", Some("epub-reflow"), None),
        ("S/kids", "dir", Some("dir"), Some(3)),
    ] {
        conn.execute(
            "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages)
             VALUES (1, ?1, ?2, ?3, 1, 0, ?4)",
            rusqlite::params![rel_path, kind, format, pages],
        )
        .expect("a scan entry");
    }

    let shape = Shape::read(&conn, 1).expect("root 1's shape");

    assert_eq!(shape.series_of("S/A.epub"), None);
}

/// Titletree's directories as the scan records them, at a root's top and
/// below it: the chapters' directories, two chapters, and `thumbnails` as one
/// directory of images.
#[test]
fn a_root_holding_mangas_knows_it() {
    let at_top = Shape::of(
        [
            dir("mangas", 0),
            dir("mangas/Cuvra (EN)", 0),
            dir("mangas/Cuvra (EN)/RuriDragon", 0),
            file("mangas/Cuvra (EN)/RuriDragon/c1.cbz", "zip"),
            file("mangas/Cuvra (EN)/RuriDragon/c2.cbz", "zip"),
            dir("thumbnails", 9),
        ],
        &[],
    );
    let below = Shape::of(
        [
            dir("Chapters", 9),
            dir("Chapters/Titletree", 9),
            dir("Chapters/Titletree/mangas", 0),
            dir("Chapters/Titletree/mangas/Cuvra (EN)", 0),
            dir("Chapters/Titletree/mangas/Cuvra (EN)/RuriDragon", 0),
            file(
                "Chapters/Titletree/mangas/Cuvra (EN)/RuriDragon/c1.cbz",
                "zip",
            ),
            file(
                "Chapters/Titletree/mangas/Cuvra (EN)/RuriDragon/c2.cbz",
                "zip",
            ),
            dir("Chapters/Titletree/thumbnails", 9),
        ],
        &[],
    );
    assert_eq!(
        ["", "thumbnails"].map(|dir| (dir, at_top.holds_mangas(dir))),
        [("", true), ("thumbnails", false)]
    );
    assert_eq!(
        ["Chapters/Titletree", "Chapters", ""].map(|dir| (dir, below.holds_mangas(dir))),
        [
            ("Chapters/Titletree", true),
            ("Chapters", false),
            ("", false)
        ]
    );
}

/// A paused root's frozen entries may lack the directories' rows, so a
/// chapter's own path tells the shape where `mangas` is.
#[test]
fn a_chapter_alone_tells_the_shape_its_mangas() {
    let shape = Shape::of([file("mangas/Cuvra (EN)/RuriDragon/c.cbz", "zip")], &[]);
    assert!(shape.holds_mangas(""));
}

/// Only a name that is exactly `mangas` is Titletree's directory.
#[test]
fn a_root_without_mangas_does_not_know_it() {
    let shape = Shape::of(
        [
            dir("Mangas", 0),
            file("Mangas/S (EN)/T/x.cbz", "zip"),
            file("mangas.cbz", "zip"),
            dir("thumbnails", 9),
        ],
        &[],
    );
    assert!(!shape.holds_mangas(""));
}

/// Each entry's `rel_path` beside what `Shape::of(entries)` drops from the
/// front of its name.
fn reading_order_of_each(entries: &[Entry]) -> Vec<(&'static str, Option<usize>)> {
    let shape = Shape::of(entries.iter().copied(), &[]);
    entries
        .iter()
        .map(|(rel_path, _, _)| (*rel_path, shape.reading_order(rel_path)))
        .collect()
}

/// Asserts what each book, a CBZ, has dropped from the front of its name in a
/// shape built from all of them.
fn assert_reading_order(expected: &[(&'static str, Option<usize>)]) {
    let entries: Vec<Entry> = expected.iter().map(|(book, _)| file(book, "zip")).collect();
    assert_eq!(reading_order_of_each(&entries), expected);
}

/// Only the zero tells: each book is alone in its directory, or carries the
/// number another volume of its title does.
#[test]
fn a_number_opening_with_a_zero_and_a_digit_is_a_reading_orders() {
    assert_reading_order(&[
        ("A/03. X v01.cbz", Some(4)),
        ("B/03 X v01.cbz", Some(3)),
        ("C/01.05 X v01.cbz", Some(6)),
        ("D/01.05.  X v01.cbz", Some(8)),
        ("E/3. X v01.cbz", None),
        ("F/0.5 X v01.cbz", None),
        ("G/03.X v01.cbz", None),
        ("H/03_X v01.cbz", None),
        ("I/03.cbz", None),
        ("J/X 03. v01.cbz", None),
        ("K/03. X v01.cbz", Some(4)),
        ("K/03. X v02.cbz", Some(4)),
        // The root holds its books as any directory does.
        ("03. X v01.cbz", Some(4)),
    ]);
}

#[test]
fn a_shape_reads_no_reading_order_for_a_book_it_never_saw() {
    const BOOK: &str = "A/03. X v01.cbz";
    assert_eq!(Shape::default().reading_order(BOOK), None);
    let other = Shape::of([file("A/04. X v02.cbz", "zip")], &[]);
    assert_eq!(other.reading_order(BOOK), None);
}

#[test]
fn different_numbers_in_one_directory_are_a_reading_order() {
    assert_reading_order(&[
        ("Two/11. X v01.cbz", Some(4)),
        ("Two/12. X v02.cbz", Some(4)),
        // A number two titles share is neither title's own.
        ("Shared/1 X v01.cbz", Some(2)),
        ("Shared/1 Y v02.cbz", Some(2)),
        ("Shared/2 X v03.cbz", Some(2)),
        // Two copies of one volume are one place in the order.
        ("Copies/1 X v01 (2001).cbz", Some(2)),
        ("Copies/1 X v01 (2009).cbz", Some(2)),
        ("Copies/2 X v02.cbz", Some(2)),
        ("Copies/3 X v01-02 part 1 c005 (2001).cbz", Some(2)),
        ("Copies/3 X v01-02 part 1 c005 (2009).cbz", Some(2)),
        // One number, on one book or on two titles, orders nothing.
        ("One/11. X v01.cbz", None),
        ("Same/11. X v01.cbz", None),
        ("Same/11. Y v01.cbz", None),
    ]);
}

/// `12 X` is numbered as its neighbours' titles are not, and drops its number
/// beside them.
#[test]
fn a_number_two_volumes_of_one_title_carry_is_the_titles() {
    assert_reading_order(&[
        ("Mixed/100 Bullets v01.cbz", None),
        ("Mixed/100 Bullets v02.cbz", None),
        ("Mixed/2.5 Dimensional Seduction v01.cbz", None),
        ("Mixed/2.5 Dimensional Seduction v02.cbz", None),
        ("Mixed/12 X v01.cbz", Some(3)),
    ]);
}

/// A chapter or a part is another book of its title as a volume is, whether or
/// not a volume is named with it.
#[test]
fn a_number_two_chapters_or_parts_of_one_title_carry_is_the_titles() {
    assert_reading_order(&[
        ("Chapters/7 X v01 c001.cbz", None),
        ("Chapters/7 X v01 c002.cbz", None),
        ("Chapters/8 X v02.cbz", Some(2)),
        ("Parts/7 X v01 part 1.cbz", None),
        ("Parts/7 X v01 part 2.cbz", None),
        ("Parts/8 X v02.cbz", Some(2)),
        ("No volume/7 X vs Y c001.cbz", None),
        ("No volume/7 X vs Y c002.cbz", None),
        ("No volume/8 X v02.cbz", Some(2)),
    ]);
}

/// A number before a dash is no reading order's, and is no other number for
/// `12` to be ordered among.
#[test]
fn a_number_before_a_dash_orders_nothing() {
    assert_reading_order(&[
        ("Hyphen/01 - X v01.cbz", None),
        ("Hyphen/12. X v02.cbz", None),
        ("En/01 – X v01.cbz", None),
        ("En/12. X v02.cbz", None),
        ("Em/01 — X v01.cbz", None),
        ("Em/12. X v02.cbz", None),
        ("Dotted/01.  - X v01.cbz", None),
    ]);
}

/// The books of one parent directory are read apart from every other's, a
/// volume's own directory included, though [`holding_dir`] climbs past it.
#[test]
fn a_reading_order_is_one_directorys() {
    assert_reading_order(&[
        ("S/X v01-02/11. X v01.cbz", None),
        ("S/X v03-04/12. X v03.cbz", None),
        ("S/13. X v05.cbz", None),
        ("T/14. X v06.cbz", None),
    ]);
}

/// `Pages` holds a directory of images beside its archive, and `Lone` only a
/// file no build reads and a container, whose numbers order nothing.
#[test]
fn only_books_are_in_a_reading_order() {
    let entries = [
        dir("Pages", 9),
        file("Pages/11. X v01.cbz", "zip"),
        dir("Pages/12. Y", 9),
        dir("Lone", 0),
        file("Lone/11. X v01.cbz", "zip"),
        file("Lone/12. X.7z", "7z"),
        dir("Lone/13. X", 0),
        file("Lone/13. X/Y.cbz", "zip"),
    ];
    assert_eq!(
        reading_order_of_each(&entries),
        [
            ("Pages", None),
            ("Pages/11. X v01.cbz", Some(4)),
            ("Pages/12. Y", Some(4)),
            ("Lone", None),
            ("Lone/11. X v01.cbz", None),
            ("Lone/12. X.7z", None),
            ("Lone/13. X", None),
            ("Lone/13. X/Y.cbz", None),
        ]
    );
}
