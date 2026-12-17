use std::collections::{BTreeSet, HashMap};
use std::path::Path;

use rusqlite::Connection;
use taiyaku_core::PageRange;
use taiyaku_read::ChapterName;

use super::*;
use crate::fingerprints::{Outcome, Row, Unit};
use crate::scan::tests::{write_archive, write_pages};
use crate::test_support::library_of_root;
use crate::{Library, derive, fingerprints, libraries, scan};

/// The fingerprint layout these tests plant and ask under.
const VERSION: u32 = 3;

/// `dir` added in a library of its own, read back so its libraries are
/// filled in, and walked.
fn scanned(conn: &Connection, dir: &Path) -> scan::Root {
    let added = scan::add_root(conn, dir).expect("adds the directory");
    let root = scan::roots(conn)
        .expect("lists the directories")
        .into_iter()
        .find(|root| root.id == added.id)
        .expect("the directory just added");
    scan::scan_root(conn, &root).expect("walks it");
    root
}

/// Record `digest` on the entry at `rel_path` as the fingerprint pass does,
/// and answer the unit it was recorded on. The derive took the chapter's own
/// digest as it wrote it into its entry; it is cleared first, so a test picks
/// digests that sort and collide as it needs.
fn read_as(conn: &Connection, rel_path: &str, digest: &str) -> Unit {
    conn.execute(
        "UPDATE scan_entry SET sha256 = NULL WHERE rel_path = ?1",
        [rel_path],
    )
    .unwrap_or_else(|e| panic!("clears {rel_path}'s digest: {e}"));
    let unit = fingerprints::due(conn, VERSION, None)
        .expect("lists what is due")
        .into_iter()
        .find(|unit| unit.rel_path == rel_path)
        .unwrap_or_else(|| panic!("{rel_path} is due a read"));
    assert!(
        fingerprints::record_digest(conn, &unit, digest).expect("records the digest"),
        "{rel_path}'s digest is written"
    );
    unit
}

/// A `fingerprint` row for `digest` whose prints are its own name's bytes.
fn plant_prints(conn: &Connection, digest: &str, version: u32, outcome: Outcome) {
    fingerprints::store(
        conn,
        &Row {
            sha256: digest.to_owned(),
            version,
            outcome,
            reason: None,
            build: None,
            pages: 3,
            prints: digest.as_bytes().to_vec(),
        },
    )
    .expect("stores the prints");
}

/// Each chapter taking part as its digest, the path it was read from and the
/// number its name reads.
fn found(conn: &Connection) -> Vec<(String, String, Option<f64>)> {
    chapters(conn, VERSION)
        .expect("lists the chapters")
        .into_iter()
        .map(|chapter| (chapter.sha256, chapter.rel_path, chapter.name.number))
        .collect()
}

/// Four loose chapters, each kept out by one condition alone, and two let in,
/// listed by digest, which their paths sort the other way round: read in part,
/// read under another layout, given no digest, and under a directory only a
/// library with matching off reaches.
#[test]
fn a_chapter_takes_part_only_whole_at_the_version_and_reached() {
    let (on_dir, off_dir) = (
        crate::tests::tempdir("chapters-reached"),
        crate::tests::tempdir("chapters-unreached"),
    );
    for n in [1, 2, 3, 4, 6] {
        write_archive(
            &on_dir
                .path()
                .join("Alpha")
                .join(format!("Alpha c00{n}.cbz")),
            3,
        );
    }
    write_archive(&off_dir.path().join("Beta").join("Beta c005.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let on = scanned(&conn, on_dir.path());
    let off = scanned(&conn, off_dir.path());
    derive::derive(&conn).expect("derives");
    read_as(&conn, "Alpha/Alpha c001.cbz", "d-whole");
    read_as(&conn, "Alpha/Alpha c002.cbz", "d-partial");
    read_as(&conn, "Alpha/Alpha c003.cbz", "d-older");
    read_as(&conn, "Alpha/Alpha c006.cbz", "d-also-whole");
    read_as(&conn, "Beta/Beta c005.cbz", "d-off");
    plant_prints(&conn, "d-whole", VERSION, Outcome::Whole);
    plant_prints(&conn, "d-also-whole", VERSION, Outcome::Whole);
    plant_prints(&conn, "d-partial", VERSION, Outcome::Partial);
    plant_prints(&conn, "d-older", VERSION - 1, Outcome::Whole);
    plant_prints(&conn, "d-off", VERSION, Outcome::Whole);
    libraries::set_match_by_content(&conn, library_of_root(&conn, off.id), false)
        .expect("switches the second directory's library off");

    let taking_part = chapters(&conn, VERSION).expect("lists the chapters");

    let chapter = |sha256: &str, file: &str, number: f64| Chapter {
        sha256: sha256.to_owned(),
        prints: sha256.as_bytes().to_vec(),
        root_id: on.id,
        rel_path: format!("Alpha/{file}"),
        libraries: BTreeSet::from([library_of_root(&conn, on.id)]),
        name: ChapterName {
            number: Some(number),
            extra: false,
            range: None,
            volume_hint: None,
        },
    };
    assert_eq!(
        taking_part,
        [
            chapter("d-also-whole", "Alpha c006.cbz", 6.0),
            chapter("d-whole", "Alpha c001.cbz", 1.0),
        ],
        "only the chapters read whole, at this layout, with a digest, that a library with matching on reaches, by digest"
    );
}

/// Review Focus 1: the lookup and the store know a chapter by its digest, so
/// one digest at two paths whose names read 12 and 13 takes part once, read
/// from its first path by directory id, then path, in the libraries of both.
/// The second path sorts first by path alone.
#[test]
fn one_digest_at_two_paths_takes_part_once_read_from_its_first_path() {
    let (first_dir, second_dir) = (
        crate::tests::tempdir("chapters-first-path"),
        crate::tests::tempdir("chapters-second-path"),
    );
    let first = first_dir.path().join("Zeta").join("Zeta c012.cbz");
    let second = second_dir.path().join("Gamma").join("Gamma c013.cbz");
    write_archive(&first, 3);
    std::fs::create_dir_all(second.parent().expect("a parent")).expect("mkdir");
    std::fs::copy(&first, &second).expect("copies the bytes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let first_root = scanned(&conn, first_dir.path());
    let second_root = scanned(&conn, second_dir.path());
    assert!(
        first_root.id < second_root.id,
        "the fixture: Zeta's directory is first"
    );
    derive::derive(&conn).expect("derives");
    read_as(&conn, "Zeta/Zeta c012.cbz", "d-twice");
    read_as(&conn, "Gamma/Gamma c013.cbz", "d-twice");
    plant_prints(&conn, "d-twice", VERSION, Outcome::Whole);

    let taking_part = chapters(&conn, VERSION).expect("lists the chapters");

    let read: Vec<_> = taking_part
        .iter()
        .map(|c| {
            (
                c.sha256.as_str(),
                c.root_id,
                c.rel_path.as_str(),
                c.name.number,
                c.libraries.clone(),
            )
        })
        .collect();
    assert_eq!(
        read,
        [(
            "d-twice",
            first_root.id,
            "Zeta/Zeta c012.cbz",
            Some(12.0),
            BTreeSet::from([
                library_of_root(&conn, first_root.id),
                library_of_root(&conn, second_root.id),
            ]),
        )],
        "once, read from the first directory's path, in both directories' libraries"
    );
}

/// A chapter shares a library with every volume any loose path of its digest
/// does, as a volume's copies under two directories do: its bytes loose under
/// a directory of one library and under a directory of another take part in
/// both, so the lookup sees a volume the second library alone holds. A third
/// path, under a library with matching off, adds nothing.
#[test]
fn a_chapter_takes_part_in_every_library_reaching_a_path_of_its_digest() {
    let dirs = [
        crate::tests::tempdir("chapters-library-one"),
        crate::tests::tempdir("chapters-library-two"),
        crate::tests::tempdir("chapters-library-off"),
    ];
    let paths = [
        "Eta/Eta c004.cbz",
        "Theta/Theta c004.cbz",
        "Iota/Iota c004.cbz",
    ];
    let first = dirs[0].path().join(paths[0]);
    write_archive(&first, 3);
    for (dir, path) in dirs.iter().zip(paths).skip(1) {
        let at = dir.path().join(path);
        std::fs::create_dir_all(at.parent().expect("a parent")).expect("mkdir");
        std::fs::copy(&first, &at).expect("copies the bytes");
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let [one, two, off] = [0, 1, 2].map(|n| scanned(&conn, dirs[n].path()).id);
    derive::derive(&conn).expect("derives");
    for path in paths {
        read_as(&conn, path, "d-thrice");
    }
    plant_prints(&conn, "d-thrice", VERSION, Outcome::Whole);
    libraries::set_match_by_content(&conn, library_of_root(&conn, off), false)
        .expect("switches the third directory's library off");

    let taking_part = chapters(&conn, VERSION).expect("lists the chapters");

    let read: Vec<(&str, i64, &str, BTreeSet<i64>)> = taking_part
        .iter()
        .map(|c| {
            (
                c.sha256.as_str(),
                c.root_id,
                c.rel_path.as_str(),
                c.libraries.clone(),
            )
        })
        .collect();
    assert_eq!(
        read,
        [(
            "d-thrice",
            one,
            "Eta/Eta c004.cbz",
            BTreeSet::from([library_of_root(&conn, one), library_of_root(&conn, two)]),
        )],
        "once, from the first path, in the libraries with matching on that reach any of its loose paths"
    );
}

/// Review Focus 2: a chapter that is a directory of images takes part as an
/// archive does.
#[test]
fn a_chapter_directory_of_images_takes_part() {
    let dir = crate::tests::tempdir("chapters-directory");
    write_pages(&dir.path().join("Delta").join("Delta c007"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives");
    let unit = read_as(&conn, "Delta/Delta c007", "d-images");
    assert!(unit.folder, "the fixture: a directory of images");
    plant_prints(&conn, "d-images", VERSION, Outcome::Whole);

    assert_eq!(
        found(&conn),
        [(
            "d-images".to_owned(),
            "Delta/Delta c007".to_owned(),
            Some(7.0)
        )],
    );
}

/// A file a work holds, as (path, `member` or `spare`, its work's volume,
/// its digest).
type HeldFile = (String, String, Option<f64>, String);

/// `S - v03.cbz` and `S - v03 c012.cbz`, which the rules give a volume as
/// well as a chapter, in a library of their own, matching by content or not,
/// derived, every digest read whole: with each file a work holds, by path.
fn volume_and_chapter(
    label: &str,
    matching: bool,
) -> (crate::tests::TempDir, Library, Vec<HeldFile>) {
    let dir = crate::tests::tempdir(label);
    let s = dir.path().join("S");
    write_archive(&s.join("S - v03.cbz"), 4);
    write_archive(&s.join("S - v03 c012.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let held = {
        let conn = library.conn();
        let root = scanned(&conn, dir.path());
        libraries::set_match_by_content(&conn, library_of_root(&conn, root.id), matching)
            .expect("switches matching");
        derive::derive(&conn).expect("derives");
        let held: Vec<HeldFile> = conn
            .prepare(
                "SELECT m.path, 'member', w.volume, m.sha256 FROM member m
                   JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
                 UNION ALL
                 SELECT s.path, 'spare', w.volume, s.sha256 FROM spare s
                   JOIN edition e ON e.id = s.edition_id JOIN work w ON w.id = e.work_id
                 ORDER BY 1",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                    .collect()
            })
            .expect("reads the files the works hold");
        for (_, _, _, digest) in &held {
            plant_prints(&conn, digest, VERSION, Outcome::Whole);
        }
        held
    };
    (dir, library, held)
}

/// Each file of `held` as (file name, `member` or `spare`, its work's
/// volume).
fn named(held: &[HeldFile]) -> Vec<(&str, &str, Option<f64>)> {
    held.iter()
        .map(|(path, how, volume, _)| {
            (
                path.rsplit('/').next().unwrap_or_default(),
                how.as_str(),
                *volume,
            )
        })
        .collect()
}

/// The rules give `S - v03 c012.cbz` a volume as well as a
/// chapter. Its library matches by content, so it is a chapter, in S's entry
/// beside volume 3, its volume only a hint: a loose chapter, taking part as any
/// does.
#[test]
fn a_file_naming_a_volume_and_a_chapter_is_a_loose_chapter_where_matching_is_on() {
    let (_dir, library, held) = volume_and_chapter("chapters-volume-and-chapter-on", true);
    let conn = library.conn();
    assert_eq!(
        named(&held),
        [
            ("S - v03 c012.cbz", "member", None),
            ("S - v03.cbz", "member", Some(3.0))
        ],
        "the fixture: the chapter in the entry, volume 3 holding its own file"
    );
    let digest = held[0].3.clone();

    assert_eq!(
        derive::loose_chapters(&conn)
            .expect("lists the loose chapters")
            .into_iter()
            .map(|loose| loose.rel_path)
            .collect::<Vec<_>>(),
        ["S/S - v03 c012.cbz"],
        "the chapter is loose"
    );
    assert_eq!(
        found(&conn),
        [(digest, "S/S - v03 c012.cbz".to_owned(), Some(12.0))],
        "the chapter takes part"
    );
}

/// With its library's matching off, `S - v03 c012.cbz` joins volume 3 by its
/// name, a spare beside `S - v03.cbz`: no loose chapter, and none takes part.
#[test]
fn a_file_naming_a_volume_and_a_chapter_is_no_loose_chapter_where_matching_is_off() {
    let (_dir, library, held) = volume_and_chapter("chapters-volume-and-chapter-off", false);
    let conn = library.conn();
    assert_eq!(
        named(&held),
        [
            ("S - v03 c012.cbz", "spare", Some(3.0)),
            ("S - v03.cbz", "member", Some(3.0))
        ],
        "the fixture: volume 3's work holds both"
    );

    assert_eq!(
        derive::loose_chapters(&conn).expect("lists the loose chapters"),
        [],
        "no loose chapter"
    );
    assert_eq!(found(&conn), [], "no chapter takes part");
}

/// A loose chapter holding a volume member's bytes is that volume: as a
/// chapter its lookup would find itself among the volumes and anchor on
/// itself. A chapter of bytes of its own beside it takes part.
#[test]
fn a_chapter_holding_a_volumes_bytes_takes_no_part() {
    let dir = crate::tests::tempdir("chapters-volume-bytes");
    let s = dir.path().join("S");
    write_archive(&s.join("S - v03.cbz"), 4);
    std::fs::copy(s.join("S - v03.cbz"), s.join("S c012.cbz")).expect("copies the bytes");
    write_archive(&s.join("S c013.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives");
    let volume: String = conn
        .query_row(
            "SELECT m.sha256 FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              WHERE w.volume = 3",
            [],
            |r| r.get(0),
        )
        .expect("the fixture: v03 is a member");
    read_as(&conn, "S/S c012.cbz", &volume);
    read_as(&conn, "S/S c013.cbz", "d-own");
    plant_prints(&conn, &volume, VERSION, Outcome::Whole);
    plant_prints(&conn, "d-own", VERSION, Outcome::Whole);

    assert_eq!(
        found(&conn),
        [("d-own".to_owned(), "S/S c013.cbz".to_owned(), Some(13.0))],
        "the chapter of its own bytes alone"
    );
}

/// A hand volume number on the chapter entry only places it in its series:
/// its chapter is no volume's bytes, and takes part.
#[test]
fn a_hand_numbered_entrys_chapter_takes_part() {
    let dir = crate::tests::tempdir("chapters-hand-numbered-entry");
    let s = dir.path().join("S");
    write_archive(&s.join("S - v01.cbz"), 4);
    write_archive(&s.join("S c012.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives");
    let entry: i64 = conn
        .query_row("SELECT id FROM work WHERE chapter_entry = 1", [], |r| {
            r.get(0)
        })
        .expect("the fixture: one entry");
    let mut doc = crate::librarydoc::of(&conn, entry).expect("projects");
    doc.volume = Some(2.0);
    crate::librarydoc::apply(&conn, entry, &doc).expect("applies the hand number");
    derive::derive(&conn).expect("derives again");
    let chapter: String = conn
        .query_row(
            "SELECT m.sha256 FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              WHERE w.chapter_entry = 1 AND w.volume = 2",
            [],
            |r| r.get(0),
        )
        .expect("the fixture: the entry, numbered 2, holds c012");
    plant_prints(&conn, &chapter, VERSION, Outcome::Whole);

    assert_eq!(
        found(&conn),
        [(chapter, "S/S c012.cbz".to_owned(), Some(12.0))],
        "the entry's chapter takes part"
    );
}

fn range(start: u32, end: u32) -> PageRange {
    PageRange::new(start, end)
}

/// A pair of `kind` at `c` whose two sides differ in every figure that has
/// one, so a figure left on the wrong side when a pair is turned shows; a
/// volume pair names the volume pages its runs span.
fn a_pair(kind: Kind, chapter: &str, other: &str, c: f64) -> NewChapterPair {
    NewChapterPair {
        kind,
        chapter: chapter.to_owned(),
        other: other.to_owned(),
        c,
        long_paired: 18,
        span: 20,
        chapter_slots: 20,
        other_slots: 24,
        chapter_pages: 19,
        other_pages: 23,
        floor: Some(0.25),
        runs: vec![(range(0, 8), range(2, 10)), (range(10, 18), range(13, 21))],
        volume_pages: (kind == Kind::Volume).then_some((2, 21)),
    }
}

/// A lookup's mark under these versions, reading chapter 12.
fn a_mark(fingerprint_version: u32, scorer_version: u32) -> ChapterMark {
    ChapterMark {
        reading: Some("12".to_owned()),
        volumes: format!("volumes-{fingerprint_version}-{scorer_version}"),
        libraries: Some("1,3".to_owned()),
        fingerprint_version,
        scorer_version,
    }
}

/// Each stored pair by id: its id, kind, digests, C and versions.
fn stored_pairs(conn: &Connection) -> Vec<(i64, Kind, String, String, f64, u32, u32)> {
    pairs(conn)
        .expect("reads the chapter pairs")
        .into_iter()
        .map(|pair| {
            (
                pair.id,
                pair.new.kind,
                pair.new.chapter,
                pair.new.other,
                pair.new.c,
                pair.fingerprint_version,
                pair.scorer_version,
            )
        })
        .collect()
}

/// A pair under the floor is a caller's mistake, refused whole: a good pair
/// stored beside it would read as the lookup's whole finding, and the mark as
/// that lookup done.
#[test]
fn a_pair_under_the_floor_stores_nothing() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();

    let refused = store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v-a", 0.95),
            a_pair(Kind::SameNumber, "c-a", "c-b", 0.299_999),
        ],
        &["v-a"],
        &a_mark(VERSION, 2),
    )
    .expect_err("a pair under the floor is refused");

    assert!(
        refused.contains("c-a") && refused.contains("c-b"),
        "the refusal names the pair: {refused}"
    );
    assert_eq!(
        pairs(&conn),
        Ok(Vec::new()),
        "no pair is stored, the good one beside it included"
    );
    assert_eq!(
        marks(&conn),
        Ok(HashMap::new()),
        "nor is the chapter marked looked up"
    );
}

/// The floor keeps a pair exactly at it, C stored bit for bit.
#[test]
fn a_pair_at_exactly_the_floor_is_stored() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();

    store(
        &conn,
        "c-a",
        &[a_pair(Kind::SameNumber, "c-a", "c-b", FLOOR)],
        &[],
        &a_mark(VERSION, 2),
    )
    .expect("a pair at the floor is stored");

    let stored = pairs(&conn).expect("reads the chapter pairs");
    assert_eq!(stored.len(), 1, "one pair: {stored:?}");
    assert_eq!(
        stored[0].new.c.to_bits(),
        FLOOR.to_bits(),
        "at C {}, the floor exactly",
        stored[0].new.c
    );
    assert_eq!(
        marks(&conn).expect("reads the marks").get("c-a"),
        Some(&a_mark(VERSION, 2)),
        "and the chapter is marked looked up"
    );
}

/// A chapter's lookup deletes the rows naming it, on either side, under a
/// fingerprint or a scorer version other than its own, since those were
/// scored from prints or a scorer it no longer reads. A row of its own under
/// its versions stays, re-found or not: a re-found pair is updated in place,
/// every figure but its id, and one another chapter's lookup found stands.
/// Rows of other chapters stand under any versions. The rows a lookup would
/// score again where it can are those under either version other than its
/// own, by id.
#[test]
fn a_lookup_replaces_its_chapters_rows_of_other_versions() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let fresh = a_mark(VERSION, 2);
    store(
        &conn,
        "c-1",
        &[
            a_pair(Kind::Volume, "c-1", "v-1", 0.95),
            a_pair(Kind::SameNumber, "c-1", "c-2", 0.6),
        ],
        &["v-1"],
        &a_mark(VERSION - 1, 2),
    )
    .expect("c-1's lookup under older prints");
    store(
        &conn,
        "c-0",
        &[a_pair(Kind::SameNumber, "c-0", "c-1", 0.7)],
        &[],
        &a_mark(VERSION, 1),
    )
    .expect("c-0's lookup under an older scorer, naming c-1 second");
    store(
        &conn,
        "c-6",
        &[a_pair(Kind::SameNumber, "c-6", "c-7", 0.5)],
        &[],
        &a_mark(VERSION - 1, 2),
    )
    .expect("c-6's lookup under older prints, naming no c-1");
    store(
        &conn,
        "c-5",
        &[a_pair(Kind::SameNumber, "c-5", "c-1", 0.4)],
        &[],
        &fresh,
    )
    .expect("c-5's lookup, naming c-1");
    store(
        &conn,
        "c-3",
        &[
            a_pair(Kind::SameNumber, "c-3", "c-1", 0.8),
            a_pair(Kind::SameNumber, "c-3", "c-4", 0.9),
        ],
        &[],
        &fresh,
    )
    .expect("c-3's lookup, naming c-1 and c-4");
    let at = |id: i64, kind, chapter: &str, other: &str, c, (fingerprint, scorer)| {
        (
            id,
            kind,
            chapter.to_owned(),
            other.to_owned(),
            c,
            fingerprint,
            scorer,
        )
    };
    let (old_prints, old_scorer, now) = ((VERSION - 1, 2), (VERSION, 1), (VERSION, 2));
    assert_eq!(
        stored_pairs(&conn),
        [
            at(1, Kind::Volume, "c-1", "v-1", 0.95, old_prints),
            at(2, Kind::SameNumber, "c-1", "c-2", 0.6, old_prints),
            at(3, Kind::SameNumber, "c-0", "c-1", 0.7, old_scorer),
            at(4, Kind::SameNumber, "c-6", "c-7", 0.5, old_prints),
            at(5, Kind::SameNumber, "c-1", "c-5", 0.4, now),
            at(6, Kind::SameNumber, "c-1", "c-3", 0.8, now),
            at(7, Kind::SameNumber, "c-3", "c-4", 0.9, now),
        ],
        "the fixture"
    );
    assert_eq!(
        stale(&conn, VERSION, 2),
        Ok(vec![
            (Kind::Volume, "c-1".to_owned(), "v-1".to_owned(), 0.95),
            (Kind::SameNumber, "c-1".to_owned(), "c-2".to_owned(), 0.6),
            (Kind::SameNumber, "c-0".to_owned(), "c-1".to_owned(), 0.7),
            (Kind::SameNumber, "c-6".to_owned(), "c-7".to_owned(), 0.5),
        ]),
        "the rows under older prints or an older scorer"
    );
    let refound = NewChapterPair {
        kind: Kind::SameNumber,
        chapter: "c-1".to_owned(),
        other: "c-5".to_owned(),
        c: 0.45,
        long_paired: 12,
        span: 16,
        chapter_slots: 14,
        other_slots: 15,
        chapter_pages: 13,
        other_pages: 17,
        floor: Some(0.5),
        runs: vec![(range(1, 12), range(0, 11))],
        volume_pages: None,
    };
    let mark = ChapterMark {
        reading: Some("12.5".to_owned()),
        volumes: "volumes-now".to_owned(),
        ..fresh.clone()
    };

    store(
        &conn,
        "c-1",
        &[a_pair(Kind::Volume, "c-1", "v-1", 0.97), refound.clone()],
        &["v-1"],
        &mark,
    )
    .expect("c-1's lookup under the current versions");

    assert_eq!(
        stored_pairs(&conn),
        [
            at(4, Kind::SameNumber, "c-6", "c-7", 0.5, old_prints),
            at(5, Kind::SameNumber, "c-1", "c-5", 0.45, now),
            at(6, Kind::SameNumber, "c-1", "c-3", 0.8, now),
            at(7, Kind::SameNumber, "c-3", "c-4", 0.9, now),
            at(8, Kind::Volume, "c-1", "v-1", 0.97, now),
        ],
        "c-1's rows of other versions go, either side, the rest stay"
    );
    assert_eq!(
        pairs(&conn)
            .expect("reads the chapter pairs")
            .into_iter()
            .find(|pair| pair.id == 5)
            .map(|pair| pair.new),
        Some(refound),
        "the re-found pair holds every figure of its new scoring"
    );
    assert_eq!(
        current(&conn, VERSION, 2),
        Ok(vec![
            (Kind::SameNumber, "c-1".to_owned(), "c-5".to_owned(), 0.45),
            (Kind::SameNumber, "c-1".to_owned(), "c-3".to_owned(), 0.8),
            (Kind::SameNumber, "c-3".to_owned(), "c-4".to_owned(), 0.9),
            (Kind::Volume, "c-1".to_owned(), "v-1".to_owned(), 0.97),
        ]),
        "the rows under the current versions"
    );
    assert_eq!(
        current(&conn, VERSION - 1, 2),
        Ok(vec![(
            Kind::SameNumber,
            "c-6".to_owned(),
            "c-7".to_owned(),
            0.5
        )]),
        "and the one left under older prints"
    );
    assert_eq!(
        marks(&conn).expect("reads the marks").get("c-1"),
        Some(&mark),
        "c-1's mark is its last lookup's"
    );
}

/// A chapter's lookup is told the volume files it scored the chapter against.
/// Its `volume` row of other versions with one of them goes, found again or
/// not; one with a volume it did not score stays, under the versions it was
/// scored with, while a volume's member holds that volume, as one not printed
/// again yet; and one whose volume no volume's member holds goes, as do its
/// `same_number` rows of other versions.
#[test]
fn a_lookup_keeps_a_stale_volume_row_it_could_not_score_while_a_volume_holds_it() {
    let dir = crate::tests::tempdir("chapter-stale-volume");
    write_archive(&dir.path().join("S").join("S - v01.cbz"), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives");
    read_as(&conn, "S/S - v01.cbz", "v-waiting");
    derive::derive(&conn).expect("derives again");
    let volumes: Vec<Option<String>> = conn
        .prepare(
            "SELECT m.sha256 FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              WHERE w.volume IS NOT NULL AND w.chapter_entry = 0",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the volumes' members");
    assert_eq!(
        volumes,
        [Some("v-waiting".to_owned())],
        "the fixture: a volume's member holds v-waiting"
    );
    store(
        &conn,
        "c-1",
        &[
            a_pair(Kind::Volume, "c-1", "v-scored", 0.95),
            a_pair(Kind::Volume, "c-1", "v-waiting", 0.96),
            a_pair(Kind::Volume, "c-1", "v-gone", 0.97),
            a_pair(Kind::SameNumber, "c-1", "c-2", 0.6),
        ],
        &["v-scored", "v-waiting", "v-gone"],
        &a_mark(VERSION - 1, 2),
    )
    .expect("c-1's lookup under older prints");

    store(&conn, "c-1", &[], &["v-scored"], &a_mark(VERSION, 2))
        .expect("c-1's lookup under the current versions, finding nothing");

    assert_eq!(
        stored_pairs(&conn),
        [(
            2,
            Kind::Volume,
            "c-1".to_owned(),
            "v-waiting".to_owned(),
            0.96,
            VERSION - 1,
            2
        )],
        "only the row with the volume the lookup did not score, which a volume holds, stays"
    );
}

/// Two chapters of one number are one pair whichever was looked up, so the
/// row names the smaller digest first and every figure of a side goes with
/// it, its runs from that side's pages. A chapter in a volume is named
/// chapter first whichever digest is smaller.
#[test]
fn a_same_number_pair_is_kept_smaller_digest_first() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let volume = a_pair(Kind::Volume, "c-b", "b-v", 0.95);

    store(
        &conn,
        "c-b",
        &[a_pair(Kind::SameNumber, "c-b", "c-a", 0.7), volume.clone()],
        &["b-v"],
        &a_mark(VERSION, 2),
    )
    .expect("stores c-b's lookup");

    let stored = pairs(&conn).expect("reads the chapter pairs");
    assert_eq!(stored.len(), 2, "two pairs: {stored:?}");
    assert_eq!(
        stored[0].new,
        NewChapterPair {
            kind: Kind::SameNumber,
            chapter: "c-a".to_owned(),
            other: "c-b".to_owned(),
            c: 0.7,
            long_paired: 18,
            span: 20,
            chapter_slots: 24,
            other_slots: 20,
            chapter_pages: 23,
            other_pages: 19,
            floor: Some(0.25),
            runs: vec![(range(2, 10), range(0, 8)), (range(13, 21), range(10, 18))],
            volume_pages: None,
        },
        "c-a first, its slots, pages and runs with it"
    );
    assert_eq!(
        (stored[0].fingerprint_version, stored[0].scorer_version),
        (VERSION, 2),
        "under the lookup's versions"
    );
    assert_eq!(
        stored[1].new, volume,
        "the volume pair as the lookup named it"
    );

    store(
        &conn,
        "c-a",
        &[a_pair(Kind::SameNumber, "c-a", "c-b", 0.75)],
        &[],
        &a_mark(VERSION, 2),
    )
    .expect("stores c-a's lookup");

    assert_eq!(
        stored_pairs(&conn)
            .into_iter()
            .map(|(id, _, chapter, other, c, ..)| (id, chapter, other, c))
            .collect::<Vec<_>>(),
        [
            (stored[0].id, "c-a".to_owned(), "c-b".to_owned(), 0.75),
            (stored[1].id, "c-b".to_owned(), "b-v".to_owned(), 0.95),
        ],
        "the pair found from c-a's side is the one row, scored again"
    );
}

/// A chapter that leaves every library with matching on is forgotten so it is
/// looked up when it comes back, but its pairs stay, as a volume's do: they
/// are known by digest, so bytes that come back under the same versions are
/// not scored again.
#[test]
fn forgetting_a_chapter_keeps_its_pairs() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let nameless = ChapterMark {
        reading: None,
        ..a_mark(VERSION, 2)
    };
    store(
        &conn,
        "c-a",
        &[a_pair(Kind::SameNumber, "c-a", "c-b", 0.7)],
        &[],
        &a_mark(VERSION, 2),
    )
    .expect("stores c-a's lookup");
    store(
        &conn,
        "c-b",
        &[a_pair(Kind::Volume, "c-b", "v-a", 0.95)],
        &["v-a"],
        &nameless,
    )
    .expect("stores c-b's lookup");
    let before = pairs(&conn).expect("reads the chapter pairs");
    assert_eq!(
        marks(&conn),
        Ok(HashMap::from([
            ("c-a".to_owned(), a_mark(VERSION, 2)),
            ("c-b".to_owned(), nameless.clone()),
        ])),
        "each lookup's mark as stored"
    );

    forget(&conn, &["c-a".to_owned()]).expect("forgets c-a");

    assert_eq!(pairs(&conn), Ok(before), "every pair stays, c-a's included");
    assert_eq!(
        marks(&conn),
        Ok(HashMap::from([("c-b".to_owned(), nameless)])),
        "only c-a's mark goes"
    );
}

/// A lookup's mark keeps the libraries it is stored with, and a later lookup's
/// replace them. A row the store wrote before it kept them, with none, reads
/// back as none.
#[test]
fn a_chapter_mark_keeps_its_libraries() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(&conn, "c-a", &[], &[], &a_mark(VERSION, 2)).expect("stores c-a's lookup");
    conn.execute(
        "INSERT INTO chapter_lookup (sha256, reading, volumes, fingerprint_version, scorer_version)
         VALUES ('c-b', '12', 'volumes-b', ?1, 2)",
        [VERSION],
    )
    .expect("plants a mark with no libraries");

    assert_eq!(
        marks(&conn),
        Ok(HashMap::from([
            ("c-a".to_owned(), a_mark(VERSION, 2)),
            (
                "c-b".to_owned(),
                ChapterMark {
                    volumes: "volumes-b".to_owned(),
                    libraries: None,
                    ..a_mark(VERSION, 2)
                }
            ),
        ])),
        "c-a's libraries as stored, and none for c-b"
    );

    let wider = ChapterMark {
        libraries: Some("1,2,3".to_owned()),
        ..a_mark(VERSION, 2)
    };
    store(&conn, "c-a", &[], &[], &wider).expect("stores c-a's lookup again");

    assert_eq!(
        marks(&conn).map(|marks| marks["c-a"].clone()),
        Ok(wider),
        "the later lookup's libraries replace the earlier's"
    );
}

/// A mark's libraries are their ids ascending as numbers, joined by commas
/// with no space: the text `chapter_entry::address` gives the same ids, which
/// `libraries_mark` calls. No chapter taking part has none, since one takes
/// part only where a library with matching on reaches it, but none is the
/// empty text.
#[test]
fn a_libraries_mark_is_its_ids_ascending_joined_by_commas() {
    for (ids, text) in [
        (&[3, 1][..], "1,3"),
        (&[10, 2], "2,10"),
        (&[7], "7"),
        (&[], ""),
    ] {
        assert_eq!(
            libraries_mark(&ids.iter().copied().collect()),
            text,
            "{ids:?}"
        );
    }
}

/// A chapter at a root's top, which no rule gives a series, is loose in no
/// series and takes part as any loose chapter does: the lookup asks by
/// content, never by series.
#[test]
fn a_chapter_in_no_series_takes_part() {
    let dir = crate::tests::tempdir("chapters-in-no-series");
    write_archive(&dir.path().join("Kaguya - c001.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned(&conn, dir.path());
    derive::derive(&conn).expect("derives");
    assert_eq!(
        derive::loose_chapters(&conn).map(|loose| {
            loose
                .into_iter()
                .map(|loose| (loose.rel_path, loose.series))
                .collect::<Vec<_>>()
        }),
        Ok(vec![("Kaguya - c001.cbz".to_owned(), None)]),
        "the fixture: one loose chapter, in no series"
    );
    read_as(&conn, "Kaguya - c001.cbz", "d-alone");
    plant_prints(&conn, "d-alone", VERSION, Outcome::Whole);

    assert_eq!(
        found(&conn),
        [(
            "d-alone".to_owned(),
            "Kaguya - c001.cbz".to_owned(),
            Some(1.0)
        )],
        "it takes part, read from its path"
    );
}

/// Chapter `digest`'s mark set to these versions by SQL, its pairs left as
/// they are: a lookup of other versions leaves a mark so, and [`store`] would
/// replace the pairs naming it.
fn mark_at(conn: &Connection, digest: &str, (fingerprint_version, scorer_version): (u32, u32)) {
    conn.execute(
        "INSERT INTO chapter_lookup (sha256, reading, volumes, fingerprint_version, scorer_version)
         VALUES (?1, '12', 'volumes', ?2, ?3)
         ON CONFLICT (sha256) DO UPDATE SET
           fingerprint_version = excluded.fingerprint_version,
           scorer_version = excluded.scorer_version",
        rusqlite::params![digest, fingerprint_version, scorer_version],
    )
    .unwrap_or_else(|e| panic!("marks {digest}: {e}"));
}

/// The pair of `chapter` and `other` set to these versions by SQL, as a
/// lookup of other versions left it.
fn pair_at(
    conn: &Connection,
    chapter: &str,
    other: &str,
    (fingerprint_version, scorer_version): (u32, u32),
) {
    let changed = conn
        .execute(
            "UPDATE chapter_match SET fingerprint_version = ?3, scorer_version = ?4
              WHERE chapter = ?1 AND other = ?2",
            rusqlite::params![chapter, other, fingerprint_version, scorer_version],
        )
        .unwrap_or_else(|e| panic!("sets {chapter} and {other}'s versions: {e}"));
    assert_eq!(changed, 1, "the fixture: {chapter} and {other} are a pair");
}

/// The stored pairs named by their `chapter` and `other`, in the order named,
/// each whole as [`pairs`] reads it.
fn pair_rows(conn: &Connection, named: &[(&str, &str)]) -> Vec<ChapterPair> {
    let stored = pairs(conn).expect("reads the chapter pairs");
    named
        .iter()
        .map(|&(chapter, other)| {
            stored
                .iter()
                .find(|pair| pair.new.chapter == chapter && pair.new.other == other)
                .unwrap_or_else(|| panic!("the fixture: {chapter} and {other} are stored"))
                .clone()
        })
        .collect()
}

/// A pair scored under its chapter's mark's versions is read, a
/// `same_number` pair under both its chapters' marks', each row whole as
/// stored.
#[test]
fn a_pair_under_its_chapters_mark_is_readable() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v-a", 0.95),
            a_pair(Kind::SameNumber, "c-a", "c-b", 0.7),
        ],
        &["v-a"],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-a's lookup");
    store(&conn, "c-b", &[], &[], &a_mark(VERSION, 1)).expect("stores c-b's lookup");

    assert_eq!(
        readable(&conn),
        Ok(pair_rows(&conn, &[("c-a", "v-a"), ("c-a", "c-b")])),
        "both pairs, by id, every field as stored"
    );
}

/// A `volume` row of other versions than its chapter's mark waits on a lookup
/// still to come, as one whose volume is not printed again yet: it is not
/// read, and the chapter's row under its mark is.
#[test]
fn a_waiting_row_of_other_versions_is_not_readable() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v-waiting", 0.95),
            a_pair(Kind::Volume, "c-a", "v-now", 0.96),
        ],
        &["v-waiting", "v-now"],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-a's lookup");
    pair_at(&conn, "c-a", "v-waiting", (VERSION - 1, 1));

    assert_eq!(
        readable(&conn),
        Ok(pair_rows(&conn, &[("c-a", "v-now")])),
        "only the row under the mark's prints"
    );
}

/// A row scored under another scorer than its chapter's mark's is not read,
/// its prints the mark's all the same.
#[test]
fn a_row_scored_under_another_scorer_is_not_readable() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v-other-scorer", 0.95),
            a_pair(Kind::Volume, "c-a", "v-now", 0.96),
        ],
        &["v-other-scorer", "v-now"],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-a's lookup");
    pair_at(&conn, "c-a", "v-other-scorer", (VERSION, 2));

    assert_eq!(
        readable(&conn),
        Ok(pair_rows(&conn, &[("c-a", "v-now")])),
        "only the row under the mark's scorer"
    );
}

/// A chapter forgotten has no mark, so none of its pairs is read; another
/// chapter's still are.
#[test]
fn a_chapter_with_no_mark_has_no_readable_pair() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        "c-a",
        &[a_pair(Kind::Volume, "c-a", "v-a", 0.95)],
        &["v-a"],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-a's lookup");
    store(
        &conn,
        "c-b",
        &[a_pair(Kind::Volume, "c-b", "v-b", 0.96)],
        &["v-b"],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-b's lookup");

    forget(&conn, &["c-a".to_owned()]).expect("forgets c-a");

    assert_eq!(
        readable(&conn),
        Ok(pair_rows(&conn, &[("c-b", "v-b")])),
        "c-b's pair alone; c-a's stays stored, unread"
    );
}

/// Either chapter's lookup writes a `same_number` pair, so the other's mark
/// may be of older versions: the pair is read only once both marks are at its
/// versions. The row names the smaller digest `chapter`, so a mark of older
/// versions on either side is tried.
#[test]
fn a_same_number_pair_needs_both_marks_at_its_versions() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        "c-a",
        &[a_pair(Kind::SameNumber, "c-a", "c-b", 0.7)],
        &[],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-a's lookup");
    let pair = pair_rows(&conn, &[("c-a", "c-b")]);

    mark_at(&conn, "c-b", (VERSION - 1, 1));
    assert_eq!(
        readable(&conn),
        Ok(vec![]),
        "c-b, its other side, marked under older prints: none"
    );

    mark_at(&conn, "c-b", (VERSION, 1));
    assert_eq!(
        readable(&conn),
        Ok(pair),
        "both marks at the pair's versions: the pair"
    );

    mark_at(&conn, "c-a", (VERSION - 1, 1));
    assert_eq!(
        readable(&conn),
        Ok(vec![]),
        "c-a, its chapter side, marked under older prints: none"
    );
}

/// A `same_number` pair waits on its other chapter's mark when it has none at
/// all, as when it has one of older versions: c-a's lookup stores the pair,
/// and until c-b's own lookup marks it the pair is not read.
#[test]
fn a_same_number_pair_whose_other_side_has_no_mark_is_not_readable() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        "c-a",
        &[a_pair(Kind::SameNumber, "c-a", "c-b", 0.7)],
        &[],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-a's lookup");

    assert_eq!(
        readable(&conn),
        Ok(vec![]),
        "c-b, its other side, never looked up: none"
    );

    store(&conn, "c-b", &[], &[], &a_mark(VERSION, 1)).expect("stores c-b's lookup");
    assert_eq!(
        readable(&conn),
        Ok(pair_rows(&conn, &[("c-a", "c-b")])),
        "c-b marked at the pair's versions: the pair, every field as stored"
    );
}

/// A chapter no lookup has reached since a new print keeps its pairs under
/// its own mark: the versions current for a pair are its chapter's, never the
/// newest in the store.
#[test]
fn a_chapter_not_looked_up_since_a_new_print_keeps_its_pairs() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        "c-a",
        &[a_pair(Kind::Volume, "c-a", "v-a", 0.95)],
        &["v-a"],
        &a_mark(VERSION - 1, 1),
    )
    .expect("stores c-a's lookup under older prints");
    store(
        &conn,
        "c-b",
        &[a_pair(Kind::Volume, "c-b", "v-b", 0.96)],
        &["v-b"],
        &a_mark(VERSION, 1),
    )
    .expect("stores c-b's lookup under the new prints");

    assert_eq!(
        readable(&conn),
        Ok(pair_rows(&conn, &[("c-a", "v-a"), ("c-b", "v-b")])),
        "both chapters' pairs, each under its own mark"
    );
}

/// Two chapters of one number are copies from the copy bar up, where each has
/// the eight slots a match needs: either may be the short side, the row naming
/// the smaller digest first. A chapter in a volume is no copy of it, whatever
/// C. Each refused pair fails one part of the rule alone.
#[test]
fn a_copy_pair_links_at_the_copy_bar_with_eight_slots_a_side() {
    let under_the_bar = f64::from_bits(COPY_BAR.to_bits() - 1);
    let links = |kind, c, (chapter_slots, other_slots)| {
        links_copies(&NewChapterPair {
            chapter_slots,
            other_slots,
            ..a_pair(kind, "c-a", "c-b", c)
        })
    };

    assert_eq!(
        [
            ("at the bar", links(Kind::SameNumber, COPY_BAR, (8, 8))),
            (
                "just under it",
                links(Kind::SameNumber, under_the_bar, (8, 8))
            ),
            ("a short chapter side", links(Kind::SameNumber, 1.0, (7, 8))),
            ("a short other side", links(Kind::SameNumber, 1.0, (8, 7))),
            ("a volume pair", links(Kind::Volume, 1.0, (8, 8))),
        ],
        [
            ("at the bar", true),
            ("just under it", false),
            ("a short chapter side", false),
            ("a short other side", false),
            ("a volume pair", false),
        ]
    );
}
