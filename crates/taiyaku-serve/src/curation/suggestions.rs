//! The align suggestions on the wire (align suggestions spec
//! `docs/superpowers/specs/2026-12-20-content-matching-align-suggestions-design.md`,
//! §8): the list in each state, one suggestion with its pages and its preview,
//! and the decisions on it. Each handler parses, calls
//! [`taiyaku_library::suggestions`] and serialises, and answers the statuses
//! the parent module's doc gives.

use std::collections::HashMap;
use std::sync::Arc;

use axum::{
    Json,
    extract::{Extension, Path as AxPath, Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use rusqlite::Connection;
use taiyaku_library::derive::Refusal;
use taiyaku_library::preview::Placement;
use taiyaku_library::proposals::Offer;
use taiyaku_library::suggestions::{
    self, Blocked, Explained, Listing, Moved, Named, Side, Stranded, VolumeSuggestion,
};
use taiyaku_library::{Working, lease};

use super::{NoAnswer, made, matched, panicked};
use crate::{ServeState, auth::Principal, proposal_apply};

/// The `?state=` the align list's pills carry; absent is Open.
#[derive(serde::Deserialize)]
pub(crate) struct ListQuery {
    pub(super) state: Option<String>,
}

/// `GET /api/library/align-suggestions` — the stored volume pairs the state
/// asked lists, and how many.
pub(crate) async fn list(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    Query(query): Query<ListQuery>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let asked = query.state.as_deref();
    let Some(listing) = asked.map_or(Some(Listing::Open), Listing::parse) else {
        return NoAnswer::Unusable("state is one of open, accepted or dismissed".to_owned())
            .into_response();
    };

    // On the pool, as a listing can run every scanned file's name through the
    // rules, and the shared connection would keep every other request waiting.
    // What an accept cannot apply is read from the same snapshot, and only of
    // Open: a decided pair has no accept to offer.
    let built = tokio::task::spawn_blocking(move || {
        let conn = state.library.read();
        let _snapshot = taiyaku_library::one_snapshot(&conn)
            .map_err(|e| NoAnswer::Failed(format!("listing align suggestions: {e}")))?;
        let listed = suggestions::volumes(&conn, listing).map_err(NoAnswer::Failed)?;
        let refused = match listing {
            Listing::Open => suggestions::cannot_apply(&conn, &listed).map_err(NoAnswer::Failed)?,
            Listing::Accepted | Listing::Dismissed => HashMap::new(),
        };
        Ok::<_, NoAnswer>((listed, refused))
    })
    .await;

    match built {
        Ok(Ok((listed, refused))) => Json(serde_json::json!({
            "suggestions": listed
                .iter()
                .map(|suggestion| {
                    let mut row = row_json(suggestion);
                    if let Some(mark) = refused.get(&suggestion.id) {
                        row["cannot_apply"] = refusal_code(mark.why).into();
                        row["blocked_in"] = mark.directory.clone().into();
                    }
                    row
                })
                .collect::<Vec<_>>(),
            "counts": { "volume": listed.len() },
        }))
        .into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("listing align suggestions", &why),
    }
}

/// The word the web reads an accept's refusal by, and words itself.
fn refusal_code(why: Refusal) -> &'static str {
    match why {
        Refusal::HeldByRule => "held-by-rule",
        Refusal::HeldByHand => "held-by-hand",
        Refusal::KeyTaken => "key-taken",
        Refusal::Split => "split",
        Refusal::PartOfACopy => "part-of-a-copy",
    }
}

/// `GET /api/library/matches/{id}/suggestion` — the expanded row: the pair as
/// its listing holds it, the pages that show what it matched, and, while it is
/// open, what accepting it would change.
///
/// 404 for a pair on no list, and 409 for an open one while another derive
/// runs, as its preview derives too.
pub(crate) async fn detail(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }

    let built = tokio::task::spawn_blocking(move || {
        let working = state.library.working().map_err(NoAnswer::Failed)?;
        let Some(shown) = suggestions::detail(&working, id).map_err(NoAnswer::Failed)? else {
            matched(&working, id)?;
            return Err(NoAnswer::Absent(format!("match {id} is on no align list")));
        };
        let preview = match shown.listing {
            Listing::Open => Some(previewed(&state, &working, id)?),
            Listing::Accepted | Listing::Dismissed => None,
        };
        Ok(serde_json::json!({
            "suggestion": row_json(&shown.suggestion),
            "pages": shown.pages,
            "preview": preview.as_ref().map(explained_json),
        }))
    })
    .await;

    match built {
        Ok(Ok(body)) => Json(body).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("reading an align suggestion", &why),
    }
}

/// What accepting pair `id` would change. A preview derives on a copy of the
/// whole store in memory, so the lease is not for the store's sake: it lets one
/// copy stand at a time, and none beside a derive of the store.
fn previewed(state: &ServeState, working: &Working<'_>, id: i64) -> Result<Explained, NoAnswer> {
    let Some(lease) = state
        .library
        .derive_lease(lease::Wait::No)
        .map_err(NoAnswer::Failed)?
    else {
        return Err(NoAnswer::Busy(crate::library_job::waits_for_the_job(
            "preview again",
        )));
    };
    lease.holding(|| {
        suggestions::explain(working, id).map_err(|why| failed_unless_missing(working, id, why))
    })
}

/// `POST /api/library/matches/{id}/accept` — the pair's files are one volume:
/// record it and queue the library update that joins them. 200
/// `{"sequence": n}`.
pub(crate) async fn accept(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let by = Some(principal.user_id);
    queued(state, id, "accepting an align suggestion", move |conn| {
        suggestions::accept_queued(conn, id, by)
    })
    .await
}

/// `DELETE /api/library/matches/{id}/accept` — Undo accept: clear it and queue
/// the library update that puts the files back. 200 `{"sequence": n}`.
pub(crate) async fn unaccept(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    queued(state, id, "un-accepting an align suggestion", move |conn| {
        suggestions::unaccept_queued(conn, id)
    })
    .await
}

/// `POST /api/library/matches/{id}/dismiss` — take the pair off the open list.
/// 204: the library is as it was, so no update is queued.
pub(crate) async fn dismiss(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let by = Some(principal.user_id);
    recorded(state, id, "dismissing an align suggestion", move |conn| {
        suggestions::dismiss(conn, id, by)
    })
    .await
}

/// `DELETE /api/library/matches/{id}/dismiss` — Reopen: take the dismissal
/// back. 204, as [`dismiss`] answers.
pub(crate) async fn reopen(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    recorded(state, id, "reopening an align suggestion", move |conn| {
        suggestions::reopen(conn, id)
    })
    .await
}

/// A decision on pair `id` that `decide` records with the library update it
/// asks for, whose sequence this answers once the worker is told of it, as
/// [`super::accept`] answers a proposal's. `what` names it where it panics.
async fn queued(
    state: Arc<ServeState>,
    id: i64,
    what: &'static str,
    decide: impl FnOnce(&Connection) -> Result<Offer<i64>, String> + Send + 'static,
) -> Response {
    let written = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        let decided = decide(&conn).map_err(|why| failed_unless_missing(&conn, id, why))?;
        let sequence = made(decided)?;
        state.jobs_ended.proposals.requested(sequence);
        drop(conn);
        // A committed decision still needs applying if its HTTP client went away.
        proposal_apply::kick(&state);
        Ok::<_, NoAnswer>(sequence)
    })
    .await;

    match written {
        Ok(Ok(sequence)) => Json(serde_json::json!({ "sequence": sequence })).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked(what, &why),
    }
}

/// A decision on pair `id` that `decide` records and nothing has to apply.
async fn recorded(
    state: Arc<ServeState>,
    id: i64,
    what: &'static str,
    decide: impl FnOnce(&Connection) -> Result<Offer<()>, String> + Send + 'static,
) -> Response {
    let written = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        made(decide(&conn).map_err(|why| failed_unless_missing(&conn, id, why))?)
    })
    .await;

    match written {
        Ok(Ok(())) => StatusCode::NO_CONTENT.into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked(what, &why),
    }
}

/// A library `Err` about pair `id` as the status it is owed: **404** where no
/// pair is `id`, by a read of its own, since the library answers a missing
/// pair and a failed store in one type; **500** for anything else. Asked after
/// the call rather than before it, as the match pass can delete an undecided
/// pair between the two.
fn failed_unless_missing(conn: &Connection, id: i64, why: String) -> NoAnswer {
    match matched(conn, id) {
        Err(missing @ NoAnswer::Absent(_)) => missing,
        Ok(()) | Err(_) => NoAnswer::Failed(why),
    }
}

/// One suggestion, as the list and the detail send it.
fn row_json(s: &VolumeSuggestion) -> serde_json::Value {
    serde_json::json!({
        "id": s.id,
        "v": s.v,
        "long_paired": s.long_paired,
        "a": side_json(&s.a),
        "b": side_json(&s.b),
        "decided_at": s.decided_at,
        "in_effect": s.in_effect,
    })
}

/// One file of a pair.
fn side_json(s: &Side) -> serde_json::Value {
    serde_json::json!({
        "sha256": s.sha256,
        "slug": s.slug,
        "series": s.series,
        "volume": s.volume,
        "volume_end": s.volume_end,
        "key": s.key,
        "kind": s.kind,
        "path": s.path,
        "pages": s.pages,
        "slots": s.slots,
    })
}

/// What an accept would move, or why it would move nothing, and what is in
/// its way where derive refused it.
fn explained_json(explained: &Explained) -> serde_json::Value {
    let p = &explained.preview;
    let mut preview = serde_json::json!({
        "moves": p.moves.iter().map(move_json).collect::<Vec<_>>(),
        "reason": p.reason,
    });
    if !p.stranded.is_empty() {
        let volume = |s: &Stranded| serde_json::json!({ "series": s.series, "volume": s.volume, "volume_end": s.volume_end });
        preview["stranded"] = p.stranded.iter().map(volume).collect();
    }
    if p.moves_again {
        preview["moves_again"] = true.into();
    }
    if let Some(blocked) = &explained.blocked {
        preview["blocked_by"] = blocked_json(blocked);
    }
    preview
}

/// A refusal's blocker, by the word [`refusal_code`] gives its kind.
fn blocked_json(blocked: &Blocked) -> serde_json::Value {
    match blocked {
        Blocked::KeyTaken {
            key,
            holder,
            moving,
            ways,
        } => serde_json::json!({
            "kind": refusal_code(Refusal::KeyTaken),
            "key": key,
            "holder": named_json(holder),
            "moving": named_json(moving),
            "pattern": ways.pattern,
            "suggested_key": ways.suggested_key,
            "ends_split": ways.ends_split,
            "set_series": ways.set_series.as_ref().ok(),
            "no_series": ways.set_series.as_ref().err().map(|why| why.as_str()),
        }),
        Blocked::HeldByRule { file, rule } => serde_json::json!({
            "kind": refusal_code(Refusal::HeldByRule),
            "file": named_json(file),
            "rule": rule.as_ref().map(|rule| serde_json::json!({
                "id": rule.id,
                "kind": rule.kind,
                "pattern": rule.pattern,
                "set_series": rule.set_series,
            })),
        }),
        Blocked::HeldByHand { file, hand } => serde_json::json!({
            "kind": refusal_code(Refusal::HeldByHand),
            "file": named_json(file),
            "hand": {
                "title": hand.title,
                "volume": hand.volume,
                "series": hand.series,
            },
        }),
        Blocked::Split { files, pair } => serde_json::json!({
            "kind": refusal_code(Refusal::Split),
            "files": files.iter().map(named_json).collect::<Vec<_>>(),
            "pair": pair,
        }),
        Blocked::PartOfACopy { part, copy } => serde_json::json!({
            "kind": refusal_code(Refusal::PartOfACopy),
            "part": named_json(part),
            "copy": copy.iter().map(named_json).collect::<Vec<_>>(),
        }),
    }
}

/// A file a refusal names, and its volume.
fn named_json(n: &Named) -> serde_json::Value {
    serde_json::json!({
        "sha256": n.sha256,
        "slug": n.slug,
        "series": n.series,
        "volume": n.volume,
        "volume_end": n.volume_end,
        "key": n.key,
        "path": n.path,
        "root_id": n.root_id,
    })
}

fn move_json(m: &Moved) -> serde_json::Value {
    let mut after = placement_json(&m.after);
    after["volume"] = m.volume.into();
    after["volume_end"] = m.volume_end.into();
    serde_json::json!({
        "path": m.path,
        "before": placement_json(&m.before),
        "after": after,
    })
}

fn placement_json(p: &Placement) -> serde_json::Value {
    serde_json::json!({ "series": p.series, "work": p.work, "edition": p.edition })
}
