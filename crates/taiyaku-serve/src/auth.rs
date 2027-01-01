//! The guard: one middleware, one [`Principal`], two shapes of refusal.
//!
//! Every path in `routes::guarded_routes` sits behind this, which is one layer
//! rather than one extractor per handler — a handler that forgot the extractor
//! would be open, and nothing would say so.
//!
//! **What is here is the HTTP shape of the question.** Who a credential belongs
//! to is `taiyaku_library::account`'s, because `taiyaku-cli` asks the same
//! question and cannot depend on this crate.
//!
//! Spec A2 §4 is the design; `2026-08-14-library-auth-design.md`.

use std::sync::Arc;

use axum::body::{Body, Bytes};
use axum::extract::{DefaultBodyLimit, FromRequest as _, Request, State};
use axum::http::{StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse as _, Response};
use taiyaku_library::account::Access;

use crate::ServeState;

/// One address range, as `--trusted-proxy` accepts it.
///
/// **Written by hand rather than pulled in as a crate.** Prefix matching over
/// `IpAddr` is thirty lines, and spec A2 names `argon2` as the one dependency
/// it needs. The same reasoning `opds::escape` and `opds::percent_encode`
/// already record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Cidr {
    base: std::net::IpAddr,
    prefix: u8,
}

impl std::str::FromStr for Cidr {
    type Err = String;

    /// `10.0.0.0/8`, `fd00::/8`, or a bare address — which is what a person
    /// means by `--trusted-proxy 10.0.0.1`, and refusing it would be pedantry
    /// about a form nobody would write by mistake.
    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let (address, prefix) = match text.split_once('/') {
            Some((address, prefix)) => (
                address,
                Some(
                    prefix
                        .parse::<u8>()
                        .map_err(|_| format!("`{text}`: `{prefix}` is not a prefix length"))?,
                ),
            ),
            None => (text, None),
        };
        // **Canonicalised here, where the width is decided.** `contains`
        // canonicalises too. The base and its width have to be decided on the
        // same form: a width taken from `::ffff:10.0.0.1` as typed would be
        // 128 against a base that compares as four bytes, and `prefix_matches`
        // would slice past them and panic on the first request from any v4
        // peer. Pinned by
        // `auth::tests::a_mapped_v6_range_matches_the_v4_peer_it_names`.
        let base: std::net::IpAddr = address
            .parse::<std::net::IpAddr>()
            .map_err(|_| format!("`{text}`: `{address}` is not an IP address"))?
            .to_canonical();
        let width = if base.is_ipv4() { 32 } else { 128 };
        let prefix = prefix.unwrap_or(width);
        if prefix > width {
            // The mapped case gets its own sentence, because the address a
            // person typed and the one being measured are different forms and
            // the bare number would look wrong: `::ffff:10.0.0.0/104` is an
            // IPv4 range written in IPv6, and /104 there means /8 here.
            let mapped = address.contains("::ffff:") && base.is_ipv4();
            return Err(format!(
                "`{text}`: /{prefix} is longer than the {width} bits of an IPv{} \
                 address{}",
                if base.is_ipv4() { 4 } else { 6 },
                if mapped {
                    format!(
                        " — `{address}` is an IPv4 address written in IPv6, so its \
                         prefix is counted in IPv4's 32 bits; /{} is what /{prefix} means here",
                        prefix.saturating_sub(96)
                    )
                } else {
                    String::new()
                }
            ));
        }
        Ok(Self { base, prefix })
    }
}

impl Cidr {
    /// Whether `addr` falls inside this range.
    ///
    /// A v4 address and a v6 range never match each other, deliberately: an
    /// IPv4-mapped v6 peer (`::ffff:10.0.0.1`) is canonicalised to its v4 form
    /// first, so `10.0.0.0/8` covers it, and anything else genuinely is a
    /// different address family.
    #[must_use]
    pub fn contains(&self, addr: std::net::IpAddr) -> bool {
        let addr = addr.to_canonical();
        // `self.base` is already canonical — `from_str` stores it that way, so
        // that the width it derived and the bytes compared here agree.
        match (self.base, addr) {
            (std::net::IpAddr::V4(base), std::net::IpAddr::V4(addr)) => {
                prefix_matches(&base.octets(), &addr.octets(), self.prefix)
            }
            (std::net::IpAddr::V6(base), std::net::IpAddr::V6(addr)) => {
                prefix_matches(&base.octets(), &addr.octets(), self.prefix)
            }
            _ => false,
        }
    }
}

/// Whether two addresses agree on their first `prefix` bits.
fn prefix_matches(base: &[u8], addr: &[u8], prefix: u8) -> bool {
    let whole = usize::from(prefix / 8);
    let spare = prefix % 8;
    if base[..whole] != addr[..whole] {
        return false;
    }
    if spare == 0 {
        return true;
    }
    // The high `spare` bits of the next byte, and nothing below them.
    let mask = 0xffu8 << (8 - spare);
    base[whole] & mask == addr[whole] & mask
}

/// The address to hold this request against, given who actually connected and
/// what they claim.
///
/// **`X-Forwarded-For` is honoured only from a configured peer**, which is §6's
/// first row: a boolean `--behind-proxy` would have to trust the header from
/// whatever connected, and on a misconfigured deployment that means trusting the
/// internet. Any client could then spoof its address and the rate limiter below
/// would be useless.
///
/// The **last** entry of the chain is taken, not the first. A proxy appends; the
/// entries before its own are whatever the client sent, so reading from the
/// front lets a client prepend an address of its choosing.
pub(crate) fn client_address(
    trusted: &[Cidr],
    peer: std::net::IpAddr,
    forwarded: Option<&str>,
) -> std::net::IpAddr {
    if !trusted.iter().any(|range| range.contains(peer)) {
        return peer;
    }
    forwarded
        .and_then(|chain| chain.rsplit(',').next())
        .and_then(|last| last.trim().parse().ok())
        .unwrap_or(peer)
}
/// Why a request's `X-Forwarded-For` is being ignored, when it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IgnoredForwarded {
    /// No `--trusted-proxy` is configured at all.
    NoProxy,
    /// Some are configured and none contains the peer that connected.
    NotListed,
}

/// The warning for a request whose `X-Forwarded-For` is being ignored, and
/// which case it is; `None` when nothing is being ignored.
///
/// **Separate from the `eprintln!` that prints it**, because a decision inside
/// an `eprintln!` cannot be asserted on. The warning it guards is the one that
/// tells an operator their rate limit is being applied to the proxy rather than
/// to a reader — precisely the message that must not cry wolf.
///
/// **It names the peer it saw, in both cases.** A value for
/// `TAIYAKU_TRUSTED_PROXY` that parses but is the wrong address stops the
/// no-proxy warning and leaves every reader held against the proxy's address;
/// the second case is what still speaks then. The peer in it is the value to
/// copy only if it is the proxy: the first unlisted request can come from any
/// client that reaches the port directly.
///
/// The `static`s at the call site are what make each case print once, and that
/// remains untestable in-process: a second test in the same binary sees an
/// atomic another test already swapped. Splitting the decision and the text out
/// is what makes the half that *can* be tested testable.
fn ignored_forwarded_warning(
    forwarded: bool,
    peer: std::net::IpAddr,
    config: &crate::session::AuthConfig,
) -> Option<(IgnoredForwarded, String)> {
    if !forwarded {
        return None;
    }
    if config.trusted_proxies.is_empty() {
        return Some((
            IgnoredForwarded::NoProxy,
            format!(
                "WARNING: a request carried X-Forwarded-For from {peer} and no trusted \
                 proxy (TAIYAKU_TRUSTED_PROXY / --trusted-proxy) is configured, so its \
                 forwarded address was ignored and every request is being held against \
                 the proxy's own address. The login rate limit therefore applies to a \
                 whole account rather than to one client, and anyone can lock a reader \
                 out. Set TAIYAKU_TRUSTED_PROXY or pass --trusted-proxy naming the proxy."
            ),
        ));
    }
    if config
        .trusted_proxies
        .iter()
        .any(|range| range.contains(peer))
    {
        return None;
    }
    Some((
        IgnoredForwarded::NotListed,
        format!(
            "WARNING: a request carried X-Forwarded-For from {peer}, which is not a \
             trusted proxy (TAIYAKU_TRUSTED_PROXY / --trusted-proxy); its forwarded \
             address was ignored and the request was held against {peer}. If {peer} \
             is your proxy, the configured value does not contain it."
        ),
    ))
}

/// [`client_address`], reading the peer and the header off what a handler has.
///
/// A convenience over the pure function above rather than a second rule: the
/// function is what the tests drive, because a `SocketAddr` and a `HeaderMap`
/// are harder to state a case with than an address and a string.
///
/// **A missing peer falls back to an unroutable address rather than to
/// nothing.** `ConnectInfo` is absent when the router was built without it —
/// which is what every `oneshot` test does — and a rate limiter keyed on
/// `Option` would either lock every such caller out together or exempt them
/// together. `0.0.0.0` is honest: this request arrived by a route that carries
/// no address.
pub(crate) fn client_of(
    config: &crate::session::AuthConfig,
    extensions: &axum::http::Extensions,
    headers: &axum::http::HeaderMap,
) -> std::net::IpAddr {
    // **`get_all`, not `get`.** `HeaderMap::get` answers the first value for a
    // repeated name, and a client can send its own `X-Forwarded-For` — so a
    // proxy that emits its own as a *second* header line, which several stacks
    // do by default, would leave the attacker's line the one read. Joining every
    // line puts the trusted hop's entry last, where `client_address`'s
    // last-element rule expects it.
    let forwarded = headers
        .get_all("x-forwarded-for")
        .iter()
        .filter_map(|value| value.to_str().ok())
        .collect::<Vec<_>>()
        .join(",");
    let forwarded = (!forwarded.is_empty()).then_some(forwarded);
    let peer = extensions
        .get::<axum::extract::ConnectInfo<std::net::SocketAddr>>()
        .map_or(std::net::IpAddr::from([0, 0, 0, 0]), |info| info.0.ip());

    // **A forwarded header that is being ignored can mean a misconfiguration
    // worth saying out loud, once per case: no trusted proxy configured, or
    // a peer that none of the configured ones contains.** §7 keys the lockout on
    // `(address, name)` precisely so one misconfigured client locks out only
    // itself — but behind a proxy that is not named by `--trusted-proxy`, every
    // request arrives from the proxy's own address, so the pair collapses to the
    // account and any stranger can lock a named reader out of every device.
    //
    // Not silently trusted instead — that is §6's first row, and would let any
    // client spoof its address. Said once per case rather than per request,
    // because a line per page turn is a line nobody reads.
    if let Some((case, text)) = ignored_forwarded_warning(forwarded.is_some(), peer, config) {
        static SAID_NO_PROXY: std::sync::atomic::AtomicBool =
            std::sync::atomic::AtomicBool::new(false);
        static SAID_NOT_LISTED: std::sync::atomic::AtomicBool =
            std::sync::atomic::AtomicBool::new(false);
        let said = match case {
            IgnoredForwarded::NoProxy => &SAID_NO_PROXY,
            IgnoredForwarded::NotListed => &SAID_NOT_LISTED,
        };
        if !said.swap(true, std::sync::atomic::Ordering::Relaxed) {
            eprintln!("{text}");
        }
    }

    client_address(&config.trusted_proxies, peer, forwarded.as_deref())
}

/// Admin or reader. Spec A2 §8 keeps this to two deliberately: no age ratings,
/// no content restrictions, no per-label filters — those exist for libraries
/// shared with children and were declined.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    Admin,
    User,
}

/// Who this request is, resolved once by [`guard`] and inserted as a request
/// extension for the handlers to read.
///
/// Carries no password hash and no token: `account::Account` is returned without
/// its hash for that reason, and the token that produced a session is not
/// recoverable from the row it matched.
///
/// `user_id` is read by the progress and notes routes, and `role` decides
/// `admin` in `/api/me`.
///
/// **`can_download` and `can_stream` are reported by `/api/me` and, per spec
/// C2, gate a route each** — `routes::refuse_if_cannot_download` reads the
/// first for the two download routes, `refuse_if_cannot_stream` reads the
/// second for `/pages` and the OPDS PSE stream, and neither gates a thumbnail,
/// a cover or any browse route, because a download-only account must still be
/// able to see its shelf. Both default to 1 (`schema/004_auth.sql:18`).
#[derive(Debug, Clone)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "mirrors the independent flag columns of the `user` table"
)]
pub struct Principal {
    pub user_id: i64,
    pub role: Role,
    pub can_download: bool,
    pub can_stream: bool,
    /// What this account may see, and **the restriction**: every library, or
    /// the libraries it was granted and every directory they reach
    /// (`account::access_for`), where `Only` with no directory sees nothing.
    ///
    /// **Always [`Access::Every`] for an administrator, whatever
    /// `user_library` holds — O86.** [`Principal::from_account`] decides that
    /// rather than each reader, so nothing downstream has to ask about the
    /// role: this field alone is the answer. The rows are untouched and become
    /// live on demotion. An admin who held a grant would see half a series
    /// while editing shared rows for all of it, which is what O86 was.
    ///
    /// Read by `library_api`, which passes it to every
    /// `taiyaku_library::browse` query so the filter is applied in SQL rather
    /// than after it. Spec C1 §5.1. A handler that may run without a principal
    /// reads it through [`access_of`].
    pub access: Access,

    /// **Not dominated by `role`, and the only field here that is not.**
    ///
    /// [`Principal::from_account`] folds `can_download`, `can_stream` and
    /// `access` into the admin role per O86 — an administrator is unrestricted
    /// in every dimension the schema has. This column is the exception, and
    /// the reason comes out of O86's own argument rather than against it.
    ///
    /// O86 exists because an administrator edits rows no grant can scope:
    /// `series_title` is keyed `(series_id, title)` with no per-work column,
    /// so a half-sighted admin could rename a series for the whole library
    /// while refreshing only the works their grant shows. **Every capability
    /// O86 dominates widens what an account may read**, and the incoherence
    /// it prevents is a *partial view* driving a *total write*. Neither half
    /// reaches this one: it decides whether an account may rewrite archives
    /// taiyaku does not own, a stamp names one work, and withholding it
    /// leaves no half-state — the stamp either happens or it does not.
    ///
    /// Spec C3 §6/§7 and
    /// the spec `2026-09-07-comicinfo-write-back-design.md`
    /// §1.1. Defaults to 0 (`schema/013_can_stamp.sql`), an administrator's
    /// account included.
    ///
    /// Pinned by `auth::tests::an_administrator_does_not_inherit_can_stamp`,
    /// which asserts the other two ARE inherited in the same breath, so this
    /// comment cannot drift from the code.
    pub can_stamp: bool,

    /// Whether this is a demo's visitor (`account::Account::visitor`), whose
    /// `role` is [`Role::User`].
    pub visitor: bool,
}

impl Principal {
    /// **An administrator is unrestricted in every dimension, whatever the
    /// rows say — O86.**
    ///
    /// `role`, the grants in `user_library`, `can_download` and `can_stream`
    /// are four independent settings and spec A2 lists them side by side
    /// without saying whether they compose. They do not: **role dominates the
    /// other three**, and this is the one place that is decided.
    ///
    /// The reason is not tidiness. An administrator edits rows that no grant
    /// can scope: `series_title` is keyed `(series_id, title)` with no
    /// per-work column to filter on, so `metadata::patch_series` writes it for
    /// the whole series while its own loop refreshes only the works the grant
    /// shows. A half-sighted admin could therefore rename a series for the
    /// entire library and leave the works they cannot see holding a stale
    /// cached document — O86. **This rule is why that cannot happen, rather
    /// than a refusal explaining why it must not.** The alternative was to
    /// reject a title edit whenever a series straddled the grant, which trades
    /// a coherent permission model for a rule every future shared-row edit
    /// would have to remember.
    ///
    /// **Dropped here rather than refused by `taiyaku library user
    /// grant-library`.** All three resolvers — API key, HTTP Basic, session
    /// cookie — build through this function, so no route can be forgotten;
    /// and a CLI refusal would leave an existing grant live, including one on
    /// an account promoted to admin after it was granted. The row is kept
    /// rather than deleted, so a demotion restores the grant it always held.
    ///
    /// An administrator's access is [`Access::Every`], the one case
    /// `taiyaku_library::browse` applies no filter for (see
    /// [`Principal::access`]).
    pub(crate) fn from_account(
        account: &taiyaku_library::account::Account,
        access: Access,
    ) -> Self {
        let role = if account.role == "admin" {
            Role::Admin
        } else {
            Role::User
        };
        let admin = role == Role::Admin;
        Self {
            user_id: account.id,
            role,
            can_download: admin || account.can_download,
            can_stream: admin || account.can_stream,
            // No `admin ||`, deliberately — see the field's doc comment.
            can_stamp: account.can_stamp,
            visitor: account.visitor,
            access: if admin { Access::Every } else { access },
        }
    }
}

/// The access of the request's principal, or **`Only` with no directory when
/// there is none**.
///
/// [`guard`] inserts a principal on every guarded route or refuses the
/// request, so a missing one is a handler reached some other way — a test
/// calling it directly, or a routing mistake — and either must see nothing
/// rather than everything.
pub(crate) fn access_of(extensions: &axum::http::Extensions) -> Access {
    extensions.get::<Principal>().map_or_else(
        || Access::Only {
            roots: Vec::new(),
            libraries: Vec::new(),
        },
        |principal| principal.access.clone(),
    )
}

/// The 401 an OPDS client needs and the 401 the reader needs, which are not the
/// same response.
///
/// §4: `WWW-Authenticate` is what makes Panels or Chunky prompt for
/// credentials — and it is also what makes a browser raise its own native auth
/// dialog, which the web app cannot style, cannot pre-fill and cannot recover
/// from. So `/opds` gets the header and `/api` gets plain JSON, and the reader
/// routes itself to its own login screen.
pub(crate) fn refuse(path: &str) -> Response {
    if path.starts_with("/opds") {
        (
            StatusCode::UNAUTHORIZED,
            [(header::WWW_AUTHENTICATE, "Basic realm=\"taiyaku\"")],
            "unauthorized",
        )
            .into_response()
    } else {
        (
            StatusCode::UNAUTHORIZED,
            [(header::CONTENT_TYPE, "application/json")],
            r#"{"error":"unauthorized"}"#,
        )
            .into_response()
    }
}

/// Resolve every request to a [`Principal`], or refuse it.
///
/// **Resolution happens inside `spawn_blocking`**, for the same reason every
/// handler in `routes.rs` does: it reads SQLite through `state.library`, whose
/// `conn()` is a `MutexGuard`, and a password costs an argon2 verify. Doing
/// any of it on the async worker stalls that whole tokio worker, and on a
/// `current_thread` runtime the whole runtime — which
/// `auth::tests::the_guard_does_not_stall_the_runtime` asserts. A guard is the
/// one piece of middleware every request passes through, so it is the worst
/// possible place to block.
pub(crate) async fn guard(
    State(state): State<Arc<ServeState>>,
    request: Request,
    next: Next,
) -> Response {
    let path = request.uri().path().to_string();
    // Only what resolution needs, cloned out, so the request can move into
    // `next.run` afterwards rather than being borrowed across an await.
    let offered = Offered::from(&state, &request);
    // Kept for the re-issue below, before `offered` moves into the closure.
    let cookie = offered.cookie.clone();
    let secure_cookies = state.auth.secure_cookies;
    let resolved = {
        let state = Arc::clone(&state);
        tokio::task::spawn_blocking(move || resolve(&state, &offered)).await
    };
    // A password waits for its verify permit here, between two pool tasks,
    // so the wait holds no thread and a flood of passwords leaves the pool to
    // every other request (O57, O214).
    let resolved = match resolved {
        Ok(Resolved::Password(password)) => {
            let permit = state.auth.verifies.permit().await;
            let state = Arc::clone(&state);
            tokio::task::spawn_blocking(move || verify_basic(&state, password, permit)).await
        }
        other => other,
    };

    let (principal, by, slid_cookie, verified) = match resolved {
        Ok(Resolved::Yes {
            principal,
            by,
            slid_cookie,
            verified,
        }) => (principal, by, slid_cookie, verified),
        Ok(Resolved::TooMany) => return too_many(),
        Ok(Resolved::CrossSite) => return cross_site(),
        // A `JoinError` lands in `_`, which is a panic in resolution: refusing
        // is the only safe reading of "we could not establish who this is".
        _ => return refuse(&path),
    };
    let mut request = request;
    let visitor = principal.visitor;
    request.extensions_mut().insert(principal);
    request.extensions_mut().insert(by);
    if let Some(verified) = verified {
        request.extensions_mut().insert(verified);
    }
    let request = if visitor {
        let read = within_a_visitors_limit(request).await;
        if read.is_ok() && !still_signed_in(&state, cookie.clone()).await {
            return refuse(&path);
        }
        read
    } else {
        Ok(request)
    };
    let mut response = match request {
        Ok(request) => next.run(request).await,
        Err(refusal) => refusal.into_response(),
    };

    // **The cookie slides where the row slid, in `from_cookie`**: `Max-Age`
    // counts from when the browser receives it, so a cookie set once at login
    // is dropped thirty days later however often it was used, while the row
    // says signed in. Only for a cookie: a key has no session to extend.
    if by == By::Cookie
        && let Some(token) = cookie
        && let Some(value) = crate::session::renewed_cookie(&token, secure_cookies, slid_cookie)
    {
        response.headers_mut().append(header::SET_COOKIE, value);
    }
    response
}

/// The longest request body a demo's visitor may send. Anybody can be one, and
/// what they save stays for a day, so the routes' own limits, which suit an
/// account somebody was given, would let one visitor after another fill the disk.
const VISITOR_BODY_MAX: usize = 64 * 1024;

/// `request` with its body read, or the 413 for one over [`VISITOR_BODY_MAX`].
///
/// **Read here rather than limited by a layer**, which each route's own
/// `DefaultBodyLimit` would replace, and which a handler that answers a body it
/// cannot read in its own way would hide. Counted as it arrives, so a body that
/// states no length is held to it too.
async fn within_a_visitors_limit(request: Request) -> Result<Request, (StatusCode, String)> {
    let (parts, body) = request.into_parts();
    let mut sent = Request::new(body);
    DefaultBodyLimit::max(VISITOR_BODY_MAX).apply(&mut sent);
    match Bytes::from_request(sent, &()).await {
        Ok(bytes) => Ok(Request::from_parts(parts, Body::from(bytes))),
        Err(refused) if refused.status() == StatusCode::PAYLOAD_TOO_LARGE => Err((
            StatusCode::PAYLOAD_TOO_LARGE,
            "a demo visitor can save 64 KiB at a time, and this is more".to_string(),
        )),
        Err(refused) => Err((refused.status(), refused.body_text())),
    }
}

/// Whether `cookie` still names a live session, asked once a visitor's body has
/// arrived. Signing out deletes a visitor's account, so a handler that wrote for
/// one gone meanwhile would answer 500 where the truth is 401. A sign-out later
/// than this can still meet a handler, whose write the store's foreign keys then
/// refuse.
///
/// Fails closed, as `session::from_cookie` does.
async fn still_signed_in(state: &Arc<ServeState>, cookie: Option<String>) -> bool {
    let Some(token) = cookie else {
        return false;
    };
    let state = Arc::clone(state);
    tokio::task::spawn_blocking(move || {
        let conn = state.library.read();
        matches!(
            taiyaku_library::account::session_owner_checked(&conn, &token),
            Ok(Some(_))
        )
    })
    .await
    .unwrap_or(false)
}

/// What resolving a request's credentials came to.
///
/// Three outcomes rather than an `Option`, because "no" and "not now" are
/// answered with different statuses and a client retries differently for each —
/// the same split `session::Attempt` makes on the login route, and for the same
/// reason.
enum Resolved {
    /// Authenticated, and by which credential — because a cookie's own lifetime
    /// has to be extended in the response and a header's must not be.
    Yes {
        principal: Principal,
        by: By,
        slid_cookie: bool,
        /// For [`By::Password`] alone.
        verified: Option<VerifiedHash>,
    },
    No,
    TooMany,
    /// A cookie that resolves to a real session, on a state-changing request
    /// whose `Origin` does not match.
    ///
    /// **Answered 403 rather than 401**, because the reader is signed in and
    /// `api.ts` routes a 401 to the login screen. An operator who leaves nginx's
    /// default `proxy_set_header Host $proxy_host` in place gets safe methods
    /// succeeding — `origin_is_acceptable` waves those through — so the library
    /// loads, and then the first debounced note or position write signs the
    /// reader out and discards their unsaved text. Signing in works, the cookie
    /// was always valid, and the next write throws them out again.
    ///
    /// `refuse_cross_site` answers the open routes the same way, and for the
    /// same reason.
    CrossSite,
    /// A password over `Authorization: Basic` that passed the first lockout
    /// read, to be verified once the guard holds a permit for it.
    Password(BasicPassword),
}

/// What [`verify_basic`] needs of a password the lockout did not refuse.
struct BasicPassword {
    name: String,
    secret: String,
    /// The pair's limiter key.
    key: String,
    /// The address's limiter key.
    wide: String,
}

/// The stored hash a request's password verified against, in the request's
/// extensions beside [`By::Password`], for a write that must not go through once
/// the account holds another. No `Debug`, so no log line can print it.
#[derive(Clone)]
pub(crate) struct VerifiedHash(pub(crate) String);

/// Which credential answered for this request.
///
/// **Inserted into the request's extensions**, not only used for the cookie
/// re-issue: the account-management routes read it to refuse an API key. A key
/// is a *device* credential — §2 justifies its fast hash by its role as an OPDS
/// page credential — and one typed into a third-party reader would otherwise
/// grant minting further keys, listing the owner's browsers with their
/// addresses, and signing every one of them out.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum By {
    /// A session cookie, carrying the raw token so the response can re-issue it.
    Cookie,
    /// `Authorization: Basic` with the account's **password**.
    ///
    /// Distinguished from a key because only the key is a *device* credential.
    Password,
    /// `Authorization: Basic` with a `tyk_` API key.
    Key,
}

impl By {
    /// Whether this credential may administer the account it authenticated.
    ///
    /// A key may not: §2 justifies its fast hash by its role as the thing an
    /// OPDS client presents for every page, and one typed into a third-party
    /// reader must not also mint keys or sign the owner's browsers out. A
    /// password and a session both may — they are the account itself.
    pub(crate) fn may_administer(self) -> bool {
        matches!(self, Self::Cookie | Self::Password)
    }
}

/// A signed-in reader whose state-changing request came from elsewhere.
///
/// 403 rather than 401 so the reader is not signed out by it — see
/// [`Resolved::CrossSite`].
fn cross_site() -> Response {
    (
        StatusCode::FORBIDDEN,
        [(header::CONTENT_TYPE, "application/json")],
        r#"{"error":"this request's Origin does not match this server. If it sits behind a proxy, that proxy must pass the browser's Host through — or name it with --trusted-proxy (or TAIYAKU_TRUSTED_PROXY) so X-Forwarded-Host is believed"}"#,
    )
        .into_response()
}

/// §7's refusal, on the guard rather than only on the login route.
fn too_many() -> Response {
    (
        StatusCode::TOO_MANY_REQUESTS,
        [(header::CONTENT_TYPE, "application/json")],
        r#"{"error":"too many failed attempts; try again shortly"}"#,
    )
        .into_response()
}

/// The credentials a request carries, lifted off it before resolution so no
/// `Request` has to cross a thread boundary.
struct Offered {
    basic: Option<String>,
    cookie: Option<String>,
    method: axum::http::Method,
    origin: Option<String>,
    host: Option<String>,
    /// Who to hold a failed password against (§7). Resolved here rather than in
    /// `from_basic` because `ConnectInfo` lives in the request's extensions and
    /// the request does not cross into `spawn_blocking`.
    client: std::net::IpAddr,
}

impl Offered {
    fn from(state: &ServeState, request: &Request) -> Self {
        let text = |name: axum::http::HeaderName| {
            request
                .headers()
                .get(name)
                .and_then(|value| value.to_str().ok())
                .map(str::to_string)
        };
        Self {
            basic: text(header::AUTHORIZATION),
            cookie: crate::session::token_of(request.headers()),
            method: request.method().clone(),
            origin: text(header::ORIGIN),
            host: crate::session::effective_host(
                &state.auth,
                request.extensions(),
                request.headers(),
            ),
            client: client_of(&state.auth, request.extensions(), request.headers()),
        }
    }
}

/// The credential this request carries, whatever kind it is.
///
/// **The cookie goes first**, because it is the reader's path and the common
/// one: a browser that sends both should be answered by its own session rather
/// than by whatever a password manager decided to fill in.
///
/// Falling through on a cookie that does not resolve is deliberate. A stale or
/// expired session accompanied by a valid `Authorization` header should be
/// answered by the header — otherwise a client with both would be locked out by
/// the weaker of its two credentials.
fn resolve(state: &ServeState, offered: &Offered) -> Resolved {
    if let Some(token) = offered.cookie.as_deref() {
        match crate::session::from_cookie(
            state,
            token,
            &offered.method,
            offered.origin.as_deref(),
            offered.host.as_deref(),
        ) {
            crate::session::FromCookie::Resolved { principal, slid } => {
                return Resolved::Yes {
                    principal,
                    by: By::Cookie,
                    slid_cookie: slid,
                    verified: None,
                };
            }
            // A real session refused for its origin is not a signed-out reader,
            // and must not be answered as one — but a header credential beside
            // it is still allowed to speak for the request.
            crate::session::FromCookie::CrossSite if offered.basic.is_none() => {
                return Resolved::CrossSite;
            }
            _ => {}
        }
    }
    let Some(header) = offered.basic.as_deref() else {
        return Resolved::No;
    };
    from_basic(state, header, offered.client)
}

/// `Authorization: Basic`, routed by [`taiyaku_library::credential::looks_like_api_key`].
///
/// **The key path never reaches argon2**, which is §2's whole point: one string
/// comparison decides, rather than an argon2 verify that falls back to the key
/// table. Every page request from an OPDS client carries this credential, so a
/// verify on it would be paid again on every page of a volume.
///
/// **And the password path does not hold the shared connection across
/// argon2.** `Library::conn()` hands out a `MutexGuard` over it (O52), so
/// verifying inside its scope would hold every write, Basic check and session
/// slide behind each login's hashing (reads have a pool, O42). [`verify_basic`]
/// reads the hash, drops the guard, verifies, and takes the connection again
/// afterwards — short holds rather than one long one.
///
/// **What it does hold across argon2 is one of the server's verify permits
/// (O57)**, which the guard awaits once this has read the lockout, and which
/// [`verify_basic`] gives back once the failure is recorded or the verify has
/// passed. The permit comes before the connection every time. The key path
/// returns before it is waited for.
fn from_basic(state: &ServeState, header: &str, client: std::net::IpAddr) -> Resolved {
    use taiyaku_library::{account, credential};

    let Some((name, secret)) = decode_basic(header) else {
        return Resolved::No;
    };

    if credential::looks_like_api_key(&secret) {
        // **Deliberately not rate limited**, which is §2's reasoning rather
        // than an omission: 256 bits from a CSPRNG has no dictionary and no
        // structure, so there is nothing for a limit to buy — while an OPDS
        // client presents this on every page of a volume and any limit worth
        // the name would lock a reader out of their own library.
        let conn = state.library.conn();
        // The shared connection, not the read pool: `by_api_key` also writes
        // the key's `last_used` when that is due, which a pooled read-only
        // connection refuses.
        let Ok(Some(found)) = account::by_api_key(&conn, &secret) else {
            return Resolved::No;
        };
        let Ok(access) = account::access_for(&conn, found.id) else {
            return Resolved::No;
        };
        return Resolved::Yes {
            principal: Principal::from_account(&found, access),
            by: By::Key,
            slid_cookie: false,
            verified: None,
        };
    }

    // **§7 applies here and not only to the login route**, which is what the
    // design says: "on the login route *and on failed
    // `Authorization: Basic` verification only*". Without this a password is
    // guessable at any rate through any guarded route, while ten tries at the
    // login route lock the pair out — guarding the one door a guesser has no
    // reason to use. Each guess also takes one of the server's verify permits
    // and the working memory that comes with it until its failure is
    // recorded, so the limit bounds a denial of service as much as a guess.
    //
    // Checked before the account is looked up, so a locked-out pair costs no
    // argon2 at all, and before the wait for a permit, so it costs no wait.
    let key = account::attempt_key(&account::limiter_address(client), &name);
    // **The wider key too, for the same reason the login route takes it**: the
    // pair's name half comes from the `Authorization` header, so a fresh
    // invented name is a fresh counter and the decoy verify in `verify_basic`
    // runs against no ceiling at all. `account::address_key` has the
    // reasoning; this route needs it more than the login route does, because
    // it is reachable on every guarded path rather than one.
    let wide = account::address_key(&account::limiter_address(client));
    if crate::session::locked_out(state, &wide, &key) {
        return Resolved::TooMany;
    }
    Resolved::Password(BasicPassword {
        name,
        secret,
        key,
        wide,
    })
}

/// The rest of [`from_basic`], for a caller holding `permit`: the lockout read
/// again, then the verify and its record.
///
/// **That first read bounds the flood and not the burst (O57)**: requests
/// that arrive together all pass it before any of them has failed. So the
/// lockout is read again under the permit, which is kept until this request's
/// own failure is recorded, and the only requests between the second read and
/// that record are the ones holding a permit. `session::login` does the same.
fn verify_basic(
    state: &ServeState,
    password: BasicPassword,
    mut permit: crate::session::VerifyPermit,
) -> Resolved {
    use taiyaku_library::{account, credential};

    let BasicPassword {
        name,
        secret,
        key,
        wide,
    } = password;
    if crate::session::locked_out(state, &wide, &key) {
        return Resolved::TooMany;
    }

    let found = {
        let conn = state.library.conn();
        account::by_name(&conn, &name).ok().flatten()
    };
    // A failure against an account that does not exist counts too, or the
    // limiter would only ever slow down guesses at names it had confirmed.
    let Some((found, phc)) = found else {
        // **The same work a real account costs**, because without it response
        // time would enumerate the roster: a known name would answer 401 after
        // an argon2 verify and an unknown one at once. The 401 branch's own
        // comment claims "a caller cannot enumerate names by the shape of the
        // answer"; timing is a shape.
        // The answer is discarded on purpose: what is wanted is the *cost*, so
        // that an unknown name is indistinguishable from a wrong password by
        // response time. `let _ =` rather than an `#[expect]`, because the
        // lint is right that a returned bool is usually a decision.
        let _ = crate::session::verify_holding(&mut permit, &secret, credential::DECOY_HASH);
        let conn = state.library.conn();
        // Both, unconditionally — `||` short-circuits, and the wide key is
        // the counter that bounds the cost of this exact path.
        let pair = account::note_failure(&conn, &key);
        let address = account::note_failure(&conn, &wide);
        if pair.is_err() || address.is_err() {
            return Resolved::TooMany;
        }
        return Resolved::No;
    };
    // The mutex is released above and re-taken below: argon2 runs holding the
    // permit and not the connection (O42, O52).
    if !crate::session::verify_holding(&mut permit, &secret, &phc) {
        let conn = state.library.conn();
        // A failure that cannot be recorded is answered as a lockout rather
        // than as an ordinary refusal: an unrecordable failure is an unbounded
        // one, and the safe reading of "the limiter is not working" is to stop.
        // Both, unconditionally — `||` short-circuits, and the wide key is
        // the counter that bounds the cost of this exact path.
        let pair = account::note_failure(&conn, &key);
        let address = account::note_failure(&conn, &wide);
        crate::session::count_wrong_password(&conn, &found);
        if pair.is_err() || address.is_err() {
            return Resolved::TooMany;
        }
        return Resolved::No;
    }
    // The verify passed and there is no failure to record.
    drop(permit);

    let conn = state.library.conn();
    // Getting it right forgets the mistakes before it — the pair only, so one
    // correct credential from a shared address cannot reset a guesser's wide
    // budget. See the same split in `session::login`. Never waited for
    // (O272), as every Basic request whose password verifies comes here: a clear
    // the write lock refuses leaves the failures for the next success to forget.
    let _ = taiyaku_library::without_waiting(&conn, |conn| account::clear_failures(conn, &key));
    let Ok(access) = account::access_for(&conn, found.id) else {
        return Resolved::No;
    };
    Resolved::Yes {
        principal: Principal::from_account(&found, access),
        by: By::Password,
        slid_cookie: false,
        verified: Some(VerifiedHash(phc)),
    }
}

/// [`from_basic`] and then [`verify_basic`] under a permit, as the guard runs
/// them, for a test that resolves a header without sending a request.
#[cfg(test)]
fn from_basic_verified(state: &ServeState, header: &str, client: std::net::IpAddr) -> Resolved {
    match from_basic(state, header, client) {
        Resolved::Password(password) => {
            verify_basic(state, password, state.auth.verifies.permit_blocking())
        }
        other => other,
    }
}

/// The name and secret inside an `Authorization: Basic` header.
///
/// `split_once` rather than `split`: a password may contain a colon and the
/// username may not, which is what RFC 7617 says and what a generated API key in
/// the password field depends on.
fn decode_basic(header: &str) -> Option<(String, String)> {
    use base64::Engine as _;

    // **Case-insensitively**, because RFC 7235 defines `auth-scheme` that way.
    // A client sending `basic ` would otherwise be refused every time, and look
    // like a wrong password.
    let (scheme, encoded) = header.split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("basic") {
        return None;
    }
    let decoded = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .ok()?;
    let pair = String::from_utf8(decoded).ok()?;
    let (name, secret) = pair.split_once(':')?;
    Some((name.to_string(), secret.to_string()))
}

#[cfg(test)]
mod tests;
