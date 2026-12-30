use std::{collections::HashMap, path::Path, sync::Arc};

use axum::{
    Json,
    extract::{Extension, Query, State},
    http::{HeaderName, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
};
use serde::Deserialize;
use taiyaku_library::{
    marks::{self, Action, MarkError, Selection},
    state::Arrival,
};
use taiyaku_read::FileStamp;

use super::HomeQuery;
use crate::{ServeState, auth::Principal};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Body {
    action: MarkAction,
    works: Vec<i64>,
    series: Vec<i64>,
    #[serde(default, deserialize_with = "expectations")]
    expected: Option<Vec<marks::Expected>>,
}

// Only omission selects the unconditional protocol. An explicit null must
// fail to decode so a malformed offline request cannot erase progress.
fn expectations<'de, D: serde::Deserializer<'de>>(
    de: D,
) -> Result<Option<Vec<marks::Expected>>, D::Error> {
    Vec::deserialize(de).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum MarkAction {
    Read,
    Unread,
}

pub(crate) async fn mark(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    Query(query): Query<HomeQuery>,
    Json(body): Json<Body>,
) -> Response {
    let scope = match super::scope_of(&principal, query.library, query.group) {
        Ok(scope) => scope,
        Err(refused) => return refused,
    };
    let checked = body.expected.is_some();
    let arrival = Arrival::next();
    let result = tokio::task::spawn_blocking(move || {
        let selection = Selection {
            works: body.works,
            series: body.series,
        };
        let action = match body.action {
            MarkAction::Read => Action::Read,
            MarkAction::Unread => Action::Unread,
        };
        let prepared = {
            let conn = state.library.read();
            match body.expected {
                Some(expected) => marks::prepare_checked(
                    &conn,
                    principal.user_id,
                    scope,
                    &selection,
                    action,
                    expected,
                ),
                None => marks::prepare(&conn, principal.user_id, scope, &selection, action),
            }
        }?;
        // A newer arrival can supersede a work while files are checked. Let
        // apply decide which works still need evidence before refusing any.
        let books = state.book_cache_dir();
        let stamps: HashMap<_, _> = prepared
            .books()
            .iter()
            .filter_map(|book| Some((book.work, crate::book::verify_mark_book(&books, book).ok()?)))
            .collect();
        marks::apply(
            &state.library.conn(),
            state.library.progress_order(),
            arrival,
            &prepared,
            |book| {
                stamps.get(&book.work).is_some_and(|stamp| {
                    FileStamp::of_path(Path::new(&book.path)).ok().as_ref() == Some(stamp)
                })
            },
        )
    })
    .await;

    let mut response = match result {
        Ok(Ok(None)) => StatusCode::NO_CONTENT.into_response(),
        Ok(Ok(Some(clear_id))) => match HeaderValue::from_str(&clear_id) {
            Ok(value) => (
                StatusCode::NO_CONTENT,
                [(HeaderName::from_static("taiyaku-clear"), value)],
            )
                .into_response(),
            Err(why) => crate::routes::answered_and_logged(
                StatusCode::INTERNAL_SERVER_ERROR,
                "encoding Taiyaku-Clear header failed",
                &why.to_string(),
            ),
        },
        Ok(Err(MarkError::Invalid)) => {
            (StatusCode::BAD_REQUEST, "Invalid selection.").into_response()
        }
        Ok(Err(MarkError::Changed)) => {
            let message = if checked {
                "The mark was not applied. Review your reading progress before trying again."
            } else {
                "The selection has changed or is unavailable. Refresh and try again."
            };
            (StatusCode::CONFLICT, message).into_response()
        }
        Ok(Err(MarkError::Store(why))) => crate::routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            "marking library progress failed",
            &why,
        ),
        Err(why) => crate::routes::panicked("marking library progress", &why),
    };
    if checked && response.status() == StatusCode::NO_CONTENT {
        response.headers_mut().insert(
            HeaderName::from_static("taiyaku-checked"),
            HeaderValue::from_static("1"),
        );
    }
    response
}
