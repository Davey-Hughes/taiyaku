//! Account reading direction choices, limited to targets the reader can see.

use std::sync::Arc;

use axum::{
    Json,
    extract::{FromRequest as _, Request, State},
    http::{Extensions, HeaderValue, StatusCode},
    response::{IntoResponse as _, Response},
};
use rusqlite::{Connection, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use taiyaku_library::{
    account::Access,
    browse, libraries,
    reading_direction::{self as store, Direction as StoreDirection, Target as StoreTarget},
};

use crate::{ServeState, auth::Principal, library_api, routes};

#[derive(Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Target {
    Global {},
    Library { id: i64 },
    Series { id: i64 },
    Work { slug: String },
}

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum Direction {
    Rtl,
    Ltr,
}

impl From<Direction> for StoreDirection {
    fn from(direction: Direction) -> Self {
        match direction {
            Direction::Rtl => Self::Rtl,
            Direction::Ltr => Self::Ltr,
        }
    }
}

impl From<StoreDirection> for Direction {
    fn from(direction: StoreDirection) -> Self {
        match direction {
            StoreDirection::Rtl => Self::Rtl,
            StoreDirection::Ltr => Self::Ltr,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Write {
    target: Target,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    direction: Option<Direction>,
    seed: bool,
    writer: String,
    sequence: i64,
}

#[derive(Serialize)]
struct Entry {
    target: Target,
    direction: Option<Direction>,
    revision: i64,
}

#[derive(Serialize)]
struct Snapshot {
    user_id: i64,
    entries: Vec<Entry>,
}

fn library_visible(conn: &Connection, access: &Access, id: i64) -> Result<bool, String> {
    Ok(access.grants(id) && libraries::name_of(conn, id)?.is_some())
}

impl Target {
    fn resolve(&self, conn: &Connection, access: &Access) -> Result<Option<StoreTarget>, String> {
        match self {
            Self::Global {} => Ok(Some(StoreTarget::Global)),
            Self::Library { id } => {
                Ok(library_visible(conn, access, *id)?.then_some(StoreTarget::Library(*id)))
            }
            Self::Series { id } => Ok(browse::visible_series_exists(conn, access, *id)
                .map_err(|e| e.to_string())?
                .then_some(StoreTarget::Series(*id))),
            Self::Work { slug } => Ok(browse::visible_standalone_by_slug(conn, access, slug)
                .map_err(|e| e.to_string())?
                .map(StoreTarget::Work)),
        }
    }

    fn visible(
        target: StoreTarget,
        conn: &Connection,
        access: &Access,
    ) -> Result<Option<Self>, String> {
        match target {
            StoreTarget::Global => Ok(Some(Self::Global {})),
            StoreTarget::Library(id) => {
                Ok(library_visible(conn, access, id)?.then_some(Self::Library { id }))
            }
            StoreTarget::Series(id) => Ok(browse::visible_series_exists(conn, access, id)
                .map_err(|e| e.to_string())?
                .then_some(Self::Series { id })),
            StoreTarget::Work(id) => Ok(browse::visible_standalone_slug(conn, access, id)
                .map_err(|e| e.to_string())?
                .map(|slug| Self::Work { slug })),
        }
    }
}

fn snapshot(conn: &Connection, principal: &Principal) -> Result<Snapshot, String> {
    // Read the choices and their catalog visibility from the same snapshot.
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Deferred)
        .map_err(|e| e.to_string())?;
    let mut entries = Vec::new();
    for entry in store::entries(&tx, principal.user_id).map_err(|e| e.to_string())? {
        if let Some(target) = Target::visible(entry.target, &tx, &principal.access)? {
            entries.push(Entry {
                target,
                direction: entry.direction.map(Into::into),
                revision: entry.revision,
            });
        }
    }
    Ok(Snapshot {
        user_id: principal.user_id,
        entries,
    })
}

pub(crate) async fn get(State(state): State<Arc<ServeState>>, request: Request) -> Response {
    let Some(principal) = request.extensions().get::<Principal>().cloned() else {
        return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
    };
    library_api::on_the_library(state, "reading directions", move |conn| {
        match snapshot(conn, &principal) {
            Ok(snapshot) => Json(snapshot).into_response(),
            Err(why) => library_api::failed("reading directions", &why),
        }
    })
    .await
}

/// The `taiyaku-reading-direction` header of the document at `slug`: which way
/// this account reads it, and the series a flip in the reader writes to.
/// `file_says` is the document's `work.reading`.
///
/// `None` without a [`Principal`] and for a work the store does not have.
///
/// # Errors
///
/// Why the choices cannot be read. The book still opens, without the header, and
/// the client then reads it as `work.reading` says.
pub(crate) async fn header(
    state: &Arc<ServeState>,
    extensions: &Extensions,
    slug: &str,
    file_says: taiyaku_core::Direction,
) -> Result<Option<HeaderValue>, String> {
    let Some(principal) = extensions.get::<Principal>().cloned() else {
        return Ok(None);
    };
    let state = Arc::clone(state);
    let slug = slug.to_owned();
    tokio::task::spawn_blocking(move || {
        resolved(&state.library.read(), &principal, &slug, file_says)
    })
    .await
    .map_err(|why| why.to_string())??
    .map(|resolved| HeaderValue::try_from(header_text(resolved)).map_err(|why| why.to_string()))
    .transpose()
}

fn resolved(
    conn: &Connection,
    principal: &Principal,
    slug: &str,
    file_says: taiyaku_core::Direction,
) -> Result<Option<store::Resolved>, String> {
    let file_says = match file_says {
        taiyaku_core::Direction::RightToLeft => StoreDirection::Rtl,
        taiyaku_core::Direction::LeftToRight => StoreDirection::Ltr,
    };
    // Read the choices and what each library holds from the same snapshot.
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Deferred)
        .map_err(|e| e.to_string())?;
    store::resolve(&tx, principal.user_id, &principal.access, slug, file_says)
}

fn header_text(resolved: store::Resolved) -> String {
    let direction = match resolved.direction {
        StoreDirection::Rtl => "rtl",
        StoreDirection::Ltr => "ltr",
    };
    match resolved.series {
        Some(id) => format!("{direction}; series={id}"),
        None => direction.to_owned(),
    }
}

fn is_writer_uuid(writer: &str) -> bool {
    writer.len() == 36
        && writer.bytes().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        })
}

impl Write {
    fn valid(&self) -> bool {
        let valid_target = match &self.target {
            Target::Global {} => true,
            Target::Series { id } | Target::Library { id } => *id > 0,
            Target::Work { slug } => !slug.is_empty(),
        };
        valid_target
            && self.sequence > 0
            && is_writer_uuid(&self.writer)
            && (self.direction.is_some()
                || !(self.seed || matches!(self.target, Target::Global {})))
    }
}

/// How many writers a demo's visitor may change directions from. Each new one is
/// a row, and anybody can be a visitor, so without a limit one could add rows for
/// as long as they liked. A client goes on as the one writer it began as.
const VISITOR_WRITERS_MAX: i64 = 32;

fn apply(state: &ServeState, principal: &Principal, write: &Write) -> Result<StatusCode, String> {
    let conn = state.library.saving()?;
    let tx = Transaction::new_unchecked(&conn, TransactionBehavior::Immediate)
        .map_err(|e| e.to_string())?;
    let Some(target) = write.target.resolve(&tx, &principal.access)? else {
        return Ok(StatusCode::NOT_FOUND);
    };
    let writer = write.writer.to_ascii_lowercase();
    if principal.visitor
        && !store::has_room_for(&tx, principal.user_id, &writer, VISITOR_WRITERS_MAX)
            .map_err(|e| e.to_string())?
    {
        return Ok(StatusCode::FORBIDDEN);
    }
    store::apply(
        &tx,
        principal.user_id,
        &store::Write {
            target,
            direction: write.direction.map(Into::into),
            seed: write.seed,
            writer,
            sequence: write.sequence,
        },
    )
    .map_err(|e| e.to_string())?;
    tx.commit().map_err(|e| e.to_string())?;
    Ok(StatusCode::NO_CONTENT)
}

pub(crate) async fn put(State(state): State<Arc<ServeState>>, request: Request) -> Response {
    let Some(principal) = request.extensions().get::<Principal>().cloned() else {
        return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
    };
    let Json(write) = match Json::<Write>::from_request(request, &state).await {
        Ok(write) => write,
        Err(why) => return why.into_response(),
    };
    if !write.valid() {
        return (StatusCode::BAD_REQUEST, "invalid reading direction write").into_response();
    }
    match tokio::task::spawn_blocking(move || apply(&state, &principal, &write)).await {
        Ok(Ok(StatusCode::NOT_FOUND)) => {
            (StatusCode::NOT_FOUND, "reading direction target not found").into_response()
        }
        Ok(Ok(StatusCode::FORBIDDEN)) => (
            StatusCode::FORBIDDEN,
            "a demo visitor can change reading directions from 32 writers at most",
        )
            .into_response(),
        Ok(Ok(status)) => status.into_response(),
        Ok(Err(why)) => routes::answered_and_logged(
            StatusCode::INTERNAL_SERVER_ERROR,
            "saving reading direction failed",
            &why,
        ),
        Err(why) => routes::panicked("saving reading direction", &why),
    }
}

#[cfg(test)]
mod tests;
