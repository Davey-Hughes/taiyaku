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
use super::super::rekey_tests::under;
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

/// A `volume` pair (100 slots against 300) from `chapter` to `volume` at `c`,
/// with `runs` (chapter pages to volume pages) and the page counts given,
/// stored with the chapter's lookup at [`VERSION`].
pub(in crate::derive) fn volume_pair_runs(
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
            long_paired: 100,
            span: span_at(100, c),
            chapter_slots: 100,
            other_slots: 300,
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

/// [`volume_pair`] at 100 slots against 300.
fn paired(conn: &Connection, chapter: &str, volume: &str, c: f64) {
    volume_pair(conn, chapter, volume, c, 100, 300);
}

/// The span of a volume over which a chapter paired whole scores `c`, so a
/// fixture's counts rank it as its C does. Under 100 slots, Cs a hundredth
/// apart can round to one span.
pub(crate) fn span_at(chapter_slots: u32, c: f64) -> u32 {
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let span = (f64::from(chapter_slots) / c).round() as u32;
    span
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
            span: span_at(chapter_slots, c),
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
    rescan(conn, "fan");
}

/// Walk `directory` again after changing a file in it.
fn rescan(conn: &Connection, directory: &str) {
    let root = crate::scan::roots(conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with(directory))
        .expect(directory);
    crate::scan::scan_root(conn, &root).expect("walks the directory again");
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

const C006: &str = "S - c006.cbz";

/// v01 and three chapters its pages place in it under `fan`, c004 and c006
/// one file each and c005 two copies, every file in libraries A and B but
/// those two: GroupA's, the taller and so the one shown, in the libraries
/// `fan_a` names, and GroupB's in those `fan_b` names. The pairs have not
/// been derived.
fn c005_in_two_copies(
    label: &str,
    fan_a: &[&str],
    fan_b: &[&str],
) -> (crate::tests::TempDir, Library) {
    let v01 = "S v01.cbz";
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    archives(
        tree.path(),
        &["fan/S/S - c004.cbz", "fan/S/S - c006.cbz"],
        3,
    );
    write_follow_copies(tree.path(), "fanA", "fanB");
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["A", "B"], None);
        shelved_in(&conn, tree.path(), "fan", &["A", "B"], Some("fan"));
        shelved_in(&conn, tree.path(), "fanA", fan_a, Some("fan"));
        shelved_in(&conn, tree.path(), "fanB", fan_b, Some("fan"));
        derive::derive(&conn).expect("derives before pairing");
        for (chapter, pages) in [
            (C004, (0, 2)),
            (GROUP_A, (4, 6)),
            (GROUP_B, (4, 6)),
            (C006, (8, 10)),
        ] {
            volume_pair_runs(&conn, chapter, v01, 0.95, &[((0, 2), pages)], (3, 14));
        }
        copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
        copy_heights(&conn, (1800, 1600));
    }
    (tree, library)
}

/// The page heights of GroupA's c005 and GroupB's, stored.
fn copy_heights(conn: &Connection, (group_a, group_b): (u32, u32)) {
    for (name, height) in [(GROUP_A, group_a), (GROUP_B, group_b)] {
        crate::copies::put_height(conn, &digest_named(conn, name), Some(height))
            .expect("stores the height");
    }
}

/// The files of v01's edition `key` an account holding only the library named
/// `library` reads, in order.
fn read_in(conn: &Connection, library: &str, key: &str) -> Vec<String> {
    let id: i64 = conn
        .query_row("SELECT id FROM library WHERE name = ?1", [library], |r| {
            r.get(0)
        })
        .expect("reads the library's id");
    let roots = crate::scan::roots(conn).expect("reads the directories");
    let slug: String = conn
        .query_row("SELECT slug FROM work WHERE volume = 1.0", [], |r| r.get(0))
        .expect("reads v01's slug");
    crate::browse::visible_members(
        conn,
        &crate::account::Access::roots(crate::reach::of_libraries(&roots, &[id])),
        &slug,
        Some(key),
    )
    .expect("reads the members")
    .remove(key)
    .unwrap_or_default()
    .into_iter()
    .filter(|member| member.visible)
    .map(|member| super::super::chapter_tests::file_name(&member.path))
    .collect()
}

/// The pages reader 1's place on `work` and their note open, as the server
/// answers them, the note not stale.
fn opened(conn: &Connection, work: i64) -> [Option<(String, i64)>; 2] {
    let places = crate::state::progress(conn, work, 1).expect("reads the place");
    let notes = crate::state::notes(conn, work, 1).expect("reads the notes");
    let ([place], [note]) = (places.as_slice(), notes.notes.as_slice()) else {
        panic!("one place and one note: {places:?} {notes:?}");
    };
    assert!(!note.stale, "the note's page is there: {note:?}");
    [
        page_at(conn, work, &place.edition, place.slot.into()),
        page_at(conn, work, &note.edition, note.slot.into()),
    ]
}

/// A chapter copy whose shown copy a library does not reach stays in the
/// volume's chapter edition, so that library reads its chapters in order there
/// (O768), and a place and a note on the copy open its page through each
/// change of the copy shown.
#[test]
fn a_library_that_does_not_reach_the_shown_copy_reads_its_chapters_in_order() {
    let (_tree, library) = c005_in_two_copies("placement-copy-in-order", &["A"], &["A", "B"]);
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives with taller GroupA");

    let beside = [
        in_volume(1.0, "fan", C004),
        in_volume(1.0, "fan", GROUP_A),
        in_volume(1.0, "fan", GROUP_B),
        in_volume(1.0, "fan", C006),
        in_volume(1.0, "raw", "S v01.cbz"),
    ];
    assert_eq!(held(&conn), beside, "one edition holds every chapter");
    assert_eq!(report.copy_editions, 0, "and none is a copy of it");
    assert_eq!(read_in(&conn, "B", "fan"), [C004, GROUP_B, C006]);
    assert_eq!(read_in(&conn, "A", "fan"), [C004, GROUP_A, GROUP_B, C006]);

    let work = work_of(&conn, 1.0);
    let page = Some((GROUP_B.to_owned(), 1));
    assert_eq!(
        page_at(&conn, work, "fan", 7),
        page,
        "the fixture: slot 7 is GroupB's second page"
    );
    a_place_and_a_note(&conn, work, "fan", 7);
    copy_heights(&conn, (1600, 1800));

    derive::derive(&conn).expect("derives with taller GroupB");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", C004),
            in_volume(1.0, "fan", GROUP_B),
            in_volume(1.0, "fan", C006),
            spare_in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "raw", "S v01.cbz"),
        ],
        "A, the only library that reaches GroupA, also reaches GroupB"
    );
    assert_eq!(opened(&conn, work), [page.clone(), page.clone()]);
    copy_heights(&conn, (1800, 1600));

    derive::derive(&conn).expect("derives with taller GroupA again");

    assert_eq!(held(&conn), beside);
    assert_eq!(opened(&conn, work), [page.clone(), page]);
}

/// Two copies of c005 in the libraries reaching each, the libraries showing
/// each copy as an edition of its own, what each library reads in `fan`, and
/// whether GroupB's copy is an edition of its own.
struct Switched<'a> {
    fan_a: &'a [&'a str],
    fan_b: &'a [&'a str],
    showing: &'a [&'a str],
    reads: &'a [(&'a str, &'a [&'a str])],
    apart: bool,
}

/// A copy is an edition of its own where a library showing each copy reaches
/// it and every library reaching no other shown copy of its chapter shows each
/// copy too, so one with the switch off never loses the chapter from its place
/// (§5, O912); the switch of a library reaching only the copy shown moves
/// nothing.
#[test]
fn a_volumes_chapter_copy_is_set_apart_only_where_each_library_losing_it_shows_each_copy() {
    let both = &[C004, GROUP_A, GROUP_B, C006][..];
    let (first, second) = (&[C004, GROUP_A, C006][..], &[C004, GROUP_B, C006][..]);
    let neither = &[C004, C006][..];
    for (at, case) in [
        Switched {
            fan_a: &["A", "C"],
            fan_b: &["A", "B"],
            showing: &["A"],
            reads: &[("A", both), ("B", second), ("C", &[GROUP_A])],
            apart: false,
        },
        Switched {
            fan_a: &["A", "C"],
            fan_b: &["A", "B"],
            showing: &["B"],
            reads: &[("A", first), ("B", neither), ("C", &[GROUP_A])],
            apart: true,
        },
        Switched {
            fan_a: &["A", "C"],
            fan_b: &["A", "B"],
            showing: &["A", "B"],
            reads: &[("A", first), ("B", neither), ("C", &[GROUP_A])],
            apart: true,
        },
        Switched {
            fan_a: &["A", "C"],
            fan_b: &["A", "B"],
            showing: &["C"],
            reads: &[("A", both), ("B", second), ("C", &[GROUP_A])],
            apart: false,
        },
        Switched {
            fan_a: &["A", "B"],
            fan_b: &["A", "B"],
            showing: &["A"],
            reads: &[("A", first), ("B", first)],
            apart: true,
        },
        Switched {
            fan_a: &["A"],
            fan_b: &["A", "B", "D"],
            showing: &["B"],
            reads: &[("A", both), ("B", second), ("D", &[GROUP_B])],
            apart: false,
        },
        Switched {
            fan_a: &["A"],
            fan_b: &["A", "B", "D"],
            showing: &["B", "D"],
            reads: &[("A", first), ("B", neither), ("D", &[])],
            apart: true,
        },
    ]
    .into_iter()
    .enumerate()
    {
        let (_tree, library) = c005_in_two_copies(
            &format!("placement-copy-switches-{at}"),
            case.fan_a,
            case.fan_b,
        );
        let conn = library.conn();
        for showing in case.showing {
            show_each_copy(&conn, showing, true);
        }

        let report = derive::derive(&conn).expect("derives");

        let named = format!(
            "GroupA in {:?}, GroupB in {:?}, each copy shown in {:?}",
            case.fan_a, case.fan_b, case.showing
        );
        assert_eq!(report.copy_editions, usize::from(case.apart), "{named}");
        for &(reader, expected) in case.reads {
            assert_eq!(read_in(&conn, reader, "fan"), expected, "{reader}: {named}");
            let own: &[&str] = if case.apart && case.fan_b.contains(&reader) {
                &[GROUP_B]
            } else {
                &[]
            };
            assert_eq!(read_in(&conn, reader, "fan-2"), own, "{reader}: {named}");
        }
    }
}

/// The switch turned off again puts a volume's chapter copy back in its
/// chapter edition (§5): a member where a library does not reach the copy
/// shown, its spare otherwise. A place and a note made on the copy's own
/// edition go with it where it is a member, and stay in that edition once the
/// copy is set apart again: the place opens the same page of the copy shown
/// there, and the note stands on that page, stale, as its own page is another
/// file's. With the switch off once more both open their own page. Where the copy
/// is a spare they wait on its key, and open their page once that is back.
#[test]
fn a_volumes_chapter_copy_goes_back_into_its_edition_with_the_switch_off_again() {
    for (label, fan_a) in [("beside", &["A"][..]), ("spare", &["A", "B"][..])] {
        let (_tree, library) = c005_in_two_copies(
            &format!("placement-copy-off-again-{label}"),
            fan_a,
            &["A", "B"],
        );
        let conn = library.conn();
        derive::derive(&conn).expect("derives with the switch off");
        let off = held(&conn);
        let switch = |on: bool| {
            for library in ["A", "B"] {
                show_each_copy(&conn, library, on);
            }
            derive::derive(&conn).expect("derives with the switch turned");
        };

        switch(true);

        assert_eq!(read_in(&conn, "B", "fan-2"), [GROUP_B], "{label}");
        let work = work_of(&conn, 1.0);
        a_place_and_a_note(&conn, work, "fan-2", 1);
        let page = Some((GROUP_B.to_owned(), 1));
        assert_eq!(opened(&conn, work), [page.clone(), page.clone()], "{label}");

        switch(false);

        assert_eq!(held(&conn), off, "{label}: as before the switch");
        let places = crate::state::progress(&conn, work, 1).expect("reads the place");
        let notes = crate::state::notes(&conn, work, 1).expect("reads the notes");
        assert_eq!(
            (
                places
                    .iter()
                    .map(|place| (place.edition.as_str(), place.slot))
                    .collect::<Vec<_>>(),
                notes
                    .notes
                    .iter()
                    .map(|note| (note.edition.as_str(), note.slot, note.stale))
                    .collect::<Vec<_>>(),
            ),
            if label == "beside" {
                (vec![("fan", 7)], vec![("fan", 7, false)])
            } else {
                (vec![("fan-2", 1)], vec![("fan-2", 1, true)])
            },
            "{label}: both go with the copy, or wait on its key"
        );

        switch(true);

        if label == "spare" {
            assert_eq!(opened(&conn, work), [page.clone(), page], "{label}");
            continue;
        }
        let places = crate::state::progress(&conn, work, 1).expect("reads the place");
        assert_eq!(places[0].edition, "fan", "{label}: a copy of fan's has it");
        assert_eq!(
            each_opens(&conn, 1),
            [second_page_of(GROUP_A, true)],
            "{label}"
        );

        switch(false);

        assert_eq!(opened(&conn, work), [page.clone(), page], "{label}");
    }
}

/// A place and a note made in the volume's chapter edition, on a chapter copy the
/// switch then sets apart, stay there and open the same page of the copy shown,
/// the note stale, though the copy is the first of its own edition and not of this
/// one. They open their own page once the switch is off again.
#[test]
fn rows_on_a_chapter_copy_set_apart_open_its_page_on_the_copy_shown() {
    let (_tree, library) = c005_in_two_copies("placement-copy-set-apart", &["A"], &["A", "B"]);
    let conn = library.conn();
    derive::derive(&conn).expect("derives with the switch off");
    let work = work_of(&conn, 1.0);
    a_place_and_a_note(&conn, work, "fan", 7);
    let own = [second_page_of(GROUP_B, false)];
    assert_eq!(each_opens(&conn, 1), own, "the fixture");
    for (on, opens) in [(true, [second_page_of(GROUP_A, true)]), (false, own)] {
        for library in ["A", "B"] {
            show_each_copy(&conn, library, on);
        }

        derive::derive(&conn).expect("derives with the switch turned");

        assert_eq!(each_opens(&conn, 1), opens, "each copy shown: {on}");
        // The copy's bytes at a second path of its directory, a spare of its own edition.
        let again = conn
            .execute(
                "INSERT INTO spare (edition_id, sha256, root_id, path, pages, how, ordinal,
                                    pages_before, copy_chapter)
                 SELECT m.edition_id, m.sha256, m.root_id, m.path || '.again', m.pages, 'bytes', 0,
                        0, 1
                   FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE e.copy_of = 'fan'",
                [],
            )
            .expect("its bytes again");
        assert_eq!(again, usize::from(on), "the fixture");
        assert_eq!(
            each_opens(&conn, 1),
            opens,
            "each copy shown: {on}, held twice"
        );
    }
}

/// So do they on each chapter of a volume: they open the shown chapter that the
/// links of `links_by_pages` and `copy_links` make theirs a copy of, whatever the
/// numbers say. Two shown chapters can each have the number of the other's copy,
/// and a range has none. A copy linked to the shown one only through a third opens
/// it too.
#[test]
fn each_chapter_copy_set_apart_opens_the_shown_chapter_it_is_linked_to() {
    type Case<'a> = (
        &'a str,
        // Each chapter, the pages of v01 it is on if any, and the chapter opened.
        &'a [(&'a str, Option<PageSpan>, &'a str)],
        &'a [(&'a str, &'a str, f64)],
    );
    let two_numberings = [
        ("S - c004 [A].cbz", Some((4, 6)), "S - c004 [A].cbz"),
        ("S - c005 [A].cbz", Some((8, 10)), "S - c005 [A].cbz"),
        ("S - c005 [B].cbz", Some((4, 6)), "S - c004 [A].cbz"),
        ("S - c006 [B].cbz", Some((8, 10)), "S - c005 [A].cbz"),
    ];
    let cases: [Case; 5] = [
        ("two-numberings", &two_numberings, &[]),
        (
            "two-numberings-refuted",
            &two_numberings,
            &[("S - c005 [A].cbz", "S - c005 [B].cbz", 0.4)],
        ),
        (
            "range",
            &[
                ("S - c004.cbz", Some((0, 2)), "S - c004.cbz"),
                ("S - c005-006 [A].cbz", Some((4, 6)), "S - c005-006 [A].cbz"),
                ("S - c005-006 [B].cbz", Some((4, 6)), "S - c005-006 [A].cbz"),
            ],
            &[],
        ),
        (
            "shared-number",
            &[
                ("S - c004.cbz", Some((0, 2)), "S - c004.cbz"),
                ("S - c005 [A].cbz", Some((4, 6)), "S - c005 [A].cbz"),
                ("S - c005 [B].cbz", Some((4, 6)), "S - c005 [A].cbz"),
                ("S - c005 [X].cbz", Some((8, 10)), "S - c005 [X].cbz"),
            ],
            &[],
        ),
        (
            "through-a-third",
            &[
                ("S - c004.cbz", Some((0, 2)), "S - c004.cbz"),
                ("S - c005 [A].cbz", Some((4, 6)), "S - c005 [A].cbz"),
                ("S - c005 [B].cbz", None, "S - c005 [A].cbz"),
                ("S - c005 [C].cbz", None, "S - c005 [A].cbz"),
            ],
            &[
                ("S - c005 [A].cbz", "S - c005 [B].cbz", 0.8),
                ("S - c005 [B].cbz", "S - c005 [C].cbz", 0.8),
            ],
        ),
    ];
    for (label, chapters, pairs) in cases {
        let files: Vec<(String, usize)> = std::iter::once(("raw/S/S v01.cbz".to_owned(), 14))
            .chain(
                chapters
                    .iter()
                    .map(|(name, ..)| (format!("fan/S/{name}"), 3)),
            )
            .collect();
        let files: Vec<(&str, usize)> = files.iter().map(|(f, n)| (f.as_str(), *n)).collect();
        let (_tree, library) = shelf_paged(&format!("placement-set-apart-{label}"), &files);
        let conn = library.conn();
        for &(name, on, _) in chapters {
            if let Some(pages) = on {
                on_v01s_pages(&conn, &[(name, pages)]);
            }
        }
        for &(a, b, c) in pairs {
            copy_pair(&conn, a, b, c, 100, 100);
        }
        let readers = u32::try_from(chapters.len()).expect("a few chapters");
        readers_on(&conn, entry_id(&conn, "S"), "fan", readers);
        derive::derive(&conn).expect("derives with the switch off");
        show_each_copy(&conn, "Manga", true);

        derive::derive(&conn).expect("derives with each copy shown");

        let apart = chapters
            .iter()
            .filter(|(name, _, opens)| name != opens)
            .count();
        let copies = copy_of_editions(&conn, work_of(&conn, 1.0));
        assert_eq!(
            copies
                .iter()
                .filter(|(_, of)| of.as_deref() == Some("fan"))
                .count(),
            apart,
            "{label}: {copies:?}"
        );
        let opens: Vec<Opens> = chapters
            .iter()
            .map(|(name, _, opens)| second_page_of(opens, name != opens))
            .collect();
        assert_eq!(each_opens(&conn, readers.into()), opens, "{label}");
    }
}

/// A reader's request can ask which shown chapter one set apart is a copy of, so it
/// reads no chapter of another work, nor a pair of them: in a library of many it would
/// wait for them all.
#[test]
fn a_chapter_set_apart_is_paired_without_reading_other_works() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicI32, Ordering};

    use rusqlite::StatementStatus::VmStep;
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    let [first, shown, copy] = ["S - c004.cbz", "S - c005 [A].cbz", "S - c005 [B].cbz"];
    let files = [first, shown, copy].map(|name| format!("fan/S/{name}"));
    let files = [
        ("raw/S/S v01.cbz", 14),
        (&files[0], 3),
        (&files[1], 3),
        (&files[2], 3),
    ];
    let (_tree, library) = shelf_paged("placement-set-apart-cost", &files);
    let mut conn = library.conn();
    on_v01s_pages(&conn, &[(first, (0, 2)), (shown, (4, 6)), (copy, (4, 6))]);
    show_each_copy(&conn, "Manga", true);
    derive::derive(&conn).expect("derives with each copy shown");
    let work = work_of(&conn, 1.0);
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (901, 'other', 'other', 'Other', 'rtl', 'fan');
         INSERT INTO edition (id, work_id, key, label) VALUES (901, 901, 'fan', 'F');",
    )
    .expect("another work");
    let steps = Arc::new(AtomicI32::new(0));
    let counted = Arc::clone(&steps);
    conn.trace_v2(
        TraceEventCodes::SQLITE_TRACE_PROFILE,
        Some(move |event: TraceEvent<'_>| {
            if let TraceEvent::Profile(statement, _) = event {
                counted.fetch_add(statement.get_status(VmStep), Ordering::SeqCst);
            }
        }),
    )
    .expect("counts each statement's steps");
    let ask = || {
        // A statement kept from the call before would count its steps then too.
        conn.flush_prepared_statement_cache();
        steps.store(0, Ordering::SeqCst);
        let aside = crate::state::copies_aside(&conn, work, "fan").expect("reads the copies");
        (steps.load(Ordering::SeqCst), format!("{aside:?}"))
    };
    let (alone, answer) = ask();
    assert!(
        answer.contains(&digest_named(&conn, shown)),
        "paired with the chapter shown: {answer}"
    );
    conn.execute_batch(
        "WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500)
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter,
                             chapter_declared, chapter_source)
         SELECT 901, i, '/other/' || i, 'other ' || i, 3, 1, i, 'hand' FROM n;
         INSERT INTO chapter_lookup (sha256, volumes, fingerprint_version, scorer_version)
         SELECT sha256, 'v', 1, 1 FROM member WHERE edition_id = 901;
         INSERT INTO chapter_match
           (kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         SELECT 'same_number', min(a.sha256, b.sha256), max(a.sha256, b.sha256),
                0.9, 3, 3, 3, 3, 3, 3, '[]', 1, 1
           FROM member a JOIN member b ON b.edition_id = 901 AND b.ordinal = a.ordinal + 1
          WHERE a.edition_id = 901;",
    )
    .expect("its chapters, each linked to the next");
    let linked = crate::chapter_matches::readable(&conn).expect("reads the pairs");
    assert!(linked.len() >= 499, "the fixture: {} pairs", linked.len());

    let (beside, same) = ask();

    assert_eq!(same, answer);
    // A search by digest can end a step or two later among more rows; a read of
    // them all takes at least one for each.
    assert!(beside < alone + 500, "{alone} steps, then {beside}");
}

/// So do a place and a note on a volume's own copy, a spare while the switch is
/// off: they wait on its key rather than follow to the copy shown (§5).
#[test]
fn readers_rows_wait_on_a_volumes_own_copy_while_the_switch_is_off() {
    let (_tree, library) = shelf_paged(
        "placement-own-copy-off-again",
        &[("fan/S/S v01 [A].cbz", 14), ("fan/S/S v01.cbz", 14)],
    );
    let conn = library.conn();
    show_each_copy(&conn, "Manga", true);
    derive::derive(&conn).expect("derives with the switch on");
    let apart = [
        in_volume(1.0, "fan", "S v01 [A].cbz"),
        in_volume(1.0, "fan-2", "S v01.cbz"),
    ];
    assert_eq!(held(&conn), apart, "the fixture");
    let work = work_of(&conn, 1.0);
    a_place_and_a_note(&conn, work, "fan-2", 5);
    show_each_copy(&conn, "Manga", false);

    let report = derive::derive(&conn).expect("derives with the switch off");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", "S v01 [A].cbz"),
            spare_in_volume(1.0, "fan", "S v01.cbz"),
        ]
    );
    assert_eq!(followed(&report), [1, 0, 0, 0]);
    assert_eq!(each_opens(&conn, 1), [(None, None, true)]);

    show_each_copy(&conn, "Manga", true);
    derive::derive(&conn).expect("derives with the switch on again");

    assert_eq!(held(&conn), apart);
    let page = Some(("S v01.cbz".to_owned(), 5));
    assert_eq!(opened(&conn, work), [page.clone(), page]);
}

/// With the switch left on, a chapter's copy shown in its chapter edition is
/// there in place of the copy it was set apart from, whose file is gone: no
/// switch brings its key back, so a place and a note made there go with it.
#[test]
fn readers_follow_a_chapters_copy_that_takes_the_place_of_the_one_it_stood_beside() {
    let (tree, library) =
        c005_in_two_copies("placement-copy-takes-place", &["A", "B"], &["A", "B"]);
    let conn = library.conn();
    for library in ["A", "B"] {
        show_each_copy(&conn, library, true);
    }
    derive::derive(&conn).expect("derives with the switch on");
    assert_eq!(read_in(&conn, "B", "fan-2"), [GROUP_B], "the fixture");
    let work = work_of(&conn, 1.0);
    a_place_and_a_note(&conn, work, "fan-2", 1);
    let page = Some((GROUP_B.to_owned(), 1));
    std::fs::remove_file(tree.path().join("fanA/S").join(GROUP_A)).expect("removes GroupA's");
    rescan(&conn, "fanA");

    let report = derive::derive(&conn).expect("derives the removal");

    assert_eq!(read_in(&conn, "B", "fan"), [C004, GROUP_B, C006]);
    assert_eq!(opened(&conn, work), [page.clone(), page]);
    assert_eq!(followed(&report), [1, 1, 1, 0]);
}

/// A number an administrator gave a volume's chapter copy stays on it as the
/// switch makes it an edition of its own and as it comes back a member (§5).
/// One that comes back a spare has no column for it (O952).
#[test]
fn a_hand_number_stays_on_a_volumes_chapter_copy_through_the_switch() {
    let (_tree, library) = c005_in_two_copies("placement-copy-hand-switch", &["A"], &["A", "B"]);
    let conn = library.conn();
    derive::derive(&conn).expect("derives with the switch off");
    for name in [GROUP_A, GROUP_B] {
        conn.execute(
            "UPDATE member SET chapter_declared = 5.5, chapter_source = 'hand' WHERE sha256 = ?1",
            [digest_named(&conn, name)],
        )
        .expect("numbers a copy by hand");
    }
    for (on, key) in [(true, "fan-2"), (false, "fan")] {
        for library in ["A", "B"] {
            show_each_copy(&conn, library, on);
        }

        derive::derive(&conn).expect("derives with the switch turned");

        let numbered: (String, Option<f64>, Option<String>) = conn
            .query_row(
                "SELECT e.key, m.chapter_declared, m.chapter_source
                   FROM member m JOIN edition e ON e.id = m.edition_id WHERE m.sha256 = ?1",
                [digest_named(&conn, GROUP_B)],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .expect("GroupB's copy is a member");
        assert_eq!(
            numbered,
            (key.to_owned(), Some(5.5), Some("hand".to_owned())),
            "the switch on: {on}"
        );
    }
}

const C002: &str = "S - c002.cbz";

/// v01 and four chapters its pages place in it under `fan`: `copies` on its
/// pages 4 to 6, each in a directory of its own that the libraries beside it
/// reach, the first the tallest and the last the shortest, and c002 after
/// them, on pages 8 to 10. Copies of one number are linked by their pair as
/// well. Libraries A, B and C reach v01 and c002. The pairs have not been
/// derived.
fn three_on_the_same_pages(
    label: &str,
    copies: &[(&str, &[&str]); 3],
) -> (crate::tests::TempDir, Library) {
    let v01 = "S v01.cbz";
    let every = ["A", "B", "C"];
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    archives(tree.path(), &["fan/S/S - c002.cbz"], 3);
    for (at, (name, _)) in copies.iter().enumerate() {
        archives(tree.path(), &[&format!("fan{at}/S/{name}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &every, None);
        shelved_in(&conn, tree.path(), "fan", &every, Some("fan"));
        for (at, (_, libraries)) in copies.iter().enumerate() {
            shelved_in(
                &conn,
                tree.path(),
                &format!("fan{at}"),
                libraries,
                Some("fan"),
            );
        }
        derive::derive(&conn).expect("derives before pairing");
        volume_pair_runs(&conn, C002, v01, 0.95, &[((0, 2), (8, 10))], (3, 14));
        for (name, _) in copies {
            volume_pair_runs(&conn, name, v01, 0.95, &[((0, 2), (4, 6))], (3, 14));
        }
        for pair in copies.windows(2) {
            let (a, b) = (pair[0].0, pair[1].0);
            if place_of(a, None) == place_of(b, None) {
                copy_pair(&conn, a, b, 0.8, 8, 8);
            }
        }
        three_heights(&conn, copies.map(|(name, _)| name), [1800, 1700, 1600]);
    }
    (tree, library)
}

/// The page height of each of `names`, stored.
fn three_heights(conn: &Connection, names: [&str; 3], heights: [u32; 3]) {
    for (name, height) in names.into_iter().zip(heights) {
        crate::copies::put_height(conn, &digest_named(conn, name), Some(height))
            .expect("stores the height");
    }
}

const ONE_W: &str = "S - c001 [W].cbz";
const ONE_X: &str = "S - c001 [X].cbz";
const ONE_Y: &str = "S - c001 [Y].cbz";
const EXTRA_X: &str = "S - c001.6 [X].cbz";
const EXTRA_Y: &str = "S - c001.6 [Y].cbz";

/// A copy is the spare of the first shown copy that each library reaching it
/// reaches, whichever of the shown copies that is, so a library out of reach
/// of the copy leading the set reads the chapter once (§5, O768): in a set
/// linked by pages, whose first copy has another number, and in one of one
/// number.
#[test]
fn a_copy_is_a_spare_of_the_first_shown_copy_its_libraries_reach() {
    for (label, copies, start, reads) in [
        (
            "two-numbers",
            [
                (EXTRA_A, &["A"][..]),
                (EXTRA_X, &["A", "B"][..]),
                (EXTRA_Y, &["A", "B"][..]),
            ],
            3,
            [
                ("A", &[EXTRA_A, EXTRA_X, C002][..]),
                ("B", &[EXTRA_X, C002]),
            ],
        ),
        (
            "one-number",
            [
                (ONE_W, &["A"][..]),
                (ONE_X, &["A", "B"][..]),
                (ONE_Y, &["A", "B"][..]),
            ],
            3,
            [("A", &[ONE_W, ONE_X, C002][..]), ("B", &[ONE_X, C002])],
        ),
        (
            "first-of-two",
            [
                (ONE_W, &["A", "B"][..]),
                (ONE_X, &["A", "B", "C"][..]),
                (ONE_Y, &["A", "B"][..]),
            ],
            0,
            [("A", &[ONE_W, ONE_X, C002][..]), ("C", &[ONE_X, C002])],
        ),
    ] {
        let (_tree, library) =
            three_on_the_same_pages(&format!("placement-three-copies-{label}"), &copies);
        let conn = library.conn();

        let report = derive::derive(&conn).expect("derives");

        for (reader, expected) in reads {
            assert_eq!(read_in(&conn, reader, "fan"), expected, "{label}: {reader}");
        }
        assert_eq!(
            spare_columns(&conn),
            [(
                copies[2].0.to_owned(),
                "name".to_owned(),
                None,
                0,
                start,
                Some(true)
            )],
            "{label}: the spare starts where the copy it is filed under does"
        );
        assert_eq!(
            (
                report.spares,
                report.copy_editions,
                report.unwritten_alignments
            ),
            (1, 0, 1),
            "{label}: one spare, and one shown copy's pages already paired"
        );
    }
}

/// A copy that no one shown copy can stand for, as no shown copy is reached by
/// every library reaching it, stays in the edition while none of those
/// libraries shows each copy, whatever another library's switch says. With one
/// of theirs on it is an edition of its own, as each still reads the chapter
/// from a shown copy (§5, O912).
#[test]
fn a_copy_no_shown_copy_stands_for_is_set_apart_only_by_a_library_reaching_it() {
    let copies = [
        (ONE_W, &["A", "C"][..]),
        (ONE_X, &["B", "C"][..]),
        (ONE_Y, &["A", "B"][..]),
    ];
    for (showing, a_reads, b_reads, apart) in [
        (
            Some("A"),
            &[ONE_W, C002][..],
            &[ONE_X, C002][..],
            &[ONE_Y][..],
        ),
        (None, &[ONE_W, ONE_Y, C002], &[ONE_X, ONE_Y, C002], &[]),
        (Some("C"), &[ONE_W, ONE_Y, C002], &[ONE_X, ONE_Y, C002], &[]),
    ] {
        let label = showing.unwrap_or("none");
        let (_tree, library) =
            three_on_the_same_pages(&format!("placement-three-uncovered-{label}"), &copies);
        let conn = library.conn();
        if let Some(showing) = showing {
            show_each_copy(&conn, showing, true);
        }

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(read_in(&conn, "A", "fan"), a_reads, "{label} shows each");
        assert_eq!(read_in(&conn, "B", "fan"), b_reads, "{label} shows each");
        for reader in ["A", "B"] {
            assert_eq!(read_in(&conn, reader, "fan-2"), apart, "{label}: {reader}");
        }
        assert_eq!(report.copy_editions, apart.len(), "{label} shows each");
    }
}

/// With libraries whose switches differ, a set linked by pages keeps the
/// first copy that a library with the switch off would lose, and no other: one
/// more copy leaves as an edition of its own, as that library reads the
/// chapter from the copy kept (§5, O912).
#[test]
fn a_set_linked_by_pages_keeps_one_copy_for_a_library_not_showing_each_copy() {
    let copies = [
        (EXTRA_A, &["A"][..]),
        (EXTRA_X, &["A", "B"][..]),
        (EXTRA_Y, &["A", "B"][..]),
    ];
    for (showing, a_reads, b_reads, apart) in [
        (
            "A",
            &[EXTRA_A, EXTRA_X, C002][..],
            &[EXTRA_X, C002][..],
            &[("fan-2", EXTRA_Y)][..],
        ),
        (
            "B",
            &[EXTRA_A, C002],
            &[C002],
            &[("fan-2", EXTRA_X), ("fan-3", EXTRA_Y)],
        ),
    ] {
        let (_tree, library) =
            three_on_the_same_pages(&format!("placement-three-switched-{showing}"), &copies);
        let conn = library.conn();
        show_each_copy(&conn, showing, true);

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(read_in(&conn, "A", "fan"), a_reads, "{showing} shows each");
        assert_eq!(read_in(&conn, "B", "fan"), b_reads, "{showing} shows each");
        for &(key, copy) in apart {
            assert_eq!(read_in(&conn, "B", key), [copy], "{showing} shows each");
        }
        assert_eq!(report.copy_editions, apart.len(), "{showing} shows each");
    }
}

/// A spare filed under a shown copy that does not lead its set is read as that
/// copy's (O768): a place on it opens that copy's page, the panel lists it
/// there, and a Split of it takes the whole set, which Undo puts back.
#[test]
fn a_spare_of_a_later_shown_copy_is_read_as_that_copys() {
    let v01 = "S v01.cbz";
    let copies = [
        (EXTRA_A, &["A"][..]),
        (EXTRA_X, &["A", "B"][..]),
        (EXTRA_Y, &["A", "B"][..]),
    ];
    let names = copies.map(|(name, _)| name);
    let (_tree, library) = three_on_the_same_pages("placement-three-readers", &copies);
    let conn = library.conn();
    three_heights(&conn, names, [1800, 1600, 1700]);
    derive::derive(&conn).expect("derives with c001.6 [Y] taller");
    let work = work_of(&conn, 1.0);
    assert_eq!(
        page_at(&conn, work, "fan", 4),
        Some((EXTRA_Y.to_owned(), 1)),
        "the fixture: slot 4 is c001.6 [Y]'s second page"
    );
    a_place(&conn, work, "fan", 4);
    three_heights(&conn, names, [1800, 1700, 1600]);

    derive::derive(&conn).expect("derives with c001.6 [X] taller");

    let shown = held(&conn);
    assert_eq!(
        shown,
        [
            in_volume(1.0, "fan", EXTRA_A),
            in_volume(1.0, "fan", EXTRA_X),
            in_volume(1.0, "fan", C002),
            spare_in_volume(1.0, "fan", EXTRA_Y),
            in_volume(1.0, "raw", v01),
        ]
    );
    let places = crate::state::progress(&conn, work, 1).expect("reads the place");
    assert_eq!(
        places
            .iter()
            .map(|place| page_at(&conn, work, &place.edition, place.slot.into()))
            .collect::<Vec<_>>(),
        [Some((EXTRA_X.to_owned(), 1))],
        "the place opens c001.6 [X]'s second page"
    );
    let listed: Vec<(String, Vec<String>)> = crate::copies::curation_of(&conn, work)
        .expect("reads the panel")
        .editions
        .remove("fan")
        .and_then(|edition| edition.chapters)
        .expect("a chapter edition")
        .into_iter()
        .map(|line| {
            let named = |path: &str| super::super::chapter_tests::file_name(path);
            (
                named(&line.path),
                line.spares.iter().map(|spare| named(&spare.path)).collect(),
            )
        })
        .collect();
    assert_eq!(
        listed,
        [
            (EXTRA_A.to_owned(), vec![]),
            (EXTRA_X.to_owned(), vec![EXTRA_Y.to_owned()]),
            (C002.to_owned(), vec![]),
        ]
    );

    let set = names.map(|name| volume_pair_id(&conn, name, v01));
    let split = chapter_matches::splits_for(&conn, set[2])
        .expect("reads what it splits")
        .expect("a volume pair");
    assert_eq!(split.iter().copied().collect::<BTreeSet<_>>(), set.into());
    chapter_matches::set_state(&conn, &split, crate::matches::State::Split, None)
        .expect("splits the set from v01");
    derive::derive(&conn).expect("derives after the Split");
    assert_eq!(
        held(&conn)
            .into_iter()
            .filter(|file| file.0 == Some(1.0))
            .collect::<Vec<_>>(),
        [in_volume(1.0, "fan", C002), in_volume(1.0, "raw", v01),],
        "none of the set stays in v01"
    );
    let together = chapter_matches::split_together(&conn, set[0]).expect("reads the Split");
    chapter_matches::set_state(&conn, &together, crate::matches::State::Scored, None)
        .expect("undoes the Split");

    derive::derive(&conn).expect("derives after the Undo");

    assert_eq!(held(&conn), shown, "Undo puts the set back as it was");
}

/// A place on a spare opens the shown chapter the spare stands behind, not the first
/// of the two its set shows (O912), also where the chapters are an edition of their
/// own beside the volume's file and so a copy themselves. A copy set apart stands
/// behind none and opens the first. On the volume's own edition a chapter opens the
/// page of that file its place among the chapters counts to, as that edition shows
/// no chapter to pair it with: slots 1, 4 and 4 there are the wrong page (O946).
#[test]
fn a_place_on_a_spare_opens_the_shown_chapter_it_stands_behind() {
    let own = "S v01 [own].cbz";
    let first = (EXTRA_A, 1);
    let second = (EXTRA_X, 1);
    for (own_file, libraries, held_as, key, opens) in [
        (
            true,
            "B",
            ("fan-2", "spare"),
            "fan-2",
            [first, second, second],
        ),
        (false, "B", ("fan", "spare"), "fan", [first, second, second]),
        (
            false,
            "A",
            ("fan-2", "member"),
            "fan",
            [first, second, first],
        ),
        (
            true,
            "B",
            ("fan-2", "spare"),
            "fan",
            [(own, 1), (own, 4), (own, 4)],
        ),
    ] {
        let case = format!("own file {own_file}, [Y] in {libraries}, on {key}");
        let copies = [
            (EXTRA_A, &["A"][..]),
            (EXTRA_X, &["A", "B"][..]),
            (EXTRA_Y, &[libraries][..]),
        ];
        let (tree, library) = three_on_the_same_pages("placement-stands-behind", &copies);
        let conn = library.conn();
        if own_file {
            archives(tree.path(), &[&format!("fanv/S/{own}")], 14);
            shelved_in(&conn, tree.path(), "fanv", &["A", "B", "C"], Some("fan"));
        }
        show_each_copy(&conn, "A", true);
        derive::derive(&conn).expect("derives");
        let y = (Some(1.0), false, held_as.0, held_as.1, EXTRA_Y);
        assert!(
            held(&conn).iter().any(|(volume, entry, key, as_, name)| (
                *volume, *entry, &**key, &**as_, &**name
            ) == y),
            "the fixture, {case}: {:?}",
            held(&conn)
        );
        let work = work_of(&conn, 1.0);
        for (user, (name, _)) in (1_i64..).zip(copies) {
            conn.execute(
                "INSERT OR IGNORE INTO user (id, name, password_hash, role)
                 VALUES (?1, 'reader ' || ?1, '!', 'user')",
                [user],
            )
            .expect("a reader");
            conn.execute(
                "INSERT INTO progress (user_id, work_id, edition, slot, updated,
                                       at_sha256, at_nth, at_page)
                 VALUES (?1, ?2, ?3, 0, '2026-12-01 00:00:00', ?4, 0, 1)",
                rusqlite::params![user, work, key, digest_named(&conn, name)],
            )
            .expect("a place on the chapter's second page");
        }

        let opened: Vec<Option<(String, i64)>> = (1..=3)
            .map(|user| {
                let places = crate::state::progress(&conn, work, user).expect("reads the place");
                page_at(&conn, work, key, places[0].slot.into())
            })
            .collect();

        assert_eq!(
            opened,
            opens.map(|(name, page)| Some((name.to_owned(), page))),
            "{case}"
        );
    }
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

/// A `volume` pair of a 20-slot chapter at `c`, pairing `long_paired` of its
/// slots over `span` of the volume's, and its pages from the volume's `from`.
pub(crate) fn partly_paired(
    conn: &Connection,
    chapter: &str,
    volume: &str,
    c: f64,
    (long_paired, span): (u32, u32),
    from: u32,
) {
    let (chapter, volume) = (digest_named(conn, chapter), digest_named(conn, volume));
    let pair = NewChapterPair {
        kind: Kind::Volume,
        chapter: chapter.clone(),
        other: volume.clone(),
        c,
        long_paired,
        span,
        chapter_slots: 20,
        other_slots: 190,
        chapter_pages: 3,
        other_pages: 30,
        floor: None,
        runs: vec![(PageRange::new(0, 2), PageRange::new(from, from + 2))],
        volume_pages: None,
    };
    chapter_matches::store(conn, &chapter, &[pair], &[&volume], &mark(VERSION))
        .expect("stores the pair");
}

/// v02 holds all 20 of c001's slots and v03 the first 16, whose C leaves the
/// other four out: c001 goes into v02, though v03's C ties it, and though it
/// beats it where v02 prints a page of its own in between.
#[test]
fn the_volume_holding_more_of_a_chapter_wins_over_a_higher_c() {
    for (v02_c, v02_span) in [(1.0, 20), (20.0 / 21.0, 21)] {
        for v02_first in [true, false] {
            let (_tree, library) = shelf(
                "placement-whole-chapter",
                &["raw/S/S v02.cbz", "raw/S/S v03.cbz", "fan/S/S - c001.cbz"],
            );
            let conn = library.conn();
            let mut pairs = [
                ("S v02.cbz", v02_c, (20, v02_span)),
                ("S v03.cbz", 1.0, (16, 16)),
            ];
            if !v02_first {
                pairs.reverse();
            }
            for (volume, c, counts) in pairs {
                partly_paired(&conn, "S - c001.cbz", volume, c, counts, 0);
            }

            derive::derive(&conn).expect("derives");

            assert_eq!(
                held(&conn),
                [
                    in_volume(2.0, "fan", "S - c001.cbz"),
                    in_volume(2.0, "raw", "S v02.cbz"),
                    in_volume(3.0, "raw", "S v03.cbz"),
                ],
                "c001 in v02's work at C {v02_c}, v02 stored first: {v02_first}"
            );
        }
    }
}

/// v03 holds the first 16 of c001's 20 slots, at the bar, and another file under
/// it pairs c001 too. c001 waits in the entry where that file is another
/// volume's and holds more of it, as v02 does with all 20 around three pages of
/// its own. It goes into v03 where the file is another copy of v03, or holds no
/// more over all the slots, whatever its C.
#[test]
fn a_chapter_waits_where_a_volume_under_the_bar_holds_more_of_it() {
    let all = (20.0 / 23.0, (20, 23));
    for (other, (c, counts), waits) in [
        ("S v02.cbz", all, true),
        ("S v03 [alt].cbz", all, false),
        ("S v02.cbz", (0.75, (15, 15)), false),
        ("S v02.cbz", (0.8, (16, 16)), false),
        ("S v02.cbz", (0.85, (17, 20)), false),
    ] {
        for other_first in [true, false] {
            let other_path = format!("raw/S/{other}");
            let files = ["raw/S/S v03.cbz", &other_path, "fan/S/S - c001.cbz"];
            let (_tree, library) = shelf("placement-held-by-more", &files);
            let conn = library.conn();
            let mut pairs = [(other, c, counts), ("S v03.cbz", 1.0, (16, 16))];
            if !other_first {
                pairs.reverse();
            }
            for (volume, c, counts) in pairs {
                partly_paired(&conn, "S - c001.cbz", volume, c, counts, 0);
            }

            derive::derive(&conn).expect("derives");

            let expected = if waits { None } else { Some(3.0) };
            assert_eq!(
                stands(&conn, "S - c001.cbz"),
                ("S".to_owned(), expected, waits),
                "{other} at C {c}, stored first: {other_first}"
            );
        }
    }
}

/// The series, volume and chapter entry flag of the work holding `name`, as a
/// member or a spare.
fn stands(conn: &Connection, name: &str) -> (String, Option<f64>, bool) {
    conn.query_row(
        "SELECT s.sort_title, w.volume, w.chapter_entry FROM work w
           JOIN series s ON s.id = w.series_id JOIN edition e ON e.work_id = w.id
          WHERE e.id IN (SELECT edition_id FROM member WHERE sha256 = ?1
                         UNION SELECT edition_id FROM spare WHERE sha256 = ?1)",
        [digest_named(conn, name)],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )
    .unwrap_or_else(|e| panic!("where {name} stands: {e}"))
}

/// `chapter`'s pairs with a volume holding part of it at the bar, and one
/// holding all of it under the bar: it waits.
fn part_and_more(conn: &Connection, chapter: &str, part: &str, more: &str) {
    partly_paired(conn, chapter, part, 1.0, (16, 16), 0);
    partly_paired(conn, chapter, more, 20.0 / 23.0, (20, 23), 0);
}

/// A pair that could not place c001 whatever it scored holds nothing back: one
/// with a volume shorter than c001, one no library with matching on reaches
/// with it, and one outside the series a rule gives it.
#[test]
fn a_pair_that_could_not_place_a_chapter_holds_none_back() {
    for why in ["shorter", "unreached", "another series"] {
        let tree = crate::tests::tempdir("placement-held-by-none");
        let other = if why == "another series" {
            "T v02.cbz"
        } else {
            "S v02.cbz"
        };
        for file in ["raw/S/S v03.cbz", "fan/S/S - c001.cbz"] {
            archives(tree.path(), &[file], 3);
        }
        archives(tree.path(), &[&format!("alt/{}/{other}", &other[..1])], 3);
        let (tree, library) = walked(tree);
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "alt", &["Alt"], Some("alt"));
        if why != "unreached" {
            conn.execute(
                "INSERT INTO library_root (library_id, root_id)
                 SELECT library.id, root.id FROM library, root
                  WHERE library.name = 'Manga' AND root.path LIKE '%/alt'",
                [],
            )
            .expect("puts alt in Manga");
        }
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             SELECT 10, id, 'prefix', 'S/S - c001.cbz', 'path', 'S'
               FROM root WHERE path LIKE '%/fan'",
            [],
        )
        .expect("a rule's literal series on c001");
        derive::derive(&conn).expect("derives with alt");
        part_and_more(&conn, "S - c001.cbz", "S v03.cbz", other);
        if why == "shorter" {
            conn.execute(
                "UPDATE chapter_match SET other_slots = 19, long_paired = 18, span = 20
                  WHERE other = ?1",
                [digest_named(&conn, other)],
            )
            .expect("a volume of 19 slots");
        }

        derive::derive(&conn).expect("derives");

        assert_eq!(
            stands(&conn, "S - c001.cbz"),
            ("S".to_owned(), Some(3.0), false),
            "{other}, {why}"
        );
    }
}

/// Waiting is what a chapter with no volume at the bar does: every file stands
/// where it would were the waiting chapters' best pairs under the bar too. Of
/// the four waiting here, c005's second copy follows its placed one, c010.5 is
/// listed after c010's volume, U's c002 goes with its directory, and c020 stays.
#[test]
fn a_waiting_chapter_is_any_chapter_no_volume_anchors() {
    let shelved = |part: f64| {
        let tree = crate::tests::tempdir("placement-waiting-as-unplaced");
        for file in [
            "raw/S/S v01.cbz",
            "raw/S/S v02.cbz",
            "raw/S/S v03.cbz",
            "raw/T/T v01.cbz",
            "raw/T/T v02.cbz",
            "fan/S/S - c010.cbz",
            "fan/S/S - c010.5.cbz",
            "fan/S/S - c020.cbz",
            "fan/U/U - c001.cbz",
            "fan/U/U - c002.cbz",
            "fan/U/U - c003.cbz",
        ] {
            archives(tree.path(), &[file], 3);
        }
        let copies = ["S - c005 [GroupA].cbz", "S - c005 [GroupB].cbz"];
        for name in copies {
            write_archive_labelled(&tree.path().join("fan/S").join(name), 3, "jpg", name);
        }
        let (_tree, library) = walked(tree);
        let conn = library.conn();
        copy_pair(&conn, copies[0], copies[1], 0.8, 8, 8);
        for placed in [copies[0], "S - c010.cbz", "U - c001.cbz"] {
            partly_paired(&conn, placed, "S v01.cbz", 1.0, (20, 20), 0);
        }
        for (chapter, less, more) in [
            (copies[1], "S v03.cbz", "S v02.cbz"),
            ("S - c010.5.cbz", "S v03.cbz", "S v02.cbz"),
            ("S - c020.cbz", "S v03.cbz", "S v02.cbz"),
            ("U - c002.cbz", "T v01.cbz", "T v02.cbz"),
        ] {
            partly_paired(&conn, chapter, less, part, (16, 16), 0);
            partly_paired(&conn, chapter, more, 20.0 / 23.0, (20, 23), 0);
        }
        derive::derive(&conn).expect("derives");
        assert_eq!(
            stands(&conn, "S - c020.cbz"),
            ("S".to_owned(), None, true),
            "the fixture: c020 has no volume at C {part}"
        );
        every_file(&conn)
    };

    assert_eq!(shelved(1.0), shelved(16.0 / 20.0));
}

/// Each file's path, role and edition key, with its work's slug, volume and
/// place between volumes.
fn every_file(conn: &Connection) -> Vec<String> {
    conn.prepare(
        "SELECT concat_ws('|', s.rel_path, f.role, e.key, w.slug, w.chapter_entry,
                          ifnull(w.volume, '-'), ifnull(w.between_volume, '-'),
                          ifnull(w.between_side, '-'))
           FROM (SELECT edition_id, sha256, 'member' AS role FROM member
                 UNION ALL SELECT edition_id, sha256, 'spare' FROM spare) f
           JOIN edition e ON e.id = f.edition_id JOIN work w ON w.id = e.work_id
           JOIN scan_entry s ON s.sha256 = f.sha256
          ORDER BY 1",
    )
    .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
    .expect("reads every file")
}

/// c001, put in v01 by hand, pairs two files of it: the shown one from page 5
/// with all 20 of its slots, and [Low], of another edition, with 16 at a higher
/// C. Its spare opens at page 5, which only the shown file's pair can say.
#[test]
fn a_hand_placed_chapter_opens_where_the_file_holding_more_of_it_does() {
    let tree = crate::tests::tempdir("hand-placement-whole-chapter");
    for (path, pages, label) in [
        ("raw/S/S v01.cbz", 30, "v01 main"),
        ("raw2/S/S v01 [Low].cbz", 30, "v01 low"),
        ("ch/S/S - c001.cbz", 3, "c001"),
    ] {
        write_archive_labelled(&tree.path().join(path), pages, "jpg", label);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "raw2", &["Manga"], Some("raw2"));
    shelved_in(&conn, tree.path(), "ch", &["Manga"], Some("raw"));
    derive::derive(&conn).expect("derives");
    let c001 = "S - c001.cbz";
    partly_paired(&conn, c001, "S v01.cbz", 20.0 / 21.0, (20, 21), 5);
    partly_paired(&conn, c001, "S v01 [Low].cbz", 1.0, (16, 16), 12);
    crate::chapter_placements::put(&conn, &digest_named(&conn, c001), "S", 1.0, None)
        .expect("placed by hand");

    derive::derive(&conn).expect("derives");

    let before = spare_columns(&conn)
        .into_iter()
        .find(|row| row.0 == c001)
        .map(|row| row.4);
    assert_eq!(before, Some(5), "the page the shown file holds it from");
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
    a_place_of(conn, 1, work, key, slot);
}

/// Reader `user`'s place on `work`'s edition `key` at `slot`.
fn a_place_of(conn: &Connection, user: i64, work: i64, key: &str, slot: u32) {
    put_progress(
        conn,
        work,
        user,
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
    a_note_of(conn, 1, work, key, slot);
}

/// A note of reader `user`'s on `work`'s edition `key` at `slot`.
fn a_note_of(conn: &Connection, user: i64, work: i64, key: &str, slot: u32) {
    put_notes(
        conn,
        work,
        user,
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

/// Under `fan` beside v01: two files of one extra under two numbers, a third,
/// and a second extra with one more file of its own.
const EXTRA_A: &str = "S - c001.4.cbz";
const EXTRA_A_AGAIN: &str = "S - c001.6.cbz";
const EXTRA_A_THIRD: &str = "S - c001.8.cbz";
const EXTRA_B: &str = "S - c002.3.cbz";
const EXTRA_B_AGAIN: &str = "S - c002.5.cbz";

/// Each of `volumes`, 14 pages under `raw/S/`, and each chapter of
/// `chapters`, 3 pages under `fan/S/`, paired at 0.95 with the volume file named
/// beside it, its three pages on that file's pages given: one source's files of
/// a volume's extras under several numbers.
fn extras_in(
    label: &str,
    volumes: &[&str],
    chapters: &[(&str, &str, PageSpan)],
) -> (crate::tests::TempDir, Library) {
    let mut files: Vec<(String, usize)> = volumes
        .iter()
        .map(|volume| (format!("raw/S/{volume}"), 14))
        .collect();
    files.extend(
        chapters
            .iter()
            .map(|(chapter, _, _)| (format!("fan/S/{chapter}"), 3)),
    );
    let paged: Vec<(&str, usize)> = files
        .iter()
        .map(|(file, pages)| (file.as_str(), *pages))
        .collect();
    let (tree, library) = shelf_paged(label, &paged);
    {
        let conn = library.conn();
        for &(chapter, volume, pages) in chapters {
            volume_pair_runs(&conn, chapter, volume, 0.95, &[((0, 2), pages)], (3, 14));
        }
    }
    (tree, library)
}

/// The id of the pair from the chapter file `chapter` to the volume file
/// `volume`.
fn volume_pair_id(conn: &Connection, chapter: &str, volume: &str) -> i64 {
    conn.query_row(
        "SELECT id FROM chapter_match WHERE kind = 'volume' AND chapter = ?1 AND other = ?2",
        [digest_named(conn, chapter), digest_named(conn, volume)],
        |r| r.get(0),
    )
    .expect("the chapter's pair into the volume")
}

/// Every pair a Split of chapter pair `id` sets apart.
fn split_set(conn: &Connection, id: i64) -> BTreeSet<i64> {
    chapter_matches::splits_for(conn, id)
        .expect("reads what it splits")
        .expect("a volume pair")
        .into_iter()
        .collect()
}

/// The library named `library` shows each copy as an edition of its own, or
/// with `on` false no longer does.
pub(in crate::derive) fn show_each_copy(conn: &Connection, library: &str, on: bool) {
    let id = conn
        .query_row("SELECT id FROM library WHERE name = ?1", [library], |r| {
            r.get(0)
        })
        .expect("reads the library's id");
    crate::libraries::set_each_copy_an_edition(conn, id, on).expect("turns the switch");
}

/// Each edition of `work` by key, with the key of the edition it is a copy of.
fn copy_of_editions(conn: &Connection, work: i64) -> Vec<(String, Option<String>)> {
    conn.prepare("SELECT key, copy_of FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([work], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the work's editions")
}

/// Each solver alignment of `work` as its two keys and its runs, by key.
fn solved_runs(conn: &Connection, work: i64) -> Vec<(String, String, Vec<RunEntry>)> {
    let mut solved: Vec<(String, String, Vec<RunEntry>)> = alignments_of(conn, work)
        .into_iter()
        .filter(|alignment| alignment.by == Source::Solver)
        .map(|alignment| (alignment.from, alignment.to, alignment.runs))
        .collect();
    solved.sort_by(|a, b| (&a.0, &a.1).cmp(&(&b.0, &b.1)));
    solved
}

/// v01's pages 0 to 3, 7 and 11 to 13 unpaired, and its pages 4 to 6 and 8
/// to 10 paired with the chapter edition's pages `a` and `b`.
fn on_v01(a: (u32, u32), b: (u32, u32)) -> Vec<RunEntry> {
    vec![
        unpaired_run((0, 3)),
        paired_run((4, 6), a),
        unpaired_run((7, 7)),
        paired_run((8, 10), b),
        unpaired_run((11, 13)),
    ]
}

/// v01's pages 4 to 6 paired with a one-chapter edition's three pages.
fn one_chapter_on_v01() -> Vec<RunEntry> {
    vec![
        unpaired_run((0, 3)),
        paired_run((4, 6), (0, 2)),
        unpaired_run((7, 13)),
    ]
}

/// Two loose chapters of two numbers that their pairs place on exactly the
/// same pages of one volume file are copies of each other (§5, O768): the
/// volume's chapter edition shows one and keeps the other as its spare, so
/// ⇄ pairs every page it shows. Pairs that overlap without being equal, or
/// that name two files of the volume, link nothing.
#[test]
fn chapters_of_two_numbers_on_the_same_volume_pages_are_copies() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-extras-same-pages",
        &[v01],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_A_AGAIN, v01, (4, 6)),
            (EXTRA_B, v01, (8, 10)),
            (EXTRA_B_AGAIN, v01, (8, 10)),
        ],
    );
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", EXTRA_A),
            in_volume(1.0, "fan", EXTRA_B),
            spare_in_volume(1.0, "fan", EXTRA_A_AGAIN),
            spare_in_volume(1.0, "fan", EXTRA_B_AGAIN),
            in_volume(1.0, "raw", v01),
        ],
        "c001.6 is c001.4's spare and c002.5 c002.3's"
    );
    assert_eq!(
        spare_columns(&conn),
        [
            (
                EXTRA_A_AGAIN.to_owned(),
                "name".to_owned(),
                None,
                0,
                0,
                Some(true)
            ),
            (
                EXTRA_B_AGAIN.to_owned(),
                "name".to_owned(),
                None,
                1,
                3,
                Some(true)
            ),
        ],
        "each a chapter copy by name, opening where its shown copy starts"
    );
    let work = work_of(&conn, 1.0);
    assert_eq!(
        solved_runs(&conn, work),
        [("raw".to_owned(), "fan".to_owned(), on_v01((0, 2), (3, 5)))],
        "one alignment pairs both shown chapters"
    );
    assert_eq!(
        (report.unwritten_alignments, report.copy_editions),
        (0, 0),
        "no anchor refused, no copy an edition of its own"
    );

    let (_tree, library) = extras_in(
        "placement-extras-overlap",
        &[v01],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_A_AGAIN, v01, (5, 7)),
            (EXTRA_B, v01, (8, 10)),
        ],
    );
    let conn = library.conn();

    let overlapping = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", EXTRA_A),
            in_volume(1.0, "fan", EXTRA_A_AGAIN),
            in_volume(1.0, "fan", EXTRA_B),
            in_volume(1.0, "raw", v01),
        ],
        "pages that overlap without being the same link nothing"
    );
    let work = work_of(&conn, 1.0);
    assert_eq!(
        solved_runs(&conn, work),
        [("raw".to_owned(), "fan".to_owned(), on_v01((0, 2), (6, 8)))],
        "decision 6 refuses c001.6's overlapping run as before"
    );
    assert_eq!(
        overlapping.unwritten_alignments, 1,
        "c001.6 counted unwritten"
    );

    let alt = "S v01 [alt].cbz";
    let (_tree, library) = extras_in(
        "placement-extras-two-files",
        &[v01, alt],
        &[(EXTRA_A, v01, (4, 6)), (EXTRA_A_AGAIN, alt, (4, 6))],
    );
    let conn = library.conn();

    derive::derive(&conn).expect("derives");

    let chapters: Vec<Held> = held(&conn)
        .into_iter()
        .filter(|held| held.2 == "fan")
        .collect();
    assert_eq!(
        chapters,
        [
            in_volume(1.0, "fan", EXTRA_A),
            in_volume(1.0, "fan", EXTRA_A_AGAIN),
        ],
        "the same pages of two copies of v01 are no evidence of one extra"
    );
}

/// A copy pair scored under the copy bar says two chapters of one number are
/// not copies, so their pairs putting both on the same pages of one volume
/// file fold nothing (§5, controller's call 3): both stay shown, and decision
/// 6 refuses the second's overlapping run, as before the rule by pages.
#[test]
fn a_copy_pair_under_the_bar_keeps_two_chapters_on_one_volumes_pages_apart() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-extras-refuted",
        &[v01],
        &[(GROUP_A, v01, (4, 6)), (GROUP_B, v01, (4, 6))],
    );
    let conn = library.conn();
    copy_pair(&conn, GROUP_A, GROUP_B, 0.4, 8, 8);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", GROUP_A),
            in_volume(1.0, "fan", GROUP_B),
            in_volume(1.0, "raw", v01),
        ],
        "a pair at C 0.40 keeps both shown"
    );
    assert_eq!(report.unwritten_alignments, 1, "the second run is refused");
}

/// No link by pages joins two chapters a volume file holds on different pages
/// (§5). c001.6 [X] sits on c001.4's pages and c001.6 [Y] on c002.3's, and
/// their pair calls the two copies, so joined by their pages all four would be
/// one set and the edition would show one stretch of v01 for two. Each number
/// shows, and a Split of c001.4 or of c002.3 takes that chapter alone.
#[test]
fn a_link_by_pages_never_joins_two_stretches_of_a_volume() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-extras-two-stretches",
        &[v01],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_X, v01, (4, 6)),
            (EXTRA_Y, v01, (8, 10)),
            (EXTRA_B, v01, (8, 10)),
        ],
    );
    let conn = library.conn();
    copy_pair(&conn, EXTRA_X, EXTRA_Y, 0.6, 8, 8);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", EXTRA_A),
            in_volume(1.0, "fan", EXTRA_X),
            in_volume(1.0, "fan", EXTRA_B),
            spare_in_volume(1.0, "fan", EXTRA_Y),
            in_volume(1.0, "raw", v01),
        ]
    );
    for alone in [EXTRA_A, EXTRA_B] {
        let pair = volume_pair_id(&conn, alone, v01);
        assert_eq!(split_set(&conn, pair), BTreeSet::from([pair]), "{alone}");
    }
}

/// A copy follows its anchored copy into the volume by their links by number
/// alone (§4): c001.4 [B] goes with c001.4 [A] into v01, though [A]'s pages link
/// it to c001.6 [A], whose own copy anchors in v02.
#[test]
fn a_follower_reads_no_link_by_pages() {
    let (v01, v02) = ("S v01.cbz", "S v02.cbz");
    let follower = "S - c001.4 [B].cbz";
    let (tree, library) = extras_in(
        "placement-extras-follower-by-number",
        &[v01, v02],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_X, v01, (4, 6)),
            (EXTRA_Y, v02, (4, 6)),
        ],
    );
    let conn = library.conn();
    archives(tree.path(), &[&format!("fan/S/{follower}")], 3);
    rescan_fan(&conn);
    derive::derive(&conn).expect("derives with c001.4 [B] in the entry");
    copy_pair(&conn, EXTRA_A, follower, 0.8, 8, 8);
    copy_pair(&conn, EXTRA_X, EXTRA_Y, 0.8, 8, 8);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", follower),
            spare_in_volume(1.0, "fan", EXTRA_A),
            spare_in_volume(1.0, "fan", EXTRA_X),
            in_volume(1.0, "raw", v01),
            in_volume(2.0, "fan", EXTRA_Y),
            in_volume(2.0, "raw", v02),
        ],
        "no copy of c001.4 stays outside v01"
    );
}

/// A chapter the store holds as numbered by hand is no copy of another chapter
/// by its pages alone (§5). A placement or a turn as a spare loses that (O952).
#[test]
fn a_number_given_by_hand_keeps_a_chapter_off_another_chapters_pages() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-extras-hand-number",
        &[v01],
        &[(EXTRA_A, v01, (4, 6)), (EXTRA_A_AGAIN, v01, (4, 6))],
    );
    let conn = library.conn();
    conn.execute(
        "UPDATE member SET chapter_declared = 1.6, chapter_source = 'hand' WHERE sha256 = ?1",
        [digest_named(&conn, EXTRA_A_AGAIN)],
    )
    .expect("numbers c001.6 by hand");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", EXTRA_A),
            in_volume(1.0, "fan", EXTRA_A_AGAIN),
            in_volume(1.0, "raw", v01),
        ],
        "c001.6, numbered by hand, stays shown beside c001.4"
    );
}

/// Two chapters one number links are one set, so a number given by hand to one
/// of them keeps the whole set off another chapter's pages (§5): number 5
/// keeps a chapter shown beside c001.4, and a Split of either leaves the other.
#[test]
fn a_number_given_by_hand_keeps_its_copies_off_another_chapters_pages() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-extras-hand-number-set",
        &[v01],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_A_AGAIN, v01, (11, 13)),
            (GROUP_A, v01, (4, 6)),
        ],
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives with c001.6 on pages of its own");
    conn.execute(
        "UPDATE member SET chapter_declared = 5, chapter_source = 'hand' WHERE sha256 = ?1",
        [digest_named(&conn, EXTRA_A_AGAIN)],
    )
    .expect("numbers c001.6 by hand");
    volume_pair_runs(
        &conn,
        EXTRA_A_AGAIN,
        v01,
        0.95,
        &[((0, 2), (4, 6))],
        (3, 14),
    );
    copy_pair(&conn, EXTRA_A_AGAIN, GROUP_A, 0.95, 8, 8);

    for round in ["first", "second"] {
        derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", EXTRA_A),
                in_volume(1.0, "fan", EXTRA_A_AGAIN),
                spare_in_volume(1.0, "fan", GROUP_A),
                in_volume(1.0, "raw", v01),
            ],
            "{round} derive: number 5 shows one of its two copies beside c001.4"
        );
    }
    let pair = |name: &str| volume_pair_id(&conn, name, v01);
    assert_eq!(
        split_set(&conn, pair(EXTRA_A)),
        BTreeSet::from([pair(EXTRA_A)]),
        "a Split of c001.4 leaves number 5"
    );
    assert_eq!(
        split_set(&conn, pair(GROUP_A)),
        BTreeSet::from([pair(EXTRA_A_AGAIN), pair(GROUP_A)]),
        "a Split of number 5 leaves c001.4"
    );
}

/// A Split takes every copy derive folded: a chapter's better pair that derive
/// could not place it by (into a file no volume holds, into a volume no
/// library with matching on reaches with it, or outside the series a rule
/// holds it in) hides none of them.
#[test]
fn a_split_takes_each_copy_derive_folded_whatever_better_pair_it_holds() {
    let (v01, t01, v02) = ("S v01.cbz", "T v01.cbz", "S v02.cbz");
    let (held_in_s, unreached) = ("S - c002.9.cbz", EXTRA_A_THIRD);
    let on_4_to_6: Vec<(&str, &str, PageSpan)> = [EXTRA_A, EXTRA_A_AGAIN, unreached, held_in_s]
        .map(|chapter| (chapter, v01, (4, 6)))
        .to_vec();
    let (tree, library) = extras_in("placement-extras-better-pair", &[v01], &on_4_to_6);
    let conn = library.conn();
    archives(tree.path(), &["raw/T/T v01.cbz", "other/S/S v02.cbz"], 14);
    let raw = crate::scan::roots(&conn)
        .expect("reads the directories")
        .into_iter()
        .find(|root| root.path.ends_with("raw"))
        .expect("the raw directory");
    crate::scan::scan_root(&conn, &raw).expect("walks raw again");
    shelved_in(&conn, tree.path(), "other", &["Other"], None);
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         SELECT 10, id, 'prefix', ?1, 'path', 'S' FROM root WHERE path LIKE '%/fan'",
        [format!("S/{held_in_s}")],
    )
    .expect("a rule's literal series on c002.9");
    derive::derive(&conn).expect("derives with the other volumes");
    for (chapter, better) in [
        (EXTRA_A_AGAIN, "no-volume-holds-this".to_owned()),
        (unreached, digest_named(&conn, v02)),
        (held_in_s, digest_named(&conn, t01)),
    ] {
        let digest = digest_named(&conn, chapter);
        let own = chapter_matches::pairs(&conn)
            .expect("reads the pairs")
            .into_iter()
            .find(|pair| pair.new.chapter == digest)
            .expect("the chapter's pair into v01")
            .new;
        let best = NewChapterPair {
            other: better.clone(),
            c: 0.97,
            span: span_at(own.chapter_slots, 0.97),
            ..own
        };
        chapter_matches::store(&conn, &digest, &[best], &[&better], &mark(VERSION))
            .expect("stores the better pair");
    }

    derive::derive(&conn).expect("derives");

    let in_v01: Vec<Held> = held(&conn)
        .into_iter()
        .filter(|file| file.0 == Some(1.0) && file.2 == "fan")
        .collect();
    assert_eq!(
        in_v01,
        [
            in_volume(1.0, "fan", EXTRA_A),
            spare_in_volume(1.0, "fan", EXTRA_A_AGAIN),
            spare_in_volume(1.0, "fan", unreached),
            spare_in_volume(1.0, "fan", held_in_s),
        ],
        "the fixture: derive folds all four on v01's pages"
    );
    assert_eq!(
        split_set(&conn, volume_pair_id(&conn, EXTRA_A, v01)),
        on_4_to_6
            .iter()
            .map(|(chapter, volume, _)| volume_pair_id(&conn, chapter, volume))
            .collect(),
        "a Split of c001.4 takes all four"
    );
}

/// A place on a file that a later pair puts on the same pages as another
/// chapter of the edition opens that chapter's matching page once the file
/// is its spare (O768), as on any chapter copy set aside.
#[test]
fn a_place_on_an_extra_folded_by_its_pages_opens_the_shown_copys_page() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-extras-readers",
        &[v01],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_B, v01, (8, 10)),
            (EXTRA_B_AGAIN, v01, (11, 13)),
        ],
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives with three extras apart");
    let work = work_of(&conn, 1.0);
    assert_eq!(
        page_at(&conn, work, "fan", 7),
        Some((EXTRA_B_AGAIN.to_owned(), 1)),
        "the fixture: slot 7 is c002.5's second page"
    );
    a_place_and_a_note(&conn, work, "fan", 7);
    volume_pair_runs(
        &conn,
        EXTRA_B_AGAIN,
        v01,
        0.95,
        &[((0, 2), (8, 10))],
        (3, 14),
    );

    derive::derive(&conn).expect("derives with c002.5 on c002.3's pages");

    let page = Some((EXTRA_B.to_owned(), 1));
    assert_eq!(
        readers_rows(&conn),
        [("note", work, page.clone()), ("progress", work, page)],
        "both rows land on c002.3's second page, slot 4"
    );
}

const C010: &str = "S - c010.cbz";

/// The chapters of [`read_by_four`], in the order an edition holds them.
const FOUR: [&str; 4] = [EXTRA_A, EXTRA_B, EXTRA_B_AGAIN, C010];

/// The pages of v01 that three of [`FOUR`] are on, c002.3 and c002.5 the same.
const THREE_ON_V01: [(&str, PageSpan); 3] = [
    (EXTRA_A, (4, 6)),
    (EXTRA_B, (8, 10)),
    (EXTRA_B_AGAIN, (8, 10)),
];

/// v01 and [`FOUR`], of three pages each, S's entry under `fan` with no pair
/// yet. Reader 1 has a place and a note on the second page of the first
/// chapter, reader 2 on the second's, and so on.
fn read_by_four(label: &str) -> (crate::tests::TempDir, Library) {
    let fan = FOUR.map(|chapter| format!("fan/S/{chapter}"));
    let mut files = vec![("raw/S/S v01.cbz", 14)];
    files.extend(fan.iter().map(|file| (file.as_str(), 3)));
    let (tree, library) = shelf_paged(label, &files);
    {
        let conn = library.conn();
        readers_on(&conn, entry_id(&conn, "S"), "fan", 4);
    }
    (tree, library)
}

/// Readers 1 to `readers`, each with a place and a note on the second page of
/// a chapter of three pages of `work`'s edition `key`, in its order.
fn readers_on(conn: &Connection, work: i64, key: &str, readers: u32) {
    for (user, slot) in (1..=readers).zip((1..).step_by(3)) {
        conn.execute(
            "INSERT OR IGNORE INTO user (id, name, password_hash, role)
             VALUES (?1, 'reader ' || ?1, '!', 'user')",
            [user],
        )
        .expect("a reader");
        a_place_of(conn, user.into(), work, key, slot);
        a_note_of(conn, user.into(), work, key, slot);
    }
}

/// The page a reader's place opens and the one their note is on, as the
/// server answers them, and whether the note is stale.
type Opens = (Option<(String, i64)>, Option<(String, i64)>, bool);

/// The second page of the chapter `name`, for the place and the note alike.
fn second_page_of(name: &str, stale: bool) -> Opens {
    let page = Some((name.to_owned(), 1));
    (page.clone(), page, stale)
}

/// What the one place and the one note of each of readers 1 to `readers` open.
fn each_opens(conn: &Connection, readers: i64) -> Vec<Opens> {
    let work_in = |table: &str, user: i64| -> i64 {
        conn.query_row(
            &format!("SELECT work_id FROM {table} WHERE user_id = ?1"),
            [user],
            |r| r.get(0),
        )
        .expect("the reader's one row")
    };
    (1..=readers)
        .map(|user| {
            let (read, noted) = (work_in("progress", user), work_in("note", user));
            let place = crate::state::progress(conn, read, user)
                .expect("reads the place")
                .remove(0);
            let note = crate::state::notes(conn, noted, user)
                .expect("reads the notes")
                .notes
                .remove(0);
            (
                page_at(conn, read, &place.edition, place.slot.into()),
                page_at(conn, noted, &note.edition, note.slot.into()),
                note.stale,
            )
        })
        .collect()
}

/// `fan`'s directory given the key `en`.
fn keyed_en(conn: &Connection) {
    let keyed = conn.execute(
        "UPDATE root SET edition_key = 'en' WHERE edition_key = 'fan'",
        [],
    );
    assert_eq!(keyed, Ok(1), "one directory under fan");
}

/// What [`FOUR`] are once [`THREE_ON_V01`] are matched, under `en`.
fn three_placed_under_en() -> Vec<Held> {
    vec![
        in_volume(1.0, "en", EXTRA_A),
        in_volume(1.0, "en", EXTRA_B),
        spare_in_volume(1.0, "en", EXTRA_B_AGAIN),
        in_volume(1.0, "raw", "S v01.cbz"),
        in_entry("en", C010),
    ]
}

/// What the four readers open then: c002.5's the same page of c002.3, the copy
/// shown for it, every other the page they were on.
fn opened_beside_the_spare() -> Vec<Opens> {
    vec![
        second_page_of(EXTRA_A, false),
        second_page_of(EXTRA_B, false),
        second_page_of(EXTRA_B, true),
        second_page_of(C010, false),
    ]
}

/// (retired editions, moved positions, moved notes, waiting rows).
fn followed(report: &derive::DeriveReport) -> [usize; 4] {
    [
        report.retired_editions,
        report.moved_positions,
        report.moved_notes,
        report.waiting_rows,
    ]
}

/// Every match undone, [`FOUR`] are the entry's alone again under `en`, and
/// each reader opens the page they were on.
fn assert_undone(conn: &Connection, label: &str) {
    conn.execute("DELETE FROM chapter_match", [])
        .expect("undoes the matches");

    derive::derive(conn).expect("derives the undo");

    let mut undone = vec![in_volume(1.0, "raw", "S v01.cbz")];
    undone.extend(FOUR.map(|chapter| in_entry("en", chapter)));
    assert_eq!(held(conn), undone, "{label}: undone");
    assert_eq!(
        each_opens(conn, 4),
        FOUR.map(|chapter| second_page_of(chapter, false)),
        "{label}: undone"
    );
}

/// A derive that finds an entry's key changed and one of its chapters a spare
/// takes the old edition whole. Every place and note on it follows its page,
/// to the volume, to the entry's new edition, or to the copy shown for the
/// spare, and opens its own page again once the match is undone.
#[test]
fn readers_follow_an_entry_keyed_anew_as_one_of_its_chapters_becomes_a_spare() {
    let (_tree, library) = read_by_four("placement-keyed-and-spared");
    let conn = library.conn();
    keyed_en(&conn);
    on_v01s_pages(&conn, &THREE_ON_V01);

    let report = derive::derive(&conn).expect("derives the key and the matches");

    assert_eq!(held(&conn), three_placed_under_en());
    assert_eq!(each_opens(&conn, 4), opened_beside_the_spare());
    assert_eq!(followed(&report), [1, 4, 4, 0]);
    assert_settled(&conn, "keyed and spared");
    assert_undone(&conn, "keyed and spared");
}

/// A directory takes another key, and before a derive runs a chapter's pair
/// with its volume is split: a set key waits for a derive, and a Split brings
/// one. The chapter was a spare there and is an extra of its own again, on a
/// work none of the old edition's members is on.
#[test]
fn readers_of_a_spare_follow_it_out_of_its_volume_as_its_key_changes() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-spare-leaves-keyed",
        &[v01],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_A_AGAIN, v01, (0, 2)),
            (EXTRA_B, v01, (8, 10)),
        ],
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives");
    readers_on(&conn, work_of(&conn, 1.0), "fan", 3);
    conn.execute(
        "DELETE FROM chapter_match WHERE id = ?1",
        [volume_pair_id(&conn, EXTRA_A_AGAIN, v01)],
    )
    .expect("the pair measured anew");
    on_v01s_pages(&conn, &[(EXTRA_A_AGAIN, (4, 6))]);
    derive::derive(&conn).expect("derives the fold");
    assert!(held(&conn).contains(&spare_in_volume(1.0, "fan", EXTRA_A_AGAIN)));

    keyed_en(&conn);
    for pair in split_set(&conn, volume_pair_id(&conn, EXTRA_A, v01)) {
        conn.execute(
            "UPDATE chapter_match SET state = 'split' WHERE id = ?1",
            [pair],
        )
        .expect("splits");
    }
    let report = derive::derive(&conn).expect("derives the key and the Split");

    assert_eq!(report.waiting_rows, 0);
    assert_eq!(
        each_opens(&conn, 3),
        [EXTRA_A, EXTRA_A_AGAIN, EXTRA_B].map(|chapter| second_page_of(chapter, false))
    );
    assert_settled(&conn, "keyed and split");
}

/// An edition under an older key stands where a person labelled it, and stood
/// where a derive left it before one took such editions (O709). Once a match
/// makes one of its chapters a spare it goes either way, and every place and
/// note on it follows its page, those on the other chapters too.
#[test]
fn readers_follow_an_edition_under_an_older_key_as_one_of_its_chapters_becomes_a_spare() {
    for labelled in [true, false] {
        let label = format!("labelled {labelled}");
        let (_tree, library) = read_by_four(&format!("placement-older-key-{labelled}"));
        let conn = library.conn();
        older_key_stands(&conn, labelled);
        on_v01s_pages(&conn, &THREE_ON_V01);

        let report = derive::derive(&conn).expect("derives the matches");

        assert_eq!(held(&conn), three_placed_under_en(), "{label}");
        assert_eq!(each_opens(&conn, 4), opened_beside_the_spare(), "{label}");
        assert_eq!(followed(&report), [1, 4, 4, 0], "{label}");
        assert_settled(&conn, &label);
        assert_undone(&conn, &label);
    }
}

/// [`FOUR`] under `en` since a derive, beside their edition `fan`, which
/// stands with its readers for the label a person gave it, and has it still
/// where `labelled`.
fn older_key_stands(conn: &Connection, labelled: bool) {
    let label = |hand: Option<&str>| {
        let set = conn.execute(
            "UPDATE edition SET label_hand = ?1 WHERE key = 'fan'",
            [hand],
        );
        assert_eq!(set, Ok(1), "one edition fan");
    };
    label(Some("Extras"));
    keyed_en(conn);
    derive::derive(conn).expect("derives the key");
    if !labelled {
        label(None);
    }
    let mut both = vec![in_volume(1.0, "raw", "S v01.cbz")];
    for key in ["en", "fan"] {
        both.extend(FOUR.map(|chapter| in_entry(key, chapter)));
    }
    assert_eq!(held(conn), both, "the fixture: both keys stand");
}

/// Where the reader has a place under both keys, the one saved last shows and
/// the other waits under the old key, as after a key change alone (O709); both
/// their notes follow or stay on their page. Undoing the match changes neither.
#[test]
fn the_newer_of_two_places_shows_as_an_edition_under_an_older_key_goes_for_a_spare() {
    for old_is_newer in [true, false] {
        let label = format!("the old key's the newer {old_is_newer}");
        let (_tree, library) = read_by_four(&format!("placement-both-keys-{old_is_newer}"));
        let conn = library.conn();
        older_key_stands(&conn, true);
        let entry = entry_id(&conn, "S");
        // c010's pages are slots 9 to 11 under both keys, and reader 4 is on
        // its second under `fan`.
        a_place_of(&conn, 4, entry, "en", 11);
        for (key, newer) in [("fan", old_is_newer), ("en", !old_is_newer)] {
            let at = format!("2026-12-0{} 00:00:00", if newer { 2 } else { 1 });
            let dated = conn.execute(
                "UPDATE progress SET updated = ?1 WHERE user_id = 4 AND edition = ?2",
                [at.as_str(), key],
            );
            assert_eq!(dated, Ok(1), "one place under {key}");
        }
        on_v01s_pages(&conn, &THREE_ON_V01);

        let report = derive::derive(&conn).expect("derives the matches");

        let page_named = |key: &str| -> i64 {
            conn.query_row(
                "SELECT at_page FROM progress WHERE user_id = 4 AND work_id = ?1 AND edition = ?2",
                rusqlite::params![entry, key],
                |r| r.get(0),
            )
            .expect("a place under each key")
        };
        let (shown, waits) = if old_is_newer { (1, 2) } else { (2, 1) };
        let moved = 3 + usize::from(old_is_newer);
        assert_eq!(followed(&report), [1, moved, 4, 1], "{label}");
        let assert_places = |when: &str| {
            assert_eq!(
                (page_named("en"), page_named("fan")),
                (shown, waits),
                "{label}, {when}"
            );
            let first = &crate::state::progress(&conn, entry, 4).expect("reads the places")[0];
            let opens = page_at(&conn, entry, &first.edition, first.slot.into());
            assert_eq!(opens, Some((C010.to_owned(), shown)), "{label}, {when}");
            let note = &crate::state::notes(&conn, entry, 4).expect("reads the notes");
            let [note] = note.notes.as_slice() else {
                panic!("{label}, {when}: one note: {note:?}");
            };
            assert!(!note.stale, "{label}, {when}: {note:?}");
        };
        assert_places("matched");
        conn.execute("DELETE FROM chapter_match", [])
            .expect("undoes the matches");
        derive::derive(&conn).expect("derives the undo");
        assert_places("undone");
    }
}

/// A directory given a key another copy of its volume shows under leaves its
/// readers' places and notes waiting: that copy's edition stands once the
/// directory has its own key back, and no retirement carries rows off it (O968).
/// They open their own page again then.
#[test]
fn readers_wait_while_their_volumes_key_shows_another_copy() {
    let (_tree, library) = shelf_paged(
        "placement-volume-key-shared",
        &[("raw/S/S v01 [A].cbz", 14), ("fan/S/S v01.cbz", 14)],
    );
    let conn = library.conn();
    a_place_and_a_note(&conn, work_of(&conn, 1.0), "fan", 5);
    let page = Some(("S v01.cbz".to_owned(), 5));
    assert_eq!(
        each_opens(&conn, 1),
        [(page.clone(), page.clone(), false)],
        "the fixture"
    );
    fans_key(&conn, "raw");

    let report = derive::derive(&conn).expect("derives the key");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01 [A].cbz"),
            spare_in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(
        followed(&report),
        [1, 0, 0, 2],
        "both rows are counted waiting"
    );
    assert_settled(&conn, "one key");
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(each_opens(&conn, 1), [(page.clone(), page, false)]);
}

/// A chapter whose directory is given a key another directory's chapters show
/// under is a spare there of one of another number on the volume's same pages.
/// By number alone both would show, so its place and note follow to that key
/// as after any key change (O709), unless a copy of its own number is ahead of
/// it there: then they wait for the key it had, as a volume's do.
#[test]
fn readers_of_a_chapter_given_anothers_key_wait_only_behind_a_copy_of_its_number() {
    let twin = "S - c001.6 [Z].cbz";
    for behind in [false, true] {
        let label = format!("behind a copy of its number {behind}");
        let tree = crate::tests::tempdir(&format!("placement-chapter-key-shared-{behind}"));
        archives(tree.path(), &["raw/S/S v01.cbz"], 14);
        archives(tree.path(), &[&format!("en/S/{EXTRA_A}")], 3);
        archives(tree.path(), &[&format!("fan/S/{EXTRA_A_AGAIN}")], 3);
        if behind {
            archives(tree.path(), &[&format!("en/S/{twin}")], 3);
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        for key in ["raw", "en", "fan"] {
            shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
        }
        derive::derive(&conn).expect("derives before pairing");
        on_v01s_pages(&conn, &[(EXTRA_A, (4, 6)), (EXTRA_A_AGAIN, (4, 6))]);
        if behind {
            on_v01s_pages(&conn, &[(twin, (4, 6))]);
            copy_pair(&conn, EXTRA_A_AGAIN, twin, 0.8, 8, 8);
        }
        derive::derive(&conn).expect("derives the matches");
        a_place_and_a_note(&conn, work_of(&conn, 1.0), "fan", 1);
        let own = [second_page_of(EXTRA_A_AGAIN, false)];
        assert_eq!(each_opens(&conn, 1), own, "{label}: the fixture");
        fans_key(&conn, "en");

        let report = derive::derive(&conn).expect("derives the key");

        let mut shared = vec![
            in_volume(1.0, "en", EXTRA_A),
            spare_in_volume(1.0, "en", EXTRA_A_AGAIN),
            in_volume(1.0, "raw", "S v01.cbz"),
        ];
        if behind {
            shared.insert(1, spare_in_volume(1.0, "en", twin));
        }
        assert_eq!(held(&conn), shared, "{label}");
        if behind {
            assert_eq!(followed(&report)[..3], [1, 0, 0], "{label}");
            fans_key(&conn, "fan");
            derive::derive(&conn).expect("derives its own key again");
            assert_eq!(each_opens(&conn, 1), own, "{label}: its own key again");
        } else {
            assert_eq!(followed(&report), [1, 1, 1, 0], "{label}");
            assert_eq!(
                each_opens(&conn, 1),
                [second_page_of(EXTRA_A, true)],
                "{label}"
            );
        }
    }
}

/// A chapter that is a spare only by its volume's pages is asked too: its
/// directory takes a key under which another shows a copy of that chapter, and
/// that chapter's readers wait. Those of the chapter shown before wait only while
/// it is hidden too: it is behind no copy of its own number.
#[test]
fn readers_of_a_spare_wait_where_it_goes_behind_another_copy() {
    let (v01, twin) = ("S v01.cbz", "S - c001.6 [Z].cbz");
    let tree = crate::tests::tempdir("placement-spare-behind-another");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    archives(tree.path(), &[&format!("en/S/{twin}")], 3);
    for chapter in [EXTRA_A, EXTRA_A_AGAIN] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["raw", "en", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    for (chapter, height) in [(EXTRA_A, 1200), (EXTRA_A_AGAIN, 1200), (twin, 1900)] {
        crate::copies::put_height(&conn, &digest_named(&conn, chapter), Some(height))
            .expect("a height");
    }
    copy_pair(&conn, EXTRA_A_AGAIN, twin, 0.8, 8, 8);
    on_v01s_pages(
        &conn,
        &[(EXTRA_A, (4, 6)), (EXTRA_A_AGAIN, (0, 2)), (twin, (0, 2))],
    );
    derive::derive(&conn).expect("derives each on its own pages");
    readers_on(&conn, work_of(&conn, 1.0), "fan", 2);
    let measured_on = |chapter: &str, pages: PageSpan| {
        conn.execute(
            "DELETE FROM chapter_match WHERE id = ?1",
            [volume_pair_id(&conn, chapter, v01)],
        )
        .expect("the pair measured anew");
        on_v01s_pages(&conn, &[(chapter, pages)]);
    };
    measured_on(EXTRA_A_AGAIN, (4, 6));
    measured_on(twin, (4, 6));
    derive::derive(&conn).expect("derives the fold");
    let apart = [
        in_volume(1.0, "en", twin),
        in_volume(1.0, "fan", EXTRA_A),
        spare_in_volume(1.0, "fan", EXTRA_A_AGAIN),
        in_volume(1.0, "raw", v01),
    ];
    assert_eq!(held(&conn), apart, "the fixture");
    let own = each_opens(&conn, 2);
    assert_eq!(
        own,
        [
            second_page_of(EXTRA_A, false),
            second_page_of(EXTRA_A, true)
        ],
        "the fixture"
    );

    fans_key(&conn, "en");
    let report = derive::derive(&conn).expect("derives the key");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "en", twin),
            spare_in_volume(1.0, "en", EXTRA_A),
            spare_in_volume(1.0, "en", EXTRA_A_AGAIN),
            in_volume(1.0, "raw", v01),
        ]
    );
    assert_eq!(followed(&report)[..3], [1, 0, 0]);
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(held(&conn), apart);
    assert_eq!(each_opens(&conn, 2), own);

    // The chapter shown is off those pages as the key changes, so it is shown
    // under the new key too, and its reader goes there.
    fans_key(&conn, "en");
    measured_on(EXTRA_A, (0, 2));
    let report = derive::derive(&conn).expect("derives the key and the match");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "en", EXTRA_A),
            in_volume(1.0, "en", twin),
            spare_in_volume(1.0, "en", EXTRA_A_AGAIN),
            in_volume(1.0, "raw", v01),
        ]
    );
    assert_eq!(followed(&report)[..3], [1, 1, 1]);
    fans_key(&conn, "fan");
    measured_on(EXTRA_A, (4, 6));
    derive::derive(&conn).expect("derives its own key and match again");
    assert_eq!(held(&conn), apart);
    assert_eq!(each_opens(&conn, 2), own);
}

/// A chapter that is a spare of another only by its volume's pages goes behind
/// the volume's copy with it, so its readers' rows wait as that copy's do.
#[test]
fn readers_wait_where_a_chapter_goes_behind_a_volume_under_another() {
    let (v01, alt) = ("S v01.cbz", "S v01 [Z].cbz");
    let tree = crate::tests::tempdir("placement-behind-a-volume-under-another");
    archives(tree.path(), &["raw/S/S v01.cbz", "alt/S/S v01 [Z].cbz"], 14);
    for chapter in [EXTRA_A, EXTRA_A_AGAIN] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["raw", "alt", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    for (chapter, height) in [(EXTRA_A, 1200), (EXTRA_A_AGAIN, 1900)] {
        crate::copies::put_height(&conn, &digest_named(&conn, chapter), Some(height))
            .expect("a height");
    }
    on_v01s_pages(&conn, &[(EXTRA_A, (4, 6))]);
    derive::derive(&conn).expect("derives the first chapter's match");
    a_place_and_a_note(&conn, work_of(&conn, 1.0), "fan", 1);
    let own = [second_page_of(EXTRA_A, false)];
    assert_eq!(each_opens(&conn, 1), own, "the fixture");

    on_v01s_pages(&conn, &[(EXTRA_A_AGAIN, (4, 6))]);
    fans_key(&conn, "alt");
    let report = derive::derive(&conn).expect("derives the key and the match");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "alt", alt),
            spare_in_volume(1.0, "alt", EXTRA_A),
            spare_in_volume(1.0, "alt", EXTRA_A_AGAIN),
            in_volume(1.0, "raw", v01),
        ]
    );
    assert_eq!(followed(&report)[..3], [1, 0, 0]);
    conn.execute(
        "DELETE FROM chapter_match WHERE id = ?1",
        [volume_pair_id(&conn, EXTRA_A_AGAIN, v01)],
    )
    .expect("the match goes");
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(each_opens(&conn, 1), own);
}

/// A volume's spare chapters neither hold its readers back nor take their own
/// along: its directory takes its own key again as theirs takes one under which
/// a third shows the volume. The chapters' readers wait for their own key.
#[test]
fn readers_follow_a_volume_whose_spare_chapter_goes_behind_another_copy() {
    let (v01, alt) = ("S v01.cbz", "S v01 [Z].cbz");
    let tree = crate::tests::tempdir("placement-volume-parts-from-its-spare");
    archives(tree.path(), &["raw/S/S v01.cbz", "alt/S/S v01 [Z].cbz"], 14);
    archives(tree.path(), &[&format!("fan/S/{EXTRA_A}")], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["raw", "alt", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    let alts_key = |key: &str| {
        conn.execute(
            "UPDATE root SET edition_key = ?1 WHERE path LIKE '%/alt'",
            [key],
        )
        .expect("a key");
    };
    derive::derive(&conn).expect("derives before pairing");
    on_v01s_pages(&conn, &[(EXTRA_A, (4, 6))]);
    derive::derive(&conn).expect("derives the match");
    let work = work_of(&conn, 1.0);
    readers_on(&conn, work, "alt", 2);
    for table in ["progress", "note"] {
        conn.execute(&format!("DELETE FROM {table} WHERE user_id = 1"), [])
            .expect("reader 1's rows go");
    }
    a_place_and_a_note(&conn, work, "fan", 1);
    let own = each_opens(&conn, 2);
    let on_the_volume = Some((alt.to_owned(), 4));
    assert_eq!(
        own,
        [
            second_page_of(EXTRA_A, false),
            (on_the_volume.clone(), on_the_volume, false)
        ],
        "the fixture"
    );
    alts_key("fan");
    derive::derive(&conn).expect("derives the volume under the chapter's key");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", alt),
            spare_in_volume(1.0, "fan", EXTRA_A),
            in_volume(1.0, "raw", v01),
        ],
        "the fixture"
    );

    alts_key("alt");
    fans_key(&conn, "raw");
    let report = derive::derive(&conn).expect("derives the keys");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "alt", alt),
            in_volume(1.0, "raw", v01),
            spare_in_volume(1.0, "raw", EXTRA_A),
        ]
    );
    assert_eq!(followed(&report)[..3], [1, 1, 1]);
    assert_eq!(each_opens(&conn, 2)[1], own[1]);
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives the chapter's own key again");
    assert_eq!(each_opens(&conn, 2), own);
}

/// `fan`'s directory given the key `key`.
fn fans_key(conn: &Connection, key: &str) {
    let keyed = conn.execute(
        "UPDATE root SET edition_key = ?1 WHERE path LIKE '%/fan'",
        [key],
    );
    assert_eq!(keyed, Ok(1), "one directory fan");
}

/// A volume held under two keys, each with a copy set apart: every copy keeps
/// its number, and the label a person gave it, from one derive to the next, as
/// no key's copies take another key's number (O973). So do volumes' copies and
/// chapters', with the switch on, and with it off where one library alone holds
/// a copy.
#[test]
fn copies_set_apart_under_two_keys_keep_their_numbers() {
    const A: &[&str] = &["A"];
    const B: &[&str] = &["B"];
    const AB: &[&str] = &["A", "B"];
    type Shelf = (&'static str, bool, &'static [Directory]);
    type Directory = (
        &'static str,
        &'static [&'static str],
        &'static str,
        &'static [(&'static str, usize)],
    );
    let shelves: [Shelf; 4] = [
        (
            "two copies of a volume",
            true,
            &[
                ("en", A, "en", &[("S v01.cbz", 14), ("S v01 [alt].cbz", 14)]),
                (
                    "raw",
                    A,
                    "raw",
                    &[("S v01.cbz", 14), ("S v01 [alt].cbz", 14)],
                ),
            ],
        ),
        (
            "each library its own copies",
            false,
            &[
                ("en-a", A, "en", &[("S v01.cbz", 14)]),
                ("en-b", B, "en", &[("S v01 [alt].cbz", 14)]),
                ("raw-a", A, "raw", &[("S v01.cbz", 14)]),
                ("raw-b", B, "raw", &[("S v01 [alt].cbz", 14)]),
            ],
        ),
        (
            "two copies of a chapter",
            true,
            &[
                ("own", A, "own", &[("S v01.cbz", 14)]),
                ("en", A, "en", &[(EXTRA_B, 3), (EXTRA_B_AGAIN, 3)]),
                ("raw", A, "raw", &[(EXTRA_A, 3), (EXTRA_A_AGAIN, 3)]),
            ],
        ),
        (
            "chapters beside the volume's file",
            false,
            &[
                ("en-v", A, "en", &[("S v01.cbz", 14)]),
                ("raw-v", A, "raw", &[("S v01 [alt].cbz", 14)]),
                ("en", AB, "en", &[(EXTRA_B, 3)]),
                ("raw", AB, "raw", &[(EXTRA_A, 3)]),
            ],
        ),
    ];
    for (at, (label, switch, directories)) in shelves.into_iter().enumerate() {
        let tree = crate::tests::tempdir(&format!("placement-two-keys-apart-{at}"));
        let mut chapters = Vec::new();
        for (directory, _, _, files) in directories {
            for (file, pages) in *files {
                archives(tree.path(), &[&format!("{directory}/S/{file}")], *pages);
                if *pages == 3 {
                    chapters.push((*file, (4, 6)));
                }
            }
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        for (directory, libraries, key, _) in directories {
            shelved_in(&conn, tree.path(), directory, libraries, Some(key));
        }
        show_each_copy(&conn, "A", switch);
        derive::derive(&conn).expect("derives before pairing");
        if !chapters.is_empty() {
            on_v01s_pages(&conn, &chapters);
        }
        derive::derive(&conn).expect("derives");

        let v01s = work_of(&conn, 1.0);
        let keys: Vec<String> = copy_of_editions(&conn, v01s)
            .into_iter()
            .filter_map(|(key, copy_of)| copy_of.map(|_| key))
            .collect();
        for key in ["en-2", "raw-2"] {
            assert_eq!(
                members_under(&conn, v01s, key).len(),
                1,
                "{label}: {keys:?}"
            );
        }
        let labels = || -> Vec<(String, Option<String>)> {
            conn.prepare(
                "SELECT key, label_hand FROM edition WHERE copy_of IS NOT NULL ORDER BY key",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .expect("reads the copies' labels")
        };
        conn.execute(
            "UPDATE edition SET label = key || ' by hand', label_hand = key || ' by hand'
              WHERE copy_of IS NOT NULL",
            [],
        )
        .expect("labels each copy");
        let labelled = labels();
        for derived in ["second", "third", "fourth"] {
            assert_settled(&conn, &format!("{label}, {derived}"));
            assert_eq!(labels(), labelled, "{label}, {derived}");
        }
    }
}

/// A derive that places every chapter of an entry in a volume whose own file
/// has their key makes them the volume's `fan-2`. Where one becomes a spare and
/// a place stands on a chapter after it, the entry cannot fold into the volume,
/// and its rows go to `fan-2` rather than onto the volume's own file (O971).
#[test]
fn readers_follow_a_whole_entry_placed_beside_the_file_of_their_key() {
    let copy = "S - c004 [Z].cbz";
    let c005 = "S - c005.cbz";
    let v01 = "S v01.cbz";
    let tree = crate::tests::tempdir("placement-whole-entry");
    archives(tree.path(), &["own/S/S v01.cbz"], 14);
    for chapter in [C004, copy, c005] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "own", &["A"], Some("fan"));
    shelved_in(&conn, tree.path(), "fan", &["A", "B"], Some("fan"));
    derive::derive(&conn).expect("derives");
    readers_on(&conn, entry_id(&conn, "S"), "fan", 3);
    on_v01s_pages(&conn, &[(C004, (0, 2)), (copy, (0, 2)), (c005, (4, 6))]);

    let report = derive::derive(&conn).expect("derives the matches");

    let shown = each_opens(&conn, 3);
    assert_eq!(
        held_by_v01(&conn),
        [
            in_volume(1.0, "fan", v01),
            in_volume(1.0, "fan-2", copy),
            in_volume(1.0, "fan-2", c005),
            spare_in_volume(1.0, "fan-2", C004),
        ]
    );
    assert_eq!(
        shown,
        [
            second_page_of(copy, false),
            second_page_of(copy, true),
            second_page_of(c005, false),
        ]
    );
    assert_eq!(followed(&report), [1, 3, 3, 0]);
}

/// A volume's only chapter is its `fan-2`, with every switch off, where a
/// library reaches it and not the volume's own file. As that file is replaced
/// and a chapter arrives on the same pages, the two take the number the one that
/// arrives had. The chapter was no copy set apart, whose key a switch would
/// bring back, so its place and note follow to the copy shown (O971).
#[test]
fn readers_follow_a_volumes_only_chapter_as_one_on_its_pages_arrives() {
    let raw = "S v02 [raw].cbz";
    let tree = crate::tests::tempdir("placement-only-chapter");
    for volume in [
        "vols/S/S v01.cbz",
        "vols/S/S v02.cbz",
        "other/S/S v01 [alt].cbz",
    ] {
        archives(tree.path(), &[volume], 20);
    }
    archives(tree.path(), &[&format!("raw/S/{raw}")], 20);
    for chapter in [C001, C002, C020] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for (directory, libraries, key) in [
        ("vols", &["A"][..], "fan"),
        ("other", &["C"], "fan"),
        ("raw", &["A"], "raw"),
        ("fan", &["A", "B"], "fan"),
    ] {
        shelved_in(&conn, tree.path(), directory, libraries, Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    on_pages_of(&conn, "S v01.cbz", 0.92, &[(C001, (4, 6)), (C002, (8, 10))]);
    on_pages_of(&conn, raw, 0.92, &[(C020, (0, 2))]);
    derive::derive(&conn).expect("derives");
    let v02 = work_holding(&conn, C020);
    assert_eq!(members_under(&conn, v02, "fan-2"), [C020], "the fixture");
    a_place_and_a_note(&conn, v02, "fan-2", 1);
    std::fs::remove_file(tree.path().join("vols/S/S v02.cbz")).expect("removes v02's file");
    archives(tree.path(), &["vols/S/S v02 [new].cbz"], 20);
    rescan(&conn, "vols");
    on_pages_of(&conn, raw, 0.97, &[(C001, (0, 2))]);

    let report = derive::derive(&conn).expect("derives the arrival");

    assert_eq!(members_under(&conn, v02, "fan-2"), [""; 0]);
    assert_eq!(members_under(&conn, v02, "fan-3"), [C001]);
    assert_eq!(each_opens(&conn, 1), [second_page_of(C001, true)]);
    assert_eq!(followed(&report), [1, 1, 1, 0]);
}

/// With "Show each copy as an edition of its own" on, each copy of a
/// chapter placed in a volume is an edition of its own, as a volume's copy
/// is (O768): keyed `<key>-N` in pick order, each aligned with the volume
/// by its own pair, and each keeping its key on every derive while it stays
/// apart, whichever other copy goes.
#[test]
fn with_each_copy_an_edition_a_volumes_chapter_copies_are_editions_of_their_own() {
    let v01 = "S v01.cbz";
    let (_tree, library) = extras_in(
        "placement-extras-each-copy",
        &[v01],
        &[
            (EXTRA_A, v01, (4, 6)),
            (EXTRA_A_AGAIN, v01, (4, 6)),
            (EXTRA_A_THIRD, v01, (4, 6)),
            (EXTRA_B, v01, (8, 10)),
        ],
    );
    let conn = library.conn();
    show_each_copy(&conn, "Manga", true);
    for name in [EXTRA_A, EXTRA_A_AGAIN, EXTRA_A_THIRD] {
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(1600))
            .expect("stores the height");
    }

    let first = derive::derive(&conn).expect("derives");

    let apart = [
        in_volume(1.0, "fan", EXTRA_A),
        in_volume(1.0, "fan", EXTRA_B),
        in_volume(1.0, "fan-2", EXTRA_A_AGAIN),
        in_volume(1.0, "fan-3", EXTRA_A_THIRD),
        in_volume(1.0, "raw", v01),
    ];
    assert_eq!(held(&conn), apart, "each copy set aside is an edition");
    let work = work_of(&conn, 1.0);
    assert_eq!(
        copy_of_editions(&conn, work),
        [
            ("fan".to_owned(), None),
            ("fan-2".to_owned(), Some("fan".to_owned())),
            ("fan-3".to_owned(), Some("fan".to_owned())),
            ("raw".to_owned(), None),
        ],
        "each a copy of `fan`"
    );
    let aligned = [
        ("raw".to_owned(), "fan".to_owned(), on_v01((0, 2), (3, 5))),
        ("raw".to_owned(), "fan-2".to_owned(), one_chapter_on_v01()),
        ("raw".to_owned(), "fan-3".to_owned(), one_chapter_on_v01()),
    ];
    assert_eq!(solved_runs(&conn, work), aligned, "each by its own pair");
    assert_eq!(
        (first.unwritten_alignments, first.copy_editions),
        (0, 2),
        "nothing refused, two copy editions"
    );

    derive::derive(&conn).expect("derives again");

    assert_eq!(held(&conn), apart, "a second derive keeps every key");
    assert_eq!(solved_runs(&conn, work_of(&conn, 1.0)), aligned);

    crate::copies::put_height(&conn, &digest_named(&conn, EXTRA_A_THIRD), Some(1800))
        .expect("stores the height");

    derive::derive(&conn).expect("derives with c001.8 taller");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "fan", EXTRA_A_THIRD),
            in_volume(1.0, "fan", EXTRA_B),
            in_volume(1.0, "fan-2", EXTRA_A_AGAIN),
            in_volume(1.0, "fan-3", EXTRA_A),
            in_volume(1.0, "raw", v01),
        ],
        "c001.8 shows; c001.6 keeps fan-2 and c001.4 takes the key c001.8 left"
    );

    let split: i64 = conn
        .query_row(
            "SELECT id FROM chapter_match WHERE chapter = ?1 AND kind = 'volume'",
            [digest_named(&conn, EXTRA_A_AGAIN)],
            |r| r.get(0),
        )
        .expect("c001.6's pair");
    chapter_matches::set_state(&conn, &[split], crate::matches::State::Split, None)
        .expect("splits c001.6 from v01");

    derive::derive(&conn).expect("derives after the split");

    let in_v01: Vec<Held> = held(&conn)
        .into_iter()
        .filter(|held| held.0 == Some(1.0))
        .collect();
    assert_eq!(
        in_v01,
        [
            in_volume(1.0, "fan", EXTRA_A_THIRD),
            in_volume(1.0, "fan", EXTRA_B),
            in_volume(1.0, "fan-3", EXTRA_A),
            in_volume(1.0, "raw", v01),
        ],
        "c001.4 keeps its key when c001.6 goes"
    );
}

const C001: &str = "S - c001.cbz";
const C002_Y: &str = "S - c002 [Y].cbz";
const C002_Z: &str = "S - c002 [Z].cbz";

/// v01 and `chapters`, all under `fan/S/`, so v01's own file has its chapters'
/// key and they are the edition `fan-N`, in one library showing each copy as
/// an edition of its own: each chapter of three pages, paired with v01 on the
/// pages beside it, and derived since.
fn under_the_volumes_key(
    label: &str,
    chapters: &[(&str, PageSpan)],
) -> (crate::tests::TempDir, Library) {
    let mut files = vec![
        ("raw/S/S v02.cbz".to_owned(), 14),
        ("fan/S/S v01.cbz".to_owned(), 14),
    ];
    files.extend(
        chapters
            .iter()
            .map(|(chapter, _)| (format!("fan/S/{chapter}"), 3)),
    );
    let paged: Vec<(&str, usize)> = files
        .iter()
        .map(|(file, pages)| (file.as_str(), *pages))
        .collect();
    let (tree, library) = shelf_paged(label, &paged);
    {
        let conn = library.conn();
        show_each_copy(&conn, "Manga", true);
        on_v01s_pages(&conn, chapters);
        derive::derive(&conn).expect("derives");
    }
    (tree, library)
}

/// Each of `chapters` paired with v01, its three pages on those beside it.
fn on_v01s_pages(conn: &Connection, chapters: &[(&str, PageSpan)]) {
    for &(chapter, pages) in chapters {
        volume_pair_runs(
            conn,
            chapter,
            "S v01.cbz",
            0.95,
            &[((0, 2), pages)],
            (3, 14),
        );
    }
}

/// What v01's work holds.
fn held_by_v01(conn: &Connection) -> Vec<Held> {
    held(conn)
        .into_iter()
        .filter(|file| file.0 == Some(1.0))
        .collect()
}

/// A second derive leaves every row of the works and the readers as it is.
fn assert_settled(conn: &Connection, label: &str) {
    let rows = works_and_readers(conn);

    derive::derive(conn).expect("derives again");

    assert_eq!(works_and_readers(conn), rows, "{label}: a second derive");
}

/// Under the volume file's own key the chapters are an edition `<key>-N`, and
/// a copy set apart from them never takes that key, or a place on another
/// chapter would open the copy's pages (O768): a place and a note on c001, and
/// on either copy of c002, open their page whether c002's other copy arrives now
/// or was a chapter of the edition before the pair that makes it a copy. Those on
/// the copy set apart go with it, as it is a copy of the volume's key and not of
/// the chapters'.
#[test]
fn a_copy_set_apart_leaves_the_chapters_their_key() {
    let (c001, c002, shown) = ((C001, (4, 6)), (C002, (8, 10)), (C002_Z, (8, 10)));
    for (late, slot, chapter) in [
        (true, 1, C001),
        (true, 4, C002),
        (false, 1, C001),
        (false, 4, C002_Z),
    ] {
        let label = format!("c002 [Z] late: {late}, slot {slot}");
        let (alone, apart) = ([c001, c002], [c001, (C002_Z, (11, 13)), c002]);
        let (tree, library) = under_the_volumes_key(
            &format!("placement-chapters-key-{late}-{slot}"),
            if late { &alone } else { &apart },
        );
        let conn = library.conn();
        let work = work_of(&conn, 1.0);
        assert!(
            held_by_v01(&conn).contains(&in_volume(1.0, "fan-2", C001)),
            "the fixture: fan-2 is the chapters' key"
        );
        a_place_and_a_note(&conn, work, "fan-2", slot);
        if late {
            archives(tree.path(), &[&format!("fan/S/{C002_Z}")], 3);
            rescan_fan(&conn);
            derive::derive(&conn).expect("derives with c002 [Z] in the entry");
        }
        on_v01s_pages(&conn, &[shown]);
        copy_pair(&conn, C002, C002_Z, 0.8, 8, 8);

        derive::derive(&conn).expect("derives with two copies of c002");

        assert_eq!(
            held_by_v01(&conn),
            [
                in_volume(1.0, "fan", "S v01.cbz"),
                in_volume(1.0, "fan-2", C001),
                in_volume(1.0, "fan-2", C002_Z),
                in_volume(1.0, "fan-3", C002),
            ],
            "{label}: the copy takes a key of its own"
        );
        let page = Some((chapter.to_owned(), 1));
        assert_eq!(
            readers_rows(&conn),
            [("note", work, page.clone()), ("progress", work, page)],
            "{label}"
        );
        assert_settled(&conn, &label);
    }
}

/// Two copies set apart in one derive leave the chapters their key too, here
/// copies by their pages alone, from an edition that held every file as a
/// chapter (O768): a place on a chapter that is no copy opens its own page.
#[test]
fn copies_set_apart_together_leave_the_chapters_their_key() {
    for (slot, chapter) in [(1, EXTRA_A), (10, EXTRA_B)] {
        let (_tree, library) = under_the_volumes_key(
            &format!("placement-chapters-key-two-{slot}"),
            &[
                (EXTRA_A, (4, 6)),
                (EXTRA_A_AGAIN, (0, 2)),
                (EXTRA_A_THIRD, (11, 13)),
                (EXTRA_B, (8, 10)),
            ],
        );
        let conn = library.conn();
        let work = work_of(&conn, 1.0);
        let page = Some((chapter.to_owned(), 1));
        assert_eq!(
            page_at(&conn, work, "fan-2", slot.into()),
            page,
            "the fixture"
        );
        a_place_and_a_note(&conn, work, "fan-2", slot);
        on_v01s_pages(&conn, &[(EXTRA_A_AGAIN, (4, 6)), (EXTRA_A_THIRD, (4, 6))]);

        derive::derive(&conn).expect("derives with three files on one stretch");

        assert_eq!(
            held_by_v01(&conn),
            [
                in_volume(1.0, "fan", "S v01.cbz"),
                in_volume(1.0, "fan-2", EXTRA_A),
                in_volume(1.0, "fan-2", EXTRA_B),
                in_volume(1.0, "fan-3", EXTRA_A_AGAIN),
                in_volume(1.0, "fan-4", EXTRA_A_THIRD),
            ],
            "{chapter}: each copy takes a key of its own"
        );
        assert_eq!(opened(&conn, work), [page.clone(), page], "{chapter}");
        assert_settled(&conn, chapter);
    }
}

/// The chapters' key is that of the edition holding most of them, so they keep
/// it where a copy set apart under a lower number is shown among them and the
/// copy they showed leaves (O768).
#[test]
fn the_chapters_keep_their_key_as_the_copy_shown_among_them_changes() {
    let (_tree, library) = under_the_volumes_key(
        "placement-chapters-key-pick",
        &[(C001, (4, 6)), (C002, (8, 10)), (C002_Z, (8, 10))],
    );
    let conn = library.conn();
    let work = work_of(&conn, 1.0);
    assert_eq!(
        held_by_v01(&conn),
        [
            in_volume(1.0, "fan", "S v01.cbz"),
            in_volume(1.0, "fan-2", C002),
            in_volume(1.0, "fan-3", C001),
            in_volume(1.0, "fan-3", C002_Z),
        ],
        "the fixture: the copy's key is the lower"
    );
    a_place_and_a_note(&conn, work, "fan-3", 1);
    for (name, height) in [(C002, 1800), (C002_Z, 1600)] {
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }

    derive::derive(&conn).expect("derives with the copy set apart the taller");

    assert_eq!(
        held_by_v01(&conn),
        [
            in_volume(1.0, "fan", "S v01.cbz"),
            in_volume(1.0, "fan-2", C002_Z),
            in_volume(1.0, "fan-3", C001),
            in_volume(1.0, "fan-3", C002),
        ]
    );
    let page = Some((C001.to_owned(), 1));
    assert_eq!(opened(&conn, work), [page.clone(), page]);
    assert_settled(&conn, "c002 shown");
}

const C011: &str = "S - c011.cbz";
const C011_Z: &str = "S - c011 [Z].cbz";
const C012: &str = "S - c012.cbz";
const C013: &str = "S - c013.cbz";

/// v01 and v02, of 20 pages each, and `chapters`, of three, all under
/// `fan/S/`, so each volume's own file has its chapters' key and they are an
/// edition `fan-N` of its work; in one library showing each copy as an edition
/// of its own, before any chapter is paired.
fn two_volumes_under_one_key(label: &str, chapters: &[&str]) -> (crate::tests::TempDir, Library) {
    let mut files = vec![
        ("raw/S/S v03.cbz".to_owned(), 20),
        ("fan/S/S v01.cbz".to_owned(), 20),
        ("fan/S/S v02.cbz".to_owned(), 20),
    ];
    files.extend(
        chapters
            .iter()
            .map(|chapter| (format!("fan/S/{chapter}"), 3)),
    );
    let paged: Vec<(&str, usize)> = files
        .iter()
        .map(|(file, pages)| (file.as_str(), *pages))
        .collect();
    let (tree, library) = shelf_paged(label, &paged);
    show_each_copy(&library.conn(), "Manga", true);
    (tree, library)
}

/// Each of `chapters` paired at `c` with `volume`, a file of 20 pages, its
/// three pages on those beside it.
fn on_pages_of(conn: &Connection, volume: &str, c: f64, chapters: &[(&str, PageSpan)]) {
    for &(chapter, pages) in chapters {
        volume_pair_runs(conn, chapter, volume, c, &[((0, 2), pages)], (3, 20));
    }
}

/// Each work numbers its own `<key>-N` editions, so v02's `fan-3` is not
/// v01's: where more chapters arrive in v01 from v02 in one derive than v01 had,
/// all of them are under the key v01's had (O768). A place and a note on c001
/// open their page, and v01's copy set apart, if it has one, keeps its key.
#[test]
fn chapters_from_another_volume_join_those_that_stay_under_their_key() {
    for apart in [false, true] {
        let label = format!("a copy of c002 set apart in v01: {apart}");
        let mut chapters = vec![C001, C002, C011, C011_Z, C012, C013];
        chapters.extend(apart.then_some(C002_Z));
        let (_tree, library) = two_volumes_under_one_key(
            &format!("placement-chapters-key-arrivals-{apart}"),
            &chapters,
        );
        let conn = library.conn();
        on_pages_of(&conn, "S v01.cbz", 0.95, &[(C001, (4, 6)), (C002, (8, 10))]);
        if apart {
            on_pages_of(&conn, "S v01.cbz", 0.95, &[(C002_Z, (17, 19))]);
        }
        on_pages_of(
            &conn,
            "S v02.cbz",
            0.92,
            &[
                (C011, (0, 2)),
                (C011_Z, (0, 2)),
                (C012, (4, 6)),
                (C013, (8, 10)),
            ],
        );
        derive::derive(&conn).expect("derives");
        if apart {
            // A chapter of the edition first, so the key above is the copy's.
            on_pages_of(&conn, "S v01.cbz", 0.95, &[(C002_Z, (8, 10))]);
            derive::derive(&conn).expect("derives with two copies of c002");
        }
        let on_v02 = |name: &str, key: &str| in_volume(2.0, key, name);
        let before = held(&conn);
        assert!(
            before.contains(&in_volume(1.0, "fan-2", C001))
                && [C011_Z, C012, C013]
                    .map(|name| on_v02(name, "fan-3"))
                    .iter()
                    .all(|file| before.contains(file)),
            "the fixture, {label}: {before:?}"
        );
        let work = work_of(&conn, 1.0);
        a_place_and_a_note(&conn, work, "fan-2", 1);

        on_pages_of(
            &conn,
            "S v01.cbz",
            0.95,
            &[(C011_Z, (0, 2)), (C012, (11, 13)), (C013, (14, 16))],
        );
        derive::derive(&conn).expect("derives with three chapters of v02 in v01");

        let c002 = if apart { C002_Z } else { C002 };
        let mut expected = vec![in_volume(1.0, "fan", "S v01.cbz")];
        expected.extend([C001, c002, C011_Z, C012, C013].map(|name| in_volume(1.0, "fan-2", name)));
        expected.extend(apart.then(|| in_volume(1.0, "fan-3", C002)));
        assert_eq!(held_by_v01(&conn), expected, "{label}");
        let page = Some((C001.to_owned(), 1));
        assert_eq!(opened(&conn, work), [page.clone(), page], "{label}");
        assert_settled(&conn, &label);
    }
}

/// The mirror of the shelf above, v02's chapters under the lower number: v01's
/// keep the higher one, whether fewer arrive than stay or more, and v01's copy
/// set apart keeps the lower (O768). So they do where `fan-2` and `fan-3` each
/// held one of the chapters that stay, as c002 [Z] goes to v02 and c002 is shown
/// again, and where a second copy of v01 arrives and is the one shown, a file no
/// work holds yet.
#[test]
fn chapters_from_another_volume_never_bring_their_lower_key() {
    for (arriving, leaves, second) in [
        (1, false, false),
        (3, false, false),
        (3, true, false),
        (3, false, true),
    ] {
        let label =
            format!("{arriving} arriving, c002 [Z] leaving: {leaves}, a second v01: {second}");
        let (tree, library) = two_volumes_under_one_key(
            &format!("placement-chapters-key-arrivals-low-{arriving}-{leaves}-{second}"),
            &[C001, C002, C002_Z, C011, C012, C013],
        );
        let conn = library.conn();
        on_pages_of(
            &conn,
            "S v01.cbz",
            0.95,
            &[(C001, (4, 6)), (C002, (8, 10)), (C002_Z, (8, 10))],
        );
        on_pages_of(
            &conn,
            "S v02.cbz",
            0.92,
            &[(C011, (0, 2)), (C012, (4, 6)), (C013, (8, 10))],
        );
        derive::derive(&conn).expect("derives");
        let before = held(&conn);
        assert!(
            before.contains(&in_volume(1.0, "fan-3", C001))
                && before.contains(&in_volume(2.0, "fan-2", C011)),
            "the fixture, {label}: {before:?}"
        );
        let work = work_of(&conn, 1.0);
        a_place_and_a_note(&conn, work, "fan-3", 1);

        let arrivals = &[(C011, (0, 2)), (C012, (11, 13)), (C013, (14, 16))][..arriving];
        on_pages_of(&conn, "S v01.cbz", 0.95, arrivals);
        if leaves {
            conn.execute(
                "DELETE FROM chapter_match WHERE kind = 'volume' AND chapter = ?1",
                [digest_named(&conn, C002_Z)],
            )
            .expect("forgets the pair with v01");
            on_pages_of(&conn, "S v02.cbz", 0.95, &[(C002_Z, (17, 19))]);
        }
        if second {
            archives(tree.path(), &["fan/S/S v01 [alt].cbz"], 20);
            rescan_fan(&conn);
        }
        derive::derive(&conn).expect("derives with chapters of v02 in v01");

        let shown = if second {
            "S v01 [alt].cbz"
        } else {
            "S v01.cbz"
        };
        let mut expected = vec![in_volume(1.0, "fan", shown)];
        expected.extend(if leaves {
            vec![in_volume(1.0, "fan-3", C001), in_volume(1.0, "fan-3", C002)]
        } else {
            vec![
                in_volume(1.0, "fan-2", C002),
                in_volume(1.0, "fan-3", C001),
                in_volume(1.0, "fan-3", C002_Z),
            ]
        });
        expected.extend(
            arrivals
                .iter()
                .map(|(name, _)| in_volume(1.0, "fan-3", name)),
        );
        expected.extend(second.then(|| in_volume(1.0, "fan-4", "S v01.cbz")));
        assert_eq!(held_by_v01(&conn), expected, "{label}");
        let page = Some((C001.to_owned(), 1));
        assert_eq!(opened(&conn, work), [page.clone(), page], "{label}");
        assert_settled(&conn, &label);
    }
}

/// The directories [`shelved_apart`] knows: the libraries that reach each, and
/// its key.
const APART: [(&str, &[&str], &str); 7] = [
    ("raw", &["A"], "raw"),
    ("aaa", &["A"], "aaa"),
    ("vols", &["A"], "fan"),
    ("other", &["C"], "fan"),
    ("fan", &["A", "B"], "fan"),
    ("parts", &["B"], "fan"),
    ("fresh", &["D"], "fan"),
];

/// `files`, each with its pages, written under `tree`, and each of [`APART`]'s
/// directories that holds one walked.
fn shelved_apart(tree: &std::path::Path, conn: &Connection, files: &[(&str, usize)]) {
    for (file, pages) in files {
        archives(tree, &[file], *pages);
    }
    for (directory, libraries, key) in APART {
        if files
            .iter()
            .any(|(file, _)| file.split('/').next() == Some(directory))
        {
            shelved_in(conn, tree, directory, libraries, Some(key));
        }
    }
}

/// Each file renamed, from one path under `tree` to another in the same one of
/// [`APART`]'s directories, which is walked after.
fn renamed(tree: &std::path::Path, conn: &Connection, files: &[(&str, &str)]) {
    for (from, to) in files {
        std::fs::rename(tree.join(from), tree.join(to)).expect("renames the file");
    }
    let directory = files[0].0.split('/').next().expect("a directory");
    rescan(conn, directory);
}

/// v01's own file under `vols` replaced by a longer one, `S v01 [new].cbz`.
fn v01s_file_replaced(tree: &std::path::Path, conn: &Connection) {
    std::fs::remove_file(tree.join("vols/S/S v01.cbz")).expect("removes the file");
    archives(tree, &["vols/S/S v01 [new].cbz"], 24);
    rescan(conn, "vols");
}

/// With every switch off, chapters a library reaches without the volume's own
/// file are an edition `fan-N` too: c001 and c002, paired with v01's file
/// `paired[0]`, and c011 to c013, paired with v02's `paired[1]`. `beside` are
/// more files, each with its pages.
fn chapters_apart_from_their_volumes(
    label: &str,
    beside: &[(&str, usize)],
    paired: [&str; 2],
) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        let mut files = vec![
            ("raw/S/S v03.cbz", 20),
            ("vols/S/S v01.cbz", 20),
            ("vols/S/S v02.cbz", 20),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002.cbz", 3),
            ("fan/S/S - c011.cbz", 3),
            ("fan/S/S - c012.cbz", 3),
            ("fan/S/S - c013.cbz", 3),
        ];
        files.extend(beside);
        shelved_apart(tree.path(), &conn, &files);
        derive::derive(&conn).expect("derives");
        on_pages_of(&conn, paired[0], 0.95, &[(C001, (4, 6)), (C002, (8, 10))]);
        on_pages_of(
            &conn,
            paired[1],
            0.92,
            &[(C011, (0, 2)), (C012, (4, 6)), (C013, (8, 10))],
        );
        derive::derive(&conn).expect("derives with each chapter in its volume");
    }
    (tree, library)
}

/// A second copy of v02 that no library reaching the first reaches, so it is
/// v02's `fan-2` and v02's chapters are its `fan-3`, where v01's are `fan-2`.
const V02_ALT: (&str, usize) = ("other/S/S v02 [alt].cbz", 20);

const C020: &str = "S - c020.cbz";

/// c011 to c013 paired with v01's file `volume` instead, on pages none of its
/// own chapters has.
fn v02s_chapters_on(conn: &Connection, volume: &str) {
    on_pages_of(
        conn,
        volume,
        0.97,
        &[(C011, (0, 2)), (C012, (11, 13)), (C013, (14, 16))],
    );
}

/// The members of `work`'s edition `key`, in order.
fn members_under(conn: &Connection, work: i64, key: &str) -> Vec<String> {
    conn.prepare(
        "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE e.work_id = ?1 AND e.key = ?2 ORDER BY m.ordinal",
    )
    .and_then(|mut stmt| {
        stmt.query_map(rusqlite::params![work, key], |r| r.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()
    })
    .expect("reads the members")
    .iter()
    .map(|path| super::super::chapter_tests::file_name(path))
    .collect()
}

/// After `change`, which brings files of another work to `work` with those its
/// edition `key` holds, a derive leaves them all under `key`, as `files` in
/// order, where a place and a note on the second page of the first of them still
/// open it, and a second derive changes nothing (O768). The other work held
/// more of them, under another key: `arriving`.
fn those_that_stay_keep_their_key(
    conn: &Connection,
    label: &str,
    (work, key): (i64, &str),
    (from, arriving): (i64, &str),
    files: &[&str],
    change: impl FnOnce(),
) {
    let stay = members_under(conn, work, key);
    let arrive = members_under(conn, from, arriving);
    assert!(
        key != arriving && !stay.is_empty() && arrive.len() > stay.len(),
        "the fixture, {label}: {stay:?} {arrive:?} {:?}",
        held(conn)
    );
    a_place_and_a_note(conn, work, key, 1);

    change();
    derive::derive(conn).expect("derives with the other work's files");

    let now = held(conn);
    assert_eq!(members_under(conn, work, key), files, "{label}: {now:?}");
    let page = Some((files[0].to_owned(), 1));
    assert_eq!(opened(conn, work), [page.clone(), page], "{label}");
    assert_settled(conn, label);
}

/// [`those_that_stay_keep_their_key`] for c001 and c002, v01's `fan-2`, and c011
/// to c013, v02's `fan-3`.
fn c001_and_c002_keep_fan_2(conn: &Connection, label: &str, change: impl FnOnce()) {
    those_that_stay_keep_their_key(
        conn,
        label,
        (work_holding(conn, C001), "fan-2"),
        (work_holding(conn, C011), "fan-3"),
        &[C001, C002, C011, C012, C013],
        change,
    );
}

/// The work with the member named `name`.
fn work_holding(conn: &Connection, name: &str) -> i64 {
    conn.query_row(
        "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE m.path LIKE '%/' || ?1",
        [name],
        |r| r.get(0),
    )
    .expect("the work holding it")
}

/// The work with the member named `name` numbered `volume` by an admin.
fn numbered_by_hand(conn: &Connection, name: &str, volume: f64) {
    conn.execute(
        "UPDATE work SET volume_hand = ?2, volume = ?2 WHERE id = ?1",
        rusqlite::params![work_holding(conn, name), volume],
    )
    .expect("numbers the work");
}

/// More chapters arriving from v02 than stay in v01 never bring v02's key with
/// every switch off either, nor where an admin numbered v01's work.
#[test]
fn chapters_from_another_volume_join_those_that_stay_with_every_switch_off() {
    for by_hand in [false, true] {
        let label = &format!("placement-chapters-key-arrivals-off-{by_hand}");
        let (_tree, library) =
            chapters_apart_from_their_volumes(label, &[V02_ALT], ["S v01.cbz", "S v02.cbz"]);
        let conn = library.conn();
        if by_hand {
            numbered_by_hand(&conn, C001, 11.0);
        }

        c001_and_c002_keep_fan_2(&conn, label, || v02s_chapters_on(&conn, "S v01.cbz"));
    }
}

/// Nor where the work held v01's file as a spare alone, the copy shown before it
/// gone by the derive that brings the chapters.
#[test]
fn chapters_from_another_volume_join_those_that_stay_beside_a_spare_now_shown() {
    let label = "placement-chapters-key-arrivals-spare";
    let (tree, library) = chapters_apart_from_their_volumes(
        label,
        &[V02_ALT, ("vols/S/S v01 [alt].cbz", 20)],
        ["S v01.cbz", "S v02.cbz"],
    );
    let conn = library.conn();
    let before = held_by_v01(&conn);
    assert!(
        before.contains(&spare_in_volume(1.0, "fan", "S v01.cbz")),
        "the fixture: {before:?}"
    );

    c001_and_c002_keep_fan_2(&conn, label, || {
        std::fs::remove_file(tree.path().join("vols/S/S v01 [alt].cbz")).expect("removes the copy");
        rescan(&conn, "vols");
        v02s_chapters_on(&conn, "S v01.cbz");
    });
}

/// Nor where v01's file under the chapters' key is replaced in the derive that
/// brings the chapters, and the one the work goes on holding is under another:
/// `raw`, or `aaa` with v01's work numbered by an admin and found by that file.
#[test]
fn chapters_from_another_volume_join_those_that_stay_as_their_volumes_file_is_replaced() {
    for (other, by_hand) in [("raw", false), ("aaa", true)] {
        let label = &format!("placement-chapters-key-arrivals-replaced-{by_hand}");
        let shown = &format!("S v01 [{other}].cbz");
        let (tree, library) = chapters_apart_from_their_volumes(
            label,
            &[V02_ALT, (&format!("{other}/S/{shown}"), 20)],
            [shown, "S v02.cbz"],
        );
        let conn = library.conn();
        if by_hand {
            numbered_by_hand(&conn, C001, 11.0);
        }

        c001_and_c002_keep_fan_2(&conn, label, || {
            v01s_file_replaced(tree.path(), &conn);
            v02s_chapters_on(&conn, shown);
        });
    }
}

/// Nor where one of v02's own files comes to v01 by its name and brings the
/// chapters paired with it, so v02's work holds a file of v01's too: a spare of
/// v02 under the chapters' key, or its file under another, and there also where
/// an admin numbered v01's work.
#[test]
fn chapters_that_come_with_a_volumes_file_join_those_that_stay() {
    let vols = ["S v02 [a].cbz", "S v02.cbz", "S v01 [z].cbz"].map(|name| format!("vols/S/{name}"));
    let raw = ["S v02 [raw].cbz", "S v02 [raw].cbz", "S v01 [raw].cbz"]
        .map(|name| format!("raw/S/{name}"));
    for ([beside, from, to], by_hand) in [(&vols, false), (&raw, false), (&raw, true)] {
        let label = &format!("placement-chapters-key-with-{}-{by_hand}", &beside[..3]);
        let name = from.rsplit('/').next().expect("a name");
        let (tree, library) =
            chapters_apart_from_their_volumes(label, &[V02_ALT, (beside, 20)], ["S v01.cbz", name]);
        let conn = library.conn();
        if by_hand {
            numbered_by_hand(&conn, C001, 11.0);
        }

        c001_and_c002_keep_fan_2(&conn, label, || {
            renamed(tree.path(), &conn, &[(from, to)]);
        });
    }
}

/// Nor where a chapter v02's own file holds as a spare, under that file's key,
/// comes to v01 with them.
#[test]
fn chapters_that_come_with_a_volumes_spare_chapter_join_those_that_stay() {
    for by_hand in [false, true] {
        let label = &format!("placement-chapters-key-with-a-spare-chapter-{by_hand}");
        let (_tree, library) = chapters_apart_from_their_volumes(
            label,
            &[
                V02_ALT,
                ("aaa/S/S v01 [aaa].cbz", 20),
                ("aaa/S/S v02 [aaa].cbz", 20),
                ("aaa/S/S - c020.cbz", 3),
            ],
            ["S v01.cbz", "S v02.cbz"],
        );
        let conn = library.conn();
        on_pages_of(&conn, "S v02.cbz", 0.92, &[(C020, (17, 19))]);
        derive::derive(&conn).expect("derives with c020 in v02");
        let before = held(&conn);
        assert!(
            before.contains(&spare_in_volume(2.0, "aaa", C020)),
            "the fixture: {before:?}"
        );
        if by_hand {
            numbered_by_hand(&conn, C001, 11.0);
        }

        c001_and_c002_keep_fan_2(&conn, label, || {
            v02s_chapters_on(&conn, "S v01.cbz");
            on_pages_of(&conn, "S v01.cbz", 0.97, &[(C020, (17, 19))]);
        });
    }
}

/// Nor where v01's key is the higher of the two, as a second copy of v01 is its
/// `fan-2`: whether that copy stays or goes, and whether the chapters come alone
/// or with a file of v02.
#[test]
fn chapters_from_another_volume_never_bring_its_lower_key_with_every_switch_off() {
    let (raw, file) = (
        ["raw/S/S v02 [raw].cbz", "raw/S/S v01 [raw].cbz"],
        "S v02 [raw].cbz",
    );
    for (goes, with_a_file) in [(false, false), (false, true), (true, false), (true, true)] {
        let label = &format!("placement-chapters-key-lower-off-{goes}-{with_a_file}");
        let (tree, library) = chapters_apart_from_their_volumes(
            label,
            &[
                ("other/S/S v01 [alt].cbz", 20),
                ("other/S/S v03 [alt].cbz", 20),
                (raw[0], 20),
            ],
            ["S v01.cbz", file],
        );
        let conn = library.conn();

        those_that_stay_keep_their_key(
            &conn,
            label,
            (work_of(&conn, 1.0), "fan-3"),
            (work_of(&conn, 2.0), "fan-2"),
            &[C001, C002, C011, C012, C013],
            || {
                if goes {
                    std::fs::remove_file(tree.path().join("other/S/S v01 [alt].cbz"))
                        .expect("removes the copy");
                    rescan(&conn, "other");
                }
                if with_a_file {
                    renamed(tree.path(), &conn, &[(raw[0], raw[1])]);
                } else {
                    v02s_chapters_on(&conn, "S v01.cbz");
                }
            },
        );
    }
}

/// Nor where the volume's own files all came from v01 under another number, so no
/// work has the number they have now: v01's file is renamed as v04's.
#[test]
fn chapters_from_another_volume_join_those_that_stay_as_their_volume_is_renumbered() {
    let label = "placement-chapters-key-arrivals-renumbered";
    let (tree, library) =
        chapters_apart_from_their_volumes(label, &[V02_ALT], ["S v01.cbz", "S v02.cbz"]);
    let conn = library.conn();

    c001_and_c002_keep_fan_2(&conn, label, || {
        v02s_chapters_on(&conn, "S v01.cbz");
        renamed(
            tree.path(),
            &conn,
            &[("vols/S/S v01.cbz", "vols/S/S v04.cbz")],
        );
    });
}

/// Nor where one of those that come was in the series' chapter entry and an admin
/// gave the entry v01's number, whoever numbered v01's work.
#[test]
fn chapters_from_an_entry_numbered_as_their_volume_join_those_that_stay() {
    for by_hand in [false, true] {
        let label = &format!("placement-chapters-key-arrivals-entry-{by_hand}");
        let (_tree, library) = chapters_apart_from_their_volumes(
            label,
            &[V02_ALT, ("fan/S/S - c020.cbz", 3)],
            ["S v01.cbz", "S v02.cbz"],
        );
        let conn = library.conn();
        if by_hand {
            numbered_by_hand(&conn, C001, 11.0);
        }
        numbered_by_hand(&conn, C020, 1.0);

        those_that_stay_keep_their_key(
            &conn,
            label,
            (work_holding(&conn, C001), "fan-2"),
            (work_holding(&conn, C011), "fan-3"),
            &[C001, C002, C011, C012, C013, C020],
            || {
                v02s_chapters_on(&conn, "S v01.cbz");
                on_pages_of(&conn, "S v01.cbz", 0.97, &[(C020, (17, 19))]);
            },
        );
    }
}

/// Files joined to their volume by name, matching by content off, or a volume's
/// own copy in parts, keep their key as more renamed from another work join them:
/// from v02; from the range v01-02, whose work has v01's number and an end; and
/// from another series' v01. So they do in the derive in which a file new to the
/// store becomes v01's shown copy: another library's, or one in the place of
/// v01's only file, so that nothing of v01's own was in the store. And where an
/// admin put the other series' work in this one and numbered v01's.
#[test]
fn files_named_from_another_work_join_those_that_stay_as_the_copy_shown_changes() {
    let each_shown = ["the same", "another library's", "one in its place"];
    for (kind, comes, by_hand) in [
        (["fan", "c00"], "S/S v02", false),
        (["fan", "c00"], "S/S v01-02", false),
        (["parts", "part"], "S/S v02", false),
        (["parts", "part"], "T/T v01", false),
        (["parts", "part"], "T/T v01", true),
    ] {
        for shown in &each_shown[..if by_hand { 1 } else { 3 }] {
            let label = &format!(
                "placement-named-key-{}-{}-{}-{by_hand}",
                kind[0],
                comes[2..].replace(' ', "-"),
                shown.len()
            );
            let named = |work: &str, n: usize| format!("{}/{work} {}{n}.cbz", kind[0], kind[1]);
            let stay = [1, 2].map(|n| named("S/S v01", n));
            let come = [3, 4, 5].map(|n| named(comes, n));
            let after = [1, 2, 3, 4, 5].map(|n| named("S/S v01", n));
            let names = after.each_ref().map(|path| &path[kind[0].len() + 3..]);
            let tree = crate::tests::tempdir(label);
            let library = Library::open_in_memory().expect("open");
            let conn = library.conn();
            let (volume, alt) = (
                format!("vols/{comes}.cbz"),
                format!("other/{comes} [alt].cbz"),
            );
            let mut files = vec![
                ("raw/S/S v03.cbz", 20),
                ("vols/S/S v01.cbz", 20),
                (volume.as_str(), 20),
                (alt.as_str(), 20),
            ];
            files.extend(stay.iter().chain(&come).map(|path| (path.as_str(), 3)));
            shelved_apart(tree.path(), &conn, &files);
            for library in ["A", "B", "C"] {
                matching_off(&conn, library);
            }
            derive::derive(&conn).expect("derives");
            derive::derive(&conn).expect("derives with the files' keys stored");
            let first =
                |path: &str| work_holding(&conn, path.rsplit('/').next().expect("a file name"));
            if by_hand {
                numbered_by_hand(&conn, &stay[0]["parts/S/".len()..], 11.0);
                conn.execute(
                    "UPDATE work SET (series_id_hand, series_id) =
                        (SELECT id, id FROM series WHERE sort_title = 'S') WHERE id = ?1",
                    [first(&come[0])],
                )
                .expect("puts the work in the series");
            }

            those_that_stay_keep_their_key(
                &conn,
                label,
                (first(&stay[0]), "fan-2"),
                (first(&come[0]), "fan-3"),
                &names,
                || {
                    match *shown {
                        "the same" => {}
                        "another library's" => {
                            shelved_apart(tree.path(), &conn, &[("fresh/S/S v01 [new].cbz", 24)])
                        }
                        _ => v01s_file_replaced(tree.path(), &conn),
                    }
                    let moves: Vec<(&str, &str)> = come
                        .iter()
                        .zip(&after[2..])
                        .map(|(from, to)| (from.as_str(), to.as_str()))
                        .collect();
                    renamed(tree.path(), &conn, &moves);
                },
            );
        }
    }
}

/// Where every chapter of v01 leaves as others arrive, those take no key for
/// being v01's: `fan-3`, which held most of them in v02, and not `fan-2`, which
/// held one of them there and c001 in v01, or a place on c001 would open
/// another chapter (O768).
#[test]
fn chapters_that_all_come_from_another_volume_leave_its_old_key() {
    let (_tree, library) = two_volumes_under_one_key(
        "placement-chapters-key-all-leave",
        &[C001, C011, C011_Z, C012, C013],
    );
    let conn = library.conn();
    on_pages_of(&conn, "S v01.cbz", 0.95, &[(C001, (4, 6))]);
    on_pages_of(
        &conn,
        "S v02.cbz",
        0.92,
        &[
            (C011, (0, 2)),
            (C011_Z, (0, 2)),
            (C012, (4, 6)),
            (C013, (8, 10)),
        ],
    );
    derive::derive(&conn).expect("derives");
    let before = held(&conn);
    assert!(
        before.contains(&in_volume(1.0, "fan-2", C001))
            && before.contains(&in_volume(2.0, "fan-2", C011))
            && before.contains(&in_volume(2.0, "fan-3", C012)),
        "the fixture: {before:?}"
    );
    let work = work_of(&conn, 1.0);
    a_place(&conn, work, "fan-2", 1);

    on_pages_of(
        &conn,
        "S v01.cbz",
        0.95,
        &[(C011, (0, 2)), (C012, (11, 13)), (C013, (14, 16))],
    );
    conn.execute(
        "DELETE FROM chapter_match WHERE kind = 'volume' AND chapter = ?1",
        [digest_named(&conn, C001)],
    )
    .expect("forgets the pair with v01");
    on_pages_of(&conn, "S v02.cbz", 0.95, &[(C001, (14, 16))]);
    derive::derive(&conn).expect("derives with the chapters changed over");

    let mut expected = vec![in_volume(1.0, "fan", "S v01.cbz")];
    expected.extend([C011, C012, C013].map(|name| in_volume(1.0, "fan-3", name)));
    assert_eq!(held_by_v01(&conn), expected);
    assert_eq!(
        page_at(&conn, work, "fan-2", 1),
        None,
        "a place on c001 opens no other chapter"
    );
    assert_settled(&conn, "every chapter of v01 left");
}

/// v01 of 14 pages under `raw`, which libraries A and B reach, and three files
/// of one extra keyed `fan`, each in a directory of its own that the libraries
/// beside it reach, the first of `files` the tallest and the last the
/// shortest. [`EXTRA_X`] anchors in v01, its pages 0, 2 and 3 of 5 on v01's 4 to
/// 6; [`EXTRA_Y`] has no pair into v01, and its copy pair puts its pages 1 to 4
/// of 5 on [`EXTRA_X`]'s 0 to 3; and the third, of another number, anchors with
/// its 3 pages on v01's 4 to 6, so only its pages link it to the other two. Not
/// derived since the pairs.
fn two_anchors_and_a_follower(
    label: &str,
    files: &[(&str, &[&str]); 3],
) -> (crate::tests::TempDir, Library) {
    let v01 = "S v01.cbz";
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for (at, (name, _)) in files.iter().enumerate() {
        write_archive_labelled(
            &tree.path().join(format!("fan{at}/S")).join(name),
            pages_and_on_v01(name).0,
            "jpg",
            name,
        );
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["A", "B"], None);
        for (at, (_, libraries)) in files.iter().enumerate() {
            let directory = format!("fan{at}");
            shelved_in(&conn, tree.path(), &directory, libraries, Some("fan"));
        }
        derive::derive(&conn).expect("derives before pairing");
        for &(name, _) in files {
            let (kind, other, runs, pages): (_, _, &[(PageSpan, PageSpan)], _) = match name {
                EXTRA_X => (
                    Kind::Volume,
                    v01,
                    &[((0, 0), (4, 4)), ((2, 3), (5, 6))],
                    (5, 14),
                ),
                EXTRA_Y => (Kind::SameNumber, EXTRA_X, &[((1, 4), (0, 3))], (5, 5)),
                _ => (Kind::Volume, v01, &[((0, 2), (4, 6))], (3, 14)),
            };
            pair_with_runs(&conn, kind, (name, other), runs, pages, None);
        }
        three_heights(&conn, files.map(|(name, _)| name), [1800, 1700, 1600]);
    }
    (tree, library)
}

/// How many pages file `name` of [`two_anchors_and_a_follower`] has, and the
/// page of v01 each reads on: an anchor's by its own pair, [`EXTRA_Y`]'s
/// through [`EXTRA_X`]'s.
fn pages_and_on_v01(name: &str) -> (usize, Vec<Option<u32>>) {
    let on = match name {
        EXTRA_X => vec![Some(4), None, Some(5), Some(6), None],
        EXTRA_Y => vec![None, Some(4), None, Some(5), Some(6)],
        _ => vec![Some(4), Some(5), Some(6)],
    };
    (on.len(), on)
}

/// Each solver alignment of v01's work by its chapter edition's key, with the
/// page of v01 each of that edition's pages reads on.
fn read_on_v01(conn: &Connection) -> Vec<(String, Vec<Option<u32>>)> {
    let mut on: Vec<(String, Vec<Option<u32>>)> = alignments_of(conn, work_of(conn, 1.0))
        .into_iter()
        .map(|alignment| {
            assert_eq!(alignment.from, "raw", "the fixture: v01's hub is raw");
            let pages: u32 = conn
                .query_row(
                    "SELECT SUM(m.pages) FROM member m JOIN edition e ON e.id = m.edition_id
                       JOIN work w ON w.id = e.work_id WHERE w.volume = 1.0 AND e.key = ?1",
                    [&alignment.to],
                    |r| r.get(0),
                )
                .expect("the chapter edition's pages");
            let on = from_page_of_each(&alignment, pages);
            (alignment.to, on)
        })
        .collect();
    on.sort();
    on
}

/// In a set linked by pages and by number, whichever copy an edition shows is
/// aligned on its own pages: a chapter linked by pages alone by its own pair,
/// as it anchors, and a copy follower through the copy its copy pair names
/// (O910), never through the chapter linked to that copy by pages. So too with
/// each copy an edition of its own (O768).
#[test]
fn each_copy_of_a_set_linked_by_pages_aligns_on_its_own_pages() {
    let every = &["A", "B"][..];
    for shown in [
        [EXTRA_A, EXTRA_X, EXTRA_Y],
        [EXTRA_X, EXTRA_Y, EXTRA_A],
        [EXTRA_Y, EXTRA_A, EXTRA_X],
    ] {
        let (_tree, library) = two_anchors_and_a_follower(
            &format!("placement-pages-and-number-{}", place_label(shown[0])),
            &shown.map(|name| (name, every)),
        );
        let conn = library.conn();
        for (on, editions) in [
            (false, &[("fan", shown[0])][..]),
            (
                true,
                &[("fan", shown[0]), ("fan-2", shown[1]), ("fan-3", shown[2])],
            ),
        ] {
            show_each_copy(&conn, "A", on);

            let report = derive::derive(&conn).expect("derives");

            for &(key, name) in editions {
                assert_eq!(
                    read_in(&conn, "B", key),
                    [name],
                    "{key}, the switch on: {on}"
                );
            }
            assert_eq!(
                read_on_v01(&conn),
                editions
                    .iter()
                    .map(|&(key, name)| (key.to_owned(), pages_and_on_v01(name).1))
                    .collect::<Vec<_>>(),
                "{} shown, the switch on: {on}",
                shown[0]
            );
            assert_eq!(
                (report.unwritten_alignments, report.copy_editions),
                (0, editions.len() - 1),
                "{} shown, the switch on: {on}",
                shown[0]
            );
        }
    }
}

/// A copy follower shown beside a chapter linked to its anchor by pages adds
/// nothing there, as beside the anchor itself: its pages are a copy of pages
/// that chapter's runs already pair, so the chapter keeps all three of its pages
/// on v01 and nothing is counted unwritten, in either order of the two in the
/// edition. Library B, which reaches the follower alone, keeps it shown.
#[test]
fn a_follower_beside_a_chapter_linked_to_its_anchor_by_pages_adds_no_run() {
    for (linked, order) in [
        (EXTRA_A, [EXTRA_A, EXTRA_Y]),
        (EXTRA_A_THIRD, [EXTRA_Y, EXTRA_A_THIRD]),
    ] {
        let (_tree, library) = two_anchors_and_a_follower(
            &format!("placement-follower-beside-linked-{}", place_label(linked)),
            &[
                (linked, &["A"][..]),
                (EXTRA_X, &["A"][..]),
                (EXTRA_Y, &["A", "B"][..]),
            ],
        );
        let conn = library.conn();

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            held(&conn),
            [
                in_volume(1.0, "fan", order[0]),
                in_volume(1.0, "fan", order[1]),
                spare_in_volume(1.0, "fan", EXTRA_X),
                in_volume(1.0, "raw", "S v01.cbz"),
            ],
            "the fixture: the follower beside {linked}, its anchor a spare"
        );
        let on: Vec<Option<u32>> = order
            .iter()
            .flat_map(|&name| {
                let (pages, on) = pages_and_on_v01(name);
                if name == linked {
                    on
                } else {
                    vec![None; pages]
                }
            })
            .collect();
        assert_eq!(
            read_on_v01(&conn),
            [("fan".to_owned(), on)],
            "{linked}'s three pages alone"
        );
        assert_eq!(
            report.unwritten_alignments, 0,
            "nothing unwritten beside {linked}"
        );
    }
}

/// `name` as a label for a temporary directory.
fn place_label(name: &str) -> String {
    name.replace(|c: char| !c.is_ascii_alphanumeric(), "-")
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
    // Both first runs are v01's pages 4 and 5, and their last pages differ,
    // so the two are no copies by pages (`chapter_matches::same_pages`).
    volume_pair_runs(
        &conn,
        "S - c001.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 1), (4, 5)), ((2, 2), (8, 8))],
        (3, 14),
    );
    volume_pair_runs(
        &conn,
        "S - c002.cbz",
        "S v01.cbz",
        0.95,
        &[((0, 1), (4, 5)), ((2, 2), (10, 10))],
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
                paired_run((4, 5), (0, 1)),
                unpaired_run((6, 7)),
                paired_run((8, 8), (2, 2)),
                unpaired_run((9, 13)),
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
        long_paired: chapter_slots,
        span: span_at(chapter_slots, c),
        chapter_slots,
        other_slots: 300,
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
            pair(&v01_sha, 0.92, 100, (5, 14)),
            pair(&v01_low_sha, 0.97, 4, (12, 21)),
            pair(&v01_off_sha, 0.98, 100, (15, 24)),
            pair(&v02_sha, 0.99, 100, (20, 29)),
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
        series_rule: None,
        volume_hint: None,
        joined_by: None,
        beside: false,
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

/// A chapter entry folds whole into the volume its chapters are placed in, one
/// of them a spare of another. A place and a note on the spare open its page of
/// the copy shown, and stand there in the store too, so a second derive finds
/// nothing to move.
#[test]
fn a_note_on_a_spare_stands_on_the_copy_shown_once_its_entry_folds() {
    let copy = "S - c004 [Z].cbz";
    let c005 = "S - c005.cbz";
    let v01 = "S v01.cbz";
    let tree = crate::tests::tempdir("placement-spare-folds");
    archives(tree.path(), &["own/S/S v01.cbz"], 14);
    for chapter in [C004, copy, c005] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "own", &["A"], Some("fan"));
    shelved_in(&conn, tree.path(), "fan", &["A", "B"], Some("fan"));
    derive::derive(&conn).expect("derives");
    a_place_and_a_note(&conn, entry_id(&conn, "S"), "fan", 4);
    on_v01s_pages(&conn, &[(C004, (0, 2)), (copy, (0, 2)), (c005, (4, 6))]);

    let report = derive::derive(&conn).expect("derives the matches");

    assert_eq!(
        held_by_v01(&conn),
        [
            in_volume(1.0, "fan", v01),
            in_volume(1.0, "fan-2", copy),
            in_volume(1.0, "fan-2", c005),
            spare_in_volume(1.0, "fan-2", C004),
        ]
    );
    assert_eq!(report.emptied_works, 1, "the entry folded");
    assert_eq!(each_opens(&conn, 1), [second_page_of(copy, true)]);
    assert_settled(&conn, "folded");
}

/// A volume's directory takes a new key as another copy there comes to be the
/// one shown: picked, or found by the same scan. The new key's edition is that
/// directory's alone, so readers follow onto the copy shown, and back again
/// with the key.
#[test]
fn readers_follow_a_volume_whose_directory_alone_takes_a_new_key() {
    let own = "S v01 [B].cbz";
    for (picked, shown) in [(true, "S v01 [C].cbz"), (false, "S v01 [A].cbz")] {
        let label = format!("picked {picked}");
        let tree = crate::tests::tempdir(&format!("placement-volume-key-alone-{picked}"));
        archives(tree.path(), &["fan/S/S v01 [B].cbz"], 14);
        if picked {
            archives(tree.path(), &["fan/S/S v01 [C].cbz"], 14);
        }
        let (tree, library) = walked(tree);
        let conn = library.conn();
        a_place_and_a_note(&conn, work_of(&conn, 1.0), "fan", 5);
        let page = Some((own.to_owned(), 5));
        assert_eq!(
            each_opens(&conn, 1),
            [(page.clone(), page, false)],
            "{label}: the fixture"
        );
        if picked {
            crate::copies::put_pick(&conn, &digest_named(&conn, shown), None, &[]).expect("a pick");
        } else {
            archives(tree.path(), &["fan/S/S v01 [A].cbz"], 14);
            rescan_fan(&conn);
        }

        for (key, step) in [("en", "a new key"), ("fan", "its own key again")] {
            fans_key(&conn, key);
            let report = derive::derive(&conn).expect("derives the key");

            assert_eq!(
                held(&conn),
                [in_volume(1.0, key, shown), spare_in_volume(1.0, key, own)],
                "{label}: {step}"
            );
            assert_eq!(followed(&report), [1, 1, 1, 0], "{label}: {step}");
            let page = Some((shown.to_owned(), 5));
            assert_eq!(
                each_opens(&conn, 1),
                [(page.clone(), page, true)],
                "{label}: {step}"
            );
            assert_settled(&conn, &label);
        }
    }
}

/// Two directories take one new key in one derive, each with a copy of one
/// volume. Readers of the copy not shown wait, as the other directory's file
/// keeps that key's edition once theirs has its own key again.
#[test]
fn readers_wait_behind_a_copy_another_directory_brought_to_the_same_new_key() {
    let tree = crate::tests::tempdir("placement-two-take-a-key");
    archives(tree.path(), &["alt/S/S v01 [A].cbz", "fan/S/S v01.cbz"], 14);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["alt", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    derive::derive(&conn).expect("derives");
    a_place_and_a_note(&conn, work_of(&conn, 1.0), "fan", 5);
    let own = each_opens(&conn, 1);
    conn.execute("UPDATE root SET edition_key = 'en'", [])
        .expect("both take a key");

    let report = derive::derive(&conn).expect("derives the key");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "en", "S v01 [A].cbz"),
            spare_in_volume(1.0, "en", "S v01.cbz"),
        ]
    );
    assert_eq!(followed(&report), [2, 0, 0, 2]);
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(each_opens(&conn, 1), own);
}

/// `fan` holds c001 [X] with [Y] its spare by their copy pair, and c007; `en`
/// holds [Z], a copy of [Y]. `fan` takes the key `en` as [X] is found to be no
/// copy of [Y]: [X] and c007 are shown there too, so their readers follow, and
/// [Y] going behind [Z] holds none back. Once `fan` has its own key again they
/// open their own pages, though `en` stands on [Z].
#[test]
fn readers_follow_where_only_a_spare_by_number_goes_behind_another_copy() {
    let (one_z, c007) = ("S - c001 [Z].cbz", "S - c007.cbz");
    for placed in [false, true] {
        let label = format!("placed {placed}");
        let tree = crate::tests::tempdir(&format!("placement-spare-by-number-{placed}"));
        archives(tree.path(), &["raw/S/S v01.cbz"], 14);
        for chapter in [ONE_X, ONE_Y, c007] {
            archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
        }
        archives(tree.path(), &[&format!("en/S/{one_z}")], 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        for key in ["raw", "en", "fan"] {
            shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
        }
        derive::derive(&conn).expect("derives before pairing");
        three_heights(&conn, [ONE_X, ONE_Y, one_z], [1900, 1200, 1500]);
        copy_pair(&conn, ONE_X, ONE_Y, 0.8, 8, 8);
        copy_pair(&conn, ONE_Y, one_z, 0.8, 8, 8);
        if placed {
            let one = (0, 2);
            on_v01s_pages(
                &conn,
                &[(ONE_X, one), (ONE_Y, one), (one_z, one), (c007, (8, 10))],
            );
        }
        derive::derive(&conn).expect("derives the matches");
        let work = if placed {
            work_of(&conn, 1.0)
        } else {
            entry_id(&conn, "S")
        };
        readers_on(&conn, work, "fan", 2);
        let own = [second_page_of(ONE_X, false), second_page_of(c007, false)];
        assert_eq!(each_opens(&conn, 2), own, "{label}: the fixture");
        conn.execute(
            "UPDATE chapter_match SET state = 'split'
              WHERE kind <> 'volume' AND ?1 IN (chapter, other)",
            [digest_named(&conn, ONE_X)],
        )
        .expect("undoes the pair");
        if placed {
            conn.execute(
                "DELETE FROM chapter_match WHERE id = ?1",
                [volume_pair_id(&conn, ONE_X, "S v01.cbz")],
            )
            .expect("the pair measured anew");
            on_v01s_pages(&conn, &[(ONE_X, (4, 6))]);
        }
        fans_key(&conn, "en");

        let report = derive::derive(&conn).expect("derives the key");

        let on = |chapter: &str, spare: bool| match (placed, spare) {
            (true, false) => in_volume(1.0, "en", chapter),
            (true, true) => spare_in_volume(1.0, "en", chapter),
            (false, false) => in_entry("en", chapter),
            (false, true) => spare_in_entry("en", chapter),
        };
        let shared: Vec<Held> = held(&conn).into_iter().filter(|h| h.2 == "en").collect();
        assert_eq!(
            shared,
            [
                on(ONE_X, false),
                on(one_z, false),
                on(c007, false),
                on(ONE_Y, true)
            ],
            "{label}"
        );
        assert_eq!(followed(&report), [1, 2, 2, 0], "{label}");
        assert_eq!(each_opens(&conn, 2), own, "{label}");
        assert_settled(&conn, &label);
        fans_key(&conn, "fan");
        derive::derive(&conn).expect("derives its own key again");
        assert_eq!(each_opens(&conn, 2), own, "{label}: its own key");
    }
}

/// The same shelf with the pair of [X] and [Y] standing: [X] is the copy shown
/// under `en` too, so the readers follow, and [Y], behind it there as before,
/// holds none back.
#[test]
fn readers_follow_where_a_spare_by_number_is_behind_the_copy_it_had() {
    let (one_z, c007) = ("S - c001 [Z].cbz", "S - c007.cbz");
    for placed in [false, true] {
        let label = format!("placed {placed}");
        let (_tree, library) =
            spare_by_number(&format!("placement-spare-by-number-{placed}"), placed);
        let conn = library.conn();
        fans_key(&conn, "en");

        let report = derive::derive(&conn).expect("derives the key");

        let on = |chapter: &str, spare: bool| match (placed, spare) {
            (true, false) => in_volume(1.0, "en", chapter),
            (true, true) => spare_in_volume(1.0, "en", chapter),
            (false, false) => in_entry("en", chapter),
            (false, true) => spare_in_entry("en", chapter),
        };
        let shared: Vec<Held> = held(&conn).into_iter().filter(|h| h.2 == "en").collect();
        assert_eq!(
            shared,
            [
                on(ONE_X, false),
                on(c007, false),
                on(one_z, true),
                on(ONE_Y, true)
            ],
            "{label}"
        );
        assert_eq!(followed(&report), [1, 2, 2, 0], "{label}");
        let own = [second_page_of(ONE_X, false), second_page_of(c007, false)];
        assert_eq!(each_opens(&conn, 2), own, "{label}");
        assert_settled(&conn, &label);
        fans_key(&conn, "fan");
        derive::derive(&conn).expect("derives its own key again");
        assert_eq!(each_opens(&conn, 2), own, "{label}: its own key");
    }
}

/// `fan` holds c001 [X] with [Y] its spare by their copy pair, and c007; `en`
/// holds [Z], a copy of [Y]: all three copies on the same pages of volume 1 where `placed`, with a reader
/// on each chapter `fan` shows.
fn spare_by_number(label: &str, placed: bool) -> (crate::tests::TempDir, Library) {
    let (one_z, c007) = ("S - c001 [Z].cbz", "S - c007.cbz");
    let tree = crate::tests::tempdir(label);
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for chapter in [ONE_X, ONE_Y, c007] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    archives(tree.path(), &[&format!("en/S/{one_z}")], 3);
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        for key in ["raw", "en", "fan"] {
            shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
        }
        derive::derive(&conn).expect("derives before pairing");
        three_heights(&conn, [ONE_X, ONE_Y, one_z], [1900, 1200, 1500]);
        copy_pair(&conn, ONE_X, ONE_Y, 0.8, 8, 8);
        copy_pair(&conn, ONE_Y, one_z, 0.8, 8, 8);
        if placed {
            let one = (0, 2);
            on_v01s_pages(
                &conn,
                &[(ONE_X, one), (ONE_Y, one), (one_z, one), (c007, (8, 10))],
            );
        }
        derive::derive(&conn).expect("derives the matches");
        let work = if placed {
            work_of(&conn, 1.0)
        } else {
            entry_id(&conn, "S")
        };
        readers_on(&conn, work, "fan", 2);
        assert_eq!(
            each_opens(&conn, 2),
            [second_page_of(ONE_X, false), second_page_of(c007, false)],
            "{label}: the fixture"
        );
    }
    (tree, library)
}

/// [X] is renamed in the derive that gives `fan` the key `en`: its pair with
/// [Y] links nothing now, so [Y] is a spare by its pages alone and goes behind
/// [Z]. [X] is shown under `en` beside c007, so the readers of both follow, and
/// open their pages under its own key again.
#[test]
fn readers_follow_where_a_copy_is_renamed_as_their_key_changes() {
    let renamed = "S - c001.6 [X].cbz";
    let (tree, library) = spare_by_number("placement-renamed-with-the-key", true);
    let conn = library.conn();
    let directory = tree.path().join("fan/S");
    std::fs::rename(directory.join(ONE_X), directory.join(renamed)).expect("renames [X]");
    rescan_fan(&conn);
    fans_key(&conn, "en");

    let report = derive::derive(&conn).expect("derives the key");

    let shown: Vec<Held> = held(&conn)
        .into_iter()
        .filter(|file| file.3 == "member" && file.2 == "en")
        .collect();
    assert_eq!(
        shown,
        [
            in_volume(1.0, "en", renamed),
            in_volume(1.0, "en", "S - c007.cbz"),
        ]
    );
    assert_eq!(followed(&report), [1, 2, 2, 0]);
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(
        each_opens(&conn, 2),
        [
            second_page_of(renamed, false),
            second_page_of("S - c007.cbz", false)
        ]
    );
}

/// The copy shown is deleted, replaced by other bytes or renumbered in the derive
/// that gives its directory the key of a copy of its spare, which then goes behind
/// that copy: c007, whose file nothing touched, takes its readers along (O968).
#[test]
fn readers_follow_where_the_shown_copy_leaves_as_their_key_changes() {
    let c007 = "S - c007.cbz";
    for (placed, change) in [false, true]
        .into_iter()
        .flat_map(|placed| Change::ALL.map(|change| (placed, change)))
    {
        let label = format!("placed {placed}, {change:?}");
        let (tree, library) =
            spare_by_number(&format!("placement-shown-{change:?}-{placed}"), placed);
        let conn = library.conn();
        change.made(&conn, &tree);
        fans_key(&conn, "en");

        let report = derive::derive(&conn).expect("derives the key");

        let counts = if change == Change::Renumbered {
            [1, 2, 2, 0]
        } else {
            [1, 1, 1, 2]
        };
        assert_eq!(followed(&report), counts, "{label}");
        let own = second_page_of(c007, false);
        assert_eq!(each_opens(&conn, 2)[1], own, "{label}");
        assert_settled(&conn, &label);
        fans_key(&conn, "fan");
        derive::derive(&conn).expect("derives its own key again");
        assert_eq!(each_opens(&conn, 2)[1], own, "{label}: its own key");
    }
}

/// A reader of the spare on the same shelf waits, as the edition with the new key
/// has their file only behind another copy, and opens their page under the key
/// their directory had: on [X] where that is still the copy shown for [Y] by the
/// pages of volume 1 they share.
#[test]
fn readers_on_a_chapter_hidden_as_their_key_changes_still_wait() {
    for (placed, change) in [false, true]
        .into_iter()
        .flat_map(|placed| Change::ALL.map(|change| (placed, change)))
    {
        let label = format!("placed {placed}, {change:?}");
        let (tree, library) =
            spare_by_number(&format!("placement-hidden-{change:?}-{placed}"), placed);
        let conn = library.conn();
        for table in ["progress", "note"] {
            let named = conn.execute(
                &format!("UPDATE {table} SET at_sha256 = ?1 WHERE user_id = 1"),
                [digest_named(&conn, ONE_Y)],
            );
            assert_eq!(named, Ok(1), "{label}: one row in {table} names [Y]");
        }
        change.made(&conn, &tree);
        fans_key(&conn, "en");

        derive::derive(&conn).expect("derives the key");

        let hidden = held(&conn).into_iter().find(|file| file.4 == ONE_Y);
        assert_eq!(
            hidden.map(|file| (file.2, file.3)),
            Some(("en".to_owned(), "spare".to_owned())),
            "{label}: the fixture"
        );
        let (place, note, _) = &each_opens(&conn, 1)[0];
        assert_eq!((place, note), (&None, &None), "{label}");
        fans_key(&conn, "fan");
        derive::derive(&conn).expect("derives its own key again");
        let shown = if placed && change == Change::Renumbered {
            second_page_of(Change::AS_C002, true)
        } else {
            second_page_of(ONE_Y, false)
        };
        assert_eq!(each_opens(&conn, 1), [shown], "{label}: its own key");
    }
}

/// What becomes of c001 [X] of [`spare_by_number`].
#[derive(Debug, Clone, Copy, PartialEq)]
enum Change {
    Deleted,
    Replaced,
    Renumbered,
}

impl Change {
    const ALL: [Self; 3] = [Self::Deleted, Self::Replaced, Self::Renumbered];
    /// [X] once renumbered.
    const AS_C002: &'static str = "S - c002 [X].cbz";

    /// Make it on disk, and walk the directory again.
    fn made(self, conn: &Connection, tree: &crate::tests::TempDir) {
        let shown = tree.path().join("fan/S").join(ONE_X);
        match self {
            Self::Deleted => std::fs::remove_file(shown).expect("deletes [X]"),
            Self::Replaced => write_archive_labelled(&shown, 3, "jpg", "other bytes"),
            Self::Renumbered => {
                std::fs::rename(&shown, shown.with_file_name(Self::AS_C002))
                    .expect("renumbers [X]");
            }
        }
        rescan_fan(conn);
    }
}

/// [Y] was named c001, a copy of [X] by a stored pair, and is c001.6 now, a
/// spare of [X] by their pages of volume 1 alone. `fan` takes the key of [Z],
/// a copy of [Y] by number, which hides [X] too: [X]'s reader waits, as a pair that
/// links nothing any more does not count [Y] a spare by number, and c007's goes,
/// as it is shown there. Both open their own pages once `fan` has its key again.
#[test]
fn only_readers_of_a_hidden_chapter_wait_behind_a_copy_of_a_spare_renamed_long_before() {
    let (one_z, c007) = ("S - c001.6 [Z].cbz", "S - c007.cbz");
    let tree = crate::tests::tempdir("placement-renamed-long-before");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for chapter in [ONE_X, ONE_Y, c007] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    archives(tree.path(), &[&format!("en/S/{one_z}")], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["raw", "en", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    three_heights(&conn, [ONE_X, ONE_Y, one_z], [1900, 1200, 2400]);
    copy_pair(&conn, ONE_X, ONE_Y, 0.8, 8, 8);
    derive::derive(&conn).expect("derives the pair");
    let directory = tree.path().join("fan/S");
    std::fs::rename(directory.join(ONE_Y), directory.join(EXTRA_Y)).expect("renames [Y]");
    rescan_fan(&conn);
    derive::derive(&conn).expect("derives the rename");
    copy_pair(&conn, EXTRA_Y, one_z, 0.8, 8, 8);
    let one = (0, 2);
    on_v01s_pages(
        &conn,
        &[(ONE_X, one), (EXTRA_Y, one), (one_z, one), (c007, (8, 10))],
    );
    derive::derive(&conn).expect("derives the matches");
    readers_on(&conn, work_of(&conn, 1.0), "fan", 2);
    let own = [second_page_of(ONE_X, false), second_page_of(c007, false)];
    assert_eq!(each_opens(&conn, 2), own, "the fixture");
    fans_key(&conn, "en");

    let report = derive::derive(&conn).expect("derives the key");

    assert_eq!(followed(&report), [1, 1, 1, 2]);
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(each_opens(&conn, 2), own, "its own key");
}

/// `fan` shows c001, with two copies of c001.6 its spares by their pages of
/// volume 1, the second a copy of the first by number too. Under the key `en`
/// the second is behind the first alone, as before, so the readers follow.
#[test]
fn readers_follow_where_a_spare_goes_behind_another_spare_of_theirs() {
    let c009 = "S - c009.cbz";
    let tree = crate::tests::tempdir("placement-spare-behind-a-spare");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for chapter in [ONE_X, EXTRA_X, EXTRA_Y] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    archives(tree.path(), &[&format!("en/S/{c009}")], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["raw", "en", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    three_heights(&conn, [ONE_X, EXTRA_X, EXTRA_Y], [1900, 1500, 1200]);
    copy_pair(&conn, EXTRA_X, EXTRA_Y, 0.8, 8, 8);
    let one = (0, 2);
    on_v01s_pages(
        &conn,
        &[
            (ONE_X, one),
            (EXTRA_X, one),
            (EXTRA_Y, one),
            (c009, (8, 10)),
        ],
    );
    derive::derive(&conn).expect("derives the matches");
    readers_on(&conn, work_of(&conn, 1.0), "fan", 1);
    let own = [second_page_of(ONE_X, false)];
    assert_eq!(each_opens(&conn, 1), own, "the fixture");
    fans_key(&conn, "en");

    let report = derive::derive(&conn).expect("derives the key");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "en", ONE_X),
            in_volume(1.0, "en", c009),
            spare_in_volume(1.0, "en", EXTRA_X),
            spare_in_volume(1.0, "en", EXTRA_Y),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(followed(&report), [1, 1, 1, 0]);
    assert_eq!(each_opens(&conn, 1), own);
}

/// `fan` shows c001, with c001.6 its spare by their pages of volume 1 alone and
/// a copy of nothing by number. A rule keys c001.6 as another directory's file of
/// the volume, which hides it, as `fan` takes a new key: that edition shows c001,
/// so its readers follow.
#[test]
fn readers_follow_where_a_rule_puts_a_spare_of_theirs_behind_a_volume() {
    let own_file = "S v01 [E].cbz";
    let tree = crate::tests::tempdir("placement-spare-behind-a-volume");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    archives(tree.path(), &[&format!("en/S/{own_file}")], 14);
    for chapter in [ONE_X, EXTRA_Y] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["raw", "en", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    on_v01s_pages(&conn, &[(ONE_X, (0, 2)), (EXTRA_Y, (0, 2))]);
    crate::copies::put_pick(&conn, &digest_named(&conn, ONE_X), None, &[]).expect("a pick");
    derive::derive(&conn).expect("derives the matches");
    a_place_and_a_note(&conn, work_of(&conn, 1.0), "fan", 1);
    let own = [second_page_of(ONE_X, false)];
    assert_eq!(each_opens(&conn, 1), own, "the fixture");
    group_keyed(&conn, "Y", "en");
    fans_key(&conn, "alt");

    let report = derive::derive(&conn).expect("derives the keys");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "alt", ONE_X),
            in_volume(1.0, "en", own_file),
            spare_in_volume(1.0, "en", EXTRA_Y),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(followed(&report), [1, 1, 1, 0]);
    no_group_keyed(&conn);
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(each_opens(&conn, 1), own);
}

/// A rule giving each file whose path holds `[group]` the edition key `key`.
fn group_keyed(conn: &Connection, group: &str, key: &str) {
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (90, 'regex', '\\[' || ?1 || '\\]', 'path', ?2)",
        [group, key],
    )
    .expect("adds the rule");
}

fn no_group_keyed(conn: &Connection) {
    assert_eq!(
        conn.execute("DELETE FROM rule WHERE ordinal = 90", []),
        Ok(1)
    );
}

/// One directory holds two copies of a volume, one keyed by a rule. The rule
/// goes, or the directory takes the rule's key, and the copy read is behind the
/// other under a key that stood before and stands on once the change is undone:
/// its rows wait, and open their page again then.
#[test]
fn readers_wait_as_one_directorys_copies_come_under_one_key() {
    let (a, b) = ("S v01 [A].cbz", "S v01 [B].cbz");
    for by_rule in [true, false] {
        let label = format!("by the rule {by_rule}");
        let (_tree, library) = shelf_paged(
            &format!("placement-one-directory-two-keys-{by_rule}"),
            &[("fan/S/S v01 [A].cbz", 14), ("fan/S/S v01 [B].cbz", 14)],
        );
        let conn = library.conn();
        let (ruled, own, shared) = if by_rule {
            ("B", "alt", "fan")
        } else {
            ("A", "fan", "en")
        };
        group_keyed(&conn, ruled, if by_rule { own } else { shared });
        derive::derive(&conn).expect("derives the rule");
        a_place_and_a_note(&conn, work_of(&conn, 1.0), own, 5);
        let page = Some((b.to_owned(), 5));
        let opens = [(page.clone(), page, false)];
        assert_eq!(each_opens(&conn, 1), opens, "{label}: the fixture");
        if by_rule {
            no_group_keyed(&conn);
        } else {
            fans_key(&conn, shared);
        }

        let report = derive::derive(&conn).expect("derives one key");

        assert_eq!(
            held(&conn),
            [in_volume(1.0, shared, a), spare_in_volume(1.0, shared, b)],
            "{label}"
        );
        assert_eq!(followed(&report), [1, 0, 0, 2], "{label}");
        assert_settled(&conn, &label);
        if by_rule {
            group_keyed(&conn, ruled, own);
        } else {
            fans_key(&conn, own);
        }
        derive::derive(&conn).expect("derives two keys again");
        assert_eq!(each_opens(&conn, 1), opens, "{label}: undone");
    }
}

/// The same for chapters of an entry: a rule keys c001 [Y] and c007 [Y], and
/// goes. [Y]'s c001 is behind [X]'s, and its reader waits; c007 is shown, and its
/// reader goes.
#[test]
fn only_readers_of_a_hidden_chapter_wait_as_one_directorys_chapters_come_under_one_key() {
    let seven = "S - c007 [Y].cbz";
    let tree = crate::tests::tempdir("placement-one-directory-two-chapter-keys");
    for chapter in [ONE_X, ONE_Y, seven] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let (_tree, library) = walked(tree);
    let conn = library.conn();
    group_keyed(&conn, "Y", "alt");
    copy_pair(&conn, ONE_X, ONE_Y, 0.8, 8, 8);
    derive::derive(&conn).expect("derives the rule");
    readers_on(&conn, entry_id(&conn, "S"), "alt", 2);
    let own = [second_page_of(ONE_Y, false), second_page_of(seven, false)];
    assert_eq!(each_opens(&conn, 2), own, "the fixture");
    no_group_keyed(&conn);

    let report = derive::derive(&conn).expect("derives one key");

    assert_eq!(
        held(&conn),
        [
            in_entry("fan", ONE_X),
            in_entry("fan", seven),
            spare_in_entry("fan", ONE_Y),
        ]
    );
    assert_eq!(followed(&report), [1, 1, 1, 2]);
    assert_settled(&conn, "one key");
    group_keyed(&conn, "Y", "alt");
    derive::derive(&conn).expect("derives two keys again");
    assert_eq!(each_opens(&conn, 2), own, "the rule again");
}

/// `fan` holds c001 [X] and c007, `en` c001 [Z], a copy of [X] by their pages of
/// volume 1 alone, as no pair is stored for the two. `fan` takes the key `en`,
/// and the readers of both its chapters follow, as no copy pair would have hidden
/// either, and go back to their own pages with its key.
#[test]
fn readers_follow_a_chapter_behind_one_its_pages_alone_make_a_copy() {
    let (one_z, c007) = ("S - c001 [Z].cbz", "S - c007.cbz");
    let tree = crate::tests::tempdir("placement-behind-by-pages-alone");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    archives(tree.path(), &[&format!("en/S/{one_z}")], 3);
    for chapter in [ONE_X, c007] {
        archives(tree.path(), &[&format!("fan/S/{chapter}")], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for key in ["raw", "en", "fan"] {
        shelved_in(&conn, tree.path(), key, &["Manga"], Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    three_heights(&conn, [ONE_X, one_z, c007], [1200, 1900, 1500]);
    on_v01s_pages(&conn, &[(ONE_X, (0, 2)), (one_z, (0, 2)), (c007, (8, 10))]);
    derive::derive(&conn).expect("derives the matches");
    readers_on(&conn, work_of(&conn, 1.0), "fan", 2);
    let own = [second_page_of(ONE_X, false), second_page_of(c007, false)];
    assert_eq!(each_opens(&conn, 2), own, "the fixture");
    fans_key(&conn, "en");

    let report = derive::derive(&conn).expect("derives the key");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "en", one_z),
            in_volume(1.0, "en", c007),
            spare_in_volume(1.0, "en", ONE_X),
            in_volume(1.0, "raw", "S v01.cbz"),
        ]
    );
    assert_eq!(followed(&report), [1, 2, 2, 0]);
    assert_eq!(
        each_opens(&conn, 2),
        [second_page_of(one_z, true), second_page_of(c007, false)]
    );
    assert_settled(&conn, "one key");
    fans_key(&conn, "fan");
    derive::derive(&conn).expect("derives its own key again");
    assert_eq!(each_opens(&conn, 2), own, "its own key");
}

/// `fan`'s c001 [X] goes behind c001.6 as the directory takes the key `en`. Its
/// own copy there, [Z], is in library A alone, so it would be shown beside [Z]
/// in both were its number alone read, and its readers follow.
#[test]
fn readers_follow_a_chapter_its_copy_shown_does_not_reach() {
    let (one_z, extra) = ("S - c001 [Z].cbz", EXTRA_A_AGAIN);
    let tree = crate::tests::tempdir("placement-behind-out-of-reach");
    archives(tree.path(), &["raw/S/S v01.cbz"], 14);
    for file in [
        format!("fan/S/{ONE_X}"),
        format!("en/S/{one_z}"),
        format!("both/S/{extra}"),
    ] {
        archives(tree.path(), &[&file], 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for (name, libraries, key) in [
        ("raw", &["A", "B"][..], "raw"),
        ("en", &["A"], "en"),
        ("both", &["A", "B"], "en"),
        ("fan", &["A", "B"], "fan"),
    ] {
        shelved_in(&conn, tree.path(), name, libraries, Some(key));
    }
    derive::derive(&conn).expect("derives before pairing");
    three_heights(&conn, [ONE_X, one_z, extra], [1200, 1900, 1500]);
    copy_pair(&conn, ONE_X, one_z, 0.8, 8, 8);
    on_v01s_pages(&conn, &[(ONE_X, (0, 2)), (one_z, (0, 2)), (extra, (0, 2))]);
    derive::derive(&conn).expect("derives the matches");
    a_place_and_a_note(&conn, work_of(&conn, 1.0), "fan", 1);
    assert_eq!(
        each_opens(&conn, 1),
        [second_page_of(ONE_X, false)],
        "the fixture"
    );
    fans_key(&conn, "en");

    let report = derive::derive(&conn).expect("derives the key");

    assert_eq!(followed(&report), [1, 1, 1, 0]);
    assert_eq!(each_opens(&conn, 1), [second_page_of(extra, true)]);
}

/// A chapter is matched to a volume in the derive in which a rule gives it another
/// key, so the volume holds it under a key the entry never had. Its place and note go
/// there, and come back with the match and the rule undone.
#[test]
fn a_chapters_rows_go_to_its_series_volume_under_another_key() {
    let (_tree, library) = shelf_paged(
        "placement-another-key",
        &[
            ("raw/S/S v01.cbz", 14),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002 [Y].cbz", 3),
        ],
    );
    let conn = library.conn();
    a_place_and_a_note(&conn, entry_id(&conn, "S"), "fan", 4);
    assert_eq!(
        each_opens(&conn, 1),
        [second_page_of(C002_Y, false)],
        "the fixture"
    );
    let began = ["progress", "note"].map(|of| table(&conn, of));
    group_keyed(&conn, "Y", "en");
    on_v01s_pages(&conn, &[(C002_Y, (8, 10))]);

    let report = derive::derive(&conn).expect("derives the match and the key");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "en", C002_Y),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("fan", C001),
        ]
    );
    let v01 = work_of(&conn, 1.0);
    assert_eq!(
        ["progress", "note"].map(|of| table(&conn, of)),
        began
            .each_ref()
            .map(|rows| vec![under(&moved(&rows[0], v01, 1), "en")])
    );
    assert_eq!(followed(&report), [0, 1, 1, 0]);
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(followed(&again), [0, 0, 0, 0]);

    conn.execute("DELETE FROM chapter_match", [])
        .expect("undoes the match");
    no_group_keyed(&conn);
    derive::derive(&conn).expect("derives the undo");
    assert_eq!(["progress", "note"].map(|of| table(&conn, of)), began);
}

/// Two chapters change volumes as their directory takes a key, their reader with a
/// place on each and a note of one id on each. The places go with their files; a note
/// keeps its id, which the other work holds as the derive begins, so both wait rather
/// than fail it, and the next.
#[test]
fn two_notes_of_one_id_whose_chapters_trade_volumes_wait_and_no_derive_fails() {
    let (_tree, library) = shelf_paged(
        "placement-one-id-two-volumes",
        &[
            ("raw/S/S v01.cbz", 14),
            ("raw/S/S v02.cbz", 14),
            ("fan/S/S - c001.cbz", 3),
            ("fan/S/S - c002.cbz", 3),
        ],
    );
    let conn = library.conn();
    let placed = |volumes: [&str; 2]| {
        conn.execute("DELETE FROM chapter_match", [])
            .expect("the chapters looked up anew");
        for (chapter, volume) in [C001, C002].into_iter().zip(volumes) {
            let runs = [((0, 2), (4, 6))];
            volume_pair_runs(&conn, chapter, volume, 0.95, &runs, (3, 14));
        }
    };
    placed(["S v01.cbz", "S v02.cbz"]);
    derive::derive(&conn).expect("derives the matches");
    let works = [1.0, 2.0].map(|volume| work_of(&conn, volume));
    for work in works {
        a_place_and_a_note(&conn, work, "fan", 1);
    }
    let [places, notes] = ["progress", "note"].map(|of| table(&conn, of));
    for (rows, of) in [(&places, "places"), (&notes, "notes")] {
        let at: Vec<&Value> = rows.iter().map(|row| column(row, "at_sha256")).collect();
        let own = [C001, C002].map(|name| Value::Text(digest_named(&conn, name)));
        assert_eq!(at, own.each_ref(), "the fixture: the {of}, by volume");
    }
    assert_eq!(
        column(&notes[0], "id"),
        column(&notes[1], "id"),
        "the fixture"
    );
    placed(["S v02.cbz", "S v01.cbz"]);
    fans_key(&conn, "en");

    let report = derive::derive(&conn).expect("derives the trade");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "en", C002),
            in_volume(1.0, "raw", "S v01.cbz"),
            in_volume(2.0, "en", C001),
            in_volume(2.0, "raw", "S v02.cbz"),
        ]
    );
    let after = [
        under(&moved(&places[1], works[0], 1), "en"),
        under(&moved(&places[0], works[1], 1), "en"),
    ];
    assert_eq!(table(&conn, "progress"), after);
    assert_eq!(table(&conn, "note"), notes);
    assert_eq!(followed(&report), [2, 2, 0, 2]);
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(followed(&again)[1..3], [0, 0]);
    assert_eq!(table(&conn, "progress"), after, "a second derive");
    assert_eq!(table(&conn, "note"), notes, "a second derive");
}
