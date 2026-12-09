use std::collections::BTreeMap;

use rusqlite::Connection;

use super::*;
use crate::Library;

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
