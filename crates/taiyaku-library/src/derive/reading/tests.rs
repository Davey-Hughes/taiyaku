use std::collections::BTreeSet;
use std::path::Path;

use rusqlite::{Connection, params};
use taiyaku_core::MemberPage;

use super::{Before, File, Position, Stood, before, follow_chapters, read_through_volumes};
use crate::derive::chapter_tests::{
    archives, derived, entries_of, entry_id, in_library, moved_to_target, page_at, readers_rows,
    shelved_in,
};
use crate::derive::chapter_tests::{digest_of, entry_of, keys_of, matching_off};
use crate::derive::{DeriveReport, Wrote};
use crate::follow::PAGE_ORDERS;
use crate::follow::tests::{
    Stored, a_mark, column, home_of, moved, on_y, open, shelves, stands, table,
};
use crate::state::{Numbering, put_notes, put_progress_at};
use crate::{Library, Note, Notes, Progress, derive};

const S: i64 = 1;
const T: i64 = 2;
const T3: i64 = 3;
const ROOT: i64 = 7;
const READ_AT: &str = "2026-12-01 09:00:00";

/// A migrated store with root `ROOT`, which each member's `root_id` names.
fn store() -> Connection {
    let conn = open();
    conn.execute("INSERT INTO root (id, path) VALUES (?1, '/x')", [ROOT])
        .expect("a root");
    conn
}

/// Work `id`, read rtl, holding no edition yet.
fn a_work(conn: &Connection, id: i64) {
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (?1, 'work ' || ?1, 'work-' || ?1, 'Work ' || ?1, 'rtl', 'en')",
        [id],
    )
    .expect("a work");
}

/// Work `work`'s edition `key` of `members`, each a digest and its page
/// count, in order, every one a chapter's file where `chapter` says so, as a
/// derive marks a whole edition.
fn an_edition(conn: &Connection, work: i64, key: &str, members: &[(&str, u32)], chapter: bool) {
    conn.execute(
        "INSERT INTO edition (work_id, key, label) VALUES (?1, ?2, ?2)",
        params![work, key],
    )
    .expect("an edition");
    for (ordinal, (sha256, pages)) in (0_i64..).zip(members) {
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id, copy_chapter)
             SELECT id, ?3, '/x/' || ?1 || '/' || ?2 || '/' || ?4 || '.cbz', ?4, ?5, ?6, ?7
               FROM edition WHERE work_id = ?1 AND key = ?2",
            params![work, key, ordinal, sha256, pages, ROOT, chapter],
        )
        .expect("a member");
    }
}

/// The file `an_edition` writes for `sha256` on `work`'s `key`.
fn file(work: i64, key: &str, sha256: &str, pages: u32) -> File {
    File {
        sha256: sha256.to_string(),
        pages,
        path: format!("/x/{work}/{key}/{sha256}.cbz"),
    }
}

fn page_of(sha256: &str, page: u32) -> MemberPage {
    MemberPage {
        sha256: sha256.to_string(),
        nth: 0,
        page,
        half: None,
    }
}

/// Reader 1's position on `work`'s `en` at `slot`, its page found by
/// `state::` as a page turn finds it.
fn place(conn: &Connection, work: i64, slot: u32) {
    put_progress_at(
        conn,
        work,
        1,
        &Progress {
            edition: "en".to_string(),
            slot,
        },
        Some(READ_AT),
        Numbering::Store,
    )
    .expect("a position");
}

/// Reader 1's one note on `work`, on its `en` at `slot`.
fn a_note(conn: &Connection, work: i64, slot: u32) {
    put_notes(
        conn,
        work,
        1,
        &Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "ignored".to_string(),
            notes: vec![Note {
                id: "01NOTE".to_string(),
                edition: "en".to_string(),
                slot,
                region: None,
                text: None,
                color: None,
                body: "a sign".to_string(),
                created: "2026-12-01T09:00:00Z".to_string(),
                updated: "2026-12-02T09:00:00Z".to_string(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("a note");
}

fn written(editions: &[(i64, &str)]) -> BTreeSet<(i64, String)> {
    editions
        .iter()
        .map(|(work, key)| (*work, (*key).to_string()))
        .collect()
}

#[test]
fn before_holds_a_chapter_edition_a_row_stands_on() {
    let conn = store();
    a_work(&conn, S);
    an_edition(&conn, S, "en", &[("x", 3), ("y", 2)], true);
    place(&conn, S, 4);
    a_note(&conn, S, 1);

    assert_eq!(
        before(&conn).expect("reads"),
        Before {
            keys: [(
                (S, "en".to_string()),
                Stood {
                    members: vec![file(S, "en", "x", 3), file(S, "en", "y", 2)],
                    entry: false,
                    positions: vec![Position {
                        user_id: 1,
                        at: Some(page_of("y", 1)),
                        updated: READ_AT.to_string(),
                    }],
                    named: ["x", "y"].map(String::from).into(),
                    chapters_aside: false,
                },
            )]
            .into(),
        }
    );
}

/// S's `en` emptied after its rows were placed, and y now a chapter of T's.
#[test]
fn before_holds_a_key_its_work_holds_no_edition_under_where_a_row_names_a_chapter() {
    let conn = store();
    a_work(&conn, S);
    a_work(&conn, T);
    an_edition(&conn, S, "en", &[("x", 3), ("y", 2)], true);
    place(&conn, S, 4);
    a_note(&conn, S, 4);
    conn.execute("DELETE FROM edition WHERE work_id = ?1", [S])
        .expect("S's edition gone");
    an_edition(&conn, T, "en", &[("w", 4), ("y", 2)], true);

    assert_eq!(
        before(&conn).expect("reads"),
        Before {
            keys: [(
                (S, "en".to_string()),
                Stood {
                    members: vec![],
                    entry: false,
                    positions: vec![Position {
                        user_id: 1,
                        at: Some(page_of("y", 1)),
                        updated: READ_AT.to_string(),
                    }],
                    named: ["y".to_string()].into(),
                    chapters_aside: false,
                },
            )]
            .into(),
        }
    );
}

/// Work `work`'s copy aside `sha256` on its edition `key`, by name, the
/// copy it belongs to read as a chapter's where `chapter` says so.
fn a_spare(conn: &Connection, work: i64, key: &str, sha256: &str, chapter: bool) {
    conn.execute(
        "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, copy_chapter)
         SELECT id, ?3, '/x/' || ?1 || '/' || ?2 || '/' || ?3 || '.cbz', 2, 'name', 0, ?4
           FROM edition WHERE work_id = ?1 AND key = ?2",
        params![work, key, sha256, chapter],
    )
    .expect("a spare");
}

/// S's and U's `en` emptied after a position was placed on each: S's names y,
/// which T now holds aside as a chapter's copy, as a derive files a chapter
/// by name beside the volume holding it; U's names v2, which T holds aside as
/// a copy of its volume.
#[test]
fn before_holds_a_key_with_no_edition_through_a_chapters_copy_aside_and_not_a_volumes() {
    const U: i64 = 4;
    let conn = store();
    for work in [S, T, U] {
        a_work(&conn, work);
    }
    an_edition(&conn, S, "en", &[("x", 3), ("y", 2)], true);
    place(&conn, S, 4);
    an_edition(&conn, U, "en", &[("v2", 4)], false);
    place(&conn, U, 2);
    conn.execute("DELETE FROM edition WHERE work_id IN (?1, ?2)", [S, U])
        .expect("S's and U's editions gone");
    an_edition(&conn, T, "raw", &[("v", 4)], false);
    a_spare(&conn, T, "raw", "y", true);
    a_spare(&conn, T, "raw", "v2", false);

    assert_eq!(
        before(&conn).expect("reads"),
        Before {
            keys: [(
                (S, "en".to_string()),
                Stood {
                    members: vec![],
                    entry: false,
                    positions: vec![Position {
                        user_id: 1,
                        at: Some(page_of("y", 1)),
                        updated: READ_AT.to_string(),
                    }],
                    named: ["y".to_string()].into(),
                    chapters_aside: false,
                },
            )]
            .into(),
        }
    );
}

/// Each shape `before` holds, built of volumes' files: S's `en` stands with
/// rows on it, and T's rows stand on a key T no longer holds, naming v, which
/// only a volume's member holds.
#[test]
fn before_holds_no_volumes_rows() {
    let conn = store();
    a_work(&conn, S);
    a_work(&conn, T);
    an_edition(&conn, S, "en", &[("v", 4), ("y", 2)], false);
    place(&conn, S, 5);
    a_note(&conn, S, 5);
    an_edition(&conn, T, "en", &[("v", 4)], false);
    place(&conn, T, 2);
    a_note(&conn, T, 2);
    conn.execute("DELETE FROM edition WHERE work_id = ?1", [T])
        .expect("T's edition gone");

    assert_eq!(before(&conn).expect("reads"), Before::default());
}

/// S's `en` = [x (3 pages), y (2 pages)], read by reader 1 at y's page 1
/// (slot 4) with a position and a note: what `before` holds as a derive that
/// files y elsewhere begins.
fn a_reader_on_y() -> (Connection, Before) {
    let conn = store();
    a_work(&conn, S);
    a_work(&conn, T);
    an_edition(&conn, S, "en", &[("x", 3), ("y", 2)], true);
    place(&conn, S, 4);
    a_note(&conn, S, 4);
    assert_eq!(
        [table(&conn, "progress"), table(&conn, "note")]
            .map(|rows| rows.iter().map(stands).collect::<Vec<_>>()),
        [[on_y(S, 4, 1)], [on_y(S, 4, 1)]].map(Vec::from)
    );
    let before = before(&conn).expect("reads");
    conn.execute(
        "DELETE FROM member WHERE sha256 = 'y'
            AND edition_id = (SELECT id FROM edition WHERE work_id = ?1)",
        [S],
    )
    .expect("y gone from S");
    (conn, before)
}

/// T holds y as a member under `raw` (slot 1) and under `en` (slot 5), and
/// this derive wrote both: only `en` is the row's own key.
#[test]
fn a_page_held_under_two_keys_follows_under_its_own() {
    let (conn, before) = a_reader_on_y();
    let rows = (table(&conn, "progress"), table(&conn, "note"));
    an_edition(&conn, T, "raw", &[("y", 2)], true);
    an_edition(&conn, T, "en", &[("w", 4), ("y", 2)], true);
    let mut report = DeriveReport::default();

    follow_chapters(
        &conn,
        &before,
        &written(&[(T, "raw"), (T, "en")]),
        &mut report,
    )
    .expect("follows");

    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (vec![moved(&rows.0[0], T, 5)], vec![moved(&rows.1[0], T, 5)])
    );
    assert_eq!(
        report,
        DeriveReport {
            moved_positions: 1,
            moved_notes: 1,
            ..DeriveReport::default()
        }
    );
}

/// T's `en` holds y at slot 5 and this derive wrote it; T3's `en` holds y at
/// slot 1 as it already did.
#[test]
fn an_edition_derive_did_not_write_is_no_holder() {
    let (conn, before) = a_reader_on_y();
    let rows = (table(&conn, "progress"), table(&conn, "note"));
    an_edition(&conn, T, "en", &[("w", 4), ("y", 2)], true);
    a_work(&conn, T3);
    an_edition(&conn, T3, "en", &[("y", 2), ("z", 3)], true);
    let mut report = DeriveReport::default();

    follow_chapters(&conn, &before, &written(&[(T, "en")]), &mut report).expect("follows");

    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (vec![moved(&rows.0[0], T, 5)], vec![moved(&rows.1[0], T, 5)])
    );
    assert_eq!(
        report,
        DeriveReport {
            moved_positions: 1,
            moved_notes: 1,
            ..DeriveReport::default()
        }
    );
}

/// T's `en` shows w (4 pages) and holds y only as a chapter's copy aside with
/// nothing before it, so y's page 1 opens w's page 1: slot 1.
#[test]
fn a_page_held_only_as_a_copy_aside_follows_to_the_shown_copys_page() {
    let (conn, before) = a_reader_on_y();
    let rows = (table(&conn, "progress"), table(&conn, "note"));
    an_edition(&conn, T, "en", &[("w", 4)], true);
    a_spare(&conn, T, "en", "y", true);
    let mut report = DeriveReport::default();

    follow_chapters(&conn, &before, &written(&[(T, "en")]), &mut report).expect("follows");

    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (vec![moved(&rows.0[0], T, 1)], vec![moved(&rows.1[0], T, 1)])
    );
    assert_eq!(
        report,
        DeriveReport {
            moved_positions: 1,
            moved_notes: 1,
            ..DeriveReport::default()
        }
    );
}

/// T's `en` shows w (4 pages); y is the second file of a copy edition kept
/// under `en` (`copy_of`), after z (2 pages), so y's page 1 opens w's page
/// 3: slot 3.
#[test]
fn a_page_held_only_in_a_copy_edition_follows_to_the_edition_its_set_keeps() {
    let (conn, before) = a_reader_on_y();
    let rows = (table(&conn, "progress"), table(&conn, "note"));
    an_edition(&conn, T, "en", &[("w", 4)], true);
    an_edition(&conn, T, "en-2", &[("z", 2), ("y", 2)], true);
    conn.execute(
        "UPDATE edition SET copy_of = 'en' WHERE work_id = ?1 AND key = 'en-2'",
        [T],
    )
    .expect("a copy edition of `en`");
    let mut report = DeriveReport::default();

    follow_chapters(&conn, &before, &written(&[(T, "en")]), &mut report).expect("follows");

    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (vec![moved(&rows.0[0], T, 3)], vec![moved(&rows.1[0], T, 3)])
    );
    assert_eq!(
        report,
        DeriveReport {
            moved_positions: 1,
            moved_notes: 1,
            ..DeriveReport::default()
        }
    );
}

/// What a fold counted earlier in the same derive stays counted.
#[test]
fn following_adds_to_what_the_report_already_counts() {
    let (conn, before) = a_reader_on_y();
    an_edition(&conn, T, "en", &[("w", 4), ("y", 2)], true);
    let mut report = DeriveReport {
        moved_positions: 2,
        moved_notes: 3,
        waiting_rows: 5,
        ..DeriveReport::default()
    };

    follow_chapters(&conn, &before, &written(&[(T, "en")]), &mut report).expect("follows");

    assert_eq!(
        report,
        DeriveReport {
            moved_positions: 3,
            moved_notes: 4,
            waiting_rows: 5,
            ..DeriveReport::default()
        }
    );
}

/// T's `raw` shows v (4 pages) and holds y aside as a chapter's copy, as a
/// derive files a chapter by name beside its volume: reader 1's place on y,
/// as a follow onto that copy leaves it, and reader 2's on v's page 2. U's
/// `raw` = [w (3 pages), y (2 pages), v (4 pages)], which this derive wrote,
/// then takes both files, and T holds no edition: the place on y follows to
/// y's page 1 there (slot 4), and the volume's own place stays, where a
/// follow would take it to slot 7.
#[test]
fn only_the_rows_on_a_chapters_copy_aside_follow_off_a_volume() {
    const U: i64 = 4;
    let conn = store();
    for work in [T, U] {
        a_work(&conn, work);
    }
    a_reader(&conn, 2);
    an_edition(&conn, T, "raw", &[("v", 4)], false);
    a_spare(&conn, T, "raw", "y", true);
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated, at_sha256, at_nth, at_page)
         VALUES (1, ?1, 'raw', 1, ?2, 'y', 0, 1)",
        params![T, READ_AT],
    )
    .expect("reader 1's place on y");
    a_place_on(&conn, T, "raw", 2, 2, ("v.cbz", 2));
    let rows = table(&conn, "progress");
    let before = before(&conn).expect("reads");
    assert_eq!(
        before,
        Before {
            keys: [(
                (T, "raw".to_string()),
                Stood {
                    members: vec![],
                    entry: false,
                    positions: vec![Position {
                        user_id: 1,
                        at: Some(page_of("y", 1)),
                        updated: READ_AT.to_string(),
                    }],
                    named: ["y".to_string()].into(),
                    chapters_aside: true,
                },
            )]
            .into(),
        }
    );
    assert_eq!(
        ["y", "v"].map(|file| before.counts((T, "raw"), file)),
        [true, false],
        "of the rows on T, only one naming the copy aside is counted"
    );
    conn.execute("DELETE FROM edition WHERE work_id = ?1", [T])
        .expect("T's edition gone");
    an_edition(&conn, U, "raw", &[("w", 3), ("y", 2), ("v", 4)], false);
    let mut report = DeriveReport::default();

    follow_chapters(&conn, &before, &written(&[(U, "raw")]), &mut report).expect("follows");

    assert_eq!(
        table(&conn, "progress"),
        vec![moved(&rows[0], U, 4), rows[1].clone()]
    );
    assert_eq!(
        report,
        DeriveReport {
            moved_positions: 1,
            ..DeriveReport::default()
        }
    );
}

/// Reader `user`, who sees every library; reader 1 is the store's own.
fn a_reader(conn: &Connection, user: i64) {
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (?1, 'reader ' || ?1, '!', 'user')",
        [user],
    )
    .expect("a reader");
}

/// Reader `user`'s position on `work`'s `key` at `slot`, which names
/// `page`, read at `READ_AT`.
fn a_place_on(conn: &Connection, work: i64, key: &str, user: i64, slot: u32, page: (&str, i64)) {
    put_progress_at(
        conn,
        work,
        user,
        &Progress {
            edition: key.to_string(),
            slot,
        },
        Some(READ_AT),
        Numbering::Store,
    )
    .expect("a reader's place");
    assert_eq!(
        page_at(conn, work, key, i64::from(slot)),
        Some((page.0.to_string(), page.1)),
        "the fixture: reader {user}'s slot {slot}"
    );
}

/// A rule on paths starting `pattern` that files them in `series` or under
/// `edition_key`, where given.
fn a_path_rule(conn: &Connection, pattern: &str, series: Option<&str>, edition_key: Option<&str>) {
    crate::rules::create(
        conn,
        &crate::rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: crate::rules::RuleKind::Prefix,
            pattern: pattern.to_string(),
            match_on: crate::rules::MatchOn::Path,
            set_edition_key: edition_key.map(str::to_string),
            set_kind: None,
            set_language: None,
            set_series: series.map(str::to_string),
            note: None,
        },
    )
    .expect("a path rule");
}

/// A's entry of c001, c002 and c003, each of two pages, derived once: reader
/// 1's place and note at c003's second page (slot 5), reader 2's place at
/// c001's first (slot 0). Then a rule gives c003 alone to series B: by its
/// path, as a directory of its own would name a series of its own.
fn a_rule_takes_c003_to_b(tree: &Path) -> (Library, i64) {
    archives(
        tree,
        &["A/A - c001.cbz", "A/A - c002.cbz", "A/A - c003.cbz"],
        2,
    );
    let (library, _root) = derived(tree);
    let a = {
        let conn = library.conn();
        let a = entry_id(&conn, "A");
        let hub: String = conn
            .query_row("SELECT hub FROM work WHERE id = ?1", [a], |r| r.get(0))
            .expect("A's entry");
        a_reader(&conn, 2);
        a_place_on(&conn, a, &hub, 1, 5, ("A - c003.cbz", 1));
        a_place_on(&conn, a, &hub, 2, 0, ("A - c001.cbz", 0));
        put_notes(
            &conn,
            a,
            1,
            &Notes {
                taiyaku_notes: crate::NOTES_VERSION,
                work: "ignored".to_string(),
                notes: vec![Note {
                    id: "01NOTE".to_string(),
                    edition: hub,
                    slot: 5,
                    region: None,
                    text: None,
                    color: None,
                    body: "c003's second page".to_string(),
                    created: "2026-12-01T09:00:00Z".to_string(),
                    updated: "2026-12-02T09:00:00Z".to_string(),
                    stale: false,
                    at: None,
                }],
            },
        )
        .expect("a note");
        a_path_rule(&conn, "A/A - c003", Some("B"), None);
        a
    };
    (library, a)
}

/// c003's pages stand at lower slots on B's entry than behind A's c001 and
/// c002, so a row that follows lands on another slot than it left.
#[test]
fn a_rule_taking_some_chapters_to_another_series_takes_their_readers_rows() {
    let tree = crate::tests::tempdir("chapters-some-to-another-series");
    let (library, a) = a_rule_takes_c003_to_b(tree.path());
    let conn = library.conn();
    let rows = (table(&conn, "progress"), table(&conn, "note"));

    let report = derive::derive(&conn).expect("derives");

    let b = entry_id(&conn, "B");
    assert_eq!(
        (entry_id(&conn, "A"), b == a),
        (a, false),
        "A's entry keeps its row, and B's is another"
    );
    let on_c003 = Some(("A - c003.cbz".to_string(), 1));
    assert_eq!(
        readers_rows(&conn),
        [
            ("note", b, on_c003.clone()),
            ("progress", b, on_c003),
            ("progress", a, Some(("A - c001.cbz".to_string(), 0))),
        ],
        "reader 1's place and note on B's entry at c003's second page, reader 2's place on A's"
    );
    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        (
            vec![moved(&rows.0[0], b, 1), rows.0[1].clone()],
            vec![moved(&rows.1[0], b, 1)]
        ),
        "each row that followed as it was but its work and slot"
    );
    assert_eq!(
        (
            report.moved_positions,
            report.moved_notes,
            report.waiting_rows
        ),
        (1, 1, 0)
    );
}

/// Source's entry of S over `d` (c001) and `e` (c003) under one key, each of
/// two pages, with Target's `t` empty: `e` moved to Target leaves c003 alone
/// on Target's entry, at lower slots than behind c001.
#[test]
fn a_move_taking_one_directory_of_an_entry_takes_its_readers_rows() {
    let tree = crate::tests::tempdir("chapters-moved-one-directory");
    archives(tree.path(), &["d/S/S - c001.cbz", "e/S/S - c003.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "t", &["Target"], None);
    shelved_in(&conn, tree.path(), "d", &["Source"], None);
    let e = shelved_in(&conn, tree.path(), "e", &["Source"], None);
    derive::derive(&conn).expect("derives");
    let source = entry_id(&conn, "S");
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [source], |r| r.get(0))
        .expect("Source's entry");
    a_reader(&conn, 2);
    a_place_on(&conn, source, &hub, 1, 3, ("S - c003.cbz", 1));
    a_place_on(&conn, source, &hub, 2, 1, ("S - c001.cbz", 1));
    let rows = table(&conn, "progress");
    moved_to_target(&conn, &e);

    let report = derive::derive(&conn).expect("derives after the move");

    let target = entries_of(&conn, "S")
        .into_iter()
        .find(|(_, (library, _))| library.as_deref() == Some("Target"))
        .map(|(id, _)| id)
        .expect("Target's entry");
    assert_eq!(
        entries_of(&conn, "S"),
        [
            (source, in_library("Source", &["S - c001.cbz"])),
            (target, in_library("Target", &["S - c003.cbz"]))
        ],
        "the fixture: Source's row keeps c001, and c003 makes Target's entry"
    );
    assert_eq!(
        readers_rows(&conn),
        [
            ("progress", target, Some(("S - c003.cbz".to_string(), 1))),
            ("progress", source, Some(("S - c001.cbz".to_string(), 1))),
        ],
        "reader 1's place on Target's entry at c003's second page, reader 2's on Source's"
    );
    assert_eq!(
        table(&conn, "progress"),
        [moved(&rows[0], target, 1), rows[1].clone()],
        "the place that followed as it was but its work and slot"
    );
    assert_eq!(
        (
            report.moved_positions,
            report.moved_notes,
            report.waiting_rows
        ),
        (1, 0, 0)
    );
}

#[test]
fn a_second_derive_follows_nothing() {
    let tree = crate::tests::tempdir("chapters-followed-once");
    let (library, _) = a_rule_takes_c003_to_b(tree.path());
    let conn = library.conn();
    let first = derive::derive(&conn).expect("derives");
    assert_eq!(
        (first.moved_positions, first.moved_notes),
        (1, 1),
        "the fixture: the first derive moves reader 1's place and note"
    );
    let rows = (table(&conn, "progress"), table(&conn, "note"));

    let second = derive::derive(&conn).expect("derives again");

    assert_eq!(
        (table(&conn, "progress"), table(&conn, "note")),
        rows,
        "every place and note as the first derive left it"
    );
    assert_eq!(
        (
            second.moved_positions,
            second.moved_notes,
            second.waiting_rows
        ),
        (0, 0, first.waiting_rows)
    );
}

/// An edition's positions by reader, as [`Stood::positions`] says: reader 2's
/// is placed first, at another page.
#[test]
fn before_lists_an_editions_positions_by_reader() {
    let conn = store();
    a_work(&conn, S);
    an_edition(&conn, S, "en", &[("x", 3), ("y", 2)], true);
    a_reader(&conn, 2);
    put_progress_at(
        &conn,
        S,
        2,
        &Progress {
            edition: "en".to_string(),
            slot: 1,
        },
        Some(READ_AT),
        Numbering::Store,
    )
    .expect("reader 2's place");
    place(&conn, S, 4);

    let before = before(&conn).expect("reads");

    assert_eq!(
        before.keys[&(S, "en".to_string())].positions,
        [
            Position {
                user_id: 1,
                at: Some(page_of("y", 1)),
                updated: READ_AT.to_string(),
            },
            Position {
                user_id: 2,
                at: Some(page_of("x", 1)),
                updated: READ_AT.to_string(),
            },
        ]
    );
}

/// What a derive did to a reader's place on Series' entry.
struct Collected {
    _tree: crate::tests::TempDir,
    library: Library,
    /// `progress` as it stood before the derive.
    rows: Vec<Stored>,
    report: DeriveReport,
}

/// Matching off: `en/Series/` holds c160, v18 c170, v19 c180 and c200 (two
/// pages each) and `raw/Series/` nothing, so all four make the entry's `en`,
/// where reader `user` stands at `slot`, naming `page`. Then volumes 18 and
/// 19 (four pages each) arrive under `raw`, and a scan and derive join c170
/// and c180 to them by name, each as its volume's `en`.
fn volumes_arrive_beneath(tree: &str, user: i64, slot: u32, page: (&str, i64)) -> Collected {
    let tree = crate::tests::tempdir(tree);
    archives(
        tree.path(),
        &[
            "en/Series/Series - c160.cbz",
            "en/Series/Series - v18 c170.cbz",
            "en/Series/Series - v19 c180.cbz",
            "en/Series/Series - c200.cbz",
        ],
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let (rows, report) = {
        let conn = library.conn();
        let raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
        matching_off(&conn, "Manga");
        derive::derive(&conn).expect("derives");
        let entry = entry_id(&conn, "Series");
        if user != 1 {
            a_reader(&conn, user);
        }
        a_place_on(&conn, entry, "en", user, slot, page);
        archives(
            tree.path(),
            &["raw/Series/Series - v18.cbz", "raw/Series/Series - v19.cbz"],
            4,
        );
        crate::scan::scan_root(&conn, &raw).expect("walks raw again");
        let rows = table(&conn, "progress");

        let report = derive::derive(&conn).expect("derives with the volumes");

        assert_eq!(
            entry_of(&conn, "Series"),
            ["Series - c160.cbz", "Series - c200.cbz"],
            "the fixture: c170 and c180 left the entry"
        );
        (rows, report)
    };
    Collected {
        _tree: tree,
        library,
        rows,
        report,
    }
}

fn work_of(row: &Stored) -> i64 {
    match column(row, "work_id") {
        rusqlite::types::Value::Integer(work) => *work,
        other => panic!("a work id: {other:?}"),
    }
}

fn volume(conn: &Connection, number: i64) -> i64 {
    conn.query_row("SELECT id FROM work WHERE volume = ?1", [number], |r| {
        r.get(0)
    })
    .expect("the volume")
}

/// The mark on `work`'s edition `key`, whose one file is named `name`, that
/// reader `user` read to its last page, `last`, at `READ_AT`.
fn read_to_the_end(
    conn: &Connection,
    user: i64,
    work: i64,
    key: &str,
    name: &str,
    last: u32,
) -> Stored {
    a_mark(
        user,
        work,
        key,
        i64::from(last),
        &page_of(&digest_of(conn, name), last),
        READ_AT,
        &crate::test_support::save_id(conn, user, work, key).expect("an id"),
    )
}

#[test]
fn a_position_past_the_chapters_a_volume_collected_counts_that_volume_read() {
    let fixture = volumes_arrive_beneath("chapters-read-past", 1, 7, ("Series - c200.cbz", 1));
    let conn = fixture.library.conn();
    let (v18, v19) = (volume(&conn, 18), volume(&conn, 19));

    assert_eq!(
        table(&conn, "progress"),
        [
            fixture.rows[0].clone(),
            read_to_the_end(&conn, 1, v18, "en", "Series - v18 c170.cbz", 1),
            read_to_the_end(&conn, 1, v19, "en", "Series - v19 c180.cbz", 1),
        ],
        "the entry's place as it was; each volume's `en` read to its last page when the \
         place was"
    );
    assert_eq!(shelves(&home_of(&conn, 1)).1, [v18, v19], "both read");
    assert_eq!(fixture.report.read_through, 2);
}

#[test]
fn a_position_inside_a_collected_chapter_counts_only_the_volumes_before_it() {
    let fixture =
        volumes_arrive_beneath("chapters-read-inside", 2, 4, ("Series - v19 c180.cbz", 0));
    let conn = fixture.library.conn();
    let (v18, v19) = (volume(&conn, 18), volume(&conn, 19));

    assert_eq!(
        table(&conn, "progress"),
        [
            read_to_the_end(&conn, 2, v18, "en", "Series - v18 c170.cbz", 1),
            moved(&fixture.rows[0], v19, 0),
        ],
        "volume 18 read; the place on volume 19's `en` at c180's first page"
    );
    assert_eq!(shelves(&home_of(&conn, 2)).1, [v18], "volume 19 not read");
    assert_eq!(fixture.report.read_through, 1);
}

#[test]
fn a_position_before_the_collected_chapters_counts_nothing() {
    let fixture = volumes_arrive_beneath("chapters-read-before", 3, 1, ("Series - c160.cbz", 1));
    let conn = fixture.library.conn();

    assert_eq!(table(&conn, "progress"), fixture.rows);
    assert_eq!(fixture.report.read_through, 0);
}

/// Matching on, then off: the four chapters and both volume files under
/// `raw`, so the chapters are the entry's until c170 and c180 become copies
/// aside of the volume files, as in
/// `competing_progress_stays_on_both_works_when_an_entry_empties_into_a_volume`.
#[test]
fn a_position_the_reader_holds_on_the_volume_is_kept() {
    let tree = crate::tests::tempdir("chapters-read-past-held");
    archives(
        tree.path(),
        &[
            "raw/Series/Series - c160.cbz",
            "raw/Series/Series - v18 c170.cbz",
            "raw/Series/Series - v19 c180.cbz",
            "raw/Series/Series - c200.cbz",
        ],
        2,
    );
    archives(
        tree.path(),
        &["raw/Series/Series - v18.cbz", "raw/Series/Series - v19.cbz"],
        4,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    derive::derive(&conn).expect("derives");
    let entry = entry_id(&conn, "Series");
    let (v18, v19) = (volume(&conn, 18), volume(&conn, 19));
    a_reader(&conn, 4);
    a_place_on(&conn, v18, "raw", 4, 1, ("Series - v18.cbz", 1));
    a_place_on(&conn, entry, "raw", 4, 7, ("Series - c200.cbz", 1));
    let rows = table(&conn, "progress");
    matching_off(&conn, "Manga");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        entry_of(&conn, "Series"),
        ["Series - c160.cbz", "Series - c200.cbz"],
        "the fixture: c170 and c180 left the entry"
    );
    let mut expected = rows;
    expected.push(read_to_the_end(&conn, 4, v19, "raw", "Series - v19.cbz", 3));
    expected.sort_by_key(work_of);
    assert_eq!(
        table(&conn, "progress"),
        expected,
        "the entry's and volume 18's places as they were; volume 19 read at its file's last page"
    );
    assert_eq!(report.read_through, 1);
}

#[test]
fn a_second_derive_marks_nothing() {
    let fixture = volumes_arrive_beneath("chapters-read-past-once", 1, 7, ("Series - c200.cbz", 1));
    let conn = fixture.library.conn();
    assert_eq!(
        fixture.report.read_through, 2,
        "the fixture: two volumes marked"
    );
    let rows = table(&conn, "progress");

    let again = derive::derive(&conn).expect("derives again");

    assert_eq!((table(&conn, "progress"), again.read_through), (rows, 0));
}

/// A rule gives c001 to series B, whose entry it makes: a chapter entry is
/// not a volume, so reader 1's place past c001 on A's entry reads none
/// through.
#[test]
fn a_chapter_another_entry_took_is_no_volume_read() {
    let tree = crate::tests::tempdir("chapters-read-past-another-entry");
    archives(
        tree.path(),
        &["A/A - c001.cbz", "A/A - c002.cbz", "A/A - c003.cbz"],
        2,
    );
    let (library, _root) = derived(tree.path());
    let conn = library.conn();
    let a = entry_id(&conn, "A");
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [a], |r| r.get(0))
        .expect("A's entry");
    a_place_on(&conn, a, &hub, 1, 5, ("A - c003.cbz", 1));
    a_path_rule(&conn, "A/A - c001", Some("B"), None);
    let rows = table(&conn, "progress");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (entry_of(&conn, "A"), entry_of(&conn, "B")),
        (
            vec!["A - c002.cbz".to_string(), "A - c003.cbz".to_string()],
            vec!["A - c001.cbz".to_string()]
        ),
        "the fixture: c001 on B's entry"
    );
    assert_eq!((table(&conn, "progress"), report.read_through), (rows, 0));
}

/// Matching off, all under `en`: c160, v18 c170 and c200 make the entry's
/// `en`; then volume 18's file arrives beside them and a rule files c170
/// under `fr`. Volume 18's `en` holds none of the pages the place on the
/// entry's `en` read, so it is not read there.
#[test]
fn a_chapter_filed_under_another_key_reads_no_volume_through() {
    let tree = crate::tests::tempdir("chapters-read-past-another-key");
    archives(
        tree.path(),
        &[
            "en/Series/Series - c160.cbz",
            "en/Series/Series - v18 c170.cbz",
            "en/Series/Series - c200.cbz",
        ],
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let en = shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives");
    let entry = entry_id(&conn, "Series");
    a_place_on(&conn, entry, "en", 1, 5, ("Series - c200.cbz", 1));
    archives(tree.path(), &["en/Series/Series - v18.cbz"], 4);
    crate::scan::scan_root(&conn, &en).expect("walks en again");
    a_path_rule(&conn, "Series/Series - v18 c170", None, Some("fr"));
    let rows = table(&conn, "progress");

    let report = derive::derive(&conn).expect("derives");

    let v18 = volume(&conn, 18);
    assert_eq!(
        (entry_of(&conn, "Series"), keys_of(&conn, v18)),
        (
            vec![
                "Series - c160.cbz".to_string(),
                "Series - c200.cbz".to_string()
            ],
            vec!["en".to_string(), "fr".to_string()]
        ),
        "the fixture: volume 18 holds its file under `en` and c170 under `fr`"
    );
    assert_eq!((table(&conn, "progress"), report.read_through), (rows, 0));
}

/// Volume 18's chapter edition [a, b] as a hand-built [`Before`] holds it,
/// reader 1 at b's page 1, and a [`Wrote`] filing a on volume 19 under the
/// same key. Volumes 18 and 19 are a derived library's, so a mark has an end
/// to land on, and the flag alone decides whether one does: only a chapter
/// entry's position reads a volume through.
#[test]
fn only_a_chapter_entrys_position_reads_a_volume_through() {
    for entry in [false, true] {
        let tree = crate::tests::tempdir("chapters-read-past-from-a-volume");
        archives(
            tree.path(),
            &["raw/Series/Series - v18.cbz", "raw/Series/Series - v19.cbz"],
            4,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        derive::derive(&conn).expect("derives");
        let (v18, v19) = (volume(&conn, 18), volume(&conn, 19));
        let before = Before {
            keys: [(
                (v18, "raw".to_string()),
                Stood {
                    members: vec![file(v18, "raw", "a", 2), file(v18, "raw", "b", 2)],
                    entry,
                    positions: vec![Position {
                        user_id: 1,
                        at: Some(page_of("b", 1)),
                        updated: READ_AT.to_string(),
                    }],
                    named: ["b".to_string()].into(),
                    chapters_aside: false,
                },
            )]
            .into(),
        };
        let mut wrote = Wrote::default();
        wrote
            .member_paths
            .insert(file(v18, "raw", "a", 2).path, (v19, "raw".to_string()));
        let mut expected = table(&conn, "progress");
        let mut report = DeriveReport::default();

        read_through_volumes(&conn, &before, &wrote, &mut report).expect("reads through");

        if entry {
            expected.push(read_to_the_end(&conn, 1, v19, "raw", "Series - v19.cbz", 3));
        }
        assert_eq!(
            (table(&conn, "progress"), report.read_through),
            (expected, usize::from(entry)),
            "a source that is {}a chapter entry",
            if entry { "" } else { "not " }
        );
    }
}

/// Volume 18's chapter edition [a, b, a, c] as a hand-built [`Before`]
/// holds it, with a [`Wrote`] filing only the second `a` on volume 19. An
/// anchor names a repeated file by its occurrence, so reader 1 at b's page 1
/// has passed the first `a` and not the one volume 19 took, and only at c's
/// page 1 has read it through.
#[test]
fn a_repeated_file_reads_a_volume_through_by_its_own_occurrence() {
    for (at, read) in [(page_of("b", 1), false), (page_of("c", 1), true)] {
        let tree = crate::tests::tempdir("chapters-read-past-a-repeated-file");
        archives(
            tree.path(),
            &["raw/Series/Series - v18.cbz", "raw/Series/Series - v19.cbz"],
            4,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        derive::derive(&conn).expect("derives");
        let (v18, v19) = (volume(&conn, 18), volume(&conn, 19));
        let member = |sha256: &str, nth: u32| File {
            sha256: sha256.to_string(),
            pages: 2,
            path: format!("/x/{v18}/raw/{sha256}-{nth}.cbz"),
        };
        let before = Before {
            keys: [(
                (v18, "raw".to_string()),
                Stood {
                    members: vec![
                        member("a", 0),
                        member("b", 0),
                        member("a", 1),
                        member("c", 0),
                    ],
                    entry: true,
                    positions: vec![Position {
                        user_id: 1,
                        at: Some(at.clone()),
                        updated: READ_AT.to_string(),
                    }],
                    named: [at.sha256.clone()].into(),
                    chapters_aside: false,
                },
            )]
            .into(),
        };
        let mut wrote = Wrote::default();
        wrote
            .member_paths
            .insert(member("a", 1).path, (v19, "raw".to_string()));
        let mut expected = table(&conn, "progress");
        let mut report = DeriveReport::default();

        read_through_volumes(&conn, &before, &wrote, &mut report).expect("reads through");

        if read {
            expected.push(read_to_the_end(&conn, 1, v19, "raw", "Series - v19.cbz", 3));
        }
        assert_eq!(
            (table(&conn, "progress"), report.read_through),
            (expected, usize::from(read)),
            "a reader at {at:?}"
        );
    }
}

/// Volume 18's chapter edition [a, b, c, d, e] as a hand-built [`Before`]
/// holds it, readers 1 to 3 in e, and a [`Wrote`] filing a and b on volume
/// 19 and c and d on volume 20. Every reader read both volumes through: six
/// marks from one source edition, put in page order once for all of them.
#[test]
fn each_source_edition_is_put_in_page_order_once() {
    let tree = crate::tests::tempdir("chapters-read-through-once");
    archives(
        tree.path(),
        &[
            "raw/Series/Series - v18.cbz",
            "raw/Series/Series - v19.cbz",
            "raw/Series/Series - v20.cbz",
        ],
        4,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    derive::derive(&conn).expect("derives");
    a_reader(&conn, 2);
    a_reader(&conn, 3);
    let (v18, v19, v20) = (volume(&conn, 18), volume(&conn, 19), volume(&conn, 20));
    let readers = [
        (1, page_of("e", 0)),
        (2, page_of("e", 1)),
        (3, page_of("e", 2)),
    ];
    let before = Before {
        keys: [(
            (v18, "raw".to_string()),
            Stood {
                members: vec![
                    file(v18, "raw", "a", 2),
                    file(v18, "raw", "b", 2),
                    file(v18, "raw", "c", 2),
                    file(v18, "raw", "d", 2),
                    file(v18, "raw", "e", 3),
                ],
                entry: true,
                positions: readers
                    .iter()
                    .map(|(user_id, at)| Position {
                        user_id: *user_id,
                        at: Some(at.clone()),
                        updated: READ_AT.to_string(),
                    })
                    .collect(),
                named: ["e".to_string()].into(),
                chapters_aside: false,
            },
        )]
        .into(),
    };
    let mut wrote = Wrote::default();
    for (sha256, volume) in [("a", v19), ("b", v19), ("c", v20), ("d", v20)] {
        wrote.member_paths.insert(
            file(v18, "raw", sha256, 2).path,
            (volume, "raw".to_string()),
        );
    }
    // `table` reads by reader, then work.
    let mut volumes = [(v19, "Series - v19.cbz"), (v20, "Series - v20.cbz")];
    volumes.sort_unstable();
    let mut expected = table(&conn, "progress");
    let mut report = DeriveReport::default();
    PAGE_ORDERS.with(|built| built.set(0));

    read_through_volumes(&conn, &before, &wrote, &mut report).expect("reads through");
    // Each mark's id is made by the write, so the rows are read after it.
    for (user, _) in &readers {
        for (work, name) in volumes {
            expected.push(read_to_the_end(&conn, *user, work, "raw", name, 3));
        }
    }

    assert_eq!(
        (
            table(&conn, "progress"),
            report.read_through,
            PAGE_ORDERS.with(std::cell::Cell::get)
        ),
        (expected, 6, 1)
    );
}
