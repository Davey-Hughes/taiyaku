use std::collections::HashMap;

use rusqlite::Connection;

use super::*;
use crate::Library;

fn plant_user(conn: &Connection, id: i64, name: &str) {
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (?1, ?2, '!', 'admin')",
        rusqlite::params![id, name],
    )
    .unwrap_or_else(|e| panic!("plants user {name}: {e}"));
}

#[test]
fn put_overwrites_target_delete_returns_presence_and_read_all_lists_rows() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    plant_user(&conn, 4, "admin");

    assert_eq!(read_all(&conn), Ok(HashMap::new()));

    put(&conn, "c-1", "Alpha", f64::NAN, None).expect_err("rejects NaN volume");
    put(&conn, "c-1", "Alpha", f64::INFINITY, None).expect_err("rejects infinite volume");

    put(&conn, "c-1", "Alpha", 1.0, Some(4)).expect("inserts c-1");
    assert_eq!(
        read_all(&conn),
        Ok(HashMap::from([(
            "c-1".to_owned(),
            HandPlacement {
                chapter_sha256: "c-1".to_owned(),
                series_title: "Alpha".to_owned(),
                volume: 1.0,
            }
        )]))
    );

    put(&conn, "c-1", "Beta", 2.5, None).expect("overwrites c-1");
    put(&conn, "c-2", "Alpha", 3.0, Some(4)).expect("inserts c-2");
    assert_eq!(
        read_all(&conn),
        Ok(HashMap::from([
            (
                "c-1".to_owned(),
                HandPlacement {
                    chapter_sha256: "c-1".to_owned(),
                    series_title: "Beta".to_owned(),
                    volume: 2.5,
                }
            ),
            (
                "c-2".to_owned(),
                HandPlacement {
                    chapter_sha256: "c-2".to_owned(),
                    series_title: "Alpha".to_owned(),
                    volume: 3.0,
                }
            ),
        ]))
    );

    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Alpha');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub, chapter_entry)
         VALUES (10, 'k10', 'alpha-chapters', 1, 'Chapters', 'rtl', 'fan', 1),
                (11, 'k11', 'other', 1, 'Other', 'rtl', 'fan', 1);
         INSERT INTO edition (id, work_id, key, label) VALUES (20, 10, 'fan', 'fan'), (21, 11, 'fan', 'fan');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages) VALUES (20, 0, 'c1.cbz', 'c-1', 10), (21, 0, 'c2.cbz', 'c-2', 10);
         INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal) VALUES (20, 'c-spare', 'c1s.cbz', 10, 'name', 0);",
    )
    .expect("plants works");
    put(&conn, "c-spare", "Alpha", 4.0, Some(4)).expect("inserts c-spare");

    assert_eq!(
        for_work(&conn, 10),
        Ok(HashMap::from([
            (
                "c-1".to_owned(),
                HandPlacement {
                    chapter_sha256: "c-1".to_owned(),
                    series_title: "Beta".to_owned(),
                    volume: 2.5,
                }
            ),
            (
                "c-spare".to_owned(),
                HandPlacement {
                    chapter_sha256: "c-spare".to_owned(),
                    series_title: "Alpha".to_owned(),
                    volume: 4.0,
                }
            ),
        ])),
        "for_work returns placements for members and spares of the named work only"
    );

    assert_eq!(delete(&conn, "c-1"), Ok(true));
    assert_eq!(delete(&conn, "c-1"), Ok(false));
    assert_eq!(delete(&conn, "missing"), Ok(false));
    assert_eq!(
        read_all(&conn),
        Ok(HashMap::from([
            (
                "c-2".to_owned(),
                HandPlacement {
                    chapter_sha256: "c-2".to_owned(),
                    series_title: "Alpha".to_owned(),
                    volume: 3.0,
                }
            ),
            (
                "c-spare".to_owned(),
                HandPlacement {
                    chapter_sha256: "c-spare".to_owned(),
                    series_title: "Alpha".to_owned(),
                    volume: 4.0,
                }
            ),
        ]))
    );
}
