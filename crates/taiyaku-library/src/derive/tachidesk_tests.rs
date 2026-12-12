//! Tachidesk's download layout, `mangas/<source (LANG)>/<title>/<file>`, as
//! derive reads it: every file of a title is a chapter of the title's entry
//! (`docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`,
//! §2). Each fixture puts the layout at its root's top unless its test names
//! a directory above it.

use rusqlite::Connection;

use super::chapter_tests::{
    archives, chapter_of, derived, digest_at, entry_of, file_name, matching_off, works,
};
use super::tests::{commits_during, pause, recorded, scalar, scanned_root};
use crate::scan::tests::{write_archive, write_pages};
use crate::{Library, derive, scan};

/// Dandadan as Mangakakalot's source saves it: two chapters whose names give
/// a number and two whose names give none.
const DANDADAN: [&str; 4] = [
    "mangas/Mangakakalot (EN)/Dandadan/www.mangakakalot.gg_Chapter 0.1.cbz",
    "mangas/Mangakakalot (EN)/Dandadan/www.mangakakalot.gg_Chapter 1.cbz",
    "mangas/Mangakakalot (EN)/Dandadan/www.mangakakalot.gg_(1r0n) f.cbz",
    "mangas/Mangakakalot (EN)/Dandadan/www.mangakakalot.gg_(1r0n).cbz",
];

/// The title of `series`' chapter entry.
fn entry_title(conn: &Connection, series: &str) -> String {
    conn.query_row(
        "SELECT w.title FROM work w JOIN series s ON s.id = w.series_id
          WHERE w.chapter_entry = 1 AND s.sort_title = ?1",
        [series],
        |r| r.get(0),
    )
    .expect(series)
}

/// The language of each edition of `series`' chapter entry, by key.
fn entry_languages(conn: &Connection, series: &str) -> Vec<Option<String>> {
    conn.prepare(
        "SELECT e.language FROM edition e
           JOIN work w ON w.id = e.work_id
           JOIN series s ON s.id = w.series_id
          WHERE w.chapter_entry = 1 AND s.sort_title = ?1
          ORDER BY e.key",
    )
    .and_then(|mut stmt| stmt.query_map([series], |r| r.get(0))?.collect())
    .expect("reads the entry's editions")
}

/// A name giving no number is a chapter of its title all the same, at the
/// entry's end.
#[test]
fn every_file_of_a_title_is_a_member_of_its_titles_entry() {
    let tree = crate::tests::tempdir("tachidesk-title");
    archives(tree.path(), &DANDADAN, 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        works(&conn),
        [(Some("Dandadan".to_string()), None, true)],
        "one work, the title's entry"
    );
    assert_eq!(entry_of(&conn, "Dandadan"), DANDADAN.map(file_name));
    assert_eq!(
        (
            chapter_of(&conn, "www.mangakakalot.gg_(1r0n) f.cbz").0,
            chapter_of(&conn, "www.mangakakalot.gg_(1r0n).cbz").0,
        ),
        (None, None),
        "a numberless chapter carries no number"
    );
    assert_eq!(entry_title(&conn, "Dandadan"), "Chapters 0.1–1");
    assert_eq!(entry_languages(&conn, "Dandadan"), [Some("en".to_string())]);
}

/// Tachidesk saves a chapter as a directory of images where it saves no
/// archive; one of image directories is one chapter all the same.
#[test]
fn a_layout_chapter_saved_as_a_directory_of_images_is_one_member() {
    let tree = crate::tests::tempdir("tachidesk-images");
    let title = tree.path().join("mangas").join("S (EN)").join("T");
    write_archive(&title.join("Ch.1.cbz"), 2);
    write_pages(&title.join("Oneshot").join("p1"), 2);
    write_pages(&title.join("Oneshot").join("p2"), 3);
    write_pages(&title.join("Ch.2"), 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        works(&conn),
        [(Some("T".to_string()), None, true)],
        "the title's entry and no other work"
    );
    assert_eq!(entry_of(&conn, "T"), ["Ch.1.cbz", "Ch.2", "Oneshot"]);
    assert_eq!(
        scalar(
            &conn,
            "SELECT pages FROM member WHERE path LIKE '%/Oneshot'"
        ),
        5,
        "both of its directories' pages"
    );
}

/// The layout says each file is a chapter, so a name giving only a volume
/// makes no volume, even where no library matching by content reaches it.
#[test]
fn a_numberless_layout_chapter_naming_a_volume_goes_to_the_entry_with_matching_off() {
    for (name, volume) in [("Vol.1.cbz", 1.0), ("Vol.2.cbz", 2.0)] {
        assert_eq!(
            (
                taiyaku_read::volume_number_marked(name),
                taiyaku_read::chapter_number(name),
            ),
            (Some(volume), None),
            "the fixture: {name} names a volume and no chapter"
        );
    }
    assert_eq!(
        taiyaku_read::chapter_number("Ch.3.cbz"),
        Some(3.0),
        "the fixture"
    );
    let tree = crate::tests::tempdir("tachidesk-volume-named");
    archives(
        tree.path(),
        &[
            "Tachidesk/mangas/S (EN)/T/Vol.1.cbz",
            "Tachidesk/mangas/S (EN)/T/Vol.2.cbz",
            "Tachidesk/mangas/S (EN)/T/Ch.3.cbz",
        ],
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    crate::derive::copy_sets::tests::shelved(&conn, tree.path(), "Tachidesk", &["Manga"], None);
    matching_off(&conn, "Manga");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works(&conn),
        [(Some("T".to_string()), None, true)],
        "the title's entry and no volume"
    );
    assert_eq!(entry_of(&conn, "T"), ["Ch.3.cbz", "Vol.1.cbz", "Vol.2.cbz"]);
}

/// A title two sources saved is one series, so its chapters share one
/// entry; `ALL` names no language, so the other source's tag gives it.
#[test]
fn two_sources_of_one_title_share_its_entry() {
    let tree = crate::tests::tempdir("tachidesk-two-sources");
    archives(
        tree.path(),
        &[
            "mangas/Comick (Unoriginal) (ALL)/T/Ch.1.cbz",
            "mangas/Comix (EN)/T/Ch.2.cbz",
        ],
        2,
    );

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(works(&conn), [(Some("T".to_string()), None, true)]);
    assert_eq!(entry_of(&conn, "T"), ["Ch.1.cbz", "Ch.2.cbz"]);
    assert_eq!(
        entry_languages(&conn, "T"),
        [Some("en".to_string())],
        "one edition, in the tagged source's language"
    );
}

/// A source directory with no tag is not Tachidesk's, so a person's own
/// `mangas/<genre>/<title>/` tree keeps the volumes its names give.
#[test]
fn a_mangas_tree_without_source_tags_keeps_its_volumes() {
    let tree = crate::tests::tempdir("tachidesk-untagged");
    archives(
        tree.path(),
        &[
            "mangas/Shounen/One Piece/One Piece - v01.cbz",
            "mangas/Shounen/One Piece/One Piece - v02.cbz",
        ],
        2,
    );

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        works(&conn),
        [
            (Some("One Piece".to_string()), Some(1.0), false),
            (Some("One Piece".to_string()), Some(2.0), false),
        ],
        "two volumes and no entry"
    );
}

/// The match pass lists the chapters derive puts in entries, so a chapter
/// the layout alone marks is matched by content as any other is.
#[test]
fn the_match_pass_lists_a_numberless_layout_chapter() {
    let tree = crate::tests::tempdir("tachidesk-match-pass");
    archives(tree.path(), &DANDADAN, 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    let mut listed: Vec<String> = derive::loose_chapters(&conn)
        .expect("lists the loose chapters")
        .iter()
        .map(|loose| file_name(&loose.rel_path))
        .collect();
    listed.sort();
    let mut in_entry = entry_of(&conn, "Dandadan");
    in_entry.sort();
    let mut expected = DANDADAN.map(file_name).to_vec();
    expected.sort();
    assert_eq!(
        (listed, in_entry),
        (expected.clone(), expected),
        "the match pass's chapters, then the entry's members"
    );
}

/// `tree` as a library of its own, scanned and derived once, with what the
/// derive reported.
fn derived_with_report(tree: &std::path::Path) -> (Library, scan::Root, derive::DeriveReport) {
    let library = Library::open_in_memory().expect("open");
    let (root, report) = {
        let conn = library.conn();
        let root = scanned_root(&conn, tree, None);
        (root, derive::derive(&conn).expect("derives"))
    };
    (library, root, report)
}

/// Turns the seeded Tachidesk rule on or off.
fn tachidesk_rule(conn: &Connection, enabled: bool) {
    let changed = conn
        .execute(
            "UPDATE rule SET enabled = ?1 WHERE kind = 'builtin-tachidesk'",
            [enabled],
        )
        .expect("sets the rule");
    assert_eq!(changed, 1, "the fixture: one seeded Tachidesk rule");
}

/// The pages the walk recorded on `root`'s row at `rel_path`.
fn walked_pages(conn: &Connection, root: &scan::Root, rel_path: &str) -> Option<u32> {
    conn.query_row(
        "SELECT pages FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root.id, rel_path],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("{rel_path} has a row: {e}"))
}

/// Tachidesk's covers beside `mangas` are no book: the derive refuses them
/// before anything hashes or sizes them, and counts them so the report says
/// where the directory went.
#[test]
fn thumbnails_beside_mangas_are_neither_a_book_nor_hashed() {
    let tree = crate::tests::tempdir("tachidesk-thumbnails");
    archives(tree.path(), &DANDADAN, 2);
    write_pages(&tree.path().join("thumbnails"), 2);
    derive::FOLDER_SIZINGS.with_borrow_mut(Vec::clear);

    let (library, root, report) = derived_with_report(tree.path());
    let conn = library.conn();

    assert_eq!(
        walked_pages(&conn, &root, "thumbnails"),
        Some(2),
        "the fixture: the walk records thumbnails as a directory of pages"
    );
    assert_eq!(
        works(&conn),
        [(Some("Dandadan".to_string()), None, true)],
        "the title's entry and no thumbnails book"
    );
    assert_eq!(
        (report.tachidesk_thumbnails, report.unreadable.total()),
        (1, 0),
        "counted as the layout's, not as unreadable"
    );
    assert_eq!(
        (
            digest_at(&conn, &root, "thumbnails"),
            recorded(&derive::FOLDER_SIZINGS, "thumbnails"),
        ),
        (None, 0),
        "neither hashed nor sized"
    );
}

/// A `thumbnails` directory with no `mangas` beside it is no Tachidesk
/// directory's, so it is a book as any directory of images is.
#[test]
fn thumbnails_with_no_mangas_beside_them_stay_a_book() {
    let tree = crate::tests::tempdir("tachidesk-thumbnails-alone");
    write_pages(&tree.path().join("Art").join("thumbnails"), 2);

    let (library, _root, report) = derived_with_report(tree.path());
    let conn = library.conn();

    assert_eq!(works(&conn), [(None, None, false)], "a book in no series");
    // The directory itself, not `Art`: were it refused, its pages would make
    // `Art` the book.
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM member WHERE path LIKE '%/Art/thumbnails'"
        ),
        1,
        "the book is the thumbnails directory"
    );
    assert_eq!(report.tachidesk_thumbnails, 0);
}

/// A paused directory whose `thumbnails` a derive under the old rules made a
/// book: the frozen entries lack `mangas`' row, since it holds pages no work
/// holds, so the shape learns `mangas` from the chapter's own path, and the
/// covers are left unread. The old book stays: derive retires no work whose
/// file is still scanned and placed nowhere.
#[test]
fn a_paused_directorys_thumbnails_are_left_unread_from_its_chapters_paths() {
    let tree = crate::tests::tempdir("tachidesk-paused-thumbnails");
    let chapter = "mangas/S (EN)/T/Ch.1";
    write_pages(&tree.path().join(chapter), 2);
    write_pages(&tree.path().join("thumbnails"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    tachidesk_rule(&conn, false);
    derive::derive(&conn).expect("derives without the rule");
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM member WHERE path LIKE '%/thumbnails'"
        ),
        1,
        "the fixture: without the rule, thumbnails is a book"
    );
    pause(&conn, &root);
    tachidesk_rule(&conn, true);
    let passed: Vec<String> = super::frozen_entries(&conn, &root)
        .expect("reads the frozen entries")
        .into_iter()
        .map(|entry| entry.rel_path)
        .collect();
    assert_eq!(
        (walked_pages(&conn, &root, "mangas"), passed),
        (Some(2), [chapter, "thumbnails"].map(String::from).to_vec()),
        "the fixture: mangas holds pages and no work holds it, so no mangas row passes"
    );

    let report = derive::derive(&conn).expect("derives under the pause");

    assert_eq!(
        (report.tachidesk_thumbnails, report.works),
        (1, 1),
        "the covers counted, and the title's entry the one work written"
    );
    assert_eq!(entry_of(&conn, "T"), ["Ch.1"]);
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM member WHERE path LIKE '%/thumbnails'"
        ),
        1,
        "the old book stays with its member"
    );
}

/// The file names of every member of a work that is no chapter entry, by
/// work and then path.
fn outside_entries(conn: &Connection) -> Vec<String> {
    conn.prepare(
        "SELECT m.path FROM member m
           JOIN edition e ON e.id = m.edition_id
           JOIN work w ON w.id = e.work_id
          WHERE w.chapter_entry = 0
          ORDER BY w.id, m.path",
    )
    .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
    .map(|paths: Vec<String>| paths.iter().map(|path| file_name(path)).collect())
    .expect("reads the members outside entries")
}

/// A directory derived with the rule off and then with it on, on a root that
/// is not paused: the covers book and each numberless file's own work stand
/// beside the entry, which holds those files too, and every derive counts the
/// works it did not fold.
#[test]
fn a_directory_derived_without_the_rule_keeps_its_old_works_beside_the_entry() {
    let tree = crate::tests::tempdir("tachidesk-rule-turned-on");
    archives(tree.path(), &DANDADAN, 2);
    write_pages(&tree.path().join("thumbnails"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    tachidesk_rule(&conn, false);
    derive::derive(&conn).expect("derives without the rule");
    let before = works(&conn);
    let old_works = ["thumbnails", DANDADAN[2], DANDADAN[3]].map(file_name);
    assert_eq!(
        (before.clone(), outside_entries(&conn)),
        (
            vec![
                (None, None, false),
                (Some("Dandadan".to_string()), None, false),
                (Some("Dandadan".to_string()), None, false),
                (Some("Dandadan".to_string()), None, true),
            ],
            old_works.to_vec(),
        ),
        "the fixture: without the rule, the covers are a book and each numberless file a work"
    );
    tachidesk_rule(&conn, true);

    for pass in ["first", "second"] {
        let report = derive::derive(&conn).expect("derives with the rule");
        assert_eq!(
            (report.tachidesk_thumbnails, report.unfolded_works),
            (1, 2),
            "the {pass} derive with the rule counts the covers and the two works it did not fold"
        );
    }

    // O243: derive refuses the fold that would retire the old works, so they stand.
    assert_eq!(
        (works(&conn), outside_entries(&conn)),
        (before, old_works.to_vec()),
        "the covers book and the numberless files' own works stand, each with its member"
    );
    assert_eq!(
        entry_of(&conn, "Dandadan"),
        DANDADAN.map(file_name),
        "and the entry holds every file of the title, the numberless two last"
    );
}

/// The layout is read wherever it sits under a root, so a Tachidesk directory
/// inside a library of volumes reads as one at the top does, and the volumes
/// beside it are read as before.
#[test]
fn the_layout_deep_under_a_root_reads_the_same() {
    let tree = crate::tests::tempdir("tachidesk-deep");
    let deep = DANDADAN.map(|rel_path| format!("Chapters/Tachidesk/{rel_path}"));
    archives(
        tree.path(),
        &deep.iter().map(String::as_str).collect::<Vec<_>>(),
        2,
    );
    write_pages(&tree.path().join("Chapters/Tachidesk/thumbnails"), 2);
    archives(
        tree.path(),
        &["Volumes/S/S - v01.cbz", "Volumes/S/S - v02.cbz"],
        2,
    );

    let (library, _root, report) = derived_with_report(tree.path());
    let conn = library.conn();

    let mut found = works(&conn);
    found.sort_by(|a, b| a.partial_cmp(b).expect("no NaN volume"));
    assert_eq!(
        found,
        [
            (Some("Dandadan".to_string()), None, true),
            (Some("S".to_string()), Some(1.0), false),
            (Some("S".to_string()), Some(2.0), false),
        ],
        "the title's entry, S's two volumes, and no thumbnails book"
    );
    assert_eq!(entry_of(&conn, "Dandadan"), DANDADAN.map(file_name));
    assert_eq!(entry_title(&conn, "Dandadan"), "Chapters 0.1–1");
    assert_eq!(entry_languages(&conn, "Dandadan"), [Some("en".to_string())]);
    assert_eq!(report.tachidesk_thumbnails, 1);
}

/// Control (no defect): read as the derive tests read a quiet pass, no write
/// transaction commits, and the covers are counted again, since the count is
/// a standing fact.
#[test]
fn a_second_derive_over_the_layout_writes_nothing() {
    let tree = crate::tests::tempdir("tachidesk-quiet");
    archives(tree.path(), &DANDADAN, 2);
    write_pages(&tree.path().join("thumbnails"), 2);
    let (library, _root) = derived(tree.path());
    let mut conn = library.conn();

    let changes = conn.total_changes();
    let (commits, quiet) = commits_during(&mut conn, derive::derive);
    let quiet = quiet.expect("derives again");

    assert_eq!(
        (commits, quiet.rekeyed, quiet.tachidesk_thumbnails),
        (0, 0, 1),
        "{quiet:?}"
    );
    assert_eq!(conn.total_changes(), changes, "and no row changed");
}

/// The covers beside a `mangas` whose title directories hold nothing
/// readable, under `above` (`""` at the root's top): derived, no work stands,
/// nothing is hashed or sized, and neither a fingerprint pass nor the match
/// pass is handed anything, so no directory above the covers, the root's own
/// entry included, takes their pages as a book's.
fn covers_alone_are_no_book(above: &str) {
    let tree = crate::tests::tempdir("tachidesk-covers-alone");
    let at = tree.path().join(above);
    std::fs::create_dir_all(at.join("mangas").join("S (EN)").join("T")).expect("mkdir");
    write_pages(&at.join("thumbnails"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    let mangas = if above.is_empty() {
        "mangas".to_string()
    } else {
        format!("{above}/mangas")
    };
    assert_eq!(
        (
            walked_pages(&conn, &root, above),
            walked_pages(&conn, &root, &mangas),
        ),
        (Some(2), Some(0)),
        "the fixture: the directory holding the covers has their pages, and mangas none"
    );
    derive::FOLDER_SIZINGS.with_borrow_mut(Vec::clear);
    derive::DIGEST_OPENS.with_borrow_mut(Vec::clear);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        works(&conn),
        [],
        "no work, of the covers or of what holds them"
    );
    assert_eq!(report.tachidesk_thumbnails, 1);
    assert_eq!(
        (
            scalar(
                &conn,
                "SELECT count(*) FROM scan_entry WHERE sha256 IS NOT NULL"
            ),
            derive::FOLDER_SIZINGS.with_borrow(Vec::clone),
            derive::DIGEST_OPENS.with_borrow(Vec::clone),
        ),
        (0, Vec::new(), Vec::new()),
        "nothing hashed or sized"
    );
    assert_eq!(
        (
            derive::claimed_units(&conn).expect("lists the claimed units"),
            derive::loose_chapters(&conn).expect("lists the loose chapters"),
        ),
        (Vec::new(), Vec::new()),
        "nothing for a fingerprint pass or the match pass to read, of the covers or of what holds them"
    );
}

#[test]
fn covers_beside_a_mangas_holding_nothing_readable_make_no_book_of_their_directory() {
    covers_alone_are_no_book("Tachidesk");
}

#[test]
fn covers_beside_a_mangas_holding_nothing_readable_make_no_book_of_the_root() {
    covers_alone_are_no_book("");
}

/// A layout chapter saved inside the covers is beneath what derive leaves
/// unread, so the match pass and a fingerprint pass read it no more than
/// derive does.
#[test]
fn a_layout_chapter_inside_the_covers_is_read_by_no_pass() {
    let tree = crate::tests::tempdir("tachidesk-covers-hold-a-chapter");
    let beside = "mangas/S (EN)/T/Ch.1.cbz";
    archives(
        tree.path(),
        &[beside, "thumbnails/mangas/S (EN)/T/Ch.2.cbz"],
        2,
    );
    write_pages(&tree.path().join("thumbnails"), 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        (works(&conn), entry_of(&conn, "T")),
        (
            vec![(Some("T".to_string()), None, true)],
            vec![file_name(beside)]
        ),
        "derive reads the chapter beside the covers alone"
    );
    let loose: Vec<String> = derive::loose_chapters(&conn)
        .expect("lists the loose chapters")
        .into_iter()
        .map(|loose| loose.rel_path)
        .collect();
    let claimed: Vec<String> = derive::claimed_units(&conn)
        .expect("lists the claimed units")
        .into_iter()
        .map(|claimed| claimed.rel_path)
        .collect();
    assert_eq!(
        (loose, claimed),
        (vec![beside.to_string()], vec![beside.to_string()]),
        "the match pass's chapters, then a fingerprint pass's units"
    );
}
