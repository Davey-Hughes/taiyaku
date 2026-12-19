use std::sync::Arc;
use std::time::Duration;

use axum::Router;
use axum::body::Body;
use axum::http::{Method, Request, StatusCode, header};
use axum::response::Response;
use serde_json::{Value, json};
use taiyaku_library::test_support::{plant_arrangement, plant_arrangement_contract};
use taiyaku_library::{Library, account, browse};
use tower::ServiceExt as _;

use crate::test_support::{self, Fixture, authenticating_as, body_string};
use crate::{ServeState, Works, build_router};

const PATH: &str = "/api/me/library-arrangement";
const INVALID: &str = "invalid library arrangement";

fn contract() -> Value {
    serde_json::from_str(include_str!(
        "../../../../docs/contracts/library-arrangement.json"
    ))
    .expect("library arrangement contract is JSON")
}

fn id(value: &Value) -> i64 {
    value
        .as_i64()
        .unwrap_or_else(|| panic!("an id in the contract: {value}"))
}

/// The contract's accounts and libraries, its reader granted `visible` and
/// holding `stored` unless that is null, and a router signed in as the reader.
fn contract_router(
    contract: &Value,
    visible: &Value,
    stored: &Value,
) -> (Router, Arc<ServeState>, Fixture) {
    let fixture = Fixture::new("arrangement-contract");
    let (router, state) =
        contract_router_over(test_support::library(), &fixture, contract, visible, stored);
    (router, state, fixture)
}

/// [`contract_router`] over `library`.
fn contract_router_over(
    library: Arc<Library>,
    fixture: &Fixture,
    contract: &Value,
    visible: &Value,
    stored: &Value,
) -> (Router, Arc<ServeState>) {
    let reader = id(&contract["reader"]);
    {
        let conn = library.conn();
        let visible: Vec<i64> = visible
            .as_array()
            .expect("the visible libraries")
            .iter()
            .map(id)
            .collect();
        plant_arrangement_contract(&conn, contract, &visible);
        if !stored.is_null() {
            plant_arrangement(&conn, reader, stored);
        }
    }
    let (_, state) = test_support::router_over(library, Works::fixed(Vec::new()), fixture);
    let router = authenticating_as(build_router(state.clone()), &state.library, reader);
    (router, state)
}

async fn send(router: &Router, method: Method, body: Option<&Value>) -> Response {
    let mut request = Request::builder().method(method).uri(PATH);
    if body.is_some() {
        request = request.header(header::CONTENT_TYPE, "application/json");
    }
    router
        .clone()
        .oneshot(
            request
                .body(body.map_or_else(Body::empty, |value| Body::from(value.to_string())))
                .unwrap(),
        )
        .await
        .unwrap()
}

async fn arrangement(router: &Router) -> Value {
    let response = send(router, Method::GET, None).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        response.headers()[header::CACHE_CONTROL],
        "private, no-store"
    );
    serde_json::from_str(&body_string(response).await).unwrap()
}

async fn put(router: &Router, save: &Value) -> (StatusCode, String) {
    let response = send(router, Method::PUT, Some(save)).await;
    let status = response.status();
    (status, body_string(response).await)
}

fn parsed(body: &str) -> Value {
    serde_json::from_str(body).unwrap_or_else(|e| panic!("a JSON answer ({e}): {body}"))
}

async fn library_status(router: &Router) -> Value {
    test_support::get_json(router, "/api/library/status").await
}

/// The ids of a status's libraries, in its order.
fn ids(libraries: &Value) -> Vec<i64> {
    libraries
        .as_array()
        .unwrap_or_else(|| panic!("a list of libraries: {libraries}"))
        .iter()
        .map(|library| id(&library["id"]))
        .collect()
}

#[tokio::test]
async fn arrangement_reads_follow_the_contract() {
    let contract = contract();
    for case in contract["arrangements"].as_array().unwrap() {
        let (reader, _state, _fixture) =
            contract_router(&contract, &case["visible"], &case["stored"]);
        let expect = &case["expect"];
        assert_eq!(
            arrangement(&reader).await,
            json!({"revision": expect["revision"], "items": expect["items"]}),
            "{}",
            case["case"]
        );
    }
}

#[tokio::test]
async fn arrangement_saves_follow_the_contract() {
    let contract = contract();
    let saves = &contract["saves"];
    for case in saves["cases"].as_array().unwrap() {
        let (reader, _state, _fixture) =
            contract_router(&contract, &saves["visible"], &saves["stored"]);
        let name = &case["case"];
        let (status, body) = put(&reader, &case["save"]).await;
        assert_eq!(json!(status.as_u16()), case["code"], "{name}: {body}");
        match status {
            StatusCode::OK => {
                assert_eq!(parsed(&body), case["answer"], "{name}");
                assert_eq!(arrangement(&reader).await, case["answer"], "{name}");
            }
            StatusCode::CONFLICT => {
                assert_eq!(case["answer"], "current", "{name}");
                assert_eq!(parsed(&body), saves["current"], "{name}");
            }
            _ => assert_eq!(json!(body), case["answer"], "{name}"),
        }
        if status != StatusCode::OK {
            assert_eq!(arrangement(&reader).await, saves["current"], "{name}");
        }
    }
}

#[tokio::test]
async fn arrangement_shape_failures_answer_400() {
    let contract = contract();
    let saves = &contract["saves"];
    let (reader, _state, _fixture) =
        contract_router(&contract, &saves["visible"], &saves["stored"]);
    let refused = (StatusCode::BAD_REQUEST, INVALID.to_owned());
    for save in saves["invalid"].as_array().unwrap() {
        assert_eq!(put(&reader, save).await, refused, "{save}");
        assert_eq!(arrangement(&reader).await, saves["current"], "{save}");
    }
    let valid = &saves["cases"][0];
    assert_eq!(valid["code"], 200, "a save the contract accepts");
    let response = reader
        .clone()
        .oneshot(
            Request::put(PATH)
                .body(Body::from(valid["save"].to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    assert_eq!((status, body_string(response).await), refused);
    assert_eq!(arrangement(&reader).await, saves["current"]);

    let mut oversized = valid["save"].to_string();
    oversized.push_str(&" ".repeat(2 * 1024 * 1024));
    let response = reader
        .clone()
        .oneshot(
            Request::put(PATH)
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(oversized))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    assert_eq!(
        (status, body_string(response).await),
        refused,
        "a save over the 2 MiB body limit"
    );
    assert_eq!(arrangement(&reader).await, saves["current"]);
}

/// A save holds at most the contract's limit of groups: the group past it is
/// refused and nothing is stored, and a save of the limit is accepted.
#[tokio::test]
async fn a_save_holds_at_most_the_group_count_limit() {
    let contract = contract();
    let saves = &contract["saves"];
    let rule = &saves["group_count"];
    let limit = rule["limit"]
        .as_u64()
        .and_then(|limit| usize::try_from(limit).ok())
        .expect("the group count limit");
    let groups = |count: usize| {
        let items: Vec<Value> = (1..=count)
            .map(|name| json!({"kind": "group", "name": name.to_string(), "libraries": []}))
            .collect();
        json!({"base": saves["stored"]["revision"], "items": items})
    };
    let (reader, _state, _fixture) =
        contract_router(&contract, &saves["visible"], &saves["stored"]);

    assert_eq!(
        put(&reader, &groups(limit + 1)).await,
        (
            StatusCode::BAD_REQUEST,
            rule["answer"].as_str().unwrap().to_owned()
        )
    );
    assert_eq!(arrangement(&reader).await, saves["current"]);
    let (status, body) = put(&reader, &groups(limit)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let saved = parsed(&body);
    let kept = saved["items"]
        .as_array()
        .expect("the saved items")
        .iter()
        .filter(|item| item["kind"] == "group")
        .count();
    assert_eq!(kept, limit, "{body}");
}

#[tokio::test]
async fn arrangement_is_each_accounts_own() {
    let contract = contract();
    let (reader, state, _fixture) =
        contract_router(&contract, &contract["saves"]["visible"], &Value::Null);
    let other = authenticating_as(
        build_router(state.clone()),
        &state.library,
        id(&contract["other"]["account"]),
    );
    let (status, body) = put(
        &reader,
        &json!({"base": 0, "items": [{"kind": "group", "name": "Mine", "libraries": [11]}]}),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let saved = parsed(&body);
    assert_eq!(arrangement(&reader).await, saved);
    let mine = saved["items"][0]["id"]
        .as_i64()
        .expect("the new group's id");

    let theirs = &contract["other"]["group"];
    let revision = &contract["other"]["revision"];
    assert_eq!(
        arrangement(&other).await,
        json!({"revision": revision, "items": [
            {"kind": "group", "id": theirs["id"], "name": theirs["name"], "libraries": []}
        ]})
    );
    let taking = json!({"base": revision, "items": [{"kind": "group", "id": mine, "name": "Mine", "libraries": []}]});
    assert_eq!(
        put(&other, &taking).await,
        (StatusCode::BAD_REQUEST, format!("no group {mine}"))
    );
    assert_eq!(arrangement(&reader).await, saved);
}

#[tokio::test]
async fn a_save_from_another_device_is_not_undone() {
    let contract = contract();
    let (first, state, _fixture) =
        contract_router(&contract, &contract["saves"]["visible"], &Value::Null);
    let second = authenticating_as(
        build_router(state.clone()),
        &state.library,
        id(&contract["reader"]),
    );
    let (status, body) = put(
        &first,
        &json!({"base": 0, "items": [{"kind": "group", "name": "Manga", "libraries": [11, 12]}]}),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let saved = parsed(&body);
    assert_eq!(saved["revision"], 1);

    let (status, body) = put(
        &second,
        &json!({"base": 0, "items": [{"kind": "library", "id": 13}]}),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert_eq!(parsed(&body), saved);
    assert_eq!(arrangement(&second).await, saved);
}

/// A save meets another writer holding the store's write lock. One breaking
/// its own rules is refused without waiting for the lock. One made from the
/// revision the other writer replaces waits for its commit and answers 409
/// with what it committed: begun DEFERRED, it would read the old revision and
/// then fail to take the lock, a 500. On a file, since an in-memory library
/// has one connection and no second writer.
#[tokio::test]
async fn a_save_racing_another_writer_answers_409() {
    let contract = contract();
    let saves = &contract["saves"];
    let fixture = Fixture::new("arrangement-race");
    let library = Library::open(&fixture.path().join("library.db")).expect("a file-backed library");
    let (reader, state) = contract_router_over(
        Arc::new(library),
        &fixture,
        &contract,
        &saves["visible"],
        &saves["stored"],
    );
    let other = state.library.saving().expect("a second connection");
    other
        .execute_batch("BEGIN IMMEDIATE")
        .expect("the other writer takes the lock");
    other
        .execute(
            "UPDATE library_arrangement SET revision = revision + 1 WHERE user_id = ?1",
            [id(&contract["reader"])],
        )
        .expect("the other writer moves the revision");

    let twice = json!({"base": saves["stored"]["revision"], "items": [
        {"kind": "library", "id": 11}, {"kind": "library", "id": 11},
    ]});
    let refused = tokio::time::timeout(Duration::from_secs(2), put(&reader, &twice))
        .await
        .expect("a save breaking its own rules answers without the lock");
    assert_eq!(
        refused,
        (
            StatusCode::BAD_REQUEST,
            "library 11 is placed more than once".to_owned()
        )
    );

    let stale =
        json!({"base": saves["stored"]["revision"], "items": [{"kind": "library", "id": 11}]});
    let mut racing = tokio::spawn({
        let reader = reader.clone();
        async move { put(&reader, &stale).await }
    });
    assert!(
        tokio::time::timeout(Duration::from_secs(1), &mut racing)
            .await
            .is_err(),
        "the save waits for the other writer's commit"
    );
    other
        .execute_batch("COMMIT")
        .expect("the other writer commits");
    let (status, body) = racing.await.expect("the save ends");
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    let mut current = saves["current"].clone();
    current["revision"] = json!(id(&saves["current"]["revision"]) + 1);
    assert_eq!(parsed(&body), current);
}

#[tokio::test]
async fn the_status_follows_the_contract() {
    let contract = contract();
    for case in contract["arrangements"].as_array().unwrap() {
        let (reader, _state, _fixture) =
            contract_router(&contract, &case["visible"], &case["stored"]);
        let expect = &case["expect"];
        let status = library_status(&reader).await;
        assert_eq!(
            json!(ids(&status["libraries"])),
            expect["libraries"],
            "{}",
            case["case"]
        );
        assert_eq!(status["arrangement"], expect["items"], "{}", case["case"]);
    }
}

/// A library added after a save comes after every place the save made, and
/// adding it moves no revision. **Every library is placed, and the new one's
/// name sorts before them all**, so a status that listed it by name would put
/// it first.
#[tokio::test]
async fn a_library_added_after_a_save_comes_last() {
    let contract = contract();
    let (reader, state, _fixture) =
        contract_router(&contract, &contract["saves"]["visible"], &Value::Null);
    account::set_every_library(&state.library.conn(), id(&contract["reader"]))
        .expect("the reader sees every library");
    let (code, body) = put(
        &reader,
        &json!({"base": 0, "items": [
            {"kind": "group", "name": "Manga", "libraries": [11, 12]},
            {"kind": "library", "id": 16},
            {"kind": "library", "id": 13},
            {"kind": "library", "id": 15},
            {"kind": "library", "id": 14},
        ]}),
    )
    .await;
    assert_eq!(code, StatusCode::OK, "{body}");
    let saved = parsed(&body);

    let added = test_support::plant_root(&state.library.conn(), 120, "/lib/Anthologies");
    let status = library_status(&reader).await;
    assert_eq!(
        ids(&status["libraries"]),
        [11, 12, 16, 13, 15, 14, added],
        "{status}"
    );
    let mut items = saved["items"].as_array().expect("the saved items").clone();
    items.push(json!({"kind": "library", "id": added}));
    assert_eq!(status["arrangement"], json!(items), "{status}");
    assert_eq!(arrangement(&reader).await["revision"], saved["revision"]);
}

/// OPDS lists the libraries by name whatever order the account saved: the
/// arrangement orders the sidebars, not the feeds.
#[tokio::test]
async fn opds_keeps_listing_libraries_by_name() {
    let contract = contract();
    let (reader, state, _fixture) =
        contract_router(&contract, &contract["saves"]["visible"], &Value::Null);
    let by_name: Vec<i64> = {
        let conn = state.library.conn();
        let access = account::access_for(&conn, id(&contract["reader"])).expect("the access");
        browse::status(&conn, &access)
            .expect("the status")
            .libraries
            .iter()
            .map(|library| library.id)
            .collect()
    };
    let reversed: Vec<i64> = by_name.iter().rev().copied().collect();
    let items: Vec<Value> = reversed
        .iter()
        .map(|library| json!({"kind": "library", "id": library}))
        .collect();
    let (code, body) = put(&reader, &json!({"base": 0, "items": items})).await;
    assert_eq!(code, StatusCode::OK, "{body}");
    assert_eq!(ids(&library_status(&reader).await["libraries"]), reversed);

    let response = test_support::get(&reader, "/opds/v1.2/libraries").await;
    assert_eq!(response.status(), StatusCode::OK);
    let feed = body_string(response).await;
    let mut listed: Vec<(usize, i64)> = by_name
        .iter()
        .map(|&library| {
            let at = feed
                .find(&format!("<id>taiyaku:library:{library}</id>"))
                .unwrap_or_else(|| panic!("library {library} is listed: {feed}"));
            (at, library)
        })
        .collect();
    listed.sort_unstable();
    let order: Vec<i64> = listed.into_iter().map(|(_, library)| library).collect();
    assert_eq!(order, by_name, "{feed}");
}
