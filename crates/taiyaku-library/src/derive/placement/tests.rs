//! A loose chapter placed in the volume its pages pair with: §4 of
//! `docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`.
//! Each fixture is one library matching by content, its volumes under `raw/S/`
//! (key `raw`) and its chapters under `fan/S/` (key `fan`), each file of
//! three pages, and its pairs stored through a lookup's mark, as the match
//! pass stores them, so derive reads only what it may.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::Connection;

use rusqlite::types::Value;
use taiyaku_core::MemberPage;

use super::super::chapter_tests::{
    Hands, archives, chapter_of, digest_at, digest_of, entry_id, entry_of, hands, matching_off,
    page_at, readers_rows, shelved_in, unhanded,
};
use super::super::tests::commits_during;
use crate::chapter_matches::{self, ChapterMark, Kind, NewChapterPair};
use crate::follow::tests::{Stored, a_mark, column, moved, table};
use crate::state::{put_notes, put_progress};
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

/// The digest of the one file the walk found named `name`, in whichever
/// directory, whether a member, a spare or neither holds it: a copy picked out
/// of view, or a chapter once it is a spare, is no member.
fn digest_named(conn: &Connection, name: &str) -> String {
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
/// entry. A name giving no number is a chapter only in Tachidesk's layout, so
/// the oneshot sits in it beneath the `fan` directory.
#[test]
fn an_extra_a_range_and_a_numberless_chapter_anchor_by_their_pages() {
    const ONESHOT: &str = "fan/mangas/MangaDex (EN)/S/Oneshot.cbz";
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
            in_volume(2.0, "fan", "S - c010.5.cbz"),
            in_volume(2.0, "fan", "S - c011-012.cbz"),
            in_volume(2.0, "fan", "Oneshot.cbz"),
            in_volume(2.0, "raw", "S v02.cbz"),
            in_entry("fan", "S - c013.5.cbz"),
        ]
    );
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

/// Two Tachidesk sources' chapters of S, each paired with v01: the fixture
/// keys the Tachidesk directory `Tachidesk`, so v01's work holds one
/// `Tachidesk` edition of both, and S holds no entry.
#[test]
fn two_tachidesk_sources_chapters_in_one_volume_are_one_edition() {
    const ONE: &str = "Tachidesk/mangas/MangaDex (EN)/S/Chapter 1.cbz";
    const TWO: &str = "Tachidesk/mangas/Mangakakalot (EN)/S/Chapter 2.cbz";
    let tree = crate::tests::tempdir("placement-tachidesk");
    archives(tree.path(), &["raw/S/S v01.cbz", ONE, TWO], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(
        &conn,
        tree.path(),
        "Tachidesk",
        &["Manga"],
        Some("Tachidesk"),
    );
    derive::derive(&conn).expect("derives");
    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "raw", "S v01.cbz"),
            in_entry("Tachidesk", "Chapter 1.cbz"),
            in_entry("Tachidesk", "Chapter 2.cbz"),
        ],
        "the fixture: both sources' chapters in S's entry under Tachidesk"
    );
    for chapter in ["Chapter 1.cbz", "Chapter 2.cbz"] {
        paired(&conn, chapter, "S v01.cbz", 0.95);
    }

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held(&conn),
        [
            in_volume(1.0, "Tachidesk", "Chapter 1.cbz"),
            in_volume(1.0, "Tachidesk", "Chapter 2.cbz"),
            in_volume(1.0, "raw", "S v01.cbz"),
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
fn work_of(conn: &Connection, volume: f64) -> i64 {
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
            let mut expected = vec![place[0].clone(), a_mark(1, v01, "fan", 3, &end, updated)];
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
