//! The `/api/library/*` handlers. Spec C1 §5.
//!
//! Thin by design: parse, call [`taiyaku_library::browse`], serialise. Every
//! decision about *what* a browse screen may see lives in that module, in SQL,
//! so there is one place the root filter is applied and one place to read in
//! order to know whether it is.
//!
//! Kept out of `routes.rs`, which holds the reader's own routes — the two share
//! no state and have no reason to be read together.
//!
//! # Every handler takes the principal's access and passes it straight down
//!
//! `Principal.access` is the caller's grant: every library, or only some
//! directories, where only none sees nothing. Nothing here interprets it; it goes
//! to `browse`, which applies it in SQL.
//!
//! # Every handler reads the library on the blocking pool
//!
//! Every browse request reads `state.library`, whatever the grant, because
//! `browse` applies a grant in SQL. Each handler asks through `on_the_library`,
//! which reads on a connection from [`taiyaku_library::Library::read`]. Taking
//! one can wait, for another read to hand one back once the pool is at its
//! cap, or on the shared connection's mutex where there is no pool, and a
//! query blocks; so both run on the blocking pool rather than on a tokio
//! worker thread, where they would stall the whole worker.

use crate::{ServeState, auth::Principal};
use axum::{
    Json,
    extract::{Extension, Path as AxPath, Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use std::sync::Arc;
use taiyaku_library::browse::{self, CoverTarget};
use taiyaku_library::{arrangement, chapter_matches, copies, matches};

pub(crate) mod marks;

/// A `browse` failure, which is a 500 rather than anything a caller can fix:
/// a sentence naming `what`, and `why`, the store's own text, in the log
/// alone (O387). rusqlite words a prepare SQLite refuses at a position as the
/// message, the whole statement and the offset, and a listing past the
/// parameter ceiling binds one placeholder per work.
pub(crate) fn failed(what: &str, why: &str) -> Response {
    crate::routes::answered_and_logged(
        StatusCode::INTERNAL_SERVER_ERROR,
        &format!("reading {what} failed"),
        why,
    )
}

/// `read`, answered on the blocking pool over one of the library's read
/// connections ([`taiyaku_library::Library::read`]) — O116.
///
/// **One trip per request.** `series` and `one_series` each ask two questions,
/// and ask both here on one connection, so a connection is waited for once
/// and nothing after the trip takes the library again. The response is built
/// inside it too.
///
/// A panic in `read` is a 500 naming `what`, its message in the log alone.
pub(crate) async fn on_the_library(
    state: Arc<ServeState>,
    what: &'static str,
    read: impl FnOnce(&rusqlite::Connection) -> Response + Send + 'static,
) -> Response {
    tokio::task::spawn_blocking(move || read(&state.library.read()))
        .await
        .unwrap_or_else(|why| crate::routes::panicked(&format!("reading {what}"), &why))
}

/// One work as the browse screens render it.
fn work_json(w: &browse::WorkCard) -> serde_json::Value {
    let work_custom = w.custom_cover_sha256.as_deref();
    let editions: Vec<serde_json::Value> = w
        .editions
        .iter()
        .map(|e| {
            let mut obj = serde_json::json!({
                "key": e.key,
                "label": e.label,
                "members": e.members,
                "pages": e.pages,
                "missing": e.missing,
                "book": e.book,
                "cover": edition_cover_address(&w.slug, work_custom, e),
            });
            if let Some(author) = &e.author {
                obj["author"] = serde_json::json!(author);
            }
            obj
        })
        .collect();
    let mut obj = serde_json::json!({
        "id": w.id,
        "slug": w.slug,
        "title": w.title,
        "volume": w.volume,
        "volume_end": w.volume_end,
        "aligned": w.aligned,
        "pages": w.pages,
        // **O84.** The edition this caller's reader will open, which is not
        // always the hub — see `browse::WorkCard::opens`. `library.ts`'s
        // `unreadable` asks about this edition rather than about all of them.
        "opens": w.opens,
        "unread": w.unread,
        "finished": w.finished,
        "editions": editions,
    });
    if let Some(author) = &w.author {
        obj["author"] = serde_json::json!(author);
    }
    if let Some(cleared) = &w.cleared {
        obj["cleared"] = serde_json::json!(cleared);
    }
    if let Some(place) = &w.place {
        obj["place"] = serde_json::json!({"page": place.page, "percent": place.percent});
    }
    if let Some(issue) = &w.issue {
        obj["issue"] = serde_json::json!({
            "number": issue.number,
            "title": issue.title,
            "track": issue.track,
            "tag": issue.tag,
        });
    }
    if let Some(track) = w.issue_track {
        obj["issue_track"] = serde_json::json!(track);
    }
    obj
}

fn custom_cover_version_param(sha256: &str) -> String {
    uri_component(&crate::cover::custom_cover_version(sha256))
}

pub(crate) fn series_custom_cover_address(id: i64, sha256: &str) -> String {
    format!(
        "/api/library/series/{id}/cover?v={}",
        custom_cover_version_param(sha256),
    )
}

pub(crate) fn work_custom_cover_address(slug: &str, sha256: &str) -> String {
    format!(
        "/api/library/works/{}/cover?v={}",
        uri_component(slug),
        custom_cover_version_param(sha256),
    )
}

pub(crate) fn edition_custom_cover_address(slug: &str, edition: &str, sha256: &str) -> String {
    format!(
        "/api/library/works/{}/{}/cover?v={}",
        uri_component(slug),
        uri_component(edition),
        custom_cover_version_param(sha256),
    )
}

fn resolve_edition_cover_address(
    slug: &str,
    edition: &str,
    edition_custom: Option<&str>,
    work_custom: Option<&str>,
    page_zero_sha256: Option<&str>,
    page_zero_path: Option<&str>,
) -> Option<String> {
    if let Some(sha256) = edition_custom {
        return Some(edition_custom_cover_address(slug, edition, sha256));
    }
    if let Some(sha256) = work_custom {
        return Some(work_custom_cover_address(slug, sha256));
    }
    page_zero_sha256.map(|sha256| {
        let tag = page_zero_path.and_then(crate::cover::render_tag);
        cover_address(slug, edition, sha256, tag.as_deref())
    })
}

pub(crate) fn edition_cover_address(
    work_slug: &str,
    work_custom: Option<&str>,
    edition: &browse::EditionCard,
) -> Option<String> {
    resolve_edition_cover_address(
        work_slug,
        &edition.key,
        edition.custom_cover_sha256.as_deref(),
        work_custom,
        edition.page_zero_sha256.as_deref(),
        edition.page_zero_path.as_deref(),
    )
}

pub(crate) fn cover_target_address(target: &CoverTarget) -> Option<String> {
    resolve_edition_cover_address(
        &target.slug,
        &target.edition,
        target.edition_custom_cover_sha256.as_deref(),
        target.work_custom_cover_sha256.as_deref(),
        target.page_zero_sha256.as_deref(),
        target.page_zero_path.as_deref(),
    )
}

pub(crate) fn work_fallback_cover_address(w: &browse::WorkCard) -> Option<String> {
    w.editions
        .iter()
        .find(|e| e.key == w.opens)
        .and_then(|e| edition_cover_address(&w.slug, None, e))
        .or_else(|| {
            w.editions
                .iter()
                .find_map(|e| edition_cover_address(&w.slug, None, e))
        })
}

/// `/api/works/{work}/{edition}/pages/0/thumb?v=…`, each segment and the
/// version encoded by [`uri_component`].
///
/// `v` is the cover version of page 0, offset 0 of the member `sha256` names,
/// tagged with `tag`, that member's `cover::render_tag`, which the thumbnail
/// route answers `COVER_CACHE_CONTROL` for while it serves that member's page.
/// Encoded although a scan's hash is hex: an imported sidecar's `sha256` is its
/// own text, and a `&` or `+` left as it is would cut `v` short or change it.
fn cover_address(work: &str, edition: &str, sha256: &str, tag: Option<&str>) -> String {
    format!(
        "/api/works/{}/{}/pages/0/thumb?v={}",
        uri_component(work),
        uri_component(edition),
        uri_component(&crate::cover::cover_version(sha256, 0, tag)),
    )
}

/// `text` as JavaScript's `encodeURIComponent` writes it: every byte of its
/// UTF-8 as `%XX` but ASCII letters, digits and `-_.!~*'()`.
///
/// `encodeURIComponent`'s set because the web client builds a work's page
/// addresses with it, so the server's and the client's addresses for one
/// work spell its segments alike. `opds::percent_encode` escapes `!*'()` too.
pub(crate) fn uri_component(text: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(text.len());
    for byte in text.bytes() {
        if byte.is_ascii_alphanumeric() || b"-_.!~*'()".contains(&byte) {
            out.push(char::from(byte));
        } else {
            out.push('%');
            out.push(char::from(HEX[usize::from(byte >> 4)]));
            out.push(char::from(HEX[usize::from(byte & 0x0f)]));
        }
    }
    out
}

/// One series tile.
fn series_json(s: &browse::SeriesCard) -> serde_json::Value {
    let mut obj = serde_json::json!({
        "id": s.id,
        "title": s.title,
        "works": s.works,
        "editions": s.editions,
        "aligned": s.aligned,
        "added": s.added,
        "unread": s.unread,
        "finished": s.finished,
        // `null` draws the missing-cover box, with no request: no edition of
        // the series is visible, or the one its cover is drawn from has no page.
        "cover": s
            .custom_cover_sha256
            .as_deref()
            .map(|sha256| series_custom_cover_address(s.id, sha256))
            .or_else(|| s.cover.as_ref().and_then(cover_target_address)),
    });
    if let Some(author) = &s.author {
        obj["author"] = serde_json::json!(author);
    }
    obj
}

/// The answer to a list asked for both `?library=` and `?group=`.
const NARROWED_TWICE: &str = "a list is narrowed by `library` or by `group`, not both";

/// What a list's `?library=` and `?group=` narrow it to: one library, one
/// of the caller's own groups, or, with neither, all it sees. Both is the 400.
///
/// **A group's owner is the caller**: ids are each account's own, so
/// `?group=G` is the caller's group G, and an id the caller has no group
/// under narrows to nothing ([`browse::group_scope`]), whether or not another
/// account has a group of that id.
#[expect(
    clippy::result_large_err,
    reason = "the `Err` is the 400 itself, a handler's refusal path, called once per request"
)]
pub(crate) fn scope_of(
    principal: &Principal,
    library: Option<i64>,
    group: Option<i64>,
) -> Result<browse::Scope, Response> {
    match (library, group) {
        (Some(_), Some(_)) => Err((StatusCode::BAD_REQUEST, NARROWED_TWICE).into_response()),
        (None, Some(id)) => Ok(browse::Scope::Group {
            owner: principal.user_id,
            id,
        }),
        (library, None) => Ok(library.into()),
    }
}

/// The optional `?library=` or `?group=` the home lists and marks carry.
#[derive(serde::Deserialize)]
pub(crate) struct HomeQuery {
    library: Option<i64>,
    group: Option<i64>,
}

/// `GET /api/library/home` — continue reading, recently added, recently read.
pub(crate) async fn home(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    Query(query): Query<HomeQuery>,
) -> Response {
    let scope = match scope_of(&principal, query.library, query.group) {
        Ok(scope) => scope,
        Err(refused) => return refused,
    };
    on_the_library(state, "the home lists", move |conn| {
        match home_body(conn, &principal, scope) {
            Ok(home) => Json(home).into_response(),
            Err(why) => failed("the home lists", &why),
        }
    })
    .await
}

pub(crate) fn home_body(
    conn: &rusqlite::Connection,
    principal: &Principal,
    scope: browse::Scope,
) -> Result<serde_json::Value, String> {
    let home = browse::home(conn, &principal.access, principal.user_id, scope)?;
    // On these cards alone: `work_json` is every listing's card.
    let continuing = home.continuing.iter().map(|card| {
        let mut body = work_json(card);
        let continued = home.continued.get(&card.id);
        body["series_id"] = serde_json::json!(continued.and_then(|c| c.series_id));
        body["continued_at"] = serde_json::json!(
            continued
                .filter(|c| !c.at.is_empty())
                .map(|c| format!("{}Z", c.at.replacen(' ', "T", 1)))
        );
        if let Some(time) = home.continuing_times.get(&card.id) {
            body["lastReadAt"] = serde_json::json!(time);
        }
        body
    });
    Ok(serde_json::json!({
        "continuing": continuing.collect::<Vec<_>>(),
        "added": home.added.iter().map(work_json).collect::<Vec<_>>(),
        "read": home.read.iter().map(work_json).collect::<Vec<_>>(),
    }))
}

/// The grid's `?library=` or `?group=`, and `?root=`, which is named here
/// only to be refused.
#[derive(serde::Deserialize)]
pub(crate) struct GridQuery {
    library: Option<i64>,
    group: Option<i64>,
    root: Option<String>,
}

/// `GET /api/library/series` — the grid.
///
/// Returns `{ series, unfiled }`, per spec C1 §5.4: a book standing alone, or
/// a hand-imported work, has no series, and a grid that only listed series
/// would never show one.
///
/// **`?root=` is refused, 400, naming `library`**, before the library is
/// read. An address that carries it asks a question this route does not answer.
pub(crate) async fn series(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    Query(query): Query<GridQuery>,
) -> Response {
    if query.root.is_some() {
        return (
            StatusCode::BAD_REQUEST,
            "the grid is narrowed by `library`, a library's id; `root` is no longer a parameter",
        )
            .into_response();
    }
    let scope = match scope_of(&principal, query.library, query.group) {
        Ok(scope) => scope,
        Err(refused) => return refused,
    };
    on_the_library(state, "the series listing", move |conn| {
        match grid_body(conn, &principal, scope) {
            Ok(grid) => Json(grid).into_response(),
            Err((what, why)) => failed(what, &why),
        }
    })
    .await
}

pub(crate) fn grid_body(
    conn: &rusqlite::Connection,
    principal: &Principal,
    scope: browse::Scope,
) -> Result<serde_json::Value, (&'static str, String)> {
    let _snapshot = taiyaku_library::one_snapshot(conn)
        .map_err(|why| ("the series listing", why.to_string()))?;
    let series = browse::series(conn, &principal.access, principal.user_id, scope)
        .map_err(|why| ("the series listing", why))?;
    // Imported works sit under no directory and a narrowed grid excludes them.
    let unfiled = browse::unfiled(conn, &principal.access, principal.user_id, scope)
        .map_err(|why| ("the unfiled works", why))?;
    Ok(serde_json::json!({
        "series": series.iter().map(series_json).collect::<Vec<_>>(),
        "unfiled": unfiled.iter().map(work_json).collect::<Vec<_>>(),
    }))
}

/// The optional `?library=` or `?group=` a series page carries: the library
/// or group whose page it was opened from (spec §3.6). It narrows the card
/// and the works as it narrows the grid, and one holding none of the series
/// is the 404.
#[derive(serde::Deserialize)]
pub(crate) struct SeriesQuery {
    library: Option<i64>,
    group: Option<i64>,
}

pub(crate) fn one_series_body(
    conn: &rusqlite::Connection,
    principal: &Principal,
    administers: bool,
    id: i64,
    scope: browse::Scope,
) -> Result<Option<serde_json::Value>, (&'static str, String)> {
    let Some((card, works)) =
        browse::one_series(conn, &principal.access, principal.user_id, id, scope)
            .map_err(|why| ("the series", why))?
    else {
        return Ok(None);
    };
    let titles = taiyaku_library::librarydoc::series_titles(conn, card.id)
        .map_err(|why| ("the series titles", why))?;
    let mut series = series_json(&card);
    if administers {
        series["custom_cover"] = serde_json::json!(card.custom_cover_sha256.is_some());
    }
    series["titles"] = serde_json::json!(
        titles
            .iter()
            .map(|t| serde_json::json!({
                "title": t.title,
                "kind": t.kind,
                "primary": t.primary,
            }))
            .collect::<Vec<_>>()
    );
    Ok(Some(serde_json::json!({
        "series": series,
        "works": works.iter().map(work_json).collect::<Vec<_>>(),
    })))
}

/// `GET /api/library/series/{id}` — one series and its works.
///
/// **`series.titles` is on this response and on no other — O83.** Every title
/// the series holds, each `{title, kind, primary}`: the list
/// `PATCH /api/library/series/{id}` takes and replaces whole
/// (`librarydoc::set_series_titles`). `series.title` is one string, the
/// primary title, so a caller holding only that could send back a list of one
/// and delete the rest. A `false` `primary` is sent, where a document's own
/// `SeriesTitle` leaves it out, so the list goes back with nothing to fill
/// in. The grid and search answer the tile alone.
///
/// **Read only once `browse` has answered that this caller can see the
/// series**, so the 404 below still covers one the grant hides.
/// `series_title` has no per-root column to filter on, the same as
/// `series.title` itself.
pub(crate) async fn one_series(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
    Query(query): Query<SeriesQuery>,
) -> Response {
    let administers = crate::session::administers(&extensions);
    let scope = match scope_of(&principal, query.library, query.group) {
        Ok(scope) => scope,
        Err(refused) => return refused,
    };
    on_the_library(state, "the series", move |conn| {
        match one_series_body(conn, &principal, administers, id, scope) {
            Ok(Some(body)) => Json(body).into_response(),
            // **404 rather than 403 for a series the grant hides.** Telling an
            // unauthorised caller which ids are real is the enumeration this
            // project refuses elsewhere; `browse` answers `None` for both cases
            // and this route cannot tell them apart either.
            Ok(None) => (StatusCode::NOT_FOUND, format!("no series {id}")).into_response(),
            Err((what, why)) => failed(what, &why),
        }
    })
    .await
}

/// `GET /api/library/works/{slug}` — one work.
///
/// An administrator in a browser ([`crate::session::administers`]) is also
/// sent `custom_cover` flags and `"curation": true`, signaling that the admin
/// curation screen (`/api/library/works/{slug}/curation`) is available; any
/// other caller receives none of those keys, and heavy match and copy
/// payloads stay off this route for every caller.
pub(crate) async fn work(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(slug): AxPath<String>,
) -> Response {
    let administers = crate::session::administers(&extensions);
    on_the_library(state, "the work", move |conn| {
        match browse::work(conn, &principal.access, principal.user_id, &slug) {
            Ok(Some(detail)) => {
                let mut body = work_json(&detail.card);
                body["alignments"] = serde_json::json!(
                    detail
                        .alignments
                        .iter()
                        .map(|a| serde_json::json!({
                            "from": a.from,
                            "to": a.to,
                            "verdict": a.verdict,
                            "slots": a.slots,
                            "paired": a.paired,
                        }))
                        .collect::<Vec<_>>()
                );
                body["series"] = serde_json::json!(detail.series.as_ref().map(|s| {
                    serde_json::json!({
                        "id": s.id,
                        "title": s.title,
                    })
                }));
                if administers {
                    with_custom_covers(&mut body, &detail.card);
                    body["curation"] = serde_json::json!(true);
                }
                Json(body).into_response()
            }
            Ok(None) => (StatusCode::NOT_FOUND, format!("no work `{slug}`")).into_response(),
            Err(why) => failed("the work", &why),
        }
    })
    .await
}

/// `GET /api/library/works/{slug}/curation` — admin-only browser curation
/// payload for one work: editions with volume copies or per-chapter lines and
/// grouped spares, volume and chapter kept-apart marks, and single-volume
/// hand-placement targets.
pub(crate) async fn work_curation(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(slug): AxPath<String>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    on_the_library(
        state,
        "the work's curation",
        move |conn| match work_curation_body(conn, &principal, &slug) {
            Ok(Some(body)) => Json(body).into_response(),
            Ok(None) => (StatusCode::NOT_FOUND, format!("no work `{slug}`")).into_response(),
            Err((what, why)) => failed(what, &why),
        },
    )
    .await
}

pub(crate) fn work_curation_body(
    conn: &rusqlite::Connection,
    principal: &Principal,
    slug: &str,
) -> Result<Option<serde_json::Value>, (&'static str, String)> {
    let _snapshot = taiyaku_library::one_snapshot(conn)
        .map_err(|why| ("the work's curation", why.to_string()))?;
    let Some(detail) = browse::work(conn, &principal.access, principal.user_id, slug)
        .map_err(|why| ("the work", why))?
    else {
        return Ok(None);
    };
    let marks =
        matches::marks(conn, detail.card.id).map_err(|why| ("the work's content matches", why))?;
    let chapter_splits = chapter_matches::kept_apart_for_work(conn, detail.card.id)
        .map_err(|why| ("the work's chapter splits", why))?;
    let curation = copies::curation_of(conn, detail.card.id)
        .map_err(|why| ("the work's copies and chapters", why))?;
    let automatic = copies::automatic_of(conn, detail.card.id)
        .map_err(|why| ("the work's automatic copies", why))?;
    let targets =
        copies::target_volumes(conn, detail.card.id).map_err(|why| ("the target volumes", why))?;
    Ok(Some(work_curation_json(
        &detail,
        &curation,
        &marks,
        &chapter_splits,
        &curation.sets,
        &automatic,
        &targets,
    )))
}

fn with_custom_covers(body: &mut serde_json::Value, card: &browse::WorkCard) {
    body["custom_cover"] = serde_json::json!(card.custom_cover_sha256.is_some());
    if let Some(editions) = body["editions"].as_array_mut() {
        for (edition, source) in editions.iter_mut().zip(&card.editions) {
            edition["custom_cover"] = serde_json::json!(source.custom_cover_sha256.is_some());
        }
    }
}

fn work_curation_json(
    detail: &browse::WorkDetail,
    curation: &copies::WorkCuration,
    marks: &matches::Marks,
    chapter_splits: &[chapter_matches::KeptChapterApart],
    sets: &std::collections::BTreeMap<String, copies::SetCard>,
    automatic: &std::collections::BTreeMap<String, String>,
    targets: &[copies::TargetVolume],
) -> serde_json::Value {
    let editions: Vec<serde_json::Value> = detail
        .card
        .editions
        .iter()
        .map(|e| {
            let ed_curation = curation.editions.get(&e.key);
            let is_chapter_edition = ed_curation.is_some_and(|c| c.is_chapter_edition);
            let mut obj = serde_json::json!({
                "key": e.key,
                "label": e.label,
                "is_chapter_edition": is_chapter_edition,
                "matched": marks.matched.get(&e.key).map(matched_json),
                "set": sets.get(&e.key).map(set_json),
                "automatic": automatic.get(&e.key),
            });
            if let Some(copies) = ed_curation.and_then(|c| c.copies.as_ref()) {
                obj["copies"] =
                    serde_json::json!(copies.iter().map(volume_copy_json).collect::<Vec<_>>());
            }
            if let Some(chapters) = ed_curation.and_then(|c| c.chapters.as_ref()) {
                obj["chapters"] =
                    serde_json::json!(chapters.iter().map(chapter_line_json).collect::<Vec<_>>());
            }
            obj
        })
        .collect();

    let mut kept_apart: Vec<serde_json::Value> = marks
        .kept_apart
        .iter()
        .map(|kept| {
            serde_json::json!({
                "kind": "volume",
                "id": kept.id,
                "split": kept.split,
                "series": kept.series,
                "volume": kept.volume,
                "volume_end": kept.volume_end,
                "slug": kept.slug,
            })
        })
        .collect();
    kept_apart.extend(chapter_splits.iter().map(|kept| {
        serde_json::json!({
            "kind": "chapter",
            "id": kept.id,
            "split": kept.split,
            "chapter_sha256": kept.chapter_sha256,
            "chapter_path": kept.chapter_path,
            "series": kept.series,
            "volume": kept.volume,
            "volume_end": kept.volume_end,
            "slug": kept.slug,
            "is_volume_side": kept.is_volume_side,
        })
    }));

    let target_volumes: Vec<serde_json::Value> = targets
        .iter()
        .map(|target| {
            serde_json::json!({
                "series": target.series,
                "series_label": target.series_label,
                "volume": target.volume,
                "title": target.title,
                "slug": target.slug,
                "same_series": target.same_series,
            })
        })
        .collect();

    serde_json::json!({
        "slug": detail.card.slug,
        "title": detail.card.title,
        "volume": detail.card.volume,
        "volume_end": detail.card.volume_end,
        "chapter_entry": curation.chapter_entry,
        "between_volume": curation.between_volume,
        "between_side": curation.between_side,
        "between_order": curation.between_order,
        "between_extra": curation.between_extra,
        "between_end": curation.between_end,
        "series": detail.series.as_ref().map(|s| {
            serde_json::json!({
                "id": s.id,
                "title": s.title,
            })
        }),
        "editions": editions,
        "kept_apart": kept_apart,
        "target_volumes": target_volumes,
    })
}

/// A content-match pair as every row of the curation view names one: Split
/// names its id, and the panel draws its V and whether an admin accepted it.
fn matched_json(pair: &matches::Matched) -> serde_json::Value {
    serde_json::json!({"id": pair.id, "score": pair.v, "accepted": pair.accepted})
}

fn set_json(set: &copies::SetCard) -> serde_json::Value {
    serde_json::json!({
        "key": set.key,
        "sha256": set.sha256,
        "picked": set.picked,
        "chapter": set.chapter,
        "path": set.path,
        "pages": set.pages,
        "height": set.height,
        "how": set.how.as_str(),
        "pair": set.pair.as_ref().map(matched_json),
    })
}

fn placement_json(placement: &copies::ChapterPlacement) -> serde_json::Value {
    match placement {
        copies::ChapterPlacement::Pages { pair_id, c } => serde_json::json!({
            "kind": "pages",
            "pair_id": pair_id,
            "c": c,
        }),
        copies::ChapterPlacement::CopyAnchor { pair_id, c } => serde_json::json!({
            "kind": "copy_anchor",
            "pair_id": pair_id,
            "c": c,
        }),
        copies::ChapterPlacement::Hand { series, volume, .. } => serde_json::json!({
            "kind": "hand",
            "series": series,
            "volume": volume,
        }),
        copies::ChapterPlacement::Name => serde_json::json!({
            "kind": "name",
        }),
    }
}

fn chapter_spare_json(spare: &copies::ChapterSpareCard) -> serde_json::Value {
    serde_json::json!({
        "sha256": spare.sha256,
        "path": spare.path,
        "pages": spare.pages,
        "height": spare.height,
        "how": spare.how.as_str(),
        "pair": spare.pair.as_ref().map(matched_json),
        "placed": spare.placed.map(|(id, c)| serde_json::json!({"id": id, "c": c})),
        "picked": spare.picked,
        "can_pick": spare.can_pick,
    })
}

fn chapter_line_json(chapter: &copies::ChapterLine) -> serde_json::Value {
    serde_json::json!({
        "sha256": chapter.sha256,
        "path": chapter.path,
        "chapter_label": chapter.chapter_label,
        "pages": chapter.pages,
        "start_page": chapter.start_page,
        "height": chapter.height,
        "picked": chapter.picked,
        "shown_by": chapter.shown_by.map(copies::ShownBy::as_str),
        "placement": chapter.placement.as_ref().map(placement_json),
        "can_split": chapter.can_split,
        "split_pair_id": chapter.split_pair_id,
        "can_undo_hand": chapter.can_undo_hand,
        "hand_sha256": chapter.hand_sha256,
        "spares": chapter.spares.iter().map(chapter_spare_json).collect::<Vec<_>>(),
    })
}

/// One volume copy (or volume-spare chapter) in a volume edition.
fn volume_copy_json(entry: &copies::VolumeCopyCard) -> serde_json::Value {
    let copy = &entry.card;
    let mut json = serde_json::json!({
        "sha256": copy.sha256,
        "path": copy.path,
        "pages": copy.pages,
        "height": copy.height,
        "shown": copy.shown,
        "chapter": copy.chapter,
        "how": copy.how.as_str(),
        "pair": copy.pair.as_ref().map(matched_json),
        "placed": copy.placed.map(|(id, c)| serde_json::json!({"id": id, "c": c})),
        "picked": copy.picked,
        "can_pick": entry.can_pick,
        "chapter_label": entry.chapter_label,
        "placement": entry.placement.as_ref().map(placement_json),
        "can_split": entry.can_split,
        "split_pair_id": entry.split_pair_id,
        "can_undo_hand": entry.can_undo_hand,
        "hand_sha256": entry.hand_sha256,
    });
    if copy.shown {
        json["shown_by"] = serde_json::json!(copy.shown_by.map(copies::ShownBy::as_str));
    }
    json
}

/// The `?q=` a search carries, and its optional `?library=` or `?group=`.
#[derive(serde::Deserialize)]
pub(crate) struct SearchQuery {
    #[serde(default)]
    q: String,
    library: Option<i64>,
    group: Option<i64>,
}

fn search_hit_ref_json(hit: &browse::SearchHitRef) -> serde_json::Value {
    match hit {
        browse::SearchHitRef::Series(id) => serde_json::json!({
            "kind": "series",
            "id": id,
        }),
        browse::SearchHitRef::Unfiled(slug) => serde_json::json!({
            "kind": "unfiled",
            "slug": slug,
        }),
    }
}

/// `GET /api/library/search?q=` — `?library=` or `?group=` narrows matches
/// as it narrows the grid. `searchVersion: 2` tells clients the answer
/// includes all visible title and author matches, so cached hits cannot
/// override the server's scope.
///
/// **The query is echoed back**, because spec C1 §8 wants the empty state to
/// name what was searched: a reader looking at zero results cannot tell "no
/// matches" from "the box didn't hold what I thought it did" without the
/// server saying back what it understood the query to be.
pub(crate) async fn search(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    Query(query): Query<SearchQuery>,
) -> Response {
    let scope = match scope_of(&principal, query.library, query.group) {
        Ok(scope) => scope,
        Err(refused) => return refused,
    };
    on_the_library(state, "the search", move |conn| {
        match browse::search(conn, &principal.access, principal.user_id, &query.q, scope) {
            Ok(hits) => Json(serde_json::json!({
                "query": query.q,
                "searchVersion": 2,
                "series": hits.series.iter().map(series_json).collect::<Vec<_>>(),
                "unfiled": hits.unfiled.iter().map(work_json).collect::<Vec<_>>(),
                "order": hits.order.iter().map(search_hit_ref_json).collect::<Vec<_>>(),
            }))
            .into_response(),
            Err(why) => failed("the search", &why),
        }
    })
    .await
}

/// `GET /api/library/status` — spec C1 §5.5: the libraries the caller may
/// see, each with its id, its name and whether it has been scanned, in the
/// account's order; the `arrangement` that order follows, written as
/// `/api/me/library-arrangement` writes its `items`; and whether the caller
/// sees only libraries granted to it (`restricted`).
///
/// Read-only. Two of spec C1 §8's first-run states are indistinguishable to
/// every other route, and a first-run state nobody can render is one that
/// ships broken to the only people who will ever see it.
pub(crate) async fn status(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
) -> Response {
    on_the_library(state, "the library status", move |conn| {
        match status_body(conn, &principal) {
            Ok(status) => Json(status).into_response(),
            Err(why) => failed("the library status", &why),
        }
    })
    .await
}

pub(crate) fn status_body(
    conn: &rusqlite::Connection,
    principal: &Principal,
) -> Result<serde_json::Value, String> {
    let status = arrangement::arranged_status(conn, &principal.access, principal.user_id)?;
    Ok(serde_json::json!({
        "libraries": status.libraries.iter().map(|l| serde_json::json!({
            "id": l.id,
            "name": l.name,
            "scanned": l.scanned,
        })).collect::<Vec<_>>(),
        "arrangement": crate::library_arrangement::items_json(&status.arrangement.items),
        "restricted": status.restricted,
    }))
}

#[cfg(test)]
mod tests;
