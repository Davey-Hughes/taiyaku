use std::sync::Arc;

use axum::{
    Json,
    body::Bytes,
    extract::{Extension, FromRequest, Path as AxPath, Query, Request, State},
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
};
use taiyaku_library::account::Access;
use taiyaku_library::{browse, custom_cover};

use crate::auth::Principal;
use crate::library_api::{
    cover_target_address, edition_cover_address, edition_custom_cover_address, failed,
    series_custom_cover_address, uri_component, work_custom_cover_address,
    work_fallback_cover_address,
};
use crate::{ServeState, cover};

#[derive(Clone)]
enum CoverTargetKind {
    Series(i64),
    Work(String),
    Edition(String, String),
}

impl CoverTargetKind {
    fn label(&self) -> String {
        match self {
            Self::Series(id) => format!("cover of series {id}"),
            Self::Work(slug) => format!("cover of work `{slug}`"),
            Self::Edition(slug, edition) => format!("cover of `{edition}` of `{slug}`"),
        }
    }

    fn missing_message(&self) -> String {
        match self {
            Self::Series(id) => format!("no series {id}"),
            Self::Work(slug) => format!("no work `{slug}`"),
            Self::Edition(slug, edition) => format!("no edition `{edition}` of `{slug}`"),
        }
    }

    fn url(&self, sha256: &str) -> String {
        match self {
            Self::Series(id) => series_custom_cover_address(*id, sha256),
            Self::Work(slug) => work_custom_cover_address(slug, sha256),
            Self::Edition(slug, edition) => edition_custom_cover_address(slug, edition, sha256),
        }
    }
}

enum UploadRejection {
    NotFound(String),
    Invalid(cover::CustomCoverReject),
    Store(String),
}

fn json_error(status: StatusCode, message: impl Into<String>) -> Response {
    (status, Json(serde_json::json!({ "error": message.into() }))).into_response()
}

fn no_covers_dir() -> Response {
    json_error(
        StatusCode::CONFLICT,
        "this library is in memory and has no directory for custom covers",
    )
}

fn target_exists(conn: &rusqlite::Connection, target: &CoverTargetKind) -> Result<bool, String> {
    let exists = match target {
        CoverTargetKind::Series(id) => conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM series WHERE id = ?1)",
            [id],
            |row| row.get::<_, bool>(0),
        ),
        CoverTargetKind::Work(slug) => conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM work WHERE slug = ?1)",
            [slug],
            |row| row.get::<_, bool>(0),
        ),
        CoverTargetKind::Edition(slug, edition) => conn.query_row(
            "SELECT EXISTS(
                 SELECT 1
                   FROM edition
                   JOIN work ON work.id = edition.work_id
                  WHERE work.slug = ?1 AND edition.key = ?2
             )",
            rusqlite::params![slug, edition],
            |row| row.get::<_, bool>(0),
        ),
    };
    exists.map_err(|e| format!("checking custom cover target: {e}"))
}

enum UpdatedCover {
    Missing,
    Updated { prev: Option<String> },
}

fn set_target_cover(
    conn: &rusqlite::Connection,
    target: &CoverTargetKind,
    sha256: Option<&str>,
) -> Result<UpdatedCover, String> {
    let updated = match target {
        CoverTargetKind::Series(id) => custom_cover::set_series_cover(conn, *id, sha256)?,
        CoverTargetKind::Work(slug) => custom_cover::set_work_cover(conn, slug, sha256)?,
        CoverTargetKind::Edition(slug, edition) => {
            custom_cover::set_edition_cover(conn, slug, edition, sha256)?
        }
    };
    Ok(match updated {
        None => UpdatedCover::Missing,
        Some(prev) => UpdatedCover::Updated { prev },
    })
}

fn gc_removed(conn: &rusqlite::Connection, dir: &std::path::Path, sha256: &str, action: &str) {
    if let Err(why) = custom_cover::gc_if_unreferenced(conn, dir, sha256) {
        crate::routes::log_line(&mut std::io::stderr(), action, &why);
    }
}

fn fallback_after_delete(
    conn: &rusqlite::Connection,
    user_id: i64,
    target: &CoverTargetKind,
) -> Result<Option<String>, String> {
    match target {
        CoverTargetKind::Series(id) => Ok(browse::cover_work(conn, &Access::Every, *id)?
            .and_then(|cover| cover_target_address(&cover))),
        CoverTargetKind::Work(slug) => Ok(browse::work(conn, &Access::Every, user_id, slug)?
            .and_then(|detail| work_fallback_cover_address(&detail.card))),
        CoverTargetKind::Edition(slug, edition) => {
            Ok(
                browse::work(conn, &Access::Every, user_id, slug)?.and_then(|detail| {
                    detail
                        .card
                        .editions
                        .iter()
                        .find(|e| e.key == *edition)
                        .and_then(|e| {
                            edition_cover_address(
                                &detail.card.slug,
                                detail.card.custom_cover_sha256.as_deref(),
                                e,
                            )
                        })
                }),
            )
        }
    }
}

fn valid_cover_edge(query: &[(String, String)]) -> Option<u32> {
    crate::routes::first_query_value(query, "w")
        .and_then(|w| w.parse::<u32>().ok())
        .filter(|edge| cover::COVER_LONG_EDGES.contains(edge))
}

fn append_custom_query(base: String, query: &[(String, String)]) -> String {
    let mut params = Vec::new();
    if let Some(v) = crate::routes::first_query_value(query, "v") {
        params.push(format!("v={}", uri_component(v)));
    }
    if let Some(w) = valid_cover_edge(query) {
        params.push(format!("w={w}"));
    }
    if params.is_empty() {
        base
    } else {
        format!("{base}?{}", params.join("&"))
    }
}

fn series_fallback_location(
    target: &browse::CoverTarget,
    query: &[(String, String)],
) -> Option<String> {
    if target.edition_custom_cover_sha256.is_some() {
        return Some(append_custom_query(
            format!(
                "/api/library/works/{}/{}/cover",
                uri_component(&target.slug),
                uri_component(&target.edition),
            ),
            query,
        ));
    }
    if target.work_custom_cover_sha256.is_some() {
        return Some(append_custom_query(
            format!("/api/library/works/{}/cover", uri_component(&target.slug)),
            query,
        ));
    }
    target.page_zero_sha256.as_deref()?;
    let tile = format!(
        "/api/works/{}/{}/pages/0/thumb",
        uri_component(&target.slug),
        uri_component(&target.edition),
    );
    Some(match valid_cover_edge(query) {
        Some(edge) => format!("{tile}?w={edge}"),
        None => tile,
    })
}

/// Return the generation permit on a missing original so the caller can
/// resolve the current target and serve it without queueing a second time.
pub(crate) async fn serve_custom_cover(
    state: &ServeState,
    sha256: String,
    what: &str,
    query: &[(String, String)],
    headers: &HeaderMap,
    permit: cover::CoverPermit,
) -> Result<Response, crate::limit::PriorityPermit<'static>> {
    let raw_w = crate::routes::first_query_value(query, "w");
    let valid_w = valid_cover_edge(query);
    let long_edge = valid_w.unwrap_or(cover::LONG_EDGE);
    let w_matches_sent = raw_w.is_none() || valid_w == Some(long_edge);
    let v_matches = crate::routes::first_query_value(query, "v")
        .is_some_and(|v| v == cover::custom_cover_version(&sha256));
    let freshness = crate::routes::image_cache_control(w_matches_sent && v_matches);
    let tag = cover::custom_cover_etag(&sha256, long_edge);
    if crate::routes::if_none_match_hits(headers, &tag) {
        return Ok(crate::routes::not_modified(&tag, Some(freshness)));
    }

    let Some(dir) = state.custom_covers_dir.clone() else {
        return Ok(crate::routes::unreadable(
            what,
            "no custom-covers directory configured",
        ));
    };
    let digest = sha256.clone();
    let fetched = cover::cover_at(
        &state.cache_dir,
        &sha256,
        None,
        long_edge,
        None,
        permit,
        move || custom_cover::read_bytes(&dir, &digest),
    )
    .await;

    Ok(match fetched {
        Ok(Ok(cover::CoverImage::Ready(bytes))) => (
            [
                (header::CONTENT_TYPE, "image/jpeg".to_string()),
                (header::ETAG, tag),
                (header::CACHE_CONTROL, freshness.to_string()),
            ],
            bytes,
        )
            .into_response(),
        Ok(Ok(cover::CoverImage::Missing(permit))) => return Err(permit),
        Ok(Err(why)) => crate::routes::unreadable(what, &why),
        Err(why) => crate::routes::panicked("custom cover generation", &why),
    })
}

async fn put_target_cover(
    state: Arc<ServeState>,
    principal: Principal,
    target: CoverTargetKind,
    request: Request,
) -> Response {
    if let Some(refusal) =
        crate::session::administering_or_forbidden(&principal, request.extensions())
    {
        return refusal;
    }
    // Use the route's DefaultBodyLimit and the same rejection as Axum's Bytes extractor.
    let body = match Bytes::from_request(request, &state).await {
        Ok(bytes) => bytes,
        Err(rejection) => return rejection.into_response(),
    };
    let Some(dir) = state.custom_covers_dir.clone() else {
        return no_covers_dir();
    };

    let reading = Arc::clone(&state);
    let lookup_target = target.clone();
    let exists = tokio::task::spawn_blocking(move || {
        let conn = reading.library.read();
        target_exists(&conn, &lookup_target)
    })
    .await;
    match exists {
        Ok(Ok(true)) => {}
        Ok(Ok(false)) => return json_error(StatusCode::NOT_FOUND, target.missing_message()),
        Ok(Err(why)) => return crate::routes::store_failed_as_json(&why),
        Err(why) => return crate::routes::panicked_as_json("saving custom cover", &why),
    }

    let permit = cover::GENERATION_LIMIT
        .acquire(crate::limit::Priority::Background)
        .await;
    let outcome = tokio::task::spawn_blocking(move || {
        // The worker owns the permit so cancellation cannot free it during decode.
        cover::validate_custom_cover(&body).map_err(UploadRejection::Invalid)?;
        drop(permit);
        // Take SQLite's writer lock before reusing bytes so another process
        // cannot collect them before the new reference is committed.
        let mut conn = state.library.conn();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(|e| {
                UploadRejection::Store(format!("starting custom cover publication: {e}"))
            })?;
        if !target_exists(&tx, &target).map_err(UploadRejection::Store)? {
            return Err(UploadRejection::NotFound(target.missing_message()));
        }
        let sha256 = custom_cover::write_bytes(&dir, &body).map_err(UploadRejection::Store)?;
        let updated =
            set_target_cover(&tx, &target, Some(&sha256)).map_err(UploadRejection::Store)?;
        let prev = match updated {
            UpdatedCover::Missing => {
                drop(tx);
                gc_removed(
                    &conn,
                    &dir,
                    &sha256,
                    "cleaning up orphaned custom cover failed",
                );
                return Err(UploadRejection::NotFound(target.missing_message()));
            }
            UpdatedCover::Updated { prev } => prev,
        };
        tx.commit().map_err(|e| {
            UploadRejection::Store(format!("committing custom cover publication: {e}"))
        })?;
        if prev.as_deref() != Some(sha256.as_str())
            && let Some(old) = prev
        {
            gc_removed(
                &conn,
                &dir,
                &old,
                "cleaning up replaced custom cover failed",
            );
        }
        Ok(target.url(&sha256))
    })
    .await;

    match outcome {
        Ok(Ok(url)) => Json(serde_json::json!({
            "cover": url,
            "custom_cover": true,
        }))
        .into_response(),
        Ok(Err(UploadRejection::NotFound(why))) => json_error(StatusCode::NOT_FOUND, why),
        Ok(Err(UploadRejection::Invalid(cover::CustomCoverReject::Empty))) => json_error(
            StatusCode::BAD_REQUEST,
            "cover upload body must not be empty",
        ),
        Ok(Err(UploadRejection::Invalid(cover::CustomCoverReject::UnsupportedMediaType(why)))) => {
            json_error(StatusCode::UNSUPPORTED_MEDIA_TYPE, why)
        }
        Ok(Err(UploadRejection::Invalid(cover::CustomCoverReject::InvalidImage(why)))) => {
            json_error(StatusCode::BAD_REQUEST, why)
        }
        Ok(Err(UploadRejection::Store(why))) => crate::routes::store_failed_as_json(&why),
        Err(why) => crate::routes::panicked_as_json("saving custom cover", &why),
    }
}

async fn delete_target_cover(
    state: Arc<ServeState>,
    principal: Principal,
    extensions: axum::http::Extensions,
    target: CoverTargetKind,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let Some(dir) = state.custom_covers_dir.clone() else {
        return no_covers_dir();
    };

    let outcome = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        let updated = set_target_cover(&conn, &target, None).map_err(Err)?;
        let prev = match updated {
            UpdatedCover::Missing => return Err(Ok(target.missing_message())),
            UpdatedCover::Updated { prev } => prev,
        };
        if let Some(old) = prev {
            gc_removed(&conn, &dir, &old, "cleaning up removed custom cover failed");
        }
        fallback_after_delete(&conn, principal.user_id, &target).map_err(Err)
    })
    .await;

    match outcome {
        Ok(Ok(fallback)) => Json(serde_json::json!({
            "cover": fallback,
            "custom_cover": false,
        }))
        .into_response(),
        Ok(Err(Ok(missing))) => json_error(StatusCode::NOT_FOUND, missing),
        Ok(Err(Err(why))) => crate::routes::store_failed_as_json(&why),
        Err(why) => crate::routes::panicked_as_json("deleting custom cover", &why),
    }
}

pub(crate) async fn get_series_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    AxPath(id): AxPath<i64>,
    Query(query): Query<Vec<(String, String)>>,
    headers: HeaderMap,
) -> Response {
    get_target_cover(
        state,
        principal,
        CoverTargetKind::Series(id),
        query,
        headers,
    )
    .await
}

enum CoverLocation {
    Custom(String),
    Redirect(String),
}

fn resolve_cover_location(
    conn: &rusqlite::Connection,
    access: &Access,
    target: &CoverTargetKind,
    query: &[(String, String)],
) -> Result<Option<CoverLocation>, String> {
    let digest = match target {
        CoverTargetKind::Work(slug) => browse::work_custom_cover(conn, access, slug)?,
        CoverTargetKind::Edition(slug, edition) => {
            browse::edition_custom_cover(conn, access, slug, edition)?
        }
        CoverTargetKind::Series(id) => {
            return Ok(
                browse::series_cover(conn, access, *id)?.and_then(|cover| match cover {
                    browse::SeriesCover::Custom(digest) => Some(CoverLocation::Custom(digest)),
                    browse::SeriesCover::Fallback(target) => {
                        series_fallback_location(&target, query).map(CoverLocation::Redirect)
                    }
                }),
            );
        }
    };
    Ok(digest.flatten().map(CoverLocation::Custom))
}

async fn get_target_cover(
    state: Arc<ServeState>,
    principal: Principal,
    target: CoverTargetKind,
    query: Vec<(String, String)>,
    headers: HeaderMap,
) -> Response {
    let (subject, action) = match &target {
        CoverTargetKind::Work(_) => ("the work cover", "reading the work cover"),
        CoverTargetKind::Edition(_, _) => ("the edition cover", "reading the edition cover"),
        CoverTargetKind::Series(_) => ("the series cover", "reading the series cover"),
    };
    let what = target.label();
    let mut permit = cover::CoverPermit::Queue(crate::limit::Priority::Background);
    for _ in 0..2 {
        let reading = Arc::clone(&state);
        let access = principal.access.clone();
        let lookup_target = target.clone();
        let lookup_query = query.clone();
        let resolved = tokio::task::spawn_blocking(move || {
            resolve_cover_location(
                &reading.library.read(),
                &access,
                &lookup_target,
                &lookup_query,
            )
        })
        .await;

        match resolved {
            Ok(Ok(Some(CoverLocation::Custom(sha256)))) => {
                match serve_custom_cover(&state, sha256, &what, &query, &headers, permit).await {
                    Ok(response) => return response,
                    Err(held) => permit = cover::CoverPermit::Held(held),
                }
            }
            Ok(Ok(Some(CoverLocation::Redirect(location)))) => {
                return (
                    StatusCode::TEMPORARY_REDIRECT,
                    [(header::LOCATION, location)],
                )
                    .into_response();
            }
            Ok(Ok(None)) => break,
            Ok(Err(why)) => return failed(subject, &why),
            Err(why) => return crate::routes::panicked(action, &why),
        }
    }
    match target {
        CoverTargetKind::Series(id) => {
            crate::routes::not_found(format!("series {id} has no cover"))
        }
        _ => crate::routes::not_found(format!("{what} has no cover")),
    }
}

pub(crate) async fn get_work_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    AxPath(slug): AxPath<String>,
    Query(query): Query<Vec<(String, String)>>,
    headers: HeaderMap,
) -> Response {
    get_target_cover(
        state,
        principal,
        CoverTargetKind::Work(slug),
        query,
        headers,
    )
    .await
}

pub(crate) async fn get_edition_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    AxPath((slug, edition)): AxPath<(String, String)>,
    Query(query): Query<Vec<(String, String)>>,
    headers: HeaderMap,
) -> Response {
    get_target_cover(
        state,
        principal,
        CoverTargetKind::Edition(slug, edition),
        query,
        headers,
    )
    .await
}

pub(crate) async fn put_series_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    AxPath(id): AxPath<i64>,
    request: Request,
) -> Response {
    put_target_cover(state, principal, CoverTargetKind::Series(id), request).await
}

pub(crate) async fn delete_series_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    delete_target_cover(state, principal, extensions, CoverTargetKind::Series(id)).await
}

pub(crate) async fn put_work_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    AxPath(slug): AxPath<String>,
    request: Request,
) -> Response {
    put_target_cover(state, principal, CoverTargetKind::Work(slug), request).await
}

pub(crate) async fn delete_work_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(slug): AxPath<String>,
) -> Response {
    delete_target_cover(state, principal, extensions, CoverTargetKind::Work(slug)).await
}

pub(crate) async fn put_edition_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    AxPath((slug, edition)): AxPath<(String, String)>,
    request: Request,
) -> Response {
    put_target_cover(
        state,
        principal,
        CoverTargetKind::Edition(slug, edition),
        request,
    )
    .await
}

pub(crate) async fn delete_edition_cover(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath((slug, edition)): AxPath<(String, String)>,
) -> Response {
    delete_target_cover(
        state,
        principal,
        extensions,
        CoverTargetKind::Edition(slug, edition),
    )
    .await
}

#[cfg(test)]
mod tests;
