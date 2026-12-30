use super::*;
use rusqlite::OptionalExtension as _;

#[test]
fn migrating_twice_is_a_no_op() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("first migration");
    migrate(&conn).expect("second migration is a no-op");
}

/// A database written by a newer build is refused rather than opened, because
/// an older binary cannot know what it would be dropping.
#[test]
fn a_future_schema_version_is_refused_and_says_so() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("first migration");
    conn.execute(
        "UPDATE meta SET value = '99' WHERE key = 'schema_version'",
        [],
    )
    .expect("forcing a future version");

    let refused = migrate(&conn).expect_err("a future version must be refused");
    assert!(
        refused.contains("99"),
        "the message names the version found: {refused}"
    );
    assert!(
        refused.contains("newer taiyaku"),
        "the message says what that means: {refused}"
    );
}

/// A corrupted version must not read as "fresh". Treating it as 0 would apply
/// migration 1 over a populated database, which fails part-way and leaves the
/// version still wrong.
#[test]
fn an_unparseable_schema_version_is_refused_rather_than_read_as_zero() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("first migration");
    conn.execute(
        "UPDATE meta SET value = 'one' WHERE key = 'schema_version'",
        [],
    )
    .expect("corrupting the version");

    let refused = migrate(&conn).expect_err("an unparseable version must be refused");
    assert!(
        refused.contains("one"),
        "the message names what it found: {refused}"
    );
}

/// **A migration that fails part-way must leave nothing behind, and the
/// database must still be openable afterwards.**
///
/// `execute_batch` opens no transaction of its own: every statement in the
/// file autocommits as it runs, so a failure at statement *n* leaves
/// statements 1..n committed. The version row is not advanced — which sounds
/// like the safe half, and is what makes the outcome unrecoverable rather
/// than merely untidy: the next open re-runs the same migration from
/// statement one, over tables that already exist, and fails there forever.
/// That is precisely the state `migrate`'s own refusal message says it will
/// not create.
///
/// Asserted here in both halves: nothing from the failed migration survives,
/// **and** a corrected migration then applies to the same connection.
#[test]
fn a_migration_that_fails_part_way_leaves_no_trace_and_can_be_retried() {
    let conn = Connection::open_in_memory().expect("in-memory connection");

    let refused = migrate_with(
        &conn,
        &[Migration::Sql(
            "CREATE TABLE early (x); CREATE TABLE early (x);",
        )],
    )
    .expect_err("the repeated CREATE must fail");
    assert!(
        refused.contains("applying schema version 1"),
        "the message names the version it was applying: {refused}"
    );

    let names = table_names(&conn);
    assert!(
        !names.contains(&"early".to_string()),
        "the statement that ran before the failure must have rolled back: {names:?}"
    );
    let version: Option<String> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'schema_version'",
            [],
            |row| row.get(0),
        )
        .optional()
        .expect("reading the version");
    assert_eq!(
        version, None,
        "a migration that did not apply must not have recorded a version"
    );

    migrate_with(&conn, &[Migration::Sql("CREATE TABLE early (x);")])
        .expect("the same database migrates once the migration is corrected");
}

/// A Rust pass is applied inside its migration's transaction, as SQL is: what
/// it wrote before refusing rolls back, and the version stays where it was.
#[test]
fn a_pass_that_fails_leaves_the_store_at_its_version() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &[Migration::Sql("CREATE TABLE a (x);")])
        .expect("the database is at version 1");

    let refused = migrate_with(
        &conn,
        &[
            Migration::Sql("CREATE TABLE a (x);"),
            Migration::Pass(|c| {
                c.execute("INSERT INTO a VALUES (1)", [])
                    .map_err(|e| e.to_string())?;
                Err("refused".into())
            }),
        ],
    )
    .expect_err("the pass refuses");
    assert!(
        refused.contains("applying schema version 2") && refused.contains("refused"),
        "the message names the version and the pass's reason: {refused}"
    );

    let rows: i64 = conn
        .query_row("SELECT COUNT(*) FROM a", [], |row| row.get(0))
        .expect("counting a's rows");
    assert_eq!(rows, 0, "the row the pass wrote rolled back with it");
    assert_eq!(version(&conn).expect("reading the version"), 1);
}

/// An older database's migrations each commit on their own, so the version
/// names exactly what is on disk: from version 1, migration 2's table stays,
/// migration 3's does not, and the version sits at 2 rather than at 1 or 3.
#[test]
fn an_older_database_keeps_each_migration_that_committed_before_a_later_one_failed() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &[Migration::Sql("CREATE TABLE first (x);")])
        .expect("the database is at version 1");

    let refused = migrate_with(
        &conn,
        &[
            Migration::Sql("CREATE TABLE first (x);"),
            Migration::Sql("CREATE TABLE second (x);"),
            Migration::Sql("CREATE TABLE third (x); CREATE TABLE third (x);"),
        ],
    )
    .expect_err("migration 3 must fail");
    assert!(
        refused.contains("applying schema version 3"),
        "the message names the version that failed: {refused}"
    );

    let names = table_names(&conn);
    assert!(
        names.contains(&"second".to_string()),
        "migration 2 committed and must survive: {names:?}"
    );
    assert!(
        !names.contains(&"third".to_string()),
        "migration 3 rolled back whole: {names:?}"
    );

    let version: String = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'schema_version'",
            [],
            |row| row.get(0),
        )
        .expect("the version row");
    assert_eq!(
        version, "2",
        "the version names the last migration that committed"
    );
}

/// **A fresh database is built in one transaction** (O269), so a later
/// migration failing takes the earlier ones with it: nothing of migration 1
/// stays, no version is recorded, and the next open starts again from an
/// empty file. Committed one at a time, the file would sit at version 1, which
/// every other open reads as an older database to back up first.
#[test]
fn a_fresh_database_whose_second_migration_fails_stays_at_version_zero() {
    let conn = Connection::open_in_memory().expect("in-memory connection");

    let refused = migrate_with(
        &conn,
        &[
            MIGRATIONS[0],
            Migration::Sql("CREATE TABLE second (x); CREATE TABLE second (x);"),
        ],
    )
    .expect_err("migration 2 must fail");
    assert!(
        refused.contains("applying schema version 2"),
        "the message names the version that failed: {refused}"
    );

    let names = table_names(&conn);
    assert_eq!(
        names,
        vec!["meta".to_string()],
        "migration 1 rolled back with migration 2, leaving only the version's table"
    );
    assert_eq!(
        version(&conn).expect("reading the version"),
        0,
        "a fresh database that failed to build is still fresh"
    );

    migrate_with(
        &conn,
        &[MIGRATIONS[0], Migration::Sql("CREATE TABLE second (x);")],
    )
    .expect("the same database builds once the migration is corrected");
    assert_eq!(version(&conn).expect("reading the version"), 2);
}

/// Two connections onto one real file, the way two processes reach one
/// `$XDG_DATA_HOME/taiyaku/library.db`. Plain `rusqlite` connections rather
/// than two `Library`s, because what is being reproduced happens *inside*
/// `Library::open`.
fn two_processes(label: &str) -> (crate::tests::TempDir, Connection, Connection) {
    let dir = crate::tests::tempdir(label);
    let db = dir.path().join("library.db");
    let first = Connection::open(&db).expect("the first process opens the file");
    let second = Connection::open(&db).expect("the second process opens the same file");
    (dir, first, second)
}

/// Two processes opening the same *fresh* library both read version 0 before
/// either has a transaction open — `serve` and `taiyaku library import` default
/// to the same file, so starting them together is ordinary rather than exotic —
/// and both then decide to apply migration 1. The second waits on the write
/// lock, gets it once the first has committed, and would run
/// `CREATE TABLE series` over a table that now exists:
///
/// ```text
/// taiyaku: opening the library: applying schema version 1: table series already exists
/// ```
///
/// That is the exact message this module's own doc names as the unrecoverable
/// state it exists to prevent, produced from a different cause. A reader who
/// hits it has every reason to believe their new library is beyond saving.
///
/// The interleaving is written out by hand rather than raced: the second
/// process reads the version, the first migrates, and only then does the second
/// act on what it read.
#[test]
fn a_migration_decided_before_another_process_committed_it_is_not_applied_twice() {
    let (_dir, first, second) = two_processes("schema-race");
    let migrations = [Migration::Sql(
        "CREATE TABLE series (id INTEGER PRIMARY KEY);",
    )];

    // The second process looks first, at a database nobody has migrated.
    ensure_meta(&second).expect("meta");
    let seen = version(&second).expect("reading the version");
    assert_eq!(seen, 0, "a fresh database reads as version 0 to both");

    // The first process migrates while the second is still holding that answer.
    migrate_with(&first, &migrations).expect("the first process migrates");

    // And now the second acts on it.
    apply_pending(&second, &migrations, seen)
        .expect("the version has to be read again under the write lock");
    assert_eq!(
        version(&second).expect("reading the version again"),
        1,
        "one migration applied once, by whichever process got there first"
    );
    assert_eq!(
        table_names(&second)
            .iter()
            .filter(|n| *n == "series")
            .count(),
        1
    );
}

/// The same second read, catching the other thing that can have happened while
/// this process was deciding: a *newer* build migrated the file past what this
/// one knows. The refusal is the same one the first read gives, rather than a
/// silent "nothing pending, carry on" over a schema this build cannot read.
#[test]
fn a_database_migrated_past_this_build_while_it_waited_is_refused_rather_than_ignored() {
    let (_dir, first, second) = two_processes("schema-overtaken");

    ensure_meta(&second).expect("meta");
    let seen = version(&second).expect("reading the version");

    migrate_with(
        &first,
        &[
            Migration::Sql("CREATE TABLE a (x);"),
            Migration::Sql("CREATE TABLE b (x);"),
        ],
    )
    .expect("a newer build migrates the file to version 2");

    let refused = apply_pending(&second, &[Migration::Sql("CREATE TABLE a (x);")], seen)
        .expect_err("this build knows one migration and the file is at two");
    assert!(
        refused.contains("newer taiyaku"),
        "the message says what happened: {refused}"
    );
}

/// A file database one migration short of this build, in WAL mode as every
/// open leaves one, so its bytes change only if a later open writes to it.
fn one_version_short(label: &str) -> (crate::tests::TempDir, std::path::PathBuf) {
    let dir = crate::tests::tempdir(label);
    let db = dir.path().join("library.db");
    let conn = Connection::open(&db).expect("a file database");
    conn.pragma_update(None, "journal_mode", "WAL")
        .expect("WAL mode");
    migrate_with(&conn, &MIGRATIONS[..SCHEMA_VERSION as usize - 1])
        .expect("migrated to one version short");
    drop(conn);
    (dir, db)
}

fn version_on_disk(db: &std::path::Path) -> u32 {
    version(&Connection::open(db).expect("a plain connection")).expect("the version")
}

fn backups_beside(db: &std::path::Path) -> Vec<crate::backup::Backup> {
    crate::backup::list(&crate::backup::directory_for(db)).expect("listing the backups")
}

/// The name the open mints is one `list` reads back as taken before this
/// build's version, and the copy holds the database as it stood (O263).
#[test]
fn an_open_that_migrates_backs_the_database_up_first_under_the_version_it_migrates_to() {
    let (_dir, db) = one_version_short("backup-before-migrating");

    crate::Library::open(&db).expect("the open migrates");

    let backups = backups_beside(&db);
    assert_eq!(backups.len(), 1, "the open took one backup: {backups:?}");
    let taken = &backups[0];
    assert!(
        taken.name.starts_with("library-")
            && taken
                .name
                .ends_with(&format!("-before-v{SCHEMA_VERSION}.db")),
        "named for the version the open migrates to: {}",
        taken.name
    );
    assert_eq!(
        taken.before,
        Some(crate::backup::Before::Taiyaku(SCHEMA_VERSION)),
        "and listed as taken before that version"
    );
    let copy = crate::backup::directory_for(&db).join(&taken.name);
    assert_eq!(
        version_on_disk(&copy),
        SCHEMA_VERSION - 1,
        "the backup holds the database before the migration"
    );
    assert_eq!(
        version_on_disk(&db),
        SCHEMA_VERSION,
        "the database migrated"
    );
}

/// Two versions short, the version the open migrates to is this build's, not
/// the next one up: one short cannot tell the two apart.
#[test]
fn a_database_two_versions_short_is_backed_up_under_this_builds_version() {
    let dir = crate::tests::tempdir("backup-two-short");
    let db = dir.path().join("library.db");
    let conn = Connection::open(&db).expect("a file database");
    conn.pragma_update(None, "journal_mode", "WAL")
        .expect("WAL mode");
    migrate_with(&conn, &MIGRATIONS[..SCHEMA_VERSION as usize - 2])
        .expect("migrated to two versions short");
    drop(conn);

    crate::Library::open(&db).expect("the open migrates");

    let backups = backups_beside(&db);
    assert_eq!(backups.len(), 1, "the open took one backup: {backups:?}");
    assert!(
        backups[0]
            .name
            .ends_with(&format!("-before-v{SCHEMA_VERSION}.db")),
        "named for this build's version: {}",
        backups[0].name
    );
    assert_eq!(
        backups[0].before,
        Some(crate::backup::Before::Taiyaku(SCHEMA_VERSION)),
        "and listed as taken before it"
    );
    let copy = crate::backup::directory_for(&db).join(&backups[0].name);
    assert_eq!(
        version_on_disk(&copy),
        SCHEMA_VERSION - 2,
        "the backup holds the database two versions short"
    );
}

#[test]
fn a_fresh_database_and_an_up_to_date_one_take_no_backup() {
    let dir = crate::tests::tempdir("backup-skipped");
    let db = dir.path().join("library.db");

    crate::Library::open(&db).expect("a fresh open");
    let backups = backups_beside(&db);
    assert!(
        backups.is_empty(),
        "a fresh database takes none: {backups:?}"
    );

    crate::Library::open(&db).expect("an open with nothing to migrate");
    let backups = backups_beside(&db);
    assert!(
        backups.is_empty(),
        "nor does one already at this build's version: {backups:?}"
    );
}

/// **Opens that arrive while another builds a fresh database all succeed and
/// take no backup** (O269). The builder is the open path itself, held by an
/// update hook at the last version row of its build. Built migration by
/// migration, every version but the last has committed there, so the other
/// opens back up a part-built store and two in one second collide on its
/// name; built in one transaction, they read version 0 and wait on the write
/// lock. The builder is held until each open has asked for that lock or
/// ended, so none can find the build finished.
#[test]
fn opens_arriving_while_another_builds_a_fresh_database_all_succeed_and_take_no_backup() {
    const OPENS: usize = 3;
    // Past this the wait for the opens' answers ends and the builder is
    // released whatever they have done, so an open that never answers cannot
    // keep it held. The scope still joins every open: this bounds the wait
    // after the hold, not the run.
    const OPENS_ASK_WITHIN: std::time::Duration = std::time::Duration::from_secs(10);
    let dir = crate::tests::tempdir("fresh-build-race");
    let db = dir.path().join("library.db");

    let mut builder = Connection::open(&db).expect("the builder opens the file");
    let (held, is_held) = std::sync::mpsc::channel::<()>();
    let (release, released) = std::sync::mpsc::channel::<()>();
    let meta_writes = std::sync::Arc::new(std::sync::atomic::AtomicU32::new(0));
    let counted = std::sync::Arc::clone(&meta_writes);
    builder
        .update_hook(Some(
            move |_: rusqlite::hooks::Action, _: &str, table: &str, _: i64| {
                // Every `meta` write the builder's open makes is a version row
                // today, and the count asserted after the scope fails the test
                // if it makes any other. Each follows its migration's work, so
                // at write `SCHEMA_VERSION` a build made migration by migration
                // has every version but the last on disk, and after the release
                // only the commit is left (O437). Held earlier, the rest of the
                // build runs inside the opens' wait for the write lock, and a
                // starved process can take longer than that wait to run it.
                if table == "meta"
                    && counted.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1
                        == SCHEMA_VERSION
                {
                    let _ = held.send(());
                    // Ends early if the test thread has gone, so a failure
                    // there cannot leave the scope waiting on this thread.
                    let _ = released.recv();
                }
            },
        ))
        .expect("installing the hook");

    let barrier = std::sync::Barrier::new(OPENS);
    let (tell, heard) = std::sync::mpsc::channel::<bool>();
    let (outcomes, answers, at_begin) = std::thread::scope(|scope| {
        let release = release;
        let building =
            scope.spawn(|| crate::Library::from_connection(builder, Some(db.clone())).map(|_| ()));
        is_held
            .recv()
            .expect("the builder reaches its last version row");
        let opens: Vec<_> = (0..OPENS)
            .map(|_| {
                let (barrier, db, tell) = (&barrier, &db, tell.clone());
                scope.spawn(move || {
                    barrier.wait();
                    open_telling_its_begin(db, &tell)
                })
            })
            .collect();
        drop(tell);
        // An open starts its `BEGIN` only after reading a version below this
        // build's, so the builder is released once each open has started one
        // or ended. Released sooner, an open that had not read the version
        // could find the build finished and pass however it was committed
        // (O437). An open that ends first, on a failed backup say, is heard
        // too, so the wait does not run out over it.
        let deadline = std::time::Instant::now() + OPENS_ASK_WITHIN;
        let (mut answers, mut at_begin) = (0, 0);
        while answers < OPENS {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            let Ok(began) = heard.recv_timeout(left) else {
                break;
            };
            answers += 1;
            at_begin += usize::from(began);
        }
        release.send(()).expect("releasing the builder");
        let mut outcomes = vec![building.join().expect("the builder did not panic")];
        outcomes.extend(
            opens
                .into_iter()
                .map(|o| o.join().expect("no open panicked")),
        );
        (outcomes, answers, at_begin)
    });

    let meta_writes = meta_writes.load(std::sync::atomic::Ordering::Relaxed);
    assert_eq!(
        meta_writes, SCHEMA_VERSION,
        "the builder's open wrote `meta` {meta_writes} times over {SCHEMA_VERSION} versions, so \
         something besides the version rows writes `meta` and the hold at write {SCHEMA_VERSION} \
         may not be the last version row"
    );
    assert_eq!(
        answers, OPENS,
        "the builder was released at the deadline, {OPENS_ASK_WITHIN:?}, with {at_begin} of {OPENS} \
         opens at their `BEGIN`, so the rest may not have met the build unfinished: {outcomes:?}"
    );
    for outcome in &outcomes {
        assert!(
            outcome.is_ok(),
            "every open of a fresh database must succeed: {outcomes:?}"
        );
    }
    assert_eq!(
        at_begin, OPENS,
        "only {at_begin} of {OPENS} opens reached their `BEGIN`: the rest met a finished build, \
         so the test did not exercise the race for them"
    );
    let backups = backups_beside(&db);
    assert!(
        backups.is_empty(),
        "a fresh database has nothing to back up, however many opens build it: {backups:?}"
    );
    assert_eq!(version_on_disk(&db), SCHEMA_VERSION);
}

/// One of the race test's opens: `Library::open` but for its canonicalize,
/// the path the builder takes, on a connection that sends `true` down `tell`
/// when it first starts a `BEGIN`. One that returns without starting one
/// sends `false`, so each open that returns sends once; one that panics
/// before its `BEGIN` sends nothing, and the race test's wait then ends at
/// its deadline or once every open has ended.
fn open_telling_its_begin(
    db: &std::path::Path,
    tell: &std::sync::mpsc::Sender<bool>,
) -> Result<(), String> {
    let mut conn = Connection::open(db).expect("an open's connection");
    let told = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (told_at_begin, tell_at_begin) = (std::sync::Arc::clone(&told), tell.clone());
    conn.trace_v2(
        rusqlite::trace::TraceEventCodes::SQLITE_TRACE_STMT,
        Some(move |event: rusqlite::trace::TraceEvent<'_>| {
            if let rusqlite::trace::TraceEvent::Stmt(_, sql) = event
                && sql.starts_with("BEGIN")
                && !told_at_begin.swap(true, std::sync::atomic::Ordering::Relaxed)
            {
                let _ = tell_at_begin.send(true);
            }
        }),
    )
    .expect("installing the trace");
    let outcome = crate::Library::from_connection(conn, Some(db.to_path_buf())).map(|_| ());
    if !told.swap(true, std::sync::atomic::Ordering::Relaxed) {
        let _ = tell.send(false);
    }
    outcome
}

/// The schema a fresh database gets in one transaction (O269) is the one it
/// got migration by migration: every table, index, trigger and view as
/// `sqlite_master` holds it, every table's foreign keys, and how many rows
/// each table was seeded with. Foreign keys are off for both builds, set by
/// `without_foreign_keys` before any transaction opens, where the pragma
/// takes effect.
#[test]
fn a_fresh_database_built_in_one_transaction_matches_one_built_migration_by_migration() {
    fn shape(conn: &Connection) -> Vec<Vec<String>> {
        let mut shape = rows_of(
            conn,
            "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name",
        );
        for table in table_names(conn) {
            let keys = rows_of(
                conn,
                &format!("SELECT * FROM pragma_foreign_key_list('{table}') ORDER BY id, seq"),
            );
            shape.extend(keys.into_iter().map(|mut key| {
                key.insert(0, table.clone());
                key
            }));
            let count: i64 = conn
                .query_row(&format!("SELECT COUNT(*) FROM \"{table}\""), [], |row| {
                    row.get(0)
                })
                .expect("counting a table's rows");
            shape.push(vec![table, count.to_string()]);
        }
        shape
    }

    let whole = Connection::open_in_memory().expect("in-memory connection");
    migrate(&whole).expect("built in one transaction");

    let stepwise = Connection::open_in_memory().expect("in-memory connection");
    for applied in 1..=MIGRATIONS.len() {
        migrate_with(&stepwise, &MIGRATIONS[..applied]).expect("one migration more");
    }

    assert_eq!(version(&whole).expect("version"), SCHEMA_VERSION);
    assert_eq!(version(&stepwise).expect("version"), SCHEMA_VERSION);
    let (whole, stepwise) = (shape(&whole), shape(&stepwise));
    assert!(
        whole.iter().any(|row| row.len() == 9),
        "the comparison reaches at least one foreign key: {whole:?}"
    );
    assert_eq!(whole, stepwise);
}

/// `migrate` refuses a newer database, and nothing is written beside it first.
#[test]
fn a_newer_database_is_refused_with_no_backup_taken() {
    let dir = crate::tests::tempdir("backup-newer");
    let db = dir.path().join("library.db");
    crate::Library::open(&db).expect("a fresh open");
    Connection::open(&db)
        .expect("a plain connection")
        .execute(
            "UPDATE meta SET value = ?1 WHERE key = 'schema_version'",
            [(SCHEMA_VERSION + 1).to_string()],
        )
        .expect("a newer build's version");

    let refused = crate::Library::open(&db).expect_err("a newer database is refused");
    assert!(
        refused.contains("newer taiyaku"),
        "the refusal is migrate's: {refused}"
    );
    let backups = backups_beside(&db);
    assert!(backups.is_empty(), "and no backup was taken: {backups:?}");
}

/// Without its backup the migration has no way back, so a backup that fails
/// refuses it, and a WAL-mode file is left byte for byte as it was (O263).
#[test]
fn a_backup_that_fails_refuses_the_migration_and_leaves_the_file_as_it_was() {
    let (_dir, db) = one_version_short("backup-fails");
    let as_it_was = std::fs::read(&db).expect("the database's bytes");
    std::fs::write(
        crate::backup::directory_for(&db),
        "a file where the directory goes",
    )
    .expect("the backups directory made a plain file");

    let refused = crate::Library::open(&db).expect_err("the open is refused");

    let canonical = db.canonicalize().expect("the path the open names");
    assert!(
        refused.starts_with("the backup library-")
            && refused.contains(&format!(
                "-before-v{SCHEMA_VERSION}.db could not be taken before migrating {}, \
                 so the database was not migrated: ",
                canonical.display()
            )),
        "the refusal names the backup and says the database was not migrated: {refused}"
    );
    assert!(
        std::fs::read(&db).expect("the database's bytes again") == as_it_was,
        "the database's bytes are as they were"
    );
    assert_eq!(
        version_on_disk(&db),
        SCHEMA_VERSION - 1,
        "the database was not migrated"
    );
}

/// A backup whose file cannot be created refuses the migration as well: only a
/// name already taken counts as success. `/proc/self` takes no new file
/// whatever the user, root included, so this needs no permission to deny.
#[cfg(target_os = "linux")]
#[test]
fn a_backup_whose_file_cannot_be_created_refuses_the_migration() {
    let (_dir, db) = one_version_short("backup-create-refused");
    let backups = crate::backup::directory_for(&db);
    std::os::unix::fs::symlink("/proc/self", &backups).expect("the backups directory linked");

    let conn = Connection::open(&db).expect("a plain connection");
    let name = format!("library-20261110T120000Z-before-v{SCHEMA_VERSION}.db");
    let why = crate::backup::take_named(&conn, &backups, &name).expect_err("the create is refused");
    assert!(
        matches!(why, crate::backup::TakeError::Failed(_)),
        "a create refused is a fault, not a name taken: {why:?}"
    );
    drop(conn);

    let refused = crate::Library::open(&db).expect_err("the open is refused");
    assert!(
        refused.contains("so the database was not migrated: creating "),
        "the refusal says why: {refused}"
    );
    assert_eq!(
        version_on_disk(&db),
        SCHEMA_VERSION - 1,
        "the database was not migrated"
    );
}

/// A second process opening the database in the same second took the same
/// backup, so finding it there is success, the migration runs, and the backup
/// already there is left alone.
#[test]
fn a_backup_already_under_the_name_is_success_and_the_migration_runs() {
    let (_dir, db) = one_version_short("backup-exists");
    let name = format!("library-20261110T120000Z-before-v{SCHEMA_VERSION}.db");
    let backups = crate::backup::directory_for(&db);
    std::fs::create_dir_all(&backups).expect("the backups directory");
    std::fs::write(backups.join(&name), "the other process's backup").expect("a backup there");

    let conn = Connection::open(&db).expect("a plain connection");
    crate::backup::before_migration(&conn, &db, &name).expect("a backup already there is success");
    migrate(&conn).expect("and the migration runs");

    assert_eq!(version(&conn).expect("the version"), SCHEMA_VERSION);
    assert_eq!(
        std::fs::read(backups.join(&name)).expect("the backup's bytes"),
        b"the other process's backup",
        "the backup already there is untouched"
    );
}

/// A copy cut off by a kill or a power cut can leave a file under a backup's
/// name, dated after the database's last write, that holds nothing. It is not
/// the backup, so the open takes a whole one of its own (O263).
#[test]
fn an_empty_file_under_a_backups_name_does_not_stand_for_the_database() {
    let (_dir, db) = one_version_short("backup-cut-copy");
    let backups = crate::backup::directory_for(&db);
    std::fs::create_dir_all(&backups).expect("the backups directory");
    let cut = format!("library-20261111T000000Z-before-v{SCHEMA_VERSION}.db");
    std::fs::write(backups.join(&cut), b"").expect("a cut copy under a backup's name");

    crate::Library::open(&db).expect("the open migrates");

    let taken: Vec<_> = backups_beside(&db)
        .into_iter()
        .filter(|backup| backup.name != cut)
        .collect();
    assert_eq!(
        taken.len(),
        1,
        "the open took a backup of its own: {taken:?}"
    );
    assert_eq!(
        version_on_disk(&backups.join(&taken[0].name)),
        SCHEMA_VERSION - 1,
        "a whole one, holding the database before the migration"
    );
}

/// Another open taking the same backup holds its unfinished copy beside the
/// name until it is whole, and one cut off leaves it there. Neither is the
/// backup, so the migration is refused rather than run without one (O263).
#[test]
fn a_backup_still_being_taken_refuses_the_migration() {
    let (_dir, db) = one_version_short("backup-being-taken");
    let name = format!("library-20261110T120000Z-before-v{SCHEMA_VERSION}.db");
    let backups = crate::backup::directory_for(&db);
    std::fs::create_dir_all(&backups).expect("the backups directory");
    std::fs::write(backups.join(format!(".{name}.partial")), b"part of a copy")
        .expect("another open's unfinished copy");

    let conn = Connection::open(&db).expect("a plain connection");
    let refused =
        crate::backup::before_migration(&conn, &db, &name).expect_err("the migration is refused");

    assert_eq!(
        refused,
        format!(
            "the backup {name} could not be taken before migrating {}, so the database was \
             not migrated: another open is taking it, or one cut off left it unfinished; an \
             open in a later second takes one of its own",
            db.display()
        )
    );
    assert!(
        backups_beside(&db).is_empty(),
        "nothing is listed as the backup"
    );
    drop(conn);
    assert_eq!(
        version_on_disk(&db),
        SCHEMA_VERSION - 1,
        "the database was not migrated"
    );
}

/// [`one_version_short`], with a trigger refusing the version row, so every
/// open's migration fails at its last step and rolls back, whatever the
/// migration is: nothing here names one, so a new migration needs no change.
fn one_whose_next_migration_fails(label: &str) -> (crate::tests::TempDir, std::path::PathBuf) {
    let (dir, db) = one_version_short(label);
    Connection::open(&db)
        .expect("a plain connection")
        .execute_batch(
            "CREATE TRIGGER refuse_the_next_version BEFORE UPDATE ON meta
             WHEN OLD.key = 'schema_version'
             BEGIN SELECT RAISE(ABORT, 'refused by the test'); END;",
        )
        .expect("a trigger refusing the next version");
    (dir, db)
}

/// An open whose migration fails, refused by the migration rather than by the
/// backup before it.
fn open_refused_by_its_migration(db: &std::path::Path) {
    let refused = crate::Library::open(db).expect_err("the migration fails");
    assert_eq!(
        refused,
        format!("recording schema version {SCHEMA_VERSION}: refused by the test"),
        "the migration refused the open"
    );
}

/// Waits until the clock has moved into a later second than when it was
/// called, so the next backup name differs from every one minted before.
fn wait_for_the_next_second() {
    let second = |t: std::time::SystemTime| {
        t.duration_since(std::time::UNIX_EPOCH)
            .expect("after the epoch")
            .as_secs()
    };
    let started = second(std::time::SystemTime::now());
    while second(std::time::SystemTime::now()) == started {
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// A migration that fails restarts a container on `unless-stopped` in a loop.
/// Each start falls in a later second and mints a new name, and nothing ever
/// deletes a `-before-v<N>` backup, so a backup per attempt would fill the
/// disk. The database has not changed since the first attempt's backup, so
/// that one stands for the second (O263).
#[test]
fn a_migration_that_keeps_failing_takes_one_backup_while_the_database_is_unchanged() {
    let (_dir, db) = one_whose_next_migration_fails("backup-restart-loop");

    open_refused_by_its_migration(&db);
    wait_for_the_next_second();
    open_refused_by_its_migration(&db);

    let backups = backups_beside(&db);
    assert_eq!(
        backups.len(),
        1,
        "the second attempt took no backup of its own: {backups:?}"
    );
    assert_eq!(
        backups[0].before,
        Some(crate::backup::Before::Taiyaku(SCHEMA_VERSION))
    );
}

/// The restore in `docs/guide/backups.md` moves a file into place, which keeps its older
/// modification time. Where a rename sets the change time, as this test's
/// temporary directory must, the skip counts it and backs up again (O263).
#[test]
fn a_database_moved_into_place_between_two_failed_migrations_is_backed_up_again() {
    let (dir, db) = one_whose_next_migration_fails("backup-moved-in");
    let restored = dir.path().join("restored.db");
    std::fs::copy(&db, &restored).expect("a copy to restore");
    Connection::open(&restored)
        .expect("the copy")
        .execute(
            "INSERT INTO meta (key, value) VALUES ('restored', 'by a move')",
            [],
        )
        .expect("a mark on the copy");

    open_refused_by_its_migration(&db);
    wait_for_the_next_second();
    std::fs::rename(&restored, &db).expect("the restore, by a move");
    open_refused_by_its_migration(&db);

    let backups = backups_beside(&db);
    assert_eq!(
        backups.len(),
        2,
        "the second attempt backed the restored database up: {backups:?}"
    );
    let newest = crate::backup::directory_for(&db).join(&backups[0].name);
    let restored: String = Connection::open(&newest)
        .expect("the newest backup")
        .query_row("SELECT value FROM meta WHERE key = 'restored'", [], |row| {
            row.get(0)
        })
        .expect("the newest backup is the restored database");
    assert_eq!(restored, "by a move");
}

/// The skip holds only while the database is unchanged: a write between two
/// failed attempts, checkpointed into the main file, is backed up again.
#[test]
fn a_database_written_between_two_failed_migrations_is_backed_up_again() {
    let (_dir, db) = one_whose_next_migration_fails("backup-written-between");

    open_refused_by_its_migration(&db);
    wait_for_the_next_second();
    Connection::open(&db)
        .expect("a plain connection")
        .execute(
            "INSERT INTO meta (key, value) VALUES ('written', 'between the attempts')",
            [],
        )
        .expect("a write between the attempts");
    open_refused_by_its_migration(&db);

    let backups = backups_beside(&db);
    assert_eq!(
        backups.len(),
        2,
        "the second attempt backed the changed database up: {backups:?}"
    );
    let newest = crate::backup::directory_for(&db).join(&backups[0].name);
    let written: String = Connection::open(&newest)
        .expect("the newest backup")
        .query_row("SELECT value FROM meta WHERE key = 'written'", [], |row| {
            row.get(0)
        })
        .expect("the write is in the newest backup");
    assert_eq!(written, "between the attempts");
}

/// The `-wal` counts as the database: a write still in it, with its writer
/// open so nothing has reached the main file, is backed up again too.
#[test]
fn a_write_still_in_the_wal_between_two_failed_migrations_is_backed_up_again() {
    let (_dir, db) = one_whose_next_migration_fails("backup-written-to-the-wal");

    open_refused_by_its_migration(&db);
    wait_for_the_next_second();
    let writer = Connection::open(&db).expect("a plain connection");
    writer
        .execute(
            "INSERT INTO meta (key, value) VALUES ('written', 'into the wal')",
            [],
        )
        .expect("a write between the attempts");
    open_refused_by_its_migration(&db);
    drop(writer);

    let backups = backups_beside(&db);
    assert_eq!(
        backups.len(),
        2,
        "the second attempt backed the changed database up: {backups:?}"
    );
}

/// Only a backup before the same version stands for an attempt: one taken
/// before migrating to another version, even after the database's last write,
/// does not.
#[test]
fn a_backup_before_another_version_does_not_stand_for_this_migration() {
    let (_dir, db) = one_version_short("backup-other-version");
    let backups = crate::backup::directory_for(&db);
    std::fs::create_dir_all(&backups).expect("the backups directory");
    let other = format!("library-20261110T120000Z-before-v{}.db", SCHEMA_VERSION - 1);
    std::fs::write(backups.join(&other), "an older migration's backup")
        .expect("a backup before another version");

    crate::Library::open(&db).expect("the open migrates");

    let taken: Vec<_> = backups_beside(&db)
        .into_iter()
        .filter(|backup| backup.before == Some(crate::backup::Before::Taiyaku(SCHEMA_VERSION)))
        .collect();
    assert_eq!(
        taken.len(),
        1,
        "the open took its own backup before this version: {taken:?}"
    );
}

/// A database a build from before haiyaku left: taiyaku's schema at this
/// build's version, made by `migrate` alone on a connection configured as an
/// open configures one, and no haiyaku table.
fn from_before_haiyaku(label: &str) -> (crate::tests::TempDir, std::path::PathBuf) {
    let dir = crate::tests::tempdir(label);
    let db = dir.path().join("library.db");
    let mut conn = Connection::open(&db).expect("a file database");
    crate::Library::configure(&mut conn).expect("configured as an open configures one");
    migrate(&conn).expect("taiyaku's schema");
    drop(conn);
    (dir, db)
}

fn haiyaku_version(conn: &Connection) -> Option<u32> {
    haiyaku::store::schema_version(conn).expect("haiyaku's version reads")
}

fn haiyaku_on_disk(db: &std::path::Path) -> Option<u32> {
    haiyaku_version(&Connection::open(db).expect("a plain connection"))
}

fn haiyaku_tables(conn: &Connection) -> Vec<String> {
    table_names(conn)
        .into_iter()
        .filter(|name| name.starts_with("haiyaku_"))
        .collect()
}

/// One taiyaku row, written through the store's API.
fn a_rule(conn: &Connection) -> i64 {
    crate::rules::create(
        conn,
        &crate::rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: crate::rules::RuleKind::Prefix,
            pattern: "Kept/".to_string(),
            match_on: crate::rules::MatchOn::Path,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: None,
            note: None,
        },
    )
    .expect("a rule written")
}

fn holds_rule(conn: &Connection, id: i64) -> bool {
    crate::rules::read(conn)
        .expect("the rules read")
        .0
        .iter()
        .any(|rule| rule.id == id)
}

#[test]
fn opening_makes_haiyakus_tables_at_its_version() {
    let in_memory = crate::Library::open_in_memory().expect("an in-memory open");
    assert_eq!(
        haiyaku_version(&in_memory.conn()),
        Some(haiyaku::store::SCHEMA_VERSION),
        "in memory"
    );
    let dir = crate::tests::tempdir("haiyaku-tables");
    let on_file = crate::Library::open(&dir.path().join("library.db")).expect("a file open");
    assert_eq!(
        haiyaku_version(&on_file.conn()),
        Some(haiyaku::store::SCHEMA_VERSION),
        "on file"
    );
    assert_eq!(in_memory.cards_off(), None, "cards are on in memory");
    assert_eq!(on_file.cards_off(), None, "and on file");
}

#[test]
fn reopening_a_library_leaves_haiyakus_tables_as_they_were() {
    let dir = crate::tests::tempdir("haiyaku-reopen");
    let db = dir.path().join("library.db");
    let (version, tables) = {
        let first = crate::Library::open(&db).expect("the first open");
        let conn = first.conn();
        (haiyaku_version(&conn), haiyaku_tables(&conn))
    };
    assert_eq!(
        version,
        Some(haiyaku::store::SCHEMA_VERSION),
        "the first open made haiyaku's tables"
    );

    let second = crate::Library::open(&db).expect("the second open");

    let conn = second.conn();
    assert_eq!(haiyaku_version(&conn), version, "the version is as it was");
    assert_eq!(haiyaku_tables(&conn), tables, "and so are the tables");
    let backups = backups_beside(&db);
    assert!(
        backups.is_empty(),
        "nothing was pending, so nothing was backed up: {backups:?}"
    );
}

/// A later haiyaku wrote the file. Cards go off saying which versions
/// disagree, the library opens with its data as it was, and nothing of
/// haiyaku's is written or backed up: there is nothing this build can migrate.
#[test]
fn a_haiyaku_schema_newer_than_this_build_leaves_the_library_open_and_cards_off() {
    let dir = crate::tests::tempdir("haiyaku-newer");
    let db = dir.path().join("library.db");
    let rule = a_rule(&crate::Library::open(&db).expect("a new library").conn());
    let conn = Connection::open(&db).expect("a plain connection");
    haiyaku::store::migrate(&conn).expect("haiyaku's tables");
    conn.execute("UPDATE haiyaku_schema SET version = 3", [])
        .expect("a later haiyaku's version");
    drop(conn);

    let library = crate::Library::open(&db).expect("the library opens");

    let off = library.cards_off().unwrap_or_default();
    assert!(
        off.contains("version 3") && off.contains("version 2"),
        "cards are off, naming both versions: {off:?}"
    );
    let conn = library.conn();
    assert!(holds_rule(&conn, rule), "the taiyaku row reads back");
    assert_eq!(
        haiyaku_version(&conn),
        Some(3),
        "the stored version is as it was"
    );
    let backups = backups_beside(&db);
    assert!(backups.is_empty(), "and nothing was backed up: {backups:?}");
}

#[test]
fn a_library_from_before_haiyaku_is_backed_up_before_its_tables_are_made() {
    let (_dir, db) = from_before_haiyaku("haiyaku-backup");

    let library = crate::Library::open(&db).expect("the open makes haiyaku's tables");

    let backups = backups_beside(&db);
    assert_eq!(backups.len(), 1, "the open took one backup: {backups:?}");
    assert!(
        backups[0].name.ends_with("-before-haiyaku-v2.db"),
        "named for haiyaku's version: {}",
        backups[0].name
    );
    assert_eq!(
        backups[0].before,
        Some(crate::backup::Before::Haiyaku(2)),
        "and listed as taken before it"
    );
    let copy = Connection::open_with_flags(
        crate::backup::directory_for(&db).join(&backups[0].name),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .expect("the backup opens");
    assert_eq!(
        haiyaku_version(&copy),
        None,
        "the backup holds the library without haiyaku's tables"
    );
    assert_eq!(
        haiyaku_version(&library.conn()),
        Some(2),
        "while the library has them"
    );
}

/// The no-backup claim holds only if haiyaku's migrate ran, so that comes
/// first.
#[test]
fn a_new_library_takes_no_backup_for_haiyaku() {
    let dir = crate::tests::tempdir("haiyaku-new");
    let db = dir.path().join("library.db");

    let library = crate::Library::open(&db).expect("a new library");

    assert_eq!(
        haiyaku_version(&library.conn()),
        Some(haiyaku::store::SCHEMA_VERSION),
        "haiyaku's tables were made"
    );
    let backups = backups_beside(&db);
    assert!(
        backups.is_empty(),
        "a new file has nothing to back up: {backups:?}"
    );
}

/// With taiyaku's migrations pending too, the one backup taiyaku takes holds
/// the library before either migration.
#[test]
fn one_backup_before_both_migrations_is_named_for_taiyakus() {
    let (_dir, db) = one_version_short("haiyaku-and-taiyaku");

    crate::Library::open(&db).expect("the open migrates both");

    let backups = backups_beside(&db);
    assert_eq!(backups.len(), 1, "one backup: {backups:?}");
    assert_eq!(
        backups[0].before,
        Some(crate::backup::Before::Taiyaku(SCHEMA_VERSION)),
        "named for taiyaku's migration"
    );
    assert_eq!(
        haiyaku_on_disk(&db),
        Some(2),
        "and haiyaku's tables were made after it"
    );
}

/// haiyaku's migration 2 rebuilds `haiyaku_event`, so a version table holding
/// 1 beside no other haiyaku table fails it on every start. As with taiyaku's
/// (O263), the backup taken on the first start stands for the next while the
/// library is unchanged.
#[test]
fn a_haiyaku_migration_that_keeps_failing_is_backed_up_once() {
    let (_dir, db) = from_before_haiyaku("haiyaku-restart-loop");
    Connection::open(&db)
        .expect("a plain connection")
        .execute_batch(
            "CREATE TABLE haiyaku_schema (version INTEGER NOT NULL);
             INSERT INTO haiyaku_schema (version) VALUES (1);",
        )
        .expect("haiyaku at version 1 with none of its tables");

    let start = |which: &str| {
        let library = crate::Library::open(&db).expect("the library opens");
        let off = library.cards_off().unwrap_or_default();
        assert!(
            off.contains("haiyaku_event"),
            "the {which} start has cards off, for the failed migration: {off:?}"
        );
    };
    start("first");
    wait_for_the_next_second();
    start("second");

    let taken: Vec<_> = backups_beside(&db)
        .into_iter()
        .filter(|backup| backup.before == Some(crate::backup::Before::Haiyaku(2)))
        .collect();
    assert_eq!(
        taken.len(),
        1,
        "the second start took no backup of its own: {taken:?}"
    );
}

/// A failed haiyaku backup costs the cards, not the library: haiyaku's tables
/// are not made without it, and it is why cards are off.
#[test]
fn a_haiyaku_backup_that_cannot_be_taken_leaves_the_library_open_and_cards_off() {
    let (_dir, db) = from_before_haiyaku("haiyaku-backup-fails");
    let rule = a_rule(&Connection::open(&db).expect("a plain connection"));
    std::fs::write(
        crate::backup::directory_for(&db),
        "a file where the directory goes",
    )
    .expect("the backups directory made a plain file");

    let library = crate::Library::open(&db).expect("the library opens");

    let off = library.cards_off().unwrap_or_default();
    assert!(
        off.contains("-before-haiyaku-v2.db could not be taken"),
        "cards are off, naming the backup: {off:?}"
    );
    let conn = library.conn();
    assert_eq!(
        haiyaku_version(&conn),
        None,
        "haiyaku's tables were not made without it"
    );
    assert!(holds_rule(&conn, rule), "the taiyaku row reads back");
}

/// An empty file reads as a database without haiyaku's tables, as a library
/// from before haiyaku does, so under a haiyaku backup's name it would stand
/// for one unless the copy has to open as a library (O263's cut copy).
#[test]
fn an_empty_file_under_a_haiyaku_backups_name_does_not_stand_for_the_library() {
    let (_dir, db) = from_before_haiyaku("haiyaku-cut-copy");
    let backups = crate::backup::directory_for(&db);
    std::fs::create_dir_all(&backups).expect("the backups directory");
    let cut = "library-20261111T000000Z-before-haiyaku-v2.db";
    std::fs::write(backups.join(cut), b"").expect("a cut copy under a backup's name");

    crate::Library::open(&db).expect("the open makes haiyaku's tables");

    let taken: Vec<_> = backups_beside(&db)
        .into_iter()
        .filter(|backup| backup.name != cut)
        .collect();
    assert_eq!(
        taken.len(),
        1,
        "the open took a backup of its own: {taken:?}"
    );
}

/// A database nobody has migrated reads as taiyaku's 0 and, with no haiyaku
/// table, as haiyaku's 0, so under a haiyaku backup's name it would stand for
/// a library from before haiyaku unless the copy has to be past taiyaku's 0.
#[test]
fn a_database_nobody_migrated_under_a_haiyaku_backups_name_does_not_stand_for_the_library() {
    let (_dir, db) = from_before_haiyaku("haiyaku-unmigrated-copy");
    let backups = crate::backup::directory_for(&db);
    std::fs::create_dir_all(&backups).expect("the backups directory");
    let unmigrated = "library-20261111T000000Z-before-haiyaku-v2.db";
    ensure_meta(
        &Connection::open(backups.join(unmigrated)).expect("a database under a backup's name"),
    )
    .expect("a meta table holding no version, as an open leaves it before migration 1");

    crate::Library::open(&db).expect("the open makes haiyaku's tables");

    let taken: Vec<_> = backups_beside(&db)
        .into_iter()
        .filter(|backup| backup.name != unmigrated)
        .collect();
    assert_eq!(
        taken.len(),
        1,
        "the open took a backup of its own: {taken:?}"
    );
}

/// A whole copy of a library from before haiyaku holds no haiyaku table,
/// which is haiyaku's 0, so it stands for the library: read as no version
/// rather than 0, it would stand for nothing, and a haiyaku migration that
/// keeps failing would back up on every start.
#[test]
fn a_whole_copy_of_a_library_from_before_haiyaku_stands_for_it() {
    let (_dir, db) = from_before_haiyaku("haiyaku-whole-copy");
    let backups = crate::backup::directory_for(&db);
    std::fs::create_dir_all(&backups).expect("the backups directory");
    let copy = "library-20261111T000000Z-before-haiyaku-v2.db";
    std::fs::copy(&db, backups.join(copy)).expect("a whole copy under a backup's name");

    crate::Library::open(&db).expect("the open makes haiyaku's tables");

    let names: Vec<String> = backups_beside(&db)
        .into_iter()
        .map(|backup| backup.name)
        .collect();
    assert_eq!(names, [copy], "the open took no backup of its own");
}

fn table_names(conn: &Connection) -> Vec<String> {
    let mut stmt = conn
        .prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
        .expect("listing tables");
    let rows = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .expect("mapping table names");
    rows.filter_map(Result::ok).collect()
}

#[test]
fn migration_one_creates_every_table_the_spec_names() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migration");
    let names = table_names(&conn);
    for expected in [
        "alignment",
        "collection",
        "collection_item",
        "credit",
        "edition",
        "external_id",
        "meta",
        "member",
        "migrated_document",
        "note",
        "page_flag",
        "person",
        "progress",
        "root",
        "run",
        "series",
        "series_tag",
        "series_title",
        "tag",
        "truth_box",
        "truth_member",
        "truth_page",
        "user",
        "work",
        "work_tag",
    ] {
        assert!(
            names.contains(&expected.to_string()),
            "missing table `{expected}`: {names:?}"
        );
    }
}

/// `member.ordinal` is not decoration. `sidecar.md`'s "How a member becomes
/// pages" is normative: an edition's page sequence is its members concatenated
/// *in the order given*, and a consumer that reorders them disagrees with every
/// run in the document while `sha256` and `pages` still match. The unique
/// constraint is what makes that unrepresentable rather than merely documented.
#[test]
fn two_members_cannot_share_an_ordinal_within_an_edition() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("fk on");
    migrate(&conn).expect("migration");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'x');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
             VALUES (1, 'k', 's', 1, 't', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'raw', 'Raw');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages)
             VALUES (1, 0, 'a.cbz', 'aa', 10);",
    )
    .expect("first member");

    let refused = conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages)
         VALUES (1, 0, 'b.cbz', 'bb', 10)",
        [],
    );
    assert!(
        refused.is_err(),
        "a second member at ordinal 0 must be refused"
    );
}

/// **The FTS index must survive a rename.** A stale index would match the old
/// name and miss the new one — a wrong search result, with no error anywhere.
/// Both tables are asserted here because each has triggers of its own.
#[test]
fn renaming_a_title_updates_the_search_index_for_both_tables() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("fk on");
    migrate(&conn).expect("migration");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'x');
         INSERT INTO series_title (series_id, title) VALUES (1, 'Old Series');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
             VALUES (1, 'k', 's', 1, 'Old Work', 'rtl', 'raw');
         UPDATE series_title SET title = 'New Series' WHERE series_id = 1;
         UPDATE work SET title = 'New Work' WHERE id = 1;",
    )
    .expect("insert then rename");

    let hits = |table: &str, term: &str| -> i64 {
        conn.query_row(
            &format!("SELECT count(*) FROM {table} WHERE {table} MATCH ?1"),
            [term],
            |row| row.get(0),
        )
        .expect("fts query")
    };

    assert_eq!(
        hits("series_fts", "New"),
        1,
        "the new series title must be findable"
    );
    assert_eq!(
        hits("series_fts", "Old"),
        0,
        "the old series title must be gone"
    );
    assert_eq!(
        hits("work_fts", "New"),
        1,
        "the new work title must be findable"
    );
    assert_eq!(
        hits("work_fts", "Old"),
        0,
        "the old work title must be gone"
    );
}

#[test]
fn deleting_a_work_takes_its_editions_and_members_with_it() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("fk on");
    migrate(&conn).expect("migration");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'x');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
             VALUES (1, 'k', 's', 1, 't', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'raw', 'Raw');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages)
             VALUES (1, 0, 'a.cbz', 'aa', 10);
         DELETE FROM work WHERE id = 1;",
    )
    .expect("cascade");

    let members: i64 = conn
        .query_row("SELECT count(*) FROM member", [], |row| row.get(0))
        .expect("counting members");
    assert_eq!(members, 0, "the member should have gone with its work");
}

#[test]
fn migration_three_creates_the_scanner_tables_and_seeds_the_default_rules() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..3]).expect("migrates to 3");

    let names = table_names(&conn);
    for expected in ["dir_state", "proposal", "rule", "scan_entry"] {
        assert!(
            names.contains(&expected.to_string()),
            "missing table `{expected}`: {names:?}"
        );
    }

    let rules: i64 = conn
        .query_row("SELECT count(*) FROM rule", [], |r| r.get(0))
        .expect("count");
    assert_eq!(rules, 4, "§4's four defaults, seeded as ordinary rows");

    let kinds: Vec<String> = conn
        .prepare("SELECT kind FROM rule ORDER BY ordinal")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        kinds,
        ["regex", "builtin-volume", "builtin-chapter", "regex"]
    );
}

/// `scan_entry`'s `UNIQUE (root_id, rel_path)` — one row per path per root,
/// whatever changes about the file at it.
///
/// `scan.rs` never relies on it: `record` chooses `INSERT` or `UPDATE` from
/// `held_for`'s own `(root_id, rel_path)` lookup, so a file that merely changed
/// size takes the `UPDATE` branch and no duplicate is ever offered to SQLite.
/// That makes this an invariant nothing in the crate currently enforces from
/// the other side — which is a reason to pin it here, not a reason it does not
/// matter: it is what a second writer, or a future upsert written as
/// `ON CONFLICT`, would be relying on, and it is the constraint that makes
/// `forget_unseen`'s `held` map a complete picture of a root.
///
/// Migration 3 is applied and this file is append-only, so the constraint
/// can only be checked, never corrected.
#[test]
fn one_scan_entry_row_per_path_per_root_whatever_changes_about_the_file() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys");
    migrate(&conn).expect("migration");

    conn.execute("INSERT INTO root (id, path) VALUES (1, '/library')", [])
        .expect("root");
    conn.execute(
        "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'Series/v01.cbz', 'file', 'zip', 100, 1)",
        [],
    )
    .expect("the first row");

    let again = conn.execute(
        "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'Series/v01.cbz', 'file', 'zip', 200, 2)",
        [],
    );
    let err = again.expect_err("a second row for the same path must be refused");
    assert!(
        err.to_string().to_lowercase().contains("unique"),
        "refused by the UNIQUE constraint rather than by something else: {err}"
    );

    // The same path under a *different* root is a different fact and must
    // still be admitted — a key of `rel_path` alone would refuse it.
    conn.execute("INSERT INTO root (id, path) VALUES (2, '/second')", [])
        .expect("second root");
    conn.execute(
        "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (2, 'Series/v01.cbz', 'file', 'zip', 100, 1)",
        [],
    )
    .expect("the same path under another root is its own row");

    let rows: i64 = conn
        .query_row("SELECT count(*) FROM scan_entry", [], |r| r.get(0))
        .expect("count");
    assert_eq!(rows, 2);
}

#[test]
fn a_dismissed_proposal_is_not_raised_again_when_its_target_is_null() {
    // SQLite treats NULLs as distinct in a UNIQUE constraint, so a plain
    // `UNIQUE (kind, subject_id, target_id)` would let every rescan insert a
    // second row with no target — and dismissal has to persist or the inbox
    // becomes noise.
    // The expression index is what closes that.
    let conn = Connection::open_in_memory().expect("in-memory connection");
    // `migrate` does not set this and the insert below crosses a foreign key.
    // Same line, for the same reason, as `two_members_cannot_share_an_ordinal
    // _within_an_edition` above.
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys");
    migrate(&conn).expect("migration");
    conn.execute(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Series')",
        [],
    )
    .expect("series");
    let insert =
        "INSERT OR IGNORE INTO proposal (kind, subject_id, target_id, score, reason, state)
                  VALUES ('align', 1, NULL, 0.5, 'because', ?1)";
    conn.execute(insert, ["dismissed"]).expect("first");
    conn.execute(insert, ["open"]).expect("second");

    let (count, state): (i64, String) = conn
        .query_row(
            "SELECT count(*), max(state) FROM proposal WHERE kind = 'align'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("select");
    assert_eq!(count, 1);
    assert_eq!(state, "dismissed", "the dismissal survived the rescan");
}

/// **Migration 4 rebuilds `user`, and the rebuild must not take the library's
/// notes with it.**
///
/// `password_hash` goes NULL -> NOT NULL, which SQLite cannot do in place, so
/// migration 4 is the documented twelve-step rebuild: create, copy, drop,
/// rename. `progress` and `note` both `REFERENCES user(id) ON DELETE CASCADE`,
/// and `DROP TABLE` on a parent performs an implicit `DELETE` that fires those
/// cascades — so the rebuild written the obvious way copies the `user` rows
/// correctly and deletes every note and every reading position in the library.
///
/// The pragma that would prevent it cannot live in the migration. `PRAGMA
/// foreign_keys` is a **no-op inside a transaction** — it does not error and
/// does not warn, it simply does not apply — and [`apply_pending`] runs every
/// migration inside one. See `docs/notes.md`.
///
/// This test is why `migrate_with` disables foreign keys around the whole run
/// rather than inside it.
#[test]
fn migration_4_rebuilds_user_without_taking_the_notes_with_it() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");

    // Stop at version 3, then plant the state a real library would hold: a
    // work, a note and a reading position, all hanging off the seeded user.
    migrate_with(&conn, &MIGRATIONS[..3]).expect("migrates to 3");
    conn.execute(
        "INSERT INTO work (content_key, slug, title, reading, hub)
         VALUES ('k', 's', 'T', 'rtl', 'raw')",
        [],
    )
    .expect("work");
    let work_id = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO note (id, user_id, work_id, edition, slot, body, created, updated)
         VALUES ('n1', 1, ?1, 'raw', 0, 'written before there was a login', 'now', 'now')",
        [work_id],
    )
    .expect("note");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 42)",
        [work_id],
    )
    .expect("progress");

    migrate(&conn).expect("migrates to 4");

    let notes: i64 = conn
        .query_row("SELECT COUNT(*) FROM note", [], |row| row.get(0))
        .expect("counts notes");
    let positions: i64 = conn
        .query_row("SELECT COUNT(*) FROM progress", [], |row| row.get(0))
        .expect("counts positions");
    assert_eq!(notes, 1, "migration 4 cascaded the notes away");
    assert_eq!(
        positions, 1,
        "migration 4 cascaded the reading positions away"
    );

    // The id is what spec A2 §5 turns on: promotion must reach this row rather
    // than insert beside it, and it cannot if the rebuild moved it.
    let (id, hash): (i64, String) = conn
        .query_row("SELECT id, password_hash FROM user", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("reads the user");
    assert_eq!(id, 1, "the seeded user's id did not survive the rebuild");
    assert_eq!(
        hash, "!",
        "a NULL password_hash must become the locked placeholder, which is not \
         a well-formed PHC string and so verifies against nothing"
    );

    // And the children still join to it, which a rebuild that left them
    // pointing at the dropped table would fail.
    let joined: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM note JOIN user ON user.id = note.user_id",
            [],
            |row| row.get(0),
        )
        .expect("joins");
    assert_eq!(joined, 1, "note no longer joins to user");
}

/// The four tables migration 4 adds, and the two columns it adds to `user`.
#[test]
fn migration_4_creates_every_table_spec_a2_names() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..4]).expect("migrates to 4");
    let names = table_names(&conn);
    for expected in ["session", "api_key", "user_root", "login_attempt"] {
        assert!(
            names.iter().any(|name| name == expected),
            "migration 4 did not create `{expected}`; it created {names:?}"
        );
    }
    let capabilities: (i64, i64) = conn
        .query_row(
            "SELECT can_download, can_stream FROM user WHERE id = 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("reads the capability columns");
    assert_eq!(
        capabilities,
        (1, 1),
        "both capabilities default on, per spec A2 §3"
    );
}

/// **Migration 5 rebuilds `note`, and the rows and the index both have to
/// survive it.**
///
/// Migration 4's lesson applied to a second rebuild: what a `DROP TABLE` takes
/// away is not only what the migration mentions. Nothing REFERENCES `note`, so
/// there is no cascade here — but `DROP TABLE` still takes the table's own
/// indexes, silently, and a notes read that scans is correct and slower with
/// nothing able to tell the difference.
#[test]
fn migration_5_rebuilds_note_keeping_the_rows_and_the_index() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on");

    migrate_with(&conn, &MIGRATIONS[..4]).expect("migrates to 4");
    conn.execute(
        "INSERT INTO work (content_key, slug, title, reading, hub)
         VALUES ('k', 's', 'T', 'rtl', 'raw')",
        [],
    )
    .expect("work");
    let work_id = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO note (id, user_id, work_id, edition, slot, body, created, updated)
         VALUES ('01HKEEP', 1, ?1, 'raw', 3, 'a note from before', 'then', 'then')",
        [work_id],
    )
    .expect("note");

    migrate(&conn).expect("migrates to 5");

    let (id, slot, body): (String, i64, String) = conn
        .query_row("SELECT id, slot, body FROM note", [], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .expect("the note survived");
    assert_eq!(id, "01HKEEP");
    assert_eq!(slot, 3, "a column was dropped or reordered by the copy");
    assert_eq!(body, "a note from before");

    let indexes: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM sqlite_master
              WHERE type = 'index' AND tbl_name = 'note' AND name = 'note_by_work'",
            [],
            |row| row.get(0),
        )
        .expect("counts");
    assert_eq!(
        indexes, 1,
        "DROP TABLE took `note_by_work` with it and nothing put it back"
    );

    // And the new key is the pair, which is the whole point of the rebuild.
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'bob', '!', 'user')",
        [],
    )
    .expect("second user");
    conn.execute(
        "INSERT INTO note (id, user_id, work_id, edition, slot, body, created, updated)
         VALUES ('01HKEEP', 2, ?1, 'raw', 0, \"bob's, same id\", 'then', 'then')",
        [work_id],
    )
    .expect("two readers may hold one id");
}

/// **The role column fails closed and refuses a third word.**
///
/// Migration 1 wrote `DEFAULT 'admin'` when there was one account and no login.
/// An insert omitting the column must not mint an administrator, and a typo
/// must not store a role that is neither, which `Principal::from_account`'s
/// `== "admin"` would read as a reader without saying so.
#[test]
fn a_role_defaults_to_reader_and_refuses_anything_else() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migrates");

    conn.execute(
        "INSERT INTO user (name, password_hash) VALUES ('omitted', '!')",
        [],
    )
    .expect("inserts");
    let role: String = conn
        .query_row("SELECT role FROM user WHERE name = 'omitted'", [], |row| {
            row.get(0)
        })
        .expect("reads");
    assert_eq!(role, "user", "an omitted role minted an administrator");

    assert!(
        conn.execute(
            "INSERT INTO user (name, password_hash, role) VALUES ('typo', '!', 'administrator')",
            [],
        )
        .is_err(),
        "a role that is neither word was stored"
    );

    // And the row migration 1 seeded is still an admin, because it names one.
    let seeded: String = conn
        .query_row("SELECT role FROM user WHERE id = 1", [], |row| row.get(0))
        .expect("reads");
    assert_eq!(seeded, "admin");
}

/// Migration 6 adds `member.root_id` and leaves every existing member NULL.
///
/// **NULL is load-bearing rather than incidental.** An imported work sits
/// under no root at all, and spec C1 §5.1's filter reads a NULL member as
/// belonging to no root — which is what lets `member.root_id IN (…)` exclude
/// it with no special case in the SQL. A `NOT NULL DEFAULT 0` would have made
/// every pre-existing member claim root 0, which no row references.
#[test]
fn migration_6_adds_member_root_id_leaving_existing_members_null() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migrates");

    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"deadbeef","pages":300}]}},
        "hub":"raw","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    crate::import::sidecar(&conn, &doc, std::path::Path::new("/x/taiyaku.json")).expect("imports");

    let root_id: Option<i64> = conn
        .query_row("SELECT root_id FROM member LIMIT 1", [], |row| row.get(0))
        .expect("reading the new column");
    assert_eq!(root_id, None, "an imported member belongs to no root");
}

/// Migration 20 adds `work.missing_since` and leaves every existing work
/// NULL, which reads as present: a store migrating has not been asked yet
/// whether any directory still holds its works, and a work marked by the
/// migration would vanish from every listing before a scan could say so.
#[test]
fn migration_20_adds_missing_since_leaving_existing_works_present() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..19]).expect("migrates to 19");
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k', 'a-work', 'A Work', 'rtl', 'raw')",
        [],
    )
    .expect("seeds a schema-19 work");

    migrate(&conn).expect("migrates to 20");

    let mark: Option<String> = conn
        .query_row("SELECT missing_since FROM work WHERE id = 7", [], |row| {
            row.get(0)
        })
        .expect("reading the new column");
    assert_eq!(mark, None, "an existing work is present");
}

/// The version and the migration count are one fact, and this is the refusal
/// that depends on it staying true.
#[test]
fn the_schema_version_is_the_migration_count() {
    assert_eq!(
        MIGRATIONS.len(),
        SCHEMA_VERSION as usize,
        "the version and the migration count are one fact"
    );
}

/// Migration 010's two `UPDATE … SET *_derived = *` statements are what
/// `librarydoc::apply`'s `COALESCE(?2, title_derived)` depends on to be safe on
/// every pre-010 row, so this test runs them over a row that already exists
/// rather than over an empty table. `title_hand`/`label_hand` reading `None`
/// shows nothing about them: a plain `INSERT` leaves those NULL whether or not
/// migration 010 ever ran.
///
/// `migrate_with(&conn, &MIGRATIONS[..9])` is the established pattern for
/// this in the same file (`migration_7_backfills_the_root_of_a_member_under_
/// one`): stop one migration short, seed a row in the shape the *previous*
/// schema version actually left it, then apply the migration under test and
/// check what it did to a real row rather than a fresh one.
#[test]
fn migration_ten_backfills_derived_columns_and_leaves_hand_ones_null() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    let upto: Vec<Migration> = MIGRATIONS[..9].to_vec();
    migrate_with(&conn, &upto).expect("migrates to 9, before title_hand/title_derived exist");

    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 'w', 'Derived Title', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'en', 'Derived Label');",
    )
    .expect("seeding a pre-010 row, the shape migration 010 actually runs over");

    migrate(&conn).expect("applies migration 10");

    let (title_hand, title_derived): (Option<String>, Option<String>) = conn
        .query_row(
            "SELECT title_hand, title_derived FROM work WHERE id = 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reading work's hand and derived titles");
    let (label_hand, label_derived): (Option<String>, Option<String>) = conn
        .query_row(
            "SELECT label_hand, label_derived FROM edition WHERE id = 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reading edition's hand and derived labels");

    assert_eq!(title_hand, None, "a pre-010 row never had a hand-set title");
    assert_eq!(label_hand, None, "a pre-010 row never had a hand-set label");
    assert_eq!(
        title_derived,
        Some("Derived Title".to_string()),
        "the backfill states a truth rather than guessing one (010's own \
         comment): every title in a pre-010 database is the derived one, so \
         the migration must copy the existing title across, not leave the \
         new column NULL"
    );
    assert_eq!(
        label_derived,
        Some("Derived Label".to_string()),
        "same backfill, same reason, for edition.label"
    );
}

/// Migration 7 backfills the root of every member a scan produced, which
/// migration 6 left NULL.
///
/// **The bug this closes blanks a library rather than leaking one.**
#[test]
fn migration_7_backfills_the_root_of_a_member_under_one() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    // Stop one migration short, so the rows exist in the state 006 left them.
    let upto: Vec<Migration> = MIGRATIONS[..6].to_vec();
    migrate_with(&conn, &upto).expect("migrates to 6");

    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, '/shelf'), (2, '/shelf/inner')",
        [],
    )
    .expect("adds two roots, one nested in the other");
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 's', 'T', 'rtl', 'raw')",
        [],
    )
    .expect("a work");
    conn.execute(
        "INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'raw', 'R')",
        [],
    )
    .expect("an edition");
    conn.execute(
        "INSERT INTO member (id, edition_id, ordinal, path, sha256, pages) VALUES
           (1, 1, 0, '/shelf/Series - v01', 'a', 2),
           (2, 1, 1, '/shelf/inner/Series - v02', 'b', 2),
           (3, 1, 2, 'raw/v01.cbz', 'c', 2)",
        [],
    )
    .expect("three members: one under each root, one relative");

    migrate(&conn).expect("applies migration 7");

    let roots: Vec<Option<i64>> = {
        let mut stmt = conn
            .prepare("SELECT root_id FROM member ORDER BY id")
            .expect("prepares");
        stmt.query_map([], |row| row.get(0))
            .expect("reads")
            .collect::<rusqlite::Result<_>>()
            .expect("reads")
    };
    assert_eq!(
        roots,
        vec![Some(1), Some(2), None],
        "the nested root wins for its own member, and a relative path \
         (an imported work) stays NULL"
    );
}

/// Migration 8 makes a Japanese title findable by a substring of it, which is
/// what the default tokeniser could not do at any query length.
///
/// **`の花嫁` rather than `花嫁`.** Trigram indexes three-character windows, so
/// a two-character query matches nothing however correct the index is;
/// `browse::search` answers those with `LIKE` instead, and this test is about
/// the index rather than about that fallback.
#[test]
fn migration_8_finds_a_japanese_title_by_its_middle() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("fk on");
    migrate(&conn).expect("migration");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'gotoubun');
         INSERT INTO series_title (series_id, title) VALUES (1, '五等分の花嫁');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
             VALUES (1, 'k', 's', 1, '小林さんちのメイドラゴン 第1巻', 'rtl', 'raw');",
    )
    .expect("two real titles");

    let hits = |table: &str, term: &str| -> i64 {
        conn.query_row(
            &format!("SELECT count(*) FROM {table} WHERE {table} MATCH ?"),
            [format!("\"{term}\"")],
            |row| row.get(0),
        )
        .expect("fts query")
    };

    assert_eq!(
        hits("series_fts", "の花嫁"),
        1,
        "a substring from the middle of the run must match"
    );
    assert_eq!(
        hits("series_fts", "五等分"),
        1,
        "and so must one from the start"
    );
    assert_eq!(
        hits("work_fts", "メイドラゴン"),
        1,
        "the work index is tokenised the same way"
    );
    assert_eq!(
        hits("series_fts", "花婿"),
        0,
        "a substring that is not there still matches nothing"
    );
}

/// The rebuild is not the end of it: the triggers must still be writing into
/// the tables migration 8 replaced.
///
/// **This is the failure the migration would otherwise hide.** `'rebuild'`
/// populates the index once, so every test that inserts before migrating
/// passes whether or not a trigger ever fires again. A row written *after*
/// the migration is the only one that proves it.
#[test]
fn migration_8_leaves_the_triggers_writing_into_the_new_tables() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("fk on");
    migrate(&conn).expect("migration");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'kaguya');
         INSERT INTO series_title (series_id, title) VALUES (1, 'かぐや様');
         UPDATE series_title SET title = 'ぼっち・ざ・ろっく!' WHERE series_id = 1;",
    )
    .expect("insert then rename, both after the migration");

    let hits = |term: &str| -> i64 {
        conn.query_row(
            "SELECT count(*) FROM series_fts WHERE series_fts MATCH ?",
            [format!("\"{term}\"")],
            |row| row.get(0),
        )
        .expect("fts query")
    };

    assert_eq!(
        hits("ざ・ろっ"),
        1,
        "the update trigger wrote the new title"
    );
    assert_eq!(hits("かぐや様"), 0, "and deleted the old one");
}

/// `'rebuild'` is the one statement in migration 8 that the two tests above
/// cannot exercise: both of them call `migrate` on an empty database and
/// insert their rows afterward, so the triggers alone populate the trigram
/// tables and `'rebuild'` runs over zero content rows either way. A real
/// library is never empty when 008 runs — it is a version-7 database that
/// already holds titles indexed by `unicode61`, and `'rebuild'` is what
/// carries them into the replacement tables. This test is that database.
///
/// **Stop at migration 7, write the titles while the tables are still
/// `unicode61`, then apply 008.** If `'rebuild'` were missing or broken,
/// `series_fts` and `work_fts` would come out empty and stay that way until
/// something next wrote to the row — every already-imported title in a real
/// library would silently drop out of search. Deleting the two `'rebuild'`
/// statements from `008_trigram_fts.sql` must fail this test alone; the two
/// above populate after migrating and so cannot see the gap.
#[test]
fn migration_8_rebuild_reindexes_titles_that_predate_it() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("fk on");
    // Stop one migration short, so the rows are written while series_fts and
    // work_fts are still the unicode61 tables 001 created.
    let upto: Vec<Migration> = MIGRATIONS[..7].to_vec();
    migrate_with(&conn, &upto).expect("migrates to 7");

    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'gotoubun');
         INSERT INTO series_title (series_id, title) VALUES (1, '五等分の花嫁');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
             VALUES (1, 'k', 's', 1, '小林さんちのメイドラゴン 第1巻', 'rtl', 'raw');",
    )
    .expect("two real titles, written before migration 8 exists");

    migrate(&conn).expect("applies migration 8 over a database that already holds titles");

    let hits = |table: &str, term: &str| -> i64 {
        conn.query_row(
            &format!("SELECT count(*) FROM {table} WHERE {table} MATCH ?"),
            [format!("\"{term}\"")],
            |row| row.get(0),
        )
        .expect("fts query")
    };

    assert_eq!(
        hits("series_fts", "の花嫁"),
        1,
        "rebuild must have reindexed the title that already existed"
    );
    assert_eq!(
        hits("work_fts", "メイドラゴン"),
        1,
        "and the work index too"
    );
}

/// Two editions of one work, both with a position, at the new key.
///
/// The narrow key made this shape unreachable before the migration, so the
/// rows are inserted after it has run — what is under test is that the wider
/// key admits them at all. The sibling test,
/// `migration_9_rebuild_carries_a_pre_existing_position_across_intact`, is
/// what checks the other half: that a row written under the *old* key
/// survives the rebuild.
#[test]
fn migration_9_lets_one_work_hold_a_position_per_edition() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    migrate(&conn).expect("migrating");

    conn.execute(
        "INSERT INTO user (id, name, password_hash) VALUES (2, 'reader', '!')",
        [],
    )
    .expect("user");
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 's', 't', 'rtl', 'raw')",
        [],
    )
    .expect("work");

    for edition in ["raw", "full-color"] {
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (2, 1, ?1, 7)",
            [edition],
        )
        .expect("a position per edition");
    }

    let held: i64 = conn
        .query_row("SELECT count(*) FROM progress WHERE work_id = 1", [], |r| {
            r.get(0)
        })
        .expect("counting");
    assert_eq!(held, 2, "both editions' positions must stand");
}

/// **The migration's stated risk, actually exercised.**
/// `migration_4_rebuilds_user_without_taking_the_notes_with_it`,
/// `migration_5_rebuilds_note_keeping_the_rows_and_the_index` and
/// `migration_8_rebuild_reindexes_titles_that_predate_it` each plant a row at
/// the prior version and migrate it forward.
/// `migration_9_lets_one_work_hold_a_position_per_edition` does not: it
/// migrates a fresh database straight to version 9 and only inserts afterwards,
/// which shows the new key admits two editions but never shows that a row
/// written under the *old* `(user_id, work_id)` key — the shape every real
/// library holds before this migration ever runs — survives the `progress_new`
/// copy intact.
///
/// So this test stops at 8, writes a row the old key still accepts, with
/// `completed_at` and `read_count` both set, then runs the full migration and
/// checks all four columns came across unchanged.
#[test]
fn migration_9_rebuild_carries_a_pre_existing_position_across_intact() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");

    migrate_with(&conn, &MIGRATIONS[..8]).expect("migrates to 8");
    conn.execute(
        "INSERT INTO work (content_key, slug, title, reading, hub)
         VALUES ('k', 's', 'T', 'rtl', 'raw')",
        [],
    )
    .expect("work");
    let work_id = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, completed_at, read_count)
         VALUES (1, ?1, 'raw-mono', 42, '2026-03-01T00:00:00Z', 2)",
        [work_id],
    )
    .expect("a reading position written under the old (user_id, work_id) key");

    migrate(&conn).expect("migrates to 9");

    let (edition, slot, completed_at, read_count): (String, i64, Option<String>, i64) = conn
        .query_row(
            "SELECT edition, slot, completed_at, read_count FROM progress
             WHERE user_id = 1 AND work_id = ?1",
            [work_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .expect("the pre-009 row survived the rebuild");
    assert_eq!(
        edition, "raw-mono",
        "the rebuild must not drop or reorder a column"
    );
    assert_eq!(slot, 42);
    assert_eq!(
        completed_at.as_deref(),
        Some("2026-03-01T00:00:00Z"),
        "a finished-once fact must not be lost by the copy"
    );
    assert_eq!(read_count, 2);
}

/// Spec C3 §6's capability arrives switched **off** for every account that
/// already exists, including the administrator migration 1 seeds.
///
/// `can_download` and `can_stream` default to 1 because they widen what an
/// account may read and every account was already doing both. This one
/// decides whether an account may rewrite archives taiyaku does not own, and
/// no account anywhere was already doing that — so defaulting it on would
/// hand every library's administrators a power none of them asked for, on an
/// upgrade none of them read. See
/// `docs/superpowers/specs/2026-09-07-comicinfo-write-back-design.md` §1.1.
#[test]
fn migration_13_gives_every_existing_account_can_stamp_off() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migrates to 13");

    let can_stamp: i64 = conn
        .query_row("SELECT can_stamp FROM user WHERE id = 1", [], |row| {
            row.get(0)
        })
        .expect("the seeded account carries the column");

    assert_eq!(can_stamp, 0, "the seeded administrator may not stamp");
}

/// A schema-14 library for migration 15 to file, chosen so each backfill rule
/// gives a different answer from the rule it could be mistaken for.
///
/// - Roots 1 and 2 share the last component `Volumes`, so both are named by
///   their whole path; root 3's `Chapters` is not shared.
/// - Roots 4 and 5 share the last component `Comics` only once each is
///   trimmed of spaces, so both are named by their whole path, trimmed.
///   Root 6's last component is only spaces, so it is named by its whole
///   path, trimmed.
/// - Work 20's hub (`raw`) is under root 2 and its `en` edition under root 1:
///   the hub rule says root 2's library, the lowest-root rule says root 1's.
/// - Work 40 has a value in every column, each different from the others,
///   so a rebuild that copied one column into another would show.
/// - Work 60's hub member is under no root (an imported edition) and its
///   `scan` edition is under root 1: only the fallback files it.
/// - Work 50 is wholly imported and stays in no library.
/// - Series 2 holds work 20 (root 2) and works 30 and 40 (root 3): its
///   first work's library and its lowest library are root 2's, and the
///   library most of its works are in is root 3's.
/// - Series 3 holds nothing.
/// - Series 4 holds work 70 (root 3) and work 80 (root 1), a tie: its first
///   work's library is root 3's, and the lower library id is root 1's.
const SCHEMA_14_LIBRARY: &str = "
    INSERT INTO user (id, name, password_hash, role) VALUES (2, 'reader', '!', 'user');
    INSERT INTO root (id, path) VALUES
      (1, '/srv/a/Volumes'), (2, '/srv/b/Volumes'), (3, '/srv/Chapters'),
      (4, '/srv/ Comics '), (5, '/srv/old/Comics '), (6, '/srv/   ');
    INSERT INTO series (id, sort_title) VALUES
      (1, 'Alpha'), (2, 'Beta'), (3, 'Orphan'), (4, 'Delta');
    INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub, sidecar_path)
    VALUES (10, 'k-alpha-1', 'alpha-v01', 1, 1, 'Alpha v01', 'rtl', 'raw', NULL),
           (20, 'k-beta-1',  'beta-v01',  2, 1, 'Beta v01',  'rtl', 'raw', NULL),
           (30, 'k-beta-2',  'beta-v02',  2, 2, 'Beta v02',  'rtl', 'raw', NULL),
           (50, 'k-imported', 'imported', NULL, NULL, 'Imported', 'ltr', 'raw',
                '/docs/imported/taiyaku.json'),
           (60, 'k-merged',  'merged',    1, 2, 'Alpha v02', 'rtl', 'raw',
                '/docs/merged/taiyaku.json'),
           (70, 'k-delta-1', 'delta-v01', 4, 1, 'Delta v01', 'rtl', 'raw', NULL),
           (80, 'k-delta-2', 'delta-v02', 4, 2, 'Delta v02', 'rtl', 'raw', NULL);
    INSERT INTO work (id, content_key, slug, series_id, volume, title, reading, hub,
                      sidecar_path, sidecar_mtime, imported, title_hand, title_derived,
                      volume_hand, series_id_hand)
    VALUES (40, 'k-beta-3', 'beta-v03', 2, 3, 'Beta v03', 'rtl', 'raw',
            '/docs/beta-v03/taiyaku.json', 1700000000, '2026-01-02 03:04:05',
            'Beta, volume three', 'Beta v03 (derived)', 4.5, 1);
    INSERT INTO edition (id, work_id, key, label) VALUES
      (100, 10, 'raw', 'raw'),
      (200, 20, 'raw', 'raw'), (201, 20, 'en', 'en'),
      (300, 30, 'raw', 'raw'),
      (400, 40, 'raw', 'raw'),
      (500, 50, 'raw', 'raw'),
      (600, 60, 'raw', 'raw'), (601, 60, 'scan', 'scan'),
      (700, 70, 'raw', 'raw'),
      (800, 80, 'raw', 'raw');
    INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
      (1, 100, 0, '/srv/a/Volumes/Alpha/v01.cbz',    'a1',  10, 1),
      (2, 200, 0, '/srv/b/Volumes/Beta/v01.cbz',     'b1',  10, 2),
      (3, 201, 0, '/srv/a/Volumes/Beta/v01-en.cbz',  'b1e', 10, 1),
      (4, 300, 0, '/srv/Chapters/Beta/v02.cbz',      'b2',  10, 3),
      (5, 400, 0, '/srv/Chapters/Beta/v03.cbz',      'b3',  10, 3),
      (6, 500, 0, '/docs/imported/v.cbz',            'i1',  10, NULL),
      (7, 600, 0, '/docs/merged/v.cbz',              'm1',  10, NULL),
      (8, 601, 0, '/srv/a/Volumes/Alpha/v02.cbz',    'm1s', 10, 1),
      (9, 700, 0, '/srv/Chapters/Delta/v01.cbz',     'd1',  10, 3),
      (10, 800, 0, '/srv/a/Volumes/Delta/v02.cbz',   'd2',  10, 1);
    INSERT INTO progress (user_id, work_id, edition, slot) VALUES
      (1, 10, 'raw', 3), (1, 20, 'en', 4), (2, 50, 'raw', 5);
    INSERT INTO note (user_id, id, work_id, edition, slot, body, created, updated)
    VALUES (1, 'n1', 30, 'raw', 2, 'hello', 'now', 'now');
    INSERT INTO user_root (user_id, root_id) VALUES (2, 1), (2, 3);
";

/// [`SCHEMA_14_LIBRARY`] at version 14, foreign keys on as `Library::open`
/// sets them.
fn a_schema_14_library() -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..14]).expect("migrates to 14");
    conn.execute_batch(SCHEMA_14_LIBRARY)
        .expect("seeds a schema-14 library");
    conn
}

/// Every row of `sql`'s answer, each column rendered as text, so two reads
/// can be compared whole.
pub(super) fn rows_of(conn: &Connection, sql: &str) -> Vec<Vec<String>> {
    let mut stmt = conn.prepare(sql).expect(sql);
    let width = stmt.column_count();
    stmt.query_map([], |row| {
        (0..width)
            .map(|i| {
                let value: rusqlite::types::Value = row.get(i)?;
                Ok(format!("{value:?}"))
            })
            .collect::<rusqlite::Result<Vec<_>>>()
    })
    .expect(sql)
    .collect::<rusqlite::Result<Vec<_>>>()
    .expect(sql)
}

/// The library each named thing is filed under, by name; `None` for none.
fn library_names(conn: &Connection, sql: &str) -> Vec<(i64, Option<String>)> {
    let mut stmt = conn.prepare(sql).expect(sql);
    stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .expect(sql)
        .collect::<rusqlite::Result<Vec<_>>>()
        .expect(sql)
}

#[test]
fn migration_15_files_every_root_under_a_library_named_for_its_dir() {
    let conn = a_schema_14_library();
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");
    assert_eq!(
        library_names(
            &conn,
            "SELECT r.id, l.name FROM root r LEFT JOIN library l ON l.id = r.library_id ORDER BY r.id"
        ),
        vec![
            (1, Some("/srv/a/Volumes".to_string())),
            (2, Some("/srv/b/Volumes".to_string())),
            (3, Some("Chapters".to_string())),
            (4, Some("/srv/ Comics".to_string())),
            (5, Some("/srv/old/Comics".to_string())),
            (6, Some("/srv/".to_string())),
        ],
        "two directories called Volumes are named by their whole paths; Chapters by its own; \
         two called Comics once trimmed by their whole paths, trimmed; and a directory named \
         only spaces by its whole path, trimmed"
    );
}

/// **Two directories whose paths differ only in surrounding spaces keep their
/// paths as they are.** Both share the leaf `Extra`, so both fall back to the
/// whole path, and the trimmed paths are the same, so trimming them would
/// collide on `library.name` and the migration, and the database, would not
/// open.
#[test]
fn migration_15_keeps_whole_paths_that_trimming_would_make_the_same() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..14]).expect("migrates to 14");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/srv/a/Extra'), (2, '/srv/a/Extra ');",
    )
    .expect("two directories whose paths differ only in a trailing space");
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15 without a name collision");
    assert_eq!(
        library_names(
            &conn,
            "SELECT r.id, l.name FROM root r LEFT JOIN library l ON l.id = r.library_id ORDER BY r.id"
        ),
        vec![
            (1, Some("/srv/a/Extra".to_string())),
            (2, Some("/srv/a/Extra ".to_string())),
        ]
    );
}

/// A library's id is never given to a later library. The backfill numbers
/// each library after its root, and a library made afterwards is numbered
/// after the highest of those, though that library has since gone and a
/// lower number is free.
#[test]
fn migration_15_never_gives_a_librarys_id_to_another() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..14]).expect("migrates to 14");
    conn.execute_batch("INSERT INTO root (id, path) VALUES (1, '/srv/manga'), (5, '/srv/comics');")
        .expect("two roots, the second numbered past a gap");
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");
    let ids = |conn: &Connection| -> Vec<i64> {
        conn.prepare("SELECT id FROM library ORDER BY id")
            .expect("prepares")
            .query_map([], |r| r.get(0))
            .expect("reads")
            .collect::<rusqlite::Result<_>>()
            .expect("reads")
    };
    assert_eq!(
        ids(&conn),
        vec![1, 5],
        "the fixture: each library takes its root's id"
    );

    conn.execute("DELETE FROM root WHERE id = 5", [])
        .expect("the last directory of library 5 goes, and the library with it");
    assert_eq!(ids(&conn), vec![1], "the fixture: library 5 is gone");
    conn.execute("INSERT INTO root (path) VALUES ('/srv/zines')", [])
        .expect("a new directory, filed under a library of its own");

    assert_eq!(
        ids(&conn),
        vec![1, 6],
        "the new library is numbered after 5, which no library holds any more"
    );
}

#[test]
fn migration_15_files_each_work_under_its_hub_editions_library() {
    let conn = a_schema_14_library();
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");
    assert_eq!(
        library_names(
            &conn,
            "SELECT w.id, l.name FROM work w LEFT JOIN library l ON l.id = w.library_id ORDER BY w.id"
        ),
        vec![
            (10, Some("/srv/a/Volumes".to_string())),
            (20, Some("/srv/b/Volumes".to_string())),
            (30, Some("Chapters".to_string())),
            (40, Some("Chapters".to_string())),
            (50, None),
            (60, Some("/srv/a/Volumes".to_string())),
            (70, Some("Chapters".to_string())),
            (80, Some("/srv/a/Volumes".to_string())),
        ],
        "20 follows its hub, not its lowest root; 60 falls back to its scanned edition; \
         50 is imported and in no library"
    );
}

#[test]
fn migration_15_files_each_series_where_most_of_its_works_are() {
    let conn = a_schema_14_library();
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");
    assert_eq!(
        library_names(
            &conn,
            "SELECT s.id, l.name FROM series s LEFT JOIN library l ON l.id = s.library_id ORDER BY s.id"
        ),
        vec![
            (1, Some("/srv/a/Volumes".to_string())),
            (2, Some("Chapters".to_string())),
            (3, None),
            (4, Some("/srv/a/Volumes".to_string())),
        ],
        "Beta's first work and its lowest library are /srv/b/Volumes; two of its three \
         works are in Chapters; Delta's two works tie, and the lower library id wins over \
         its first work's"
    );
}

/// Every column `work` had at version 14 is read from the table itself rather
/// than listed here, so none can be left out of the comparison.
#[test]
fn migration_15_keeps_every_work_position_and_note_where_it_was() {
    let conn = a_schema_14_library();
    let columns: String = conn
        .query_row(
            "SELECT group_concat(name, ', ') FROM pragma_table_info('work')",
            [],
            |r| r.get(0),
        )
        .expect("work's columns at version 14");
    let works = format!("SELECT {columns} FROM work ORDER BY id");
    let works = works.as_str();
    let progress = "SELECT user_id, work_id, edition, slot FROM progress ORDER BY user_id, work_id";
    let notes = "SELECT user_id, id, work_id, edition, slot, body FROM note ORDER BY id";
    let before = (
        rows_of(&conn, works),
        rows_of(&conn, progress),
        rows_of(&conn, notes),
    );
    let work_40 = rows_of(&conn, &format!("SELECT {columns} FROM work WHERE id = 40"));
    assert!(
        !work_40[0].iter().any(|value| value == "Null"),
        "the fixture's work 40 must fill every column for a swap to show: {work_40:?}"
    );

    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");

    assert_eq!(
        rows_of(&conn, works),
        before.0,
        "the rebuild changed a work"
    );
    assert_eq!(
        rows_of(&conn, progress),
        before.1,
        "a reading position moved or went"
    );
    assert_eq!(rows_of(&conn, notes), before.2, "a note moved or went");
}

#[test]
fn migration_15_moves_each_root_grant_to_that_roots_library() {
    let conn = a_schema_14_library();
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");
    assert_eq!(
        library_names(
            &conn,
            "SELECT ul.user_id, l.name FROM user_library ul JOIN library l ON l.id = ul.library_id \
             ORDER BY l.name"
        ),
        vec![
            (2, Some("/srv/a/Volumes".to_string())),
            (2, Some("Chapters".to_string())),
        ]
    );
    assert!(
        !table_names(&conn).iter().any(|name| name == "user_root"),
        "user_root is gone"
    );
}

/// `DROP TABLE work` takes migration 001's search triggers and migration 014's
/// counter triggers with it. `structure::tests` checks the counter's on a
/// fresh database; this checks both over rows that predate the rebuild.
#[test]
fn migration_15_leaves_search_and_the_structure_counter_working_on_work() {
    let conn = a_schema_14_library();
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");

    let matching = |term: &str| -> Vec<i64> {
        let mut stmt = conn
            .prepare("SELECT rowid FROM work_fts WHERE work_fts MATCH ?1 ORDER BY rowid")
            .expect("prepares");
        stmt.query_map([term], |r| r.get(0))
            .expect("searches")
            .collect::<rusqlite::Result<_>>()
            .expect("reads")
    };
    assert_eq!(
        matching("Beta"),
        vec![20, 30, 40],
        "the index survived the rebuild"
    );

    let before = crate::structure::version(&conn).expect("reads the counter");
    conn.execute("UPDATE work SET title = 'Gamma v02' WHERE id = 30", [])
        .expect("renames a work");
    assert_eq!(matching("Gamma"), vec![30], "work_au is back");
    assert!(
        crate::structure::version(&conn).expect("reads the counter") > before,
        "structure_work_upd is back"
    );
    conn.execute(
        "INSERT INTO work_fts (work_fts) VALUES ('integrity-check')",
        [],
    )
    .expect("the search index agrees with work");
}

/// Every index and trigger `work` had before the rebuild is back, word for
/// word. The case above exercises two of the triggers by what they do; this
/// pins all of them, and the index, by their definitions. Automatic indexes
/// have no `sql` and are left out: the constraints they serve are the ones
/// the rebuild changes.
#[test]
fn migration_15_recreates_every_index_and_trigger_work_had() {
    let conn = a_schema_14_library();
    let objects = "SELECT type, name, sql FROM sqlite_master \
                   WHERE tbl_name = 'work' AND type IN ('index', 'trigger') AND sql IS NOT NULL \
                   ORDER BY name";
    let before = rows_of(&conn, objects);

    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");

    assert_eq!(
        rows_of(&conn, objects),
        before,
        "the rebuild lost or changed an index or trigger on work"
    );
}

/// Ids for the trigger cases, with library ids that differ from root ids so a
/// statement joining the wrong pair cannot pass by coincidence. In the shape of
/// versions 15 to 18, where a directory names its library in `root.library_id`;
/// [`TWO_LINKED_LIBRARIES`] is the same store as a link.
const TWO_DIR_LIBRARY: &str = "
    INSERT INTO library (id, name) VALUES (70, 'Shelf'), (80, 'Other');
    INSERT INTO root (id, path, library_id) VALUES
      (7, '/srv/manga', 70), (8, '/srv/raw', 70), (9, '/srv/other', 80);
";

/// A directory added with no library is filed under one of its own, named in
/// Rust by `scan::own_library_name` and linked in the add's transaction.
#[test]
fn a_root_written_without_a_library_is_filed_under_one_of_its_own() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migrates");
    for path in ["/x/Extras", "/y/Extras", "/"] {
        crate::scan::insert_root(
            &conn,
            std::path::Path::new(path),
            crate::scan::InLibrary::Own,
            None,
        )
        .unwrap_or_else(|e| panic!("{path}: {e}"));
    }
    assert_eq!(
        library_names(
            &conn,
            "SELECT r.id, l.name FROM root r LEFT JOIN library_root lr ON lr.root_id = r.id
               LEFT JOIN library l ON l.id = lr.library_id ORDER BY r.id"
        ),
        vec![
            (1, Some("Extras".to_string())),
            (2, Some("/y/Extras".to_string())),
            (3, Some("/".to_string())),
        ],
        "a taken name falls back to the whole path, and so does a path with no last component"
    );
}

/// The add strips every character `libraries::trim_name` strips, each on its
/// own at both ends of a directory's name, and keeps one that is not white
/// space. A name taken in another case is taken.
#[test]
fn a_root_written_without_a_library_is_named_without_white_space_or_a_case_clash() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migrates");
    let add = |path: &str| {
        crate::scan::insert_root(
            &conn,
            std::path::Path::new(path),
            crate::scan::InLibrary::Own,
            None,
        )
        .unwrap_or_else(|e| panic!("a root at {path:?}: {e}"));
    };
    let name_of_root = |path: &str| -> String {
        conn.query_row(
            "SELECT l.name FROM root r JOIN library_root lr ON lr.root_id = r.id
               JOIN library l ON l.id = lr.library_id WHERE r.path = ?1",
            [path],
            |row| row.get(0),
        )
        .expect("the root has a library")
    };

    let spaces = (0..=0x10_FFFF_u32)
        .filter_map(char::from_u32)
        .filter(|c| c.is_whitespace());
    for (n, c) in spaces.enumerate() {
        let path = format!("/w{n}/{c}Leaf{n}{c}");
        add(&path);
        assert_eq!(
            name_of_root(&path),
            format!("Leaf{n}"),
            "U+{:04X}",
            u32::from(c)
        );

        // A component that is only the character is none, so the whole path
        // names the library, stripped the same way.
        let bare = format!("/b{n}/{c}");
        add(&bare);
        assert_eq!(
            name_of_root(&bare),
            format!("/b{n}/"),
            "U+{:04X}",
            u32::from(c)
        );
    }

    add("/z/\u{200B}Zero\u{200B}");
    assert_eq!(
        name_of_root("/z/\u{200B}Zero\u{200B}"),
        "\u{200B}Zero\u{200B}"
    );

    add("/x/Extras");
    add("/y/EXTRAS");
    assert_eq!(name_of_root("/y/EXTRAS"), "/y/EXTRAS");
}

/// **Migration 16 brings the names already stored under both rules.** A name
/// that is an older library's once stripped and folded keeps its id beside
/// it; every other name is stripped; one that is only white space is left.
/// `' Manga '` would collide with `'Manga'` on `library.name`'s own UNIQUE if
/// it were stripped first, so the order of the two steps is held too.
#[test]
fn migration_16_strips_names_and_keeps_an_id_beside_a_name_another_holds() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..15]).expect("migrates to 15");
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES
           (1, 'Manga'), (2, ' Manga '), (3, 'MANGA'), (4, 'Comics' || char(9)), (5, char(9)), (6, ' ');",
    )
    .expect("six libraries");

    migrate(&conn).expect("migrates to 16");

    assert_eq!(
        library_names(&conn, "SELECT id, name FROM library ORDER BY id"),
        vec![
            (1, Some("Manga".to_string())),
            (2, Some("Manga (2)".to_string())),
            (3, Some("MANGA (3)".to_string())),
            (4, Some("Comics".to_string())),
            (5, Some("\t".to_string())),
            (6, Some(" ".to_string())),
        ]
    );
    let refused = conn
        .execute("INSERT INTO library (name) VALUES ('COMICS')", [])
        .expect_err("one name in another case");
    assert!(refused.to_string().contains("UNIQUE"), "{refused}");
}

/// **Migration 17 changes no account's view.** An account holding a grant
/// row is set to "only these" and still sees its directories; one holding none
/// stays "every library". An administrator's rows count like anyone's, so a
/// demotion still restores them.
#[test]
fn migration_17_restricts_exactly_the_accounts_that_hold_a_grant() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..16]).expect("migrates to 16");
    conn.execute_batch(TWO_DIR_LIBRARY).expect("seeds");
    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash, role) VALUES
           (2, 'granted', 'x', 'user'), (3, 'open', 'x', 'user'), (4, 'boss', 'x', 'admin');
         INSERT INTO user_library (user_id, library_id) VALUES (2, 70), (4, 80);",
    )
    .expect("an account with a grant, one without, and an administrator with one");

    migrate(&conn).expect("migrates to 17");

    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, every_library FROM user WHERE id IN (2, 3, 4) ORDER BY id"
        ),
        vec![
            vec!["Integer(2)".to_string(), "Integer(0)".to_string()],
            vec!["Integer(3)".to_string(), "Integer(1)".to_string()],
            vec!["Integer(4)".to_string(), "Integer(0)".to_string()],
        ]
    );
    assert_eq!(
        crate::account::access_for(&conn, 2).expect("reads"),
        crate::account::Access::Only {
            roots: vec![7, 8],
            libraries: vec![70],
        },
        "the granted account still sees Shelf's two directories"
    );
    assert_eq!(
        crate::account::access_for(&conn, 3).expect("reads"),
        crate::account::Access::Every,
        "the account with no grant still sees every library"
    );
    let widened = conn
        .execute("UPDATE user SET every_library = 2 WHERE id = 3", [])
        .expect_err("the column holds 0 or 1 and nothing else");
    assert!(
        widened.to_string().contains("CHECK constraint failed"),
        "{widened}"
    );
}

#[test]
fn a_library_goes_with_its_last_root_and_takes_its_grants_with_it() {
    let library = crate::Library::open_in_memory().expect("library");
    let conn = library.conn();
    conn.execute_batch(TWO_LINKED_LIBRARIES).expect("seeds");
    conn.execute(
        "INSERT INTO user_library (user_id, library_id) VALUES (1, 70)",
        [],
    )
    .expect("grants Shelf");

    conn.execute("DELETE FROM root WHERE id = 7", [])
        .expect("removes one directory");
    let shelf = |conn: &Connection| -> (i64, i64) {
        conn.query_row(
            "SELECT (SELECT count(*) FROM library WHERE id = 70),
                    (SELECT count(*) FROM user_library WHERE library_id = 70)",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads")
    };
    assert_eq!(
        shelf(&conn),
        (1, 1),
        "a library with a directory left keeps itself and its grant"
    );

    conn.execute("DELETE FROM root WHERE id = 8", [])
        .expect("removes the last directory");
    assert_eq!(
        shelf(&conn),
        (0, 0),
        "the library and its grant went with its last directory"
    );
}

#[test]
fn a_library_goes_when_its_last_root_moves_away_and_its_works_stay() {
    let library = crate::Library::open_in_memory().expect("library");
    let conn = library.conn();
    conn.execute_batch(TWO_LINKED_LIBRARIES).expect("seeds");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 's', 'T', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (10, 1, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (100, 10, 0, '/srv/other/v01.cbz', 'h', 1, 9);",
    )
    .expect("a work under Other's directory");

    conn.execute(
        "UPDATE library_root SET library_id = 70 WHERE library_id = 80 AND root_id = 9",
        [],
    )
    .expect("moves Other's one directory into Shelf");

    let (libraries, works, held): (i64, i64, i64) = conn
        .query_row(
            "SELECT (SELECT count(*) FROM library WHERE id = 80),
                    (SELECT count(*) FROM work WHERE id = 1),
                    (SELECT count(*) FROM member_root WHERE member_id = 100 AND root_id = 9)",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("reads");
    assert_eq!(libraries, 0, "Other had no directory left");
    assert_eq!(works, 1, "its work is kept");
    assert_eq!(held, 1, "and still held under the directory that moved");
}

/// [`TWO_LINKED_LIBRARIES`], two accounts, and `grants` as `(user_id,
/// library_id)` rows. Each granted account is set to "only these", as
/// [`crate::account::grant_library`] sets it.
fn libraries_granted(grants: &str) -> crate::Library {
    let library = crate::Library::open_in_memory().expect("library");
    {
        let conn = library.conn();
        conn.execute_batch(TWO_LINKED_LIBRARIES).expect("seeds");
        conn.execute_batch(&format!(
            "INSERT INTO user (id, name, password_hash) VALUES (2, 'a', 'x'), (3, 'b', 'x');
             INSERT INTO user_library (user_id, library_id) VALUES {grants};
             UPDATE user SET every_library = 0 WHERE id IN (SELECT user_id FROM user_library);"
        ))
        .expect("seeds the grants");
    }
    library
}

/// **Nothing in the store keeps an only grant's last directory.** Deleting,
/// moving away or unlinking `Other`'s one directory succeeds while account 2
/// is granted `Other` and nothing else, administrator or not: the library and
/// its grant go, and the account is left seeing no library, never every
/// library. Account 3 keeps its grant of `Shelf`. An unlink needs the
/// directory linked to `Shelf` first, since a directory keeps one library.
#[test]
fn the_last_root_of_an_accounts_only_library_can_be_deleted_or_moved_away() {
    for role in ["user", "admin"] {
        for (first, statement) in [
            ("", "DELETE FROM root WHERE id = 9"),
            (
                "",
                "UPDATE library_root SET library_id = 70 WHERE library_id = 80 AND root_id = 9",
            ),
            (
                "INSERT INTO library_root (library_id, root_id) VALUES (70, 9)",
                "DELETE FROM library_root WHERE library_id = 80 AND root_id = 9",
            ),
        ] {
            let library = libraries_granted("(2, 80), (3, 70)");
            let conn = library.conn();
            conn.execute("UPDATE user SET role = ?1 WHERE id = 2", [role])
                .expect("sets account 2's role");
            conn.execute_batch(first)
                .unwrap_or_else(|e| panic!("{role}, {first}: {e}"));

            let changed = conn
                .execute(statement, [])
                .unwrap_or_else(|e| panic!("{role}, {statement}: {e}"));

            assert_eq!(changed, 1, "{role}, {statement}");
            assert_eq!(
                rows_of(
                    &conn,
                    "SELECT (SELECT count(*) FROM library WHERE id = 80),
                            (SELECT count(*) FROM user_library WHERE user_id = 2)"
                ),
                vec![vec!["Integer(0)".to_string(), "Integer(0)".to_string()]],
                "{role}, {statement}: Other and its grant went with its last directory"
            );
            assert_eq!(
                crate::account::access_for(&conn, 2).expect("reads"),
                crate::account::Access::roots(Vec::new()),
                "{role}, {statement}: the account sees no library"
            );
            assert_eq!(
                crate::account::libraries_for(&conn, 3).expect("reads"),
                vec![70],
                "{role}, {statement}: account 3 keeps its grant of Shelf"
            );
        }
    }
}

#[test]
fn a_content_key_and_a_slug_are_each_unique_across_the_store() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys");
    migrate(&conn).expect("migrates");
    let insert = |key: &str, slug: &str| {
        conn.execute(
            "INSERT INTO work (content_key, slug, title, reading, hub)
             VALUES (?1, ?2, 'T', 'rtl', 'raw')",
            rusqlite::params![key, slug],
        )
    };
    insert("same", "first").expect("the first work of this content");
    let twice = insert("same", "second").expect_err("the same content is one work");
    assert!(twice.to_string().contains("work.content_key"), "{twice}");
    let slug = insert("fresh", "first").expect_err("a slug names one work");
    assert!(slug.to_string().contains("work.slug"), "{slug}");
}

/// A store at version 17 holding two copies of one volume, filed under
/// libraries A and B, in two series of one title. Each copy holds one of
/// everything that names a work or its edition, and each series one of
/// everything that names a series, so the rows of the copy that goes stand
/// beside the rows of the one that stays. Work 3 has its own content and is
/// placed in series 2 by hand, and series 1's cover is the younger copy.
const SCHEMA_17_COPIES: &str = "
    INSERT INTO library (id, name) VALUES (70, 'A'), (80, 'B');
    INSERT INTO root (id, path, library_id) VALUES (7, '/srv/a', 70), (8, '/srv/b', 80);
    INSERT INTO series (id, sort_title, library_id) VALUES (1, 'Foo', 70), (2, 'Foo', 80);
    INSERT INTO series_title (series_id, title, kind, is_primary) VALUES
      (1, 'Foo', 'english', 1), (2, 'Foo', 'english', 1), (2, 'Fuu', 'alt', 0);
    INSERT INTO tag (id, name) VALUES (1, 'drama');
    INSERT INTO series_tag (series_id, tag_id) VALUES (1, 1), (2, 1);
    INSERT INTO external_id (series_id, provider, external_id) VALUES
      (1, 'anilist', '1'), (2, 'anilist', '2');
    INSERT INTO proposal (id, kind, subject_id, target_id, score, reason) VALUES
      (1, 'same-series', 2, NULL, 1.0, 'names series 2 as its subject'),
      (2, 'edition-of', 1, 2, 1.0, 'names series 2 as its target'),
      (3, 'same-series', 1, NULL, 1.0, 'names series 1 alone');
    INSERT INTO work (id, content_key, slug, series_id, series_id_hand, title, reading, hub,
                      library_id) VALUES
      (1, 'same', 'foo-a', 1, NULL, 'Foo', 'rtl', 'raw', 70),
      (2, 'same', 'foo-b', 2, NULL, 'Foo', 'rtl', 'raw', 80),
      (3, 'own', 'foo-2', 2, 2, 'Foo 2', 'rtl', 'raw', 80);
    UPDATE series SET cover_work_id = 2 WHERE id = 1;
    INSERT INTO edition (id, work_id, key, label) VALUES (10, 1, 'raw', 'Raw'), (20, 2, 'raw', 'Raw');
    INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
      (100, 10, 0, '/srv/a/Foo/v01.cbz', 'h', 10, 7),
      (200, 20, 0, '/srv/b/Foo/v01.cbz', 'h', 10, 8);
    INSERT INTO page_flag (edition_id, kind, page) VALUES (10, 'spread', 3), (20, 'spread', 3);
    INSERT INTO alignment (id, work_id, from_key, to_key, by) VALUES
      (11, 1, 'raw', 'en', 'solver'), (21, 2, 'raw', 'en', 'solver');
    INSERT INTO run (alignment_id, ordinal, a_start_page, a_end_page) VALUES (11, 0, 1, 9), (21, 0, 1, 9);
    INSERT INTO truth_page (work_id, edition, page) VALUES (1, 'raw', 2), (2, 'raw', 2);
    INSERT INTO truth_box (work_id, edition, page, x, y, w, h, kind) VALUES
      (1, 'raw', 2, 0, 0, 1, 1, 'text'), (2, 'raw', 2, 0, 0, 1, 1, 'text');
    INSERT INTO truth_member (work_id, edition, ordinal, sha256) VALUES (1, 'raw', 0, 'h'), (2, 'raw', 0, 'h');
    INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, 1, 'raw', 3), (1, 2, 'raw', 5);
    INSERT INTO note (user_id, id, work_id, edition, slot, body, created, updated) VALUES
      (1, 'n1', 1, 'raw', 2, 'kept', 'now', 'now'), (1, 'n2', 2, 'raw', 2, 'gone', 'now', 'now');
    INSERT INTO work_tag (work_id, tag_id) VALUES (1, 1), (2, 1);
    INSERT INTO person (id, name) VALUES (1, 'Author');
    INSERT INTO credit (person_id, role, work_id, edition_id, series_id) VALUES
      (1, 'author', 1, NULL, NULL), (1, 'author', 2, NULL, NULL),
      (1, 'translator', NULL, 10, NULL), (1, 'translator', NULL, 20, NULL),
      (1, 'artist', NULL, NULL, 1), (1, 'artist', NULL, NULL, 2);
    INSERT INTO collection (id, name) VALUES (1, 'Shelf');
    INSERT INTO collection_item (collection_id, ordinal, work_id, series_id) VALUES
      (1, 0, 1, NULL), (1, 1, 2, NULL), (1, 2, NULL, 1), (1, 3, NULL, 2);
    INSERT INTO migrated_document (work_id, document) VALUES (1, 'library'), (2, 'library');
";

/// Every table that names a work, its edition or its alignment, with the ids
/// it names, so the copy that stays and the one that goes read side by side.
const ROWS_NAMING_A_WORK: &str = "
    SELECT 'work', group_concat(id) FROM (SELECT id FROM work ORDER BY id)
    UNION ALL SELECT 'edition of work', group_concat(work_id) FROM (SELECT work_id FROM edition ORDER BY 1)
    UNION ALL SELECT 'member of edition', group_concat(edition_id) FROM (SELECT edition_id FROM member ORDER BY 1)
    UNION ALL SELECT 'page_flag of edition', group_concat(edition_id) FROM (SELECT edition_id FROM page_flag ORDER BY 1)
    UNION ALL SELECT 'credit of edition', group_concat(edition_id) FROM (SELECT edition_id FROM credit WHERE edition_id IS NOT NULL ORDER BY 1)
    UNION ALL SELECT 'credit of work', group_concat(work_id) FROM (SELECT work_id FROM credit WHERE work_id IS NOT NULL ORDER BY 1)
    UNION ALL SELECT 'alignment of work', group_concat(work_id) FROM (SELECT work_id FROM alignment ORDER BY 1)
    UNION ALL SELECT 'run of alignment', group_concat(alignment_id) FROM (SELECT alignment_id FROM run ORDER BY 1)
    UNION ALL SELECT 'truth_page of work', group_concat(work_id) FROM (SELECT work_id FROM truth_page ORDER BY 1)
    UNION ALL SELECT 'truth_box of work', group_concat(work_id) FROM (SELECT work_id FROM truth_box ORDER BY 1)
    UNION ALL SELECT 'truth_member of work', group_concat(work_id) FROM (SELECT work_id FROM truth_member ORDER BY 1)
    UNION ALL SELECT 'progress of work', group_concat(work_id) FROM (SELECT work_id FROM progress ORDER BY 1)
    UNION ALL SELECT 'note of work', group_concat(work_id) FROM (SELECT work_id FROM note ORDER BY 1)
    UNION ALL SELECT 'work_tag of work', group_concat(work_id) FROM (SELECT work_id FROM work_tag ORDER BY 1)
    UNION ALL SELECT 'collection_item of work', group_concat(work_id) FROM (SELECT work_id FROM collection_item WHERE work_id IS NOT NULL ORDER BY 1)
    UNION ALL SELECT 'migrated_document of work', group_concat(work_id) FROM (SELECT work_id FROM migrated_document ORDER BY 1)
";

/// Every table that names a series, with the ids it names.
const ROWS_NAMING_A_SERIES: &str = "
    SELECT 'series', group_concat(id) FROM (SELECT id FROM series ORDER BY id)
    UNION ALL SELECT 'series_title of series', group_concat(series_id) FROM (SELECT series_id FROM series_title ORDER BY 1)
    UNION ALL SELECT 'series_tag of series', group_concat(series_id) FROM (SELECT series_id FROM series_tag ORDER BY 1)
    UNION ALL SELECT 'external_id of series', group_concat(series_id) FROM (SELECT series_id FROM external_id ORDER BY 1)
    UNION ALL SELECT 'credit of series', group_concat(series_id) FROM (SELECT series_id FROM credit WHERE series_id IS NOT NULL ORDER BY 1)
    UNION ALL SELECT 'collection_item of series', group_concat(series_id) FROM (SELECT series_id FROM collection_item WHERE series_id IS NOT NULL ORDER BY 1)
    UNION ALL SELECT 'proposal', group_concat(id) FROM (SELECT id FROM proposal ORDER BY id)
";

/// `sql`'s `(label, ids)` rows, an empty table reading as an empty string.
fn census(conn: &Connection, sql: &str) -> Vec<(String, String)> {
    let mut stmt = conn.prepare(sql).expect(sql);
    stmt.query_map([], |row| {
        Ok((
            row.get(0)?,
            row.get::<_, Option<String>>(1)?.unwrap_or_default(),
        ))
    })
    .expect(sql)
    .collect::<rusqlite::Result<Vec<_>>>()
    .expect(sql)
}

/// `labels` paired with `ids`, in order, for comparing with a [`census`].
fn expected(labels: &[&str], ids: &[&str]) -> Vec<(String, String)> {
    assert_eq!(labels.len(), ids.len(), "one id list per label");
    labels
        .iter()
        .zip(ids)
        .map(|(label, ids)| ((*label).to_string(), (*ids).to_string()))
        .collect()
}

const WORK_LABELS: [&str; 16] = [
    "work",
    "edition of work",
    "member of edition",
    "page_flag of edition",
    "credit of edition",
    "credit of work",
    "alignment of work",
    "run of alignment",
    "truth_page of work",
    "truth_box of work",
    "truth_member of work",
    "progress of work",
    "note of work",
    "work_tag of work",
    "collection_item of work",
    "migrated_document of work",
];

const SERIES_LABELS: [&str; 7] = [
    "series",
    "series_title of series",
    "series_tag of series",
    "external_id of series",
    "credit of series",
    "collection_item of series",
    "proposal",
];

/// [`SCHEMA_17_COPIES`] at version 17, foreign keys on as `Library::open`
/// sets them.
fn a_schema_17_store_with_copies() -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..17]).expect("migrates to 17");
    conn.execute_batch(SCHEMA_17_COPIES)
        .expect("seeds two copies of one volume");
    conn
}

/// **Migration 18 keeps the oldest copy and takes the rest whole.** Of the
/// two works of one content key, work 1 stands with every row naming it, and
/// work 2 goes with every row naming it, its edition or its alignment. Of the
/// two series titled `Foo`, series 1 stands and series 2 goes with its titles,
/// tags, external ids, credits, collection place and both proposals naming it.
#[test]
fn migration_18_keeps_the_oldest_copy_of_a_work_and_of_a_series_and_takes_the_rest() {
    let conn = a_schema_17_store_with_copies();
    assert_eq!(
        census(&conn, ROWS_NAMING_A_WORK),
        expected(
            &WORK_LABELS,
            &[
                "1,2,3", "1,2", "10,20", "10,20", "10,20", "1,2", "1,2", "11,21", "1,2", "1,2",
                "1,2", "1,2", "1,2", "1,2", "1,2", "1,2",
            ]
        ),
        "the fixture: each copy holds one row of every table naming a work"
    );
    assert_eq!(
        census(&conn, ROWS_NAMING_A_SERIES),
        expected(
            &SERIES_LABELS,
            &["1,2", "1,2,2", "1,2", "1,2", "1,2", "1,2", "1,2,3"]
        ),
        "the fixture: each series holds a row of every table naming a series, series 2 two titles"
    );

    migrate(&conn).expect("migrates to 18");

    assert_eq!(
        census(&conn, ROWS_NAMING_A_WORK),
        expected(
            &WORK_LABELS,
            &[
                "1,3", "1", "10", "10", "10", "1", "1", "11", "1", "1", "1", "1", "1", "1", "1",
                "1",
            ]
        ),
        "work 1 stands with its rows, and work 2 went with every row naming it"
    );
    assert_eq!(
        census(&conn, ROWS_NAMING_A_SERIES),
        expected(&SERIES_LABELS, &["1", "1", "1", "1", "1", "1", "3"]),
        "series 1 stands with its rows, and series 2 went with every row naming it"
    );
}

/// **A work of the series that went is moved to the one kept**, by both its
/// derived and its hand placement, and a cover naming the copy that went is
/// cleared: `series.cover_work_id` has no foreign key to refuse it.
#[test]
fn migration_18_moves_works_to_the_kept_series_and_clears_a_cover_that_went() {
    let conn = a_schema_17_store_with_copies();

    migrate(&conn).expect("migrates to 18");

    assert_eq!(
        rows_of(
            &conn,
            "SELECT series_id, series_id_hand FROM work WHERE id = 3"
        ),
        vec![vec!["Integer(1)".to_string(), "Integer(1)".to_string()]],
        "work 3 is in series 1, by derivation and by hand"
    );
    assert_eq!(
        rows_of(&conn, "SELECT cover_work_id FROM series WHERE id = 1"),
        vec![vec!["Null".to_string()]],
        "series 1's cover named the copy that went"
    );
}

/// **The store migration 18 leaves opens with its constraints met.** No
/// foreign key is left dangling, the search index holds the kept works and
/// agrees with `work`, and a second work of a kept content key is refused.
#[test]
fn migration_18_leaves_no_orphan_a_search_index_of_the_kept_works_and_one_work_per_content() {
    let conn = a_schema_17_store_with_copies();

    migrate(&conn).expect("migrates to 18");

    assert_eq!(
        rows_of(&conn, "SELECT * FROM pragma_foreign_key_check"),
        Vec::<Vec<String>>::new(),
        "no row names one that went"
    );
    let matching = {
        let mut stmt = conn
            .prepare("SELECT rowid FROM work_fts WHERE work_fts MATCH 'Foo' ORDER BY rowid")
            .expect("prepares");
        stmt.query_map([], |r| r.get::<_, i64>(0))
            .expect("searches")
            .collect::<rusqlite::Result<Vec<_>>>()
            .expect("reads")
    };
    assert_eq!(
        matching,
        vec![1, 3],
        "the search index holds the kept works"
    );
    conn.execute(
        "INSERT INTO work_fts (work_fts) VALUES ('integrity-check')",
        [],
    )
    .expect("the search index agrees with work");

    let twice = conn
        .execute(
            "INSERT INTO work (content_key, slug, title, reading, hub)
             VALUES ('same', 'foo-again', 'Foo', 'rtl', 'raw')",
            [],
        )
        .expect_err("a second work of work 1's content");
    assert!(twice.to_string().contains("work.content_key"), "{twice}");
}

/// Every index and trigger `work` had at version 17 is back after 18's
/// rebuild, word for word, as at version 15.
#[test]
fn migration_18_recreates_every_index_and_trigger_work_had() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..17]).expect("migrates to 17");
    let objects = "SELECT type, name, sql FROM sqlite_master \
                   WHERE tbl_name = 'work' AND type IN ('index', 'trigger') AND sql IS NOT NULL \
                   ORDER BY name";
    let before = rows_of(&conn, objects);
    assert_eq!(before.len(), 7, "the index and six triggers: {before:?}");

    migrate_with(&conn, &MIGRATIONS[..18]).expect("migrates to 18");

    assert_eq!(
        rows_of(&conn, objects),
        before,
        "the rebuild lost or changed an index or trigger on work"
    );
}

/// The `(member_id, root_id)` rows of `member_root`.
const MEMBER_ROOTS: &str = "SELECT member_id, root_id FROM member_root ORDER BY member_id, root_id";

/// **A member's directories are a set that holds its `root_id`.** Migration
/// 18 fills it from the members it finds, a member under no directory holding
/// none; afterwards an insert adds the directory and a move replaces it. A
/// removed directory takes its rows and leaves the member, including a row no
/// `root_id` names, which only the cascade reaches; a deleted member takes its
/// rows.
#[test]
fn member_root_holds_each_members_directory_whoever_writes_it() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..17]).expect("migrates to 17");
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (70, 'A');
         INSERT INTO root (id, path, library_id) VALUES (7, '/srv/a', 70), (8, '/srv/b', 70);
         INSERT INTO work (id, content_key, slug, title, reading, hub) VALUES (1, 'k', 's', 'T', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (10, 1, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
           (100, 10, 0, '/srv/a/v01.cbz', 'a', 1, 7),
           (101, 10, 1, '/docs/v02.cbz', 'b', 1, NULL);",
    )
    .expect("a member under a directory and one under none");

    migrate(&conn).expect("migrates to 18");
    assert_eq!(
        rows_of(&conn, MEMBER_ROOTS),
        vec![vec!["Integer(100)".to_string(), "Integer(7)".to_string()]],
        "the migration filled the set from member.root_id"
    );

    conn.execute(
        "INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (102, 10, 2, '/srv/b/v03.cbz', 'c', 1, 8)",
        [],
    )
    .expect("inserts a member under /srv/b");
    conn.execute(
        "INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (103, 10, 3, '/docs/v04.cbz', 'd', 1, NULL)",
        [],
    )
    .expect("inserts a member under no directory");
    assert_eq!(
        rows_of(&conn, MEMBER_ROOTS),
        vec![
            vec!["Integer(100)".to_string(), "Integer(7)".to_string()],
            vec!["Integer(102)".to_string(), "Integer(8)".to_string()],
        ],
        "an inserted member's directory joins the set, and none joins for none"
    );

    conn.execute("UPDATE member SET root_id = 7 WHERE id = 102", [])
        .expect("moves member 102 to /srv/a");
    assert_eq!(
        rows_of(&conn, MEMBER_ROOTS),
        vec![
            vec!["Integer(100)".to_string(), "Integer(7)".to_string()],
            vec!["Integer(102)".to_string(), "Integer(7)".to_string()],
        ],
        "the new directory replaced the old one"
    );

    conn.execute(
        "INSERT INTO member_root (member_id, root_id) VALUES (100, 8)",
        [],
    )
    .expect("a second copy of member 100, under /srv/b");
    conn.execute("DELETE FROM root WHERE id = 8", [])
        .expect("removes /srv/b");
    assert_eq!(
        rows_of(&conn, MEMBER_ROOTS),
        vec![
            vec!["Integer(100)".to_string(), "Integer(7)".to_string()],
            vec!["Integer(102)".to_string(), "Integer(7)".to_string()],
        ],
        "the removed directory holds nothing, though no member's root_id named it"
    );

    conn.execute("DELETE FROM member WHERE id = 102", [])
        .expect("deletes member 102");
    assert_eq!(
        rows_of(&conn, MEMBER_ROOTS),
        vec![vec!["Integer(100)".to_string(), "Integer(7)".to_string()]],
        "a deleted member's directories went with it"
    );

    conn.execute("DELETE FROM root WHERE id = 7", [])
        .expect("removes /srv/a");
    assert_eq!(
        rows_of(&conn, MEMBER_ROOTS),
        Vec::<Vec<String>>::new(),
        "the removed directory holds nothing"
    );
    assert_eq!(
        rows_of(&conn, "SELECT count(*) FROM member"),
        vec![vec!["Integer(3)".to_string()]],
        "and no member went with a directory"
    );
}

/// `table`'s column names.
fn columns_of(conn: &Connection, table: &str) -> Vec<String> {
    let mut stmt = conn
        .prepare("SELECT name FROM pragma_table_info(?1) ORDER BY cid")
        .expect("prepares");
    stmt.query_map([table], |r| r.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<Vec<_>>>()
        .expect("reads")
}

/// **A library no longer decides what a work or a series is**: in a fresh
/// store neither table has a `library_id` to file it by.
#[test]
fn a_fresh_store_files_no_work_or_series_under_a_library() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migrates");
    assert_eq!(version(&conn).expect("reads the version"), SCHEMA_VERSION);
    for table in ["work", "series"] {
        let columns = columns_of(&conn, table);
        assert!(!columns.is_empty(), "{table} exists");
        assert!(
            !columns.iter().any(|c| c == "library_id"),
            "{table} has no library: {columns:?}"
        );
    }
}

/// A store at version 18: Shelf holding two directories and Other one, two
/// accounts limited to their grants, and a reading position under Other's
/// directory.
const SCHEMA_18_LIBRARIES: &str = "
    INSERT INTO library (id, name) VALUES (70, 'Shelf'), (80, 'Other');
    INSERT INTO root (id, path, library_id) VALUES
      (7, '/srv/manga', 70), (8, '/srv/raw', 70), (9, '/srv/other', 80);
    INSERT INTO user (id, name, password_hash, every_library) VALUES
      (2, 'a', 'x', 0), (3, 'b', 'x', 0);
    INSERT INTO user_library (user_id, library_id) VALUES (2, 80), (3, 70), (3, 80);
    INSERT INTO work (id, content_key, slug, title, reading, hub)
    VALUES (1, 'k', 's', 'T', 'rtl', 'raw');
    INSERT INTO edition (id, work_id, key, label) VALUES (10, 1, 'raw', 'Raw');
    INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
    VALUES (100, 10, 0, '/srv/other/v01.cbz', 'h', 1, 9);
    INSERT INTO progress (user_id, work_id, edition, slot) VALUES (2, 1, 'raw', 3);
";

/// Every link, as `(library, directory)`.
const LINKS: &str = "SELECT library_id, root_id FROM library_root ORDER BY library_id, root_id";

/// `rows_of`'s rendering of `(library, directory)` pairs.
fn links(pairs: &[(i64, i64)]) -> Vec<Vec<String>> {
    pairs
        .iter()
        .map(|(library, root)| vec![format!("Integer({library})"), format!("Integer({root})")])
        .collect()
}

/// **Migration 19 makes a directory's library a link**: one `library_root`
/// row for each value `root.library_id` held, and the column gone with the
/// three triggers that wrote or read it. The triggers left on the link are
/// the three that keep a directory in a library and a library in a
/// directory. Grants and positions are as they were.
#[test]
fn migration_19_links_each_directory_to_its_library_and_drops_the_column() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..18]).expect("migrates to 18");
    conn.execute_batch(SCHEMA_18_LIBRARIES)
        .expect("seeds a schema-18 store");
    let grants = "SELECT user_id, library_id FROM user_library ORDER BY user_id, library_id";
    let positions =
        "SELECT user_id, work_id, edition, slot FROM progress ORDER BY user_id, work_id";
    let (grants_before, positions_before) = (rows_of(&conn, grants), rows_of(&conn, positions));

    migrate_with(&conn, &MIGRATIONS[..19]).expect("migrates to 19");

    assert_eq!(version(&conn).expect("reads the version"), 19);
    assert_eq!(
        rows_of(&conn, LINKS),
        links(&[(70, 7), (70, 8), (80, 9)]),
        "one link per directory, to the library its column named"
    );
    let columns = columns_of(&conn, "root");
    assert!(
        columns.iter().any(|c| c == "path") && !columns.iter().any(|c| c == "library_id"),
        "root keeps its row and loses the column: {columns:?}"
    );
    assert_eq!(
        rows_of(&conn, grants),
        grants_before,
        "the grants are as they were"
    );
    assert_eq!(
        rows_of(&conn, positions),
        positions_before,
        "the positions are as they were"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT name, tbl_name FROM sqlite_master
              WHERE type = 'trigger' AND (tbl_name IN ('root', 'library_root')
                    OR name IN ('root_gets_a_library', 'library_emptied_by_delete'))
              ORDER BY name"
        ),
        [
            ("library_emptied_by_move", "library_root"),
            ("library_emptied_by_unlink", "library_root"),
            ("root_keeps_a_library", "library_root"),
        ]
        .iter()
        .map(|(name, table)| vec![format!("Text({name:?})"), format!("Text({table:?})")])
        .collect::<Vec<_>>(),
        "no trigger is left on root, and the link has the three"
    );
}

/// A store at version 20 with one reading position and one note, every
/// column given a value so a column the migration disturbed would show.
const SCHEMA_20_POSITION_AND_NOTE: &str = "
    INSERT INTO user (id, name, password_hash, every_library) VALUES (2, 'a', 'x', 1);
    INSERT INTO work (id, content_key, slug, title, reading, hub)
    VALUES (1, 'k', 's', 'T', 'rtl', 'raw');
    INSERT INTO progress (user_id, work_id, edition, slot, updated, completed_at, read_count)
    VALUES (2, 1, 'raw', 3, '2026-11-01 10:00:00', '2026-11-02 11:00:00', 2);
    INSERT INTO note (user_id, id, work_id, edition, slot, rx, ry, rw, rh, color, body,
                      created, updated)
    VALUES (2, 'n1', 1, 'raw', 4, 0.1, 0.2, 0.3, 0.4, 'yellow', 'a body',
            '2026-11-01T10:00:00Z', '2026-11-01T10:05:00Z');
";

/// **Migration 21 gives a reading position and a note a page beside the
/// slot** (O244): four columns at the end of `progress` and of `note`, NULL
/// on the rows already there, which read otherwise as they were. ADD COLUMN
/// rebuilds neither table, so `note_by_work` stands, and `at_half` takes
/// only the two halves.
#[test]
fn migration_21_gives_progress_and_note_a_page_beside_the_slot() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..20]).expect("migrates to 20");
    conn.execute_batch(SCHEMA_20_POSITION_AND_NOTE)
        .expect("seeds a schema-20 store");
    let before: Vec<_> = ["progress", "note"]
        .iter()
        .map(|table| rows_of(&conn, &format!("SELECT * FROM {table}")))
        .collect();

    migrate_with(&conn, &MIGRATIONS[..21]).expect("migrates to 21");

    assert_eq!(version(&conn).expect("reads the version"), 21);
    for (table, before) in ["progress", "note"].iter().zip(before) {
        let columns = columns_of(&conn, table);
        assert_eq!(
            columns[columns.len().saturating_sub(4)..],
            ["at_sha256", "at_nth", "at_page", "at_half"],
            "{table} ends with the page's four columns: {columns:?}"
        );
        let with_no_page: Vec<Vec<String>> = before
            .into_iter()
            .map(|mut row| {
                row.extend(std::iter::repeat_n("Null".to_string(), 4));
                row
            })
            .collect();
        assert_eq!(
            rows_of(&conn, &format!("SELECT * FROM {table}")),
            with_no_page,
            "{table}'s row is as it was, naming no page"
        );
        let refused = conn
            .execute(&format!("UPDATE {table} SET at_half = 'middle'"), [])
            .expect_err(&format!("{table} refuses a half that is not one"));
        assert!(
            refused.to_string().contains("CHECK constraint failed"),
            "{table} refuses it by its CHECK: {refused}"
        );
        assert_eq!(
            conn.execute(&format!("UPDATE {table} SET at_half = 'left'"), []),
            Ok(1),
            "{table} takes a half"
        );
        assert_eq!(
            conn.execute(&format!("UPDATE {table} SET at_half = 'right'"), []),
            Ok(1),
            "{table} takes the other half"
        );
    }
    assert_eq!(
        rows_of(
            &conn,
            "SELECT tbl_name FROM sqlite_master WHERE type = 'index' AND name = 'note_by_work'"
        ),
        vec![vec!["Text(\"note\")".to_string()]],
        "note_by_work stands"
    );
}

/// **Migration 22 gives a stamp a memory of the digests it moved** (O240):
/// `stamp_alias`, one row per work, edition and old `(digest, occurrence)`,
/// which a work's removal takes with it.
#[test]
fn migration_22_gives_a_stamp_a_memory_of_the_digests_it_moved() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..21]).expect("migrates to 21");
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 's', 'T', 'rtl', 'raw')",
        [],
    )
    .expect("seeds a schema-21 work");

    migrate_with(&conn, &MIGRATIONS[..22]).expect("migrates to 22");

    assert_eq!(version(&conn).expect("reads the version"), 22);
    assert_eq!(
        columns_of(&conn, "stamp_alias"),
        [
            "work_id",
            "edition",
            "was_sha256",
            "was_nth",
            "now_sha256",
            "now_nth"
        ],
        "stamp_alias's six columns, in order"
    );
    let alias = "INSERT INTO stamp_alias
                   (work_id, edition, was_sha256, was_nth, now_sha256, now_nth)
                 VALUES (1, 'raw', 'aa', 0, ?1, ?2)";
    assert_eq!(
        conn.execute(alias, rusqlite::params!["bb", 0]),
        Ok(1),
        "an alias inserts"
    );
    let refused = conn
        .execute(alias, rusqlite::params!["cc", 1])
        .expect_err("a second alias of the same digest and occurrence is refused");
    assert!(
        refused.to_string().contains(
            "UNIQUE constraint failed: stamp_alias.work_id, stamp_alias.edition, \
             stamp_alias.was_sha256, stamp_alias.was_nth"
        ),
        "refused by the primary key: {refused}"
    );

    assert_eq!(
        conn.execute("DELETE FROM work WHERE id = 1", []),
        Ok(1),
        "the work is deleted"
    );
    assert_eq!(
        rows_of(&conn, "SELECT * FROM stamp_alias"),
        Vec::<Vec<String>>::new(),
        "its alias went with it"
    );
}

#[test]
fn migration_24_gives_a_scanned_file_a_title_and_has_each_book_read_again() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..23]).expect("migrates to 23");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (7, '/srv/books');
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages)
         VALUES (7, 'a.epub', 'file', 'epub-reflow', 10, 100, 3),
                (7, 'b.cbz', 'file', 'zip', 10, 100, 2);",
    )
    .expect("seeds two schema-23 entries");

    migrate_with(&conn, &MIGRATIONS[..24]).expect("migrates to 24");

    assert_eq!(version(&conn).expect("reads the version"), 24);
    assert_eq!(
        rows_of(
            &conn,
            "SELECT rel_path, mtime, pages, title FROM scan_entry ORDER BY rel_path"
        ),
        [
            [r#"Text("a.epub")"#, "Integer(-1)", "Integer(3)", "Null"],
            [r#"Text("b.cbz")"#, "Integer(100)", "Integer(2)", "Null"]
        ],
        "the book is set to have moved, and nothing else"
    );
}

#[test]
fn migration_25_gives_a_note_a_run_of_text_and_a_book_its_pins() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..24]).expect("migrates to 24");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 's', 'T', 'ltr', 'en');
         INSERT INTO note (id, user_id, work_id, edition, slot, body, created, updated)
         VALUES ('n', 1, 1, 'en', 3, 'b', 'c', 'u');",
    )
    .expect("seeds a schema-24 note");

    migrate_with(&conn, &MIGRATIONS[..25]).expect("migrates to 25");

    assert_eq!(version(&conn).expect("reads the version"), 25);
    assert_eq!(
        rows_of(&conn, "SELECT id, ts, te FROM note"),
        [[r#"Text("n")"#, "Null", "Null"]],
        "an existing note marks no run of text"
    );
    assert_eq!(
        columns_of(&conn, "book_pin"),
        ["work_id", "edition", "hub_block", "block"]
    );
    let pin = "INSERT INTO book_pin (work_id, edition, hub_block, block) VALUES (1, 'ko', ?1, ?2)";
    assert_eq!(conn.execute(pin, rusqlite::params![2, 3]), Ok(1));
    assert!(
        conn.execute(pin, rusqlite::params![2, 4]).is_err(),
        "one pin a hub block and edition"
    );
    conn.execute("DELETE FROM work WHERE id = 1", [])
        .expect("removes the work");
    assert_eq!(
        rows_of(&conn, "SELECT * FROM book_pin"),
        Vec::<Vec<String>>::new(),
        "its pins went with it"
    );
}

/// No directory already in the store was paused by a cancel, and one the
/// migration paused would never be scanned again until Scan was pressed.
#[test]
fn the_migration_gives_every_directory_a_paused_at_of_null() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..25]).expect("migrates to 25");
    conn.execute_batch(
        "INSERT INTO root (id, path, last_scan_at, last_scan_status)
         VALUES (7, '/srv/manga', '2026-11-10 12:00:00', 'ok'), (8, '/srv/raw', NULL, NULL);",
    )
    .expect("seeds a scanned and a never-scanned schema-25 directory");

    migrate_with(&conn, &MIGRATIONS[..26]).expect("migrates to 26");

    assert_eq!(version(&conn).expect("reads the version"), 26);
    assert_eq!(
        rows_of(&conn, "SELECT id, paused_at FROM root ORDER BY id"),
        [["Integer(7)", "Null"], ["Integer(8)", "Null"]],
        "no directory is paused"
    );
}

/// No entry in the store was counted under a reader signature, so the first
/// scan after the upgrade counts each file once more; a signature written here
/// would keep a count this reader takes differently.
#[test]
fn the_migration_gives_every_entry_a_counted_by_of_null() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..28]).expect("migrates to 28");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (7, '/srv/manga');
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages)
         VALUES (7, '', 'dir', 'dir', 0, 100, 3), (7, 'a.cbz', 'file', 'zip', 10, 100, 3);",
    )
    .expect("seeds a schema-28 folder and archive");

    migrate_with(&conn, &MIGRATIONS[..29]).expect("migrates to 29");

    assert_eq!(version(&conn).expect("reads the version"), 29);
    assert_eq!(
        rows_of(
            &conn,
            "SELECT rel_path, counted_by FROM scan_entry ORDER BY rel_path"
        ),
        [[r#"Text("")"#, "Null"], [r#"Text("a.cbz")"#, "Null"]],
        "no entry was counted under a signature"
    );
}

/// A build that read PDFs before it admitted them stored each under the PDF
/// signature with no count, which a scan reads as counted, so the file would
/// stay uncounted until it changed. The migration frees those rows and no
/// other: a zip's signature, a counted PDF's, and a PDF stored under none are
/// as they were. Neither layout column holds anything yet.
#[test]
fn the_layout_migration_frees_the_pdf_rows_earlier_builds_stamped() {
    let pdf = crate::scan::tests::PDF_SIGNATURE;
    let zip = taiyaku_read::reader_signature("zip").expect("every build counts a zip");
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..44]).expect("migrates to the version before");
    conn.execute_batch(&format!(
        "INSERT INTO root (id, path) VALUES (7, '/srv/manga');
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages, counted_by)
         VALUES (7, 'a.pdf', 'file', 'pdf', 10, 100, NULL, '{pdf}'),
                (7, 'b.cbz', 'file', 'zip', 10, 100, NULL, '{zip}'),
                (7, 'c.pdf', 'file', 'pdf', 10, 100, NULL, NULL),
                (7, 'd.pdf', 'file', 'pdf', 10, 100, 5, '{pdf}');"
    ))
    .expect("seeds four schema-44 entries");

    migrate_with(&conn, &MIGRATIONS[..45]).expect("migrates through the layout columns");

    assert_eq!(version(&conn).expect("reads the version"), 45);
    // A row as `rows_of` reads it: its path, its signature, and two empty layouts.
    let row = |rel_path: &str, counted_by: Option<&str>| {
        let text = |value: &str| format!("Text({value:?})");
        vec![
            text(rel_path),
            counted_by.map_or_else(|| "Null".to_owned(), text),
            "Null".to_owned(),
            "Null".to_owned(),
        ]
    };
    assert_eq!(
        rows_of(
            &conn,
            "SELECT rel_path, counted_by, layout, held_layout FROM scan_entry ORDER BY rel_path"
        ),
        [
            row("a.pdf", None),
            row("b.cbz", Some(&zip)),
            row("c.pdf", None),
            row("d.pdf", Some(pdf)),
        ]
    );
}

/// Migration 046 adds the EPUB cover and author columns without clearing
/// `mtime`, so recount runs on `reader_signature("epub-reflow")` and keeps
/// every existing `sha256`.
#[test]
fn migration_46_adds_epub_cover_and_author_columns() {
    let zip = taiyaku_read::reader_signature("zip").expect("every build counts a zip");
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..45]).expect("migrates to 45");
    conn.execute_batch(&format!(
        "INSERT INTO root (id, path) VALUES (7, '/srv/books');
         INSERT INTO scan_entry
             (root_id, rel_path, kind, format, size, mtime, pages, sha256, counted_by)
         VALUES (7, 'a.epub', 'file', 'epub-reflow', 10, 12345, 5, 'abc123', NULL),
                (7, 'b.cbz', 'file', 'zip', 10, 12345, 3, 'def456', '{zip}');"
    ))
    .expect("seeds two schema-45 entries");

    migrate_with(&conn, &MIGRATIONS[..46]).expect("migrates to 46");

    assert_eq!(version(&conn).expect("reads the version"), 46);
    assert_eq!(
        rows_of(
            &conn,
            "SELECT rel_path, mtime, sha256, counted_by, cover_entry, held_cover_entry, author,
                    held_author
               FROM scan_entry
              ORDER BY rel_path"
        ),
        [
            [
                r#"Text("a.epub")"#.to_owned(),
                "Integer(12345)".to_owned(),
                r#"Text("abc123")"#.to_owned(),
                "Null".to_owned(),
                "Null".to_owned(),
                "Null".to_owned(),
                "Null".to_owned(),
                "Null".to_owned(),
            ],
            [
                r#"Text("b.cbz")"#.to_owned(),
                "Integer(12345)".to_owned(),
                r#"Text("def456")"#.to_owned(),
                format!("Text({zip:?})"),
                "Null".to_owned(),
                "Null".to_owned(),
                "Null".to_owned(),
                "Null".to_owned(),
            ],
        ]
    );
}

#[test]
fn proposal_processing_from_47() {
    let dir = crate::tests::tempdir("proposal-processing-from-47");
    let db = dir.path().join("library.sqlite");
    let conn = Connection::open(&db).expect("open database");
    migrate_with(&conn, &MIGRATIONS[..47]).expect("migrate to 47");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'colour'), (2, 'raw');
         INSERT INTO rule (id, ordinal, kind, pattern, match_on, set_series)
         VALUES (100, 100, 'prefix', 'Colour/', 'path', 'raw');
         INSERT INTO proposal (id, kind, subject_id, target_id, score, reason, state, created_rule_id)
         VALUES (1, 'edition-of', 1, 2, 2, 'colour edition', 'accepted', 100);",
    )
    .expect("seed a previously accepted proposal");
    let missing = crate::proposal_processing::read(&conn).expect_err("47 has no processing queue");
    assert!(missing.contains("no such table"), "{missing}");

    migrate(&conn).expect("upgrade to the current schema");
    assert_eq!(version(&conn).expect("read schema version"), SCHEMA_VERSION);
    assert_eq!(
        rows_of(&conn, "SELECT state, created_rule_id FROM proposal"),
        [[r#"Text("accepted")"#.to_owned(), "Integer(100)".to_owned()]]
    );
    assert_proposal_processing_idle(&conn);
    drop(conn);

    let conn = Connection::open(&db).expect("reopen database");
    migrate(&conn).expect("migrate on reopen");
    assert_proposal_processing_idle(&conn);
}

fn assert_proposal_processing_idle(conn: &Connection) {
    let state = crate::proposal_processing::read(conn).expect("read processing state");
    assert_eq!((state.requested, state.completed), (0, 0));
    assert!(state.failed_through.is_none());
    assert!(state.latest.is_none());
    assert!(state.problem.is_none());
}

/// Every edition the store holds was placed by its name, so none starts with a
/// pair that brought it in; a pair that goes leaves its edition standing.
#[test]
fn migration_30_adds_the_match_tables_and_joined_by() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..29]).expect("migrates to 29");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'alpha-1', 'Alpha 1', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label, language, kind)
         VALUES (70, 7, 'en', 'English', 'en', 'official');",
    )
    .expect("seeds a schema-29 work and its edition");

    migrate_with(&conn, &MIGRATIONS[..30]).expect("migrates to 30");

    assert_eq!(version(&conn).expect("reads the version"), 30);
    let edition = "SELECT id, work_id, key, label, language, kind, joined_by FROM edition";
    assert_eq!(
        rows_of(&conn, edition),
        [[
            "Integer(70)",
            "Integer(7)",
            r#"Text("en")"#,
            r#"Text("English")"#,
            r#"Text("en")"#,
            r#"Text("official")"#,
            "Null"
        ]],
        "the edition stands, brought in by no pair"
    );
    assert_eq!(
        columns_of(&conn, "content_match"),
        [
            "id",
            "sha_a",
            "sha_b",
            "v",
            "long_paired",
            "a_slots",
            "b_slots",
            "a_pages",
            "b_pages",
            "floor",
            "runs",
            "state",
            "split_by",
            "split_at",
            "split_group",
            "scored_at"
        ]
    );
    assert_eq!(
        columns_of(&conn, "match_lookup"),
        [
            "sha256",
            "fingerprint_version",
            "scorer_version",
            "looked_at"
        ]
    );

    let pair = "INSERT INTO content_match
                  (sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs, state)
                VALUES (?1, ?2, 0.9, 1, 1, 1, 1, 1, '[]', ?3)";
    assert_eq!(
        conn.execute(pair, rusqlite::params!["d-a", "d-b", "scored"]),
        Ok(1),
        "a pair, the smaller digest first"
    );
    for (a, b, state, why) in [
        ("d-b", "d-c", "split", "a split pair"),
        ("d-c", "d-a", "scored", "the larger digest first"),
        ("d-a", "d-a", "scored", "a digest paired with itself"),
        ("d-a", "d-b", "scored", "a pair stored twice"),
        ("d-a", "d-c", "other", "a state neither scored nor split"),
    ] {
        let wrote = conn.execute(pair, rusqlite::params![a, b, state]);
        assert_eq!(wrote.is_ok(), state == "split", "{why}: {wrote:?}");
    }
    conn.execute(
        "UPDATE edition SET joined_by = (SELECT id FROM content_match WHERE sha_a = 'd-a')
          WHERE id = 70",
        [],
    )
    .expect("marks the edition as brought in by d-a's pair");
    conn.execute("DELETE FROM content_match WHERE sha_a = 'd-a'", [])
        .expect("the pair goes");
    assert_eq!(
        rows_of(&conn, "SELECT id, joined_by FROM edition"),
        [["Integer(70)", "Null"]],
        "the edition stands, brought in by no pair"
    );
}

/// A store at version 30 holding three members, `format` on two of them, so a
/// value or a row the migration lost would show. Two sit under a directory,
/// which gives each a `member_root` row; the third came in by import and has
/// neither. The directory's library, its walk's entries and state, the series
/// and a reader's position are there too, so a row another table lost would
/// show as well.
const SCHEMA_30_MEMBERS: &str = "
    INSERT INTO library (id, name) VALUES (70, 'Shelf');
    INSERT INTO root (id, path) VALUES (7, '/srv/manga');
    INSERT INTO library_root (library_id, root_id) VALUES (70, 7);
    INSERT INTO series (id, sort_title) VALUES (1, 'T');
    INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
    VALUES (1, 'k', 's', 1, 'T', 'rtl', 'raw');
    INSERT INTO edition (id, work_id, key, label) VALUES (10, 1, 'raw', 'Raw'), (11, 1, 'en', 'En');
    INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, format,
                        chapter_declared, chapter_source, root_id) VALUES
      (100, 10, 0, '/srv/manga/T/v01.cbz', 'a', 3, 'zip', 1.5, 'filename', 7),
      (101, 10, 1, '/srv/manga/T/v02', 'b', 4, NULL, 2.0, 'comicinfo', 7),
      (102, 11, 0, '/elsewhere/v01.cbz', 'c', 5, 'rar', 1.0, 'hand', NULL);
    INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages, sha256) VALUES
      (7, 'T/v01.cbz', 'file', 'zip', 10, 100, 3, 'a'),
      (7, 'T/v02', 'dir', 'dir', 0, 100, 4, 'b');
    INSERT INTO dir_state (root_id, rel_path, mtime, entry_count) VALUES (7, 'T', 100, 2);
    INSERT INTO user (id, name, password_hash, every_library) VALUES (2, 'a', 'x', 1);
    INSERT INTO progress (user_id, work_id, edition, slot) VALUES (2, 1, 'raw', 3);
";

/// Every table but `member`, by name, with its rows sorted: `meta` without
/// the version row a migration writes.
fn tables_but_member(conn: &Connection) -> Vec<(String, Vec<Vec<String>>)> {
    let names: Vec<String> = conn
        .prepare(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name <> 'member'
              ORDER BY name",
        )
        .expect("prepares")
        .query_map([], |r| r.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads");
    names
        .into_iter()
        .map(|name| {
            let sql = if name == "meta" {
                "SELECT * FROM meta WHERE key <> 'schema_version'".to_string()
            } else {
                format!("SELECT * FROM \"{name}\"")
            };
            let mut rows = rows_of(conn, &sql);
            rows.sort();
            (name, rows)
        })
        .collect()
}

/// **Migration 31 drops `member.format` and nothing else** (O69): `member`'s
/// definition loses that one line and no other, every member keeps every
/// other value, and every other table, index and trigger keeps its
/// definition, every other table its rows too.
#[test]
fn migration_31_drops_member_format_and_keeps_every_other_column_and_row() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..30]).expect("migrates to 30");
    conn.execute_batch(SCHEMA_30_MEMBERS)
        .expect("seeds a schema-30 work and its members");
    let definition = |conn: &Connection| -> String {
        conn.query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'member'",
            [],
            |r| r.get(0),
        )
        .expect("reads member's definition")
    };
    let is_format = |line: &&str| line.trim_start().starts_with("format ");
    let kept = "SELECT id, edition_id, ordinal, path, sha256, pages, chapter_declared,
                       chapter_source, root_id FROM member ORDER BY id";
    let schema = "SELECT type, name, tbl_name, sql FROM sqlite_master
                   WHERE NOT (type = 'table' AND name = 'member') ORDER BY type, name";
    let member_before = definition(&conn);
    assert_eq!(
        member_before.lines().filter(is_format).count(),
        1,
        "the fixture: member defines format at 30: {member_before}"
    );
    let (members, others, tables) = (
        rows_of(&conn, kept),
        rows_of(&conn, schema),
        tables_but_member(&conn),
    );
    assert_eq!(members.len(), 3, "the fixture: three members");
    assert_eq!(
        rows_of(&conn, "SELECT count(*) FROM member_root"),
        [["Integer(2)"]],
        "the fixture: two held under the directory"
    );
    for seeded in [
        "library",
        "library_root",
        "series",
        "scan_entry",
        "dir_state",
        "progress",
    ] {
        assert!(
            tables
                .iter()
                .any(|(name, rows)| name == seeded && !rows.is_empty()),
            "the fixture: {seeded} holds a row"
        );
    }

    migrate_with(&conn, &MIGRATIONS[..31]).expect("migrates to 31");

    assert_eq!(version(&conn).expect("reads the version"), 31);
    let without_format: Vec<&str> = member_before.lines().filter(|l| !is_format(l)).collect();
    assert_eq!(
        definition(&conn),
        without_format.join("\n"),
        "member's definition loses the format line and nothing else"
    );
    assert_eq!(
        rows_of(&conn, "SELECT * FROM member ORDER BY id"),
        members,
        "every member, with every other value as it was"
    );
    assert_eq!(
        rows_of(&conn, schema),
        others,
        "every other table, index and trigger defined as it was"
    );
    assert_eq!(
        tables_but_member(&conn),
        tables,
        "every other table's rows as they were"
    );
}

/// Design O314 §5, ruling 10: migration 32 marks no directory held, one an
/// earlier server left `deriving` or `waiting` or a start read as
/// `interrupted` included, since a scan cut before it says nothing of whether
/// it is still wanted; so no startup tick takes an Off one up. The Automatic
/// directory is listed whatever its mark, so the read is not empty by itself.
/// The schedule is read once the later migrations have run, since it reads
/// their columns too (O456's count, migration 33).
#[test]
fn migration_32_marks_no_directory_held_an_interrupted_one_included() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..31]).expect("migrates to 31");
    conn.execute_batch(
        "INSERT INTO root (id, path, last_scan_at, last_scan_status, scan_interval_secs) VALUES
           (1, '/srv/a', '2026-11-10 12:00:00', 'ok', 0),
           (2, '/srv/b', '2026-11-10 12:00:00', 'deriving', 0),
           (3, '/srv/c', NULL, NULL, 0),
           (4, '/srv/d', '2026-11-10 12:00:00', 'waiting', 0),
           (5, '/srv/e', '2026-11-10 12:00:00', 'failed', 0),
           (6, '/srv/f', '2026-11-10 12:00:00', 'interrupted', 0),
           (7, '/srv/g', '2026-11-10 12:00:00', 'refused', 0),
           (8, '/srv/h', NULL, 'cancelled', 0),
           (9, '/srv/i', '2026-11-10 12:00:00', 'interrupted', NULL);",
    )
    .expect("seeds a schema-31 directory of each word");

    migrate_with(&conn, &MIGRATIONS[..32]).expect("migrates to 32");

    assert_eq!(version(&conn).expect("reads the version"), 32);
    assert_eq!(
        rows_of(
            &conn,
            "SELECT count(*) FROM root WHERE scan_held_at IS NOT NULL"
        ),
        [["Integer(0)"]],
        "no directory held"
    );
    migrate_with(&conn, &MIGRATIONS).expect("migrates the rest of the way");
    let listed: Vec<i64> = crate::schedule::scheduled(&conn, "2026-11-10 12:00:00")
        .expect("reads the schedule")
        .into_iter()
        .map(|one| one.root.id)
        .collect();
    assert_eq!(listed, [9], "the Automatic directory alone is listed");
}

/// O456: migration 33 marks no directory reading and counts no cut read or
/// take-up of any, a held one included: no start has counted anything under
/// it yet, so a mark an earlier version left is taken up as many times as a
/// new one. It records no clean stop either, so the first start reads the
/// last end as a death's.
#[test]
fn migration_33_counts_nothing_a_held_directory_included() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..32]).expect("migrates to 32");
    conn.execute_batch(
        "INSERT INTO root (id, path, last_scan_at, last_scan_status, scan_interval_secs, \
                           scan_held_at, paused_at) VALUES
           (1, '/srv/a', '2026-11-10 12:00:00', 'interrupted', 0, '2026-11-10 12:00:00', NULL),
           (2, '/srv/b', '2026-11-10 12:00:00', 'ok', 0, NULL, NULL),
           (3, '/srv/c', NULL, 'waiting', NULL, '2026-11-10 12:00:00', NULL),
           (4, '/srv/d', '2026-11-10 12:00:00', 'cancelled', 0, NULL, '2026-11-10 12:00:00');",
    )
    .expect("seeds schema-32 directories, two of them held");

    migrate_with(&conn, &MIGRATIONS[..33]).expect("migrates to 33");

    assert_eq!(version(&conn).expect("reads the version"), 33);
    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, scan_reading_at, scan_cut_reads, scan_take_ups FROM root ORDER BY id"
        ),
        [1, 2, 3, 4].map(|id| [
            format!("Integer({id})"),
            "Null".to_string(),
            "Integer(0)".to_string(),
            "Integer(0)".to_string()
        ]),
        "every directory unmarked, at no cut read and no take-up"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT id FROM root WHERE scan_held_at IS NOT NULL ORDER BY id"
        ),
        [["Integer(1)"], ["Integer(3)"]],
        "the marks are kept"
    );
    assert_eq!(
        rows_of(&conn, "SELECT COUNT(*) FROM server_run"),
        [["Integer(0)"]],
        "no server's run recorded"
    );
}

/// Every table, index and trigger with its SQL, but the edition table, whose
/// definition a migration adding one of its columns rewrites.
fn schema_but_edition(conn: &Connection) -> Vec<Vec<String>> {
    rows_of(
        conn,
        "SELECT type, name, sql FROM sqlite_master WHERE name <> 'edition'
          ORDER BY type, name",
    )
}

/// Migration `to` adds `column` to `edition` and nothing else: the
/// editions stored stand, the column NULL on each, and it takes a value.
fn adds_one_edition_column(to: usize, column: &str) {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..to - 1]).expect("migrates to the one before");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'alpha-1', 'Alpha 1', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label, shown_by)
         VALUES (70, 7, 'raw', 'Raw', 'pages'), (71, 7, 'raw-2', 'Raw', NULL);",
    )
    .expect("seeds a work and two editions");
    let columns = columns_of(&conn, "edition");
    let rest = schema_but_edition(&conn);

    migrate_with(&conn, &MIGRATIONS[..to]).expect("migrates");

    assert_eq!(
        version(&conn).expect("reads the version"),
        u32::try_from(to).expect("a version")
    );
    let mut with = columns.clone();
    with.push(column.to_owned());
    assert_eq!(columns_of(&conn, "edition"), with, "one column more");
    assert_eq!(schema_but_edition(&conn), rest, "and nothing else");
    assert_eq!(
        rows_of(
            &conn,
            &format!("SELECT id, key, shown_by, {column} FROM edition ORDER BY id")
        ),
        [
            ["Integer(70)", "Text(\"raw\")", "Text(\"pages\")", "Null"],
            ["Integer(71)", "Text(\"raw-2\")", "Null", "Null"],
        ],
        "each edition stands, the new column NULL"
    );
    assert_eq!(
        conn.execute(
            &format!("UPDATE edition SET {column} = 'raw' WHERE id = 71"),
            []
        ),
        Ok(1),
        "it takes a value"
    );
}

/// **Migration 35 adds `copy_of`**, the key a copy edition's set keeps.
#[test]
fn migration_35_adds_copy_of_and_nothing_else() {
    adds_one_edition_column(35, "copy_of");
}

/// **Migration 36 adds `automatic`**, the copy the automatic order would show
/// beside a pick.
#[test]
fn migration_36_adds_automatic_and_nothing_else() {
    adds_one_edition_column(36, "automatic");
}

/// **Migration 41 adds the fingerprint pass's read records** (O638), empty,
/// and every table already stored stands as it was, the fingerprints
/// included. A record names a digest once, and holds its path; its deaths
/// start at none, and it is reading only while it says so.
#[test]
fn migration_41_adds_the_fingerprint_read_records_and_nothing_else() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..40]).expect("migrates to 40");
    conn.execute_batch(
        "INSERT INTO fingerprint (sha256, version, outcome, reason, build, pages, prints)
         VALUES ('d-a', 1, 'whole', NULL, 'b1', 3, x'00');",
    )
    .expect("seeds a schema-40 store's fingerprint");
    let rest = "SELECT type, name, tbl_name, sql FROM sqlite_master
                 WHERE tbl_name <> 'fingerprint_reading'
                 ORDER BY type, name";
    let schema = rows_of(&conn, rest);
    let stored = rows_of(&conn, "SELECT * FROM fingerprint");

    migrate_with(&conn, &MIGRATIONS[..41]).expect("migrates to 41");

    assert_eq!(version(&conn).expect("reads the version"), 41);
    assert_eq!(rows_of(&conn, rest), schema, "every other table as it was");
    assert_eq!(
        rows_of(&conn, "SELECT * FROM fingerprint"),
        stored,
        "the fingerprint kept"
    );
    assert_eq!(
        rows_of(&conn, "SELECT COUNT(*) FROM fingerprint_reading"),
        [["Integer(0)"]],
        "no read recorded"
    );
    conn.execute(
        "INSERT INTO fingerprint_reading (sha256, path) VALUES ('d-a', '/srv/a.cbz')",
        [],
    )
    .expect("records a read");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT sha256, path, deaths, reading_at FROM fingerprint_reading"
        ),
        [[
            "Text(\"d-a\")",
            "Text(\"/srv/a.cbz\")",
            "Integer(0)",
            "Null"
        ]],
        "no death counted, and not reading until it says so"
    );
    for refused in [
        "INSERT INTO fingerprint_reading (sha256, path) VALUES ('d-a', '/srv/b.cbz')",
        "INSERT INTO fingerprint_reading (sha256, path) VALUES (NULL, '/srv/c.cbz')",
        "INSERT INTO fingerprint_reading (sha256, path) VALUES ('d-c', NULL)",
    ] {
        assert!(conn.execute(refused, []).is_err(), "refused: {refused}");
    }
}

/// **Migration 37 adds the chapter store** beside the pairs derive reads, and
/// every table already stored stands as it was. A `same_number` row names
/// two chapters, the smaller digest first, and no volume pages; a volume's
/// pages are both known or neither; a pair has one row; a mark names a
/// digest.
#[test]
fn migration_37_adds_the_chapter_store() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..36]).expect("migrates to 36");
    conn.execute_batch(
        "INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
         VALUES (5, 'd-a', 'd-c', 0.9, 36, 40, 40, 40, 40, '[[0,35,0,35]]');
         INSERT INTO match_lookup (sha256, fingerprint_version, scorer_version)
         VALUES ('d-a', 3, 1);",
    )
    .expect("seeds a schema-36 store's pair and mark");
    let rest = "SELECT type, name, tbl_name, sql FROM sqlite_master
                 WHERE tbl_name NOT IN ('chapter_match', 'chapter_lookup')
                 ORDER BY type, name";
    let schema = rows_of(&conn, rest);
    let stored = (
        rows_of(&conn, "SELECT * FROM content_match"),
        rows_of(&conn, "SELECT * FROM match_lookup"),
    );

    migrate_with(&conn, &MIGRATIONS[..37]).expect("migrates to 37");

    assert_eq!(version(&conn).expect("reads the version"), 37);
    assert_eq!(rows_of(&conn, rest), schema, "every other table as it was");
    assert_eq!(
        (
            rows_of(&conn, "SELECT * FROM content_match"),
            rows_of(&conn, "SELECT * FROM match_lookup"),
        ),
        stored,
        "and every pair and mark derive's match pass stored"
    );
    assert_eq!(
        columns_of(&conn, "chapter_match"),
        [
            "id",
            "kind",
            "chapter",
            "other",
            "c",
            "long_paired",
            "span",
            "chapter_slots",
            "other_slots",
            "chapter_pages",
            "other_pages",
            "floor",
            "runs",
            "volume_first",
            "volume_last",
            "fingerprint_version",
            "scorer_version",
            "scored_at"
        ]
    );
    assert_eq!(
        columns_of(&conn, "chapter_lookup"),
        [
            "sha256",
            "reading",
            "volumes",
            "fingerprint_version",
            "scorer_version",
            "looked_at"
        ]
    );

    let pair = "INSERT INTO chapter_match
                  (kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
                   chapter_pages, other_pages, runs, volume_first, volume_last,
                   fingerprint_version, scorer_version)
                VALUES (?1, ?2, ?3, 0.9, 18, 20, 20, 120, 20, 118, '[]', ?4, ?5, 3, 1)";
    for (kind, chapter, other, pages, kept, why) in [
        (
            "volume",
            "d-b",
            "d-a",
            (Some(30), Some(49)),
            true,
            "a chapter in a volume, the volume's digest the smaller",
        ),
        (
            "same_number",
            "d-c",
            "d-d",
            (None, None),
            true,
            "two chapters of one number, the smaller digest first",
        ),
        (
            "same_number",
            "d-f",
            "d-e",
            (None, None),
            false,
            "two chapters, the larger digest first",
        ),
        (
            "same_number",
            "d-e",
            "d-f",
            (Some(30), Some(49)),
            false,
            "two chapters naming a volume's pages",
        ),
        (
            "volume",
            "d-g",
            "d-a",
            (Some(30), None),
            false,
            "a volume's first page without its last",
        ),
        (
            "volume",
            "d-g",
            "d-a",
            (None, Some(49)),
            false,
            "a volume's last page without its first",
        ),
        (
            "volume",
            "d-b",
            "d-a",
            (Some(2), Some(21)),
            false,
            "a pair stored twice",
        ),
        (
            "chapter",
            "d-h",
            "d-i",
            (None, None),
            false,
            "a kind neither volume nor same_number",
        ),
    ] {
        let wrote = conn.execute(
            pair,
            rusqlite::params![kind, chapter, other, pages.0, pages.1],
        );
        assert_eq!(wrote.is_ok(), kept, "{why}: {wrote:?}");
    }

    let mark = "INSERT INTO chapter_lookup
                  (sha256, reading, volumes, fingerprint_version, scorer_version)
                VALUES (?1, ?2, 'e3b0c442', 3, 1)";
    assert_eq!(
        conn.execute(mark, rusqlite::params!["d-b", Option::<&str>::None]),
        Ok(1),
        "a chapter whose name reads nothing"
    );
    let wrote = conn.execute(mark, rusqlite::params![Option::<&str>::None, "12"]);
    assert!(wrote.is_err(), "a mark naming no digest: {wrote:?}");
}

#[test]
fn end_evidence_migration_keeps_the_legacy_terminal_position_without_proof() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..38]).expect("migrates to 38");
    conn.execute_batch(
        "INSERT INTO work (id, slug, content_key, title, reading, hub)
           VALUES (1, 'w', 'w', 'Work', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'raw', 'Raw');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages)
           VALUES (1, 0, 'w.cbz', 'abc', 3);
         INSERT INTO progress (user_id, work_id, edition, slot, updated, completed_at,
                               read_count, at_sha256, at_nth, at_page)
           VALUES (1, 1, 'raw', 2, '2026-01-01 00:00:00', '2025-01-01 00:00:00',
                   4, 'abc', 0, 2);",
    )
    .expect("a legacy terminal position");

    migrate_with(&conn, &MIGRATIONS).expect("migrates to latest");

    let intact: bool = conn
        .query_row(
            "SELECT slot = 2 AND end_observation IS NULL
                    AND updated = '2026-01-01 00:00:00'
                    AND completed_at = '2025-01-01 00:00:00' AND read_count = 4
                    AND at_sha256 = 'abc' AND at_nth = 0 AND at_page = 2 AND at_half IS NULL
               FROM progress WHERE user_id = 1 AND work_id = 1 AND edition = 'raw'",
            [],
            |row| row.get(0),
        )
        .expect("reading the migrated row and its evidence");
    assert!(intact);
}

/// The rules as migration 38 leaves them, in `(ordinal, id)` order, over a
/// schema-37 store whose seeded rules `edit` changed first.
fn rules_after_38(edit: &str) -> Vec<Vec<String>> {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..37]).expect("migrates to 37");
    conn.execute_batch(edit).expect("edits the seeded rules");
    migrate_with(&conn, &MIGRATIONS[..38]).expect("migrates to 38");
    assert_eq!(version(&conn).expect("reads the version"), 38);
    rows_of(&conn, RULE_ROWS)
}

/// Every rule row, in `(ordinal, id)` order, as [`rule_row`] builds one.
const RULE_ROWS: &str =
    "SELECT id, ordinal, enabled, root_id, kind, pattern, match_on, set_edition_key,
            set_kind, set_language, set_series, note, kept_seed
       FROM rule ORDER BY ordinal, id";

/// A rule row as [`rules_after_38`] reads it: `(id, ordinal, enabled,
/// root_id, kind, pattern, match_on)`, every `set_*` NULL, then its note and
/// mark.
fn rule_row(
    (id, ordinal, enabled, root_id, kind, pattern, match_on): (
        i64,
        i64,
        i64,
        Option<i64>,
        &str,
        &str,
        &str,
    ),
    note: &str,
    kept_seed: i64,
) -> Vec<String> {
    let integer = |n: i64| format!("Integer({n})");
    let text = |s: &str| format!("Text({s:?})");
    vec![
        integer(id),
        integer(ordinal),
        integer(enabled),
        root_id.map_or_else(|| "Null".to_owned(), integer),
        text(kind),
        text(pattern),
        text(match_on),
        "Null".to_owned(),
        "Null".to_owned(),
        "Null".to_owned(),
        "Null".to_owned(),
        text(note),
        integer(kept_seed),
    ]
}

/// The directory rule as migration 38 inserts it, at `ordinal` under `id`.
fn directory_rule(id: i64, ordinal: i64) -> Vec<String> {
    rule_row(
        (id, ordinal, 1, None, "builtin-series", "", "parent"),
        "series from the directory holding the book, where it holds several books or numbered ones",
        0,
    )
}

/// Seeded rules 2, 3 and 4, as migration 3 wrote them.
fn seeded_two_to_four() -> [Vec<String>; 3] {
    [
        rule_row(
            (2, 2, 1, None, "builtin-volume", "", "name"),
            "volume from the name, via taiyaku_read::volume_number",
            0,
        ),
        rule_row(
            (3, 3, 1, None, "builtin-chapter", "", "name"),
            "chapter from the name, via taiyaku_read::chapter_number",
            0,
        ),
        rule_row(
            (4, 4, 1, None, "regex", "^(?<series>.+?)[ _-]+v", "name"),
            "series from the filename where it repeats it",
            0,
        ),
    ]
}

/// Seeded rule 1's pattern, as migration 3 wrote it.
const RULE_ONE_PATTERN: &str = "^(?<series>[^/]+)/";

/// Seeded rule 1's note, as migration 3 wrote it.
const RULE_ONE_NOTE: &str = "series from the first directory under the root";

/// **Migration 38 swaps seeded rule 1 for the directory rule**, in its
/// place, and leaves every other seeded rule as it was.
#[test]
fn migration_38_replaces_rule_1_where_it_is_as_seeded() {
    let mut expected = vec![directory_rule(5, 1)];
    expected.extend(seeded_two_to_four());
    assert_eq!(rules_after_38(""), expected);
}

/// A rule 1 renamed or moved still does what the seed does, so it goes too,
/// and the directory rule takes its place in the order: below rule 4 where
/// a person dragged rule 1 there.
#[test]
fn migration_38_replaces_rule_1_whose_note_and_ordinal_alone_changed() {
    let mut expected = seeded_two_to_four().to_vec();
    expected.push(directory_rule(5, 9));
    assert_eq!(
        rules_after_38("UPDATE rule SET note = 'mine', ordinal = 9 WHERE id = 1;"),
        expected
    );
}

/// A rule 1 with any column changed that changes what it decides is the
/// user's: it stays, marked, with the directory rule below it so it wins.
#[test]
fn migration_38_keeps_an_edited_rule_1_after_the_directory_rule() {
    let root = "INSERT INTO root (id, path) VALUES (7, '/srv/manga');";
    let edited = |(id, ordinal, enabled, root_id, kind, pattern, match_on)| {
        rule_row(
            (id, ordinal, enabled, root_id, kind, pattern, match_on),
            RULE_ONE_NOTE,
            1,
        )
    };
    let seed = (1, 1, 1, None, "regex", RULE_ONE_PATTERN, "path");
    let mut cases = vec![
        (
            "its pattern",
            "UPDATE rule SET pattern = '^(?<series>[^/]+)/(?:x)?' WHERE id = 1;".to_owned(),
            edited((1, 1, 1, None, "regex", "^(?<series>[^/]+)/(?:x)?", "path")),
        ),
        (
            "its kind",
            "UPDATE rule SET kind = 'prefix' WHERE id = 1;".to_owned(),
            edited((1, 1, 1, None, "prefix", RULE_ONE_PATTERN, "path")),
        ),
        (
            "its match_on",
            "UPDATE rule SET match_on = 'parent' WHERE id = 1;".to_owned(),
            edited((1, 1, 1, None, "regex", RULE_ONE_PATTERN, "parent")),
        ),
        (
            "its root",
            format!("{root} UPDATE rule SET root_id = 7 WHERE id = 1;"),
            edited((1, 1, 1, Some(7), "regex", RULE_ONE_PATTERN, "path")),
        ),
    ];
    for column in ["set_edition_key", "set_kind", "set_language", "set_series"] {
        let mut row = edited(seed);
        let at = 7 + ["set_edition_key", "set_kind", "set_language", "set_series"]
            .iter()
            .position(|c| *c == column)
            .expect("a set column");
        row[at] = "Text(\"x\")".to_owned();
        cases.push((
            column,
            format!("UPDATE rule SET {column} = 'x' WHERE id = 1;"),
            row,
        ));
    }
    for (case, edit, kept) in cases {
        let mut expected = vec![directory_rule(5, 0), kept];
        expected.extend(seeded_two_to_four());
        assert_eq!(rules_after_38(&edit), expected, "{case}");
    }
}

/// A rule 1 turned off is the user's choice too: it stays off, marked.
#[test]
fn migration_38_keeps_a_disabled_rule_1() {
    let mut expected = vec![
        directory_rule(5, 0),
        rule_row(
            (1, 1, 0, None, "regex", RULE_ONE_PATTERN, "path"),
            RULE_ONE_NOTE,
            1,
        ),
    ];
    expected.extend(seeded_two_to_four());
    assert_eq!(
        rules_after_38("UPDATE rule SET enabled = 0 WHERE id = 1;"),
        expected
    );
}

/// Where the user deleted rule 1, the directory rule still comes first, and
/// nothing is marked; where every rule is gone, it is the only one.
#[test]
fn migration_38_adds_the_directory_rule_where_rule_1_is_gone() {
    let mut expected = vec![directory_rule(5, 1)];
    expected.extend(seeded_two_to_four());
    assert_eq!(rules_after_38("DELETE FROM rule WHERE id = 1;"), expected);
    assert_eq!(
        rules_after_38("DELETE FROM rule;"),
        [directory_rule(1, 1)],
        "no rule left"
    );
}

/// **Migration 40 marks no work an entry.** A store from before it holds no
/// loose chapter as a member, so every work it holds is a volume or a book;
/// the next derive marks the entries it makes.
#[test]
fn migration_40_marks_no_work_an_entry() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..39]).expect("migrates to 39");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'kaguya-v01', 'Kaguya v01', 'rtl', 'raw'),
                (8, 'k8', 'kaguya-c001', 'Kaguya - c001', 'rtl', 'raw');",
    )
    .expect("seeds a schema-39 store's works");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (12, '/old');
         INSERT INTO rule (ordinal, root_id, kind, match_on, pattern)
         VALUES (99, 12, 'regex', 'name', 'Leaf(?<chapter>[0-9]+)');
         INSERT INTO edition (id, work_id, key, label) VALUES (70, 7, 'raw', 'Raw');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages)
         VALUES (70, 0, '/old/Kaguya v01.cbz', 'volume', 90);
         INSERT INTO spare (edition_id, sha256, path, root_id, pages, how, ordinal)
         VALUES (70, 'chapter', '/old/Kaguya v01 c09.cbz', 12, 30, 'name', 0),
                (70, 'unknown', '/old/Kaguya v01 Leaf10.cbz', 12, 30, 'name', 1);",
    )
    .expect("a held marked chapter and a chapter only the directory's rule reads");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, at_sha256, at_nth, at_page, end_observation)
         VALUES (1, 7, 'raw', 89, 'volume', 0, 89, ?1)",
        [r#"{"kind":"comic","at":{"sha256":"volume","nth":0,"page":89}}"#],
    )
    .expect("seeds an end observed at schema 39");
    let progress = "SELECT * FROM progress";
    let before = rows_of(&conn, progress);
    let rest = "SELECT type, name, tbl_name, sql FROM sqlite_master
                 WHERE tbl_name NOT IN ('work', 'member', 'spare') ORDER BY type, name";
    let schema = rows_of(&conn, rest);

    migrate_with(&conn, &MIGRATIONS[..40]).expect("migrates to 40");

    assert_eq!(version(&conn).expect("reads the version"), 40);
    assert_eq!(rows_of(&conn, rest), schema, "every other table as it was");
    assert_eq!(rows_of(&conn, progress), before, "the observed end stays");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT sha256, copy_chapter FROM spare ORDER BY ordinal"
        ),
        [["Text(\"chapter\")", "Null"], ["Text(\"unknown\")", "Null"]]
    );
    assert_eq!(
        rows_of(&conn, "SELECT copy_chapter FROM member"),
        [["Null"]]
    );
    assert_eq!(
        rows_of(&conn, "SELECT id, chapter_entry FROM work ORDER BY id"),
        [["Integer(7)", "Integer(0)"], ["Integer(8)", "Integer(0)"]]
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'work'
                AND name = 'work_chapter_entry'"
        ),
        [["Text(\"work_chapter_entry\")"]]
    );
    assert!(
        conn.execute("UPDATE work SET chapter_entry = 2 WHERE id = 7", [])
            .is_err(),
        "a work is an entry or it is not"
    );

    // Upgrade to the current schema before calling `copies_of` (which queries
    // current-schema columns such as `chapter_match.state`).
    migrate(&conn).expect("migrates to current schema");
    assert_eq!(
        crate::copies::holds_chapter(&conn, 7, "raw", "unknown"),
        Ok(true),
        "the rule still reads the old spare while it is present"
    );
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("removes the only source of the old reading");
    let cards = crate::copies::copies_of(&conn, 7).expect("reads the old copies");
    let flags: Vec<_> = cards["raw"]
        .iter()
        .map(|copy| (copy.sha256.as_str(), copy.chapter))
        .collect();
    assert_eq!(
        flags,
        [("volume", false), ("chapter", true), ("unknown", false)]
    );
}

#[test]
fn migration_40_deletes_attach_chapters_proposals() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..38]).expect("migrates to 38");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title)
         VALUES (1, 'First'), (2, 'Second');
         INSERT INTO proposal (id, kind, subject_id, target_id, score, reason, state)
         VALUES (1, 'attach-chapters', 1, NULL, 3.0, 'first directory', 'open'),
                (2, 'attach-chapters', 2, NULL, 3.0, 'second directory', 'dismissed'),
                (3, 'same-series', 1, 2, 3.0, 'known title', 'dismissed'),
                (4, 'align', 1, NULL, 2.0, 'alignment needs review', 'open');",
    )
    .expect("seeds a schema-38 inbox and its dismissals");
    let unrelated = rows_of(
        &conn,
        "SELECT * FROM proposal WHERE id IN (3, 4) ORDER BY id",
    );
    assert_eq!(unrelated.len(), 2);

    migrate_with(&conn, &MIGRATIONS[..40]).expect("migrates from 38 through 39 to 40");
    assert_eq!(version(&conn).expect("reads the version"), 40);

    assert_eq!(
        rows_of(&conn, "SELECT * FROM proposal ORDER BY id"),
        unrelated,
        "only the unrelated proposals should survive"
    );
}

/// Each table's rows, by name, but `meta`'s, whose version a migration
/// moves, and those of the tables `skip` names.
fn every_table_but(
    conn: &Connection,
    skip: impl Fn(&str) -> bool,
) -> Vec<(String, Vec<Vec<String>>)> {
    let names: Vec<String> = conn
        .prepare(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name <> 'meta' ORDER BY name",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("lists the tables");
    names
        .into_iter()
        .filter(|name| !skip(name))
        .map(|name| {
            let rows = rows_of(conn, &format!("SELECT * FROM \"{name}\""));
            (name, rows)
        })
        .collect()
}

/// Every schema object but `work`'s table and its chapter-entry index.
const ALL_BUT_THE_ENTRY_ADDRESS: &str = "SELECT type, name, tbl_name, sql FROM sqlite_master
     WHERE NOT (type = 'table' AND name = 'work')
       AND name NOT IN ('work_chapter_entry', 'work_entry_address')
     ORDER BY type, name";

/// Each row split into every column but its last, and the last.
fn and_the_last_column(rows: Vec<Vec<String>>) -> (Vec<Vec<String>>, Vec<String>) {
    rows.into_iter()
        .map(|mut row| {
            let last = row.pop().expect("a column");
            (row, last)
        })
        .unzip()
}

/// **Migration 42 addresses each chapter entry by the libraries reaching most
/// of its members' directories** (O837's rulings, the set by the owner's
/// ruling of 2026-12-10), the set derive keys it by: a nested directory is
/// reached by the outer library unless the outer's excludes keep it out. A
/// member counts once, for the directory it is filed under, not each holding a
/// copy; a tie goes to the lower set by id, never by text.
#[test]
fn migration_42_addresses_each_entry_by_the_libraries_reaching_most_of_its_chapters() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..41]).expect("migrates to 41");
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (2, 'Two'), (10, 'Ten');
         INSERT INTO root (id, path, exclude_globs)
         VALUES (21, '/o', 'x/'), (22, '/t', NULL), (23, '/s', NULL),
                (24, '/o/n', NULL), (25, '/o/x', NULL);
         INSERT INTO library_root (library_id, root_id)
         VALUES (2, 21), (10, 22), (2, 23), (10, 23), (10, 24), (10, 25);
         INSERT INTO series (id, sort_title)
         VALUES (1, 'Shared'), (2, 'Nested'), (3, 'Excluded'), (4, 'Tie'), (5, 'Copied'),
                (6, 'Empty');
         INSERT INTO work (id, content_key, slug, title, reading, hub, series_id, volume,
                           chapter_entry)
         VALUES (1, 'k1', 'shared-chapters', 'Chapters 1–3', 'rtl', 'raw', 1, NULL, 1),
                (2, 'k2', 'nested-chapters', 'Chapters 1–2', 'rtl', 'raw', 2, NULL, 1),
                (3, 'k3', 'excluded-chapters', 'Chapter 1', 'rtl', 'raw', 3, NULL, 1),
                (4, 'k4', 'tie-chapters', 'Chapters 1–2', 'rtl', 'raw', 4, NULL, 1),
                (5, 'k5', 'copied-chapters', 'Chapters 1–3', 'rtl', 'raw', 5, NULL, 1),
                (6, 'k6', 'empty-chapters', 'Chapters', 'rtl', 'raw', 6, NULL, 1),
                (7, 'k7', 'shared-v01', 'Shared v01', 'rtl', 'raw', 1, 1.0, 0);
         INSERT INTO edition (id, work_id, key, label)
         VALUES (10, 1, 'raw', 'Raw'), (20, 2, 'raw', 'Raw'), (30, 3, 'raw', 'Raw'),
                (40, 4, 'raw', 'Raw'), (50, 5, 'raw', 'Raw'), (60, 6, 'raw', 'Raw'),
                (70, 7, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 10, 0, '/s/Shared/c001.cbz', 's1', 20, 23),
                (2, 10, 1, '/s/Shared/c002.cbz', 's2', 20, 23),
                (3, 10, 2, '/o/Shared/c003.cbz', 's3', 20, 21),
                (4, 20, 0, '/o/n/Nested/c001.cbz', 'n1', 20, 24),
                (5, 20, 1, '/o/n/Nested/c002.cbz', 'n2', 20, 24),
                (6, 30, 0, '/o/x/Excluded/c001.cbz', 'x1', 20, 25),
                (7, 40, 0, '/o/Tie/c001.cbz', 't1', 20, 21),
                (8, 40, 1, '/t/Tie/c002.cbz', 't2', 20, 22),
                (9, 50, 0, '/t/Copied/c001.cbz', 'c1', 20, 22),
                (10, 50, 1, '/t/Copied/c002.cbz', 'c2', 20, 22),
                (11, 50, 2, '/o/Copied/c003.cbz', 'c3', 20, 21),
                (12, 70, 0, '/o/Shared/v01.cbz', 'v1', 90, 21);
         INSERT INTO member_root (member_id, root_id) VALUES (9, 21), (9, 23), (10, 21);",
    )
    .expect("seeds a schema-41 store's entries");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT root_id, count(*) FROM member_root WHERE member_id IN (9, 10, 11)
              GROUP BY root_id ORDER BY root_id"
        ),
        [
            ["Integer(21)", "Integer(3)"],
            ["Integer(22)", "Integer(2)"],
            ["Integer(23)", "Integer(1)"],
        ],
        "the fixture: two of Copied's chapters filed in `t` are also held in `o`, so by \
         copies `o` has more"
    );
    let works = "SELECT * FROM work ORDER BY id";
    let before = rows_of(&conn, works);
    let columns = columns_of(&conn, "work");
    let not_work =
        |name: &str| name == "work" || name.starts_with("work_fts") || name == "structure_version";
    let rest = every_table_but(&conn, not_work);
    let schema = rows_of(&conn, ALL_BUT_THE_ENTRY_ADDRESS);

    migrate_with(&conn, &MIGRATIONS[..42]).expect("migrates to 42");

    assert_eq!(version(&conn).expect("reads the version"), 42);
    let mut with = columns;
    with.push("entry_libraries".to_owned());
    assert_eq!(columns_of(&conn, "work"), with, "one column more");
    let (kept, filed) = and_the_last_column(rows_of(&conn, works));
    assert_eq!(kept, before, "every other column of every work as it was");
    assert_eq!(
        filed,
        [
            "Text(\"2,10\")",
            "Text(\"2,10\")",
            "Text(\"10\")",
            "Text(\"2\")",
            "Text(\"10\")",
            "Null",
            "Null"
        ],
        "Shared where two of its three chapters are, `s`, in both libraries; Nested \
         in `o/n`, Ten's and reached by Two's `o`; Excluded in `o/x`, which `o`'s \
         excludes keep from Two; Tie in Two, the lower of two even sets; Copied in \
         Ten, where two of its chapters are filed, whatever holds their copies; no \
         member, and the volume, in none"
    );
    assert_eq!(
        every_table_but(&conn, not_work),
        rest,
        "every other table's rows"
    );
    assert_eq!(
        rows_of(&conn, ALL_BUT_THE_ENTRY_ADDRESS),
        schema,
        "and its schema"
    );
}

/// A store holding no chapter entry gains the column, text with no foreign
/// key, NULL on every work, and the address index, and nothing else changes:
/// no row, no trigger's. A build at 41 then refuses the store.
#[test]
fn migration_42_leaves_a_store_with_no_entry_unchanged_but_the_column() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..41]).expect("migrates to 41");
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (1, 'One');
         INSERT INTO root (id, path) VALUES (10, '/one');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 10);
         INSERT INTO series (id, sort_title) VALUES (1, 'Alpha');
         INSERT INTO work (id, content_key, slug, title, reading, hub, series_id, volume)
         VALUES (1, 'k1', 'alpha-v01', 'Alpha v01', 'rtl', 'raw', 1, 1.0),
                (2, 'k2', 'alpha-c001', 'Alpha - c001', 'rtl', 'raw', 1, NULL),
                (3, 'k3', 'a-book', 'A Book', 'ltr', 'raw', NULL, NULL);
         INSERT INTO edition (id, work_id, key, label)
         VALUES (10, 1, 'raw', 'Raw'), (20, 2, 'raw', 'Raw'), (30, 3, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 10, 0, '/one/Alpha/v01.cbz', 'v1', 90, 10),
                (2, 20, 0, '/one/Alpha/c001.cbz', 'c1', 20, 10),
                (3, 30, 0, '/one/A Book.cbz', 'b1', 120, 10);
         INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, 2, 'raw', 3);",
    )
    .expect("seeds a schema-41 store with no entry");
    let works = "SELECT * FROM work ORDER BY id";
    let before = rows_of(&conn, works);
    let rest = every_table_but(&conn, |name| name == "work");
    let schema = rows_of(&conn, ALL_BUT_THE_ENTRY_ADDRESS);

    migrate_with(&conn, &MIGRATIONS[..42]).expect("migrates to 42");

    assert_eq!(version(&conn).expect("reads the version"), 42);
    let (kept, filed) = and_the_last_column(rows_of(&conn, works));
    assert_eq!(kept, before, "every work as it was");
    assert_eq!(filed, ["Null", "Null", "Null"], "and in no entry's library");
    assert_eq!(
        every_table_but(&conn, |name| name == "work"),
        rest,
        "every other table's rows, those triggers on `work` write included"
    );
    assert_eq!(
        rows_of(&conn, ALL_BUT_THE_ENTRY_ADDRESS),
        schema,
        "every other object"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT il.name, il.\"unique\", il.partial, m.sql LIKE '%WHERE chapter_entry = 1'
               FROM pragma_index_list('work') il
               JOIN sqlite_master m ON m.name = il.name
              WHERE il.name IN ('work_chapter_entry', 'work_entry_address')"
        ),
        [[
            "Text(\"work_entry_address\")",
            "Integer(0)",
            "Integer(1)",
            "Integer(1)"
        ]],
        "the series-only index replaced by one over entries, not UNIQUE"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT name FROM pragma_index_info('work_entry_address') ORDER BY seqno"
        ),
        [["Text(\"series_id\")"], ["Text(\"entry_libraries\")"]],
        "on the address"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT type FROM pragma_table_info('work') WHERE name = 'entry_libraries'"
        ),
        [["Text(\"TEXT\")"]],
        "the address is text, a set's ids joined"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT \"table\" FROM pragma_foreign_key_list('work')
              WHERE \"from\" = 'entry_libraries'"
        ),
        Vec::<Vec<String>>::new(),
        "no foreign key: a set is no one reference, and a deleted library's id stays in it"
    );
    let refused = migrate_with(&conn, &MIGRATIONS[..41]).expect_err("a build at 41 refuses it");
    assert!(
        refused.contains("version 42") && refused.contains("newer taiyaku"),
        "as written by a newer build: {refused}"
    );
}

/// The rules as the Titletree rule's migration leaves them, in `(ordinal,
/// id)` order, over a store at the version before it whose rules `edit`
/// changed first.
fn rules_after_44(edit: &str) -> Vec<Vec<String>> {
    rows_of(&migrated_through_44(edit), RULE_ROWS)
}

/// A store at the version before the Titletree rule's migration whose rules
/// `edit` changed first, migrated through it.
fn migrated_through_44(edit: &str) -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..43]).expect("migrates to the version before");
    conn.execute_batch(edit).expect("edits the rules");
    migrate_with(&conn, &MIGRATIONS[..44]).expect("migrates through the Titletree rule");
    assert_eq!(version(&conn).expect("reads the version"), 44);
    conn
}

/// The Titletree rule's note, as its migration writes it.
const TITLETREE_NOTE: &str = "Titletree's layout: each file under mangas/<source (LANG)>/<title>/ \
                              is a chapter of <title>, in LANG where no other rule sets a \
                              language; thumbnails/ beside mangas/ is not read";

/// The Titletree rule as its migration seeds it, at `ordinal` under `id`.
fn titletree_rule(id: i64, ordinal: i64) -> Vec<String> {
    rule_row(
        (id, ordinal, 1, None, "builtin-titletree", "", "path"),
        TITLETREE_NOTE,
        0,
    )
}

/// **The Titletree rule's migration seeds it after every rule**, enabled, on
/// every root, setting no column and not marked a kept seed. Control: the
/// row the next two vary.
#[test]
fn migration_44_seeds_the_titletree_rule_after_every_rule() {
    let mut expected = vec![directory_rule(5, 1)];
    expected.extend(seeded_two_to_four());
    expected.push(titletree_rule(6, 5));
    assert_eq!(rules_after_44(""), expected);
}

/// After the rule a drag put last, wherever that is, so no rule before it,
/// seeded or a person's own, has the last word on a series the layout names.
#[test]
fn migration_44_seeds_it_after_a_rule_dragged_last() {
    let [mut two, three, four] = seeded_two_to_four();
    two[1] = "Integer(900)".to_owned();
    assert_eq!(
        rules_after_44(
            "UPDATE rule SET ordinal = 900 WHERE id = 2;
             INSERT INTO rule (ordinal, kind, pattern, match_on, note)
             VALUES (500, 'regex', '^(?<series>.+?) - ', 'name', 'mine');"
        ),
        [
            directory_rule(5, 1),
            three,
            four,
            rule_row(
                (6, 500, 1, None, "regex", "^(?<series>.+?) - ", "name"),
                "mine",
                0
            ),
            two,
            titletree_rule(7, 901),
        ]
    );
}

/// Where every rule is gone, it is the only one.
#[test]
fn migration_44_seeds_it_into_a_store_with_no_rules() {
    assert_eq!(rules_after_44("DELETE FROM rule;"), [titletree_rule(1, 1)]);
}

/// Beside a rule at the largest ordinal, it ties that rule: one past it would
/// be a REAL, which `rules::read` refuses as an ordinal, so none of the
/// store's rules would read. The tie sorts by id, so it is still last.
#[test]
fn migration_44_seeds_it_at_the_largest_ordinal_beside_a_rule_there() {
    let conn = migrated_through_44(&format!(
        "UPDATE rule SET ordinal = {} WHERE id = 4;",
        i64::MAX
    ));

    let (rules, complaints) = crate::rules::read(&conn).expect("the rules still read");
    assert!(complaints.is_empty(), "{complaints:?}");
    assert_eq!(
        rules.last().map(|rule| (rule.kind, rule.ordinal)),
        Some((crate::rules::RuleKind::BuiltinTitletree, i64::MAX))
    );
    let [two, three, mut four] = seeded_two_to_four();
    four[1] = format!("Integer({})", i64::MAX);
    assert_eq!(
        rows_of(&conn, RULE_ROWS),
        [
            directory_rule(5, 1),
            two,
            three,
            four,
            titletree_rule(6, i64::MAX)
        ]
    );
}

/// A store made today reads the layout with no setting up: the rule is there,
/// and a chapter whose name reads no number is a chapter of the title.
#[test]
fn a_fresh_store_reads_the_layout() {
    const DANDADAN: &str = "mangas/Mossyharbour (EN)/Dandadan/Mossyharbour_(1v0k).cbz";
    let library = crate::Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (rules, complaints) = crate::rules::read(&conn).expect("reads the rules");
    assert!(complaints.is_empty(), "{complaints:?}");
    assert!(
        (rules.iter()).any(|rule| rule.kind == crate::rules::RuleKind::BuiltinTitletree),
        "{rules:?}"
    );

    let (engine, complaints) = crate::rules::Engine::load(&conn).expect("loads the rules");
    assert!(complaints.is_empty(), "{complaints:?}");
    let root = crate::scan::Root {
        id: 1,
        path: "/library".into(),
        edition_key: None,
        default_kind: None,
        default_language: None,
        exclude_globs: None,
        scan_interval_secs: None,
        keeps_documents: false,
        libraries: vec![1],
    };
    let shape = crate::rules::shape::Shape::of([(DANDADAN, Some("zip"), None)], &[]);
    let dandadan = engine.resolve(&root, &shape, DANDADAN);
    assert!(
        dandadan.is_chapter(),
        "every file the layout reads is a chapter"
    );
    assert_eq!(dandadan.series.as_deref(), Some("Dandadan"));
}

/// A store at version 55 whose layout rule stands under a kind
/// `rules::read` refuses, its note opening with that kind's name.
fn at_55_with_the_layout_rule_of_another_kind() -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..55]).expect("migrates to 55");
    let edited = conn
        .execute(
            "UPDATE rule SET kind = 'builtin-otherword',
                             note = replace(note, 'Titletree', 'Otherword')
              WHERE kind = 'builtin-titletree'",
            [],
        )
        .expect("puts the layout rule under another kind");
    assert_eq!(edited, 1, "the store holds one layout rule");
    conn
}

/// The rules as migration 56 leaves them, in `(ordinal, id)` order, over
/// [`at_55_with_the_layout_rule_of_another_kind`] whose rules `edit`
/// changed first.
fn rules_after_56(edit: &str) -> Vec<Vec<String>> {
    let conn = at_55_with_the_layout_rule_of_another_kind();
    conn.execute_batch(edit).expect("edits the rules");
    migrate_with(&conn, &MIGRATIONS[..56]).expect("migrates to 56");
    assert_eq!(version(&conn).expect("reads the version"), 56);
    rows_of(&conn, RULE_ROWS)
}

/// **A layout rule of another kind ends as a fresh store's**, its kind one
/// `rules::read` accepts and its note the seeded one.
#[test]
fn migration_56_gives_the_layout_rule_the_kind_this_build_reads() {
    let mut fresh = vec![directory_rule(5, 1)];
    fresh.extend(seeded_two_to_four());
    fresh.push(titletree_rule(6, 5));
    assert_eq!(rules_after_44(""), fresh, "control: a fresh store's rules");

    assert_eq!(rules_after_56(""), fresh);
}

/// Where an admin moved it, turned it off or gave it to one root, it stays
/// so: only its kind and its note change.
#[test]
fn migration_56_keeps_where_the_rule_stands() {
    let [two, three, four] = seeded_two_to_four();
    assert_eq!(
        rules_after_56(
            "INSERT INTO root (id, path) VALUES (7, '/srv/manga');
             UPDATE rule SET enabled = 0, ordinal = 2, root_id = 7
              WHERE kind = 'builtin-otherword';"
        ),
        [
            directory_rule(5, 1),
            two,
            rule_row(
                (6, 2, 0, Some(7), "builtin-titletree", "", "path"),
                TITLETREE_NOTE,
                0
            ),
            three,
            four,
        ]
    );
}

/// A note is replaced only on the layout rule, and only where all of it after
/// its first nine characters is the seeded text. The last two notes here
/// have the seeded length: one is one later word apart from the seeded note, and
/// the other differs from it at the tenth character alone. The rule added after
/// the notes is no layout rule.
#[test]
fn migration_56_keeps_a_note_someone_wrote() {
    let seeded = TITLETREE_NOTE.replace("Titletree", "Otherword");
    let one_word_apart = seeded.replace("is a chapter of", "is a section of");
    assert_ne!(one_word_apart, seeded, "the note differs");
    assert_eq!(one_word_apart.len(), seeded.len(), "at the seeded length");
    let tenth_apart = seeded.replace("Otherword's", "Otherword-s");
    assert_ne!(tenth_apart, seeded, "the note differs");
    assert_eq!(
        (&tenth_apart[..9], &tenth_apart[10..]),
        (&seeded[..9], &seeded[10..]),
        "at the tenth character alone"
    );
    for note in [
        "mine".to_owned(),
        format!("{seeded}. Mine is off for one root."),
        "m".repeat(TITLETREE_NOTE.len()),
        one_word_apart,
        tenth_apart,
    ] {
        let quoted = note.replace('\'', "''");
        let rules = rules_after_56(&format!(
            "UPDATE rule SET note = '{quoted}' WHERE kind = 'builtin-otherword';"
        ));
        assert_eq!(
            rules.last(),
            Some(&rule_row(
                (6, 5, 1, None, "builtin-titletree", "", "path"),
                &note,
                0
            ))
        );
    }

    let quoted = seeded.replace('\'', "''");
    let rules = rules_after_56(&format!(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, note)
         VALUES (6, 'regex', '^(?<series>.+?) - ', 'name', '{quoted}');"
    ));
    assert_eq!(
        rules.last(),
        Some(&rule_row(
            (7, 6, 1, None, "regex", "^(?<series>.+?) - ", "name"),
            &seeded,
            0
        )),
        "a person's own rule keeps the layout's note"
    );
}

/// A store whose rules this build reads is left alone.
#[test]
fn migration_56_leaves_a_fresh_store_as_it_is() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..55]).expect("migrates to 55");
    let before = rows_of(&conn, RULE_ROWS);
    assert_eq!(before.len(), 5, "the seeded rules");

    migrate_with(&conn, &MIGRATIONS[..56]).expect("migrates to 56");

    assert_eq!(rows_of(&conn, RULE_ROWS), before);
}

/// An editor save writes every rule back by id, so the kept rule's text
/// changing leaves it marked.
#[test]
fn an_editor_save_keeps_the_mark() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..37]).expect("migrates to 37");
    conn.execute(
        "UPDATE rule SET pattern = '^(?<series>[^/]+)/(?:x)?' WHERE id = 1",
        [],
    )
    .expect("edits rule 1");
    migrate(&conn).expect("migrates");
    let mut rules = crate::rules::read(&conn).expect("reads the rules").0;
    let kept = rules
        .iter_mut()
        .find(|rule| rule.id == 1)
        .expect("the kept rule");
    kept.note = Some("my first directory".to_owned());
    kept.pattern = "^(?<series>[^/]+)/(?:y)?".to_owned();

    crate::rules::replace_all(&conn, &rules).expect("saves the list");

    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, pattern, note FROM rule WHERE kept_seed = 1"
        ),
        [[
            "Integer(1)",
            "Text(\"^(?<series>[^/]+)/(?:y)?\")",
            "Text(\"my first directory\")"
        ]],
        "the save took, and the kept rule, alone, is still marked"
    );
}

/// **The match-versions migration versions every pair stored 1 and 1, and
/// gives every chapter mark no libraries**: every pair stored before it was
/// scored under version 1 of the print and the scorer, the only versions
/// there have been, and a mark from before it says nothing of the libraries
/// its lookup read, so each chapter is due once. Every other column, row,
/// table and index stands as it was.
#[test]
fn migration_43_versions_every_pair_1_and_gives_every_chapter_mark_no_libraries() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..42]).expect("migrates to 42");
    conn.execute_batch(
        "INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor, runs)
         VALUES (5, 'd-a', 'd-c', 0.9, 36, 40, 41, 40, 42, 0.25, '[[0,35,0,35]]'),
                (6, 'd-c', 'd-d', 0.97, 39, 40, 40, 40, 40, NULL, '[]');
         UPDATE content_match
            SET state = 'split', split_at = '2026-12-01 10:00:00', split_group = 6
          WHERE id = 6;
         INSERT INTO match_lookup
           (sha256, fingerprint_version, scorer_version, copies, range_start, range_end)
         VALUES ('d-a', 1, 1, '', NULL, NULL), ('d-c', 3, 2, 'd-x', 1.0, 3.0);
         INSERT INTO chapter_match
           (kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, volume_first, volume_last,
            fingerprint_version, scorer_version)
         VALUES ('volume', 'd-b', 'd-a', 0.9, 18, 20, 20, 120, 20, 118, '[]', 30, 49, 3, 1);
         INSERT INTO chapter_lookup (sha256, reading, volumes, fingerprint_version, scorer_version)
         VALUES ('d-b', NULL, 'e3b0c442', 3, 1), ('d-e', '12', 'a1b2c3d4', 1, 1);",
    )
    .expect("seeds a schema-42 store's pairs and marks");
    let rest = "SELECT type, name, tbl_name, sql FROM sqlite_master
                 WHERE NOT (type = 'table' AND name IN ('content_match', 'chapter_lookup'))
                 ORDER BY type, name";
    let (pairs, chapter_marks) = (
        "SELECT * FROM content_match ORDER BY id",
        "SELECT * FROM chapter_lookup ORDER BY sha256",
    );
    let others = (
        "SELECT * FROM match_lookup ORDER BY sha256",
        "SELECT * FROM chapter_match ORDER BY id",
    );
    let schema = rows_of(&conn, rest);
    let columns = (
        columns_of(&conn, "content_match"),
        columns_of(&conn, "chapter_lookup"),
    );
    let stored = (rows_of(&conn, pairs), rows_of(&conn, chapter_marks));
    let kept = (rows_of(&conn, others.0), rows_of(&conn, others.1));
    assert_eq!(
        (stored.0.len(), stored.1.len(), kept.0.len(), kept.1.len()),
        (2, 2, 2, 1),
        "the fixture: two pairs, two chapter marks, two volume marks, a chapter pair"
    );

    migrate_with(&conn, &MIGRATIONS[..43]).expect("migrates to 43");

    assert_eq!(version(&conn).expect("reads the version"), 43);
    let with = |mut names: Vec<String>, added: &[&str]| {
        names.extend(added.iter().map(|&name| name.to_owned()));
        names
    };
    assert_eq!(
        (
            columns_of(&conn, "content_match"),
            columns_of(&conn, "chapter_lookup")
        ),
        (
            with(columns.0, &["fingerprint_version", "scorer_version"]),
            with(columns.1, &["libraries"])
        ),
        "a pair gains its versions and a chapter mark its libraries, each column kept"
    );
    let ending = |rows: Vec<Vec<String>>, added: &[&str]| -> Vec<Vec<String>> {
        rows.into_iter().map(|row| with(row, added)).collect()
    };
    assert_eq!(
        rows_of(&conn, pairs),
        ending(stored.0, &["Integer(1)", "Integer(1)"]),
        "every pair, the split one too, as stored, at versions 1 and 1"
    );
    assert_eq!(
        rows_of(&conn, chapter_marks),
        ending(stored.1, &["Null"]),
        "every chapter mark as stored, saying nothing of its libraries"
    );
    assert_eq!(
        rows_of(&conn, rest),
        schema,
        "every other table and index as it was"
    );
    assert_eq!(
        (rows_of(&conn, others.0), rows_of(&conn, others.1)),
        kept,
        "every volume mark and chapter pair as it was"
    );
}

/// **Migration 34 forgets every lookup and keeps every pair.** From this
/// version a lookup offers a file only files of its own shape, and each mark
/// stored before it is from a lookup that offered range books as their first
/// volumes, so every file is due again. A pair is kept as stored, a split
/// one too, since a pair is known by its digests and never scored again.
#[test]
fn migration_34_forgets_every_lookup_and_keeps_every_pair() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..33]).expect("migrates to 33");
    conn.execute_batch(
        "INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
         VALUES (5, 'd-a', 'd-c', 0.7, 28, 40, 40, 40, 40, '[[0,27,0,27]]'),
                (6, 'd-c', 'd-d', 0.97, 39, 40, 40, 40, 40, '[]');
         UPDATE content_match SET state = 'split', split_group = 6 WHERE id = 6;
         INSERT INTO match_lookup (sha256, fingerprint_version, scorer_version)
         VALUES ('d-a', 1, 1), ('d-b', 1, 1), ('d-c', 1, 1), ('d-d', 1, 1);",
    )
    .expect("seeds a schema-33 store's pairs and marks");
    let pairs = rows_of(&conn, "SELECT * FROM content_match ORDER BY id");
    assert_eq!(
        (
            pairs.len(),
            rows_of(&conn, "SELECT sha256 FROM match_lookup").len()
        ),
        (2, 4),
        "the fixture: two pairs and four marks"
    );

    migrate_with(&conn, &MIGRATIONS[..34]).expect("migrates to 34");

    assert_eq!(version(&conn).expect("reads the version"), 34);
    assert_eq!(
        rows_of(&conn, "SELECT sha256 FROM match_lookup"),
        Vec::<Vec<String>>::new(),
        "no file is marked looked up"
    );
    assert_eq!(
        rows_of(&conn, "SELECT * FROM content_match ORDER BY id"),
        pairs,
        "each pair as it was stored"
    );
}

/// **Migration 34 records that a derive is owed where a work is stored.**
/// Each work stored reads a NULL range end until a derive writes it, so the
/// match pass waits for that derive. A store holding no work, as every store
/// made new does, has no end to wait for and holds no row.
#[test]
fn migration_34_records_a_derive_owed_where_a_work_is_stored() {
    let owed_after = |seed: &str| {
        let conn = Connection::open_in_memory().expect("in-memory connection");
        conn.pragma_update(None, "foreign_keys", "ON")
            .expect("foreign keys on, as `Library::open` sets them");
        migrate_with(&conn, &MIGRATIONS[..33]).expect("migrates to 33");
        conn.execute_batch(seed).expect("seeds a schema-33 store");
        migrate_with(&conn, &MIGRATIONS[..34]).expect("migrates to 34");
        rows_of(&conn, "SELECT id FROM derive_owed")
    };

    assert_eq!(
        owed_after(
            "INSERT INTO work (id, content_key, slug, title, reading, hub)
             VALUES (7, 'k7', 'alpha-1', 'Alpha 1', 'rtl', 'raw');"
        ),
        [["Integer(1)"]],
        "a store holding a work: a derive is owed"
    );
    assert_eq!(
        owed_after(""),
        Vec::<Vec<String>>::new(),
        "a store holding no work: none is"
    );
    let new = Connection::open_in_memory().expect("in-memory connection");
    migrate(&new).expect("migrates a new store");
    assert_eq!(
        rows_of(&new, "SELECT id FROM derive_owed"),
        Vec::<Vec<String>>::new(),
        "a store made new: none is"
    );
}

/// **Migration 34 adds the copies' tables and columns.** A spare is found by
/// one of three hows, goes with its edition and outlives its directory and its
/// pair; a pick is one per digest and outlives its account; a page height may
/// be unknown but always names a digest; `shown_by` names one of the four
/// steps; the copies switch is off and boolean. Every row already stored
/// stands, each new column NULL or off.
#[test]
fn migration_34_adds_the_copies_tables_and_columns() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..33]).expect("migrates to 33");
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (70, 'Shelf');
         INSERT INTO root (id, path) VALUES (7, '/srv/manga');
         INSERT INTO library_root (library_id, root_id) VALUES (70, 7);
         INSERT INTO user (id, name, password_hash, every_library) VALUES (2, 'a', 'x', 1);
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'alpha-1', 'Alpha 1', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (70, 7, 'raw', 'Raw'), (71, 7, 'en', 'English');
         INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
         VALUES (5, 'd-a', 'd-b', 0.97, 1, 1, 1, 1, 1, '[]');",
    )
    .expect("seeds a schema-33 library, work, editions and pair");

    migrate_with(&conn, &MIGRATIONS[..34]).expect("migrates to 34");

    assert_eq!(version(&conn).expect("reads the version"), 34);
    assert_eq!(
        rows_of(&conn, "SELECT id, shown_by FROM edition ORDER BY id"),
        [["Integer(70)", "Null"], ["Integer(71)", "Null"]],
        "each edition stands, shown by no step"
    );
    assert_eq!(
        rows_of(&conn, "SELECT id, volume_end FROM work"),
        [["Integer(7)", "Null"]],
        "the work stands, a book of one volume"
    );
    conn.execute("INSERT INTO library (id, name) VALUES (80, 'Later')", [])
        .expect("a library made after the migration");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, each_copy_an_edition FROM library ORDER BY id"
        ),
        [["Integer(70)", "Integer(0)"], ["Integer(80)", "Integer(0)"]],
        "Shelf, and a library made later, keep their copies spares"
    );
    assert_eq!(
        columns_of(&conn, "spare"),
        [
            "id",
            "edition_id",
            "sha256",
            "root_id",
            "path",
            "pages",
            "how",
            "pair_id",
            "ordinal",
            "pages_before"
        ]
    );
    assert_eq!(
        columns_of(&conn, "copy_pick"),
        ["id", "sha256", "picked_by", "picked_at"]
    );
    assert_eq!(
        columns_of(&conn, "page_height"),
        ["sha256", "height", "measured_at"]
    );

    let spare =
        "INSERT INTO spare (edition_id, sha256, root_id, path, pages, how, pair_id, ordinal)
                 VALUES (?1, 'd-x', 7, ?2, 10, ?3, ?4, 0)";
    for (edition, path, how, pair, why) in [
        (70, "/srv/manga/a/v01b.cbz", "name", None, "a spare by name"),
        (
            70,
            "/srv/manga/a/v01c.cbz",
            "bytes",
            None,
            "a spare by bytes",
        ),
        (
            71,
            "/srv/manga/b/v01.cbz",
            "content",
            Some(5),
            "a spare by its pair",
        ),
        (
            71,
            "/srv/manga/a/v01b.cbz",
            "name",
            None,
            "a path in a second edition",
        ),
    ] {
        assert_eq!(
            conn.execute(spare, rusqlite::params![edition, path, how, pair]),
            Ok(1),
            "{why} is stored"
        );
    }
    for (path, how, why) in [
        ("/srv/manga/a/v01d.cbz", "other", "a how none of the three"),
        (
            "/srv/manga/a/v01b.cbz",
            "name",
            "a path twice in one edition",
        ),
    ] {
        let wrote = conn.execute(spare, rusqlite::params![70, path, how, None::<i64>]);
        assert!(wrote.is_err(), "{why} is refused: {wrote:?}");
    }
    assert_eq!(
        rows_of(&conn, "SELECT DISTINCT pages_before FROM spare"),
        [["Integer(0)"]],
        "a spare stored with no pages before it counts none, as a copy of one file"
    );
    let before = conn.execute(
        "UPDATE spare SET pages_before = -1 WHERE path = '/srv/manga/a/v01c.cbz'",
        [],
    );
    assert!(
        before.is_err(),
        "no copy has fewer than no pages before a file: {before:?}"
    );

    let shown_by = "UPDATE edition SET shown_by = ?1 WHERE id = 70";
    for step in ["pick", "height", "pages", "name"] {
        assert_eq!(conn.execute(shown_by, [step]), Ok(1), "{step} is a step");
    }
    assert!(
        conn.execute(shown_by, ["other"]).is_err(),
        "no other step is stored"
    );
    let switch = "UPDATE library SET each_copy_an_edition = ?1 WHERE id = 70";
    for on in [1, 0] {
        assert_eq!(conn.execute(switch, [on]), Ok(1), "{on} is a switch");
    }
    assert!(
        conn.execute(switch, [2]).is_err(),
        "the switch is 0 or 1 and nothing else"
    );

    let pick = "INSERT INTO copy_pick (sha256, picked_by) VALUES (?1, 2)";
    assert_eq!(conn.execute(pick, ["d-a"]), Ok(1), "a pick of d-a");
    assert!(
        conn.execute(pick, ["d-a"]).is_err(),
        "a second row for d-a is refused"
    );
    let height = "INSERT INTO page_height (sha256, height) VALUES (?1, ?2)";
    assert_eq!(
        conn.execute(height, rusqlite::params!["d-a", 1600]),
        Ok(1),
        "a height"
    );
    assert_eq!(
        conn.execute(height, rusqlite::params!["d-b", None::<i64>]),
        Ok(1),
        "a file measured whose headers read nothing"
    );
    assert!(
        conn.execute(height, rusqlite::params![None::<String>, 1600])
            .is_err(),
        "no height is stored without a digest"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT sha256, picked_by, picked_at IS NOT NULL FROM copy_pick"
        ),
        [[r#"Text("d-a")"#, "Integer(2)", "Integer(1)"]],
        "the pick names its account and its time"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT sha256, height, measured_at IS NOT NULL FROM page_height ORDER BY sha256"
        ),
        [
            [r#"Text("d-a")"#, "Integer(1600)", "Integer(1)"],
            [r#"Text("d-b")"#, "Null", "Integer(1)"]
        ],
        "each height names its time"
    );

    conn.execute("DELETE FROM user WHERE id = 2", [])
        .expect("the account goes");
    conn.execute("DELETE FROM content_match WHERE id = 5", [])
        .expect("the pair goes");
    conn.execute("DELETE FROM root WHERE id = 7", [])
        .expect("the directory goes");
    assert_eq!(
        rows_of(&conn, "SELECT sha256, picked_by FROM copy_pick"),
        [[r#"Text("d-a")"#, "Null"]],
        "the pick stands, made by no account"
    );
    let spares = "SELECT edition_id, path, root_id, pair_id FROM spare ORDER BY edition_id, path";
    assert_eq!(
        rows_of(&conn, spares),
        [
            [
                "Integer(70)",
                r#"Text("/srv/manga/a/v01b.cbz")"#,
                "Null",
                "Null"
            ],
            [
                "Integer(70)",
                r#"Text("/srv/manga/a/v01c.cbz")"#,
                "Null",
                "Null"
            ],
            [
                "Integer(71)",
                r#"Text("/srv/manga/a/v01b.cbz")"#,
                "Null",
                "Null"
            ],
            [
                "Integer(71)",
                r#"Text("/srv/manga/b/v01.cbz")"#,
                "Null",
                "Null"
            ],
        ],
        "every spare stands, under no directory and found by no pair"
    );
    conn.execute("DELETE FROM edition WHERE id = 70", [])
        .expect("the raw edition goes");
    assert_eq!(
        rows_of(&conn, "SELECT edition_id, path FROM spare ORDER BY path"),
        [
            ["Integer(71)", r#"Text("/srv/manga/a/v01b.cbz")"#],
            ["Integer(71)", r#"Text("/srv/manga/b/v01.cbz")"#]
        ],
        "the raw edition's spares went with it and the English stand"
    );
}

/// An entry no member names holds no reading: a reading held here is what a
/// paused directory's derive reads in place of the entry's own (O320), and no
/// work was written from one.
#[test]
fn migration_27_holds_no_reading_for_an_entry_no_member_names() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..26]).expect("migrates to 26");
    let digest = "d".repeat(64);
    conn.execute_batch(&format!(
        "INSERT INTO root (id, path) VALUES (7, '/srv/manga');
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages, sha256)
         VALUES (7, 'a.cbz', 'file', 'zip', 10, 100, 3, '{digest}'),
                (7, 'b.cbz', 'file', 'zip', 10, 100, 2, NULL);"
    ))
    .expect("seeds a hashed and an unhashed schema-26 entry");

    migrate_with(&conn, &MIGRATIONS[..27]).expect("migrates to 27");

    assert_eq!(version(&conn).expect("reads the version"), 27);
    let hashed = format!("Text({digest:?})");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT rel_path, sha256, pages, held_sha256, held_format, held_pages, held_title
               FROM scan_entry ORDER BY rel_path"
        ),
        [
            [
                r#"Text("a.cbz")"#,
                hashed.as_str(),
                "Integer(3)",
                "Null",
                "Null",
                "Null",
                "Null"
            ],
            [
                r#"Text("b.cbz")"#,
                "Null",
                "Integer(2)",
                "Null",
                "Null",
                "Null",
                "Null"
            ]
        ],
        "each entry keeps its own reading and holds none"
    );
}

/// A schema-26 store as a walk and a stamp left it under `/srv/manga`: one
/// work's members c001 (`a`, 2 pages), c002 (`b`, 3) and c003 (`c`, 4), and
/// an older edition's member at c001's path (`z`, 9, a lower id). c001's
/// entry is a changed file whose digest the walk cleared, c002's still names
/// the digest a stamp replaced on its member, and c003's names its member's.
fn store_at_26_beside_its_members() -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..26]).expect("migrates to 26");
    let [a, b, c, o, z] = ["a", "b", "c", "o", "z"].map(|digit| digit.repeat(64));
    conn.execute_batch(&format!(
        "INSERT INTO root (id, path) VALUES (7, '/srv/manga');
         INSERT INTO series (id, sort_title) VALUES (1, 'A');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
             VALUES (1, 'k', 's', 1, 't', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label)
             VALUES (1, 1, 'old', 'Old'), (2, 1, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
             (1, 1, 0, '/srv/manga/A/A - v01 - c001.cbz', '{z}', 9, 7),
             (2, 2, 0, '/srv/manga/A/A - v01 - c001.cbz', '{a}', 2, 7),
             (3, 2, 1, '/srv/manga/A/A - v01 - c002.cbz', '{b}', 3, 7),
             (4, 2, 2, '/srv/manga/A/A - v01 - c003.cbz', '{c}', 4, 7);
         INSERT INTO scan_entry
             (root_id, rel_path, kind, format, size, mtime, pages, sha256, title) VALUES
             (7, 'A/A - v01 - c001.cbz', 'file', 'zip', 10, 100, 5, NULL, 'Now'),
             (7, 'A/A - v01 - c002.cbz', 'file', 'zip', 10, 100, 3, '{o}', NULL),
             (7, 'A/A - v01 - c003.cbz', 'file', 'zip', 10, 100, 4, '{c}', NULL);"
    ))
    .expect("seeds a schema-26 work and its directory's entries");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT member_id, root_id FROM member_root ORDER BY member_id"
        )
        .len(),
        4,
        "the fixture: each member is held under the directory"
    );
    conn
}

/// The held reading `/srv/manga`'s entry at `rel_path` has after migrating:
/// its digest, format, pages and title.
fn held_after_27(conn: &Connection, rel_path: &str) -> Vec<Vec<String>> {
    rows_of(
        conn,
        &format!(
            "SELECT held_sha256, held_format, held_pages, held_title FROM scan_entry
              WHERE root_id = 7 AND rel_path = '{rel_path}'"
        ),
    )
}

/// A store paused before this version may hold a changed file whose digest
/// the walk cleared. Frozen, it would be passed over and its work rewritten
/// without it, so it holds its member's reading: the latest member written
/// at its path where two are.
#[test]
fn migration_27_holds_the_members_reading_for_an_entry_a_walk_cleared() {
    let conn = store_at_26_beside_its_members();

    migrate_with(&conn, &MIGRATIONS[..27]).expect("migrates to 27");

    assert_eq!(
        held_after_27(&conn, "A/A - v01 - c001.cbz"),
        [[
            format!("Text({:?})", "a".repeat(64)).as_str(),
            r#"Text("zip")"#,
            "Integer(2)",
            r#"Text("Now")"#
        ]],
        "member 2's digest and pages, beside the entry's own format and title"
    );
}

/// A stamp before this version wrote its new digest to the member alone, so
/// an entry can still name the old one; frozen, it would be passed over.
#[test]
fn migration_27_holds_the_members_digest_for_an_entry_on_the_one_a_stamp_replaced() {
    let conn = store_at_26_beside_its_members();

    migrate_with(&conn, &MIGRATIONS[..27]).expect("migrates to 27");

    assert_eq!(
        held_after_27(&conn, "A/A - v01 - c002.cbz"),
        [[
            format!("Text({:?})", "b".repeat(64)).as_str(),
            r#"Text("zip")"#,
            "Integer(3)",
            "Null"
        ]],
        "the member's digest, not the one the entry still names"
    );
}

/// An entry that names its member's digest is read as it is; a reading held
/// beside it would only be dropped again.
#[test]
fn migration_27_holds_no_reading_for_an_entry_on_its_members_digest() {
    let conn = store_at_26_beside_its_members();

    migrate_with(&conn, &MIGRATIONS[..27]).expect("migrates to 27");

    assert_eq!(
        held_after_27(&conn, "A/A - v01 - c003.cbz"),
        [["Null", "Null", "Null", "Null"]],
        "nothing held"
    );
}

/// The upgrade end to end: a directory paused on schema 26 after a walk
/// cleared a changed file's digest keeps that file's member through the
/// first derive after the upgrade, which freezes the directory (O320).
#[test]
fn a_directory_paused_before_migration_27_keeps_its_members() {
    let tree = crate::tests::tempdir("schema-27-paused");
    let part2 = "Alpha/Alpha - v01 - part2.cbz";
    crate::scan::tests::write_archive(&tree.path().join("Alpha/Alpha - v01 - part1.cbz"), 2);
    crate::scan::tests::write_archive(&tree.path().join(part2), 3);
    let library = crate::Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = crate::scan::add_root(&conn, tree.path()).expect("adds the directory");
    crate::scan::scan_root(&conn, &root).expect("walks it");
    crate::derive::derive(&conn).expect("derives");
    let members = "SELECT path, sha256, pages FROM member ORDER BY path";
    let before = rows_of(&conn, members);
    assert_eq!(before.len(), 2, "the fixture: one work of two members");
    conn.execute_batch(&format!(
        "ALTER TABLE scan_entry DROP COLUMN held_sha256;
         ALTER TABLE scan_entry DROP COLUMN held_format;
         ALTER TABLE scan_entry DROP COLUMN held_pages;
         ALTER TABLE scan_entry DROP COLUMN held_title;
         ALTER TABLE scan_entry DROP COLUMN counted_by;
         UPDATE meta SET value = '26' WHERE key = 'schema_version';
         UPDATE scan_entry SET sha256 = NULL, pages = 4 WHERE rel_path = '{part2}';"
    ))
    .expect("puts the store back to schema 26, part2 changed and walked");
    crate::scan::pause(&conn, std::slice::from_ref(&root)).expect("pauses it");

    migrate_with(&conn, &MIGRATIONS[..27]).expect("migrates to 27");
    crate::derive::derive(&conn).expect("derives with the directory frozen");

    assert_eq!(
        rows_of(&conn, members),
        before,
        "part2's member stands at its digest and pages"
    );
}

/// Each library is matched by content unless an admin turns it off, so one
/// the store already held starts on, as does one made after the migration.
#[test]
fn migration_28_turns_matching_on_for_every_library() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..27]).expect("migrates to 27");
    conn.execute_batch("INSERT INTO library (id, name) VALUES (70, 'Shelf'), (80, 'Other');")
        .expect("seeds two schema-27 libraries");

    migrate_with(&conn, &MIGRATIONS[..28]).expect("migrates to 28");

    assert_eq!(version(&conn).expect("reads the version"), 28);
    let switch = |id: i64| -> i64 {
        conn.query_row(
            "SELECT match_by_content FROM library WHERE id = ?1",
            [id],
            |r| r.get(0),
        )
        .expect("reads the switch")
    };
    assert_eq!(switch(70), 1, "Shelf is matched");
    assert_eq!(switch(80), 1, "Other is matched");
    conn.execute("INSERT INTO library (id, name) VALUES (90, 'Later')", [])
        .expect("a library made after the migration");
    assert_eq!(switch(90), 1, "a library made later is matched");

    assert_eq!(
        columns_of(&conn, "fingerprint"),
        [
            "sha256", "version", "outcome", "reason", "build", "pages", "prints", "read_at"
        ]
    );
    let row = "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
               VALUES (?1, 1, ?2, 0, x'')";
    for outcome in ["whole", "partial", "unreadable"] {
        assert_eq!(
            conn.execute(row, rusqlite::params![format!("d-{outcome}"), outcome]),
            Ok(1),
            "{outcome} is an outcome"
        );
    }
    assert!(
        conn.execute(row, rusqlite::params!["d-other", "other"])
            .is_err(),
        "no other outcome is stored"
    );
    assert!(
        conn.execute(row, rusqlite::params![None::<String>, "whole"])
            .is_err(),
        "no row is stored without a digest"
    );
}

/// [`TWO_DIR_LIBRARY`] at the current version: Shelf holding `/srv/manga` and
/// `/srv/raw`, and Other holding `/srv/other`, each through its link.
const TWO_LINKED_LIBRARIES: &str = "
    INSERT INTO library (id, name) VALUES (70, 'Shelf'), (80, 'Other');
    INSERT INTO root (id, path) VALUES (7, '/srv/manga'), (8, '/srv/raw'), (9, '/srv/other');
    INSERT INTO library_root (library_id, root_id) VALUES (70, 7), (70, 8), (80, 9);
";

/// [`TWO_LINKED_LIBRARIES`] with `/srv/other` linked to Shelf as well, and two
/// accounts: 2 granted Other alone, 3 granted Shelf alone.
fn other_shared_with_shelf() -> crate::Library {
    let library = crate::Library::open_in_memory().expect("library");
    {
        let conn = library.conn();
        conn.execute_batch(TWO_LINKED_LIBRARIES).expect("seeds");
        conn.execute_batch(
            "INSERT INTO library_root (library_id, root_id) VALUES (70, 9);
             INSERT INTO user (id, name, password_hash, every_library) VALUES
               (2, 'a', 'x', 0), (3, 'b', 'x', 0);
             INSERT INTO user_library (user_id, library_id) VALUES (2, 80), (3, 70);",
        )
        .expect("links /srv/other to Shelf and grants each library");
    }
    library
}

/// `(libraries, grants)` of library `id`: 1 and its grant count while it
/// stands, 0 and 0 once it has gone.
fn library_and_grants(conn: &Connection, id: i64) -> (i64, i64) {
    conn.query_row(
        "SELECT (SELECT count(*) FROM library WHERE id = ?1),
                (SELECT count(*) FROM user_library WHERE library_id = ?1)",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect("reads")
}

/// **A directory keeps at least one library**: its last link cannot be
/// deleted while the directory stands, whether its library has another
/// directory (`/srv/manga`) or none (`/srv/other`).
#[test]
fn a_directorys_last_link_cannot_be_unlinked() {
    let library = crate::Library::open_in_memory().expect("library");
    let conn = library.conn();
    conn.execute_batch(TWO_LINKED_LIBRARIES).expect("seeds");

    for statement in [
        "DELETE FROM library_root WHERE library_id = 80 AND root_id = 9",
        "DELETE FROM library_root WHERE library_id = 70 AND root_id = 7",
    ] {
        let refused = conn.execute(statement, []).expect_err(statement);
        assert!(
            refused
                .to_string()
                .contains("a directory keeps at least one library"),
            "{statement}: {refused}"
        );
    }
    assert_eq!(
        rows_of(&conn, LINKS),
        links(&[(70, 7), (70, 8), (80, 9)]),
        "every link stands"
    );
}

/// A directory linked to a second library can be unlinked from the first,
/// and the first, left with no directory, goes with its grants. The directory
/// stays, in the second.
#[test]
fn a_directory_linked_elsewhere_is_unlinked_and_takes_an_emptied_library_with_it() {
    let library = other_shared_with_shelf();
    let conn = library.conn();

    conn.execute(
        "DELETE FROM library_root WHERE library_id = 80 AND root_id = 9",
        [],
    )
    .expect("unlinks /srv/other from Other");

    assert_eq!(
        library_and_grants(&conn, 80),
        (0, 0),
        "Other went, and its grant"
    );
    assert_eq!(
        library_and_grants(&conn, 70),
        (1, 1),
        "Shelf stays, and its grant"
    );
    assert_eq!(
        rows_of(&conn, LINKS),
        links(&[(70, 7), (70, 8), (70, 9)]),
        "/srv/other is Shelf's"
    );
}

/// **A library cannot be deleted from under a directory it alone holds**: the
/// link the delete cascades to is that directory's last.
#[test]
fn a_library_cannot_be_deleted_while_it_alone_holds_a_directory() {
    let library = crate::Library::open_in_memory().expect("library");
    let conn = library.conn();
    conn.execute_batch(TWO_LINKED_LIBRARIES).expect("seeds");

    let refused = conn
        .execute("DELETE FROM library WHERE id = 80", [])
        .expect_err("Other alone holds /srv/other");

    assert!(
        refused
            .to_string()
            .contains("a directory keeps at least one library"),
        "{refused}"
    );
    assert_eq!(
        rows_of(&conn, LINKS),
        links(&[(70, 7), (70, 8), (80, 9)]),
        "Other and its link stand"
    );
}

/// A library whose every directory another library also holds can be
/// deleted, and its directories stay in the other.
#[test]
fn a_library_whose_directories_are_all_linked_elsewhere_is_deleted_and_they_stay() {
    let library = other_shared_with_shelf();
    let conn = library.conn();

    conn.execute("DELETE FROM library WHERE id = 80", [])
        .expect("deletes Other");

    assert_eq!(
        library_and_grants(&conn, 80),
        (0, 0),
        "Other went, and its grant"
    );
    assert_eq!(
        rows_of(&conn, LINKS),
        links(&[(70, 7), (70, 8), (70, 9)]),
        "/srv/other stays, in Shelf"
    );
    assert_eq!(
        rows_of(&conn, "SELECT count(*) FROM root WHERE id = 9"),
        vec![vec!["Integer(1)".to_string()]],
        "and the directory's row stands"
    );
}

/// Deleting a directory two libraries hold, the last of one of them, takes
/// that library with its grants and leaves the other with its own.
#[test]
fn a_directory_shared_by_two_libraries_takes_the_one_it_was_the_last_of() {
    let library = other_shared_with_shelf();
    let conn = library.conn();

    conn.execute("DELETE FROM root WHERE id = 9", [])
        .expect("deletes /srv/other");

    assert_eq!(
        library_and_grants(&conn, 80),
        (0, 0),
        "Other went, and its grant"
    );
    assert_eq!(
        library_and_grants(&conn, 70),
        (1, 1),
        "Shelf stays, and its grant"
    );
    assert_eq!(
        rows_of(&conn, LINKS),
        links(&[(70, 7), (70, 8)]),
        "Shelf keeps its own two"
    );
}

/// A store as the build before copies left it stops at version 33, short of
/// `034_copies.sql`'s tables, and [`migrate`] upgrades it as it does a real
/// one: its lookup marks are forgotten, a store holding a work owes a derive,
/// and each library starts with each copy an edition off.
#[test]
fn a_store_from_before_copies_stops_short_of_them_and_migrates_to_them() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    let tables = |conn: &Connection| -> Vec<String> {
        conn.prepare(
            "SELECT name FROM sqlite_master WHERE type = 'table'
                AND name IN ('spare', 'copy_pick', 'page_height', 'derive_owed')
              ORDER BY name",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the tables")
    };

    migrate_to_before_copies(&conn).expect("migrates to before copies");

    assert_eq!(
        (version(&conn), tables(&conn)),
        (Ok(33), Vec::<String>::new()),
        "the version before copies, and none of their tables"
    );
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (70, 'Shelf');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'raw');
         INSERT INTO match_lookup (sha256, fingerprint_version, scorer_version)
         VALUES ('d-a', 1, 1);",
    )
    .expect("a library, a work and a lookup mark in that schema");

    migrate(&conn).expect("upgrades");

    assert_eq!(
        (version(&conn), tables(&conn)),
        (
            Ok(SCHEMA_VERSION),
            ["copy_pick", "derive_owed", "page_height", "spare"]
                .map(str::to_owned)
                .to_vec()
        ),
        "this build's version, and the copies' tables"
    );
    let read = |sql: &str| -> Vec<(i64, Option<f64>)> {
        conn.prepare(sql)
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .unwrap_or_else(|e| panic!("{sql}: {e}"))
    };
    assert_eq!(
        (
            read("SELECT count(*), NULL FROM match_lookup"),
            read("SELECT id, NULL FROM derive_owed"),
            read("SELECT id, each_copy_an_edition FROM library"),
            read("SELECT id, volume_end FROM work"),
        ),
        (
            vec![(0, None)],
            vec![(1, None)],
            vec![(70, Some(0.0))],
            vec![(7, None)]
        ),
        "no mark, a derive owed, the switch off, and no range's end"
    );
}

#[test]
fn migration_47_adds_custom_cover_columns_and_preserves_existing_rows() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..46]).expect("migrates to 46");
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (7, 'Alpha');
         INSERT INTO work (id, content_key, slug, series_id, title, reading, hub)
         VALUES (11, 'k11', 'alpha-1', 7, 'Alpha 1', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (21, 11, 'raw', 'Raw');",
    )
    .expect("seeds schema-46 rows");

    migrate_with(&conn, &MIGRATIONS[..47]).expect("migrates to 47");

    assert_eq!(version(&conn).expect("reads the version"), 47);
    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, sort_title, custom_cover_sha256 FROM series ORDER BY id"
        ),
        [["Integer(7)", r#"Text("Alpha")"#, "Null"]]
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, slug, title, custom_cover_sha256 FROM work ORDER BY id"
        ),
        [[
            "Integer(11)",
            r#"Text("alpha-1")"#,
            r#"Text("Alpha 1")"#,
            "Null"
        ]]
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, work_id, key, custom_cover_sha256 FROM edition ORDER BY id"
        ),
        [["Integer(21)", "Integer(11)", r#"Text("raw")"#, "Null"]]
    );
}

#[test]
fn migration_50_gives_every_position_an_id_of_its_own() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..49]).expect("migrates to 49");
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'kaguya-v01', 'Kaguya v01', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (70, 7, 'raw', 'Raw'), (71, 7, 'en', 'English');",
    )
    .expect("seeds a schema-49 work");
    conn.execute(
        "INSERT INTO progress
           (user_id, work_id, edition, slot, updated, completed_at, read_count,
            at_sha256, at_nth, at_page, at_half, end_observation)
         VALUES (1, 7, 'raw', 89, '2026-12-01 10:00:00', '2026-12-02', 3,
                 'volume', 0, 89, NULL, ?1),
                (1, 7, 'en', 4, '2026-12-03 11:00:00', NULL, 1,
                 'volume', 0, 4, 'left', NULL)",
        [r#"{"kind":"comic","at":{"sha256":"volume","nth":0,"page":89}}"#],
    )
    .expect("seeds two positions");
    let columns = "SELECT user_id, work_id, edition, slot, updated, completed_at, read_count,
                          at_sha256, at_nth, at_page, at_half, end_observation
                     FROM progress ORDER BY edition";
    let before = rows_of(&conn, columns);

    migrate_with(&conn, &MIGRATIONS[..50]).expect("migrates to 50");

    assert_eq!(version(&conn).expect("reads the version"), 50);
    assert_eq!(
        rows_of(&conn, columns),
        before,
        "every other column as it was"
    );
    let ids: Vec<String> = conn
        .prepare("SELECT save_id FROM progress ORDER BY edition")
        .and_then(|mut statement| {
            statement
                .query_map([], |row| row.get::<_, String>(0))?
                .collect()
        })
        .expect("reads the ids");
    assert_eq!(ids.len(), 2);
    for id in &ids {
        assert!(
            id.len() == 32 && id.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')),
            "32 lowercase hex characters: {id}"
        );
    }
    assert_ne!(ids[0], ids[1], "an id of each position's own");
}

#[test]
fn migration_51_adds_chapter_split_columns_and_placement_table() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..50]).expect("migrates to 50");
    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash, role) VALUES
           (4, 'curator', '!', 'admin'),
           (5, 'placer', '!', 'admin');
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, volume_first, volume_last,
            fingerprint_version, scorer_version)
         VALUES
           (9, 'volume', 'c-1', 'v-1', 0.95, 18, 20, 20, 120, 20, 118, '[]', 10, 29, 3, 3);",
    )
    .expect("seeds schema-50 rows");

    migrate_with(&conn, &MIGRATIONS[..51]).expect("migrates to 51");

    assert_eq!(version(&conn).expect("reads the version"), 51);
    assert_eq!(
        rows_of(
            &conn,
            "SELECT id, state, split_by, split_at, split_group FROM chapter_match ORDER BY id"
        ),
        [["Integer(9)", r#"Text("scored")"#, "Null", "Null", "Null"]],
        "existing chapter_match rows default to scored with NULL split provenance"
    );
    assert_eq!(
        columns_of(&conn, "chapter_placement"),
        [
            "chapter_sha256",
            "series_title",
            "volume",
            "placed_by",
            "placed_at",
        ]
    );
    conn.execute("UPDATE chapter_match SET state = 'other' WHERE id = 9", [])
        .expect_err("CHECK refuses states other than scored and split");

    conn.execute_batch(
        "UPDATE chapter_match
            SET state = 'split', split_by = 4, split_at = '2026-12-17 00:00:00', split_group = 9
          WHERE id = 9;
         INSERT INTO chapter_placement (chapter_sha256, series_title, volume, placed_by)
         VALUES ('c-2', 'Alpha', 2.0, 5);",
    )
    .expect("writes split provenance and a chapter_placement row");

    assert_eq!(
        rows_of(
            &conn,
            "SELECT chapter_sha256, series_title, volume, placed_by, placed_at IS NOT NULL
               FROM chapter_placement"
        ),
        [[
            r#"Text("c-2")"#,
            r#"Text("Alpha")"#,
            "Real(2.0)",
            "Integer(5)",
            "Integer(1)",
        ]]
    );

    conn.execute_batch("DELETE FROM user WHERE id IN (4, 5);")
        .expect("deletes users");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT state, split_by, split_group FROM chapter_match WHERE id = 9"
        ),
        [[r#"Text("split")"#, "Null", "Integer(9)"]],
        "deleting user clears split_by to NULL while preserving the split"
    );
    assert_eq!(
        rows_of(
            &conn,
            "SELECT chapter_sha256, series_title, volume, placed_by FROM chapter_placement"
        ),
        [[r#"Text("c-2")"#, r#"Text("Alpha")"#, "Real(2.0)", "Null"]],
        "deleting user clears placed_by to NULL while preserving the hand placement"
    );
}

#[test]
fn progress_clear_cascades_on_work_and_user_delete() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    migrate_with(&conn, &MIGRATIONS[..51]).expect("migrates to 51");
    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash) VALUES (10, 'reader-a', '!');
         INSERT INTO user (id, name, password_hash) VALUES (11, 'reader-b', '!');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (20, 'k-20', 'w-20', 'Work 20', 'ltr', 'en'),
                (21, 'k-21', 'w-21', 'Work 21', 'ltr', 'en');",
    )
    .expect("seeds schema-51 rows");

    migrate(&conn).expect("migrates to the current schema");
    assert_eq!(version(&conn).expect("reads the version"), SCHEMA_VERSION);
    assert_eq!(
        columns_of(&conn, "progress_clear"),
        ["user_id", "work_id", "clear_id"]
    );

    conn.execute_batch(
        "INSERT INTO progress_clear (user_id, work_id, clear_id) VALUES
           (10, 20, 'c1'),
           (10, 21, 'c2'),
           (11, 20, 'c3');",
    )
    .expect("inserts progress_clear rows");

    conn.execute("DELETE FROM work WHERE id = 20", [])
        .expect("deletes work 20");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT user_id, work_id, clear_id FROM progress_clear ORDER BY user_id, work_id"
        ),
        [["Integer(10)", "Integer(21)", r#"Text("c2")"#]]
    );

    conn.execute("DELETE FROM user WHERE id = 10", [])
        .expect("deletes user 10");
    assert!(
        rows_of(
            &conn,
            "SELECT user_id, work_id, clear_id FROM progress_clear"
        )
        .is_empty(),
        "deleting user cascades to progress_clear"
    );
}

#[test]
fn migration_55_adds_block_starts_to_entries_and_members() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..54]).expect("migrates to 54");

    migrate_with(&conn, &MIGRATIONS[..55]).expect("migrates to 55");

    assert_eq!(version(&conn), Ok(55));
    for table in ["scan_entry", "member"] {
        assert!(
            columns_of(&conn, table).iter().any(|c| c == "block_starts"),
            "{table} holds block_starts"
        );
    }
}

#[test]
fn migration_54_adds_between_volume_columns_and_address_index() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..53]).expect("migrates to 53");
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 's-vol-1', 'S Vol. 1', 'rtl', 'en')",
        [],
    )
    .expect("seeds a schema-53 work row");

    migrate_with(&conn, &MIGRATIONS[..54]).expect("migrates to 54");

    assert_eq!(version(&conn), Ok(54));
    let work_columns = columns_of(&conn, "work");
    for col in [
        "between_volume",
        "between_side",
        "between_order",
        "between_extra",
        "between_end",
    ] {
        assert!(
            work_columns.iter().any(|c| c == col),
            "work columns should include {col}: {work_columns:?}"
        );
    }

    let row: (Option<f64>, Option<i64>, Option<f64>, i64, Option<f64>) = conn
        .query_row(
            "SELECT between_volume, between_side, between_order, between_extra, between_end
               FROM work WHERE id = 7",
            [],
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
        .expect("reads seeded work row");
    assert_eq!(row, (None, None, None, 0, None));

    for valid in [
        "UPDATE work SET between_side = -1 WHERE id = 7",
        "UPDATE work SET between_side = 1 WHERE id = 7",
        "UPDATE work SET between_side = NULL WHERE id = 7",
    ] {
        conn.execute(valid, []).expect(valid);
    }
    for invalid in [
        "UPDATE work SET between_side = 0 WHERE id = 7",
        "UPDATE work SET between_side = 2 WHERE id = 7",
    ] {
        conn.execute(invalid, [])
            .expect_err("CHECK refuses between_side values other than -1 and 1");
    }

    assert_eq!(
        rows_of(
            &conn,
            "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'work'
                AND name = 'work_between_address'"
        ),
        [[r#"Text("work_between_address")"#]]
    );
}

/// What `EXPLAIN QUERY PLAN` says of `sql`, one step each, its parameters
/// left unbound.
fn plan_of(conn: &Connection, sql: &str) -> Vec<String> {
    conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
        .expect(sql)
        .raw_query()
        .mapped(|row| row.get(3))
        .collect::<rusqlite::Result<Vec<_>>>()
        .expect(sql)
}

/// Whether `plan` seeks `table` (under the name the statement gives it) through
/// `index` on `columns`, and nowhere reads the whole of it.
fn seeks(plan: &[String], table: &str, index: &str, columns: &str) -> bool {
    plan.iter().any(|step| {
        step.starts_with(&format!("SEARCH {table} USING "))
            && step.contains(&format!("INDEX {index} ({columns})"))
    }) && !plan
        .iter()
        .any(|step| step.split_whitespace().take(2).eq(["SCAN", table]))
}

/// A migrated store with foreign keys on, as `Library::open` sets them.
fn migrated() -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on");
    migrate(&conn).expect("migrates");
    conn
}

/// The shapes `alignment` is read in by its work: one work's rows
/// (`project.rs`'s `alignments_for`), the delete ahead of a document's rows
/// (`import::replace_alignments`), the cascade from a deleted work, and the
/// "does this work hold one" `browse.rs`'s `aligned_clause` asks once per work
/// a grid or list shows. A scan of the table for the last makes a listing of
/// every work cost the table once per work.
#[test]
fn a_works_alignments_are_found_by_index() {
    let conn = migrated();
    let every = crate::account::Access::Every;
    let aligned = crate::browse::aligned_clause(&every, &every);
    let listed = format!("SELECT w.id, {aligned} FROM work w");
    let mut scanned = Vec::new();
    for (sql, named) in [
        (
            "SELECT id, from_key, to_key FROM alignment WHERE work_id = 7 ORDER BY id",
            "alignment",
        ),
        ("DELETE FROM alignment WHERE work_id = 7", "alignment"),
        ("DELETE FROM work WHERE id = 7", "alignment"),
        (listed.as_str(), "a"),
    ] {
        let plan = plan_of(&conn, sql);
        if !seeks(&plan, named, "alignment_by_work", "work_id=?") {
            scanned.push((sql, plan));
        }
    }
    assert!(scanned.is_empty(), "{scanned:#?}");
}

/// The two statements a document's import asks `work` by its path in
/// (`import::find_by_path`, `import::clear_stale_path_claim`): a scan of `work`
/// for either makes importing a directory of documents cost the table per
/// document. A work with no document takes no room in the index.
#[test]
fn a_work_is_found_by_its_sidecar_path_by_index() {
    let conn = migrated();
    let mut scanned = Vec::new();
    for sql in [
        crate::import::WORK_AT_SIDECAR_PATH,
        crate::import::CLEAR_SIDECAR_PATH,
    ] {
        let plan = plan_of(&conn, sql);
        if !seeks(&plan, "work", "work_by_sidecar_path", "sidecar_path=?") {
            scanned.push((sql, plan));
        }
    }
    assert!(scanned.is_empty(), "{scanned:#?}");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT partial FROM pragma_index_list('work') WHERE name = 'work_by_sidecar_path'"
        ),
        [["Integer(1)"]],
        "holds only the works that name a document"
    );
}

/// `librarydoc.rs`'s two lookups of the series holding a title, by the title
/// alone. Each keeps the lowest `series_id`, which the index's second column
/// hands back first, with no sort.
/// `proposals::tests::a_titles_owner_is_found_by_index` holds the raise's own.
#[test]
fn the_series_holding_a_title_is_found_by_index() {
    let conn = migrated();
    let mut scanned = Vec::new();
    for sql in [
        crate::librarydoc::SERIES_WITH_TITLE,
        crate::librarydoc::OTHER_SERIES_WITH_TITLE,
    ] {
        let plan = plan_of(&conn, sql);
        if !seeks(&plan, "series_title", "series_title_by_title", "title=?")
            || plan.iter().any(|step| step.contains("TEMP B-TREE"))
        {
            scanned.push((sql, plan));
        }
    }
    assert!(scanned.is_empty(), "{scanned:#?}");
}

/// The works holding one of a copy set's files by its digest or its path, as
/// `derive/copy_sets.rs`'s `stored_keys` asks: two seeks, where either half
/// without an index makes it a scan of `member` per set.
/// `derive::tests::a_held_works_path_probes_start_from_the_members_at_the_path`
/// holds the two probes of `derive::held_by_path_statements`.
#[test]
fn the_works_holding_a_copy_sets_files_are_found_by_index() {
    let conn = migrated();
    let plan = plan_of(&conn, crate::derive::WORKS_HOLDING_FILES);
    assert!(seeks(&plan, "m", "member_by_path", "path=?"), "{plan:#?}");
    assert!(seeks(&plan, "m", "member_by_sha", "sha256=?"), "{plan:#?}");
}

/// Inserts one `content_match` row (id 1) and one `chapter_match` row
/// (id 1) with every column the schema needs, for the decision tests.
fn seed_one_pair_of_each(conn: &Connection) {
    conn.execute_batch(
        "INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, runs)
         VALUES (1, 'a-1', 'b-1', 0.42, 6, 20, 20, 24, 24, '[[0, 9, 0, 9]]');
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, runs, volume_first, volume_last,
            fingerprint_version, scorer_version)
         VALUES
           (1, 'volume', 'c-1', 'v-1', 0.41, 8, 20, 20, 120, 20, 118, '[]', 10, 29, 3, 3);",
    )
    .expect("seeds one pair of each kind");
}

/// Spec §13: every pair stored before 058 starts with no decision, so every
/// stored pair below the bar is open, and no row is rewritten. Each column is
/// seeded off its default so a migration that rebuilt a table and lost one
/// would show here.
#[test]
fn migration_058_leaves_every_stored_pair_undecided() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate_with(&conn, &MIGRATIONS[..57]).expect("migrates to 57");
    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash, role) VALUES (4, 'curator', '!', 'admin');
         INSERT INTO content_match
           (id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages, floor, runs,
            state, split_by, split_at, split_group, scored_at,
            fingerprint_version, scorer_version)
         VALUES
           (3, 'a-3', 'b-3', 0.42, 6, 20, 21, 24, 25, 0.5, '[[0, 9, 0, 9]]',
            'split', 4, '2026-12-01 00:00:00', 3, '2026-11-30 00:00:00', 2, 3);
         INSERT INTO chapter_match
           (id, kind, chapter, other, c, long_paired, span, chapter_slots, other_slots,
            chapter_pages, other_pages, floor, runs, volume_first, volume_last,
            fingerprint_version, scorer_version, scored_at,
            state, split_by, split_at, split_group)
         VALUES
           (9, 'volume', 'c-9', 'v-9', 0.41, 8, 20, 20, 120, 20, 118, 0.6, '[[0, 19, 10, 29]]',
            10, 29, 4, 5, '2026-11-29 00:00:00', 'split', 4, '2026-12-02 00:00:00', 9);",
    )
    .expect("seeds a schema-57 pair of each kind");
    let before = ["content_match", "chapter_match"].map(|table| {
        let columns = columns_of(&conn, table);
        let rows = rows_of(&conn, &format!("SELECT * FROM {table}"));
        (table, columns, rows)
    });

    migrate(&conn).expect("migrates on");

    for (table, columns, rows) in before {
        assert_eq!(
            rows_of(
                &conn,
                &format!("SELECT decision, decided_by, decided_at FROM {table}")
            ),
            [["Null", "Null", "Null"]],
            "{table}'s stored pair is open"
        );
        assert_eq!(
            rows_of(
                &conn,
                &format!("SELECT {} FROM {table}", columns.join(", "))
            ),
            rows,
            "{table}'s stored pair is not rewritten"
        );
    }
}

#[test]
fn a_decision_outside_accepted_and_dismissed_is_refused() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate(&conn).expect("migrates");
    seed_one_pair_of_each(&conn);

    for table in ["content_match", "chapter_match"] {
        for taken in ["accepted", "dismissed"] {
            conn.execute(
                &format!("UPDATE {table} SET decision = ?1 WHERE id = 1"),
                [taken],
            )
            .unwrap_or_else(|e| panic!("{table} takes {taken}: {e}"));
        }
        let refused = conn
            .execute(
                &format!("UPDATE {table} SET decision = 'split' WHERE id = 1"),
                [],
            )
            .expect_err("a decision of 'split' is refused");
        assert!(
            refused.to_string().contains("CHECK constraint failed"),
            "{table} refuses 'split' by its CHECK: {refused}"
        );
        assert_eq!(
            rows_of(&conn, &format!("SELECT decision FROM {table}")),
            [[r#"Text("dismissed")"#]],
            "{table} keeps the decision it had"
        );
    }
}

/// A decision outlives its admin as `split_by` does (030_content_matches.sql):
/// deleting the account clears who decided and keeps what was decided.
#[test]
fn a_decision_outlives_the_admin_who_made_it() {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("foreign keys on, as `Library::open` sets them");
    migrate(&conn).expect("migrates");
    seed_one_pair_of_each(&conn);
    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash, role) VALUES
           (4, 'volumes', '!', 'admin'),
           (5, 'chapters', '!', 'admin');
         UPDATE content_match
            SET decision = 'dismissed', decided_by = 4, decided_at = '2026-12-20 00:00:00'
          WHERE id = 1;
         UPDATE chapter_match
            SET decision = 'dismissed', decided_by = 5, decided_at = '2026-12-20 00:00:00'
          WHERE id = 1;",
    )
    .expect("records a dismissal on each table");

    for (table, user) in [("content_match", 4), ("chapter_match", 5)] {
        conn.execute("DELETE FROM user WHERE id = ?1", [user])
            .unwrap_or_else(|e| panic!("deletes the admin who decided on {table}: {e}"));
        assert_eq!(
            rows_of(
                &conn,
                &format!("SELECT decision, decided_by, decided_at FROM {table}")
            ),
            [[
                r#"Text("dismissed")"#,
                "Null",
                r#"Text("2026-12-20 00:00:00")"#
            ]],
            "{table}'s dismissal stands with no one named"
        );
    }
}

/// A store at the version before the comic issues migration whose rules
/// `edit` changed first, migrated through it.
fn migrated_through_comic_issues(edit: &str) -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory connection");
    migrate_with(&conn, &MIGRATIONS[..58]).expect("migrates to 58");
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 's-vol-1', 'S Vol. 1', 'rtl', 'en')",
        [],
    )
    .expect("seeds a work");
    conn.execute_batch(edit).expect("edits the rules");
    migrate(&conn).expect("migrates through comic issues");
    assert_eq!(version(&conn), Ok(SCHEMA_VERSION));
    conn
}

/// The rule for comic issues as its migration seeds it.
fn issue_rule(id: i64, ordinal: i64) -> Vec<String> {
    rule_row(
        (id, ordinal, 1, None, "builtin-issue", "", "name"),
        "Comic issues: a file such as Batman 236 is a book of its own, in its directory's \
         series, and the v1 of a run is no volume",
        0,
    )
}

#[test]
fn the_rule_for_comic_issues_is_seeded_after_every_rule() {
    let rules = |edit| rows_of(&migrated_through_comic_issues(edit), RULE_ROWS);

    let seeded = rules("");
    assert_eq!(seeded.len(), 6, "{seeded:?}");
    assert_eq!(seeded.last(), Some(&issue_rule(7, 6)));

    let dragged = rules("UPDATE rule SET ordinal = 900 WHERE id = 2;");
    assert_eq!(dragged.last(), Some(&issue_rule(7, 901)));

    assert_eq!(rules("DELETE FROM rule;"), [issue_rule(1, 1)]);

    let at_the_largest = format!("UPDATE rule SET ordinal = {} WHERE id = 4;", i64::MAX);
    let conn = migrated_through_comic_issues(&at_the_largest);
    let (read, complaints) = crate::rules::read(&conn).expect("the rules still read");
    assert!(complaints.is_empty(), "{complaints:?}");
    assert_eq!(
        read.last().map(|rule| (rule.kind, rule.ordinal)),
        Some((crate::rules::RuleKind::BuiltinIssue, i64::MAX))
    );
}

#[test]
fn a_work_from_before_comic_issues_is_none() {
    let conn = migrated_through_comic_issues("");
    assert_eq!(
        rows_of(
            &conn,
            "SELECT issue_label, issue_title, issue_reading, issue_track, issue_order, issue_tag,
                    issue_put_away
               FROM work WHERE id = 7"
        ),
        [["Null"; 7]]
    );
}
