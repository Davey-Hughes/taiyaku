//! The helper process: one for each open PDF, which reads its file under a
//! memory limit and draws its pages one at a time, so a page that takes too
//! much memory or time stops this process alone (O862).

use std::fs::File;
use std::io::{self, Read as _, Write as _};
use std::panic::AssertUnwindSafe;
use std::path::Path;
use std::sync::mpsc::{self, Receiver};

use super::frames::{self, MAX_FRAME, NotOpened, Reply, Request};
use super::{Document, backend, draw_page, measure_height, opened, read_layout};
use crate::index_cache::FileStamp;

/// Runs a helper on stdin and stdout: the hello, then each frame read handed
/// to one worker, until stdin ends. Then it exits at once, mid-job if need
/// be, so that no helper outlives the server that started it.
pub(crate) fn run() -> ! {
    let mut out = io::stdout();
    if out
        .write_all(frames::hello().as_bytes())
        .and_then(|()| out.flush())
        .is_err()
    {
        std::process::exit(1);
    }
    let (jobs, taken) = mpsc::channel();
    std::thread::spawn(move || {
        // A panic outside `guarded` ends the process, so the server hears
        // of it rather than waiting on a job no thread will answer.
        if std::panic::catch_unwind(AssertUnwindSafe(|| work(&taken))).is_err() {
            give_up("a job panicked");
        }
    });
    let mut input = io::stdin().lock();
    loop {
        match frames::read_request(&mut input) {
            Ok(Some(request)) => {
                if jobs.send(request).is_err() {
                    give_up("a job came for a file that did not open");
                }
            }
            Ok(None) => std::process::exit(0),
            Err(e) => give_up(&format!("a request did not read: {e}")),
        }
    }
}

/// Takes the open, then each job in turn, answering each on stdout.
fn work(requests: &Receiver<Request>) {
    let Ok(Request::Open {
        memory_limit,
        drawing_allowance,
        stamp,
        path,
    }) = requests.recv()
    else {
        give_up("a job came before the file to open");
    };
    let doc = match open(memory_limit, stamp, &path) {
        Ok(doc) => doc,
        Err((kind, sentence)) => return answer(&Reply::NotOpened(kind, sentence)),
    };
    // No PDF holds 2^32 pages, and the frames name no page past that.
    answer(&Reply::Opened(
        u32::try_from(doc.page_count()).unwrap_or(u32::MAX),
    ));
    for request in requests {
        answer(&match request {
            Request::Page(index) => match draw_page(&*doc, &path, index as usize) {
                Ok(jpeg) => drawn(jpeg, &path, index),
                Err(sentence) => Reply::Refused(sentence),
            },
            Request::Height(index) => Reply::Height(measure_height(&*doc, index as usize)),
            Request::Layout => Reply::Layout(read_layout(&*doc)),
            Request::Open { .. } => give_up("a second file to open"),
        });
        // Memory freed after a page stays counted against the limit, so a
        // helper that has drawn many pages has less room for the next than
        // a fresh one: one short of room exits, its reply sent, and the
        // server starts a fresh helper for the next job rather than refuse
        // a page the file's own helper could draw.
        if short_of_room(memory_limit, drawing_allowance) {
            std::process::exit(0);
        }
    }
}

/// Whether less than half of `allowance` is left under `limit` (0: no
/// limit) of the data this process holds.
fn short_of_room(limit: u64, allowance: u64) -> bool {
    limit > 0 && data_held().is_some_and(|held| limit.saturating_sub(held) < allowance / 2)
}

/// The bytes of data this process holds, as its memory limit counts them.
#[cfg(target_os = "linux")]
fn data_held() -> Option<u64> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let kib = status
        .lines()
        .find_map(|line| line.strip_prefix("VmData:"))?
        .trim()
        .strip_suffix("kB")?
        .trim()
        .parse::<u64>()
        .ok()?;
    kib.checked_mul(1024)
}

#[cfg(not(target_os = "linux"))]
fn data_held() -> Option<u64> {
    None
}

/// The reply to page `index`, from 0, of the file at `path`, drawn as
/// `jpeg`: the JPEG, or a refusal where it is too large for a frame, since
/// a reply that cannot be sent would end this helper.
pub(super) fn drawn(jpeg: Vec<u8>, path: &Path, index: u32) -> Reply {
    // The frame holds the reply's tag besides the JPEG.
    if jpeg.len() < MAX_FRAME as usize {
        Reply::Drawn(jpeg)
    } else {
        Reply::Refused(format!(
            "{}: page {} draws to a JPEG of {} MiB or more, which taiyaku does not serve",
            path.display(),
            u64::from(index) + 1,
            MAX_FRAME / (1024 * 1024)
        ))
    }
}

/// The document at `path`, opened under a limit of `memory_limit` bytes if
/// it is still the file stamped `stamp`; or why not, in the words
/// `pdf::open` uses.
fn open(
    memory_limit: u64,
    stamp: FileStamp,
    path: &Path,
) -> Result<Box<dyn Document>, (NotOpened, String)> {
    set_limits(memory_limit);
    let unreadable = |e: io::Error| (NotOpened::Unreadable, format!("{}: {e}", path.display()));
    let changed = || {
        (
            NotOpened::Changed,
            format!("{}: changed while taiyaku opened it", path.display()),
        )
    };
    let mut file = match File::open(path) {
        Ok(file) => file,
        // Gone since the server stamped it is changed, as a file renamed
        // over is: one to try again, not to store as unreadable.
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Err(changed()),
        Err(e) => return Err(unreadable(e)),
    };
    if FileStamp::of_file(&file).map_err(unreadable)? != stamp {
        return Err(changed());
    }
    // Reserved whole, where `read_whole` reserves fallibly: a file the limit
    // has no room for aborts this process as any allocation past the limit
    // does, so the server names memory as its cause.
    let mut bytes = Vec::with_capacity(usize::try_from(stamp.len()).unwrap_or(0));
    file.read_to_end(&mut bytes).map_err(unreadable)?;
    opened(path, bytes, &|bytes| backend().open(bytes))
}

/// Holds this process to `memory` bytes of data (0: no limit), so a page
/// that would take more aborts it; and turns its core dumps off, since one
/// stopped at its limit would leave a dump as large as the limit that says
/// no more than its stderr does.
#[cfg(target_os = "linux")]
fn set_limits(memory: u64) {
    use rlimit::{Resource, setrlimit};
    let _ = setrlimit(Resource::CORE, 0, 0);
    if memory > 0
        && let Err(e) = setrlimit(Resource::DATA, memory, memory)
    {
        // Refused only where the hard limit is lower already, which holds
        // the helper tighter still.
        let _ = writeln!(
            io::stderr(),
            "taiyaku: PDF reader: kept the memory limit already set, lower than {memory} bytes: {e}"
        );
    }
}

#[cfg(not(target_os = "linux"))]
fn set_limits(_: u64) {}

fn answer(reply: &Reply) {
    if let Err(e) = frames::write_reply(&mut io::stdout().lock(), reply) {
        give_up(&format!("an answer was not sent: {e}"));
    }
}

/// Ends a helper that cannot go on, saying why on stderr, which the server
/// logs.
fn give_up(why: &str) -> ! {
    let _ = writeln!(io::stderr(), "taiyaku: PDF reader: {why}");
    std::process::exit(1)
}
