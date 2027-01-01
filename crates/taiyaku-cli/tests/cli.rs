//! What `main` itself does, which no unit test can reach.
//!
//! Everything below `run` is tested in place. `main` first hands
//! `__pdf-helper` to the PDF reader process a server starts, which the
//! helper tests here run as the server does; the rest is the lines around
//! `run` — take the arguments, call it, print the message, set the exit
//! code — each a contract something outside this repository depends on:
//! `scripts/margin-survey.sh` and the collectors beside it read stdout and
//! branch on the status. A `main` that did nothing at all would leave every
//! other test in the crate green.

use std::path::Path;
use std::process::Command;
#[cfg(feature = "pdf-hayro")]
use taiyaku_read::test_support::{Drawn, drawn_on_main, pdf_fixture, sha256_hex};
use taiyaku_read::test_support::{TempDir, cbz_pages};

/// The binary this crate builds, resolved by Cargo rather than by guessing at
/// a path under `target/`, which differs by profile and by platform.
fn taiyaku() -> Command {
    Command::new(env!("CARGO_BIN_EXE_taiyaku"))
}

/// Runs the binary with `args` and returns its combined stdout and stderr, for
/// a test that cares what a command printed rather than only whether it
/// succeeded. `library import`'s "imported" line and `serve --help`'s usage
/// both go to different streams (stdout for the former, stderr for some of
/// `serve`'s own diagnostics) depending on which code path answers, so the
/// two are combined rather than making every caller guess which one to read.
fn taiyaku_output(args: &[&str]) -> String {
    let run = taiyaku().args(args).output().expect("the binary runs");
    format!(
        "{}{}",
        String::from_utf8_lossy(&run.stdout),
        String::from_utf8_lossy(&run.stderr)
    )
}

/// Runs the binary with `args`, which must succeed, and returns its stdout
/// alone. A failing exit panics with what the command printed to both
/// streams.
fn taiyaku_stdout(args: &[&str]) -> String {
    let run = taiyaku().args(args).output().expect("the binary runs");
    let stdout = String::from_utf8_lossy(&run.stdout).into_owned();
    assert!(
        run.status.success(),
        "`taiyaku {}` failed: {stdout}{}",
        args.join(" "),
        String::from_utf8_lossy(&run.stderr)
    );
    stdout
}

/// The arguments of the `taiyaku` command `message` names between backticks.
fn named_command(message: &str) -> Vec<String> {
    let command = message
        .split('`')
        .skip(1)
        .step_by(2)
        .find(|quoted| quoted.starts_with("taiyaku "))
        .unwrap_or_else(|| panic!("no `taiyaku …` command is named in: {message}"));
    command
        .split_whitespace()
        .skip(1)
        .map(str::to_string)
        .collect()
}

/// A fixture sidecar, `taiyaku.json` in `dir`: one hub edition of one member.
/// `content_key` hashes the member's *declared* `sha256`, not its actual bytes,
/// so no archive needs to exist on disk.
fn fixture(dir: &Path) -> String {
    let path = dir.join("taiyaku.json");
    std::fs::write(
        &path,
        r#"{"taiyaku":1,"work":{"title":"Fixture","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"ab12","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the fixture");
    path.to_str().expect("a utf-8 temp path").to_string()
}

/// A `--db` path, `library.db` in `dir`.
fn db_path(dir: &Path) -> String {
    let path = dir.join("library.db");
    path.to_str().expect("a utf-8 temp path").to_string()
}

/// A refusal exits non-zero and says why, prefixed so a message from this tool
/// is distinguishable from one from the shell.
#[test]
fn a_refused_command_exits_one_and_names_the_tool() {
    let run = taiyaku()
        .arg("no-such-command")
        .output()
        .expect("the binary runs");

    assert_eq!(run.status.code(), Some(1), "a refusal is a failing exit");
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert!(
        stderr.starts_with("taiyaku: "),
        "the message names the tool: {stderr}"
    );
    assert!(
        stderr.contains("no-such-command"),
        "and names what it refused: {stderr}"
    );
    assert!(
        run.stdout.is_empty(),
        "a refusal writes nothing to the output stream"
    );
}

/// No arguments is the usage, and the usage is a success: someone asking what
/// this is has not made a mistake.
#[test]
fn no_arguments_prints_the_usage_to_stdout_and_succeeds() {
    let run = taiyaku().output().expect("the binary runs");

    assert_eq!(run.status.code(), Some(0));
    let stdout = String::from_utf8_lossy(&run.stdout);
    assert!(
        stdout.starts_with("taiyaku "),
        "the version leads the usage: {stdout}"
    );
    assert!(
        stdout.contains("usage: taiyaku align"),
        "and the commands follow it: {stdout}"
    );
}

/// The binary allocates through jemalloc, whose background threads give memory
/// freed after a burst back to the system on a timer, where glibc's malloc
/// keeps it (O349). `stats_print` makes jemalloc print its statistics on
/// stderr as the process exits, so the header is there only when jemalloc is
/// the allocator the binary runs on. On Linux, the options among them also say
/// that it was built with background threads on (jemalloc's configure disables
/// background threads on Mach-O): an idle Linux server may make no allocator
/// call that would purge in their place.
#[test]
fn the_binary_allocates_through_jemalloc_with_background_threads() {
    let run = taiyaku()
        .env("_RJEM_MALLOC_CONF", "stats_print:true")
        .output()
        .expect("the binary runs");

    assert_eq!(run.status.code(), Some(0));
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert!(
        !stderr.contains("<jemalloc>:"),
        "jemalloc boots without warnings: {stderr}"
    );
    assert!(
        stderr
            .lines()
            .any(|line| line == "___ Begin jemalloc statistics ___"),
        "jemalloc prints its statistics: {stderr}"
    );
    #[cfg(target_os = "linux")]
    {
        let background_thread = stderr
            .lines()
            .map(str::trim)
            .find(|line| line.starts_with("opt.background_thread:"));
        assert_eq!(
            background_thread,
            Some("opt.background_thread: true (background_thread: true)"),
            "background threads are on: {stderr}"
        );
    }
}

/// `--cache` with nothing after it is a refusal rather than a silent fall
/// back to the default. The same contract every other value-taking flag in
/// this binary holds, and the reason `option_value` returns a `Result`.
///
/// Only refusal paths are exercised from here: a `serve` that parsed its
/// arguments successfully would bind a port and block forever.
#[test]
fn serve_refuses_cache_with_no_directory_after_it() {
    let run = taiyaku()
        .args(["serve", "some.json", "--cache"])
        .output()
        .expect("the binary runs");

    assert_eq!(run.status.code(), Some(1), "a refusal is a failing exit");
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert!(
        stderr.starts_with("taiyaku: "),
        "the message names the tool: {stderr}"
    );
    assert!(
        stderr.contains("--cache needs a directory"),
        "and says what was missing: {stderr}"
    );
    assert!(
        run.stdout.is_empty(),
        "a refusal writes nothing to the output stream"
    );
}

/// Adding a flag to `serve`'s accepted list must not accept everything.
/// `reject_unknown_flags` is the guard, and a list edited by hand is exactly
/// where it could be widened by accident.
#[test]
fn serve_still_refuses_an_unknown_flag_and_lists_cache_among_the_real_ones() {
    let run = taiyaku()
        .args(["serve", "some.json", "--cash", "/tmp/x"])
        .output()
        .expect("the binary runs");

    assert_eq!(run.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert!(
        stderr.contains("--cash"),
        "the refusal names what it refused: {stderr}"
    );
    assert!(
        stderr.contains("--cache"),
        "and the alphabet it listed includes the real flag: {stderr}"
    );
}

/// The usage names the flag. A flag that works but is not advertised is one
/// nobody finds, and this line is the only place `serve`'s options are
/// listed.
#[test]
fn the_usage_advertises_serve_cache() {
    let run = taiyaku().output().expect("the binary runs");

    let stdout = String::from_utf8_lossy(&run.stdout);
    let serve_line = stdout
        .lines()
        .find(|l| l.contains("taiyaku serve"))
        .expect("the usage lists serve");
    assert!(
        serve_line.contains("[--cache DIR]"),
        "serve's usage line advertises the flag: {serve_line}"
    );
}

#[test]
fn the_usage_advertises_serve_cache_max() {
    let run = taiyaku().output().expect("the binary runs");

    let stdout = String::from_utf8_lossy(&run.stdout);
    let serve_line = stdout
        .lines()
        .find(|l| l.contains("taiyaku serve"))
        .expect("the usage lists serve");
    assert!(
        serve_line.contains("[--cache-max SIZE]"),
        "serve's usage line advertises the flag: {serve_line}"
    );
}

#[test]
fn the_usage_advertises_serve_pdf_memory() {
    let run = taiyaku().output().expect("the binary runs");

    let stdout = String::from_utf8_lossy(&run.stdout);
    let serve_line = stdout
        .lines()
        .find(|l| l.contains("taiyaku serve"))
        .expect("the usage lists serve");
    assert!(
        serve_line.contains("[--pdf-memory SIZE]"),
        "serve's usage line advertises the flag: {serve_line}"
    );
}

/// A PDF budget that is not one refuses every command, before it reads a
/// file, naming the variable: a scan does not run under a budget nobody set.
#[test]
fn a_command_refuses_a_pdf_budget_that_is_not_one() {
    let run = taiyaku()
        .args(["library", "scan"])
        .env("TAIYAKU_PDF_MEMORY", "0")
        .output()
        .expect("the binary runs");

    assert!(!run.status.success());
    assert_eq!(
        String::from_utf8_lossy(&run.stderr),
        "taiyaku: TAIYAKU_PDF_MEMORY `0` is not a budget: give a size above 0\n"
    );
}

/// Page `index`, from 0, of the PDF at `pdf`, drawn by this binary run as
/// the helper a server starts, with `drawing_allowance` bytes to draw in.
#[cfg(feature = "pdf-hayro")]
fn drawn_by_the_binary(
    pdf: &Path,
    index: usize,
    drawing_allowance: u64,
) -> Result<Vec<u8>, String> {
    taiyaku_read::test_support::draw_pdf_page_with(
        Path::new(env!("CARGO_BIN_EXE_taiyaku")),
        &["__pdf-helper"],
        pdf,
        index,
        drawing_allowance,
    )
}

/// The binary run as a PDF helper draws a page to the JPEG main drew, under
/// the limits and the allocator it ships with.
#[cfg(feature = "pdf-hayro")]
#[test]
fn the_binary_draws_a_pdf_page_as_main_did() {
    let fixture = pdf_fixture("colours.pdf");
    let main = drawn_on_main()
        .into_iter()
        .find(|(file, page, _)| file == "colours.pdf" && *page == 1)
        .map(|(.., drawn)| drawn);
    let shipped_allowance = 1024 * 1024 * 1024;
    let jpeg = drawn_by_the_binary(&fixture.path, 0, shipped_allowance).unwrap();
    assert_eq!(Some(Drawn::Jpeg(sha256_hex(&jpeg))), main);
}

/// A page that needs more than its helper may take stops that helper, and
/// the reader is told memory was why: the limit holds jemalloc, the
/// binary's allocator, as it holds the system's. Page 2 of `heavy.pdf`
/// takes several times 64 MiB to draw.
#[cfg(feature = "pdf-hayro")]
#[test]
fn the_binary_holds_a_page_to_its_memory_limit() {
    let fixture = pdf_fixture("heavy.pdf");
    assert_eq!(
        drawn_by_the_binary(&fixture.path, 1, 64 * 1024 * 1024).map(|jpeg| jpeg.len()),
        Err(format!(
            "{}: page 2 needed more memory than taiyaku allows a page, so taiyaku stopped it",
            fixture.path.display()
        ))
    );
}

/// The budget of open PDFs is the server's to read: a helper starts and says
/// its hello whatever `TAIYAKU_PDF_MEMORY` holds, as a server given
/// `--pdf-memory` never reads the variable its helpers inherit.
#[cfg(feature = "pdf-hayro")]
#[test]
fn the_helper_starts_whatever_the_pdf_budget_says() {
    let run = taiyaku()
        .arg("__pdf-helper")
        .env("TAIYAKU_PDF_MEMORY", "0")
        .stdin(std::process::Stdio::null())
        .output()
        .expect("the binary runs");

    let stderr = String::from_utf8_lossy(&run.stderr);
    assert!(run.status.success(), "{:?}: {stderr}", run.status);
    assert_eq!(
        String::from_utf8_lossy(&run.stdout),
        format!(
            "taiyaku-pdf-helper {} {}\n",
            env!("CARGO_PKG_VERSION"),
            taiyaku_read::reader_signature("pdf").expect("a PDF signature")
        ),
        "{stderr}"
    );
}

/// The helper's subcommand is for the server alone: the usage, for no
/// arguments or for `--help`, never names it.
#[test]
fn the_usage_never_names_the_helper() {
    for args in [&[][..], &["--help"]] {
        let printed = taiyaku_output(args);
        assert!(printed.contains("usage: taiyaku"), "{args:?}: {printed}");
        assert!(!printed.contains("__pdf-helper"), "{args:?}: {printed}");
    }
}

/// A build without the PDF backend has no helper: run as one, it refuses on
/// stderr and exits 1.
#[cfg(not(feature = "pdf-hayro"))]
#[test]
fn a_build_without_pdf_runs_no_helper() {
    let run = taiyaku()
        .arg("__pdf-helper")
        .output()
        .expect("the binary runs");

    assert_eq!(run.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&run.stderr),
        "taiyaku: this build of taiyaku reads no PDF (it was built without the pdf-hayro feature)\n"
    );
    assert!(run.stdout.is_empty());
}

#[test]
fn the_usage_advertises_serve_dirs() {
    let run = taiyaku().output().expect("the binary runs");

    let stdout = String::from_utf8_lossy(&run.stdout);
    let serve_line = stdout
        .lines()
        .find(|l| l.contains("taiyaku serve"))
        .expect("the usage lists serve");
    assert!(
        serve_line.contains("[--dirs DIR]..."),
        "serve's usage line advertises the flag: {serve_line}"
    );
}

/// The usage lists `library scan` and `library rules`, so a person running
/// bare `taiyaku` can discover them.
#[test]
fn the_usage_lists_library_scan_and_rules() {
    let run = taiyaku().output().expect("the binary runs");

    let stdout = String::from_utf8_lossy(&run.stdout);
    assert!(
        stdout.lines().any(|l| l.contains("taiyaku library scan")),
        "the usage lists library scan: {stdout}"
    );
    assert!(
        stdout.lines().any(|l| l.contains("taiyaku library rules")),
        "the usage lists library rules: {stdout}"
    );
    assert!(
        stdout
            .lines()
            .any(|l| l.contains("taiyaku library libraries")),
        "the usage lists library libraries: {stdout}"
    );
    assert!(
        stdout
            .lines()
            .any(|l| l.contains("taiyaku library derive [--db PATH]")),
        "the usage lists library derive: {stdout}"
    );
    let scan_line = stdout
        .lines()
        .find(|l| l.contains("taiyaku library scan"))
        .expect("the usage lists library scan");
    assert!(
        scan_line.contains("[--library NAME | --root PATH]"),
        "library scan's usage line advertises the flag: {scan_line}"
    );
    assert!(
        stdout
            .lines()
            .any(|l| l.contains("taiyaku library user grant-library|revoke-library")),
        "the usage lists the two grants: {stdout}"
    );
    assert!(
        stdout
            .lines()
            .any(|l| l.contains("taiyaku library user every-library <user>")),
        "the usage lists the command that lifts a limit: {stdout}"
    );
}

/// The directory `name` under `tree`, one file in it, added to the library at
/// `db` with `scan --add --no-derive`, under `--library` where one is given.
/// Returns its canonical path and what the command printed to stdout.
fn add_dir(tree: &Path, db: &str, name: &str, library: Option<&str>) -> (String, String) {
    let dir = tree.join(name);
    std::fs::create_dir_all(&dir).expect("mkdir");
    std::fs::write(dir.join("placeholder.txt"), b"x").expect("a file, so the root is not empty");
    let mut args = vec!["library", "scan", "--add", dir.to_str().unwrap()];
    if let Some(library) = library {
        args.extend(["--library", library]);
    }
    args.extend(["--no-derive", "--db", db]);
    let printed = taiyaku_stdout(&args);
    let canonical = dir
        .canonicalize()
        .expect("canonical")
        .to_str()
        .expect("a utf-8 temp path")
        .to_string();
    (canonical, printed)
}

/// The directories `Comics`, `Volumes` and `Chapters` under `tree`, one file in
/// each, added to the library at `db` in that order. `Comics` is a library of
/// its own and the other two are the library `Manga`. Returns their canonical
/// paths in the same order.
fn comics_and_a_two_dir_manga(tree: &Path, db: &str) -> [String; 3] {
    let dirs = [
        ("Comics", None),
        ("Volumes", Some("Manga")),
        ("Chapters", Some("Manga")),
    ];
    dirs.map(|(name, library)| add_dir(tree, db, name, library).0)
}

/// `scan --add PATH --library NAME` walks `NAME`'s directories, the new one among
/// them, and no directory of another library.
#[test]
fn library_scan_add_with_a_library_walks_only_that_library() {
    let tree = TempDir::new("cli-scan-add-library");
    let db_dir = TempDir::new("cli-scan-add-library-db");
    let db = db_path(&db_dir);
    let (comics, _) = add_dir(&tree, &db, "Comics", None);
    let (volumes, _) = add_dir(&tree, &db, "Volumes", Some("Manga"));

    let (chapters, printed) = add_dir(&tree, &db, "Chapters", Some("Manga"));

    let reported = |dir: &str| printed.contains(&format!("root {dir} "));
    assert_eq!(
        [reported(&comics), reported(&volumes), reported(&chapters)],
        [false, true, true],
        "{printed}"
    );
}

/// `scan --add` says first which library the directory is now in, by the name
/// the store holds: the directory's own name, its whole path where a library
/// already has that name, and the library's name where `--library` was typed
/// with spaces around it. A directory added without `--library` made its
/// library, and the line says so.
#[test]
fn library_scan_add_says_which_library_the_dir_is_filed_under() {
    let tree = TempDir::new("cli-scan-add-filed");
    let db_dir = TempDir::new("cli-scan-add-filed-db");
    let db = db_path(&db_dir);

    let (_, own) = add_dir(&tree, &db, "one/Manga", None);
    let (second, by_path) = add_dir(&tree, &db, "two/Manga", None);
    let (_, joined) = add_dir(&tree, &db, "shelf", Some(" Manga "));

    let first_line = |printed: &str| printed.lines().next().unwrap_or_default().to_string();
    assert_eq!(
        [first_line(&own), first_line(&by_path), first_line(&joined)],
        [
            "created the library `Manga` for this directory".to_string(),
            format!("created the library `{second}` for this directory"),
            "filed under the library `Manga`".to_string(),
        ]
    );
}

/// `scan --add PATH --library NAME` over a directory another library holds
/// links it and says so first, naming each library that held it, and the
/// library when it made it.
#[test]
fn library_scan_add_over_another_librarys_dir_says_it_linked_it() {
    let tree = TempDir::new("cli-scan-add-linked");
    let db_dir = TempDir::new("cli-scan-add-linked-db");
    let db = db_path(&db_dir);
    let (volumes, _) = add_dir(&tree, &db, "Volumes", Some("Manga"));
    add_dir(&tree, &db, "shelf", Some("Kids"));

    let (_, into_kids) = add_dir(&tree, &db, "Volumes", Some("Kids"));
    let (_, into_new) = add_dir(&tree, &db, "Volumes", Some("New"));

    let first_line = |printed: &str| printed.lines().next().unwrap_or_default().to_string();
    assert_eq!(
        [first_line(&into_kids), first_line(&into_new)],
        [
            format!("linked `{volumes}` into `Kids`; `Manga` holds it too, and its settings stay"),
            format!(
                "created the library `New` and linked `{volumes}` into it; `Manga` and `Kids` \
                 hold it too, and its settings stay"
            ),
        ]
    );
}

/// `scan --add PATH --library NAME` says whether it made the library: the
/// first directory added under a name no library answers to creates it, and the
/// next joins it.
#[test]
fn library_scan_add_with_a_library_says_whether_it_made_the_library() {
    let tree = TempDir::new("cli-scan-add-created");
    let db_dir = TempDir::new("cli-scan-add-created-db");
    let db = db_path(&db_dir);

    let (_, first) = add_dir(&tree, &db, "Volumes", Some("New"));
    let (_, second) = add_dir(&tree, &db, "Chapters", Some("New"));

    let first_line = |printed: &str| printed.lines().next().unwrap_or_default().to_string();
    assert_eq!(
        [first_line(&first), first_line(&second)],
        [
            "created the library `New` for this directory",
            "filed under the library `New`",
        ]
    );
}

/// What `library scan` and `library derive` say on stderr while another
/// derive holds the lease.
const WAITING_FOR_THE_LEASE: &str = "taiyaku: waiting for another derive of this library \
                                     (the server's scan, or another `library scan` or \
                                     `library derive`) to finish";

/// `taiyaku <args>` spawned, its stderr read until it says
/// [`WAITING_FOR_THE_LEASE`] or 10 s pass without a line: the running child
/// and every line it said, the waiting line last where it said it.
fn spawned_until_waiting(args: &[&str]) -> (std::process::Child, Vec<String>) {
    use std::io::BufRead;

    let mut child = taiyaku()
        .args(args)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("the binary runs");
    let stderr = child.stderr.take().expect("the child's stderr");
    let (lines, read) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in std::io::BufReader::new(stderr)
            .lines()
            .map_while(Result::ok)
        {
            // Drained to the end once nobody listens: a closed pipe would fail
            // the child's next line to stderr.
            let _ = lines.send(line);
        }
    });
    let mut said = Vec::new();
    while let Ok(line) = read.recv_timeout(std::time::Duration::from_secs(10)) {
        let done = line == WAITING_FOR_THE_LEASE;
        said.push(line);
        if done {
            break;
        }
    }
    (child, said)
}

/// O51: `library scan` derives only once no other derive holds the store's
/// derive lease, and says that it waits.
#[test]
fn library_scan_waits_for_another_derive_and_says_so() {
    let tree = TempDir::new("cli-scan-waits-for-the-lease");
    let db_dir = TempDir::new("cli-scan-waits-for-the-lease-db");
    let db = db_path(&db_dir);
    add_dir(&tree, &db, "Comics", None);
    let elsewhere =
        taiyaku_library::Library::open(Path::new(&db)).expect("another process's connection");
    let held = elsewhere
        .derive_lease(taiyaku_library::lease::Wait::No)
        .expect("takes the lease")
        .expect("the lease is free");

    let (mut scan, said) = spawned_until_waiting(&["library", "scan", "--db", &db]);
    let said_it = said
        .last()
        .is_some_and(|line| line == WAITING_FOR_THE_LEASE);
    std::thread::sleep(std::time::Duration::from_millis(500));
    let still_running = scan.try_wait().expect("asks after the scan").is_none();

    drop(held);
    let ended = scan.wait().expect("the scan ends");
    assert_eq!(
        (said_it, still_running, ended.success()),
        (true, true, true),
        "says it waits, still waits 500 ms on, succeeds once the lease is free: {said:?}"
    );
}

/// O51: `library derive` takes the lease as `library scan` does, and says
/// that it waits in the same words.
#[test]
fn library_derive_waits_for_another_derive_and_says_so() {
    let tree = TempDir::new("cli-derive-waits-for-the-lease");
    let db_dir = TempDir::new("cli-derive-waits-for-the-lease-db");
    let db = db_path(&db_dir);
    add_dir(&tree, &db, "Comics", None);
    let elsewhere =
        taiyaku_library::Library::open(Path::new(&db)).expect("another process's connection");
    let held = elsewhere
        .derive_lease(taiyaku_library::lease::Wait::No)
        .expect("takes the lease")
        .expect("the lease is free");

    let (mut derive, said) = spawned_until_waiting(&["library", "derive", "--db", &db]);
    let said_it = said
        .last()
        .is_some_and(|line| line == WAITING_FOR_THE_LEASE);
    std::thread::sleep(std::time::Duration::from_millis(500));
    let still_running = derive.try_wait().expect("asks after the derive").is_none();

    drop(held);
    let ended = derive.wait().expect("the derive ends");
    assert_eq!(
        (said_it, still_running, ended.success()),
        (true, true, true),
        "says it waits, still waits 500 ms on, succeeds once the lease is free: {said:?}"
    );
}

/// `library derive` prints the line `library scan` prints for its derive,
/// and nothing else.
#[test]
fn library_derive_prints_the_derive_line() {
    let tree = TempDir::new("cli-derive-prints");
    let db_dir = TempDir::new("cli-derive-prints-db");
    let db = db_path(&db_dir);
    let volume = tree.join("Series").join("Series - v01");
    std::fs::create_dir_all(&volume).expect("mkdir");
    std::fs::write(volume.join("000.jpg"), b"page").expect("write");
    taiyaku_stdout(&[
        "library",
        "scan",
        "--add",
        tree.to_str().expect("a utf-8 temp path"),
        "--no-derive",
        "--db",
        &db,
    ]);

    let printed = taiyaku_stdout(&["library", "derive", "--db", &db]);

    assert_eq!(
        printed.lines().collect::<Vec<_>>(),
        ["derived 1 series, 1 works, 1 editions, 1 members; 0 proposal(s) raised"],
        "{printed}"
    );
}

/// Spec row 16 through `main`: `library scan` counts a PDF with the helper
/// the binary itself runs as, and derives it a member of its pages, in a build
/// that reads PDFs. A build without a PDF backend counts it refused by its
/// format.
#[test]
fn library_scan_counts_a_pdf_through_the_shipped_helper() {
    let tree = TempDir::new("cli-scan-pdf");
    let db_dir = TempDir::new("cli-scan-pdf-db");
    let db = db_path(&db_dir);
    let series = tree.join("Series");
    std::fs::create_dir_all(&series).expect("mkdir");
    let fixture = taiyaku_read::test_support::pdf_fixture("colours.pdf");
    std::fs::copy(&fixture.path, series.join("Series v01.pdf")).expect("copies the fixture");

    let printed = taiyaku_stdout(&[
        "library",
        "scan",
        "--add",
        tree.to_str().expect("a utf-8 temp path"),
        "--db",
        &db,
    ]);

    if taiyaku_read::Format::Pdf.is_readable() {
        let conn = rusqlite::Connection::open(&db).expect("open the same database taiyaku wrote");
        let pages: Vec<i64> = conn
            .prepare("SELECT pages FROM member")
            .expect("prepares")
            .query_map([], |r| r.get(0))
            .expect("reads members")
            .collect::<Result<_, _>>()
            .expect("each member's pages");
        assert_eq!(pages, [5], "{printed}");
    } else {
        assert_eq!(
            taiyaku_read::reader_signature("pdf"),
            None,
            "a build admits PDFs exactly where it reads them"
        );
        let derived = printed
            .lines()
            .find(|line| line.starts_with("derived "))
            .unwrap_or_else(|| panic!("no derive line: {printed}"));
        assert!(derived.contains(", 1 unreadable (1 pdf)"), "{derived}");
    }
}

/// O51: a lock file `library scan` cannot write would hold no lease, so the
/// scan exits 1 before it derives, naming the file and the fix.
#[test]
fn library_scan_refuses_a_lock_file_it_cannot_write() {
    use std::os::unix::fs::PermissionsExt;

    let tree = TempDir::new("cli-scan-read-only-lock");
    let db_dir = TempDir::new("cli-scan-read-only-lock-db");
    let db = db_path(&db_dir);
    add_dir(&tree, &db, "Comics", None);
    taiyaku_stdout(&["library", "scan", "--db", &db]);
    let lock = format!("{db}.derive-lock");
    std::fs::set_permissions(&lock, std::fs::Permissions::from_mode(0o444)).expect("chmod");
    if std::fs::OpenOptions::new().write(true).open(&lock).is_ok() {
        return;
    }

    let run = taiyaku()
        .args(["library", "scan", "--db", &db])
        .output()
        .expect("the binary runs");

    let stderr = String::from_utf8_lossy(&run.stderr);
    let refusal = format!(
        "taiyaku: deriving: the derive lock file {lock} cannot be written by this process, so \
         no derive can take its turn: chown it to the user taiyaku runs as, or make it \
         writable (chmod u+w)"
    );
    assert_eq!(
        (
            run.status.code(),
            stderr.lines().any(|line| line == refusal)
        ),
        (Some(1), true),
        "{stderr}"
    );
}

/// `scan --library` derives once its directories are walked, and derives the
/// whole store: a directory of another library, walked before with
/// `--no-derive`, gains its work.
#[test]
fn library_scan_with_a_library_derives_the_whole_store() {
    let tree = TempDir::new("cli-scan-library-derives");
    let db_dir = TempDir::new("cli-scan-library-derives-db");
    let db = db_path(&db_dir);
    let mut dirs = Vec::new();
    for (name, series, library) in [
        ("Comics", "Saga", None),
        ("Volumes", "Kaguya", Some("Manga")),
    ] {
        let dir = tree.join(name);
        let volume = dir.join(series).join(format!("{series} - v01"));
        std::fs::create_dir_all(&volume).expect("mkdir");
        // Bytes of its own per volume: one content is one work across the
        // store, so two identical pages would derive as one work.
        std::fs::write(volume.join("000.jpg"), format!("a page of {series}")).expect("write");
        let mut args = vec!["library", "scan", "--add", dir.to_str().unwrap()];
        if let Some(library) = library {
            args.extend(["--library", library]);
        }
        args.extend(["--no-derive", "--db", &db]);
        taiyaku_stdout(&args);
        dirs.push(dir.canonicalize().expect("canonical").display().to_string());
    }
    let listing = ["library", "libraries", "--db", &db];
    let listed = |works: usize| {
        format!(
            "Comics: 1 directory, {works} work(s)\n  {}\n\
             Manga: 1 directory, {works} work(s)\n  {}\n",
            dirs[0], dirs[1]
        )
    };
    let before = taiyaku_stdout(&listing);

    let scanned = taiyaku_stdout(&["library", "scan", "--library", "Manga", "--db", &db]);

    let derived = scanned
        .lines()
        .any(|line| line.starts_with("derived 2 series, 2 works, "));
    assert_eq!(
        (before, derived, taiyaku_stdout(&listing)),
        (listed(0), true, listed(1)),
        "{scanned}"
    );
}

#[test]
fn library_libraries_lists_each_library_with_its_dirs() {
    let tree = TempDir::new("cli-libraries");
    let db_dir = TempDir::new("cli-libraries-db");
    let db = db_path(&db_dir);
    let [comics, volumes, chapters] = comics_and_a_two_dir_manga(&tree, &db);

    let listed = taiyaku_stdout(&["library", "libraries", "--db", &db]);

    assert_eq!(
        listed,
        format!(
            "Comics: 1 directory, 0 work(s)\n  {comics}\n\
             Manga: 2 directories, 0 work(s)\n  {volumes}\n  {chapters}\n"
        )
    );
}

/// With no library the listing says so and names the command that makes one,
/// and that command, run as the listing spells it, makes one. A work imported
/// from a `taiyaku.json` is counted as in no library before and after.
#[test]
fn library_libraries_says_there_are_none_and_counts_the_works_in_none() {
    let tree = TempDir::new("cli-libraries-none");
    let dir = tree.join("Shelf");
    std::fs::create_dir_all(&dir).expect("mkdir");
    std::fs::write(dir.join("placeholder.txt"), b"x").expect("write");
    let shelf = dir.canonicalize().expect("canonical");
    let db_dir = TempDir::new("cli-libraries-none-db");
    let db = db_path(&db_dir);
    let listing = ["library", "libraries", "--db", &db];
    let none = "no libraries yet; `taiyaku library scan --add PATH` adds a directory as one\n";
    let unfiled = "1 work(s) in no library\n";

    let empty = taiyaku_stdout(&listing);
    assert_eq!(empty, none);

    taiyaku_stdout(&["library", "import", &fixture(&db_dir), "--db", &db]);
    assert_eq!(taiyaku_stdout(&listing), format!("{none}{unfiled}"));

    let mut add: Vec<String> = named_command(&empty)
        .into_iter()
        .map(|word| {
            if word == "PATH" {
                dir.to_str().unwrap().to_string()
            } else {
                word
            }
        })
        .collect();
    add.extend(["--db".to_string(), db.clone()]);
    taiyaku_stdout(&add.iter().map(String::as_str).collect::<Vec<_>>());
    assert_eq!(
        taiyaku_stdout(&listing),
        format!(
            "Shelf: 1 directory, 0 work(s)\n  {}\n{unfiled}",
            shelf.display()
        )
    );
}

/// `scan --library` walks the named library's directories, both of them, and no
/// directory of another library. Each directory gains a file after it was added, so
/// a directory that was walked has that file recorded and one that was not does
/// not.
#[test]
fn library_scan_with_a_library_walks_only_its_dirs() {
    let tree = TempDir::new("cli-scan-library");
    let db_dir = TempDir::new("cli-scan-library-db");
    let db = db_path(&db_dir);
    let [comics, volumes, chapters] = comics_and_a_two_dir_manga(&tree, &db);
    for dir in [&comics, &volumes, &chapters] {
        std::fs::write(Path::new(dir).join("new.txt"), b"x").expect("write");
    }

    let reported = taiyaku_stdout(&[
        "library",
        "scan",
        "--library",
        "Manga",
        "--no-derive",
        "--db",
        &db,
    ]);

    let conn = rusqlite::Connection::open(&db).expect("open the same database taiyaku wrote");
    // Whether the scan reported on `dir`, and the files recorded under it.
    let walked = |dir: &str| -> (bool, Vec<String>) {
        let mut files = conn
            .prepare(
                "SELECT e.rel_path FROM scan_entry e JOIN root r ON r.id = e.root_id \
                  WHERE r.path = ?1 AND e.kind = 'file' ORDER BY e.rel_path",
            )
            .expect("prepares");
        let recorded = files
            .query_map([dir], |row| row.get(0))
            .expect("reads")
            .collect::<Result<Vec<String>, _>>()
            .expect("reads");
        (reported.contains(&format!("root {dir} ")), recorded)
    };
    let before = vec!["placeholder.txt".to_string()];
    let both = vec!["new.txt".to_string(), "placeholder.txt".to_string()];
    assert_eq!(
        [walked(&comics), walked(&volumes), walked(&chapters)],
        [(false, before), (true, both.clone()), (true, both)],
        "{reported}"
    );
}

/// When the directory at `dir` in the database at `db` was paused, if it is.
fn paused_at(db: &str, dir: &str) -> Option<String> {
    rusqlite::Connection::open(db)
        .expect("open the same database taiyaku wrote")
        .query_row("SELECT paused_at FROM root WHERE path = ?1", [dir], |r| {
            r.get(0)
        })
        .expect("reads the pause")
}

/// Pause each of `dirs` in the database at `db`, as a cancelled job does.
fn pause(db: &str, dirs: &[&str]) {
    let conn = rusqlite::Connection::open(db).expect("open the same database taiyaku wrote");
    for dir in dirs {
        conn.execute(
            "UPDATE root SET paused_at = '2026-11-16 03:33:10' WHERE path = ?1",
            [dir],
        )
        .expect("pauses the directory");
    }
}

/// The CLI is how an operator presses Scan (spec §7, "Pause"), so a scan
/// clears the pause a cancelled job left on the directory it walks.
#[test]
fn library_scan_of_a_paused_directory_clears_its_pause() {
    let tree = TempDir::new("cli-scan-paused");
    let db_dir = TempDir::new("cli-scan-paused-db");
    let db = db_path(&db_dir);
    let (dir, _) = add_dir(&tree, &db, "Volumes", None);
    pause(&db, &[&dir]);

    taiyaku_stdout(&[
        "library",
        "scan",
        "--root",
        &dir,
        "--no-derive",
        "--db",
        &db,
    ]);

    assert_eq!(paused_at(&db, &dir), None);
}

/// A pause is cleared on the directories the scan covers and on no other, which
/// stays paused until a scan covers it.
#[test]
fn library_scan_root_of_another_directory_leaves_a_pause() {
    let tree = TempDir::new("cli-scan-paused-other");
    let db_dir = TempDir::new("cli-scan-paused-other-db");
    let db = db_path(&db_dir);
    let (comics, _) = add_dir(&tree, &db, "Comics", None);
    let (volumes, _) = add_dir(&tree, &db, "Volumes", None);
    pause(&db, &[&comics, &volumes]);

    taiyaku_stdout(&[
        "library",
        "scan",
        "--root",
        &volumes,
        "--no-derive",
        "--db",
        &db,
    ]);

    assert_eq!(
        [paused_at(&db, &comics), paused_at(&db, &volumes)],
        [Some("2026-11-16 03:33:10".to_string()), None],
        "(the other directory, the one scanned)"
    );
}

/// `<dir>/<series>/<series> v01.cbz`, 3 pages from `seed`.
fn a_volume_in(dir: &str, series: &str, seed: u32) {
    let at = Path::new(dir).join(series);
    std::fs::create_dir_all(&at).expect("mkdir");
    let _ = cbz_pages(&at, &format!("{series} v01.cbz"), 3, seed);
}

/// The entries under the directory at `dir` that hold a digest, and the works
/// in the database at `db`.
fn digests_under_and_works(db: &str, dir: &str) -> (i64, i64) {
    let conn = rusqlite::Connection::open(db).expect("open the same database taiyaku wrote");
    let digests = conn
        .query_row(
            "SELECT count(*) FROM scan_entry e JOIN root r ON r.id = e.root_id
              WHERE r.path = ?1 AND e.sha256 IS NOT NULL",
            [dir],
            |r| r.get(0),
        )
        .expect("counts the digests");
    let works = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("counts the works");
    (digests, works)
}

/// O320: a paused directory is frozen for a `library scan` of another one,
/// whose derive hashes none of its files and writes none of its works.
#[test]
fn library_scan_of_another_directory_hashes_none_of_a_paused_one() {
    let tree = TempDir::new("cli-scan-frozen-other");
    let db_dir = TempDir::new("cli-scan-frozen-other-db");
    let db = db_path(&db_dir);
    let (comics, _) = add_dir(&tree, &db, "Comics", None);
    let (volumes, _) = add_dir(&tree, &db, "Volumes", None);
    a_volume_in(&volumes, "Series", 1);
    a_volume_in(&comics, "Other", 10);
    taiyaku_stdout(&[
        "library",
        "scan",
        "--root",
        &volumes,
        "--no-derive",
        "--db",
        &db,
    ]);
    pause(&db, &[&volumes]);
    assert_eq!(
        (
            paused_at(&db, &volumes).is_some(),
            digests_under_and_works(&db, &volumes)
        ),
        (true, (0, 0)),
        "the fixture: Volumes walked, not hashed, and paused"
    );

    taiyaku_stdout(&["library", "scan", "--root", &comics, "--db", &db]);

    assert_eq!(
        digests_under_and_works(&db, &volumes),
        (0, 1),
        "(Volumes' digests, works): Comics' work alone"
    );
}

/// O320: `library scan` reads the directories it selected fresh, so one
/// paused while the scan waits for the derive lease is still hashed and
/// written, and stays paused.
#[test]
fn library_scan_reads_its_directory_fresh_though_paused_while_it_waits_for_the_lease() {
    let tree = TempDir::new("cli-scan-fresh-though-paused");
    let db_dir = TempDir::new("cli-scan-fresh-though-paused-db");
    let db = db_path(&db_dir);
    let (volumes, _) = add_dir(&tree, &db, "Volumes", None);
    a_volume_in(&volumes, "Series", 1);
    let elsewhere =
        taiyaku_library::Library::open(Path::new(&db)).expect("another process's connection");
    let held = elsewhere
        .derive_lease(taiyaku_library::lease::Wait::No)
        .expect("takes the lease")
        .expect("the lease is free");
    let (mut scan, said) =
        spawned_until_waiting(&["library", "scan", "--root", &volumes, "--db", &db]);
    assert_eq!(
        said.last().map(String::as_str),
        Some(WAITING_FOR_THE_LEASE),
        "the fixture: the scan walked and waits for the lease"
    );

    pause(&db, &[&volumes]);
    drop(held);
    let ended = scan.wait().expect("the scan ends");

    assert_eq!(
        (
            ended.success(),
            paused_at(&db, &volumes).is_some(),
            digests_under_and_works(&db, &volumes).1
        ),
        (true, true, 1),
        "(the scan succeeds, paused, works): {said:?}"
    );
}

#[test]
fn library_scan_refuses_a_library_it_does_not_hold_and_root_with_library() {
    let tree = TempDir::new("cli-scan-library-refusals");
    let db_dir = TempDir::new("cli-scan-library-refusals-db");
    let db = db_path(&db_dir);
    let [_, volumes, _] = comics_and_a_two_dir_manga(&tree, &db);

    let run = taiyaku()
        .args(["library", "scan", "--library", "Nope", "--db", &db])
        .output()
        .expect("the binary runs");
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert_eq!(run.status.code(), Some(1), "a refusal is a failing exit");
    assert!(
        stderr.lines().any(|line| line
            == "taiyaku: no library named `Nope`; `taiyaku library libraries` lists them"),
        "{stderr}"
    );
    assert!(run.stdout.is_empty(), "nothing is walked");

    // A directory of `Manga` and `Manga` itself, so neither flag is wrong alone,
    // and a directory to add, which the refusal comes before.
    let unadded = tree.join("Unadded");
    std::fs::create_dir_all(&unadded).expect("mkdir");
    std::fs::write(unadded.join("placeholder.txt"), b"x").expect("write");
    let listing = ["library", "libraries", "--db", &db];
    let before = taiyaku_stdout(&listing);
    let run = taiyaku()
        .args([
            "library",
            "scan",
            "--add",
            unadded.to_str().unwrap(),
            "--root",
            &volumes,
            "--library",
            "Manga",
            "--db",
            &db,
        ])
        .output()
        .expect("the binary runs");
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert_eq!(
        (
            run.status.code(),
            String::from_utf8_lossy(&run.stdout).into_owned(),
            taiyaku_stdout(&listing)
        ),
        (Some(1), String::new(), before),
        "a failing exit, with nothing printed, walked or added: {stderr}"
    );
    assert!(
        stderr.lines().any(|line| line
            == "taiyaku: `--root` and `--library` each choose which directories are walked; \
                pass one of them"),
        "{stderr}"
    );
}

/// `grant-library` and `revoke-library` name the library as the store holds
/// it, where it was typed with spaces around it.
#[test]
fn library_user_grants_name_the_library_as_the_store_holds_it() {
    let tree = TempDir::new("cli-grant-stored-name");
    let db_dir = TempDir::new("cli-grant-stored-name-db");
    let db = db_path(&db_dir);
    add_dir(&tree, &db, "Volumes", Some("Manga"));
    {
        let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
        taiyaku_library::account::promote(&library.conn(), "davey", "a password", "admin")
            .expect("promotes");
    }

    let first_line = |verb: &str| {
        taiyaku_stdout(&["library", "user", verb, "davey", " Manga ", "--db", &db])
            .lines()
            .next()
            .unwrap_or_default()
            .to_string()
    };
    assert_eq!(
        [
            first_line("grant-library"),
            first_line("grant-library"),
            first_line("revoke-library"),
            first_line("revoke-library"),
        ],
        [
            "granted sight of Manga",
            "that account could already see Manga; nothing to do",
            "revoked sight of Manga",
            "that account had no grant for Manga; nothing to revoke",
        ]
    );
}

/// What `grant-library` and `revoke-library` say under their first line. A
/// grant to a reader that saw every library says it narrows the account, and
/// the same grant made again does not. Revoking it says the account now sees
/// no library, and names the command that lifts the limit. An administrator
/// saw every library throughout, so revoking its grant says that nothing
/// changes, and revoking nothing says nothing more.
#[test]
fn library_user_grant_notes_follow_the_role_and_whether_anything_changed() {
    let tree = TempDir::new("cli-grant-notes");
    let db_dir = TempDir::new("cli-grant-notes-db");
    let db = db_path(&db_dir);
    add_dir(&tree, &db, "Volumes", Some("Manga"));
    {
        let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
        let conn = library.conn();
        taiyaku_library::account::promote(&conn, "davey", "a password", "admin").expect("promotes");
        taiyaku_library::account::add(&conn, "alex", "theirs", "user").expect("adds a reader");
    }
    let said = |verb: &str, user: &str| {
        taiyaku_stdout(&["library", "user", verb, user, "Manga", "--db", &db])
    };

    let reader = [
        said("grant-library", "alex"),
        said("grant-library", "alex"),
        said("revoke-library", "alex"),
    ];
    said("grant-library", "davey");
    let administrator = [
        said("revoke-library", "davey"),
        said("revoke-library", "davey"),
    ];

    assert_eq!(
        reader,
        [
            "granted sight of Manga\n  That account saw every library, and is now restricted \
             to that one. `taiyaku library user every-library alex` lifts the limit.\n",
            "that account could already see Manga; nothing to do\n",
            "revoked sight of Manga\n  `alex` now sees no library; `taiyaku library user \
             every-library alex` lifts the limit.\n",
        ]
    );
    assert_eq!(
        administrator,
        [
            "revoked sight of Manga\n  That account is an administrator, so this revocation \
             changes nothing while it stays one — an administrator always sees every library.\n",
            "that account had no grant for Manga; nothing to revoke\n",
        ]
    );
}

/// `user list` shows what each account sees: the libraries it is granted, by
/// name, every library, or no library once its last grant is revoked. An
/// administrator holding no grant has nothing added to its line. A second
/// library granted to an account already limited is reported as granted: the
/// limit does not move, but the grant is new.
#[test]
fn library_user_list_shows_what_each_account_is_granted() {
    let tree = TempDir::new("cli-user-list-grants");
    let db_dir = TempDir::new("cli-user-list-grants-db");
    let db = db_path(&db_dir);
    add_dir(&tree, &db, "Volumes", Some("Other"));
    add_dir(&tree, &db, "Comics", Some("Manga"));
    {
        let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
        let conn = library.conn();
        taiyaku_library::account::promote(&conn, "davey", "a password", "admin").expect("promotes");
        taiyaku_library::account::add(&conn, "alex", "theirs", "user").expect("adds a reader");
        taiyaku_library::account::add(&conn, "sam", "theirs", "user").expect("adds another");
        taiyaku_library::account::add(&conn, "kim", "theirs", "user").expect("adds a third");
        taiyaku_library::account::add(&conn, "pat", "theirs", "user").expect("adds a fourth");
    }
    let said: Vec<String> = [
        ("grant-library", "alex", "Other"),
        ("grant-library", "alex", "Manga"),
        ("grant-library", "sam", "Other"),
        ("grant-library", "pat", "Manga"),
        ("revoke-library", "pat", "Manga"),
    ]
    .into_iter()
    .map(|(verb, user, library)| {
        taiyaku_stdout(&["library", "user", verb, user, library, "--db", &db])
            .lines()
            .next()
            .unwrap_or_default()
            .to_string()
    })
    .collect();

    let list = || taiyaku_stdout(&["library", "user", "list", "--db", &db]);
    let listed = list();
    {
        let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
        taiyaku_library::account::open_visit(
            &library.conn(),
            library.progress_order(),
            "t",
            None,
            None,
            taiyaku_library::account::VISITORS_AT_MOST,
        )
        .expect("lets a demo visitor in");
    }
    let with_a_visitor = list();

    assert_eq!(
        with_a_visitor,
        format!("{listed}and 1 demo visitor(s)\n"),
        "a visitor is counted, and not listed"
    );
    assert_eq!(
        said,
        [
            "granted sight of Other",
            "granted sight of Manga",
            "granted sight of Other",
            "granted sight of Manga",
            "revoked sight of Manga",
        ]
    );
    assert_eq!(
        listed,
        "1 davey (admin)\n\
         2 alex (user) — granted: Manga, Other\n\
         3 sam (user) — granted: Other\n\
         4 kim (user) — every library\n\
         5 pat (user) — no library\n"
    );
}

/// `every-library` lifts an account's limit, deleting its grants, and says
/// so; asked again it says nothing changed. An account left seeing no library
/// by its last revocation is lifted the same way.
#[test]
fn library_user_every_library_lifts_the_limit_and_says_whether_it_did() {
    let tree = TempDir::new("cli-every-library");
    let db_dir = TempDir::new("cli-every-library-db");
    let db = db_path(&db_dir);
    add_dir(&tree, &db, "Volumes", Some("Manga"));
    {
        let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
        let conn = library.conn();
        taiyaku_library::account::promote(&conn, "davey", "a password", "admin").expect("promotes");
        taiyaku_library::account::add(&conn, "alex", "theirs", "user").expect("adds a reader");
        taiyaku_library::account::add(&conn, "pat", "theirs", "user").expect("adds another");
    }
    let run = |args: &[&str]| {
        let mut all = vec!["library", "user"];
        all.extend_from_slice(args);
        all.extend_from_slice(&["--db", &db]);
        taiyaku_stdout(&all)
    };
    run(&["grant-library", "alex", "Manga"]);
    run(&["grant-library", "pat", "Manga"]);
    run(&["revoke-library", "pat", "Manga"]);

    let said = [
        run(&["every-library", "alex"]),
        run(&["every-library", "alex"]),
        run(&["every-library", "pat"]),
    ];

    assert_eq!(
        said,
        [
            "`alex` now sees every library\n",
            "`alex` already sees every library; nothing to do\n",
            "`pat` now sees every library\n",
        ]
    );
    let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
    let conn = library.conn();
    for user in ["alex", "pat"] {
        let id = taiyaku_library::account::id_of(&conn, user)
            .expect("looks up")
            .expect("the account");
        assert_eq!(
            taiyaku_library::account::access_for(&conn, id).expect("reads"),
            taiyaku_library::account::Access::Every,
            "{user}"
        );
        assert!(
            taiyaku_library::account::libraries_for(&conn, id)
                .expect("reads")
                .is_empty(),
            "{user}: its grants went"
        );
    }
}

/// `grant-library`, `revoke-library` and `scan --library` answer a library
/// they cannot find, and `grant-root` and `revoke-root` answer at all, with a
/// command that lists the libraries. This runs the command each one names, as
/// it names it, and it lists them.
#[test]
fn the_command_a_missing_library_is_answered_with_lists_the_libraries() {
    let tree = TempDir::new("cli-missing-library");
    let db_dir = TempDir::new("cli-missing-library-db");
    let db = db_path(&db_dir);
    comics_and_a_two_dir_manga(&tree, &db);
    {
        // `grant-library` and `revoke-library` look the account up first.
        let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
        taiyaku_library::account::promote(&library.conn(), "davey", "a password", "admin")
            .expect("promotes");
    }

    let refused: [&[&str]; 5] = [
        &["library", "user", "grant-library", "davey", "Nope"],
        &["library", "user", "revoke-library", "davey", "Nope"],
        &["library", "user", "grant-root", "davey", "Nope"],
        &["library", "user", "revoke-root", "davey", "Nope"],
        &["library", "scan", "--library", "Nope"],
    ];
    for args in refused {
        let run = taiyaku()
            .args(args)
            .args(["--db", &db])
            .output()
            .expect("the binary runs");
        let stderr = String::from_utf8_lossy(&run.stderr);
        assert_eq!(run.status.code(), Some(1), "{args:?}: {stderr}");
        let message = stderr
            .lines()
            .find(|line| line.contains("lists them"))
            .unwrap_or_else(|| panic!("{args:?} names no listing: {stderr}"));

        let mut listing = named_command(message);
        listing.extend(["--db".to_string(), db.clone()]);
        let listed = taiyaku_stdout(&listing.iter().map(String::as_str).collect::<Vec<_>>());
        assert!(
            listed.contains("Manga: 2 directories, 0 work(s)\n"),
            "{args:?} names `taiyaku {}`, which prints: {listed}",
            listing.join(" ")
        );
    }
}

/// `taiyaku library import` reports what the merge did — spec §4.2's
/// requirement that an import say so rather than swallow `Sidecar::merge_spoke`'s
/// `Merged` outcomes, in the fixed-field style `--stats` and
/// `duplicate-survey.sh` established (`library.rs`'s own `merge_summary`).
/// This first import of a fresh fixture into a fresh database has nothing to
/// merge against, so the outcome list is empty and the summary is just the
/// word this test looks for — the fuller, non-empty case is
/// `library::tests::merge_outcomes_are_counted_by_kind_and_the_three_counted_variants_are_summed`,
/// a pure unit test over `merge_summary` itself.
#[test]
fn library_import_reports_what_the_merge_did() {
    let scratch = TempDir::new("cli-import-reports-fixture");
    let db_dir = TempDir::new("cli-import-reports");
    let out = taiyaku_output(&[
        "library",
        "import",
        &fixture(&scratch),
        "--db",
        &db_path(&db_dir),
    ]);
    assert!(out.contains("imported"), "{out}");
}

/// `taiyaku serve <sidecar>...` keeps working: it imports those paths and
/// serves them (design §5). That is the migration path for an existing install
/// and what keeps the corpus-gated tests in `serve/src/corpus.rs` alive — this
/// checks the argument *shape* survived (still a positional `<taiyaku.json>...`
/// list, not e.g. a `--sidecar` flag) without actually binding a port, which is
/// what `--help`'s early return (`main.rs`'s `run`) buys: the same whole-binary
/// usage `taiyaku` with no arguments prints.
#[test]
fn serve_still_accepts_sidecar_paths() {
    let out = taiyaku_output(&["serve", "--help"]);
    assert!(out.contains("<taiyaku.json>"), "{out}");
}

/// **Does not exercise the placeholder-path hazard.** Both imports below go
/// through `taiyaku library import`, so the first call writes a real
/// `content_key` — a hash of the sidecar's declared `sha256`s — and
/// `taiyaku_library::import::sidecar`/`reimport` matches on `content_key`
/// *before* falling back to `sidecar_path`. The second import reconciles by
/// content hash regardless of how its path was spelled. What this test
/// actually pins: two `taiyaku library import` calls against the identical
/// underlying file, spelled two different ways, leave exactly one `work`
/// row — reconciliation is by content, not by path string equality.
///
/// The placeholder hazard is specifically about a row whose `content_key` is
/// the `bridge:{slug}` sentinel — minted by `taiyaku serve` recording a reading
/// position *before* any import — which can never match on `content_key` and so
/// falls through to the `sidecar_path` comparison that `library.rs`'s
/// canonicalisation exists to fix. That is not reachable from this test,
/// because nothing here ever creates a placeholder row. The discriminating
/// coverage for that hazard lives in
/// `crates/taiyaku-cli/src/library.rs`'s own tests (`crates/taiyaku-cli/src/library/tests.rs`):
/// `importing_the_same_file_under_a_different_spelling_reuses_the_placeholder_row`
/// goes through `canonical_sidecar_path`/`import_canonical` and fails if
/// `canonical_sidecar_path` is reverted to a no-op;
/// `without_canonicalisation_the_same_scenario_would_orphan_the_placeholder`
/// calls `taiyaku_library::import::sidecar` directly, bypassing
/// `canonical_sidecar_path` on purpose, to show the underlying defect is real
/// rather than hypothetical (it passes regardless of the fix, since it never
/// invokes the fixed function at all — that is by design, not a gap).
#[test]
fn two_imports_of_one_file_reconcile_by_content_not_path() {
    let dir = TempDir::new("cli-reimport-spelling");
    let sidecar = dir.join("taiyaku.json");
    std::fs::write(
        &sidecar,
        r#"{"taiyaku":1,"work":{"title":"Reimport Spelling","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"cd34","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the fixture");
    let db_dir = TempDir::new("cli-reimport-spelling");
    let db = db_path(&db_dir);

    let first = taiyaku_output(&["library", "import", sidecar.to_str().unwrap(), "--db", &db]);
    assert!(first.contains("imported"), "{first}");

    // A different spelling of the identical file: a redundant `.` component,
    // which canonicalises to the same real path but is not the same string.
    // Irrelevant to how this reconciles, though: both sidecars declare the
    // same member `sha256`s, so `content_key` matches regardless of spelling
    // and this second import never falls through to a `sidecar_path` string
    // comparison at all.
    let dotted = dir.join(".").join("taiyaku.json");
    let second = taiyaku_output(&["library", "import", dotted.to_str().unwrap(), "--db", &db]);
    assert!(second.contains("imported"), "{second}");

    // The observable claim: reading the same database `taiyaku` just wrote,
    // exactly one work exists — not two. Printed output alone cannot tell a
    // reused row from a freshly-minted one that merely also printed
    // "imported", so this reads the row count directly.
    let conn = rusqlite::Connection::open(&db).expect("open the same database taiyaku wrote");
    let works: i64 = conn
        .query_row("SELECT COUNT(*) FROM work", [], |row| row.get(0))
        .expect("count works");
    assert_eq!(
        works, 1,
        "two spellings of one file must reconcile onto one work, not two"
    );
}

/// **`export_targets`' stdout reporting surface — `wrote`, `removed`, `kept`
/// and the final summary line — as a reader running the real binary sees it.**
/// The *arithmetic* behind the totals is pinned by
/// `export_all_into_one_dir_keeps_every_work_rather_than_overwriting`, a unit
/// test over `export_targets` directly. This drives `taiyaku library import`
/// and `taiyaku library export --in-place` and reads every one of the four
/// kinds of line off the process's actual stdout.
///
/// The recipe behind each outcome:
/// - **`wrote`**: `taiyaku.json` is written on every in-place export
///   unconditionally (C2's refusal exists precisely because this always
///   happens), and `taiyaku.notes.json` is always written too — nothing has
///   ever recorded notes for this fixture, so there is nothing to keep.
/// - **`removed`**: a hand-written `taiyaku.library.json` holding nothing but
///   `taiyaku_library`/`updated` — the content-free "skeleton" shape
///   `export::work`'s own doc comment describes — migrates cleanly on import
///   (`library=migrated`, and the marker records it absorbed) but stays an
///   *empty* `LibraryDoc`, so the next export finds no state behind it and
///   deletes it.
/// - **`kept`**: a `taiyaku.truth.json` that appears only *after* the first
///   import is reported `truth=unread` on the second import — settled, but
///   never read — and the export that follows leaves it alone rather than
///   deleting or overwriting it. The same recipe as the unit test
///   `export_in_place_does_not_delete_a_sibling_the_database_never_absorbed`,
///   one layer up, through the real binary's own stdout.
#[test]
fn export_reports_wrote_removed_kept_and_the_summary_line_on_real_stdout() {
    let dir = TempDir::new("cli-export-reporting");
    // Canonicalised up front: `export::work` derives every path it reports
    // from the sidecar's own canonicalised `sidecar_path`, so an assertion
    // built from an uncanonicalised `dir` could mismatch on a platform where
    // the temp directory is itself a symlink.
    let dir = dir
        .canonicalize()
        .expect("canonicalises the fixture directory");
    let sidecar = dir.join("taiyaku.json");
    std::fs::write(
        &sidecar,
        r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"ee91","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the fixture");
    let library_json = dir.join("taiyaku.library.json");
    std::fs::write(
        &library_json,
        r#"{"taiyaku_library":1,"updated":"2024-01-01T00:00:00Z"}"#,
    )
    .expect("writing the skeleton library.json");

    let db_dir = TempDir::new("cli-export-reporting");
    let db = db_path(&db_dir);

    let first = taiyaku_output(&["library", "import", sidecar.to_str().unwrap(), "--db", &db]);
    assert!(
        first.contains("library=migrated"),
        "the skeleton library.json must actually migrate, or this test proves \
         nothing about the removed case: {first}"
    );

    // A truth sibling that turns up only after the first import: never read,
    // because nothing has imported since it appeared.
    let truth_json = dir.join("taiyaku.truth.json");
    std::fs::write(
        &truth_json,
        r#"{"taiyaku_truth":1,"editions":{"raw":{"members":[],"pages":{
            "3":[{"x":0.1,"y":0.2,"w":0.3,"h":0.05,"axis":"v","kind":"dialogue","ignore":false,"text":"hours of it"}]
        }}}}"#,
    )
    .expect("writing the truth sibling");
    let second = taiyaku_output(&["library", "import", sidecar.to_str().unwrap(), "--db", &db]);
    assert!(
        second.contains("truth=unread"),
        "the truth sibling must be reported unread, or this test proves nothing \
         about the kept case: {second}"
    );

    let out = taiyaku_output(&["library", "export", "t", "--in-place", "--db", &db]);

    assert!(
        out.contains(&format!("wrote {}", sidecar.display())),
        "the sidecar itself is always written in place: {out}"
    );
    assert!(
        out.contains(&format!(
            "wrote {}",
            dir.join("taiyaku.notes.json").display()
        )),
        "notes.json is always written: {out}"
    );
    assert!(
        out.contains(&format!(
            "removed {} (no longer any state for it)",
            library_json.display()
        )),
        "the empty library.json must be reported removed: {out}"
    );
    assert!(
        out.contains(&format!("kept {} (left unchanged)\n", truth_json.display())),
        "the unabsorbed truth.json must be reported kept: {out}"
    );
    assert!(
        out.contains("exported 2 document(s) across 1 work(s)"),
        "the summary line must count the two documents actually written: {out}"
    );
}

#[test]
fn progress_export_and_import_round_trip_an_observed_end() {
    let dir = TempDir::new("cli-progress-evidence");
    let sidecar = dir.join("taiyaku.json");
    let sibling = dir.join("taiyaku.progress.json");
    std::fs::write(
        &sidecar,
        r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
            "editions":{"raw":{"label":"R","members":[
              {"path":"raw.cbz","sha256":"ee93","pages":10}]}},
            "hub":"raw","alignments":[]}"#,
    )
    .unwrap();
    let sidecar = sidecar.to_str().unwrap();
    let source = TempDir::new("cli-progress-evidence-source");
    let db = db_path(&source);
    std::fs::write(
        &sibling,
        r#"{"taiyaku_progress":1,"positions":[
            {"edition":"raw","slot":9,"updated":"2026-08-27 09:00:00"}]}"#,
    )
    .unwrap();
    let imported = taiyaku_output(&["library", "import", sidecar, "--db", &db]);
    assert!(imported.contains("progress=migrated"), "{imported}");
    taiyaku_output(&["library", "export", "t", "--in-place", "--db", &db]);
    let ordinary: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&sibling).unwrap()).unwrap();
    assert_eq!(ordinary["taiyaku_progress"], 1);
    assert!(ordinary["positions"][0].get("end").is_none());

    let observation = r#"{"kind":"comic","at":{"sha256":"ee93","nth":0,"page":9}}"#;
    {
        let library = taiyaku_library::Library::open(std::path::Path::new(&db)).unwrap();
        let conn = library.conn();
        assert_eq!(
            conn.execute("UPDATE progress SET end_observation = ?1", [observation])
                .unwrap(),
            1
        );
    }
    taiyaku_output(&["library", "export", "t", "--in-place", "--db", &db]);
    let exported = std::fs::read_to_string(&sibling).unwrap();
    let json: serde_json::Value = serde_json::from_str(&exported).unwrap();
    assert_eq!(json["taiyaku_progress"], 2);
    assert_eq!(
        json["positions"][0]["end"],
        serde_json::from_str::<serde_json::Value>(observation).unwrap()
    );

    let fresh = TempDir::new("cli-progress-evidence-reimport");
    let fresh_db = db_path(&fresh);
    let imported = taiyaku_output(&["library", "import", sidecar, "--db", &fresh_db]);
    assert!(imported.contains("progress=migrated"), "{imported}");
    {
        let library = taiyaku_library::Library::open(std::path::Path::new(&fresh_db)).unwrap();
        let conn = library.conn();
        let (work_id, user_id, slot, timestamp, end): (i64, i64, u32, String, String) = conn
            .query_row(
                "SELECT work_id, user_id, slot, updated, end_observation FROM progress",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(
            (slot, timestamp.as_str(), end.as_str()),
            (9, "2026-08-27 09:00:00", observation)
        );
        taiyaku_library::state::put_progress(
            &conn,
            work_id,
            user_id,
            &taiyaku_library::Progress {
                edition: "raw".into(),
                slot: 3,
            },
        )
        .unwrap();
    }
    // This build knows v2, so an ordinary save can replace the absorbed v2 file.
    taiyaku_output(&["library", "export", "t", "--in-place", "--db", &fresh_db]);
    let ordinary: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&sibling).unwrap()).unwrap();
    assert_eq!(ordinary["taiyaku_progress"], 1);
    assert_eq!(ordinary["positions"][0]["slot"], 3);
    assert!(ordinary["positions"][0].get("end").is_none());

    let future = r#"{"taiyaku_progress":3,"positions":[],"extra":"from a newer taiyaku"}"#;
    std::fs::write(&sibling, future).unwrap();
    let exported = taiyaku_output(&["library", "export", "t", "--in-place", "--db", &db]);
    assert!(
        exported.contains("kept") && exported.contains("taiyaku.progress.json"),
        "{exported}"
    );
    assert_eq!(std::fs::read_to_string(&sibling).unwrap(), future);
}

/// **O268: an in-place export keeps a notes and a progress file that this
/// library absorbed but only another reader now holds state for.** The export
/// uses the lowest account id (`--in-place --user` is refused), which
/// holds neither here, so `migrate::absorbed_for` answers `false` for both.
/// The files are imported, which marks both absorbed, and the rows are then
/// moved by SQL to a second account in this isolated database. Each kept path
/// gets the same neutral line, and the other-reader note says what this run
/// did not export without giving a reason for any path.
#[test]
fn export_in_place_keeps_another_readers_absorbed_notes_and_progress_and_says_so_neutrally() {
    let dir = TempDir::new("cli-export-other-reader");
    // Canonicalised for the reason the reporting test above gives.
    let dir = dir
        .canonicalize()
        .expect("canonicalises the fixture directory");
    let sidecar = dir.join("taiyaku.json");
    std::fs::write(
        &sidecar,
        r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"ee92","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the fixture");
    let notes_json = dir.join("taiyaku.notes.json");
    let notes_bytes = br#"{"taiyaku_notes":1,"work":"t","notes":[{"id":"01HBOBBB","edition":"raw","slot":0,"body":"bobs-note","created":"2026-08-14T10:00:00Z","updated":"2026-08-14T10:00:00Z"}]}"#;
    std::fs::write(&notes_json, notes_bytes).expect("writing the notes sibling");
    let progress_json = dir.join("taiyaku.progress.json");
    let progress_bytes = br#"{"taiyaku_progress":1,"positions":[{"edition":"raw","slot":4,"updated":"2026-08-27 09:00:00"}]}"#;
    std::fs::write(&progress_json, progress_bytes).expect("writing the progress sibling");

    let db_dir = TempDir::new("cli-export-other-reader");
    let db = db_path(&db_dir);

    let imported = taiyaku_output(&["library", "import", sidecar.to_str().unwrap(), "--db", &db]);
    assert!(
        imported.contains("notes=migrated:1") && imported.contains("progress=migrated"),
        "both siblings must be absorbed, or this test is about the never-read \
         shape instead: {imported}"
    );

    // The lowest account, the one an in-place export uses, then holds neither
    // document's state, and bob holds both.
    {
        let conn = rusqlite::Connection::open(&db).expect("open the same database taiyaku wrote");
        let lowest: i64 = conn
            .query_row("SELECT MIN(id) FROM user", [], |row| row.get(0))
            .expect("the seeded account");
        conn.execute(
            "INSERT INTO user (name, password_hash, role) VALUES ('bob', '!', 'user')",
            [],
        )
        .expect("adds bob");
        let bob = conn.last_insert_rowid();
        assert!(bob > lowest, "bob must not be the account the export uses");
        let notes = conn
            .execute(
                "UPDATE note SET user_id = ?1 WHERE user_id = ?2",
                [bob, lowest],
            )
            .expect("moves the notes");
        let positions = conn
            .execute(
                "UPDATE progress SET user_id = ?1 WHERE user_id = ?2",
                [bob, lowest],
            )
            .expect("moves the position");
        assert_eq!((notes, positions), (1, 1), "one note and one position move");
    }

    let out = taiyaku_stdout(&["library", "export", "t", "--in-place", "--db", &db]);

    for path in [&notes_json, &progress_json] {
        assert!(
            out.contains(&format!("kept {} (left unchanged)\n", path.display())),
            "{} must be listed as kept, with no reason the export cannot know: {out}",
            path.display()
        );
    }
    assert_eq!(
        std::fs::read(&notes_json).expect("reads the notes"),
        notes_bytes,
        "bob's notes must be left byte for byte"
    );
    assert_eq!(
        std::fs::read(&progress_json).expect("reads the progress"),
        progress_bytes,
        "bob's position must be left byte for byte"
    );
    assert!(
        out.contains(
            "note: 1 other reader(s) hold notes or a position for `t`, and this run \
             did not export their state: bob."
        ),
        "the other-reader note must say bob's state was not exported by this run: {out}"
    );
    assert!(
        out.contains(
            "bob. A sidecar carries one reader's state; `--dir DIR --user NAME` exports \
             theirs somewhere of its own (--in-place takes no --user)\n"
        ),
        "the note's last sentence must give `--dir --user` as the way to bob's state \
         and say --in-place takes no --user: {out}"
    );
    assert!(
        out.contains(&format!("wrote {}", sidecar.display()))
            && out.contains("exported 1 document(s) across 1 work(s)"),
        "only the sidecar itself is written: {out}"
    );
}

/// **`library.rs`'s call site of `malformed_sibling_warnings`.** The
/// `for line in malformed_sibling_warnings(...) { eprintln!("{line}"); }` loop
/// in `library.rs::import` is what tells a reader a sibling document was left
/// unread. `malformed_sibling_warnings` itself is tested in `library/tests.rs`
/// (`every_malformed_sibling_gets_a_sentence_naming_the_file_and_the_reason`).
/// This drives `taiyaku library import` against a fixture with an unreadable
/// `taiyaku.notes.json` and reads the warning off the binary's real stderr.
#[test]
fn library_import_prints_the_malformed_sibling_warning_to_stderr() {
    let dir = TempDir::new("cli-import-malformed-warning");
    let dir = dir
        .canonicalize()
        .expect("canonicalises the fixture directory");
    let sidecar = dir.join("taiyaku.json");
    std::fs::write(
        &sidecar,
        r#"{"taiyaku":1,"work":{"title":"Malformed Sibling","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"ff02","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the fixture");
    std::fs::write(dir.join("taiyaku.notes.json"), "{ this is not valid json")
        .expect("writing the malformed sibling");

    let db_dir = TempDir::new("cli-import-malformed-warning");
    let out = taiyaku_output(&[
        "library",
        "import",
        sidecar.to_str().unwrap(),
        "--db",
        &db_path(&db_dir),
    ]);

    assert!(
        out.contains("imported"),
        "the import itself must still succeed despite the bad sibling: {out}"
    );
    assert!(
        out.contains(&format!(
            "taiyaku: {}: notes not migrated:",
            sidecar.display()
        )),
        "the reader must be told the sibling was not read: {out}"
    );
}

/// `derive` calls `proposals::raise` once, at the end of its own pass; the
/// count `library scan` prints must be that one.
/// `derive_summary_prints_suppressed_and_rekeyed_when_nonzero` exercises the
/// pure formatter with a hand-built `raised` argument and never the real
/// command's own count, so this runs `library scan` for real and reads its
/// real stdout.
///
/// A tree with a genuine colour-edition suffix — the same shape
/// `proposals::tests::library_with_two_suffixed_series` scans — is what
/// raises exactly one `edition-of` proposal.
#[test]
fn library_scan_reports_the_real_proposal_count_on_real_stdout() {
    let dir = TempDir::new("cli-scan-proposals");
    let base = dir
        .join("Go-Toubun no Hanayome")
        .join("Go-Toubun no Hanayome - v01");
    let colour = dir
        .join("Go-Toubun no Hanayome - Full Color Edition")
        .join("Go-Toubun no Hanayome - Full Color Edition - v01");
    std::fs::create_dir_all(&base).expect("mkdir base");
    std::fs::create_dir_all(&colour).expect("mkdir colour");
    std::fs::write(base.join("000.jpg"), b"base page").expect("write base page");
    std::fs::write(colour.join("000.jpg"), b"colour page").expect("write colour page");

    let db_dir = TempDir::new("cli-scan-proposals");
    let out = taiyaku_output(&[
        "library",
        "scan",
        "--add",
        dir.to_str().unwrap(),
        "--db",
        &db_path(&db_dir),
    ]);

    assert!(
        out.contains("; 1 proposal(s) raised"),
        "the real command must report the one real proposal this tree raises, not zero: {out}"
    );

    // §8's per-root watch report and the walk's own added/updated/gone line
    // are two separate `println!`s in `scan`, and `scan_summary`'s unit tests
    // exercise the formatter with a hand-built report, never the command. A
    // counter nobody prints is the failure it exists to prevent — the rule
    // `derive_summary`'s own conditional fields follow — so this reads both
    // lines where a person actually reads them.
    assert!(
        out.contains(&format!("root {}", dir.display())),
        "the per-root watch report line must reach stdout: {out}"
    );
    assert!(
        out.contains(" added, ") && out.contains(" gone"),
        "the walk's own added/updated/gone summary must reach stdout: {out}"
    );

    // **And the probe must be given time to answer.** `PROBE_TIMEOUT` is two
    // seconds; at zero every root on earth reports "watch probe failed" and
    // silently drops to the 15-minute interval, with every database
    // assertion in this crate still passing. Asserting the *success* form is
    // the only thing that separates the two, so this test does depend on a
    // watcher working on this host's temp directory — the same bet
    // `taiyaku-library`'s own `a_probe_on_an_ordinary_local_directory_sees_its_own_file`
    // already makes, in the same place, for the same reason.
    assert!(
        out.contains("directories — scanning every 24h"),
        "a watchable root reports the long interval; at PROBE_TIMEOUT of zero this reads \
         `watch probe failed`: {out}"
    );
}

/// **I3, end to end.** This drives the real binary through a scan that raises
/// one proposal, lists it, and accepts it — reading everything off the
/// process's actual stdout, the way
/// `library_import_reports_what_the_merge_did` does for `import`.
#[test]
fn library_proposals_lists_and_accepts_over_real_stdout() {
    let dir = TempDir::new("cli-proposals");
    let base = dir
        .join("Go-Toubun no Hanayome")
        .join("Go-Toubun no Hanayome - v01");
    let colour = dir
        .join("Go-Toubun no Hanayome - Full Color Edition")
        .join("Go-Toubun no Hanayome - Full Color Edition - v01");
    std::fs::create_dir_all(&base).expect("mkdir base");
    std::fs::create_dir_all(&colour).expect("mkdir colour");
    std::fs::write(base.join("000.jpg"), b"base page").expect("write base page");
    std::fs::write(colour.join("000.jpg"), b"colour page").expect("write colour page");
    let db_dir = TempDir::new("cli-proposals-e2e");
    let db = db_path(&db_dir);

    let scan_out = taiyaku_output(&[
        "library",
        "scan",
        "--add",
        dir.to_str().unwrap(),
        "--db",
        &db,
    ]);
    assert!(
        scan_out.contains("; 1 proposal(s) raised"),
        "the scan must actually have raised the one proposal this test accepts: {scan_out}"
    );

    let list_out = taiyaku_output(&["library", "proposals", "--db", &db]);
    assert!(
        list_out.contains("[edition-of]"),
        "the listing names the kind: {list_out}"
    );
    assert!(
        list_out.contains("Full Color"),
        "and the reason, which names the series involved: {list_out}"
    );
    let id: &str = list_out
        .split_whitespace()
        .next()
        .expect("the listing's first token is the proposal id");

    let accept_out = taiyaku_output(&["library", "proposals", "--accept", id, "--db", &db]);
    assert!(accept_out.contains("accepted proposal"), "{accept_out}");

    // The observable claim: a real rule row exists, reachable only by
    // actually invoking `accept` through this command.
    let conn = rusqlite::Connection::open(&db).expect("open the same database taiyaku wrote");
    let rules: i64 = conn
        .query_row("SELECT count(*) FROM rule WHERE ordinal > 6", [], |row| {
            row.get(0)
        })
        .expect("count");
    assert_eq!(rules, 1, "the accept must have written a real rule");
}

/// O125: `--dismissed` lists what `--dismiss` put away, so a terminal can find
/// the id `--reopen` takes, and lists only those, at the same `--min-score`.
/// A second series' proposal is accepted, so a filter that let any state but
/// `open` through would list it. With both dismissed, it lists them in the open
/// listing's order.
#[test]
fn library_proposals_dismissed_lists_the_ids_reopen_takes() {
    let dir = TempDir::new("cli-proposals-dismissed");
    for series in ["Go-Toubun no Hanayome", "Kaguya-sama wa Kokurasetai"] {
        for edition in [series.to_string(), format!("{series} - Full Color Edition")] {
            let volume = dir.join(&edition).join(format!("{edition} - v01"));
            std::fs::create_dir_all(&volume).expect("mkdir volume");
            std::fs::write(volume.join("000.jpg"), format!("{edition} page")).expect("write page");
        }
    }
    let db_dir = TempDir::new("cli-proposals-dismissed-db");
    let db = db_path(&db_dir);

    let scan_out = taiyaku_output(&[
        "library",
        "scan",
        "--add",
        dir.to_str().unwrap(),
        "--db",
        &db,
    ]);
    assert!(scan_out.contains("; 2 proposal(s) raised"), "{scan_out}");
    let open_listing = taiyaku_stdout(&["library", "proposals", "--db", &db]);
    let line_naming = |title: &str| {
        let mut lines = open_listing.lines().filter(|line| line.contains(title));
        let line = lines.next().expect("a proposal names each series");
        assert!(lines.next().is_none(), "{open_listing}");
        line
    };
    let open_line = line_naming("Go-Toubun");
    let id = open_line
        .split_whitespace()
        .next()
        .expect("the listing's first token is the proposal id");
    let other_id = line_naming("Kaguya")
        .split_whitespace()
        .next()
        .expect("the listing's first token is the proposal id");
    let accept_out = taiyaku_stdout(&["library", "proposals", "--accept", other_id, "--db", &db]);
    assert!(accept_out.contains("accepted proposal"), "{accept_out}");
    // The proposal dismissed below scores 2.0, so `--min-score 2` is its
    // boundary and 2.5 lies above it.
    assert!(
        open_line.starts_with(&format!("{id} [edition-of] score=2.0: ")),
        "{open_line}"
    );

    let dismiss_out = taiyaku_stdout(&["library", "proposals", "--dismiss", id, "--db", &db]);
    assert_eq!(dismiss_out.trim_end(), format!("dismissed proposal {id}"));
    assert_eq!(
        taiyaku_stdout(&["library", "proposals", "--db", &db]).trim_end(),
        "no open proposals at or above score 0",
        "the default listing stays the open one"
    );

    let dismissed = |min_score: &str| {
        taiyaku_stdout(&[
            "library",
            "proposals",
            "--dismissed",
            "--min-score",
            min_score,
            "--db",
            &db,
        ])
    };
    let listed = taiyaku_stdout(&["library", "proposals", "--dismissed", "--db", &db]);
    assert_eq!(listed.trim_end(), open_line, "the open listing's own row");
    assert_eq!(
        dismissed("2").trim_end(),
        open_line,
        "the boundary is inclusive"
    );
    assert_eq!(
        dismissed("2.5").trim_end(),
        "no dismissed proposals at or above score 2.5"
    );

    // `Library::open` creates a database at a path that holds none, so a
    // refusal that came after it would leave one at a mistyped `--db`.
    let fresh_dir = TempDir::new("cli-proposals-dismissed-fresh");
    let fresh_db = db_path(&fresh_dir);
    for action in ["--accept", "--dismiss", "--unaccept", "--reopen"] {
        let run = taiyaku()
            .args([
                "library",
                "proposals",
                "--dismissed",
                action,
                id,
                "--db",
                &db,
            ])
            .output()
            .expect("the binary runs");
        let stdout = String::from_utf8_lossy(&run.stdout);
        let stderr = String::from_utf8_lossy(&run.stderr);
        assert_eq!(run.status.code(), Some(1), "{action}: {stdout}{stderr}");
        assert!(
            stderr.lines().any(|line| line
                == "taiyaku: library proposals --dismissed only lists, so it cannot be given \
                    with --accept, --dismiss, --unaccept or --reopen"),
            "{action}: {stderr}"
        );
        assert!(stdout.is_empty(), "{action}: {stdout}");
        assert_eq!(
            taiyaku_stdout(&["library", "proposals", "--dismissed", "--db", &db]).trim_end(),
            open_line,
            "the refused {action} left it dismissed"
        );
        let fresh = taiyaku()
            .args([
                "library",
                "proposals",
                "--dismissed",
                action,
                id,
                "--db",
                &fresh_db,
            ])
            .output()
            .expect("the binary runs");
        assert_eq!(fresh.status.code(), Some(1), "{action}");
        assert!(
            !Path::new(&fresh_db).exists(),
            "the refused {action} opened a library at {fresh_db}"
        );
    }

    let reopen_out = taiyaku_stdout(&["library", "proposals", "--reopen", id, "--db", &db]);
    assert_eq!(reopen_out.trim_end(), format!("reopened proposal {id}"));
    assert_eq!(
        taiyaku_stdout(&["library", "proposals", "--db", &db]).trim_end(),
        open_line
    );
    assert_eq!(
        taiyaku_stdout(&["library", "proposals", "--dismissed", "--db", &db]).trim_end(),
        "no dismissed proposals at or above score 0"
    );

    // Both dismissed: `proposals::list` orders by score, then id, for the open
    // listing and the web's Dismissed tab alike, and this listing keeps it.
    let unaccept_out =
        taiyaku_stdout(&["library", "proposals", "--unaccept", other_id, "--db", &db]);
    assert!(
        unaccept_out.contains("un-accepted proposal"),
        "{unaccept_out}"
    );
    for one in [id, other_id] {
        taiyaku_stdout(&["library", "proposals", "--dismiss", one, "--db", &db]);
    }
    assert_eq!(
        taiyaku_stdout(&["library", "proposals", "--dismissed", "--db", &db]),
        open_listing,
        "both rows, in the open listing's order"
    );
    assert!(
        taiyaku_stdout(&["--help"]).contains(
            "taiyaku library proposals [--min-score N] [--dismissed | --accepted] [--accept ID]"
        ),
        "the usage advertises the flag"
    );
}

/// O689: `--accepted` lists what `--accept` decided, so a terminal can find the
/// id `--unaccept` takes, and lists only those, at the same `--min-score`. Two
/// accepted proposals score 2.0 and 1.0, either side of `--min-score 2`, the
/// weaker with the lower id, beside one left open and one dismissed, which the
/// other two listings keep.
#[test]
fn library_proposals_accepted_lists_the_ids_unaccept_takes() {
    let dir = TempDir::new("cli-proposals-accepted");
    // Each page names its volume, so no two volumes share a content key and
    // each series holds its own works; Kaguya-sama's base holds one more.
    for (series, volumes) in [
        ("Dandadan", 1),
        ("Go-Toubun no Hanayome", 1),
        ("Kaguya-sama wa Kokurasetai", 2),
        ("Spy x Family", 1),
    ] {
        for (edition, count) in [
            (series.to_string(), volumes),
            (format!("{series} - Full Color Edition"), 1),
        ] {
            for n in 1..=count {
                let name = format!("{edition} - v{n:02}");
                let volume = dir.join(&edition).join(&name);
                std::fs::create_dir_all(&volume).expect("mkdir volume");
                std::fs::write(volume.join("000.jpg"), name).expect("write page");
            }
        }
    }
    let db_dir = TempDir::new("cli-proposals-accepted-db");
    let db = db_path(&db_dir);
    let proposals = |extra: &[&str]| {
        let mut args = vec!["library", "proposals"];
        args.extend_from_slice(extra);
        args.extend_from_slice(&["--db", db.as_str()]);
        taiyaku_stdout(&args)
    };

    let scan_out = taiyaku_output(&[
        "library",
        "scan",
        "--add",
        dir.to_str().unwrap(),
        "--db",
        &db,
    ]);
    assert!(scan_out.contains("; 4 proposal(s) raised"), "{scan_out}");
    let open_listing = proposals(&[]);
    let line_naming = |title: &str| {
        let mut lines = open_listing.lines().filter(|line| line.contains(title));
        let line = lines.next().expect("a proposal names each series");
        assert!(lines.next().is_none(), "{open_listing}");
        line
    };
    let id_of = |line: &str| {
        line.split_whitespace()
            .next()
            .expect("the listing's first token is the proposal id")
            .to_string()
    };
    let strong = line_naming("Spy x Family");
    let weak = line_naming("Kaguya");
    let dismissed = line_naming("Go-Toubun");
    let left_open = line_naming("Dandadan");
    let (strong_id, weak_id) = (id_of(strong), id_of(weak));
    // Both match the vocabulary; only the strong one's volume counts agree.
    assert!(
        strong.starts_with(&format!("{strong_id} [edition-of] score=2.0: ")),
        "{strong}"
    );
    assert!(
        weak.starts_with(&format!("{weak_id} [edition-of] score=1.0: ")),
        "{weak}"
    );
    assert!(
        weak_id.parse::<i64>().unwrap() < strong_id.parse::<i64>().unwrap(),
        "so score order is not id order"
    );

    for id in [strong_id.as_str(), weak_id.as_str()] {
        let out = proposals(&["--accept", id]);
        assert!(
            out.starts_with(&format!("accepted proposal {id}: ")),
            "{out}"
        );
    }
    proposals(&["--dismiss", id_of(dismissed).as_str()]);

    assert_eq!(
        proposals(&["--accepted"]),
        format!("{strong}\n{weak}\n"),
        "the open listing's own rows, highest score first, and nothing else"
    );
    assert_eq!(
        proposals(&["--accepted", "--min-score", "2"]),
        format!("{strong}\n"),
        "the boundary is inclusive, and the weak one falls below it"
    );
    assert_eq!(
        proposals(&["--accepted", "--min-score", "2.5"]),
        "no accepted proposals at or above score 2.5\n"
    );
    assert_eq!(
        proposals(&[]),
        format!("{left_open}\n"),
        "the default stays open"
    );
    assert_eq!(
        proposals(&["--dismissed"]),
        format!("{dismissed}\n"),
        "dismissed stays dismissed"
    );

    // `Library::open` creates a database at a path that holds none, so a
    // refusal that came after it would leave one at a mistyped `--db`.
    let fresh_dir = TempDir::new("cli-proposals-accepted-fresh");
    let fresh_db = db_path(&fresh_dir);
    let both = "taiyaku: library proposals takes at most one of --dismissed or --accepted \
                at a time";
    let only_lists = "taiyaku: library proposals --accepted only lists, so it cannot be given with \
                      --accept, --dismiss, --unaccept or --reopen";
    // Each action names a proposal it could act on, so without the refusal it
    // would change one rather than meet the library's own refusal.
    let (open_id, dismissed_id) = (id_of(left_open), id_of(dismissed));
    let mut refused: Vec<(Vec<&str>, &str)> = vec![(vec!["--dismissed", "--accepted"], both)];
    for (action, id) in [
        ("--accept", &open_id),
        ("--dismiss", &open_id),
        ("--unaccept", &strong_id),
        ("--reopen", &dismissed_id),
    ] {
        refused.push((vec!["--accepted", action, id.as_str()], only_lists));
    }
    for (flags, expected) in &refused {
        for path in [db.as_str(), fresh_db.as_str()] {
            let run = taiyaku()
                .args(["library", "proposals"])
                .args(flags)
                .args(["--db", path])
                .output()
                .expect("the binary runs");
            let stdout = String::from_utf8_lossy(&run.stdout);
            let stderr = String::from_utf8_lossy(&run.stderr);
            assert_eq!(run.status.code(), Some(1), "{flags:?}: {stdout}{stderr}");
            assert!(
                stderr.lines().any(|line| line == *expected),
                "{flags:?}: {stderr}"
            );
            assert!(stdout.is_empty(), "{flags:?}: {stdout}");
        }
        assert!(
            !Path::new(&fresh_db).exists(),
            "the refused {flags:?} opened a library at {fresh_db}"
        );
        let listings: [(&[&str], String); 3] = [
            (&["--accepted"], format!("{strong}\n{weak}\n")),
            (&[], format!("{left_open}\n")),
            (&["--dismissed"], format!("{dismissed}\n")),
        ];
        for (listing, rows) in listings {
            assert_eq!(
                proposals(listing),
                rows,
                "the refused {flags:?} changed no proposal"
            );
        }
    }

    let unaccept_out = proposals(&["--unaccept", strong_id.as_str()]);
    assert_eq!(
        unaccept_out,
        format!(
            "un-accepted proposal {strong_id}, and removed the rule it had written\n\
             {LISTED_AFTER_A_SCAN}\n"
        )
    );
    assert_eq!(proposals(&["--accepted"]), format!("{weak}\n"));
    assert!(
        proposals(&[]).lines().any(|line| line == strong),
        "un-accepting reopened it"
    );
    proposals(&["--unaccept", weak_id.as_str()]);
    assert_eq!(
        proposals(&["--accepted"]),
        "no accepted proposals at or above score 0\n"
    );
    assert_eq!(proposals(&["--dismissed"]), format!("{dismissed}\n"));
    assert!(
        taiyaku_stdout(&["--help"]).contains(
            "taiyaku library proposals [--min-score N] [--dismissed | --accepted] [--accept ID]"
        ),
        "the usage advertises the flag"
    );
}

/// O726's and O784's library: six series, three of them named as another's
/// Full Color Edition and each page naming its volume, whose scan raises three
/// edition-of proposals. One is accepted, one dismissed and one left open, their
/// ids read off the listings and no score the scan computes asserted. Beside it,
/// a fresh `--db` path in a directory that does not exist yet.
struct ProposalsLibrary {
    _dir: TempDir,
    _db_dir: TempDir,
    _fresh_dir: TempDir,
    db: String,
    fresh_parent: std::path::PathBuf,
    fresh_db: String,
    /// The open listing before the accept and the dismiss: all three lines.
    open_listing: String,
    accepted: String,
    dismissed: String,
    left_open: String,
    accepted_id: String,
    dismissed_id: String,
    open_id: String,
}

impl ProposalsLibrary {
    fn new(name: &str) -> Self {
        let dir = TempDir::new(name);
        for series in ["Dandadan", "Go-Toubun no Hanayome", "Spy x Family"] {
            for edition in [series.to_string(), format!("{series} - Full Color Edition")] {
                let name = format!("{edition} - v01");
                let volume = dir.join(&edition).join(&name);
                std::fs::create_dir_all(&volume).expect("mkdir volume");
                std::fs::write(volume.join("000.jpg"), name).expect("write page");
            }
        }
        let db_dir = TempDir::new(&format!("{name}-db"));
        let db = db_path(&db_dir);
        taiyaku_stdout(&[
            "library",
            "scan",
            "--add",
            dir.to_str().unwrap(),
            "--db",
            &db,
        ]);
        // `resolve_db_path` makes a missing directory before `Library::open`
        // makes the file, so a refusal after either leaves something here.
        let fresh_dir = TempDir::new(&format!("{name}-fresh"));
        let fresh_parent = fresh_dir.join("absent");
        let fresh_db = db_path(&fresh_parent);
        let mut library = Self {
            _dir: dir,
            _db_dir: db_dir,
            _fresh_dir: fresh_dir,
            db,
            fresh_parent,
            fresh_db,
            open_listing: String::new(),
            accepted: String::new(),
            dismissed: String::new(),
            left_open: String::new(),
            accepted_id: String::new(),
            dismissed_id: String::new(),
            open_id: String::new(),
        };

        let open_listing = library.proposals(&[]);
        assert_eq!(open_listing.lines().count(), 3, "{open_listing}");
        let line_naming = |title: &str| {
            let mut lines = open_listing.lines().filter(|line| line.contains(title));
            let line = lines.next().expect("a proposal names each series");
            assert!(lines.next().is_none(), "{open_listing}");
            line.to_string()
        };
        let id_of = |line: &str| {
            line.split_whitespace()
                .next()
                .expect("the listing's first token is the proposal id")
                .to_string()
        };
        library.accepted = line_naming("Spy x Family");
        library.dismissed = line_naming("Go-Toubun");
        library.left_open = line_naming("Dandadan");
        library.accepted_id = id_of(&library.accepted);
        library.dismissed_id = id_of(&library.dismissed);
        library.open_id = id_of(&library.left_open);
        library.open_listing = open_listing;
        let out = library.proposals(&["--accept", &library.accepted_id]);
        assert!(
            out.starts_with(&format!("accepted proposal {}: ", library.accepted_id)),
            "{out}"
        );
        assert_eq!(
            library.proposals(&["--dismiss", &library.dismissed_id]),
            format!("dismissed proposal {}\n", library.dismissed_id)
        );
        library.unchanged("one accepted, one dismissed, one open");
        library
    }

    /// `taiyaku library proposals` with `extra` against the scanned database,
    /// which must succeed; its stdout.
    fn proposals(&self, extra: &[&str]) -> String {
        let mut args = vec!["library", "proposals"];
        args.extend_from_slice(extra);
        args.extend_from_slice(&["--db", self.db.as_str()]);
        taiyaku_stdout(&args)
    }

    /// All three listings still show what the setup left.
    fn unchanged(&self, why: &str) {
        let listings: [(&[&str], String); 3] = [
            (&["--accepted"], format!("{}\n", self.accepted)),
            (&[], format!("{}\n", self.left_open)),
            (&["--dismissed"], format!("{}\n", self.dismissed)),
        ];
        for (listing, rows) in &listings {
            assert_eq!(&self.proposals(listing), rows, "{why}");
        }
    }

    /// `flags` exits 1 with `expected` as the whole of stderr and nothing on
    /// stdout, at the fresh path and at the scanned database, leaving no
    /// directory at the fresh path and every proposal as it was.
    fn refused(&self, flags: &[&str], expected: &str) {
        for path in [self.fresh_db.as_str(), self.db.as_str()] {
            let run = taiyaku()
                .args(["library", "proposals"])
                .args(flags)
                .args(["--db", path])
                .output()
                .expect("the binary runs");
            let stdout = String::from_utf8_lossy(&run.stdout);
            let stderr = String::from_utf8_lossy(&run.stderr);
            assert_eq!(
                run.status.code(),
                Some(1),
                "{flags:?} at {path}: {stdout}{stderr}"
            );
            assert!(
                !self.fresh_parent.exists(),
                "the refused {flags:?} left the directory {} behind",
                self.fresh_parent.display()
            );
            assert!(stdout.is_empty(), "{flags:?} at {path}: {stdout}");
            assert_eq!(stderr, format!("{expected}\n"), "{flags:?} at {path}");
        }
        self.unchanged(&format!("the refused {flags:?} changed no proposal"));
    }
}

/// O726: `--min-score` is judged with the checks made before the library opens.
/// A value that will not parse or is not finite is refused, and so is the flag
/// beside an action, where it would read as a condition the action never checks.
/// Each refusal leaves no database at a fresh `--db` path, nor its directory,
/// and changes no proposal: one accepted, one dismissed and one left open. Each
/// page names its volume and no score the scan computes is asserted.
#[test]
fn library_proposals_judges_min_score_before_the_library_opens() {
    let f = ProposalsLibrary::new("cli-proposals-min-score");

    f.refused(
        &["--min-score", "abc"],
        "taiyaku: --min-score needs a number, and `abc` is not one",
    );
    for value in ["nan", "inf", "-inf"] {
        f.refused(
            &["--min-score", value],
            &format!("taiyaku: --min-score needs a finite number, and `{value}` is not one"),
        );
    }
    for listing in ["--dismissed", "--accepted"] {
        f.refused(
            &[listing, "--min-score", "nan"],
            "taiyaku: --min-score needs a finite number, and `nan` is not one",
        );
    }
    assert_eq!(
        f.proposals(&["--min-score", "0"]),
        format!("{}\n", f.left_open)
    );
    // No proposal the scan raises scores 1000, so the open one shows here
    // only if the open listing drops the score it was given.
    assert_eq!(
        f.proposals(&["--min-score", "1000"]),
        "no open proposals at or above score 1000\n"
    );
    assert_eq!(
        f.proposals(&["--min-score", "-1"]),
        format!("{}\n", f.left_open),
        "a negative score is a number like any other"
    );

    // With `1` a lost refusal would let the action run and change a proposal;
    // with `abc` it would show only as the parse's sentence in place of this one.
    let beside_an_action = "taiyaku: library proposals --min-score only narrows a listing, so \
                            it cannot be given with --accept, --dismiss, --unaccept or --reopen";
    for (action, id) in [
        ("--accept", &f.open_id),
        ("--dismiss", &f.open_id),
        ("--unaccept", &f.accepted_id),
        ("--reopen", &f.dismissed_id),
    ] {
        for score in ["1", "abc"] {
            f.refused(&[action, id, "--min-score", score], beside_an_action);
        }
    }
    // The refusals made before it keep their own sentences, so the score is
    // judged only once they have passed.
    for (flags, expected) in [
        (
            &[
                "--accept",
                &f.open_id,
                "--dismiss",
                &f.dismissed_id,
                "--min-score",
                "abc",
            ][..],
            "taiyaku: library proposals takes at most one of --accept, --dismiss, --unaccept or \
             --reopen at a time",
        ),
        (
            &["--dismissed", "--accepted", "--min-score", "nan"][..],
            "taiyaku: library proposals takes at most one of --dismissed or --accepted at a time",
        ),
        (
            &["--accepted", "--accept", &f.open_id, "--min-score", "1"][..],
            "taiyaku: library proposals --accepted only lists, so it cannot be given with \
             --accept, --dismiss, --unaccept or --reopen",
        ),
    ] {
        f.refused(flags, expected);
    }

    assert_eq!(
        f.proposals(&["--dismissed", "--min-score", "0"]),
        format!("{}\n", f.dismissed)
    );
    assert_eq!(
        f.proposals(&["--accepted", "--min-score", "0"]),
        format!("{}\n", f.accepted)
    );
}

/// O784: a proposal id is parsed with the checks made before the library opens.
/// An id that is not a whole number is refused for each of the four actions,
/// leaving no database at a fresh `--db` path, nor its directory, and changing
/// no proposal; the refusals made before it keep their own sentences beside a
/// bad id; and an id that parses still reaches the library.
#[test]
fn library_proposals_judges_a_proposal_id_before_the_library_opens() {
    let f = ProposalsLibrary::new("cli-proposals-bad-id");

    for (action, value) in [
        ("--accept", "abc"),
        ("--dismiss", "abc"),
        ("--unaccept", "abc"),
        ("--reopen", "abc"),
        ("--accept", "1.5"),
    ] {
        f.refused(
            &[action, value],
            &format!("taiyaku: `{value}` is not a proposal id (a whole number)"),
        );
    }

    // With the id parsed before these, each would show only as the id's sentence.
    for (flags, expected) in [
        (
            &["--accept", "abc", "--dismiss", &f.dismissed_id][..],
            "taiyaku: library proposals takes at most one of --accept, --dismiss, --unaccept or \
             --reopen at a time",
        ),
        (
            &["--accepted", "--unaccept", "abc"][..],
            "taiyaku: library proposals --accepted only lists, so it cannot be given with \
             --accept, --dismiss, --unaccept or --reopen",
        ),
        (
            &["--dismissed", "--reopen", "abc"][..],
            "taiyaku: library proposals --dismissed only lists, so it cannot be given with \
             --accept, --dismiss, --unaccept or --reopen",
        ),
        (
            &["--accept", "abc", "--min-score", "1"][..],
            "taiyaku: library proposals --min-score only narrows a listing, so it cannot be \
             given with --accept, --dismiss, --unaccept or --reopen",
        ),
    ] {
        f.refused(flags, expected);
    }
    // `refused` names a `--db` path, so a `--db` with none is run by hand.
    let run = taiyaku()
        .args(["library", "proposals", "--accept", "abc", "--db"])
        .output()
        .expect("the binary runs");
    assert_eq!(run.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&run.stdout),
        "",
        "a refusal prints nothing on stdout"
    );
    assert_eq!(
        String::from_utf8_lossy(&run.stderr),
        "taiyaku: --db needs a path, and nothing followed it\n"
    );

    // The id parsed early is the one each branch acts on: the setup's
    // `--accept` and `--dismiss` reach theirs, and these reach the other two.
    assert_eq!(
        f.proposals(&["--unaccept", &f.accepted_id]),
        format!(
            "un-accepted proposal {}, and removed the rule it had written\n\
             {LISTED_AFTER_A_SCAN}\n",
            f.accepted_id
        )
    );
    assert_eq!(
        f.proposals(&["--reopen", &f.dismissed_id]),
        format!("reopened proposal {}\n", f.dismissed_id)
    );
    assert_eq!(
        f.proposals(&["--accepted"]),
        "no accepted proposals at or above score 0\n"
    );
    assert_eq!(
        f.proposals(&["--dismissed"]),
        "no dismissed proposals at or above score 0\n"
    );
    assert_eq!(
        f.proposals(&[]),
        f.open_listing,
        "the un-accepted and the reopened proposal list as the scan first listed them"
    );
}

/// Two directories of one library, scanned and derived through the binary:
/// `Volumes` under the edition key `en` holds Oshi no Ko volumes 1 and 2, and
/// `Raw` under `ja` the same two spelled Oshinoko, each on a work of its own.
/// The two files of each volume are an open align suggestion. Its pair and its
/// fingerprints are written by SQL, as only a server's match pass writes them.
struct AlignLibrary {
    tree: TempDir,
    _db_dir: TempDir,
    db: String,
    /// Volume 1's suggestion, at V 0.74, and volume 2's, at 0.65.
    volumes: [AlignVolume; 2],
}

/// One volume's suggestion in an [`AlignLibrary`].
struct AlignVolume {
    /// The id a decision names it by, `m` and its row's.
    id: String,
    pair: i64,
    /// Its line while its files are apart.
    line: String,
    /// Its line once the raw has joined the English volume's work.
    joined: String,
    /// The line an accept prints for the raw, the one file it moves.
    moves: String,
}

impl AlignLibrary {
    fn new(name: &str) -> Self {
        let tree = TempDir::new(name);
        let db_dir = TempDir::new(&format!("{name}-db"));
        let db = db_path(&db_dir);
        for (dir, series, key, kind, seed) in [
            ("Volumes", "Oshi no Ko", "en", "official", 10),
            ("Raw", "Oshinoko", "ja", "raw", 50),
        ] {
            for n in 1..=2 {
                let volume = tree.join(dir).join(series).join(format!("v{n:02}"));
                std::fs::create_dir_all(&volume).expect("mkdir volume");
                let _ = cbz_pages(&volume, &format!("{series} v{n:02}.cbz"), 3, seed + n * 10);
            }
            let dir = tree.join(dir);
            taiyaku_stdout(&[
                "library",
                "scan",
                "--add",
                dir.to_str().expect("a utf-8 temp path"),
                "--library",
                "Manga",
                "--no-derive",
                "--db",
                &db,
            ]);
            let keyed = rusqlite::Connection::open(&db)
                .expect("open the same database taiyaku wrote")
                .execute(
                    "UPDATE root SET edition_key = ?2, default_kind = ?3, default_language = ?2
                      WHERE path = ?1",
                    rusqlite::params![dir.canonicalize().expect("canonical").to_str(), key, kind],
                )
                .expect("keys the directory");
            assert_eq!(keyed, 1, "one directory keyed {key}");
        }
        taiyaku_stdout(&["library", "derive", "--db", &db]);
        let volumes = [(1, 0.74), (2, 0.65)].map(|(n, v)| AlignVolume::new(&db, n, v));
        let library = Self {
            tree,
            _db_dir: db_dir,
            db,
            volumes,
        };
        assert_eq!(
            library.proposals(&["--align"]),
            format!("{}\n{}\n", library.volumes[0].line, library.volumes[1].line),
            "the fixture: both open, the higher V first"
        );
        library
    }

    fn conn(&self) -> rusqlite::Connection {
        rusqlite::Connection::open(&self.db).expect("open the same database taiyaku wrote")
    }

    /// `taiyaku library proposals` with `extra`, which must succeed; its stdout.
    fn proposals(&self, extra: &[&str]) -> String {
        let mut args = vec!["library", "proposals"];
        args.extend_from_slice(extra);
        args.extend_from_slice(&["--db", self.db.as_str()]);
        taiyaku_stdout(&args)
    }

    /// `taiyaku library proposals` with `flags` exits 1 with nothing on stdout and
    /// `why` as all it says after naming the database, and changes no decision.
    fn refused(&self, flags: &[&str], why: &str) {
        let before = self.decisions();
        let run = taiyaku()
            .args(["library", "proposals"])
            .args(flags)
            .args(["--db", self.db.as_str()])
            .output()
            .expect("the binary runs");
        assert_eq!(
            (
                run.status.code(),
                String::from_utf8_lossy(&run.stdout).as_ref(),
                String::from_utf8_lossy(&run.stderr).as_ref(),
            ),
            (
                Some(1),
                "",
                format!("taiyaku: library database at {}\ntaiyaku: {why}\n", self.db).as_str()
            ),
            "{flags:?}"
        );
        assert_eq!(self.decisions(), before, "{flags:?} decided nothing");
    }

    fn derive(&self) {
        taiyaku_stdout(&["library", "derive", "--db", &self.db]);
    }

    /// Each pair's decision, volume 1's first.
    fn decisions(&self) -> [Option<String>; 2] {
        let conn = self.conn();
        [0, 1].map(|n| {
            conn.query_row(
                "SELECT decision FROM content_match WHERE id = ?1",
                [self.volumes[n].pair],
                |r| r.get(0),
            )
            .expect("reads the decision")
        })
    }

    /// How many works the library holds: four while the two volumes are
    /// apart from their originals, one fewer for each raw that joined.
    fn works(&self) -> i64 {
        self.conn()
            .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
            .expect("counts the works")
    }

    /// The library updates asked for, which a server would run.
    fn updates_asked(&self) -> i64 {
        self.conn()
            .query_row("SELECT requested FROM proposal_processing", [], |r| {
                r.get(0)
            })
            .expect("reads the updates asked for")
    }
}

impl AlignVolume {
    /// The suggestion for volume `n`, its pair stored at `v`.
    fn new(db: &str, n: u32, v: f64) -> Self {
        let conn = rusqlite::Connection::open(db).expect("open the same database taiyaku wrote");
        let file = |series: &str| -> (String, String) {
            conn.query_row(
                "SELECT m.sha256, m.path FROM member m WHERE m.path LIKE ?1",
                [format!("%/{series} v{n:02}.cbz")],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap_or_else(|e| panic!("{series} volume {n}: {e}"))
        };
        let (english, _) = file("Oshi no Ko");
        let (raw, raw_path) = file("Oshinoko");
        for sha256 in [&english, &raw] {
            conn.execute(
                "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
                 VALUES (?1, 1, 'whole', 3, x'00')",
                [sha256],
            )
            .expect("stores the fingerprint");
        }
        conn.execute(
            "INSERT INTO content_match (sha_a, sha_b, v, long_paired, a_slots, b_slots,
                                        a_pages, b_pages, runs)
             VALUES (min(?1, ?2), max(?1, ?2), ?3, 3, 3, 3, 3, 3, '[]')",
            rusqlite::params![english, raw, v],
        )
        .expect("stores the pair");
        let pair = conn.last_insert_rowid();
        // The smaller digest is side a, which a line names first.
        let line = |raw_series: &str| {
            let english_side = format!("Oshi no Ko v{n:02} (en)");
            let raw_side = format!("{raw_series} v{n:02} (ja)");
            let (a, b) = if english < raw {
                (english_side, raw_side)
            } else {
                (raw_side, english_side)
            };
            format!("m{pair} [align volume] V={v:.2}: {a} ⇄ {b}")
        };
        Self {
            id: format!("m{pair}"),
            pair,
            line: line("Oshinoko"),
            joined: line("Oshi no Ko"),
            moves: format!(
                "  {raw_path}: Oshinoko / oshinoko-v{n:02} / ja -> \
                 Oshi no Ko / oshi-no-ko-v{n:02} / ja"
            ),
        }
    }
}

/// Accepting an align suggestion prints what it moves, asks no
/// server for an update and moves nothing itself; `library derive` joins the
/// files. Volume 2's is accepted before any derive has applied volume 1's, and
/// names its own move alone.
#[test]
fn library_proposals_align_accepts_and_derive_joins() {
    let f = AlignLibrary::new("cli-align-accept");
    let [one, two] = &f.volumes;
    let asked = f.updates_asked();

    for volume in [one, two] {
        assert_eq!(
            f.proposals(&["--accept", &volume.id]),
            format!(
                "accepting align suggestion {} moves:\n{}\n\
                 accepted align suggestion {}; run taiyaku library derive to apply it\n",
                volume.id, volume.moves, volume.id
            )
        );
        if volume.pair == one.pair {
            assert_eq!(f.proposals(&["--align"]), format!("{}\n", two.line));
            assert_eq!(
                f.proposals(&["--align", "--accepted"]),
                format!("{} · not in effect\n", one.line)
            );
        }
    }
    assert_eq!(f.works(), 4, "an accept moves nothing by itself");
    assert_eq!(f.updates_asked(), asked, "an accept asks for no update");

    f.derive();

    assert_eq!(f.works(), 2, "each raw joined its English volume");
    assert_eq!(f.proposals(&["--align"]), "no open align suggestions\n");
    // Sorted, as the two can be accepted in one second or in two.
    let accepted = f.proposals(&["--align", "--accepted"]);
    let mut listed: Vec<&str> = accepted.lines().collect();
    listed.sort_unstable();
    assert_eq!(
        listed,
        [one, two].map(|volume| format!("{} · in effect", volume.joined))
    );
}

/// A library at `db` of the directory `tree`, holding `files`, each scanned as it
/// arrives and read for matching. "- Korean", "- French" and "- Raw" in a name give
/// the file an edition key.
fn library_keyed_by_name(tree: &TempDir, db: &str, files: &[&str]) -> rusqlite::Connection {
    let dir = tree.to_str().expect("a utf-8 temp path");
    taiyaku_stdout(&[
        "library",
        "scan",
        "--add",
        dir,
        "--library",
        "Comics",
        "--db",
        db,
    ]);
    let conn = rusqlite::Connection::open(db).expect("open the same database taiyaku wrote");
    conn.execute_batch(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key) VALUES
         (100, 'regex', '- Korean', 'name', 'ko'), (100, 'regex', '- French', 'name', 'fr'),
         (100, 'regex', '- Raw', 'name', 'ja')",
    )
    .expect("keys the files by name");
    for (seed, name) in (1u32..).map(|n| n * 10).zip(files) {
        let title = tree.join(name.split(" v").next().expect("a title"));
        std::fs::create_dir_all(&title).expect("mkdir title");
        let _ = cbz_pages(&title, name, 3, seed);
        taiyaku_stdout(&["library", "scan", "--db", db]);
    }
    conn.execute(
        "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
         SELECT sha256, 1, 'whole', 3, x'00' FROM member",
        [],
    )
    .expect("stores the fingerprints");
    conn
}

/// Stores the files `names` name as a pair at `v`. Answers the id a decision names
/// it by.
fn paired_by_name(conn: &rusqlite::Connection, names: [&str; 2], v: f64) -> String {
    let [one, two] = names.map(|name| -> String {
        conn.query_row(
            "SELECT sha256 FROM member WHERE path LIKE ?1",
            [format!("%/{name}.cbz")],
            |r| r.get(0),
        )
        .expect(name)
    });
    conn.execute(
        "INSERT INTO content_match (sha_a, sha_b, v, long_paired, a_slots, b_slots,
                                    a_pages, b_pages, runs)
         VALUES (min(?1, ?2), max(?1, ?2), ?3, 3, 3, 3, 3, 3, '[]')",
        rusqlite::params![one, two, v],
    )
    .expect("stores the pair");
    format!("m{}", conn.last_insert_rowid())
}

/// The Korean edition of a volume joins another volume, and the English one, whose
/// key is taken there, gets a work of its own (O1044): the accept names the volume
/// they left where a reader has a place in it, and is silent else.
#[test]
fn library_proposals_align_accept_names_a_volume_left_with_places() {
    let tree = TempDir::new("cli-align-stranded");
    let db_dir = TempDir::new("cli-align-stranded-db");
    let db = db_path(&db_dir);
    let files = [
        "Foo v03 - Korean.cbz",
        "Foobar v02 - Korean.cbz",
        "Foobar v02.cbz",
        "Foobar v01 - French.cbz",
        "Foo v01.cbz",
    ];
    let conn = library_keyed_by_name(&tree, &db, &files);
    conn.execute_batch("INSERT INTO user (name, password_hash, role) VALUES ('bob', '!', 'user')")
        .expect("adds bob");
    paired_by_name(&conn, ["Foobar v01 - French", "Foo v01"], 0.89);
    taiyaku_stdout(&["library", "derive", "--db", &db]);
    let id = paired_by_name(&conn, ["Foobar v02 - Korean", "Foo v01"], 0.70);
    let line = format!(
        "\n  places or notes saved in Foo v02 then open nothing; --unaccept {id}, once applied, \
             usually brings them back\naccepted align suggestion {id}; "
    );

    let said = taiyaku_stdout(&["library", "proposals", "--accept", &id, "--db", &db]);
    assert!(!said.contains("open nothing"), "nobody reads it: {said}");
    taiyaku_stdout(&["library", "proposals", "--unaccept", &id, "--db", &db]);
    let saved = conn
        .execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, at_sha256, at_nth, at_page)
             SELECT (SELECT id FROM user WHERE name = 'bob'), e.work_id, e.key, 1, m.sha256, 0, 1
               FROM edition e JOIN member m ON m.edition_id = e.id
              WHERE m.path LIKE '%/Foobar v02%'",
            [],
        )
        .expect("a place in each edition of the volume");
    assert_eq!(saved, 2, "the fixture");

    let said = taiyaku_stdout(&["library", "proposals", "--accept", &id, "--db", &db]);
    assert!(said.contains(&line), "{said}");
}

/// Accepted beside the pair at the bar, this one would have every later derive undo
/// the last (O1040), so the accept is refused and the pair stays open.
#[test]
fn library_proposals_align_refuses_an_accept_whose_files_would_not_stay() {
    let tree = TempDir::new("cli-align-turns");
    let db_dir = TempDir::new("cli-align-turns-db");
    let db = db_path(&db_dir);
    let files = [
        "Foobaz v03.cbz",
        "Foobar v03 - French.cbz",
        "Foobar v03 - Raw.cbz",
        "Foobar v02 - Raw.cbz",
    ];
    let conn = library_keyed_by_name(&tree, &db, &files);
    paired_by_name(&conn, ["Foobaz v03", "Foobar v03 - French"], 0.91);
    taiyaku_stdout(&["library", "derive", "--db", &db]);
    let id = paired_by_name(&conn, ["Foobar v03 - French", "Foobar v02 - Raw"], 0.70);

    let run = taiyaku()
        .args(["library", "proposals", "--accept", &id, "--db", &db])
        .output()
        .expect("the binary runs");

    assert_eq!(run.status.code(), Some(1));
    assert_eq!(String::from_utf8_lossy(&run.stdout), "");
    let said = String::from_utf8_lossy(&run.stderr);
    let why = format!(
        "taiyaku: align suggestion {id} is not accepted: \
         it would make library updates keep moving these files\n"
    );
    assert!(said.ends_with(&why), "{said}");
    let decided: i64 = conn
        .query_row(
            "SELECT count(*) FROM content_match WHERE decision IS NOT NULL",
            [],
            |r| r.get(0),
        )
        .expect("counts the decisions");
    assert_eq!(decided, 0);
}

/// Un-accepting an align suggestion leaves the library as it is and asks no
/// server for an update; `library derive` puts the raw back where its name puts
/// it, and the suggestion is open again as it was first listed.
#[test]
fn library_proposals_align_unaccept_then_derive_puts_it_back() {
    let f = AlignLibrary::new("cli-align-unaccept");
    let [one, two] = &f.volumes;
    f.proposals(&["--accept", &one.id]);
    f.derive();
    assert_eq!(f.works(), 3, "the fixture: volume 1's raw joined");
    let asked = f.updates_asked();

    assert_eq!(
        f.proposals(&["--unaccept", &one.id]),
        format!(
            "un-accepted align suggestion {}; run taiyaku library derive to apply it\n",
            one.id
        )
    );
    assert_eq!(f.works(), 3, "an un-accept moves nothing by itself");
    assert_eq!(f.updates_asked(), asked, "an un-accept asks for no update");

    f.derive();

    assert_eq!(f.works(), 4, "the raw is on a work of its own again");
    assert_eq!(
        f.proposals(&["--align"]),
        format!("{}\n{}\n", one.line, two.line)
    );
    assert_eq!(
        f.proposals(&["--align", "--accepted"]),
        "no accepted align suggestions\n"
    );
}

/// The open proposals end with a count of the open align suggestions, under an
/// empty inbox, under a proposal and whatever `--min-score` leaves out, so the
/// command's inbox hides nothing. The other listings and an inbox with no open
/// suggestion say nothing of them.
#[test]
fn library_proposals_ends_with_the_open_suggestion_count() {
    let f = AlignLibrary::new("cli-align-count");
    let [one, two] = &f.volumes;
    let empty = "no open proposals at or above score 0\n";
    assert_eq!(
        f.proposals(&[]),
        format!("{empty}2 open align suggestion(s); list them with --align\n")
    );

    for edition in ["Spy x Family", "Spy x Family - Full Color Edition"] {
        let name = format!("{edition} - v01");
        let volume = f.tree.join("Volumes").join(edition).join(&name);
        std::fs::create_dir_all(&volume).expect("mkdir volume");
        std::fs::write(volume.join("000.jpg"), name).expect("write page");
    }
    taiyaku_stdout(&["library", "scan", "--db", &f.db]);
    f.proposals(&["--dismiss", &two.id]);
    let inbox = f.proposals(&[]);
    let lines: Vec<&str> = inbox.lines().collect();
    assert_eq!(lines.len(), 2, "one proposal, then the count: {inbox}");
    assert!(lines[0].contains("Spy x Family"), "{inbox}");
    assert_eq!(
        lines[1],
        "1 open align suggestion(s); list them with --align"
    );
    assert_eq!(
        f.proposals(&["--min-score", "1000"]),
        "no open proposals at or above score 1000\n\
         1 open align suggestion(s); list them with --align\n"
    );
    for listing in ["--accepted", "--dismissed"] {
        assert_eq!(
            f.proposals(&[listing]),
            format!("no {} proposals at or above score 0\n", &listing[2..])
        );
    }

    f.proposals(&["--dismiss", &one.id]);
    assert_eq!(
        f.proposals(&[]),
        format!("{}\n", lines[0]),
        "no suggestion is open"
    );
}

/// An accept that would move nothing is refused with the preview's reason, as
/// a terminal has no disabled button to show, and the suggestion stays open,
/// its line saying the accept cannot apply: here a rule's literal `set_series`
/// holds the originals where they are. The dismissed listing says nothing of it.
#[test]
fn library_proposals_refuses_an_accept_that_changes_nothing() {
    let f = AlignLibrary::new("cli-align-inert");
    let [one, two] = &f.volumes;
    f.conn()
        .execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
             VALUES (99, 'prefix', 'Oshinoko/', 'path', 'Oshinoko')",
            [],
        )
        .expect("adds the rule");

    f.refused(
        &["--accept", &one.id],
        &format!(
            "align suggestion {} would change nothing in the library as it is: \
             a file is held where it is by a rule's literal set_series",
            one.id
        ),
    );

    let held = " · cannot apply: held by a rule";
    assert_eq!(
        f.proposals(&["--align"]),
        format!("{}{held}\n{}{held}\n", one.line, two.line)
    );
    f.proposals(&["--dismiss", &one.id]);
    assert_eq!(
        f.proposals(&["--align", "--dismissed"]),
        format!("{}\n", one.line)
    );
}

/// Dismissing an align suggestion takes it off the open listing and puts it on
/// the dismissed one, whose id `--reopen` takes back. Neither moves a file or
/// asks for an update.
#[test]
fn library_proposals_align_dismissed_lists_what_reopen_takes() {
    let f = AlignLibrary::new("cli-align-dismiss");
    let [one, two] = &f.volumes;
    let asked = f.updates_asked();
    let nothing_dismissed = "no dismissed align suggestions\n";
    assert_eq!(f.proposals(&["--align", "--dismissed"]), nothing_dismissed);

    assert_eq!(
        f.proposals(&["--dismiss", &one.id]),
        format!("dismissed align suggestion {}\n", one.id)
    );
    assert_eq!(f.proposals(&["--align"]), format!("{}\n", two.line));
    assert_eq!(
        f.proposals(&["--align", "--dismissed"]),
        format!("{}\n", one.line)
    );

    assert_eq!(
        f.proposals(&["--reopen", &one.id]),
        format!("reopened align suggestion {}\n", one.id)
    );
    assert_eq!(
        f.proposals(&["--align"]),
        format!("{}\n{}\n", one.line, two.line)
    );
    assert_eq!(f.proposals(&["--align", "--dismissed"]), nothing_dismissed);
    assert_eq!((f.works(), f.updates_asked()), (4, asked));
    assert!(
        taiyaku_stdout(&["--help"])
            .contains("taiyaku library proposals --align [--dismissed | --accepted]"),
        "the usage advertises the listing"
    );
}

/// A decision the library refuses exits 1 with the library's own sentence.
/// For an accept that is the sentence whatever a preview would find: a pair
/// already accepted, dismissed, split or off the open list moves nothing
/// either, and "would change nothing" would be untrue of the first.
#[test]
fn library_proposals_align_refusals_are_the_librarys_own_sentences() {
    let f = AlignLibrary::new("cli-align-refusals");
    let [one, two] = &f.volumes;
    let refused = |action: &str, why: &str| {
        f.refused(&[action, &one.id], &format!("pair {} {why}", one.pair));
    };

    refused("--unaccept", "is not accepted");
    refused("--reopen", "is not dismissed");

    f.proposals(&["--accept", &one.id]);
    refused("--accept", "is already accepted");
    refused("--dismiss", "is already accepted");
    f.derive();
    refused("--accept", "is already accepted");
    f.proposals(&["--unaccept", &one.id]);
    refused("--accept", "is not an open align suggestion now");
    f.derive();

    f.proposals(&["--dismiss", &one.id]);
    refused("--accept", "is already dismissed");
    f.proposals(&["--reopen", &one.id]);

    f.conn()
        .execute(
            "UPDATE content_match SET state = 'split' WHERE id = ?1",
            [one.pair],
        )
        .expect("splits the pair");
    for action in ["--accept", "--unaccept", "--dismiss", "--reopen"] {
        refused(action, "is kept apart by a Split; undo the Split first");
        let none = two.pair + 1;
        f.refused(
            &[action, &format!("m{none}")],
            &format!("there is no pair {none}"),
        );
    }
}

/// O51: an accept's preview derives the whole library and rolls it back, so it
/// waits for another derive as `library derive` does, in the same words.
#[test]
fn library_proposals_accept_waits_for_another_derive_and_says_so() {
    let f = AlignLibrary::new("cli-align-waits");
    let elsewhere =
        taiyaku_library::Library::open(Path::new(&f.db)).expect("another process's connection");
    let held = elsewhere
        .derive_lease(taiyaku_library::lease::Wait::No)
        .expect("takes the lease")
        .expect("the lease is free");

    let (mut accept, said) = spawned_until_waiting(&[
        "library",
        "proposals",
        "--accept",
        &f.volumes[0].id,
        "--db",
        &f.db,
    ]);
    let said_it = said
        .last()
        .is_some_and(|line| line == WAITING_FOR_THE_LEASE);
    std::thread::sleep(std::time::Duration::from_millis(500));
    let still_running = accept.try_wait().expect("asks after the accept").is_none();
    let undecided = f.decisions()[0].is_none();

    drop(held);
    let ended = accept.wait().expect("the accept ends");
    assert_eq!(
        (said_it, still_running, undecided, ended.success()),
        (true, true, true, true),
        "says it waits, still waits 500 ms on with nothing decided, succeeds once the lease is \
         free: {said:?}"
    );
    assert_eq!(f.decisions()[0].as_deref(), Some("accepted"));
}

/// A refused `--unaccept` or `--dismiss` **exits 1 with the library's own
/// sentence** on stderr, and prints no success line.
///
/// Pinned at the binary (O70): `proposals::unaccept` and `proposals::dismiss`
/// answer a refusal as `Ok(Offer::Refused(why))`, so this command turns it
/// into the `Err(String)` that `main` prints as `taiyaku: {message}` before
/// exiting 1. An arm that printed the success line instead, or reworded the
/// sentence on the way, is a changed exit code or a changed message, and the
/// exact line is what tells.
#[test]
fn library_proposals_refusals_exit_one_with_the_librarys_own_sentence() {
    let dir = TempDir::new("cli-proposals-refusals");
    let base = dir
        .join("Go-Toubun no Hanayome")
        .join("Go-Toubun no Hanayome - v01");
    let colour = dir
        .join("Go-Toubun no Hanayome - Full Color Edition")
        .join("Go-Toubun no Hanayome - Full Color Edition - v01");
    std::fs::create_dir_all(&base).expect("mkdir base");
    std::fs::create_dir_all(&colour).expect("mkdir colour");
    std::fs::write(base.join("000.jpg"), b"base page").expect("write base page");
    std::fs::write(colour.join("000.jpg"), b"colour page").expect("write colour page");
    let db_dir = TempDir::new("cli-proposals-refusals");
    let db = db_path(&db_dir);

    let scan_out = taiyaku_output(&[
        "library",
        "scan",
        "--add",
        dir.to_str().unwrap(),
        "--db",
        &db,
    ]);
    assert!(scan_out.contains("; 1 proposal(s) raised"), "{scan_out}");
    let list_out = taiyaku_output(&["library", "proposals", "--db", &db]);
    let id: &str = list_out
        .split_whitespace()
        .next()
        .expect("the listing's first token is the proposal id");

    // Never accepted, so there is nothing to un-accept.
    let run = taiyaku()
        .args(["library", "proposals", "--unaccept", id, "--db", &db])
        .output()
        .expect("the binary runs");
    let stdout = String::from_utf8_lossy(&run.stdout);
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert_eq!(run.status.code(), Some(1), "a refusal is a failing exit");
    let expected = format!("taiyaku: proposal {id} has no accepted rule to remove");
    assert!(
        stderr.lines().any(|line| line == expected),
        "the library's sentence, unreworded, on its own line: {stderr}"
    );
    assert!(!stdout.contains("un-accepted"), "{stdout}");

    let accept_out = taiyaku_output(&["library", "proposals", "--accept", id, "--db", &db]);
    assert!(accept_out.contains("accepted proposal"), "{accept_out}");

    // Accepted, so a dismiss is refused rather than orphaning the rule.
    let run = taiyaku()
        .args(["library", "proposals", "--dismiss", id, "--db", &db])
        .output()
        .expect("the binary runs");
    let stdout = String::from_utf8_lossy(&run.stdout);
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert_eq!(run.status.code(), Some(1), "a refusal is a failing exit");
    let expected = format!("taiyaku: proposal {id} is accepted — un-accept it first, then dismiss");
    assert!(
        stderr.lines().any(|line| line == expected),
        "the library's sentence, unreworded, on its own line: {stderr}"
    );
    assert!(!stdout.contains("dismissed proposal"), "{stdout}");

    // And accepted, so a reopen (O72) is refused too, pointing at un-accepting.
    let run = taiyaku()
        .args(["library", "proposals", "--reopen", id, "--db", &db])
        .output()
        .expect("the binary runs");
    let stdout = String::from_utf8_lossy(&run.stdout);
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert_eq!(run.status.code(), Some(1), "a refusal is a failing exit");
    let expected = format!(
        "taiyaku: proposal {id} is accepted, not dismissed — un-accepting it is what reopens it"
    );
    assert!(
        stderr.lines().any(|line| line == expected),
        "the library's sentence, unreworded, on its own line: {stderr}"
    );
    assert!(!stdout.contains("reopened proposal"), "{stdout}");
}

/// What an un-accept and an import both say of a proposal they open again: its
/// rule is gone, but its books stay where the rule put them until a derive.
const LISTED_AFTER_A_SCAN: &str =
    "  if a rule had already moved books, its proposal is listed again after the next scan";

/// **`if !reopened.is_empty()`, not `if reopened.is_empty()`.** An import
/// that orphans an accepted proposal's rule must say so; `library.rs`'s own
/// unit tests call `rules` directly and this crate has no stdout-capturing
/// helper (deliberately, per the note below), so the only place this line
/// is reachable at all is through the real binary.
///
/// Builds the same one-proposal fixture
/// `library_proposals_lists_and_accepts_over_real_stdout` does, accepts it —
/// which writes a rule after the six seeded defaults — then re-imports a
/// rule document with that rule stripped back out, exactly as replacing the
/// whole set with something that no longer mentions it would leave behind.
/// `import_json`'s own `reopen_orphaned_accepts` must then find the accepted
/// proposal's `created_rule_id` pointing at a row that no longer exists and
/// reopen it — and the CLI must print that it did.
#[test]
fn library_rules_import_reports_a_proposal_that_lost_its_accepted_rule() {
    let dir = TempDir::new("cli-rules-reopen");
    let base = dir
        .join("Go-Toubun no Hanayome")
        .join("Go-Toubun no Hanayome - v01");
    let colour = dir
        .join("Go-Toubun no Hanayome - Full Color Edition")
        .join("Go-Toubun no Hanayome - Full Color Edition - v01");
    std::fs::create_dir_all(&base).expect("mkdir base");
    std::fs::create_dir_all(&colour).expect("mkdir colour");
    std::fs::write(base.join("000.jpg"), b"base page").expect("write base page");
    std::fs::write(colour.join("000.jpg"), b"colour page").expect("write colour page");
    let db_dir = TempDir::new("cli-rules-import-reopen");
    let db = db_path(&db_dir);

    let scan_out = taiyaku_output(&[
        "library",
        "scan",
        "--add",
        dir.to_str().unwrap(),
        "--db",
        &db,
    ]);
    assert!(
        scan_out.contains("; 1 proposal(s) raised"),
        "the scan must have raised the one proposal this test accepts: {scan_out}"
    );

    let list_out = taiyaku_output(&["library", "proposals", "--db", &db]);
    let id: &str = list_out
        .split_whitespace()
        .next()
        .expect("the listing's first token is the proposal id");

    let accept_out = taiyaku_output(&["library", "proposals", "--accept", id, "--db", &db]);
    assert!(accept_out.contains("accepted proposal"), "{accept_out}");

    // Stdout alone, like the note test below: mixing in stderr's
    // "library database at …" line would break the JSON this is fed straight
    // back into.
    let exported = String::from_utf8_lossy(
        &taiyaku()
            .args(["library", "rules", "--db", &db])
            .output()
            .expect("the binary runs")
            .stdout,
    )
    .into_owned();
    let mut rules: Vec<serde_json::Value> =
        serde_json::from_str(&exported).expect("a JSON array of rules");
    let before = rules.len();
    rules.retain(|rule| rule["ordinal"].as_i64().is_some_and(|o| o <= 5));
    assert!(
        rules.len() < before,
        "the accept above must have added a sixth rule for this filter to drop: {exported}"
    );
    let path = db_dir.join("rules.json");
    std::fs::write(&path, serde_json::to_string(&rules).expect("serialises"))
        .expect("write the trimmed rule document");

    let out = taiyaku_output(&[
        "library",
        "rules",
        "--import",
        path.to_str().unwrap(),
        "--db",
        &db,
    ]);
    assert!(
        out.contains(&format!(
            "1 accepted proposal(s) lost the rule they were accepted by and are open again: \
             [{id}]"
        )),
        "the accepted proposal must be reported reopened, not left unmentioned: {out}"
    );
    assert!(
        out.contains(&format!("\n{LISTED_AFTER_A_SCAN}\n")),
        "and that `library proposals` can leave it out until then: {out}"
    );
}

/// **`main.rs`'s call site of `malformed_sibling_warnings`.** The identical
/// loop is duplicated in `serve_work`: `taiyaku serve <sidecar>...` imports
/// every path it is given the same way `library import` does. `serve` never
/// returns on success, so this occupies the address first with a listener of
/// its own: the bind inside `taiyaku_serve::serve` then fails immediately with
/// `AddrInUse`, the process exits instead of blocking forever, and everything
/// printed *before* that bind attempt — including this warning, which fires
/// while importing, well before the network is ever touched — is still on its
/// stderr to read.
#[test]
fn serve_prints_the_malformed_sibling_warning_before_refusing_to_bind() {
    let dir = TempDir::new("cli-serve-malformed-warning");
    let dir = dir
        .canonicalize()
        .expect("canonicalises the fixture directory");
    let sidecar = dir.join("taiyaku.json");
    std::fs::write(
        &sidecar,
        r#"{"taiyaku":1,"work":{"title":"Serve Malformed Sibling","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"ff03","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the fixture");
    std::fs::write(dir.join("taiyaku.notes.json"), "{ this is not valid json")
        .expect("writing the malformed sibling");

    // Bound and held for the rest of this test, so the child process below
    // can never win the race to that address — `taiyaku serve` must fail to
    // bind it, not succeed and block forever.
    let occupied = std::net::TcpListener::bind("127.0.0.1:0").expect("binds an ephemeral port");
    let addr = occupied.local_addr().expect("reads back the bound address");

    let db_dir = TempDir::new("cli-serve-malformed-warning");
    let run = taiyaku()
        .args([
            "serve",
            sidecar.to_str().unwrap(),
            "--db",
            &db_path(&db_dir),
            "--addr",
            &addr.to_string(),
        ])
        .output()
        .expect("the binary runs");

    assert_ne!(
        run.status.code(),
        Some(0),
        "the address is already taken, so this must refuse rather than serve: \
         {}",
        String::from_utf8_lossy(&run.stderr)
    );
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert!(
        stderr.contains(&format!(
            "taiyaku: {}: notes not migrated:",
            sidecar.display()
        )),
        "the reader must be told the sibling was not read before the bind \
         failure ends the process: {stderr}"
    );
    drop(occupied);
}

/// **A rule import stores rules and derives nothing**, so the command has to
/// name the scan that applies them. The whole claim the rule layer makes is
/// that editing a rule re-derives the library without touching the filesystem
/// — which is true, and requires something to call `derive`. A person who has
/// just replaced every rule and seen only a success line would reasonably
/// believe the library already reflects them.
///
/// Driven through the real binary because that is where the line reaches
/// anybody: `library.rs`'s own unit tests call `rules` directly and this
/// crate has no stdout-capturing helper, deliberately.
#[test]
fn library_rules_import_says_a_scan_is_needed_before_the_rules_decide_anything() {
    let db_dir = TempDir::new("cli-rules-import-note");
    let db = db_path(&db_dir);
    // Stdout alone here, not `taiyaku_output`: this document is fed straight
    // back to `--import`, and the "library database at …" note the command
    // writes to stderr would not parse as JSON beside it.
    let run = taiyaku()
        .args(["library", "rules", "--db", &db])
        .output()
        .expect("the binary runs");
    let exported = String::from_utf8_lossy(&run.stdout).into_owned();
    assert!(exported.contains("\"ordinal\""), "{exported}");

    let path = db_dir.join("rules.json");
    std::fs::write(&path, &exported).expect("write the rule document");

    let out = taiyaku_output(&[
        "library",
        "rules",
        "--import",
        path.to_str().unwrap(),
        "--db",
        &db,
    ]);
    assert!(out.contains("imported rules from"), "{out}");
    assert!(
        out.contains("taiyaku library scan"),
        "the command that actually applies them must be named: {out}"
    );
}

/// A bare word given to `library scan` is refused by name rather than
/// ignored — checked here as well as in `library.rs`'s own unit tests
/// because the exit status is what a script sees, and a command that
/// silently ignores its argument exits 0.
#[test]
fn library_scan_refuses_a_bare_path_and_exits_nonzero() {
    let db_dir = TempDir::new("cli-scan-positional");
    let run = taiyaku()
        .args(["library", "scan", "/srv/manga", "--db", &db_path(&db_dir)])
        .output()
        .expect("the binary runs");
    assert!(
        !run.status.success(),
        "a silently ignored argument would exit 0"
    );
    let message = String::from_utf8_lossy(&run.stderr);
    assert!(message.contains("/srv/manga"), "{message}");
    assert!(message.contains("--add"), "{message}");
}

/// A value in `TAIYAKU_TRUSTED_PROXY` that is not an address range is refused
/// before anything binds, and the message names the variable: nothing on the
/// command line was wrong, so a message naming only the value would send a
/// reader hunting through their flags.
///
/// The variable is set on the child's environment and not on this process's,
/// which other tests in the binary share.
#[test]
fn serve_refuses_a_malformed_trusted_proxy_variable_by_name() {
    let dir = TempDir::new("cli-serve-proxy-env");
    let sidecar = fixture(&dir);
    let db_dir = TempDir::new("cli-serve-proxy-env-db");
    let mut child = ServeChild(
        taiyaku()
            .env("TAIYAKU_TRUSTED_PROXY", "nonsense")
            .args([
                "serve",
                &sidecar,
                "--db",
                &db_path(&db_dir),
                "--addr",
                "127.0.0.1:0",
            ])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("the binary runs"),
    );

    // Polled against a deadline: a server that did not refuse would run
    // forever, and that must fail this test rather than hang it. The deadline
    // stays below the runner's own kill so that this message is the one printed.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    let status = loop {
        if let Some(status) = child.try_wait().expect("polls the child") {
            break status;
        }
        if std::time::Instant::now() >= deadline {
            panic!("the server started with a malformed TAIYAKU_TRUSTED_PROXY");
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    let mut stderr = String::new();
    std::io::Read::read_to_string(&mut child.stderr.take().expect("piped"), &mut stderr)
        .expect("reads stderr");

    assert_eq!(status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("TAIYAKU_TRUSTED_PROXY"), "{stderr}");
    assert!(stderr.contains("nonsense"), "{stderr}");
}

/// The running server refuses the old `TAIYAKU_FOLDERS` before it listens,
/// naming the variable to set instead. A valid `--dirs` is given beside it, so
/// the old variable is the only thing wrong and the flag does not excuse it.
///
/// The variable is set on the child's environment and not on this process's,
/// which other tests in the binary share.
#[test]
fn serve_refuses_the_old_dirs_variable_before_it_listens() {
    let dir = TempDir::new("cli-serve-old-dirs-variable");
    let db_dir = TempDir::new("cli-serve-old-dirs-variable-db");
    let from_flag = dir.join("from-flag");
    std::fs::create_dir_all(&from_flag).expect("mkdir");
    let mut child = ServeChild(
        taiyaku()
            .env("TAIYAKU_FOLDERS", dir.join("from-variable"))
            .args([
                "serve",
                "--db",
                &db_path(&db_dir),
                "--addr",
                "127.0.0.1:0",
                "--dirs",
            ])
            .arg(&from_flag)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("the binary runs"),
    );

    // Polled against a deadline for the reason the malformed-proxy test gives.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    let status = loop {
        if let Some(status) = child.try_wait().expect("polls the child") {
            break status;
        }
        if std::time::Instant::now() >= deadline {
            panic!("the server started with TAIYAKU_FOLDERS set");
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    let mut stderr = String::new();
    std::io::Read::read_to_string(&mut child.stderr.take().expect("piped"), &mut stderr)
        .expect("reads stderr");

    assert_eq!(status.code(), Some(1), "{stderr}");
    assert!(stderr.contains("TAIYAKU_FOLDERS"), "{stderr}");
    assert!(stderr.contains("TAIYAKU_DIRS"), "{stderr}");
    assert!(!stderr.contains("listening"), "{stderr}");
}

/// A directory the server was started with that is not there is named on its
/// console before it says it is listening, so a deployer whose share is not
/// mapped sees why the browser is empty. A `TAIYAKU_DIRS` is set on the
/// child's environment (never this process's) and a `--dirs` given beside
/// it: the flag replaces the variable, so only the flag's directory is in use.
#[cfg(unix)]
#[test]
fn serve_says_which_dirs_it_cannot_browse() {
    use std::io::{BufRead, BufReader};
    use std::process::Stdio;
    use std::time::{Duration, Instant};

    let dir = TempDir::new("cli-serve-dirs");
    let db_dir = TempDir::new("cli-serve-dirs-db");
    let cache = TempDir::new("cli-serve-dirs-cache");
    let from_variable = dir.join("unmapped-variable");
    let from_flag = dir.join("unmapped-flag");

    let mut child = ServeChild(
        taiyaku()
            .env("TAIYAKU_DIRS", &from_variable)
            .args([
                "serve",
                "--db",
                &db_path(&db_dir),
                "--cache",
                cache.to_str().expect("a utf-8 temp path"),
                "--addr",
                "127.0.0.1:0",
                "--dirs",
            ])
            .arg(&from_flag)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("the binary runs"),
    );
    let stderr = child.stderr.take().expect("stderr is piped");
    let (said, heard) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if said.send(line).is_err() {
                break;
            }
        }
    });
    let started = Instant::now();
    let mut seen = Vec::new();
    loop {
        let left = Duration::from_secs(20).saturating_sub(started.elapsed());
        match heard.recv_timeout(left) {
            Ok(line) => {
                let listening = line.contains("listening");
                seen.push(line);
                if listening {
                    break;
                }
            }
            Err(_) => panic!("the server never said it was listening: {seen:?}"),
        }
    }

    let said_of = |path: &std::path::Path| {
        seen.iter()
            .filter(|line| line.contains(&path.display().to_string()))
            .count()
    };
    assert_eq!(said_of(&from_flag), 1, "{seen:?}");
    assert_eq!(
        said_of(&from_variable),
        0,
        "a flag replaces the variable, so the variable's directory is not in use: {seen:?}"
    );
}

/// O186: a live server marks the scans an earlier process cut during their
/// derive, or while they waited, before it says it is listening, and so
/// before it starts the scheduler, whose first batch the rewrite would
/// otherwise reach. One process's stderr is the only place the two are seen
/// in order.
///
/// The cut directories are Off, so no scan of the server's own touches them.
#[cfg(unix)]
#[test]
fn serve_marks_cut_derives_interrupted_before_it_says_it_is_listening() {
    use std::io::{BufRead, BufReader};
    use std::process::Stdio;
    use std::time::{Duration, Instant};

    let dir = TempDir::new("cli-serve-cut-derive");
    let waited = TempDir::new("cli-serve-cut-wait");
    let db_dir = TempDir::new("cli-serve-cut-derive-db");
    let cache = TempDir::new("cli-serve-cut-derive-cache");
    let db = db_path(&db_dir);
    {
        let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
        let conn = library.conn();
        for (path, word) in [(&dir, "deriving"), (&waited, "waiting")] {
            let root = taiyaku_library::scan::add_root(&conn, path).expect("adds the directory");
            conn.execute(
                "UPDATE root SET last_scan_status = ?2, scan_interval_secs = 0 WHERE id = ?1",
                rusqlite::params![root.id, word],
            )
            .expect("leaves it cut while it waited or derived, and Off");
        }
    }
    let mut child = ServeChild(
        taiyaku()
            .args([
                "serve",
                "--db",
                &db,
                "--cache",
                cache.to_str().expect("a utf-8 temp path"),
                "--addr",
                "127.0.0.1:0",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("the binary runs"),
    );
    let stderr = child.stderr.take().expect("stderr is piped");
    let (said, heard) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if said.send(line).is_err() {
                break;
            }
        }
    });
    let started = Instant::now();
    let mut seen = Vec::new();
    loop {
        let left = Duration::from_secs(20).saturating_sub(started.elapsed());
        match heard.recv_timeout(left) {
            Ok(line) => {
                let listening = line.contains("listening");
                seen.push(line);
                if listening {
                    break;
                }
            }
            Err(_) => panic!("the server never said it was listening: {seen:?}"),
        }
    }

    assert!(
        seen.iter().any(|line| line
            == "marked 2 directory scan(s) cut while waiting or deriving as interrupted"),
        "the rewrite is said before the server listens: {seen:?}"
    );
}

/// O456, the owner's ruling C, the backstop: a server whose store holds a
/// directory that earlier starts took up its cut scan as many times as they
/// will, none of them ending, pauses it as its scheduler starts, and says
/// which directory on stderr and why. The directory beside it, cut once, is
/// not paused.
#[cfg(unix)]
#[test]
fn serve_pauses_a_directory_whose_cut_scan_was_taken_up_too_often_and_says_so() {
    let given_up = TempDir::new("cli-serve-given-up");
    let cut_once = TempDir::new("cli-serve-cut-once");
    let db_dir = TempDir::new("cli-serve-given-up-db");
    let cache = TempDir::new("cli-serve-given-up-cache");
    let db = db_path(&db_dir);
    let roots = roots_set(
        &db,
        &[
            (
                &given_up,
                format!(
                    "scan_held_at = datetime('now'), scan_take_ups = {}",
                    taiyaku_library::schedule::TAKE_UPS
                ),
            ),
            (&cut_once, "scan_held_at = datetime('now')".to_string()),
        ],
    );
    let wanted = format!(
        "taiyaku: paused {} until Scan is pressed: {} starts took up a cut scan of it and none \
         of them ended",
        roots[0].1.display(),
        taiyaku_library::schedule::TAKE_UPS
    );

    let seen = serve_until_it_says(&db, &cache, &wanted);

    assert_eq!(
        paused_of(&db, &roots),
        [true, false],
        "(taken up too often, cut once)"
    );
    assert_eq!(
        seen.iter()
            .filter(|line| line.starts_with("taiyaku: paused "))
            .count(),
        1,
        "one line, for the one directory paused: {seen:?}"
    );
}

/// O456, the owner's choice to pin the pause to one directory: a server
/// whose store marks that the last process ended while a scan read the
/// files of b, one short of [`taiyaku_library::schedule::CUT_READS`] times,
/// counts that read before it listens and says so, then pauses b
/// alone as its scheduler starts and says why. a, held by the same cut job
/// and taken up once, is not paused.
#[cfg(unix)]
#[test]
fn serve_counts_a_read_its_last_end_cut_and_pauses_that_directory_alone_at_the_limit() {
    let a = TempDir::new("cli-serve-held-a");
    let b = TempDir::new("cli-serve-read-b");
    let db_dir = TempDir::new("cli-serve-read-db");
    let cache = TempDir::new("cli-serve-read-cache");
    let db = db_path(&db_dir);
    let roots = roots_set(
        &db,
        &[
            (
                &a,
                "scan_held_at = datetime('now'), scan_take_ups = 1".to_string(),
            ),
            (
                &b,
                format!(
                    "scan_reading_at = datetime('now'), scan_cut_reads = {}",
                    taiyaku_library::schedule::CUT_READS - 1
                ),
            ),
        ],
    );
    let counted = format!(
        "taiyaku: the server ended while a scan read the files of {}: {} time(s) counted; at {} \
         the scan is paused until Scan is pressed",
        roots[1].1.display(),
        taiyaku_library::schedule::CUT_READS,
        taiyaku_library::schedule::CUT_READS
    );
    let wanted = format!(
        "taiyaku: paused {} until Scan is pressed: the server ended {} times while a scan read \
         its files",
        roots[1].1.display(),
        taiyaku_library::schedule::CUT_READS
    );

    let seen = serve_until_it_says(&db, &cache, &wanted);

    let listening = seen.iter().position(|line| line.contains(" listening on "));
    let count = seen.iter().position(|line| *line == counted);
    assert_eq!(
        (
            count
                .zip(listening)
                .map(|(count, listening)| count < listening),
            paused_of(&db, &roots),
            seen.iter()
                .filter(|line| line.starts_with("taiyaku: paused "))
                .count()
        ),
        (Some(true), vec![false, true], 1),
        "(the count said before listening, (a, b) paused, the pauses said): {seen:?}"
    );
}

/// O456, the owner's (c): a server stopped by SIGTERM, as `docker stop` stops
/// it in a deploy, while the scan it took up holds a directory whose files are
/// marked read, records its clean stop once its runtime has shut down, so the
/// next start counts no cut read and no take-up, clears the take-up the first
/// start counted, and still takes the scan up.
#[cfg(unix)]
#[test]
fn serve_stopped_by_sigterm_mid_scan_counts_nothing_at_its_next_start_and_takes_the_scan_up() {
    let ended = serve_twice_over_a_held_scan("cli-serve-stopped", |child| send_sigterm(child));

    assert_eq!(
        ended.outcome(),
        (true, true, false, 0, 0),
        "(exited cleanly, the stop recorded, the next start said a cut read, a's cut reads, \
         a's take-ups): {ended:?}"
    );
}

/// O456: a server killed, as a crash or an out-of-memory kill ends it, in the
/// same place records nothing, and the next start counts the cut read and a
/// take-up, says the read, and takes the scan up again.
#[cfg(unix)]
#[test]
fn serve_killed_mid_scan_counts_a_cut_read_and_a_take_up_at_its_next_start() {
    let ended = serve_twice_over_a_held_scan("cli-serve-killed", |child| {
        child.kill().expect("kills the server");
    });

    assert_eq!(
        ended.outcome(),
        (false, false, true, 1, 2),
        "(exited cleanly, the stop recorded, the next start said a cut read, a's cut reads, \
         a's take-ups): {ended:?}"
    );
}

/// O456: a server killed while it stops, its runtime still waiting for the
/// scan's thread, has recorded no clean stop: the record comes last, so a
/// scan that kills the process there still counts as a death. The kill lands
/// a second into the runtime's two-second wait.
#[cfg(unix)]
#[test]
fn serve_killed_while_it_stops_counts_a_cut_read_and_a_take_up_at_its_next_start() {
    let ended = serve_twice_over_a_held_scan("cli-serve-killed-stopping", |child| {
        send_sigterm(child);
        std::thread::sleep(std::time::Duration::from_secs(1));
        child.kill().expect("kills the server");
    });

    assert_eq!(
        ended.outcome(),
        (false, false, true, 1, 2),
        "(exited cleanly, the stop recorded, the next start said a cut read, a's cut reads, \
         a's take-ups): {ended:?}"
    );
}

/// What [`serve_twice_over_a_held_scan`] saw.
#[cfg(unix)]
#[derive(Debug)]
struct TwoStarts {
    first_exit: std::process::ExitStatus,
    stop_recorded: bool,
    second: Vec<String>,
    cut_reads: i64,
    take_ups: i64,
}

#[cfg(unix)]
impl TwoStarts {
    /// Whether the first server exited with success and recorded its stop,
    /// whether the second said it counted a cut read, and a's cut reads and
    /// take-ups once the second took a's scan up.
    fn outcome(&self) -> (bool, bool, bool, i64, i64) {
        (
            self.first_exit.success(),
            self.stop_recorded,
            self.second
                .iter()
                .any(|line| line.starts_with("taiyaku: the server ended while a scan read")),
            self.cut_reads,
            self.take_ups,
        )
    }
}

/// Two servers in turn over a store whose one directory, a, is Off and held
/// by a cut scan, while this test holds the derive lease: each start takes a's
/// scan up, and the take-up waits for the lease and does not end. With the
/// first's take-up waiting, a's files are marked read, as a scan's read marks
/// them, and `stop` ends the first; the second runs until its own take-up
/// waits. Answers how the first ended, what the second said and a's counts
/// then.
#[cfg(unix)]
fn serve_twice_over_a_held_scan(name: &str, stop: impl FnOnce(&mut ServeChild)) -> TwoStarts {
    let a = TempDir::new(&format!("{name}-a"));
    let db_dir = TempDir::new(&format!("{name}-db"));
    let cache = TempDir::new(&format!("{name}-cache"));
    let db = db_path(&db_dir);
    let roots = roots_set(&db, &[(&a, "scan_held_at = datetime('now')".to_string())]);
    let library = taiyaku_library::Library::open(Path::new(&db)).expect("opens");
    let _lease = library
        .derive_lease(taiyaku_library::lease::Wait::No)
        .expect("takes the derive lease")
        .expect("no other derive holds it");
    let waits = "taiyaku: a scan is waiting for another derive of this library to finish";

    let (mut first_child, first) = serve_saying(&db, &cache, waits);
    taiyaku_library::scan::mark_reading(&library.conn(), Some(roots[0].0))
        .expect("marks a's files read");
    stop(&mut first_child);
    let first_exit = exit_within(&mut first_child, std::time::Duration::from_secs(20))
        .unwrap_or_else(|| panic!("the first server did not exit: {first:?}"));
    let stop_recorded = library
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM server_run WHERE stopped_at IS NOT NULL",
            [],
            |r| r.get::<_, i64>(0),
        )
        .expect("reads the record")
        == 1;
    let (_second_child, second) = serve_saying(&db, &cache, waits);
    let (cut_reads, take_ups) = library
        .conn()
        .query_row(
            "SELECT scan_cut_reads, scan_take_ups FROM root WHERE id = ?1",
            [roots[0].0],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads a's counts");
    TwoStarts {
        first_exit,
        stop_recorded,
        second,
        cut_reads,
        take_ups,
    }
}

/// How long a server has to say an awaited line. The wait ends as soon as the
/// line is said, so a long limit costs time only in a run that fails, and a
/// busy machine can take many times the usual second or so. It stays below the
/// runner's kill (`.config/nextest.toml`), so that the wait's own message is
/// the one printed.
#[cfg(unix)]
const SAID_WITHIN: std::time::Duration = std::time::Duration::from_secs(60);

/// Runs serve over the store at `db` until it says `wanted` on stderr, and
/// leaves it running. Answers the server and every line it said up to and
/// with `wanted`.
#[cfg(unix)]
fn serve_saying(db: &str, cache: &TempDir, wanted: &str) -> (ServeChild, Vec<String>) {
    use std::io::{BufRead, BufReader};
    use std::process::Stdio;
    use std::time::Instant;

    let mut child = ServeChild(
        taiyaku()
            .args([
                "serve",
                "--db",
                db,
                "--cache",
                cache.to_str().expect("a utf-8 temp path"),
                "--addr",
                "127.0.0.1:0",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("the binary runs"),
    );
    let stderr = child.stderr.take().expect("stderr is piped");
    let (said, heard) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if said.send(line).is_err() {
                break;
            }
        }
    });
    let started = Instant::now();
    let mut seen = Vec::new();
    loop {
        let left = SAID_WITHIN.saturating_sub(started.elapsed());
        match heard.recv_timeout(left) {
            Ok(line) => {
                let done = line == wanted;
                seen.push(line);
                if done {
                    return (child, seen);
                }
            }
            Err(_) => panic!("the server never said {wanted:?}: {seen:?}"),
        }
    }
}

/// Adds each directory of `dirs` to the store at `db`, sets it Off, and sets
/// the columns its SQL names. Answers each id and path.
#[cfg(unix)]
fn roots_set(db: &str, dirs: &[(&TempDir, String)]) -> Vec<(i64, std::path::PathBuf)> {
    let library = taiyaku_library::Library::open(Path::new(db)).expect("opens");
    let conn = library.conn();
    dirs.iter()
        .map(|(path, set)| {
            let root = taiyaku_library::scan::add_root(&conn, path).expect("adds the directory");
            conn.execute(
                &format!("UPDATE root SET scan_interval_secs = 0, {set} WHERE id = ?1"),
                [root.id],
            )
            .expect("sets the directory's columns");
            (root.id, root.path)
        })
        .collect()
}

/// Runs serve over the store at `db` until it says `wanted` on stderr, then
/// stops it. Answers every line it said up to and with `wanted`.
#[cfg(unix)]
fn serve_until_it_says(db: &str, cache: &TempDir, wanted: &str) -> Vec<String> {
    use std::io::{BufRead, BufReader};
    use std::process::Stdio;
    use std::time::Instant;

    let mut child = ServeChild(
        taiyaku()
            .args([
                "serve",
                "--db",
                db,
                "--cache",
                cache.to_str().expect("a utf-8 temp path"),
                "--addr",
                "127.0.0.1:0",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("the binary runs"),
    );
    let stderr = child.stderr.take().expect("stderr is piped");
    let (said, heard) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            if said.send(line).is_err() {
                break;
            }
        }
    });
    let started = Instant::now();
    let mut seen = Vec::new();
    loop {
        let left = SAID_WITHIN.saturating_sub(started.elapsed());
        match heard.recv_timeout(left) {
            Ok(line) => {
                let done = line == wanted;
                seen.push(line);
                if done {
                    return seen;
                }
            }
            Err(_) => panic!("the server never said {wanted:?}: {seen:?}"),
        }
    }
}

/// Whether each of `roots` is paused in the store at `db`.
#[cfg(unix)]
fn paused_of(db: &str, roots: &[(i64, std::path::PathBuf)]) -> Vec<bool> {
    let library = taiyaku_library::Library::open(Path::new(db)).expect("opens again");
    let conn = library.conn();
    roots
        .iter()
        .map(|(id, _)| {
            conn.query_row(
                "SELECT paused_at IS NOT NULL FROM root WHERE id = ?1",
                [id],
                |r| r.get(0),
            )
            .expect("reads the pause")
        })
        .collect()
}

/// `--addr 127.0.0.1:0` asks the OS for a free port, so the `listening` line
/// must report the bound non-zero port rather than repeating `:0`, and the
/// server must accept HTTP connections on that reported port.
#[cfg(unix)]
#[test]
fn serve_on_port_zero_reports_its_bound_port() {
    use std::io::{Read as _, Write as _};

    let serving = serve_until_listening("ephemeral-port");
    let bound: std::net::SocketAddr = serving.addr.parse().unwrap_or_else(|e| {
        panic!(
            "listening line did not report a socket address ({e}): {:?}",
            serving.seen
        )
    });
    assert_ne!(
        bound.port(),
        0,
        "port zero must report the OS-assigned port: {:?}",
        serving.seen
    );

    let mut stream = std::net::TcpStream::connect(bound).expect("connects to the reported port");
    write!(
        stream,
        "GET / HTTP/1.1\r\nHost: {bound}\r\nConnection: close\r\n\r\n"
    )
    .expect("writes request");
    let mut response = String::new();
    stream
        .read_to_string(&mut response)
        .expect("reads response");
    assert!(
        response.starts_with("HTTP/1.1 "),
        "unexpected response from {bound}: {response:?}"
    );
}

/// Only a server started with no `taiyaku.json` sweeps its cache, so
/// `--cache-max` beside sidecar paths says, before `listening`, that it has no
/// effect. A server over the whole library is swept and says nothing, and
/// neither does `TAIYAKU_CACHE_MAX`, which is not typed for this start.
#[cfg(unix)]
#[test]
fn serve_says_cache_max_has_no_effect_with_sidecar_paths() {
    let notice = "taiyaku: --cache-max has no effect with taiyaku.json paths; nothing is swept";
    let said = |serving: &Serving| serving.seen.iter().filter(|l| *l == notice).count();

    let paths = serve_listening_with("cache-max-paths", true, false, &["--cache-max", "1G"], &[]);
    assert_eq!(said(&paths), 1, "{:?}", paths.seen);
    let whole = serve_listening_with("cache-max-whole", true, true, &["--cache-max", "1G"], &[]);
    assert_eq!(said(&whole), 0, "a swept server: {:?}", whole.seen);
    let variable = serve_listening_with(
        "cache-max-variable",
        true,
        false,
        &[],
        &[("TAIYAKU_CACHE_MAX", "1G")],
    );
    assert_eq!(said(&variable), 0, "the variable: {:?}", variable.seen);
}

/// The image names a dictionaries' directory that nothing has made until the
/// first import, so a server whose directory is missing starts as any other
/// does, and does not make it.
#[cfg(unix)]
#[test]
fn serve_starts_where_the_dictionaries_directory_does_not_exist() {
    let tree = TempDir::new("cli-serve-no-dictionaries");
    let missing = tree.join("dictionaries");
    let serving = serve_listening_with(
        "no-dictionaries",
        true,
        true,
        &[],
        &[(
            "TAIYAKU_DICTIONARIES",
            missing.to_str().expect("a utf-8 temp path"),
        )],
    );

    std::net::TcpStream::connect(&serving.addr).expect("the server accepts connections");
    assert!(!missing.exists(), "{:?}", serving.seen);
}

/// A spawned `taiyaku serve`, killed and reaped when it goes out of scope.
///
/// A test that panics between the spawn and its own cleanup (a `kill` that did
/// not run, a poll that failed) would otherwise leave a server running, which
/// the test runner reports as a leak and which holds its port.
struct ServeChild(std::process::Child);

impl std::ops::Deref for ServeChild {
    type Target = std::process::Child;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl std::ops::DerefMut for ServeChild {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.0
    }
}

impl Drop for ServeChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// A `taiyaku serve` that has said it is listening, and what it said.
///
/// Field order matters: the child is dropped, so killed, before the
/// directories it uses are removed.
#[cfg(unix)]
struct Serving {
    child: ServeChild,
    addr: String,
    /// The `--db` it was started with.
    db: String,
    seen: Vec<String>,
    /// Held so the reader thread keeps draining stderr when `keep_reading` is
    /// set: a pipe nobody reads any more makes the server's next `eprintln!`
    /// panic.
    _heard: std::sync::mpsc::Receiver<String>,
    _dirs: [TempDir; 3],
}

/// Starts `taiyaku serve` on a free local port and waits for its `listening`
/// line.
///
/// The wait is bounded below the runner's own kill, so a server that never says
/// it is listening fails with its message instead of being reported as killed.
#[cfg(unix)]
fn serve_until_listening(label: &str) -> Serving {
    serve_listening(label, true)
}

/// [`serve_until_listening`], optionally letting go of the child's stderr
/// once the `listening` line is read, so that the server's next write to it
/// fails as it does under `serve … 2>&1 | tee log` after Ctrl-C.
#[cfg(unix)]
fn serve_listening(label: &str, keep_reading: bool) -> Serving {
    serve_listening_over(label, keep_reading, false)
}

/// [`serve_listening`], serving the fixture sidecar or, with `whole_library`,
/// no paths at all: every work in the library, read again whenever the
/// library moves.
#[cfg(unix)]
fn serve_listening_over(label: &str, keep_reading: bool, whole_library: bool) -> Serving {
    serve_listening_with(label, keep_reading, whole_library, &[], &[])
}

/// [`serve_listening_over`], with `extra` flags after the others and `env`
/// set on the child's environment, never this process's.
#[cfg(unix)]
fn serve_listening_with(
    label: &str,
    keep_reading: bool,
    whole_library: bool,
    extra: &[&str],
    env: &[(&str, &str)],
) -> Serving {
    use std::io::{BufRead, BufReader};
    use std::process::Stdio;
    use std::time::{Duration, Instant};

    let dir = TempDir::new(&format!("cli-serve-{label}"));
    let sidecar = fixture(&dir);
    let db_dir = TempDir::new(&format!("cli-serve-{label}-db"));
    let db = db_path(&db_dir);
    let cache = TempDir::new(&format!("cli-serve-{label}-cache"));

    let mut args = vec!["serve"];
    if !whole_library {
        args.push(&sidecar);
    }
    args.extend([
        "--db",
        &db,
        "--cache",
        cache.to_str().expect("a utf-8 temp path"),
        "--addr",
        "127.0.0.1:0",
    ]);
    args.extend_from_slice(extra);
    let mut child = ServeChild(
        taiyaku()
            .args(&args)
            .envs(env.iter().copied())
            .stderr(Stdio::piped())
            .spawn()
            .expect("the binary runs"),
    );

    // Read on a thread so a server that never says it is listening fails
    // this test at the deadline instead of blocking it on a read forever.
    let stderr = child.stderr.take().expect("stderr is piped");
    let (said, heard) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stderr).lines().map_while(Result::ok) {
            let listening = line.starts_with("taiyaku serve listening on http://");
            if said.send(line).is_err() || (listening && !keep_reading) {
                break;
            }
        }
    });
    let started = Instant::now();
    let mut seen = Vec::new();
    let addr = loop {
        let left = Duration::from_secs(20).saturating_sub(started.elapsed());
        match heard.recv_timeout(left) {
            Ok(line) => {
                let bound = line
                    .strip_prefix("taiyaku serve listening on http://")
                    .map(str::to_string);
                seen.push(line);
                if let Some(bound) = bound {
                    break bound;
                }
            }
            Err(_) => panic!("the server never said it was listening: {seen:?}"),
        }
    };
    Serving {
        child,
        addr,
        db,
        seen,
        _heard: heard,
        _dirs: [dir, db_dir, cache],
    }
}

/// Sends SIGTERM to the child, as `docker stop` does to PID 1.
#[cfg(unix)]
fn send_sigterm(child: &ServeChild) {
    let sent = Command::new("kill")
        .args(["-TERM", &child.id().to_string()])
        .status()
        .expect("kill runs");
    assert!(sent.success(), "kill -TERM failed: {sent:?}");
}

/// Waits up to `limit` for the child to exit and returns its status; `None` if
/// it is still running.
#[cfg(unix)]
fn exit_within(
    child: &mut ServeChild,
    limit: std::time::Duration,
) -> Option<std::process::ExitStatus> {
    let deadline = std::time::Instant::now() + limit;
    loop {
        if let Some(status) = child.try_wait().expect("polls the child") {
            return Some(status);
        }
        if std::time::Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}

/// `docker stop` sends SIGTERM to PID 1, and `taiyaku` is PID 1 in the image.
/// A process with no handler for it ignores it there, so the stop waits out its
/// grace period and ends in SIGKILL. Here the signal arrives the same way, and
/// the server must leave on its own with a success status.
///
/// The deadline is long on purpose: a loaded runner makes a slow exit, not a
/// wrong one, and the test only has to tell "exits" from "never exits". It
/// stays below the runner's own kill, so that its message is the one printed.
#[cfg(unix)]
#[test]
fn serve_exits_cleanly_on_sigterm() {
    let mut serving = serve_until_listening("sigterm");
    send_sigterm(&serving.child);

    let status = exit_within(&mut serving.child, std::time::Duration::from_secs(20))
        .unwrap_or_else(|| panic!("the server ignored SIGTERM: {:?}", serving.seen));
    assert!(
        status.success(),
        "{status:?} after SIGTERM: {:?}",
        serving.seen
    );
}

/// A client that has sent half a request head and goes quiet must not keep the
/// server from stopping. Graceful shutdown waits for open connections, and this
/// one never finishes; a download crawling to a slow phone holds it the same
/// way. Under `docker stop` the process would be killed at the timeout anyway,
/// but outside a container Ctrl-C would hang.
#[cfg(unix)]
#[test]
fn serve_exits_on_sigterm_with_a_connection_left_open() {
    use std::io::Write as _;
    use std::time::Duration;

    let mut serving = serve_until_listening("sigterm-open");
    let mut stuck = std::net::TcpStream::connect(&serving.addr).expect("connects");
    stuck
        .write_all(b"GET / HTTP/1.1\r\nHost: x\r\n")
        .expect("sends half a request head");
    // Let the server accept it before the signal, so the connection is open
    // when shutdown begins.
    std::thread::sleep(Duration::from_millis(500));

    send_sigterm(&serving.child);

    let limit = taiyaku_serve::SHUTDOWN_GRACE + Duration::from_secs(5);
    let status = exit_within(&mut serving.child, limit).unwrap_or_else(|| {
        panic!(
            "the server did not exit within {limit:?} of SIGTERM with a connection open: {:?}",
            serving.seen
        )
    });
    assert!(status.success(), "{status:?}: {:?}", serving.seen);
    drop(stuck);
}

/// The same stop, with nothing left to read the server's stderr. The bound on
/// shutdown must not depend on the shutdown lines being writable: a closed
/// pipe is what `serve … 2>&1 | tee log` leaves behind when Ctrl-C ends `tee`
/// too, and the server must still stop within its grace, with success.
#[cfg(unix)]
#[test]
fn serve_exits_on_sigterm_with_a_connection_open_and_stderr_closed() {
    use std::io::Write as _;
    use std::time::Duration;

    let mut serving = serve_listening("sigterm-open-no-stderr", false);
    let mut stuck = std::net::TcpStream::connect(&serving.addr).expect("connects");
    stuck
        .write_all(b"GET / HTTP/1.1\r\nHost: x\r\n")
        .expect("sends half a request head");
    // Long enough for the reader thread to have let go of the pipe, and for
    // the server to have accepted the connection.
    std::thread::sleep(Duration::from_millis(500));

    send_sigterm(&serving.child);

    let limit = taiyaku_serve::SHUTDOWN_GRACE + Duration::from_secs(5);
    let status = exit_within(&mut serving.child, limit).unwrap_or_else(|| {
        panic!("the server did not exit within {limit:?} of SIGTERM with stderr closed")
    });
    assert!(status.success(), "{status:?}");
    drop(stuck);
}

/// A live server keeps its works current once nothing reads its stderr. A
/// refresh with something to say says it there, and with the pipe gone that
/// write fails; the failure must not end the refresher, or `/api/works`, which
/// this test reaches without a lookup miss, stays as it was. The pipe goes the way it does under `serve 2>&1
/// | tee log` once `tee` has.
#[cfg(unix)]
#[test]
fn serve_keeps_its_works_current_with_stderr_closed() {
    use std::time::Duration;
    use taiyaku_library::{Library, account, import};

    let serving = serve_listening_over("live-no-stderr", false, true);
    let library = Library::open(Path::new(&serving.db)).expect("opens the server's library");
    // A key answers only for an account someone has claimed.
    let local = account::promote(&library.conn(), "local", "a password", "admin")
        .expect("claims the seeded account");
    let key = account::create_key(&library.conn(), local, "test").expect("a key for `local`");
    let add = |title: &str, sha: &str| -> i64 {
        let doc = taiyaku_core::Sidecar::from_json(&format!(
            r#"{{"taiyaku":1,"work":{{"title":"{title}","reading":"rtl"}},
                 "editions":{{"raw":{{"label":"raw","members":[
                   {{"path":"/abs/{title} - v01","sha256":"{sha}","pages":4}}]}}}},
                 "hub":"raw","alignments":[]}}"#
        ))
        .expect("parses");
        import::scanned(&library.conn(), &doc, None).expect("imports")
    };
    let broken = add("Broken", "b1");
    let steady = add("Steady", "s1");
    let limit = Duration::from_secs(15);
    assert!(
        listed_within(&serving, &key, "\"Broken\"", limit)
            && listed_within(&serving, &key, "\"Steady\"", limit),
        "the refresher never served the two works"
    );

    // One write the next refresh both serves and complains about: `Broken`
    // will not project, and `Steady` has a new title. The title is the sign
    // that the refresh which wrote to the closed pipe has run.
    library
        .conn()
        .execute_batch(&format!(
            "BEGIN; \
             UPDATE work SET reading = 'sideways' WHERE id = {broken}; \
             UPDATE work SET title = 'Steady, renamed' WHERE id = {steady}; \
             COMMIT;"
        ))
        .expect("writes both");
    assert!(
        listed_within(&serving, &key, "\"Steady, renamed\"", limit),
        "the refresh with a complaint never ran"
    );

    library
        .conn()
        .execute(
            "UPDATE work SET title = 'Steady, again' WHERE id = ?1",
            [steady],
        )
        .expect("renames it again");
    assert!(
        listed_within(&serving, &key, "\"Steady, again\"", limit),
        "the refresher stopped once a complaint could not be written"
    );
}

/// Whether `/api/works`, asked for as `local` with `key`, comes to contain
/// `wanted` within `limit`.
#[cfg(unix)]
fn listed_within(serving: &Serving, key: &str, wanted: &str, limit: std::time::Duration) -> bool {
    use base64::Engine as _;
    use std::io::{Read as _, Write as _};

    let credential = base64::engine::general_purpose::STANDARD.encode(format!("local:{key}"));
    let deadline = std::time::Instant::now() + limit;
    loop {
        let mut stream = std::net::TcpStream::connect(&serving.addr).expect("connects");
        write!(
            stream,
            "GET /api/works HTTP/1.1\r\nHost: {}\r\nAuthorization: Basic {credential}\r\n\
             Connection: close\r\n\r\n",
            serving.addr
        )
        .expect("asks");
        let mut answer = String::new();
        stream
            .read_to_string(&mut answer)
            .expect("reads the answer");
        assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
        if answer.contains(wanted) {
            return true;
        }
        if std::time::Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
}

/// `align --no-split-spreads` is the page-level diagnostic, and like `verify` it
/// prints its run table to stdout and the figure line under it to stderr. A
/// survey script reading stdout must get the table and nothing else.
#[test]
fn align_without_split_spreads_prints_the_table_to_stdout_and_the_figures_to_stderr() {
    let dir = TempDir::new("cli-align-pages");
    let a = cbz_pages(&dir, "a.cbz", 3, 1);
    let b = cbz_pages(&dir, "b.cbz", 3, 1);
    let (a, b) = (
        a.to_str().expect("a utf-8 path"),
        b.to_str().expect("a utf-8 path"),
    );

    let run = taiyaku()
        .args(["align", a, "--", b, "--no-split-spreads"])
        .env_remove("TAIYAKU_MATCH_PRINT")
        .output()
        .expect("the binary runs");
    let stdout = String::from_utf8_lossy(&run.stdout);
    let stderr = String::from_utf8_lossy(&run.stderr);

    assert!(run.status.success(), "{stdout}{stderr}");
    assert!(stdout.contains("offset +0"), "the run table: {stdout}");
    assert!(!stdout.contains("3/3 pages paired"), "stdout: {stdout}");
    assert!(stderr.contains("3/3 pages paired"), "the figures: {stderr}");
    assert!(!stderr.contains("offset +0"), "stderr: {stderr}");
}

/// Whether `taiyaku <args>` succeeded and what it wrote to stderr, with
/// `TAIYAKU_MATCH_PRINT` set to `print`, or unset for `None` whatever this
/// test process was started with.
fn stderr_with_print(args: &[&str], print: Option<&str>) -> (bool, String) {
    let mut command = taiyaku();
    command.args(args);
    match print {
        Some(name) => command.env("TAIYAKU_MATCH_PRINT", name),
        None => command.env_remove("TAIYAKU_MATCH_PRINT"),
    };
    let run = command.output().expect("the binary runs");
    (
        run.status.success(),
        String::from_utf8_lossy(&run.stderr).into_owned(),
    )
}

/// `verify` makes a print only with `--sidecar`, and `align` only without
/// `--no-split-spreads`; elsewhere a print named is refused, not ignored, and
/// before an archive is read: the archives do not exist, so a read first would
/// be the failure reported. Unset, both run on real pages as before.
#[test]
fn verify_and_align_refuse_a_print_they_do_not_use() {
    let (ran, verify) = stderr_with_print(
        &["verify", "missing-a.cbz", "--", "missing-b.cbz"],
        Some("a"),
    );
    assert!(!ran, "{verify}");
    assert_eq!(
        verify,
        "taiyaku: TAIYAKU_MATCH_PRINT needs --sidecar: without one verify fingerprints \
         each page alone, and makes none of the prints the variable names\n"
    );
    let (ran, align) = stderr_with_print(
        &[
            "align",
            "missing-a.cbz",
            "--",
            "missing-b.cbz",
            "--no-split-spreads",
        ],
        Some("a"),
    );
    assert!(!ran, "{align}");
    assert_eq!(
        align,
        "taiyaku: TAIYAKU_MATCH_PRINT cannot be used with --no-split-spreads: that path \
         fingerprints each page alone, and makes none of the prints the variable names\n"
    );

    let dir = TempDir::new("cli-print-unused");
    let a = cbz_pages(&dir, "a.cbz", 3, 1);
    let b = cbz_pages(&dir, "b.cbz", 3, 1);
    let report = dir.path().join("report.html");
    let (a, b, out) = (
        a.to_str().expect("a utf-8 path"),
        b.to_str().expect("a utf-8 path"),
        report.to_str().expect("a utf-8 path"),
    );
    for args in [
        &["verify", a, "--", b, "--out", out][..],
        &["align", a, "--", b, "--no-split-spreads"][..],
    ] {
        let (ran, stderr) = stderr_with_print(args, None);
        assert!(ran, "{}: {stderr}", args[0]);
    }
}

/// Where `verify` and `align` make a print they still read the variable, and
/// before an archive: a name no print has is refused there, and a print's name
/// gets past it to the archives, which do not exist.
#[test]
fn verify_and_align_read_a_print_where_they_make_it() {
    let dir = TempDir::new("cli-print-used");
    let cache = dir.path().join("cache");
    let cache = cache.to_str().expect("a utf-8 path");
    for args in [
        &[
            "verify",
            "missing-a.cbz",
            "--",
            "missing-b.cbz",
            "--sidecar",
            "missing.json",
        ][..],
        &[
            "align",
            "missing-a.cbz",
            "--",
            "missing-b.cbz",
            "--cache",
            cache,
        ][..],
    ] {
        let (ran, misspelt) = stderr_with_print(args, Some("nonsense"));
        assert!(!ran, "{misspelt}");
        assert!(
            misspelt.starts_with("taiyaku: TAIYAKU_MATCH_PRINT: no print is named \"nonsense\""),
            "{}: {misspelt}",
            args[0]
        );
        let (ran, named) = stderr_with_print(args, Some("a"));
        assert!(!ran, "{named}");
        assert!(
            !named.contains("TAIYAKU_MATCH_PRINT") && named.contains("missing-a.cbz"),
            "{} should have got past the print to the archives: {named}",
            args[0]
        );
    }
}

/// A cbz of three of the JPEG XL fixtures, one page each.
fn jxl_cbz(dir: &Path, name: &str) -> std::path::PathBuf {
    use std::io::Write;
    let pages: [(&str, &[u8]); 3] = [
        (
            "1.jxl",
            include_bytes!("../../taiyaku-serve/fixtures/jxl/lossy.jxl"),
        ),
        (
            "2.jxl",
            include_bytes!("../../taiyaku-serve/fixtures/jxl/grey.jxl"),
        ),
        (
            "3.jxl",
            include_bytes!("../../taiyaku-serve/fixtures/jxl/lossless.jxl"),
        ),
    ];
    let path = dir.join(name);
    let mut zip = zip::ZipWriter::new(std::fs::File::create(&path).expect("create cbz"));
    for (entry, bytes) in pages {
        zip.start_file(entry, zip::write::SimpleFileOptions::default())
            .expect("start entry");
        zip.write_all(bytes).expect("write entry");
    }
    zip.finish().expect("finish cbz");
    path
}

#[test]
fn verify_reads_editions_of_jpeg_xl_pages() {
    let dir = TempDir::new("verify-jxl");
    let a = jxl_cbz(dir.path(), "a.cbz");
    let b = jxl_cbz(dir.path(), "b.cbz");
    let report = dir.path().join("report.html");
    let (a, b, out) = (
        a.to_str().expect("a utf-8 path"),
        b.to_str().expect("a utf-8 path"),
        report.to_str().expect("a utf-8 path"),
    );

    let run = taiyaku()
        .args(["verify", a, "--", b, "--out", out])
        .env_remove("TAIYAKU_MATCH_PRINT")
        .output()
        .expect("the binary runs");
    let stderr = String::from_utf8_lossy(&run.stderr);
    assert!(run.status.success(), "{stderr}");

    let html = std::fs::read_to_string(&report).expect("the report is written");
    for side in ["A", "B"] {
        for page in 0..3 {
            let alt = format!("alt=\"edition {side} page {page}\"");
            let tag = html
                .split("<img ")
                .find(|tag| tag.contains(&alt))
                .unwrap_or_else(|| panic!("an img for {side} page {page}"));
            assert!(
                tag.starts_with("src=\"data:image/jpeg;base64,"),
                "a thumbnail for {side} page {page}"
            );
        }
    }
}
