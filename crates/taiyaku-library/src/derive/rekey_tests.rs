//! An edition whose every file a derive files under another key of its own
//! work (O709): each test keys files after their first derive, as a
//! directory's key, a rule or an accepted proposal does.

use std::path::Path;

use rusqlite::Connection;
use rusqlite::types::Value;

use super::chapter_tests::{matching_off, shelved_in};
use super::tests::{a_book, pause, scalar, scanned_root};
use crate::account::Access;
use crate::book_pins::{self, Pin};
use crate::browse::{self, WorkCard};
use crate::follow::tests::{Stored, column, table};
use crate::follow::{Marked, mark_read};
use crate::scan::tests::{write_archive, write_archive_labelled};
use crate::state::{notes, progress, put_notes, put_progress};
use crate::{Library, NOTES_VERSION, Note, Notes, Progress, derive, proposals, scan};

/// Each work as `series vN hub: key[files] …`, by series, volume and id, its
/// editions by key and their files in member order.
pub(super) fn shelf(conn: &Connection) -> Vec<String> {
    let works: Vec<(i64, String, Option<f64>, String)> = conn
        .prepare(
            "SELECT w.id, coalesce(s.sort_title, '-'), w.volume, w.hub FROM work w
               LEFT JOIN series s ON s.id = w.series_id
              ORDER BY 2, w.volume, w.id",
        )
        .and_then(|mut q| {
            q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .expect("works");
    works
        .into_iter()
        .map(|(id, series, volume, hub)| {
            let members: Vec<(String, Option<String>)> = conn
                .prepare(
                    "SELECT e.key, m.path FROM edition e LEFT JOIN member m ON m.edition_id = e.id
                      WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
                )
                .and_then(|mut q| q.query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))?.collect())
                .expect("members");
            let mut line = format!(
                "{series} v{} {hub}:",
                volume.map_or("-".to_owned(), |v| v.to_string())
            );
            let mut at: Option<String> = None;
            for (key, path) in members {
                let name = path.map_or(String::new(), |p| {
                    Path::new(&p)
                        .file_name()
                        .map_or_else(String::new, |n| n.to_string_lossy().into_owned())
                });
                if at.as_ref() == Some(&key) {
                    line.push_str(&format!(", {name}"));
                } else {
                    if at.is_some() {
                        line.push(']');
                    }
                    line.push_str(&format!(" {key}[{name}"));
                    at = Some(key);
                }
            }
            if at.is_some() {
                line.push(']');
            }
            line
        })
        .collect()
}

/// (kept, retired, unretired, moved positions, moved notes, waiting rows,
/// discarded rows, rekeyed, emptied).
fn counts(r: &derive::DeriveReport) -> [usize; 9] {
    [
        r.kept_editions,
        r.retired_editions,
        r.unretired_editions,
        r.moved_positions,
        r.moved_notes,
        r.waiting_rows,
        r.discarded_rows,
        r.rekeyed,
        r.emptied_works,
    ]
}

pub(super) fn keyed(conn: &Connection, root: &scan::Root, key: Option<&str>) -> scan::Root {
    scan::update_root(
        conn,
        root.id,
        &scan::RootPatch {
            edition_key: Some(key.map(str::to_owned)),
            ..Default::default()
        },
    )
    .expect("keys the directory");
    let root = scan::roots(conn)
        .expect("lists")
        .into_iter()
        .find(|r| r.id == root.id)
        .expect("the directory");
    scan::scan_root(conn, &root).expect("scans again");
    root
}

pub(super) fn rule(conn: &Connection, ordinal: i64, pattern: &str, key: &str) {
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (?1, 'regex', ?2, 'path', ?3)",
        rusqlite::params![ordinal, pattern, key],
    )
    .expect("a rule setting a key");
}

/// A rule giving series `series` to every path `pattern` matches.
fn series_rule(conn: &Connection, ordinal: i64, pattern: &str, series: &str) {
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (?1, 'regex', ?2, 'path', ?3)",
        rusqlite::params![ordinal, pattern, series],
    )
    .expect("a rule setting a series");
}

pub(super) fn place(conn: &Connection, work: i64, edition: &str, slot: u32) {
    put_progress(
        conn,
        work,
        1,
        &Progress {
            edition: edition.to_owned(),
            slot,
        },
    )
    .expect("a reader's place");
}

pub(super) fn a_note(conn: &Connection, work: i64, edition: &str, slot: u32) {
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
                edition: edition.to_owned(),
                slot,
                region: None,
                color: None,
                body: "kept".to_owned(),
                created: "2026-12-22 00:00:00".to_owned(),
                updated: "2026-12-22 00:00:00".to_owned(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("a reader's note");
}

/// Reader 1's places on a work, as (key, slot).
pub(super) type Places = Vec<(String, u32)>;
/// Reader 1's notes on a work, as (key, slot, stale).
pub(super) type NoteRows = Vec<(String, u32, bool)>;

/// Reader 1's rows on `work`.
pub(super) fn rows(conn: &Connection, work: i64) -> (Places, NoteRows) {
    (
        progress(conn, work, 1)
            .expect("places")
            .into_iter()
            .map(|p| (p.edition, p.slot))
            .collect(),
        notes(conn, work, 1)
            .expect("notes")
            .notes
            .into_iter()
            .map(|n| (n.edition, n.slot, n.stale))
            .collect(),
    )
}

/// Reader 1's place under `key` was saved at `at`.
fn saved_at(conn: &Connection, key: &str, at: &str) {
    let saved = conn
        .execute(
            "UPDATE progress SET updated = ?2 WHERE edition = ?1",
            [key, at],
        )
        .expect("dates the place");
    assert_eq!(saved, 1, "one place under {key}");
}

pub(super) fn first_work(conn: &Connection) -> i64 {
    scalar(conn, "SELECT min(id) FROM work")
}

/// `Foo/Foo v01.cbz` (3 pages) and `Foo v02.cbz` (4), derived under no key.
pub(super) fn two_volumes(label: &str) -> (crate::tests::TempDir, Library, scan::Root) {
    let dir = crate::tests::tempdir(label);
    write_archive(&dir.path().join("Foo/Foo v01.cbz"), 3);
    write_archive(&dir.path().join("Foo/Foo v02.cbz"), 4);
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        derive::derive(&conn).expect("derives");
        root
    };
    (dir, library, root)
}

#[test]
fn a_directory_keyed_after_its_first_scan_shows_each_file_once() {
    let (_dir, library, root) = two_volumes("rekey-directory");
    let conn = library.conn();
    let work = first_work(&conn);
    place(&conn, work, "raw", 2);
    a_note(&conn, work, "raw", 1);
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");
    let again = derive::derive(&conn).expect("derives again");

    assert_eq!(
        (
            shelf(&conn),
            rows(&conn, work),
            counts(&report),
            counts(&again)
        ),
        (
            vec![
                "Foo v1 en: en[Foo v01.cbz]".to_owned(),
                "Foo v2 en: en[Foo v02.cbz]".to_owned()
            ],
            (
                vec![("en".to_owned(), 2)],
                vec![("en".to_owned(), 1, false)]
            ),
            [0, 2, 0, 1, 1, 0, 0, 0, 0],
            [0; 9],
        )
    );
}

#[test]
fn a_rule_keying_a_directory_after_its_first_scan_shows_each_file_once() {
    let (_dir, library, _root) = two_volumes("rekey-rule");
    let conn = library.conn();
    rule(&conn, 99, "^Foo/", "en");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), counts(&report)),
        (
            vec![
                "Foo v1 en: en[Foo v01.cbz]".to_owned(),
                "Foo v2 en: en[Foo v02.cbz]".to_owned()
            ],
            [0, 2, 0, 0, 0, 0, 0, 0, 0],
        )
    );
}

/// Foo's v01, and `Foo - Full Color Edition`'s v01 and v02, whose `edition-of`
/// proposal is accepted: v01 joins Foo's work as it always did, and v02,
/// which Foo has none of, keeps its own work under the new key.
fn accepted(label: &str) -> (crate::tests::TempDir, Library, i64) {
    let dir = crate::tests::tempdir(label);
    write_archive(&dir.path().join("Foo/Foo - v01.cbz"), 3);
    let colour = dir.path().join("Foo - Full Color Edition");
    write_archive(&colour.join("Foo - Full Color Edition - v01.cbz"), 4);
    write_archive(&colour.join("Foo - Full Color Edition - v02.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let proposal = {
        let conn = library.conn();
        scanned_root(&conn, dir.path(), None);
        derive::derive(&conn).expect("derives");
        let proposal = proposals::open(&conn, 0.0).expect("open").remove(0).id;
        proposals::accept(&conn, proposal).expect("accepts");
        proposal
    };
    (dir, library, proposal)
}

#[test]
fn an_accepted_proposal_shows_each_file_once() {
    let (_dir, library, _) = accepted("rekey-accept");
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), counts(&report)),
        (
            vec![
                "Foo v1 raw: full-color-edition[Foo - Full Color Edition - v01.cbz] \
                 raw[Foo - v01.cbz]"
                    .to_owned(),
                "Foo v2 full-color-edition: \
                 full-color-edition[Foo - Full Color Edition - v02.cbz]"
                    .to_owned()
            ],
            [0, 1, 0, 0, 0, 0, 0, 0, 1],
        )
    );
}

/// O74: the un-accept puts v02's own work back whole, and leaves v01's
/// `full-color-edition` on Foo's work beside the new work its file goes to.
#[test]
fn an_unaccepted_proposal_leaves_only_the_edition_whose_file_went_to_another_work() {
    let (_dir, library, proposal) = accepted("rekey-unaccept");
    let conn = library.conn();
    derive::derive(&conn).expect("derives under the accept");
    let unaccepted = proposals::unaccept(&conn, proposal).expect("un-accepts");
    assert!(
        matches!(unaccepted, proposals::Offer::Made(_)),
        "the fixture"
    );

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), counts(&report)),
        (
            vec![
                "Foo v1 raw: full-color-edition[Foo - Full Color Edition - v01.cbz] \
                 raw[Foo - v01.cbz]"
                    .to_owned(),
                "Foo - Full Color Edition v1 raw: raw[Foo - Full Color Edition - v01.cbz]"
                    .to_owned(),
                "Foo - Full Color Edition v2 raw: raw[Foo - Full Color Edition - v02.cbz]"
                    .to_owned(),
            ],
            [1, 1, 0, 0, 0, 0, 0, 0, 0],
        )
    );
}

/// One volume of two files, `part1` (2 pages) and `part2` (3).
fn two_parts(label: &str) -> (crate::tests::TempDir, Library, scan::Root) {
    let dir = crate::tests::tempdir(label);
    write_archive(&dir.path().join("Foo/Foo v01 part1.cbz"), 2);
    write_archive(&dir.path().join("Foo/Foo v01 part2.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        derive::derive(&conn).expect("derives");
        assert_eq!(
            shelf(&conn),
            ["Foo v1 raw: raw[Foo v01 part1.cbz, Foo v01 part2.cbz]"],
            "the fixture"
        );
        root
    };
    (dir, library, root)
}

#[test]
fn an_edition_whose_files_go_to_two_keys_is_retired_and_each_row_follows_its_page() {
    let (_dir, library, _root) = two_parts("rekey-two-keys");
    let conn = library.conn();
    let work = first_work(&conn);
    place(&conn, work, "raw", 3);
    a_note(&conn, work, "raw", 1);
    rule(&conn, 98, "part1", "en");
    rule(&conn, 99, "part2", "fr");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), rows(&conn, work), counts(&report)),
        (
            vec!["Foo v1 en: en[Foo v01 part1.cbz] fr[Foo v01 part2.cbz]".to_owned()],
            (
                vec![("fr".to_owned(), 1)],
                vec![("en".to_owned(), 1, false)]
            ),
            [0, 1, 0, 1, 1, 0, 0, 1, 0],
        )
    );
}

#[test]
fn an_edition_with_a_file_still_under_its_key_is_rewritten_not_retired() {
    let (_dir, library, _root) = two_parts("rekey-one-part");
    let conn = library.conn();
    rule(&conn, 99, "part2", "fr");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), counts(&report)[1]),
        (
            vec!["Foo v1 raw: fr[Foo v01 part2.cbz] raw[Foo v01 part1.cbz]".to_owned()],
            0
        )
    );
}

#[test]
fn an_edition_with_a_file_gone_from_disk_is_retired_once_the_rest_show_under_another_key() {
    let (dir, library, root) = two_parts("rekey-gone");
    let conn = library.conn();
    let work = first_work(&conn);
    place(&conn, work, "raw", 3);
    std::fs::remove_file(dir.path().join("Foo/Foo v01 part2.cbz")).expect("part2 goes");
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), rows(&conn, work).0, counts(&report)),
        (
            vec!["Foo v1 en: en[Foo v01 part1.cbz]".to_owned()],
            vec![("raw".to_owned(), 3)],
            [0, 1, 0, 0, 0, 1, 0, 1, 0],
        )
    );
}

/// A file whose bytes are no archive now is scanned and placed nowhere, so
/// the edition holding it stands.
#[test]
fn an_edition_with_a_file_placed_nowhere_stands() {
    let (dir, library, root) = two_parts("rekey-unplaced");
    let conn = library.conn();
    std::fs::write(dir.path().join("Foo/Foo v01 part2.cbz"), b"no archive").expect("rewrites");
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), counts(&report)[..3].to_vec()),
        (
            vec![
                "Foo v1 raw: en[Foo v01 part1.cbz] raw[Foo v01 part1.cbz, Foo v01 part2.cbz]"
                    .to_owned()
            ],
            vec![1, 0, 0]
        )
    );
}

/// A paused directory's files are read by their held readings, which a rule
/// files as it files any other, so the old key goes; a file that changed
/// before the pause is still the one held.
#[test]
fn a_paused_directorys_edition_is_retired_as_a_rule_keys_it() {
    let (dir, library, root) = two_volumes("rekey-paused");
    let conn = library.conn();
    write_archive_labelled(&dir.path().join("Foo/Foo v01.cbz"), 6, "jpg", "changed");
    scan::scan_root(&conn, &root).expect("walks the change");
    pause(&conn, &root);
    rule(&conn, 99, "^Foo/", "en");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), counts(&report)[..3].to_vec()),
        (
            vec![
                "Foo v1 en: en[Foo v01.cbz]".to_owned(),
                "Foo v2 en: en[Foo v02.cbz]".to_owned()
            ],
            vec![0, 2, 0]
        )
    );
    assert_eq!(
        scalar(&conn, "SELECT sum(pages) FROM member"),
        7,
        "v01 by its held reading"
    );
}

/// A `taiyaku.json` naming v01's file `jp`: the derive writes the file under
/// `raw` on the same work, and the document's edition stands beside it.
#[test]
fn an_edition_a_sidecar_names_stands() {
    let (dir, library, _root) = two_volumes("rekey-sidecar");
    let conn = library.conn();
    let work = first_work(&conn);
    let mut doc = crate::project::sidecar(&conn, work).expect("projects");
    let raw = doc.editions.remove("raw").expect("raw");
    doc.editions.insert("jp".to_owned(), raw);
    doc.hub = "jp".to_owned();
    crate::import::sidecar(&conn, &doc, &dir.path().join("Foo/taiyaku.json")).expect("imports");
    assert_eq!(shelf(&conn)[0], "Foo v1 jp: jp[Foo v01.cbz]", "the fixture");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn)[0].as_str(), counts(&report)[..3].to_vec()),
        ("Foo v1 jp: jp[Foo v01.cbz] raw[Foo v01.cbz]", vec![1, 0, 0])
    );
}

/// An EPUB's place and note name a page of its file as a comic's do.
#[test]
fn a_books_rows_follow_it_to_its_new_key() {
    let dir = crate::tests::tempdir("rekey-book");
    a_book(dir.path(), "Poe/Poems.epub", Some("Poems"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = first_work(&conn);
    place(&conn, work, "raw", 0);
    a_note(&conn, work, "raw", 0);
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (rows(&conn, work), counts(&report)),
        (
            (
                vec![("en".to_owned(), 0)],
                vec![("en".to_owned(), 0, false)]
            ),
            [0, 1, 0, 1, 1, 0, 0, 0, 0],
        ),
        "{:?}",
        shelf(&conn)
    );
}

/// A place the reader already holds under the new key, saved at the same time
/// or later, is never overwritten: the old one waits under the old key, and
/// shows again if the key comes back.
#[test]
fn a_place_as_new_already_held_under_the_new_key_stands_and_the_old_one_waits() {
    for held_at in ["2026-12-01 00:00:00", "2026-12-02 00:00:00"] {
        let (_dir, library, root) = two_volumes("rekey-both-places");
        let conn = library.conn();
        let work = first_work(&conn);
        place(&conn, work, "raw", 2);
        saved_at(&conn, "raw", "2026-12-01 00:00:00");
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             VALUES (1, ?1, 'en', 0, ?2)",
            rusqlite::params![work, held_at],
        )
        .expect("a place under en");
        let before = table(&conn, "progress");
        let root = keyed(&conn, &root, Some("en"));

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            (table(&conn, "progress"), counts(&report)),
            (before.clone(), [0, 2, 0, 0, 0, 1, 0, 0, 0]),
            "en's saved at {held_at}"
        );
        let again = derive::derive(&conn).expect("derives again");
        assert_eq!(
            (table(&conn, "progress"), counts(&again)),
            (before.clone(), [0; 9]),
            "a second derive, en's saved at {held_at}"
        );
        keyed(&conn, &root, None);
        derive::derive(&conn).expect("derives under raw again");
        assert_eq!(
            (shelf(&conn)[0].as_str(), table(&conn, "progress")),
            ("Foo v1 raw: raw[Foo v01.cbz]", before),
            "raw's own place shows again, en's saved at {held_at}"
        );
    }
}

/// `row` of `progress` standing under `key`, every other column as it was.
pub(super) fn under(row: &Stored, key: &str) -> Stored {
    row.iter()
        .map(|(name, value)| {
            let value = match name.as_str() {
                "edition" => key.to_owned().into(),
                _ => value.clone(),
            };
            (name.clone(), value)
        })
        .collect()
}

/// A volume finished under its old key by a reader with an older place under
/// the new one stays finished: the two places change keys, each with all of
/// its own columns, and change back with the key.
#[test]
fn a_newer_place_takes_the_new_key_and_the_older_one_there_waits() {
    let (_dir, library, root) = two_volumes("rekey-newer-place");
    let conn = library.conn();
    let v01 = first_work(&conn);
    let v02 = scalar(&conn, "SELECT max(id) FROM work");
    conn.execute(
        "INSERT INTO progress
           (user_id, work_id, edition, slot, updated, completed_at, read_count, save_id)
         VALUES (1, ?1, 'en', 0, '2026-11-01 00:00:00', '2026-10-01 00:00:00', 1, 'enssave')",
        [v01],
    )
    .expect("an old place under en");
    let marked = mark_read(&conn, 1, v01, "raw", "2026-12-01 00:00:00").expect("marks v01 read");
    assert_eq!(marked, Marked::Marked, "the fixture");
    conn.execute(
        "UPDATE progress SET completed_at = '2026-12-01 00:00:00', read_count = 3
          WHERE edition = 'raw'",
        [],
    )
    .expect("counts the reading");
    let before = table(&conn, "progress");
    let [en, raw] = before.as_slice() else {
        panic!("two places, by key: {before:?}");
    };
    // v01 on Home's Read, and v02, unread, next in Continue.
    let finished_on = |key: &str| {
        let v01 = (v01, key.to_owned(), false, true, None);
        let v02 = (v02, key.to_owned(), true, false, None);
        [vec![v01.clone(), v02.clone()], vec![v01], vec![v02]]
    };
    assert_eq!(cards(&conn), finished_on("raw"), "the fixture");
    let root = keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    let changed = [under(raw, "en"), under(en, "raw")];
    assert_eq!(table(&conn, "progress"), changed);
    assert_eq!(counts(&report), [0, 2, 0, 1, 0, 1, 0, 0, 0]);
    assert_eq!(cards(&conn), finished_on("en"));
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(counts(&again), [0; 9], "a second derive");
    assert_eq!(table(&conn, "progress"), changed, "a second derive");

    keyed(&conn, &root, None);
    let undone = derive::derive(&conn).expect("derives the undo");
    assert_eq!(table(&conn, "progress"), before, "the key taken back");
    assert_eq!(counts(&undone), [0, 2, 0, 1, 0, 1, 0, 0, 0]);
    assert_eq!(cards(&conn), finished_on("raw"), "the key taken back");
}

/// So does one read on under the new key, once the key is taken back, though
/// a tab left open saved an older place under the old key meanwhile.
#[test]
fn a_volume_finished_under_the_new_key_stays_finished_as_the_key_is_taken_back() {
    let (_dir, library, root) = two_volumes("rekey-undo-newer");
    let conn = library.conn();
    let work = first_work(&conn);
    let root = keyed(&conn, &root, Some("en"));
    derive::derive(&conn).expect("derives");
    place(&conn, work, "raw", 1);
    saved_at(&conn, "raw", "2026-12-01 00:00:00");
    let marked = mark_read(&conn, 1, work, "en", "2026-12-05 00:00:00").expect("marks v01 read");
    assert_eq!(marked, Marked::Marked, "the fixture");
    let before = table(&conn, "progress");
    let [en, raw] = before.as_slice() else {
        panic!("two places, by key: {before:?}");
    };
    let root = keyed(&conn, &root, None);

    let report = derive::derive(&conn).expect("derives the undo");

    let changed = [under(raw, "en"), under(en, "raw")];
    assert_eq!(table(&conn, "progress"), changed);
    assert_eq!(counts(&report), [0, 2, 0, 1, 0, 1, 0, 0, 0]);
    let [works, read, _] = cards(&conn);
    let finished = (work, "raw".to_owned(), false, true, None);
    assert_eq!((&works[0], read), (&finished, vec![finished.clone()]));
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(counts(&again), [0; 9], "a second derive");
    assert_eq!(table(&conn, "progress"), changed, "a second derive");

    keyed(&conn, &root, Some("en"));
    derive::derive(&conn).expect("derives under en again");
    assert_eq!(table(&conn, "progress"), before, "under en again");
}

/// Two editions of one entry, `a` and `b` of two chapters each, go to the key
/// `en` at once, their reader in both and, in some cases, under `en` already.
/// Whichever is retired first, the newest place is the one under `en`, the one
/// that stood there takes its key, and every other keeps its own key and slot;
/// both keys back, each place stands as it did.
#[test]
fn the_newest_place_of_two_editions_given_one_key_is_the_one_shown() {
    const OLD: &str = "2026-11-01 00:00:00";
    const MID: &str = "2026-11-15 00:00:00";
    const NEW: &str = "2026-12-01 00:00:00";
    // The key whose directory holds c001 and c002, when each place was saved,
    // by `a`, `b` and `en`, then the places after: the key each stands under,
    // the one it stood under and its slot; and how many moved and wait.
    type Case = (
        &'static str,
        [Option<&'static str>; 3],
        &'static [(&'static str, &'static str, i64)],
        [usize; 2],
    );
    let cases: [Case; 8] = [
        (
            "a",
            [Some(OLD), Some(NEW), None],
            &[("a", "a", 1), ("en", "b", 7)],
            [1, 1],
        ),
        (
            "a",
            [Some(NEW), Some(OLD), None],
            &[("b", "b", 3), ("en", "a", 1)],
            [1, 1],
        ),
        (
            "b",
            [Some(OLD), Some(NEW), None],
            &[("a", "a", 1), ("en", "b", 3)],
            [1, 1],
        ),
        (
            "a",
            [Some(OLD), Some(OLD), None],
            &[("b", "b", 3), ("en", "a", 1)],
            [1, 1],
        ),
        (
            "a",
            [Some(MID), Some(NEW), Some(OLD)],
            &[("a", "a", 1), ("b", "en", 0), ("en", "b", 7)],
            [1, 2],
        ),
        (
            "a",
            [Some(OLD), Some(NEW), Some(MID)],
            &[("a", "a", 1), ("b", "en", 0), ("en", "b", 7)],
            [1, 2],
        ),
        (
            "a",
            [Some(NEW), Some(MID), Some(OLD)],
            &[("a", "en", 0), ("b", "b", 3), ("en", "a", 1)],
            [1, 2],
        ),
        (
            "a",
            [Some(OLD), Some(MID), Some(NEW)],
            &[("a", "a", 1), ("b", "b", 3), ("en", "en", 0)],
            [0, 2],
        ),
    ];
    for (first, saved, after, moved) in cases {
        let what = format!("{first} first, saved {saved:?}");
        let dir = crate::tests::tempdir("rekey-two-into-one");
        for n in 1..=4 {
            let key = if (n <= 2) == (first == "a") { "a" } else { "b" };
            write_archive(&dir.path().join(format!("{key}/Foo/Foo c00{n}.cbz")), 2);
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let roots = ["a", "b"].map(|key| shelved_in(&conn, dir.path(), key, &["Manga"], Some(key)));
        derive::derive(&conn).expect("derives");
        let work = work_of(&conn, "Foo");
        for ((key, slot), at) in [("a", 1), ("b", 3), ("en", 0)].into_iter().zip(saved) {
            if let Some(at) = at {
                place(&conn, work, key, slot);
                saved_at(&conn, key, at);
            }
        }
        let before = table(&conn, "progress");
        let stood_under = |row: &Stored| {
            let save = column(row, "save_id");
            let stood = before.iter().find(|stood| column(stood, "save_id") == save);
            column(stood.expect("a place it had"), "edition").clone()
        };
        let roots = roots.map(|root| keyed(&conn, &root, Some("en")));

        let report = derive::derive(&conn).expect("derives");

        let left = table(&conn, "progress");
        let got: Vec<_> = left
            .iter()
            .map(|row| {
                let under = column(row, "edition").clone();
                (under, stood_under(row), column(row, "slot").clone())
            })
            .collect();
        let want: Vec<_> = after
            .iter()
            .map(|(under, stood, slot)| {
                let text = |key: &str| Value::Text(key.to_owned());
                (text(under), text(stood), Value::Integer(*slot))
            })
            .collect();
        assert_eq!(got, want, "{what}");
        assert_eq!(
            (counts(&report)[1], counts(&report)[3], counts(&report)[5]),
            (2, moved[0], moved[1]),
            "{what}"
        );
        let shown = after.last().map(|(under, _, slot)| (*under, slot + 1));
        let [works, ..] = cards(&conn);
        let opens = works[0]
            .4
            .map(|(page, _)| (works[0].1.as_str(), i64::from(page)));
        assert_eq!(opens, shown, "{what}");
        let stands = shelf(&conn);
        let again = derive::derive(&conn).expect("derives again");
        assert_eq!(
            (shelf(&conn), table(&conn, "progress"), counts(&again)[3]),
            (stands, left, 0),
            "a second derive, {what}"
        );

        for (root, key) in roots.iter().zip(["a", "b"]) {
            keyed(&conn, root, Some(key));
        }
        derive::derive(&conn).expect("derives the undo");
        assert_eq!(table(&conn, "progress"), before, "both keys back, {what}");
    }
}

/// An entry's directories `a` and `b`, of two chapters each, take the key `en`
/// and take their own back, in every order. After each derive the card opens
/// the newer of the reader's two places at its page. In some orders the older
/// place was left on the other directory's key, so the two trade keys as they go
/// back. With both keys back every place and note stands as it began.
#[test]
fn keys_given_and_taken_back_a_directory_at_a_time_end_as_they_began() {
    // Which of the two directories each derive of an order finds keyed anew.
    const IN_TURN: [(&str, &[&[usize]]); 3] = [
        ("together", &[&[0, 1]]),
        ("a, then b", &[&[0], &[1]]),
        ("b, then a", &[&[1], &[0]]),
    ];
    for newer in [0, 1] {
        for (given, giving) in IN_TURN {
            for (back, taking) in IN_TURN {
                let what = format!(
                    "{} the newer, given {given}, back {back}",
                    ["a", "b"][newer]
                );
                let dir = crate::tests::tempdir("rekey-in-turn");
                for (key, chapters) in [("a", [1, 2]), ("b", [3, 4])] {
                    for n in chapters {
                        write_archive(&dir.path().join(format!("{key}/Foo/Foo c00{n}.cbz")), 3);
                    }
                }
                let library = Library::open_in_memory().expect("open");
                let conn = library.conn();
                let mut keys = ["a", "b"];
                let mut roots =
                    keys.map(|key| shelved_in(&conn, dir.path(), key, &["Manga"], Some(key)));
                derive::derive(&conn).expect("derives");
                let work = work_of(&conn, "Foo");
                for (at, (key, slot)) in [("a", 4), ("b", 1)].into_iter().enumerate() {
                    place(&conn, work, key, slot);
                    let month = if at == newer { 12 } else { 11 };
                    saved_at(&conn, key, &format!("2026-{month}-01 00:00:00"));
                }
                a_note(&conn, work, "b", 2);
                let stored = |conn: &Connection| (table(conn, "progress"), table(conn, "note"));
                let before = stored(&conn);

                let give = giving.iter().map(|now| (*now, ["en", "en"]));
                let take = taking.iter().map(|now| (*now, ["a", "b"]));
                for (now, to) in give.chain(take) {
                    for &at in now {
                        keys[at] = to[at];
                        roots[at] = keyed(&conn, &roots[at], Some(to[at]));
                    }
                    derive::derive(&conn).expect("derives");

                    // `b`'s chapters come after `a`'s six pages under one key.
                    let page = match (newer, keys[0] == keys[1]) {
                        (0, _) => 5,
                        (_, true) => 8,
                        (_, false) => 2,
                    };
                    assert_eq!(
                        opens_at(&conn),
                        (keys[newer].to_owned(), Some(page)),
                        "{what}, now {keys:?}"
                    );
                }
                assert_eq!(stored(&conn), before, "{what}");
            }
        }
    }
}

/// A place on a key that goes can name a page of another edition's file, and
/// goes there where that edition shows the file, a copy shown as an edition of its
/// own too. Where the file is a spare, the place waits.
#[test]
fn a_place_goes_to_the_edition_that_shows_its_file_and_waits_for_a_spare() {
    for (file, apart, ends) in [
        ("Foo v01.cbz", false, "en"),
        ("Foo v01b.cbz", false, "ja"),
        ("Foo v01.cbz", true, "en"),
        ("Foo v01b.cbz", true, "en-2"),
    ] {
        let what = format!("{file}, copies apart {apart}");
        let dir = crate::tests::tempdir("rekey-beside-copies");
        write_archive(&dir.path().join("one/Foo/Foo v01.cbz"), 8);
        write_archive(&dir.path().join("two/Foo/Foo v01.cbz"), 5);
        write_archive(&dir.path().join("two/Foo/Foo v01b.cbz"), 4);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let one = shelved_in(&conn, dir.path(), "one", &["Manga"], Some("ja"));
        shelved_in(&conn, dir.path(), "two", &["Manga"], Some("en"));
        crate::libraries::set_each_copy_an_edition(&conn, one.libraries[0], apart)
            .expect("switches the library");
        derive::derive(&conn).expect("derives");
        let work = first_work(&conn);
        let copy = if apart { " en-2[Foo v01b.cbz]" } else { "" };
        let shown = |key: &str| {
            let [shown] = <[String; 1]>::try_from(shelf(&conn)).expect("one work");
            let editions = format!(": en[Foo v01.cbz]{copy} {key}[Foo v01.cbz]");
            assert!(shown.ends_with(&editions), "{what}: {shown}");
        };
        shown("ja");
        place(&conn, work, "ja", 2);
        let named = conn.execute(
            "UPDATE progress SET at_page = 1, at_sha256 =
               (SELECT sha256 FROM (SELECT sha256, path FROM member
                                    UNION ALL SELECT sha256, path FROM spare)
                 WHERE path LIKE '%two/Foo/' || ?1)",
            [file],
        );
        assert_eq!(named, Ok(1), "{what}: the fixture");
        keyed(&conn, &one, Some("ko"));

        let report = derive::derive(&conn).expect("derives the key");

        shown("ko");
        let on: String = conn
            .query_row("SELECT edition FROM progress", [], |r| r.get(0))
            .expect("one place");
        let moved = usize::from(ends != "ja");
        assert_eq!(
            (on.as_str(), counts(&report)[3], counts(&report)[5]),
            (ends, moved, 1 - moved),
            "{what}"
        );
    }
}

pub(super) fn hand_labelled(conn: &Connection, work: i64, key: &str, label: &str) {
    let mut doc = crate::librarydoc::of(conn, work).expect("projects");
    doc.editions.insert(
        key.to_owned(),
        crate::librarydoc::EditionMeta {
            label: Some(label.to_owned()),
            ..Default::default()
        },
    );
    crate::librarydoc::apply(conn, work, &doc).expect("applies");
    crate::hand::save(conn, work).expect("saves");
}

fn labels(conn: &Connection) -> Vec<(String, String, Option<String>)> {
    conn.prepare("SELECT key, label, label_hand FROM edition ORDER BY work_id, key")
        .and_then(|mut q| {
            q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("labels")
}

/// An edition a person labelled stands with its label, whichever key its files
/// go to, and the document naming it is left as it is.
#[test]
fn an_edition_a_person_labelled_stands() {
    let (_dir, library, root) = two_volumes("rekey-label");
    let conn = library.conn();
    let work = first_work(&conn);
    scan::update_root(
        &conn,
        root.id,
        &scan::RootPatch {
            keeps_documents: Some(true),
            ..Default::default()
        },
    )
    .expect("keeps documents");
    hand_labelled(&conn, work, "raw", "Kanzenban");
    let at = crate::hand::path_for(&conn, work)
        .expect("resolves")
        .expect("an address");
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (labels(&conn), counts(&report)),
        (
            vec![
                ("en".to_owned(), "en".to_owned(), None),
                (
                    "raw".to_owned(),
                    "Kanzenban".to_owned(),
                    Some("Kanzenban".to_owned())
                ),
                ("en".to_owned(), "en".to_owned(), None)
            ],
            [1, 1, 0, 0, 0, 0, 0, 0, 0],
        )
    );
    let doc = crate::librarydoc::LibraryDoc::from_json(
        &std::fs::read_to_string(at).expect("the document"),
    )
    .expect("parses");
    assert_eq!(doc.editions.keys().collect::<Vec<_>>(), ["raw"]);
}

/// v01's file is renamed as its directory is keyed: its old path is gone and
/// no key holds it, so nothing says a key change moved it and `raw` stands.
#[test]
fn an_edition_whose_every_file_is_gone_stands() {
    let (dir, library, root) = two_volumes("rekey-renamed");
    let conn = library.conn();
    std::fs::rename(
        dir.path().join("Foo/Foo v01.cbz"),
        dir.path().join("Foo/Foo - v01.cbz"),
    )
    .expect("renames");
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), counts(&report)),
        (
            vec![
                "Foo v1 raw: en[Foo - v01.cbz] raw[Foo v01.cbz]".to_owned(),
                "Foo v2 en: en[Foo v02.cbz]".to_owned()
            ],
            [1, 1, 0, 0, 0, 0, 0, 0, 0],
        )
    );
}

/// A chapter deleted as its directory is keyed keeps no edition standing: the
/// chapters left show once, a note on one of them follows, and a place on the
/// deleted one waits.
#[test]
fn a_chapter_edition_with_a_file_gone_from_disk_is_retired_and_a_place_on_it_waits() {
    let dir = crate::tests::tempdir("rekey-chapter-gone");
    for n in 1..=3 {
        write_archive(&dir.path().join(format!("Foo/Foo c00{n}.cbz")), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = first_work(&conn);
    place(&conn, work, "raw", 3);
    a_note(&conn, work, "raw", 4);
    std::fs::remove_file(dir.path().join("Foo/Foo c002.cbz")).expect("c002 goes");
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            shelf(&conn),
            rows(&conn, work),
            counts(&report)[..6].to_vec()
        ),
        (
            vec!["Foo v- en: en[Foo c001.cbz, Foo c003.cbz]".to_owned()],
            (
                vec![("raw".to_owned(), 3)],
                vec![("en".to_owned(), 2, false)]
            ),
            vec![0, 1, 0, 0, 1, 1]
        )
    );
}

/// Loose chapters keyed after their first scan: the chapter entry holds them
/// once, under the new key, with the reader's place.
#[test]
fn a_chapter_entry_keyed_after_its_first_scan_shows_each_file_once() {
    let dir = crate::tests::tempdir("rekey-chapters");
    for n in 1..=3 {
        write_archive(&dir.path().join(format!("Foo/Foo c00{n}.cbz")), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = first_work(&conn);
    place(&conn, work, "raw", 3);
    keyed(&conn, &root, Some("en-ch"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), rows(&conn, work).0, counts(&report)),
        (
            vec!["Foo v- en-ch: en-ch[Foo c001.cbz, Foo c002.cbz, Foo c003.cbz]".to_owned()],
            vec![("en-ch".to_owned(), 3)],
            [0, 1, 0, 1, 0, 0, 0, 0, 0],
        )
    );
}

/// `Foo c001` to `c003` (2 pages each) and `others`, derived under no key and
/// read by `read`, then `c002` given to Bar by a rule and the directory keyed
/// `en`.
fn parted_chapters(
    label: &str,
    others: &[&str],
    read: impl FnOnce(&Connection),
) -> (crate::tests::TempDir, Library) {
    let dir = crate::tests::tempdir(label);
    let foo = ["Foo/Foo c001", "Foo/Foo c002", "Foo/Foo c003"];
    for name in foo.iter().chain(others) {
        write_archive(&dir.path().join(format!("{name}.cbz")), 2);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        derive::derive(&conn).expect("derives");
        read(&conn);
        series_rule(&conn, 99, "c002", "Bar");
        keyed(&conn, &root, Some("en"));
    }
    (dir, library)
}

/// The id of series `name`'s one work.
pub(super) fn work_of(conn: &Connection, name: &str) -> i64 {
    conn.query_row(
        "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id WHERE s.sort_title = ?1",
        [name],
        |r| r.get(0),
    )
    .expect("the series' work")
}

/// A chapter edition's files can go under a new key to its own entry and to
/// another series': it goes, and each row follows its page to the work that
/// holds it.
#[test]
fn a_chapter_edition_whose_files_went_to_two_works_under_a_new_key_is_retired() {
    let (_dir, library) = parted_chapters("rekey-chapters-parted", &[], |conn| {
        let foo = work_of(conn, "Foo");
        place(conn, foo, "raw", 3);
        a_note(conn, foo, "raw", 0);
    });
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            shelf(&conn),
            rows(&conn, work_of(&conn, "Bar")),
            rows(&conn, work_of(&conn, "Foo")),
            counts(&report)[..6].to_vec()
        ),
        (
            vec![
                "Bar v- en: en[Foo c002.cbz]".to_owned(),
                "Foo v- en: en[Foo c001.cbz, Foo c003.cbz]".to_owned(),
            ],
            (vec![("en".to_owned(), 1)], vec![]),
            (vec![], vec![("en".to_owned(), 0, false)]),
            vec![0, 1, 0, 1, 1, 0]
        )
    );
}

/// Each row on such an edition is counted once, moved or waiting: the note on
/// `c002` follows it to Bar, the place there waits for the one its reader
/// holds on Bar, and another reader's place, which names no page, waits too.
#[test]
fn a_row_on_a_chapter_edition_parted_between_works_is_counted_once() {
    let (_dir, library) =
        parted_chapters("rekey-chapters-parted-rows", &["Bar/Bar c009"], |conn| {
            let foo = work_of(conn, "Foo");
            place(conn, foo, "raw", 3);
            a_note(conn, foo, "raw", 2);
            conn.execute_batch(&format!(
                "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user');
                 INSERT INTO progress (user_id, work_id, edition, slot, updated)
                 VALUES (1, {}, 'en', 0, '2026-12-01 00:00:00'),
                        (2, {foo}, 'raw', 5, '2026-12-01 00:00:00')",
                work_of(conn, "Bar")
            ))
            .expect("a place on Bar, and one naming no page");
        });
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            shelf(&conn),
            every_row(&conn),
            counts(&report)[..6].to_vec()
        ),
        (
            vec![
                "Bar v- en: en[Foo c002.cbz, Bar c009.cbz]".to_owned(),
                "Foo v- en: en[Foo c001.cbz, Foo c003.cbz]".to_owned(),
            ],
            ["Bar v- en 0", "Foo v- raw 3", "Foo v- raw 5", "Bar v- en 0"]
                .map(str::to_owned)
                .to_vec(),
            vec![0, 2, 0, 0, 1, 2]
        )
    );
}

/// Chapters given to other series under the key they had, and a later copy of
/// c001 in Baz's directory, which sorts first: Foo's c001 stays the file shown
/// and Baz's copy its spare, so c001's place lands on Bar. With Foo's entry
/// keeping a chapter under another key, and with none left on it.
#[test]
fn a_place_follows_its_own_chapter_and_not_another_series_copy_of_it() {
    let cases = [
        (
            "Bar",
            Some("Foo/Foo c003"),
            [
                "Bar v- raw: raw[Foo c001.cbz, Foo c002.cbz, Bar c009.cbz]",
                "Baz v- raw: raw[Baz c009.cbz]",
                "Foo v- en: en[Foo c003.cbz]",
                "Qux v- raw: raw[Qux c009.cbz]",
            ],
        ),
        (
            "Qux",
            None,
            [
                "Bar v- raw: raw[Foo c001.cbz, Bar c009.cbz]",
                "Baz v- raw: raw[Baz c009.cbz]",
                "Foo v- raw:",
                "Qux v- raw: raw[Foo c002.cbz, Qux c009.cbz]",
            ],
        ),
    ];
    for (c002_to, kept, want) in cases {
        let dir = crate::tests::tempdir("rekey-same-bytes");
        let at = |name: &str| dir.path().join(format!("{name}.cbz"));
        let mut names = vec!["Foo/Foo c001", "Foo/Foo c002"];
        names.extend(["Bar/Bar c009", "Baz/Baz c009", "Qux/Qux c009"]);
        names.extend(kept);
        for name in names {
            write_archive(&at(name), 2);
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        rule(&conn, 97, "Foo c003", "en");
        derive::derive(&conn).expect("derives");
        place(&conn, work_of(&conn, "Foo"), "raw", 1);
        std::fs::copy(at("Foo/Foo c001"), at("Baz/Baz c001")).expect("the same bytes");
        scan::scan_root(&conn, &root).expect("scans the copy");
        for (ordinal, pattern, series) in [(98, "Foo c001", "Bar"), (99, "Foo c002", c002_to)] {
            series_rule(&conn, ordinal, pattern, series);
        }

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            (
                shelf(&conn),
                scalar(
                    &conn,
                    "SELECT count(*) FROM spare WHERE path LIKE '%/Baz c001.cbz'"
                ),
                every_row(&conn),
                counts(&report)[..6].to_vec()
            ),
            (
                want.map(str::to_owned).to_vec(),
                1,
                vec!["Bar v- raw 1".to_owned()],
                vec![0, 1, 0, 1, 0, 0]
            ),
            "c002 to {c002_to}"
        );
    }
}

/// An entry whose every chapter joined a longer entry under a new key folds
/// into it, but not while a place naming no page stands past its end, where
/// the longer entry has another page: the entry then keeps its edition rather
/// than stand with none.
#[test]
fn a_chapter_entry_a_fold_refuses_keeps_its_edition() {
    let dir = crate::tests::tempdir("rekey-chapters-refused");
    for name in ["Foo/Foo c001", "Foo/Foo c002", "Bar/Bar c003"] {
        write_archive(&dir.path().join(format!("{name}.cbz")), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 4, '2026-12-01 00:00:00')",
        [work_of(&conn, "Foo")],
    )
    .expect("a place past the end, naming no page");
    series_rule(&conn, 99, "^Foo/", "Bar");
    keyed(&conn, &root, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (shelf(&conn), report.unfolded_works),
        (
            vec![
                "Bar v- en: en[Foo c001.cbz, Foo c002.cbz, Bar c003.cbz]".to_owned(),
                "Foo v- raw: raw[Foo c001.cbz, Foo c002.cbz]".to_owned(),
            ],
            1
        ),
        "{:?}",
        report.unfoldable
    );
}

/// An entry whose chapter joins a volume under a new key does not fold into it
/// where its reader has a place under that key there too: the entry's work
/// stays for its own place, but not its edition, which would show the chapter
/// on both works.
#[test]
fn a_chapter_entry_kept_for_its_readers_second_place_loses_its_edition() {
    let dir = crate::tests::tempdir("rekey-entry-two-places");
    write_archive(&dir.path().join("volumes/Foo/Foo - v18.cbz"), 4);
    write_archive(&dir.path().join("chapters/Foo/Foo - v18 c171.cbz"), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, dir.path(), "volumes", &["Manga"], None);
    let chapters = shelved_in(&conn, dir.path(), "chapters", &["Manga"], None);
    derive::derive(&conn).expect("derives");
    let entry = scalar(&conn, "SELECT id FROM work WHERE chapter_entry = 1");
    let volume = scalar(&conn, "SELECT id FROM work WHERE volume = 18");
    place(&conn, entry, "raw", 1);
    place(&conn, volume, "en", 2);
    matching_off(&conn, "Manga");
    keyed(&conn, &chapters, Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            shelf(&conn),
            every_row(&conn),
            report.unfolded_works,
            counts(&report)[..6].to_vec()
        ),
        (
            vec![
                "Foo v- raw:".to_owned(),
                "Foo v18 raw: en[Foo - v18 c171.cbz] raw[Foo - v18.cbz]".to_owned(),
            ],
            vec!["Foo v- raw 1".to_owned(), "Foo v18 en 2".to_owned()],
            1,
            vec![0, 1, 0, 0, 0, 1]
        )
    );
}

/// A place naming no page stays under the old key, counted once by the derive
/// that retires the edition, a volume's and a chapter's alike.
#[test]
fn a_place_naming_no_page_waits_and_is_counted_once() {
    for (label, name) in [("volume", "Foo v01.cbz"), ("chapter", "Foo c001.cbz")] {
        let dir = crate::tests::tempdir(&format!("rekey-no-page-{label}"));
        write_archive(&dir.path().join("Foo").join(name), 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        derive::derive(&conn).expect("derives");
        let work = first_work(&conn);
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             VALUES (1, ?1, 'raw', 2, '2026-12-01 00:00:00')",
            [work],
        )
        .expect("a place naming no page");
        keyed(&conn, &root, Some("en"));

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            (rows(&conn, work).0, counts(&report)),
            (vec![("raw".to_owned(), 2)], [0, 1, 0, 0, 0, 1, 0, 0, 0]),
            "{label}"
        );
    }
}

/// A volume's edition can hold a chapter as a copy aside, whose readers' rows
/// [`super::reading::follow_chapters`] weighs after the retirement: a place
/// that waits there is counted once, whether it stood there or a newer one
/// put it there, one that follows the chapter to another series counts as
/// moved alone, and the volume's own rows are counted here.
#[test]
fn a_place_on_a_chapter_aside_is_counted_once_as_its_volumes_edition_is_retired() {
    let cases = [
        "held",
        "held, and a volume's place",
        "an older one held",
        "chapter elsewhere",
    ];
    let got = cases.map(|case| {
        let (_tree, library) = super::beside_its_volume("rekey-chapter-aside");
        let conn = library.conn();
        derive::derive(&conn).expect("files the chapter aside");
        let placed = conn
            .execute(
                "INSERT INTO progress
                   (user_id, work_id, edition, slot, updated, at_sha256, at_nth, at_page)
                 SELECT 1, e.work_id, e.key, 1, '2026-12-02 00:00:00', s.sha256, 0, 1
                   FROM spare s JOIN edition e ON e.id = s.edition_id
                  WHERE s.copy_chapter = 1 AND e.key = 'raw'",
                [],
            )
            .expect("a place on the chapter");
        assert_eq!(placed, 1, "{case}: the fixture");
        if case == "chapter elsewhere" {
            rule(&conn, 98, "S v01", "en");
            conn.execute(
                "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
                 VALUES (99, 'regex', 'c001', 'path', 'Other')",
                [],
            )
            .expect("a rule setting a series");
        } else {
            let at = if case == "an older one held" {
                "2026-12-01 00:00:00"
            } else {
                "2026-12-03 00:00:00"
            };
            conn.execute(
                "INSERT INTO progress (user_id, work_id, edition, slot, updated)
                 SELECT 1, work_id, 'en', 0, ?1 FROM progress",
                [at],
            )
            .expect("a place under en");
            rule(&conn, 98, "S/", "en");
        }
        if case == "held, and a volume's place" {
            conn.execute_batch(
                "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user');
                 INSERT INTO progress (user_id, work_id, edition, slot, updated)
                 SELECT 2, work_id, 'raw', 2, '2026-12-01 00:00:00'
                   FROM progress WHERE edition = 'raw'",
            )
            .expect("another reader's place naming no page");
        }

        let report = derive::derive(&conn).expect("derives");

        let held: String = conn
            .query_row(
                "SELECT group_concat(held, ', ') FROM
                   (SELECT s.sort_title || ' ' || p.edition AS held FROM progress p
                      JOIN work w ON w.id = p.work_id JOIN series s ON s.id = w.series_id
                     ORDER BY p.edition, p.user_id)",
                [],
                |r| r.get(0),
            )
            .expect("the places");
        (case, held, counts(&report))
    });
    assert_eq!(
        got,
        [
            (
                cases[0],
                "S en, S raw".to_owned(),
                [0, 1, 0, 0, 0, 1, 0, 0, 0]
            ),
            (
                cases[1],
                "S en, S raw, S raw".to_owned(),
                [0, 1, 0, 0, 0, 2, 0, 0, 0]
            ),
            (
                cases[2],
                "S en, S raw".to_owned(),
                [0, 1, 0, 1, 0, 1, 0, 0, 0]
            ),
            (
                cases[3],
                "Other raw".to_owned(),
                [0, 1, 0, 1, 0, 0, 0, 0, 0]
            ),
        ]
    );
}

/// A language the directory gave the old edition is the new one's too, so the
/// retirement takes nothing a person set and counts nothing discarded.
#[test]
fn a_retired_editions_derived_values_are_not_counted_discarded() {
    let (_dir, library, root) = two_volumes("rekey-language");
    let conn = library.conn();
    scan::update_root(
        &conn,
        root.id,
        &scan::RootPatch {
            default_language: Some(Some("ja".to_owned())),
            ..Default::default()
        },
    )
    .expect("a language for the directory");
    derive::derive(&conn).expect("derives the language");
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM edition WHERE language = 'ja'"),
        2,
        "the fixture"
    );
    keyed(&conn, &root, Some("ja"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM edition WHERE language = 'ja'"),
            counts(&report)
        ),
        (2, [0, 2, 0, 0, 0, 0, 0, 0, 0])
    );
}

/// An edition holding anything a person or a detector set by hand stands,
/// and goes once that is gone: each case is the statements that set it on
/// `raw` (edition `{e}` of work `{w}`) and those that take it back. `raw` is
/// its work's hub, but for the book pin, which no hub can be given: there it
/// stands beside the hub `ja`.
#[test]
fn an_edition_holding_hand_work_stands_until_it_is_gone() {
    const PINNED: &str = "a book pin";
    let cases = [
        (
            "a label",
            "UPDATE edition SET label_hand = 'Kanzenban', label = 'Kanzenban' WHERE id = {e}",
            "UPDATE edition SET label_hand = NULL, label = 'raw' WHERE id = {e}",
        ),
        (
            "a language",
            "UPDATE edition SET language_hand = 'ja' WHERE id = {e}",
            "UPDATE edition SET language_hand = NULL WHERE id = {e}",
        ),
        (
            "a kind",
            "UPDATE edition SET kind_hand = 'raw' WHERE id = {e}",
            "UPDATE edition SET kind_hand = NULL WHERE id = {e}",
        ),
        (
            "a cover",
            "UPDATE edition SET custom_cover_sha256 = 'aa' WHERE id = {e}",
            "UPDATE edition SET custom_cover_sha256 = NULL WHERE id = {e}",
        ),
        (
            "a credit",
            "INSERT INTO person (id, name) VALUES (9, 'Someone');
             INSERT INTO credit (person_id, role, edition_id) VALUES (9, 'author', {e})",
            "DELETE FROM credit",
        ),
        (
            "a credit page",
            "INSERT INTO page_flag (edition_id, kind, page) VALUES ({e}, 'credit', 1)",
            "DELETE FROM page_flag",
        ),
        (
            "a chapter number",
            "UPDATE member SET chapter_declared = 4, chapter_source = 'hand'
              WHERE edition_id = {e}",
            "UPDATE member SET chapter_declared = NULL, chapter_source = NULL",
        ),
        (
            "ground truth",
            "INSERT INTO truth_page (work_id, edition, page) VALUES ({w}, 'raw', 1)",
            "DELETE FROM truth_page",
        ),
        (
            PINNED,
            "INSERT INTO book_pin (work_id, edition, hub_block, block)
             VALUES ({w}, 'raw', 1, 1)",
            "DELETE FROM book_pin",
        ),
        (
            "an alignment by hand",
            "INSERT INTO alignment (work_id, from_key, to_key, by)
             VALUES ({w}, 'fr', 'raw', 'hand')",
            "DELETE FROM alignment",
        ),
        (
            "a solver's alignment with a run by hand",
            "INSERT INTO alignment (id, work_id, from_key, to_key, by)
             VALUES (9, {w}, 'raw', 'fr', 'solver');
             INSERT INTO run (alignment_id, ordinal, a_start_page, a_end_page, by)
             VALUES (9, 0, 0, 1, 'hand')",
            "DELETE FROM run",
        ),
    ];
    let mut read = Vec::new();
    for (index, (what, set, unset)) in cases.into_iter().enumerate() {
        let dir = crate::tests::tempdir(&format!("rekey-hand-{index}"));
        write_archive(&dir.path().join("raw/Foo/Foo v01.cbz"), 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        if what == PINNED {
            write_archive(&dir.path().join("ja/Foo/Foo v01.cbz"), 4);
            shelved_in(&conn, dir.path(), "ja", &["Manga"], Some("ja"));
            derive::derive(&conn).expect("derives the hub");
        }
        let root = shelved_in(&conn, dir.path(), "raw", &["Manga"], None);
        derive::derive(&conn).expect("derives");
        let work = first_work(&conn);
        let edition: i64 = scalar(&conn, "SELECT id FROM edition WHERE key = 'raw'");
        let on = |sql: &str| {
            sql.replace("{e}", &edition.to_string())
                .replace("{w}", &work.to_string())
        };
        conn.execute_batch(&on(set)).expect(what);
        keyed(&conn, &root, Some("en"));
        let held = derive::derive(&conn).expect("derives");
        let stood = shelf(&conn);
        conn.execute_batch(&on(unset)).expect(what);
        let gone = derive::derive(&conn).expect("derives");
        read.push((
            what,
            stood,
            counts(&held)[..3].to_vec(),
            shelf(&conn),
            counts(&gone)[..3].to_vec(),
        ));
    }
    for (what, stood, held, left, gone) in read {
        let (both, one) = if what == PINNED {
            (
                "Foo v1 ja: en[Foo v01.cbz] ja[Foo v01.cbz] raw[Foo v01.cbz]",
                "Foo v1 ja: en[Foo v01.cbz] ja[Foo v01.cbz]",
            )
        } else {
            (
                "Foo v1 raw: en[Foo v01.cbz] raw[Foo v01.cbz]",
                "Foo v1 en: en[Foo v01.cbz]",
            )
        };
        assert_eq!(
            (stood, held, left, gone),
            (
                vec![both.to_owned()],
                vec![1, 0, 0],
                vec![one.to_owned()],
                vec![0, 1, 0]
            ),
            "{what}"
        );
    }
}

/// The edition reader 1's card of the one series' first work opens.
fn opens(conn: &Connection) -> String {
    cards(conn)[0][0].1.clone()
}

/// A pin counts the blocks of its work's hub, and a reader with no place opens
/// the hub. So as the hub's directory takes a key, before or after the other
/// editions' in order, the hub is the edition holding its file, and `raw`
/// again once the key is taken back.
#[test]
fn a_hub_stays_with_its_file_as_its_directory_takes_a_key_and_gives_it_back() {
    let both: &[&str] = &["en", "fr"];
    for (pinned, key) in [(both, "ja"), (&["en"], "ja"), (&["en"], "aa")] {
        let what = format!("{pinned:?} pinned, the hub keyed {key}");
        let dir = crate::tests::tempdir("rekey-hub");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        a_book(dir.path(), "hub/Foo/Foo v01.epub", None);
        let root = shelved_in(&conn, dir.path(), "hub", &["Books"], None);
        derive::derive(&conn).expect("derives the hub");
        for other in pinned {
            a_book(dir.path(), &format!("{other}/Foo/Foo v01.epub"), None);
            shelved_in(&conn, dir.path(), other, &["Books"], Some(other));
        }
        derive::derive(&conn).expect("derives the others");
        let work = first_work(&conn);
        for (block, edition) in (7..).zip(pinned) {
            let pin = Pin {
                edition: (*edition).to_owned(),
                hub_block: 5,
                block,
            };
            book_pins::pin(&conn, work, &pin).expect("pins");
        }
        let read = || {
            let hashed: String = conn
                .query_row("SELECT content_key FROM work", [], |r| r.get(0))
                .expect("one work");
            let pins = book_pins::pins(&conn, work).expect("the pins");
            (hashed, pins)
        };
        let held = |hub: &str| {
            let mut keys = [pinned, &[hub]].concat();
            keys.sort_unstable();
            let editions: Vec<String> = keys
                .iter()
                .map(|key| format!(" {key}[Foo v01.epub]"))
                .collect();
            vec![format!("Foo v1 {hub}:{}", editions.concat())]
        };
        let before = read();
        assert_eq!(shelf(&conn), held("raw"), "the fixture: {what}");
        assert_eq!(opens(&conn), "raw", "the fixture: {what}");
        let root = keyed(&conn, &root, Some(key));

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(shelf(&conn), held(key), "{what}");
        assert_eq!(counts(&report), [0, 1, 0, 0, 0, 0, 0, 0, 0], "{what}");
        assert_eq!(
            (read(), opens(&conn)),
            (before.clone(), key.to_owned()),
            "{what}"
        );
        let again = derive::derive(&conn).expect("derives again");
        assert_eq!(
            (shelf(&conn), read(), counts(&again)),
            (held(key), before.clone(), [0; 9]),
            "a second derive, {what}"
        );

        keyed(&conn, &root, None);
        derive::derive(&conn).expect("derives the undo");
        assert_eq!(
            (shelf(&conn), read(), opens(&conn)),
            (held("raw"), before, "raw".to_owned()),
            "the key taken back, {what}"
        );
    }
}

/// A hub whose files part between several keys gives its place to the one
/// holding most of them, or the first file of two holding as many, though
/// another key comes first in order. While its work holds a pin it stands: no
/// one edition holds the blocks the pin counts.
#[test]
fn a_hub_whose_files_part_goes_to_the_key_of_most_or_stands_while_its_work_is_pinned() {
    let cases = [
        (
            ["en", "fr", "fr"],
            "en[Foo v01 part1.cbz] fr[Foo v01 part2.cbz, Foo v01 part3.cbz]",
        ),
        (
            ["fr", "en", "en-2nd"],
            "en[Foo v01 part2.cbz] en-2nd[Foo v01 part3.cbz] fr[Foo v01 part1.cbz]",
        ),
    ];
    for (keys, parted) in cases {
        for pinned in [false, true] {
            let what = format!("{keys:?}, pinned {pinned}");
            let dir = crate::tests::tempdir("rekey-hub-parts");
            for (part, pages) in [(1, 2), (2, 3), (3, 4)] {
                write_archive(
                    &dir.path().join(format!("hub/Foo/Foo v01 part{part}.cbz")),
                    pages,
                );
            }
            let library = Library::open_in_memory().expect("open");
            let conn = library.conn();
            shelved_in(&conn, dir.path(), "hub", &["Manga"], None);
            derive::derive(&conn).expect("derives the hub");
            write_archive(&dir.path().join("ja/Foo/Foo v01.cbz"), 6);
            shelved_in(&conn, dir.path(), "ja", &["Manga"], Some("ja"));
            derive::derive(&conn).expect("derives the other");
            let work = first_work(&conn);
            let hub = "raw[Foo v01 part1.cbz, Foo v01 part2.cbz, Foo v01 part3.cbz]";
            let before = vec![format!("Foo v1 raw: ja[Foo v01.cbz] {hub}")];
            assert_eq!(shelf(&conn), before, "the fixture");
            let pin = Pin {
                edition: "ja".to_owned(),
                hub_block: 1,
                block: 2,
            };
            if pinned {
                book_pins::pin(&conn, work, &pin).expect("pins");
            }
            for (part, key) in (1..).zip(keys) {
                rule(&conn, 90 + part, &format!("part{part}"), key);
            }

            let report = derive::derive(&conn).expect("derives");

            let gone = vec![format!("Foo v1 fr: {parted} ja[Foo v01.cbz]")];
            let stands = vec![format!("Foo v1 raw: {parted} ja[Foo v01.cbz] {hub}")];
            let (want, kept) = if pinned {
                (&stands, [1, 0, 0])
            } else {
                (&gone, [0, 1, 0])
            };
            assert_eq!(
                (&shelf(&conn), &counts(&report)[..3]),
                (want, &kept[..]),
                "{what}"
            );
            let again = derive::derive(&conn).expect("derives again");
            assert_eq!(
                (&shelf(&conn), counts(&again)),
                (want, [kept[0], 0, 0, 0, 0, 0, 0, 0, 0]),
                "a second derive, {what}"
            );
            if pinned {
                let pins = book_pins::pins(&conn, work).expect("the pins");
                assert_eq!(
                    (pins, opens(&conn)),
                    (vec![pin], "raw".to_owned()),
                    "{what}"
                );
                book_pins::unpin(&conn, work, "ja", 1).expect("unpins");
                derive::derive(&conn).expect("derives with no pin");
                assert_eq!(shelf(&conn), gone, "unpinned, {what}");
            }

            conn.execute("DELETE FROM rule WHERE ordinal > 90", [])
                .expect("the keys taken back");
            derive::derive(&conn).expect("derives the undo");
            assert_eq!(shelf(&conn), before, "the keys taken back, {what}");
        }
    }
}

/// A hub whose directory takes the key another edition of its work has shares
/// that key with the edition's own file. Where the key shows the hub's file, a
/// pin would count the other's blocks once the key is taken back, so the hub
/// stands while its work holds a pin and goes with none. Where it shows the
/// other, the hub's file is a spare, and the hub goes though pinned.
#[test]
fn a_hub_given_a_key_that_holds_another_file_stands_while_its_work_is_pinned() {
    for (shown, pinned) in [(true, true), (true, false), (false, true)] {
        let what = format!("the hub's file shown {shown}, pinned {pinned}");
        let dir = crate::tests::tempdir("rekey-hub-shared");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        // Of two copies the one of more pages is shown.
        let book = |at: &str, pages: usize| {
            let paragraphs: Vec<String> = (0..pages).map(|page| format!("{at} {page}")).collect();
            let paragraphs: Vec<&str> = paragraphs.iter().map(String::as_str).collect();
            let foo = dir.path().join(at).join("Foo");
            std::fs::create_dir_all(&foo).expect("mkdir");
            let _ = taiyaku_read::test_support::epub(&foo, "Foo v01.epub", &paragraphs);
        };
        book("hub", if shown { 12 } else { 8 });
        let root = shelved_in(&conn, dir.path(), "hub", &["Books"], None);
        derive::derive(&conn).expect("derives the hub");
        let mut pins = Vec::new();
        for (other, block) in [("en", 7), ("fr", 8)] {
            book(other, 10);
            shelved_in(&conn, dir.path(), other, &["Books"], Some(other));
            pins.push(Pin {
                edition: other.to_owned(),
                hub_block: 5,
                block,
            });
        }
        derive::derive(&conn).expect("derives the others");
        let work = first_work(&conn);
        if !pinned {
            pins.clear();
        }
        for pin in &pins {
            book_pins::pin(&conn, work, pin).expect("pins");
        }
        // Each edition with the directory of the file it shows.
        let shows = || -> Vec<String> {
            let hub: String = conn
                .query_row("SELECT hub FROM work", [], |r| r.get(0))
                .expect("one work");
            let held: Vec<(String, String)> = conn
                .prepare(
                    "SELECT e.key, m.path FROM edition e JOIN member m ON m.edition_id = e.id
                      ORDER BY e.key",
                )
                .and_then(|mut q| q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect())
                .expect("the editions");
            let held = held.into_iter().map(|(key, path)| {
                let shown = Path::new(&path)
                    .strip_prefix(dir.path())
                    .expect("a file here");
                let from = shown
                    .iter()
                    .next()
                    .expect("its directory")
                    .to_string_lossy();
                format!("{key}<{from}")
            });
            std::iter::once(hub).chain(held).collect()
        };
        let before = ["raw", "en<en", "fr<fr", "raw<hub"];
        assert_eq!(shows(), before, "the fixture: {what}");
        let root = keyed(&conn, &root, Some("en"));

        let report = derive::derive(&conn).expect("derives");

        let stands = shown && pinned;
        let keyed_shelf: &[&str] = match (stands, shown) {
            (true, _) => &["raw", "en<hub", "fr<fr", "raw<hub"],
            (false, true) => &["en", "en<hub", "fr<fr"],
            (false, false) => &["en", "en<en", "fr<fr"],
        };
        let (kept, retired) = (usize::from(stands), usize::from(!stands));
        assert_eq!(
            (shows(), &counts(&report)[..3]),
            (
                keyed_shelf.iter().map(|&at| at.to_owned()).collect(),
                &[kept, retired, 0][..]
            ),
            "{what}"
        );
        let again = derive::derive(&conn).expect("derives again");
        assert_eq!(
            (shows(), counts(&again)),
            (
                keyed_shelf.iter().map(|&at| at.to_owned()).collect(),
                [kept, 0, 0, 0, 0, 0, 0, 0, 0]
            ),
            "a second derive, {what}"
        );

        keyed(&conn, &root, None);
        derive::derive(&conn).expect("derives the undo");
        let hub = if stands { "raw" } else { "en" };
        assert_eq!(
            shows(),
            [&[hub][..], &before[1..]].concat(),
            "the key taken back, {what}"
        );
        assert_eq!(
            book_pins::pins(&conn, work).expect("the pins"),
            pins,
            "{what}"
        );
    }
}

/// What a pinned hub's new key holds beside its file is another file only by
/// other bytes at another path: another part of the volume is one, a copy of
/// the hub's file is none, nor is what replaced it at its path.
#[test]
fn a_pinned_hub_goes_where_its_new_key_holds_only_its_file_or_what_replaced_it() {
    enum Beside {
        Part,
        Copy,
        Replaced,
    }
    for (beside, name, stands) in [
        (Beside::Part, "Foo v01 part1.cbz", true),
        (Beside::Copy, "Foo v01.cbz", false),
        (Beside::Replaced, "Foo v01.cbz", false),
    ] {
        let dir = crate::tests::tempdir("rekey-hub-beside");
        let file = dir.path().join("hub/Foo").join(name);
        write_archive(&file, 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        // Added first, so of two copies of a file the one here is the member.
        let en = dir.path().join("en/Foo");
        std::fs::create_dir_all(&en).expect("mkdir");
        let en_root = shelved_in(&conn, dir.path(), "en", &["Manga"], Some("en"));
        let root = shelved_in(&conn, dir.path(), "hub", &["Manga"], None);
        derive::derive(&conn).expect("derives the hub");
        match beside {
            Beside::Part => write_archive(&en.join("Foo v01 part2.cbz"), 4),
            Beside::Copy => {
                std::fs::copy(&file, en.join(name)).expect("copies the hub's file");
            }
            Beside::Replaced => {}
        }
        scan::scan_root(&conn, &en_root).expect("scans what stands beside it");
        write_archive(&dir.path().join("ja/Foo/Foo v01.cbz"), 6);
        shelved_in(&conn, dir.path(), "ja", &["Manga"], Some("ja"));
        derive::derive(&conn).expect("derives the others");
        let pin = Pin {
            edition: "ja".to_owned(),
            hub_block: 1,
            block: 2,
        };
        book_pins::pin(&conn, first_work(&conn), &pin).expect("pins");
        let stood = shelf(&conn);
        assert!(
            stood[0].starts_with("Foo v1 raw:"),
            "the fixture: {stood:?}"
        );
        if matches!(beside, Beside::Replaced) {
            write_archive(&file, 5);
        }
        keyed(&conn, &root, Some("en"));

        let report = derive::derive(&conn).expect("derives");

        let left = shelf(&conn);
        let hub = if stands { "raw" } else { "en" };
        assert!(left[0].starts_with(&format!("Foo v1 {hub}:")), "{left:?}");
        assert_eq!(
            (report.kept_editions, report.retired_editions),
            (usize::from(stands), usize::from(!stands)),
            "{left:?}"
        );
    }
}

/// A pin counts none of the blocks of an edition that is neither the hub nor
/// the pinned one, so such an edition goes though its files part.
#[test]
fn an_edition_whose_files_part_goes_while_two_others_are_pinned_together() {
    let dir = crate::tests::tempdir("rekey-parts-beside-pin");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for (key, pages) in [("ja", 6), ("fr", 5)] {
        write_archive(&dir.path().join(format!("{key}/Foo/Foo v01.cbz")), pages);
        shelved_in(&conn, dir.path(), key, &["Manga"], Some(key));
        derive::derive(&conn).expect("derives the pinned two");
    }
    for (part, pages) in [(1, 2), (2, 3)] {
        write_archive(
            &dir.path().join(format!("raw/Foo/Foo v01 part{part}.cbz")),
            pages,
        );
    }
    shelved_in(&conn, dir.path(), "raw", &["Manga"], None);
    derive::derive(&conn).expect("derives the parts");
    let work = first_work(&conn);
    let pinned = "fr[Foo v01.cbz] ja[Foo v01.cbz]";
    assert_eq!(
        shelf(&conn),
        [format!(
            "Foo v1 ja: {pinned} raw[Foo v01 part1.cbz, Foo v01 part2.cbz]"
        )],
        "the fixture"
    );
    let pin = Pin {
        edition: "fr".to_owned(),
        hub_block: 1,
        block: 2,
    };
    book_pins::pin(&conn, work, &pin).expect("pins");
    rule(&conn, 98, "part1", "en");
    rule(&conn, 99, "part2", "en-2nd");

    let report = derive::derive(&conn).expect("derives");

    let parted = "en[Foo v01 part1.cbz] en-2nd[Foo v01 part2.cbz]";
    assert_eq!(
        (shelf(&conn), &counts(&report)[..3]),
        (
            vec![format!("Foo v1 ja: {parted} {pinned}")],
            &[0, 1, 0][..]
        )
    );
    assert_eq!(book_pins::pins(&conn, work).expect("the pins"), [pin]);
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(counts(&again), [0; 9], "a second derive");
}

/// A volume finished under its old key is finished under its new one, with
/// the times read, and undoing the key takes both rows back.
#[test]
fn a_finished_volume_stays_finished_and_undoing_the_key_takes_its_rows_back() {
    let (_dir, library, root) = two_volumes("rekey-finished");
    let conn = library.conn();
    let work = first_work(&conn);
    place(&conn, work, "raw", 2);
    a_note(&conn, work, "raw", 1);
    conn.execute(
        "UPDATE progress SET completed_at = '2026-12-02 00:00:00', read_count = 3",
        [],
    )
    .expect("finishes it");
    let read = || {
        conn.query_row(
            "SELECT edition, slot, completed_at, read_count FROM progress",
            [],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, Option<String>>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            },
        )
        .expect("the one place")
    };
    let finished = |key: &str| (key.to_owned(), 2, Some("2026-12-02 00:00:00".to_owned()), 3);

    let root = keyed(&conn, &root, Some("en"));
    derive::derive(&conn).expect("derives");
    assert_eq!(
        (read(), rows(&conn, work).1),
        (finished("en"), vec![("en".to_owned(), 1, false)])
    );

    keyed(&conn, &root, None);
    derive::derive(&conn).expect("derives the undo");
    assert_eq!(
        (read(), rows(&conn, work).1, shelf(&conn)[0].as_str()),
        (
            finished("raw"),
            vec![("raw".to_owned(), 1, false)],
            "Foo v1 raw: raw[Foo v01.cbz]"
        )
    );
}

/// A preview of the rule retires and moves nothing, nor does it send home a place
/// that names a page of the volume from a key no edition has.
#[test]
fn previewing_a_key_change_leaves_the_edition_and_its_rows() {
    let (_dir, library, _root) = two_volumes("rekey-preview");
    let conn = library.conn();
    let work = first_work(&conn);
    place(&conn, work, "raw", 1);
    let astray = conn
        .execute(
            "UPDATE progress SET edition = 'old', updated = '2099-01-01 00:00:00'",
            [],
        )
        .expect("off its key, and newer than the next");
    assert_eq!(astray, 1);
    place(&conn, work, "raw", 2);
    a_note(&conn, work, "raw", 1);
    let before = (shelf(&conn), rows(&conn, work));
    rule(&conn, 99, "^Foo/", "en");
    let mut proposed = crate::rules::read(&conn).expect("reads").0;
    // A proposed rule carries no id until it is saved.
    proposed.last_mut().expect("the new rule").id = 0;
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("only proposed");

    crate::preview::preview(&conn, &proposed).expect("previews");

    assert_eq!((shelf(&conn), rows(&conn, work)), before);
}

/// A tab left open on the old key saves its place there: the save is kept
/// where it was made, and the place under the new key is not touched.
#[test]
fn a_place_saved_under_a_retired_key_waits_beside_the_one_that_followed() {
    let (_dir, library, root) = two_volumes("rekey-open-tab");
    let conn = library.conn();
    let work = first_work(&conn);
    place(&conn, work, "raw", 1);
    keyed(&conn, &root, Some("en"));
    derive::derive(&conn).expect("derives");

    place(&conn, work, "raw", 2);
    derive::derive(&conn).expect("derives again");

    let mut held = rows(&conn, work).0;
    held.sort();
    assert_eq!(held, vec![("en".to_owned(), 1), ("raw".to_owned(), 2)]);
}

/// A place left on a volume's old key goes along as the volume joins another
/// series' work, under that key, which neither work has an edition of, and
/// waits there as it did (O709). Once the key is taken back it shows again, or
/// waits on the other key if the place there is newer; the note shows either way.
#[test]
fn a_row_waiting_on_a_retired_key_goes_along_as_its_volume_joins_another_work() {
    for (waiting, live, shown) in [
        ("2026-12-01 00:00:00", "2026-12-02 00:00:00", 3),
        ("2026-12-02 00:00:00", "2026-12-01 00:00:00", 2),
    ] {
        let what = format!("the waiting place saved {waiting}");
        let dir = crate::tests::tempdir("rekey-then-join");
        write_archive(&dir.path().join("fan/Foo Color/Foo Color v01.cbz"), 4);
        write_archive(&dir.path().join("ja/Foo/Foo v01.cbz"), 5);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let fan = shelved_in(&conn, dir.path(), "fan", &["Manga"], None);
        shelved_in(&conn, dir.path(), "ja", &["Manga"], Some("ja"));
        derive::derive(&conn).expect("derives");
        let fan = keyed(&conn, &fan, Some("color"));
        derive::derive(&conn).expect("derives the key");
        let color = work_of(&conn, "Foo Color");
        place(&conn, color, "raw", 2);
        saved_at(&conn, "raw", waiting);
        place(&conn, color, "color", 3);
        saved_at(&conn, "color", live);
        a_note(&conn, color, "raw", 1);
        series_rule(&conn, 99, "^Foo Color/", "Foo");

        let report = derive::derive(&conn).expect("derives the join");

        let foo = work_of(&conn, "Foo");
        assert_eq!(
            shelf(&conn),
            ["Foo v1 ja: color[Foo Color v01.cbz] ja[Foo v01.cbz]"],
            "{what}: {:?}",
            report.unfoldable
        );
        assert_eq!(
            (
                report.unfolded_works,
                report.moved_positions,
                report.moved_notes
            ),
            (0, 2, 1),
            "{what}"
        );
        assert_eq!(
            (report.lost_positions, report.dropped_notes),
            (0, 0),
            "{what}"
        );
        let held = |conn: &Connection| {
            let (mut places, notes) = rows(conn, foo);
            places.sort();
            (places, notes)
        };
        let on = |color: u32, raw: u32| vec![("color".to_owned(), color), ("raw".to_owned(), raw)];
        assert_eq!(
            held(&conn),
            (on(3, 2), vec![("raw".to_owned(), 1, true)]),
            "{what}"
        );
        let stood = every_row(&conn);
        let again = derive::derive(&conn).expect("derives again");
        assert_eq!(
            (every_row(&conn), counts(&again)),
            (stood, [0; 9]),
            "a second derive, {what}"
        );

        keyed(&conn, &fan, None);
        derive::derive(&conn).expect("derives the undo");
        assert_eq!(
            shelf(&conn),
            ["Foo v1 ja: ja[Foo v01.cbz] raw[Foo Color v01.cbz]"],
            "the key taken back, {what}"
        );
        assert_eq!(
            held(&conn),
            (on(5 - shown, shown), vec![("raw".to_owned(), 1, false)]),
            "the key taken back, {what}"
        );
    }
}

/// A place and a note waiting on a key their work no longer has name a page of
/// its file, and go with that file as the volume joins another work, whether or
/// not that work has an edition of the key, as it does under the default one
/// (O709). The newer of the reader's two places is kept and the other counted,
/// and it stays on its file once the other work's own directory changes key.
#[test]
fn a_place_waiting_on_a_retired_key_joins_another_work_with_the_file_it_names() {
    for own in ["ja", "raw"] {
        for (waiting, kept) in [("2026-12-05 00:00:00", 6), ("2026-11-05 00:00:00", 3)] {
            let what = format!("Foo under {own}, the waiting place saved {waiting}");
            let dir = crate::tests::tempdir("rekey-then-join-by-page");
            write_archive(&dir.path().join("fan/Foo Color/Foo Color v01.cbz"), 8);
            write_archive(&dir.path().join("ja/Foo/Foo v01.cbz"), 5);
            let library = Library::open_in_memory().expect("open");
            let conn = library.conn();
            let fan = shelved_in(&conn, dir.path(), "fan", &["Manga"], None);
            let key = Some(own).filter(|own| *own != "raw");
            let foos = shelved_in(&conn, dir.path(), "ja", &["Manga"], key);
            derive::derive(&conn).expect("derives");
            keyed(&conn, &fan, Some("color"));
            derive::derive(&conn).expect("derives the key");
            let color = work_of(&conn, "Foo Color");
            place(&conn, color, "color", 6);
            a_note(&conn, color, "color", 2);
            conn.execute_batch(&format!(
                "UPDATE progress SET edition = 'raw', updated = '{waiting}';
                 UPDATE note SET edition = 'raw';"
            ))
            .expect("a place and a note left on the old key");
            place(&conn, color, "color", 3);
            saved_at(&conn, "color", "2026-12-01 00:00:00");
            series_rule(&conn, 99, "^Foo Color/", "Foo");

            let report = derive::derive(&conn).expect("derives the join");

            assert_eq!(
                shelf(&conn),
                [format!(
                    "Foo v1 {own}: color[Foo Color v01.cbz] {own}[Foo v01.cbz]"
                )],
                "{what}: {:?}",
                report.unfoldable
            );
            assert_eq!(
                (
                    report.unfolded_works,
                    report.moved_positions,
                    report.moved_notes,
                    report.lost_positions
                ),
                (0, 1, 1, 1),
                "{what}"
            );
            let foo = work_of(&conn, "Foo");
            let held = (
                vec![("color".to_owned(), kept)],
                vec![("color".to_owned(), 2, false)],
            );
            assert_eq!(rows(&conn, foo), held, "{what}");
            let shown = ("color".to_owned(), Some(kept + 1));
            assert_eq!(opens_at(&conn), shown, "{what}");
            let stood = every_row(&conn);
            let again = derive::derive(&conn).expect("derives again");
            assert_eq!(
                (every_row(&conn), counts(&again)),
                (stood, [0; 9]),
                "a second derive, {what}"
            );

            keyed(&conn, &foos, if own == "raw" { Some("ja") } else { None });
            derive::derive(&conn).expect("derives Foo's own key");
            assert_eq!(rows(&conn, foo), held, "Foo's own key changed, {what}");
            assert_eq!(opens_at(&conn), shown, "Foo's own key changed, {what}");
        }
    }
}

/// A work's card as (id, opens, unread, finished, its place's page and
/// percent).
pub(super) type Card = (i64, String, bool, bool, Option<(u32, u8)>);

fn card(work: &WorkCard) -> Card {
    (
        work.id,
        work.opens.clone(),
        work.unread,
        work.finished,
        work.place.map(|place| (place.page, place.percent)),
    )
}

/// Reader 1's cards: Foo's works, then Home's Read and Continue.
pub(super) fn cards(conn: &Connection) -> [Vec<Card>; 3] {
    let series: i64 = scalar(conn, "SELECT id FROM series WHERE sort_title = 'Foo'");
    let (_, works) = browse::one_series(conn, &Access::Every, 1, series, None)
        .expect("reads the series")
        .expect("Foo");
    let home = browse::home(conn, &Access::Every, 1, None).expect("reads Home");
    [works, home.read, home.continuing].map(|works| works.iter().map(card).collect())
}

/// The edition Foo's first card opens for reader 1, and the page of their
/// place there.
fn opens_at(conn: &Connection) -> (String, Option<u32>) {
    let [works, ..] = cards(conn);
    (works[0].1.clone(), works[0].4.map(|(page, _)| page))
}

/// A place saved under a retired key, as a tab left open saves one, is the
/// reader's newest and names no edition of its work. The cards answer by the
/// newest on an edition the work has, so v01 stays finished and v02 keeps its
/// place; with none there, a work read opens its hub, not finished, and still
/// counts as begun.
#[test]
fn a_newer_place_on_a_retired_key_hides_no_finished_mark_and_no_progress() {
    let (_dir, library, root) = two_volumes("rekey-cards");
    let conn = library.conn();
    let v01 = first_work(&conn);
    let v02 = scalar(&conn, "SELECT max(id) FROM work");
    assert_eq!(
        mark_read(&conn, 1, v01, "raw", "2026-12-01 00:00:00").expect("marks v01 read"),
        Marked::Marked,
        "the fixture"
    );
    place(&conn, v02, "raw", 1);
    keyed(&conn, &root, Some("en"));
    derive::derive(&conn).expect("derives");
    let finished = (v01, "en".to_owned(), false, true, None);
    let part_read = (v02, "en".to_owned(), false, false, Some((2, 50)));
    let as_followed = [
        vec![finished.clone(), part_read.clone()],
        vec![finished],
        vec![part_read],
    ];
    assert_eq!(cards(&conn), as_followed, "the places that followed");

    for work in [v01, v02] {
        place(&conn, work, "raw", 0);
    }
    conn.execute(
        "UPDATE progress SET updated = '2099-01-01 00:00:00' WHERE edition = 'raw'",
        [],
    )
    .expect("the newest places");
    assert_eq!(cards(&conn), as_followed, "with a newer place under raw");

    conn.execute("DELETE FROM progress WHERE edition = 'en'", [])
        .expect("only the places under raw");
    let [works, read, continuing] = cards(&conn);
    assert_eq!(
        (works, read, continuing.len()),
        (
            [v01, v02]
                .map(|work| (work, "en".to_owned(), false, false, None))
                .to_vec(),
            vec![],
            2
        ),
        "with no place under en"
    );
    let mut begun: Vec<(i64, String)> = crate::finished::newest_positions(&conn, 1)
        .expect("reads the newest places")
        .into_iter()
        .map(|(work, newest)| (work, newest.edition))
        .collect();
    begun.sort();
    assert_eq!(begun, [v01, v02].map(|work| (work, "raw".to_owned())));
}

/// Every reader's place and note, as `series vN key slot`, places first.
pub(super) fn every_row(conn: &Connection) -> Vec<String> {
    let on = "SELECT s.sort_title || ' v' || coalesce(CAST(w.volume AS INTEGER), '-')
                     || ' ' || r.edition || ' ' || r.slot AS row
                FROM {} r JOIN work w ON w.id = r.work_id JOIN series s ON s.id = w.series_id
               ORDER BY row";
    ["progress", "note"]
        .into_iter()
        .flat_map(|table| {
            conn.prepare(&on.replace("{}", table))
                .and_then(|mut q| {
                    q.query_map([], |r| r.get(0))?
                        .collect::<rusqlite::Result<Vec<String>>>()
                })
                .expect("the rows")
        })
        .collect()
}

/// What each derive of an order moved and left waiting: positions, notes,
/// waiting rows.
type Followed = Vec<[usize; 3]>;

/// Foo's `chapters` (2 pages each, matching by content on where `on`), with a
/// place at slot 3 and a note at slot 4 of their entry, and where `waits` a
/// second reader's place at slot 5, naming no page; then, one derive after
/// each step of `order`, `Foo!`'s two volumes and the key `en`: the shelf and
/// the rows that leaves, which one more derive does not change, and what each
/// of those derives counted.
fn read_as_their_volumes_and_keyed(
    chapters: &[&str],
    on: bool,
    waits: bool,
    order: &[&[&str]],
) -> (Vec<String>, Vec<String>, Followed) {
    let dir = crate::tests::tempdir("rekey-series-fold");
    for name in chapters {
        write_archive(&dir.path().join(format!("fan/Foo/{name}.cbz")), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let fan = shelved_in(&conn, dir.path(), "fan", &["Manga"], None);
    if !on {
        matching_off(&conn, "Manga");
    }
    derive::derive(&conn).expect("derives");
    let foo = work_of(&conn, "Foo");
    place(&conn, foo, "raw", 3);
    a_note(&conn, foo, "raw", 4);
    if waits {
        conn.execute_batch(&format!(
            "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user');
             INSERT INTO progress (user_id, work_id, edition, slot, updated)
             VALUES (2, {foo}, 'raw', 5, '2026-12-01 00:00:00')"
        ))
        .expect("a place naming no page");
    }
    let mut followed = Followed::new();
    for step in order {
        if step.contains(&"volumes") {
            for volume in ["raw/Foo!/Foo! v01.cbz", "raw/Foo!/Foo! v02.cbz"] {
                write_archive(&dir.path().join(volume), 5);
            }
            shelved_in(&conn, dir.path(), "raw", &["Manga"], Some("ja"));
        }
        if step.contains(&"key") {
            keyed(&conn, &fan, Some("en"));
        }
        let report = derive::derive(&conn).expect("derives");
        let [_, _, _, positions, notes, waiting, ..] = counts(&report);
        followed.push([positions, notes, waiting]);
    }
    let (left, rows) = (shelf(&conn), every_row(&conn));
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(counts(&again), [0; 9], "{order:?}: a second derive");
    assert_eq!(
        (&shelf(&conn), &every_row(&conn)),
        (&left, &rows),
        "{order:?}"
    );
    (left, rows, followed)
}

/// The orders the volumes and the key can come in: either first, or at once.
const ORDERS: [&[&[&str]]; 3] = [
    &[&["volumes"], &["key"]],
    &[&["key"], &["volumes"]],
    &[&["volumes", "key"]],
];

/// Chapters read as their volumes' series (O884) as their directory is keyed
/// leave no edition under the old key, and their rows follow, whichever comes
/// first: into that series' entry with matching on, and into the one volume
/// they all name with it off.
#[test]
fn chapters_read_as_their_volumes_series_take_a_new_key_in_any_order() {
    let volumes = |entry: &str, joined: &str| {
        let mut shelf = vec![
            format!("Foo! v1 ja:{joined} ja[Foo! v01.cbz]"),
            "Foo! v2 ja: ja[Foo! v02.cbz]".to_owned(),
        ];
        if !entry.is_empty() {
            shelf.insert(0, entry.to_owned());
        }
        shelf
    };
    for order in ORDERS {
        let in_entry = ["Foo - v01 c001", "Foo - v01 c002", "Foo - v02 c003"];
        let (shelf, rows, _) = read_as_their_volumes_and_keyed(&in_entry, true, false, order);
        assert_eq!(
            (shelf, rows),
            (
                volumes(
                    "Foo! v- en: en[Foo - v01 c001.cbz, Foo - v01 c002.cbz, Foo - v02 c003.cbz]",
                    ""
                ),
                vec!["Foo! v- en 3".to_owned(), "Foo! v- en 4".to_owned()]
            ),
            "matching on, {order:?}"
        );
        let in_one_volume = ["Foo - v01 c001", "Foo - v01 c002", "Foo - v01 c003"];
        let (shelf, rows, _) = read_as_their_volumes_and_keyed(&in_one_volume, false, false, order);
        assert_eq!(
            (shelf, rows),
            (
                volumes(
                    "",
                    " en[Foo - v01 c001.cbz, Foo - v01 c002.cbz, Foo - v01 c003.cbz]"
                ),
                vec!["Foo! v1 en 3".to_owned(), "Foo! v1 en 4".to_owned()]
            ),
            "matching off, {order:?}"
        );
    }
}

/// A rule holding such chapters in their own series, with a key of its own,
/// takes them out of the volumes: the edition they made on each goes, and a
/// row follows its page to the entry they return to.
#[test]
fn a_rule_keying_chapters_out_of_their_volumes_series_takes_their_rows_along() {
    let dir = crate::tests::tempdir("rekey-series-unfold");
    for name in ["Foo - v01 c001", "Foo - v01 c002", "Foo - v02 c003"] {
        write_archive(&dir.path().join(format!("fan/Foo/{name}.cbz")), 2);
    }
    for volume in ["raw/Foo!/Foo! v01.cbz", "raw/Foo!/Foo! v02.cbz"] {
        write_archive(&dir.path().join(volume), 5);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, dir.path(), "raw", &["Manga"], Some("ja"));
    shelved_in(&conn, dir.path(), "fan", &["Manga"], None);
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives");
    let volume = |n: i64| {
        conn.query_row("SELECT id FROM work WHERE volume = ?1", [n], |r| r.get(0))
            .expect("the volume")
    };
    place(&conn, volume(1), "raw", 3);
    a_note(&conn, volume(2), "raw", 0);
    let joined = shelf(&conn);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series, set_edition_key)
         VALUES (99, 'regex', '^Foo/', 'path', 'Foo', 'en')",
        [],
    )
    .expect("a rule holding the chapters");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            joined,
            shelf(&conn),
            every_row(&conn),
            counts(&report)[..6].to_vec()
        ),
        (
            vec![
                "Foo! v1 ja: ja[Foo! v01.cbz] raw[Foo - v01 c001.cbz, Foo - v01 c002.cbz]"
                    .to_owned(),
                "Foo! v2 ja: ja[Foo! v02.cbz] raw[Foo - v02 c003.cbz]".to_owned(),
            ],
            vec![
                "Foo v- en: en[Foo - v01 c001.cbz, Foo - v01 c002.cbz, Foo - v02 c003.cbz]"
                    .to_owned(),
                "Foo! v1 ja: ja[Foo! v01.cbz]".to_owned(),
                "Foo! v2 ja: ja[Foo! v02.cbz]".to_owned(),
            ],
            vec!["Foo v- en 3".to_owned(), "Foo v- en 4".to_owned()],
            vec![0, 2, 0, 1, 1, 0]
        )
    );
}

/// So do chapters their names part between two volumes, which leave their own
/// entry with no chapter: a place naming no page waits there, counted by the
/// one derive that takes the entry's edition.
#[test]
fn chapters_parted_between_their_volumes_take_a_new_key_in_any_order() {
    let parted = ["Foo - v01 c001", "Foo - v01 c002", "Foo - v02 c003"];
    let got = ORDERS.map(|order| {
        let (_, rows, followed) = read_as_their_volumes_and_keyed(&parted, false, true, order);
        (rows, followed)
    });
    let want = |followed: &[[usize; 3]]| {
        let rows = ["Foo v- raw 5", "Foo! v1 en 3", "Foo! v2 en 0"];
        (rows.map(str::to_owned).to_vec(), followed.to_vec())
    };
    assert_eq!(
        got,
        [
            want(&[[1, 1, 1], [1, 1, 0]]),
            want(&[[1, 1, 1], [1, 1, 0]]),
            want(&[[1, 1, 1]])
        ]
    );
}
