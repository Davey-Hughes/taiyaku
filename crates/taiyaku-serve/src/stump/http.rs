//! Reaching a Stump instance, and the seam that lets tests not.
//!
//! Every call goes through `Transport`, so the whole of `stump` is testable
//! against recorded responses and the suite does not depend on the storage
//! server being up. The one test that talks to a real instance is the gated
//! equivalence check.

use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use ureq::Body;
use ureq::http::Response;

/// One Stump instance, reachable.
///
/// The base URL is configured and never taken from a response. Stump's own
/// `ImageRef.url` emits its internally configured address, even on an
/// instance served publicly over https, so believing it would send every
/// page fetch somewhere unreachable.
pub trait Transport: Send + Sync + std::fmt::Debug {
    /// POST a JSON document to a path below the base URL, and read the reply.
    fn post_json(&self, path: &str, body: &str) -> Result<Vec<u8>, String>;

    /// GET a path below the base URL as bytes, with its status and type.
    ///
    /// The status is returned rather than raised because a 404 from a page
    /// route is an answer — "this book has no page N" — and the caller says
    /// so better than a transport error could.
    fn get_bytes(&self, path: &str) -> Result<(u16, String, Vec<u8>), String>;
}

/// The real thing: `ureq`, blocking, with a bearer token.
///
/// Blocking is deliberate. `PageSource` is synchronous and the boundary to
/// async is `spawn_blocking` at the router, so a blocking client is the one
/// that does not need a runtime it cannot have.
#[derive(Debug)]
pub struct UreqTransport {
    base: String,
    key: String,
    shared: Mutex<Shared>,
}

/// What one request leaves the next.
#[derive(Debug)]
struct Shared {
    /// Kept for its connection pool: a request travels a connection an earlier
    /// one left open. `ureq::get` and `ureq::post` each run on an agent of
    /// their own, so through them every request opens a connection and, over
    /// https, negotiates it.
    agent: ureq::Agent,
    /// When `agent` was made, which is before any connection in its pool was
    /// last used.
    made: Instant,
}

impl Shared {
    fn new() -> Self {
        Self {
            // `ureq`'s defaults, which its free functions run on too: each
            // request sets what it needs over them.
            agent: ureq::Agent::new_with_defaults(),
            made: Instant::now(),
        }
    }
}

/// How old the shared agent may be when a request takes it, and so a bound on
/// how long a connection lent from its pool has been idle.
///
/// `ureq` probes a connection before it lends it, which finds one the instance
/// has closed but not one whose path has gone silent: a request on that waits
/// out its timeout, and a page's failure then sends every page to disk for
/// `composite::DOWN_COOLDOWN`. `ureq` 3.3.0's `max_idle_age` bounds nothing,
/// as its pool measures every age as zero. `Instant` stands still while a Linux
/// host is suspended, so time asleep is not counted.
const MAX_AGENT_AGE: Duration = Duration::from_secs(15);

/// Pages in this corpus reach 430 MB, and `ureq` reads at most 10 MB unless
/// told otherwise — so a default read would truncate the largest pages into a
/// corrupt image rather than failing.
const MAX_PAGE_BYTES: u64 = 512 * 1024 * 1024;

/// How much of a GraphQL reply may be read.
///
/// Named rather than left inline in `post_json` for the reason `MAX_PAGE_BYTES`
/// is: it is a bound, and a bound nothing can name is a bound nothing can
/// assert. Much smaller than the page limit because these replies are library
/// metadata — ids, titles and page counts — not images.
const MAX_REPLY_BYTES: u64 = 16 * 1024 * 1024;

/// How long a page fetch may take before it is treated as a failure.
///
/// Paired with `composite::DOWN_COOLDOWN`, which must be **longer** than this.
/// The latch suppresses attempts only after a failure has returned, so with a
/// downed instance a reader meets one full timeout per cooldown; a cooldown
/// shorter than the timeout means it meets one almost continuously.
pub const GET_TIMEOUT_SECONDS: u64 = 20;

impl UreqTransport {
    /// `base` is the scheme, host and port, with no trailing slash.
    pub fn new(base: impl Into<String>, key: impl Into<String>) -> Self {
        let base = base.into();
        Self {
            base: base.trim_end_matches('/').to_string(),
            key: key.into(),
            shared: Mutex::new(Shared::new()),
        }
    }

    /// The agent a request beginning now is sent on.
    ///
    /// One of [`MAX_AGENT_AGE`] is replaced here, for this request and every
    /// later one: a request right behind this must not find the old pool. The
    /// age counts from when it was made, not from the last request, since the
    /// pool lends the connection unused for longest: while requests keep coming,
    /// one of several is idle for longer than the pause between two. A request
    /// still running on the old agent keeps its connection, which closes when
    /// it is done.
    fn agent(&self) -> ureq::Agent {
        let mut shared = self.shared.lock().unwrap_or_else(PoisonError::into_inner);
        if shared.made.elapsed() >= MAX_AGENT_AGE {
            *shared = Shared::new();
        }
        shared.agent.clone()
    }

    /// `send`'s answer within `timeout`. `send` is given the agent to send on
    /// and the time it has.
    ///
    /// **Sent once more where the connection was lost**, on an agent of its own,
    /// since the pool's other connections may be lost too: the instance can
    /// close one after `ureq` has probed it, which does not mean the instance is
    /// down. A refused connection or a timeout does, and is not tried again.
    /// Every request here only reads, the GraphQL query among them, so one may
    /// be sent twice.
    fn answered(
        &self,
        timeout: Duration,
        send: impl Fn(&ureq::Agent, Duration) -> Result<Response<Body>, ureq::Error>,
    ) -> Result<Response<Body>, ureq::Error> {
        use std::io::ErrorKind::{BrokenPipe, ConnectionAborted, ConnectionReset, UnexpectedEof};

        let began = Instant::now();
        match send(&self.agent(), timeout) {
            Err(ureq::Error::Io(lost))
                if matches!(
                    lost.kind(),
                    BrokenPipe | ConnectionAborted | ConnectionReset | UnexpectedEof
                ) =>
            {
                let left = timeout.saturating_sub(began.elapsed());
                send(&ureq::Agent::new_with_defaults(), left)
            }
            answer => answer,
        }
    }

    fn url(&self, path: &str) -> String {
        format!("{}{path}", self.base)
    }

    fn bearer(&self) -> String {
        format!("Bearer {}", self.key)
    }
}

impl Transport for UreqTransport {
    fn post_json(&self, path: &str, body: &str) -> Result<Vec<u8>, String> {
        let mut response = self
            .answered(Duration::from_secs(30), |agent, timeout| {
                agent
                    .post(self.url(path))
                    .header("Authorization", self.bearer())
                    .header("Content-Type", "application/json")
                    .config()
                    .timeout_global(Some(timeout))
                    .build()
                    .send(body)
            })
            .map_err(|e| format!("stump: POST {path}: {e}"))?;
        response
            .body_mut()
            .with_config()
            .limit(MAX_REPLY_BYTES)
            .read_to_vec()
            .map_err(|e| format!("stump: POST {path}: reading reply: {e}"))
    }

    fn get_bytes(&self, path: &str) -> Result<(u16, String, Vec<u8>), String> {
        // Shorter than it looks like it should be, deliberately. This is
        // the longest a reader waits before the composite gives up and
        // reads the page off disk instead, and the request-path latch
        // only suppresses attempts once a failure has *returned* — so
        // this timeout, not the cooldown, is what bounds the worst stall
        // a downed Stump can inflict. The pages it fetches are ordinary
        // manga scans of a megabyte or two; the corpus's 430 MB pages are
        // read locally and never travel this path.
        let timeout = Duration::from_secs(GET_TIMEOUT_SECONDS);
        let mut response = self
            .answered(timeout, |agent, timeout| {
                agent
                    .get(self.url(path))
                    .header("Authorization", self.bearer())
                    .config()
                    // A 404 from a page route is an answer, not a transport
                    // failure.
                    .http_status_as_error(false)
                    .timeout_global(Some(timeout))
                    .build()
                    .call()
            })
            .map_err(|e| format!("stump: GET {path}: {e}"))?;

        let status = response.status().as_u16();
        let content_type = response
            .headers()
            .get("Content-Type")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("application/octet-stream")
            .to_string();
        let bytes = response
            .body_mut()
            .with_config()
            .limit(MAX_PAGE_BYTES)
            .read_to_vec()
            .map_err(|e| format!("stump: GET {path}: reading body: {e}"))?;
        Ok((status, content_type, bytes))
    }
}

#[cfg(test)]
mod ureq_tests;

#[cfg(test)]
pub(crate) mod test_support;
