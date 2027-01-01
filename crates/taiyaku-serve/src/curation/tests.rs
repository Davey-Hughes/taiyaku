use crate::test_support::{self, get, get_json, send_json};
use axum::http::{Method, StatusCode};

/// Raise this library's proposals and hand back the id of the highest-scoring
/// open one.
///
/// Every fixture these tests use raises exactly one, which the assertion here
/// pins: a fixture that quietly started raising two would otherwise make every
/// test below silently about whichever came first.
fn the_one_open_proposal(state: &crate::ServeState) -> i64 {
    let conn = state.library.conn();
    taiyaku_library::proposals::raise(&conn).expect("raise");
    let open = taiyaku_library::proposals::open(&conn, 0.0).expect("open");
    assert_eq!(open.len(), 1, "the fixture raises exactly one: {open:?}");
    open[0].id
}

/// How many rules an accept has written.
///
/// Keyed on the note rather than on a row count, because `003_scanner.sql`
/// seeds the rules that decide a bare series name in the first place and
/// those are in the table before any accept — the same way
/// `proposals/tests.rs` counts them.
fn accepted_rules(state: &crate::ServeState) -> i64 {
    let conn = state.library.conn();
    conn.query_row(
        "SELECT count(*) FROM rule WHERE note LIKE 'accepted%'",
        [],
        |r| r.get(0),
    )
    .expect("counts the accepted rules")
}

fn proposal_state(state: &crate::ServeState, id: i64) -> String {
    let conn = state.library.conn();
    conn.query_row("SELECT state FROM proposal WHERE id = ?1", [id], |r| {
        r.get(0)
    })
    .expect("reads the proposal's state")
}

/// A second proposal beside the fixture's own: a different kind, a score
/// below it, and `resting_in` as its state. Hands back the fixture
/// proposal's own score, which is the threshold that separates the two.
///
/// **Written as a row rather than raised.** `raise` opens exactly one
/// proposal over this tree — which [`the_one_open_proposal`] pins, and which
/// every test here relies on — while a question about a threshold or about
/// which state a count follows can only be answered by two rows that differ
/// in the column being asked about. A fixture whose two rows agreed on score
/// and kind would answer the same map whichever way the handler read it.
fn a_weaker_proposal_beside(state: &crate::ServeState, id: i64, resting_in: &str) -> f64 {
    let conn = state.library.conn();
    let (subject_id, target_id, score): (i64, Option<i64>, f64) = conn
        .query_row(
            "SELECT subject_id, target_id, score FROM proposal WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("the fixture's own proposal");
    assert!(
        score >= 1.0,
        "the fixture's proposal has to outscore the row written below it, \
         and scores {score}"
    );
    conn.execute(
        "INSERT INTO proposal (kind, subject_id, target_id, score, reason, state)
         VALUES ('same-series', ?1, ?2, 0.0, 'a fixture row, scored below the raised one', ?3)",
        rusqlite::params![subject_id, target_id, resting_in],
    )
    .expect("writes the weaker proposal");
    score
}

/// The rule the server itself previewed for `id`, as the client is shown it.
async fn previewed_rule(router: &axum::Router, id: i64) -> serde_json::Value {
    let detail = get_json(router, &format!("/api/library/proposals/{id}")).await;
    let rule = detail["rule"].clone();
    assert!(
        rule.is_object(),
        "the fixture's proposal must be one an accept is offered for: {detail}"
    );
    rule
}

#[tokio::test]
async fn the_inbox_lists_proposals_and_their_counts() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);

    let body = get_json(&router, "/api/library/proposals?state=open&min_score=0").await;

    // **The row itself, not that an array arrived.** Over a library with no
    // `scan_entry` rows this route answers `{"proposals":[],"counts":{}}` and
    // an `is_array()`/`is_object()` pair passes over both — which is a test
    // that cannot tell a working handler from one that returns two empty
    // containers.
    let listed = body["proposals"].as_array().expect("proposals");
    assert_eq!(listed.len(), 1, "{body}");
    assert_eq!(listed[0]["id"], id);
    assert_eq!(listed[0]["kind"], "edition-of");
    assert_eq!(listed[0]["state"], "open");
    assert_eq!(
        listed[0]["created_rule_id"],
        serde_json::Value::Null,
        "nothing is accepted yet: {body}"
    );
    assert!(
        listed[0]["score"].as_f64().is_some_and(|score| score > 0.0),
        "the score crosses the wire as a number: {body}"
    );
    assert!(
        listed[0]["target_id"].is_i64(),
        "an `edition-of` proposal names the series it is about: {body}"
    );

    // **The two titles, which are what makes a collapsed row identifiable.**
    // C3 §1's inbox is a list rather than a queue so a person can see that
    // many rows ask the same question; a row carrying ids and a truncated
    // sentence cannot be told from the row above it. The store joins for these
    // (`proposals::list`) and this route is the only one that sends them — the
    // detail route has both titles inside `subject`/`target` already.
    //
    // The exact strings, and both of them: the subject is the *suffixed*
    // series and the target is the base one, so a handler reading the same
    // title into both fields — or reading them the wrong way round — is
    // visible here and nowhere else.
    assert_eq!(
        listed[0]["subject_title"], "Go-Toubun no Hanayome - Full Color Edition",
        "{body}"
    );
    assert_eq!(listed[0]["target_title"], "Go-Toubun no Hanayome", "{body}");
    assert!(
        listed[0]["reason"]
            .as_str()
            .is_some_and(|why| !why.is_empty()),
        "the reason is what makes a proposal readable rather than a coin \
         flip with a score attached: {body}"
    );
    assert_eq!(body["counts"]["edition-of"], 1, "{body}");

    // Each of the three query parameters narrows, which is what stops this
    // being a handler that answers one fixed list whatever it was asked.
    for narrowed in [
        "/api/library/proposals?state=open&min_score=9",
        "/api/library/proposals?state=dismissed&min_score=0",
        "/api/library/proposals?state=open&kind=same-series&min_score=0",
    ] {
        let body = get_json(&router, narrowed).await;
        assert_eq!(
            body["proposals"].as_array().map(Vec::len),
            Some(0),
            "{narrowed}: {body}"
        );
    }

    // **And two of the three narrow the counts with them, while `kind` does
    // not.** That split is a decision — the tabs are what a kind is chosen
    // from, so a tab counted with its own filter applied would read 0 the
    // moment somebody selected it, and the standard faceted shape computes
    // each facet with its own filter removed — and nothing in the loop above
    // holds it: that loop reads `proposals` and never `counts`.
    let by_kind = get_json(
        &router,
        "/api/library/proposals?state=open&kind=same-series&min_score=0",
    )
    .await;
    assert_eq!(
        by_kind["counts"]["edition-of"], 1,
        "the `edition-of` tab still counts its own proposal while the \
         `same-series` tab is the one being read: {by_kind}"
    );

    // `min_score` is the parameter that has to agree with the list: a count
    // that ignored it would leave a tab reading "1" over an empty list.
    let above_everything = get_json(&router, "/api/library/proposals?state=open&min_score=9").await;
    assert_eq!(
        above_everything["counts"]
            .as_object()
            .map(serde_json::Map::len),
        Some(0),
        "nothing is above a score of 9, so no tab may claim anything is: \
         {above_everything}"
    );
}

/// `target_title` is `null` exactly where `target_id` is, and the row is
/// still listed.
#[tokio::test]
async fn a_proposal_naming_one_series_is_listed_with_a_null_target_title() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    {
        let conn = state.library.conn();
        let subject_id: i64 = conn
            .query_row("SELECT subject_id FROM proposal WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .expect("the fixture's own proposal");
        conn.execute(
            "INSERT INTO proposal (kind, subject_id, target_id, score, reason, state)
             VALUES ('align', ?1, NULL, 3.0, 'alignment needs review', 'open')",
            [subject_id],
        )
        .expect("writes the targetless proposal");
    }

    let body = get_json(&router, "/api/library/proposals?state=open&min_score=0").await;

    let listed = body["proposals"].as_array().expect("proposals");
    let targetless = listed
        .iter()
        .find(|row| row["kind"] == "align")
        .unwrap_or_else(|| panic!("the targetless proposal is still listed: {body}"));
    assert_eq!(
        targetless.get("target_title"),
        Some(&serde_json::Value::Null),
        "there is no second series for the row to name: {body}"
    );
    assert_eq!(
        targetless["subject_title"], "Go-Toubun no Hanayome - Full Color Edition",
        "while the one series it does name is still there: {body}"
    );
}

/// The threshold narrows the counts and the list **together**, over a fixture
/// where it genuinely excludes something.
///
/// The assertion above it is one-sided by construction — at a threshold above
/// everything, a `counts_by_kind` that ignored the threshold *and* one that
/// answered an empty map for every request agree. The scale is `{0, 1, 2, 3}`
/// (`proposals::Filter::min_score`), so a fixture with two proposals at
/// different scores is the only thing that can tell a count that follows the
/// threshold from one that ignores it, and this asserts both sides of it: at
/// no threshold both kinds are counted, at the raised one only the kind above
/// it is.
#[tokio::test]
async fn the_threshold_narrows_the_counts_and_the_list_together() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let raised_score = a_weaker_proposal_beside(&state, id, "open");

    let everything = get_json(&router, "/api/library/proposals?state=open&min_score=0").await;
    assert_eq!(
        everything["proposals"].as_array().map(Vec::len),
        Some(2),
        "{everything}"
    );
    assert_eq!(everything["counts"]["edition-of"], 1, "{everything}");
    assert_eq!(
        everything["counts"]["same-series"], 1,
        "both kinds are counted below the threshold: {everything}"
    );

    let above = get_json(
        &router,
        &format!("/api/library/proposals?state=open&min_score={raised_score}"),
    )
    .await;
    let listed = above["proposals"].as_array().expect("proposals");
    assert_eq!(listed.len(), 1, "{above}");
    assert_eq!(
        listed[0]["id"], id,
        "the weaker proposal is below it: {above}"
    );
    assert_eq!(above["counts"]["edition-of"], 1, "{above}");
    assert_eq!(
        above["counts"].get("same-series"),
        None,
        "and the tab over the list agrees with the list: {above}"
    );
}

/// A `min_score` that is not finite is refused 400 in one sentence, and a
/// finite one, negative included, lists the open proposal as `0` does (O786).
///
/// **Every refused value's answer is gathered and compared at once**, so a
/// failure names each value's status and body rather than the first alone.
/// `1e999` is here because serde reads it as infinity. `abc` is the control:
/// axum refuses it before the handler runs, so it stays a 400 in axum's own
/// words.
#[tokio::test]
async fn a_min_score_that_is_not_finite_is_refused_and_a_finite_one_lists() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let inbox =
        |min_score: &str| format!("/api/library/proposals?state=open&min_score={min_score}");

    let not_finite = ["nan", "NaN", "inf", "-inf", "1e999"];
    let mut answers = Vec::new();
    for value in not_finite {
        let response = get(&router, &inbox(value)).await;
        let status = response.status();
        answers.push((value, status, test_support::body_string(response).await));
    }
    let refused: Vec<_> = not_finite
        .iter()
        .map(|&value| {
            (
                value,
                StatusCode::BAD_REQUEST,
                "min_score needs a finite number".to_string(),
            )
        })
        .collect();
    assert_eq!(answers, refused);

    for value in ["0", "-1"] {
        let body = get_json(&router, &inbox(value)).await;
        let listed = body["proposals"].as_array().expect("proposals");
        assert_eq!(listed.len(), 1, "{value}: {body}");
        assert_eq!(listed[0]["id"], id, "{value}: {body}");
        assert_eq!(body["counts"]["edition-of"], 1, "{value}: {body}");
    }

    let response = get(&router, &inbox("abc")).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
    assert!(
        body.starts_with("Failed to deserialize query string"),
        "text that is no number is axum's refusal: {body}"
    );
}

/// A `min_score` that is not finite is judged before the store is read, which
/// `Unusable`'s doc requires: over a store whose `proposal` table is gone, a
/// finite one answers that store's 500 and `nan` still answers the 400 (O786).
#[tokio::test]
async fn a_min_score_that_is_not_finite_is_refused_before_the_store_is_read() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    {
        let conn = state.library.conn();
        conn.execute_batch("PRAGMA writable_schema = ON; DROP TABLE proposal;")
            .expect("drops the table the inbox reads");
    }

    let response = get(&router, "/api/library/proposals?state=open&min_score=0").await;
    assert_eq!(
        response.status(),
        StatusCode::INTERNAL_SERVER_ERROR,
        "the store the inbox reads is broken"
    );

    let response = get(&router, "/api/library/proposals?state=open&min_score=nan").await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(
        (status, body.as_str()),
        (StatusCode::BAD_REQUEST, "min_score needs a finite number")
    );
}

/// The inbox's **first** load names no state, and counts the open tabs.
///
/// `proposals::list` reads an absent `state` as every state and
/// `counts_by_kind` takes one state, so the two need an answer here — which
/// is `DEFAULT_COUNTED_STATE`, and any other default would count the wrong
/// state's tabs on the inbox's first load. The fixture carries one open
/// proposal and one dismissed one **of different kinds**, so each candidate
/// default answers a different map rather than the same one.
#[tokio::test]
async fn the_counts_a_request_naming_no_state_carries_are_the_open_ones() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    a_weaker_proposal_beside(&state, id, "dismissed");

    let body = get_json(&router, "/api/library/proposals").await;

    assert_eq!(
        body["counts"]["edition-of"], 1,
        "the open proposal's kind is counted: {body}"
    );
    assert_eq!(
        body["counts"].get("same-series"),
        None,
        "and the dismissed one's is not — this is the open tab set, not \
         every state's and not the dismissed one's: {body}"
    );

    // The list beside them is *not* narrowed the same way, which is the half
    // that makes the default a decision rather than an oversight: `list`
    // reads an absent `state` as every state, so the two rows are both here
    // under counts that describe only one of them.
    assert_eq!(
        body["proposals"].as_array().map(Vec::len),
        Some(2),
        "an absent `state` lists every state: {body}"
    );
}

#[tokio::test]
async fn a_reader_is_refused_the_inbox() {
    // C3 §7: everything here is admin-gated per A2. A 403 rather than a 404 —
    // the caller is who they say they are, and there is nothing to
    // re-authenticate.
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_as_a_reader();

    // **The reader is genuinely signed in**, which the refusal below cannot
    // say on its own: a fixture whose credential simply did not work would
    // satisfy that assertion with the admin gate deleted outright. A browse
    // route answering 200 through the very same router is what rules that
    // out, and it is the same router — not a second one built differently.
    let browsing = get(&router, "/api/library/status").await;
    assert_eq!(
        browsing.status(),
        StatusCode::OK,
        "the reader fixture must authenticate; a 401 here would make the \
         403 below meaningless"
    );

    let response = get(&router, "/api/library/proposals").await;

    assert_eq!(response.status(), StatusCode::FORBIDDEN);
}

/// The admin gate answers before `min_score` is judged, so a reader sending
/// `nan` is refused for who they are, 403 in the gate's words, as `curation`'s
/// doc comment has every route there refuse a non-admin (O786).
#[tokio::test]
async fn a_reader_is_refused_the_inbox_before_its_min_score_is_judged() {
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_as_a_reader();

    let response = get(&router, "/api/library/proposals?state=open&min_score=nan").await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
    assert_eq!(body, "this route is an administrator's");
}

/// The gate is on every route here, not only on the one the test above drives.
///
/// Enumerated for the reason `routes::guarded_routes`'s own doc comment gives
/// for enumerating the guard: a reviewer's checklist goes stale the first time
/// someone adds a route and does not think about it.
#[tokio::test]
async fn every_curation_route_refuses_a_reader() {
    let (router, _state, _fixture) = test_support::router_over_a_scanned_work_as_a_reader();
    let body = serde_json::json!({});

    for (method, path) in [
        (Method::GET, "/api/library/proposals"),
        (Method::GET, "/api/library/proposals/1"),
        (Method::POST, "/api/library/proposals/1/resolution"),
        (Method::POST, "/api/library/proposals/1/accept"),
        (Method::DELETE, "/api/library/proposals/1/accept"),
        (Method::POST, "/api/library/proposals/1/dismiss"),
        (Method::DELETE, "/api/library/proposals/1/dismiss"),
        (Method::GET, "/api/library/works/w/curation"),
        (Method::POST, "/api/library/matches/1/split"),
        (Method::DELETE, "/api/library/matches/1/split"),
        (Method::GET, "/api/library/align-suggestions"),
        (Method::GET, "/api/library/matches/1/suggestion"),
        (Method::POST, "/api/library/matches/1/accept"),
        (Method::DELETE, "/api/library/matches/1/accept"),
        (Method::POST, "/api/library/matches/1/dismiss"),
        (Method::DELETE, "/api/library/matches/1/dismiss"),
        (Method::POST, "/api/library/chapter-matches/1/split"),
        (Method::DELETE, "/api/library/chapter-matches/1/split"),
        (Method::PUT, "/api/library/chapters/1/placement"),
        (Method::DELETE, "/api/library/chapters/1/placement"),
        (Method::POST, "/api/library/copies/1/pick"),
        (Method::DELETE, "/api/library/copies/1/pick"),
        (Method::GET, "/api/library/copies/1/pages/0"),
    ] {
        let response = send_json(&router, method.clone(), path, &body).await;
        assert_eq!(
            response.status(),
            StatusCode::FORBIDDEN,
            "{method} {path} answered a reader"
        );
    }

    let retry = send_json(
        &router,
        Method::POST,
        "/api/library/proposals/retry",
        &serde_json::json!({ "sequence": 1 }),
    )
    .await;
    assert_eq!(retry.status(), StatusCode::FORBIDDEN);
    let feed = get_json(&router, "/api/library/scans").await;
    assert!(feed.get("proposal_update").is_none(), "{feed}");
}

/// The feed's update once the worker has completed the decisions up to
/// `through`, or failed.
async fn updated(router: &axum::Router, through: i64) -> serde_json::Value {
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            let feed = get_json(router, "/api/library/scans").await;
            let update = &feed["proposal_update"];
            if update["completed"] == through || update["phase"] == "failed" {
                break update.clone();
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("proposal worker finishes without a scan")
}

#[tokio::test]
async fn accept_applies_with_scans_off() {
    let (fixture, library, _db) = a_file_backed_library("accept-scans-off");
    {
        let conn = library.conn();
        conn.execute("UPDATE root SET scan_interval_secs = 0", [])
            .expect("turn off scans");
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, at_sha256, at_nth, at_page)
             SELECT 1, w.id, e.key, 1, m.sha256, 0, 1
             FROM work w JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
             WHERE m.path LIKE '%Full Color Edition%'",
            [],
        )
        .expect("seed a reading position on the edition being moved");
    }
    let works = crate::Works::library(&library).expect("project the initial works");
    let (router, state) = test_support::router_over(std::sync::Arc::new(library), works, &fixture);
    assert_eq!(state.works.len(), 2);
    let id = the_one_open_proposal(&state);
    let rule = previewed_rule(&router, id).await;
    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    let body = test_support::body_string(response).await;
    let accepted: serde_json::Value = serde_json::from_str(&body).expect("accept body");
    assert_eq!(accepted["sequence"], 1, "{body}");

    assert_eq!(
        updated(&router, 1).await,
        serde_json::json!({
            "requested": 1, "completed": 1, "applying_through": null, "phase": "idle",
            "startup_completed": 0, "retryable_through": null,
            "latest": { "first": 1, "through": 1, "outcome": "updated", "messages": [] },
            "problem": null,
        })
    );
    let works = get_json(&router, "/api/works").await;
    assert_eq!(works.as_array().map(Vec::len), Some(1), "{works}");
    assert_eq!(
        works[0]["editions"].as_array().map(Vec::len),
        Some(2),
        "{works}"
    );
    let slug = works[0]["slug"].as_str().expect("the joined work's slug");
    let position: (String, i64, i64) = state
        .library
        .conn()
        .query_row(
            "SELECT edition, slot, at_page FROM progress
             WHERE work_id = (SELECT id FROM work WHERE slug = ?1)",
            [slug],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .expect("position still belongs to the served work");
    assert_eq!(position, ("full-color-edition".into(), 1, 1));
}

#[tokio::test]
async fn accept_writes_the_rule_in_the_body() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);

    let mut rule = previewed_rule(&router, id).await;
    // **A key the server would never derive**, pinned against the one it
    // does: `preview` slugifies the suffix that made this an `edition-of`
    // proposal. Asserting only that the two differ would leave this test
    // passing over a route that re-derived the rule at write time and
    // happened to land on something else again — this says which value a
    // re-derivation would produce, so the row read back below can only carry
    // one of the two.
    assert_eq!(
        rule["set_edition_key"], "full-color-edition",
        "the rule the server previewed: {rule}"
    );
    rule["set_edition_key"] = serde_json::json!("en-color");

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let answered: serde_json::Value = serde_json::from_str(&body).expect("a JSON body");
    assert!(answered["rule_id"].is_i64(), "{body}");

    let conn = state.library.conn();
    let key: Option<String> = conn
        .query_row(
            "SELECT set_edition_key FROM rule ORDER BY id DESC LIMIT 1",
            [],
            |r| r.get(0),
        )
        .expect("the written rule");
    assert_eq!(
        key.as_deref(),
        Some("en-color"),
        "the server wrote what it was shown"
    );
}

#[tokio::test]
async fn a_rule_that_would_move_an_unrelated_series_is_refused_with_its_name() {
    let (router, state, _fixture) = test_support::router_over_a_shared_publisher_directory();
    let id = the_one_open_proposal(&state);
    let mut rule = previewed_rule(&router, id).await;
    rule["pattern"] = serde_json::json!("Publisher/");

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;

    assert_eq!(response.status(), StatusCode::CONFLICT);
    let body = test_support::body_string(response).await;
    assert!(
        body.contains("Kaguya-sama"),
        "names what it would move: {body}"
    );
    // A refused accept leaves nothing behind — the same property
    // `proposals/tests.rs` pins at the store, asserted again here because a
    // route that answered 409 *after* the write would look identical to a
    // caller.
    assert_eq!(accepted_rules(&state), 0, "a refused accept writes no rule");
    assert_eq!(proposal_state(&state, id), "open");
    assert_eq!(
        taiyaku_library::proposal_processing::read(&state.library.conn())
            .expect("processing state")
            .requested,
        0
    );
}

/// The dry run behind the form: the same route, the same fixture, two rules,
/// two different answers.
///
/// Two-sided deliberately. Asserting only that a widened pattern reports
/// collateral would pass over a handler that reported collateral for
/// everything; asserting only that the narrow rule reports none would pass
/// over one that never reported any.
#[tokio::test]
async fn the_dry_run_names_the_collateral_a_widened_pattern_would_take() {
    let (router, state, _fixture) = test_support::router_over_a_shared_publisher_directory();
    let id = the_one_open_proposal(&state);
    let narrow = previewed_rule(&router, id).await;
    let path = format!("/api/library/proposals/{id}/resolution");

    let response = send_json(&router, Method::POST, &path, &narrow).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let clean: serde_json::Value = serde_json::from_str(&body).expect("a JSON body");
    assert_eq!(
        clean["collateral"].as_array().map(Vec::len),
        Some(0),
        "the rule the server itself previewed reaches nobody else: {clean}"
    );
    assert_eq!(clean["subject_reached"], true, "{clean}");
    assert!(
        clean["works_moved"].as_u64().is_some_and(|n| n > 0),
        "and it moves the subject's own material: {clean}"
    );
    assert!(clean["also_resolves"].is_array(), "{clean}");
    assert_eq!(
        clean["targets_reached"].as_array().map(Vec::len),
        Some(0),
        "{clean}"
    );
    assert!(clean["entries_matched"].as_u64().is_some(), "{clean}");

    let mut wide = narrow.clone();
    wide["pattern"] = serde_json::json!("Publisher/");
    let response = send_json(&router, Method::POST, &path, &wide).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let widened: serde_json::Value = serde_json::from_str(&body).expect("a JSON body");
    let collateral = widened["collateral"].as_array().expect("collateral");
    assert!(
        collateral
            .iter()
            .any(|title| title.as_str() == Some("Kaguya-sama wa Kokurasetai")),
        "the widened pattern names whose material it would take: {widened}"
    );

    // Nothing was written by either call: a dry run that accepted would be
    // indistinguishable from one that did not, to a caller reading only the
    // body.
    assert_eq!(accepted_rules(&state), 0);
    assert_eq!(proposal_state(&state, id), "open");
}

/// A rule the engine cannot evaluate is the caller's own text, so it is a 400
/// rather than the 409 a refusal about the library's state gets.
#[tokio::test]
async fn a_rule_that_cannot_be_evaluated_is_a_400_rather_than_a_conflict() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let mut rule = previewed_rule(&router, id).await;
    rule["kind"] = serde_json::json!("regex");
    rule["pattern"] = serde_json::json!("(unclosed");

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/resolution"),
        &rule,
    )
    .await;
    assert_eq!(response.status(), StatusCode::BAD_REQUEST);

    // And a body that is not a rule at all reaches the same answer without
    // touching the store.
    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/resolution"),
        &serde_json::json!({ "kind": "prefix" }),
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
    assert!(
        body.contains("pattern"),
        "names the field it wanted: {body}"
    );
}

#[tokio::test]
async fn deleting_an_accept_removes_the_rule_and_reopens_the_proposal() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let accept = format!("/api/library/proposals/{id}/accept");
    let nothing = serde_json::json!({});

    // Nothing to undo yet, and that is a refusal rather than a silent 204 —
    // one that says why, since a 409 with an empty body is a status to
    // render and nothing to act on.
    let response = send_json(&router, Method::DELETE, &accept, &nothing).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(body.contains("no accepted rule"), "{body}");

    let rule = previewed_rule(&router, id).await;
    let response = send_json(&router, Method::POST, &accept, &rule).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(accepted_rules(&state), 1);
    assert_eq!(proposal_state(&state, id), "accepted");

    let response = send_json(&router, Method::DELETE, &accept, &nothing).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);

    assert_eq!(
        accepted_rules(&state),
        0,
        "the rule the accept wrote is gone"
    );
    assert_eq!(
        proposal_state(&state, id),
        "open",
        "and the question is back in the inbox"
    );
}

#[tokio::test]
async fn dismissing_takes_a_proposal_out_of_the_open_list() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);

    let before = get_json(&router, "/api/library/proposals?state=open&min_score=0").await;
    assert_eq!(before["proposals"].as_array().map(Vec::len), Some(1));

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/dismiss"),
        &serde_json::json!({}),
    )
    .await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);

    let open = get_json(&router, "/api/library/proposals?state=open&min_score=0").await;
    assert_eq!(
        open["proposals"].as_array().map(Vec::len),
        Some(0),
        "{open}"
    );
    assert_eq!(
        open["counts"].as_object().map(serde_json::Map::len),
        Some(0),
        "the open tab counts nothing either: {open}"
    );

    let dismissed = get_json(
        &router,
        "/api/library/proposals?state=dismissed&min_score=0",
    )
    .await;
    assert_eq!(
        dismissed["proposals"].as_array().map(Vec::len),
        Some(1),
        "{dismissed}"
    );
    assert_eq!(dismissed["counts"]["edition-of"], 1, "{dismissed}");
    assert_eq!(proposal_state(&state, id), "dismissed");
}

/// The expanded row hands over both sides as **data**, not as sentences.
///
/// `directories` and `formats` are lists because the store hands over facts
/// and the client decides how to render them — a side spanning two
/// directories joined into `"{root} (2 directories)"` would be prose the
/// client could only re-parse or print. A test that only checked the fields
/// existed would pass over a handler that joined them back up.
#[tokio::test]
async fn the_expanded_row_carries_both_sides_and_the_rule() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);

    let body = get_json(&router, &format!("/api/library/proposals/{id}")).await;

    assert_eq!(body["proposal"]["id"], id, "{body}");
    let subject = &body["subject"];
    assert_eq!(
        subject["title"],
        "Go-Toubun no Hanayome - Full Color Edition"
    );
    let directories = subject["directories"].as_array().expect("directories");
    assert_eq!(directories.len(), 1, "{subject}");
    assert!(
        directories[0]
            .as_str()
            .is_some_and(|d| d.ends_with("Go-Toubun no Hanayome - Full Color Edition")),
        "a path on disk, verbatim: {subject}"
    );
    assert_eq!(subject["volume_count"], 1, "{subject}");
    assert_eq!(subject["volumes"].as_array().map(Vec::len), Some(1));
    assert!(subject["root_name"].is_string(), "{subject}");
    let first = &subject["first_volume"];
    assert!(first["work_slug"].is_string(), "{first}");
    assert!(first["edition_key"].is_string(), "{first}");
    assert!(
        first["page_count"].as_i64().is_some_and(|n| n > 0),
        "{first}"
    );
    assert!(
        first["formats"]
            .as_array()
            .is_some_and(|f| f.iter().all(|token| token.as_str() == Some("dir"))),
        "every format is its own token: {first}"
    );
    assert!(first["interior"].is_array(), "{first}");

    assert_eq!(body["target"]["title"], "Go-Toubun no Hanayome", "{body}");
    let reasons = body["reasons"].as_array().expect("reasons");
    assert!(!reasons.is_empty(), "{body}");
    assert!(
        reasons
            .iter()
            .all(|r| r["text"].is_string() && r["sign"].is_string()),
        "each signal is text and a sign rather than one sentence: {body}"
    );
    assert_eq!(body["rule"]["match_on"], "path", "{body}");
    assert_eq!(
        body["rule"]["set_series"], "Go-Toubun no Hanayome",
        "{body}"
    );
}

/// A store error is a **500, not a panic**, on the two routes that read.
///
/// Error arms are written, compiled and otherwise never run — the same gap
/// `library_api::tests::a_store_error_is_a_500_rather_than_a_panic` was
/// written for. Driven by dropping the table the queries read, which is the
/// bluntest way to make a real `rusqlite` error arrive at the handler rather
/// than a mocked one.
///
/// **Which arm each route answers from, given that `proposal` is the table
/// `present` reads first.** `list` fails inside `proposals::list`, so the
/// counts beside it are never reached; `detail` fails inside `present`, so
/// `evidence`'s own arm is never reached either. Those two are covered by
/// `a_failure_in_the_counts_is_a_500_even_though_the_list_beside_it_answered`
/// and by
/// `a_store_fault_under_a_real_id_is_a_500_on_both_routes_that_read_beneath_it`,
/// each of which arranges a fault this fixture cannot produce.
#[tokio::test]
async fn a_store_error_is_a_500_rather_than_a_panic() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    {
        let conn = state.library.conn();
        conn.execute_batch("PRAGMA writable_schema = ON; DROP TABLE proposal;")
            .expect("drops the table both routes read");
    }

    for path in [
        "/api/library/proposals".to_string(),
        format!("/api/library/proposals/{id}"),
    ] {
        let response = get(&router, &path).await;
        let status = response.status();
        let body = test_support::body_string(response).await;
        assert_eq!(
            status,
            StatusCode::INTERNAL_SERVER_ERROR,
            "{path} should answer 500 once its table is gone: {body}"
        );
        // What it was reading is in the log alone (O387).
        the_store_failed(&path, &body);
    }
}

/// A store fault under an `id` that **does** exist is a 500, on the dry run
/// as much as on the expanded row.
///
/// Two arms the test above cannot reach, because the table it drops is the
/// one `present` reads first. Dropping `scan_entry` instead leaves the row
/// `present` looks up intact and breaks the sweep underneath it — a fault
/// `proposals::lookup` cannot see, so each route reaches the call its own
/// error arm was written for.
#[tokio::test]
async fn a_store_fault_under_a_real_id_is_a_500_on_both_routes_that_read_beneath_it() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    // Read while the library is whole: this is the fixture, not the
    // measurement.
    let rule = previewed_rule(&router, id).await;
    {
        let conn = state.library.conn();
        conn.execute_batch("PRAGMA writable_schema = ON; DROP TABLE scan_entry;")
            .expect("drops the table both routes sweep");
    }

    let response = get(&router, &format!("/api/library/proposals/{id}")).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(
        status,
        StatusCode::INTERNAL_SERVER_ERROR,
        "GET /{id} reads the sweep after `present` has already answered: {body}"
    );
    // That it is the sweep that failed, not the lookup, is in the log alone
    // (O387): `present` answering is what the fixture arranges.
    the_store_failed(&format!("GET /{id}"), &body);

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/resolution"),
        &rule,
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(
        status,
        StatusCode::INTERNAL_SERVER_ERROR,
        "the dry run over a broken library is this server's failure, not the \
         caller's rule: {body}"
    );
    the_store_failed(&format!("POST /{id}/resolution"), &body);
}

/// A failure in the **counts** is a 500, with the list beside them answering.
///
/// `list` and `counts_by_kind` read the same table, so the store test above
/// fails the first of them and the second's `map_err` is never reached. What
/// lets one fail while the other answers is the filter they do not share:
/// `kind` narrows the list and deliberately does not narrow the counts, for
/// the reason `proposals::counts_by_kind`'s own doc gives. So a row the counts
/// cannot decode, of a kind the request does not list, is read by the counts
/// and not by the list, which the test checks first; which of the two failed
/// is in the server's log alone (O387).
///
/// **A blob in a `TEXT NOT NULL` column, which is a value that column can
/// really hold.** SQLite's affinity rewrites a number into text and leaves a
/// blob alone, so this is not a mocked error: `r.get::<_, String>` refuses
/// it, in `counts_by_kind`'s own `query_map`.
#[tokio::test]
async fn a_failure_in_the_counts_is_a_500_even_though_the_list_beside_it_answered() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    {
        let conn = state.library.conn();
        let subject_id: i64 = conn
            .query_row("SELECT subject_id FROM proposal WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .expect("the fixture's own proposal");
        conn.execute(
            "INSERT INTO proposal (kind, subject_id, target_id, score, reason, state)
             VALUES (X'00', ?1, NULL, 0.0, 'a row whose kind is not text', 'open')",
            rusqlite::params![subject_id],
        )
        .expect("writes a row the counts cannot decode");

        // The list half of the handler still answers over this fixture, which
        // is what makes the 500 below the counts' own and not the list's
        // failing first all over again.
        let listed = taiyaku_library::proposals::list(
            &conn,
            &taiyaku_library::proposals::Filter {
                state: Some("open".to_string()),
                kind: Some("edition-of".to_string()),
                min_score: 0.0,
            },
        )
        .expect("the list narrows past the undecodable row");
        assert_eq!(listed.len(), 1, "{listed:?}");
    }

    let response = get(
        &router,
        "/api/library/proposals?state=open&kind=edition-of&min_score=0",
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(
        status,
        StatusCode::INTERNAL_SERVER_ERROR,
        "a count that cannot be taken is this server's failure, not a \
         refusal a caller could act on: {body}"
    );
    // That it is the counts that failed is in the log alone (O387); the list
    // narrowing past the row, checked above, is what leaves them the only
    // read that can.
    the_store_failed("the counts", &body);
}

/// Dismissing an **accepted** proposal is a 409, not a 500.
///
/// `proposals::dismiss` refuses one — "un-accept it first" — and that is a
/// statement about the state of the library which the caller can act on,
/// which is the whole of `NoAnswer::Refused`'s argument.
#[tokio::test]
async fn dismissing_an_accepted_proposal_is_refused_rather_than_reported_as_a_failure() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let rule = previewed_rule(&router, id).await;
    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(proposal_state(&state, id), "accepted");

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/dismiss"),
        &serde_json::json!({}),
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(
        body.contains("un-accept"),
        "and it says what to do about it: {body}"
    );
    assert_eq!(
        proposal_state(&state, id),
        "accepted",
        "a refused dismiss leaves the row where it was"
    );
}

/// A trigger that fails one statement a write route makes, the way a full
/// disk or a locked database fails it: SQLite's own error, raised from inside
/// the statement, with nothing about the library's state that a caller could
/// change. `on` is the trigger's event, `ON` clause and `WHEN` included.
fn a_store_fault_on(state: &crate::ServeState, on: &str) {
    let conn = state.library.conn();
    conn.execute_batch(&format!(
        "CREATE TRIGGER a_store_fault {on} \
         BEGIN SELECT RAISE(ABORT, 'a simulated store fault'); END;"
    ))
    .expect("installs the trigger");
}

/// `body` is the sentence a store fault is answered with, and nothing of the
/// store's own text: which statement failed, and its words, are in the
/// server's log alone (O387), so these tests tell the step that failed by
/// what they arrange and by the status, not by the body.
fn the_store_failed(what: &str, body: &str) {
    assert_eq!(
        body,
        format!(
            "{}; the server's log says why",
            crate::routes::COULD_NOT_ANSWER
        ),
        "{what}"
    );
}

/// A store fault **during an accept** is a 500, not the 409 a refusal gets.
///
/// See O70. The rule is the one the server previewed, so every refusal an
/// accept makes is passed before the write is reached: what fails is the
/// write itself.
#[tokio::test]
async fn a_store_fault_during_an_accept_is_a_500_rather_than_a_conflict() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let rule = previewed_rule(&router, id).await;
    a_store_fault_on(&state, "BEFORE INSERT ON rule");

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR, "{body}");
    // A refusal before the write would be a 409; the trigger's words are in
    // the log alone (O387).
    the_store_failed("the accept", &body);
    assert_eq!(accepted_rules(&state), 0, "a failed accept writes no rule");
    assert_eq!(proposal_state(&state, id), "open");
}

/// A **read** that fails during an accept is a 500 too.
///
/// The fault above is on the write; this one is in the dry run `accept_with`
/// makes before it — `resolves`' sweep of `scan_entry` — which reaches the
/// route through a different `?`.
#[tokio::test]
async fn a_failed_read_during_an_accept_is_a_500_rather_than_a_conflict() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let rule = previewed_rule(&router, id).await;
    {
        let conn = state.library.conn();
        conn.execute_batch("PRAGMA writable_schema = ON; DROP TABLE scan_entry;")
            .expect("drops the table the dry run sweeps");
    }

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR, "{body}");
    the_store_failed("the accept's dry run", &body);
    assert_eq!(accepted_rules(&state), 0);
    assert_eq!(proposal_state(&state, id), "open");
}

/// A store fault **during an un-accept** is a 500, not a 409.
///
/// The fault is on the `DELETE FROM rule` that follows the reopening `UPDATE`
/// inside one transaction, so the state assertion below is also the rollback's.
#[tokio::test]
async fn a_store_fault_during_an_unaccept_is_a_500_rather_than_a_conflict() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let rule = previewed_rule(&router, id).await;
    let accept = format!("/api/library/proposals/{id}/accept");
    let response = send_json(&router, Method::POST, &accept, &rule).await;
    assert_eq!(response.status(), StatusCode::OK);
    a_store_fault_on(&state, "BEFORE DELETE ON rule");

    let response = send_json(&router, Method::DELETE, &accept, &serde_json::json!({})).await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR, "{body}");
    the_store_failed("the write", &body);
    assert_eq!(accepted_rules(&state), 1, "the rule is still there");
    assert_eq!(
        proposal_state(&state, id),
        "accepted",
        "and the reopen before the failed delete was rolled back with it"
    );
}

/// A store fault **during a dismiss** is a 500, not a 409.
#[tokio::test]
async fn a_store_fault_during_a_dismiss_is_a_500_rather_than_a_conflict() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    a_store_fault_on(
        &state,
        "BEFORE UPDATE OF state ON proposal WHEN NEW.state = 'dismissed'",
    );

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/dismiss"),
        &serde_json::json!({}),
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR, "{body}");
    the_store_failed("the write", &body);
    assert_eq!(proposal_state(&state, id), "open");
}

/// **O72.** `DELETE .../dismiss` takes a dismissal back: the proposal leaves
/// the dismissed list and is in the open one again, with both tab counts
/// moving with it.
#[tokio::test]
async fn reopening_puts_a_dismissed_proposal_back_in_the_open_list() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let path = format!("/api/library/proposals/{id}/dismiss");
    let response = send_json(&router, Method::POST, &path, &serde_json::json!({})).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert_eq!(proposal_state(&state, id), "dismissed");

    let response = send_json(&router, Method::DELETE, &path, &serde_json::json!({})).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::NO_CONTENT, "{body}");

    let open = get_json(&router, "/api/library/proposals?state=open&min_score=0").await;
    let ids: Vec<i64> = open["proposals"]
        .as_array()
        .expect("a list")
        .iter()
        .map(|p| p["id"].as_i64().expect("an id"))
        .collect();
    assert_eq!(ids, vec![id], "{open}");
    assert_eq!(open["counts"]["edition-of"], 1, "{open}");
    let dismissed = get_json(
        &router,
        "/api/library/proposals?state=dismissed&min_score=0",
    )
    .await;
    assert_eq!(
        dismissed["proposals"].as_array().map(Vec::len),
        Some(0),
        "{dismissed}"
    );
    assert_eq!(
        dismissed["counts"].as_object().map(serde_json::Map::len),
        Some(0),
        "{dismissed}"
    );
}

/// Reopening a proposal that is not dismissed is a **409 naming why**, not a
/// failure and not a silent success — for an open one and for an accepted
/// one, whose sentence points at un-accepting instead.
#[tokio::test]
async fn reopening_a_proposal_that_is_not_dismissed_is_a_conflict() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let path = format!("/api/library/proposals/{id}/dismiss");

    let response = send_json(&router, Method::DELETE, &path, &serde_json::json!({})).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(body.contains("only a dismissal can be reopened"), "{body}");
    assert_eq!(proposal_state(&state, id), "open");

    let rule = previewed_rule(&router, id).await;
    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);

    let response = send_json(&router, Method::DELETE, &path, &serde_json::json!({})).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(
        body.contains("un-accepting it is what reopens it"),
        "{body}"
    );
    assert_eq!(proposal_state(&state, id), "accepted");
}

/// A store fault **during a reopen** is a 500, and the dismissal stands.
#[tokio::test]
async fn a_store_fault_during_a_reopen_is_a_500_rather_than_a_conflict() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let path = format!("/api/library/proposals/{id}/dismiss");
    let response = send_json(&router, Method::POST, &path, &serde_json::json!({})).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    a_store_fault_on(
        &state,
        "BEFORE UPDATE OF state ON proposal WHEN NEW.state = 'open'",
    );

    let response = send_json(&router, Method::DELETE, &path, &serde_json::json!({})).await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR, "{body}");
    the_store_failed("the write", &body);
    assert_eq!(proposal_state(&state, id), "dismissed");
}

/// A store `Err` for a proposal **gone by the time the store read it** is a
/// 404, and any other is the 500 a failed write gets (O72).
///
/// The race that produces the first — another process deleting the row
/// between `present` and the write's own read — cannot be staged
/// deterministically from here, so this drives the mapping the `dismiss` and
/// `reopen` handlers hand their store `Err` to, with a row that is gone and a
/// row that is not.
#[tokio::test]
async fn a_write_error_for_a_proposal_that_has_gone_is_a_404_and_any_other_a_500() {
    let (_router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let conn = state.library.conn();
    let gone = id + 1000;

    let answered = super::failed_unless_gone(&conn, gone, "looking up proposal: gone".to_string());
    assert!(
        matches!(answered, super::NoAnswer::Missing(missing) if missing == gone),
        "{answered:?}"
    );
    let answered = super::failed_unless_gone(&conn, id, "a simulated store fault".to_string());
    assert!(
        matches!(&answered, super::NoAnswer::Failed(why) if why == "a simulated store fault"),
        "{answered:?}"
    );
}

/// A rule the engine cannot evaluate, handed to the **accept** route, is still
/// a 409 naming why.
///
/// Not the 400 the dry run answers for the same rule: this route does not ask
/// `proposals::evaluable` first, and `accept_with` refuses such a rule
/// itself. What this pins is that the refusal is a refusal and not a store
/// failure — the check lives in `resolves`' sweep, whose `Err` is a failed
/// read, so an `accept_with` that left it there would answer 500 for a typo in
/// a pattern.
#[tokio::test]
async fn a_rule_that_cannot_be_evaluated_is_still_refused_by_the_accept_route() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let mut rule = previewed_rule(&router, id).await;
    rule["kind"] = serde_json::json!("regex");
    rule["pattern"] = serde_json::json!("(unclosed");

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(body.contains("this pattern will not compile"), "{body}");
    assert_eq!(accepted_rules(&state), 0);
}

/// The failure `spawn_blocking` itself hands back is a **500 naming what was
/// running**.
///
/// Every arm of the `NoAnswer` mapping is driven through the routes; the
/// join error `spawn_blocking` itself hands back is not.
///
/// **The helper is called directly**, because these closures offer no lever to
/// panic on purpose: every store call hands back a `Result`, and
/// `Library::conn` recovers a poisoned mutex rather than unwrapping it. The
/// `JoinError` is a real one from a real `spawn_blocking` that panicked, so
/// this is the value the handlers' `Err` arms actually receive rather than a
/// stand-in built to look like it.
#[tokio::test]
async fn a_closure_that_panicked_is_a_500_naming_what_was_running() {
    let why = tokio::task::spawn_blocking(|| {
        panic!("a curation closure, for the join error it produces");
    })
    .await
    .expect_err("a panicking closure joins as an error");

    let response = crate::curation::panicked("listing proposals", &why);
    let status = response.status();
    let body = test_support::body_string(response).await;

    assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR, "{body}");
    assert_eq!(
        body, "listing proposals panicked; the server's log says why",
        "it names what was running, not just that something did, and the \
         panic's own words are in the log alone (O387)"
    );
}

/// The rule crosses the wire **whole**, and `root_id` is the field that
/// matters most.
///
/// `ProposedRule::root_id`'s own doc is *"`NULL` means every root"*, so a
/// `rule_json` that dropped it would show — and then, handed back by a client
/// that displayed what it was shown, write — a rule scoped to every root in
/// the library instead of the one the proposal is about. The two fixtures
/// here hold one root each, so the wrong answer and the right one decide the
/// same material.
///
/// Both directions, against a rule whose fields are all populated: the
/// outbound half through the route, where `root_id` and `set_kind` carry
/// values the server derived and can be compared to the library's own rows,
/// and the inbound half through an accept whose body sets `set_language`,
/// the third.
#[tokio::test]
async fn the_rule_carries_its_root_and_its_columns_in_both_directions() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let root_id: i64 = {
        let conn = state.library.conn();
        conn.query_row("SELECT id FROM root", [], |r| r.get(0))
            .expect("the fixture's one root")
    };

    let mut rule = previewed_rule(&router, id).await;

    assert_eq!(
        rule["root_id"].as_i64(),
        Some(root_id),
        "the previewed rule is scoped to the root the proposal's material \
         sits under, not to every root: {rule}"
    );
    assert_eq!(
        rule["set_kind"], "official",
        "\"Full Color Edition\" matches the vocabulary and implies a \
         publisher's edition: {rule}"
    );
    assert_eq!(
        rule["set_language"],
        serde_json::Value::Null,
        "and a language is never derived from a suffix: {rule}"
    );

    // The inbound half. `set_language` is the one column `preview` never
    // sets, so it is the one that can only be pinned by sending it.
    rule["set_language"] = serde_json::json!("ja");
    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/accept"),
        &rule,
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");

    let conn = state.library.conn();
    let written: (Option<i64>, Option<String>, Option<String>) = conn
        .query_row(
            "SELECT root_id, set_kind, set_language FROM rule ORDER BY id DESC LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("the written rule");
    assert_eq!(
        written,
        (Some(root_id), Some("official".into()), Some("ja".into())),
        "the server wrote every column it was shown, `root_id` included"
    );
}

/// The same rule, through both halves of the pair at once.
///
/// The route test above cannot reach every field: `preview` writes `None` for
/// `set_language`, so a `rule_json` that emitted `Null` for it renders
/// identically to one that does not — the same shape as the `root_id` case
/// above. This is the pair's own contract, stated over a rule with nothing
/// left at a default: what [`rule_json`] writes, [`rule_from_json`] reads
/// back unchanged.
#[test]
fn a_rule_survives_the_pair_that_carries_it_with_every_field_set() {
    let sent = taiyaku_library::proposals::ProposedRule {
        root_id: Some(7),
        kind: "regex".to_string(),
        pattern: "^Publisher/(?<series>[^/]+)/".to_string(),
        match_on: "path".to_string(),
        set_series: Some("Go-Toubun no Hanayome".to_string()),
        set_edition_key: Some("full-color-edition".to_string()),
        set_kind: Some("official".to_string()),
        set_language: Some("ja".to_string()),
        note: "accepted from proposal 1".to_string(),
    };

    let back = crate::curation::rule_from_json(&crate::curation::rule_json(&sent))
        .expect("the pair reads its own output");

    assert_eq!(back, sent);
}

/// An `id` naming no proposal is one condition, and gets **one** status.
///
/// A 409 is a refusal about the state of the library, which a caller can act
/// on; an id that does not exist is not that, it is not a 400 about the
/// caller's own rule either, and neither is it this server failing.
///
/// The two rule-carrying routes are driven with a **real** rule, so a 404
/// here is the proposal being absent rather than the body being unreadable —
/// which is the 400 the test above this one pins.
#[tokio::test]
async fn an_unknown_id_is_a_404_on_every_route_that_takes_one() {
    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    let rule = previewed_rule(&router, id).await;

    for (method, path) in [
        (Method::GET, "/api/library/proposals/9999"),
        (Method::POST, "/api/library/proposals/9999/resolution"),
        (Method::POST, "/api/library/proposals/9999/accept"),
        (Method::DELETE, "/api/library/proposals/9999/accept"),
        (Method::POST, "/api/library/proposals/9999/dismiss"),
        (Method::DELETE, "/api/library/proposals/9999/dismiss"),
    ] {
        let response = send_json(&router, method.clone(), path, &rule).await;
        let status = response.status();
        let body = test_support::body_string(response).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{method} {path}: {body}");
        assert!(
            body.contains("9999"),
            "{method} {path} names the id: {body}"
        );
    }

    // And the id that does exist still answers, through the same routes: a
    // module that had simply started refusing everything would satisfy the
    // loop above.
    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/proposals/{id}/resolution"),
        &rule,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
}

/// An administrator, for the handlers the test below calls directly.
fn an_administrator() -> crate::auth::Principal {
    crate::auth::Principal {
        user_id: 1,
        role: crate::auth::Role::Admin,
        can_download: true,
        can_stream: true,
        // The schema's default, and a `true` here would mean an administrator
        // inherits `can_stamp` after all — the thing
        // `auth::tests::an_administrator_does_not_inherit_can_stamp` exists
        // to refuse.
        can_stamp: false,
        access: taiyaku_library::account::Access::Every,
        visitor: false,
    }
}

/// The two suffixed series in a library on a file, scanned and derived, with
/// the fixture that holds them and the database's path.
///
/// **File-backed, unlike every other fixture in this module**: over an
/// in-memory library `working()` is the guard `conn()` would be, and there is
/// no second connection to open.
pub(crate) fn a_file_backed_library(
    label: &str,
) -> (
    test_support::Fixture,
    taiyaku_library::Library,
    std::path::PathBuf,
) {
    let fixture = test_support::Fixture::new(label);
    for (pages, title) in (2_usize..).zip([
        "Go-Toubun no Hanayome",
        "Go-Toubun no Hanayome - Full Color Edition",
    ]) {
        test_support::write_pages(
            &fixture
                .join("tree")
                .join(title)
                .join(format!("{title} - v01")),
            pages,
        );
    }
    std::fs::create_dir_all(fixture.join("db")).expect("creates the database directory");
    let db = fixture.join("db").join("library.db");
    let library = taiyaku_library::Library::open(&db).expect("opens a file-backed library");
    {
        let conn = library.conn();
        let root =
            taiyaku_library::scan::add_root(&conn, &fixture.join("tree")).expect("adds the root");
        taiyaku_library::scan::scan_root(&conn, &root).expect("scans the tree");
        taiyaku_library::derive::derive(&conn).expect("derives the library");
    }
    (fixture, library, db)
}

/// `GET /{id}` stats each scanned member of both sides' first volume and
/// sniffs one that moved, so it must not hold `Library::conn`, a mutex every
/// authenticated request takes, across them: it reads on `Library::working`.
///
/// The holder says whether it was still holding when told to let go: a route
/// on `conn()` answers only once it has given up.
#[tokio::test]
async fn the_expanded_row_does_not_wait_on_the_shared_connections_mutex() {
    use axum::extract::{Extension, Path as AxPath, State};
    use std::sync::Arc;

    let (fixture, library, _db) = a_file_backed_library("detail-second-connection");
    let state = Arc::new(crate::ServeState {
        library: Arc::new(library),
        works: crate::Works::fixed(Vec::new()),
        source: Arc::new(crate::LocalLibrary),
        cache_dir: fixture.join("covers"),
        dictionaries: None,
        log: None,
        auth: crate::session::AuthConfig::default(),
        scans: Default::default(),
        jobs_ended: Default::default(),
        library_job: Default::default(),
        fingerprints: Default::default(),
        matches: Default::default(),
        dirs: Vec::new(),
        custom_covers_dir: None,
    });
    let id = the_one_open_proposal(&state);

    let held = test_support::hold_the_shared_connection(&state.library);

    let response = crate::curation::detail(
        State(Arc::clone(&state)),
        Extension(an_administrator()),
        test_support::from_a_browser(),
        AxPath(id),
    )
    .await;
    let released = held.release();

    assert!(
        released,
        "GET /api/library/proposals/{id} answered only once the holder gave up \
         `Library::conn`: it stats and sniffs files, so it must read on `Library::working`'s \
         own connection"
    );
    assert_eq!(response.status(), StatusCode::OK);
    let body: serde_json::Value =
        serde_json::from_str(&test_support::body_string(response).await).expect("a JSON body");
    for side in ["subject", "target"] {
        assert_eq!(
            body[side]["first_volume"]["formats"],
            serde_json::json!(["dir"]),
            "the second connection reads what the first wrote: {body}"
        );
    }
}

/// `POST /{id}/resolution` resolves every `scan_entry` row through the whole
/// rule set, at each keystroke of the rule form, so it too reads on
/// `Library::working` and leaves `Library::conn` to the requests beside it.
///
/// Measured as
/// [`the_expanded_row_does_not_wait_on_the_shared_connections_mutex`] measures
/// it: by whether the holder was still holding when told to let go.
#[tokio::test]
async fn the_dry_run_does_not_wait_on_the_shared_connections_mutex() {
    use axum::extract::{Extension, Path as AxPath, State};
    use std::sync::Arc;

    let (fixture, library, _db) = a_file_backed_library("resolution-second-connection");
    let works = crate::Works::library(&library).expect("projects the works");
    let (_router, state) = test_support::router_over(Arc::new(library), works, &fixture);
    let id = the_one_open_proposal(&state);
    // Read before the holder takes the mutex: this is the fixture, not the
    // measurement.
    let rule = taiyaku_library::proposals::preview(&state.library.conn(), id)
        .expect("the fixture's proposal is offered a rule");

    let held = test_support::hold_the_shared_connection(&state.library);

    let response = crate::curation::resolution(
        State(Arc::clone(&state)),
        Extension(an_administrator()),
        test_support::from_a_browser(),
        AxPath(id),
        axum::Json(crate::curation::rule_json(&rule)),
    )
    .await;
    let released = held.release();

    assert!(
        released,
        "POST /api/library/proposals/{id}/resolution answered only once the holder gave up \
         `Library::conn`: it sweeps every scan entry, so it must read on `Library::working`'s \
         own connection"
    );
    assert_eq!(response.status(), StatusCode::OK);
    let body: serde_json::Value =
        serde_json::from_str(&test_support::body_string(response).await).expect("a JSON body");
    assert_eq!(
        body["subject_reached"], true,
        "the second connection reads what the first wrote: {body}"
    );
    assert_eq!(body["works_moved"], 1, "{body}");
}

/// What [`at_a_row_of`] is to do, and what it has seen done.
struct WriteBeside {
    /// Text of the statement the write runs beside.
    at: &'static str,
    /// Text of a statement the route begins after that row, one whose rows
    /// the write changes.
    then: &'static str,
    /// The write, until it runs.
    write: Option<Box<dyn FnOnce()>>,
    /// The write returned. rusqlite catches a panic in a trace callback and
    /// drops it, so a write that ran is not thereby one that committed.
    committed: bool,
    /// A statement holding `then` began after the write ran.
    read_after: bool,
}

thread_local! {
    /// [`at_a_row_of`]'s state: a trace callback is a `fn`, which captures
    /// nothing.
    static WRITE_BESIDE: std::cell::RefCell<Option<WriteBeside>> =
        const { std::cell::RefCell::new(None) };
}

/// A trace callback that runs [`WRITE_BESIDE`]'s write at the first row the
/// traced connection reads from a statement holding its `at`: after that
/// read's snapshot is taken, and before any later statement takes its own.
/// From then on it notes a statement holding `then` as it begins, since one
/// the write emptied reads no row: a write the route reads nothing of
/// afterwards tests no snapshot.
fn at_a_row_of(event: rusqlite::trace::TraceEvent<'_>) {
    let write = WRITE_BESIDE.with(|cell| {
        let mut cell = cell.borrow_mut();
        let beside = cell.as_mut()?;
        match event {
            rusqlite::trace::TraceEvent::Stmt(_, sql) if beside.write.is_none() => {
                beside.read_after |= sql.contains(beside.then);
                None
            }
            rusqlite::trace::TraceEvent::Row(read) if read.sql().contains(beside.at) => {
                beside.write.take()
            }
            _ => None,
        }
    });
    // Run outside the borrow, and marked only once it has returned.
    if let Some(write) = write {
        write();
        WRITE_BESIDE.with(|cell| {
            if let Some(beside) = cell.borrow_mut().as_mut() {
                beside.committed = true;
            }
        });
    }
}

/// The expanded row of `id` read on `library`'s connection, with `write` run
/// beside it ([`read_with_a_write_beside`]).
fn expanded_with_a_write_beside(
    library: &taiyaku_library::Library,
    id: i64,
    at: &'static str,
    then: &'static str,
    write: impl FnOnce() + 'static,
) -> Result<serde_json::Value, super::NoAnswer> {
    read_with_a_write_beside(library, at, then, write, |conn| super::expanded(conn, id))
}

/// A route's body, `read`, on `library`'s connection, with `write` run
/// at the first row that connection reads from a statement holding `at`
/// ([`at_a_row_of`]). `write` returns once it has committed on a connection
/// of its own. `then` is text of a read it changes, which the route must make
/// after it: a write that lands after the last such read leaves the test
/// passing whether or not the route holds a snapshot.
fn read_with_a_write_beside<T>(
    library: &taiyaku_library::Library,
    at: &'static str,
    then: &'static str,
    write: impl FnOnce() + 'static,
    read: impl FnOnce(&rusqlite::Connection) -> T,
) -> T {
    WRITE_BESIDE.with(|cell| {
        *cell.borrow_mut() = Some(WriteBeside {
            at,
            then,
            write: Some(Box::new(write)),
            committed: false,
            read_after: false,
        });
    });
    let mut conn = library.conn();
    conn.trace_v2(
        rusqlite::trace::TraceEventCodes::SQLITE_TRACE_STMT
            | rusqlite::trace::TraceEventCodes::SQLITE_TRACE_ROW,
        Some(at_a_row_of),
    )
    .expect("installs the trace");
    let answer = read(&conn);
    conn.trace_v2(
        rusqlite::trace::TraceEventCodes::empty(),
        None::<fn(rusqlite::trace::TraceEvent<'_>)>,
    )
    .expect("clears the trace");
    let beside = WRITE_BESIDE
        .with(|cell| cell.borrow_mut().take())
        .expect("set above, and taken only here");
    assert!(
        beside.write.is_none(),
        "the fixture: the route read no row from a statement holding `{at}`, so the write never ran"
    );
    assert!(
        beside.committed,
        "the fixture: the write did not commit while the route read `{at}`"
    );
    assert!(
        beside.read_after,
        "the fixture: after the write, at its first row from `{at}`, the route began no read of \
         `{then}`, the read the write changes, so its answer would be the same without a snapshot"
    );
    answer
}

/// The file-backed library's one open proposal.
fn its_one_open_proposal(library: &taiyaku_library::Library) -> i64 {
    let conn = library.conn();
    taiyaku_library::proposals::raise(&conn).expect("raise");
    let open = taiyaku_library::proposals::open(&conn, 0.0).expect("open");
    assert_eq!(open.len(), 1, "the fixture raises exactly one: {open:?}");
    open[0].id
}

/// The expanded row is one committed state of the store. An accept commits on
/// a second connection once the route has read the proposal, at its next
/// read, of `series`, and the answer is the state before it: the proposal
/// open, its rule offered. Read a statement at a time, the open proposal would
/// be paired with the sweep after the accept, which offers no rule, and no
/// committed state holds that pair.
#[test]
fn the_expanded_row_reads_one_snapshot_of_the_store() {
    use taiyaku_library::proposals;

    let (_fixture, library, db) = a_file_backed_library("detail-one-snapshot");
    let id = its_one_open_proposal(&library);
    let rule =
        proposals::preview(&library.conn(), id).expect("the fixture's proposal is offered a rule");
    let other = taiyaku_library::Library::open(&db).expect("a second connection on the same file");

    let during =
        expanded_with_a_write_beside(&library, id, "FROM series", "FROM rule", move || {
            let accepted = proposals::accept_with(&other.conn(), id, &rule)
                .expect("the other connection's accept reads and writes");
            assert!(
                matches!(accepted, proposals::Offer::Made(_)),
                "the fixture: the accept is not refused"
            );
        })
        .expect("the route answers");

    assert_eq!(
        during["proposal"]["state"], "open",
        "the state before the accept: {during}"
    );
    assert!(
        during["rule"].is_object(),
        "an open proposal is offered its rule, as it was before the accept: {during}"
    );
    let after = super::expanded(&library.conn(), id).expect("the route answers");
    assert_eq!(
        after["proposal"]["state"], "accepted",
        "and the accept is there to read after it: {after}"
    );
    assert!(
        after["rule"].is_null(),
        "an accepted proposal is offered none: {after}"
    );
}

/// The snapshot starts before the route asks whether the proposal is there.
/// The row is deleted on a second connection at that first read, and the
/// answer is still the state before: found, and read whole. A snapshot taken
/// after that read would find the row and then not find it, a 500 for a
/// proposal that is a 404 from then on.
#[test]
fn the_expanded_row_reads_a_proposal_it_found_from_the_snapshot_it_found_it_in() {
    let (_fixture, library, db) = a_file_backed_library("detail-snapshot-from-the-first-read");
    let id = its_one_open_proposal(&library);
    let other = taiyaku_library::Library::open(&db).expect("a second connection on the same file");

    let during =
        expanded_with_a_write_beside(&library, id, "FROM proposal", "FROM proposal", move || {
            let deleted = other
                .conn()
                .execute("DELETE FROM proposal WHERE id = ?1", [id])
                .expect("the other connection deletes the proposal");
            assert_eq!(deleted, 1, "the fixture: the proposal was there to delete");
        });

    let during = during.expect("the proposal was there when the route started, so it answers");
    assert_eq!(
        during["proposal"]["state"], "open",
        "the state before the delete: {during}"
    );
    let after = super::expanded(&library.conn(), id);
    assert!(
        matches!(after, Err(super::NoAnswer::Missing(gone)) if gone == id),
        "and the proposal is gone after it: {after:?}"
    );
}

/// The dry run is one committed state of the store, from its first read: the
/// proposal is deleted on a second connection as the route finds it, and the
/// answer is still the state before, the row found and its rule resolved.
/// Read a statement at a time, the row the route found would be gone when
/// `resolves` looked it up, a 500 for a proposal that is a 404 from then on.
#[test]
fn the_dry_run_reads_a_proposal_it_found_from_the_snapshot_it_found_it_in() {
    use taiyaku_library::proposals;

    let (_fixture, library, db) = a_file_backed_library("resolution-one-snapshot");
    let id = its_one_open_proposal(&library);
    let rule =
        proposals::preview(&library.conn(), id).expect("the fixture's proposal is offered a rule");
    let other = taiyaku_library::Library::open(&db).expect("a second connection on the same file");

    let during = read_with_a_write_beside(
        &library,
        "FROM proposal",
        "FROM proposal",
        move || {
            let deleted = other
                .conn()
                .execute("DELETE FROM proposal WHERE id = ?1", [id])
                .expect("the other connection deletes the proposal");
            assert_eq!(deleted, 1, "the fixture: the proposal was there to delete");
        },
        |conn| super::dry_run(conn, id, &rule),
    );

    let during = during.expect("the proposal was there when the route started, so it answers");
    assert_eq!(
        during["subject_reached"], true,
        "the state before the delete: {during}"
    );
    let after = super::dry_run(&library.conn(), id, &rule);
    assert!(
        matches!(after, Err(super::NoAnswer::Missing(gone)) if gone == id),
        "and the proposal is gone after it: {after:?}"
    );
}

/// The inbox is one committed state of the store, its list and the counts
/// beside it. Another administrator's dismissals of the one open proposal and
/// the one open suggestion commit on a second connection at the list's first
/// row, and the answer is the one before them. Read a statement at a time, the
/// list would hold a proposal its own counts leave out.
#[test]
fn the_inbox_reads_its_list_and_its_counts_from_one_snapshot() {
    use taiyaku_library::{proposals, suggestions};

    let s = Suggested::new("inbox-one-snapshot", 1);
    let library = &s.state.library;
    let suggestion = s.volumes[0].id;
    let proposal = {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO proposal (kind, subject_id, target_id, score, reason, state)
             SELECT 'same-series', min(id), max(id), 1.0, 'a fixture row', 'open' FROM series",
            [],
        )
        .expect("writes the proposal");
        conn.last_insert_rowid()
    };
    let inbox = |conn: &rusqlite::Connection| {
        super::list_body(conn, Some("open"), None, 0.0).expect("the inbox answers")
    };
    let before = inbox(&library.conn());
    assert_eq!(before["proposals"][0]["id"], proposal, "{before}");
    assert_eq!(
        before["counts"],
        serde_json::json!({ "align": 1, "same-series": 1 }),
        "the fixture: one of each"
    );
    let other = test_support::the_store_elsewhere(&s.state);

    let during = read_with_a_write_beside(
        library,
        "FROM proposal p",
        "FROM content_match",
        move || {
            let conn = other.conn();
            made(proposals::dismiss(&conn, proposal));
            made(suggestions::dismiss(&conn, suggestion, ADMIN));
        },
        inbox,
    );

    assert_eq!(during, before, "the state before the dismissals");
    assert_eq!(
        inbox(&library.conn()),
        serde_json::json!({ "proposals": [], "counts": {} }),
        "and the dismissals are there to read after it"
    );
}

/// **No curation route does its SQLite work on the async worker.**
///
/// Every handler here holds the library's `MutexGuard` across the whole of its
/// work — `GET /{id}`, the dry run, Split and Undo through `working()`, over
/// this fixture the guard `conn()` hands out — and several sweep every
/// `scan_entry` row, `POST /{id}/resolution` on every keystroke of C3's rule
/// form among them. On the async worker, a handler stalls the runtime.
///
/// **The milliseconds are deliberately not quoted here, and the project notes
/// say why** ("What a swept row actually costs"): the cost is per byte of
/// path swept, so a figure quoted against a row count is a figure about
/// whichever synthetic paths a harness generated. That is O8/O12's failure
/// class, which `routes.rs` answers with `spawn_blocking` in every handler but
/// `get_sidecar`, which answers from memory and asks a grant that names roots
/// on the blocking pool (O115) — and which `auth::guard` answers for the
/// middleware every request already passes through.
///
/// **All of them, not just the ones that sweep.** A rule that holds for some of
/// a module's routes is a rule the next route added will be written against
/// wrongly — which is the same argument `every_curation_route_refuses_a_reader`
/// makes about the admin gate, and it is the reason this is a loop over the
/// module rather than a note in a doc comment.
///
/// Ordered so each write is driven in a state that lets it succeed: an accept,
/// then its undo, then a dismiss of the reopened row, then a reopen.
#[tokio::test(flavor = "current_thread")]
async fn no_curation_route_stalls_the_runtime() {
    use axum::extract::{Extension, Path as AxPath, Query, State};
    use std::sync::Arc;

    let (router, state, _fixture) = test_support::router_over_two_suffixed_series();
    let id = the_one_open_proposal(&state);
    // Read before any watchdog holds the mutex: this is the fixture, not the
    // measurement.
    let rule: taiyaku_library::proposals::ProposedRule =
        crate::curation::rule_from_json(&previewed_rule(&router, id).await).expect("a rule");
    let library = Arc::clone(&state.library);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::list(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            Query(crate::curation::InboxQuery {
                state: Some("open".to_string()),
                kind: None,
                min_score: 0.0,
            }),
        ),
    )
    .await;
    assert!(
        !stalled,
        "GET /api/library/proposals ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::OK);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::detail(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(id),
        ),
    )
    .await;
    assert!(
        !stalled,
        "GET /api/library/proposals/{{id}} ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::OK);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::resolution(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(id),
            axum::Json(crate::curation::rule_json(&rule)),
        ),
    )
    .await;
    assert!(
        !stalled,
        "POST /api/library/proposals/{{id}}/resolution ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::OK);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::accept(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(id),
            axum::Json(crate::curation::rule_json(&rule)),
        ),
    )
    .await;
    assert!(
        !stalled,
        "POST /api/library/proposals/{{id}}/accept ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(accepted_rules(&state), 1, "and the accept did happen");

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::unaccept(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(id),
        ),
    )
    .await;
    assert!(
        !stalled,
        "DELETE /api/library/proposals/{{id}}/accept ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NO_CONTENT);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::dismiss(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(id),
        ),
    )
    .await;
    assert!(
        !stalled,
        "POST /api/library/proposals/{{id}}/dismiss ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert_eq!(
        proposal_state(&state, id),
        "dismissed",
        "and each write landed, rather than being refused into a status \
         this loop happens not to read"
    );

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::reopen(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(id),
        ),
    )
    .await;
    assert!(
        !stalled,
        "DELETE /api/library/proposals/{{id}}/dismiss ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert_eq!(proposal_state(&state, id), "open", "and the reopen landed");

    // Split and Undo name a pair this store does not hold, which they read on
    // the library's connection: their 404 waited for the mutex.
    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::split_match(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(9999),
            axum::Json(serde_json::json!({ "work": "any", "edition": "en" })),
        ),
    )
    .await;
    assert!(
        !stalled,
        "POST /api/library/matches/{{id}}/split ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::undo_split(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(9999),
        ),
    )
    .await;
    assert!(
        !stalled,
        "DELETE /api/library/matches/{{id}}/split ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    // The routes on one align suggestion name a missing pair too, and the list
    // answers the rows of a store with none.
    type Call = std::pin::Pin<Box<dyn Future<Output = axum::response::Response> + Send>>;
    use crate::curation::suggestions;
    let calls: [(&str, StatusCode, Call); 6] = [
        (
            "GET /api/library/align-suggestions",
            StatusCode::OK,
            Box::pin(suggestions::list(
                State(Arc::clone(&state)),
                Extension(an_administrator()),
                crate::test_support::from_a_browser(),
                Query(suggestions::ListQuery { state: None }),
            )),
        ),
        (
            "GET /api/library/matches/{id}/suggestion",
            StatusCode::NOT_FOUND,
            Box::pin(suggestions::detail(
                State(Arc::clone(&state)),
                Extension(an_administrator()),
                crate::test_support::from_a_browser(),
                AxPath(9999),
            )),
        ),
        (
            "POST /api/library/matches/{id}/accept",
            StatusCode::NOT_FOUND,
            Box::pin(suggestions::accept(
                State(Arc::clone(&state)),
                Extension(an_administrator()),
                crate::test_support::from_a_browser(),
                AxPath(9999),
            )),
        ),
        (
            "DELETE /api/library/matches/{id}/accept",
            StatusCode::NOT_FOUND,
            Box::pin(suggestions::unaccept(
                State(Arc::clone(&state)),
                Extension(an_administrator()),
                crate::test_support::from_a_browser(),
                AxPath(9999),
            )),
        ),
        (
            "POST /api/library/matches/{id}/dismiss",
            StatusCode::NOT_FOUND,
            Box::pin(suggestions::dismiss(
                State(Arc::clone(&state)),
                Extension(an_administrator()),
                crate::test_support::from_a_browser(),
                AxPath(9999),
            )),
        ),
        (
            "DELETE /api/library/matches/{id}/dismiss",
            StatusCode::NOT_FOUND,
            Box::pin(suggestions::reopen(
                State(Arc::clone(&state)),
                Extension(an_administrator()),
                crate::test_support::from_a_browser(),
                AxPath(9999),
            )),
        ),
    ];
    for (route, status, call) in calls {
        let (stalled, response) = test_support::the_runtime_stalls_on(&library, call).await;
        assert!(!stalled, "{route} ran on the async worker");
        assert_eq!(response.status(), status, "{route}");
    }

    // A pick and its undoing name a copy this store does not hold, as Split
    // and Undo name a pair.
    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::pick_copy(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath("0".repeat(64)),
            axum::Json(serde_json::json!({ "work": "any", "edition": "en" })),
        ),
    )
    .await;
    assert!(
        !stalled,
        "POST /api/library/copies/{{sha256}}/pick ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::unpick_copy(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath("0".repeat(64)),
        ),
    )
    .await;
    assert!(
        !stalled,
        "DELETE /api/library/copies/{{sha256}}/pick ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::split_chapter_match(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(9999),
        ),
    )
    .await;
    assert!(
        !stalled,
        "POST /api/library/chapter-matches/{{id}}/split ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::undo_chapter_split(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath(9999),
        ),
    )
    .await;
    assert!(
        !stalled,
        "DELETE /api/library/chapter-matches/{{id}}/split ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::put_chapter_placement(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath("0".repeat(64)),
            axum::Json(serde_json::json!({ "series": "Any", "volume": 1.0 })),
        ),
    )
    .await;
    assert!(
        !stalled,
        "PUT /api/library/chapters/{{sha256}}/placement ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);

    let (stalled, response) = test_support::the_runtime_stalls_on(
        &library,
        crate::curation::delete_chapter_placement(
            State(Arc::clone(&state)),
            Extension(an_administrator()),
            crate::test_support::from_a_browser(),
            AxPath("0".repeat(64)),
        ),
    )
    .await;
    assert!(
        !stalled,
        "DELETE /api/library/chapters/{{sha256}}/placement ran on the async worker"
    );
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
}

// --- Split and Undo ---------------------------------------------------------

/// The English volumes: edition key, kind and language.
const VOLUMES: (&str, &str, &str) = ("en", "official", "en");
/// An English alt translation.
const FAN: (&str, &str, &str) = ("fan", "fan", "en");
/// The Japanese editions.
const RAW: (&str, &str, &str) = ("ja", "raw", "ja");
/// A Korean alt translation.
const KOREAN_SCANS: (&str, &str, &str) = ("ko", "fan", "ko");

const OSHI: &str = "Oshi/v01/Oshi v01.cbz";
const OUR_STAR: &str = "Our Star/v01/Our Star v01.cbz";
const OSHINOKO: &str = "Oshinoko/v01/Oshinoko v01.cbz";

/// A directory of the fixture: its name, what its files fall back to as
/// edition key, kind and language, and its volume archives.
type Directory<'a> = (&'a str, (&'a str, &'a str, &'a str), &'a [&'a str]);

/// A router over `directories`, each in library `Manga`, which matches by
/// content from its start (migration 28), every file a three-page archive
/// of bytes its own, scanned, derived and read whole: each file takes part
/// once a pair names it. Answers each file's digest by [`at`] its directory
/// and path, as two directories can hold one path.
fn shelved(
    label: &str,
    directories: &[Directory<'_>],
) -> (
    axum::Router,
    std::sync::Arc<crate::ServeState>,
    test_support::Fixture,
    std::collections::BTreeMap<String, String>,
) {
    shelved_with(label, directories, |_| None)
}

/// [`shelved`], each file `heights` gives heights for written as one PNG page
/// per height, so the pick's height step reads it.
fn shelved_with(
    label: &str,
    directories: &[Directory<'_>],
    heights: impl Fn(&str) -> Option<&'static [u32]>,
) -> (
    axum::Router,
    std::sync::Arc<crate::ServeState>,
    test_support::Fixture,
    std::collections::BTreeMap<String, String>,
) {
    use taiyaku_library::scan::{self, InLibrary};

    let fixture = test_support::Fixture::new(label);
    let library = test_support::library();
    let mut digests = std::collections::BTreeMap::new();
    {
        let conn = library.conn();
        let mut seed = 0;
        let mut roots = Vec::new();
        for (name, (key, kind, language), files) in directories {
            let at = fixture.path().join(name);
            for file in *files {
                let path = at.join(file);
                let dir = path.parent().expect("a file sits in a directory");
                std::fs::create_dir_all(dir).expect("makes the volume's directory");
                seed += 10;
                if let Some(pages) = heights(file) {
                    tall_pages(&path, pages, seed);
                    continue;
                }
                let _ = taiyaku_read::test_support::cbz_pages(
                    dir,
                    &path.file_name().expect("a file name").to_string_lossy(),
                    3,
                    seed,
                );
            }
            let root = scan::add_root_in(&conn, &at, InLibrary::Named("Manga")).expect("adds it");
            conn.execute(
                "UPDATE root SET edition_key = ?2, default_kind = ?3, default_language = ?4
                  WHERE id = ?1",
                rusqlite::params![root.id, key, kind, language],
            )
            .expect("labels it");
            scan::scan_root(&conn, &root).expect("scans it");
            roots.push((root.id, *name, *files));
        }
        taiyaku_library::derive::derive(&conn).expect("derives");
        for (root, name, files) in roots {
            for file in files {
                let digest: String = conn
                    .query_row(
                        "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
                        rusqlite::params![root, file],
                        |r| r.get(0),
                    )
                    .unwrap_or_else(|e| panic!("{file}'s digest: {e}"));
                conn.execute(
                    "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
                     VALUES (?1, ?2, 'whole', 3, x'00')",
                    rusqlite::params![digest, crate::fingerprint::VERSION],
                )
                .unwrap_or_else(|e| panic!("reads {file} whole: {e}"));
                digests.insert(at(name, file), digest);
            }
        }
    }
    let works = crate::Works::fixed(
        crate::works::from_library(&library).expect("projects the derived works"),
    );
    let (router, state) = test_support::router_over(library, works, &fixture);
    (router, state, fixture, digests)
}

/// The key [`shelved`] answers `file` of directory `dir` under.
fn at(dir: &str, file: &str) -> String {
    format!("{dir}/{file}")
}

/// `one` and `two` stored as a pair at `v`, as the match pass stores one,
/// and the pair's id.
fn pair(state: &crate::ServeState, one: &str, two: &str, v: f64) -> i64 {
    use taiyaku_library::matches::{self, NewPair};

    let conn = state.library.conn();
    let scored = NewPair {
        sha_a: one.to_owned(),
        sha_b: two.to_owned(),
        v,
        long_paired: 3,
        a_slots: 3,
        b_slots: 3,
        a_pages: 3,
        b_pages: 3,
        floor: None,
        runs: Vec::new(),
    };
    matches::store(
        &conn,
        &[scored],
        one,
        crate::fingerprint::VERSION,
        crate::volume_match::SCORER_VERSION,
    )
    .expect("stores the pair");
    conn.query_row(
        "SELECT id FROM content_match WHERE ?1 IN (sha_a, sha_b) AND ?2 IN (sha_a, sha_b)",
        [one, two],
        |r| r.get(0),
    )
    .expect("the pair's id")
}

fn derived(state: &crate::ServeState) {
    taiyaku_library::derive::derive(&state.library.conn()).expect("derives");
}

/// The one work holding `digest`.
fn holder(state: &crate::ServeState, digest: &str) -> i64 {
    let conn = state.library.conn();
    let works: Vec<i64> = conn
        .prepare(
            "SELECT DISTINCT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.sha256 = ?1 ORDER BY e.work_id",
        )
        .and_then(|mut stmt| stmt.query_map([digest], |r| r.get(0))?.collect())
        .expect("the works holding the file");
    assert_eq!(works.len(), 1, "one work holds {digest}: {works:?}");
    works[0]
}

fn slug(state: &crate::ServeState, work: i64) -> String {
    let conn = state.library.conn();
    conn.query_row("SELECT slug FROM work WHERE id = ?1", [work], |r| r.get(0))
        .expect("the work's slug")
}

/// A work's series and volume.
fn placed(state: &crate::ServeState, work: i64) -> (String, Option<f64>) {
    let conn = state.library.conn();
    conn.query_row(
        "SELECT s.sort_title, w.volume FROM work w JOIN series s ON s.id = w.series_id
          WHERE w.id = ?1",
        [work],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect("the work's series and volume")
}

/// A work's editions by key, each with the pair that joined it.
fn joined_editions(state: &crate::ServeState, work: i64) -> Vec<(String, Option<i64>)> {
    let conn = state.library.conn();
    conn.prepare("SELECT key, joined_by FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([work], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("the work's editions")
}

/// The edition keyed `key`, joined by `by`.
fn keyed(key: &str, by: Option<i64>) -> (String, Option<i64>) {
    (key.to_owned(), by)
}

/// Every pair's state and the admin who split it, by id.
fn pair_states(state: &crate::ServeState) -> Vec<(i64, String, Option<i64>)> {
    let conn = state.library.conn();
    conn.prepare("SELECT id, state, split_by FROM content_match ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("the pairs' states")
}

/// The fixture account, the administrator every request here is made as.
const ADMIN: Option<i64> = Some(1);

fn scored(id: i64) -> (i64, String, Option<i64>) {
    (id, "scored".to_owned(), None)
}

fn split_by_the_admin(id: i64) -> (i64, String, Option<i64>) {
    (id, "split".to_owned(), ADMIN)
}

/// A Split of pair `id` naming edition `key` of work `work`: its status and
/// body.
async fn split(
    router: &axum::Router,
    state: &crate::ServeState,
    id: i64,
    work: i64,
    key: &str,
) -> (StatusCode, String) {
    let body = serde_json::json!({ "work": slug(state, work), "edition": key });
    let response = send_json(
        router,
        Method::POST,
        &format!("/api/library/matches/{id}/split"),
        &body,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

/// An Undo of pair `id`'s Split: its status and body.
async fn undo(router: &axum::Router, id: i64) -> (StatusCode, String) {
    let response = send_json(
        router,
        Method::DELETE,
        &format!("/api/library/matches/{id}/split"),
        &serde_json::Value::Null,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

fn json_of(body: &str) -> serde_json::Value {
    serde_json::from_str(body).unwrap_or_else(|e| panic!("a JSON body: {e}: {body}"))
}

/// One English volume and its raw, each in a series of its own, paired at
/// 0.95 and joined: the router, the store, the two digests and the pair.
fn english_and_raw(
    label: &str,
) -> (
    axum::Router,
    std::sync::Arc<crate::ServeState>,
    test_support::Fixture,
    (String, String, i64),
) {
    let (router, state, fixture, digests) = shelved(
        label,
        &[("Volumes", VOLUMES, &[OSHI]), ("Raw", RAW, &[OSHINOKO])],
    );
    let (en, ja) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("Raw", OSHINOKO)].clone(),
    );
    let id = pair(&state, &en, &ja, 0.95);
    derived(&state);
    assert_eq!(
        holder(&state, &ja),
        holder(&state, &en),
        "the fixture: the raw joined the English volume's work"
    );
    (router, state, fixture, (en, ja, id))
}

/// The Split answers with the library it leaves: the raw is back where its
/// name puts it before the next derive, and a further derive keeps it there.
#[tokio::test]
async fn split_sends_the_file_back_at_once_and_a_rescan_keeps_it_apart() {
    let (router, state, _fixture, (en, ja, id)) = english_and_raw("split-at-once");
    let host = holder(&state, &en);

    let (status, body) = split(&router, &state, id, host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    let answer = json_of(&body);
    assert_eq!(answer["split"], serde_json::json!([id]), "{body}");
    assert_eq!(answer["derive"]["joined"], 0, "the derive's report: {body}");
    let freed = holder(&state, &ja);
    assert_ne!(freed, host, "the raw left the English volume's work");
    assert_eq!(
        (placed(&state, freed), joined_editions(&state, freed)),
        (("Oshinoko".to_owned(), Some(1.0)), vec![keyed("ja", None)]),
        "the raw's own work, where its name puts it"
    );
    assert_eq!(
        joined_editions(&state, host),
        [keyed("en", None)],
        "the host keeps no copy of it"
    );
    assert_eq!(pair_states(&state), [split_by_the_admin(id)]);

    derived(&state);

    assert_eq!(holder(&state, &ja), freed, "a later derive keeps it apart");
    assert_eq!(joined_editions(&state, host), [keyed("en", None)]);
    assert_eq!(pair_states(&state), [split_by_the_admin(id)]);
}

/// Official, fan and raw volumes, each with a work of its own until `pairs`
/// are stored and derived: the router, the store, and the three digests.
struct Triangle {
    router: axum::Router,
    state: std::sync::Arc<crate::ServeState>,
    _fixture: test_support::Fixture,
    official: String,
    fan: String,
    raw: String,
}

impl Triangle {
    fn new(label: &str) -> Self {
        let (router, state, fixture, digests) = shelved(
            label,
            &[
                ("Volumes", VOLUMES, &[OSHI]),
                ("Fan", FAN, &[OUR_STAR]),
                ("Raw", RAW, &[OSHINOKO]),
            ],
        );
        Self {
            router,
            state,
            _fixture: fixture,
            official: digests[&at("Volumes", OSHI)].clone(),
            fan: digests[&at("Fan", OUR_STAR)].clone(),
            raw: digests[&at("Raw", OSHINOKO)].clone(),
        }
    }
}

/// Review Focus 1: the raw pairs best with the official volume, then with
/// the fan's. A Split of the first naming the raw splits the second too, or
/// the raw would join the same work again through the fan; the fan stays,
/// joined by the pair it is in with the official volume.
#[tokio::test]
async fn split_on_a_triangle_splits_every_pair_tying_the_file_to_its_work() {
    let t = Triangle::new("split-triangle");
    let official_raw = pair(&t.state, &t.official, &t.raw, 0.93);
    let fan_raw = pair(&t.state, &t.fan, &t.raw, 0.91);
    let official_fan = pair(&t.state, &t.official, &t.fan, 0.89);
    derived(&t.state);
    let host = holder(&t.state, &t.official);
    assert_eq!(
        joined_editions(&t.state, host),
        [
            keyed("en", None),
            keyed("fan", Some(fan_raw)),
            keyed("ja", Some(official_raw)),
        ],
        "the fixture: one work, the raw joined by the official volume"
    );

    let (status, body) = split(&t.router, &t.state, official_raw, host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([official_raw, fan_raw]),
        "{body}"
    );
    let freed = holder(&t.state, &t.raw);
    assert_ne!(freed, host, "the raw left");
    assert_eq!(placed(&t.state, freed), ("Oshinoko".to_owned(), Some(1.0)));
    assert_eq!(holder(&t.state, &t.fan), host, "the fan stays");
    assert_eq!(
        joined_editions(&t.state, host),
        [keyed("en", None), keyed("fan", Some(official_fan))],
        "joined now by the pair it is in with the official volume"
    );
    assert_eq!(
        pair_states(&t.state),
        [
            split_by_the_admin(official_raw),
            split_by_the_admin(fan_raw),
            scored(official_fan),
        ]
    );

    let (hosts, originals) = (slug(&t.state, host), slug(&t.state, freed));
    let kept = |id: i64, series: &str, slug: &str| serde_json::json!({ "kind": "volume", "id": id, "split": official_raw, "series": series, "volume": 1.0, "volume_end": null, "slug": slug });
    let raw_panel = get_json(
        &t.router,
        &format!("/api/library/works/{originals}/curation"),
    )
    .await;
    assert_eq!(
        raw_panel["kept_apart"],
        serde_json::json!([
            kept(official_raw, "Oshi", &hosts),
            kept(fan_raw, "Oshi", &hosts)
        ]),
        "the raw's panel lists both pairs kept apart: {raw_panel}"
    );
    let host_panel = get_json(&t.router, &format!("/api/library/works/{hosts}/curation")).await;
    assert_eq!(
        host_panel["kept_apart"],
        serde_json::json!([
            kept(official_raw, "Oshinoko", &originals),
            kept(fan_raw, "Oshinoko", &originals)
        ]),
        "{host_panel}"
    );
    assert_eq!(
        marked(&host_panel),
        [
            ("en".to_owned(), serde_json::Value::Null),
            (
                "fan".to_owned(),
                serde_json::json!({ "id": official_fan, "score": 0.89, "accepted": false })
            ),
        ],
        "the host's panel marks no raw: {host_panel}"
    );
}

/// Each edition of a work as the work API sends it, with its mark, by key.
fn marked(work: &serde_json::Value) -> Vec<(String, serde_json::Value)> {
    let mut marks: Vec<(String, serde_json::Value)> = work["editions"]
        .as_array()
        .unwrap_or_else(|| panic!("editions: {work}"))
        .iter()
        .map(|edition| {
            (
                edition["key"].as_str().expect("a key").to_owned(),
                edition["matched"].clone(),
            )
        })
        .collect();
    marks.sort_by(|one, two| one.0.cmp(&two.0));
    marks
}

/// V(fan, raw) > V(official, raw) > V(official, fan): the fan and the raw
/// both carry (fan, raw) as the pair that joined them.
fn the_fan_and_raw_score_highest(t: &Triangle) -> (i64, i64, i64, i64) {
    let fan_raw = pair(&t.state, &t.fan, &t.raw, 0.95);
    let official_raw = pair(&t.state, &t.official, &t.raw, 0.92);
    let official_fan = pair(&t.state, &t.official, &t.fan, 0.89);
    derived(&t.state);
    let host = holder(&t.state, &t.official);
    assert_eq!(
        joined_editions(&t.state, host),
        [
            keyed("en", None),
            keyed("fan", Some(fan_raw)),
            keyed("ja", Some(fan_raw)),
        ],
        "the fixture: one work, the fan and the raw both joined by their own pair"
    );
    (host, fan_raw, official_raw, official_fan)
}

/// A Split of (fan, raw) naming the fan's edition splits the fan's ties to
/// its work and no other: the fan leaves, and the raw stays on the official
/// volume's work through (official, raw).
#[tokio::test]
async fn split_on_the_fan_of_a_triangle_leaves_the_raw_joined() {
    let t = Triangle::new("split-triangle-fan");
    let (host, fan_raw, official_raw, official_fan) = the_fan_and_raw_score_highest(&t);

    let (status, body) = split(&t.router, &t.state, fan_raw, host, "fan").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([fan_raw, official_fan]),
        "{body}"
    );
    let freed = holder(&t.state, &t.fan);
    assert_ne!(freed, host, "the fan left");
    assert_eq!(placed(&t.state, freed), ("Our Star".to_owned(), Some(1.0)));
    assert_eq!(holder(&t.state, &t.raw), host, "the raw stays");
    assert_eq!(
        joined_editions(&t.state, host),
        [keyed("en", None), keyed("ja", Some(official_raw))]
    );
    assert_eq!(
        pair_states(&t.state),
        [
            split_by_the_admin(fan_raw),
            scored(official_raw),
            split_by_the_admin(official_fan),
        ]
    );
}

/// The same pair naming the raw's edition: the raw leaves, and the fan stays
/// through (official, fan).
#[tokio::test]
async fn split_on_the_raw_of_that_triangle_leaves_the_fan_joined() {
    let t = Triangle::new("split-triangle-raw");
    let (host, fan_raw, official_raw, official_fan) = the_fan_and_raw_score_highest(&t);

    let (status, body) = split(&t.router, &t.state, fan_raw, host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([fan_raw, official_raw]),
        "{body}"
    );
    let freed = holder(&t.state, &t.raw);
    assert_ne!(freed, host, "the raw left");
    assert_eq!(placed(&t.state, freed), ("Oshinoko".to_owned(), Some(1.0)));
    assert_eq!(holder(&t.state, &t.fan), host, "the fan stays");
    assert_eq!(
        joined_editions(&t.state, host),
        [keyed("en", None), keyed("fan", Some(official_fan))]
    );
    assert_eq!(
        pair_states(&t.state),
        [
            split_by_the_admin(fan_raw),
            split_by_the_admin(official_raw),
            scored(official_fan),
        ]
    );
}

/// In the triangle where (fan, raw) scores highest, the raw's mark is (fan,
/// raw), though the official volume pairs with it on the same work: a Split of
/// (official, raw) naming the raw is a 404 that splits nothing, as the panel
/// offers no such Split.
#[tokio::test]
async fn a_split_naming_an_edition_another_pair_joined_is_a_404() {
    let t = Triangle::new("split-other-mark");
    let (host, fan_raw, official_raw, official_fan) = the_fan_and_raw_score_highest(&t);

    let (status, body) = split(&t.router, &t.state, official_raw, host, "ja").await;

    assert_eq!(status, StatusCode::NOT_FOUND, "{body}");
    assert_eq!(
        pair_states(&t.state),
        [scored(fan_raw), scored(official_raw), scored(official_fan)],
        "nothing split"
    );
    assert_eq!(
        joined_editions(&t.state, host),
        [
            keyed("en", None),
            keyed("fan", Some(fan_raw)),
            keyed("ja", Some(fan_raw)),
        ],
        "the fan and the raw stay, each marked as before"
    );
}

/// Review Focus 1's triangle with the raw split off through the route, which
/// sets both its pairs apart: the host, the raw's own work, and the pairs
/// (official, raw), (fan, raw) and (official, fan).
async fn the_raw_split_off_a_triangle(t: &Triangle) -> (i64, i64, [i64; 3]) {
    let official_raw = pair(&t.state, &t.official, &t.raw, 0.93);
    let fan_raw = pair(&t.state, &t.fan, &t.raw, 0.91);
    let official_fan = pair(&t.state, &t.official, &t.fan, 0.89);
    derived(&t.state);
    let host = holder(&t.state, &t.official);
    let (status, body) = split(&t.router, &t.state, official_raw, host, "ja").await;
    assert_eq!(
        status,
        StatusCode::OK,
        "the fixture: the Split lands: {body}"
    );
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([official_raw, fan_raw]),
        "the fixture: both the raw's pairs are split: {body}"
    );
    let freed = holder(&t.state, &t.raw);
    assert_eq!(
        (
            holder(&t.state, &t.fan),
            joined_editions(&t.state, host),
            joined_editions(&t.state, freed)
        ),
        (
            host,
            vec![keyed("en", None), keyed("fan", Some(official_fan))],
            vec![keyed("ja", None)]
        ),
        "the fixture: the raw is on a work of its own, and the fan stays, marked by (official, fan)"
    );
    (host, freed, [official_raw, fan_raw, official_fan])
}

/// The curation view of work `work`, through the curation API.
async fn panel(t: &Triangle, work: i64) -> serde_json::Value {
    get_json(
        &t.router,
        &format!("/api/library/works/{}/curation", slug(&t.state, work)),
    )
    .await
}

/// The triangle as it was before the Split: the raw and the fan both on the
/// host, each marked by the pair that joined it there, and every pair scored.
fn the_triangle_as_before_the_split(
    t: &Triangle,
    host: i64,
    [official_raw, fan_raw, official_fan]: [i64; 3],
) {
    assert_eq!(
        (holder(&t.state, &t.raw), holder(&t.state, &t.fan)),
        (host, host),
        "the raw and the fan are both back on the official volume's work"
    );
    assert_eq!(
        joined_editions(&t.state, host),
        [
            keyed("en", None),
            keyed("fan", Some(fan_raw)),
            keyed("ja", Some(official_raw)),
        ],
        "each marked as before the Split"
    );
    assert_eq!(
        pair_states(&t.state),
        [scored(official_raw), scored(fan_raw), scored(official_fan)],
        "every pair the Split set apart is scored again"
    );
}

/// The library's rows, so a derive that changes none shows.
fn changes(state: &crate::ServeState) -> u64 {
    state.library.conn().total_changes()
}

/// Undo restores the whole Split: naming (official, raw), the Split's own
/// pair, puts the triangle back as it was, the host's panel marks as before,
/// and the next derive changes nothing.
#[tokio::test]
async fn undoing_official_and_raw_after_a_triangle_split_restores_the_whole_split() {
    let t = Triangle::new("undo-triangle-official");
    let (host, _, pairs) = the_raw_split_off_a_triangle(&t).await;
    let [official_raw, fan_raw, _] = pairs;

    let (status, body) = undo(&t.router, official_raw).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    the_triangle_as_before_the_split(&t, host, pairs);
    let hosts = panel(&t, host).await;
    assert_eq!(
        (marked(&hosts), &hosts["kept_apart"]),
        (
            vec![
                ("en".to_owned(), serde_json::Value::Null),
                (
                    "fan".to_owned(),
                    serde_json::json!({ "id": fan_raw, "score": 0.91, "accepted": false })
                ),
                (
                    "ja".to_owned(),
                    serde_json::json!({ "id": official_raw, "score": 0.93, "accepted": false })
                ),
            ],
            &serde_json::json!([])
        ),
        "{hosts}"
    );
    let before = changes(&t.state);
    derived(&t.state);
    assert_eq!(changes(&t.state), before, "the next derive changes nothing");
}

/// Naming (fan, raw), the other pair the same Split set apart, undoes the
/// same whole Split.
#[tokio::test]
async fn undoing_fan_and_raw_after_a_triangle_split_restores_the_whole_split_too() {
    let t = Triangle::new("undo-triangle-fan");
    let (host, _, pairs) = the_raw_split_off_a_triangle(&t).await;

    let (status, body) = undo(&t.router, pairs[1]).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    the_triangle_as_before_the_split(&t, host, pairs);
    let before = changes(&t.state);
    derived(&t.state);
    assert_eq!(changes(&t.state), before, "the next derive changes nothing");
}

/// Two Splits: the raw off the triangle, then the fan off the host, which
/// sets (official, fan) apart alone. Undoing the first leaves the second's
/// pair split: the raw is back, and the fan stays on a work of its own.
#[tokio::test]
async fn undoing_one_split_leaves_another_splits_pairs_split() {
    let t = Triangle::new("undo-one-of-two");
    let (host, _, [official_raw, fan_raw, official_fan]) = the_raw_split_off_a_triangle(&t).await;
    let (status, body) = split(&t.router, &t.state, official_fan, host, "fan").await;
    assert_eq!(
        status,
        StatusCode::OK,
        "the fixture: the second Split lands: {body}"
    );
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([official_fan]),
        "the fixture: the second Split sets (official, fan) apart alone: {body}"
    );

    let (status, body) = undo(&t.router, official_raw).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        pair_states(&t.state),
        [
            scored(official_raw),
            scored(fan_raw),
            split_by_the_admin(official_fan),
        ],
        "the first Split's pairs are scored, the second's split"
    );
    assert_eq!(holder(&t.state, &t.raw), host, "the raw is back");
    let fans = holder(&t.state, &t.fan);
    assert_ne!(fans, host, "the fan stays apart from the official volume");
    assert_eq!(
        joined_editions(&t.state, host),
        [keyed("en", None), keyed("ja", Some(official_raw))]
    );
}

/// Undo answers with the library it leaves: the pair joins again at once.
#[tokio::test]
async fn undo_rejoins_at_once() {
    let (router, state, _fixture, (en, ja, id)) = english_and_raw("undo-at-once");
    let host = holder(&state, &en);
    let (status, body) = split(&router, &state, id, host, "ja").await;
    assert_eq!(
        status,
        StatusCode::OK,
        "the fixture: the Split lands: {body}"
    );
    assert_ne!(holder(&state, &ja), host, "the fixture: the raw left");

    let (status, body) = undo(&router, id).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(json_of(&body)["derive"]["joined"], 1, "{body}");
    assert_eq!(holder(&state, &ja), host, "the raw is back");
    assert_eq!(
        joined_editions(&state, host),
        [keyed("en", None), keyed("ja", Some(id))]
    );
    assert_eq!(pair_states(&state), [scored(id)]);
}

/// Split and Undo derive the whole store, so each tries the job lock once and
/// refuses while a scan or another library job holds it, as a rule save does;
/// with the lock free, the same Split lands.
#[tokio::test]
async fn split_answers_409_while_the_job_lock_is_held() {
    let (router, state, _fixture, (en, ja, id)) = english_and_raw("split-busy");
    let host = holder(&state, &en);
    let held = test_support::holding_the_job(&state);

    let refused = [
        split(&router, &state, id, host, "ja").await,
        undo(&router, id).await,
    ];

    assert_eq!(
        refused,
        [
            (
                StatusCode::CONFLICT,
                "a scan or another library job is running; split again once it has finished"
                    .to_owned()
            ),
            (
                StatusCode::CONFLICT,
                "a scan or another library job is running; undo again once it has finished"
                    .to_owned()
            ),
        ]
    );
    assert_eq!(pair_states(&state), [scored(id)], "nothing split");
    assert_eq!(holder(&state, &ja), host, "the raw stays joined");

    drop(held);
    let (status, body) = split(&router, &state, id, host, "ja").await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

/// The derive lease covers a derive another process runs (O51): Split and
/// Undo refuse while it is held, as they refuse beside the job lock.
#[tokio::test]
async fn split_answers_409_while_another_derive_holds_the_lease() {
    let (router, state, _fixture, (en, ja, id)) = english_and_raw("split-leased");
    let host = holder(&state, &en);
    let held = test_support::holding_the_lease(&state.library);

    let refused = [
        split(&router, &state, id, host, "ja").await.0,
        undo(&router, id).await.0,
    ];

    assert_eq!(refused, [StatusCode::CONFLICT, StatusCode::CONFLICT]);
    assert_eq!(pair_states(&state), [scored(id)], "nothing split");
    assert_eq!(holder(&state, &ja), host, "the raw stays joined");

    drop(held);
    let (status, body) = split(&router, &state, id, host, "ja").await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

/// Each request names what the store does not hold as a Split needs it, and
/// is a 404 that splits nothing: pair 9999, on both routes; the raw's edition
/// under Oshi v02, whose work holds no `ja` edition (by key alone, Oshi v01's
/// would be found); the fan's edition of two parts, which no derive marks, so
/// it is marked here with the pair naming one of them and only its count
/// refuses it; Oshi v02's English edition, which no pair joined; and the
/// Korean translation, which moved with the raw's group and carries the pair
/// that names the raw, not it.
#[tokio::test]
async fn a_split_naming_what_the_store_does_not_hold_is_a_404_and_splits_nothing() {
    const OSHI_2: &str = "Oshi/v02/Oshi v02.cbz";
    const SCANS_A: &str = "Our Star/v01/Our Star v01 part1.cbz";
    const SCANS_B: &str = "Our Star/v01/Our Star v01 part2.cbz";
    let (router, state, _fixture, digests) = shelved(
        "split-not-found",
        &[
            ("Volumes", VOLUMES, &[OSHI, OSHI_2]),
            ("Fan", FAN, &[SCANS_A, SCANS_B]),
            ("Raw", RAW, &[OSHINOKO]),
            ("Scans", KOREAN_SCANS, &[OSHINOKO]),
        ],
    );
    let (en, ja) = (
        &digests[&at("Volumes", OSHI)],
        &digests[&at("Raw", OSHINOKO)],
    );
    let joins = pair(&state, en, ja, 0.95);
    let shared = digests[&at("Fan", SCANS_A)]
        .clone()
        .min(digests[&at("Fan", SCANS_B)].clone());
    let sharing = pair(&state, en, &shared, 0.95);
    derived(&state);
    let host = holder(&state, en);
    let (second, scans) = (
        holder(&state, &digests[&at("Volumes", OSHI_2)]),
        holder(&state, &shared),
    );
    assert_eq!(
        (
            joined_editions(&state, host),
            joined_editions(&state, second)
        ),
        (
            vec![
                keyed("en", None),
                keyed("ja", Some(joins)),
                keyed("ko", Some(joins))
            ],
            vec![keyed("en", None)]
        ),
        "the fixture: the raw's group joined Oshi v01's work, and Oshi v02's holds only English"
    );
    state
        .library
        .conn()
        .execute(
            "UPDATE edition SET joined_by = ?1 WHERE work_id = ?2 AND key = 'fan'",
            [sharing, scans],
        )
        .expect("marks the fan's edition of two files");
    let named =
        |work: i64, key: &str| serde_json::json!({ "work": slug(&state, work), "edition": key });

    for (method, path, body) in [
        (
            Method::POST,
            "/api/library/matches/9999/split".to_owned(),
            named(host, "ja"),
        ),
        (
            Method::DELETE,
            "/api/library/matches/9999/split".to_owned(),
            serde_json::Value::Null,
        ),
        (
            Method::POST,
            format!("/api/library/matches/{joins}/split"),
            named(second, "ja"),
        ),
        (
            Method::POST,
            format!("/api/library/matches/{sharing}/split"),
            named(scans, "fan"),
        ),
        (
            Method::POST,
            format!("/api/library/matches/{joins}/split"),
            named(second, "en"),
        ),
        (
            Method::POST,
            format!("/api/library/matches/{joins}/split"),
            named(host, "ko"),
        ),
    ] {
        let response = send_json(&router, method.clone(), &path, &body).await;
        let status = response.status();
        let text = test_support::body_string(response).await;
        assert_eq!(
            status,
            StatusCode::NOT_FOUND,
            "{method} {path} {body}: {text}"
        );
        assert_eq!(
            pair_states(&state),
            [scored(joins), scored(sharing)],
            "{method} {path} {body} split nothing"
        );
        assert_eq!(
            holder(&state, ja),
            host,
            "{method} {path} {body}: the raw stays"
        );
    }
}

/// Names put the raw on the English volume's work, so the pair between them
/// at the bar joined nothing and marks neither edition: a Split naming either
/// is a 404, as the mark the panel shows is the pair it names.
#[tokio::test]
async fn a_split_naming_an_edition_its_pair_did_not_join_is_a_404() {
    let (router, state, _fixture, digests) = shelved(
        "split-not-joined",
        &[("Volumes", VOLUMES, &[OSHI]), ("Raw", RAW, &[OSHI])],
    );
    let (en, ja) = (&digests[&at("Volumes", OSHI)], &digests[&at("Raw", OSHI)]);
    let id = pair(&state, en, ja, 0.95);
    derived(&state);
    let work = holder(&state, en);
    assert_eq!(
        (holder(&state, ja), joined_editions(&state, work)),
        (work, vec![keyed("en", None), keyed("ja", None)]),
        "the fixture: names put both on one work, and no join marks either"
    );

    for key in ["ja", "en"] {
        let (status, body) = split(&router, &state, id, work, key).await;

        assert_eq!(status, StatusCode::NOT_FOUND, "{key}: {body}");
        assert_eq!(pair_states(&state), [scored(id)], "{key}: nothing split");
        assert_eq!(holder(&state, ja), work, "{key}: the raw stays");
    }
}

/// A Split splits only what would join the file to its work again. The raw
/// joins Oshi v01 at 0.95, pairs at 0.7 with the alt edition names put on that
/// work, and at 0.9 with Other v01, which the English key Oshi v01 holds kept
/// it from joining. Both stay scored, and the raw then joins Other v01.
#[tokio::test]
async fn a_split_leaves_a_pair_under_the_bar_and_a_pair_with_another_work_scored() {
    const OTHER: &str = "Other/v01/Other v01.cbz";
    let (router, state, _fixture, digests) = shelved(
        "split-scope",
        &[
            ("Volumes", VOLUMES, &[OSHI, OTHER]),
            ("Fan", FAN, &[OSHI]),
            ("Raw", RAW, &[OSHINOKO]),
        ],
    );
    let (en, fan, other, ja) = (
        &digests[&at("Volumes", OSHI)],
        &digests[&at("Fan", OSHI)],
        &digests[&at("Volumes", OTHER)],
        &digests[&at("Raw", OSHINOKO)],
    );
    let joins = pair(&state, en, ja, 0.95);
    let under = pair(&state, fan, ja, 0.7);
    let elsewhere = pair(&state, other, ja, 0.9);
    derived(&state);
    let (host, second) = (holder(&state, en), holder(&state, other));
    assert_eq!(
        (
            holder(&state, fan),
            holder(&state, ja),
            joined_editions(&state, host),
            joined_editions(&state, second),
        ),
        (
            host,
            host,
            vec![
                keyed("en", None),
                keyed("fan", None),
                keyed("ja", Some(joins))
            ],
            vec![keyed("en", None)],
        ),
        "the fixture: the raw joined Oshi v01, where names put the alt edition, \
         and Other v01 holds only its own"
    );

    let (status, body) = split(&router, &state, joins, host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([joins]),
        "{body}"
    );
    assert_eq!(
        pair_states(&state),
        [split_by_the_admin(joins), scored(under), scored(elsewhere)]
    );
    assert_eq!(
        joined_editions(&state, host),
        [keyed("en", None), keyed("fan", None)]
    );
    assert_eq!(holder(&state, ja), second, "the raw joins Other v01");
    assert_eq!(
        joined_editions(&state, second),
        [keyed("en", None), keyed("ja", Some(elsewhere))]
    );
}

// --- The admin's pick -------------------------------------------------------

const OSHI_B: &str = "Oshi/v01/Oshi v01b.cbz";
const OSHI_V02: &str = "Oshi/v02/Oshi v02.cbz";

/// Oshi v01 and v01b, three pages each, so v01 shows by its name and v01b is
/// its spare, beside Oshi v02, a work of its own: the router, the store, and
/// the three digests.
fn two_copies(
    label: &str,
) -> (
    axum::Router,
    std::sync::Arc<crate::ServeState>,
    test_support::Fixture,
    (String, String, String),
) {
    let (router, state, fixture, digests) =
        shelved(label, &[("Volumes", VOLUMES, &[OSHI, OSHI_B, OSHI_V02])]);
    let (v01, v01b, v02) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("Volumes", OSHI_B)].clone(),
        digests[&at("Volumes", OSHI_V02)].clone(),
    );
    let work = holder(&state, &v01);
    assert_ne!(
        work,
        holder(&state, &v02),
        "the fixture: v02 is another work"
    );
    assert_eq!(
        (shown(&state, work), spared(&state, work)),
        (vec![v01.clone()], vec![v01b.clone()]),
        "the fixture: v01 shows and v01b is its spare"
    );
    (router, state, fixture, (v01, v01b, v02))
}

/// The digests work `work`'s editions show, by key and order.
fn shown(state: &crate::ServeState, work: i64) -> Vec<String> {
    let conn = state.library.conn();
    conn.prepare(
        "SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
    )
    .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
    .expect("the work's members")
}

/// The digests work `work`'s editions hold as spares.
fn spared(state: &crate::ServeState, work: i64) -> Vec<String> {
    let conn = state.library.conn();
    conn.prepare(
        "SELECT s.sha256 FROM spare s JOIN edition e ON e.id = s.edition_id
          WHERE e.work_id = ?1 ORDER BY e.key, s.ordinal",
    )
    .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
    .expect("the work's spares")
}

/// Every pick, as its digest and who made it, oldest first.
fn picks_stored(state: &crate::ServeState) -> Vec<(String, Option<i64>)> {
    let conn = state.library.conn();
    conn.prepare("SELECT sha256, picked_by FROM copy_pick ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("the picks")
}

/// A copy chosen in the panel: a pick of `digest` naming edition `key` of the work at
/// `slug`, its status and body.
async fn show_copy(
    router: &axum::Router,
    digest: &str,
    slug: &str,
    key: &str,
) -> (StatusCode, String) {
    let body = serde_json::json!({ "work": slug, "edition": key });
    let response = send_json(
        router,
        Method::POST,
        &format!("/api/library/copies/{digest}/pick"),
        &body,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

/// Automatic chosen in the panel: the pick of `digest` deleted, its status and
/// body.
async fn use_the_automatic_pick(router: &axum::Router, digest: &str) -> (StatusCode, String) {
    let response = send_json(
        router,
        Method::DELETE,
        &format!("/api/library/copies/{digest}/pick"),
        &serde_json::Value::Null,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

/// The answer is the library the next page load shows: v01b shows before
/// any later derive, and the set holds one pick, the admin's of v01b, where
/// an earlier pick of v01 stood.
#[tokio::test]
async fn showing_a_copy_derives_at_once() {
    let (router, state, _fixture, (v01, v01b, _)) = two_copies("pick-at-once");
    let work = holder(&state, &v01);
    taiyaku_library::copies::put_pick(&state.library.conn(), &v01, None, &[])
        .expect("an earlier pick of v01");
    derived(&state);
    assert_eq!(
        picks_stored(&state),
        [(v01.clone(), None)],
        "the fixture: v01's pick"
    );

    let (status, body) = show_copy(&router, &v01b, &slug(&state, work), "en").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["derive"]["spares"],
        1,
        "the derive's report: {body}"
    );
    assert_eq!(
        (shown(&state, work), spared(&state, work)),
        (vec![v01b.clone()], vec![v01]),
        "v01b shows and v01 is its spare"
    );
    assert_eq!(
        picks_stored(&state),
        [(v01b, ADMIN)],
        "one pick, the admin's"
    );
}

// --- A route that derives answers once a reader is served what it wrote ----

/// A router over `state`'s store through a live registry, as `serve` runs
/// one, where [`shelved`] serves a fixed one. No refresher ticks here, so
/// what a page load reads after an answer is what the route refreshed.
fn served_live(
    state: &crate::ServeState,
    fixture: &test_support::Fixture,
) -> (axum::Router, std::sync::Arc<crate::ServeState>) {
    let works = crate::Works::library(&state.library).expect("a live registry");
    test_support::router_over(std::sync::Arc::clone(&state.library), works, fixture)
}

/// The document a reader is sent for the work at `slug`: each edition's key
/// and its members' digests.
async fn the_readers_document(router: &axum::Router, slug: &str) -> Vec<(String, Vec<String>)> {
    let document = get_json(router, &format!("/api/works/{slug}")).await;
    let editions = (document["editions"].as_object())
        .unwrap_or_else(|| panic!("a work's document: {document}"));
    (editions.iter())
        .map(|(key, edition)| {
            let members = (edition["members"].as_array().into_iter().flatten())
                .map(|member| member["sha256"].as_str().unwrap_or_default().to_owned())
                .collect();
            (key.clone(), members)
        })
        .collect()
}

/// The edition `key` showing `digests`, as [`the_readers_document`] reads it.
fn showing(key: &str, digests: &[&str]) -> (String, Vec<String>) {
    (
        key.to_owned(),
        digests.iter().map(|&d| d.to_owned()).collect(),
    )
}

/// The fixture account's places on the work at `slug` as it is answered:
/// each one's edition, slot and the page its `at` names.
async fn the_readers_places(
    router: &axum::Router,
    slug: &str,
) -> Vec<(String, u64, serde_json::Value)> {
    let answer = get_json(router, &format!("/api/works/{slug}/progress")).await;
    (answer["positions"].as_array().into_iter().flatten())
        .map(|place| {
            (
                place["edition"].as_str().unwrap_or_default().to_owned(),
                place["slot"].as_u64().unwrap_or(u64::MAX),
                place["at"].clone(),
            )
        })
        .collect()
}

/// Page `page` of the file `digest`, as a place's `at` names it.
fn page_of(digest: &str, page: u32) -> serde_json::Value {
    serde_json::json!({ "sha256": digest, "nth": 0, "page": page })
}

/// The fixture account's place on work `work`'s edition `key` at slot 2, its
/// row naming page 2 (index 1) of `digest`. The stored slot is not that
/// page's, as after a stitched edition's upgrade, so a place opened from a
/// document that does not hold the page shows: it opens slot 2, not 1.
fn a_place_on_page_2(state: &crate::ServeState, work: i64, key: &str, digest: &str) {
    state
        .library
        .conn()
        .execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, at_sha256, at_nth, at_page)
             VALUES (1, ?1, ?2, 2, ?3, 0, 1)
             ON CONFLICT (user_id, work_id, edition) DO UPDATE
             SET slot = 2, at_sha256 = ?3, at_nth = 0, at_page = 1",
            rusqlite::params![work, key, digest],
        )
        .expect("writes the place");
}

/// A pick answers once a reader is served the copy it shows: the
/// work's document holds v01b alone, and a place on v01b's page 2 opens that
/// page's slot, 1. From the document before the pick it would open slot 2,
/// as the page is then neither a member's there nor a spare's in the store.
#[tokio::test]
async fn once_a_pick_answers_the_reader_is_served_the_picked_copy() {
    let (_, fixed, fixture, (v01, v01b, _)) = two_copies("pick-served");
    let work = holder(&fixed, &v01);
    a_place_on_page_2(&fixed, work, "en", &v01b);
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01])],
        "the fixture: v01 shows"
    );

    let (status, body) = show_copy(&router, &v01b, &slug, "en").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01b])],
        "the reader's document shows v01b"
    );
    assert_eq!(
        the_readers_places(&router, &slug).await,
        [("en".to_owned(), 1, page_of(&v01b, 1))],
        "the place opens v01b's page 2"
    );
}

/// Undoing the pick answers once a reader is served the copy the order picks,
/// v01, and a place on v01's page 2 opens slot 1.
#[tokio::test]
async fn once_the_automatic_pick_answers_the_reader_is_served_its_copy() {
    let (_, fixed, fixture, (v01, v01b, _)) = two_copies("unpick-served");
    let work = holder(&fixed, &v01);
    taiyaku_library::copies::put_pick(&fixed.library.conn(), &v01b, ADMIN, &[])
        .expect("a pick of v01b");
    derived(&fixed);
    a_place_on_page_2(&fixed, work, "en", &v01);
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01b])],
        "the fixture: the pick shows v01b"
    );

    let (status, body) = use_the_automatic_pick(&router, &v01b).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01])],
        "the reader's document shows v01"
    );
    assert_eq!(
        the_readers_places(&router, &slug).await,
        [("en".to_owned(), 1, page_of(&v01, 1))],
        "the place opens v01's page 2"
    );
}

/// The copies switch answers once a reader is served each copy as an edition:
/// v01 keyed `en` and v01b `en-2`, and a place waiting on `en-2` at v01b's
/// page 2 opens slot 1. From the document before the switch it would open
/// its stored slot, 2, on a key that document does not hold.
#[tokio::test]
async fn once_the_copies_switch_answers_the_reader_is_served_each_copy() {
    let (_, fixed, fixture, (v01, v01b, _)) = two_copies("switch-served");
    let work = holder(&fixed, &v01);
    a_place_on_page_2(&fixed, work, "en-2", &v01b);
    let library = manga(&fixed);
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);

    let response = send_json(
        &router,
        Method::PATCH,
        &format!("/api/library/libraries/{library}"),
        &serde_json::json!({ "each_copy_an_edition": true }),
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01]), showing("en-2", &[&v01b])],
        "the reader's document shows each copy"
    );
    assert_eq!(
        the_readers_places(&router, &slug).await,
        [("en-2".to_owned(), 1, page_of(&v01b, 1))],
        "the place opens v01b's page 2"
    );
}

/// Library `Manga`'s id.
fn manga(state: &crate::ServeState) -> i64 {
    state
        .library
        .conn()
        .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
            r.get(0)
        })
        .expect("the library")
}

/// The copies switch turned off answers once a reader is served the shown
/// copy alone: `en-2` is retired, its copy a spare again, so the document
/// holds `en` and v01, and the place on `en-2` waits at its stored slot,
/// answered without the page it names, a spare's. From the document before
/// the switch a reader would be served v01b, a spare, through an edition the
/// store no longer holds.
#[tokio::test]
async fn once_the_copies_switch_is_turned_off_the_reader_is_served_the_shown_copy_alone() {
    let (_, fixed, fixture, (v01, v01b, _)) = two_copies("switch-off-served");
    let work = holder(&fixed, &v01);
    let library = manga(&fixed);
    taiyaku_library::libraries::set_each_copy_an_edition(&fixed.library.conn(), library, true)
        .expect("each copy an edition");
    derived(&fixed);
    a_place_on_page_2(&fixed, work, "en-2", &v01b);
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);
    assert_eq!(
        (
            the_readers_document(&router, &slug).await,
            the_readers_places(&router, &slug).await
        ),
        (
            vec![showing("en", &[&v01]), showing("en-2", &[&v01b])],
            vec![("en-2".to_owned(), 1, page_of(&v01b, 1))]
        ),
        "the fixture: each copy an edition, the place on v01b's page 2"
    );

    let response = send_json(
        &router,
        Method::PATCH,
        &format!("/api/library/libraries/{library}"),
        &serde_json::json!({ "each_copy_an_edition": false }),
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (shown(&state, work), spared(&state, work)),
        (vec![v01.clone()], vec![v01b.clone()]),
        "the store: v01 shows and v01b is its spare again"
    );
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01])],
        "the reader's document shows v01 alone"
    );
    assert_eq!(
        the_readers_places(&router, &slug).await,
        [("en-2".to_owned(), 2, serde_json::Value::Null)],
        "the place waits on the retired key at its stored slot, its page unnamed: v01b is a spare"
    );
}

/// A rule save answers once a reader is served what its derive wrote: a rule
/// keying v01b `b` takes it out of v01's set, so the document holds both
/// editions and a place waiting on `b` at v01b's page 2 opens slot 1.
#[tokio::test]
async fn once_a_rule_save_answers_the_reader_is_served_what_it_derived() {
    let (_, fixed, fixture, (v01, v01b, _)) = two_copies("rules-served");
    let work = holder(&fixed, &v01);
    a_place_on_page_2(&fixed, work, "b", &v01b);
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01])],
        "the fixture: v01 shows"
    );
    let mut rules = get_json(&router, "/api/library/rules").await["rules"].clone();
    (rules.as_array_mut().expect("the rule list")).push(serde_json::json!({
        "ordinal": 99, "enabled": true, "root_id": null, "kind": "regex",
        "pattern": "v01b", "match_on": "name", "set_edition_key": "b",
    }));

    let response = send_json(
        &router,
        Method::PUT,
        "/api/library/rules",
        &serde_json::json!({ "rules": rules }),
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("b", &[&v01b]), showing("en", &[&v01])],
        "the reader's document shows v01b under its own key"
    );
    assert_eq!(
        the_readers_places(&router, &slug).await,
        [("b".to_owned(), 1, page_of(&v01b, 1))],
        "the place opens v01b's page 2"
    );
}

/// Removing the directory of the shown copy answers once a reader is served
/// the copy left: v01 sat in `More` and showed, v01b in `Volumes` its spare,
/// so the document holds v01b and a place on v01b's page 2 opens slot 1. From
/// the document before the removal a reader would be sent a file the store
/// no longer holds.
#[tokio::test]
async fn once_a_directory_removal_answers_the_reader_is_served_the_copy_left() {
    let (_, fixed, fixture, digests) = shelved(
        "directory-removal-served",
        &[
            ("Volumes", VOLUMES, &[OSHI_B, OSHI_V02]),
            ("More", VOLUMES, &[OSHI]),
        ],
    );
    let (v01, v01b) = (
        digests[&at("More", OSHI)].clone(),
        digests[&at("Volumes", OSHI_B)].clone(),
    );
    let work = holder(&fixed, &v01);
    assert_eq!(
        (shown(&fixed, work), spared(&fixed, work)),
        (vec![v01.clone()], vec![v01b.clone()]),
        "the fixture: v01 shows and v01b is its spare"
    );
    a_place_on_page_2(&fixed, work, "en", &v01b);
    let more: i64 = (fixed.library.conn())
        .query_row("SELECT id FROM root WHERE path LIKE '%/More'", [], |r| {
            r.get(0)
        })
        .expect("the directory");
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01])],
        "the fixture: the reader is served v01"
    );

    let response = send_json(
        &router,
        Method::DELETE,
        &format!("/api/library/roots/{more}"),
        &serde_json::Value::Null,
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01b])],
        "the reader's document shows v01b"
    );
    assert_eq!(
        the_readers_places(&router, &slug).await,
        [("en".to_owned(), 1, page_of(&v01b, 1))],
        "the place opens v01b's page 2"
    );
}

/// Removing the library answers once its works are gone from what a reader
/// is served: the work's document is a 404, where the registry from before
/// the removal still answered it.
#[tokio::test]
async fn once_a_library_removal_answers_its_works_are_served_no_more() {
    let (_, fixed, fixture, (v01, _, _)) = two_copies("library-removal-served");
    let work = holder(&fixed, &v01);
    let library = manga(&fixed);
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01])],
        "the fixture: the reader is served v01"
    );

    let response = send_json(
        &router,
        Method::DELETE,
        &format!("/api/library/libraries/{library}"),
        &serde_json::Value::Null,
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        test_support::get(&router, &format!("/api/works/{slug}"))
            .await
            .status(),
        StatusCode::NOT_FOUND,
        "the work's document is served no more"
    );
}

/// Library `Kids`, holding no directory, and `kid`, an account granted it
/// alone: both ids.
fn kids_and_its_reader(state: &crate::ServeState) -> (i64, i64) {
    let conn = state.library.conn();
    conn.execute("INSERT INTO library (name) VALUES ('Kids')", [])
        .expect("makes Kids");
    let kids = conn.last_insert_rowid();
    let kid = taiyaku_library::account::add(&conn, "kid", "pw", "user").expect("adds kid");
    taiyaku_library::account::grant_library(&conn, kid, kids).expect("grants Kids");
    (kids, kid)
}

/// The id of [`shelved`]'s directory `name`.
fn directory(state: &crate::ServeState, name: &str) -> i64 {
    (state.library.conn())
        .query_row(
            "SELECT id FROM root WHERE path LIKE '%/' || ?1",
            [name],
            |r| r.get(0),
        )
        .expect("the directory")
}

/// Work `work`'s editions as stored: each key and its members' digests.
fn the_editions(state: &crate::ServeState, work: i64) -> Vec<(String, Vec<String>)> {
    let conn = state.library.conn();
    let keys: Vec<String> = conn
        .prepare("SELECT key FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
        .expect("the work's editions");
    (keys.into_iter())
        .map(|key| {
            let members = conn
                .prepare(
                    "SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
                      WHERE e.work_id = ?1 AND e.key = ?2 ORDER BY m.ordinal",
                )
                .and_then(|mut stmt| {
                    stmt.query_map(rusqlite::params![work, key], |r| r.get(0))?
                        .collect()
                })
                .expect("the edition's members");
            (key, members)
        })
        .collect()
}

/// Each edition key and member digest library `library` reaches through a
/// directory holding the member's file.
fn reached_by(state: &crate::ServeState, library: i64) -> Vec<(String, String)> {
    let conn = state.library.conn();
    conn.prepare(
        "SELECT DISTINCT e.key, m.sha256 FROM member m
           JOIN edition e ON e.id = m.edition_id
           JOIN member_root mr ON mr.member_id = m.id
           JOIN library_root lr ON lr.root_id = mr.root_id
          WHERE lr.library_id = ?1 ORDER BY e.key, m.sha256",
    )
    .and_then(|mut stmt| {
        stmt.query_map([library], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect()
    })
    .expect("the members the library reaches")
}

/// A router over `state` signed in as account `user`.
fn signed_in_as(state: &std::sync::Arc<crate::ServeState>, user: i64) -> axum::Router {
    let router = crate::build_router(std::sync::Arc::clone(state));
    test_support::authenticating_as(router, &state.library, user)
}

/// A derive of the store as it stands writes nothing.
fn a_second_derive_writes_nothing(state: &crate::ServeState) {
    let before = changes(state);
    derived(state);
    assert_eq!(changes(state), before, "a second derive writes nothing");
}

/// A move answers once a reader of the library it joins is served the copy
/// it brought: `More`'s v01b is v01's spare while `Manga`, which reaches
/// v01 too, holds it; moved into `Kids`, which reaches v01b alone, v01b is
/// an edition of its own, `en-2`, which Kids reaches and its reader is
/// served. From the store before the move that reader is served nothing.
#[tokio::test]
async fn once_a_move_answers_the_library_it_joins_is_served_the_copy_it_brought() {
    let (_, fixed, fixture, digests) = shelved(
        "move-served",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let (v01, v01b) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("More", OSHI_B)].clone(),
    );
    let work = holder(&fixed, &v01);
    assert_eq!(
        (shown(&fixed, work), spared(&fixed, work)),
        (vec![v01.clone()], vec![v01b.clone()]),
        "the fixture: v01 shows and v01b is its spare"
    );
    let (kids, kid) = kids_and_its_reader(&fixed);
    let (more, from) = (directory(&fixed, "More"), manga(&fixed));
    let (router, state) = served_live(&fixed, &fixture);
    let reader = signed_in_as(&state, kid);
    let slug = slug(&state, work);
    assert_eq!(
        get(&reader, &format!("/api/works/{slug}")).await.status(),
        StatusCode::NOT_FOUND,
        "the fixture: Kids' reader is served no edition of the work"
    );

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/roots/{more}/move"),
        &serde_json::json!({ "from": from, "library": kids }),
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (the_editions(&state, work), spared(&state, work)),
        (
            vec![showing("en", &[&v01]), showing("en-2", &[&v01b])],
            vec![]
        ),
        "v01b is an edition of its own and no file is a spare"
    );
    assert_eq!(
        reached_by(&state, kids),
        [("en-2".to_owned(), v01b.clone())],
        "Kids reaches v01b's member"
    );
    assert_eq!(
        the_readers_document(&reader, &slug).await,
        [showing("en-2", &[&v01b])],
        "Kids' reader is served en-2"
    );
    a_second_derive_writes_nothing(&state);
}

/// Remove from this library answers once a reader of the library it leaves
/// is served the copy that library still reaches: `Kids` and `Manga` each
/// hold `Volumes` and `More`, so v01b is v01's spare; with `Volumes`
/// removed from Kids, Kids reaches v01b alone, an edition of its own,
/// `en-2`, which its reader is served in v01's place. From the store before
/// the unlink that reader is served v01, a file Kids no longer reaches.
#[tokio::test]
async fn once_an_unlink_answers_the_library_it_leaves_is_served_the_copy_it_reaches() {
    let (_, fixed, fixture, digests) = shelved(
        "unlink-served",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let (v01, v01b) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("More", OSHI_B)].clone(),
    );
    let work = holder(&fixed, &v01);
    let (kids, kid) = kids_and_its_reader(&fixed);
    (fixed.library.conn())
        .execute(
            "INSERT INTO library_root (library_id, root_id) SELECT ?1, id FROM root",
            [kids],
        )
        .expect("Kids holds both directories");
    derived(&fixed);
    assert_eq!(
        (shown(&fixed, work), spared(&fixed, work)),
        (vec![v01.clone()], vec![v01b.clone()]),
        "the fixture: v01 shows and v01b is its spare"
    );
    let volumes = directory(&fixed, "Volumes");
    let (router, state) = served_live(&fixed, &fixture);
    let reader = signed_in_as(&state, kid);
    let slug = slug(&state, work);
    assert_eq!(
        the_readers_document(&reader, &slug).await,
        [showing("en", &[&v01])],
        "the fixture: Kids' reader is served v01"
    );

    let response = send_json(
        &router,
        Method::DELETE,
        &format!("/api/library/libraries/{kids}/dirs/{volumes}"),
        &serde_json::Value::Null,
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (the_editions(&state, work), spared(&state, work)),
        (
            vec![showing("en", &[&v01]), showing("en-2", &[&v01b])],
            vec![]
        ),
        "v01b is an edition of its own and no file is a spare"
    );
    assert_eq!(
        reached_by(&state, kids),
        [("en-2".to_owned(), v01b.clone())],
        "Kids reaches v01b's member"
    );
    assert_eq!(
        the_readers_document(&reader, &slug).await,
        [showing("en-2", &[&v01b])],
        "Kids' reader is served en-2"
    );
    a_second_derive_writes_nothing(&state);
}

/// Adding a directory another library holds answers once a reader of the
/// library it joins is served the copy it brought: `Manga` holds `Volumes`
/// and `More`, so v01b is v01's spare; with More linked into `Kids`, which
/// reaches v01b alone, v01b is an edition of its own, `en-2`, which Kids
/// reaches and its reader is served. From the store before the link that
/// reader is served nothing.
#[tokio::test]
async fn once_a_link_answers_the_library_it_joins_is_served_the_copy_it_brought() {
    let (_, fixed, fixture, digests) = shelved(
        "link-served",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let (v01, v01b) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("More", OSHI_B)].clone(),
    );
    let work = holder(&fixed, &v01);
    assert_eq!(
        (shown(&fixed, work), spared(&fixed, work)),
        (vec![v01.clone()], vec![v01b.clone()]),
        "the fixture: v01 shows and v01b is its spare"
    );
    let (kids, kid) = kids_and_its_reader(&fixed);
    let more = directory(&fixed, "More");
    let more_path: String = (fixed.library.conn())
        .query_row("SELECT path FROM root WHERE id = ?1", [more], |r| r.get(0))
        .expect("More's path");
    let (router, state) = served_live(&fixed, &fixture);
    let reader = signed_in_as(&state, kid);
    let slug = slug(&state, work);
    assert_eq!(
        get(&reader, &format!("/api/works/{slug}")).await.status(),
        StatusCode::NOT_FOUND,
        "the fixture: Kids' reader is served no edition of the work"
    );

    let response = send_json(
        &router,
        Method::POST,
        &format!("/api/library/libraries/{kids}/dirs"),
        &serde_json::json!({ "path": more_path }),
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (the_editions(&state, work), spared(&state, work)),
        (
            vec![showing("en", &[&v01]), showing("en-2", &[&v01b])],
            vec![]
        ),
        "v01b is an edition of its own and no file is a spare"
    );
    assert_eq!(
        reached_by(&state, kids),
        [("en-2".to_owned(), v01b.clone())],
        "Kids reaches v01b's member"
    );
    assert_eq!(
        the_readers_document(&reader, &slug).await,
        [showing("en-2", &[&v01b])],
        "Kids' reader is served en-2"
    );
    a_second_derive_writes_nothing(&state);
}

/// Making a library with a directory another library holds answers once a
/// reader of the new library is served the copy that directory brought, as
/// an add of the same directory does: `Manga` holds `Volumes` and `More`, so
/// v01b is v01's spare; `Kids`, made with More alone, reaches v01b alone, so
/// v01b is an edition of its own, `en-2`, which Kids reaches and its reader is
/// served. From the store before the creation that reader would be served
/// nothing (a 404).
#[tokio::test]
async fn once_a_library_made_with_a_held_directory_answers_its_reader_is_served_that_copy() {
    let (_, fixed, fixture, digests) = shelved(
        "create-link-served",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let (v01, v01b) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("More", OSHI_B)].clone(),
    );
    let work = holder(&fixed, &v01);
    assert_eq!(
        (shown(&fixed, work), spared(&fixed, work)),
        (vec![v01.clone()], vec![v01b.clone()]),
        "the fixture: v01 shows and v01b is its spare"
    );
    let kid = taiyaku_library::account::add(&fixed.library.conn(), "kid", "pw", "user")
        .expect("adds kid");
    let more_path = path_of(&fixed, "More");
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);

    let response = send_json(
        &router,
        Method::POST,
        "/api/library/libraries",
        &serde_json::json!({ "name": "Kids", "dirs": [more_path] }),
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let kids = library_called(&state, "Kids").expect("Kids is made");
    taiyaku_library::account::grant_library(&state.library.conn(), kid, kids).expect("grants Kids");
    let reader = signed_in_as(&state, kid);
    assert_eq!(
        (the_editions(&state, work), spared(&state, work)),
        (
            vec![showing("en", &[&v01]), showing("en-2", &[&v01b])],
            vec![]
        ),
        "v01b is an edition of its own and no file is a spare"
    );
    assert_eq!(
        reached_by(&state, kids),
        [("en-2".to_owned(), v01b.clone())],
        "Kids reaches v01b's member"
    );
    assert_eq!(
        the_readers_document(&reader, &slug).await,
        [showing("en-2", &[&v01b])],
        "Kids' reader is served en-2"
    );
    a_second_derive_writes_nothing(&state);
}

/// Making a library with a directory another library holds derives the whole
/// store, so it tries the job lock once and refuses while a scan or another
/// library job holds it, as an add of the same directory does: no library is
/// made and nothing is written. With the lock free, the same request makes it.
#[tokio::test]
async fn making_a_library_with_a_held_directory_answers_409_while_the_job_lock_is_held() {
    let (router, state, _fixture, digests) = shelved(
        "create-link-busy",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let work = holder(&state, &digests[&at("Volumes", OSHI)]);
    let asked = serde_json::json!({ "name": "Kids", "dirs": [path_of(&state, "More")] });
    let stored = || {
        (
            the_links(&state),
            the_editions(&state, work),
            spared(&state, work),
        )
    };
    let before = stored();
    let held = test_support::holding_the_job(&state);

    let response = send_json(&router, Method::POST, "/api/library/libraries", &asked).await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    let refused: serde_json::Value = serde_json::from_str(&body).unwrap_or_default();
    assert_eq!(
        (status, refused["error"].as_str()),
        (
            StatusCode::CONFLICT,
            Some("a scan or another library job is running; make the library once it has finished")
        ),
        "{body}"
    );
    assert_eq!(library_called(&state, "Kids"), None, "no library is made");
    assert_eq!(stored(), before, "no link is made and nothing is derived");

    drop(held);
    let response = send_json(&router, Method::POST, "/api/library/libraries", &asked).await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(library_called(&state, "Kids").is_some(), "Kids is made");
}

/// Making a library with new directories alone derives nothing, as before:
/// each new directory is derived at the end of its scan. So it takes no job
/// lock and is made while a scan or another library job holds it, with each
/// directory's watch probe in its answer. Made with a new directory beside a
/// held one, the new one is still answered with its probe, which runs after
/// the store has committed.
#[tokio::test]
async fn making_a_library_with_new_directories_alone_takes_no_job_lock() {
    let (router, state, fixture, _) = shelved(
        "create-new-unchanged",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let new = |name: &str| {
        let at = fixture.path().join(name);
        std::fs::create_dir_all(&at).expect("makes the new directory");
        at.to_string_lossy().into_owned()
    };
    let made = |status: StatusCode, body: &str| {
        assert_eq!(status, StatusCode::OK, "{body}");
        let made: serde_json::Value = serde_json::from_str(body).expect("an answer");
        (made["added"].as_array().into_iter().flatten())
            .map(|added| {
                (
                    added["watching"].is_boolean(),
                    added["also_in"].as_array().map_or(0, Vec::len),
                )
            })
            .collect::<Vec<_>>()
    };
    let held = test_support::holding_the_job(&state);

    let response = send_json(
        &router,
        Method::POST,
        "/api/library/libraries",
        &serde_json::json!({ "name": "Fresh", "dirs": [new("Fresh")] }),
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(
        made(status, &body),
        [(true, 0)],
        "made while the lock is held, its new directory probed"
    );
    drop(held);
    let response = send_json(
        &router,
        Method::POST,
        "/api/library/libraries",
        &serde_json::json!({ "name": "Mixed", "dirs": [new("Mixed"), path_of(&state, "More")] }),
    )
    .await;
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(
        made(status, &body),
        [(true, 0), (false, 1)],
        "beside a link, the new directory probed and the held one linked"
    );
}

/// The path of [`shelved`]'s directory `name`, as a request names it.
fn path_of(state: &crate::ServeState, name: &str) -> String {
    let id = directory(state, name);
    (state.library.conn())
        .query_row("SELECT path FROM root WHERE id = ?1", [id], |r| r.get(0))
        .expect("the directory's path")
}

/// Each library's name with each directory it holds, by id.
fn the_links(state: &crate::ServeState) -> Vec<(String, i64)> {
    (state.library.conn())
        .prepare(
            "SELECT l.name, lr.root_id FROM library l
               JOIN library_root lr ON lr.library_id = l.id
              ORDER BY l.name, lr.root_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("the links")
}

/// The id of the library called `name`, if one is.
fn library_called(state: &crate::ServeState, name: &str) -> Option<i64> {
    (state.library.conn())
        .query_row("SELECT id FROM library WHERE name = ?1", [name], |r| {
            r.get(0)
        })
        .ok()
}

/// Removing a library whose every directory another library holds answers
/// once the copy it alone reached is a spare again: `Manga` holds `Volumes`
/// and `More` and `Kids` holds More, so v01b is an edition of its own,
/// `en-2`; with Kids removed, every library reaching v01b reaches v01, so
/// v01b is v01's spare and en-2 is retired, and the reader is served `en`
/// alone. From the store before the removal the reader is served en-2 too.
#[tokio::test]
async fn once_a_removal_that_only_unlinks_answers_the_copy_it_reached_is_a_spare() {
    let (_, fixed, fixture, digests) = shelved(
        "library-unlinked-served",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let (v01, v01b) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("More", OSHI_B)].clone(),
    );
    let work = holder(&fixed, &v01);
    let (kids, _) = kids_and_its_reader(&fixed);
    let more = directory(&fixed, "More");
    (fixed.library.conn())
        .execute(
            "INSERT INTO library_root (library_id, root_id) VALUES (?1, ?2)",
            [kids, more],
        )
        .expect("Kids holds More");
    derived(&fixed);
    assert_eq!(
        (the_editions(&fixed, work), spared(&fixed, work)),
        (
            vec![showing("en", &[&v01]), showing("en-2", &[&v01b])],
            vec![]
        ),
        "the fixture: v01b is an edition of its own"
    );
    let (router, state) = served_live(&fixed, &fixture);
    let slug = slug(&state, work);
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01]), showing("en-2", &[&v01b])],
        "the fixture: the reader is served en and en-2"
    );

    let response = send_json(
        &router,
        Method::DELETE,
        &format!("/api/library/libraries/{kids}"),
        &serde_json::Value::Null,
    )
    .await;

    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (the_editions(&state, work), spared(&state, work)),
        (vec![showing("en", &[&v01])], vec![v01b.clone()]),
        "v01b is v01's spare and en-2 is retired"
    );
    assert_eq!(
        the_readers_document(&router, &slug).await,
        [showing("en", &[&v01])],
        "the reader is served en alone"
    );
    a_second_derive_writes_nothing(&state);
}

/// The dry run of a removal that only unlinks rehearses its derive: `Manga`
/// holds `Volumes` and `More` and `Kids` holds More, so v01b is an edition of
/// its own, `en-2`, where Kids' reader has a place. Removing Kids makes v01b
/// v01's spare and retires en-2, which takes that place's page. The dry run
/// answers, field by field, what the removal then answers, and leaves both
/// editions standing.
#[tokio::test]
async fn a_removal_that_only_unlinks_answers_what_its_dry_run_said() {
    let (_, fixed, fixture, digests) = shelved(
        "library-unlinked-dry-run",
        &[("Volumes", VOLUMES, &[OSHI]), ("More", VOLUMES, &[OSHI_B])],
    );
    let (v01, v01b) = (
        digests[&at("Volumes", OSHI)].clone(),
        digests[&at("More", OSHI_B)].clone(),
    );
    let work = holder(&fixed, &v01);
    let (kids, kid) = kids_and_its_reader(&fixed);
    let more = directory(&fixed, "More");
    (fixed.library.conn())
        .execute(
            "INSERT INTO library_root (library_id, root_id) VALUES (?1, ?2)",
            [kids, more],
        )
        .expect("Kids holds More");
    derived(&fixed);
    (fixed.library.conn())
        .execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, at_sha256, at_nth, at_page)
             VALUES (?1, ?2, 'en-2', 2, ?3, 0, 1)",
            rusqlite::params![kid, work, v01b],
        )
        .expect("a place on en-2");
    let standing = (the_editions(&fixed, work), spared(&fixed, work));
    assert_eq!(
        standing,
        (
            vec![showing("en", &[&v01]), showing("en-2", &[&v01b])],
            vec![]
        ),
        "the fixture: v01b is an edition of its own"
    );
    let (router, state) = served_live(&fixed, &fixture);
    let removing = |dry: bool| {
        let router = router.clone();
        async move {
            let query = if dry { "?dry_run=true" } else { "" };
            let path = format!("/api/library/libraries/{kids}{query}");
            let response =
                send_json(&router, Method::DELETE, &path, &serde_json::Value::Null).await;
            let status = response.status();
            let body = test_support::body_string(response).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            serde_json::from_str::<serde_json::Value>(&body).expect("a JSON answer")
        }
    };

    let dry = removing(true).await;
    assert_eq!(
        (the_editions(&state, work), spared(&state, work)),
        standing,
        "the dry run leaves both editions standing"
    );
    let removed = removing(false).await;

    let fields = |part: &str| {
        let named = |answer: &serde_json::Value| {
            (answer[part].as_object().cloned())
                .unwrap_or_else(|| panic!("{part} in {answer}"))
                .into_iter()
                .collect::<std::collections::BTreeMap<_, _>>()
        };
        let (dry, removed) = (named(&dry), named(&removed));
        let mut names: Vec<&String> = dry.keys().chain(removed.keys()).collect();
        names.sort();
        names.dedup();
        names
            .into_iter()
            .filter(|name| dry.get(*name) != removed.get(*name))
            .map(|name| {
                (
                    name.clone(),
                    dry.get(name).cloned(),
                    removed.get(name).cloned(),
                )
            })
            .collect::<Vec<_>>()
    };
    assert_eq!(
        (fields("removed"), fields("derive")),
        (vec![], vec![]),
        "each field the dry run answers, against the removal's"
    );
    assert_eq!(
        [
            &dry["derive"]["retired_editions"],
            &dry["derive"]["spares"],
            &dry["removed"]["positions_page_gone"]
        ],
        [
            &serde_json::json!(1),
            &serde_json::json!(1),
            &serde_json::json!(1)
        ],
        "the dry run: en-2 retired, v01b a spare, and the place's page gone"
    );
    assert_eq!(
        (the_editions(&state, work), spared(&state, work)),
        (vec![showing("en", &[&v01])], vec![v01b.clone()]),
        "the removal: v01b is v01's spare and en-2 is retired"
    );
    a_second_derive_writes_nothing(&state);
}

/// A Split answers once a reader is served the file it sent back: the
/// mover's work, which waited with no edition, shows its file, and its
/// reader's place, anchored at that file's page 2, opens slot 1. Undo answers
/// once the file, a spare again, is served from no edition of that work: its
/// document is the one from before the Split, and the place waits again.
#[tokio::test]
async fn once_a_split_or_its_undo_answers_the_reader_is_served_what_it_left() {
    let s = spelled("split-served");
    a_place_on_page_2(&s.state, s.mover, "ja", &s.moved);
    let live = test_support::Fixture::new("split-served-live");
    let (router, state) = served_live(&s.state, &live);
    let before = the_readers_document(&router, &s.mover_slug).await;
    let waiting = the_readers_places(&router, &s.mover_slug).await;
    assert_eq!(
        (before.clone(), waiting.clone()),
        (vec![], vec![("ja".to_owned(), 2, page_of(&s.moved, 1))]),
        "the fixture: the mover's work shows no edition, its place waiting at its stored slot"
    );

    let (status, body) = split(&router, &state, s.pair, s.host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        the_readers_document(&router, &s.mover_slug).await,
        [showing("ja", &[&s.moved])],
        "the mover's work shows its file"
    );
    assert_eq!(
        the_readers_places(&router, &s.mover_slug).await,
        [("ja".to_owned(), 1, page_of(&s.moved, 1))],
        "the place opens the file's page 2"
    );

    let (status, body) = undo(&router, s.pair).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        the_readers_document(&router, &s.mover_slug).await,
        before,
        "the mover's work shows no edition again, the spare served from none"
    );
    assert_eq!(
        the_readers_places(&router, &s.mover_slug).await,
        waiting,
        "the place waits again at its stored slot"
    );
}

/// Deleting the pick answers with the derive that shows the copy the order
/// picks, v01 by its name, and no pick is left.
#[tokio::test]
async fn using_the_automatic_pick_derives_at_once() {
    let (router, state, _fixture, (v01, v01b, _)) = two_copies("unpick-at-once");
    let work = holder(&state, &v01);
    taiyaku_library::copies::put_pick(&state.library.conn(), &v01b, ADMIN, &[])
        .expect("a pick of v01b");
    derived(&state);
    assert_eq!(
        shown(&state, work),
        [v01b.as_str()],
        "the fixture: the pick shows v01b"
    );

    let (status, body) = use_the_automatic_pick(&router, &v01b).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["derive"]["spares"],
        1,
        "the derive's report: {body}"
    );
    assert_eq!(
        (shown(&state, work), spared(&state, work)),
        (vec![v01], vec![v01b]),
        "v01 shows again and v01b is its spare"
    );
    assert_eq!(picks_stored(&state), [], "no pick");
}

/// Each request names a copy the store does not hold where it says, and is a
/// 404 that picks nothing: an edition the work does not hold (`ja`); a work
/// the store does not hold; v02, a file of another work; v01b named under
/// v02's work, a spare of v01's edition and no copy of v02's; and the
/// undoing of a pick no row names.
#[tokio::test]
async fn a_pick_naming_what_the_store_does_not_hold_is_a_404_and_picks_nothing() {
    let (router, state, _fixture, (v01, v01b, v02)) = two_copies("pick-absent");
    let (work, other) = (holder(&state, &v01), holder(&state, &v02));
    let (here, there) = (slug(&state, work), slug(&state, other));

    for (digest, at, key, what) in [
        (
            &v01b,
            here.as_str(),
            "ja",
            "an edition the work does not hold",
        ),
        (
            &v01b,
            "no-such-work",
            "en",
            "a work the store does not hold",
        ),
        (&v02, here.as_str(), "en", "another work's file"),
        (&v01b, there.as_str(), "en", "another work's spare"),
    ] {
        let (status, body) = show_copy(&router, digest, at, key).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{what}: {body}");
    }
    let (status, body) = use_the_automatic_pick(&router, &v01b).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "no pick names v01b: {body}");

    assert_eq!(picks_stored(&state), [], "nothing picked");
    assert_eq!(shown(&state, work), [v01], "v01 still shows");
}

#[tokio::test]
async fn a_pick_naming_a_chapter_copy_is_refused() {
    const CHAPTERS: [&str; 2] = ["Oshi/v01/Oshi v01 c09.cbz", "Oshi/v01/Oshi v01 c10.cbz"];
    let (router, state, _fixture, digests) = shelved(
        "pick-chapter-copy",
        &[("Volumes", VOLUMES, &[OSHI, CHAPTERS[0], CHAPTERS[1]])],
    );
    let library = {
        let conn = state.library.conn();
        let roots = taiyaku_library::scan::roots(&conn).expect("the directories");
        let library = roots[0].libraries[0];
        taiyaku_library::libraries::set_match_by_content(&conn, library, false)
            .expect("turns matching off");
        library
    };
    derived(&state);

    let volume = &digests[&at("Volumes", OSHI)];
    let chapters = CHAPTERS.map(|path| digests[&at("Volumes", path)].clone());
    let work = holder(&state, volume);
    assert_eq!(shown(&state, work), [volume.as_str()]);
    assert_eq!(spared(&state, work), chapters);
    let slug = slug(&state, work);

    for (apart, key) in [(false, "en"), (true, "en-2")] {
        if apart {
            taiyaku_library::libraries::set_each_copy_an_edition(
                &state.library.conn(),
                library,
                true,
            )
            .expect("shows each copy in its own edition");
            derived(&state);
        }
        for chapter in &chapters {
            let (status, body) = show_copy(&router, chapter, &slug, key).await;

            assert_eq!(
                (status, picks_stored(&state)),
                (StatusCode::CONFLICT, vec![]),
                "{body}"
            );
            assert_eq!(
                body,
                format!(
                    "copy {chapter} of edition {key} of work {slug} holds a chapter, and a volume's \
                     own file is always the copy shown"
                )
            );
        }
    }
}

#[tokio::test]
async fn a_retained_chapter_spare_still_refuses_a_pick_after_its_rule_is_deleted() {
    const CHAPTER: &str = "Oshi/v01/Oshi v01 Leaf09.cbz";
    let (router, state, _fixture, digests) = shelved(
        "pick-after-chapter-rule-deletion",
        &[("Volumes", VOLUMES, &[OSHI, CHAPTER])],
    );
    {
        let conn = state.library.conn();
        let roots = taiyaku_library::scan::roots(&conn).expect("the directories");
        taiyaku_library::libraries::set_match_by_content(&conn, roots[0].libraries[0], false)
            .expect("turns matching off");
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, match_on, pattern)
             VALUES (99, ?1, 'regex', 'name', 'Leaf(?<chapter>[0-9]+)')",
            [roots[0].id],
        )
        .expect("the directory's custom chapter rule");
    }
    derived(&state);

    let chapter = &digests[&at("Volumes", CHAPTER)];
    let work = holder(&state, &digests[&at("Volumes", OSHI)]);
    assert_eq!(spared(&state, work), [chapter.as_str()]);
    let slug = slug(&state, work);
    assert_eq!(chapter_flag(&router, &slug, chapter).await, Some(true));
    state
        .library
        .conn()
        .execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("deletes the rule without deriving");

    let flag = chapter_flag(&router, &slug, chapter).await;
    let (status, body) = show_copy(&router, chapter, &slug, "en").await;
    assert_eq!(
        (flag, status, picks_stored(&state)),
        (Some(true), StatusCode::CONFLICT, vec![]),
        "{body}"
    );
    state
        .library
        .conn()
        .execute(
            "UPDATE spare SET root_id = NULL WHERE sha256 = ?1",
            [chapter],
        )
        .expect("leaves the spare without a directory");
    assert_eq!(chapter_flag(&router, &slug, chapter).await, Some(true));
}

#[tokio::test]
async fn a_gap_in_a_legacy_chapter_copy_does_not_make_a_part_pickable() {
    let (router, state, _fixture, (volume, ordinary, _)) = two_copies("pick-gapped-chapter-copy");
    let work = holder(&state, &volume);
    let slug = slug(&state, work);
    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE spare SET ordinal = 3 WHERE sha256 = ?1",
            [&ordinary],
        )
        .expect("the ordinary copy follows the mixed copy");
        conn.execute(
            "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before)
             SELECT id, 'part', '/old/Oshi v01 part1.cbz', 30, 'name', 0, 0
               FROM edition WHERE work_id = ?1
             UNION ALL
             SELECT id, 'gone', '/old/Oshi v01 part2.cbz', 30, 'name', 1, 30
               FROM edition WHERE work_id = ?1
             UNION ALL
             SELECT id, 'chapter', '/old/Oshi v01 c09.cbz', 30, 'name', 2, 60
               FROM edition WHERE work_id = ?1",
            [work],
        )
        .expect("a schema-38 mixed spare copy");
        conn.execute("DELETE FROM spare WHERE sha256 = 'gone'", [])
            .expect("removes the middle row as stale-spare cleanup would");
    }

    let flags = (
        chapter_flag(&router, &slug, "part").await,
        chapter_flag(&router, &slug, &ordinary).await,
    );
    let (status, body) = show_copy(&router, "part", &slug, "en").await;
    assert_eq!(
        (flags, status, picks_stored(&state)),
        ((Some(true), Some(false)), StatusCode::CONFLICT, vec![]),
        "{body}"
    );
    let (status, body) = show_copy(&router, &ordinary, &slug, "en").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(picks_stored(&state), [(ordinary, ADMIN)]);
}

async fn chapter_flag(router: &axum::Router, slug: &str, digest: &str) -> Option<bool> {
    let work = get_json(router, &format!("/api/library/works/{slug}/curation")).await;
    work["editions"][0]["copies"]
        .as_array()
        .expect("copies")
        .iter()
        .find(|copy| copy["sha256"] == digest)
        .expect("the held copy")["chapter"]
        .as_bool()
}

/// A pick and its undoing derive, so each refuses while the job lock is
/// held, in the lock's words, and changes nothing until it is free.
#[tokio::test]
async fn pick_answers_409_while_the_job_lock_is_held() {
    let (router, state, _fixture, (v01, v01b, _)) = two_copies("pick-busy");
    let work = holder(&state, &v01);
    taiyaku_library::copies::put_pick(&state.library.conn(), &v01, None, &[])
        .expect("a pick of v01 to undo");
    derived(&state);
    let held = test_support::holding_the_job(&state);

    let refused = [
        show_copy(&router, &v01b, &slug(&state, work), "en").await,
        use_the_automatic_pick(&router, &v01).await,
    ];

    assert_eq!(
        refused,
        [
            (
                StatusCode::CONFLICT,
                "a scan or another library job is running; show this copy again once it has \
                 finished"
                    .to_owned()
            ),
            (
                StatusCode::CONFLICT,
                "a scan or another library job is running; use the automatic pick again once \
                 it has finished"
                    .to_owned()
            ),
        ]
    );
    assert_eq!(
        picks_stored(&state),
        [(v01.clone(), None)],
        "the pick stands"
    );
    assert_eq!(shown(&state, work), [v01], "v01 still shows");

    drop(held);
    let (status, body) = show_copy(&router, &v01b, &slug(&state, work), "en").await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

/// The derive lease covers a derive another process runs (O51): a pick and
/// its undoing refuse while it is held, as beside the job lock.
#[tokio::test]
async fn pick_answers_409_while_another_derive_holds_the_lease() {
    let (router, state, _fixture, (v01, v01b, _)) = two_copies("pick-leased");
    let work = holder(&state, &v01);
    taiyaku_library::copies::put_pick(&state.library.conn(), &v01, None, &[])
        .expect("a pick of v01 to undo");
    derived(&state);
    let held = test_support::holding_the_lease(&state.library);

    let refused = [
        show_copy(&router, &v01b, &slug(&state, work), "en").await.0,
        use_the_automatic_pick(&router, &v01).await.0,
    ];

    assert_eq!(refused, [StatusCode::CONFLICT, StatusCode::CONFLICT]);
    assert_eq!(
        picks_stored(&state),
        [(v01.clone(), None)],
        "the pick stands"
    );
    assert_eq!(shown(&state, work), [v01], "v01 still shows");

    drop(held);
    let (status, body) = show_copy(&router, &v01b, &slug(&state, work), "en").await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

/// A pick whose derive fails is a 500 in a store fault's words, not the 409
/// a held job lock gets, and picks nothing: the pick and its derive are one
/// transaction.
#[tokio::test]
async fn a_pick_whose_derive_fails_is_a_500_and_picks_nothing() {
    let (router, state, _fixture, (v01, v01b, _)) = two_copies("pick-derive-fault");
    let work = holder(&state, &v01);
    test_support::a_derive_fault(&state);

    let (status, body) = show_copy(&router, &v01b, &slug(&state, work), "en").await;

    assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR, "{body}");
    the_store_failed("a pick whose derive fails", &body);
    assert_eq!(picks_stored(&state), [], "nothing picked");
    assert_eq!(shown(&state, work), [v01], "v01 still shows");
}

// --- Split and Undo of a copy found by content --------------------------------

/// v05 under the spelling the host's series has.
const SPACED: &str = "Kaguya-sama Zunousen/Kaguya-sama Zunousen v05.cbz";
/// The same volume under the spelling the mover's series has.
const UNDERSCORED: &str = "Kaguya-sama_Zunousen/Kaguya-sama_Zunousen v05.cbz";

/// The two spellings, each read once by its own work, then paired at 0.97 and
/// derived, so the mover's copy is a spare by content of the host's, and the
/// mover's work waits with a reader's place at slot 2 and a note there.
struct Spelled {
    router: axum::Router,
    state: std::sync::Arc<crate::ServeState>,
    _fixture: test_support::Fixture,
    moved: String,
    pair: i64,
    host: i64,
    mover: i64,
    mover_slug: String,
}

/// A work's readers' rows: each place's edition and slot, and each note's id.
type Rows = (Vec<(String, u32)>, Vec<String>);

fn rows_on(state: &crate::ServeState, work: i64) -> Rows {
    let conn = state.library.conn();
    let places = conn
        .prepare("SELECT edition, slot FROM progress WHERE work_id = ?1 ORDER BY edition")
        .and_then(|mut stmt| {
            stmt.query_map([work], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the places");
    let notes = conn
        .prepare("SELECT id FROM note WHERE work_id = ?1 ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
        .expect("reads the notes");
    (places, notes)
}

/// The mover's rows as [`spelled`] leaves them.
fn the_movers_rows() -> Rows {
    (vec![("ja".to_owned(), 2)], vec!["on-b".to_owned()])
}

/// Each spare holding `digest`: its work, how it was found and its pair.
fn spare_holders(state: &crate::ServeState, digest: &str) -> Vec<(i64, String, Option<i64>)> {
    let conn = state.library.conn();
    conn.prepare(
        "SELECT e.work_id, s.how, s.pair_id FROM spare s JOIN edition e ON e.id = s.edition_id
          WHERE s.sha256 = ?1 ORDER BY e.work_id",
    )
    .and_then(|mut stmt| {
        stmt.query_map([digest], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect()
    })
    .expect("the spares holding the file")
}

/// The keys of a work's editions, or `None` where no such work stands.
fn edition_keys(state: &crate::ServeState, work: i64) -> Option<Vec<String>> {
    let conn = state.library.conn();
    let stands: bool = conn
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM work WHERE id = ?1)",
            [work],
            |r| r.get(0),
        )
        .expect("reads the work");
    stands.then(|| {
        conn.prepare("SELECT key FROM edition WHERE work_id = ?1 ORDER BY key")
            .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
            .expect("reads the editions")
    })
}

fn spelled(label: &str) -> Spelled {
    use taiyaku_library::{Note, Notes, Progress, state as rows};

    let (router, state, fixture, digests) =
        shelved(label, &[("A", RAW, &[SPACED]), ("B", RAW, &[UNDERSCORED])]);
    let (hosted, moved) = (
        digests[&at("A", SPACED)].clone(),
        digests[&at("B", UNDERSCORED)].clone(),
    );
    let (host, mover) = (holder(&state, &hosted), holder(&state, &moved));
    assert_ne!(host, mover, "the fixture: each spelling its own work");
    let mover_slug = slug(&state, mover);
    {
        let conn = state.library.conn();
        rows::put_progress(
            &conn,
            mover,
            1,
            &Progress {
                edition: "ja".into(),
                slot: 2,
            },
        )
        .expect("a place on the mover's work");
        rows::put_notes(
            &conn,
            mover,
            1,
            &Notes {
                taiyaku_notes: taiyaku_library::NOTES_VERSION,
                work: mover_slug.clone(),
                notes: vec![Note {
                    text: None,
                    id: "on-b".into(),
                    edition: "ja".into(),
                    slot: 2,
                    region: None,
                    color: None,
                    body: "a note on the mover's page".into(),
                    created: "2026-11-23T00:00:00Z".into(),
                    updated: "2026-11-23T00:00:00Z".into(),
                    stale: false,
                    at: None,
                }],
            },
        )
        .expect("a note on the mover's work");
    }
    let id = pair(&state, &hosted, &moved, 0.97);
    derived(&state);
    assert_eq!(
        (
            spare_holders(&state, &moved),
            edition_keys(&state, mover),
            rows_on(&state, mover)
        ),
        (
            vec![(host, "content".to_owned(), Some(id))],
            Some(vec![]),
            the_movers_rows()
        ),
        "the fixture: a spare by content of the host's, its work waiting with its rows"
    );
    Spelled {
        router,
        state,
        _fixture: fixture,
        moved,
        pair: id,
        host,
        mover,
        mover_slug,
    }
}

/// Split names the host's edition and the pair, which names a spare there and
/// none of its members: 200, the pair split, and the spare's file back on the
/// work its own spelling had, a spare nowhere.
#[tokio::test]
async fn split_of_a_spare_found_by_content() {
    let s = spelled("split-content-spare");

    let (status, body) = split(&s.router, &s.state, s.pair, s.host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([s.pair]),
        "{body}"
    );
    assert_eq!(pair_states(&s.state), [split_by_the_admin(s.pair)]);
    assert_eq!(holder(&s.state, &s.moved), s.mover, "back on its own work");
    assert_eq!(spare_holders(&s.state, &s.moved), [], "a spare nowhere");
}

/// The file a Split sends back returns to the work it left, the same id and
/// slug, with its reader's place and note, and none of them on the host's.
#[tokio::test]
async fn split_brings_the_file_and_its_rows_back() {
    let s = spelled("split-rows-back");

    let (status, body) = split(&s.router, &s.state, s.pair, s.host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (holder(&s.state, &s.moved), slug(&s.state, s.mover)),
        (s.mover, s.mover_slug.clone()),
        "the same work and slug"
    );
    assert_eq!(edition_keys(&s.state, s.mover), Some(vec!["ja".to_owned()]));
    assert_eq!(rows_on(&s.state, s.mover), the_movers_rows());
    assert_eq!(
        rows_on(&s.state, s.host),
        (vec![], vec![]),
        "none on the host's"
    );
}

/// Undo of that Split moves the file into the host's set again at once, a
/// spare by content, and its work waits again with its rows.
#[tokio::test]
async fn undo_moves_it_again() {
    let s = spelled("undo-content-spare");
    let (status, body) = split(&s.router, &s.state, s.pair, s.host, "ja").await;
    assert_eq!(status, StatusCode::OK, "the fixture: split: {body}");

    let (status, body) = undo(&s.router, s.pair).await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(pair_states(&s.state), [scored(s.pair)]);
    assert_eq!(
        spare_holders(&s.state, &s.moved),
        [(s.host, "content".to_owned(), Some(s.pair))]
    );
    assert_eq!(
        edition_keys(&s.state, s.mover),
        Some(vec![]),
        "its work waits"
    );
    assert_eq!(
        rows_on(&s.state, s.mover),
        the_movers_rows(),
        "with its rows"
    );
}

/// A cbz at `path` of one PNG page per height in `heights`, its pixels moved
/// by `seed` so two files of one height list are two copies.
fn tall_pages(path: &std::path::Path, heights: &[u32], seed: u32) {
    use std::io::Write as _;
    let mut zip = zip::ZipWriter::new(std::fs::File::create(path).expect("creates the cbz"));
    for (at, &height) in (0u32..).zip(heights) {
        zip.start_file(
            format!("{at:03}.png"),
            zip::write::SimpleFileOptions::default(),
        )
        .expect("starts a page");
        zip.write_all(&taiyaku_read::test_support::print_page(
            4,
            height,
            [0; 4],
            seed + at,
        ))
        .expect("writes a page");
    }
    zip.finish().expect("finishes the cbz");
}

/// v05b of the mover's spelling, beside its paired v05.
const UNDERSCORED_B: &str = "Kaguya-sama_Zunousen/Kaguya-sama_Zunousen v05b.cbz";

/// The set shows a copy the mover held beside its paired file: `B`'s v05b
/// (4 pages at 1610) is within 3% of `A`'s copy (3 at 1650) and longer, and
/// the paired v05 (5 at 1580) is not, so v05b shows, its edition joined by
/// the pair, which names v05 and not v05b. Split on that edition answers 200
/// and sends v05, with v05b, back to the mover's work; taking the edition's
/// member, which the pair does not name, would split nothing and answer 404.
#[tokio::test]
async fn split_of_a_set_showing_the_movers_other_copy() {
    let heights = |file: &str| -> Option<&'static [u32]> {
        match file {
            SPACED => Some(&[1650; 3][..]),
            UNDERSCORED => Some(&[1580; 5][..]),
            UNDERSCORED_B => Some(&[1610; 4][..]),
            _ => None,
        }
    };
    let (router, state, _fixture, digests) = shelved_with(
        "split-other-copy",
        &[
            ("A", RAW, &[SPACED]),
            ("B", RAW, &[UNDERSCORED, UNDERSCORED_B]),
        ],
        heights,
    );
    let (hosted, paired_copy, other) = (
        digests[&at("A", SPACED)].clone(),
        digests[&at("B", UNDERSCORED)].clone(),
        digests[&at("B", UNDERSCORED_B)].clone(),
    );
    let (host, mover) = (holder(&state, &hosted), holder(&state, &paired_copy));
    let id = pair(&state, &hosted, &paired_copy, 0.97);
    derived(&state);
    assert_eq!(
        (
            holder(&state, &other),
            joined_editions(&state, host),
            spare_holders(&state, &paired_copy),
            spare_holders(&state, &hosted)
        ),
        (
            host,
            vec![keyed("ja", Some(id))],
            vec![(host, "content".to_owned(), Some(id))],
            vec![(host, "name".to_owned(), None)]
        ),
        "the fixture: v05b shown on the host's work, joined by the pair naming v05"
    );

    let (status, body) = split(&router, &state, id, host, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(json_of(&body)["split"], serde_json::json!([id]), "{body}");
    assert_eq!(
        (
            holder(&state, &hosted),
            holder(&state, &paired_copy),
            spare_holders(&state, &other)
        ),
        (host, mover, vec![(mover, "name".to_owned(), None)]),
        "each spelling back on its own work"
    );
}

// --- A content link belongs to its copy set ----------------------------------

/// The raw's second copy of volume 1, beside [`OSHINOKO`].
const OSHINOKO_B: &str = "Oshinoko/v01/Oshinoko v01b.cbz";

/// English volume 1 and the raw's two copies of it, three pages each, so
/// `v01` shows by its name; with `each_copy_an_edition`, the library shows
/// each copy as an edition, `v01` keyed `ja` and `v01b` `ja-2`. The raw copy
/// at `paired` is paired with the English volume at 0.95 and derived, so the
/// raw's set joins the English work.
struct RawSet {
    router: axum::Router,
    state: std::sync::Arc<crate::ServeState>,
    _fixture: test_support::Fixture,
    en: String,
    v01: String,
    v01b: String,
    pair: i64,
    english: i64,
}

fn raw_set(label: &str, each_copy_an_edition: bool, paired: &str) -> RawSet {
    let (router, state, fixture, digests) = shelved(
        label,
        &[
            ("Volumes", VOLUMES, &[OSHI]),
            ("Raw", RAW, &[OSHINOKO, OSHINOKO_B]),
        ],
    );
    if each_copy_an_edition {
        let conn = state.library.conn();
        let library: i64 = conn
            .query_row("SELECT id FROM library WHERE name = 'Manga'", [], |r| {
                r.get(0)
            })
            .expect("the library");
        taiyaku_library::libraries::set_each_copy_an_edition(&conn, library, true)
            .expect("turns the switch on");
    }
    let en = digests[&at("Volumes", OSHI)].clone();
    let id = pair(&state, &en, &digests[&at("Raw", paired)], 0.95);
    derived(&state);
    let english = holder(&state, &en);
    RawSet {
        router,
        state,
        _fixture: fixture,
        en,
        v01: digests[&at("Raw", OSHINOKO)].clone(),
        v01b: digests[&at("Raw", OSHINOKO_B)].clone(),
        pair: id,
        english,
    }
}

/// Edition `key`'s copies on the work API's panel of work `work`: each
/// file's digest, whether it is shown, how it was found and the id of the
/// pair it shows, in the panel's order.
async fn copies_listed(
    set: &RawSet,
    work: i64,
    key: &str,
) -> Vec<(String, bool, String, Option<i64>)> {
    let panel = get_json(
        &set.router,
        &format!("/api/library/works/{}/curation", slug(&set.state, work)),
    )
    .await;
    let edition = panel["editions"]
        .as_array()
        .and_then(|editions| editions.iter().find(|edition| edition["key"] == key))
        .unwrap_or_else(|| panic!("edition {key} on the panel: {panel}"));
    edition["copies"]
        .as_array()
        .unwrap_or_else(|| panic!("edition {key} lists its copies: {edition}"))
        .iter()
        .map(|copy| {
            (
                copy["sha256"].as_str().expect("a digest").to_owned(),
                copy["shown"].as_bool().expect("shown or not"),
                copy["how"].as_str().expect("how it was found").to_owned(),
                copy["pair"]["id"].as_i64(),
            )
        })
        .collect()
}

/// Why each edition of work `work` shows its copy, by key.
fn shown_by(state: &crate::ServeState, work: i64) -> Vec<(String, Option<String>)> {
    let conn = state.library.conn();
    conn.prepare("SELECT key, shown_by FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([work], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("the work's reasons")
}

/// The raw's set joined English volume 1 through `v01`, and the admin
/// shows `v01b`, which no pair names: the set stays on the English work,
/// whose panel lists `v01b` shown and `v01` a spare by content holding the
/// pair, the row a Split is offered on. Split on the raw's edition answers
/// 200 and sends the whole set to a work of its own in the raw's series,
/// `v01b` shown there by the pick and `v01` its spare by name; the English
/// work keeps its own edition alone.
#[tokio::test]
async fn split_of_a_set_showing_a_copy_its_pair_does_not_name() {
    let set = raw_set("split-shown-unpaired", false, OSHINOKO);
    let english_slug = slug(&set.state, set.english);
    let (status, body) = show_copy(&set.router, &set.v01b, &english_slug, "ja").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (
            shown(&set.state, set.english),
            joined_editions(&set.state, set.english),
            copies_listed(&set, set.english, "ja").await
        ),
        (
            vec![set.en.clone(), set.v01b.clone()],
            vec![keyed("en", None), keyed("ja", Some(set.pair))],
            vec![
                (set.v01b.clone(), true, "content".to_owned(), None),
                (set.v01.clone(), false, "content".to_owned(), Some(set.pair)),
            ]
        ),
        "the fixture: v01b shown on the English work, v01 its spare holding the pair"
    );

    let (status, body) = split(&set.router, &set.state, set.pair, set.english, "ja").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([set.pair]),
        "{body}"
    );
    let own = holder(&set.state, &set.v01b);
    assert_eq!(
        (
            placed(&set.state, own),
            shown(&set.state, own),
            spare_holders(&set.state, &set.v01),
            shown_by(&set.state, own)
        ),
        (
            ("Oshinoko".to_owned(), Some(1.0)),
            vec![set.v01b.clone()],
            vec![(own, "name".to_owned(), None)],
            vec![("ja".to_owned(), Some("pick".to_owned()))]
        ),
        "the whole set on the raw's own work, v01b shown by the pick, v01 its spare by name"
    );
    assert_eq!(
        (
            shown(&set.state, set.english),
            joined_editions(&set.state, set.english)
        ),
        (vec![set.en.clone()], vec![keyed("en", None)]),
        "the English work keeps its own edition alone"
    );
}

/// With the library's copies switch on, the raw's `v01` is edition `ja`
/// and `v01b` `ja-2`; only `v01b` is paired with English volume 1, and `ja`
/// joins the English work beside it, brought along by its name. Split on
/// `ja-2` answers 200 and sends both editions to a work of their own in the
/// raw's series, `ja` as well as `ja-2`, whose file alone the pair names.
#[tokio::test]
async fn split_of_one_copy_edition_sends_every_copy_of_its_set_back() {
    let set = raw_set("split-copy-editions", true, OSHINOKO_B);
    assert_eq!(
        (
            shown(&set.state, set.english),
            joined_editions(&set.state, set.english)
        ),
        (
            vec![set.en.clone(), set.v01.clone(), set.v01b.clone()],
            vec![
                keyed("en", None),
                keyed("ja", Some(set.pair)),
                keyed("ja-2", Some(set.pair))
            ]
        ),
        "the fixture: both copy editions on the English work, ja-2 paired"
    );

    let (status, body) = split(&set.router, &set.state, set.pair, set.english, "ja-2").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([set.pair]),
        "{body}"
    );
    let own = holder(&set.state, &set.v01b);
    assert_eq!(
        (
            placed(&set.state, own),
            shown(&set.state, own),
            joined_editions(&set.state, own)
        ),
        (
            ("Oshinoko".to_owned(), Some(1.0)),
            vec![set.v01.clone(), set.v01b.clone()],
            vec![keyed("ja", None), keyed("ja-2", None)]
        ),
        "both copy editions on the raw's own work, ja-2 and ja alike"
    );
    assert_eq!(
        (
            shown(&set.state, set.english),
            joined_editions(&set.state, set.english)
        ),
        (vec![set.en.clone()], vec![keyed("en", None)]),
        "the English work keeps its own edition alone"
    );
}

/// With the copies switch on, `ja` shows v01 and `ja-2` v01b on the
/// English work. A pick of v01 naming `ja`, then one of v01b naming
/// `ja-2`, leave the set one pick, v01b's, which shows it under `ja`: Use
/// the automatic pick on v01b then hands the set back to the automatic order
/// rather than to v01's pick.
#[tokio::test]
async fn a_pick_of_a_copy_edition_drops_the_picks_of_its_sets_other_editions() {
    let set = raw_set("pick-copy-editions", true, OSHINOKO_B);
    let work = slug(&set.state, set.english);
    let (status, body) = show_copy(&set.router, &set.v01, &work, "ja").await;
    assert_eq!(status, StatusCode::OK, "{body}");

    let (status, body) = show_copy(&set.router, &set.v01b, &work, "ja-2").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        picks_stored(&set.state)
            .into_iter()
            .map(|(digest, _)| digest)
            .collect::<Vec<_>>(),
        std::slice::from_ref(&set.v01b),
        "the set holds v01b's pick alone"
    );
    assert_eq!(
        shown(&set.state, set.english),
        [set.en.clone(), set.v01b.clone(), set.v01.clone()],
        "v01b shows under ja, v01 under ja-2"
    );
}

/// The official English v05, in a series of its own.
const KAGUYA_ENGLISH: &str = "Kaguya English/Kaguya English v05.cbz";

/// v05 spelled two ways, paired at 0.97, so the mover's copy is a spare by
/// content in the host's set; the official English v05 paired with the
/// mover's copy at 0.95, so the set joins the English work through that
/// spare. Each link keeps a place offering its Split: the spare's row the
/// spellings' pair, the edition the English pair, and a Split of either
/// answers 200 and sends the set off the English work. Written over by the
/// English pair, the spellings' pair would sit on no row, and its Split
/// would answer 404.
#[tokio::test]
async fn each_link_of_a_set_joined_through_its_content_spare_keeps_a_split() {
    for split_english in [false, true] {
        let (router, state, _fixture, digests) = shelved(
            "split-content-spare-joined",
            &[
                ("A", RAW, &[SPACED]),
                ("B", RAW, &[UNDERSCORED]),
                ("E", VOLUMES, &[KAGUYA_ENGLISH]),
            ],
        );
        let (hosted, moved, en) = (
            digests[&at("A", SPACED)].clone(),
            digests[&at("B", UNDERSCORED)].clone(),
            digests[&at("E", KAGUYA_ENGLISH)].clone(),
        );
        let spellings = pair(&state, &hosted, &moved, 0.97);
        derived(&state);
        let english = pair(&state, &en, &moved, 0.95);
        derived(&state);
        let work = holder(&state, &en);
        let panel = get_json(
            &router,
            &format!("/api/library/works/{}/curation", slug(&state, work)),
        )
        .await;
        let raw = panel["editions"]
            .as_array()
            .and_then(|editions| editions.iter().find(|edition| edition["key"] == "ja"))
            .unwrap_or_else(|| panic!("the raw on the English work: {panel}"));
        let rows: Vec<(String, Option<i64>)> = raw["copies"]
            .as_array()
            .unwrap_or_else(|| panic!("the raw lists its copies: {raw}"))
            .iter()
            .map(|copy| {
                (
                    copy["sha256"].as_str().expect("a digest").to_owned(),
                    copy["pair"]["id"].as_i64(),
                )
            })
            .collect();
        assert_eq!(
            (holder(&state, &hosted), raw["matched"]["id"].as_i64(), rows),
            (
                work,
                Some(english),
                vec![(hosted.clone(), None), (moved.clone(), Some(spellings))]
            ),
            "the fixture: the edition marked by the English pair, the spare's row by the spellings'"
        );
        let id = if split_english { english } else { spellings };

        let (status, body) = split(&router, &state, id, work, "ja").await;

        assert_eq!(
            status,
            StatusCode::OK,
            "split english {split_english}: {body}"
        );
        assert_eq!(
            joined_editions(&state, work),
            [keyed("en", None)],
            "split english {split_english}: the set left the English work"
        );
    }
}

// --- Chapter curation: split, hand placement, and scoped chapter-copy pick ----

fn chapter_pair_stored(
    state: &crate::ServeState,
    kind: taiyaku_library::chapter_matches::Kind,
    chapter: &str,
    other: &str,
    c: f64,
    (chapter_slots, other_slots): (u32, u32),
) -> i64 {
    use taiyaku_library::chapter_matches::{self, ChapterMark, Kind, NewChapterPair};

    let conn = state.library.conn();
    let (a, b) = if kind == Kind::SameNumber && chapter > other {
        (other, chapter)
    } else {
        (chapter, other)
    };
    let mark = ChapterMark {
        reading: None,
        volumes: "volumes".to_owned(),
        libraries: None,
        fingerprint_version: crate::fingerprint::VERSION,
        scorer_version: crate::chapter_match::CHAPTER_SCORER_VERSION,
    };
    chapter_matches::store(
        &conn,
        a,
        &[NewChapterPair {
            kind,
            chapter: a.to_owned(),
            other: b.to_owned(),
            c,
            long_paired: chapter_slots,
            span: chapter_slots,
            chapter_slots,
            other_slots,
            chapter_pages: 3,
            other_pages: 3,
            floor: None,
            runs: Vec::new(),
            volume_pages: None,
        }],
        &[b],
        &mark,
    )
    .expect("stores chapter pair");
    if kind == Kind::SameNumber {
        chapter_matches::store(&conn, b, &[], &[], &mark).expect("stores companion lookup");
    }
    conn.query_row(
        "SELECT id FROM chapter_match WHERE kind = ?1 AND chapter = ?2 AND other = ?3",
        rusqlite::params![kind.as_str(), a, b],
        |r| r.get(0),
    )
    .expect("chapter pair id")
}

fn chapter_pair_states(state: &crate::ServeState) -> Vec<(i64, String, Option<i64>, Option<i64>)> {
    let conn = state.library.conn();
    conn.prepare("SELECT id, state, split_by, split_group FROM chapter_match ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .expect("chapter pair states")
}

async fn split_chapter(router: &axum::Router, id: i64) -> (StatusCode, String) {
    let response = send_json(
        router,
        Method::POST,
        &format!("/api/library/chapter-matches/{id}/split"),
        &serde_json::Value::Null,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

async fn undo_chapter_split(router: &axum::Router, id: i64) -> (StatusCode, String) {
    let response = send_json(
        router,
        Method::DELETE,
        &format!("/api/library/chapter-matches/{id}/split"),
        &serde_json::Value::Null,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

async fn put_chapter_placement(
    router: &axum::Router,
    sha256: &str,
    body: &serde_json::Value,
) -> (StatusCode, String) {
    let response = send_json(
        router,
        Method::PUT,
        &format!("/api/library/chapters/{sha256}/placement"),
        body,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

async fn delete_chapter_placement(router: &axum::Router, sha256: &str) -> (StatusCode, String) {
    let response = send_json(
        router,
        Method::DELETE,
        &format!("/api/library/chapters/{sha256}/placement"),
        &serde_json::Value::Null,
    )
    .await;
    let status = response.status();
    (status, test_support::body_string(response).await)
}

fn chapter_entry_work(state: &crate::ServeState, series: &str) -> Option<i64> {
    use rusqlite::OptionalExtension as _;
    let conn = state.library.conn();
    conn.query_row(
        "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
          WHERE s.sort_title = ?1 AND w.chapter_entry = 1",
        [series],
        |r| r.get(0),
    )
    .optional()
    .expect("queries chapter entry work")
}

/// Review Focus 2: Copy A (`c_a`) and Copy C (`c_c`) anchor in Vol 1 (`v1`), while
/// Copy B (`c_b`) has no volume pair of its own, follows via `same_number`, and wins
/// on height so `c_b` is shown with `placement: copy_anchor` naming `p_a`.
/// Splitting `p_a` splits `[p_a, p_c]` under `split_group = p_a`, returning all three
/// copies to the entry, and one Undo restores them together.
#[tokio::test]
async fn splitting_a_chapter_match_returns_chapter_and_copy_follower_to_entry_and_undo_replaces_them()
 {
    use taiyaku_library::chapter_matches::Kind;

    const V1: &str = "Oshi/v01/Oshi v01.cbz";
    const C_A: &str = "Oshi/Oshi - c001 [A].cbz";
    const C_B: &str = "Oshi/Oshi - c001 [B].cbz";
    const C_C: &str = "Oshi/Oshi - c001 [C].cbz";
    let heights = |file: &str| -> Option<&'static [u32]> {
        match file {
            C_A => Some(&[1500; 3][..]),
            C_B => Some(&[1600; 3][..]),
            C_C => Some(&[1400; 3][..]),
            _ => None,
        }
    };
    let (router, state, _fixture, digests) = shelved_with(
        "split-chapter-follower",
        &[("Raw", RAW, &[V1]), ("Fan", FAN, &[C_A, C_B, C_C])],
        heights,
    );
    let v1 = digests[&at("Raw", V1)].clone();
    let c_a = digests[&at("Fan", C_A)].clone();
    let c_b = digests[&at("Fan", C_B)].clone();
    let c_c = digests[&at("Fan", C_C)].clone();

    let vol1 = holder(&state, &v1);
    let initial_entry = holder(&state, &c_b);
    assert_ne!(
        vol1, initial_entry,
        "the fixture: chapter entry distinct from vol 1"
    );

    let p_a = chapter_pair_stored(&state, Kind::Volume, &c_a, &v1, 0.95, (10, 30));
    let p_c = chapter_pair_stored(&state, Kind::Volume, &c_c, &v1, 0.92, (10, 30));
    let copy_ab = chapter_pair_stored(&state, Kind::SameNumber, &c_a, &c_b, 0.85, (10, 10));
    let copy_ac = chapter_pair_stored(&state, Kind::SameNumber, &c_a, &c_c, 0.80, (10, 10));
    derived(&state);

    assert_eq!(
        (
            shown(&state, vol1),
            spared(&state, vol1),
            chapter_entry_work(&state, "Oshi")
        ),
        (
            vec![c_b.clone(), v1.clone()],
            vec![c_a.clone(), c_c.clone()],
            None
        ),
        "the fixture: follower c_b shown in vol 1, anchors c_a and c_c as spares"
    );

    let vol1_slug = slug(&state, vol1);
    let curation = get_json(&router, &format!("/api/library/works/{vol1_slug}/curation")).await;
    let fan_ed = curation["editions"]
        .as_array()
        .and_then(|eds| eds.iter().find(|ed| ed["key"] == "fan"))
        .expect("alt edition on vol 1");
    assert_eq!(
        fan_ed["chapters"][0]["placement"],
        serde_json::json!({ "kind": "copy_anchor", "pair_id": p_a, "c": 0.95 }),
        "{curation}"
    );
    assert_eq!(fan_ed["chapters"][0]["can_split"], true);
    assert_eq!(fan_ed["chapters"][0]["split_pair_id"], p_a);

    // Non-volume pairs and absent pairs cannot be split or unsplit.
    assert_eq!(
        split_chapter(&router, copy_ab).await.0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        split_chapter(&router, 999_999).await.0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        undo_chapter_split(&router, p_a).await.0,
        StatusCode::NOT_FOUND,
        "an unsplit pair returns 404 on DELETE"
    );

    let (status, body) = split_chapter(&router, p_a).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        json_of(&body)["split"],
        serde_json::json!([p_a, p_c]),
        "{body}"
    );
    assert_eq!(
        chapter_pair_states(&state),
        [
            (p_a, "split".to_owned(), ADMIN, Some(p_a)),
            (p_c, "split".to_owned(), ADMIN, Some(p_a)),
            (copy_ab, "scored".to_owned(), None, None),
            (copy_ac, "scored".to_owned(), None, None),
        ]
    );
    let entry = chapter_entry_work(&state, "Oshi").expect("chapter entry recreated");
    let entry_slug = slug(&state, entry);
    assert_eq!(
        (
            shown(&state, vol1),
            spared(&state, vol1),
            shown(&state, entry),
            spared(&state, entry)
        ),
        (
            vec![v1.clone()],
            vec![],
            vec![c_b.clone()],
            vec![c_a.clone(), c_c.clone()]
        ),
        "split returns c_b and both spares to the chapter entry"
    );

    derived(&state);
    assert_eq!(
        shown(&state, entry),
        std::slice::from_ref(&c_b),
        "a subsequent derive keeps the split copy set in the entry"
    );

    let entry_curation = get_json(
        &router,
        &format!("/api/library/works/{entry_slug}/curation"),
    )
    .await;
    assert_eq!(
        entry_curation["kept_apart"],
        serde_json::json!([{
            "kind": "chapter",
            "id": p_a,
            "split": p_a,
            "chapter_sha256": c_a,
            "chapter_path": fan_path(&state, &c_a),
            "series": "Oshi",
            "volume": 1.0,
            "volume_end": null,
            "slug": vol1_slug,
            "is_volume_side": false,
        }]),
        "{entry_curation}"
    );

    let (status, body) = undo_chapter_split(&router, p_a).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        chapter_pair_states(&state),
        [
            (p_a, "scored".to_owned(), None, None),
            (p_c, "scored".to_owned(), None, None),
            (copy_ab, "scored".to_owned(), None, None),
            (copy_ac, "scored".to_owned(), None, None),
        ]
    );
    assert_eq!(
        (
            shown(&state, vol1),
            spared(&state, vol1),
            chapter_entry_work(&state, "Oshi")
        ),
        (vec![c_b, v1], vec![c_a, c_c], None),
        "undo restores both pairs and puts the copy set back in vol 1"
    );
    assert_eq!(
        undo_chapter_split(&router, p_a).await.0,
        StatusCode::NOT_FOUND,
        "a second undo on the already-scored pair returns 404"
    );
}

fn fan_path(state: &crate::ServeState, digest: &str) -> String {
    let conn = state.library.conn();
    conn.query_row(
        "SELECT path FROM member WHERE sha256 = ?1
         UNION ALL
         SELECT path FROM spare WHERE sha256 = ?1
         LIMIT 1",
        [digest],
        |r| r.get(0),
    )
    .expect("stored path for digest")
}

#[tokio::test]
async fn putting_a_chapter_in_a_volume_derives_at_once_and_undo_returns_it() {
    const OSHI_V1: &str = "Oshi/Oshi v01.cbz";
    const OSHI_V2: &str = "Oshi/Oshi v02.cbz";
    const OTHER_V1: &str = "Other/Other v01.cbz";
    const C005: &str = "Oshi/Oshi - c005.cbz";
    const C006: &str = "Oshi/Oshi - c006.cbz";

    let (router, state, _fixture, digests) = shelved(
        "put-chapter-placement",
        &[
            ("Raw", RAW, &[OSHI_V1, OSHI_V2, OTHER_V1]),
            ("Fan", FAN, &[C005, C006]),
        ],
    );
    let v2 = digests[&at("Raw", OSHI_V2)].clone();
    let other_v1 = digests[&at("Raw", OTHER_V1)].clone();
    let c005 = digests[&at("Fan", C005)].clone();
    let c006 = digests[&at("Fan", C006)].clone();
    let vol2 = holder(&state, &v2);
    let other = holder(&state, &other_v1);
    let entry = holder(&state, &c005);

    let (status, body) = put_chapter_placement(
        &router,
        &c005,
        &serde_json::json!({ "series": "Oshi", "volume": 2.0 }),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(json_of(&body)["derive"]["chapters_by_hand"], 1, "{body}");
    assert_eq!(
        (shown(&state, vol2), shown(&state, entry)),
        (vec![c005.clone(), v2.clone()], vec![c006.clone()])
    );

    let vol2_curation = get_json(
        &router,
        &format!("/api/library/works/{}/curation", slug(&state, vol2)),
    )
    .await;
    let fan_ed = vol2_curation["editions"]
        .as_array()
        .and_then(|eds| eds.iter().find(|ed| ed["key"] == "fan"))
        .expect("alt edition on vol 2");
    assert_eq!(
        fan_ed["chapters"][0]["placement"],
        serde_json::json!({ "kind": "hand", "series": "Oshi", "volume": 2.0 })
    );
    assert_eq!(fan_ed["chapters"][0]["can_undo_hand"], true);
    assert_eq!(fan_ed["chapters"][0]["hand_sha256"], c005);

    // Moving across series overwrites the hand placement and derives immediately.
    let (status, body) = put_chapter_placement(
        &router,
        &c005,
        &serde_json::json!({ "series": "Other", "volume": 1.0 }),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        (shown(&state, vol2), shown(&state, other)),
        (vec![v2], vec![c005.clone(), other_v1.clone()])
    );

    let (status, body) = delete_chapter_placement(&router, &c005).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(json_of(&body)["derive"]["chapters_by_hand"], 0, "{body}");
    let restored_entry = chapter_entry_work(&state, "Oshi").expect("Oshi chapter entry");
    assert_eq!(
        (shown(&state, other), shown(&state, restored_entry)),
        (vec![other_v1], vec![c005.clone(), c006])
    );
    assert!(
        taiyaku_library::chapter_placements::read_all(&state.library.conn())
            .expect("reads placements")
            .is_empty()
    );

    let (status, _) = delete_chapter_placement(&router, &c005).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn putting_a_chapter_in_a_nonexistent_or_range_volume_refuses_with_404_or_409() {
    const OSHI_V1: &str = "Oshi/Oshi v01.cbz";
    const OSHI_RANGE: &str = "Oshi/Oshi v03-04.cbz";
    const C001: &str = "Oshi/Oshi - c001.cbz";

    let (router, state, _fixture, digests) = shelved(
        "put-chapter-placement-refused",
        &[("Raw", RAW, &[OSHI_V1, OSHI_RANGE]), ("Fan", FAN, &[C001])],
    );
    let v1 = digests[&at("Raw", OSHI_V1)].clone();
    let c001 = digests[&at("Fan", C001)].clone();

    // Non-chapter or unknown digest -> 404.
    for sha in ["0".repeat(64), v1.clone()] {
        let (status, body) = put_chapter_placement(
            &router,
            &sha,
            &serde_json::json!({ "series": "Oshi", "volume": 1.0 }),
        )
        .await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{sha}: {body}");
    }

    // Nonexistent series or volume -> 404.
    for body in [
        serde_json::json!({ "series": "NoSuch", "volume": 1.0 }),
        serde_json::json!({ "series": "Oshi", "volume": 99.0 }),
    ] {
        let (status, text) = put_chapter_placement(&router, &c001, &body).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{body}: {text}");
    }

    // Range volume -> 409.
    for vol in [3.0, 4.0] {
        let (status, text) = put_chapter_placement(
            &router,
            &c001,
            &serde_json::json!({ "series": "Oshi", "volume": vol }),
        )
        .await;
        assert_eq!(status, StatusCode::CONFLICT, "range vol {vol}: {text}");
    }

    // Malformed / empty / non-finite body -> 400.
    for body in [
        serde_json::json!({}),
        serde_json::json!({ "series": "", "volume": 1.0 }),
        serde_json::json!({ "series": "Oshi", "volume": "1" }),
    ] {
        let (status, text) = put_chapter_placement(&router, &c001, &body).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{body}: {text}");
    }
    let overflow = test_support::send_raw(
        &router,
        Method::PUT,
        &format!("/api/library/chapters/{c001}/placement"),
        r#"{"series":"Oshi","volume":1e999}"#,
    )
    .await;
    assert_eq!(overflow.status(), StatusCode::BAD_REQUEST);

    assert!(
        taiyaku_library::chapter_placements::read_all(&state.library.conn())
            .expect("reads placements")
            .is_empty(),
        "no placement written on any refusal"
    );

    // Honors volume_hand over derived volume.
    let v1_work = holder(&state, &v1);
    {
        let conn = state.library.conn();
        conn.execute("UPDATE work SET volume_hand = 7.0 WHERE id = ?1", [v1_work])
            .expect("sets volume_hand");
    }
    assert_eq!(
        put_chapter_placement(
            &router,
            &c001,
            &serde_json::json!({ "series": "Oshi", "volume": 1.0 }),
        )
        .await
        .0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        put_chapter_placement(
            &router,
            &c001,
            &serde_json::json!({ "series": "Oshi", "volume": 7.0 }),
        )
        .await
        .0,
        StatusCode::OK
    );
}

/// Review Focus 3: Picking a copy of Chapter 5 in an edition holding Chapters 4 and 5
/// must NOT clear an existing `copy_pick` on Chapter 4, and unpicking Chapter 5 restores
/// Chapter 5 by height while keeping Chapter 4's pick intact.
#[tokio::test]
async fn picking_a_chapter_copy_shows_it_without_clearing_another_chapters_pick() {
    use taiyaku_library::chapter_matches::Kind;

    const C4_A: &str = "Oshi/Oshi - c004 [A].cbz";
    const C4_B: &str = "Oshi/Oshi - c004 [B].cbz";
    const C5_A: &str = "Oshi/Oshi - c005 [A].cbz";
    const C5_B: &str = "Oshi/Oshi - c005 [B].cbz";
    let heights = |file: &str| -> Option<&'static [u32]> {
        match file {
            C4_A | C5_A => Some(&[1600; 3][..]),
            C4_B | C5_B => Some(&[1500; 3][..]),
            _ => None,
        }
    };
    let (router, state, _fixture, digests) = shelved_with(
        "pick-chapter-isolated",
        &[("Fan", FAN, &[C4_A, C4_B, C5_A, C5_B])],
        heights,
    );
    let c4_a = digests[&at("Fan", C4_A)].clone();
    let c4_b = digests[&at("Fan", C4_B)].clone();
    let c5_a = digests[&at("Fan", C5_A)].clone();
    let c5_b = digests[&at("Fan", C5_B)].clone();

    chapter_pair_stored(&state, Kind::SameNumber, &c4_a, &c4_b, 0.85, (10, 10));
    chapter_pair_stored(&state, Kind::SameNumber, &c5_a, &c5_b, 0.85, (10, 10));
    derived(&state);

    let entry = holder(&state, &c4_a);
    let entry_slug = slug(&state, entry);
    assert_eq!(
        (shown(&state, entry), spared(&state, entry)),
        (
            vec![c4_a.clone(), c5_a.clone()],
            vec![c4_b.clone(), c5_b.clone()]
        ),
        "the fixture: taller [A] copies shown by height"
    );

    let (status, body) = show_copy(&router, &c4_b, &entry_slug, "fan").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(picks_stored(&state), [(c4_b.clone(), ADMIN)]);
    assert_eq!(
        (shown(&state, entry), spared(&state, entry)),
        (
            vec![c4_b.clone(), c5_a.clone()],
            vec![c4_a.clone(), c5_b.clone()]
        )
    );

    let (status, body) = show_copy(&router, &c5_b, &entry_slug, "fan").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        picks_stored(&state),
        [(c4_b.clone(), ADMIN), (c5_b.clone(), ADMIN)],
        "picking Chapter 5 must keep Chapter 4's pick"
    );
    assert_eq!(
        (shown(&state, entry), spared(&state, entry)),
        (
            vec![c4_b.clone(), c5_b.clone()],
            vec![c4_a.clone(), c5_a.clone()]
        ),
        "both picked chapter copies show"
    );

    let (status, body) = use_the_automatic_pick(&router, &c5_b).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(
        picks_stored(&state),
        [(c4_b.clone(), ADMIN)],
        "unpicking Chapter 5 keeps Chapter 4's pick"
    );
    assert_eq!(
        (shown(&state, entry), spared(&state, entry)),
        (vec![c4_b, c5_a], vec![c4_a, c5_b]),
        "Chapter 5 reverts to height while Chapter 4 stays picked"
    );
}

#[tokio::test]
async fn put_chapter_placement_accepts_between_volume_chapter_and_rejects_between_volume_target() {
    use taiyaku_library::chapter_matches::Kind;

    const OSHI_V14: &str = "Oshi/Oshi v14.cbz";
    const C100: &str = "Oshi/Oshi - c100.cbz";
    const C100_5: &str = "Oshi/Oshi - c100.5.cbz";

    let (router, state, _fixture, digests) = shelved(
        "put-chapter-placement-between",
        &[("Raw", RAW, &[OSHI_V14]), ("Fan", FAN, &[C100, C100_5])],
    );
    let v14 = digests[&at("Raw", OSHI_V14)].clone();
    let c100 = digests[&at("Fan", C100)].clone();
    let c100_5 = digests[&at("Fan", C100_5)].clone();

    chapter_pair_stored(&state, Kind::Volume, &c100, &v14, 0.9, (10, 30));
    derived(&state);

    let extra_work = holder(&state, &c100_5);
    {
        let conn = state.library.conn();
        let between: Option<f64> = conn
            .query_row(
                "SELECT between_volume FROM work WHERE id = ?1",
                [extra_work],
                |r| r.get(0),
            )
            .expect("reads between_volume");
        assert_eq!(between, Some(14.0), "fixture creates a between-volume work");
        // Set volume_hand (and later volume_end) so only the between_volume guard rejects it.
        conn.execute(
            "UPDATE work SET volume_hand = 14.5 WHERE id = ?1",
            [extra_work],
        )
        .expect("sets volume_hand on between-volume work");
    }

    let (status, body) = put_chapter_placement(
        &router,
        &c100_5,
        &serde_json::json!({ "series": "Oshi", "volume": 14.5 }),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "{body}");
    assert!(
        body.contains("there is no volume"),
        "expected missing target volume refusal, got: {body}"
    );

    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE work SET volume_end = 15.5 WHERE id = ?1",
            [extra_work],
        )
        .expect("sets volume_end on between-volume work");
    }
    let (status, body) = put_chapter_placement(
        &router,
        &c100_5,
        &serde_json::json!({ "series": "Oshi", "volume": 15.0 }),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "{body}");
    assert!(
        body.contains("there is no volume"),
        "expected missing target volume refusal rather than range conflict, got: {body}"
    );

    // Clear copy_chapter so acceptance exercises the between_volume clause in known_chapter.
    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE member SET copy_chapter = 0 WHERE sha256 = ?1",
            [&c100_5],
        )
        .expect("clears copy_chapter");
    }
    let (status, body) = put_chapter_placement(
        &router,
        &c100_5,
        &serde_json::json!({ "series": "Oshi", "volume": 14.0 }),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

#[tokio::test]
async fn put_chapter_placement_accepts_between_volume_spare_with_cleared_copy_chapter() {
    use taiyaku_library::chapter_matches::Kind;

    const OSHI_V14: &str = "Oshi/Oshi v14.cbz";
    const C100: &str = "Oshi/Oshi - c100.cbz";
    const C100_5_A: &str = "Oshi/Oshi - c100.5 (a).cbz";
    const C100_5_B: &str = "Oshi/Oshi - c100.5 (b).cbz";

    let (router, state, _fixture, digests) = shelved(
        "put-chapter-placement-between-spare",
        &[
            ("Raw", RAW, &[OSHI_V14]),
            ("Fan", FAN, &[C100, C100_5_A, C100_5_B]),
        ],
    );
    let v14 = digests[&at("Raw", OSHI_V14)].clone();
    let c100 = digests[&at("Fan", C100)].clone();
    let c100_5_a = digests[&at("Fan", C100_5_A)].clone();
    let c100_5_b = digests[&at("Fan", C100_5_B)].clone();

    chapter_pair_stored(&state, Kind::Volume, &c100, &v14, 0.9, (10, 30));
    chapter_pair_stored(
        &state,
        Kind::SameNumber,
        &c100_5_a,
        &c100_5_b,
        0.95,
        (10, 10),
    );
    derived(&state);

    let extra_work = holder(&state, &c100_5_a);
    let spare_sha = {
        let conn = state.library.conn();
        let between: Option<f64> = conn
            .query_row(
                "SELECT between_volume FROM work WHERE id = ?1",
                [extra_work],
                |r| r.get(0),
            )
            .expect("reads between_volume");
        assert_eq!(between, Some(14.0), "fixture creates a between-volume work");
        let spare_sha: String = conn
            .query_row(
                "SELECT s.sha256 FROM spare s
                   JOIN edition e ON e.id = s.edition_id
                  WHERE e.work_id = ?1",
                [extra_work],
                |r| r.get(0),
            )
            .expect("fixture has a spare row in the between-volume work");
        let member_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM member WHERE sha256 = ?1",
                [&spare_sha],
                |r| r.get(0),
            )
            .expect("counts member rows for spare digest");
        assert_eq!(member_count, 0, "digest must sit only as a spare");
        conn.execute(
            "UPDATE spare SET copy_chapter = 0 WHERE sha256 = ?1",
            [&spare_sha],
        )
        .expect("clears copy_chapter on spare row");
        spare_sha
    };

    let (status, body) = put_chapter_placement(
        &router,
        &spare_sha,
        &serde_json::json!({ "series": "Oshi", "volume": 14.0 }),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

// --- Align suggestions ------------------------------------------------------

/// One volume of [`Suggested`]: its English digest, its raw's, and their pair.
struct Suggestion {
    en: String,
    ja: String,
    id: i64,
}

/// English Oshi volumes and their Oshinoko originals, each two paired at 0.70 and
/// so left where their names put them, served from a store in a file, where a
/// listing reads on the pool and a preview on a connection of its own. Each
/// figure of a pair differs from the others, so a row that swaps two shows.
struct Suggested {
    router: axum::Router,
    state: std::sync::Arc<crate::ServeState>,
    _fixture: test_support::Fixture,
    volumes: Vec<Suggestion>,
}

/// A decision the library took: neither refused nor failed.
fn made(answered: Result<taiyaku_library::proposals::Offer<()>, String>) {
    assert_eq!(answered, Ok(taiyaku_library::proposals::Offer::Made(())));
}

impl Suggested {
    fn new(label: &str, volumes: u32) -> Self {
        let files = |series: &str| -> Vec<String> {
            (1..=volumes)
                .map(|n| format!("{series}/v{n:02}/{series} v{n:02}.cbz"))
                .collect()
        };
        Self::over(label, &files("Oshi"), &files("Oshinoko"), &[])
    }

    /// [`Suggested::new`] over files of the caller's naming: each `english` is
    /// paired with the original in its place, and `beside` are originals in no
    /// pair.
    fn over(label: &str, english: &[String], originals: &[String], beside: &[&str]) -> Self {
        use taiyaku_core::PageRange;
        use taiyaku_library::matches::{self, NewPair};

        fn names(files: &[String]) -> Vec<&str> {
            files.iter().map(String::as_str).collect()
        }
        let under_raw = [names(originals), beside.to_vec()].concat();
        let (_, shelf, fixture, digests) = shelved(
            label,
            &[
                ("Volumes", VOLUMES, &names(english)),
                ("Raw", RAW, &under_raw),
            ],
        );
        let volumes = english
            .iter()
            .zip(originals)
            .map(|(en, ja)| {
                let (en, ja) = (&digests[&at("Volumes", en)], &digests[&at("Raw", ja)]);
                let conn = shelf.library.conn();
                let scored = NewPair {
                    sha_a: en.clone(),
                    sha_b: ja.clone(),
                    v: 0.70,
                    long_paired: 2,
                    a_slots: 5,
                    b_slots: 6,
                    a_pages: 3,
                    b_pages: 4,
                    floor: None,
                    runs: vec![(PageRange::new(0, 1), PageRange::new(1, 2))],
                };
                matches::store(
                    &conn,
                    &[scored],
                    en,
                    crate::fingerprint::VERSION,
                    crate::volume_match::SCORER_VERSION,
                )
                .expect("stores the pair");
                let id = conn
                    .query_row(
                        "SELECT id FROM content_match WHERE ?1 IN (sha_a, sha_b)",
                        [en],
                        |r| r.get(0),
                    )
                    .expect("the pair's id");
                Suggestion {
                    en: en.clone(),
                    ja: ja.clone(),
                    id,
                }
            })
            .collect();
        derived(&shelf);

        let db = fixture.join("library.db");
        shelf
            .library
            .conn()
            .execute("VACUUM INTO ?1", [db.to_string_lossy()])
            .expect("writes the store to a file");
        let library = taiyaku_library::Library::open(&db).expect("opens the store in the file");
        let works = crate::Works::library(&library).expect("projects the works");
        let (router, state) =
            test_support::router_over(std::sync::Arc::new(library), works, &fixture);
        Self {
            router,
            state,
            _fixture: fixture,
            volumes,
        }
    }

    /// The align list of `state`.
    async fn listed(&self, state: &str) -> serde_json::Value {
        let path = format!("/api/library/align-suggestions?state={state}");
        get_json(&self.router, &path).await
    }

    /// `method` on `/api/library/matches/{id}/{act}`: its status and body.
    async fn asked(&self, method: Method, id: i64, act: &str) -> (StatusCode, String) {
        let path = format!("/api/library/matches/{id}/{act}");
        let response = send_json(&self.router, method, &path, &serde_json::Value::Null).await;
        let status = response.status();
        (status, test_support::body_string(response).await)
    }

    /// The path the store holds `digest`'s file under.
    fn path(&self, digest: &str) -> String {
        let conn = self.state.library.conn();
        conn.query_row("SELECT path FROM member WHERE sha256 = ?1", [digest], |r| {
            r.get(0)
        })
        .expect("the file's path")
    }

    /// Volume 1's row while its files are apart and nobody has decided it.
    fn open_row(&self) -> serde_json::Value {
        let Suggestion { en, ja, id } = &self.volumes[0];
        let side = |digest: &str, series: &str, key: &str, kind: &str, pages, slots| {
            let figures: (i32, i32) = (pages, slots);
            serde_json::json!({
                "sha256": digest,
                "slug": slug(&self.state, holder(&self.state, digest)),
                "series": series,
                "volume": 1.0,
                "volume_end": null,
                "key": key,
                "kind": kind,
                "path": self.path(digest),
                "pages": figures.0,
                "slots": figures.1,
            })
        };
        let mut sides = [
            side(en, "Oshi", "en", "official", 3, 5),
            side(ja, "Oshinoko", "ja", "raw", 4, 6),
        ];
        sides.sort_by_key(|side| side["sha256"].to_string());
        let [a, b] = sides;
        serde_json::json!({
            "id": id,
            "v": 0.70,
            "long_paired": 2,
            "a": a,
            "b": b,
            "decided_at": null,
            "in_effect": false,
        })
    }

    /// Pair `id`'s decision, who made it and when.
    fn decision(&self, id: i64) -> (Option<String>, Option<i64>, Option<String>) {
        let conn = self.state.library.conn();
        conn.query_row(
            "SELECT decision, decided_by, decided_at FROM content_match WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("the pair's decision")
    }

    /// How many library updates have been asked for.
    fn requested(&self) -> i64 {
        taiyaku_library::proposal_processing::read(&self.state.library.conn())
            .expect("reads the queue")
            .requested
    }

    /// Whether volume `volume`'s two files sit in one work.
    fn together(&self, volume: &Suggestion) -> bool {
        holder(&self.state, &volume.en) == holder(&self.state, &volume.ja)
    }
}

/// Each state's list: the row with both sides' own fields, under its count;
/// an accepted row says when it was decided and whether it is in effect. No
/// state is Open, and a state no list has is a 400.
#[tokio::test]
async fn the_align_list_answers_each_state() {
    let s = Suggested::new("align-list", 1);
    let id = s.volumes[0].id;
    let none = serde_json::json!({ "suggestions": [], "counts": { "volume": 0 } });
    let one = |row: &serde_json::Value| serde_json::json!({ "suggestions": [row], "counts": { "volume": 1 } });
    let open = s.open_row();

    assert_eq!(s.listed("open").await, one(&open));
    assert_eq!(
        get_json(&s.router, "/api/library/align-suggestions").await,
        one(&open),
        "no state is Open"
    );
    assert_eq!(s.listed("accepted").await, none);
    assert_eq!(s.listed("dismissed").await, none);

    made(taiyaku_library::suggestions::dismiss(
        &s.state.library.conn(),
        id,
        ADMIN,
    ));
    let mut dismissed = open.clone();
    dismissed["decided_at"] = s.decision(id).2.expect("a time").into();
    assert_eq!(s.listed("dismissed").await, one(&dismissed));
    assert_eq!(s.listed("open").await, none);

    {
        let conn = s.state.library.conn();
        made(taiyaku_library::suggestions::reopen(&conn, id));
        made(taiyaku_library::suggestions::accept(&conn, id, ADMIN));
    }
    let mut accepted = open;
    accepted["decided_at"] = s.decision(id).2.expect("a time").into();
    assert_eq!(
        s.listed("accepted").await,
        one(&accepted),
        "no derive has applied it"
    );
    derived(&s.state);
    let applied = &s.listed("accepted").await["suggestions"][0];
    assert_eq!(applied["in_effect"], true, "{applied}");
    assert_eq!(applied["a"]["slug"], applied["b"]["slug"], "{applied}");

    for state in ["split", ""] {
        let path = format!("/api/library/align-suggestions?state={state}");
        let response = get(&s.router, &path).await;
        let status = response.status();
        let body = test_support::body_string(response).await;
        assert_eq!(
            (status, body.as_str()),
            (
                StatusCode::BAD_REQUEST,
                "state is one of open, accepted or dismissed"
            ),
            "{state:?}"
        );
    }
}

/// The Open list names each pair an accept cannot apply, by a word the web
/// words itself, and says nothing of a pair that applies. It only reads, so it
/// answers while another derive holds the lease, as a preview does not.
#[tokio::test]
async fn the_open_list_marks_what_an_accept_cannot_apply() {
    let s = Suggested::new("align-mark", 2);
    s.state
        .library
        .conn()
        .execute(
            "UPDATE work SET series_id_hand = series_id
              WHERE id = (SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
                           WHERE m.sha256 = ?1)",
            [&s.volumes[0].ja],
        )
        .expect("an admin holds volume 1's raw in its series");
    let held = test_support::holding_the_lease(&s.state.library);

    let open = s.listed("open").await;
    let marks: Vec<&serde_json::Value> = open["suggestions"]
        .as_array()
        .expect("the rows")
        .iter()
        .map(|row| &row["cannot_apply"])
        .collect();
    assert_eq!(
        marks,
        [&serde_json::json!("held-by-hand"), &serde_json::Value::Null],
        "{open}"
    );
    drop(held);
}

/// The inbox's `align` count is the rows the align list holds in the state
/// asked, at each step of a pass through them, and is left out at none. A
/// suggestion has no score of a proposal's 0 to 3, so no `min_score` narrows
/// the count, and neither does the kind a tab filters by.
#[tokio::test]
async fn the_align_count_is_the_rows_listed_in_each_state() {
    use taiyaku_library::suggestions;

    let s = Suggested::new("align-count", 3);
    let counted = async |expected: [usize; 3]| {
        for (state, n) in ["open", "accepted", "dismissed"].into_iter().zip(expected) {
            let list = s.listed(state).await;
            assert_eq!(
                list["suggestions"].as_array().map(Vec::len),
                Some(n),
                "{state}: {list}"
            );
            assert_eq!(list["counts"], serde_json::json!({ "volume": n }));
            for narrowed in ["", "&min_score=1", "&min_score=3", "&kind=edition-of"] {
                let path = format!("/api/library/proposals?state={state}{narrowed}");
                let inbox = get_json(&s.router, &path).await;
                assert_eq!(
                    inbox["counts"].get("align"),
                    (n > 0).then(|| n.into()).as_ref(),
                    "{path}: {inbox}"
                );
            }
        }
        let inbox = get_json(&s.router, "/api/library/proposals").await;
        assert_eq!(
            inbox["counts"].get("align"),
            (expected[0] > 0).then(|| expected[0].into()).as_ref(),
            "no state counts the open ones: {inbox}"
        );
    };

    counted([3, 0, 0]).await;
    made(suggestions::accept(
        &s.state.library.conn(),
        s.volumes[0].id,
        ADMIN,
    ));
    counted([2, 1, 0]).await;
    made(suggestions::dismiss(
        &s.state.library.conn(),
        s.volumes[1].id,
        ADMIN,
    ));
    made(suggestions::dismiss(
        &s.state.library.conn(),
        s.volumes[2].id,
        ADMIN,
    ));
    counted([0, 1, 2]).await;
}

/// An open suggestion's detail: the listing's own row, the pages its runs
/// pair, each from the row's `a` to its `b`, and what an accept would move
/// or why it would move nothing. A decided one has no preview, and reading
/// any of them moves no file.
#[tokio::test]
async fn the_suggestion_detail_names_its_pages_and_its_preview() {
    let s = Suggested::new("align-detail", 1);
    let volume = &s.volumes[0];
    let path = format!("/api/library/matches/{}/suggestion", volume.id);
    let slug_of = |digest: &str| slug(&s.state, holder(&s.state, digest));
    let pages = if volume.en < volume.ja {
        serde_json::json!([[0, 1], [1, 2]])
    } else {
        serde_json::json!([[1, 0], [2, 1]])
    };

    assert_eq!(
        get_json(&s.router, &path).await,
        serde_json::json!({
            "suggestion": s.open_row(),
            "pages": pages,
            "preview": {
                "moves": [{
                    "path": s.path(&volume.ja),
                    "before": {
                        "series": "Oshinoko", "work": slug_of(&volume.ja), "edition": "ja",
                    },
                    "after": {
                        "series": "Oshi", "work": slug_of(&volume.en), "edition": "ja",
                        "volume": 1.0, "volume_end": null,
                    },
                }],
                "reason": null,
            },
        })
    );
    assert_eq!(s.listed("open").await["suggestions"][0], s.open_row());

    let raw = holder(&s.state, &volume.ja);
    s.state
        .library
        .conn()
        .execute(
            "UPDATE work SET series_id_hand = series_id WHERE id = ?1",
            [raw],
        )
        .expect("an admin holds the raw where it is");
    let preview = get_json(&s.router, &path).await["preview"].clone();
    assert_eq!(
        (&preview["moves"], &preview["reason"]),
        (
            &serde_json::json!([]),
            &serde_json::json!("a file is held where it is by an admin's hand value")
        )
    );
    let blocked = &preview["blocked_by"];
    assert_eq!(
        (
            &blocked["kind"],
            &blocked["file"]["sha256"],
            &blocked["file"]["path"],
            &blocked["file"]["slug"],
            &blocked["hand"],
        ),
        (
            &serde_json::json!("held-by-hand"),
            &serde_json::json!(volume.ja),
            &serde_json::json!(s.path(&volume.ja)),
            &serde_json::json!(slug_of(&volume.ja)),
            &serde_json::json!({ "series": "Oshinoko", "title": null, "volume": null }),
        ),
        "the preview names the file the hand value holds, and the value"
    );
    assert_eq!(
        s.listed("open").await["counts"]["volume"],
        1,
        "listed all the same, by the file's own name"
    );

    for decide in ["dismissed", "accepted"] {
        {
            let conn = s.state.library.conn();
            if decide == "dismissed" {
                made(taiyaku_library::suggestions::dismiss(
                    &conn, volume.id, ADMIN,
                ));
            } else {
                made(taiyaku_library::suggestions::reopen(&conn, volume.id));
                made(taiyaku_library::suggestions::accept(
                    &conn, volume.id, ADMIN,
                ));
            }
        }
        assert_eq!(
            get_json(&s.router, &path).await,
            serde_json::json!({
                "suggestion": s.listed(decide).await["suggestions"][0],
                "pages": pages,
                "preview": null,
            }),
            "{decide}"
        );
    }
    assert!(!s.together(volume), "no detail moved a file");
}

/// A taken key's refusal answers what the web fills its two rules in with: the
/// files both match, the key the first gives, and the series the second sets,
/// or the word for why it sets none, and the title whose runs the first would
/// make one series again.
#[tokio::test]
async fn a_taken_keys_refusal_answers_what_its_two_rules_are_made_of() {
    for (original, pattern, suggested_key, set_series, no_series, ends_split) in [
        (
            "Oshinoko/Oshinoko v01.cbz",
            "Oshinoko/",
            "ja-oshinoko",
            Some("Oshi"),
            None,
            None,
        ),
        (
            "Oshi/Oshinoko v02.cbz",
            "Oshi/Oshinoko v02.cbz",
            "ja-oshinoko",
            None,
            Some("volume"),
            None,
        ),
        (
            "New/X-Force v01 (2014).cbz",
            "New/",
            "ja-new",
            None,
            Some("unmatched"),
            Some("X-Force"),
        ),
    ] {
        let s = Suggested::over(
            "align-key-taken",
            &["Oshi/Oshi v01.cbz".to_owned()],
            &[original.to_owned()],
            &["Oshi/Oshi v01.cbz", "Old/X-Force v01 (2002).cbz"],
        );
        let volume = &s.volumes[0];
        let path = format!("/api/library/matches/{}/suggestion", volume.id);
        let preview = get_json(&s.router, &path).await["preview"].clone();
        let blocked = &preview["blocked_by"];
        assert_eq!(blocked["moving"]["path"], s.path(&volume.ja), "{preview}");
        let holder = blocked["holder"]["path"].as_str().expect("the holder");
        assert!(
            holder.ends_with(&at("Raw", "Oshi/Oshi v01.cbz")),
            "{preview}"
        );
        let mut rest = blocked.clone();
        for side in ["holder", "moving"] {
            rest.as_object_mut().expect("the blocker").remove(side);
        }
        assert_eq!(
            rest,
            serde_json::json!({
                "kind": "key-taken",
                "key": "ja",
                "pattern": pattern,
                "suggested_key": suggested_key,
                "ends_split": ends_split,
                "set_series": set_series,
                "no_series": no_series,
            }),
            "{original}"
        );
    }
}

/// A library of `files` under `fixture`, each scanned, derived and read for matching
/// as it arrives, with their digests. "- Korean", "- French" and "- Raw" in a name
/// give the file an edition key.
fn library_keyed_by_name<const N: usize>(
    fixture: &test_support::Fixture,
    files: [&str; N],
) -> (taiyaku_library::Library, [String; N]) {
    use taiyaku_library::{derive, scan};

    let library =
        taiyaku_library::Library::open(&fixture.join("library.db")).expect("opens the store");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key) VALUES
         (100, 'regex', '- Korean', 'name', 'ko'), (100, 'regex', '- French', 'name', 'fr'),
         (100, 'regex', '- Raw', 'name', 'ja')",
    )
    .expect("keys the files by name");
    let dir = fixture.join("Comics");
    std::fs::create_dir_all(&dir).expect("makes the directory");
    let root = scan::add_root_in(&conn, &dir, scan::InLibrary::Named("Comics")).expect("adds it");
    let digests = files.map(|name| {
        let title = dir.join(name.split(" v").next().expect("a title"));
        std::fs::create_dir_all(&title).expect("makes the title's directory");
        let seed = conn
            .query_row("SELECT 10 * count(*) FROM scan_entry", [], |r| r.get(0))
            .expect("counts the files");
        let _ = taiyaku_read::test_support::cbz_pages(&title, name, 3, seed);
        scan::scan_root(&conn, &root).expect("scans it");
        derive::derive(&conn).expect("derives");
        let digest = taiyaku_read::member_digest(&title.join(name)).expect("hashes it");
        conn.execute(
            "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
             VALUES (?1, ?2, 'whole', 3, x'00')",
            rusqlite::params![digest, crate::fingerprint::VERSION],
        )
        .expect("reads it whole");
        digest
    });
    drop(conn);
    (library, digests)
}

/// Stores `one` and `two` as a pair at `v`. Answers its id.
fn paired_at(conn: &rusqlite::Connection, one: &str, two: &str, v: f64) -> i64 {
    conn.execute(
        "INSERT INTO content_match (sha_a, sha_b, v, long_paired, a_slots, b_slots,
                                    a_pages, b_pages, runs)
         VALUES (min(?1, ?2), max(?1, ?2), ?3, 3, 3, 3, 3, 3, '[]')",
        rusqlite::params![one, two, v],
    )
    .expect("stores the pair");
    conn.last_insert_rowid()
}

/// The Korean edition of a volume joins another volume, and the English one, whose
/// key is taken there, gets a work of its own (O1044). The detail names the volume
/// they left where a reader has a place in it, and is silent else.
#[tokio::test]
async fn the_suggestion_detail_names_a_volume_left_with_places_and_no_edition() {
    let fixture = test_support::Fixture::new("align-stranded");
    let files = [
        "Foo v03 - Korean.cbz",
        "Foobar v02 - Korean.cbz",
        "Foobar v02.cbz",
        "Foobar v01 - French.cbz",
        "Foo v01.cbz",
    ];
    let (library, [_, korean, _, french, foo]) = library_keyed_by_name(&fixture, files);
    let id = {
        let conn = library.conn();
        paired_at(&conn, &french, &foo, 0.89);
        taiyaku_library::derive::derive(&conn).expect("joins the pair at the bar");
        paired_at(&conn, &korean, &foo, 0.70)
    };
    let works = crate::Works::library(&library).expect("projects the works");
    let (router, state) = test_support::router_over(std::sync::Arc::new(library), works, &fixture);
    let path = format!("/api/library/matches/{id}/suggestion");
    let preview = get_json(&router, &path).await["preview"].clone();
    assert_ne!(preview["moves"], serde_json::json!([]), "{preview}");
    assert_eq!(preview.get("stranded"), None, "nobody reads it: {preview}");

    let saved = state
        .library
        .conn()
        .execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, at_sha256, at_nth, at_page)
             SELECT 1, e.work_id, e.key, 1, m.sha256, 0, 1
               FROM edition e JOIN member m ON m.edition_id = e.id
              WHERE m.path LIKE '%/Foobar v02%'",
            [],
        )
        .expect("a place in each edition of the volume");
    assert_eq!(saved, 2, "the fixture");

    let preview = get_json(&router, &path).await["preview"].clone();
    assert_eq!(
        preview["stranded"],
        serde_json::json!([{ "series": "Foo", "volume": 2.0, "volume_end": null }]),
        "{preview}"
    );
}

/// Accepted beside the pair at the bar, this one would have every later derive undo
/// the last (O1040): the detail names no move and says so, and an accept that comes
/// to rest carries no such word.
#[tokio::test]
async fn the_suggestion_detail_withholds_an_accept_whose_files_would_not_stay() {
    let fixture = test_support::Fixture::new("align-turns");
    let files = [
        "Foobaz v03.cbz",
        "Foobar v03 - French.cbz",
        "Foobar v03 - Raw.cbz",
        "Foobar v02 - Raw.cbz",
        "Quux v05 - Korean.cbz",
        "Corge v05.cbz",
    ];
    let (library, [baz, french, _, second, quux, corge]) = library_keyed_by_name(&fixture, files);
    let [turns, rests] = {
        let conn = library.conn();
        paired_at(&conn, &baz, &french, 0.91);
        taiyaku_library::derive::derive(&conn).expect("joins the pair at the bar");
        [
            paired_at(&conn, &french, &second, 0.70),
            paired_at(&conn, &quux, &corge, 0.70),
        ]
    };
    let works = crate::Works::library(&library).expect("projects the works");
    let (router, _) = test_support::router_over(std::sync::Arc::new(library), works, &fixture);

    let path = format!("/api/library/matches/{turns}/suggestion");
    assert_eq!(
        get_json(&router, &path).await["preview"],
        serde_json::json!({
            "moves": [],
            "reason": "it would make library updates keep moving these files",
            "moves_again": true,
        })
    );
    let path = format!("/api/library/matches/{rests}/suggestion");
    let preview = get_json(&router, &path).await["preview"].clone();
    assert_eq!(preview["moves"].as_array().map(Vec::len), Some(1));
    assert_eq!(preview.get("moves_again"), None, "{preview}");
}

/// A preview derives the whole store, so it refuses while another derive
/// runs, and answers once it ends. A decided suggestion has no preview to
/// wait for.
#[tokio::test]
async fn a_suggestions_preview_refuses_while_another_derive_holds_the_lease() {
    let s = Suggested::new("align-detail-lease", 2);
    let [open, dismissed] = [0, 1].map(|n: usize| s.volumes[n].id);
    made(taiyaku_library::suggestions::dismiss(
        &s.state.library.conn(),
        dismissed,
        ADMIN,
    ));
    let elsewhere = test_support::the_store_elsewhere(&s.state);
    let held = test_support::holding_the_lease(&elsewhere);

    assert_eq!(
        s.asked(Method::GET, open, "suggestion").await,
        (
            StatusCode::CONFLICT,
            "a scan or another library job is running; preview again once it has finished"
                .to_owned()
        )
    );
    let (status, body) = s.asked(Method::GET, dismissed, "suggestion").await;
    assert_eq!(status, StatusCode::OK, "{body}");

    drop(held);
    let (status, body) = s.asked(Method::GET, open, "suggestion").await;
    assert_eq!(status, StatusCode::OK, "{body}");
}

/// The web's accept applies by itself, as a proposal's does: with scans off,
/// the worker puts the raw on the English work, served under a mark that says
/// an admin accepted it.
#[tokio::test]
async fn accepting_a_suggestion_applies_with_scans_off() {
    let s = Suggested::new("align-accept-scans-off", 1);
    let volume = &s.volumes[0];
    s.state
        .library
        .conn()
        .execute("UPDATE root SET scan_interval_secs = 0", [])
        .expect("turns off scans");
    assert_eq!(s.state.works.len(), 2, "the fixture: a work each");

    let (status, body) = s.asked(Method::POST, volume.id, "accept").await;

    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(json_of(&body), serde_json::json!({ "sequence": 1 }));
    let (decision, by, _) = s.decision(volume.id);
    assert_eq!((decision.as_deref(), by), (Some("accepted"), ADMIN));
    assert_eq!(
        updated(&s.router, 1).await["latest"],
        serde_json::json!({ "first": 1, "through": 1, "outcome": "updated", "messages": [] })
    );
    assert!(s.together(volume), "the raw is on the English work");
    let works = get_json(&s.router, "/api/works").await;
    assert_eq!(works.as_array().map(Vec::len), Some(1), "{works}");
    let host = slug(&s.state, holder(&s.state, &volume.en));
    let panel = get_json(&s.router, &format!("/api/library/works/{host}/curation")).await;
    assert_eq!(
        marked(&panel),
        [
            ("en".to_owned(), serde_json::Value::Null),
            (
                "ja".to_owned(),
                serde_json::json!({ "id": volume.id, "score": 0.70, "accepted": true })
            ),
        ],
        "{panel}"
    );
}

/// The worker applies the decisions as they stand at its cutoff, not as they
/// were asked for: an accept taken back while it waits is one update with the
/// taking back, and the raw never leaves its own work.
#[tokio::test]
async fn an_accept_undone_before_the_update_runs_leaves_the_pair_apart() {
    let s = Suggested::new("align-accept-undone", 1);
    let volume = &s.volumes[0];
    {
        let _job = s.state.library_job.lock().unwrap();
        for (method, sequence) in [(Method::POST, 1), (Method::DELETE, 2)] {
            let (status, body) = s.asked(method, volume.id, "accept").await;
            assert_eq!(status, StatusCode::OK, "{body}");
            assert_eq!(json_of(&body), serde_json::json!({ "sequence": sequence }));
            let feed = get_json(&s.router, "/api/library/scans").await;
            let update = &feed["proposal_update"];
            assert_eq!(update["requested"], sequence, "{update}");
            assert_eq!(update["phase"], "waiting", "{update}");
        }
    }

    assert_eq!(
        updated(&s.router, 2).await["latest"],
        serde_json::json!({ "first": 1, "through": 2, "outcome": "updated", "messages": [] }),
        "one update covers both"
    );
    assert!(!s.together(volume), "the raw is on its own work");
    assert_eq!(s.listed("open").await["suggestions"][0], s.open_row());
}

/// Dismiss records the admin and Reopen clears them, each a 204; neither
/// changes the library, so neither asks for an update. Each refuses what it
/// cannot change.
#[tokio::test]
async fn dismiss_and_reopen_answer_204_and_queue_nothing() {
    let s = Suggested::new("align-dismiss", 1);
    let id = s.volumes[0].id;
    let done = (StatusCode::NO_CONTENT, String::new());
    let refused = |why: &str| (StatusCode::CONFLICT, format!("pair {id} {why}"));

    assert_eq!(
        s.asked(Method::DELETE, id, "dismiss").await,
        refused("is not dismissed")
    );
    assert_eq!(s.asked(Method::POST, id, "dismiss").await, done);
    let (decision, by, _) = s.decision(id);
    assert_eq!((decision.as_deref(), by), (Some("dismissed"), ADMIN));
    assert_eq!(
        s.asked(Method::POST, id, "dismiss").await,
        refused("is already dismissed")
    );
    assert_eq!(s.asked(Method::DELETE, id, "dismiss").await, done);
    assert_eq!(s.decision(id), (None, None, None));

    assert_eq!(s.requested(), 0, "no update was asked for");
    let feed = get_json(&s.router, "/api/library/scans").await;
    assert_eq!(feed["proposal_update"]["requested"], 0, "{feed}");
}

/// A Split outranks every decision here: each is a 409 naming the Split, and
/// none writes or asks for an update.
#[tokio::test]
async fn accepting_a_split_pair_is_a_conflict() {
    use taiyaku_library::matches::{self, State};

    let s = Suggested::new("align-split", 1);
    let id = s.volumes[0].id;
    matches::set_state(&s.state.library.conn(), &[id], State::Split, ADMIN).expect("splits it");

    for (method, act) in [
        (Method::POST, "accept"),
        (Method::DELETE, "accept"),
        (Method::POST, "dismiss"),
        (Method::DELETE, "dismiss"),
    ] {
        assert_eq!(
            s.asked(method.clone(), id, act).await,
            (
                StatusCode::CONFLICT,
                format!("pair {id} is kept apart by a Split; undo the Split first")
            ),
            "{method} {act}"
        );
    }
    assert_eq!(s.decision(id), (None, None, None));
    assert_eq!(s.requested(), 0, "no update was asked for");
}

/// An id no pair holds is a 404 on each route that takes one, and so is the
/// detail of a pair on no align list.
#[tokio::test]
async fn a_missing_pair_is_404_on_every_suggestion_route() {
    use taiyaku_library::matches::{self, State};

    let s = Suggested::new("align-missing", 1);
    let id = s.volumes[0].id;
    for (method, act) in [
        (Method::GET, "suggestion"),
        (Method::POST, "accept"),
        (Method::DELETE, "accept"),
        (Method::POST, "dismiss"),
        (Method::DELETE, "dismiss"),
    ] {
        assert_eq!(
            s.asked(method.clone(), 9999, act).await,
            (StatusCode::NOT_FOUND, "there is no match 9999".to_owned()),
            "{method} {act}"
        );
    }
    assert_eq!(s.requested(), 0, "no update was asked for");

    matches::set_state(&s.state.library.conn(), &[id], State::Split, ADMIN).expect("splits it");
    assert_eq!(
        s.asked(Method::GET, id, "suggestion").await,
        (
            StatusCode::NOT_FOUND,
            format!("match {id} is on no align list")
        )
    );
}

/// A store that fails under a decision is a 500 for a pair that is there:
/// only one that is not is a 404.
#[tokio::test]
async fn a_decision_the_store_cannot_write_is_a_500() {
    use taiyaku_library::suggestions;

    let s = Suggested::new("align-store-fails", 3);
    let [open, accepted, dismissed] = [0, 1, 2].map(|n: usize| s.volumes[n].id);
    {
        let conn = s.state.library.conn();
        made(suggestions::accept(&conn, accepted, ADMIN));
        made(suggestions::dismiss(&conn, dismissed, ADMIN));
        conn.execute_batch(
            "CREATE TRIGGER refuse_a_decision BEFORE UPDATE ON content_match
             BEGIN SELECT RAISE(ABORT, 'simulated store failure'); END;",
        )
        .expect("makes the store refuse");
    }

    for (method, id, act) in [
        (Method::POST, open, "accept"),
        (Method::DELETE, accepted, "accept"),
        (Method::POST, open, "dismiss"),
        (Method::DELETE, dismissed, "dismiss"),
        (Method::GET, open, "suggestion"),
    ] {
        let (status, body) = s.asked(method.clone(), id, act).await;
        assert_eq!(
            status,
            StatusCode::INTERNAL_SERVER_ERROR,
            "{method} {act}: {body}"
        );
        assert!(
            body.starts_with(crate::routes::COULD_NOT_ANSWER),
            "{method} {act}: {body}"
        );
    }
    assert_eq!(s.requested(), 0, "no update was asked for");
}
