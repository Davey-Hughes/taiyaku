//! What every page is made with.

use leptos::{html::meta, prelude::*};

pub(crate) const SOURCE: &str = "https://github.com/Davey-Hughes/taiyaku";

/// Where the site is served. A link's preview needs whole addresses.
const SITE: &str = "https://taiyaku.app";

/// 対訳 set vertically as a stamp, then the name, as the reader itself draws it. The
/// stamp is hidden from screen readers, which would otherwise say the name twice.
#[component]
pub(crate) fn Wordmark() -> impl IntoView {
    view! {
        <span class="wordmark">
            <span class="stamp" lang="ja" aria-hidden="true">
                "対訳"
            </span>
            <span class="wordmark-name">"taiyaku"</span>
        </span>
    }
}

/// What messaging apps and social networks show for a shared link to a page. Built
/// without `view!`, which refuses `property`: HTML itself does not have it.
#[component]
fn LinkPreview(
    title: &'static str,
    description: &'static str,
    path: &'static str,
) -> impl IntoView {
    let tags = [
        ("og:type", "website".to_owned()),
        ("og:site_name", "taiyaku".to_owned()),
        ("og:url", format!("{SITE}{path}")),
        ("og:title", title.to_owned()),
        ("og:description", description.to_owned()),
        ("og:image", format!("{SITE}/assets/link-preview.jpg")),
        ("og:image:width", "1200".to_owned()),
        ("og:image:height", "630".to_owned()),
        (
            "og:image:alt",
            "Read the same page in two editions. The same piece of a comic panel, in English and in Japanese.".to_owned(),
        ),
    ];
    view! {
        {tags.map(|(property, content)| meta().attr("property", property).content(content))}
        <meta name="twitter:card" content="summary_large_image" />
    }
}

/// The address people write to. Cloudflare, in front of the site, replaces an address with a
/// script, which the `Content-Security-Policy` blocks. The comments keep it from doing so even
/// on a page that is sent without `no-transform`. `view!` drops comments, so this is HTML as
/// it stands.
#[component]
pub(crate) fn Contact() -> impl IntoView {
    view! {
        <span inner_html="<!--email_off--><a href=\"mailto:support@taiyaku.app\">support@taiyaku.app</a><!--/email_off-->"></span>
    }
}

#[component]
pub(crate) fn Document(
    title: &'static str,
    #[prop(optional, into)] description: Option<&'static str>,
    /// The page's own address, for its link preview.
    #[prop(default = "/")]
    path: &'static str,
    #[prop(optional, into)] class: Option<&'static str>,
    children: Children,
) -> impl IntoView {
    view! {
        <html lang="en">
            <head>
                <meta charset="utf-8" />
                <meta name="viewport" content="width=device-width, initial-scale=1" />
                <title>{title}</title>
                {description
                    .map(|text| {
                        view! {
                            <meta name="description" content=text />
                            <LinkPreview title description=text path />
                        }
                    })}
                <link rel="icon" type="image/svg+xml" href="/assets/favicon.svg" />
                <link rel="stylesheet" href="/assets/site.css" />
            </head>
            <body class=class>{children()}</body>
        </html>
    }
}
