use std::sync::Barrier;

use rusqlite::{Connection, TransactionBehavior};

use super::{Direction, Entry, Target, Write, apply, entries};
use crate::{Library, schema};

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
