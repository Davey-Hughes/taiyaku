use std::sync::Barrier;

use rusqlite::{Connection, TransactionBehavior};

use super::{
    Direction::{self, Ltr, Rtl},
    Entry, Resolved, Target, Write, apply, entries, resolve,
};
use crate::{Library, account, schema};

const A: &str = "7e3c4438-6cb3-45be-93fa-7717bbdd405d";
const B: &str = "22d2fd40-1edc-47c4-ae9b-f980ffc83743";
const READER: i64 = 7;
const OTHER_READER: i64 = 8;
const LIBRARY: Target = Target::Library(42);
const SERIES: Target = Target::Series(42);
const WORK: Target = Target::Work(42);

fn insert_readers(conn: &Connection) {
    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash) VALUES (7, 'reader', '!'), (8, 'other', '!')",
    )
    .expect("accounts");
}

fn apply_write(
    db: &Library,
    user_id: i64,
    target: Target,
    direction: Option<Direction>,
    seed: bool,
    writer: &str,
    sequence: i64,
) {
    let mut conn = db.conn();
    let tx = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .expect("write transaction");
    apply(
        &tx,
        user_id,
        &Write {
            target,
            direction,
            seed,
            writer: writer.to_owned(),
            sequence,
        },
    )
    .expect("apply write");
    tx.commit().expect("commit write");
}

fn assert_entries(db: &Library, reader: i64, expected: &[(Target, Option<Direction>, i64)]) {
    let actual = entries(&db.conn(), reader).expect("read choices");
    assert_eq!(actual.len(), expected.len(), "{actual:?}");
    for &(target, direction, revision) in expected {
        assert!(
            actual.contains(&Entry {
                target,
                direction,
                revision,
            }),
            "missing {target:?}, {direction:?}, revision {revision} in {actual:?}",
        );
    }
}

#[test]
fn upgrade_48_and_reopen() {
    let dir = crate::tests::tempdir("reading-direction-upgrade");
    let path = dir.path().join("library.db");
    {
        let conn = Connection::open(&path).expect("open pre-upgrade database");
        schema::migrate_to_before_reading_direction(&conn).expect("migrate to 48");
        assert_eq!(schema::version(&conn).expect("on-disk version"), 48);
        insert_readers(&conn);
        conn.execute(
            "INSERT INTO series (id, sort_title) VALUES (42, 'Series')",
            [],
        )
        .expect("existing series");
    }

    {
        let db = Library::open(&path).expect("upgrade 48");
        assert_eq!(
            schema::version(&db.conn()).expect("upgraded version"),
            schema::SCHEMA_VERSION
        );
        assert_entries(&db, READER, &[]);
        apply_write(
            &db,
            READER,
            Target::Global,
            Some(Direction::Rtl),
            false,
            A,
            1,
        );
        apply_write(&db, READER, SERIES, None, false, A, 2);
        apply_write(
            &db,
            OTHER_READER,
            Target::Global,
            Some(Direction::Ltr),
            false,
            A,
            1,
        );
    }

    let db = Library::open(&path).expect("reopen upgraded database");
    let readers: Vec<(i64, String)> = db
        .conn()
        .prepare("SELECT id, name FROM user ORDER BY id")
        .expect("prepare account query")
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .expect("query accounts")
        .collect::<rusqlite::Result<_>>()
        .expect("read accounts");
    assert_eq!(
        readers,
        [
            (1, "local".into()),
            (7, "reader".into()),
            (8, "other".into())
        ]
    );
    apply_write(
        &db,
        READER,
        Target::Global,
        Some(Direction::Ltr),
        false,
        A,
        1,
    );
    assert_entries(
        &db,
        READER,
        &[(Target::Global, Some(Direction::Rtl), 1), (SERIES, None, 1)],
    );
    assert_entries(
        &db,
        OTHER_READER,
        &[(Target::Global, Some(Direction::Ltr), 1)],
    );
}

#[test]
fn retry_after_clear() {
    let db = Library::open_in_memory().expect("open library");
    insert_readers(&db.conn());
    db.conn()
        .execute(
            "INSERT INTO series (id, sort_title) VALUES (42, 'Series')",
            [],
        )
        .expect("series");

    apply_write(&db, READER, SERIES, Some(Direction::Rtl), false, A, 1);
    apply_write(&db, READER, SERIES, None, false, B, 1);
    apply_write(&db, READER, SERIES, Some(Direction::Rtl), false, A, 1);
    assert_entries(&db, READER, &[(SERIES, None, 2)]);
}

#[test]
fn first_seed_wins() {
    let dir = crate::tests::tempdir("reading-direction-seeds");
    let path = dir.path().join("library.db");
    let db = Library::open(&path).expect("open library");
    insert_readers(&db.conn());
    db.conn()
        .execute(
            "INSERT INTO series (id, sort_title) VALUES (42, 'Series')",
            [],
        )
        .expect("series");
    let other = Library::open(&path).expect("open second connection");
    let start = Barrier::new(2);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            start.wait();
            apply_write(
                &other,
                READER,
                Target::Global,
                Some(Direction::Ltr),
                true,
                B,
                1,
            );
        });
        start.wait();
        apply_write(
            &db,
            READER,
            Target::Global,
            Some(Direction::Rtl),
            true,
            A,
            1,
        );
    });
    let global = entries(&db.conn(), READER).expect("racing seeds");
    let [
        Entry {
            target: Target::Global,
            direction: Some(winner),
            revision: 1,
        },
    ] = global.as_slice()
    else {
        panic!("expected one global seed at revision 1: {global:?}");
    };
    drop(other);

    apply_write(&db, READER, SERIES, None, false, A, 2);
    apply_write(&db, READER, SERIES, Some(Direction::Ltr), true, B, 3);
    apply_write(&db, READER, SERIES, Some(Direction::Rtl), false, B, 2);
    assert_entries(
        &db,
        READER,
        &[(Target::Global, Some(*winner), 1), (SERIES, None, 1)],
    );
}

#[test]
fn deletion_is_scoped() {
    let db = Library::open_in_memory().expect("open library");
    insert_readers(&db.conn());
    db.conn()
        .execute_batch(
            "INSERT INTO library (id, name) VALUES (42, 'First'), (43, 'Second');
             INSERT INTO root (id, path) VALUES (1, '/shared');
             INSERT INTO library_root (library_id, root_id) VALUES (42, 1), (43, 1);
             INSERT INTO series (id, sort_title) VALUES (42, 'Series');
             INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
               VALUES (42, 'key', 'one-shot', 42, 'Work', 'rtl', 'raw');
             INSERT INTO edition (id, work_id, key, label) VALUES (1, 42, 'raw', 'Raw');
             INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
               VALUES (1, 0, 'volume.cbz', 'digest', 1, 1);",
        )
        .expect("work shared by two libraries");

    let global = (Target::Global, Some(Direction::Rtl), 1);
    let library = (LIBRARY, Some(Direction::Ltr), 1);
    let other_library = (Target::Library(43), Some(Direction::Rtl), 1);
    let series = (SERIES, None, 2);
    let work = (WORK, Some(Direction::Rtl), 1);
    for (index, target, direction) in [
        (1, global.0, global.1),
        (2, library.0, library.1),
        (3, other_library.0, other_library.1),
        (4, SERIES, Some(Direction::Ltr)),
        (5, work.0, work.1),
        (6, SERIES, None),
    ] {
        apply_write(&db, READER, target, direction, false, A, index);
    }
    apply_write(&db, OTHER_READER, WORK, Some(Direction::Ltr), false, A, 1);
    apply_write(
        &db,
        OTHER_READER,
        Target::Global,
        Some(Direction::Ltr),
        false,
        A,
        2,
    );
    let other_global = (Target::Global, Some(Direction::Ltr), 1);
    assert_entries(&db, READER, &[global, library, other_library, series, work]);

    db.conn()
        .execute("DELETE FROM library WHERE id = 42", [])
        .expect("delete library");
    assert_entries(&db, READER, &[global, other_library, series, work]);
    db.conn()
        .execute("DELETE FROM series WHERE id = 42", [])
        .expect("delete series");
    assert_entries(&db, READER, &[global, other_library, work]);
    db.conn()
        .execute("DELETE FROM work WHERE id = 42", [])
        .expect("delete work");
    apply_write(
        &db,
        READER,
        Target::Global,
        Some(Direction::Ltr),
        false,
        A,
        1,
    );
    assert_entries(&db, READER, &[global, other_library]);
    assert_entries(&db, OTHER_READER, &[other_global]);

    db.conn()
        .execute("DELETE FROM user WHERE id = 7", [])
        .expect("delete account");
    assert_entries(&db, READER, &[]);
    assert_entries(&db, OTHER_READER, &[other_global]);
    db.conn()
        .execute(
            "INSERT INTO user (id, name, password_hash) VALUES (7, 'replacement', '!')",
            [],
        )
        .expect("reuse account ID");
    apply_write(
        &db,
        READER,
        Target::Global,
        Some(Direction::Rtl),
        false,
        A,
        1,
    );
    assert_entries(&db, READER, &[global]);
    apply_write(
        &db,
        OTHER_READER,
        Target::Global,
        Some(Direction::Rtl),
        false,
        A,
        1,
    );
    assert_entries(&db, OTHER_READER, &[other_global]);
}

/// Libraries 3 and 4, each of one directory. Series 42 has a volume in each:
/// `first` in library 3's and `second` in library 4's. `one-shot`, in no
/// series, is in library 3's. Reader 7 is granted both.
fn shelves() -> Library {
    let db = Library::open_in_memory().expect("open library");
    insert_readers(&db.conn());
    db.conn()
        .execute_batch(
            "INSERT INTO library (id, name) VALUES (3, 'Third'), (4, 'Fourth');
             INSERT INTO root (id, path) VALUES (1, '/three'), (2, '/four');
             INSERT INTO library_root (library_id, root_id) VALUES (3, 1), (4, 2);
             INSERT INTO series (id, sort_title) VALUES (42, 'Series');
             INSERT INTO work (id, content_key, slug, series_id, title, reading, hub) VALUES
               (10, 'a', 'first', 42, 'First', 'rtl', 'raw'),
               (11, 'b', 'second', 42, 'Second', 'rtl', 'raw'),
               (12, 'c', 'one-shot', NULL, 'One Shot', 'rtl', 'raw');
             INSERT INTO edition (id, work_id, key, label) VALUES
               (1, 10, 'raw', 'Raw'), (2, 11, 'raw', 'Raw'), (3, 12, 'raw', 'Raw');
             INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id) VALUES
               (1, 0, '/three/first.cbz', 'a', 1, 1),
               (2, 0, '/four/second.cbz', 'b', 1, 2),
               (3, 0, '/three/one-shot.cbz', 'c', 1, 1);",
        )
        .expect("two libraries sharing a series");
    for library in [3, 4] {
        account::grant_library(&db.conn(), READER, library).expect("grant");
    }
    db
}

/// Set each choice for `user_id`, in order.
fn choose(db: &Library, user_id: i64, choices: &[(Target, Option<Direction>)]) {
    for (sequence, &(target, direction)) in (1..).zip(choices) {
        let writer = format!("{A}-{target:?}");
        apply_write(db, user_id, target, direction, false, &writer, sequence);
    }
}

/// What reader 7, with the grants it now has, is told of `slug`.
fn resolved(db: &Library, slug: &str, file_says: Direction) -> Option<Resolved> {
    let conn = db.conn();
    let access = account::access_for(&conn, READER).expect("access");
    resolve(&conn, READER, &access, slug, file_says).expect("resolve")
}

#[expect(
    clippy::unnecessary_wraps,
    reason = "compared with what `resolve` answers"
)]
fn told(direction: Direction, series: Option<i64>) -> Option<Resolved> {
    Some(Resolved { direction, series })
}

#[test]
fn the_series_choice_wins_over_its_library() {
    let db = shelves();
    choose(
        &db,
        READER,
        &[(SERIES, Some(Rtl)), (Target::Library(3), Some(Ltr))],
    );
    assert_eq!(resolved(&db, "first", Rtl), told(Rtl, Some(42)));
}

#[test]
fn a_library_choice_reaches_every_work_of_a_series_it_holds() {
    let db = shelves();
    choose(&db, READER, &[(Target::Library(3), Some(Ltr))]);
    assert_eq!(resolved(&db, "first", Rtl), told(Ltr, Some(42)));
    assert_eq!(resolved(&db, "second", Rtl), told(Ltr, Some(42)));
}

#[test]
fn a_library_choice_leaves_a_standalone_it_does_not_hold() {
    let db = shelves();
    choose(&db, READER, &[(Target::Library(4), Some(Ltr))]);
    assert_eq!(resolved(&db, "one-shot", Rtl), told(Rtl, None));
}

#[test]
fn a_library_choice_leaves_a_series_it_does_not_hold() {
    let db = shelves();
    db.conn()
        .execute("UPDATE member SET root_id = 1 WHERE root_id = 2", [])
        .expect("move the series' last file out of library 4");
    choose(&db, READER, &[(Target::Library(4), Some(Ltr))]);
    assert_eq!(resolved(&db, "first", Rtl), told(Rtl, Some(42)));
    assert_eq!(resolved(&db, "second", Rtl), told(Rtl, Some(42)));
}

#[test]
fn libraries_that_disagree_do_not_count() {
    let disagreeing = [
        (Target::Library(3), Some(Ltr)),
        (Target::Library(4), Some(Rtl)),
    ];
    let db = shelves();
    choose(&db, READER, &disagreeing);
    assert_eq!(resolved(&db, "first", Rtl), told(Rtl, Some(42)));
    choose(&db, READER, &[(Target::Global, Some(Ltr))]);
    assert_eq!(resolved(&db, "first", Rtl), told(Ltr, Some(42)));
}

#[test]
fn a_cleared_library_choice_does_not_disagree() {
    let db = shelves();
    choose(
        &db,
        READER,
        &[(Target::Library(3), Some(Ltr)), (Target::Library(4), None)],
    );
    assert_eq!(resolved(&db, "first", Rtl), told(Ltr, Some(42)));
}

/// Library 3's directory is library 4's too, so the account still sees all it
/// holds: the grant alone tells the two apart.
#[test]
fn a_library_the_account_is_not_granted_does_not_count() {
    let db = shelves();
    db.conn()
        .execute(
            "INSERT INTO library_root (library_id, root_id) VALUES (4, 1)",
            [],
        )
        .expect("share the directory");
    choose(&db, READER, &[(Target::Library(3), Some(Ltr))]);
    assert_eq!(resolved(&db, "first", Rtl), told(Ltr, Some(42)));
    account::revoke_library(&db.conn(), READER, 3).expect("revoke");
    assert_eq!(resolved(&db, "first", Rtl), told(Rtl, Some(42)));
}

#[test]
fn a_file_that_says_ltr_wins_over_the_global_choice() {
    let db = shelves();
    choose(&db, READER, &[(Target::Global, Some(Rtl))]);
    assert_eq!(resolved(&db, "first", Ltr), told(Ltr, Some(42)));
}

#[test]
fn a_library_choice_wins_over_what_the_file_says() {
    let db = shelves();
    choose(&db, READER, &[(Target::Library(3), Some(Rtl))]);
    assert_eq!(resolved(&db, "first", Ltr), told(Rtl, Some(42)));
}

#[test]
fn a_standalone_has_its_own_choice() {
    let db = shelves();
    let one_shot = Target::Work(12);
    choose(
        &db,
        READER,
        &[(one_shot, Some(Ltr)), (Target::Library(3), Some(Rtl))],
    );
    assert_eq!(resolved(&db, "one-shot", Rtl), told(Ltr, None));
    apply_write(&db, READER, one_shot, None, false, B, 1);
    assert_eq!(
        resolved(&db, "one-shot", Ltr),
        told(Rtl, None),
        "with its own choice cleared, its library's counts"
    );
}

#[test]
fn a_choice_from_before_a_book_joined_a_series_does_not_count() {
    let db = shelves();
    choose(&db, READER, &[(Target::Work(12), Some(Ltr))]);
    db.conn()
        .execute("UPDATE work SET series_id = 42 WHERE id = 12", [])
        .expect("file it in the series");
    assert_eq!(resolved(&db, "one-shot", Rtl), told(Rtl, Some(42)));
}

#[test]
fn another_accounts_choice_does_not_count() {
    let db = shelves();
    choose(&db, OTHER_READER, &[(SERIES, Some(Ltr))]);
    assert_eq!(resolved(&db, "first", Rtl), told(Rtl, Some(42)));
}

#[test]
fn nothing_chosen_is_right_to_left() {
    let db = shelves();
    assert_eq!(resolved(&db, "first", Rtl), told(Rtl, Some(42)));
    assert_eq!(resolved(&db, "one-shot", Rtl), told(Rtl, None));
}

#[test]
fn a_slug_no_work_has_resolves_to_nothing() {
    let db = shelves();
    choose(&db, READER, &[(Target::Global, Some(Ltr))]);
    assert_eq!(resolved(&db, "absent", Ltr), None);
}
