use std::sync::Arc;

use axum::body::Body;
use axum::http::{Method, Request, StatusCode};
use taiyaku_library::{account, credential};
use tower::ServiceExt as _;

use super::*;
use crate::routes::build_router;

/// §10: "The session token in the database is not the token in the cookie —
/// asserted by inequality, so storing it raw fails rather than passing by
/// inspection."
#[test]
fn the_stored_session_is_not_the_cookie_value() {
    let library = taiyaku_library::Library::open_in_memory().expect("library");
    let conn = library.conn();
    let token = credential::mint_token();
    account::open_session(&conn, 1, &token, None, None).expect("opens");

    let stored: String = conn
        .query_row("SELECT token_sha256 FROM session", [], |row| row.get(0))
        .expect("reads");
    assert_ne!(stored, token, "the raw token reached the database");
    assert_eq!(stored, credential::token_sha256(&token));
}

/// §4's cookie flags. `Secure` is the one that varies, and it varies on
/// configuration rather than on environment.
#[test]
fn cookie_flags_follow_the_configuration() {
    let plain = set_cookie("tok", false);
    assert!(plain.contains("taiyaku_session=tok"));
    assert!(plain.contains("HttpOnly"));
    assert!(plain.contains("SameSite=Lax"));
    assert!(plain.contains("Path=/"));
    assert!(plain.contains("Max-Age=2592000"), "thirty days in seconds");
    assert!(
        !plain.contains("Secure"),
        "Secure without a trusted proxy would break a plain-HTTP deployment \
         silently — the cookie would simply never come back"
    );

    let secured = set_cookie("tok", true);
    assert!(secured.contains("Secure"));

    // Clearing keeps the flags, because a browser matches a replacement cookie
    // on its attributes: one cleared without `Secure` does not replace one set
    // with it, and the reader stays logged in after pressing log out.
    let cleared = clear_cookie(true);
    assert!(cleared.contains("Max-Age=0"));
    assert!(cleared.contains("HttpOnly"));
    assert!(cleared.contains("Secure"));
}

/// §4: changing a password ends every other session, so a compromised one
/// cannot outlive the change that was meant to end it — **and keeps the current
/// one**, so changing your own password does not log you out of the browser you
/// changed it from.
#[test]
fn a_password_change_ends_every_session_but_this_one() {
    let library = taiyaku_library::Library::open_in_memory().expect("library");
    let conn = library.conn();
    let mine = credential::mint_token();
    let theirs = credential::mint_token();
    account::open_session(&conn, 1, &mine, None, None).expect("opens");
    account::open_session(&conn, 1, &theirs, None, None).expect("opens");

    let closed = account::close_other_sessions(&conn, 1, &mine).expect("closes");
    assert_eq!(closed, 1);
    assert!(
        account::session_owner(&conn, &mine)
            .expect("reads")
            .is_some()
    );
    assert!(
        account::session_owner(&conn, &theirs)
            .expect("reads")
            .is_none()
    );
}

/// **API keys survive a password change**, deliberately: they are independent
/// credentials with their own revocation, and bundling them would make rotating
/// a password silently break every reader in the house.
#[test]
fn a_password_change_leaves_api_keys_alone() {
    let library = taiyaku_library::Library::open_in_memory().expect("library");
    let conn = library.conn();
    // A key does not authenticate an unclaimed account, so this needs a claimed
    // one — the subject here is what a password change does to keys, not the
    // locked-account refusal.
    let phc = credential::hash_password("first").expect("hashes");
    conn.execute("UPDATE user SET password_hash = ?1 WHERE id = 1", [&phc])
        .expect("claims");
    let secret = credential::mint_api_key();
    conn.execute(
        "INSERT INTO api_key (user_id, name, secret_sha256) VALUES (1, 'phone', ?1)",
        [credential::token_sha256(&secret)],
    )
    .expect("inserts");
    let mine = credential::mint_token();
    account::open_session(&conn, 1, &mine, None, None).expect("opens");

    account::close_other_sessions(&conn, 1, &mine).expect("closes");

    assert!(
        account::by_api_key(&conn, &secret)
            .expect("reads")
            .is_some()
    );
}

/// An expired row resolves to nobody and is deleted on the lookup that found
/// it, per §4's "deleted lazily on lookup and swept at startup".
#[test]
fn an_expired_session_resolves_to_nobody_and_is_removed() {
    let library = taiyaku_library::Library::open_in_memory().expect("library");
    let conn = library.conn();
    let token = credential::mint_token();
    conn.execute(
        "INSERT INTO session (token_sha256, user_id, expires)
         VALUES (?1, 1, datetime('now', '-1 hour'))",
        [credential::token_sha256(&token)],
    )
    .expect("inserts");

    assert!(
        account::session_owner(&conn, &token)
            .expect("reads")
            .is_none()
    );
    let left: i64 = conn
        .query_row("SELECT COUNT(*) FROM session", [], |row| row.get(0))
        .expect("counts");
    assert_eq!(left, 0, "the expired row was not swept on lookup");
}

/// Using a session slides its expiry forward, which is what makes a thirty-day
/// session one login per browser per month rather than one per month exactly.
#[test]
fn using_a_session_slides_its_expiry_forward() {
    let library = taiyaku_library::Library::open_in_memory().expect("library");
    let conn = library.conn();
    let token = credential::mint_token();
    conn.execute(
        "INSERT INTO session (token_sha256, user_id, expires)
         VALUES (?1, 1, datetime('now', '+1 hour'))",
        [credential::token_sha256(&token)],
    )
    .expect("inserts");

    account::session_owner(&conn, &token)
        .expect("reads")
        .expect("resolves");

    let expires: String = conn
        .query_row("SELECT expires FROM session", [], |row| row.get(0))
        .expect("reads");
    let far_off: String = conn
        .query_row("SELECT datetime('now', '+2 days')", [], |row| row.get(0))
        .expect("reads");
    assert!(
        expires > far_off,
        "expiry did not slide: {expires} is not beyond {far_off}"
    );
}

/// §4's CSRF rule. **An absent `Origin` is refused rather than assumed
/// same-origin**, because absent is precisely what a forged cross-site form
/// produces.
#[test]
fn state_changing_methods_need_a_matching_origin() {
    assert!(origin_is_acceptable(
        &Method::GET,
        None,
        Some("example:8484")
    ));
    assert!(origin_is_acceptable(
        &Method::HEAD,
        None,
        Some("example:8484")
    ));

    for method in [Method::PUT, Method::POST, Method::PATCH, Method::DELETE] {
        assert!(
            !origin_is_acceptable(&method, None, Some("example:8484")),
            "{method} with no Origin was allowed"
        );
        assert!(
            !origin_is_acceptable(&method, Some("http://evil.test"), Some("example:8484")),
            "{method} from a foreign Origin was allowed"
        );
        assert!(
            origin_is_acceptable(&method, Some("http://example:8484"), Some("example:8484")),
            "{method} from its own Origin was refused"
        );
    }

    // A prefix match would let `example:8484.evil.test` through; an authority
    // comparison does not.
    assert!(!origin_is_acceptable(
        &Method::PUT,
        Some("http://example:8484.evil.test"),
        Some("example:8484"),
    ));
}

/// The whole round trip through the router: log in, use the cookie, log out,
/// and find the cookie no longer works.
#[tokio::test]
async fn a_session_can_be_opened_used_and_ended() {
    let tmp = crate::test_support::Fixture::new("session-round-trip");
    let state = Arc::new(crate::test_support::state(&tmp));

    let login = build_router(state.clone())
        .oneshot(
            Request::post("/api/session")
                .header("content-type", "application/json")
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::from(format!(
                    r#"{{"name":"{}","password":"{}"}}"#,
                    crate::test_support::FIXTURE_NAME,
                    crate::test_support::FIXTURE_PASSWORD
                )))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(login.status(), StatusCode::NO_CONTENT);

    let set = login
        .headers()
        .get("set-cookie")
        .and_then(|value| value.to_str().ok())
        .expect("a Set-Cookie")
        .to_string();
    let cookie = set
        .split(';')
        .next()
        .expect("a name=value pair")
        .to_string();
    assert!(cookie.starts_with("taiyaku_session="));

    let used = build_router(state.clone())
        .oneshot(
            Request::get("/api/works")
                .header("cookie", &cookie)
                .header("host", "test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(
        used.status(),
        StatusCode::OK,
        "the session cookie did not work"
    );

    let out = build_router(state.clone())
        .oneshot(
            Request::delete("/api/session")
                .header("cookie", &cookie)
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(out.status(), StatusCode::NO_CONTENT);

    let after = build_router(state)
        .oneshot(
            Request::get("/api/works")
                .header("cookie", &cookie)
                .header("host", "test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(
        after.status(),
        StatusCode::UNAUTHORIZED,
        "the cookie still worked after logging out"
    );
}

/// A wrong password is one refusal shape whether the account exists or not, so
/// a caller cannot enumerate names by the answer.
#[tokio::test]
async fn a_bad_login_says_the_same_thing_whoever_it_names() {
    let tmp = crate::test_support::Fixture::new("session-bad-login");
    let state = Arc::new(crate::test_support::state(&tmp));

    let mut answers = Vec::new();
    for body in [
        r#"{"name":"local","password":"wrong"}"#,
        r#"{"name":"nobody-at-all","password":"wrong"}"#,
    ] {
        let response = build_router(state.clone())
            .oneshot(
                Request::post("/api/session")
                    .header("content-type", "application/json")
                    .header("host", "test")
                    .header("origin", "http://test")
                    .body(Body::from(body))
                    .unwrap(),
            )
            .await
            .expect("answers");
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        assert!(response.headers().get("set-cookie").is_none());
        answers.push(
            String::from_utf8(
                axum::body::to_bytes(response.into_body(), 1 << 16)
                    .await
                    .unwrap()
                    .to_vec(),
            )
            .unwrap(),
        );
    }
    assert_eq!(
        answers[0], answers[1],
        "a wrong password and an unknown account answered differently, which \
         is how an account list gets enumerated"
    );
}

/// A cookie is not enough for a state-changing request without a matching
/// `Origin` — the CSRF rule, asserted through the router rather than only on
/// the predicate.
#[tokio::test]
async fn a_cookie_alone_cannot_change_state_cross_site() {
    let tmp = crate::test_support::Fixture::new("session-csrf");
    let state = crate::test_support::state(&tmp);
    let token = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &token, None, None).expect("opens");
    }
    let state = Arc::new(state);
    let cookie = format!("{COOKIE_NAME}={token}");

    let forged = build_router(state.clone())
        .oneshot(
            Request::put("/api/works/t/progress")
                .header("cookie", &cookie)
                .header("host", "test")
                .header("origin", "http://evil.test")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"edition":"raw","slot":1}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    // **403, not 401.** The reader is signed in and their cookie is valid; the
    // request came from elsewhere. `api.ts` routes a 401 to the login screen, so
    // a 401 here would sign the reader out and discard their unsaved notes.
    assert_eq!(forged.status(), StatusCode::FORBIDDEN);

    let same_site = build_router(state)
        .oneshot(
            Request::put("/api/works/t/progress")
                .header("cookie", &cookie)
                .header("host", "test")
                .header("origin", "http://test")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"edition":"raw","slot":1}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(same_site.status(), StatusCode::NO_CONTENT);
}

/// **A stale cookie beside a valid header is answered by the header.**
///
/// The cookie is tried first because it is the reader's common path; falling
/// through when it does not resolve is what stops a client holding both from
/// being locked out by the weaker of its two credentials.
#[tokio::test]
async fn a_dead_cookie_does_not_veto_a_valid_header() {
    let tmp = crate::test_support::Fixture::new("session-fallthrough");
    let state = Arc::new(crate::test_support::state(&tmp));

    let response = build_router(state)
        .oneshot(
            Request::get("/api/works")
                .header("cookie", format!("{COOKIE_NAME}=never-was-a-session"))
                .header(
                    "authorization",
                    crate::test_support::fixture_authorization(),
                )
                .header("host", "test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::OK);
}

/// `/api/me` is behind the guard, so a 401 there is the reader's signal to show
/// its login screen rather than an error to display.
#[tokio::test]
async fn whoami_is_guarded_and_answers_the_resolved_principal() {
    let tmp = crate::test_support::Fixture::new("session-me");
    let state = Arc::new(crate::test_support::state(&tmp));

    let anonymous = build_router(state.clone())
        .oneshot(Request::get("/api/me").body(Body::empty()).unwrap())
        .await
        .expect("answers");
    assert_eq!(anonymous.status(), StatusCode::UNAUTHORIZED);

    let signed_in = build_router(state)
        .oneshot(
            Request::get("/api/me")
                .header(
                    "authorization",
                    crate::test_support::fixture_authorization(),
                )
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(signed_in.status(), StatusCode::OK);
    let body = String::from_utf8(
        axum::body::to_bytes(signed_in.into_body(), 1 << 16)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap();
    assert!(body.contains("\"user_id\":1"), "answered {body}");
    assert!(body.contains("\"admin\":true"), "answered {body}");
}

/// **Login CSRF: a cross-site page must not be able to log a reader in.**
///
/// The attack is not "steal the session" — it is the reverse. A page on another
/// origin makes the victim's browser post the *attacker's* credentials, and the
/// victim then reads, annotates and records positions into an account the
/// attacker can log into and read back.
///
/// `login` and `logout` sit outside the guard, so they apply the origin check
/// §4 gives every other state-changing request themselves. Two accidents of the
/// browser stand in the way as well: an HTML form cannot send
/// `application/json`, and `fetch` with that content type — or with `DELETE` —
/// triggers a CORS preflight this server never answers. Both are real, and
/// neither is this server's doing: adding a permissive CORS layer, or an
/// extractor that accepts a form encoding, would open it with nothing here
/// changing to say so.
#[tokio::test]
async fn a_cross_site_page_cannot_log_a_reader_in_or_out() {
    let tmp = crate::test_support::Fixture::new("session-login-csrf");
    let state = Arc::new(crate::test_support::state(&tmp));
    let credentials = format!(
        r#"{{"name":"{}","password":"{}"}}"#,
        crate::test_support::FIXTURE_NAME,
        crate::test_support::FIXTURE_PASSWORD
    );

    let forged = build_router(state.clone())
        .oneshot(
            Request::post("/api/session")
                .header("content-type", "application/json")
                .header("host", "test")
                .header("origin", "http://evil.test")
                .body(Body::from(credentials.clone()))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(
        forged.status(),
        StatusCode::FORBIDDEN,
        "a login from a foreign Origin was accepted"
    );
    assert!(
        forged.headers().get("set-cookie").is_none(),
        "a refused login must not hand out a session"
    );

    // Absent is refused too, and for the reason §4 already gives about the
    // guarded routes: absent is precisely what a forged cross-site form
    // produces, so assuming same-origin resolves the ambiguity the wrong way.
    let anonymous_origin = build_router(state.clone())
        .oneshot(
            Request::post("/api/session")
                .header("content-type", "application/json")
                .header("host", "test")
                .body(Body::from(credentials.clone()))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(anonymous_origin.status(), StatusCode::FORBIDDEN);

    // Logout is the same shape and a smaller prize — an attacker who can forge
    // it can only sign the reader out — but it costs nothing to close and
    // leaving it open would make the rule "every state change checks its
    // origin, except this one".
    let forged_logout = build_router(state.clone())
        .oneshot(
            Request::delete("/api/session")
                .header("host", "test")
                .header("origin", "http://evil.test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(forged_logout.status(), StatusCode::FORBIDDEN);

    // And the reader's own origin still works.
    let honest = build_router(state)
        .oneshot(
            Request::post("/api/session")
                .header("content-type", "application/json")
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::from(credentials))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(honest.status(), StatusCode::NO_CONTENT);
    assert!(honest.headers().get("set-cookie").is_some());
}

/// A refused origin is **403 rather than 401**, and that is a diagnosis rather
/// than a preference: every client reads a 401 from a login route as "wrong
/// password". A misconfigured reverse proxy that rewrites `Origin` or drops
/// `Host` would otherwise present as every account's password being wrong at
/// once, which is the least actionable message this server could send.
#[tokio::test]
async fn a_refused_origin_does_not_read_as_a_wrong_password() {
    let tmp = crate::test_support::Fixture::new("session-403-not-401");
    let state = Arc::new(crate::test_support::state(&tmp));

    let response = build_router(state)
        .oneshot(
            Request::post("/api/session")
                .header("content-type", "application/json")
                .header("host", "test")
                .header("origin", "http://evil.test")
                .body(Body::from(r#"{"name":"local","password":"whatever"}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::FORBIDDEN);
    let body = String::from_utf8(
        axum::body::to_bytes(response.into_body(), 1 << 16)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap();
    assert!(
        body.to_lowercase().contains("origin"),
        "the refusal must name what was wrong with the request: {body}"
    );
}

/// §7 through the router: after enough failures the route stops answering
/// "wrong password" and starts answering "not now", and the right password does
/// not get through while it does.
///
/// **429 rather than 401**, because they are different facts and a client
/// retries differently for each — a reader told "wrong password" ten times
/// starts doubting the password.
#[tokio::test]
async fn a_run_of_failures_locks_the_pair_out_and_the_right_password_waits() {
    let tmp = crate::test_support::Fixture::new("session-lockout");
    let state = Arc::new(crate::test_support::state(&tmp));

    let attempt = |password: &'static str| {
        let state = state.clone();
        async move {
            build_router(state)
                .oneshot(
                    Request::post("/api/session")
                        .header("content-type", "application/json")
                        .header("host", "test")
                        .header("origin", "http://test")
                        .body(Body::from(format!(
                            r#"{{"name":"{}","password":"{password}"}}"#,
                            crate::test_support::FIXTURE_NAME
                        )))
                        .unwrap(),
                )
                .await
                .expect("answers")
                .status()
        }
    };

    for _ in 0..taiyaku_library::account::LOCKOUT_AFTER {
        assert_eq!(attempt("wrong").await, StatusCode::UNAUTHORIZED);
    }

    assert_eq!(
        attempt("wrong").await,
        StatusCode::TOO_MANY_REQUESTS,
        "the eleventh failure still read as a wrong password"
    );
    assert_eq!(
        attempt(crate::test_support::FIXTURE_PASSWORD).await,
        StatusCode::TOO_MANY_REQUESTS,
        "a locked-out pair must not be let in by getting it right on the next try"
    );
}

/// Getting it right forgets the failures before it, so two typos do not
/// accumulate against the next slip weeks later.
#[tokio::test]
async fn succeeding_forgets_the_failures_before_it() {
    let tmp = crate::test_support::Fixture::new("session-forgets");
    let state = Arc::new(crate::test_support::state(&tmp));

    let attempt = |password: String| {
        let state = state.clone();
        async move {
            build_router(state)
                .oneshot(
                    Request::post("/api/session")
                        .header("content-type", "application/json")
                        .header("host", "test")
                        .header("origin", "http://test")
                        .body(Body::from(format!(
                            r#"{{"name":"{}","password":"{password}"}}"#,
                            crate::test_support::FIXTURE_NAME
                        )))
                        .unwrap(),
                )
                .await
                .expect("answers")
                .status()
        }
    };

    for _ in 0..taiyaku_library::account::LOCKOUT_AFTER - 1 {
        assert_eq!(attempt("wrong".to_string()).await, StatusCode::UNAUTHORIZED);
    }
    assert_eq!(
        attempt(crate::test_support::FIXTURE_PASSWORD.to_string()).await,
        StatusCode::NO_CONTENT
    );

    // The count is back to zero, so a fresh run of failures gets the full
    // allowance rather than tripping on the first.
    for _ in 0..taiyaku_library::account::LOCKOUT_AFTER - 1 {
        assert_eq!(attempt("wrong".to_string()).await, StatusCode::UNAUTHORIZED);
    }
}

/// A failure against an account that does not exist counts too, or the limiter
/// would only ever slow down guesses at names it had already confirmed.
#[tokio::test]
async fn guessing_at_names_is_rate_limited_as_well() {
    let tmp = crate::test_support::Fixture::new("session-name-guess");
    let state = Arc::new(crate::test_support::state(&tmp));

    let attempt = |name: String| {
        let state = state.clone();
        async move {
            build_router(state)
                .oneshot(
                    Request::post("/api/session")
                        .header("content-type", "application/json")
                        .header("host", "test")
                        .header("origin", "http://test")
                        .body(Body::from(format!(
                            r#"{{"name":"{name}","password":"whatever"}}"#
                        )))
                        .unwrap(),
                )
                .await
                .expect("answers")
                .status()
        }
    };

    // The same name every time, since the key is (address, name) — a guesser
    // trying a different name each time is a different pair, which is the
    // trade §7 makes deliberately and is worth stating rather than pretending
    // otherwise.
    for _ in 0..taiyaku_library::account::LOCKOUT_AFTER {
        assert_eq!(
            attempt("no-such-account".to_string()).await,
            StatusCode::UNAUTHORIZED
        );
    }
    assert_eq!(
        attempt("no-such-account".to_string()).await,
        StatusCode::TOO_MANY_REQUESTS
    );
}

/// **A new name on every request does not buy unlimited hashing.**
///
/// `guessing_at_names_is_rate_limited_as_well` above states the pair key's gap
/// and calls it a deliberate §7 trade. `credential::DECOY_HASH` makes an
/// unknown name cost what a real one costs, to close a timing oracle, so with
/// the pair key alone every name nobody has ever used would cost an argon2
/// verify and leave a `login_attempt` row behind, with no counter it could ever
/// reach: an unauthenticated denial of service. The wider key — the address
/// alone, at `ADDRESS_LOCKOUT_AFTER` — is what bounds it, and it is checked
/// before the decoy runs.
#[tokio::test]
async fn inventing_a_new_name_every_time_does_not_buy_unlimited_hashing() {
    use taiyaku_library::account::ADDRESS_LOCKOUT_AFTER;

    let tmp = crate::test_support::Fixture::new("session-name-flood");
    let state = Arc::new(crate::test_support::state(&tmp));

    let attempt = |name: String| {
        let state = state.clone();
        async move {
            build_router(state)
                .oneshot(
                    Request::post("/api/session")
                        .header("content-type", "application/json")
                        .header("host", "test")
                        .header("origin", "http://test")
                        .body(Body::from(format!(
                            r#"{{"name":"{name}","password":"whatever"}}"#
                        )))
                        .unwrap(),
                )
                .await
                .expect("answers")
                .status()
        }
    };

    // One real request with a name nobody has ever held. It is refused, and it
    // must leave a row under the address-only key — which is the half the pair
    // key could never see.
    assert_eq!(
        attempt("nobody-one".to_string()).await,
        StatusCode::UNAUTHORIZED
    );
    let wide: String = state
        .library
        .conn()
        .query_row(
            "SELECT key FROM login_attempt WHERE key NOT LIKE '%' || char(10) || '%'",
            [],
            |row| row.get(0),
        )
        .expect("a request with an unknown name recorded nothing against the address alone");

    // **Wound forward rather than driven there by ADDRESS_LOCKOUT_AFTER real
    // requests.** Each one costs a full argon2 verify by design — that is the
    // cost this ceiling exists to bound. Three requests prove what is actually
    // in question: that a fresh name is still counted, and that the gate fires
    // when the count arrives.
    state
        .library
        .conn()
        .execute(
            "UPDATE login_attempt SET count = ?2 WHERE key = ?1",
            rusqlite::params![&wide, ADDRESS_LOCKOUT_AFTER - 1],
        )
        .expect("winds the window forward");

    assert_eq!(
        attempt("nobody-two".to_string()).await,
        StatusCode::UNAUTHORIZED,
        "the last of the allowance is still spendable"
    );
    assert_eq!(
        attempt("nobody-three".to_string()).await,
        StatusCode::TOO_MANY_REQUESTS,
        "a fresh name still bought another argon2 verify, so an unauthenticated \
         caller can spend this server's memory and threads without limit"
    );

    // And the rows stop accumulating with the hashing, which is the other half
    // of what an unmetered key would cost: one `login_attempt` row per invented
    // name, kept until the next sweep.
    let rows: i64 = state
        .library
        .conn()
        .query_row("SELECT COUNT(*) FROM login_attempt", [], |row| row.get(0))
        .expect("counts");
    assert_eq!(
        rows, 3,
        "the refused third request still wrote a row, so the table grows once \
         per name offered however long the flood runs"
    );
}

/// A state whose fixture account has been put back to locked, so the library
/// reads as unclaimed — which is what a fresh one is, and what
/// `test_support::library` deliberately is not.
fn unclaimed(dir: &std::path::Path, allow_web_setup: bool) -> Arc<ServeState> {
    let mut state = crate::test_support::state(dir);
    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE user SET password_hash = ?1 WHERE id = 1",
            [credential::LOCKED],
        )
        .expect("locks the fixture account");
    }
    state.auth.allow_web_setup = allow_web_setup;
    Arc::new(state)
}

fn claim_request(name: &str, password: &str) -> Request<Body> {
    Request::post("/api/claim")
        .header("content-type", "application/json")
        .header("host", "test")
        .header("origin", "http://test")
        .body(Body::from(format!(
            r#"{{"name":"{name}","password":"{password}"}}"#
        )))
        .unwrap()
}

/// §5: the claim route exists only behind the flag, and **closes the instant an
/// admin exists** rather than when the flag is turned off — which nobody will
/// do.
#[tokio::test]
async fn the_claim_route_closes_the_moment_an_admin_exists() {
    // Flag off: 404, and indistinguishable from a server built without it.
    let tmp = crate::test_support::Fixture::new("claim-off");
    let off = unclaimed(&tmp, false);
    let response = build_router(off)
        .oneshot(claim_request("davey", "a password"))
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    // Flag on, no admin: claimed, and signed in by the same response.
    let tmp2 = crate::test_support::Fixture::new("claim-on");
    let on = unclaimed(&tmp2, true);
    let claimed = build_router(on.clone())
        .oneshot(claim_request("davey", "a password"))
        .await
        .expect("answers");
    assert_eq!(claimed.status(), StatusCode::NO_CONTENT);
    assert!(
        claimed.headers().get("set-cookie").is_some(),
        "a person who has just set the only password on the server should not \
         then be asked for it"
    );

    // Flag still on, admin now exists: shut, with the flag untouched.
    let again = build_router(on)
        .oneshot(claim_request("someone-else", "another"))
        .await
        .expect("answers");
    assert_eq!(
        again.status(),
        StatusCode::NOT_FOUND,
        "the claim route stayed open after the server was claimed"
    );
}

/// §5's constraint again, through the web path this time: claiming promotes the
/// seeded row rather than inserting beside it, so everything recorded before the
/// server had a login still belongs to the account that now exists.
#[tokio::test]
async fn claiming_from_the_browser_promotes_the_same_row_the_cli_would() {
    let tmp = crate::test_support::Fixture::new("claim-promotes");
    let state = unclaimed(&tmp, true);
    {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO work (content_key, slug, title, reading, hub)
             VALUES ('k', 's', 'T', 'rtl', 'raw')",
            [],
        )
        .expect("a work");
        let work_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 12)",
            [work_id],
        )
        .expect("a position from before there was a login");
    }

    let response = build_router(state.clone())
        .oneshot(claim_request("davey", "a password"))
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::NO_CONTENT);

    let conn = state.library.conn();
    let accounts: i64 = conn
        .query_row("SELECT COUNT(*) FROM user", [], |row| row.get(0))
        .expect("counts");
    assert_eq!(accounts, 1, "claiming inserted a second account");
    let (id, name): (i64, String) = conn
        .query_row("SELECT id, name FROM user", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("reads");
    assert_eq!(id, 1);
    assert_eq!(name, "davey");
    let slot: i64 = conn
        .query_row("SELECT slot FROM progress WHERE user_id = 1", [], |row| {
            row.get(0)
        })
        .expect("the position survived");
    assert_eq!(slot, 12);
}

/// The claim route takes the origin check too. It is the one request that can
/// create an administrator, so a cross-site page reaching it would be worse than
/// login CSRF rather than the same.
#[tokio::test]
async fn a_cross_site_page_cannot_claim_the_server() {
    let tmp = crate::test_support::Fixture::new("claim-csrf");
    let state = unclaimed(&tmp, true);
    let response = build_router(state)
        .oneshot(
            Request::post("/api/claim")
                .header("content-type", "application/json")
                .header("host", "test")
                .header("origin", "http://evil.test")
                .body(Body::from(r#"{"name":"attacker","password":"theirs"}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::FORBIDDEN);
}

/// The 401 is the one answer that cannot be true here: the password was right
/// and the session write lost to a busy writer, so telling the client "that
/// name and password did not match" leaves a reader retyping a correct password
/// forever.
///
/// Dropping the `session` table gives the same class of error without racing
/// anything: `serve` and `library import` share one file, so a write can lose
/// to a busy writer.
#[tokio::test]
async fn a_login_that_cannot_be_recorded_is_not_answered_as_a_wrong_password() {
    let tmp = crate::test_support::Fixture::new("login-unrecordable");
    let state = Arc::new(crate::test_support::state(&tmp));
    {
        let conn = state.library.conn();
        // The password is right; only the session write will fail.
        conn.execute("DROP TABLE session", []).expect("drops");
    }

    let response = build_router(state)
        .oneshot(
            Request::post("/api/session")
                .header("content-type", "application/json")
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::from(format!(
                    r#"{{"name":"{}","password":"{}"}}"#,
                    crate::test_support::FIXTURE_NAME,
                    crate::test_support::FIXTURE_PASSWORD
                )))
                .unwrap(),
        )
        .await
        .expect("answers");

    assert_eq!(
        response.status(),
        StatusCode::INTERNAL_SERVER_ERROR,
        "a correct password whose session could not be written must not come \
         back as `that name and password did not match` — the reader would \
         retype a password that was right the first time, forever"
    );
}

/// Refuses every write of a failure under `key`, and leaves the table and every
/// other key as they are, so the lockout is still read.
fn refuse_to_record(state: &ServeState, key: &str) {
    state
        .library
        .conn()
        .execute_batch(&format!(
            "CREATE TRIGGER a_record_fault BEFORE INSERT ON login_attempt
             WHEN NEW.key = '{key}'
             BEGIN SELECT RAISE(ABORT, 'a planted store fault'); END;"
        ))
        .expect("plants the fault");
}

/// Asserts that a wrong password is answered as a lockout where one of its two
/// failures cannot be recorded, and that the other is recorded all the same.
///
/// Four cases, each on a server of its own: the fixture account and a name
/// nobody holds, which are verified and recorded apart, each with its pair's
/// key refused and then its address's. The working memory says a verify ran,
/// so it was not a lockout read that answered.
async fn assert_an_unrecorded_failure_is_a_lockout(tag: &str, wrong: fn(&str) -> Request<Body>) {
    let address = account::address_key(NO_PEER);
    for name in [crate::test_support::FIXTURE_NAME, "nobody-at-all"] {
        let pair = account::attempt_key(NO_PEER, name);
        for (which, refused, recorded) in [("pair", &pair, &address), ("address", &address, &pair)]
        {
            let tmp = crate::test_support::Fixture::new(tag);
            let state = Arc::new(crate::test_support::state(&tmp));
            refuse_to_record(&state, refused);

            let told = answer_to(&state, wrong(name)).await.status();

            assert_eq!(
                told,
                StatusCode::TOO_MANY_REQUESTS,
                "{name}, the {which}'s failure refused: a wrong password the limiter could \
                 not count must stop rather than continue, as unrecorded failures are \
                 unlimited ones"
            );
            assert_verified_in_one_memory(&state);
            assert_eq!(
                (count_under(&state, refused), count_under(&state, recorded)),
                (0, 1),
                "{name}, the {which}'s failure refused: (its count, the other key's count)"
            );
        }
    }
}

/// **A failure to record the failure** answers 429 rather than 401, because an
/// unrecordable failure is an unbounded one and the safe reading of "the
/// limiter is not working" is to stop.
#[tokio::test]
async fn a_failure_the_limiter_cannot_record_is_answered_as_a_lockout() {
    assert_an_unrecorded_failure_is_a_lockout("login-unrecordable-failure", wrong_login).await;
}

/// And the same on the `Authorization: Basic` path, which records its failures
/// in `verify_basic` rather than in `login`.
#[tokio::test]
async fn a_basic_failure_the_limiter_cannot_record_is_answered_as_a_lockout() {
    assert_an_unrecorded_failure_is_a_lockout("basic-unrecordable", wrong_basic).await;
}

/// The same on the password change, which counts under one key of its own and
/// answers a wrong guess it could count 403.
#[tokio::test]
async fn a_password_change_failure_the_limiter_cannot_record_is_answered_as_a_lockout() {
    let tmp = crate::test_support::Fixture::new("change-unrecordable");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);
    refuse_to_record(&state, &change_key());

    let told = answer_to(&state, wrong_change(&cookie)).await.status();

    assert_eq!(
        told,
        StatusCode::TOO_MANY_REQUESTS,
        "a wrong current password the limiter could not count was answered as an \
         ordinary one"
    );
    assert_verified_in_one_memory(&state);
    assert_eq!(count_under(&state, &change_key()), 0);
}

/// **`admin_exists` and `unclaimed` disagree about what "claimed" means, and
/// the claim route must not ask the wrong one.**
///
/// `taiyaku library user add alice` is a real way to create the first account —
/// it inserts with role `user` — and it leaves the seeded row locked. So
/// `admin_exists` answers false (the only account with a password is not an
/// admin) while `unclaimed` still finds row 1. A claim route gated on
/// `admin_exists` would let a stranger reaching `POST /api/claim` take that
/// row: administrator, plus every note and reading position recorded before the
/// library had a login, because §5 makes promotion update row 1 rather than
/// insert beside it.
#[tokio::test]
async fn a_library_someone_has_already_set_up_cannot_be_claimed_by_a_stranger() {
    let tmp = crate::test_support::Fixture::new("claim-after-add");
    let state = unclaimed(&tmp, true);
    {
        let conn = state.library.conn();
        account::add(&conn, "alice", "alice's password", "user").expect("the owner sets up");
    }

    let response = build_router(state.clone())
        .oneshot(claim_request("attacker", "theirs"))
        .await
        .expect("answers");
    assert_eq!(
        response.status(),
        StatusCode::NOT_FOUND,
        "a library holding an account somebody can log in as has been set up, \
         whatever that account's role, and a stranger must not be able to take \
         the seeded row out from under it"
    );

    let conn = state.library.conn();
    assert!(
        account::by_name(&conn, "attacker")
            .expect("reads")
            .is_none(),
        "the claim went through and created an administrator"
    );
}

/// The fixture state, plus a second account, and a **cookie** for each.
///
/// Cookies rather than Basic headers since the account-management routes refuse
/// a device credential: an API key is what an OPDS client presents for pages,
/// and one typed into a third-party reader must not also mint keys or sign the
/// owner's browsers out. These tests are about ownership scoping, so they
/// authenticate the way the account screen does.
fn two_accounts(dir: &std::path::Path) -> (Arc<ServeState>, String, String, i64) {
    let state = crate::test_support::state(dir);
    let bob_id = {
        let conn = state.library.conn();
        let phc = credential::hash_password("bobs-password").expect("hashes");
        conn.execute(
            "INSERT INTO user (name, password_hash, role) VALUES ('bob', ?1, 'user')",
            [&phc],
        )
        .expect("adds bob");
        conn.last_insert_rowid()
    };
    let cookie_for = |user_id: i64| {
        let token = credential::mint_token();
        let conn = state.library.conn();
        account::open_session(&conn, user_id, &token, None, None).expect("opens");
        format!("{COOKIE_NAME}={token}")
    };
    let alice = cookie_for(1);
    let bob = cookie_for(bob_id);
    (Arc::new(state), alice, bob, bob_id)
}

async fn body_of(response: axum::http::Response<Body>) -> String {
    String::from_utf8(
        axum::body::to_bytes(response.into_body(), 1 << 20)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap()
}

/// A key is created once, listed without its secret, and revoked.
#[tokio::test]
async fn keys_are_created_listed_and_revoked() {
    let tmp = crate::test_support::Fixture::new("keys");
    let (state, alice, _bob, _) = two_accounts(&tmp);

    let created = build_router(state.clone())
        .oneshot(
            Request::post("/api/keys")
                .header("cookie", &alice)
                .header("host", "test")
                .header("origin", "http://test")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"name":"phone"}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(created.status(), StatusCode::OK);
    let secret = body_of(created).await;
    assert!(secret.contains("tyk_"), "{secret}");

    let listed = build_router(state.clone())
        .oneshot(
            Request::get("/api/keys")
                .header("cookie", &alice)
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    let text = body_of(listed).await;
    assert!(text.contains("phone"), "{text}");
    assert!(
        !text.contains("tyk_"),
        "the listing must never carry a secret — only its hash is stored, and \
         this is the route that would leak it if one were: {text}"
    );

    let id: i64 = {
        let conn = state.library.conn();
        // Scoped past the suite's own key, which `test_support::library`
        // inserts so that every authenticated request costs sha256 rather
        // than argon2.
        conn.query_row("SELECT id FROM api_key WHERE name = 'phone'", [], |row| {
            row.get(0)
        })
        .expect("reads")
    };
    let revoked = build_router(state.clone())
        .oneshot(
            Request::delete(format!("/api/keys/{id}"))
                .header("cookie", &alice)
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(revoked.status(), StatusCode::NO_CONTENT);

    let gone: i64 = {
        let conn = state.library.conn();
        conn.query_row(
            "SELECT COUNT(*) FROM api_key WHERE name = 'phone'",
            [],
            |row| row.get(0),
        )
        .expect("counts")
    };
    assert_eq!(gone, 0);
}

/// **One account cannot revoke another's key.** A route that took an id and
/// revoked it whoever owned it would take anybody's.
#[tokio::test]
async fn a_key_id_from_another_account_is_not_revocable() {
    let tmp = crate::test_support::Fixture::new("keys-scoped");
    let (state, alice, bob, bob_id) = two_accounts(&tmp);
    let bobs_key = {
        let conn = state.library.conn();
        taiyaku_library::account::create_key(&conn, bob_id, "bobs-phone").expect("creates")
    };
    let id: i64 = {
        let conn = state.library.conn();
        conn.query_row(
            "SELECT id FROM api_key WHERE name = 'bobs-phone'",
            [],
            |row| row.get(0),
        )
        .expect("reads")
    };

    let refused = build_router(state.clone())
        .oneshot(
            Request::delete(format!("/api/keys/{id}"))
                .header("cookie", &alice)
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(refused.status(), StatusCode::NOT_FOUND);
    assert!(
        {
            let conn = state.library.conn();
            taiyaku_library::account::by_api_key(&conn, &bobs_key)
                .expect("reads")
                .is_some()
        },
        "alice revoked bob's key"
    );

    // And bob's own listing shows it, so the 404 above is about ownership
    // rather than about the key not existing.
    let listed = build_router(state)
        .oneshot(
            Request::get("/api/keys")
                .header("cookie", &bob)
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert!(body_of(listed).await.contains("bobs-phone"));
}

/// A key needs a name, because an account screen listing three keys called
/// nothing is unusable for deciding which to revoke.
#[tokio::test]
async fn a_key_without_a_name_is_refused() {
    let tmp = crate::test_support::Fixture::new("keys-unnamed");
    let (state, alice, _, _) = two_accounts(&tmp);
    let refused = build_router(state)
        .oneshot(
            Request::post("/api/keys")
                .header("cookie", &alice)
                .header("host", "test")
                .header("origin", "http://test")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"name":"   "}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(refused.status(), StatusCode::BAD_REQUEST);
}

/// Sessions list with the current one marked, and another can be revoked.
#[tokio::test]
async fn sessions_are_listed_with_this_one_marked_and_others_revocable() {
    let tmp = crate::test_support::Fixture::new("sessions-list");
    let state = crate::test_support::state(&tmp);
    let mine = credential::mint_token();
    let theirs = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &mine, Some("Firefox"), None).expect("opens");
        account::open_session(&conn, 1, &theirs, Some("Safari"), None).expect("opens");
    }
    let state = Arc::new(state);
    let cookie = format!("{COOKIE_NAME}={mine}");

    let listed = build_router(state.clone())
        .oneshot(
            Request::get("/api/sessions")
                .header("cookie", &cookie)
                .header("host", "test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    let text = body_of(listed).await;
    assert!(text.contains("Firefox"), "{text}");
    assert!(text.contains("Safari"), "{text}");
    assert!(text.contains("\"current\":true"), "{text}");
    assert!(
        !text.contains(&mine),
        "the raw token must not come back out of the listing: {text}"
    );

    let other_id = credential::token_sha256(&theirs);
    let revoked = build_router(state.clone())
        .oneshot(
            Request::delete(format!("/api/sessions/{other_id}"))
                .header("cookie", &cookie)
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(revoked.status(), StatusCode::NO_CONTENT);

    let conn = state.library.conn();
    assert!(
        account::session_owner(&conn, &theirs)
            .expect("reads")
            .is_none()
    );
    assert!(
        account::session_owner(&conn, &mine)
            .expect("reads")
            .is_some()
    );
}

#[tokio::test]
async fn document_revocation_references_resolve_only_for_the_owner() {
    use sha2::{Digest, Sha256};

    let tmp = crate::test_support::Fixture::new("document-revoke");
    let (state, alice, bob, _) = two_accounts(&tmp);
    let other = credential::mint_token();
    let legacy = credential::mint_token();
    let expired = credential::mint_token();
    {
        let conn = state.library.conn();
        for token in [&other, &legacy, &expired] {
            account::open_session(&conn, 1, token, None, None).unwrap();
        }
        conn.execute(
            "UPDATE session SET expires = datetime('now', '-1 day') WHERE token_sha256 = ?1",
            [credential::token_sha256(&expired)],
        )
        .unwrap();
    }
    let reference = |token: &str| {
        let id = credential::token_sha256(token);
        let digest = Sha256::digest([b"taiyaku:document-session-id:v1\0", id.as_bytes()].concat());
        let hex: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
        format!("document-{hex}")
    };
    let router = build_router(state.clone());
    let listed = router
        .clone()
        .oneshot(
            Request::get("/api/sessions")
                .header("cookie", &alice)
                .header("host", "test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let rows: serde_json::Value = serde_json::from_str(&body_of(listed).await).unwrap();
    let stored = credential::token_sha256(&other);
    assert!(
        rows.as_array()
            .unwrap()
            .iter()
            .any(|row| row["id"] == stored)
    );
    let revoke = |id: &str, cookie: Option<&str>| {
        let mut req = Request::delete(format!("/api/sessions/{id}"))
            .header("host", "test")
            .header("origin", "http://test");
        req = match cookie {
            Some(cookie) => req.header("cookie", cookie),
            None => req.header(
                "authorization",
                crate::test_support::fixture_authorization(),
            ),
        };
        router.clone().oneshot(req.body(Body::empty()).unwrap())
    };
    let other_ref = reference(&other);
    for (id, cookie, expected) in [
        (other_ref.clone(), Some(bob.as_str()), StatusCode::NOT_FOUND),
        (other_ref.clone(), None, StatusCode::FORBIDDEN),
        (
            "document-invalid".into(),
            Some(alice.as_str()),
            StatusCode::NOT_FOUND,
        ),
        (
            reference(&credential::mint_token()),
            Some(alice.as_str()),
            StatusCode::NOT_FOUND,
        ),
        (
            reference(&expired),
            Some(alice.as_str()),
            StatusCode::NOT_FOUND,
        ),
        (
            credential::token_sha256(&expired),
            Some(alice.as_str()),
            StatusCode::NO_CONTENT,
        ),
        (
            other_ref.clone(),
            Some(alice.as_str()),
            StatusCode::NO_CONTENT,
        ),
        (other_ref, Some(alice.as_str()), StatusCode::NOT_FOUND),
        (
            credential::token_sha256(&legacy),
            Some(alice.as_str()),
            StatusCode::NO_CONTENT,
        ),
    ] {
        assert_eq!(revoke(&id, cookie).await.unwrap().status(), expected);
    }
    let current = alice.split_once('=').unwrap().1;
    let response = revoke(&reference(current), Some(&alice)).await.unwrap();
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert!(!response.headers().contains_key(header::SET_COOKIE));
    assert!(
        account::session_owner(&state.library.conn(), current)
            .unwrap()
            .is_none()
    );
}

/// A session id from another account is not this one's to revoke.
#[tokio::test]
async fn a_session_id_from_another_account_is_not_revocable() {
    let tmp = crate::test_support::Fixture::new("sessions-scoped");
    let (state, alice, _bob, bob_id) = two_accounts(&tmp);
    let bobs = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, bob_id, &bobs, None, None).expect("opens");
    }

    let refused = build_router(state.clone())
        .oneshot(
            Request::delete(format!("/api/sessions/{}", credential::token_sha256(&bobs)))
                .header("cookie", &alice)
                .header("host", "test")
                .header("origin", "http://test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(refused.status(), StatusCode::NOT_FOUND);

    let conn = state.library.conn();
    assert!(
        account::session_owner(&conn, &bobs)
            .expect("reads")
            .is_some(),
        "alice ended bob's session"
    );
}

/// **A password change needs the current password even though the session
/// already proves who this is.** A session left open on a shared machine is
/// exactly the case: the cookie says "this browser was signed in", and only the
/// password says "the person here knows it".
#[tokio::test]
async fn changing_a_password_needs_the_current_one() {
    let tmp = crate::test_support::Fixture::new("password-change");
    let state = crate::test_support::state(&tmp);
    let mine = credential::mint_token();
    let elsewhere = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &mine, None, None).expect("opens");
        account::open_session(&conn, 1, &elsewhere, None, None).expect("opens");
    }
    let state = Arc::new(state);
    let cookie = format!("{COOKIE_NAME}={mine}");

    let change = |current: &'static str, next: &'static str| {
        let state = state.clone();
        let cookie = cookie.clone();
        async move {
            build_router(state)
                .oneshot(
                    Request::put("/api/password")
                        .header("cookie", cookie)
                        .header("host", "test")
                        .header("origin", "http://test")
                        .header("content-type", "application/json")
                        .body(Body::from(format!(
                            r#"{{"current":"{current}","next":"{next}"}}"#
                        )))
                        .unwrap(),
                )
                .await
                .expect("answers")
        }
    };

    assert_eq!(
        change("not the password", "whatever").await.status(),
        StatusCode::FORBIDDEN
    );
    let empty = change(crate::test_support::FIXTURE_PASSWORD, "").await;
    assert_eq!(empty.status(), StatusCode::BAD_REQUEST);
    let why = crate::test_support::body_string(empty).await;
    assert!(
        why.contains("presses Enter"),
        "an empty password is refused because anybody could sign in with it: {why}"
    );
    assert_eq!(
        change(crate::test_support::FIXTURE_PASSWORD, "a new one")
            .await
            .status(),
        StatusCode::NO_CONTENT
    );

    let conn = state.library.conn();
    let (_, phc) = account::by_name(&conn, crate::test_support::FIXTURE_NAME)
        .expect("reads")
        .expect("exists");
    assert!(credential::verify_password_in(
        &mut WorkingMemory::new(),
        "a new one",
        &phc
    ));
    // §4: the browser that made the change keeps its session; every other one
    // ends, so a compromised session cannot outlive the change meant to end it.
    assert!(
        account::session_owner(&conn, &mine)
            .expect("reads")
            .is_some()
    );
    assert!(
        account::session_owner(&conn, &elsewhere)
            .expect("reads")
            .is_none()
    );
}

/// The password change takes the origin check too — it is a state change on the
/// cookie path, which is what that rule is for.
#[tokio::test]
async fn a_cross_site_page_cannot_change_a_password() {
    let tmp = crate::test_support::Fixture::new("password-csrf");
    let state = crate::test_support::state(&tmp);
    let mine = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &mine, None, None).expect("opens");
    }
    let state = Arc::new(state);

    let refused = build_router(state)
        .oneshot(
            Request::put("/api/password")
                .header("cookie", format!("{COOKIE_NAME}={mine}"))
                .header("host", "test")
                .header("origin", "http://evil.test")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"current":"fixture","next":"theirs"}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    // The guard refuses the cookie for a cross-origin state change before the
    // handler is reached at all, which is the outer of the two checks — and
    // answers 403 rather than 401, so a reader whose proxy mangles `Host` is not
    // signed out by every write.
    assert_eq!(refused.status(), StatusCode::FORBIDDEN);
}

/// **An empty password is refused with 400, and the server stays claimable.**
#[tokio::test]
async fn a_server_cannot_be_claimed_with_an_empty_password() {
    let tmp = crate::test_support::Fixture::new("claim-empty");
    let state = unclaimed(&tmp, true);

    let refused = build_router(state.clone())
        .oneshot(claim_request("davey", ""))
        .await
        .expect("answers");
    assert_eq!(refused.status(), StatusCode::BAD_REQUEST);
    let body: serde_json::Value =
        serde_json::from_str(&crate::test_support::body_string(refused).await).expect("JSON");
    let why = body["error"].as_str().expect("an error in words");
    assert!(
        why.contains("presses Enter") && why.contains("administrator"),
        "an empty password is refused because anybody could then sign in as the administrator: {why}"
    );

    // And the server is still claimable, which is the half that makes this a
    // refusal rather than a different way to lose it.
    let conn = state.library.conn();
    assert!(
        !account::admin_exists(&conn).expect("reads"),
        "a refused claim must leave the server unclaimed"
    );
}

/// No page address holds `.` or `..`, so the claim refuses either name as the
/// caller's mistake, in the sentence the pages draw, and not as the 404 a
/// claimed server answers.
#[tokio::test]
async fn a_server_cannot_be_claimed_under_a_dot_name() {
    let tmp = crate::test_support::Fixture::new("claim-dot-name");
    let state = unclaimed(&tmp, true);

    for name in [".", ".."] {
        let refused = build_router(state.clone())
            .oneshot(claim_request(name, "a password"))
            .await
            .expect("answers");
        assert_eq!(refused.status(), StatusCode::BAD_REQUEST, "{name:?}");
        let body: serde_json::Value =
            serde_json::from_str(&crate::test_support::body_string(refused).await).expect("JSON");
        assert_eq!(
            body,
            serde_json::json!({ "error": "An address cannot hold “.” or “..” as a name." }),
            "{name:?}"
        );
    }
    let conn = state.library.conn();
    assert!(
        !account::is_claimed(&conn).expect("reads"),
        "a refused claim must leave the server unclaimed"
    );
}

/// An empty name has no page address either, so the claim refuses it as the
/// caller's mistake, as it does `.` and `..`.
#[tokio::test]
async fn a_server_cannot_be_claimed_under_an_empty_name() {
    let tmp = crate::test_support::Fixture::new("claim-empty-name");
    let state = unclaimed(&tmp, true);

    let refused = build_router(state.clone())
        .oneshot(claim_request("", "a password"))
        .await
        .expect("answers");
    assert_eq!(refused.status(), StatusCode::BAD_REQUEST);
    let body: serde_json::Value =
        serde_json::from_str(&crate::test_support::body_string(refused).await).expect("JSON");
    assert_eq!(
        body,
        serde_json::json!({ "error": "an account needs a name, since its page is at its name" })
    );
    let conn = state.library.conn();
    assert!(
        !account::is_claimed(&conn).expect("reads"),
        "a refused claim must leave the server unclaimed"
    );
}

/// A store fault while claiming is answered as a claimed server is: the
/// caller has not signed in, and the store's own words, which name its
/// accounts and its tables, are not for them.
#[tokio::test]
async fn a_store_fault_while_claiming_is_answered_as_shut_without_the_stores_words() {
    let tmp = crate::test_support::Fixture::new("claim-store-fault");
    let state = unclaimed(&tmp, true);
    state
        .library
        .conn()
        .execute_batch(
            "CREATE TRIGGER a_claim_fault BEFORE UPDATE ON user
             BEGIN SELECT RAISE(ABORT, 'a planted store fault'); END;",
        )
        .expect("plants the fault");

    let refused = build_router(state.clone())
        .oneshot(claim_request("davey", "a password"))
        .await
        .expect("answers");
    assert_eq!(refused.status(), StatusCode::NOT_FOUND);
    assert_eq!(
        crate::test_support::body_string(refused).await,
        crate::test_support::body_string(shut()).await,
        "the answer of a server that cannot be claimed, and nothing else"
    );
    let conn = state.library.conn();
    assert!(
        !account::is_claimed(&conn).expect("reads"),
        "the fault left the server unclaimed"
    );
}

/// **Using a session re-issues the cookie that carries it**, so the cookie's
/// `Max-Age` slides forward with the database row's `expires` rather than
/// ending thirty days after sign-in however often it was used. Three doc
/// comments promise the sliding behaviour (`004_auth.sql`, `SESSION_DAYS`, and
/// §9's cost argument for refusing a `--no-auth` bypass).
#[tokio::test]
async fn using_a_session_re_issues_the_cookie_that_carries_it() {
    let tmp = crate::test_support::Fixture::new("session-reissue");
    let state = crate::test_support::state(&tmp);
    let token = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &token, None, None).expect("opens");
        let hashed = credential::token_sha256(&token);
        conn.execute(
            "UPDATE session SET last_seen = datetime('now', '-16 minutes') WHERE token_sha256 = ?1",
            rusqlite::params![hashed],
        )
        .expect("backdates last_seen past throttle window");
    }
    let state = Arc::new(state);

    let response = build_router(state)
        .oneshot(
            Request::get("/api/works")
                .header("cookie", format!("{COOKIE_NAME}={token}"))
                .header("host", "test")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::OK);

    let set = response
        .headers()
        .get("set-cookie")
        .and_then(|value| value.to_str().ok())
        .expect("a request that slid the row forward must slide the cookie too");
    assert!(
        set.contains(&token),
        "the re-issued cookie is a different session"
    );
    assert!(set.contains("Max-Age=2592000"), "{set}");
    assert!(set.contains("HttpOnly"), "{set}");
}

/// A request that did not authenticate by cookie does not get one — an OPDS
/// client presenting an API key has no session to extend, and handing it a
/// `Set-Cookie` on every page of a volume would be noise at best.
#[tokio::test]
async fn a_header_authenticated_request_is_given_no_cookie() {
    let tmp = crate::test_support::Fixture::new("session-no-reissue");
    let state = Arc::new(crate::test_support::state(&tmp));
    let response = build_router(state)
        .oneshot(
            Request::get("/api/works")
                .header(
                    "authorization",
                    crate::test_support::fixture_authorization(),
                )
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::OK);
    assert!(response.headers().get("set-cookie").is_none());
}

/// **A request with no `Host` must not fail a *safe* method's cookie auth.**
///
/// `origin_is_acceptable` returns true unconditionally for anything but a
/// state-changing method, so a GET never needs a host. hyper puts the authority
/// in the URI for HTTP/2 and synthesises no `Host`, so behind an h2c upstream
/// a request arrives with none.
#[test]
fn a_safe_method_does_not_need_a_host_at_all() {
    assert!(origin_is_acceptable(&Method::GET, None, None));
    assert!(origin_is_acceptable(&Method::HEAD, None, None));
    // A state change still does, because there is nothing to compare against
    // and guessing resolves the ambiguity in the attacker's favour.
    assert!(!origin_is_acceptable(
        &Method::PUT,
        Some("http://example"),
        None
    ));
}

/// **The authority to compare against is the forwarded one, when a trusted
/// proxy said so.**
///
/// nginx's documented default is `proxy_set_header Host $proxy_host`, so without
/// an explicit override the server would compare `Origin:
/// https://taiyaku.example` against `Host: 127.0.0.1:8080` and refuse — every
/// login 403 and every cookie-authenticated write failing, in exactly the
/// reverse-proxy deployment §6 says this is for. `X-Forwarded-For` is honoured
/// only from a configured `--trusted-proxy`, and so is this.
#[test]
fn a_forwarded_host_is_honoured_only_from_a_trusted_peer() {
    let mut headers = axum::http::HeaderMap::new();
    headers.insert("host", "127.0.0.1:8080".parse().unwrap());
    headers.insert("x-forwarded-host", "taiyaku.example".parse().unwrap());

    let mut extensions = axum::http::Extensions::new();
    extensions.insert(axum::extract::ConnectInfo(std::net::SocketAddr::from((
        [10, 0, 0, 1],
        1234,
    ))));

    let trusting = AuthConfig {
        secure_cookies: false,
        allow_web_setup: false,
        demo: false,
        demo_visitors: VisitorCap::default(),
        demo_privacy_url: None,
        trusted_proxies: vec!["10.0.0.0/8".parse().expect("cidr")],
        verifies: VerifyLimit::default(),
    };
    assert_eq!(
        effective_host(&trusting, &extensions, &headers).as_deref(),
        Some("taiyaku.example"),
        "a trusted proxy's X-Forwarded-Host was ignored, so every login 403s"
    );

    // And an untrusted peer cannot rename the server it is talking to — which
    // would let a page on any origin satisfy the check by claiming to be it.
    let bare = AuthConfig::default();
    assert_eq!(
        effective_host(&bare, &extensions, &headers).as_deref(),
        Some("127.0.0.1:8080")
    );
}

/// **A device credential cannot manage the account it belongs to.**
///
/// §2 justifies an API key's deliberately fast hash by its role as the thing an
/// OPDS client presents for every page of a volume. A key typed into a
/// third-party reader would otherwise also mint further keys — so revoking the
/// device would not lock anyone out — list the owner's browsers with their
/// user-agents and addresses, sign every one of them out, and change
/// the password.
#[tokio::test]
async fn an_api_key_cannot_mint_keys_or_end_sessions() {
    use base64::Engine as _;

    let tmp = crate::test_support::Fixture::new("key-cannot-manage");
    let state = crate::test_support::state(&tmp);
    let secret = credential::mint_api_key();
    {
        let conn = state.library.conn();
        conn.execute(
            "INSERT INTO api_key (user_id, name, secret_sha256) VALUES (1, 'phone', ?1)",
            [credential::token_sha256(&secret)],
        )
        .expect("inserts");
    }
    let state = Arc::new(state);
    let key_header = format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode(format!("local:{secret}").as_bytes())
    );

    for (method, path, body) in [
        ("POST", "/api/keys", r#"{"name":"another"}"#),
        ("GET", "/api/keys", ""),
        ("GET", "/api/sessions", ""),
        (
            "PUT",
            "/api/password",
            r#"{"current":"fixture","next":"theirs"}"#,
        ),
    ] {
        let request = Request::builder()
            .method(method)
            .uri(path)
            .header("authorization", &key_header)
            .header("host", "test")
            .header("origin", "http://test")
            .header("content-type", "application/json")
            .body(Body::from(body))
            .unwrap();
        let response = build_router(state.clone())
            .oneshot(request)
            .await
            .expect("answers");
        assert_eq!(
            response.status(),
            StatusCode::FORBIDDEN,
            "{method} {path} was served to an API key"
        );
    }

    // And the key still reads pages.
    let reading = build_router(state)
        .oneshot(
            Request::get("/opds/v1.2/catalog")
                .header("authorization", &key_header)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(reading.status(), StatusCode::OK);
}

/// A password change over `Authorization: Basic` is not refused for having no
/// `Origin`. The guard already runs the origin check on the cookie path, and a
/// header credential is not CSRF-able.
#[tokio::test]
async fn a_password_change_over_basic_needs_no_origin() {
    let tmp = crate::test_support::Fixture::new("password-basic");
    let state = Arc::new(crate::test_support::state(&tmp));

    let response = build_router(state)
        .oneshot(
            Request::put("/api/password")
                .header(
                    "authorization",
                    crate::test_support::fixture_authorization(),
                )
                .header("content-type", "application/json")
                .body(Body::from(format!(
                    r#"{{"current":"{}","next":"a new one"}}"#,
                    crate::test_support::FIXTURE_PASSWORD
                )))
                .unwrap(),
        )
        .await
        .expect("answers");
    // Refused as a device credential (403 with the key message), not as a
    // cross-site request — the distinction this test exists to pin is that the
    // *origin* is not the reason.
    let body = String::from_utf8(
        axum::body::to_bytes(response.into_body(), 1 << 16)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap();
    assert!(
        !body.contains("Origin"),
        "a header credential was refused for having no Origin: {body}"
    );
}

/// **A password over Basic may manage the account; only a key may not.**
///
/// Refusing a correct password with a message asserting an API key had been
/// used would be a false statement about which credential was presented, and a
/// refusal of the strongest one the account has. It would leave no non-browser
/// path to mint a first key or change a password at all.
#[tokio::test]
async fn a_password_over_basic_can_manage_the_account() {
    use base64::Engine as _;

    let tmp = crate::test_support::Fixture::new("password-manages");
    let state = Arc::new(crate::test_support::state(&tmp));
    let password_header = format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode(
            format!(
                "{}:{}",
                crate::test_support::FIXTURE_NAME,
                crate::test_support::FIXTURE_PASSWORD
            )
            .as_bytes()
        )
    );

    let listed = build_router(state.clone())
        .oneshot(
            Request::get("/api/keys")
                .header("authorization", &password_header)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(
        listed.status(),
        StatusCode::OK,
        "a correct password was refused from the account routes"
    );

    let created = build_router(state.clone())
        .oneshot(
            Request::post("/api/keys")
                .header("authorization", &password_header)
                .header("content-type", "application/json")
                .body(Body::from(r#"{"name":"a first key"}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(
        created.status(),
        StatusCode::OK,
        "there was no non-browser path to mint a first key"
    );

    // And the key that password just minted still cannot do the same.
    let secret = {
        let body = axum::body::to_bytes(created.into_body(), 1 << 16)
            .await
            .unwrap();
        let text = String::from_utf8(body.to_vec()).unwrap();
        text.split('"')
            .find(|part| part.starts_with("tyk_"))
            .expect("a secret")
            .to_string()
    };
    let key_header = format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD
            .encode(format!("{}:{secret}", crate::test_support::FIXTURE_NAME).as_bytes())
    );
    let refused = build_router(state)
        .oneshot(
            Request::get("/api/keys")
                .header("authorization", &key_header)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(refused.status(), StatusCode::FORBIDDEN);
}

/// **A misconfigured proxy must not sign a reader out on every write.**
///
/// `origin_is_acceptable` waves safe methods through, so the library loads
/// normally and the reader is signed in. A 401 on the first debounced note or
/// position write would be routed by `api.ts` as "signed out", discarding
/// unsaved note text although the cookie is valid.
#[tokio::test]
async fn a_valid_session_is_not_signed_out_by_an_origin_mismatch() {
    let tmp = crate::test_support::Fixture::new("origin-not-signout");
    let state = crate::test_support::state(&tmp);
    let token = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &token, None, None).expect("opens");
    }
    let state = Arc::new(state);
    let cookie = format!("{COOKIE_NAME}={token}");

    // The read succeeds, which is what makes the write's answer matter: the
    // reader is signed in and looking at their library.
    let read = build_router(state.clone())
        .oneshot(
            Request::get("/api/works")
                .header("cookie", &cookie)
                .header("host", "127.0.0.1:8080")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(read.status(), StatusCode::OK);

    // nginx's default rewrites `Host` to the upstream while `Origin` stays what
    // the browser asked for.
    let write = build_router(state)
        .oneshot(
            Request::put("/api/works/t/progress")
                .header("cookie", &cookie)
                .header("host", "127.0.0.1:8080")
                .header("origin", "https://taiyaku.example")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"edition":"raw","slot":1}"#))
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(
        write.status(),
        StatusCode::FORBIDDEN,
        "a 401 here is routed as `signed out` and discards the reader's unsaved work"
    );
    let body = String::from_utf8(
        axum::body::to_bytes(write.into_body(), 1 << 16)
            .await
            .unwrap()
            .to_vec(),
    )
    .unwrap();
    assert!(
        body.contains("--trusted-proxy") && body.contains("Host"),
        "the refusal must name what the operator has to change: {body}"
    );
}

/// **§7 applies to the password change too**: without a counter, the one
/// secret standing between a borrowed session and permanent account takeover
/// would take unlimited guesses — from the very session left open on a shared
/// machine that this route's own doc says the current-password requirement
/// exists for. It would be an authenticated denial of service as well, since
/// each guess costs an argon2 verify.
#[tokio::test]
async fn guessing_the_current_password_is_rate_limited() {
    let tmp = crate::test_support::Fixture::new("change-lockout");
    let state = crate::test_support::state(&tmp);
    let token = credential::mint_token();
    {
        let conn = state.library.conn();
        account::open_session(&conn, 1, &token, None, None).expect("opens");
    }
    let state = Arc::new(state);
    let cookie = format!("{COOKIE_NAME}={token}");

    let attempt = |current: &'static str| {
        let state = state.clone();
        let cookie = cookie.clone();
        async move {
            build_router(state)
                .oneshot(
                    Request::put("/api/password")
                        .header("cookie", cookie)
                        .header("host", "test")
                        .header("origin", "http://test")
                        .header("content-type", "application/json")
                        .body(Body::from(format!(
                            r#"{{"current":"{current}","next":"a new one"}}"#
                        )))
                        .unwrap(),
                )
                .await
                .expect("answers")
                .status()
        }
    };

    for _ in 0..taiyaku_library::account::LOCKOUT_AFTER {
        assert_eq!(attempt("wrong").await, StatusCode::FORBIDDEN);
    }
    assert_eq!(
        attempt("wrong").await,
        StatusCode::TOO_MANY_REQUESTS,
        "the current password was guessable without limit"
    );
    assert_eq!(
        attempt(crate::test_support::FIXTURE_PASSWORD).await,
        StatusCode::TOO_MANY_REQUESTS,
        "a locked-out caller must not be let through by finally guessing right"
    );
}

/// The address every `oneshot` request is held against: `auth::client_of`'s
/// stated placeholder for a request that carries no peer.
const NO_PEER: &str = "0.0.0.0";

/// How long a test waits for something a correct server does not let happen.
///
/// **No correct run needs it to be any particular length**: what a test reads
/// after the wait is the same on a machine of any speed. A test that has sent
/// requests does not wait this long for them to reach the wait for a permit:
/// it reads [`VerifyLimit::waiting`] until they have.
///
/// **The probe in [`told_and_free_at_each_commit`] is given this long to take
/// a permit**, at each commit. At a commit the request makes while it holds
/// its permit, a correct run sits out all of it: the permit the probe is
/// waiting for is the request's own. A wrong implementation has given that
/// permit back by then, and is found at once.
const SETTLE: std::time::Duration = std::time::Duration::from_millis(300);

/// How long any of these tests waits for its answers before it fails.
const LIMIT: std::time::Duration = std::time::Duration::from_secs(20);

/// How many requests a burst sends.
const BURST: usize = 12;

// More than there are permits, or no implementation could exceed the bound
// the burst tests assert.
const _: () = assert!(BURST > MAX_CONCURRENT_VERIFIES);

/// Puts `key`'s failures at `count`, inside the current window.
fn wind(state: &ServeState, key: &str, count: i64) {
    let conn = state.library.conn();
    account::note_failure(&conn, key).expect("records a failure to wind from");
    conn.execute(
        "UPDATE login_attempt SET count = ?2 WHERE key = ?1",
        rusqlite::params![key, count],
    )
    .expect("winds the counter");
}

/// Sends every request at once, each on a task of its own.
fn send_all(
    state: &Arc<ServeState>,
    requests: Vec<Request<Body>>,
) -> Vec<tokio::task::JoinHandle<StatusCode>> {
    requests
        .into_iter()
        .map(|request| {
            let router = build_router(state.clone());
            tokio::spawn(async move { router.oneshot(request).await.expect("answers").status() })
        })
        .collect()
}

/// What each of `sent` was answered, in the order they were sent, or `None`
/// if they had not all answered within [`LIMIT`].
async fn answers(sent: Vec<tokio::task::JoinHandle<StatusCode>>) -> Option<Vec<StatusCode>> {
    tokio::time::timeout(LIMIT, async {
        let mut statuses = Vec::with_capacity(sent.len());
        for handle in sent {
            statuses.push(handle.await.expect("the request did not panic"));
        }
        statuses
    })
    .await
    .ok()
}

/// Whether `count` requests were waiting for a permit at once within
/// [`LIMIT`]. The count is read every few milliseconds, so no test has to
/// guess how long a request takes to reach the wait.
async fn waiting_reaches(state: &ServeState, count: usize) -> bool {
    tokio::time::timeout(LIMIT, async {
        while state.auth.verifies.waiting() < count {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    })
    .await
    .is_ok()
}

/// Sends `request` while this test holds every permit, raises `key` to
/// `ceiling` while the request waits, frees the permits, and answers what the
/// request was told.
///
/// `key` is under its ceiling when the request arrives, so the request passes
/// the read it makes before it waits. The read it makes once it holds a
/// permit comes after the raise, and refuses it as locked out. A request
/// that does not ask again, or never waited, is verified instead.
async fn told_after_waiting(
    state: &Arc<ServeState>,
    request: Request<Body>,
    key: &str,
    ceiling: i64,
) -> StatusCode {
    let held = state.auth.verifies.hold_all();
    let sent = send_all(state, vec![request]);
    let waited = waiting_reaches(state, 1).await;
    wind(state, key, ceiling);
    drop(held);
    assert!(waited, "the request did not wait for a permit");
    answers(sent)
        .await
        .expect("the request answers once the permits are free")[0]
}

/// Sends `request` while this test holds every permit, and answers what it
/// was told while they were still held, or `None` if it waited for one.
async fn told_while_every_permit_is_held(
    state: &Arc<ServeState>,
    request: Request<Body>,
) -> Option<StatusCode> {
    let held = state.auth.verifies.hold_all();
    let sent = send_all(state, vec![request]);
    let answered = answers(sent).await;
    // Before the caller asserts, so a request this has shown to be waiting is
    // let go and the runtime can shut down.
    drop(held);
    answered.map(|statuses| statuses[0])
}

/// Sends `requests` while this test holds every permit, so that none of them
/// is verified before the permits are freed. Once every one of them waits
/// for a permit, frees the permits and answers what each was told.
async fn burst(state: &Arc<ServeState>, requests: Vec<Request<Body>>) -> Vec<StatusCode> {
    let count = requests.len();
    let held = state.auth.verifies.hold_all();
    let sent = send_all(state, requests);
    let waited = waiting_reaches(state, count).await;
    drop(held);
    assert!(
        waited,
        "{} of {count} requests waited for a permit",
        state.auth.verifies.waiting()
    );
    answers(sent)
        .await
        .expect("every request answers once the permits are free")
}

/// What a burst may come to against a counter that stood one failure under
/// its ceiling.
///
/// Of the reads made under a permit, the ones that come before the first
/// failure lands are verified and answered `refused`, and every later one is
/// locked out. A permit is held from that read until the failure is recorded, so
/// the first group all hold permits at one moment: it is at most
/// `MAX_CONCURRENT_VERIFIES`, whatever the scheduling.
fn assert_one_allowance(statuses: &[StatusCode], refused: StatusCode) {
    let verified = statuses.iter().filter(|status| **status == refused).count();
    let locked = statuses
        .iter()
        .filter(|status| **status == StatusCode::TOO_MANY_REQUESTS)
        .count();
    assert_eq!(
        verified + locked,
        statuses.len(),
        "an answer that is neither a refusal nor a lockout: {statuses:?}"
    );
    assert!(
        verified >= 1,
        "the last of the allowance was not spendable: {statuses:?}"
    );
    assert!(
        verified <= MAX_CONCURRENT_VERIFIES,
        "{verified} of {} requests were verified against a counter one failure under its \
         ceiling. Only a request holding one of the {MAX_CONCURRENT_VERIFIES} permits can \
         read that counter before the first failure lands: {statuses:?}",
        statuses.len()
    );
}

/// A login as `name` with `password`.
fn login_as(name: &str, password: &str) -> Request<Body> {
    Request::post("/api/session")
        .header("content-type", "application/json")
        .header("host", "test")
        .header("origin", "http://test")
        .body(Body::from(format!(
            r#"{{"name":"{name}","password":"{password}"}}"#
        )))
        .unwrap()
}

/// A login the server must refuse: a password nobody holds.
fn wrong_login(name: &str) -> Request<Body> {
    login_as(name, "not the password")
}

/// **O57: a login that waited for a permit reads the lockout again once it
/// has one.**
///
/// Requests that arrive together all read a count under the ceiling, so without
/// a permit every one of them would be verified. The permit closes that only if
/// the lockout is asked again behind it: this login passes the first read,
/// waits for a permit while its address is locked out, and must be told so.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_login_that_waited_for_a_permit_reads_the_lockout_again() {
    let tmp = crate::test_support::Fixture::new("verify-permit-login");
    let state = Arc::new(crate::test_support::state(&tmp));

    let told = told_after_waiting(
        &state,
        wrong_login("nobody-at-all"),
        &account::address_key(NO_PEER),
        account::ADDRESS_LOCKOUT_AFTER,
    )
    .await;

    assert_eq!(
        told,
        StatusCode::TOO_MANY_REQUESTS,
        "the address was locked out while this login waited for a permit, and it was \
         verified all the same: it did not ask again once it held one, or never waited"
    );
}

/// **A login already locked out is refused at once.** It does not wait for a
/// permit to be told so.
///
/// The second read alone would refuse it too, after a wait. That wait is a
/// place in the queue for a permit, taken by a caller the server has already
/// decided to refuse, and a flood from a locked-out address is exactly the
/// caller that would fill it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_locked_out_login_is_refused_while_every_permit_is_held() {
    let tmp = crate::test_support::Fixture::new("verify-permit-login-locked");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::address_key(NO_PEER),
        account::ADDRESS_LOCKOUT_AFTER,
    );

    let told = told_while_every_permit_is_held(&state, wrong_login("nobody-at-all")).await;

    assert_eq!(
        told,
        Some(StatusCode::TOO_MANY_REQUESTS),
        "a login from an address already locked out waited for a verify permit before \
         it was refused"
    );
}

/// The same for a login whose pair is locked out from an address that is not:
/// the read before the wait asks about both keys.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_login_whose_pair_is_locked_out_is_refused_while_every_permit_is_held() {
    let tmp = crate::test_support::Fixture::new("verify-permit-login-pair-locked");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::attempt_key(NO_PEER, crate::test_support::FIXTURE_NAME),
        account::LOCKOUT_AFTER,
    );

    let told =
        told_while_every_permit_is_held(&state, wrong_login(crate::test_support::FIXTURE_NAME))
            .await;

    assert_eq!(
        told,
        Some(StatusCode::TOO_MANY_REQUESTS),
        "a login from a pair already locked out waited for a verify permit before it \
         was refused"
    );
}

/// A burst of names nobody holds, against an address one failure under its
/// ceiling: the decoy verify, and the wide key that bounds it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_burst_of_invented_names_spends_one_allowance_at_the_login_route() {
    let tmp = crate::test_support::Fixture::new("verify-burst-names");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::address_key(NO_PEER),
        account::ADDRESS_LOCKOUT_AFTER - 1,
    );

    let requests = (0..BURST)
        .map(|n| wrong_login(&format!("nobody-{n}")))
        .collect();
    let statuses = burst(&state, requests).await;

    assert_one_allowance(&statuses, StatusCode::UNAUTHORIZED);
}

/// The same burst at one real account, one failure under the pair's ceiling:
/// the real verify.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_burst_at_one_name_spends_one_allowance_at_the_login_route() {
    let tmp = crate::test_support::Fixture::new("verify-burst-one-name");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::attempt_key(NO_PEER, crate::test_support::FIXTURE_NAME),
        account::LOCKOUT_AFTER - 1,
    );

    let requests = (0..BURST)
        .map(|_| wrong_login(crate::test_support::FIXTURE_NAME))
        .collect();
    let statuses = burst(&state, requests).await;

    assert_one_allowance(&statuses, StatusCode::UNAUTHORIZED);
}

/// A guarded request carrying `password` over `Authorization: Basic`.
fn basic_as(name: &str, password: &str) -> Request<Body> {
    use base64::Engine as _;
    let credentials =
        base64::engine::general_purpose::STANDARD.encode(format!("{name}:{password}").as_bytes());
    Request::get("/api/works")
        .header("host", "test")
        .header("authorization", format!("Basic {credentials}"))
        .body(Body::empty())
        .unwrap()
}

/// A guarded request carrying a wrong password over `Authorization: Basic`.
fn wrong_basic(name: &str) -> Request<Body> {
    basic_as(name, "not the password")
}

/// A password change behind `cookie` giving `current` as the current password.
fn change_with(cookie: &str, current: &str) -> Request<Body> {
    Request::put("/api/password")
        .header("cookie", cookie)
        .header("host", "test")
        .header("origin", "http://test")
        .header("content-type", "application/json")
        .body(Body::from(format!(
            r#"{{"current":"{current}","next":"a new one"}}"#
        )))
        .unwrap()
}

/// A password change behind `cookie` whose current password is wrong.
fn wrong_change(cookie: &str) -> Request<Body> {
    change_with(cookie, "not the password")
}

/// The key `change_password` counts account 1's wrong guesses under.
fn change_key() -> String {
    account::password_change_key(NO_PEER, 1)
}

/// `a_login_that_waited_for_a_permit_reads_the_lockout_again`, on the
/// `Authorization: Basic` path.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_basic_request_that_waited_for_a_permit_reads_the_lockout_again() {
    let tmp = crate::test_support::Fixture::new("verify-permit-basic");
    let state = Arc::new(crate::test_support::state(&tmp));

    let told = told_after_waiting(
        &state,
        wrong_basic(crate::test_support::FIXTURE_NAME),
        &account::attempt_key(NO_PEER, crate::test_support::FIXTURE_NAME),
        account::LOCKOUT_AFTER,
    )
    .await;

    assert_eq!(
        told,
        StatusCode::TOO_MANY_REQUESTS,
        "the pair was locked out while this request waited for a permit, and its \
         password was verified all the same"
    );
}

/// The same on the password change, whose wrong guess answers 403.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_password_change_that_waited_for_a_permit_reads_the_lockout_again() {
    let tmp = crate::test_support::Fixture::new("verify-permit-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    let told = told_after_waiting(
        &state,
        wrong_change(&cookie),
        &change_key(),
        account::LOCKOUT_AFTER,
    )
    .await;

    assert_eq!(
        told,
        StatusCode::TOO_MANY_REQUESTS,
        "the account's guesses were spent while this change waited for a permit, and \
         its current password was verified all the same"
    );
}

/// `a_locked_out_login_is_refused_while_every_permit_is_held`, on the
/// `Authorization: Basic` path. This is the path a flood most easily takes:
/// it is open on every guarded route.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_locked_out_basic_request_is_refused_while_every_permit_is_held() {
    let tmp = crate::test_support::Fixture::new("verify-permit-basic-locked");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::attempt_key(NO_PEER, crate::test_support::FIXTURE_NAME),
        account::LOCKOUT_AFTER,
    );

    let told =
        told_while_every_permit_is_held(&state, wrong_basic(crate::test_support::FIXTURE_NAME))
            .await;

    assert_eq!(
        told,
        Some(StatusCode::TOO_MANY_REQUESTS),
        "a Basic request from a pair already locked out waited for a verify permit \
         before it was refused"
    );
}

/// The same for a Basic request from an address that is locked out, under a
/// name that is not.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_basic_request_whose_address_is_locked_out_is_refused_while_every_permit_is_held() {
    let tmp = crate::test_support::Fixture::new("verify-permit-basic-address-locked");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::address_key(NO_PEER),
        account::ADDRESS_LOCKOUT_AFTER,
    );

    let told = told_while_every_permit_is_held(&state, wrong_basic("nobody-at-all")).await;

    assert_eq!(
        told,
        Some(StatusCode::TOO_MANY_REQUESTS),
        "a Basic request from an address already locked out waited for a verify permit \
         before it was refused"
    );
}

/// The same on the password change.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_locked_out_password_change_is_refused_while_every_permit_is_held() {
    let tmp = crate::test_support::Fixture::new("verify-permit-change-locked");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);
    wind(&state, &change_key(), account::LOCKOUT_AFTER);

    let told = told_while_every_permit_is_held(&state, wrong_change(&cookie)).await;

    assert_eq!(
        told,
        Some(StatusCode::TOO_MANY_REQUESTS),
        "a password change from an account whose guesses were spent waited for a \
         verify permit before it was refused"
    );
}

/// A burst of wrong passwords for one account over Basic, one failure under
/// the pair's ceiling.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_burst_over_basic_spends_one_allowance() {
    let tmp = crate::test_support::Fixture::new("verify-burst-basic");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::attempt_key(NO_PEER, crate::test_support::FIXTURE_NAME),
        account::LOCKOUT_AFTER - 1,
    );

    let requests = (0..BURST)
        .map(|_| wrong_basic(crate::test_support::FIXTURE_NAME))
        .collect();
    let statuses = burst(&state, requests).await;

    assert_one_allowance(&statuses, StatusCode::UNAUTHORIZED);
}

/// A burst of password changes from one signed-in account, one failure under
/// its ceiling.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_burst_of_password_changes_spends_one_allowance() {
    let tmp = crate::test_support::Fixture::new("verify-burst-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);
    wind(&state, &change_key(), account::LOCKOUT_AFTER - 1);

    let requests = (0..BURST).map(|_| wrong_change(&cookie)).collect();
    let statuses = burst(&state, requests).await;

    assert_one_allowance(&statuses, StatusCode::FORBIDDEN);
}

/// **Only a password verify waits for a permit.** With every permit held, a
/// request by API key, a request by session cookie, and an administrator
/// adding an account are all served.
///
/// The key and the cookie are what a reader presents on every page, and
/// neither waits for a permit. The account is the lock order: the route
/// hashes its new password while it holds the library's connection, so if it
/// also waited for a permit it would be waiting on the verifying paths while
/// they wait on it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_a_password_verify_waits_for_a_permit() {
    let tmp = crate::test_support::Fixture::new("verify-permit-others");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    let by_key = Request::get("/api/works")
        .header("host", "test")
        .header(
            "authorization",
            crate::test_support::fixture_authorization(),
        )
        .body(Body::empty())
        .unwrap();
    let by_cookie = Request::get("/api/works")
        .header("host", "test")
        .header("cookie", &cookie)
        .body(Body::empty())
        .unwrap();
    let adding_an_account = Request::post("/api/library/users")
        .header("cookie", &cookie)
        .header("host", "test")
        .header("origin", "http://test")
        .header("content-type", "application/json")
        .body(Body::from(r#"{"name":"reader","password":"hunter2"}"#))
        .unwrap();

    let held = state.auth.verifies.hold_all();
    let sent = send_all(&state, vec![by_key, by_cookie, adding_an_account]);
    let answered = answers(sent).await;
    // Before the assertion, so a request this test has shown to be waiting is
    // let go and the runtime can shut down.
    drop(held);

    assert_eq!(
        answered.expect(
            "a request that verifies no password waited for a verify permit: by key, by \
             cookie, or the route that hashes a new account's password"
        ),
        [StatusCode::OK, StatusCode::OK, StatusCode::OK]
    );
}

/// **Claiming the server waits for no permit.** The route hashes the new
/// password while it holds the library's connection, so if it also waited for
/// a permit it would be waiting on the verifying paths while they wait on it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_claim_is_served_while_every_permit_is_held() {
    let tmp = crate::test_support::Fixture::new("verify-permit-claim");
    let state = unclaimed(&tmp, true);

    let told = told_while_every_permit_is_held(&state, claim_request("davey", "a password")).await;

    assert_eq!(
        told,
        Some(StatusCode::NO_CONTENT),
        "the claim waited for a verify permit, holding the library's connection"
    );
}

/// The same for an administrator setting another account's password.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_password_reset_is_served_while_every_permit_is_held() {
    let tmp = crate::test_support::Fixture::new("verify-permit-reset");
    let (state, administrator, _, other) = two_accounts(&tmp);
    let resetting = Request::patch(format!("/api/library/users/{other}"))
        .header("cookie", &administrator)
        .header("host", "test")
        .header("origin", "http://test")
        .header("content-type", "application/json")
        .body(Body::from(r#"{"password":"a new one"}"#))
        .unwrap();

    let told = told_while_every_permit_is_held(&state, resetting).await;

    assert_eq!(
        told,
        Some(StatusCode::OK),
        "the reset waited for a verify permit, holding the library's connection"
    );
}

/// A request by the fixture's API key, which a reader's OPDS client sends.
fn by_key() -> Request<Body> {
    Request::get("/api/works")
        .header("host", "test")
        .header(
            "authorization",
            crate::test_support::fixture_authorization(),
        )
        .body(Body::empty())
        .unwrap()
}

/// A request by `cookie`, which the reader in a browser sends.
fn by_cookie(cookie: &str) -> Request<Body> {
    Request::get("/api/works")
        .header("host", "test")
        .header("cookie", cookie)
        .body(Body::empty())
        .unwrap()
}

/// A runtime whose blocking pool has `threads` threads, for the tests that
/// fill it. `#[tokio::test]` cannot set the pool's size.
fn runtime_with_pool(threads: usize) -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .max_blocking_threads(threads)
        .enable_all()
        .build()
        .expect("builds a runtime")
}

/// What a request by API key and one by session cookie are told while the
/// requests `waiters` makes wait for a permit, on a server whose blocking
/// pool has `threads` threads, or `None` if either of the two waited.
///
/// The waiters are sent while this test holds every permit, and the two once
/// every waiter is waiting. Then the permits are freed, and each waiter must
/// be told `refused`, so none of them was lost on the way.
fn served_while_waiters_wait(
    threads: usize,
    waiters: impl FnOnce(&str) -> Vec<Request<Body>>,
    refused: StatusCode,
) -> Option<Vec<StatusCode>> {
    runtime_with_pool(threads).block_on(async {
        let tmp = crate::test_support::Fixture::new("verify-permit-pool");
        let state = Arc::new(crate::test_support::state(&tmp));
        let cookie = crate::test_support::fixture_session_cookie(&state.library);
        let waiters = waiters(&cookie);
        let count = waiters.len();

        let held = state.auth.verifies.hold_all();
        let waiting = send_all(&state, waiters);
        let reached = waiting_reaches(&state, count).await;
        let served = if reached {
            answers(send_all(&state, vec![by_key(), by_cookie(&cookie)])).await
        } else {
            None
        };
        // Before the assertions, so a waiter parked on a pool thread lets it
        // go and the runtime can shut down.
        drop(held);

        assert!(
            reached,
            "{} of {count} requests reached the wait for a permit",
            state.auth.verifies.waiting()
        );
        assert_eq!(
            answers(waiting)
                .await
                .expect("every waiter answers once the permits are free"),
            vec![refused; count],
            "a waiter was not answered as a wrong password once the permits were free"
        );
        served
    })
}

/// **O214: a login waiting for a permit holds no thread of the blocking
/// pool.** On a pool of one thread, a reader's key and cookie are served
/// while a login waits. A login waiting on a pool thread would hold the only
/// one, and every request after it would wait as long as the login does.
#[test]
fn a_login_waiting_for_a_permit_leaves_the_pool_to_other_requests() {
    let served = served_while_waiters_wait(
        1,
        |_| vec![wrong_login("nobody-at-all")],
        StatusCode::UNAUTHORIZED,
    );

    assert_eq!(
        served,
        Some(vec![StatusCode::OK, StatusCode::OK]),
        "a request by key or by cookie waited while a login waited for a verify permit, \
         so the login held the blocking pool's one thread"
    );
}

/// The same over `Authorization: Basic`, where the guard waits for the
/// permit, on every guarded route.
#[test]
fn a_basic_request_waiting_for_a_permit_leaves_the_pool_to_other_requests() {
    let served = served_while_waiters_wait(
        1,
        |_| vec![wrong_basic(crate::test_support::FIXTURE_NAME)],
        StatusCode::UNAUTHORIZED,
    );

    assert_eq!(
        served,
        Some(vec![StatusCode::OK, StatusCode::OK]),
        "a request by key or by cookie waited while a Basic request waited for a verify \
         permit, so the Basic request held the blocking pool's one thread"
    );
}

/// The same on the password change, whose wrong guess answers 403.
#[test]
fn a_password_change_waiting_for_a_permit_leaves_the_pool_to_other_requests() {
    let served = served_while_waiters_wait(
        1,
        |cookie| vec![wrong_change(cookie)],
        StatusCode::FORBIDDEN,
    );

    assert_eq!(
        served,
        Some(vec![StatusCode::OK, StatusCode::OK]),
        "a request by key or by cookie waited while a password change waited for a \
         verify permit, so the change held the blocking pool's one thread"
    );
}

/// **More requests wait for a permit than the pool has threads**, which is
/// what a flood of Basic passwords from many names makes of a public server:
/// here five, on a pool of two.
#[test]
fn more_basic_requests_wait_for_a_permit_than_the_pool_has_threads() {
    const POOL: usize = 2;

    let served = served_while_waiters_wait(
        POOL,
        |_| {
            (0..POOL + 3)
                .map(|n| wrong_basic(&format!("nobody-{n}")))
                .collect()
        },
        StatusCode::UNAUTHORIZED,
    );

    assert_eq!(
        served,
        Some(vec![StatusCode::OK, StatusCode::OK]),
        "a request by key or by cookie waited while Basic requests waited for verify \
         permits"
    );
}

/// Whether the runtime stood still while `request` did the work it holds a
/// permit for, and what it was told (`None`: not within [`LIMIT`]), on a
/// runtime of one thread. Once the request waits for a permit, a watchdog
/// thread takes the library's connection and the permits are freed. The work
/// asks for the connection first: on the pool it waits there and the canary
/// runs, and on the runtime it stops the one thread until the watchdog's
/// deadline. Taken before the wait, the connection would block the pool task
/// ahead of it instead and free the runtime (`the_runtime_stalls_on`'s shape).
async fn the_runtime_stalls_under_the_permit(
    state: &Arc<ServeState>,
    request: Request<Body>,
) -> (bool, Option<StatusCode>) {
    use std::sync::atomic::{AtomicBool, Ordering};

    let held = state.auth.verifies.hold_all();
    let sent = send_all(state, vec![request]);
    let waited = waiting_reaches(state, 1).await;

    let canary_ran = Arc::new(AtomicBool::new(false));
    let (taken, connection_taken) = std::sync::mpsc::channel();
    let watchdog = std::thread::spawn({
        let library = Arc::clone(&state.library);
        let canary_ran = Arc::clone(&canary_ran);
        move || {
            let conn = library.conn();
            taken
                .send(())
                .expect("the test is still waiting on this channel");
            // Half a second for a task on an idle runtime to be polled once.
            // Only a failure waits the whole way out.
            let mut waited = 0;
            while !canary_ran.load(Ordering::SeqCst) && waited < 50 {
                std::thread::sleep(std::time::Duration::from_millis(10));
                waited += 1;
            }
            let rescued_by_deadline = !canary_ran.load(Ordering::SeqCst);
            drop(conn);
            rescued_by_deadline
        }
    });
    connection_taken
        .recv()
        .expect("the watchdog thread is still running");

    // The permits before the canary, so the request is woken first and the
    // runtime polls it first.
    drop(held);
    let canary = tokio::spawn({
        let canary_ran = Arc::clone(&canary_ran);
        async move { canary_ran.store(true, Ordering::SeqCst) }
    });

    let told = answers(sent).await.map(|statuses| statuses[0]);
    canary.await.expect("the canary did not panic");
    let stalled = watchdog.join().expect("the watchdog did not panic");
    assert!(waited, "the request did not wait for a permit");
    (stalled, told)
}

/// **O214: what a login does under its permit runs on the blocking pool, not
/// on the runtime.** The lockout read again, the account's look-up, argon2
/// and the record of the failure each wait on the library's mutex or take a
/// verify's time, and on a runtime worker they would stop every request
/// that worker serves.
#[tokio::test(flavor = "current_thread")]
async fn a_login_holding_its_permit_does_not_stall_the_runtime() {
    let tmp = crate::test_support::Fixture::new("verify-permit-stall-login");
    let state = Arc::new(crate::test_support::state(&tmp));

    let (stalled, told) =
        the_runtime_stalls_under_the_permit(&state, wrong_login(crate::test_support::FIXTURE_NAME))
            .await;

    assert!(
        !stalled,
        "the runtime stood still while a login held its verify permit, so the login's \
         work under the permit ran on the runtime and not on the blocking pool"
    );
    assert_eq!(told, Some(StatusCode::UNAUTHORIZED));
}

/// The same over `Authorization: Basic`, where `auth::guard` holds the
/// permit and `auth::verify_basic` does the work under it.
#[tokio::test(flavor = "current_thread")]
async fn a_basic_request_holding_its_permit_does_not_stall_the_runtime() {
    let tmp = crate::test_support::Fixture::new("verify-permit-stall-basic");
    let state = Arc::new(crate::test_support::state(&tmp));

    let (stalled, told) =
        the_runtime_stalls_under_the_permit(&state, wrong_basic(crate::test_support::FIXTURE_NAME))
            .await;

    assert!(
        !stalled,
        "the runtime stood still while a Basic request held its verify permit, so \
         `verify_basic` ran on the runtime and not on the blocking pool"
    );
    assert_eq!(told, Some(StatusCode::UNAUTHORIZED));
}

/// The same on the password change, whose wrong guess answers 403.
#[tokio::test(flavor = "current_thread")]
async fn a_password_change_holding_its_permit_does_not_stall_the_runtime() {
    let tmp = crate::test_support::Fixture::new("verify-permit-stall-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    let (stalled, told) = the_runtime_stalls_under_the_permit(&state, wrong_change(&cookie)).await;

    assert!(
        !stalled,
        "the runtime stood still while a password change held its verify permit, so \
         the change's work under the permit ran on the runtime and not on the blocking \
         pool"
    );
    assert_eq!(told, Some(StatusCode::FORBIDDEN));
}

/// **O214: a login's first lockout read, before its permit, runs on the
/// blocking pool too.** It asks for the library's connection, which a scan
/// can hold for as long as it runs (O52), and on a runtime worker it would
/// stop every request that worker serves. Through the router: nothing before
/// `login`'s read asks for the connection, so the watchdog holds it from the
/// start (`test_support::the_runtime_stalls_on`).
#[tokio::test(flavor = "current_thread")]
async fn a_login_reading_the_lockout_before_its_permit_does_not_stall_the_runtime() {
    let tmp = crate::test_support::Fixture::new("verify-permit-first-read-login");
    let state = Arc::new(crate::test_support::state(&tmp));
    let router = build_router(Arc::clone(&state));
    let request = wrong_login(crate::test_support::FIXTURE_NAME);

    let (stalled, response) =
        crate::test_support::the_runtime_stalls_on(&state.library, async move {
            router.oneshot(request).await.expect("answers")
        })
        .await;

    assert!(
        !stalled,
        "the runtime stood still while a login read the lockout before its permit, so \
         that read ran on the runtime and not on the blocking pool"
    );
    assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
}

/// The same on the password change, called with what `auth::guard` leaves
/// on a browser's request: through the router the guard's own read would
/// wait out the watchdog on the pool, and the change's would find it gone.
#[tokio::test(flavor = "current_thread")]
async fn a_password_change_reading_the_lockout_before_its_permit_does_not_stall_the_runtime() {
    let tmp = crate::test_support::Fixture::new("verify-permit-first-read-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(crate::auth::Principal {
        user_id: 1,
        role: crate::auth::Role::Admin,
        can_download: true,
        can_stream: true,
        can_stamp: false,
        access: account::Access::Every,
        visitor: false,
    });
    extensions.insert(crate::auth::By::Cookie);
    let body = PasswordChange {
        current: "not the password".to_string(),
        next: "a new one".to_string(),
    };

    let (stalled, response) = crate::test_support::the_runtime_stalls_on(
        &state.library,
        change_password(
            axum::extract::State(Arc::clone(&state)),
            extensions,
            axum::http::HeaderMap::new(),
            axum::Json(body),
        ),
    )
    .await;

    assert!(
        !stalled,
        "the runtime stood still while a password change read the lockout before its \
         permit, so that read ran on the runtime and not on the blocking pool"
    );
    assert_eq!(response.status(), StatusCode::FORBIDDEN);
}

/// **The order is the permit, then the library's connection.** A login, a
/// Basic request and a password change all wait for a permit, and while they
/// wait the connection is free for anyone.
///
/// The other order is a server that stops: a request holding the one
/// connection while it waits for a permit keeps every permit holder from the
/// read and the write it holds its permit for.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_request_waiting_for_a_permit_does_not_hold_the_librarys_connection() {
    let tmp = crate::test_support::Fixture::new("verify-permit-order");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    let held = state.auth.verifies.hold_all();
    let sent = send_all(
        &state,
        vec![
            wrong_login(crate::test_support::FIXTURE_NAME),
            wrong_basic(crate::test_support::FIXTURE_NAME),
            wrong_change(&cookie),
        ],
    );
    let all_waiting = waiting_reaches(&state, 3).await;

    // On a thread of its own and under a time limit, so that a connection
    // somebody is holding fails this test instead of hanging it.
    let (reached, waited) = std::sync::mpsc::channel();
    std::thread::spawn({
        let library = Arc::clone(&state.library);
        move || {
            drop(library.conn());
            let _ = reached.send(());
        }
    });
    let free = waited
        .recv_timeout(std::time::Duration::from_secs(5))
        .is_ok();
    drop(held);

    assert!(
        all_waiting,
        "the three requests did not all wait for a permit"
    );
    assert!(
        free,
        "the library's connection could not be taken while three requests waited for a \
         verify permit, so one of them is holding it"
    );
    assert_eq!(
        answers(sent)
            .await
            .expect("the three answer once the permits are free"),
        [
            StatusCode::UNAUTHORIZED,
            StatusCode::UNAUTHORIZED,
            StatusCode::FORBIDDEN
        ]
    );
}

/// Sends `request` to a server whose last free permit is the request's own,
/// and answers what it was told along with whether anybody else could take a
/// permit at each commit it made.
///
/// A commit hook runs on the thread that is writing, inside the commit, so
/// this sees the permit at the moment the record is being made and not
/// before or after it. At each commit a thread of its own asks for a permit
/// and the hook waits [`SETTLE`] for it. **The wait is only how a defect
/// shows**: the one permit that is free belongs to the request, so a request
/// that still holds it leaves the probe waiting however long that is, and one
/// that has given it back is found at once.
async fn told_and_free_at_each_commit(
    state: &Arc<ServeState>,
    request: Request<Body>,
) -> (StatusCode, Vec<bool>) {
    let mut held = state.auth.verifies.hold_all();
    drop(held.pop());

    let free_at_commit = Arc::new(std::sync::Mutex::new(Vec::<bool>::new()));
    {
        let limit = state.auth.verifies.clone();
        let seen = Arc::clone(&free_at_commit);
        state
            .library
            .conn()
            .commit_hook(Some(move || {
                let (took, waited) = std::sync::mpsc::channel();
                let limit = limit.clone();
                std::thread::spawn(move || {
                    let permit = limit.permit_blocking();
                    let _ = took.send(());
                    drop(permit);
                });
                let free = waited.recv_timeout(SETTLE).is_ok();
                seen.lock().expect("the probe does not panic").push(free);
                false
            }))
            .expect("installs the hook");
    }

    let sent = send_all(state, vec![request]);
    let answered = answers(sent).await;
    // Before the caller asserts, so a red run still lets the runtime shut down.
    drop(held);

    let told = answered.expect("the request answers")[0];
    let seen = free_at_commit
        .lock()
        .expect("the probe does not panic")
        .clone();
    (told, seen)
}

/// **The permit is held until the failure is recorded.** A login for a name
/// nobody holds records two failures, the pair's and then the address's, and
/// no permit is free at either.
///
/// Given back before the record, a permit would let a request that has not yet
/// read the lockout take it and read a count the first has not yet raised.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_login_for_an_unknown_name_records_its_failure_holding_its_permit() {
    let tmp = crate::test_support::Fixture::new("verify-record-login-decoy");
    let state = Arc::new(crate::test_support::state(&tmp));

    let (told, free) = told_and_free_at_each_commit(&state, wrong_login("nobody-at-all")).await;

    assert_eq!(told, StatusCode::UNAUTHORIZED);
    assert_eq!(
        free,
        [false, false],
        "a permit was free while a login's failure was being recorded, so the login \
         gave its own back before the record"
    );
}

/// The same for a real account with a wrong password, which records three:
/// the pair's, the address's and the account's (O279), all under the permit.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_login_with_a_wrong_password_records_its_failure_holding_its_permit() {
    let tmp = crate::test_support::Fixture::new("verify-record-login-real");
    let state = Arc::new(crate::test_support::state(&tmp));

    let (told, free) =
        told_and_free_at_each_commit(&state, wrong_login(crate::test_support::FIXTURE_NAME)).await;

    assert_eq!(told, StatusCode::UNAUTHORIZED);
    assert_eq!(
        free,
        [false, false, false],
        "the pair's, the address's and the account's records, each made once while the \
         login held its permit"
    );
}

/// The same over `Authorization: Basic`, for a name nobody holds.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_basic_request_for_an_unknown_name_records_its_failure_holding_its_permit() {
    let tmp = crate::test_support::Fixture::new("verify-record-basic-decoy");
    let state = Arc::new(crate::test_support::state(&tmp));

    let (told, free) = told_and_free_at_each_commit(&state, wrong_basic("nobody-at-all")).await;

    assert_eq!(told, StatusCode::UNAUTHORIZED);
    assert_eq!(
        free,
        [false, false],
        "a permit was free while a Basic request's failure was being recorded, so the \
         request gave its own back before the record"
    );
}

/// The same over `Authorization: Basic`, for a real account: three records,
/// the pair's, the address's and the account's (O279), all under the permit.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_basic_request_with_a_wrong_password_records_its_failure_holding_its_permit() {
    let tmp = crate::test_support::Fixture::new("verify-record-basic-real");
    let state = Arc::new(crate::test_support::state(&tmp));

    let (told, free) =
        told_and_free_at_each_commit(&state, wrong_basic(crate::test_support::FIXTURE_NAME)).await;

    assert_eq!(told, StatusCode::UNAUTHORIZED);
    assert_eq!(
        free,
        [false, false, false],
        "the pair's, the address's and the account's records, each made once while the \
         Basic request held its permit"
    );
}

/// The same on the password change, which records two: the change's own and the
/// account's (O279).
///
/// A request by cookie can make a commit of its own before the handler takes
/// a permit, when the guard slides a session that is due, which is a write.
/// The permit is free at that, since the request has none yet. The failure's
/// two records are the last commits it makes.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_password_change_records_its_failure_holding_its_permit() {
    let tmp = crate::test_support::Fixture::new("verify-record-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    let (told, free) = told_and_free_at_each_commit(&state, wrong_change(&cookie)).await;

    assert_eq!(told, StatusCode::FORBIDDEN);
    assert!(
        free.ends_with(&[false, false]),
        "a permit was free while a password change's failure was being recorded, so \
         the change gave its own back before the record (free at each commit: {free:?})"
    );
}

/// Sends `request` with one permit free and every commit waiting for one, and
/// answers what it was told, or `None` if it had not answered within
/// [`LIMIT`]: a request still holding the last permit when it commits waits
/// there for itself.
async fn told_while_each_commit_takes_the_last_permit(
    state: &Arc<ServeState>,
    request: Request<Body>,
) -> Option<StatusCode> {
    let mut held = state.auth.verifies.hold_all();
    drop(held.pop());
    assert_eq!(
        held.len(),
        MAX_CONCURRENT_VERIFIES - 1,
        "exactly one permit must be free: with two, a commit would be granted one whether \
         or not the request still held the other"
    );
    let limit = state.auth.verifies.clone();
    state
        .library
        .conn()
        .commit_hook(Some(move || {
            drop(limit.permit_blocking());
            false
        }))
        .expect("installs the hook");

    let answered = answers(send_all(state, vec![request])).await;
    // Before the caller asserts, so a commit waiting for a permit gets one and
    // the runtime can shut down.
    drop(held);
    answered.map(|statuses| statuses[0])
}

/// **A password change gives its permit back before it takes the library's
/// connection to write the new hash**, whose commit is where this sees the
/// permit: a change still holding the last one would wait there for itself.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_password_change_writes_the_new_password_holding_no_permit() {
    let tmp = crate::test_support::Fixture::new("verify-change-hash");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    let told = told_while_each_commit_takes_the_last_permit(
        &state,
        change_with(&cookie, crate::test_support::FIXTURE_PASSWORD),
    )
    .await;

    assert_eq!(
        told,
        Some(StatusCode::NO_CONTENT),
        "the change was still holding its permit when it wrote the new hash"
    );
}

/// **A login gives its permit back once its password verifies**, before it
/// opens the session, whose commit is where this sees the permit.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_login_opens_its_session_holding_no_permit() {
    let tmp = crate::test_support::Fixture::new("verify-login-session");
    let state = Arc::new(crate::test_support::state(&tmp));

    let told = told_while_each_commit_takes_the_last_permit(
        &state,
        login_as(
            crate::test_support::FIXTURE_NAME,
            crate::test_support::FIXTURE_PASSWORD,
        ),
    )
    .await;

    assert_eq!(
        told,
        Some(StatusCode::NO_CONTENT),
        "the login was still holding its permit when it opened its session"
    );
}

/// The same over `Authorization: Basic`, whose only commit once the password
/// verifies forgets the pair's failures. The one failure is what gives it
/// something to commit: with none, nothing here would see the permit.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_basic_request_forgets_its_failures_holding_no_permit() {
    let tmp = crate::test_support::Fixture::new("verify-basic-clear");
    let state = Arc::new(crate::test_support::state(&tmp));
    let pair = account::attempt_key(NO_PEER, crate::test_support::FIXTURE_NAME);
    wind(&state, &pair, 1);

    let told = told_while_each_commit_takes_the_last_permit(
        &state,
        basic_as(
            crate::test_support::FIXTURE_NAME,
            crate::test_support::FIXTURE_PASSWORD,
        ),
    )
    .await;

    assert_eq!(
        told,
        Some(StatusCode::OK),
        "the request was still holding its permit when it forgot the pair's failures"
    );
    assert_eq!(
        failures_of(&state, &pair),
        0,
        "the request forgot nothing, so it made no commit to see the permit at"
    );
}

/// A burst of names nobody holds over Basic, against an address one failure
/// under its ceiling: the decoy verify, and the wide key that bounds it on
/// the path every guarded route shares.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_burst_of_invented_names_spends_one_allowance_over_basic() {
    let tmp = crate::test_support::Fixture::new("verify-burst-basic-names");
    let state = Arc::new(crate::test_support::state(&tmp));
    wind(
        &state,
        &account::address_key(NO_PEER),
        account::ADDRESS_LOCKOUT_AFTER - 1,
    );

    let requests = (0..BURST)
        .map(|n| wrong_basic(&format!("nobody-{n}")))
        .collect();
    let statuses = burst(&state, requests).await;

    assert_one_allowance(&statuses, StatusCode::UNAUTHORIZED);
}

/// A server whose `login_attempt` cannot be read.
fn state_with_unreadable_attempts(tmp: &crate::test_support::Fixture) -> Arc<ServeState> {
    let state = Arc::new(crate::test_support::state(tmp));
    state
        .library
        .conn()
        .execute("DROP TABLE login_attempt", [])
        .expect("drops");
    state
}

/// **The lockout read fails closed.** With `login_attempt` unreadable, a
/// login with the RIGHT password is answered as a lockout. A wrong one would
/// be answered 429 by the failure that cannot be recorded, whichever way the
/// read went.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_login_whose_lockout_cannot_be_read_is_answered_as_a_lockout() {
    let tmp = crate::test_support::Fixture::new("verify-failclosed-login");
    let state = state_with_unreadable_attempts(&tmp);

    let response = build_router(state)
        .oneshot(login_as(
            crate::test_support::FIXTURE_NAME,
            crate::test_support::FIXTURE_PASSWORD,
        ))
        .await
        .expect("answers");

    assert_eq!(
        response.status(),
        StatusCode::TOO_MANY_REQUESTS,
        "a lockout the server could not read was read as not locked out"
    );
}

/// The same over `Authorization: Basic`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_basic_request_whose_lockout_cannot_be_read_is_answered_as_a_lockout() {
    let tmp = crate::test_support::Fixture::new("verify-failclosed-basic");
    let state = state_with_unreadable_attempts(&tmp);

    let response = build_router(state)
        .oneshot(basic_as(
            crate::test_support::FIXTURE_NAME,
            crate::test_support::FIXTURE_PASSWORD,
        ))
        .await
        .expect("answers");

    assert_eq!(
        response.status(),
        StatusCode::TOO_MANY_REQUESTS,
        "a lockout the server could not read was read as not locked out"
    );
}

/// The same on the password change.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_password_change_whose_lockout_cannot_be_read_is_answered_as_a_lockout() {
    let tmp = crate::test_support::Fixture::new("verify-failclosed-change");
    let state = state_with_unreadable_attempts(&tmp);
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    let response = build_router(state)
        .oneshot(change_with(&cookie, crate::test_support::FIXTURE_PASSWORD))
        .await
        .expect("answers");

    assert_eq!(
        response.status(),
        StatusCode::TOO_MANY_REQUESTS,
        "a lockout the server could not read was read as not locked out"
    );
}

/// Puts a count that cannot be read under `key`, inside the current window, and
/// leaves every other key's readable: the table is not `STRICT`, so it takes
/// text where the reader wants a number.
fn garble_count(state: &ServeState, key: &str) {
    wind(state, key, 1);
    let garbled = state
        .library
        .conn()
        .execute(
            "UPDATE login_attempt SET count = 'unreadable' WHERE key = ?1",
            [key],
        )
        .expect("garbles the count");
    assert_eq!(garbled, 1, "the row to garble");
}

/// Asserts that a request with the right password is answered as a lockout
/// where one of the two counts it is held against cannot be read: the
/// pair's, then the address's, each on a server of its own.
///
/// Dropping the table, as the tests above do, breaks both reads at once, so a
/// server on which one of them failed open would still refuse.
async fn assert_each_unreadable_count_is_a_lockout(
    tag: &str,
    right: fn(&str, &str) -> Request<Body>,
) {
    let name = crate::test_support::FIXTURE_NAME;
    for (which, key) in [
        ("pair", account::attempt_key(NO_PEER, name)),
        ("address", account::address_key(NO_PEER)),
    ] {
        let tmp = crate::test_support::Fixture::new(tag);
        let state = Arc::new(crate::test_support::state(&tmp));
        garble_count(&state, &key);

        let told = answer_to(&state, right(name, crate::test_support::FIXTURE_PASSWORD))
            .await
            .status();

        assert_eq!(
            told,
            StatusCode::TOO_MANY_REQUESTS,
            "the {which}'s count could not be read, and was read as not locked out"
        );
    }
}

/// **Each of the two lockout reads fails closed alone**, on the login route.
#[tokio::test]
async fn a_login_with_one_count_unreadable_is_answered_as_a_lockout() {
    assert_each_unreadable_count_is_a_lockout("verify-failclosed-login-one", login_as).await;
}

/// The same over `Authorization: Basic`.
#[tokio::test]
async fn a_basic_request_with_one_count_unreadable_is_answered_as_a_lockout() {
    assert_each_unreadable_count_is_a_lockout("verify-failclosed-basic-one", basic_as).await;
}

/// What `request` is answered, sent on its own and waited for.
async fn answer_to(state: &Arc<ServeState>, request: Request<Body>) -> Response {
    build_router(state.clone())
        .oneshot(request)
        .await
        .expect("answers")
}

/// Asserts what can be seen of where `state`'s server has verified: it has
/// made one working memory, the one is spare again now that nothing is being
/// verified, and a verify has run in it.
///
/// The last is read from how the memory prints, which differs from how a new
/// one prints. A server that made its memories and then verified each password
/// in a memory made for the call would count the same and bound nothing.
fn assert_verified_in_one_memory(state: &ServeState) {
    assert_eq!(
        state.auth.verifies.memories_made(),
        1,
        "the verifies that came one after another did not all run in the first one's \
         working memory"
    );
    let spare = state.auth.verifies.spare_memories();
    assert_eq!(
        spare.len(),
        1,
        "the one working memory was not given back with the last permit: {spare:?}"
    );
    assert_ne!(
        spare[0],
        format!("{:?}", WorkingMemory::new()),
        "the working memory this server made holds what a new one holds, so its verifies \
         ran somewhere else"
    );
}

/// **A permit gives back its memory before its place**, on which there being
/// no more memories than permits rests: the next holder finds this one's
/// memory spare, and makes none.
///
/// With the spare memories locked, a permit dropped on another thread gets no
/// further than giving its memory back, so its place stays taken. A thread
/// too slow to get there within [`SETTLE`] leaves it taken as well: only the
/// other order frees it.
#[test]
fn a_permit_gives_back_its_memory_before_its_place() {
    let limit = VerifyLimit::default();
    let mut held = limit.hold_all();
    let permit = held.pop().expect("a permit");
    let spare = limit.0.spare.lock().expect("the spare memories");

    let dropping = std::thread::spawn(move || drop(permit));
    std::thread::sleep(SETTLE);
    assert_eq!(
        limit.0.permits.available_permits(),
        0,
        "a permit's place was given back while its memory was still its own"
    );

    drop(spare);
    dropping.join().expect("the permit drops");
    assert_eq!(
        (
            limit.0.permits.available_permits(),
            limit.spare_memories().len()
        ),
        (1, 1),
        "(the places free, the memories spare) once the permit had dropped"
    );
}

/// **Verifies that come one after another all run in one working memory.**
///
/// A permit takes a memory an earlier permit gave back before it makes one,
/// so a server whose verifies never overlap makes one memory and no second.
/// Every login here is for a name nobody holds, so each is verified against
/// the decoy and none of them is refused as locked out before it reaches a
/// permit: a login that was never verified would say nothing about the
/// memory it ran in.
///
/// **So this is also where the login route's decoy verify is held to its
/// permit's memory.** Each other place a password is verified has a test of
/// its own below, and
/// [`a_login_at_a_real_account_is_verified_in_its_permits_memory`] says why.
#[tokio::test]
async fn logins_one_after_another_run_in_one_working_memory() {
    let tmp = crate::test_support::Fixture::new("verify-memory-in-turn");
    let state = Arc::new(crate::test_support::state(&tmp));
    assert_eq!(
        state.auth.verifies.memories_made(),
        0,
        "a server that has verified nothing has already made a working memory"
    );

    for n in 0..BURST {
        assert_eq!(
            answer_to(&state, wrong_login(&format!("nobody-{n}")))
                .await
                .status(),
            StatusCode::UNAUTHORIZED,
            "login {n} was not verified"
        );
    }

    assert_verified_in_one_memory(&state);
}

/// **The login route verifies a real account's password in its permit's
/// memory.**
///
/// A password is verified by the login route, for a name nobody holds and
/// for a real account, by `Authorization: Basic` for the same two, and by
/// the password change. Each is one line that borrows its permit's working
/// memory, and each could as easily verify in a memory of its own: it would
/// answer the same, and bring back a buffer for every request, which is what
/// the permits' memories are there to stop. A test that mixes them cannot
/// tell, because one verify in the permit's memory is all
/// [`assert_verified_in_one_memory`] can see. So each has a test in which it
/// is the only verify its server runs.
///
/// **Here that is the login route's verify of a real account.** Both logins
/// are at the fixture account, and a name that exists is never verified
/// against the decoy. The route is outside the guard, so nothing is verified
/// before it, and opening a session verifies nothing after. The second login
/// gives the right password and is answered with a session, which no other
/// verify could have let through.
#[tokio::test]
async fn a_login_at_a_real_account_is_verified_in_its_permits_memory() {
    let tmp = crate::test_support::Fixture::new("verify-site-login-real");
    let state = Arc::new(crate::test_support::state(&tmp));
    let name = crate::test_support::FIXTURE_NAME;

    assert_eq!(
        answer_to(&state, wrong_login(name)).await.status(),
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        answer_to(
            &state,
            login_as(name, crate::test_support::FIXTURE_PASSWORD)
        )
        .await
        .status(),
        StatusCode::NO_CONTENT,
        "the fixture account's own password did not open a session, so these logins \
         did not reach the verify of a real account"
    );

    assert_verified_in_one_memory(&state);
}

/// **`Authorization: Basic` verifies a name nobody holds in its permit's
/// memory.**
///
/// The verify reached is `from_basic`'s against the decoy, in the guard, and
/// it is the only one: neither name exists, so there is no account's hash to
/// verify against, and a request the guard refuses never reaches a handler.
#[tokio::test]
async fn a_basic_request_for_an_unknown_name_is_verified_in_its_permits_memory() {
    let tmp = crate::test_support::Fixture::new("verify-site-basic-decoy");
    let state = Arc::new(crate::test_support::state(&tmp));

    for name in ["nobody-at-all", "nobody-else"] {
        assert_eq!(
            answer_to(&state, wrong_basic(name)).await.status(),
            StatusCode::UNAUTHORIZED,
            "a Basic request as {name:?} was not refused by the guard"
        );
    }

    assert_verified_in_one_memory(&state);
}

/// **`Authorization: Basic` verifies a real account's password in its
/// permit's memory.**
///
/// The verify reached is `from_basic`'s of the fixture account's hash, in the
/// guard. A name that exists is never verified against the decoy. The second
/// request gives the right password, which only this verify could have let
/// through the guard, and the handler it then reaches lists works and
/// verifies nothing.
#[tokio::test]
async fn a_basic_request_at_a_real_account_is_verified_in_its_permits_memory() {
    let tmp = crate::test_support::Fixture::new("verify-site-basic-real");
    let state = Arc::new(crate::test_support::state(&tmp));
    let name = crate::test_support::FIXTURE_NAME;

    assert_eq!(
        answer_to(&state, wrong_basic(name)).await.status(),
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        answer_to(
            &state,
            basic_as(name, crate::test_support::FIXTURE_PASSWORD)
        )
        .await
        .status(),
        StatusCode::OK,
        "the fixture account's own password did not pass the guard, so these requests \
         did not reach the verify of a real account"
    );

    assert_verified_in_one_memory(&state);
}

/// **The password change verifies the current password in its permit's
/// memory.**
///
/// Both requests come by session cookie, which the guard resolves without
/// verifying anything. Sent over Basic, a change would be verified once in
/// the guard and again in the handler, and this would be a test of two
/// places. The second request gives the right current password and the
/// change is made, which only this verify could have allowed.
#[tokio::test]
async fn a_password_change_is_verified_in_its_permits_memory() {
    let tmp = crate::test_support::Fixture::new("verify-site-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    assert_eq!(
        answer_to(&state, wrong_change(&cookie)).await.status(),
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        answer_to(
            &state,
            change_with(&cookie, crate::test_support::FIXTURE_PASSWORD)
        )
        .await
        .status(),
        StatusCode::NO_CONTENT,
        "the fixture account's own password did not change it, so these requests did \
         not reach the verify of the current password"
    );

    assert_verified_in_one_memory(&state);
}

/// A change's new password is hashed in its permit's memory: after a verify at
/// the cheap password's small cost, that memory has grown to a new hash's.
#[tokio::test]
async fn a_password_change_hashes_in_its_permits_memory() {
    let tmp = crate::test_support::Fixture::new("change-hash-memory");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    // Verifies the right password first, as the change does, so that only the
    // hash of the new one can tell the two memories apart.
    let basic = basic_as(
        crate::test_support::FIXTURE_NAME,
        crate::test_support::FIXTURE_PASSWORD,
    );
    assert_eq!(answer_to(&state, basic).await.status(), StatusCode::OK);
    let after_a_verify = state.auth.verifies.spare_memories();
    let right = change_with(&cookie, crate::test_support::FIXTURE_PASSWORD);
    assert_eq!(
        answer_to(&state, right).await.status(),
        StatusCode::NO_CONTENT
    );

    assert_ne!(state.auth.verifies.spare_memories(), after_a_verify);
}

/// **A server makes no more working memories than it has permits, however
/// many passwords it verifies and however they arrive.**
///
/// A memory these verifies have run in is the size of `credential`'s memory
/// cost, so this is the bound on what a burst of logins can make the server
/// hold. A memory for each request is the same burst with no bound at all.
///
/// The wait inside [`burst`] is not what this reads. The bound holds whatever
/// order the requests run in, and a server that made a memory for every
/// verify would have made at least as many as there were verifies however
/// they arrived.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_burst_of_logins_runs_in_no_more_working_memories_than_there_are_permits() {
    let tmp = crate::test_support::Fixture::new("verify-memory-burst");
    let state = Arc::new(crate::test_support::state(&tmp));

    let requests = (0..BURST)
        .map(|n| wrong_login(&format!("nobody-{n}")))
        .collect();
    let statuses = burst(&state, requests).await;

    assert_eq!(
        statuses,
        [StatusCode::UNAUTHORIZED; BURST],
        "not every login of the burst was verified"
    );
    let made = state.auth.verifies.memories_made();
    assert!(
        made <= MAX_CONCURRENT_VERIFIES,
        "{made} working memories were made for a burst of {BURST} logins, by a server \
         with {MAX_CONCURRENT_VERIFIES} permits"
    );
    let spare = state.auth.verifies.spare_memories();
    assert_eq!(
        spare.len(),
        made,
        "a working memory was not given back with its permit: {spare:?}"
    );
    // The memories made are the ones the burst ran in, or the bound above is
    // on something the verifies never touched.
    let unused = format!("{:?}", WorkingMemory::new());
    assert!(
        spare.iter().all(|memory| *memory != unused),
        "a working memory this server made holds what a new one holds, so a verify of \
         the burst ran somewhere else: {spare:?}"
    );
}

/// **A password verified in a memory other verifies have used is answered as
/// it would be in a new one.**
///
/// The memory a login runs in is the one the login before it ran in: here a
/// decoy verify, then wrong guesses at a real account, then the right
/// password. The right password opens a session after the wrong ones, a
/// wrong one is refused after the right one, and the right one opens a
/// session again. The server made one memory for all of them, which is what
/// makes this about a used one.
#[tokio::test]
async fn a_login_verified_in_a_used_working_memory_is_answered_as_in_a_new_one() {
    let tmp = crate::test_support::Fixture::new("verify-memory-used");
    let state = Arc::new(crate::test_support::state(&tmp));
    let name = crate::test_support::FIXTURE_NAME;
    let right = || login_as(name, crate::test_support::FIXTURE_PASSWORD);

    for wrong in [
        wrong_login("nobody-at-all"),
        wrong_login(name),
        wrong_login(name),
    ] {
        assert_eq!(
            answer_to(&state, wrong).await.status(),
            StatusCode::UNAUTHORIZED
        );
    }

    let opened = answer_to(&state, right()).await;
    assert_eq!(
        opened.status(),
        StatusCode::NO_CONTENT,
        "the right password was refused in a working memory wrong ones had used"
    );
    assert!(
        opened
            .headers()
            .get(header::SET_COOKIE)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|cookie| cookie.starts_with(&format!("{COOKIE_NAME}="))),
        "the login was answered 204 and no session cookie came with it"
    );

    assert_eq!(
        answer_to(&state, wrong_login(name)).await.status(),
        StatusCode::UNAUTHORIZED,
        "a wrong password was accepted in the working memory the right one had just used"
    );
    assert_eq!(
        answer_to(&state, right()).await.status(),
        StatusCode::NO_CONTENT
    );

    // Or none of the answers above was shown to come from a used memory.
    assert_verified_in_one_memory(&state);
}

/// O266: a cookie request with a live session is served while another
/// connection holds the store's write lock past its busy timeout. The lookup's
/// two writes, the sweep of an expired row and the slide of a live one, are
/// bookkeeping, and neither can sign a reader out.
#[tokio::test]
async fn a_live_session_is_served_while_another_connection_holds_the_write_lock() {
    let (router, state, _fixture) = crate::test_support::state_with_two_scanned_roots_on_disk();
    let holder = rusqlite::Connection::open(state.library.path().expect("a store in a file"))
        .expect("another connection");
    holder
        .execute_batch("BEGIN IMMEDIATE")
        .expect("takes the write lock");

    let answered = router
        .oneshot(
            Request::get("/api/library/roots")
                .body(Body::empty())
                .expect("builds the request"),
        )
        .await
        .expect("answers")
        .status();
    holder.execute_batch("ROLLBACK").expect("releases the lock");

    assert_eq!(answered, StatusCode::OK);
}

/// Well under the store's busy timeout (5 s), which a request that waited for
/// the write lock would take.
const NO_WAIT: std::time::Duration = std::time::Duration::from_secs(1);

/// [`crate::test_support::FIXTURE_PASSWORD`] hashed with argon2id at m=8, t=1,
/// p=1, argon2's least cost, so a password request's time is its wait and not
/// its hash. A request answered 200 with it is the proof that it verifies.
const CHEAP_PHC: &str =
    "$argon2id$v=19$m=8,t=1,p=1$bzI3Mi1jaGVhcC1zYWx0$lpSyVDkw9eWsFGcgMAS8DcTIlgwKxC22nMOGecBa2Kk";

/// Another connection's `BEGIN IMMEDIATE` on the fixture's store, as a derive
/// holds it while it writes a work.
fn holding_the_write_lock(state: &crate::ServeState) -> rusqlite::Connection {
    let holder = rusqlite::Connection::open(state.library.path().expect("a store in a file"))
        .expect("another connection");
    holder
        .execute_batch("BEGIN IMMEDIATE")
        .expect("takes the write lock");
    holder
}

/// How `router` answers `request`, and how long it took.
async fn timed(router: axum::Router, request: Request<Body>) -> (StatusCode, std::time::Duration) {
    let started = std::time::Instant::now();
    let status = router.oneshot(request).await.expect("answers").status();
    (status, started.elapsed())
}

/// A request for the works, authenticated by `authorization` where given and
/// otherwise by the fixture router's own session cookie.
fn works_request(authorization: Option<String>) -> Request<Body> {
    let request = Request::get("/api/works");
    let request = match authorization {
        Some(value) => request.header("authorization", value),
        None => request,
    };
    request.body(Body::empty()).expect("builds the request")
}

/// The fixture account's password through `Authorization: Basic`.
fn basic_password() -> String {
    use base64::Engine as _;

    let encoded = base64::engine::general_purpose::STANDARD.encode(format!(
        "{}:{}",
        crate::test_support::FIXTURE_NAME,
        crate::test_support::FIXTURE_PASSWORD
    ));
    format!("Basic {encoded}")
}

/// Gives the fixture account [`CHEAP_PHC`] and records one failure against the
/// pair a `oneshot` request is keyed on (no peer address reads `0.0.0.0`), and
/// answers that pair's key.
fn a_cheap_password_with_one_failure(state: &crate::ServeState) -> String {
    let conn = state.library.conn();
    conn.execute(
        "UPDATE user SET password_hash = ?1 WHERE id = 1",
        [CHEAP_PHC],
    )
    .expect("sets the password");
    let key = account::attempt_key("0.0.0.0", crate::test_support::FIXTURE_NAME);
    account::note_failure(&conn, &key).expect("records a failure");
    key
}

/// How many failure rows the pair `key` has.
fn failures_of(state: &crate::ServeState, key: &str) -> i64 {
    state
        .library
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM login_attempt WHERE key = ?1",
            [key],
            |row| row.get(0),
        )
        .expect("counts the failures")
}

/// O272: a cookie request with a live session due a slide is answered without
/// waiting for the store's write lock to slide it, and a slide the lock refused
/// re-issues no cookie, since the row did not move.
#[tokio::test]
async fn a_cookie_request_does_not_wait_for_the_write_lock_to_slide_its_session() {
    let (router, state, _fixture) = crate::test_support::state_with_two_scanned_roots_on_disk();
    state
        .library
        .conn()
        .execute(
            "UPDATE session SET last_seen = datetime('now', '-16 minutes')",
            [],
        )
        .expect("puts the fixture's session past the slide window");
    let holder = holding_the_write_lock(&state);

    let started = std::time::Instant::now();
    let response = router.oneshot(works_request(None)).await.expect("answers");
    let took = started.elapsed();
    holder.execute_batch("ROLLBACK").expect("releases the lock");

    assert_eq!(response.status(), StatusCode::OK);
    assert!(took < NO_WAIT, "the request took {took:?}");
    assert!(
        response.headers().get(header::SET_COOKIE).is_none(),
        "the cookie was re-issued for a slide the lock refused"
    );
}

/// `GET /api/me` with `token`'s cookie.
fn me_with(token: &str) -> Request<Body> {
    Request::get("/api/me")
        .header("cookie", format!("{COOKIE_NAME}={token}"))
        .body(Body::empty())
        .expect("builds the request")
}

/// `method uri` with `token`'s cookie, from this server's own origin.
fn state_change_with(method: Method, uri: &str, token: &str) -> Request<Body> {
    Request::builder()
        .method(method)
        .uri(uri)
        .header("cookie", format!("{COOKIE_NAME}={token}"))
        .header("host", "test")
        .header("origin", "http://test")
        .body(Body::empty())
        .expect("builds the request")
}

/// O42: a session logged out, or revoked from another, is refused on its very
/// next request, though that request reads it on the pooled connection that
/// read it live on the one before.
#[tokio::test]
async fn an_ended_session_is_refused_on_its_next_request_through_the_read_pool() {
    let (router, state, _fixture) = crate::test_support::router_over_a_file_backed_library();
    assert!(
        state.library.path().is_some(),
        "a store in a file, so reads are pooled"
    );
    let [leaving, revoked, revoking] = [(); 3].map(|()| credential::mint_token());
    for token in [&leaving, &revoked, &revoking] {
        account::open_session(&state.library.conn(), 1, token, None, None).expect("opens");
    }
    let status = |request: Request<Body>| {
        let router = router.clone();
        async move { router.oneshot(request).await.expect("answers").status() }
    };
    for token in [&leaving, &revoked] {
        assert_eq!(status(me_with(token)).await, StatusCode::OK);
    }

    let logout = state_change_with(Method::DELETE, "/api/session", &leaving);
    assert_eq!(status(logout).await, StatusCode::NO_CONTENT);
    assert_eq!(
        status(me_with(&leaving)).await,
        StatusCode::UNAUTHORIZED,
        "logged out"
    );

    let uri = format!("/api/sessions/{}", credential::token_sha256(&revoked));
    let revoke = state_change_with(Method::DELETE, &uri, &revoking);
    assert_eq!(status(revoke).await, StatusCode::NO_CONTENT);
    assert_eq!(
        status(me_with(&revoked)).await,
        StatusCode::UNAUTHORIZED,
        "revoked"
    );
}

/// O42: a grant revoked narrows the reader's very next request, though the
/// pooled connection that reads it read the grant on the request before.
#[tokio::test]
async fn a_revoked_grant_narrows_the_next_request_through_the_read_pool() {
    use crate::test_support::Reader;
    let merged = crate::test_support::router_over_an_edition_merged_from_two_libraries_in_a_file();
    let works = || async {
        let response = merged.get(Reader::MangaOnly, "/api/works", None).await;
        assert_eq!(response.status(), StatusCode::OK);
        serde_json::from_slice::<Vec<serde_json::Value>>(response.body())
            .expect("a list")
            .len()
    };
    assert_eq!(works().await, 1, "the Manga reader sees the work");

    taiyaku_library::account::revoke_library(
        &merged.state.library.conn(),
        merged.user_id(Reader::MangaOnly),
        70,
    )
    .expect("revokes the grant");
    assert_eq!(works().await, 0, "the revoked grant still answered");
}

/// O272: a cookie naming no live session is refused without waiting for the
/// store's write lock to sweep its expired row.
#[tokio::test]
async fn a_cookie_naming_no_live_session_does_not_wait_for_the_write_lock_to_sweep_it() {
    let (router, state, _fixture) = crate::test_support::state_with_two_scanned_roots_on_disk();
    let stale = credential::mint_token();
    state
        .library
        .conn()
        .execute(
            "INSERT INTO session (token_sha256, user_id, expires)
             VALUES (?1, 1, datetime('now', '-1 hour'))",
            [credential::token_sha256(&stale)],
        )
        .expect("inserts an expired session");
    let holder = holding_the_write_lock(&state);

    let request = Request::get("/api/works")
        .header("cookie", format!("{COOKIE_NAME}={stale}"))
        .body(Body::empty())
        .expect("builds the request");
    let (status, took) = timed(router, request).await;
    holder.execute_batch("ROLLBACK").expect("releases the lock");

    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert!(took < NO_WAIT, "the request took {took:?}");
}

thread_local! {
    /// The `DELETE`s of a session this thread's traced connection has begun.
    static SESSION_DELETES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// A trace callback that counts each `DELETE` of a session as it begins.
fn count_session_deletes(event: rusqlite::trace::TraceEvent<'_>) {
    if let rusqlite::trace::TraceEvent::Stmt(_, sql) = event
        && sql.contains("DELETE FROM session")
    {
        SESSION_DELETES.with(|deletes| deletes.set(deletes.get() + 1));
    }
}

/// How many `DELETE`s of a session `state`'s shared connection begins while
/// `look` runs on this thread, whether or not one matches a row.
fn session_deletes_during(state: &crate::ServeState, look: impl FnOnce()) -> usize {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    SESSION_DELETES.with(|deletes| deletes.set(0));
    state
        .library
        .conn()
        .trace_v2(
            TraceEventCodes::SQLITE_TRACE_STMT,
            Some(count_session_deletes),
        )
        .expect("installs the trace");
    look();
    state
        .library
        .conn()
        .trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears the trace");
    SESSION_DELETES.with(std::cell::Cell::get)
}

/// O272: a cookie naming no session sends no `DELETE` to the shared
/// connection, since one takes the store's write lock even where it matches
/// nothing and anyone can send such a cookie. A cookie naming an expired
/// session still sends the one that sweeps its row.
#[test]
fn only_a_cookie_naming_an_expired_session_sends_a_delete() {
    let fixture = crate::test_support::Fixture::new("sweep-read-first");
    let state = crate::test_support::state(&fixture);
    let expired = credential::mint_token();
    state
        .library
        .conn()
        .execute(
            "INSERT INTO session (token_sha256, user_id, expires)
             VALUES (?1, 1, datetime('now', '-1 hour'))",
            [credential::token_sha256(&expired)],
        )
        .expect("inserts an expired session");
    let held = |state: &crate::ServeState| -> i64 {
        state
            .library
            .conn()
            .query_row("SELECT COUNT(*) FROM session", [], |row| row.get(0))
            .expect("counts the sessions")
    };
    let before = held(&state);

    let for_no_session = session_deletes_during(&state, || {
        let answered = a_read(&state, &credential::mint_token());
        assert_eq!(granted_by(answered), Err("unknown"));
    });
    let after_no_session = held(&state);
    let for_an_expired_one = session_deletes_during(&state, || {
        assert_eq!(granted_by(a_read(&state, &expired)), Err("unknown"));
    });

    assert_eq!(
        (for_no_session, for_an_expired_one),
        (0, 1),
        "(deletes sent for a cookie naming no session, for one naming an expired session)"
    );
    assert_eq!(
        (after_no_session, held(&state)),
        (before, before - 1),
        "(sessions held after the first cookie, after the second)"
    );
}

/// O272: an API-key request is answered without waiting for the store's write
/// lock to record the key's use.
#[tokio::test]
async fn an_api_key_request_does_not_wait_for_the_write_lock_to_touch_its_key() {
    let (router, state, _fixture) = crate::test_support::state_with_two_scanned_roots_on_disk();
    let holder = holding_the_write_lock(&state);

    let request = works_request(Some(crate::test_support::fixture_authorization()));
    let (status, took) = timed(router, request).await;
    holder.execute_batch("ROLLBACK").expect("releases the lock");

    assert_eq!(status, StatusCode::OK);
    assert!(took < NO_WAIT, "the request took {took:?}");
}

/// O272: a request a password authenticates through `Authorization: Basic` is
/// answered without waiting for the store's write lock to forget the pair's
/// failures, which stay for the next success to forget.
#[tokio::test]
async fn a_basic_password_request_does_not_wait_for_the_write_lock_to_clear_its_failures() {
    let (router, state, _fixture) = crate::test_support::state_with_two_scanned_roots_on_disk();
    let key = a_cheap_password_with_one_failure(&state);
    let holder = holding_the_write_lock(&state);

    let (status, took) = timed(router, works_request(Some(basic_password()))).await;
    holder.execute_batch("ROLLBACK").expect("releases the lock");

    assert_eq!(
        (status, failures_of(&state, &key)),
        (StatusCode::OK, 1),
        "(the answer, the pair's failure rows)"
    );
    assert!(took < NO_WAIT, "the request took {took:?}");
}

/// O272: with the write lock free, a password through `Authorization: Basic`
/// still forgets the pair's failures.
#[tokio::test]
async fn a_basic_password_request_clears_its_failures_while_the_write_lock_is_free() {
    let (router, state, _fixture) = crate::test_support::state_with_two_scanned_roots_on_disk();
    let key = a_cheap_password_with_one_failure(&state);

    let (status, _) = timed(router, works_request(Some(basic_password()))).await;

    assert_eq!(
        (status, failures_of(&state, &key)),
        (StatusCode::OK, 0),
        "(the answer, the pair's failure rows)"
    );
}

/// `request` as if it had come from `peer`, which `auth::client_of` reads as
/// the client when no trusted proxy is configured.
fn from_peer(peer: &str, mut request: Request<Body>) -> Request<Body> {
    request
        .extensions_mut()
        .insert(axum::extract::ConnectInfo(std::net::SocketAddr::new(
            peer.parse().expect("an address"),
            1234,
        )));
    request
}

/// The failure count `login_attempt` holds under `key`, 0 when it holds no row.
fn count_under(state: &crate::ServeState, key: &str) -> i64 {
    state
        .library
        .conn()
        .query_row(
            "SELECT COALESCE(MAX(count), 0) FROM login_attempt WHERE key = ?1",
            [key],
            |row| row.get(0),
        )
        .expect("reads the count")
}

/// Gives the fixture account [`CHEAP_PHC`], so a wrong password costs these
/// tests no full argon2 verify.
fn on_a_cheap_password(state: &crate::ServeState) {
    state
        .library
        .conn()
        .execute(
            "UPDATE user SET password_hash = ?1 WHERE id = 1",
            [CHEAP_PHC],
        )
        .expect("sets the password");
}

/// How the router answers `request` from `peer`.
async fn status_from(state: &Arc<ServeState>, peer: &str, request: Request<Body>) -> StatusCode {
    build_router(state.clone())
        .oneshot(from_peer(peer, request))
        .await
        .expect("answers")
        .status()
}

/// O278: two addresses in one /64 are one client to the login route, in its
/// pair and in its address count, and the next /64 is another client.
#[tokio::test]
async fn two_addresses_in_one_64_share_a_login_pair_and_an_address_count() {
    let tmp = crate::test_support::Fixture::new("limiter-64-login");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let name = crate::test_support::FIXTURE_NAME;

    for peer in ["2001:db8:1:2::1", "2001:db8:1:2::99"] {
        for _ in 0..account::LOCKOUT_AFTER / 2 {
            assert_eq!(
                status_from(&state, peer, wrong_login(name)).await,
                StatusCode::UNAUTHORIZED,
                "a wrong login from {peer}"
            );
        }
    }

    let third = status_from(&state, "2001:db8:1:2::abc", wrong_login(name)).await;
    let counted = count_under(&state, &account::address_key("2001:db8:1:2::/64"));
    let next_64 = status_from(&state, "2001:db8:1:3::1", wrong_login(name)).await;
    assert_eq!(
        (third, counted, next_64),
        (
            StatusCode::TOO_MANY_REQUESTS,
            account::LOCKOUT_AFTER,
            StatusCode::UNAUTHORIZED
        ),
        "(a third address in the /64, the /64's address count, the next /64)"
    );
}

/// O278: the same over `Authorization: Basic`.
#[tokio::test]
async fn two_addresses_in_one_64_share_a_basic_pair_and_an_address_count() {
    let tmp = crate::test_support::Fixture::new("limiter-64-basic");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let name = crate::test_support::FIXTURE_NAME;

    for peer in ["2001:db8:1:2::1", "2001:db8:1:2::99"] {
        for _ in 0..account::LOCKOUT_AFTER / 2 {
            assert_eq!(
                status_from(&state, peer, wrong_basic(name)).await,
                StatusCode::UNAUTHORIZED,
                "a wrong Basic password from {peer}"
            );
        }
    }

    let third = status_from(&state, "2001:db8:1:2::abc", wrong_basic(name)).await;
    let counted = count_under(&state, &account::address_key("2001:db8:1:2::/64"));
    let next_64 = status_from(&state, "2001:db8:1:3::1", wrong_basic(name)).await;
    assert_eq!(
        (third, counted, next_64),
        (
            StatusCode::TOO_MANY_REQUESTS,
            account::LOCKOUT_AFTER,
            StatusCode::UNAUTHORIZED
        ),
        "(a third address in the /64, the /64's address count, the next /64)"
    );
}

/// O278: a password change counts its wrong guesses under one key for the
/// whole /64.
#[tokio::test]
async fn two_addresses_in_one_64_share_the_password_change_key() {
    let tmp = crate::test_support::Fixture::new("limiter-64-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    for peer in ["2001:db8:1:2::1", "2001:db8:1:2::99"] {
        for _ in 0..account::LOCKOUT_AFTER / 2 {
            assert_eq!(
                status_from(&state, peer, wrong_change(&cookie)).await,
                StatusCode::FORBIDDEN,
                "a wrong current password from {peer}"
            );
        }
    }

    assert_eq!(
        status_from(&state, "2001:db8:1:2::abc", wrong_change(&cookie)).await,
        StatusCode::TOO_MANY_REQUESTS,
        "a third address in the /64 was given a fresh key"
    );
}

/// O278: a client a dual-stack listener hands over as `::ffff:a.b.c.d` is the
/// same client as its plain IPv4 form, and two mapped clients are two.
#[tokio::test]
async fn a_mapped_ipv4_client_and_its_plain_form_share_a_login_pair() {
    let tmp = crate::test_support::Fixture::new("limiter-mapped-login");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let name = crate::test_support::FIXTURE_NAME;

    for peer in ["::ffff:203.0.113.9", "203.0.113.9"] {
        for _ in 0..account::LOCKOUT_AFTER / 2 {
            assert_eq!(
                status_from(&state, peer, wrong_login(name)).await,
                StatusCode::UNAUTHORIZED,
                "a wrong login from {peer}"
            );
        }
    }

    let again = status_from(&state, "::ffff:203.0.113.9", wrong_login(name)).await;
    let another = status_from(&state, "::ffff:198.51.100.1", wrong_login(name)).await;
    assert_eq!(
        (again, another),
        (StatusCode::TOO_MANY_REQUESTS, StatusCode::UNAUTHORIZED),
        "(the mapped form once more, another mapped client)"
    );
}

/// The window's count of wrong passwords against the fixture account.
fn account_count(state: &crate::ServeState) -> i64 {
    account::account_failures(&state.library.conn(), 1).expect("reads the account's count")
}

/// O279: thirty wrong passwords for one account from three addresses, each
/// within its pair's allowance, are counted against the account, and the right
/// password from another address still signs in, at the login route and over
/// Basic, the path every OPDS client takes: the alarm locks nothing.
#[tokio::test]
async fn thirty_wrong_passwords_from_three_addresses_raise_the_alarm_and_lock_nothing() {
    let tmp = crate::test_support::Fixture::new("alarm-thirty");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let name = crate::test_support::FIXTURE_NAME;

    for peer in ["203.0.113.1", "203.0.113.2", "203.0.113.3"] {
        for _ in 0..10 {
            assert_eq!(
                status_from(&state, peer, wrong_login(name)).await,
                StatusCode::UNAUTHORIZED,
                "a wrong login from {peer}"
            );
        }
    }
    assert_eq!(account_count(&state), 30, "the count after thirty");

    let right = login_as(name, crate::test_support::FIXTURE_PASSWORD);
    let right = status_from(&state, "203.0.113.4", right).await;
    assert_eq!(
        (right, account_count(&state)),
        (StatusCode::NO_CONTENT, 30),
        "(the right password from a fourth address, the count after it)"
    );

    let basic = basic_as(name, crate::test_support::FIXTURE_PASSWORD);
    let basic = status_from(&state, "203.0.113.6", basic).await;
    assert_eq!(
        (basic, account_count(&state)),
        (StatusCode::OK, 30),
        "(the right Basic password from a sixth address, the count after it)"
    );

    let wrong = status_from(&state, "203.0.113.5", wrong_login(name)).await;
    assert_eq!(
        (wrong, account_count(&state)),
        (StatusCode::UNAUTHORIZED, 31),
        "(a wrong password from a fifth address, the count after it)"
    );
}

/// O279: a wrong password over `Authorization: Basic` counts against its
/// account too, and the right one does not clear it.
#[tokio::test]
async fn a_wrong_basic_password_counts_against_its_account() {
    let tmp = crate::test_support::Fixture::new("alarm-basic");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let name = crate::test_support::FIXTURE_NAME;

    let wrong = status_from(&state, "203.0.113.1", wrong_basic(name)).await;
    assert_eq!(
        (wrong, account_count(&state)),
        (StatusCode::UNAUTHORIZED, 1),
        "(a wrong Basic password, the count after it)"
    );

    let right = basic_as(name, crate::test_support::FIXTURE_PASSWORD);
    let right = status_from(&state, "203.0.113.2", right).await;
    assert_eq!(
        (right, account_count(&state)),
        (StatusCode::OK, 1),
        "(the right Basic password, the count after it)"
    );
}

/// O279: the count is keyed by the account's id, so a rename keeps it.
#[tokio::test]
async fn a_rename_keeps_the_accounts_count() {
    let tmp = crate::test_support::Fixture::new("alarm-rename");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);

    let before = wrong_login(crate::test_support::FIXTURE_NAME);
    assert_eq!(
        status_from(&state, "203.0.113.1", before).await,
        StatusCode::UNAUTHORIZED
    );
    state
        .library
        .conn()
        .execute("UPDATE user SET name = 'renamed' WHERE id = 1", [])
        .expect("renames the account");
    assert_eq!(
        status_from(&state, "203.0.113.2", wrong_login("renamed")).await,
        StatusCode::UNAUTHORIZED
    );

    assert_eq!(account_count(&state), 2, "the count across the rename");
}

/// O279: a name nobody holds names no account to count against, so a wrong
/// login and a wrong Basic request leave only the pair's and the address's rows.
#[tokio::test]
async fn an_unknown_name_counts_against_no_account() {
    let tmp = crate::test_support::Fixture::new("alarm-unknown");
    let state = Arc::new(crate::test_support::state(&tmp));

    for request in [wrong_login("nobody"), wrong_basic("nobody")] {
        assert_eq!(
            status_from(&state, "203.0.113.1", request).await,
            StatusCode::UNAUTHORIZED
        );
    }

    let conn = state.library.conn();
    let mut rows = conn
        .prepare("SELECT key FROM login_attempt ORDER BY key")
        .expect("prepares");
    let keys: Vec<String> = rows
        .query_map([], |row| row.get(0))
        .expect("reads")
        .collect::<Result<_, _>>()
        .expect("reads every key");
    assert_eq!(
        keys,
        [
            account::address_key("203.0.113.1"),
            account::attempt_key("203.0.113.1", "nobody"),
        ]
    );
}

/// A long name, at the login route and through Basic, is refused as any unknown
/// name is and counted under both keys, and its row stays short: the pair's key
/// holds the long name's digest (`account::attempt_key`).
#[tokio::test]
async fn a_long_name_is_counted_and_leaves_no_long_key() {
    let tmp = crate::test_support::Fixture::new("limiter-long-name");
    let state = Arc::new(crate::test_support::state(&tmp));
    let long = "n".repeat(64 * 1024);

    for request in [wrong_login(&long), wrong_basic(&long)] {
        assert_eq!(
            status_from(&state, "203.0.113.1", request).await,
            StatusCode::UNAUTHORIZED
        );
    }

    assert_eq!(
        (
            count_under(&state, &account::attempt_key("203.0.113.1", &long)),
            count_under(&state, &account::address_key("203.0.113.1")),
        ),
        (2, 2),
        "(the pair's count, the address's count)"
    );
    let longest: i64 = state
        .library
        .conn()
        .query_row(
            "SELECT MAX(LENGTH(CAST(key AS BLOB))) FROM login_attempt",
            [],
            |row| row.get(0),
        )
        .expect("reads the longest key");
    assert!(
        longest < 128,
        "a key of {longest} bytes: the row grows with the name the caller sent"
    );
}

/// O279: a wrong current password at the password change counts against the
/// account from whatever address it comes, beside that address's own count, and
/// past the ceiling the right one still changes it.
#[tokio::test]
async fn a_wrong_current_password_counts_against_its_account() {
    let tmp = crate::test_support::Fixture::new("alarm-change");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let cookie = crate::test_support::fixture_session_cookie(&state.library);

    for peer in ["203.0.113.1", "203.0.113.2", "203.0.113.3"] {
        for _ in 0..10 {
            assert_eq!(
                status_from(&state, peer, wrong_change(&cookie)).await,
                StatusCode::FORBIDDEN,
                "a wrong change from {peer}"
            );
        }
        assert_eq!(
            count_under(&state, &account::password_change_key(peer, 1)),
            10,
            "the change's own count from {peer}"
        );
    }
    assert_eq!(account_count(&state), 30, "the account's count");

    let right = change_with(&cookie, crate::test_support::FIXTURE_PASSWORD);
    assert_eq!(
        status_from(&state, "203.0.113.4", right).await,
        StatusCode::NO_CONTENT,
        "the right current password from a fourth address"
    );
}

/// A key asked for with a password is created though a cookie naming no session
/// comes beside it.
#[tokio::test]
async fn a_password_beside_a_dead_cookie_creates_a_key() {
    let tmp = crate::test_support::Fixture::new("key-dead-cookie");
    let state = Arc::new(crate::test_support::state(&tmp));
    let basic = basic_as(
        crate::test_support::FIXTURE_NAME,
        crate::test_support::FIXTURE_PASSWORD,
    );
    let request = Request::post("/api/keys")
        .header("cookie", format!("{COOKIE_NAME}=never-was-a-session"))
        .header("authorization", &basic.headers()["authorization"])
        .header("host", "test")
        .header("content-type", "application/json")
        .body(Body::from(r#"{"name":"phone"}"#))
        .unwrap();
    assert_eq!(answer_to(&state, request).await.status(), StatusCode::OK);
}

/// A key asked for by a request the guard let in before a reset is not created
/// after it, whichever way the request signed in: a reset leaves the account's
/// keys, so that one would outlive it.
///
/// The handler is called with what the guard leaves on such a request, since
/// through the router the guard would refuse it after the reset.
#[tokio::test]
async fn a_key_asked_for_before_a_reset_is_not_created_after_it() {
    for by_password in [false, true] {
        for after_a_reset in [false, true] {
            let what = format!("by_password {by_password}, after_a_reset {after_a_reset}");
            let tmp = crate::test_support::Fixture::new("key-under-a-reset");
            let (state, _admin, bobs, bob) = two_accounts(&tmp);
            let mut extensions = axum::http::Extensions::new();
            extensions.insert(crate::auth::Principal {
                user_id: bob,
                role: crate::auth::Role::User,
                can_download: true,
                can_stream: true,
                can_stamp: false,
                access: account::Access::Every,
                visitor: false,
            });
            let mut headers = HeaderMap::new();
            if by_password {
                let conn = state.library.conn();
                let (_, phc) = account::by_name(&conn, "bob")
                    .expect("reads")
                    .expect("exists");
                extensions.insert(crate::auth::By::Password);
                extensions.insert(crate::auth::VerifiedHash(phc));
            } else {
                extensions.insert(crate::auth::By::Cookie);
                headers.insert("cookie", bobs.parse().expect("a header value"));
            }
            if after_a_reset {
                reset(&state.library.conn(), bob);
            }

            let answer = create_key(
                axum::extract::State(Arc::clone(&state)),
                extensions,
                headers,
                axum::Json(NamedBody {
                    name: "phone".to_string(),
                }),
            )
            .await;

            let held = account::keys_of(&state.library.conn(), bob)
                .expect("lists")
                .len();
            let expected = if after_a_reset {
                (StatusCode::UNAUTHORIZED, 0)
            } else {
                (StatusCode::OK, 1)
            };
            assert_eq!(
                (answer.status(), held),
                expected,
                "{what}: (the answer, keys held)"
            );
        }
    }
}

/// O279: the account's count refuses nothing, so a write of it that the store
/// refuses is dropped and the answer stays the wrong password's.
#[tokio::test]
async fn a_refused_count_still_answers_401() {
    let tmp = crate::test_support::Fixture::new("alarm-refused");
    let state = Arc::new(crate::test_support::state(&tmp));
    on_a_cheap_password(&state);
    let name = crate::test_support::FIXTURE_NAME;
    state
        .library
        .conn()
        .execute_batch(&format!(
            "CREATE TRIGGER an_account_count_fault BEFORE INSERT ON login_attempt
             WHEN NEW.key = '{}'
             BEGIN SELECT RAISE(ABORT, 'a planted store fault'); END;",
            account::account_key(1)
        ))
        .expect("plants the fault");

    let login = status_from(&state, "203.0.113.1", wrong_login(name)).await;
    let basic = status_from(&state, "203.0.113.1", wrong_basic(name)).await;
    assert_eq!(
        (login, basic),
        (StatusCode::UNAUTHORIZED, StatusCode::UNAUTHORIZED),
        "(a wrong login, a wrong Basic request)"
    );
    assert_eq!(
        count_under(&state, &account::attempt_key("203.0.113.1", name)),
        2,
        "the pair's count"
    );
}

/// O279: the line names the account by its name and id, the name quoted so it
/// cannot forge or split the line.
#[test]
fn the_alarm_line_names_the_account() {
    assert_eq!(
        alarm_line("sam", 2),
        "WARNING: 30 wrong passwords for the account \"sam\" (id 2) in 15 minutes. \
         Nothing is locked, and the Users screen marks the account until those 15 \
         minutes are up."
    );

    let forged = alarm_line("sam\" (id 1) in 15 minutes.\nWARNING: x", 3);
    assert!(!forged.contains('\n'), "{forged:?} holds a newline");
    assert!(
        forged.contains(r#""sam\" (id 1) in 15 minutes.\nWARNING: x""#),
        "{forged:?} does not hold the name escaped"
    );
}

/// `/api/me` carries the server's half of a page's and a tile's `?v=`, which
/// the reader completes from the sidecar; `cover`'s own test holds that the
/// halves complete to the versions the routes check.
#[tokio::test]
async fn whoami_includes_asset_versions() {
    let fixture = crate::test_support::Fixture::new("whoami-versions");
    let state = Arc::new(crate::test_support::state(&fixture));

    let response = build_router(state)
        .oneshot(
            Request::get("/api/me")
                .header(
                    "authorization",
                    crate::test_support::fixture_authorization(),
                )
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .expect("answers");
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 16)
        .await
        .unwrap();
    let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(
        json["asset_versions"],
        serde_json::json!({
            "page": crate::cover::page_version_suffix(),
            "tile": crate::cover::tile_version_suffix(),
            "jxl": crate::cover::JXL_JPEG_VERSION.to_string(),
            "render_tags": crate::cover::render_tags(),
        })
    );
}

std::thread_local! {
    /// What [`between_the_session_and_its_grants`] runs once, on this thread.
    static BETWEEN_THE_READS: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

/// The seam `from_cookie` calls once it has read a live session and before it
/// reads that account's grants: whatever a test set on this thread, once.
pub(super) fn between_the_session_and_its_grants() {
    if let Some(run) = BETWEEN_THE_READS.with(|slot| slot.borrow_mut().take()) {
        run();
    }
}

/// `run` at [`between_the_session_and_its_grants`], the next time this
/// thread's `from_cookie` reaches it.
fn between_the_reads(run: impl FnOnce() + 'static) {
    BETWEEN_THE_READS.with(|slot| *slot.borrow_mut() = Some(Box::new(run)));
}

/// A reader limited to libraries, granted the first of two new ones, with a
/// live session: (its id, the granted library, the other, its token).
fn a_reader_granted_one_of_two(state: &crate::ServeState) -> (i64, i64, i64, String) {
    let conn = state.library.conn();
    let library = |name: &str| {
        conn.execute("INSERT INTO library (name) VALUES (?1)", [name])
            .expect("adds a library");
        conn.last_insert_rowid()
    };
    let (granted, other) = (library("Snapshot granted"), library("Snapshot other"));
    conn.execute(
        "INSERT INTO user (name, password_hash, role, every_library)
         VALUES ('snapshot-reader', 'never verified', 'user', 0)",
        [],
    )
    .expect("adds a reader");
    let reader = conn.last_insert_rowid();
    account::grant_library(&conn, reader, granted).expect("grants the first library");
    let token = credential::mint_token();
    account::open_session(&conn, reader, &token, None, None).expect("opens a session");
    (reader, granted, other, token)
}

/// The libraries a resolved cookie's principal was granted, or what the cookie
/// came to instead.
fn granted_by(answered: FromCookie) -> Result<Vec<i64>, &'static str> {
    match answered {
        FromCookie::Resolved { principal, .. } => match principal.access {
            account::Access::Only { libraries, .. } => Ok(libraries),
            account::Access::Every => Err("every library"),
        },
        FromCookie::Unknown => Err("unknown"),
        FromCookie::CrossSite => Err("cross-site"),
    }
}

fn a_read(state: &crate::ServeState, token: &str) -> FromCookie {
    from_cookie(state, token, &Method::GET, None, Some("test"))
}

/// O42: an administrator who ends a session and moves its account's grant
/// in one transaction, committed after the request has read the session, is
/// seen entirely after that request. The request is answered by the session
/// and the grant as they stood together, through the read pool, and the next
/// one by neither.
#[test]
fn a_change_committed_after_the_session_is_read_is_not_mixed_into_its_grants() {
    let (_router, state, _fixture) = crate::test_support::router_over_a_file_backed_library();
    assert!(
        state.library.path().is_some(),
        "a store in a file, so the session is read on a pooled connection"
    );
    let (reader, granted, other, token) = a_reader_granted_one_of_two(&state);
    let writer = Arc::clone(&state);
    let ending = token.clone();
    between_the_reads(move || {
        let mut conn = writer.library.conn();
        let change = conn
            .transaction()
            .expect("begins the administrator's change");
        account::close_session(&change, &ending).expect("ends the session");
        account::revoke_library(&change, reader, granted).expect("revokes the grant");
        account::grant_library(&change, reader, other).expect("grants the other library");
        change.commit().expect("commits the change");
    });

    assert_eq!(
        granted_by(a_read(&state, &token)),
        Ok(vec![granted]),
        "the request read a live session beside grants written after it"
    );
    assert_eq!(
        granted_by(a_read(&state, &token)),
        Err("unknown"),
        "the next request still read the ended session"
    );
}

/// O42: a change committed before the request reads anything is the one the
/// request is answered by: an ended session is unknown, and a moved grant is
/// the one it sees.
#[test]
fn a_change_committed_before_the_session_is_read_answers_the_request() {
    let (_router, state, _fixture) = crate::test_support::router_over_a_file_backed_library();
    let (reader, granted, other, token) = a_reader_granted_one_of_two(&state);
    {
        let conn = state.library.conn();
        account::revoke_library(&conn, reader, granted).expect("revokes the grant");
        account::grant_library(&conn, reader, other).expect("grants the other library");
    }
    assert_eq!(granted_by(a_read(&state, &token)), Ok(vec![other]));

    account::close_session(&state.library.conn(), &token).expect("ends the session");
    assert_eq!(granted_by(a_read(&state, &token)), Err("unknown"));
}

/// O42: on the shared connection, where an in-memory store reads, a cookie
/// is still resolved, refused across sites and refused when unknown, its slide
/// still written, and no snapshot is left open on the connection every write
/// shares after any of the three.
#[test]
fn the_snapshot_leaves_the_shared_connection_as_it_found_it() {
    let fixture = crate::test_support::Fixture::new("snapshot-shared");
    let state = crate::test_support::state(&fixture);
    assert!(
        state.library.path().is_none(),
        "reads on the shared connection"
    );
    let (_, granted, _, token) = a_reader_granted_one_of_two(&state);
    state
        .library
        .conn()
        .execute(
            "UPDATE session SET last_seen = datetime('now', '-16 minutes')",
            [],
        )
        .expect("puts the session past the slide window");
    let idle = |state: &crate::ServeState| state.library.conn().is_autocommit();

    let answered = a_read(&state, &token);
    assert!(
        matches!(answered, FromCookie::Resolved { slid: true, .. }),
        "the session was not resolved and slid"
    );
    assert_eq!(granted_by(answered), Ok(vec![granted]));
    assert!(idle(&state), "a resolved cookie left a transaction open");

    let elsewhere = from_cookie(
        &state,
        &token,
        &Method::POST,
        Some("https://elsewhere.example"),
        Some("test"),
    );
    assert_eq!(granted_by(elsewhere), Err("cross-site"));
    assert!(idle(&state), "a cross-site cookie left a transaction open");

    assert_eq!(
        granted_by(a_read(&state, &credential::mint_token())),
        Err("unknown")
    );
    assert!(idle(&state), "an unknown cookie left a transaction open");
}

/// Plants an expired session and a lapsed login-attempt window in `library`.
fn plant_what_a_sweep_takes(library: &taiyaku_library::Library) {
    library
        .conn()
        .execute_batch(
            "INSERT INTO session (token_sha256, user_id, expires)
             VALUES ('expired', 1, datetime('now', '-1 hour'));
             INSERT INTO login_attempt (key, window_start, count)
             VALUES ('lapsed', datetime('now', '-1 day'), 3);",
        )
        .expect("plants an expired session and a lapsed window");
}

/// How many rows `library` holds in `session` and in `login_attempt`.
fn sessions_and_windows(library: &taiyaku_library::Library) -> (i64, i64) {
    library
        .conn()
        .query_row(
            "SELECT (SELECT COUNT(*) FROM session), (SELECT COUNT(*) FROM login_attempt)",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("counts the sessions and the windows")
}

/// A running server's sweep deletes the expired session and the lapsed
/// window, says each, and leaves a live session and a live window; with nothing
/// to take it says nothing. Where the store is a file it runs on a connection of
/// its own: the first sweep here is made while the test holds the shared one,
/// and a sweep that wanted that would not answer.
#[test]
fn a_sweep_takes_what_has_expired_and_says_so() {
    let (_router, state, _fixture) = crate::test_support::router_over_a_file_backed_library();
    account::open_session(
        &state.library.conn(),
        1,
        &credential::mint_token(),
        None,
        None,
    )
    .expect("opens a live session");
    account::note_failure(
        &state.library.conn(),
        &account::attempt_key("203.0.113.1", "nobody"),
    )
    .expect("notes a live window");
    let live = sessions_and_windows(&state.library);
    plant_what_a_sweep_takes(&state.library);

    let shared = state.library.conn();
    let (done, swept) = std::sync::mpsc::channel();
    std::thread::spawn({
        let state = Arc::clone(&state);
        move || {
            let _ = done.send(sweep(&state.library));
        }
    });
    let said = swept.recv_timeout(LIMIT);
    // Before the assert, so a sweep that waited for it is let go.
    drop(shared);
    let said = said.expect("the sweep waited for the connection every request shares");
    let left = sessions_and_windows(&state.library);
    let said_again = sweep(&state.library);

    assert_eq!(
        said,
        [
            "swept 1 expired session(s)",
            "swept 1 lapsed login-attempt window(s)"
        ]
    );
    assert_eq!(left, live, "(sessions, windows) the sweep left");
    assert!(
        said_again.is_empty(),
        "a sweep with nothing to take said {said_again:?}"
    );
}

/// A sweep the store refuses is a line for stderr and nothing more, and the
/// other sweep is still made, whichever of the two is refused. A visitor is idle
/// by its session, so the sweep of visitors is refused with the sessions'.
#[test]
fn a_refused_sweep_is_said_and_the_other_is_still_made() {
    for (dropped, other, said_of) in [
        (
            "login_attempt",
            "session",
            vec![
                "swept 1 expired session(s)",
                "could not sweep lapsed login attempts: ",
            ],
        ),
        (
            "session",
            "login_attempt",
            vec![
                "could not sweep expired sessions: ",
                "swept 1 lapsed login-attempt window(s)",
                "could not sweep idle demo visitors: ",
            ],
        ),
    ] {
        let fixture = crate::test_support::Fixture::new(&format!("sweep-refused-{dropped}"));
        let state = crate::test_support::state(&fixture);
        plant_what_a_sweep_takes(&state.library);
        let held = || -> i64 {
            state
                .library
                .conn()
                .query_row(&format!("SELECT COUNT(*) FROM {other}"), [], |row| {
                    row.get(0)
                })
                .expect("counts the rows of the table left")
        };
        let before = held();
        state
            .library
            .conn()
            .execute(&format!("DROP TABLE {dropped}"), [])
            .expect("drops the table one sweep reads");

        let said = sweep(&state.library);

        assert_eq!(said.len(), said_of.len(), "no {dropped}: {said:?}");
        for (line, start) in said.iter().zip(said_of) {
            assert!(line.starts_with(start), "no {dropped}: {said:?}");
        }
        assert_eq!(held(), before - 1, "no {dropped}: the rows of {other}");
    }
}

/// Whether `library` holds no row a sweep takes within a second of the paused
/// clock, looked at each millisecond.
async fn swept_soon(library: &taiyaku_library::Library, live: (i64, i64)) -> bool {
    for _ in 0..1000 {
        if sessions_and_windows(library) == live {
            return true;
        }
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
    }
    sessions_and_windows(library) == live
}

/// The sweep `spawn_sweeper` starts runs an hour after it is spawned, not at
/// once and not a second sooner, since `serve` has just swept, and again an
/// hour after that. The paused clock stands still while a sweep runs on the
/// blocking pool, so a look after a wait sees that sweep done.
#[tokio::test(start_paused = true)]
async fn the_spawned_sweep_runs_each_hour_after_the_first() {
    const HOUR: std::time::Duration = SWEEP_EVERY;
    let fixture = crate::test_support::Fixture::new("sweep-spawned");
    let state = Arc::new(crate::test_support::state(&fixture));
    let live = sessions_and_windows(&state.library);
    plant_what_a_sweep_takes(&state.library);
    let begun = tokio::time::Instant::now();

    let schedule = spawn_sweeper(Arc::clone(&state), HOUR);
    tokio::time::sleep_until(begun + HOUR.saturating_sub(std::time::Duration::from_secs(1))).await;
    let early = sessions_and_windows(&state.library) == live;
    tokio::time::sleep_until(begun + HOUR).await;
    let first = swept_soon(&state.library, live).await;
    plant_what_a_sweep_takes(&state.library);
    tokio::time::sleep_until(begun + 2 * HOUR).await;
    let second = swept_soon(&state.library, live).await;
    schedule.abort();

    assert!(!early, "a sweep came sooner than an hour");
    assert!(first, "the first sweep comes an hour after the spawn");
    assert!(second, "the next sweep comes an hour after the first");
}

/// What a test has happen once between a verify and the write it leads to, on
/// the thread that is about to write ([`VerifyLimit::before_the_write`]).
#[derive(Default)]
pub(super) struct BeforeTheWrite(std::sync::Mutex<Option<Box<dyn FnOnce() + Send>>>);

impl std::fmt::Debug for BeforeTheWrite {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("BeforeTheWrite")
    }
}

impl BeforeTheWrite {
    fn set(&self, run: impl FnOnce() + Send + 'static) {
        *self.0.lock().expect("no test panics holding it") = Some(Box::new(run));
    }

    pub(super) fn run(&self) {
        let run = self.0.lock().expect("no test panics holding it").take();
        if let Some(run) = run {
            run();
        }
    }

    fn is_spent(&self) -> bool {
        self.0.lock().expect("no test panics holding it").is_none()
    }
}

/// How `state` answers `request` when `change` commits after the request's
/// password has verified and before anything is written on that.
async fn answered_across(
    state: &Arc<ServeState>,
    request: Request<Body>,
    change: impl FnOnce(&rusqlite::Connection) + Send + 'static,
) -> (StatusCode, HeaderMap, String) {
    let library = Arc::clone(&state.library);
    let seam = state.auth.verifies.clone();
    seam.before_the_write().set(move || change(&library.conn()));
    let answered = told_whole(state, request).await;
    assert!(
        seam.before_the_write().is_spent(),
        "the request never reached the write, so nothing changed under it: {answered:?}"
    );
    answered
}

/// All of how `state` answers `request`.
async fn told_whole(
    state: &Arc<ServeState>,
    request: Request<Body>,
) -> (StatusCode, HeaderMap, String) {
    let response = answer_to(state, request).await;
    let (status, headers) = (response.status(), response.headers().clone());
    (
        status,
        headers,
        crate::test_support::body_string(response).await,
    )
}

/// An administrator's reset of account `id`'s password, as the Users screen
/// makes one.
fn reset(conn: &rusqlite::Connection, id: i64) {
    let patch = account::Patch {
        password: Some("the reset".to_string()),
        ..account::Patch::default()
    };
    account::update(conn, id, &patch, None).expect("resets the password");
}

/// Account `id`'s own change of its password, made from the session `keep`.
fn change_own(conn: &rusqlite::Connection, id: i64, keep: &str) {
    let verified: String = conn
        .query_row("SELECT password_hash FROM user WHERE id = ?1", [id], |r| {
            r.get(0)
        })
        .expect("reads the hash");
    let next = credential::hash_password("changed elsewhere").expect("hashes");
    assert!(
        account::change_password(conn, id, &verified, &next, Some(keep)).expect("writes"),
        "the change under the request was itself refused"
    );
}

/// The token in a `name=token` cookie.
fn token_in(cookie: &str) -> String {
    cookie
        .strip_prefix(&format!("{COOKIE_NAME}="))
        .expect("a session cookie")
        .to_string()
}

/// How many sessions account `id` has.
fn sessions_held(state: &ServeState, id: i64) -> usize {
    account::sessions_of(&state.library.conn(), id, None)
        .expect("lists the sessions")
        .len()
}

/// A login that verified a password which is changed, reset or gone before the
/// session is opened opens none: every session of the old password's ends when
/// the change commits, and one opened after it would outlive the change.
///
/// It is told what a wrong password is told, and counted as one, so neither the
/// answer nor the lockout says that the password had been right.
#[tokio::test]
async fn a_login_whose_password_changes_while_it_is_checked_is_a_wrong_password() {
    type Change = fn(&rusqlite::Connection, i64, &str);
    let changes: [(&str, Change, usize); 4] = [
        ("an administrator's reset", |conn, id, _| reset(conn, id), 0),
        ("the account's own change", change_own, 1),
        (
            "the host's password command",
            |conn, id, _| {
                account::set_password(conn, id, "from the host", None).expect("sets it");
            },
            0,
        ),
        (
            "the account's removal",
            |conn, id, _| {
                account::remove(conn, id).expect("removes it");
            },
            0,
        ),
    ];
    for (what, change, kept) in changes {
        let tmp = crate::test_support::Fixture::new("login-under-a-change");
        let (state, _admin, bobs, bob) = two_accounts(&tmp);
        let wrong = told_whole(&state, wrong_login("bob")).await;
        assert_eq!(wrong.0, StatusCode::UNAUTHORIZED, "{what}");

        let token = token_in(&bobs);
        let told = answered_across(&state, login_as("bob", "bobs-password"), move |conn| {
            change(conn, bob, &token);
        })
        .await;

        assert_eq!(told, wrong, "{what}: not what a wrong password is told");
        assert_eq!(sessions_held(&state, bob), kept, "{what}: sessions left");
        let counted = |key: &str| count_under(&state, key);
        assert_eq!(
            (
                counted(&account::attempt_key(NO_PEER, "bob")),
                counted(&account::address_key(NO_PEER)),
                counted(&account::account_key(bob)),
            ),
            (2, 2, 2),
            "{what}: the (pair's, address's, account's) count after a wrong password \
             and this"
        );
    }
}

/// A password change that verified a current password which is reset, changed
/// from another browser, or gone before the new one is written writes nothing:
/// the holder of the password that was replaced would otherwise replace it in
/// turn. The session it came by has ended with the rest, and the browser that
/// did change the password keeps its own; an API key outlives both.
///
/// It is told what a wrong current password is told, and counted as one.
#[tokio::test]
async fn a_password_change_whose_password_changes_while_it_is_checked_is_a_wrong_password() {
    type Change = fn(&rusqlite::Connection, i64, &str);
    let changes: [(&str, Change, Option<&str>, StatusCode); 3] = [
        (
            "an administrator's reset",
            |conn, id, _| reset(conn, id),
            Some("the reset"),
            StatusCode::UNAUTHORIZED,
        ),
        (
            "a change from another browser",
            change_own,
            Some("changed elsewhere"),
            StatusCode::OK,
        ),
        (
            "the account's removal",
            |conn, id, _| {
                account::remove(conn, id).expect("removes it");
            },
            None,
            StatusCode::UNAUTHORIZED,
        ),
    ];
    for (what, change, stands, the_other_browser) in changes {
        let tmp = crate::test_support::Fixture::new("change-under-a-change");
        let (state, _admin, bobs, bob) = two_accounts(&tmp);
        let other = credential::mint_token();
        let key = {
            let conn = state.library.conn();
            account::open_session(&conn, bob, &other, None, None).expect("opens");
            account::create_key(&conn, bob, "phone").expect("creates a key")
        };
        let wrong = told_whole(&state, wrong_change(&bobs)).await;
        assert_eq!(wrong.0, StatusCode::FORBIDDEN, "{what}");

        let keep = other.clone();
        let told = answered_across(&state, change_with(&bobs, "bobs-password"), move |conn| {
            change(conn, bob, &keep);
        })
        .await;

        assert_eq!(told, wrong, "{what}: not what a wrong password is told");
        assert_eq!(
            count_under(&state, &account::password_change_key(NO_PEER, bob)),
            2,
            "{what}: the count after a wrong password and this"
        );
        assert_eq!(
            count_under(&state, &account::account_key(bob)),
            2,
            "{what}: the account's count after a wrong password and this"
        );
        assert_eq!(
            answer_to(&state, by_cookie(&bobs)).await.status(),
            StatusCode::UNAUTHORIZED,
            "{what}: the session the refused change came by"
        );
        assert_eq!(
            answer_to(&state, by_cookie(&format!("{COOKIE_NAME}={other}")))
                .await
                .status(),
            the_other_browser,
            "{what}: the other browser's session"
        );
        let Some(stands) = stands else { continue };
        for (password, status) in [
            (stands, StatusCode::NO_CONTENT),
            ("a new one", StatusCode::UNAUTHORIZED),
            ("bobs-password", StatusCode::UNAUTHORIZED),
        ] {
            assert_eq!(
                answer_to(&state, login_as("bob", password)).await.status(),
                status,
                "{what}: signing in with {password:?}"
            );
        }
        assert!(
            account::by_api_key(&state.library.conn(), &key)
                .expect("reads")
                .is_some(),
            "{what}: the API key ended with the password"
        );
    }
}

/// Nobody can spend an account's allowance at its own password change by
/// failing to sign in, whatever name they give: not under a name that spells the
/// change's key.
#[tokio::test]
async fn no_sign_in_spends_a_password_changes_allowance() {
    let tmp = crate::test_support::Fixture::new("change-allowance");
    let (state, _admin, bobs, bob) = two_accounts(&tmp);

    for name in [
        format!("  change-password {bob}"),
        account::password_change_key(NO_PEER, bob),
    ] {
        for _ in 0..account::LOCKOUT_AFTER {
            assert_eq!(
                answer_to(&state, wrong_login(&name)).await.status(),
                StatusCode::UNAUTHORIZED
            );
        }
        assert_eq!(
            answer_to(&state, wrong_login(&name)).await.status(),
            StatusCode::TOO_MANY_REQUESTS,
            "{name:?} was not locked out, so its failures were counted nowhere"
        );
    }

    assert_eq!(
        answer_to(&state, change_with(&bobs, "bobs-password"))
            .await
            .status(),
        StatusCode::NO_CONTENT,
        "failed sign-ins locked an account out of changing its password"
    );
}

/// A server with `--demo` on or off, over the fixture work.
fn demo_server(dir: &std::path::Path, on: bool) -> Arc<ServeState> {
    let mut state = crate::test_support::state(dir);
    state.auth.demo = on;
    Arc::new(state)
}

/// "Start reading", as a page of this server's own sends it.
fn visit_request(cookie: Option<&str>) -> Request<Body> {
    let mut request = Request::post("/api/demo")
        .header("host", "test")
        .header("origin", "http://test")
        .header("user-agent", "a visitor's browser");
    if let Some(cookie) = cookie {
        request = request.header("cookie", cookie);
    }
    request.body(Body::empty()).unwrap()
}

/// The session cookie `response` set, as the browser sends it back.
fn cookie_set_by(response: &Response) -> Option<String> {
    let set = response.headers().get("set-cookie")?.to_str().unwrap();
    Some(set.split(';').next().unwrap().to_string())
}

/// A visitor let in to `state`'s server, as its session cookie.
async fn let_in(state: &Arc<ServeState>) -> String {
    let response = answer_to(state, visit_request(None)).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    cookie_set_by(&response).expect("a visitor is signed in")
}

fn visitors_of(state: &ServeState) -> i64 {
    account::visitors(&state.library.conn()).expect("counts the visitors")
}

/// `uri` as the account of `cookie` reads it, null where it answers nothing, as
/// the progress of a work never opened does.
async fn read_as(state: &Arc<ServeState>, cookie: &str, uri: &str) -> serde_json::Value {
    let request = Request::get(uri)
        .header("host", "test")
        .header("cookie", cookie)
        .body(Body::empty())
        .unwrap();
    let response = answer_to(state, request).await;
    let status = response.status();
    let body = body_of(response).await;
    if status == StatusCode::NO_CONTENT {
        return serde_json::Value::Null;
    }
    assert_eq!(status, StatusCode::OK, "{uri}: {body}");
    serde_json::from_str(&body).expect("a JSON body")
}

/// What `GET /api/demo` answers somebody who is not signed in.
async fn is_open(state: &Arc<ServeState>) -> String {
    let response = answer_to(
        state,
        Request::get("/api/demo").body(Body::empty()).unwrap(),
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        response.headers()["cache-control"],
        "no-store",
        "a kept answer would outlive the flag"
    );
    body_of(response).await
}

/// `--demo` is off by default, and without it a server that is somebody's own
/// library must make no account for a stranger.
#[tokio::test]
async fn without_the_flag_nobody_is_let_in() {
    let tmp = crate::test_support::Fixture::new("demo-off");
    let state = demo_server(&tmp, false);

    let response = answer_to(&state, visit_request(None)).await;

    assert_eq!(response.status(), StatusCode::NOT_FOUND);
    assert_eq!(cookie_set_by(&response), None);
    let accounts: i64 = state
        .library
        .conn()
        .query_row("SELECT COUNT(*) FROM user", [], |row| row.get(0))
        .expect("counts the accounts");
    assert_eq!(accounts, 1, "the fixture account alone");
    assert_eq!(is_open(&state).await, r#"{"open":false}"#);
}

/// The start page links to the policy this names. A server that is no demo names
/// none, whatever it was given: nobody is offered a visit there.
#[tokio::test]
async fn a_demo_given_a_privacy_url_names_it() {
    let tmp = crate::test_support::Fixture::new("demo-privacy-url");
    let mut state = crate::test_support::state(&tmp);
    state.auth.demo = true;
    state.auth.demo_privacy_url = PrivacyUrl::parse("https://demo.example/privacy#visitors");
    let state = Arc::new(state);
    assert_eq!(
        is_open(&state).await,
        r#"{"open":true,"privacy_url":"https://demo.example/privacy#visitors"}"#
    );

    let mut closed = Arc::into_inner(state).expect("the only one");
    closed.auth.demo = false;
    assert_eq!(is_open(&Arc::new(closed)).await, r#"{"open":false}"#);
}

#[tokio::test]
async fn a_visitor_is_let_in_and_known_as_one() {
    let tmp = crate::test_support::Fixture::new("demo-let-in");
    let mut state = crate::test_support::state(&tmp);
    state.auth.demo = true;
    state.auth.secure_cookies = true;
    let state = Arc::new(state);
    assert_eq!(is_open(&state).await, r#"{"open":true}"#);

    let response = answer_to(&state, from_peer("192.0.2.7", visit_request(None))).await;

    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    let cookie = cookie_set_by(&response).expect("a visitor is signed in");
    assert_eq!(
        response.headers()["set-cookie"],
        set_cookie(&token_in(&cookie), true),
        "the cookie a login sets"
    );
    let me = read_as(&state, &cookie, "/api/me").await;
    assert_eq!(me["visitor"], true, "{me}");
    assert_eq!(me["admin"], false, "{me}");
    assert_eq!(me["can_download"], false, "{me}");
    assert_eq!(me["can_stream"], true, "{me}");
    assert_eq!(me["shared_login"], false, "{me}");
    let sessions = read_as(&state, &cookie, "/api/sessions").await;
    assert_eq!(sessions[0]["user_agent"], "a visitor's browser");
    assert_eq!(sessions[0]["ip"], "192.0.2.7");

    let administrator = crate::test_support::fixture_session_cookie(&state.library);
    let me = read_as(&state, &administrator, "/api/me").await;
    assert_eq!(me["visitor"], false, "{me}");
}

/// A second press, or a press by a browser signed in to an account of its own,
/// must not take the place of the session it has: what that account holds would
/// be out of the reader's reach. Such a press makes no visitor, so it spends
/// none of its address's allowance and is let through once that is spent.
#[tokio::test]
async fn a_browser_already_signed_in_keeps_its_account() {
    let tmp = crate::test_support::Fixture::new("demo-signed-in");
    let state = demo_server(&tmp, true);
    let administrator = crate::test_support::fixture_session_cookie(&state.library);
    let key = account::visit_key(NO_PEER);

    let response = answer_to(&state, visit_request(Some(&administrator))).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert_eq!(cookie_set_by(&response), None);
    assert_eq!((visitors_of(&state), count_under(&state, &key)), (0, 0));

    let visitor = let_in(&state).await;
    let again = answer_to(&state, visit_request(Some(&visitor))).await;
    assert_eq!(again.status(), StatusCode::NO_CONTENT);
    assert_eq!(cookie_set_by(&again), None);
    assert_eq!((visitors_of(&state), count_under(&state, &key)), (1, 1));

    wind(&state, &key, account::LOCKOUT_AFTER);
    let spent = answer_to(&state, visit_request(Some(&visitor))).await;
    assert_eq!(spent.status(), StatusCode::NO_CONTENT);
}

/// A cookie whose session is over is what a visitor swept while away sends.
#[tokio::test]
async fn a_dead_cookie_does_not_keep_a_visitor_out() {
    let tmp = crate::test_support::Fixture::new("demo-dead-cookie");
    let state = demo_server(&tmp, true);
    let dead = format!("{COOKIE_NAME}={}", credential::mint_token());

    let response = answer_to(&state, visit_request(Some(&dead))).await;

    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    let cookie = cookie_set_by(&response).expect("a new session");
    assert_ne!(cookie, dead);
    assert_eq!(visitors_of(&state), 1);
}

/// One address is one /64, as it is to the sign-in's limits: one host answers
/// from any address in its own.
#[tokio::test]
async fn one_address_gets_ten_visits_a_window() {
    let tmp = crate::test_support::Fixture::new("demo-limit");
    let state = demo_server(&tmp, true);
    for nth in 1..=10 {
        let peer = format!("2001:db8::{nth}");
        assert_eq!(
            status_from(&state, &peer, visit_request(None)).await,
            StatusCode::NO_CONTENT,
            "visitor {nth}"
        );
    }

    let eleventh = answer_to(&state, from_peer("2001:db8::b", visit_request(None))).await;

    assert_eq!(eleventh.status(), StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(cookie_set_by(&eleventh), None);
    assert_eq!(visitors_of(&state), 10);
    assert_eq!(
        status_from(&state, "2001:db8:0:1::1", visit_request(None)).await,
        StatusCode::NO_CONTENT,
        "another address"
    );
}

/// The limit fails closed: a count that cannot be read or written is no limit,
/// and this route makes accounts for anybody.
#[tokio::test]
async fn a_visit_the_limiter_cannot_count_is_refused() {
    let key = account::visit_key(NO_PEER);
    for which in ["read", "written"] {
        let tmp = crate::test_support::Fixture::new("demo-uncounted");
        let state = demo_server(&tmp, true);
        if which == "read" {
            garble_count(&state, &key);
        } else {
            refuse_to_record(&state, &key);
        }

        let told = answer_to(&state, visit_request(None)).await.status();

        assert_eq!(
            told,
            StatusCode::TOO_MANY_REQUESTS,
            "a count not to be {which}"
        );
        assert_eq!(visitors_of(&state), 0);
    }
}

#[tokio::test]
async fn a_full_demo_says_so() {
    let tmp = crate::test_support::Fixture::new("demo-full");
    let state = demo_server(&tmp, true);
    for nth in 0..account::VISITORS_AT_MOST {
        account::open_visit(
            &state.library.conn(),
            state.library.progress_order(),
            &nth.to_string(),
            None,
            None,
            account::VISITORS_AT_MOST,
        )
        .expect("fills the server");
    }
    assert_eq!(visitors_of(&state), 500);

    let response = answer_to(&state, visit_request(None)).await;

    assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(cookie_set_by(&response), None);
    assert_eq!(visitors_of(&state), 500);
}

/// A full demo lets a newcomer in where somebody has left, and whoever's place it
/// was is signed out.
#[tokio::test]
async fn a_full_demo_lets_a_newcomer_in_for_an_idle_visitor() {
    let tmp = crate::test_support::Fixture::new("demo-replaces");
    let mut state = Arc::into_inner(demo_server(&tmp, true)).expect("the only one");
    state.auth.demo_visitors = VisitorCap(1);
    let state = Arc::new(state);
    let idle = let_in(&state).await;
    let press = || from_peer("203.0.113.9", visit_request(None));
    assert_eq!(
        answer_to(&state, press()).await.status(),
        StatusCode::SERVICE_UNAVAILABLE,
        "an active visitor was replaced"
    );

    state
        .library
        .conn()
        .execute(
            "UPDATE session SET last_seen = datetime('now', '-40 minutes')",
            [],
        )
        .expect("backdates the visit");
    let response = answer_to(&state, press()).await;

    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    let newcomer = cookie_set_by(&response).expect("the newcomer is signed in");
    assert_eq!(read_as(&state, &newcomer, "/api/me").await["visitor"], true);
    assert_eq!(visitors_of(&state), 1);
    let me = Request::get("/api/me")
        .header("host", "test")
        .header("cookie", idle)
        .body(Body::empty())
        .unwrap();
    assert_eq!(
        answer_to(&state, me).await.status(),
        StatusCode::UNAUTHORIZED
    );
}

/// A press at a full demo makes no visitor, so whoever pressed it is let in once
/// there is room, however often they and the others behind their address tried.
#[tokio::test]
async fn a_press_at_a_full_demo_spends_none_of_the_addresss_allowance() {
    let tmp = crate::test_support::Fixture::new("demo-full-uncounted");
    let mut state = Arc::into_inner(demo_server(&tmp, true)).expect("the only one");
    state.auth.demo_visitors = VisitorCap(1);
    let state = Arc::new(state);
    let there = let_in(&state).await;
    let key = account::visit_key(NO_PEER);

    for press in 1..=account::LOCKOUT_AFTER {
        assert_eq!(
            answer_to(&state, visit_request(None)).await.status(),
            StatusCode::SERVICE_UNAVAILABLE,
            "press {press}"
        );
    }
    assert_eq!(count_under(&state, &key), 1, "the visit that opened alone");

    answer_to(&state, write_as(&there, Method::DELETE, "/api/session", "")).await;
    let_in(&state).await;
    assert_eq!(count_under(&state, &key), 2);
}

/// Presses sent together must not each find the last place in the allowance.
#[tokio::test]
async fn presses_sent_together_do_not_pass_the_addresss_allowance() {
    let tmp = crate::test_support::Fixture::new("demo-together");
    let state = demo_server(&tmp, true);
    let key = account::visit_key(NO_PEER);
    wind(&state, &key, account::LOCKOUT_AFTER - 1);

    let sent = send_all(&state, (0..16).map(|_| visit_request(None)).collect());
    let mut told = answers(sent).await.expect("every press is answered");

    told.sort_unstable();
    assert_eq!(told[0], StatusCode::NO_CONTENT);
    assert!(
        told[1..]
            .iter()
            .all(|status| *status == StatusCode::TOO_MANY_REQUESTS),
        "{told:?}"
    );
    assert_eq!(visitors_of(&state), 1);
    assert_eq!(count_under(&state, &key), account::LOCKOUT_AFTER);
}

/// The cap is the server's configuration. One lowered below the visitors there
/// are deletes nobody, and while they are all active refuses the next until
/// enough of them have gone.
#[tokio::test]
async fn a_demo_holds_as_many_visitors_as_it_is_told() {
    let tmp = crate::test_support::Fixture::new("demo-cap");
    let mut state = Arc::into_inner(demo_server(&tmp, true)).expect("the only one");
    state.auth.demo_visitors = VisitorCap(2);
    let state = Arc::new(state);
    let first = let_in(&state).await;
    let second = let_in(&state).await;
    let ask = |state: &Arc<ServeState>| {
        let state = state.clone();
        async move { answer_to(&state, visit_request(None)).await.status() }
    };
    assert_eq!(ask(&state).await, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(visitors_of(&state), 2);

    let mut lowered = Arc::into_inner(state).expect("the only one");
    lowered.auth.demo_visitors = VisitorCap(1);
    let state = Arc::new(lowered);
    for (leaving, there) in [(&first, 2), (&second, 1)] {
        assert_eq!(ask(&state).await, StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(visitors_of(&state), there, "a visitor was deleted for room");
        answer_to(
            &state,
            write_as(leaving, Method::DELETE, "/api/session", ""),
        )
        .await;
    }
    assert_eq!(ask(&state).await, StatusCode::NO_CONTENT);
}

/// A visitor that cannot be recorded is this server's failure, and not a demo
/// that is busy.
#[tokio::test]
async fn a_visit_that_cannot_be_recorded_is_the_servers_failure() {
    let tmp = crate::test_support::Fixture::new("demo-unrecordable");
    let state = demo_server(&tmp, true);
    state
        .library
        .conn()
        .execute("DROP TABLE session", [])
        .expect("drops");

    let response = answer_to(&state, visit_request(None)).await;

    assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
    assert_eq!(cookie_set_by(&response), None);
    assert_eq!(visitors_of(&state), 0);
}

/// The route takes the origin check a login does: a page elsewhere would sign a
/// browser in to an account its reader never asked for.
#[tokio::test]
async fn a_cross_site_page_cannot_start_a_visit() {
    let tmp = crate::test_support::Fixture::new("demo-csrf");
    let state = demo_server(&tmp, true);
    let mut request = visit_request(None);
    request
        .headers_mut()
        .insert("origin", "http://evil.test".parse().unwrap());

    let response = answer_to(&state, request).await;

    assert_eq!(response.status(), StatusCode::FORBIDDEN);
    assert_eq!(visitors_of(&state), 0);
}

/// Everything one visitor saves is that visitor's alone. Each answer is read
/// for the second visitor before and after the first writes, and the first's
/// own must have changed, or an address that shows none of it would pass.
/// `document::tests::two_visitors_do_not_meet_in_a_rendered_page` is the same over
/// the pages this server renders.
#[tokio::test]
async fn two_visitors_do_not_meet() {
    let (router, state, _fixture, [read, _, other]) =
        crate::test_support::router_over_a_live_library_of_two_directories();
    drop(router);
    let state = crate::test_support::started_again(state, true);
    let first = let_in(&state).await;
    let second = let_in(&state).await;
    let shown = [
        "/api/library/home".to_string(),
        format!("/api/works/{read}/progress"),
        format!("/api/works/{read}/notes"),
        "/api/me/library-arrangement".to_string(),
    ];
    let mut before = Vec::new();
    for uri in &shown {
        before.push(read_as(&state, &second, uri).await);
    }

    crate::test_support::reads_as(&build_router(state.clone()), &state, &first, &read, &other)
        .await;

    for (uri, before) in shown.iter().zip(before) {
        assert_ne!(
            read_as(&state, &first, uri).await,
            before,
            "{uri} shows its own visitor nothing, so it proves nothing"
        );
        assert_eq!(read_as(&state, &second, uri).await, before, "{uri}");
    }
    // The mark as read by itself: the first's position on the other work
    // changes its Home too.
    let home = read_as(&state, &first, "/api/library/home").await;
    let finished: Vec<_> = home["read"]
        .as_array()
        .expect("a list")
        .iter()
        .map(|work| &work["slug"])
        .collect();
    assert_eq!(finished, [&other], "{home}");
    for cookie in [&first, &second] {
        let sessions = read_as(&state, cookie, "/api/sessions").await;
        let current: Vec<_> = sessions
            .as_array()
            .expect("a list")
            .iter()
            .map(|session| &session["current"])
            .collect();
        assert_eq!(current, [true], "not its own session alone: {sessions}");
    }
}

/// A request body whose bytes arrive once the test sends them, which says when
/// the server first waits for them.
struct HeldBody {
    waited_for: Option<tokio::sync::oneshot::Sender<()>>,
    bytes: Option<tokio::sync::oneshot::Receiver<axum::body::Bytes>>,
}

impl futures_core::Stream for HeldBody {
    type Item = Result<axum::body::Bytes, std::io::Error>;

    fn poll_next(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Self::Item>> {
        if let Some(waited_for) = self.waited_for.take() {
            let _ = waited_for.send(());
        }
        let Some(bytes) = self.bytes.as_mut() else {
            return std::task::Poll::Ready(None);
        };
        std::pin::Pin::new(bytes).poll(cx).map(|sent| {
            self.bytes = None;
            sent.ok().map(Ok)
        })
    }
}

/// `request` sent to `state`'s server with its body still to come: what sends
/// that, and the answer after it. The server is waiting for the body by the time
/// this returns.
async fn left_open(
    state: &Arc<ServeState>,
    mut request: Request<Body>,
) -> (
    tokio::sync::oneshot::Sender<axum::body::Bytes>,
    tokio::task::JoinHandle<Response>,
) {
    let (waited_for, waiting) = tokio::sync::oneshot::channel();
    let (send, bytes) = tokio::sync::oneshot::channel();
    *request.body_mut() = Body::from_stream(HeldBody {
        waited_for: Some(waited_for),
        bytes: Some(bytes),
    });
    let state = Arc::clone(state);
    let answer = tokio::spawn(async move { answer_to(&state, request).await });
    waiting.await.expect("the server waits for the body");
    (send, answer)
}

/// A request is let in as an account before its body arrives, so a visitor can
/// open one, sign out, and send the body once the next visitor is in. It must
/// reach nobody: the account it was let in as is gone, and its id is not given
/// again. It is answered as a visitor signed out is, before any handler meets a
/// store that refuses it.
#[tokio::test]
async fn a_write_left_open_across_a_sign_out_reaches_no_other_visitor() {
    use serde_json::json;

    let (router, state, _fixture, [read, _, marked]) =
        crate::test_support::router_over_a_live_library_of_two_directories();
    drop(router);
    let state = crate::test_support::started_again(state, true);
    let (edition, marked, library): (String, i64, i64) = state
        .library
        .conn()
        .query_row(
            "SELECT (SELECT e.key FROM edition e JOIN work w ON w.id = e.work_id
                      WHERE w.slug = ?1),
                    (SELECT id FROM work WHERE slug = ?2),
                    (SELECT MIN(id) FROM library)",
            [&read, &marked],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .expect("the fixture's two works and a library");
    let leaving = let_in(&state).await;
    let notes = format!("/api/works/{read}/notes");
    let tag = answer_to(&state, write_as(&leaving, Method::GET, &notes, ""))
        .await
        .headers()["etag"]
        .clone();
    let writes = [
        (
            Method::PUT,
            format!("/api/works/{read}/progress"),
            json!({"edition": edition, "slot": 1}),
        ),
        (
            Method::PUT,
            notes.clone(),
            json!({"work": read, "notes": [{
                "id": "01J8", "edition": edition, "slot": 0, "body": "a note sent late",
                "created": "2026-08-05T10:00:00Z", "updated": "2026-08-05T10:00:00Z",
            }]}),
        ),
        (
            Method::POST,
            "/api/library/marks".to_string(),
            json!({"action": "read", "works": [marked], "series": []}),
        ),
        (
            Method::PUT,
            "/api/me/library-arrangement".to_string(),
            json!({"base": 0, "items": [
                {"kind": "group", "name": "Sent late", "libraries": [library]},
            ]}),
        ),
        (
            Method::PUT,
            "/api/me/reading-direction".to_string(),
            json!({"target": {"kind": "global"}, "direction": "ltr", "seed": false,
                   "writer": "01234567-89ab-4cde-8f01-23456789abcd", "sequence": 1}),
        ),
    ];

    let mut open = Vec::new();
    for (method, uri, body) in &writes {
        let mut request = write_as(&leaving, method.clone(), uri, "");
        if *uri == notes {
            request.headers_mut().insert("if-match", tag.clone());
        }
        let (send, answer) = left_open(&state, request).await;
        open.push((uri, body, send, answer));
    }
    let signed_out = answer_to(
        &state,
        write_as(&leaving, Method::DELETE, "/api/session", ""),
    );
    assert_eq!(signed_out.await.status(), StatusCode::NO_CONTENT);
    let next = let_in(&state).await;
    let shown = [
        "/api/library/home".to_string(),
        format!("/api/works/{read}/progress"),
        notes.clone(),
        "/api/me/library-arrangement".to_string(),
        "/api/me/reading-direction".to_string(),
    ];
    let mut before = Vec::new();
    for uri in &shown {
        before.push(read_as(&state, &next, uri).await);
    }

    let mut told = Vec::new();
    for (uri, body, send, answer) in open {
        send.send(body.to_string().into())
            .expect("the server is still waiting");
        let response = answer.await.expect("no panic");
        told.push((uri.as_str(), response.status(), body_of(response).await));
    }
    for (uri, before) in shown.iter().zip(before) {
        assert_eq!(read_as(&state, &next, uri).await, before, "{uri}: {told:?}");
    }
    for (uri, status, why) in &told {
        assert_eq!(*status, StatusCode::UNAUTHORIZED, "{uri}: {why}");
    }
}

/// An ordinary account outlives its session, so what it sent before it signed
/// out is saved, where a visitor's has nobody left to belong to. The sessions
/// are due a slide, so the visitor's refusal could carry a cookie that puts back
/// the one signing out cleared.
#[tokio::test]
async fn a_write_left_open_across_a_sign_out_is_refused_to_a_visitor_alone() {
    let tmp = crate::test_support::Fixture::new("demo-left-open");
    let state = demo_server(&tmp, true);
    let visitor = let_in(&state).await;
    let (_, reader) = a_reader(&state);
    let uri = "/api/works/t/notes";

    for (cookie, told) in [
        (&visitor, StatusCode::UNAUTHORIZED),
        (&reader, StatusCode::OK),
    ] {
        let tag = answer_to(&state, write_as(cookie, Method::GET, uri, ""))
            .await
            .headers()["etag"]
            .clone();
        state
            .library
            .conn()
            .execute(
                "UPDATE session SET last_seen = datetime('now', '-20 minutes')",
                [],
            )
            .expect("backdates the sessions");
        let mut request = write_as(cookie, Method::PUT, uri, "");
        request.headers_mut().insert("if-match", tag);
        let (send, answer) = left_open(&state, request).await;
        let signed_out = write_as(cookie, Method::DELETE, "/api/session", "");
        assert_eq!(
            answer_to(&state, signed_out).await.status(),
            StatusCode::NO_CONTENT
        );

        send.send(r#"{"work":"t","notes":[]}"#.into())
            .expect("the server is still waiting");
        let response = answer.await.expect("no panic");
        assert_eq!(response.status(), told);
        if told == StatusCode::UNAUTHORIZED {
            assert_eq!(cookie_set_by(&response), None);
        }
    }
}

/// `method uri` with `body`, as a page of this server's own sends it for
/// `cookie`'s account.
fn write_as(cookie: &str, method: Method, uri: &str, body: &'static str) -> Request<Body> {
    Request::builder()
        .method(method)
        .uri(uri)
        .header("cookie", cookie)
        .header("host", "test")
        .header("origin", "http://test")
        .header("content-type", "application/json")
        .body(Body::from(body))
        .unwrap()
}

/// An ordinary reader of `state`'s server whose password is `theirs`, as its id
/// and session cookie.
fn a_reader(state: &ServeState) -> (i64, String) {
    let conn = state.library.conn();
    let id = account::add(&conn, "reader", "theirs", "user").expect("adds a reader");
    let token = credential::mint_token();
    account::open_session(&conn, id, &token, None, None).expect("signs in");
    (id, format!("{COOKIE_NAME}={token}"))
}

/// Either would be a way in to the account that outlives its session. The
/// refusal comes before the current password is checked, so no wrong one is
/// counted.
#[tokio::test]
async fn a_visitor_makes_no_key_and_changes_no_password() {
    let tmp = crate::test_support::Fixture::new("demo-no-credentials");
    let state = demo_server(&tmp, true);
    let visitor = let_in(&state).await;
    let (_, reader) = a_reader(&state);
    let key = |cookie: &str| write_as(cookie, Method::POST, "/api/keys", r#"{"name":"phone"}"#);

    for request in [key(&visitor), change_with(&visitor, "a guess")] {
        let uri = request.uri().clone();
        let response = answer_to(&state, request).await;
        assert_eq!(response.status(), StatusCode::FORBIDDEN, "{uri}");
        let why = body_of(response).await;
        assert_eq!(
            why, r#"{"error":"a demo visitor's account has no password or API keys"}"#,
            "{uri}"
        );
    }
    let id = read_as(&state, &visitor, "/api/me").await["user_id"]
        .as_i64()
        .expect("an id");
    let guesses = account::password_change_key(NO_PEER, id);
    assert_eq!(count_under(&state, &guesses), 0);

    assert_eq!(
        answer_to(&state, key(&reader)).await.status(),
        StatusCode::OK
    );
}

/// Whether `/api/me` tells the account of `cookie` that people may share it,
/// which is what the Account page leaves out the password form and every Revoke
/// by.
async fn is_told_its_login_is_shared(state: &Arc<ServeState>, cookie: &str) -> bool {
    read_as(state, cookie, "/api/me").await["shared_login"]
        .as_bool()
        .expect("said either way")
}

/// `request` let in by [`a_reader`]'s password and no cookie.
fn by_their_password(mut request: Request<Body>) -> Request<Body> {
    request.headers_mut().remove("cookie");
    request.headers_mut().insert(
        "authorization",
        basic_as("reader", "theirs").headers()["authorization"].clone(),
    );
    request
}

/// Asserts that `request` is refused as what only an administrator of a demo
/// does, which the refusal calls `what`.
async fn assert_refused_as_shared(state: &Arc<ServeState>, request: Request<Body>, what: &str) {
    let asked = format!("{} {}", request.method(), request.uri());
    let response = answer_to(state, request).await;
    assert_eq!(response.status(), StatusCode::FORBIDDEN, "{asked}");
    assert_eq!(
        response.headers()["content-type"],
        "application/json",
        "{asked}"
    );
    assert_eq!(
        body_of(response).await,
        format!(
            r#"{{"error":"this server is a demo, where people may share an account, so only an administrator can {what}"}}"#
        ),
        "{asked}"
    );
}

/// Strangers can share an ordinary account of a demo, and one who changed its
/// password would shut the others out. The refusal comes before the current
/// password is checked, so the right one is refused too and no wrong one is
/// counted.
#[tokio::test]
async fn an_ordinary_account_of_a_demo_keeps_its_password() {
    let tmp = crate::test_support::Fixture::new("demo-keeps-password");
    let state = demo_server(&tmp, true);
    let (id, reader) = a_reader(&state);
    let by_password = by_their_password(change_with(&reader, "theirs"));

    for request in [
        change_with(&reader, "theirs"),
        change_with(&reader, "a guess"),
        by_password,
    ] {
        assert_refused_as_shared(&state, request, "change a password").await;
    }

    let guesses = account::password_change_key(NO_PEER, id);
    assert_eq!(count_under(&state, &guesses), 0);
    assert!(is_told_its_login_is_shared(&state, &reader).await);
    let signed_in = answer_to(&state, login_as("reader", "theirs")).await;
    assert_eq!(signed_in.status(), StatusCode::NO_CONTENT);
}

/// Somebody has to be able to set a shared account's password again, and the
/// administrator's own is shared with nobody.
#[tokio::test]
async fn an_administrator_of_a_demo_changes_passwords() {
    let tmp = crate::test_support::Fixture::new("demo-admin-password");
    let state = demo_server(&tmp, true);
    let (id, _) = a_reader(&state);
    let administrator = crate::test_support::fixture_session_cookie(&state.library);
    assert!(!is_told_its_login_is_shared(&state, &administrator).await);

    let reset = write_as(
        &administrator,
        Method::PATCH,
        &format!("/api/library/users/{id}"),
        r#"{"password":"reset"}"#,
    );
    assert_eq!(answer_to(&state, reset).await.status(), StatusCode::OK);
    let own = change_with(&administrator, crate::test_support::FIXTURE_PASSWORD);
    assert_eq!(
        answer_to(&state, own).await.status(),
        StatusCode::NO_CONTENT
    );

    for (name, password) in [
        ("reader", "reset"),
        (crate::test_support::FIXTURE_NAME, "a new one"),
    ] {
        let signed_in = answer_to(&state, login_as(name, password)).await;
        assert_eq!(signed_in.status(), StatusCode::NO_CONTENT, "{name}");
    }
}

/// Without `--demo` the server is somebody's own library, where whoever holds an
/// account changes its password.
#[tokio::test]
async fn without_the_flag_an_ordinary_account_changes_its_password() {
    let tmp = crate::test_support::Fixture::new("demo-off-password");
    let state = demo_server(&tmp, false);
    let (_, reader) = a_reader(&state);
    assert!(!is_told_its_login_is_shared(&state, &reader).await);

    let changed = answer_to(&state, change_with(&reader, "theirs")).await;

    assert_eq!(changed.status(), StatusCode::NO_CONTENT);
    let signed_in = answer_to(&state, login_as("reader", "a new one")).await;
    assert_eq!(signed_in.status(), StatusCode::NO_CONTENT);
}

/// Two sessions of account `id`, each opened from an address and a browser of
/// its own, as their cookies and stored ids.
fn two_sessions(state: &ServeState, id: i64) -> [(String, String); 2] {
    [("192.0.2.1", "mine"), ("192.0.2.2", "theirs")].map(|(address, browser)| {
        let token = credential::mint_token();
        account::open_session(
            &state.library.conn(),
            id,
            &token,
            Some(browser),
            Some(address),
        )
        .expect("signs in");
        (
            format!("{COOKIE_NAME}={token}"),
            credential::token_sha256(&token),
        )
    })
}

/// `DELETE uri` as the account of `cookie`.
fn delete_as(cookie: &str, uri: &str) -> Request<Body> {
    write_as(cookie, Method::DELETE, uri, "")
}

/// One of an account's sharers could sign the others' apps out by revoking a
/// key, and the list would say what they read on and when. Making one stays
/// open, since the iOS app signs in with it.
#[tokio::test]
async fn a_demos_shared_login_makes_keys_and_neither_sees_nor_revokes_them() {
    let tmp = crate::test_support::Fixture::new("demo-shared-keys");
    let state = demo_server(&tmp, true);
    let (id, reader) = a_reader(&state);
    let made = answer_to(
        &state,
        write_as(&reader, Method::POST, "/api/keys", r#"{"name":"phone"}"#),
    )
    .await;
    assert_eq!(made.status(), StatusCode::OK);
    let key = || account::keys_of(&state.library.conn(), id).expect("lists");
    let [held] = &key()[..] else {
        panic!("one key was made");
    };
    let uri = format!("/api/keys/{}", held.id);

    assert_eq!(
        read_as(&state, &reader, "/api/keys").await,
        serde_json::json!([])
    );
    for request in [
        delete_as(&reader, &uri),
        by_their_password(delete_as(&reader, &uri)),
        delete_as(&reader, "/api/keys/999"),
    ] {
        assert_refused_as_shared(&state, request, "revoke an API key").await;
    }
    assert_eq!(key().len(), 1, "the key is kept");

    let administrator = crate::test_support::fixture_session_cookie(&state.library);
    let revoked = answer_to(
        &state,
        delete_as(
            &administrator,
            &format!("/api/library/users/{id}/keys/{}", held.id),
        ),
    )
    .await;
    assert_eq!(revoked.status(), StatusCode::NO_CONTENT);
    assert!(key().is_empty());
}

/// The others' sessions are strangers', with their addresses and browsers. An id
/// of no session is refused as another's is, so that the answer does not say
/// which exist.
#[tokio::test]
async fn a_demos_shared_login_sees_and_ends_its_own_session_alone() {
    let tmp = crate::test_support::Fixture::new("demo-shared-sessions");
    let state = demo_server(&tmp, true);
    let (id, reader) = a_reader(&state);
    let [(mine, own), (theirs, other)] = two_sessions(&state, id);
    let listed = |body: serde_json::Value| {
        body.as_array()
            .expect("a list")
            .iter()
            .map(|row| (row["ip"].clone(), row["current"].clone()))
            .collect::<Vec<_>>()
    };
    let session = |id: &str| format!("/api/sessions/{id}");

    assert_eq!(
        listed(read_as(&state, &mine, "/api/sessions").await),
        [("192.0.2.1".into(), true.into())]
    );
    let by_password = by_their_password(write_as(&reader, Method::GET, "/api/sessions", ""));
    let response = answer_to(&state, by_password).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(body_of(response).await, "[]", "a password has no session");

    for request in [
        delete_as(&mine, &session(&other)),
        delete_as(&mine, &session(&document_session_id(&other))),
        delete_as(&mine, &session("no-such-session")),
        by_their_password(delete_as(&mine, &session(&other))),
    ] {
        assert_refused_as_shared(&state, request, "sign out another browser").await;
    }
    assert_eq!(
        listed(read_as(&state, &theirs, "/api/sessions").await),
        [("192.0.2.2".into(), true.into())],
        "the other session still stands"
    );

    for (cookie, uri) in [
        (&mine, session(&own)),
        (&theirs, session(&document_session_id(&other))),
        (&reader, "/api/session".to_string()),
    ] {
        let ended = answer_to(&state, delete_as(cookie, &uri)).await;
        assert_eq!(ended.status(), StatusCode::NO_CONTENT, "{uri}");
        let after = answer_to(&state, write_as(cookie, Method::GET, "/api/me", "")).await;
        assert_eq!(after.status(), StatusCode::UNAUTHORIZED, "{uri}");
    }
}

/// An administrator of a demo, and an ordinary account of a server that is none,
/// keep the whole of their lists and every Revoke.
#[tokio::test]
async fn a_login_that_is_not_shared_sees_and_ends_all_its_own() {
    for (what, demo, administrator) in [
        ("a demo's administrator", true, true),
        ("an ordinary account without the flag", false, false),
    ] {
        let tmp = crate::test_support::Fixture::new("demo-not-shared");
        let state = demo_server(&tmp, demo);
        let (reader, _) = a_reader(&state);
        let id = if administrator { 1 } else { reader };
        let [(mine, _), (_, other)] = two_sessions(&state, id);
        account::create_key(&state.library.conn(), id, "phone").expect("makes a key");

        let sessions = read_as(&state, &mine, "/api/sessions").await;
        assert!(
            sessions
                .as_array()
                .expect("a list")
                .iter()
                .any(|row| row["ip"] == "192.0.2.2"),
            "{what}: {sessions}"
        );
        let keys = read_as(&state, &mine, "/api/keys").await;
        let key = keys
            .as_array()
            .expect("a list")
            .iter()
            .find(|row| row["name"] == "phone")
            .unwrap_or_else(|| panic!("{what}: {keys}"));
        for uri in [
            format!("/api/sessions/{other}"),
            format!("/api/keys/{}", key["id"]),
        ] {
            let ended = answer_to(&state, delete_as(&mine, &uri)).await;
            assert_eq!(ended.status(), StatusCode::NO_CONTENT, "{what}: {uri}");
        }
    }
}

/// Any of a shared account's people may hold a key, which would let them in past
/// a reset. The list says beforehand whose keys a reset revokes, for the Users
/// screen to say it. Another administrator's login is not shared, and a change
/// that sets no password ends nothing.
#[tokio::test]
async fn a_reset_revokes_the_keys_of_a_demos_shared_login_alone() {
    for (demo, role, revoked) in [
        (true, "user", true),
        (true, "admin", false),
        (false, "user", false),
    ] {
        let what = format!("--demo {demo}, {role}");
        let tmp = crate::test_support::Fixture::new("demo-reset-keys");
        let state = demo_server(&tmp, demo);
        let id = {
            let conn = state.library.conn();
            let id = account::add(&conn, "kim", "theirs", role).expect("adds an account");
            account::create_key(&conn, id, "phone").expect("makes a key");
            id
        };
        let administrator = crate::test_support::fixture_session_cookie(&state.library);
        let users = read_as(&state, &administrator, "/api/library/users").await;
        let said: Vec<_> = users["users"]
            .as_array()
            .expect("a list")
            .iter()
            .map(|user| user["reset_revokes_keys"].as_bool())
            .collect();
        assert_eq!(said, [Some(false), Some(revoked)], "{what}");

        for (patch, keys) in [
            (r#"{"can_download":false}"#, 1),
            (r#"{"password":"reset"}"#, usize::from(!revoked)),
        ] {
            let uri = format!("/api/library/users/{id}");
            let request = write_as(&administrator, Method::PATCH, &uri, patch);
            let response = answer_to(&state, request).await;
            assert_eq!(response.status(), StatusCode::OK, "{what}: {patch}");
            let held = account::keys_of(&state.library.conn(), id).expect("lists");
            assert_eq!(held.len(), keys, "{what}: {patch}");
        }
    }
}

#[tokio::test]
async fn a_visitor_downloads_nothing_and_reads_pages() {
    let tmp = crate::test_support::Fixture::new("demo-reads");
    let state = demo_server(&tmp, true);
    let visitor = let_in(&state).await;

    for (uri, told) in [
        ("/api/works/t/raw/download", StatusCode::FORBIDDEN),
        ("/api/works/t/raw/members/0/download", StatusCode::FORBIDDEN),
        ("/api/works/t/raw/pages/0", StatusCode::OK),
    ] {
        let request = write_as(&visitor, Method::GET, uri, "");
        assert_eq!(answer_to(&state, request).await.status(), told, "{uri}");
    }
}

/// `cookie`'s request to put `body` at `uri` over the notes `tag` names, its
/// length stated, or sent in chunks without one.
fn put_as(cookie: &str, uri: &str, tag: &str, body: String, chunked: bool) -> Request<Body> {
    let mut request = write_as(cookie, Method::PUT, uri, "");
    request
        .headers_mut()
        .insert("if-match", tag.parse().unwrap());
    if chunked {
        let (send, bytes) = tokio::sync::oneshot::channel();
        send.send(axum::body::Bytes::from(body))
            .expect("the receiver is held");
        *request.body_mut() = Body::from_stream(HeldBody {
            waited_for: None,
            bytes: Some(bytes),
        });
    } else {
        request
            .headers_mut()
            .insert("content-length", body.len().into());
        *request.body_mut() = Body::from(body);
    }
    request
}

/// Anybody can be a visitor, so what one can store is bounded by what one can
/// send: 64 KiB at most, on a route with a limit of its own and one without,
/// whether or not the request says how long it is. An ordinary account keeps
/// the limits the routes have.
#[tokio::test]
async fn a_visitor_sends_64_kib_at_most() {
    const MOST: usize = 64 * 1024;
    let tmp = crate::test_support::Fixture::new("demo-body-limit");
    let state = demo_server(&tmp, true);
    let visitor = let_in(&state).await;
    let (_, reader) = a_reader(&state);
    let uri = "/api/works/t/notes";
    // JSON may end in any number of spaces, so the length is the limit's to
    // judge and nothing else's.
    let notes = |length: usize| {
        let empty = r#"{"work":"t","notes":[]}"#;
        format!("{empty}{}", " ".repeat(length - empty.len()))
    };
    let tag = answer_to(&state, write_as(&visitor, Method::GET, uri, ""))
        .await
        .headers()["etag"]
        .to_str()
        .unwrap()
        .to_string();

    for (cookie, length, told) in [
        (&visitor, MOST, StatusCode::OK),
        (&visitor, MOST + 1, StatusCode::PAYLOAD_TOO_LARGE),
        (&reader, MOST + 1, StatusCode::OK),
        (&reader, 2 * 1024 * 1024, StatusCode::OK),
        (&reader, 2 * 1024 * 1024 + 1, StatusCode::PAYLOAD_TOO_LARGE),
    ] {
        for chunked in [false, true] {
            let request = put_as(cookie, uri, &tag, notes(length), chunked);
            let response = answer_to(&state, request).await;
            assert_eq!(response.status(), told, "{length}, chunked: {chunked}");
        }
    }

    let over = "x".repeat(MOST + 1);
    for uri in [
        "/api/works/t/progress",
        "/api/me/library-arrangement",
        "/api/me/reading-direction",
        "/api/library/works/t/cover",
    ] {
        for chunked in [false, true] {
            let request = put_as(&visitor, uri, "*", over.clone(), chunked);
            let response = answer_to(&state, request).await;
            assert_eq!(
                response.status(),
                StatusCode::PAYLOAD_TOO_LARGE,
                "{uri}, chunked: {chunked}"
            );
        }
        let request = put_as(&reader, uri, "*", over.clone(), false);
        let response = answer_to(&state, request).await;
        assert_ne!(
            response.status(),
            StatusCode::PAYLOAD_TOO_LARGE,
            "{uri}: an ordinary account met the visitor's limit"
        );
    }
}

/// A visitor who signs out can never sign in again, so nothing is kept for
/// them, where an ordinary account loses its session alone.
#[tokio::test]
async fn signing_out_ends_the_visit() {
    let tmp = crate::test_support::Fixture::new("demo-sign-out");
    let state = demo_server(&tmp, true);
    let visitor = let_in(&state).await;
    let staying = let_in(&state).await;
    let (id, reader) = a_reader(&state);

    for cookie in [&visitor, &reader] {
        let request = write_as(cookie, Method::DELETE, "/api/session", "");
        let response = answer_to(&state, request).await;
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        assert_eq!(
            cookie_set_by(&response),
            Some(format!("{COOKIE_NAME}=")),
            "the cookie is cleared"
        );
        let after = answer_to(&state, write_as(cookie, Method::GET, "/api/me", "")).await;
        assert_eq!(after.status(), StatusCode::UNAUTHORIZED);
    }

    assert_eq!(visitors_of(&state), 1, "the visitor who signed out alone");
    let stayed = answer_to(&state, write_as(&staying, Method::GET, "/api/me", "")).await;
    assert_eq!(stayed.status(), StatusCode::OK);
    let kept = account::by_id(&state.library.conn(), id).expect("reads");
    assert!(kept.is_some(), "signing out deleted an ordinary account");
}

/// A visitor has the one session, so ending it from the list of sessions leaves
/// no way in, as signing out does, by either of the names the server gives a
/// session. Naming somebody else's ends nothing, and an ordinary account loses
/// its session alone.
#[tokio::test]
async fn ending_their_own_session_ends_the_visit() {
    let tmp = crate::test_support::Fixture::new("demo-own-session");
    let state = demo_server(&tmp, true);
    let leaving = [let_in(&state).await, let_in(&state).await];
    let staying = let_in(&state).await;
    let (id, reader) = a_reader(&state);
    let stored = |cookie: &str| {
        let token = cookie.split_once('=').expect("a cookie").1;
        credential::token_sha256(token)
    };
    let end = |cookie: &str, session: &str| {
        let uri = format!("/api/sessions/{session}");
        write_as(cookie, Method::DELETE, &uri, "")
    };

    for theirs in [stored(&staying), document_session_id(&stored(&staying))] {
        let response = answer_to(&state, end(&leaving[0], &theirs)).await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND, "{theirs}");
    }
    assert_eq!(visitors_of(&state), 3, "another's session ended a visit");

    for (cookie, session, left) in [
        (&leaving[0], stored(&leaving[0]), 2),
        (&leaving[1], document_session_id(&stored(&leaving[1])), 1),
        (&reader, stored(&reader), 1),
    ] {
        let response = answer_to(&state, end(cookie, &session)).await;
        assert_eq!(response.status(), StatusCode::NO_CONTENT, "{session}");
        let after = answer_to(&state, write_as(cookie, Method::GET, "/api/me", "")).await;
        assert_eq!(after.status(), StatusCode::UNAUTHORIZED, "{session}");
        assert_eq!(visitors_of(&state), left, "{session}");
    }

    let stayed = answer_to(&state, write_as(&staying, Method::GET, "/api/me", "")).await;
    assert_eq!(stayed.status(), StatusCode::OK);
    let kept = account::by_id(&state.library.conn(), id).expect("reads");
    assert!(
        kept.is_some(),
        "ending a session deleted an ordinary account"
    );
}

/// Anybody can start a visit, so what the server keeps of the request that does
/// is bounded, where a sign-in, which needs a password, keeps its header whole.
#[tokio::test]
async fn a_visit_keeps_512_bytes_of_the_user_agent() {
    let tmp = crate::test_support::Fixture::new("demo-user-agent");
    let state = demo_server(&tmp, true);
    a_reader(&state);
    let kept = |cookie: &str| -> String {
        let token = cookie.split_once('=').expect("a cookie").1;
        state
            .library
            .conn()
            .query_row(
                "SELECT user_agent FROM session WHERE token_sha256 = ?1",
                [credential::token_sha256(token)],
                |row| row.get(0),
            )
            .expect("the session is there")
    };

    for (sent, stored) in [(511, 511), (512, 512), (513, 512), (60_000, 512)] {
        let agent = "U".repeat(sent);
        let mut request = visit_request(None);
        request
            .headers_mut()
            .insert("user-agent", agent.parse().unwrap());
        let response = answer_to(&state, request).await;
        let cookie = cookie_set_by(&response).expect("a visitor is signed in");
        assert_eq!(kept(&cookie), agent[..stored], "{sent} sent");
    }

    let agent = "U".repeat(60_000);
    let signing_in = Request::post("/api/session")
        .header("host", "test")
        .header("origin", "http://test")
        .header("content-type", "application/json")
        .header("user-agent", &agent)
        .body(Body::from(r#"{"name":"reader","password":"theirs"}"#))
        .unwrap();
    let response = answer_to(&state, signing_in).await;
    let cookie = cookie_set_by(&response).expect("the reader is signed in");
    assert_eq!(kept(&cookie), agent, "an ordinary account's");
}

/// A change of direction names the writer that made it, and each new writer is
/// a row, the one thing a visitor can add without end. A writer already known
/// goes on changing the direction, so a client that comes back finds it
/// working. An ordinary account has as many as it likes.
#[tokio::test]
async fn a_visitor_changes_direction_from_32_writers_at_most() {
    let tmp = crate::test_support::Fixture::new("demo-direction-writers");
    let state = demo_server(&tmp, true);
    let visitor = let_in(&state).await;
    let other = let_in(&state).await;
    let (_, reader) = a_reader(&state);
    let uri = "/api/me/reading-direction";
    let change = async |cookie: &str, writer: usize, sequence: i64, direction: &str| {
        let mut request = write_as(cookie, Method::PUT, uri, "");
        *request.body_mut() = Body::from(
            serde_json::json!({
                "target": {"kind": "global"}, "direction": direction, "seed": false,
                "writer": format!("01234567-89AB-4cde-8f01-{writer:012}"),
                "sequence": sequence,
            })
            .to_string(),
        );
        answer_to(&state, request).await.status()
    };
    let direction = async |cookie: &str| {
        let read = read_as(&state, cookie, uri).await;
        read["entries"][0]["direction"].clone()
    };

    for writer in 0..32 {
        for cookie in [&visitor, &reader] {
            let told = change(cookie, writer, 1, "ltr").await;
            assert_eq!(told, StatusCode::NO_CONTENT, "{writer}");
        }
    }
    assert_eq!(
        change(&visitor, 32, 1, "rtl").await,
        StatusCode::FORBIDDEN,
        "a writer past the last"
    );
    assert_eq!(
        direction(&visitor).await,
        "ltr",
        "the refused change landed"
    );
    let rows: i64 = state
        .library
        .conn()
        .query_row(
            "SELECT MAX(held) FROM (SELECT COUNT(*) AS held FROM reading_direction_writer w
               JOIN user u ON u.id = w.user_id WHERE u.visitor = 1 GROUP BY u.id)",
            [],
            |row| row.get(0),
        )
        .expect("counts the writers");
    assert_eq!(rows, 32);

    for writer in [0, 31] {
        let sequence = 2;
        let told = change(&visitor, writer, sequence, "rtl").await;
        assert_eq!(told, StatusCode::NO_CONTENT, "{writer}, come back");
        assert_eq!(direction(&visitor).await, "rtl", "{writer}, come back");
        let told = change(&visitor, writer, sequence + 1, "ltr").await;
        assert_eq!(told, StatusCode::NO_CONTENT, "{writer}, once more");
    }
    assert_eq!(
        change(&other, 32, 1, "rtl").await,
        StatusCode::NO_CONTENT,
        "one visitor's writers were counted against another"
    );
    assert_eq!(
        change(&reader, 32, 1, "rtl").await,
        StatusCode::NO_CONTENT,
        "an ordinary account met the visitor's limit"
    );
}

/// A visitor who came back each day would otherwise read for as long as they
/// liked on a server that has stopped being a demo. The refusal leaves the
/// account's last use where it was, or the sweep would never come to it, and
/// deletes nothing, so that the flag turned on again lets the visitor back in.
/// An ordinary account is let in, and its last use moved, whatever the flag.
#[tokio::test]
async fn without_the_flag_a_visitors_session_is_no_session() {
    let tmp = crate::test_support::Fixture::new("demo-ended");
    let state = demo_server(&tmp, true);
    let visitor = let_in(&state).await;
    let (_, reader) = a_reader(&state);
    // Long enough ago that a request let in moves it.
    state
        .library
        .conn()
        .execute(
            "UPDATE session SET last_seen = datetime('now', '-20 hours')",
            [],
        )
        .expect("backdates both sessions");
    let last_seen = |state: &ServeState, cookie: &str| -> String {
        let token = cookie.split_once('=').expect("a cookie").1;
        state
            .library
            .conn()
            .query_row(
                "SELECT last_seen FROM session WHERE token_sha256 = ?1",
                [credential::token_sha256(token)],
                |row| row.get(0),
            )
            .expect("the session is there")
    };
    let before = last_seen(&state, &visitor);

    let state = crate::test_support::started_again(state, false);
    let mut elsewhere = write_as(&visitor, Method::PUT, "/api/works/t/progress", "{}");
    elsewhere
        .headers_mut()
        .insert("origin", "http://evil.test".parse().unwrap());
    for request in [
        write_as(&visitor, Method::GET, "/api/me", ""),
        write_as(&visitor, Method::GET, "/api/works/t/raw/pages/0", ""),
        write_as(&visitor, Method::GET, "/opds/v1.2/catalog", ""),
        write_as(&visitor, Method::PUT, "/api/works/t/progress", "{}"),
        elsewhere,
    ] {
        let asked = format!("{} {}", request.method(), request.uri());
        let response = answer_to(&state, request).await;
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED, "{asked}");
        assert_eq!(cookie_set_by(&response), None, "{asked}");
    }
    assert_eq!(last_seen(&state, &visitor), before);
    assert_eq!(visitors_of(&state), 1);
    let me = answer_to(&state, write_as(&reader, Method::GET, "/api/me", "")).await;
    assert_eq!(me.status(), StatusCode::OK, "an ordinary account");
    assert_ne!(last_seen(&state, &reader), before, "an ordinary account");

    let state = crate::test_support::started_again(state, true);
    let me = answer_to(&state, write_as(&visitor, Method::GET, "/api/me", "")).await;
    assert_eq!(me.status(), StatusCode::OK, "the flag on again");
    assert_ne!(last_seen(&state, &visitor), before);
}

/// `account::tests::a_deleted_visitors_saves_are_forgotten` for each way this
/// server deletes a visitor.
#[tokio::test]
async fn the_server_forgets_the_saves_of_a_visitor_it_deletes() {
    let (router, state, _fixture, [read, _, _]) =
        crate::test_support::router_over_a_live_library_of_two_directories();
    drop(router);
    let mut state =
        Arc::into_inner(crate::test_support::started_again(state, true)).expect("the only one");
    state.auth.demo_visitors = VisitorCap(4);
    let state = Arc::new(state);
    let edition: String = state
        .library
        .conn()
        .query_row(
            "SELECT e.key FROM edition e JOIN work w ON w.id = e.work_id WHERE w.slug = ?1",
            [&read],
            |row| row.get(0),
        )
        .expect("the fixture's work");
    let mut there = Vec::new();
    for _ in 0..4 {
        let cookie = let_in(&state).await;
        let mut request = write_as(
            &cookie,
            Method::PUT,
            &format!("/api/works/{read}/progress"),
            "",
        );
        *request.body_mut() =
            Body::from(serde_json::json!({"edition": edition, "slot": 1}).to_string());
        let saved = answer_to(&state, request).await;
        assert_eq!(saved.status(), StatusCode::NO_CONTENT);
        let id = read_as(&state, &cookie, "/api/me").await["user_id"]
            .as_i64()
            .expect("an id");
        assert!(state.library.progress_order().remembers(id));
        there.push((cookie, id));
    }
    let idle = |cookie: &str| {
        let token = cookie.split_once('=').expect("a cookie").1;
        state
            .library
            .conn()
            .execute(
                "UPDATE session SET last_seen = datetime('now', '-26 hours')
                  WHERE token_sha256 = ?1",
                [credential::token_sha256(token)],
            )
            .expect("backdates the visit");
    };
    let [replaced, signed_out, ended, swept] = &there[..] else {
        panic!("four visitors")
    };

    idle(&replaced.0);
    let_in(&state).await;
    let sign_out = write_as(&signed_out.0, Method::DELETE, "/api/session", "");
    answer_to(&state, sign_out).await;
    let token = ended.0.split_once('=').expect("a cookie").1;
    let uri = format!("/api/sessions/{}", credential::token_sha256(token));
    answer_to(&state, write_as(&ended.0, Method::DELETE, &uri, "")).await;
    idle(&swept.0);
    sweep(&state.library);

    assert_eq!(visitors_of(&state), 1, "the one let in last");
    for (how, (_, id)) in [
        ("replaced", replaced),
        ("signed out", signed_out),
        ("session ended", ended),
        ("swept", swept),
    ] {
        assert!(!state.library.progress_order().remembers(*id), "{how}");
    }
}

/// Turning the flag off must not keep the visitors it let in, on a server that
/// then runs for months.
#[tokio::test(start_paused = true)]
async fn the_hourly_sweep_deletes_idle_visitors_with_the_flag_off() {
    let tmp = crate::test_support::Fixture::new("demo-sweep");
    let state = demo_server(&tmp, false);
    an_idle_visitor(&state);

    let schedule = spawn_sweeper(Arc::clone(&state), SWEEP_EVERY);
    tokio::time::sleep(SWEEP_EVERY).await;
    for _ in 0..1000 {
        if visitors_of(&state) == 0 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
    }
    schedule.abort();

    assert_eq!(visitors_of(&state), 0);
}

/// A visitor on `state`'s server whose last use was over a day ago.
fn an_idle_visitor(state: &ServeState) {
    let conn = state.library.conn();
    account::open_visit(
        &conn,
        state.library.progress_order(),
        "t",
        None,
        None,
        account::VISITORS_AT_MOST,
    )
    .expect("lets a visitor in");
    conn.execute(
        "UPDATE session SET last_seen = datetime('now', '-26 hours')
          WHERE token_sha256 = ?1",
        [credential::token_sha256("t")],
    )
    .expect("backdates the visit");
}

#[test]
fn a_sweep_says_how_many_visitors_it_deleted() {
    let tmp = crate::test_support::Fixture::new("demo-sweep-says");
    let state = demo_server(&tmp, true);
    an_idle_visitor(&state);

    assert_eq!(sweep(&state.library), ["deleted 1 demo visitor(s)"]);
    assert!(sweep(&state.library).is_empty(), "nothing is left to say");
}
