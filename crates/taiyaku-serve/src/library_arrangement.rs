//! Each account's arrangement of the libraries it sees, read and saved whole
//! (`docs/superpowers/specs/2026-12-18-library-groups-design.md`).

use std::sync::Arc;

use axum::{
    Json,
    extract::{FromRequest as _, Request, State},
    http::StatusCode,
    response::{IntoResponse as _, Response},
};
use rusqlite::{Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use taiyaku_library::arrangement::{self, Arrangement, Checked, Placed, Save, SaveError};

use crate::{ServeState, auth::Principal, library_api, routes};

/// The answer to a body that is not a save: one serde refuses, one over axum's
/// 2 MiB body limit, one sent without a JSON content type, or one with a base
/// below 0 or an id below 1.
const INVALID: &str = "invalid library arrangement";

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Item<'a> {
    Group {
        id: i64,
        name: &'a str,
        libraries: &'a [i64],
    },
    Library {
        id: i64,
    },
}

impl<'a> From<&'a arrangement::Item> for Item<'a> {
    fn from(item: &'a arrangement::Item) -> Self {
        match item {
            arrangement::Item::Group(group) => Self::Group {
                id: group.id,
                name: &group.name,
                libraries: &group.libraries,
            },
            arrangement::Item::Library(id) => Self::Library { id: *id },
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum SaveItem {
    Group {
        #[serde(default, deserialize_with = "sent_id")]
        id: Option<i64>,
        name: String,
        libraries: Vec<i64>,
    },
    Library {
        id: i64,
    },
}

/// An `id` sent must be a number: read as a new group, a `null` would delete the group it lost.
fn sent_id<'de, D: serde::Deserializer<'de>>(id: D) -> Result<Option<i64>, D::Error> {
    i64::deserialize(id).map(Some)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SaveBody {
    base: i64,
    items: Vec<SaveItem>,
}

impl SaveBody {
    /// The save this body asks for, or `None` for a base below 0 or an id
    /// below 1, which no stored arrangement can hold.
    fn into_save(self) -> Option<Save> {
        let ids = |ids: &[i64]| ids.iter().all(|&id| id >= 1);
        let items = self
            .items
            .into_iter()
            .map(|item| match item {
                SaveItem::Group {
                    id,
                    name,
                    libraries,
                } => (id.is_none_or(|id| id >= 1) && ids(&libraries)).then_some(Placed::Group {
                    id,
                    name,
                    libraries,
                }),
                SaveItem::Library { id } => (id >= 1).then_some(Placed::Library(id)),
            })
            .collect::<Option<Vec<_>>>()?;
        (self.base >= 0).then_some(Save {
            base: self.base,
            items,
        })
    }
}

/// `items` as this route answers them, for every answer that carries an
/// arrangement.
pub(crate) fn items_json(items: &[arrangement::Item]) -> serde_json::Value {
    serde_json::json!(items.iter().map(Item::from).collect::<Vec<_>>())
}

/// `arrangement` as `GET` answers it, and as the account page's first page
/// carries it, so that page's Libraries section is drawn with the page.
pub(crate) fn body(arrangement: &Arrangement) -> serde_json::Value {
    serde_json::json!({
        "revision": arrangement.revision,
        "items": items_json(&arrangement.items),
    })
}

fn answered(status: StatusCode, arrangement: &Arrangement) -> Response {
    (status, Json(body(arrangement))).into_response()
}

pub(crate) async fn get(State(state): State<Arc<ServeState>>, request: Request) -> Response {
    let Some(principal) = request.extensions().get::<Principal>().cloned() else {
        return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
    };
    library_api::on_the_library(state, "the library arrangement", move |conn| {
        match arrangement::current(conn, &principal.access, principal.user_id) {
            Ok(now) => answered(StatusCode::OK, &now),
            Err(why) => library_api::failed("the library arrangement", &why),
        }
    })
    .await
}

fn store(
    state: &ServeState,
    principal: &Principal,
    save: &Checked,
) -> Result<Arrangement, SaveError> {
    let conn = state.library.saving().map_err(SaveError::Store)?;
    // Immediate, so a second device's save waits for the first's commit and
    // meets its revision (a 409), not a lock it cannot upgrade (a store error).
    let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)
        .map_err(|e| SaveError::Store(e.to_string()))?;
    let saved = arrangement::save(&tx, &principal.access, principal.user_id, save)?;
    tx.commit().map_err(|e| SaveError::Store(e.to_string()))?;
    Ok(saved)
}

pub(crate) async fn put(State(state): State<Arc<ServeState>>, request: Request) -> Response {
    let Some(principal) = request.extensions().get::<Principal>().cloned() else {
        return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
    };
    // Every refusal of the shape is one answer, whichever extractor or check
    // refused it, a body over the size limit too: `INVALID` is its one copy,
    // not axum's wording.
    let Ok(Json(body)) = Json::<SaveBody>::from_request(request, &state).await else {
        return (StatusCode::BAD_REQUEST, INVALID).into_response();
    };
    let Some(save) = body.into_save() else {
        return (StatusCode::BAD_REQUEST, INVALID).into_response();
    };
    // Its own rules read no store, so they are checked before `store` takes
    // the write lock every other writer waits on.
    let save = match arrangement::check(&save) {
        Ok(save) => save,
        Err(why) => return (StatusCode::BAD_REQUEST, why).into_response(),
    };
    match tokio::task::spawn_blocking(move || store(&state, &principal, &save)).await {
        Ok(Ok(saved)) => answered(StatusCode::OK, &saved),
        Ok(Err(SaveError::Stale(now))) => answered(StatusCode::CONFLICT, &now),
        Ok(Err(SaveError::Malformed(why))) => (StatusCode::BAD_REQUEST, why).into_response(),
        Ok(Err(SaveError::Store(why))) => routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            "saving the library arrangement failed",
            &why,
        ),
        Err(why) => routes::panicked("saving the library arrangement", &why),
    }
}

#[cfg(test)]
mod tests;
