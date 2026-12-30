use axum::http::HeaderValue;
use std::{
    collections::HashMap,
    hash::{DefaultHasher, Hasher},
    sync::LazyLock,
};

pub const WOFF2: &str = "font/woff2";

/// The files served at `/assets/{name}`: their names, bytes and content types.
const FILES: [(&str, &[u8], &str); 10] = [
    (
        "favicon.svg",
        include_bytes!("../assets/favicon.svg"),
        "image/svg+xml",
    ),
    (
        "site.css",
        include_bytes!("../assets/site.css"),
        "text/css; charset=utf-8",
    ),
    (
        "shippori-700.woff2",
        include_bytes!("../assets/shippori-700.woff2"),
        WOFF2,
    ),
    (
        "zen-400.woff2",
        include_bytes!("../assets/zen-400.woff2"),
        WOFF2,
    ),
    (
        "zen-700.woff2",
        include_bytes!("../assets/zen-700.woff2"),
        WOFF2,
    ),
    // The fonts' licence has to go wherever they do.
    (
        "OFL.txt",
        include_bytes!("../assets/OFL.txt"),
        "text/plain; charset=utf-8",
    ),
    // So do the notices of the packages in the binary.
    (
        "crates.txt",
        include_bytes!("../assets/crates.txt"),
        "text/plain; charset=utf-8",
    ),
    (
        "shochan-en.webp",
        include_bytes!("../assets/shochan-en.webp"),
        "image/webp",
    ),
    (
        "shochan-ja.webp",
        include_bytes!("../assets/shochan-ja.webp"),
        "image/webp",
    ),
    (
        "link-preview.jpg",
        include_bytes!("../assets/link-preview.jpg"),
        "image/jpeg",
    ),
];

/// An embedded file, with what its response needs.
pub struct Asset {
    pub bytes: &'static [u8],
    pub content_type: &'static str,
    /// A tag that changes with the bytes. It is a weak one, because the plain and the
    /// compressed forms of the file share it.
    pub etag: HeaderValue,
}

static ASSETS: LazyLock<HashMap<&str, Asset>> = LazyLock::new(|| {
    FILES
        .into_iter()
        .map(|(name, bytes, content_type)| {
            let etag = weak_tag(bytes);
            let asset = Asset {
                bytes,
                content_type,
                etag,
            };
            (name, asset)
        })
        .collect()
});

/// The embedded file served at `/assets/{name}`.
#[must_use]
pub fn find(name: &str) -> Option<&'static Asset> {
    ASSETS.get(name)
}

/// The hash is not the same in every Rust release, which costs a browser no more than one
/// download of a file it already had.
fn weak_tag(bytes: &[u8]) -> HeaderValue {
    let mut hasher = DefaultHasher::new();
    hasher.write(bytes);
    HeaderValue::try_from(format!("W/\"{:016x}\"", hasher.finish()))
        .expect("hex digits in quotes are a valid header value")
}
