//! The browser's half of the guard: a cookie, an origin check, and the two
//! routes that start and end a session.
//!
//! An OPDS client needs none of the cookie — it sends `Authorization: Basic` and
//! is answered by `auth::from_basic`. The cookie is here because a browser
//! cannot hold a credential the way Panels can, and it brings a problem a
//! header does not: it is sent by the browser whether or not the page asking
//! for it is ours. [`origin_is_acceptable`] is the whole of the answer to that.
//!
//! The permits a password verify runs under are here as well
//! ([`VerifyLimit`]), and both halves take them.
//!
//! Spec A2 §4 is the design.

use axum::extract::{ConnectInfo, Request, State};
use axum::http::{Extensions, HeaderMap, Method, StatusCode, Uri, header, uri::Authority};
use axum::response::{IntoResponse as _, Response};
use std::net::{Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex, PoisonError};
use taiyaku_library::credential::WorkingMemory;

use crate::ServeState;
use crate::auth::Principal;

pub(crate) const COOKIE_NAME: &str = "taiyaku_session";
const MAX_AGE_SECS: i64 = taiyaku_library::account::SESSION_DAYS * 24 * 60 * 60;

/// What `serve` knows about the deployment it sits in, and the permits its
/// password verifies run under.
///
/// Small on purpose: spec A2 §11 puts TLS in a reverse proxy, so none of it is
/// here. §6 is the whole of what this server knows about being behind one.
#[derive(Debug, Clone, Default)]
pub struct AuthConfig {
    /// Whether the session cookie carries `Secure`.
    ///
    /// Configuration rather than environment: a trusted proxy implies TLS
    /// terminated in front of this server (§6), and `--insecure-cookies` is the
    /// deliberate opt-out for a plain-HTTP private network.
    pub secure_cookies: bool,
    /// Whether the unauthenticated claim route exists at all (§5, Task 9).
    pub allow_web_setup: bool,
    /// Whether anybody may read here through a temporary account
    /// (`POST /api/demo`).
    pub demo: bool,
    /// How many visitors that lets in at a time.
    pub demo_visitors: VisitorCap,
    /// The privacy policy its start page links to, or none: whoever runs a demo
    /// answers for what it keeps, so only they can name one.
    pub demo_privacy_url: Option<PrivacyUrl>,
    /// The peers whose `X-Forwarded-For` is believed (§6).
    ///
    /// **A list of ranges rather than a boolean**, because a boolean
    /// `--behind-proxy` would have to trust the header from whatever connected,
    /// which on a misconfigured deployment means trusting the internet. Empty is
    /// the default and trusts nobody, so an unconfigured server rate-limits on
    /// the address that actually connected.
    pub trusted_proxies: Vec<crate::auth::Cidr>,
    /// The permits a password verify runs under (O57). See [`VerifyLimit`]
    /// for why they are here and not in a `static`.
    pub verifies: VerifyLimit,
}

/// How many visitors a demo holds at a time. A type of its own for its default,
/// since a cap of 0 would be a demo that is always busy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VisitorCap(pub i64);

impl Default for VisitorCap {
    fn default() -> Self {
        Self(taiyaku_library::account::VISITORS_AT_MOST)
    }
}

/// The address of a demo's privacy policy, which a browser opens as a page
/// elsewhere: an `http` or `https` address with a host and no impossible port. A
/// type of its own so that no other reaches the page, where a `javascript:` one
/// would be a script.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrivacyUrl(String);

impl PrivacyUrl {
    /// `text`, kept as it was written, or `None` where it is no such address.
    #[must_use]
    pub fn parse(text: &str) -> Option<Self> {
        // By hand, since `Uri` drops a fragment without reading it.
        if text.contains(|c: char| c.is_whitespace() || c.is_control()) {
            return None;
        }
        let uri: Uri = text.parse().ok()?;
        // `Uri` gives these two in lower case, however they were written.
        let web = matches!(uri.scheme_str(), Some("http" | "https"));
        let authority = uri.authority()?;
        let host = authority.host();
        // `Uri` lets anything follow the host, where a browser wants a port.
        let port = authority
            .as_str()
            .rsplit('@')
            .next()?
            .strip_prefix(host)?
            .trim_start_matches(':');
        let port = port.bytes().all(|b| b.is_ascii_digit())
            && (port.is_empty() || port.parse::<u16>().is_ok());
        (web && !host.is_empty() && port).then(|| Self(text.to_owned()))
    }

    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// How many password verifies one server runs at once, and so the most
/// working memories it makes (O57).
///
/// **What it bounds is memory.** A verify runs argon2 in a [`WorkingMemory`],
/// which for a hash this server made is as large as `credential`'s memory
/// cost. The memory is its permit's for as long as the permit is held, and a
/// server makes a new one only when every one it has is in a permit holder's
/// hands. So it never makes more of them than this, and it keeps the ones it
/// has made. Without the permits every request of a burst would run in a
/// buffer of its own. With them a request past the count waits its turn as a
/// future on the runtime, holding no memory and no thread (O214).
///
/// The count is a decision and not a measurement. The memory it bounds does
/// not depend on how fast the host is.
///
/// **Of hashes, only a password change's**, made in its verify's memory. The
/// other routes that set a password hash it while they hold the library's one
/// connection, so one at a time, and take no permit. They hash in a memory
/// `credential::hash_password` keeps for the process: one for as long as they
/// run one at a time, and the only one here that is not a permit's.
pub(crate) const MAX_CONCURRENT_VERIFIES: usize = 4;

/// The permits a password verify runs under, [`MAX_CONCURRENT_VERIFIES`] of
/// them for each server, and the working memories those verifies run in.
///
/// **A field of [`AuthConfig`] rather than a `static`**, so that each
/// `ServeState` has its own. One process serves one library, so in `serve`
/// the two are the same thing. In the tests they are not: a test holds every
/// permit of its own server to see what waits for one, and with a `static` it
/// would hold every other test's too wherever tests share a process, which is
/// how `.cargo/mutants.toml` runs them. `cover::tests`' `ONE_HOLDER` is what
/// that costs a `static`.
///
/// Cloning shares the permits and the memories, so a copy of the
/// configuration is not a second limit.
#[derive(Debug, Clone)]
pub struct VerifyLimit(Arc<Verifies>);

/// What every clone of one [`VerifyLimit`] shares.
#[derive(Debug)]
struct Verifies {
    /// Awaited, not blocked on, and in an `Arc` so that a held permit is
    /// `'static` and moves into the `spawn_blocking` task that verifies.
    permits: Arc<tokio::sync::Semaphore>,
    /// The working memories no permit is holding.
    ///
    /// **A server never makes more of them than it has permits.** Only a
    /// permit holder takes one from here or makes one, it makes one only when
    /// there is none here to take, and it puts its own back before its permit
    /// is anyone else's. So whenever one is made, every memory made before it
    /// is held by another permit holder, and there are fewer of those than
    /// there are permits.
    ///
    /// **A leaf lock.** It is taken to move one memory in or out and released
    /// at once: never held while waiting for a permit or for the library's
    /// connection, and never across a verify.
    spare: Mutex<Vec<WorkingMemory>>,
    /// How many working memories this has made.
    #[cfg(test)]
    made: std::sync::atomic::AtomicUsize,
    /// How many requests are waiting for a permit now.
    #[cfg(test)]
    waiting: std::sync::atomic::AtomicUsize,
    /// What a test has happen between a verify and the write it leads to.
    #[cfg(test)]
    before_the_write: tests::BeforeTheWrite,
}

impl Default for VerifyLimit {
    fn default() -> Self {
        Self(Arc::new(Verifies {
            permits: Arc::new(tokio::sync::Semaphore::new(MAX_CONCURRENT_VERIFIES)),
            spare: Mutex::new(Vec::new()),
            #[cfg(test)]
            made: std::sync::atomic::AtomicUsize::new(0),
            #[cfg(test)]
            waiting: std::sync::atomic::AtomicUsize::new(0),
            #[cfg(test)]
            before_the_write: tests::BeforeTheWrite::default(),
        }))
    }
}

impl VerifyLimit {
    /// Wait for a permit, and hold it until the returned value drops. With
    /// it comes a working memory: a spare one an earlier permit gave back, or,
    /// when none is spare, a new one that holds nothing until a verify runs
    /// in it.
    ///
    /// **Awaited on the runtime and not on the blocking pool (O214)**, so a
    /// request waiting here holds no thread that other requests need.
    ///
    /// **Take it before the library's connection, and never while holding
    /// the connection.** A verifying path holds its permit and then asks for
    /// the connection. Anything that held the connection and waited here
    /// would stop every one of them, and they it.
    #[must_use = "a permit that is not kept is given back at once"]
    pub(crate) async fn permit(&self) -> VerifyPermit {
        let held = {
            #[cfg(test)]
            let _waiting = Waiting::counted(&self.0.waiting);
            Arc::clone(&self.0.permits).acquire_owned().await
        };
        let held = held.expect("the verify permits are never closed");
        self.holding(held)
    }

    /// The permit `held` and a working memory to go with it.
    fn holding(&self, held: tokio::sync::OwnedSemaphorePermit) -> VerifyPermit {
        // Asked for only now that the permit is held: `Verifies::spare` has
        // why that is what bounds how many are made.
        let spare = self
            .0
            .spare
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pop();
        let memory = spare.unwrap_or_else(|| {
            #[cfg(test)]
            self.0
                .made
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            WorkingMemory::new()
        });
        VerifyPermit {
            memory,
            verifies: Arc::clone(&self.0),
            _held: held,
        }
    }

    /// Every permit at once, so that the next verify waits until they drop.
    /// A test takes them before it sends anything, so each is free.
    #[cfg(test)]
    pub(crate) fn hold_all(&self) -> Vec<VerifyPermit> {
        (0..MAX_CONCURRENT_VERIFIES)
            .map(|_| {
                let held = Arc::clone(&self.0.permits)
                    .try_acquire_owned()
                    .expect("a test holds every permit before anything else takes one");
                self.holding(held)
            })
            .collect()
    }

    /// [`Self::permit`] for a test's own thread, which has no runtime to
    /// await on.
    #[cfg(test)]
    pub(crate) fn permit_blocking(&self) -> VerifyPermit {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .expect("builds a runtime to wait on")
            .block_on(self.permit())
    }

    /// The seam a login and a password change call once their password has
    /// verified, last thing before they take the connection to write: whatever
    /// a test set there, once.
    #[cfg(test)]
    fn before_the_write(&self) -> &tests::BeforeTheWrite {
        &self.0.before_the_write
    }

    /// How many requests are waiting for a permit now.
    #[cfg(test)]
    pub(crate) fn waiting(&self) -> usize {
        self.0.waiting.load(std::sync::atomic::Ordering::SeqCst)
    }

    /// How many working memories this server has made since it started.
    #[cfg(test)]
    pub(crate) fn memories_made(&self) -> usize {
        self.0.made.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// How each working memory no permit is holding prints itself. `Debug`
    /// is the one thing a memory says outside its own crate, and what it says
    /// is how much it holds.
    #[cfg(test)]
    pub(crate) fn spare_memories(&self) -> Vec<String> {
        self.0
            .spare
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .map(|memory| format!("{memory:?}"))
            .collect()
    }
}

/// One of a server's verify permits, and the working memory a verify under
/// it runs in. Both are given back when it drops.
#[derive(Debug)]
pub(crate) struct VerifyPermit {
    memory: WorkingMemory,
    verifies: Arc<Verifies>,
    _held: tokio::sync::OwnedSemaphorePermit,
}

impl Drop for VerifyPermit {
    /// **The memory goes back before the permit does.** This runs before
    /// `_held` drops, so by the time anyone else can hold this permit its
    /// memory is spare again. In the other order the next holder could find
    /// nothing spare and make a memory the server already had.
    fn drop(&mut self) {
        let memory = std::mem::take(&mut self.memory);
        self.verifies
            .spare
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(memory);
    }
}

/// A request counted as waiting for a permit for as long as this lives, so
/// that a wait given up, as when the client goes away, is counted out too.
#[cfg(test)]
#[derive(Debug)]
struct Waiting<'a>(&'a std::sync::atomic::AtomicUsize);

#[cfg(test)]
impl<'a> Waiting<'a> {
    fn counted(waiting: &'a std::sync::atomic::AtomicUsize) -> Self {
        waiting.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self(waiting)
    }
}

#[cfg(test)]
impl Drop for Waiting<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
    }
}

/// Whether `password` is the one `phc` was made from, for a caller holding a
/// permit, computed in that permit's working memory.
///
/// **The one place this crate verifies a password somebody offered.** It
/// takes the permit so that a verify cannot be written without one in hand,
/// and takes it mutably because the permit's memory is what argon2 fills. A
/// permit bound to `_` is given back before the next statement runs, and it
/// has no name to pass here.
pub(crate) fn verify_holding(permit: &mut VerifyPermit, password: &str, phc: &str) -> bool {
    taiyaku_library::credential::verify_password_in(&mut permit.memory, password, phc)
}

/// `password` hashed for storage, for a caller holding a permit, computed in
/// that permit's working memory.
fn hash_holding(permit: &mut VerifyPermit, password: &str) -> Result<String, String> {
    taiyaku_library::credential::hash_password_in(&mut permit.memory, password)
}

/// Count one wrong password against `account` (O279), and print
/// [`alarm_line`] when that brings its window to the ceiling.
///
/// **It refuses nothing and is never read before a verify**, so O57's bound
/// holds and no read is added that could fail open. Tried once without
/// waiting (O272): a wrong password during a derive's lock goes uncounted. A
/// success does not clear it; it lapses with its window.
pub(crate) fn count_wrong_password(
    conn: &rusqlite::Connection,
    account: &taiyaku_library::account::Account,
) {
    let reached = taiyaku_library::without_waiting(conn, |conn| {
        taiyaku_library::account::note_account_failure(conn, account.id)
    });
    if let Some(Ok(true)) = reached {
        eprintln!("{}", alarm_line(&account.name, account.id));
    }
}

/// The stderr line, once a window, for an account whose wrong passwords reach
/// [`taiyaku_library::account::ALARM_AFTER`]. The name is written with `{:?}`,
/// so a quote or a newline in it can neither forge nor split the line.
pub(crate) fn alarm_line(name: &str, id: i64) -> String {
    use taiyaku_library::account::{ALARM_AFTER, LOCKOUT_WINDOW_MINUTES};

    format!(
        "WARNING: {ALARM_AFTER} wrong passwords for the account {name:?} (id {id}) in \
         {LOCKOUT_WINDOW_MINUTES} minutes. Nothing is locked, and the Users screen marks the \
         account until those {LOCKOUT_WINDOW_MINUTES} minutes are up."
    )
}

/// The `Set-Cookie` value for a new session.
///
/// **`SameSite=Lax` rather than `Strict`.** `Strict` breaks following a link
/// into the app from anywhere else — a bookmark, a message, an OPDS client
/// handing off to a browser — and the gap it closes is covered by
/// [`origin_is_acceptable`] below.
pub(crate) fn set_cookie(token: &str, secure: bool) -> String {
    let base =
        format!("{COOKIE_NAME}={token}; HttpOnly; SameSite=Lax; Path=/; Max-Age={MAX_AGE_SECS}");
    if secure {
        format!("{base}; Secure")
    } else {
        base
    }
}

/// The `Set-Cookie` that ends one.
pub(crate) fn clear_cookie(secure: bool) -> String {
    let base = format!("{COOKIE_NAME}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0");
    if secure {
        format!("{base}; Secure")
    } else {
        base
    }
}

/// Whether a request may change state, given its method and `Origin`.
///
/// **This applies to the cookie path only.** Header auth is not CSRF-able — a
/// forged cross-site form cannot set `Authorization` — so an OPDS client needs
/// none of it. A cookie is different in kind: the browser attaches it to any
/// request to this origin, including one a page on another site caused.
///
/// So every `PUT`, `PATCH`, `POST` and `DELETE` needs an `Origin` matching the
/// server's own. Browsers send it on all four. **A request without one is
/// refused rather than assumed same-origin**, because absent is precisely what
/// a forged cross-site form produces.
pub(crate) fn origin_is_acceptable(
    method: &Method,
    origin: Option<&str>,
    host: Option<&str>,
) -> bool {
    if !matches!(
        *method,
        Method::PUT | Method::PATCH | Method::POST | Method::DELETE
    ) {
        // **Asked before the host is required, not after.** A safe method never
        // needs one, and not every request carries a `Host` — HTTP/2 does not,
        // since hyper puts the authority in the URI and synthesises no header.
        return true;
    }
    let (Some(origin), Some(host)) = (origin, host) else {
        return false;
    };
    // The scheme is dropped and the authority compared, because `Host` carries
    // no scheme to compare against. That is not a hole: what this check
    // defends is "some other site made this request", and another site is
    // another authority whichever scheme it used.
    origin
        .rsplit_once("://")
        .is_some_and(|(_, authority)| authority == host)
}

/// The authority this request believes it reached, which is what an `Origin` is
/// compared against.
///
/// **`X-Forwarded-Host` from a trusted peer, else the `Host` header.** nginx's
/// documented default is `proxy_set_header Host $proxy_host`, so a reverse proxy
/// configured the ordinary way replaces `Host` with the upstream's, and
/// `Origin: https://taiyaku.example` compared against `Host: 127.0.0.1:8080`
/// would be refused, on every login and every cookie-authenticated write, in
/// exactly the deployment §6 says this is for.
///
/// Trusted-only for the same reason `X-Forwarded-For` is: a peer that may rename
/// the server it is talking to may satisfy the origin check by claiming to be
/// whatever origin it came from, which is the whole check gone.
///
/// **And "trusted" means the proxy sets this header itself**, which is a
/// deployment requirement rather than something this code can check: nginx
/// writes `X-Forwarded-Host` for nobody by default and forwards an unrecognised
/// client header of the same name straight through, so naming a proxy with
/// `--trusted-proxy` while it writes nothing lets a client choose the authority
/// its own `Origin` is compared against. `docs/guide/server.md` states the
/// `proxy_set_header` lines; there is nothing here that can enforce them, which
/// is why they are written down rather than assumed.
pub(crate) fn effective_host(
    config: &AuthConfig,
    extensions: &axum::http::Extensions,
    headers: &axum::http::HeaderMap,
) -> Option<String> {
    let text = |name: &str| {
        headers
            .get(name)
            .and_then(|value| value.to_str().ok())
            .map(str::to_string)
    };
    if trusted_proxy(config, extensions) {
        // **`get_all` and the first entry** — deliberately the opposite end
        // from `client_of`'s, and the asymmetry is the point rather than an
        // oversight. `X-Forwarded-For` grows `client, proxy1, proxy2`, so the
        // trusted hop's own contribution is *last*; `X-Forwarded-Host` records
        // the authority the browser asked for, which the first proxy writes and
        // later ones leave alone, so it is *first*.
        let lines: Vec<&str> = headers
            .get_all("x-forwarded-host")
            .iter()
            .filter_map(|value| value.to_str().ok())
            .collect();
        if let Some(first) = lines
            .first()
            .and_then(|line| line.split(',').next())
            .map(str::trim)
            .filter(|entry| !entry.is_empty())
        {
            return Some(first.to_string());
        }
    }
    text("host")
}

fn trusted_proxy(config: &AuthConfig, extensions: &Extensions) -> bool {
    extensions
        .get::<ConnectInfo<SocketAddr>>()
        .is_some_and(|peer| {
            config
                .trusted_proxies
                .iter()
                .any(|range| range.contains(peer.0.ip()))
        })
}

/// Canonical browser origin for document presentation. A trusted proxy must
/// supply the public scheme. Secure cookies alone can mean TLS termination
/// outside that trust boundary, so they give no public scheme.
pub(crate) fn effective_origin(
    config: &AuthConfig,
    extensions: &Extensions,
    headers: &HeaderMap,
    uri: &Uri,
) -> Option<String> {
    if headers.get_all(header::HOST).iter().nth(1).is_some() {
        return None;
    }
    let (scheme, default_port) = if trusted_proxy(config, extensions) {
        let mut values = headers.get_all("x-forwarded-proto").iter();
        let scheme = values.next()?.to_str().ok()?;
        if values.next().is_some() {
            return None;
        }
        match scheme {
            "http" => ("http", 80),
            "https" => ("https", 443),
            _ => return None,
        }
    } else if !config.secure_cookies {
        ("http", 80)
    } else {
        return None;
    };
    let authority: Authority = match effective_host(config, extensions, headers) {
        Some(host) => host.parse().ok()?,
        None if !headers.contains_key(header::HOST) => uri.authority()?.clone(),
        None => return None,
    };
    let host = authority.host();
    // Requiring the host prefix also excludes an authority with userinfo.
    let suffix = authority.as_str().strip_prefix(host)?;
    let port = if suffix.is_empty() {
        default_port
    } else {
        let digits = suffix.strip_prefix(':')?;
        if !digits.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        digits.parse().ok()?
    };
    let host = if let Some(ip) = host
        .strip_prefix('[')
        .and_then(|host| host.strip_suffix(']'))
    {
        let ip: Ipv6Addr = ip.parse().ok()?;
        // Browsers serialize mapped addresses with a hexadecimal tail.
        if let Some(ipv4) = ip.to_ipv4_mapped() {
            let [a, b, c, d] = ipv4.octets();
            format!(
                "[::ffff:{:x}:{:x}]",
                u16::from_be_bytes([a, b]),
                u16::from_be_bytes([c, d])
            )
        } else {
            format!("[{ip}]")
        }
    } else if !host.is_empty()
        && host
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-._".contains(&byte))
    {
        host.to_ascii_lowercase()
    } else {
        return None;
    };
    Some(if port == default_port {
        format!("{scheme}://{host}")
    } else {
        format!("{scheme}://{host}:{port}")
    })
}

/// The session token this request presents, if it presents one.
pub(crate) fn token_of(headers: &axum::http::HeaderMap) -> Option<String> {
    headers
        .get(header::COOKIE)?
        .to_str()
        .ok()?
        .split(';')
        .filter_map(|pair| pair.trim().split_once('='))
        .find_map(|(name, value)| (name == COOKIE_NAME).then(|| value.to_string()))
}

/// What a session cookie came to.
pub(crate) enum FromCookie {
    Resolved {
        principal: Principal,
        slid: bool,
    },
    /// No such session, an expired one, or a visitor's on a server without
    /// `--demo`.
    Unknown,
    /// A real session, on a state-changing request from elsewhere. Kept apart
    /// from `Unknown` so the guard can answer 403 rather than signing the reader
    /// out — see `auth::Resolved::CrossSite`.
    CrossSite,
}

pub(crate) fn renewed_cookie(
    token: &str,
    secure: bool,
    slid: bool,
) -> Option<axum::http::HeaderValue> {
    if !slid {
        return None;
    }
    axum::http::HeaderValue::from_str(&set_cookie(token, secure)).ok()
}

/// Resolve a [`Principal`] from the session cookie, if there is one and the
/// request is allowed to use it.
pub(crate) fn from_cookie(
    state: &ServeState,
    token: &str,
    method: &Method,
    origin: Option<&str>,
    host: Option<&str>,
) -> FromCookie {
    // A missing host is refused for a state change and irrelevant to a read —
    // `origin_is_acceptable` decides which, not a `?` on the host here.
    // The session is resolved first, so "no such session" and "a real session
    // from elsewhere" can be told apart — the whole point of the distinction.
    let checked = {
        let conn = state.library.read();
        // One snapshot for the session and its grants, so a change committed
        // between the two reads is seen whole or not at all. Dropped
        // unfinished, it rolls back; a connection already in a transaction
        // reads one state already.
        let Ok(snapshot) = taiyaku_library::one_snapshot(&conn) else {
            return FromCookie::Unknown;
        };
        let snapshot: &rusqlite::Connection = snapshot.as_deref().unwrap_or(&conn);
        match taiyaku_library::account::session_owner_checked(snapshot, token) {
            // Without `--demo` a visitor's session is no session, or one who
            // came back each day would read here for as long as they liked.
            // Before the origin is asked about and before the slide: a 403
            // would say that the session is there, and a refusal that moved
            // `last_seen` would keep the account from the sweep for good.
            Ok(Some(check)) if check.account.visitor && !state.auth.demo => {
                return FromCookie::Unknown;
            }
            Ok(Some(check)) => {
                if !origin_is_acceptable(method, origin, host) {
                    return FromCookie::CrossSite;
                }
                #[cfg(test)]
                tests::between_the_session_and_its_grants();
                let Ok(access) = taiyaku_library::account::access_for(snapshot, check.account.id)
                else {
                    return FromCookie::Unknown;
                };
                Ok((
                    Principal::from_account(&check.account, access),
                    check.needs_slide,
                ))
            }
            // Whether the cookie names an expired row, read here so that only
            // one that does takes the shared connection for its sweep: any
            // caller can send a cookie naming no session, and a `DELETE` takes
            // the write lock even where it matches nothing (O272). A refused
            // read sweeps nothing.
            Ok(None) => {
                Err(taiyaku_library::account::session_has_expired(snapshot, token).unwrap_or(false))
            }
            Err(_) => return FromCookie::Unknown,
        }
    };
    let (principal, needs_slide) = match checked {
        Ok(resolved) => resolved,
        Err(expired) => {
            if expired {
                taiyaku_library::account::sweep_expired_session(&state.library.conn(), token);
            }
            return FromCookie::Unknown;
        }
    };
    // On the shared connection, as a read one refuses writes, and only once
    // the window has passed, so most cookie requests never wait for it.
    let slid = needs_slide && taiyaku_library::account::slide_session(&state.library.conn(), token);
    FromCookie::Resolved { principal, slid }
}

/// The origin check, for the routes that sit **outside** the guard.
///
/// [`origin_is_acceptable`] runs inside `auth::guard` for every other
/// state-changing request. These cannot go behind it — most are how a session
/// begins, and `logout` has to work from a session that has already expired —
/// so the check they would otherwise inherit is applied here instead.
///
/// **Login CSRF is the reason, and it runs the opposite way from the usual
/// worry.** The attack is not stealing a session: it is a page on another
/// origin making the reader's browser post the *attacker's* credentials, after
/// which the reader annotates and records positions into an account the
/// attacker can sign into and read back.
///
/// Two accidents of the browser stand in the way as well: an HTML form cannot
/// send `application/json`, and `fetch` with that content type — or with
/// `DELETE` — triggers a CORS preflight this server never answers. Both are
/// real and neither is this server's doing, which is exactly the objection to
/// resting on them: a permissive CORS layer, or an extractor that accepts a
/// form encoding, would open this with nothing here changing to say so.
/// **Neither covers [`visit`]**, which reads no body: a plain form could send it.
///
/// **403 rather than 401**, deliberately. Every client reads a 401 from a login
/// route as "wrong password", so a reverse proxy that rewrites `Origin` or drops
/// `Host` would present as every account's password being wrong at once — the
/// least actionable message this server could send.
fn refuse_cross_site(
    config: &AuthConfig,
    extensions: &axum::http::Extensions,
    headers: &axum::http::HeaderMap,
    method: &Method,
) -> Option<Response> {
    let origin = headers
        .get(header::ORIGIN)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);
    let host = effective_host(config, extensions, headers);
    if origin_is_acceptable(method, origin.as_deref(), host.as_deref()) {
        return None;
    }
    Some(
        (
            StatusCode::FORBIDDEN,
            [(header::CONTENT_TYPE, "application/json")],
            r#"{"error":"this request's Origin does not match this server; a session can only be opened or closed from the reader's own origin"}"#,
        )
            .into_response(),
    )
}

/// Whether this address, or this name from it, has spent its allowance of
/// wrong passwords (§7). The login route and Basic ask it before a request
/// waits for a permit and again once it holds one (`auth::from_basic`, then
/// `auth::verify_basic`), both keys each time.
///
/// **Fails closed**: `unwrap_or(false)` would read a `SQLITE_BUSY` on the one
/// shared connection as "not locked out", losing the limiter under exactly
/// the load that triggers it.
pub(crate) fn locked_out(state: &ServeState, wide: &str, key: &str) -> bool {
    use taiyaku_library::account;

    let conn = state.library.conn();
    account::is_address_locked_out(&conn, wide).unwrap_or(true)
        || account::is_locked_out(&conn, key).unwrap_or(true)
}

#[derive(serde::Deserialize)]
pub(crate) struct LoginBody {
    name: String,
    password: String,
}

/// `POST /api/session` — exchange a name and password for a session cookie.
///
/// **Outside the guard**, because a request that is about to log in cannot
/// already have.
pub(crate) async fn login(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
    axum::Json(body): axum::Json<LoginBody>,
) -> Response {
    use taiyaku_library::{account, credential};

    if let Some(refusal) = refuse_cross_site(&state.auth, &extensions, &headers, &Method::POST) {
        return refusal;
    }
    let address = crate::auth::client_of(&state.auth, &extensions, &headers);
    let secure_cookies = state.auth.secure_cookies;
    let user_agent = headers
        .get(header::USER_AGENT)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);

    // §7: keyed on the pair, so one misconfigured client locks out only
    // itself. Checked before the account is even looked up, so a locked-out
    // pair costs no argon2 — which is the other half of what a rate limit is
    // for on a route whose work is deliberately expensive.
    let key = account::attempt_key(&account::limiter_address(address), &body.name);
    // **The wider key, checked first and before anything expensive.** The
    // pair's name half is supplied by the caller, so a fresh invented name is
    // a fresh counter and the decoy verify below is free to run — see
    // `account::address_key`.
    let wide = account::address_key(&account::limiter_address(address));

    // A pool task for the lockout read, the wait for a permit on the runtime,
    // and a pool task holding the permit for the rest: SQLite behind a mutex
    // and an argon2 verify are why the two are on the pool, as in the guard,
    // and a wait there would hold a thread (O214).
    let opened = async move {
        let first = {
            let (state, key, wide) = (Arc::clone(&state), key.clone(), wide.clone());
            tokio::task::spawn_blocking(move || locked_out(&state, &wide, &key)).await?
        };
        if first {
            return Ok(Attempt::TooMany);
        }
        // **O57: a permit, and then the same question a second time.** The
        // read above is what refuses a caller already locked out: it costs
        // that caller neither a wait nor a verify. It cannot bound a burst,
        // because requests that arrive together all pass it before any of
        // them has failed. So the lockout is read again, by a request holding
        // a permit it keeps until its own failure is recorded, and a burst
        // costs the allowance it found and at most one more verify for each
        // other permit.
        let mut permit = state.auth.verifies.permit().await;
        tokio::task::spawn_blocking(move || {
            if locked_out(&state, &wide, &key) {
                return Attempt::TooMany;
            }

            let found = {
                let conn = state.library.conn();
                account::by_name(&conn, &body.name).ok().flatten()
            };
            // A failure for an account that does not exist still counts, or the
            // limiter would only slow down guesses at names it has confirmed — and
            // it must cost the same, or response time enumerates the roster. See
            // `credential::DECOY_HASH`, and `auth::verify_basic` for the same split.
            let Some((found, phc)) = found else {
                let _ = verify_holding(&mut permit, &body.password, credential::DECOY_HASH);
                let conn = state.library.conn();
                // **Both, unconditionally.** `||` short-circuits, so a pair-key
                // failure that errored would skip the wide key entirely — the one
                // counter that bounds the cost, dropped on the path that most
                // needs it. The decision is taken after both have been recorded.
                let pair = account::note_failure(&conn, &key);
                let address = account::note_failure(&conn, &wide);
                if pair.is_err() || address.is_err() {
                    return Attempt::TooMany;
                }
                return Attempt::No;
            };
            // Verified holding the permit and not the library's connection — see
            // `auth::from_basic`.
            if !verify_holding(&mut permit, &body.password, &phc) {
                return wrong_password(&state.library.conn(), &key, &wide, &found);
            }
            // The verify passed and there is no failure to record, so the next
            // one may start.
            drop(permit);

            let token = credential::mint_token();
            #[cfg(test)]
            state.auth.verifies.before_the_write().run();
            {
                let conn = state.library.conn();
                match account::open_verified_session(
                    &conn,
                    found.id,
                    &phc,
                    &token,
                    user_agent.as_deref(),
                    Some(&address.to_string()),
                ) {
                    Ok(true) => {}
                    // The password changed, or the account went, during the verify.
                    // **Counted, as it is a wrong password now**, so the lockout
                    // answers it as it answers any other. Holding no
                    // permit, which O57's bound can spare: only a login that had
                    // verified when the change committed comes here.
                    Ok(false) => return wrong_password(&conn, &key, &wide, &found),
                    // **Not `Attempt::No`.** The password was right; the database
                    // refused the write — `serve` and `library import` share one
                    // file, so an INSERT can lose to a busy writer. Answering 401
                    // makes every client say "that name and password did not match",
                    // which is actively false and leaves the reader retrying a
                    // correct password forever with nothing recorded anywhere. A
                    // failure that cannot be recorded is the same class of error, and
                    // is answered 429.
                    Err(_) => return Attempt::Failed,
                }
                // Getting it right forgets the mistakes before it, so two typos and
                // then the right password leave nothing to accumulate against the
                // next slip.
                //
                // **The pair only, deliberately.** Clearing the address key too
                // would let one correct login wipe out every other name's failures
                // from the same address — on a shared NAT, an innocent reader
                // signing in would reset a guesser's budget. The wide counter is a
                // cost ceiling rather than a lockout, and it lapses with its window.
                let _ = account::clear_failures(&conn, &key);
            }
            Attempt::Yes(token)
        })
        .await
    }
    .await;

    match opened {
        Ok(Attempt::Yes(token)) => (
            StatusCode::NO_CONTENT,
            [(header::SET_COOKIE, set_cookie(&token, secure_cookies))],
        )
            .into_response(),
        Ok(Attempt::TooMany) => (
            StatusCode::TOO_MANY_REQUESTS,
            [(header::CONTENT_TYPE, "application/json")],
            r#"{"error":"too many failed attempts; try again shortly"}"#,
        )
            .into_response(),
        Ok(Attempt::Failed) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            [(header::CONTENT_TYPE, "application/json")],
            r#"{"error":"the password was accepted but this session could not be recorded; the library may be busy"}"#,
        )
            .into_response(),
        // One refusal for "no such account" and for "wrong password", so a
        // caller cannot enumerate names by the shape of the answer.
        _ => (
            StatusCode::UNAUTHORIZED,
            [(header::CONTENT_TYPE, "application/json")],
            r#"{"error":"unauthorized"}"#,
        )
            .into_response(),
    }
}

/// Records a login refused for its password under the pair and the address, and
/// against the account it named, and answers what the login came to.
///
/// An unrecordable failure is an unbounded one; the safe reading of "the
/// limiter is not working" is to stop rather than to continue.
///
/// **Both, unconditionally.** `||` short-circuits, so a pair-key failure that
/// errored would skip the wide key entirely — the one counter that bounds the
/// cost, dropped on the path that most needs it. The decision is taken after
/// both have been recorded.
fn wrong_password(
    conn: &rusqlite::Connection,
    key: &str,
    wide: &str,
    found: &taiyaku_library::account::Account,
) -> Attempt {
    use taiyaku_library::account;

    let pair = account::note_failure(conn, key);
    let address = account::note_failure(conn, wide);
    count_wrong_password(conn, found);
    if pair.is_err() || address.is_err() {
        return Attempt::TooMany;
    }
    Attempt::No
}

/// What one login attempt came to. Three outcomes rather than an `Option`,
/// because "refused" and "not now" are answered with different statuses and a
/// client retries differently for each.
enum Attempt {
    Yes(String),
    No,
    TooMany,
    /// The credential was right and the server could not record the session.
    /// Answered 500, because it is this server's failure and not the caller's —
    /// and because "wrong password" would be a lie the reader cannot act on.
    Failed,
}

/// `DELETE /api/session` — end this session, and with it the account of a
/// demo's visitor, who has no other way in to it.
///
/// Answers 204 whether or not a session was found: a logout that reports "you
/// were not logged in" tells a caller something about a token it just presented,
/// and there is nothing a client would do differently.
pub(crate) async fn logout(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
) -> Response {
    if let Some(refusal) = refuse_cross_site(&state.auth, &extensions, &headers, &Method::DELETE) {
        return refusal;
    }
    let token = token_of(&headers);
    let secure = state.auth.secure_cookies;
    if let Some(token) = token {
        let _ = tokio::task::spawn_blocking(move || {
            let conn = state.library.conn();
            // A visit that cannot be ended is signed out all the same, and the
            // sweep deletes a visitor with no session.
            let _ =
                taiyaku_library::account::end_visit(&conn, state.library.progress_order(), &token);
            taiyaku_library::account::close_session(&conn, &token)
        })
        .await;
    }
    (
        StatusCode::NO_CONTENT,
        [(header::SET_COOKIE, clear_cookie(secure))],
    )
        .into_response()
}

/// `POST /api/claim` — take an unclaimed server from a browser.
///
/// **Off by default and behind `--allow-web-setup`** (§5). The CLI is the
/// ordinary path, because promoting the first account from the host's own shell
/// means there is never a window in which an unclaimed server sits on the
/// network waiting to be claimed by whoever reaches it first.
///
/// **It closes the instant an admin exists**, not when the flag is turned off —
/// which nobody will do. `account::is_claimed` is what decides, and it reads
/// the password rather than the role for exactly this reason: migration 1 seeds
/// a row with role `admin` and migration 4 locks it, so a fresh library has an
/// admin row and no admin, and reading the role alone would close this route
/// before anybody could reach it.
///
/// **404 rather than 403 when it is shut**, so the route's existence is not
/// itself a signal: a server that has been claimed looks exactly like a server
/// built without the flag.
///
/// One code path with the CLI, per §5: `account::claim` and the CLI's
/// `account::promote` share the write, so "promotion updates the seeded row rather than inserting beside it" is one
/// rule with one implementation rather than two that can drift.
pub(crate) async fn claim(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
    axum::Json(body): axum::Json<LoginBody>,
) -> Response {
    /// What the claim's blocking half came to.
    enum Claimed {
        /// Claimed, and signed in with this session token.
        Token(String),
        /// The caller's own mistake, in the store's sentence.
        Unusable(String),
        /// Anything else, answered as a claimed server is.
        Shut,
    }

    if !state.auth.allow_web_setup {
        return shut();
    }
    if let Some(refusal) = refuse_cross_site(&state.auth, &extensions, &headers, &Method::POST) {
        return refusal;
    }
    // **The same refusal `change_password` and the CLI make.**
    // `credential::hash_password` refuses an empty password too, and its doc
    // says why; this check fires earlier and words the refusal for this route.
    if body.password.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            [(header::CONTENT_TYPE, "application/json")],
            r#"{"error":"an empty password would let anybody who presses Enter sign in as this server's administrator"}"#,
        )
            .into_response();
    }

    // On every request it serves, per §5: "a flag whose danger is invisible
    // while it is doing nothing is a flag that stays on."
    eprintln!(
        "WARNING: --allow-web-setup served a claim attempt. Anyone who can reach this \
         server can claim it until an admin exists."
    );

    let secure_cookies = state.auth.secure_cookies;
    let claimed = tokio::task::spawn_blocking(move || {
        use taiyaku_library::{account, credential};

        let conn = state.library.conn();
        // **`is_claimed`, not `admin_exists`.** The two answer different
        // questions and this route needs the wider one: `user add alice`
        // inserts with role `user`, so a library its owner had already set up
        // and was already reading from would report no admin to `admin_exists`,
        // and a stranger could take the seeded row — with every note and
        // reading position hanging off it.
        if account::is_claimed(&conn).unwrap_or(true) {
            return Claimed::Shut;
        }
        // **A name the store refuses is said, as the empty password above
        // is**: answered as shut, a name such as `.` would read as a server
        // already claimed, and the person would stop trying. Every other
        // refusal stays shut, since one that is not the caller's mistake says
        // only that this server cannot be claimed now.
        let (id, phc) = match account::claim(&conn, &body.name, &body.password) {
            Ok(claimed) => claimed,
            Err(account::WriteError::Unusable(why)) => return Claimed::Unusable(why),
            Err(_) => return Claimed::Shut,
        };
        let token = credential::mint_token();
        match account::open_verified_session(&conn, id, &phc, &token, None, None) {
            Ok(true) => Claimed::Token(token),
            Ok(false) | Err(_) => Claimed::Shut,
        }
    })
    .await;

    match claimed {
        // Signed in by the same response that claimed it: a person who has just
        // set the only password on the server should not then be asked for it.
        Ok(Claimed::Token(token)) => (
            StatusCode::NO_CONTENT,
            [(header::SET_COOKIE, set_cookie(&token, secure_cookies))],
        )
            .into_response(),
        Ok(Claimed::Unusable(why)) => (
            StatusCode::BAD_REQUEST,
            axum::Json(serde_json::json!({ "error": why })),
        )
            .into_response(),
        Ok(Claimed::Shut) | Err(_) => shut(),
    }
}

/// `GET /api/demo` — whether anybody may read here through a temporary account,
/// and the privacy policy to read first where there is one, for the sign-in page
/// to ask before anybody is signed in.
///
/// **Never stored**, or a page would go on offering a visit, or none, after the
/// server was started again with the flag changed.
pub(crate) async fn demo(State(state): State<Arc<ServeState>>) -> Response {
    let mut answer = serde_json::json!({ "open": state.auth.demo });
    if state.auth.demo
        && let Some(url) = &state.auth.demo_privacy_url
    {
        answer["privacy_url"] = url.as_str().into();
    }
    ([(header::CACHE_CONTROL, "no-store")], axum::Json(answer)).into_response()
}

/// The most bytes of a visitor's `User-Agent` that are kept. The header is
/// stored before anything is known of who sent it, so at any length it would let
/// anybody fill the disk.
const VISITOR_AGENT_MAX: usize = 512;

/// What one press of "Start reading" came to.
enum Visiting {
    /// This browser has a live session already, and keeps it.
    SignedIn,
    /// Let in, with this session token.
    LetIn(String),
    /// This address has made its allowance of visitors.
    TooMany,
    /// There is no room for another.
    Full,
    Failed,
}

/// `POST /api/demo` — make a temporary account for whoever asks, and sign this
/// browser in to it. A server without `--demo` answers it 404, as [`claim`]
/// does without its flag.
///
/// **A browser with a live session keeps it**, whoever's it is: a new cookie in
/// its place would leave what that account holds out of its reader's reach.
///
/// The body is not read, so a page elsewhere could send this as a plain form:
/// [`refuse_cross_site`] is all that stops it.
pub(crate) async fn visit(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
) -> Response {
    if !state.auth.demo {
        return shut();
    }
    if let Some(refusal) = refuse_cross_site(&state.auth, &extensions, &headers, &Method::POST) {
        return refusal;
    }
    let address = crate::auth::client_of(&state.auth, &extensions, &headers);
    let secure_cookies = state.auth.secure_cookies;
    let VisitorCap(at_most) = state.auth.demo_visitors;
    let user_agent = headers
        .get(header::USER_AGENT)
        .and_then(|value| value.to_str().ok())
        .map(|agent| agent[..agent.floor_char_boundary(VISITOR_AGENT_MAX)].to_string());
    let held = token_of(&headers);

    let visiting = tokio::task::spawn_blocking(move || {
        use taiyaku_library::{account, credential};

        // Held from the first read to the last write, so that presses sent
        // together cannot each find the last place in the address's allowance.
        let conn = state.library.conn();
        if let Some(token) = held {
            match account::session_owner_checked(&conn, &token) {
                Ok(Some(_)) => return Visiting::SignedIn,
                Ok(None) => {}
                // Whether there is a session to keep is not known.
                Err(_) => return Visiting::Failed,
            }
        }
        // Fails closed, for [`locked_out`]'s reason: a visit that cannot be
        // counted would be one of any number.
        let key = account::visit_key(&account::limiter_address(address));
        if account::is_locked_out(&conn, &key).unwrap_or(true) {
            return Visiting::TooMany;
        }
        let order = state.library.progress_order();
        let token = credential::mint_token();
        match account::open_visit(
            &conn,
            order,
            &token,
            user_agent.as_deref(),
            Some(&address.to_string()),
            at_most,
        ) {
            // Counted only now: a press that a full demo refuses would spend
            // the allowance of everybody behind the address on nothing.
            Ok(account::Visit::Opened) => {
                if account::note_failure(&conn, &key).is_ok() {
                    return Visiting::LetIn(token);
                }
                // Where this fails too, nobody holds the token, and the sweep
                // deletes the account as one that saved nothing.
                let _ = account::end_visit(&conn, order, &token);
                Visiting::TooMany
            }
            Ok(account::Visit::Full) => Visiting::Full,
            Err(_) => Visiting::Failed,
        }
    })
    .await;

    match visiting {
        Ok(Visiting::SignedIn) => StatusCode::NO_CONTENT.into_response(),
        Ok(Visiting::LetIn(token)) => (
            StatusCode::NO_CONTENT,
            [(header::SET_COOKIE, set_cookie(&token, secure_cookies))],
        )
            .into_response(),
        Ok(Visiting::TooMany) => busy(StatusCode::TOO_MANY_REQUESTS),
        Ok(Visiting::Full) => busy(StatusCode::SERVICE_UNAVAILABLE),
        Ok(Visiting::Failed) | Err(_) => failed("starting a visit"),
    }
}

/// One sentence for both limits, since what a visitor can do about either is
/// the same. The status says which it was.
fn busy(status: StatusCode) -> Response {
    (
        status,
        axum::Json(serde_json::json!({ "error": "The demo is busy. Try again later." })),
    )
        .into_response()
}

/// The principal a guarded handler was reached with.
fn principal_of(extensions: &axum::http::Extensions) -> Option<&Principal> {
    extensions.get::<Principal>()
}

/// Refuse an API key on a route that administers the account it belongs to.
///
/// **A key is a device credential.** §2 justifies its deliberately fast hash by
/// its role as the thing an OPDS client presents for every page of a volume, so
/// without this a key typed into a third-party reader could also mint further
/// keys (so revoking the device would not lock anyone out), list the owner's
/// browsers with their user-agents and addresses, and sign all of them out.
///
/// 403 rather than 401: the credential is valid and the caller is who they say,
/// which is exactly why a re-authentication prompt would be the wrong answer.
///
/// Account's self-service APIs and document use this gate directly.
/// Administrative routes reach it through
/// [`administering_or_forbidden`], which asks the role question first.
// **A refusal that asserts something untrue is a defect.** The message is
// worded for the boundary itself rather than for whichever routes happen to
// sit behind it, which is the version that does not go stale when the gate is
// reused: a wording about accounts, keys or sessions would be false for
// `DELETE /api/library/roots/{id}`, which manages none of them. The phrase
// "API key" is load-bearing:
// `auth::tests::exactly_the_declared_routes_refuse_an_api_key` classifies by
// it.
pub(crate) fn refuse_a_device_credential(extensions: &axum::http::Extensions) -> Option<Response> {
    if extensions
        .get::<crate::auth::By>()
        .is_some_and(|by| by.may_administer())
    {
        return None;
    }
    Some(
        (
            StatusCode::FORBIDDEN,
            [(header::CONTENT_TYPE, "application/json")],
            r#"{"error":"an API key reads a library; it does not administer one. Sign in from a browser to do that"}"#,
        )
            .into_response(),
    )
}

/// Refuse a demo's visitor on a route that makes another way in to the account:
/// it has the session it was made with and no other, and is deleted once that is
/// over.
fn refuse_a_visitor(extensions: &axum::http::Extensions) -> Option<Response> {
    principal_of(extensions)
        .is_some_and(|principal| principal.visitor)
        .then(|| {
            (
                StatusCode::FORBIDDEN,
                [(header::CONTENT_TYPE, "application/json")],
                r#"{"error":"a demo visitor's account has no password or API keys"}"#,
            )
                .into_response()
        })
}

/// Whether several people may be signed in to an account at once, strangers to
/// each other: on a demo, any but an administrator's.
///
/// **What one of them could do to the others is an administrator's there**:
/// changing the password, revoking a key and ending another's session. The
/// routes refuse by this, and `/api/me` and the Users screen answer by it, so
/// that the pages and the routes agree.
pub(crate) fn may_be_shared(auth: &AuthConfig, administrator: bool) -> bool {
    auth.demo && !administrator
}

/// [`may_be_shared`] for `principal`. A visitor's account is one browser's own.
fn has_shared_login(auth: &AuthConfig, principal: &Principal) -> bool {
    !principal.visitor && may_be_shared(auth, principal.role == crate::auth::Role::Admin)
}

/// Refuse `what` to an account that [`has_shared_login`].
fn refuse_a_shared_login(
    auth: &AuthConfig,
    extensions: &axum::http::Extensions,
    what: &str,
) -> Option<Response> {
    principal_of(extensions)
        .is_some_and(|principal| has_shared_login(auth, principal))
        .then(|| {
            let why = format!(
                "this server is a demo, where people may share an account, \
                 so only an administrator can {what}"
            );
            (
                StatusCode::FORBIDDEN,
                axum::Json(serde_json::json!({ "error": why })),
            )
                .into_response()
        })
}

/// **The one gate every administrative route in this server opens with**: an
/// administrator, *and* a browser session rather than a device credential.
///
/// # Why the two questions are one gate
///
/// A role check alone would let an administrator's **API key**, the credential
/// typed into a third-party OPDS reader and hashed fast on the argument that it
/// rides every page request, reach the rule editor, the roots API,
/// `DELETE /api/library/roots/{id}` — which spec C4 §2 calls the most
/// destructive action in the product — the proposals inbox, and the four
/// metadata `PATCH`es. [`refuse_a_device_credential`] closes the same shape for
/// the self-service account routes, and this gate closes it for the
/// administrative ones (O93).
///
/// # The rule, stated so a new route cannot miss it
///
/// **A route that asks whether you are an administrator asks this instead.**
/// No function in this crate answers only the first half, which is the property
/// `auth::tests::no_module_answers_the_role_question_alone` holds.
///
/// **Both shared-document writes open with this gate** (O58): `put_truth` and
/// `patch_alignments` rewrite a document every account that may open the work
/// is served, so only an administrator writes one, and never by a key; a key
/// still reads both. A route shaping its body by this asks [`administers`].
pub(crate) fn administering_or_forbidden(
    principal: &crate::auth::Principal,
    extensions: &axum::http::Extensions,
) -> Option<Response> {
    if principal.role != crate::auth::Role::Admin {
        return Some(not_an_administrator());
    }
    refuse_a_device_credential(extensions)
}

/// What an account that is no administrator is answered, by
/// [`administering_or_forbidden`] and by a write that asks again
/// (`account::as_administrator`).
pub(crate) fn not_an_administrator() -> Response {
    (StatusCode::FORBIDDEN, "this route is an administrator's").into_response()
}

/// What the guard let this request in by, for a write that must not outlive it.
///
/// The verified hash first: the guard leaves one only where the header let the
/// request in, and a cookie beside it is then one that did not resolve.
pub(crate) fn shown_by(
    extensions: &axum::http::Extensions,
    headers: &axum::http::HeaderMap,
) -> Option<taiyaku_library::account::Shown> {
    use taiyaku_library::account::Shown;

    extensions
        .get::<crate::auth::VerifiedHash>()
        .map(|verified| Shown::Password(verified.0.clone()))
        .or_else(|| token_of(headers).map(Shown::Session))
}

/// Whether [`administering_or_forbidden`] admits the request's caller, for a
/// route that shapes what it sends by the answer rather than refusing (O280).
///
/// **Asks the gate and drops its refusal**, so shaping and refusing cannot
/// drift apart: a role check here would send an administrator's API key what
/// only a browser session or the password is sent. A request with no
/// principal is no administrator, as `auth::access_of` reads it as seeing
/// nothing.
pub(crate) fn administers(extensions: &axum::http::Extensions) -> bool {
    extensions
        .get::<crate::auth::Principal>()
        .is_some_and(|principal| administering_or_forbidden(principal, extensions).is_none())
}

/// Everything the account screen reads and writes.
///
/// **Each of these is scoped to the principal**, never to an id in the URL:
/// `/api/keys/{id}` revokes a key of *this* account, and a key id belonging to
/// somebody else is a 404 rather than a revocation. Spec A2 §9 ships no user
/// administration, so there is deliberately no route here that names another
/// account at all.
pub(crate) async fn list_keys(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
) -> Response {
    let Some(principal) = principal_of(&extensions).cloned() else {
        return shut();
    };
    if let Some(refusal) = refuse_a_device_credential(&extensions) {
        return refusal;
    }
    let listed = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        keys_body(&conn, &state.auth, &principal)
    })
    .await;
    match listed {
        Ok(Ok(keys)) => axum::Json(keys).into_response(),
        _ => failed("listing keys"),
    }
}

/// The keys `principal` is shown: its account's, or none with a shared login,
/// since a key's name and times tell of whoever made and uses it.
pub(crate) fn keys_body(
    conn: &rusqlite::Connection,
    auth: &AuthConfig,
    principal: &Principal,
) -> Result<Vec<serde_json::Value>, String> {
    if has_shared_login(auth, principal) {
        return Ok(Vec::new());
    }
    Ok(taiyaku_library::account::keys_of(conn, principal.user_id)?
        .into_iter()
        .map(|key| {
            serde_json::json!({
                "id": key.id,
                "name": key.name,
                "created": key.created,
                "last_used": key.last_used,
            })
        })
        .collect())
}

#[derive(serde::Deserialize)]
pub(crate) struct NamedBody {
    name: String,
}

/// `POST /api/keys` — mint a key for this account, answered 401 where what the
/// request was let in by has stopped standing since (`account::create_key_while`).
pub(crate) async fn create_key(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
    axum::Json(body): axum::Json<NamedBody>,
) -> Response {
    use taiyaku_library::account;

    let Some(user_id) = principal_of(&extensions).map(|p| p.user_id) else {
        return shut();
    };
    if let Some(refusal) = refuse_a_device_credential(&extensions) {
        return refusal;
    }
    if let Some(refusal) = refuse_a_visitor(&extensions) {
        return refusal;
    }
    if body.name.trim().is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            "a key needs a name, so the right one can be revoked later",
        )
            .into_response();
    }
    let Some(shown) = shown_by(&extensions, &headers) else {
        return crate::auth::refuse("/api/keys");
    };
    let created = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        account::create_key_while(&conn, user_id, &body.name, &shown)
    })
    .await;
    match created {
        // **The only time the secret leaves the server.** Only its sha256 is
        // stored, so there is no route that could answer it a second time.
        Ok(Ok(Some(secret))) => {
            (axum::Json(serde_json::json!({ "secret": secret })),).into_response()
        }
        Ok(Ok(None)) => crate::auth::refuse("/api/keys"),
        _ => failed("creating a key"),
    }
}

pub(crate) async fn revoke_key(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    axum::extract::Path(id): axum::extract::Path<i64>,
) -> Response {
    let Some(user_id) = principal_of(&extensions).map(|p| p.user_id) else {
        return shut();
    };
    if let Some(refusal) = refuse_a_device_credential(&extensions) {
        return refusal;
    }
    if let Some(refusal) = refuse_a_shared_login(&state.auth, &extensions, "revoke an API key") {
        return refusal;
    }
    // Scoped in SQL rather than by listing every key and scanning for a boolean:
    // the ownership check belongs in the function, where the next caller
    // inherits it, rather than at the one call site that happens to have it.
    let revoked = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        taiyaku_library::account::revoke_key(&conn, user_id, id)
    })
    .await;
    match revoked {
        Ok(Ok(true)) => StatusCode::NO_CONTENT.into_response(),
        Ok(Ok(false)) => (StatusCode::NOT_FOUND, "no such key").into_response(),
        _ => failed("revoking a key"),
    }
}

pub(crate) async fn list_sessions(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
) -> Response {
    let Some(principal) = principal_of(&extensions).cloned() else {
        return shut();
    };
    if let Some(refusal) = refuse_a_device_credential(&extensions) {
        return refusal;
    }
    let token = token_of(&headers);
    let listed = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        taiyaku_library::account::sessions_of(&conn, principal.user_id, token.as_deref())
            .map(|sessions| shown_sessions(&state.auth, &principal, sessions))
            .map(|sessions| sessions_body(sessions, |id| id))
    })
    .await;
    match listed {
        Ok(Ok(sessions)) => axum::Json(sessions).into_response(),
        _ => failed("listing sessions"),
    }
}

pub(crate) fn document_sessions_body(
    conn: &rusqlite::Connection,
    auth: &AuthConfig,
    principal: &Principal,
    token: &str,
) -> Result<Vec<serde_json::Value>, String> {
    let sessions =
        taiyaku_library::account::live_sessions_of(conn, principal.user_id, Some(token))?;
    let sessions = shown_sessions(auth, principal, sessions);
    Ok(sessions_body(sessions, |id| document_session_id(&id)))
}

/// Those of its account's `sessions` that `principal` is shown: with a shared
/// login the asking one alone, since the others are strangers' addresses and
/// browsers.
fn shown_sessions(
    auth: &AuthConfig,
    principal: &Principal,
    mut sessions: Vec<taiyaku_library::account::SessionSummary>,
) -> Vec<taiyaku_library::account::SessionSummary> {
    if has_shared_login(auth, principal) {
        sessions.retain(|session| session.current);
    }
    sessions
}

fn sessions_body(
    sessions: Vec<taiyaku_library::account::SessionSummary>,
    session_id: impl Fn(String) -> String,
) -> Vec<serde_json::Value> {
    sessions
        .into_iter()
        .map(|s| {
            serde_json::json!({
                "id": session_id(s.id),
                "created": s.created,
                "last_seen": s.last_seen,
                "user_agent": s.user_agent,
                "ip": s.ip,
                "current": s.current,
            })
        })
        .collect()
}

/// A document can name a session for revocation without handing its stored
/// token hash to the renderer. Ordinary API listings still use the legacy ID.
pub(crate) fn document_session_id(stored_id: &str) -> String {
    let digest = taiyaku_library::credential::token_sha256(&format!(
        "taiyaku:document-session-id:v1\0{stored_id}"
    ));
    format!("document-{digest}")
}

fn resolve_document_session_id(
    conn: &rusqlite::Connection,
    user_id: i64,
    reference: &str,
) -> Result<Option<String>, String> {
    Ok(
        taiyaku_library::account::live_sessions_of(conn, user_id, None)?
            .into_iter()
            .map(|session| session.id)
            .find(|id| document_session_id(id) == reference),
    )
}

/// Resolves a revocation target to a stored session ID.
///
/// Ordinary API callers pass the stored token hash directly. Document-seeded
/// callers pass `document-<64 lowercase hex>`, which resolves only against live
/// sessions of `user_id`; malformed or unmatched references answer `Ok(None)`.
pub(crate) fn resolve_revocation_session_id(
    conn: &rusqlite::Connection,
    user_id: i64,
    session_id: String,
) -> Result<Option<String>, String> {
    if let Some(digest) = session_id.strip_prefix("document-") {
        if digest.len() != 64
            || !digest
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
        {
            return Ok(None);
        }
        return resolve_document_session_id(conn, user_id, &session_id);
    }
    Ok(Some(session_id))
}

/// `DELETE /api/sessions/{id}` — end one of this account's sessions.
///
/// **A visitor's own is a sign-out**, as [`logout`] has it: they have the one
/// session they were made with, so without it nobody could reach the account.
pub(crate) async fn revoke_session(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
    axum::extract::Path(id): axum::extract::Path<String>,
) -> Response {
    let Some((user_id, visitor)) = principal_of(&extensions).map(|p| (p.user_id, p.visitor)) else {
        return shut();
    };
    if let Some(refusal) = refuse_a_device_credential(&extensions) {
        return refusal;
    }
    let token = token_of(&headers);
    let own = token.as_deref().is_some_and(|token| {
        let stored = taiyaku_library::credential::token_sha256(token);
        id == stored || id == document_session_id(&stored)
    });
    if !own
        && let Some(refusal) =
            refuse_a_shared_login(&state.auth, &extensions, "sign out another browser")
    {
        return refusal;
    }
    let revoked = tokio::task::spawn_blocking(move || {
        use taiyaku_library::{account, credential};

        let conn = state.library.conn();
        let Some(id) = resolve_revocation_session_id(&conn, user_id, id)? else {
            return Ok(false);
        };
        if visitor
            && let Some(token) = token
            && credential::token_sha256(&token) == id
        {
            return account::end_visit(&conn, state.library.progress_order(), &token);
        }
        account::revoke_session(&conn, user_id, &id)
    })
    .await;
    match revoked {
        Ok(Ok(true)) => StatusCode::NO_CONTENT.into_response(),
        Ok(Ok(false)) => (StatusCode::NOT_FOUND, "no such session").into_response(),
        _ => failed("revoking a session"),
    }
}

/// What one password change came to.
///
/// Three answers rather than a bool, because a client retries differently for
/// each — the same split `Attempt` makes on the login route, and for the same
/// reason.
enum Outcome {
    Changed,
    Wrong,
    TooMany,
}

/// Records a wrong current password under `key` and against the account (O279),
/// and answers what the change came to: a lockout where `key`'s record cannot
/// be made, as [`wrong_password`] has it.
fn wrong_current(
    conn: &rusqlite::Connection,
    key: &str,
    account: &taiyaku_library::account::Account,
) -> Outcome {
    let recorded = taiyaku_library::account::note_failure(conn, key);
    count_wrong_password(conn, account);
    if recorded.is_err() {
        return Outcome::TooMany;
    }
    Outcome::Wrong
}

/// Whether this account has spent its guesses at its own password from this
/// address. Fails closed, as [`locked_out`] does.
fn change_locked_out(state: &ServeState, key: &str) -> bool {
    let conn = state.library.conn();
    taiyaku_library::account::is_locked_out(&conn, key).unwrap_or(true)
}

#[derive(serde::Deserialize)]
pub(crate) struct PasswordChange {
    current: String,
    next: String,
}

/// `PUT /api/password` — change this account's own password.
///
/// **The current password is required even though the session already proves
/// who this is.** A session left open on a shared machine is exactly the case
/// where the difference matters: the cookie says "this browser was signed in",
/// and only the password says "the person here knows it". Without this, a
/// borrowed laptop is a permanent account takeover.
pub(crate) async fn change_password(
    State(state): State<Arc<ServeState>>,
    extensions: axum::http::Extensions,
    headers: axum::http::HeaderMap,
    axum::Json(body): axum::Json<PasswordChange>,
) -> Response {
    let Some(user_id) = principal_of(&extensions).map(|p| p.user_id) else {
        return shut();
    };
    if let Some(refusal) = refuse_a_device_credential(&extensions) {
        return refusal;
    }
    if let Some(refusal) = refuse_a_visitor(&extensions) {
        return refusal;
    }
    if let Some(refusal) = refuse_a_shared_login(&state.auth, &extensions, "change a password") {
        return refusal;
    }
    // **No `refuse_cross_site` here.** This is a guarded route, so the cookie
    // path runs the origin check inside `from_cookie`; re-applying it would
    // refuse every client authenticating with `Authorization: Basic` for having
    // no `Origin`, with a message about sessions. A header credential is not
    // CSRF-able, which is the stated reason `origin_is_acceptable` is
    // documented as the cookie path only. The `refuse_cross_site` call sites
    // are all `open_routes` handlers, which cannot inherit the guard's check.
    if body.next.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            "an empty password would let anybody who presses Enter sign in",
        )
            .into_response();
    }
    let address = crate::auth::client_of(&state.auth, &extensions, &headers);
    let token = token_of(&headers);

    // **§7 applies here too**: this verifies the current password with
    // argon2, and without counting the failures it would allow unlimited
    // guesses at the one secret standing between a borrowed session and
    // permanent account takeover, which is the exact scenario this route's
    // own doc says the current-password requirement exists for.
    let key = taiyaku_library::account::password_change_key(
        &taiyaku_library::account::limiter_address(address),
        user_id,
    );

    // The same three steps as `login`, so the wait holds no thread (O214).
    let changed = async move {
        let first = {
            let (state, key) = (Arc::clone(&state), key.clone());
            tokio::task::spawn_blocking(move || change_locked_out(&state, &key)).await?
        };
        if first {
            return Ok(Some(Outcome::TooMany));
        }
        // O57: a permit, and the same question again under it, the permit
        // kept until a failure is recorded. `login` has the reasoning. This
        // route is behind the guard, so its burst is one account's.
        let mut permit = state.auth.verifies.permit().await;
        tokio::task::spawn_blocking(move || {
            use taiyaku_library::account;

            if change_locked_out(&state, &key) {
                return Some(Outcome::TooMany);
            }

            let (found, phc) = {
                let conn = state.library.conn();
                let name: String = conn
                    .query_row("SELECT name FROM user WHERE id = ?1", [user_id], |row| {
                        row.get(0)
                    })
                    .ok()?;
                account::by_name(&conn, &name).ok()??
            };
            // Verified holding the permit and not the connection.
            if !verify_holding(&mut permit, &body.current, &phc) {
                return Some(wrong_current(&state.library.conn(), &key, &found));
            }
            // Hashed under the permit, in the memory the verify ran in, and
            // before the connection is taken, so that no request waits for argon2.
            let next = hash_holding(&mut permit, &body.next).ok()?;
            drop(permit);
            #[cfg(test)]
            state.auth.verifies.before_the_write().run();
            let conn = state.library.conn();
            // `token` is kept, so a reader is not signed out of the browser they
            // changed it from. Every other session ends (§4).
            if !account::change_password(&conn, user_id, &phc, &next, token.as_deref()).ok()? {
                // Reset or changed while this was verifying the old password, so
                // that password is a wrong one now, and is counted as `login`
                // counts one.
                return Some(wrong_current(&conn, &key, &found));
            }
            // Getting it right forgets the guesses before it.
            let _ = account::clear_failures(&conn, &key);
            Some(Outcome::Changed)
        })
        .await
    }
    .await;

    match changed {
        Ok(Some(Outcome::Changed)) => StatusCode::NO_CONTENT.into_response(),
        Ok(Some(Outcome::Wrong)) => {
            (StatusCode::FORBIDDEN, "that current password did not match").into_response()
        }
        Ok(Some(Outcome::TooMany)) => (
            StatusCode::TOO_MANY_REQUESTS,
            "too many failed attempts; try again shortly",
        )
            .into_response(),
        _ => failed("changing the password"),
    }
}

fn failed(what: &str) -> Response {
    (StatusCode::INTERNAL_SERVER_ERROR, format!("{what} failed")).into_response()
}

/// What a closed claim route answers. See [`claim`] for why it is a 404.
fn shut() -> Response {
    (StatusCode::NOT_FOUND, "not found").into_response()
}

/// `GET /api/me` — who the guard resolved this request to.
///
/// **Behind the guard**, so a 401 here is the reader's signal to show its login
/// screen. That is its first job: the reader calls it on load and routes
/// on the answer rather than discovering it is signed out halfway through
/// fetching a page.
///
/// `asset_versions` holds the server's parts of a page's and a tile's `?v=`
/// (`cover::page_version_suffix`, `cover::tile_version_suffix`,
/// `cover::render_tags`), completed on the client so sidecars stay clean.
pub(crate) async fn whoami(State(state): State<Arc<ServeState>>, request: Request) -> Response {
    let Some(principal) = request.extensions().get::<Principal>() else {
        // Unreachable behind the guard, which inserts one or refuses. Answered
        // rather than unwrapped so a future routing mistake is a 401 and not a
        // panic in the one endpoint whose job is to say whether you are signed
        // in.
        return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
    };
    axum::Json(me_body(&state.auth, principal)).into_response()
}

pub(crate) fn me_body(auth: &AuthConfig, principal: &Principal) -> serde_json::Value {
    serde_json::json!({
        "user_id": principal.user_id,
        "admin": principal.role == crate::auth::Role::Admin,
        "can_download": principal.can_download,
        "can_stream": principal.can_stream,
        "can_stamp": principal.can_stamp,
        "visitor": principal.visitor,
        "shared_login": has_shared_login(auth, principal),
        "asset_versions": {
            "page": crate::cover::page_version_suffix(),
            "tile": crate::cover::tile_version_suffix(),
            "jxl": crate::cover::JXL_JPEG_VERSION.to_string(),
            "render_tags": crate::cover::render_tags(),
        },
    })
}

/// How often a running server sweeps its expired sessions, lapsed
/// login-attempt windows and idle demo visitors, after `serve`'s sweep at its
/// start. A window lasts fifteen minutes and a failed sign-in under a new name
/// leaves a row, so a day between sweeps would keep a day of an address's
/// failures.
pub(crate) const SWEEP_EVERY: std::time::Duration = std::time::Duration::from_hours(1);

/// One sweep of the expired sessions, the lapsed login-attempt windows and the
/// idle demo visitors, those last whether or not the server lets in more,
/// answering a line for stderr for each that deleted a row or failed. On a
/// connection of its own, so a sweep that waits for the store's write lock
/// holds up no request on the shared one. Never fatal, as `serve`'s is not.
pub(crate) fn sweep(library: &taiyaku_library::Library) -> Vec<String> {
    use taiyaku_library::account;

    let conn = match library.working() {
        Ok(conn) => conn,
        Err(why) => {
            return vec![format!(
                "could not sweep expired sessions, lapsed login attempts and idle demo \
                 visitors: {why}"
            )];
        }
    };
    let mut lines = Vec::new();
    match account::sweep_expired_sessions(&conn) {
        Ok(0) => {}
        Ok(swept) => lines.push(format!("swept {swept} expired session(s)")),
        Err(why) => lines.push(format!("could not sweep expired sessions: {why}")),
    }
    match account::sweep_lapsed_attempts(&conn) {
        Ok(0) => {}
        Ok(swept) => lines.push(format!("swept {swept} lapsed login-attempt window(s)")),
        Err(why) => lines.push(format!("could not sweep lapsed login attempts: {why}")),
    }
    match account::sweep_visitors(&conn, library.progress_order()) {
        Ok(0) => {}
        Ok(swept) => lines.push(format!("deleted {swept} demo visitor(s)")),
        Err(why) => lines.push(format!("could not sweep idle demo visitors: {why}")),
    }
    lines
}

/// Runs [`sweep`] every `every`, each on the blocking pool since it writes
/// the store, the first one `every` from now: `serve` has swept at its start.
/// A sweep that panics is said and the schedule goes on. It runs for the
/// runtime's life, and answers the task so that a test can stop it.
pub(crate) fn spawn_sweeper(
    state: Arc<ServeState>,
    every: std::time::Duration,
) -> tokio::task::JoinHandle<()> {
    use std::io::Write as _;

    tokio::spawn(async move {
        let mut ticks = tokio::time::interval_at(tokio::time::Instant::now() + every, every);
        ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            ticks.tick().await;
            let sweeping = Arc::clone(&state);
            let swept = tokio::task::spawn_blocking(move || sweep(&sweeping.library)).await;
            let lines = swept.unwrap_or_else(|panicked| {
                vec![format!(
                    "taiyaku: the sweep of sessions, login attempts and demo visitors \
                     panicked: {panicked}"
                )]
            });
            // Not `eprintln!`, which panics when nothing reads stderr.
            let mut stderr = std::io::stderr();
            for line in lines {
                let _ = writeln!(stderr, "{line}");
            }
        }
    })
}

#[cfg(test)]
mod tests;
