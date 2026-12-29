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

    let card = |sha256: &str, path: &str, pages, height, how, pair, picked| SetCard {
        key: "ja".to_owned(),
        sha256: sha256.to_owned(),
        picked,
        chapter: false,
        path: path.to_owned(),
        pages,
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
                    200,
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
                        40,
                        Some(1500),
                        How::Content,
                        Some(Matched {
                            id: 5,
                            v: 0.93,
                            accepted: false
                        }),
                        false
                    )
                }
            ),
            (
                "ja-3".to_owned(),
                card(
                    "d-c",
                    "/srv/raw/Foo v01c.cbz",
                    190,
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
                pair: Some(Matched {
                    id: 5,
                    v: 0.97,
                    accepted: false,
                }),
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
                pair: Some(Matched {
                    id: 5,
                    v: 0.97,
                    accepted: false,
                }),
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

/// Call 9 on every row a copy pair scores: a copy, a spare, a copy edition
/// and a chapter's spare each say whether an admin accepted its pair, pairs
/// 5, 7 and 9 accepted and 6, 8 and 10 not. In work 7 each edition's shown
/// file and spare carry one pair of each, so neither half of the copies read
/// passes on one answer.
#[test]
fn copies_say_which_pair_an_admin_accepted() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub, chapter_entry)
         VALUES (7, 'k7', 'foo-1', NULL, 'Foo 1', 'rtl', 'en', 0),
                (8, 'k8', 'foo-2', NULL, 'Foo 2', 'rtl', 'ja', 0),
                (9, 'k9', 's-chapters', 1, 'Chapters', 'rtl', 'fan', 1);
         INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs, decision)
         VALUES (5, 'd-a', 'd-t', 0.97, 1, 1, 1, 1, 1, '[]', 'accepted'),
                (6, 'd-b', 'd-s', 0.96, 1, 1, 1, 1, 1, '[]', NULL),
                (7, 'd-c', 'd-u', 0.95, 1, 1, 1, 1, 1, '[]', 'accepted'),
                (8, 'd-d', 'd-v', 0.94, 1, 1, 1, 1, 1, '[]', NULL),
                (9, 'c1-a', 'c1-b', 0.93, 1, 1, 1, 1, 1, '[]', 'accepted'),
                (10, 'c2-a', 'c2-b', 0.92, 1, 1, 1, 1, 1, '[]', NULL);
         INSERT INTO edition (id, work_id, key, label, copy_of, joined_by)
         VALUES (70, 7, 'en', 'English', NULL, 5),
                (71, 7, 'fr', 'French', NULL, 6),
                (80, 8, 'ja', 'Raw', NULL, 7),
                (81, 8, 'ja-2', 'Raw', 'ja', 8),
                (90, 9, 'fan', 'Fan', NULL, NULL);
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter) VALUES
           (70, 0, '/srv/en/Foo v01.cbz', 'd-a', 200, NULL),
           (71, 0, '/srv/fr/Foo v01.cbz', 'd-b', 200, NULL),
           (80, 0, '/srv/raw/Foo v02.cbz', 'd-c', 200, NULL),
           (81, 0, '/srv/raw/Foo v02b.cbz', 'd-d', 200, NULL),
           (90, 0, '/srv/fan/S - c001 [B].cbz', 'c1-b', 10, 1),
           (90, 1, '/srv/fan/S - c002 [B].cbz', 'c2-b', 10, 1);
         INSERT INTO spare
           (edition_id, sha256, path, pages, how, pair_id, ordinal, pages_before, copy_chapter)
         VALUES
           (70, 'd-s', '/srv/scans/Foo v01.cbz', 190, 'content', 6, 0, 0, NULL),
           (71, 'd-t', '/srv/scans/Foo v01b.cbz', 190, 'content', 5, 0, 0, NULL),
           (90, 'c1-a', '/srv/fan/S - c001 [A].cbz', 10, 'content', 9, 0, 0, 1),
           (90, 'c2-a', '/srv/fan/S - c002 [A].cbz', 10, 'content', 10, 1, 10, 1);",
    )
    .expect("seeds three works, their editions, spares and pairs");
    let pair = |id: i64, v: f64, accepted: bool| Some(Matched { id, v, accepted });

    let copies: Vec<(String, String, Option<Matched>)> = copies_of(&conn, 7)
        .expect("reads work 7's copies")
        .into_iter()
        .flat_map(|(key, cards)| {
            cards
                .into_iter()
                .map(move |card| (key.clone(), card.sha256, card.pair))
        })
        .collect();
    let sets: Vec<(String, Option<Matched>)> = sets_of(&conn, 8)
        .expect("reads work 8's sets")
        .into_iter()
        .map(|(key, set)| (key, set.pair))
        .collect();
    let curation = curation_of(&conn, 9).expect("reads work 9's curation");
    let chapter_spares: Vec<(String, Option<Matched>)> = curation.editions["fan"]
        .chapters
        .as_ref()
        .expect("chapter lines")
        .iter()
        .flat_map(|chapter| &chapter.spares)
        .map(|spare| (spare.sha256.clone(), spare.pair))
        .collect();

    let keyed = |key: &str, sha: &str, pair| (key.to_owned(), sha.to_owned(), pair);
    assert_eq!(
        copies,
        [
            keyed("en", "d-a", pair(5, 0.97, true)),
            keyed("en", "d-s", pair(6, 0.96, false)),
            keyed("fr", "d-b", pair(6, 0.96, false)),
            keyed("fr", "d-t", pair(5, 0.97, true)),
        ],
        "each shown file and spare of work 7 says whether its pair is accepted"
    );
    assert_eq!(
        sets,
        [
            ("ja".to_owned(), pair(7, 0.95, true)),
            ("ja-2".to_owned(), pair(8, 0.94, false)),
        ],
        "each copy edition of work 8 says whether its pair is accepted"
    );
    assert_eq!(
        chapter_spares,
        [
            ("c1-a".to_owned(), pair(9, 0.93, true)),
            ("c2-a".to_owned(), pair(10, 0.92, false)),
        ],
        "each chapter spare of work 9 says whether its pair is accepted"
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
    derive::volume_pair(&conn, "S - c001.cbz", en, 0.97, 100, 300);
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

    derive::volume_pair(&conn, "S - c001.cbz", raw, 0.97, 100, 300);
    derive::volume_pair(&conn, "S - c001.cbz", en, 0.95, 100, 300);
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

    derive::volume_pair(&conn, "S - c001.cbz", raw, 0.95, 100, 300);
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
    derive::volume_pair(&conn, "S - c001.cbz", shown, 0.95, 100, 300);
    derive::volume_pair(&conn, "S - c001.cbz", spare, 0.95, 100, 300);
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

#[test]
fn curation_of_chapter_labels_and_shown_by_steps() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    with_an_admin(&conn);
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub, chapter_entry)
         VALUES (7, 'k7', 's-chapters', 1, 'Chapters', 'rtl', 'fan', 1);
         INSERT INTO edition (id, work_id, key, label) VALUES (70, 7, 'fan', 'Fan');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, chapter_declared, chapter_source, copy_chapter) VALUES
           (70, 0, '/srv/fan/S - c001 [B].cbz', 'c1-b', 10, NULL, NULL, 1),
           (70, 1, '/srv/fan/S - c065_extra [B].cbz', 'c65-b', 12, NULL, NULL, 1),
           (70, 2, '/srv/fan/S - c100.5 [B].cbz', 'c100-b', 8, NULL, NULL, 1),
           (70, 3, '/srv/fan/S - c182-228.cbz', 'c182', 40, NULL, NULL, 1),
           (70, 4, '/srv/fan/S (2020) Omake.cbz', 'omake', 5, NULL, NULL, 1),
           (70, 5, '/srv/fan/weird.cbz', 'hand', 6, 9.0, 'hand', 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, copy_chapter) VALUES
           (70, 'c1-a', '/srv/fan/S - c001 [A].cbz', 15, 'name', 0, 0, 1),
           (70, 'c65-a', '/srv/fan/S - c065_extra [A].cbz', 10, 'name', 1, 10, 1),
           (70, 'c100-a', '/srv/fan/S - c100.5 [A].cbz', 8, 'name', 2, 22, 1);",
    )
    .expect("seeds chapter entry");
    put_height(&conn, "c1-a", Some(1600)).expect("c1-a height");
    put_height(&conn, "c1-b", Some(1600)).expect("c1-b height");
    put_pick(&conn, "c1-b", Some(2), &[]).expect("picks c1-b over longer c1-a");

    let curation = curation_of(&conn, 7).expect("reads curation");
    assert!(curation.chapter_entry);
    let chapters = curation.editions["fan"]
        .chapters
        .as_ref()
        .expect("chapter lines");

    assert_eq!(chapters.len(), 6);
    assert_eq!(
        chapters
            .iter()
            .map(|c| c.chapter_label.as_str())
            .collect::<Vec<_>>(),
        [
            "Ch. 1",
            "Ch. 65 extra",
            "Ch. 100.5",
            "Ch. 182–228",
            "S (2020) Omake",
            "Ch. 9",
        ]
    );
    assert_eq!(
        chapters.iter().map(|c| c.start_page).collect::<Vec<_>>(),
        [0, 10, 22, 30, 70, 75]
    );
    assert_eq!(chapters[0].shown_by, Some(ShownBy::Pick));
    assert!(chapters[0].picked);
    assert_eq!(chapters[0].spares.len(), 1);
    assert_eq!(chapters[0].spares[0].sha256, "c1-a");
    assert!(chapters[0].spares[0].can_pick);

    assert_eq!(chapters[1].shown_by, Some(ShownBy::Pages));
    assert_eq!(chapters[1].spares[0].sha256, "c65-a");

    assert_eq!(chapters[2].shown_by, Some(ShownBy::Name));
    assert_eq!(chapters[2].spares[0].sha256, "c100-a");

    assert_eq!(chapters[3].shown_by, None);
    assert!(chapters.iter().all(|c| c.placement.is_none()));
}

/// c001 pairs two files of v01: all 20 of its slots with one, and 16 at a
/// higher C with the other. The label and the curation page name the first's
/// pair, as placement takes it, whether or not that is the shown copy.
#[test]
fn a_placed_chapter_names_the_file_holding_more_of_it_over_a_higher_c() {
    let (_tree, library) = derive::two_copies_of_v01("copies-placed-whole-chapter");
    let conn = library.conn();
    let (shown, spare) = ("S v01.cbz", "S v01 [scan].cbz");
    for (fuller, other) in [(shown, spare), (spare, shown)] {
        let whole = 20.0 / 21.0;
        derive::partly_paired(&conn, "S - c001.cbz", fuller, whole, (20, 21), 5);
        derive::partly_paired(&conn, "S - c001.cbz", other, 1.0, (16, 16), 12);
        derive::derive(&conn).expect("derives");

        let to_fuller = pair_id(&conn, "S - c001.cbz", fuller);
        assert!(
            placements(&conn, shown).contains(&listed(
                "fan",
                "S - c001.cbz",
                How::Name,
                Some((to_fuller, whole))
            )),
            "the label names {fuller}"
        );
        let curation = curation_of(&conn, work_of(&conn, shown)).expect("reads curation");
        let chapters = curation.editions["fan"].chapters.as_ref();
        assert_eq!(
            chapters.expect("fan's chapters")[0].placement,
            Some(ChapterPlacement::Pages {
                pair_id: to_fuller,
                c: whole,
            }),
            "the curation page names {fuller}"
        );
    }
}

#[test]
fn curation_of_cross_edition_copy_anchor_dormant_hand_and_volume_set_can_pick() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name, match_by_content) VALUES (1, 'Manga', 1);
         INSERT INTO root (id, path) VALUES (1, '/srv');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 1);
         INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry)
         VALUES (7, 'k7', 's-v01', 1, 1.0, 'S v01', 'rtl', 'raw', 0);
         INSERT INTO edition (id, work_id, key, label, copy_of) VALUES
           (70, 7, 'raw', 'Raw', NULL),
           (71, 7, 'en', 'English', NULL),
           (72, 7, 'fan', 'Fan', NULL),
           (73, 7, 'raw-2', 'Raw', 'raw');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id, copy_chapter) VALUES
           (70, 0, '/srv/raw/S v01.cbz', 'v1', 30, 1, 0),
           (71, 0, '/srv/en/S - c001 [A].cbz', 'c1-a', 10, 1, 1),
           (72, 0, '/srv/fan/S - c001 [B].cbz', 'c1-b', 10, 1, 1),
           (72, 1, '/srv/fan/S - c002.cbz', 'c2', 10, 1, 1),
           (73, 0, '/srv/raw/S - c003.cbz', 'c3', 10, 1, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, root_id, copy_chapter) VALUES
           (73, 'c3-b', '/srv/raw/S - c003b.cbz', 10, 'name', 0, 0, 1, 1);
         INSERT INTO chapter_lookup (sha256, volumes, fingerprint_version, scorer_version) VALUES
           ('c1-a', 'v', 1, 1),
           ('c1-b', 'v', 1, 1),
           ('c2', 'v', 1, 1);
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         VALUES
           (11, 'volume', 'c1-a', 'v1', 0.95, 10, 10, 10, 30, 10, 30, '[]', 1, 1),
           (12, 'same_number', 'c1-a', 'c1-b', 0.85, 10, 10, 10, 10, 10, 10, '[]', 1, 1);",
    )
    .expect("seeds cross-edition copy anchor");
    // Dormant hand placement targeting a different volume must NOT claim c2 in v01.
    crate::chapter_placements::put(&conn, "c2", "S", 9.0, None).expect("dormant placement");

    let curation = curation_of(&conn, 7).expect("reads curation");
    let fan = curation.editions["fan"]
        .chapters
        .as_ref()
        .expect("alt chapters");
    assert_eq!(
        fan[0].placement,
        Some(ChapterPlacement::CopyAnchor {
            pair_id: 11,
            c: 0.95,
        })
    );
    assert!(fan[0].can_split);
    assert_eq!(fan[0].split_pair_id, Some(11));
    assert_eq!(fan[1].placement, Some(ChapterPlacement::Name));
    assert!(!fan[1].can_undo_hand);

    // raw-2 has copy_of = 'raw', whose edition holds a volume file, so spare cannot be picked.
    let raw2 = curation.editions["raw-2"]
        .chapters
        .as_ref()
        .expect("raw-2 chapters");
    assert!(!raw2[0].spares[0].can_pick);
    assert!(curation.sets.contains_key("raw"));
    assert!(curation.sets.contains_key("raw-2"));
}

/// What work `work_id`'s panel reads: its curation view, its copies, and the
/// copy set of each `(edition, digest)` named.
fn panel(
    conn: &Connection,
    work_id: i64,
    copy_sets: &[(&str, &str)],
) -> (
    WorkCuration,
    BTreeMap<String, Vec<CopyCard>>,
    Vec<Vec<String>>,
) {
    (
        curation_of(conn, work_id).expect("reads curation"),
        copies_of(conn, work_id).expect("reads the copies"),
        copy_sets
            .iter()
            .map(|(key, sha256)| {
                chapter_copy_set_others(conn, work_id, key, sha256).expect("reads the copy set")
            })
            .collect(),
    )
}

/// S v01's panel reads only the pairs between two files S v01 holds. T v01,
/// in the same library, then gains pairs of its own and pairs between its
/// files and S's, of both kinds and from either side, all above every bar and
/// with ids below and above S's: S's panel is the same to the last field, and
/// T's reads its own.
#[test]
fn a_works_panel_is_the_same_beside_another_works_chapter_pairs() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name, match_by_content) VALUES (1, 'Manga', 1);
         INSERT INTO root (id, path) VALUES (1, '/srv');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 1);
         INSERT INTO series (id, sort_title) VALUES (1, 'S'), (2, 'T');
         INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry)
         VALUES (7, 'k7', 's-v01', 1, 1.0, 'S v01', 'rtl', 'raw', 0),
                (8, 'k8', 't-v01', 2, 1.0, 'T v01', 'rtl', 'raw', 0);
         INSERT INTO edition (id, work_id, key, label) VALUES
           (70, 7, 'raw', 'Raw'),
           (71, 7, 'en', 'English'),
           (72, 7, 'fan', 'Fan'),
           (80, 8, 'raw', 'Raw'),
           (81, 8, 'fan', 'Fan');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id, copy_chapter) VALUES
           (70, 0, '/srv/raw/S v01.cbz', 'v1', 30, 1, 0),
           (71, 0, '/srv/en/S - c001 [A].cbz', 'c1-a', 10, 1, 1),
           (72, 0, '/srv/fan/S - c001 [B].cbz', 'c1-b', 10, 1, 1),
           (72, 1, '/srv/fan/S - c002.cbz', 'c2', 10, 1, 1),
           (80, 0, '/srv/raw/T v01.cbz', 't-v1', 30, 1, 0),
           (81, 0, '/srv/fan/T - c001.cbz', 't-c1', 10, 1, 1),
           (81, 1, '/srv/fan/T - c002.cbz', 't-c2', 10, 1, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, root_id, copy_chapter) VALUES
           (72, 'c2-b', '/srv/fan/S - c002 [B].cbz', 10, 'name', 0, 10, 1, 1);
         INSERT INTO chapter_lookup (sha256, volumes, fingerprint_version, scorer_version) VALUES
           ('c1-a', 'v', 1, 1), ('c1-b', 'v', 1, 1), ('c2', 'v', 1, 1), ('c2-b', 'v', 1, 1),
           ('t-c1', 'v', 1, 1), ('t-c2', 'v', 1, 1);
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         VALUES
           (11, 'volume', 'c1-a', 'v1', 0.95, 10, 10, 10, 30, 10, 30, '[]', 1, 1),
           (12, 'same_number', 'c1-a', 'c1-b', 0.85, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (13, 'same_number', 'c2', 'c2-b', 0.8, 10, 10, 10, 10, 10, 10, '[]', 1, 1);",
    )
    .expect("seeds S v01 with its pairs, and T v01 with none");
    let copy_sets = [("fan", "c1-b"), ("fan", "c2-b"), ("en", "c1-a")];
    let before = panel(&conn, 7, &copy_sets);
    let (curation, copies, sets) = &before;
    let fan = curation.editions["fan"]
        .chapters
        .as_ref()
        .expect("fan's chapters");
    assert_eq!(
        (&fan[0].placement, &fan[1].placement),
        (
            &Some(ChapterPlacement::CopyAnchor {
                pair_id: 11,
                c: 0.95
            }),
            &Some(ChapterPlacement::Name)
        ),
        "the fixture: c1-b is placed by its copy c1-a's anchor, and c2 by its name"
    );
    let placed: Vec<(&str, Option<(i64, f64)>)> = copies
        .values()
        .flatten()
        .map(|card| (card.sha256.as_str(), card.placed))
        .collect();
    assert_eq!(
        placed,
        [
            ("c1-a", Some((11, 0.95))),
            ("c1-b", Some((12, 0.85))),
            ("c2", Some((13, 0.8))),
            ("c2-b", Some((13, 0.8))),
        ],
        "the fixture: a pair read from its chapter's side and from its other's"
    );
    assert_eq!(
        sets,
        &[vec![], vec!["c2".to_owned()], vec![]],
        "the fixture: c2-b is c2's copy in fan, and c1-a's copy sits in another edition"
    );

    conn.execute_batch(
        "INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         VALUES
           (4, 'same_number', 'c2', 't-c2', 0.99, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (5, 'volume', 't-c1', 't-v1', 0.96, 10, 10, 10, 30, 10, 30, '[]', 1, 1),
           (20, 'volume', 'c2', 't-v1', 0.99, 10, 10, 10, 30, 10, 30, '[]', 1, 1),
           (21, 'volume', 't-c1', 'v1', 0.99, 10, 10, 10, 30, 10, 30, '[]', 1, 1),
           (22, 'same_number', 'c1-b', 't-c1', 0.99, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (23, 'same_number', 't-c1', 't-c2', 0.99, 10, 10, 10, 10, 10, 10, '[]', 1, 1);",
    )
    .expect("seeds T's pairs, and pairs between T's files and S's");
    let readable: Vec<i64> = chapter_matches::readable(&conn)
        .expect("reads the readable pairs")
        .iter()
        .map(|pair| pair.id)
        .collect();
    assert_eq!(
        readable,
        [4, 5, 11, 12, 13, 20, 21, 22, 23],
        "the fixture: derive may read every pair"
    );

    assert_eq!(panel(&conn, 7, &copy_sets), before, "S v01's panel");
    let of_t = curation_of(&conn, 8).expect("reads T v01's curation");
    assert_eq!(
        of_t.editions["fan"]
            .chapters
            .as_ref()
            .expect("the chapters T's edition holds")[0]
            .placement,
        Some(ChapterPlacement::Pages {
            pair_id: 5,
            c: 0.96
        }),
        "T v01's panel reads T's own pair, not c2's or t-c1's to the other work's volume"
    );

    // Runs that do not parse fail any read of their row.
    conn.execute("UPDATE chapter_match SET runs = '?' WHERE id = 5", [])
        .expect("spoils a pair of T's");
    assert!(
        curation_of(&conn, 8).is_err(),
        "the fixture: T v01's panel reads the pair"
    );
    assert_eq!(
        panel(&conn, 7, &copy_sets),
        before,
        "S v01's panel reads no pair of another work's files"
    );
}

#[test]
fn target_volumes_excludes_missing_empty_range_and_entry_works() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'S'), (2, 'T');
         INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (1, 'Series S', 'english', 1);
         INSERT INTO work (id, content_key, slug, series_id, volume, volume_hand, volume_end, title, reading, hub, chapter_entry, missing_since) VALUES
           (1, 'k1', 's-v01', 1, 1.0, NULL, NULL, 'S v01', 'rtl', 'raw', 0, NULL),
           (2, 'k2', 's-v02', 1, 2.0, 4.0, NULL, 'S v02', 'rtl', 'raw', 0, NULL),
           (3, 'k3', 's-v03-04', 1, 3.0, NULL, 4.0, 'S v03-04', 'rtl', 'raw', 0, NULL),
           (4, 'k4', 's-chapters', 1, NULL, NULL, NULL, 'Chapters', 'rtl', 'raw', 1, NULL),
           (5, 'k5', 's-missing', 1, 5.0, NULL, NULL, 'S v05', 'rtl', 'raw', 0, '2026-01-01'),
           (6, 'k6', 's-empty', 1, 6.0, NULL, NULL, 'S v06', 'rtl', 'raw', 0, NULL),
           (7, 'k7', 't-v01', 2, 1.0, NULL, NULL, 'T v01', 'rtl', 'raw', 0, NULL);
         INSERT INTO edition (work_id, key, label) VALUES
           (1, 'raw', 'Raw'), (2, 'raw', 'Raw'), (3, 'raw', 'Raw'),
           (4, 'raw', 'Raw'), (5, 'raw', 'Raw'), (7, 'raw', 'Raw');",
    )
    .expect("seeds works");

    let targets = target_volumes(&conn, 4).expect("reads targets");
    assert_eq!(
        targets,
        [
            TargetVolume {
                series: "S".to_owned(),
                series_label: "Series S".to_owned(),
                volume: 1.0,
                title: "S v01".to_owned(),
                slug: "s-v01".to_owned(),
                same_series: true,
            },
            TargetVolume {
                series: "S".to_owned(),
                series_label: "Series S".to_owned(),
                volume: 4.0,
                title: "S v02".to_owned(),
                slug: "s-v02".to_owned(),
                same_series: true,
            },
            TargetVolume {
                series: "T".to_owned(),
                series_label: "T".to_owned(),
                volume: 1.0,
                title: "T v01".to_owned(),
                slug: "t-v01".to_owned(),
                same_series: false,
            },
        ]
    );
}

#[test]
fn curation_of_range_and_volumeless_works_report_name_without_anchor_or_hand() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name, match_by_content) VALUES (1, 'Manga', 1);
         INSERT INTO root (id, path) VALUES (1, '/srv');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 1);
         INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (id, content_key, slug, series_id, volume, volume_end, title, reading, hub, chapter_entry) VALUES
           (1, 'k1', 's-v01-02', 1, 1.0, 2.0, 'S v01-02', 'rtl', 'raw', 0),
           (2, 'k2', 's-book', 1, NULL, NULL, 'S Book', 'rtl', 'raw', 0);
         INSERT INTO edition (id, work_id, key, label) VALUES
           (10, 1, 'raw', 'Raw'),
           (11, 1, 'fan', 'Fan'),
           (20, 2, 'raw', 'Raw'),
           (21, 2, 'fan', 'Fan');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id, copy_chapter) VALUES
           (10, 0, '/srv/raw/S v01-02.cbz', 'v12', 40, 1, 0),
           (11, 0, '/srv/fan/S - c001.cbz', 'c1', 12, 1, 1),
           (20, 0, '/srv/raw/S Book.cbz', 'vbook', 40, 1, 0),
           (21, 0, '/srv/fan/S - c002.cbz', 'c2', 12, 1, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, root_id, copy_chapter) VALUES
           (10, 'c1-spare', '/srv/raw/S - c001.cbz', 12, 'name', 0, 0, 1, 1);
         INSERT INTO chapter_lookup (sha256, volumes, fingerprint_version, scorer_version) VALUES
           ('c1', 'v', 1, 1),
           ('c1-spare', 'v', 1, 1),
           ('c2', 'v', 1, 1);
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         VALUES
           (101, 'volume', 'c1', 'v12', 0.96, 12, 12, 12, 40, 12, 40, '[]', 1, 1),
           (102, 'volume', 'c1-spare', 'v12', 0.95, 12, 12, 12, 40, 12, 40, '[]', 1, 1),
           (103, 'volume', 'c2', 'vbook', 0.94, 12, 12, 12, 40, 12, 40, '[]', 1, 1);",
    )
    .expect("seeds range and volume-less works");
    crate::chapter_placements::put(&conn, "c1", "S", 1.0, None).expect("dormant placement");
    crate::chapter_placements::put(&conn, "c1-spare", "S", 1.0, None)
        .expect("dormant spare placement");

    let range = curation_of(&conn, 1).expect("reads range curation");
    let fan = range.editions["fan"]
        .chapters
        .as_ref()
        .expect("alt chapter edition");
    assert_eq!(fan[0].placement, Some(ChapterPlacement::Name));
    assert!(!fan[0].can_split);
    assert_eq!(fan[0].split_pair_id, None);
    assert!(!fan[0].can_undo_hand);
    assert_eq!(fan[0].hand_sha256, None);

    let raw = range.editions["raw"]
        .copies
        .as_ref()
        .expect("raw volume copies");
    assert_eq!(raw[1].card.sha256, "c1-spare");
    assert_eq!(raw[1].card.placed, None);
    assert_eq!(raw[1].placement, Some(ChapterPlacement::Name));
    assert!(!raw[1].can_split);
    assert_eq!(raw[1].split_pair_id, None);
    assert!(!raw[1].can_undo_hand);

    let volumeless = curation_of(&conn, 2).expect("reads volumeless curation");
    let fan_book = volumeless.editions["fan"]
        .chapters
        .as_ref()
        .expect("book alt chapters");
    assert_eq!(fan_book[0].placement, Some(ChapterPlacement::Name));
    assert!(!fan_book[0].can_split);
    assert!(!fan_book[0].can_undo_hand);
}

#[test]
fn chapter_copy_set_others_scopes_to_one_chapters_set() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name, match_by_content) VALUES (1, 'Manga', 1);
         INSERT INTO root (id, path) VALUES (1, '/srv');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 1);
         INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry)
         VALUES (7, 'k7', 's-v01', 1, 1.0, 'S v01', 'rtl', 'raw', 0);
         INSERT INTO edition (id, work_id, key, label) VALUES
           (70, 7, 'raw', 'Raw'),
           (71, 7, 'fan', 'Fan'),
           (72, 7, 'other', 'Other');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id, copy_chapter) VALUES
           (70, 0, '/srv/raw/S v01.cbz', 'v1', 40, 1, 0),
           (71, 0, '/srv/fan/S - c004 [A].cbz', 'c4-a', 10, 1, 1),
           (71, 1, '/srv/fan/S - c005 [A].cbz', 'c5-a', 12, 1, 1),
           (72, 0, '/srv/other/S - c005 [D].cbz', 'c5-d', 12, 1, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, root_id, copy_chapter) VALUES
           (71, 'c4-b', '/srv/fan/S - c004 [B].cbz', 10, 'name', 0, 0, 1, 1),
           (71, 'c5-b', '/srv/fan/S - c005 [B].cbz', 12, 'name', 1, 10, 1, 1),
           (71, 'c5-c', '/srv/fan/S - c005 [C].cbz', 12, 'name', 2, 10, 1, 1);
         INSERT INTO chapter_lookup (sha256, volumes, fingerprint_version, scorer_version) VALUES
           ('c4-a', 'v', 1, 1), ('c4-b', 'v', 1, 1),
           ('c5-a', 'v', 1, 1), ('c5-b', 'v', 1, 1), ('c5-c', 'v', 1, 1), ('c5-d', 'v', 1, 1);
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         VALUES
           (1, 'same_number', 'c4-a', 'c4-b', 0.85, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (2, 'same_number', 'c5-a', 'c5-b', 0.85, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (3, 'same_number', 'c5-a', 'c5-c', 0.82, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (4, 'same_number', 'c5-a', 'c5-d', 0.82, 10, 10, 10, 10, 10, 10, '[]', 1, 1);",
    )
    .expect("seeds multi-chapter copy sets");

    let mut c5_b_others =
        chapter_copy_set_others(&conn, 7, "fan", "c5-b").expect("reads c5-b others");
    c5_b_others.sort();
    assert_eq!(c5_b_others, ["c5-a", "c5-c"]);

    let mut c5_a_others =
        chapter_copy_set_others(&conn, 7, "fan", "c5-a").expect("reads c5-a others");
    c5_a_others.sort();
    assert_eq!(c5_a_others, ["c5-b", "c5-c"]);

    assert_eq!(
        chapter_copy_set_others(&conn, 7, "fan", "c4-b"),
        Ok(vec!["c4-a".to_owned()])
    );
    assert_eq!(
        chapter_copy_set_others(&conn, 7, "other", "c5-d"),
        Ok(vec![])
    );
}

#[test]
fn is_chapter_behind_volume_distinguishes_volume_spares_from_chapter_editions() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry)
         VALUES (7, 'k7', 's-v01', 1, 1.0, 'S v01', 'rtl', 'raw', 0);
         INSERT INTO edition (id, work_id, key, label, copy_of) VALUES
           (70, 7, 'raw', 'Raw', NULL),
           (71, 7, 'raw-2', 'Raw', 'raw'),
           (72, 7, 'fan', 'Fan', NULL);
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter) VALUES
           (70, 0, '/srv/raw/S v01.cbz', 'v1', 40, 0),
           (71, 0, '/srv/raw/S v01 c09.cbz', 'c9', 10, 1),
           (72, 0, '/srv/fan/S - c001 [A].cbz', 'c1-a', 10, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, copy_chapter) VALUES
           (70, 'v1-alt', '/srv/raw/S v01b.cbz', 40, 'name', 0, 0, 0),
           (70, 'c10', '/srv/raw/S v01 c10.cbz', 10, 'name', 1, 0, 1),
           (72, 'c1-b', '/srv/fan/S - c001 [B].cbz', 10, 'name', 0, 0, 1);",
    )
    .expect("seeds volume and chapter editions");

    assert_eq!(is_chapter_behind_volume(&conn, 7, "raw", "c10"), Ok(true));
    assert_eq!(is_chapter_behind_volume(&conn, 7, "raw-2", "c9"), Ok(true));
    assert_eq!(
        is_chapter_behind_volume(&conn, 7, "raw", "v1-alt"),
        Ok(false)
    );
    assert_eq!(is_chapter_behind_volume(&conn, 7, "fan", "c1-a"), Ok(false));
    assert_eq!(is_chapter_behind_volume(&conn, 7, "fan", "c1-b"), Ok(false));
    assert_eq!(
        is_chapter_behind_volume(&conn, 7, "raw", "missing"),
        Ok(false)
    );
}

#[test]
fn curation_of_handles_hand_placements_volume_copies_and_legacy_rows() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name, match_by_content) VALUES (1, 'Manga', 1);
         INSERT INTO root (id, path) VALUES (1, '/srv');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 1);
         INSERT INTO series (id, sort_title) VALUES (1, 'S'), (2, 'Other');
         INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry) VALUES
           (1, 'k1', 's-v01', 1, 1.0, 'S v01', 'rtl', 'raw', 0),
           (2, 'k2', 's-v01-volonly', 1, 1.0, 'S v01 only', 'rtl', 'raw', 0);
         INSERT INTO edition (id, work_id, key, label) VALUES
           (10, 1, 'raw', 'Raw'),
           (11, 1, 'fan', 'Fan'),
           (12, 1, 'behind', 'Behind'),
           (20, 2, 'raw', 'Raw');
         -- In work 1:
         -- - raw has a volume member (can_pick=true), a volume spare (can_pick=true),
         --   and a hand-placed chapter spare (can_pick=false, can_undo_hand=true).
         -- - fan uses legacy NULL copy_chapter rows (detected via seeded rules) so
         --   WorkSnapshot::load, chapter_copy_components, and WorkReach::load legacy
         --   branches all run.
         -- - behind is a chapter edition holding a non-chapter spare (copy_chapter=0),
         --   disabling picking on its chapter spare.
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id, copy_chapter) VALUES
           (10, 0, '/srv/raw/S v01.cbz', 'v1', 30, 1, 0),
           (11, 0, '/srv/fan/S - c002.cbz', 'c2-legacy', 10, 1, NULL),
           (11, 1, '/srv/fan/S - c003.cbz', 'c3', 10, 1, 1),
           (12, 0, '/srv/behind/S - c004 [A].cbz', 'c4-a', 10, 1, 1),
           (20, 0, '/srv/volonly/S v01.cbz', 'v2-only', 30, 1, 0);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, root_id, copy_chapter) VALUES
           (10, 'v1-alt', '/srv/raw/S v01b.cbz', 30, 'name', 0, 0, 1, 0),
           (10, 'c1-vol-sp', '/srv/raw/S - c001.cbz', 10, 'name', 1, 0, 1, 1),
           (11, 'c2-legacy-sp', '/srv/fan/S - c002 [Alt].cbz', 10, 'name', 0, 15, 1, NULL),
           (12, 'v-behind', '/srv/behind/S v01 extra.cbz', 30, 'name', 0, 0, 1, 0),
           (12, 'c4-b', '/srv/behind/S - c004 [B].cbz', 10, 'name', 1, 0, 1, 1),
           (20, 'v2-alt', '/srv/volonly/S v01b.cbz', 30, 'name', 0, 0, 1, 0);
         INSERT INTO chapter_lookup (sha256, volumes, fingerprint_version, scorer_version) VALUES
           ('c2-legacy', 'v', 1, 1),
           ('c2-legacy-sp', 'v', 1, 1),
           ('c3', 'v', 1, 1);
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         VALUES
           (21, 'same_number', 'c2-legacy', 'c2-legacy-sp', 0.85, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           -- Volume-kind pair pointing at a legacy chapter spare must NOT qualify c3 as Pages.
           (22, 'volume', 'c3', 'c2-legacy-sp', 0.99, 10, 10, 10, 10, 10, 10, '[]', 1, 1);",
    )
    .expect("seeds legacy and volume curation fixture");

    crate::chapter_placements::put(&conn, "c1-vol-sp", "S", 1.0, None).expect("hand places spare");
    crate::chapter_placements::put(&conn, "c2-legacy", "S", 1.0, None)
        .expect("hand places legacy member");
    // Same volume number, different series: must NOT activate on S v01.
    crate::chapter_placements::put(&conn, "c3", "Other", 1.0, None).expect("places c3 in Other");

    let cur = curation_of(&conn, 1).expect("reads curation");
    let raw = cur.editions["raw"].copies.as_ref().expect("raw copies");
    assert!(raw[0].can_pick, "shown volume copy can be picked");
    assert!(raw[1].can_pick, "volume spare copy can be picked");
    assert!(
        !raw[2].can_pick,
        "chapter spare behind volume cannot be picked"
    );
    assert_eq!(
        raw[2].placement,
        Some(ChapterPlacement::Hand {
            series: "S".to_owned(),
            volume: 1.0,
            sha256: "c1-vol-sp".to_owned(),
        })
    );
    assert!(raw[2].can_undo_hand);
    assert_eq!(raw[2].hand_sha256.as_deref(), Some("c1-vol-sp"));

    assert!(cur.editions["fan"].is_chapter_edition);
    let fan = cur.editions["fan"]
        .chapters
        .as_ref()
        .expect("fan legacy chapters");
    assert_eq!(
        fan[0].placement,
        Some(ChapterPlacement::Hand {
            series: "S".to_owned(),
            volume: 1.0,
            sha256: "c2-legacy".to_owned(),
        })
    );
    assert!(fan[0].can_undo_hand);
    assert_eq!(fan[0].hand_sha256.as_deref(), Some("c2-legacy"));
    assert_eq!(fan[0].spares[0].sha256, "c2-legacy-sp");
    assert!(
        fan[0].spares[0].can_pick,
        "legacy chapter spare does not look like a volume spare"
    );
    assert_eq!(
        fan[1].placement,
        Some(ChapterPlacement::Name),
        "wrong-series hand placement and pair against legacy chapter spare do not qualify"
    );
    assert!(!fan[1].can_undo_hand);

    let behind = cur.editions["behind"]
        .chapters
        .as_ref()
        .expect("behind chapters");
    assert!(
        !behind[0].spares[1].can_pick,
        "chapter edition holding a non-chapter spare blocks picking"
    );

    // Legacy chapter member + legacy chapter spare share a copy set.
    assert_eq!(
        chapter_copy_set_others(&conn, 1, "fan", "c2-legacy"),
        Ok(vec!["c2-legacy-sp".to_owned()])
    );

    // Work with only volume editions populates copies (none skipped as all-chapter).
    let vol_only = curation_of(&conn, 2).expect("reads volume-only curation");
    assert!(!vol_only.editions["raw"].is_chapter_edition);
    let vol_cards = vol_only.editions["raw"]
        .copies
        .as_ref()
        .expect("volume-only copies");
    assert_eq!(vol_cards.len(), 2);
    assert!(vol_cards[0].can_pick);
    assert!(vol_cards[1].can_pick);
}

#[test]
fn curation_of_numberless_label_title_guard_and_pick_precedence() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Final Chapter'), (2, '86 Chapter 1');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub, chapter_entry) VALUES
           (1, 'k1', 'final-ch', 1, 'Chapters', 'rtl', 'fan', 1),
           (2, 'k2', '86-ch', 2, 'Chapters', 'rtl', 'fan', 1);
         INSERT INTO edition (id, work_id, key, label) VALUES
           (10, 1, 'fan', 'Fan'),
           (20, 2, 'fan', 'Fan');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter) VALUES
           (10, 0, '/srv/fan/Dr. Stone Omake', 'dir-dot', 5, 1),
           (10, 1, '/srv/fan/Final Chapter 2 - c005.cbz', 'non-num', 10, 1),
           (10, 2, '/srv/fan/Final Chapter c010 [B].cbz', 'pick-m', 10, 1),
           (20, 0, '/srv/fan/86 Chapter 1 - Ch. 3-5.cbz', 'rng', 20, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, copy_chapter) VALUES
           (10, 'pick-s', '/srv/fan/Final Chapter c010 [A].cbz', 10, 'name', 0, 15, 1);",
    )
    .expect("seeds label and pick fixture");
    put_height(&conn, "pick-m", Some(1600)).expect("pick-m height");
    put_height(&conn, "pick-s", Some(1600)).expect("pick-s height");
    // Seed an older pick on the spare first, then a newer pick on the member.
    put_pick(&conn, "pick-s", None, &[]).expect("older spare pick");
    put_pick(&conn, "pick-m", None, &[]).expect("newer member pick");

    let cur1 = curation_of(&conn, 1).expect("reads work 1");
    let ch1 = cur1.editions["fan"].chapters.as_ref().expect("chapters");
    assert_eq!(ch1[0].chapter_label, "Dr. Stone Omake");
    assert_eq!(ch1[1].chapter_label, "Ch. 2");
    assert_eq!(ch1[2].shown_by, Some(ShownBy::Pick));

    let cur2 = curation_of(&conn, 2).expect("reads work 2");
    let ch2 = cur2.editions["fan"].chapters.as_ref().expect("chapters");
    assert_eq!(ch2[0].chapter_label, "Ch. 3–5");
}

#[test]
fn assign_spares_and_chapter_copy_set_others_boundaries() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name, match_by_content) VALUES (1, 'L1', 1), (2, 'L2', 1);
         INSERT INTO root (id, path) VALUES (1, '/srv/l1'), (2, '/srv/l2');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 1), (2, 2);
         INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, chapter_entry)
         VALUES (1, 'k1', 's-v01', 1, 1.0, 'S v01', 'rtl', 'raw', 0);
         INSERT INTO edition (id, work_id, key, label) VALUES
           (10, 1, 'raw', 'Raw'),
           (11, 1, 'fan', 'Fan'),
           (12, 1, 'alt', 'Alt'),
           (13, 1, 'spares-only', 'Spares'),
           (14, 1, 'mixed', 'Mixed');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id, copy_chapter) VALUES
           (10, 0, '/srv/l1/S - Ch. 1.cbz', 'vol-m', 30, 1, 0),
           (11, 0, '/srv/l1/S - c001 [A].cbz', 'c1-a', 10, 1, 1),
           (11, 1, '/srv/l1/S - c002 [A].cbz', 'c2-a', 10, 1, 1),
           (11, 2, '/srv/l1/S - c003 [Zero].cbz', 'c3-zero', 0, 1, 1),
           (11, 3, '/srv/l1/S - c004 [A].cbz', 'c4-a', 10, 1, 1),
           (12, 0, '/srv/l1/S - c004 [Alt].cbz', 'alt-c4', 10, 1, 1),
           (14, 0, '/srv/l1/S - Ch. 1.cbz', 'mix-vol', 30, 1, 0),
           (14, 1, '/srv/l1/S - c001 [Mix].cbz', 'mix-c1', 10, 1, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, root_id, copy_chapter) VALUES
           (10, 'vol-sp', '/srv/l1/S - Ch. 1 (scan).cbz', 30, 'name', 0, 0, 1, 0),
           -- Offset-grouped inside c2-a (10..20) with no content pair.
           (11, 's-mid', '/srv/l1/S - c002 [Mid].cbz', 10, 'name', 0, 15, 1, 1),
           -- Offset-grouped at c3-zero's exact 0-page offset (20) with no content pair.
           (11, 's-zero', '/srv/l1/S - c003 [Z].cbz', 5, 'name', 1, 20, 1, 1),
           -- Byte-identical spare for c2-a parked at c1-a's offset (pages_before=0).
           (11, 'c2-a', '/srv/l1/S - c002 [Alias].cbz', 10, 'bytes', 2, 0, 1, 1),
           -- Distinct digest linked to c4-a by copy component, parked at c1-a's offset (0).
           (11, 'c4-b', '/srv/l1/S - c004 [B].cbz', 10, 'name', 3, 0, 1, 1),
           -- Mismatched chapter number (Ch. 9 vs Ch. 1) with a stored same_number pair.
           (11, 'c1-diff', '/srv/l1/S - c009.cbz', 10, 'name', 4, 25, 1, 1),
           -- Same chapter number in disjoint library L2 with a stored same_number pair.
           (11, 'c1-disjoint', '/srv/l2/S - c001 [L2].cbz', 10, 'name', 5, 25, 2, 1),
           (13, 'so-c4', '/srv/l1/S - c004 [SO].cbz', 10, 'name', 0, 0, 1, 1),
           (14, 'mix-vol-sp', '/srv/l1/S - Ch. 1 (alt).cbz', 10, 'name', 0, 5, 1, 0);
         INSERT INTO chapter_lookup (sha256, volumes, fingerprint_version, scorer_version) VALUES
           ('vol-m', 'v', 1, 1), ('vol-sp', 'v', 1, 1),
           ('c1-a', 'v', 1, 1), ('c1-diff', 'v', 1, 1), ('c1-disjoint', 'v', 1, 1),
           ('c4-a', 'v', 1, 1), ('c4-b', 'v', 1, 1), ('alt-c4', 'v', 1, 1), ('so-c4', 'v', 1, 1),
           ('mix-vol', 'v', 1, 1), ('mix-vol-sp', 'v', 1, 1), ('mix-c1', 'v', 1, 1);
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, fingerprint_version, scorer_version)
         VALUES
           (1, 'same_number', 'c1-a', 'vol-m', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (2, 'same_number', 'c1-a', 'vol-sp', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (3, 'same_number', 'c1-a', 'c1-diff', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (4, 'same_number', 'c1-a', 'c1-disjoint', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (5, 'same_number', 'c4-a', 'c4-b', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (6, 'same_number', 'alt-c4', 'c4-a', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (7, 'same_number', 'c4-a', 'so-c4', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (8, 'same_number', 'mix-c1', 'mix-vol', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1),
           (9, 'same_number', 'mix-c1', 'mix-vol-sp', 0.90, 10, 10, 10, 10, 10, 10, '[]', 1, 1);",
    )
    .expect("seeds spare assignment and component boundaries");

    let cur = curation_of(&conn, 1).expect("reads curation");
    let fan = cur.editions["fan"].chapters.as_ref().expect("alt chapters");
    let spares_of_ch =
        |idx: usize| -> Vec<&str> { fan[idx].spares.iter().map(|s| s.sha256.as_str()).collect() };
    assert_eq!(spares_of_ch(0), Vec::<&str>::new());
    assert_eq!(spares_of_ch(1), ["s-mid", "c2-a"]);
    assert_eq!(spares_of_ch(2), ["s-zero"]);
    assert_eq!(spares_of_ch(3), ["c4-b", "c1-diff", "c1-disjoint"]);

    assert_eq!(
        chapter_copy_set_others(&conn, 1, "fan", "c1-a"),
        Ok(vec![]),
        "non-chapter copies, mismatched chapter numbers, and disjoint libraries do not link"
    );
    let mut c2_others =
        chapter_copy_set_others(&conn, 1, "fan", "c2-a").expect("reads c2-a copy set");
    c2_others.sort();
    assert_eq!(c2_others, ["s-mid"]);
    assert_eq!(
        chapter_copy_set_others(&conn, 1, "fan", "s-mid"),
        Ok(vec!["c2-a".to_owned()])
    );
    assert_eq!(
        chapter_copy_set_others(&conn, 1, "fan", "alt-c4"),
        Ok(vec![]),
        "digest absent from requested edition with members returns empty"
    );
    assert_eq!(
        chapter_copy_set_others(&conn, 1, "spares-only", "c4-a"),
        Ok(vec![]),
        "digest absent from spares-only edition returns empty"
    );
    assert_eq!(
        chapter_copy_set_others(&conn, 1, "mixed", "mix-c1"),
        Ok(vec![]),
        "non-chapter member and non-chapter spare in the same edition must not enter chapter copy components"
    );
}

#[test]
fn curation_of_between_volume_work_omits_name_placement_and_excludes_from_target_volumes() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'S');
         INSERT INTO work (
           id, content_key, slug, series_id, volume, volume_hand, volume_end,
           title, reading, hub, chapter_entry,
           between_volume, between_side, between_order, between_extra, between_end
         ) VALUES
           (1, 'k1', 's-v14', 1, 14.0, NULL, NULL, 'S v14', 'rtl', 'raw', 0,
            NULL, NULL, NULL, 0, NULL),
           (7, 'k7', 's-extra-100-5', 1, NULL, 14.0, NULL, 'Extra 100.5', 'rtl', 'fan', 0,
            14.0, 1, 100.5, 1, NULL);
         INSERT INTO edition (id, work_id, key, label) VALUES
           (10, 1, 'raw', 'Raw'),
           (70, 7, 'fan', 'Fan');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter) VALUES
           (10, 0, '/srv/raw/S v14.cbz', 'v14', 100, 0),
           (70, 0, '/srv/fan/S - c100.5 [A].cbz', 'c100-5-a', 10, 1);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, copy_chapter) VALUES
           (70, 'c100-5-b', '/srv/fan/S - c100.5 [B].cbz', 10, 'name', 0, 0, 1);",
    )
    .expect("seeds between-volume work");

    let curation = curation_of(&conn, 7).expect("reads curation");
    assert!(!curation.chapter_entry);
    assert_eq!(curation.between_volume, Some(14.0));
    assert_eq!(curation.between_side, Some(1));
    assert_eq!(curation.between_order, Some(100.5));
    assert!(curation.between_extra);
    assert_eq!(curation.between_end, None);

    let chapters = curation.editions["fan"]
        .chapters
        .as_ref()
        .expect("chapter lines");
    assert_eq!(chapters.len(), 1);
    assert_eq!(chapters[0].placement, None);
    assert_eq!(chapters[0].spares.len(), 1);
    assert!(chapters[0].spares[0].can_pick);

    assert_eq!(
        is_chapter_behind_volume(&conn, 7, "fan", "c100-5-a"),
        Ok(false)
    );
    let targets = target_volumes(&conn, 7).expect("reads targets");
    assert_eq!(
        targets.iter().map(|t| t.slug.as_str()).collect::<Vec<_>>(),
        ["s-v14"]
    );

    // Even if a between-volume set holds a non-chapter spare, the guard keeps
    // its chapters from reporting as behind a whole-volume file.
    conn.execute(
        "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, copy_chapter)
         VALUES (70, 'v14-spare', '/srv/fan/S v14.cbz', 100, 'name', 1, 0, 0)",
        [],
    )
    .expect("seeds non-chapter spare");
    assert_eq!(
        is_chapter_behind_volume(&conn, 7, "fan", "c100-5-a"),
        Ok(false)
    );
}
