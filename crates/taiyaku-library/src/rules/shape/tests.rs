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

/// The shape of a root holding a CBZ at each of `paths`.
fn comics(paths: &[&'static str]) -> Shape {
    let entries: Vec<Entry> = paths.iter().map(|path| file(path, "zip")).collect();
    Shape::of(entries, &[])
}

/// Holds each book of a root, a CBZ, to the issue it is, or `None`.
#[track_caller]
fn assert_issues(expected: &[(&'static str, Option<&str>)]) {
    let paths: Vec<_> = expected.iter().map(|(path, _)| *path).collect();
    let shape = comics(&paths);
    let read: Vec<_> = (paths.iter())
        .map(|path| (*path, shape.issue(path).map(ToString::to_string)))
        .collect();
    let expected: Vec<_> = (expected.iter())
        .map(|(path, issue)| (*path, issue.map(str::to_owned)))
        .collect();
    assert_eq!(read, expected);
}

/// Holds each book of a root, a CBZ, to the series it is in with no volume and
/// issues read, or `None`.
#[track_caller]
fn assert_issue_series(expected: &[(&'static str, Option<&str>)]) {
    let paths: Vec<_> = expected.iter().map(|(path, _)| *path).collect();
    let shape = comics(&paths);
    let series = |path: &str| shape.issue_series(path).or_else(|| shape.series_of(path));
    let read: Vec<_> = paths.iter().map(|path| (*path, series(path))).collect();
    assert_eq!(read, expected);
}

#[test]
fn a_doubtful_number_needs_a_certain_one_beside_it() {
    assert_issues(&[
        ("A/Wolverine Origins 005.cbz", Some("Wolverine Origins #5")),
        ("A/Wolverine Origins 41.cbz", Some("Wolverine Origins #41")),
        ("A/WOLVERINE origins 42.cbz", Some("WOLVERINE origins #42")),
        ("B/Wolverine Origins 41.cbz", None),
        ("B/Wolverine 005.cbz", Some("Wolverine #5")),
        ("C/Wolverine Origins 41.cbz", None),
        ("C/Wolverine Origins 42.cbz", None),
        ("Novels/Catch 22.cbz", None),
    ]);
}

#[test]
fn a_subtitle_leaves_a_number_as_doubtful_as_it_was() {
    assert_issues(&[
        (
            "A/Blueberry 09 - Fort Navajo.cbz",
            Some("Blueberry #9 - Fort Navajo"),
        ),
        (
            "A/Blueberry 10 - Lone Eagle (1972).cbz",
            Some("Blueberry #10 - Lone Eagle"),
        ),
        ("A/Blueberry 13-14 - Steel Fingers.cbz", None),
        ("A/Catch 22 - A Novel.cbz", None),
        ("B/Blueberry 10 - Lone Eagle.cbz", None),
        ("B/Blueberry 11 - Steel Fingers.cbz", None),
        ("Novels/Catch 22 - A Novel.cbz", None),
    ]);
}

#[test]
fn words_shared_up_to_differing_numbers_make_issues() {
    assert_issues(&[
        (
            "A/Aquaman v6 - Sword of Atlantis 040.cbz",
            Some("Aquaman v6 - Sword of Atlantis #40"),
        ),
        (
            "A/Aquaman v6 - Sword of ATLANTIS 041.cbz",
            Some("Aquaman v6 - Sword of ATLANTIS #41"),
        ),
        // One number, twice.
        ("B/Aquaman v6 - Sword of Atlantis 040 (a).cbz", None),
        ("B/Aquaman v6 - Sword of Atlantis 040 (b).cbz", None),
        // Other words.
        ("C/Aquaman v6 - Sword of Atlantis 040.cbz", None),
        ("C/Aquaman v6 - To Serve and Protect 041.cbz", None),
        // One in each of two directories.
        ("D/Aquaman v6 - Sword of Atlantis 041.cbz", None),
        (
            "E/Invincible v24 - The End of All Things, Part 01.cbz",
            None,
        ),
        (
            "E/Invincible v25 - The End of All Things, Part 02.cbz",
            None,
        ),
    ]);
}

#[test]
fn a_volume_two_files_share_is_the_runs() {
    let expected = [
        ("A/Fantastic Four v3 012.cbz", true),
        ("A/Fantastic Four v3 Annual 1999.cbz", true),
        ("A/FANTASTIC FOUR v03 Annual 2000 (c2).cbz", true),
        ("A/Fantastic Four 013.cbz", false),
        // With no issue beside them.
        ("B/Fantastic Four v3 Annual 1999.cbz", false),
        ("B/Fantastic Four v3 Annual 2000.cbz", false),
        // Alone with its number, or its title.
        ("C/Fantastic Four 012.cbz", false),
        ("C/Fantastic Four v3 Annual 1999.cbz", false),
        ("C/Fantastic Four v4 Annual 2000.cbz", false),
        ("C/Fantastic Force v4 Annual 2001.cbz", false),
        // Parts and chapters share the volume they are of, and so do two copies
        // of a range.
        ("D/Naruto 012.cbz", false),
        ("D/Naruto v03 (1 of 2).cbz", false),
        ("D/Naruto v03 (2 of 2).cbz", false),
        ("D/Naruto v04 c030.cbz", false),
        ("D/Naruto v04 c031.cbz", false),
        ("D/Naruto v05-06 (a).cbz", false),
        ("D/Naruto v05-06 (b).cbz", false),
        // Words stand between its run and its number.
        ("E/Aquaman v6 - Sword of Atlantis 040.cbz", true),
        ("E/Aquaman v6 - Sword of Atlantis 041.cbz", true),
        ("F/Fantastic Four v3 012.cbz", true),
    ];
    let paths = expected.map(|(path, _)| path);
    let shape = comics(&paths);
    assert_eq!(
        paths.map(|path| (path, shape.volume_is_a_runs(path))),
        expected
    );
}

/// Each directory holds an issue, and a `vN` that two of its files share.
#[test]
fn a_volume_that_is_there_twice_stays_a_volume() {
    let expected = [
        ("A/Dungeon Meshi 095 (2022).cbz", false),
        ("A/Dungeon Meshi v01 (2017).cbz", false),
        ("A/Dungeon Meshi v01 (2019).cbz", false),
        ("A/Dungeon Meshi v02.cbz", false),
        // With no other volume beside it.
        ("B/Dungeon Meshi 095.cbz", false),
        ("B/Dungeon Meshi v01 (a).cbz", false),
        ("B/Dungeon Meshi v01 (b).cbz", false),
        // Named in two ways.
        ("C/Berserk 364.cbz", false),
        ("C/Berserk v01 - The Black Swordsman.cbz", false),
        ("C/Berserk v01 - Black Swordsman.cbz", false),
        ("C/Berserk v01 2003.cbz", false),
        ("C/Berserk v01 2004.cbz", false),
        // An issue has it, so it is no volume's.
        ("D/X-Force v1 002.cbz", true),
        ("D/X-Force v01 (2002).cbz", true),
        ("D/X-Force v02 (2003).cbz", false),
        // One annual, twice.
        ("E/Fantastic Four 012.cbz", false),
        ("E/Fantastic Four v3 Annual 1999 (a).cbz", false),
        ("E/Fantastic Four v3 Annual 1999 (b).cbz", false),
        // Annuals of two runs, where no issue has either `vN`.
        ("F/Fantastic Four 012.cbz", false),
        ("F/Fantastic Four v3 Annual 1999.cbz", true),
        ("F/Fantastic Four v3 Annual 2000.cbz", true),
        ("F/Fantastic Four v3 Sketchbook.cbz", true),
        ("F/Fantastic Four v3 (1998).cbz", true),
        ("F/Fantastic Four v4 Annual.cbz", true),
        ("F/Fantastic Four v4 Special.cbz", true),
    ];
    let paths = expected.map(|(path, _)| path);
    let shape = comics(&paths);
    assert_eq!(
        paths.map(|path| (path, shape.volume_is_a_runs(path))),
        expected
    );
}

#[test]
fn a_run_directory_is_its_own_series() {
    assert_issue_series(&[
        (
            "Daredevil/Daredevil v1 (1964-1998)/Daredevil 001.cbz",
            Some("Daredevil v1 (1964-1998)"),
        ),
        (
            "Daredevil/Daredevil v1 (1964-1998)/The Movie.cbz",
            Some("Daredevil v1 (1964-1998)"),
        ),
        (
            "Daredevil/Daredevil v2 (1998-2009)/Daredevil 001.cbz",
            Some("Daredevil v2 (1998-2009)"),
        ),
        // It holds no issue, so it is a volume of the series above it, the run
        // or not.
        ("Daredevil/Daredevil v3/Cover.cbz", Some("Daredevil")),
        (
            "Daredevil/Daredevil v1 (1964-1998)/v01/Cover.cbz",
            Some("Daredevil v1 (1964-1998)"),
        ),
        // The numbers go on, under another title.
        ("Batman/Azrael v1/Azrael 001.cbz", Some("Azrael v1")),
        ("Batman/Azrael v2/Azrael 002.cbz", Some("Azrael v2")),
        // One alone.
        ("Elektra/Elektra v2/Elektra 001.cbz", Some("Elektra v2")),
        // Alone in a directory that is no volume.
        ("Man-Bat (1976)/Man-Bat 001.cbz", Some("Man-Bat (1976)")),
        ("Look Back/Look Back.cbz", None),
        // A root is no series.
        ("Batman 001.cbz", None),
    ]);
}

/// So a caller can tell a series that issues give from the directory's own.
#[test]
fn the_series_a_directory_has_already_is_not_an_issues() {
    let shape = comics(&[
        "Batman/Batman 001.cbz",
        "Batman/Batman 002.cbz",
        "Hulk/Hulk 001.cbz",
    ]);
    assert_eq!(shape.issue_series("Batman/Batman 001.cbz"), None);
    assert_eq!(shape.issue_series("Hulk/Hulk 001.cbz"), Some("Hulk"));
}

#[test]
fn a_story_cut_into_volumes_stays_whole() {
    assert_issue_series(&[
        ("Naruto/Naruto v01/Naruto 001.cbz", Some("Naruto")),
        ("Naruto/Naruto v02/Naruto 008.cbz", Some("Naruto")),
        ("Bleach (2001)/v01/Bleach 001.cbz", Some("Bleach (2001)")),
        ("Bleach (2001)/v02/Bleach 008.cbz", Some("Bleach (2001)")),
    ]);
    assert_issue_series(&[
        ("Naruto/Naruto v01/Naruto 001.cbz", Some("Naruto v01")),
        ("Naruto/Naruto v01/Naruto 008.cbz", Some("Naruto v01")),
        ("Naruto/Naruto v02/Naruto 008.cbz", Some("Naruto v02")),
        ("Naruto/Naruto v03/Naruto 009.cbz", Some("Naruto v03")),
    ]);
}

#[test]
fn a_name_that_says_nothing_takes_the_one_above() {
    assert_issue_series(&[
        (
            "Batman/One Shots/Batman 001.cbz",
            Some("Batman - One Shots"),
        ),
        ("BATMAN/annuals/Batman 001.cbz", Some("BATMAN - annuals")),
        ("Fantastic Four/v1/FF 001.cbz", Some("Fantastic Four v1")),
        (
            "Fantastic Four/V2 (1996-1997)/FF 001.cbz",
            Some("Fantastic Four V2 (1996-1997)"),
        ),
        ("Hulk/v1/Annuals/Hulk 001.cbz", Some("Hulk v1 - Annuals")),
        // It holds no issue, and the directory above holds one, in it or in
        // another beside it.
        ("Thor/Thor 001.cbz", Some("Thor")),
        ("Thor/Specials/Loki.cbz", Some("Thor - Specials")),
        ("Thor/Specials/Sif.cbz", Some("Thor - Specials")),
        ("Loki/Loki (2004)/Loki 001.cbz", Some("Loki (2004)")),
        ("Loki/Specials/Loki.cbz", Some("Loki - Specials")),
        ("Loki/Specials/Sif.cbz", Some("Loki - Specials")),
        // One unnumbered book alone is in no series.
        ("Thor/One Shots/Loki.cbz", None),
        // No issue is in this directory's tree.
        ("Naruto/One Shots/A.cbz", Some("One Shots")),
        ("Naruto/One Shots/B.cbz", Some("One Shots")),
        ("Naruto/v01/A.cbz", Some("Naruto")),
        ("Naruto/v02/B.cbz", Some("Naruto")),
        // It says more.
        (
            "Batman/Annuals 1961-1970/Batman 001.cbz",
            Some("Annuals 1961-1970"),
        ),
        // Nothing is above a root's top.
        ("Annuals/Batman 001.cbz", Some("Annuals")),
        ("v1/Batman 001.cbz", Some("v1")),
    ]);
}

#[test]
fn more_than_half_make_a_reading_order() {
    let expected = [
        ("Over/01 Uncanny X-Men 346.cbz", Some(1.0)),
        ("Over/01.05 Generation X 029.cbz", Some(1.05)),
        ("Over/X-Men 070.cbz", None),
        ("Half/01 Uncanny X-Men 346.cbz", None),
        ("Half/02 Generation X 029.cbz", None),
        ("Half/X-Men 070.cbz", None),
        ("Half/X-Man 030.cbz", None),
        // A year is no place, and counts as none.
        ("Years/01 Captain America 430.cbz", None),
        ("Years/1994 Captain America Annual 13.cbz", None),
        // A book that is no issue has a place among them.
        ("Mixed/01 Uncanny X-Men 346.cbz", Some(1.0)),
        ("Mixed/02 Epilogue.cbz", Some(2.0)),
        // No issue is here.
        ("Books/01 Dune.cbz", None),
        ("Books/02 Dune Messiah.cbz", None),
    ];
    let paths = expected.map(|(path, _)| path);
    let shape = comics(&paths);
    assert_eq!(
        paths.map(|path| (path, shape.reading_place(path))),
        expected
    );
    let annual = "Years/1994 Captain America Annual 13.cbz";
    assert_issues(&[
        (
            "Years/Captain America Annual 012.cbz",
            Some("Captain America Annual #12"),
        ),
        (
            "Years/01 Captain America 430.cbz",
            Some("Captain America #430"),
        ),
        (annual, Some("Captain America Annual #13")),
    ]);
}

#[test]
fn a_number_two_issues_of_one_title_open_with_is_the_titles() {
    let expected = [
        ("A/100 Bullets 001.cbz", Some("100 Bullets #1")),
        ("A/100 Bullets 002.cbz", Some("100 Bullets #2")),
        ("A/52 001.cbz", Some("52 #1")),
        ("A/52 v1 002.cbz", Some("52 #2")),
        ("A/3 Cable 034.cbz", Some("Cable #34")),
        // One issue twice, and two titles, share a place.
        ("B/11 Cable 034 (a).cbz", Some("Cable #34")),
        ("B/11 Cable 034 (b).cbz", Some("Cable #34")),
        ("B/11 Incredible Hulk 444.cbz", Some("Incredible Hulk #444")),
        ("B/12 Cable 035.cbz", Some("Cable #35")),
        // No title opens with a zero.
        ("C/08. Thor 001.cbz", Some("Thor #1")),
        ("C/08. Thor 002.cbz", Some("Thor #2")),
    ];
    assert_issues(&expected);
    let shape = comics(&expected.map(|(path, _)| path));
    assert_eq!(shape.reading_place("B/11 Cable 034 (a).cbz"), Some(11.0));
    assert_eq!(shape.reading_place("A/100 Bullets 001.cbz"), None);
}

/// What stands in parentheses or after a dash is no title, so without its
/// number `52 001 - The Start (digital)` has none.
#[test]
fn a_number_that_is_the_whole_title_stays() {
    let of = |title: &str, number| Some(format!("{title} #{number}"));
    let expected = [
        ("A/52 001 (2006) (digital).cbz", of("52", 1), None),
        ("A/52 002 (2006) (digital).cbz", of("52", 2), None),
        // Another title's number stands beside it.
        (
            "B/100 Bullets 001 (1999) (digital).cbz",
            of("100 Bullets", 1),
            None,
        ),
        (
            "B/100 Bullets 002 (1999) (digital).cbz",
            of("100 Bullets", 2),
            None,
        ),
        ("B/52 001 (2006) (digital).cbz", of("52", 1), None),
        ("B/52 v1 002 (2006) (digital).cbz", of("52", 2), None),
        ("B/52 v1 Annual (2006) (digital).cbz", None, None),
        (
            "B/52 v2 Annual 001 (2006) (digital).cbz",
            of("52 Annual", 1),
            None,
        ),
        ("C/52 001 (2006) (digital).cbz", of("52", 1), None),
        (
            "D/100 Bullets 001 (1999) (digital).cbz",
            of("100 Bullets", 1),
            None,
        ),
        ("E/52. 001 (2006) (digital).cbz", of("52.", 1), None),
        (
            "E/52. 002 - The Start.cbz",
            Some("52. #2 - The Start".to_owned()),
            None,
        ),
        // A title may be all digits, of an issue or of a book.
        ("F/10. Venom 001.cbz", of("Venom", 1), Some(10.0)),
        (
            "F/11. 1602 001 (2003) (digital).cbz",
            of("1602", 1),
            Some(11.0),
        ),
        ("F/11. 1602 002.cbz", of("1602", 2), Some(11.0)),
        ("F/12. 1602 (2004) (digital).cbz", None, Some(12.0)),
        ("F/13 1602 003.cbz", of("1602", 3), Some(13.0)),
        // A range is no issue, and still of 52.
        ("G/01 Venom 001.cbz", of("Venom", 1), Some(1.0)),
        ("G/02 Venom 002.cbz", of("Venom", 2), Some(2.0)),
        ("G/52 001-002 (2006) (digital).cbz", None, None),
    ];
    let paths = expected.clone().map(|(path, ..)| path);
    let shape = comics(&paths);
    for (path, issue, place) in expected {
        let read = shape.issue(path).map(ToString::to_string);
        assert_eq!((read, shape.reading_place(path)), (issue, place), "{path}");
    }
}

#[test]
fn a_number_before_a_dot_is_the_reading_orders() {
    let expected = [
        ("A/10. Venom 001.cbz", Some("Venom #1"), Some(10.0)),
        ("A/11. Deadpool 011.cbz", Some("Deadpool #11"), Some(11.0)),
        ("A/11. Deadpool 012.cbz", Some("Deadpool #12"), Some(11.0)),
        ("A/12. Thor 001.cbz", Some("Thor #1"), Some(12.0)),
        // Rule 4 reads a title from these two, and it is the same one.
        ("B/10. Venom 001.cbz", Some("Venom #1"), Some(10.0)),
        (
            "B/11. Deadpool v1 011.cbz",
            Some("Deadpool #11"),
            Some(11.0),
        ),
        (
            "B/11. Deadpool v1 012.cbz",
            Some("Deadpool #12"),
            Some(11.0),
        ),
        // No other number stands beside theirs.
        ("C/11. Deadpool 011.cbz", Some("Deadpool #11"), Some(11.0)),
        ("C/11. Deadpool 012.cbz", Some("Deadpool #12"), Some(11.0)),
        // No title would be left.
        ("D/52. 001.cbz", Some("52. #1"), None),
        ("D/52. 002.cbz", Some("52. #2"), None),
    ];
    assert_issues(&expected.map(|(path, issue, _)| (path, issue)));
    let shape = comics(&expected.map(|(path, ..)| path));
    for (path, _, place) in expected {
        assert_eq!(shape.reading_place(path), place, "{path}");
    }
}
