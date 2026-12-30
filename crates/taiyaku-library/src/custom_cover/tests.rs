use std::path::{Path, PathBuf};

use super::*;
use crate::Library;

const SHA_A: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const SHA_B: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const HELLO_SHA256: &str = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

#[test]
fn directory_for_sits_beside_the_database() {
    assert_eq!(
        directory_for(Path::new("/home/x/.local/share/taiyaku/library.db")),
        PathBuf::from("/home/x/.local/share/taiyaku/library.db.custom-covers")
    );
    assert_eq!(
        directory_for(Path::new("library.db")),
        PathBuf::from("library.db.custom-covers")
    );

    #[cfg(unix)]
    {
        use std::ffi::OsStr;
        use std::os::unix::ffi::OsStrExt as _;

        assert_eq!(
            directory_for(Path::new(OsStr::from_bytes(b"library-\xff.db"))),
            PathBuf::from(OsStr::from_bytes(b"library-\xff.db.custom-covers"))
        );
    }
}

#[test]
fn is_valid_sha256_accepts_only_lowercase_64_hex_chars() {
    assert!(is_valid_sha256(HELLO_SHA256));
    assert!(is_valid_sha256(&"0".repeat(64)));

    for bad in [
        "",
        "abc",
        &"0".repeat(63),
        &"0".repeat(65),
        &"A".repeat(64),
        &format!("g{}", "0".repeat(63)),
        "../aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/b",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\b",
    ] {
        assert!(!is_valid_sha256(bad), "expected invalid digest: {bad:?}");
    }
}

#[test]
fn path_for_rejects_traversal_and_non_hex_strings() {
    let dir = Path::new("/tmp/custom-covers");
    assert_eq!(path_for(dir, HELLO_SHA256), Ok(dir.join(HELLO_SHA256)));
    for bad in [
        "../secret",
        "../../etc/passwd",
        "a/b",
        "",
        "not-hex",
        &"A".repeat(64),
        &"a".repeat(63),
    ] {
        assert!(path_for(dir, bad).is_err(), "expected refusal for {bad:?}");
    }
}

#[test]
fn write_bytes_and_read_bytes_round_trip_and_deduplicate() {
    let scratch = crate::tests::tempdir("custom-cover-io");
    let dir = scratch.path().join("custom-covers");

    let sha = write_bytes(&dir, b"hello").expect("writes bytes");
    assert_eq!(sha, HELLO_SHA256);
    assert_eq!(
        read_bytes(&dir, &sha).expect("reads written bytes"),
        Some(b"hello".to_vec())
    );
    assert_eq!(
        read_bytes(&dir, SHA_A).expect("absent digest returns None"),
        None
    );
    assert!(read_bytes(&dir, "../escape").is_err());

    let entries: Vec<_> = std::fs::read_dir(&dir)
        .expect("reads dir")
        .map(|e| {
            e.expect("dir entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    assert_eq!(entries, vec![HELLO_SHA256.to_string()]);

    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt as _;
        let path = path_for(&dir, &sha).expect("valid path");
        let before_ino = std::fs::metadata(&path).expect("metadata before").ino();
        let again = write_bytes(&dir, b"hello").expect("deduplicates existing bytes");
        assert_eq!(again, HELLO_SHA256);
        let after_ino = std::fs::metadata(&path).expect("metadata after").ino();
        assert_eq!(
            after_ino, before_ino,
            "deduplicated write keeps the existing file without replacing it"
        );
    }
}

#[test]
fn publication_retries_the_parent_sync_even_when_the_blob_already_exists() {
    let scratch = crate::tests::tempdir("custom-cover-sync");
    let dir = scratch.path().join("library.db.custom-covers");
    let file = dir.join(HELLO_SHA256);
    let mut sync_failed = false;
    let mut attempts = Vec::new();
    let mut sync = |path: &Path| {
        attempts.push(path.to_owned());
        if path == dir && !sync_failed {
            sync_failed = true;
            return Err(std::io::Error::other(
                "simulated database directory sync failure",
            ));
        }
        taiyaku_read::atomic::sync_directory_of(path)
    };
    let first = write_bytes_with_sync(&dir, b"hello", &mut sync);
    assert!(
        first
            .unwrap_err()
            .contains("simulated database directory sync failure")
    );
    assert_eq!(std::fs::read(&file).unwrap(), b"hello");
    assert_eq!(
        write_bytes_with_sync(&dir, b"hello", sync).unwrap(),
        HELLO_SHA256
    );
    assert_eq!(attempts, [dir.clone(), file, dir]);
}

#[test]
fn set_covers_return_previous_digest_or_none_when_target_missing() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Alpha');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
         VALUES (10, 'ck', 'alpha-1', 1, 'Alpha 1', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (100, 10, 'raw', 'Raw');",
    )
    .expect("seeds targets");

    assert_eq!(set_series_cover(&conn, 999, Some(SHA_A)), Ok(None));
    assert_eq!(set_work_cover(&conn, "missing", Some(SHA_A)), Ok(None));
    assert_eq!(
        set_edition_cover(&conn, "missing", "raw", Some(SHA_A)),
        Ok(None)
    );
    assert_eq!(
        set_edition_cover(&conn, "alpha-1", "missing", Some(SHA_A)),
        Ok(None)
    );

    assert!(set_series_cover(&conn, 1, Some("invalid")).is_err());
    assert!(set_work_cover(&conn, "alpha-1", Some("invalid")).is_err());
    assert!(set_edition_cover(&conn, "alpha-1", "raw", Some("invalid")).is_err());

    assert_eq!(set_series_cover(&conn, 1, Some(SHA_A)), Ok(Some(None)));
    assert_eq!(
        set_series_cover(&conn, 1, Some(SHA_B)),
        Ok(Some(Some(SHA_A.to_string())))
    );
    assert_eq!(
        set_series_cover(&conn, 1, None),
        Ok(Some(Some(SHA_B.to_string())))
    );
    assert_eq!(set_series_cover(&conn, 1, None), Ok(Some(None)));

    assert_eq!(
        set_work_cover(&conn, "alpha-1", Some(SHA_A)),
        Ok(Some(None))
    );
    assert_eq!(
        set_work_cover(&conn, "alpha-1", Some(SHA_B)),
        Ok(Some(Some(SHA_A.to_string())))
    );
    assert_eq!(
        set_work_cover(&conn, "alpha-1", None),
        Ok(Some(Some(SHA_B.to_string())))
    );
    assert_eq!(set_work_cover(&conn, "alpha-1", None), Ok(Some(None)));

    assert_eq!(
        set_edition_cover(&conn, "alpha-1", "raw", Some(SHA_A)),
        Ok(Some(None))
    );
    assert_eq!(
        set_edition_cover(&conn, "alpha-1", "raw", Some(SHA_B)),
        Ok(Some(Some(SHA_A.to_string())))
    );
    assert_eq!(
        set_edition_cover(&conn, "alpha-1", "raw", None),
        Ok(Some(Some(SHA_B.to_string())))
    );
    assert_eq!(
        set_edition_cover(&conn, "alpha-1", "raw", None),
        Ok(Some(None))
    );
}

#[test]
fn gc_if_unreferenced_keeps_shared_file_until_last_reference_is_cleared() {
    let scratch = crate::tests::tempdir("custom-cover-gc");
    let dir = scratch.path().join("custom-covers");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Alpha');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
         VALUES (10, 'ck', 'alpha-1', 1, 'Alpha 1', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (100, 10, 'raw', 'Raw');",
    )
    .expect("seeds targets");

    let sha = write_bytes(&dir, b"shared-cover-bytes").expect("writes cover");
    set_series_cover(&conn, 1, Some(&sha)).expect("sets series cover");
    set_work_cover(&conn, "alpha-1", Some(&sha)).expect("sets work cover");
    set_edition_cover(&conn, "alpha-1", "raw", Some(&sha)).expect("sets edition cover");

    assert_eq!(is_referenced(&conn, &sha), Ok(true));
    assert_eq!(gc_if_unreferenced(&conn, &dir, &sha), Ok(false));
    assert!(read_bytes(&dir, &sha).expect("reads").is_some());

    set_series_cover(&conn, 1, None).expect("clears series");
    assert_eq!(is_referenced(&conn, &sha), Ok(true));
    assert_eq!(gc_if_unreferenced(&conn, &dir, &sha), Ok(false));
    assert!(read_bytes(&dir, &sha).expect("reads").is_some());

    set_work_cover(&conn, "alpha-1", None).expect("clears work");
    assert_eq!(is_referenced(&conn, &sha), Ok(true));
    assert_eq!(gc_if_unreferenced(&conn, &dir, &sha), Ok(false));
    assert!(read_bytes(&dir, &sha).expect("reads").is_some());

    set_edition_cover(&conn, "alpha-1", "raw", None).expect("clears edition");
    let put_away = |held: &str| {
        conn.execute("UPDATE work SET issue_put_away = nullif(?1, '')", [held])
            .expect("writes the work");
    };
    put_away(&format!(r#"[{{"key": "raw", "cover": "{sha}"}}]"#));
    assert_eq!(is_referenced(&conn, &sha), Ok(true), "an issue put away");

    put_away("");
    assert_eq!(is_referenced(&conn, &sha), Ok(false));
    assert_eq!(gc_if_unreferenced(&conn, &dir, &sha), Ok(true));
    assert_eq!(read_bytes(&dir, &sha), Ok(None));

    assert_eq!(
        gc_if_unreferenced(&conn, &dir, &sha),
        Ok(false),
        "already absent file returns false without error"
    );
    assert!(gc_if_unreferenced(&conn, &dir, "../bad").is_err());
}

#[test]
fn gc_preserves_a_sibling_databases_identical_cover() {
    let scratch = crate::tests::tempdir("custom-cover-sibling-gc");
    let first_db = scratch.path().join("library.db");
    let second_db = scratch.path().join("library.sqlite");
    let first = Library::open(&first_db).expect("opens first library");
    let second = Library::open(&second_db).expect("opens second library");
    let first_dir = directory_for(&first_db);
    let second_dir = directory_for(&second_db);

    for (library, dir) in [(&first, &first_dir), (&second, &second_dir)] {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO series (id, sort_title) VALUES (1, 'Alpha')",
            [],
        )
        .expect("seeds series");
        let sha = write_bytes(dir, b"hello").expect("writes cover");
        assert_eq!(set_series_cover(&conn, 1, Some(&sha)), Ok(Some(None)));
    }

    let conn = first.conn();
    assert_eq!(
        set_series_cover(&conn, 1, None),
        Ok(Some(Some(HELLO_SHA256.to_string())))
    );
    assert_eq!(
        gc_if_unreferenced(&conn, &first_dir, HELLO_SHA256),
        Ok(true)
    );
    assert_eq!(read_bytes(&first_dir, HELLO_SHA256), Ok(None));
    assert_eq!(
        read_bytes(&second_dir, HELLO_SHA256),
        Ok(Some(b"hello".to_vec())),
        "collecting the first library's cover must preserve the second library's original"
    );
}

#[test]
fn gc_if_unreferenced_excludes_a_writer_during_the_reference_query() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    let scratch = crate::tests::tempdir("custom-cover-gc-excludes-writers");
    let db = scratch.path().join("library.db");
    let dir = directory_for(&db);
    let collector = Library::open(&db).expect("opens collector");
    let writer = Library::open(&db).expect("opens writer on the same database");
    let mut conn = collector.conn();
    conn.execute(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Alpha')",
        [],
    )
    .expect("seeds series without a cover");
    write_bytes(&dir, b"hello").expect("writes unreferenced cover");
    writer
        .conn()
        .busy_timeout(std::time::Duration::ZERO)
        .expect("reports contention without waiting");

    let (attempted, write_result) = std::sync::mpsc::channel();
    let mut attempted = Some(attempted);
    conn.trace_v2(
        TraceEventCodes::SQLITE_TRACE_ROW,
        Some(move |event: TraceEvent<'_>| {
            if let TraceEvent::Row(stmt) = event
                && stmt.sql().contains("WHERE custom_cover_sha256")
                && let Some(attempted) = attempted.take()
            {
                let result = writer.conn().execute(
                    "UPDATE series SET custom_cover_sha256 = ?1 WHERE id = 1",
                    [HELLO_SHA256],
                );
                let _ = attempted.send(result);
            }
        }),
    )
    .expect("installs trace just before the reference query");
    let collected = gc_if_unreferenced(&conn, &dir, HELLO_SHA256);
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears trace");

    let write = write_result
        .try_recv()
        .expect("writer tried during GC's reference query");
    assert_eq!(
        write
            .as_ref()
            .err()
            .and_then(rusqlite::Error::sqlite_error_code),
        Some(rusqlite::ErrorCode::DatabaseBusy),
        "GC let the competing write through or it failed for another reason: {write:?}"
    );
    assert_eq!(collected, Ok(true));
    assert_eq!(read_bytes(&dir, HELLO_SHA256), Ok(None));
}
