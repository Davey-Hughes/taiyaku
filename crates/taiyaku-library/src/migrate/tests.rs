/// The account these tests export and import as.
///
/// A named constant rather than a bare `1`, and deliberately *not* a constant
/// in `export.rs`, where one would answer for every reader in the library (see
/// spec A2 §5.1). Here it means "whoever this test is", which is a fixture
/// detail rather than a rule.
const THE_READER: i64 = 1;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use super::*;
use crate::{EndObservation, Library, Note, Progress, Region};

/// A temp root nobody else is using — `taiyaku-cli`'s own `library/tests.rs`
/// carries the identical idiom under the identical name, for the identical
/// reason: a real path on a real filesystem, since `migrate::work` stats
/// files rather than reading through an abstraction a test could fake.
///
/// **The process id is part of the name**, through `TempDir`. Without it the
/// path is fixed, so two overlapping runs of this suite — a `cargo test` while
/// a `cargo mutants` or a second terminal is going, which is how this crate is
/// actually worked on — share one directory, and one run's `remove_dir_all`
/// deletes the other's fixture mid-test. The `name` alone only separates tests
/// within one run.
fn scratch(name: &str) -> taiyaku_read::test_support::TempDir {
    taiyaku_read::test_support::TempDir::new(&format!("migrate-{name}"))
}

/// A work with one edition, `raw-mono`, imported at a **real** path under
/// `root` — `state/tests.rs`'s own `a_work`, except the sidecar path must
/// name a real file here, since `migrate::work` looks for siblings beside it
/// on an actual filesystem rather than being handed a `Connection` alone.
fn a_work(conn: &Connection, root: &Path) -> (i64, PathBuf) {
    let path = root.join("taiyaku.json");
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw-mono":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"deadbeef","pages":300}]}},
        "hub":"raw-mono","alignments":[]}"#;
    std::fs::write(&path, json).unwrap();
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id = crate::import::sidecar(conn, &doc, &path).expect("import");
    (work_id, path)
}

/// [`a_work`] with `full-color` and `en-alt` beside its edition: positions are
/// ordered by their times only among the editions their work has.
fn a_work_in_three_editions(conn: &Connection, root: &Path) -> (i64, PathBuf) {
    let path = root.join("taiyaku.json");
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{
          "raw-mono":{"label":"R","members":[
            {"path":"raw/v01.cbz","sha256":"deadbeef","pages":300}]},
          "full-color":{"label":"C","members":[
            {"path":"color/v01.cbz","sha256":"c0c0","pages":300}]},
          "en-alt":{"label":"E","members":[
            {"path":"en/v01.cbz","sha256":"eeee","pages":300}]}},
        "hub":"raw-mono","alignments":[]}"#;
    std::fs::write(&path, json).unwrap();
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id = crate::import::sidecar(conn, &doc, &path).expect("import");
    (work_id, path)
}

fn write_sibling(root: &Path, suffix: &str, text: &str) {
    std::fs::write(root.join(format!("taiyaku.{suffix}")), text).unwrap();
}

// -- nothing beside the sidecar at all -------------------------------------

#[test]
fn no_sibling_files_at_all_is_a_report_with_nothing_in_it() {
    let root = scratch("no-siblings");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert!(report.is_empty(), "{report:?}");
}

// -- progress ---------------------------------------------------------------

#[test]
fn a_progress_json_beside_the_sidecar_migrates_the_reading_position() {
    let root = scratch("progress-applies");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "progress.json",
        r#"{"edition":"raw-mono","slot":299,"end":{"kind":"comic",
            "at":{"sha256":"deadbeef","nth":0,"page":299}}}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.progress, Some(ProgressOutcome::Applied));

    let recovered = state::progress(&conn, work_id, THE_READER).expect("reads");
    assert_eq!(recovered.len(), 1, "a position was recorded");
    assert_eq!(recovered[0].edition, "raw-mono");
    assert_eq!(recovered[0].slot, 299);
    assert_eq!(recovered[0].end, None);
}

/// A versioned document carrying more than one position must land *every*
/// position, not just the first — `apply_progress` loops over
/// `progressdoc::from_json`'s output.
///
/// **And each position's own `updated`.** `apply_progress`'s comment in
/// `migrate.rs` states what a restamp does. The two times below are minutes
/// apart, so a version that restamps them is red on the times.
#[test]
fn a_versioned_progress_json_migrates_every_position() {
    let root = scratch("progress-versioned");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work_in_three_editions(&conn, &root);
    write_sibling(
        &root,
        "progress.json",
        r#"{"taiyaku_progress":1,"positions":[
             {"edition":"raw-mono","slot":299,"updated":"2026-08-27 09:00:00",
              "end":{"kind":"comic","at":{"sha256":"deadbeef","nth":0,"page":299}}},
             {"edition":"full-color","slot":33,"updated":"2026-08-27 09:24:41"}]}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.progress, Some(ProgressOutcome::Applied));

    let recovered = state::progress(&conn, work_id, THE_READER).expect("reads");
    assert_eq!(
        recovered.len(),
        2,
        "both positions must have been recorded, got: {recovered:?}"
    );
    let by_edition: BTreeMap<&str, u32> = recovered
        .iter()
        .map(|p| (p.edition.as_str(), p.slot))
        .collect();
    assert_eq!(by_edition.get("raw-mono"), Some(&299));
    assert_eq!(by_edition.get("full-color"), Some(&33));
    assert!(recovered.iter().all(|p| p.end.is_none()));
    assert_eq!(
        recovered
            .iter()
            .map(|p| (p.edition.as_str(), p.updated.as_str()))
            .collect::<Vec<_>>(),
        vec![
            ("full-color", "2026-08-27 09:24:41"),
            ("raw-mono", "2026-08-27 09:00:00"),
        ],
        "each position kept the time the document recorded, and the newer \
         one is the head a reader resumes into"
    );
}

#[test]
fn portable_end_observations_round_trip_with_exact_and_widened_comic_anchors() {
    let root = scratch("progress-evidence");
    let path = root.join("taiyaku.json");
    let layout = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw.cbz","sha256":"deadbeef","pages":6}],"spreads":[5]},
        "book":{"label":"B","members":[{"path":"book.epub","sha256":"cafe","pages":4}]}},
        "hub":"raw","alignments":[]}"#;
    let library = Library::open_in_memory().unwrap();
    let conn = library.conn();
    let doc = taiyaku_core::Sidecar::from_json(layout).unwrap();
    let id = crate::import::sidecar(&conn, &doc, &path).unwrap();
    let original = EndObservation::Comic {
        at: taiyaku_core::MemberPage {
            sha256: "deadbeef".into(),
            nth: 0,
            page: 5,
            half: Some(taiyaku_core::Half::Left),
        },
    };
    let book = EndObservation::Epub {
        revision: "epub-v1:cafe:4".into(),
    };
    // A book's original evidence is independent of its ordinary resume block.
    for (edition, slot, updated, end) in [
        ("raw", 6, "2026-08-27 09:00:00", &original),
        ("book", 2, "2026-08-27 09:24:41", &book),
    ] {
        state::put_progress_at_with_end(
            &conn,
            id,
            THE_READER,
            &Progress {
                edition: edition.into(),
                slot,
            },
            Some(updated),
            state::Numbering::Store,
            Some(end),
        )
        .unwrap();
    }
    export::work(&conn, id, THE_READER, None).unwrap();
    let text = std::fs::read_to_string(root.join("taiyaku.progress.json")).unwrap();
    let json: serde_json::Value = serde_json::from_str(&text).unwrap();
    assert_eq!(json["taiyaku_progress"], 2);
    assert!(json["positions"][1].get("at").is_none());

    for (layout, slot, end) in [
        (layout.to_owned(), 6, Some(&original)),
        (layout.replace("[5]", "[1,5]"), 7, Some(&original)),
        // The original page still exists even when it is no longer the end.
        (
            layout.replace(
                "\"pages\":6}]",
                "\"pages\":6},{\"path\":\"extra.cbz\",\"sha256\":\"bb\",\"pages\":1}]",
            ),
            6,
            Some(&original),
        ),
        (layout.replace("deadbeef", "faded"), 6, None),
        // Page 5 is now whole, and would open at slot 7 on an approximate match.
        (layout.replace("[5]", "[0,1]"), 6, None),
    ] {
        let library = Library::open_in_memory().unwrap();
        let conn = library.conn();
        let doc = taiyaku_core::Sidecar::from_json(&layout).unwrap();
        let id = crate::import::sidecar(&conn, &doc, &path).unwrap();
        let report = work(&conn, id, THE_READER, &path).unwrap();
        assert_eq!(report.progress, Some(ProgressOutcome::Applied));
        let rows = state::progress(&conn, id, THE_READER).unwrap();
        let [epub, comic] = rows.as_slice() else {
            panic!("expected the two original positions: {rows:?}");
        };
        assert_eq!(
            (&*epub.edition, epub.slot, &*epub.updated),
            ("book", 2, "2026-08-27 09:24:41")
        );
        assert_eq!(epub.end.as_ref(), Some(&book));
        assert_eq!(
            (&*comic.edition, comic.slot, &*comic.updated),
            ("raw", slot, "2026-08-27 09:00:00")
        );
        assert_eq!(comic.end.as_ref(), end, "{layout}");
        if let Some(EndObservation::Comic { at }) = end {
            let anchored =
                state::progress_anchored_in(&conn, id, THE_READER, state::Numbering::Store)
                    .unwrap();
            assert_eq!(anchored[1].at.as_ref(), Some(at));
        }
    }
}

/// A document written while its last page was whole, read into a library that
/// flags the page: the reader saw both halves, so the place and its evidence
/// go to the second, the anchor the row is written with.
#[test]
fn an_end_on_a_whole_page_is_imported_onto_the_spread_it_became() {
    let layout = |spreads: &str| {
        format!(
            r#"{{"taiyaku":1,"work":{{"title":"T","reading":"rtl"}},
              "editions":{{"raw":{{"label":"R","members":[
                {{"path":"raw.cbz","sha256":"deadbeef","pages":6}}],"spreads":{spreads}}}}},
              "hub":"raw","alignments":[]}}"#
        )
    };
    for (spreads, slot, half) in [
        ("[]", 5, None),
        ("[5]", 6, Some(taiyaku_core::Half::Left)),
        ("[1,5]", 7, Some(taiyaku_core::Half::Left)),
    ] {
        let root = scratch("progress-evidence-widened");
        let path = root.join("taiyaku.json");
        let library = Library::open_in_memory().unwrap();
        let conn = library.conn();
        let doc = taiyaku_core::Sidecar::from_json(&layout(spreads)).unwrap();
        let id = crate::import::sidecar(&conn, &doc, &path).unwrap();
        write_sibling(
            &root,
            "progress.json",
            r#"{"taiyaku_progress":2,"positions":[{"edition":"raw","slot":5,
                "updated":"2026-12-01 09:00:00","end":{"kind":"comic",
                "at":{"sha256":"deadbeef","nth":0,"page":5}}}]}"#,
        );

        let report = work(&conn, id, THE_READER, &path).unwrap();

        assert_eq!(report.progress, Some(ProgressOutcome::Applied));
        let held =
            state::progress_anchored_in(&conn, id, THE_READER, state::Numbering::Store).unwrap();
        let at = taiyaku_core::MemberPage {
            sha256: "deadbeef".into(),
            nth: 0,
            page: 5,
            half,
        };
        assert_eq!(
            held.iter()
                .map(|p| (p.slot, p.at.as_ref(), p.end.as_ref()))
                .collect::<Vec<_>>(),
            [(
                slot,
                Some(&at),
                Some(&EndObservation::Comic { at: at.clone() })
            )],
            "spreads {spreads}"
        );
    }
}

#[test]
fn a_position_already_recorded_is_not_overwritten_by_the_file() {
    let root = scratch("progress-kept");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    // The reader has already moved on since whatever the file remembers.
    state::put_progress(
        &conn,
        work_id,
        THE_READER,
        &Progress {
            edition: "raw-mono".to_string(),
            slot: 42,
        },
    )
    .expect("recording the live position");
    write_sibling(
        &root,
        "progress.json",
        r#"{"taiyaku_progress":2,"positions":[{"edition":"raw-mono","slot":299,
            "updated":"2099-08-27 09:00:00","end":{"kind":"comic",
            "at":{"sha256":"deadbeef","nth":0,"page":299}}}]}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.progress, Some(ProgressOutcome::AlreadyPresent));

    let recovered = state::progress(&conn, work_id, THE_READER).expect("reads");
    assert_eq!(recovered.len(), 1, "still recorded");
    assert_eq!(recovered[0].slot, 42, "the file must not have won");
    assert_eq!(recovered[0].end, None);
}

#[test]
fn an_explicit_null_progress_version_does_not_write_or_settle_the_file() {
    let root = scratch("progress-null-version");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "progress.json",
        r#"{"taiyaku_progress":null,"edition":"raw-mono","slot":11}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");
    assert!(
        matches!(report.progress, Some(ProgressOutcome::Malformed(_))),
        "{report:?}"
    );
    assert!(
        state::progress(&conn, work_id, THE_READER)
            .unwrap()
            .is_empty()
    );
    assert_eq!(marker(&conn, work_id, PROGRESS).unwrap(), None);
}

#[test]
fn a_progress_json_that_does_not_parse_is_reported_and_skipped() {
    let root = scratch("progress-malformed");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(&root, "progress.json", "not json at all");

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");
    match report.progress {
        Some(ProgressOutcome::Malformed(msg)) => assert!(!msg.is_empty()),
        other => panic!("expected Malformed, got {other:?}"),
    }
    assert_eq!(
        state::progress(&conn, work_id, THE_READER).expect("reads"),
        Vec::new(),
        "nothing was written from an unreadable file"
    );
}

/// **A database error partway through a document writes no position at all,
/// and the next import applies the whole document** (O79).
///
/// **The refusal is a trigger, because nothing in the schema can refuse a
/// later position once an earlier one was accepted.** `progress` has no
/// `CHECK`; every value the insert binds is non-null; both foreign keys name
/// the same work and reader for every position; and a repeated edition is an
/// upsert rather than a conflict. A malformed position is no trigger either:
/// `progressdoc::from_json` parses the whole document before the loop writes
/// anything, which `a_progress_json_that_does_not_parse_is_reported_and_skipped`
/// covers. What is left is SQLite refusing one statement partway through,
/// which a test cannot otherwise place at one position.
///
/// The message is asserted so the failure is known to be the trigger at the
/// second position, and not something earlier that would leave nothing written
/// for a different reason.
#[test]
fn a_database_error_partway_through_a_progress_json_writes_nothing_and_is_retried() {
    let root = scratch("progress-fails-partway");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work_in_three_editions(&conn, &root);
    write_sibling(
        &root,
        "progress.json",
        r#"{"taiyaku_progress":2,"positions":[
             {"edition":"raw-mono","slot":7,"updated":"2026-08-27 09:00:00",
              "end":{"kind":"comic","at":{"sha256":"deadbeef","nth":0,"page":7}}},
             {"edition":"full-color","slot":33,"updated":"2026-08-27 09:24:41"},
             {"edition":"en-alt","slot":2,"updated":"2026-08-27 09:30:00"}]}"#,
    );
    conn.execute_batch(
        "CREATE TRIGGER refuse_full_color BEFORE INSERT ON progress
           WHEN NEW.edition = 'full-color'
         BEGIN SELECT RAISE(ABORT, 'refusing full-color'); END;",
    )
    .expect("creating the trigger");

    let first = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");
    match &first.progress {
        Some(ProgressOutcome::Malformed(msg)) => assert!(
            msg.contains("refusing full-color"),
            "the trigger at the second position is what failed: {msg}"
        ),
        other => panic!("expected Malformed, got {other:?}"),
    }
    assert_eq!(
        state::progress(&conn, work_id, THE_READER).expect("reads"),
        Vec::new(),
        "the position before the refusal must not be left written"
    );
    assert_eq!(
        marker(&conn, work_id, PROGRESS).expect("reads the marker"),
        None,
        "a document that failed to apply is not settled"
    );

    conn.execute_batch("DROP TRIGGER refuse_full_color")
        .expect("dropping the trigger");
    let second = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(
        second.progress,
        Some(ProgressOutcome::Applied),
        "the next import applies the document rather than reading a partial \
         write as a position already held"
    );
    let rows = state::progress(&conn, work_id, THE_READER).expect("reads");
    assert!(matches!(rows[2].end, Some(EndObservation::Comic { .. })));
    let by_edition: BTreeMap<String, u32> = rows.into_iter().map(|p| (p.edition, p.slot)).collect();
    assert_eq!(
        by_edition,
        BTreeMap::from([
            ("en-alt".to_string(), 2),
            ("full-color".to_string(), 33),
            ("raw-mono".to_string(), 7),
        ]),
        "every position the document holds"
    );
}

// -- notes --------------------------------------------------------------

#[test]
fn a_notes_json_beside_the_sidecar_migrates_every_note_id_body_and_region() {
    let root = scratch("notes-applies");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "notes.json",
        r#"{"work":"t","notes":[
            {"id":"01H1","edition":"raw-mono","slot":0,"body":"whole slot","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"},
            {"id":"01H2","edition":"raw-mono","slot":3,
             "region":{"x":0.1,"y":0.2,"w":0.3,"h":0.4},"color":"amber",
             "body":"on a panel","created":"2026-08-14T10:01:00Z","updated":"2026-08-14T10:01:00Z"}
        ]}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.notes, Some(NotesOutcome::Applied { count: 2 }));

    let recovered = state::notes(&conn, work_id, THE_READER).expect("reads");
    assert_eq!(
        recovered.notes,
        vec![
            Note {
                text: None,
                id: "01H1".to_string(),
                edition: "raw-mono".to_string(),
                slot: 0,
                region: None,
                color: None,
                body: "whole slot".to_string(),
                created: "2026-08-14T10:00:00Z".to_string(),
                updated: "2026-08-14T10:00:00Z".to_string(),
                stale: false,
                at: None,
            },
            Note {
                text: None,
                id: "01H2".to_string(),
                edition: "raw-mono".to_string(),
                slot: 3,
                region: Some(Region {
                    x: 0.1,
                    y: 0.2,
                    w: 0.3,
                    h: 0.4
                }),
                color: Some("amber".to_string()),
                body: "on a panel".to_string(),
                created: "2026-08-14T10:01:00Z".to_string(),
                updated: "2026-08-14T10:01:00Z".to_string(),
                stale: false,
                at: None,
            },
        ],
        "every note's id, body and region must survive exactly"
    );
}

#[test]
fn notes_already_held_are_not_overwritten_by_the_file() {
    let root = scratch("notes-kept");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    state::put_notes(
        &conn,
        work_id,
        THE_READER,
        &Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "t".to_string(),
            notes: vec![Note {
                text: None,
                id: "live".to_string(),
                edition: "raw-mono".to_string(),
                slot: 0,
                region: None,
                color: None,
                body: "written since".to_string(),
                created: "2026-08-15T00:00:00Z".to_string(),
                updated: "2026-08-15T00:00:00Z".to_string(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("recording a live note");
    write_sibling(
        &root,
        "notes.json",
        r#"{"work":"t","notes":[{"id":"stale","edition":"raw-mono","slot":0,"body":"old","created":"2026-08-01T00:00:00Z","updated":"2026-08-01T00:00:00Z"}]}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.notes, Some(NotesOutcome::AlreadyPresent));

    let recovered = state::notes(&conn, work_id, THE_READER).expect("reads");
    assert_eq!(recovered.notes.len(), 1);
    assert_eq!(recovered.notes[0].id, "live", "the file must not have won");
}

/// **A reader's deletion of their last note sticks.** Deciding "has this
/// already been migrated?" by asking whether the database currently holds
/// anything answers a different question. An emptied live state is
/// indistinguishable from "never migrated" — and `taiyaku serve` imports
/// every path it is given on **every start**, so a deletion that an import
/// could undo would be undone at every restart.
#[test]
fn deleting_the_last_note_is_not_undone_by_the_next_import() {
    let root = scratch("notes-deleted-stays-deleted");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "notes.json",
        r#"{"work":"t","notes":[{"id":"01H1","edition":"raw-mono","slot":0,"body":"a reader's note","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}]}"#,
    );

    let first = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(first.notes, Some(NotesOutcome::Applied { count: 1 }));

    // The reader deletes their last note: `PUT /notes` with an empty
    // document, which is exactly this.
    state::put_notes(
        &conn,
        work_id,
        THE_READER,
        &Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "t".to_string(),
            notes: Vec::new(),
        },
    )
    .expect("the reader deletes their last note");

    let second = work(&conn, work_id, THE_READER, &path).expect("migrates again");
    assert_eq!(
        second.notes,
        Some(NotesOutcome::Unread),
        "this document was migrated once; the file is history and is not read \
         again — and `Unread` rather than `AlreadyPresent`, because the \
         database now holds no note at all, which is the fact `kept` used to \
         hide (review 3, C1)"
    );
    assert!(
        state::notes(&conn, work_id, THE_READER)
            .expect("reads")
            .notes
            .is_empty(),
        "the deleted note must stay deleted — the sibling file is still on disk, \
         untouched, and `migrate.rs` deliberately never removes it"
    );
}

/// Clearing every labelled page (`PUT /truth` with an empty document) must
/// stick, and this is the document that matters most. Labelling is hours of
/// irreplaceable human work in both directions — resurrecting deleted boxes is
/// as wrong as losing them.
#[test]
fn clearing_every_labelled_page_is_not_undone_by_the_next_import() {
    let root = scratch("truth-cleared-stays-cleared");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "truth.json",
        r#"{"taiyaku_truth":1,"editions":{"raw-mono":{"members":[],"pages":{
            "0":[],
            "3":[{"x":0.1,"y":0.2,"w":0.3,"h":0.05,"axis":"v","kind":"dialogue","ignore":false,"text":null}]
        }}}}"#,
    );

    let first = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(
        first.truth,
        Some(TruthOutcome::Applied { pages: 2, boxes: 1 })
    );

    state::put_truth(&conn, work_id, &taiyaku_core::TruthDoc::new())
        .expect("the reader clears every labelled page");

    let second = work(&conn, work_id, THE_READER, &path).expect("migrates again");
    assert_eq!(
        second.truth,
        Some(TruthOutcome::Unread),
        "left unread, and the database holds nothing for it either"
    );
    assert!(
        state::truth(&conn, work_id).expect("reads").is_none(),
        "the cleared labelling must stay cleared"
    );
}

/// "Migrated once" is a property of the work and the document, not of the
/// file's existence: a sibling that appears *after* the first import is not
/// read either. This is the same rule seen from the other side, and it is
/// what closes the route the two tests above do not — import a work with no
/// siblings at all, `export --in-place` to write them, delete the note, and
/// without this the deletion would come back at the next start.
///
/// It is also the boundary of what this module promises: a one-way migration
/// for an existing install's first import, never a sync. Losing the database
/// is what makes a sibling file authoritative again, and that wipes these
/// markers with everything else.
#[test]
fn a_sibling_written_after_the_first_import_is_not_migrated_later() {
    let root = scratch("sibling-appears-later");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);

    let first = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert!(
        first.is_empty(),
        "nothing beside the sidecar yet: {first:?}"
    );

    write_sibling(
        &root,
        "notes.json",
        r#"{"work":"t","notes":[{"id":"01H1","edition":"raw-mono","slot":0,"body":"exported, then deleted","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}]}"#,
    );

    let second = work(&conn, work_id, THE_READER, &path).expect("migrates again");
    assert_eq!(
        second.notes,
        Some(NotesOutcome::Unread),
        "neither side holds this document: the file was never read, and the \
         rows are empty"
    );
    assert!(
        state::notes(&conn, work_id, THE_READER)
            .expect("reads")
            .notes
            .is_empty(),
        "rows are current and files are history, whenever the file appeared"
    );
    assert!(
        !crate::migrate::absorbed(&conn, work_id, crate::migrate::NOTES).expect("marker"),
        "and it is not this library's to overwrite or remove either — see \
         `export::work`'s own tests for the other half"
    );
}

/// The one outcome that is *not* recorded as migrated, and the module doc
/// says why: a file that could not be read has not been migrated, and fixing
/// it and importing again is the documented way to recover. Nothing else in
/// this module would let a reader retry.
#[test]
fn a_sibling_that_was_malformed_is_migrated_once_it_is_fixed() {
    let root = scratch("malformed-then-fixed");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(&root, "notes.json", "{ this is not valid json");

    let first = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");
    assert!(matches!(first.notes, Some(NotesOutcome::Malformed(_))));

    write_sibling(
        &root,
        "notes.json",
        r#"{"work":"t","notes":[{"id":"01H1","edition":"raw-mono","slot":0,"body":"fixed by hand","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}]}"#,
    );

    let second = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(second.notes, Some(NotesOutcome::Applied { count: 1 }));
    assert_eq!(
        state::notes(&conn, work_id, THE_READER)
            .expect("reads")
            .notes
            .len(),
        1
    );
}

#[test]
fn a_notes_json_that_does_not_parse_is_reported_and_skipped() {
    let root = scratch("notes-malformed");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(&root, "notes.json", "{ this is not valid json");

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");
    match report.notes {
        Some(NotesOutcome::Malformed(msg)) => assert!(!msg.is_empty()),
        other => panic!("expected Malformed, got {other:?}"),
    }
    assert!(
        state::notes(&conn, work_id, THE_READER)
            .expect("reads")
            .notes
            .is_empty(),
        "nothing was written from an unreadable file"
    );
}

/// A notes document a newer taiyaku wrote may mean something else by keys
/// this build knows, so the import refuses it and writes none of it
/// (pre-deploy spec §3, decision 5).
#[test]
fn a_newer_notes_json_is_refused_and_nothing_of_it_is_written() {
    let root = scratch("newer-notes");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    // Spaced as no serialiser here writes it, so a file written back from the
    // parsed document differs from it.
    let newer = r#"{ "taiyaku_notes": 2, "work": "t", "notes": [{"id":"01H1","edition":"raw-mono","slot":0,"body":"from a newer taiyaku","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}] }"#;
    write_sibling(&root, "notes.json", newer);
    let notes_path = root.join("taiyaku.notes.json");

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");

    assert_eq!(
        report.notes,
        Some(NotesOutcome::Malformed(format!(
            "{}: this document declares taiyaku_notes format version 2, and this build reads 1. \
             Refusing to read it rather than dropping the fields it does not understand and \
             writing them back out as version 1 — upgrade taiyaku instead",
            notes_path.display()
        )))
    );
    assert!(
        state::notes(&conn, work_id, THE_READER)
            .expect("reads")
            .notes
            .is_empty(),
        "no note row is written from a newer document"
    );
    assert_eq!(
        std::fs::read_to_string(&notes_path).expect("reads"),
        newer,
        "the file is left as it was"
    );
}

/// A newer notes document may add a key this build has no name for; it is
/// still refused as newer, not as unreadable, because the version is asked
/// before the shape (O264).
#[test]
fn a_newer_notes_json_with_a_key_this_build_does_not_know_is_refused_as_newer() {
    let root = scratch("newer-notes-new-key");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    // Spaced as no serialiser here writes it, so a file written back differs.
    let newer = r#"{ "taiyaku_notes": 2, "work": "t", "notes": [{"id":"01H1","edition":"raw-mono","slot":0,"ink":"red","body":"b","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}] }"#;
    write_sibling(&root, "notes.json", newer);
    let notes_path = root.join("taiyaku.notes.json");

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");

    assert_eq!(
        report.notes,
        Some(NotesOutcome::Malformed(format!(
            "{}: this document declares taiyaku_notes format version 2, and this build reads 1. \
             Refusing to read it rather than dropping the fields it does not understand and \
             writing them back out as version 1 — upgrade taiyaku instead",
            notes_path.display()
        )))
    );
    assert_eq!(
        std::fs::read_to_string(&notes_path).expect("reads"),
        newer,
        "the file is left as it was"
    );
}

/// At this build's own version an unknown key is still a malformed document:
/// asking the version first refuses only what is newer.
#[test]
fn a_version_1_notes_json_with_a_key_this_build_does_not_know_is_malformed() {
    let root = scratch("notes-v1-new-key");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "notes.json",
        r#"{"taiyaku_notes":1,"work":"t","notes":[{"id":"01H1","edition":"raw-mono","slot":0,"ink":"red","body":"b","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}]}"#,
    );
    let notes_path = root.join("taiyaku.notes.json");

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");

    match report.notes {
        Some(NotesOutcome::Malformed(why)) => assert!(
            why.starts_with(&format!(
                "{}: not a readable notes document: unknown field `ink`",
                notes_path.display()
            )),
            "{why}"
        ),
        other => panic!("expected the document refused as malformed, got {other:?}"),
    }
}

// -- anchors (O244) ---------------------------------------------------------

/// A position and a note read from their documents are written through
/// `state::`, which names the page each slot shows (decision 7), so each
/// answers that page after the member before it goes. Both on `b`'s second
/// page, slot 4 beside `a`'s three, and slot 1 once `a` is imported away.
#[test]
fn an_imported_position_and_note_answer_their_page_after_the_member_before_them_goes() {
    let root = scratch("anchored");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let path = root.join("taiyaku.json");
    let of = |members: &str| {
        let json = format!(
            r#"{{"taiyaku":1,"work":{{"title":"T","reading":"rtl"}},
                 "editions":{{"raw":{{"label":"R","members":[{members}]}}}},
                 "hub":"raw","alignments":[]}}"#
        );
        std::fs::write(&path, &json).unwrap();
        taiyaku_core::Sidecar::from_json(&json).expect("parses")
    };
    let a = r#"{"path":"raw/a.cbz","sha256":"aa","pages":3}"#;
    let b = r#"{"path":"raw/b.cbz","sha256":"bb","pages":4}"#;
    let work_id = crate::import::sidecar(&conn, &of(&format!("{a},{b}")), &path).expect("import");
    write_sibling(&root, "progress.json", r#"{"edition":"raw","slot":4}"#);
    write_sibling(
        &root,
        "notes.json",
        r#"{"work":"t","notes":[
            {"id":"01H1","edition":"raw","slot":4,"body":"on b",
             "created":"2026-11-10T10:00:00Z","updated":"2026-11-10T10:00:00Z"}
        ]}"#,
    );
    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(
        (report.progress, report.notes),
        (
            Some(ProgressOutcome::Applied),
            Some(NotesOutcome::Applied { count: 1 })
        ),
        "the fixture: both documents are applied"
    );

    assert_eq!(
        crate::import::sidecar(&conn, &of(b), &path).expect("imports without a"),
        work_id,
        "the fixture: the same work"
    );
    let positions: Vec<u32> = state::progress(&conn, work_id, THE_READER)
        .expect("reads the positions")
        .iter()
        .map(|position| position.slot)
        .collect();
    let notes: Vec<(u32, bool)> = state::notes(&conn, work_id, THE_READER)
        .expect("reads the notes")
        .notes
        .iter()
        .map(|note| (note.slot, note.stale))
        .collect();
    assert_eq!(
        (positions, notes),
        (vec![1], vec![(1, false)]),
        "b's second page, now slot 1"
    );
}

// -- truth ------------------------------------------------------------------

/// **The test that matters most in this module.** A page that was examined
/// and found to hold no text must migrate as a present, empty key — not as
/// an absent one, which would read back as "nobody ever looked". That
/// distinction is exactly what `truth_page` exists for
/// (`schema/001_initial.sql`'s own comment: "in manual work that
/// difference is the progress tracker").
#[test]
fn a_truth_json_beside_the_sidecar_migrates_a_page_examined_and_found_empty() {
    let root = scratch("truth-applies");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "truth.json",
        r#"{"taiyaku_truth":1,"editions":{"raw-mono":{"members":[],"pages":{
            "0":[],
            "3":[{"x":0.1,"y":0.2,"w":0.3,"h":0.05,"axis":"v","kind":"dialogue","ignore":false,"text":null}]
        }}}}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(
        report.truth,
        Some(TruthOutcome::Applied { pages: 2, boxes: 1 })
    );

    let recovered = state::truth(&conn, work_id)
        .expect("reads")
        .expect("something was labelled");
    let edition = recovered
        .editions
        .get("raw-mono")
        .expect("the edition survived");
    assert!(
        edition.pages.contains_key(&0),
        "page 0 must be present, not absent — it was examined"
    );
    assert_eq!(
        edition.pages.get(&0),
        Some(&Vec::new()),
        "page 0 was found empty, not never-opened"
    );
    assert_eq!(
        edition.pages.get(&3).map(Vec::len),
        Some(1),
        "the labelled page still carries its box"
    );
}

#[test]
fn truth_already_held_is_not_overwritten_by_the_file() {
    let root = scratch("truth-kept");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    let live = taiyaku_core::TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions: BTreeMap::from([(
            "raw-mono".to_string(),
            taiyaku_core::TruthEdition {
                members: Vec::new(),
                pages: BTreeMap::from([(9, Vec::new())]),
            },
        )]),
    };
    state::put_truth(&conn, work_id, &live).expect("recording live truth");
    write_sibling(
        &root,
        "truth.json",
        r#"{"taiyaku_truth":1,"editions":{"raw-mono":{"members":[],"pages":{"0":[]}}}}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.truth, Some(TruthOutcome::AlreadyPresent));

    let recovered = state::truth(&conn, work_id)
        .expect("reads")
        .expect("still there");
    let edition = recovered.editions.get("raw-mono").unwrap();
    assert!(
        edition.pages.contains_key(&9) && !edition.pages.contains_key(&0),
        "the file must not have won: {edition:?}"
    );
}

#[test]
fn a_truth_json_that_does_not_parse_is_reported_and_skipped() {
    let root = scratch("truth-malformed");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(&root, "truth.json", "{ not json");

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");
    match report.truth {
        Some(TruthOutcome::Malformed(msg)) => assert!(!msg.is_empty()),
        other => panic!("expected Malformed, got {other:?}"),
    }
    assert!(
        state::truth(&conn, work_id).expect("reads").is_none(),
        "nothing was written from an unreadable file — TruthDoc has no PartialEq, see state/tests.rs"
    );
}

// -- library.json -------------------------------------------------------

#[test]
fn a_library_json_beside_the_sidecar_migrates_hand_fixed_metadata() {
    let root = scratch("library-applies");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "library.json",
        r#"{"taiyaku_library":1,"updated":"2026-08-14T11:00:00Z","volume":3.0,"tags":["seinen"]}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.library, Some(LibraryOutcome::Applied));

    let recovered = librarydoc::of(&conn, work_id).expect("reads");
    assert_eq!(recovered.volume, Some(3.0));
    assert_eq!(recovered.tags, vec!["seinen".to_string()]);
}

/// The document files it in a run, whose order then has it after the issues, as the
/// next scan would.
#[test]
fn a_library_json_that_files_a_work_in_a_run_gives_it_a_place() {
    let root = scratch("library-files-in-a-run");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let comics = root.join("comics");
    for issue in ["Batgirl #1.cbz", "Batgirl #2.cbz"] {
        crate::scan::tests::write_archive(&comics.join("Batgirl").join(issue), 2);
    }
    let scanned = crate::scan::add_root(&conn, &comics).expect("adds the directory");
    crate::scan::scan_root(&conn, &scanned).expect("walks it");
    crate::derive::derive(&conn).expect("derives");
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "library.json",
        r#"{"taiyaku_library":1,"updated":"2026-08-14T11:00:00Z",
            "series":{"titles":[{"title":"Batgirl","kind":"romaji","primary":true}]}}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.library, Some(LibraryOutcome::Applied));

    let series: i64 = conn
        .query_row("SELECT id FROM series", [], |row| row.get(0))
        .expect("the run is the one series");
    let access = crate::account::Access::Every;
    let (_, page) = crate::browse::one_series(&conn, &access, 1, series, None)
        .expect("reads the series")
        .expect("shows a book");
    let titles: Vec<&str> = page.iter().map(|book| book.title.as_str()).collect();
    assert_eq!(titles, ["Batgirl #1", "Batgirl #2", "T"]);
}

#[test]
fn library_metadata_already_held_is_not_overwritten_by_the_file() {
    let root = scratch("library-kept");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    let live = librarydoc::LibraryDoc {
        taiyaku_library: librarydoc::VERSION,
        updated: "2026-08-15T00:00:00Z".to_string(),
        series: librarydoc::SeriesInfo::default(),
        volume: Some(9.0),
        title: None,
        editions: BTreeMap::new(),
        members: Vec::new(),
        tags: Vec::new(),
        external: BTreeMap::new(),
    };
    librarydoc::apply(&conn, work_id, &live).expect("recording live metadata");
    write_sibling(
        &root,
        "library.json",
        r#"{"taiyaku_library":1,"updated":"2026-08-14T11:00:00Z","volume":1.0}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.library, Some(LibraryOutcome::AlreadyPresent));

    let recovered = librarydoc::of(&conn, work_id).expect("reads");
    assert_eq!(recovered.volume, Some(9.0), "the file must not have won");
}

#[test]
fn a_library_json_that_does_not_parse_is_reported_and_skipped() {
    let root = scratch("library-malformed");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(&root, "library.json", "{ nope");

    let report = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");
    match report.library {
        Some(LibraryOutcome::Malformed(msg)) => assert!(!msg.is_empty()),
        other => panic!("expected Malformed, got {other:?}"),
    }
    assert!(
        librarydoc::of(&conn, work_id).expect("reads").is_empty(),
        "nothing was written from an unreadable file"
    );
}

/// A truth or library document a newer taiyaku wrote is refused and left with
/// no marker, so the next import reads it again: a marker would leave a file
/// this library never had beside the work for good (O264).
#[test]
fn a_newer_truth_or_library_json_is_not_settled_and_the_next_import_reads_it() {
    let root = scratch("newer-truth-library");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    let truth = |version: u32| {
        format!(
            r#"{{"taiyaku_truth":{version},"editions":{{"raw-mono":{{"members":[],"pages":{{"0":[]}}}}}}}}"#
        )
    };
    let hand = |version: u32| {
        format!(r#"{{"taiyaku_library":{version},"updated":"2026-11-10T09:00:00Z","volume":3.0}}"#)
    };
    let newer_truth = taiyaku_core::TRUTH_VERSION + 1;
    let newer_library = librarydoc::VERSION + 1;
    write_sibling(&root, "truth.json", &truth(newer_truth));
    write_sibling(&root, "library.json", &hand(newer_library));

    let first = work(&conn, work_id, THE_READER, &path).expect("does not fail the import");

    match &first.truth {
        Some(TruthOutcome::Malformed(why)) => assert!(
            why.contains(&format!(
                "this document declares taiyaku_truth format version {newer_truth}"
            )),
            "{why}"
        ),
        other => panic!("expected the newer truth.json refused, got {other:?}"),
    }
    match &first.library {
        Some(LibraryOutcome::Malformed(why)) => assert!(
            why.contains(&format!(
                "this document declares taiyaku_library format version {newer_library}"
            )),
            "{why}"
        ),
        other => panic!("expected the newer library.json refused, got {other:?}"),
    }
    assert_eq!(marker(&conn, work_id, TRUTH).expect("reads"), None);
    assert_eq!(marker(&conn, work_id, LIBRARY).expect("reads"), None);

    write_sibling(&root, "truth.json", &truth(taiyaku_core::TRUTH_VERSION));
    write_sibling(&root, "library.json", &hand(librarydoc::VERSION));
    let second = work(&conn, work_id, THE_READER, &path).expect("migrates");

    assert_eq!(
        second.truth,
        Some(TruthOutcome::Applied { pages: 1, boxes: 0 })
    );
    assert_eq!(second.library, Some(LibraryOutcome::Applied));
}

// -- declared_version ---------------------------------------------------

/// Only a non-negative integer under the key declares a version; anything else
/// declares none, so no writer refuses a file for it.
#[test]
fn a_declared_version_is_a_non_negative_integer_under_the_key_or_nothing() {
    let root = scratch("declared-version");
    let at = |name: &str, text: &str| {
        let path = root.join(name);
        std::fs::write(&path, text).unwrap();
        path
    };

    assert_eq!(
        declared_version(
            &at("two.json", r#"{"taiyaku_library": 2}"#),
            "taiyaku_library"
        ),
        Some(2)
    );
    assert_eq!(
        declared_version(&root.join("missing.json"), "taiyaku_library"),
        None
    );
    for (name, text) in [
        ("not-json.json", "{ nope"),
        ("array.json", r#"[{"taiyaku_library": 2}]"#),
        ("other-key.json", r#"{"taiyaku": 2}"#),
        ("string.json", r#"{"taiyaku_library": "2"}"#),
        ("negative.json", r#"{"taiyaku_library": -1}"#),
        ("fraction.json", r#"{"taiyaku_library": 2.5}"#),
    ] {
        assert_eq!(
            declared_version(&at(name, text), "taiyaku_library"),
            None,
            "{name}: {text}"
        );
    }
}

#[test]
fn an_imported_position_gets_a_save_id_of_its_own_not_the_documents() {
    let root = scratch("progress-save-ignored");
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, path) = a_work(&conn, &root);
    write_sibling(
        &root,
        "progress.json",
        r#"{"taiyaku_progress":2,"positions":[
             {"edition":"raw-mono","slot":299,"updated":"2026-08-27 09:00:00","save":"x"}]}"#,
    );

    let report = work(&conn, work_id, THE_READER, &path).expect("migrates");
    assert_eq!(report.progress, Some(ProgressOutcome::Applied));

    let stored = crate::test_support::save_id(&conn, THE_READER, work_id, "raw-mono")
        .expect("the position has an id");
    assert!(
        stored.len() == 32 && stored.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')),
        "a fresh id, not the document's: {stored}"
    );
}
