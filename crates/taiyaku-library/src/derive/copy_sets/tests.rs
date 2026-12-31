use std::collections::{BTreeMap, BTreeSet};

use rusqlite::Connection;

use super::super::{Candidate, DeriveReport, Group, GroupKey};
use super::ShownBy;
use crate::copies::How;
use crate::derive::joins::tests::decide;
use crate::matches::Decision;
use crate::progress::{Outcome, Unwatched};
use crate::scan::tests::{write_archive, write_archive_labelled};
use crate::{Library, derive, scan};

/// `dir` added to the library Manga and walked: one library reaching every
/// copy, so §5 keeps none apart.
fn scanned(conn: &Connection, dir: &std::path::Path) -> scan::Root {
    scanned_in(conn, dir, "Manga")
}

/// `dir` added to library `name`, made if there is none, and walked.
fn scanned_in(conn: &Connection, dir: &std::path::Path, name: &str) -> scan::Root {
    let root =
        scan::add_root_in(conn, dir, scan::InLibrary::Named(name)).expect("adds the directory");
    scan::scan_root(conn, &root).expect("walks it");
    root
}

/// The groups a derive would write, with its report so far: every directory
/// grouped as `derive_watched` groups it, then the pick.
fn picked(conn: &Connection) -> (BTreeMap<GroupKey, Group>, DeriveReport) {
    let setup = super::super::setup(conn, &[]).expect("reads the setup");
    let mut report = DeriveReport::default();
    let Outcome::Done(grouped) = super::super::grouped(
        conn,
        &setup,
        &Unwatched,
        super::super::Mode::Full,
        &mut report,
    )
    .expect("groups") else {
        panic!("a derive nothing watches is never cancelled");
    };
    let groups = super::pick(
        conn,
        grouped.groups,
        &setup.frozen,
        &Unwatched,
        super::super::Mode::Full,
        &mut report,
    )
    .expect("picks")
    .groups;
    (groups, report)
}

/// The one group of `groups`, whose edition `raw` is the subject.
fn only(groups: &BTreeMap<GroupKey, Group>) -> &Group {
    assert_eq!(
        groups.len(),
        1,
        "one work: {:?}",
        groups.keys().collect::<Vec<_>>()
    );
    groups.values().next().expect("one group")
}

/// Each candidate's `rel_path`, in the edition's order.
fn names(candidates: &[Candidate]) -> Vec<&str> {
    candidates.iter().map(|c| c.rel_path.as_str()).collect()
}

/// A candidate's spares: each one's `rel_path` and how it was found. None
/// was found by content, so none names a pair.
fn spares(candidate: &Candidate) -> Vec<(&str, How)> {
    candidate
        .spares
        .iter()
        .map(|s| {
            assert_eq!(s.pair, None, "{} names no pair", s.candidate.rel_path);
            (s.candidate.rel_path.as_str(), s.how)
        })
        .collect()
}

/// The digest `root_id`'s row at `rel_path` holds, once a derive hashed it.
fn digest_at(conn: &Connection, root_id: i64, rel_path: &str) -> String {
    conn.query_row(
        "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root_id, rel_path],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("{rel_path} is hashed: {e}"))
}

/// The page height of the file at `rel_path` under `root_id`, stored as
/// Task 4's measuring will store it.
fn measure(conn: &Connection, root_id: i64, rel_path: &str, height: Option<u32>) {
    crate::copies::put_height(conn, &digest_at(conn, root_id, rel_path), height)
        .expect("stores the height");
}

/// Every member's path, in member order within its edition.
fn member_paths(conn: &Connection) -> Vec<String> {
    conn.prepare("SELECT path FROM member ORDER BY edition_id, ordinal")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the members")
}

/// `Foo/<name>` under `dir`, absolute, as a member's path is.
fn under(dir: &std::path::Path, name: &str) -> String {
    dir.join("Foo").join(name).to_string_lossy().into_owned()
}

/// Two copies of v01 under one key. v01b holds more pages, and v01 comes
/// first by name, so stitching shows both, the name step shows v01 and only
/// the pages step shows v01b.
#[test]
fn two_copies_under_one_key_are_one_edition_and_a_spare() {
    let dir = crate::tests::tempdir("copies-two-copies");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());

    let (groups, report) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(names(raw), ["Foo/Foo v01b.cbz"], "the copy of more pages");
    assert_eq!(spares(&raw[0]), [("Foo/Foo v01.cbz", How::Name)]);
    assert_eq!(group.shown_by.get("raw"), Some(&ShownBy::Pages));
    assert_eq!((report.spares, report.merged), (1, 0), "spares, merged");

    let derived = derive::derive(&conn).expect("derives");
    assert_eq!(
        (derived.members, derived.spares, derived.merged),
        (1, 1, 0),
        "members, spares, merged"
    );
    assert_eq!(member_paths(&conn), [under(dir.path(), "Foo v01b.cbz")]);
}

/// v01b is taller beyond the margin; v01 holds more pages and comes first by
/// name, so only the height step shows v01b.
#[test]
fn the_taller_copy_wins_past_the_margin() {
    let dir = crate::tests::tempdir("copies-taller");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 5);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    derive::derive(&conn).expect("hashes both");
    measure(&conn, root.id, "Foo/Foo v01.cbz", Some(1500));
    measure(&conn, root.id, "Foo/Foo v01b.cbz", Some(1600));

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(names(raw), ["Foo/Foo v01b.cbz"], "the taller copy");
    assert_eq!(spares(&raw[0]), [("Foo/Foo v01.cbz", How::Name)]);
    assert_eq!(group.shown_by.get("raw"), Some(&ShownBy::Height));
}

/// 1580 is within 3% of 1600, so the two tie on height and v01b's pages
/// decide, where height alone would show v01, as would the name step.
#[test]
fn within_the_margin_more_pages_win() {
    let dir = crate::tests::tempdir("copies-within-margin");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    derive::derive(&conn).expect("hashes both");
    measure(&conn, root.id, "Foo/Foo v01.cbz", Some(1600));
    measure(&conn, root.id, "Foo/Foo v01b.cbz", Some(1580));

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    assert_eq!(names(&group.editions["raw"]), ["Foo/Foo v01b.cbz"]);
    assert_eq!(group.shown_by.get("raw"), Some(&ShownBy::Pages));
}

/// v01 (1600 high, 3 pages) and v01c (1400, 5 pages) are measured; v01b
/// holds 4 pages. With v01b unmeasured, or measured with no page header
/// read, height decides nothing and the pages show v01c; height deciding
/// over the measured two alone would drop v01c and show v01b. Measured
/// short as well, v01b leaves v01 to win on height (the control). v01b's
/// height and file are removed once it is hashed, so it stays unmeasured.
#[test]
fn height_decides_only_when_every_copy_has_one() {
    let dir = crate::tests::tempdir("copies-height-known");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 4);
    write_archive(&dir.path().join("Foo").join("Foo v01c.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    derive::derive(&conn).expect("hashes all three");
    conn.execute(
        "DELETE FROM page_height WHERE sha256 = ?1",
        [digest_at(&conn, root.id, "Foo/Foo v01b.cbz")],
    )
    .expect("drops v01b's height");
    std::fs::remove_file(dir.path().join("Foo").join("Foo v01b.cbz")).expect("removes v01b");
    measure(&conn, root.id, "Foo/Foo v01.cbz", Some(1600));
    measure(&conn, root.id, "Foo/Foo v01c.cbz", Some(1400));
    let shown = |conn: &Connection| {
        let (groups, _) = picked(conn);
        let group = only(&groups);
        (
            names(&group.editions["raw"])
                .into_iter()
                .map(str::to_string)
                .collect::<Vec<_>>(),
            group.shown_by.get("raw").copied(),
        )
    };

    assert_eq!(
        shown(&conn),
        (vec!["Foo/Foo v01c.cbz".to_string()], Some(ShownBy::Pages)),
        "v01b unmeasured"
    );
    assert!(
        !crate::copies::heights(&conn)
            .expect("reads the heights")
            .contains_key(&digest_at(&conn, root.id, "Foo/Foo v01b.cbz")),
        "the fixture: v01b still unmeasured after the pick"
    );
    measure(&conn, root.id, "Foo/Foo v01b.cbz", None);
    assert_eq!(
        shown(&conn),
        (vec!["Foo/Foo v01c.cbz".to_string()], Some(ShownBy::Pages)),
        "v01b measured, no header read"
    );
    measure(&conn, root.id, "Foo/Foo v01b.cbz", Some(1400));
    assert_eq!(
        shown(&conn),
        (vec!["Foo/Foo v01.cbz".to_string()], Some(ShownBy::Height)),
        "all three measured"
    );
}

/// Pages and heights equal, so the name decides, in natural order: `v01`
/// before `v01b`, and `(v2)` before `(v10)`, which plain string order and
/// walk order (by `rel_path`) both put second.
#[test]
fn equal_copies_go_by_natural_name_order() {
    let dir = crate::tests::tempdir("copies-by-name");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 3);
    write_archive(&dir.path().join("Bar").join("Bar v01 (v2).cbz"), 3);
    write_archive(&dir.path().join("Bar").join("Bar v01 (v10).cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());

    let (groups, _) = picked(&conn);

    assert_eq!(groups.len(), 2, "one work each");
    let by_series = |series: &str| {
        groups
            .values()
            .find(|g| g.series.as_deref() == Some(series))
            .unwrap_or_else(|| panic!("a work of {series}"))
    };
    let (foo, bar) = (by_series("Foo"), by_series("Bar"));
    assert_eq!(names(&foo.editions["raw"]), ["Foo/Foo v01.cbz"]);
    assert_eq!(
        spares(&foo.editions["raw"][0]),
        [("Foo/Foo v01b.cbz", How::Name)]
    );
    assert_eq!(foo.shown_by.get("raw"), Some(&ShownBy::Name));
    assert_eq!(names(&bar.editions["raw"]), ["Bar/Bar v01 (v2).cbz"]);
    assert_eq!(
        spares(&bar.editions["raw"][0]),
        [("Bar/Bar v01 (v10).cbz", How::Name)]
    );
    assert_eq!(bar.shown_by.get("raw"), Some(&ShownBy::Name));
}

/// With matching off, the volume file and the chapters joined to it by their
/// names, one volume and key, are two copies, and the volume file shows: the
/// chapters together hold six pages to the file's five, yet are its spares.
/// Stitched, all three would show.
#[test]
fn a_volume_file_and_its_chapters_are_two_copies() {
    let dir = crate::tests::tempdir("copies-volume-and-chapters");
    write_archive(&dir.path().join("Foo").join("Foo v03 (Digital).cbz"), 5);
    write_archive(&dir.path().join("Foo").join("Foo v03 c09.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v03 c10.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    crate::libraries::set_match_by_content(&conn, library_of(&root), false)
        .expect("switches Manga off");

    let (groups, report) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(names(raw), ["Foo/Foo v03 (Digital).cbz"]);
    assert_eq!(
        spares(&raw[0]),
        [
            ("Foo/Foo v03 c09.cbz", How::Name),
            ("Foo/Foo v03 c10.cbz", How::Name)
        ]
    );
    assert_eq!(group.shown_by.get("raw"), None, "no step names why");
    assert_eq!((report.spares, report.merged), (2, 0), "spares, merged");
}

#[test]
fn an_early_derive_records_chapter_copies_and_a_paused_repeat_writes_nothing() {
    let dir = crate::tests::tempdir("copies-chapter-early");
    for name in ["Foo v03.cbz", "Foo v03 c09.cbz", "Foo v03 c10.cbz"] {
        write_archive(&dir.path().join("Foo").join(name), 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    crate::libraries::set_match_by_content(&conn, library_of(&root), false)
        .expect("turns matching off");
    let _ = picked(&conn); // Hashes and measures the files without writing a work.
    let setup = super::super::setup(&conn, &[]).expect("the setup");

    let early = super::super::fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched)
        .expect("the early derive");

    assert!(matches!(early, Outcome::Done(1)));
    let flags: Vec<(String, String, Option<bool>)> = conn
        .prepare(
            "SELECT 'member', path, copy_chapter FROM member
             UNION ALL
             SELECT 'spare', path, copy_chapter FROM spare
             ORDER BY 1, 2",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
                .collect()
        })
        .expect("reads the early member and spare flags");
    assert_eq!(
        flags,
        [
            (
                "member".to_owned(),
                under(dir.path(), "Foo v03.cbz"),
                Some(false)
            ),
            (
                "spare".to_owned(),
                under(dir.path(), "Foo v03 c09.cbz"),
                Some(true)
            ),
            (
                "spare".to_owned(),
                under(dir.path(), "Foo v03 c10.cbz"),
                Some(true)
            ),
        ],
        "the early derive records the volume member and both chapter spares"
    );

    scan::pause(&conn, &[root]).expect("pauses the directory");
    a_second_derive_writes_nothing(&conn);
}

#[test]
fn chapters_do_not_become_original_pages_of_a_multipart_volume() {
    let (part1, part2, chapter, whole) = (
        "Foo/Foo v03 part1.cbz",
        "Foo/Foo v03 part2.cbz",
        "Foo/Foo v03 c09.cbz",
        "Foo/Foo v03.cbz",
    );
    for (with_whole, separate_key) in [(false, false), (true, false), (true, true)] {
        let tree = crate::tests::tempdir("copies-parts-and-chapter");
        for path in [part1, part2] {
            write_archive(&tree.path().join("raw").join(path), 3);
        }
        if with_whole {
            write_archive(&tree.path().join("raw").join(whole), 4);
        }
        let directory = if separate_key { "en" } else { "raw" };
        write_archive(&tree.path().join(directory).join(chapter), 9);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let raw = shelved(&conn, tree.path(), "raw", &["Manga"], None);
        if separate_key {
            shelved(&conn, tree.path(), "en", &["Manga"], Some(("en", "fan")));
        }
        crate::libraries::set_match_by_content(&conn, library_of(&raw), false)
            .expect("switches matching off");

        let (groups, _) = picked(&conn);

        let group = only(&groups);
        assert_eq!(group.volume, Some(3.0));
        let raw = &group.editions["raw"];
        assert_eq!(
            names(raw),
            [part1, part2],
            "whole: {with_whole}, distinct key: {separate_key}"
        );
        let mut expected = Vec::new();
        if with_whole {
            expected.push((whole, How::Name));
        }
        if separate_key {
            assert_eq!(names(&group.editions["en"]), [chapter]);
        } else {
            expected.push((chapter, How::Name));
        }
        assert_eq!(spares(&raw[0]), expected);
        assert!(spares(&raw[1]).is_empty());
    }
}

/// A chapter's bytes twice in one directory are one member of its series'
/// entry and a spare, so no page shows twice: copies no pair links all show,
/// and bytes twice are one copy. The file first in walk order is the member.
#[test]
fn byte_identical_chapters_are_a_member_and_a_spare() {
    let dir = crate::tests::tempdir("copies-identical-chapters");
    let chapter = dir.path().join("Foo").join("Foo v03 c09.cbz");
    write_archive(&chapter, 3);
    std::fs::copy(&chapter, dir.path().join("Foo").join("Foo v03 c09 (1).cbz"))
        .expect("copies the chapter");
    write_archive(&dir.path().join("Foo").join("Foo v03 c10.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());

    let (groups, report) = picked(&conn);

    let group = only(&groups);
    assert_eq!(group.volume, None, "the chapter entry, not volume 3");
    let raw = &group.editions["raw"];
    let mut shown = names(raw);
    shown.sort_unstable();
    assert_eq!(shown, ["Foo/Foo v03 c09 (1).cbz", "Foo/Foo v03 c10.cbz"]);
    let first = raw
        .iter()
        .find(|c| c.rel_path == "Foo/Foo v03 c09 (1).cbz")
        .expect("the chapter's member");
    assert_eq!(spares(first), [("Foo/Foo v03 c09.cbz", How::Bytes)]);
    assert_eq!(group.shown_by.get("raw"), None, "one copy, nothing picked");
    assert_eq!((report.spares, report.merged), (1, 1), "spares, merged");
}

/// With matching off a chapter joined to its volume by its name is a piece of
/// a copy that never shows in place of the volume's own file, though every
/// step of the order would show it: its pages are taller and more of them, its
/// name sorts first, and a pick names it, as a store from before a chapter's
/// copy was refused a pick can hold.
#[test]
fn a_chapter_is_never_shown_in_place_of_its_volumes_file() {
    let dir = crate::tests::tempdir("copies-chapter-never-shown");
    write_archive(&dir.path().join("Foo").join("Foo v03.cbz"), 4);
    write_archive(&dir.path().join("Foo").join("Foo v03 c09.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v03 c10.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    crate::libraries::set_match_by_content(&conn, library_of(&root), false)
        .expect("switches Manga off");
    derive::derive(&conn).expect("hashes the files");
    measure(&conn, root.id, "Foo/Foo v03.cbz", Some(1000));
    measure(&conn, root.id, "Foo/Foo v03 c09.cbz", Some(1600));
    measure(&conn, root.id, "Foo/Foo v03 c10.cbz", Some(1600));
    crate::copies::put_pick(
        &conn,
        &digest_at(&conn, root.id, "Foo/Foo v03 c09.cbz"),
        None,
        &[],
    )
    .expect("picks the chapter's copy");

    let (groups, _report) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(names(raw), ["Foo/Foo v03.cbz"]);
    assert_eq!(
        spares(&raw[0]),
        [
            ("Foo/Foo v03 c09.cbz", How::Name),
            ("Foo/Foo v03 c10.cbz", How::Name)
        ]
    );
    assert_eq!(
        group.shown_by.get("raw"),
        None,
        "no step of the order shows the volume's file"
    );
}

/// A volume's two parts twice in one directory, byte for byte: each copy is a
/// spare of the member of its bytes, so no page shows twice; the copy first in
/// walk order is the member.
#[test]
fn byte_identical_parts_are_a_member_and_a_spare() {
    let dir = crate::tests::tempdir("copies-identical-parts");
    let part = dir.path().join("Foo").join("Foo v03 part1.cbz");
    write_archive(&part, 3);
    std::fs::copy(&part, dir.path().join("Foo").join("Foo v03 part1 (1).cbz"))
        .expect("copies the part");
    write_archive(&dir.path().join("Foo").join("Foo v03 part2.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());

    let (groups, report) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    let mut shown = names(raw);
    shown.sort_unstable();
    assert_eq!(
        shown,
        ["Foo/Foo v03 part1 (1).cbz", "Foo/Foo v03 part2.cbz"]
    );
    let first = raw
        .iter()
        .find(|c| c.rel_path == "Foo/Foo v03 part1 (1).cbz")
        .expect("the part's member");
    assert_eq!(spares(first), [("Foo/Foo v03 part1.cbz", How::Bytes)]);
    assert_eq!(group.shown_by.get("raw"), None, "one copy, nothing picked");
    assert_eq!((report.spares, report.merged), (1, 1), "spares, merged");
}

/// A stored member's bytes, added again under its directory as a file that
/// sorts first and names another series and volume, are the member's spare:
/// walk order alone would make the new file the primary and refile the work.
#[test]
fn an_identical_file_sorting_first_beside_a_member_is_its_spare() {
    let dir = crate::tests::tempdir("copies-beside-a-member");
    let foo = dir.path().join("Foo").join("Foo v01.cbz");
    write_archive(&foo, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives Foo v01");
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("the one work");
    std::fs::create_dir_all(dir.path().join("Bar")).expect("mkdir Bar");
    std::fs::copy(&foo, dir.path().join("Bar").join("Bar v03.cbz")).expect("copies Foo v01");
    scan::scan_root(&conn, &root).expect("walks again");

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(
        (group.series.as_deref(), group.volume, names(raw)),
        (Some("Foo"), Some(1.0), vec!["Foo/Foo v01.cbz"]),
        "Foo v01 stays the member, where its name puts it"
    );
    assert_eq!(spares(&raw[0]), [("Bar/Bar v03.cbz", How::Bytes)]);
    derive::derive(&conn).expect("derives with the copy");
    assert_eq!(
        (
            conn.query_row("SELECT id FROM work", [], |r| r.get::<_, i64>(0))
                .expect("still one work"),
            member_paths(&conn),
        ),
        (work, vec![foo.to_string_lossy().into_owned()]),
        "the work and its member path unchanged"
    );
}

/// O239's parts of v01, split over two directories, are one page sequence in
/// part order, not three copies.
#[test]
fn parts_merge_like_chapters() {
    let a = crate::tests::tempdir("copies-parts-a");
    let b = crate::tests::tempdir("copies-parts-b");
    write_archive(&a.path().join("Foo").join("Foo v01 part1.cbz"), 2);
    write_archive(&b.path().join("Foo").join("Foo v01 part2.cbz"), 3);
    write_archive(&a.path().join("Foo").join("Foo v01 part3.cbz"), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, a.path());
    scanned(&conn, b.path());

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        member_paths(&conn),
        [
            under(a.path(), "Foo v01 part1.cbz"),
            under(b.path(), "Foo v01 part2.cbz"),
            under(a.path(), "Foo v01 part3.cbz"),
        ]
    );
    assert_eq!((report.spares, report.merged), (0, 2), "spares, merged");
}

/// O762: parts named in brackets, `(Part 1)`, `[Part 1]` and `(Part 1 of
/// 2)`, merge into one copy of their volume, as `part1` does, and neither
/// part is kept as a spare. Each volume's two parts are spelled alike in one
/// directory, where path order is part order (O870).
#[test]
fn bracketed_parts_merge_like_chapters() {
    let dir = crate::tests::tempdir("copies-bracketed-parts");
    let files = [
        ("Foo v01 (Part 1).cbz", 2),
        ("Foo v01 (Part 2).cbz", 3),
        ("Foo v02 [Part 1].cbz", 4),
        ("Foo v02 [Part 2].cbz", 5),
        ("Foo v03 (Part 1 of 2).cbz", 6),
        ("Foo v03 (Part 2 of 2).cbz", 7),
    ];
    for (name, pages) in files {
        write_archive(&dir.path().join("Foo").join(name), pages);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        member_paths(&conn),
        files.map(|(name, _)| under(dir.path(), name)),
        "each volume's two parts, in volume and part order"
    );
    assert_eq!((report.spares, report.merged), (0, 3), "spares, merged");
}

/// Root A held v01 when it was paused; B then brings v01b, of more pages.
/// While A's copy is unmeasured the set keeps the copy A's work shows, with
/// the reason it was shown; once both are measured, the pages decide.
#[test]
fn a_frozen_copy_of_unknown_height_keeps_the_shown_copy() {
    let a = crate::tests::tempdir("copies-frozen-a");
    let b = crate::tests::tempdir("copies-frozen-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned(&conn, a.path());
    derive::derive(&conn).expect("derives A's v01");
    conn.execute("UPDATE edition SET shown_by = 'height'", [])
        .expect("an earlier pick's reason");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");
    write_archive(&b.path().join("Foo").join("Foo v01b.cbz"), 5);
    let root_b = scanned(&conn, b.path());

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(
        (names(raw), raw[0].root_id),
        (vec!["Foo/Foo v01.cbz"], root_a.id),
        "A's copy, still shown"
    );
    assert_eq!(spares(&raw[0]), [("Foo/Foo v01b.cbz", How::Name)]);
    assert_eq!(group.shown_by.get("raw"), Some(&ShownBy::Height));
    derive::derive(&conn).expect("derives with A paused");
    assert_eq!(member_paths(&conn), [under(a.path(), "Foo v01.cbz")]);

    measure(&conn, root_a.id, "Foo/Foo v01.cbz", Some(1600));
    measure(&conn, root_b.id, "Foo/Foo v01b.cbz", Some(1600));
    let (groups, _) = picked(&conn);
    let group = only(&groups);
    assert_eq!(
        (
            names(&group.editions["raw"]),
            group.editions["raw"][0].root_id
        ),
        (vec!["Foo/Foo v01b.cbz"], root_b.id),
        "measured, the pick is made again"
    );
    assert_eq!(group.shown_by.get("raw"), Some(&ShownBy::Pages));
}

/// The same files under two directories added in either order: v01 at one
/// `rel_path` under both, of equal pages and unknown height, ties on every
/// step but the digest, and v01b ties on pages. Each order shows one copy
/// and files the others in one order.
#[test]
fn the_pick_does_not_depend_on_walk_order() {
    let x = crate::tests::tempdir("copies-walk-x");
    let y = crate::tests::tempdir("copies-walk-y");
    write_archive(&x.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&y.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&y.path().join("Foo").join("Foo v01b.cbz"), 3);
    let picks = |first: &std::path::Path, second: &std::path::Path| {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        scanned(&conn, first);
        scanned(&conn, second);
        let (groups, _) = picked(&conn);
        let raw = &only(&groups).editions["raw"];
        let digests = |c: &Candidate| c.sha256.clone();
        (
            raw.iter().map(digests).collect::<Vec<_>>(),
            raw[0]
                .spares
                .iter()
                .map(|s| digests(&s.candidate))
                .collect::<Vec<_>>(),
        )
    };

    let (x_first, y_first) = (picks(x.path(), y.path()), picks(y.path(), x.path()));

    assert_eq!(x_first, y_first, "the same member and spares either way");
    assert_eq!(x_first.1.len(), 2, "two spares");
}

/// A, paused, holds v01, its height unknown; B holds v01b of more pages,
/// which the set's work shows with v01 its spare. A work no derive writes,
/// as a refused fold leaves one, holds v01 as its member under the same key,
/// in an edition older than the set's, which the tie-break alone would pick.
/// The set keeps the copy its own work shows: that work holds more of the
/// set, its spare counted.
#[test]
fn a_frozen_set_keeps_the_copy_its_own_work_shows() {
    let a = crate::tests::tempdir("copies-own-work-a");
    let b = crate::tests::tempdir("copies-own-work-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&b.path().join("Foo").join("Foo v01b.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned(&conn, a.path());
    let root_b = scanned(&conn, b.path());
    derive::derive(&conn).expect("derives both");
    assert_eq!(
        member_paths(&conn),
        [under(b.path(), "Foo v01b.cbz")],
        "the fixture: v01b shows"
    );
    let v01 = digest_at(&conn, root_a.id, "Foo/Foo v01.cbz");
    conn.execute_batch(&format!(
        "DELETE FROM page_height WHERE sha256 = '{v01}';
         INSERT INTO work (content_key, slug, title, reading, hub)
              VALUES ('left', 'left', 'Left', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label)
              VALUES ((SELECT min(id) - 1 FROM edition), last_insert_rowid(), 'raw', 'raw');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages)
              VALUES (last_insert_rowid(), 0, '{path}', '{v01}', 3);",
        path = under(a.path(), "Foo v01.cbz"),
    ))
    .expect("a work left holding v01, and v01's height unknown");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(
        (names(raw), raw[0].root_id),
        (vec!["Foo/Foo v01b.cbz"], root_b.id),
        "the copy the set's work shows"
    );
    assert_eq!(
        spares(&raw[0]),
        [("Foo/Foo v01.cbz", How::Name)],
        "the fixture: A's paused copy is in the set"
    );
    assert_eq!(
        group.shown_by.get("raw"),
        Some(&ShownBy::Pages),
        "for the reason that work stores"
    );
}

/// Foo's v01 under A, then Bar's v01 under B, each its work's one copy, so
/// each edition stores it with no reason. A rule then files Bar's v01 under
/// Foo while A is paused and its copy unmeasured: each edition holds as much
/// of the set as the other, and the older, Foo's, keeps its copy shown,
/// though Bar's holds more pages.
#[test]
fn of_two_editions_holding_as_much_the_older_keeps_its_copy() {
    let a = crate::tests::tempdir("copies-older-a");
    let b = crate::tests::tempdir("copies-older-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned(&conn, a.path());
    derive::derive(&conn).expect("derives Foo's v01");
    write_archive(&b.path().join("Bar").join("Bar v01.cbz"), 5);
    scanned(&conn, b.path());
    derive::derive(&conn).expect("derives Bar's v01");
    let bar = b
        .path()
        .join("Bar")
        .join("Bar v01.cbz")
        .to_string_lossy()
        .into_owned();
    let by_age: Vec<String> = conn
        .prepare("SELECT m.path FROM edition e JOIN member m ON m.edition_id = e.id ORDER BY e.id")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the editions' members");
    assert_eq!(
        by_age,
        [under(a.path(), "Foo v01.cbz"), bar],
        "the fixture: Foo's edition is the older"
    );
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Bar/', 'path', 'Foo')",
        [],
    )
    .expect("a rule filing Bar's v01 under Foo");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(
        (names(raw), raw[0].root_id),
        (vec!["Foo/Foo v01.cbz"], root_a.id),
        "the older edition's copy still shows"
    );
    assert_eq!(
        spares(&raw[0]),
        [("Bar/Bar v01.cbz", How::Name)],
        "the fixture: B's copy is in the set"
    );
    assert_eq!(group.shown_by.get("raw"), None, "for the reason it stores");
}

/// Foo's v01 under A, then Bar's v01 as two parts under B, each its
/// work's one copy. A rule files Bar's under Foo while A is paused and its
/// copy unmeasured: Bar's edition holds two of the set's files and Foo's one,
/// so Bar's parts keep showing, though Foo's edition is the older and its
/// v01 holds more pages.
#[test]
fn of_two_editions_the_one_holding_more_of_the_set_keeps_its_copy() {
    let a = crate::tests::tempdir("copies-holds-more-a");
    let b = crate::tests::tempdir("copies-holds-more-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 6);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned(&conn, a.path());
    derive::derive(&conn).expect("derives Foo's v01");
    write_archive(&b.path().join("Bar").join("Bar v01 part1.cbz"), 2);
    write_archive(&b.path().join("Bar").join("Bar v01 part2.cbz"), 2);
    scanned(&conn, b.path());
    derive::derive(&conn).expect("derives Bar's v01");
    let bar = |name: &str| {
        b.path()
            .join("Bar")
            .join(name)
            .to_string_lossy()
            .into_owned()
    };
    let by_age: Vec<String> = conn
        .prepare("SELECT m.path FROM edition e JOIN member m ON m.edition_id = e.id ORDER BY e.id, m.ordinal")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the editions' members");
    assert_eq!(
        by_age,
        [
            under(a.path(), "Foo v01.cbz"),
            bar("Bar v01 part1.cbz"),
            bar("Bar v01 part2.cbz")
        ],
        "the fixture: Foo's edition is the older, Bar's holds both parts"
    );
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Bar/', 'path', 'Foo')",
        [],
    )
    .expect("a rule filing Bar's v01 under Foo");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(
        names(raw),
        ["Bar/Bar v01 part1.cbz", "Bar/Bar v01 part2.cbz"],
        "the copy of the edition holding more of the set still shows"
    );
    assert_eq!(
        spares(&raw[0]),
        [("Foo/Foo v01.cbz", How::Name)],
        "the fixture: A's paused copy is in the set"
    );
}

// --- The admin's pick (copies spec §7) --------------------------------------

/// Pick the copy at `rel_path` under `root_id` as an administrator's route
/// does, keeping every other pick, so a test can leave two in one set.
fn pick_at(conn: &Connection, root_id: i64, rel_path: &str) -> String {
    let digest = digest_at(conn, root_id, rel_path);
    crate::copies::put_pick(conn, &digest, None, &[]).expect("picks");
    digest
}

/// Every stored pick, as its digest and id.
fn picks_stored(conn: &Connection) -> Vec<(String, i64)> {
    crate::copies::picks(conn)
        .expect("reads the picks")
        .into_iter()
        .collect()
}

/// Each stored edition's key and why it shows its copy.
fn shown_by_stored(conn: &Connection) -> Vec<(String, Option<String>)> {
    conn.prepare("SELECT key, shown_by FROM edition ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the editions")
}

/// `Foo v01` (5 pages, 1600 high) and `Foo v01b` (3 pages, 1500 high): v01
/// wins on height, on pages and on name, so only a pick shows v01b.
fn a_copy_that_loses_every_step(label: &str) -> (crate::tests::TempDir, Library, scan::Root) {
    let dir = crate::tests::tempdir(label);
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 5);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scanned(&conn, dir.path());
        derive::derive(&conn).expect("hashes both");
        measure(&conn, root.id, "Foo/Foo v01.cbz", Some(1600));
        measure(&conn, root.id, "Foo/Foo v01b.cbz", Some(1500));
        derive::derive(&conn).expect("derives by height");
        assert_eq!(
            (member_paths(&conn), shown_by_stored(&conn)),
            (
                vec![under(dir.path(), "Foo v01.cbz")],
                vec![("raw".to_owned(), Some("height".to_owned()))]
            ),
            "the fixture: with no pick, v01 shows"
        );
        root
    };
    (dir, library, root)
}

/// Step 1 of §3: the picked copy shows, though it loses every later step, and
/// the edition stores why.
#[test]
fn a_pick_shows_its_copy() {
    let (dir, library, root) = a_copy_that_loses_every_step("copies-pick-shows");
    let conn = library.conn();
    pick_at(&conn, root.id, "Foo/Foo v01b.cbz");

    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(names(raw), ["Foo/Foo v01b.cbz"], "the picked copy");
    assert_eq!(spares(&raw[0]), [("Foo/Foo v01.cbz", How::Name)]);
    assert_eq!(group.shown_by.get("raw"), Some(&ShownBy::Pick));

    derive::derive(&conn).expect("derives");
    assert_eq!(member_paths(&conn), [under(dir.path(), "Foo v01b.cbz")]);
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), Some("pick".to_owned()))]
    );
}

/// Each stored edition's key and the digest it stores as the automatic
/// order's copy.
fn automatic_stored(conn: &Connection) -> Vec<(String, Option<String>)> {
    conn.prepare("SELECT key, automatic FROM edition ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads each edition's automatic copy")
}

/// Beside a pick, the edition keeps the copy §3's order would show without
/// it, which the admin's panel names: none with no pick, as the copy shown is
/// that one; v01 with v01b picked, as v01 wins every step; v01 with v01
/// itself picked; and none once the pick is dropped. A second derive after
/// a pick writes nothing.
#[test]
fn a_pick_keeps_the_copy_the_automatic_order_would_show() {
    let (_dir, library, root) = a_copy_that_loses_every_step("copies-pick-automatic");
    let mut conn = library.conn();
    let v01 = digest_at(&conn, root.id, "Foo/Foo v01.cbz");
    assert_eq!(
        automatic_stored(&conn),
        [("raw".to_owned(), None)],
        "the fixture: no pick"
    );

    let v01b = pick_at(&conn, root.id, "Foo/Foo v01b.cbz");
    let (groups, _) = picked(&conn);
    assert_eq!(
        only(&groups).automatic.get("raw"),
        Some(&v01),
        "picked v01b"
    );
    derive::derive(&conn).expect("derives the pick");
    assert_eq!(
        automatic_stored(&conn),
        [("raw".to_owned(), Some(v01.clone()))],
        "stored, v01b picked"
    );
    let changes = conn.total_changes();
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a second derive after the pick writes nothing"
    );

    crate::copies::put_pick(&conn, &v01, None, std::slice::from_ref(&v01b)).expect("picks v01");
    derive::derive(&conn).expect("derives the pick of v01");
    assert_eq!(
        automatic_stored(&conn),
        [("raw".to_owned(), Some(v01.clone()))],
        "v01 picked"
    );

    assert!(crate::copies::drop_pick(&conn, &v01).expect("drops the pick"));
    derive::derive(&conn).expect("derives with no pick");
    assert_eq!(
        automatic_stored(&conn),
        [("raw".to_owned(), None)],
        "the pick dropped"
    );
}

/// A store whose edition lacks only its automatic copy, as `036_automatic.sql`
/// leaves each edition beside a pick, has it written by the next derive,
/// though nothing else of the edition, its members or its spares differs.
#[test]
fn a_derive_writes_an_automatic_copy_the_store_lacks() {
    let (_dir, library, root) = a_copy_that_loses_every_step("copies-automatic-unwritten");
    let conn = library.conn();
    let v01 = digest_at(&conn, root.id, "Foo/Foo v01.cbz");
    pick_at(&conn, root.id, "Foo/Foo v01b.cbz");
    derive::derive(&conn).expect("derives the pick");
    conn.execute("UPDATE edition SET automatic = NULL", [])
        .expect("unwrites the automatic copy");

    derive::derive(&conn).expect("derives again");

    assert_eq!(automatic_stored(&conn), [("raw".to_owned(), Some(v01))]);
}

/// A store whose copy edition lacks only its `copy_of`, as `035_copy_of.sql`
/// leaves each one, has it written by the next derive, though nothing else of
/// the edition, its members or its spares differs.
#[test]
fn a_derive_writes_a_copy_of_the_store_lacks() {
    let (_dir, library, _root) = three_apart("copies-copy-of-unwritten");
    let conn = library.conn();
    conn.execute("UPDATE edition SET copy_of = NULL WHERE key = 'raw-2'", [])
        .expect("unwrites raw-2's set");

    derive::derive(&conn).expect("derives again");

    assert_eq!(
        copy_of_stored(&conn),
        [
            ("raw".to_owned(), None),
            ("raw-2".to_owned(), Some("raw".to_owned())),
            ("raw-3".to_owned(), Some("raw".to_owned())),
        ]
    );
}

/// The same with each copy an edition: v01c picked takes `raw`, and `raw`
/// keeps v01, the copy the order would show under it; the copy editions keep
/// none.
#[test]
fn a_pick_of_a_copy_apart_keeps_the_copy_the_automatic_order_would_show() {
    let (_dir, library, root) = three_apart("copies-apart-automatic");
    let conn = library.conn();
    let v01 = digest_at(&conn, root.id, "Foo/Foo v01.cbz");
    pick_at(&conn, root.id, "Foo/Foo v01c.cbz");

    derive::derive(&conn).expect("derives the pick");

    assert_eq!(
        automatic_stored(&conn),
        [
            ("raw".to_owned(), Some(v01)),
            ("raw-2".to_owned(), None),
            ("raw-3".to_owned(), None),
        ]
    );
}

/// Three copies: v01 wins every automatic step, then v01b, then v01c. Two
/// picks stand in the set, and the newer shows whichever it names: v01c
/// picked after v01b shows v01c, where the older would show v01b; v01b
/// picked again, now the newer, shows v01b, where the older would show v01c.
#[test]
fn of_two_picks_in_a_set_the_newer_wins() {
    let dir = crate::tests::tempdir("copies-newer-pick");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 5);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v01c.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    derive::derive(&conn).expect("hashes all three");
    let shown = |conn: &Connection| {
        let (groups, _) = picked(conn);
        let group = only(&groups);
        (
            names(&group.editions["raw"])
                .into_iter()
                .map(str::to_string)
                .collect::<Vec<_>>(),
            group.shown_by.get("raw").copied(),
        )
    };
    assert_eq!(
        shown(&conn),
        (vec!["Foo/Foo v01.cbz".to_string()], Some(ShownBy::Pages)),
        "the fixture: with no pick, v01 shows"
    );

    let older = pick_at(&conn, root.id, "Foo/Foo v01b.cbz");
    let newer = pick_at(&conn, root.id, "Foo/Foo v01c.cbz");
    assert_eq!(picks_stored(&conn).len(), 2, "the fixture: two picks stand");
    assert!(
        crate::copies::picks(&conn).expect("reads")[&newer]
            > crate::copies::picks(&conn).expect("reads")[&older],
        "the fixture: v01c's pick is the newer"
    );
    assert_eq!(
        shown(&conn),
        (vec!["Foo/Foo v01c.cbz".to_string()], Some(ShownBy::Pick)),
        "v01c, picked later"
    );

    pick_at(&conn, root.id, "Foo/Foo v01b.cbz");
    assert_eq!(picks_stored(&conn).len(), 2, "the fixture: two picks stand");
    assert_eq!(
        shown(&conn),
        (vec!["Foo/Foo v01b.cbz".to_string()], Some(ShownBy::Pick)),
        "v01b, picked again and now the later"
    );
}

/// A pick is an input as the rules are: a walk that finds the files as they
/// were and the derive after it keep the picked copy, the pick and why.
#[test]
fn a_pick_survives_a_rescan() {
    let (dir, library, root) = a_copy_that_loses_every_step("copies-pick-rescan");
    let conn = library.conn();
    pick_at(&conn, root.id, "Foo/Foo v01b.cbz");
    derive::derive(&conn).expect("derives the pick");
    let picks = picks_stored(&conn);

    scan::scan_root(&conn, &root).expect("walks again");
    derive::derive(&conn).expect("derives again");

    assert_eq!(member_paths(&conn), [under(dir.path(), "Foo v01b.cbz")]);
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), Some("pick".to_owned()))]
    );
    assert_eq!(picks_stored(&conn), picks, "the pick, as it was");
}

/// A pick whose file is gone is ignored and kept: v01 shows alone while
/// v01b is away, and once v01b is back, the same bytes at the same path, its
/// pick shows it again with no admin acting.
#[test]
fn derive_never_deletes_a_pick() {
    let (dir, library, root) = a_copy_that_loses_every_step("copies-pick-kept");
    let conn = library.conn();
    pick_at(&conn, root.id, "Foo/Foo v01b.cbz");
    derive::derive(&conn).expect("derives the pick");
    let picks = picks_stored(&conn);
    let v01b = dir.path().join("Foo").join("Foo v01b.cbz");
    std::fs::remove_file(&v01b).expect("removes v01b");
    scan::scan_root(&conn, &root).expect("walks without v01b");

    derive::derive(&conn).expect("derives without v01b");

    assert_eq!(member_paths(&conn), [under(dir.path(), "Foo v01.cbz")]);
    assert_eq!(picks_stored(&conn), picks, "the pick no copy holds stays");

    write_archive(&v01b, 3);
    scan::scan_root(&conn, &root).expect("walks v01b back");
    derive::derive(&conn).expect("derives with v01b back");

    assert_eq!(member_paths(&conn), [under(dir.path(), "Foo v01b.cbz")]);
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), Some("pick".to_owned()))]
    );
    assert_eq!(picks_stored(&conn), picks);
}

/// A pick names bytes, not a path: v01b's file rewritten with a page more is
/// another file, so the automatic order shows v01 again, and the pick of the
/// old bytes stays stored.
#[test]
fn a_pick_stops_applying_when_its_file_is_replaced() {
    let (dir, library, root) = a_copy_that_loses_every_step("copies-pick-replaced");
    let conn = library.conn();
    let old = pick_at(&conn, root.id, "Foo/Foo v01b.cbz");
    derive::derive(&conn).expect("derives the pick");
    assert_eq!(
        member_paths(&conn),
        [under(dir.path(), "Foo v01b.cbz")],
        "the fixture: the pick shows v01b"
    );
    let picks = picks_stored(&conn);
    write_archive(&dir.path().join("Foo").join("Foo v01b.cbz"), 4);
    scan::scan_root(&conn, &root).expect("walks the new v01b");

    derive::derive(&conn).expect("derives the new v01b");

    assert_ne!(
        digest_at(&conn, root.id, "Foo/Foo v01b.cbz"),
        old,
        "the fixture: new bytes at v01b's path"
    );
    assert_eq!(member_paths(&conn), [under(dir.path(), "Foo v01.cbz")]);
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), Some("pages".to_owned()))],
        "the automatic order, by pages (the new v01b is unmeasured)"
    );
    assert_eq!(picks_stored(&conn), picks, "the row stays");
}

/// A pick reads no height, so it applies while a copy of its set is paused
/// and unmeasured: A's v01 is paused before it is measured and B brings v01b,
/// so the set would keep v01 shown (O320) until A's copy is measured; a pick
/// of v01b shows it at once.
#[test]
fn a_pick_applies_while_a_copy_is_paused_and_unmeasured() {
    let a = crate::tests::tempdir("copies-pick-paused-a");
    let b = crate::tests::tempdir("copies-pick-paused-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned(&conn, a.path());
    derive::derive(&conn).expect("derives A's v01");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");
    write_archive(&b.path().join("Foo").join("Foo v01b.cbz"), 5);
    let root_b = scanned(&conn, b.path());
    derive::derive(&conn).expect("derives with A paused");
    assert_eq!(
        member_paths(&conn),
        [under(a.path(), "Foo v01.cbz")],
        "the fixture: the paused set keeps v01"
    );

    pick_at(&conn, root_b.id, "Foo/Foo v01b.cbz");
    let (groups, _) = picked(&conn);

    let group = only(&groups);
    let raw = &group.editions["raw"];
    assert_eq!(
        (names(raw), raw[0].root_id),
        (vec!["Foo/Foo v01b.cbz"], root_b.id),
        "B's copy, picked"
    );
    assert_eq!(group.shown_by.get("raw"), Some(&ShownBy::Pick));
}

/// Beside a pick while a copy is paused and unmeasured, Use the automatic
/// pick would keep the copy the work shows (O320), the picked v01b, as the
/// next case shows: the edition keeps that as its automatic copy from the
/// pick's own derive, and a second derive writes nothing. Read from the
/// copy the stored edition shows, it would be v01 and then v01b.
#[test]
fn beside_a_pick_while_a_copy_is_paused_the_automatic_copy_holds_still() {
    let a = crate::tests::tempdir("copies-pick-paused-automatic-a");
    let b = crate::tests::tempdir("copies-pick-paused-automatic-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root_a = scanned(&conn, a.path());
    derive::derive(&conn).expect("derives A's v01");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");
    write_archive(&b.path().join("Foo").join("Foo v01b.cbz"), 5);
    let root_b = scanned(&conn, b.path());
    derive::derive(&conn).expect("derives with A paused");
    let v01b = pick_at(&conn, root_b.id, "Foo/Foo v01b.cbz");
    derive::derive(&conn).expect("derives the pick");
    let first = automatic_stored(&conn);

    let changes = conn.total_changes();
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");

    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a second derive after the pick writes nothing"
    );
    assert_eq!(
        automatic_stored(&conn),
        first,
        "the same automatic copy both times"
    );
    assert_eq!(
        first,
        [("raw".to_owned(), Some(v01b))],
        "the copy the hold keeps: the one the pick shows"
    );
}

/// Once the pick is undone, no pick applies, and while A's v01 is still
/// paused and unmeasured the set keeps the copy it shows, v01b (O320). It
/// stores no reason: the pick's is gone, and the steps below it wait on A's
/// copy. A stored `pick` would offer an undo that no pick answers.
#[test]
fn an_undone_pick_while_a_copy_is_paused_stores_no_pick() {
    let a = crate::tests::tempdir("copies-unpick-paused-a");
    let b = crate::tests::tempdir("copies-unpick-paused-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned(&conn, a.path());
    derive::derive(&conn).expect("derives A's v01");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");
    write_archive(&b.path().join("Foo").join("Foo v01b.cbz"), 5);
    let root_b = scanned(&conn, b.path());
    derive::derive(&conn).expect("derives with A paused");
    let v01b = pick_at(&conn, root_b.id, "Foo/Foo v01b.cbz");
    derive::derive(&conn).expect("derives the pick");
    assert_eq!(
        (member_paths(&conn), shown_by_stored(&conn)),
        (
            vec![under(b.path(), "Foo v01b.cbz")],
            vec![("raw".to_owned(), Some("pick".to_owned()))]
        ),
        "the fixture: the pick shows v01b"
    );

    assert_eq!(
        crate::copies::drop_pick(&conn, &v01b),
        Ok(true),
        "undoes the pick"
    );
    derive::derive(&conn).expect("derives with no pick");

    assert_eq!(picks_stored(&conn), [], "the fixture: no pick");
    assert_eq!(
        (member_paths(&conn), shown_by_stored(&conn)),
        (
            vec![under(b.path(), "Foo v01b.cbz")],
            vec![("raw".to_owned(), None)]
        ),
        "the paused set keeps v01b, by no step"
    );
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), None)],
        "a later derive stores no pick either"
    );
}

/// Copies spec §2: two files of one range and key are copies of one book,
/// one shown and the other its spare, as two files of one volume are; the
/// range stays apart from volume 1, whose one file has no spare. Stitched,
/// the range would show both files' pages.
#[test]
fn two_files_of_one_range_and_key_are_copies() {
    let dir = crate::tests::tempdir("copies-range");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    write_archive(&dir.path().join("Foo").join("Foo v01-03.cbz"), 9);
    write_archive(&dir.path().join("Foo").join("Foo v01-03 (alt).cbz"), 7);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());

    let (groups, report) = picked(&conn);

    assert_eq!(groups.len(), 2, "volume 1 and the range");
    let by_end = |through: Option<f64>| {
        groups
            .values()
            .find(|group| group.through == through)
            .unwrap_or_else(|| panic!("a group through {through:?}"))
    };
    let (volume, range) = (by_end(None), by_end(Some(3.0)));
    assert_eq!(names(&volume.editions["raw"]), ["Foo/Foo v01.cbz"]);
    assert!(
        volume.editions["raw"][0].spares.is_empty(),
        "volume 1 has no spare"
    );
    let raw = &range.editions["raw"];
    assert_eq!(names(raw), ["Foo/Foo v01-03.cbz"], "the copy of more pages");
    assert_eq!(spares(&raw[0]), [("Foo/Foo v01-03 (alt).cbz", How::Name)]);
    assert_eq!(range.shown_by.get("raw"), Some(&ShownBy::Pages));
    assert_eq!((report.spares, report.merged), (1, 0), "spares, merged");
}

/// Each edition's key with its members' paths, in member order, by work and
/// key.
fn editions(conn: &Connection) -> Vec<(String, Vec<String>)> {
    let rows: Vec<(String, String)> = conn
        .prepare(
            "SELECT e.key, m.path FROM edition e JOIN member m ON m.edition_id = e.id
              ORDER BY e.work_id, e.key, m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the editions");
    let mut by_key: Vec<(String, Vec<String>)> = Vec::new();
    for (key, path) in rows {
        match by_key.last_mut() {
            Some((held, paths)) if *held == key => paths.push(path),
            _ => by_key.push((key, vec![path])),
        }
    }
    by_key
}

/// Every spare row's edition key and path, in pick order.
fn spare_paths(conn: &Connection) -> Vec<(String, String)> {
    conn.prepare(
        "SELECT e.key, s.path FROM spare s JOIN edition e ON e.id = s.edition_id
          ORDER BY e.work_id, e.key, s.ordinal",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect()
    })
    .expect("reads the spares")
}

/// `key` holding the one file `path`, as [`editions`] reads it.
fn holding(key: &str, path: &str) -> (String, Vec<String>) {
    (key.to_owned(), vec![path.to_owned()])
}

/// The library directory `root` was added in.
fn library_of(root: &scan::Root) -> i64 {
    *root.libraries.first().expect("a directory is in a library")
}

/// Each edition's key and the key its copy edition's set keeps, by key.
fn copy_of_stored(conn: &Connection) -> Vec<(String, Option<String>)> {
    conn.prepare("SELECT key, copy_of FROM edition ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads each edition's set")
}

/// Turn showing each copy as an edition on for the library of `root`.
fn each_copy_apart(conn: &Connection, root: &scan::Root, on: bool) {
    crate::libraries::set_each_copy_an_edition(conn, library_of(root), on)
        .expect("switches the library");
}

/// `Foo/<name>` under `dir`, of `pages` pages each.
fn foo(dir: &std::path::Path, files: &[(&str, usize)]) {
    for (name, pages) in files {
        write_archive(&dir.join("Foo").join(name), *pages);
    }
}

/// v01, v01b and v01c under one directory, of 5, 4 and 3 pages so the pages
/// order them, with the directory's library showing each copy apart, derived.
fn three_apart(label: &str) -> (crate::tests::TempDir, Library, scan::Root) {
    let dir = crate::tests::tempdir(label);
    foo(
        dir.path(),
        &[("Foo v01.cbz", 5), ("Foo v01b.cbz", 4), ("Foo v01c.cbz", 3)],
    );
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scanned(&conn, dir.path());
        each_copy_apart(&conn, &root, true);
        let report = derive::derive(&conn).expect("derives");
        assert_eq!(
            (editions(&conn), report.copy_editions),
            (
                vec![
                    holding("raw", &under(dir.path(), "Foo v01.cbz")),
                    holding("raw-2", &under(dir.path(), "Foo v01b.cbz")),
                    holding("raw-3", &under(dir.path(), "Foo v01c.cbz")),
                ],
                2
            ),
            "the fixture: each copy its own edition, keyed in pick order"
        );
        root
    };
    (dir, library, root)
}

/// `one` and `two` stored as a pair at the bar, every page of the one paired
/// with the same page of the other, as the match pass stores one.
fn paired_at_the_bar(conn: &Connection, one: &str, two: &str, pages: u32) {
    let scored = crate::matches::NewPair {
        sha_a: one.to_owned(),
        sha_b: two.to_owned(),
        v: crate::matches::BAR,
        long_paired: pages,
        a_slots: pages,
        b_slots: pages,
        a_pages: pages,
        b_pages: pages,
        floor: Some(0.5),
        runs: vec![(
            taiyaku_core::PageRange::new(0, pages - 1),
            taiyaku_core::PageRange::new(0, pages - 1),
        )],
    };
    crate::matches::store(conn, &[scored], one, 1, 1).expect("stores the pair");
}

/// Three copies of one size, which the name orders, under a library showing
/// each apart: `raw`, `raw-2` and `raw-3`, each one member and no spare.
/// Each is an edition like any other, so their pairs at the bar give the
/// solver's alignments, as names already together do; and a second
/// derive writes nothing.
#[test]
fn the_switch_makes_each_copy_an_edition() {
    let dir = crate::tests::tempdir("copies-switch");
    foo(
        dir.path(),
        &[("Foo v01.cbz", 3), ("Foo v01b.cbz", 3), ("Foo v01c.cbz", 3)],
    );
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = scanned(&conn, dir.path());
    each_copy_apart(&conn, &root, true);
    derive::derive(&conn).expect("hashes the copies");
    let [v01, v01b, v01c] =
        ["Foo/Foo v01.cbz", "Foo/Foo v01b.cbz", "Foo/Foo v01c.cbz"].map(|file| {
            let digest = digest_at(&conn, root.id, file);
            conn.execute(
                "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
                 VALUES (?1, 1, 'whole', 3, x'00')",
                [&digest],
            )
            .expect("reads it whole");
            digest
        });
    for (one, two) in [(&v01, &v01b), (&v01, &v01c), (&v01b, &v01c)] {
        paired_at_the_bar(&conn, one, two, 3);
    }

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw-2", &under(dir.path(), "Foo v01b.cbz")),
            holding("raw-3", &under(dir.path(), "Foo v01c.cbz")),
        ]
    );
    assert_eq!(spare_paths(&conn), [], "no copy is a spare");
    assert_eq!(
        copy_of_stored(&conn),
        [
            ("raw".to_owned(), None),
            ("raw-2".to_owned(), Some("raw".to_owned())),
            ("raw-3".to_owned(), Some("raw".to_owned())),
        ],
        "each copy edition names the key its set's best keeps"
    );
    assert_eq!(
        (report.copy_editions, report.spares, report.merged),
        (2, 0, 0),
        "copy editions, spares, merged"
    );
    let aligned: Vec<(String, String, String)> = conn
        .prepare("SELECT from_key, to_key, by FROM alignment ORDER BY from_key, to_key")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the alignments");
    let solver = |from: &str, to: &str| (from.to_owned(), to.to_owned(), "solver".to_owned());
    assert_eq!(
        aligned,
        [
            solver("raw", "raw-2"),
            solver("raw", "raw-3"),
            solver("raw-2", "raw-3")
        ]
    );

    let changes = conn.total_changes();
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a second derive commits nothing"
    );
}

/// A rule keys v01b `raw-2`, so the group holds that key: v01c, the second
/// copy of `raw`, takes `raw-3`, and v01b stays where its rule put it.
#[test]
fn a_key_the_work_holds_is_skipped() {
    let dir = crate::tests::tempdir("copies-key-held");
    foo(
        dir.path(),
        &[("Foo v01.cbz", 5), ("Foo v01b.cbz", 3), ("Foo v01c.cbz", 4)],
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'regex', 'v01b', 'path', 'raw-2')",
        [],
    )
    .expect("a rule keying v01b raw-2");
    each_copy_apart(&conn, &root, true);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw-2", &under(dir.path(), "Foo v01b.cbz")),
            holding("raw-3", &under(dir.path(), "Foo v01c.cbz")),
        ]
    );
    assert_eq!(report.copy_editions, 1, "{report:?}");
}

/// v01b, `raw-2`, is deleted: its edition stands on the work, its file
/// gone, so v01c keeps `raw-3` rather than taking the key whose readers'
/// rows wait for v01b to come back.
#[test]
fn a_key_a_gone_copy_held_is_skipped() {
    let (dir, library, root) = three_apart("copies-key-gone");
    let conn = library.conn();
    std::fs::remove_file(dir.path().join("Foo").join("Foo v01b.cbz")).expect("deletes v01b");
    scan::scan_root(&conn, &root).expect("walks again");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw-2", &under(dir.path(), "Foo v01b.cbz")),
            holding("raw-3", &under(dir.path(), "Foo v01c.cbz")),
        ]
    );
    assert_eq!(
        (report.copy_editions, report.retired_editions),
        (1, 0),
        "{report:?}"
    );
}

/// A copy that was `raw-2` of another volume takes a number of its own here,
/// though it is filed ahead of this volume's `raw-2`: that copy keeps its
/// number, and once it is gone its readers' rows wait on it.
#[test]
fn a_copy_from_another_volume_takes_no_number_held_here() {
    for gone in [false, true] {
        let dir = crate::tests::tempdir(&format!("copies-key-arrival-{gone}"));
        let v01 = [("Foo v01.cbz", 6), ("Foo v01b.cbz", 4)];
        let v02 = [("Foo v02.cbz", 9), ("Foo v02b.cbz", 5)];
        foo(dir.path(), &[v01, v02].concat());
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned(&conn, dir.path());
        each_copy_apart(&conn, &root, true);
        derive::derive(&conn).expect("derives");
        let held = |key: &str, name: &str| holding(key, &under(dir.path(), name));
        let v01 = [held("raw", "Foo v01.cbz"), held("raw-2", "Foo v01b.cbz")];
        let v02 = [held("raw", "Foo v02.cbz"), held("raw-2", "Foo v02b.cbz")];
        let both = [v01.clone(), v02.clone()].concat();
        assert_eq!(editions(&conn), both, "the fixture");

        let at = dir.path().join("Foo");
        if gone {
            std::fs::remove_file(at.join("Foo v01b.cbz")).expect("deletes v01b");
        }
        std::fs::rename(at.join("Foo v02b.cbz"), at.join("Foo v01c.cbz")).expect("renames v02b");
        scan::scan_root(&conn, &root).expect("walks again");
        derive::derive(&conn).expect("derives");

        let arrived = [held("raw-3", "Foo v01c.cbz")];
        assert_eq!(
            editions(&conn),
            [&v01[..], &arrived, &v02].concat(),
            "gone {gone}"
        );
    }
}

/// v01b, `raw-2`, is renamed v01d: `raw-2` still holds its bytes, so v01d
/// keeps that key and v01c `raw-3`, where reading the edition by a file's
/// bytes and path at once would key v01d anew beside a stale `raw-2`.
#[test]
fn a_copy_apart_whose_file_is_renamed_keeps_its_key() {
    let (dir, library, root) = three_apart("copies-key-renamed");
    let conn = library.conn();
    std::fs::rename(
        dir.path().join("Foo").join("Foo v01b.cbz"),
        dir.path().join("Foo").join("Foo v01d.cbz"),
    )
    .expect("renames v01b");
    scan::scan_root(&conn, &root).expect("walks again");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw-2", &under(dir.path(), "Foo v01d.cbz")),
            holding("raw-3", &under(dir.path(), "Foo v01c.cbz")),
        ]
    );
}

/// The keys a set's copies hold are found by the bytes of its files or by
/// their paths, whichever still match: with v01b gone and its `raw-2` waiting,
/// v01c keeps `raw-3` when both files left are renamed, or both replaced in
/// place by other bytes, where no key found would give it `raw-2`.
#[test]
fn a_set_renamed_or_replaced_whole_keeps_its_keys() {
    for renamed in [true, false] {
        let (dir, library, root) = three_apart(&format!("copies-key-whole-set-{renamed}"));
        let conn = library.conn();
        let at = |name: &str| dir.path().join("Foo").join(name);
        std::fs::remove_file(at("Foo v01b.cbz")).expect("deletes v01b");
        let [shown, apart] = if renamed {
            [
                ("Foo v01.cbz", "Foo v01e.cbz"),
                ("Foo v01c.cbz", "Foo v01f.cbz"),
            ]
            .map(|(old, new)| {
                std::fs::rename(at(old), at(new)).unwrap_or_else(|e| panic!("renames {old}: {e}"));
                new
            })
        } else {
            [("Foo v01.cbz", 5), ("Foo v01c.cbz", 3)].map(|(name, pages)| {
                write_archive_labelled(&at(name), pages, "jpg", "other bytes");
                name
            })
        };
        scan::scan_root(&conn, &root).expect("walks again");

        derive::derive(&conn).expect("derives");

        assert_eq!(
            editions(&conn),
            [
                holding("raw", &under(dir.path(), shown)),
                holding("raw-2", &under(dir.path(), "Foo v01b.cbz")),
                holding("raw-3", &under(dir.path(), apart)),
            ],
            "renamed: {renamed}"
        );
    }
}

/// Manga at `<dir>` and Kids at `<dir>/kids`, each a library of its own
/// with its switch as given, holding `manga` and `kids` under `Foo`, both
/// walked and derived. Manga reaches both; Kids only its own.
fn nested(
    label: &str,
    manga: &[(&str, usize)],
    kids: &[(&str, usize)],
    kids_apart: bool,
) -> (crate::tests::TempDir, Library, scan::Root, scan::Root) {
    let dir = crate::tests::tempdir(label);
    let inner = dir.path().join("kids");
    foo(dir.path(), manga);
    foo(&inner, kids);
    let library = Library::open_in_memory().expect("open");
    let (outer, inner) = {
        let conn = library.conn();
        let outer = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Manga"))
            .expect("adds Manga");
        let inner =
            scan::add_root_in(&conn, &inner, scan::InLibrary::Named("Kids")).expect("adds Kids");
        scan::scan_root(&conn, &outer).expect("walks Manga");
        scan::scan_root(&conn, &inner).expect("walks Kids");
        each_copy_apart(&conn, &inner, kids_apart);
        (outer, inner)
    };
    (dir, library, outer, inner)
}

/// Spec §5's nested libraries, the best in `/Manga/Foo`: Kids reaches its
/// own copy and not the best, so that copy is `raw-2`, a member under Kids'
/// directory, and no file is a spare a removal could strand (`scan`'s
/// `hand_back` moves members). With Manga's directory removed, v01b alone
/// is left: it shows under `raw`, and `raw-2`, holding it too, goes.
#[test]
fn a_copy_a_library_reaches_without_the_best_is_its_own_edition() {
    let (dir, library, outer, inner) = nested(
        "copies-nested-kids-apart",
        &[("Foo v01.cbz", 5)],
        &[("Foo v01b.cbz", 3)],
        false,
    );
    let conn = library.conn();
    let kids = dir.path().join("kids");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw-2", &under(&kids, "Foo v01b.cbz")),
        ]
    );
    assert_eq!(spare_paths(&conn), [], "no copy is a spare");
    assert_eq!(report.copy_editions, 1, "{report:?}");
    let root_of_v01b: Option<i64> = conn
        .query_row(
            "SELECT root_id FROM member WHERE path = ?1",
            [under(&kids, "Foo v01b.cbz")],
            |r| r.get(0),
        )
        .expect("v01b is a member");
    assert_eq!(root_of_v01b, Some(inner.id), "under Kids' directory");

    let (_, after) = scan::remove_root(&conn, outer.id).expect("removes Manga's directory");

    assert_eq!(
        editions(&conn),
        [holding("raw", &under(&kids, "Foo v01b.cbz"))],
        "v01b shows once: {after:?}"
    );
    assert_eq!(spare_paths(&conn), [], "no spare is left: {after:?}");
}

/// Spec §5's nested libraries, the best in Kids: only Manga reaches the
/// `/Manga/Foo` copy, and Manga reaches the best, so it is a spare. Kids
/// shows each copy apart, which asks nothing of a copy it does not reach.
#[test]
fn a_copy_only_a_library_reaching_the_best_reaches_is_a_spare() {
    let (dir, library, _, _) = nested(
        "copies-nested-manga-spare",
        &[("Foo v01.cbz", 3)],
        &[("Foo v01b.cbz", 5)],
        true,
    );
    let conn = library.conn();
    let kids = dir.path().join("kids");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [holding("raw", &under(&kids, "Foo v01b.cbz"))]
    );
    assert_eq!(
        spare_paths(&conn),
        [("raw".to_owned(), under(dir.path(), "Foo v01.cbz"))]
    );
    assert_eq!(
        (report.copy_editions, report.spares),
        (0, 1),
        "copy editions, spares"
    );
}

/// O239's parts of v01 split over two libraries, each showing each copy
/// apart: one copy of three parts, so one edition in part order, which each
/// library holds part of and is narrowed to as before.
#[test]
fn chapter_files_split_across_libraries_still_merge() {
    let a = crate::tests::tempdir("copies-parts-apart-a");
    let b = crate::tests::tempdir("copies-parts-apart-b");
    write_archive(&a.path().join("Foo").join("Foo v01 part1.cbz"), 2);
    write_archive(&b.path().join("Foo").join("Foo v01 part2.cbz"), 3);
    write_archive(&a.path().join("Foo").join("Foo v01 part3.cbz"), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let manga = scanned_in(&conn, a.path(), "Manga");
    let kids = scanned_in(&conn, b.path(), "Kids");
    each_copy_apart(&conn, &manga, true);
    each_copy_apart(&conn, &kids, true);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [(
            "raw".to_owned(),
            vec![
                under(a.path(), "Foo v01 part1.cbz"),
                under(b.path(), "Foo v01 part2.cbz"),
                under(a.path(), "Foo v01 part3.cbz"),
            ]
        )]
    );
    assert_eq!(
        (report.copy_editions, report.spares, report.merged),
        (0, 0, 2),
        "copy editions, spares, merged"
    );
    let split = crate::libraries::split_editions(&conn).expect("lists the split editions");
    let mut shares: Vec<(String, usize, i64)> = split
        .iter()
        .flat_map(|edition| &edition.libraries)
        .map(|share| (share.name.clone(), share.members, share.pages))
        .collect();
    shares.sort();
    let mut expected = vec![
        (library_name(&conn, &manga), 2, 6),
        (library_name(&conn, &kids), 1, 3),
    ];
    expected.sort();
    assert_eq!(
        (split.len(), shares),
        (1, expected),
        "each library is narrowed to its parts: members, pages"
    );
}

/// The name of the library `root` was added in.
fn library_name(conn: &Connection, root: &scan::Root) -> String {
    crate::libraries::name_of(conn, library_of(root))
        .expect("reads the name")
        .expect("the library")
}

/// Review Focus 1: switched off again, v01b and v01c are v01's spares, and
/// `raw-2` and `raw-3`, which would serve them, are retired; a reader's
/// position on `raw-2` waits on the work under its key.
#[test]
fn switching_off_turns_the_editions_back_into_spares() {
    let (dir, library, root) = three_apart("copies-switch-off");
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("one work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw-2', 2, '2026-11-23 00:00:00')",
        [work],
    )
    .expect("a position on raw-2");
    each_copy_apart(&conn, &root, false);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [holding("raw", &under(dir.path(), "Foo v01.cbz"))],
        "no copy edition stands"
    );
    assert_eq!(
        spare_paths(&conn),
        [
            ("raw".to_owned(), under(dir.path(), "Foo v01b.cbz")),
            ("raw".to_owned(), under(dir.path(), "Foo v01c.cbz")),
        ]
    );
    assert_eq!(
        (report.copy_editions, report.retired_editions),
        (0, 2),
        "{report:?}"
    );
    let waiting: Vec<(String, u32)> = conn
        .prepare("SELECT edition, slot FROM progress WHERE work_id = ?1")
        .and_then(|mut stmt| {
            stmt.query_map([work], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the positions");
    assert_eq!(
        waiting,
        [("raw-2".to_owned(), 2)],
        "the position waits on raw-2"
    );
}

/// Review Focus 1: Manga holds v01, the best; Kids, showing each copy apart,
/// holds v01b and v01c, so they are `raw-2` and `raw-3`. A pick of v01c
/// shows it under `raw`, v01 its spare (only Manga reaches v01, and Manga
/// reaches v01c), v01b still apart under `raw-2`; `raw-3`, holding v01c
/// shown under `raw`, is retired rather than show it twice.
#[test]
fn a_pick_that_renumbers_keys_leaves_no_old_key_standing() {
    let (dir, library, _, inner) = nested(
        "copies-pick-renumbers",
        &[("Foo v01.cbz", 8)],
        &[("Foo v01b.cbz", 6), ("Foo v01c.cbz", 4)],
        true,
    );
    let conn = library.conn();
    let kids = dir.path().join("kids");
    derive::derive(&conn).expect("derives");
    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw-2", &under(&kids, "Foo v01b.cbz")),
            holding("raw-3", &under(&kids, "Foo v01c.cbz")),
        ],
        "the fixture: Kids' copies apart, in pick order"
    );
    crate::copies::put_pick(
        &conn,
        &digest_at(&conn, inner.id, "Foo/Foo v01c.cbz"),
        None,
        &[],
    )
    .expect("picks v01c");

    let report = derive::derive(&conn).expect("derives the pick");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(&kids, "Foo v01c.cbz")),
            holding("raw-2", &under(&kids, "Foo v01b.cbz")),
        ]
    );
    assert_eq!(
        spare_paths(&conn),
        [("raw".to_owned(), under(dir.path(), "Foo v01.cbz"))]
    );
    assert_eq!(
        (report.copy_editions, report.retired_editions),
        (1, 1),
        "{report:?}"
    );
}

/// Spec §5: a reader on `raw-3`, at v01c's page 2, keeps that slot once a
/// pick of v01c shows it under `raw` and `raw-3` goes to v01, the copy it
/// put aside; v01b keeps `raw-2`. The anchor is not rewritten. With the pick
/// undone the place is on v01c again.
#[test]
fn a_position_on_a_renumbered_key_keeps_its_slot() {
    let (dir, library, root) = three_apart("copies-renumbered-slot");
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("one work");
    let v01c = digest_at(&conn, root.id, "Foo/Foo v01c.cbz");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated, at_sha256, at_nth, at_page)
         VALUES (1, ?1, 'raw-3', 2, '2026-11-23 00:00:00', ?2, 0, 2)",
        rusqlite::params![work, v01c],
    )
    .expect("a position on raw-3, at v01c's page 2");
    crate::copies::put_pick(&conn, &v01c, None, &[]).expect("picks v01c");

    derive::derive(&conn).expect("derives the pick");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01c.cbz")),
            holding("raw-2", &under(dir.path(), "Foo v01b.cbz")),
            holding("raw-3", &under(dir.path(), "Foo v01.cbz")),
        ],
        "the fixture: the pick swaps v01c and v01, and v01b keeps its key"
    );
    let read: Vec<(String, u32)> = crate::state::progress(&conn, work, 1)
        .expect("reads the position")
        .into_iter()
        .map(|position| (position.edition, position.slot))
        .collect();
    assert_eq!(
        read,
        [("raw-3".to_owned(), 2)],
        "the position keeps its slot"
    );
    let anchor: (String, i64) = conn
        .query_row(
            "SELECT at_sha256, at_page FROM progress WHERE work_id = ?1",
            [work],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads the anchor");
    assert_eq!(anchor, (v01c.clone(), 2), "the anchor is not rewritten");

    conn.execute("DELETE FROM copy_pick", [])
        .expect("undoes the pick");
    derive::derive(&conn).expect("derives without the pick");
    assert_eq!(
        editions(&conn)[2],
        holding("raw-3", &under(dir.path(), "Foo v01c.cbz")),
        "the fixture: v01c has its key back"
    );
    let undone: (String, i64, String) = conn
        .query_row(
            "SELECT edition, slot, at_sha256 FROM progress WHERE work_id = ?1",
            [work],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("reads the place");
    assert_eq!(undone, ("raw-3".to_owned(), 2, v01c), "the pick undone");
}

/// Ruling on sticky keys: v01, `raw`, is deleted, so v01b shows under `raw`;
/// v01c keeps `raw-3`, with the page flags set on it, and `raw-2`, holding
/// v01b shown under `raw`, is retired, counted.
#[test]
fn deleting_the_shown_copy_leaves_the_other_copies_keys() {
    let (dir, library, root) = three_apart("copies-shown-deleted-keys");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'credit', 2 FROM edition;",
    )
    .expect("flags on each edition's copy");
    std::fs::remove_file(dir.path().join("Foo").join("Foo v01.cbz")).expect("deletes v01");
    scan::scan_root(&conn, &root).expect("walks again");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01b.cbz")),
            holding("raw-3", &under(dir.path(), "Foo v01c.cbz")),
        ]
    );
    let flags: Vec<(String, i64)> = conn
        .prepare(
            "SELECT f.kind, f.page FROM page_flag f JOIN edition e ON e.id = f.edition_id
              WHERE e.key = 'raw-3' ORDER BY f.kind, f.page",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads raw-3's flags");
    assert_eq!(
        flags,
        [("credit".to_owned(), 2), ("spread".to_owned(), 1)],
        "raw-3's flags stand"
    );
    assert_eq!(
        (report.copy_editions, report.retired_editions),
        (1, 1),
        "{report:?}"
    );
}

/// Ruling F2 for a renumbered key: a pick of v01b shows it under `raw` and
/// v01 under `raw-2`, so each drops the flags it held on its old copy's
/// pages, counted; `raw-3` shows v01c still and keeps its own.
#[test]
fn a_renumbered_key_drops_the_old_copys_page_flags() {
    let (_dir, library, root) = three_apart("copies-renumbered-flags");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'credit', 2 FROM edition;",
    )
    .expect("flags on each edition's copy");
    crate::copies::put_pick(
        &conn,
        &digest_at(&conn, root.id, "Foo/Foo v01b.cbz"),
        None,
        &[],
    )
    .expect("picks v01b");

    let report = derive::derive(&conn).expect("derives the pick");

    let flags: Vec<(String, String, i64)> = conn
        .prepare(
            "SELECT e.key, f.kind, f.page FROM page_flag f JOIN edition e ON e.id = f.edition_id
              ORDER BY e.key, f.kind, f.page",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the flags");
    assert_eq!(
        flags,
        [
            ("raw-3".to_owned(), "credit".to_owned(), 2),
            ("raw-3".to_owned(), "spread".to_owned(), 1),
        ],
        "only raw-3 keeps its flags"
    );
    assert_eq!(report.dropped_page_flags, 4, "{report:?}");
}

/// A file at `path` holding `digest`, as a walk answers it, with no spare.
fn a_file(digest: &str, path: &str) -> Candidate {
    Candidate {
        path: path.to_owned(),
        rel_path: path.trim_start_matches('/').to_owned(),
        root_id: 1,
        sha256: digest.to_owned(),
        pages: 3,
        format: taiyaku_read::Format::Zip,
        chapter: None,
        place: None,
        layout: None,
        part: None,
        title: None,
        kind: None,
        language: None,
        copies: Vec::new(),
        spares: Vec::new(),
        frozen: false,
        held_by_rule: false,
        series_rule: None,
        volume_hint: None,
        joined_by: None,
        beside: false,
    }
}

/// Copies spec §6: whether `raw` shows another copy than the one it last
/// wrote, its members `held` and spares `spared` as stored. A member and its
/// byte-identical spare trading places, new bytes at the member's path, or a
/// file `raw` did not hold where a gone member was, is no change; a member
/// now shown under `en`, or a spare now shown, is one.
#[test]
fn a_shown_copy_changes_when_a_member_shows_elsewhere_or_a_spare_shows() {
    let group = |editions: Vec<(&str, Vec<Candidate>)>| Group {
        series: Some("Foo".to_owned()),
        volume: Some(1.0),
        through: None,
        issue: None,
        reading_place: None,
        no_volume: false,
        entry: false,
        between: None,
        entry_address: None,
        editions: editions
            .into_iter()
            .map(|(key, files)| (key.to_owned(), files))
            .collect(),
        shown_by: BTreeMap::new(),
        copy_of: BTreeMap::new(),
        automatic: BTreeMap::new(),
        hub_hint: None,
    };
    let beside = |mut file: Candidate, spare: Candidate| {
        file.spares.push(super::Spare {
            candidate: spare,
            how: How::Bytes,
            pair: None,
            unless_home: None,
            pages_before: 0,
            copy_chapter: None,
            behind: false,
        });
        file
    };
    type Stored<'a> = &'a [(&'a str, &'a str)];
    let (one, two) = (("d-1", "/l/a.cbz"), ("d-2", "/l/b.cbz"));
    let cases: [(&str, Group, Stored<'_>, Stored<'_>, bool); 5] = [
        (
            "a member and its byte-identical spare trade places",
            group(vec![(
                "raw",
                vec![beside(a_file("d-1", "/l/b.cbz"), a_file("d-1", "/l/a.cbz"))],
            )]),
            &[one],
            &[("d-1", "/l/b.cbz")],
            false,
        ),
        (
            "new bytes at the member's path",
            group(vec![("raw", vec![a_file("d-2", "/l/a.cbz")])]),
            &[one],
            &[],
            false,
        ),
        (
            "a file raw did not hold where a gone member was",
            group(vec![("raw", vec![a_file("d-2", "/l/b.cbz")])]),
            &[one],
            &[],
            false,
        ),
        (
            "a member now shown under en",
            group(vec![
                ("raw", vec![a_file("d-2", "/l/b.cbz")]),
                ("en", vec![a_file("d-1", "/l/a.cbz")]),
            ]),
            &[one],
            &[],
            true,
        ),
        (
            "a spare now shown",
            group(vec![("raw", vec![a_file("d-2", "/l/b.cbz")])]),
            &[one],
            &[two],
            true,
        ),
    ];

    let answers: Vec<(&str, bool)> = cases
        .iter()
        .map(|(case, group, held, spared, _)| {
            (*case, super::shown_copy_changed(group, "raw", held, spared))
        })
        .collect();

    let expected: Vec<(&str, bool)> = cases
        .iter()
        .map(|(case, .., changed)| (*case, *changed))
        .collect();
    assert_eq!(answers, expected);
}

/// The shown copy is v01's parts, part1 under Manga and part2 under Kids,
/// of more pages than Kids' whole v01: Kids reaches only part of the shown
/// copy, so its account would lose pages its library holds were v01 a spare.
/// It is `raw-2`.
#[test]
fn a_copy_beside_part_of_the_shown_copy_is_its_own_edition() {
    let a = crate::tests::tempdir("copies-part-reached-a");
    let b = crate::tests::tempdir("copies-part-reached-b");
    foo(a.path(), &[("Foo v01 part1.cbz", 3)]);
    foo(b.path(), &[("Foo v01 part2.cbz", 3), ("Foo v01.cbz", 4)]);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_in(&conn, a.path(), "Manga");
    scanned_in(&conn, b.path(), "Kids");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        editions(&conn),
        [
            (
                "raw".to_owned(),
                vec![
                    under(a.path(), "Foo v01 part1.cbz"),
                    under(b.path(), "Foo v01 part2.cbz"),
                ]
            ),
            holding("raw-2", &under(b.path(), "Foo v01.cbz")),
        ]
    );
    assert_eq!(report.copy_editions, 1, "{report:?}");
}

/// v01 and v01b tie on pages and v01 shows by name; v01b, Kids' own, is
/// `raw-2`, so the copy left beside v01 is v01c, of fewer pages: `raw` shows
/// v01 by pages. `raw-2`, a copy alone, shows it for no reason.
#[test]
fn why_a_copy_shows_names_the_next_copy_left_a_spare() {
    let (_dir, library, _, _) = nested(
        "copies-reason-past-apart",
        &[("Foo v01.cbz", 5), ("Foo v01c.cbz", 4)],
        &[("Foo v01b.cbz", 5)],
        false,
    );
    let conn = library.conn();

    derive::derive(&conn).expect("derives");

    let mut stored = shown_by_stored(&conn);
    stored.sort();
    assert_eq!(
        stored,
        [
            ("raw".to_owned(), Some("pages".to_owned())),
            ("raw-2".to_owned(), None)
        ]
    );
}

/// One volume of a series spelled as `series`, under directory `name` of
/// `tree`: `<name>/<series>/<series> v<NN>.cbz`, of `pages` pages. Answers
/// that path relative to `tree`, as [`laid`] names a file.
pub(in crate::derive) fn spelled(
    tree: &std::path::Path,
    name: &str,
    series: &str,
    volume: u32,
    pages: usize,
) -> String {
    let rel = format!("{name}/{series}/{series} v{volume:02}.cbz");
    write_archive(&tree.join(&rel), pages);
    rel
}

/// Directory `name` of `tree` added to each of `libraries`, its files
/// falling back to the edition key and kind `labels` gives, where it gives
/// them, and walked.
pub(in crate::derive) fn shelved(
    conn: &Connection,
    tree: &std::path::Path,
    name: &str,
    libraries: &[&str],
    labels: Option<(&str, &str)>,
) -> scan::Root {
    let at = tree.join(name);
    std::fs::create_dir_all(&at).expect("makes the directory");
    let mut added = None;
    for library in libraries {
        added = Some(
            scan::add_root_checked_in(conn, &at, scan::InLibrary::Named(library))
                .unwrap_or_else(|e| panic!("adds {name} to {library}: {e}"))
                .root,
        );
    }
    let root = added.expect("a directory is in a library");
    if let Some((key, kind)) = labels {
        conn.execute(
            "UPDATE root SET edition_key = ?2, default_kind = ?3 WHERE id = ?1",
            rusqlite::params![root.id, key, kind],
        )
        .expect("labels the directory");
    }
    scan::scan_root(conn, &root).expect("walks it");
    root
}

/// The digest of the file at `rel` (as [`spelled`] answers it) under
/// `root`, marked read whole by the match pass, as a pair's files are.
pub(in crate::derive) fn whole(conn: &Connection, root: &scan::Root, rel: &str) -> String {
    let (_, under) = rel.split_once('/').expect("a directory, then the file");
    let digest = digest_at(conn, root.id, under);
    conn.execute(
        "INSERT OR IGNORE INTO fingerprint (sha256, version, outcome, pages, prints)
         VALUES (?1, 1, 'whole', 3, x'00')",
        [&digest],
    )
    .expect("reads it whole");
    digest
}

/// `one` and `two` stored as a pair at `v`, as the match pass stores one.
/// Answers its id.
pub(in crate::derive) fn paired(conn: &Connection, one: &str, two: &str, v: f64) -> i64 {
    let scored = crate::matches::NewPair {
        sha_a: one.to_owned(),
        sha_b: two.to_owned(),
        v,
        long_paired: 3,
        a_slots: 3,
        b_slots: 3,
        a_pages: 3,
        b_pages: 3,
        floor: None,
        runs: Vec::new(),
    };
    crate::matches::store(conn, &[scored], one, 1, 1).expect("stores the pair");
    let (a, b) = if one < two { (one, two) } else { (two, one) };
    conn.query_row(
        "SELECT id FROM content_match WHERE sha_a = ?1 AND sha_b = ?2",
        [a, b],
        |r| r.get(0),
    )
    .expect("the pair's id")
}

/// Each edition holding a member: its series, volume and key; its members'
/// paths relative to `tree`, in member order; the pair that joined it; and
/// each spare's path relative to `tree`, how it was found and its pair, in
/// pick order. By series, volume and key.
type Laid = (
    String,
    Option<f64>,
    String,
    Vec<String>,
    Option<i64>,
    Vec<(String, String, Option<i64>)>,
);

/// An edition's id, series, volume, key and the pair that joined it.
type EditionRow = (i64, String, Option<f64>, String, Option<i64>);

fn laid(conn: &Connection, tree: &std::path::Path) -> Vec<Laid> {
    let prefix = format!("{}/", tree.display());
    let relative = |path: String| {
        path.strip_prefix(&prefix)
            .map_or_else(|| path.clone(), str::to_owned)
    };
    let editions: Vec<EditionRow> = conn
        .prepare(
            "SELECT e.id, s.sort_title, w.volume, e.key, e.joined_by FROM edition e
               JOIN work w ON w.id = e.work_id JOIN series s ON s.id = w.series_id
              WHERE EXISTS (SELECT 1 FROM member m WHERE m.edition_id = e.id)
              ORDER BY s.sort_title, w.volume, e.key",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })?
            .collect()
        })
        .expect("reads the editions");
    editions
        .into_iter()
        .map(|(id, series, volume, key, joined_by)| {
            let members: Vec<String> = conn
                .prepare("SELECT path FROM member WHERE edition_id = ?1 ORDER BY ordinal")
                .and_then(|mut stmt| stmt.query_map([id], |r| r.get(0))?.collect())
                .expect("reads the members");
            let spares: Vec<(String, String, Option<i64>)> = conn
                .prepare(
                    "SELECT path, how, pair_id FROM spare WHERE edition_id = ?1
                      ORDER BY ordinal, path",
                )
                .and_then(|mut stmt| {
                    stmt.query_map([id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                        .collect()
                })
                .expect("reads the spares");
            (
                series,
                volume,
                key,
                members.into_iter().map(relative).collect(),
                joined_by,
                spares
                    .into_iter()
                    .map(|(path, how, pair)| (relative(path), how, pair))
                    .collect(),
            )
        })
        .collect()
}

/// An edition as [`laid`] lists it.
fn edition_of(
    series: &str,
    volume: f64,
    key: &str,
    members: &[&str],
    joined_by: Option<i64>,
    spares: &[(&str, &str, Option<i64>)],
) -> Laid {
    (
        series.to_owned(),
        Some(volume),
        key.to_owned(),
        members.iter().map(|&m| m.to_owned()).collect(),
        joined_by,
        spares
            .iter()
            .map(|&(path, how, pair)| (path.to_owned(), how.to_owned(), pair))
            .collect(),
    )
}

/// The two spellings §4 names.
pub(in crate::derive) const SPACED: &str = "Kaguya-sama Zunousen";
pub(in crate::derive) const UNDERSCORED: &str = "Kaguya-sama_Zunousen";

/// v05 spelled two ways, each in a directory of its own added to the
/// libraries `libraries` names: `a` as [`SPACED`], whose series row the
/// first derive makes first, so it hosts, and `b` as [`UNDERSCORED`],
/// three pages each, so the name step shows `a`'s. Derived, read whole and
/// paired at `v`, not derived again.
struct Spellings {
    tree: crate::tests::TempDir,
    library: Library,
    roots: [scan::Root; 2],
    files: [String; 2],
    pair: i64,
}

fn spellings(label: &str, libraries: [&[&str]; 2], v: f64) -> Spellings {
    let tree = crate::tests::tempdir(label);
    let files = [
        spelled(tree.path(), "a", SPACED, 5, 3),
        spelled(tree.path(), "b", UNDERSCORED, 5, 3),
    ];
    let library = Library::open_in_memory().expect("open");
    let (roots, pair) = {
        let conn = library.conn();
        let roots = [
            shelved(&conn, tree.path(), "a", libraries[0], None),
            shelved(&conn, tree.path(), "b", libraries[1], None),
        ];
        derive::derive(&conn).expect("hashes both");
        let a = whole(&conn, &roots[0], &files[0]);
        let b = whole(&conn, &roots[1], &files[1]);
        (roots, paired(&conn, &a, &b, v))
    };
    Spellings {
        tree,
        library,
        roots,
        files,
        pair,
    }
}

impl Spellings {
    /// Each one's edition, standing apart in the series its name gave it.
    fn apart(&self) -> Vec<Laid> {
        vec![
            edition_of(SPACED, 5.0, "raw", &[&self.files[0]], None, &[]),
            edition_of(UNDERSCORED, 5.0, "raw", &[&self.files[1]], None, &[]),
        ]
    }

    /// `a`'s edition showing its file, with `b`'s its spare by content.
    fn together(&self) -> Vec<Laid> {
        vec![edition_of(
            SPACED,
            5.0,
            "raw",
            &[&self.files[0]],
            None,
            &[(&self.files[1], "content", Some(self.pair))],
        )]
    }
}

/// Copies spec §4: v05 spelled two ways, one key, paired at 0.97, is one
/// work showing one copy, with the other its spare by content and the pair
/// that found it; where same-key pairs joined nothing before, they stood
/// apart, and a spare by name would name no pair. A second derive writes
/// nothing.
#[test]
fn a_copy_in_another_spelling_joins_its_copy() {
    let two = spellings("content-spellings", [&["Manga"], &["Manga"]], 0.97);
    let mut conn = two.library.conn();
    assert_eq!(
        laid(&conn, two.tree.path()),
        two.apart(),
        "the fixture: before the pair, each stands in its own spelling"
    );

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(laid(&conn, two.tree.path()), two.together());
    assert_eq!((report.members, report.spares), (1, 1), "members, spares");
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(commits, 0, "a second derive commits nothing");
    assert_eq!(laid(&conn, two.tree.path()), two.together());
}

#[test]
fn a_stored_volume_pair_can_use_a_matching_alias_of_a_whole_copy_but_not_a_chapter() {
    for (chapter, matching_alias) in [(true, false), (true, true), (false, false), (false, true)] {
        let tree = crate::tests::tempdir("content-aliased-pair-endpoint");
        let name = if chapter { "v05 c09" } else { "v05" };
        let file = format!("{SPACED}/{SPACED} {name}.cbz");
        let source = format!("a/{file}");
        let alias = format!("copy/{file}");
        write_archive(&tree.path().join(&source), 3);
        std::fs::create_dir_all(tree.path().join("copy").join(SPACED))
            .expect("the alias's directory");
        std::fs::copy(tree.path().join(&source), tree.path().join(&alias)).expect("a byte alias");
        let parts = [1, 2].map(|part| format!("a/{SPACED}/{SPACED} v05 part{part}.cbz"));
        if chapter {
            for part in &parts {
                write_archive(&tree.path().join(part), 2);
            }
        }
        let other = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let a = shelved(&conn, tree.path(), "a", &["Off"], None);
        let b = shelved(
            &conn,
            tree.path(),
            "b",
            &["Manga"],
            Some(("raw", "official")),
        );
        let other_library = if matching_alias { "Manga" } else { "Off" };
        let copied = shelved(&conn, tree.path(), "copy", &[other_library], None);
        crate::libraries::set_match_by_content(&conn, library_of(&a), false)
            .expect("switches matching off at the primary");
        derive::derive(&conn).expect("hashes the files before the legacy pair");

        let before = laid(&conn, tree.path());
        let original = before
            .iter()
            .find(|edition| edition.0 == SPACED && edition.2 == "raw")
            .expect("the source volume");
        if chapter {
            assert_eq!(original.3, parts, "the original parts show");
            assert!(
                before.iter().any(|edition| edition.0 == SPACED
                    && edition.1 == Some(5.0)
                    && (edition.3.contains(&source)
                        || edition.5.iter().any(|spare| spare.0 == source))),
                "the named chapter is held under its primary path on volume 5"
            );
        } else {
            assert_eq!(
                original.3.as_slice(),
                std::slice::from_ref(&source),
                "the primary whole copy shows"
            );
        }
        let digest = whole(&conn, &a, &source);
        assert_eq!(digest_at(&conn, copied.id, &file), digest);
        let reach = crate::matches::reach(&conn).expect("reads matching reach");
        assert!(!reach.contains_key(&a.id) && reach.contains_key(&b.id));
        assert_eq!(reach.contains_key(&copied.id), matching_alias);
        let pair = paired(&conn, &digest, &whole(&conn, &b, &other), 0.97);

        derive::derive(&conn).expect("derives with the stored volume pair");

        let after = laid(&conn, tree.path());
        if !chapter && matching_alias {
            assert_eq!(
                after
                    .iter()
                    .map(|edition| edition.0.as_str())
                    .collect::<BTreeSet<_>>()
                    .len(),
                1,
                "the matching alias lets the whole copy join through its pair"
            );
            assert!(
                after.iter().any(|edition| edition.4 == Some(pair)
                    || edition.5.iter().any(|spare| spare.2 == Some(pair))),
                "the derived copy names the pair: {after:?}"
            );
        } else {
            assert_eq!(
                after, before,
                "chapter: {chapter}, matching alias: {matching_alias}"
            );
        }
        assert!(
            crate::matches::pairs(&conn)
                .expect("reads stored pairs")
                .iter()
                .any(|stored| stored.id == pair),
            "derive keeps the original pair"
        );
    }
}

/// Colour against black-and-white: `Oshi no Ko` and `Oshi no Ko Colour` v01,
/// one key, paired at 0.95, fold to different names and stay apart.
#[test]
fn a_pair_whose_names_differ_stays_apart() {
    let tree = crate::tests::tempdir("content-names-differ");
    let black = spelled(tree.path(), "a", "Oshi no Ko", 1, 3);
    let colour = spelled(tree.path(), "b", "Oshi no Ko Colour", 1, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes both");
    let one = whole(&conn, &a, &black);
    let two = whole(&conn, &b, &colour);
    paired(&conn, &one, &two, 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of("Oshi no Ko", 1.0, "raw", &[&black], None, &[]),
            edition_of("Oshi no Ko Colour", 1.0, "raw", &[&colour], None, &[]),
        ]
    );
}

/// A pair a hair under the bar, and one an admin split, link nothing; one
/// at the bar itself links, so a `>` where `>=` belongs shows.
#[test]
fn a_pair_under_the_bar_or_split_stays_apart() {
    let under = spellings("content-under-bar", [&["Manga"], &["Manga"]], 0.8699);
    derive::derive(&under.library.conn()).expect("derives");
    assert_eq!(
        laid(&under.library.conn(), under.tree.path()),
        under.apart(),
        "under the bar"
    );

    let split = spellings("content-split", [&["Manga"], &["Manga"]], 0.97);
    split
        .library
        .conn()
        .execute(
            "UPDATE content_match SET state = ?2 WHERE id = ?1",
            rusqlite::params![split.pair, crate::matches::State::Split.as_str()],
        )
        .expect("splits the pair");
    derive::derive(&split.library.conn()).expect("derives");
    assert_eq!(
        laid(&split.library.conn(), split.tree.path()),
        split.apart(),
        "split"
    );

    let at = spellings(
        "content-at-bar",
        [&["Manga"], &["Manga"]],
        crate::matches::BAR,
    );
    derive::derive(&at.library.conn()).expect("derives");
    assert_eq!(
        laid(&at.library.conn(), at.tree.path()),
        at.together(),
        "at the bar"
    );
}

/// Call 1 for copies: [`a_copy_in_another_spelling_joins_its_copy`]'s
/// fixture with its pair at 0.70 accepted gives the set its pair at the bar
/// gives.
#[test]
fn an_accepted_pair_links_copies_under_two_spellings() {
    let at_bar = spellings(
        "content-accept-bar",
        [&["Manga"], &["Manga"]],
        crate::matches::BAR,
    );
    derive::derive(&at_bar.library.conn()).expect("derives");
    let expected = laid(&at_bar.library.conn(), at_bar.tree.path());
    assert_eq!(
        expected,
        at_bar.together(),
        "the fixture: one set at the bar"
    );

    let accepted = spellings("content-accept-under", [&["Manga"], &["Manga"]], 0.70);
    decide(&accepted.library.conn(), accepted.pair, Decision::Accepted);
    derive::derive(&accepted.library.conn()).expect("derives");

    assert_eq!(
        (
            accepted.pair,
            laid(&accepted.library.conn(), accepted.tree.path())
        ),
        (at_bar.pair, expected),
        "accepted at 0.70, the same set as at the bar"
    );
}

/// A pair links only where one library with matching on reaches both files:
/// not across two libraries, nor in one with matching off.
#[test]
fn no_library_reaching_both_keeps_them_apart() {
    let across = spellings("content-two-libraries", [&["Manga"], &["Comics"]], 0.97);
    derive::derive(&across.library.conn()).expect("derives");
    assert_eq!(
        laid(&across.library.conn(), across.tree.path()),
        across.apart(),
        "Manga reaches a and Comics b"
    );

    let off = spellings("content-matching-off", [&["Manga"], &["Manga"]], 0.97);
    {
        let conn = off.library.conn();
        crate::libraries::set_match_by_content(&conn, library_of(&off.roots[0]), false)
            .expect("switches Manga off");
        derive::derive(&conn).expect("derives");
    }
    assert_eq!(
        laid(&off.library.conn(), off.tree.path()),
        off.apart(),
        "Manga reaches both with matching off"
    );
}

/// Kids, with matching off, reaches `b` and not `a`, whose copy the set
/// shows; Manga reaches both. Spec §4 by §5's rule: `b` is an edition of its
/// own on the set's work, keyed `raw-2` and marked by its pair, so Kids'
/// readers keep the volume; as a spare, Kids would lose it.
#[test]
fn a_library_with_matching_off_reaching_only_the_mover_keeps_it_an_edition() {
    let two = spellings("content-kids", [&["Manga"], &["Manga", "Kids"]], 0.97);
    let conn = two.library.conn();
    let kids: i64 = conn
        .query_row("SELECT id FROM library WHERE name = 'Kids'", [], |r| {
            r.get(0)
        })
        .expect("Kids");
    crate::libraries::set_match_by_content(&conn, kids, false).expect("switches Kids off");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, two.tree.path()),
        [
            edition_of(SPACED, 5.0, "raw", &[&two.files[0]], None, &[]),
            edition_of(SPACED, 5.0, "raw-2", &[&two.files[1]], Some(two.pair), &[]),
        ]
    );
}

/// Each step of the joins' host order that can decide, with the next step
/// choosing the other side: an official copy hosts a raw one of the older
/// series; the older series hosts a copy whose work is older. Two copies of
/// one volume are in two series, whose ages always differ, so the work's age
/// never decides. The host's copy holds more pages, so the copy that moves is
/// the content spare.
#[test]
fn the_host_is_pr3s() {
    let mut wrong: Vec<String> = Vec::new();

    let tree = crate::tests::tempdir("content-host-kind");
    let raw = spelled(tree.path(), "a", SPACED, 5, 3);
    let official = spelled(tree.path(), "b", UNDERSCORED, 5, 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], Some(("en", "raw")));
    let b = shelved(
        &conn,
        tree.path(),
        "b",
        &["Manga"],
        Some(("en", "official")),
    );
    derive::derive(&conn).expect("hashes both");
    let series = |title: &str| -> i64 {
        conn.query_row(
            "SELECT id FROM series WHERE sort_title = ?1",
            [title],
            |r| r.get(0),
        )
        .expect("the series")
    };
    assert!(
        series(SPACED) < series(UNDERSCORED),
        "the fixture: the raw's series is the older"
    );
    let pair = paired(
        &conn,
        &whole(&conn, &a, &raw),
        &whole(&conn, &b, &official),
        0.97,
    );
    derive::derive(&conn).expect("derives");
    let hosted = laid(&conn, tree.path());
    if hosted
        != [edition_of(
            UNDERSCORED,
            5.0,
            "en",
            &[&official],
            None,
            &[(&raw, "content", Some(pair))],
        )]
    {
        wrong.push(format!("official over raw: {hosted:#?}"));
    }
    drop(conn);

    let tree = crate::tests::tempdir("content-host-series");
    let older = spelled(tree.path(), "a", SPACED, 5, 3);
    let newer = spelled(tree.path(), "b", UNDERSCORED, 5, 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute("INSERT INTO series (sort_title) VALUES (?1)", [UNDERSCORED])
        .expect("the underscored series' row first");
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    derive::derive(&conn).expect("derives a first");
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("derives b");
    let work_of = |digest: &str| -> i64 {
        conn.query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.sha256 = ?1",
            [digest],
            |r| r.get(0),
        )
        .expect("its work")
    };
    let (one, two) = (whole(&conn, &a, &older), whole(&conn, &b, &newer));
    assert!(
        work_of(&one) < work_of(&two),
        "the fixture: a's work is the older"
    );
    let pair = paired(&conn, &one, &two, 0.97);
    derive::derive(&conn).expect("derives");
    let hosted = laid(&conn, tree.path());
    if hosted
        != [edition_of(
            UNDERSCORED,
            5.0,
            "raw",
            &[&newer],
            None,
            &[(&older, "content", Some(pair))],
        )]
    {
        wrong.push(format!("the older series over the older work: {hosted:#?}"));
    }

    assert!(wrong.is_empty(), "each step chooses its host: {wrong:#?}");
}

/// A rule's literal series holds `b`, which the host order would move: it
/// stays, and so does `a`. Held `a` still hosts `b`: a held group never
/// moves, though it may host.
#[test]
fn a_held_mover_stays() {
    let holding = |series: &str| {
        format!(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
             VALUES (10, 'prefix', '{series}/', 'path', '{series}')"
        )
    };
    let mover = spellings("content-held-mover", [&["Manga"], &["Manga"]], 0.97);
    mover
        .library
        .conn()
        .execute(&holding(UNDERSCORED), [])
        .expect("holds b");
    derive::derive(&mover.library.conn()).expect("derives");
    assert_eq!(
        laid(&mover.library.conn(), mover.tree.path()),
        mover.apart(),
        "the mover held"
    );

    let host = spellings("content-held-host", [&["Manga"], &["Manga"]], 0.97);
    host.library
        .conn()
        .execute(&holding(SPACED), [])
        .expect("holds a");
    derive::derive(&host.library.conn()).expect("derives");
    assert_eq!(
        laid(&host.library.conn(), host.tree.path()),
        host.together(),
        "the host held"
    );
}

/// `b` holds v06 and v07 too, which no pair names: its v05 joining `a`'s
/// counts in its directory's tally, so they follow it into `a`'s spelling,
/// which lacks them.
#[test]
fn a_spelling_follows_its_moved_volume() {
    let tree = crate::tests::tempdir("content-follows");
    let host = spelled(tree.path(), "a", SPACED, 5, 3);
    let moved = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let sixth = spelled(tree.path(), "b", UNDERSCORED, 6, 3);
    let seventh = spelled(tree.path(), "b", UNDERSCORED, 7, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &host),
        &whole(&conn, &b, &moved),
        0.97,
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of(
                SPACED,
                5.0,
                "raw",
                &[&host],
                None,
                &[(&moved, "content", Some(pair))]
            ),
            edition_of(SPACED, 6.0, "raw", &[&sixth], None, &[]),
            edition_of(SPACED, 7.0, "raw", &[&seventh], None, &[]),
        ]
    );
}

/// `b` holds v03 to v06; `a`, the oldest spelling, holds v04 and v05, and
/// `c` v03, each paired with `b`'s at 0.97. Two of `b`'s copies join `a`'s
/// sets and one `c`'s, so `b`'s directory leads to `a`'s spelling and v06,
/// which no pair names, follows it there: each moved copy counts one.
#[test]
fn a_spelling_follows_where_most_of_its_moved_volumes_went() {
    let tree = crate::tests::tempdir("content-follows-most");
    let [a4, a5] = [4, 5].map(|v| spelled(tree.path(), "a", SPACED, v, 3));
    let c3 = spelled(tree.path(), "c", HYPHENED, 3, 3);
    let [b3, b4, b5, b6] = [3, 4, 5, 6].map(|v| spelled(tree.path(), "b", UNDERSCORED, v, 3));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    three_series(&conn);
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let c = shelved(&conn, tree.path(), "c", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let pair = |(one, at): (&scan::Root, &str), moved: &str| -> i64 {
        paired(
            &conn,
            &whole(&conn, one, at),
            &whole(&conn, &b, moved),
            0.97,
        )
    };
    let third = pair((&c, &c3), &b3);
    let fourth = pair((&a, &a4), &b4);
    let fifth = pair((&a, &a5), &b5);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of(
                SPACED,
                4.0,
                "raw",
                &[&a4],
                None,
                &[(&b4, "content", Some(fourth))]
            ),
            edition_of(
                SPACED,
                5.0,
                "raw",
                &[&a5],
                None,
                &[(&b5, "content", Some(fifth))]
            ),
            edition_of(SPACED, 6.0, "raw", &[&b6], None, &[]),
            edition_of(
                HYPHENED,
                3.0,
                "raw",
                &[&c3],
                None,
                &[(&b3, "content", Some(third))]
            ),
        ]
    );
}

/// v05 in three spellings: `a` (3 pages) hosts, as its series is the
/// oldest; `b` (5 pages) is paired with it at 0.88 and `c` (4) at 0.99. The
/// set shows `b`, by its pages, though `c`'s pair scores higher: a pick by
/// score would show `c`. Then `c` by its pages, a content spare, then `a`,
/// the host's copy, a spare by the pair that brought the copy shown.
#[test]
fn the_pick_reads_no_pairs() {
    let tree = crate::tests::tempdir("content-pick-reads-no-pairs");
    let host = spelled(tree.path(), "a", SPACED, 5, 3);
    let most = spelled(tree.path(), "b", UNDERSCORED, 5, 5);
    let best = spelled(tree.path(), "c", "Kaguya-sama-Zunousen", 5, 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = [
        shelved(&conn, tree.path(), "a", &["Manga"], None),
        shelved(&conn, tree.path(), "b", &["Manga"], None),
        shelved(&conn, tree.path(), "c", &["Manga"], None),
    ];
    derive::derive(&conn).expect("hashes them");
    let a = whole(&conn, &roots[0], &host);
    let low = paired(&conn, &a, &whole(&conn, &roots[1], &most), 0.88);
    let high = paired(&conn, &a, &whole(&conn, &roots[2], &best), 0.99);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&most],
            Some(low),
            &[
                (&best, "content", Some(high)),
                (&host, "content", Some(low))
            ],
        )]
    );
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), Some("pages".to_owned()))]
    );
}

/// Three spellings of v05 linked in a chain, `a` to `b` and `b` to `c`, at
/// one score, so the order the edges are taken in decides which pair marks
/// `b`; stored in opposite orders over one tree, the two stores lay out the
/// same works, members and spares, each pair named by its files.
#[test]
fn the_outcome_does_not_depend_on_pair_order() {
    let tree = crate::tests::tempdir("content-pair-order");
    let files = [
        spelled(tree.path(), "a", SPACED, 5, 3),
        spelled(tree.path(), "b", UNDERSCORED, 5, 3),
        spelled(tree.path(), "c", "Kaguya-sama-Zunousen", 5, 3),
    ];
    let stored = |reversed: bool| {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let roots: Vec<scan::Root> = ["a", "b", "c"]
            .iter()
            .map(|name| shelved(&conn, tree.path(), name, &["Manga"], None))
            .collect();
        derive::derive(&conn).expect("hashes them");
        let digests: Vec<String> = roots
            .iter()
            .zip(&files)
            .map(|(root, file)| whole(&conn, root, file))
            .collect();
        let mut pairs = [(0, 1), (1, 2)];
        if reversed {
            pairs.reverse();
        }
        for (one, two) in pairs {
            paired(&conn, &digests[one], &digests[two], 0.95);
        }
        derive::derive(&conn).expect("derives");
        let by_files = |pair: Option<i64>| {
            pair.map(|id| -> (String, String) {
                conn.query_row(
                    "SELECT sha_a, sha_b FROM content_match WHERE id = ?1",
                    [id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .expect("the pair")
            })
        };
        laid(&conn, tree.path())
            .into_iter()
            .map(|(series, volume, key, members, joined_by, spares)| {
                (
                    series,
                    volume,
                    key,
                    members,
                    by_files(joined_by),
                    spares
                        .into_iter()
                        .map(|(path, how, pair)| (path, how, by_files(pair)))
                        .collect::<Vec<_>>(),
                )
            })
            .collect::<Vec<_>>()
    };

    let forward = stored(false);
    assert_eq!(
        forward
            .iter()
            .map(|(_, _, key, members, _, spares)| (key.clone(), members.len(), spares.len()))
            .collect::<Vec<_>>(),
        [("raw".to_owned(), 1, 2)],
        "the fixture: one set of three"
    );
    assert_eq!(stored(true), forward);
}

/// `a`'s copy holds 5 pages 1200 high, `b`'s 3 pages 1600 high: each alone
/// in its group, neither is measured until the pair links them, and then the
/// taller shows by height, where the pages would show `a`'s.
#[test]
fn a_content_set_is_picked_by_height() {
    let tree = crate::tests::tempdir("content-height");
    let short = format!("a/{SPACED}/{SPACED} v05.cbz");
    let tall = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&short), &[1200; 5], 0);
    crate::derive::tests::write_heights(&tree.path().join(&tall), &[1600; 3], 10);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes both");
    let measured = |conn: &Connection| -> i64 {
        conn.query_row("SELECT count(*) FROM page_height", [], |r| r.get(0))
            .expect("counts the heights")
    };
    assert_eq!(measured(&conn), 0, "the fixture: neither measured alone");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &short),
        &whole(&conn, &b, &tall),
        0.97,
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&tall],
            Some(pair),
            &[(&short, "content", Some(pair))],
        )]
    );
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), Some("height".to_owned()))]
    );
    assert_eq!(measured(&conn), 2, "both measured");
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        commits, 0,
        "with the moved copy shown, a second derive commits nothing"
    );
}

/// Foo v01 and Foo v02, one key, paired at 0.99: a pair across volumes is a
/// wrong number or a chance match, so both stay shown, where a link would
/// hide one as the other's spare.
#[test]
fn a_pair_across_volumes_never_links() {
    let tree = crate::tests::tempdir("content-across-volumes");
    let first = spelled(tree.path(), "a", "Foo", 1, 3);
    let second = spelled(tree.path(), "b", "Foo", 2, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes both");
    paired(
        &conn,
        &whole(&conn, &a, &first),
        &whole(&conn, &b, &second),
        0.99,
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of("Foo", 1.0, "raw", &[&first], None, &[]),
            edition_of("Foo", 2.0, "raw", &[&second], None, &[]),
        ]
    );
}

/// `v01` at the top of two directories, so in no series, one named apart and
/// paired at 0.97: a book in no series keys by its path and not its volume,
/// so it has no volume to meet the other's at and takes no part. Each stays
/// a work of its own, where two spellings of one series' volume would be one.
#[test]
fn a_pair_between_books_in_no_series_links_nothing() {
    let tree = crate::tests::tempdir("content-no-series");
    let one = "a/v01.cbz";
    let two = "b/v01 (scan).cbz";
    write_archive(&tree.path().join(one), 3);
    write_archive(&tree.path().join(two), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes both");
    paired(&conn, &whole(&conn, &a, one), &whole(&conn, &b, two), 0.97);

    derive::derive(&conn).expect("derives");

    let works: Vec<(Option<i64>, f64, String)> = conn
        .prepare(
            "SELECT w.series_id, w.volume, m.path FROM work w
               JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
              ORDER BY m.path",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the works");
    assert_eq!(
        works,
        [
            (
                None,
                1.0,
                tree.path().join(one).to_string_lossy().into_owned()
            ),
            (
                None,
                1.0,
                tree.path().join(two).to_string_lossy().into_owned()
            ),
        ]
    );
    assert_eq!(
        crate::derive::tests::scalar(&conn, "SELECT count(DISTINCT id) FROM work"),
        2,
        "a work each"
    );
    assert_eq!(
        crate::derive::tests::scalar(&conn, "SELECT count(*) FROM spare"),
        0,
        "neither is the other's spare"
    );
}

/// v05 spelled two ways, paired at 0.97, `a` under `raw` and `b`, an official
/// copy, under `en`: a pair across keys joins two editions of one work, each
/// shown under its own key, where a link of copies would make one the other's
/// spare.
#[test]
fn a_pair_across_keys_joins_editions_not_copies() {
    let tree = crate::tests::tempdir("content-across-keys");
    let raw = spelled(tree.path(), "a", SPACED, 5, 3);
    let en = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(
        &conn,
        tree.path(),
        "b",
        &["Manga"],
        Some(("en", "official")),
    );
    derive::derive(&conn).expect("hashes both");
    let pair = paired(&conn, &whole(&conn, &a, &raw), &whole(&conn, &b, &en), 0.97);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of(UNDERSCORED, 5.0, "en", &[&en], None, &[]),
            edition_of(UNDERSCORED, 5.0, "raw", &[&raw], Some(pair), &[]),
        ]
    );
}

/// v05 spelled two ways, paired at 0.97, where the match pass read `b`'s
/// file only in part: a pair links only files read whole, so both stay
/// shown.
#[test]
fn a_pair_naming_a_file_not_read_whole_never_links() {
    let tree = crate::tests::tempdir("content-not-whole");
    let read = spelled(tree.path(), "a", SPACED, 5, 3);
    let part = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes both");
    let (_, under_b) = part.split_once('/').expect("a directory, then the file");
    let partial = digest_at(&conn, b.id, under_b);
    conn.execute(
        "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
         VALUES (?1, 1, 'partial', 3, x'00')",
        [&partial],
    )
    .expect("reads it in part");
    paired(&conn, &whole(&conn, &a, &read), &partial, 0.97);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of(SPACED, 5.0, "raw", &[&read], None, &[]),
            edition_of(UNDERSCORED, 5.0, "raw", &[&part], None, &[]),
        ]
    );
}

/// A third spelling of v05, whose series row sits between the other two's.
const HYPHENED: &str = "Kaguya-sama-Zunousen";

/// The series rows of the three spellings, oldest first: [`SPACED`], then
/// [`HYPHENED`], then [`UNDERSCORED`], so a host is the earlier of two.
fn three_series(conn: &Connection) {
    for series in [SPACED, HYPHENED, UNDERSCORED] {
        conn.execute("INSERT INTO series (sort_title) VALUES (?1)", [series])
            .expect("a series row");
    }
}

/// v05 spelled three ways, `b` held by a rule: `c` pairs with `b` at 0.99,
/// which links nothing as `b` is held, and with `a` at 0.90, which joins
/// `c` to `a`'s set. `c`'s copy is marked by the pair that joined it, not
/// by the better pair to a copy outside the set.
#[test]
fn a_mover_is_marked_by_a_pair_inside_its_set() {
    let tree = crate::tests::tempdir("content-marked-inside");
    let host = spelled(tree.path(), "a", SPACED, 5, 3);
    let mover = spelled(tree.path(), "c", HYPHENED, 5, 3);
    let held = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    three_series(&conn);
    conn.execute(
        &format!(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
             VALUES (10, 'prefix', '{UNDERSCORED}/', 'path', '{UNDERSCORED}')"
        ),
        [],
    )
    .expect("holds b");
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let c = shelved(&conn, tree.path(), "c", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let moving = whole(&conn, &c, &mover);
    let outside = paired(&conn, &moving, &whole(&conn, &b, &held), 0.99);
    let inside = paired(&conn, &whole(&conn, &a, &host), &moving, 0.90);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of(
                SPACED,
                5.0,
                "raw",
                &[&host],
                None,
                &[(&mover, "content", Some(inside))]
            ),
            edition_of(UNDERSCORED, 5.0, "raw", &[&held], None, &[]),
        ],
        "c a spare of a's by pair {inside}, not {outside}; b apart"
    );
}

/// Removing `a`, the directory of the set's shown copy, leaves only `b`'s
/// copy, a content spare, which keeps no work: the removal takes the set's
/// work with the reader's place on it, and its derive files `b`'s copy back
/// on the work its own spelling had, so the removal's answer and the library
/// agree. Were a content spare to keep a work as a name spare does, the
/// removal would answer no work taken.
#[test]
fn removing_the_shown_copys_directory_takes_the_work_its_content_spare_does_not_hold() {
    let two = spellings("content-removal", [&["Manga"], &["Manga"]], 0.97);
    let conn = two.library.conn();
    let holder = |path: &str| -> Vec<i64> {
        conn.prepare(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path = ?1",
        )
        .and_then(|mut stmt| stmt.query_map([path], |r| r.get(0))?.collect())
        .expect("reads the members")
    };
    let b_path = two
        .tree
        .path()
        .join(&two.files[1])
        .to_string_lossy()
        .into_owned();
    let own = holder(&b_path);
    derive::derive(&conn).expect("derives");
    assert_eq!(
        laid(&conn, two.tree.path()),
        two.together(),
        "the fixture: one set"
    );
    let set: i64 = conn
        .query_row(
            "SELECT e.work_id FROM spare s JOIN edition e ON e.id = s.edition_id",
            [],
            |r| r.get(0),
        )
        .expect("the set's work");
    assert_eq!(own.len(), 1, "the fixture: b had a work of its own");
    assert_ne!(own, [set], "the fixture: not the set's");
    crate::state::put_progress(
        &conn,
        set,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: 2,
        },
    )
    .expect("a place on the set's work");

    let (cost, _) = scan::removal_cost(&conn, two.roots[0].id).expect("costs a");
    let (removed, _) = scan::remove_root(&conn, two.roots[0].id).expect("removes a");

    assert_eq!(
        (removed.works, removed.positions),
        (1, 1),
        "the set's work and its place are taken"
    );
    assert_eq!(removed, cost, "the removal answers what its rehearsal said");
    let works: Vec<i64> = conn
        .prepare("SELECT id FROM work ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the works");
    assert_eq!(works, own, "only b's own work stands");
    assert_eq!(holder(&b_path), own, "b's copy is back on it");
    assert_eq!(
        laid(&conn, two.tree.path()),
        [edition_of(
            UNDERSCORED,
            5.0,
            "raw",
            &[&two.files[1]],
            None,
            &[]
        )]
    );
}

/// As [`removing_the_shown_copys_directory_takes_the_work_its_content_spare_does_not_hold`],
/// with `b`'s directory also holding v05b, a copy of its v05 by name, and v05's
/// bytes again under another name, so its edition brings three files: every
/// one is a content spare with the pair, and none keeps the set's work, so
/// the removal takes it and its derive files all three back on `b`'s own work.
/// Marked by the pair only where it names a file, v05b would be a spare by
/// name and v05's bytes again a spare by bytes, and either would keep the
/// work the derive empties.
#[test]
fn every_file_a_moving_edition_brings_is_a_content_spare() {
    let tree = crate::tests::tempdir("content-whole-edition");
    let host = spelled(tree.path(), "a", SPACED, 5, 3);
    let moved = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let named = format!("b/{UNDERSCORED}/{UNDERSCORED} v05b.cbz");
    write_archive(&tree.path().join(&named), 2);
    let again = "b/Zzz/Zzz v09.cbz".to_owned();
    std::fs::create_dir_all(tree.path().join("b/Zzz")).expect("mkdir Zzz");
    std::fs::copy(tree.path().join(&moved), tree.path().join(&again)).expect("copies v05");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let own = laid(&conn, tree.path());
    assert_eq!(
        own,
        [
            edition_of(SPACED, 5.0, "raw", &[&host], None, &[]),
            edition_of(
                UNDERSCORED,
                5.0,
                "raw",
                &[&moved],
                None,
                &[(&again, "bytes", None), (&named, "name", None)]
            ),
        ],
        "the fixture: b's v05 shows, with its bytes again and v05b its spares"
    );
    let pair = paired(
        &conn,
        &whole(&conn, &a, &host),
        &whole(&conn, &b, &moved),
        0.97,
    );
    derive::derive(&conn).expect("derives");
    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&host],
            None,
            &[
                (&moved, "content", Some(pair)),
                (&again, "content", Some(pair)),
                (&named, "content", Some(pair)),
            ]
        )]
    );
    let set: i64 = conn
        .query_row(
            "SELECT DISTINCT e.work_id FROM spare s JOIN edition e ON e.id = s.edition_id",
            [],
            |r| r.get(0),
        )
        .expect("the set's work");
    crate::state::put_progress(
        &conn,
        set,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: 2,
        },
    )
    .expect("a place on the set's work");

    let (cost, _) = scan::removal_cost(&conn, a.id).expect("costs a");
    let (removed, _) = scan::remove_root(&conn, a.id).expect("removes a");

    assert_eq!(
        (removed.works, removed.positions),
        (1, 1),
        "the set's work and its place are taken"
    );
    assert_eq!(removed, cost, "the removal answers what its rehearsal said");
    assert_eq!(
        laid(&conn, tree.path()),
        own[1..],
        "b's three files are back on its own work"
    );
}

/// A copy a pair moved into its host's set, a spare by content, keeps its
/// place over its bytes again arriving under its directory and named first
/// in walk order, which is filed after it, a spare by content too: read as
/// held at either spare row, the bytes again take the place at the next
/// derive, and read as unheld, at the derive they arrive in.
#[test]
fn a_content_spare_keeps_its_place_over_its_bytes_again() {
    let tree = crate::tests::tempdir("content-spare-held");
    let host = spelled(tree.path(), "a", SPACED, 5, 3);
    let moved = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &host),
        &whole(&conn, &b, &moved),
        0.97,
    );
    derive::derive(&conn).expect("joins them");
    let again = "b/Aaa/Aaa v09.cbz".to_owned();
    std::fs::create_dir_all(tree.path().join("b/Aaa")).expect("mkdir Aaa");
    std::fs::copy(tree.path().join(&moved), tree.path().join(&again)).expect("copies v05");
    scan::scan_root(&conn, &b).expect("walks the bytes again");
    derive::derive(&conn).expect("derives their arrival");
    let arrived = laid(&conn, tree.path());
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");

    let kept = vec![edition_of(
        SPACED,
        5.0,
        "raw",
        &[&host],
        None,
        &[
            (&moved, "content", Some(pair)),
            (&again, "content", Some(pair)),
        ],
    )];
    assert_eq!(
        (
            arrived,
            conn.total_changes() - changes,
            laid(&conn, tree.path())
        ),
        (kept.clone(), 0, kept),
        "(after the arrival, the rows a second derive changes, after it)"
    );
}

/// `b`'s v05 is hashed alone, then its bytes go bad behind the store, with no
/// walk to see it, as v05b arrives beside it: the grouping tries v05 and
/// fails, and the pair to `a`'s v05 then grows the set it is in. The set is
/// measured again for `a`'s copy, and v05, tried already, is not opened again,
/// so it is listed once as unmeasured, where trying it again lists it twice.
#[test]
fn a_copy_a_derive_failed_to_measure_is_listed_once() {
    let tree = crate::tests::tempdir("content-measured-once");
    let host = spelled(tree.path(), "a", SPACED, 5, 3);
    let moved = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes both, each alone");
    paired(
        &conn,
        &whole(&conn, &a, &host),
        &whole(&conn, &b, &moved),
        0.97,
    );
    write_archive(
        &tree
            .path()
            .join(format!("b/{UNDERSCORED}/{UNDERSCORED} v05b.cbz")),
        2,
    );
    scan::scan_root(&conn, &b).expect("walks v05b");
    std::fs::write(tree.path().join(&moved), b"no longer a zip").expect("spoils b's v05");

    let report = derive::derive(&conn).expect("derives");

    let set = laid(&conn, tree.path());
    assert_eq!(
        (set.len(), set[0].5[0].0.as_str(), set[0].5[0].1.as_str()),
        (1, moved.as_str(), "content"),
        "the fixture: the pair grew a's set with b's v05"
    );
    assert_eq!(
        report.unreadable.unmeasured,
        [tree.path().join(&moved).to_string_lossy().into_owned()]
    );
}

/// A reader's place at `slot` of edition `raw` on `work`, and a note
/// `note` on that page: the rows a Split brings back with their file.
fn read_on(conn: &Connection, work: i64, slot: u32, note: &str) {
    crate::state::put_progress(
        conn,
        work,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot,
        },
    )
    .expect("a place");
    crate::state::put_notes(
        conn,
        work,
        1,
        &crate::Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: format!("work-{work}"),
            notes: vec![crate::Note {
                text: None,
                id: note.into(),
                edition: "raw".into(),
                slot,
                region: None,
                color: None,
                body: format!("{note}'s body"),
                created: "2026-11-23T00:00:00Z".into(),
                updated: "2026-11-23T00:00:00Z".into(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("a note");
}

/// The readers' rows on a work: each place's edition and slot, and each
/// note's id.
type Rows = (Vec<(String, u32)>, Vec<String>);

fn rows_on(conn: &Connection, work: i64) -> Rows {
    let places = conn
        .prepare("SELECT edition, slot FROM progress WHERE work_id = ?1 ORDER BY edition")
        .and_then(|mut stmt| {
            stmt.query_map([work], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the places");
    let notes = conn
        .prepare("SELECT id FROM note WHERE work_id = ?1 ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
        .expect("reads the notes");
    (places, notes)
}

/// One place at `slot` of `raw` and note `note`, as [`rows_on`] reads them.
fn rows(slot: u32, note: &str) -> Rows {
    (vec![("raw".to_owned(), slot)], vec![note.to_owned()])
}

/// Whether `work` stands, its editions' keys, whether a reader's listing
/// finds it, and whether it is marked missing.
fn standing(conn: &Connection, work: i64) -> (bool, Vec<String>, bool, bool) {
    use rusqlite::OptionalExtension as _;
    let row: Option<(String, bool)> = conn
        .query_row(
            "SELECT slug, missing_since IS NOT NULL FROM work WHERE id = ?1",
            [work],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .expect("reads the work");
    let Some((slug, missing)) = row else {
        return (false, Vec::new(), false, false);
    };
    let keys = conn
        .prepare("SELECT key FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
        .expect("reads the editions");
    let listed = crate::browse::work(conn, &crate::account::Access::Every, 1, &slug)
        .expect("browses the work")
        .is_some();
    (true, keys, listed, missing)
}

/// A work that stands with no edition, in no listing, not marked missing.
const WAITING: (bool, Vec<String>, bool, bool) = (true, Vec::new(), false, false);

/// The one work holding the file at `rel` under `tree` as a member.
fn work_holding(conn: &Connection, tree: &std::path::Path, rel: &str) -> i64 {
    conn.query_row(
        "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE m.path = ?1",
        [tree.join(rel).to_string_lossy()],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("the work holding {rel}: {e}"))
}

/// Pair `pair` kept apart, as an admin's Split stores it.
fn split_apart(conn: &Connection, pair: i64) {
    conn.execute(
        "UPDATE content_match SET state = ?2 WHERE id = ?1",
        rusqlite::params![pair, crate::matches::State::Split.as_str()],
    )
    .expect("splits the pair");
}

/// Spec §4: the mover's old work keeps its readers' rows. With the host's
/// copy shown, the mover's work stands with no edition, unlisted and not
/// marked missing, with its place and note, and the host's holds none. With
/// the moved copy shown, the set takes the mover's work by its content and
/// the host's waits with its rows, its copy a spare by content; a Split
/// brings each file back to its own work and rows. As fold evidence, either
/// spare would fold its work's rows onto the set's work, where a Split
/// leaves them with the other file.
#[test]
fn the_movers_old_work_keeps_its_rows() {
    let two = spellings("content-rows", [&["Manga"], &["Manga"]], 0.97);
    let conn = two.library.conn();
    let host = work_holding(&conn, two.tree.path(), &two.files[0]);
    let mover = work_holding(&conn, two.tree.path(), &two.files[1]);
    read_on(&conn, mover, 2, "on-b");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, two.tree.path()),
        two.together(),
        "the fixture: one set"
    );
    assert_eq!(
        (
            report.emptied_works,
            report.unfolded_works,
            report.retired_editions
        ),
        (0, 0, 1),
        "no fold is tried, and the mover's edition is retired: {:?}",
        report.unfoldable
    );
    assert_eq!(
        work_holding(&conn, two.tree.path(), &two.files[0]),
        host,
        "the set is on the host's work"
    );
    assert_eq!(standing(&conn, mover), WAITING, "the mover's work waits");
    assert_eq!(rows_on(&conn, mover), rows(2, "on-b"), "with its rows");
    assert_eq!(rows_on(&conn, host), (vec![], vec![]), "none on the host's");

    let tree = crate::tests::tempdir("content-rows-shown");
    let short = format!("a/{SPACED}/{SPACED} v05.cbz");
    let tall = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&short), &[1200; 5], 0);
    crate::derive::tests::write_heights(&tree.path().join(&tall), &[1600; 3], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes both");
    let host = work_holding(&conn, tree.path(), &short);
    let mover = work_holding(&conn, tree.path(), &tall);
    read_on(&conn, host, 1, "on-a");
    read_on(&conn, mover, 2, "on-b");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &short),
        &whole(&conn, &b, &tall),
        0.97,
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        work_holding(&conn, tree.path(), &tall),
        mover,
        "the set takes the mover's work by its content"
    );
    assert_eq!(standing(&conn, host), WAITING, "the host's work waits");
    assert_eq!(rows_on(&conn, host), rows(1, "on-a"), "with its rows");
    assert_eq!(
        rows_on(&conn, mover),
        rows(2, "on-b"),
        "the mover's stay on the set's"
    );
    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&tall],
            Some(pair),
            &[(&short, "content", Some(pair))],
        )],
        "the moved copy shown, the host's a spare by content"
    );

    split_apart(&conn, pair);
    derive::derive(&conn).expect("derives the Split");

    assert_eq!(
        (
            work_holding(&conn, tree.path(), &short),
            work_holding(&conn, tree.path(), &tall)
        ),
        (host, mover),
        "each file back on its own work"
    );
    assert_eq!(
        (rows_on(&conn, host), rows_on(&conn, mover)),
        (rows(1, "on-a"), rows(2, "on-b")),
        "each with its own rows"
    );
}

/// The set shows a copy the mover held beside its paired file, whose
/// content neither work holds: `b`'s v05b (4 pages at 1610) is within 3% of
/// `a`'s copy (3 pages at 1650) and longer, where `b`'s paired v05 (5 pages
/// at 1580) is not; alone with v05b, v05 is within the margin and longer, so
/// it shows. The set takes the host's work by its address, the host's copy a
/// spare by name there, and the mover's work waits with its rows; a Split
/// brings v05, with v05b its spare, back onto it.
#[test]
fn a_set_showing_a_movers_other_copy_keeps_each_old_works_rows() {
    let tree = crate::tests::tempdir("content-rows-other-copy");
    let host_copy = format!("a/{SPACED}/{SPACED} v05.cbz");
    let paired_copy = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    let other_copy = format!("b/{UNDERSCORED}/{UNDERSCORED} v05b.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&host_copy), &[1650; 3], 0);
    crate::derive::tests::write_heights(&tree.path().join(&paired_copy), &[1580; 5], 10);
    crate::derive::tests::write_heights(&tree.path().join(&other_copy), &[1610; 4], 20);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let own = laid(&conn, tree.path());
    assert_eq!(
        own,
        [
            edition_of(SPACED, 5.0, "raw", &[&host_copy], None, &[]),
            edition_of(
                UNDERSCORED,
                5.0,
                "raw",
                &[&paired_copy],
                None,
                &[(&other_copy, "name", None)]
            ),
        ],
        "the fixture: alone, b's paired v05 shows"
    );
    let host = work_holding(&conn, tree.path(), &host_copy);
    let mover = work_holding(&conn, tree.path(), &paired_copy);
    read_on(&conn, host, 1, "on-a");
    read_on(&conn, mover, 2, "on-b");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &host_copy),
        &whole(&conn, &b, &paired_copy),
        0.97,
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&other_copy],
            Some(pair),
            &[
                (&host_copy, "name", None),
                (&paired_copy, "content", Some(pair))
            ],
        )],
        "the fixture: v05b shown"
    );
    assert_eq!(
        work_holding(&conn, tree.path(), &other_copy),
        host,
        "the set takes the host's work by its address"
    );
    assert_eq!(
        rows_on(&conn, host),
        rows(1, "on-a"),
        "the host's rows on it"
    );
    assert_eq!(standing(&conn, mover), WAITING, "the mover's work waits");
    assert_eq!(rows_on(&conn, mover), rows(2, "on-b"), "with its rows");

    split_apart(&conn, pair);
    derive::derive(&conn).expect("derives the Split");

    assert_eq!(laid(&conn, tree.path()), own, "each set as it was alone");
    assert_eq!(
        (
            work_holding(&conn, tree.path(), &host_copy),
            work_holding(&conn, tree.path(), &paired_copy)
        ),
        (host, mover),
        "each back on its own work"
    );
    assert_eq!(
        (rows_on(&conn, host), rows_on(&conn, mover)),
        (rows(1, "on-a"), rows(2, "on-b")),
        "each with its own rows"
    );
}

/// A third spelling of v05 between the two of a split pair, paired with each
/// at the bar: the Split still keeps its two files apart, so the third joins
/// one of them and the other stands alone. The pair to the split pair's
/// other file goes unused, as linking through it would put both in one set.
#[test]
fn a_split_pair_stays_apart_through_a_third_copy() {
    const THIRD: &str = "Kaguya sama Zunousen";
    let tree = crate::tests::tempdir("content-split-third");
    let first = spelled(tree.path(), "a", SPACED, 5, 3);
    let second = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let third = spelled(tree.path(), "c", THIRD, 5, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    let c = shelved(&conn, tree.path(), "c", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let [one, two, three] = [
        whole(&conn, &a, &first),
        whole(&conn, &b, &second),
        whole(&conn, &c, &third),
    ];
    let kept_apart = paired(&conn, &one, &two, 0.99);
    split_apart(&conn, kept_apart);
    let joining = paired(&conn, &one, &three, 0.98);
    paired(&conn, &two, &three, 0.97);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of(
                THIRD,
                5.0,
                "raw",
                &[&third],
                None,
                &[(&first, "content", Some(joining))]
            ),
            edition_of(UNDERSCORED, 5.0, "raw", &[&second], None, &[]),
        ]
    );
}

/// Call 4 for copies: v05 spelled three ways, `a` and `b` split apart so no
/// set holds both, and `x` paired with `a` at 0.95 and with `b` at 0.70.
/// That pair accepted goes first, so `x` lands in `b`'s set; undecided, in
/// `a`'s. [`three_series`] makes the series rows, so `x`'s series hosts `b`.
#[test]
fn an_accepted_copy_link_goes_before_a_higher_automatic_one() {
    for accepted in [true, false] {
        let tree = crate::tests::tempdir(&format!("content-accept-first-{accepted}"));
        let first = spelled(tree.path(), "a", SPACED, 5, 3);
        let mover = spelled(tree.path(), "x", HYPHENED, 5, 3);
        let second = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        three_series(&conn);
        let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
        let x = shelved(&conn, tree.path(), "x", &["Manga"], None);
        let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
        derive::derive(&conn).expect("hashes them");
        let [one, moving, two] = [
            whole(&conn, &a, &first),
            whole(&conn, &x, &mover),
            whole(&conn, &b, &second),
        ];
        split_apart(&conn, paired(&conn, &one, &two, 0.99));
        let automatic = paired(&conn, &one, &moving, 0.95);
        let decided = paired(&conn, &moving, &two, 0.70);
        if accepted {
            decide(&conn, decided, Decision::Accepted);
        }

        derive::derive(&conn).expect("derives");

        let expected = if accepted {
            [
                edition_of(SPACED, 5.0, "raw", &[&first], None, &[]),
                edition_of(
                    HYPHENED,
                    5.0,
                    "raw",
                    &[&mover],
                    None,
                    &[(&second, "content", Some(decided))],
                ),
            ]
        } else {
            [
                edition_of(
                    SPACED,
                    5.0,
                    "raw",
                    &[&first],
                    None,
                    &[(&mover, "content", Some(automatic))],
                ),
                edition_of(UNDERSCORED, 5.0, "raw", &[&second], None, &[]),
            ]
        };
        assert_eq!(
            laid(&conn, tree.path()),
            expected,
            "accepted {accepted}: x in b's set by pair {decided}, else in a's by {automatic}"
        );
    }
}

/// The moved copy shown, as in [`the_movers_old_work_keeps_its_rows`], where
/// the mover's work keeps its hub on an `en` edition beside it, so the moved
/// copy's bytes key no work and the set lands on the host's work by its
/// address. The host's copy is home there, a spare by name, so removing the
/// mover's directory keeps the host's work, its rows and its copy, and the
/// removal answers what its rehearsal said. As a spare by content it would
/// keep nothing, and the removal would take the host's work and its rows.
#[test]
fn a_set_on_the_hosts_own_work_keeps_its_rows_through_a_removal() {
    let tree = crate::tests::tempdir("content-rows-host-address");
    let short = format!("a/{SPACED}/{SPACED} v05.cbz");
    let tall = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&short), &[1200; 5], 0);
    crate::derive::tests::write_heights(&tree.path().join(&tall), &[1600; 3], 10);
    let english = spelled(tree.path(), "en", UNDERSCORED, 5, 2);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    shelved(
        &conn,
        tree.path(),
        "en",
        &["Manga"],
        Some(("en", "official")),
    );
    derive::derive(&conn).expect("hashes them");
    let host = work_holding(&conn, tree.path(), &short);
    let mover = work_holding(&conn, tree.path(), &tall);
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [mover], |r| r.get(0))
        .expect("the mover's hub");
    assert_eq!(
        (work_holding(&conn, tree.path(), &english), hub.as_str()),
        (mover, "en"),
        "the fixture: the mover's work keeps its hub on en"
    );
    read_on(&conn, host, 1, "on-a");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &short),
        &whole(&conn, &b, &tall),
        0.97,
    );

    derive::derive(&conn).expect("derives");

    let set: i64 = conn
        .query_row(
            "SELECT e.work_id FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE s.path = ?1",
            [tree.path().join(&short).to_string_lossy()],
            |r| r.get(0),
        )
        .expect("the set's work");
    assert_eq!(
        set, host,
        "the fixture: the set lands on the host's work by its address"
    );
    let linked = laid(&conn, tree.path());
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(commits, 0, "a second derive commits nothing");

    let (cost, _) = scan::removal_cost(&conn, b.id).expect("costs b");
    let (removed, _) = scan::remove_root(&conn, b.id).expect("removes b");

    assert_eq!(removed, cost, "the removal answers what its rehearsal said");
    assert_eq!(
        (removed.works, removed.positions),
        (0, 0),
        "no work and no place taken"
    );
    assert_eq!(
        (
            work_holding(&conn, tree.path(), &short),
            rows_on(&conn, host)
        ),
        (host, rows(1, "on-a")),
        "the host's copy and rows on the host's work"
    );
    assert!(
        linked.contains(&edition_of(
            SPACED,
            5.0,
            "raw",
            &[&tall],
            Some(pair),
            &[(&short, "name", None)],
        )),
        "while linked, the host's copy a spare by name: {linked:?}"
    );
}

/// As [`a_set_on_the_hosts_own_work_keeps_its_rows_through_a_removal`]: the
/// mover's work keeps its hub on `en`, so the set, showing the moved copy,
/// lands on the host's work. The `raw` edition the moved copy left on the
/// mover's work is one this derive did not write, every file of it now on
/// the host's set, so it is retired and counted, and the moved copy shows on
/// one work; the mover's work keeps `en` and its reader's place and note on
/// `raw`. Left standing, `raw` would show the moved copy on both works.
#[test]
fn a_moved_copy_leaves_no_edition_on_the_movers_work() {
    let tree = crate::tests::tempdir("content-moved-leaves-no-edition");
    let short = format!("a/{SPACED}/{SPACED} v05.cbz");
    let tall = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&short), &[1200; 5], 0);
    crate::derive::tests::write_heights(&tree.path().join(&tall), &[1600; 3], 10);
    spelled(tree.path(), "en", UNDERSCORED, 5, 2);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    shelved(
        &conn,
        tree.path(),
        "en",
        &["Manga"],
        Some(("en", "official")),
    );
    derive::derive(&conn).expect("hashes them");
    let host = work_holding(&conn, tree.path(), &short);
    let mover = work_holding(&conn, tree.path(), &tall);
    read_on(&conn, mover, 2, "on-b");
    paired(
        &conn,
        &whole(&conn, &a, &short),
        &whole(&conn, &b, &tall),
        0.97,
    );

    let report = derive::derive(&conn).expect("derives");

    let holders: Vec<i64> = conn
        .prepare(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path = ?1
             UNION
             SELECT e.work_id FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE s.path = ?1",
        )
        .and_then(|mut stmt| {
            stmt.query_map([tree.path().join(&tall).to_string_lossy()], |r| r.get(0))?
                .collect()
        })
        .expect("reads the works holding it");
    assert_eq!(holders, [host], "the moved copy on the host's set alone");
    assert_eq!(
        (standing(&conn, mover).1, rows_on(&conn, mover)),
        (vec!["en".to_owned()], rows(2, "on-b")),
        "the mover's work keeps en and its rows"
    );
    assert_eq!(report.retired_editions, 1, "the edition it left is counted");
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(commits, 0, "a second derive commits nothing");
}

/// As [`a_set_on_the_hosts_own_work_keeps_its_rows_through_a_removal`], with
/// the host's copy renamed while the set is linked, its bytes unchanged: it
/// is the copy the host's work held, found there by its digest, so it stays
/// a spare by name at its new path and removing the mover's directory still
/// keeps the host's work and its rows. Found by its path alone, it would be
/// a spare by content from then on, and the removal would take them.
#[test]
fn a_host_copy_renamed_while_linked_keeps_the_hosts_work_through_a_removal() {
    let tree = crate::tests::tempdir("content-rows-host-renamed");
    let short = format!("a/{SPACED}/{SPACED} v05.cbz");
    let renamed = format!("a/{SPACED}/{SPACED} v05b.cbz");
    let tall = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&short), &[1200; 5], 0);
    crate::derive::tests::write_heights(&tree.path().join(&tall), &[1600; 3], 10);
    spelled(tree.path(), "en", UNDERSCORED, 5, 2);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    shelved(
        &conn,
        tree.path(),
        "en",
        &["Manga"],
        Some(("en", "official")),
    );
    derive::derive(&conn).expect("hashes them");
    let host = work_holding(&conn, tree.path(), &short);
    read_on(&conn, host, 1, "on-a");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &short),
        &whole(&conn, &b, &tall),
        0.97,
    );
    derive::derive(&conn).expect("links");
    let set = |path: &str| -> Vec<Laid> {
        vec![
            edition_of(
                SPACED,
                5.0,
                "raw",
                &[&tall],
                Some(pair),
                &[(path, "name", None)],
            ),
            edition_of(
                UNDERSCORED,
                5.0,
                "en",
                &[&format!("en/{UNDERSCORED}/{UNDERSCORED} v05.cbz")],
                None,
                &[],
            ),
        ]
    };
    assert_eq!(
        laid(&conn, tree.path()),
        set(&short),
        "the fixture: on the host's work, its copy a spare by name"
    );

    std::fs::rename(tree.path().join(&short), tree.path().join(&renamed)).expect("renames");
    scan::scan_root(&conn, &a).expect("walks a again");
    derive::derive(&conn).expect("derives after the rename");

    assert_eq!(
        laid(&conn, tree.path()),
        set(&renamed),
        "still a spare by name"
    );
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(commits, 0, "a second derive commits nothing");
    let (cost, _) = scan::removal_cost(&conn, b.id).expect("costs b");
    let (removed, _) = scan::remove_root(&conn, b.id).expect("removes b");
    assert_eq!(removed, cost, "the removal answers what its rehearsal said");
    assert_eq!(
        (removed.works, removed.positions),
        (0, 0),
        "no work and no place taken"
    );
    assert_eq!(
        (
            work_holding(&conn, tree.path(), &renamed),
            rows_on(&conn, host)
        ),
        (host, rows(1, "on-a")),
        "the host's copy and rows on the host's work"
    );
}

/// v05 spelled two ways, `b` holding v05 and v05b, three pages each: the
/// set joined `a`'s copy through `b`'s v05, `a`'s shown by its name, and
/// an admin shows v05b, which no pair names. The set stays on `a`'s work,
/// v05b shown by the pick, `a`'s copy a spare by name and `b`'s v05 by the
/// pair; `a`'s work keeps its reader's rows and `b`'s waits with its own.
/// Linked through its shown copy alone, the pick would part the set, v05b and
/// v05 going back to `b`'s work. Undone, the pick leaves the set as it was.
#[test]
fn a_pick_of_a_movers_copy_no_pair_names_keeps_the_set_linked() {
    let tree = crate::tests::tempdir("content-pick-keeps-link");
    let host_copy = spelled(tree.path(), "a", SPACED, 5, 3);
    let paired_copy = spelled(tree.path(), "b", UNDERSCORED, 5, 3);
    let other = format!("{UNDERSCORED}/{UNDERSCORED} v05b.cbz");
    let other_copy = format!("b/{other}");
    write_archive(&tree.path().join(&other_copy), 3);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let host = work_holding(&conn, tree.path(), &host_copy);
    let mover = work_holding(&conn, tree.path(), &paired_copy);
    read_on(&conn, host, 1, "on-a");
    read_on(&conn, mover, 2, "on-b");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &host_copy),
        &whole(&conn, &b, &paired_copy),
        0.97,
    );
    derive::derive(&conn).expect("derives the link");
    let linked = [edition_of(
        SPACED,
        5.0,
        "raw",
        &[&host_copy],
        None,
        &[
            (&paired_copy, "content", Some(pair)),
            (&other_copy, "content", Some(pair)),
        ],
    )];
    assert_eq!(
        (
            laid(&conn, tree.path()),
            work_holding(&conn, tree.path(), &host_copy)
        ),
        (linked.to_vec(), host),
        "the fixture: one set on a's work, a's copy shown by its name"
    );
    let picked = pick_at(&conn, b.id, &other);

    derive::derive(&conn).expect("derives the pick");

    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&other_copy],
            Some(pair),
            &[
                (&host_copy, "name", None),
                (&paired_copy, "content", Some(pair))
            ],
        )],
        "v05b shown by the pick, in the set still"
    );
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), Some("pick".to_owned()))],
        "and why"
    );
    assert_eq!(
        work_holding(&conn, tree.path(), &other_copy),
        host,
        "on a's work"
    );
    assert_eq!(rows_on(&conn, host), rows(1, "on-a"), "with a's rows");
    assert_eq!(standing(&conn, mover), WAITING, "b's work waits");
    assert_eq!(rows_on(&conn, mover), rows(2, "on-b"), "with its rows");
    let changes = conn.total_changes();
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a second derive after the pick writes nothing"
    );

    assert!(
        crate::copies::drop_pick(&conn, &picked).expect("drops the pick"),
        "the pick stood"
    );
    derive::derive(&conn).expect("derives the undo");

    assert_eq!(
        (
            laid(&conn, tree.path()),
            work_holding(&conn, tree.path(), &host_copy)
        ),
        (linked.to_vec(), host),
        "undone: a's copy shown again, on a's work"
    );
}

/// The mover's own set shows its taller copy, v05b, which no pair names,
/// with v05, which a pair names with the host's copy, its spare: linked
/// through v05, the set shows v05b and takes the mover's work by its content,
/// v05b being that work's hub. The host's copy is a spare by content there,
/// so the host's work waits with its reader's rows rather than fold them onto
/// the set's, and a Split brings each file back to its own work and rows.
/// Filed as a spare by name, the host's copy would fold the host's work, rows
/// and all, onto the set's.
#[test]
fn a_set_linked_through_a_spare_keeps_the_hosts_rows_off_the_movers_work() {
    let tree = crate::tests::tempdir("content-link-through-a-spare");
    let host_copy = format!("a/{SPACED}/{SPACED} v05.cbz");
    let paired_copy = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    let tall_copy = format!("b/{UNDERSCORED}/{UNDERSCORED} v05b.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&host_copy), &[1200; 3], 0);
    crate::derive::tests::write_heights(&tree.path().join(&paired_copy), &[1200; 3], 10);
    crate::derive::tests::write_heights(&tree.path().join(&tall_copy), &[1600; 3], 20);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    assert_eq!(
        laid(&conn, tree.path()),
        [
            edition_of(SPACED, 5.0, "raw", &[&host_copy], None, &[]),
            edition_of(
                UNDERSCORED,
                5.0,
                "raw",
                &[&tall_copy],
                None,
                &[(&paired_copy, "name", None)]
            ),
        ],
        "the fixture: b's v05b shows by its height, v05 its spare"
    );
    let host = work_holding(&conn, tree.path(), &host_copy);
    let mover = work_holding(&conn, tree.path(), &tall_copy);
    read_on(&conn, host, 1, "on-a");
    read_on(&conn, mover, 2, "on-b");
    let pair = paired(
        &conn,
        &whole(&conn, &a, &host_copy),
        &whole(&conn, &b, &paired_copy),
        0.97,
    );

    let report = derive::derive(&conn).expect("derives the link");

    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&tall_copy],
            Some(pair),
            &[
                (&host_copy, "content", Some(pair)),
                (&paired_copy, "content", Some(pair))
            ],
        )],
        "one set showing v05b, the host's copy a spare by content"
    );
    assert_eq!(
        work_holding(&conn, tree.path(), &tall_copy),
        mover,
        "the set takes the mover's work by its content"
    );
    assert_eq!(
        (report.emptied_works, report.unfolded_works),
        (0, 0),
        "no fold is tried: {:?}",
        report.unfoldable
    );
    assert_eq!(standing(&conn, host), WAITING, "the host's work waits");
    assert_eq!(rows_on(&conn, host), rows(1, "on-a"), "with its rows");
    assert_eq!(
        rows_on(&conn, mover),
        rows(2, "on-b"),
        "the mover's stay on the set's"
    );
    let changes = conn.total_changes();
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a second derive after the link writes nothing"
    );

    split_apart(&conn, pair);
    derive::derive(&conn).expect("derives the Split");

    assert_eq!(
        (
            work_holding(&conn, tree.path(), &host_copy),
            work_holding(&conn, tree.path(), &tall_copy)
        ),
        (host, mover),
        "each file back on its own work"
    );
    assert_eq!(
        (rows_on(&conn, host), rows_on(&conn, mover)),
        (rows(1, "on-a"), rows(2, "on-b")),
        "each with its own rows"
    );
}

/// v05 spelled two ways, `b` holding v05 (3 pages at 1600) and v05b (3 at
/// 1200) beside `a`'s copy (3 at 1200); `b`'s v05 paired with `a`'s copy at
/// 0.95 and v05b at 0.97. The set shows `b`'s v05, the tallest, and its
/// edition is marked by v05's own pair, as is the host's copy, a spare by
/// content; v05b is a spare by content with its own pair. Taken best first,
/// v05b's pair links the set and would mark the edition and every file it
/// brought, leaving the shown copy's pair on no row. A second derive writes
/// nothing.
#[test]
fn a_set_linked_by_two_pairs_is_marked_by_its_shown_copys() {
    let tree = crate::tests::tempdir("content-two-pairs-marked");
    let host_copy = format!("a/{SPACED}/{SPACED} v05.cbz");
    let paired_copy = format!("b/{UNDERSCORED}/{UNDERSCORED} v05.cbz");
    let other_copy = format!("b/{UNDERSCORED}/{UNDERSCORED} v05b.cbz");
    crate::derive::tests::write_heights(&tree.path().join(&host_copy), &[1200; 3], 0);
    crate::derive::tests::write_heights(&tree.path().join(&paired_copy), &[1600; 3], 10);
    crate::derive::tests::write_heights(&tree.path().join(&other_copy), &[1200; 3], 20);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let a = shelved(&conn, tree.path(), "a", &["Manga"], None);
    let b = shelved(&conn, tree.path(), "b", &["Manga"], None);
    derive::derive(&conn).expect("hashes them");
    let host = whole(&conn, &a, &host_copy);
    let shown = paired(&conn, &host, &whole(&conn, &b, &paired_copy), 0.95);
    let spare = paired(&conn, &host, &whole(&conn, &b, &other_copy), 0.97);

    derive::derive(&conn).expect("derives the link");

    assert_eq!(
        laid(&conn, tree.path()),
        [edition_of(
            SPACED,
            5.0,
            "raw",
            &[&paired_copy],
            Some(shown),
            &[
                (&host_copy, "content", Some(shown)),
                (&other_copy, "content", Some(spare))
            ],
        )],
        "the edition marked by the shown copy's pair, v05b by its own"
    );
    let changes = conn.total_changes();
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a second derive writes nothing"
    );
}

/// v05 spelled two ways, paired at 0.97, so `b`'s copy is a spare by content
/// in `a`'s set; the official English v05, in a series of its own, is paired
/// with `b`'s copy at 0.95. The set joins the English work through that
/// spare: the spare keeps the pair that found it, its row offering that
/// pair's Split, and the English pair marks the edition, which offers its
/// own. Written over by the English pair, the first would sit on no row.
#[test]
fn a_content_spare_keeps_its_pair_when_another_joins_its_set_through_it() {
    let two = spellings("content-spare-joined", [&["Manga"], &["Manga"]], 0.97);
    let conn = two.library.conn();
    let english = spelled(two.tree.path(), "e", "Kaguya English", 5, 3);
    let e = shelved(
        &conn,
        two.tree.path(),
        "e",
        &["Manga"],
        Some(("en", "official")),
    );
    derive::derive(&conn).expect("derives the spellings' set");
    let en = whole(&conn, &e, &english);
    let joined = paired(
        &conn,
        &en,
        &whole(&conn, &two.roots[1], &two.files[1]),
        0.95,
    );

    derive::derive(&conn).expect("derives the join");

    assert_eq!(
        laid(&conn, two.tree.path()),
        [
            edition_of("Kaguya English", 5.0, "en", &[&english], None, &[]),
            edition_of(
                "Kaguya English",
                5.0,
                "raw",
                &[&two.files[0]],
                Some(joined),
                &[(&two.files[1], "content", Some(two.pair))],
            ),
        ],
        "the set on the English work, b's copy keeping the pair that found it"
    );
    let work = work_holding(&conn, two.tree.path(), &english);
    assert_eq!(
        crate::matches::marks(&conn, work)
            .expect("reads the marks")
            .matched,
        BTreeMap::from([(
            "raw".to_owned(),
            crate::matches::Matched {
                id: joined,
                v: 0.95,
                accepted: false
            }
        )]),
        "the edition marked by the English pair, which its Split names"
    );
}

/// Reader 1's place on `work` as `state::progress` answers it, each edition
/// and slot, and each note as `state::notes` does: id, edition, slot, stale.
type Read = (Vec<(String, u32)>, Vec<(String, String, u32, bool)>);

fn read_by_reader_one(conn: &Connection, work: i64) -> Read {
    let places = crate::state::progress(conn, work, 1)
        .expect("reads the position")
        .into_iter()
        .map(|position| (position.edition, position.slot))
        .collect();
    let notes = crate::state::notes(conn, work, 1)
        .expect("reads the notes")
        .notes
        .into_iter()
        .map(|note| (note.id, note.edition, note.slot, note.stale))
        .collect();
    (places, notes)
}

/// The place and the note as stored: each row's edition, slot, and the
/// digest and page its anchor names.
fn stored_rows(conn: &Connection, work: i64) -> Vec<(String, u32, String, u32)> {
    conn.prepare(
        "SELECT edition, slot, at_sha256, at_page FROM progress WHERE work_id = ?1
         UNION ALL
         SELECT edition, slot, at_sha256, at_page FROM note WHERE work_id = ?1",
    )
    .and_then(|mut stmt| {
        stmt.query_map([work], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
            .collect()
    })
    .expect("reads the rows")
}

/// A store from before copies stitched v01 (8 pages) and v01b (6) into `raw`,
/// and its reader stood, with a note, on v01b's page 2, slot 10. The place
/// opens page 2 of `raw` whichever way the copies switch stands (spec §6):
/// off, v01b is `raw`'s spare; on, it is the member of `raw-2`, a copy of
/// `raw`, where a place read by the spares alone opens v01's last page, slot
/// 7; off again, a spare once more. The note never moves to a page it was not
/// written on, so it is stale at its stored slot throughout, and no row is
/// rewritten.
#[test]
fn a_place_in_a_second_stitched_copy_opens_its_page_whichever_way_the_switch_stands() {
    let dir = crate::tests::tempdir("copies-place-stitched-switch");
    foo(dir.path(), &[("Foo v01.cbz", 8), ("Foo v01b.cbz", 6)]);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives");
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("one work");
    let v01b = digest_at(&conn, root.id, "Foo/Foo v01b.cbz");
    read_on(&conn, work, 2, "n1");
    for table in ["progress", "note"] {
        conn.execute(
            &format!(
                "UPDATE {table} SET slot = 10, at_sha256 = ?2, at_nth = 0, at_page = 2,
                        at_half = NULL
                  WHERE work_id = ?1"
            ),
            rusqlite::params![work, v01b],
        )
        .expect("the row as the stitched edition numbered it, on v01b's page 2");
    }
    let rows = stored_rows(&conn, work);
    assert_eq!(
        rows,
        vec![("raw".to_owned(), 10, v01b.clone(), 2); 2],
        "the fixture: a place and a note at slot 10, on v01b's page 2"
    );
    let v01 = under(dir.path(), "Foo v01.cbz");
    let v01b_path = under(dir.path(), "Foo v01b.cbz");
    let a_spare = (
        vec![holding("raw", &v01)],
        vec![("raw".to_owned(), v01b_path.clone())],
    );
    let page_two: Read = (
        vec![("raw".to_owned(), 2)],
        vec![("n1".to_owned(), "raw".to_owned(), 10, true)],
    );
    assert_eq!(
        (editions(&conn), spare_paths(&conn)),
        a_spare,
        "the fixture: v01 shown, v01b its spare"
    );
    assert_eq!(
        read_by_reader_one(&conn, work),
        page_two,
        "the switch off: page 2 of the shown copy, and the note stale"
    );

    each_copy_apart(&conn, &root, true);
    let on = derive::derive(&conn).expect("derives the switch on");

    assert_eq!(
        (editions(&conn), spare_paths(&conn)),
        (
            vec![holding("raw", &v01), holding("raw-2", &v01b_path)],
            vec![]
        ),
        "each copy an edition"
    );
    assert_eq!(
        (on.copy_editions, on.spares, on.retired_editions),
        (1, 0, 0),
        "{on:?}"
    );
    assert_eq!(
        read_by_reader_one(&conn, work),
        page_two,
        "the switch on: the same page of raw, not its last, and the note stale"
    );

    each_copy_apart(&conn, &root, false);
    let off = derive::derive(&conn).expect("derives the switch off");

    assert_eq!(
        (editions(&conn), spare_paths(&conn)),
        a_spare,
        "v01b a spare again"
    );
    assert_eq!(
        (off.copy_editions, off.spares, off.retired_editions),
        (0, 1, 1),
        "{off:?}"
    );
    assert_eq!(
        read_by_reader_one(&conn, work),
        page_two,
        "the switch off again: as before it"
    );
    assert_eq!(stored_rows(&conn, work), rows, "no row is rewritten");
    let changes = conn.total_changes();
    let (commits, again) = crate::derive::tests::commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a second derive writes nothing"
    );
}

/// The same reader where this build stored the place: on the shown v01's
/// third page, then a pick of v01b, then the switch. The stored slot was
/// numbered in one copy, so each step opens the same page number: by the
/// same-page rule while v01 is `raw`'s spare and once it is `raw-2`'s member.
#[test]
fn a_place_stored_on_the_shown_copy_keeps_its_page_number_through_a_pick_and_the_switch() {
    let dir = crate::tests::tempdir("copies-place-pick-switch");
    foo(dir.path(), &[("Foo v01.cbz", 8), ("Foo v01b.cbz", 6)]);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives");
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("one work");
    let v01 = digest_at(&conn, root.id, "Foo/Foo v01.cbz");
    let v01b = digest_at(&conn, root.id, "Foo/Foo v01b.cbz");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated, at_sha256, at_nth, at_page)
         VALUES (1, ?1, 'raw', 2, '2026-11-23 00:00:00', ?2, 0, 2)",
        rusqlite::params![work, v01],
    )
    .expect("a position on the shown copy, at v01's page 2");
    let page_two: Read = (vec![("raw".to_owned(), 2)], vec![]);
    assert_eq!(read_by_reader_one(&conn, work), page_two, "the fixture");

    crate::copies::put_pick(&conn, &v01b, None, std::slice::from_ref(&v01)).expect("picks v01b");
    derive::derive(&conn).expect("derives the pick");
    assert_eq!(
        (editions(&conn), spare_paths(&conn)),
        (
            vec![holding("raw", &under(dir.path(), "Foo v01b.cbz"))],
            vec![("raw".to_owned(), under(dir.path(), "Foo v01.cbz"))]
        ),
        "the pick shows v01b, and v01 is its spare"
    );
    assert_eq!(read_by_reader_one(&conn, work), page_two, "after the pick");

    each_copy_apart(&conn, &root, true);
    derive::derive(&conn).expect("derives the switch");
    assert_eq!(
        (editions(&conn), spare_paths(&conn)),
        (
            vec![
                holding("raw", &under(dir.path(), "Foo v01b.cbz")),
                holding("raw-2", &under(dir.path(), "Foo v01.cbz")),
            ],
            vec![]
        ),
        "each copy an edition, the picked copy keeping the key"
    );
    assert_eq!(
        read_by_reader_one(&conn, work),
        page_two,
        "after the switch"
    );
    assert_eq!(
        stored_rows(&conn, work),
        [("raw".to_owned(), 2, v01, 2)],
        "the row is not rewritten"
    );
}

/// Each edition's key with its members' paths, in member order, by work and
/// key: [`editions`] with two works' editions of one key kept apart.
fn editions_by_work(conn: &Connection) -> Vec<(String, Vec<String>)> {
    let rows: Vec<(i64, String, String)> = conn
        .prepare(
            "SELECT e.work_id, e.key, m.path FROM edition e JOIN member m ON m.edition_id = e.id
              ORDER BY e.work_id, e.key, m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the editions");
    let mut by_edition: Vec<((i64, String), Vec<String>)> = Vec::new();
    for (work, key, path) in rows {
        match by_edition.last_mut() {
            Some((held, paths)) if *held == (work, key.clone()) => paths.push(path),
            _ => by_edition.push(((work, key), vec![path])),
        }
    }
    by_edition
        .into_iter()
        .map(|((_, key), paths)| (key, paths))
        .collect()
}

/// Each path held as a member and as a spare at once.
fn members_and_spares_at_once(conn: &Connection) -> Vec<String> {
    conn.prepare(
        "SELECT DISTINCT s.path FROM spare s JOIN member m ON m.path = s.path ORDER BY s.path",
    )
    .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
    .expect("reads the paths")
}

/// `Foo v01` (10 pages) and `Foo v01b` (5) under one directory, derived:
/// v01 shows by its pages and v01b is its spare.
fn a_copy_and_its_spare(label: &str) -> (crate::tests::TempDir, Library, scan::Root) {
    let dir = crate::tests::tempdir(label);
    foo(dir.path(), &[("Foo v01.cbz", 10), ("Foo v01b.cbz", 5)]);
    let library = Library::open_in_memory().expect("opens");
    let root = {
        let conn = library.conn();
        let root = scanned(&conn, dir.path());
        derive::derive(&conn).expect("derives");
        assert_eq!(
            (editions(&conn), spare_paths(&conn)),
            (
                vec![holding("raw", &under(dir.path(), "Foo v01.cbz"))],
                vec![("raw".to_owned(), under(dir.path(), "Foo v01b.cbz"))]
            ),
            "the fixture: v01 shows and v01b is its spare"
        );
        root
    };
    (dir, library, root)
}

/// A derive of the store as it stands commits nothing.
fn a_second_derive_writes_nothing(conn: &Connection) {
    let changes = conn.total_changes();
    derive::derive(conn).expect("derives again");
    assert_eq!(
        conn.total_changes(),
        changes,
        "a second derive writes nothing"
    );
}

/// v01 deleted and v01b renamed `Foo v02`: v01's work, which no group
/// writes now, stands missing with no spare row, as the path it listed is
/// gone from the scan and its bytes are v02's work's member; neither edition
/// shows a copy over another.
#[test]
fn a_work_no_group_writes_keeps_no_spare_whose_file_is_gone() {
    let (dir, library, root) = a_copy_and_its_spare("copies-stale-spare-gone");
    let conn = library.conn();
    let foo_dir = dir.path().join("Foo");
    std::fs::remove_file(foo_dir.join("Foo v01.cbz")).expect("deletes v01");
    std::fs::rename(foo_dir.join("Foo v01b.cbz"), foo_dir.join("Foo v02.cbz"))
        .expect("renames v01b");
    scan::scan_root(&conn, &root).expect("walks again");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        editions_by_work(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw", &under(dir.path(), "Foo v02.cbz")),
        ],
        "v01's work stands beside v02's"
    );
    assert_eq!(spare_paths(&conn), [], "no spare row stands");
    assert_eq!(
        shown_by_stored(&conn),
        [("raw".to_owned(), None), ("raw".to_owned(), None)],
        "neither edition shows a copy over another"
    );
    a_second_derive_writes_nothing(&conn);
}

/// v01 deleted and a rule filing v01b under Bar: v01's work, which no group
/// writes now, stands missing with no spare row, and no path is a member and
/// a spare at once, as v01b is Bar's work's member.
#[test]
fn a_work_no_group_writes_keeps_no_spare_another_work_holds() {
    let (dir, library, root) = a_copy_and_its_spare("copies-stale-spare-elsewhere");
    let conn = library.conn();
    std::fs::remove_file(dir.path().join("Foo").join("Foo v01.cbz")).expect("deletes v01");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'regex', 'v01b', 'name', 'Bar')",
        [],
    )
    .expect("a rule filing v01b under Bar");
    scan::scan_root(&conn, &root).expect("walks again");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        editions_by_work(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw", &under(dir.path(), "Foo v01b.cbz")),
        ],
        "v01's work stands beside Bar's"
    );
    assert_eq!(spare_paths(&conn), [], "no spare row stands");
    assert_eq!(
        members_and_spares_at_once(&conn),
        Vec::<String>::new(),
        "no path is a member and a spare at once"
    );
    a_second_derive_writes_nothing(&conn);
}

/// v01 deleted and a rule filing v01b under Bar, whose taller copy shows:
/// v01's work, which no group writes now, keeps no spare row, so v01b is a
/// spare of Bar's work alone.
#[test]
fn a_work_no_group_writes_keeps_no_spare_another_work_spares() {
    let (dir, library, root) = a_copy_and_its_spare("copies-stale-spare-spared");
    let conn = library.conn();
    let bar = dir.path().join("Bar").join("Bar v01.cbz");
    write_archive(&bar, 20);
    std::fs::remove_file(dir.path().join("Foo").join("Foo v01.cbz")).expect("deletes v01");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'regex', 'v01b', 'name', 'Bar')",
        [],
    )
    .expect("a rule filing v01b under Bar");
    scan::scan_root(&conn, &root).expect("walks again");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        editions_by_work(&conn),
        [
            holding("raw", &under(dir.path(), "Foo v01.cbz")),
            holding("raw", &bar.to_string_lossy()),
        ],
        "v01's work stands beside Bar's, which shows its own copy"
    );
    assert_eq!(
        spare_paths(&conn),
        [("raw".to_owned(), under(dir.path(), "Foo v01b.cbz"))],
        "v01b is a spare of Bar's work alone"
    );
    a_second_derive_writes_nothing(&conn);
}
