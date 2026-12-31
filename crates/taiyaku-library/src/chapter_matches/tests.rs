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

/// `pair` with one run onto pages of its volume that [`a_pair`]'s runs do not
/// cover, so the two are no copies by pages ([`same_pages`]).
fn on_other_pages(pair: NewChapterPair) -> NewChapterPair {
    NewChapterPair {
        runs: vec![(range(0, 8), range(11, 19))],
        ..pair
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

/// The two bars were measured over chapters of at least `MIN_SLOTS` slots, so
/// the three figures hold together. Each moves only with a new measurement.
#[test]
fn the_chapter_bars_are_the_measured_ones() {
    let server = IN_VOLUME_BAR;
    assert_eq!(
        server.to_bits(),
        0.9_f64.to_bits(),
        "IN_VOLUME_BAR is {server}: it was measured as 0.9, and moves only with a new measurement"
    );
    let server = COPY_BAR;
    assert_eq!(
        server.to_bits(),
        0.566_666_666_666_666_7_f64.to_bits(),
        "COPY_BAR is {server}: it was measured as 0.5666666666666667, and moves only with a new measurement"
    );
    let server = MIN_SLOTS;
    assert_eq!(
        server, 8,
        "MIN_SLOTS is {server}: the bars were measured over chapters of 8 slots or more, and it moves only with a new measurement"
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

fn plant_user(conn: &Connection, id: i64, name: &str) {
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (?1, ?2, '!', 'admin')",
        rusqlite::params![id, name],
    )
    .unwrap_or_else(|e| panic!("plants user {name}: {e}"));
}

fn plant_series(conn: &Connection, sort_title: &str, primary_title: Option<&str>) -> i64 {
    conn.execute("INSERT INTO series (sort_title) VALUES (?1)", [sort_title])
        .unwrap_or_else(|e| panic!("plants series {sort_title}: {e}"));
    let id = conn.last_insert_rowid();
    if let Some(title) = primary_title {
        conn.execute(
            "INSERT INTO series_title (series_id, title, is_primary) VALUES (?1, ?2, 1)",
            rusqlite::params![id, title],
        )
        .unwrap_or_else(|e| panic!("plants primary title {title}: {e}"));
    }
    id
}

fn plant_work_with(
    conn: &Connection,
    slug: &str,
    series_id: Option<i64>,
    volume: Option<f64>,
    volume_end: Option<f64>,
    chapter_entry: bool,
) -> i64 {
    conn.execute(
        "INSERT INTO work (content_key, slug, series_id, volume, volume_end, title, reading, hub, chapter_entry)
         VALUES (?1, ?1, ?2, ?3, ?4, ?1, 'rtl', 'raw', ?5)",
        rusqlite::params![slug, series_id, volume, volume_end, chapter_entry],
    )
    .unwrap_or_else(|e| panic!("plants work {slug}: {e}"));
    conn.last_insert_rowid()
}

fn plant_edition(conn: &Connection, work_id: i64, key: &str) -> i64 {
    conn.execute(
        "INSERT INTO edition (work_id, key, label) VALUES (?1, ?2, ?2)",
        rusqlite::params![work_id, key],
    )
    .unwrap_or_else(|e| panic!("plants edition {key}: {e}"));
    conn.last_insert_rowid()
}

fn plant_matching_root(conn: &Connection, name: &str, path: &str) -> i64 {
    conn.execute(
        "INSERT INTO library (name, match_by_content) VALUES (?1, 1)",
        [name],
    )
    .unwrap_or_else(|e| panic!("plants library {name}: {e}"));
    let lib_id = conn.last_insert_rowid();
    conn.execute("INSERT INTO root (path) VALUES (?1)", [path])
        .unwrap_or_else(|e| panic!("plants root {path}: {e}"));
    let root_id = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO library_root (library_id, root_id) VALUES (?1, ?2)",
        rusqlite::params![lib_id, root_id],
    )
    .unwrap_or_else(|e| panic!("links library {name} to root {path}: {e}"));
    root_id
}

fn ensure_default_matching_root(conn: &Connection) -> i64 {
    conn.query_row("SELECT id FROM root WHERE path = '/default'", [], |r| {
        r.get(0)
    })
    .optional()
    .expect("queries default root")
    .unwrap_or_else(|| plant_matching_root(conn, "Default", "/default"))
}

fn plant_member_in(
    conn: &Connection,
    edition_id: i64,
    ordinal: i64,
    path: &str,
    sha256: &str,
    copy_chapter: Option<bool>,
    root_id: Option<i64>,
) {
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter, root_id)
         VALUES (?1, ?2, ?3, ?4, 10, ?5, ?6)",
        rusqlite::params![edition_id, ordinal, path, sha256, copy_chapter, root_id],
    )
    .unwrap_or_else(|e| panic!("plants member {path}: {e}"));
}

fn plant_member(
    conn: &Connection,
    edition_id: i64,
    ordinal: i64,
    path: &str,
    sha256: &str,
    copy_chapter: Option<bool>,
) {
    let root_id = ensure_default_matching_root(conn);
    plant_member_in(
        conn,
        edition_id,
        ordinal,
        path,
        sha256,
        copy_chapter,
        Some(root_id),
    );
}

fn plant_spare(
    conn: &Connection,
    edition_id: i64,
    ordinal: i64,
    path: &str,
    sha256: &str,
    how: &str,
    copy_chapter: Option<bool>,
) {
    let root_id = ensure_default_matching_root(conn);
    conn.execute(
        "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, copy_chapter, root_id)
         VALUES (?1, ?2, ?3, 10, ?4, ?5, ?6, ?7)",
        rusqlite::params![
            edition_id,
            sha256,
            path,
            how,
            ordinal,
            copy_chapter,
            root_id
        ],
    )
    .unwrap_or_else(|e| panic!("plants spare {path}: {e}"));
}

fn split_row(conn: &Connection, id: i64) -> (String, Option<i64>, Option<String>, Option<i64>) {
    conn.query_row(
        "SELECT state, split_by, split_at, split_group FROM chapter_match WHERE id = ?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
    .unwrap_or_else(|e| panic!("reads split columns of {id}: {e}"))
}

fn pair_id_of(conn: &Connection, chapter: &str, other: &str) -> i64 {
    conn.query_row(
        "SELECT id FROM chapter_match WHERE chapter = ?1 AND other = ?2",
        [chapter, other],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("reads pair id ({chapter}, {other}): {e}"))
}

#[test]
fn a_split_chapter_pair_survives_rescore_and_version_bump() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_user(&conn, 4, "admin");
    store(
        &conn,
        "c-a",
        &[a_pair(Kind::Volume, "c-a", "v-1", 0.95)],
        &["v-1"],
        &a_mark(VERSION - 1, 2),
    )
    .expect("stores v2 lookup");
    let id = pair_id_of(&conn, "c-a", "v-1");

    assert_eq!(
        set_state(&conn, &[id], matches::State::Split, Some(4)),
        Ok(1)
    );
    let (state, by, split_at, group) = split_row(&conn, id);
    assert_eq!((state.as_str(), by, group), ("split", Some(4), Some(id)));
    assert!(split_at.is_some(), "split_at is recorded");
    assert_eq!(readable(&conn), Ok(vec![]), "readable excludes split pair");

    // Re-score under v3 with the volume in `volumes` and present in `pairs`.
    store(
        &conn,
        "c-a",
        &[a_pair(Kind::Volume, "c-a", "v-1", 0.97)],
        &["v-1"],
        &a_mark(VERSION, 3),
    )
    .expect("re-scores under v3");
    assert_eq!(pair_id_of(&conn, "c-a", "v-1"), id, "row id preserved");
    assert_eq!(
        split_row(&conn, id),
        ("split".to_owned(), Some(4), split_at.clone(), Some(id)),
        "re-score updates metrics while keeping split state and provenance"
    );
    assert_eq!(
        pairs(&conn)
            .expect("reads pairs")
            .into_iter()
            .map(|p| (p.id, p.new.c, p.fingerprint_version, p.scorer_version))
            .collect::<Vec<_>>(),
        [(id, 0.97, VERSION, 3)]
    );
    assert_eq!(readable(&conn), Ok(vec![]), "still excluded from readable");

    // Re-score under v4 with `v-1` in `volumes` but omitted from `pairs` (e.g., C < FLOOR).
    store(&conn, "c-a", &[], &["v-1"], &a_mark(VERSION, 4))
        .expect("re-lookup under v4 with empty pairs");
    assert_eq!(
        split_row(&conn, id),
        ("split".to_owned(), Some(4), split_at.clone(), Some(id)),
        "first DELETE in replaced preserves split row"
    );
    assert_eq!(readable(&conn), Ok(vec![]));

    // Re-lookup under newer fingerprint version omitting `v-1` from `volumes`.
    store(&conn, "c-a", &[], &[], &a_mark(VERSION + 1, 4))
        .expect("re-lookup omitting volume from volumes");
    assert_eq!(
        split_row(&conn, id),
        ("split".to_owned(), Some(4), split_at, Some(id)),
        "second DELETE in replaced preserves split row"
    );
    assert_eq!(readable(&conn), Ok(vec![]));
}

#[test]
fn replaced_drops_other_version_row_whose_other_is_a_placed_chapter() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let series = plant_series(&conn, "Alpha", None);
    let vol = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
    let raw = plant_edition(&conn, vol, "raw");
    plant_member(&conn, raw, 0, "Alpha/Alpha v01.cbz", "v-real", Some(false));
    let chap_ed = plant_edition(&conn, vol, "fan");
    plant_member(
        &conn,
        chap_ed,
        0,
        "Alpha/Alpha c001.cbz",
        "c-placed",
        Some(true),
    );

    store(
        &conn,
        "c-1",
        &[
            a_pair(Kind::Volume, "c-1", "v-real", 0.95),
            a_pair(Kind::Volume, "c-1", "c-placed", 0.96),
        ],
        &["v-real", "c-placed"],
        &a_mark(VERSION - 1, 2),
    )
    .expect("stores older version pairs");

    // Re-lookup under new version omitting both from `volumes`: `v-real` stays
    // because a non-chapter volume member holds it, while `c-placed` (`copy_chapter = 1`) drops.
    store(&conn, "c-1", &[], &[], &a_mark(VERSION, 2)).expect("re-looks up under current version");

    assert_eq!(
        stored_pairs(&conn)
            .into_iter()
            .map(|(_, kind, ch, other, ..)| (kind, ch, other))
            .collect::<Vec<_>>(),
        [(Kind::Volume, "c-1".to_owned(), "v-real".to_owned())],
        "stale row pointing at placed chapter (copy_chapter = 1) must be deleted"
    );
}

#[test]
fn splits_for_collects_copy_set_anchors_into_one_split_group() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_user(&conn, 4, "admin");
    let series = plant_series(&conn, "Alpha", None);
    let vol1 = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
    let raw = plant_edition(&conn, vol1, "raw");
    plant_member(
        &conn,
        raw,
        0,
        "Alpha/Alpha v01.cbz",
        "v1-shown",
        Some(false),
    );
    plant_spare(
        &conn,
        raw,
        0,
        "Alpha/Alpha v01 [alt].cbz",
        "v1-spare",
        "name",
        Some(false),
    );

    let fan = plant_edition(&conn, vol1, "fan");
    plant_member(&conn, fan, 0, "Alpha/Alpha c001 [A].cbz", "c-a", Some(true));
    plant_spare(
        &conn,
        fan,
        0,
        "Alpha/Alpha c001 [A] (copy).cbz",
        "c-a",
        "bytes",
        Some(true),
    );
    plant_spare(
        &conn,
        fan,
        1,
        "Alpha/Alpha c001 [B].cbz",
        "c-b",
        "name",
        Some(true),
    );
    plant_member(
        &conn,
        fan,
        1,
        "Alpha/Alpha c002 [C].cbz",
        "c-other",
        Some(true),
    );
    plant_spare(
        &conn,
        fan,
        2,
        "Alpha/Alpha c001 [D].cbz",
        "c-weak",
        "name",
        Some(true),
    );

    let mark = a_mark(VERSION, 3);
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v1-shown", 0.95),
            a_pair(Kind::Volume, "c-a", "v1-spare", 0.93),
            a_pair(Kind::SameNumber, "c-a", "c-b", 0.80),
            a_pair(Kind::SameNumber, "c-a", "c-other", 0.85),
            a_pair(Kind::SameNumber, "c-a", "c-weak", 0.40),
        ],
        &["v1-shown", "v1-spare"],
        &mark,
    )
    .expect("stores c-a");
    store(
        &conn,
        "c-b",
        &[
            a_pair(Kind::Volume, "c-b", "v1-shown", 0.92),
            a_pair(Kind::Volume, "c-b", "v1-spare", 0.45),
        ],
        &["v1-shown", "v1-spare"],
        &mark,
    )
    .expect("stores c-b");
    store(
        &conn,
        "c-other",
        &[on_other_pages(a_pair(
            Kind::Volume,
            "c-other",
            "v1-shown",
            0.95,
        ))],
        &["v1-shown"],
        &mark,
    )
    .expect("stores c-other");
    store(
        &conn,
        "c-weak",
        &[a_pair(Kind::Volume, "c-weak", "v1-shown", 0.95)],
        &["v1-shown"],
        &mark,
    )
    .expect("stores c-weak");

    let p1 = pair_id_of(&conn, "c-a", "v1-shown");
    let p3 = pair_id_of(&conn, "c-a", "v1-spare");
    let p2 = pair_id_of(&conn, "c-b", "v1-shown");
    let same_copy = pair_id_of(&conn, "c-a", "c-b");
    let p_other = pair_id_of(&conn, "c-other", "v1-shown");

    assert_eq!(splits_for(&conn, same_copy), Ok(None), "ignores non-volume");
    assert_eq!(splits_for(&conn, 999_999), Ok(None), "absent pair");
    assert_eq!(splits_for(&conn, p1), Ok(Some(vec![p1, p3, p2])));
    assert_eq!(
        splits_for(&conn, p2),
        Ok(Some(vec![p2, p1, p3])),
        "requested pair is always first, rest sorted"
    );

    let to_split = splits_for(&conn, p1).expect("splits_for").expect("some");
    assert_eq!(
        set_state(&conn, &to_split, matches::State::Split, Some(4)),
        Ok(3)
    );
    for id in [p1, p2, p3] {
        let (state, by, _, group) = split_row(&conn, id);
        assert_eq!((state.as_str(), by, group), ("split", Some(4), Some(p1)));
    }
    assert_eq!(split_row(&conn, p_other).0, "scored");

    let readable_ids: Vec<i64> = readable(&conn)
        .expect("readable")
        .into_iter()
        .map(|p| p.id)
        .collect();
    for id in [p1, p2, p3] {
        assert!(!readable_ids.contains(&id), "pair {id} is excluded");
    }
    assert!(readable_ids.contains(&p_other));

    let group_ids = split_together(&conn, p2).expect("split_together");
    assert_eq!(group_ids, vec![p1, p3, p2]);
    assert_eq!(split_together(&conn, p_other), Ok(vec![p_other]));

    assert_eq!(
        set_state(&conn, &group_ids, matches::State::Scored, None),
        Ok(3)
    );
    for id in [p1, p2, p3] {
        assert_eq!(
            split_row(&conn, id),
            ("scored".to_owned(), None, None, None)
        );
    }
    let restored_ids: Vec<i64> = readable(&conn)
        .expect("readable")
        .into_iter()
        .map(|p| p.id)
        .collect();
    for id in [p1, p2, p3] {
        assert!(restored_ids.contains(&id), "pair {id} is restored");
    }
}

/// A run from a chapter's first and last page to the other file's.
type Run = ((u32, u32), (u32, u32));

/// A `volume` pair at C 0.95 of a 20-slot, 3-page chapter into the 14-page
/// file `other`, with `runs` from the chapter's pages to the file's.
fn on_pages(chapter: &str, other: &str, runs: &[Run]) -> NewChapterPair {
    NewChapterPair {
        kind: Kind::Volume,
        chapter: chapter.to_owned(),
        other: other.to_owned(),
        c: 0.95,
        long_paired: 19,
        span: 19,
        chapter_slots: 20,
        other_slots: 30,
        chapter_pages: 3,
        other_pages: 14,
        floor: None,
        runs: runs
            .iter()
            .map(|&((cs, ce), (os, oe))| (range(cs, ce), range(os, oe)))
            .collect(),
        volume_pages: None,
    }
}

/// The rank counts every slot of the shorter side, whatever C leaves out, and
/// says the same whichever file is named first.
#[test]
fn the_whole_score_counts_every_slot_of_the_shorter_side() {
    let part = NewChapterPair {
        c: 1.0,
        long_paired: 16,
        span: 16,
        ..on_pages("c-a", "v", &[])
    };
    for pair in [part.turned(), part] {
        let whole = pair.whole_c();
        assert!((whole - 0.8).abs() < 1e-9, "16 of 20 slots, not {whole}");
    }
}

/// Two pairs that place their chapters in one volume file and cover exactly
/// the same pages of it, however their runs cut them, link the chapters as
/// copies whatever their numbers; neither link holds unless both pairs
/// anchor, name one file and cover one set of its pages.
#[test]
fn same_pages_links_two_anchors_on_one_files_pages_alone() {
    let a = on_pages("c-a", "v", &[((0, 2), (4, 6))]);
    let cut = on_pages("c-b", "v", &[((0, 0), (4, 4)), ((1, 2), (5, 6))]);
    assert!(same_pages(&a, &cut), "pages 4 to 6 both, cut or not");
    assert!(same_pages(&cut, &a), "either way round");
    let at_bar = NewChapterPair {
        c: IN_VOLUME_BAR,
        ..cut.clone()
    };
    assert!(
        same_pages(&a, &at_bar),
        "a pair at the in-volume bar anchors"
    );

    let under_bar = NewChapterPair {
        c: 0.899,
        ..cut.clone()
    };
    let short = NewChapterPair {
        chapter_slots: MIN_SLOTS - 1,
        ..cut.clone()
    };
    let longer = NewChapterPair {
        chapter_slots: 31,
        ..cut.clone()
    };
    let copy = NewChapterPair {
        kind: Kind::SameNumber,
        ..cut.clone()
    };
    for (refused, why) in [
        (&under_bar, "under the in-volume bar"),
        (&short, "under MIN_SLOTS"),
        (&longer, "longer than its volume"),
        (&copy, "a same-number pair"),
        (&on_pages("c-b", "w", &[((0, 2), (4, 6))]), "another file"),
        (
            &on_pages("c-b", "v", &[((0, 2), (5, 7))]),
            "overlapping pages",
        ),
        (&on_pages("c-b", "v", &[((0, 2), (4, 7))]), "more pages"),
        (&on_pages("c-b", "v", &[((0, 1), (4, 5))]), "fewer pages"),
        (&on_pages("c-b", "v", &[]), "no runs"),
        (
            &on_pages("c-a", "v", &[((0, 2), (4, 6))]),
            "the same chapter",
        ),
    ] {
        assert!(!same_pages(&a, refused), "{why}");
        assert!(!same_pages(refused, &a), "{why}, either way round");
    }
    assert!(
        !same_pages(&on_pages("c-a", "v", &[]), &on_pages("c-b", "v", &[])),
        "two pairs with no runs cover no page"
    );
    let inverted = |chapter: &str| NewChapterPair {
        runs: vec![(
            PageRange { start: 2, end: 0 },
            PageRange { start: 6, end: 4 },
        )],
        ..on_pages(chapter, "v", &[])
    };
    assert!(
        !same_pages(&inverted("c-a"), &inverted("c-b")),
        "runs that cover no page link nothing"
    );
}

/// A Split of one of a set of chapters a volume prints on the same pages
/// sets apart every such chapter's pair into that volume file, as it does a
/// set of one number's, and no chapter's on other pages, under the bar, on
/// the same pages of another copy of the volume, or reached by no library
/// with matching on that reaches the chapter split.
#[test]
fn splits_for_collects_chapters_on_the_same_pages() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let series = plant_series(&conn, "Alpha", None);
    let vol1 = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
    let raw = plant_edition(&conn, vol1, "raw");
    plant_member(&conn, raw, 0, "Alpha/Alpha v01.cbz", "v1", Some(false));
    plant_spare(
        &conn,
        raw,
        0,
        "Alpha/Alpha v01 [alt].cbz",
        "v1-alt",
        "name",
        Some(false),
    );
    let fan = plant_edition(&conn, vol1, "fan");
    for (at, digest) in ["c-14", "c-16", "c-17", "c-18", "c-23"]
        .into_iter()
        .enumerate()
    {
        let at = i64::try_from(at).expect("a small ordinal");
        plant_member(
            &conn,
            fan,
            at,
            &format!("Alpha/Alpha c0{digest}.cbz"),
            digest,
            Some(true),
        );
    }
    // Both libraries reach v01, so only c-14's and c-19's own keep them apart.
    let elsewhere = plant_matching_root(&conn, "Elsewhere", "/elsewhere");
    conn.execute(
        "INSERT INTO member_root (member_id, root_id)
         SELECT id, ?1 FROM member WHERE sha256 = 'v1'",
        [elsewhere],
    )
    .expect("the other library reaches v01");
    let other_fan = plant_edition(&conn, vol1, "other");
    plant_member_in(
        &conn,
        other_fan,
        0,
        "Alpha/Alpha c019.cbz",
        "c-19",
        Some(true),
        Some(elsewhere),
    );
    let mark = a_mark(VERSION, 3);
    let on_4_to_6 = [((0, 2), (4, 6))];
    for (chapter, pair) in [
        ("c-14", on_pages("c-14", "v1", &on_4_to_6)),
        ("c-16", on_pages("c-16", "v1", &on_4_to_6)),
        (
            "c-17",
            NewChapterPair {
                c: 0.85,
                ..on_pages("c-17", "v1", &on_4_to_6)
            },
        ),
        ("c-18", on_pages("c-18", "v1-alt", &on_4_to_6)),
        ("c-19", on_pages("c-19", "v1", &on_4_to_6)),
        ("c-23", on_pages("c-23", "v1", &[((0, 2), (8, 10))])),
    ] {
        store(&conn, chapter, &[pair], &["v1", "v1-alt"], &mark)
            .unwrap_or_else(|e| panic!("stores {chapter}: {e}"));
    }
    let p14 = pair_id_of(&conn, "c-14", "v1");
    let p16 = pair_id_of(&conn, "c-16", "v1");
    let p23 = pair_id_of(&conn, "c-23", "v1");

    assert_eq!(splits_for(&conn, p14), Ok(Some(vec![p14, p16])));
    assert_eq!(splits_for(&conn, p16), Ok(Some(vec![p16, p14])));
    assert_eq!(splits_for(&conn, p23), Ok(Some(vec![p23])));
}

/// A copy pair under the copy bar says its two chapters are not copies; one
/// at the bar, or any pair of a volume, says nothing of it.
#[test]
fn refutes_copies_reads_a_copy_pair_under_the_bar_alone() {
    let under = a_pair(Kind::SameNumber, "c-a", "c-b", 0.566);
    assert!(refutes_copies(&under), "under the copy bar");
    let at_bar = a_pair(Kind::SameNumber, "c-a", "c-b", COPY_BAR);
    assert!(!refutes_copies(&at_bar), "at the copy bar, a copy");
    let volume = a_pair(Kind::Volume, "c-a", "v", 0.4);
    assert!(!refutes_copies(&volume), "a volume pair under the bar");
}

/// The links [`page_links`] makes among `chosen`, given the links by number and
/// the pairs under the copy bar, no number given by hand and every chapter in
/// one library.
fn linked_by_pages(
    chosen: &[NewChapterPair],
    by_number: &[(&str, &str)],
    refuting: &[(&str, &str)],
) -> Vec<(String, String)> {
    let chosen: Vec<&NewChapterPair> = chosen.iter().collect();
    page_links(&chosen, by_number, refuting, &HashSet::new(), |_, _| true)
        .into_iter()
        .map(|(a, b)| (a.to_owned(), b.to_owned()))
        .collect()
}

/// A copy pair under the copy bar keeps apart the two sets its chapters are
/// in, whichever of the two holds the chapter it names first.
#[test]
fn a_pair_under_the_copy_bar_keeps_two_sets_apart_either_way_round() {
    let on_4_to_6 = [((0, 2), (4, 6))];
    let chosen = [
        on_pages("c-b", "v", &on_4_to_6),
        on_pages("c-c", "v", &on_4_to_6),
    ];
    for by_number in [
        [("c-a", "c-b"), ("c-c", "c-d")],
        [("c-a", "c-c"), ("c-b", "c-d")],
    ] {
        assert_eq!(
            linked_by_pages(&chosen, &by_number, &[]),
            [("c-b".to_owned(), "c-c".to_owned())],
            "the fixture: one stretch, {by_number:?}"
        );
        assert!(
            linked_by_pages(&chosen, &by_number, &[("c-a", "c-d")]).is_empty(),
            "{by_number:?}"
        );
    }
}

/// A link by pages is refused where it would put in one set two chapters one
/// volume file holds on different pages, whichever file that is and whichever
/// links brought them there; a chapter with no pages read refuses none.
#[test]
fn page_links_keep_two_stretches_of_a_file_in_two_sets() {
    let on = |chapter: &str, volume: &str, first: u32| {
        on_pages(chapter, volume, &[((0, 2), (first, first + 2))])
    };
    let link = |a: &str, b: &str| (a.to_owned(), b.to_owned());
    let by_number = [("c-a", "c-x"), ("c-b", "c-y")];
    for (x, y, linked, why) in [
        (
            on("c-x", "w", 1),
            on("c-y", "w", 5),
            vec![],
            "two stretches of another file",
        ),
        (
            on("c-x", "w", 1),
            on("c-y", "w", 1),
            vec![link("c-a", "c-b"), link("c-x", "c-y")],
            "one stretch of each file",
        ),
        (
            on("c-x", "w", 1),
            on("c-y", "u", 5),
            vec![link("c-a", "c-b")],
            "a stretch each of two other files",
        ),
        (
            on("c-x", "v", 8),
            on("c-y", "w", 1),
            vec![],
            "another stretch of the file itself",
        ),
        (
            on_pages("c-x", "v", &[]),
            on("c-y", "w", 1),
            vec![link("c-a", "c-b")],
            "no pages read",
        ),
    ] {
        let chosen = [on("c-a", "v", 4), on("c-b", "v", 4), x, y];
        assert_eq!(linked_by_pages(&chosen, &by_number, &[]), linked, "{why}");
    }
    let three = [
        on("c-a", "v", 4),
        on("c-b", "v", 4),
        on("c-c", "v", 4),
        on("c-x", "w", 1),
        on("c-y", "w", 5),
    ];
    assert_eq!(
        linked_by_pages(&three, &[("c-a", "c-x"), ("c-c", "c-y")], &[]),
        [link("c-a", "c-b")],
        "c-b brings c-x's stretch with c-a's set, so c-c links with neither"
    );
}

/// A Split links by pages only through pairs of the versions of the pair it
/// splits: c-14 and c-16 share no library, and c-old, which shares one with
/// each and sits on the same pages by an older scorer's pair, joins them for
/// no Split.
#[test]
fn a_split_links_by_pages_through_no_pair_of_other_versions() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let series = plant_series(&conn, "Alpha", None);
    let vol1 = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
    let (one, two) = (
        plant_matching_root(&conn, "One", "/one"),
        plant_matching_root(&conn, "Two", "/two"),
    );
    let reach_two = |digest: &str| {
        conn.execute(
            "INSERT INTO member_root (member_id, root_id)
             SELECT id, ?2 FROM member WHERE sha256 = ?1",
            rusqlite::params![digest, two],
        )
        .unwrap_or_else(|e| panic!("reaches {digest} from Two: {e}"));
    };
    let raw = plant_edition(&conn, vol1, "raw");
    let v01 = "Alpha/Alpha v01.cbz";
    plant_member_in(&conn, raw, 0, v01, "v1", Some(false), Some(one));
    reach_two("v1");
    let fan = plant_edition(&conn, vol1, "fan");
    let mark = a_mark(VERSION, 3);
    for (at, digest, root) in [(0, "c-14", one), (1, "c-16", two), (2, "c-old", one)] {
        let path = format!("Alpha/Alpha {digest}.cbz");
        plant_member_in(&conn, fan, at, &path, digest, Some(true), Some(root));
        let pair = on_pages(digest, "v1", &[((0, 2), (4, 6))]);
        store(&conn, digest, &[pair], &["v1"], &mark)
            .unwrap_or_else(|e| panic!("stores {digest}: {e}"));
    }
    reach_two("c-old");
    let [p14, p16, old] = ["c-14", "c-16", "c-old"].map(|c| pair_id_of(&conn, c, "v1"));
    assert_eq!(
        splits_for(&conn, p14),
        Ok(Some(vec![p14, p16, old])),
        "the fixture: c-old at their versions joins the two"
    );
    mark_at(&conn, "c-old", (VERSION, 2));
    pair_at(&conn, "c-old", "v1", (VERSION, 2));

    assert_eq!(splits_for(&conn, p14), Ok(Some(vec![p14])));
    assert_eq!(splits_for(&conn, p16), Ok(Some(vec![p16])));
}

/// A Split links chapters by their pages as derive does: through the pair that
/// places each, its best C, a tie going to a file the volume's edition shows,
/// never through a chapter placed by hand, which no pair places. A chapter of
/// another number on the same pages splits with it, whatever copy pair the two
/// hold above the copy bar.
#[test]
fn splits_for_links_by_pages_only_through_the_pair_that_places_each() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let series = plant_series(&conn, "Alpha", None);
    let vol1 = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
    let raw = plant_edition(&conn, vol1, "raw");
    plant_member(&conn, raw, 0, "Alpha/Alpha v01.cbz", "v1", Some(false));
    plant_spare(
        &conn,
        raw,
        0,
        "Alpha/Alpha v01 [alt].cbz",
        "v1-alt",
        "name",
        Some(false),
    );
    let fan = plant_edition(&conn, vol1, "fan");
    for (at, (digest, name)) in [
        ("c-14", "c001.4"),
        ("c-23", "c002.3"),
        ("c-alt", "c001.6"),
        ("c-tie", "c001.8"),
        ("c-placed", "c002.9"),
        ("c-stale", "c003.1"),
    ]
    .into_iter()
    .enumerate()
    {
        let at = i64::try_from(at).expect("a small ordinal");
        plant_member(
            &conn,
            fan,
            at,
            &format!("Alpha/Alpha {name}.cbz"),
            digest,
            Some(true),
        );
    }
    crate::chapter_placements::put(&conn, "c-placed", "Alpha", 1.0, None)
        .expect("places c-placed by hand");
    crate::chapter_placements::put(&conn, "c-stale", "Alpha", 9.0, None)
        .expect("places c-stale by hand in a volume the library lacks");
    let mark = a_mark(VERSION, 3);
    let on_4_to_6 = [((0, 2), (4, 6))];
    let best = |pair: NewChapterPair| NewChapterPair {
        c: 1.0,
        long_paired: 20,
        span: 20,
        ..pair
    };
    for (chapter, lookup) in [
        (
            "c-14",
            vec![
                on_pages("c-14", "v1", &on_4_to_6),
                a_pair(Kind::SameNumber, "c-14", "c-23", 0.8),
            ],
        ),
        ("c-23", vec![on_pages("c-23", "v1", &on_4_to_6)]),
        (
            "c-alt",
            vec![
                on_pages("c-alt", "v1", &on_4_to_6),
                best(on_pages("c-alt", "v1-alt", &on_4_to_6)),
            ],
        ),
        (
            "c-tie",
            vec![
                on_pages("c-tie", "v1", &on_4_to_6),
                on_pages("c-tie", "v1-alt", &on_4_to_6),
            ],
        ),
        ("c-placed", vec![on_pages("c-placed", "v1", &on_4_to_6)]),
        ("c-stale", vec![on_pages("c-stale", "v1", &on_4_to_6)]),
    ] {
        store(&conn, chapter, &lookup, &["v1", "v1-alt"], &mark)
            .unwrap_or_else(|e| panic!("stores {chapter}: {e}"));
    }
    let p14 = pair_id_of(&conn, "c-14", "v1");
    let p23 = pair_id_of(&conn, "c-23", "v1");
    let stale = pair_id_of(&conn, "c-stale", "v1");
    let (tie, tie_alt) = (
        pair_id_of(&conn, "c-tie", "v1"),
        pair_id_of(&conn, "c-tie", "v1-alt"),
    );

    assert_eq!(
        splits_for(&conn, p14),
        Ok(Some(vec![p14, p23, tie, tie_alt, stale])),
        "c002.3, the tie and c-stale split with c001.4; c-alt, placed on v01's other copy, \
         and c-placed, placed by hand, do not"
    );
}

#[test]
fn kept_apart_for_work_reports_split_on_both_volume_and_chapter_works() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_user(&conn, 4, "admin");
    let alpha = plant_series(&conn, "Alpha", Some("Alpha Display"));
    let beta = plant_series(&conn, "Beta", None);

    let vol1 = plant_work_with(&conn, "alpha-1", Some(alpha), Some(1.0), None, false);
    let raw1 = plant_edition(&conn, vol1, "raw");
    plant_member(&conn, raw1, 0, "Alpha/Alpha v01.cbz", "v1", Some(false));
    plant_spare(
        &conn,
        raw1,
        0,
        "Alpha/Alpha v01 [alt].cbz",
        "v1-spare",
        "name",
        Some(false),
    );

    let range_vol = plant_work_with(&conn, "beta-2-4", Some(beta), Some(2.0), Some(4.0), false);
    let raw_range = plant_edition(&conn, range_vol, "raw");
    plant_member(
        &conn,
        raw_range,
        0,
        "Beta/Beta v02-04.cbz",
        "v-range",
        Some(false),
    );

    let entry = plant_work_with(&conn, "alpha-chapters", Some(alpha), None, None, true);
    let fan = plant_edition(&conn, entry, "fan");
    plant_member(&conn, fan, 0, "Alpha/Alpha c001 [A].cbz", "c-a", Some(true));
    plant_spare(
        &conn,
        fan,
        0,
        "Alpha/Alpha c001 [B].cbz",
        "c-b",
        "name",
        Some(true),
    );

    let mark = a_mark(VERSION, 3);
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v1", 0.95),
            a_pair(Kind::Volume, "c-a", "v1-spare", 0.93),
            a_pair(Kind::Volume, "c-a", "v-range", 0.94),
            a_pair(Kind::SameNumber, "c-a", "c-b", 0.80),
        ],
        &["v1", "v1-spare", "v-range"],
        &mark,
    )
    .expect("stores c-a");
    store(
        &conn,
        "c-b",
        &[a_pair(Kind::Volume, "c-b", "v1", 0.92)],
        &["v1"],
        &mark,
    )
    .expect("stores c-b");
    store(
        &conn,
        "c-gone",
        &[a_pair(Kind::Volume, "c-gone", "v1", 0.95)],
        &["v1"],
        &mark,
    )
    .expect("stores orphaned c-gone");

    let p1 = pair_id_of(&conn, "c-a", "v1");
    let p_range = pair_id_of(&conn, "c-a", "v-range");
    let p_orphan = pair_id_of(&conn, "c-gone", "v1");

    let group = splits_for(&conn, p1).expect("splits_for").expect("some");
    assert_eq!(group.len(), 3);
    set_state(&conn, &group, matches::State::Split, Some(4)).expect("splits group");
    set_state(&conn, &[p_range], matches::State::Split, Some(4)).expect("splits range");
    set_state(&conn, &[p_orphan], matches::State::Split, Some(4)).expect("splits orphan");

    assert_eq!(
        kept_apart_for_work(&conn, vol1),
        Ok(vec![KeptChapterApart {
            id: p1,
            split: p1,
            chapter_sha256: "c-a".to_owned(),
            chapter_path: Some("Alpha/Alpha c001 [A].cbz".to_owned()),
            series: "Alpha Display".to_owned(),
            volume: None,
            volume_end: None,
            slug: "alpha-chapters".to_owned(),
            is_volume_side: true,
        }]),
        "volume side collapses the 3-pair split group and omits orphaned chapters"
    );

    assert_eq!(
        kept_apart_for_work(&conn, entry),
        Ok(vec![
            KeptChapterApart {
                id: p1,
                split: p1,
                chapter_sha256: "c-a".to_owned(),
                chapter_path: Some("Alpha/Alpha c001 [A].cbz".to_owned()),
                series: "Alpha Display".to_owned(),
                volume: Some(1.0),
                volume_end: None,
                slug: "alpha-1".to_owned(),
                is_volume_side: false,
            },
            KeptChapterApart {
                id: p_range,
                split: p_range,
                chapter_sha256: "c-a".to_owned(),
                chapter_path: Some("Alpha/Alpha c001 [A].cbz".to_owned()),
                series: "Beta".to_owned(),
                volume: Some(2.0),
                volume_end: Some(4.0),
                slug: "beta-2-4".to_owned(),
                is_volume_side: false,
            },
        ]),
        "chapter side names each counterpart volume work and collapses the split group"
    );
}

#[test]
fn splits_for_handles_placed_followers_transitive_links_and_declared_mismatch() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let series = plant_series(&conn, "Alpha", None);
    let vol1 = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
    let raw = plant_edition(&conn, vol1, "raw");
    plant_member(&conn, raw, 0, "Alpha/Alpha v01.cbz", "v1", Some(false));
    let fan = plant_edition(&conn, vol1, "fan");
    // Follower `c-b` is shown inside `vol1`; anchor `c-a` sits behind it as a spare.
    plant_member(&conn, fan, 0, "Alpha/Alpha c001 [B].cbz", "c-b", Some(true));
    plant_spare(
        &conn,
        fan,
        0,
        "Alpha/Alpha c001 [A].cbz",
        "c-a",
        "name",
        Some(true),
    );

    let entry = plant_work_with(&conn, "alpha-chapters", Some(series), None, None, true);
    let entry_fan = plant_edition(&conn, entry, "fan");
    // Transitive copy `c-c` in entry, and `c-hand`, whose filename says c001 but
    // whose number by hand is 9 (different Place -> excluded), on v01's own
    // pages in `vol1` as `c-a` is.
    plant_member(
        &conn,
        entry_fan,
        0,
        "Alpha/Alpha c001 [C].cbz",
        "c-c",
        Some(true),
    );
    plant_member(
        &conn,
        fan,
        1,
        "Alpha/Alpha c001 [H].cbz",
        "c-hand",
        Some(true),
    );
    conn.execute(
        "UPDATE member SET chapter_declared = 9.0, chapter_source = 'hand' WHERE sha256 = 'c-hand'",
        [],
    )
    .expect("sets hand chapter number");

    let mark = a_mark(VERSION, 3);
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v1", 0.95),
            a_pair(Kind::SameNumber, "c-a", "c-b", 0.80),
            a_pair(Kind::SameNumber, "c-a", "c-hand", 0.85),
        ],
        &["v1"],
        &mark,
    )
    .expect("stores c-a");
    store(
        &conn,
        "c-b",
        &[a_pair(Kind::SameNumber, "c-b", "c-c", 0.80)],
        &["v1"],
        &mark,
    )
    .expect("stores c-b (no direct volume pair)");
    store(
        &conn,
        "c-c",
        &[a_pair(Kind::Volume, "c-c", "v1", 0.94)],
        &["v1"],
        &mark,
    )
    .expect("stores c-c");
    store(
        &conn,
        "c-hand",
        &[a_pair(Kind::Volume, "c-hand", "v1", 0.96)],
        &["v1"],
        &mark,
    )
    .expect("stores c-hand");

    let p1 = pair_id_of(&conn, "c-a", "v1");
    let p_c = pair_id_of(&conn, "c-c", "v1");

    assert_eq!(
        splits_for(&conn, p1),
        Ok(Some(vec![p1, p_c])),
        "placed follower c-b bridges c-a to transitive c-c, while c-hand (Place 9) is excluded"
    );
}

#[test]
fn splits_for_resolves_chapter_ranges_and_non_numbered_titles() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let mark = a_mark(VERSION, 3);

    // Non-numbered title (`Final Chapter` has chapter_number == None) must read the
    // whole filename (`Chapter 2`), not skip past `Final Chapter` to `c005`.
    let non_num = plant_series(&conn, "Final Chapter", None);
    let vol_a = plant_work_with(
        &conn,
        "final-chapter-1",
        Some(non_num),
        Some(1.0),
        None,
        false,
    );
    let raw_a = plant_edition(&conn, vol_a, "raw");
    plant_member(
        &conn,
        raw_a,
        0,
        "Final Chapter/Final Chapter v01.cbz",
        "va",
        Some(false),
    );
    let entry_a = plant_work_with(
        &conn,
        "final-chapter-chapters",
        Some(non_num),
        None,
        None,
        true,
    );
    let fan_a = plant_edition(&conn, entry_a, "fan");
    plant_member(
        &conn,
        fan_a,
        0,
        "Final Chapter/Final Chapter 2 - c005.cbz",
        "fc-a",
        Some(true),
    );
    plant_spare(
        &conn,
        fan_a,
        0,
        "Final Chapter/Final Chapter c002.cbz",
        "fc-b",
        "name",
        Some(true),
    );

    // Title containing a chapter phrase (`86 Chapter 1`) followed by a chapter range
    // (`Ch. 3-5`) must skip the title so the range matches another `Ch. 3-5` copy.
    let num_title = plant_series(&conn, "86 Chapter 1", None);
    let vol_b = plant_work_with(&conn, "86-1", Some(num_title), Some(1.0), None, false);
    let raw_b = plant_edition(&conn, vol_b, "raw");
    plant_member(&conn, raw_b, 0, "86/86 v01.cbz", "vb", Some(false));
    let entry_b = plant_work_with(&conn, "86-chapters", Some(num_title), None, None, true);
    let fan_b = plant_edition(&conn, entry_b, "fan");
    plant_member(
        &conn,
        fan_b,
        0,
        "86/86 Chapter 1 - Ch. 3-5 [A].cbz",
        "rng-a",
        Some(true),
    );
    plant_spare(
        &conn,
        fan_b,
        0,
        "86/Bonus Ch. 3-5 [B].cbz",
        "rng-b",
        "name",
        Some(true),
    );

    store(
        &conn,
        "fc-a",
        &[
            a_pair(Kind::Volume, "fc-a", "va", 0.95),
            a_pair(Kind::SameNumber, "fc-a", "fc-b", 0.85),
        ],
        &["va"],
        &mark,
    )
    .expect("stores fc-a");
    store(
        &conn,
        "fc-b",
        &[a_pair(Kind::Volume, "fc-b", "va", 0.94)],
        &["va"],
        &mark,
    )
    .expect("stores fc-b");
    store(
        &conn,
        "rng-a",
        &[
            a_pair(Kind::Volume, "rng-a", "vb", 0.95),
            a_pair(Kind::SameNumber, "rng-a", "rng-b", 0.85),
        ],
        &["vb"],
        &mark,
    )
    .expect("stores rng-a");
    store(
        &conn,
        "rng-b",
        &[a_pair(Kind::Volume, "rng-b", "vb", 0.94)],
        &["vb"],
        &mark,
    )
    .expect("stores rng-b");

    let p_fc_a = pair_id_of(&conn, "fc-a", "va");
    let p_fc_b = pair_id_of(&conn, "fc-b", "va");
    assert_eq!(
        splits_for(&conn, p_fc_a),
        Ok(Some(vec![p_fc_a, p_fc_b])),
        "non-numbered title reads whole filename (Chapter 2) to link with fc-b"
    );

    let p_rng_a = pair_id_of(&conn, "rng-a", "vb");
    let p_rng_b = pair_id_of(&conn, "rng-b", "vb");
    assert_eq!(
        splits_for(&conn, p_rng_a),
        Ok(Some(vec![p_rng_a, p_rng_b])),
        "numbered title skips to trailing chapter range (Ch. 3-5) to link with rng-b"
    );
}

#[test]
fn splits_for_does_not_link_chapters_in_disjoint_matching_libraries() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = plant_matching_root(&conn, "LibA", "/lib-a");
    let root_b = plant_matching_root(&conn, "LibB", "/lib-b");

    let series = plant_series(&conn, "Alpha", None);
    let vol = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
    let raw = plant_edition(&conn, vol, "raw");
    plant_member_in(
        &conn,
        raw,
        0,
        "Alpha/Alpha v01.cbz",
        "v1-shared",
        Some(false),
        Some(root_a),
    );
    let member_id: i64 = conn
        .query_row(
            "SELECT id FROM member WHERE sha256 = 'v1-shared'",
            [],
            |r| r.get(0),
        )
        .expect("finds volume member");
    conn.execute(
        "INSERT INTO member_root (member_id, root_id) VALUES (?1, ?2)",
        rusqlite::params![member_id, root_b],
    )
    .expect("volume member reached by both libraries");

    let entry_a = plant_work_with(&conn, "alpha-chapters-a", Some(series), None, None, true);
    let fan_a = plant_edition(&conn, entry_a, "fan-a");
    plant_member_in(
        &conn,
        fan_a,
        0,
        "Alpha/Alpha c001 [A].cbz",
        "c-a",
        Some(true),
        Some(root_a),
    );

    let entry_b = plant_work_with(&conn, "alpha-chapters-b", Some(series), None, None, true);
    let fan_b = plant_edition(&conn, entry_b, "fan-b");
    plant_member_in(
        &conn,
        fan_b,
        0,
        "Alpha/Alpha c001 [B].cbz",
        "c-b",
        Some(true),
        Some(root_b),
    );

    let mark = a_mark(VERSION, 3);
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v1-shared", 0.95),
            a_pair(Kind::SameNumber, "c-a", "c-b", 0.85),
        ],
        &["v1-shared"],
        &mark,
    )
    .expect("stores c-a");
    store(
        &conn,
        "c-b",
        &[a_pair(Kind::Volume, "c-b", "v1-shared", 0.94)],
        &["v1-shared"],
        &mark,
    )
    .expect("stores c-b");

    let p_a = pair_id_of(&conn, "c-a", "v1-shared");
    let p_b = pair_id_of(&conn, "c-b", "v1-shared");
    assert_eq!(
        splits_for(&conn, p_a),
        Ok(Some(vec![p_a])),
        "disjoint matching-on libraries must not split c-b when splitting c-a"
    );
    assert_eq!(
        splits_for(&conn, p_b),
        Ok(Some(vec![p_b])),
        "disjoint matching-on libraries must not split c-a when splitting c-b"
    );

    // Once both chapters share a matching-on library, the same_number pair links them.
    let lib_a: i64 = conn
        .query_row("SELECT id FROM library WHERE name = 'LibA'", [], |r| {
            r.get(0)
        })
        .expect("finds LibA");
    conn.execute(
        "INSERT INTO library_root (library_id, root_id) VALUES (?1, ?2)",
        rusqlite::params![lib_a, root_b],
    )
    .expect("links root_b into LibA");
    assert_eq!(
        splits_for(&conn, p_a),
        Ok(Some(vec![p_a, p_b])),
        "sharing a matching-on library links the same_number copy set"
    );
}

/// The pairs among some digests are the readable pairs between two of them,
/// in [`readable`]'s order and whole: a pair with one digest outside them is
/// left out whichever side it is on, and so is one [`readable`] does not
/// give, split or waiting on a lookup, though both its digests are asked.
#[test]
fn the_pairs_among_digests_are_the_readable_pairs_between_two_of_them() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let mark = a_mark(VERSION, 1);
    // T's pairs are stored first and last, so S's ids sit between them.
    store(
        &conn,
        "t-c1",
        &[a_pair(Kind::Volume, "t-c1", "t-v1", 0.96)],
        &["t-v1"],
        &mark,
    )
    .expect("stores t-c1's lookup");
    store(
        &conn,
        "s-c1",
        &[
            a_pair(Kind::Volume, "s-c1", "s-v1", 0.95),
            a_pair(Kind::Volume, "s-c1", "s-v2", 0.94),
            a_pair(Kind::Volume, "s-c1", "s-waiting", 0.93),
            a_pair(Kind::Volume, "s-c1", "t-v1", 0.92),
            a_pair(Kind::SameNumber, "s-c1", "s-c2", 0.8),
            a_pair(Kind::SameNumber, "s-c1", "t-c1", 0.7),
        ],
        &["s-v1", "s-v2", "s-waiting", "t-v1"],
        &mark,
    )
    .expect("stores s-c1's lookup");
    store(
        &conn,
        "s-c2",
        &[a_pair(Kind::Volume, "s-c2", "s-v1", 0.91)],
        &["s-v1"],
        &mark,
    )
    .expect("stores s-c2's lookup");
    store(
        &conn,
        "t-c2",
        &[
            a_pair(Kind::Volume, "t-c2", "s-v1", 0.9),
            a_pair(Kind::SameNumber, "t-c1", "t-c2", 0.75),
        ],
        &["s-v1"],
        &mark,
    )
    .expect("stores t-c2's lookup");
    pair_at(&conn, "s-c1", "s-waiting", (VERSION - 1, 1));
    set_state(
        &conn,
        &[pair_id_of(&conn, "s-c1", "s-v2")],
        matches::State::Split,
        None,
    )
    .expect("splits s-c1 from s-v2");
    let every = readable(&conn).expect("reads the readable pairs");
    assert_eq!(
        every,
        pair_rows(
            &conn,
            &[
                ("t-c1", "t-v1"),
                ("s-c1", "s-v1"),
                ("s-c1", "t-v1"),
                ("s-c1", "s-c2"),
                ("s-c1", "t-c1"),
                ("s-c2", "s-v1"),
                ("t-c2", "s-v1"),
                ("t-c1", "t-c2"),
            ]
        ),
        "the fixture: every pair but the split one and the waiting one"
    );

    let of_s = ["s-c2", "s-v2", "s-waiting", "s-v1", "s-c1"];
    assert_eq!(
        readable_among(&conn, &of_s),
        Ok(pair_rows(
            &conn,
            &[("s-c1", "s-v1"), ("s-c1", "s-c2"), ("s-c2", "s-v1")]
        )),
        "S's three, by id: none to or from T's files, nor the split or waiting one"
    );
    let all = [
        "s-c1",
        "s-c2",
        "s-v1",
        "s-v2",
        "s-waiting",
        "t-c1",
        "t-c2",
        "t-v1",
    ];
    assert_eq!(
        readable_among(&conn, &all),
        Ok(every),
        "among every digest, every readable pair"
    );
    assert_eq!(
        readable_among(&conn, &["s-c1", "t-c2"]),
        Ok(Vec::new()),
        "each is in a pair, but in none together"
    );
    assert_eq!(readable_among(&conn, &[]), Ok(Vec::new()), "among none");
}

/// A work's panel reads its pairs on every open, so the read must seek each
/// of the work's digests in the index on `chapter` and never walk
/// `chapter_match`. Nor may it seek on `chapter` and `other` together: that
/// is one seek for each two of the digests.
#[test]
fn the_pairs_among_digests_are_sought_by_chapter() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let sql = readable_sql(READABLE_AMONG);
    let plan: Vec<String> = conn
        .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
        .expect("plans")
        .query_map([Kind::Volume.as_str(), "[]"], |r| r.get(3))
        .expect("reads the plan")
        .collect::<Result<_, _>>()
        .expect("plan rows");
    assert!(
        plan.iter()
            .any(|step| step.starts_with("SEARCH p USING INDEX") && step.ends_with("(chapter=?)")),
        "{plan:?}"
    );
    assert!(
        !plan
            .iter()
            .any(|step| step.split_whitespace().take(2).eq(["SCAN", "p"])),
        "{plan:?}"
    );
}

/// A link by pages is weighed between the whole sets it would join, chapters
/// the Split has not reached among them: c-15 sits on c-14's pages, but its
/// copy c-15b is measured not to be c-14's, so the two stay apart. With that
/// measurement at the copy bar they split as one.
#[test]
fn a_split_weighs_the_whole_set_of_a_chapter_on_its_pages() {
    for (c, together) in [(0.4, false), (COPY_BAR, true)] {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let series = plant_series(&conn, "Alpha", None);
        let vol1 = plant_work_with(&conn, "alpha-1", Some(series), Some(1.0), None, false);
        let raw = plant_edition(&conn, vol1, "raw");
        plant_member(&conn, raw, 0, "Alpha/Alpha v01.cbz", "v1", Some(false));
        let en = plant_edition(&conn, vol1, "en");
        plant_member(&conn, en, 0, "Alpha/Alpha c014.cbz", "c-14", Some(true));
        plant_member(&conn, en, 1, "Alpha/Alpha c015.cbz", "c-15", Some(true));
        let entry = plant_work_with(&conn, "alpha-chapters", Some(series), None, None, true);
        let loose = plant_edition(&conn, entry, "en");
        let copy = "Alpha/Alpha c015 [B].cbz";
        plant_member(&conn, loose, 0, copy, "c-15b", Some(true));
        let mark = a_mark(VERSION, 3);
        let on_4_to_6 = [((0, 2), (4, 6))];
        for (chapter, lookup) in [
            ("c-15b", vec![]),
            (
                "c-14",
                vec![
                    on_pages("c-14", "v1", &on_4_to_6),
                    a_pair(Kind::SameNumber, "c-14", "c-15b", c),
                ],
            ),
            (
                "c-15",
                vec![
                    on_pages("c-15", "v1", &on_4_to_6),
                    a_pair(Kind::SameNumber, "c-15", "c-15b", 0.8),
                ],
            ),
        ] {
            store(&conn, chapter, &lookup, &["v1"], &mark)
                .unwrap_or_else(|e| panic!("stores {chapter}: {e}"));
        }
        let [p14, p15] = ["c-14", "c-15"].map(|chapter| pair_id_of(&conn, chapter, "v1"));

        let (of_14, of_15) = if together {
            (vec![p14, p15], vec![p15, p14])
        } else {
            (vec![p14], vec![p15])
        };
        assert_eq!(splits_for(&conn, p14), Ok(Some(of_14)), "at {c}");
        assert_eq!(splits_for(&conn, p15), Ok(Some(of_15)), "at {c}");
    }
}

/// How many statements one [`splits_for`] of chapter pair `id` issues, and
/// what it answers.
fn statements_splitting(conn: &mut Connection, id: i64) -> (usize, Option<Vec<i64>>) {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    thread_local! {
        static SPLIT_STATEMENTS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    }
    fn count(event: TraceEvent<'_>) {
        if let TraceEvent::Stmt(..) = event {
            SPLIT_STATEMENTS.with(|statements| statements.set(statements.get() + 1));
        }
    }

    SPLIT_STATEMENTS.with(|statements| statements.set(0));
    conn.trace_v2(TraceEventCodes::SQLITE_TRACE_STMT, Some(count))
        .expect("traces all SQLite statements");
    let splits = splits_for(conn, id).expect("reads what the split sets apart");
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears the trace");
    (SPLIT_STATEMENTS.with(std::cell::Cell::get), splits)
}

/// A Split of Alpha's c001 walks its own copy set: Beta's and Gamma's
/// chapters, each two copies linked at the same versions in the same library,
/// are no part of it, so the Split answers the same and issues the same
/// number of statements with them stored as without.
#[test]
fn a_split_reads_no_chapter_its_copy_set_does_not_reach() {
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let mark = a_mark(VERSION, 3);
    let alpha = plant_series(&conn, "Alpha", None);
    let vol1 = plant_work_with(&conn, "alpha-1", Some(alpha), Some(1.0), None, false);
    let raw = plant_edition(&conn, vol1, "raw");
    plant_member(&conn, raw, 0, "Alpha/Alpha v01.cbz", "v1", Some(false));
    let entry = plant_work_with(&conn, "alpha-chapters", Some(alpha), None, None, true);
    let fan = plant_edition(&conn, entry, "fan");
    for (ordinal, (path, digest)) in (0..).zip([
        ("Alpha/Alpha c001 [A].cbz", "c-a"),
        ("Alpha/Alpha c001 [B].cbz", "c-b"),
        ("Alpha/Alpha c001 [C].cbz", "c-c"),
    ]) {
        plant_member(&conn, fan, ordinal, path, digest, Some(true));
    }
    store(
        &conn,
        "c-a",
        &[
            a_pair(Kind::Volume, "c-a", "v1", 0.95),
            a_pair(Kind::SameNumber, "c-a", "c-b", 0.8),
        ],
        &["v1"],
        &mark,
    )
    .expect("stores c-a");
    store(
        &conn,
        "c-b",
        &[a_pair(Kind::SameNumber, "c-b", "c-c", 0.8)],
        &["v1"],
        &mark,
    )
    .expect("stores c-b");
    store(
        &conn,
        "c-c",
        &[a_pair(Kind::Volume, "c-c", "v1", 0.94)],
        &["v1"],
        &mark,
    )
    .expect("stores c-c");
    let (p_a, p_c) = (
        pair_id_of(&conn, "c-a", "v1"),
        pair_id_of(&conn, "c-c", "v1"),
    );

    let (alone, splits_alone) = statements_splitting(&mut conn, p_a);
    assert_eq!(
        splits_alone,
        Some(vec![p_a, p_c]),
        "the fixture: c-b links c-a to c-c, whose pair to v1 goes with c-a's"
    );

    for name in ["Beta", "Gamma"] {
        let series = plant_series(&conn, name, None);
        let entry = plant_work_with(
            &conn,
            &format!("{name}-chapters"),
            Some(series),
            None,
            None,
            true,
        );
        let fan = plant_edition(&conn, entry, "fan");
        let (a, b) = (format!("{name}-a"), format!("{name}-b"));
        for (ordinal, (group, digest)) in (0..).zip([("A", &a), ("B", &b)]) {
            plant_member(
                &conn,
                fan,
                ordinal,
                &format!("{name}/{name} c001 [{group}].cbz"),
                digest,
                Some(true),
            );
        }
        store(
            &conn,
            &a,
            &[a_pair(Kind::SameNumber, &a, &b, 0.8)],
            &[],
            &mark,
        )
        .expect("stores a copy pair of another series");
        store(&conn, &b, &[], &[], &mark).expect("marks its other chapter");
    }
    let linked = readable(&conn)
        .expect("reads the readable pairs")
        .iter()
        .filter(|pair| links_copies(&pair.new))
        .count();
    assert_eq!(linked, 4, "the fixture: two links of Alpha's and two more");

    let (among_others, splits_among_others) = statements_splitting(&mut conn, p_a);
    assert_eq!(
        splits_among_others, splits_alone,
        "the same pairs set apart"
    );
    assert_eq!(
        among_others, alone,
        "a split issued {alone} statements with only its own copy set stored \
         and {among_others} beside two other series' copy pairs"
    );
}
