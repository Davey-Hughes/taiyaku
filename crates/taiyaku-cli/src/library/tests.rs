/// The account these tests export and import as.
///
/// A fixture detail rather than a rule — which is the distinction spec A2
/// §5.1 turned on. It says only "whoever this test is".
const THE_READER: i64 = 1;

use super::*;
use taiyaku_library::Library;

/// A temp root nobody else is using, removed first in case a previous run
/// left one behind and created fresh — `cache/tests.rs`'s own `scratch`
/// helper, this module's copy of the same idiom.
///
/// **The process id is part of the name**, for the reason
/// `taiyaku-library/src/migrate/tests.rs`'s `scratch` sets out in full: `name`
/// alone separates tests within one run and nothing between runs, so a
/// `cargo test` overlapping a `cargo mutants` or a second terminal has two
/// processes sharing one directory, and either one's `remove_dir_all` deletes
/// the other's fixture mid-test.
fn scratch(name: &str) -> taiyaku_read::test_support::TempDir {
    taiyaku_read::test_support::TempDir::new(&format!("library-{name}"))
}

/// A minimal, valid sidecar: one hub edition of one member. `content_key`
/// hashes the member's *declared* `sha256`, not its actual bytes, so no
/// archive needs to exist on disk for any test in this module — the same
/// fixture shape `taiyaku-library/src/import/tests.rs`'s own `doc` uses.
fn sidecar_json(hub_sha: &str) -> String {
    sidecar_json_titled("T", hub_sha)
}

/// `sidecar_json` with a title of the caller's choosing — so two works in one
/// library can be told apart by what their exported document *says* rather
/// than by which file it came from, which is the only way to see the `--dir`
/// collision below at all: the colliding files are byte-identical in
/// everything except the work they describe.
fn sidecar_json_titled(title: &str, hub_sha: &str) -> String {
    format!(
        r#"{{"taiyaku":1,"work":{{"title":"{title}","reading":"rtl"}},
             "editions":{{"raw":{{"label":"R","members":[
               {{"path":"raw/v01.cbz","sha256":"{hub_sha}","pages":10}}]}}}},
             "hub":"raw","alignments":[]}}"#
    )
}

fn write_fixture(dir: &Path, hub_sha: &str) -> PathBuf {
    write_fixture_titled(dir, "T", hub_sha)
}

/// The filename is always `taiyaku.json` — that is this project's documented
/// convention, and the reason a work's identity is its `unique_slug` rather
/// than its filename — so every fixture written by this helper shares a stem
/// with every other one.
fn write_fixture_titled(dir: &Path, title: &str, hub_sha: &str) -> PathBuf {
    let path = dir.join("taiyaku.json");
    std::fs::write(&path, sidecar_json_titled(title, hub_sha)).unwrap();
    path
}

/// `taiyaku.<suffix>` beside a fixture written by `write_fixture` — this
/// module's own copy of `migrate/tests.rs`'s identical helper, for the
/// sibling-migration tests below.
fn write_sibling(dir: &Path, suffix: &str, text: &str) {
    std::fs::write(dir.join(format!("taiyaku.{suffix}")), text).unwrap();
}

// -- db_path: pure, so every branch is testable with no real environment ---

#[test]
fn a_flag_pins_the_db_path_over_either_variable() {
    let path = db_path(
        Some("/explicit/db.sqlite"),
        Some(std::ffi::OsStr::new("/xdg")),
        Some(std::ffi::OsStr::new("/home")),
    )
    .expect("resolves");
    assert_eq!(path, PathBuf::from("/explicit/db.sqlite"));
}

#[test]
fn an_empty_flag_is_treated_as_absent_and_falls_through_to_the_variables() {
    // `--db ""` is a single unset shell variable away from what a caller
    // typed; pinning the empty path would resolve under the working
    // directory, which is exactly the defect this module exists to avoid.
    // `cache_root`'s own doc comment makes the identical argument for
    // `--cache`.
    let path = db_path(Some(""), Some(std::ffi::OsStr::new("/xdg")), None).expect("resolves");
    assert_eq!(path, PathBuf::from("/xdg/taiyaku/library.db"));
}

#[test]
fn xdg_data_home_wins_over_home_when_both_are_absolute() {
    let path = db_path(
        None,
        Some(std::ffi::OsStr::new("/xdg")),
        Some(std::ffi::OsStr::new("/home")),
    )
    .expect("resolves");
    assert_eq!(path, PathBuf::from("/xdg/taiyaku/library.db"));
}

#[test]
fn a_relative_xdg_data_home_is_ignored_in_favour_of_home() {
    let path = db_path(
        None,
        Some(std::ffi::OsStr::new("relative")),
        Some(std::ffi::OsStr::new("/home")),
    )
    .expect("resolves");
    assert_eq!(path, PathBuf::from("/home/.local/share/taiyaku/library.db"));
}

#[test]
fn neither_flag_nor_variable_is_a_refusal_not_a_relative_fallback() {
    let err = db_path(None, None, None).unwrap_err();
    assert!(err.contains("--db"), "{err}");
    assert!(err.contains("XDG_DATA_HOME"), "{err}");
    assert!(err.contains("HOME"), "{err}");
}

#[test]
fn resolve_db_path_creates_the_parent_directory() {
    let root = scratch("resolve-creates-parent");
    let db = root.join("nested").join("further").join("library.db");
    let resolved = resolve_db_path(Some(db.to_str().unwrap())).expect("resolves");
    assert_eq!(resolved, db);
    assert!(
        db.parent().unwrap().is_dir(),
        "the parent directory was created so rusqlite can open a file under it"
    );
}

// -- canonical_sidecar_path --------------------------------------------------

#[test]
fn a_nonexistent_path_is_refused_naming_it_exactly_as_typed() {
    let err = canonical_sidecar_path(Path::new("does-not-exist-anywhere.json")).unwrap_err();
    assert!(err.contains("does-not-exist-anywhere.json"), "{err}");
}

#[test]
fn two_spellings_of_the_same_file_canonicalise_identically() {
    let root = scratch("canon-two-spellings");
    let path = write_fixture(&root, "aa");
    let dotted = root.join(".").join("taiyaku.json");
    // `Path`'s own `PartialEq` compares normalised components, where a `.`
    // that is not the leading component is already discarded — so `assert_ne!`
    // on the `PathBuf`s themselves would pass regardless of whether this test
    // proves anything. What `find_by_path`'s `SELECT ... WHERE sidecar_path =
    // ?1` actually compares is the *string* SQLite stores, so that is what
    // must differ here.
    assert_ne!(
        path.to_string_lossy(),
        dotted.to_string_lossy(),
        "the two spellings must actually differ as strings, or this proves nothing"
    );

    let a = canonical_sidecar_path(&path).expect("canonicalises");
    let b = canonical_sidecar_path(&dotted).expect("canonicalises");
    assert_eq!(a, b, "both spellings name the same real file");
}

// -- merge_summary ------------------------------------------------------

#[test]
fn a_plain_import_with_no_merge_outcomes_summarises_to_nothing() {
    assert_eq!(merge_summary(&[]), "");
}

#[test]
fn merge_outcomes_are_counted_by_kind_and_the_three_counted_variants_are_summed() {
    let outcomes = vec![
        Merged::Added,
        Merged::Added,
        Merged::Replaced,
        Merged::CarriedHandRuns(3),
        Merged::CarriedHandRuns(2),
        Merged::DroppedCredits(5),
        Merged::DroppedHandRuns(4),
    ];
    assert_eq!(
        merge_summary(&outcomes),
        " (added=2 replaced=1 carried_hand_runs=5 dropped_credits=5 dropped_hand_runs=4)"
    );
}

// -- dropped_hand_runs_warning ------------------------------------------

/// A start says so when it dropped a person's corrections, with the file and
/// how many over every spoke, and says nothing when it dropped none.
#[test]
fn a_start_warns_of_dropped_hand_runs_and_of_nothing_else() {
    let path = Path::new("/x/taiyaku.json");
    assert_eq!(dropped_hand_runs_warning(path, &[]), None);
    assert_eq!(
        dropped_hand_runs_warning(
            path,
            &[
                Merged::Replaced,
                Merged::CarriedHandRuns(3),
                Merged::DroppedCredits(5)
            ]
        ),
        None
    );
    let line = dropped_hand_runs_warning(
        path,
        &[
            Merged::DroppedHandRuns(4),
            Merged::Added,
            Merged::DroppedHandRuns(1),
        ],
    )
    .expect("five were dropped");
    assert!(
        line.starts_with("taiyaku: /x/taiyaku.json: 5 hand-corrected run(s)"),
        "{line}"
    );
}

// -- migration_summary ---------------------------------------------------

#[test]
fn a_migration_with_no_sibling_files_at_all_summarises_to_nothing() {
    assert_eq!(
        migration_summary(&taiyaku_library::migrate::SiblingMigration::default()),
        ""
    );
}

#[test]
fn a_migration_summary_names_every_document_that_had_a_sibling_file() {
    let report = taiyaku_library::migrate::SiblingMigration {
        progress: Some(taiyaku_library::migrate::ProgressOutcome::Applied),
        notes: Some(taiyaku_library::migrate::NotesOutcome::Applied { count: 3 }),
        truth: Some(taiyaku_library::migrate::TruthOutcome::AlreadyPresent),
        library: Some(taiyaku_library::migrate::LibraryOutcome::Malformed(
            "bad json".to_string(),
        )),
    };
    assert_eq!(
        migration_summary(&report),
        " (siblings: progress=migrated notes=migrated:3 truth=kept library=malformed)"
    );
}

/// `kept` and `unread` are different words because they are different facts:
/// printing `kept` for a document the database never held would claim, as
/// `kept` is documented, "the database already held state for that document".
#[test]
fn a_document_neither_side_holds_is_reported_as_unread_rather_than_kept() {
    let report = taiyaku_library::migrate::SiblingMigration {
        progress: Some(taiyaku_library::migrate::ProgressOutcome::Unread),
        notes: Some(taiyaku_library::migrate::NotesOutcome::Unread),
        truth: Some(taiyaku_library::migrate::TruthOutcome::Unread),
        library: Some(taiyaku_library::migrate::LibraryOutcome::Unread),
    };
    assert_eq!(
        migration_summary(&report),
        " (siblings: progress=unread notes=unread truth=unread library=unread)"
    );
}

// -- command dispatch --------------------------------------------------

#[test]
fn library_refuses_an_unknown_subcommand() {
    let err = command(&["frobnicate".to_string()]).unwrap_err();
    assert!(err.contains("frobnicate"), "{err}");
    assert!(err.contains("import"), "{err}");
    assert!(err.contains("export"), "{err}");
    assert!(err.contains("scan, derive, libraries,"), "{err}");
}

#[test]
fn library_with_no_subcommand_is_a_refusal_not_a_panic() {
    let err = command(&[]).unwrap_err();
    assert!(err.contains("import"), "{err}");
    assert!(err.contains("export"), "{err}");
    assert!(err.contains("scan, derive, libraries,"), "{err}");
}

// -- import: argument validation, no filesystem or database touched -------

#[test]
fn import_refuses_more_than_one_path() {
    let err = import(&["a.json".to_string(), "b.json".to_string()]).unwrap_err();
    assert!(err.contains("usage: taiyaku library import"), "{err}");
}

#[test]
fn import_refuses_an_unknown_flag() {
    let err = import(&["a.json".to_string(), "--bogus".to_string()]).unwrap_err();
    assert!(err.contains("--bogus"), "{err}");
    assert!(err.contains("--db"), "{err}");
}

// -- export: argument validation, no filesystem or database touched -------

#[test]
fn export_refuses_all_together_with_a_work_name() {
    let err = export(&["some-work".to_string(), "--all".to_string()]).unwrap_err();
    assert!(err.contains("--all takes no work name"), "{err}");
}

#[test]
fn export_refuses_neither_a_work_name_nor_all() {
    let err = export(&[]).unwrap_err();
    assert!(err.contains("name exactly one work"), "{err}");
}

/// C2: `export::target_dir` defaults to `sidecar_path`'s own parent, so an
/// export with neither flag would silently overwrite the file a work was
/// imported from — reverting whatever a reader hand-corrected since. This
/// must refuse before any database is opened, matching the "no filesystem or
/// database touched" tests above it, and the message must name both ways
/// out so a caller does not have to guess which one they wanted.
///
/// `--db` is still passed, pointed at a scratch path nothing ever creates:
/// belt and braces against the refusal being reordered after
/// `resolve_db_path` later, which, unguarded, reads `$XDG_DATA_HOME`/`$HOME`
/// and creates a real library there.
#[test]
fn export_refuses_without_dir_or_in_place_and_names_both_options() {
    let root = scratch("export-refuses-neither-flag");
    let db = root.join("unused.db");
    let err = export(&[
        "some-work".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .unwrap_err();
    assert!(err.contains("--dir"), "{err}");
    assert!(err.contains("--in-place"), "{err}");
    assert!(
        !db.exists(),
        "the refusal must come before a database is ever opened"
    );
}

/// The same refusal under `--all`: every work is a candidate for the same
/// silent overwrite, not just a single named one.
#[test]
fn export_all_refuses_without_dir_or_in_place_and_names_both_options() {
    let root = scratch("export-all-refuses-neither-flag");
    let db = root.join("unused.db");
    let err = export(&[
        "--all".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .unwrap_err();
    assert!(err.contains("--dir"), "{err}");
    assert!(err.contains("--in-place"), "{err}");
    assert!(
        !db.exists(),
        "the refusal must come before a database is ever opened"
    );
}

// -- import/export, end to end over a real on-disk database ---------------

#[test]
fn export_writes_the_documents_for_a_previously_imported_work() {
    let root = scratch("export-roundtrip");
    let path = write_fixture(&root, "dd");
    let db = root.join("library.db");
    let out_dir = root.join("out");

    let library = Library::open(&db).expect("opens a real on-disk library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    import_canonical(&library, &canonical).expect("imports");
    drop(library);

    // `sidecar_json`'s title is "T", which `unique_slug` lowercases to "t"
    // with nothing else in a fresh library to collide against.
    let args = [
        "t".to_string(),
        "--dir".to_string(),
        out_dir.to_str().unwrap().to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    export(&args).expect("exports");

    // Under `--dir`, a work's documents land in a subdirectory named for its
    // slug — see `export::work`'s own doc comment, and the `--all` collision
    // test below for why.
    let work_dir = out_dir.join("t");
    assert!(
        work_dir.join("taiyaku.json").exists(),
        "the sidecar itself was exported"
    );
    assert!(
        work_dir.join("taiyaku.notes.json").exists(),
        "notes.json is always written, per export::work's own doc comment"
    );
}

/// The account that was there first may be gone, and a visitor to a demo then
/// has the lowest id, but not a sidecar's notes and position. `--user` still
/// takes whoever it names.
#[test]
fn the_default_reader_is_never_a_visitor() {
    let library = Library::open_in_memory().expect("opens");
    let conn = library.conn();
    assert_eq!(resolve_export_user(&conn, None), Ok(THE_READER));
    for (id, name, visitor) in [(5, "visitor-first", 1), (6, "reader", 0), (7, "later", 0)] {
        conn.execute(
            "INSERT INTO user (id, name, password_hash, role, visitor)
             VALUES (?1, ?2, '!', 'user', ?3)",
            rusqlite::params![id, name, visitor],
        )
        .expect("adds an account");
    }
    assert_eq!(resolve_export_user(&conn, None), Ok(THE_READER));

    conn.execute("DELETE FROM user WHERE id = ?1", [THE_READER])
        .expect("removes the first account");

    assert_eq!(resolve_export_user(&conn, None), Ok(6));
    assert_eq!(resolve_export_user(&conn, Some("visitor-first")), Ok(5));
}

/// **Import then export, end to end.** Import a work with no siblings;
/// restore its `taiyaku.truth.json` from a backup (or copy it back from the
/// laptop it was labelled on); import again — which is what
/// `taiyaku serve <sidecar>...` does on every start; export in place. The
/// import line must say the database holds nothing for that file
/// (`truth=unread`), and the labelling must still be on disk afterwards.
#[test]
fn export_in_place_does_not_delete_a_sibling_the_database_never_absorbed() {
    let root = scratch("export-in-place-keeps-unabsorbed");
    let path = write_fixture(&root, "kk");
    let db = root.join("library.db");
    let truth_path = root.join("taiyaku.truth.json");

    let library = Library::open(&db).expect("opens a real on-disk library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (_id, _outcomes, first) = import_canonical(&library, &canonical).expect("imports");
    assert_eq!(
        migration_summary(&first),
        "",
        "nothing beside the sidecar on the first import"
    );

    let labelling = r#"{"taiyaku_truth":1,"editions":{"raw":{"members":[],"pages":{
        "3":[{"x":0.1,"y":0.2,"w":0.3,"h":0.05,"axis":"v","kind":"dialogue","ignore":false,"text":"hours of it"}]
    }}}}"#;
    std::fs::write(&truth_path, labelling).expect("the reader copies their labelling back");

    let (_id, _outcomes, second) = import_canonical(&library, &canonical).expect("imports again");
    let summary = migration_summary(&second);
    assert!(
        summary.contains("truth=unread"),
        "the import has to say the database holds nothing for it: {summary}"
    );
    drop(library);

    let args = [
        "t".to_string(),
        "--in-place".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    export(&args).expect("exports in place");

    assert_eq!(
        std::fs::read_to_string(&truth_path).unwrap_or_default(),
        labelling,
        "the labelling must still be on disk, byte for byte"
    );
}

/// C2's fix: a hand edit made to the sidecar after import is gone once
/// `--in-place` exports the database's copy back over it. That is
/// `--in-place`'s whole point — export intentionally reverting a stale file is
/// the flag working, not a bug — so this pins that the flag actually reaches
/// `target_dir`'s default-to-parent behaviour rather than the refusal above.
#[test]
fn export_in_place_writes_over_the_sidecar_it_was_imported_from() {
    let root = scratch("export-in-place");
    let path = write_fixture(&root, "hh");
    let db = root.join("library.db");

    let library = Library::open(&db).expect("opens a real on-disk library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    import_canonical(&library, &canonical).expect("imports");
    drop(library);

    // A hand edit to the file the database no longer knows about: a title.
    std::fs::write(
        &path,
        sidecar_json("hh").replace("\"T\"", "\"HAND EDITED\""),
    )
    .expect("hand-edits the source file");
    assert!(
        std::fs::read_to_string(&path)
            .unwrap()
            .contains("HAND EDITED"),
        "the hand edit must actually be on disk, or this test proves nothing"
    );

    let args = [
        "t".to_string(),
        "--in-place".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    export(&args).expect("exports in place");

    let after = std::fs::read_to_string(&path).expect("reads the sidecar back");
    assert!(
        !after.contains("HAND EDITED"),
        "--in-place must write the database's copy over the source file: {after}"
    );
}

/// `--dir` lands the five documents in the given directory and never touches
/// the source sidecar — the guard above only fires when neither flag is given.
#[test]
fn export_with_dir_never_touches_the_source_sidecar() {
    let root = scratch("export-dir-unchanged");
    let path = write_fixture(&root, "ii");
    let db = root.join("library.db");
    let out_dir = root.join("out");

    let library = Library::open(&db).expect("opens a real on-disk library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    import_canonical(&library, &canonical).expect("imports");
    drop(library);

    let before = std::fs::read_to_string(&path).expect("reads the source");

    let args = [
        "t".to_string(),
        "--dir".to_string(),
        out_dir.to_str().unwrap().to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    export(&args).expect("exports");

    assert!(out_dir.join("t").join("taiyaku.json").exists());
    let after = std::fs::read_to_string(&path).expect("reads the source again");
    assert_eq!(before, after, "--dir must not write back over the source");
}

#[test]
fn export_refuses_an_unknown_work_slug() {
    let root = scratch("export-unknown-slug");
    let db = root.join("library.db");
    drop(Library::open(&db).expect("opens"));

    let args = [
        "nope".to_string(),
        "--in-place".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    let err = export(&args).unwrap_err();
    assert!(err.contains("no work `nope`"), "{err}");
}

#[test]
fn export_all_covers_every_work_in_the_library() {
    let root = scratch("export-all");
    let a = write_fixture(&root, "ee");
    let sub = root.join("second");
    std::fs::create_dir_all(&sub).unwrap();
    let b = write_fixture(&sub, "ff");
    let db = root.join("library.db");

    let library = Library::open(&db).expect("opens");
    import_canonical(&library, &canonical_sidecar_path(&a).unwrap()).expect("imports a");
    import_canonical(&library, &canonical_sidecar_path(&b).unwrap()).expect("imports b");
    drop(library);

    // No --dir, so this is exactly the in-place case C2 gates: each work
    // exports beside its own sidecar_path. --in-place says that overwrite is
    // intended here. (Under one shared --dir the two fixtures share the
    // filename `taiyaku.json`; the test below is what pins that case.)
    let args = [
        "--all".to_string(),
        "--in-place".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    export(&args).expect("exports both");

    assert!(a.parent().unwrap().join("taiyaku.notes.json").exists());
    assert!(b.parent().unwrap().join("taiyaku.notes.json").exists());
}

/// **One bad work under `--all` does not strand the works after it.** A work
/// that cannot be exported — a NULL `sidecar_path` under `--in-place`, which
/// `clear_stale_path_claim` can produce — must not leave the works after it
/// unwritten and unnamed.
///
/// `zeta` is chosen so the bad work sorts *first* by `work.id` (it is imported
/// first), so any work after it runs only if the loop carries on past the
/// failure. The assertions are on the payload — the good work's documents on
/// disk, the bad work's slug in the error — rather than on the call merely
/// returning `Err`.
#[test]
fn export_all_writes_what_it_can_and_names_the_work_it_could_not() {
    let root = scratch("export-all-partial");
    let bad_dir = root.join("bad");
    let good_dir = root.join("good");
    std::fs::create_dir_all(&bad_dir).unwrap();
    std::fs::create_dir_all(&good_dir).unwrap();
    let bad = write_fixture_titled(&bad_dir, "Zeta", "z155");
    let good = write_fixture_titled(&good_dir, "Gamma", "g155");
    let db = root.join("library.db");

    let library = Library::open(&db).expect("opens");
    import_canonical(&library, &canonical_sidecar_path(&bad).unwrap()).expect("imports the bad");
    import_canonical(&library, &canonical_sidecar_path(&good).unwrap()).expect("imports the good");
    // The shape `clear_stale_path_claim` leaves behind: a work whose row no
    // longer names any file, so `--in-place` has nowhere to write it.
    {
        let conn = library.conn();
        conn.execute(
            "UPDATE work SET sidecar_path = NULL WHERE slug = 'zeta'",
            [],
        )
        .expect("clearing the path claim");
    }
    drop(library);

    let args = [
        "--all".to_string(),
        "--in-place".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    let err = export(&args).expect_err("a work that could not be exported must exit non-zero");

    assert!(
        err.contains("zeta"),
        "the refusal names the work that failed: {err}"
    );
    assert!(
        good_dir.join("taiyaku.notes.json").is_file(),
        "and the work after it was still written, rather than stranded by the \
         one before it"
    );
    assert!(
        !bad_dir.join("taiyaku.notes.json").exists(),
        "the failing work wrote nothing, since it had nowhere to write"
    );
}

/// **A flat `--dir` must not give every work the same five filenames.** Every
/// work in a real library keeps its sidecar at `<dir>/taiyaku.json`, so each
/// work would silently overwrite the one before it, and `atomic::write` makes
/// each write atomic, so there would not even be a truncated file to notice.
///
/// A per-work subdirectory named for the work's `slug` — unique by schema —
/// is what prevents it, and it keeps the property the round trip needs: the
/// five documents of one work stay siblings of each other, sharing the stem
/// `migrate.rs` finds them by on the way back in.
#[test]
fn export_all_into_one_dir_keeps_every_work_rather_than_overwriting() {
    let root = scratch("export-all-dir-collision");
    let a_dir = root.join("first");
    let b_dir = root.join("second");
    std::fs::create_dir_all(&a_dir).unwrap();
    std::fs::create_dir_all(&b_dir).unwrap();
    let a = write_fixture_titled(&a_dir, "Alpha", "aa55");
    let b = write_fixture_titled(&b_dir, "Beta", "bb55");
    let db = root.join("library.db");
    let out = root.join("backup");

    let library = Library::open(&db).expect("opens");
    import_canonical(&library, &canonical_sidecar_path(&a).unwrap()).expect("imports a");
    import_canonical(&library, &canonical_sidecar_path(&b).unwrap()).expect("imports b");
    drop(library);

    // Neither work has been hand-edited, so neither exports a
    // `taiyaku.library.json` — but the *second* one has a volume, which is
    // what makes the tally below an arithmetic claim rather than a multiple of
    // the work count: two documents from one work and three from the other,
    // which `+=` and `*=` disagree about and two equal works would not.
    {
        let library = Library::open(&db).expect("reopens");
        let conn = library.conn();
        // `volume_hand` too — a *reader's* filing is a hand value, and that is
        // what `librarydoc::of` projects and what makes `export` write a
        // `taiyaku.library.json` at all (O80, migration 011).
        conn.execute(
            "UPDATE work SET volume_hand = 2.0, volume = 2.0 WHERE slug = 'beta'",
            [],
        )
        .expect("the reader files Beta as volume 2");
    }

    let args = [
        "--all".to_string(),
        "--dir".to_string(),
        out.to_str().unwrap().to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    let library = Library::open(&db).expect("reopens");
    let conn = library.conn();
    let targets = all_work_ids(&conn).expect("lists both works");
    let total = export_targets(&conn, &targets, 1, Some(&out)).expect("exports both");
    drop(conn);
    drop(library);
    // The same command through its real entry point, over the same directory,
    // so the argument parsing above the tally is exercised too.
    export(&args).expect("exports both again");

    // Both works are on disk, each in its own subdirectory, each holding the
    // document it was imported from rather than the last work to be written.
    for (slug, title) in [("alpha", "Alpha"), ("beta", "Beta")] {
        let sidecar = out.join(slug).join("taiyaku.json");
        let text = std::fs::read_to_string(&sidecar)
            .unwrap_or_else(|e| panic!("{}: {e}", sidecar.display()));
        let doc: serde_json::Value = serde_json::from_str(&text).expect("json");
        assert_eq!(
            doc["work"]["title"].as_str(),
            Some(title),
            "`{slug}` must hold its own work, not whichever work was exported last"
        );
        // The siblings landed beside it, not one directory up: `migrate.rs`
        // finds them by stem arithmetic on the sidecar's own path.
        assert!(out.join(slug).join("taiyaku.notes.json").is_file());
    }
    assert!(
        !out.join("alpha").join("taiyaku.library.json").exists(),
        "nothing about Alpha has been hand-fixed, so there is nothing to file"
    );
    assert!(
        out.join("beta").join("taiyaku.library.json").is_file(),
        "and Beta's volume is"
    );

    // The count the summary line reports is the count on disk, and it is a sum
    // rather than a product.
    let mut on_disk: Vec<PathBuf> = Vec::new();
    for entry in std::fs::read_dir(&out).expect("reads the backup directory") {
        let dir = entry.expect("entry").path();
        for file in std::fs::read_dir(&dir).expect("reads a work directory") {
            on_disk.push(file.expect("entry").path());
        }
    }
    assert_eq!(
        on_disk.len(),
        5,
        "two documents for Alpha and three for Beta, all five distinct: {on_disk:?}"
    );
    assert_eq!(
        total,
        on_disk.len(),
        "and the figure the command prints is that one, not a product of it"
    );
}

// -- the placeholder-path hazard, tested explicitly --

/// The bridge row exactly as `taiyaku-serve`'s `works::row_id_for_write`
/// mints one. That function is `pub(crate)` to `taiyaku-serve` and
/// unreachable from here, so this replicates its one `INSERT` rather than
/// calling it — same columns, same sentinel `content_key`, same
/// uncanonicalised `sidecar_path`.
fn insert_placeholder_row(library: &Library, slug: &str, sidecar_path: &Path) -> i64 {
    let conn = library.conn();
    conn.execute(
        "INSERT INTO work (content_key, slug, title, reading, hub, sidecar_path)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        rusqlite::params![
            format!("bridge:{slug}"),
            slug,
            "T",
            "rtl",
            "raw",
            sidecar_path.to_string_lossy(),
        ],
    )
    .expect("inserting the placeholder row");
    conn.last_insert_rowid()
}

fn work_count(library: &Library) -> i64 {
    library
        .conn()
        .query_row("SELECT COUNT(*) FROM work", [], |row| row.get(0))
        .expect("counting works")
}

/// The hazard, closed: a placeholder row minted by a serve session (a
/// reading position recorded before anything was imported) is *reused*, not
/// orphaned, when the same file is later imported under a different — but
/// equivalent — spelling. This is the property the whole module exists for.
#[test]
fn importing_the_same_file_under_a_different_spelling_reuses_the_placeholder_row() {
    let root = scratch("hazard-reuse");
    let path = write_fixture(&root, "bb");
    let dotted = root.join(".").join("taiyaku.json");

    let library = Library::open_in_memory().expect("library");
    let placeholder_id = insert_placeholder_row(&library, "bridge-slug", &path);

    // The reader's position: exactly what must not be lost.
    let conn = library.conn();
    taiyaku_library::state::put_progress(
        &conn,
        placeholder_id,
        1,
        &taiyaku_library::Progress {
            edition: "raw".to_string(),
            slot: 7,
        },
    )
    .expect("recording a reading position against the placeholder");
    drop(conn);

    let canonical = canonical_sidecar_path(&dotted).expect("canonicalises");
    let (work_id, _outcomes, _migration) = import_canonical(&library, &canonical).expect("imports");

    assert_eq!(
        work_id, placeholder_id,
        "the same real file must reconcile onto the placeholder's row, not mint a second one"
    );
    assert_eq!(work_count(&library), 1, "no second work was minted");

    let recovered = taiyaku_library::state::progress(&library.conn(), work_id, 1)
        .expect("reading progress back")
        .into_iter()
        .next()
        .expect("the reading position survived the import");
    assert_eq!(
        recovered.slot, 7,
        "the reader's position is exactly what was recorded, not reset by the merge"
    );
}

/// The discriminating half: without this module's canonicalisation, the
/// identical scenario orphans the placeholder — a second work is minted and
/// the reading position recorded above becomes unreachable through it (its
/// row is still there, but nothing an ordinary caller does ever looks at it
/// again). Calls `taiyaku_library::import::sidecar` directly, bypassing
/// `canonical_sidecar_path`, to show the defect this module's decision
/// closes is real rather than hypothetical.
#[test]
fn without_canonicalisation_the_same_scenario_would_orphan_the_placeholder() {
    let root = scratch("hazard-without-fix");
    let path = write_fixture(&root, "cc");
    let dotted = root.join(".").join("taiyaku.json");
    assert_ne!(
        path.to_string_lossy(),
        dotted.to_string_lossy(),
        "the two spellings must actually differ as strings"
    );

    let library = Library::open_in_memory().expect("library");
    let placeholder_id = insert_placeholder_row(&library, "bridge-slug-2", &path);

    let text = std::fs::read_to_string(&dotted).unwrap();
    let doc = Sidecar::from_json(&text).expect("parses");
    let conn = library.conn();
    let work_id =
        taiyaku_library::import::sidecar(&conn, &doc, &dotted).expect("imports (uncanonicalised)");
    drop(conn);

    assert_ne!(
        work_id, placeholder_id,
        "a differently-spelled but identical path misses the placeholder by string comparison \
         and mints a second row — the defect canonicalisation exists to prevent"
    );
    assert_eq!(
        work_count(&library),
        2,
        "both the placeholder and the freshly-imported row now exist, and the reading \
         position recorded against the first is unreachable through the second"
    );
}

// -- sibling migration on first import -------------------------------------
//
// These tests go through `import_canonical` itself — the wiring, not just
// `taiyaku_library::migrate::work`'s own unit tests
// (`taiyaku-library/src/migrate/tests.rs`) — because what they guard is that
// `import_canonical` calls `migrate::work` at all.

fn notes_fixture() -> &'static str {
    r#"{"work":"t","notes":[
        {"id":"01H1","edition":"raw","slot":0,"body":"a note","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}
    ]}"#
}

fn truth_fixture() -> &'static str {
    // Page 0 examined and found empty, page 1 carrying a box — the
    // distinction `truth_page` exists for (schema/001_initial.sql).
    r#"{"taiyaku_truth":1,"editions":{"raw":{"members":[],"pages":{
        "0":[],
        "1":[{"x":0.1,"y":0.2,"w":0.3,"h":0.05,"axis":"v","kind":"dialogue","ignore":false,"text":null}]
    }}}}"#
}

fn library_fixture() -> &'static str {
    r#"{"taiyaku_library":1,"updated":"2026-08-14T11:00:00Z","volume":3.0,"tags":["seinen"]}"#
}

#[test]
fn importing_a_work_with_all_four_siblings_present_migrates_every_one() {
    let root = scratch("siblings-all-four");
    let path = write_fixture(&root, "aa11");
    write_sibling(&root, "progress.json", r#"{"edition":"raw","slot":7}"#);
    write_sibling(&root, "notes.json", notes_fixture());
    write_sibling(&root, "truth.json", truth_fixture());
    write_sibling(&root, "library.json", library_fixture());

    let library = Library::open_in_memory().expect("library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (work_id, _outcomes, migration) = import_canonical(&library, &canonical).expect("imports");

    // The report says so, in the fixed-field style the printed summary uses.
    let summary = migration_summary(&migration);
    assert!(summary.contains("progress=migrated"), "{summary}");
    assert!(summary.contains("notes=migrated:1"), "{summary}");
    assert!(summary.contains("truth=migrated:2p/1b"), "{summary}");
    assert!(summary.contains("library=migrated"), "{summary}");

    // And the rows actually hold it.
    let conn = library.conn();
    let progress = taiyaku_library::state::progress(&conn, work_id, 1)
        .expect("reads")
        .into_iter()
        .next()
        .expect("migrated");
    assert_eq!(progress.slot, 7);

    let notes = taiyaku_library::state::notes(&conn, work_id, 1).expect("reads");
    assert_eq!(notes.notes.len(), 1);
    assert_eq!(notes.notes[0].id, "01H1");
    assert_eq!(notes.notes[0].body, "a note");

    let truth = taiyaku_library::state::truth(&conn, work_id)
        .expect("reads")
        .expect("migrated");
    let edition = truth.editions.get("raw").expect("edition present");
    assert!(
        edition.pages.contains_key(&0),
        "the examined-and-empty page must survive as present, not absent"
    );
    assert_eq!(edition.pages.get(&0), Some(&Vec::new()));
    assert_eq!(edition.pages.get(&1).map(Vec::len), Some(1));

    let meta = taiyaku_library::librarydoc::of(&conn, work_id).expect("reads");
    assert_eq!(meta.volume, Some(3.0));
    assert_eq!(meta.tags, vec!["seinen".to_string()]);
}

#[test]
fn a_second_import_does_not_overwrite_state_changed_since_the_first() {
    let root = scratch("siblings-second-import-kept");
    let path = write_fixture(&root, "bb22");
    write_sibling(&root, "progress.json", r#"{"edition":"raw","slot":7}"#);
    write_sibling(&root, "notes.json", notes_fixture());
    write_sibling(&root, "truth.json", truth_fixture());
    write_sibling(&root, "library.json", library_fixture());

    let library = Library::open_in_memory().expect("library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (work_id, _outcomes, first) = import_canonical(&library, &canonical).expect("first import");
    assert!(
        !migration_summary(&first).is_empty(),
        "the first import must actually have migrated something, or this test proves nothing"
    );

    // The reader — and a hand edit — move on before the library is reopened.
    {
        let conn = library.conn();
        taiyaku_library::state::put_progress(
            &conn,
            work_id,
            1,
            &taiyaku_library::Progress {
                edition: "raw".to_string(),
                slot: 99,
            },
        )
        .expect("live progress");
        taiyaku_library::state::put_notes(
            &conn,
            work_id,
            1,
            &taiyaku_library::Notes {
                taiyaku_notes: taiyaku_library::NOTES_VERSION,
                work: "t".to_string(),
                notes: vec![taiyaku_library::Note {
                    text: None,
                    id: "live".to_string(),
                    edition: "raw".to_string(),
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
        .expect("live notes");
    }

    let (_work_id, _outcomes, second) =
        import_canonical(&library, &canonical).expect("second import");
    let summary = migration_summary(&second);
    assert!(summary.contains("progress=kept"), "{summary}");
    assert!(summary.contains("notes=kept"), "{summary}");
    assert!(summary.contains("truth=kept"), "{summary}");
    assert!(summary.contains("library=kept"), "{summary}");

    let conn = library.conn();
    let progress = taiyaku_library::state::progress(&conn, work_id, 1)
        .expect("reads")
        .into_iter()
        .next()
        .expect("still there");
    assert_eq!(progress.slot, 99, "the file must not have won");

    let notes = taiyaku_library::state::notes(&conn, work_id, 1).expect("reads");
    assert_eq!(notes.notes.len(), 1);
    assert_eq!(notes.notes[0].id, "live", "the file must not have won");
}

/// **A deletion survives every restart, through the wiring `serve` actually
/// uses.** `taiyaku serve <sidecar>...` calls `import_canonical` for every
/// path on every start, so a migration that decided "already migrated?" by
/// asking whether the database currently holds anything would undo a reader's
/// deletion at every restart: delete your last note and clear your labelling,
/// and both would come back.
#[test]
fn a_deletion_made_since_the_first_import_survives_every_restart() {
    let root = scratch("siblings-deletion-sticks");
    let path = write_fixture(&root, "ee55");
    write_sibling(&root, "notes.json", notes_fixture());
    write_sibling(&root, "truth.json", truth_fixture());

    let library = Library::open_in_memory().expect("library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (work_id, _outcomes, first) = import_canonical(&library, &canonical).expect("first import");
    let summary = migration_summary(&first);
    assert!(summary.contains("notes=migrated:1"), "{summary}");
    assert!(summary.contains("truth=migrated:2p/1b"), "{summary}");

    // The reader deletes their last note and clears every labelled page —
    // `PUT /notes` and `PUT /truth` with empty documents.
    {
        let conn = library.conn();
        taiyaku_library::state::put_notes(
            &conn,
            work_id,
            1,
            &taiyaku_library::Notes {
                taiyaku_notes: taiyaku_library::NOTES_VERSION,
                work: "t".to_string(),
                notes: Vec::new(),
            },
        )
        .expect("deletes the last note");
        taiyaku_library::state::put_truth(&conn, work_id, &taiyaku_core::TruthDoc::new())
            .expect("clears the labelling");
    }

    // Two more starts: once is not evidence that it stays away.
    for start in 1..=2 {
        import_canonical(&library, &canonical).expect("a later start");
        let conn = library.conn();
        assert!(
            taiyaku_library::state::notes(&conn, work_id, 1)
                .expect("reads")
                .notes
                .is_empty(),
            "start {start}: the deleted note came back"
        );
        assert!(
            taiyaku_library::state::truth(&conn, work_id)
                .expect("reads")
                .is_none(),
            "start {start}: the cleared labelling came back"
        );
    }
}

#[test]
fn a_malformed_sibling_is_reported_and_skipped_and_the_sidecar_still_imports() {
    let root = scratch("siblings-malformed");
    let path = write_fixture(&root, "cc33");
    write_sibling(&root, "notes.json", "{ this is not valid json");
    write_sibling(&root, "progress.json", r#"{"edition":"raw","slot":7}"#);

    let library = Library::open_in_memory().expect("library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (work_id, _outcomes, migration) =
        import_canonical(&library, &canonical).expect("the import itself must still succeed");

    match &migration.notes {
        Some(taiyaku_library::migrate::NotesOutcome::Malformed(msg)) => assert!(!msg.is_empty()),
        other => panic!("expected notes to be reported malformed, got {other:?}"),
    }
    let summary = migration_summary(&migration);
    assert!(summary.contains("notes=malformed"), "{summary}");
    // The good sibling beside the bad one still migrated — one bad file does
    // not block the rest of this work's own migration, let alone the library.
    assert!(summary.contains("progress=migrated"), "{summary}");

    assert_eq!(work_count(&library), 1, "the sidecar itself still imported");
    let conn = library.conn();
    assert!(
        taiyaku_library::state::notes(&conn, work_id, 1)
            .expect("reads")
            .notes
            .is_empty(),
        "nothing was written from the unreadable notes file"
    );
}

/// The `=malformed` token in the summary line names the document and stops
/// there — no colon, no byte offset, no sentence — deliberately, because a
/// fixed-field line is no place for one. This is the sentence.
///
/// It is what makes the recovery path a recovery: a malformed
/// `taiyaku.truth.json` is left on disk *so that* fixing it and importing again
/// works, and this message gives the reason it was not read.
///
/// All four documents malformed at once, because the order is part of the
/// claim — a reader scanning four lines should meet them in the order
/// `migrate::work` considered them.
#[test]
fn every_malformed_sibling_gets_a_sentence_naming_the_file_and_the_reason() {
    let root = scratch("siblings-malformed-sentences");
    let path = write_fixture(&root, "ee55");
    write_sibling(&root, "progress.json", "{ not a progress document");
    write_sibling(&root, "notes.json", "{ not a notes document");
    write_sibling(&root, "truth.json", "{ not a truth document");
    write_sibling(&root, "library.json", "{ not a library document");

    let library = Library::open_in_memory().expect("library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (_work_id, _outcomes, migration) =
        import_canonical(&library, &canonical).expect("the import itself must still succeed");

    let lines = malformed_sibling_warnings(&canonical, &migration);
    let kinds: Vec<&str> = lines
        .iter()
        .map(|l| {
            l.split(" not migrated: ")
                .next()
                .and_then(|head| head.rsplit(": ").next())
                .expect("every line names which document it is about")
        })
        .collect();
    assert_eq!(
        kinds,
        vec!["progress", "notes", "truth", "library metadata"],
        "one line per unreadable document, in the order they were considered: {lines:?}"
    );
    for line in &lines {
        assert!(
            line.starts_with("taiyaku: "),
            "the message names the tool, the way every other stderr line does: {line}"
        );
        assert!(
            line.contains(&canonical.display().to_string()),
            "and the sidecar whose siblings these are: {line}"
        );
        assert!(
            line.contains("expected value") || line.contains("key must be a string"),
            "and carries serde's own reason through, which is the part a reader \
             acts on: {line}"
        );
    }
}

/// The other half: nothing malformed, nothing said. A reader importing a
/// perfectly good work must not be handed four lines about it.
#[test]
fn a_work_whose_siblings_all_read_cleanly_produces_no_warning_at_all() {
    let root = scratch("siblings-no-warnings");
    let path = write_fixture(&root, "ff66");
    write_sibling(&root, "progress.json", r#"{"edition":"raw","slot":7}"#);
    write_sibling(&root, "notes.json", notes_fixture());

    let library = Library::open_in_memory().expect("library");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (_work_id, _outcomes, migration) = import_canonical(&library, &canonical).expect("imports");

    assert!(
        migration_summary(&migration).contains("progress=migrated"),
        "the fixture must really have siblings, or this test proves nothing"
    );
    assert!(
        malformed_sibling_warnings(&canonical, &migration).is_empty(),
        "a good import says nothing on stderr about its siblings"
    );
}

#[test]
fn round_trip_export_wipe_the_database_and_reimport_recovers_the_same_state() {
    let root = scratch("siblings-round-trip");
    // Both editions the positions below name: times order positions only among
    // the editions their work has.
    let path = root.join("taiyaku.json");
    std::fs::write(
        &path,
        r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
            "editions":{
              "raw":{"label":"R","members":[
                {"path":"raw/v01.cbz","sha256":"dd44","pages":300}]},
              "en-alt":{"label":"E","members":[
                {"path":"en/v01.cbz","sha256":"ee55","pages":300}]}},
            "hub":"raw","alignments":[]}"#,
    )
    .expect("the sidecar");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");

    // A library with real reader activity against it — no sibling files
    // involved yet, all of it recorded live, the way a running server would.
    let first_db = root.join("first.db");
    let library_a = Library::open(&first_db).expect("opens");
    let (work_id_a, _outcomes, _migration) =
        import_canonical(&library_a, &canonical).expect("imports");
    {
        let conn = library_a.conn();
        // **Two positions in different editions, at different times.** One
        // renders right and wrong identically: `state::progress` orders the
        // editions the work has by `updated DESC, edition ASC` and
        // `web/src/api.ts`'s `getProgress` resumes into the head, so a round
        // trip that restamped every reimported row with `datetime('now')` ties
        // them and the alphabet decides — this reader, 190 slots into `raw`,
        // comes back into `en-alt` at slot 2.
        taiyaku_library::state::put_progress(
            &conn,
            work_id_a,
            1,
            &taiyaku_library::Progress {
                edition: "en-alt".to_string(),
                slot: 2,
            },
        )
        .expect("the position they left off in weeks ago");
        taiyaku_library::state::put_progress(
            &conn,
            work_id_a,
            1,
            &taiyaku_library::Progress {
                edition: "raw".to_string(),
                slot: 190,
            },
        )
        .expect("the position they are actually in");
        // Both were written in the same second, which no real library's are.
        // Backdating one is what gives the pair an order to survive.
        conn.execute(
            "UPDATE progress SET updated = '2026-08-01 09:00:00'
              WHERE work_id = ?1 AND edition = 'en-alt'",
            [work_id_a],
        )
        .expect("backdating the older reading");
        taiyaku_library::state::put_notes(
            &conn,
            work_id_a,
            1,
            &taiyaku_library::Notes {
                taiyaku_notes: taiyaku_library::NOTES_VERSION,
                work: "t".to_string(),
                notes: vec![taiyaku_library::Note {
                    text: None,
                    id: "01H9".to_string(),
                    edition: "raw".to_string(),
                    slot: 2,
                    region: None,
                    color: None,
                    body: "round trip me".to_string(),
                    created: "2026-08-14T10:00:00Z".to_string(),
                    updated: "2026-08-14T10:00:00Z".to_string(),
                    stale: false,
                    at: None,
                }],
            },
        )
        .expect("notes");
        let truth = taiyaku_core::TruthDoc::from_json(truth_fixture()).expect("parses");
        taiyaku_library::state::put_truth(&conn, work_id_a, &truth).expect("truth");
        let meta =
            taiyaku_library::librarydoc::LibraryDoc::from_json(library_fixture()).expect("parses");
        taiyaku_library::librarydoc::apply(&conn, work_id_a, &meta).expect("library metadata");
    }

    // Export: the five documents land beside the sidecar.
    {
        let conn = library_a.conn();
        taiyaku_library::export::work(&conn, work_id_a, THE_READER, None).expect("exports");
    }
    drop(library_a);
    std::fs::remove_file(&first_db).expect("wiping the database");

    // A brand-new, empty library — nothing recorded against this work at
    // all — re-imports the same canonical sidecar path.
    let second_db = root.join("second.db");
    let library_b = Library::open(&second_db).expect("opens fresh");
    let (work_id_b, _outcomes, migration) =
        import_canonical(&library_b, &canonical).expect("reimports");
    assert!(
        !migration_summary(&migration).is_empty(),
        "the exported siblings must actually have been read back, or this test proves nothing"
    );

    let conn = library_b.conn();
    let positions = taiyaku_library::state::progress(&conn, work_id_b, 1).expect("reads");
    assert_eq!(
        positions
            .iter()
            .map(|p| (p.edition.as_str(), p.slot))
            .collect::<Vec<_>>(),
        vec![("raw", 190), ("en-alt", 2)],
        "both reading positions round-tripped, newest first — the order \
         `getProgress` resumes into"
    );
    assert_eq!(
        positions[1].updated, "2026-08-01 09:00:00",
        "and each position's own recorded time came back with it, which is \
         what orders two editions the work has"
    );

    let notes = taiyaku_library::state::notes(&conn, work_id_b, 1).expect("reads");
    assert_eq!(notes.notes.len(), 1);
    assert_eq!(notes.notes[0].body, "round trip me");

    let truth = taiyaku_library::state::truth(&conn, work_id_b)
        .expect("reads")
        .expect("recovered");
    let edition = truth.editions.get("raw").expect("edition present");
    assert_eq!(
        edition.pages.get(&0),
        Some(&Vec::new()),
        "the examined-and-empty page round-tripped as present and empty, not absent"
    );
    assert_eq!(edition.pages.get(&1).map(Vec::len), Some(1));

    let meta = taiyaku_library::librarydoc::of(&conn, work_id_b).expect("reads");
    assert_eq!(meta.volume, Some(3.0), "the volume round-tripped");
    assert_eq!(meta.tags, vec!["seinen".to_string()]);
}

/// **A reimport that changes the archives leaves the labels' provenance as it
/// was.** Labels are drawn against archive `aaaaaaaa` and recorded in
/// `taiyaku.truth.json`; the archive is then replaced (same path, different
/// bytes) and the work reimported; the export must still say `aaaaaaaa`.
/// `state::truth`'s own doc comment says why `members` is stored rather than
/// projected from the archives in hand now.
///
/// Two things ride on the exported `members` list being true: `taiyaku
/// score`'s refusal to score labels against archives that have since changed,
/// and the Labeller's own view of the same document through
/// `GET /api/works/{w}/truth`.
#[test]
fn a_reimport_that_changes_the_archives_does_not_rewrite_what_the_labels_were_drawn_against() {
    let root = scratch("truth-provenance-survives-reimport");
    let path = write_fixture(&root, "aaaaaaaa");
    write_sibling(
        &root,
        "truth.json",
        r#"{"taiyaku_truth":1,"editions":{"raw":{
             "members":[{"sha256":"aaaaaaaa"}],
             "pages":{"2":[{"x":0.1,"y":0.2,"w":0.3,"h":0.05,"axis":"v",
                            "kind":"dialogue","ignore":false,
                            "text":"hand-labelled against archive AAAA"}]}}}}"#,
    );
    let db = root.join("library.db");
    let out = root.join("out");

    let library = Library::open(&db).expect("opens");
    let canonical = canonical_sidecar_path(&path).expect("canonicalises");
    let (_work_id, _outcomes, migration) = import_canonical(&library, &canonical).expect("imports");
    assert!(
        migration_summary(&migration).contains("truth=migrated"),
        "the labels must actually have been migrated, or this test proves nothing"
    );

    // The archive is replaced under the same path: the sidecar now declares a
    // different digest for the same member, and the work is reimported.
    std::fs::write(&path, sidecar_json("bbbbbbbb")).expect("rewrites the sidecar");
    import_canonical(&library, &canonical).expect("reimports");
    assert_eq!(
        work_count(&library),
        1,
        "the reimport reconciled onto the same work, or the scenario is not the one under test"
    );
    drop(library);

    let args = [
        "t".to_string(),
        "--dir".to_string(),
        out.to_str().unwrap().to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    export(&args).expect("exports");

    let text = std::fs::read_to_string(out.join("t").join("taiyaku.truth.json"))
        .expect("reads the exported truth document");
    let doc: serde_json::Value = serde_json::from_str(&text).expect("json");
    assert_eq!(
        doc["editions"]["raw"]["members"][0]["sha256"].as_str(),
        Some("aaaaaaaa"),
        "the exported document must say which archives the boxes were drawn \
         against, not which archives happen to be on disk now: {text}"
    );
}

// -- scan_summary / derive_summary: pure, so every branch is testable -----

fn scan_report(added: usize, updated: usize, gone: usize) -> taiyaku_library::scan::ScanReport {
    taiyaku_library::scan::ScanReport {
        root: PathBuf::from("/library"),
        dirs: 0,
        files: 0,
        added,
        updated,
        gone,
        refused: None,
        unreadable_dirs: Vec::new(),
        excluded_dirs: Vec::new(),
        excluded_files: 0,
        bad_exclude_patterns: Vec::new(),
        forgotten_by_exclusion: 0,
        taken_over: 0,
    }
}

#[test]
fn scan_summary_reports_added_updated_and_gone() {
    assert_eq!(
        scan_summary(&scan_report(3, 1, 2)),
        "  3 added, 1 updated, 2 gone"
    );
}

/// I4: a directory `read_dir` refused is skipped rather than aborting the
/// whole root, and this is the line that tells a person it happened — the
/// same "a counter nobody prints is a defect wearing a passing test" rule
/// `derive_summary`'s own suppressed/rekeyed tests pin.
#[test]
fn scan_summary_names_unreadable_directories_when_present() {
    let mut report = scan_report(3, 1, 2);
    report.unreadable_dirs = vec!["/library/lost+found".to_string()];
    let line = scan_summary(&report);
    assert!(line.contains("1 paths it could not read"), "{line}");
    assert!(line.contains("/library/lost+found"), "{line}");
}

/// Spec §4: rows a nested directory's scan took from the directory around
/// it are named, and never folded into `gone`.
#[test]
fn scan_summary_names_rows_taken_over_when_present() {
    let mut report = scan_report(3, 1, 0);
    report.taken_over = 4;
    let line = scan_summary(&report);
    assert_eq!(
        line,
        "  3 added, 1 updated, 0 gone; 4 taken over from the directory around it"
    );
}

#[test]
fn scan_summary_omits_rows_taken_over_when_none() {
    let line = scan_summary(&scan_report(3, 1, 2));
    assert!(!line.contains("taken over"), "{line}");
}

#[test]
fn scan_summary_omits_unreadable_directories_when_none() {
    let line = scan_summary(&scan_report(3, 1, 2));
    assert!(!line.contains("unreadable"), "{line}");
}

/// O92: a directory `exclude_globs` named is never `read_dir`'d, and this
/// is the line that says so.
#[test]
fn scan_summary_names_excluded_directories_when_present() {
    let mut report = scan_report(3, 1, 2);
    report.excluded_dirs = vec!["/library/extras".to_string()];
    let line = scan_summary(&report);
    assert!(line.contains("1 directories excluded"), "{line}");
    assert!(line.contains("/library/extras"), "{line}");
}

#[test]
fn scan_summary_omits_excluded_directories_when_none() {
    let line = scan_summary(&scan_report(3, 1, 2));
    assert!(!line.contains("excluded"), "{line}");
}

/// O92: `excluded_files` is named when present.
#[test]
fn scan_summary_names_excluded_files_when_present() {
    let mut report = scan_report(3, 1, 2);
    report.excluded_files = 5;
    let line = scan_summary(&report);
    assert!(line.contains("5 files excluded"), "{line}");
}

#[test]
fn scan_summary_omits_excluded_files_when_none() {
    let line = scan_summary(&scan_report(3, 1, 2));
    assert!(!line.contains("files excluded"), "{line}");
}

/// O92: what of `exclude_globs` will not compile is dropped rather than
/// failing the scan, and this is the line that says so.
#[test]
fn scan_summary_names_bad_exclude_patterns_when_present() {
    let mut report = scan_report(3, 1, 2);
    report.bad_exclude_patterns = vec!["a[".to_string()];
    let line = scan_summary(&report);
    assert!(line.contains("1 unusable exclude pattern(s)"), "{line}");
    assert!(line.contains("a["), "{line}");
}

#[test]
fn scan_summary_omits_bad_exclude_patterns_when_none() {
    let line = scan_summary(&scan_report(3, 1, 2));
    assert!(!line.contains("unusable"), "{line}");
}

/// O92: `forgotten_by_exclusion` is named when present.
#[test]
fn scan_summary_names_forgotten_by_exclusion_when_present() {
    let mut report = scan_report(3, 1, 2);
    report.forgotten_by_exclusion = 4;
    let line = scan_summary(&report);
    assert!(
        line.contains("4 entries forgotten because a pattern now covers them"),
        "{line}"
    );
}

#[test]
fn scan_summary_omits_forgotten_by_exclusion_when_none() {
    let line = scan_summary(&scan_report(3, 1, 2));
    assert!(!line.contains("forgotten"), "{line}");
}

fn derive_report() -> taiyaku_library::derive::DeriveReport {
    taiyaku_library::derive::DeriveReport::default()
}

/// **Four distinct numbers, deliberately.** Every count here differs from
/// every other, so a count printed in another's position changes the line:
/// each position is pinned by the number in it rather than by luck.
#[test]
fn derive_summary_names_the_four_headline_counts_and_the_proposal_count() {
    let mut report = derive_report();
    report.series = 2;
    report.works = 5;
    report.editions = 6;
    report.members = 9;
    assert_eq!(
        derive_summary(&report, 3),
        "derived 2 series, 5 works, 6 editions, 9 members; 3 proposal(s) raised"
    );
}

/// `suppressed` and `rekeyed` are counters nobody would ever see if they stayed
/// silent when zero — a silent drop is indistinguishable from an empty
/// library, and a silent re-key is indistinguishable from growth. Both must
/// print here, or those counters never reach a person.
#[test]
fn derive_summary_prints_suppressed_and_rekeyed_when_nonzero() {
    let mut report = derive_report();
    report.suppressed = 4;
    report.rekeyed = 2;
    let line = derive_summary(&report, 0);
    assert!(line.contains("4 suppressed"), "{line}");
    assert!(line.contains("2 rekeyed"), "{line}");
}

#[test]
fn derive_summary_omits_suppressed_and_rekeyed_when_zero() {
    let line = derive_summary(&derive_report(), 0);
    assert!(!line.contains("suppressed"), "{line}");
    assert!(!line.contains("rekeyed"), "{line}");
}

/// The same rule, for `kept_editions` and `merged`. An edition a scan stopped
/// naming is left standing rather than deleted, and an orphan nobody is told
/// about is what leaving it standing would otherwise trade the deletion for;
/// two entries joining one edition are one page sequence, which is right for a
/// volume's chapters and wrong for anything else, and derivation cannot
/// always tell which it has.
#[test]
fn derive_summary_prints_kept_editions_and_merged_when_nonzero_and_omits_them_when_zero() {
    let mut report = derive_report();
    report.kept_editions = 3;
    report.merged = 2;
    let line = derive_summary(&report, 0);
    assert!(line.contains("3 editions kept"), "{line}");
    assert!(line.contains("2 merged"), "{line}");
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("kept"), "{quiet}");
    assert!(!quiet.contains("merged"), "{quiet}");
}

/// The same rule for what copies leave behind, each worded as the scan
/// report draws it. Five distinct numbers, so no two clauses can swap unseen.
#[test]
fn derive_summary_prints_the_copies_counts_when_nonzero_and_omits_them_when_zero() {
    let mut report = derive_report();
    report.spares = 2;
    report.retired_editions = 3;
    report.unretired_editions = 4;
    report.dropped_page_flags = 5;
    report.dropped_alignments = 6;
    let line = derive_summary(&report, 0);
    for clause in [
        "2 spare copies",
        "3 editions retired (each file a spare, shown elsewhere or gone)",
        "4 editions left standing though they hold a spare",
        "5 page flags dropped with the copy they marked",
        "6 alignments dropped where no pair matches the copies shown",
    ] {
        assert!(line.contains(clause), "{clause}: {line}");
    }
    let quiet = derive_summary(&derive_report(), 0);
    for word in ["spare", "retired", "flags", "alignments"] {
        assert!(!quiet.contains(word), "{word}: {quiet}");
    }
}

/// The same rule once more, for `unrecognised_kinds`. A rule naming an edition
/// kind the column's closed set does not hold decides nothing, and without this
/// line it decides nothing *silently* — indistinguishable, from every side,
/// from a rule that named no kind at all.
#[test]
fn derive_summary_prints_unrecognised_kinds_when_nonzero_and_omits_them_when_zero() {
    let mut report = derive_report();
    report.unrecognised_kinds = 5;
    let line = derive_summary(&report, 0);
    assert!(line.contains("5 unrecognised edition kinds"), "{line}");
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("unrecognised"), "{quiet}");
}

/// The same rule for the missing works (O48): a mark hides a work from every
/// listing, so a partial mount that hides hundreds says so here or nowhere.
/// Two distinct numbers, so the two clauses cannot swap unseen.
#[test]
fn derive_summary_prints_the_missing_counts_when_nonzero_and_omits_them_when_zero() {
    let mut report = derive_report();
    report.marked_missing = 7;
    report.found_again = 4;
    let line = derive_summary(&report, 0);
    assert!(line.contains(", 7 work(s) marked missing"), "{line}");
    assert!(line.contains(", 4 missing work(s) found again"), "{line}");
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("marked missing"), "{quiet}");
    assert!(!quiet.contains("found again"), "{quiet}");
}

/// The same rule once more, for the fold's counters — and the one place it
/// matters most, `emptied_works` being the only derive outcome that deletes a
/// `work` row.
///
/// **Nine distinct numbers, deliberately**, for the reason
/// `derive_summary_names_the_four_headline_counts_and_the_proposal_count`
/// gives: eight counts travel inside one parenthesis here, and a fixture that
/// repeated a value would let two of them swap places and print the
/// identical line.
///
/// **`uncarried_alignments` last — O76.** An alignment the fold left behind is
/// not a row its delete discarded, and a person who corrected one needs the
/// number on its own; 89 is in no other field.
///
/// **`dropped_notes` beside `moved_notes`, and not inside it — O78.** A note
/// copy the fold dropped because the target already held it identically is
/// not a note moved, and a reader counting their notes afterwards finds one
/// fewer than a sum would promise.
#[test]
fn derive_summary_says_what_a_fold_moved_and_what_its_delete_took() {
    let mut report = derive_report();
    report.emptied_works = 2;
    report.moved_positions = 3;
    report.moved_notes = 5;
    report.moved_truth_pages = 8;
    report.lost_positions = 13;
    report.moved_truth_collisions = 21;
    report.discarded_rows = 34;
    report.dropped_notes = 55;
    report.uncarried_alignments = 89;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(
            "2 work(s) folded away (3 position(s) written, 13 position(s) lost, \
             5 note(s) and 8 truth page(s) moved, 55 identical note(s) dropped, \
             21 truth page(s) already held, 34 row(s) discarded, \
             89 alignment(s) not carried)"
        ),
        "{line}"
    );
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("folded"), "{quiet}");
    assert!(!quiet.contains("discarded"), "{quiet}");
    assert!(!quiet.contains("lost"), "{quiet}");
    assert!(!quiet.contains("dropped"), "{quiet}");
}

/// Rows left where they were are counted on each derive that finds them, so
/// the clause prints on each, and only where there are any.
#[test]
fn derive_summary_names_rows_left_waiting_only_where_there_are_any() {
    let mut report = derive_report();
    report.waiting_rows = 3;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(", 3 position(s) and note(s) left waiting where they were"),
        "{line}"
    );
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("waiting"), "{quiet}");
}

/// A volume read through is marked once, so the clause prints where a derive
/// marked any, and only there.
#[test]
fn derive_summary_names_volumes_read_through_only_where_there_are_any() {
    let mut report = derive_report();
    report.read_through = 3;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(", 3 volume(s) counted as read, their chapters read past"),
        "{line}"
    );
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("counted as read"), "{quiet}");
}

/// A row that followed its page to another edition is counted as moved with no
/// fold or edition move, so the counts print on their own where neither
/// happened, each where it is the only one, and only inside the fold's clause,
/// not twice, where one did.
#[test]
fn derive_summary_names_rows_that_followed_their_page_without_a_fold() {
    for (positions, notes) in [(3, 5), (3, 0), (0, 5)] {
        let mut report = derive_report();
        report.moved_positions = positions;
        report.moved_notes = notes;
        let line = derive_summary(&report, 0);
        assert!(
            line.contains(&format!(
                ", {positions} position(s) and {notes} note(s) followed their page to \
                 another edition"
            )),
            "{line}"
        );
        assert!(!line.contains("folded"), "{line}");
        assert!(!line.contains("moved to the work"), "{line}");
    }
    let mut folded = derive_report();
    folded.emptied_works = 2;
    folded.moved_positions = 3;
    let line = derive_summary(&folded, 0);
    assert!(
        line.contains("2 work(s) folded away (3 position(s) written,"),
        "{line}"
    );
    assert!(!line.contains("followed their page"), "{line}");
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("followed their page"), "{quiet}");
}

/// A superseded work the fold could not map is left standing and duplicated,
/// and a series holding no work is left standing and invisible. Both are
/// silent outcomes by construction — nothing on screen changes — so this line
/// is the only place either is ever mentioned.
///
/// **The reasons print with the count**, because a count alone tells a person
/// that something was refused and not which work to go and look at — the
/// whole of `DeriveReport::unfoldable`'s reason for existing, and
/// `scan_summary`'s treatment of `unreadable_dirs` above.
///
/// **The second clause is present tense, and that is the assertion.**
/// `6 series left empty` would state, on a library that has never folded
/// anything — a first scan of a chapter-directory tree, an ordinary shape in
/// this project's corpus — that a fold emptied a series. The count is a census
/// of the whole library rather than of this run, so the words have to be too.
#[test]
fn derive_summary_names_a_work_left_standing_and_a_series_holding_no_work() {
    let mut report = derive_report();
    report.unfolded_works = 4;
    report.unfoldable = vec![
        "work 12 holds edition(s) `raw` with no digest-identical edition on work 7".to_string(),
        "work 19 carries 3 reader row(s) on edition key(s) `colour` that it does not hold"
            .to_string(),
    ];
    report.series_holding_no_work = 6;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains("4 superseded work(s) left standing"),
        "{line}"
    );
    assert!(line.contains("work 12"), "the reasons travel too: {line}");
    assert!(
        line.contains("work 19"),
        "all of them, not just the first: {line}"
    );
    assert!(line.contains("6 series holding no work"), "{line}");
    assert!(
        !line.contains("left empty"),
        "nothing was emptied by this derive, and the past tense claimed it \
         was: {line}"
    );
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("left standing"), "{quiet}");
    assert!(!quiet.contains("holding no work"), "{quiet}");
}

/// Editions a join or a Split left behind, moved with what they carried, on a
/// derive that folded no work: the counts print beside the moves and are not
/// called a fold's. Eight distinct numbers, for the fold test's reason.
#[test]
fn derive_summary_says_what_a_move_carried_when_no_work_was_folded() {
    let mut report = derive_report();
    report.moved_editions = 2;
    report.moved_positions = 3;
    report.moved_notes = 5;
    report.moved_truth_pages = 8;
    report.lost_positions = 13;
    report.moved_truth_collisions = 21;
    report.discarded_rows = 34;
    report.dropped_notes = 55;
    report.uncarried_alignments = 89;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(
            "2 edition(s) moved to the work holding their file (3 position(s) written, \
             13 position(s) lost, 5 note(s) and 8 truth page(s) moved, \
             55 identical note(s) dropped, 21 truth page(s) already held, \
             34 row(s) discarded, 89 alignment(s) not carried)"
        ),
        "{line}"
    );
    assert!(!line.contains("folded"), "{line}");
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("moved to the work"), "{quiet}");
}

/// Works folded away and editions moved on one derive: one clause names both,
/// as their counts are summed.
#[test]
fn derive_summary_names_folds_and_moves_together() {
    let mut report = derive_report();
    report.emptied_works = 2;
    report.moved_editions = 1;
    report.moved_positions = 3;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(
            "2 work(s) folded away and 1 edition(s) moved to the work holding their file \
             (3 position(s) written,"
        ),
        "{line}"
    );
}

/// A refused move, on a derive that left no superseded work standing: the
/// count and the reason print, and nothing calls it a superseded work.
#[test]
fn derive_summary_names_a_refused_move_and_why() {
    let mut report = derive_report();
    report.unmoved_editions = 1;
    report.unfoldable = vec![
        "edition `ja` of work 1 holds a spread flag, so a slot past it would name another \
         page on work 2; nothing was moved and nothing was deleted"
            .to_string(),
    ];
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(
            "1 edition(s) whose move was refused left standing: edition `ja` of work 1 \
             holds a spread flag"
        ),
        "{line}"
    );
    assert!(!line.contains("superseded"), "{line}");
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("move was refused"), "{quiet}");
}

/// Refused folds and refused moves on one derive: one clause counts both, and
/// every reason follows.
#[test]
fn derive_summary_names_refused_folds_and_moves_together() {
    let mut report = derive_report();
    report.unfolded_works = 4;
    report.unmoved_editions = 2;
    report.unfoldable = vec![
        "work 12 refused".to_string(),
        "edition `ja` refused".to_string(),
    ];
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(
            "4 superseded work(s) and 2 edition(s) whose move was refused left standing: \
             work 12 refused; edition `ja` refused"
        ),
        "{line}"
    );
}

/// The hand-document read-back reports one it could not read, parse or apply
/// through `DeriveReport::unreadable_hand` rather than aborting the derive —
/// `scan_summary`'s treatment of `unreadable_dirs` is the same shape: no
/// separate counter, so the length of the `Vec` is the count, and the reasons
/// travel with it because a bare count names nothing to fix.
#[test]
fn derive_summary_names_a_hand_document_it_could_not_read() {
    let mut report = derive_report();
    report.unreadable_hand = vec![
        "/library/.taiyaku/abc123.library.json: invalid UTF-8".to_string(),
        "/library/.taiyaku/def456.library.json: series_id must be an integer".to_string(),
    ];
    let line = derive_summary(&report, 0);
    assert!(line.contains("2 hand document(s) unreadable"), "{line}");
    assert!(line.contains("abc123.library.json"), "{line}");
    assert!(
        line.contains("def456.library.json"),
        "all of them, not just the first: {line}"
    );
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("hand document"), "{quiet}");
}

/// The fold's clause (O884) names each chapter series read as its volumes'
/// and prints nothing where none was.
#[test]
fn derive_summary_names_each_series_fold() {
    let mut report = derive_report();
    let quiet = derive_summary(&report, 0);
    assert!(!quiet.contains("read as their volumes'"), "{quiet}");
    report.folded_series = vec![
        "Bocchi the Rock → Bocchi the Rock! (72 chapters)".to_owned(),
        "Foo → Foo! (1 chapter)".to_owned(),
    ];
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(
            ", chapter series read as their volumes': \
             Bocchi the Rock → Bocchi the Rock! (72 chapters); Foo → Foo! (1 chapter)"
        ),
        "{line}"
    );
}

/// The runs' clause (O962) names each split title with its runs and prints
/// nothing where none split.
#[test]
fn derive_summary_names_each_title_split_into_runs() {
    let mut report = derive_report();
    let quiet = derive_summary(&report, 0);
    assert!(!quiet.contains("split into runs"), "{quiet}");
    report.split_series = vec![
        "Fantastic Four → Fantastic Four (2013), Fantastic Four (2014)".to_owned(),
        "X-Force → X-Force (2002), X-Force (2014)".to_owned(),
    ];
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(
            ", titles split into runs: \
             Fantastic Four → Fantastic Four (2013), Fantastic Four (2014); \
             X-Force → X-Force (2002), X-Force (2014)"
        ),
        "{line}"
    );
}

/// Each chapter clause prints where its count is not 0, and the chapters
/// placed by their pages and by hand sit between the two others.
#[test]
fn derive_summary_prints_each_chapter_count_only_when_nonzero() {
    let mut report = derive_report();
    for (in_entries, by_pages, by_hand, by_name) in [
        (0, 0, 0, 0),
        (3, 0, 0, 0),
        (0, 2, 0, 0),
        (0, 0, 4, 0),
        (0, 0, 0, 1),
        (3, 2, 4, 1),
    ] {
        report.chapters_in_entries = in_entries;
        report.chapters_by_pages = by_pages;
        report.chapters_by_hand = by_hand;
        report.chapters_by_name = by_name;
        let line = derive_summary(&report, 0);
        for (count, label) in [
            (in_entries, "chapters left in their series' chapter entry"),
            (by_pages, "chapters placed in a volume by their pages"),
            (by_hand, "chapters placed in a volume by hand"),
            (by_name, "chapters joined to their volume by name"),
        ] {
            assert_eq!(line.contains(label), count != 0, "{line}");
            if count != 0 {
                assert!(line.contains(&format!("{count} {label}")), "{line}");
            }
        }
        assert!(!line.contains("unattached chapter directories"), "{line}");
    }
    assert!(
        derive_summary(&report, 0).contains(
            ", 3 chapters left in their series' chapter entry, \
             2 chapters placed in a volume by their pages, \
             4 chapters placed in a volume by hand, \
             1 chapters joined to their volume by name"
        ),
        "{}",
        derive_summary(&report, 0)
    );
}

#[test]
fn derive_summary_prints_between_volumes_only_when_nonzero() {
    let mut report = derive_report();
    let quiet = derive_summary(&report, 0);
    assert!(
        !quiet.contains("extras and ranges listed between volumes"),
        "{quiet}"
    );

    report.between_volumes = 2;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(", 2 extras and ranges listed between volumes"),
        "{line}"
    );
}

#[test]
fn derive_summary_prints_the_comic_issues_only_when_nonzero() {
    let mut report = derive_report();
    let quiet = derive_summary(&report, 0);
    assert!(!quiet.contains("comic issues"), "{quiet}");

    report.issues = 906;
    let line = derive_summary(&report, 0);
    assert!(line.contains(", 906 comic issues"), "{line}");
}

#[test]
fn derive_summary_prints_the_titletree_thumbnails_only_when_nonzero() {
    let mut report = derive_report();
    let quiet = derive_summary(&report, 0);
    assert!(!quiet.contains("thumbnail"), "{quiet}");

    report.titletree_thumbnails = 1;
    let line = derive_summary(&report, 0);
    assert!(
        line.contains(", 1 cover thumbnail(s) left unread"),
        "{line}"
    );
}

#[test]
fn derive_summary_prints_unreadable_when_nonzero() {
    let mut report = derive_report();
    report.unreadable.no_pages = 7;
    let line = derive_summary(&report, 0);
    assert!(line.contains("7 unreadable ("), "{line}");
}

/// O90: the unreadable count says why, one cause at a time, with a different
/// number in every cause so a count printed under the wrong cause's words
/// fails. Asserted clause by clause rather than as one string, so the message
/// says which cause went missing, and then once whole, which pins the order
/// and the separators.
///
/// **The causes that are single faulty files name them**, joined on `; `
/// as every other list on this line is, because "1 whose pages could not be
/// counted" over a library of two thousand archives leaves a person
/// querying the database.
#[test]
fn derive_summary_says_why_each_unreadable_entry_was_skipped() {
    let mut report = derive_report();
    report.unreadable.by_format.insert("rar".to_string(), 12);
    report.unreadable.by_format.insert("7z".to_string(), 3);
    report.unreadable.uncounted = vec![
        "/library/Bisque Doll/Bisque Doll.cbz".to_string(),
        "/library/Broken/Broken - v01.cbz".to_string(),
    ];
    report.unreadable.vanished = vec![
        "/library/Gone/Gone - v01".to_string(),
        "/library/Gone/Gone - v02".to_string(),
        "/library/Gone/Gone - v03".to_string(),
        "/library/Gone/Gone - v04".to_string(),
        "/library/Gone/Gone - v05".to_string(),
    ];
    report.unreadable.unmeasured = vec![
        "/library/Shut/Shut - v01.cbz".to_string(),
        "/library/Shut/Shut - v02.cbz".to_string(),
        "/library/Shut/Shut - v03.cbz".to_string(),
    ];
    report.unreadable.no_pages = 7;

    let line = derive_summary(&report, 0);

    assert!(line.contains(", 32 unreadable ("), "the total: {line}");
    assert!(line.contains("3 7z"), "{line}");
    assert!(line.contains("12 rar"), "{line}");
    assert!(
        line.contains(
            "2 whose pages could not be counted: /library/Bisque Doll/Bisque Doll.cbz; \
             /library/Broken/Broken - v01.cbz"
        ),
        "{line}"
    );
    assert!(
        line.contains(
            "5 gone before they could be hashed or measured: /library/Gone/Gone - v01; \
             /library/Gone/Gone - v02; /library/Gone/Gone - v03; /library/Gone/Gone - v04; \
             /library/Gone/Gone - v05"
        ),
        "{line}"
    );
    assert!(
        line.contains(
            "3 whose page height could not be measured: /library/Shut/Shut - v01.cbz; \
             /library/Shut/Shut - v02.cbz; /library/Shut/Shut - v03.cbz"
        ),
        "{line}"
    );
    assert!(line.contains("7 holding no page images"), "{line}");
    assert!(
        line.contains(
            ", 32 unreadable (3 7z, 12 rar, \
             2 whose pages could not be counted: /library/Bisque Doll/Bisque Doll.cbz; \
             /library/Broken/Broken - v01.cbz, \
             5 gone before they could be hashed or measured: /library/Gone/Gone - v01; \
             /library/Gone/Gone - v02; /library/Gone/Gone - v03; /library/Gone/Gone - v04; \
             /library/Gone/Gone - v05, \
             3 whose page height could not be measured: /library/Shut/Shut - v01.cbz; \
             /library/Shut/Shut - v02.cbz; /library/Shut/Shut - v03.cbz, \
             7 holding no page images)"
        ),
        "{line}"
    );
}

/// Each cause prints only when it has something to say, the rule every
/// clause of this line follows, so a report with one cause names that cause
/// alone. One report per cause, and each asserts the others are absent.
#[test]
fn derive_summary_names_only_the_unreadable_causes_that_happened() {
    use taiyaku_library::derive::Unreadable;

    // `1 rar` rather than `rar`, which "library" would contain.
    let causes = [
        "1 rar",
        "whose pages could not be counted",
        "gone before they could be hashed or measured",
        "whose page height could not be measured",
        "holding no page images",
    ];
    for (only, fill) in [
        (
            0,
            &(|r: &mut Unreadable| {
                r.by_format.insert("rar".to_string(), 1);
            }) as &dyn Fn(&mut Unreadable),
        ),
        (1, &|r: &mut Unreadable| {
            r.uncounted.push("/srv/a.cbz".to_string())
        }),
        (2, &|r: &mut Unreadable| {
            r.vanished.push("/srv/b".to_string())
        }),
        (3, &|r: &mut Unreadable| {
            r.unmeasured.push("/srv/c.cbz".to_string())
        }),
        (4, &|r: &mut Unreadable| r.no_pages = 1),
    ] {
        let mut report = derive_report();
        fill(&mut report.unreadable);
        let line = derive_summary(&report, 0);
        assert!(line.contains("1 unreadable ("), "{line}");
        for (at, cause) in causes.iter().enumerate() {
            assert_eq!(
                line.contains(cause),
                at == only,
                "only `{}` should print: {line}",
                causes[only]
            );
        }
    }
    let quiet = derive_summary(&derive_report(), 0);
    assert!(!quiet.contains("unreadable"), "{quiet}");
}

/// The filename is a `content_key` naming content that no longer exists, so a
/// line naming only the path gives a person nothing to act on. The title is
/// the actionable half, and this is what pins it into the output.
///
/// **Two orphans, deliberately** — this clause's `join("; ")` needs a fixture
/// with more than one entry, or a mutation dropping the separator or joining
/// on the wrong string would go undetected. `repaired_documents` (5) and the
/// orphan count (2) are kept distinct, this file's own convention: a fixture
/// that reused a number would let a wrong-field mutation survive, per the
/// comment below.
#[test]
fn derive_summary_names_a_stranded_document_and_its_title() {
    let mut report = derive_report();
    report.repaired_documents = 5;
    report.orphan_documents.push(taiyaku_library::hand::Orphan {
        path: PathBuf::from("/library/.taiyaku/abc123.library.json"),
        title: Some("Go-Toubun no Hanayome".to_string()),
        absorbed_into: None,
    });
    report.orphan_documents.push(taiyaku_library::hand::Orphan {
        path: PathBuf::from("/library/.taiyaku/fed789.library.json"),
        title: Some("Kaguya-sama wa Kokurasetai".to_string()),
        absorbed_into: None,
    });

    let line = derive_summary(&report, 0);

    assert!(line.contains("5 document(s) written"), "{line}");
    // **The orphan clause's own count, not just its text.** Without this a
    // mutation printing `repaired_documents` or `stale_documents.len()` where
    // `named.len()` belongs survives: the joined path/title text the
    // assertions below check is untouched by it, and only the leading number
    // is wrong. The same adjacent-field swap
    // `derive_summary_names_unwritable_and_stale_documents_distinctly` exists
    // to catch, which is why the count here (2) differs from
    // `repaired_documents` above.
    assert!(line.contains("2 document(s) no work owes"), "{line}");
    assert!(line.contains("abc123.library.json"), "{line}");
    assert!(
        line.contains("Go-Toubun no Hanayome"),
        "the title is the actionable half — the filename is a hash: {line}"
    );
    // **The separator itself, not just both entries somewhere in the line.**
    // Asserting the exact joined substring is what would catch `join("")` or
    // `join(", ")` where `join("; ")` belongs — checking for each entry
    // independently, as above, would pass either mutation.
    assert!(
        line.contains(
            "abc123.library.json (`Go-Toubun no Hanayome`); \
             /library/.taiyaku/fed789.library.json (`Kaguya-sama wa Kokurasetai`)"
        ),
        "{line}"
    );
}

/// An orphan with no title — a document correcting only a series or an
/// edition label — is still reported, and must not print an empty pair of
/// backticks where a title would go.
#[test]
fn derive_summary_names_a_titleless_orphan_without_empty_backticks() {
    let mut report = derive_report();
    report.orphan_documents.push(taiyaku_library::hand::Orphan {
        path: PathBuf::from("/library/.taiyaku/def456.library.json"),
        title: None,
        absorbed_into: None,
    });

    let line = derive_summary(&report, 0);

    assert!(line.contains("def456.library.json"), "{line}");
    assert!(!line.contains("(``)"), "no empty title parens: {line}");
}

/// A document orphaned by a fold names the work that absorbed it —
/// `taiyaku_library::hand::Orphan::absorbed_into` — and this is what pins
/// that the CLI actually prints it rather than only carrying it in the
/// report struct.
///
/// **One orphan with a target and one without, in the same fixture.** A
/// mutation that prints the `, now held as an edition of …` clause
/// unconditionally, or never prints it at all, needs a fixture with one of
/// each to be caught by anything — a fixture of only-absorbed or
/// only-plain orphans cannot tell "always" or "never" apart from "correctly
/// conditional". `repaired_documents` (7) and the orphan count (2) are kept
/// distinct, this file's own convention.
#[test]
fn derive_summary_names_the_work_a_folded_documents_orphan_was_absorbed_into() {
    let mut report = derive_report();
    report.repaired_documents = 7;
    report.orphan_documents.push(taiyaku_library::hand::Orphan {
        path: PathBuf::from("/library/.taiyaku/aaa111.library.json"),
        title: Some("Colour Edition".to_string()),
        absorbed_into: Some(taiyaku_library::hand::Absorbed {
            slug: "one-piece".to_string(),
            title: "One Piece".to_string(),
        }),
    });
    report.orphan_documents.push(taiyaku_library::hand::Orphan {
        path: PathBuf::from("/library/.taiyaku/bbb222.library.json"),
        title: Some("Plain Orphan".to_string()),
        absorbed_into: None,
    });

    let line = derive_summary(&report, 0);

    assert!(line.contains("2 document(s) no work owes"), "{line}");
    assert!(
        line.contains(
            "aaa111.library.json (`Colour Edition`), now held as an edition of \
             `one-piece` (`One Piece`)"
        ),
        "the fold's target must be named alongside the stranded document: {line}"
    );
    assert!(
        line.contains("bbb222.library.json (`Plain Orphan`)"),
        "{line}"
    );
    assert!(
        !line.contains("bbb222.library.json (`Plain Orphan`), now held"),
        "an orphan with no fold behind it must not gain a target: {line}"
    );
}

/// **`title: None` alongside `absorbed_into: Some(..)` is reachable.**
/// `Orphan::title` is `None` for a document correcting only a series or an
/// edition label — no title to carry — and nothing stops a fold from
/// stranding exactly that kind of document. It renders correctly: the titled
/// branch's `(`title`)` clause is skipped entirely (see
/// `derive_summary_names_a_titleless_orphan_without_empty_backticks` for that
/// half alone), but the absorbed clause is still appended after it, so the
/// line reads `path, now held as an edition of \`slug\` (\`title\`)` with no
/// empty backticks anywhere. `repaired_documents` (4) and the orphan count (1)
/// are kept distinct, this file's own convention.
#[test]
fn derive_summary_names_a_titleless_orphans_fold_target() {
    let mut report = derive_report();
    report.repaired_documents = 4;
    report.orphan_documents.push(taiyaku_library::hand::Orphan {
        path: PathBuf::from("/library/.taiyaku/ccc333.library.json"),
        title: None,
        absorbed_into: Some(taiyaku_library::hand::Absorbed {
            slug: "one-piece".to_string(),
            title: "One Piece".to_string(),
        }),
    });

    let line = derive_summary(&report, 0);

    assert!(line.contains("4 document(s) written"), "{line}");
    assert!(line.contains("1 document(s) no work owes"), "{line}");
    assert!(
        line.contains("ccc333.library.json, now held as an edition of `one-piece` (`One Piece`)"),
        "no title clause, but the fold's target still follows the bare path: {line}"
    );
    assert!(!line.contains("(``)"), "no empty title parens: {line}");
}

/// **A declined document prints under its own clause.** A document a live work
/// still addresses, whose root has simply declined to keep it, must print
/// under its own clause — worded so it reads as a standing fact about this
/// root ("no longer keeps"), not as "no work owes it", which is the orphan
/// clause's wording and invites exactly the wrong reaction.
///
/// **Two entries, deliberately** — `join("; ")` needs more than one to prove
/// the separator, the same reason `derive_summary_names_a_stranded_document_
/// and_its_title` gives for its own two orphans.
#[test]
fn derive_summary_names_documents_a_root_has_declined_to_keep() {
    let mut report = derive_report();
    report
        .declined_documents
        .push(taiyaku_library::hand::Declined {
            path: PathBuf::from("/library/.taiyaku/aaa111.library.json"),
            title: Some("Go-Toubun no Hanayome".to_string()),
        });
    report
        .declined_documents
        .push(taiyaku_library::hand::Declined {
            path: PathBuf::from("/library/.taiyaku/bbb222.library.json"),
            title: None,
        });

    let line = derive_summary(&report, 0);

    assert!(
        line.contains("2 document(s) this root no longer keeps"),
        "{line}"
    );
    assert!(
        line.contains("aaa111.library.json (`Go-Toubun no Hanayome`)"),
        "{line}"
    );
    assert!(
        line.contains("bbb222.library.json"),
        "the titleless entry is still named: {line}"
    );
    assert!(!line.contains("(``)"), "no empty title parens: {line}");
    assert!(
        !line.contains("no work owes"),
        "declined is not orphaned, and must not print the orphan clause's \
         own wording: {line}"
    );
}

/// The four silent-outcome lists stay out of the line entirely when empty —
/// the same shape `scan_summary_omits_unreadable_directories_when_none` pins.
#[test]
fn derive_summary_omits_the_document_clauses_when_there_is_nothing_to_say() {
    let line = derive_summary(&derive_report(), 0);
    assert!(!line.contains("document(s)"), "{line}");
}

/// Distinct counts (1 and 2) and distinct entries pin `unwritable_documents`
/// and `stale_documents` each to its own clause, so a mutation printing one
/// field's count or joined text where the other belongs fails.
#[test]
fn derive_summary_names_unwritable_and_stale_documents_distinctly() {
    let mut report = derive_report();
    report.unwritable_documents =
        vec!["/library/.taiyaku/aaa111.library.json: disk full".to_string()];
    report.stale_documents = vec![
        "/library/.taiyaku/bbb222.library.json".to_string(),
        "/library/.taiyaku/ccc333.library.json".to_string(),
    ];

    let line = derive_summary(&report, 0);

    assert!(line.contains("1 document(s) still not durable"), "{line}");
    assert!(line.contains("aaa111.library.json: disk full"), "{line}");
    assert!(
        line.contains("2 document(s) disagree with the database"),
        "{line}"
    );
    assert!(line.contains("bbb222.library.json"), "{line}");
    assert!(line.contains("ccc333.library.json"), "{line}");
}

// -- select_roots: pure, so every branch is testable -------------------------

fn a_root(id: i64, path: &Path) -> taiyaku_library::scan::Root {
    taiyaku_library::scan::Root {
        id,
        path: path.to_path_buf(),
        edition_key: None,
        default_kind: None,
        default_language: None,
        exclude_globs: None,
        scan_interval_secs: None,
        keeps_documents: false,
        libraries: vec![1],
    }
}

#[test]
fn select_roots_refuses_an_empty_list_and_names_add() {
    let err = select_roots(Vec::new(), None, None).unwrap_err();
    assert_eq!(
        err,
        "there are no directories to scan; pass --add PATH to add one"
    );
}

#[test]
fn select_roots_with_no_filter_returns_every_root() {
    let dir = scratch("select-roots-no-filter");
    let roots = vec![a_root(1, &dir)];
    let selected = select_roots(roots.clone(), None, None).expect("selects");
    assert_eq!(selected, roots);
}

#[test]
fn select_roots_filters_to_the_named_path() {
    let dir = scratch("select-roots-filter");
    let a = dir.join("a");
    let b = dir.join("b");
    std::fs::create_dir_all(&a).unwrap();
    std::fs::create_dir_all(&b).unwrap();
    let roots = vec![
        a_root(1, &a.canonicalize().unwrap()),
        a_root(2, &b.canonicalize().unwrap()),
    ];

    let selected = select_roots(roots, Some(a.to_str().unwrap()), None).expect("selects");
    assert_eq!(selected.len(), 1);
    assert_eq!(selected[0].id, 1);
}

#[test]
fn select_roots_refuses_a_path_matching_no_known_root() {
    let dir = scratch("select-roots-unmatched");
    let known = dir.join("known");
    let elsewhere = dir.join("elsewhere");
    std::fs::create_dir_all(&known).unwrap();
    std::fs::create_dir_all(&elsewhere).unwrap();
    let roots = vec![a_root(1, &known.canonicalize().unwrap())];

    let err = select_roots(roots, Some(elsewhere.to_str().unwrap()), None).unwrap_err();
    assert!(err.contains("--add"), "{err}");
}

/// The directory of another library carries the wanted library's id as its own
/// id, and is not kept for it.
#[test]
fn select_roots_keeps_only_the_named_librarys_dirs() {
    let dir = scratch("select-roots-library");
    let roots = vec![
        taiyaku_library::scan::Root {
            libraries: vec![70],
            ..a_root(1, &dir.join("a"))
        },
        taiyaku_library::scan::Root {
            libraries: vec![80],
            ..a_root(70, &dir.join("b"))
        },
        taiyaku_library::scan::Root {
            libraries: vec![70],
            ..a_root(3, &dir.join("c"))
        },
        taiyaku_library::scan::Root {
            libraries: vec![60],
            ..a_root(4, &dir.join("d"))
        },
    ];
    let selected = select_roots(roots, None, Some(70)).expect("selects");
    assert_eq!(
        selected.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![1, 3]
    );
}

/// A library none of the roots is filed under leaves nothing to walk, which
/// is the refusal an empty store gets.
#[test]
fn select_roots_refuses_a_library_with_no_dir_to_walk() {
    let dir = scratch("select-roots-empty-library");
    let roots = vec![taiyaku_library::scan::Root {
        libraries: vec![80],
        ..a_root(1, &dir.join("a"))
    }];
    let err = select_roots(roots, None, Some(70)).unwrap_err();
    assert_eq!(
        err,
        "there are no directories to scan; pass --add PATH to add one"
    );
}

// -- libraries: the lines are pure, the command hits a real database --------

#[test]
fn the_library_line_names_the_library_and_counts_its_dirs_and_works() {
    let listed = taiyaku_library::libraries::Listed {
        id: 7,
        name: "Manga".to_string(),
        dirs: vec![
            PathBuf::from("/srv/volumes"),
            PathBuf::from("/srv/chapters"),
        ],
        works: 5,
        match_by_content: true,
        each_copy_an_edition: false,
    };
    assert_eq!(library_line(&listed), "Manga: 2 directories, 5 work(s)");
}

#[test]
fn the_unfiled_line_appears_only_when_works_are_in_no_library() {
    assert_eq!(unfiled_line(0), None);
    assert!(unfiled_line(1).is_some());
    assert_eq!(unfiled_line(3).as_deref(), Some("3 work(s) in no library"));
}

#[test]
fn the_added_line_says_whether_the_library_was_created_or_joined() {
    assert_eq!(
        added_line("Manga", true),
        "created the library `Manga` for this directory"
    );
    assert_eq!(
        added_line("Manga", false),
        "filed under the library `Manga`"
    );
}

#[test]
fn the_no_libraries_line_appears_only_when_there_is_no_library() {
    assert_eq!(
        no_libraries_line(0).as_deref(),
        Some("no libraries yet; `taiyaku library scan --add PATH` adds a directory as one")
    );
    assert_eq!(no_libraries_line(1), None);
}

#[test]
fn libraries_refuses_a_bare_word_and_an_unknown_flag() {
    let dir = scratch("libraries-refusals");
    let db = dir.join("library.db").display().to_string();

    assert_eq!(
        command(&[
            "libraries".into(),
            "Manga".into(),
            "--db".into(),
            db.clone()
        ]),
        Err(
            "library libraries takes no arguments, and `Manga` was given as one — it takes \
             flags only"
                .to_string()
        )
    );
    assert_eq!(
        command(&["libraries".into(), "--all".into(), "--db".into(), db]),
        Err("library libraries has no flag `--all`; its flags are --db".to_string())
    );
}

// -- scan: command dispatch, over a real filesystem and database ------------

#[test]
fn scan_without_a_root_says_how_to_add_one_rather_than_doing_nothing() {
    let dir = scratch("scan-no-roots");
    let db = dir.join("library.db");
    let message = command(&["scan".into(), "--db".into(), db.display().to_string()])
        .expect_err("no roots is a refusal, not a silent success");
    assert!(message.contains("--add"), "{message}");
}

/// The no-roots refusal's own failure arriving by another door: a scan
/// whose only root has become an unmounted share must not exit 0 over
/// having scanned nothing.
#[test]
fn scan_exits_nonzero_when_its_only_root_is_refused() {
    let dir = scratch("scan-only-root-refused");
    let tree = dir.join("library");
    std::fs::create_dir_all(tree.join("Series/Series - v01")).expect("mkdir");
    std::fs::write(tree.join("Series/Series - v01/000.jpg"), b"page").expect("write");
    let db = dir.join("library.db");

    command(&[
        "scan".into(),
        "--add".into(),
        tree.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("adds and scans while the root still has files");

    std::fs::remove_dir_all(tree.join("Series")).expect("empty the only root");

    let err = command(&["scan".into(), "--db".into(), db.display().to_string()])
        .expect_err("the only root refusing must fail the whole command");
    assert!(err.contains("1 of 1"), "{err}");
}

#[test]
fn scan_refuses_an_unknown_flag() {
    let dir = scratch("scan-bad-flag");
    let db = dir.join("library.db");
    let message = command(&[
        "scan".into(),
        "--recursive".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect_err("an unknown flag is a refusal");
    assert!(message.contains("--recursive"), "{message}");
}

#[test]
fn scan_adds_a_root_and_the_second_run_finds_it_without_add() {
    let dir = scratch("scan-add");
    let tree = dir.join("library");
    std::fs::create_dir_all(tree.join("Series/Series - v01")).expect("mkdir");
    std::fs::write(tree.join("Series/Series - v01/000.jpg"), b"page").expect("write");
    let db = dir.join("library.db");

    command(&[
        "scan".into(),
        "--add".into(),
        tree.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("add and scan");
    command(&["scan".into(), "--db".into(), db.display().to_string()]).expect("rescan");

    let library = taiyaku_library::Library::open(&db).expect("open");
    let conn = library.conn();
    let roots: i64 = conn
        .query_row("SELECT count(*) FROM root", [], |r| r.get(0))
        .expect("count");
    assert_eq!(roots, 1, "--add is idempotent about the root it names");
}

/// How many roots and members `db` holds — what a refused `--add` must leave
/// exactly as it found them.
fn roots_and_members(db: &std::path::Path) -> (i64, i64) {
    let library = taiyaku_library::Library::open(db).expect("open");
    let conn = library.conn();
    let count = |sql: &str| -> i64 { conn.query_row(sql, [], |r| r.get(0)).expect("count") };
    (
        count("SELECT count(*) FROM root"),
        count("SELECT count(*) FROM member"),
    )
}

/// `scan --add` of `added` after `first`, each into `--library` where one is
/// named, into a fresh store under `dir` holding one volume of one page.
fn add_twice(
    dir: &std::path::Path,
    first: &str,
    added: &str,
    library: Option<&str>,
) -> (std::path::PathBuf, Result<(), String>) {
    let tree = dir.join("library");
    std::fs::create_dir_all(tree.join("Series/Series - v01")).expect("mkdir");
    std::fs::write(tree.join("Series/Series - v01/000.jpg"), b"page").expect("write");
    let db = dir.join("library.db");
    let add = |path: &str| {
        let mut args: Vec<String> = vec!["scan".into(), "--add".into()];
        args.push(tree.join(path).display().to_string());
        args.extend(["--db".into(), db.display().to_string()]);
        if let Some(name) = library {
            args.extend(["--library".into(), name.to_string()]);
        }
        command(&args)
    };
    add(first).expect("adds and scans the first root");
    (db.clone(), add(added))
}

/// The work `db` holds, as (works, members, pages summed over its members).
fn works_members_and_pages(db: &std::path::Path) -> (i64, i64, i64) {
    let library = taiyaku_library::Library::open(db).expect("open");
    let conn = library.conn();
    let count = |sql: &str| -> i64 { conn.query_row(sql, [], |r| r.get(0)).expect("count") };
    (
        count("SELECT count(*) FROM work"),
        count("SELECT count(*) FROM member"),
        count("SELECT coalesce(sum(pages), 0) FROM member"),
    )
}

/// The `scan_entry` rows `db` holds, and the distinct paths on disk they are
/// for: equal when each file and directory is scanned once.
fn entries_and_paths(db: &std::path::Path) -> (i64, i64) {
    let library = taiyaku_library::Library::open(db).expect("open");
    let conn = library.conn();
    conn.query_row(
        "SELECT count(*), count(DISTINCT CASE e.rel_path WHEN '' THEN r.path
                                       ELSE r.path || '/' || e.rel_path END)
           FROM scan_entry e JOIN root r ON r.id = e.root_id",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect("counts the entries")
}

/// O47: `--add` goes through `scan::add_root_checked_in`, not the unchecked
/// `scan::add_root`. A root inside one of the library it joins is refused and
/// adds nothing. As a library of its own it is added (overlapping-libraries
/// spec §4), and the overlap is read once: one member, its page counted once,
/// and one `scan_entry` for each of the three directories.
#[test]
fn scan_add_takes_a_root_inside_a_known_root_only_into_another_library() {
    let dir = scratch("scan-add-inside-same");
    let (db, refused) = add_twice(dir.path(), ".", "Series", Some("Manga"));
    let err = refused.expect_err("a root inside a root of its library must be refused");
    assert!(err.contains(" is inside "), "{err}");
    assert!(
        err.contains(", which is already a directory of the same library, `Manga`"),
        "{err}"
    );
    assert_eq!(
        roots_and_members(&db),
        (1, 1),
        "a refused --add must add no root and no member"
    );

    let dir = scratch("scan-add-inside-own");
    let (db, added) = add_twice(dir.path(), ".", "Series", None);
    added.expect("a root inside another library's is added");
    assert_eq!(roots_and_members(&db).0, 2);
    assert_eq!(works_members_and_pages(&db), (1, 1, 1));
    assert_eq!(entries_and_paths(&db), (3, 3));
}

/// The same the other way round: a root that would contain one already held,
/// added second.
#[test]
fn scan_add_takes_a_root_containing_a_known_root_only_into_another_library() {
    let dir = scratch("scan-add-containing-same");
    let (db, refused) = add_twice(dir.path(), "Series", ".", Some("Manga"));
    let err = refused.expect_err("a root containing a root of its library must be refused");
    assert!(
        err.contains(" holds `Series`, which is already a directory of the same library, `Manga`"),
        "{err}"
    );
    assert_eq!(
        roots_and_members(&db),
        (1, 1),
        "a refused --add must add no root and no member"
    );

    let dir = scratch("scan-add-containing-own");
    let (db, added) = add_twice(dir.path(), "Series", ".", None);
    added.expect("a root containing another library's is added");
    assert_eq!(roots_and_members(&db).0, 2);
    assert_eq!(works_members_and_pages(&db), (1, 1, 1));
    assert_eq!(entries_and_paths(&db), (3, 3));
}

/// Overlapping-libraries spec §5: `--add` with `--library` over a directory
/// another library holds links it, and adds no root. With no `--library` it
/// names no library to link into, so it is refused as before and links
/// nothing.
#[test]
fn scan_add_links_a_held_root_only_into_a_library_it_names() {
    let dir = scratch("scan-add-held");
    let tree = dir.join("library");
    std::fs::create_dir_all(tree.join("Series/Series - v01")).expect("mkdir");
    std::fs::write(tree.join("Series/Series - v01/000.jpg"), b"page").expect("write");
    let db = dir.join("library.db");
    let add = |library: Option<&str>| {
        let mut args: Vec<String> = vec![
            "scan".into(),
            "--add".into(),
            tree.display().to_string(),
            "--db".into(),
            db.display().to_string(),
        ];
        if let Some(name) = library {
            args.extend(["--library".into(), name.to_string()]);
        }
        command(&args)
    };
    let links = || -> (i64, i64) {
        let library = taiyaku_library::Library::open(&db).expect("open");
        let conn = library.conn();
        let count = |sql: &str| -> i64 { conn.query_row(sql, [], |r| r.get(0)).expect("count") };
        (
            count("SELECT count(*) FROM root"),
            count("SELECT count(*) FROM library_root"),
        )
    };
    add(Some("Manga")).expect("Manga holds the tree");

    let refused = add(None).expect_err("no library is named to link into");
    assert!(
        refused.ends_with(&format!(
            "{} is already a directory of the library `Manga`",
            tree.canonicalize().unwrap().display()
        )),
        "{refused}"
    );
    assert_eq!(links(), (1, 1));

    add(Some("Kids")).expect("links the tree into Kids");
    assert_eq!(links(), (1, 2));
}

#[test]
fn the_linked_line_names_the_library_and_every_library_that_held_the_dir() {
    let m = std::path::Path::new("/m");
    assert_eq!(
        linked_line(m, "Kids", false, ("Manga", &[])),
        "linked `/m` into `Kids`; `Manga` holds it too, and its settings stay"
    );
    assert_eq!(
        linked_line(m, "Kids", false, ("Manga", &["Comics".to_string()])),
        "linked `/m` into `Kids`; `Manga` and `Comics` hold it too, and its settings stay"
    );
    assert_eq!(
        linked_line(m, "New", true, ("Manga", &[])),
        "created the library `New` and linked `/m` into it; `Manga` holds it too, and its \
         settings stay"
    );
}

#[test]
fn scan_no_derive_stops_before_deriving_anything() {
    let dir = scratch("scan-no-derive");
    let tree = dir.join("library");
    std::fs::create_dir_all(tree.join("Series/Series - v01")).expect("mkdir");
    std::fs::write(tree.join("Series/Series - v01/000.jpg"), b"page").expect("write");
    let db = dir.join("library.db");

    command(&[
        "scan".into(),
        "--add".into(),
        tree.display().to_string(),
        "--no-derive".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("adds and walks, without deriving");

    let library = taiyaku_library::Library::open(&db).expect("open");
    let conn = library.conn();
    let entries: i64 = conn
        .query_row("SELECT count(*) FROM scan_entry", [], |r| r.get(0))
        .expect("count");
    assert!(entries > 0, "the walk itself must still have run");
    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(
        works, 0,
        "--no-derive must stop before any structure is derived"
    );
}

// -- derive: a store's last walks derived, with no walk -----------------------

/// The tree `derive`'s tests scan: two volumes of one series, and a colour
/// edition of its first volume in a directory of its own, which raises an
/// `edition-of` proposal. Each page's bytes are its own path, since a store
/// derives two identical pages as one work.
fn derive_tree(tree: &Path) {
    for rel in [
        "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v01/000.jpg",
        "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v02/000.jpg",
        "Go-Toubun no Hanayome - Full Color Edition/\
         Go-Toubun no Hanayome - Full Color Edition - v01/000.jpg",
    ] {
        let page = tree.join(rel);
        std::fs::create_dir_all(page.parent().expect("a page has a directory")).expect("mkdir");
        std::fs::write(&page, rel.as_bytes()).expect("write page");
    }
}

/// Each series `db` holds, by sort title, with its works, editions and
/// members.
fn counts_per_series(db: &Path) -> Vec<(String, i64, i64, i64)> {
    let library = Library::open(db).expect("open");
    let conn = library.conn();
    conn.prepare(
        "SELECT s.sort_title, count(DISTINCT w.id), count(DISTINCT e.id), count(DISTINCT m.id)
           FROM series s
           JOIN work w ON w.series_id = s.id
           LEFT JOIN edition e ON e.work_id = w.id
           LEFT JOIN member m ON m.edition_id = e.id
          GROUP BY s.id
          ORDER BY s.sort_title",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
            .collect()
    })
    .expect("counts per series")
}

/// The open proposals `db` holds.
fn open_proposals(db: &Path) -> i64 {
    let library = Library::open(db).expect("open");
    let conn = library.conn();
    conn.query_row(
        "SELECT count(*) FROM proposal WHERE state = 'open'",
        [],
        |r| r.get(0),
    )
    .expect("counts the open proposals")
}

/// `derive` over a store `scan --no-derive` walked gives each series the
/// works, editions and members a `scan` of the same tree into a second store
/// gives it, and raises the proposals that scan raised.
#[test]
fn derive_derives_what_a_scan_left_underived() {
    let dir = scratch("derive-underived");
    let tree = dir.join("library");
    derive_tree(&tree);
    let walked = dir.join("walked.db");
    let scanned = dir.join("scanned.db");
    let scan = |db: &Path, derive: bool| {
        let mut args: Vec<String> = vec!["scan".into(), "--add".into(), tree.display().to_string()];
        if !derive {
            args.push("--no-derive".into());
        }
        args.extend(["--db".into(), db.display().to_string()]);
        command(&args)
    };
    scan(&walked, false).expect("walks without deriving");
    scan(&scanned, true).expect("walks and derives");
    assert_eq!(
        counts_per_series(&walked),
        Vec::new(),
        "the walk alone derives no series"
    );
    let expected = counts_per_series(&scanned);
    assert_eq!(
        expected.len(),
        2,
        "the scan derives both series: {expected:?}"
    );
    let raised = open_proposals(&scanned);
    assert_eq!(raised, 1, "the scan raises the colour edition's proposal");

    command(&["derive".into(), "--db".into(), walked.display().to_string()]).expect("derives");

    let derived = counts_per_series(&walked);
    let titles = |rows: &[(String, i64, i64, i64)]| -> Vec<String> {
        rows.iter().map(|row| row.0.clone()).collect()
    };
    assert_eq!(titles(&derived), titles(&expected), "the same series");
    for (derived, scanned) in derived.iter().zip(&expected) {
        assert_eq!(
            derived, scanned,
            "series `{}`: (title, works, editions, members)",
            scanned.0
        );
    }
    assert_eq!(
        open_proposals(&walked),
        raised,
        "the derive raises the proposals the scan raised"
    );
}

/// Every file and directory under `dir`, with its modified time, in path
/// order.
fn mtimes(dir: &Path) -> Vec<(PathBuf, std::time::SystemTime)> {
    let mut found = Vec::new();
    let mut todo = vec![dir.to_path_buf()];
    while let Some(next) = todo.pop() {
        for entry in std::fs::read_dir(&next).expect("lists a directory") {
            let path = entry.expect("an entry").path();
            let meta = std::fs::metadata(&path).expect("stats an entry");
            if meta.is_dir() {
                todo.push(path.clone());
            }
            found.push((path, meta.modified().expect("a modified time")));
        }
    }
    found.sort();
    found
}

/// A root that keeps documents, holding a work with a hand title that no
/// document on disk records yet, is the case a `Documents::Reconcile` derive
/// writes `<root>/.taiyaku/` for. `derive` writes nothing there and touches
/// no file under the root, and it walks nothing: a volume added since the
/// scan stays unrecorded.
#[test]
fn derive_reads_no_file_and_writes_none_under_a_root() {
    let dir = scratch("derive-writes-nothing");
    let tree = dir.join("library");
    derive_tree(&tree);
    let db = dir.join("library.db");
    command(&[
        "scan".into(),
        "--add".into(),
        tree.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("scans and derives");
    {
        let library = Library::open(&db).expect("open");
        let conn = library.conn();
        let work: i64 = conn
            .query_row("SELECT min(id) FROM work", [], |r| r.get(0))
            .expect("a work");
        let mut doc = taiyaku_library::librarydoc::of(&conn, work).expect("projects the work");
        doc.title = Some("A Hand-Set Title".to_string());
        taiyaku_library::librarydoc::apply(&conn, work, &doc).expect("applies the hand title");
        taiyaku_library::hand::save(&conn, work).expect("marks the work as owing a document");
    }
    command(&[
        "root".into(),
        "documents".into(),
        tree.display().to_string(),
        "on".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("turns documents on");
    let added = "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v03";
    std::fs::create_dir_all(tree.join(added)).expect("mkdir");
    std::fs::write(tree.join(added).join("000.jpg"), added.as_bytes()).expect("write page");
    let documents = tree.join(".taiyaku");
    assert!(
        !documents.exists(),
        "no document is on disk before the derive"
    );
    let before = mtimes(&tree);

    command(&["derive".into(), "--db".into(), db.display().to_string()]).expect("derives");

    assert!(
        !documents.exists(),
        "derive writes no document under the root"
    );
    assert_eq!(
        mtimes(&tree),
        before,
        "derive touches no file under the root"
    );
    let root = tree.canonicalize().expect("canonical");
    assert!(
        !recorded(&db, &root, added),
        "derive walks nothing, so the volume added since the scan is unrecorded"
    );
    let library = Library::open(&db).expect("open");
    let conn = library.conn();
    let titled: i64 = conn
        .query_row(
            "SELECT count(*) FROM work WHERE title = 'A Hand-Set Title'",
            [],
            |r| r.get(0),
        )
        .expect("counts");
    assert_eq!(titled, 1, "the derive keeps the hand title");
}

/// A bare word is refused, as `scan` refuses one, and the refusal gives the
/// usage.
#[test]
fn derive_refuses_a_path_argument() {
    let dir = scratch("derive-path-argument");
    let db = dir.join("library.db");
    let message = command(&[
        "derive".into(),
        "/srv/manga".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect_err("a bare path is a refusal");
    assert!(
        message.starts_with("library derive takes no arguments, and `/srv/manga` was given as one"),
        "{message}"
    );
    assert!(
        message.ends_with("usage: taiyaku library derive [--db PATH]"),
        "{message}"
    );
}

#[test]
fn derive_refuses_an_unknown_flag() {
    let dir = scratch("derive-bad-flag");
    let db = dir.join("library.db");
    let message = command(&[
        "derive".into(),
        "--root".into(),
        "/srv/manga".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect_err("an unknown flag is a refusal");
    assert_eq!(
        message,
        "library derive has no flag `--root`; its flags are --db"
    );
}

/// `--root PATH` scopes a run to one already-known root, leaving every other
/// root's own facts exactly as they were.
#[test]
fn scan_root_flag_scans_only_the_named_root() {
    let dir = scratch("scan-root-flag");
    let a = dir.join("root-a");
    let b = dir.join("root-b");
    std::fs::create_dir_all(a.join("Series/Series - v01")).expect("mkdir a");
    std::fs::write(a.join("Series/Series - v01/000.jpg"), b"page").expect("write a");
    std::fs::create_dir_all(&b).expect("mkdir b");
    let db = dir.join("library.db");

    command(&[
        "scan".into(),
        "--add".into(),
        a.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("adds and scans root a");
    command(&[
        "scan".into(),
        "--add".into(),
        b.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("adds root b, scanning both roots once");

    // Both roots gain something new that an unfiltered `scan` would record.
    std::fs::write(a.join("Series/Series - v01/001.jpg"), b"page").expect("write a2");
    std::fs::write(b.join("new.txt"), b"x").expect("write b2");

    command(&[
        "scan".into(),
        "--root".into(),
        b.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("scans only root b");

    let library = taiyaku_library::Library::open(&db).expect("open");
    let conn = library.conn();
    let a_has_new: i64 = conn
        .query_row(
            "SELECT count(*) FROM scan_entry WHERE rel_path = 'Series/Series - v01/001.jpg'",
            [],
            |r| r.get(0),
        )
        .expect("count");
    let b_has_new: i64 = conn
        .query_row(
            "SELECT count(*) FROM scan_entry WHERE rel_path = 'new.txt'",
            [],
            |r| r.get(0),
        )
        .expect("count");
    assert_eq!(
        a_has_new, 0,
        "--root b must not have scanned root a's new file"
    );
    assert_eq!(b_has_new, 1, "--root b must have scanned root b's new file");
}

/// A directory at `path` holding one file, and its canonical path.
fn a_dir(path: &Path) -> PathBuf {
    std::fs::create_dir_all(path).expect("mkdir");
    std::fs::write(path.join("placeholder.txt"), b"x").expect("write");
    path.canonicalize().expect("canonical")
}

/// `scan --add dir --no-derive` against `db`, under `--library` when one
/// is named.
fn scan_add(db: &Path, dir: &Path, library: Option<&str>) -> Result<(), String> {
    let mut args = vec![
        "scan".to_string(),
        "--add".to_string(),
        dir.display().to_string(),
    ];
    if let Some(name) = library {
        args.extend(["--library".to_string(), name.to_string()]);
    }
    args.extend([
        "--no-derive".to_string(),
        "--db".to_string(),
        db.display().to_string(),
    ]);
    command(&args)
}

/// Every library `db` holds with its directories, sorted.
fn libraries_and_dirs(db: &Path) -> Vec<(String, Vec<PathBuf>)> {
    let library = taiyaku_library::Library::open(db).expect("open");
    let conn = library.conn();
    let mut held: Vec<_> = taiyaku_library::libraries::list(&conn)
        .expect("lists")
        .into_iter()
        .map(|one| (one.name, one.dirs))
        .collect();
    held.sort();
    held
}

/// A store under `dir` where Manga holds `m` and Kids `m/kids`, each added
/// and walked by `scan --add`, and then a new file in each, `new-m.txt` and
/// `new-kids.txt`, which only a walk of that directory records under it.
/// Answers the store and the two directories.
fn nested_store(dir: &Path) -> (PathBuf, PathBuf, PathBuf) {
    let db = dir.join("library.db");
    let m = a_dir(&dir.join("m"));
    scan_add(&db, &m, Some("Manga")).expect("adds Manga's directory");
    let kids = a_dir(&m.join("kids"));
    scan_add(&db, &kids, Some("Kids")).expect("adds Kids' directory inside it");
    std::fs::write(m.join("new-m.txt"), b"x").expect("writes m's new file");
    std::fs::write(kids.join("new-kids.txt"), b"x").expect("writes m/kids' new file");
    (db, m, kids)
}

/// Whether the directory at `root` holds an entry for `rel_path`.
fn recorded(db: &Path, root: &Path, rel_path: &str) -> bool {
    let library = Library::open(db).expect("open");
    let conn = library.conn();
    conn.query_row(
        "SELECT count(*) FROM scan_entry e JOIN root r ON r.id = e.root_id
          WHERE r.path = ?1 AND e.rel_path = ?2",
        [root.display().to_string(), rel_path.to_string()],
        |r| r.get::<_, i64>(0),
    )
    .expect("counts")
        == 1
}

/// `scan --library NAME --no-derive` against `db`.
fn scan_library(db: &Path, name: &str) -> Result<(), String> {
    command(&[
        "scan".to_string(),
        "--library".to_string(),
        name.to_string(),
        "--no-derive".to_string(),
        "--db".to_string(),
        db.display().to_string(),
    ])
}

/// Spec §4's N and its decision 16: `scan --library Manga` walks
/// `m` and Kids' `m/kids` nested in it, each as its own root; `--library Kids`
/// walks `m/kids` alone; with `m` excluding `kids/`, `--library Manga` walks
/// `m` alone.
#[test]
fn scan_of_a_library_walks_every_directory_it_reaches() {
    let dir = scratch("scan-library-reach-manga");
    let (db, m, kids) = nested_store(&dir);
    scan_library(&db, "Manga").expect("scans Manga");
    assert!(recorded(&db, &m, "new-m.txt"), "m is walked");
    assert!(recorded(&db, &kids, "new-kids.txt"), "m/kids is walked");

    let dir = scratch("scan-library-reach-kids");
    let (db, m, kids) = nested_store(&dir);
    scan_library(&db, "Kids").expect("scans Kids");
    assert!(!recorded(&db, &m, "new-m.txt"), "m is not walked");
    assert!(recorded(&db, &kids, "new-kids.txt"), "m/kids is walked");

    let dir = scratch("scan-library-reach-excluded");
    let (db, m, kids) = nested_store(&dir);
    Library::open(&db)
        .expect("open")
        .conn()
        .execute(
            "UPDATE root SET exclude_globs = 'kids/' WHERE path = ?1",
            [m.display().to_string()],
        )
        .expect("excludes kids/ from Manga's directory");
    scan_library(&db, "Manga").expect("scans Manga");
    assert!(recorded(&db, &m, "new-m.txt"), "m is walked");
    assert!(
        !recorded(&db, &kids, "new-kids.txt"),
        "m/kids, which m excludes, is not"
    );
}

/// `--add` with no `--library` makes a library for the directory. A library
/// already called by the directory's name does not take it: the directory's
/// library is named by its whole path.
#[test]
fn scan_add_without_a_library_never_joins_one_already_held() {
    let dir = scratch("scan-add-own-library");
    let first = a_dir(&dir.join("one/Manga"));
    let second = a_dir(&dir.join("two/Manga"));
    let db = dir.join("library.db");

    scan_add(&db, &first, None).expect("adds the first directory");
    scan_add(&db, &second, None).expect("adds the second directory");

    let mut expected = vec![
        ("Manga".to_string(), vec![first]),
        (second.display().to_string(), vec![second]),
    ];
    expected.sort();
    assert_eq!(libraries_and_dirs(&db), expected);
}

/// The same where the library was named with `--library`: a directory called
/// what that library is called is not added to it.
#[test]
fn scan_add_without_a_library_does_not_join_the_library_its_dir_is_named_for() {
    let dir = scratch("scan-add-named-apart");
    let shelf = a_dir(&dir.join("shelf"));
    let volumes = a_dir(&dir.join("Volumes"));
    let db = dir.join("library.db");

    scan_add(&db, &shelf, Some("Volumes")).expect("adds the shelf as `Volumes`");
    scan_add(&db, &volumes, None).expect("adds the directory called Volumes");

    let mut expected = vec![
        ("Volumes".to_string(), vec![shelf]),
        (volumes.display().to_string(), vec![volumes]),
    ];
    expected.sort();
    assert_eq!(libraries_and_dirs(&db), expected);
}

/// `--add PATH --library NAME` files the directory under `NAME`, which is made
/// by the first such add and joined by the second.
#[test]
fn scan_add_with_a_library_files_the_dir_under_it() {
    let dir = scratch("scan-add-named");
    let volumes = a_dir(&dir.join("Volumes"));
    let chapters = a_dir(&dir.join("Chapters"));
    let db = dir.join("library.db");

    scan_add(&db, &volumes, Some("Manga")).expect("adds the first directory, making `Manga`");
    scan_add(&db, &chapters, Some("Manga")).expect("adds the second directory to `Manga`");

    assert_eq!(
        libraries_and_dirs(&db),
        vec![("Manga".to_string(), vec![volumes, chapters])]
    );
}

/// §8.1's refusal on one root — and an outright `scan_root` error, the same
/// shape — must not take the whole run down: the loop continues to the next
/// root rather than propagating. It must still fail the command's own exit
/// status, though, once every root has had its turn — the two are different
/// claims, and this test pins both: the good root's own row proves the loop
/// went on, the `Err` this returns proves the exit code did not.
#[test]
fn a_refused_root_does_not_stop_the_scan_of_the_others() {
    let dir = scratch("scan-refused-continues");
    let bad = dir.join("bad-root");
    let good = dir.join("good-root");
    std::fs::create_dir_all(bad.join("Series/Series - v01")).expect("mkdir bad");
    std::fs::write(bad.join("Series/Series - v01/000.jpg"), b"page").expect("write bad");
    std::fs::create_dir_all(&good).expect("mkdir good");
    let db = dir.join("library.db");

    command(&[
        "scan".into(),
        "--add".into(),
        bad.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("adds and scans the bad root while it still has files");
    command(&[
        "scan".into(),
        "--add".into(),
        good.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("adds the good root");

    // The bad root loses everything under it — indistinguishable from an
    // unmounted share — while the good root gains something new.
    std::fs::remove_dir_all(bad.join("Series")).expect("empty the bad root");
    std::fs::write(good.join("new.txt"), b"x").expect("write good");

    // Scoped to the bad root's own id, not a workspace total: the good
    // root's `new.txt` adds one row on its own, so a whole-table count could
    // pass even if the refusal had silently dropped exactly one of the bad
    // root's entries — this must watch the bad root, and only the bad root.
    let bad_root_id: i64 = {
        let library = taiyaku_library::Library::open(&db).expect("open");
        let conn = library.conn();
        conn.query_row(
            "SELECT id FROM root WHERE path = ?1",
            [bad.canonicalize().unwrap().to_string_lossy()],
            |r| r.get(0),
        )
        .expect("finds the bad root's row")
    };
    let before: i64 = {
        let library = taiyaku_library::Library::open(&db).expect("open");
        let conn = library.conn();
        conn.query_row(
            "SELECT count(*) FROM scan_entry WHERE root_id = ?1",
            [bad_root_id],
            |r| r.get(0),
        )
        .expect("count")
    };

    // The exit status follows §8.1's refusal — a run with one refused root is
    // not a quiet success, the same precedent `export_targets` sets for
    // "some of these failed".
    let err = command(&["scan".into(), "--db".into(), db.display().to_string()])
        .expect_err("a refused root must fail the command, not just print about it");
    assert!(
        err.contains("1 of 2"),
        "names how many of how many failed: {err}"
    );
    assert!(
        err.contains(&bad.canonicalize().unwrap().display().to_string()),
        "and which root: {err}"
    );

    let library = taiyaku_library::Library::open(&db).expect("open");
    let conn = library.conn();
    let after: i64 = conn
        .query_row(
            "SELECT count(*) FROM scan_entry WHERE root_id = ?1",
            [bad_root_id],
            |r| r.get(0),
        )
        .expect("count");
    assert_eq!(
        after, before,
        "the refused root's own entries must survive rather than being dropped"
    );
    let good_has_new: i64 = conn
        .query_row(
            "SELECT count(*) FROM scan_entry WHERE rel_path = 'new.txt'",
            [],
            |r| r.get(0),
        )
        .expect("count");
    assert_eq!(
        good_has_new, 1,
        "the good root must still have been scanned, despite the command's own failing exit"
    );
}

// -- root documents: the message is pure, the command hits a real database --

#[test]
fn documents_state_line_says_what_on_and_off_each_mean() {
    let path = Path::new("/some/root");

    let on = documents_state_line(path, true);
    assert!(on.contains("/some/root"), "{on}");
    assert!(on.contains("now keeps documents"), "{on}");
    assert!(
        on.contains("survives losing the database"),
        "says what `on` means: {on}"
    );
    assert!(
        on.contains("Nothing is written yet"),
        "says a scan is still needed, not that a file just appeared: {on}"
    );

    let off = documents_state_line(path, false);
    assert!(off.contains("/some/root"), "{off}");
    assert!(off.contains("no longer keeps documents"), "{off}");
    assert!(
        off.contains("database only"),
        "says what `off` means: {off}"
    );
    assert!(
        off.contains("does not delete"),
        "says an existing document on disk is left alone: {off}"
    );
}

/// A root this library already knows, by way of `scan --add` — the same
/// resolution `root_documents` itself relies on, so a test fixture and the
/// code under test agree on what "a known root" is.
fn a_scanned_root(name: &str) -> (taiyaku_read::test_support::TempDir, PathBuf, PathBuf) {
    let dir = scratch(name);
    let root_dir = dir.join("shelf");
    std::fs::create_dir_all(&root_dir).expect("mkdir");
    let db = dir.join("library.db");
    command(&[
        "scan".into(),
        "--add".into(),
        root_dir.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("adds the root");
    (dir, root_dir, db)
}

fn root_keeps_documents(db: &Path) -> bool {
    let library = taiyaku_library::Library::open(db).expect("open");
    let conn = library.conn();
    conn.query_row("SELECT keeps_documents FROM root", [], |r| r.get(0))
        .expect("reads the column")
}

#[test]
fn turning_documents_on_sets_the_column() {
    let (_dir, root_dir, db) = a_scanned_root("root-documents-on");
    assert!(
        !root_keeps_documents(&db),
        "migration 012's own default: off until asked"
    );

    command(&[
        "root".into(),
        "documents".into(),
        root_dir.display().to_string(),
        "on".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("turns documents on");

    assert!(root_keeps_documents(&db), "the column is now set");
}

#[test]
fn turning_documents_off_again_sets_it_back() {
    let (_dir, root_dir, db) = a_scanned_root("root-documents-off");
    command(&[
        "root".into(),
        "documents".into(),
        root_dir.display().to_string(),
        "on".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("turns documents on first");
    assert!(root_keeps_documents(&db), "on before it is off again");

    command(&[
        "root".into(),
        "documents".into(),
        root_dir.display().to_string(),
        "off".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("turns documents off again");

    assert!(!root_keeps_documents(&db), "the column is set back");
}

#[test]
fn a_path_matching_no_known_root_is_an_error_naming_the_path() {
    let dir = scratch("root-documents-unknown");
    let db = dir.join("library.db");
    let elsewhere = dir.join("elsewhere");
    std::fs::create_dir_all(&elsewhere).expect("mkdir");

    let err = command(&[
        "root".into(),
        "documents".into(),
        elsewhere.display().to_string(),
        "on".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .unwrap_err();
    assert!(
        err.contains(&elsewhere.canonicalize().unwrap().display().to_string()),
        "{err}"
    );
}

#[test]
fn a_path_that_does_not_exist_is_refused_naming_it_exactly_as_typed() {
    let dir = scratch("root-documents-nonexistent");
    let db = dir.join("library.db");

    let err = command(&[
        "root".into(),
        "documents".into(),
        "/does/not/exist".into(),
        "on".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .unwrap_err();
    assert!(err.contains("/does/not/exist"), "{err}");
}

#[test]
fn root_with_no_subcommand_or_an_unknown_one_lists_documents() {
    let err = command(&["root".to_string()]).unwrap_err();
    assert!(err.contains("documents"), "{err}");

    let err = command(&["root".to_string(), "bogus".to_string()]).unwrap_err();
    assert!(err.contains("`bogus`"), "{err}");
    assert!(err.contains("documents"), "{err}");
}

// -- rules: --export / --import, tested directly like import/export above --

#[test]
fn rules_refuses_an_unknown_flag() {
    let err = rules(&["--bogus".to_string()]).unwrap_err();
    assert!(err.contains("--bogus"), "{err}");
}

#[test]
fn rules_refuses_export_and_import_together() {
    let err = rules(&[
        "--export".to_string(),
        "--import".to_string(),
        "x.json".to_string(),
    ])
    .unwrap_err();
    assert!(err.contains("--export"), "{err}");
    assert!(err.contains("--import"), "{err}");
}

#[test]
fn rules_import_replaces_the_existing_rule_set() {
    let root = scratch("rules-import");
    let db = root.join("library.db");
    let file = root.join("rules.json");
    std::fs::write(
        &file,
        r#"[{"ordinal": 1, "enabled": true, "root_path": null, "kind": "prefix",
             "pattern": "", "match_on": "path", "set_edition_key": null,
             "set_kind": null, "set_language": null,
             "set_series": "One Series For Everything", "note": null}]"#,
    )
    .expect("write fixture");

    // Opening once seeds the defaults through the migrations, so the
    // import below has something real to replace.
    drop(Library::open(&db).expect("opens and seeds the defaults"));

    let args = [
        "--import".to_string(),
        file.to_str().unwrap().to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ];
    rules(&args).expect("imports");

    let library = Library::open(&db).expect("reopens");
    let conn = library.conn();
    let count: i64 = conn
        .query_row("SELECT count(*) FROM rule", [], |r| r.get(0))
        .expect("count");
    assert_eq!(
        count, 1,
        "the import replaced the seeded defaults with the one imported rule"
    );
    let series: String = conn
        .query_row("SELECT set_series FROM rule", [], |r| r.get(0))
        .expect("reads the imported rule");
    assert_eq!(series, "One Series For Everything");
}

// -- proposals: I3, the surface a person can actually reach ----------------

/// A database holding exactly one open `edition-of` proposal, reached
/// through the real `scan` subcommand rather than the library crate's own
/// internals — this module's tests are about the CLI surface over
/// `taiyaku_library::proposals`, not about proposals.rs's own scoring, which
/// is `taiyaku_library::proposals::tests`' job. The tree is the same shape
/// `library_with_two_suffixed_series` there scans, each volume of its own
/// bytes: the same bytes twice under one directory are one file and a spare.
fn db_with_one_open_proposal(tag: &str) -> (taiyaku_read::test_support::TempDir, PathBuf) {
    let root = scratch(tag);
    let tree = root.join("library");
    let base = tree
        .join("Go-Toubun no Hanayome")
        .join("Go-Toubun no Hanayome - v01");
    let colour = tree
        .join("Go-Toubun no Hanayome - Full Color Edition")
        .join("Go-Toubun no Hanayome - Full Color Edition - v01");
    std::fs::create_dir_all(&base).expect("mkdir base");
    std::fs::create_dir_all(&colour).expect("mkdir colour");
    std::fs::write(base.join("000.jpg"), b"base page").expect("write base page");
    std::fs::write(colour.join("000.jpg"), b"colour page").expect("write colour page");

    let db = root.join("library.db");
    command(&[
        "scan".to_string(),
        "--add".to_string(),
        tree.display().to_string(),
        "--db".to_string(),
        db.display().to_string(),
    ])
    .expect("scans and derives, which raises the one proposal");
    (root, db)
}

#[test]
fn proposal_line_formats_id_kind_score_and_reason() {
    let proposal = taiyaku_library::proposals::Proposal {
        id: 7,
        kind: "edition-of".to_string(),
        subject_id: 2,
        target_id: Some(1),
        score: 2.0,
        reason: "\"X - Full Color\" may be the \"Full Color\" edition of \"X\"".to_string(),
        state: "open".to_string(),
        created_rule_id: None,
    };
    assert_eq!(
        proposal_line(&proposal),
        "7 [edition-of] score=2.0: \"X - Full Color\" may be the \"Full Color\" edition of \"X\""
    );
}

#[test]
fn proposals_refuses_an_unknown_flag() {
    let err = proposals(&["--bogus".to_string()]).unwrap_err();
    assert!(err.contains("--bogus"), "{err}");
}

#[test]
fn proposals_refuses_more_than_one_action_at_once() {
    let err = proposals(&[
        "--accept".to_string(),
        "1".to_string(),
        "--dismiss".to_string(),
        "2".to_string(),
    ])
    .unwrap_err();
    // The exact string, not a substring: this message is built from a
    // `\`-continued literal, and `cargo fmt` has a real quirk of baking
    // stripped indentation into a merged continuation as literal spaces
    // (`proposals.rs`'s own comment on the analogous case in `accept_with`
    // records the same trap). An exact match is what would catch that; a
    // `.contains("--accept")` check would not.
    assert_eq!(
        err,
        "library proposals takes at most one of --accept, --dismiss, --unaccept or --reopen at a \
         time"
    );

    // `--reopen` counts as an action too: beside any other one it is refused
    // rather than whichever arm runs first silently winning. **`--db` names a
    // scratch path**, unlike the call above: without it a version that did
    // not count `--reopen` would get as far as `resolve_db_path`, whose
    // default is the real library under `XDG_DATA_HOME`.
    let dir = scratch("proposals-two-actions");
    let err = proposals(&[
        "--dismiss".to_string(),
        "1".to_string(),
        "--reopen".to_string(),
        "2".to_string(),
        "--db".to_string(),
        dir.join("library.db").to_str().unwrap().to_string(),
    ])
    .unwrap_err();
    assert!(
        err.starts_with("library proposals takes at most one of"),
        "{err}"
    );
}

#[test]
fn proposals_refuses_an_id_that_will_not_parse() {
    let dir = scratch("proposals-bad-id");
    let db = dir.join("absent").join("library.db");
    for action in ["--accept", "--dismiss", "--unaccept", "--reopen"] {
        let err = proposals(&[
            action.to_string(),
            "not-a-number".to_string(),
            "--db".to_string(),
            db.to_str().unwrap().to_string(),
        ])
        .unwrap_err();
        assert_eq!(
            err, "`not-a-number` is not a proposal id (a whole number)",
            "{action}"
        );
        assert!(!db.exists(), "{action}: a database was made");
        assert!(
            !db.parent().unwrap().exists(),
            "{action}: the refusal must come before a database is ever opened, or its \
             directory made"
        );
    }
}

/// One side of a suggestion as its line reads it: what the line leaves out is
/// filled with what no assertion could take for what it shows.
fn suggested_side(
    series: &str,
    volume: Option<f64>,
    volume_end: Option<f64>,
    key: &str,
) -> suggestions::Side {
    suggestions::Side {
        sha256: "left-out-digest".to_string(),
        work_id: 901,
        slug: "left-out-slug".to_string(),
        series: series.to_string(),
        volume,
        volume_end,
        key: key.to_string(),
        kind: Some("left-out-kind".to_string()),
        path: "/left/out.cbz".to_string(),
        pages: 902,
        slots: 903,
    }
}

fn suggested(v: f64, a: suggestions::Side, b: suggestions::Side) -> suggestions::VolumeSuggestion {
    suggestions::VolumeSuggestion {
        id: 12,
        v,
        long_paired: 904,
        a,
        b,
        decided_at: None,
        in_effect: false,
    }
}

#[test]
fn suggestion_line_names_both_sides_and_the_score() {
    let line = |a, b| suggestion_line(&suggested(0.742, a, b), suggestions::Listing::Open, None);
    assert_eq!(
        line(
            suggested_side("Oshinoko", Some(3.0), None, "ja"),
            suggested_side("Oshi no Ko", Some(3.0), None, "en"),
        ),
        "m12 [align volume] V=0.74: Oshinoko v03 (ja) ⇄ Oshi no Ko v03 (en)"
    );
    // A range book, a volume between two, and a file whose work lost its
    // volume after it was decided.
    assert_eq!(
        line(
            suggested_side("Oshinoko", Some(1.0), Some(3.0), "ja"),
            suggested_side("Oshi no Ko", Some(10.5), None, "en"),
        ),
        "m12 [align volume] V=0.74: Oshinoko v01-03 (ja) ⇄ Oshi no Ko v10.5 (en)"
    );
    assert_eq!(
        line(
            suggested_side("Oshinoko", None, None, "ja"),
            suggested_side("Oshi no Ko", Some(3.0), None, "en"),
        ),
        "m12 [align volume] V=0.74: Oshinoko (ja) ⇄ Oshi no Ko v03 (en)"
    );
}

/// Only Accepted says it: an open pair and a dismissed one are apart by what
/// lists them.
#[test]
fn suggestion_line_says_whether_an_accept_is_in_effect() {
    let said = |listing, in_effect| {
        let suggestion = suggestions::VolumeSuggestion {
            in_effect,
            ..suggested(
                0.7,
                suggested_side("Oshinoko", Some(3.0), None, "ja"),
                suggested_side("Oshi no Ko", Some(3.0), None, "en"),
            )
        };
        suggestion_line(&suggestion, listing, None)
            .strip_prefix("m12 [align volume] V=0.70: Oshinoko v03 (ja) ⇄ Oshi no Ko v03 (en)")
            .expect("the line of any listing first")
            .to_string()
    };
    assert_eq!(said(suggestions::Listing::Accepted, true), " · in effect");
    assert_eq!(
        said(suggestions::Listing::Accepted, false),
        " · not in effect"
    );
    for listing in [suggestions::Listing::Open, suggestions::Listing::Dismissed] {
        assert_eq!(said(listing, false), "", "{listing:?}");
    }
}

/// The words the web's collapsed row says it in (`cannotApply` in
/// `web/src/alignSuggestions.ts`), so a suggestion reads alike in both.
#[test]
fn suggestion_line_says_what_an_accept_cannot_apply() {
    let line = |refused| {
        suggestion_line(
            &suggested(
                0.7,
                suggested_side("Oshinoko", Some(3.0), None, "ja"),
                suggested_side("Oshi no Ko", Some(3.0), None, "en"),
            ),
            suggestions::Listing::Open,
            refused,
        )
    };
    for (why, words) in [
        (Refusal::KeyTaken, "edition key taken"),
        (Refusal::HeldByRule, "held by a rule"),
        (Refusal::HeldByHand, "held by hand"),
        (Refusal::Split, "kept apart by a Split"),
        (Refusal::PartOfACopy, "part of a copy in several files"),
    ] {
        assert_eq!(
            line(Some(why)),
            format!("{} · cannot apply: {words}", line(None)),
            "{why:?}"
        );
    }
}

#[test]
fn move_line_names_the_file_and_both_its_places() {
    let place = |series: Option<&str>, work: &str, edition: &str| Placement {
        series_id: None,
        series: series.map(str::to_string),
        work: work.to_string(),
        edition: edition.to_string(),
    };
    assert_eq!(
        move_line(&suggestions::Moved {
            path: "/raw/Oshinoko v03.cbz".to_string(),
            before: place(None, "oshinoko-v03", "ja"),
            after: place(Some("Oshi no Ko"), "oshi-no-ko-v03", "ja-2"),
            volume: Some(3.0),
            volume_end: None,
        }),
        "  /raw/Oshinoko v03.cbz: oshinoko-v03 / ja -> Oshi no Ko / oshi-no-ko-v03 / ja-2"
    );
}

#[test]
fn withheld_accept_gives_the_reason_where_there_is_one() {
    let withheld = |reason: Option<&str>, moves_again: bool| {
        let preview = suggestions::Preview {
            moves: Vec::new(),
            reason: reason.map(str::to_owned),
            stranded: Vec::new(),
            moves_again,
        };
        withheld_accept(12, &preview)
    };
    assert_eq!(
        withheld(Some("a Split keeps these files apart"), false),
        "align suggestion m12 would change nothing in the library as it is: \
         a Split keeps these files apart"
    );
    assert_eq!(
        withheld(None, false),
        "align suggestion m12 would change nothing in the library as it is"
    );
    assert_eq!(
        withheld(Some("it would keep moving files"), true),
        "align suggestion m12 is not accepted: it would keep moving files"
    );
}

/// `proposals` with `flags` is refused with `why`, before a database is made at
/// the path it is given or the directory that would hold one.
fn refused_before_the_library_opens(dir: &Path, flags: &[&str], why: &str) {
    let db = dir.join("absent").join("library.db");
    let mut args: Vec<String> = flags.iter().map(ToString::to_string).collect();
    args.extend(["--db".to_string(), db.to_str().unwrap().to_string()]);
    assert_eq!(proposals(&args).unwrap_err(), why, "{flags:?}");
    assert!(
        !db.parent().unwrap().exists(),
        "{flags:?}: the refusal must come before a database is opened, or its directory made"
    );
}

/// A suggestion's V runs to 1 and a proposal's score to 3, so one threshold
/// cannot narrow both. Refused for a score that would not parse too, which
/// shows the flag is judged before its value.
#[test]
fn proposals_refuses_min_score_beside_align() {
    let dir = scratch("proposals-align-min-score");
    for score in ["0.7", "abc"] {
        for listing in [&["--align"][..], &["--align", "--accepted"]] {
            let mut flags = listing.to_vec();
            flags.extend(["--min-score", score]);
            refused_before_the_library_opens(
                &dir,
                &flags,
                "library proposals --min-score only narrows a listing of proposals, so it cannot \
                 be given with --align",
            );
        }
    }
}

#[test]
fn proposals_refuses_align_beside_an_action() {
    let dir = scratch("proposals-align-action");
    for action in ["--accept", "--dismiss", "--unaccept", "--reopen"] {
        for id in ["12", "m12"] {
            refused_before_the_library_opens(
                &dir,
                &["--align", action, id],
                "library proposals --align only lists, so it cannot be given with --accept, \
                 --dismiss, --unaccept or --reopen",
            );
        }
    }
}

/// An id that starts with `m` was meant for a suggestion, so its refusal says
/// what one looks like; O784's sentence stays every other argument's.
#[test]
fn proposals_refuses_a_suggestion_id_that_will_not_parse() {
    let dir = scratch("proposals-bad-suggestion-id");
    for action in ["--accept", "--dismiss", "--unaccept", "--reopen"] {
        for id in ["m1.5", "mx", "m", "m-1", "m+1", "m99999999999999999999"] {
            refused_before_the_library_opens(
                &dir,
                &[action, id],
                &format!("`{id}` is not a suggestion id (m and a whole number)"),
            );
        }
        refused_before_the_library_opens(
            &dir,
            &[action, "12m"],
            "`12m` is not a proposal id (a whole number)",
        );
    }
}

#[test]
fn proposals_lists_the_one_open_proposal_the_scan_raised() {
    let (_root, db) = db_with_one_open_proposal("proposals-list");
    // No action flag: the default is listing, and it must reach the real
    // proposal `scan` raised — not merely succeed.
    proposals(&["--db".to_string(), db.to_str().unwrap().to_string()]).expect("lists");

    let library = Library::open(&db).expect("reopens");
    let conn = library.conn();
    let open = taiyaku_library::proposals::open(&conn, 0.0).expect("open");
    assert_eq!(open.len(), 1, "{open:?}");
    assert_eq!(open[0].kind, "edition-of");
}

/// `--min-score` above the one proposal's own score must still succeed —
/// an empty inbox is not a refusal — and leave the proposal exactly as it
/// was, still open.
#[test]
fn proposals_with_min_score_above_everything_still_succeeds() {
    let (_root, db) = db_with_one_open_proposal("proposals-min-score-empty");
    proposals(&[
        "--min-score".to_string(),
        "999".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .expect("an empty-at-this-threshold inbox is not a refusal");

    let library = Library::open(&db).expect("reopens");
    let conn = library.conn();
    let open = taiyaku_library::proposals::open(&conn, 0.0).expect("open");
    assert_eq!(open.len(), 1, "the proposal itself is untouched by listing");
}

#[test]
fn proposals_min_score_refuses_a_value_that_will_not_parse() {
    let dir = scratch("proposals-min-score-bad");
    let db = dir.join("library.db");
    let err = proposals(&[
        "--min-score".to_string(),
        "not-a-number".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .unwrap_err();
    assert!(err.contains("not-a-number"), "{err}");
    assert!(
        !db.exists(),
        "the refusal must come before a database is ever opened"
    );
}

#[test]
fn proposals_accept_writes_a_rule_and_the_cli_surface_reaches_it() {
    let (_root, db) = db_with_one_open_proposal("proposals-accept");
    let library = Library::open(&db).expect("reopens");
    let id = {
        let conn = library.conn();
        taiyaku_library::proposals::open(&conn, 0.0)
            .expect("open")
            .remove(0)
            .id
    };
    drop(library);

    proposals(&[
        "--accept".to_string(),
        id.to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .expect("accepts through the CLI surface, not just the library crate directly");

    let library = Library::open(&db).expect("reopens");
    let conn = library.conn();
    let rules: i64 = conn
        .query_row("SELECT count(*) FROM rule WHERE ordinal > 6", [], |r| {
            r.get(0)
        })
        .expect("count");
    assert_eq!(rules, 1, "the accept must have actually written a rule");
    let state: String = conn
        .query_row("SELECT state FROM proposal WHERE id = ?1", [id], |r| {
            r.get(0)
        })
        .expect("state");
    assert_eq!(state, "accepted");
}

#[test]
fn proposals_dismiss_and_unaccept_reach_the_library_crate() {
    let (_root, db) = db_with_one_open_proposal("proposals-dismiss-unaccept");
    let library = Library::open(&db).expect("reopens");
    let id = {
        let conn = library.conn();
        taiyaku_library::proposals::open(&conn, 0.0)
            .expect("open")
            .remove(0)
            .id
    };
    drop(library);

    proposals(&[
        "--dismiss".to_string(),
        id.to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .expect("dismisses");
    {
        let library = Library::open(&db).expect("reopens");
        let conn = library.conn();
        let state: String = conn
            .query_row("SELECT state FROM proposal WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .expect("state");
        assert_eq!(state, "dismissed");
    }

    // Un-accepting a dismissed (never accepted) proposal is a refusal —
    // `proposals::unaccept`'s own contract — which is exactly the kind of
    // thing this surface must not swallow either.
    let err = proposals(&[
        "--unaccept".to_string(),
        id.to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .unwrap_err();
    assert!(err.contains("no accepted rule"), "{err}");
}

/// A dismiss the library refuses reaches this command's error **word for
/// word**, and writes nothing.
///
/// `proposals::dismiss` answers "un-accept it first" as a refusal —
/// `Ok(Offer::Refused(why))` (O70) — so `proposals` turns it back into its own
/// `Err`, which `main` prints and exits 1 on. Equal rather than `contains`,
/// because a refusal reworded on its way out would still contain the phrase.
#[test]
fn proposals_dismiss_surfaces_the_accepted_refusal_unreworded() {
    let (_root, db) = db_with_one_open_proposal("proposals-dismiss-accepted");
    let library = Library::open(&db).expect("reopens");
    let id = {
        let conn = library.conn();
        taiyaku_library::proposals::open(&conn, 0.0)
            .expect("open")
            .remove(0)
            .id
    };
    drop(library);
    let db_arg = db.to_str().unwrap().to_string();

    proposals(&[
        "--accept".to_string(),
        id.to_string(),
        "--db".to_string(),
        db_arg.clone(),
    ])
    .expect("accepts");
    let err = proposals(&[
        "--dismiss".to_string(),
        id.to_string(),
        "--db".to_string(),
        db_arg,
    ])
    .unwrap_err();

    assert_eq!(
        err,
        format!("proposal {id} is accepted — un-accept it first, then dismiss")
    );
    let library = Library::open(&db).expect("reopens");
    let conn = library.conn();
    let state: String = conn
        .query_row("SELECT state FROM proposal WHERE id = ?1", [id], |r| {
            r.get(0)
        })
        .expect("state");
    assert_eq!(state, "accepted", "a refused dismiss changes nothing");
}

/// `--reopen` takes a dismissal back through the library crate (O72), and a
/// reopen the library refuses reaches this command's error **word for word**,
/// writing nothing.
#[test]
fn proposals_reopen_reaches_the_library_crate_and_surfaces_its_refusal_unreworded() {
    let (_root, db) = db_with_one_open_proposal("proposals-reopen");
    let library = Library::open(&db).expect("reopens");
    let id = {
        let conn = library.conn();
        taiyaku_library::proposals::open(&conn, 0.0)
            .expect("open")
            .remove(0)
            .id
    };
    drop(library);
    let db_arg = db.to_str().unwrap().to_string();
    let state = || -> String {
        let library = Library::open(&db).expect("reopens");
        let conn = library.conn();
        conn.query_row("SELECT state FROM proposal WHERE id = ?1", [id], |r| {
            r.get(0)
        })
        .expect("state")
    };

    proposals(&[
        "--dismiss".to_string(),
        id.to_string(),
        "--db".to_string(),
        db_arg.clone(),
    ])
    .expect("dismisses");
    assert_eq!(state(), "dismissed");

    proposals(&[
        "--reopen".to_string(),
        id.to_string(),
        "--db".to_string(),
        db_arg.clone(),
    ])
    .expect("reopens");
    assert_eq!(state(), "open");

    let err = proposals(&[
        "--reopen".to_string(),
        id.to_string(),
        "--db".to_string(),
        db_arg,
    ])
    .unwrap_err();
    assert_eq!(
        err,
        format!("proposal {id} is `open`, not dismissed — only a dismissal can be reopened")
    );
    assert_eq!(state(), "open", "a refused reopen changes nothing");
}

/// A bare path handed to a command that takes none is refused by name, not
/// ignored.
///
/// Ignoring it would make `taiyaku library scan /srv/manga` scan every root
/// the library already knows and say nothing at all about the path — a
/// plausible-looking success for a directory that was never touched. The same
/// for `library rules` and `library proposals`, whose arguments are a flag
/// and an id respectively.
///
/// The refusal names what the caller probably meant, because "takes no
/// arguments" on its own does not tell someone holding a path what to type.
#[test]
fn scan_rules_and_proposals_refuse_a_bare_argument_rather_than_ignoring_it() {
    let dir = scratch("positional-refusals");
    let db = dir.join("library.db");

    let message = command(&[
        "scan".into(),
        "/srv/manga".into(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect_err("a bare path is a refusal");
    assert!(message.contains("/srv/manga"), "{message}");
    assert!(
        message.contains("--add"),
        "names how a path gets in: {message}"
    );

    let message = rules(&["rules.json".to_string()]).unwrap_err();
    assert!(message.contains("rules.json"), "{message}");
    assert!(message.contains("--import"), "{message}");

    let message = proposals(&["7".to_string()]).unwrap_err();
    assert!(message.contains('7'), "{message}");
    assert!(message.contains("--accept"), "{message}");
}

/// The value of a flag is not a bare argument. Without the `with_values`
/// list, `--db /tmp/x.db` would refuse itself on its own path and every
/// command in this module would stop working — so this is the guard rail on
/// the refusal above rather than a second feature.
#[test]
fn a_flags_own_value_is_not_mistaken_for_a_bare_argument() {
    let dir = scratch("positional-flag-values");
    let db = dir.join("library.db");
    let tree = dir.join("library");
    std::fs::create_dir_all(tree.join("Series/Series - v01")).expect("mkdir");
    std::fs::write(tree.join("Series/Series - v01/000.jpg"), b"page").expect("page");

    command(&[
        "scan".into(),
        "--add".into(),
        tree.display().to_string(),
        "--db".into(),
        db.display().to_string(),
    ])
    .expect("a path given as --add's value is that flag's value, not a stray word");
}

/// **`--in-place` writes over a reader's own files, and there is exactly one
/// reader those files belong to.**
///
/// Combined with `--user`, it is refused rather than made user-aware, which
/// would need a migration and would still leave "whose files are these"
/// unanswered. `--dir` exports anybody's state anywhere, which is what the
/// refusal points at.
#[test]
fn exporting_another_reader_in_place_is_refused_and_names_the_way_out() {
    let root = scratch("export-user-in-place");
    let db = root.join("unused.db");
    let err = export(&[
        "some-work".to_string(),
        "--in-place".to_string(),
        "--user".to_string(),
        "bob".to_string(),
        "--db".to_string(),
        db.to_str().unwrap().to_string(),
    ])
    .unwrap_err();
    assert!(err.contains("--in-place"), "{err}");
    assert!(err.contains("--user"), "{err}");
    assert!(
        err.contains("--dir"),
        "the refusal must name the flag that does what was wanted: {err}"
    );
    assert!(
        !err.contains("delete"),
        "an in-place export deletes nothing, so the refusal must not say it does: {err}"
    );
    assert!(
        !db.exists(),
        "the refusal must come before a database is ever opened"
    );
}

/// `taiyaku library backup` writes a real, openable snapshot into the
/// directory the server will look in, and `--keep` prunes what it displaced.
///
/// **One invocation, not two.** A backup refuses a name already taken, and
/// the name carries a whole-second timestamp, so two runs inside the same
/// second collide — which is `backup.rs`'s deliberate refusal rather than a
/// defect, and is exactly what a second command call here would test by
/// accident. The two older backups are minted by hand instead, so the one run
/// exercises take-then-prune the way a cron entry does.
#[test]
fn backup_writes_a_snapshot_beside_the_database_and_keep_prunes() {
    let dir = scratch("backup-command");
    let db = dir.join("library.db");
    taiyaku_library::Library::open(&db).expect("creates the library");

    let into = taiyaku_library::backup::directory_for(&db);
    std::fs::create_dir_all(&into).expect("creates the backup directory");
    let decoys: Vec<String> = ["01", "02"]
        .iter()
        .map(|day| {
            let name = format!("library-202601{day}T000000Z.db");
            std::fs::write(into.join(&name), b"x").expect("writes an older backup");
            name
        })
        .collect();

    crate::library::command(&[
        "backup".to_string(),
        "--db".to_string(),
        db.to_string_lossy().into_owned(),
        "--keep".to_string(),
        "1".to_string(),
    ])
    .expect("takes a backup and prunes");

    let left = taiyaku_library::backup::list(&into).expect("lists");
    assert_eq!(
        left.len(),
        1,
        "--keep 1 leaves exactly the newest: {left:?}"
    );
    // **Named against the decoys, not against a year.** A name check on a year,
    // such as `starts_with("2026")`, would fail every run from 2027 onward.
    assert!(
        !decoys.contains(&left[0].name),
        "the survivor is the one this run took, not a hand-minted decoy: {left:?}"
    );
    taiyaku_library::Library::open(&into.join(&left[0].name)).expect("the backup opens");

    let _ = std::fs::remove_dir_all(&dir);
}

/// `--keep` that is not a number is the caller's mistake and says so, rather
/// than silently pruning nothing.
#[test]
fn backup_refuses_a_keep_that_is_not_a_number() {
    let dir = scratch("backup-keep");
    let db = dir.join("library.db");
    taiyaku_library::Library::open(&db).expect("creates the library");

    let why = crate::library::command(&[
        "backup".to_string(),
        "--db".to_string(),
        db.to_string_lossy().into_owned(),
        "--keep".to_string(),
        "some".to_string(),
    ])
    .expect_err("refuses");
    assert!(why.contains("--keep"), "{why}");

    let _ = std::fs::remove_dir_all(&dir);
}

/// A kept rule 1 named on a test's report: id and position differ, so a line
/// that printed the id where the position goes fails.
fn kept_rule_one(enabled: bool) -> taiyaku_library::rules::KeptSeedRule {
    taiyaku_library::rules::KeptSeedRule {
        id: 1,
        position: 3,
        name: "series from my first directory".to_owned(),
        enabled,
    }
}

/// A kept rule 1 gets a line of its own under the counts: a standing fact
/// about the rules, not a count of this derive, named by its position and
/// name, saying it is kept and, when it is off, that it is off. It says
/// nothing of where the directory rule sits, which a drag can change.
#[test]
fn derive_summary_names_a_kept_rule_1_on_a_line_of_its_own() {
    let mut report = derive_report();
    report.kept_seed_rule = Some(kept_rule_one(true));
    let on = derive_summary(&report, 0);
    report.kept_seed_rule = Some(kept_rule_one(false));
    let off = derive_summary(&report, 0);

    assert_eq!(
        on,
        "derived 0 series, 0 works, 0 editions, 0 members; 0 proposal(s) raised\n\
         Rule 3, `series from my first directory`, is your own version of the seeded rule \
         that took the series from the first directory under the root, so it is kept."
    );
    assert_eq!(
        off,
        "derived 0 series, 0 works, 0 editions, 0 members; 0 proposal(s) raised\n\
         Rule 3, `series from my first directory`, is your own version of the seeded rule \
         that took the series from the first directory under the root, so it is kept. It is \
         off."
    );
}

#[test]
fn derive_summary_says_nothing_of_a_kept_rule_1_when_none_was_kept() {
    assert_eq!(
        derive_summary(&derive_report(), 0),
        "derived 0 series, 0 works, 0 editions, 0 members; 0 proposal(s) raised"
    );
}
