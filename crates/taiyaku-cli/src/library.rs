//! `taiyaku library import|export`: the sidecar's documents, into and out of
//! the on-disk library `taiyaku serve` now reads and writes progress and
//! notes through.
//!
//! `import_canonical` (below) is also what `serve` (`main.rs`) calls, for
//! every sidecar path it is handed, before it builds the `Work`s it serves —
//! design §5's "`taiyaku serve <sidecar>...` keeps working. It imports those
//! paths and serves them."
//!
//! ## The hazard this module closes, and the decision it makes about it
//!
//! `taiyaku-serve::works::row_id_for_write` mints a placeholder
//! `work` row so a reading position can be recorded before a sidecar is ever
//! imported. That row's `content_key` is the sentinel `bridge:{slug}` — never
//! a real 64-hex-character key — and its `sidecar_path` is whatever string
//! `taiyaku serve <path>` was invoked with, uncanonicalised.
//!
//! `taiyaku_library::import::sidecar` reconciles a later import against an
//! existing row by `content_key` first, which can never hit that sentinel,
//! and then by `sidecar_path` compared **as plain strings**. Two spellings of
//! one file — relative against absolute, a redundant `./`, a symlinked
//! parent — are the same work and different strings: an uncanonicalised
//! comparison misses, mints a *second* row, and silently orphans every note
//! and reading position recorded against the first. No error; the new work
//! simply looks empty.
//!
//! **Decision: canonicalise every sidecar path once, here, rather than
//! reconcile the placeholder by slug.** The two are not symmetric once
//! `taiyaku-serve`'s own slug derivation is in view: a placeholder row's slug
//! is `works::work_id(path)`, slugified from the sidecar's *filename*, while
//! `import::sidecar`'s `unique_slug` derives from the document's *title* —
//! two unrelated functions with no reason to ever agree, so "reconcile by
//! slug" would need a new correlation this schema does not carry (nothing on
//! a `work` row remembers which CLI-typed path minted it, only the path
//! itself, which is exactly the value in question). Canonicalising is a
//! single change at the one place a path enters this binary — `serve`'s
//! argument list and `library import`'s — needs no schema change, and
//! repairs the property the placeholder's own comparison already assumed
//! (that `sidecar_path` names one real file) rather than working around its
//! absence. Both `serve` and `library import` call through
//! [`import_canonical`], so a placeholder one mints and an import the other
//! runs still agree on what string names the file.
//!
//! Tested explicitly in this module's `tests.rs`: a placeholder row is
//! minted exactly as `row_id_for_write` mints one, carrying a reader's
//! recorded position, and a second import of the same file under a
//! different (but equivalent) spelling is shown to reuse it rather than
//! orphan it — and, discriminatingly, shown to orphan it when the same
//! import runs through `taiyaku_library::import::sidecar` directly, bypassing
//! this module's canonicalisation.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use rusqlite::OptionalExtension;
use taiyaku_core::{Merged, Sidecar};
use taiyaku_library::derive::Refusal;
use taiyaku_library::import::volume_text;
use taiyaku_library::preview::Placement;
use taiyaku_library::proposals::Offer;
use taiyaku_library::suggestions::{
    self, Listing, Moved, Preview, Side, Stranded, VolumeSuggestion,
};
use taiyaku_library::{Library, lease};

use crate::{flag_present, option_value, reject_positional_arguments, reject_unknown_flags};

/// Dispatch `library import|export`.
///
/// # Errors
///
/// Returns an error naming the subcommand if neither `import` nor `export`
/// was given, or whatever `import`/`export` itself returns.
pub(crate) fn command(args: &[String]) -> Result<(), String> {
    match args.first().map(String::as_str) {
        Some("import") => import(&args[1..]),
        Some("export") => export(&args[1..]),
        Some("scan") => scan(&args[1..]),
        Some("derive") => derive(&args[1..]),
        Some("libraries") => libraries(&args[1..]),
        Some("rules") => rules(&args[1..]),
        Some("proposals") => proposals(&args[1..]),
        Some("user") => crate::user::command(&args[1..]),
        Some("key") => crate::user::key_command(&args[1..]),
        Some("root") => root_command(&args[1..]),
        Some("backup") => backup(&args[1..]),
        Some(other) => Err(format!(
            "library has no subcommand `{other}`; it has import, export, scan, derive, \
             libraries, rules, proposals, user, key, root and backup"
        )),
        None => Err(
            "library needs a subcommand: import, export, scan, derive, libraries, rules, \
             proposals, user, key, root or backup"
                .to_string(),
        ),
    }
}

/// `taiyaku library backup [--out DIR] [--keep N] [--db PATH]` — store spec
/// §13.4 and spec C4 §5.
///
/// **`--out` writes somewhere the server will not look**, which the usage line
/// says out loud: `GET /api/library/backups` lists
/// `taiyaku_library::backup::directory_for(db)` and can only compute that one
/// directory. The flag is an escape hatch for an operator writing to another
/// volume, not a second configured location.
///
/// **`--keep` is absent by default.** A command that deletes files the first
/// time it runs is a surprise on the run where the operator is least sure what
/// it does; retention is opt-in, and the cron entry that wants it says so.
///
/// **No schedule**, per build design §5 and spec C4's: a cron entry runs this,
/// and the server has no timer for it.
///
/// # Errors
///
/// Returns an error if a flag is unknown or malformed, if the database cannot
/// be opened, if a backup of that name already exists, if the backup cannot be
/// written, or if a pruned file cannot be removed.
fn backup(args: &[String]) -> Result<(), String> {
    reject_unknown_flags("library backup", args, &["--db", "--out", "--keep"])?;
    reject_positional_arguments(
        "library backup",
        args,
        &["--db", "--out", "--keep"],
        "it takes flags only",
    )?;
    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let into = match option_value(args, "--out", "a directory")? {
        Some(dir) => PathBuf::from(dir),
        None => taiyaku_library::backup::directory_for(&db),
    };
    let keep = match option_value(args, "--keep", "a count")? {
        Some(n) => Some(
            n.parse::<usize>()
                .map_err(|_| format!("`--keep {n}` is not a count"))?,
        ),
        None => None,
    };

    let library = Library::open(&db)?;
    let taken = {
        let conn = library.conn();
        // **A collision is the caller's timing, not a fault**, and the CLI
        // says so in the terms a person at a terminal is in: the name carries
        // a whole-second stamp, so two runs inside one second have nowhere to
        // put the second. The route answers 409 for the same reason.
        taiyaku_library::backup::take(&conn, &into).map_err(|e| match e {
            taiyaku_library::backup::TakeError::Exists(why) => format!("{why}. Try again"),
            taiyaku_library::backup::TakeError::Failed(why) => why,
        })?
    };
    println!(
        "wrote {} ({} bytes)",
        into.join(&taken.name).display(),
        taken.bytes
    );

    if let Some(keep) = keep {
        for name in taiyaku_library::backup::prune(&into, keep)? {
            println!("pruned {}", into.join(&name).display());
        }
    }
    Ok(())
}

fn import(args: &[String]) -> Result<(), String> {
    reject_unknown_flags("library import", args, &["--db"])?;
    let positional: Vec<&String> = args.iter().take_while(|a| !a.starts_with("--")).collect();
    let [path] = positional.as_slice() else {
        return Err("usage: taiyaku library import <taiyaku.json> [--db PATH]".into());
    };
    let canonical = canonical_sidecar_path(Path::new(path))?;
    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;
    let (work_id, outcomes, migration) = import_canonical(&library, &canonical)?;
    for line in malformed_sibling_warnings(&canonical, &migration) {
        eprintln!("{line}");
    }
    println!(
        "imported {} as work {work_id}{}{}",
        canonical.display(),
        merge_summary(&outcomes),
        migration_summary(&migration)
    );
    Ok(())
}

fn export(args: &[String]) -> Result<(), String> {
    reject_unknown_flags(
        "library export",
        args,
        &["--all", "--db", "--dir", "--in-place", "--user"],
    )?;
    let dir = option_value(args, "--dir", "a directory")?.map(PathBuf::from);
    let in_place = flag_present(args, "--in-place");
    let all = flag_present(args, "--all");
    let positional: Vec<&String> = args.iter().take_while(|a| !a.starts_with("--")).collect();
    let user = option_value(args, "--user", "an account name")?;
    let usage = "usage: taiyaku library export <work>|--all [--dir DIR|--in-place] \
                 [--user NAME] [--db PATH]";
    if all && !positional.is_empty() {
        return Err(format!("{usage}: --all takes no work name"));
    }
    if !all && positional.len() != 1 {
        return Err(format!("{usage}: name exactly one work, or pass --all"));
    }
    // C2: with neither flag, `export::work` defaults to writing back over
    // `sidecar_path` — the file a work was imported from. That is exactly right
    // when the database is the more current copy, but the file can be ahead of
    // the database, and an unflagged export would silently revert it. Refusing
    // here, before any database is opened, makes overwriting the source a
    // decision a caller states rather than a default nobody chose.
    if dir.is_none() && !in_place {
        return Err(format!(
            "{usage}: refusing to write without --dir or --in-place — with neither, export \
             would write back over the sidecar each work was imported from, silently reverting \
             any change made to that file since. Pass --in-place to accept that, or --dir DIR \
             to write elsewhere instead"
        ));
    }
    // **`--in-place` and `--user` together is refused**, before any database is
    // opened. `--in-place` writes over the files a reader was handed, and
    // there is exactly one reader those files belong to. `--dir` writes
    // anybody's state anywhere, which is what a person reaching for `--user`
    // actually wants.
    if in_place && user.is_some() {
        return Err(format!(
            "{usage}: --in-place with --user would write one reader's notes and position \
             over another's own files. \
             Use --dir DIR to export a named reader's state somewhere of its own"
        ));
    }
    // `taiyaku_read::atomic::write` stages its temporary beside the target,
    // so the target directory has to exist before the first document is
    // written; a bare `--dir` naming a directory a caller has not created
    // yet is the ordinary case, not a mistake, so this creates it rather
    // than refusing. `export::work` creates the per-work subdirectory
    // underneath it — `DIR/<slug>/` — which is what stops every work in a
    // library, all of whose sidecars are named `taiyaku.json`, from writing
    // to the same five paths and overwriting each other.
    // Creating the parent here as well keeps an unusable `--dir` (a typo
    // into an unwritable place) a refusal before any database is opened.
    if let Some(d) = &dir {
        std::fs::create_dir_all(d).map_err(|e| format!("{}: {e}", d.display()))?;
    }

    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;
    let conn = library.conn();
    let targets: Vec<(i64, String)> = if all {
        all_work_ids(&conn)?
    } else {
        vec![work_by_slug(&conn, positional[0])?]
    };

    let user_id = resolve_export_user(&conn, user)?;
    export_targets(&conn, &targets, user_id, dir.as_deref()).map(|_| ())
}

/// Which reader's `notes` and `progress` an export writes into the sidecar.
///
/// **A sidecar carries one reader's state** — that is what the format is, and
/// spec A2 §5.1 declined to version it to hold several. So an export has to name
/// a reader, and the ones it did not write are reported by
/// `Exported::other_users` rather than silently dropped.
///
/// With no `--user`, the lowest account id: on every library that has ever
/// existed that is the row migration 1 seeded and `user promote` renamed, which
/// is the person running the command on the host. **Not a constant**: this is a
/// default for a flag.
fn resolve_export_user(conn: &rusqlite::Connection, named: Option<&str>) -> Result<i64, String> {
    use rusqlite::OptionalExtension as _;

    match named {
        Some(name) => conn
            .query_row("SELECT id FROM user WHERE name = ?1", [name], |row| {
                row.get(0)
            })
            .optional()
            .map_err(|e| format!("looking up the account `{name}`: {e}"))?
            .ok_or_else(|| format!("no account named `{name}` in this library")),
        None => conn
            // `MIN` over an empty table answers one row holding NULL rather than
            // no rows, so it is typed `Option<i64>` and the NULL is what
            // reaches the "no accounts" error below. A demo's visitor can have
            // the lowest id once the accounts before it are removed.
            .query_row("SELECT MIN(id) FROM user WHERE visitor = 0", [], |row| {
                row.get::<_, Option<i64>>(0)
            })
            .map_err(|e| format!("looking up this library's accounts: {e}"))?
            .ok_or_else(|| "this library holds no accounts at all".to_string()),
    }
}

/// How long `scan` waits for its own watch probe's event to arrive before
/// deciding a root cannot be watched. Two seconds: long enough for a real
/// filesystem's `inotify` (or its absence) to show up, short enough that
/// scanning several roots that cannot be watched does not cost minutes
/// finding that out one at a time — `watch::report_line`'s own doc comment
/// uses this exact figure in its worked example.
const PROBE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

/// `taiyaku library scan`: walk every known root, every directory one library
/// reaches under `--library NAME`, or one root under `--root PATH`; record what
/// §8's report says about each, derive series, works, editions and members from
/// the facts, and raise whatever proposals the new structure supports.
/// `--no-derive` stops after the walk, which is what makes "what would the
/// facts be" answerable without changing structure.
///
/// **`--add PATH` files the directory under `--library NAME`**, making that
/// library where none has the name, or links it there if another library holds
/// it; **alone it makes a library of its own**, and refuses a held directory.
/// It prints the library by the name the store holds, and whether it made it.
/// The directories to walk are chosen after the add, so `--add PATH --library
/// NAME` walks the directories `NAME` reaches, the new one among them.
///
/// **A root that cannot be scanned does not take the others down with it,
/// but it does take the exit status down with it.** Neither an outright
/// error from [`taiyaku_library::scan::scan_root`] (a permission refusal,
/// say) nor §8.1's empty-root refusal aborts the loop — each is named on
/// stderr and the run moves on to the next root, the same "write what can be
/// written" trade [`export_targets`] makes. But a scan whose only root
/// refused must not exit 0 over having done nothing — that is the no-roots
/// refusal's own failure arriving by another door, and a script watching the
/// exit code cannot see stderr. So every failure, refused or errored, is
/// counted, and if any root failed this returns `Err` naming how many of how
/// many, once every root has had its turn — [`export_targets`]'s own
/// precedent, applied here.
fn scan(args: &[String]) -> Result<(), String> {
    reject_unknown_flags(
        "library scan",
        args,
        &["--add", "--library", "--root", "--no-derive", "--db"],
    )?;
    reject_positional_arguments(
        "library scan",
        args,
        &["--add", "--library", "--root", "--db"],
        "a path reaches this command as `--add PATH` (a root it does not \
         know yet) or `--root PATH` (one it does)",
    )?;
    let add = option_value(args, "--add", "a path")?;
    let root_filter = option_value(args, "--root", "a path")?;
    let library_name = option_value(args, "--library", "a library name")?;
    if root_filter.is_some() && library_name.is_some() {
        return Err(
            "`--root` and `--library` each choose which directories are walked; pass one of them"
                .to_string(),
        );
    }
    let no_derive = flag_present(args, "--no-derive");
    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;

    if let Some(path) = add {
        // The checked add, the one `POST /api/library/libraries/{id}/dirs`
        // makes, so `--add` refuses what the route refuses, in its words.
        let conn = library.conn();
        // Asked before the add, which makes the library where none answers.
        let (filed, joined) = match library_name {
            Some(name) => (
                taiyaku_library::scan::InLibrary::Named(name),
                taiyaku_library::libraries::id_of(&conn, name)?,
            ),
            None => (taiyaku_library::scan::InLibrary::Own, None),
        };
        let added = taiyaku_library::scan::add_root_checked_in(&conn, Path::new(path), filed)
            .map_err(|e| format!("adding root {path}: {e}"))?;
        // The library the request named or made, never one read off the
        // directory, which may be in another library as well.
        let library = match library_name {
            Some(name) => taiyaku_library::libraries::id_of(&conn, name)?
                .ok_or_else(|| format!("no library named `{name}` after adding {path}"))?,
            // A library of its own is made only for a directory no library
            // holds, so it is the directory's one library.
            None => match added.root.libraries[..] {
                [made] => made,
                ref held => {
                    return Err(format!(
                        "{path} was added in its own library, yet is in libraries {held:?}"
                    ));
                }
            },
        };
        let name = stored_name(&conn, library)?;
        let line = match added.also_in.split_first() {
            None => added_line(&name, joined.is_none()),
            Some((first, rest)) => {
                linked_line(&added.root.path, &name, joined.is_none(), (first, rest))
            }
        };
        println!("{line}");
    }

    let roots = {
        let conn = library.conn();
        taiyaku_library::scan::roots(&conn)?
    };
    let library_filter = match library_name {
        Some(name) => Some(
            taiyaku_library::libraries::id_of(&library.conn(), name)?.ok_or_else(|| {
                format!("no library named `{name}`; `taiyaku library libraries` lists them")
            })?,
        ),
        None => None,
    };
    let selected = select_roots(roots, root_filter, library_filter)?;
    // The CLI is how an operator presses Scan, so it resumes what a cancel
    // paused, on the directories it covers alone (spec §7, "Pause").
    taiyaku_library::scan::unpause(&library.conn(), &selected)?;
    let total = selected.len();
    let mut failed: Vec<String> = Vec::new();

    for root in &selected {
        let report = {
            let conn = library.conn();
            taiyaku_library::scan::scan_root(&conn, root)
        };
        let report = match report {
            Ok(report) => report,
            Err(e) => {
                eprintln!("taiyaku: {}: {e}", root.path.display());
                failed.push(root.path.display().to_string());
                continue;
            }
        };
        if let Some(refusal) = &report.refused {
            eprintln!("taiyaku: {refusal}");
            failed.push(root.path.display().to_string());
            continue;
        }
        let probe = taiyaku_library::watch::probe(&root.path, PROBE_TIMEOUT);
        let interval = taiyaku_library::watch::interval_for(&probe);
        println!(
            "{}",
            taiyaku_library::watch::report_line(&root.path, &probe, report.dirs, interval)
        );
        println!("{}", scan_summary(&report));
    }

    if !no_derive {
        // Its own directories read fresh, as a pressed Scan's are, and every
        // other paused one frozen (O320).
        let fresh: Vec<i64> = selected.iter().map(|root| root.id).collect();
        let derived = derive_leased(
            &library,
            taiyaku_library::derive::Documents::Reconcile,
            &fresh,
        )?;
        println!("{}", derive_summary(&derived, derived.raised));
    }

    scan_result(&failed, total)
}

const DERIVE_USAGE: &str = "usage: taiyaku library derive [--db PATH]";

/// `taiyaku library derive [--db PATH]`: derive the whole store from what its
/// last walks recorded, and raise what it supports, as `scan`'s derive does,
/// walking no directory and writing nothing under one. It is for a store whose
/// directories are elsewhere or must stay as they are, such as a copy of a
/// real one, so it runs under [`taiyaku_library::derive::Documents::Skip`]:
/// `Reconcile` would write or rename a document under such a directory.
///
/// No directory is read fresh, so a paused one stays frozen (O320).
///
/// # Errors
///
/// Returns an error for an unknown flag or a bare word, if the database cannot
/// be opened, if the derive lease cannot be taken, or if the derive fails.
fn derive(args: &[String]) -> Result<(), String> {
    reject_unknown_flags("library derive", args, &["--db"])?;
    reject_positional_arguments(
        "library derive",
        args,
        &["--db"],
        &format!("it derives the whole store from its last walks; {DERIVE_USAGE}"),
    )?;
    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;
    let derived = derive_leased(&library, taiyaku_library::derive::Documents::Skip, &[])?;
    println!("{}", derive_summary(&derived, derived.raised));
    Ok(())
}

/// Derive the whole store under `documents` once no other derive holds its
/// lease ([`waited_lease`]), reading the paused directories `fresh` names as
/// their walk saved them.
///
/// # Errors
///
/// Returns an error if the lease cannot be taken or the derive fails.
fn derive_leased(
    library: &Library,
    documents: taiyaku_library::derive::Documents,
    fresh: &[i64],
) -> Result<taiyaku_library::derive::DeriveReport, String> {
    let lease = waited_lease(library).map_err(|e| format!("deriving: {e}"))?;
    let conn = library.conn();
    // One raiser, like one writer: `derive` already calls
    // `proposals::raise` once, at the end of its own pass, and returns
    // the count it opened.
    lease
        .holding(|| {
            taiyaku_library::derive::derive_watched(
                &conn,
                documents,
                fresh,
                &taiyaku_library::progress::Unwatched,
            )
            .and_then(taiyaku_library::derive::done)
        })
        .map_err(|e| format!("deriving: {e}"))
}

/// The store's derive lease, once no other derive holds it.
///
/// Another derive of this store, the server's scan or another `library
/// scan`, would interleave with the caller's work by work (O51), so this
/// waits for it. No timeout: the other derive always ends, and the line says
/// what is waited for.
///
/// # Errors
///
/// Returns an error if the lease cannot be taken.
fn waited_lease(library: &Library) -> Result<lease::DeriveLease<'_>, String> {
    let mut said = false;
    let mut waiting = |_: std::time::Duration| {
        if !said {
            said = true;
            eprintln!(
                "taiyaku: waiting for another derive of this library (the server's scan, \
                 or another `library scan` or `library derive`) to finish"
            );
        }
    };
    loop {
        if let Some(lease) = library.derive_lease(lease::Wait::Yes(&mut waiting))? {
            return Ok(lease);
        }
    }
}

/// The exit status half of §8.1's refusal, matching [`export_targets`]'s own
/// precedent for "some of these failed": every root that could be scanned,
/// was, but a caller relying on the exit code — a cron job, a script — must
/// not read a root that refused or errored as a quiet success. Named on
/// stderr already, as each failure happened; this is the one line that says
/// so where an exit code can see it.
fn scan_result(failed: &[String], total: usize) -> Result<(), String> {
    if failed.is_empty() {
        return Ok(());
    }
    Err(format!(
        "{} of {total} root(s) could not be scanned: {}. The reason for each is on stderr \
         above; what could be scanned, was",
        failed.len(),
        failed.join(", ")
    ))
}

/// Which roots `scan` processes this run: every known root, or every root the
/// one library whose id is `library` reaches, by path
/// ([`taiyaku_library::reach::walked_by`], the walk "Scan library" makes), or
/// — under `--root PATH` — the single one whose canonical path matches `root`.
/// `scan` refuses `--root` with `--library`, so it passes at most one of the
/// two.
///
/// # Errors
///
/// Returns an error naming `--add` if no `--root` filter was given and there
/// is no root to walk, in the store or in `library` — a scan with nothing to
/// scan is a refusal, not a silent success over an empty library — or naming
/// `root` if `--root PATH` cannot be canonicalised (it must exist) or matches
/// no root this library knows.
fn select_roots(
    roots: Vec<taiyaku_library::scan::Root>,
    root: Option<&str>,
    library: Option<i64>,
) -> Result<Vec<taiyaku_library::scan::Root>, String> {
    let roots = match library {
        Some(id) => taiyaku_library::reach::walked_by(&roots, id),
        None => roots,
    };
    if let Some(path) = root {
        let canonical = Path::new(path)
            .canonicalize()
            .map_err(|e| format!("--root {path}: {e}"))?;
        let matched: Vec<_> = roots.into_iter().filter(|r| r.path == canonical).collect();
        if matched.is_empty() {
            return Err(format!(
                "no known root at {}; pass --add {} to add it first",
                canonical.display(),
                canonical.display()
            ));
        }
        return Ok(matched);
    }
    if roots.is_empty() {
        return Err("there are no directories to scan; pass --add PATH to add one".to_string());
    }
    Ok(roots)
}

/// `taiyaku library libraries [--db PATH]`: every library, its directories, and
/// how many works each holds, then how many works are in none.
///
/// # Errors
///
/// Returns an error for an unknown flag or a bare word, if the database
/// cannot be opened, or if a read fails.
fn libraries(args: &[String]) -> Result<(), String> {
    reject_unknown_flags("library libraries", args, &["--db"])?;
    reject_positional_arguments("library libraries", args, &["--db"], "it takes flags only")?;
    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;
    let conn = library.conn();
    let listed = taiyaku_library::libraries::list(&conn)?;
    if let Some(line) = no_libraries_line(listed.len()) {
        println!("{line}");
    }
    for one in &listed {
        println!("{}", library_line(one));
        for dir in &one.dirs {
            println!("  {}", dir.display());
        }
    }
    if let Some(line) = unfiled_line(taiyaku_library::libraries::unfiled_works(&conn)?) {
        println!("{line}");
    }
    Ok(())
}

/// What the listing says where there is no library to list, and the command
/// that makes one. Extracted for the reason [`unfiled_line`] was.
fn no_libraries_line(libraries: usize) -> Option<String> {
    (libraries == 0).then(|| {
        "no libraries yet; `taiyaku library scan --add PATH` adds a directory as one".to_string()
    })
}

/// One library's heading line.
fn library_line(listed: &taiyaku_library::libraries::Listed) -> String {
    let dirs = listed.dirs.len();
    let noun = if dirs == 1 {
        "directory"
    } else {
        "directories"
    };
    format!("{}: {dirs} {noun}, {} work(s)", listed.name, listed.works)
}

/// The works in no library, said only when there are some. Extracted for the
/// reason `user::unrooted_note` was.
fn unfiled_line(works: usize) -> Option<String> {
    (works > 0).then(|| format!("{works} work(s) in no library"))
}

/// What `scan --add` says once the directory is added: the library it is now
/// in, by the name the store holds for it, and whether the add `created`
/// that library or the directory joined one already there.
fn added_line(library: &str, created: bool) -> String {
    if created {
        format!("created the library `{library}` for this directory")
    } else {
        format!("filed under the library `{library}`")
    }
}

/// The line `--add` prints for a directory linked into `library`, which it
/// made if `created`, naming each library that held it (`held`, the first and
/// the rest), whose settings it keeps: the libraries share them.
fn linked_line(path: &Path, library: &str, created: bool, held: (&str, &[String])) -> String {
    let (first, rest) = held;
    let verb = if rest.is_empty() { "holds" } else { "hold" };
    let rest: Vec<String> = rest.iter().map(|name| format!("`{name}`")).collect();
    let held = taiyaku_library::libraries::listed(&format!("`{first}`"), &rest);
    let path = path.display();
    if created {
        format!(
            "created the library `{library}` and linked `{path}` into it; {held} {verb} it too, \
             and its settings stay"
        )
    } else {
        format!("linked `{path}` into `{library}`; {held} {verb} it too, and its settings stay")
    }
}

/// The name the store holds for the library with this id.
///
/// # Errors
///
/// Returns an error if the read fails, which includes no library having the
/// id.
pub(crate) fn stored_name(conn: &rusqlite::Connection, id: i64) -> Result<String, String> {
    conn.query_row("SELECT name FROM library WHERE id = ?1", [id], |row| {
        row.get(0)
    })
    .map_err(|e| format!("reading the name of library {id}: {e}"))
}

const DOCUMENTS_USAGE: &str = "usage: taiyaku library root documents <path> on|off [--db PATH]";

/// Dispatch `library root`.
///
/// **One subcommand today, dispatched the same shape [`crate::user::command`]
/// uses for `library user`** — a `root` group rather than a bare
/// `library documents` command, because this library's other per-root settings
/// (`edition_key`, `default_kind`, `default_language`, `scan_interval_secs`)
/// would need a home too, and this is the one place a second root-scoped
/// command joins without reshaping the dispatch again.
///
/// # Errors
///
/// Returns an error naming the subcommand if none matches, or whatever the
/// subcommand itself returns.
fn root_command(args: &[String]) -> Result<(), String> {
    match args.first().map(String::as_str) {
        Some("documents") => root_documents(&args[1..]),
        Some(other) => Err(format!(
            "library root has no subcommand `{other}`; it has documents"
        )),
        None => Err("library root needs a subcommand: documents".to_string()),
    }
}

/// `taiyaku library root documents <PATH> on|off [--db PATH]`: flip
/// `root.keeps_documents` — migration 012's column, off by default since
/// the spec `2026-09-02-hand-documents-off-by-default-design.md`
/// — for the one root `PATH` names, and nothing else.
///
/// **Changes one column and stops.** It does not scan, does not derive, and
/// does not write, move or delete a single document. Turning documents on
/// gets them written by the next `taiyaku library scan`'s `hand::reconcile`
/// pass rather than by a second write path minted here. See
/// [`documents_state_line`] for why the printed line says so in full: the
/// reasonable reading of "now keeps documents" is that a file just
/// appeared, and it has not.
///
/// # Errors
///
/// Returns an error for an unknown flag, for anything other than exactly one
/// path and one of `on`/`off`, if `PATH` cannot be canonicalised or names no
/// root of this library (see [`root_named`]), or if the database cannot be
/// opened.
fn root_documents(args: &[String]) -> Result<(), String> {
    reject_unknown_flags("library root documents", args, &["--db"])?;
    let positional: Vec<&String> = args.iter().take_while(|a| !a.starts_with("--")).collect();
    let [path, state] = positional.as_slice() else {
        return Err(DOCUMENTS_USAGE.to_string());
    };
    let on = match state.as_str() {
        "on" => true,
        "off" => false,
        other => return Err(format!("`{other}` is not `on` or `off`")),
    };
    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;
    let conn = library.conn();
    let root = root_named(&conn, path)?;
    conn.execute(
        "UPDATE root SET keeps_documents = ?1 WHERE id = ?2",
        rusqlite::params![on, root.id],
    )
    .map_err(|e| format!("setting keeps_documents for {}: {e}", root.path.display()))?;
    println!("{}", documents_state_line(&root.path, on));
    Ok(())
}

/// The one root of this library whose canonicalised path is `given` —
/// resolved the same way [`select_roots`] resolves `scan --root`, so
/// `./library` and its absolute spelling name the same row here too.
///
/// **Does not fall back to a stored, uncanonicalisable path**: there is
/// nothing for `hand::reconcile` to write into on a root that cannot be
/// found, so this command's requirement is exactly `--root`'s.
///
/// # Errors
///
/// Returns an error naming `given` if it cannot be canonicalised (the path
/// must exist), or if no known root's stored path matches it.
fn root_named(
    conn: &rusqlite::Connection,
    given: &str,
) -> Result<taiyaku_library::scan::Root, String> {
    let canonical = Path::new(given)
        .canonicalize()
        .map_err(|e| format!("{given}: {e}"))?;
    taiyaku_library::scan::roots(conn)?
        .into_iter()
        .find(|root| root.path == canonical)
        .ok_or_else(|| {
            format!(
                "no known root at {}; `taiyaku library scan --add {}` would add it first",
                canonical.display(),
                canonical.display()
            )
        })
}

/// What [`root_documents`] prints once the column is set — pulled into a
/// pure function for the reason `crate::user::sessions_ended_note` and its
/// siblings give: a branch inside a `println!` is reachable only by running
/// the command.
///
/// **States what the flag means, not only what changed.** `on`/`off` alone
/// tells a reader nothing unless they already know what `keeps_documents`
/// governs; the second sentence is the fact a person actually wants — whether
/// a hand correction now has a copy that outlives the database, or lives in
/// the database alone.
///
/// **States plainly that nothing was just written.** The reasonable reading
/// of "this root now keeps documents" is that a file appeared, and it has
/// not — `root_documents` changes this one column and nothing else; the
/// document itself is `hand::reconcile`'s to write, the next time
/// `taiyaku library scan` runs it.
fn documents_state_line(path: &Path, on: bool) -> String {
    if on {
        format!(
            "{} now keeps documents: a hand edit is written beside the archives, at \
             <root>/.taiyaku/, and survives losing the database. Nothing is written yet — \
             the next `taiyaku library scan` writes it, through `hand::reconcile`, the same \
             as any other scan",
            path.display()
        )
    } else {
        format!(
            "{} no longer keeps documents: corrections live in the database only. Any \
             document already on disk is left exactly where it is — this does not delete it",
            path.display()
        )
    }
}

/// The counts one [`taiyaku_library::scan::scan_root`] call produced, beside
/// [`taiyaku_library::watch::report_line`]'s own line — the two together are
/// §8's report for one root.
///
/// `unreadable_dirs`, `excluded_dirs`, `excluded_files`,
/// `forgotten_by_exclusion`, `taken_over` and `bad_exclude_patterns` print
/// only when non-zero, the same rule [`derive_summary`] applies to its own
/// silent-outcome counters: a `Vec` nobody prints is a directory a person
/// never learns was skipped.
fn scan_summary(report: &taiyaku_library::scan::ScanReport) -> String {
    use std::fmt::Write as _;

    let mut line = format!(
        "  {} added, {} updated, {} gone",
        report.added, report.updated, report.gone
    );
    if !report.unreadable_dirs.is_empty() {
        let _ = write!(
            line,
            "; {} paths it could not read: {}",
            report.unreadable_dirs.len(),
            report.unreadable_dirs.join(", ")
        );
    }
    if !report.excluded_dirs.is_empty() {
        let _ = write!(
            line,
            "; {} directories excluded: {}",
            report.excluded_dirs.len(),
            report.excluded_dirs.join(", ")
        );
    }
    if report.excluded_files > 0 {
        let _ = write!(line, "; {} files excluded", report.excluded_files);
    }
    if report.forgotten_by_exclusion > 0 {
        let _ = write!(
            line,
            "; {} entries forgotten because a pattern now covers them",
            report.forgotten_by_exclusion
        );
    }
    if report.taken_over > 0 {
        let _ = write!(
            line,
            "; {} taken over from the directory around it",
            report.taken_over
        );
    }
    if !report.bad_exclude_patterns.is_empty() {
        let _ = write!(
            line,
            "; {} unusable exclude pattern(s): {}",
            report.bad_exclude_patterns.len(),
            report.bad_exclude_patterns.join(", ")
        );
    }
    line
}

/// Why [`derive_summary`]'s unreadable entries were skipped, one clause per
/// cause that happened — O90.
///
/// **A refused format prints as its count and its token** (`12 rar`), the
/// schema's own vocabulary, for the reason `taiyaku_read::Format::token`
/// gives: a friendlier spelling would be a second name for a value the
/// database already names. **The causes that are single faulty files print
/// their paths**, joined on `; ` like every other list on the line,
/// because a count alone leaves a person querying the database for the file.
/// A container holding no page images is a layout rather than a fault, so it
/// is only counted.
///
/// Every clause agrees with one and with many alike, for the reason
/// `series_holding_no_work`'s wording gives below.
fn unreadable_causes(unreadable: &taiyaku_library::derive::Unreadable) -> String {
    let mut causes: Vec<String> = unreadable
        .by_format
        .iter()
        .map(|(format, n)| format!("{n} {format}"))
        .collect();
    if !unreadable.uncounted.is_empty() {
        causes.push(format!(
            "{} whose pages could not be counted: {}",
            unreadable.uncounted.len(),
            unreadable.uncounted.join("; ")
        ));
    }
    if !unreadable.vanished.is_empty() {
        causes.push(format!(
            "{} gone before they could be hashed or measured: {}",
            unreadable.vanished.len(),
            unreadable.vanished.join("; ")
        ));
    }
    if !unreadable.unmeasured.is_empty() {
        causes.push(format!(
            "{} whose page height could not be measured: {}",
            unreadable.unmeasured.len(),
            unreadable.unmeasured.join("; ")
        ));
    }
    if unreadable.no_pages > 0 {
        causes.push(format!("{} holding no page images", unreadable.no_pages));
    }
    causes.join(", ")
}

/// What one `derive` + `raise` pass over the whole library produced.
///
/// `series`/`works`/`editions`/`members` print unconditionally — a library that genuinely
/// derived nothing is exactly as informative a zero as any other.
/// `chapters_in_entries`, `chapters_by_pages`, `chapters_by_hand`, `chapters_by_name`,
/// `between_volumes`, `issues` and `titletree_thumbnails` print only when non-zero, `folded_series` and
/// `split_series` only when filled, and so do `unreadable` (with [`unreadable_causes`]), `suppressed`,
/// `rekeyed`, `kept_editions`, `merged`, `spares`, `retired_editions`, `unretired_editions`,
/// `dropped_page_flags`, `dropped_alignments`, `unrecognised_kinds`, `emptied_works` and
/// `moved_editions` (with what their folds and moves wrote, what stopped existing, what
/// they dropped as a copy the target held identically, and what they discarded),
/// `unfolded_works` and `unmoved_editions`, `unreadable_hand`, `marked_missing`,
/// `found_again`, `series_holding_no_work`, `repaired_documents`, `unwritable_documents`,
/// `orphan_documents`, `declined_documents` and `stale_documents`:
/// [`taiyaku_library::derive::DeriveReport`]'s own doc comment is explicit that each
/// exists because a silent drop, a silent re-key, a silently orphaned edition, a silent
/// merge, a silently refused edition kind or a hand document derivation could not read is
/// indistinguishable from an empty library, from growth, from a clean derive, from a work
/// that genuinely holds one volume, from a rule that never named a kind, or from a
/// correction that was never written — a counter that never reaches this line is the
/// failure they were added to prevent.
///
/// **`emptied_works` is the sharpest of them**, being the only derive outcome
/// that deletes a `work` row: what moved with it, how many reading positions
/// stopped existing, what a labeller already held that it left alone, and what
/// its `DELETE` took and did not move all travel on the same line, so
/// "1 work folded away" can never stand on its own.
///
/// **The two position clauses sit together**, so the one number that is
/// about a reading position destroyed is not read in the middle of two
/// clauses about labelling. Grouping is the only thing a single line of prose
/// has instead of columns.
///
/// **`unfolded_works` and `unmoved_editions` print their reasons**, the way
/// [`scan_summary`] prints `unreadable_dirs`: the refusal messages name the
/// work and the edition keys, and a bare "1 superseded work left standing"
/// over a library of thousands tells a person something happened and gives
/// them nothing to look at.
///
/// **`series_holding_no_work` says "holding no work" and not "left empty".**
/// The field is a whole-library census taken after the folds. "Left empty"
/// would read as a claim that this run emptied those series.
/// The present participle also agrees with one series and with six alike — no
/// singular/plural branch, for the reason `fold::absorb`'s `edition(s)` gives.
/// The count is a census, deliberately so — see
/// `DeriveReport::series_holding_no_work`, which argues for it.
fn derive_summary(report: &taiyaku_library::derive::DeriveReport, raised: usize) -> String {
    use std::fmt::Write as _;

    let mut line = format!(
        "derived {} series, {} works, {} editions, {} members",
        report.series, report.works, report.editions, report.members
    );
    if report.chapters_in_entries > 0 {
        let _ = write!(
            line,
            ", {} chapters left in their series' chapter entry",
            report.chapters_in_entries
        );
    }
    if report.chapters_by_pages > 0 {
        let _ = write!(
            line,
            ", {} chapters placed in a volume by their pages",
            report.chapters_by_pages
        );
    }
    if report.chapters_by_hand > 0 {
        let _ = write!(
            line,
            ", {} chapters placed in a volume by hand",
            report.chapters_by_hand
        );
    }
    if report.chapters_by_name > 0 {
        let _ = write!(
            line,
            ", {} chapters joined to their volume by name",
            report.chapters_by_name
        );
    }
    if report.between_volumes > 0 {
        let _ = write!(
            line,
            ", {} extras and ranges listed between volumes",
            report.between_volumes
        );
    }
    if !report.folded_series.is_empty() {
        let _ = write!(
            line,
            ", chapter series read as their volumes': {}",
            report.folded_series.join("; ")
        );
    }
    if !report.split_series.is_empty() {
        let _ = write!(
            line,
            ", titles split into runs: {}",
            report.split_series.join("; ")
        );
    }
    if report.issues > 0 {
        let _ = write!(line, ", {} comic issues", report.issues);
    }
    if report.titletree_thumbnails > 0 {
        let _ = write!(
            line,
            ", {} cover thumbnail(s) left unread",
            report.titletree_thumbnails
        );
    }
    if report.unreadable.total() > 0 {
        let _ = write!(
            line,
            ", {} unreadable ({})",
            report.unreadable.total(),
            unreadable_causes(&report.unreadable)
        );
    }
    if report.suppressed > 0 {
        let _ = write!(line, ", {} suppressed", report.suppressed);
    }
    if report.rekeyed > 0 {
        let _ = write!(line, ", {} rekeyed", report.rekeyed);
    }
    if report.kept_editions > 0 {
        let _ = write!(line, ", {} editions kept", report.kept_editions);
    }
    if report.merged > 0 {
        let _ = write!(line, ", {} merged", report.merged);
    }
    if report.spares > 0 {
        let _ = write!(line, ", {} spare copies", report.spares);
    }
    if report.retired_editions > 0 {
        let _ = write!(
            line,
            ", {} editions retired (each file a spare, shown elsewhere or gone)",
            report.retired_editions
        );
    }
    if report.unretired_editions > 0 {
        let _ = write!(
            line,
            ", {} editions left standing though they hold a spare",
            report.unretired_editions
        );
    }
    if report.dropped_page_flags > 0 {
        let _ = write!(
            line,
            ", {} page flags dropped with the copy they marked",
            report.dropped_page_flags
        );
    }
    if report.dropped_alignments > 0 {
        let _ = write!(
            line,
            ", {} alignments dropped where no pair matches the copies shown",
            report.dropped_alignments
        );
    }
    if report.unrecognised_kinds > 0 {
        let _ = write!(
            line,
            ", {} unrecognised edition kinds",
            report.unrecognised_kinds
        );
    }
    // A move carries what a fold does, into the same counts, so they print
    // after whichever of the two happened.
    let carried = match (report.emptied_works, report.moved_editions) {
        (0, 0) => None,
        (folded, 0) => Some(format!("{folded} work(s) folded away")),
        (0, moved) => Some(format!(
            "{moved} edition(s) moved to the work holding their file"
        )),
        (folded, moved) => Some(format!(
            "{folded} work(s) folded away and {moved} edition(s) moved to the work holding \
             their file"
        )),
    };
    if let Some(carried) = carried {
        let _ = write!(
            line,
            ", {carried} ({} position(s) written, {} position(s) lost, \
             {} note(s) and {} truth page(s) moved, {} identical note(s) dropped, \
             {} truth page(s) already held, {} row(s) discarded, \
             {} alignment(s) not carried)",
            report.moved_positions,
            report.lost_positions,
            report.moved_notes,
            report.moved_truth_pages,
            report.dropped_notes,
            report.moved_truth_collisions,
            report.discarded_rows,
            report.uncarried_alignments,
        );
    } else if report.moved_positions > 0 || report.moved_notes > 0 {
        // A row that followed its page counts as moved without a fold or a
        // move, and the clause above, which sums it, prints only after one.
        let _ = write!(
            line,
            ", {} position(s) and {} note(s) followed their page to another edition",
            report.moved_positions, report.moved_notes
        );
    }
    if report.waiting_rows > 0 {
        let _ = write!(
            line,
            ", {} position(s) and note(s) left waiting where they were",
            report.waiting_rows
        );
    }
    if report.read_through > 0 {
        let _ = write!(
            line,
            ", {} volume(s) counted as read, their chapters read past",
            report.read_through
        );
    }
    let standing = match (report.unfolded_works, report.unmoved_editions) {
        (0, 0) => None,
        (works, 0) => Some(format!("{works} superseded work(s)")),
        (0, editions) => Some(format!("{editions} edition(s) whose move was refused")),
        (works, editions) => Some(format!(
            "{works} superseded work(s) and {editions} edition(s) whose move was refused"
        )),
    };
    if let Some(standing) = standing {
        let _ = write!(
            line,
            ", {standing} left standing: {}",
            report.unfoldable.join("; ")
        );
    }
    if !report.unreadable_hand.is_empty() {
        let _ = write!(
            line,
            ", {} hand document(s) unreadable: {}",
            report.unreadable_hand.len(),
            report.unreadable_hand.join("; ")
        );
    }
    if report.marked_missing > 0 {
        let _ = write!(line, ", {} work(s) marked missing", report.marked_missing);
    }
    if report.found_again > 0 {
        let _ = write!(line, ", {} missing work(s) found again", report.found_again);
    }
    if report.series_holding_no_work > 0 {
        let _ = write!(
            line,
            ", {} series holding no work",
            report.series_holding_no_work
        );
    }
    if report.repaired_documents > 0 {
        let _ = write!(
            line,
            ", {} document(s) written that were not on disk",
            report.repaired_documents
        );
    }
    if !report.unwritable_documents.is_empty() {
        let _ = write!(
            line,
            ", {} document(s) still not durable: {}",
            report.unwritable_documents.len(),
            report.unwritable_documents.join("; ")
        );
    }
    if !report.orphan_documents.is_empty() {
        // Path **and** title: the filename is a `content_key` naming content
        // that no longer exists, so the path alone gives a person nothing to
        // act on.
        //
        // **"No work owes it" here means what it says: nothing addresses
        // it.** A document a live work still addresses, whose root has
        // simply declined to keep it, is reported below under
        // `declined_documents` instead. Folding the two together would tell a
        // person who turned documents off, on every scan, that *every* hand
        // document in the library was stranded and owed to nothing, sending
        // them hunting for (or deleting) works that are perfectly fine; see
        // `taiyaku_library::hand::Orphan`'s own doc comment.
        //
        // **A fold's target is appended, not substituted.** The path and
        // title stay exactly as they were for every other orphan, and a
        // person who reads "here is a hash and a title" still gets that;
        // when a fold is why the document is stranded, `absorbed_into` gives
        // them a second, better thing to act on — the slug to go and look
        // at, and the title to recognise it by. See
        // `taiyaku_library::hand::Orphan::absorbed_into` for why this names
        // the target rather than moving the document there.
        let named: Vec<String> = report
            .orphan_documents
            .iter()
            .map(|orphan| {
                let mut text = match &orphan.title {
                    Some(title) => format!("{} (`{title}`)", orphan.path.display()),
                    None => orphan.path.display().to_string(),
                };
                if let Some(absorbed) = &orphan.absorbed_into {
                    let _ = write!(
                        text,
                        ", now held as an edition of `{}` (`{}`)",
                        absorbed.slug, absorbed.title
                    );
                }
                text
            })
            .collect();
        let _ = write!(
            line,
            ", {} document(s) no work owes: {}",
            named.len(),
            named.join("; ")
        );
    }
    if !report.declined_documents.is_empty() {
        // **Worded so it reads as a standing fact about this root, not a
        // loss.** "No work owes" — the orphan clause above — says a document
        // is stranded and invites a person to act on it; a declined document
        // is neither. "This root no longer keeps" names what is so:
        // `keeps_documents` is off, by someone's choice or by migration 012's
        // default, and the file at a perfectly good address is simply outside
        // what this root maintains.
        let named: Vec<String> = report
            .declined_documents
            .iter()
            .map(|declined| match &declined.title {
                Some(title) => format!("{} (`{title}`)", declined.path.display()),
                None => declined.path.display().to_string(),
            })
            .collect();
        let _ = write!(
            line,
            ", {} document(s) this root no longer keeps: {}",
            named.len(),
            named.join("; ")
        );
    }
    if !report.stale_documents.is_empty() {
        let _ = write!(
            line,
            ", {} document(s) disagree with the database: {}",
            report.stale_documents.len(),
            report.stale_documents.join("; ")
        );
    }
    let _ = write!(line, "; {raised} proposal(s) raised");
    if let Some(kept) = &report.kept_seed_rule {
        let _ = write!(line, "\n{}", kept_seed_line(kept));
    }
    line
}

/// The line [`derive_summary`] adds under its counts for a kept rule 1: a
/// standing fact about the rules rather than a count of this derive, so a
/// sentence of its own, naming the rule by its place in the list and its name.
/// It says nothing of which of it and the directory rule decides where both
/// give a book a series: the later of the two does, a drag can change which
/// that is, and the report does not carry the directory rule's place. A book
/// only one of them gives a series to keeps that series in either order. A
/// rule that is off decides nothing, so its line says it is off.
fn kept_seed_line(kept: &taiyaku_library::rules::KeptSeedRule) -> String {
    let off = if kept.enabled { "" } else { " It is off." };
    format!(
        "Rule {}, `{}`, is your own version of the seeded rule that took the series from the \
         first directory under the root, so it is kept.{off}",
        kept.position, kept.name
    )
}

/// What follows a line naming a proposal opened again because its rule is gone:
/// the rule's books stay where it put them until a derive, and an open proposal
/// about a series with no book is in no list.
const LISTED_AFTER_A_SCAN: &str =
    "  if a rule had already moved books, its proposal is listed again after the next scan";

/// `taiyaku library rules`: print this library's rule set as JSON
/// (`--export`, or nothing — the default is "show me what is there"), or
/// replace it wholesale from a file (`--import FILE`). §4: rules travel as
/// JSON rather than as a config file, because a config file would be a second
/// source of truth a UI writing rules would have to keep in step.
fn rules(args: &[String]) -> Result<(), String> {
    reject_unknown_flags("library rules", args, &["--export", "--import", "--db"])?;
    reject_positional_arguments(
        "library rules",
        args,
        &["--import", "--db"],
        "the rule set goes out on stdout with no argument at all, and comes \
         back in as `--import FILE`",
    )?;
    let import_path = option_value(args, "--import", "a file")?;
    let export_flag = flag_present(args, "--export");
    if export_flag && import_path.is_some() {
        return Err("library rules takes --export or --import, not both".to_string());
    }

    let db = resolve_db_path(option_value(args, "--db", "a path")?)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;
    let conn = library.conn();

    if let Some(path) = import_path {
        let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
        // The return value is every accepted proposal `import_json` itself
        // just reopened, because the rule it had accepted did not survive
        // the replace. Named here rather than only inside the library, the
        // same discipline the paragraph below applies to "nothing has been
        // re-derived yet".
        let reopened = taiyaku_library::rules::import_json(&conn, &text)
            .map_err(|e| format!("importing rules from {path}: {e}"))?;
        // **An import replaces the rule set and derives nothing.** The whole
        // claim rules make is that editing one re-derives the library without
        // touching the filesystem — so a person who has just replaced every
        // rule and seen only "imported" reasonably believes the library now
        // reflects them, and it does not until something calls `derive`. The
        // command that does is named here rather than left to be found, and
        // `--no-derive` is deliberately not offered as the answer: it is the
        // flag that stops the very thing this line is asking for.
        println!(
            "imported rules from {path}\n  \
             the rules are stored; nothing has been re-derived from them yet — \
             run `taiyaku library scan` to apply them"
        );
        if !reopened.is_empty() {
            println!(
                "  {} accepted proposal(s) lost the rule they were accepted by and are open \
                 again: {reopened:?}\n{LISTED_AFTER_A_SCAN}",
                reopened.len()
            );
        }
        return Ok(());
    }

    let json =
        taiyaku_library::rules::export_json(&conn).map_err(|e| format!("exporting rules: {e}"))?;
    println!("{json}");
    Ok(())
}

/// `taiyaku library proposals [--align] [--min-score N] [--dismissed | --accepted]
/// [--accept ID] [--dismiss ID] [--unaccept ID] [--reopen ID] [--db PATH]`: the surface
/// over `taiyaku_library::proposals`, and over [`suggestions`], the align suggestions,
/// which `--align` lists and an id `m12` names.
///
/// **Listing is the default**, with nothing after it: `library scan` already
/// raises proposals as a side effect of deriving, so the ordinary use of this
/// command is "what is in the inbox right now", not an action. `--dismissed` or
/// `--accepted` lists that state instead, for `--reopen` or `--unaccept`; `--min-score`
/// narrows any listing of proposals and nothing else — §6.1's threshold, not a suppression list.
///
/// **At most one of `--accept`, `--dismiss`, `--unaccept` and `--reopen`.** Each names a
/// proposal and performs the one action a person asked for; taking more than
/// one at once would leave which happened first, and to which id, ambiguous
/// the moment two flags named different proposals.
///
/// **Refusals are never reworded here.** `taiyaku_library::proposals::accept`
/// already says why it refuses in full — for example, naming exactly what a
/// swallowed directory would have taken. This command propagates that message
/// verbatim, as the other subcommands do for the library crate's errors.
///
/// # Errors
///
/// Returns an error, before the library opens, for an unknown flag, a stray argument, a flag
/// missing its value, more than one of `--accept`/`--dismiss`/`--unaccept`/`--reopen` or any with
/// a listing flag or `--min-score`, both states at once, a `--min-score` that is not a finite
/// number or is beside `--align`, or an id that will not parse; then if the database path will not
/// resolve or the database will not open; and once open, for an error from
/// `taiyaku_library::proposals`, [`suggestions`] or [`accept_suggestion`].
fn proposals(args: &[String]) -> Result<(), String> {
    reject_unknown_flags(
        "library proposals",
        args,
        &[
            "--align",
            "--min-score",
            "--dismissed",
            "--accepted",
            "--accept",
            "--dismiss",
            "--unaccept",
            "--reopen",
            "--db",
        ],
    )?;
    reject_positional_arguments(
        "library proposals",
        args,
        &[
            "--min-score",
            "--accept",
            "--dismiss",
            "--unaccept",
            "--reopen",
            "--db",
        ],
        "a proposal is named by id, as `--accept ID`, `--dismiss ID`, \
         `--unaccept ID` or `--reopen ID`",
    )?;

    let accept_id = option_value(args, "--accept", "a proposal id")?;
    let dismiss_id = option_value(args, "--dismiss", "a proposal id")?;
    let unaccept_id = option_value(args, "--unaccept", "a proposal id")?;
    let reopen_id = option_value(args, "--reopen", "a proposal id")?;
    let min_score = option_value(args, "--min-score", "a number")?;

    let actions = [accept_id, dismiss_id, unaccept_id, reopen_id]
        .iter()
        .filter(|a| a.is_some())
        .count();
    if actions > 1 {
        return Err(
            "library proposals takes at most one of --accept, --dismiss, --unaccept or \
             --reopen at a time"
                .to_string(),
        );
    }
    // Refused before the library opens: an action that ran and dropped the
    // flag would answer a listing request by changing a proposal, and taking
    // one of two listings asked for would leave out the other's rows unsaid.
    let align = flag_present(args, "--align");
    let dismissed = flag_present(args, "--dismissed");
    let accepted = flag_present(args, "--accepted");
    if dismissed && accepted {
        return Err(
            "library proposals takes at most one of --dismissed or --accepted at a time"
                .to_string(),
        );
    }
    for (listing, given) in [
        ("--dismissed", dismissed),
        ("--accepted", accepted),
        ("--align", align),
    ] {
        if given && actions > 0 {
            return Err(format!(
                "library proposals {listing} only lists, so it cannot be given with --accept, \
                 --dismiss, --unaccept or --reopen"
            ));
        }
    }
    // Beside an action the score would read as a condition no action checks,
    // and a threshold that is not finite names no score: `nan` is at or above
    // none, so it would list nothing while a proposal is open.
    if min_score.is_some() && actions > 0 {
        return Err(
            "library proposals --min-score only narrows a listing, so it cannot be given with \
             --accept, --dismiss, --unaccept or --reopen"
                .to_string(),
        );
    }
    // A suggestion's V runs to 1 and a proposal's score to 3, so one threshold
    // cannot narrow both.
    if min_score.is_some() && align {
        return Err(
            "library proposals --min-score only narrows a listing of proposals, so it cannot be \
             given with --align"
                .to_string(),
        );
    }
    let min_score = match min_score {
        Some(s) => {
            let score = s
                .parse::<f64>()
                .map_err(|_| format!("--min-score needs a number, and `{s}` is not one"))?;
            if !score.is_finite() {
                return Err(format!(
                    "--min-score needs a finite number, and `{s}` is not one"
                ));
            }
            score
        }
        None => 0.0,
    };
    let db_flag = option_value(args, "--db", "a path")?;
    // Parsed before `resolve_db_path`, so a bad id leaves a fresh `--db` path
    // without its directory or a database, and after the refusals above, so
    // beside a bad id each of them still answers with its own sentence.
    let accept_id = accept_id.map(parse_decided_id).transpose()?;
    let dismiss_id = dismiss_id.map(parse_decided_id).transpose()?;
    let unaccept_id = unaccept_id.map(parse_decided_id).transpose()?;
    let reopen_id = reopen_id.map(parse_decided_id).transpose()?;

    let db = resolve_db_path(db_flag)?;
    let library = Library::open(&db).map_err(|e| format!("opening the library: {e}"))?;

    if let Some(DecidedId::Suggestion(id)) = accept_id {
        return accept_suggestion(&library, id);
    }
    let conn = library.conn();
    if let Some(DecidedId::Proposal(id)) = accept_id {
        let rule_id = taiyaku_library::proposals::accept(&conn, id)?;
        println!("accepted proposal {id}: wrote rule {rule_id}");
        return Ok(());
    }
    match dismiss_id {
        Some(DecidedId::Proposal(id)) => {
            made(taiyaku_library::proposals::dismiss(&conn, id)?)?;
            println!("dismissed proposal {id}");
            return Ok(());
        }
        Some(DecidedId::Suggestion(id)) => {
            made(suggestions::dismiss(&conn, id, None)?)?;
            println!("dismissed align suggestion m{id}");
            return Ok(());
        }
        None => {}
    }
    match unaccept_id {
        Some(DecidedId::Proposal(id)) => {
            made(taiyaku_library::proposals::unaccept(&conn, id)?)?;
            println!(
                "un-accepted proposal {id}, and removed the rule it had written\n{LISTED_AFTER_A_SCAN}"
            );
            return Ok(());
        }
        Some(DecidedId::Suggestion(id)) => {
            made(suggestions::unaccept(&conn, id)?)?;
            println!("un-accepted align suggestion m{id}; {APPLY_IT}");
            return Ok(());
        }
        None => {}
    }
    // The undo of `--dismiss` (O72).
    match reopen_id {
        Some(DecidedId::Proposal(id)) => {
            made(taiyaku_library::proposals::reopen(&conn, id)?)?;
            println!("reopened proposal {id}");
            return Ok(());
        }
        Some(DecidedId::Suggestion(id)) => {
            made(suggestions::reopen(&conn, id)?)?;
            println!("reopened align suggestion m{id}");
            return Ok(());
        }
        None => {}
    }

    if align {
        let listing = if dismissed {
            Listing::Dismissed
        } else if accepted {
            Listing::Accepted
        } else {
            Listing::Open
        };
        return list_suggestions(&conn, listing);
    }

    let (state, listed) = if dismissed || accepted {
        let state = if dismissed { "dismissed" } else { "accepted" };
        let filter = taiyaku_library::proposals::Filter {
            state: Some(state.to_string()),
            kind: None,
            min_score,
        };
        let listed = taiyaku_library::proposals::list(&conn, &filter)
            .map_err(|e| format!("listing proposals: {e}"))?;
        (state, listed.into_iter().map(|l| l.proposal).collect())
    } else {
        let open = taiyaku_library::proposals::open(&conn, min_score)
            .map_err(|e| format!("listing proposals: {e}"))?;
        ("open", open)
    };
    if listed.is_empty() {
        println!("no {state} proposals at or above score {min_score}");
    }
    for proposal in &listed {
        println!("{}", proposal_line(proposal));
    }
    // Whatever `--min-score` left out, so the inbox hides no suggestion.
    if !dismissed && !accepted {
        let suggested = suggestions::count(&conn, Listing::Open)?;
        if suggested > 0 {
            println!("{suggested} open align suggestion(s); list them with --align");
        }
    }
    Ok(())
}

/// What a decision on an align suggestion leaves to do: it queues no update,
/// as one would run only when a server next started or an accept in the web
/// app woke it, at a time nobody chose (align suggestions spec
/// `2026-12-20-content-matching-align-suggestions-design.md`,
/// §14).
const APPLY_IT: &str = "run taiyaku library derive to apply it";

/// What the library made of a decision. **A refusal is this command's error,
/// unreworded**: the library answers one as [`Offer::Refused`] (O70), for
/// `taiyaku-serve`, which gives a refusal and a store failure different
/// statuses, and this command prints either and exits 1.
///
/// # Errors
///
/// The library's sentence, where it refused.
fn made<T>(offer: Offer<T>) -> Result<T, String> {
    match offer {
        Offer::Made(made) => Ok(made),
        Offer::Refused(why) => Err(why),
    }
}

/// Print the align suggestions `listing` holds, or that it holds none. An open
/// one that `--accept` would refuse says so, as its row in the web does.
///
/// # Errors
///
/// If the store refuses a read.
fn list_suggestions(conn: &rusqlite::Connection, listing: Listing) -> Result<(), String> {
    let _snapshot = taiyaku_library::one_snapshot(conn)
        .map_err(|e| format!("listing align suggestions: {e}"))?;
    let listed = suggestions::volumes(conn, listing)?;
    let refused = match listing {
        Listing::Open => suggestions::cannot_apply(conn, &listed)?,
        Listing::Accepted | Listing::Dismissed => HashMap::new(),
    };
    if listed.is_empty() {
        println!("no {} align suggestions", listing.as_str());
    }
    for suggestion in &listed {
        let refused = refused.get(&suggestion.id).map(|mark| mark.why);
        println!("{}", suggestion_line(suggestion, listing, refused));
    }
    Ok(())
}

/// `--accept m{id}`: accept the pair if that would move a file, having printed
/// what it moves and the volumes it empties.
///
/// The preview derives, so this holds the derive lease as `library derive`
/// does.
///
/// # Errors
///
/// The library's own sentence where it refuses the accept or fails, and
/// [`withheld_accept`]'s where its preview moves nothing.
fn accept_suggestion(library: &Library, id: i64) -> Result<(), String> {
    let lease = waited_lease(library)?;
    let conn = library.conn();
    lease.holding(|| {
        // Only an open pair is previewed. One already accepted previews no
        // move either, since the preview compares the library with this
        // decision and without it, and "would change nothing" would be untrue
        // of it; `accept` says why it refuses any pair that is not open.
        if suggestions::open_volume(&conn, id)?.is_some() {
            let preview = suggestions::preview(&conn, id)?;
            if preview.moves.is_empty() {
                return Err(withheld_accept(id, &preview));
            }
            println!("accepting align suggestion m{id} moves:");
            for moved in &preview.moves {
                println!("{}", move_line(moved));
            }
            for volume in &preview.stranded {
                println!("{}", stranded_line(volume, id));
            }
        }
        made(suggestions::accept(&conn, id, None)?)
    })?;
    println!("accepted align suggestion m{id}; {APPLY_IT}");
    Ok(())
}

/// Why `--accept m{id}` is refused where its preview moves nothing: it would
/// change nothing, or its files would not stay where it puts them.
fn withheld_accept(id: i64, preview: &Preview) -> String {
    let said = if preview.moves_again {
        "is not accepted"
    } else {
        "would change nothing in the library as it is"
    };
    let reason = preview.reason.as_ref();
    let reason = reason.map_or_else(String::new, |why| format!(": {why}"));
    format!("align suggestion m{id} {said}{reason}")
}

/// One file an accept moves, with where it is and where it goes.
fn move_line(moved: &Moved) -> String {
    let place = |at: &Placement| {
        let series = at
            .series
            .as_ref()
            .map_or_else(String::new, |series| format!("{series} / "));
        format!("{series}{} / {}", at.work, at.edition)
    };
    format!(
        "  {}: {} -> {}",
        moved.path,
        place(&moved.before),
        place(&moved.after)
    )
}

/// What an accept of `m{id}` leaves behind on a volume it empties.
fn stranded_line(s: &Stranded, id: i64) -> String {
    let volume = titled(&s.series, s.volume, s.volume_end);
    format!(
        "  places or notes saved in {volume} then open nothing; --unaccept m{id}, once applied, \
         usually brings them back"
    )
}

/// A volume as a line names it: `Oshinoko v03`.
fn titled(series: &str, volume: Option<f64>, volume_end: Option<f64>) -> String {
    let volume = volume.map_or_else(String::new, |volume| {
        let end = volume_end.map_or_else(String::new, |end| format!("-{}", volume_text(end)));
        format!(" v{}{end}", volume_text(volume))
    });
    format!("{series}{volume}")
}

/// One line of any `taiyaku library proposals --align` listing: the id a
/// decision takes, the score, and both files, side a first. An accepted line
/// says whether the pair is in effect, since an accept waits for a derive and
/// can stop applying after one. An open line says what `refused` keeps its
/// accept from applying.
fn suggestion_line(s: &VolumeSuggestion, listing: Listing, refused: Option<Refusal>) -> String {
    let side = |side: &Side| {
        let volume = titled(&side.series, side.volume, side.volume_end);
        format!("{volume} ({})", side.key)
    };
    let effect = match (listing, s.in_effect) {
        (Listing::Accepted, true) => " · in effect",
        (Listing::Accepted, false) => " · not in effect",
        (Listing::Open | Listing::Dismissed, _) => "",
    };
    let mark = refused.map_or("", cannot_apply);
    format!(
        "m{} [align volume] V={:.2}: {} ⇄ {}{effect}{mark}",
        s.id,
        s.v,
        side(&s.a),
        side(&s.b)
    )
}

/// What an open line ends with where `--accept` would be refused, in the words
/// the web's collapsed row uses. `--accept` gives the reason in full.
fn cannot_apply(why: Refusal) -> &'static str {
    match why {
        Refusal::KeyTaken => " · cannot apply: edition key taken",
        Refusal::HeldByRule => " · cannot apply: held by a rule",
        Refusal::HeldByHand => " · cannot apply: held by hand",
        Refusal::Split => " · cannot apply: kept apart by a Split",
        Refusal::PartOfACopy => " · cannot apply: part of a copy in several files",
    }
}

/// One line of any `taiyaku library proposals` listing: the id and kind
/// a `--accept`/`--dismiss`/`--unaccept`/`--reopen` call takes, the score
/// `--min-score` filters on, and `reason` — the human-readable sentence
/// [`taiyaku_library::proposals::raise`] itself wrote, which already names
/// the series involved, so this does not have to look them up a second time.
///
/// Pulled out as its own pure function for the reason `scan_summary` and
/// `derive_summary` are: a `println!` inline in `proposals` cannot be
/// asserted on directly, and the format is exactly the kind of thing that
/// silently drifts once nothing pins it.
fn proposal_line(proposal: &taiyaku_library::proposals::Proposal) -> String {
    format!(
        "{} [{}] score={:.1}: {}",
        proposal.id, proposal.kind, proposal.score, proposal.reason
    )
}

/// The row an `--accept`/`--dismiss`/`--unaccept`/`--reopen` argument names.
#[derive(Debug, Clone, Copy)]
enum DecidedId {
    /// A bare number: `proposal.id`.
    Proposal(i64),
    /// `m` and a number: `content_match.id`, an align suggestion.
    Suggestion(i64),
}

/// An `--accept`/`--dismiss`/`--unaccept`/`--reopen` argument, parsed as the row it
/// names.
///
/// # Errors
///
/// Returns an error naming `raw` if it is neither: as a suggestion's where it starts
/// with `m`, and as a proposal's where it does not.
fn parse_decided_id(raw: &str) -> Result<DecidedId, String> {
    let Some(digits) = raw.strip_prefix('m') else {
        return raw
            .parse()
            .map(DecidedId::Proposal)
            .map_err(|_| format!("`{raw}` is not a proposal id (a whole number)"));
    };
    // `i64` parses a sign, which no id a listing prints has.
    digits
        .parse()
        .ok()
        .filter(|_| digits.bytes().all(|byte| byte.is_ascii_digit()))
        .map(DecidedId::Suggestion)
        .ok_or_else(|| format!("`{raw}` is not a suggestion id (m and a whole number)"))
}

/// Export every named work, and report what happened to each.
///
/// **A work that fails does not abort the ones after it.** Propagating with
/// `?` would leave, under `--all`, the works before a single bad work — a NULL
/// `sidecar_path`, which `clear_stale_path_claim` can produce, most plausibly —
/// written and the works after it neither written nor named. Under
/// `--in-place` that is the worst available outcome: some of a reader's
/// sources overwritten from the database, the rest not, and no list of which.
///
/// The alternative considered and rejected was refusing before writing
/// anything. It cannot be done honestly: the failures here include a
/// serialisation error, a directory that cannot be created and a full disk,
/// none of which is knowable without doing the work, so a pre-flight could
/// only check the one predictable case and would sell an atomicity it does not
/// have. `export::work` already says so about the five files of one work — "a
/// document that did write is never wrong for having written, only possibly
/// out of step with a sibling that did not" — and this is the same claim one
/// level up. It is also the trade `serve_works` makes on the way in: one
/// sidecar that cannot be imported is skipped and named, not fatal.
///
/// So: write what can be written, name every failure on stderr as it happens,
/// and still exit non-zero, with a final line saying how many of how many
/// failed so a script sees it and a person can act on the names above. The
/// stdout summary counts the works that actually exported, not the works
/// asked for — "exported 12 document(s) across 3 work(s)" on a four-work
/// `--all` is the count that matches the files.
///
/// **Returns that document count**, which is the only reason this is not a
/// `Result<(), String>`: a figure that lives only in a `println!` cannot be
/// asserted, and a test needs a value. Its one production caller drops it —
/// the command's output is the printed line — but a claim a person reads off
/// the terminal after overwriting their own library is worth a test.
fn export_targets(
    conn: &rusqlite::Connection,
    targets: &[(i64, String)],
    user_id: i64,
    dir: Option<&Path>,
) -> Result<usize, String> {
    let mut total = 0usize;
    let mut failed: Vec<&str> = Vec::new();
    for (id, slug) in targets {
        match taiyaku_library::export::work(conn, *id, user_id, dir) {
            Ok(exported) => {
                for path in &exported.written {
                    println!("wrote {}", path.display());
                }
                // Named as loudly as a write, and on stdout beside them: under
                // `--in-place` this deleted a file in the reader's own library
                // because their state for it is now empty — see
                // `export::work`'s doc comment for why a stale document is
                // removed rather than left.
                for path in &exported.removed {
                    println!("removed {} (no longer any state for it)", path.display());
                }
                // The third outcome: a sibling document left exactly as it was.
                // One neutral line for every such path, because `kept` carries
                // no reason and the reasons differ (O268): never read, malformed,
                // unread beside rows that held state, written by a newer taiyaku,
                // or a notes or progress file whose state only another reader
                // holds. The way out differs too, so the line offers none; see
                // `export::work`'s "What an export will not touch".
                for path in &exported.kept {
                    println!("kept {} (left unchanged)", path.display());
                }
                // The fourth outcome, and the one nothing else here can say:
                // a sidecar carries one reader's notes and position, so an
                // export on a shared library leaves the other readers' behind.
                // Not an error and not a refusal — one set per file is the
                // format, not a fault — but it is a difference between
                // "exported" and "exported everything", and a person reading
                // the terminal is entitled to know which they got (§5.1). It
                // names what this run did not export: a kept file may hold it.
                if !exported.other_users.is_empty() {
                    println!(
                        "note: {} other reader(s) hold notes or a position for `{slug}`, \
                         and this run did not export their state: {}. A sidecar carries \
                         one reader's state; `--dir DIR --user NAME` exports theirs \
                         somewhere of its own (--in-place takes no --user)",
                        exported.other_users.len(),
                        exported.other_users.join(", ")
                    );
                }
                total += exported.written.len();
            }
            Err(e) => {
                eprintln!("taiyaku: exporting `{slug}`: {e}");
                failed.push(slug);
            }
        }
    }
    println!(
        "exported {total} document(s) across {} work(s)",
        targets.len() - failed.len()
    );
    if failed.is_empty() {
        return Ok(total);
    }
    // Phrased to read correctly at both ends of the range: `--all` over a
    // hundred works with one bad row, and a single named work that failed,
    // where there is no "rest" for a claim about it to be true of.
    Err(format!(
        "{} of {} work(s) could not be exported: {}. The reason for each is on \
         stderr above; what could be written, was",
        failed.len(),
        targets.len(),
        failed.join(", ")
    ))
}

fn all_work_ids(conn: &rusqlite::Connection) -> Result<Vec<(i64, String)>, String> {
    let mut stmt = conn
        .prepare("SELECT id, slug FROM work ORDER BY id")
        .map_err(|e| format!("listing works: {e}"))?;
    let rows = stmt
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .map_err(|e| format!("listing works: {e}"))?;
    rows.collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("reading works: {e}"))
}

fn work_by_slug(conn: &rusqlite::Connection, slug: &str) -> Result<(i64, String), String> {
    conn.query_row("SELECT id, slug FROM work WHERE slug = ?1", [slug], |row| {
        Ok((row.get(0)?, row.get(1)?))
    })
    .optional()
    .map_err(|e| format!("looking up work `{slug}`: {e}"))?
    .ok_or_else(|| format!("no work `{slug}` in this library"))
}

/// Fixed-field style, the discipline `--stats` (`stats.rs`) and
/// `duplicate-survey.sh` established: a merge's outcomes are counted rather
/// than swallowed, per spec §4.2. Empty for a work the library had never
/// seen before — `reimport` returns no `Merged` outcomes for a plain import,
/// since there is nothing held to have merged into.
///
/// `dropped_hand_runs` is C1's field, added rather than reported through a
/// second format: `reimport` never lets a `merge_spoke` refusal fail the
/// whole import (`serve` must never fail to start over a stale alignment),
/// but the hand-corrected runs a dropped spoke held are a human decision, not
/// a tool's output, so — like `carried_hand_runs` and unlike
/// `dropped_credits` — the count is always shown here rather than only where
/// non-zero.
fn merge_summary(outcomes: &[Merged]) -> String {
    if outcomes.is_empty() {
        return String::new();
    }
    let added = outcomes
        .iter()
        .filter(|m| matches!(m, Merged::Added))
        .count();
    let replaced = outcomes
        .iter()
        .filter(|m| matches!(m, Merged::Replaced))
        .count();
    let carried: usize = outcomes
        .iter()
        .map(|m| match m {
            Merged::CarriedHandRuns(n) => *n,
            _ => 0,
        })
        .sum();
    let dropped: usize = outcomes
        .iter()
        .map(|m| match m {
            Merged::DroppedCredits(n) => *n,
            _ => 0,
        })
        .sum();
    let dropped_hand_runs: usize = outcomes
        .iter()
        .map(|m| match m {
            Merged::DroppedHandRuns(n) => *n,
            _ => 0,
        })
        .sum();
    format!(
        " (added={added} replaced={replaced} carried_hand_runs={carried} dropped_credits={dropped} dropped_hand_runs={dropped_hand_runs})"
    )
}

/// What `serve` says on stderr when an import dropped hand-corrected runs, or
/// `None` when it dropped none. `library import` prints `merge_summary` on
/// every run; a start prints no summary, and a person's corrections are the
/// one thing in it that nothing can make again.
pub(crate) fn dropped_hand_runs_warning(canonical: &Path, outcomes: &[Merged]) -> Option<String> {
    let dropped: usize = outcomes
        .iter()
        .map(|m| match m {
            Merged::DroppedHandRuns(n) => *n,
            _ => 0,
        })
        .sum();
    (dropped > 0).then(|| {
        format!(
            "taiyaku: {}: {dropped} hand-corrected run(s) in the library were not kept whole: \
             the document describes other archives or other spreads than they were made on",
            canonical.display()
        )
    })
}

/// `merge_summary`'s own fixed-field discipline, for what `import_canonical`'s
/// call to `taiyaku_library::migrate::work` read back from a work's up to
/// four sibling documents on its first import. A document with no sibling file
/// beside the sidecar at all is omitted entirely — the same way
/// `merge_summary` prints nothing for a plain import with nothing to report —
/// so a library that has never used the sibling-file convention stays silent
/// rather than printing four `=absent` fields on every import forever.
///
/// The token behind a document that *was* migrated is `migrated`, plus a
/// count where one means something (`notes`'s note count, `truth`'s pages and
/// boxes). `kept` means the database already held state for that document and
/// the file was left unread, never overwritten (the one-way-migration rule).
/// `unread` means the same file was left unread **and the database holds
/// nothing for it either** — the state to look at twice, since neither side
/// has that document: either it was read once and its state has since been
/// cleared, or it appeared after the first import and nothing here has ever
/// read it. `malformed` means the file existed but could not be read, parsed
/// or applied; the reason is not embedded here, since a fixed-field line is
/// no place for a sentence with spaces in it — see
/// `malformed_sibling_warnings`, which gives the reason in full.
pub(crate) fn migration_summary(report: &taiyaku_library::migrate::SiblingMigration) -> String {
    use taiyaku_library::migrate::{LibraryOutcome, NotesOutcome, ProgressOutcome, TruthOutcome};

    if report.is_empty() {
        return String::new();
    }

    let mut fields = Vec::new();
    if let Some(outcome) = &report.progress {
        fields.push(format!(
            "progress={}",
            match outcome {
                ProgressOutcome::Applied => "migrated".to_string(),
                ProgressOutcome::AlreadyPresent => "kept".to_string(),
                ProgressOutcome::Unread => "unread".to_string(),
                ProgressOutcome::Malformed(_) => "malformed".to_string(),
            }
        ));
    }
    if let Some(outcome) = &report.notes {
        fields.push(format!(
            "notes={}",
            match outcome {
                NotesOutcome::Applied { count } => format!("migrated:{count}"),
                NotesOutcome::AlreadyPresent => "kept".to_string(),
                NotesOutcome::Unread => "unread".to_string(),
                NotesOutcome::Malformed(_) => "malformed".to_string(),
            }
        ));
    }
    if let Some(outcome) = &report.truth {
        fields.push(format!(
            "truth={}",
            match outcome {
                TruthOutcome::Applied { pages, boxes } => format!("migrated:{pages}p/{boxes}b"),
                TruthOutcome::AlreadyPresent => "kept".to_string(),
                TruthOutcome::Unread => "unread".to_string(),
                TruthOutcome::Malformed(_) => "malformed".to_string(),
            }
        ));
    }
    if let Some(outcome) = &report.library {
        fields.push(format!(
            "library={}",
            match outcome {
                LibraryOutcome::Applied => "migrated".to_string(),
                LibraryOutcome::AlreadyPresent => "kept".to_string(),
                LibraryOutcome::Unread => "unread".to_string(),
                LibraryOutcome::Malformed(_) => "malformed".to_string(),
            }
        ));
    }
    format!(" (siblings: {})", fields.join(" "))
}

/// The sentence behind every `=malformed` token `migration_summary` prints —
/// one per document that could not be read, in the order `migrate::work`
/// considers them, and empty when nothing was malformed. Its caller writes
/// them to stderr in `resolve_db_path`'s own `"taiyaku: ..."` form, since a bad
/// sibling file is real information for whoever runs this and a fixed-field
/// stdout line is not where a message with a colon and a byte offset in it
/// belongs. Never fails: this is purely reporting a decision
/// `taiyaku_library::migrate::work` already made, to skip that one document
/// rather than fail the whole import over it.
///
/// **Returns the lines rather than printing them**, so a test can assert them.
/// That matters most for a malformed `taiyaku.truth.json`, which is left on
/// disk *so that* fixing it and importing again works: this line is how a
/// reader learns there is something to fix. `migration_summary` above has
/// this shape for the same reason.
pub(crate) fn malformed_sibling_warnings(
    canonical: &Path,
    report: &taiyaku_library::migrate::SiblingMigration,
) -> Vec<String> {
    use taiyaku_library::migrate::{LibraryOutcome, NotesOutcome, ProgressOutcome, TruthOutcome};

    let path = canonical.display();
    let mut lines = Vec::new();
    if let Some(ProgressOutcome::Malformed(msg)) = &report.progress {
        lines.push(format!("taiyaku: {path}: progress not migrated: {msg}"));
    }
    if let Some(NotesOutcome::Malformed(msg)) = &report.notes {
        lines.push(format!("taiyaku: {path}: notes not migrated: {msg}"));
    }
    if let Some(TruthOutcome::Malformed(msg)) = &report.truth {
        lines.push(format!("taiyaku: {path}: truth not migrated: {msg}"));
    }
    if let Some(LibraryOutcome::Malformed(msg)) = &report.library {
        lines.push(format!(
            "taiyaku: {path}: library metadata not migrated: {msg}"
        ));
    }
    lines
}

/// Where a sidecar path becomes a database identity — see this module's own
/// doc comment for the hazard this exists to close.
///
/// # Errors
///
/// Returns an error, naming `path` exactly as typed, if it cannot be
/// canonicalised: `std::fs::canonicalize` needs the file (and every parent
/// directory named in a symlink) to exist, so a typo is reported here rather
/// than surfacing later as a stranger error out of SQLite or
/// `Sidecar::from_json`.
pub(crate) fn canonical_sidecar_path(path: &Path) -> Result<PathBuf, String> {
    path.canonicalize()
        .map_err(|e| format!("{}: {e}", path.display()))
}

/// Import one sidecar whose path is **already canonical** — see
/// `canonical_sidecar_path`, the one function both `import` above and `serve`
/// (`main.rs`) call before this, so a work bridged by one command and
/// reconciled by the other agree on what string names it.
///
/// # Errors
///
/// Returns an error if `path` cannot be read or parsed as a sidecar, or if
/// `taiyaku_library::import::reimport` fails. A malformed *sibling* document
/// (`.progress.json`, `.notes.json`, `.truth.json`, `.library.json`) never
/// reaches this `Err` — see `taiyaku_library::migrate::work`'s own doc
/// comment — it is folded into the returned `SiblingMigration` instead.
pub(crate) fn import_canonical(
    library: &Library,
    canonical: &Path,
) -> Result<(i64, Vec<Merged>, taiyaku_library::migrate::SiblingMigration), String> {
    let text =
        std::fs::read_to_string(canonical).map_err(|e| format!("{}: {e}", canonical.display()))?;
    let doc = Sidecar::from_json(&text)?;
    let conn = library.conn();
    let (work_id, outcomes) = taiyaku_library::import::reimport(&conn, &doc, canonical)?;
    // The importing account, by the same rule `resolve_export_user`
    // documents: the sidecar's own notes and progress belong to whoever is
    // running the import on the host.
    let user_id = resolve_export_user(&conn, None)?;
    let migration = taiyaku_library::migrate::work(&conn, work_id, user_id, canonical)?;
    Ok((work_id, outcomes, migration))
}

/// `--db PATH`, or `$XDG_DATA_HOME/taiyaku/library.db`, or
/// `$HOME/.local/share/taiyaku/library.db` — pure in its inputs, the same
/// discipline `taiyaku-serve`'s `cache_root::cache_root` uses and for the
/// same reason: every branch is then testable without `std::env::set_var`,
/// which is `unsafe` in edition 2024 and racy under nextest's threads
/// besides. `resolve_db_path`, below, is the caller that reads the real
/// environment and reports what this decided.
///
/// # Errors
///
/// Returns an error if `flag` is absent and neither `xdg` nor `home`
/// answers. There is no relative fallback the way `cache_root` has one: a
/// database that silently follows the working directory is how two runs
/// from two directories come to believe they hold different libraries,
/// which is a worse failure for a store of notes than a slow cache falling
/// back to `.taiyaku-cache`.
fn db_path(
    flag: Option<&str>,
    xdg: Option<&std::ffi::OsStr>,
    home: Option<&std::ffi::OsStr>,
) -> Result<PathBuf, String> {
    if let Some(dir) = flag.filter(|d| !d.is_empty()) {
        return Ok(PathBuf::from(dir));
    }
    if let Some(xdg) = from_variable(xdg) {
        return Ok(xdg.join("taiyaku").join("library.db"));
    }
    if let Some(home) = from_variable(home) {
        return Ok(home.join(".local/share/taiyaku/library.db"));
    }
    Err(
        "neither --db, XDG_DATA_HOME nor HOME says where the library lives; pass --db PATH"
            .to_string(),
    )
}

/// An environment variable that may be used, or `None` for one that is unset
/// or relative — the same rule `taiyaku-serve`'s `cache_root::from_variable`
/// applies to `XDG_CACHE_HOME`/`HOME`, and for the same reason: the XDG base
/// directory specification says a relative value in one of these variables
/// should be treated as invalid and ignored, and a `--db` resolved from one
/// would silently follow the working directory.
fn from_variable(value: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    let path = Path::new(value?);
    path.is_absolute().then(|| path.to_path_buf())
}

/// `db_path`, reading the real environment and reporting what it decided —
/// **every time**, unlike `cache_root`'s warn-only-on-fallback: a cache
/// regenerates and losing track of it costs milliseconds; this database
/// holds a reader's notes and positions, and the whole point of putting it
/// under `XDG_DATA_HOME` — deliberately *data*, not `XDG_CACHE_HOME` — is
/// that a person can find it again, which is worth saying on every run
/// rather than only the run that would have surprised them.
///
/// Also creates the resolved path's parent directory, the same reason
/// `cache_root::create` does: `rusqlite::Connection::open` cannot create a
/// missing directory, and `~/.local/share/taiyaku/` does not exist on a
/// fresh install.
///
/// # Errors
///
/// Returns an error if `flag` is absent and neither `$XDG_DATA_HOME` nor
/// `$HOME` is set (see `db_path`), or if the resolved path's parent
/// directory cannot be created.
pub(crate) fn resolve_db_path(flag: Option<&str>) -> Result<PathBuf, String> {
    let xdg = std::env::var_os("XDG_DATA_HOME");
    let home = std::env::var_os("HOME");
    let path = db_path(flag, xdg.as_deref(), home.as_deref())?;
    eprintln!("taiyaku: library database at {}", path.display());
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("{}: {e}", parent.display()))?;
    }
    Ok(path)
}

#[cfg(test)]
mod tests;
