use axum::Router;
use axum::body::Body;
use axum::http::{Method, Request, StatusCode, header};
use axum::response::Response;
use serde_json::{Value, json};
use taiyaku_library::{Library, account, import};
use tower::ServiceExt as _;

use crate::test_support::{self, Fixture, authenticating_as, body_string};
use crate::{ServeState, Works, build_router};

const PATH: &str = "/api/me/reading-direction";
const WRITER: &str = "7e3c4438-6cb3-45be-93fa-7717bbdd405d";

fn contract() -> Value {
    serde_json::from_str(include_str!(
        "../../../../docs/contracts/reading-direction.json"
    ))
    .expect("reading direction contract is JSON")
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

async fn snapshot(router: &Router) -> Value {
    let response = send(router, Method::GET, None).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_private(&response);
    serde_json::from_str(&body_string(response).await).unwrap()
}

fn assert_private(response: &Response) {
    assert_eq!(
        response.headers()[header::CACHE_CONTROL],
        "private, no-store"
    );
}

async fn accept(router: &Router, write: &Value) {
    let response = send(router, Method::PUT, Some(write)).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT, "{write}");
    assert_private(&response);
    assert!(body_string(response).await.is_empty());
}

fn edit(target: Value, direction: Value, writer: &str, sequence: i64) -> Value {
    json!({"target": target, "direction": direction, "seed": false, "writer": writer, "sequence": sequence})
}

fn add_reader(library: &Library) {
    library
        .conn()
        .execute(
            "INSERT INTO user (id, name, role, password_hash) VALUES (7, 'reader', 'user', ?1)",
            [test_support::FIXTURE_PHC],
        )
        .unwrap();
}

fn contract_router() -> (Router, std::sync::Arc<ServeState>, Fixture) {
    let fixture = Fixture::new("direction-contract");
    let library = test_support::library();
    add_reader(&library);
    {
        let conn = library.conn();
        conn.execute_batch(
            "INSERT INTO library (id, name) VALUES (3, 'Empty');
             INSERT INTO series (id, sort_title) VALUES (42, 'Serial');",
        )
        .unwrap();
        account::set_every_library(&conn, 7).unwrap();
        let one_shot = test_support::work(fixture.path());
        import::scanned(&conn, &one_shot.sidecar(), None).unwrap();
        let serial = taiyaku_core::Sidecar::from_json(
            r#"{"taiyaku":1,"work":{"title":"Serial","reading":"rtl"},
                 "editions":{"raw":{"label":"Raw","members":[{"path":"serial.cbz","sha256":"serial","pages":2}]}},
                 "hub":"raw","alignments":[]}"#,
        )
        .unwrap();
        import::scanned(&conn, &serial, None).unwrap();
        conn.execute_batch(
            "UPDATE work SET slug = 'one-shot' WHERE slug = 't';
             UPDATE work SET series_id = 42 WHERE slug = 'serial';
             INSERT INTO progress (user_id, work_id, edition, slot)
               SELECT 7, id, 'raw', 2 FROM work WHERE slug = 'one-shot';",
        )
        .unwrap();
    }
    let (_, state) = test_support::router_over(library, Works::fixed(Vec::new()), &fixture);
    let reader = authenticating_as(build_router(state.clone()), &state.library, 7);
    (reader, state, fixture)
}

#[tokio::test]
async fn direction_round_trip() {
    let (reader, state, _fixture) = contract_router();
    let admin = test_support::authenticating(build_router(state.clone()), &state.library);
    let other_device = authenticating_as(build_router(state.clone()), &state.library, 7);
    let contract = contract();
    let writes = contract["writes"].as_array().unwrap();
    accept(&reader, &writes[0]).await;
    assert_eq!(snapshot(&reader).await, contract["snapshot"]);
    accept(&reader, &writes[1]).await;
    accept(&reader, &writes[2]).await;
    accept(&other_device, &writes[3]).await;
    accept(&other_device, &writes[4]).await;
    accept(&reader, &writes[0]).await;
    let mut uppercase_retry = writes[0].clone();
    uppercase_retry["writer"] = json!(WRITER.to_ascii_uppercase());
    accept(&reader, &uppercase_retry).await;
    let mut losing_seed = writes[0].clone();
    losing_seed["seed"] = json!(true);
    losing_seed["sequence"] = json!(4);
    accept(&reader, &losing_seed).await;

    let expected = json!({"user_id":7,"entries":[
        {"target":{"kind":"global"},"direction":"ltr","revision":1},
        {"target":{"kind":"library","id":3},"direction":"rtl","revision":1},
        {"target":{"kind":"series","id":42},"direction":null,"revision":2},
        {"target":{"kind":"work","slug":"one-shot"},"direction":"ltr","revision":1}
    ]});
    assert_eq!(snapshot(&other_device).await, expected);
    assert_eq!(snapshot(&admin).await, json!({"user_id":1,"entries":[]}));

    let mut admin_edit = writes[4].clone();
    admin_edit["direction"] = json!("rtl");
    accept(&admin, &admin_edit).await;
    assert_eq!(
        snapshot(&admin).await,
        json!({"user_id":1,"entries":[
            {"target":{"kind":"work","slug":"one-shot"},"direction":"rtl","revision":1}
        ]})
    );
    assert_eq!(snapshot(&reader).await, expected);

    let conn = state.library.conn();
    let unchanged: (String, i64, i64) = conn
        .query_row(
            "SELECT w.reading, p.slot, (SELECT COUNT(*) FROM progress)
             FROM work w JOIN progress p ON p.work_id = w.id
             WHERE w.slug = 'one-shot' AND p.user_id = 7 AND p.edition = 'raw'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .unwrap();
    assert_eq!(unchanged, ("rtl".into(), 2, 1));
}

#[tokio::test]
async fn direction_invalid() {
    let (reader, _state, _fixture) = contract_router();
    let contract = contract();
    accept(&reader, &contract["writes"][0]).await;
    for write in contract["invalid"].as_array().unwrap() {
        let response = send(&reader, Method::PUT, Some(write)).await;
        assert!(
            matches!(
                response.status(),
                StatusCode::BAD_REQUEST | StatusCode::UNPROCESSABLE_ENTITY
            ),
            "{} for {write}",
            response.status()
        );
        assert_eq!(snapshot(&reader).await, contract["snapshot"], "{write}");
    }
    for field in ["target", "seed", "writer", "sequence"] {
        let mut write = contract["writes"][1].clone();
        write.as_object_mut().unwrap().remove(field);
        let status = send(&reader, Method::PUT, Some(&write)).await.status();
        assert!(
            matches!(
                status,
                StatusCode::BAD_REQUEST | StatusCode::UNPROCESSABLE_ENTITY
            ),
            "{field}: {status}"
        );
    }
    for extra in [
        edit(json!({"kind":"series","id":42}), json!("rtl"), WRITER, -1),
        edit(json!({"kind":"library","id":-3}), json!("rtl"), WRITER, 9),
        edit(json!({"kind":"work","slug":""}), json!("rtl"), WRITER, 9),
        edit(json!({"kind":"series","id":42}), json!("rtl"), "", 9),
    ] {
        let status = send(&reader, Method::PUT, Some(&extra)).await.status();
        assert!(
            matches!(
                status,
                StatusCode::BAD_REQUEST | StatusCode::UNPROCESSABLE_ENTITY
            ),
            "{extra}: {status}"
        );
        assert_eq!(snapshot(&reader).await, contract["snapshot"], "{extra}");
    }
    accept(&reader, &contract["writes"][1]).await;
    assert_eq!(
        snapshot(&reader).await,
        json!({"user_id":7,"entries":[
            {"target":{"kind":"series","id":42},"direction":null,"revision":2}
        ]})
    );
}

#[tokio::test]
async fn direction_visibility() {
    let nested = test_support::router_over_a_library_nested_in_another();
    let state = &nested.state;
    let anonymous = build_router(state.clone());
    let global = edit(json!({"kind":"global"}), json!("ltr"), WRITER, 1);
    assert_eq!(
        send(&anonymous, Method::GET, None).await.status(),
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        send(&anonymous, Method::PUT, Some(&global)).await.status(),
        StatusCode::UNAUTHORIZED
    );

    add_reader(&state.library);
    let reader = authenticating_as(anonymous, &state.library, 7);
    let fixture = Fixture::new("direction-hand-import");
    let (shared_series, filed, hand, hidden_series) = {
        let conn = state.library.conn();
        account::grant_library(&conn, 7, nested.manga).unwrap();
        account::grant_library(&conn, 7, nested.kids).unwrap();
        let (shared, kid): (i64, String) = conn
            .query_row(
                "SELECT series_id, slug FROM work WHERE title LIKE 'Kids Book%'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        let manga_series: i64 = conn
            .query_row(
                "SELECT series_id FROM work WHERE title LIKE 'Manga Book%'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE work SET series_id = ?1 WHERE series_id = ?2",
            [shared, manga_series],
        )
        .unwrap();
        let one_shot = test_support::work(fixture.path());
        let hand_id =
            import::sidecar(&conn, &one_shot.sidecar(), &fixture.join("taiyaku.json")).unwrap();
        let hand_slug: String = conn
            .query_row("SELECT slug FROM work WHERE id = ?1", [hand_id], |row| {
                row.get(0)
            })
            .unwrap();
        (shared, kid, hand_slug, manga_series)
    };
    let series = json!({"kind":"series","id":shared_series});
    let manga = json!({"kind":"library","id":nested.manga});
    let kids = json!({"kind":"library","id":nested.kids});
    let scanned = json!({"kind":"work","slug":filed});
    let hand = json!({"kind":"work","slug":hand});
    accept(&reader, &global).await;
    for (target, sequence) in [(&manga, 2), (&kids, 3), (&series, 4)] {
        accept(
            &reader,
            &edit(target.clone(), json!("rtl"), WRITER, sequence),
        )
        .await;
    }

    {
        let conn = state.library.conn();
        account::revoke_library(&conn, 7, nested.manga).unwrap();
    }
    assert_eq!(
        snapshot(&reader).await,
        json!({"user_id":7,"entries":[
            {"target":{"kind":"global"},"direction":"ltr","revision":1},
            {"target":kids,"direction":"rtl","revision":1},
            {"target":series,"direction":"rtl","revision":1}
        ]})
    );
    let absent = edit(
        json!({"kind":"work","slug":"absent"}),
        json!("ltr"),
        WRITER,
        5,
    );
    let response = send(&reader, Method::PUT, Some(&absent)).await;
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
    let missing_body = body_string(response).await;
    for target in [
        manga,
        json!({"kind":"library","id":999}),
        json!({"kind":"series","id":hidden_series}),
        json!({"kind":"series","id":999}),
        scanned.clone(),
        hand.clone(),
    ] {
        let write = edit(target, json!("ltr"), WRITER, 5);
        let response = send(&reader, Method::PUT, Some(&write)).await;
        assert_eq!(response.status(), StatusCode::NOT_FOUND, "{write}");
        assert_eq!(body_string(response).await, missing_body);
    }
    accept(&reader, &edit(series.clone(), json!("ltr"), WRITER, 5)).await;
    // Reaching a nested library's directory exposes its series, not the nested library itself.
    let manga_reader = &nested.manga_reader;
    assert_eq!(
        send(
            manga_reader,
            Method::PUT,
            Some(&edit(kids.clone(), json!("rtl"), WRITER, 1))
        )
        .await
        .status(),
        StatusCode::NOT_FOUND
    );
    accept(manga_reader, &edit(series.clone(), json!("rtl"), WRITER, 1)).await;
    let admin = &nested.admin;
    accept(
        admin,
        &edit(json!({"kind":"global"}), json!("rtl"), WRITER, 1),
    )
    .await;
    accept(admin, &edit(hand.clone(), json!("ltr"), WRITER, 2)).await;
    assert_eq!(
        snapshot(admin).await,
        json!({"user_id":1,"entries":[
            {"target":{"kind":"global"},"direction":"rtl","revision":1},
            {"target":hand,"direction":"ltr","revision":1}
        ]})
    );

    test_support::mark_missing(state, &filed);
    let response = send(
        &reader,
        Method::PUT,
        Some(&edit(series.clone(), json!("rtl"), WRITER, 6)),
    )
    .await;
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
    assert_eq!(
        snapshot(&reader).await,
        json!({"user_id":7,"entries":[
            {"target":{"kind":"global"},"direction":"ltr","revision":1},
            {"target":kids,"direction":"rtl","revision":1}
        ]})
    );
    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE work SET series_id = ?1 WHERE series_id = ?2 AND slug <> ?3",
            rusqlite::params![hidden_series, shared_series, filed],
        )
        .unwrap();
        conn.execute("UPDATE work SET series_id = NULL WHERE slug = ?1", [&filed])
            .unwrap();
    }
    let hidden = edit(
        json!({"kind":"series","id":hidden_series}),
        json!("rtl"),
        WRITER,
        6,
    );
    assert_eq!(
        send(&reader, Method::PUT, Some(&hidden)).await.status(),
        StatusCode::NOT_FOUND
    );
    let write = edit(scanned.clone(), json!("rtl"), WRITER, 6);
    assert_eq!(
        send(&reader, Method::PUT, Some(&write)).await.status(),
        StatusCode::NOT_FOUND
    );
    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE work SET missing_since = NULL WHERE slug = ?1",
            [&filed],
        )
        .unwrap();
    }
    accept(&reader, &write).await;
    assert_eq!(
        snapshot(&reader).await,
        json!({"user_id":7,"entries":[
            {"target":{"kind":"global"},"direction":"ltr","revision":1},
            {"target":kids,"direction":"rtl","revision":1},
            {"target":scanned,"direction":"rtl","revision":1}
        ]})
    );
    {
        let conn = state.library.conn();
        conn.execute(
            "UPDATE work SET series_id = ?1 WHERE slug = ?2",
            rusqlite::params![shared_series, filed],
        )
        .unwrap();
    }
    assert_eq!(
        snapshot(&reader).await,
        json!({"user_id":7,"entries":[
            {"target":{"kind":"global"},"direction":"ltr","revision":1},
            {"target":kids,"direction":"rtl","revision":1},
            {"target":series,"direction":"ltr","revision":2}
        ]})
    );
    account::revoke_library(&state.library.conn(), 7, nested.kids).unwrap();
    assert_eq!(
        snapshot(&reader).await,
        json!({"user_id":7,"entries":[
            {"target":{"kind":"global"},"direction":"ltr","revision":1}
        ]})
    );
}
