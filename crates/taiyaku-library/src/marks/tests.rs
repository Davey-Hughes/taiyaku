use super::*;
use crate::account::Access;
use crate::{
    EndObservation, Progress,
    saves::{Knew, SaveId},
    state::{self, Checked, Landed, Numbering, Put},
};
use crate::{Library, account, browse, derive, scan};

fn restricted_editions() -> (Library, i64) {
    let (library, _, raw, _en_dir, _raw_dir) = browse::tests::two_root_library();
    let work = {
        let conn = library.conn();
        conn.execute_batch(
            "INSERT INTO library (id, name) VALUES (80, 'Hidden');
             INSERT INTO user (id, name, password_hash, every_library) VALUES (2, 'reader', '!', 0);
             INSERT INTO user_library (user_id, library_id) VALUES (2, 70);
             UPDATE work SET hub = 'en';
             INSERT INTO edition (work_id, key, label) SELECT id, 'a-hidden', 'Hidden' FROM work;
             INSERT INTO root (path) VALUES ('/hidden');
             INSERT INTO library_root (root_id, library_id)
               SELECT id, 80 FROM root WHERE path = '/hidden';",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
             SELECT e.id, 0, '/hidden/volume.cbz', m.sha256, m.pages, r.id
               FROM edition e CROSS JOIN member m CROSS JOIN root r
              WHERE e.key = 'a-hidden' AND m.root_id = ?1 AND r.path = '/hidden'",
            [raw],
        )
        .unwrap();
        let work = conn
            .query_row("SELECT id FROM work", [], |row| row.get(0))
            .unwrap();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated, completed_at, read_count)
             VALUES (2, ?1, 'a-hidden', 0, '2099-01-01 00:00:00', NULL, 0),
                    (2, ?1, 'raw', 0, '2099-01-01 00:00:00', '2026-12-12', 3),
                    (2, ?1, 'en', 0, '2099-01-01 00:00:00', NULL, 0),
                    (1, ?1, 'raw', 1, '2026-12-13 08:00:00', NULL, 0)",
            [work],
        ).unwrap();
        work
    };
    (library, work)
}

fn on_works(conn: &Connection, user: i64, works: Vec<i64>, action: Action) -> Prepared {
    prepare(
        conn,
        user,
        None,
        &Selection {
            works,
            series: vec![],
        },
        action,
    )
    .unwrap()
}

fn save(
    conn: &Connection,
    library: &Library,
    arrival: Arrival,
    work: i64,
    user: i64,
    edition: &str,
    slot: u32,
) -> Landed {
    state::put_progress_in_order(
        conn,
        library.progress_order(),
        arrival,
        work,
        user,
        &Progress {
            edition: edition.into(),
            slot,
        },
        Numbering::Store,
    )
    .unwrap()
}

#[test]
fn unread_clears_only_my_positions() {
    let (library, work) = restricted_editions();
    let conn = library.conn();
    conn.execute(
        "INSERT INTO note (user_id, id, work_id, edition, slot, body, created, updated)
         VALUES (2, 'mine', ?1, 'raw', 1, 'keep me', '2026-12-12', '2026-12-13')",
        [work],
    )
    .unwrap();
    let prepared = on_works(&conn, 2, vec![work], Action::Unread);
    let other = state::progress(&conn, work, 1).unwrap();
    assert_eq!(other.len(), 1);
    apply(
        &conn,
        library.progress_order(),
        Arrival::next(),
        &prepared,
        |_| unreachable!(),
    )
    .unwrap();

    assert!(state::progress(&conn, work, 2).unwrap().is_empty());
    assert_eq!(state::progress(&conn, work, 1).unwrap(), other);
    let note: (String, String, u32, String, String) = conn
        .query_row(
            "SELECT id, edition, slot, body, updated FROM note WHERE user_id = 2 AND work_id = ?1",
            [work],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            },
        )
        .unwrap();
    assert_eq!(
        note,
        (
            "mine".into(),
            "raw".into(),
            1,
            "keep me".into(),
            "2026-12-13".into()
        )
    );
}

#[test]
fn read_wins_without_erasing_other_editions() {
    let (library, work) = restricted_editions();
    let conn = library.conn();
    // Leave raw as the first restorable position when the hidden row is skipped.
    conn.execute(
        "UPDATE progress SET updated = '2098-01-01 00:00:00' WHERE edition = 'en'",
        [],
    )
    .unwrap();
    let grant = account::access_for(&conn, 2).unwrap();
    let reader_positions =
        || state::progress_anchored_for_reader(&conn, work, 2, Numbering::Store, &grant).unwrap();
    let before = reader_positions();
    assert_eq!(
        before
            .iter()
            .map(|p| p.edition.as_str())
            .collect::<Vec<_>>(),
        ["a-hidden", "raw", "en"]
    );
    let prepared = on_works(&conn, 2, vec![work], Action::Read);
    apply(
        &conn,
        library.progress_order(),
        Arrival::next(),
        &prepared,
        |_| unreachable!(),
    )
    .unwrap();

    let positions = reader_positions();
    let first = &positions[0];
    assert_eq!((&*first.edition, first.slot), ("raw", 1));
    let digest: String = conn.query_row(
        "SELECT m.sha256 FROM member m JOIN edition e ON m.edition_id = e.id WHERE e.key = 'raw'",
        [],
        |row| row.get(0),
    ).unwrap();
    let at = taiyaku_core::MemberPage {
        sha256: digest,
        nth: 0,
        page: 1,
        half: None,
    };
    assert_eq!(first.at.as_ref(), Some(&at));
    assert_eq!(first.end, Some(EndObservation::Comic { at }));
    assert_eq!(&positions[1..], &[before[0].clone(), before[2].clone()]);
    let counters = conn
        .query_row(
            "SELECT completed_at, read_count FROM progress WHERE user_id = 2 AND edition = 'raw'",
            [],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, u32>(1)?)),
        )
        .unwrap();
    assert_eq!(counters, ("2026-12-12".into(), 3));

    assert_eq!(
        save(&conn, &library, Arrival::next(), work, 2, "en", 0),
        Landed::Written
    );
    let positions = reader_positions();
    assert_eq!(
        (&*positions[0].edition, positions[0].slot, &positions[0].end),
        ("en", 0, &None)
    );
}

#[test]
fn empty_unread_still_orders_saves() {
    let (library, ..) = browse::tests::two_root_library();
    let conn = library.conn();
    let work = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .unwrap();
    let (early, late) = (Arrival::next(), Arrival::next());
    let prepared = on_works(&conn, 1, vec![work], Action::Unread);
    apply(
        &conn,
        library.progress_order(),
        late,
        &prepared,
        |_| unreachable!(),
    )
    .unwrap();
    assert_eq!(
        save(&conn, &library, early, work, 1, "raw", 0),
        Landed::Superseded
    );
    assert!(state::progress(&conn, work, 1).unwrap().is_empty());
}

fn add_second_work(conn: &Connection) -> [i64; 2] {
    let first = conn
        .query_row("SELECT id FROM work", [], |row| row.get::<_, i64>(0))
        .unwrap();
    conn.execute_batch(
        "INSERT INTO work (content_key, slug, series_id, title, reading, hub)
         SELECT 'second-content', 'second-work', series_id, 'Second', reading, 'raw' FROM work;
         INSERT INTO edition (work_id, key, label)
         SELECT id, 'raw', 'Raw' FROM work WHERE slug = 'second-work';
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT e.id, 0, m.path, m.sha256, m.pages, m.root_id
           FROM edition e CROSS JOIN member m JOIN edition old ON old.id = m.edition_id
           JOIN work w ON e.work_id = w.id
          WHERE w.slug = 'second-work' AND e.work_id <> old.work_id AND old.key = 'raw';",
    )
    .unwrap();
    let second = conn
        .query_row(
            "SELECT id FROM work WHERE slug = 'second-work'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    [first, second]
}

#[test]
fn newer_save_beats_one_work_in_a_batch() {
    for through_series in [false, true] {
        check_partial_supersession(through_series);
    }
}

fn check_partial_supersession(through_series: bool) {
    let (library, ..) = browse::tests::two_root_library();
    let conn = library.conn();
    let [first, second] = add_second_work(&conn);
    conn.execute("UPDATE work SET hub = 'raw'", []).unwrap();
    let (earlier, mark, later) = (Arrival::next(), Arrival::next(), Arrival::next());
    let prepared = if through_series {
        conn.execute("UPDATE work SET series_id = NULL WHERE id = ?1", [second])
            .unwrap();
        let series = conn
            .query_row("SELECT series_id FROM work WHERE id = ?1", [first], |row| {
                row.get(0)
            })
            .unwrap();
        prepare(
            &conn,
            1,
            None,
            &Selection {
                works: vec![second],
                series: vec![series],
            },
            Action::Read,
        )
        .unwrap()
    } else {
        on_works(&conn, 1, vec![first, second], Action::Read)
    };
    assert_eq!(
        save(&conn, &library, later, first, 1, "en", 0),
        Landed::Written
    );
    conn.execute(
        "UPDATE member SET pages = 0 WHERE edition_id =
            (SELECT id FROM edition WHERE work_id = ?1 AND key = 'en')",
        [first],
    )
    .unwrap();
    if through_series {
        conn.execute("UPDATE work SET series_id = NULL WHERE id = ?1", [first])
            .unwrap();
    }

    apply(
        &conn,
        library.progress_order(),
        mark,
        &prepared,
        |_| unreachable!(),
    )
    .expect("the superseded work cannot block the unrelated mark");
    let first_positions = state::progress(&conn, first, 1).unwrap();
    let [first_position] = first_positions.as_slice() else {
        panic!("the superseded work kept exactly one row: {first_positions:?}");
    };
    assert_eq!(
        (
            &*first_position.edition,
            first_position.slot,
            &first_position.end
        ),
        ("en", 0, &None)
    );
    let second_positions = state::progress(&conn, second, 1).unwrap();
    assert_eq!(
        (&*second_positions[0].edition, second_positions[0].slot),
        ("raw", 1)
    );
    assert!(matches!(
        second_positions[0].end,
        Some(EndObservation::Comic { .. })
    ));
    assert_eq!(
        save(&conn, &library, earlier, second, 1, "raw", 0),
        Landed::Superseded
    );
}

#[test]
fn failed_batch_publishes_no_arrival() {
    let (library, ..) = browse::tests::two_root_library();
    let conn = library.conn();
    let [first, second] = add_second_work(&conn);
    conn.execute_batch(
        "CREATE TABLE refused_at_commit (
           work_id INTEGER REFERENCES work(id) DEFERRABLE INITIALLY DEFERRED);
         CREATE TRIGGER refuse_second_work AFTER INSERT ON progress
         WHEN NEW.work_id = (SELECT id FROM work WHERE slug = 'second-work')
         BEGIN INSERT INTO refused_at_commit VALUES (-1); END;",
    )
    .unwrap();
    let (earlier, batch) = (Arrival::next(), Arrival::next());
    let prepared = on_works(&conn, 1, vec![first, second], Action::Read);
    let failed = apply(
        &conn,
        library.progress_order(),
        batch,
        &prepared,
        |_| unreachable!(),
    );
    assert!(
        matches!(&failed, Err(MarkError::Store(why)) if why.ends_with("FOREIGN KEY constraint failed")),
        "{failed:?}"
    );
    for work in [first, second] {
        assert!(state::progress(&conn, work, 1).unwrap().is_empty());
    }
    assert_eq!(
        save(&conn, &library, earlier, first, 1, "raw", 0),
        Landed::Written
    );
}

#[test]
fn changed_grant_or_series_membership_refuses_the_batch() {
    let (library, work) = restricted_editions();
    let conn = library.conn();
    let series = conn
        .query_row("SELECT series_id FROM work WHERE id = ?1", [work], |row| {
            row.get(0)
        })
        .unwrap();
    let prepared = prepare(
        &conn,
        2,
        Some(70),
        &Selection {
            works: vec![],
            series: vec![series],
        },
        Action::Unread,
    )
    .unwrap();
    let before = state::progress(&conn, work, 2).unwrap();
    let apply = || {
        apply(
            &conn,
            library.progress_order(),
            Arrival::next(),
            &prepared,
            |_| unreachable!(),
        )
    };
    account::revoke_library(&conn, 2, 70).unwrap();
    assert_eq!(apply(), Err(MarkError::Changed));
    assert_eq!(state::progress(&conn, work, 2).unwrap(), before);
    account::grant_library(&conn, 2, 70).unwrap();
    conn.execute("UPDATE work SET series_id = NULL WHERE id = ?1", [work])
        .unwrap();
    assert_eq!(
        apply(),
        Err(MarkError::Changed),
        "membership lost a pending work"
    );
    assert_eq!(state::progress(&conn, work, 2).unwrap(), before);
    conn.execute(
        "UPDATE work SET series_id = ?1 WHERE id = ?2",
        [series, work],
    )
    .unwrap();
    let [_, second] = add_second_work(&conn);
    assert_eq!(
        apply(),
        Err(MarkError::Changed),
        "membership grew after preparation"
    );
    assert_eq!(state::progress(&conn, work, 2).unwrap(), before);
    conn.execute("UPDATE work SET series_id = NULL WHERE id = ?1", [second])
        .unwrap();
    let clear_id = apply()
        .expect("unread mark applies")
        .expect("unread mark returns a clear id");
    assert_eq!(
        state::progress_clear_in(&conn, work, 2).unwrap().as_deref(),
        Some(clear_id.as_str())
    );
}

#[test]
fn epub_proof_requires_verification_of_the_current_revision() {
    let dir = crate::tests::tempdir("mark-book");
    let _ = taiyaku_read::test_support::epub(dir.path(), "Story.epub", &["First.", "Last."]);
    let library = Library::open_in_memory().unwrap();
    let conn = library.conn();
    let root = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Books")).unwrap();
    scan::scan_root(&conn, &root).unwrap();
    derive::derive(&conn).unwrap();
    let work = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .unwrap();
    let prepared = on_works(&conn, 1, vec![work], Action::Read);
    let [book] = prepared.books() else {
        panic!("expected one EPUB")
    };
    let apply = |verify: fn(&BookInput) -> bool| {
        apply(
            &conn,
            library.progress_order(),
            Arrival::next(),
            &prepared,
            verify,
        )
    };

    assert_eq!(apply(|_| false), Err(MarkError::Changed));
    assert!(state::progress(&conn, work, 1).unwrap().is_empty());
    conn.execute_batch("UPDATE member SET pages = 3; UPDATE scan_entry SET pages = 3;")
        .unwrap();
    let current = on_works(&conn, 1, vec![work], Action::Read);
    let [new_book] = current.books() else {
        panic!("the new scan also has a usable EPUB ending");
    };
    assert_ne!(new_book.revision, book.revision);
    assert_eq!(apply(|_| true), Err(MarkError::Changed));
    assert!(state::progress(&conn, work, 1).unwrap().is_empty());
    conn.execute_batch("UPDATE member SET pages = 2; UPDATE scan_entry SET pages = 2;")
        .unwrap();
    assert_eq!(apply(|input| input.block_count == 2), Ok(None));
    let positions = state::progress(&conn, work, 1).unwrap();
    assert_eq!(positions[0].slot, 1);
    assert_eq!(
        positions[0].end,
        Some(EndObservation::Epub {
            revision: book.revision.clone()
        })
    );
}

#[test]
fn read_refuses_an_imported_timestamp_it_cannot_sort_after() {
    let (library, work) = restricted_editions();
    let conn = library.conn();
    conn.execute(
        "UPDATE progress SET updated = 'not a timestamp' WHERE edition = 'a-hidden'",
        [],
    )
    .unwrap();
    let before = state::progress(&conn, work, 2).unwrap();
    let prepared = on_works(&conn, 2, vec![work], Action::Read);
    assert!(matches!(
        apply(
            &conn,
            library.progress_order(),
            Arrival::next(),
            &prepared,
            |_| unreachable!()
        ),
        Err(MarkError::Store(_))
    ));
    assert_eq!(state::progress(&conn, work, 2).unwrap(), before);
}

#[test]
fn scoped_series_and_explicit_work_resolve_once() {
    let (library, _, raw, _en_dir, raw_dir) = browse::tests::two_root_library();
    let conn = library.conn();
    scan::tests::write_pages(&raw_dir.path().join("Series").join("Series - v02"), 3);
    let root = scan::roots(&conn)
        .expect("lists directories")
        .into_iter()
        .find(|r| r.id == raw)
        .expect("raw directory");
    scan::scan_root(&conn, &root).expect("scans the second volume");
    derive::derive(&conn).expect("derives the second volume");
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (80, 'Raw');
         INSERT INTO user (id, name, password_hash, every_library) VALUES (2, 'reader', '!', 0);
         INSERT INTO user_library (user_id, library_id) VALUES (2, 70), (2, 80);
         UPDATE work SET hub = 'en' WHERE volume = 1;",
    )
    .expect("sets up the reader and makes the English edition the hub");
    conn.execute(
        "UPDATE library_root SET library_id = 80 WHERE root_id = ?1",
        [raw],
    )
    .expect("puts the raw directory in B without regrouping the works");
    let (first, series): (i64, i64) = conn
        .query_row("SELECT id, series_id FROM work WHERE volume = 1", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("first work and series");
    let second: i64 = conn
        .query_row("SELECT id FROM work WHERE volume = 2", [], |r| r.get(0))
        .expect("second work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (2, ?1, 'en', 0, '2026-12-13 08:00:00'),
                (2, ?1, 'raw', 0, '2026-12-13 09:00:00')",
        [first],
    )
    .expect("the reader last opened the raw edition");
    let before = conn.total_changes();
    let prepare_read = |selection: &Selection| prepare(&conn, 2, Some(70), selection, Action::Read);
    let selection = Selection {
        works: vec![first, first],
        series: vec![series, series],
    };
    let targets = |prepared: Prepared| {
        prepared
            .targets
            .into_iter()
            .map(|target| (target.work, target.read.unwrap().edition.key))
            .collect::<Vec<_>>()
    };
    assert_eq!(
        targets(prepare_read(&selection).expect("the series is listed in A")),
        [(first, "raw".into())],
        "only the first volume participates, and the account opens B's edition"
    );
    for work in [second, second + 1] {
        assert_eq!(
            prepare_read(&Selection {
                works: vec![first, work],
                series: vec![series],
            }),
            Err(MarkError::Changed),
            "an explicit outside-listing or nonexistent work refuses the entire selection"
        );
    }
    assert_eq!(conn.total_changes(), before, "preparation does not write");

    conn.execute("UPDATE work SET hub = 'raw' WHERE id = ?1", [first])
        .expect("makes raw the hub before hiding it");
    account::revoke_library(&conn, 2, 80).expect("revokes B");
    assert_eq!(
        targets(prepare_read(&selection).expect("the series is still listed in A")),
        [(first, "en".into())],
        "the newest position and the hub are both hidden, so the reader opens en"
    );
    let read_unscoped =
        |works, series| prepare(&conn, 2, None, &Selection { works, series }, Action::Read);
    assert_eq!(read_unscoped(vec![second], vec![]), Err(MarkError::Changed));
    assert_eq!(
        read_unscoped(vec![], vec![series + 1]),
        Err(MarkError::Changed)
    );
    account::grant_library(&conn, 2, 80).expect("grants B again");
    conn.execute(
        "UPDATE work SET missing_since = '2026-12-14 00:00:00' WHERE id = ?1",
        [second],
    )
    .expect("marks the second work missing");
    assert_eq!(
        targets(read_unscoped(vec![], vec![series]).expect("omits the missing sibling")),
        [(first, "raw".into())]
    );
    assert_eq!(read_unscoped(vec![second], vec![]), Err(MarkError::Changed));
    account::revoke_library(&conn, 2, 70).expect("revokes A");
    account::revoke_library(&conn, 2, 80).expect("revokes B");
    assert_eq!(read_unscoped(vec![first], vec![]), Err(MarkError::Changed));
    assert_eq!(read_unscoped(vec![], vec![series]), Err(MarkError::Changed));
}

#[test]
fn read_mark_opens_the_first_position_the_reader_can_restore() {
    let (library, [_, visible, hidden], (work, raw), _dirs) =
        crate::finished::tests::three_member_edition();
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (80, 'Hidden');
         INSERT INTO user (id, name, password_hash, every_library) VALUES (2, 'reader', '!', 0);
         INSERT INTO user_library (user_id, library_id)
          SELECT 2, id FROM library WHERE name = 'Manga';
         UPDATE work SET hub = 'en';
         INSERT INTO edition (work_id, key, label)
          SELECT id, 'en', 'Hub' FROM work UNION ALL SELECT id, 'hidden', 'Hidden' FROM work;",
    )
    .expect("the preferred edition differs from the new hub");
    conn.execute(
        "UPDATE library_root SET library_id = 80 WHERE root_id <> ?1",
        [visible],
    )
    .expect("only the middle member of the preferred edition stays in Manga");
    for (key, root) in [("en", visible), ("hidden", hidden)] {
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
             SELECT e.id, 0, m.path, m.sha256, m.pages, m.root_id
               FROM edition e CROSS JOIN member m
              WHERE e.key = ?1 AND m.root_id = ?2",
            rusqlite::params![key, root],
        )
        .expect("gives the hub a visible member and the hidden edition a hidden member");
    }
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (2, ?1, 'hidden', 0, '2026-12-13 10:00:00'),
                (2, ?1, ?2, 4, '2026-12-13 09:00:00'),
                (2, ?1, 'en', 0, '2026-12-13 08:00:00')",
        rusqlite::params![work, raw],
    )
    .expect("stores three positions in recency order");
    let selection = Selection {
        works: vec![work],
        series: vec![],
    };
    let opens = || {
        prepare(&conn, 2, None, &selection, Action::Read)
            .expect("the mark has a usable end")
            .targets
            .into_iter()
            .next()
            .unwrap()
            .read
            .unwrap()
            .edition
            .key
    };
    let after_hidden_edition = opens();
    conn.execute("DELETE FROM progress WHERE edition = 'hidden'", [])
        .expect("leaves the preferred edition's position first");
    conn.execute("UPDATE progress SET slot = 10 WHERE edition = ?1", [&raw])
        .expect("slot 10 is on the hidden tail, within the full edition");
    let hidden_page = opens();
    conn.execute("UPDATE progress SET slot = 11 WHERE edition = ?1", [&raw])
        .expect("slot 11 is outside even the full edition");
    let outside = opens();
    conn.execute(
        "UPDATE progress SET at_sha256 = (SELECT sha256 FROM member WHERE root_id = ?2 LIMIT 1),
                             at_nth = 0, at_page = 0
          WHERE edition = ?1",
        rusqlite::params![raw, visible],
    )
    .expect("the anchor can resolve the out-of-date stored slot");
    let reanchored = opens();
    assert_eq!(
        [after_hidden_edition, hidden_page, outside, reanchored],
        [raw.clone(), raw.clone(), "en".into(), raw],
        "skip a hidden edition and an outside position; keep a hidden page and a resolved anchor"
    );
}

#[test]
fn selection_respects_overlapping_root_reach() {
    let nested = crate::reach::tests::nested_libraries(false);
    let conn = nested.library.conn();
    let work: i64 = conn
        .query_row(
            "SELECT id FROM work WHERE slug = 'kids-book-v01'",
            [],
            |r| r.get(0),
        )
        .expect("a work held by the nested root alone");
    let selection = Selection {
        works: vec![work],
        series: vec![],
    };
    let read = || {
        prepare(
            &conn,
            nested.manga_reader,
            Some(nested.manga),
            &selection,
            Action::Read,
        )
    };
    assert_eq!(
        read().expect("A reaches the nested root").targets[0].work,
        work
    );
    conn.execute(
        "UPDATE root SET exclude_globs = 'kids/' WHERE id = ?1",
        [nested.m],
    )
    .expect("cuts reach to the nested root");
    assert_eq!(read(), Err(MarkError::Changed));
}

#[test]
fn an_administrator_keeps_the_readers_access_after_promotion() {
    let nested = crate::reach::tests::nested_libraries(false);
    let conn = nested.library.conn();
    let work: i64 = conn
        .query_row(
            "SELECT id FROM work WHERE slug = 'manga-book-v01'",
            [],
            |r| r.get(0),
        )
        .expect("a volume outside the Kids grant");
    let selection = Selection {
        works: vec![work],
        series: vec![],
    };
    let read = || {
        prepare(
            &conn,
            nested.kids_reader,
            Some(nested.manga),
            &selection,
            Action::Read,
        )
    };
    assert_eq!(read(), Err(MarkError::Changed));
    conn.execute(
        "UPDATE user SET role = 'admin' WHERE id = ?1",
        [nested.kids_reader],
    )
    .expect("promotes the restricted reader, keeping their stored grant");
    assert_eq!(
        read().expect("the administrator can open A").targets[0].work,
        work
    );
}

#[test]
fn large_selections_keep_every_target_in_work_order() {
    let (library, en, _, _en_dir, _raw_dir) = browse::tests::two_root_library();
    let conn = library.conn();
    conn.execute_batch(
        "WITH RECURSIVE ids(n) AS (VALUES(1001) UNION ALL SELECT n + 1 FROM ids WHERE n < 1805)
          INSERT INTO series (id, sort_title) SELECT n, 'Series ' || n FROM ids;
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
          SELECT id, 'content-' || id, 'work-' || id, id, sort_title, 'rtl', 'raw'
            FROM series WHERE id >= 1001;
         INSERT INTO edition (work_id, key, label)
          SELECT id, 'raw', 'Raw' FROM work WHERE id >= 1001;",
    )
    .expect("sets up 805 different volumes and series with no openable pages");
    let mut selection = Selection {
        works: (1001..=1805).rev().collect(),
        series: (1001..=1805).rev().collect(),
    };
    let prepared = prepare(&conn, 1, None, &selection, Action::Unread)
        .expect("unread accepts every visible work without an openable end");
    assert!(
        prepared
            .targets
            .iter()
            .map(|target| target.work)
            .eq(1001..=1805),
        "all requested IDs survive the chunk boundaries and are deduplicated"
    );
    assert_eq!(
        prepare(&conn, 1, None, &selection, Action::Read),
        Err(MarkError::Changed)
    );
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT e.id, 0, m.path, m.sha256, m.pages, m.root_id
           FROM edition e CROSS JOIN member m
          WHERE e.work_id >= 1001 AND m.root_id = ?1",
        [en],
    )
    .expect("every selected edition now has a copy of the scanned two-page member");
    let read = prepare(&conn, 1, None, &selection, Action::Read).expect("resolves every end");
    assert!(
        read.targets
            .iter()
            .map(|target| (target.work, target.read.as_ref().unwrap().end.slot))
            .eq((1001..=1805).map(|work| (work, 1))),
        "the read batch includes the ends of later chunks"
    );
    selection.works.push(1806);
    assert_eq!(
        prepare(&conn, 1, None, &selection, Action::Unread),
        Err(MarkError::Changed)
    );
    selection.works.pop();
    selection.series.push(1806);
    assert_eq!(
        prepare(&conn, 1, None, &selection, Action::Unread),
        Err(MarkError::Changed)
    );
}

#[test]
fn empty_and_nonpositive_selections_are_invalid() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    for selection in [
        Selection::default(),
        Selection {
            works: vec![1, 0],
            series: vec![],
        },
        Selection {
            works: vec![],
            series: vec![-1],
        },
    ] {
        assert_eq!(
            prepare(&conn, 1, None, &selection, Action::Read),
            Err(MarkError::Invalid)
        );
    }
}

#[test]
fn resolution_inside_the_write_snapshot_detects_replaced_targets() {
    let (library, _, _, _en_dir, _raw_dir) = browse::tests::two_root_library();
    let conn = library.conn();
    let (work, series): (i64, i64) = conn
        .query_row("SELECT id, series_id FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("one volume in one series");
    conn.execute("UPDATE work SET hub = 'en' WHERE id = ?1", [work])
        .expect("the work opens in en without a position");
    let selection = Selection {
        works: vec![work],
        series: vec![series],
    };
    let prepared = prepare(&conn, 1, None, &selection, Action::Read).expect("prepares the mark");
    let tx = rusqlite::Transaction::new_unchecked(&conn, rusqlite::TransactionBehavior::Immediate)
        .expect("takes the write snapshot");
    let recheck = || resolve(&tx, 1, Scope::All, &selection, Action::Read, None);
    assert_eq!(recheck().unwrap(), prepared);
    tx.execute(
        "UPDATE work SET content_key = 'replacement' WHERE id = ?1",
        [work],
    )
    .expect("sets a new content identity at the same ID");
    let changed_identity = recheck().expect("still visible");
    assert_ne!(changed_identity, prepared);
    tx.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 0)",
        [work],
    )
    .expect("opens another edition");
    let changed_opening = recheck().expect("the other edition is visible");
    assert_ne!(changed_opening, changed_identity);
    tx.execute(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition",
        [],
    )
    .expect("changes the end to the second half of a spread");
    assert_ne!(recheck(), Ok(changed_opening));
    tx.execute("UPDATE work SET series_id = NULL WHERE id = ?1", [work])
        .expect("removes the last work of the selected series");
    assert_eq!(recheck(), Err(MarkError::Changed));
}

#[test]
fn a_read_mark_gives_the_position_a_new_id() {
    let (library, work) = restricted_editions();
    let conn = library.conn();
    let ids = |conn: &Connection| -> Vec<(String, Option<String>)> {
        conn.prepare("SELECT edition, save_id FROM progress WHERE user_id = 2 ORDER BY edition")
            .and_then(|mut statement| {
                statement
                    .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
                    .collect()
            })
            .unwrap()
    };
    let before = ids(&conn);
    let prepared = on_works(&conn, 2, vec![work], Action::Read);
    apply(
        &conn,
        library.progress_order(),
        Arrival::next(),
        &prepared,
        |_| unreachable!(),
    )
    .unwrap();

    let after = ids(&conn);
    let changed: Vec<_> = before.iter().zip(&after).filter(|(b, a)| b != a).collect();
    assert_eq!(
        changed.len(),
        1,
        "one position was written: {before:?} {after:?}"
    );
    assert!(
        changed[0].1.1.is_some(),
        "the marked position carries an id"
    );
}

/// A save that knew nothing, or sent no list, is told what a mark that arrived
/// after it left: no position, or the finish in the other edition.
#[test]
fn a_save_overtaken_by_a_mark_is_refused() {
    let nothing = Knew::default();
    for (action, left, knew) in [
        (Action::Unread, None, Some(&nothing)),
        (Action::Unread, None, None),
        (Action::Read, Some("raw"), Some(&nothing)),
        (Action::Read, Some("raw"), None),
    ] {
        let case = format!("{action:?}, knew {knew:?}");
        let (library, ..) = browse::tests::two_root_library();
        let conn = library.conn();
        conn.execute("UPDATE work SET hub = 'raw'", []).unwrap();
        let work = conn
            .query_row("SELECT id FROM work", [], |row| row.get(0))
            .unwrap();
        let (save, mark) = (Arrival::next(), Arrival::next());
        let prepared = on_works(&conn, 1, vec![work], action);
        apply(
            &conn,
            library.progress_order(),
            mark,
            &prepared,
            |_| unreachable!(),
        )
        .unwrap();

        let answer = state::put_checked_progress(
            &conn,
            library.progress_order(),
            save,
            work,
            1,
            Put::Place(&Progress {
                edition: "en".into(),
                slot: 0,
            }),
            Some(&SaveId::try_from("p1".to_string()).unwrap()),
            knew,
            None,
            Numbering::Store,
            |tx| state::progress_anchored_for_reader(tx, work, 1, Numbering::Store, &Access::Every),
            |_, _| Ok(None),
        )
        .unwrap();

        let Checked::Refused { positions, cleared } = answer else {
            panic!("{case}: the save was stored over the mark");
        };
        assert_eq!(cleared.is_some(), action == Action::Unread, "{case}");
        assert_eq!(
            positions.first().map(|p| p.edition.as_str()),
            left,
            "{case}"
        );
        assert!(
            positions
                .iter()
                .all(|p| matches!(p.end, Some(EndObservation::Comic { .. }))),
            "{case}: {positions:?}"
        );
        assert_eq!(
            state::progress(&conn, work, 1).unwrap().len(),
            positions.len()
        );
    }
}

#[test]
fn unread_records_and_replaces_clear_id_even_when_empty_and_read_leaves_it_alone() {
    let (library, ..) = browse::tests::two_root_library();
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .unwrap();
    assert!(state::progress(&conn, work, 1).unwrap().is_empty());
    assert_eq!(state::progress_clear_in(&conn, work, 1).unwrap(), None);

    let first_unread = on_works(&conn, 1, vec![work], Action::Unread);
    let first_clear = apply(
        &conn,
        library.progress_order(),
        Arrival::next(),
        &first_unread,
        |_| unreachable!(),
    )
    .unwrap()
    .expect("unread returns a clear id");
    assert_eq!(
        state::progress_clear_in(&conn, work, 1).unwrap().as_deref(),
        Some(first_clear.as_str())
    );
    assert!(
        SaveId::try_from(first_clear.clone()).is_ok(),
        "clear id uses SaveId grammar: {first_clear:?}"
    );

    let read = on_works(&conn, 1, vec![work], Action::Read);
    let read_clear = apply(
        &conn,
        library.progress_order(),
        Arrival::next(),
        &read,
        |_| unreachable!(),
    )
    .unwrap();
    assert_eq!(read_clear, None);
    assert_eq!(
        state::progress_clear_in(&conn, work, 1).unwrap().as_deref(),
        Some(first_clear.as_str())
    );

    let second_unread = on_works(&conn, 1, vec![work], Action::Unread);
    let second_clear = apply(
        &conn,
        library.progress_order(),
        Arrival::next(),
        &second_unread,
        |_| unreachable!(),
    )
    .unwrap()
    .expect("second unread returns a new clear id");
    assert_ne!(second_clear, first_clear);
    assert_eq!(
        state::progress_clear_in(&conn, work, 1).unwrap().as_deref(),
        Some(second_clear.as_str())
    );
    assert_eq!(state::progress_clear_in(&conn, work, 2).unwrap(), None);
}

#[test]
fn unread_skips_superseded_works_without_writing_progress_clear() {
    let (library, ..) = browse::tests::two_root_library();
    let conn = library.conn();
    let [first, second] = add_second_work(&conn);
    let (mark, later) = (Arrival::next(), Arrival::next());

    let prepared_all = on_works(&conn, 1, vec![first, second], Action::Unread);
    assert_eq!(
        save(&conn, &library, later, first, 1, "en", 0),
        Landed::Written
    );
    let clear_id = apply(
        &conn,
        library.progress_order(),
        mark,
        &prepared_all,
        |_| unreachable!(),
    )
    .unwrap()
    .expect("remaining work receives a clear id");
    assert_eq!(state::progress_clear_in(&conn, first, 1).unwrap(), None);
    assert_eq!(
        state::progress_clear_in(&conn, second, 1)
            .unwrap()
            .as_deref(),
        Some(clear_id.as_str())
    );

    let prepared_only_first = on_works(&conn, 1, vec![first], Action::Unread);
    let skipped = apply(
        &conn,
        library.progress_order(),
        mark,
        &prepared_only_first,
        |_| unreachable!(),
    )
    .unwrap();
    assert_eq!(skipped, None);
    assert_eq!(state::progress_clear_in(&conn, first, 1).unwrap(), None);
}

#[test]
fn checked_marks_compare_inside_the_write_and_refuse_superseded_batches() {
    let (library, ..) = browse::tests::two_root_library();
    let conn = library.conn();
    let [first, second] = add_second_work(&conn);
    let order = library.progress_order();
    let early = Arrival::next();
    assert_eq!(
        save(&conn, &library, Arrival::next(), first, 1, "en", 0),
        Landed::Written
    );

    let slug = |id| {
        conn.query_row("SELECT slug FROM work WHERE id = ?1", [id], |row| {
            row.get(0)
        })
        .unwrap()
    };
    let expect = |saves| {
        prepare_checked(
            &conn,
            1,
            None,
            &Selection {
                works: vec![first, second],
                series: vec![],
            },
            Action::Unread,
            vec![
                Expected {
                    work: first,
                    slug: slug(first),
                    cleared: None,
                    saves,
                },
                Expected {
                    work: second,
                    slug: slug(second),
                    cleared: None,
                    saves: BTreeMap::new(),
                },
            ],
        )
        .unwrap()
    };
    let prepare_mark = || {
        let saved: String = conn.query_row("SELECT save_id FROM progress WHERE work_id = ?1 AND user_id = 1 AND edition = 'en'", [first], |row| row.get(0)).unwrap();
        expect(BTreeMap::from([(
            "en".into(),
            SaveId::try_from(saved).unwrap(),
        )]))
    };
    let refuse = |arrival, batch: &Prepared| {
        assert_eq!(
            apply(&conn, order, arrival, batch, |_| unreachable!()),
            Err(MarkError::Changed)
        );
        assert_eq!(state::progress_clear_in(&conn, second, 1).unwrap(), None);
        assert_eq!(state::progress_clear_in(&conn, first, 1).unwrap(), None);
        assert_eq!(state::progress(&conn, first, 1).unwrap().len(), 1);
    };

    // Even a matching snapshot cannot acknowledge the skipped half of an older batch.
    let prepared = prepare_mark();
    refuse(early, &prepared);
    // This write does not participate in arrival ordering. Only the comparison catches it.
    state::put_progress(
        &conn,
        first,
        1,
        &Progress {
            edition: "en".into(),
            slot: 1,
        },
    )
    .unwrap();
    refuse(Arrival::next(), &prepared);
    conn.execute(
        "UPDATE progress SET save_id = NULL WHERE work_id = ?1 AND user_id = 1",
        [first],
    )
    .unwrap();
    refuse(Arrival::next(), &expect(BTreeMap::new()));
}
