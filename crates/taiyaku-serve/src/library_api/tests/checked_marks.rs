use axum::{
    Router,
    http::{Method, StatusCode},
    response::Response,
};
use serde_json::{Value, json};
use taiyaku_library::{account, scan};

use super::{
    get, get_json, mark_work, marks_reader, put_progress_body, test_support,
    two_volumes_of_two_editions,
};

async fn post(router: &Router, body: &Value) -> Response {
    test_support::send_json(router, Method::POST, "/api/library/marks", body).await
}

#[tokio::test]
async fn duplicate_edition_names_in_expected_saves_reject_the_mark_without_touching_progress() {
    let (_, state, _fixture, [slug, _]) = two_volumes_of_two_editions();
    let reader = marks_reader(&state, "duplicate edition reader", None);
    let (work, _) = mark_work(&state, &slug);
    let path = format!("/api/works/{slug}/progress");
    let mark = post(
        &reader,
        &json!({"action":"unread","series":[],"works":[work]}),
    )
    .await;
    assert_eq!(mark.status(), StatusCode::NO_CONTENT);
    let clear = mark.headers()["taiyaku-clear"].to_str().unwrap();
    put_progress_body(
        &reader,
        &slug,
        json!({"edition":"en","slot":1,"save":"current","knew_clear":clear}),
    )
    .await;
    let before = get_json(&reader, &path).await;
    assert_eq!(before["cleared"], clear);
    assert_eq!(before["positions"][0]["save"], "current");

    let mut outcomes = Vec::new();
    for saves in [
        r#"{"en":"current","en":"stale"}"#,
        r#"{"en":"stale","en":"current"}"#,
    ] {
        let request = format!(
            r#"{{"action":"unread","series":[],"works":[{work}],
                "expected":[{{"work":{work},"slug":"{slug}","cleared":"{clear}","saves":{saves}}}]}}"#
        );
        let response =
            test_support::send_raw(&reader, Method::POST, "/api/library/marks", &request).await;
        outcomes.push((response.status(), get_json(&reader, &path).await));
    }
    assert_eq!(
        outcomes,
        [
            (StatusCode::UNPROCESSABLE_ENTITY, before.clone()),
            (StatusCode::UNPROCESSABLE_ENTITY, before),
        ]
    );
}

#[tokio::test]
async fn stale_checked_unread_keeps_both_works_and_their_distinct_clear_ids() {
    let (_, state, _fixture, [first, second]) = two_volumes_of_two_editions();
    let reader = marks_reader(&state, "batch reader", None);
    let (a, _) = mark_work(&state, &first);
    let (b, _) = mark_work(&state, &second);
    let path_a = format!("/api/works/{first}/progress");
    let path_b = format!("/api/works/{second}/progress");

    let mut clears = Vec::new();
    for (slug, work, path, save) in [
        (&first, a, &path_a, "first-old"),
        (&second, b, &path_b, "second-old"),
    ] {
        let response = post(
            &reader,
            &json!({"action":"unread","series":[],"works":[work]}),
        )
        .await;
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        let clear = response.headers()["taiyaku-clear"].to_str().unwrap();
        put_progress_body(
            &reader,
            slug,
            json!({"edition":"en","slot":0,"save":save,"knew_clear":clear}),
        )
        .await;
        let observed = get_json(&reader, path).await;
        assert_eq!(observed["cleared"], clear);
        assert_eq!(observed["positions"][0]["save"], save);
        clears.push(clear.to_owned());
    }
    assert_ne!(clears[0], clears[1]);
    let batch = |second_save| {
        json!({
            "action":"unread","series":[],"works":[a,b],
            "expected":[
                {"work":a,"slug":first,"cleared":clears[0],"saves":{"en":"first-old"}},
                {"work":b,"slug":second,"cleared":clears[1],"saves":{"en":second_save}}
            ]
        })
    };
    put_progress_body(
        &reader,
        &second,
        json!({
            "edition":"en","slot":1,"save":"new",
            "knew":{"en":["second-old"]},"knew_clear":clears[1]
        }),
    )
    .await;
    let unchanged = get_json(&reader, &path_a).await;
    let advanced = get_json(&reader, &path_b).await;
    assert_eq!(advanced["positions"][0]["save"], "new");
    assert_eq!(advanced["positions"][0]["slot"], 1);
    assert_eq!(advanced["cleared"], clears[1]);

    let response = post(&reader, &batch("second-old")).await;
    assert_eq!(get_json(&reader, &path_a).await, unchanged);
    assert_eq!(get_json(&reader, &path_b).await, advanced);
    assert!(!response.headers().contains_key("taiyaku-clear"));
    assert!(!response.headers().contains_key("taiyaku-checked"));
    let status = response.status();
    let body = test_support::body_string(response).await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");

    let response = post(&reader, &batch("new")).await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert_eq!(response.headers()["taiyaku-checked"], "1");
    let clear = response.headers()["taiyaku-clear"].to_str().unwrap();
    assert!(!clears.iter().any(|prior| prior == clear));
    for path in [path_a, path_b] {
        assert_eq!(
            get_json(&reader, &path).await,
            json!({"positions":[],"cleared":clear})
        );
    }
}

#[tokio::test]
async fn checked_unread_refuses_the_whole_batch_when_progress_omits_a_saved_edition() {
    let (_, state, fixture, [complete, partial]) = two_volumes_of_two_editions();
    let [hub, other] = {
        let conn = state.library.conn();
        let roots = scan::roots(&conn).unwrap();
        ["hub", "other"].map(|dir| {
            let root = roots
                .iter()
                .find(|root| root.path == fixture.path().join(dir))
                .unwrap();
            test_support::library_of_root(&conn, root.id)
        })
    };
    assert_ne!(hub, other);
    let name = "reader with a hidden edition";
    let reader = marks_reader(&state, name, Some(hub));
    let user = account::by_name(&state.library.conn(), name)
        .unwrap()
        .unwrap()
        .0
        .id;
    assert!(account::grant_library(&state.library.conn(), user, other).unwrap());

    let (a, _) = mark_work(&state, &complete);
    let (b, _) = mark_work(&state, &partial);
    let path_a = format!("/api/works/{complete}/progress");
    let path_b = format!("/api/works/{partial}/progress");
    for (work, slug, save) in [(a, &complete, "first-en"), (b, &partial, "second-en")] {
        let response = post(
            &reader,
            &json!({"action":"unread","series":[],"works":[work]}),
        )
        .await;
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        let clear = response.headers()["taiyaku-clear"].to_str().unwrap();
        put_progress_body(
            &reader,
            slug,
            json!({"edition":"en","slot":1,"save":save,"knew_clear":clear}),
        )
        .await;
    }
    let before_a = get_json(&reader, &path_a).await;
    let clear_b = get_json(&reader, &path_b).await["cleared"].clone();
    assert!(before_a["cleared"].is_string());
    assert!(clear_b.is_string());
    assert_ne!(before_a["cleared"], clear_b);
    put_progress_body(
        &reader,
        &partial,
        json!({"edition":"raw","slot":0,"save":"second-raw","knew_clear":clear_b}),
    )
    .await;
    let before_b = get_json(&reader, &path_b).await;
    let saves = |progress: &Value| {
        Value::Object(
            progress["positions"]
                .as_array()
                .unwrap()
                .iter()
                .map(|position| {
                    (
                        position["edition"].as_str().unwrap().to_owned(),
                        position["save"].clone(),
                    )
                })
                .collect(),
        )
    };
    assert_eq!(
        saves(&before_b),
        json!({"en":"second-en","raw":"second-raw"})
    );
    assert_eq!(before_b["cleared"], clear_b);

    assert!(account::revoke_library(&state.library.conn(), user, other).unwrap());
    let observed_a = get_json(&reader, &path_a).await;
    let observed_b = get_json(&reader, &path_b).await;
    assert_eq!(observed_a, before_a);
    assert_eq!(saves(&observed_a), json!({"en":"first-en"}));
    assert_eq!(saves(&observed_b), json!({"en":"second-en"}));
    assert_eq!(observed_b["cleared"], clear_b);
    let response = post(
        &reader,
        &json!({
            "action":"unread","series":[],"works":[a,b],
            "expected":[
                {"work":a,"slug":complete,"cleared":observed_a["cleared"],"saves":saves(&observed_a)},
                {"work":b,"slug":partial,"cleared":observed_b["cleared"],"saves":saves(&observed_b)}
            ]
        }),
    )
    .await;

    assert_eq!(response.status(), StatusCode::CONFLICT);
    assert!(!response.headers().contains_key("taiyaku-clear"));
    assert!(!response.headers().contains_key("taiyaku-checked"));
    assert_eq!(get_json(&reader, &path_a).await, observed_a);
    assert_eq!(get_json(&reader, &path_b).await, observed_b);

    assert!(account::grant_library(&state.library.conn(), user, other).unwrap());
    assert_eq!(get_json(&reader, &path_a).await, before_a);
    assert_eq!(get_json(&reader, &path_b).await, before_b);
}

#[tokio::test]
async fn checked_unread_replay_cannot_replace_the_clear_after_a_lost_reply() {
    let (_, state, _fixture, [slug, _]) = two_volumes_of_two_editions();
    let reader = marks_reader(&state, "replaying reader", None);
    let (work, _) = mark_work(&state, &slug);
    let path = format!("/api/works/{slug}/progress");
    let batch = |cleared| {
        json!({
            "action":"unread","series":[],"works":[work],
            "expected":[{"work":work,"slug":slug,"cleared":cleared,"saves":{}}]
        })
    };
    let first_request = batch(Value::Null);
    assert_eq!(get(&reader, &path).await.status(), StatusCode::NO_CONTENT);
    let first = post(&reader, &first_request).await;
    assert_eq!(first.status(), StatusCode::NO_CONTENT);
    assert_eq!(first.headers()["taiyaku-checked"], "1");
    drop(first);

    let after_lost_reply = get_json(&reader, &path).await;
    let first_clear = after_lost_reply["cleared"].as_str().unwrap();
    let replay = post(&reader, &first_request).await;
    assert_eq!(replay.status(), StatusCode::CONFLICT);
    assert!(!replay.headers().contains_key("taiyaku-clear"));
    assert_eq!(get_json(&reader, &path).await, after_lost_reply);

    let second = post(&reader, &batch(json!(first_clear))).await;
    assert_eq!(second.status(), StatusCode::NO_CONTENT);
    let second_clear = second.headers()["taiyaku-clear"].to_str().unwrap();
    assert_ne!(second_clear, first_clear);
    let replay = post(&reader, &batch(json!(first_clear))).await;
    assert_eq!(replay.status(), StatusCode::CONFLICT);
    assert!(!replay.headers().contains_key("taiyaku-clear"));
    assert_eq!(
        get_json(&reader, &path).await,
        json!({"positions":[],"cleared":second_clear})
    );
}
