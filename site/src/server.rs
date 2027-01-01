use crate::{
    assets::{self, Asset},
    page,
};
use axum::{
    Router,
    body::Bytes,
    extract::Path,
    http::{HeaderMap, HeaderName, HeaderValue, StatusCode, header, uri::Authority},
    response::{IntoResponse, Redirect, Response},
    routing::get,
};
use std::net::Ipv4Addr;
use tower_http::{
    compression::{
        CompressionLayer,
        predicate::{DefaultPredicate, NotForContentType, Predicate},
    },
    set_header::SetResponseHeaderLayer,
};

const SECURITY_HEADERS: [(HeaderName, &str); 3] = [
    (
        header::CONTENT_SECURITY_POLICY,
        "default-src 'none'; img-src 'self'; font-src 'self'; style-src 'self'; \
         base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    ),
    (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
    (header::REFERRER_POLICY, "no-referrer"),
];

/// Only a different demo domain needs a fresh rendering of the home page.
pub fn router() -> Router {
    let home = Bytes::from(page::render_home());
    let index = |request: HeaderMap| async move {
        let document = match demo_address(&request) {
            Some(address) if address != page::DEMO => {
                Bytes::from(page::render_home_with_demo(address))
            }
            _ => home,
        };
        html(StatusCode::OK, document)
    };
    let licence = Bytes::from(page::render_licence());
    let privacy = Bytes::from(page::render_privacy());
    let support = Bytes::from(page::render_support());
    let not_found = Bytes::from(page::render_not_found());

    let no_demo = not_found.clone();
    let demo = |request: HeaderMap| async move {
        demo_address(&request).map_or_else(
            || html(StatusCode::NOT_FOUND, no_demo),
            |address| {
                let caching = [(header::CACHE_CONTROL, "no-store")];
                (caching, Redirect::temporary(&address)).into_response()
            },
        )
    };

    let missing_asset = not_found.clone();
    let asset = |Path(name): Path<String>, request: HeaderMap| async move {
        assets::find(&name).map_or_else(
            || html(StatusCode::NOT_FOUND, missing_asset),
            |asset| send(asset, &request),
        )
    };

    // WOFF2 is compressed already, and the default rule does not leave out fonts.
    let compressible = DefaultPredicate::new().and(NotForContentType::const_new(assets::WOFF2));

    let mut router = Router::new()
        .route("/", get(index))
        .route("/licence", get(|| async { html(StatusCode::OK, licence) }))
        // The American spelling, for somebody who types the address.
        .route(
            "/license",
            get(|| async { Redirect::permanent("/licence") }),
        )
        // The iOS app links to these two, and its page on the App Store will.
        .route("/privacy", get(|| async { html(StatusCode::OK, privacy) }))
        .route("/support", get(|| async { html(StatusCode::OK, support) }))
        .route("/demo", get(demo))
        .route("/healthz", get(|| async { "ok" }))
        .route("/assets/{name}", get(asset))
        .fallback(|| async { html(StatusCode::NOT_FOUND, not_found) })
        .layer(CompressionLayer::new().compress_when(compressible));
    for (name, value) in SECURITY_HEADERS {
        router = router.layer(SetResponseHeaderLayer::overriding(
            name,
            HeaderValue::from_static(value),
        ));
    }
    router
}

/// The demo's address: the `demo` subdomain of the domain the request came to, so that the
/// site needs no setting for it. `None` when the request came to an IP address, which has no
/// subdomains, or to something that is not a domain at all.
fn demo_address(request: &HeaderMap) -> Option<String> {
    let host = request.get(header::HOST)?.to_str().ok()?;
    let host = host.parse::<Authority>().ok()?;
    let host = host.host();
    let is_label = |label: &str| {
        !label.is_empty()
            && label
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    };
    let is_domain = host.split('.').all(is_label) && host.parse::<Ipv4Addr>().is_err();
    is_domain.then(|| format!("https://demo.{host}/"))
}

/// An asset, or a 304 without a body when the browser has it already. Its address stays the
/// same from one version of the site to the next, so a browser has to ask before it uses its
/// copy again: an old style sheet would break a new page.
fn send(asset: &Asset, request: &HeaderMap) -> Response {
    let caching = [
        (header::CACHE_CONTROL, HeaderValue::from_static("no-cache")),
        // The compression layer adds this only to a response that has a body to compress,
        // and a 304 has to repeat the headers that the whole response would have.
        (header::VARY, HeaderValue::from_static("accept-encoding")),
        (header::ETAG, asset.etag.clone()),
    ];
    if has_tag(request, &asset.etag) {
        return (StatusCode::NOT_MODIFIED, caching).into_response();
    }
    let content_type = [(header::CONTENT_TYPE, asset.content_type)];
    (caching, content_type, asset.bytes).into_response()
}

/// Whether `If-None-Match` has this tag, by the weak comparison: `W/` does not count.
///
/// A tag may have a comma inside its quotes, and splitting there is still safe: the pieces
/// of such a tag never have quotes around them, as the tags made here do.
fn has_tag(request: &HeaderMap, etag: &HeaderValue) -> bool {
    fn opaque(tag: &[u8]) -> &[u8] {
        tag.strip_prefix(b"W/").unwrap_or(tag)
    }
    let etag = opaque(etag.as_bytes());
    request.get_all(header::IF_NONE_MATCH).iter().any(|value| {
        let value = value.as_bytes().trim_ascii();
        value == b"*"
            || value
                .split(|&byte| byte == b',')
                .any(|tag| opaque(tag.trim_ascii()) == etag)
    })
}

/// A page. `no-transform` keeps Cloudflare, in front of the site, from adding its analytics
/// script, which it does by itself: the privacy policy says the site runs none.
fn html(status: StatusCode, document: Bytes) -> Response {
    let headers = [
        (header::CONTENT_TYPE, "text/html; charset=utf-8"),
        (header::CACHE_CONTROL, "no-cache, no-transform"),
    ];
    (status, headers, document).into_response()
}
