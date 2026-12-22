//! A loose chapter placed in the volume its pages pair with: §4 of
//! `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`.
//! Each fixture is one library matching by content, its volumes under `raw/S/`
//! (key `raw`) and its chapters under `fan/S/` (key `fan`), each file of
//! three pages, and its pairs stored through a lookup's mark, as the match
//! pass stores them, so derive reads only what it may.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::Connection;

use rusqlite::types::Value;
use taiyaku_core::{Alignment, Half, MemberPage, PageRange, RunEntry, Slot, SlotSpan, Source};

use super::super::chapter_tests::{
    Hands, archives, chapter_of, derived, digest_at, digest_of, entry_id, entry_of, hands,
    matching_off, page_at, readers_rows, shelved_in, unhanded,
};
use super::super::copy_sets::tests::{SPACED, UNDERSCORED};
use super::super::tests::commits_during;
use crate::chapter_entry::{Place, place_of};
use crate::chapter_matches::{self, ChapterMark, Kind, NewChapterPair};
use crate::follow::tests::{Stored, a_mark, column, moved, table};
use crate::project;
use crate::scan::tests::{DOUBLE, SINGLE, write_archive_labelled, write_sized};
use crate::state::{put_alignments, put_notes, put_progress};
use crate::{Library, NOTES_VERSION, Note, Notes, Progress, derive};

/// The versions every pair and mark here is stored under, and the
/// fingerprint layout a chapter is read whole at.
const VERSION: u32 = 3;

/// `files`, each a path under the tree, written and walked as one library,
/// `raw` and `fan` its directories, and derived once, so each file is a
/// member whose digest a pair can name.
fn shelf(label: &str, files: &[&str]) -> (crate::tests::TempDir, Library) {
    let paged: Vec<(&str, usize)> = files.iter().map(|file| (*file, 3)).collect();
    shelf_paged(label, &paged)
}

/// [`shelf`], each file of the pages given beside it.
fn shelf_paged(label: &str, files: &[(&str, usize)]) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    for (file, pages) in files {
        archives(tree.path(), &[file], *pages);
    }
    walked(tree)
}

/// The files written under `tree`, walked as [`shelf`] walks them and
/// derived once.
fn walked(tree: crate::tests::TempDir) -> (crate::tests::TempDir, Library) {
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
        derive::derive(&conn).expect("derives");
    }
    (tree, library)
}

/// A `volume` pair from the chapter file `chapter` to the volume file
/// `volume` at `c`, of `chapter_slots` against `other_slots`, stored with
/// the chapter's lookup at [`VERSION`], so derive reads it.
pub(crate) fn volume_pair(
    conn: &Connection,
    chapter: &str,
    volume: &str,
    c: f64,
    chapter_slots: u32,
    other_slots: u32,
) {
    store_pair(
        conn,
        (&digest_named(conn, chapter), &digest_named(conn, volume)),
        c,
        (chapter_slots, other_slots),
        VERSION,
    );
}

/// A `(start, end)` page span in a test fixture's paired runs.
pub(crate) type PageSpan = (u32, u32);

/// A `volume` pair (10 slots against 30) from `chapter` to `volume` at `c`,
/// with `runs` (chapter pages to volume pages) and the page counts given,
/// stored with the chapter's lookup at [`VERSION`].
fn volume_pair_runs(
    conn: &Connection,
    chapter: &str,
    volume: &str,
    c: f64,
    runs: &[(PageSpan, PageSpan)],
    (chapter_pages, other_pages): (u32, u32),
) {
    let (chapter, volume) = (digest_named(conn, chapter), digest_named(conn, volume));
    chapter_matches::store(
        conn,
        &chapter,
        &[NewChapterPair {
            kind: Kind::Volume,
            chapter: chapter.clone(),
            other: volume.clone(),
            c,
            long_paired: 10,
            span: 10,
            chapter_slots: 10,
            other_slots: 30,
            chapter_pages,
            other_pages,
            floor: None,
            runs: runs
                .iter()
                .map(|&((cs, ce), (vs, ve))| (PageRange::new(cs, ce), PageRange::new(vs, ve)))
                .collect(),
            volume_pages: None,
        }],
        &[volume.as_str()],
        &mark(VERSION),
    )
    .expect("stores the pair with runs");
}

/// A `same_number` pair with both lookups marked, so derive can read it.
pub(crate) fn copy_pair(conn: &Connection, a: &str, b: &str, c: f64, a_slots: u32, b_slots: u32) {
    let (a, b) = (digest_named(conn, a), digest_named(conn, b));
    let pages = |digest: &str| {
        conn.query_row(
            "SELECT pages FROM scan_entry WHERE sha256 = ?1 AND pages IS NOT NULL LIMIT 1",
            [digest],
            |row| row.get(0),
        )
        .expect("reads the chapter's pages")
    };
    chapter_matches::store(
        conn,
        &a,
        &[NewChapterPair {
            kind: Kind::SameNumber,
            chapter: a.clone(),
            other: b.clone(),
            c,
            long_paired: a_slots.min(b_slots),
            span: a_slots,
            chapter_slots: a_slots,
            other_slots: b_slots,
            chapter_pages: pages(&a),
            other_pages: pages(&b),
            floor: None,
            runs: Vec::new(),
            volume_pages: None,
        }],
        &[],
        &mark(VERSION),
    )
    .expect("stores the copy pair");
    chapter_matches::store(conn, &b, &[], &[], &mark(VERSION)).expect("marks the other copy");
}

/// The digest of the one file the walk found named `name`, in whichever
/// directory, whether a member, a spare or neither holds it: a copy picked out
/// of view, or a chapter once it is a spare, is no member.
pub(crate) fn digest_named(conn: &Connection, name: &str) -> String {
    let found: BTreeSet<String> = conn
        .prepare("SELECT rel_path, sha256 FROM scan_entry WHERE sha256 IS NOT NULL")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get(1)?)))?
                .collect::<Result<Vec<(String, String)>, _>>()
        })
        .expect("reads the walk's files")
        .into_iter()
        .filter(|(rel_path, _)| super::super::chapter_tests::file_name(rel_path) == name)
        .map(|(_, digest)| digest)
        .collect();
    assert_eq!(found.len(), 1, "one file named {name}: {found:?}");
    found.into_iter().next().expect("one file")
}

/// [`volume_pair`] at 10 slots against 30.
fn paired(conn: &Connection, chapter: &str, volume: &str, c: f64) {
    volume_pair(conn, chapter, volume, c, 10, 30);
}

/// A `volume` pair from the digest `chapter` to the digest `volume`, stored
/// with the chapter's lookup under `version`, which becomes its mark.
fn store_pair(
    conn: &Connection,
    (chapter, volume): (&str, &str),
    c: f64,
    (chapter_slots, other_slots): (u32, u32),
    version: u32,
) {
    chapter_matches::store(
        conn,
        chapter,
        &[NewChapterPair {
            kind: Kind::Volume,
            chapter: chapter.to_owned(),
            other: volume.to_owned(),
            c,
            long_paired: chapter_slots,
            span: chapter_slots,
            chapter_slots,
            other_slots,
            chapter_pages: 3,
            other_pages: 3,
            floor: None,
            runs: Vec::new(),
            volume_pages: None,
        }],
        &[volume],
        &mark(version),
    )
    .expect("stores the pair");
}

/// A lookup's mark under `version`.
fn mark(version: u32) -> ChapterMark {
    ChapterMark {
        reading: None,
        volumes: "volumes".to_owned(),
        libraries: None,
        fingerprint_version: version,
        scorer_version: version,
    }
}

/// A file the works hold: its work's volume, whether that work is an entry,
/// its edition's key, `member` or `spare`, and its file name.
type Held = (Option<f64>, bool, String, String, String);

/// Every file the works hold: the volumes' works by volume and then the
/// entries, each by edition key, its members in their order before its
/// spares.
fn held(conn: &Connection) -> Vec<Held> {
    conn.prepare(
        "SELECT w.volume, w.chapter_entry, e.key, 'member', m.path, 0, m.ordinal FROM member m
           JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
         UNION ALL
         SELECT w.volume, w.chapter_entry, e.key, 'spare', s.path, 1, 0 FROM spare s
           JOIN edition e ON e.id = s.edition_id JOIN work w ON w.id = e.work_id
         ORDER BY 2, 1, 3, 6, 7, 5",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                super::super::chapter_tests::file_name(&r.get::<_, String>(4)?),
            ))
        })?
        .collect()
    })
    .expect("reads the files the works hold")
}

/// A member of volume `volume`'s work under `key`.
fn in_volume(volume: f64, key: &str, name: &str) -> Held {
    (
        Some(volume),
        false,
        key.to_owned(),
        "member".to_owned(),
        name.to_owned(),
    )
}

/// A member of the series' chapter entry under `key`.
fn in_entry(key: &str, name: &str) -> Held {
    (
        None,
        true,
        key.to_owned(),
        "member".to_owned(),
        name.to_owned(),
    )
}

/// The hub of volume `volume`'s work.
fn hub_of(conn: &Connection, volume: f64) -> String {
    conn.query_row("SELECT hub FROM work WHERE volume = ?1", [volume], |r| {
        r.get(0)
    })
    .expect("the volume's work")
}

/// A spare of volume `volume`'s work under `key`.
fn spare_in_volume(volume: f64, key: &str, name: &str) -> Held {
    (
        Some(volume),
        false,
        key.to_owned(),
        "spare".to_owned(),
        name.to_owned(),
    )
}

/// A spare of the series' chapter entry under `key`.
fn spare_in_entry(key: &str, name: &str) -> Held {
    (
        None,
        true,
        key.to_owned(),
        "spare".to_owned(),
        name.to_owned(),
    )
}

/// Every spare's file name, how it was found and the pair that found it, by
/// file name.
fn spares_found(conn: &Connection) -> Vec<(String, String, Option<i64>)> {
    let mut found: Vec<(String, String, Option<i64>)> = conn
        .prepare("SELECT path, how, pair_id FROM spare")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    super::super::chapter_tests::file_name(&r.get::<_, String>(0)?),
                    r.get(1)?,
                    r.get(2)?,
                ))
            })?
            .collect()
        })
        .expect("reads the spares");
    found.sort();
    found
}

/// Each member's file name and its copy's chapter reading
/// (`copy_chapter`), then each spare's, each by file name.
fn copy_chapters(conn: &Connection) -> Vec<(String, String, Option<bool>)> {
    let mut read: Vec<(String, String, Option<bool>)> = conn
        .prepare(
            "SELECT path, 'member', copy_chapter FROM member
             UNION ALL SELECT path, 'spare', copy_chapter FROM spare",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    super::super::chapter_tests::file_name(&r.get::<_, String>(0)?),
                    r.get(1)?,
                    r.get(2)?,
                ))
            })?
            .collect()
        })
        .expect("reads each copy's chapter reading");
    read.sort_by(|a, b| (&a.1, &a.0).cmp(&(&b.1, &b.0)));
    read
}

/// `digest` read whole at [`VERSION`], so the match pass lists its file.
fn read_whole(conn: &Connection, digest: &str) {
    conn.execute(
        "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
         VALUES (?1, ?2, 'whole', 3, x'00')",
        rusqlite::params![digest, VERSION],
    )
    .expect("reads the file whole");
}

/// v01 and its chapter c001 both under `raw/S/`, so the chapter's key is the
/// volume file's own; both read whole; c001's pages taller than v01's, as
/// `page_height` rows, since derive measures no edition of one copy; and
/// c001 paired with v01 at 0.95, not yet derived. v01's pages are labelled
/// by a name rather than by its path, so its digest is the same on every run
/// and a test breaking a tie by digest reads one answer.
pub(crate) fn beside_its_volume(label: &str) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    crate::scan::tests::write_archive_labelled(
        &tree.path().join("raw/S/S v01.cbz"),
        3,
        "jpg",
        "v01 raw",
    );
    archives(tree.path(), &["raw/S/S - c001.cbz"], 3);
    let (tree, library) = walked(tree);
    {
        let conn = library.conn();
        for (name, height) in [("S v01.cbz", 1200), ("S - c001.cbz", 1800)] {
            let digest = digest_of(&conn, name);
            read_whole(&conn, &digest);
            crate::copies::put_height(&conn, &digest, Some(height)).expect("stores the height");
        }
        paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);
    }
    (tree, library)
}

const C004: &str = "S - c004.cbz";
const GROUP_A: &str = "S - c005 [GroupA].cbz";
const GROUP_B: &str = "S - c005 [GroupB].cbz";

/// An entry with c004 and two copies of c005 under one key, their heights
/// stored and no pair yet. GroupA's smaller digest puts it on the `chapter`
/// side of a pair, whatever the page counts used here.
pub(crate) fn copies_in_entry(
    label: &str,
    heights: (u32, u32),
    pages: (usize, usize),
) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["fan/S/S - c004.cbz"], 3);
    for (name, pages, bytes) in [(GROUP_A, pages.0, "copy C"), (GROUP_B, pages.1, "copy B")] {
        write_archive_labelled(&tree.path().join("fan/S").join(name), pages, "jpg", bytes);
    }
    let (tree, library) = walked(tree);
    {
        let conn = library.conn();
        let (a, b) = (digest_named(&conn, GROUP_A), digest_named(&conn, GROUP_B));
        assert!(a < b, "GroupA must be on the chapter side of the pair");
        for (digest, height) in [(a, heights.0), (b, heights.1)] {
            crate::copies::put_height(&conn, &digest, Some(height)).expect("stores the height");
        }
    }
    (tree, library)
}

#[test]
fn a_copy_pair_under_the_copy_bar_links_nothing() {
    let (_tree, library) = copies_in_entry("chapter-copy-under-bar", (1600, 1800), (3, 3));
    let conn = library.conn();
    copy_pair(&conn, GROUP_A, GROUP_B, 0.56, 8, 8);

    derive::derive(&conn).expect("derives below the copy bar");

    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_A),
            in_entry("fan", GROUP_B),
        ]
    );
}

#[test]
fn a_library_showing_each_copy_keeps_chapter_copies_apart() {
    let (_tree, library) = copies_in_entry("chapter-copy-show-each", (1600, 1800), (3, 3));
    let conn = library.conn();
    let manga = conn
        .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
            r.get(0)
        })
        .expect("reads Manga's id");
    crate::libraries::set_each_copy_an_edition(&conn, manga, true).expect("shows each copy");
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_A),
            in_entry("fan", GROUP_B),
        ]
    );
}

/// Walk the `fan` directory again after changing a chapter's path.
fn rescan_fan(conn: &Connection) {
    let fan = crate::scan::roots(conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with("fan"))
        .expect("the fan directory");
    crate::scan::scan_root(conn, &fan).expect("walks fan again");
}

#[test]
fn a_copy_pair_whose_readings_differ_now_links_nothing() {
    let (tree, library) = copies_in_entry("chapter-copy-renumbered", (1600, 1800), (3, 3));
    let conn = library.conn();
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
    let renamed = "S - c006 [GroupB].cbz";
    let directory = tree.path().join("fan/S");
    std::fs::rename(directory.join(GROUP_B), directory.join(renamed)).expect("renames GroupB");
    rescan_fan(&conn);

    derive::derive(&conn).expect("derives after renumbering");

    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_A),
            in_entry("fan", renamed),
        ],
        "a pair from c005 cannot set aside one of c005 and c006"
    );

    let tree = crate::tests::tempdir("chapter-copy-numberless");
    let directory = tree.path().join("Titletree/mangas/X (EN)/S");
    let a = "GroupA_Chapter 5.cbz";
    let b = "GroupB_Chapter 5.cbz";
    for (name, label) in [(C004, "chapter 4"), (a, "copy C"), (b, "copy B")] {
        write_archive_labelled(&directory.join(name), 3, "jpg", label);
    }
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    assert_eq!(entry_of(&conn, "S"), [C004, a, b]);
    copy_pair(&conn, a, b, 0.8, 8, 8);
    let (extra_a, extra_b) = ("GroupA_Extra.cbz", "GroupB_Extra.cbz");
    for (old, new) in [(a, extra_a), (b, extra_b)] {
        assert_eq!(place_of(new, None), Place::Numberless);
        std::fs::rename(directory.join(old), directory.join(new)).expect("renames a chapter");
    }
    crate::scan::scan_root(&conn, &root).expect("walks Titletree again");

    derive::derive(&conn).expect("derives after both copies lose their number");

    assert_eq!(
        entry_of(&conn, "S"),
        [C004, extra_a, extra_b],
        "two numberless chapters both show at the entry's end"
    );
    assert_eq!(spare_columns(&conn), []);
}

#[test]
fn a_byte_spares_name_does_not_change_the_primary_chapters_place() {
    let (tree, library) = copies_in_entry("chapter-copy-byte-alias", (1800, 1600), (3, 3));
    let conn = library.conn();
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
    let duplicate = "S - c006 [GroupA].cbz";
    let directory = tree.path().join("fan/S");
    std::fs::copy(directory.join(GROUP_A), directory.join(duplicate)).expect("copies GroupA");
    rescan_fan(&conn);

    derive::derive(&conn).expect("derives with GroupA's bytes under another name");

    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_A),
            spare_in_entry("fan", GROUP_B),
            spare_in_entry("fan", duplicate),
        ],
        "the pair still links the two primary c005 files"
    );
}

#[test]
fn a_place_on_a_copy_set_aside_opens_the_shown_copys_page() {
    let (_tree, library) = copies_in_entry("chapter-copy-readers", (1800, 1600), (3, 3));
    let mut conn = library.conn();
    let entry = entry_id(&conn, "S");
    a_place_and_a_note(&conn, entry, "fan", 7);
    let (positions, notes) = (table(&conn, "progress"), table(&conn, "note"));
    let page = Some((GROUP_B.to_owned(), 1));
    assert_eq!(
        readers_rows(&conn),
        [("note", entry, page.clone()), ("progress", entry, page)],
        "both rows start at slot 7, GroupB's second page"
    );
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

    let report = derive::derive(&conn).expect("derives the copy pick with reader rows");

    let page = Some((GROUP_A.to_owned(), 1));
    assert_eq!(
        readers_rows(&conn),
        [("note", entry, page.clone()), ("progress", entry, page)],
        "both rows land at slot 4, GroupA's second page"
    );
    assert_eq!(
        spare_columns(&conn),
        [(
            GROUP_B.to_owned(),
            "name".to_owned(),
            None,
            0,
            3,
            Some(true)
        )]
    );
    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (
            vec![moved(&positions[0], entry, 4)],
            vec![moved(&notes[0], entry, 4)]
        ),
        "the original rows and their GroupB anchors are kept"
    );
    assert_eq!(report.waiting_rows, 0);
    let (commits, again) = commits_during(&mut conn, derive::derive);
    assert_eq!(again.expect("derives again").waiting_rows, 0);
    assert_eq!(
        commits, 0,
        "a slot already on the shown page needs no write"
    );
}

#[test]
fn a_place_past_the_shown_chapter_ends_on_that_chapters_last_page() {
    let (tree, library) = copies_in_entry("chapter-copy-shorter", (1800, 1600), (3, 4));
    let conn = library.conn();
    let next = "S - c006.cbz";
    archives(tree.path(), &["fan/S/S - c006.cbz"], 3);
    rescan_fan(&conn);
    derive::derive(&conn).expect("derives the entry with its next chapter");
    let entry = entry_id(&conn, "S");
    assert_eq!(entry_of(&conn, "S"), [C004, GROUP_A, GROUP_B, next]);
    assert_eq!(
        page_at(&conn, entry, "fan", 9),
        Some((GROUP_B.to_owned(), 3))
    );
    a_place_and_a_note(&conn, entry, "fan", 9);
    let (positions, notes) = (table(&conn, "progress"), table(&conn, "note"));
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

    let report = derive::derive(&conn).expect("derives with the shorter, taller copy shown");

    assert_eq!(entry_of(&conn, "S"), [C004, GROUP_A, next]);
    let page = Some((GROUP_A.to_owned(), 2));
    assert_eq!(
        readers_rows(&conn),
        [("note", entry, page.clone()), ("progress", entry, page)],
        "both rows stop at GroupA's last page, before c006"
    );
    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (
            vec![moved(&positions[0], entry, 5)],
            vec![moved(&notes[0], entry, 5)],
        ),
        "the rows still name GroupB's page"
    );
    assert_eq!(report.waiting_rows, 0);
}

#[test]
fn copies_of_one_number_show_one_in_the_entry() {
    let (tree, library) = copies_in_entry("chapter-copy-pick", (1600, 1800), (3, 3));
    let mut conn = library.conn();
    let without = derive::derive(&conn).expect("derives without a pair");
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

    let with = derive::derive(&conn).expect("derives the copy pick");

    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_B),
            spare_in_entry("fan", GROUP_A),
        ]
    );
    assert_eq!(
        spare_columns(&conn),
        [(
            GROUP_A.to_owned(),
            "name".to_owned(),
            None,
            0,
            3,
            Some(true)
        )]
    );
    assert_eq!(
        (with.spares, with.merged),
        (without.spares + 1, without.merged - 1)
    );
    assert_eq!(
        (without.chapters_in_entries, with.chapters_in_entries),
        (3, 3)
    );
    let tables = every_table(&conn);
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(commits, 0, "the same copy pick writes nothing");
    assert_eq!(every_table(&conn), tables);

    let duplicate = "S - c005 [GroupA] (1).cbz";
    let directory = tree.path().join("fan/S");
    std::fs::copy(directory.join(GROUP_A), directory.join(duplicate)).expect("copies GroupA");
    let fan = crate::scan::roots(&conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with("fan"))
        .expect("the fan directory");
    crate::scan::scan_root(&conn, &fan).expect("walks fan again");

    derive::derive(&conn).expect("derives with GroupA's bytes again");

    assert_eq!(
        spare_columns(&conn),
        [
            (
                GROUP_A.to_owned(),
                "name".to_owned(),
                None,
                0,
                3,
                Some(true)
            ),
            (
                duplicate.to_owned(),
                "bytes".to_owned(),
                None,
                1,
                3,
                Some(true)
            ),
        ]
    );
    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_B),
            spare_in_entry("fan", duplicate),
            spare_in_entry("fan", GROUP_A),
        ]
    );
}

#[test]
fn a_copy_set_is_measured_before_its_pick() {
    let (_tree, library) = copies_in_entry("chapter-copy-measure", (1600, 1800), (3, 3));
    let conn = library.conn();
    let (a, b) = (digest_named(&conn, GROUP_A), digest_named(&conn, GROUP_B));
    conn.execute("DELETE FROM page_height WHERE sha256 = ?1", [&b])
        .expect("forgets GroupB's height");
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

    derive::derive(&conn).expect("derives the copy pick");

    assert_eq!(
        crate::copies::heights(&conn).expect("reads the heights"),
        [(a, Some(1600)), (b, None)].into_iter().collect(),
        "only the copy set is measured; GroupB's fixture pages have no image headers"
    );
}

#[test]
fn a_paused_copy_of_unknown_height_keeps_the_copy_shown() {
    let (_tree, library) = copies_in_entry("chapter-copy-paused", (1800, 1600), (3, 4));
    let mut conn = library.conn();
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
    derive::derive(&conn).expect("derives with both heights");
    let showing_a = [
        in_entry("fan", C004),
        in_entry("fan", GROUP_A),
        spare_in_entry("fan", GROUP_B),
    ];
    assert_eq!(held(&conn), showing_a, "GroupA is taller");

    let fan = crate::scan::roots(&conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with("fan"))
        .expect("the fan directory");
    crate::scan::pause(&conn, &[fan]).expect("pauses fan");
    let b = digest_named(&conn, GROUP_B);
    conn.execute("DELETE FROM page_height WHERE sha256 = ?1", [&b])
        .expect("forgets GroupB's height");

    derive::derive(&conn).expect("derives with fan paused");
    assert_eq!(held(&conn), showing_a, "the paused set keeps its member");
    let tables = every_table(&conn);
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("derives again while paused");
    assert_eq!(commits, 0, "the hold writes nothing on the second derive");
    assert_eq!(every_table(&conn), tables);

    crate::copies::put_height(&conn, &b, Some(1800)).expect("stores GroupB's height");
    derive::derive(&conn).expect("derives with both heights again");
    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_B),
            spare_in_entry("fan", GROUP_A),
        ],
        "both heights are known, so GroupB wins on pages"
    );
}

#[test]
fn the_margin_ties_heights_then_more_pages_and_then_the_name_win() {
    for (heights, pages, shown, aside) in [
        ((1800, 1760), (3, 4), GROUP_B, GROUP_A),
        ((1800, 1800), (3, 3), GROUP_A, GROUP_B),
    ] {
        let (_tree, library) = copies_in_entry("chapter-copy-order", heights, pages);
        let conn = library.conn();
        copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

        derive::derive(&conn).expect("derives the copy pick");

        assert_eq!(
            held(&conn),
            [
                in_entry("fan", C004),
                in_entry("fan", shown),
                spare_in_entry("fan", aside),
            ],
            "heights {heights:?}, pages {pages:?}"
        );
    }
}

#[test]
fn copies_under_two_keys_stay_two_editions() {
    let (_tree, library) = shelf(
        "chapter-copy-two-keys",
        &[
            "fan/S/S - c004.cbz",
            "fan/S/S - c005 [GroupA].cbz",
            "raw/S/S - c005 [GroupB].cbz",
        ],
    );
    let conn = library.conn();
    for (name, height) in [(GROUP_A, 1600), (GROUP_B, 1800)] {
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

    derive::derive(&conn).expect("derives the two editions");

    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004),
            in_entry("fan", GROUP_A),
            in_entry("raw", GROUP_B)
        ]
    );
}

#[test]
fn three_copies_linked_by_two_pairs_show_one() {
    const GROUP_C: &str = "S - c005 [GroupC].cbz";
    let held_by_orientation =
        [("copy B", true), ("copy E", false)].map(|(middle_bytes, middle_is_largest)| {
            let tree = crate::tests::tempdir("chapter-copy-chain");
            archives(tree.path(), &["fan/S/S - c004.cbz"], 3);
            for (name, bytes) in [
                (GROUP_A, "copy C"),
                (GROUP_B, middle_bytes),
                (GROUP_C, "copy A"),
            ] {
                write_archive_labelled(&tree.path().join("fan/S").join(name), 3, "jpg", bytes);
            }
            let (_tree, library) = walked(tree);
            let conn = library.conn();
            let (a, b, c) = (
                digest_named(&conn, GROUP_A),
                digest_named(&conn, GROUP_B),
                digest_named(&conn, GROUP_C),
            );
            // With B on the same side of both stored pairs, only walking links
            // in both directions can find all three copies from any starting file.
            assert!(if middle_is_largest {
                a < b && c < b
            } else {
                b < a && b < c
            });
            for (digest, height) in [(a, 1600), (b, 1700), (c, 1800)] {
                crate::copies::put_height(&conn, &digest, Some(height)).expect("stores the height");
            }
            copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
            copy_pair(&conn, GROUP_B, GROUP_C, 0.8, 8, 8);

            derive::derive(&conn).expect("derives the linked copies");

            held(&conn)
        });
    let expected = vec![
        in_entry("fan", C004),
        in_entry("fan", GROUP_C),
        spare_in_entry("fan", GROUP_A),
        spare_in_entry("fan", GROUP_B),
    ];
    assert_eq!(
        held_by_orientation,
        [expected.clone(), expected],
        "GroupB's digest largest, then smallest"
    );
}

fn write_follow_copies(tree: &std::path::Path, fan_a: &str, fan_b: &str) {
    for (name, directory, bytes) in [(GROUP_A, fan_a, "copy C"), (GROUP_B, fan_b, "copy B")] {
        write_archive_labelled(&tree.join(directory).join("S").join(name), 3, "jpg", bytes);
    }
}

fn follow_pairs(conn: &Connection) {
    for (name, height) in [(GROUP_A, 1600), (GROUP_B, 1800)] {
        crate::copies::put_height(conn, &digest_named(conn, name), Some(height))
            .expect("stores the height");
    }
    paired(conn, GROUP_A, "S v01.cbz", 0.95);
    copy_pair(conn, GROUP_A, GROUP_B, 0.8, 8, 8);
}

/// Two copies of c005, GroupA anchored to v01 and taller GroupB linked on
/// the copy pair's `other` side. The pairs have not been derived.
pub(crate) fn copy_anchored(label: &str) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz", "fan/S/S - c004.cbz"], 3);
    write_follow_copies(tree.path(), "fan", "fan");
    let (tree, library) = walked(tree);
    {
        let conn = library.conn();
        assert!(
            digest_named(&conn, GROUP_A) < digest_named(&conn, GROUP_B),
            "GroupA must be on the chapter side of the pair"
        );
        follow_pairs(&conn);
    }
    (tree, library)
}

#[test]
fn an_unanchored_copy_follows_its_anchored_copy_into_the_volume() {
    let (_tree, library) = copy_anchored("placement-copy-follows");
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_B),
            spare_in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", C004),
        ],
        "the taller follower shows in v01 and c004 stays in the entry"
    );
    assert_eq!(
        (report.chapters_by_pages, report.chapters_in_entries),
        (2, 1),
        "placed by their pages, left in the entry"
    );
}

#[test]
fn a_copy_whose_copies_anchor_in_two_volumes_waits_in_its_entry() {
    const GROUP_C: &str = "S - c005 [GroupC].cbz";
    let tree = crate::tests::tempdir("placement-copy-two-volumes");
    archives(
        tree.path(),
        &["raw/S/S v01.cbz", "raw/S/S v02.cbz", "fan/S/S - c004.cbz"],
        3,
    );
    write_follow_copies(tree.path(), "fan", "fan");
    write_archive_labelled(&tree.path().join("fan/S").join(GROUP_C), 3, "jpg", "copy A");
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    assert!(
        digest_named(&conn, GROUP_A) < digest_named(&conn, GROUP_C),
        "the anchors are read in v01, then v02 order"
    );
    follow_pairs(&conn);
    crate::copies::put_height(&conn, &digest_named(&conn, GROUP_C), Some(1600))
        .expect("stores the height");
    paired(&conn, GROUP_C, "S v02.cbz", 0.95);
    copy_pair(&conn, GROUP_B, GROUP_C, 0.8, 8, 8);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "fan", GROUP_C),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", C004),
            in_entry("fan", GROUP_B),
        ],
        "GroupB's linked copies disagree on where it goes"
    );
}

/// `fanA` and `fanB` share the `fan` key; only B reaches `fanB`.
fn copies_across_libraries(
    label: &str,
    raw: &[&str],
    fan_a: &[&str],
) -> (crate::tests::TempDir, Library, String) {
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 3);
    write_follow_copies(tree.path(), "fanA", "fanB");
    let library = Library::open_in_memory().expect("open");
    let b = {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", raw, None);
        shelved_in(&conn, tree.path(), "fanA", fan_a, Some("fan"));
        shelved_in(&conn, tree.path(), "fanB", &["B"], Some("fan"));
        derive::derive(&conn).expect("derives");
        conn.query_row(
            "SELECT CAST(id AS TEXT) FROM library WHERE name = 'B'",
            [],
            |r| r.get(0),
        )
        .expect("reads B's id")
    };
    (tree, library, b)
}

#[test]
fn a_copy_a_library_would_lose_stays_shown_beside_it() {
    let tree = crate::tests::tempdir("placement-copy-library-visibility");
    let volume = "S v01.cbz";
    archives(tree.path(), &["raw/S/S v01.cbz"], 3);
    write_follow_copies(tree.path(), "fanA", "fanB");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["A", "B"], None);
    shelved_in(&conn, tree.path(), "fanA", &["A"], Some("fan"));
    shelved_in(&conn, tree.path(), "fanB", &["A", "B"], Some("fan"));
    derive::derive(&conn).expect("derives before pairing");
    for chapter in [GROUP_A, GROUP_B] {
        paired(&conn, chapter, volume, 0.95);
    }
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
    let a = digest_named(&conn, GROUP_A);
    let b = digest_named(&conn, GROUP_B);
    for (digest, height) in [(&a, 1800), (&b, 1600)] {
        crate::copies::put_height(&conn, digest, Some(height)).expect("stores the height");
    }

    derive::derive(&conn).expect("derives with taller GroupA");
    let with_taller_a = held(&conn);
    for (digest, height) in [(&a, 1600), (&b, 1800)] {
        crate::copies::put_height(&conn, digest, Some(height)).expect("stores the height");
    }

    derive::derive(&conn).expect("derives with taller GroupB");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_B),
            spare_in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "raw", volume),
        ],
        "A, the only library that reaches GroupA, also reaches GroupB"
    );
    assert_eq!(
        with_taller_a,
        [
            in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "fan", GROUP_B),
            in_volume(1.0, "raw", volume),
        ],
        "B would lose GroupB if only GroupA showed"
    );
}

/// The libraries reaching GroupB's entry, if it is still a member there.
fn group_b_entry_libraries(conn: &Connection) -> Option<String> {
    use rusqlite::OptionalExtension as _;

    conn.query_row(
        "SELECT w.entry_libraries FROM work w JOIN edition e ON e.work_id = w.id
           JOIN member m ON m.edition_id = e.id WHERE w.chapter_entry = 1 AND m.sha256 = ?1",
        [digest_named(conn, GROUP_B)],
        |r| r.get(0),
    )
    .optional()
    .expect("reads GroupB's entry libraries")
}

#[test]
fn a_held_copy_follows_only_into_its_series() {
    let tree = crate::tests::tempdir("placement-copy-rule");
    archives(tree.path(), &["raw/S/S v01.cbz", "fan/S/S - c004.cbz"], 3);
    write_follow_copies(tree.path(), "fan", "fan");
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         SELECT 10, id, 'prefix', ?1, 'path', 'U' FROM root WHERE path LIKE '%/fan'",
        [format!("S/{GROUP_B}")],
    )
    .expect("a rule's literal series on GroupB");
    follow_pairs(&conn);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("S", None, "fan", C004),
            on_work("S", Some(1.0), "fan", GROUP_A),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("U", None, "fan", GROUP_B),
        ],
        "the rule keeps GroupB in U"
    );

    let (_tree, library, b) =
        copies_across_libraries("placement-copy-hand", &["A", "B"], &["A", "B"]);
    let conn = library.conn();
    assert_eq!(group_b_entry_libraries(&conn), Some(b.clone()));
    assert_eq!(
        conn.execute(
            "UPDATE work SET series_id_hand = s.id, series_id = s.id
               FROM (SELECT id FROM series WHERE sort_title = 'S') s
              WHERE chapter_entry = 1 AND entry_libraries = ?1",
            [&b],
        )
        .expect("an admin's series on B's entry"),
        1
    );
    follow_pairs(&conn);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        (members_by_work(&conn), group_b_entry_libraries(&conn)),
        (
            vec![
                on_work("S", Some(1.0), "fan", GROUP_A),
                on_work("S", None, "fan", GROUP_B),
                on_work("S", Some(1.0), "raw", "S v01.cbz"),
            ],
            Some(b),
        ),
        "the admin's series keeps GroupB in B's entry even though B reaches all three files"
    );
}

#[test]
fn a_copy_no_matching_library_shares_neither_links_nor_follows() {
    for (raw, fan_a, reason) in [
        (
            &["A", "B"][..],
            &["A"][..],
            "no library reaches both copies",
        ),
        (
            &["A"][..],
            &["A", "B"][..],
            "no library reaches GroupB and v01",
        ),
    ] {
        let (_tree, library, b) = copies_across_libraries("placement-copy-reach", raw, fan_a);
        let conn = library.conn();
        follow_pairs(&conn);

        derive::derive(&conn).expect("derives");

        assert_eq!(
            (members_by_work(&conn), group_b_entry_libraries(&conn)),
            (
                vec![
                    on_work("S", Some(1.0), "fan", GROUP_A),
                    on_work("S", None, "fan", GROUP_B),
                    on_work("S", Some(1.0), "raw", "S v01.cbz"),
                ],
                Some(b),
            ),
            "{reason}"
        );
    }
}

/// The chapter's member leaves the entry, which goes with it, for an edition
/// of v01's work under its own key, the volume's own edition still the hub;
/// the match pass still lists it as a chapter.
#[test]
fn a_chapter_whose_pages_pair_with_a_volume_goes_into_it_under_its_own_key() {
    let (_tree, library) = shelf("placement-one", &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"]);
    let conn = library.conn();
    conn.execute(
        "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
         VALUES (?1, ?2, 'whole', 3, x'00')",
        rusqlite::params![digest_of(&conn, "S - c001.cbz"), VERSION],
    )
    .expect("reads the chapter whole");
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "c001 in v01's work under fan, and no entry"
    );
    assert_eq!(hub_of(&conn, 1.0), "raw");
    let listed: Vec<String> = chapter_matches::chapters(&conn, VERSION)
        .expect("lists the chapters")
        .into_iter()
        .map(|chapter| chapter.rel_path)
        .collect();
    assert_eq!(
        listed,
        ["S/S - c001.cbz"],
        "c001 still takes part as a chapter"
    );
}

/// The pair of the higher C places the chapter, in whichever order the two
/// were stored.
#[test]
fn the_highest_c_wins() {
    for v02_first in [true, false] {
        let (_tree, library) = shelf(
            "placement-best",
            &["raw/S/S v01.cbz", "raw/S/S v02.cbz", "fan/S/S - c001.cbz"],
        );
        let conn = library.conn();
        let pairs = [("S v01.cbz", 0.91), ("S v02.cbz", 0.97)];
        let order: Vec<_> = if v02_first {
            pairs.iter().rev().collect()
        } else {
            pairs.iter().collect()
        };
        for (volume, c) in order {
            paired(&conn, "S - c001.cbz", volume, *c);
        }

        derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "raw", "S v01.cbz"),
                in_volume(2.0, "fan", "S - c001.cbz"),
                in_volume(2.0, "raw", "S v02.cbz"),
            ],
            "c001 in v02's work, v02 stored first: {v02_first}"
        );
    }
}

/// Three chapters anchored in one volume sit by number in its edition of
/// them, though by path the bonus sorts first and their pairs were stored from
/// the last number down.
#[test]
fn chapters_in_one_volume_sit_in_number_order() {
    let (_tree, library) = shelf(
        "placement-order",
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c002.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - Bonus c003.cbz",
        ],
    );
    let conn = library.conn();
    assert_eq!(
        (
            entry_of(&conn, "S"),
            chapter_of(&conn, "S - Bonus c003.cbz")
        ),
        (
            vec![
                "S - c001.cbz".to_owned(),
                "S - c002.cbz".to_owned(),
                "S - Bonus c003.cbz".to_owned(),
            ],
            (Some(3.0), Some("filename".to_owned()))
        ),
        "the fixture: the bonus reads as chapter 3 in the entry"
    );
    for chapter in ["S - Bonus c003.cbz", "S - c002.cbz", "S - c001.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 0.95);
    }

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "fan", "S - c002.cbz"),
            in_volume(1.0, "fan", "S - Bonus c003.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
}

/// An extra, a range and a numberless chapter each anchor by their pages, and
/// sit in v02's edition of them by place; an extra with no pair stays in the
/// entry. A name giving no number is a chapter only in Titletree's layout, so
/// the oneshot sits in it beneath the `fan` directory.
#[test]
fn an_extra_a_range_and_a_numberless_chapter_anchor_by_their_pages() {
    const ONESHOT: &str = "fan/mangas/MarshFen (EN)/S/Oneshot.cbz";
    let (_tree, library) = shelf(
        "placement-places",
        &[
            "raw/S/S v02.cbz",
            "fan/S/S - c010.5.cbz",
            "fan/S/S - c011-012.cbz",
            "fan/S/S - c013.5.cbz",
            ONESHOT,
        ],
    );
    let conn = library.conn();
    assert_eq!(
        held(&conn),
        [
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", "S - c010.5.cbz"),
            in_entry("fan", "S - c011-012.cbz"),
            in_entry("fan", "S - c013.5.cbz"),
            in_entry("fan", "Oneshot.cbz"),
        ],
        "the fixture: every chapter in S's entry under fan"
    );
    for chapter in ["S - c010.5.cbz", "S - c011-012.cbz", "Oneshot.cbz"] {
        paired(&conn, chapter, "S v02.cbz", 0.95);
    }

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            (
                None,
                false,
                "fan".to_owned(),
                "member".to_owned(),
                "S - c013.5.cbz".to_owned(),
            ),
            in_volume(2.0, "fan", "S - c010.5.cbz"),
            in_volume(2.0, "fan", "S - c011-012.cbz"),
            in_volume(2.0, "fan", "Oneshot.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ]
    );
    let between: (Option<f64>, Option<i8>) = conn
        .query_row(
            "SELECT w.between_volume, w.between_side FROM work w
               JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE m.path LIKE '%/S - c013.5.cbz'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("between row");
    assert_eq!(between, (Some(2.0), Some(1)));
    assert_eq!(
        chapter_of(&conn, "S - c011-012.cbz"),
        (None, None),
        "the range carries no chapter number in the volume"
    );
}

/// A pair exactly at the bar places its chapter; one just under it leaves its
/// chapter in the entry.
#[test]
fn a_pair_exactly_at_the_bar_anchors_and_one_under_it_does_not() {
    let (_tree, library) = shelf(
        "placement-bar",
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
        ],
    );
    let conn = library.conn();
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.9);
    paired(&conn, "S - c002.cbz", "S v01.cbz", 0.8999);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c002.cbz"),
        ]
    );
}

/// A chapter of seven slots stays at its place in the entry though every
/// slot pairs; one of eight goes into the volume.
#[test]
fn a_chapter_under_eight_slots_never_anchors() {
    let (_tree, library) = shelf(
        "placement-slots",
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
            "fan/S/S - c003.cbz",
        ],
    );
    let conn = library.conn();
    volume_pair(&conn, "S - c001.cbz", "S v01.cbz", 1.0, 7, 30);
    volume_pair(&conn, "S - c002.cbz", "S v01.cbz", 1.0, 8, 30);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c002.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
            in_entry("fan", "S - c003.cbz"),
        ]
    );
}

/// A chapter as long as its volume sits in it; one a slot longer holds the
/// volume rather than sitting in it, and stays in the entry.
#[test]
fn a_chapter_longer_than_its_volume_does_not_anchor() {
    let (_tree, library) = shelf(
        "placement-length",
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
        ],
    );
    let conn = library.conn();
    volume_pair(&conn, "S - c001.cbz", "S v01.cbz", 0.95, 12, 12);
    volume_pair(&conn, "S - c002.cbz", "S v01.cbz", 0.95, 13, 12);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c002.cbz"),
        ]
    );
}

/// A chapter with no pair of its own stays in the entry, at its first slot
/// there, though the chapters numbered either side of it sit in one volume.
#[test]
fn a_number_places_no_chapter() {
    let (_tree, library) = shelf(
        "placement-between",
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
            "fan/S/S - c003.cbz",
        ],
    );
    let conn = library.conn();
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);
    paired(&conn, "S - c003.cbz", "S v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "fan", "S - c003.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c002.cbz"),
        ]
    );
}

/// A pair scored under other versions than its chapter's mark waits on the
/// chapter's next lookup, so it places nothing.
#[test]
fn a_waiting_row_of_other_versions_places_nothing() {
    let (_tree, library) = shelf(
        "placement-waiting",
        &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"],
    );
    let conn = library.conn();
    let chapter = digest_of(&conn, "S - c001.cbz");
    let volume = digest_of(&conn, "S v01.cbz");
    store_pair(&conn, (&chapter, &volume), 0.95, (10, 30), VERSION - 1);
    chapter_matches::store(&conn, &chapter, &[], &[], &mark(VERSION))
        .expect("looks the chapter up again, pairing nothing yet");
    let stored: Vec<(String, String, f64, u32)> = chapter_matches::pairs(&conn)
        .expect("reads the pairs")
        .into_iter()
        .map(|pair| {
            (
                pair.new.chapter,
                pair.new.other,
                pair.new.c,
                pair.scorer_version,
            )
        })
        .collect();
    assert_eq!(
        stored,
        [(chapter, volume, 0.95, VERSION - 1)],
        "the fixture: the pair waits under the older versions"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ]
    );
}

/// A chapter of volume 1 joined to it by name, its library's matching by
/// content off, as a spare of the volume's file under its key or an edition
/// of its own. Its bytes and v01's again under `copies`, in library Fans with
/// c001's directory, matching on, so one library with matching on reaches
/// c001 and the joined chapter alike, and every library reaching the chapter
/// reaches v01, which keeps it a spare: a chapter whose pages pair with it is
/// not inside volume 1 by that pair, so no chapter is placed through another.
#[test]
fn no_chapter_is_placed_through_a_chapter_beside_its_volume() {
    for joined_key in [None, Some("en")] {
        let tree = crate::tests::tempdir("placement-through");
        let joined_at = if joined_key.is_some() { "en" } else { "raw" };
        let joined = format!("{joined_at}/S/S v01 c005.cbz");
        archives(
            tree.path(),
            &["raw/S/S v01.cbz", "fan/S/S - c001.cbz", &joined],
            3,
        );
        std::fs::create_dir_all(tree.path().join("copies/S")).expect("makes copies/S");
        for (from, to) in [
            (joined.as_str(), "S v01 c005.cbz"),
            ("raw/S/S v01.cbz", "S v01.cbz"),
        ] {
            std::fs::copy(
                tree.path().join(from),
                tree.path().join("copies/S").join(to),
            )
            .expect("copies the bytes");
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree.path(), "fan", &["Fans"], Some("fan"));
        let en = joined_key.map(|key| shelved_in(&conn, tree.path(), "en", &["Manga"], Some(key)));
        // Last, so the joined chapter's primary stays where matching is off.
        shelved_in(&conn, tree.path(), "copies", &["Fans"], Some("copies"));
        matching_off(&conn, "Manga");
        derive::derive(&conn).expect("derives");
        let (beside, joined_held) = match &en {
            Some(en) => (
                digest_at(&conn, en, "S/S v01 c005.cbz"),
                in_volume(1.0, "en", "S v01 c005.cbz"),
            ),
            None => (
                digest_at(&conn, &raw, "S/S v01 c005.cbz"),
                (
                    Some(1.0),
                    false,
                    "raw".to_owned(),
                    "spare".to_owned(),
                    "S v01 c005.cbz".to_owned(),
                ),
            ),
        };
        let (v01, c001) = (
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
        );
        let before = if en.is_some() {
            vec![joined_held, v01, c001]
        } else {
            // A spare row in each of its two directories.
            vec![v01, joined_held.clone(), joined_held, c001]
        };
        assert_eq!(
            held(&conn),
            before,
            "the fixture: c005 beside v01 by name, under {joined_at}"
        );
        store_pair(
            &conn,
            (
                &digest_of(&conn, "S - c001.cbz"),
                &beside.expect("c005 is hashed"),
            ),
            0.95,
            (10, 30),
            VERSION,
        );

        derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            before,
            "c001 stays in the entry, c005 under {joined_at}"
        );
    }
}

/// `S - v01 c009.cbz` pairs v02 alone: it goes into v02, though its name
/// reads v01 and v01 is in the library, as a name never places a chapter
/// nor boosts a pair's score; it only breaks a tie of its pages.
#[test]
fn a_chapter_goes_where_its_pages_put_it_not_where_its_name_does() {
    let (_tree, library) = shelf(
        "placement-pages-not-name",
        &[
            "raw/S/S v01.cbz",
            "raw/S/S v02.cbz",
            "fan/S/S - v01 c009.cbz",
        ],
    );
    let conn = library.conn();
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", "S - v01 c009.cbz"),
        ],
        "the fixture: c009 in the entry, not joined to v01 by its name"
    );
    paired(&conn, "S - v01 c009.cbz", "S v02.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "fan", "S - v01 c009.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ]
    );
}

/// Two volume works at one best C, and the chapter's name reads one of them:
/// the name breaks the tie, `S - v02 c009.cbz` into v02 and `S - v01
/// c009.cbz` into v01, whichever pair was stored first.
#[test]
fn an_equal_best_c_goes_to_the_volume_the_name_reads() {
    for (chapter, volume) in [("S - v02 c009.cbz", 2.0), ("S - v01 c009.cbz", 1.0)] {
        let path = format!("fan/S/{chapter}");
        let (_tree, library) = shelf(
            "placement-tie-named",
            &["raw/S/S v01.cbz", "raw/S/S v02.cbz", &path],
        );
        let conn = library.conn();
        paired(&conn, chapter, "S v01.cbz", 0.95);
        paired(&conn, chapter, "S v02.cbz", 0.95);

        derive::derive(&conn).expect("derives");

        let mut expected = vec![
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ];
        let at = expected
            .iter()
            .position(|held| held.0 == Some(volume))
            .expect("the volume its name reads");
        expected.insert(at, in_volume(volume, "fan", chapter));
        assert_eq!(held(&conn), expected, "{chapter} into v0{volume}");
    }
}

/// Two volume works at one best C are a tie the pages leave open, and no
/// number may break it (O765), nor a lower pair: a chapter whose name reads
/// neither volume, no volume at all or v03, which is in the library, waits in
/// the entry.
#[test]
fn an_equal_best_c_the_name_does_not_break_waits_in_the_entry() {
    let (mut found, mut expected) = (Vec::new(), Vec::new());
    for (chapter, lower) in [
        ("S - c001.cbz", Some(("S v03.cbz", 0.91))),
        ("S - c009.cbz", None),
        ("S - v03 c009.cbz", None),
    ] {
        let path = format!("fan/S/{chapter}");
        let (_tree, library) = shelf(
            "placement-tie",
            &[
                "raw/S/S v01.cbz",
                "raw/S/S v02.cbz",
                "raw/S/S v03.cbz",
                &path,
            ],
        );
        let conn = library.conn();
        paired(&conn, chapter, "S v02.cbz", 0.95);
        paired(&conn, chapter, "S v01.cbz", 0.95);
        if let Some((volume, c)) = lower {
            paired(&conn, chapter, volume, c);
        }

        derive::derive(&conn).expect("derives");

        found.push((chapter, held(&conn)));
        expected.push((
            chapter,
            vec![
                in_volume(1.0, "raw", "S v01.cbz"),
                in_volume(2.0, "raw", "S v02.cbz"),
                in_volume(3.0, "raw", "S v03.cbz"),
                in_entry("fan", chapter),
            ],
        ));
    }
    assert_eq!(found, expected, "each chapter in the entry");
}

/// Two copies of one volume at one best C are one work, so no tie: the
/// chapter goes into it.
#[test]
fn two_copies_of_one_volume_at_an_equal_best_c_are_no_tie() {
    let tree = crate::tests::tempdir("placement-copies-tie");
    archives(
        tree.path(),
        &["raw/S/S v01.cbz", "scan/S/S v01.cbz", "fan/S/S - c001.cbz"],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    let scan = shelved_in(&conn, tree.path(), "scan", &["Manga"], Some("scan"));
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("derives");
    let works: Vec<i64> = conn
        .prepare(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE '%/S v01.cbz' ORDER BY m.path",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads v01's works");
    assert_eq!(
        works,
        [works[0], works[0]],
        "the fixture: both copies of v01 in one work"
    );
    let chapter = digest_of(&conn, "S - c001.cbz");
    for root in [&raw, &scan] {
        let volume = digest_at(&conn, root, "S/S v01.cbz").expect("v01 is hashed");
        store_pair(&conn, (&chapter, &volume), 0.95, (10, 30), VERSION);
    }

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(1.0, "scan", "S v01.cbz"),
        ]
    );
}

/// A range book is no anchor: c001's best pair names `S v01-03.cbz`, so it
/// goes to v02, its next best; with the range book's pair alone it stays in
/// the entry.
#[test]
fn a_range_book_is_no_anchor() {
    for with_v02 in [true, false] {
        let (_tree, library) = shelf(
            "placement-range",
            &[
                "raw/S/S v01-03.cbz",
                "raw/S/S v02.cbz",
                "fan/S/S - c001.cbz",
            ],
        );
        let conn = library.conn();
        let fixture = vec![
            in_volume(1.0, "raw", "S v01-03.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ];
        assert_eq!(held(&conn), fixture, "the fixture: the range and v02 apart");
        paired(&conn, "S - c001.cbz", "S v01-03.cbz", 0.99);
        if with_v02 {
            paired(&conn, "S - c001.cbz", "S v02.cbz", 0.92);
        }

        derive::derive(&conn).expect("derives");

        let expected = if with_v02 {
            vec![
                in_volume(1.0, "raw", "S v01-03.cbz"),
                in_volume(2.0, "fan", "S - c001.cbz"),
                in_volume(2.0, "raw", "S v02.cbz"),
            ]
        } else {
            fixture
        };
        assert_eq!(held(&conn), expected, "v02's pair stored too: {with_v02}");
    }
}

/// c001 paired with v01 at 0.95 and placed in it; then v01's file is gone,
/// or renamed `S - c050.cbz`, a loose chapter in S's entry, and its directory
/// walked again: the pair names a file no volume's group holds, though v01's
/// work, its path gone from disk, still holds it, so c001 goes back to the
/// entry, counted there and not as placed.
#[test]
fn a_pair_whose_volume_file_is_gone_or_in_an_entry_places_nothing() {
    for renamed in [false, true] {
        let (tree, library) = shelf("placement-gone", &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"]);
        let conn = library.conn();
        paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);
        derive::derive(&conn).expect("derives");
        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", "S - c001.cbz"),
                in_volume(1.0, "raw", "S v01.cbz"),
            ],
            "the fixture: c001 placed in v01"
        );
        let v01 = tree.path().join("raw/S/S v01.cbz");
        if renamed {
            std::fs::rename(&v01, tree.path().join("raw/S/S - c050.cbz")).expect("renames v01");
        } else {
            std::fs::remove_file(&v01).expect("deletes v01");
        }
        let raw = crate::scan::roots(&conn)
            .expect("reads the directories")
            .into_iter()
            .find(|root| root.path.ends_with("raw"))
            .expect("the raw directory");
        crate::scan::scan_root(&conn, &raw).expect("walks raw again");

        let report = derive::derive(&conn).expect("derives");

        let mut expected = vec![
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ];
        if renamed {
            expected.push(in_entry("raw", "S - c050.cbz"));
        }
        let in_entries = expected.len() - 1;
        assert_eq!(held(&conn), expected, "v01 renamed a chapter: {renamed}");
        assert_eq!(
            (report.chapters_by_pages, report.chapters_in_entries),
            (0, in_entries),
            "placed by their pages, left in the entry; v01 renamed a chapter: {renamed}"
        );
    }
}

/// A member as [`members_by_work`] reads one: its work's series and volume,
/// its edition's key and its file name.
type OnWork = (String, Option<f64>, String, String);

/// Each member, by series, key and file name.
fn members_by_work(conn: &Connection) -> Vec<OnWork> {
    let mut read: Vec<OnWork> = conn
        .prepare(
            "SELECT s.sort_title, w.volume, e.key, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
               JOIN series s ON s.id = w.series_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    super::super::chapter_tests::file_name(&r.get::<_, String>(3)?),
                ))
            })?
            .collect()
        })
        .expect("reads each member's work");
    read.sort_by(|a, b| (&a.0, &a.2, &a.3).cmp(&(&b.0, &b.2, &b.3)));
    read
}

/// A member of `series`' work at `volume` under `key`.
fn on_work(series: &str, volume: Option<f64>, key: &str, name: &str) -> OnWork {
    (series.to_owned(), volume, key.to_owned(), name.to_owned())
}

/// A directory of U's chapters with three paired with volumes across S and T.
fn split_origin(label: &str, extra: &[&str]) -> (crate::tests::TempDir, Library) {
    let mut files = vec![
        "raw/S/S v01.cbz",
        "raw/T/T v01.cbz",
        "fan/U/U - c001.cbz",
        "fan/U/U - c002.cbz",
        "fan/U/U - c003.cbz",
        "fan/U/U - c004.cbz",
    ];
    files.extend_from_slice(extra);
    let (tree, library) = shelf(label, &files);
    {
        let conn = library.conn();
        paired(&conn, "U - c001.cbz", "S v01.cbz", 0.95);
        paired(&conn, "U - c002.cbz", "S v01.cbz", 0.95);
        paired(&conn, "U - c003.cbz", "T v01.cbz", 0.95);
    }
    (tree, library)
}

#[test]
fn an_origin_follows_the_series_most_of_its_placed_chapters_went_to() {
    let (_tree, library) = split_origin("placement-origin-lead", &[]);
    let mut conn = library.conn();
    let origin_entry = entry_id(&conn, "U");

    let first = derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        vec![
            on_work("S", Some(1.0), "fan", "U - c001.cbz"),
            on_work("S", Some(1.0), "fan", "U - c002.cbz"),
            on_work("S", None, "fan", "U - c004.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "fan", "U - c003.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
        ],
        "c004 follows the lead into S's entry"
    );
    assert_eq!(
        entry_id(&conn, "U"),
        origin_entry,
        "the entry keeps its work row"
    );
    let origin_editions: Vec<String> = conn
        .prepare("SELECT key FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| stmt.query_map([origin_entry], |r| r.get(0))?.collect())
        .expect("reads the old entry's editions");
    assert!(
        origin_editions.is_empty(),
        "the old entry has no edition to list: {origin_editions:?}"
    );
    assert_eq!((first.chapters_by_pages, first.chapters_in_entries), (3, 1));
    let tables = every_table(&conn);
    let changes = conn.total_changes();

    let (commits, second) = commits_during(&mut conn, derive::derive);
    let second = second.expect("derives again");

    assert_eq!(commits, 0, "{second:?}");
    assert_eq!(every_table(&conn), tables);
    assert_eq!(conn.total_changes(), changes);
}

/// An origin whose anchored chapter sits in a volume given an admin hand
/// series that no file on disk names follows into a chapter entry in that
/// hand series on a full derive.
#[test]
fn an_origin_follows_into_an_admin_hand_series_no_file_names() {
    let (_tree, library) = shelf(
        "placement-origin-hand-series",
        &[
            "raw/S/S v01.cbz",
            "fan/U/U - c001.cbz",
            "fan/U/U - c002.cbz",
        ],
    );
    let mut conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (sort_title) VALUES ('Custom');
         INSERT INTO series_title (series_id, title, is_primary)
         VALUES (last_insert_rowid(), 'Custom', 1);
         UPDATE work SET series_id_hand = s.id, series_id = s.id
           FROM (SELECT id FROM series WHERE sort_title = 'Custom') s
          WHERE volume = 1;",
    )
    .expect("gives v01 an admin hand series no file on disk names");
    paired(&conn, "U - c001.cbz", "S v01.cbz", 0.95);

    let first = derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        vec![
            on_work("Custom", Some(1.0), "fan", "U - c001.cbz"),
            on_work("Custom", None, "fan", "U - c002.cbz"),
            on_work("Custom", Some(1.0), "raw", "S v01.cbz"),
        ],
        "c002 follows into Custom's chapter entry alongside v01 in Custom"
    );
    let series: Vec<String> = conn
        .prepare("SELECT sort_title FROM series ORDER BY sort_title")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads series rows");
    assert_eq!(
        series,
        ["Custom", "S", "U"],
        "Custom is reconciled alongside the disk-named series"
    );
    let works: Vec<(String, Option<f64>, bool)> = conn
        .prepare(
            "SELECT s.sort_title, w.volume, w.chapter_entry
               FROM work w JOIN series s ON s.id = w.series_id
              ORDER BY s.sort_title, w.chapter_entry, w.volume",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads works");
    assert_eq!(
        works,
        [
            ("Custom".to_owned(), Some(1.0), false),
            ("Custom".to_owned(), None, true),
            ("U".to_owned(), None, true),
        ],
        "Custom holds v01 and its chapter entry, while U keeps its retired entry row"
    );
    assert_eq!(
        works_by_hand(&conn),
        [("Custom".to_owned(), Some(1.0))],
        "v01 keeps its admin hand series"
    );
    assert_eq!((first.chapters_by_pages, first.chapters_in_entries), (1, 1));

    let tables = every_table(&conn);
    let changes = conn.total_changes();
    let (commits, second) = commits_during(&mut conn, derive::derive);
    let second = second.expect("derives again");
    assert_eq!(commits, 0, "{second:?}");
    assert_eq!(every_table(&conn), tables);
    assert_eq!(conn.total_changes(), changes);
}

#[test]
fn an_origin_whose_placed_chapters_split_evenly_moves_nothing() {
    let (_tree, library) = shelf(
        "placement-origin-tie",
        &[
            "raw/S/S v01.cbz",
            "raw/T/T v01.cbz",
            "fan/U/U - c001.cbz",
            "fan/U/U - c002.cbz",
            "fan/U/U - c003.cbz",
        ],
    );
    let conn = library.conn();
    paired(&conn, "U - c001.cbz", "S v01.cbz", 0.95);
    paired(&conn, "U - c002.cbz", "T v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        vec![
            on_work("S", Some(1.0), "fan", "U - c001.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "fan", "U - c002.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
            on_work("U", None, "fan", "U - c003.cbz"),
        ],
        "c003 stays in U's entry because neither series leads"
    );
}

#[test]
fn a_held_chapter_does_not_follow() {
    let (_tree, library) = split_origin("placement-origin-held", &["fan/U/U - c005.cbz"]);
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         SELECT 10, id, 'prefix', 'U/U - c005.cbz', 'path', 'U' FROM root WHERE path LIKE '%/fan'",
        [],
    )
    .expect("a rule's literal series U on c005 alone");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        vec![
            on_work("S", Some(1.0), "fan", "U - c001.cbz"),
            on_work("S", Some(1.0), "fan", "U - c002.cbz"),
            on_work("S", None, "fan", "U - c004.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "fan", "U - c003.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
            on_work("U", None, "fan", "U - c005.cbz"),
        ],
        "c004 follows into S's entry, while the rule keeps c005 in U"
    );
}

#[test]
fn a_chapter_does_not_follow_into_an_entry_held_by_hand() {
    for (file, named, standing) in [
        ("fan/S/S - c010.cbz", "S", "S"),
        ("fan/T/T - c010.cbz", "T", "S"),
        ("fan/S/S - c010.cbz", "S", "T"),
    ] {
        let (_tree, library) = split_origin("placement-origin-held-target", &[file]);
        let conn = library.conn();
        conn.execute(
            "UPDATE work SET series_id_hand = s.id, series_id = s.id
             FROM (SELECT id FROM series WHERE sort_title = ?2) s
             WHERE chapter_entry = 1
               AND series_id = (SELECT id FROM series WHERE sort_title = ?1)",
            [named, standing],
        )
        .expect("an admin's series on an entry");

        let mut expected = vec![
            on_work("S", Some(1.0), "fan", "U - c001.cbz"),
            on_work("S", Some(1.0), "fan", "U - c002.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "fan", "U - c003.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
            on_work("U", None, "fan", "U - c004.cbz"),
        ];
        let name = super::super::chapter_tests::file_name(file);
        expected.insert(
            if standing == "S" { 0 } else { 3 },
            on_work(standing, None, "fan", &name),
        );
        for pass in 1..=3 {
            derive::derive(&conn).expect("derives");
            assert_eq!(
                members_by_work(&conn),
                expected,
                "{named}'s entry held in {standing}, derive {pass}: its hand stays with it"
            );
        }
    }
}

/// v01 of `Spy × Family` under `raw`, reached by `raw_libraries`, and two
/// Titletree sources' title directories of `Spy X Family` under the
/// Titletree directory, keyed `Titletree` and reached by
/// `titletree_libraries`: MarshFen's Chapters 1 to 3 and Mossyharbour's 7
/// and 8, derived once, then MarshFen's Chapter 1 paired with v01 at 0.95.
fn spy_family(
    label: &str,
    raw_libraries: &[&str],
    titletree_libraries: &[&str],
) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    archives(
        tree.path(),
        &[
            "raw/Spy × Family/Spy × Family v01.cbz",
            "Titletree/mangas/MarshFen (EN)/Spy X Family/Chapter 1.cbz",
            "Titletree/mangas/MarshFen (EN)/Spy X Family/Chapter 2.cbz",
            "Titletree/mangas/MarshFen (EN)/Spy X Family/Chapter 3.cbz",
            "Titletree/mangas/Mossyharbour (EN)/Spy X Family/Chapter 7.cbz",
            "Titletree/mangas/Mossyharbour (EN)/Spy X Family/Chapter 8.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", raw_libraries, None);
        shelved_in(
            &conn,
            tree.path(),
            "Titletree",
            titletree_libraries,
            Some("Titletree"),
        );
        derive::derive(&conn).expect("derives before pairing");
        assert_eq!(
            members_by_work(&conn),
            vec![
                on_work("Spy X Family", None, "Titletree", "Chapter 1.cbz"),
                on_work("Spy X Family", None, "Titletree", "Chapter 2.cbz"),
                on_work("Spy X Family", None, "Titletree", "Chapter 3.cbz"),
                on_work("Spy X Family", None, "Titletree", "Chapter 7.cbz"),
                on_work("Spy X Family", None, "Titletree", "Chapter 8.cbz"),
                on_work("Spy × Family", Some(1.0), "raw", "Spy × Family v01.cbz"),
            ],
            "the fixture: every chapter in Spy X Family's entry under Titletree"
        );
        paired(&conn, "Chapter 1.cbz", "Spy × Family v01.cbz", 0.95);
    }
    (tree, library)
}

/// Where each placed chapter of [`spy_family`] stands after its pair.
fn spy_family_placed() -> Vec<OnWork> {
    vec![
        on_work("Spy X Family", None, "Titletree", "Chapter 7.cbz"),
        on_work("Spy X Family", None, "Titletree", "Chapter 8.cbz"),
        on_work("Spy × Family", Some(1.0), "Titletree", "Chapter 1.cbz"),
        on_work("Spy × Family", None, "Titletree", "Chapter 2.cbz"),
        on_work("Spy × Family", None, "Titletree", "Chapter 3.cbz"),
        on_work("Spy × Family", Some(1.0), "raw", "Spy × Family v01.cbz"),
    ]
}

/// Each chapter entry member's file name and its entry's libraries.
fn entry_libraries_by_member(conn: &Connection) -> Vec<(String, Option<String>)> {
    let mut read: Vec<(String, Option<String>)> = conn
        .prepare(
            "SELECT m.path, w.entry_libraries FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              WHERE w.chapter_entry = 1",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    super::super::chapter_tests::file_name(&r.get::<_, String>(0)?),
                    r.get(1)?,
                ))
            })?
            .collect()
        })
        .expect("reads each entry member's libraries");
    read.sort();
    read
}

/// A Titletree title's origin is its own title directory under the source:
/// MarshFen's Chapter 1 placed in v01 leads MarshFen's `Spy X Family` to
/// `Spy × Family`, while Mossyharbour's, which placed nothing, stays.
#[test]
fn a_title_directory_follows_its_own_placed_chapters() {
    let (_tree, library) = spy_family("placement-title-directory", &["Manga"], &["Manga"]);
    let conn = library.conn();

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        spy_family_placed(),
        "Chapter 1 on v01 under Titletree; MarshFen's Chapters 2 and 3 follow it into \
         Spy × Family's entry; Mossyharbour's 7 and 8 stay in Spy X Family's"
    );
}

/// The Titletree directory in library A alone and v01's in A and B: the
/// chapters MarshFen's directory takes into `Spy × Family` go to the entry A
/// alone reaches, the libraries reaching their own directory.
#[test]
fn a_followed_chapter_keeps_its_librarys_entry() {
    let (_tree, library) = spy_family("placement-follower-libraries", &["A", "B"], &["A"]);
    let conn = library.conn();
    let a: String = conn
        .query_row(
            "SELECT CAST(id AS TEXT) FROM library WHERE name = 'A'",
            [],
            |r| r.get(0),
        )
        .expect("reads A's id");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        spy_family_placed(),
        "the fixture: MarshFen's Chapters 2 and 3 follow into Spy × Family's entry"
    );
    let only_a = Some(a);
    assert_eq!(
        entry_libraries_by_member(&conn),
        vec![
            ("Chapter 2.cbz".to_owned(), only_a.clone()),
            ("Chapter 3.cbz".to_owned(), only_a.clone()),
            ("Chapter 7.cbz".to_owned(), only_a.clone()),
            ("Chapter 8.cbz".to_owned(), only_a),
        ],
        "each entry is keyed by A alone, the library reaching the Titletree directory"
    );
}

/// [`split_origin`] with S's own `fan/S/S - c010.cbz`, so S's entry stands
/// before c004 follows into it. A place and a note on c004's second page,
/// slot 10 of U's entry (c001 to c003 hold 0 to 8), go with c004 onto S's
/// entry, `[c004, c010]`, at slot 1, each as it was but its work and slot;
/// nothing waits and no row is deleted.
#[test]
fn a_place_on_a_chapter_that_follows_its_directory_moves_with_it() {
    let (_tree, library) = split_origin("placement-origin-reader", &["fan/S/S - c010.cbz"]);
    let conn = library.conn();
    let origin = entry_id(&conn, "U");
    assert_eq!(
        page_at(&conn, origin, "fan", 10),
        Some(("U - c004.cbz".to_owned(), 1)),
        "the fixture: slot 10 of U's entry is c004's second page"
    );
    let destination = entry_id(&conn, "S");
    assert_eq!(
        entry_of(&conn, "S"),
        ["S - c010.cbz"],
        "the fixture: S's entry stands before the follow"
    );
    a_place_and_a_note(&conn, origin, "fan", 10);
    let rows = (table(&conn, "progress"), table(&conn, "note"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        vec![
            on_work("S", None, "fan", "S - c010.cbz"),
            on_work("S", Some(1.0), "fan", "U - c001.cbz"),
            on_work("S", Some(1.0), "fan", "U - c002.cbz"),
            on_work("S", None, "fan", "U - c004.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "fan", "U - c003.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
        ],
        "the fixture: c004 follows into S's entry"
    );
    assert_eq!(
        (entry_id(&conn, "S"), entry_of(&conn, "S")),
        (
            destination,
            vec!["U - c004.cbz".to_owned(), "S - c010.cbz".to_owned()]
        ),
        "S's entry keeps its row and holds c004 before c010"
    );
    // The place lay past c001 to c003, so the volumes their pages placed them
    // in are read to the last page they hold, beside the place that moved.
    let volume_of = |series: &str| -> i64 {
        conn.query_row(
            "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
              WHERE w.volume = 1.0 AND s.sort_title = ?1",
            [series],
            |r| r.get(0),
        )
        .expect("the series' v01 work")
    };
    let (s_v01, t_v01) = (volume_of("S"), volume_of("T"));
    let progress = table(&conn, "progress");
    let (followed, read): (Vec<Stored>, Vec<Stored>) = progress
        .into_iter()
        .partition(|row| work_id_of(row) == destination);
    assert_eq!(
        (followed, table(&conn, "note")),
        (
            vec![moved(&rows.0[0], destination, 1)],
            vec![moved(&rows.1[0], destination, 1)]
        ),
        "each row on S's entry's fan at slot 1, as it was but its work and slot"
    );
    let page = Some(("U - c004.cbz".to_owned(), 1));
    assert_eq!(
        readers_rows(&conn),
        [
            ("note", destination, page.clone()),
            ("progress", destination, page),
            ("progress", s_v01, Some(("U - c002.cbz".to_owned(), 2))),
            ("progress", t_v01, Some(("U - c003.cbz".to_owned(), 2))),
        ],
        "slot 1 of S's entry's fan is c004's second page; S's and T's v01 read through"
    );
    assert_eq!(
        read.iter()
            .map(|row| (work_id_of(row), column(row, "edition").clone()))
            .collect::<Vec<_>>(),
        [
            (s_v01, Value::Text("fan".to_owned())),
            (t_v01, Value::Text("fan".to_owned()))
        ],
        "the read-through rows are new, on the volumes' alt editions"
    );
    assert_eq!(
        (
            report.moved_positions,
            report.moved_notes,
            report.waiting_rows,
            report.read_through
        ),
        (1, 1, 0, 2),
        "moved positions, moved notes, waiting rows, read through"
    );
}

/// c001's bytes under `fan` in library Manga and again under `fan2` in
/// library Other, v01 under `raw` in both, each library matching by content:
/// one file, so one member of v01's work under `fan`, both directories its
/// own, placed once and counted once.
#[test]
fn a_chapter_held_in_two_libraries_directories_anchors_once() {
    let tree = crate::tests::tempdir("placement-two-libraries");
    archives(tree.path(), &["raw/S/S v01.cbz"], 3);
    for at in ["fan/S/S - c001.cbz", "fan2/S/S - c001.cbz"] {
        crate::scan::tests::write_archive_labelled(&tree.path().join(at), 3, "jpg", "c001");
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga", "Other"], None);
    let fan = shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    let fan2 = shelved_in(&conn, tree.path(), "fan2", &["Other"], Some("fan"));
    derive::derive(&conn).expect("derives");
    let in_both = |conn: &Connection| -> Vec<i64> {
        conn.prepare(
            "SELECT r.root_id FROM member_root r JOIN member m ON m.id = r.member_id
              WHERE m.path LIKE '%/S - c001.cbz' ORDER BY r.root_id",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads c001's directories")
    };
    assert_eq!(
        (held(&conn), in_both(&conn)),
        (
            vec![
                in_volume(1.0, "raw", "S v01.cbz"),
                in_entry("fan", "S - c001.cbz"),
            ],
            vec![fan.id, fan2.id],
        ),
        "the fixture: one member of the entry in both directories"
    );
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (held(&conn), in_both(&conn)),
        (
            vec![
                in_volume(1.0, "fan", "S - c001.cbz"),
                in_volume(1.0, "raw", "S v01.cbz"),
            ],
            vec![fan.id, fan2.id],
        ),
        "one member of v01's work, in both directories"
    );
    assert_eq!(
        (report.chapters_by_pages, report.chapters_in_entries),
        (1, 0),
        "placed by their pages, left in the entry"
    );
}

/// S's v01 joins T's work by a volume pair, T's file official and S's a raw,
/// so S's is the guest; c001, S's chapter, pairs with S's v01: its `fan`
/// edition goes where its volume's file went, onto T's work beside both
/// volume files, and no work holds it alone. It is placed there by its own
/// pages, so the volume pair joined only S's v01: placed before the joins, it
/// would ride along with S's group as one more edition that pair joined.
#[test]
fn a_chapter_goes_with_its_volume_where_a_join_moves_it() {
    use super::super::copy_sets::tests::{paired as volumes_paired, shelved};

    let tree = crate::tests::tempdir("placement-joined");
    archives(
        tree.path(),
        &["raw/S/S v01.cbz", "en/T/T v01.cbz", "fan/S/S - c001.cbz"],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved(&conn, tree.path(), "raw", &["Manga"], Some(("raw", "raw")));
    shelved(
        &conn,
        tree.path(),
        "en",
        &["Manga"],
        Some(("en", "official")),
    );
    shelved(&conn, tree.path(), "fan", &["Manga"], Some(("fan", "fan")));
    derive::derive(&conn).expect("derives");
    let (s, t) = (digest_of(&conn, "S v01.cbz"), digest_of(&conn, "T v01.cbz"));
    for digest in [&s, &t] {
        read_whole(&conn, digest);
    }
    let pair = volumes_paired(&conn, &s, &t, 0.95);
    derive::derive(&conn).expect("derives the join");
    assert_eq!(
        members_by_work(&conn),
        [
            on_work("S", None, "fan", "S - c001.cbz"),
            on_work("T", Some(1.0), "en", "T v01.cbz"),
            on_work("T", Some(1.0), "raw", "S v01.cbz"),
        ],
        "the fixture: S's v01 the guest on T's work, c001 in S's entry"
    );
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("T", Some(1.0), "en", "T v01.cbz"),
            on_work("T", Some(1.0), "fan", "S - c001.cbz"),
            on_work("T", Some(1.0), "raw", "S v01.cbz"),
        ],
        "c001 on T's work beside both volume files"
    );
    assert_eq!(
        super::super::chapter_tests::works(&conn),
        [(Some("T".to_owned()), Some(1.0), false)],
        "T's v01 the one work: none holds c001 alone, and S holds no entry"
    );
    let joined_by: Vec<(String, Option<i64>)> = conn
        .prepare("SELECT key, joined_by FROM edition ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads each edition's pair");
    assert_eq!(
        (report.joined, joined_by),
        (
            1,
            vec![
                ("en".to_owned(), None),
                ("fan".to_owned(), None),
                ("raw".to_owned(), Some(pair)),
            ]
        ),
        "only S's v01 joined, by the volume pair; c001's edition placed by its own pages"
    );
}

/// [`a_chapter_goes_with_its_volume_where_a_join_moves_it`]'s files, with an
/// admin's series T on T's work and, where `by_rule`, a rule's literal series S
/// on `fan`'s chapters: S's v01 the guest on T's work by the volume pair
/// answered, c001 paired with S's v01, and a derive run over both. `more`
/// files, each with its pages, stand beside them.
fn guest_on_a_handed_work(
    label: &str,
    by_rule: bool,
    more: &[(&str, usize)],
) -> (crate::tests::TempDir, Library, i64) {
    use super::super::copy_sets::tests::{paired as volumes_paired, shelved};

    let tree = crate::tests::tempdir(label);
    archives(
        tree.path(),
        &["raw/S/S v01.cbz", "en/T/T v01.cbz", "fan/S/S - c001.cbz"],
        3,
    );
    for &(path, pages) in more {
        crate::scan::tests::write_archive(&tree.path().join(path), pages);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved(&conn, tree.path(), "raw", &["Manga"], Some(("raw", "raw")));
    shelved(
        &conn,
        tree.path(),
        "en",
        &["Manga"],
        Some(("en", "official")),
    );
    shelved(&conn, tree.path(), "fan", &["Manga"], Some(("fan", "fan")));
    if by_rule {
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             SELECT 10, id, 'prefix', 'S/', 'path', 'S' FROM root WHERE path LIKE '%/fan'",
            [],
        )
        .expect("a rule's literal series on fan");
    }
    derive::derive(&conn).expect("derives");
    conn.execute(
        "UPDATE work SET series_id_hand = s.id, series_id = s.id
           FROM (SELECT id FROM series WHERE sort_title = 'T') s
          WHERE work.id = (SELECT work_id FROM edition WHERE key = 'en')",
        [],
    )
    .expect("an admin's series on T's work");
    let (s, t) = (
        digest_named(&conn, "S v01.cbz"),
        digest_named(&conn, "T v01.cbz"),
    );
    for digest in [&s, &t] {
        read_whole(&conn, digest);
    }
    let pair = volumes_paired(&conn, &s, &t, 0.95);
    derive::derive(&conn).expect("derives the join");
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);
    derive::derive(&conn).expect("derives");
    let joined: Vec<(String, i64)> = conn
        .prepare("SELECT key, joined_by FROM edition WHERE joined_by IS NOT NULL")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the editions a pair joined");
    assert_eq!(
        joined,
        [("raw".to_owned(), pair)],
        "the fixture: S's v01 joined T's work by the pair"
    );
    drop(conn);
    (tree, library, pair)
}

/// A rule's literal series S holds c001 in S ([`guest_on_a_handed_work`]):
/// while S's v01 is T's guest, c001 waits in S's entry, as the group its
/// volume went to stands in T. Once the volume pair is split, S's v01 stands
/// in S on that very derive, though its edition still sat on T's work when the
/// derive began, so c001 goes to it: the hand on a host's work is not its
/// guest's.
#[test]
fn a_volume_split_from_its_host_stands_in_its_own_series_on_that_derive() {
    let (_tree, library, pair) = guest_on_a_handed_work("placement-split-from-host", true, &[]);
    let conn = library.conn();
    assert_eq!(
        members_by_work(&conn),
        [
            on_work("S", None, "fan", "S - c001.cbz"),
            on_work("T", Some(1.0), "en", "T v01.cbz"),
            on_work("T", Some(1.0), "raw", "S v01.cbz"),
        ],
        "the fixture: c001 held in S's entry, its volume on T's work"
    );
    crate::matches::set_state(&conn, &[pair], crate::matches::State::Split, None)
        .expect("splits the volume pair");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("S", Some(1.0), "fan", "S - c001.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "en", "T v01.cbz"),
        ],
        "S's v01 back on its own work, c001 placed in it on the split's derive"
    );
}

/// No rule holds c001 ([`guest_on_a_handed_work`]), so it went onto T's work
/// with S's v01, T's guest, and stays there derive after derive while the join
/// stands. The hand on T's work holds it there against no anchor in that
/// guest, through which alone it is there: once the volume pair is split,
/// c001 goes back with S's v01 on that very derive, and the next writes
/// nothing. So too where S's v01, the copy c001 pairs, is set aside for a
/// longer one, as its edition is the guest whichever copy it shows.
#[test]
fn a_chapter_no_rule_holds_leaves_the_host_with_its_split_volume() {
    for longer in [false, true] {
        let more: &[(&str, usize)] = if longer {
            &[("raw/S/S v01b.cbz", 5)]
        } else {
            &[]
        };
        let (_tree, library, pair) =
            guest_on_a_handed_work("placement-leaves-the-host", false, more);
        let conn = library.conn();
        let (shown, aside) = if longer {
            ("S v01b.cbz", vec!["S v01.cbz".to_owned()])
        } else {
            ("S v01.cbz", vec![])
        };
        let set_aside = |conn: &Connection| -> Vec<String> {
            spares_found(conn)
                .into_iter()
                .map(|(name, ..)| name)
                .collect()
        };
        let on_the_host = (
            vec![
                on_work("T", Some(1.0), "en", "T v01.cbz"),
                on_work("T", Some(1.0), "fan", "S - c001.cbz"),
                on_work("T", Some(1.0), "raw", shown),
            ],
            aside.clone(),
        );
        assert_eq!(
            (members_by_work(&conn), set_aside(&conn)),
            on_the_host,
            "c001 on T's work beside its volume, T's guest; a longer copy: {longer}"
        );
        derive::derive(&conn).expect("derives again");
        assert_eq!(
            (members_by_work(&conn), set_aside(&conn)),
            on_the_host,
            "c001 stays there while the join stands; a longer copy: {longer}"
        );
        crate::matches::set_state(&conn, &[pair], crate::matches::State::Split, None)
            .expect("splits the volume pair");

        derive::derive(&conn).expect("derives");

        assert_eq!(
            (members_by_work(&conn), set_aside(&conn)),
            (
                vec![
                    on_work("S", Some(1.0), "fan", "S - c001.cbz"),
                    on_work("S", Some(1.0), "raw", shown),
                    on_work("T", Some(1.0), "en", "T v01.cbz"),
                ],
                aside,
            ),
            "c001 on S's v01 on the split's derive; a longer copy: {longer}"
        );
        let rows = works_and_readers(&conn);
        derive::derive(&conn).expect("derives once more");
        assert_eq!(
            works_and_readers(&conn),
            rows,
            "every row as it stood; a longer copy: {longer}"
        );
    }
}

#[test]
fn a_copy_follows_its_split_guest_volume_unless_held_by_a_rule() {
    const COPY: &str = "S - c001 [Copy].cbz";
    for held_by_rule in [false, true] {
        let (tree, library, pair) = guest_on_a_handed_work("placement-copy-split", false, &[]);
        archives(tree.path(), &["fanB/S/S - c001 [Copy].cbz"], 3);
        let conn = library.conn();
        let fan_b = shelved_in(&conn, tree.path(), "fanB", &["Manga"], Some("fanB"));
        derive::derive(&conn).expect("derives the newly scanned copy");
        copy_pair(&conn, "S - c001.cbz", COPY, 0.8, 8, 8);
        derive::derive(&conn).expect("derives the follower on the host's work");
        assert_eq!(
            members_by_work(&conn),
            [
                on_work("T", Some(1.0), "en", "T v01.cbz"),
                on_work("T", Some(1.0), "fan", "S - c001.cbz"),
                on_work("T", Some(1.0), "fanB", COPY),
                on_work("T", Some(1.0), "raw", "S v01.cbz"),
            ],
            "the follower was on the host's work through the guest"
        );
        if held_by_rule {
            conn.execute(
                "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
                 VALUES (10, ?1, 'prefix', 'S/', 'path', 'T')",
                [fan_b.id],
            )
            .expect("a rule's literal series on the follower");
        }
        crate::matches::set_state(&conn, &[pair], crate::matches::State::Split, None)
            .expect("splits the volume pair");

        derive::derive(&conn).expect("derives the split");

        let mut expected = vec![
            on_work("S", Some(1.0), "fan", "S - c001.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "en", "T v01.cbz"),
        ];
        if held_by_rule {
            expected.push(on_work("T", None, "fanB", COPY));
        } else {
            expected.insert(1, on_work("S", Some(1.0), "fanB", COPY));
        }
        assert_eq!(
            members_by_work(&conn),
            expected,
            "the host's hand does not hold the follower against the guest; rule: {held_by_rule}"
        );
    }
}

/// The hand on T's work holds c001 there against every anchor but one in the
/// guest it came through ([`guest_on_a_handed_work`]): U's v01 pairs it at
/// 0.99, over the 0.95 of S's v01, and c001 stays on T's work, where with no
/// hand it goes to U's.
#[test]
fn a_hand_on_the_host_holds_its_guests_chapter_against_another_volume() {
    for by_hand in [true, false] {
        let (_tree, library, _pair) = guest_on_a_handed_work(
            "placement-held-on-the-host",
            false,
            &[("raw/U/U v01.cbz", 3)],
        );
        let conn = library.conn();
        if !by_hand {
            conn.execute("UPDATE work SET series_id_hand = NULL", [])
                .expect("takes the admin's series back");
        }
        paired(&conn, "S - c001.cbz", "U v01.cbz", 0.99);

        let placed = (0..2)
            .map(|_| {
                derive::derive(&conn).expect("derives");
                members_by_work(&conn)
            })
            .collect::<Vec<_>>();

        let mut members = vec![
            on_work("T", Some(1.0), "en", "T v01.cbz"),
            on_work("T", Some(1.0), "raw", "S v01.cbz"),
            on_work("U", Some(1.0), "raw", "U v01.cbz"),
        ];
        let c001 = on_work(
            if by_hand { "T" } else { "U" },
            Some(1.0),
            "fan",
            "S - c001.cbz",
        );
        members.insert(if by_hand { 1 } else { 2 }, c001);
        assert_eq!(
            placed,
            vec![members; 2],
            "an admin's series on T: {by_hand}"
        );
    }
}

/// T's v01, which an admin moved into S, holds c001, S's chapter by a rule's
/// literal series too. Moved on to U by the admin, T's v01 keeps it: the hand
/// on the volume's own work, no guest's, is read before the rule, which would
/// send c001 back to S's entry. So too where T's v01, the copy c001 pairs, is
/// set aside for a longer one.
#[test]
fn a_hand_on_a_volumes_own_work_holds_a_chapter_over_its_rule() {
    for longer in [false, true] {
        let mut files = vec![
            ("raw/T/T v01.cbz", 3),
            ("raw/U/U v02.cbz", 3),
            ("fan/S/S - c001.cbz", 3),
        ];
        if longer {
            files.push(("raw/T/T v01b.cbz", 5));
        }
        let shown = if longer { "T v01b.cbz" } else { "T v01.cbz" };
        let (_tree, library) = shelf_paged("placement-hand-over-rule", &files);
        let conn = library.conn();
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             SELECT 10, id, 'prefix', 'S/', 'path', 'S' FROM root WHERE path LIKE '%/fan'",
            [],
        )
        .expect("a rule's literal series on fan");
        paired(&conn, "S - c001.cbz", "T v01.cbz", 0.99);

        let placed = ["S", "U"].map(|series| {
            conn.execute(
                "UPDATE work SET series_id_hand = s.id, series_id = s.id
                   FROM (SELECT id FROM series WHERE sort_title = ?1) s
                  WHERE volume = 1",
                [series],
            )
            .expect("an admin's series on T's v01");
            derive::derive(&conn).expect("derives");
            members_by_work(&conn)
        });

        assert_eq!(
            placed,
            ["S", "U"].map(|series| vec![
                on_work(series, Some(1.0), "fan", "S - c001.cbz"),
                on_work(series, Some(1.0), "raw", shown),
                on_work("U", Some(2.0), "raw", "U v02.cbz"),
            ]),
            "c001 in T's v01, in S by hand and then in U; a longer copy: {longer}"
        );
    }
}

/// v01 of one title spelled two ways under one edition key, the host's copy
/// ([`SPACED`]) set aside for the guest's longer one ([`UNDERSCORED`]), which
/// a volume pair joined to it, and an admin's series U on the work showing
/// both; c001, spelled as the guest is, paired with the file `named` and held
/// by a rule's literal series where `rule` gives one. Derived up to the hand,
/// not since c001's pair.
fn guest_shown_on_a_handed_work(
    rule: Option<&str>,
    named: &str,
) -> (crate::tests::TempDir, Library, i64) {
    use super::super::copy_sets::tests::{paired as volumes_paired, shelved};

    let tree = crate::tests::tempdir("placement-guest-shown");
    let c001 = format!("{UNDERSCORED} - c001.cbz");
    let (host, guest) = (
        format!("{SPACED} v01.cbz"),
        format!("{UNDERSCORED} v01.cbz"),
    );
    for (path, pages) in [
        (format!("a/{SPACED}/{host}"), 3),
        (format!("b/{UNDERSCORED}/{guest}"), 5),
        ("u/U/U v02.cbz".to_owned(), 3),
        (format!("fan/{UNDERSCORED}/{c001}"), 3),
    ] {
        crate::scan::tests::write_archive(&tree.path().join(path), pages);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for name in ["a", "b", "u"] {
        shelved(&conn, tree.path(), name, &["Manga"], Some(("raw", "raw")));
    }
    shelved(&conn, tree.path(), "fan", &["Manga"], Some(("fan", "fan")));
    if let Some(series) = rule {
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             SELECT 10, id, 'prefix', ?1, 'path', ?2 FROM root WHERE path LIKE '%/fan'",
            [UNDERSCORED, series],
        )
        .expect("a rule's literal series on fan");
    }
    derive::derive(&conn).expect("derives");
    let (a, b) = (digest_named(&conn, &host), digest_named(&conn, &guest));
    for digest in [&a, &b] {
        read_whole(&conn, digest);
    }
    let pair = volumes_paired(&conn, &a, &b, 0.97);
    derive::derive(&conn).expect("derives the join");
    let handed = conn
        .execute(
            "UPDATE work SET series_id_hand = s.id, series_id = s.id
               FROM (SELECT id FROM series WHERE sort_title = 'U') s
              WHERE work.id = (SELECT work_id FROM edition WHERE joined_by = ?1)",
            [pair],
        )
        .expect("an admin's series U on the joined work");
    assert_eq!(handed, 1, "the fixture: one work shows the guest");
    derive::derive(&conn).expect("derives the hand");
    assert_eq!(
        (
            members_by_work(&conn)
                .into_iter()
                .filter(|(_, volume, ..)| volume.is_some())
                .collect::<Vec<_>>(),
            spares_found(&conn),
        ),
        (
            vec![
                on_work("U", Some(1.0), "raw", &guest),
                on_work("U", Some(2.0), "raw", "U v02.cbz"),
            ],
            vec![(host, "content".to_owned(), Some(pair))],
        ),
        "the fixture: the guest shown in U, the host's copy set aside"
    );
    paired(&conn, &c001, named, 0.95);
    drop(conn);
    (tree, library, pair)
}

/// Where c001 sits beside [`guest_shown_on_a_handed_work`]'s volumes while
/// the join stands: on `series`' work at `volume`.
fn beside_the_guest_shown(series: &str, volume: Option<f64>) -> Vec<OnWork> {
    let mut members = vec![
        on_work(series, volume, "fan", &format!("{UNDERSCORED} - c001.cbz")),
        on_work("U", Some(1.0), "raw", &format!("{UNDERSCORED} v01.cbz")),
        on_work("U", Some(2.0), "raw", "U v02.cbz"),
    ];
    members.sort_by(|a, b| (&a.0, &a.2, &a.3).cmp(&(&b.0, &b.2, &b.3)));
    members
}

/// A rule names U, the series an admin gave the work that shows v01, as c001's:
/// while the join stands, the guest shown stands in that work's series, so
/// c001 goes to it, whichever copy its pair names, and a second derive writes
/// nothing.
#[test]
fn a_rule_naming_the_hands_series_places_a_chapter_on_the_guest_shown() {
    for spelling in [SPACED, UNDERSCORED] {
        let named = format!("{spelling} v01.cbz");
        let (_tree, library, _pair) = guest_shown_on_a_handed_work(Some("U"), &named);
        let conn = library.conn();

        derive::derive(&conn).expect("derives");

        assert_eq!(
            members_by_work(&conn),
            beside_the_guest_shown("U", Some(1.0)),
            "c001 on v01's work; its pair names {named}"
        );
        let rows = works_and_readers(&conn);
        derive::derive(&conn).expect("derives again");
        assert_eq!(
            works_and_readers(&conn),
            rows,
            "every row as it stood; its pair names {named}"
        );
    }
}

/// A rule names the host's own series as c001's, and the work that shows v01
/// stands in U by an admin's hand: c001 waits in its entry on every derive, as
/// a held chapter is never shown outside its rule's series.
#[test]
fn a_rule_naming_the_hosts_series_keeps_a_chapter_off_the_guest_shown() {
    for spelling in [SPACED, UNDERSCORED] {
        let named = format!("{spelling} v01.cbz");
        let (_tree, library, _pair) = guest_shown_on_a_handed_work(Some(SPACED), &named);
        let conn = library.conn();

        let derives = [1, 2].map(|_| {
            derive::derive(&conn).expect("derives");
            members_by_work(&conn)
        });

        assert_eq!(
            derives,
            [1, 2].map(|_| beside_the_guest_shown(SPACED, None)),
            "c001 in its entry on both derives; its pair names {named}"
        );
    }
}

/// No rule holds c001: it stays on the work that shows v01 derive after derive
/// while the join stands. Split, the guest keeps that work and its hand and
/// the host's copy goes back to its own, and c001 goes with the file its pair
/// names on that very derive, the host's, set aside till then, as much as the
/// guest's.
#[test]
fn a_chapter_no_rule_holds_stays_on_the_guest_shown_until_the_split() {
    for spelling in [SPACED, UNDERSCORED] {
        let named = format!("{spelling} v01.cbz");
        let (_tree, library, pair) = guest_shown_on_a_handed_work(None, &named);
        let conn = library.conn();

        let derives = [1, 2, 3].map(|_| {
            derive::derive(&conn).expect("derives");
            members_by_work(&conn)
        });

        assert_eq!(
            derives,
            [1, 2, 3].map(|_| beside_the_guest_shown("U", Some(1.0))),
            "c001 on v01's work on every derive; its pair names {named}"
        );
        crate::matches::set_state(&conn, &[pair], crate::matches::State::Split, None)
            .expect("splits the volume pair");

        derive::derive(&conn).expect("derives the split");

        let mut apart =
            beside_the_guest_shown(if spelling == SPACED { SPACED } else { "U" }, Some(1.0));
        let host = on_work(SPACED, Some(1.0), "raw", &format!("{SPACED} v01.cbz"));
        apart.insert(usize::from(spelling == SPACED), host);
        assert_eq!(
            members_by_work(&conn),
            apart,
            "c001 with the file its pair names: {named}"
        );
    }
}

/// Two Titletree sources' chapters of S, each paired with v01: the fixture
/// keys the Titletree directory `Titletree`, so v01's work holds one
/// `Titletree` edition of both, and S holds no entry.
#[test]
fn two_titletree_sources_chapters_in_one_volume_are_one_edition() {
    const ONE: &str = "Titletree/mangas/MarshFen (EN)/S/Chapter 1.cbz";
    const TWO: &str = "Titletree/mangas/Mossyharbour (EN)/S/Chapter 2.cbz";
    let tree = crate::tests::tempdir("placement-titletree");
    archives(tree.path(), &["raw/S/S v01.cbz", ONE, TWO], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(
        &conn,
        tree.path(),
        "Titletree",
        &["Manga"],
        Some("Titletree"),
    );
    derive::derive(&conn).expect("derives");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("Titletree", "Chapter 1.cbz"),
            in_entry("Titletree", "Chapter 2.cbz"),
        ],
        "the fixture: both sources' chapters in S's entry under Titletree"
    );
    for chapter in ["Chapter 1.cbz", "Chapter 2.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 0.95);
    }

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "Titletree", "Chapter 1.cbz"),
            in_volume(1.0, "Titletree", "Chapter 2.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
}

#[test]
fn copies_from_two_titletree_title_directories_show_one_in_the_volume() {
    let tree = crate::tests::tempdir("placement-kimetsu-copies");
    let volume = "Kimetsu no Yaiba v01.cbz";
    let group_a = "GroupA_Chapter 1.cbz";
    let group_b = "GroupB_Chapter 1.cbz";
    let chapter = "Chapter 1.cbz";
    archives(
        tree.path(),
        &["raw/Kimetsu no Yaiba/Kimetsu no Yaiba v01.cbz"],
        3,
    );
    let cirvox = tree.path().join("Titletree/mangas/Cirvox (EN)");
    for (title, name, label) in [
        ("Demon Slayer_ Kimetsu no Yaiba", group_a, "copy C"),
        ("Demon Slayer_ Kimetsu no Yaiba", group_b, "copy B"),
        ("Kimetsu no Yaiba", chapter, "copy A"),
    ] {
        write_archive_labelled(&cirvox.join(title).join(name), 3, "jpg", label);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(
        &conn,
        tree.path(),
        "Titletree",
        &["Manga"],
        Some("Titletree"),
    );
    derive::derive(&conn).expect("derives before pairing");
    for (name, height) in [(group_a, 1600), (group_b, 1800), (chapter, 1700)] {
        assert_eq!(
            chapter_of(&conn, name).0,
            Some(1.0),
            "{name} reads chapter 1"
        );
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }
    paired(&conn, group_a, volume, 0.95);
    paired(&conn, group_b, volume, 0.95);
    copy_pair(&conn, group_a, group_b, 0.8, 8, 8);
    copy_pair(&conn, group_b, chapter, 0.8, 8, 8);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "Titletree", group_b),
            spare_in_volume(1.0, "Titletree", group_a),
            spare_in_volume(1.0, "Titletree", chapter),
            in_volume(1.0, "raw", volume),
        ]
    );
}

/// The library's matching by content off, and pairs stored at C 1.0 all the
/// same: no pair places a chapter, so c001 stays in the entry, and
/// `S - v01 c002.cbz` joins v01 by its name, as with no pair.
#[test]
fn with_matching_off_no_pair_places_a_chapter() {
    let tree = crate::tests::tempdir("placement-matching-off");
    archives(
        tree.path(),
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - v01 c002.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives");
    let by_name = vec![
        in_volume(1.0, "fan", "S - v01 c002.cbz"),
        in_volume(1.0, "raw", "S v01.cbz"),
        in_entry("fan", "S - c001.cbz"),
    ];
    assert_eq!(
        held(&conn),
        by_name,
        "the fixture: c002 joined to v01 by name, c001 in the entry"
    );
    for chapter in ["S - c001.cbz", "S - v01 c002.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 1.0);
    }

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(held(&conn), by_name, "as with no pair");
    assert_eq!(
        (report.chapters_by_pages, report.chapters_by_name),
        (0, 1),
        "placed by their pages, joined by name"
    );
}

/// c001 under `fan` in library Chapters and v01 under `raw` in library
/// Volumes, both matching by content: no one library reaches both files, so
/// their pair places nothing, though a library matching reaches each; once
/// `fan` is linked into Volumes as well, it does.
#[test]
fn a_chapter_and_a_volume_sharing_no_matching_library_stay_apart() {
    let tree = crate::tests::tempdir("placement-apart");
    archives(tree.path(), &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Volumes"], None);
    let fan = shelved_in(&conn, tree.path(), "fan", &["Chapters"], Some("fan"));
    derive::derive(&conn).expect("derives");
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ],
        "apart: no one library reaches both"
    );

    crate::scan::add_root_checked_in(&conn, &fan.path, crate::scan::InLibrary::Named("Volumes"))
        .expect("links fan into Volumes");
    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "Volumes reaches both"
    );
}

/// As above, Volumes' matching off and `fan` linked into it: one library
/// reaches both files, but it does not match by content, and none that does
/// reaches v01, so the pair places nothing.
#[test]
fn a_volume_only_a_library_with_matching_off_reaches_is_no_anchor() {
    let tree = crate::tests::tempdir("placement-volumes-off");
    archives(tree.path(), &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Volumes"], None);
    shelved_in(
        &conn,
        tree.path(),
        "fan",
        &["Chapters", "Volumes"],
        Some("fan"),
    );
    matching_off(&conn, "Volumes");
    derive::derive(&conn).expect("derives");
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ]
    );
}

/// c001 under `raw2`, keyed `raw` as v01's file is, in libraries Manga and
/// Other, and v01 under `raw` in Manga alone, every library matching: Manga
/// reaches both, so c001 is placed under v01's key, and the copy pick files
/// it. Other reaches c001 and not v01, so as v01's spare it would be lost to
/// Other's accounts: it is an edition of its own, `raw-2`, a copy of `raw`.
#[test]
fn a_placed_chapter_another_library_reaches_alone_is_an_edition_of_its_own() {
    let tree = crate::tests::tempdir("placement-own-edition");
    archives(tree.path(), &["raw/S/S v01.cbz", "raw2/S/S - c001.cbz"], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], Some("raw"));
    shelved_in(&conn, tree.path(), "raw2", &["Manga", "Other"], Some("raw"));
    derive::derive(&conn).expect("derives");
    for (name, height) in [("S v01.cbz", 1200), ("S - c001.cbz", 1800)] {
        let digest = digest_of(&conn, name);
        read_whole(&conn, &digest);
        crate::copies::put_height(&conn, &digest, Some(height)).expect("stores the height");
    }
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("raw", "S - c001.cbz"),
        ],
        "the fixture: c001 in S's entry under raw"
    );
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    let copy_of: Vec<(String, Option<String>)> = conn
        .prepare("SELECT key, copy_of FROM edition ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads each edition's copy_of");
    assert_eq!(
        (held(&conn), copy_of),
        (
            vec![
                in_volume(1.0, "raw", "S v01.cbz"),
                in_volume(1.0, "raw-2", "S - c001.cbz"),
            ],
            vec![
                ("raw".to_owned(), None),
                ("raw-2".to_owned(), Some("raw".to_owned())),
            ],
        ),
        "c001 an edition of its own beside v01's"
    );
}

/// One library with matching on reaches c001 and v01 together only through a
/// copy's directory: c001's bytes again under `copies` in Volumes, which
/// holds v01, while its own directory `fan` is in Chapters alone; or v01's
/// bytes again under `copies` in Chapters, which holds c001, while `raw` is in
/// Volumes alone. Each file's own directory is walked first, so it stays the
/// primary, and the copy's library places the chapter.
#[test]
fn a_library_reaching_a_file_only_through_a_copy_places_it() {
    for chapter_copied in [true, false] {
        let tree = crate::tests::tempdir("placement-copy-reach");
        archives(tree.path(), &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"], 3);
        let (from, name, reaching) = if chapter_copied {
            ("fan/S/S - c001.cbz", "S - c001.cbz", "Volumes")
        } else {
            ("raw/S/S v01.cbz", "S v01.cbz", "Chapters")
        };
        std::fs::create_dir_all(tree.path().join("copies/S")).expect("makes copies/S");
        std::fs::copy(
            tree.path().join(from),
            tree.path().join("copies/S").join(name),
        )
        .expect("copies the bytes");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Volumes"], None);
        shelved_in(&conn, tree.path(), "fan", &["Chapters"], Some("fan"));
        // Last, so each file's own directory keeps its primary.
        let copies = shelved_in(&conn, tree.path(), "copies", &[reaching], Some("copies"));
        derive::derive(&conn).expect("derives");
        let rows: Vec<(String, i64)> = conn
            .prepare(
                "SELECT m.path, r.root_id FROM member m JOIN member_root r ON r.member_id = m.id
                  ORDER BY m.path, r.root_id",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .expect("reads each member's directories");
        let copied_into: Vec<String> = rows
            .iter()
            .filter(|(_, root)| *root == copies.id)
            .map(|(path, _)| {
                std::path::Path::new(path)
                    .strip_prefix(tree.path())
                    .expect("under the tree")
                    .to_string_lossy()
                    .into_owned()
            })
            .collect();
        assert_eq!(
            (held(&conn), copied_into),
            (
                vec![
                    in_volume(1.0, "raw", "S v01.cbz"),
                    in_entry("fan", "S - c001.cbz"),
                ],
                vec![from.to_owned()],
            ),
            "the fixture: c001 in the entry, and {from} the primary of the bytes under copies"
        );
        paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

        derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", "S - c001.cbz"),
                in_volume(1.0, "raw", "S v01.cbz"),
            ],
            "c001 placed through {reaching}, c001 copied: {chapter_copied}"
        );
    }
}

/// A rule's literal series `S` on `fan`'s chapters holds c001 in S (§4
/// "Hand wins"): it anchors in S's v01 at 0.91 though T's v01 pairs at 0.99,
/// and with T's pair alone it stays in S's entry.
#[test]
fn a_chapter_a_literal_series_rule_holds_anchors_only_in_its_series() {
    for with_s in [true, false] {
        let (_tree, library) = shelf(
            "placement-held-by-rule",
            &["raw/S/S v01.cbz", "raw/T/T v01.cbz", "fan/S/S - c001.cbz"],
        );
        let conn = library.conn();
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             SELECT 10, id, 'prefix', 'S/', 'path', 'S' FROM root WHERE path LIKE '%/fan'",
            [],
        )
        .expect("a rule's literal series on fan");
        paired(&conn, "S - c001.cbz", "T v01.cbz", 0.99);
        if with_s {
            paired(&conn, "S - c001.cbz", "S v01.cbz", 0.91);
        }

        derive::derive(&conn).expect("derives");

        let c001 = if with_s {
            on_work("S", Some(1.0), "fan", "S - c001.cbz")
        } else {
            on_work("S", None, "fan", "S - c001.cbz")
        };
        assert_eq!(
            members_by_work(&conn),
            [
                c001,
                on_work("S", Some(1.0), "raw", "S v01.cbz"),
                on_work("T", Some(1.0), "raw", "T v01.cbz"),
            ],
            "c001 in S, S's v01 paired too: {with_s}"
        );
    }
}

/// An admin's series on S's entry keeps its chapter in the entry (§4
/// "Linking by hand": a hand series on the entry is not the link): with S's
/// own series by hand, c001 pairs T's v01 alone and stays there; with U's, it
/// stays there too, though U's v01, of the series the entry stands in, pairs
/// at 0.91, and S's v01, of the series its name reads, at 0.99.
#[test]
fn an_admin_series_on_the_entry_holds_its_chapters() {
    let (mut found, mut expected) = (Vec::new(), Vec::new());
    for by_hand in ["S", "U"] {
        let (_tree, library) = shelf(
            "placement-held-by-hand",
            &[
                "raw/S/S v01.cbz",
                "raw/T/T v01.cbz",
                "raw/U/U v01.cbz",
                "fan/S/S - c001.cbz",
            ],
        );
        let conn = library.conn();
        conn.execute(
            "UPDATE work SET series_id_hand = s.id, series_id = s.id
               FROM (SELECT id FROM series WHERE sort_title = ?1) s
              WHERE chapter_entry = 1",
            [by_hand],
        )
        .expect("an admin's series on the entry");
        derive::derive(&conn).expect("derives");
        let mut fixture = vec![
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
            on_work("U", Some(1.0), "raw", "U v01.cbz"),
            on_work(by_hand, None, "fan", "S - c001.cbz"),
        ];
        fixture.sort_by(|a, b| (&a.0, &a.2, &a.3).cmp(&(&b.0, &b.2, &b.3)));
        assert_eq!(
            members_by_work(&conn),
            fixture,
            "the fixture: the entry stands in {by_hand}"
        );
        if by_hand == "S" {
            paired(&conn, "S - c001.cbz", "T v01.cbz", 0.99);
        } else {
            paired(&conn, "S - c001.cbz", "S v01.cbz", 0.99);
            paired(&conn, "S - c001.cbz", "U v01.cbz", 0.91);
        }

        derive::derive(&conn).expect("derives");

        found.push((by_hand, members_by_work(&conn)));
        expected.push((by_hand, fixture));
    }
    assert_eq!(
        found, expected,
        "c001 in the entry, standing in its hand series"
    );
}

/// A hand title on S's entry titles the entry and holds nothing (§4 "Hand
/// wins" holds a chapter by its series only): c001 pairs T's v01 and goes
/// into it, derive after derive, and T's v01 keeps its own title, with no hand
/// value of the entry's.
#[test]
fn a_hand_title_on_the_entry_holds_nothing() {
    let (_tree, library) = shelf(
        "placement-hand-title",
        &["raw/T/T v01.cbz", "fan/S/S - c001.cbz"],
    );
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET title_hand = 'By Hand', title = 'By Hand' WHERE chapter_entry = 1",
        [],
    )
    .expect("an admin's title on the entry");
    paired(&conn, "S - c001.cbz", "T v01.cbz", 0.95);

    assert_eq!(hands_across_derives(&conn, 2), vec![in_t_v01(); 2]);
}

/// A hand number on S's entry numbers the entry, not the volume its last
/// chapter goes into: c001 pairs T's v01 and goes into it, derive after
/// derive, and T's v01 stays volume 1, with no hand value of the entry's.
#[test]
fn an_entrys_hand_volume_never_renumbers_the_volume_its_last_chapter_joins() {
    let (_tree, library) = shelf(
        "placement-hand-volume",
        &["raw/T/T v01.cbz", "fan/S/S - c001.cbz"],
    );
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET volume_hand = 7, volume = 7 WHERE chapter_entry = 1",
        [],
    )
    .expect("an admin's number on the entry");
    paired(&conn, "S - c001.cbz", "T v01.cbz", 0.95);

    assert_eq!(hands_across_derives(&conn, 2), vec![in_t_v01(); 2]);
}

/// A hand title on S's entry never clashes with T's v01's own: c001 pairs
/// T's v01 and goes into it, and the emptied entry folds into T's v01, which
/// keeps its title "Vol One", with the reader's place and note on c001's
/// second page following onto it, derive after derive.
#[test]
fn an_entrys_hand_title_never_clashes_with_the_volume_its_last_chapter_joins() {
    let (_tree, library) = shelf(
        "placement-hand-titles",
        &["raw/T/T v01.cbz", "fan/S/S - c001.cbz"],
    );
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET title_hand = 'By Hand', title = 'By Hand' WHERE chapter_entry = 1",
        [],
    )
    .expect("an admin's title on the entry");
    conn.execute(
        "UPDATE work SET title_hand = 'Vol One', title = 'Vol One' WHERE volume = 1",
        [],
    )
    .expect("an admin's title on T's v01");
    let entry = entry_id(&conn, "S");
    assert_eq!(
        page_at(&conn, entry, "fan", 1),
        Some(("S - c001.cbz".to_owned(), 1)),
        "the fixture: slot 1 is c001's second page"
    );
    a_place_and_a_note(&conn, entry, "fan", 1);
    paired(&conn, "S - c001.cbz", "T v01.cbz", 0.95);

    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                (report.emptied_works, report.unfolded_works),
                members_by_work(&conn),
                hands(&conn),
                readers_rows(&conn),
            )
        })
        .collect();

    let v01 = work_of(&conn, 1.0);
    let page = Some(("S - c001.cbz".to_owned(), 1));
    let placed = |folded| {
        (
            folded,
            vec![
                on_work("T", Some(1.0), "fan", "S - c001.cbz"),
                on_work("T", Some(1.0), "raw", "T v01.cbz"),
            ],
            vec![(
                Some("T".to_owned()),
                "Vol One".to_owned(),
                Some("Vol One".to_owned()),
                Some(1.0),
                None,
                None,
            )],
            vec![("note", v01, page.clone()), ("progress", v01, page.clone())],
        )
    };
    assert_eq!(
        derives,
        [placed((1, 0)), placed((0, 0))],
        "the entry folds into T's v01 once, which keeps its title and takes the rows"
    );
}

#[test]
fn custom_covers_stay_off_the_volume_an_entrys_last_chapter_joins() {
    let (_tree, library) = shelf(
        "placement-custom-covers",
        &["raw/T/T v01.cbz", "fan/S/S - c001.cbz"],
    );
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    let volume = work_of(&conn, 1.0);
    conn.execute(
        "UPDATE work SET custom_cover_sha256 = 'entry-work' WHERE id = ?1",
        [entry],
    )
    .expect("sets entry work cover");
    conn.execute(
        "UPDATE edition SET custom_cover_sha256 = 'entry-fan' WHERE work_id = ?1 AND key = 'fan'",
        [entry],
    )
    .expect("sets entry edition cover");
    paired(&conn, "S - c001.cbz", "T v01.cbz", 0.95);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!((report.emptied_works, report.unfolded_works), (1, 0));
    let covers = conn
        .query_row(
            "SELECT work.custom_cover_sha256, edition.custom_cover_sha256
               FROM work JOIN edition ON edition.work_id = work.id
              WHERE work.id = ?1 AND edition.key = 'fan'",
            [volume],
            |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, Option<String>>(1)?,
                ))
            },
        )
        .expect("reads the volume work and its joined edition");
    assert_eq!(
        covers,
        (None, None),
        "the volume work and its joined edition keep neither entry override"
    );
}

/// What the works hold ([`members_by_work`]) and their hand values
/// ([`hands`]) after each of `derives` derives in turn.
fn hands_across_derives(conn: &Connection, derives: usize) -> Vec<(Vec<OnWork>, Vec<Hands>)> {
    (0..derives)
        .map(|_| {
            derive::derive(conn).expect("derives");
            (members_by_work(conn), hands(conn))
        })
        .collect()
}

/// c001 in T's v01 beside its own file, and T's v01 as derive made it.
fn in_t_v01() -> (Vec<OnWork>, Vec<Hands>) {
    (
        vec![
            on_work("T", Some(1.0), "fan", "S - c001.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
        ],
        vec![unhanded("T", "T v01", 1.0)],
    )
}

/// A work's series, volume and title.
type Titled = (String, Option<f64>, String);

/// Every work's [`Titled`], in that order.
fn works_titled(conn: &Connection) -> Vec<Titled> {
    conn.prepare(
        "SELECT s.sort_title, w.volume, w.title FROM work w
           JOIN series s ON s.id = w.series_id
          ORDER BY 1, 2, 3",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect()
    })
    .expect("reads each work's title")
}

/// A work of `series` at `volume` titled `title`.
fn titled(series: &str, volume: Option<f64>, title: &str) -> Titled {
    (series.to_owned(), volume, title.to_owned())
}

/// What the works hold ([`members_by_work`]) and how they are titled
/// ([`works_titled`]) after each of `derives` derives in turn.
fn across_derives(conn: &Connection, derives: usize) -> Vec<(Vec<OnWork>, Vec<Titled>)> {
    (0..derives)
        .map(|_| {
            derive::derive(conn).expect("derives");
            (members_by_work(conn), works_titled(conn))
        })
        .collect()
}

/// T's v01, which an admin moved into S by hand, keeps c001, S's chapter
/// pairing it at 0.99, derive after derive: once there, c001 sits in a work
/// whose hand series S holds it, and the volume's work stands in S too,
/// whatever T's file name reads. c002 stays in S's entry throughout.
#[test]
fn a_volume_an_admin_moved_into_the_series_keeps_its_chapter_across_derives() {
    let (_tree, library) = shelf(
        "placement-moved-volume",
        &[
            "raw/T/T v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
        ],
    );
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET series_id_hand = s.id, series_id = s.id
           FROM (SELECT id FROM series WHERE sort_title = 'S') s
          WHERE volume = 1",
        [],
    )
    .expect("an admin's series S on T's v01");
    paired(&conn, "S - c001.cbz", "T v01.cbz", 0.99);

    let placed = (
        vec![
            on_work("S", Some(1.0), "fan", "S - c001.cbz"),
            on_work("S", None, "fan", "S - c002.cbz"),
            on_work("S", Some(1.0), "raw", "T v01.cbz"),
        ],
        vec![
            titled("S", None, "Chapter 2"),
            titled("S", Some(1.0), "T v01"),
        ],
    );
    assert_eq!(across_derives(&conn, 4), vec![placed; 4]);
}

/// Every work an admin gave a series by hand: that series and the work's
/// volume.
fn works_by_hand(conn: &Connection) -> Vec<(String, Option<f64>)> {
    conn.prepare(
        "SELECT s.sort_title, w.volume FROM work w
           JOIN series s ON s.id = w.series_id_hand
          ORDER BY 1, 2",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect()
    })
    .expect("reads each work's hand series")
}

/// An admin's series U on S's entry keeps its chapters there derive after
/// derive, the entry standing in U by that hand (§4 "Linking by hand"),
/// though c001 pairs T's v01 at 0.99 and U's v01 at 0.91: with c002 beside it
/// unpaired; with c001 its only chapter; and with c002 pairing T's v01 at
/// 0.99 and U's v02 at 0.91, so the two chapters' pages name two of U's
/// volumes.
#[test]
fn an_admin_series_on_the_entry_keeps_its_chapters_in_the_entry_across_derives() {
    let (mut found, mut expected) = (Vec::new(), Vec::new());
    for fixture in ["c002 unpaired", "c001 alone", "two volumes"] {
        let mut files = vec!["raw/T/T v01.cbz", "raw/U/U v01.cbz", "fan/S/S - c001.cbz"];
        if fixture != "c001 alone" {
            files.push("fan/S/S - c002.cbz");
        }
        if fixture == "two volumes" {
            files.push("raw/U/U v02.cbz");
        }
        let (_tree, library) = shelf("placement-kept-by-hand", &files);
        let conn = library.conn();
        conn.execute(
            "UPDATE work SET series_id_hand = s.id, series_id = s.id
               FROM (SELECT id FROM series WHERE sort_title = 'U') s
              WHERE chapter_entry = 1",
            [],
        )
        .expect("an admin's series U on S's entry");
        paired(&conn, "S - c001.cbz", "T v01.cbz", 0.99);
        paired(&conn, "S - c001.cbz", "U v01.cbz", 0.91);
        if fixture == "two volumes" {
            paired(&conn, "S - c002.cbz", "T v01.cbz", 0.99);
            paired(&conn, "S - c002.cbz", "U v02.cbz", 0.91);
        }

        let derives: Vec<_> = (0..3)
            .map(|_| {
                derive::derive(&conn).expect("derives");
                (
                    members_by_work(&conn),
                    works_titled(&conn),
                    works_by_hand(&conn),
                )
            })
            .collect();
        found.push((fixture, derives));

        let mut members = vec![
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
            on_work("U", None, "fan", "S - c001.cbz"),
            on_work("U", Some(1.0), "raw", "U v01.cbz"),
        ];
        let mut titles = vec![
            titled("T", Some(1.0), "T v01"),
            titled("U", None, "Chapter 1"),
            titled("U", Some(1.0), "U v01"),
        ];
        if fixture != "c001 alone" {
            members.insert(2, on_work("U", None, "fan", "S - c002.cbz"));
            titles[1] = titled("U", None, "Chapters 1–2");
        }
        if fixture == "two volumes" {
            members.push(on_work("U", Some(2.0), "raw", "U v02.cbz"));
            titles.push(titled("U", Some(2.0), "U v02"));
        }
        let hand = vec![("U".to_owned(), None)];
        expected.push((fixture, vec![(members, titles, hand); 3]));
    }
    assert_eq!(
        found, expected,
        "every chapter in U's entry on every derive"
    );
}

/// c003, under X, pairs T's v01 at 0.99 and U's v01 at 0.91; then it moves
/// into S's directory, whose entry an admin gave series U, and waits there
/// with c001 and c002 derive after derive: the hand is read from the whole
/// entry, and on the derive c003 arrives its file still sits in X's work.
/// X's entry keeps c003's old path, gone from disk, as a work keeps a file
/// gone missing.
#[test]
fn a_chapter_moved_into_an_entry_with_a_hand_series_waits_there() {
    let (tree, library) = shelf(
        "placement-moved-to-hand",
        &[
            "raw/T/T v01.cbz",
            "raw/U/U v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
            "fan/X/X - c003.cbz",
        ],
    );
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET series_id_hand = s.id, series_id = s.id
           FROM (SELECT id FROM series WHERE sort_title = 'U') s
          WHERE chapter_entry = 1
            AND series_id = (SELECT id FROM series WHERE sort_title = 'S')",
        [],
    )
    .expect("an admin's series U on S's entry");
    paired(&conn, "X - c003.cbz", "T v01.cbz", 0.99);
    paired(&conn, "X - c003.cbz", "U v01.cbz", 0.91);
    std::fs::rename(
        tree.path().join("fan/X/X - c003.cbz"),
        tree.path().join("fan/S/S - c003.cbz"),
    )
    .expect("moves c003 into S's directory");
    let fan = crate::scan::roots(&conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with("fan"))
        .expect("the fan directory");
    crate::scan::scan_root(&conn, &fan).expect("walks fan again");

    let derives: Vec<_> = (0..3)
        .map(|_| {
            derive::derive(&conn).expect("derives");
            (
                members_by_work(&conn),
                works_titled(&conn),
                works_by_hand(&conn),
            )
        })
        .collect();

    let kept = (
        vec![
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
            on_work("U", None, "fan", "S - c001.cbz"),
            on_work("U", None, "fan", "S - c002.cbz"),
            on_work("U", None, "fan", "S - c003.cbz"),
            on_work("U", Some(1.0), "raw", "U v01.cbz"),
            on_work("X", None, "fan", "X - c003.cbz"),
        ],
        vec![
            titled("T", Some(1.0), "T v01"),
            titled("U", None, "Chapters 1–3"),
            titled("U", Some(1.0), "U v01"),
            titled("X", None, "Chapter 3"),
        ],
        vec![("U".to_owned(), None)],
    );
    assert_eq!(derives, vec![kept; 3], "c003 in U's entry on every derive");
}

/// A member with whether its work is the row `row`, the series that work
/// stands in and the one an admin gave it by hand.
type OnRow = (bool, String, Option<String>, String);

/// Each member as [`OnRow`] reads it, in that order.
fn on_rows(conn: &Connection, row: i64) -> Vec<OnRow> {
    let mut read: Vec<OnRow> = conn
        .prepare(
            "SELECT w.id = ?1, s.sort_title, h.sort_title, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
               JOIN series s ON s.id = w.series_id
               LEFT JOIN series h ON h.id = w.series_id_hand",
        )
        .and_then(|mut stmt| {
            stmt.query_map([row], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    super::super::chapter_tests::file_name(&r.get::<_, String>(3)?),
                ))
            })?
            .collect()
        })
        .expect("reads each member's row");
    read.sort();
    read
}

/// U's entry, its series U set by hand, holds c001 to c003, with a reader's
/// place and note on c002's first page; then a rule's literal series takes
/// c003 to a series of its own. U's row keeps c001, c002, its hand series
/// and the reader's rows, and c003 goes to a new row, whether its series
/// sorts before U or after it: an entry finds no other entry's row by the
/// hand series on it, or the one derived first would take that row and the
/// hand on it.
#[test]
fn a_chapter_a_rule_takes_from_an_entry_with_a_hand_series_leaves_it_its_row() {
    let (mut found, mut expected) = (Vec::new(), Vec::new());
    for series in ["A", "Z"] {
        let (_tree, library) = shelf(
            "placement-hand-row",
            &[
                "fan/U/U - c001.cbz",
                "fan/U/U - c002.cbz",
                "fan/U/U - c003.cbz",
            ],
        );
        let conn = library.conn();
        conn.execute(
            "UPDATE work SET series_id_hand = series_id WHERE chapter_entry = 1",
            [],
        )
        .expect("an admin's series U on U's entry");
        let row = entry_id(&conn, "U");
        a_place_and_a_note(&conn, row, "fan", 3);
        let page = Some(("U - c002.cbz".to_owned(), 0));
        let readers = vec![("note", row, page.clone()), ("progress", row, page)];
        let kept = |name: &str| (true, "U".to_owned(), Some("U".to_owned()), name.to_owned());
        assert_eq!(
            (on_rows(&conn, row), readers_rows(&conn)),
            (
                vec![
                    kept("U - c001.cbz"),
                    kept("U - c002.cbz"),
                    kept("U - c003.cbz")
                ],
                readers.clone()
            ),
            "the fixture: U's row holds every chapter, and the reader's rows c002's first page"
        );
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             SELECT 10, id, 'prefix', 'U/U - c003', 'path', ?1 FROM root WHERE path LIKE '%/fan'",
            [series],
        )
        .expect("a rule's literal series on c003");

        derive::derive(&conn).expect("derives");

        found.push((series, on_rows(&conn, row), readers_rows(&conn)));
        expected.push((
            series,
            vec![
                (false, series.to_owned(), None, "U - c003.cbz".to_owned()),
                kept("U - c001.cbz"),
                kept("U - c002.cbz"),
            ],
            readers,
        ));
    }
    assert_eq!(
        found, expected,
        "U's row keeps c001, c002, its hand and its readers"
    );
}

/// A rule's literal series U on `fan`'s chapters of S, and an admin's series
/// U on their entry: the entry keeps c001 derive after derive, though c001
/// pairs U's v01 at 0.95, as a hand series on the entry keeps its chapters
/// whatever else holds them.
#[test]
fn a_literal_series_rule_places_no_chapter_of_an_entry_with_a_hand_series() {
    let (_tree, library) = shelf(
        "placement-rule-and-hand",
        &["raw/U/U v01.cbz", "fan/S/S - c001.cbz"],
    );
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         SELECT 10, id, 'prefix', 'S/', 'path', 'U' FROM root WHERE path LIKE '%/fan'",
        [],
    )
    .expect("a rule's literal series U on fan");
    conn.execute(
        "UPDATE work SET series_id_hand = s.id, series_id = s.id
           FROM (SELECT id FROM series WHERE sort_title = 'U') s
          WHERE chapter_entry = 1",
        [],
    )
    .expect("an admin's series U on the entry");
    paired(&conn, "S - c001.cbz", "U v01.cbz", 0.95);

    let derives: Vec<_> = (0..3)
        .map(|_| {
            derive::derive(&conn).expect("derives");
            (members_by_work(&conn), works_by_hand(&conn))
        })
        .collect();

    let kept = (
        vec![
            on_work("U", None, "fan", "S - c001.cbz"),
            on_work("U", Some(1.0), "raw", "U v01.cbz"),
        ],
        vec![("U".to_owned(), None)],
    );
    assert_eq!(derives, vec![kept; 3], "c001 in U's entry on every derive");
}

/// An admin's series T on T's v01, its own, holds c001 once c001 sits there,
/// and no other chapter of S's entry: a hand series on a volume's work is no
/// hand on the entry. c002 stays in S's v01, which it pairs, and c003 in the
/// entry, derive after derive.
#[test]
fn a_hand_series_on_a_volume_holds_no_other_chapter_of_the_entry() {
    let (_tree, library) = shelf(
        "placement-pinned-volume",
        &[
            "raw/S/S v01.cbz",
            "raw/T/T v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
            "fan/S/S - c003.cbz",
        ],
    );
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET series_id_hand = series_id
          WHERE series_id = (SELECT id FROM series WHERE sort_title = 'T')",
        [],
    )
    .expect("an admin's series T on T's v01");
    paired(&conn, "S - c001.cbz", "T v01.cbz", 0.99);
    paired(&conn, "S - c002.cbz", "S v01.cbz", 0.95);

    let placed = (
        vec![
            on_work("S", Some(1.0), "fan", "S - c002.cbz"),
            on_work("S", None, "fan", "S - c003.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(1.0), "fan", "S - c001.cbz"),
            on_work("T", Some(1.0), "raw", "T v01.cbz"),
        ],
        vec![
            titled("S", None, "Chapter 3"),
            titled("S", Some(1.0), "S v01"),
            titled("T", Some(1.0), "T v01"),
        ],
    );
    assert_eq!(across_derives(&conn, 3), vec![placed; 3]);
}

/// Under the volume file's key the chapter is one more copy of v01, which the
/// copy pick files: v01's own file shows, though c001's pages are taller, and
/// c001 is its spare by name, a copy of chapters beside a copy of none. v01
/// still takes part as a volume, and c001 as a chapter.
#[test]
fn under_the_volume_files_key_a_chapter_is_a_spare_of_the_volume() {
    let (_tree, library) = beside_its_volume("placement-beside");
    let conn = library.conn();
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("raw", "S - c001.cbz"),
        ],
        "the fixture: c001 in S's entry under raw"
    );
    let v01 = digest_of(&conn, "S v01.cbz");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S - c001.cbz"),
        ],
        "v01 shown with c001 its spare, and no entry"
    );
    assert_eq!(
        spares_found(&conn),
        [("S - c001.cbz".to_owned(), "name".to_owned(), None)]
    );
    assert_eq!(
        copy_chapters(&conn),
        [
            ("S v01.cbz".to_owned(), "member".to_owned(), Some(false)),
            ("S - c001.cbz".to_owned(), "spare".to_owned(), Some(true)),
        ]
    );
    let volumes: Vec<String> = crate::matches::participants(&conn, VERSION)
        .expect("lists the volumes")
        .into_iter()
        .map(|volume| volume.sha256)
        .collect();
    assert_eq!(volumes, [v01], "v01 still takes part as a volume");
    let chapters: Vec<String> = chapter_matches::chapters(&conn, VERSION)
        .expect("lists the chapters")
        .into_iter()
        .map(|chapter| chapter.rel_path)
        .collect();
    assert_eq!(
        chapters,
        ["S/S - c001.cbz"],
        "c001 still takes part as a chapter"
    );
}

/// v01 in two parts under `raw/S/`, and c001 beside them paired with the
/// first: the parts are one copy of v01, which shows, and c001 is a spare of
/// its first file, so neither edition mixes chapters into a volume's pages.
#[test]
fn under_the_parts_key_a_chapter_is_a_spare_of_the_parts() {
    let (_tree, library) = shelf(
        "placement-parts",
        &[
            "raw/S/S v01 part1.cbz",
            "raw/S/S v01 part2.cbz",
            "raw/S/S - c001.cbz",
        ],
    );
    let conn = library.conn();
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01 part1.cbz"),
            in_volume(1.0, "raw", "S v01 part2.cbz"),
            in_entry("raw", "S - c001.cbz"),
        ],
        "the fixture: v01's parts one edition, c001 in S's entry under raw"
    );
    paired(&conn, "S - c001.cbz", "S v01 part1.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01 part1.cbz"),
            in_volume(1.0, "raw", "S v01 part2.cbz"),
            spare_in_volume(1.0, "raw", "S - c001.cbz"),
        ]
    );
    assert_eq!(
        copy_chapters(&conn),
        [
            (
                "S v01 part1.cbz".to_owned(),
                "member".to_owned(),
                Some(false)
            ),
            (
                "S v01 part2.cbz".to_owned(),
                "member".to_owned(),
                Some(false)
            ),
            ("S - c001.cbz".to_owned(), "spare".to_owned(), Some(true)),
        ]
    );
}

/// v01 spelled two ways, linked by a stored pair: `b`'s copy, of more pages,
/// shows, with `a`'s its spare by that pair. c001, under `a`'s key and paired
/// with `a`'s copy, a spare, is a spare by name beside the shown copy with no
/// pair: the pair that brought the shown copy never scored a chapter's pages.
#[test]
fn a_chapter_beside_a_copy_a_pair_brought_is_a_name_spare() {
    use super::super::copy_sets::tests::{SPACED, UNDERSCORED, shelved, spelled, whole};
    let tree = crate::tests::tempdir("placement-brought");
    let host = spelled(tree.path(), "a", SPACED, 1, 3);
    let mover = spelled(tree.path(), "b", UNDERSCORED, 1, 4);
    let chapter = format!("{SPACED}/{SPACED} - c001.cbz");
    archives(tree.path(), &[&format!("a/{chapter}")], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = [
        shelved(&conn, tree.path(), "a", &["Manga"], None),
        shelved(&conn, tree.path(), "b", &["Manga"], None),
    ];
    derive::derive(&conn).expect("hashes them");
    let shown = whole(&conn, &roots[1], &mover);
    let pair = super::super::copy_sets::tests::paired(
        &conn,
        &whole(&conn, &roots[0], &host),
        &shown,
        0.97,
    );
    derive::derive(&conn).expect("links the set");
    let host_name = format!("{SPACED} v01.cbz");
    let chapter_name = format!("{SPACED} - c001.cbz");
    assert_eq!(
        (held(&conn), spares_found(&conn)),
        (
            vec![
                in_volume(1.0, "raw", &format!("{UNDERSCORED} v01.cbz")),
                spare_in_volume(1.0, "raw", &host_name),
                in_entry("raw", &chapter_name),
            ],
            vec![(host_name.clone(), "content".to_owned(), Some(pair))]
        ),
        "the fixture: b's copy shown, a's its spare by the pair, c001 in the entry"
    );
    paired(&conn, &chapter_name, &host_name, 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", &format!("{UNDERSCORED} v01.cbz")),
            spare_in_volume(1.0, "raw", &chapter_name),
            spare_in_volume(1.0, "raw", &host_name),
        ]
    );
    assert_eq!(
        spares_found(&conn),
        [
            (chapter_name, "name".to_owned(), None),
            (host_name, "content".to_owned(), Some(pair)),
        ]
    );
}

/// v01's work holds an edition of chapters alone under `fan`: c005, joined
/// to it by its name from a directory of a library matching by name. c001,
/// under `fan` too, joins that edition as one more member, in page order, as
/// the chapters under one key are one copy.
#[test]
fn a_chapter_joins_the_chapters_its_volume_holds_under_its_key() {
    let tree = crate::tests::tempdir("placement-chapters-only");
    archives(
        tree.path(),
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "en/S/S v01 c005.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "en", &["Plain"], Some("fan"));
    matching_off(&conn, "Plain");
    derive::derive(&conn).expect("derives");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S v01 c005.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ],
        "the fixture: c005 in v01's work under fan by its name, c001 in the entry"
    );
    let without = derive::derive(&conn).expect("derives with no chapter pair");
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    let with = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "fan", "S v01 c005.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(
        (with.merged, with.spares),
        (without.merged + 1, without.spares),
        "c001 merged into c005's edition, and no spare: merged, spares"
    );
}

/// Two chapters under `raw/S/` beside v01's own file are its spares: two
/// spares more than the same derive with no chapter pair, and one merge
/// fewer, as the entry's edition that merged them is gone and a copy of a
/// volume merges into none.
#[test]
fn chapters_filed_as_spares_count_as_spares_and_merge_nothing() {
    let (_tree, library) = shelf(
        "placement-spare-counts",
        &[
            "raw/S/S v01.cbz",
            "raw/S/S - c001.cbz",
            "raw/S/S - c002.cbz",
        ],
    );
    let conn = library.conn();
    let without = derive::derive(&conn).expect("derives with no chapter pair");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("raw", "S - c001.cbz"),
            in_entry("raw", "S - c002.cbz"),
        ],
        "the fixture: c001 and c002 one edition of S's entry under raw"
    );
    for chapter in ["S - c001.cbz", "S - c002.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 0.95);
    }

    let with = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S - c001.cbz"),
            spare_in_volume(1.0, "raw", "S - c002.cbz"),
        ]
    );
    assert_eq!(
        (with.merged, with.spares),
        (without.merged - 1, without.spares + 2),
        "merged, spares"
    );
}

/// Every column of volume `volume`'s edition `key`, as text.
fn edition_row(conn: &Connection, volume: f64, key: &str) -> Vec<String> {
    let mut stmt = conn
        .prepare(
            "SELECT e.* FROM edition e JOIN work w ON w.id = e.work_id
              WHERE w.volume = ?1 AND e.key = ?2",
        )
        .expect("prepares");
    let columns = stmt.column_count();
    stmt.query_row(rusqlite::params![volume, key], |r| {
        (0..columns)
            .map(|at| r.get_ref(at).map(|value| format!("{value:?}")))
            .collect()
    })
    .expect("reads the edition")
}

/// Two whole copies of v01 under `raw/S/`, `S v01.cbz` 1800 high and
/// `S v01 [scan].cbz` 1200, so Automatic shows the first; an admin's pick of
/// the second; and c001 under `raw/S/` too. Derived with no chapter pair,
/// whose report it answers.
fn beside_an_admins_pick(label: &str) -> (crate::tests::TempDir, Library, derive::DeriveReport) {
    let (tree, library) = shelf(
        label,
        &[
            "raw/S/S v01.cbz",
            "raw/S/S v01 [scan].cbz",
            "raw/S/S - c001.cbz",
        ],
    );
    let report = {
        let conn = library.conn();
        let (v01, scan) = (
            digest_named(&conn, "S v01.cbz"),
            digest_named(&conn, "S v01 [scan].cbz"),
        );
        for (digest, height) in [(&v01, 1800), (&scan, 1200)] {
            crate::copies::put_height(&conn, digest, Some(height)).expect("stores the height");
        }
        crate::copies::put_pick(&conn, &scan, None, std::slice::from_ref(&v01))
            .expect("picks the scan");
        let report = derive::derive(&conn).expect("derives the pick");
        assert_eq!(
            (
                held(&conn),
                crate::copies::automatic_of(&conn, work_of(&conn, 1.0)).expect("reads"),
                edition_shown_by(&conn, 1.0, "raw"),
            ),
            (
                vec![
                    in_volume(1.0, "raw", "S v01 [scan].cbz"),
                    spare_in_volume(1.0, "raw", "S v01.cbz"),
                    in_entry("raw", "S - c001.cbz"),
                ],
                [("raw".to_owned(), v01)].into(),
                Some("pick".to_owned()),
            ),
            "the fixture: the picked scan shows, Automatic names v01, c001 in the entry"
        );
        report
    };
    (tree, library, report)
}

/// The id of volume `volume`'s work.
pub(crate) fn work_of(conn: &Connection, volume: f64) -> i64 {
    conn.query_row("SELECT id FROM work WHERE volume = ?1", [volume], |r| {
        r.get(0)
    })
    .expect("the volume's work")
}

/// Why volume `volume`'s edition `key` shows its copy.
fn edition_shown_by(conn: &Connection, volume: f64, key: &str) -> Option<String> {
    conn.query_row(
        "SELECT e.shown_by FROM edition e JOIN work w ON w.id = e.work_id
          WHERE w.volume = ?1 AND e.key = ?2",
        rusqlite::params![volume, key],
        |r| r.get(0),
    )
    .expect("reads the edition")
}

/// c001 placed beside the scan an admin picked, under its key: the scan still
/// shows by the pick, Automatic still names v01, and c001 joins v01 among the
/// spares; the edition's row is as the derive with no chapter pair wrote it.
#[test]
fn a_chapter_placed_beside_an_admins_pick_keeps_the_pick_and_its_automatic() {
    let (_tree, library, _) = beside_an_admins_pick("placement-pick-kept");
    let conn = library.conn();
    let without = edition_row(&conn, 1.0, "raw");
    let v01 = digest_named(&conn, "S v01.cbz");
    paired(&conn, "S - c001.cbz", "S v01 [scan].cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01 [scan].cbz"),
            spare_in_volume(1.0, "raw", "S - c001.cbz"),
            spare_in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(
        crate::copies::automatic_of(&conn, work_of(&conn, 1.0)).expect("reads"),
        [("raw".to_owned(), v01)].into(),
        "Automatic names v01, not the picked scan"
    );
    assert_eq!(edition_shown_by(&conn, 1.0, "raw"), Some("pick".to_owned()));
    assert_eq!(
        edition_row(&conn, 1.0, "raw"),
        without,
        "every column as the derive with no chapter pair wrote it"
    );
}

/// One whole copy of v01, which an admin's pick names, and c001 placed beside
/// it by its pages: v01 shows by the pick with c001 its spare, and Automatic
/// names v01. The derive's own pick leaves an edition of one copy alone, so
/// placement's pick is the first to read the admin's pick. Beside two copies
/// ([`a_chapter_placed_beside_an_admins_pick_keeps_the_pick_and_its_automatic`])
/// the derive's pick has already named why the edition shows its copy and
/// which copy Automatic would show, and placement's pick names neither again,
/// so that test passes whether or not placement reads the picks.
#[test]
fn a_chapter_placed_beside_a_lone_picked_copy_shows_it_by_the_pick() {
    let (_tree, library) = shelf(
        "placement-lone-pick",
        &["raw/S/S v01.cbz", "raw/S/S - c001.cbz"],
    );
    let conn = library.conn();
    let v01 = digest_named(&conn, "S v01.cbz");
    crate::copies::put_pick(&conn, &v01, None, &[]).expect("picks v01");
    derive::derive(&conn).expect("derives the pick");
    assert_eq!(
        (
            held(&conn),
            edition_shown_by(&conn, 1.0, "raw"),
            crate::copies::automatic_of(&conn, work_of(&conn, 1.0)).expect("reads"),
        ),
        (
            vec![
                in_volume(1.0, "raw", "S v01.cbz"),
                in_entry("raw", "S - c001.cbz"),
            ],
            None,
            BTreeMap::new(),
        ),
        "the fixture: the derive's own pick names nothing for a lone copy"
    );
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S - c001.cbz"),
        ]
    );
    assert_eq!(edition_shown_by(&conn, 1.0, "raw"), Some("pick".to_owned()));
    assert_eq!(
        crate::copies::automatic_of(&conn, work_of(&conn, 1.0)).expect("reads"),
        [("raw".to_owned(), v01)].into(),
        "Automatic names v01"
    );
}

/// A placement counts the spare it files, c001, and none the pick counted:
/// one spare more than the same derive with no chapter pair, and as many
/// merges.
#[test]
fn placement_counts_only_the_spares_it_adds() {
    let (_tree, library, without) = beside_an_admins_pick("placement-pick-counts");
    let conn = library.conn();
    paired(&conn, "S - c001.cbz", "S v01 [scan].cbz", 0.95);

    let with = derive::derive(&conn).expect("derives");

    assert_eq!(
        (with.spares, with.merged),
        (without.spares + 1, without.merged),
        "spares, merged"
    );
}

/// c001 and c002 placed in v01 by their pages, c003, with no pair, left in
/// the entry: each placed chapter is counted once as placed and no longer as
/// in the entry.
#[test]
fn placement_counts_the_chapters_it_placed_and_those_it_left() {
    let (_tree, library) = shelf(
        "placement-counted",
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
            "fan/S/S - c003.cbz",
        ],
    );
    let conn = library.conn();
    for chapter in ["S - c001.cbz", "S - c002.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 0.95);
    }

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "fan", "S - c002.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c003.cbz"),
        ],
        "the fixture: c001 and c002 in v01, c003 in the entry"
    );
    assert_eq!(
        (
            report.chapters_by_pages,
            report.chapters_in_entries,
            report.chapters_by_name
        ),
        (2, 1, 0),
        "placed by their pages, left in the entry, joined by name"
    );
}

/// v01 of four pages under `raw/S/` and `chapters`, each of two pages,
/// under `fan/S/`, derived once, so the chapters are S's entry under `fan`.
fn read_in_parts(label: &str, chapters: &[&str]) -> (crate::tests::TempDir, Library) {
    let mut files = vec![("raw/S/S v01.cbz".to_owned(), 4)];
    files.extend(chapters.iter().map(|name| (format!("fan/S/{name}"), 2)));
    let files: Vec<(&str, usize)> = files
        .iter()
        .map(|(path, pages)| (path.as_str(), *pages))
        .collect();
    shelf_paged(label, &files)
}

/// Reader 1's place on `work`'s edition `key` at `slot`.
fn a_place(conn: &Connection, work: i64, key: &str, slot: u32) {
    put_progress(
        conn,
        work,
        1,
        &Progress {
            edition: key.to_owned(),
            slot,
        },
    )
    .expect("a reader's place");
}

/// Reader 1's place and a note of theirs on `work`'s edition `key` at
/// `slot`.
fn a_place_and_a_note(conn: &Connection, work: i64, key: &str, slot: u32) {
    a_place(conn, work, key, slot);
    a_note(conn, work, key, slot);
}

/// A note of reader 1's on `work`'s edition `key` at `slot`.
fn a_note(conn: &Connection, work: i64, key: &str, slot: u32) {
    put_notes(
        conn,
        work,
        1,
        &Notes {
            taiyaku_notes: NOTES_VERSION,
            work: "ignored".to_owned(),
            notes: vec![Note {
                text: None,
                id: "01JEXAMPLE0000000000000000".to_owned(),
                edition: key.to_owned(),
                slot,
                region: None,
                color: None,
                body: "a page of a loose chapter".to_owned(),
                created: "2026-12-13T09:00:00Z".to_owned(),
                updated: "2026-12-13T09:00:00Z".to_owned(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("a reader's note");
}

/// The work a stored row stands on.
fn work_id_of(row: &Stored) -> i64 {
    match column(row, "work_id") {
        Value::Integer(work) => *work,
        other => panic!("a work id: {other:?}"),
    }
}

/// A place and a note on c002's second page follow c002 into v01, onto its
/// `fan` edition at that page, each as it was but its work and slot, so its
/// anchor still names c002's page; nothing waits.
#[test]
fn a_place_in_a_chapter_placed_by_its_pages_follows_it_into_the_volume() {
    let (_tree, library) = read_in_parts("placement-follows", &["S - c001.cbz", "S - c002.cbz"]);
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    assert_eq!(
        page_at(&conn, entry, "fan", 3),
        Some(("S - c002.cbz".to_owned(), 1)),
        "the fixture: slot 3 is c002's second page"
    );
    a_place_and_a_note(&conn, entry, "fan", 3);
    let rows = (table(&conn, "progress"), table(&conn, "note"));
    paired(&conn, "S - c002.cbz", "S v01.cbz", 0.95);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c002.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ],
        "the fixture: c002 in v01 under fan, c001 in the entry"
    );
    let v01 = work_of(&conn, 1.0);
    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (
            vec![moved(&rows.0[0], v01, 1)],
            vec![moved(&rows.1[0], v01, 1)]
        ),
        "each row on v01's fan at slot 1, as it was but its work and slot"
    );
    let page = Some(("S - c002.cbz".to_owned(), 1));
    assert_eq!(
        readers_rows(&conn),
        [("note", v01, page.clone()), ("progress", v01, page)],
        "slot 1 of v01's fan is c002's second page"
    );
    assert_eq!(
        (
            report.moved_positions,
            report.moved_notes,
            report.waiting_rows,
            report.read_through
        ),
        (1, 1, 0, 0),
        "moved positions, moved notes, waiting rows, read through"
    );
}

/// A place on c003's second page lay past c001 and c002, so v01, which their
/// pages place them in, is read under `fan` to its last page, c002's second,
/// when the place was, and the place stays on c003 in the entry. A place on
/// c001's first page follows c001 into v01 and marks nothing read.
#[test]
fn a_position_past_placed_chapters_counts_the_volume_read() {
    for (slot, past) in [(5, true), (0, false)] {
        let (_tree, library) = read_in_parts(
            "placement-read-past",
            &["S - c001.cbz", "S - c002.cbz", "S - c003.cbz"],
        );
        let conn = library.conn();
        let entry = entry_id(&conn, "S");
        let page = if past {
            ("S - c003.cbz".to_owned(), 1)
        } else {
            ("S - c001.cbz".to_owned(), 0)
        };
        assert_eq!(
            page_at(&conn, entry, "fan", slot.into()),
            Some(page),
            "the fixture: slot {slot}'s page"
        );
        a_place(&conn, entry, "fan", slot);
        let place = table(&conn, "progress");
        for chapter in ["S - c001.cbz", "S - c002.cbz"] {
            paired(&conn, chapter, "S v01.cbz", 0.95);
        }

        let report = derive::derive(&conn).expect("derives");

        let v01 = work_of(&conn, 1.0);
        assert_eq!(
            entry_of(&conn, "S"),
            ["S - c003.cbz"],
            "the fixture: c001 and c002 left the entry"
        );
        let expected = if past {
            let Value::Text(updated) = column(&place[0], "updated") else {
                panic!("the place's time");
            };
            let end = MemberPage {
                sha256: digest_of(&conn, "S - c002.cbz"),
                nth: 0,
                page: 1,
                half: None,
            };
            let mut expected = vec![
                place[0].clone(),
                a_mark(
                    1,
                    v01,
                    "fan",
                    3,
                    &end,
                    updated,
                    &crate::test_support::save_id(&conn, 1, v01, "fan").expect("an id"),
                ),
            ];
            expected.sort_by_key(work_id_of);
            expected
        } else {
            vec![moved(&place[0], v01, 0)]
        };
        assert_eq!(
            (table(&conn, "progress"), report.read_through),
            (expected, usize::from(past)),
            "the place at slot {slot}: the progress rows, volumes read through"
        );
    }
}

/// Every row of `table`, each column's stored value, sorted, so two reads
/// compare whatever order SQLite returns the rows in.
fn every_row(conn: &Connection, table: &str) -> Vec<String> {
    let mut statement = conn
        .prepare(&format!("SELECT * FROM {table}"))
        .expect("prepares the read");
    let columns = statement.column_count();
    let mut rows: Vec<String> = statement
        .query_map([], |r| {
            (0..columns)
                .map(|at| r.get::<_, Value>(at))
                .collect::<rusqlite::Result<Vec<Value>>>()
                .map(|row| format!("{row:?}"))
        })
        .expect("reads the rows")
        .collect::<rusqlite::Result<_>>()
        .expect("each row");
    rows.sort();
    rows
}

/// The works', the editions', their files' and the readers' rows, table by
/// table.
fn works_and_readers(conn: &Connection) -> Vec<(&'static str, Vec<String>)> {
    ["work", "edition", "member", "spare", "progress", "note"]
        .into_iter()
        .map(|name| (name, every_row(conn, name)))
        .collect()
}

/// Read as `chapter_tests::a_second_derive_writes_nothing` reads a quiet
/// pass: once a derive has placed c001 in v01's `fan` edition and c002 as
/// v01's `raw` spare, and carried a place and a note with c001, a second
/// commits nothing, every row of the works and the readers stands as it was,
/// and it counts the same placement as the first.
#[test]
fn a_second_derive_after_a_placement_writes_nothing() {
    let (_tree, library) = shelf_paged(
        "placement-quiet",
        &[
            ("raw/S/S v01.cbz", 4),
            ("raw/S/S - c002.cbz", 2),
            ("fan/S/S - c001.cbz", 2),
            ("fan/S/S - c003.cbz", 2),
        ],
    );
    let mut conn = library.conn();
    let entry = entry_id(&conn, "S");
    a_place_and_a_note(&conn, entry, "fan", 1);
    for chapter in ["S - c001.cbz", "S - c002.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 0.95);
    }
    let first = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(
        (
            held(&conn),
            readers_rows(&conn),
            first.chapters_by_pages,
            first.chapters_in_entries
        ),
        (
            vec![
                in_volume(1.0, "fan", "S - c001.cbz"),
                in_volume(1.0, "raw", "S v01.cbz"),
                spare_in_volume(1.0, "raw", "S - c002.cbz"),
                in_entry("fan", "S - c003.cbz"),
            ],
            vec![
                ("note", v01, Some(("S - c001.cbz".to_owned(), 1))),
                ("progress", v01, Some(("S - c001.cbz".to_owned(), 1))),
            ],
            2,
            1
        ),
        "the fixture: c001 a member and c002 a spare of v01, the rows on c001 there"
    );
    let rows = works_and_readers(&conn);
    let changes = conn.total_changes();

    let (commits, second) = commits_during(&mut conn, derive::derive);
    let second = second.expect("derives again");

    assert_eq!(commits, 0, "{second:?}");
    assert_eq!(works_and_readers(&conn), rows, "every row as it stood");
    assert_eq!(conn.total_changes(), changes, "and no row changed");
    assert_eq!(
        (second.chapters_by_pages, second.chapters_in_entries),
        (first.chapters_by_pages, first.chapters_in_entries),
        "placed by their pages, left in the entry"
    );
}

/// Every table's rows, by name.
fn every_table(conn: &Connection) -> Vec<(String, Vec<String>)> {
    let names: Vec<String> = conn
        .prepare("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("lists the tables");
    names
        .into_iter()
        .map(|name| {
            let rows = every_row(conn, &name);
            (name, rows)
        })
        .collect()
}

/// A rule preview naming S, the series the chapters are in, with c001's and
/// c002's pairs to v01 stored since the last derive: it shows both chapters in
/// v01's work, and the derive it runs counts them placed by their pages;
/// every table stands after it as before. `preview_with_rows` hands back no
/// derive report, so the count is read from the derive it runs,
/// `derive_with` under `Documents::Skip`, in a transaction rolled back as
/// its own is.
#[test]
fn the_rule_preview_shows_a_placement_without_keeping_it() {
    let (_tree, library) = shelf(
        "placement-preview",
        &[
            "raw/S/S v01.cbz",
            "fan/S/S - c001.cbz",
            "fan/S/S - c002.cbz",
        ],
    );
    let conn = library.conn();
    for chapter in ["S - c001.cbz", "S - c002.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 0.95);
    }
    let slug_of = |sql: &str| -> String {
        conn.query_row(sql, [], |r| r.get(0))
            .expect("the work's slug")
    };
    let (entry, v01) = (
        slug_of("SELECT slug FROM work WHERE chapter_entry = 1"),
        slug_of("SELECT slug FROM work WHERE volume = 1"),
    );
    let tables = every_table(&conn);
    let mut proposed = crate::rules::read(&conn).expect("reads the rules").0;
    let added = proposed.len();
    proposed.push(crate::rules::Rule {
        id: 0,
        ordinal: 500,
        enabled: true,
        root_id: None,
        kind: crate::rules::RuleKind::Regex,
        pattern: "^S/".to_owned(),
        match_on: crate::rules::MatchOn::Path,
        set_edition_key: None,
        set_kind: None,
        set_language: None,
        set_series: Some("S".to_owned()),
        note: None,
    });

    let (_impact, rows) =
        crate::preview::preview_with_rows(&conn, &proposed, Some(added), 200).expect("previews");
    let report = {
        let tx = conn.unchecked_transaction().expect("begins");
        crate::rules::replace_all(&tx, &proposed).expect("writes the rules");
        let report =
            derive::derive_with(&tx, derive::Documents::Skip).expect("derives as the preview");
        tx.rollback().expect("rolls back");
        report
    };

    let shown: Vec<(String, Option<String>, Option<String>)> = rows
        .rows
        .iter()
        .filter(|row| row.before.is_some() || row.after.is_some())
        .map(|row| {
            (
                row.rel_path.clone(),
                row.before.as_ref().map(|placed| placed.work.clone()),
                row.after.as_ref().map(|placed| placed.work.clone()),
            )
        })
        .collect();
    assert_eq!(
        shown,
        [
            (
                "S/S - c001.cbz".to_owned(),
                Some(entry.clone()),
                Some(v01.clone())
            ),
            ("S/S - c002.cbz".to_owned(), Some(entry), Some(v01.clone())),
            ("S/S v01.cbz".to_owned(), Some(v01.clone()), Some(v01)),
        ],
        "each file's work before the preview and in it, `fan`'s files first"
    );
    assert_eq!(
        (report.chapters_by_pages, report.chapters_in_entries),
        (2, 0),
        "placed by their pages, left in the entry"
    );
    assert_eq!(every_table(&conn), tables, "nothing of the preview is kept");
}

/// A spare's file name, how it was found, its pair, its ordinal, its pages
/// before it in its copy and its copy's chapter reading.
type SpareColumns = (String, String, Option<i64>, i64, i64, Option<bool>);

/// Every spare's [`SpareColumns`], by ordinal and path.
fn spare_columns(conn: &Connection) -> Vec<SpareColumns> {
    conn.prepare(
        "SELECT path, how, pair_id, ordinal, pages_before, copy_chapter FROM spare
          ORDER BY ordinal, path",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| {
            Ok((
                super::super::chapter_tests::file_name(&r.get::<_, String>(0)?),
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
            ))
        })?
        .collect()
    })
    .expect("reads the spares")
}

/// Chapters under `raw/S/`, v01's own key, which their pairs file as v01's
/// `raw` spares, each written as a chapter filed beside its volume by name
/// is: by name, with no pair, its copy's pages before it counted. A reader's
/// place and note on them go with them onto the page of v01's file each opens
/// on, and nothing waits.
///
/// Where c001 keeps the entry standing, `reading::follow_chapters` carries the
/// rows, each past the pages of the spares before its own; where c001 was all
/// the entry held, the entry folds onto v01 with them.
#[test]
fn a_place_in_a_chapter_filed_as_its_volumes_spare_follows_it_onto_the_volume() {
    for entry_stands in [true, false] {
        let chapters: &[&str] = if entry_stands {
            &["S - c001.cbz", "S - c002.cbz", "S - c003.cbz"]
        } else {
            &["S - c001.cbz"]
        };
        let placed = if entry_stands {
            &chapters[1..]
        } else {
            chapters
        };
        let mut files = vec![("raw/S/S v01.cbz".to_owned(), 6)];
        files.extend(chapters.iter().map(|name| (format!("raw/S/{name}"), 3)));
        let files: Vec<(&str, usize)> = files
            .iter()
            .map(|(path, pages)| (path.as_str(), *pages))
            .collect();
        let (_tree, library) = shelf_paged("placement-spare-follows", &files);
        let conn = library.conn();
        let entry = entry_id(&conn, "S");
        // Each row's slot in the entry, the chapter whose second page it
        // names, and the slot it lands at on v01.
        let (place, note) = if entry_stands {
            ((4, "S - c002.cbz", 1), (7, "S - c003.cbz", 4))
        } else {
            ((1, "S - c001.cbz", 1), (1, "S - c001.cbz", 1))
        };
        for (slot, name, _) in [place, note] {
            assert_eq!(
                page_at(&conn, entry, "raw", slot.into()),
                Some((name.to_owned(), 1)),
                "the fixture: entry slot {slot} is {name}'s second page"
            );
        }
        a_place(&conn, entry, "raw", place.0);
        a_note(&conn, entry, "raw", note.0);
        let rows = (table(&conn, "progress"), table(&conn, "note"));
        for name in placed {
            paired(&conn, name, "S v01.cbz", 0.95);
        }

        let report = derive::derive(&conn).expect("derives");

        let mut files = vec![in_volume(1.0, "raw", "S v01.cbz")];
        files.extend(placed.iter().map(|name| spare_in_volume(1.0, "raw", name)));
        if entry_stands {
            files.push(in_entry("raw", "S - c001.cbz"));
        }
        assert_eq!(
            held(&conn),
            files,
            "the entry stands: {entry_stands}; the fixture: the paired chapters are v01's raw \
             spares"
        );
        assert_eq!(
            spare_columns(&conn),
            placed
                .iter()
                .zip(0_i64..)
                .map(|(name, at)| (
                    (*name).to_owned(),
                    "name".to_owned(),
                    None,
                    at,
                    3 * at,
                    Some(true)
                ))
                .collect::<Vec<_>>(),
            "the entry stands: {entry_stands}; each spare by name, with no pair, the pages of its \
             copy before it, in a copy of chapters"
        );
        let v01 = work_of(&conn, 1.0);
        assert_eq!(
            (table(&conn, "progress"), table(&conn, "note")),
            (
                vec![moved(&rows.0[0], v01, place.2)],
                vec![moved(&rows.1[0], v01, note.2)]
            ),
            "the entry stands: {entry_stands}; each row on v01's raw, as it was but its work and \
             slot"
        );
        assert_eq!(
            readers_rows(&conn),
            [
                ("note", v01, Some(("S v01.cbz".to_owned(), note.2))),
                ("progress", v01, Some(("S v01.cbz".to_owned(), place.2)))
            ],
            "the entry stands: {entry_stands}; each slot names v01's own page"
        );
        assert_eq!(
            (
                report.moved_positions,
                report.moved_notes,
                report.waiting_rows,
                report.emptied_works
            ),
            (1, 1, 0, usize::from(!entry_stands)),
            "the entry stands: {entry_stands}; moved positions, moved notes, waiting rows, \
             works folded away"
        );
    }
}

/// Whole pages `start` to `end`.
fn whole_pages(start: u32, end: u32) -> SlotSpan {
    SlotSpan {
        start: Slot {
            page: start,
            half: None,
        },
        end: Slot {
            page: end,
            half: None,
        },
    }
}

/// A solver run pairing the from side's pages `from` with the to side's `to`.
fn paired_run(from: (u32, u32), to: (u32, u32)) -> RunEntry {
    RunEntry {
        a: whole_pages(from.0, from.1),
        b: Some(whole_pages(to.0, to.1)),
        margin: None,
        by: None,
        note: None,
    }
}

/// A solver run for an unpaired stretch of the from side.
fn unpaired_run(from: (u32, u32)) -> RunEntry {
    RunEntry {
        a: whole_pages(from.0, from.1),
        b: None,
        margin: None,
        by: None,
        note: None,
    }
}

/// A work's alignments, as `project::sidecar` reads them back.
pub(crate) fn alignments_of(conn: &Connection, work: i64) -> Vec<Alignment> {
    project::sidecar(conn, work)
        .unwrap_or_else(|e| panic!("projects work {work}: {e}"))
        .alignments
}

/// Every row of `table` ordered by `id`, every column as stored, so ids and
/// values alike must match byte-for-byte.
fn raw_table(conn: &Connection, table: &str) -> Vec<Vec<Value>> {
    let mut stmt = conn
        .prepare(&format!("SELECT * FROM {table} ORDER BY id"))
        .expect("prepares raw table read");
    let cols = stmt.column_count();
    stmt.query_map([], |row| {
        (0..cols)
            .map(|i| row.get::<_, Value>(i))
            .collect::<rusqlite::Result<Vec<Value>>>()
    })
    .expect("queries raw table")
    .collect::<rusqlite::Result<Vec<_>>>()
    .expect("collects raw table")
}

/// One volume of 14 pages under `raw` and two 3-page chapters under `fan`,
/// paired at 0.95 to pages 4-6 and 9-11 of the volume, derived once.
fn aligned_two_chapters(label: &str) -> (crate::tests::TempDir, Library, derive::DeriveReport) {
    let (tree, library) = shelf_paged(
        label,
        &[
            ("raw/S/S v01.cbz", 14),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002.cbz", 3),
        ],
    );
    let report = {
        let conn = library.conn();
        volume_pair_runs(
            &conn,
            "S - c001.cbz",
            "S v01.cbz",
            0.95,
            &[((0, 2), (4, 6))],
            (3, 14),
        );
        volume_pair_runs(
            &conn,
            "S - c002.cbz",
            "S v01.cbz",
            0.95,
            &[((0, 2), (9, 11))],
            (3, 14),
        );
        derive::derive(&conn).expect("derives")
    };
    (tree, library, report)
}

#[test]
fn placed_chapters_align_with_their_volumes_hub_page_for_page() {
    let (_tree, library, report) = aligned_two_chapters("placement-align-hub");
    let conn = library.conn();

    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    let v01 = work_of(&conn, 1.0);
    let aligned = alignments_of(&conn, v01);
    assert_eq!(
        aligned
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 8)),
                paired_run((9, 11), (3, 5)),
                unpaired_run((12, 13)),
            ]
            .as_slice()
        )],
        "one solver alignment from raw to fan with each chapter's offset applied"
    );
    assert_eq!(report.unwritten_alignments, 0, "no unwritten alignment");
}

#[test]
fn a_persons_alignment_keeps_the_solvers_out() {
    let (_tree, library, _) = aligned_two_chapters("placement-align-hand");
    let conn = library.conn();
    let v01 = work_of(&conn, 1.0);
    let mut doc = project::sidecar(&conn, v01).expect("projects");
    assert_eq!(
        doc.alignments
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by))
            .collect::<Vec<_>>(),
        [("raw", "fan", Source::Solver)],
        "the fixture: the solver's alignment stands before the person's"
    );
    doc.alignments = vec![Alignment {
        from: "raw".to_owned(),
        to: "fan".to_owned(),
        by: Source::Hand,
        solver: None,
        quality: None,
        runs: vec![
            RunEntry {
                by: Some(Source::Hand),
                ..paired_run((0, 2), (0, 2))
            },
            unpaired_run((3, 13)),
        ],
    }];
    put_alignments(&conn, v01, &doc).expect("stores the person's alignment");
    let before = (raw_table(&conn, "alignment"), raw_table(&conn, "run"));

    derive::derive(&conn).expect("derives again");

    assert_eq!(
        (raw_table(&conn, "alignment"), raw_table(&conn, "run")),
        before,
        "only the person's alignment, unchanged, with no solver alignment beside it"
    );
    assert_eq!(
        alignments_of(&conn, v01),
        doc.alignments,
        "the person's runs unchanged"
    );
}

#[test]
fn a_second_derive_writes_the_same_alignment() {
    let (_tree, library, _) = aligned_two_chapters("placement-align-idempotent");
    let mut conn = library.conn();
    let before = (raw_table(&conn, "alignment"), raw_table(&conn, "run"));
    assert_eq!(before.0.len(), 1, "the fixture: one alignment row");
    assert_eq!(before.1.len(), 5, "the fixture: five run rows");
    let changes = conn.total_changes();

    let (commits, report) = commits_during(&mut conn, derive::derive);
    report.expect("derives again");

    assert_eq!(
        (raw_table(&conn, "alignment"), raw_table(&conn, "run")),
        before,
        "every alignment and run row byte-identical, ids included"
    );
    assert_eq!(commits, 0, "no write transaction committed");
    assert_eq!(conn.total_changes(), changes, "no row changed");
}

/// [`shelf`], each file written with real PNG page dimensions so the scan
/// detects its spreads.
fn shelf_sized(label: &str, files: &[(&str, &[(u32, u32)])]) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    for (idx, (file, sizes)) in files.iter().enumerate() {
        write_sized(
            &tree.path().join(file),
            sizes,
            u32::try_from(idx * 100).expect("small fixture"),
        );
    }
    walked(tree)
}

#[test]
fn placed_chapter_alignment_cuts_at_a_one_sided_spread_and_stays_quiet_on_rederive() {
    let (_tree, library) = shelf_sized(
        "placement-align-one-sided-spread",
        &[
            (
                "raw/S/S v01.cbz",
                &[
                    SINGLE, SINGLE, SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE, SINGLE,
                ],
            ),
            ("fan/S/S - c001.cbz", &[SINGLE, SINGLE, SINGLE, SINGLE]),
        ],
    );
    let mut conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 3), (4, 7))],
        (4, 10),
    );
    let report = derive::derive(&conn).expect("derives");
    assert_eq!(report.unwritten_alignments, 0, "no unwritten alignment");

    let v01 = work_of(&conn, 1.0);
    let doc = project::sidecar(&conn, v01).expect("projects");
    assert_eq!(doc.editions["raw"].spreads, vec![5]);
    assert_eq!(doc.editions["fan"].spreads, Vec::<u32>::new());
    assert_eq!(doc.alignments.len(), 1);
    let alignment = &doc.alignments[0];
    assert!(
        doc.runs_of(alignment).is_ok(),
        "chapter alignment reads: {:?}",
        doc.runs_of(alignment)
    );
    assert_eq!(
        (
            alignment.from.as_str(),
            alignment.to.as_str(),
            alignment.by,
            alignment.runs.as_slice()
        ),
        (
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 4), (0, 0)),
                unpaired_run((5, 5)),
                paired_run((6, 7), (2, 3)),
                unpaired_run((8, 9)),
            ]
            .as_slice()
        ),
        "spread page 5 on raw is left unpaired while surrounding pages stay paired"
    );
    assert!(alignment.quality.is_some(), "quality is recorded");
    assert_eq!(
        alignment.quality,
        doc.quality_of(&alignment.from, &alignment.to),
        "stored quality agrees with Sidecar::quality_of"
    );

    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("second derive");
    assert_eq!(commits, 0, "second derive commits nothing");
    assert_eq!(conn.total_changes(), changes, "second derive writes no row");
}

#[test]
fn placed_chapter_alignment_with_a_shared_spread_takes_a_late_spread_in_the_next_chapter() {
    let tree = crate::tests::tempdir("placement-align-shared-and-late-spread");
    write_sized(
        &tree.path().join("raw/S/S v01.cbz"),
        &[
            SINGLE, SINGLE, SINGLE, SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE, SINGLE,
            SINGLE,
        ],
        0,
    );
    write_sized(
        &tree.path().join("fan/S/S - c001.cbz"),
        &[SINGLE, SINGLE, DOUBLE],
        100,
    );
    write_sized(
        &tree.path().join("fan/S/S - c002.cbz"),
        &[SINGLE, DOUBLE, SINGLE],
        200,
    );
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    let late_layout: String = conn
        .query_row(
            "SELECT layout FROM scan_entry WHERE rel_path = 'S/S - c002.cbz'",
            [],
            |r| r.get(0),
        )
        .expect("chapter 2 layout scanned");
    conn.execute(
        "UPDATE scan_entry SET layout = NULL WHERE rel_path = 'S/S - c002.cbz'",
        [],
    )
    .expect("clears chapter 2 layout before first derive");
    derive::derive(&conn).expect("initial derive");

    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 12),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (8, 10))],
        (3, 12),
    );
    derive::derive(&conn).expect("places chapters");

    let v01 = work_of(&conn, 1.0);
    let before = project::sidecar(&conn, v01).expect("projects before late spread");
    assert_eq!(before.editions["raw"].spreads, vec![6]);
    assert_eq!(before.editions["fan"].spreads, vec![2]);
    assert_eq!(before.alignments.len(), 1);
    assert!(before.runs_of(&before.alignments[0]).is_ok());
    assert_eq!(
        (
            before.alignments[0].runs[1].a.end.half,
            before.alignments[0].runs[1].b.expect("paired").end.half,
        ),
        (Some(Half::Left), Some(Half::Left)),
        "fixture: chapter 1 ends on a shared spread with end.half = Some(Left)"
    );

    conn.execute(
        "UPDATE scan_entry SET layout = ?1 WHERE rel_path = 'S/S - c002.cbz'",
        [&late_layout],
    )
    .expect("restores chapter 2 layout");
    derive::derive(&conn).expect("derives late spread");

    let after = project::sidecar(&conn, v01).expect("projects after late spread");
    assert_eq!(
        after.editions["fan"].spreads,
        vec![2, 4],
        "late spread in chapter 2 lands cleanly"
    );
    assert_eq!(after.alignments.len(), 1);
    let alignment = &after.alignments[0];
    assert!(
        after.runs_of(alignment).is_ok(),
        "alignment stays readable: {:?}",
        after.runs_of(alignment)
    );
    assert_eq!(
        alignment.runs[1],
        RunEntry {
            a: SlotSpan {
                start: Slot {
                    page: 4,
                    half: None
                },
                end: Slot {
                    page: 6,
                    half: Some(Half::Left)
                },
            },
            b: Some(SlotSpan {
                start: Slot {
                    page: 0,
                    half: None
                },
                end: Slot {
                    page: 2,
                    half: Some(Half::Left)
                },
            }),
            margin: None,
            by: None,
            note: None,
        },
        "chapter 1 shared spread stays paired"
    );
    assert_eq!(
        &alignment.runs[3..6],
        &[
            paired_run((8, 8), (3, 3)),
            unpaired_run((9, 9)),
            paired_run((10, 10), (5, 5)),
        ],
        "chapter 2 run cuts around its late spread"
    );
    assert_eq!(
        alignment.quality,
        after.quality_of(&alignment.from, &alignment.to)
    );

    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("rederive after late spread");
    assert_eq!(commits, 0, "rederive commits nothing");
    assert_eq!(conn.total_changes(), changes, "rederive writes no row");
}

#[test]
fn chapters_filed_as_their_volumes_spares_align_nothing() {
    let (_tree, library) = shelf_paged(
        "placement-align-spares",
        &[
            ("raw/S/S v01.cbz", 14),
            ("raw/S/S - c001.cbz", 3),
            ("raw/S/S - c002.cbz", 3),
        ],
    );
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (9, 11))],
        (3, 14),
    );

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S - c001.cbz"),
            spare_in_volume(1.0, "raw", "S - c002.cbz"),
        ],
        "the fixture: both chapters are v01's spares"
    );
    assert_eq!(
        alignments_of(&conn, work_of(&conn, 1.0)),
        Vec::new(),
        "no alignment on v01's work"
    );
    assert_eq!(
        report.unwritten_alignments, 0,
        "a spare is not counted unwritten"
    );
}

#[test]
fn a_chapter_copy_shown_anew_is_aligned_again_not_dropped() {
    let (_tree, library) = shelf_paged(
        "placement-align-copy-swap",
        &[
            ("raw/S/S v01.cbz", 14),
            ("fan/S/S - c005 [GroupA].cbz", 3),
            ("fan/S/S - c005 [GroupB].cbz", 3),
        ],
    );
    let conn = library.conn();
    let group_a = digest_named(&conn, "S - c005 [GroupA].cbz");
    let group_b = digest_named(&conn, "S - c005 [GroupB].cbz");
    crate::copies::put_height(&conn, &group_a, Some(1800)).expect("stores GroupA's height");
    crate::copies::put_height(&conn, &group_b, Some(1600)).expect("stores GroupB's height");
    volume_pair_runs(
        &conn,
        "S - c005 [GroupA].cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c005 [GroupB].cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (5, 7))],
        (3, 14),
    );
    copy_pair(
        &conn,
        "S - c005 [GroupA].cbz",
        "S - c005 [GroupB].cbz",
        0.8,
        10,
        10,
    );

    let first = derive::derive(&conn).expect("first derive");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c005 [GroupA].cbz"),
            spare_in_volume(1.0, "fan", "S - c005 [GroupB].cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "the fixture: GroupA shown, GroupB its spare"
    );
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "the fixture: aligned to GroupA's run"
    );
    assert_eq!(
        (first.dropped_alignments, first.unwritten_alignments),
        (0, 0),
        "the fixture: nothing dropped or unwritten"
    );

    crate::copies::put_height(&conn, &group_a, Some(1600)).expect("swaps GroupA's height");
    crate::copies::put_height(&conn, &group_b, Some(1800)).expect("swaps GroupB's height");

    let second = derive::derive(&conn).expect("second derive");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c005 [GroupB].cbz"),
            spare_in_volume(1.0, "fan", "S - c005 [GroupA].cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "GroupB shown, GroupA its spare"
    );
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 4)),
                paired_run((5, 7), (0, 2)),
                unpaired_run((8, 13)),
            ]
            .as_slice()
        )],
        "aligned anew to GroupB's run"
    );
    assert_eq!(
        (second.dropped_alignments, second.unwritten_alignments),
        (0, 0),
        "re-aligned in place without counting a drop or an unwritten alignment"
    );
}

/// A pair of `kind` from the chapter file `chapter` to the file `other`, with
/// `runs` (`chapter`'s pages to `other`'s), the page counts given and `floor`,
/// stored with `chapter`'s lookup at [`VERSION`] and, for two chapters,
/// `other`'s marked.
/// The store turns a `same_number` pair to name the smaller digest first.
pub(crate) fn pair_with_runs(
    conn: &Connection,
    kind: Kind,
    (chapter, other): (&str, &str),
    runs: &[(PageSpan, PageSpan)],
    (chapter_pages, other_pages): (u32, u32),
    floor: Option<f32>,
) {
    let (chapter, other) = (digest_named(conn, chapter), digest_named(conn, other));
    let volume = kind == Kind::Volume;
    let volumes: Vec<&str> = if volume {
        vec![other.as_str()]
    } else {
        Vec::new()
    };
    chapter_matches::store(
        conn,
        &chapter,
        &[NewChapterPair {
            kind,
            chapter: chapter.clone(),
            other: other.clone(),
            c: if volume { 0.95 } else { 0.8 },
            long_paired: 10,
            span: 10,
            chapter_slots: 10,
            other_slots: if volume { 30 } else { 10 },
            chapter_pages,
            other_pages,
            floor,
            runs: runs
                .iter()
                .map(|&((cs, ce), (os, oe))| (PageRange::new(cs, ce), PageRange::new(os, oe)))
                .collect(),
            volume_pages: None,
        }],
        &volumes,
        &mark(VERSION),
    )
    .expect("stores the pair with runs");
    if !volume {
        chapter_matches::store(conn, &other, &[], &[], &mark(VERSION))
            .expect("marks the other copy");
    }
}

/// The page of `alignment`'s from side each of the first `pages` pages of its
/// to side reads on, `None` for a page on no paired run.
pub(crate) fn from_page_of_each(alignment: &Alignment, pages: u32) -> Vec<Option<u32>> {
    let mut on = vec![None; usize::try_from(pages).expect("a fixture's pages")];
    for run in &alignment.runs {
        if let Some(to) = run.b {
            for k in 0..=(to.end.page - to.start.page) {
                if let Some(page) = on.get_mut(usize::try_from(to.start.page + k).expect("a page"))
                {
                    *page = Some(run.a.start.page + k);
                }
            }
        }
    }
    on
}

/// The anchor's runs onto v01 in [`a_follower_shown_beside_its_anchor`]: its
/// pages 0-1 on v01's 5-6 and 2-4 on 8-10, v01's page 7 being one the chapter
/// does not print.
pub(crate) const ANCHOR_RUNS: &[(PageSpan, PageSpan)] = &[((0, 1), (5, 6)), ((2, 4), (8, 10))];

/// The copy pair's runs there: the follower's pages 1-3 on the anchor's 0-2.
pub(crate) const COPY_RUNS: &[(PageSpan, PageSpan)] = &[((1, 3), (0, 2))];

/// v01 of 14 pages under `raw`, c004 of 3 under `fan`, unpaired, and two
/// 5-page copies of c005 under `fan`: the anchor, its pair onto v01 at floor
/// 0.6, and the taller follower, which the pick shows, its copy pair to the
/// anchor at floor 0.5 numbering their pages as `copy_pages` gives. The
/// follower's digest is the smaller when `follower_first`, so the store keeps
/// the copy pair's runs as given, else they are stored turned round. Answers
/// the follower's name, then the anchor's; not derived since the pairs.
fn a_follower_shown_beside_its_anchor(
    label: &str,
    follower_first: bool,
    (copy_runs, copy_pages): (&[(PageSpan, PageSpan)], (u32, u32)),
    anchor_runs: &[(PageSpan, PageSpan)],
) -> (crate::tests::TempDir, Library, &'static str, &'static str) {
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    archives(tree.path(), &["fan/S/S - c004.cbz"], 3);
    for (name, bytes) in [(GROUP_A, "copy C"), (GROUP_B, "copy B")] {
        write_archive_labelled(&tree.path().join("fan/S").join(name), 5, "jpg", bytes);
    }
    let (tree, library) = walked(tree);
    let (follower, anchor) = {
        let conn = library.conn();
        let a_first = digest_named(&conn, GROUP_A) < digest_named(&conn, GROUP_B);
        let (follower, anchor) = if a_first == follower_first {
            (GROUP_A, GROUP_B)
        } else {
            (GROUP_B, GROUP_A)
        };
        for (name, height) in [(follower, 1800), (anchor, 1600)] {
            crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
                .expect("stores the height");
        }
        pair_with_runs(
            &conn,
            Kind::Volume,
            (anchor, "S v01.cbz"),
            anchor_runs,
            (5, 14),
            Some(0.6),
        );
        pair_with_runs(
            &conn,
            Kind::SameNumber,
            (follower, anchor),
            copy_runs,
            copy_pages,
            Some(0.5),
        );
        let stored_first: String = conn
            .query_row(
                "SELECT chapter FROM chapter_match WHERE kind = 'same_number'",
                [],
                |r| r.get(0),
            )
            .expect("the copy pair");
        assert_eq!(
            stored_first == digest_named(&conn, follower),
            follower_first,
            "the fixture: the stored copy pair names the follower first"
        );
        (follower, anchor)
    };
    (tree, library, follower, anchor)
}

/// O910: a copy follower the pick shows in v01's chapter edition, its anchor
/// its spare there, pairs each page through the copy pair onto the page the
/// anchor's own pair puts the anchor's on, whichever side of the stored copy
/// pair names it, at the lower of the two pairs' floors. A follower page its
/// anchored copy lacks reads on no run, though the volume pages either side of
/// it are consecutive.
#[test]
fn a_follower_shown_in_its_volume_aligns_through_its_anchored_copy() {
    for follower_first in [true, false] {
        let (_tree, library, follower, anchor) = a_follower_shown_beside_its_anchor(
            &format!("placement-align-follower-{follower_first}"),
            follower_first,
            (COPY_RUNS, (5, 5)),
            ANCHOR_RUNS,
        );
        let conn = library.conn();

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", follower),
                spare_in_volume(1.0, "fan", anchor),
                in_volume(1.0, "raw", "S v01.cbz"),
                in_entry("fan", C004),
            ],
            "the fixture: the follower shown in v01's fan, its anchor its spare"
        );
        assert_eq!(hub_of(&conn, 1.0), "raw", "the fixture: v01's hub is raw");
        let aligned = alignments_of(&conn, work_of(&conn, 1.0));
        assert_eq!(
            aligned
                .iter()
                .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
                .collect::<Vec<_>>(),
            [(
                "raw",
                "fan",
                Source::Solver,
                [
                    unpaired_run((0, 4)),
                    paired_run((5, 6), (1, 2)),
                    unpaired_run((7, 7)),
                    paired_run((8, 8), (3, 3)),
                    unpaired_run((9, 13)),
                ]
                .as_slice()
            )],
            "follower first in the copy pair: {follower_first}"
        );
        assert_eq!(
            from_page_of_each(&aligned[0], 5),
            [None, Some(5), Some(6), Some(8), None],
            "each follower page on the v01 page its anchored copy's page reads on \
             (follower first: {follower_first})"
        );
        assert_eq!(
            aligned[0].solver.as_ref().map(|solver| solver.floor),
            Some(0.5),
            "the lower of the copy pair's and the anchor's floors"
        );
        assert_eq!(
            (report.unwritten_alignments, report.dropped_alignments),
            (0, 0),
            "nothing unwritten or dropped (follower first: {follower_first})"
        );
    }

    // The follower's page 2 is one its anchored copy lacks, so its pages 1 and
    // 3 sit on consecutive volume pages, v01's 6 and 7, in two runs.
    let (_tree, library, follower, anchor) = a_follower_shown_beside_its_anchor(
        "placement-align-follower-gap",
        true,
        (&[((0, 1), (0, 1)), ((3, 4), (2, 3))], (5, 5)),
        &[((0, 4), (5, 9))],
    );
    let conn = library.conn();

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", follower),
            spare_in_volume(1.0, "fan", anchor),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", C004),
        ],
        "the fixture: the follower shown in v01's fan, its anchor its spare \
         (follower page 2 not in its anchored copy)"
    );
    let aligned = alignments_of(&conn, work_of(&conn, 1.0));
    assert_eq!(
        aligned
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by))
            .collect::<Vec<_>>(),
        [("raw", "fan", Source::Solver)],
        "one solver alignment from raw to fan (follower page 2 not in its anchored copy)"
    );
    assert_eq!(
        from_page_of_each(&aligned[0], 5),
        [Some(5), Some(6), None, Some(7), Some(8)],
        "the follower's page 2, which its anchored copy lacks, on no v01 page"
    );
}

/// Decision 6's page check along a follower's way to its volume: a copy pair
/// that numbers the follower's pages otherwise than its file holds them, or
/// its anchor's otherwise than the anchor's own pair does, adds no run.
#[test]
fn a_follower_whose_copy_pair_numbers_other_pages_adds_no_run() {
    for (side, copy_pages) in [("the follower's", (4, 5)), ("the anchor's", (5, 4))] {
        let (_tree, library, follower, anchor) = a_follower_shown_beside_its_anchor(
            &format!("placement-align-follower-pages-{}", copy_pages.0),
            true,
            (COPY_RUNS, copy_pages),
            ANCHOR_RUNS,
        );
        let conn = library.conn();

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", follower),
                spare_in_volume(1.0, "fan", anchor),
                in_volume(1.0, "raw", "S v01.cbz"),
                in_entry("fan", C004),
            ],
            "the fixture: placed as before ({side} pages)"
        );
        let aligned = alignments_of(&conn, work_of(&conn, 1.0));
        assert!(
            aligned.is_empty(),
            "no alignment where the copy pair counts {side} pages otherwise: {aligned:?}"
        );
        assert_eq!(
            report.unwritten_alignments, 1,
            "the follower counted unwritten ({side} pages)"
        );
    }
}

/// Decision 6 refuses an anchor whose runs leave its pages or pair a page
/// twice, and a follower's copy pair is held to the same: each case adds no
/// run and counts the follower unwritten. Where the anchor pairs its page 1
/// with no page of v01, a copy pair putting two follower pages on it is
/// refused too, though neither page would reach v01.
#[test]
fn a_follower_whose_copy_pair_runs_are_malformed_adds_no_run() {
    let gapped: &[(PageSpan, PageSpan)] = &[((0, 0), (5, 5)), ((2, 4), (8, 10))];
    for (case, copy_runs, anchor_runs) in [
        (
            "past the follower's last page",
            &[((3, 5), (0, 2))][..],
            ANCHOR_RUNS,
        ),
        (
            "past the anchor's last page",
            &[((1, 3), (3, 5))][..],
            ANCHOR_RUNS,
        ),
        (
            "a follower page twice",
            &[((1, 2), (0, 1)), ((2, 3), (3, 4))][..],
            ANCHOR_RUNS,
        ),
        (
            "an anchor page twice",
            &[((1, 1), (1, 1)), ((3, 3), (1, 1))][..],
            gapped,
        ),
        ("sides of two lengths", &[((1, 3), (0, 1))][..], ANCHOR_RUNS),
    ] {
        let (_tree, library, follower, anchor) = a_follower_shown_beside_its_anchor(
            &format!(
                "placement-align-follower-malformed-{}",
                case.replace([' ', '\''], "-")
            ),
            true,
            (copy_runs, (5, 5)),
            anchor_runs,
        );
        let conn = library.conn();

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", follower),
                spare_in_volume(1.0, "fan", anchor),
                in_volume(1.0, "raw", "S v01.cbz"),
                in_entry("fan", C004),
            ],
            "the fixture: placed as before ({case})"
        );
        let aligned = alignments_of(&conn, work_of(&conn, 1.0));
        assert!(aligned.is_empty(), "no alignment ({case}): {aligned:?}");
        assert_eq!(
            report.unwritten_alignments, 1,
            "the follower unwritten ({case})"
        );
    }
}

/// A follower linked as near to two anchors goes through the one whose digest
/// is the smaller, however the store ordered their pairs: c005 [GroupC],
/// shown, pairs its pages 1-3 with each anchor's 0-2, and the anchors put
/// those on v01's 5-7 and 6-8. The pair to the larger digest is stored first.
#[test]
fn a_follower_as_near_two_anchors_goes_through_the_smaller_digest() {
    const GROUP_C: &str = "S - c005 [GroupC].cbz";
    let tree = crate::tests::tempdir("placement-align-follower-two-anchors");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for (name, bytes) in [
        (GROUP_A, "copy A"),
        (GROUP_B, "copy B"),
        (GROUP_C, "copy C"),
    ] {
        write_archive_labelled(&tree.path().join("fan/S").join(name), 5, "jpg", bytes);
    }
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    let (smaller, larger) = if digest_named(&conn, GROUP_A) < digest_named(&conn, GROUP_B) {
        (GROUP_A, GROUP_B)
    } else {
        (GROUP_B, GROUP_A)
    };
    for (name, height) in [(GROUP_C, 1800), (smaller, 1600), (larger, 1500)] {
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }
    for (anchor, onto) in [(larger, (6, 10)), (smaller, (5, 9))] {
        pair_with_runs(
            &conn,
            Kind::SameNumber,
            (GROUP_C, anchor),
            &[((1, 3), (0, 2))],
            (5, 5),
            None,
        );
        pair_with_runs(
            &conn,
            Kind::Volume,
            (anchor, "S v01.cbz"),
            &[((0, 4), onto)],
            (5, 14),
            None,
        );
    }

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_C),
            spare_in_volume(1.0, "fan", GROUP_A),
            spare_in_volume(1.0, "fan", GROUP_B),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "the fixture: GroupC shown in v01's fan, both anchors its spares"
    );
    let aligned = alignments_of(&conn, work_of(&conn, 1.0));
    assert_eq!(
        aligned
            .iter()
            .map(|a| from_page_of_each(a, 5))
            .collect::<Vec<_>>(),
        [[None, Some(5), Some(6), Some(7), None]],
        "GroupC's pages through {smaller}, the smaller digest"
    );
    assert_eq!(report.unwritten_alignments, 0, "nothing unwritten");
}

/// v01 of 14 pages under `raw` (libraries A and B), GroupA under `fanA` (A
/// alone) and GroupB under `fanB` (A and B), both keyed `fan`, 5 pages each,
/// GroupA the taller, so B would lose GroupB were GroupA shown alone and the
/// pick shows both. `anchor`'s pair runs its pages 0-4 onto v01's 5-9, and
/// `follower`'s copy pair runs its 0-3 onto the anchor's 0-3. Not derived since
/// the pairs.
fn a_follower_beside_its_anchor(
    label: &str,
    follower: &str,
    anchor: &str,
) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for (directory, name, bytes) in [("fanA", GROUP_A, "copy C"), ("fanB", GROUP_B, "copy B")] {
        write_archive_labelled(
            &tree.path().join(directory).join("S").join(name),
            5,
            "jpg",
            bytes,
        );
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["A", "B"], None);
        shelved_in(&conn, tree.path(), "fanA", &["A"], Some("fan"));
        shelved_in(&conn, tree.path(), "fanB", &["A", "B"], Some("fan"));
        derive::derive(&conn).expect("derives before pairing");
        for (name, height) in [(GROUP_A, 1800), (GROUP_B, 1600)] {
            crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
                .expect("stores the height");
        }
        pair_with_runs(
            &conn,
            Kind::Volume,
            (anchor, "S v01.cbz"),
            &[((0, 4), (5, 9))],
            (5, 14),
            None,
        );
        pair_with_runs(
            &conn,
            Kind::SameNumber,
            (follower, anchor),
            &[((0, 3), (0, 3))],
            (5, 5),
            None,
        );
    }
    (tree, library)
}

/// A follower the pick shows beside its own anchor, in the edition the anchor
/// is shown in, adds nothing there: its pages are a copy of pages the anchor's
/// runs already pair, so the anchor keeps all five of its pages on v01 and
/// nothing is counted unwritten, in either order of the two in the edition.
#[test]
fn a_follower_shown_beside_its_own_anchor_leaves_the_anchors_runs() {
    for (follower, anchor, at) in [(GROUP_A, GROUP_B, 5), (GROUP_B, GROUP_A, 0)] {
        let (_tree, library) = a_follower_beside_its_anchor(
            &format!("placement-align-follower-beside-{at}"),
            follower,
            anchor,
        );
        let conn = library.conn();

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", GROUP_A),
                in_volume(1.0, "fan", GROUP_B),
                in_volume(1.0, "raw", "S v01.cbz"),
            ],
            "the fixture: both copies shown in v01's fan (anchor {anchor})"
        );
        assert_eq!(
            alignments_of(&conn, work_of(&conn, 1.0))
                .iter()
                .map(|a| (a.from.as_str(), a.to.as_str(), a.runs.as_slice()))
                .collect::<Vec<_>>(),
            [(
                "raw",
                "fan",
                [
                    unpaired_run((0, 4)),
                    paired_run((5, 9), (at, at + 4)),
                    unpaired_run((10, 13)),
                ]
                .as_slice()
            )],
            "the anchor {anchor}'s five pages, at {at} in fan"
        );
        assert_eq!(
            report.unwritten_alignments, 0,
            "nothing unwritten (anchor {anchor})"
        );
    }
}

/// v01 of 14 pages under `raw` and three 5-page copies of c005: GroupA and
/// GroupB, both keyed `fan`, and GroupC under `oth`, whose pair anchors them
/// in v01. `moved_first`'s directory is in library A alone and the others' in A
/// and B, so its entry sorts before the others' and it is moved into v01's
/// `fan` first; it is the taller, so B would lose the other follower were it
/// shown alone and the pick shows both. Asserts GroupA shown first and aligned
/// through GroupC, and GroupB neither aligned nor counted as a refusal.
fn assert_the_first_shown_of_two_followers_is_aligned(label: &str, moved_first: &str) {
    const GROUP_C: &str = "S - c005 [GroupC].cbz";
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for (directory, name, bytes) in [
        ("fanA", GROUP_A, "copy C"),
        ("fanB", GROUP_B, "copy B"),
        ("oth", GROUP_C, "copy A"),
    ] {
        write_archive_labelled(
            &tree.path().join(directory).join("S").join(name),
            5,
            "jpg",
            bytes,
        );
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["A", "B"], None);
    for (directory, name) in [("fanA", GROUP_A), ("fanB", GROUP_B)] {
        let libraries: &[&str] = if name == moved_first {
            &["A"]
        } else {
            &["A", "B"]
        };
        shelved_in(&conn, tree.path(), directory, libraries, Some("fan"));
    }
    shelved_in(&conn, tree.path(), "oth", &["A", "B"], Some("oth"));
    derive::derive(&conn).expect("derives before pairing");
    for name in [GROUP_A, GROUP_B, GROUP_C] {
        let height = if name == moved_first { 1800 } else { 1600 };
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }
    pair_with_runs(
        &conn,
        Kind::Volume,
        (GROUP_C, "S v01.cbz"),
        &[((0, 4), (5, 9))],
        (5, 14),
        None,
    );
    for follower in [GROUP_A, GROUP_B] {
        pair_with_runs(
            &conn,
            Kind::SameNumber,
            (follower, GROUP_C),
            &[((0, 3), (0, 3))],
            (5, 5),
            None,
        );
    }

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "fan", GROUP_B),
            in_volume(1.0, "oth", GROUP_C),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "the fixture: both followers shown in v01's fan, the anchor in its own oth"
    );
    assert_eq!(
        alignments_of(&conn, work_of(&conn, 1.0))
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [
            (
                "raw",
                "fan",
                [
                    unpaired_run((0, 4)),
                    paired_run((5, 8), (0, 3)),
                    unpaired_run((9, 13))
                ]
                .as_slice()
            ),
            (
                "raw",
                "oth",
                [
                    unpaired_run((0, 4)),
                    paired_run((5, 9), (0, 4)),
                    unpaired_run((10, 13))
                ]
                .as_slice()
            ),
        ],
        "GroupA, shown first in fan, through GroupC; GroupC in oth"
    );
    assert_eq!(report.unwritten_alignments, 0, "GroupB is no refusal");
}

/// Two followers of one set that pair the same volume pages, shown beside each
/// other with their anchor in an edition of its own: the first shown takes the
/// pages, and the other is no refusal to count.
#[test]
fn two_followers_shown_beside_each_other_align_once() {
    assert_the_first_shown_of_two_followers_is_aligned(
        "placement-align-two-followers-beside",
        GROUP_A,
    );
}

/// The follower shown first takes the pages, not the one moved into the
/// edition first: members stand in page order, whatever order they came in.
#[test]
fn the_first_shown_of_two_followers_is_aligned_where_the_other_moved_in_first() {
    assert_the_first_shown_of_two_followers_is_aligned(
        "placement-align-two-followers-moved-in-first",
        GROUP_B,
    );
}

/// A follower of a chapter placed by hand, where that placement has a pair
/// into its volume, goes through that pair as through an anchor's: GroupA pairs
/// with v01 and v02 alike, an admin put it in v01, and GroupB, the taller copy,
/// follows it there and pairs its pages through GroupA's v01 pair.
#[test]
fn a_follower_of_a_hand_placed_chapter_aligns_through_its_pair() {
    let tree = crate::tests::tempdir("placement-align-follower-by-hand");
    archives(tree.path(), &["raw/S/S v01.cbz", "raw/S/S v02.cbz"], 14);
    for (name, bytes) in [(GROUP_A, "copy C"), (GROUP_B, "copy B")] {
        write_archive_labelled(&tree.path().join("fan/S").join(name), 5, "jpg", bytes);
    }
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    for (name, height) in [(GROUP_B, 1800), (GROUP_A, 1600)] {
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }
    pair_with_runs(
        &conn,
        Kind::Volume,
        (GROUP_A, "S v01.cbz"),
        ANCHOR_RUNS,
        (5, 14),
        None,
    );
    pair_with_runs(
        &conn,
        Kind::Volume,
        (GROUP_A, "S v02.cbz"),
        &[((0, 4), (0, 4))],
        (5, 14),
        None,
    );
    pair_with_runs(
        &conn,
        Kind::SameNumber,
        (GROUP_B, GROUP_A),
        COPY_RUNS,
        (5, 5),
        None,
    );
    crate::chapter_placements::put(&conn, &digest_named(&conn, GROUP_A), "S", 1.0, None)
        .expect("hand-places GroupA into S v01");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_B),
            spare_in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ],
        "the fixture: GroupA in v01 by hand, GroupB shown there"
    );
    assert_eq!(
        report.chapters_by_hand, 1,
        "the fixture: one chapter placed by hand"
    );
    let aligned = alignments_of(&conn, work_of(&conn, 1.0));
    assert_eq!(
        aligned
            .iter()
            .map(|a| from_page_of_each(a, 5))
            .collect::<Vec<_>>(),
        [[None, Some(5), Some(6), Some(8), None]],
        "GroupB's pages through GroupA's v01 pair"
    );
    assert!(
        alignments_of(&conn, work_of(&conn, 2.0)).is_empty(),
        "nothing on v02"
    );
    assert_eq!(report.unwritten_alignments, 0, "nothing unwritten");
}

/// Decision 6's overlap rule holds for a follower's runs as for an anchor's:
/// c004, anchored on v01's pages 4-6, comes first in from-side order, so the
/// follower's 5-6 overlap it and the follower gives no run.
#[test]
fn a_followers_runs_over_an_anchors_volume_pages_are_refused() {
    let (_tree, library, follower, anchor) = a_follower_shown_beside_its_anchor(
        "placement-align-follower-overlap",
        true,
        (COPY_RUNS, (5, 5)),
        ANCHOR_RUNS,
    );
    let conn = library.conn();
    volume_pair_runs(&conn, C004, "S v01.cbz", 0.95, &[((0, 2), (4, 6))], (3, 14));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", C004),
            in_volume(1.0, "fan", follower),
            spare_in_volume(1.0, "fan", anchor),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "the fixture: c004 and the follower shown in v01's fan"
    );
    assert_eq!(
        alignments_of(&conn, work_of(&conn, 1.0))
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "c004's run alone: the follower's 5-6 overlap it"
    );
    assert_eq!(
        report.unwritten_alignments, 1,
        "the follower counted unwritten"
    );
}

/// A follower linked to its anchor only through another copy goes through
/// each copy pair in turn: c005 [GroupC], shown, pairs its pages 1-3 with
/// [GroupB]'s 0-2, and [GroupB] its 1-4 with the anchor [GroupA]'s 0-3, so
/// GroupC's page 1 reads on no page of the anchor and its 2-3 on the anchor's
/// 0-1, which v01's 5-6 print. The copy pairs have no floor and the anchor's
/// pair 0.6, which the alignment keeps.
#[test]
fn a_follower_linked_through_another_copy_aligns_through_both_pairs() {
    const GROUP_C: &str = "S - c005 [GroupC].cbz";
    let tree = crate::tests::tempdir("placement-align-follower-two-hops");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for (name, bytes) in [
        (GROUP_A, "copy A"),
        (GROUP_B, "copy B"),
        (GROUP_C, "copy C"),
    ] {
        write_archive_labelled(&tree.path().join("fan/S").join(name), 5, "jpg", bytes);
    }
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    for (name, height) in [(GROUP_C, 1800), (GROUP_B, 1700), (GROUP_A, 1600)] {
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }
    pair_with_runs(
        &conn,
        Kind::Volume,
        (GROUP_A, "S v01.cbz"),
        &[((0, 1), (5, 6)), ((2, 4), (8, 10))],
        (5, 14),
        Some(0.6),
    );
    pair_with_runs(
        &conn,
        Kind::SameNumber,
        (GROUP_C, GROUP_B),
        &[((1, 3), (0, 2))],
        (5, 5),
        None,
    );
    pair_with_runs(
        &conn,
        Kind::SameNumber,
        (GROUP_B, GROUP_A),
        &[((1, 4), (0, 3))],
        (5, 5),
        None,
    );

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_C),
            spare_in_volume(1.0, "fan", GROUP_A),
            spare_in_volume(1.0, "fan", GROUP_B),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "the fixture: GroupC shown in v01's fan, the other two its spares"
    );
    let aligned = alignments_of(&conn, work_of(&conn, 1.0));
    assert_eq!(
        aligned
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            [
                unpaired_run((0, 4)),
                paired_run((5, 6), (2, 3)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "GroupC's pages 2-3 on v01's 5-6, through GroupB and then GroupA"
    );
    assert_eq!(
        from_page_of_each(&aligned[0], 5),
        [None, None, Some(5), Some(6), None],
        "each of GroupC's pages"
    );
    assert_eq!(
        aligned[0].solver.as_ref().map(|solver| solver.floor),
        Some(0.6),
        "the anchor's floor, the copy pairs having none"
    );
    assert_eq!(report.unwritten_alignments, 0, "nothing unwritten");
}

/// One volume held in two 14-page editions (`raw`, kind none, and `en`, kind
/// `official` so `en` is the hub) and two 3-page chapters under `fan` (kind
/// `fan`, which ranks above `raw`'s none), derived once with no pair stored.
fn v01_in_two_editions(label: &str) -> (crate::tests::TempDir, Library) {
    use super::super::copy_sets::tests::shelved;

    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz", "en/S/S v01 [en].cbz"], 14);
    archives(
        tree.path(),
        &["fan/S/S - c001.cbz", "fan/S/S - c002.cbz"],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        shelved(
            &conn,
            tree.path(),
            "en",
            &["Manga"],
            Some(("en", "official")),
        );
        shelved(&conn, tree.path(), "fan", &["Manga"], Some(("fan", "fan")));
        derive::derive(&conn).expect("derives");
        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "en", "S v01 [en].cbz"),
                in_volume(1.0, "raw", "S v01.cbz"),
                in_entry("fan", "S - c001.cbz"),
                in_entry("fan", "S - c002.cbz"),
            ],
            "the fixture: one work for v01 holding en and raw, chapters in S's entry"
        );
        assert_eq!(hub_of(&conn, 1.0), "en", "the fixture: v01's hub is en");
        let kinds: Vec<(String, Option<String>)> = conn
            .prepare("SELECT key, kind FROM edition ORDER BY key")
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .expect("reads edition kinds");
        assert_eq!(
            kinds,
            [
                ("en".to_owned(), Some("official".to_owned())),
                ("fan".to_owned(), Some("fan".to_owned())),
                ("raw".to_owned(), None),
            ],
            "the fixture: en is official, fan is fan, raw has no kind"
        );
    }
    (tree, library)
}

#[test]
fn an_anchor_whose_pair_counts_other_pages_adds_no_run() {
    let (_tree, library) = shelf_paged(
        "placement-align-pages",
        &[
            ("raw/S/S v01.cbz", 14),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002.cbz", 3),
        ],
    );
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (9, 11))],
        (3, 13),
    );

    let first = derive::derive(&conn).expect("first derive");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "c002's pair counts 13 volume pages against 14, so only c001 aligns"
    );
    assert_eq!(
        (first.dropped_alignments, first.unwritten_alignments),
        (0, 1),
        "c002 counted unwritten, nothing dropped"
    );

    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (4, 14),
    );

    let second = derive::derive(&conn).expect("second derive");
    assert_eq!(
        alignments_of(&conn, v01),
        Vec::new(),
        "both anchors count wrong pages, so the earlier alignment is dropped"
    );
    assert_eq!(
        (second.dropped_alignments, second.unwritten_alignments),
        (1, 2),
        "the earlier alignment dropped and both anchors counted unwritten"
    );
}

#[test]
fn chapters_on_the_same_volume_pages_align_once() {
    let (_tree, library) = shelf_paged(
        "placement-align-overlap-from-vol",
        &[
            ("raw/S/S v01.cbz", 14),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002.cbz", 3),
        ],
    );
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (5, 7))],
        (3, 14),
    );

    let first = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "from-side order takes c001 first and refuses c002's overlapping run"
    );
    assert_eq!(first.unwritten_alignments, 1, "c002 counted unwritten");

    // When c002 starts earlier on the from side (raw) than c001, from-side
    // order takes c002 even though c001 precedes it in the chapter edition.
    let (_tree, library) = shelf_paged(
        "placement-align-overlap-from-order",
        &[
            ("raw/S/S v01.cbz", 14),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002.cbz", 3),
        ],
    );
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (5, 7))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );

    let ordered = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (3, 5)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "from-side order takes c002 (raw 4-6) ahead of c001 (raw 5-7)"
    );
    assert_eq!(ordered.unwritten_alignments, 1, "c001 counted unwritten");

    let (_tree, library) = v01_in_two_editions("placement-align-overlap-to-vol");
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (5, 7))],
        (3, 14),
    );

    let second = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "en", "v01's hub is en");
    assert_eq!(
        super::super::joins::starts_at_a(&conn, v01, "fan", "raw"),
        Ok(true),
        "fan ranks above raw when neither is the hub"
    );
    assert_eq!(
        super::super::joins::starts_at_a(&conn, v01, "raw", "fan"),
        Ok(false),
        "raw does not start ahead of fan"
    );
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "fan",
            "raw",
            Source::Solver,
            [paired_run((0, 2), (4, 6)), unpaired_run((3, 5))].as_slice()
        )],
        "overlap on the to side (raw 5-6) refuses c002 even though fan pages are disjoint"
    );
    assert_eq!(second.unwritten_alignments, 1, "c002 counted unwritten");
}

#[test]
fn a_volume_in_two_parts_offsets_its_own_side_too() {
    let (_tree, library) = shelf_paged(
        "placement-align-parts",
        &[
            ("raw/S/S v01 part1.cbz", 7),
            ("raw/S/S v01 part2.cbz", 7),
            ("fan/S/S - c001.cbz", 3),
        ],
    );
    let conn = library.conn();
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01 part1.cbz"),
            in_volume(1.0, "raw", "S v01 part2.cbz"),
            in_entry("fan", "S - c001.cbz"),
        ],
        "the fixture: v01's two parts form one copy under raw"
    );
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01 part2.cbz",
        0.95,
        &[((0, 2), (1, 3))],
        (3, 7),
    );

    let report = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 7)),
                paired_run((8, 10), (0, 2)),
                unpaired_run((11, 13)),
            ]
            .as_slice()
        )],
        "part1's 7 pages offset part2's run from 1-3 to 8-10"
    );
    assert_eq!(report.unwritten_alignments, 0, "no unwritten alignment");
}

#[test]
fn chapters_anchored_in_two_editions_align_with_each() {
    let (_tree, library) = v01_in_two_editions("placement-align-two-editions");
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01 [en].cbz",
        0.95,
        &[((0, 2), (9, 11))],
        (3, 14),
    );

    let report = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "en", "v01's hub is en");
    assert_eq!(
        super::super::joins::starts_at_a(&conn, v01, "en", "fan"),
        Ok(true),
        "en is the hub so en -> fan starts at en"
    );
    assert_eq!(
        super::super::joins::starts_at_a(&conn, v01, "fan", "raw"),
        Ok(true),
        "fan ranks above raw so fan -> raw starts at fan"
    );
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [
            (
                "en",
                "fan",
                Source::Solver,
                [
                    unpaired_run((0, 8)),
                    paired_run((9, 11), (3, 5)),
                    unpaired_run((12, 13)),
                ]
                .as_slice()
            ),
            (
                "fan",
                "raw",
                Source::Solver,
                [paired_run((0, 2), (4, 6)), unpaired_run((3, 5))].as_slice()
            ),
        ],
        "each volume edition gets its own alignment with each chapter's offset across the whole alt edition"
    );
    assert_eq!(report.unwritten_alignments, 0, "no unwritten alignment");
}

/// Two copies of v01 under `raw`, each 14 pages: `S v01.cbz` at 1800 px
/// (shown) and `S v01 [scan].cbz` at 1200 px (its spare), each written with a
/// fixed label so `[scan]`'s digest is strictly smaller on every run, their
/// heights planted and read whole; and `fan/S/S - c001.cbz` of 3 pages,
/// walked with no pair stored.
pub(crate) fn two_copies_of_v01(label: &str) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    write_archive_labelled(&tree.path().join("raw/S/S v01.cbz"), 14, "jpg", "v01 shown");
    write_archive_labelled(
        &tree.path().join("raw/S/S v01 [scan].cbz"),
        14,
        "jpg",
        "v01 scan",
    );
    archives(tree.path(), &["fan/S/S - c001.cbz"], 3);
    let (tree, library) = walked(tree);
    {
        let conn = library.conn();
        let shown = digest_named(&conn, "S v01.cbz");
        let spare = digest_named(&conn, "S v01 [scan].cbz");
        assert!(
            spare < shown,
            "the fixture: [scan] must have the smaller digest on every run: \
             spare {spare}, shown {shown}"
        );
        for (digest, height) in [(&shown, 1800), (&spare, 1200)] {
            read_whole(&conn, digest);
            crate::copies::put_height(&conn, digest, Some(height)).expect("stores the height");
        }
        derive::derive(&conn).expect("derives with planted heights");
        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "raw", "S v01.cbz"),
                spare_in_volume(1.0, "raw", "S v01 [scan].cbz"),
                in_entry("fan", "S - c001.cbz"),
            ],
            "the fixture: S v01.cbz is shown and S v01 [scan].cbz is its spare"
        );
    }
    (tree, library)
}

#[test]
fn an_anchor_on_a_copy_its_edition_does_not_show_writes_none() {
    let (_tree, library) = two_copies_of_v01("placement-align-spare-volume");
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );

    let first = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "anchored on the shown copy: raw 4-6 pairs with fan 0-2"
    );
    assert_eq!(
        (first.unwritten_alignments, first.dropped_alignments),
        (0, 0),
        "first derive writes cleanly"
    );

    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.85,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01 [scan].cbz",
        0.95,
        &[((0, 2), (5, 7))],
        (3, 14),
    );

    let second = derive::derive(&conn).expect("derives");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan].cbz"),
        ],
        "c001 stays in v01's alt edition even when anchored on the spare copy"
    );
    assert_eq!(
        alignments_of(&conn, v01),
        Vec::<Alignment>::new(),
        "no alignment written from the spare's runs and the stale alignment is dropped"
    );
    assert_eq!(
        (second.dropped_alignments, second.unwritten_alignments),
        (1, 1),
        "dropped the stale alignment and counted the spare-anchored alignment unwritten"
    );
}

#[test]
fn an_equal_c_against_two_copies_aligns_from_the_shown_copys_pair() {
    let (_tree, library) = two_copies_of_v01("placement-align-equal-c");
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01 [scan].cbz",
        0.95,
        &[((0, 2), (5, 7))],
        (3, 14),
    );

    let report = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan].cbz"),
        ],
        "c001 placed in v01's alt edition"
    );
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "at an equal C the shown copy's pair wins over the spare's smaller digest"
    );
    assert_eq!(report.unwritten_alignments, 0, "no unwritten alignment");
}

#[test]
fn a_place_on_a_chapter_filed_as_its_volumes_spare_opens_the_page_its_pair_found() {
    for (c003_other_pages, c003_pages_before, note_slot) in [(14, 9, 10), (13, 3, 4)] {
        let (_tree, library) = shelf_paged(
            "placement-spare-pair-page",
            &[
                ("raw/S/S v01.cbz", 14),
                ("raw/S/S - c001.cbz", 3),
                ("raw/S/S - c002.cbz", 3),
                ("raw/S/S - c003.cbz", 3),
            ],
        );
        let conn = library.conn();
        let entry = entry_id(&conn, "S");
        for (slot, name) in [(4, "S - c002.cbz"), (7, "S - c003.cbz")] {
            assert_eq!(
                page_at(&conn, entry, "raw", slot),
                Some((name.to_owned(), 1)),
                "c003_other_pages={c003_other_pages}: entry slot {slot} is {name}'s second page"
            );
        }
        a_place(&conn, entry, "raw", 4);
        a_note(&conn, entry, "raw", 7);

        volume_pair_runs(
            &conn,
            "S - c002.cbz",
            "S v01.cbz",
            0.95,
            &[((0, 2), (4, 6))],
            (3, 14),
        );
        volume_pair_runs(
            &conn,
            "S - c003.cbz",
            "S v01.cbz",
            0.95,
            &[((1, 2), (10, 11))],
            (3, c003_other_pages),
        );

        let report = derive::derive(&conn).expect("derives");
        let v01 = work_of(&conn, 1.0);
        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "raw", "S v01.cbz"),
                spare_in_volume(1.0, "raw", "S - c002.cbz"),
                spare_in_volume(1.0, "raw", "S - c003.cbz"),
                in_entry("raw", "S - c001.cbz"),
            ],
            "c003_other_pages={c003_other_pages}: paired chapters become v01's raw spares while \
             c001 keeps the entry standing"
        );
        assert_eq!(
            spare_columns(&conn),
            [
                (
                    "S - c002.cbz".to_owned(),
                    "name".to_owned(),
                    None,
                    0,
                    4,
                    Some(true)
                ),
                (
                    "S - c003.cbz".to_owned(),
                    "name".to_owned(),
                    None,
                    1,
                    c003_pages_before,
                    Some(true)
                ),
            ],
            "c003_other_pages={c003_other_pages}: spare pages_before from each pair's first run \
             when page counts match, else copy offset"
        );
        assert_eq!(
            readers_rows(&conn),
            [
                ("note", v01, Some(("S v01.cbz".to_owned(), note_slot))),
                ("progress", v01, Some(("S v01.cbz".to_owned(), 5))),
            ],
            "c003_other_pages={c003_other_pages}: place and note open the volume page each pair \
             found (or copy offset when page counts disagree)"
        );
        assert_eq!(
            report.waiting_rows, 0,
            "c003_other_pages={c003_other_pages}: no waiting rows"
        );
    }
}

/// A spare chapter matching the second part of a multi-part volume adds the
/// preceding part's pages (`volume_offset`) to its `pages_before`, while a
/// spare chapter whose first matched chapter page is past the matched volume
/// page (`chap.start > vol.start`) clamps `pages_before` at `0`.
#[test]
fn a_spare_chapter_adds_multipart_volume_offset_and_clamps_before_zero() {
    let (_tree, library) = shelf_paged(
        "placement-spare-multipart-floor",
        &[
            ("raw/S/S v01 part1.cbz", 7),
            ("raw/S/S v01 part2.cbz", 7),
            ("raw/S/S - c001.cbz", 4),
            ("raw/S/S - c002.cbz", 4),
            ("raw/S/S - c003.cbz", 4),
        ],
    );
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    for (slot, name) in [(5, "S - c002.cbz"), (9, "S - c003.cbz")] {
        assert_eq!(
            page_at(&conn, entry, "raw", slot),
            Some((name.to_owned(), 1)),
            "entry slot {slot} is {name}'s second page"
        );
    }
    a_place(&conn, entry, "raw", 5);
    a_note(&conn, entry, "raw", 9);

    // c002 matches part2 (volume_offset = 7): target = 7 + 2 - 1 = 8, so page
    // 1 of c002 lands on edition slot 9 (part2 page 2).
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01 part2.cbz",
        0.95,
        &[((1, 3), (2, 4))],
        (4, 7),
    );
    // c003 matches part1 (volume_offset = 0) with chap.start > vol.start:
    // target = (0 + 1).saturating_sub(2) = 0, so page 1 of c003 lands on
    // edition slot 1 (part1 page 1).
    volume_pair_runs(
        &conn,
        "S - c003.cbz",
        "S v01 part1.cbz",
        0.95,
        &[((2, 3), (1, 2))],
        (4, 7),
    );

    let report = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01 part1.cbz"),
            in_volume(1.0, "raw", "S v01 part2.cbz"),
            spare_in_volume(1.0, "raw", "S - c002.cbz"),
            spare_in_volume(1.0, "raw", "S - c003.cbz"),
            in_entry("raw", "S - c001.cbz"),
        ],
        "both paired chapters become v01's raw spares beside its two parts"
    );
    assert_eq!(
        spare_columns(&conn),
        [
            (
                "S - c002.cbz".to_owned(),
                "name".to_owned(),
                None,
                0,
                8,
                Some(true)
            ),
            (
                "S - c003.cbz".to_owned(),
                "name".to_owned(),
                None,
                1,
                0,
                Some(true)
            ),
        ],
        "c002 adds part1's 7-page volume_offset (8) and c003 clamps at 0 instead of wrapping"
    );
    assert_eq!(
        readers_rows(&conn),
        [
            ("note", v01, Some(("S v01 part1.cbz".to_owned(), 1))),
            ("progress", v01, Some(("S v01 part2.cbz".to_owned(), 2))),
        ],
        "readers land on part2 page 2 via volume_offset and part1 page 1 via the 0 floor"
    );
    assert_eq!(report.waiting_rows, 0, "no waiting rows");
}

#[test]
fn a_paused_copy_keeps_a_non_first_shown_copy() {
    let (_tree, library) = copies_in_entry("chapter-copy-paused-second", (1600, 1800), (4, 3));
    let conn = library.conn();
    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
    derive::derive(&conn).expect("derives with both heights");
    let showing_b = [
        in_entry("fan", C004),
        in_entry("fan", GROUP_B),
        spare_in_entry("fan", GROUP_A),
    ];
    assert_eq!(
        held(&conn),
        showing_b,
        "GroupB is taller and sits at index 1"
    );

    let fan = crate::scan::roots(&conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with("fan"))
        .expect("the fan directory");
    crate::scan::pause(&conn, &[fan]).expect("pauses fan");
    let a = digest_named(&conn, GROUP_A);
    conn.execute("DELETE FROM page_height WHERE sha256 = ?1", [&a])
        .expect("forgets GroupA's height");

    derive::derive(&conn).expect("derives with fan paused");
    assert_eq!(
        held(&conn),
        showing_b,
        "the paused set keeps GroupB shown instead of falling back to index 0"
    );
}

#[test]
fn two_chapter_editions_on_one_volume_each_align_separately() {
    let tree = crate::tests::tempdir("placement-align-two-chapter-editions");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    archives(
        tree.path(),
        &["fan_a/S/S - c001.cbz", "fan_b/S/S - c002.cbz"],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan_a", &["Manga"], Some("fan_a"));
    shelved_in(&conn, tree.path(), "fan_b", &["Manga"], Some("fan_b"));
    derive::derive(&conn).expect("initial derive");

    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (9, 11))],
        (3, 14),
    );

    let report = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [
            (
                "raw",
                "fan_a",
                Source::Solver,
                [
                    unpaired_run((0, 3)),
                    paired_run((4, 6), (0, 2)),
                    unpaired_run((7, 13)),
                ]
                .as_slice()
            ),
            (
                "raw",
                "fan_b",
                Source::Solver,
                [
                    unpaired_run((0, 8)),
                    paired_run((9, 11), (0, 2)),
                    unpaired_run((12, 13)),
                ]
                .as_slice()
            ),
        ],
        "each chapter edition gets its own alignment against raw"
    );
    assert_eq!(report.unwritten_alignments, 0, "no unwritten alignment");
}

#[test]
fn a_volume_in_a_following_directory_stays_in_its_own_series() {
    let (_tree, library) = shelf(
        "placement-follow-keeps-volume",
        &[
            "raw/S/S v01.cbz",
            "fan/U/U v01.cbz",
            "fan/U/U - c001.cbz",
            "fan/U/U - c002.cbz",
        ],
    );
    let conn = library.conn();
    paired(&conn, "U - c001.cbz", "S v01.cbz", 0.95);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        vec![
            on_work("S", Some(1.0), "fan", "U - c001.cbz"),
            on_work("S", None, "fan", "U - c002.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("U", Some(1.0), "fan", "U v01.cbz"),
        ],
        "c002 follows its directory into S while the volume in the same directory stays in U"
    );
}

#[test]
fn linked_copies_in_separate_editions_are_not_measured() {
    let tree = crate::tests::tempdir("chapter-copy-separate-editions-unmeasured");
    write_archive_labelled(&tree.path().join("fan/S").join(GROUP_A), 3, "jpg", "copy C");
    write_archive_labelled(&tree.path().join("alt/S").join(GROUP_B), 3, "jpg", "copy B");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "alt", &["Manga"], Some("alt"));
    derive::derive(&conn).expect("initial derive");
    let (a, b) = (digest_named(&conn, GROUP_A), digest_named(&conn, GROUP_B));
    assert!(a < b, "GroupA must be on the chapter side of the pair");
    assert!(
        crate::copies::heights(&conn)
            .expect("reads heights")
            .is_empty(),
        "no heights stored before pairing"
    );

    copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
    derive::derive(&conn).expect("derives with linked copies in separate editions");

    assert_eq!(
        held(&conn),
        [in_entry("alt", GROUP_B), in_entry("fan", GROUP_A)],
        "each edition keeps its single copy"
    );
    assert!(
        crate::copies::heights(&conn)
            .expect("reads heights")
            .is_empty(),
        "editions holding only one copy of a set are never measured"
    );
}

#[test]
fn a_spare_chapter_keeps_its_copy_offset_for_spare_volumes_and_out_of_bounds_runs() {
    let tree = crate::tests::tempdir("placement-spare-chapter-bounds");
    write_archive_labelled(&tree.path().join("raw/S/S v01.cbz"), 14, "jpg", "v01 shown");
    write_archive_labelled(
        &tree.path().join("raw/S/S v01 [scan].cbz"),
        14,
        "jpg",
        "v01 scan",
    );
    archives(
        tree.path(),
        &[
            "raw/S/S - c001.cbz",
            "raw/S/S - c002.cbz",
            "raw/S/S - c003.cbz",
        ],
        3,
    );
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    let shown = digest_named(&conn, "S v01.cbz");
    let spare = digest_named(&conn, "S v01 [scan].cbz");
    for (digest, height) in [(&shown, 1800), (&spare, 1200)] {
        read_whole(&conn, digest);
        crate::copies::put_height(&conn, digest, Some(height)).expect("stores height");
    }
    derive::derive(&conn).expect("derives with planted heights");

    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    // Paired to the spare volume copy rather than the shown member.
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01 [scan].cbz",
        0.95,
        &[((0, 2), (9, 11))],
        (3, 14),
    );
    // Chapter run end equals the chapter's page count (3 == 3), out of bounds.
    volume_pair_runs(
        &conn,
        "S - c003.cbz",
        "S v01.cbz",
        0.95,
        &[((1, 3), (10, 12))],
        (3, 14),
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        spare_columns(&conn),
        [
            (
                "S v01 [scan].cbz".to_owned(),
                "name".to_owned(),
                None,
                0,
                0,
                Some(false)
            ),
            (
                "S - c001.cbz".to_owned(),
                "name".to_owned(),
                None,
                1,
                4,
                Some(true)
            ),
            (
                "S - c002.cbz".to_owned(),
                "name".to_owned(),
                None,
                2,
                3,
                Some(true)
            ),
            (
                "S - c003.cbz".to_owned(),
                "name".to_owned(),
                None,
                3,
                6,
                Some(true)
            ),
        ],
        "c001 uses its pair offset, while spare-volume c002 and out-of-bounds c003 keep copy offsets"
    );
}

#[test]
fn a_spared_volume_keeps_its_matching_copy_over_a_same_directory_byte_duplicate() {
    let tree = crate::tests::tempdir("placement-volume-files-bytes-dup");
    write_archive_labelled(&tree.path().join("raw/S/S v01.cbz"), 14, "jpg", "v01 tall");
    write_archive_labelled(
        &tree.path().join("mirror/S/S v01.cbz"),
        14,
        "jpg",
        "v01 tall",
    );
    write_archive_labelled(
        &tree.path().join("raw/S/S v01 [scan].cbz"),
        14,
        "jpg",
        "v01 scan",
    );
    write_archive_labelled(
        &tree.path().join("raw/S/S v01 [scan] dup.cbz"),
        14,
        "jpg",
        "v01 scan",
    );
    write_archive_labelled(
        &tree.path().join("mirror/S/S v01 [scan].cbz"),
        14,
        "jpg",
        "v01 scan",
    );
    archives(tree.path(), &["fan/S/S - c001.cbz"], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // `raw` is in a non-matching library while `mirror` and `fan` share a
    // matching one, so the primary spare's `mirror` copy is the only matching
    // link; its same-directory byte duplicate carries no copy of its own.
    shelved_in(&conn, tree.path(), "raw", &["Archive"], None);
    shelved_in(&conn, tree.path(), "mirror", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn, "Archive");
    derive::derive(&conn).expect("initial derive");

    let tall = digest_named(&conn, "S v01.cbz");
    let scan = digest_named(&conn, "S v01 [scan].cbz");
    for (digest, height) in [(&tall, 1800), (&scan, 1200)] {
        read_whole(&conn, digest);
        crate::copies::put_height(&conn, digest, Some(height)).expect("stores height");
    }
    derive::derive(&conn).expect("derives with planted heights");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan].cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan] dup.cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan].cbz"),
            in_entry("fan", "S - c001.cbz"),
        ],
        "the fixture: [scan], its mirror copy, and its same-directory byte duplicate sit as spares under S v01.cbz"
    );

    paired(&conn, "S - c001.cbz", "S v01 [scan].cbz", 0.95);
    derive::derive(&conn).expect("derives placement");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan].cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan] dup.cbz"),
            spare_in_volume(1.0, "raw", "S v01 [scan].cbz"),
        ],
        "c001 anchors via the primary spare's matching copy in mirror"
    );
}

#[test]
fn an_anchor_with_out_of_bounds_or_self_overlapping_runs_writes_none() {
    let (_tree, library) = shelf_paged(
        "placement-align-shift-reject",
        &[
            ("raw/S/S v01.cbz", 14),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002.cbz", 3),
            ("fan/S/S - c003.cbz", 3),
            ("fan/S/S - c004.cbz", 3),
            ("fan/S/S - c005.cbz", 3),
        ],
    );
    let conn = library.conn();
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (1, 3))],
        (3, 14),
    );
    // Out of bounds on the chapter side only (3 >= 3, 7 < 14).
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((1, 3), (5, 7))],
        (3, 14),
    );
    // Out of bounds on the volume side only (2 < 3, 14 >= 14).
    volume_pair_runs(
        &conn,
        "S - c003.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (12, 14))],
        (3, 14),
    );
    // Intra-anchor overlap on the chapter side only.
    volume_pair_runs(
        &conn,
        "S - c004.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 1), (4, 5)), ((1, 2), (8, 9))],
        (3, 14),
    );
    // Intra-anchor overlap on the volume side only.
    volume_pair_runs(
        &conn,
        "S - c005.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 0), (10, 10)), ((2, 2), (10, 10))],
        (3, 14),
    );

    let report = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 0)),
                paired_run((1, 3), (0, 2)),
                unpaired_run((4, 13)),
            ]
            .as_slice()
        )],
        "only c001 aligns; the four malformed anchors are rejected"
    );
    assert_eq!(
        report.unwritten_alignments, 4,
        "each rejected anchor increments unwritten_alignments"
    );
}

#[test]
fn chapters_sharing_the_same_from_run_break_ties_by_chapter_ordinal() {
    let tree = crate::tests::tempdir("placement-align-ordinal-tie");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    // Label c001 and c002 so c002 has the smaller digest and enters the
    // digest-ordered anchor list first, while c001 holds the earlier ordinal.
    write_archive_labelled(&tree.path().join("fan/S/S - c001.cbz"), 3, "jpg", "copy B");
    write_archive_labelled(&tree.path().join("fan/S/S - c002.cbz"), 3, "jpg", "copy C");
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    let (d1, d2) = (
        digest_named(&conn, "S - c001.cbz"),
        digest_named(&conn, "S - c002.cbz"),
    );
    assert!(
        d2 < d1,
        "the fixture: c002 must sort before c001 by digest: c002={d2}, c001={d1}"
    );
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );

    let report = derive::derive(&conn).expect("derives");
    let v01 = work_of(&conn, 1.0);
    assert_eq!(hub_of(&conn, 1.0), "raw", "v01's hub is raw");
    assert_eq!(
        alignments_of(&conn, v01)
            .iter()
            .map(|a| (a.from.as_str(), a.to.as_str(), a.by, a.runs.as_slice()))
            .collect::<Vec<_>>(),
        [(
            "raw",
            "fan",
            Source::Solver,
            [
                unpaired_run((0, 3)),
                paired_run((4, 6), (0, 2)),
                unpaired_run((7, 13)),
            ]
            .as_slice()
        )],
        "c001 (ordinal 0, pages 0-2) wins the tied from-range over c002 (ordinal 1, pages 3-5)"
    );
    assert_eq!(
        report.unwritten_alignments, 1,
        "c002 is rejected as overlapping"
    );
}

#[test]
fn hand_placement_puts_a_chapter_in_its_target_volume_and_counts_by_hand() {
    let (_tree, library) = shelf(
        "hand-placement-one",
        &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"],
    );
    let mut conn = library.conn();
    let c001 = digest_named(&conn, "S - c001.cbz");
    crate::chapter_placements::put(&conn, &c001, "S", 1.0, None).expect("stores hand placement");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(
        (
            report.chapters_by_hand,
            report.chapters_in_entries,
            report.chapters_by_pages,
            report.chapters_by_name,
        ),
        (1, 0, 0, 0)
    );
    assert_eq!(
        alignments_of(&conn, work_of(&conn, 1.0)),
        [],
        "a hand placement writes no synthetic alignment"
    );
    assert_eq!(
        copy_chapters(&conn),
        [
            ("S - c001.cbz".to_owned(), "member".to_owned(), Some(true)),
            ("S v01.cbz".to_owned(), "member".to_owned(), Some(false)),
        ]
    );

    let (commits, second) = commits_during(&mut conn, derive::derive);
    let second = second.expect("derives again");
    assert_eq!(commits, 0, "second derive writes nothing");
    assert_eq!(second.chapters_by_hand, 1);
}

#[test]
fn hand_placement_overrides_join_by_name_and_works_with_matching_off() {
    let (_tree, library) = shelf(
        "hand-placement-matching-off",
        &[
            "raw/S/S v01.cbz",
            "raw/S/S v02.cbz",
            "fan/S/S - v01 c005.cbz",
        ],
    );
    let conn = library.conn();
    matching_off(&conn, "Manga");
    let before = derive::derive(&conn).expect("derives with matching off");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - v01 c005.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ]
    );
    assert_eq!((before.chapters_by_name, before.chapters_by_hand), (1, 0));

    let c005 = digest_named(&conn, "S - v01 c005.cbz");
    crate::chapter_placements::put(&conn, &c005, "S", 2.0, None).expect("places c005 in v02");
    let report = derive::derive(&conn).expect("derives with hand placement");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "fan", "S - v01 c005.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ]
    );
    assert_eq!(
        (
            report.chapters_by_hand,
            report.chapters_by_name,
            report.chapters_in_entries,
        ),
        (1, 0, 0)
    );

    assert!(crate::chapter_placements::delete(&conn, &c005).expect("undoes placement"));
    let undone = derive::derive(&conn).expect("derives after undo");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - v01 c005.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ]
    );
    assert_eq!((undone.chapters_by_name, undone.chapters_by_hand), (1, 0));
}

#[test]
fn hand_placement_matches_admin_volume_hand_and_cross_series_target() {
    let (_tree, library) = shelf(
        "hand-placement-volume-hand-cross-series",
        &["raw/S/S v01.cbz", "raw/T/T v03.cbz", "fan/S/S - c001.cbz"],
    );
    let mut conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         SELECT 10, id, 'prefix', 'S/', 'path', 'S' FROM root WHERE path LIKE '%/fan'",
        [],
    )
    .expect("adds literal series rule holding c001 in S");
    let t_v03: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
              WHERE s.sort_title = 'T' AND w.volume = 3.0",
            [],
            |r| r.get(0),
        )
        .expect("finds T v03");
    conn.execute(
        "UPDATE work SET volume_hand = 2.0, volume = 2.0 WHERE id = ?1",
        [t_v03],
    )
    .expect("renumbers T v03 to volume 2 by hand");
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.99);
    derive::derive(&conn).expect("derives before hand placement");

    let c001 = digest_named(&conn, "S - c001.cbz");
    crate::chapter_placements::put(&conn, &c001, "T", 2.0, None)
        .expect("places c001 into T volume 2 by hand");
    let report = derive::derive(&conn).expect("derives hand placement onto renumbered target");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("T", Some(2.0), "fan", "S - c001.cbz"),
            on_work("T", Some(2.0), "raw", "T v03.cbz"),
        ],
        "c001 overrides its page anchor and held-series rule to land in T's volume_hand 2.0"
    );
    assert_eq!(
        (
            report.chapters_by_hand,
            report.chapters_by_pages,
            report.chapters_in_entries,
        ),
        (1, 0, 0)
    );
    assert_eq!(alignments_of(&conn, t_v03), []);

    let (commits, quiet) = commits_during(&mut conn, derive::derive);
    assert_eq!(commits, 0, "second derive is quiet");
    assert_eq!(quiet.expect("derives").chapters_by_hand, 1);
}

#[test]
fn hand_placement_wins_over_split_and_stays_dormant_when_volume_absent() {
    let (tree, library) = shelf(
        "hand-placement-split-dormant",
        &["raw/S/S v01.cbz", "fan/S/S - c001.cbz"],
    );
    let conn = library.conn();
    paired(&conn, "S - c001.cbz", "S v01.cbz", 0.95);
    let anchored = derive::derive(&conn).expect("derives anchor");
    assert_eq!(anchored.chapters_by_pages, 1);

    let pair_id: i64 = conn
        .query_row(
            "SELECT id FROM chapter_match WHERE kind = 'volume'",
            [],
            |r| r.get(0),
        )
        .expect("finds volume pair");
    chapter_matches::set_state(&conn, &[pair_id], crate::matches::State::Split, None)
        .expect("splits chapter pair");
    let after_split = derive::derive(&conn).expect("derives split");
    assert_eq!(
        (
            after_split.chapters_in_entries,
            after_split.chapters_by_pages
        ),
        (1, 0)
    );

    let c001 = digest_named(&conn, "S - c001.cbz");
    crate::chapter_placements::put(&conn, &c001, "S", 1.0, None)
        .expect("places split chapter back in Vol 1 by hand");
    let after_hand = derive::derive(&conn).expect("derives hand placement");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(
        (
            after_hand.chapters_by_hand,
            after_hand.chapters_by_pages,
            after_hand.chapters_in_entries,
        ),
        (1, 0, 0)
    );
    assert_eq!(
        alignments_of(&conn, work_of(&conn, 1.0)),
        [],
        "split pair stays split so no alignment is written"
    );

    let raw_root = crate::scan::roots(&conn)
        .expect("reads roots")
        .into_iter()
        .find(|root| root.path.ends_with("raw"))
        .expect("finds raw root");
    let v01_path = tree.path().join("raw/S/S v01.cbz");
    let backup_path = tree.path().join("S_v01.bak");
    std::fs::rename(&v01_path, &backup_path).expect("removes v01 from raw");
    crate::scan::scan_root(&conn, &raw_root).expect("rescans raw");

    let dormant = derive::derive(&conn).expect("derives with target volume absent");
    assert_eq!(entry_of(&conn, "S"), ["S - c001.cbz"]);
    assert_eq!(
        (
            dormant.chapters_in_entries,
            dormant.chapters_by_hand,
            dormant.marked_missing,
        ),
        (1, 0, 1)
    );
    assert!(
        crate::chapter_placements::read_all(&conn)
            .expect("reads dormant placements")
            .contains_key(&c001),
        "dormant placement stays in DB"
    );

    std::fs::rename(&backup_path, &v01_path).expect("restores v01");
    crate::scan::scan_root(&conn, &raw_root).expect("rescans raw");
    let restored = derive::derive(&conn).expect("derives after target returns");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S - c001.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(
        (restored.chapters_by_hand, restored.chapters_in_entries),
        (1, 0)
    );
}

#[test]
fn hand_placement_pulls_copy_followers_and_follows_directory_only_when_sharing_a_library() {
    let tree = crate::tests::tempdir("hand-placement-followers-directory");
    archives(
        tree.path(),
        &[
            "raw/S/S v01.cbz",
            "fan/T/T - c002.cbz",
            "unshared/U/U - c001.cbz",
            "unshared/U/U - c002.cbz",
        ],
        3,
    );
    let t_a = "T - c001 [GroupA].cbz";
    let t_b = "T - c001 [GroupB].cbz";
    write_archive_labelled(&tree.path().join("fan/T").join(t_a), 3, "jpg", "copy C");
    write_archive_labelled(&tree.path().join("fan/T").join(t_b), 3, "jpg", "copy B");

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    shelved_in(
        &conn,
        tree.path(),
        "unshared",
        &["Chapters"],
        Some("unshared"),
    );
    derive::derive(&conn).expect("initial derive");

    let t_a_sha = digest_named(&conn, t_a);
    let t_b_sha = digest_named(&conn, t_b);
    let u_c001_sha = digest_named(&conn, "U - c001.cbz");
    crate::copies::put_height(&conn, &t_a_sha, Some(1600)).expect("stores GroupA height");
    crate::copies::put_height(&conn, &t_b_sha, Some(1800)).expect("stores GroupB height");
    copy_pair(&conn, t_a, t_b, 0.8, 8, 8);
    crate::chapter_placements::put(&conn, &t_a_sha, "S", 1.0, None)
        .expect("hand-places shared T c001 GroupA into S v01");
    crate::chapter_placements::put(&conn, &u_c001_sha, "S", 1.0, None)
        .expect("hand-places unshared U c001 into S v01");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("S", Some(1.0), "fan", t_b),
            on_work("S", None, "fan", "T - c002.cbz"),
            on_work("S", Some(1.0), "raw", "S v01.cbz"),
            on_work("S", Some(1.0), "unshared", "U - c001.cbz"),
            on_work("U", None, "unshared", "U - c002.cbz"),
        ],
        "GroupB follows GroupA into S v01, T - c002 follows fan/T into S's entry, and U - c002 stays in U across the unshared library boundary"
    );
    assert_eq!(
        spares_found(&conn),
        [(t_a.to_owned(), "name".to_owned(), None)],
        "GroupA stays as GroupB's spare in S v01"
    );
    assert_eq!(
        (
            report.chapters_by_hand,
            report.chapters_by_pages,
            report.chapters_in_entries,
        ),
        (2, 1, 2)
    );
}

#[test]
fn split_returns_anchored_chapter_and_copy_follower_to_entry_and_reading_state_follows() {
    let tree = crate::tests::tempdir("placement-split-reading-state");
    archives(tree.path(), &["raw/S/S v01.cbz", "raw/S/S v02.cbz"], 4);
    archives(tree.path(), &["fan/S/S - c006.cbz"], 3);
    write_follow_copies(tree.path(), "fan", "fan");
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    follow_pairs(&conn);

    derive::derive(&conn).expect("derives anchored chapter and follower into v01");
    let v01 = work_of(&conn, 1.0);
    let v02 = work_of(&conn, 2.0);
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_B),
            spare_in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", "S - c006.cbz"),
        ]
    );
    assert_eq!(page_at(&conn, v01, "fan", 1), Some((GROUP_B.to_owned(), 1)));
    a_place_and_a_note(&conn, v01, "fan", 1);

    let pair_id: i64 = conn
        .query_row(
            "SELECT id FROM chapter_match WHERE kind = 'volume'",
            [],
            |r| r.get(0),
        )
        .expect("finds volume anchor");
    let to_split = chapter_matches::splits_for(&conn, pair_id)
        .expect("reads split group")
        .expect("pair exists");
    chapter_matches::set_state(&conn, &to_split, crate::matches::State::Split, None)
        .expect("splits chapter pair");

    derive::derive(&conn).expect("derives after Split");
    let entry = entry_id(&conn, "S");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", GROUP_B),
            in_entry("fan", "S - c006.cbz"),
            spare_in_entry("fan", GROUP_A),
        ],
        "Split returns both anchored GroupA and shown follower GroupB to entry"
    );
    let expected_page = Some((GROUP_B.to_owned(), 1));
    assert_eq!(
        readers_rows(&conn),
        [
            ("note", entry, expected_page.clone()),
            ("progress", entry, expected_page.clone()),
        ],
        "reading position and note follow back into entry"
    );

    let group_a = digest_named(&conn, GROUP_A);
    crate::chapter_placements::put(&conn, &group_a, "S", 2.0, None)
        .expect("puts GroupA into v02 by hand");
    let by_hand = derive::derive(&conn).expect("derives after Put in a volume");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "fan", GROUP_B),
            spare_in_volume(2.0, "fan", GROUP_A),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", "S - c006.cbz"),
        ]
    );
    assert_eq!(
        (by_hand.chapters_by_hand, by_hand.chapters_by_pages),
        (1, 1)
    );
    assert_eq!(
        readers_rows(&conn),
        [
            ("note", v02, expected_page.clone()),
            ("progress", v02, expected_page.clone()),
        ],
        "reading position and note follow into target volume v02"
    );

    assert!(crate::chapter_placements::delete(&conn, &group_a).expect("undoes hand placement"));
    derive::derive(&conn).expect("derives after Undo");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", GROUP_B),
            in_entry("fan", "S - c006.cbz"),
            spare_in_entry("fan", GROUP_A),
        ]
    );
    assert_eq!(
        readers_rows(&conn),
        [
            ("note", entry, expected_page.clone()),
            ("progress", entry, expected_page),
        ],
        "reading position and note follow back to entry after Undo"
    );
}

#[test]
fn chapter_copy_pick_overrides_height_for_that_chapter_alone() {
    const C004_A: &str = "S - c004 [GroupA].cbz";
    const C004_B: &str = "S - c004 [GroupB].cbz";
    let tree = crate::tests::tempdir("chapter-copy-pick-scoped");
    for (name, label) in [
        (C004_A, "c004 C"),
        (C004_B, "c004 B"),
        (GROUP_A, "c005 C"),
        (GROUP_B, "c005 B"),
    ] {
        write_archive_labelled(&tree.path().join("fan/S").join(name), 3, "jpg", label);
    }
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    for (a, b) in [(C004_A, C004_B), (GROUP_A, GROUP_B)] {
        let (a_sha, b_sha) = (digest_named(&conn, a), digest_named(&conn, b));
        if a_sha < b_sha {
            copy_pair(&conn, a, b, 0.8, 8, 8);
        } else {
            copy_pair(&conn, b, a, 0.8, 8, 8);
        }
        crate::copies::put_height(&conn, &a_sha, Some(1600)).expect("stores shorter height");
        crate::copies::put_height(&conn, &b_sha, Some(1800)).expect("stores taller height");
    }
    derive::derive(&conn).expect("initial derive shows taller GroupB for both chapters");
    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004_B),
            in_entry("fan", GROUP_B),
            spare_in_entry("fan", C004_A),
            spare_in_entry("fan", GROUP_A),
        ]
    );

    let (c004_a, c004_b) = (digest_named(&conn, C004_A), digest_named(&conn, C004_B));
    let (c005_a, c005_b) = (digest_named(&conn, GROUP_A), digest_named(&conn, GROUP_B));
    crate::copies::put_pick(&conn, &c004_a, None, std::slice::from_ref(&c004_b))
        .expect("picks shorter c004");
    derive::derive(&conn).expect("derives with c004 pick");
    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004_A),
            in_entry("fan", GROUP_B),
            spare_in_entry("fan", C004_B),
            spare_in_entry("fan", GROUP_A),
        ]
    );

    crate::copies::put_pick(&conn, &c005_a, None, std::slice::from_ref(&c005_b))
        .expect("picks shorter c005");
    derive::derive(&conn).expect("derives with scoped c005 pick");
    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004_A),
            in_entry("fan", GROUP_A),
            spare_in_entry("fan", C004_B),
            spare_in_entry("fan", GROUP_B),
        ],
        "picking c005 shows shorter c005 without changing c004"
    );
    assert!(
        crate::copies::picks(&conn)
            .expect("reads picks")
            .contains_key(&c004_a),
        "picking c005 keeps c004's pick"
    );

    // Higher copy_pick.id wins when two picks coexist, and a pick bypasses waits_on_a_pause.
    crate::copies::put_pick(&conn, &c005_b, None, &[]).expect("newer pick on c005 GroupB");
    derive::derive(&conn).expect("newer pick id wins");
    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004_A),
            in_entry("fan", GROUP_B),
            spare_in_entry("fan", C004_B),
            spare_in_entry("fan", GROUP_A),
        ]
    );

    let fan = crate::scan::roots(&conn)
        .expect("reads roots")
        .into_iter()
        .find(|root| root.path.ends_with("fan"))
        .expect("finds fan");
    crate::scan::pause(&conn, &[fan]).expect("pauses fan");
    conn.execute("DELETE FROM page_height WHERE sha256 = ?1", [&c005_b])
        .expect("forgets paused c005 GroupB height");
    crate::copies::put_pick(&conn, &c005_a, None, std::slice::from_ref(&c005_b))
        .expect("picks c005 GroupA while fan is paused and GroupB was shown");
    derive::derive(&conn).expect("pick bypasses waits_on_a_pause height hold");
    assert_eq!(
        held(&conn),
        [
            in_entry("fan", C004_A),
            in_entry("fan", GROUP_A),
            spare_in_entry("fan", C004_B),
            spare_in_entry("fan", GROUP_B),
        ]
    );

    // Verify picks_apply = true in waits_on_height via early_pass on an unmeasured 2-copy set.
    let early_tree = crate::tests::tempdir("chapter-copy-pick-early");
    write_archive_labelled(
        &early_tree.path().join("fan/S").join(GROUP_A),
        3,
        "jpg",
        "copy C",
    );
    write_archive_labelled(
        &early_tree.path().join("fan/S").join(GROUP_B),
        3,
        "jpg",
        "copy B",
    );
    let early_lib = Library::open_in_memory().expect("open");
    let early_conn = early_lib.conn();
    let root = super::super::tests::scanned_root(&early_conn, &early_tree.path().join("fan"), None);
    for name in [GROUP_A, GROUP_B] {
        let rel = format!("S/{name}");
        let sha = taiyaku_read::member_digest(&root.path.join(&rel)).expect("hashes");
        early_conn
            .execute(
                "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
                rusqlite::params![sha, root.id, rel],
            )
            .expect("records digest");
    }
    let ea = digest_named(&early_conn, GROUP_A);
    let eb = digest_named(&early_conn, GROUP_B);
    copy_pair(&early_conn, GROUP_A, GROUP_B, 0.8, 8, 8);
    crate::copies::put_height(&early_conn, &ea, Some(1600)).expect("measures GroupA only");
    crate::copies::put_pick(&early_conn, &ea, None, std::slice::from_ref(&eb))
        .expect("picks GroupA");
    let setup = super::super::setup(&early_conn, &[]).expect("setup");
    let outcome = super::super::fill::early_pass(
        &early_conn,
        derive::Documents::Skip,
        &setup,
        &crate::progress::Unwatched,
    )
    .expect("early pass");
    assert_eq!(
        outcome,
        crate::progress::Outcome::Done(1),
        "picked 2-copy chapter set does not wait on unmeasured copy's height"
    );
}

#[test]
fn hand_placement_ignores_joined_copy_hand_volume_and_range_volume_targets() {
    // 1. A chapter file carrying a stale `volume_hand` from before it was renamed to a
    // chapter (grouped into v01 by name) must not override the target's effective volume.
    let tree = crate::tests::tempdir("hand-placement-stale-chapter-volume-hand");
    write_archive_labelled(&tree.path().join("raw/S/S v01.cbz"), 3, "jpg", "s-v01");
    write_archive_labelled(&tree.path().join("alt/S/S v02.cbz"), 3, "jpg", "s-v02");
    archives(tree.path(), &["fan/S/S - c001.cbz"], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    let alt_root = shelved_in(&conn, tree.path(), "alt", &["Manga"], Some("alt"));
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    let alt_work: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN edition e ON e.work_id = w.id
              WHERE e.key = 'alt'",
            [],
            |r| r.get(0),
        )
        .expect("finds alt work");
    conn.execute(
        "UPDATE work SET volume_hand = 2.0 WHERE id = ?1",
        [alt_work],
    )
    .expect("sets volume_hand 2.0 on alt while it was a volume");
    std::fs::rename(
        tree.path().join("alt/S/S v02.cbz"),
        tree.path().join("alt/S/S - v01 c002.cbz"),
    )
    .expect("renames alt to a chapter of S v01");
    crate::scan::scan_root(&conn, &alt_root).expect("rescans alt");
    matching_off(&conn, "Manga");
    let c001 = digest_named(&conn, "S - c001.cbz");
    crate::chapter_placements::put(&conn, &c001, "S", 1.0, None)
        .expect("hand-places c001 into S v01");

    let report = derive::derive(&conn).expect("derives with chapter carrying stale volume_hand");
    assert_eq!(
        report.chapters_by_hand, 1,
        "chapter S - v01 c002's stale volume_hand must not replace S v01's effective volume 1.0"
    );
    assert!(
        members_by_work(&conn).contains(&on_work("S", Some(1.0), "fan", "S - c001.cbz")),
        "c001 lands in S v01"
    );

    // 2. A range volume (`through.is_some()`) must not accept a hand placement targeting its start volume.
    let (_range_tree, range_lib) = shelf(
        "hand-placement-range-target",
        &["raw/S/S v01-03.cbz", "fan/S/S - c001.cbz"],
    );
    let range_conn = range_lib.conn();
    let range_c001 = digest_named(&range_conn, "S - c001.cbz");
    crate::chapter_placements::put(&range_conn, &range_c001, "S", 1.0, None)
        .expect("targets start of range volume");
    let range_report = derive::derive(&range_conn).expect("derives against range volume");
    assert_eq!(range_report.chapters_by_hand, 0);
    assert_eq!(entry_of(&range_conn, "S"), ["S - c001.cbz"]);
}

#[test]
fn hand_placement_lone_chapter_follows_directory_and_excludes_disjoint_followers() {
    let tree = crate::tests::tempdir("hand-placement-libs-and-followers");
    archives(
        tree.path(),
        &[
            "raw/S/S v01.cbz",
            "raw/S/S v02.cbz",
            "fan/T/T - c001.cbz",
            "fan/T/T - c002.cbz",
            "shared/S/S - c009.cbz",
            "other/U/U - c001.cbz",
            "other/U/U - c002.cbz",
        ],
        3,
    );
    let c_a = "X - c001 [GroupA].cbz";
    let c_b = "X - c001 [GroupB].cbz";
    write_archive_labelled(&tree.path().join("fan/X").join(c_a), 3, "jpg", "copy A");
    write_archive_labelled(
        &tree.path().join("disjoint/X").join(c_b),
        3,
        "jpg",
        "copy B",
    );

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // RawLib reaches raw + fan + shared; SharedOnly reaches shared + other;
    // FanOnly reaches fan + disjoint (disjoint from RawLib!).
    shelved_in(&conn, tree.path(), "raw", &["RawLib"], None);
    shelved_in(
        &conn,
        tree.path(),
        "fan",
        &["RawLib", "FanOnly"],
        Some("fan"),
    );
    shelved_in(
        &conn,
        tree.path(),
        "shared",
        &["RawLib", "SharedOnly"],
        Some("shared"),
    );
    shelved_in(&conn, tree.path(), "other", &["SharedOnly"], Some("other"));
    shelved_in(
        &conn,
        tree.path(),
        "disjoint",
        &["FanOnly"],
        Some("disjoint"),
    );
    derive::derive(&conn).expect("initial derive");

    // Anchor S - c009 into S v01 so S v01 holds a chapter file reaching SharedOnly
    // while S v01.cbz itself reaches only RawLib.
    paired(&conn, "S - c009.cbz", "S v01.cbz", 0.95);
    // Copy-pair X - c001 GroupA (RawLib+FanOnly) and GroupB (FanOnly).
    copy_pair(&conn, c_a, c_b, 0.85, 8, 8);
    // Competing anchor for GroupA into S v02; hand placement into S v01 must override it.
    paired(&conn, c_a, "S v02.cbz", 0.95);

    let t_c001 = digest_named(&conn, "T - c001.cbz");
    let u_c001 = digest_named(&conn, "U - c001.cbz");
    let x_a = digest_named(&conn, c_a);
    crate::chapter_placements::put(&conn, &t_c001, "S", 1.0, None)
        .expect("places lone T - c001 into S v01");
    crate::chapter_placements::put(&conn, &u_c001, "S", 1.0, None)
        .expect("places disjoint U - c001 into S v01");
    crate::chapter_placements::put(&conn, &x_a, "S", 1.0, None)
        .expect("places X - c001 GroupA into S v01");

    derive::derive(&conn).expect("derives with hand placements");

    let members = members_by_work(&conn);
    // Lone T - c001 shares RawLib with S v01.cbz -> T - c002 follows fan/T into S's entry.
    assert!(
        members.contains(&on_work("S", None, "fan", "T - c002.cbz")),
        "lone hand-placed chapter shares a library so directory follower T - c002 moves to S: {members:?}"
    );
    // U - c001 shares only SharedOnly with anchored S - c009, NOT with S v01.cbz (RawLib) ->
    // U - c002 must stay in U.
    assert!(
        members.contains(&on_work("U", None, "other", "U - c002.cbz")),
        "anchored chapter in target volume must not count as target volume library reach: {members:?}"
    );
    // GroupB in FanOnly shares no library with S v01.cbz (RawLib) -> must NOT follow GroupA.
    assert!(
        members.contains(&on_work("X", None, "disjoint", c_b)),
        "disjoint-library copy mate GroupB must not follow hand-placed GroupA: {members:?}"
    );

    // Same-library copy mate DOES follow hand placement even when hand-placed chapter also
    // holds a competing page anchor into S v02.
    let tree2 = crate::tests::tempdir("hand-placement-beats-competing-anchor");
    archives(tree2.path(), &["raw/S/S v01.cbz", "raw/S/S v02.cbz"], 3);
    let f_a = "S - c001 [GroupA].cbz";
    let f_b = "S - c001 [GroupB].cbz";
    write_archive_labelled(&tree2.path().join("fan/S").join(f_a), 3, "jpg", "copy A");
    write_archive_labelled(&tree2.path().join("fan/S").join(f_b), 3, "jpg", "copy B");
    let (_t2, lib2) = walked(tree2);
    let c2 = lib2.conn();
    let fa_sha = digest_named(&c2, f_a);
    let fb_sha = digest_named(&c2, f_b);
    crate::copies::put_height(&c2, &fa_sha, Some(1600)).expect("GroupA height");
    crate::copies::put_height(&c2, &fb_sha, Some(1800)).expect("GroupB height");
    copy_pair(&c2, f_a, f_b, 0.85, 8, 8);
    paired(&c2, f_a, "S v02.cbz", 0.95);
    crate::chapter_placements::put(&c2, &fa_sha, "S", 1.0, None)
        .expect("hand-places GroupA into S v01 despite anchor into S v02");
    derive::derive(&c2).expect("derives");
    assert_eq!(
        held(&c2),
        [
            in_volume(1.0, "fan", f_b),
            spare_in_volume(1.0, "fan", f_a),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
        ],
        "GroupB follows hand-placed GroupA into S v01 without competing anchor into S v02 blocking it"
    );
}

#[test]
fn hand_placement_records_best_qualifying_anchor_and_spare_offset() {
    let tree = crate::tests::tempdir("hand-placement-best-pair");
    write_archive_labelled(&tree.path().join("raw/S/S v01.cbz"), 30, "jpg", "v01 main");
    write_archive_labelled(&tree.path().join("raw/S/S v02.cbz"), 30, "jpg", "v02 main");
    write_archive_labelled(
        &tree.path().join("raw2/S/S v01 [Low].cbz"),
        30,
        "jpg",
        "v01 low",
    );
    write_archive_labelled(
        &tree.path().join("off/S/S v01 [Off].cbz"),
        30,
        "jpg",
        "v01 off",
    );
    write_archive_labelled(&tree.path().join("ch/S/S - c001.cbz"), 10, "jpg", "c001");
    write_archive_labelled(&tree.path().join("fan/S/S - c002.cbz"), 10, "jpg", "c002");

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "raw2", &["Manga"], Some("raw2"));
    shelved_in(&conn, tree.path(), "off", &["OffLib"], Some("off"));
    shelved_in(&conn, tree.path(), "ch", &["Manga"], Some("raw"));
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    let v01_sha = digest_named(&conn, "S v01.cbz");
    let v01_low_sha = digest_named(&conn, "S v01 [Low].cbz");
    let v01_off_sha = digest_named(&conn, "S v01 [Off].cbz");
    let v02_sha = digest_named(&conn, "S v02.cbz");
    let c001_sha = digest_named(&conn, "S - c001.cbz");

    // Disable OffLib matching; v01 [Low] (Manga) and v01 [Off] (OffLib) are in S v01 by name.
    matching_off(&conn, "OffLib");

    let pair = |other: &str, c: f64, chapter_slots: u32, vol_range: (u32, u32)| NewChapterPair {
        kind: Kind::Volume,
        chapter: c001_sha.clone(),
        other: other.to_owned(),
        c,
        long_paired: 10,
        span: 10,
        chapter_slots,
        other_slots: 30,
        chapter_pages: 10,
        other_pages: 30,
        floor: None,
        runs: vec![(
            PageRange::new(0, 9),
            PageRange::new(vol_range.0, vol_range.1),
        )],
        volume_pages: None,
    };
    // Only v01 (c=0.92 >= IN_VOLUME_BAR, runs 5..=14) qualifies:
    // - v01 [Low] has chapter_slots = 4 < MIN_SLOTS (fails anchors()) despite higher c=0.97
    // - v01 [Off] is in OffLib with matching off despite higher c=0.98
    // - v02 belongs to a different target volume despite higher c=0.99
    chapter_matches::store(
        &conn,
        &c001_sha,
        &[
            pair(&v01_sha, 0.92, 10, (5, 14)),
            pair(&v01_low_sha, 0.97, 4, (12, 21)),
            pair(&v01_off_sha, 0.98, 10, (15, 24)),
            pair(&v02_sha, 0.99, 10, (20, 29)),
        ],
        &[
            v01_sha.as_str(),
            v01_low_sha.as_str(),
            v01_off_sha.as_str(),
            v02_sha.as_str(),
        ],
        &mark(VERSION),
    )
    .expect("stores c001 pairs");
    // Another chapter paired with S v01 at higher C (runs 18..=27) must not match c001.
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.99,
        &[((0, 9), (18, 27))],
        (10, 30),
    );

    crate::chapter_placements::put(&conn, &c001_sha, "S", 1.0, None)
        .expect("hand-places c001 into S v01");
    derive::derive(&conn).expect("derives hand placement with qualifying pair");

    let c001_spare = spare_columns(&conn)
        .into_iter()
        .find(|row| row.0 == "S - c001.cbz")
        .expect("c001 filed as spare on S v01 raw edition");
    assert_eq!(
        c001_spare.4, 5,
        "c001 spare pages_before must come from qualifying pair (5..=14)"
    );
}

#[test]
fn hand_placement_resolves_volume_hand_on_joined_volume_where_same_key_guest_won_on_height() {
    use super::super::copy_sets::tests::{paired as volumes_paired, shelved};

    let tree = crate::tests::tempdir("hand-placement-joined-guest-volume-hand");
    let c001 = format!("{SPACED} - c001.cbz");
    let (host, guest) = (
        format!("{SPACED} v01.cbz"),
        format!("{UNDERSCORED} v01.cbz"),
    );
    write_sized(
        &tree.path().join(format!("a/{SPACED}/{host}")),
        &[SINGLE; 3],
        1,
    );
    write_sized(
        &tree.path().join(format!("b/{UNDERSCORED}/{guest}")),
        &[(200, 320); 3],
        2,
    );
    write_sized(
        &tree.path().join(format!("fan/{SPACED}/{c001}")),
        &[SINGLE; 3],
        3,
    );

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for name in ["a", "b"] {
        shelved(&conn, tree.path(), name, &["Manga"], Some(("raw", "raw")));
    }
    shelved(&conn, tree.path(), "fan", &["Manga"], Some(("fan", "fan")));
    derive::derive(&conn).expect("initial derive");

    let (host_sha, guest_sha) = (digest_named(&conn, &host), digest_named(&conn, &guest));
    for digest in [&host_sha, &guest_sha] {
        read_whole(&conn, digest);
    }
    let pair = volumes_paired(&conn, &host_sha, &guest_sha, 0.97);
    derive::derive(&conn).expect("derives the join");

    assert_eq!(
        (
            members_by_work(&conn)
                .into_iter()
                .filter(|(_, volume, ..)| volume.is_some())
                .collect::<Vec<_>>(),
            spares_found(&conn),
        ),
        (
            vec![on_work(SPACED, Some(1.0), "raw", &guest)],
            vec![(host.clone(), "content".to_owned(), Some(pair))],
        ),
        "the fixture: taller same-key guest is shown on the joined edition, host is spare"
    );

    let renumbered = conn
        .execute(
            "UPDATE work SET volume_hand = 2.0, volume = 2.0
              WHERE id = (SELECT work_id FROM edition WHERE joined_by = ?1)",
            [pair],
        )
        .expect("sets volume_hand 2.0 on joined work");
    assert_eq!(renumbered, 1);
    derive::derive(&conn).expect("derives the hand volume");

    let c001_sha = digest_named(&conn, &c001);
    crate::chapter_placements::put(&conn, &c001_sha, SPACED, 2.0, None)
        .expect("hand-places c001 into renumbered joined volume");
    let report = derive::derive(&conn).expect("derives hand placement");

    assert_eq!(
        report.chapters_by_hand, 1,
        "hand placement resolves against volume_hand on joined volume where guest won on height"
    );
    assert!(
        members_by_work(&conn).contains(&on_work(SPACED, Some(2.0), "fan", &c001)),
        "c001 lands in the volume_hand-renumbered joined work"
    );
    assert!(
        entry_of(&conn, SPACED).is_empty(),
        "c001 leaves its chapter entry"
    );
}

fn write_unanchored_chapter(tree: &std::path::Path, rel_path: &str, height: u32, seed: u32) {
    write_sized(&tree.join(rel_path), &[(100, height); 3], seed * 10);
}

fn link_copy(conn: &Connection, a: &str, b: &str) {
    copy_pair(
        conn,
        a,
        b,
        chapter_matches::COPY_BAR,
        chapter_matches::MIN_SLOTS,
        chapter_matches::MIN_SLOTS,
    );
}

fn library_id_named(conn: &Connection, name: &str) -> i64 {
    conn.query_row("SELECT id FROM library WHERE name = ?1", [name], |r| {
        r.get(0)
    })
    .expect("reads library id")
}

#[test]
fn unanchored_copy_link_merges_two_series_into_larger_loose_count_and_folds_copy() {
    let tree = crate::tests::tempdir("unanchored-copy-merge-larger");
    write_unanchored_chapter(
        tree.path(),
        "a/Series Alpha/Series Alpha - c001.cbz",
        180,
        1,
    );
    write_unanchored_chapter(
        tree.path(),
        "a/Series Alpha/Series Alpha - c002.cbz",
        160,
        2,
    );
    write_unanchored_chapter(
        tree.path(),
        "a/Series Alpha/Series Alpha - c003.cbz",
        160,
        3,
    );
    write_unanchored_chapter(tree.path(), "b/Series Beta/Series Beta - c001.cbz", 160, 4);

    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Series Alpha - c001.cbz", "Series Beta - c001.cbz");
    let report = derive::derive(&conn).expect("derives merged unanchored copy");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Series Alpha", None, "fan", "Series Alpha - c001.cbz"),
            on_work("Series Alpha", None, "fan", "Series Alpha - c002.cbz"),
            on_work("Series Alpha", None, "fan", "Series Alpha - c003.cbz"),
        ],
        "all chapters land in Series Alpha's entry with c001 folded to one shown member"
    );
    assert_eq!(
        spares_found(&conn),
        [("Series Beta - c001.cbz".to_owned(), "name".to_owned(), None)],
        "Series Beta's c001 folds as a spare of Series Alpha's taller c001"
    );
    assert!(entry_of(&conn, "Series Beta").is_empty());
    assert_eq!(report.chapters_in_entries, 4);
    assert_eq!((report.merged, report.spares), (2, 1));

    let (commits, second) = commits_during(&mut conn, derive::derive);
    assert_eq!(second.expect("second derive").chapters_in_entries, 4);
    assert_eq!(commits, 0, "second derive writes nothing");
}

#[test]
fn unanchored_copy_link_tie_breaks_lexicographically_by_series_name() {
    let tree = crate::tests::tempdir("unanchored-copy-lex-tie");
    write_unanchored_chapter(tree.path(), "a/Zeta Series/Zeta Series - c001.cbz", 160, 1);
    write_unanchored_chapter(tree.path(), "a/Zeta Series/Zeta Series - c002.cbz", 160, 2);
    write_unanchored_chapter(
        tree.path(),
        "b/Alpha Series/Alpha Series - c001.cbz",
        180,
        3,
    );
    write_unanchored_chapter(
        tree.path(),
        "b/Alpha Series/Alpha Series - c002.cbz",
        160,
        4,
    );

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Zeta Series - c001.cbz", "Alpha Series - c001.cbz");
    derive::derive(&conn).expect("derives lexicographical tie-break");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Alpha Series", None, "fan", "Alpha Series - c001.cbz"),
            on_work("Alpha Series", None, "fan", "Alpha Series - c002.cbz"),
            on_work("Alpha Series", None, "fan", "Zeta Series - c002.cbz"),
        ],
        "lexicographically smallest series name wins a loose-count tie"
    );
    assert_eq!(
        spares_found(&conn),
        [("Zeta Series - c001.cbz".to_owned(), "name".to_owned(), None)]
    );
    assert!(entry_of(&conn, "Zeta Series").is_empty());
}

#[test]
fn unanchored_copy_link_prefers_single_volume_bearing_series_over_larger_loose_count() {
    let tree = crate::tests::tempdir("unanchored-copy-vol-wins");
    write_unanchored_chapter(
        tree.path(),
        "raw/Small Vol Series/Small Vol Series v01.cbz",
        160,
        1,
    );
    write_unanchored_chapter(
        tree.path(),
        "a/Small Vol Series/Small Vol Series - c050.cbz",
        180,
        2,
    );
    for (idx, chapter) in (50..=54).enumerate() {
        write_unanchored_chapter(
            tree.path(),
            &format!("b/Big Loose Series/Big Loose Series - c{chapter:03}.cbz"),
            160,
            10 + idx as u32,
        );
    }

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(
        &conn,
        "Small Vol Series - c050.cbz",
        "Big Loose Series - c050.cbz",
    );
    derive::derive(&conn).expect("derives volume-bearing merge");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work(
                "Small Vol Series",
                None,
                "fan",
                "Big Loose Series - c051.cbz"
            ),
            on_work(
                "Small Vol Series",
                None,
                "fan",
                "Big Loose Series - c052.cbz"
            ),
            on_work(
                "Small Vol Series",
                None,
                "fan",
                "Big Loose Series - c053.cbz"
            ),
            on_work(
                "Small Vol Series",
                None,
                "fan",
                "Big Loose Series - c054.cbz"
            ),
            on_work(
                "Small Vol Series",
                None,
                "fan",
                "Small Vol Series - c050.cbz"
            ),
            on_work(
                "Small Vol Series",
                Some(1.0),
                "raw",
                "Small Vol Series v01.cbz"
            ),
        ],
        "single volume-bearing series wins over larger loose-only series"
    );
    assert_eq!(
        spares_found(&conn),
        [(
            "Big Loose Series - c050.cbz".to_owned(),
            "name".to_owned(),
            None
        )]
    );
    assert!(entry_of(&conn, "Big Loose Series").is_empty());
}

#[test]
fn unanchored_copy_link_two_volume_bearing_series_uses_strict_majority_and_skips_tie() {
    // (a) Strict majority: Series A has 2 cross-origin linked chapters (one to B, one to C) vs B's 1.
    let tree = crate::tests::tempdir("unanchored-copy-two-vol-majority");
    write_unanchored_chapter(tree.path(), "raw/Series A/Series A v01.cbz", 160, 1);
    write_unanchored_chapter(tree.path(), "raw/Series B/Series B v01.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "a/Series A/Series A - c001.cbz", 180, 3);
    write_unanchored_chapter(tree.path(), "a/Series A/Series A - c002.cbz", 180, 4);
    write_unanchored_chapter(tree.path(), "b/Series B/Series B - c001.cbz", 160, 5);
    write_unanchored_chapter(tree.path(), "c/Series C/Series C - c002.cbz", 160, 6);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "c", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Series A - c001.cbz", "Series B - c001.cbz");
    link_copy(&conn, "Series A - c002.cbz", "Series C - c002.cbz");
    derive::derive(&conn).expect("derives strict majority merge");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Series A", None, "fan", "Series A - c001.cbz"),
            on_work("Series A", None, "fan", "Series A - c002.cbz"),
            on_work("Series A", Some(1.0), "raw", "Series A v01.cbz"),
            on_work("Series B", Some(1.0), "raw", "Series B v01.cbz"),
        ],
        "volume-bearing series with strict majority of cross-origin linked chapters wins"
    );
    assert_eq!(
        spares_found(&conn),
        [
            ("Series B - c001.cbz".to_owned(), "name".to_owned(), None),
            ("Series C - c002.cbz".to_owned(), "name".to_owned(), None),
        ]
    );
    assert!(entry_of(&conn, "Series B").is_empty());
    assert!(entry_of(&conn, "Series C").is_empty());

    // (b) 1 vs 1 tie between two volume-bearing series skips the merge.
    let tree = crate::tests::tempdir("unanchored-copy-two-vol-tie");
    write_unanchored_chapter(tree.path(), "raw/Series A/Series A v01.cbz", 160, 1);
    write_unanchored_chapter(tree.path(), "raw/Series B/Series B v01.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "a/Series A/Series A - c001.cbz", 180, 3);
    write_unanchored_chapter(tree.path(), "b/Series B/Series B - c001.cbz", 160, 4);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Series A - c001.cbz", "Series B - c001.cbz");
    derive::derive(&conn).expect("derives tied volume-bearing component");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Series A", None, "fan", "Series A - c001.cbz"),
            on_work("Series A", Some(1.0), "raw", "Series A v01.cbz"),
            on_work("Series B", None, "fan", "Series B - c001.cbz"),
            on_work("Series B", Some(1.0), "raw", "Series B v01.cbz"),
        ],
        "1 vs 1 tie between volume-bearing series moves nothing"
    );
    assert!(spares_found(&conn).is_empty());
}

#[test]
fn unanchored_copy_link_respects_rule_hold_and_skips_conflicting_rule_holds() {
    // (a) Unique held_by_rule series wins even with fewer loose chapters.
    let tree = crate::tests::tempdir("unanchored-copy-rule-wins");
    write_unanchored_chapter(tree.path(), "a/Held Series/Held Series - c001.cbz", 180, 1);
    write_unanchored_chapter(tree.path(), "b/Free Series/Free Series - c001.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "b/Free Series/Free Series - c002.cbz", 160, 3);
    write_unanchored_chapter(tree.path(), "b/Free Series/Free Series - c003.cbz", 160, 4);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         VALUES (10, ?1, 'prefix', 'Held Series/Held Series - c001.cbz', 'path', 'Held Series')",
        [root_a.id],
    )
    .expect("inserts literal series rule");
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Held Series - c001.cbz", "Free Series - c001.cbz");
    derive::derive(&conn).expect("derives rule-held merge");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Held Series", None, "fan", "Free Series - c002.cbz"),
            on_work("Held Series", None, "fan", "Free Series - c003.cbz"),
            on_work("Held Series", None, "fan", "Held Series - c001.cbz"),
        ],
        "unique rule-held series wins even with fewer loose chapters"
    );
    assert_eq!(
        spares_found(&conn),
        [("Free Series - c001.cbz".to_owned(), "name".to_owned(), None)]
    );
    assert!(entry_of(&conn, "Free Series").is_empty());

    // (b) Two origins carrying different held_by_rule series skip the merge.
    let tree = crate::tests::tempdir("unanchored-copy-rule-conflict");
    write_unanchored_chapter(tree.path(), "a/Held Alpha/Held Alpha - c001.cbz", 180, 1);
    write_unanchored_chapter(tree.path(), "a/Held Alpha/Held Alpha - c002.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "b/Held Beta/Held Beta - c001.cbz", 160, 3);
    write_unanchored_chapter(tree.path(), "b/Held Beta/Held Beta - c002.cbz", 160, 4);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    let root_b = shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         VALUES (10, ?1, 'prefix', 'Held Alpha/Held Alpha - c001.cbz', 'path', 'Held Alpha'),
                (11, ?2, 'prefix', 'Held Beta/Held Beta - c001.cbz', 'path', 'Held Beta')",
        rusqlite::params![root_a.id, root_b.id],
    )
    .expect("inserts conflicting literal series rules");
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Held Alpha - c001.cbz", "Held Beta - c001.cbz");
    derive::derive(&conn).expect("derives conflicting rule-held component");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Held Alpha", None, "fan", "Held Alpha - c001.cbz"),
            on_work("Held Alpha", None, "fan", "Held Alpha - c002.cbz"),
            on_work("Held Beta", None, "fan", "Held Beta - c001.cbz"),
            on_work("Held Beta", None, "fan", "Held Beta - c002.cbz"),
        ],
        "conflicting rule-held origins skip the merge including unheld siblings"
    );
    assert!(spares_found(&conn).is_empty());
}

#[test]
fn unanchored_copy_link_refuses_admin_held_source_and_destination_entries() {
    // (a) Chapters in a series_id_hand entry never move and never act as magnets.
    let tree = crate::tests::tempdir("unanchored-copy-admin-source");
    write_unanchored_chapter(tree.path(), "a/Held Big/Held Big - c001.cbz", 180, 1);
    write_unanchored_chapter(tree.path(), "a/Held Big/Held Big - c002.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "a/Held Big/Held Big - c003.cbz", 160, 3);
    write_unanchored_chapter(
        tree.path(),
        "b/Unheld Small/Unheld Small - c001.cbz",
        160,
        4,
    );

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // Place Unheld Small in a different reaching library set so ("Held Big", "1,2")
    // does not exist in held_addresses and only step 2's kept_by_hand check blocks pulling it.
    shelved_in(&conn, tree.path(), "a", &["Lib1"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Lib1", "Lib2"], Some("fan"));
    derive::derive(&conn).expect("initial derive");
    assert_eq!(
        conn.execute(
            "UPDATE work SET series_id_hand = series_id
              WHERE chapter_entry = 1
                AND series_id = (SELECT id FROM series WHERE sort_title = 'Held Big')",
            [],
        )
        .expect("marks Held Big entry by hand"),
        1
    );
    link_copy(&conn, "Held Big - c001.cbz", "Unheld Small - c001.cbz");
    derive::derive(&conn).expect("derives with admin-held larger entry");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Held Big", None, "fan", "Held Big - c001.cbz"),
            on_work("Held Big", None, "fan", "Held Big - c002.cbz"),
            on_work("Held Big", None, "fan", "Held Big - c003.cbz"),
            on_work("Unheld Small", None, "fan", "Unheld Small - c001.cbz"),
        ],
        "admin-held entry neither moves nor pulls another series into itself"
    );
    assert!(spares_found(&conn).is_empty());

    // Admin-held smaller entry linked to a volume-bearing series must not move either.
    let tree = crate::tests::tempdir("unanchored-copy-admin-source-vs-vol");
    write_unanchored_chapter(tree.path(), "raw/Vol Series/Vol Series v01.cbz", 160, 1);
    write_unanchored_chapter(tree.path(), "a/Vol Series/Vol Series - c001.cbz", 180, 2);
    write_unanchored_chapter(tree.path(), "b/Held Small/Held Small - c001.cbz", 160, 3);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    let root_b = shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");
    assert_eq!(
        conn.execute(
            "UPDATE work SET series_id_hand = series_id
              WHERE chapter_entry = 1
                AND series_id = (SELECT id FROM series WHERE sort_title = 'Held Small')",
            [],
        )
        .expect("marks Held Small entry by hand"),
        1
    );
    // Add a chapter after marking the entry so it is absent from hands.series
    // and only step 2's entry-level kept_by_hand guard keeps it from moving.
    write_unanchored_chapter(tree.path(), "b/Held Small/Held Small - c002.cbz", 160, 4);
    crate::scan::scan_root(&conn, &root_b).expect("scans new chapter into Held Small");
    link_copy(&conn, "Vol Series - c001.cbz", "Held Small - c001.cbz");
    derive::derive(&conn).expect("derives with admin-held smaller entry");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Held Small", None, "fan", "Held Small - c001.cbz"),
            on_work("Held Small", None, "fan", "Held Small - c002.cbz"),
            on_work("Vol Series", None, "fan", "Vol Series - c001.cbz"),
            on_work("Vol Series", Some(1.0), "raw", "Vol Series v01.cbz"),
        ],
        "admin-held entry never moves its held or newly scanned chapters into a volume-bearing series"
    );

    // (b) Unheld chapters refuse to move into a destination chapter entry with series_id_hand IS NOT NULL.
    let tree = crate::tests::tempdir("unanchored-copy-admin-dest");
    write_unanchored_chapter(tree.path(), "a/Alpha/Alpha - c001.cbz", 180, 1);
    write_unanchored_chapter(tree.path(), "a/Alpha/Alpha - c002.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "a/Alpha/Alpha - c003.cbz", 160, 3);
    write_unanchored_chapter(tree.path(), "b/Beta/Beta - c001.cbz", 160, 4);
    write_unanchored_chapter(tree.path(), "b/Alpha/Alpha - c099.cbz", 160, 5);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "a", &["Lib1"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Lib1", "Lib2"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    let lib1 = library_id_named(&conn, "Lib1");
    let lib2 = library_id_named(&conn, "Lib2");
    let both = format!("{lib1},{lib2}");
    assert_eq!(
        conn.execute(
            "UPDATE work SET series_id_hand = series_id
              WHERE chapter_entry = 1
                AND entry_libraries = ?1
                AND series_id = (SELECT id FROM series WHERE sort_title = 'Alpha')",
            [&both],
        )
        .expect("marks Alpha's Lib1+Lib2 entry by hand"),
        1
    );
    link_copy(&conn, "Alpha - c001.cbz", "Beta - c001.cbz");
    derive::derive(&conn).expect("derives with admin-held destination entry");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Alpha", None, "fan", "Alpha - c001.cbz"),
            on_work("Alpha", None, "fan", "Alpha - c002.cbz"),
            on_work("Alpha", None, "fan", "Alpha - c003.cbz"),
            on_work("Alpha", None, "fan", "Alpha - c099.cbz"),
            on_work("Beta", None, "fan", "Beta - c001.cbz"),
        ],
        "unheld chapter refuses to move into an admin-held destination entry"
    );
    assert!(spares_found(&conn).is_empty());
}

#[test]
fn unanchored_copy_link_preserves_reaching_library_sets_per_directory() {
    let tree = crate::tests::tempdir("unanchored-copy-reaching-libs");
    write_unanchored_chapter(tree.path(), "a/Big Alpha/Big Alpha - c001.cbz", 180, 1);
    write_unanchored_chapter(tree.path(), "a/Big Alpha/Big Alpha - c002.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "b/Small Beta/Small Beta - c001.cbz", 160, 3);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "a", &["Lib1"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Lib1", "Lib2"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    let lib1 = library_id_named(&conn, "Lib1");
    let lib2 = library_id_named(&conn, "Lib2");
    link_copy(&conn, "Big Alpha - c001.cbz", "Small Beta - c001.cbz");
    derive::derive(&conn).expect("derives merge across library sets");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Big Alpha", None, "fan", "Big Alpha - c001.cbz"),
            on_work("Big Alpha", None, "fan", "Big Alpha - c002.cbz"),
            on_work("Big Alpha", None, "fan", "Small Beta - c001.cbz"),
        ],
        "both directories merge into Big Alpha"
    );
    assert_eq!(
        entry_libraries_by_member(&conn),
        vec![
            ("Big Alpha - c001.cbz".to_owned(), Some(lib1.to_string())),
            ("Big Alpha - c002.cbz".to_owned(), Some(lib1.to_string())),
            (
                "Small Beta - c001.cbz".to_owned(),
                Some(format!("{lib1},{lib2}"))
            ),
        ],
        "each directory lands in the entry addressed by its own reaching library set"
    );
    assert!(entry_of(&conn, "Small Beta").is_empty());
}

#[test]
fn unanchored_copy_link_ignores_intra_series_duplicate_dirs_in_volume_tie_break() {
    let tree = crate::tests::tempdir("unanchored-copy-intra-series-vol-tie");
    write_unanchored_chapter(tree.path(), "raw/Series A/Series A v01.cbz", 160, 1);
    write_unanchored_chapter(tree.path(), "raw/Series B/Series B v01.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "a1/Series A/Series A - c001 [A1].cbz", 180, 3);
    write_unanchored_chapter(tree.path(), "a2/Series A/Series A - c001 [A2].cbz", 160, 4);
    write_unanchored_chapter(tree.path(), "a1/Series A/Series A - c002.cbz", 180, 5);
    write_unanchored_chapter(tree.path(), "b/Series B/Series B - c002.cbz", 160, 6);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "a1", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "a2", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(
        &conn,
        "Series A - c001 [A1].cbz",
        "Series A - c001 [A2].cbz",
    );
    link_copy(&conn, "Series A - c002.cbz", "Series B - c002.cbz");
    derive::derive(&conn).expect("derives with intra-series duplicate directories");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Series A", None, "fan", "Series A - c001 [A1].cbz"),
            on_work("Series A", None, "fan", "Series A - c002.cbz"),
            on_work("Series A", Some(1.0), "raw", "Series A v01.cbz"),
            on_work("Series B", None, "fan", "Series B - c002.cbz"),
            on_work("Series B", Some(1.0), "raw", "Series B v01.cbz"),
        ],
        "intra-series duplicate directories must not break a 1-to-1 cross-series tie"
    );
    assert_eq!(
        spares_found(&conn),
        [(
            "Series A - c001 [A2].cbz".to_owned(),
            "name".to_owned(),
            None
        )],
        "only Series A's intra-series c001 copy folds as a spare"
    );
}

#[test]
fn unanchored_copy_link_merges_into_lexicographically_later_larger_series() {
    let tree = crate::tests::tempdir("unanchored-copy-zeta-larger");
    write_unanchored_chapter(tree.path(), "a/Zeta Series/Zeta Series - c001.cbz", 180, 1);
    write_unanchored_chapter(tree.path(), "a/Zeta Series/Zeta Series - c002.cbz", 160, 2);
    write_unanchored_chapter(tree.path(), "a/Zeta Series/Zeta Series - c003.cbz", 160, 3);
    write_unanchored_chapter(
        tree.path(),
        "b/Alpha Series/Alpha Series - c001.cbz",
        160,
        4,
    );

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Zeta Series - c001.cbz", "Alpha Series - c001.cbz");
    derive::derive(&conn).expect("derives merged into larger later-named series");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Zeta Series", None, "fan", "Zeta Series - c001.cbz"),
            on_work("Zeta Series", None, "fan", "Zeta Series - c002.cbz"),
            on_work("Zeta Series", None, "fan", "Zeta Series - c003.cbz"),
        ],
        "larger loose count must win over lexicographically earlier name"
    );
    assert!(entry_of(&conn, "Alpha Series").is_empty());
}

#[test]
fn unanchored_copy_link_ignores_volume_less_standalone_work() {
    let tree = crate::tests::tempdir("unanchored-copy-volumeless-standalone");
    write_unanchored_chapter(
        tree.path(),
        "raw/Alpha Series/Alpha Series (Oneshot).cbz",
        160,
        1,
    );
    write_unanchored_chapter(
        tree.path(),
        "a/Alpha Series/Alpha Series - c001.cbz",
        160,
        2,
    );
    write_unanchored_chapter(tree.path(), "b/Zeta Series/Zeta Series - c001.cbz", 180, 3);
    write_unanchored_chapter(tree.path(), "b/Zeta Series/Zeta Series - c002.cbz", 160, 4);
    write_unanchored_chapter(tree.path(), "b/Zeta Series/Zeta Series - c003.cbz", 160, 5);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         VALUES (10, ?1, 'prefix', 'Alpha Series/', 'path', 'Alpha Series')",
        [root_raw.id],
    )
    .expect("gives the volume-less standalone work Alpha Series");
    derive::derive(&conn).expect("initial derive");

    let standalone_count: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM work w
               JOIN series s ON s.id = w.series_id
              WHERE s.sort_title = 'Alpha Series'
                AND w.chapter_entry = 0 AND w.volume IS NULL",
            [],
            |r| r.get(0),
        )
        .expect("counts volume-less standalone work");
    let works_dbg: Vec<(Option<String>, Option<f64>, bool)> = conn
        .prepare(
            "SELECT s.sort_title, w.volume, w.chapter_entry FROM work w
               LEFT JOIN series s ON s.id = w.series_id ORDER BY 1, 2, 3",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("debug works");
    assert_eq!(
        standalone_count, 1,
        "fixture needs a volume-less non-entry work: {works_dbg:?}"
    );

    link_copy(&conn, "Alpha Series - c001.cbz", "Zeta Series - c001.cbz");
    derive::derive(&conn).expect("derives with volume-less standalone work");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Alpha Series", None, "raw", "Alpha Series (Oneshot).cbz"),
            on_work("Zeta Series", None, "fan", "Zeta Series - c001.cbz"),
            on_work("Zeta Series", None, "fan", "Zeta Series - c002.cbz"),
            on_work("Zeta Series", None, "fan", "Zeta Series - c003.cbz"),
        ],
        "a volume-less standalone work must not make Alpha Series volume-bearing"
    );
}

#[test]
fn unanchored_copy_link_counts_volume_less_standalone_with_volume_hand_as_volume_bearing() {
    let tree = crate::tests::tempdir("unanchored-copy-volumeless-volume-hand");
    write_unanchored_chapter(
        tree.path(),
        "raw/Alpha Series/Alpha Series (Oneshot).cbz",
        160,
        1,
    );
    write_unanchored_chapter(
        tree.path(),
        "a/Alpha Series/Alpha Series - c001.cbz",
        160,
        2,
    );
    write_unanchored_chapter(tree.path(), "b/Zeta Series/Zeta Series - c001.cbz", 180, 3);
    write_unanchored_chapter(tree.path(), "b/Zeta Series/Zeta Series - c002.cbz", 160, 4);
    write_unanchored_chapter(tree.path(), "b/Zeta Series/Zeta Series - c003.cbz", 160, 5);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         VALUES (10, ?1, 'prefix', 'Alpha Series/', 'path', 'Alpha Series')",
        [root_raw.id],
    )
    .expect("gives the volume-less standalone work Alpha Series");
    derive::derive(&conn).expect("initial derive");

    let standalone_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w
               JOIN series s ON s.id = w.series_id
              WHERE s.sort_title = 'Alpha Series'
                AND w.chapter_entry = 0 AND w.volume IS NULL",
            [],
            |r| r.get(0),
        )
        .expect("finds volume-less standalone work");
    conn.execute(
        "UPDATE work SET volume_hand = 1.0 WHERE id = ?1",
        [standalone_id],
    )
    .expect("sets volume_hand on standalone work while leaving work.volume NULL");

    link_copy(&conn, "Alpha Series - c001.cbz", "Zeta Series - c001.cbz");
    derive::derive(&conn).expect("derives with volume_hand on volume-less standalone work");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Alpha Series", None, "fan", "Zeta Series - c001.cbz"),
            on_work("Alpha Series", None, "fan", "Zeta Series - c002.cbz"),
            on_work("Alpha Series", None, "fan", "Zeta Series - c003.cbz"),
            on_work(
                "Alpha Series",
                Some(1.0),
                "raw",
                "Alpha Series (Oneshot).cbz"
            ),
        ],
        "volume_hand on a volume-less standalone work must make Alpha Series volume-bearing"
    );
    assert!(entry_of(&conn, "Zeta Series").is_empty());
}

#[test]
fn unanchored_copy_link_merges_three_origins_sharing_one_copy_set() {
    let tree = crate::tests::tempdir("unanchored-copy-three-origins");
    write_unanchored_chapter(tree.path(), "a/Series One/Series One - c001.cbz", 160, 1);
    write_unanchored_chapter(tree.path(), "b/Series Two/Series Two - c001.cbz", 160, 2);
    write_unanchored_chapter(
        tree.path(),
        "c/Series Three/Series Three - c001.cbz",
        180,
        3,
    );
    write_unanchored_chapter(
        tree.path(),
        "c/Series Three/Series Three - c002.cbz",
        160,
        4,
    );
    write_unanchored_chapter(
        tree.path(),
        "c/Series Three/Series Three - c003.cbz",
        160,
        5,
    );

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "a", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "c", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    link_copy(&conn, "Series One - c001.cbz", "Series Two - c001.cbz");
    link_copy(&conn, "Series Two - c001.cbz", "Series Three - c001.cbz");
    derive::derive(&conn).expect("derives three-origin copy set");

    assert_eq!(
        members_by_work(&conn),
        [
            on_work("Series Three", None, "fan", "Series Three - c001.cbz"),
            on_work("Series Three", None, "fan", "Series Three - c002.cbz"),
            on_work("Series Three", None, "fan", "Series Three - c003.cbz"),
        ],
        "all three origins sharing one copy set merge into Series Three"
    );
    assert!(entry_of(&conn, "Series One").is_empty());
    assert!(entry_of(&conn, "Series Two").is_empty());
}

#[test]
fn unanchored_copy_link_refuses_empty_admin_held_destination_address() {
    let tree = crate::tests::tempdir("unanchored-copy-empty-held-dest");
    write_unanchored_chapter(tree.path(), "raw/Held Dest/Held Dest v01.cbz", 160, 1);
    write_unanchored_chapter(tree.path(), "a/Held Dest/Held Dest - c001.cbz", 180, 2);
    write_unanchored_chapter(tree.path(), "a/Keeper/Keeper v01.cbz", 160, 5);
    write_unanchored_chapter(
        tree.path(),
        "b/Held Dest/Held Dest - c001 [Lib2].cbz",
        160,
        3,
    );
    write_unanchored_chapter(
        tree.path(),
        "c/Unheld Source/Unheld Source - c001.cbz",
        160,
        4,
    );

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Lib1", "Lib2", "Lib3"], None);
    let root_a = shelved_in(&conn, tree.path(), "a", &["Lib1", "Lib3"], Some("fan"));
    shelved_in(&conn, tree.path(), "b", &["Lib2", "Lib3"], Some("fan"));
    shelved_in(&conn, tree.path(), "c", &["Lib1", "Lib3"], Some("fan"));
    derive::derive(&conn).expect("initial derive");

    let held_address = crate::chapter_entry::address(&[
        library_id_named(&conn, "Lib1"),
        library_id_named(&conn, "Lib3"),
    ]);
    assert_eq!(
        conn.execute(
            "UPDATE work SET series_id_hand = series_id
              WHERE chapter_entry = 1
                AND entry_libraries = ?1
                AND series_id = (SELECT id FROM series WHERE sort_title = 'Held Dest')",
            [&held_address],
        )
        .expect("holds Held Dest Lib1,Lib3 entry by hand"),
        1
    );
    std::fs::remove_file(tree.path().join("a/Held Dest/Held Dest - c001.cbz"))
        .expect("empties Held Dest Lib1 entry");
    crate::scan::scan_root(&conn, &root_a).expect("rescans emptied root");
    link_copy(
        &conn,
        "Held Dest - c001 [Lib2].cbz",
        "Unheld Source - c001.cbz",
    );
    derive::derive(&conn).expect("derives with empty admin-held destination address");

    let live_members: Vec<(String, Option<f64>, String, String)> = conn
        .prepare(
            "SELECT s.sort_title, w.volume, e.key, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
               JOIN series s ON s.id = w.series_id
              WHERE w.missing_since IS NULL
              ORDER BY 1, 2, 3, 4",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                let path: String = r.get(3)?;
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    super::super::chapter_tests::file_name(&path),
                ))
            })?
            .collect()
        })
        .expect("lists live members");
    assert_eq!(
        live_members,
        [
            on_work("Held Dest", None, "fan", "Held Dest - c001 [Lib2].cbz"),
            on_work("Held Dest", Some(1.0), "raw", "Held Dest v01.cbz"),
            on_work("Keeper", Some(1.0), "fan", "Keeper v01.cbz"),
            on_work("Unheld Source", None, "fan", "Unheld Source - c001.cbz"),
        ],
        "held_addresses alone must block moving into an emptied admin-held destination entry"
    );
}

#[test]
fn candidate_place_fallback_treats_integer_chapter_as_plain_not_extra() {
    let candidate = |chapter: f64| super::super::Candidate {
        path: String::new(),
        rel_path: String::new(),
        root_id: 1,
        sha256: String::new(),
        pages: 1,
        format: taiyaku_read::Format::Zip,
        chapter: Some(chapter),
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
        volume_hint: None,
        joined_by: None,
    };
    assert_eq!(
        super::candidate_place(&candidate(12.0)),
        Some(Place::Numbered {
            number: 12.0,
            extra: false,
        })
    );
    assert_eq!(
        super::candidate_place(&candidate(12.5)),
        Some(Place::Numbered {
            number: 12.5,
            extra: true,
        })
    );
}
