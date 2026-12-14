//! The server's side of one helper process: starting it, greeting it,
//! asking it for a file's page count, a page, a page's height or the file's
//! layout within a deadline, and telling how it stopped when it does (O862).

use std::ffi::OsString;
use std::io::{self, BufRead, BufReader, Read as _};
use std::os::unix::process::{CommandExt as _, ExitStatusExt as _};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};

use super::frames::{self, NotOpened, Reply, Request};
use super::{Limits, Reader};
use crate::MemberLayout;
use crate::index_cache::FileStamp;
#[cfg(any(test, feature = "test-support"))]
use crate::test_support::PdfOpens;

/// The most a helper may print before its hello: a test binary run as a
/// helper prints libtest's header first.
const MAX_BEFORE_HELLO: usize = 4096;

/// How long a helper whose stdin is closed has to exit before it is killed:
/// one that exits on its own writes its coverage profile, and a killed one
/// does not. A dead helper's stderr has as long to end, so its last lines
/// are read before they say how it stopped.
const EXIT_WAIT: Duration = Duration::from_secs(5);

/// How much of a helper's stderr is kept, from its end, to tell how it
/// stopped; and the longest piece of a line forwarded at once, so a line
/// that never ends is not held whole.
const STDERR_TAIL: usize = 4096;

/// How Rust's handler for a failed allocation starts the line it prints
/// before it aborts: what a helper at its memory limit says last.
const OUT_OF_MEMORY: &[u8] = b"memory allocation of ";

/// The signal an abort raises, the same number on every Unix.
const SIGABRT: i32 = 6;

/// The variable that has a test binary run as a helper.
#[cfg(any(test, feature = "test-support"))]
pub(crate) const HELPER_TEST: &str = crate::test_support::PDF_HELPER_TEST;

/// The program, arguments and variables that run a helper.
#[derive(Debug)]
pub(crate) struct HelperCommand {
    program: PathBuf,
    /// The name it runs under, where not `program`.
    name: Option<OsString>,
    args: Vec<OsString>,
    env: Vec<(OsString, OsString)>,
}

impl HelperCommand {
    /// This binary, run as its hidden `__pdf-helper` subcommand.
    #[cfg_attr(test, expect(dead_code, reason = "a test's helper is the test binary"))]
    pub(crate) fn shipped() -> Self {
        Self::this_binary(vec!["__pdf-helper".into()])
    }

    pub(crate) fn new(program: PathBuf, args: Vec<OsString>) -> Self {
        Self {
            program,
            name: None,
            args,
            env: Vec::new(),
        }
    }

    /// The file this process runs from, run with `args` under the name this
    /// process was run as, so `ps` and the logs name the binary.
    fn this_binary(args: Vec<OsString>) -> Self {
        // `/proc/self/exe` still opens once an upgrade has replaced or
        // removed the file on disk, where the path `current_exe` gives then
        // names another build or nothing: so the helper is always this build.
        #[cfg(target_os = "linux")]
        let program = PathBuf::from("/proc/self/exe");
        // Where the system cannot name this binary, the empty program fails
        // to start, and the open is refused as one to try later.
        #[cfg(not(target_os = "linux"))]
        let program = std::env::current_exe().unwrap_or_default();
        let name = std::env::args_os()
            .next()
            .and_then(|run_as| Path::new(&run_as).file_name().map(OsString::from));
        Self {
            name,
            ..Self::new(program, args)
        }
    }

    /// This test binary, run again with only `helper_process`, which runs a
    /// helper where [`HELPER_TEST`] is set.
    #[cfg(test)]
    pub(crate) fn this_test_binary() -> Self {
        Self::test_binary("pdf::process_tests::helper_process")
    }

    /// This test binary, run again with only the ignored test `test`, which
    /// runs a helper where [`HELPER_TEST`] is set.
    #[cfg(any(test, feature = "test-support"))]
    fn test_binary(test: &str) -> Self {
        let args = [
            "--exact",
            test,
            "--ignored",
            "--nocapture",
            "--test-threads=1",
            "-q",
        ];
        let mut command = Self::this_binary(args.map(OsString::from).to_vec());
        command.env.push((HELPER_TEST.into(), "1".into()));
        command
    }

    /// The helper, started with each stream piped and this process's
    /// environment, which carries a coverage run's profile settings.
    fn spawn(&self) -> io::Result<Child> {
        let mut command = Command::new(&self.program);
        if let Some(name) = &self.name {
            command.arg0(name);
        }
        command
            .args(&self.args)
            .envs(self.env.iter().map(|(name, value)| (name, value)))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
    }
}

/// Whether another crate's test binary has made itself the helper, through
/// [`crate::test_support::use_this_test_binary_as_pdf_helper`].
#[cfg(feature = "test-support")]
static TEST_BINARY_IS_HELPER: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

#[cfg(feature = "test-support")]
pub(crate) fn use_this_test_binary() {
    TEST_BINARY_IS_HELPER.store(true, std::sync::atomic::Ordering::Relaxed);
}

/// The command that runs a helper: a test's helper is its own binary, and
/// so is another crate's test's once it has asked for that.
pub(crate) fn helper_command() -> HelperCommand {
    #[cfg(test)]
    let command = HelperCommand::this_test_binary();
    // The test `pdf_helper_entry!` writes into another crate's `src/tests.rs`.
    #[cfg(all(not(test), feature = "test-support"))]
    let command = if TEST_BINARY_IS_HELPER.load(std::sync::atomic::Ordering::Relaxed) {
        HelperCommand::test_binary("tests::pdf_helper_process")
    } else {
        HelperCommand::shipped()
    };
    #[cfg(not(any(test, feature = "test-support")))]
    let command = HelperCommand::shipped();
    command
}

/// Why a helper did not open its file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum OpenFailure {
    /// The file is the cause, and is refused as any file that does not read.
    Unreadable(String),
    /// The machine, or a file changed under it, may be the cause: a later
    /// try may read it.
    TryLater(String),
}

/// Why a job gave no page, height or layout.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum JobFailure {
    /// The page's own refusal: its helper goes on.
    Refused(String),
    /// Taiyaku stopped its helper at the job's time limit, or at its memory
    /// limit where the job was the helper's first: the page's own doing,
    /// though a count takes a deadline as one to try later ([`Limit`]).
    Stopped(Limit, String),
    /// Its helper died during the job any other way, which the machine may
    /// have caused: a signal from outside, the host's out-of-memory killer,
    /// a crash, or a reply out of step.
    Died(String),
    /// A fresh helper started for the job did not open the file: the open's
    /// failure, which says nothing of the page.
    NotReopened(OpenFailure),
    /// Its helper had exited of itself, short of room after its last job,
    /// before it took this one: the job is a fresh helper's. With the
    /// sentence the job gets should a fresh helper end so too.
    MadeWay(String),
    /// Its helper, having taken a job before, ran past its memory limit:
    /// memory freed after the earlier jobs stays counted against the limit,
    /// so the job is a fresh helper's. With the memory sentence, which the
    /// job gets should a fresh helper run past its limit too.
    ShortOfRoom(String),
}

/// Which of its limits a job ran past: a count takes a memory stop as the
/// file's own doing, and a deadline as one to try later.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Limit {
    Time,
    Memory,
}

impl OpenFailure {
    /// The sentence a reader is told.
    pub(crate) fn sentence(&self) -> &str {
        match self {
            Self::Unreadable(sentence) | Self::TryLater(sentence) => sentence,
        }
    }
}

impl JobFailure {
    /// The sentence a reader is told: the page's, or the open's where a
    /// fresh helper did not open the file.
    pub(crate) fn sentence(&self) -> &str {
        match self {
            Self::Refused(sentence)
            | Self::Stopped(_, sentence)
            | Self::Died(sentence)
            | Self::MadeWay(sentence)
            | Self::ShortOfRoom(sentence) => sentence,
            Self::NotReopened(open) => open.sentence(),
        }
    }
}

/// How a helper stopped, which says which sentence its job or open gets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stop {
    /// The server killed it at its deadline.
    Deadline,
    /// It aborted on an allocation its memory limit refused.
    Memory,
    /// Any other way: a signal from outside, the host's out-of-memory
    /// killer, a crash, or a reply out of step.
    Other,
    /// It exited of itself, which a helper does only after a job's reply,
    /// short of room for another.
    MadeWay,
}

/// What a helper's stdout said, heard on a thread of its own.
#[derive(Debug)]
enum Heard {
    /// This build's hello.
    Hello,
    /// Another build's hello, or too much before any hello.
    Foreign,
    Reply(Reply),
    /// Its stdout ended, failed, or held what is not a frame.
    Ended,
}

/// A helper process with its file open, answering one job at a time.
#[derive(Debug)]
pub(crate) struct Helper {
    child: Child,
    /// Closed, which tells the helper to exit, when this is dropped or the
    /// helper stops.
    stdin: Option<ChildStdin>,
    heard: Receiver<Heard>,
    /// The last [`STDERR_TAIL`] bytes of its stderr, once that ends.
    stderr_tail: Receiver<Vec<u8>>,
    /// Whether it has taken a job: memory freed after one stays counted
    /// against its limit, so only a first job's memory stop is the job's own.
    used: bool,
}

impl Helper {
    /// A helper started by `command` with the file at `path` open, if it is
    /// still the file stamped `stamp`, held to `limits`' memory limit for
    /// its size; with the file's page count. Starting it, its hello and the
    /// open share the open's deadline.
    pub(crate) fn open(
        command: &HelperCommand,
        path: &Path,
        stamp: FileStamp,
        limits: &Limits,
    ) -> Result<(Self, usize), OpenFailure> {
        let begun = Instant::now();
        let deadline = limits.open_deadline(stamp.len());
        let left = || deadline.saturating_sub(begun.elapsed());
        let try_later = |why: &str| OpenFailure::TryLater(format!("{}: {why}", path.display()));
        // Only memory is the file's own doing: a deadline or another death
        // may be a busy disk or the host's out-of-memory killer, which a
        // later try may not meet.
        let failed = |stop: Stop| match stop {
            Stop::Deadline => try_later(&format!(
                "took longer than {} s to open, so taiyaku stopped it",
                deadline.as_secs_f64()
            )),
            Stop::Memory => OpenFailure::Unreadable(format!(
                "{}: not a readable PDF: opening it needed more memory than taiyaku allows",
                path.display()
            )),
            // A helper makes way only after a job, so one that exits while
            // it opens stopped unexpectedly.
            Stop::Other | Stop::MadeWay => {
                try_later("stopped its reader unexpectedly while it opened")
            }
        };
        let mut child = command
            .spawn()
            .map_err(|e| try_later(&format!("taiyaku could not start its PDF reader: {e}")))?;
        #[cfg(any(test, feature = "test-support"))]
        started(path);
        let (Some(stdin), Some(stdout), Some(stderr)) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            unreachable!("each of a helper's streams is piped");
        };
        let stderr_tail = forward_stderr(stderr, path);
        let (said, heard) = mpsc::channel();
        std::thread::spawn(move || listen(BufReader::new(stdout), &said));
        let mut helper = Self {
            child,
            stdin: Some(stdin),
            heard,
            stderr_tail,
            used: false,
        };
        match helper.hear(left()) {
            Ok(Heard::Hello) => {}
            Ok(Heard::Foreign) => {
                helper.kill();
                return Err(try_later(
                    "the PDF reader taiyaku started is from another build",
                ));
            }
            Ok(_) => return Err(failed(helper.out_of_step())),
            Err(stop) => return Err(failed(stop)),
        }
        let open = Request::Open {
            memory_limit: limits.memory_limit(stamp.len()),
            drawing_allowance: limits.drawing_allowance,
            stamp,
            path: path.to_path_buf(),
        };
        match helper.ask(&open, left()) {
            Ok(Reply::Opened(count)) => Ok((helper, count as usize)),
            Ok(Reply::NotOpened(NotOpened::Changed, sentence)) => {
                Err(OpenFailure::TryLater(sentence))
            }
            Ok(Reply::NotOpened(_, sentence)) => Err(OpenFailure::Unreadable(sentence)),
            Ok(_) => Err(failed(helper.out_of_step())),
            Err(stop) => Err(failed(stop)),
        }
    }

    /// Page `index`, from 0, of the file at `path`, drawn by the helper
    /// within `deadline`. A job that stops the helper leaves it spent.
    pub(crate) fn page(
        &mut self,
        path: &Path,
        index: usize,
        deadline: Duration,
    ) -> Result<Vec<u8>, JobFailure> {
        let Ok(at) = u32::try_from(index) else {
            return Err(JobFailure::Refused(super::no_page(path, index)));
        };
        let first = self.first_job();
        match self.ask(&Request::Page(at), deadline) {
            Ok(Reply::Drawn(jpeg)) => Ok(jpeg),
            Ok(Reply::Refused(sentence)) => Err(JobFailure::Refused(sentence)),
            Ok(_) => Err(stopped(path, index, deadline, self.out_of_step(), first)),
            Err(stop) => Err(stopped(path, index, deadline, stop, first)),
        }
    }

    /// The height page `index`, from 0, of the file at `path` is served at,
    /// measured by the helper within `deadline`. A job that stops the
    /// helper leaves it spent.
    pub(crate) fn height(
        &mut self,
        path: &Path,
        index: usize,
        deadline: Duration,
    ) -> Result<Option<u32>, JobFailure> {
        let Ok(at) = u32::try_from(index) else {
            return Ok(None);
        };
        let first = self.first_job();
        match self.ask(&Request::Height(at), deadline) {
            Ok(Reply::Height(height)) => Ok(height),
            Ok(_) => Err(stopped(path, index, deadline, self.out_of_step(), first)),
            Err(stop) => Err(stopped(path, index, deadline, stop, first)),
        }
    }

    /// The layout of the file at `path`, read by the helper within
    /// `deadline`. A job that stops the helper leaves it spent.
    pub(crate) fn layout(
        &mut self,
        path: &Path,
        deadline: Duration,
    ) -> Result<MemberLayout, JobFailure> {
        let first = self.first_job();
        match self.ask(&Request::Layout, deadline) {
            Ok(Reply::Layout(layout)) => Ok(layout),
            Ok(_) => Err(layout_stopped(path, deadline, self.out_of_step(), first)),
            Err(stop) => Err(layout_stopped(path, deadline, stop, first)),
        }
    }

    /// Counts a job as taken, and says whether it is the helper's first.
    fn first_job(&mut self) -> bool {
        !std::mem::replace(&mut self.used, true)
    }

    #[cfg(test)]
    pub(crate) fn pid(&self) -> u32 {
        self.child.id()
    }

    /// Sends the job for page `index` and returns without its reply, so a
    /// test can stop the helper while it draws.
    #[cfg(test)]
    pub(crate) fn send_page_job(&mut self, index: u32) -> io::Result<()> {
        self.send(&Request::Page(index))
    }

    /// Whether the helper has said nothing more, nor stopped: a test's proof
    /// that the job it sent still runs. What it heard, if anything, is lost.
    #[cfg(test)]
    pub(crate) fn is_silent(&self) -> bool {
        matches!(self.heard.try_recv(), Err(mpsc::TryRecvError::Empty))
    }

    fn send(&mut self, request: &Request) -> io::Result<()> {
        let stdin = self.stdin.as_mut().ok_or(io::ErrorKind::BrokenPipe)?;
        frames::write_request(stdin, request)
    }

    /// `request`'s reply within `time`, or how the helper stopped first.
    fn ask(&mut self, request: &Request, time: Duration) -> Result<Reply, Stop> {
        if self.send(request).is_err() {
            return Err(self.ended());
        }
        match self.hear(time)? {
            Heard::Reply(reply) => Ok(reply),
            _ => Err(self.out_of_step()),
        }
    }

    /// What the helper says next within `time`, or how it stopped first. One
    /// still silent when `time` runs out is killed.
    fn hear(&mut self, time: Duration) -> Result<Heard, Stop> {
        match self.heard.recv_timeout(time) {
            Ok(Heard::Ended) | Err(RecvTimeoutError::Disconnected) => Err(self.ended()),
            Ok(heard) => Ok(heard),
            Err(RecvTimeoutError::Timeout) => {
                self.kill();
                Err(Stop::Deadline)
            }
        }
    }

    /// How a helper whose stdout ended stopped, once it has exited: a clean
    /// exit is its making way, an abort with a failed allocation in the last
    /// [`STDERR_TAIL`] bytes of its stderr is its memory limit, and any other
    /// end is neither, whatever killed it.
    fn ended(&mut self) -> Stop {
        drop(self.stdin.take());
        let status = self.reap();
        if status.is_some_and(|status| status.success()) {
            return Stop::MadeWay;
        }
        let aborted = status.and_then(|status| status.signal()) == Some(SIGABRT);
        if aborted
            && let Ok(tail) = self.stderr_tail.recv_timeout(EXIT_WAIT)
            && tail
                .windows(OUT_OF_MEMORY.len())
                .any(|seen| seen == OUT_OF_MEMORY)
        {
            Stop::Memory
        } else {
            Stop::Other
        }
    }

    /// Stops a helper whose stdout said what was not asked of it: its
    /// replies are out of step with its jobs.
    fn out_of_step(&mut self) -> Stop {
        self.kill();
        Stop::Other
    }

    /// The helper's exit status once it exits, within [`EXIT_WAIT`], or
    /// once it is killed after that.
    fn reap(&mut self) -> Option<ExitStatus> {
        let until = Instant::now() + EXIT_WAIT;
        while Instant::now() < until {
            match self.child.try_wait() {
                Ok(Some(status)) => return Some(status),
                Ok(None) => std::thread::sleep(Duration::from_millis(5)),
                Err(_) => break,
            }
        }
        self.kill()
    }

    /// Whether the helper's process has exited, killed between jobs by the
    /// host's out-of-memory killer or a stray signal, say: reaped, or a
    /// zombie whose other threads are still ending, which cannot be reaped
    /// yet but answers no job, so a job sent to it would take the blame.
    fn exited(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(Some(_))) || zombie(self.child.id())
    }

    /// Kills the helper and waits for it, so that no process is left
    /// behind; its exit status, where it reads. The signal goes before its
    /// stdin closes: a helper exits cleanly at the end of its stdin, and a
    /// clean exit would read as its making way rather than its being killed
    /// (O891).
    fn kill(&mut self) -> Option<ExitStatus> {
        let _ = self.child.kill();
        drop(self.stdin.take());
        self.child.wait().ok()
    }
}

impl Drop for Helper {
    /// Closes the helper's stdin, which it exits at, and kills it if it has
    /// not exited within [`EXIT_WAIT`].
    fn drop(&mut self) {
        drop(self.stdin.take());
        self.reap();
    }
}

/// Whether process `pid`, a child of this one not yet reaped, reads as a
/// zombie: its first thread has exited, and its others follow.
#[cfg(target_os = "linux")]
fn zombie(pid: u32) -> bool {
    std::fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|stat| {
        stat.rsplit_once(')')
            .is_some_and(|(_, state)| state.trim_start().starts_with('Z'))
    })
}

#[cfg(not(target_os = "linux"))]
fn zombie(_: u32) -> bool {
    false
}

/// The refusal of page `index`, from 0, of the file at `path`, whose job
/// stopped its helper as `stop` says, `deadline` being the job's and
/// `first` whether it was the helper's first.
fn stopped(path: &Path, index: usize, deadline: Duration, stop: Stop, first: bool) -> JobFailure {
    let (path, number) = (path.display(), index + 1);
    let sentence = match stop {
        Stop::Deadline => format!(
            "{path}: page {number} took longer than {} s to draw, so taiyaku stopped it",
            deadline.as_secs_f64()
        ),
        Stop::Memory => format!(
            "{path}: page {number} needed more memory than taiyaku allows a page, so taiyaku stopped it"
        ),
        Stop::Other | Stop::MadeWay => {
            format!("{path}: page {number} stopped its reader unexpectedly")
        }
    };
    job_failure(stop, first, sentence)
}

/// The failure of a layout job on the file at `path`, which stopped its
/// helper as `stop` says, `deadline` being the job's and `first` whether
/// it was the helper's first.
fn layout_stopped(path: &Path, deadline: Duration, stop: Stop, first: bool) -> JobFailure {
    let path = path.display();
    let sentence = match stop {
        Stop::Deadline => format!(
            "{path}: reading its page sizes and reading direction took longer than {} s, so taiyaku stopped it",
            deadline.as_secs_f64()
        ),
        Stop::Memory => format!(
            "{path}: reading its page sizes and reading direction needed more memory than taiyaku allows, so taiyaku stopped it"
        ),
        Stop::Other | Stop::MadeWay => {
            format!(
                "{path}: reading its page sizes and reading direction stopped its reader unexpectedly"
            )
        }
    };
    job_failure(stop, first, sentence)
}

/// The failure, told in `sentence`, of a job that stopped its helper as
/// `stop` says, `first` being whether it was the helper's first: only a
/// first job's memory stop is the job's own, since memory freed after
/// earlier jobs stays counted against the limit.
fn job_failure(stop: Stop, first: bool, sentence: String) -> JobFailure {
    match stop {
        Stop::Deadline => JobFailure::Stopped(Limit::Time, sentence),
        Stop::Memory if first => JobFailure::Stopped(Limit::Memory, sentence),
        Stop::Memory => JobFailure::ShortOfRoom(sentence),
        Stop::Other => JobFailure::Died(sentence),
        Stop::MadeWay => JobFailure::MadeWay(sentence),
    }
}

/// Hears a helper's stdout: the hello, then each reply, until it ends. On a
/// thread of its own, so the server can wait on it with a deadline.
fn listen(mut out: BufReader<ChildStdout>, said: &Sender<Heard>) {
    let mut next = greeting(&mut out);
    loop {
        let more = matches!(next, Heard::Hello | Heard::Reply(_));
        if said.send(next).is_err() || !more {
            return;
        }
        next = match frames::read_reply(&mut out) {
            Ok(Some(reply)) => Heard::Reply(reply),
            Ok(None) | Err(_) => Heard::Ended,
        };
    }
}

/// Reads past what a helper prints before its hello, at most
/// [`MAX_BEFORE_HELLO`] bytes, to the hello: this build's, another's, or
/// none before stdout ends.
fn greeting(out: &mut impl BufRead) -> Heard {
    let hello = frames::hello();
    let another = format!("{} ", frames::HELLO_NAME);
    let mut before = 0;
    loop {
        let room = MAX_BEFORE_HELLO - before + hello.len();
        let mut line = Vec::new();
        let Ok(read) = out.by_ref().take(room as u64).read_until(b'\n', &mut line) else {
            return Heard::Ended;
        };
        if line == hello.as_bytes() {
            return Heard::Hello;
        }
        if !line.ends_with(b"\n") {
            // Cut short by the room left, or by the end of stdout.
            return if read == room {
                Heard::Foreign
            } else {
                Heard::Ended
            };
        }
        before += read;
        if line.starts_with(another.as_bytes()) || before > MAX_BEFORE_HELLO {
            return Heard::Foreign;
        }
    }
}

/// Copies a helper's stderr to this process's, a line at a time, each line
/// naming the file, so the pipe never fills and stalls the helper; a line
/// longer than [`STDERR_TAIL`] goes in pieces. Once stderr ends, the
/// channel returned gives its last [`STDERR_TAIL`] bytes.
fn forward_stderr(stderr: ChildStderr, path: &Path) -> Receiver<Vec<u8>> {
    let name = path.display().to_string();
    let (send, tail) = mpsc::channel();
    std::thread::spawn(move || {
        let mut input = BufReader::new(stderr);
        let mut kept = Vec::new();
        loop {
            let mut line = Vec::new();
            match input
                .by_ref()
                .take(STDERR_TAIL as u64)
                .read_until(b'\n', &mut line)
            {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            let shown = line.strip_suffix(b"\n").unwrap_or(&line);
            eprintln!(
                "taiyaku: PDF reader for {name}: {}",
                String::from_utf8_lossy(shown)
            );
            kept.extend_from_slice(&line);
            kept.drain(..kept.len().saturating_sub(STDERR_TAIL));
        }
        let _ = send.send(kept);
    });
    tail
}

/// A file's pages, read through one helper at a time: the one its open
/// started, or, once a job has stopped that, a fresh one that the next job
/// starts under the limits it runs under, as the O862 design sends the jobs
/// queued behind a page that killed its helper to a fresh one.
pub(crate) struct HelperReader {
    command: HelperCommand,
    path: PathBuf,
    stamp: FileStamp,
    page_count: usize,
    /// `None` until a job needs one: where the open was given the count,
    /// and once a job has stopped the last.
    helper: Option<Helper>,
}

impl HelperReader {
    /// The file at `path`, stamped `stamp`, open in a helper `command`
    /// starts under `limits`; or, where an earlier helper's count of its
    /// pages is `known`, with no helper until a job needs one, which a page
    /// remembered as refused does not.
    pub(crate) fn open(
        command: HelperCommand,
        path: &Path,
        stamp: FileStamp,
        limits: &Limits,
        known: Option<usize>,
    ) -> Result<Self, OpenFailure> {
        let (helper, page_count) = if let Some(count) = known {
            (None, count)
        } else {
            let (helper, count) = Helper::open(&command, path, stamp, limits)?;
            (Some(helper), count)
        };
        Ok(Self {
            command,
            path: path.to_path_buf(),
            stamp,
            page_count,
            helper,
        })
    }

    /// [`HelperReader::run`], for the tests.
    #[cfg(test)]
    pub(crate) fn run_job<T>(
        &mut self,
        limits: &Limits,
        job: impl Fn(&mut Helper, &Path) -> Result<T, JobFailure>,
    ) -> Result<T, JobFailure> {
        self.run(limits, job)
    }

    /// `job` on the file's helper, as [`HelperReader::run_once`] runs it; and
    /// again on a fresh helper where the last made way as the job reached
    /// it, or ran past its memory limit after earlier jobs, neither of which
    /// proves the page to blame: so the memory limit refuses only a page a
    /// fresh helper cannot draw. A job asks its helper once, so on the fresh
    /// helper a memory stop is [`JobFailure::Stopped`], the page's own; and a
    /// second making way is taken as a death, [`JobFailure::Died`] with the
    /// page's sentence, so a helper that keeps exiting starts no more.
    fn run<T>(
        &mut self,
        limits: &Limits,
        job: impl Fn(&mut Helper, &Path) -> Result<T, JobFailure>,
    ) -> Result<T, JobFailure> {
        match self.run_once(limits, &job) {
            Err(JobFailure::MadeWay(_) | JobFailure::ShortOfRoom(_)) => {
                match self.run_once(limits, &job) {
                    Err(JobFailure::MadeWay(sentence)) => Err(JobFailure::Died(sentence)),
                    done => done,
                }
            }
            done => done,
        }
    }

    /// `job` on the file's helper, started first where none runs: none was
    /// started, the count being known, or a job stopped the last, or it
    /// ended between jobs, killed or making way, which no page is to blame
    /// for. A helper the job stops, or that has made way, is let go.
    fn run_once<T>(
        &mut self,
        limits: &Limits,
        job: &impl Fn(&mut Helper, &Path) -> Result<T, JobFailure>,
    ) -> Result<T, JobFailure> {
        if self.helper.as_mut().is_some_and(Helper::exited) {
            self.helper = None;
        }
        let mut helper = match self.helper.take() {
            Some(helper) => helper,
            None => {
                Helper::open(&self.command, &self.path, self.stamp, limits)
                    .map_err(JobFailure::NotReopened)?
                    .0
            }
        };
        let done = job(&mut helper, &self.path);
        if !matches!(
            done,
            Err(JobFailure::Stopped(..)
                | JobFailure::Died(_)
                | JobFailure::MadeWay(_)
                | JobFailure::ShortOfRoom(_))
        ) {
            self.helper = Some(helper);
        }
        done
    }
}

impl Reader for HelperReader {
    fn page_count(&self) -> usize {
        self.page_count
    }

    fn page(&mut self, index: usize, limits: &Limits) -> Result<Vec<u8>, JobFailure> {
        let deadline = limits.page_deadline;
        self.run(limits, |helper, path| helper.page(path, index, deadline))
    }

    fn height(&mut self, index: usize, limits: &Limits) -> Result<Option<u32>, JobFailure> {
        let deadline = limits.page_deadline;
        self.run(limits, |helper, path| helper.height(path, index, deadline))
    }

    fn layout(&mut self, limits: &Limits) -> Result<MemberLayout, JobFailure> {
        let deadline = limits.page_deadline;
        self.run(limits, |helper, path| helper.layout(path, deadline))
    }

    #[cfg(test)]
    fn pid(&self) -> Option<u32> {
        self.helper.as_ref().map(Helper::pid)
    }
}

/// A reader of the file at `path`, stamped `stamp`, through helpers
/// [`helper_command`] starts under `limits`, the first once a job needs it
/// where the page count is `known`: how a cache opens a PDF.
pub(crate) fn start_reader(
    path: &Path,
    stamp: FileStamp,
    limits: &Limits,
    known: Option<usize>,
) -> Result<Box<dyn Reader>, OpenFailure> {
    #[cfg(feature = "test-support")]
    let limits = &opened_under(path, limits);
    Ok(Box::new(HelperReader::open(
        helper_command(),
        path,
        stamp,
        limits,
        known,
    )?))
}

/// The directories a test has named, with how the helpers [`start_reader`]
/// starts for the files under each open them.
#[cfg(feature = "test-support")]
static OPENS_UNDER: std::sync::Mutex<Vec<(PathBuf, PdfOpens)>> = std::sync::Mutex::new(Vec::new());

/// Has the helpers [`start_reader`] starts for files under `dir` open them
/// as `opens` says; [`PdfOpens::AsUsual`] forgets `dir`.
#[cfg(feature = "test-support")]
pub(crate) fn open_under(dir: &Path, opens: PdfOpens) {
    let mut named = OPENS_UNDER
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    named.retain(|(under, _)| under != dir);
    if opens != PdfOpens::AsUsual {
        named.push((dir.to_path_buf(), opens));
    }
}

/// `limits`, as a helper [`start_reader`] starts opens the file at `path`
/// under them where a test has named a directory it is under.
#[cfg(feature = "test-support")]
fn opened_under(path: &Path, limits: &Limits) -> Limits {
    let opens = OPENS_UNDER
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .iter()
        .find(|(dir, _)| path.starts_with(dir))
        .map_or(PdfOpens::AsUsual, |&(_, opens)| opens);
    opening_as(opens, *limits)
}

/// `limits`, changed so a helper opens its file as `opens` says: the one
/// definition of each, for this crate's tests and other crates' alike.
#[cfg(any(test, feature = "test-support"))]
pub(crate) const fn opening_as(opens: PdfOpens, limits: Limits) -> Limits {
    match opens {
        PdfOpens::AsUsual => limits,
        PdfOpens::TimeOut => Limits {
            open_deadline_base: Duration::ZERO,
            open_deadline_per_gib: Duration::ZERO,
            ..limits
        },
        // The limit is the file's bytes alone, so an open that needs more
        // dies of memory.
        PdfOpens::RunOutOfMemory => Limits {
            process_base: 0,
            parse_fixed: 0,
            parse_percent_of_size: 0,
            drawing_allowance: 0,
            ..limits
        },
    }
}

/// Every file a helper was started for, once for each start, in this
/// process.
#[cfg(any(test, feature = "test-support"))]
static STARTED: std::sync::Mutex<Vec<PathBuf>> = std::sync::Mutex::new(Vec::new());

#[cfg(any(test, feature = "test-support"))]
fn started(path: &Path) {
    STARTED
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .push(path.to_path_buf());
}

/// How many helpers this process has started for the file at `path`.
#[cfg(any(test, feature = "test-support"))]
pub(crate) fn helpers_started(path: &Path) -> usize {
    STARTED
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .iter()
        .filter(|started| *started == path)
        .count()
}
