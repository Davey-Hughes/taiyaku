//! Spec C4 §6's rule-editor routes, the `/api/library/rules*` handlers (task 8
//! of the branch plan): the admin-only CRUD, preview and import over
//! [`taiyaku_library::rules`] and [`taiyaku_library::preview`]. Private, for
//! the reason `curation`'s own doc comment gives: every handler here is
//! reached through [`crate::build_router`] and nothing else.
//!
//! Thin by design, like `curation.rs`: parse, call [`taiyaku_library::rules`]
//! or [`taiyaku_library::preview`], serialise. Every decision about what a
//! rule may write, or what a preview means, lives in those modules; this file
//! only carries JSON across the boundary.
//!
//! **Not `library_api` and not `curation`.** `library_api` is C1's read layer
//! and carries the root grant into every query; `curation` answers proposals,
//! which are the system's own suggestions. These routes edit the rule set
//! itself — admin-only, and about the library's organisation rather than
//! about what any one account may see, the same standing C4's opening line
//! ("everything here is admin-gated per A2") gives every route in this spec.
//!
//! # Two boundaries this module keeps a rule id off
//!
//! **`preview_rules`'s `selected` is an index into the rule list the request
//! carries, never a rule id.** [`taiyaku_library::preview::preview_with_rows`]'s
//! own doc comment gives the reason in full: an unsaved rule in C4's editor
//! carries `id: 0`, which collides with `taiyaku_library::rules::is_root_fallback`'s
//! own sentinel for "the root's own default column decided this" the moment
//! two unsaved rules sit in one request. A position in the exact list the
//! caller just sent has no such collision, whatever id any rule in it does or
//! does not carry yet. [`taiyaku_library::preview::Override::first`] and
//! `::wins` are the same boundary, for the same reason, and this module passes
//! both straight through rather than resolving either back to an id.
//!
//! **The preview route's own reads never open a second transaction to check
//! `selected` is in range.** [`preview::preview_with_rows`] would answer that
//! itself — "an error naming the index and `proposed`'s own length if that
//! index is out of range" — but folded into whatever else its one `Result`
//! carries, the same fold `curation.rs`'s own module doc records for
//! `proposals::resolves`. `selected` is checked against `proposed.len()` here,
//! before `spawn_blocking` ever opens a connection, so a client's own
//! out-of-range index is answered 400 from the request alone and a real
//! derivation fault stays a 500.
//!
//! # `RulePatch`'s `Option<Option<T>>` columns, over JSON
//!
//! Six of `RulePatch`'s eleven fields are nullable columns
//! (`root_id`, `note`, and the four `set_*`s), and the type says a patch must
//! be able to leave one alone (outer `None`) or clear it to `NULL`
//! (`Some(None)`) — two different instructions a single-layer `Option` cannot
//! tell apart. JSON has exactly the same three-way shape already: a key can be
//! **absent**, present and **`null`**, or present with a **value** — so
//! [`rule_patch_from_json`] reads `body.get(field)` itself rather than
//! `body.get(field).and_then(Value::as_str)` (which collapses absent and
//! `null` into one `None`, the shape `curation::rule_from_json` deliberately
//! wants for `ProposedRule`'s single-layer optionals and deliberately wrong
//! here): `None` (key absent) → outer `None`, `Some(&Value::Null)` → `Some(None)`,
//! anything else → `Some(Some(value))`. The five non-nullable columns
//! (`ordinal`, `enabled`, `kind`, `pattern`, `match_on`) get the ordinary
//! two-way reading, since the schema itself gives a caller no way to clear
//! them.
//!
//! # The preview route's connection, and what it must never cost
//!
//! [`preview_rules`] takes its connection from [`taiyaku_library::Library::working`],
//! not [`taiyaku_library::Library::conn`], because `ServeState.library` is
//! `Arc<Library>` holding a single `Mutex<Connection>`, and a derivation on
//! that handle stalls every other request behind it for as long as the
//! derivation runs. What a derivation costs on a real library (`docs/notes.md`,
//! "What a rule preview costs on a real library") is also why this doc comment
//! does not call the route safe to call on every keystroke. The build design
//! (`docs/superpowers/specs/2026-09-02-library-configuration-build-design.md`,
//! §2) records the decision that cost forced — the editor previews on demand,
//! not per keystroke, and that decision is the client's; this route only has to
//! answer the request it is actually sent.
//!
//! **`preview_with_rows` is not the whole cost — `preview::overrides` is a
//! second, quadratic term in the same request, in the number of proposed
//! rules.** [`MATCHED_FILES_LIMIT`] bounds `preview_with_rows`'s *output*;
//! [`MAX_PROPOSED_RULES`] is this route's bound on the *input* both derivations
//! share — the term the quadratic cost is actually in.

use std::sync::Arc;
use std::time::Instant;

use axum::{
    Json,
    extract::{Extension, Path as AxPath, Query, State, rejection::QueryRejection},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use rusqlite::OptionalExtension;
use taiyaku_library::{derive, hand, preview, rules, scan, schedule};

use crate::{ServeState, auth::Principal};

/// The matched-files table's own cap for [`preview_rules`] — a number this
/// route chooses for itself; nothing in spec C4 sets one, and
/// [`preview::Rows::truncated`] is what tells a caller the cap was actually
/// reached rather than that the table happened to hold exactly this many
/// rows, the same discipline that field's own doc comment states. Generous
/// against the 2,044-row `scan_entry` table `docs/notes.md` measured, and
/// still bounded: an editor showing every match for a near-universal prefix
/// rule has no use for thousands of identical rows in one response.
const MATCHED_FILES_LIMIT: usize = 500;

/// Both [`preview_rules`]'s and [`save_rules`]'s cap on the `rules` array
/// itself — the term [`preview::overrides`] is quadratic in, per this
/// module's own doc comment on what `preview_rules` costs.
///
/// **200 is chosen, not measured** — nothing in spec C4 sets a ceiling, and
/// the seeded rules come nowhere near it.
/// Extrapolating the measured curve, 200 rules costs on the order of 8 s in a
/// debug build — generous enough to hold any rule set a person plausibly
/// curates by hand, since a library with 200 active rules would already be
/// unmanageable through the editor's own UI long before it threatened this
/// route, while still refusing the pathological case (an automated or malformed
/// caller inflating the array) before it ever reaches [`preview::overrides`]
/// rather than after paying for it.
const MAX_PROPOSED_RULES: usize = 200;

/// Why a config-API route could not answer.
///
/// One type rather than a `Response` built where the failure happened, for
/// the reason `curation::NoAnswer`'s own doc comment gives: every handler
/// here does its SQLite work inside `spawn_blocking`, which flattens a
/// handler's failures into one `Result` however different they were on the
/// way in.
#[derive(Debug)]
enum NoAnswer {
    /// `id` names no rule — 404.
    Missing(i64),
    /// The caller's own text, decided before any store call: a body that
    /// could not be read as a rule, a new rule or a patch; a `selected` index
    /// out of range for the proposed list; or — [`import_rules`]'s one
    /// admitted compromise, stated in full on that function's own doc
    /// comment — anything [`taiyaku_library::rules::import_json`] refused,
    /// since that function has no `evaluable`-shaped split of its own to ask
    /// the "is this document even well-formed" half without a connection.
    Unusable(String),
    /// A store failure, which is a 500 rather than anything a caller can fix.
    /// The store's text goes to the log alone (O387).
    Failed(String),
    /// Another job already holds [`crate::ServeState::library_job`] (any job
    /// [`crate::LibraryJob`] names) — 409. The same spirit as [`start_scan`]'s
    /// own `409` for a second scan of one root: naming why is cheaper than a
    /// caller discovering it by watching the clock.
    Busy(String),
}

impl IntoResponse for NoAnswer {
    fn into_response(self) -> Response {
        match self {
            Self::Missing(id) => {
                (StatusCode::NOT_FOUND, format!("there is no rule {id}")).into_response()
            }
            Self::Unusable(why) => (StatusCode::BAD_REQUEST, why).into_response(),
            Self::Failed(why) => crate::routes::store_failed(&why),
            Self::Busy(why) => (StatusCode::CONFLICT, why).into_response(),
        }
    }
}

/// The one failure `spawn_blocking` itself can hand back: the closure
/// panicked and nothing answered at all. Worded the way `curation::panicked`
/// words its own.
fn panicked(what: &str, why: &tokio::task::JoinError) -> Response {
    crate::routes::panicked(what, why)
}
/// Whether the `root` table holds `id`.
///
/// Two different questions share this one query. [`create_rule`] and
/// [`patch_rule`] ask it before writing a `root_id` naming one, so a stale or
/// since-removed root is this caller's own mistake (400, naming the root)
/// rather than SQLite's own `FOREIGN KEY constraint failed`, surfaced
/// verbatim, the fold this module's own doc comment spends two paragraphs
/// refusing for `selected`. [`delete_root`] asks it about `id` itself, before
/// [`scan::removal_cost`]/[`scan::remove_root`] ever run — neither reports
/// "no such root" on its own, since every statement `apply_removal`
/// (`scan.rs`) issues simply matches nothing for an id no row holds, and
/// `remove_root` would still pay for a full re-derive over an id that named
/// nothing to remove.
fn root_exists(conn: &rusqlite::Connection, id: i64) -> Result<bool, String> {
    conn.query_row("SELECT 1 FROM root WHERE id = ?1", [id], |_| Ok(()))
        .optional()
        .map(|found| found.is_some())
        .map_err(|e| format!("checking whether root {id} exists: {e}"))
}

/// [`root_exists`], asked once per `root_id` a proposed rule list names.
///
/// **[`create_rule`] and [`patch_rule`] refuse a stale or removed root this way
/// for one rule at a time; [`preview_rules`] and [`save_rules`] propose a whole
/// list at once**; without this check a rule scoped to a root deleted since
/// would answer with `rules::replace_all`'s own
/// `FOREIGN KEY constraint failed`, surfaced verbatim, the exact fold
/// [`root_exists`]'s own doc comment spends a paragraph refusing. Shared rather
/// than duplicated into both routes' `spawn_blocking` closures, for the reason
/// [`read_proposed_rules`] is shared: two copies of the same loop are two
/// places to forget the check the next time a third route proposes a rule list.
fn check_proposed_roots(
    conn: &rusqlite::Connection,
    proposed: &[rules::Rule],
) -> Result<(), NoAnswer> {
    for rule in proposed {
        if let Some(root_id) = rule.root_id
            && !root_exists(conn, root_id).map_err(NoAnswer::Failed)?
        {
            return Err(NoAnswer::Unusable(format!("there is no root {root_id}")));
        }
    }
    Ok(())
}

/// The one complaint [`rules::Engine::compile`] would raise for a single rule
/// with this `kind`/`pattern`, or `None` when `kind` never compiles a pattern
/// at all ([`rules::RuleKind::Prefix`] and the builtins) or the pattern
/// compiles clean.
///
/// Built over [`rules::Engine::compile`] itself rather than calling
/// `regex::Regex::new` directly — `regex` is not a dependency of this crate,
/// and going through `compile` keeps the write-time refusal
/// ([`create_rule`], [`patch_rule`]) and the read-time report ([`list_rules`],
/// [`import_rules`]) naming the identical error for the identical mistake,
/// since both ultimately call the same function.
fn regex_complaint(kind: rules::RuleKind, pattern: &str) -> Option<String> {
    let probe = rules::Rule {
        id: 0,
        ordinal: 0,
        enabled: true,
        root_id: None,
        kind,
        pattern: pattern.to_string(),
        match_on: rules::MatchOn::Path,
        set_edition_key: None,
        set_kind: None,
        set_language: None,
        set_series: None,
        note: None,
    };
    let (_engine, complaints) = rules::Engine::compile(std::slice::from_ref(&probe));
    complaints.into_iter().next()
}

/// [`regex_complaint`]'s twin for [`patch_rule`], where a patch can name
/// `kind` without `pattern`, `pattern` without `kind`, or neither — the
/// *resulting* rule after the patch applies is what has to compile, not the
/// patch in isolation, so a `kind: regex` patch against a rule whose existing
/// `pattern` is not a valid regex must be caught exactly as a `pattern` patch
/// against a rule already `kind: regex` would be.
///
/// Reads the current row only when at least one of `kind`/`pattern` is
/// actually being patched — neither changing means whatever is already on
/// disk is unaffected by this write, and [`list_rules`]/[`import_rules`] are
/// where an already-broken row already gets reported.
///
/// `Ok(None)` when `id` names no rule at all: `patch_rule`'s own call to
/// [`rules::update`] is what answers that as 404, so this only has to fall
/// through cleanly rather than invent a second 404 of its own.
fn patched_pattern_complaint(
    conn: &rusqlite::Connection,
    id: i64,
    patch: &rules::RulePatch,
) -> Result<Option<String>, String> {
    if patch.kind.is_none() && patch.pattern.is_none() {
        return Ok(None);
    }
    let existing: Option<(String, String)> = conn
        .query_row("SELECT kind, pattern FROM rule WHERE id = ?1", [id], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()
        .map_err(|e| format!("reading rule {id}: {e}"))?;
    let Some((existing_kind, existing_pattern)) = existing else {
        return Ok(None);
    };
    let kind = match patch.kind {
        Some(kind) => kind,
        None => existing_kind
            .parse::<rules::RuleKind>()
            .map_err(|e| format!("rule {id}: {e}"))?,
    };
    let pattern = patch.pattern.clone().unwrap_or(existing_pattern);
    Ok(regex_complaint(kind, &pattern))
}

// --- rule <-> JSON -----------------------------------------------------

/// One `rule` row, as [`list_rules`], [`save_rules`] and [`import_rules`]
/// send it and [`preview_rules`] reads it back. `kept` is the id
/// [`rules::kept_seed_rule`] names: `"kept_seed"` is true on that rule alone,
/// so the list can say which rule is the person's own version of seeded rule 1.
fn rule_json(rule: &rules::Rule, kept: Option<i64>) -> serde_json::Value {
    serde_json::json!({
        "id": rule.id,
        "ordinal": rule.ordinal,
        "enabled": rule.enabled,
        "root_id": rule.root_id,
        "kind": rule.kind.to_string(),
        "pattern": rule.pattern,
        "match_on": rule.match_on.to_string(),
        "set_series": rule.set_series,
        "set_edition_key": rule.set_edition_key,
        "set_kind": rule.set_kind,
        "set_language": rule.set_language,
        "note": rule.note,
        "kept_seed": kept == Some(rule.id),
    })
}

/// Every rule of `rules` by [`rule_json`], the kept rule 1 read from `conn`
/// once for the whole list.
fn rules_json(
    conn: &rusqlite::Connection,
    rules: &[rules::Rule],
) -> Result<Vec<serde_json::Value>, String> {
    let kept = rules::kept_seed_rule(conn)?.map(|kept| kept.id);
    Ok(rules.iter().map(|rule| rule_json(rule, kept)).collect())
}

/// A required string field, or the caller's own mistake named against
/// `noun` — `"rule"` from [`rule_from_json`]/[`new_rule_from_json`]. The noun
/// is a parameter so the wording is said once for whatever the field belongs
/// to; [`root_patch_from_json`]'s own doc comment says the same for
/// [`patch_bool`]/[`patch_nullable_text`]/[`patch_nullable_i64`], which this
/// file shares between the rules and roots routes.
fn required_str<'a>(
    body: &'a serde_json::Value,
    field: &str,
    noun: &str,
) -> Result<&'a str, String> {
    body.get(field)
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| format!("the {noun}'s `{field}` must be a string"))
}

/// A required, non-nullable numeric field.
fn required_i64(body: &serde_json::Value, field: &str) -> Result<i64, String> {
    body.get(field)
        .and_then(serde_json::Value::as_i64)
        .ok_or_else(|| format!("the rule's `{field}` must be a number"))
}

/// A required boolean field.
fn required_bool(body: &serde_json::Value, field: &str) -> Result<bool, String> {
    body.get(field)
        .and_then(serde_json::Value::as_bool)
        .ok_or_else(|| format!("the rule's `{field}` must be a boolean"))
}

/// A field that is absent-or-`null`-or-a-number — the ordinary single-layer
/// `Option<i64>` reading `Rule::root_id` and `NewRule::root_id` both want,
/// where absent and `null` mean the identical thing: no root, every root.
fn optional_i64(body: &serde_json::Value, field: &str) -> Result<Option<i64>, String> {
    match body.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(value) => Ok(Some(value.as_i64().ok_or_else(|| {
            format!("the rule's `{field}` must be a number or null")
        })?)),
    }
}

/// A field that is absent-or-`null`-or-a-string — `Rule`/`NewRule`'s
/// single-layer optional text columns.
fn optional_text(body: &serde_json::Value, field: &str) -> Result<Option<String>, String> {
    match body.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::String(value)) => Ok(Some(value.clone())),
        Some(_) => Err(format!("the rule's `{field}` must be a string or null")),
    }
}

/// A rule, as [`read_proposed_rules`] reads each element of the `rules` array
/// [`preview_rules`] or [`save_rules`] was sent.
///
/// **`id` defaults to `0` rather than being required.** That is
/// `taiyaku_library::rules::Rule`'s own sentinel for "not saved yet" — an
/// editor proposing a brand-new rule has no id to send for it at all, and
/// requiring one would make every unsaved row spell that out by hand as a
/// literal `0` instead of simply omitting the field.
fn rule_from_json(body: &serde_json::Value) -> Result<rules::Rule, String> {
    if !body.is_object() {
        return Err("a rule must be a JSON object".to_string());
    }
    let id = match body.get("id") {
        None | Some(serde_json::Value::Null) => 0,
        Some(value) => value
            .as_i64()
            .ok_or_else(|| "the rule's `id` must be a number".to_string())?,
    };
    Ok(rules::Rule {
        id,
        ordinal: required_i64(body, "ordinal")?,
        enabled: required_bool(body, "enabled")?,
        root_id: optional_i64(body, "root_id")?,
        kind: required_str(body, "kind", "rule")?.parse()?,
        pattern: required_str(body, "pattern", "rule")?.to_string(),
        match_on: required_str(body, "match_on", "rule")?.parse()?,
        set_edition_key: optional_text(body, "set_edition_key")?,
        set_kind: optional_text(body, "set_kind")?,
        set_language: optional_text(body, "set_language")?,
        set_series: optional_text(body, "set_series")?,
        note: optional_text(body, "note")?,
    })
}

/// The `rules` array both [`preview_rules`] and [`save_rules`] read off their
/// body, mapped through [`rule_from_json`] and bounded by
/// [`MAX_PROPOSED_RULES`] the identical way.
///
/// **Shared by both routes rather than copied into each.** The design's own
/// requirement is that a save be "symmetric with `POST /rules/preview` down to
/// the body key, the `MAX_PROPOSED_RULES` bound and the `rule_from_json` reader
/// — the same list previews and saves, so the client cannot send one shape to
/// one and another to the other." Two independently-editable copies of this
/// block can only keep that promise by staying in step by hand, which is
/// exactly the kind of promise a codebase breaks the first time one copy is
/// touched and the other is not; one function reading both `rules` arrays makes
/// the symmetry structural instead — there is no second copy left to drift.
///
/// `noun` is the same shared idiom [`required_str`]/[`patch_bool`]/
/// [`patch_nullable_text`] already take — `"preview"` from [`preview_rules`],
/// `"save"` from [`save_rules`] — naming which route's own wording the
/// missing-array message carries.
fn read_proposed_rules(body: &serde_json::Value, noun: &str) -> Result<Vec<rules::Rule>, NoAnswer> {
    let Some(raw_rules) = body.get("rules").and_then(serde_json::Value::as_array) else {
        return Err(NoAnswer::Unusable(format!(
            "the {noun} body must carry a `rules` array"
        )));
    };
    let proposed: Vec<rules::Rule> = raw_rules
        .iter()
        .map(rule_from_json)
        .collect::<Result<_, _>>()
        .map_err(NoAnswer::Unusable)?;
    if proposed.len() > MAX_PROPOSED_RULES {
        return Err(NoAnswer::Unusable(format!(
            "the proposed list holds {} rules, over this route's {MAX_PROPOSED_RULES}-rule limit",
            proposed.len()
        )));
    }
    Ok(proposed)
}

/// A new rule, as [`create_rule`]'s body is read. The counterpart of
/// [`rule_from_json`], minus `id` — `rules::create` mints one — and with
/// `ordinal` itself optional: [`taiyaku_library::rules::create`]'s own doc
/// comment is what "one past the current maximum" means when it is left out.
fn new_rule_from_json(body: &serde_json::Value) -> Result<rules::NewRule, String> {
    if !body.is_object() {
        return Err("a new rule must be a JSON object".to_string());
    }
    Ok(rules::NewRule {
        ordinal: optional_i64(body, "ordinal")?,
        enabled: required_bool(body, "enabled")?,
        root_id: optional_i64(body, "root_id")?,
        kind: required_str(body, "kind", "rule")?.parse()?,
        pattern: required_str(body, "pattern", "rule")?.to_string(),
        match_on: required_str(body, "match_on", "rule")?.parse()?,
        set_edition_key: optional_text(body, "set_edition_key")?,
        set_kind: optional_text(body, "set_kind")?,
        set_language: optional_text(body, "set_language")?,
        set_series: optional_text(body, "set_series")?,
        note: optional_text(body, "note")?,
    })
}

/// A field left alone if `patch` names nothing for it — the ordinary
/// two-state reading for `RulePatch`'s five `NOT NULL` columns, which the
/// schema gives a caller no way to clear.
fn patch_i64(body: &serde_json::Value, field: &str) -> Result<Option<i64>, String> {
    match body.get(field) {
        None => Ok(None),
        Some(value) => {
            Ok(Some(value.as_i64().ok_or_else(|| {
                format!("the rule's `{field}` must be a number")
            })?))
        }
    }
}

/// [`patch_i64`]'s boolean twin — `enabled` from the rules routes,
/// `keeps_documents` from [`root_patch_from_json`]. `noun` is the same
/// parameter [`required_str`] takes, and for the same reason: one
/// implementation shared by both routes rather than two copies of the same
/// three lines that could drift.
fn patch_bool(body: &serde_json::Value, field: &str, noun: &str) -> Result<Option<bool>, String> {
    match body.get(field) {
        None => Ok(None),
        Some(value) => {
            Ok(Some(value.as_bool().ok_or_else(|| {
                format!("the {noun}'s `{field}` must be a boolean")
            })?))
        }
    }
}

/// [`patch_i64`]'s string twin, for `pattern`.
fn patch_string(body: &serde_json::Value, field: &str) -> Result<Option<String>, String> {
    match body.get(field) {
        None => Ok(None),
        Some(value) => Ok(Some(
            value
                .as_str()
                .ok_or_else(|| format!("the rule's `{field}` must be a string"))?
                .to_string(),
        )),
    }
}

/// The three-way reading a nullable `RulePatch`/`RootPatch` column needs —
/// this module's own doc comment states the whole argument. Absent (outer
/// `None`) leaves the column alone; `null` (`Some(None)`) clears it;
/// anything else (`Some(Some(value))`) replaces it.
///
/// `noun` names the caller for the one message this can produce — `"rule"`
/// from [`rule_patch_from_json`]'s `root_id`, `"directory"` from
/// [`root_patch_from_json`]'s `scan_interval_secs` — shared for the same
/// reason [`required_str`] takes the same parameter.
#[expect(
    clippy::option_option,
    reason = "an absent field leaves the column alone and a null clears it"
)]
fn patch_nullable_i64(
    body: &serde_json::Value,
    field: &str,
    noun: &str,
) -> Result<Option<Option<i64>>, String> {
    match body.get(field) {
        None => Ok(None),
        Some(serde_json::Value::Null) => Ok(Some(None)),
        Some(value) => Ok(Some(Some(value.as_i64().ok_or_else(|| {
            format!("the {noun}'s `{field}` must be a number or null")
        })?))),
    }
}

/// [`patch_nullable_i64`]'s string twin — `root_id`'s five text-column
/// siblings from [`rule_patch_from_json`], and all four of
/// [`root_patch_from_json`]'s text columns. `noun` is the same shared
/// parameter, for the same reason.
#[expect(
    clippy::option_option,
    reason = "an absent field leaves the column alone and a null clears it"
)]
fn patch_nullable_text(
    body: &serde_json::Value,
    field: &str,
    noun: &str,
) -> Result<Option<Option<String>>, String> {
    match body.get(field) {
        None => Ok(None),
        Some(serde_json::Value::Null) => Ok(Some(None)),
        Some(serde_json::Value::String(value)) => Ok(Some(Some(value.clone()))),
        Some(_) => Err(format!("the {noun}'s `{field}` must be a string or null")),
    }
}

/// A patch, as [`patch_rule`]'s body is read — this module's own doc comment
/// has the full argument for why every field below reads its key with
/// [`patch_nullable_i64`]/[`patch_nullable_text`] or the two-way
/// [`patch_i64`]/[`patch_bool`]/[`patch_string`], never the collapsing
/// [`optional_i64`]/[`optional_text`] [`rule_from_json`] and
/// [`new_rule_from_json`] use.
fn rule_patch_from_json(body: &serde_json::Value) -> Result<rules::RulePatch, String> {
    if !body.is_object() {
        return Err("a rule patch must be a JSON object".to_string());
    }
    let kind = match body.get("kind") {
        None => None,
        Some(value) => Some(
            value
                .as_str()
                .ok_or_else(|| "the rule's `kind` must be a string".to_string())?
                .parse::<rules::RuleKind>()?,
        ),
    };
    let match_on = match body.get("match_on") {
        None => None,
        Some(value) => Some(
            value
                .as_str()
                .ok_or_else(|| "the rule's `match_on` must be a string".to_string())?
                .parse::<rules::MatchOn>()?,
        ),
    };
    Ok(rules::RulePatch {
        ordinal: patch_i64(body, "ordinal")?,
        enabled: patch_bool(body, "enabled", "rule")?,
        root_id: patch_nullable_i64(body, "root_id", "rule")?,
        kind,
        pattern: patch_string(body, "pattern")?,
        match_on,
        set_edition_key: patch_nullable_text(body, "set_edition_key", "rule")?,
        set_kind: patch_nullable_text(body, "set_kind", "rule")?,
        set_language: patch_nullable_text(body, "set_language", "rule")?,
        set_series: patch_nullable_text(body, "set_series", "rule")?,
        note: patch_nullable_text(body, "note", "rule")?,
    })
}

// --- preview <-> JSON ---------------------------------------------------

/// [`taiyaku_library::rules::Field`]'s wire spelling — every field this
/// module ever names on the way out, in one place so [`row_json`] and
/// [`override_json`] cannot drift into two different words for the same
/// column.
fn field_key(field: rules::Field) -> &'static str {
    match field {
        rules::Field::Series => "series",
        rules::Field::EditionKey => "edition_key",
        rules::Field::Kind => "kind",
        rules::Field::Language => "language",
        rules::Field::Volume => "volume",
        rules::Field::Chapter => "chapter",
        rules::Field::Title => "title",
        rules::Field::Issue => "issue",
    }
}

fn impact_json(impact: &preview::Impact) -> serde_json::Value {
    serde_json::json!({
        "series_before": impact.series_before,
        "series_after": impact.series_after,
        "series_merged": impact.series_merged,
        "works_rehomed": impact.works_rehomed,
        "works_orphaned": impact.works_orphaned,
        "proposals_reopened": impact.proposals_reopened,
        "proposals_raised": impact.proposals_raised,
    })
}

fn placement_json(placement: &preview::Placement) -> serde_json::Value {
    serde_json::json!({
        "series": placement.series,
        "work": placement.work,
        "edition": placement.edition,
    })
}

/// Which rule — a position in the request's own `rules` array — or the
/// root's own default column decided one field, per
/// [`taiyaku_library::preview::Decided`]'s own doc comment on why a rule id
/// can never serve this role.
fn decided_json(decided: &preview::Decided) -> serde_json::Value {
    match decided {
        preview::Decided::Rule(index) => serde_json::json!({ "kind": "rule", "index": index }),
        preview::Decided::RootDefault => serde_json::json!({ "kind": "root_default" }),
    }
}

fn row_json(row: &preview::Row) -> serde_json::Value {
    serde_json::json!({
        "rel_path": row.rel_path,
        "root_id": row.root_id,
        "before": row.before.as_ref().map(placement_json),
        "after": row.after.as_ref().map(placement_json),
        "matched": row.matched,
        "decided_by": serde_json::Value::Object(
            row.decided_by
                .iter()
                .map(|(field, decided)| (field_key(*field).to_string(), decided_json(decided)))
                .collect(),
        ),
    })
}

/// One [`taiyaku_library::preview::FieldValue`] on the wire — a JSON string
/// for a text field, a JSON number for `volume` or `chapter`, and `null` for
/// either left unset.
///
/// **Typed rather than stringified**, matching how [`placement_json`] already
/// carries a `Placement` across: a `volume` that arrives as `"3"` is a number
/// the client would have to parse back, and one that arrives as `3` is the
/// number the store actually holds. `null` is a value here and not an absence
/// — a later rule *clearing* what an earlier rule set is exactly the case an
/// override row exists to show.
///
/// **A non-finite number would render as `null` too, and that is why it cannot
/// get here.** JSON has no NaN or infinity and `serde_json::Number::from_f64`
/// refuses both, so an infinite `volume` would be indistinguishable from an
/// unset one and the editor would draw it as *unset* — on a row whose whole job
/// is telling two values apart. `rules::Resolved::set_number` refuses a
/// non-finite at the point it enters, so neither arm below can receive one from
/// any rule (O95). The `map_or(Null, …)` stays because `from_f64` is fallible
/// in the type system whatever the caller guarantees, and an `expect` here
/// would turn a display concern into a 500.
fn field_value_json(value: &preview::FieldValue) -> serde_json::Value {
    match value {
        preview::FieldValue::Text(text) => text.as_ref().map_or(serde_json::Value::Null, |t| {
            serde_json::Value::String(t.clone())
        }),
        preview::FieldValue::Number(number) => number
            .and_then(serde_json::Number::from_f64)
            .map_or(serde_json::Value::Null, serde_json::Value::Number),
    }
}

/// One [`taiyaku_library::preview::Override`], `first`/`wins` passed straight
/// through as the indices into the request's `rules` array they already are.
///
/// **`first_value` and `wins_value` describe `rel_path` alone**, not every one
/// of `examples` — [`taiyaku_library::preview::Override`]'s own doc comment
/// carries why, and the editor draws them beside that path rather than beside
/// the count for the same reason.
fn override_json(over: &preview::Override) -> serde_json::Value {
    serde_json::json!({
        "field": field_key(over.field),
        "rel_path": over.rel_path,
        "first": over.first,
        "wins": over.wins,
        "first_value": field_value_json(&over.first_value),
        "wins_value": field_value_json(&over.wins_value),
        "others": over.others,
        "examples": over.examples,
    })
}

// --- routes --------------------------------------------------------------

pub(crate) fn rules_body(conn: &rusqlite::Connection) -> Result<serde_json::Value, String> {
    let (rules, mut complaints) = rules::read(conn)?;
    let (_engine, compile_complaints) = rules::Engine::compile(&rules);
    complaints.extend(compile_complaints);
    Ok(serde_json::json!({
        "rules": rules_json(conn, &rules)?,
        "complaints": complaints,
    }))
}

/// `GET /api/library/rules` — every rule this library holds, in the order
/// [`taiyaku_library::rules::Engine::load`] itself reads them, plus the
/// complaints raised by any row whose `kind` or `match_on` no longer parses
/// **and** by any row whose `pattern` no longer compiles — [`rules::read`]
/// only covers the first half; [`rules::Engine::compile`]'s own complaints
/// (`"rule {id}: pattern {:?} does not compile: {e}"`) are the second, added
/// here rather than left for a caller to discover a saved rule silently
/// matches nothing.
pub(crate) async fn list_rules(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let built = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        rules_body(&conn).map_err(NoAnswer::Failed)
    })
    .await;

    match built {
        Ok(Ok(body)) => Json(body).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("listing rules", &why),
    }
}

/// `POST /api/library/rules` — add one rule, and report the id
/// [`taiyaku_library::rules::create`] minted for it.
///
/// Refuses, 400, before ever opening a connection, when the rule's own
/// pattern will not compile — [`regex_complaint`] runs the same check
/// [`rules::Engine::compile`] would, so a rule that could never match is not
/// one this route accepts silently. `root_id`, if present, is checked for
/// existence inside `spawn_blocking` — [`root_exists`] — so a stale or
/// removed root answers 400 naming the root rather than surfacing
/// `rules::create`'s own `FOREIGN KEY constraint failed` text verbatim.
pub(crate) async fn create_rule(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    Json(body): Json<serde_json::Value>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let new_rule = match new_rule_from_json(&body) {
        Ok(new_rule) => new_rule,
        Err(why) => return NoAnswer::Unusable(why).into_response(),
    };
    if let Some(complaint) = regex_complaint(new_rule.kind, &new_rule.pattern) {
        return NoAnswer::Unusable(complaint).into_response();
    }

    let created = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        if let Some(root_id) = new_rule.root_id
            && !root_exists(&conn, root_id).map_err(NoAnswer::Failed)?
        {
            return Err(NoAnswer::Unusable(format!("there is no root {root_id}")));
        }
        rules::create(&conn, &new_rule).map_err(NoAnswer::Failed)
    })
    .await;

    match created {
        Ok(Ok(id)) => Json(serde_json::json!({ "id": id })).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("creating a rule", &why),
    }
}

/// `PATCH /api/library/rules/{id}` — change only the columns `patch` names.
/// 404 when `id` names no rule, otherwise 204: nothing is server-derived
/// about a patch the way `POST` mints an id, so there is nothing this answer
/// needs to say beyond "done."
///
/// Two checks run before [`rules::update`] ever writes, both inside
/// `spawn_blocking` since both need a connection: [`patched_pattern_complaint`]
/// refuses, 400, a patch that would leave the *resulting* rule's pattern
/// uncompilable — whether `kind` moved to `regex`, `pattern` changed under an
/// already-`regex` rule, or both — and, when `patch.root_id` is
/// `Some(Some(id))` (a caller naming a root, not clearing one), [`root_exists`]
/// refuses a stale or removed root the same way [`create_rule`] does.
/// `Some(None)` — clearing `root_id` back to "every root" — names no root to
/// check and is always allowed.
pub(crate) async fn patch_rule(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
    Json(body): Json<serde_json::Value>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let patch = match rule_patch_from_json(&body) {
        Ok(patch) => patch,
        Err(why) => return NoAnswer::Unusable(why).into_response(),
    };

    let updated = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        if let Some(Some(root_id)) = patch.root_id
            && !root_exists(&conn, root_id).map_err(NoAnswer::Failed)?
        {
            return Err(NoAnswer::Unusable(format!("there is no root {root_id}")));
        }
        if let Some(complaint) =
            patched_pattern_complaint(&conn, id, &patch).map_err(NoAnswer::Failed)?
        {
            return Err(NoAnswer::Unusable(complaint));
        }
        match rules::update(&conn, id, &patch) {
            Ok(true) => Ok(()),
            Ok(false) => Err(NoAnswer::Missing(id)),
            Err(why) => Err(NoAnswer::Failed(why)),
        }
    })
    .await;

    match updated {
        Ok(Ok(())) => StatusCode::NO_CONTENT.into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("patching a rule", &why),
    }
}

/// `DELETE /api/library/rules/{id}` — remove one rule, reopening whichever
/// proposal(s) it answered (`taiyaku_library::rules::delete`'s own doc
/// comment). 404 when `id` names no rule; otherwise 200 with the ids of every
/// proposal this reopened, which an empty array covers exactly as well as a
/// hand-written rule reopening nothing at all — a 204 here would leave the
/// editor with no way to tell a caller their delete put a question back in
/// the inbox.
pub(crate) async fn delete_rule(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }

    let deleted = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        match rules::delete(&conn, id) {
            Ok(deleted) if deleted.existed => Ok(deleted.reopened_proposals),
            Ok(_not_existed) => Err(NoAnswer::Missing(id)),
            Err(why) => Err(NoAnswer::Failed(why)),
        }
    })
    .await;

    match deleted {
        Ok(Ok(reopened)) => {
            Json(serde_json::json!({ "reopened_proposals": reopened })).into_response()
        }
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("deleting a rule", &why),
    }
}

/// `POST /api/library/rules/preview` — what replacing the rule set with the
/// whole `rules` the request carries would change, plus which pairs of them
/// disagree, found without writing anything: [`preview::preview_with_rows`]
/// rolls its own transaction back and [`preview::overrides`] opens none.
///
/// **Takes its connection from [`taiyaku_library::Library::working`], not
/// [`taiyaku_library::Library::conn`].** This module's own doc comment states
/// why in full; the short version is that a derivation on the shared
/// `Mutex<Connection>` stalls every other request behind it for the length of
/// the derivation, and `working` is what buys a second connection to the same
/// file instead — the same reasoning `preview_with_rows`'s own doc comment
/// gives for opening it inside the transaction rather than before it.
///
/// `selected`, when present, must be in range for `rules` — checked here,
/// before the connection is even opened, so an out-of-range index is this
/// caller's own mistake (400) rather than something the derivation's `Result`
/// could fold together with a genuine store fault the way `curation.rs`'s own
/// doc comment records happening to `proposals::resolves`.
///
/// **`preview::preview_with_rows`'s own `Result` is folded that way too.**
/// `rules::replace_all` refuses a nonzero id in `proposed` that names no row
/// this table currently holds ("no such rule exists to keep"), which is exactly
/// what a stale editor sends: a rule the caller's own copy still shows, deleted
/// by someone else since. Mapped to `NoAnswer::Unusable` (400), the same
/// admitted compromise [`import_rules`]'s own doc comment states for
/// `rules::import_json` — this function has no `evaluable`-shaped split either,
/// and answering `500` for a caller's stale state is the exact fold this module
/// otherwise refuses.
///
/// **[`check_proposed_roots`] refuses, `400`, a rule scoped to a root that no
/// longer exists.** Shared with [`save_rules`]; see that function's own call
/// to it.
pub(crate) async fn preview_rules(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    Json(body): Json<serde_json::Value>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }

    let proposed = match read_proposed_rules(&body, "preview") {
        Ok(proposed) => proposed,
        Err(no_answer) => return no_answer.into_response(),
    };
    let selected: Option<usize> = match body.get("selected") {
        None | Some(serde_json::Value::Null) => None,
        Some(value) => match value.as_u64().and_then(|n| usize::try_from(n).ok()) {
            Some(index) => Some(index),
            None => {
                return NoAnswer::Unusable(
                    "`selected` must be a whole number that fits a list index".to_string(),
                )
                .into_response();
            }
        },
    };
    if let Some(index) = selected
        && index >= proposed.len()
    {
        return NoAnswer::Unusable(format!(
            "selected index {index} is out of range for the proposed list, which holds {} rules",
            proposed.len()
        ))
        .into_response();
    }

    let preview = tokio::task::spawn_blocking(move || {
        let working = state.library.working().map_err(NoAnswer::Failed)?;
        // A preview derives the whole library and rolls it back, so it would
        // interleave with another derive as a scan's would (O51).
        let Some(lease) = state
            .library
            .derive_lease(taiyaku_library::lease::Wait::No)
            .map_err(NoAnswer::Failed)?
        else {
            return Err(NoAnswer::Busy(crate::library_job::waits_for_the_job(
                "preview again",
            )));
        };
        lease.holding(|| {
            check_proposed_roots(&working, &proposed)?;
            let (impact, rows) =
                preview::preview_with_rows(&working, &proposed, selected, MATCHED_FILES_LIMIT)
                    .map_err(NoAnswer::Unusable)?;
            let overrides = preview::overrides(&working, &proposed).map_err(NoAnswer::Failed)?;
            Ok::<_, NoAnswer>(serde_json::json!({
                "impact": impact_json(&impact),
                "rows": rows.rows.iter().map(row_json).collect::<Vec<_>>(),
                "rows_truncated": rows.truncated,
                "overrides": overrides.iter().map(override_json).collect::<Vec<_>>(),
            }))
        })
    })
    .await;

    match preview {
        Ok(Ok(body)) => Json(body).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("previewing the proposed rule list", &why),
    }
}

/// `PUT /api/library/rules` — replace the whole rule set with the `rules` the
/// request carries **and derive over the library**, committed.
///
/// **The first route in this product that applies a rule.** Every other rules
/// route returns without applying one. Spec C4 §1's Save button states
/// "apply to 71 works"; this is what makes that sentence true. See the build
/// design's §4.
///
/// **`PUT`, not `POST`**, because the body is the complete desired state of a
/// collection that already has a URL, which is what `PUT` means.
/// [`import_rules`] stays what it is — a *document* import that mints fresh
/// ids by design, for a document from another library that has none of this
/// one's, and which therefore reopens every accepted proposal whose rule it
/// replaces. That is correct for a foreign document and wrong for a save,
/// which is the whole reason these are two routes.
///
/// **Symmetric with [`preview_rules`] down to the body key**, the
/// [`MAX_PROPOSED_RULES`] bound and the [`rule_from_json`] reader — the same
/// list previews and saves, so the client cannot send one shape to one and
/// another to the other. It takes no `selected`: rows are a property of which
/// rule is open in the editor, and a save has no such thing.
///
/// **On [`taiyaku_library::Library::working`], not `conn`** — this module's own
/// doc comment states why in full, and a save is the longest job here: one full
/// derivation over the whole library under a single write lock.
///
/// **Every [`taiyaku_library::preview::apply`] failure is answered 400**, the
/// same admitted fold [`preview_rules`] states for the identical reason:
/// `rules::replace_all` refuses a nonzero id naming no row this table holds,
/// which is exactly what a stale editor sends — a rule the caller's own copy
/// still shows, deleted by someone else since — and there is no
/// `evaluable`-shaped split to tell that apart from a genuine store fault.
///
/// **[`check_proposed_roots`] refuses, `400`, a rule scoped to a root that no
/// longer exists.** [`create_rule`]/[`patch_rule`] make this same check for one
/// rule; a save proposes a whole list, so a stale `root_id` anywhere in it is
/// caught here rather than reaching `rules::replace_all`'s own foreign key and
/// surfacing SQLite's raw text.
///
/// **Refuses, `409`, rather than racing a scan.**
/// [`crate::ServeState::library_job`] is the lock this route and a scan's own
/// derive both take before ever calling [`taiyaku_library::Library::working`] —
/// see that field's own doc comment for the interleaving it closes: a save's
/// single transaction landing between two of a scan's own, replacing the rule
/// table and re-deriving the whole library out from under a scan still mid-pass
/// under the rules that transaction just replaced. This route never waits for
/// the lock — it tries once and answers at once if any of the jobs
/// [`crate::LibraryJob`] names already holds it, the same shape
/// [`start_scan`]'s own registry already answers for a second scan of one root.
///
/// **Carries the whole derive report.** Every other `derive` caller in this
/// product reports what happened under `<root>/.taiyaku/`. `"derive"` is
/// [`derive_report_json`] — the identical renderer [`finished_scan_json`]
/// already uses — over [`taiyaku_library::preview::Applied::derive_report`].
pub(crate) async fn save_rules(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    Json(body): Json<serde_json::Value>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }

    let proposed = match read_proposed_rules(&body, "save") {
        Ok(proposed) => proposed,
        Err(no_answer) => return no_answer.into_response(),
    };

    let saved = tokio::task::spawn_blocking(move || {
        // Tried, never waited for: a scan can run for as long as a real
        // filesystem walk takes, and blocking this request behind it would
        // leave a caller with no way to tell "still applying" apart from
        // "hung." See `ServeState::library_job`'s own doc comment.
        let _job = match state.library_job.try_lock() {
            Ok(guard) => guard,
            Err(std::sync::TryLockError::WouldBlock) => {
                return Err(NoAnswer::Busy(crate::library_job::waits_for_the_job(
                    "save again",
                )));
            }
            Err(std::sync::TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        let working = state.library.working().map_err(NoAnswer::Failed)?;
        // The job lock is this process's; the lease also covers a derive
        // another process runs (O51).
        let Some(lease) = state
            .library
            .derive_lease(taiyaku_library::lease::Wait::No)
            .map_err(NoAnswer::Failed)?
        else {
            return Err(NoAnswer::Busy(crate::library_job::waits_for_the_job(
                "save again",
            )));
        };
        let saved = lease.holding(|| {
            check_proposed_roots(&working, &proposed)?;
            let applied = preview::apply(&working, &proposed).map_err(NoAnswer::Unusable)?;
            Ok::<_, NoAnswer>(serde_json::json!({
                "impact": impact_json(&applied.impact),
                "rules": rules_json(&working, &applied.rules).map_err(NoAnswer::Failed)?,
                "reopened_proposals": applied.reopened_proposals,
                "complaints": applied.complaints,
                "derive": derive_report_json(&applied.derive_report),
            }))
        })?;
        crate::registry::refresh_before_a_route_answers(&state, working);
        // As [`crate::curation::deriving_holding`] does: a rule can change
        // which copies a set shows or holds.
        crate::fingerprint_pass::kick(&state);
        Ok(saved)
    })
    .await;

    match saved {
        Ok(Ok(body)) => Json(body).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("saving the proposed rule list", &why),
    }
}

/// `POST /api/library/rules/import` — replace the whole rule set with the raw
/// JSON body, the same document [`taiyaku_library::rules::export_json`]
/// produces and the CLI's `taiyaku library rules export`/`import` pair
/// already round-trips. Answers the freshly-imported list, in the same shape
/// [`list_rules`] sends, so a client does not need a second request to see
/// what landed.
///
/// **Every failure `taiyaku_library::rules::import_json` can raise is
/// answered 400 here, store faults included — the one compromise this
/// module makes and states rather than hides.** `import_json` folds a
/// document that will not parse, a `root_path` this library does not have,
/// and an unrecognised `kind`/`match_on` together with a genuine write
/// failure into one `Result<Vec<i64>, String>`, and unlike
/// `taiyaku_library::proposals::resolves` — which `curation.rs` is able to
/// split via `proposals::evaluable`, a check that takes no connection — `rules`
/// offers no such split for an import: telling a bad document apart from a
/// broken database would mean this module either matching on
/// `import_json`'s own error text (which `taiyaku_library::proposals::Reason`'s
/// doc comment refuses to make any caller do) or reaching into
/// `rules::RuleJson`, which is private to that module by design. Given that
/// choice, 400 is the answer that is usually right — importing a hand-edited
/// or foreign-host document is the whole reason this route exists, and a
/// malformed one is the overwhelmingly likely failure — at the cost of
/// mislabelling the rare store fault the same way, which a future split in
/// `rules.rs` could fix the way `evaluable` does for proposals.
///
/// **`"reopened_proposals"`, [`delete_rule`]'s own key.** Replacing the whole
/// rule set orphans `created_rule_id` on every proposal an accepted,
/// now-deleted rule had answered, exactly as deleting one rule at a time does;
/// `import_json` itself reopens them atomically, inside the same transaction
/// that replaces the rules, and this body reports the ids the same way
/// `delete_rule` does, rather than leaving them reading `accepted` with nothing
/// deciding them until whatever scan happens to run next.
pub(crate) async fn import_rules(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    body: axum::body::Bytes,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let text = match std::str::from_utf8(&body) {
        Ok(text) => text.to_string(),
        Err(why) => {
            return NoAnswer::Unusable(format!("the import body is not valid UTF-8: {why}"))
                .into_response();
        }
    };

    let imported = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        let reopened = rules::import_json(&conn, &text).map_err(NoAnswer::Unusable)?;
        let (rules, mut complaints) = rules::read(&conn).map_err(NoAnswer::Failed)?;
        // Same addition as `list_rules`, for the same reason: `rules::read`'s
        // complaints cover only an unparseable `kind`/`match_on`, never a
        // pattern that will not compile, and an import is exactly how a
        // hand-edited or foreign-host document could carry one.
        let (_engine, compile_complaints) = rules::Engine::compile(&rules);
        complaints.extend(compile_complaints);
        Ok::<_, NoAnswer>(serde_json::json!({
            "rules": rules_json(&conn, &rules).map_err(NoAnswer::Failed)?,
            "complaints": complaints,
            "reopened_proposals": reopened,
        }))
    })
    .await;

    match imported {
        Ok(Ok(body)) => Json(body).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => panicked("importing rules", &why),
    }
}

// --- roots <-> JSON --------------------------------------------------------

/// Why a `/api/library/roots*` or `/api/library/libraries*` route could not
/// answer.
///
/// **Not [`NoAnswer`] reused.** The rules routes answer that type's plain
/// text, and their tests read it so. These routes answer a caller's mistake
/// as JSON, with the store's own sentence in an `error` field.
#[derive(Debug)]
pub(crate) enum AdminAnswer {
    /// `id` names no directory — 404.
    MissingDir(i64),
    /// `id` names no library — 404.
    MissingLibrary(i64),
    /// A library that does not hold the directory named — 404, in the words
    /// an unlink and a move answer it in.
    NotIn(String),
    /// The caller's own mistake, decided before any store call or inside
    /// one: a body that could not be read as a patch, or a scan the caller
    /// asked for wrongly.
    Unusable(String),
    /// A well-formed request the store refuses, or cannot answer as asked —
    /// 409. A refusal says why: a scan of a directory is reserved
    /// ([`crate::scan_jobs::waits_for`]), a scan of it would be a second
    /// ([`crate::scan_jobs::reserve`]), or the store's job lock is held, which
    /// names no directory or library ([`crate::library_job::waits_for_the_job`]).
    /// New library cannot answer as asked when another request removes the
    /// library it made before its answer is drawn.
    Refused(String),
    /// A store failure — 500: one inside [`scan::update_root`] or
    /// [`scan::remove_root`], say. The client is sent
    /// [`crate::routes::COULD_NOT_ANSWER`], and this text goes to the log
    /// alone (O387).
    Failed(String),
    /// The blocking work `what` names panicked — 500, naming `what`, with
    /// `why`, the `JoinError`'s text, in the log alone (O387).
    Panicked { what: String, why: String },
}

impl IntoResponse for AdminAnswer {
    fn into_response(self) -> Response {
        let (status, message) = match self {
            Self::Failed(why) => return crate::routes::store_failed_as_json(&why),
            Self::Panicked { what, why } => {
                return crate::routes::answered_and_logged_as_json(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    &format!("{what} panicked"),
                    &why,
                );
            }
            Self::MissingDir(id) => (StatusCode::NOT_FOUND, format!("there is no directory {id}")),
            Self::MissingLibrary(id) => {
                (StatusCode::NOT_FOUND, format!("there is no library {id}"))
            }
            Self::NotIn(why) => (StatusCode::NOT_FOUND, why),
            Self::Unusable(why) => (StatusCode::BAD_REQUEST, why),
            Self::Refused(why) => (StatusCode::CONFLICT, why),
        };
        (status, Json(serde_json::json!({ "error": message }))).into_response()
    }
}

/// [`panicked`]'s twin for the directory and library routes: the one failure
/// `spawn_blocking` itself can hand back, worded through [`AdminAnswer`]
/// rather than [`NoAnswer`] so the body stays JSON like every other refusal
/// these routes send.
pub(crate) fn admin_panicked(what: &str, why: &tokio::task::JoinError) -> Response {
    AdminAnswer::panicked(what, why).into_response()
}

impl AdminAnswer {
    /// [`Self::Panicked`], for a `Result` that answers it rather than a
    /// `Response`.
    pub(crate) fn panicked(what: &str, why: &tokio::task::JoinError) -> Self {
        Self::Panicked {
            what: what.to_string(),
            why: why.to_string(),
        }
    }
}

/// One `root` row, as [`list_roots`] sends it and `libraries_api` sends the
/// directories of a library.
///
/// **The scan columns are passed in**, as [`scan::Root`] has none of them; each
/// key is present, `null` where unset, as C4 §3's regime line needs.
/// **`next_scan_at` is computed from them** ([`schedule::next_scan_at`]), as
/// [`added_json`] has no connection to ask SQLite's `datetime()`: `null` for
/// Off, and for a root never scanned or whose `last_scan_at` does not read as
/// `YYYY-MM-DD HH:MM:SS`, both due; `scan_interval_secs` tells Off from them.
pub(crate) fn root_json(
    root: &scan::Root,
    last_scan_at: Option<&str>,
    last_scan_status: Option<&str>,
    paused_at: Option<&str>,
) -> serde_json::Value {
    serde_json::json!({
        "id": root.id,
        "path": root.path.to_string_lossy(),
        "edition_key": root.edition_key,
        "default_kind": root.default_kind,
        "default_language": root.default_language,
        "exclude_globs": root.exclude_globs,
        "scan_interval_secs": root.scan_interval_secs,
        "keeps_documents": root.keeps_documents,
        "last_scan_at": last_scan_at,
        "last_scan_status": last_scan_status,
        "next_scan_at": schedule::next_scan_at(last_scan_at, root.scan_interval_secs),
        "paused_at": paused_at,
    })
}

/// The success body for a directory added, in `libraries_api`: [`scan::Added`]
/// over the wire — the row an add minted or linked, its watch probe and the
/// interval that implies, `also_in`, the libraries that already held it, and
/// `schedule_kept` ([`scan::Added::schedule_kept`]).
///
/// **A link runs no probe**, so `watching`, `watch_reason` and `interval_secs`
/// are `null` for one. Its scan columns are the ones the add read inside its
/// transaction, for [`scan::Added::last_scan_at`]'s reason; a new row's are
/// `null`, as one the add just inserted has never been scanned.
pub(crate) fn added_json(added: &scan::Added) -> serde_json::Value {
    serde_json::json!({
        "root": root_json(
            &added.root,
            added.last_scan_at.as_deref(),
            added.last_scan_status.as_deref(),
            added.paused_at.as_deref(),
        ),
        "watching": added.probe.as_ref().map(|probe| probe.watching),
        "watch_reason": added.probe.as_ref().and_then(|probe| probe.reason.as_deref()),
        "interval_secs": added.interval.map(|interval| interval.as_secs()),
        "also_in": added.also_in,
        "schedule_kept": added.schedule_kept,
    })
}

/// A patch, as [`patch_root`]'s body is read.
///
/// [`rule_patch_from_json`]'s own doc comment carries the whole argument for
/// why the five nullable columns below read [`patch_nullable_text`]/
/// [`patch_nullable_i64`] rather than the collapsing
/// [`optional_text`]/[`optional_i64`]: [`scan::RootPatch`]'s own doc comment
/// states the identical three-way need `rules::RulePatch` has, for the
/// identical reason. `keeps_documents` is the one `NOT NULL` column and
/// takes the ordinary two-way [`patch_bool`], since the schema gives a
/// caller no way to clear it — `rules::RulePatch`'s five non-nullable
/// columns take the same two-way reading for the same reason.
///
/// **Every call below passes `"directory"`.** [`patch_nullable_text`],
/// [`patch_nullable_i64`] and [`patch_bool`] are the identical functions
/// [`rule_patch_from_json`] calls with `"rule"` — this is not a second copy
/// of their validation logic, only a different noun for the message each
/// can produce, so a stray `{"keeps_documents": "yes"}` here is reported
/// against a directory rather than "the rule's `keeps_documents`".
fn root_patch_from_json(body: &serde_json::Value) -> Result<scan::RootPatch, String> {
    if !body.is_object() {
        return Err("a directory's settings must be a JSON object".to_string());
    }
    // **Refused here rather than at the store**, so a typo is caught at save
    // rather than after a scan. `Some(None)` — clearing the column — is not
    // a pattern and is not checked. What this catches is narrow: it refuses
    // only a pattern `ignore` will not compile (`scan::check_exclude_globs`
    // gives examples), and much that compiles means nothing useful. A row
    // can predate this check, which is why a stored pattern that will not
    // build is *also* handled, in `scan::Excluder::build`, rather than
    // treated as impossible.
    let exclude_globs = patch_nullable_text(body, "exclude_globs", "directory")?;
    if let Some(Some(patterns)) = &exclude_globs {
        scan::check_exclude_globs(patterns)?;
    }
    let scan_interval_secs = scan_interval_from_json(body)?;
    Ok(scan::RootPatch {
        edition_key: patch_nullable_text(body, "edition_key", "directory")?,
        default_kind: patch_nullable_text(body, "default_kind", "directory")?,
        default_language: patch_nullable_text(body, "default_language", "directory")?,
        exclude_globs,
        scan_interval_secs,
        keeps_documents: patch_bool(body, "keeps_documents", "directory")?,
    })
}

/// `body`'s `scan_interval_secs`, three ways as [`patch_nullable_i64`] reads
/// it: absent `None`, null (Automatic) `Some(None)`, a number `Some(Some(n))`.
///
/// **One check for the patch and both adds** (O275), so an add cannot store a
/// schedule the patch would refuse, and each refuses it in the same words.
#[expect(
    clippy::option_option,
    reason = "an absent field leaves the column alone and a null clears it"
)]
pub(crate) fn scan_interval_from_json(
    body: &serde_json::Value,
) -> Result<Option<Option<i64>>, String> {
    // Null is Automatic and 0 is Off. Every has a floor because each scan
    // holds the job lock through a whole-store derive (spec §4, Decision 3).
    let scan_interval_secs = patch_nullable_i64(body, "scan_interval_secs", "directory")?;
    if let Some(Some(secs)) = scan_interval_secs
        && secs != 0
        && secs < schedule::MIN_INTERVAL_SECS
    {
        return Err(format!(
            "the directory's `scan_interval_secs` must be null (automatic), 0 (off) or at least \
             {} ({} minutes)",
            schedule::MIN_INTERVAL_SECS,
            schedule::MIN_INTERVAL_SECS / 60
        ));
    }
    Ok(scan_interval_secs)
}

/// What one [`scan::Removal`] costs, over the wire — [`delete_root`]'s body,
/// whether `dry_run` asked for a rehearsal or the real thing.
///
/// `left_with_no_library` is sent in the rehearsal as in the removal, empty
/// or not, so the dialog names those accounts before anything is removed.
///
/// Destructured with no `..`, so that a field added to it is a compile error
/// here and not a count the dialog never draws.
pub(crate) fn removal_json(removal: &scan::Removal) -> serde_json::Value {
    let scan::Removal {
        works,
        positions,
        notes,
        positions_page_gone,
        notes_page_gone,
        left_with_no_library,
        libraries_removed,
        kept,
        // The server's own: the scan slots it clears.
        removed: _,
    } = removal;
    serde_json::json!({
        "works": works,
        "positions": positions,
        "notes": notes,
        "positions_page_gone": positions_page_gone,
        "notes_page_gone": notes_page_gone,
        "left_with_no_library": left_with_no_library,
        "libraries_removed": libraries_removed,
        "kept": kept
            .iter()
            .map(|kept| serde_json::json!({
                "path": kept.path.to_string_lossy(),
                "libraries": kept.libraries,
            }))
            .collect::<Vec<_>>(),
    })
}

// --- scan <-> JSON -------------------------------------------------------
//
// C4 §3's own discipline, stated on `ScanProgress::report` and repeated
// here: a scan names what it did not do, so every field of both reports
// below is rendered, always, including a collection that happens to be
// empty this time. Dropping an empty `Vec` to keep the body small would
// make "nothing unreadable this time" indistinguishable from "this field
// does not exist in this version of the API" — exactly the omission C4 §3
// writes rules against.

/// [`scan::ScanReport`], whole — [`scan_status`]'s `"scan"` key.
///
/// **Destructured with no `..`, deliberately.** Naming every field of the
/// pattern below turns adding one to [`scan::ScanReport`] into a compile error
/// here rather than a silent omission a test would have to be written to catch
/// — and, under this workspace's `-D warnings` clippy gate, turns *removing*
/// one from the object below into an unused-binding error, the same guarantee
/// in the other direction.
fn scan_report_json(report: &scan::ScanReport) -> serde_json::Value {
    let scan::ScanReport {
        root,
        dirs,
        files,
        added,
        updated,
        gone,
        refused,
        unreadable_dirs,
        excluded_dirs,
        excluded_files,
        bad_exclude_patterns,
        forgotten_by_exclusion,
        taken_over,
    } = report;
    serde_json::json!({
        "root": root.to_string_lossy(),
        "dirs": dirs,
        "files": files,
        "added": added,
        "updated": updated,
        "gone": gone,
        "forgotten_by_exclusion": forgotten_by_exclusion,
        "taken_over": taken_over,
        "refused": refused,
        "unreadable_dirs": unreadable_dirs,
        "excluded_dirs": excluded_dirs,
        "excluded_files": excluded_files,
        "bad_exclude_patterns": bad_exclude_patterns,
    })
}

/// [`hand::Absorbed`] — the work an orphaned document's own work folded
/// into, [`orphan_json`]'s one nested shape.
fn absorbed_json(absorbed: &hand::Absorbed) -> serde_json::Value {
    serde_json::json!({ "slug": absorbed.slug, "title": absorbed.title })
}

/// [`hand::Orphan`] — one entry of [`derive::DeriveReport::orphan_documents`].
fn orphan_json(orphan: &hand::Orphan) -> serde_json::Value {
    serde_json::json!({
        "path": orphan.path.to_string_lossy(),
        "title": orphan.title,
        "absorbed_into": orphan.absorbed_into.as_ref().map(absorbed_json),
    })
}

/// [`hand::Declined`] — one entry of
/// [`derive::DeriveReport::declined_documents`].
fn declined_json(declined: &hand::Declined) -> serde_json::Value {
    serde_json::json!({
        "path": declined.path.to_string_lossy(),
        "title": declined.title,
    })
}

/// [`derive::Unreadable`] — why derivation made nothing of an entry, one key
/// per cause (O90), [`derive_report_json`]'s `"unreadable"`.
///
/// **Destructured with no `..`**, for [`scan_report_json`]'s reason, one level
/// down: a cause added to the struct is a compile error here rather than a
/// key that never reaches the screen.
///
/// **`total` and `refused_format` are computed here, not stored.** They are
/// the struct's own methods, and sending them means the client draws the
/// server's sums rather than writing a second implementation of each.
fn unreadable_json(unreadable: &derive::Unreadable) -> serde_json::Value {
    let derive::Unreadable {
        by_format,
        uncounted,
        no_pages,
        vanished,
        unmeasured,
    } = unreadable;
    serde_json::json!({
        "total": unreadable.total(),
        "refused_format": unreadable.refused_format(),
        "by_format": by_format,
        "uncounted": uncounted,
        "vanished": vanished,
        "unmeasured": unmeasured,
        "no_pages": no_pages,
    })
}

/// [`derive::DeriveReport`], whole, field for field — [`scan_status`]'s
/// `"derive"` key. See this section's own header comment for why every
/// field is here, including the Vecs, which can be empty.
///
/// **Destructured with no `..`** — [`scan_report_json`]'s own doc comment
/// states the whole argument. `refused_joins` alone is named and left out: it
/// answers one align suggestion's preview, whose route sends its reason.
pub(crate) fn derive_report_json(report: &derive::DeriveReport) -> serde_json::Value {
    let derive::DeriveReport {
        series,
        works,
        editions,
        members,
        chapters_in_entries,
        between_volumes,
        chapters_by_pages,
        chapters_by_hand,
        chapters_by_name,
        folded_series,
        split_series,
        titletree_thumbnails,
        unreadable,
        suppressed,
        rekeyed,
        kept_editions,
        emptied_works,
        unfolded_works,
        unfoldable,
        unreadable_hand,
        repaired_documents,
        unwritable_documents,
        orphan_documents,
        declined_documents,
        stale_documents,
        moved_positions,
        lost_positions,
        moved_notes,
        dropped_notes,
        waiting_rows,
        read_through,
        moved_truth_pages,
        moved_truth_collisions,
        discarded_rows,
        uncarried_alignments,
        series_holding_no_work,
        merged,
        spares,
        copy_editions,
        unrecognised_kinds,
        raised,
        root_removed_mid_derive,
        marked_missing,
        found_again,
        joined,
        followed,
        ranged,
        issues,
        unwritten_alignments,
        moved_editions,
        unmoved_editions,
        retired_editions,
        unretired_editions,
        dropped_page_flags,
        dropped_alignments,
        kept_seed_rule,
        refused_joins: _,
    } = report;
    let mut json = serde_json::json!({
        "series": series,
        "works": works,
        "editions": editions,
        "members": members,
        "chapters_in_entries": chapters_in_entries,
        "chapters_by_name": chapters_by_name,
        "unreadable": unreadable_json(unreadable),
        "suppressed": suppressed,
        "rekeyed": rekeyed,
        "kept_editions": kept_editions,
        "emptied_works": emptied_works,
        "unfolded_works": unfolded_works,
        "unfoldable": unfoldable,
        "unreadable_hand": unreadable_hand,
        "repaired_documents": repaired_documents,
        "unwritable_documents": unwritable_documents,
        "orphan_documents": orphan_documents.iter().map(orphan_json).collect::<Vec<_>>(),
        "declined_documents": declined_documents.iter().map(declined_json).collect::<Vec<_>>(),
        "stale_documents": stale_documents,
        "moved_positions": moved_positions,
        "lost_positions": lost_positions,
        "moved_notes": moved_notes,
        "dropped_notes": dropped_notes,
        "moved_truth_pages": moved_truth_pages,
        "moved_truth_collisions": moved_truth_collisions,
        "discarded_rows": discarded_rows,
        "uncarried_alignments": uncarried_alignments,
        "series_holding_no_work": series_holding_no_work,
        "merged": merged,
        "spares": spares,
        "unrecognised_kinds": unrecognised_kinds,
        "raised": raised,
        "root_removed_mid_derive": root_removed_mid_derive,
        "marked_missing": marked_missing,
        "found_again": found_again,
        "joined": joined,
        "followed": followed,
        "ranged": ranged,
        "unwritten_alignments": unwritten_alignments,
        "moved_editions": moved_editions,
        "unmoved_editions": unmoved_editions,
    });
    // A second object, as `json!` recurses once per key and one call over
    // every field passes the compiler's recursion limit.
    let copies = serde_json::json!({
        "copy_editions": copy_editions,
        "retired_editions": retired_editions,
        "unretired_editions": unretired_editions,
        "dropped_page_flags": dropped_page_flags,
        "dropped_alignments": dropped_alignments,
    });
    if let (Some(all), serde_json::Value::Object(more)) = (json.as_object_mut(), copies) {
        all.extend(more);
    }
    // Not in the first object, which one more key takes past the same limit.
    json["between_volumes"] = serde_json::json!(between_volumes);
    json["chapters_by_pages"] = serde_json::json!(chapters_by_pages);
    json["chapters_by_hand"] = serde_json::json!(chapters_by_hand);
    json["folded_series"] = serde_json::json!(folded_series);
    json["split_series"] = serde_json::json!(split_series);
    json["titletree_thumbnails"] = serde_json::json!(titletree_thumbnails);
    json["issues"] = serde_json::json!(issues);
    json["waiting_rows"] = serde_json::json!(waiting_rows);
    json["read_through"] = serde_json::json!(read_through);
    json["kept_seed_rule"] = kept_seed_rule
        .as_ref()
        .map_or(serde_json::Value::Null, kept_seed_rule_json);
    json
}

/// [`rules::KeptSeedRule`], field for field: [`derive_report_json`]'s
/// `"kept_seed_rule"`, destructured with no `..` for that function's reason.
fn kept_seed_rule_json(kept: &rules::KeptSeedRule) -> serde_json::Value {
    let rules::KeptSeedRule {
        id,
        position,
        name,
        enabled,
    } = kept;
    serde_json::json!({
        "id": id,
        "position": position,
        "name": name,
        "enabled": enabled,
    })
}

/// What one root's finished scan produced — [`crate::scan_jobs::run`]'s
/// success body, and [`crate::ScanProgress::report`]'s shape once `done` is true.
///
/// **Two nested objects, `"scan"` and `"derive"`, not one flat merge of both
/// structs' fields.** The two reports are two different passes over the
/// library — [`scan::scan_root`]'s walk, then [`fn@derive::derive`]'s
/// structure-building read of what the walk recorded — and nothing here
/// requires them to share a namespace: keeping them apart is what lets a
/// client render "what the walk found" and "what derivation made of it" as
/// the two distinct sections C4 §3's screen actually needs, rather than one
/// caller having to know which of thirty-odd keys came from which pass.
pub(crate) fn finished_scan_json(
    scan_report: &scan::ScanReport,
    derive_report: &derive::DeriveReport,
) -> serde_json::Value {
    serde_json::json!({
        "scan": scan_report_json(scan_report),
        "derive": derive_report_json(derive_report),
    })
}

/// The one query parameter [`start_scan`] recognises by name without
/// implementing — see that function's own doc comment on `?full=` for why a
/// caller who sends it gets a `400` rather than axum silently dropping a key
/// this struct never named.
///
/// **`deny_unknown_fields` too, not only the explicit `full` check below.** The
/// explicit check on `start_scan` catches exactly `?full=`, spelled exactly
/// that way; a typo of that key, or any other key nobody has named yet, would
/// otherwise be dropped silently by `serde_urlencoded` — see [`DryRunQuery`]'s
/// own doc comment for the shape this closes.
#[derive(Debug, Default, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ScanQuery {
    #[serde(default)]
    full: Option<String>,
    /// The library whose page asks, which must hold the directory.
    #[serde(default)]
    library: Option<i64>,
}

/// `POST /api/library/roots/{id}/scan` — start a scan of root `id` in the
/// background and answer immediately, per C4 §3.
///
/// **Refuses a second start against the same root, `409`, rather than
/// queuing it.** [`ServeState::scans`]'s own doc comment states the whole
/// registry's shape; the check and the reservation that follows it happen
/// inside one `Mutex::lock`, so two `POST`s racing for the same root cannot
/// both observe "nothing running" and both start a walk of the same tree.
/// Starting a *different* root's scan while this one runs is unaffected —
/// the registry is keyed by root id, and each root's slot is independent.
///
/// **`202 Accepted`, with the status URL, not the report.** The scan has not
/// finished — usually has barely started — by the time this answers;
/// [`scan_status`] is where a caller polls for progress and, eventually, the
/// finished report.
///
/// `id` is resolved to a [`scan::Root`] before the registry is even touched,
/// so a caller naming a root this library does not hold answers `404`
/// without reserving — and never releasing — a registry slot for an id that
/// will never be scanned.
///
/// **`?full=` is refused, `400`, rather than silently accepted and ignored.**
/// C4 §6's API table lists it, but every scan already walks the whole tree;
/// a parameter accepted and ignored is no better than the silent report C4 §3
/// rules out. An incremental scan is a real feature.
///
/// **`?library=` names the library whose page asks** and must hold the
/// directory, `404` otherwise, as an unlink and Move answer it. The slot names
/// it, or else the directory's one library; a shared directory asked for by
/// none is no library's (overlapping-libraries spec, decisions 27 and 30).
pub(crate) async fn start_scan(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
    query: Result<Query<ScanQuery>, QueryRejection>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let query = match query {
        Ok(Query(query)) => query,
        Err(rejection) => {
            return AdminAnswer::Unusable(format!(
                "the query could not be read: {}",
                rejection.body_text()
            ))
            .into_response();
        }
    };
    if query.full.is_some() {
        return AdminAnswer::Unusable(
            "?full= is not implemented — every scan already walks the whole tree; omit it"
                .to_string(),
        )
        .into_response();
    }

    let lookup_state = Arc::clone(&state);
    let asked = query.library;
    let found = tokio::task::spawn_blocking(move || {
        let conn = lookup_state.library.conn();
        let root = scan::roots(&conn)
            .map_err(AdminAnswer::Failed)?
            .into_iter()
            .find(|r| r.id == id)
            .ok_or(AdminAnswer::MissingDir(id))?;
        match asked {
            Some(library) if !root.libraries.contains(&library) => Err(
                match taiyaku_library::libraries::name_of(&conn, library)
                    .map_err(AdminAnswer::Failed)?
                {
                    Some(name) => {
                        AdminAnswer::NotIn(format!("`{}` is not in {name}", root.path.display()))
                    }
                    None => AdminAnswer::MissingLibrary(library),
                },
            ),
            _ => Ok(root),
        }
    })
    .await;
    let root = match found {
        Ok(Ok(root)) => root,
        Ok(Err(no_answer)) => return no_answer.into_response(),
        Err(why) => return admin_panicked("looking up a directory to scan", &why),
    };

    let library = asked.or(match root.libraries[..] {
        [only] => Some(only),
        _ => None,
    });
    let started = Instant::now();
    if let Err(refused) =
        crate::scan_jobs::reserve(&state, std::slice::from_ref(&root), started, library)
    {
        return AdminAnswer::Refused(refused).into_response();
    }
    crate::scan_jobs::spawn(state, vec![root], started, crate::scan_jobs::Reread::Dir);

    (
        StatusCode::ACCEPTED,
        Json(serde_json::json!({
            "root_id": id,
            "status_url": format!("/api/library/roots/{id}/scan"),
        })),
    )
        .into_response()
}

/// `GET /api/library/roots/{id}/scan` — live progress while a scan of root
/// `id` runs, and its finished report once it does not.
///
/// **`404` only when `id` names no root this library holds — never merely
/// because this process has no registry entry for it.** [`ServeState::scans`]
/// is in-memory and empty after every restart, so it cannot say whether a root
/// exists. [`start_scan`] always resolves `id` to a [`scan::Root`] first; this
/// route does the identical lookup for the identical reason.
///
/// A registry entry, when one exists, always wins over the database for
/// `running`/`elapsed_secs`/`report` — it is the freshest answer this
/// process can give, including for a scan that is still running and so has
/// not yet written anything to `root.last_scan_at`. Absent one, a known root
/// answers `200` with `running: false`, `report: null` and whatever the
/// database itself remembers — which is `null`/`null` for a root that has
/// genuinely never been scanned, exactly as [`root_json`] already renders
/// that same pair for [`list_roots`].
///
/// **`last_scan_at`/`last_scan_status` are read from the database and sent in
/// *every* answer, registry entry or not.** C4 §3's regime line is the one this
/// route exists to feed, and both branches are meant to answer one shape. The
/// registry still wins for the three fields only it can know; the database is
/// the durable answer for the two only it holds, and both are
/// read unconditionally.
///
/// **`elapsed_secs` is sent as fractional seconds**, not truncated to
/// whole ones.
pub(crate) async fn scan_status(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }

    let entry = {
        let scans = state
            .scans
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        scans.get(&id).map(|progress| {
            (
                !progress.done,
                progress.started.elapsed(),
                progress.report.clone(),
            )
        })
    };
    let waiting = crate::scan_jobs::waiting_for_a_lock(&state);

    let lookup_state = Arc::clone(&state);
    let found = tokio::task::spawn_blocking(move || {
        let conn = lookup_state.library.conn();
        conn.query_row(
            "SELECT last_scan_at, last_scan_status FROM root WHERE id = ?1",
            [id],
            |r| {
                Ok((
                    r.get::<_, Option<String>>(0)?,
                    r.get::<_, Option<String>>(1)?,
                ))
            },
        )
        .optional()
        .map_err(|e| AdminAnswer::Failed(format!("reading directory {id}'s scan status: {e}")))
    })
    .await;

    let (last_scan_at, last_scan_status) = match found {
        Ok(Ok(Some(pair))) => pair,
        Ok(Ok(None)) => return AdminAnswer::MissingDir(id).into_response(),
        Ok(Err(no_answer)) => return no_answer.into_response(),
        Err(why) => return admin_panicked("reading a directory's scan status", &why),
    };

    match entry {
        Some((running, elapsed, report)) => Json(serde_json::json!({
            "root_id": id,
            "running": running,
            "elapsed_secs": elapsed.as_secs_f64(),
            "report": report,
            "last_scan_at": last_scan_at,
            "last_scan_status": crate::scan_jobs::status_sent(&waiting, id, last_scan_status),
        }))
        .into_response(),
        None => Json(serde_json::json!({
            "root_id": id,
            "running": false,
            "report": null,
            "last_scan_at": last_scan_at,
            "last_scan_status": last_scan_status,
        }))
        .into_response(),
    }
}

// --- roots: routes -----------------------------------------------------

/// A root, with the scan columns [`scan::Root`] does not carry.
pub(crate) struct RootWithScan {
    pub(crate) root: scan::Root,
    pub(crate) last_scan_at: Option<String>,
    /// As a page is sent it ([`crate::scan_jobs::status_sent`]).
    pub(crate) last_scan_status: Option<String>,
    /// When a cancel, or a start that gave up on a scan that kept ending the
    /// server (O456), paused the directory until a pressed scan covers it.
    pub(crate) paused_at: Option<String>,
}

impl RootWithScan {
    /// The root in [`root_json`]'s shape.
    pub(crate) fn json(&self) -> serde_json::Value {
        root_json(
            &self.root,
            self.last_scan_at.as_deref(),
            self.last_scan_status.as_deref(),
            self.paused_at.as_deref(),
        )
    }
}

/// Every root with the scan columns [`scan::Root`] does not carry, in
/// [`scan::roots`]'s order, `last_scan_status` reading `waiting` for each
/// directory in `waiting` ([`crate::scan_jobs::status_sent`]).
///
/// `scan::Root` carries none of them — see [`root_json`]'s own doc comment —
/// so they are read here, in one extra query rather than one per root.
pub(crate) fn roots_with_last_scan(
    conn: &rusqlite::Connection,
    waiting: &std::collections::HashSet<i64>,
) -> Result<Vec<RootWithScan>, String> {
    type Columns = (Option<String>, Option<String>, Option<String>);
    let roots = scan::roots(conn)?;
    let mut stmt = conn
        .prepare("SELECT id, last_scan_at, last_scan_status, paused_at FROM root")
        .map_err(|e| format!("reading scan status: {e}"))?;
    let mut meta: std::collections::HashMap<i64, Columns> = stmt
        .query_map([], |r| {
            Ok((r.get::<_, i64>(0)?, (r.get(1)?, r.get(2)?, r.get(3)?)))
        })
        .map_err(|e| format!("reading scan status: {e}"))?
        .collect::<Result<_, _>>()
        .map_err(|e| format!("reading scan status: {e}"))?;
    Ok(roots
        .into_iter()
        .map(|root| {
            let (last_scan_at, status, paused_at) = meta.remove(&root.id).unwrap_or_default();
            RootWithScan {
                last_scan_status: crate::scan_jobs::status_sent(waiting, root.id, status),
                root,
                last_scan_at,
                paused_at,
            }
        })
        .collect())
}

pub(crate) fn roots_body(
    conn: &rusqlite::Connection,
    waiting: &std::collections::HashSet<i64>,
) -> Result<serde_json::Value, String> {
    let roots = roots_with_last_scan(conn, waiting)?;
    Ok(serde_json::json!({
        "roots": roots
            .iter()
            .map(RootWithScan::json)
            .collect::<Vec<_>>(),
    }))
}

/// `GET /api/library/roots` — every scan root this library holds, oldest
/// first ([`scan::roots`]'s own order).
pub(crate) async fn list_roots(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let built = tokio::task::spawn_blocking(move || {
        let waiting = crate::scan_jobs::waiting_for_a_lock(&state);
        let conn = state.library.conn();
        roots_body(&conn, &waiting).map_err(AdminAnswer::Failed)
    })
    .await;

    match built {
        Ok(Ok(body)) => Json(body).into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => admin_panicked("listing directories", &why),
    }
}

/// `PATCH /api/library/roots/{id}` — change only the columns `patch` names.
/// 404 when `id` names no root, otherwise 204 — [`patch_rule`]'s own shape:
/// nothing server-derived about a patch, so there is nothing to say beyond
/// "done."
pub(crate) async fn patch_root(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
    Json(body): Json<serde_json::Value>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let patch = match root_patch_from_json(&body) {
        Ok(patch) => patch,
        Err(why) => return AdminAnswer::Unusable(why).into_response(),
    };

    let updated = tokio::task::spawn_blocking(move || {
        let conn = state.library.conn();
        match scan::update_root(&conn, id, &patch) {
            Ok(true) => Ok(()),
            Ok(false) => Err(AdminAnswer::MissingDir(id)),
            Err(why) => Err(AdminAnswer::Failed(why)),
        }
    })
    .await;

    match updated {
        Ok(Ok(())) => StatusCode::NO_CONTENT.into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => admin_panicked("patching a directory", &why),
    }
}

/// The one query parameter [`delete_root`] and
/// `libraries_api::delete_library` read — see [`delete_root`]'s own doc comment
/// for what it changes.
///
/// **`deny_unknown_fields`.** Without it, `serde_urlencoded` drops any key this
/// struct does not name rather than refusing the request, so with `dry_run`
/// defaulting to `false`, `?dryrun=true` or `?dryRun=true` — either one key off
/// from the one this struct actually reads — would answer `200 OK` and run the
/// real, committed removal: works, positions and notes gone, on the one route
/// C4 §2 calls "the most destructive action in the product." [`ScanQuery`], the
/// other query-parameter struct, gets the same attribute for the same reason,
/// on a route that is merely wrong when misspelled rather than destructive.
#[derive(Debug, Default, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct DryRunQuery {
    #[serde(default)]
    pub(crate) dry_run: bool,
}

/// `DELETE /api/library/roots/{id}` — remove a root, every work that lived
/// entirely under it, and re-derive; or, with `?dry_run=true`, find out what
/// that would cost without doing any of it.
///
/// **C4 §2 calls this "the most destructive action in the product, and it
/// does not look like it," and requires the counts stated before it acts.**
/// A plain `DELETE` cannot show a caller anything before removing —
/// [`scan::remove_root`] commits — so this route answers the identical body
/// shape (`{"removed": {…}, "dry_run": …}`) for two different requests: a
/// `?dry_run=true` call runs [`scan::removal_cost`], which rolls its own
/// transaction back rather than committing, so a client can render "this
/// removes 412 works, 3 positions and 27 notes" and let a person decide
/// before ever sending the second request that actually removes anything.
///
/// This is one of three shapes — a `GET` that costs, a `?dry_run=`, or a
/// two-step confirm — chosen over a separate route, and over a server-held
/// confirmation token because nothing else in this server keeps that kind of
/// short-lived state between requests; a query parameter on the same route
/// needs neither.
///
/// **The counts a real removal answers with are [`scan::remove_root`]'s own
/// return value, never a second count taken after the fact.** `apply_removal`
/// (`scan.rs`) counts before it deletes, inside the one transaction that
/// also does the deleting, so `remove_root`'s `Removal` already *is* "the
/// counts from before anything was removed" — recomputing them afterward,
/// once the rows are gone, would answer zero for exactly the numbers this
/// route exists to state honestly.
///
/// **`id` is checked for existence before either store call**, and
/// [`root_exists`]'s own doc comment says why: neither `removal_cost` nor
/// `remove_root` reports "no such root" on its own.
///
/// **A removal that leaves an account with no library goes ahead**, and its
/// body names those accounts (`left_with_no_library`), for the dry run as for
/// the removal.
///
/// **A removal is refused, 409, while a scan of a directory it touches is
/// reserved** ([`scan::removal_touches`]), for the dry run and the removal alike,
/// in [`crate::scan_jobs::removal_waits_for`]'s words. The registry is asked when
/// the request arrives, and a scan can be reserved after that and before the
/// removal commits; holding the registry's lock across a removal's derive
/// would stall every status read. For this directory, [`crate::scan_jobs::run`]
/// covers that window by reading it again under the job lock; the comment at
/// the check says what covers a directory around or inside it.
///
/// **That does not reach a walk already past its re-read when the removal
/// commits**, since the removal takes no job lock and commits on a connection
/// of its own. [`scan::scan_root`] holds that case: it records a walk only
/// where, under its write lock, the directory's id still names the path it
/// walked, and its status write asks the same. A walk whose directory went, or
/// whose id another directory took, records nothing, and the route has cleared
/// the directory's registry slot, so [`crate::scan_jobs::finish_reservation`]
/// drops whatever the scan reports.
///
/// Takes its connection from `working`, not `conn`: both `removal_cost` and
/// `remove_root` derive, and a derive held on the shared connection stalls
/// every other request for as long as it takes.
///
/// **The body also carries a `"derive"` key, [`derive_report_json`] over
/// whichever [`derive::DeriveReport`] `removal_cost`/`remove_root`
/// returned alongside their `Removal`.** A removal's own re-derive can find
/// things — an unreadable hand document among them — and this key is how they
/// reach a caller. The shape matches [`finished_scan_json`]'s own
/// `"scan"`/`"derive"` pair rather than inventing a second one.
pub(crate) async fn delete_root(
    State(state): State<Arc<ServeState>>,
    Extension(principal): Extension<Principal>,
    extensions: axum::http::Extensions,
    AxPath(id): AxPath<i64>,
    Query(query): Query<DryRunQuery>,
) -> Response {
    if let Some(refusal) = crate::session::administering_or_forbidden(&principal, &extensions) {
        return refusal;
    }
    let dry_run = query.dry_run;

    let scans_state = Arc::clone(&state);
    let removed = tokio::task::spawn_blocking(move || {
        let working = state.library.working().map_err(AdminAnswer::Failed)?;
        let all = scan::roots(&working).map_err(AdminAnswer::Failed)?;
        if !all.iter().any(|root| root.id == id) {
            return Err(AdminAnswer::MissingDir(id));
        }
        // A scan reserved after this check: of a directory around this one,
        // its walk skipped this one, and `forget_unseen` leaves the rows handed
        // back under it alone; of one nested in it, rows handed in after its
        // walk read what it held make its `record` hit `UNIQUE (root_id,
        // rel_path)`, so that scan fails, records nothing, and a retry works.
        if let Some(scanning) =
            crate::scan_jobs::a_scan_reserved_on(&state, &scan::removal_touches(&all, &[id]))
        {
            return Err(AdminAnswer::Refused(crate::scan_jobs::removal_waits_for(
                scanning,
                "the directory",
            )));
        }
        // Held through the removal's derive and the derive after its commit
        // (O51).
        let Some(lease) = state
            .library
            .derive_lease(taiyaku_library::lease::Wait::No)
            .map_err(AdminAnswer::Failed)?
        else {
            return Err(AdminAnswer::Refused(crate::library_job::waits_for_the_job(
                "remove the directory",
            )));
        };
        let removed = lease.holding(|| {
            if dry_run {
                scan::removal_cost(&working, id).map_err(AdminAnswer::Failed)
            } else {
                scan::remove_root(&working, id).map_err(AdminAnswer::Failed)
            }
        });
        // Whatever the removal answers: one that commits and then fails its
        // reconcile derive has still taken the directory's works away.
        if !dry_run {
            crate::registry::refresh_before_a_route_answers(&state, working);
            // As [`crate::curation::deriving_holding`] does: a directory gone
            // changes which copies a set shows or holds.
            if removed.is_ok() {
                crate::fingerprint_pass::kick(&state);
            }
        }
        removed
    })
    .await;

    // `root.id` is `INTEGER PRIMARY KEY` with no `AUTOINCREMENT`, so SQLite
    // reissues a freed id to the next `add_root`. A stale `state.scans` entry
    // left under that id would then answer for a root it was never scanning —
    // `scan_status` returning the *deleted* root's old report, or `start_scan`
    // refusing the new root as "already running" — so a real (non-`dry_run`)
    // removal that answers `Ok` clears the slot here. A dry run leaves nothing
    // to invalidate. A removal that commits and then fails its reconcile derive
    // answers an error with the root gone and the slot left.
    if !dry_run && matches!(&removed, Ok(Ok(_))) {
        scans_state
            .scans
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&id);
    }

    match removed {
        Ok(Ok((removal, derived))) => Json(serde_json::json!({
            "removed": removal_json(&removal),
            "derive": derive_report_json(&derived),
            "dry_run": dry_run,
        }))
        .into_response(),
        Ok(Err(no_answer)) => no_answer.into_response(),
        Err(why) => admin_panicked("removing a directory", &why),
    }
}

#[cfg(test)]
mod tests;
