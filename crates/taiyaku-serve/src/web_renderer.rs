//! One warm renderer for a verified client build. The supervisor owns the
//! subprocess and offers its next job sender only while the wire is idle.

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    borrow::Cow,
    collections::{BTreeMap, BTreeSet},
    fmt::Write as _,
    fs::File,
    io::Read,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::{OwnedSemaphorePermit, Semaphore, oneshot},
    task::JoinHandle,
    time::{self, Instant},
};

const VERSION: u32 = 3;
const HISTORY_GUARD_VERSION: u32 = 1;
const ROUTES: [&str; 11] = [
    "library",
    "series",
    "work-curation",
    "proposals",
    "account",
    "about",
    "config-libraries",
    "config-rules",
    "config-users",
    "config-backup",
    "config-split-editions",
];
const MAX_SEED: usize = 4 * 1024 * 1024;
const MAX_REPLY: usize = 8 * 1024 * 1024;
const MAX_TITLE_FACES: usize = 12;
const MAX_TITLE_CSS: usize = 384 * 1024;
const REPLY_ID_OVERHEAD: usize = b"\"id\":\"\",".len();
const STARTUP_TIMEOUT: Duration = Duration::from_secs(2);
const MIN_BACKOFF: Duration = Duration::from_millis(100);
const MAX_BACKOFF: Duration = Duration::from_secs(5);

#[derive(Debug)]
struct Pair {
    worker: PathBuf,
    template: String,
    title_css_at: usize,
    title_faces: Vec<TitleFace>,
    css: BTreeMap<String, Vec<String>>,
    build_id: String,
    theme_version: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct PairMetadata {
    version: u32,
    build_id: String,
    css: BTreeMap<String, Vec<String>>,
    history_guard: HistoryGuardMetadata,
    first_css: FirstCssMetadata,
    title_faces: Vec<TitleFaceAsset>,
    title_coverage: Vec<TitleCoverage>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct TitleFaceAsset {
    file: String,
    bytes: usize,
    ranges: String,
}

#[derive(Debug)]
struct TitleFace {
    ranges: Vec<(u32, u32)>,
    asset: Option<TitleFaceAsset>,
    overlay: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TitleCoverage {
    font_sha256: String,
    ranges: Vec<(u32, u32)>,
}

impl TitleFace {
    fn covers(&self, codepoint: u32) -> bool {
        let index = self.ranges.partition_point(|&(_, end)| end < codepoint);
        self.ranges
            .get(index)
            .is_some_and(|&(start, _)| start <= codepoint)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FirstCssMetadata {
    original: String,
    // A replacement stylesheet from an older pair cannot serve as an overlay.
    overlay: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct HistoryGuardMetadata {
    version: u32,
    theme_sha256: String,
}

impl Pair {
    fn discover(web_root: &Path) -> Option<Self> {
        let web = web_root.canonicalize().ok()?;
        let mut sibling = web.file_name()?.to_os_string();
        sibling.push("-renderer");
        let renderer = web.with_file_name(sibling);
        if !renderer.symlink_metadata().ok()?.is_dir() {
            return None;
        }
        let worker = renderer.join("worker.mjs");
        if !worker.symlink_metadata().ok()?.is_file() {
            return None;
        }
        let metadata: PairMetadata =
            serde_json::from_slice(&read_artifact(&renderer.join("pair.json"), 256 * 1024)?)
                .ok()?;
        if metadata.version != VERSION
            || metadata.history_guard.version != HISTORY_GUARD_VERSION
            || !ROUTES.iter().all(|route| metadata.css.contains_key(*route))
        {
            return None;
        }
        let template =
            String::from_utf8(read_artifact(&web.join("index.html"), 1024 * 1024)?).ok()?;
        let build_id = digest(template.as_bytes());
        if metadata.build_id != build_id
            || !metadata
                .css
                .values()
                .flatten()
                .all(|file| valid_css(&web, file))
        {
            return None;
        }
        let theme = read_artifact(&web.join("theme.js"), 64 * 1024)?;
        let theme_version = digest(&theme);
        if theme.is_empty() || theme_version != metadata.history_guard.theme_sha256 {
            return None;
        }
        let (template, title_css_at, overlay_css) = metadata.first_css.apply(&web, &template)?;
        let title_faces = metadata.first_css.title_faces(
            &web,
            metadata.title_faces,
            metadata.title_coverage,
            &overlay_css,
        )?;
        Some(Self {
            worker,
            template,
            title_css_at,
            title_faces,
            css: metadata.css,
            build_id,
            theme_version,
        })
    }
}

impl FirstCssMetadata {
    fn apply(&self, web: &Path, template: &str) -> Option<(String, usize, String)> {
        if !valid_css(web, &self.original) || !valid_css(web, &self.overlay) {
            return None;
        }
        let css = read_artifact(&web.join(&self.overlay), 1024 * 1024)?;
        let hash = digest(&css);
        if css.is_empty() || self.overlay != format!("assets/first-paint-{}.css", &hash[..8]) {
            return None;
        }
        let href = format!(r#"href="/{}""#, self.original);
        let (before, after) = template.split_once(&href)?;
        let (_, link) = before.rsplit_once("<link ")?;
        if !link.contains(r#"rel="stylesheet""#) || link.contains('>') || after.contains(&href) {
            return None;
        }
        let (end_of_link, rest) = after.split_once('>')?;
        if end_of_link.contains('<') {
            return None;
        }
        let title_css_at = before.len() + href.len() + end_of_link.len() + 1;
        let template = format!(
            r#"{before}{href}{end_of_link}><link rel="stylesheet" href="/{}">{rest}"#,
            self.overlay
        );
        Some((template, title_css_at, String::from_utf8(css).ok()?))
    }

    fn title_faces(
        &self,
        web: &Path,
        assets: Vec<TitleFaceAsset>,
        coverage: Vec<TitleCoverage>,
        overlay_css: &str,
    ) -> Option<Vec<TitleFace>> {
        let entry =
            String::from_utf8(read_artifact(&web.join(&self.original), 1024 * 1024)?).ok()?;
        let mut assets = assets.into_iter();
        let mut coverage = coverage.into_iter();
        let mut faces = Vec::new();
        let mut overlay = None;
        let mut files = BTreeSet::new();
        // Compare in entry order so a stale or reordered manifest cannot
        // change the precedence of overlapping ranges.
        for declaration in entry.split("@font-face{").skip(1) {
            let (rule, _) = declaration.split_once('}')?;
            let descriptors = rule.split(';');
            if ![
                "font-family:Shippori Mincho B1",
                "font-style:normal",
                "font-weight:600",
            ]
            .iter()
            .all(|name| descriptors.clone().any(|value| value == *name))
            {
                continue;
            }
            let (before_src, source) = rule.split_once(";src:url(")?;
            let (url, after_src) = source.split_once(')')?;
            let ranges = after_src.rsplit_once(";unicode-range:")?.1;
            let inline = url.strip_prefix("data:font/woff2;base64,");
            let bytes = match inline {
                Some(payload) => STANDARD.decode(payload).ok()?,
                None => packaged_font(web, url)?,
            };
            let is_overlay = url.starts_with("/assets/shippori-mincho-b1-latin-600-normal-");
            let mut face = TitleFace {
                ranges: coverage.next()?.validate(ranges, &bytes)?,
                asset: None,
                overlay: is_overlay,
            };
            if is_overlay {
                let rule = inline_face(before_src, after_src, &bytes);
                if overlay.is_some() || !overlay_css.lines().any(|line| line == rule) {
                    return None;
                }
                // The existing Latin overlay wins even over a later entry face.
                overlay = Some(face);
                continue;
            }
            if inline.is_none() {
                let asset = assets.next()?;
                if !files.insert(asset.file.clone())
                    || asset.ranges != ranges
                    || !asset.matches(web, before_src, after_src, &bytes)
                {
                    return None;
                }
                face.asset = Some(asset);
            }
            faces.push(face);
        }
        faces.extend(overlay);
        (assets.next().is_none() && coverage.next().is_none()).then_some(faces)
    }
}

impl TitleCoverage {
    fn validate(self, declared: &str, font: &[u8]) -> Option<Vec<(u32, u32)>> {
        if !font.starts_with(b"wOF2") || self.font_sha256 != digest(font) {
            return None;
        }
        let mut declared = declared
            .split(',')
            .map(unicode_range)
            .collect::<Option<Vec<_>>>()?;
        declared.sort_unstable();
        let mut union: Vec<(u32, u32)> = Vec::new();
        for (start, end) in declared {
            if let Some(last) = union.last_mut()
                && start <= last.1 + 1
            {
                last.1 = last.1.max(end);
            } else {
                union.push((start, end));
            }
        }
        if self.ranges.windows(2).any(|pair| pair[0].1 >= pair[1].0)
            || self.ranges.iter().any(|&(start, end)| {
                start > end || !union.iter().any(|&(low, high)| low <= start && end <= high)
            })
        {
            return None;
        }
        Some(self.ranges)
    }
}

impl TitleFaceAsset {
    fn matches(&self, web: &Path, before_src: &str, after_src: &str, font: &[u8]) -> bool {
        if !valid_css(web, &self.file) {
            return false;
        }
        let Some(css) = read_artifact(&web.join(&self.file), 1024 * 1024) else {
            return false;
        };
        if css.len() != self.bytes
            || self.file != format!("assets/title-face-{}.css", &digest(&css)[..8])
        {
            return false;
        }
        css == inline_face(before_src, after_src, font).as_bytes()
    }
}

fn inline_face(before_src: &str, after_src: &str, font: &[u8]) -> String {
    let payload = STANDARD.encode(font);
    format!("@font-face{{{before_src};src:url(data:font/woff2;base64,{payload}){after_src}}}")
}

fn packaged_font(web: &Path, url: &str) -> Option<Vec<u8>> {
    let file = url.strip_prefix('/')?;
    if !valid_asset(web, file, ".woff2") {
        return None;
    }
    let bytes = read_artifact(&web.join(file), 1024 * 1024)?;
    bytes.starts_with(b"wOF2").then_some(bytes)
}

fn unicode_range(range: &str) -> Option<(u32, u32)> {
    let value = range.strip_prefix("U+")?;
    let hex = |text: &str| {
        (text.len() <= 6 && text.bytes().all(|byte| byte.is_ascii_hexdigit()))
            .then(|| u32::from_str_radix(text, 16).ok())
            .flatten()
    };
    let (start, end) = if let Some((start, end)) = value.split_once('-') {
        (hex(start)?, hex(end)?)
    } else if let Some((prefix, _)) = value.split_once('?') {
        if !value[prefix.len()..].bytes().all(|byte| byte == b'?') {
            return None;
        }
        (
            hex(&value.replace('?', "0"))?,
            hex(&value.replace('?', "F"))?,
        )
    } else {
        (hex(value)?, hex(value)?)
    };
    (start <= end && end <= 0x10_ffff).then_some((start, end))
}

fn digest(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .fold(String::new(), |mut hex, byte| {
            let _ = write!(hex, "{byte:02x}");
            hex
        })
}

fn read_artifact(path: &Path, max: u64) -> Option<Vec<u8>> {
    if !path.symlink_metadata().ok()?.is_file() {
        return None;
    }
    let mut bytes = Vec::new();
    File::open(path)
        .ok()?
        .take(max + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    (bytes.len() as u64 <= max).then_some(bytes)
}

fn valid_css(web: &Path, file: &str) -> bool {
    valid_asset(web, file, ".css")
}

fn valid_asset(web: &Path, file: &str, extension: &str) -> bool {
    let Some(stem) = file
        .strip_prefix("assets/")
        .and_then(|name| name.strip_suffix(extension))
    else {
        return false;
    };
    if !stem
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte))
        || stem.len() <= 9
        || stem.as_bytes()[stem.len() - 9] != b'-'
        || !stem.as_bytes()[stem.len() - 8..]
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_".contains(byte))
    {
        return false;
    }
    let asset = web.join(file);
    asset.canonicalize().is_ok_and(|target| target == asset) && asset.is_file()
}

fn node_path() -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    let binary = if cfg!(windows) { "node.exe" } else { "node" };
    std::env::split_paths(&path)
        .filter(|dir| dir.is_absolute())
        .map(|dir| dir.join(binary))
        .find(|file| file.is_file())
}

type Ready = Arc<Mutex<Option<oneshot::Sender<Job>>>>;

#[derive(Debug)]
pub(crate) struct WebRenderer {
    pair: Pair,
    ready: Ready,
    admission: Arc<Semaphore>,
    supervisor: tokio::sync::Mutex<Option<Supervisor>>,
}

#[derive(Debug)]
struct Supervisor {
    stop: Option<oneshot::Sender<()>>,
    task: JoinHandle<()>,
}

impl WebRenderer {
    /// Resolve the trusted sibling at startup and warm the worker on the
    /// current Tokio runtime. No slot is available until its handshake passes.
    pub(crate) fn discover(web_root: &Path) -> Option<Self> {
        tokio::runtime::Handle::try_current().ok()?;
        Some(Self::start(Pair::discover(web_root)?, node_path()?))
    }

    #[cfg(all(test, unix))]
    pub(crate) async fn start_test_shell(web_root: &Path) -> Self {
        let renderer = Self::start(Pair::discover(web_root).unwrap(), PathBuf::from("/bin/sh"));
        renderer.wait_until_ready().await;
        renderer
    }

    #[cfg(all(test, unix))]
    pub(crate) async fn wait_until_ready(&self) {
        time::timeout(Duration::from_secs(5), async {
            loop {
                if self
                    .ready
                    .try_lock()
                    .is_ok_and(|ready| ready.as_ref().is_some_and(|submit| !submit.is_closed()))
                {
                    break;
                }
                time::sleep(Duration::from_millis(2)).await;
            }
        })
        .await
        .expect("worker should become ready");
    }

    fn start(pair: Pair, program: PathBuf) -> Self {
        let ready = Ready::default();
        let (stop, stopping) = oneshot::channel();
        let task = tokio::spawn(supervise(
            program,
            pair.worker.clone(),
            pair.build_id.clone(),
            ready.clone(),
            stopping,
        ));
        Self {
            pair,
            ready,
            admission: Arc::new(Semaphore::new(1)),
            supervisor: tokio::sync::Mutex::new(Some(Supervisor {
                stop: Some(stop),
                task,
            })),
        }
    }

    pub(crate) fn template(&self, title_css: &[String]) -> Cow<'_, str> {
        if title_css.is_empty() {
            return Cow::Borrowed(&self.pair.template);
        }
        let (before, after) = self.pair.template.split_at(self.pair.title_css_at);
        let mut html = String::with_capacity(self.pair.template.len());
        html.push_str(before);
        for file in title_css {
            let _ = write!(html, r#"<link rel="stylesheet" href="/{file}">"#);
        }
        html.push_str(after);
        Cow::Owned(html)
    }

    pub(crate) fn title_css<'a>(
        &self,
        titles: impl Iterator<Item = &'a str>,
    ) -> Option<Vec<String>> {
        let mut glyphs = BTreeSet::new();
        let mut selected = BTreeMap::new();
        let mut inline_hits = Vec::new();
        let mut bytes = 0;
        for c in titles.flat_map(str::chars) {
            let codepoint = u32::from(c);
            if !glyphs.insert(codepoint) {
                continue;
            }
            // Match CSS source precedence, including faces already served
            // inline. Keep the selected links in the original source order.
            let Some((index, face)) = self
                .pair
                .title_faces
                .iter()
                .enumerate()
                .rfind(|(_, face)| face.covers(codepoint))
            else {
                continue;
            };
            let Some(asset) = &face.asset else {
                if !face.overlay {
                    inline_hits.push((index, codepoint));
                }
                continue;
            };
            if selected.insert(index, &asset.file).is_none() {
                bytes += asset.bytes;
                if selected.len() > MAX_TITLE_FACES || bytes > MAX_TITLE_CSS {
                    return None;
                }
            }
        }
        // A copied rule comes after the entry stylesheet. If it would
        // replace a later inline face for a title glyph, keep the entry order.
        if inline_hits.iter().any(|&(inline, glyph)| {
            selected
                .range(..inline)
                .any(|(&index, _)| self.pair.title_faces[index].covers(glyph))
        }) {
            return None;
        }
        Some(selected.into_values().cloned().collect())
    }

    pub(crate) fn theme_version(&self) -> &str {
        &self.pair.theme_version
    }

    /// Paths are client-root-relative and ready to use with a leading slash.
    pub(crate) fn css(&self, route: &str) -> Option<&[String]> {
        self.pair.css.get(route).map(Vec::as_slice)
    }

    /// Admission neither waits for a worker nor queues behind a reservation.
    pub(crate) fn try_reserve(&self) -> Option<RenderSlot> {
        let permit = Arc::clone(&self.admission).try_acquire_owned().ok()?;
        let submit = self.ready.try_lock().ok()?.take()?;
        (!submit.is_closed()).then_some(RenderSlot {
            submit,
            _permit: permit,
        })
    }

    /// Also signalled on drop. Await this at server shutdown to finish reaping
    /// the child before the runtime goes away.
    pub(crate) async fn shutdown(&self) {
        let mut supervisor = self.supervisor.lock().await;
        if let Some(control) = supervisor.as_mut() {
            control.stop.take();
            let _ = (&mut control.task).await;
            supervisor.take();
        }
    }
}

#[derive(Debug)]
pub(crate) struct RenderSlot {
    submit: oneshot::Sender<Job>,
    // A replacement child can offer a new sender while a snapshot still runs.
    _permit: OwnedSemaphorePermit,
}

impl RenderSlot {
    pub(crate) async fn render(
        self,
        seed: &[u8],
        deadline: Instant,
    ) -> Result<RenderedDocument, RenderError> {
        if seed.is_empty() || seed.len() > MAX_SEED || seed.contains(&b'\n') {
            return Err(RenderError::Seed);
        }
        if deadline <= Instant::now() {
            return Err(RenderError::Timeout);
        }
        let (reply, receive) = oneshot::channel();
        self.submit
            .send(Job {
                seed: seed.to_vec(),
                deadline,
                reply,
            })
            .map_err(|_| RenderError::Unavailable)?;
        time::timeout_at(deadline, receive)
            .await
            .map_err(|_| RenderError::Timeout)?
            .map_err(|_| RenderError::Unavailable)?
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct RenderedDocument {
    pub(crate) html: String,
    pub(crate) title_order: Option<Vec<String>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RenderError {
    Seed,
    Timeout,
    Unavailable,
    Protocol,
    Worker,
}

#[derive(Debug)]
struct Job {
    seed: Vec<u8>,
    deadline: Instant,
    reply: oneshot::Sender<Result<RenderedDocument, RenderError>>,
}

async fn supervise(
    program: PathBuf,
    script: PathBuf,
    build_id: String,
    ready: Ready,
    mut stopping: oneshot::Receiver<()>,
) {
    let mut backoff = MIN_BACKOFF;
    loop {
        if let Ok(mut worker) = Worker::spawn(&program, &script) {
            let stopped = tokio::select! {
                biased;
                _ = &mut stopping => true,
                () = worker.serve(&build_id, &ready, &mut backoff) => false,
            };
            ready.lock().unwrap().take();
            let _ = worker.child.start_kill();
            let _ = worker.child.wait().await;
            if stopped {
                return;
            }
        }
        tokio::select! {
            _ = &mut stopping => return,
            () = time::sleep(backoff) => {}
        }
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}

struct Worker {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Handshake {
    version: u32,
    build_id: String,
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Reply {
    Html {
        id: String,
        html: String,
        #[serde(rename = "titleOrder")]
        title_order: Option<Vec<String>>,
    },
    Error {
        id: String,
        error: WorkerError,
    },
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum WorkerError {
    InvalidSeed,
    RenderFailed,
    ReplyTooLarge,
}

impl Worker {
    fn spawn(program: &Path, script: &Path) -> std::io::Result<Self> {
        let mut child = Command::new(program)
            .arg(script)
            .env_clear()
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()?;
        let input = child.stdin.take().expect("piped stdin");
        let output = BufReader::new(child.stdout.take().expect("piped stdout"));
        Ok(Self {
            child,
            input,
            output,
        })
    }

    async fn serve(&mut self, build_id: &str, ready: &Ready, backoff: &mut Duration) {
        let frame = time::timeout(STARTUP_TIMEOUT, read_frame(&mut self.output, 1024)).await;
        let Ok(Ok(frame)) = frame else { return };
        let Ok(hello) = serde_json::from_slice::<Handshake>(&frame) else {
            return;
        };
        if hello.version != VERSION || hello.build_id != build_id {
            return;
        }

        for serial in 1..=u64::MAX {
            let (submit, receive) = oneshot::channel();
            *ready.lock().unwrap() = Some(submit);
            let job = tokio::select! {
                biased;
                // There should be neither output nor EOF between jobs.
                _ = self.output.fill_buf() => return,
                job = receive => job,
            };
            let Ok(Job {
                seed,
                deadline,
                mut reply,
            }) = job
            else {
                // A reservation dropped before sending a job has touched no pipe.
                continue;
            };
            let id = serial.to_string();
            let result = tokio::select! {
                biased;
                () = reply.closed() => return,
                () = time::sleep_until(deadline) => Err(RenderError::Timeout),
                result = self.exchange(&id, &seed) => result,
            };
            if !finish_job(reply, result, deadline) {
                return;
            }
            *backoff = MIN_BACKOFF;
        }
    }

    async fn exchange(&mut self, id: &str, seed: &[u8]) -> Result<RenderedDocument, RenderError> {
        let prefix = format!("{{\"id\":\"{id}\",\"seed\":");
        for bytes in [prefix.as_bytes(), seed, b"}\n"] {
            self.input
                .write_all(bytes)
                .await
                .map_err(|_| RenderError::Unavailable)?;
        }
        let frame = read_frame(&mut self.output, MAX_REPLY + REPLY_ID_OVERHEAD + id.len()).await?;
        if !self.output.buffer().is_empty() {
            return Err(RenderError::Protocol);
        }
        let reply = serde_json::from_slice(&frame).map_err(|_| RenderError::Protocol)?;
        let reply_id = match &reply {
            Reply::Html { id, .. } | Reply::Error { id, .. } => id,
        };
        if reply_id != id {
            return Err(RenderError::Protocol);
        }
        match reply {
            Reply::Html {
                html, title_order, ..
            } => Ok(RenderedDocument { html, title_order }),
            Reply::Error {
                error: WorkerError::ReplyTooLarge,
                ..
            } => Err(RenderError::Protocol),
            Reply::Error { .. } => Err(RenderError::Worker),
        }
    }
}

fn finish_job(
    reply: oneshot::Sender<Result<RenderedDocument, RenderError>>,
    result: Result<RenderedDocument, RenderError>,
    deadline: Instant,
) -> bool {
    // Decoding can cross the deadline without yielding to the timer.
    let result = if deadline <= Instant::now() {
        Err(RenderError::Timeout)
    } else {
        result
    };
    // Only complete, expected reply frames leave this connection usable.
    let reusable = matches!(result, Ok(_) | Err(RenderError::Worker));
    reply.send(result).is_ok() && reusable
}

async fn read_frame(
    output: &mut BufReader<ChildStdout>,
    max: usize,
) -> Result<Vec<u8>, RenderError> {
    let mut frame = Vec::new();
    loop {
        let bytes = output
            .fill_buf()
            .await
            .map_err(|_| RenderError::Unavailable)?;
        if bytes.is_empty() {
            return Err(RenderError::Protocol);
        }
        let newline = bytes.iter().position(|&byte| byte == b'\n');
        let count = newline.unwrap_or(bytes.len());
        if count > max - frame.len() {
            return Err(RenderError::Protocol);
        }
        frame.extend_from_slice(&bytes[..count]);
        output.consume(count + usize::from(newline.is_some()));
        if newline.is_some() {
            return Ok(frame);
        }
    }
}

#[cfg(test)]
mod tests;
