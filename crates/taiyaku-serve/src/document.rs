//! Authorized first paint at the web fallback. The worker only renders the
//! same display answers that Rust permits the signed-in browser to read.

use std::fmt::Write as _;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::Query;
use axum::http::{Extensions, HeaderMap, HeaderValue, Method, Uri, header};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::oneshot;
use tokio::time::{Instant, timeout_at};

use crate::web_renderer::WebRenderer;
use crate::{ServeState, about, auth, libraries_api, library_api, scan_feed, scan_jobs, session};

pub(crate) const BUDGET: Duration = Duration::from_millis(150);
const MAX_LIBRARY_ID: i64 = (1 << 53) - 1;
const DISPLAY_COOKIE: &str = "taiyaku_display";

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct DocumentPresentation {
    #[serde(skip_serializing)]
    version: u8,
    #[serde(skip_serializing)]
    origin: String,
    cover_size: u16,
    series_and_books: Grouping,
    #[serde(default)]
    show_full_grid_titles: bool,
    continue_strip: bool,
    panel: Panel,
    always_show_aligned: bool,
    theme: Theme,
    locale: String,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Grouping {
    Together,
    Apart,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum Panel {
    Off,
    Button,
    OnSelect,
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
        (prefs.version == 1
            && (96..=240).contains(&prefs.cover_size)
            && (prefs.cover_size <= 144 || prefs.cover_size.is_multiple_of(2))
            && valid_locale(&prefs.locale))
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
        chip: LibraryChip,
    },
    Series {
        id: i64,
        library: Option<i64>,
    },
    WorkCuration {
        slug: String,
    },
    Account,
    ConfigLibraries,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum LibraryChip {
    All,
    Multi,
    Unread,
}

struct ParsedQuery {
    params: Vec<(String, String)>,
    library: Option<i64>,
}

fn query_with_library(uri: &Uri) -> Option<ParsedQuery> {
    // The browser uses URLSearchParams.get, including when the first
    // matching value is empty. Query's form decoder also decodes names.
    let Query(params) = Query::<Vec<(String, String)>>::try_from_uri(uri).ok()?;
    let library = match params
        .iter()
        .find_map(|(name, value)| (name == "library").then_some(value.as_str()))
    {
        None => None,
        Some(value) => {
            if value.is_empty()
                || value.starts_with('0')
                || !value.bytes().all(|b| b.is_ascii_digit())
            {
                return None;
            }
            let id: i64 = value.parse().ok()?;
            if id > MAX_LIBRARY_ID {
                return None;
            }
            Some(id)
        }
    };
    Some(ParsedQuery { params, library })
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

impl DocumentRoute {
    fn css_route(&self) -> &'static str {
        match self {
            Self::Library { .. } | Self::Series { .. } | Self::WorkCuration { .. } => "library",
            Self::Account => "account",
            Self::ConfigLibraries => "config-libraries",
        }
    }

    pub(crate) fn from_uri(uri: &Uri) -> Option<Self> {
        let path = uri.path();
        if let Some(raw_id) = path.strip_prefix("/series/") {
            if raw_id.is_empty() || !raw_id.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let id: i64 = raw_id.parse().ok()?;
            if id > MAX_LIBRARY_ID {
                return None;
            }
            let ParsedQuery { library, .. } = query_with_library(uri)?;
            return Some(Self::Series { id, library });
        }
        if let Some(raw_slug) = path.strip_prefix("/works/") {
            if raw_slug.is_empty() || raw_slug.contains('/') {
                return None;
            }
            let slug = percent_decode(raw_slug)?;
            return (!slug.is_empty()).then_some(Self::WorkCuration { slug });
        }
        match path {
            "/account" => return Some(Self::Account),
            "/config/libraries" => return Some(Self::ConfigLibraries),
            "/" => {}
            _ => return None,
        }
        let ParsedQuery { params, library } = query_with_library(uri)?;
        let first = |key: &str| {
            params
                .iter()
                .find_map(|(name, value)| (name == key).then_some(value.as_str()))
        };
        if first("q").is_some_and(|q| !q.is_empty()) {
            return None;
        }
        let chip = match first("show") {
            Some("multi") => LibraryChip::Multi,
            Some("unread") => LibraryChip::Unread,
            _ => LibraryChip::All,
        };
        Some(Self::Library { library, chip })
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
struct DocumentStart {
    version: u8,
    url: String,
    account: Value,
    status: Value,
    about: Value,
    presentation: DocumentPresentation,
    #[serde(flatten)]
    page: PageStart,
}

#[derive(Serialize)]
#[serde(tag = "page", rename_all = "kebab-case")]
enum PageStart {
    Library {
        library: Option<i64>,
        grid: Value,
        home: Value,
        scans: Value,
    },
    Series {
        id: i64,
        library: Option<i64>,
        series: Value,
        works: Value,
        scans: Value,
    },
    #[serde(rename = "workCuration")]
    WorkCuration {
        slug: String,
        curation: Value,
        scans: Value,
    },
    Account {
        keys: Vec<Value>,
        sessions: Vec<Value>,
        #[serde(rename = "catalogOrigin")]
        catalog_origin: String,
    },
    #[serde(rename = "configLibraries")]
    ConfigLibraries { libraries: Vec<Value>, scans: Value },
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
                    .filter(|_| start.presentation.continue_strip)
                    .into_iter()
                    .flatten()
                    .filter_map(|work| work["title"].as_str());
                snapshot_renderer.title_css(grid_titles(grid, chip).chain(continuing))?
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
    if matches!(
        route,
        DocumentRoute::ConfigLibraries | DocumentRoute::WorkCuration { .. }
    ) && !administers
    {
        return None;
    }
    // A scan that commits as the grid or list is read must still be
    // observable by the first live poll.
    let scans =
        (!matches!(route, DocumentRoute::Account)).then(|| scan_feed::feed_body(state, extensions));
    let waiting = matches!(route, DocumentRoute::ConfigLibraries)
        .then(|| scan_jobs::waiting_for_a_lock(state));
    let conn = state.library.read();
    let _snapshot = taiyaku_library::one_snapshot(&conn).ok()?;
    let page = match route {
        DocumentRoute::Library { library, chip } => {
            if let Some(id) = library {
                taiyaku_library::browse::library_scope(&conn, &principal.access, id).ok()??;
            }
            let grid = library_api::grid_body(&conn, principal, library).ok()?;
            let mut scans = scans?;
            if grid_titles(&grid, chip).next().is_none() {
                // Draw the current activity, but let the next poll detect any
                // writes or completions that overtook the catalog snapshot.
                let mut active = scan_feed::feed_body(state, extensions);
                active["ended"] = scans["ended"].take();
                active["written"] = scans["written"].take();
                scans = active;
            }
            PageStart::Library {
                library,
                grid,
                home: library_api::home_body(&conn, principal, library).ok()?,
                scans,
            }
        }
        DocumentRoute::Series { id, library } => {
            let (series, works) =
                library_api::one_series_body(&conn, principal, administers, id, library).ok()??;
            PageStart::Series {
                id,
                library,
                series,
                works,
                scans: scans?,
            }
        }
        DocumentRoute::WorkCuration { slug } => {
            if !administers {
                return None;
            }
            let curation = library_api::work_curation_body(&conn, principal, &slug).ok()??;
            PageStart::WorkCuration {
                slug,
                curation,
                scans: scans?,
            }
        }
        DocumentRoute::Account => {
            if session::refuse_a_device_credential(extensions).is_some() {
                return None;
            }
            PageStart::Account {
                keys: session::keys_body(&conn, principal.user_id).ok()?,
                sessions: session::document_sessions_body(&conn, principal.user_id, token).ok()?,
                catalog_origin: origin,
            }
        }
        DocumentRoute::ConfigLibraries => PageStart::ConfigLibraries {
            libraries: libraries_api::libraries_json(&conn, &waiting?).ok()?,
            scans: scans?,
        },
    };
    let status = library_api::status_body(&conn, principal).ok()?;
    Some(DocumentStart {
        version: 1,
        url,
        account: session::me_body(principal),
        status,
        about: about::current_about(),
        presentation,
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
