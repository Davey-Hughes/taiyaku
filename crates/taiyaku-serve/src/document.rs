//! Authorized first paint at the web fallback. The worker only renders the
//! same display answers that Rust permits the signed-in browser to read.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::Query;
use axum::http::{Extensions, HeaderMap, HeaderValue, Method, Uri, header};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use taiyaku_library::arrangement;
use taiyaku_library::browse::{self, Scope};
use tokio::sync::oneshot;
use tokio::time::{Instant, timeout_at};

use crate::web_renderer::WebRenderer;
use crate::{
    ServeState, about, auth, backup_api, config_api, curation, libraries_api, library_api,
    library_arrangement, scan_feed, scan_jobs, session, users_api,
};

pub(crate) const BUDGET: Duration = Duration::from_millis(150);
const MAX_LIBRARY_ID: i64 = (1 << 53) - 1;
const DISPLAY_COOKIE: &str = "taiyaku_display";
/// The most collapsed sidebar groups, over every account, the cookie may
/// name; the browser's store keeps any more, which open on the first page and
/// close on hydration (`web/src/documentPreferences.ts`).
const MAX_COLLAPSED_GROUPS: usize = 64;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "mirrors the boolean flags in the taiyaku_display v2 JSON cookie"
)]
pub(crate) struct DocumentPresentation {
    #[serde(skip_serializing)]
    version: u8,
    #[serde(skip_serializing)]
    origin: String,
    cover_size: u16,
    series_and_books: Grouping,
    #[serde(default)]
    show_full_grid_titles: bool,
    continue_strip: ContinueStrip,
    #[serde(default = "reading_progress_default")]
    reading_progress: bool,
    panel: Panel,
    always_show_aligned: bool,
    layout: Layout,
    edition_selector: bool,
    theme: Theme,
    locale: String,
    /// Each account's collapsed sidebar groups, by account id. Only drawn:
    /// an id no group of the account holds collapses nothing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    collapsed_groups: Option<BTreeMap<i64, Vec<i64>>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Layout {
    Grid,
    Table,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Grouping {
    Together,
    Apart,
}

/// The strip's three states. A boolean reads as Progress or Off, so cookies
/// from clients that store the strip as on or off still parse.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub(crate) enum ContinueStrip {
    Off,
    Covers,
    Progress,
}

impl<'de> Deserialize<'de> for ContinueStrip {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Stored {
            Flag(bool),
            Word(Word),
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "kebab-case")]
        enum Word {
            Off,
            Covers,
            Progress,
        }
        Ok(match Stored::deserialize(deserializer)? {
            Stored::Flag(true) | Stored::Word(Word::Progress) => Self::Progress,
            Stored::Flag(false) | Stored::Word(Word::Off) => Self::Off,
            Stored::Word(Word::Covers) => Self::Covers,
        })
    }
}

const fn reading_progress_default() -> bool {
    true
}

/// `on-select` is a value a browser may still hold. It reads as `Button`, as
/// `panelOf` in `browseModule.ts` reads it: refused, it would take the whole
/// display slice with it.
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Panel {
    Off,
    #[serde(alias = "on-select")]
    Button,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Theme {
    System,
    Paper,
    Ink,
}

impl DocumentPresentation {
    pub(crate) fn from_cookie(headers: &HeaderMap) -> Option<Self> {
        let mut mirrors = headers
            .get_all(header::COOKIE)
            .iter()
            .filter_map(|header| header.to_str().ok())
            .flat_map(|header| header.split(';'))
            .filter_map(|part| part.trim().split_once('='))
            .filter_map(|(name, value)| (name == DISPLAY_COOKIE).then_some(value));
        let value = mirrors.next()?;
        if value.len() > 768 || mirrors.next().is_some() {
            return None;
        }
        let bytes = URL_SAFE_NO_PAD.decode(value).ok()?;
        let prefs: Self = serde_json::from_slice(&bytes).ok()?;
        (prefs.version == 2
            && (96..=240).contains(&prefs.cover_size)
            && (prefs.cover_size <= 144 || prefs.cover_size.is_multiple_of(2))
            && valid_locale(&prefs.locale)
            && prefs.collapsed_groups.as_ref().is_none_or(|groups| {
                groups.values().map(Vec::len).sum::<usize>() <= MAX_COLLAPSED_GROUPS
            }))
        .then_some(prefs)
    }
}

// The browser sends a language with optional script and region, the
// fields shared by Intl.Locale and both collators.
fn valid_locale(locale: &str) -> bool {
    let alpha = |text: &str| text.bytes().all(|byte| byte.is_ascii_alphabetic());
    let mut parts = locale.split('-');
    let language = parts.next().unwrap_or_default();
    if !matches!(language.len(), 2..=3 | 5..=8) || !alpha(language) {
        return false;
    }
    let mut region = parts.next();
    if region.is_some_and(|text| text.len() == 4 && alpha(text)) {
        region = parts.next();
    }
    region.is_none_or(|text| {
        (text.len() == 2 && alpha(text))
            || (text.len() == 3 && text.bytes().all(|byte| byte.is_ascii_digit()))
    }) && parts.next().is_none()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum DocumentRoute {
    Library {
        library: Option<i64>,
        group: Option<i64>,
        chip: LibraryChip,
    },
    Series {
        id: i64,
        library: Option<i64>,
        group: Option<i64>,
    },
    WorkCuration {
        slug: String,
    },
    Proposals,
    Account,
    About,
    ConfigLibraries,
    ConfigRules,
    ConfigUsers,
    ConfigBackup,
    ConfigSplitEditions,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum LibraryChip {
    All,
    Multi,
    Unread,
}

fn percent_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = bytes.get(i + 1..i + 3)?;
            if !hex.iter().all(u8::is_ascii_hexdigit) {
                return None;
            }
            let hex_str = std::str::from_utf8(hex).ok()?;
            out.push(u8::from_str_radix(hex_str, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn parse_positive_id(value: &str) -> Option<i64> {
    if value.is_empty() || value.starts_with('0') || !value.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let id = value.parse().ok()?;
    (id > 0 && id <= MAX_LIBRARY_ID).then_some(id)
}

fn parse_query(uri: &Uri) -> Option<Vec<(String, String)>> {
    // The browser uses URLSearchParams.get, including when the first
    // matching value is empty. Query's form decoder also decodes names.
    Query::<Vec<(String, String)>>::try_from_uri(uri)
        .ok()
        .map(|Query(params)| params)
}

fn first_param<'a>(params: &'a [(String, String)], key: &str) -> Option<&'a str> {
    params
        .iter()
        .find_map(|(name, value)| (name == key).then_some(value.as_str()))
}

#[expect(
    clippy::option_option,
    reason = "outer None rejects an invalid id query; inner None means no filter"
)]
fn parse_id_query(params: &[(String, String)], key: &str) -> Option<Option<i64>> {
    match first_param(params, key) {
        Some(value) => parse_positive_id(value).map(Some),
        None => Some(None),
    }
}

/// The `library` and `group` a library or series address narrows by. The
/// API refuses the two together (`library_api::scope_of`), so such an
/// address is refused here as an invalid id is.
fn parse_narrow_query(params: &[(String, String)]) -> Option<(Option<i64>, Option<i64>)> {
    match (
        parse_id_query(params, "library")?,
        parse_id_query(params, "group")?,
    ) {
        (Some(_), Some(_)) => None,
        narrow => Some(narrow),
    }
}

/// The scope an address's narrowing reads, as `library_api::scope_of` builds
/// it; `parse_narrow_query` has refused an address carrying both keys.
fn scope_of(principal: &auth::Principal, library: Option<i64>, group: Option<i64>) -> Scope {
    match group {
        Some(id) => Scope::Group {
            owner: principal.user_id,
            id,
        },
        None => library.into(),
    }
}

impl DocumentRoute {
    pub(crate) fn from_uri(uri: &Uri) -> Option<Self> {
        match uri.path() {
            "/" => {
                let params = parse_query(uri)?;
                if first_param(&params, "q").is_some_and(|q| !q.is_empty()) {
                    return None;
                }
                let (library, group) = parse_narrow_query(&params)?;
                let chip = match first_param(&params, "show") {
                    Some("multi") => LibraryChip::Multi,
                    Some("unread") => LibraryChip::Unread,
                    _ => LibraryChip::All,
                };
                Some(Self::Library {
                    library,
                    group,
                    chip,
                })
            }
            "/proposals" => Some(Self::Proposals),
            "/account" => Some(Self::Account),
            "/about" => Some(Self::About),
            "/config/libraries" => Some(Self::ConfigLibraries),
            "/config/rules" => Some(Self::ConfigRules),
            "/config/users" => Some(Self::ConfigUsers),
            "/config/backup" => Some(Self::ConfigBackup),
            "/config/split-editions" => Some(Self::ConfigSplitEditions),
            path => {
                if let Some(raw_id) = path.strip_prefix("/series/") {
                    let id = parse_positive_id(raw_id)?;
                    let params = parse_query(uri)?;
                    let (library, group) = parse_narrow_query(&params)?;
                    return Some(Self::Series { id, library, group });
                }
                let raw_slug = path.strip_prefix("/works/")?;
                if raw_slug.is_empty() || raw_slug.contains('/') {
                    return None;
                }
                let slug = percent_decode(raw_slug)?;
                (!slug.is_empty()).then_some(Self::WorkCuration { slug })
            }
        }
    }

    pub(crate) fn css_route(&self) -> &'static str {
        match self {
            Self::Library { .. } => "library",
            Self::Series { .. } => "series",
            Self::WorkCuration { .. } => "work-curation",
            Self::Proposals => "proposals",
            Self::Account => "account",
            Self::About => "about",
            Self::ConfigLibraries => "config-libraries",
            Self::ConfigRules => "config-rules",
            Self::ConfigUsers => "config-users",
            Self::ConfigBackup => "config-backup",
            Self::ConfigSplitEditions => "config-split-editions",
        }
    }

    pub(crate) fn is_admin_only(&self) -> bool {
        matches!(
            self,
            Self::WorkCuration { .. }
                | Self::Proposals
                | Self::ConfigLibraries
                | Self::ConfigRules
                | Self::ConfigUsers
                | Self::ConfigBackup
                | Self::ConfigSplitEditions
        )
    }

    fn from_request(method: &Method, uri: &Uri, headers: &HeaderMap) -> Option<Self> {
        if method != Method::GET
            || headers.contains_key(header::RANGE)
            || headers
                .get("sec-fetch-dest")
                .is_some_and(|dest| dest != "document")
            || !headers.get_all(header::ACCEPT).iter().any(accepts_html)
        {
            return None;
        }
        Self::from_uri(uri)
    }
}

fn accepts_html(value: &HeaderValue) -> bool {
    value.to_str().is_ok_and(|value| {
        value.split(',').any(|media_range| {
            let mut parts = media_range.trim().split(';');
            parts
                .next()
                .is_some_and(|media| media.trim().eq_ignore_ascii_case("text/html"))
                && parts
                    .filter_map(|part| part.trim().split_once('='))
                    .find(|(name, _)| name.trim().eq_ignore_ascii_case("q"))
                    .is_none_or(|(_, quality)| quality.trim().parse::<f32>().is_ok_and(|q| q > 0.0))
        })
    })
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DocumentStart {
    version: u8,
    url: String,
    account: Value,
    status: Value,
    about: Value,
    presentation: DocumentPresentation,
    #[serde(skip_serializing_if = "Option::is_none")]
    scans: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    open_proposals: Option<Value>,
    #[serde(flatten)]
    page: PageStart,
}

#[derive(Serialize)]
#[serde(
    tag = "page",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
enum PageStart {
    Library {
        library: Option<i64>,
        group: Option<i64>,
        grid: Value,
        home: Value,
    },
    Series {
        series_id: i64,
        library: Option<i64>,
        group: Option<i64>,
        series: Value,
    },
    WorkCuration {
        slug: String,
        curation: Value,
    },
    Proposals {
        proposals: Value,
    },
    Account {
        keys: Vec<Value>,
        sessions: Vec<Value>,
        arrangement: Value,
        catalog_origin: String,
    },
    About {
        catalog_origin: String,
    },
    ConfigLibraries {
        libraries: Vec<Value>,
    },
    ConfigRules {
        rules: Value,
        roots: Value,
        accepted_proposals: Value,
    },
    ConfigUsers {
        users: Value,
        libraries: Vec<Value>,
    },
    ConfigBackup {
        backups: Value,
    },
    ConfigSplitEditions {
        split_editions: Value,
    },
}

#[expect(
    clippy::similar_names,
    reason = "rendered is what the renderer rendered"
)]
pub(crate) async fn render(
    renderer: &Arc<WebRenderer>,
    state: Arc<ServeState>,
    method: &Method,
    uri: &Uri,
    headers: &HeaderMap,
    extensions: &Extensions,
    budget: Duration,
) -> (Option<String>, Option<HeaderValue>) {
    let (Some(route), Some(token)) = (
        DocumentRoute::from_request(method, uri, headers),
        session::token_of(headers),
    ) else {
        return (None, None);
    };
    let Some(presentation) = DocumentPresentation::from_cookie(headers) else {
        return (None, None);
    };
    let Some(origin) = session::effective_origin(&state.auth, extensions, headers, uri) else {
        return (None, None);
    };
    if presentation.origin != origin {
        return (None, None);
    }
    let Some(slot) = renderer.try_reserve() else {
        return (None, None);
    };
    let css_route = route.css_route();
    let deadline = Instant::now() + budget;
    let url = match uri.query().filter(|q| !q.is_empty()) {
        Some(query) => format!("{}?{query}", uri.path()),
        None => uri.path().to_owned(),
    };
    let (renew, mut renewed) = oneshot::channel();
    let snapshot_renderer = Arc::clone(renderer);
    // Blocking reads may finish after this request has fallen back. They own
    // admission until they stop, even if the caller drops the request.
    let mut work = tokio::task::spawn_blocking(move || {
        if Instant::now() >= deadline {
            return None;
        }
        // The route predicate admits only GET, for which the cookie guard
        // needs neither an Origin nor a Host.
        let session::FromCookie::Resolved { principal, slid } =
            session::from_cookie(&state, &token, &Method::GET, None, None)
        else {
            return None;
        };
        let _ = renew.send(session::renewed_cookie(
            &token,
            state.auth.secure_cookies,
            slid,
        ));
        if Instant::now() >= deadline {
            return None;
        }
        let mut extensions = Extensions::new();
        extensions.insert(principal);
        extensions.insert(auth::By::Cookie);
        let library_chip = match &route {
            DocumentRoute::Library { chip, .. } => Some(*chip),
            _ => None,
        };
        let start = snapshot(
            &state,
            url,
            route,
            presentation,
            &extensions,
            &token,
            origin,
        )?;
        let title_css = match (&start.page, library_chip) {
            (PageStart::Library { grid, home, .. }, Some(chip)) => {
                let continuing = home["continuing"]
                    .as_array()
                    .filter(|_| start.presentation.continue_strip != ContinueStrip::Off)
                    .into_iter()
                    .flatten()
                    .filter_map(|work| work["title"].as_str());
                snapshot_renderer.title_css(grid_titles(grid, chip).chain(continuing))?
            }
            (PageStart::Series { series, .. }, _) => {
                let series_title = series["series"]["title"].as_str().into_iter();
                let work_titles = series["works"]
                    .as_array()
                    .filter(|_| start.presentation.layout == Layout::Grid)
                    .into_iter()
                    .flatten()
                    .filter_map(|work| work["title"].as_str());
                snapshot_renderer.title_css(series_title.chain(work_titles))?
            }
            _ => Vec::new(),
        };
        let seed = serde_json::to_string(&start).ok()?;
        Some((slot, seed, title_css))
    });
    let ready = timeout_at(deadline, &mut work).await;
    let cookie = renewed.try_recv().ok().flatten();
    let Ok(Ok(Some((slot, mut seed, title_css)))) = ready else {
        // This only stops jobs that have not started; running ones still
        // hold the slot captured by their closure.
        work.abort();
        return (None, cookie);
    };
    let Some(css) = renderer.css(css_route) else {
        return (None, cookie);
    };
    let Ok(rendered) = slot.render(seed.as_bytes(), deadline).await else {
        return (None, cookie);
    };
    if let Some(order) = rendered.title_order {
        let Ok(order) = serde_json::to_string(&order) else {
            return (None, cookie);
        };
        // Append to our serialized object without decoding the catalog again.
        seed.pop();
        seed.push_str(",\"titleOrder\":");
        seed.push_str(&order);
        seed.push('}');
    }
    let html = assemble(
        &renderer.template(&title_css),
        renderer.theme_version(),
        css,
        &rendered.html,
        &seed,
        deadline,
    );
    (html, cookie)
}

fn snapshot(
    state: &ServeState,
    url: String,
    route: DocumentRoute,
    presentation: DocumentPresentation,
    extensions: &Extensions,
    token: &str,
    origin: String,
) -> Option<DocumentStart> {
    let principal = extensions.get::<auth::Principal>()?;
    let administers = session::administers(extensions);
    if route.is_admin_only() && !administers {
        return None;
    }
    if matches!(route, DocumentRoute::Account)
        && session::refuse_a_device_credential(extensions).is_some()
    {
        return None;
    }
    let backups = if matches!(route, DocumentRoute::ConfigBackup) {
        Some(backup_api::backups_body(state)?.ok()?)
    } else {
        None
    };
    // A scan that commits as the grid or list is read must still be
    // observable by the first live poll.
    let mut scans = (administers
        || matches!(
            route,
            DocumentRoute::Library { .. }
                | DocumentRoute::ConfigLibraries
                | DocumentRoute::Proposals
                | DocumentRoute::WorkCuration { .. }
        ))
    .then(|| scan_feed::feed_body(state, extensions));
    let waiting = matches!(
        route,
        DocumentRoute::ConfigLibraries | DocumentRoute::ConfigRules | DocumentRoute::ConfigUsers
    )
    .then(|| scan_jobs::waiting_for_a_lock(state));
    let conn = state.library.read();
    let _snapshot = taiyaku_library::one_snapshot(&conn).ok()?;
    let is_proposals = matches!(route, DocumentRoute::Proposals);
    let page = match route {
        DocumentRoute::Library {
            library,
            group,
            chip,
        } => {
            let scope = scope_of(principal, library, group);
            // A library or group this caller has no scope in gets the plain
            // page, not a seed of the empty lists the API answers for it.
            let seen = match scope {
                Scope::All => true,
                Scope::Library(id) => browse::library_scope(&conn, &principal.access, id)
                    .ok()?
                    .is_some(),
                Scope::Group { owner, id } => {
                    browse::group_scope(&conn, &principal.access, owner, id)
                        .ok()?
                        .is_some()
                }
            };
            if !seen {
                return None;
            }
            let grid = library_api::grid_body(&conn, principal, scope).ok()?;
            let pre = scans.as_mut()?;
            if grid_titles(&grid, chip).next().is_none() {
                // Draw the current activity, but let the next poll detect any
                // writes or completions that overtook the catalog snapshot.
                let mut active = scan_feed::feed_body(state, extensions);
                active["ended"] = pre["ended"].take();
                active["written"] = pre["written"].take();
                *pre = active;
            }
            PageStart::Library {
                library,
                group,
                grid,
                home: library_api::home_body(&conn, principal, scope).ok()?,
            }
        }
        DocumentRoute::Series { id, library, group } => {
            let scope = scope_of(principal, library, group);
            let series =
                library_api::one_series_body(&conn, principal, administers, id, scope).ok()??;
            PageStart::Series {
                series_id: id,
                library,
                group,
                series,
            }
        }
        DocumentRoute::WorkCuration { slug } => {
            let curation = library_api::work_curation_body(&conn, principal, &slug).ok()??;
            PageStart::WorkCuration { slug, curation }
        }
        DocumentRoute::Proposals => PageStart::Proposals {
            proposals: curation::list_body(&conn, Some("open"), None, 1.0).ok()?,
        },
        DocumentRoute::Account => PageStart::Account {
            keys: session::keys_body(&conn, &state.auth, principal).ok()?,
            sessions: session::document_sessions_body(&conn, &state.auth, principal, token).ok()?,
            arrangement: library_arrangement::body(
                &arrangement::current(&conn, &principal.access, principal.user_id).ok()?,
            ),
            catalog_origin: origin,
        },
        DocumentRoute::About => PageStart::About {
            catalog_origin: origin,
        },
        DocumentRoute::ConfigLibraries => PageStart::ConfigLibraries {
            libraries: libraries_api::libraries_json(&conn, waiting.as_ref()?).ok()?,
        },
        DocumentRoute::ConfigRules => PageStart::ConfigRules {
            rules: config_api::rules_body(&conn).ok()?,
            roots: config_api::roots_body(&conn, waiting.as_ref()?).ok()?,
            accepted_proposals: curation::list_body(&conn, Some("accepted"), None, 0.0).ok()?,
        },
        DocumentRoute::ConfigUsers => PageStart::ConfigUsers {
            users: users_api::document_users_body(&conn, &state.auth, Some(token)).ok()?,
            libraries: libraries_api::libraries_json(&conn, waiting.as_ref()?).ok()?,
        },
        DocumentRoute::ConfigBackup => PageStart::ConfigBackup { backups: backups? },
        DocumentRoute::ConfigSplitEditions => PageStart::ConfigSplitEditions {
            split_editions: libraries_api::split_editions_body(&conn).ok()?,
        },
    };
    let open_proposals = if administers && !is_proposals {
        Some(curation::list_body(&conn, Some("open"), None, 1.0).ok()?)
    } else {
        None
    };
    let status = library_api::status_body(&conn, principal).ok()?;
    Some(DocumentStart {
        version: 1,
        url,
        account: session::me_body(&state.auth, principal),
        status,
        about: about::current_about(),
        presentation,
        scans,
        open_proposals,
        page,
    })
}

fn grid_titles(grid: &Value, chip: LibraryChip) -> impl Iterator<Item = &str> {
    // The grid seed includes the tiles hidden by Library's tileMatchesChip.
    let series = grid["series"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(move |card| match chip {
            LibraryChip::All => true,
            LibraryChip::Multi => card["editions"].as_u64() > card["works"].as_u64(),
            LibraryChip::Unread => card["unread"] == card["works"],
        });
    let unfiled = grid["unfiled"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(move |card| match chip {
            LibraryChip::All => true,
            LibraryChip::Multi => card["editions"]
                .as_array()
                .is_some_and(|editions| editions.len() > 1),
            LibraryChip::Unread => card["unread"] == true,
        });
    series
        .chain(unfiled)
        .filter_map(|card| card["title"].as_str())
}

fn assemble(
    template: &str,
    theme_version: &str,
    css: &[String],
    markup: &str,
    seed: &str,
    deadline: Instant,
) -> Option<String> {
    if Instant::now() >= deadline {
        return None;
    }
    let (head, rest) = template.split_once("</head>")?;
    let (before_theme, after_theme) = head.split_once(r#"<script src="/theme.js"></script>"#)?;
    let (before, after) = rest.split_once(r#"<div id="root"></div>"#)?;
    let mut html = String::with_capacity(template.len() + markup.len() + seed.len());
    html.push_str(before_theme);
    // The early guard must not reuse a returning browser's unversioned script.
    write!(
        html,
        r#"<script src="/theme.js?v={theme_version}"></script>"#
    )
    .ok()?;
    html.push_str(after_theme);
    for file in css {
        write!(html, r#"<link rel="stylesheet" href="/{file}">"#).ok()?;
    }
    html.push_str("</head>");
    html.push_str(before);
    html.push_str(r#"<div id="root" data-protected-document>"#);
    html.push_str(markup);
    html.push_str(r#"</div><script id="document-start" type="application/json">"#);
    // A script element's contents are raw text even with an inert MIME type.
    let mut chunks = seed.split('<');
    html.push_str(chunks.next()?);
    for chunk in chunks {
        html.push_str(r"\u003c");
        html.push_str(chunk);
    }
    html.push_str("</script>");
    html.push_str(after);
    (Instant::now() < deadline).then_some(html)
}

#[cfg(all(test, unix))]
mod tests;
