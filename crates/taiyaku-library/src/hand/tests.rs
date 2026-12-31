use rusqlite::Connection;

/// A migrated database holding one scanned work: a hub edition `en` with two
/// members under two different roots, plus a second, non-hub edition `raw` with
/// a member under a third root.
///
/// Three roots make the hub edition's first member, its second member and the
/// non-hub edition's member resolve to three different paths, so picking the
/// wrong one is visible: `/wrong-order` is the hub edition's *second* member by
/// ordinal, and `/other-edition` belongs to the non-hub edition entirely. Only
/// `/library`, the hub edition's first member, is the right answer.
///
/// The non-hub edition's member carries ordinal `-1` — lower than either of the
/// hub edition's, rather than tied with the first at `0` — so that dropping the
/// `edition.key = work.hub` filter picks it *deterministically* first once
/// ordered, rather than winning only because SQLite's sort happened to keep the
/// tie in insertion order.
fn a_scanned_work(conn: &Connection) -> i64 {
    crate::schema::migrate(conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES
           (1, '/library'),
           (2, '/wrong-order'),
           (3, '/other-edition');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'abc123', 'w', 'Derived', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label) VALUES
           (1, 1, 'en', 'en'),
           (2, 1, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
           (1, 1, 0, '/library/v01.cbz', 'deadbeef', 100, 1),
           (2, 1, 1, '/wrong-order/v02.cbz', 'beefdead', 100, 2),
           (3, 2, -1, '/other-edition/v01.cbz', 'cafebabe', 100, 3);",
    )
    .expect("seeding");
    1
}

#[test]
fn the_address_is_a_dotfile_directory_under_the_hub_editions_root() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work(&conn);

    let path = super::path_for(&conn, work_id)
        .expect("resolving")
        .expect("a scanned work has a root");

    assert_eq!(
        path,
        std::path::Path::new("/library/.taiyaku/abc123.library.json"),
        "the address is <root>/.taiyaku/<content_key>.library.json — a dotted \
         directory so `scan.rs` skips it without an exclusion list, and keyed \
         by content so a rename or a remount does not move it"
    );
}

/// A work whose hub edition has no rooted member at all — an
/// imported/sidecar work.
fn a_work_with_no_rooted_member(conn: &Connection) -> i64 {
    crate::schema::migrate(conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'abc123', 'w', 'Derived', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'en', 'en');",
    )
    .expect("seeding");
    1
}

#[test]
fn a_work_with_no_rooted_member_has_no_address() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_work_with_no_rooted_member(&conn);

    assert_eq!(
        super::path_for(&conn, work_id).expect("resolving"),
        None,
        "an imported work keeps its sidecar's directory and does not want this \
         address; only a scanned work, whose `sidecar_path` is NULL by design, \
         has nowhere else to put the document"
    );
}

fn a_scanned_work_rooted_at(conn: &Connection, root: &str) -> i64 {
    crate::schema::migrate(conn).expect("migrating");
    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, ?1)",
        rusqlite::params![root],
    )
    .expect("seeding the root");
    conn.execute_batch(
        // `title_derived` set alongside `title`, matching every production
        // writer of this row (migration 010's own backfill, `import::
        // insert_work`, …) rather than the NULL a hand-typed `INSERT` would
        // otherwise leave — `librarydoc::apply`'s `COALESCE(?2, title_derived)`
        // needs it populated the moment a caller withdraws a hand-set title
        // back to `None`, or the write fails `work.title`'s own `NOT NULL`.
        "INSERT INTO work (id, content_key, slug, title, title_derived, reading, hub)
         VALUES (1, 'abc123', 'w', 'Derived', 'Derived', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'en', 'en');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, 'v01.cbz', 'deadbeef', 100, 1);",
    )
    .expect("seeding");
    1
}

/// [`a_scanned_work_rooted_at`], with the root's `keeps_documents` turned on.
///
/// Migration 012 defaults that column off, and `a_scanned_work_rooted_at`
/// seeds a `root` row directly — so a caller of *that* fixture gets the
/// off default, which is exactly the case
/// `a_root_that_keeps_no_documents_gets_no_file_and_reports_success` exists to
/// exercise. The tests below that are about a document that actually lands on
/// disk, not about the setting that decides whether one does, opt in through
/// this wrapper rather than repeating the `UPDATE` inline at every call site.
fn a_scanned_work_rooted_at_that_keeps_documents(conn: &Connection, root: &str) -> i64 {
    let work_id = a_scanned_work_rooted_at(conn, root);
    conn.execute("UPDATE root SET keeps_documents = 1", [])
        .expect("turning documents on");
    work_id
}

#[test]
fn saving_writes_the_document_and_records_the_marker() {
    let dir = crate::tests::tempdir("hand-save");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    let saved = super::save(&conn, work_id).expect("saving");

    assert!(saved.persisted, "a writable root takes the document");
    let path = saved.path.expect("a scanned work has an address");
    let text = std::fs::read_to_string(&path).expect("reading the document back");
    assert!(
        text.contains("Hand Set"),
        "asserted on the file rather than on the call, per C3 §8: {text}"
    );
    assert!(
        crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "the marker is what arms `derive`'s guard; without it the next scan \
         reverts the edit"
    );
}

#[test]
fn an_unedited_work_has_nothing_to_remove_and_that_is_not_a_failure() {
    // The ordinary case: every work that has never been hand-edited. No
    // `librarydoc::apply` at all, so `librarydoc::of` projects the empty
    // document and `save` takes the remove branch — but there was never a
    // document on disk to begin with, so `remove_file` finds nothing there.
    // That is not a removal failure; the disk already reflects the database
    // (there is nothing to write), and there is nothing to report.
    let dir = crate::tests::tempdir("hand-save-no-file");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let saved = super::save(&conn, work_id).expect("saving");

    assert!(
        saved.persisted,
        "no file ever existed to remove: the disk already reflects the \
         database, and that is not a removal failure to report"
    );
    assert_eq!(
        saved.why, None,
        "nothing went wrong, so there is nothing to report"
    );
    // `record_absorbed(…, !doc.is_empty())` must not arm the guard for a work
    // nothing has ever hand-edited — mutating `!doc.is_empty()` to `true` would
    // freeze derivation out of every scanned work's
    // `series_id`/`volume`/`edition.kind`/`edition.language` the moment
    // anything ever called `save` on it at all, hand edit or not. Nothing above
    // names the marker, only `persisted`/`why`.
    assert!(
        !crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "an empty document has nothing to protect; arming the guard for it \
         anyway would freeze this work out of derivation for no edit at all"
    );
}

/// The test above takes the remove branch, but the file was never there to
/// begin with — `remove_file` answers `NotFound` either way, and mutating
/// `save`'s `doc.is_empty()` match guard to `false` still passes it, because
/// the write branch it falls through to also answers `persisted: true` for
/// an empty document with nowhere to land. This is the case that guard
/// actually protects: a document that *was* written, then hand-cleared back
/// to nothing.
#[test]
fn a_hand_document_withdrawn_removes_the_file_it_left_behind() {
    let dir = crate::tests::tempdir("hand-save-withdraw");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let first = super::save(&conn, work_id).expect("saving the hand-set title");
    let path = first.path.expect("a scanned work has an address");
    assert!(
        path.is_file(),
        "the document must actually land, or withdrawing it proves nothing"
    );

    // The edit is withdrawn — every field cleared back to what a person
    // clearing the metadata editor would leave, which projects exactly as
    // empty as a work nothing has ever touched.
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = None;
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying the withdrawal");
    assert!(
        crate::librarydoc::of(&conn, work_id)
            .expect("projecting")
            .is_empty(),
        "the document must actually be empty, or this test exercises the \
         write branch by accident rather than the remove branch it means to"
    );

    let second = super::save(&conn, work_id).expect("saving the withdrawal");

    assert!(
        second.persisted,
        "removing a file that exists is not a durability failure"
    );
    assert!(
        !path.exists(),
        "a document that projects empty must remove the file rather than \
         write an empty one over it: mutating the `doc.is_empty()` guard to \
         `false` takes the write branch instead and leaves the old content \
         replaced with a near-empty document rather than gone"
    );
}

/// A document a newer taiyaku wrote, at this work's address. Its title is one
/// no test sets in the rows, so a write from the rows would change the bytes.
fn a_newer_document_at_the_address(conn: &Connection, work_id: i64) -> (std::path::PathBuf, u32) {
    let newer = crate::librarydoc::VERSION + 1;
    let path = super::path_for(conn, work_id)
        .expect("resolving")
        .expect("a scanned work has an address");
    std::fs::create_dir_all(path.parent().expect("a directory")).expect("mkdir");
    std::fs::write(
        &path,
        format!(
            r#"{{"taiyaku_library": {newer}, "updated": "2026-11-10T09:00:00Z", "title": "Newer"}}"#
        ),
    )
    .expect("writing the newer document");
    (path, newer)
}

/// Writing a newer document from rows would drop every field this build has
/// no column for, so `save` leaves it as it is and says why (O264). The edit
/// itself stands in the rows, as it does for a directory that cannot be
/// written.
#[test]
fn saving_over_a_newer_document_leaves_it_as_it_is_and_says_so() {
    let dir = crate::tests::tempdir("hand-save-newer");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);
    let (path, newer) = a_newer_document_at_the_address(&conn, work_id);
    let before = std::fs::read_to_string(&path).expect("reading the newer document");

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    let saved = super::save(&conn, work_id).expect("saving");

    assert_eq!(
        std::fs::read_to_string(&path).expect("reading the document back"),
        before,
        "the newer document's bytes must be as they were"
    );
    assert!(!saved.persisted, "the edit did not reach the document");
    assert_eq!(saved.path.as_deref(), Some(path.as_path()));
    let version = crate::librarydoc::VERSION;
    assert_eq!(
        saved.why.as_deref(),
        Some(
            format!(
                "{}: a newer taiyaku wrote this document (taiyaku_library {newer}; this build \
                 writes {version}), so it was left as it is",
                path.display()
            )
            .as_str()
        ),
    );
    let title: String = conn
        .query_row("SELECT title FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("reading the title");
    assert_eq!(title, "Hand Set", "the rows hold the edit");
    assert!(
        !crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "a guarded save records no marker, so the read-back goes on reporting \
         the document"
    );
}

/// [`saving_over_a_newer_document_leaves_it_as_it_is_and_says_so`], for rows
/// that project empty: `save` would remove the file, which loses a newer
/// document as surely as writing over it.
#[test]
fn an_empty_projection_does_not_remove_a_newer_document() {
    let dir = crate::tests::tempdir("hand-save-newer-empty");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);
    let (path, _) = a_newer_document_at_the_address(&conn, work_id);
    let before = std::fs::read_to_string(&path).expect("reading the newer document");
    assert!(
        crate::librarydoc::of(&conn, work_id)
            .expect("projecting")
            .is_empty(),
        "the rows must project empty, or this reaches the write branch"
    );

    let saved = super::save(&conn, work_id).expect("saving");

    assert_eq!(
        std::fs::read_to_string(&path).expect("the newer document is still there"),
        before,
        "the newer document's bytes must be as they were"
    );
    assert!(!saved.persisted, "the rows did not reach the document");
    assert!(
        saved
            .why
            .as_deref()
            .is_some_and(|why| why.contains("a newer taiyaku wrote this document")),
        "{:?}",
        saved.why
    );
    assert!(
        crate::librarydoc::of(&conn, work_id)
            .expect("projecting")
            .is_empty(),
        "the rows are still empty"
    );
}

/// [`a_hand_document_withdrawn_removes_the_file_it_left_behind`]'s remove
/// branch, but the removal itself fails for a reason that is not "nothing
/// there" — mutating `save`'s `e.kind() == std::io::ErrorKind::NotFound`
/// guard to `true` folds this into the ordinary no-file-to-remove case and
/// reports `persisted: true` for a write that never happened.
#[test]
fn a_removal_failure_that_is_not_notfound_is_reported_not_swallowed() {
    let dir = crate::tests::tempdir("hand-save-remove-fails");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let first = super::save(&conn, work_id).expect("saving the hand-set title");
    let path = first.path.expect("a scanned work has an address");
    assert!(
        path.is_file(),
        "the document must actually land, or this test cannot force its \
         removal to fail"
    );

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = None;
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying the withdrawal");

    // **A directory in the document's place, not a read-only parent.** A
    // read-only parent does not stop every process: **CI runs as root, which
    // ignores the write bit**, so the removal would succeed there and the
    // failure this test is named for would never happen. `remove_file` on a
    // directory is `EISDIR` for any uid, which is a removal failure that is not
    // `NotFound`, which is exactly the arm under test.
    std::fs::remove_file(&path).expect("clearing the document to put a directory in its place");
    std::fs::create_dir(&path).expect("a directory where the document was");

    let saved = super::save(&conn, work_id).expect("saving must not fail here");

    assert!(
        !saved.persisted,
        "a removal that fails for a reason other than \"nothing there\" is a \
         real durability failure and must be reported, not folded into the \
         ordinary nothing-to-remove case"
    );
    let why = saved.why.as_deref().expect(
        "a real removal failure records why, not just false — mutating the \
         `NotFound` guard to `true` swallows it here",
    );
    assert!(
        why.contains(&path.to_string_lossy().to_string()),
        "the reason should name the path that could not be removed: {why}"
    );
    assert!(
        path.exists(),
        "the path must still be there: the removal genuinely failed rather \
         than quietly succeeding"
    );
}

#[test]
fn a_root_that_cannot_take_the_document_still_arms_the_guard() {
    let dir = crate::tests::tempdir("hand-save-unwritable");
    let root = dir.path().join("unwritable");
    std::fs::create_dir(&root).expect("creating the root");
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root.to_string_lossy());

    // Without an actual edit, `librarydoc::of` projects empty and `save`
    // takes its remove-file branch instead of its write branch — recording
    // `absorbed: false`, since there is then nothing to protect.
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    // **A file where the directory must go, not a read-only root.** A read-only
    // root does not stop every process: **CI runs as root, which ignores the
    // write bit**, so `create_dir_all` would succeed there and the document
    // would reach the disk. A plain file at `<root>/.taiyaku` makes
    // `create_dir_all` fail with `AlreadyExists` (`File exists`, os error 17)
    // for *any* uid, which is the same branch of `save` without the
    // privilege dependency.
    std::fs::write(root.join(".taiyaku"), b"not a directory")
        .expect("planting a file where the directory must go");

    let saved = super::save(&conn, work_id).expect("saving must not fail here");

    assert!(!saved.persisted, "the document did not reach the disk");
    let why = saved
        .why
        .as_deref()
        .expect("a real write failure records why, not just false");
    assert!(
        why.contains(&root.to_string_lossy().to_string()),
        "the reason should name the path that could not be written, per \
         atomic::write's own O29 comment (staging/rename each name `path`, \
         never the temporary): {why}"
    );
    assert!(
        crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "an edit onto media that cannot take the document is still an edit: \
         the row is written and the guard is armed, and only durability is lost"
    );
}

/// A work with no rooted member at all — [`a_work_with_no_rooted_
/// member_has_no_address`]'s own fixture, an imported/sidecar work — has
/// nowhere for [`save`] to write; saving still arms the `absorbed` marker.
#[test]
fn saving_a_work_with_no_address_still_arms_the_guard() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'abc123', 'w', 'Derived', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'en', 'en');",
    )
    .expect("seeding");
    let work_id = 1;
    assert_eq!(
        super::path_for(&conn, work_id).expect("resolving"),
        None,
        "this work must really have no address, or this test proves nothing"
    );

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    let saved = super::save(&conn, work_id).expect("saving must not fail here");

    assert_eq!(
        saved.path, None,
        "there is still nowhere to write the document"
    );
    assert!(
        !saved.persisted,
        "nothing durable happened: there was nowhere to write"
    );
    assert_eq!(
        saved.why, None,
        "there is no address to have failed against, so there is nothing to name"
    );
    assert!(
        crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "an edit against a work with no address is still an edit: without the \
         marker, `derive`'s guard never engages and the next scan overwrites \
         it right back"
    );
}

#[test]
fn a_rescan_with_no_database_recovers_the_hand_set_title() {
    let dir = crate::tests::tempdir("hand-load-rescan");
    let root = dir.path().to_string_lossy().to_string();

    // First database: a person corrects the title, and it is saved.
    let first = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&first, &root);
    let mut doc = crate::librarydoc::of(&first, work_id).expect("projecting");
    doc.title = Some("Go-Toubun no Hanayome, volume 1".to_string());
    crate::librarydoc::apply(&first, work_id, &doc).expect("applying");
    super::save(&first, work_id).expect("saving");
    drop(first);

    // The database is lost. A second one is built from the same root, and the
    // work is minted afresh with the title derivation gives it.
    let second = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at(&second, &root);

    let (found_path, found) = super::load(&second, work_id)
        .expect("loading")
        .expect("the document is still beside the library");

    assert_eq!(
        found_path,
        std::path::Path::new(&root)
            .join(".taiyaku")
            .join("abc123.library.json"),
        "the path load hands back must be the same address it read from"
    );
    assert_eq!(
        found.title.as_deref(),
        Some("Go-Toubun no Hanayome, volume 1"),
        "losing the database must cost a rescan, not the organisational work \
         (store spec §4.4)"
    );
}

/// A document whose work has been rekeyed under it is an **orphan**, and the
/// report has to carry the title out of it. The filename is a hash of content
/// that no longer exists, so a report naming only the path gives a person
/// nothing to act on — and a title-only document carries no series, no volume
/// and no member digests to identify it by any other route (O80).
///
/// **The same pass also closes the gap the rekey opened at the new
/// address.** The work's marker is still armed and its new `content_key`
/// now addresses a file that does not exist — a gap by this module's own
/// definition — so the loop that finds the orphan also finds and repairs
/// that gap in the same call to `reconcile`. This is store spec §4.4 holding
/// through a repack: the correction is not merely reported as stranded, it
/// is carried forward to where the work now lives.
#[test]
fn a_document_no_work_addresses_is_an_orphan_named_with_its_title() {
    let dir = crate::tests::tempdir("hand-reconcile-orphan");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");

    // The volume's bytes changed: a repack, or a page added. `import` follows
    // the row to the new key, and the document does not follow it.
    conn.execute(
        "UPDATE work SET content_key = 'moved' WHERE id = ?1",
        [work_id],
    )
    .expect("rekeying the work");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(found.orphans.len(), 1, "the stranded document is an orphan");
    assert_eq!(
        found.orphans[0].title.as_deref(),
        Some("Hand Set"),
        "the report must carry the title, because the filename is a hash of \
         content that no longer exists and nothing else identifies the work"
    );
    assert!(
        found.orphans[0]
            .path
            .to_string_lossy()
            .contains("abc123.library.json"),
        "named by the address it is actually at: {:?}",
        found.orphans[0].path
    );

    // The other half: the rekey also opened a gap at `moved.library.json`,
    // and the same pass closes it.
    assert_eq!(
        found.repaired, 1,
        "the correction is written at the new address, not merely reported \
         as stranded at the old one: {found:?}"
    );
    let (new_path, new_doc) = super::load(&conn, work_id)
        .expect("loading")
        .expect("the rekeyed work has a document at its new address");
    assert!(
        new_path.to_string_lossy().contains("moved.library.json"),
        "written under the work's new content_key: {new_path:?}"
    );
    assert_eq!(
        new_doc.title.as_deref(),
        Some("Hand Set"),
        "the hand-set title survives the repack, store spec §4.4: {new_doc:?}"
    );
}

/// **O82's claim, driven.** A correction made while the root could not take the
/// document is written on the next pass once it can.
#[test]
fn a_gap_is_written_on_the_next_pass() {
    let dir = crate::tests::tempdir("hand-reconcile-retry");
    let root = dir.path().join("root");
    std::fs::create_dir(&root).expect("creating the root");
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root.to_string_lossy());

    // **A file where the directory must go, not `set_readonly`.** CI runs as
    // root and ignores the write bit; this fails for any uid. See
    // `a_root_that_cannot_take_the_document_still_arms_the_guard`.
    std::fs::write(root.join(".taiyaku"), b"not a directory")
        .expect("planting a file where the directory must go");

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let saved = super::save(&conn, work_id).expect("saving must not fail");
    assert!(!saved.persisted, "the document could not reach the disk");

    // The obstruction is removed — the media became writable.
    std::fs::remove_file(root.join(".taiyaku")).expect("clearing the obstruction");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(found.repaired, 1, "the gap was closed: {found:?}");
    assert_eq!(found.unwritable.len(), 0, "and nothing was left unwritable");
    assert_eq!(found.orphans.len(), 0, "and nothing was orphaned");

    let path = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    let text = std::fs::read_to_string(&path).expect("the document is on disk now");
    assert!(
        text.contains("Hand Set"),
        "and it carries the correction: {text}"
    );
}

/// **A gap the marker names but the projection does not.** A work whose marker
/// is armed while it carries no hand-set field at all reproduces the state a
/// hand edit withdrawn outside `save` would leave behind: `librarydoc::of`
/// projects the same empty document
/// `of_is_empty_for_a_work_nothing_has_been_applied_to` pins, so the gap loop's
/// call to `save` takes its remove-file branch, finds nothing to remove
/// (`ErrorKind::NotFound`), and answers `persisted: true` for a pass that wrote
/// no file at all. That must not count as a repair.
#[test]
fn a_gap_whose_document_projects_empty_is_not_counted_as_repaired() {
    let dir = crate::tests::tempdir("hand-reconcile-empty-gap");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    // Armed directly, without ever calling `save` — the marker alone, with
    // nothing behind it.
    crate::migrate::record_absorbed(&conn, work_id, crate::migrate::LIBRARY, true)
        .expect("arming the marker");
    assert!(
        crate::librarydoc::of(&conn, work_id)
            .expect("projecting")
            .is_empty(),
        "the fixture only demonstrates the finding if the projection is empty"
    );

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(
        found.repaired, 0,
        "nothing was written for an empty projection: {found:?}"
    );
}

/// **`repaired` is counted off what `save` actually decided, never off the
/// `root` snapshot this loop is gated on.** `derive()` reads `scan::roots`
/// once, near the top of the call, and hands the same snapshot to every
/// `reconcile` seconds later; `save` re-reads `root.keeps_documents` itself,
/// live, off the same row. This test hands `reconcile` a `Root` that still says
/// `keeps_documents: true` while the database row underneath it has already
/// been turned off, which is what a PATCH landing mid-derive would produce. The
/// outer gate admits the loop on the strength of the stale `true`, `save` then
/// reads the live `false` and refuses the write, and counting `saved.persisted`
/// alone would print "1 document(s) written" for a pass that wrote nothing.
#[test]
fn repaired_is_counted_off_the_live_answer_not_the_stale_snapshot() {
    let dir = crate::tests::tempdir("hand-reconcile-race");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    // A marked work whose document exists, then loses its file — reopening
    // the gap `save` had just closed, so this loop has something to do.
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let saved = super::save(&conn, work_id).expect("saving");
    let path = saved.path.expect("an on root has an address");
    std::fs::remove_file(&path).expect("reopening the gap");

    // The setting is turned off live, between when `derive()` would have
    // snapshotted `root` and when `reconcile` actually runs — simulated
    // directly, since a real race is not reproducible on demand.
    conn.execute("UPDATE root SET keeps_documents = 0", [])
        .expect("off, live");
    let mut stale_snapshot = crate::scan::roots(&conn).expect("reading roots").remove(0);
    assert!(
        !stale_snapshot.keeps_documents,
        "the live row really is off before this test overrides the snapshot"
    );
    stale_snapshot.keeps_documents = true;

    let found = super::reconcile(&conn, &stale_snapshot).expect("reconciling");

    assert_eq!(
        found.repaired, 0,
        "the live root declined the write, so nothing was actually \
         repaired even though the stale snapshot admitted the loop: {found:?}"
    );
    assert_eq!(
        found.unwritable.len(),
        0,
        "and it is not a failure either — `save` answered `persisted: true` \
         for a root that owed nothing: {found:?}"
    );
    assert!(
        !path.is_file(),
        "no document was written behind the setting's back: {found:?}"
    );
}

/// A root that stays unwritable reports the same failure every pass, naming
/// the path. Reported, never raised: a scan must not die because one root of
/// several cannot take a document.
#[test]
fn a_gap_that_cannot_be_written_is_named_and_does_not_fail_the_pass() {
    let dir = crate::tests::tempdir("hand-reconcile-still-unwritable");
    let root = dir.path().join("root");
    std::fs::create_dir(&root).expect("creating the root");
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root.to_string_lossy());

    std::fs::write(root.join(".taiyaku"), b"not a directory")
        .expect("planting a file where the directory must go");

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving must not fail");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling must not fail");

    assert_eq!(found.repaired, 0, "nothing could be written");
    assert_eq!(found.unwritable.len(), 1, "and the failure is named");
    assert!(
        found.unwritable[0].contains(&root.to_string_lossy().to_string()),
        "naming the path that could not be written: {:?}",
        found.unwritable[0]
    );
}

/// **The control.** A library in which nothing has gone wrong must report
/// nothing at all.
#[test]
fn a_library_with_nothing_wrong_reports_nothing() {
    let dir = crate::tests::tempdir("hand-reconcile-clean");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(found.orphans.len(), 0, "nothing orphaned");
    assert_eq!(found.stale.len(), 0, "nothing stale");
    assert_eq!(found.repaired, 0, "nothing needed repair");
    assert_eq!(found.unwritable.len(), 0, "nothing failed to write");
}

/// **The third state.** A document that exists at the right address and
/// disagrees with the database is neither a gap nor an orphan, so a sweep
/// counting only presence walks straight past it — and a rebuild then reads the
/// older title back over the newer one. See the project notes.
#[test]
fn a_document_that_disagrees_with_the_database_is_stale_and_is_not_rewritten() {
    let dir = crate::tests::tempdir("hand-reconcile-stale");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("First Correction".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");

    // A second edit that never reached the disk — the read-only-root case,
    // reproduced by editing the row directly rather than by permissions.
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Second Correction".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    let path = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    let before = std::fs::read_to_string(&path).expect("reading the document");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(found.stale.len(), 1, "the disagreement is seen: {found:?}");
    assert_eq!(found.repaired, 0, "a stale document is not a gap");
    assert_eq!(
        std::fs::read_to_string(&path).expect("re-reading"),
        before,
        "a stale document is reported and touched by nothing — the database \
         is not automatically right, since O44 records this as the one \
         document this project designs for hand-editing"
    );
}

/// **The control that pins the `updated` normalisation.** `librarydoc::of`
/// stamps `updated` with the time the projection was taken and nothing in the
/// schema stores it, so a comparison that did not normalise it would call
/// every reachable document stale — including one written a moment ago.
#[test]
fn a_document_that_agrees_is_not_stale_despite_a_newer_updated_stamp() {
    let dir = crate::tests::tempdir("hand-reconcile-agrees");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");

    // Rewrite the file with a deliberately older stamp and the same content.
    let path = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    let mut on_disk =
        crate::librarydoc::LibraryDoc::from_json(&std::fs::read_to_string(&path).expect("reading"))
            .expect("parsing");
    on_disk.updated = "2001-01-01T00:00:00Z".to_string();
    std::fs::write(&path, on_disk.to_json()).expect("rewriting with an older stamp");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(
        found.stale.len(),
        0,
        "only the content decides staleness, never the stamp: {found:?}"
    );
}

/// A file at a work's own address that cannot be *parsed* is not a disagreement
/// — it is already `DeriveReport::unreadable_hand`'s, which the read-back
/// populates, and this must not duplicate it.
///
/// **This exercises only the parse guard, not the read guard.** `b"not json
/// at all"` is valid UTF-8, so `std::fs::read_to_string` always succeeds
/// against it and only `LibraryDoc::from_json` can fail — a mutant that
/// turns the *read* guard's `continue` into a `stale` push survives this
/// test. See `a_document_that_cannot_be_read_is_not_reported_stale` for that
/// guard's own coverage.
#[test]
fn an_unparseable_document_is_neither_stale_nor_an_orphan() {
    let dir = crate::tests::tempdir("hand-reconcile-unparseable");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");

    let path = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    // The document is corrupted in place, at its own addressed path — not
    // moved, not missing, just unreadable as JSON.
    std::fs::write(&path, b"not json at all").expect("corrupting the document in place");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling must not fail");

    assert_eq!(
        found.stale.len(),
        0,
        "a file that fails to parse is not a hand disagreement: {found:?}"
    );
    // Structurally guaranteed here, not exercised: the path is addressed, so
    // `reconcile`'s `if let Some(work_id)` arm always `continue`s — whichever
    // guard fires, or neither — before the orphan-push arm below it is ever
    // reached. Kept to document that an unreadable document at an addressed
    // path stays "owed", not to test behaviour that cannot vary.
    assert_eq!(
        found.orphans.len(),
        0,
        "the address is still owed by this work; it just cannot be read \
         back, which is not the same thing as unreachable: {found:?}"
    );
}

/// The read guard's own coverage. [`an_unparseable_document_is_neither_stale_
/// nor_an_orphan`] cannot reach it: valid UTF-8 that fails to *parse* still
/// succeeds at `std::fs::read_to_string`, so a mutant turning that test's
/// read guard into a `stale` push survives it. A **directory** planted at the
/// addressed path fails `read_to_string` with `Is a directory` for any uid,
/// while `reconcile`'s `.ends_with(".library.json")` check still finds it in
/// the listing — that check is on the name, not the file type.
///
/// **Not `set_readonly`**, per this codebase's own rule against it in tests:
/// `a_root_that_cannot_take_the_document_still_arms_the_guard`'s comment
/// records why — CI runs as root, which ignores the write bit, so a
/// read-only permission bit passes locally and fails on the forge. A
/// directory has no such escape: reading one fails for every uid, root
/// included.
#[test]
fn a_document_that_cannot_be_read_is_not_reported_stale() {
    let dir = crate::tests::tempdir("hand-reconcile-unreadable");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");

    let path = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    // The document `save` just wrote is replaced with a directory of the
    // same name — not moved, not missing, just unreadable as a file.
    std::fs::remove_file(&path).expect("clearing the document `save` wrote");
    std::fs::create_dir(&path).expect("planting a directory where the document must go");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling must not fail");

    assert_eq!(
        found.stale.len(),
        0,
        "a file that fails to read is not a hand disagreement: {found:?}"
    );
}

/// `librarydoc::of` projects `Comicinfo` and `Filename` chapters into
/// `members`, not only `Hand` ones, and `derive::write_chapters` writes a fresh
/// `Filename` chapter from a member's name on every scan. A work with an
/// unrelated hand edit whose document already agrees with the database must not
/// turn `stale` the moment the library gains a chapter nobody touched by hand.
#[test]
fn a_new_filename_chapter_does_not_make_a_hand_edit_stale() {
    let dir = crate::tests::tempdir("hand-reconcile-new-chapter");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");

    // The library gains a chapter — `derive::write_chapters` naming a member
    // from its filename on a later scan, not a person editing the document.
    conn.execute(
        "UPDATE member SET chapter_declared = 1.0, chapter_source = 'filename'
          WHERE id = 1",
        [],
    )
    .expect("simulating a scan deriving a filename chapter");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(
        found.stale.len(),
        0,
        "a filename-derived chapter is derivation's own churn, not a \
         person's disagreement: {found:?}"
    );
}

/// A file already at the target address is never overwritten: two works cannot
/// legitimately share one, so a collision means something unpredicted, and the
/// correction under the old key is kept for a person to read.
#[test]
fn a_rekey_never_overwrites_a_document_already_at_the_new_address() {
    let dir = crate::tests::tempdir("hand-rekey-collision");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Old".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");
    let old = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("an address");

    conn.execute(
        "UPDATE work SET content_key = 'new' WHERE id = ?1",
        [work_id],
    )
    .expect("rekeying");
    let occupied = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("an address");
    std::fs::create_dir_all(occupied.parent().expect("a directory")).expect("creating");
    std::fs::write(
        &occupied,
        br#"{"taiyaku_library":1,"updated":"x","title":"Squatter"}"#,
    )
    .expect("planting a document at the new address");

    let moved = super::rename_from(&conn, work_id, &old).expect("renaming");

    assert!(!moved, "the rename refused");
    assert!(
        std::fs::read_to_string(&occupied)
            .expect("reading")
            .contains("Squatter"),
        "and left what was already there untouched"
    );
    assert!(
        dir.path().join(".taiyaku/abc123.library.json").is_file(),
        "and kept the old document for a person to read"
    );
}

/// **An off root gets no file.** Not an error, not a failed write — nothing was
/// owed, so nothing is missing and `persisted` says so.
#[test]
fn a_root_that_keeps_no_documents_gets_no_file_and_reports_success() {
    let dir = crate::tests::tempdir("hand-save-documents-off");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at(&conn, &root);
    // `a_scanned_work_rooted_at` seeds the root directly, so the column takes
    // migration 012's default of 0 — which is the case under test.

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    let saved = super::save(&conn, work_id).expect("saving must not fail");

    assert!(
        saved.persisted,
        "nothing was owed, so nothing is missing: {saved:?}"
    );
    assert_eq!(saved.why, None, "and there is no failure to name");
    assert_eq!(
        saved.keeps_documents,
        Some(false),
        "the root declined, which is not the same as having no root: {saved:?}"
    );
    assert!(
        !dir.path().join(".taiyaku").exists(),
        "and the directory a person objected to was never created"
    );
    assert!(
        crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "the marker is still armed: it means the document has been absorbed, \
         which stays true when there was never one to absorb, and \
         `derive::write_work`'s read-back guard reads it before deciding \
         whether to call `load`"
    );
}

/// **Nothing is ever deleted by the off branch — the case the test above cannot
/// reach.** That test's root never keeps a document in the first place, so it
/// cannot tell "nothing was owed" apart from "something was owed and got
/// destroyed." This one turns the setting off *after* a document already
/// reached disk, then empties the projection on the very save that follows —
/// the save that, on an on root, would take the remove-file branch.
#[test]
fn an_off_root_never_deletes_a_document_already_on_disk() {
    let dir = crate::tests::tempdir("hand-save-documents-off-keeps-existing");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let first = super::save(&conn, work_id).expect("saving while the root keeps documents");
    let path = first.path.expect("an on root has an address");
    assert!(
        path.is_file(),
        "the document must actually land, or turning the setting off below \
         proves nothing"
    );

    // The person turns the setting off, and clears their own edit in the same
    // stroke: a person who has just turned the setting off is exactly the
    // person with a file on disk and edits still to clear.
    conn.execute("UPDATE root SET keeps_documents = 0", [])
        .expect("turning documents off");
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = None;
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying the withdrawal");
    assert!(
        crate::librarydoc::of(&conn, work_id)
            .expect("projecting")
            .is_empty(),
        "the document must actually be empty, or this does not reach the \
         case under test"
    );

    let second = super::save(&conn, work_id).expect("saving after the root declines");

    assert!(
        second.persisted,
        "nothing is owed once the root has declined: {second:?}"
    );
    assert!(
        path.is_file(),
        "the off branch must never delete: it returns before `save`'s \
         remove-file branch is ever reached, and an existing document is not \
         nothing to remove just because the setting changed underneath it"
    );
    assert!(
        !crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "an emptied projection disarms the marker even here, so derivation \
         resumes — passing `true` unconditionally would freeze it out of a \
         withdrawn edit permanently, and nothing else in the suite says so"
    );
}

/// The setting is a setting, not a removal. Without this the whole feature
/// could be hard-coded off and every other test here would still pass.
#[test]
fn a_root_that_keeps_documents_still_writes_one() {
    let dir = crate::tests::tempdir("hand-save-documents-on");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at(&conn, &root);
    conn.execute("UPDATE root SET keeps_documents = 1", [])
        .expect("turning documents on");

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    let saved = super::save(&conn, work_id).expect("saving");

    assert!(saved.persisted, "{saved:?}");
    assert_eq!(saved.keeps_documents, Some(true), "{saved:?}");
    let path = saved.path.expect("an on root has an address");
    assert!(
        path.is_file(),
        "and the document is at it: {}",
        path.display()
    );
}

/// **`None` is not `Some(false)`.** A work with no rooted member has no root
/// to ask, which is a different thing from a root that declined — the
/// distinction the field exists to carry, and the one a plain `bool` would
/// have lost.
#[test]
fn a_work_with_no_rooted_member_has_no_root_to_ask() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_work_with_no_rooted_member(&conn);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");

    let saved = super::save(&conn, work_id).expect("saving");

    assert_eq!(
        saved.keeps_documents, None,
        "there was no root to ask, which is not the same as one that said no: \
         {saved:?}"
    );
    assert_eq!(saved.path, None, "and no address either");
}

/// A marked work whose address holds no file is a gap, and `reconcile` repairs
/// a gap by writing the file. In a root that keeps no documents every marked
/// work looks exactly like that — so without the branch under test, the next
/// scan would recreate every document the setting exists to prevent, and the
/// setting would appear to work and then quietly undo itself.
#[test]
fn an_off_root_is_never_repaired_into_growing_documents() {
    let dir = crate::tests::tempdir("hand-reconcile-off-no-repair");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at(&conn, &root);

    // A marked work with no file: exactly the shape of a gap.
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");
    assert!(
        crate::migrate::absorbed(&conn, work_id, crate::migrate::LIBRARY)
            .expect("reading the marker"),
        "the fixture only means anything if the marker is armed"
    );

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    assert!(!root_row.keeps_documents, "the fixture's root is off");
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(found.repaired, 0, "nothing was repaired: {found:?}");
    assert_eq!(
        found.unwritable.len(),
        0,
        "and nothing was attempted: {found:?}"
    );
    assert!(
        !dir.path().join(".taiyaku").exists(),
        "and no document was written behind the setting's back"
    );
}

/// A document at a work's own, correct address — a live work still addresses it
/// — whose root has simply turned `keeps_documents` off must be reported as
/// [`super::Declined`], never folded into [`super::Orphan`]: a person told that
/// no work owes a document, when `hand::load` reads their title from it, has
/// every reason to delete it.
#[test]
fn an_off_root_reports_an_addressed_document_as_declined_not_orphaned() {
    let dir = crate::tests::tempdir("hand-reconcile-off-declined");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at(&conn, &root);

    // Written while the root kept documents, then the setting is turned off
    // — the work itself is untouched, so it still addresses this exact file.
    conn.execute("UPDATE root SET keeps_documents = 1", [])
        .expect("on");
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let saved = super::save(&conn, work_id).expect("saving");
    let path = saved.path.expect("an on root has an address");
    assert!(
        path.is_file(),
        "the document exists before the setting changes"
    );
    conn.execute("UPDATE root SET keeps_documents = 0", [])
        .expect("off");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(
        found.declined.len(),
        1,
        "addressed by a live work, so declined rather than orphaned: {found:?}"
    );
    assert_eq!(
        found.declined[0].title.as_deref(),
        Some("Hand Set"),
        "with the title, because the filename is a hash"
    );
    assert_eq!(
        found.orphans.len(),
        0,
        "a live work still addresses this file — it must not also appear \
         here, or a person reading 'no work owes this' would have every \
         reason to delete the only copy of their own correction: {found:?}"
    );
    assert!(
        path.is_file(),
        "and it is still on disk — nothing is deleted"
    );
    assert_eq!(
        found.stale.len(),
        0,
        "the walk's staleness comparison is gated on `keeps_documents`, so \
         an off root never compares this file against the database — it is \
         graded declined instead, never both: {found:?}"
    );
}

/// **The other half of the branch.** A document under an off root's `.taiyaku`
/// that a live work does *not* address — its work was rekeyed out from under it
/// — is still genuinely stranded, and turning documents off must not stop that
/// from being reported. Without this, a `reconcile` that simply routed every
/// off-root file to `declined` instead of `orphans` (rather than actually
/// branching on `expected.get(&path)`) would pass every other test in this
/// module and still be wrong.
#[test]
fn an_off_root_still_reports_a_document_nothing_addresses() {
    let dir = crate::tests::tempdir("hand-reconcile-off-orphan");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at(&conn, &root);

    conn.execute("UPDATE root SET keeps_documents = 1", [])
        .expect("on");
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let saved = super::save(&conn, work_id).expect("saving");
    let path = saved.path.expect("an on root has an address");

    // The volume's bytes changed under it — a repack — so nothing addresses
    // the file at its old address any more. Then the setting is turned off,
    // same as the declined case above.
    conn.execute(
        "UPDATE work SET content_key = 'moved' WHERE id = ?1",
        [work_id],
    )
    .expect("rekeying the work");
    conn.execute("UPDATE root SET keeps_documents = 0", [])
        .expect("off");

    let root_row = crate::scan::roots(&conn).expect("reading roots").remove(0);
    let found = super::reconcile(&conn, &root_row).expect("reconciling");

    assert_eq!(
        found.orphans.len(),
        1,
        "nothing addresses the file at its old address: {found:?}"
    );
    assert_eq!(
        found.orphans[0].title.as_deref(),
        Some("Hand Set"),
        "with the title, because the filename is a hash"
    );
    assert_eq!(
        found.declined.len(),
        0,
        "nothing addresses it, so it is orphaned rather than merely \
         declined: {found:?}"
    );
    assert!(
        path.is_file(),
        "and it is still on disk — nothing is deleted"
    );
}

/// **The spec claims a rekey's rename needs no change in an off root; this
/// is what makes that a checked claim rather than a reading.** It looks for a
/// file at the old address and finds none, so it answers `false` and touches
/// nothing — no new branch, no new failure mode, and in particular it does
/// not create the address it was asked to move a document to.
#[test]
fn a_rekey_in_an_off_root_moves_nothing_and_creates_nothing() {
    let dir = crate::tests::tempdir("hand-rekey-documents-off");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at(&conn, &root);

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving writes nothing here");
    let old = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("an address");

    conn.execute(
        "UPDATE work SET content_key = 'moved' WHERE id = ?1",
        [work_id],
    )
    .expect("rekeying");

    let moved = super::rename_from(&conn, work_id, &old).expect("renaming");

    assert!(!moved, "there was no document to move: {moved}");
    assert!(
        !dir.path().join(".taiyaku").exists(),
        "and asking to move one did not create the directory"
    );
}

/// A rename within one directory creates nothing, so a rekey still carries a
/// document its root kept before it declined documents, where `load` reads it
/// back after a rebuild.
#[test]
fn a_rekey_in_an_off_root_still_carries_a_document_kept_before_it_declined() {
    let dir = crate::tests::tempdir("hand-rekey-declined-later");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");
    let old = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("an address");
    assert!(old.is_file(), "the fixture: a document was kept");
    conn.execute("UPDATE root SET keeps_documents = 0", [])
        .expect("declining documents");
    conn.execute(
        "UPDATE work SET content_key = 'moved' WHERE id = ?1",
        [work_id],
    )
    .expect("rekeying");

    let moved = super::rename_from(&conn, work_id, &old).expect("renaming");

    let new = dir.path().join(".taiyaku/moved.library.json");
    assert_eq!(
        (moved, new.is_file(), old.exists()),
        (true, true, false),
        "carried to the new key"
    );
}

/// A work gone before its document moves, folded away by the derive a
/// hand-back runs, has no address to take it: nothing moves and nothing fails.
#[test]
fn a_work_that_is_gone_moves_nothing() {
    let dir = crate::tests::tempdir("hand-rename-gone");
    let root = dir.path().to_string_lossy().to_string();
    let conn = Connection::open_in_memory().expect("in-memory database");
    let work_id = a_scanned_work_rooted_at_that_keeps_documents(&conn, &root);
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    super::save(&conn, work_id).expect("saving");
    let old = super::path_for(&conn, work_id)
        .expect("addressing")
        .expect("an address");
    conn.execute_batch("DELETE FROM member; DELETE FROM edition; DELETE FROM work;")
        .expect("the work goes");

    let moved = super::rename_from(&conn, work_id, &old).expect("not an error");

    assert_eq!((moved, old.is_file()), (false, true), "left where it was");
}
