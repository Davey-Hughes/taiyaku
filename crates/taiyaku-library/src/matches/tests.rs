use std::collections::{BTreeSet, HashMap, HashSet};

use rusqlite::Connection;
use taiyaku_core::{Direction, PageRange};

use super::*;
use crate::test_support::plant_root;
use crate::{Library, libraries};

/// The fingerprint layout these tests plant and ask under.
const VERSION: u32 = 3;

fn range(start: u32, end: u32) -> PageRange {
    PageRange::new(start, end)
}

/// A pair at `v` whose two sides differ in every figure that has one, so a
/// figure left on the wrong side when the pair is turned round shows.
fn a_pair(sha_a: &str, sha_b: &str, v: f64) -> NewPair {
    NewPair {
        sha_a: sha_a.to_owned(),
        sha_b: sha_b.to_owned(),
        v,
        long_paired: 36,
        a_slots: 40,
        b_slots: 44,
        a_pages: 38,
        b_pages: 41,
        floor: Some(0.25),
        runs: vec![(range(0, 9), range(2, 11)), (range(12, 30), range(15, 33))],
    }
}

fn lookup_rows(conn: &Connection) -> Vec<(String, u32, u32)> {
    conn.prepare(
        "SELECT sha256, fingerprint_version, scorer_version FROM match_lookup ORDER BY sha256",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect()
    })
    .expect("reads the lookup rows")
}

/// A pass may name either side first; the row puts the smaller digest first,
/// and every figure that belongs to a side goes with it.
#[test]
fn a_pair_is_stored_once_with_the_smaller_digest_first() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();

    store(&conn, &[a_pair("d-b", "d-a", 0.93)], "d-b", VERSION, 1).expect("stores");

    let stored = pairs(&conn).expect("reads the pairs");
    assert_eq!(stored.len(), 1, "one row: {stored:?}");
    let pair = &stored[0].new;
    assert_eq!(pair.sha_a, "d-a", "the smaller digest is a");
    assert_eq!(pair.sha_b, "d-b", "the larger digest is b");
    assert_eq!(
        (pair.a_slots, pair.b_slots),
        (44, 40),
        "the slot counts go with their digests"
    );
    assert_eq!(
        (pair.a_pages, pair.b_pages),
        (41, 38),
        "the page counts go with their digests"
    );
    assert_eq!(
        pair.runs[0],
        (range(2, 11), range(0, 9)),
        "the first run goes from d-a's pages to d-b's"
    );
    assert_eq!(
        pair.runs[1],
        (range(15, 33), range(12, 30)),
        "the second run goes from d-a's pages to d-b's"
    );
    assert_eq!(pair.runs.len(), 2, "no run is added or lost");
    assert_eq!(pair.v, 0.93, "V belongs to neither side");
    assert_eq!(pair.long_paired, 36, "nor do the long paired slots");
    assert_eq!(pair.floor, Some(0.25), "nor does the floor");
    assert_eq!(stored[0].state, State::Scored, "a stored pair is scored");
    assert_eq!(
        scored(&conn),
        Ok(HashSet::from([("d-a".to_owned(), "d-b".to_owned())])),
        "the pair reads as scored, smaller digest first"
    );

    store(&conn, &[a_pair("d-a", "d-b", 0.99)], "d-a", VERSION, 1).expect("stores again");

    assert_eq!(
        pairs(&conn).expect("reads the pairs"),
        stored,
        "the pair named the other way round adds no row and changes none"
    );
}

/// A pair under the floor is a caller's mistake, refused whole; a file whose
/// every pair fell under it is still marked looked up, so it is not looked up
/// again.
#[test]
fn store_refuses_a_pair_under_the_floor_and_writes_nothing() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();

    let refused = store(&conn, &[a_pair("d-a", "d-b", 0.5999)], "d-a", 2, 5)
        .expect_err("a pair under the floor is refused");
    assert!(
        refused.contains("d-a") && refused.contains("d-b"),
        "the refusal names the pair: {refused}"
    );
    assert_eq!(pairs(&conn), Ok(Vec::new()), "no pair is stored");
    assert_eq!(lookup_rows(&conn), Vec::new(), "nor is the lookup mark");

    store(&conn, &[a_pair("d-a", "d-c", 0.6)], "d-a", 2, 5).expect("a pair at the floor");
    store(&conn, &[], "d-z", 2, 5).expect("a file whose every pair fell under the floor");

    let stored = pairs(&conn).expect("reads the pairs");
    assert_eq!(stored.len(), 1, "one pair: {stored:?}");
    assert_eq!(
        (
            stored[0].new.sha_a.as_str(),
            stored[0].new.sha_b.as_str(),
            stored[0].new.v
        ),
        ("d-a", "d-c", 0.6),
        "the pair at the floor is stored"
    );
    assert_eq!(
        lookup_rows(&conn),
        [("d-a".to_owned(), 2, 5), ("d-z".to_owned(), 2, 5)],
        "each file looked up is marked, with the fingerprint and scorer versions"
    );
    assert_eq!(
        looked_up(&conn, 2, 5),
        Ok(HashMap::from([
            ("d-a".to_owned(), None),
            ("d-z".to_owned(), None)
        ])),
        "and reads as looked up, saying nothing of what its lookup read"
    );
}

/// A copy's lookup stores its pairs with no mark, and its set's closing
/// stores its pairs with several marks; a pair under the floor refuses the
/// whole store, every mark included.
#[test]
fn store_marking_stores_pairs_with_no_mark_or_with_several() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let named = |a: &str, b: &str| (a.to_owned(), b.to_owned());

    store_marking(&conn, &[a_pair("d-b", "d-a", 0.9)], &[], VERSION, 2)
        .expect("stores with no mark");
    assert_eq!(
        (scored(&conn), lookup_rows(&conn)),
        (Ok(HashSet::from([named("d-a", "d-b")])), Vec::new()),
        "the pair is stored and no file is marked"
    );

    let refused = store_marking(
        &conn,
        &[a_pair("d-a", "d-c", 0.9), a_pair("d-b", "d-c", 0.5999)],
        &[("d-a", None), ("d-b", None)],
        VERSION,
        1,
    )
    .expect_err("a pair under the floor is refused");
    assert!(
        refused.contains("d-b") && refused.contains("d-c"),
        "the refusal names the pair: {refused}"
    );
    assert_eq!(
        (scored(&conn), lookup_rows(&conn)),
        (Ok(HashSet::from([named("d-a", "d-b")])), Vec::new()),
        "the refusal stores neither the pair at the floor nor a mark"
    );

    store_marking(
        &conn,
        &[a_pair("d-c", "d-b", 0.9)],
        &[("d-a", None), ("d-b", None)],
        VERSION,
        2,
    )
    .expect("stores with two marks");
    assert_eq!(
        scored(&conn),
        Ok(HashSet::from([named("d-a", "d-b"), named("d-b", "d-c")])),
        "the new pair is stored beside the first, smaller digest first"
    );
    assert_eq!(
        lookup_rows(&conn),
        vec![
            ("d-a".to_owned(), VERSION, 2),
            ("d-b".to_owned(), VERSION, 2)
        ],
        "each file named is marked under the versions given"
    );
}

/// Each mark reads back with what its lookup read, its set's other copies and
/// its range, a single volume with no copies included, and a mark [`store`]
/// wrote with nothing; marking a file again replaces what it read.
#[test]
fn a_mark_reads_back_with_the_set_and_shape_its_lookup_read() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let alone = Under {
        copies: Vec::new(),
        range: None,
    };
    let ranged = Under {
        copies: Vec::new(),
        range: Some((1.0, 3.0)),
    };
    let copied = Under {
        copies: vec!["d-c".to_owned(), "d-d".to_owned()],
        range: None,
    };
    store_marking(
        &conn,
        &[],
        &[
            ("d-a", Some(&ranged)),
            ("d-b", Some(&copied)),
            ("d-c", Some(&alone)),
        ],
        VERSION,
        1,
    )
    .expect("marks three");
    store(&conn, &[], "d-e", VERSION, 1).expect("marks one saying nothing");
    let read = |pairs: [(&str, Option<&Under>); 4]| -> HashMap<String, Option<Under>> {
        (pairs.into_iter())
            .map(|(digest, under)| (digest.to_owned(), under.cloned()))
            .collect()
    };
    assert_eq!(
        looked_up(&conn, VERSION, 1),
        Ok(read([
            ("d-a", Some(&ranged)),
            ("d-b", Some(&copied)),
            ("d-c", Some(&alone)),
            ("d-e", None)
        ])),
        "each mark with what its lookup read"
    );

    store_marking(
        &conn,
        &[],
        &[("d-a", Some(&copied)), ("d-e", Some(&ranged))],
        VERSION,
        1,
    )
    .expect("marks two again");
    assert_eq!(
        looked_up(&conn, VERSION, 1),
        Ok(read([
            ("d-a", Some(&copied)),
            ("d-b", Some(&copied)),
            ("d-c", Some(&alone)),
            ("d-e", Some(&ranged))
        ])),
        "marking again replaces what each read"
    );
}

/// A mark of other versions says nothing of what its lookup read, so its file
/// is due again under a new print or scorer. It is still listed, so the mark
/// of a file taking no part is still forgotten.
#[test]
fn a_mark_of_other_versions_says_nothing() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let copied = Under {
        copies: vec!["d-z".to_owned()],
        range: Some((1.0, 3.0)),
    };
    for (digest, fingerprint_version, scorer_version) in
        [("d-a", VERSION, 1), ("d-b", 1, 1), ("d-c", VERSION, 2)]
    {
        store_marking(
            &conn,
            &[],
            &[(digest, Some(&copied))],
            fingerprint_version,
            scorer_version,
        )
        .expect("marks it");
    }
    let read = |pairs: [(&str, Option<&Under>); 3]| -> HashMap<String, Option<Under>> {
        (pairs.into_iter())
            .map(|(digest, under)| (digest.to_owned(), under.cloned()))
            .collect()
    };

    assert_eq!(
        looked_up(&conn, VERSION, 1),
        Ok(read([("d-a", Some(&copied)), ("d-b", None), ("d-c", None)])),
        "under these versions, the marks of another print and another scorer say nothing"
    );
    assert_eq!(
        looked_up(&conn, 1, 1),
        Ok(read([("d-a", None), ("d-b", Some(&copied)), ("d-c", None)])),
        "under the first print, its mark alone says what its lookup read"
    );
}

/// The pairs stored under the versions asked, split or not, are the pairs a
/// lookup under them need not score again; a pair of another print or
/// scorer is not among them, split or not, and [`scored`] still lists every
/// pair.
#[test]
fn current_lists_only_the_pairs_of_these_versions() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let named = |a: &str, b: &str| (a.to_owned(), b.to_owned());
    for (a, b, fingerprint_version, scorer_version) in [
        ("d-a", "d-b", VERSION, 1),
        ("d-a", "d-c", 1, 1),
        ("d-a", "d-d", VERSION, 2),
        ("d-b", "d-c", VERSION, 1),
        ("d-c", "d-d", 1, 1),
    ] {
        store_marking(&conn, &[a_pair(a, b, 0.9)], &[], VERSION, 1).expect("stores");
        // Set by hand, so each row holds the versions this test means
        // whatever a store writes.
        conn.execute(
            "UPDATE content_match SET fingerprint_version = ?3, scorer_version = ?4
              WHERE sha_a = ?1 AND sha_b = ?2",
            rusqlite::params![a, b, fingerprint_version, scorer_version],
        )
        .expect("plants the pair's versions");
    }
    conn.execute(
        "UPDATE content_match SET state = 'split' WHERE sha_a IN ('d-b', 'd-c')",
        [],
    )
    .expect("splits one of these versions and one of the first print");

    assert_eq!(
        current(&conn, VERSION, 1),
        Ok(HashSet::from([named("d-a", "d-b"), named("d-b", "d-c")])),
        "the pairs of these versions, the split one included, and not the first print's split one"
    );
    assert_eq!(
        current(&conn, 1, 1),
        Ok(HashSet::from([named("d-a", "d-c"), named("d-c", "d-d")])),
        "under the first print, its pairs, its split one included"
    );
    assert_eq!(
        scored(&conn),
        Ok(HashSet::from([
            named("d-a", "d-b"),
            named("d-a", "d-c"),
            named("d-a", "d-d"),
            named("d-b", "d-c"),
            named("d-c", "d-d")
        ])),
        "every pair, whatever its versions"
    );
}

/// The versions of an earlier build: the first print and scorer. The rule
/// tests store under [`VERSION`] and scorer 1, so a row planted under these
/// is of other versions.
const EARLIER: (u32, u32) = (1, 1);

/// The id of a pair between `a` and `b` at `v`, `a` the smaller, stored
/// under `versions` with no mark.
fn stored_under(conn: &Connection, a: &str, b: &str, v: f64, versions: (u32, u32)) -> i64 {
    store_marking(conn, &[a_pair(a, b, v)], &[], versions.0, versions.1).expect("stores");
    conn.query_row(
        "SELECT id FROM content_match WHERE sha_a = ?1 AND sha_b = ?2",
        [a, b],
        |r| r.get(0),
    )
    .expect("the pair")
}

/// `a` and `b` scored again at `v` with every other figure moved too, so a
/// row that kept any of [`a_pair`]'s shows.
fn scored_again(a: &str, b: &str, v: f64) -> NewPair {
    NewPair {
        long_paired: 30,
        a_slots: 41,
        b_slots: 45,
        a_pages: 39,
        b_pages: 42,
        floor: Some(0.3),
        runs: vec![(range(1, 20), range(3, 22))],
        ..a_pair(a, b, v)
    }
}

/// A stored pair as the version rule touches it: its id, its figures, its
/// versions, and its Split as `(state, split_by, split_at, split_group)`.
#[derive(Clone, Debug, PartialEq)]
struct Row {
    id: i64,
    pair: NewPair,
    versions: (u32, u32),
    split: (String, Option<i64>, Option<String>, Option<i64>),
}

/// The row between `a` and `b`, `a` the smaller, or `None` where none is.
fn row(conn: &Connection, a: &str, b: &str) -> Option<Row> {
    let pair = (pairs(conn).expect("reads the pairs").into_iter())
        .find(|pair| (pair.new.sha_a.as_str(), pair.new.sha_b.as_str()) == (a, b))?;
    let (versions, split) = conn
        .query_row(
            "SELECT fingerprint_version, scorer_version, state, split_by, split_at, split_group
               FROM content_match WHERE id = ?1",
            [pair.id],
            |r| {
                Ok((
                    (r.get(0)?, r.get(1)?),
                    (r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?),
                ))
            },
        )
        .expect("reads the row");
    Some(Row {
        id: pair.id,
        pair: pair.new,
        versions,
        split,
    })
}

/// A row the version rule wrote: `pair` under this module's versions, under
/// `id`, not split.
fn rescored(id: i64, pair: NewPair) -> Row {
    Row {
        id,
        pair,
        versions: (VERSION, 1),
        split: ("scored".to_owned(), None, None, None),
    }
}

/// An edition of a work of its own joined by pair `id`, as a derive joins
/// one through it; answers the edition.
fn joined_by(conn: &Connection, id: i64) -> i64 {
    let work = plant_work(
        conn,
        &format!("joined-{id}"),
        Some(1.0),
        "rtl",
        None,
        1,
        &[],
    );
    conn.query_row(
        "UPDATE edition SET joined_by = ?1 WHERE work_id = ?2 RETURNING id",
        [id, work],
        |r| r.get(0),
    )
    .expect("joins the edition")
}

/// The pair that joins `edition`, if one does.
fn joins(conn: &Connection, edition: i64) -> Option<i64> {
    conn.query_row(
        "SELECT joined_by FROM edition WHERE id = ?1",
        [edition],
        |r| r.get(0),
    )
    .expect("reads the edition")
}

/// Pair `id` split by admin 4, as a Split sets it.
fn split(conn: &Connection, id: i64) {
    conn.execute(
        "INSERT OR IGNORE INTO user (id, name, password_hash) VALUES (4, 'admin', 'x')",
        [],
    )
    .expect("an admin");
    assert_eq!(
        set_state(conn, &[id], State::Split, Some(4)),
        Ok(1),
        "splits the pair"
    );
}

/// A pair stored reads as current under the versions it was stored under,
/// and under no other, so a lookup under them does not score it again.
#[test]
fn a_new_pair_is_stored_under_the_versions_given() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();

    store_marking(
        &conn,
        &[a_pair("d-b", "d-a", 0.9)],
        &[("d-a", None)],
        VERSION,
        2,
    )
    .expect("stores");

    assert_eq!(
        (
            current(&conn, VERSION, 2),
            current(&conn, EARLIER.0, EARLIER.1)
        ),
        (
            Ok(HashSet::from([("d-a".to_owned(), "d-b".to_owned())])),
            Ok(HashSet::new())
        ),
        "the pair is current under the versions given, and not under the first"
    );
}

/// A pair scored again under other versions than its row's takes the new
/// figures and versions into the same row, whichever version moved, so the
/// editions it joins stay joined by it; it then reads as current.
#[test]
fn a_pair_of_another_version_takes_the_new_score_in_place() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let print = stored_under(&conn, "d-a", "d-b", 0.95, EARLIER);
    let scorer = stored_under(&conn, "d-a", "d-c", 0.95, (VERSION, 2));

    store_marking(
        &conn,
        &[
            scored_again("d-b", "d-a", 0.7),
            scored_again("d-a", "d-c", 0.9),
        ],
        &[("d-a", None)],
        VERSION,
        1,
    )
    .expect("stores");

    assert_eq!(
        row(&conn, "d-a", "d-b"),
        Some(rescored(print, scored_again("d-b", "d-a", 0.7).turned())),
        "the first print's row takes the new score, turned, in place"
    );
    assert_eq!(
        row(&conn, "d-a", "d-c"),
        Some(rescored(scorer, scored_again("d-a", "d-c", 0.9))),
        "the other scorer's row takes the new score in place"
    );
    assert_eq!(
        (
            pairs(&conn).map(|pairs| pairs.len()),
            current(&conn, VERSION, 1)
        ),
        (
            Ok(2),
            Ok(HashSet::from([
                ("d-a".to_owned(), "d-b".to_owned()),
                ("d-a".to_owned(), "d-c".to_owned())
            ]))
        ),
        "no row is added, and both read as current"
    );
}

/// A row already of these versions is left as stored when its pair is scored
/// again, and stays when both its files are marked and its pair is not among
/// those stored: a lookup under these versions skips it. A row of the first
/// print beside it takes the new score.
#[test]
fn a_pair_of_the_current_versions_is_left_as_stored() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    stored_under(&conn, "d-a", "d-b", 0.95, (VERSION, 1));
    let earlier = stored_under(&conn, "d-a", "d-c", 0.95, EARLIER);
    let before = row(&conn, "d-a", "d-b");
    let marked = [("d-a", None), ("d-b", None), ("d-c", None)];

    store_marking(
        &conn,
        &[
            scored_again("d-a", "d-b", 0.7),
            scored_again("d-a", "d-c", 0.7),
        ],
        &marked,
        VERSION,
        1,
    )
    .expect("stores");

    assert_eq!(
        row(&conn, "d-a", "d-b"),
        before,
        "the current row as stored"
    );
    assert_eq!(
        row(&conn, "d-a", "d-c"),
        Some(rescored(earlier, scored_again("d-a", "d-c", 0.7))),
        "the first print's row takes the new score"
    );

    store_marking(&conn, &[], &marked[..2], VERSION, 1).expect("marks both again");

    assert_eq!(
        row(&conn, "d-a", "d-b"),
        before,
        "the current row stays when both its files are marked without it"
    );
}

/// A join holds through a new print (the owner's ruling): a joined row scored
/// again under the bar keeps its row as stored, old figures and versions,
/// and its edition stays joined. An unjoined row beside it takes the score.
#[test]
fn a_joined_pair_scored_again_under_the_bar_keeps_its_row() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let joined = stored_under(&conn, "d-a", "d-b", 0.95, EARLIER);
    let edition = joined_by(&conn, joined);
    let free = stored_under(&conn, "d-a", "d-c", 0.95, EARLIER);
    let before = row(&conn, "d-a", "d-b");

    store_marking(
        &conn,
        &[
            scored_again("d-a", "d-b", 0.7),
            scored_again("d-a", "d-c", 0.7),
        ],
        &[("d-a", None)],
        VERSION,
        1,
    )
    .expect("stores");

    assert_eq!(
        (row(&conn, "d-a", "d-b"), joins(&conn, edition)),
        (before, Some(joined)),
        "the joined row as stored, and its edition still joined by it"
    );
    assert_eq!(
        row(&conn, "d-a", "d-c"),
        Some(rescored(free, scored_again("d-a", "d-c", 0.7))),
        "the unjoined row takes the new score"
    );
}

/// A joined row scored again exactly at the bar takes the new score in place,
/// so the join it carries holds under the same id.
#[test]
fn a_joined_pair_scored_again_at_the_bar_keeps_its_id() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let joined = stored_under(&conn, "d-a", "d-b", 0.95, EARLIER);
    let edition = joined_by(&conn, joined);

    store_marking(
        &conn,
        &[scored_again("d-a", "d-b", BAR)],
        &[("d-a", None)],
        VERSION,
        1,
    )
    .expect("stores");

    assert_eq!(
        (row(&conn, "d-a", "d-b"), joins(&conn, edition)),
        (
            Some(rescored(joined, scored_again("d-a", "d-b", BAR))),
            Some(joined)
        ),
        "the new score in the same row, and the edition joined by it"
    );
}

/// A joined row neither lookup stored again, both its files marked under
/// these versions, stays as stored with its edition joined: only a Split
/// takes a joined pair apart. An unjoined row beside it goes.
#[test]
fn a_joined_pair_under_the_floor_keeps_its_row_when_its_files_are_marked() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let joined = stored_under(&conn, "d-a", "d-b", 0.95, EARLIER);
    let edition = joined_by(&conn, joined);
    stored_under(&conn, "d-a", "d-c", 0.95, EARLIER);
    let before = row(&conn, "d-a", "d-b");

    store_marking(
        &conn,
        &[],
        &[("d-a", None), ("d-b", None), ("d-c", None)],
        VERSION,
        1,
    )
    .expect("marks the three");

    assert_eq!(
        (row(&conn, "d-a", "d-b"), joins(&conn, edition)),
        (before, Some(joined)),
        "the joined row as stored, and its edition still joined by it"
    );
    assert_eq!(row(&conn, "d-a", "d-c"), None, "the unjoined row goes");
}

/// A split row scored again takes the new figures and versions and stays
/// split, who split it, when and with what all kept: only Undo lifts a Split.
#[test]
fn a_split_pair_scored_again_stays_split() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = stored_under(&conn, "d-a", "d-b", 0.95, EARLIER);
    split(&conn, id);
    let before = row(&conn, "d-a", "d-b").expect("the split row");
    assert_eq!(
        (before.split.0.as_str(), before.split.1, before.split.3),
        ("split", Some(4), Some(id)),
        "the fixture: split by admin 4, in its own group"
    );

    store_marking(
        &conn,
        &[scored_again("d-a", "d-b", 0.7)],
        &[("d-a", None)],
        VERSION,
        1,
    )
    .expect("stores");

    assert_eq!(
        row(&conn, "d-a", "d-b"),
        Some(Row {
            id,
            pair: scored_again("d-a", "d-b", 0.7),
            versions: (VERSION, 1),
            split: before.split,
        }),
        "the new score in the same row, still split as it was"
    );
}

/// A split row neither lookup stored again, both its files marked under
/// these versions, stays as stored, so the Split stands. An unsplit row
/// beside it goes.
#[test]
fn a_split_pair_never_scored_again_stays() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = stored_under(&conn, "d-a", "d-b", 0.95, EARLIER);
    split(&conn, id);
    stored_under(&conn, "d-a", "d-c", 0.95, EARLIER);
    let before = row(&conn, "d-a", "d-b");

    store_marking(
        &conn,
        &[],
        &[("d-a", None), ("d-b", None), ("d-c", None)],
        VERSION,
        1,
    )
    .expect("marks the three");

    assert_eq!(row(&conn, "d-a", "d-b"), before, "the split row as stored");
    assert_eq!(row(&conn, "d-a", "d-c"), None, "the unsplit row goes");
}

/// A stale row, neither split nor joined, stays while one of its files is
/// marked under these versions, the other's mark of the first print, of
/// another scorer, or missing, and goes once both are, whichever side is
/// marked second. A row of this print and another scorer is stale too.
#[test]
fn a_stale_pair_goes_once_both_its_files_are_marked_and_not_before() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    stored_under(&conn, "d-a", "d-b", 0.95, EARLIER);
    stored_under(&conn, "d-b", "d-c", 0.95, EARLIER);
    stored_under(&conn, "d-c", "d-d", 0.95, (VERSION, 2));
    store_marking(&conn, &[], &[("d-a", None)], EARLIER.0, EARLIER.1)
        .expect("marks d-a under the first print");
    store_marking(&conn, &[], &[("d-c", None)], VERSION, 2)
        .expect("marks d-c under another scorer");
    let rows = || {
        (
            row(&conn, "d-a", "d-b"),
            row(&conn, "d-b", "d-c"),
            row(&conn, "d-c", "d-d"),
        )
    };
    let before = rows();

    store_marking(&conn, &[], &[("d-b", None)], VERSION, 1).expect("marks d-b");

    assert_eq!(
        rows(),
        before,
        "with d-b alone marked under these versions, every row stays"
    );

    store_marking(&conn, &[], &[("d-a", None)], VERSION, 1).expect("marks d-a");

    assert_eq!(
        rows(),
        (None, before.1.clone(), before.2.clone()),
        "d-a and d-b go, marked a side second; the others stay"
    );

    store_marking(&conn, &[], &[("d-c", None)], VERSION, 1).expect("marks d-c");

    assert_eq!(
        rows(),
        (None, None, before.2),
        "d-b and d-c go, marked b side second; d-c and d-d stay"
    );

    store_marking(&conn, &[], &[("d-d", None)], VERSION, 1).expect("marks d-d");

    assert_eq!(
        rows(),
        (None, None, None),
        "d-c and d-d, of another scorer, go once both are marked"
    );
}

/// Pair `id` decided by admin 4, as an Accept or a Dismiss writes it.
fn decide(conn: &Connection, id: i64, decision: Decision) {
    conn.execute(
        "INSERT OR IGNORE INTO user (id, name, password_hash) VALUES (4, 'admin', 'x')",
        [],
    )
    .expect("an admin");
    assert_eq!(
        conn.execute(
            "UPDATE content_match
                SET decision = ?1, decided_by = 4, decided_at = '2026-12-20 09:00:00'
              WHERE id = ?2",
            rusqlite::params![decision.as_str(), id],
        ),
        Ok(1),
        "decides pair {id}"
    );
}

/// `(decision, decided_by, decided_at)` of pair `id` as stored.
fn decided(conn: &Connection, id: i64) -> (Option<String>, Option<i64>, Option<String>) {
    conn.query_row(
        "SELECT decision, decided_by, decided_at FROM content_match WHERE id = ?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )
    .expect("reads the decision")
}

/// Each stored value reads as its own decision, and no decision as none, so
/// a read that took one value for another, or a decision for none, fails one
/// of the three.
#[test]
fn pairs_reads_each_decision() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let open = stored_under(&conn, "d-a", "d-b", 0.7, (VERSION, 1));
    let accepted = stored_under(&conn, "d-a", "d-c", 0.7, (VERSION, 1));
    let dismissed = stored_under(&conn, "d-a", "d-d", 0.7, (VERSION, 1));
    decide(&conn, accepted, Decision::Accepted);
    decide(&conn, dismissed, Decision::Dismissed);

    let read: Vec<(i64, Option<Decision>)> = pairs(&conn)
        .expect("reads the pairs")
        .into_iter()
        .map(|pair| (pair.id, pair.decision))
        .collect();

    assert_eq!(
        read,
        [
            (open, None),
            (accepted, Some(Decision::Accepted)),
            (dismissed, Some(Decision::Dismissed)),
        ],
        "each pair reads the decision stored on it"
    );
}

/// The V from which two files are one volume was measured. It moves only with
/// a new measurement.
#[test]
fn the_volume_bar_is_the_measured_one() {
    let server = BAR;
    assert_eq!(
        server.to_bits(),
        0.87_f64.to_bits(),
        "BAR is {server}: it was measured as 0.87, and moves only with a new measurement"
    );
}

/// The C from which a stretch of a pack counts was measured. It moves only
/// with a new measurement.
#[test]
fn the_pack_bar_is_the_measured_one() {
    let server = PACK_BAR;
    assert_eq!(
        server.to_bits(),
        0.495_655_848_546_315_06_f64.to_bits(),
        "PACK_BAR is {server}: it was measured as 0.49565584854631506, and moves only with a new measurement"
    );
}

/// Spec §2: a pair counts at the bar from V `BAR` itself, or below it when
/// an admin accepted it; a dismissal lifts nothing.
#[test]
fn at_bar_is_the_bar_or_an_accept() {
    let pair = |v: f64, decision: Option<Decision>| Pair {
        id: 1,
        new: a_pair("d-a", "d-b", v),
        state: State::Scored,
        decision,
    };

    assert_eq!(
        [
            pair(0.87, None).at_bar(),
            pair(0.869, None).at_bar(),
            pair(0.70, Some(Decision::Accepted)).at_bar(),
            pair(0.70, Some(Decision::Dismissed)).at_bar(),
        ],
        [true, false, true, false],
        "at the bar undecided, under it undecided, accepted under it, dismissed under it"
    );
}

/// A decision, like a Split, is an admin's and outlives a print: rows of
/// another version that no lookup stored again go once both their files are
/// marked only while undecided. Each row's other file is marked first, so
/// marking `d-x` is what deletes, and all three rows meet that test alike.
#[test]
fn a_decided_row_survives_the_delete_of_other_versions() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    stored_under(&conn, "d-a", "d-x", 0.7, (VERSION, 1));
    let accepted = stored_under(&conn, "d-b", "d-x", 0.7, (VERSION, 1));
    let dismissed = stored_under(&conn, "d-c", "d-x", 0.7, (VERSION, 1));
    decide(&conn, accepted, Decision::Accepted);
    decide(&conn, dismissed, Decision::Dismissed);
    store_marking(
        &conn,
        &[],
        &[("d-a", None), ("d-b", None), ("d-c", None)],
        VERSION,
        2,
    )
    .expect("marks each partner under version 2");
    let rows = || {
        (
            row(&conn, "d-a", "d-x"),
            row(&conn, "d-b", "d-x"),
            row(&conn, "d-c", "d-x"),
        )
    };
    let before = rows();
    assert!(
        before.0.is_some(),
        "the fixture: marking the partners alone deletes nothing"
    );

    store_marking(&conn, &[], &[("d-x", None)], VERSION, 2).expect("marks d-x under version 2");

    assert_eq!(
        rows(),
        (None, before.1, before.2),
        "the undecided row goes; the accepted and the dismissed rows stay as stored"
    );
    assert_eq!(
        (decided(&conn, accepted).0, decided(&conn, dismissed).0),
        (Some("accepted".to_owned()), Some("dismissed".to_owned())),
        "each keeps its decision"
    );
}

/// The re-score of a decided row takes the new figures in place and keeps
/// the row, so the decision, who made it and when all stand on the new V.
#[test]
fn a_rescore_in_place_keeps_the_decision() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = stored_under(&conn, "d-a", "d-b", 0.70, (VERSION, 1));
    decide(&conn, id, Decision::Accepted);
    let before = decided(&conn, id);

    store_marking(
        &conn,
        &[scored_again("d-a", "d-b", 0.72)],
        &[("d-a", None)],
        VERSION,
        2,
    )
    .expect("stores under version 2");

    let stored = pairs(&conn).expect("reads the pairs");
    assert_eq!(
        stored
            .iter()
            .map(|pair| (pair.id, pair.new.v, pair.decision))
            .collect::<Vec<_>>(),
        [(id, 0.72, Some(Decision::Accepted))],
        "the same row, at the new V, still accepted"
    );
    assert_eq!(
        decided(&conn, id),
        before,
        "who accepted it and when are kept"
    );
    assert_eq!(before.1, Some(4), "the fixture: accepted by admin 4");
}

/// A stored range that ends before it starts is refused when read, on either
/// side alone, so a check that let one good side vouch for the other fails
/// one of the two.
#[test]
fn a_run_backwards_on_either_side_is_refused_when_read() {
    for (runs, side) in [("[[9,0,2,11]]", "a"), ("[[0,9,11,2]]", "b")] {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        store(&conn, &[a_pair("d-a", "d-b", 0.93)], "d-a", VERSION, 1).expect("stores");
        conn.execute("UPDATE content_match SET runs = ?1", [runs])
            .expect("the backwards run");

        let refused = pairs(&conn).expect_err("a backwards run is refused");

        assert!(refused.contains("runs backwards"), "{side} side: {refused}");
    }
}

/// `(state, split_by, split_at is set)` of each pair, by id.
fn marks(conn: &Connection) -> Vec<(i64, String, Option<i64>, bool)> {
    conn.prepare("SELECT id, state, split_by, split_at IS NOT NULL FROM content_match ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .expect("reads the marks")
}

/// A Split says who kept the pair apart and when; a second Split of a pair
/// already split changes neither; Undo clears both.
#[test]
fn set_state_records_who_and_undo_clears_it() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash) VALUES (4, 'admin', 'x'), (5, 'other', 'x');",
    )
    .expect("two admins");
    store(
        &conn,
        &[a_pair("d-a", "d-b", 0.93), a_pair("d-a", "d-c", 0.91)],
        "d-a",
        VERSION,
        1,
    )
    .expect("stores two pairs");
    let ids: Vec<i64> = pairs(&conn)
        .expect("reads the pairs")
        .iter()
        .map(|pair| pair.id)
        .collect();
    let [split, kept] = ids[..] else {
        panic!("two pairs: {ids:?}");
    };

    assert_eq!(
        set_state(&conn, &[split], State::Split, Some(4)),
        Ok(1),
        "one pair split"
    );
    assert_eq!(
        marks(&conn),
        [
            (split, "split".to_owned(), Some(4), true),
            (kept, "scored".to_owned(), None, false)
        ],
        "the split pair names its admin and a time; the other is untouched"
    );
    assert_eq!(
        pairs(&conn).expect("reads the pairs")[0].state,
        State::Split,
        "and reads as split"
    );

    assert_eq!(
        set_state(&conn, &[split], State::Split, Some(5)),
        Ok(0),
        "a pair already split is not split again"
    );
    assert_eq!(
        marks(&conn)[0],
        (split, "split".to_owned(), Some(4), true),
        "it keeps who split it"
    );

    assert_eq!(
        set_state(&conn, &[split, 999], State::Scored, None),
        Ok(1),
        "one pair undone"
    );
    assert_eq!(
        marks(&conn),
        [
            (split, "scored".to_owned(), None, false),
            (kept, "scored".to_owned(), None, false)
        ],
        "undo clears who and when"
    );
}

/// A Split's pairs carry the pair it named, so Undo of any of them finds them
/// all; a second Split's pairs are found apart from the first's, and a pair
/// no Split set apart is found alone.
#[test]
fn a_splits_pairs_are_found_together_and_apart_from_another_splits() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    store(
        &conn,
        &[
            a_pair("d-a", "d-b", 0.93),
            a_pair("d-a", "d-c", 0.91),
            a_pair("d-a", "d-d", 0.89),
            a_pair("d-a", "d-e", 0.88),
        ],
        "d-a",
        VERSION,
        1,
    )
    .expect("stores four pairs");
    let ids: Vec<i64> = pairs(&conn)
        .expect("reads the pairs")
        .iter()
        .map(|pair| pair.id)
        .collect();
    let [ab, ac, ad, ae] = ids[..] else {
        panic!("four pairs: {ids:?}");
    };
    let groups = |conn: &Connection| -> Vec<Option<i64>> {
        conn.prepare("SELECT split_group FROM content_match ORDER BY id")
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .expect("reads the groups")
    };

    assert_eq!(
        (
            set_state(&conn, &[ac, ab], State::Split, None),
            set_state(&conn, &[ad], State::Split, None)
        ),
        (Ok(2), Ok(1)),
        "a Split naming (a, c) that sets (a, b) apart with it, and one of (a, d)"
    );
    assert_eq!(
        groups(&conn),
        [Some(ac), Some(ac), Some(ad), None],
        "each pair carries the pair its Split named"
    );
    assert_eq!(
        [ab, ac, ad, ae].map(|id| split_together(&conn, id).expect("reads")),
        [vec![ab, ac], vec![ab, ac], vec![ad], vec![ae]],
        "the first Split's pairs are found together, the second's alone, a pair not split alone"
    );

    let undone = split_together(&conn, ab).expect("reads");
    assert_eq!(set_state(&conn, &undone, State::Scored, None), Ok(2));
    assert_eq!(
        (marks(&conn), groups(&conn)),
        (
            vec![
                (ab, "scored".to_owned(), None, false),
                (ac, "scored".to_owned(), None, false),
                (ad, "split".to_owned(), None, true),
                (ae, "scored".to_owned(), None, false),
            ],
            vec![None, None, Some(ad), None]
        ),
        "undoing the first Split leaves the second's pair split"
    );
}

/// One work holds o, f and r, pairwise at the bar, (o, r) at exactly 0.87,
/// beside three more pairs of r's: one under the bar, one already split and
/// one with a file on another work. A Split of r on (f, r) sets apart (f, r)
/// and (o, r) alone, of f on it (f, r) and (f, o); a pair not naming the
/// file, or no pair, sets apart nothing.
#[test]
fn a_split_sets_apart_each_pair_at_the_bar_tying_the_file_to_its_work() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    let digests = ["d-o", "d-f", "d-r", "d-u", "d-s"];
    plant_work(&conn, "triangle", Some(1.0), "rtl", None, 1, &digests);
    plant_work(&conn, "elsewhere", Some(1.0), "rtl", None, 1, &["d-x"]);
    let stored = |a: &str, b: &str, v: f64| {
        store(&conn, &[a_pair(a, b, v)], a, VERSION, 1).expect("stores");
        conn.query_row(
            "SELECT id FROM content_match WHERE sha_a = ?1 AND sha_b = ?2",
            [a, b],
            |r| r.get::<_, i64>(0),
        )
        .expect("the pair")
    };
    let f_r = stored("d-f", "d-r", 0.95);
    let o_r = stored("d-o", "d-r", 0.87);
    let f_o = stored("d-f", "d-o", 0.93);
    stored("d-r", "d-u", 0.86);
    let r_s = stored("d-r", "d-s", 0.95);
    stored("d-r", "d-x", 0.95);
    conn.execute(
        "UPDATE content_match SET state = 'split' WHERE id = ?1",
        [r_s],
    )
    .expect("splits (r, s)");

    assert_eq!(
        splits_for(&conn, f_r, "d-r"),
        Ok(Some(vec![f_r, o_r])),
        "r on (f, r)"
    );
    assert_eq!(
        splits_for(&conn, f_r, "d-f"),
        Ok(Some(vec![f_r, f_o])),
        "f on (f, r)"
    );
    assert_eq!(
        splits_for(&conn, f_o, "d-r"),
        Ok(None),
        "(f, o) does not name r"
    );
    assert_eq!(splits_for(&conn, 999, "d-r"), Ok(None), "no pair is 999");
}

/// The volume a Split keeps a work apart from carries its range's end, so the
/// panel names a range by both its ends and not as its first volume.
#[test]
fn a_pair_kept_apart_names_the_other_works_range() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    let first = plant_work(&conn, "first", Some(1.0), "rtl", None, 1, &["d-first"]);
    let range = plant_work(&conn, "range", Some(1.0), "rtl", None, 1, &["d-range"]);
    conn.execute("UPDATE work SET volume_end = 3 WHERE id = ?1", [range])
        .expect("makes it a range");
    store(
        &conn,
        &[a_pair("d-first", "d-range", 0.95)],
        "d-first",
        VERSION,
        1,
    )
    .expect("stores the pair");
    conn.execute("UPDATE content_match SET state = 'split'", [])
        .expect("splits it");

    let named = |work: i64| -> Vec<(String, Option<f64>, Option<f64>)> {
        super::marks(&conn, work)
            .expect("reads the marks")
            .kept_apart
            .into_iter()
            .map(|kept| (kept.slug, kept.volume, kept.volume_end))
            .collect()
    };

    assert_eq!(
        (named(first), named(range)),
        (
            vec![("range".to_owned(), Some(1.0), Some(3.0))],
            vec![("first".to_owned(), Some(1.0), None)]
        ),
        "each side names the other, the range by both its ends"
    );
}

/// A work at `volume` reading `reading` in `series`, with one edition whose
/// members hold `digests`, each under directory `root`. Answers the work's id.
fn plant_work(
    conn: &Connection,
    name: &str,
    volume: Option<f64>,
    reading: &str,
    series: Option<i64>,
    root: i64,
    digests: &[&str],
) -> i64 {
    conn.execute(
        "INSERT INTO work (content_key, slug, title, reading, hub, volume, series_id)
         VALUES (?1, ?1, ?1, ?2, 'en', ?3, ?4)",
        rusqlite::params![name, reading, volume, series],
    )
    .unwrap_or_else(|e| panic!("plants work {name}: {e}"));
    let work = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO edition (work_id, key, label) VALUES (?1, 'en', 'en')",
        [work],
    )
    .unwrap_or_else(|e| panic!("plants {name}'s edition: {e}"));
    let edition = conn.last_insert_rowid();
    for (ordinal, digest) in (0_i64..).zip(digests) {
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
             VALUES (?1, ?2, ?3, ?3, 3, ?4)",
            rusqlite::params![edition, ordinal, digest, root],
        )
        .unwrap_or_else(|e| panic!("plants {digest}: {e}"));
    }
    work
}

/// A fingerprint row for `digest`, its prints the digest's own bytes so each
/// file's are its own.
fn plant_prints(conn: &Connection, digest: &str, version: u32, outcome: &str) {
    conn.execute(
        "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
         VALUES (?1, ?2, ?3, 3, ?4)",
        rusqlite::params![digest, version, outcome, digest.as_bytes()],
    )
    .unwrap_or_else(|e| panic!("plants {digest}'s prints: {e}"));
}

/// Eight files, each kept out by one condition alone or let in; a range
/// book takes part with its range's end. `/srv/raw` is
/// in a library switched off; `d-copy`'s primary sits there, and its copy in
/// `/srv/copies`, recorded only as a `member_root` row, is what reaches it.
#[test]
fn participants_are_sole_members_of_volumed_works_with_whole_prints_a_matching_library_reaches() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let volumes = plant_root(&conn, 1, "/srv/volumes");
    let raw = plant_root(&conn, 2, "/srv/raw");
    let copies = plant_root(&conn, 3, "/srv/copies");
    libraries::set_match_by_content(&conn, raw, false).expect("switches /srv/raw's library off");
    conn.execute(
        "INSERT INTO series (id, sort_title) VALUES (9, 'Alpha')",
        [],
    )
    .expect("a series");

    let alone = plant_work(&conn, "alone", Some(1.0), "rtl", Some(9), 1, &["d-alone"]);
    plant_work(
        &conn,
        "two",
        Some(2.0),
        "rtl",
        None,
        1,
        &["d-two-1", "d-two-2"],
    );
    plant_work(&conn, "unnumbered", None, "rtl", None, 1, &["d-unnumbered"]);
    plant_work(&conn, "partial", Some(4.0), "rtl", None, 1, &["d-partial"]);
    plant_work(&conn, "older", Some(5.0), "rtl", None, 1, &["d-older"]);
    plant_work(&conn, "off", Some(6.0), "rtl", None, 2, &["d-off"]);
    let range = plant_work(&conn, "range", Some(8.0), "rtl", None, 1, &["d-range"]);
    conn.execute("UPDATE work SET volume_end = 10.0 WHERE id = ?1", [range])
        .expect("makes it a range book of volumes 8 to 10");
    let with_copy = plant_work(&conn, "with_copy", Some(7.5), "ltr", None, 2, &["d-copy"]);
    conn.execute(
        "INSERT INTO member_root (member_id, root_id)
         SELECT id, 3 FROM member WHERE sha256 = 'd-copy'",
        [],
    )
    .expect("records d-copy's copy under /srv/copies");
    for digest in [
        "d-alone",
        "d-two-1",
        "d-two-2",
        "d-unnumbered",
        "d-off",
        "d-copy",
        "d-range",
    ] {
        plant_prints(&conn, digest, VERSION, "whole");
    }
    plant_prints(&conn, "d-partial", VERSION, "partial");
    plant_prints(&conn, "d-older", VERSION - 1, "whole");

    let taking_part = participants(&conn, VERSION).expect("lists the participants");

    let named = |digest: &str| taking_part.iter().find(|p| p.sha256 == digest);
    for (digest, why) in [
        ("d-two-1", "a member of an edition of two"),
        ("d-two-2", "the other member of that edition"),
        ("d-unnumbered", "a work with no volume"),
        ("d-partial", "a file read in part"),
        ("d-older", "prints of another layout"),
        ("d-off", "a directory only a switched-off library reaches"),
    ] {
        assert_eq!(named(digest), None, "{digest} takes no part: {why}");
    }
    assert_eq!(
        named("d-alone"),
        Some(&Participant {
            sha256: "d-alone".to_owned(),
            prints: b"d-alone".to_vec(),
            work_id: alone,
            set_key: "en".to_owned(),
            series_id: Some(9),
            volume: 1.0,
            volume_end: None,
            reading: Direction::RightToLeft,
            libraries: BTreeSet::from([volumes]),
        }),
        "d-alone takes part: the only member, numbered, read whole, reached"
    );
    assert_eq!(
        named("d-copy"),
        Some(&Participant {
            sha256: "d-copy".to_owned(),
            prints: b"d-copy".to_vec(),
            work_id: with_copy,
            set_key: "en".to_owned(),
            series_id: None,
            volume: 7.5,
            volume_end: None,
            reading: Direction::LeftToRight,
            libraries: BTreeSet::from([copies]),
        }),
        "d-copy takes part through its copy's directory, and only its library"
    );
    assert_eq!(
        named("d-range"),
        Some(&Participant {
            sha256: "d-range".to_owned(),
            prints: b"d-range".to_vec(),
            work_id: range,
            set_key: "en".to_owned(),
            series_id: None,
            volume: 8.0,
            volume_end: Some(10.0),
            reading: Direction::RightToLeft,
            libraries: BTreeSet::from([volumes]),
        }),
        "d-range takes part with its range's end"
    );
    let order: Vec<&str> = taking_part.iter().map(|p| p.sha256.as_str()).collect();
    assert_eq!(order, ["d-alone", "d-copy", "d-range"], "by digest");
}

/// A hand volume number on a chapter entry only places it in its series: its
/// one chapter takes no part in volume matching, while the volume beside it
/// does.
#[test]
fn a_hand_numbered_chapter_entrys_chapter_takes_no_part() {
    let dir = crate::tests::tempdir("participants-hand-numbered-entry");
    let s = dir.path().join("S");
    crate::scan::tests::write_archive(&s.join("S - v01.cbz"), 3);
    crate::scan::tests::write_archive(&s.join("S - c010.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = crate::scan::add_root(&conn, dir.path()).expect("adds the directory");
    crate::scan::scan_root(&conn, &root).expect("walks it");
    crate::derive::derive(&conn).expect("derives");
    let entry: i64 = conn
        .query_row("SELECT id FROM work WHERE chapter_entry = 1", [], |r| {
            r.get(0)
        })
        .expect("the fixture: one entry");
    let mut doc = crate::librarydoc::of(&conn, entry).expect("projects");
    doc.volume = Some(2.0);
    crate::librarydoc::apply(&conn, entry, &doc).expect("applies the hand number");
    crate::derive::derive(&conn).expect("derives again");
    let digest_of = |volume: f64, entry: bool| -> String {
        conn.query_row(
            "SELECT m.sha256 FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              WHERE w.volume = ?1 AND w.chapter_entry = ?2",
            rusqlite::params![volume, entry],
            |r| r.get(0),
        )
        .unwrap_or_else(|e| panic!("the fixture: volume {volume}'s one file: {e}"))
    };
    let (volume, chapter) = (digest_of(1.0, false), digest_of(2.0, true));
    for digest in [&volume, &chapter] {
        plant_prints(&conn, digest, VERSION, "whole");
    }

    let taking_part: Vec<String> = participants(&conn, VERSION)
        .expect("lists the participants")
        .into_iter()
        .map(|p| p.sha256)
        .collect();

    assert_eq!(taking_part, [volume], "volume 1 alone, not the entry");
}

/// A chapter placed in a volume's work, alone in its edition there, is a
/// chapter by its own reading (`copy_chapter`): it takes no part as a volume,
/// where a lookup of another copy of it would find it among the volumes it
/// asks. The volume's own file beside it does.
#[test]
fn a_chapter_alone_in_its_edition_of_a_volume_work_takes_no_part_as_a_volume() {
    let dir = crate::tests::tempdir("participants-placed-chapter");
    let s = dir.path().join("S");
    crate::scan::tests::write_archive(&s.join("S - v02.cbz"), 3);
    crate::scan::tests::write_archive(&s.join("S - c006.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = crate::scan::add_root(&conn, dir.path()).expect("adds the directory");
    crate::scan::scan_root(&conn, &root).expect("walks it");
    crate::derive::derive(&conn).expect("derives");
    let path = |name: &str| s.join(name).to_string_lossy().into_owned();
    let (volume_work, volume): (i64, String) = conn
        .query_row(
            "SELECT e.work_id, m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path = ?1",
            [path("S - v02.cbz")],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the fixture: v02 is a member");
    conn.execute(
        "INSERT INTO edition (work_id, key, label, kind) VALUES (?1, 'fan', 'fan', 'fan')",
        [volume_work],
    )
    .expect("adds an edition to v02's work");
    let fan = conn.last_insert_rowid();
    assert_eq!(
        conn.execute(
            "UPDATE member SET edition_id = ?1, ordinal = 0, copy_chapter = 1 WHERE path = ?2",
            rusqlite::params![fan, path("S - c006.cbz")],
        ),
        Ok(1),
        "places c006 in v02's work"
    );
    let held: Vec<(String, String, Option<bool>, String)> = conn
        .prepare(
            "SELECT e.key, m.path, m.copy_chapter, m.sha256 FROM member m
               JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map([volume_work], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
            })?
            .collect()
        })
        .expect("reads v02's work");
    let chapter = held
        .iter()
        .find(|(key, ..)| key == "fan")
        .map(|(.., digest)| digest.clone())
        .expect("the fixture: the alt edition holds c006");
    assert_eq!(
        held,
        [
            (
                "fan".to_owned(),
                path("S - c006.cbz"),
                Some(true),
                chapter.clone()
            ),
            (
                "raw".to_owned(),
                path("S - v02.cbz"),
                Some(false),
                volume.clone()
            ),
        ],
        "the fixture: v02's work holds raw = [v02] and fan = [c006], c006 a chapter"
    );
    for digest in [&volume, &chapter] {
        plant_prints(&conn, digest, VERSION, "whole");
    }

    let taking_part: Vec<(String, i64, String)> = participants(&conn, VERSION)
        .expect("lists the participants")
        .into_iter()
        .map(|p| (p.sha256, p.work_id, p.set_key))
        .collect();

    assert_eq!(
        taking_part,
        [(volume, volume_work, "raw".to_owned())],
        "v02's own file alone, not the chapter placed beside it"
    );
}

/// The lookup and the pair store know a file by its digest, so bytes two
/// members hold take part once, as the first member's.
#[test]
fn a_digest_two_members_hold_takes_part_once() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    let first = plant_work(&conn, "first", Some(1.0), "rtl", None, 1, &["d-twice"]);
    plant_work(&conn, "second", Some(2.0), "rtl", None, 1, &["d-twice"]);
    plant_prints(&conn, "d-twice", VERSION, "whole");

    let taking_part = participants(&conn, VERSION).expect("lists the participants");

    let found: Vec<(&str, i64)> = taking_part
        .iter()
        .map(|p| (p.sha256.as_str(), p.work_id))
        .collect();
    assert_eq!(
        found,
        [("d-twice", first)],
        "once, with the first member's work"
    );
}

/// O401: Task 6's layouts, Foo v01's bytes again under another directory, and
/// one volume's bytes under another series' name. After a scan's derive no
/// digest is held by two members: the same bytes are one member and a spare,
/// or a copy, so `participants` never has two members of a digest to choose
/// between.
#[test]
fn no_scan_leaves_one_digest_in_two_members() {
    let dir = crate::tests::tempdir("matches-one-member-per-digest");
    let (one, other) = (dir.path().join("one"), dir.path().join("other"));
    let write = crate::scan::tests::write_archive;
    let copy = |from: &std::path::Path, to: &std::path::Path| {
        std::fs::create_dir_all(to.parent().expect("a parent")).expect("mkdir");
        std::fs::copy(from, to).expect("copies");
    };
    let foo = one.join("Foo");
    write(&foo.join("Foo v01.cbz"), 3);
    copy(&foo.join("Foo v01.cbz"), &foo.join("Foo v01 again.cbz"));
    copy(
        &foo.join("Foo v01.cbz"),
        &other.join("Foo").join("Foo v01.cbz"),
    );
    write(&foo.join("Foo v02.cbz"), 5);
    write(&foo.join("Foo v02 c09.cbz"), 3);
    write(&foo.join("Foo v02 c10.cbz"), 3);
    write(&foo.join("Foo v03 c09.cbz"), 3);
    copy(
        &foo.join("Foo v03 c09.cbz"),
        &foo.join("Foo v03 c09 (1).cbz"),
    );
    write(&foo.join("Foo v03 c10.cbz"), 2);
    write(&one.join("Qux").join("Qux v05.cbz"), 4);
    copy(
        &one.join("Qux").join("Qux v05.cbz"),
        &one.join("Baz").join("Baz v06.cbz"),
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    for at in [&one, &other] {
        let root = crate::scan::add_root(&conn, at).expect("adds");
        crate::scan::scan_root(&conn, &root).expect("scans");
    }

    crate::derive::derive(&conn).expect("derives");

    let counts = |sql: &str| -> Vec<i64> {
        conn.prepare(sql)
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .expect(sql)
    };
    assert_eq!(
        counts("SELECT count(*) FROM member GROUP BY sha256 HAVING count(*) > 1"),
        Vec::<i64>::new(),
        "no digest in two members"
    );
    assert_eq!(
        (
            counts("SELECT count(*) FROM spare WHERE how = 'bytes'"),
            counts("SELECT count(*) FROM member_root GROUP BY member_id HAVING count(*) > 1"),
        ),
        (vec![3], vec![2]),
        "three spares by bytes, and Foo v01's member under both directories"
    );
}

/// O401's other half: a document imported over a scanned volume that lists its
/// archive in a second edition beside its hub. It lands on the scanned work,
/// whose directory the second member is restored under, and the scan's next
/// derive leaves both standing: two members hold the digest, each its
/// edition's only member, and it takes part once, as the first's.
#[test]
fn a_document_listing_a_scanned_archive_in_two_editions_takes_part_once() {
    let dir = crate::tests::tempdir("matches-document-lists-twice");
    let archive = dir.path().join("Foo").join("Foo v01.cbz");
    crate::scan::tests::write_archive(&archive, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = crate::scan::add_root(&conn, dir.path()).expect("adds");
    crate::scan::scan_root(&conn, &root).expect("scans");
    crate::derive::derive(&conn).expect("derives");
    let (work, key, digest): (i64, String, String) = conn
        .query_row(
            "SELECT e.work_id, e.key, m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("the fixture: one member");
    plant_prints(&conn, &digest, VERSION, "whole");
    let member = format!(
        r#"{{"path":"{}","sha256":"{digest}","pages":3}}"#,
        archive.display()
    );
    let json = format!(
        r#"{{"taiyaku":1,"work":{{"title":"Foo v01","reading":"rtl"}},
            "editions":{{"{key}":{{"label":"Raw","members":[{member}]}},
                         "en":{{"label":"English","members":[{member}]}}}},
            "hub":"{key}","alignments":[]}}"#
    );
    let doc = taiyaku_core::Sidecar::from_json(&json).expect("the document parses");
    let sidecar = dir.path().join("Foo v01.json");
    std::fs::write(&sidecar, &json).expect("writes the document");
    let landed = crate::import::sidecar(&conn, &doc, &sidecar).expect("imports");
    crate::derive::derive(&conn).expect("derives again, as a scan's end does");

    let holders: Vec<(i64, String, i64, i64)> = conn
        .prepare(
            "SELECT e.work_id, e.key,
                    (SELECT count(*) FROM member o WHERE o.edition_id = e.id),
                    (SELECT count(*) FROM member_root mr WHERE mr.member_id = m.id)
               FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.sha256 = ?1 ORDER BY e.key",
        )
        .and_then(|mut stmt| {
            stmt.query_map([&digest], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
            })?
            .collect()
        })
        .expect("reads the members holding the digest");
    let taking_part: Vec<(String, i64)> = participants(&conn, VERSION)
        .expect("lists the participants")
        .into_iter()
        .map(|p| (p.sha256, p.work_id))
        .collect();
    assert_eq!(
        (landed, holders, taking_part),
        (
            work,
            vec![(work, "en".to_owned(), 1, 1), (work, key, 1, 1)],
            vec![(digest, work)]
        ),
        "the document lands on the scanned work; each edition's one member holds the digest under its directory; it takes part once"
    );
}

/// Each directory a library with matching on reaches, with every such
/// library: a nested directory the outer library's walk reaches is the outer
/// library's too, and a library switched off reaches nothing.
#[test]
fn reach_names_each_directory_with_the_matching_libraries_that_reach_it() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let outer = plant_root(&conn, 1, "/srv/manga");
    let inner = plant_root(&conn, 2, "/srv/manga/raw");
    let off = plant_root(&conn, 3, "/srv/off");
    libraries::set_match_by_content(&conn, off, false).expect("switches /srv/off's library off");

    let reached = reach(&conn).expect("reads the reach");

    assert_eq!(
        reached.get(&1),
        Some(&BTreeSet::from([outer])),
        "/srv/manga"
    );
    assert_eq!(
        reached.get(&2),
        Some(&BTreeSet::from([outer, inner])),
        "/srv/manga/raw, by its own library and the outer one's walk"
    );
    assert_eq!(reached.get(&3), None, "/srv/off, whose only library is off");
}

/// Spares of work `work`'s one edition, found by content, holding `digests`
/// under directory `root`.
fn plant_spares(conn: &Connection, work: i64, root: i64, digests: &[&str]) {
    for (ordinal, digest) in (0_i64..).zip(digests) {
        conn.execute(
            "INSERT INTO spare (edition_id, sha256, root_id, path, pages, how, ordinal)
             SELECT id, ?2, ?3, ?2, 3, 'content', ?4 FROM edition WHERE work_id = ?1",
            rusqlite::params![work, digest, root, ordinal],
        )
        .unwrap_or_else(|e| panic!("plants spare {digest}: {e}"));
    }
}

/// The id of a pair stored between `a` and `b` at `v`, `a` the smaller.
fn stored_pair(conn: &Connection, a: &str, b: &str, v: f64) -> i64 {
    store(conn, &[a_pair(a, b, v)], a, VERSION, 1).expect("stores");
    conn.query_row(
        "SELECT id FROM content_match WHERE sha_a = ?1 AND sha_b = ?2",
        [a, b],
        |r| r.get(0),
    )
    .expect("the pair")
}

/// Spec §2: a Split sets apart the accepted pairs that would join the file
/// again, as it sets apart those at the bar. One work holds r and its mates:
/// a Split of r on (f, r) names (a, r) at the bar and (b, r) at 0.70
/// accepted, not (c, r) at 0.70 open nor (d, r) at 0.70 dismissed.
#[test]
fn a_split_sets_apart_the_accepted_pairs_that_would_rejoin() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    plant_work(
        &conn,
        "triangle",
        Some(1.0),
        "rtl",
        None,
        1,
        &["d-a", "d-b", "d-c", "d-d", "d-f", "d-r"],
    );
    let f_r = stored_pair(&conn, "d-f", "d-r", 0.95);
    let a_r = stored_pair(&conn, "d-a", "d-r", BAR);
    let b_r = stored_pair(&conn, "d-b", "d-r", 0.70);
    let c_r = stored_pair(&conn, "d-c", "d-r", 0.70);
    let d_r = stored_pair(&conn, "d-d", "d-r", 0.70);
    decide(&conn, b_r, Decision::Accepted);
    decide(&conn, d_r, Decision::Dismissed);

    assert_eq!(
        splits_for(&conn, f_r, "d-r"),
        Ok(Some(vec![f_r, a_r, b_r])),
        "r on (f, r): (a, r) at the bar and (b, r) accepted, not (c, r) {c_r} open nor (d, r) \
         {d_r} dismissed"
    );
}

/// A content copy is a spare of the set it joined: a Split of it, or of the
/// set's member, sets apart each pair at the bar tying that file to the
/// work's other files, spares among them, as a triangle through a spare
/// would join the file again. Read from members alone, neither finds a mate.
#[test]
fn a_split_reads_the_works_spares_as_its_files() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    let set = plant_work(&conn, "set", Some(5.0), "rtl", None, 1, &["d-a"]);
    plant_spares(&conn, set, 1, &["d-b", "d-c"]);
    let a_b = stored_pair(&conn, "d-a", "d-b", 0.97);
    let a_c = stored_pair(&conn, "d-a", "d-c", 0.96);
    let b_c = stored_pair(&conn, "d-b", "d-c", 0.95);

    assert_eq!(
        splits_for(&conn, a_b, "d-b"),
        Ok(Some(vec![a_b, b_c])),
        "b, a spare, on (a, b)"
    );
    assert_eq!(
        splits_for(&conn, a_b, "d-a"),
        Ok(Some(vec![a_b, a_c])),
        "a, the member, on (a, b)"
    );
}

/// A split pair whose two files are spares, each of a work showing another
/// copy, is kept apart on each work, naming the other: a file the Split
/// sent back can be its own set's spare by name.
#[test]
fn a_split_pair_of_spares_is_kept_apart_on_both_works() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    let host = plant_work(&conn, "host", Some(5.0), "rtl", None, 1, &["d-host"]);
    plant_spares(&conn, host, 1, &["d-a"]);
    let own = plant_work(&conn, "own", Some(5.0), "rtl", None, 1, &["d-own"]);
    plant_spares(&conn, own, 1, &["d-b"]);
    let id = stored_pair(&conn, "d-a", "d-b", 0.97);
    conn.execute("UPDATE content_match SET state = 'split'", [])
        .expect("splits it");

    let named = |work: i64| -> Vec<(i64, String)> {
        super::marks(&conn, work)
            .expect("reads the marks")
            .kept_apart
            .into_iter()
            .map(|kept| (kept.id, kept.slug))
            .collect()
    };

    assert_eq!(
        (named(host), named(own)),
        (vec![(id, "own".to_owned())], vec![(id, "host".to_owned())])
    );
}

/// Sets pair `id` to `state`, then answers work `work`'s marks as
/// `(matched, kept_apart ids)`.
fn marks_in(
    conn: &Connection,
    work: i64,
    id: i64,
    state: State,
) -> (BTreeMap<String, Matched>, Vec<i64>) {
    set_state(conn, &[id], state, None).expect("sets the pair's state");
    let marks = super::marks(conn, work).expect("reads the marks");
    let kept = marks.kept_apart.iter().map(|kept| kept.id).collect();
    (marks.matched, kept)
}

/// An edition left on its host under a pair that is now split has nothing
/// left to split: it is marked matched while the pair is scored, and only
/// kept apart once it is split, where Undo names it.
#[test]
fn a_split_pair_marks_the_edition_of_its_member_kept_apart_not_matched() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    plant_work(&conn, "english", Some(1.0), "rtl", None, 1, &["d-en"]);
    let host = plant_work(&conn, "host", Some(1.0), "rtl", None, 1, &["d-ja"]);
    let id = stored_pair(&conn, "d-en", "d-ja", 0.95);
    conn.execute(
        "UPDATE edition SET joined_by = ?1 WHERE work_id = ?2",
        [id, host],
    )
    .expect("joins the edition by the pair");

    assert_eq!(
        marks_in(&conn, host, id, State::Scored),
        (
            BTreeMap::from([("en".to_owned(), automatic(id, 0.95))]),
            vec![]
        ),
        "scored: matched by the pair its member is in"
    );
    assert_eq!(
        marks_in(&conn, host, id, State::Split),
        (BTreeMap::new(), vec![id]),
        "split: kept apart alone"
    );
}

/// The same through a spare: an edition joined by a pair naming its spare is
/// matched while the pair is scored, and only kept apart once it is split.
#[test]
fn a_split_pair_marks_the_edition_of_its_spare_kept_apart_not_matched() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    plant_work(&conn, "english", Some(1.0), "rtl", None, 1, &["d-en"]);
    let host = plant_work(&conn, "host", Some(1.0), "rtl", None, 1, &["d-ja"]);
    plant_spares(&conn, host, 1, &["d-sp"]);
    let id = stored_pair(&conn, "d-en", "d-sp", 0.95);
    conn.execute(
        "UPDATE edition SET joined_by = ?1 WHERE work_id = ?2",
        [id, host],
    )
    .expect("joins the edition by the pair");

    assert_eq!(
        marks_in(&conn, host, id, State::Scored),
        (
            BTreeMap::from([("en".to_owned(), automatic(id, 0.95))]),
            vec![]
        ),
        "scored: matched by the pair its spare is in"
    );
    assert_eq!(
        marks_in(&conn, host, id, State::Split),
        (BTreeMap::new(), vec![id]),
        "split: kept apart alone"
    );
}

/// The mark of pair `id` at `v`, which no admin accepted.
fn automatic(id: i64, v: f64) -> Matched {
    Matched {
        id,
        v,
        accepted: false,
    }
}

/// Call 9: a join an admin's accept made reads apart from the scorer's.
/// Three originals, each on a work of its own joined by its own pair: one at 0.70
/// accepted, one at the bar undecided, and one at the bar dismissed, which is
/// no accept.
#[test]
fn marks_say_which_join_an_admin_accepted() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_root(&conn, 1, "/srv/volumes");
    let marked = |name: &str, v: f64, decision: Option<Decision>| {
        let (en, ja) = (format!("d-{name}-en"), format!("d-{name}-ja"));
        plant_work(
            &conn,
            &format!("{name}-english"),
            Some(1.0),
            "rtl",
            None,
            1,
            &[&en],
        );
        let host = plant_work(
            &conn,
            &format!("{name}-host"),
            Some(1.0),
            "rtl",
            None,
            1,
            &[&ja],
        );
        let id = stored_pair(&conn, &en, &ja, v);
        if let Some(decision) = decision {
            decide(&conn, id, decision);
        }
        conn.execute(
            "UPDATE edition SET joined_by = ?1 WHERE work_id = ?2",
            [id, host],
        )
        .expect("joins the edition by the pair");
        (
            id,
            super::marks(&conn, host).expect("reads the marks").matched,
        )
    };
    let accepted = marked("accepted", 0.70, Some(Decision::Accepted));
    let open = marked("open", 0.95, None);
    let dismissed = marked("dismissed", 0.95, Some(Decision::Dismissed));

    assert_eq!(
        [accepted.1, open.1, dismissed.1],
        [
            BTreeMap::from([(
                "en".to_owned(),
                Matched {
                    id: accepted.0,
                    v: 0.70,
                    accepted: true
                }
            )]),
            BTreeMap::from([("en".to_owned(), automatic(open.0, 0.95))]),
            BTreeMap::from([("en".to_owned(), automatic(dismissed.0, 0.95))]),
        ],
        "the accepted join's mark says so; the undecided and the dismissed ones do not"
    );
}

/// Forgetting takes the marks of the digests named and leaves every other,
/// and a digest named with no mark is no error.
#[test]
fn forget_takes_the_marks_named_and_leaves_the_rest() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO match_lookup (sha256, fingerprint_version, scorer_version)
         VALUES ('d-a', 1, 1), ('d-b', 1, 1), ('d-c', 1, 1);",
    )
    .expect("marks three digests looked up");

    forget(
        &conn,
        &["d-a".to_owned(), "d-c".to_owned(), "d-z".to_owned()],
    )
    .expect("forgets d-a and d-c");

    let left: BTreeSet<String> = looked_up(&conn, 1, 1)
        .expect("reads the marks")
        .into_keys()
        .collect();
    assert_eq!(
        left,
        BTreeSet::from(["d-b".to_owned()]),
        "only d-b's mark stands"
    );
}
