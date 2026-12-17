use std::collections::BTreeMap;
use std::path::Path;

use rusqlite::Connection;

use super::*;
use crate::{Library, chapter_matches, derive};

/// An admin, so a pick can name the account that made it.
fn with_an_admin(conn: &Connection) {
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role, every_library)
         VALUES (2, 'admin', 'x', 'admin', 1)",
        [],
    )
    .expect("an admin");
}

/// The account each digest's pick names.
fn picked_by(conn: &Connection, sha256: &str) -> Option<i64> {
    conn.query_row(
        "SELECT picked_by FROM copy_pick WHERE sha256 = ?1",
        [sha256],
        |r| r.get(0),
    )
    .expect("reads the pick")
}

fn digests(picked: &BTreeMap<String, i64>) -> Vec<&str> {
    picked.keys().map(String::as_str).collect()
}

/// A pick takes the picks off the other copies it names and leaves a pick on
/// a copy it does not name standing: `d-d` is another set's. `d-a` sorts
/// before every other digest, so picks read by digest rather than by id would
/// not show it as the newest.
#[test]
fn a_pick_replaces_the_picks_on_its_set() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    with_an_admin(&conn);
    for digest in ["d-b", "d-c", "d-d"] {
        put_pick(&conn, digest, None, &[]).expect("picks");
    }

    put_pick(&conn, "d-a", Some(2), &["d-b".to_owned(), "d-c".to_owned()])
        .expect("picks d-a over d-b and d-c");

    let picked = picks(&conn).expect("reads the picks");
    assert_eq!(
        digests(&picked),
        ["d-a", "d-d"],
        "d-b and d-c lost their picks and d-d kept its own"
    );
    assert!(
        picked["d-a"] > picked["d-d"],
        "d-a is the newest pick: {picked:?}"
    );
    assert_eq!(picked_by(&conn, "d-a"), Some(2), "d-a names its admin");
    assert_eq!(picked_by(&conn, "d-d"), None, "d-d names none");
}

/// Picking a digest again makes it the newest pick, and it keeps one row.
/// `d-a` sorts before `d-b`, so picks read by digest rather than by id, or a
/// pick updated in place, would leave `d-b` the newer.
#[test]
fn a_second_pick_of_one_digest_is_the_newest() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    put_pick(&conn, "d-a", None, &[]).expect("picks d-a");
    put_pick(&conn, "d-b", None, &[]).expect("picks d-b");
    let before = picks(&conn).expect("reads the picks");
    assert!(
        before["d-a"] < before["d-b"],
        "the fixture: d-b is the newer: {before:?}"
    );

    put_pick(&conn, "d-a", None, &[]).expect("picks d-a again");

    let after = picks(&conn).expect("reads the picks");
    assert_eq!(digests(&after), ["d-a", "d-b"], "one pick per digest");
    assert!(
        after["d-a"] > after["d-b"],
        "d-a, picked again, is the newer: {after:?}"
    );
}

/// Dropping a pick answers whether there was one, and drops no other.
#[test]
fn dropping_a_pick_that_is_not_there_answers_false() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    put_pick(&conn, "d-a", None, &[]).expect("picks d-a");

    assert_eq!(drop_pick(&conn, "d-b"), Ok(false), "no pick names d-b");
    assert_eq!(
        digests(&picks(&conn).expect("reads the picks")),
        ["d-a"],
        "d-a's pick stands"
    );
    assert_eq!(drop_pick(&conn, "d-a"), Ok(true), "d-a's pick goes");
    assert!(
        picks(&conn).expect("reads the picks").is_empty(),
        "no pick is left"
    );
    assert_eq!(
        drop_pick(&conn, "d-a"),
        Ok(false),
        "d-a's pick went already"
    );
}

/// A digest measured with no page header read reads back as `None`, which a
/// digest never measured does not: that one has no entry. A digest measured
/// again holds the later height.
#[test]
fn heights_read_back_null_and_value() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    put_height(&conn, "d-a", Some(1600)).expect("stores d-a's height");
    put_height(&conn, "d-b", None).expect("stores d-b's unread height");

    let measured = heights(&conn).expect("reads the heights");
    assert_eq!(measured.get("d-a"), Some(&Some(1600)), "d-a is 1600 high");
    assert_eq!(measured.get("d-b"), Some(&None), "d-b read no header");
    assert_eq!(measured.get("d-c"), None, "d-c was never measured");
    assert_eq!(measured.len(), 2, "two digests measured: {measured:?}");

    put_height(&conn, "d-b", Some(1200)).expect("stores d-b's height again");
    let measured = heights(&conn).expect("reads the heights");
    assert_eq!(
        measured.get("d-b"),
        Some(&Some(1200)),
        "d-b is 1200 high now"
    );
    assert_eq!(measured.get("d-a"), Some(&Some(1600)), "d-a is as it was");
}

/// Each edition's spares under its key, in pick order, and no other work's.
/// The English spares are written out of pick order, so a read in row order
/// would put `d-e` first, and work 8's edition shares the `raw` key.
#[test]
fn spares_read_back_by_edition_in_pick_order() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'raw'),
                (8, 'k8', 'foo-2', 'Foo 2', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (70, 7, 'raw', 'Raw'), (71, 7, 'en', 'English'), (80, 8, 'raw', 'Raw');
         INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
         VALUES (5, 'd-a', 'd-c', 0.97, 1, 1, 1, 1, 1, '[]');
         INSERT INTO spare (edition_id, sha256, path, pages, how, pair_id, ordinal) VALUES
           (71, 'd-e', '/srv/en/Foo v01 (1).cbz', 190, 'bytes', NULL, 1),
           (71, 'd-c', '/srv/scans/Foo v01.cbz', 200, 'content', 5, 0),
           (70, 'd-b', '/srv/raw/Foo v01b.cbz', 213, 'name', NULL, 0),
           (80, 'd-f', '/srv/raw/Foo v02b.cbz', 180, 'name', NULL, 0);",
    )
    .expect("seeds two works and their spares");

    let spares = spares_of(&conn, 7).expect("reads work 7's spares");

    assert_eq!(
        spares.keys().map(String::as_str).collect::<Vec<_>>(),
        ["en", "raw"],
        "work 7's two editions"
    );
    assert_eq!(
        spares["en"],
        [
            SpareRow {
                sha256: "d-c".to_owned(),
                path: "/srv/scans/Foo v01.cbz".to_owned(),
                pages: 200,
                how: How::Content,
                pair: Some(5),
                ordinal: 0,
            },
            SpareRow {
                sha256: "d-e".to_owned(),
                path: "/srv/en/Foo v01 (1).cbz".to_owned(),
                pages: 190,
                how: How::Bytes,
                pair: None,
                ordinal: 1,
            },
        ],
        "the English spares, in pick order"
    );
    assert_eq!(
        spares["raw"],
        [SpareRow {
            sha256: "d-b".to_owned(),
            path: "/srv/raw/Foo v01b.cbz".to_owned(),
            pages: 213,
            how: How::Name,
            pair: None,
            ordinal: 0,
        }],
        "the raw spare, and not work 8's"
    );
    assert_eq!(
        spares_of(&conn, 9),
        Ok(BTreeMap::new()),
        "no work 9, so no spares"
    );
}

#[test]
fn a_legacy_hand_declaration_marks_only_the_chapter_copy() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub, volume)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'raw', 1);
         INSERT INTO edition (id, work_id, key, label) VALUES (70, 7, 'raw', 'Raw');
         INSERT INTO member
           (edition_id, ordinal, path, sha256, pages, chapter_declared, chapter_source, copy_chapter)
         VALUES (70, 0, '/old/plain.cbz', 'chapter', 2, 7, 'hand', NULL);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, copy_chapter)
         VALUES (70, 'volume', '/old/volume.cbz', 30, 'name', 0, 0);",
    )
    .expect("a legacy chapter member and an ordinary spare");

    assert_eq!(holds_chapter(&conn, 7, "raw", "chapter"), Ok(true));
    assert_eq!(holds_chapter(&conn, 7, "raw", "volume"), Ok(false));
}

/// Each edition of a set whose copies are each an edition of their own, as a
/// copy's row tells of it. `ja` keeps the key, picked; `ja-2`, a copy of two
/// files, was joined by pair 5, which names its second file, and is read at
/// that file's height, the larger's, not its first file's or the tallest's;
/// `ja-3` came in with its set, joined by pair 6, which names none of its
/// files, so it is by content with no pair. `en` is in no set.
#[test]
fn sets_read_back_each_copy_editions_path_height_how_and_pair() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'en');
         INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
         VALUES (5, 'd-b2', 'd-en', 0.93, 1, 1, 1, 1, 1, '[]'),
                (6, 'd-en', 'd-x', 0.9, 1, 1, 1, 1, 1, '[]');
         INSERT INTO edition (id, work_id, key, label, copy_of, joined_by)
         VALUES (70, 7, 'ja', 'Raw', NULL, NULL),
                (71, 7, 'ja-2', 'Raw', 'ja', 5),
                (72, 7, 'ja-3', 'Raw', 'ja', 6),
                (73, 7, 'en', 'English', NULL, NULL);
         INSERT INTO member (edition_id, ordinal, path, sha256, pages) VALUES
           (70, 0, '/srv/raw/Foo v01.cbz', 'd-a', 200),
           (71, 0, '/srv/raw/Foo v01b part1.cbz', 'd-b1', 40),
           (71, 1, '/srv/raw/Foo v01b c002.cbz', 'd-b2', 150),
           (72, 0, '/srv/raw/Foo v01c.cbz', 'd-c', 190),
           (73, 0, '/srv/en/Foo v01.cbz', 'd-en', 200);",
    )
    .expect("seeds a set of three copy editions beside the English");
    put_height(&conn, "d-a", Some(1600)).expect("d-a's height");
    put_height(&conn, "d-b1", Some(1700)).expect("d-b1's height");
    put_height(&conn, "d-b2", Some(1500)).expect("d-b2's height");
    with_an_admin(&conn);
    put_pick(&conn, "d-a", Some(2), &[]).expect("picks d-a");

    let sets = sets_of(&conn, 7).expect("reads work 7's sets");

    let card = |sha256: &str, path: &str, height, how, pair, picked| SetCard {
        key: "ja".to_owned(),
        sha256: sha256.to_owned(),
        picked,
        chapter: false,
        path: path.to_owned(),
        height,
        how,
        pair,
    };
    assert_eq!(
        sets,
        BTreeMap::from([
            (
                "ja".to_owned(),
                card(
                    "d-a",
                    "/srv/raw/Foo v01.cbz",
                    Some(1600),
                    How::Name,
                    None,
                    true
                )
            ),
            (
                "ja-2".to_owned(),
                SetCard {
                    chapter: true,
                    ..card(
                        "d-b1",
                        "/srv/raw/Foo v01b part1.cbz",
                        Some(1500),
                        How::Content,
                        Some((5, 0.93)),
                        false
                    )
                }
            ),
            (
                "ja-3".to_owned(),
                card(
                    "d-c",
                    "/srv/raw/Foo v01c.cbz",
                    None,
                    How::Content,
                    None,
                    false
                )
            ),
        ])
    );
}

/// Each edition holding a spare, under its key: its shown files in member
/// order, then its spares in pick order, each with its height, how, pair and
/// pick. `fr` holds no spare and work 8 is another work's, so neither has an
/// entry; `raw`'s spares are seeded out of pick order, its `bytes` spare
/// holds `d-a`, so it reads `d-a`'s height and pick. An older derive could
/// stitch a chapter (`d-b2`) after a part (`d-b`); both are a chapter copy.
/// `en`'s pair 5 names `d-en` and `d-c` but not `d-en2`.
#[test]
fn copies_read_back_each_shown_file_then_each_spare() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'raw'),
                (8, 'k8', 'foo-2', 'Foo 2', 'rtl', 'raw');
         INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
         VALUES (5, 'd-c', 'd-en', 0.97, 1, 1, 1, 1, 1, '[]');
         INSERT INTO edition (id, work_id, key, label, joined_by, shown_by)
         VALUES (70, 7, 'raw', 'Raw', NULL, 'pick'),
                (71, 7, 'en', 'English', 5, 'pages'),
                (72, 7, 'fr', 'French', NULL, NULL),
                (80, 8, 'raw', 'Raw', NULL, 'name');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages) VALUES
           (70, 0, '/srv/raw/Foo v01.cbz', 'd-a', 200),
           (71, 1, '/srv/en/Foo v01 c002.cbz', 'd-en2', 40),
           (71, 0, '/srv/en/Foo v01 c001.cbz', 'd-en', 150),
           (72, 0, '/srv/fr/Foo v01.cbz', 'd-fr', 180),
           (80, 0, '/srv/raw/Foo v02.cbz', 'd-g', 190);
         INSERT INTO spare
           (edition_id, sha256, path, pages, how, pair_id, ordinal, pages_before) VALUES
           (70, 'd-a', '/srv/raw/Foo v01 c001.cbz', 200, 'bytes', NULL, 2, 0),
           (70, 'd-b', '/srv/raw/Foo v01b part1.cbz', 150, 'name', NULL, 0, 0),
           (70, 'd-b2', '/srv/raw/Foo v01b c002.cbz', 63, 'name', NULL, 1, 150),
           (71, 'd-c', '/srv/scans/Foo v01.cbz', 190, 'content', 5, 0, 0),
           (80, 'd-h', '/srv/raw/Foo v02b.cbz', 180, 'name', NULL, 0, 0);",
    )
    .expect("seeds two works, their editions and their spares");
    put_height(&conn, "d-a", Some(1600)).expect("d-a's height");
    put_height(&conn, "d-c", None).expect("d-c's unread height");
    put_pick(&conn, "d-a", None, &[]).expect("picks d-a");

    let copies = copies_of(&conn, 7).expect("reads work 7's copies");

    assert_eq!(
        copies.keys().map(String::as_str).collect::<Vec<_>>(),
        ["en", "raw"],
        "the two editions holding a spare"
    );
    assert_eq!(
        copies["en"],
        [
            CopyCard {
                sha256: "d-en".to_owned(),
                path: "/srv/en/Foo v01 c001.cbz".to_owned(),
                pages: 150,
                height: None,
                shown: true,
                chapter: true,
                shown_by: Some(ShownBy::Pages),
                how: How::Content,
                pair: Some((5, 0.97)),
                placed: None,
                picked: false,
            },
            CopyCard {
                sha256: "d-en2".to_owned(),
                path: "/srv/en/Foo v01 c002.cbz".to_owned(),
                pages: 40,
                height: None,
                shown: true,
                chapter: true,
                shown_by: Some(ShownBy::Pages),
                how: How::Content,
                pair: None,
                placed: None,
                picked: false,
            },
            CopyCard {
                sha256: "d-c".to_owned(),
                path: "/srv/scans/Foo v01.cbz".to_owned(),
                pages: 190,
                height: None,
                shown: false,
                chapter: false,
                shown_by: None,
                how: How::Content,
                pair: Some((5, 0.97)),
                placed: None,
                picked: false,
            },
        ],
        "the English files in member order, then its spare"
    );
    assert_eq!(
        copies["raw"],
        [
            CopyCard {
                sha256: "d-a".to_owned(),
                path: "/srv/raw/Foo v01.cbz".to_owned(),
                pages: 200,
                height: Some(1600),
                shown: true,
                chapter: false,
                shown_by: Some(ShownBy::Pick),
                how: How::Name,
                pair: None,
                placed: None,
                picked: true,
            },
            CopyCard {
                sha256: "d-b".to_owned(),
                path: "/srv/raw/Foo v01b part1.cbz".to_owned(),
                pages: 150,
                height: None,
                shown: false,
                chapter: true,
                shown_by: None,
                how: How::Name,
                pair: None,
                placed: None,
                picked: false,
            },
            CopyCard {
                sha256: "d-b2".to_owned(),
                path: "/srv/raw/Foo v01b c002.cbz".to_owned(),
                pages: 63,
                height: None,
                shown: false,
                chapter: true,
                shown_by: None,
                how: How::Name,
                pair: None,
                placed: None,
                picked: false,
            },
            CopyCard {
                sha256: "d-a".to_owned(),
                path: "/srv/raw/Foo v01 c001.cbz".to_owned(),
                pages: 200,
                height: Some(1600),
                shown: false,
                chapter: false,
                shown_by: None,
                how: How::Bytes,
                pair: None,
                placed: None,
                picked: true,
            },
        ],
        "the raw file, then its spares in pick order, not work 8's"
    );
    assert_eq!(
        copies_of(&conn, 9),
        Ok(BTreeMap::new()),
        "no work 9, so no copies"
    );
}

/// Each edition of the work whose set a pick orders, under its key, with the
/// digest of the copy Automatic would show; `fr`, storing none, and work 8's
/// edition have no entry.
#[test]
fn automatic_copies_read_back_by_edition() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'raw'),
                (8, 'k8', 'foo-2', 'Foo 2', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label, automatic)
         VALUES (70, 7, 'raw', 'Raw', 'd-a'),
                (71, 7, 'en', 'English', 'd-en'),
                (72, 7, 'fr', 'French', NULL),
                (80, 8, 'raw', 'Raw', 'd-g');",
    )
    .expect("seeds two works and their editions");

    assert_eq!(
        automatic_of(&conn, 7),
        Ok(BTreeMap::from([
            ("en".to_owned(), "d-en".to_owned()),
            ("raw".to_owned(), "d-a".to_owned()),
        ])),
        "work 7's two editions storing a copy, and not work 8's"
    );
    assert_eq!(
        automatic_of(&conn, 9),
        Ok(BTreeMap::new()),
        "no work 9, so no copies"
    );
}

/// A file of a work's copies as [`placements`] lists it: its edition's key,
/// its file name, how it was found and the pair placing it by its pages.
type Listed = (String, String, How, Option<(i64, f64)>);

fn listed(key: &str, name: &str, how: How, placed: Option<(i64, f64)>) -> Listed {
    (key.to_owned(), name.to_owned(), how, placed)
}

/// The work holding the member with this file name.
fn work_of(conn: &Connection, name: &str) -> i64 {
    conn.query_row(
        "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE m.path LIKE '%/' || ?1",
        [name],
        |r| r.get(0),
    )
    .expect(name)
}

/// Each file of the copies of the work holding the named member, in
/// the order [`copies_of`] lists them.
fn placements(conn: &Connection, name: &str) -> Vec<Listed> {
    copies_of(conn, work_of(conn, name))
        .expect("reads the copies")
        .into_iter()
        .flat_map(|(key, cards)| {
            cards.into_iter().map(move |card| {
                let name = Path::new(&card.path)
                    .file_name()
                    .expect("a file")
                    .to_string_lossy()
                    .into_owned();
                (key.clone(), name, card.how, card.placed)
            })
        })
        .collect()
}

/// The id of the chapter pair from the file named `chapter` to the one named
/// `volume`.
fn pair_id(conn: &Connection, chapter: &str, volume: &str) -> i64 {
    conn.query_row(
        "SELECT DISTINCT p.id FROM chapter_match p
           JOIN scan_entry a ON a.sha256 = p.chapter
           JOIN scan_entry b ON b.sha256 = p.other
          WHERE a.rel_path LIKE '%/' || ?1 AND b.rel_path LIKE '%/' || ?2",
        [chapter, volume],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("the pair from {chapter} to {volume}: {e}"))
}

/// Placement's chapter beside its volume, derived: c001, whose pages place it
/// in v01 under v01's own key, is v01's spare by name and carries the pair
/// that placed it; v01 carries none.
#[test]
fn a_chapter_placed_by_its_pages_carries_its_pair() {
    let (_tree, library) = derive::beside_its_volume("copies-placed-spare");
    let conn = library.conn();

    derive::derive(&conn).expect("derives");

    assert_eq!(
        placements(&conn, "S v01.cbz"),
        [
            listed("raw", "S v01.cbz", How::Name, None),
            listed(
                "raw",
                "S - c001.cbz",
                How::Name,
                Some((pair_id(&conn, "S - c001.cbz", "S v01.cbz"), 0.95))
            ),
        ]
    );
}

/// c001 under `fan`, its bytes again beside it, placed in v01 by its pages
/// under its own key: the edition `fan` shows c001 and holds its bytes again
/// as a spare, so the copies list it. The shown chapter carries its pair, as
/// a chapter filed as a spare does; its bytes again, found by their bytes,
/// carry none.
#[test]
fn a_placed_chapter_shown_in_its_own_edition_carries_its_pair() {
    let tree = crate::tests::tempdir("copies-placed-shown");
    for file in ["raw/S/S v01.cbz", "fan/S/S - c001.cbz"] {
        crate::scan::tests::write_archive(&tree.path().join(file), 3);
    }
    std::fs::copy(
        tree.path().join("fan/S/S - c001.cbz"),
        tree.path().join("fan/S/S - c001 (1).cbz"),
    )
    .expect("copies c001's bytes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    derive::shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    derive::shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("derives");
    derive::volume_pair(&conn, "S - c001.cbz", "S v01.cbz", 0.95, 10, 30);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        placements(&conn, "S v01.cbz"),
        [
            listed(
                "fan",
                "S - c001 (1).cbz",
                How::Name,
                Some((pair_id(&conn, "S - c001.cbz", "S v01.cbz"), 0.95))
            ),
            listed("fan", "S - c001.cbz", How::Bytes, None),
        ]
    );
}

const C004: &str = "S - c004.cbz";
const GROUP_A: &str = "S - c005 [GroupA].cbz";
const GROUP_B: &str = "S - c005 [GroupB].cbz";

#[test]
fn a_copy_set_aside_in_its_entry_carries_its_copy_pair() {
    let (_tree, library) = derive::copies_in_entry("card-copy-in-entry", (1600, 1800), (3, 3));
    let conn = library.conn();
    derive::copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);

    derive::derive(&conn).expect("derives");

    let pair = pair_id(&conn, GROUP_A, GROUP_B);
    assert_eq!(
        placements(&conn, C004),
        [
            listed("fan", C004, How::Name, None),
            listed("fan", GROUP_B, How::Name, None),
            listed("fan", GROUP_A, How::Name, Some((pair, 0.8))),
        ],
        "only the copy set aside in the entry carries the pair"
    );
}

#[test]
fn a_copy_its_copy_placed_carries_its_copy_pair_and_an_anchor_its_own() {
    let (_tree, library) = derive::copy_anchored("card-copy-in-volume");
    let conn = library.conn();
    // Score the copy pair above the volume anchor (0.95) so the anchor keeps
    // its volume pair only by kind precedence, not by score.
    derive::copy_pair(&conn, GROUP_A, GROUP_B, 0.99, 8, 8);

    derive::derive(&conn).expect("derives");

    let volume = "S v01.cbz";
    let copy_pair = pair_id(&conn, GROUP_A, GROUP_B);
    let volume_pair = pair_id(&conn, GROUP_A, volume);
    assert_eq!(
        placements(&conn, volume),
        [
            listed("fan", GROUP_B, How::Name, Some((copy_pair, 0.99))),
            listed("fan", GROUP_A, How::Name, Some((volume_pair, 0.95))),
        ],
        "the shown follower carries the copy pair and the anchor keeps its volume pair even when \
         the copy pair scores higher"
    );
}

#[test]
fn a_copy_pair_scored_again_under_the_copy_bar_labels_nothing() {
    for matching_off in [false, true] {
        let (_tree, library) = derive::copies_in_entry("card-copy-pair", (1600, 1800), (3, 3));
        let conn = library.conn();
        derive::copy_pair(&conn, GROUP_A, GROUP_B, 0.8, 8, 8);
        derive::derive(&conn).expect("derives");

        let pair = pair_id(&conn, GROUP_A, GROUP_B);
        let cards = |placed| {
            [
                listed("fan", C004, How::Name, None),
                listed("fan", GROUP_B, How::Name, None),
                listed("fan", GROUP_A, How::Name, placed),
            ]
        };
        assert_eq!(
            placements(&conn, C004),
            cards(Some((pair, 0.8))),
            "before the pair stops qualifying"
        );

        let change = if matching_off {
            derive::matching_off(&conn, "Manga");
            "matching is off"
        } else {
            derive::copy_pair(&conn, GROUP_A, GROUP_B, 0.5, 8, 8);
            "the new score is below the copy bar"
        };
        assert_eq!(
            placements(&conn, C004),
            cards(None),
            "{change}; GroupA is still a spare"
        );
    }
}

/// Placement's chapter beside its volume, and v01 again under `en/`, of other
/// bytes, so c001 pairs two files of its work: c001 carries the pair of the
/// higher C, whichever file it names, and at an equal C prefers a copy its
/// edition shows (both are shown here) and then the smaller digest, as
/// placement takes.
#[test]
fn a_chapter_paired_with_two_files_of_its_work_carries_the_best_pair() {
    let (tree, library) = derive::beside_its_volume("copies-placed-best");
    let conn = library.conn();
    let (raw, en) = ("S v01.cbz", "S v01 [en].cbz");
    // Labelled by a name, as the fixture's v01 is, so which digest is the
    // smaller is the same on every run.
    crate::scan::tests::write_archive_labelled(
        &tree.path().join("en/S").join(en),
        3,
        "jpg",
        "S v01 [en]",
    );
    derive::shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
    derive::derive(&conn).expect("derives");
    derive::volume_pair(&conn, "S - c001.cbz", en, 0.97, 10, 30);
    let (to_raw, to_en) = (
        pair_id(&conn, "S - c001.cbz", raw),
        pair_id(&conn, "S - c001.cbz", en),
    );
    let volume = |pair: i64| -> String {
        conn.query_row(
            "SELECT other FROM chapter_match WHERE id = ?1",
            [pair],
            |r| r.get(0),
        )
        .expect("the pair's volume")
    };
    assert!(
        volume(to_raw) < volume(to_en) && to_raw < to_en,
        "the fixture: raw's v01 has the smaller digest and its pair is read \
         first, so a tie-break reversed, or none, which keeps the pair read \
         last, gives en's: raw's {} and pair {to_raw}, en's {} and pair {to_en}",
        volume(to_raw),
        volume(to_en)
    );
    let readable = |conn: &Connection| -> BTreeMap<i64, f64> {
        chapter_matches::readable(conn)
            .expect("reads the readable pairs")
            .into_iter()
            .map(|pair| (pair.id, pair.new.c))
            .collect()
    };
    let placed = |pair: i64, c: f64| {
        [
            listed("raw", raw, How::Name, None),
            listed("raw", "S - c001.cbz", How::Name, Some((pair, c))),
        ]
    };
    assert_eq!(
        (work_of(&conn, en), readable(&conn)),
        (
            work_of(&conn, raw),
            BTreeMap::from([(to_raw, 0.95), (to_en, 0.97)])
        ),
        "the fixture: en's v01 is a file of v01's work, and c001 pairs both"
    );
    assert_eq!(
        placements(&conn, raw),
        placed(to_en, 0.97),
        "the higher C, to en's"
    );

    derive::volume_pair(&conn, "S - c001.cbz", raw, 0.97, 10, 30);
    derive::volume_pair(&conn, "S - c001.cbz", en, 0.95, 10, 30);
    assert_eq!(
        readable(&conn),
        BTreeMap::from([(to_raw, 0.97), (to_en, 0.95)]),
        "the fixture: the two Cs turned"
    );
    assert_eq!(
        placements(&conn, raw),
        placed(to_raw, 0.97),
        "the higher C, to raw's"
    );

    derive::volume_pair(&conn, "S - c001.cbz", raw, 0.95, 10, 30);
    assert_eq!(
        readable(&conn),
        BTreeMap::from([(to_raw, 0.95), (to_en, 0.95)]),
        "the fixture: the two Cs equal"
    );
    assert_eq!(
        placements(&conn, raw),
        placed(to_raw, 0.95),
        "an equal C, to the smaller digest, raw's"
    );
}

#[test]
fn the_label_names_the_shown_copys_pair_at_an_equal_c() {
    let (_tree, library) = derive::two_copies_of_v01("copies-placed-shown");
    let conn = library.conn();
    let (shown, spare) = ("S v01.cbz", "S v01 [scan].cbz");
    derive::volume_pair(&conn, "S - c001.cbz", shown, 0.95, 10, 30);
    derive::volume_pair(&conn, "S - c001.cbz", spare, 0.95, 10, 30);
    derive::derive(&conn).expect("derives");

    let to_shown = pair_id(&conn, "S - c001.cbz", shown);
    let to_spare = pair_id(&conn, "S - c001.cbz", spare);
    assert_ne!(to_shown, to_spare, "the fixture: two distinct pairs");
    assert_eq!(
        placements(&conn, shown),
        [
            listed("fan", "S - c001.cbz", How::Name, Some((to_shown, 0.95))),
            listed("raw", shown, How::Name, None),
            listed("raw", spare, How::Name, None),
        ],
        "at an equal C the label names the shown copy's pair rather than the spare's smaller digest"
    );
}

/// `raw/S/S v01.cbz` and `raw/S/S - v01 c002.cbz` beside it, and `others`,
/// in library Manga with its matching off, derived: c002 is v01's spare by
/// its name.
fn joined_by_name(label: &str, others: &[&str]) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    for file in ["raw/S/S v01.cbz", "raw/S/S - v01 c002.cbz"]
        .iter()
        .chain(others)
    {
        crate::scan::tests::write_archive(&tree.path().join(file), 3);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        derive::shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        derive::matching_off(&conn, "Manga");
        derive::derive(&conn).expect("derives");
    }
    (tree, library)
}

/// [`joined_by_name`]'s files as its derive filed them.
fn by_name() -> [Listed; 2] {
    [
        listed("raw", "S v01.cbz", How::Name, None),
        listed("raw", "S - v01 c002.cbz", How::Name, None),
    ]
}

/// Library Manga's matching switched on, and no derive after it, so c002
/// stays where its name filed it while a library with matching on reaches it
/// and v01 alike.
fn matching_on(conn: &Connection) {
    let manga: i64 = conn
        .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
            r.get(0)
        })
        .expect("Manga");
    crate::libraries::set_match_by_content(conn, manga, true).expect("switches matching on");
}

/// c002, joined to v01 by its name, carries no pair where none is stored; nor,
/// once matching is on, where its pair at 0.95 waits on a lookup of newer
/// versions, which derive does not read.
#[test]
fn a_chapter_joined_by_its_name_carries_no_pair() {
    let (_tree, library) = joined_by_name("copies-joined-by-name", &[]);
    let conn = library.conn();
    assert_eq!(
        placements(&conn, "S v01.cbz"),
        by_name(),
        "with no pair stored"
    );

    matching_on(&conn);
    derive::volume_pair(&conn, "S - v01 c002.cbz", "S v01.cbz", 0.95, 10, 30);
    let stored = chapter_matches::pairs(&conn).expect("reads the pairs");
    let newer = stored[0].fingerprint_version + 1;
    chapter_matches::store(
        &conn,
        &stored[0].new.chapter,
        &[],
        &[],
        &chapter_matches::ChapterMark {
            reading: None,
            volumes: "volumes".to_owned(),
            libraries: None,
            fingerprint_version: newer,
            scorer_version: newer,
        },
    )
    .expect("looks c002 up again under newer versions, pairing nothing yet");
    let scored = |pairs: Vec<chapter_matches::ChapterPair>| -> Vec<(f64, u32)> {
        pairs
            .into_iter()
            .map(|pair| (pair.new.c, pair.fingerprint_version))
            .collect()
    };
    assert_eq!(
        (
            scored(chapter_matches::pairs(&conn).expect("reads the pairs")),
            scored(chapter_matches::readable(&conn).expect("reads the readable pairs")),
        ),
        (vec![(0.95, newer - 1)], vec![]),
        "the fixture: the pair waits on c002's newer lookup"
    );

    assert_eq!(
        placements(&conn, "S v01.cbz"),
        by_name(),
        "with a waiting pair at 0.95"
    );
}

/// c002, joined to v01 by its name, matching on: its pair to v01 at 0.89,
/// under the bar, labels nothing; nor does its pair at 0.95 to T's v01, a file
/// of another work in the same library, as no pair places a chapter in a work
/// through a file the work does not hold.
#[test]
fn a_pair_under_the_bar_or_to_another_work_labels_nothing() {
    let (_tree, library) = joined_by_name("copies-under-the-bar", &["raw/T/T v01.cbz"]);
    let conn = library.conn();
    matching_on(&conn);

    derive::volume_pair(&conn, "S - v01 c002.cbz", "S v01.cbz", 0.89, 10, 30);
    assert_eq!(placements(&conn, "S v01.cbz"), by_name(), "under the bar");

    derive::volume_pair(&conn, "S - v01 c002.cbz", "T v01.cbz", 0.95, 10, 30);
    assert_eq!(
        placements(&conn, "S v01.cbz"),
        by_name(),
        "to another work's file"
    );
}

/// c002, joined to v01 by its name where matching is off, beside a readable
/// pair at the bar to v01, as one left from when matching was on: no library
/// with matching on reaches either file, so its name holds it there, and its
/// card says so.
#[test]
fn a_chapter_joined_by_name_where_matching_is_off_is_not_labelled_placed() {
    let (_tree, library) = joined_by_name("copies-matching-off", &[]);
    let conn = library.conn();
    derive::volume_pair(&conn, "S - v01 c002.cbz", "S v01.cbz", 0.95, 10, 30);
    let readable: Vec<f64> = chapter_matches::readable(&conn)
        .expect("reads the readable pairs")
        .into_iter()
        .map(|pair| pair.new.c)
        .collect();
    assert_eq!(readable, [0.95], "the fixture: derive may read the pair");

    assert_eq!(placements(&conn, "S v01.cbz"), by_name());
}

/// `a_placed_chapter_shown_in_its_own_edition_carries_its_pair`'s shape across
/// libraries: v01 under `raw/`, in Manga and Shared, and c001 and its bytes
/// again under `fan/`, in Second and Shared, every library matching by
/// content, so c001's pair to v01 at 0.95 places it by its pages. With Shared's
/// matching switched off and no derive after it, Manga reaches v01 and Second
/// c001 but no one library both, so c001 carries no pair: placement takes an
/// anchor only where one library reaches its two files.
#[test]
fn a_chapter_and_its_volume_each_reached_by_another_library_are_not_labelled_placed() {
    let tree = crate::tests::tempdir("copies-two-libraries");
    for file in ["raw/S/S v01.cbz", "fan/S/S - c001.cbz"] {
        crate::scan::tests::write_archive(&tree.path().join(file), 3);
    }
    std::fs::copy(
        tree.path().join("fan/S/S - c001.cbz"),
        tree.path().join("fan/S/S - c001 (1).cbz"),
    )
    .expect("copies c001's bytes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    derive::shelved_in(&conn, tree.path(), "raw", &["Manga", "Shared"], None);
    derive::shelved_in(
        &conn,
        tree.path(),
        "fan",
        &["Second", "Shared"],
        Some("fan"),
    );
    derive::derive(&conn).expect("derives");
    derive::volume_pair(&conn, "S - c001.cbz", "S v01.cbz", 0.95, 10, 30);
    derive::derive(&conn).expect("derives");
    let shown = |placed| {
        [
            listed("fan", "S - c001 (1).cbz", How::Name, placed),
            listed("fan", "S - c001.cbz", How::Bytes, None),
        ]
    };
    assert_eq!(
        placements(&conn, "S v01.cbz"),
        shown(Some((pair_id(&conn, "S - c001.cbz", "S v01.cbz"), 0.95))),
        "the fixture: placed by its pages, Shared reaching both files"
    );

    derive::matching_off(&conn, "Shared");

    assert_eq!(
        placements(&conn, "S v01.cbz"),
        shown(None),
        "Manga reaching v01 and Second c001"
    );
}

/// v01 under `raw/`, and c001 and c002 under `fan/` (key `fan`), in library
/// Manga, derived: no pair is stored, so neither chapter is placed yet.
fn chapters_under_fan(label: &str) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    for file in [
        "raw/S/S v01.cbz",
        "fan/S/S - c001.cbz",
        "fan/S/S - c002.cbz",
    ] {
        crate::scan::tests::write_archive(&tree.path().join(file), 3);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        derive::shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        derive::shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
        derive::derive(&conn).expect("derives");
    }
    (tree, library)
}

/// [`chapters_under_fan`] with c001 and c002 placed in v01 by their pages,
/// at 0.95 and 0.93: `fan` holds the two chapters and no spare, and lists
/// its members in member order, each with the pair and C that placed it.
/// `raw`, holding v01 alone, neither a spare nor a chapter, has no entry.
#[test]
fn an_edition_of_chapters_with_no_spare_lists_its_members() {
    let (_tree, library) = chapters_under_fan("copies-chapters-no-spare");
    let conn = library.conn();
    derive::volume_pair(&conn, "S - c001.cbz", "S v01.cbz", 0.95, 10, 30);
    derive::volume_pair(&conn, "S - c002.cbz", "S v01.cbz", 0.93, 10, 30);

    derive::derive(&conn).expect("derives");

    let spares: i64 = conn
        .query_row("SELECT COUNT(*) FROM spare", [], |r| r.get(0))
        .expect("counts the spares");
    assert_eq!(spares, 0, "the fixture: no edition holds a spare");
    assert_eq!(
        placements(&conn, "S v01.cbz"),
        [
            listed(
                "fan",
                "S - c001.cbz",
                How::Name,
                Some((pair_id(&conn, "S - c001.cbz", "S v01.cbz"), 0.95))
            ),
            listed(
                "fan",
                "S - c002.cbz",
                How::Name,
                Some((pair_id(&conn, "S - c002.cbz", "S v01.cbz"), 0.93))
            ),
        ]
    );
}

/// [`chapters_under_fan`] before any pair: c001 and c002 wait in a chapter
/// entry, its `fan` edition holding them and no spare. The entry lists
/// nothing, as no page placed its chapters.
#[test]
fn a_chapter_entrys_edition_is_not_listed() {
    let (_tree, library) = chapters_under_fan("copies-chapter-entry");
    let conn = library.conn();
    let entry = work_of(&conn, "S - c001.cbz");
    let (chapter_entry, members): (bool, i64) = conn
        .query_row(
            "SELECT w.chapter_entry, COUNT(m.id) FROM work w
               JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
              WHERE w.id = ?1",
            [entry],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads the entry");
    assert_eq!(
        (chapter_entry, members),
        (true, 2),
        "the fixture: c001 and c002 wait in a chapter entry"
    );

    assert_eq!(copies_of(&conn, entry), Ok(BTreeMap::new()));
}

/// v01 under `raw/`, and c003 under `fan/` (key `fan`), whose name puts it
/// in v01, in library Manga with its matching off, derived: `fan` holds c003
/// and no spare, and is listed, as it holds a chapter, whose card carries no
/// pair, as its name alone put it there.
#[test]
fn an_edition_of_a_chapter_its_name_joined_lists_it_with_no_pair() {
    let tree = crate::tests::tempdir("copies-chapter-by-name");
    for file in ["raw/S/S v01.cbz", "fan/S/S - v01 c003.cbz"] {
        crate::scan::tests::write_archive(&tree.path().join(file), 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    derive::shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    derive::shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    derive::matching_off(&conn, "Manga");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        placements(&conn, "S v01.cbz"),
        [listed("fan", "S - v01 c003.cbz", How::Name, None)]
    );
}

/// A set of two copy editions in one work, `ja`, whose key the set keeps,
/// and `ja-2`, each holding a copy that reads a chapter and no spare, beside
/// `en`, an edition of no set holding a chapter and no spare: only `en` is
/// listed, as the set's row draws each of its copies.
#[test]
fn a_set_edition_holding_a_chapter_and_no_spare_is_not_listed() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'ja');
         INSERT INTO edition (id, work_id, key, label, copy_of)
         VALUES (70, 7, 'ja', 'Raw', NULL),
                (71, 7, 'ja-2', 'Raw', 'ja'),
                (72, 7, 'en', 'English', NULL);
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter) VALUES
           (70, 0, '/srv/raw/Foo - c001.cbz', 'd-a', 20, 1),
           (71, 0, '/srv/raw/Foo - c001 (1).cbz', 'd-b', 20, 1),
           (72, 0, '/srv/en/Foo - c001.cbz', 'd-en', 20, 1);",
    )
    .expect("seeds a set of two chapter copies beside an edition of chapters");
    let set: Vec<(String, bool)> = sets_of(&conn, 7)
        .expect("reads work 7's sets")
        .into_iter()
        .map(|(key, card)| (key, card.chapter))
        .collect();
    assert_eq!(
        set,
        [("ja".to_owned(), true), ("ja-2".to_owned(), true)],
        "the fixture: a set of two copies, each reading a chapter"
    );

    let listed: Vec<String> = copies_of(&conn, 7)
        .expect("reads work 7's copies")
        .into_keys()
        .collect();

    assert_eq!(listed, ["en"]);
}
