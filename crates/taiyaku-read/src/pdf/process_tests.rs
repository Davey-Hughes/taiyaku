//! The server's side of one helper, against real helper processes: each is
//! this test binary run again as [`helper_process`].

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};

use super::process::{
    HELPER_TEST, Helper, HelperCommand, HelperReader, JobFailure, Limit, OpenFailure,
    helper_command, helpers_started, opening_as, start_reader,
};
use super::tests::until;
use super::{Documents, Held, Limits, Reader, frames, helper};
use crate::index_cache::FileStamp;
use crate::test_support::{
    Drawn, PdfFixture, PdfOpens, TempDir, copy_padded_pdf_fixture, drawn_on_main, pdf_fixture,
    sha256_hex,
};
use crate::{CountFailure, Counted, MemberLayout, PageSizes};

const MIB: u64 = 1024 * 1024;

/// The process base of a test that lowers a helper's memory: a debug test
/// binary's helper with a small file open, with room to spare, so a small
/// page fits its limit several times over and only a large one does not.
const TEST_PROCESS_BASE: u64 = 8 * MIB;

/// The helper the other tests start: this binary, run with only this test
/// and the variable set. Run any other way, it does nothing.
#[test]
#[ignore = "the helper process the other tests start, run by them alone"]
fn helper_process() {
    if std::env::var_os(HELPER_TEST).is_some() {
        helper::run();
    }
}

/// The page count a helper this test binary starts gives the file at
/// `path` under `limits`, the helper let go at once.
fn count(path: &Path, stamp: FileStamp, limits: &Limits) -> Result<usize, OpenFailure> {
    Helper::open(&helper_command(), path, stamp, limits).map(|(_, count)| count)
}

/// `Helper::open`'s outcome, as [`count`] gives it, from a thread of its
/// own, so an open that hangs fails the test at `bound` rather than
/// holding it.
fn count_within(
    command: HelperCommand,
    path: &Path,
    stamp: FileStamp,
    limits: Limits,
    bound: Duration,
) -> Result<usize, OpenFailure> {
    let (sent, got) = mpsc::channel();
    let path = path.to_path_buf();
    std::thread::spawn(move || {
        let _ = sent.send(Helper::open(&command, &path, stamp, &limits).map(|(_, count)| count));
    });
    got.recv_timeout(bound)
        .unwrap_or_else(|_| panic!("the open did not end within {bound:?}"))
}

/// A page job's outcome with its JPEG's size in place of its bytes, so a
/// failed comparison prints a number rather than a page.
fn sized(page: Result<Vec<u8>, JobFailure>) -> Result<usize, JobFailure> {
    page.map(|jpeg| jpeg.len())
}

/// Whether process `pid` is still there, a zombie included.
fn alive(pid: u32) -> bool {
    Path::new("/proc").join(pid.to_string()).exists()
}

/// A cache of its own under `limits`, whose readers are helpers this test
/// binary starts, as the process's cache starts them.
fn cache(limits: Limits) -> Arc<Documents> {
    Arc::new(Documents::new(crate::DEFAULT_PDF_MEMORY, limits))
}

/// The file at `path`, held from `cache`.
fn hold(cache: &Arc<Documents>, path: &Path) -> Held {
    let stamp = FileStamp::of_path(path).unwrap();
    cache
        .hold(path, stamp, &start_reader)
        .unwrap_or_else(|e| panic!("{}: {e:?}", path.display()))
}

/// A copy of fixture `file` in `dir`, which no other test's helper opens.
fn copy(dir: &TempDir, file: &str) -> PathBuf {
    let path = dir.join(file);
    std::fs::copy(pdf_fixture(file).path, &path).unwrap();
    path
}

/// The width and height page `index`, from 0, of `held` is drawn at, or
/// its refusal.
fn page_size(held: &Held, path: &Path, index: usize) -> Result<(u32, u32), String> {
    let page = held.page(path, index)?;
    let image = image::load_from_memory_with_format(&page.bytes, image::ImageFormat::Jpeg)
        .unwrap_or_else(|e| panic!("page {}: {e}", index + 1));
    Ok((image.width(), image.height()))
}

/// The size `fixture`'s manifest gives page `page`, from 1.
fn manifest_size(fixture: &PdfFixture, page: usize) -> (u32, u32) {
    let &(_, width, height) = fixture
        .sizes
        .iter()
        .find(|size| size.0 == page)
        .unwrap_or_else(|| panic!("{}: no size for page {page}", fixture.file));
    (width, height)
}

/// Limits under which page 2 of `heavy.pdf` runs past the memory limit and
/// its other pages do not, with no deadline near.
const HEAVY_LIMITS: Limits = Limits {
    drawing_allowance: 64 * MIB,
    process_base: TEST_PROCESS_BASE,
    page_deadline: Duration::from_secs(600),
    ..Limits::DEFAULT
};

/// Limits under which no helper has time to open its file.
const NO_TIME_TO_OPEN: Limits = opening_as(PdfOpens::TimeOut, Limits::DEFAULT);

/// Limits under which a helper has no memory past its file's bytes, so
/// [`padded`]'s copy does not open.
const NO_ROOM: Limits = opening_as(PdfOpens::RunOutOfMemory, Limits::DEFAULT);

/// The sentence of an open of the file at `path` stopped at [`NO_TIME_TO_OPEN`]'s
/// deadline.
fn too_late_to_open(path: &Path) -> String {
    format!(
        "{}: took longer than 0 s to open, so taiyaku stopped it",
        path.display()
    )
}

/// The memory sentence of page `page`, from 1, of the file at `path`.
fn out_of_memory(path: &Path, page: usize) -> String {
    format!(
        "{}: page {page} needed more memory than taiyaku allows a page, so taiyaku stopped it",
        path.display()
    )
}

/// `limits`, under which what the machine may have caused is forgotten as
/// soon as it is next asked for.
fn forgetting(limits: Limits) -> Limits {
    Limits {
        forget_after: Duration::ZERO,
        ..limits
    }
}

/// [`copy_padded_pdf_fixture`]'s copy of `colours.pdf`, at `dir/padded.pdf`:
/// a file that opens under the usual limits and needs more than its own
/// bytes to.
fn padded(dir: &TempDir) -> PathBuf {
    copy_padded_pdf_fixture("colours.pdf", &dir.join("padded.pdf"))
}

/// A helper opens its file to the page count, draws every page to the JPEG
/// main drew, and measures every page at the height it is served at, all in
/// the one process it started as.
#[test]
fn a_helper_counts_and_draws_as_main_did() {
    let fixture = pdf_fixture("colours.pdf");
    let dir = TempDir::new("helper-draws");
    let path = dir.join("colours.pdf");
    std::fs::copy(&fixture.path, &path).unwrap();
    let stamp = FileStamp::of_path(&path).unwrap();
    let limits = Limits::DEFAULT;
    let before = helpers_started(&path);
    let (mut helper, count) = Helper::open(&helper_command(), &path, stamp, &limits).unwrap();
    assert_eq!(count, 5);
    let main: Vec<(usize, String)> = drawn_on_main()
        .into_iter()
        .filter(|(file, ..)| file == "colours.pdf")
        .map(|(_, page, drawn)| match drawn {
            Drawn::Jpeg(sha) => (page, sha),
            Drawn::Refused(text) => panic!("page {page}: main refused it: {text}"),
        })
        .collect();
    let pages: Vec<usize> = main.iter().map(|&(page, _)| page).collect();
    assert_eq!(pages, [1, 2, 3, 4, 5]);
    for (page, sha) in &main {
        let jpeg = helper
            .page(&path, page - 1, limits.page_deadline)
            .unwrap_or_else(|e| panic!("page {page}: {e:?}"));
        assert_eq!(sha256_hex(&jpeg), *sha, "page {page}");
    }
    let heights: Vec<(usize, u32)> = fixture
        .sizes
        .iter()
        .map(|&(page, _, h)| (page, h))
        .collect();
    assert_eq!(heights.len(), 5);
    for (page, height) in heights {
        assert_eq!(
            helper.height(&path, page - 1, limits.page_deadline),
            Ok(Some(height)),
            "page {page}"
        );
    }
    assert_eq!(helpers_started(&path), before + 1);
}

/// A helper whose stdin closes while it draws exits then, not once the page
/// is drawn: page 2 of `slow.pdf` takes seconds in a debug build, nothing
/// has come back from it when the drop starts, and the drop that closes
/// stdin returns, the process gone, well within one.
#[test]
fn a_helper_exits_when_its_stdin_closes_mid_draw() {
    let fixture = pdf_fixture("slow.pdf");
    let stamp = FileStamp::of_path(&fixture.path).unwrap();
    let (mut helper, count) =
        Helper::open(&helper_command(), &fixture.path, stamp, &Limits::DEFAULT).unwrap();
    assert_eq!(count, 3);
    helper.send_page_job(1).unwrap();
    std::thread::sleep(Duration::from_millis(100));
    let pid = helper.pid();
    assert!(alive(pid), "{pid}");
    assert!(
        helper.is_silent(),
        "the helper answered or stopped before the drop"
    );
    let dropped = Instant::now();
    drop(helper);
    let took = dropped.elapsed();
    assert!(took < Duration::from_secs(1), "the drop took {took:?}");
    assert!(!alive(pid), "{pid}");
}

/// A page still drawing at its deadline is stopped with the time sentence:
/// the server kills its helper and reaps it, and the spent helper answers no
/// more pages.
#[test]
fn a_page_past_its_deadline_is_stopped_with_the_time_sentence() {
    let fixture = pdf_fixture("slow.pdf");
    let path = &fixture.path;
    let stamp = FileStamp::of_path(path).unwrap();
    let limits = Limits {
        page_deadline: Duration::from_millis(200),
        ..Limits::DEFAULT
    };
    let (mut helper, _) = Helper::open(&helper_command(), path, stamp, &limits).unwrap();
    let pid = helper.pid();
    assert_eq!(
        sized(helper.page(path, 1, limits.page_deadline)),
        Err(JobFailure::Stopped(
            Limit::Time,
            format!(
                "{}: page 2 took longer than 0.2 s to draw, so taiyaku stopped it",
                path.display()
            )
        ))
    );
    assert!(!alive(pid), "{pid}");
    assert!(matches!(
        helper.page(path, 0, limits.page_deadline),
        Err(JobFailure::Died(_))
    ));
}

/// A page whose drawing runs past its helper's memory limit is stopped with
/// the memory sentence, while a small page of the same file, under the same
/// limit, reads. The deadline is long, so only the memory limit can stop it.
/// As a helper's first job the stop is the page's own; after another job it
/// is the helper's being short of room, since what that job freed may be
/// what the page lacked.
#[test]
fn a_page_past_the_memory_limit_is_stopped_with_the_memory_sentence() {
    let fixture = pdf_fixture("heavy.pdf");
    let path = &fixture.path;
    let stamp = FileStamp::of_path(path).unwrap();
    let deadline = Duration::from_secs(600);
    let sentence = out_of_memory(path, 2);
    let (mut fresh, count) = Helper::open(&helper_command(), path, stamp, &HEAVY_LIMITS).unwrap();
    assert_eq!(count, 3);
    let pid = fresh.pid();
    assert_eq!(
        sized(fresh.page(path, 1, deadline)),
        Err(JobFailure::Stopped(Limit::Memory, sentence.clone()))
    );
    assert!(!alive(pid), "{pid}");
    let (mut used, _) = Helper::open(&helper_command(), path, stamp, &HEAVY_LIMITS).unwrap();
    let small = used.page(path, 0, deadline).unwrap();
    assert!(small.starts_with(&[0xff, 0xd8]), "page 1 is no JPEG");
    let pid = used.pid();
    assert_eq!(
        sized(used.page(path, 1, deadline)),
        Err(JobFailure::ShortOfRoom(sentence))
    );
    assert!(!alive(pid), "{pid}");
}

/// A helper killed by something other than taiyaku, outright or by an abort
/// that is no failed allocation, stopped unexpectedly: neither the time nor
/// the memory sentence.
#[test]
fn a_helper_killed_from_outside_stopped_unexpectedly() {
    let fixture = pdf_fixture("slow.pdf");
    let path = &fixture.path;
    let stamp = FileStamp::of_path(path).unwrap();
    for signal in ["-KILL", "-ABRT"] {
        let (mut helper, _) =
            Helper::open(&helper_command(), path, stamp, &Limits::DEFAULT).unwrap();
        let pid = helper.pid();
        let killer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            Command::new("kill")
                .args([signal, &pid.to_string()])
                .status()
                .unwrap()
        });
        let result = sized(helper.page(path, 1, Duration::from_secs(600)));
        assert!(killer.join().unwrap().success(), "kill {signal} {pid}");
        assert_eq!(
            result,
            Err(JobFailure::Died(format!(
                "{}: page 2 stopped its reader unexpectedly",
                path.display()
            ))),
            "kill {signal}"
        );
        assert!(!alive(pid), "{pid}");
    }
}

/// An open still running at its deadline may be the machine's doing, not the
/// file's: it is one to try later, with the open's time sentence.
#[test]
fn an_open_past_its_deadline_is_try_later() {
    let fixture = pdf_fixture("colours.pdf");
    let path = &fixture.path;
    let stamp = FileStamp::of_path(path).unwrap();
    assert_eq!(
        count(path, stamp, &NO_TIME_TO_OPEN),
        Err(OpenFailure::TryLater(too_late_to_open(path)))
    );
}

/// An open that runs past its helper's memory limit is as certain as a parse
/// error: the file is unreadable, with the memory cause. Under the usual
/// limits the same file opens.
#[test]
fn an_open_out_of_memory_is_unreadable() {
    let dir = TempDir::new("open-out-of-memory");
    let path = padded(&dir);
    let stamp = FileStamp::of_path(&path).unwrap();
    assert_eq!(
        count(&path, stamp, &NO_ROOM),
        Err(OpenFailure::Unreadable(format!(
            "{}: not a readable PDF: opening it needed more memory than taiyaku allows",
            path.display()
        )))
    );
    assert_eq!(count(&path, stamp, &Limits::DEFAULT), Ok(5));
}

/// A file overwritten between the server's stamp and the helper's open is
/// one to try later, not an unreadable file; under its new stamp it opens
/// as the new file.
#[test]
fn a_file_changed_before_the_helper_opened_it_is_try_later() {
    let dir = TempDir::new("changed-before-open");
    let path = dir.join("v01.pdf");
    std::fs::copy(pdf_fixture("colours.pdf").path, &path).unwrap();
    let old = FileStamp::of_path(&path).unwrap();
    let boxes = pdf_fixture("boxes.pdf");
    std::fs::write(&path, std::fs::read(&boxes.path).unwrap()).unwrap();
    let new = FileStamp::of_path(&path).unwrap();
    assert_ne!(old, new);
    assert_eq!(
        count(&path, old, &Limits::DEFAULT),
        Err(OpenFailure::TryLater(format!(
            "{}: changed while taiyaku opened it",
            path.display()
        )))
    );
    assert_eq!(
        count(&path, new, &Limits::DEFAULT),
        Ok(boxes.pages.unwrap())
    );
}

/// A file gone between the server's stamp and the helper's open changed as
/// one overwritten did: one to try later, not an unreadable file.
#[test]
fn a_file_gone_before_the_helper_opened_it_is_try_later() {
    let dir = TempDir::new("gone-before-open");
    let path = dir.join("v01.pdf");
    std::fs::copy(pdf_fixture("colours.pdf").path, &path).unwrap();
    let stamp = FileStamp::of_path(&path).unwrap();
    std::fs::remove_file(&path).unwrap();
    assert_eq!(
        count(&path, stamp, &Limits::DEFAULT),
        Err(OpenFailure::TryLater(format!(
            "{}: changed while taiyaku opened it",
            path.display()
        )))
    );
}

/// A reader that will not start, never says hello, or says another build's
/// hello fails the open as one to try later, each with its sentence, within
/// the open's deadline: nothing hangs.
#[test]
fn a_reader_that_will_not_start_or_greet_is_try_later() {
    let fixture = pdf_fixture("colours.pdf");
    let path = &fixture.path;
    let stamp = FileStamp::of_path(path).unwrap();
    let limits = Limits {
        open_deadline_base: Duration::from_secs(1),
        open_deadline_per_gib: Duration::ZERO,
        ..Limits::DEFAULT
    };
    let bound = Duration::from_secs(3);
    let shell = |script: &str| HelperCommand::new("sh".into(), vec!["-c".into(), script.into()]);
    let try_later = |why: &str| Err(OpenFailure::TryLater(format!("{}: {why}", path.display())));

    let missing = PathBuf::from("/nonexistent/taiyaku");
    let cause = Command::new(&missing).spawn().unwrap_err();
    assert_eq!(
        count_within(
            HelperCommand::new(missing, Vec::new()),
            path,
            stamp,
            limits,
            bound
        ),
        try_later(&format!("taiyaku could not start its PDF reader: {cause}"))
    );
    assert_eq!(
        count_within(shell("cat >/dev/null"), path, stamp, limits, bound),
        try_later("took longer than 1 s to open, so taiyaku stopped it")
    );
    assert_eq!(
        count_within(
            shell("printf 'taiyaku-pdf-helper 0.0.0 other\\n'; cat >/dev/null"),
            path,
            stamp,
            limits,
            bound
        ),
        try_later("the PDF reader taiyaku started is from another build")
    );
}

/// A page still drawing at the page deadline is refused with the time
/// sentence, and the file's next pages read from a helper started again
/// under the limits the cache holds by then.
#[test]
fn a_page_past_the_time_limit_is_refused_and_the_next_page_reads() {
    let fixture = pdf_fixture("slow.pdf");
    let dir = TempDir::new("time-limit");
    let path = copy(&dir, "slow.pdf");
    let cache = cache(Limits {
        page_deadline: Duration::from_millis(200),
        ..Limits::DEFAULT
    });
    let held = hold(&cache, &path);
    assert_eq!(
        page_size(&held, &path, 1),
        Err(format!(
            "{}: page 2 took longer than 0.2 s to draw, so taiyaku stopped it",
            path.display()
        ))
    );
    cache.set_limits(Limits::DEFAULT);
    for page in [3, 1] {
        assert_eq!(
            page_size(&held, &path, page - 1),
            Ok(manifest_size(&fixture, page)),
            "page {page}"
        );
    }
    assert_eq!(helpers_started(&path), 2);
}

/// A page whose drawing runs past its helper's memory limit is refused with
/// the memory sentence, and the pages on either side of it read.
#[test]
fn a_page_past_the_memory_limit_is_refused_and_its_neighbours_read() {
    let fixture = pdf_fixture("heavy.pdf");
    let path = &fixture.path;
    let cache = cache(HEAVY_LIMITS);
    let held = hold(&cache, path);
    assert_eq!(page_size(&held, path, 0), Ok(manifest_size(&fixture, 1)));
    assert_eq!(
        page_size(&held, path, 1),
        Err(format!(
            "{}: page 2 needed more memory than taiyaku allows a page, so taiyaku stopped it",
            path.display()
        ))
    );
    assert_eq!(page_size(&held, path, 2), Ok(manifest_size(&fixture, 3)));
}

/// Limits under which page 2 of `heavy.pdf` draws, with no deadline near.
const ROOM_FOR_PAGE_2: Limits = Limits {
    page_deadline: Duration::from_secs(600),
    ..Limits::DEFAULT
};

/// A page past the memory limit of a helper that has taken a job before runs
/// once more on a fresh helper, since memory the earlier job freed stays
/// counted against the used one's limit, and reads where the fresh one has
/// room: one more helper, and no page remembered. The used helper starts
/// under [`HEAVY_LIMITS`], which page 2 runs past, and the fresh one under
/// [`ROOM_FOR_PAGE_2`]: the room a debug helper's earlier pages take is too
/// small to test on, so lower limits stand for it.
#[test]
fn a_page_past_a_used_helpers_memory_limit_reads_from_a_fresh_one() {
    let fixture = pdf_fixture("heavy.pdf");
    let dir = TempDir::new("short-of-room-after-a-job");
    let path = copy(&dir, "heavy.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let cache = cache(HEAVY_LIMITS);
    let held = hold(&cache, &path);
    assert_eq!(page_size(&held, &path, 0), Ok(manifest_size(&fixture, 1)));
    assert_eq!(helpers_started(&path), 1);
    cache.set_limits(ROOM_FOR_PAGE_2);
    assert_eq!(page_size(&held, &path, 1), Ok(manifest_size(&fixture, 2)));
    assert_eq!(helpers_started(&path), 2);
    assert_eq!(cache.remembered_page(&path, stamp, 1), None);
}

/// A page past the memory limit of a helper that has taken a job before, and
/// of the fresh helper it runs on next, is refused with the memory sentence:
/// a fresh helper's memory stop is the page's own, remembered until its file
/// changes, so the page is refused again with no helper started, even once
/// what the machine may have caused is forgotten.
#[test]
fn a_page_past_a_fresh_helpers_memory_limit_too_is_refused_and_remembered() {
    let dir = TempDir::new("short-of-room-on-a-fresh-helper-too");
    let path = copy(&dir, "heavy.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let refusal = out_of_memory(&path, 2);
    let cache = cache(HEAVY_LIMITS);
    let held = hold(&cache, &path);
    held.page(&path, 0).unwrap();
    assert_eq!(page_size(&held, &path, 1), Err(refusal.clone()));
    assert_eq!(helpers_started(&path), 2);
    assert_eq!(
        cache.remembered_page(&path, stamp, 1),
        Some(refusal.clone())
    );
    cache.set_limits(forgetting(HEAVY_LIMITS));
    assert_eq!(page_size(&held, &path, 1), Err(refusal));
    assert_eq!(helpers_started(&path), 2);
}

/// A page that stops one file's helper leaves another file's helper alive,
/// its file still open: that file's next page is drawn by the same process,
/// with no second open.
#[test]
fn a_page_that_stops_one_helper_leaves_another_files_helper_alive() {
    let dir = TempDir::new("isolation");
    let (colours, heavy) = (copy(&dir, "colours.pdf"), copy(&dir, "heavy.pdf"));
    let cache = cache(HEAVY_LIMITS);
    let first = hold(&cache, &colours);
    first.page(&colours, 0).unwrap();
    assert_eq!(helpers_started(&colours), 1);
    let pid = cache.pid(&colours).expect("colours.pdf's helper");
    let second = hold(&cache, &heavy);
    assert_eq!(
        page_size(&second, &heavy, 1),
        Err(format!(
            "{}: page 2 needed more memory than taiyaku allows a page, so taiyaku stopped it",
            heavy.display()
        ))
    );
    assert!(alive(pid), "colours.pdf's helper {pid} stopped");
    first.page(&colours, 1).unwrap();
    assert_eq!(helpers_started(&colours), 1);
    assert_eq!(cache.pid(&colours), Some(pid));
}

/// Whether process `pid` has exited and waits to be reaped: a zombie.
fn zombie(pid: u32) -> bool {
    in_state(&Path::new("/proc").join(pid.to_string()), 'Z')
}

/// Whether the process or thread whose `/proc` directory is `dir` is in
/// `state`, as its `stat` names it.
fn in_state(dir: &Path, state: char) -> bool {
    std::fs::read_to_string(dir.join("stat")).is_ok_and(|stat| {
        stat.rsplit_once(')')
            .is_some_and(|(_, rest)| rest.trim_start().starts_with(state))
    })
}

/// Stops process `pid` where it is, and returns once each of its threads has
/// stopped: it answers nothing more, and only a kill ends it.
fn freeze(pid: u32) {
    let stopped = Command::new("kill")
        .args(["-STOP", &pid.to_string()])
        .status()
        .unwrap();
    assert!(stopped.success(), "kill -STOP {pid}");
    until("each of the helper's threads has stopped", || {
        std::fs::read_dir(format!("/proc/{pid}/task")).is_ok_and(|mut threads| {
            threads.all(|thread| thread.is_ok_and(|thread| in_state(&thread.path(), 'T')))
        })
    });
}

/// A helper killed between jobs, as the host's out-of-memory killer may kill
/// an idle one, is no page's doing: the next page reads from a fresh helper.
#[test]
fn a_helper_killed_between_jobs_is_started_again_for_the_next_page() {
    let fixture = pdf_fixture("colours.pdf");
    let dir = TempDir::new("killed-between-jobs");
    let path = copy(&dir, "colours.pdf");
    let cache = cache(Limits::DEFAULT);
    let held = hold(&cache, &path);
    assert_eq!(page_size(&held, &path, 0), Ok(manifest_size(&fixture, 1)));
    let pid = cache.pid(&path).expect("colours.pdf's helper");
    let killed = Command::new("kill")
        .args(["-KILL", &pid.to_string()])
        .status()
        .unwrap();
    assert!(killed.success(), "kill -KILL {pid}");
    until("the killed helper is a zombie", || zombie(pid));
    assert_eq!(page_size(&held, &path, 1), Ok(manifest_size(&fixture, 2)));
    assert_eq!(helpers_started(&path), 2);
}

/// Limits under which a helper drawing `heavy.pdf`'s small pages has room
/// to spare after page 1 and less than half its allowance left after page
/// 3: the file's bytes and an allowance a little over what a debug test
/// binary's helper holds once page 3 is drawn, with no base.
const SHORT_OF_ROOM: Limits = Limits {
    process_base: 0,
    parse_fixed: 0,
    parse_percent_of_size: 0,
    drawing_allowance: 16 * MIB,
    ..Limits::DEFAULT
};

/// A helper short of room after a page exits cleanly once its reply is
/// sent: a job that reaches it then finds it made way, which is no page's
/// doing, however soon the job follows the reply.
#[test]
fn a_helper_short_of_room_after_a_page_makes_way() {
    let fixture = pdf_fixture("heavy.pdf");
    let path = &fixture.path;
    let stamp = FileStamp::of_path(path).unwrap();
    let deadline = Duration::from_secs(600);
    let (mut helper, _) = Helper::open(&helper_command(), path, stamp, &SHORT_OF_ROOM).unwrap();
    assert!(helper.page(path, 0, deadline).is_ok(), "page 1");
    assert!(helper.page(path, 2, deadline).is_ok(), "page 3");
    assert_eq!(
        sized(helper.page(path, 0, deadline)),
        Err(JobFailure::MadeWay(format!(
            "{}: page 1 stopped its reader unexpectedly",
            path.display()
        )))
    );
}

/// A helper left with less than half its drawing allowance under its memory
/// limit after a page makes way, and the next page reads from a fresh
/// helper: no page is refused, and none is remembered.
#[test]
fn a_page_after_a_helper_short_of_room_reads_from_a_fresh_helper() {
    let fixture = pdf_fixture("heavy.pdf");
    let dir = TempDir::new("short-of-room");
    let path = copy(&dir, "heavy.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let cache = cache(SHORT_OF_ROOM);
    let held = hold(&cache, &path);
    for index in [0, 2, 0, 2] {
        assert_eq!(
            page_size(&held, &path, index),
            Ok(manifest_size(&fixture, index + 1)),
            "page {}",
            index + 1
        );
    }
    assert_eq!(helpers_started(&path), 2);
    assert_eq!(cache.remembered_page(&path, stamp, 0), None);
    assert_eq!(cache.remembered_page(&path, stamp, 2), None);
}

/// A reader of a copy of `heavy.pdf` in `dir` under [`SHORT_OF_ROOM`], with
/// the copy's path, and a job that sends pages 1, 3 and 1 on its first
/// call, the third meeting a helper that made way after page 3; and, on a
/// later call, pages 1, 3 and 1 again where `again` is set, or else page 1
/// alone.
fn short_of_room_job(
    dir: &TempDir,
    again: bool,
) -> (
    HelperReader,
    PathBuf,
    impl Fn(&mut Helper, &Path) -> Result<usize, JobFailure>,
) {
    let path = copy(dir, "heavy.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let reader = HelperReader::open(helper_command(), &path, stamp, &SHORT_OF_ROOM, None).unwrap();
    let calls = std::cell::Cell::new(0);
    let job = move |helper: &mut Helper, path: &Path| {
        let deadline = Duration::from_secs(600);
        calls.set(calls.get() + 1);
        if calls.get() == 1 || again {
            helper.page(path, 0, deadline)?;
            helper.page(path, 2, deadline)?;
        }
        sized(helper.page(path, 0, deadline))
    };
    (reader, path, job)
}

/// A job that reaches a helper which made way between its last reply and
/// this job runs again on a fresh helper, and reads: no page is refused.
#[test]
fn a_job_that_meets_a_helper_that_made_way_runs_on_a_fresh_one() {
    let dir = TempDir::new("made-way-retry");
    let (mut reader, path, job) = short_of_room_job(&dir, false);
    assert_eq!(reader.run_job(&SHORT_OF_ROOM, job).map(|_| ()), Ok(()));
    assert_eq!(helpers_started(&path), 2);
}

/// A job whose fresh helper makes way before answering it too is taken as a
/// death, which the machine may have caused, with the page's sentence, and
/// no third helper is started.
#[test]
fn a_job_whose_second_helper_makes_way_too_died() {
    let dir = TempDir::new("made-way-twice");
    let (mut reader, path, job) = short_of_room_job(&dir, true);
    assert_eq!(
        reader.run_job(&SHORT_OF_ROOM, job),
        Err(JobFailure::Died(format!(
            "{}: page 1 stopped its reader unexpectedly",
            path.display()
        )))
    );
    assert_eq!(helpers_started(&path), 2);
}

/// A helper with room to spare after its pages keeps serving them: one
/// process draws them all.
#[test]
fn a_helper_with_room_to_spare_keeps_serving() {
    let fixture = pdf_fixture("heavy.pdf");
    let dir = TempDir::new("room-to-spare");
    let path = copy(&dir, "heavy.pdf");
    let cache = cache(Limits::DEFAULT);
    let held = hold(&cache, &path);
    let pid = cache.pid(&path).expect("heavy.pdf's helper");
    for index in [0, 2, 0, 2] {
        assert_eq!(
            page_size(&held, &path, index),
            Ok(manifest_size(&fixture, index + 1)),
            "page {}",
            index + 1
        );
    }
    assert_eq!(helpers_started(&path), 1);
    assert_eq!(cache.pid(&path), Some(pid));
}

/// A job queued behind the page that stops its file's helper is not refused:
/// a fresh helper opens the file again and reads it (Review Focus 2). The
/// second job is seen waiting for the reader before the first job's deadline
/// can pass, so it was queued when the first job's helper died.
#[test]
fn a_page_queued_behind_a_dying_page_reads_from_a_fresh_helper() {
    let fixture = pdf_fixture("slow.pdf");
    let dir = TempDir::new("queued-behind-a-death");
    let path = copy(&dir, "slow.pdf");
    let deadline = Duration::from_secs(2);
    let cache = cache(Limits {
        page_deadline: deadline,
        ..Limits::DEFAULT
    });
    let held = hold(&cache, &path);
    std::thread::scope(|scope| {
        let asked = Instant::now();
        let first = scope.spawn(|| page_size(&held, &path, 1));
        until("the first job runs", || cache.in_job(&path));
        let second = scope.spawn(|| page_size(&held, &path, 0));
        until("the second job waits for the reader", || {
            cache.queued(&path) == 1
        });
        let queued = asked.elapsed();
        assert!(queued < deadline, "queued only after {queued:?}");
        // The second job's own deadline is the usual one, so that only the
        // first page can be stopped.
        cache.set_limits(Limits::DEFAULT);
        assert_eq!(
            first.join().unwrap(),
            Err(format!(
                "{}: page 2 took longer than 2 s to draw, so taiyaku stopped it",
                path.display()
            ))
        );
        assert_eq!(second.join().unwrap(), Ok(manifest_size(&fixture, 1)));
    });
    assert_eq!(helpers_started(&path), 2);
}

/// A job whose file's helper a page stopped, and whose fresh helper does not
/// open within the open's deadline, is answered with the open's sentence,
/// not a page's: the machine may be the cause, so a job tries again once the
/// failed open, remembered, is forgotten. No page is remembered as refused.
#[test]
fn a_page_whose_helper_does_not_open_again_gets_the_open_sentence() {
    let fixture = pdf_fixture("slow.pdf");
    let dir = TempDir::new("reopen-past-its-deadline");
    let path = copy(&dir, "slow.pdf");
    let cache = cache(Limits {
        page_deadline: Duration::from_millis(200),
        ..Limits::DEFAULT
    });
    let held = hold(&cache, &path);
    assert_eq!(
        page_size(&held, &path, 1),
        Err(format!(
            "{}: page 2 took longer than 0.2 s to draw, so taiyaku stopped it",
            path.display()
        ))
    );
    cache.set_limits(NO_TIME_TO_OPEN);
    assert_eq!(page_size(&held, &path, 0), Err(too_late_to_open(&path)));
    let stamp = FileStamp::of_path(&path).unwrap();
    assert_eq!(
        cache.remembered_open(&path, stamp),
        Some(too_late_to_open(&path))
    );
    assert_eq!(cache.remembered_page(&path, stamp, 0), None);
    cache.set_limits(forgetting(Limits::DEFAULT));
    assert_eq!(page_size(&held, &path, 0), Ok(manifest_size(&fixture, 1)));
    assert_eq!(helpers_started(&path), 3);
}

/// A failed open remembered for a file the cache still holds answers its
/// pages at once, with the open's sentence, and its heights with none,
/// starting no helper: while the open fails for now, each page would only
/// start one to fail the same way.
#[test]
fn a_remembered_failed_open_answers_a_held_files_pages_without_a_helper() {
    let dir = TempDir::new("remembered-open-held");
    let path = copy(&dir, "colours.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let cache = cache(Limits::DEFAULT);
    let held = hold(&cache, &path);
    held.page(&path, 0).unwrap();
    let pid = cache.pid(&path).expect("colours.pdf's helper");
    let killed = Command::new("kill")
        .args(["-KILL", &pid.to_string()])
        .status()
        .unwrap();
    assert!(killed.success(), "kill -KILL {pid}");
    until("the killed helper is a zombie", || zombie(pid));
    cache.set_limits(NO_TIME_TO_OPEN);
    assert_eq!(page_size(&held, &path, 1), Err(too_late_to_open(&path)));
    assert_eq!(helpers_started(&path), 2);
    cache.set_limits(Limits::DEFAULT);
    assert_eq!(
        cache.remembered_open(&path, stamp),
        Some(too_late_to_open(&path))
    );
    assert_eq!(page_size(&held, &path, 2), Err(too_late_to_open(&path)));
    assert_eq!(held.height(3), None);
    assert_eq!(helpers_started(&path), 2);
}

/// A PDF's page count comes from a helper, as its pages do.
#[test]
fn the_count_comes_from_a_helper() {
    let dir = TempDir::new("count-from-a-helper");
    let path = copy(&dir, "colours.pdf");
    assert_eq!(crate::member_pages(&path), Ok(5));
    assert_eq!(helpers_started(&path), 1);
}

/// The count a scan takes of a PDF comes from a helper too.
#[test]
fn a_scan_counts_a_pdf_in_a_helper() {
    let dir = TempDir::new("scan-count-from-a-helper");
    let path = copy(&dir, "colours.pdf");
    assert_eq!(crate::count_member_pages(&path), Ok(5));
    assert_eq!(helpers_started(&path), 1);
}

/// A PDF counts with its layout: each page's box as it is shown, in
/// hundredths of a point, a page `/Rotate` turns as wide as its MediaBox is
/// high; and whether its catalog declares it reads right to left, which
/// `/R2L` alone does.
#[test]
fn a_pdf_counts_with_its_layout() {
    let dir = TempDir::new("count-with-layout");
    let counted = |file: &str| crate::count_member(&copy(&dir, file));
    let laid_out = |pages: u32, declares_right_to_left: bool, page_boxes: Vec<(u32, u32)>| {
        Ok(Counted {
            pages,
            layout: Some(MemberLayout {
                declares_right_to_left,
                page_boxes,
            }),
            page_sizes: PageSizes::InLayout,
        })
    };
    let single = (60000, 80000);
    let double = (120000, 80000);
    let wide = (240000, 80000);
    assert_eq!(
        counted("spreads.pdf"),
        laid_out(
            7,
            false,
            vec![single, single, double, single, wide, double, single]
        )
    );
    assert_eq!(counted("r2l.pdf"), laid_out(3, true, vec![single; 3]));
    assert_eq!(counted("l2r.pdf"), laid_out(3, false, vec![single; 3]));
    assert_eq!(
        counted("colours.pdf"),
        laid_out(5, false, vec![(30000, 40000); 5])
    );
}

/// A PDF's layout is read on the helper its count opened, so counting it
/// starts no second helper.
#[test]
fn the_count_and_the_layout_take_one_helper() {
    let dir = TempDir::new("count-and-layout-one-helper");
    let path = copy(&dir, "colours.pdf");
    let counted = crate::count_member(&path).unwrap();
    let boxes = counted.layout.map(|layout| layout.page_boxes.len());
    assert_eq!((counted.pages, boxes), (5, Some(5)));
    assert_eq!(helpers_started(&path), 1);
}

/// A layout job stopped at its deadline makes the count one to try later, in
/// the job's words, and leaves nothing remembered: the next count reads the
/// file's layout from a fresh helper. The first helper is frozen before its
/// job, since a deadline of zero still takes a reply that has already come.
#[test]
fn a_count_whose_layout_job_stops_is_one_to_try_later() {
    let dir = TempDir::new("count-layout-stopped");
    let path = copy(&dir, "colours.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let cache = cache(Limits {
        page_deadline: Duration::ZERO,
        ..Limits::DEFAULT
    });
    let start_frozen = |path: &Path, stamp: FileStamp, limits: &Limits, known: Option<usize>| {
        let reader = start_reader(path, stamp, limits, known)?;
        freeze(reader.pid().expect("colours.pdf's helper"));
        Ok(reader)
    };
    assert_eq!(
        cache.count(&path, stamp, &start_frozen),
        Err(OpenFailure::TryLater(format!(
            "{}: reading its page sizes and reading direction took longer than 0 s, so taiyaku stopped it",
            path.display()
        )))
    );
    assert_eq!(cache.remembered_open(&path, stamp), None);
    assert_eq!(cache.remembered_page(&path, stamp, 0), None);
    cache.set_limits(Limits::DEFAULT);
    let counted = cache
        .count(&path, stamp, &start_reader)
        .map(|(count, layout)| (count, layout.page_boxes.len()));
    assert_eq!(counted, Ok((5, 5)));
    assert_eq!(helpers_started(&path), 2);
}

/// A count whose layout job, its helper's first, dies of memory is refused
/// as unreadable in the layout's memory sentence, as a memory death while
/// the file opens is; one whose helper is killed any other way is one to try
/// later.
#[test]
fn a_count_whose_layout_job_dies_of_memory_is_unreadable() {
    let dir = TempDir::new("count-layout-memory");
    let path = copy(&dir, "colours.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let counted = |death: &str| {
        let opener = |path: &Path, stamp: FileStamp, limits: &Limits, known: Option<usize>| {
            let command = dies_at_its_first_job(death);
            let reader = HelperReader::open(command, path, stamp, limits, known)?;
            Ok(Box::new(reader) as Box<dyn Reader>)
        };
        cache(Limits::DEFAULT)
            .count(&path, stamp, &opener)
            .map(|_| ())
    };
    let layout = |what: &str| {
        format!(
            "{}: reading its page sizes and reading direction {what}",
            path.display()
        )
    };
    let out_of_memory =
        "ulimit -c 0; echo 'memory allocation of 64 bytes failed' >&2; kill -s ABRT $$";
    assert_eq!(
        [counted(out_of_memory), counted("kill -s KILL $$")],
        [
            Err(OpenFailure::Unreadable(layout(
                "needed more memory than taiyaku allows, so taiyaku stopped it"
            ))),
            Err(OpenFailure::TryLater(layout(
                "stopped its reader unexpectedly"
            ))),
        ]
    );
}

/// A stand-in helper run by `sh`: it greets as this build, opens any file
/// as one page, and dies at its first job by running `death`.
fn dies_at_its_first_job(death: &str) -> HelperCommand {
    let script = format!(
        "skip() {{ n=$(head -c 4 | od -An -tu4); head -c $n >/dev/null; }}; \
         printf '%s' \"$1\"; skip; printf '\\005\\000\\000\\000C\\001\\000\\000\\000'; \
         skip; {death}"
    );
    let hello = frames::hello();
    let args = ["-c", script.as_str(), "sh", hello.as_str()].map(OsString::from);
    HelperCommand::new("sh".into(), args.to_vec())
}

/// A layout job whose helper aborts at its memory limit is stopped with the
/// layout's memory sentence, the job being the helper's first; one whose
/// helper dies any other way stopped its reader unexpectedly.
#[test]
fn a_layout_job_whose_helper_dies_says_how() {
    let dir = TempDir::new("layout-helper-dies");
    let path = copy(&dir, "colours.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let layout = |death: &str| {
        let command = dies_at_its_first_job(death);
        let (mut helper, count) = Helper::open(&command, &path, stamp, &Limits::DEFAULT).unwrap();
        assert_eq!(count, 1);
        helper.layout(&path, Duration::from_secs(30))
    };
    let out_of_memory =
        "ulimit -c 0; echo 'memory allocation of 64 bytes failed' >&2; kill -s ABRT $$";
    assert_eq!(
        layout(out_of_memory),
        Err(JobFailure::Stopped(
            Limit::Memory,
            format!(
                "{}: reading its page sizes and reading direction needed more memory than taiyaku allows, so taiyaku stopped it",
                path.display()
            )
        ))
    );
    assert_eq!(
        layout("kill -s KILL $$"),
        Err(JobFailure::Died(format!(
            "{}: reading its page sizes and reading direction stopped its reader unexpectedly",
            path.display()
        )))
    );
}

/// A member that is no PDF counts as `member_pages` counts it, with no
/// layout.
#[test]
fn a_member_that_is_no_pdf_counts_with_no_layout() {
    let dir = TempDir::new("count-with-no-layout");
    let path = crate::test_support::cbz_pages(dir.path(), "a.cbz", 3, 1);
    assert_eq!(
        crate::count_member(&path),
        Ok(Counted {
            pages: 3,
            layout: None,
            page_sizes: PageSizes::Read(vec![Some((8, 8)); 3]),
        })
    );
}

/// A copy of `heavy.pdf` in `dir`, held from `cache` under [`HEAVY_LIMITS`]
/// until its page 2 has stopped its helper; with the copy's path and the
/// page's refusal.
fn heavy_page_2_refused(cache: &Arc<Documents>, dir: &TempDir) -> (PathBuf, String) {
    let path = copy(dir, "heavy.pdf");
    let refusal = out_of_memory(&path, 2);
    assert_eq!(
        page_size(&hold(cache, &path), &path, 1),
        Err(refusal.clone())
    );
    assert_eq!(helpers_started(&path), 1);
    (path, refusal)
}

/// A page that stopped its helper is refused again with the same sentence,
/// and has no height, with no helper started: from its file's idle entry,
/// and once the entry has gone with its last user, its count remembered.
#[test]
fn a_refused_page_is_refused_again_without_starting_a_helper() {
    let dir = TempDir::new("refused-again");
    let cache = cache(HEAVY_LIMITS);
    let (path, refusal) = heavy_page_2_refused(&cache, &dir);
    let held = hold(&cache, &path);
    assert_eq!(page_size(&held, &path, 1), Err(refusal.clone()));
    assert_eq!(helpers_started(&path), 1);
    assert_eq!(held.height(1), None);
    drop(held);
    // Below the file's footprint, its entry goes with its last user.
    cache.set_budget(1);
    drop(hold(&cache, &path));
    assert_eq!(cache.len(), 0);
    let held = hold(&cache, &path);
    assert_eq!(held.page_count(), 3);
    assert_eq!(page_size(&held, &path, 1), Err(refusal.clone()));
    assert_eq!(held.height(1), None);
    assert_eq!(helpers_started(&path), 1);
    // A page stopped at its memory limit is not forgotten with the machine's
    // failures.
    cache.set_limits(forgetting(HEAVY_LIMITS));
    assert_eq!(page_size(&held, &path, 1), Err(refusal));
    assert_eq!(helpers_started(&path), 1);
}

/// A refusal remembered under one stamp is not remembered under the next:
/// the file rewritten with the same bytes starts a helper, whose page 2
/// stops it again, so the next page starts a third.
#[test]
fn a_new_stamp_forgets_a_remembered_refusal() {
    let fixture = pdf_fixture("heavy.pdf");
    let dir = TempDir::new("refused-under-a-new-stamp");
    let cache = cache(HEAVY_LIMITS);
    let (path, refusal) = heavy_page_2_refused(&cache, &dir);
    let old = FileStamp::of_path(&path).unwrap();
    std::fs::write(&path, std::fs::read(&path).unwrap()).unwrap();
    assert_ne!(FileStamp::of_path(&path).unwrap(), old);
    let held = hold(&cache, &path);
    assert_eq!(page_size(&held, &path, 1), Err(refusal));
    assert_eq!(helpers_started(&path), 2);
    assert_eq!(page_size(&held, &path, 0), Ok(manifest_size(&fixture, 1)));
    assert_eq!(helpers_started(&path), 3);
}

/// An open killed at its deadline may be the machine's doing: the count is
/// one to try later; the file's pages are then refused at once with the
/// open's sentence, with no helper started for them; and the next count
/// opens the file afresh, forgets the failure, and its pages read.
#[test]
fn an_open_killed_at_its_deadline_is_tried_again_by_the_next_count() {
    let dir = TempDir::new("count-past-its-deadline");
    let path = copy(&dir, "colours.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let late = Err(OpenFailure::TryLater(too_late_to_open(&path)));
    let cache = cache(NO_TIME_TO_OPEN);
    let counted = |cache: &Arc<Documents>| {
        cache
            .count(&path, stamp, &start_reader)
            .map(|(count, _)| count)
    };
    assert_eq!(counted(&cache), late);
    assert_eq!(helpers_started(&path), 1);
    let read = cache.hold(&path, stamp, &start_reader);
    assert_eq!(read.map(|held| held.page_count()), late);
    assert_eq!(helpers_started(&path), 1);
    cache.set_limits(Limits::DEFAULT);
    assert_eq!(counted(&cache), Ok(5));
    assert_eq!(cache.remembered_open(&path, stamp), None);
    let held = hold(&cache, &path);
    assert_eq!(
        page_size(&held, &path, 0),
        Ok(manifest_size(&pdf_fixture("colours.pdf"), 1))
    );
    assert_eq!(helpers_started(&path), 2);
}

/// An open that failed for now is refused again at once for a while, with no
/// helper started, and is tried again once that while has passed.
#[test]
fn a_failed_open_is_tried_again_once_forgotten() {
    let dir = TempDir::new("failed-open-forgotten");
    let path = copy(&dir, "colours.pdf");
    let stamp = FileStamp::of_path(&path).unwrap();
    let late = Err(OpenFailure::TryLater(too_late_to_open(&path)));
    let cache = cache(NO_TIME_TO_OPEN);
    let read = || {
        cache
            .hold(&path, stamp, &start_reader)
            .map(|held| held.page_count())
    };
    assert_eq!(read(), late);
    assert_eq!(read(), late);
    assert_eq!(helpers_started(&path), 1);
    cache.set_limits(forgetting(NO_TIME_TO_OPEN));
    assert_eq!(read(), late);
    assert_eq!(helpers_started(&path), 2);
}

/// A page whose helper died other than at its limits, killed from outside
/// as the host's out-of-memory killer may kill it, is refused again at once
/// for a while, since the machine may be the cause; once that while has
/// passed it is tried again.
#[test]
fn a_page_whose_helper_died_is_tried_again_once_forgotten() {
    let dir = TempDir::new("died-forgotten");
    let path = copy(&dir, "slow.pdf");
    let cache = cache(Limits::DEFAULT);
    let held = hold(&cache, &path);
    // Page 1 first: the helper's pid is read while no job holds the reader.
    page_size(&held, &path, 0).unwrap();
    let pid = cache.pid(&path).expect("slow.pdf's helper");
    let died = Err(format!(
        "{}: page 2 stopped its reader unexpectedly",
        path.display()
    ));
    std::thread::scope(|scope| {
        scope.spawn(|| {
            until("page 2's job runs", || cache.in_job(&path));
            // Into page 2's draw, which takes seconds in a debug build.
            std::thread::sleep(Duration::from_millis(300));
            let killed = Command::new("kill")
                .args(["-KILL", &pid.to_string()])
                .status()
                .unwrap();
            assert!(killed.success(), "kill -KILL {pid}");
        });
        assert_eq!(page_size(&held, &path, 1), died);
    });
    assert_eq!(page_size(&held, &path, 1), died);
    assert_eq!(helpers_started(&path), 1);
    // Tried again under a short time limit, so the try ends soon, at it.
    cache.set_limits(forgetting(Limits {
        page_deadline: Duration::from_millis(200),
        ..Limits::DEFAULT
    }));
    assert_eq!(
        page_size(&held, &path, 1),
        Err(format!(
            "{}: page 2 took longer than 0.2 s to draw, so taiyaku stopped it",
            path.display()
        ))
    );
    assert_eq!(helpers_started(&path), 2);
}

/// A page stopped at its time limit is the page's own doing: it stays
/// refused, with no helper started, when the machine's failures are
/// forgotten.
#[test]
fn a_page_stopped_at_its_time_limit_is_not_forgotten() {
    let dir = TempDir::new("time-limit-not-forgotten");
    let path = copy(&dir, "slow.pdf");
    let short = Limits {
        page_deadline: Duration::from_millis(200),
        ..Limits::DEFAULT
    };
    let cache = cache(short);
    let held = hold(&cache, &path);
    let late = Err(format!(
        "{}: page 2 took longer than 0.2 s to draw, so taiyaku stopped it",
        path.display()
    ));
    assert_eq!(page_size(&held, &path, 1), late);
    cache.set_limits(forgetting(short));
    assert_eq!(page_size(&held, &path, 1), late);
    assert_eq!(helpers_started(&path), 1);
}

/// An open that runs out of memory is the file's doing: the count is
/// unreadable, with the memory cause. Any other member that gives no count
/// is unreadable with `member_pages`' own error, and an open to try later
/// is one at the count too.
#[test]
fn an_open_that_dies_of_memory_is_unreadable_at_the_count() {
    let dir = TempDir::new("count-out-of-memory");
    let path = padded(&dir);
    let stamp = FileStamp::of_path(&path).unwrap();
    assert_eq!(
        cache(NO_ROOM).count(&path, stamp, &start_reader),
        Err(OpenFailure::Unreadable(format!(
            "{}: not a readable PDF: opening it needed more memory than taiyaku allows",
            path.display()
        )))
    );
    for member in [pdf_fixture("not-a-pdf.pdf").path, dir.join("missing.cbz")] {
        let error = crate::member_pages(&member).unwrap_err();
        assert_eq!(
            crate::count_member_pages(&member),
            Err(CountFailure::Unreadable(error)),
            "{}",
            member.display()
        );
    }
    let sentence = || "a sentence".to_owned();
    assert_eq!(
        CountFailure::from(OpenFailure::TryLater(sentence())),
        CountFailure::TryLater(sentence())
    );
    assert_eq!(
        CountFailure::from(OpenFailure::Unreadable(sentence())),
        CountFailure::Unreadable(sentence())
    );
}

/// A file changed or gone since its stamp is one to try later, and is not
/// remembered as a failed open: no later caller asks under that stamp.
#[test]
fn a_file_changed_or_gone_before_its_open_is_not_remembered() {
    let dir = TempDir::new("changed-not-remembered");
    let path = copy(&dir, "colours.pdf");
    let old = FileStamp::of_path(&path).unwrap();
    std::fs::write(&path, std::fs::read(pdf_fixture("boxes.pdf").path).unwrap()).unwrap();
    let changed = Err(OpenFailure::TryLater(format!(
        "{}: changed while taiyaku opened it",
        path.display()
    )));
    let cache = cache(Limits::DEFAULT);
    assert_eq!(
        cache
            .count(&path, old, &start_reader)
            .map(|(count, _)| count),
        changed
    );
    assert_eq!(cache.remembered_open(&path, old), None);
    let new = FileStamp::of_path(&path).unwrap();
    std::fs::remove_file(&path).unwrap();
    let read = cache.hold(&path, new, &start_reader);
    assert_eq!(read.map(|held| held.page_count()), changed);
    assert_eq!(cache.remembered_open(&path, new), None);
}

/// The variable that has [`helper_from_a_removed_binary`] run.
const REMOVED_TEST: &str = "TAIYAKU_PDF_REMOVED_BINARY_TEST";

/// Run by [`a_helper_starts_from_this_binary_once_it_is_gone_from_disk`]
/// under a second name for this binary, which it removes first: then a
/// helper opens a PDF as the server's do, as this binary, under the name it
/// was run as. Run any other way, it does nothing.
#[test]
#[ignore = "run by a_helper_starts_from_this_binary_once_it_is_gone_from_disk alone"]
fn helper_from_a_removed_binary() {
    if std::env::var_os(REMOVED_TEST).is_none() {
        return;
    }
    let run_as = PathBuf::from(std::env::args_os().next().unwrap());
    std::fs::remove_file(&run_as).unwrap();
    let fixture = pdf_fixture("colours.pdf");
    let stamp = FileStamp::of_path(&fixture.path).unwrap();
    let (helper, count) =
        Helper::open(&helper_command(), &fixture.path, stamp, &Limits::DEFAULT).unwrap();
    assert_eq!(count, 5);
    let cmdline = std::fs::read(format!("/proc/{}/cmdline", helper.pid())).unwrap();
    let name = cmdline.split(|&byte| byte == 0).next().unwrap();
    assert_eq!(
        String::from_utf8_lossy(name),
        run_as.file_name().unwrap().to_string_lossy()
    );
}

/// A helper is this binary, started through `/proc/self/exe` as a shipped
/// one is, so it starts once an upgrade has removed the binary from disk;
/// and it runs under the binary's own name, which `ps` and the logs show.
#[test]
fn a_helper_starts_from_this_binary_once_it_is_gone_from_disk() {
    let exe = std::env::current_exe().unwrap();
    let mut name = exe.file_name().unwrap().to_owned();
    name.push(format!("-removed-{}", std::process::id()));
    let second = exe.with_file_name(name);
    std::fs::hard_link(&exe, &second).unwrap();
    let out = Command::new(&second)
        .args([
            "--exact",
            "pdf::process_tests::helper_from_a_removed_binary",
            "--ignored",
            "--nocapture",
            "--test-threads=1",
            "-q",
        ])
        .env(REMOVED_TEST, "1")
        .output()
        .unwrap();
    let _ = std::fs::remove_file(&second);
    let printed = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(
        out.status.success() && printed.contains("1 passed"),
        "{printed}"
    );
}
